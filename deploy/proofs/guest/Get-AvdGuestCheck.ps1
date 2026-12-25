# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, after the VM was
# restarted. It answers two questions with facts: did the VM really start again (boot time), and what
# do the AVD services and the outbound connections look like. It reads, it changes nothing (the URL
# tool of the agent only tests outbound connections), and it prints nothing but the facts at the end
# of this file: the pipeline reads those lines and nothing else.
# It never reads the registration token: it asks the registry only whether the agent is registered.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Value
    )

    # Straight to standard output, so that a fact never ends up in the return value of a function.
    [Console]::Out.WriteLine(('rise.{0}={1}' -f $Name, $Value))
}

# Whatever goes wrong in one part of the measurement must neither stop the other parts nor end the
# script with an error: the pipeline gets the facts that did work, and a fact that says it is partial.
trap {
    Write-Fact -Name 'partial' -Value 'true'
    continue
}

function Get-ServiceFact {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        return 'Missing'
    }
    return [string] $service.Status
}

function Get-JsonField {
    param(
        [AllowNull()]
        [object] $Object,

        [Parameter(Mandatory)]
        [string] $Name
    )

    # A field of a parsed JSON object, or null when the object or the field is not there (strict mode
    # throws on a missing property).
    if ($null -eq $Object) {
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Test-Tcp443 {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($Name, 443)
        return ($task.Wait(8000) -and $client.Connected)
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Test-TcpTargets {
    param(
        [Parameter(Mandatory)]
        [System.Collections.Specialized.OrderedDictionary] $Targets
    )

    # Tries every `name:port` at once and waits at most five seconds. The answer is true or false per
    # fact name. The firewall of Windows refuses a blocked connection at once, so a refusal is quick.
    $clients = @{}
    $tasks = @{}
    foreach ($key in @($Targets.Keys)) {
        $name, $port = ([string] $Targets[$key]).Split(':')
        $clients[$key] = [System.Net.Sockets.TcpClient]::new()
        try {
            $tasks[$key] = $clients[$key].ConnectAsync($name, [int] $port)
        }
        catch {
            $tasks[$key] = $null
        }
    }
    try {
        [void] [System.Threading.Tasks.Task]::WaitAll(
            [System.Threading.Tasks.Task[]] @($tasks.Values | Where-Object { $null -ne $_ }), 5000)
    }
    catch {
        # A refused connection ends its task with an error: that is an answer, not a failure here.
        $null = $_
    }
    $answers = @{}
    foreach ($key in @($Targets.Keys)) {
        $task = $tasks[$key]
        $answers[$key] = ($null -ne $task -and $task.Status -eq 'RanToCompletion' -and $clients[$key].Connected)
        $clients[$key].Dispose()
    }
    return $answers
}

function Get-DropAddress {
    param(
        [AllowNull()]
        [string] $Text
    )

    # A public IPv4 address as it is, and the two addresses of the Azure platform by name. Any other
    # address (the private network of the proof, link-local, multicast, IPv6) is reduced to its kind,
    # so that nothing of the network of the proof reaches the log.
    $address = $null
    if (-not [System.Net.IPAddress]::TryParse([string] $Text, [ref] $address)) {
        return 'other'
    }
    if ($address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        if ($address.IsIPv4MappedToIPv6) {
            $address = $address.MapToIPv4()
        }
        else {
            return 'ipv6'
        }
    }
    $bytes = $address.GetAddressBytes()
    $dotted = $address.ToString()
    if ($dotted -eq '168.63.129.16') {
        return 'wireserver'
    }
    if ($dotted -eq '169.254.169.254') {
        return 'imds'
    }
    if ($dotted -eq '255.255.255.255') {
        return 'broadcast'
    }
    if ($bytes[0] -eq 0) {
        return 'any'
    }
    if ($bytes[0] -eq 127) {
        return 'loopback'
    }
    if ($bytes[0] -eq 169 -and $bytes[1] -eq 254) {
        return 'linklocal'
    }
    if ($bytes[0] -eq 10 -or
        ($bytes[0] -eq 172 -and $bytes[1] -ge 16 -and $bytes[1] -le 31) -or
        ($bytes[0] -eq 192 -and $bytes[1] -eq 168)) {
        return 'private'
    }
    if ($bytes[0] -eq 100 -and $bytes[1] -ge 64 -and $bytes[1] -le 127) {
        return 'shared'
    }
    if ($bytes[0] -ge 224) {
        return 'multicast'
    }
    return $dotted
}

function ConvertFrom-DropEvent {
    param(
        [Parameter(Mandatory)]
        [object] $Record
    )

    # One event 5157 of the Security log: `skip` for a connection that was refused on the way in,
    # `noise` for an outbound one to an address that cannot be routed, and otherwise the key
    # `program-protocol-port-address` of an outbound drop to a public address (see Get-DropAddress).
    $fields = @{}
    foreach ($data in ([xml] $Record.ToXml()).Event.EventData.Data) {
        $fields[[string] $data.Name] = [string] $data.InnerText
    }
    if ($fields.ContainsKey('Direction') -and $fields['Direction'] -ne '%%14593') {
        return @{ Kind = 'skip'; Key = '' }
    }
    $address = Get-DropAddress -Text $fields['DestAddress']
    if ($address -in @('private', 'shared', 'linklocal', 'multicast', 'broadcast', 'loopback', 'any', 'ipv6', 'other')) {
        return @{ Kind = 'noise'; Key = '' }
    }
    $program = ([string] $fields['Application']).Split('\')[-1] -replace '[^A-Za-z0-9._]', ''
    if (-not $program) {
        $program = 'unknown'
    }
    $program = $program.Substring(0, [Math]::Min(24, $program.Length))
    $port = ([string] $fields['DestPort']) -replace '[^0-9]', ''
    if (-not $port -or $port.Length -gt 5) {
        $port = '0'
    }
    $protocol = switch (([string] $fields['Protocol']) -replace '[^0-9]', '') {
        '6' { 'tcp' }
        '17' { 'udp' }
        '1' { 'icmp' }
        default { 'ip' }
    }
    return @{ Kind = 'drop'; Key = ('{0}-{1}-{2}-{3}' -f $program, $protocol, $port, $address) }
}

function Get-EventCountFact {
    param(
        [Parameter(Mandatory)]
        [string] $LogName,

        [Parameter(Mandatory)]
        [int[]] $Id,

        [Parameter(Mandatory)]
        [datetime] $Since,

        [string[]] $Provider = @(),

        [string] $MessagePattern = ''
    )

    # How many events with these ids the log holds since a moment, optionally from named providers and
    # with a pattern in the text. Only the number leaves this function.
    try {
        $filter = @{ LogName = $LogName; Id = $Id; StartTime = $Since }
        if ($Provider.Count -gt 0) {
            $filter['ProviderName'] = $Provider
        }
        $found = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 500 -ErrorAction SilentlyContinue)
        if ($MessagePattern) {
            $found = @($found | Where-Object { $_.Message -match $MessagePattern })
        }
        return [string] $found.Count
    }
    catch {
        return 'unknown'
    }
}

function Invoke-RiseProbe {
    # Runs the probe of the image (C:\RISE\probe.ps1: read-only, no parameters, one compact JSON document, it
    # never throws) for at most 40 seconds, and keeps only whether the image says it is ready, its version
    # and the first four reasons, each of a fixed shape. The rest of what it prints is dropped.
    $result = @{ State = 'none'; Ready = 'unknown'; Version = 'unknown'; Reasons = @(); ReasonCount = 0; Exit = 'unknown'; OutLength = 'unknown'; ErrLength = 'unknown'; ErrText = 'none'; Keys = 'none' }
    try {
        $probe = Join-Path $env:SystemDrive 'RISE\probe.ps1'
        if (-not (Test-Path -LiteralPath $probe -PathType Leaf)) {
            return $result
        }
        $info = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'))
        # With the call operator, not -File: -File runs the script dot-sourced, and PowerShell refuses to dot-source a
        # script that the policy trusts into a session that is in another language mode (measured on 2026.12.5: exit
        # code 1, no output, "Cannot dot-source this command because it was defined in a different language mode").
        $info.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "& ''' + $probe + '''"'
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($info)
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEndAsync()
        $failure = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(40000)) {
            $process.Kill()
            $result.State = 'timeout'
            return $result
        }
        if (-not ($output.Wait(5000) -and $failure.Wait(5000))) {
            $result.State = 'error'
            return $result
        }
        # What the probe did, in a few short values: when it says nothing useful, these show why (exit code, how much it
        # printed, the first line of its error output in letters and digits only, the names of the fields of the document).
        $result.Exit = [string] $process.ExitCode
        $result.OutLength = [string] ([string] $output.Result).Length
        $errorText = ([string] $failure.Result).Trim()
        $result.ErrLength = [string] $errorText.Length
        if ($errorText) {
            $errorLine = (($errorText -split "`r?`n")[0]) -replace '[^A-Za-z0-9._-]', '-'
            $result.ErrText = $errorLine.Substring(0, [math]::Min(55, $errorLine.Length))
        }
        $document = $null
        try {
            $document = ([string] $output.Result).Trim() | ConvertFrom-Json
        }
        catch {
            $result.State = 'error'
            return $result
        }
        $result.State = 'ran'
        if ($null -ne $document) {
            $fieldNames = (@($document.PSObject.Properties | ForEach-Object { $_.Name }) -join '.') -replace '[^A-Za-z0-9._-]', '-'
            if ($fieldNames) {
                $result.Keys = $fieldNames.Substring(0, [math]::Min(55, $fieldNames.Length))
            }
        }
        $ready = Get-JsonField -Object $document -Name 'ready'
        if ($ready -is [bool]) {
            $result.Ready = $(if ($ready) { 'true' } else { 'false' })
        }
        $version = [string] (Get-JsonField -Object $document -Name 'imageVersion')
        if ($version -cmatch '^[0-9]+(\.[0-9]+){1,3}$') {
            $result.Version = $version
        }
        $reasons = @(Get-JsonField -Object $document -Name 'reasons' | Where-Object { ([string] $_) -cmatch '^[a-z0-9-]{1,48}$' } | ForEach-Object { [string] $_ })
        $result.ReasonCount = $reasons.Count
        $result.Reasons = @($reasons | Select-Object -First 4)
        return $result
    }
    catch {
        $result.State = 'error'
        return $result
    }
}

function Invoke-UrlTool {
    # Runs the URL tool that comes with the AVD agent, for at most 45 seconds, and keeps only how many
    # entries it could and could not reach, and the names of the Microsoft services of the unreachable
    # ones (at most four). The rest of what the tool prints is dropped.
    $result = @{ State = 'missing'; Good = 0; Unknown = 0; Bad = @(); BadCount = 0; Lines = 0 }
    try {
        # The agent keeps its files in C:\Program Files\Microsoft RDInfra\RDAgent_<version>: look in those folders
        # only, newest first, and never through the whole tree.
        $tool = $null
        $agentFolders = @(
            Get-ChildItem -Path (Join-Path $env:ProgramFiles 'Microsoft RDInfra') -Directory -Filter 'RDAgent_*' -ErrorAction SilentlyContinue |
                Sort-Object -Property Name -Descending
        )
        foreach ($agentFolder in $agentFolders) {
            $candidate = Join-Path $agentFolder.FullName 'WVDAgentUrlTool.exe'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $tool = Get-Item -LiteralPath $candidate
                break
            }
        }
        if ($null -eq $tool) {
            return $result
        }
        $info = [System.Diagnostics.ProcessStartInfo]::new($tool.FullName)
        $info.WorkingDirectory = $tool.DirectoryName
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($info)
        $process.StandardInput.Close()
        $output = $process.StandardOutput.ReadToEndAsync()
        $failure = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(45000)) {
            $process.Kill()
            $result.State = 'timeout'
            return $result
        }
        if (-not ($output.Wait(5000) -and $failure.Wait(5000))) {
            $result.State = 'error'
            return $result
        }
        $result.State = 'ran'
        $hostPattern = '(?i)(?<![A-Za-z0-9.-])[a-z0-9][a-z0-9-]{0,40}(?:\.[a-z0-9][a-z0-9-]{0,40}){1,5}(?![A-Za-z0-9-])'
        $knownDomain = '(?:^|\.)(?:microsoft\.com|windows\.net|azureedge\.net|microsoftonline\.com|azure\.com|azure\.net|windowsazure\.com|digicert\.com|windowsupdate\.com|msftconnecttest\.com|msocsp\.com|msauth\.net|live\.com|office\.com|windows\.com|trafficmanager\.net|azure-dns\.com|azure-dns\.net|sfx\.ms|aka\.ms|microsoft)$'
        $notReached = '(?i)not\s+accessible|inaccessible|not\s+reachable|unreachable|cannot|can''t|unable|fail|block|denied|error|time(?:d)?\s*out'
        $reached = '(?i)accessible|reachable|success|passed|\bok\b'
        $section = 'unknown'
        foreach ($line in @(([string] $output.Result + "`n" + [string] $failure.Result) -split "`r?`n")) {
            if ([string]::IsNullOrWhiteSpace($line)) {
                continue
            }
            $result.Lines++
            $names = @(
                [regex]::Matches($line, $hostPattern) |
                    ForEach-Object { $_.Value.ToLowerInvariant() } |
                    Where-Object { $_.Length -le 60 -and $_ -match $knownDomain }
            )
            $outcome = $(if ($line -match $notReached) { 'bad' } elseif ($line -match $reached) { 'good' } else { '' })
            if ($names.Count -eq 0) {
                if ($outcome) {
                    $section = $outcome
                }
                continue
            }
            if (-not $outcome) {
                $outcome = $section
            }
            foreach ($name in $names) {
                if ($outcome -eq 'bad') {
                    $result.BadCount++
                    if (@($result.Bad).Count -lt 4 -and $result.Bad -notcontains $name) {
                        $result.Bad = @($result.Bad) + $name
                    }
                }
                elseif ($outcome -eq 'good') {
                    $result.Good++
                }
                else {
                    $result.Unknown++
                }
            }
        }
        return $result
    }
    catch {
        $result.State = 'error'
        return $result
    }
}

$boot = $null
try {
    $system = Get-CimInstance -ClassName Win32_OperatingSystem
    $boot = $system.LastBootUpTime.ToUniversalTime()
    Write-Fact -Name 'boottime' -Value ([string] [DateTimeOffset]::new($boot).ToUnixTimeSeconds())
    Write-Fact -Name 'uptime' -Value ([string] [int] ([DateTime]::UtcNow - $boot).TotalSeconds)
}
catch {
    Write-Fact -Name 'boottime' -Value 'unknown'
}

Write-Fact -Name 'bootloader' -Value (Get-ServiceFact -Name 'RDAgentBootLoader')
Write-Fact -Name 'rdagent' -Value (Get-ServiceFact -Name 'RdAgent')
Write-Fact -Name 'termservice' -Value (Get-ServiceFact -Name 'TermService')
Write-Fact -Name 'guestagent' -Value (Get-ServiceFact -Name 'WindowsAzureGuestAgent')

$registered = 'unknown'
try {
    $key = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent' -Name 'IsRegistered' -ErrorAction Stop
    $registered = [string] [int] $key.IsRegistered
}
catch {
    $registered = 'unknown'
}
Write-Fact -Name 'registered' -Value $registered

$joined = 'unknown'
try {
    $joined = $(
        if ((& "$env:SystemRoot\System32\dsregcmd.exe" /status 2>&1 | Out-String) -match '(?m)^\s*AzureAdJoined\s*:\s*YES\s*$') { 'YES' } else { 'NO' }
    )
}
catch {
    $joined = 'unknown'
}
Write-Fact -Name 'aadjoined' -Value $joined

# The first start of a RISE image (C:\RISE\state\first-boot.json): did it finish, and how. The image closes
# its firewall and applies its lockdown there, and only with a profile in the user data of the VM; without
# one the first start ends with profile-missing and the firewall stays open. 'none' means that the file is
# not there (another image, or the first start has not begun). Only values of a fixed shape are reported.
$firstResult = 'none'
$firstFailure = 'none'
$firstReboot = 'unknown'
$firstFirewall = 'unknown'
try {
    $firstPath = Join-Path $env:SystemDrive 'RISE\state\first-boot.json'
    if (Test-Path -LiteralPath $firstPath -PathType Leaf) {
        $first = [System.IO.File]::ReadAllText($firstPath) | ConvertFrom-Json
        $value = [string] (Get-JsonField -Object $first -Name 'result')
        $firstResult = $(if ($value -cmatch '^(running|success|failed)$') { $value } else { 'unknown' })
        $code = [string] (Get-JsonField -Object $first -Name 'failure')
        if ($code -cmatch '^[a-z0-9-]{1,48}$') {
            $firstFailure = $code
        }
        $firstReboot = $(if ([bool] (Get-JsonField -Object $first -Name 'pendingReboot')) { 'true' } else { 'false' })
        $blocked = Get-JsonField -Object (Get-JsonField -Object $first -Name 'checks') -Name 'firewallDefaultBlock'
        if ($null -ne $blocked) {
            $firstFirewall = $(if ([bool] $blocked) { 'true' } else { 'false' })
        }
    }
}
catch {
    $firstResult = 'unreadable'
}
Write-Fact -Name 'fbresult' -Value $firstResult
Write-Fact -Name 'fbfailure' -Value $firstFailure
Write-Fact -Name 'fbreboot' -Value $firstReboot
Write-Fact -Name 'fbfirewall' -Value $firstFirewall

# What the firewall of Windows does by default, per profile (Domain, Private, Public, in this order): the
# action for outbound connections and whether the profile is on.
$firewallOut = 'unknown'
$firewallOn = 'unknown'
try {
    $profiles = @(Get-NetFirewallProfile -ErrorAction Stop)
    $outList = @()
    $onList = @()
    foreach ($profileName in @('Domain', 'Private', 'Public')) {
        $found = $profiles | Where-Object { $_.Name -eq $profileName } | Select-Object -First 1
        if ($null -eq $found) {
            $outList += 'Missing'
            $onList += 'Missing'
            continue
        }
        $outList += ([string] $found.DefaultOutboundAction) -replace '[^A-Za-z]', ''
        $onList += ([string] $found.Enabled) -replace '[^A-Za-z]', ''
    }
    $firewallOut = $outList -join '-'
    $firewallOn = $onList -join '-'
}
catch {
    $firewallOut = 'unknown'
}
Write-Fact -Name 'fwout' -Value $firewallOut
Write-Fact -Name 'fwon' -Value $firewallOn

# The probe of the image: does it say it is ready, which version is this, and why not. A part of the policy only
# applies after a restart, so this runs after the restart of the proof. An audit version is expected to say
# not ready, with appcontrol-allow-not-enforced and appcontrol-deny-not-enforced.
$probeResult = Invoke-RiseProbe
Write-Fact -Name 'probestate' -Value ([string] $probeResult.State)
if ($probeResult.State -ne 'none') {
    Write-Fact -Name 'probeexit' -Value ([string] $probeResult.Exit)
    Write-Fact -Name 'probeoutlen' -Value ([string] $probeResult.OutLength)
    Write-Fact -Name 'probeerrlen' -Value ([string] $probeResult.ErrLength)
    Write-Fact -Name 'probeerrtext' -Value ([string] $probeResult.ErrText)
    Write-Fact -Name 'probekeys' -Value ([string] $probeResult.Keys)
}
if ($probeResult.State -eq 'ran') {
    Write-Fact -Name 'probeready' -Value ([string] $probeResult.Ready)
    Write-Fact -Name 'probeversion' -Value ([string] $probeResult.Version)
    Write-Fact -Name 'probecount' -Value ([string] $probeResult.ReasonCount)
    $reasonNames = @('probereasona', 'probereasonb', 'probereasonc', 'probereasond')
    $reasonSlot = 0
    foreach ($reason in @($probeResult.Reasons)) {
        Write-Fact -Name $reasonNames[$reasonSlot] -Value ([string] $reason)
        $reasonSlot++
    }
}

$errors = @()
try {
    $errors = @(
        Get-WinEvent -FilterHashtable @{
            LogName = 'Application'
            ProviderName = @('WVD-Agent', 'RDAgentBootLoader')
            Level = 2
            StartTime = (Get-Date).AddHours(-1)
        } -ErrorAction SilentlyContinue
    )
}
catch {
    $errors = @()
}
Write-Fact -Name 'agenterrors' -Value ([string] $errors.Count)
$last = 0
if ($errors.Count -gt 0) {
    $last = [int] $errors[0].Id
}
Write-Fact -Name 'lasterrorid' -Value ([string] $last)

Write-Fact -Name 'egresslogin' -Value ([string] (Test-Tcp443 -Name 'login.microsoftonline.com'))
Write-Fact -Name 'egresscatalog' -Value ([string] (Test-Tcp443 -Name 'catalogartifact.azureedge.net'))

# Can this session (SYSTEM, from PowerShell: not the agent itself) make a TCP connection to the other
# addresses that Azure Virtual Desktop needs, including those on port 80 and the activation port? The
# fact names and addresses are the same as in `$script:ProofAvdTcpTargets` of the pipeline (a test
# keeps them equal).
$targets = [ordered]@{
    tcpocsp = 'oneocsp.microsoft.com:80'
    tcpmscom = 'www.microsoft.com:80'
    tcpctldl = 'ctldl.windowsupdate.com:80'
    tcpaikblob = 'azcsprodeusaikpublish.blob.core.windows.net:80'
    tcpkms = 'azkms.core.windows.net:1688'
    tcpimds = '169.254.169.254:80'
    tcpwire = '168.63.129.16:80'
    tcpbroker = 'rdbroker.wvd.microsoft.com:443'
    tcpmonitor = 'gcs.prod.monitoring.core.windows.net:443'
    tcpagentstore = 'mrsglobalsteus2prod.blob.core.windows.net:443'
    tcpportal = 'wvdportalstorageblob.blob.core.windows.net:443'
}
$reached = Test-TcpTargets -Targets $targets
foreach ($key in $targets.Keys) {
    Write-Fact -Name $key -Value ([string] $reached[$key])
}

# Connections that the Windows firewall dropped (event 5157, outbound only), counted per program,
# protocol, destination port and destination address: the twelve most frequent. A destination address is
# printed only when it is public (the Azure platform addresses by name); any other address is reduced to
# its kind (see Get-DropAddress), and a source address is never read. Drops to addresses that cannot be
# routed (private network, multicast, broadcast, link-local, IPv6) are only counted, as noise.
$drops = @()
try {
    $drops = @(
        Get-WinEvent -FilterHashtable @{
            LogName = 'Security'
            Id = 5157
            StartTime = (Get-Date).AddHours(-2)
        } -MaxEvents 3000 -ErrorAction SilentlyContinue
    )
}
catch {
    $drops = @()
}
$counted = @{}
$total = 0
$noise = 0
foreach ($record in $drops) {
    try {
        $drop = ConvertFrom-DropEvent -Record $record
        if ($drop.Kind -eq 'skip') {
            continue
        }
        $total++
        if ($drop.Kind -eq 'noise') {
            $noise++
            continue
        }
        $counted[$drop.Key] = 1 + [int] $(if ($counted.ContainsKey($drop.Key)) { $counted[$drop.Key] } else { 0 })
    }
    catch {
        continue
    }
}
Write-Fact -Name 'fwdrops' -Value ([string] $total)
Write-Fact -Name 'fwnoise' -Value ([string] $noise)
$names = @('fwdropa', 'fwdropb', 'fwdropc', 'fwdropd', 'fwdrope', 'fwdropf', 'fwdropg', 'fwdroph', 'fwdropi', 'fwdropj', 'fwdropk', 'fwdropl')
$position = 0
foreach ($entry in @(
    $counted.GetEnumerator() |
        Sort-Object -Property @{ Expression = 'Value'; Descending = $true }, @{ Expression = 'Key' } |
        Select-Object -First $names.Count)) {
    Write-Fact -Name $names[$position] -Value ('{0}-{1}' -f $entry.Key, $entry.Value)
    $position++
}

# Whether the firewall writes down what it drops at all (the audit setting 'Filtering Platform
# Connection'): without it a count of 0 above means nothing. The id is the same in every language.
$audit = 'unknown'
try {
    $policy = & "$env:SystemRoot\System32\auditpol.exe" /get '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /r 2>&1 | Out-String
    $audit = $(if ($policy -match '(?i)failure') { 'failure' } elseif ($policy -match '(?i)no auditing') { 'none' } else { 'unknown' })
}
catch {
    $audit = 'unknown'
}
Write-Fact -Name 'fwaudit' -Value $audit

# How the boot loader starts, and what the log says since the start of this boot about the agent: the number of events
# with a number that Microsoft names for network and registration problems (3703: gateway address not reachable, 3019: web
# socket addresses not reachable, 3277: broker or registration error). Measured: in these VMs 3019 is also the message
# 'Connected to broker. WebSocket State: Open' of a healthy agent, so a count of 3019 alone says nothing about a problem.
# Also the service start timeouts of the boot loader.
$bootStart = 'unknown'
try {
    $loader = Get-CimInstance -ClassName Win32_Service -Filter "Name='RDAgentBootLoader'" -ErrorAction Stop
    if ($null -ne $loader) {
        $bootStart = switch ([string] $loader.StartMode) {
            'Auto' { $(if ([bool] $loader.DelayedAutoStart) { 'delayed' } else { 'auto' }) }
            'Manual' { 'manual' }
            'Disabled' { 'disabled' }
            default { 'unknown' }
        }
    }
}
catch {
    $bootStart = 'unknown'
}
Write-Fact -Name 'bootstart' -Value $bootStart

$since = (Get-Date).AddHours(-1)
if ($null -ne $boot) {
    $since = $boot.ToLocalTime()
}
$agentProviders = @('WVD-Agent', 'RDAgentBootLoader')
Write-Fact -Name 'evgateway' -Value (Get-EventCountFact -LogName 'Application' -Id @(3703) -Since $since -Provider $agentProviders)
Write-Fact -Name 'evsocket' -Value (Get-EventCountFact -LogName 'Application' -Id @(3019) -Since $since -Provider $agentProviders)
Write-Fact -Name 'evbroker' -Value (Get-EventCountFact -LogName 'Application' -Id @(3277) -Since $since -Provider $agentProviders)
Write-Fact -Name 'svctimeouts' -Value (Get-EventCountFact -LogName 'System' -Id @(7000, 7009, 7011) -Since $since `
    -Provider @('Service Control Manager') -MessagePattern 'RDAgentBootLoader|Remote Desktop Agent Loader')

# The URL tool of the agent: which of the addresses that the agent needs, it cannot reach.
$urls = Invoke-UrlTool
Write-Fact -Name 'urltool' -Value ([string] $urls.State)
if ($urls.State -eq 'ran') {
    Write-Fact -Name 'urllines' -Value ([string] $urls.Lines)
    Write-Fact -Name 'urlgood' -Value ([string] $urls.Good)
    Write-Fact -Name 'urlbad' -Value ([string] $urls.BadCount)
    Write-Fact -Name 'urlunknown' -Value ([string] $urls.Unknown)
    $badNames = @('urlbada', 'urlbadb', 'urlbadc', 'urlbadd')
    $slot = 0
    foreach ($name in @($urls.Bad)) {
        Write-Fact -Name $badNames[$slot] -Value ([string] $name)
        $slot++
    }
}
exit 0
