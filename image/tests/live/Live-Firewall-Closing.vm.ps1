Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveFirewallPlan.ps1')

# Meet op de wegwerp-runner wat de transactie van de firewall echt doet (Invoke-RiseFirewallPlan met -Verify en -SnapshotPath):
# de momentopname (netsh advfirewall export), uitgaand standaard dicht, de controle als SYSTEM, en het terugdraaien (netsh
# advfirewall import). En het belangrijkste dat nog ongemeten was: laat een toestaanregel met -LocalUser SYSTEM (base.json:
# rise-wireserver-system, rise-imds-system) onder standaard-uitgaand-dicht SYSTEM wel door, en een proces van een gewone
# gebruiker, LOCAL SERVICE en NETWORK SERVICE niet?
#
# Dit is de enige live test die uitgaand dichtzet. Drie vangnetten houden de runner bereikbaar:
# 1. Een compensatieregel (rise-live-keep-*) laat al het IPv4-verkeer toe behalve naar de WireServer en de metadata-service. De
#    runner blijft zo bij GitHub, en voor die twee adressen geldt alleen wat base.json zegt.
# 2. Een bewaker (de taak rise-live-watchdog, als SYSTEM, los van dit script) zet uitgaand na een paar minuten weer terug en
#    haalt de regels van RISE weg, ook als dit script stopt.
# 3. Het terugdraaien van de transactie zelf, en een finally dat uitgaand, de regels en de taken opruimt.
# Inkomend blijft zoals het is (de profielstappen krijgen de huidige standaard voor inkomend) en vreemde regels worden hier nooit
# weggehaald (het plan heeft geen RemoveForeignRules).
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
$policyModule = Get-Module -Name RisePolicy
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

$libDirectory = Join-Path (Get-ImageRoot) 'payload\scripts\lib'
$firewallDirectory = Join-Path (Get-ImageRoot) 'policy\firewall'
$workDirectory = Join-Path $env:ProgramData 'rise-live-closing'
$snapshotPath = Join-Path $workDirectory 'firewall-before.wfw'
$probeScript = Join-Path $workDirectory 'probe.ps1'
$powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$auditName = 'Filtering Platform Connection'
$agentLogPath = 'C:\WindowsAzure\Logs\WaAppAgent.log'
$script:ProbeCounter = 0

function Write-Measurement {
    param([string] $Text)
    ('METING: ' + $Text) | Out-Host
}

# De profielen zoals de firewall ze bewaart (PersistentStore): wat de transactie vastlegt en terugzet.
function Get-LiveProfiles {
    param([string] $Store = 'PersistentStore')
    return @(Get-NetFirewallProfile -PolicyStore $Store | Sort-Object -Property Name | ForEach-Object {
            [pscustomobject]@{ Name = [string] $_.Name; Enabled = [string] $_.Enabled; In = [string] $_.DefaultInboundAction; Out = [string] $_.DefaultOutboundAction }
        })
}

function Format-LiveProfiles {
    param($Profiles)
    return (@($Profiles | ForEach-Object { '{0}: enabled={1} in={2} out={3}' -f $_.Name, $_.Enabled, $_.In, $_.Out }) -join ' | ')
}

function Get-LiveRuleNames {
    param([string] $Filter = '*')
    return @(Get-NetFirewallRule -ErrorAction SilentlyContinue | ForEach-Object { [string] $_.Name } | Where-Object { $_ -like $Filter } | Sort-Object)
}

# Een programma dat een opdracht uitvoert zonder dat een fout op stderr de test stopt (ErrorActionPreference is Stop).
function Invoke-LiveNative {
    param([string] $File, [string[]] $Arguments)
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $File @Arguments 2>&1 | ForEach-Object { [string] $_ })
        $exit = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ Exit = $exit; Output = $output }
}

# De standaard voor de controle van het Filtering Platform: Success and Failure aan, zodat Security 5156 (toegestaan) en 5157
# (geblokkeerd) bestaan. De oude waarde komt terug in de finally. De subcategorie staat op naam, zoals Prepare-Capture.ps1 dat doet
# (auditpol geeft Engelse tekst op de runner).
function Get-LiveAudit {
    $run = Invoke-LiveNative -File 'auditpol.exe' -Arguments @('/get', "/subcategory:$auditName", '/r')
    if ($run.Exit -ne 0) { return $null }
    foreach ($line in $run.Output) {
        $fields = $line.Split(',')
        if ($fields.Count -ge 5 -and $fields[2].Trim() -ieq $auditName) { return $fields[4].Trim() }
    }
    return $null
}

function Set-LiveAudit {
    param([bool] $Success, [bool] $Failure)
    $successText = 'disable'
    if ($Success) { $successText = 'enable' }
    $failureText = 'disable'
    if ($Failure) { $failureText = 'enable' }
    $run = Invoke-LiveNative -File 'auditpol.exe' -Arguments @('/set', "/subcategory:$auditName", "/success:$successText", "/failure:$failureText")
    return ($run.Exit -eq 0)
}

function Restore-LiveAudit {
    param([AllowNull()] [string] $Setting)
    if ([string]::IsNullOrEmpty($Setting)) { return }
    [void] (Set-LiveAudit -Success ($Setting -match 'Success') -Failure ($Setting -match 'Failure'))
}

# Het meetscript dat als SYSTEM, LOCAL SERVICE, NETWORK SERVICE en als de beheerder van de runner draait. Mode connect probeert
# TCP-verbindingen naar de WireServer (80 en 32526) en de metadata-service (80) en schrijft per verbinding connected, blocked
# (WSAEACCES: de firewall weigert), timeout of socket-<code>. Mode selfcheck draait Test-RiseAgentReachable zoals first-boot.ps1.
$probeText = @'
param(
    [Parameter(Mandatory)] [string] $Out,
    [string] $Mode = 'connect',
    [string] $Lib = ''
)
$ErrorActionPreference = 'Stop'
function Get-Reach {
    param([string] $Address, [int] $Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $pending = $client.BeginConnect($Address, $Port, $null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(3000, $false)) { return 'timeout' }
        $client.EndConnect($pending)
        return 'connected'
    }
    catch [System.Net.Sockets.SocketException] {
        if ($_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AccessDenied) { return 'blocked' }
        return ('socket-' + [int] $_.Exception.SocketErrorCode)
    }
    catch {
        return 'error'
    }
    finally {
        $client.Close()
    }
}
$result = [ordered]@{ sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value; mode = $Mode }
try {
    if ($Mode -eq 'selfcheck') {
        Import-Module (Join-Path $Lib 'RiseVm.psm1') -Force -DisableNameChecking
        $check = Test-RiseAgentReachable
        $result['ok'] = [bool] $check.Ok
        $result['code'] = [string] $check.Code
        $result['detail'] = [string] $check.Detail
    }
    else {
        $result['wire80'] = Get-Reach -Address '168.63.129.16' -Port 80
        $result['wire32526'] = Get-Reach -Address '168.63.129.16' -Port 32526
        $result['imds80'] = Get-Reach -Address '169.254.169.254' -Port 80
    }
}
catch {
    $result['error'] = ($_.Exception.Message -replace '[^\x20-\x7e]', ' ')
}
$temporary = $Out + '.tmp'
[System.IO.File]::WriteAllText($temporary, ($result | ConvertTo-Json -Compress), [System.Text.Encoding]::ASCII)
Move-Item -LiteralPath $temporary -Destination $Out -Force
'@

function Start-LiveProbe {
    param(
        [Parameter(Mandatory)] [ValidateSet('SYSTEM', 'LOCAL SERVICE', 'NETWORK SERVICE', 'ADMIN')] [string] $Who,
        [ValidateSet('connect', 'selfcheck')] [string] $Mode = 'connect'
    )
    $script:ProbeCounter++
    $tag = (($Who -replace '[^A-Za-z]', '').ToLowerInvariant()) + '-' + $Mode + '-' + $script:ProbeCounter
    $out = Join-Path $workDirectory ($tag + '.json')
    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $probeScript + '" -Out "' + $out + '" -Mode ' + $Mode
    if ($Mode -eq 'selfcheck') { $arguments += ' -Lib "' + $libDirectory + '"' }
    $probe = @{ Who = $Who; Mode = $Mode; Out = $out; Task = $null; Process = $null }
    if ($Who -eq 'ADMIN') {
        $probe.Process = Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden -PassThru
        return $probe
    }
    $userId = 'SYSTEM'
    $runLevel = 'Highest'
    if ($Who -eq 'LOCAL SERVICE') { $userId = 'NT AUTHORITY\LOCAL SERVICE'; $runLevel = 'Limited' }
    if ($Who -eq 'NETWORK SERVICE') { $userId = 'NT AUTHORITY\NETWORK SERVICE'; $runLevel = 'Limited' }
    $probe.Task = 'rise-live-probe-' + $tag
    $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments
    $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType ServiceAccount -RunLevel $runLevel
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    [void] (Register-ScheduledTask -TaskName $probe.Task -Action $action -Principal $principal -Settings $settings -Force)
    Start-ScheduledTask -TaskName $probe.Task
    return $probe
}

# Wacht op het uitvoerbestand van een meting en ruimt de taak of het proces op. Geeft het resultaat of $null.
function Wait-LiveProbe {
    param($Probe, [int] $TimeoutSeconds = 60)
    $result = $null
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if ([System.IO.File]::Exists($Probe.Out)) {
            try { $result = ([System.IO.File]::ReadAllText($Probe.Out) | ConvertFrom-Json); break }
            catch { $result = $null }
        }
        Start-Sleep -Milliseconds 500
    }
    if ($null -ne $Probe.Task) {
        Stop-ScheduledTask -TaskName $Probe.Task -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $Probe.Task -Confirm:$false -ErrorAction SilentlyContinue
    }
    if ($null -ne $Probe.Process) {
        try { if (-not $Probe.Process.HasExited) { $Probe.Process.Kill() } } catch { Write-Verbose 'proces was al klaar' }
    }
    return $result
}

function Get-LiveProbeValue {
    param($Result, [string] $Name)
    if ($null -eq $Result) { return 'no-result' }
    $property = $Result.PSObject.Properties[$Name]
    if ($null -eq $property) { return 'no-value' }
    return [string] $property.Value
}

function Format-LiveProbe {
    param($Result)
    if ($null -eq $Result) { return 'geen resultaat' }
    $problem = Get-LiveProbeValue -Result $Result -Name 'error'
    if ($problem -ne 'no-value') { return ('sid=' + (Get-LiveProbeValue -Result $Result -Name 'sid') + ' fout=' + $problem) }
    if ((Get-LiveProbeValue -Result $Result -Name 'mode') -eq 'selfcheck') {
        return ('sid={0} ok={1} code={2} detail={3}' -f (Get-LiveProbeValue -Result $Result -Name 'sid'), (Get-LiveProbeValue -Result $Result -Name 'ok'), (Get-LiveProbeValue -Result $Result -Name 'code'), (Get-LiveProbeValue -Result $Result -Name 'detail'))
    }
    return ('sid={0} wire80={1} wire32526={2} imds80={3}' -f (Get-LiveProbeValue -Result $Result -Name 'sid'), (Get-LiveProbeValue -Result $Result -Name 'wire80'), (Get-LiveProbeValue -Result $Result -Name 'wire32526'), (Get-LiveProbeValue -Result $Result -Name 'imds80'))
}

function Get-LiveAgentLogLength {
    if (-not [System.IO.File]::Exists($agentLogPath)) { return [long] -1 }
    try { return ([System.IO.FileInfo] $agentLogPath).Length } catch { return [long] -1 }
}

# Het aantal regels met 'forbidden by its access permissions' dat de agent sinds From in zijn eigen logboek schreef; -1 als het
# logboek er niet is of niet te lezen.
function Get-LiveAgentLogForbidden {
    param([long] $From)
    if ($From -lt 0 -or -not [System.IO.File]::Exists($agentLogPath)) { return -1 }
    try {
        $stream = New-Object System.IO.FileStream($agentLogPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($stream.Length -lt $From) { return -1 }
            [void] $stream.Seek($From, [System.IO.SeekOrigin]::Begin)
            $reader = New-Object System.IO.StreamReader($stream)
            $text = $reader.ReadToEnd()
        }
        finally {
            $stream.Dispose()
        }
        return ([regex]::Matches($text, 'forbidden by its access permissions')).Count
    }
    catch {
        return -1
    }
}

# Security 5156 (toegestaan) en 5157 (geblokkeerd) voor verkeer naar de WireServer en de metadata-service sinds Since, per
# programma. Een proces van de agent is een programma onder C:\WindowsAzure.
function Get-LiveFilterEvents {
    param([datetime] $Since)
    $iso = $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($address in @('168.63.129.16', '169.254.169.254')) {
        $xpath = "*[System[(EventID=5156 or EventID=5157) and TimeCreated[@SystemTime>='" + $iso + "']]] and *[EventData[Data[@Name='DestAddress']='" + $address + "']]"
        $events = @(Get-WinEvent -LogName Security -FilterXPath $xpath -ErrorAction SilentlyContinue)
        foreach ($record in $events) {
            $xml = [xml] $record.ToXml()
            $data = @{}
            foreach ($item in @($xml.Event.EventData.Data)) { $data[[string] $item.Name] = [string] $item.InnerText }
            $application = ''
            if ($data.ContainsKey('Application')) { $application = $data['Application'].ToLowerInvariant() }
            $port = ''
            if ($data.ContainsKey('DestPort')) { $port = $data['DestPort'] }
            $found.Add([pscustomobject]@{ Id = [int] $record.Id; Application = $application; Program = [System.IO.Path]::GetFileName($application); Address = $address; Port = $port; Agent = $application.Contains('\windowsazure\') })
        }
    }
    return $found.ToArray()
}

function Format-LiveEvents {
    param($Events)
    $groups = @{}
    foreach ($entry in @($Events)) {
        $key = ('{0} {1} -> {2}:{3}' -f $entry.Id, $entry.Program, $entry.Address, $entry.Port)
        if (-not $groups.ContainsKey($key)) { $groups[$key] = 0 }
        $groups[$key]++
    }
    return @($groups.Keys | Sort-Object | ForEach-Object { '{0} x{1}' -f $_, $groups[$_] })
}

# Een meting van een venster waarin uitgaand dicht is (of, als baseline, open): vier gebruikers proberen de WireServer en de
# metadata-service, de eigen controle draait als SYSTEM, en de gebeurtenissen en het logboek van de agent worden gelezen.
# Het resultaat wordt alleen verzameld en gemeld; de toetsen komen daarna (een fout in een meting mag het terugdraaien niet
# verstoren).
function Measure-LiveWindow {
    param([string] $Label, [switch] $Baseline, [int] $EventWaitSeconds = 20)
    # Een lege DNS-cache dwingt echte DNS-verzoeken af, zodat de DNS-regels van base.json meetellen in de eigen controle.
    [void] (Invoke-LiveNative -File 'ipconfig.exe' -Arguments @('/flushdns'))
    $started = (Get-Date).AddSeconds(-1)
    $logFrom = Get-LiveAgentLogLength
    $probes = New-Object System.Collections.Generic.List[object]
    foreach ($who in @('SYSTEM', 'LOCAL SERVICE', 'NETWORK SERVICE', 'ADMIN')) {
        if ($Baseline -and ($who -eq 'LOCAL SERVICE' -or $who -eq 'NETWORK SERVICE')) { continue }
        $probes.Add((Start-LiveProbe -Who $who))
    }
    $probes.Add((Start-LiveProbe -Who 'SYSTEM' -Mode 'selfcheck'))
    $results = @{}
    foreach ($probe in $probes) { $results[$probe.Who + '/' + $probe.Mode] = Wait-LiveProbe -Probe $probe }
    foreach ($key in @($results.Keys | Sort-Object)) { Write-Measurement ($Label + ': ' + $key + ' ' + (Format-LiveProbe -Result $results[$key])) }

    $events = @()
    if (-not $Baseline) {
        try {
            $deadline = (Get-Date).AddSeconds($EventWaitSeconds)
            while ($true) {
                $events = @(Get-LiveFilterEvents -Since $started)
                $agentAllowed = @($events | Where-Object { $_.Agent -and $_.Id -eq 5156 }).Count
                if ($agentAllowed -gt 0 -or (Get-Date) -ge $deadline) { break }
                Start-Sleep -Seconds 4
            }
            foreach ($line in @(Format-LiveEvents -Events $events)) { Write-Measurement ($Label + ': Security ' + $line) }
            if ($events.Count -eq 0) { Write-Measurement ($Label + ': geen Security 5156 of 5157 gezien (de controle van het Filtering Platform staat mogelijk niet aan)') }
            $forbidden = Get-LiveAgentLogForbidden -From $logFrom
            Write-Measurement ($Label + ': WaAppAgent.log: ' + $forbidden + ' regels met forbidden by its access permissions in het venster (-1 is niet te lezen)')
        }
        catch {
            Write-Measurement ($Label + ': de gebeurtenissen of het logboek van de agent waren niet te lezen: ' + $_.Exception.Message)
        }
    }
    return [pscustomobject]@{ Label = $Label; Results = $results; Events = $events }
}

# De toetsen op een venster. Baseline is de meting met uitgaand open: wat daar verbonden is, moet voor SYSTEM ook bij uitgaand
# dicht verbonden zijn; wat de WireServer niet beantwoordt (timeout) is geen fout van de firewall.
function Assert-LiveWindow {
    param($Window, $Baseline, [string] $Name)
    $label = $Name + ': '
    $system = $Window.Results['SYSTEM/connect']
    Assert-Equal 'S-1-5-18' (Get-LiveProbeValue -Result $system -Name 'sid') ($label + 'de meting als SYSTEM draaide echt als SYSTEM')
    foreach ($field in @('wire80', 'wire32526', 'imds80')) {
        $value = Get-LiveProbeValue -Result $system -Name $field
        $base = Get-LiveProbeValue -Result $Baseline.Results['SYSTEM/connect'] -Name $field
        Assert-True ($value -ne 'blocked' -and $value -ne 'no-result' -and $value -ne 'no-value') ($label + 'SYSTEM wordt niet geblokkeerd voor ' + $field + ' (kreeg ' + $value + ')')
        if ($base -eq 'connected') { Assert-Equal 'connected' $value ($label + 'SYSTEM bereikt ' + $field + ' zoals zonder dichte firewall') }
    }
    $expectedSid = @{ 'LOCAL SERVICE' = 'S-1-5-19'; 'NETWORK SERVICE' = 'S-1-5-20' }
    foreach ($who in @('LOCAL SERVICE', 'NETWORK SERVICE', 'ADMIN')) {
        $result = $Window.Results[$who + '/connect']
        $sid = Get-LiveProbeValue -Result $result -Name 'sid'
        if ($expectedSid.ContainsKey($who)) { Assert-Equal $expectedSid[$who] $sid ($label + 'de meting als ' + $who + ' draaide echt als dat account') }
        else { Assert-True (@('S-1-5-18', 'S-1-5-19', 'S-1-5-20') -notcontains $sid -and $sid.StartsWith('S-1-5-21-')) ($label + 'de meting van de beheerder draait niet als een systeemaccount (' + $sid + ')') }
        foreach ($field in @('wire80', 'wire32526', 'imds80')) {
            Assert-Equal 'blocked' (Get-LiveProbeValue -Result $result -Name $field) ($label + $who + ' wordt voor ' + $field + ' geblokkeerd (alleen SYSTEM heeft een toestaanregel)')
        }
    }
    $blockedAgent = @($Window.Events | Where-Object { $_.Agent -and $_.Id -eq 5157 })
    Assert-Equal 0 $blockedAgent.Count ($label + 'geen enkele verbinding van de agent (een programma onder C:\WindowsAzure) is geblokkeerd')
    $allowedAgent = @($Window.Events | Where-Object { $_.Agent -and $_.Id -eq 5156 }).Count
    if ($allowedAgent -gt 0) { Write-Measurement ($label + 'de agent kreeg ' + $allowedAgent + ' verbindingen naar de WireServer of de metadata-service door (Security 5156)') }
    else { Write-Measurement ($label + 'de agent deed in het venster geen verbinding naar de WireServer of de metadata-service: dat deel is NIET gemeten') }
    $systemEvents = @($Window.Events | Where-Object { $_.Program -eq 'powershell.exe' -and $_.Id -eq 5156 }).Count
    $blockedPowerShell = @($Window.Events | Where-Object { $_.Program -eq 'powershell.exe' -and $_.Id -eq 5157 }).Count
    Write-Measurement ($label + 'Security: powershell.exe toegestaan x' + $systemEvents + ', geblokkeerd x' + $blockedPowerShell)
}

function New-LiveKeepStep {
    param([string] $Name, [string[]] $Address)
    return [pscustomobject]@{
        Operation = 'CreateRule'; Name = $Name; DisplayName = $Name
        Description = 'live test: laat het overige IPv4-verkeer van de runner door'
        Direction = 'Outbound'; Action = 'Allow'; Protocol = 'Any'
        RemoteAddress = [string[]] $Address; RemotePort = [string[]] @()
        Service = $null; Program = $null; LocalUser = $null; Hosts = [string[]] @(); Profile = 'Any'; Enabled = 'True'
    }
}

# Het plan van base.json zonder RemoveForeignRules: de regels van RISE, de compensatieregels en uitgaand dicht. Inkomend en
# Enabled blijven zoals ze zijn.
function New-LiveClosingPlan {
    param($BasePlan, $ProfilesBefore)
    $plan = New-Object System.Collections.Generic.List[object]
    # Deze test hangt niet af van de trefwoorden van Windows (een runner is geen Windows 11; Live-FirewallKeywords meet die): een regel met een host
    # krijgt hier de adressen van de nepresolver als vaste adressen, zoals de plannen van voor de trefwoorden.
    # Eerst toewijzen: ConvertTo-LiveLiteralPlan geeft een lijst met een komma terug, en @(...) daaromheen maakt daar een element van.
    $literal = ConvertTo-LiveLiteralPlan -Plan @($BasePlan) -Addresses $fakeAddresses
    foreach ($step in $literal) {
        if (@('RemoveRiseRules', 'CreateRule') -ccontains [string] $step.Operation) { $plan.Add($step) }
    }
    $plan.Add((New-LiveKeepStep -Name 'rise-live-keep-1' -Address @('0.0.0.0-168.63.129.15')))
    $plan.Add((New-LiveKeepStep -Name 'rise-live-keep-2' -Address @('168.63.129.17-169.254.169.253')))
    $plan.Add((New-LiveKeepStep -Name 'rise-live-keep-3' -Address @('169.254.169.255-255.255.255.255')))
    foreach ($item in @($ProfilesBefore)) {
        $plan.Add([pscustomobject]@{ Operation = 'SetProfile'; Name = $item.Name; Enabled = 'True'; DefaultInboundAction = $item.In; DefaultOutboundAction = 'Block' })
    }
    return $plan.ToArray()
}

# De bewaker: een taak als SYSTEM die uitgaand na Seconds seconden terugzet en de regels van RISE weghaalt, los van dit script.
function Register-LiveWatchdog {
    param([int] $Seconds, $ProfilesBefore)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('$ErrorActionPreference = ''Continue''')
    foreach ($item in @($ProfilesBefore)) {
        $lines.Add('Set-NetFirewallProfile -Name ' + $item.Name + ' -Enabled ' + $item.Enabled + ' -DefaultOutboundAction ' + $item.Out)
    }
    $lines.Add('Get-NetFirewallRule -Name ''rise-*'' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue')
    $scriptPath = Join-Path $workDirectory 'watchdog.ps1'
    [System.IO.File]::WriteAllText($scriptPath, ($lines -join "`r`n"), [System.Text.Encoding]::ASCII)
    $action = New-ScheduledTaskAction -Execute $powershell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddSeconds($Seconds))
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    [void] (Register-ScheduledTask -TaskName 'rise-live-watchdog' -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force)
}

function Remove-LiveWatchdog {
    Unregister-ScheduledTask -TaskName 'rise-live-watchdog' -Confirm:$false -ErrorAction SilentlyContinue
}

# Het plan van RISE (base.json) zoals first-boot.ps1 het maakt; hier zonder RemoveForeignRules. De hosts (activering en
# certificaten) krijgen een nepresolver met adressen uit 10.200.0.0/16: de regels worden alleen aangemaakt, niet gebruikt.
$rules = @(Get-RiseFirewallRules -Directory $firewallDirectory)
$fakeAddresses = @{}
$number = 0
foreach ($hostName in @($rules | ForEach-Object { $_.hosts } | Sort-Object -Unique)) {
    $number++
    $fakeAddresses[[string] $hostName] = @(('10.200.{0}.1' -f $number), ('10.200.{0}.2' -f $number))
}
$resolver = { param($HostName) return $fakeAddresses[$HostName] }.GetNewClosure()
$basePlan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
$baseCreate = @($basePlan | Where-Object { $_.Operation -ceq 'CreateRule' })

$profilesBefore = @(Get-LiveProfiles)
$activeBefore = @(Get-LiveProfiles -Store 'ActiveStore')
$foreignBefore = @(Get-LiveRuleNames | Where-Object { $_ -notlike 'rise-*' })
$riseBefore = @(Get-LiveRuleNames -Filter 'rise-*')
$auditBefore = Get-LiveAudit
$closingPlan = New-LiveClosingPlan -BasePlan $basePlan -ProfilesBefore $profilesBefore
Write-Measurement ('start: profielen (opgeslagen) ' + (Format-LiveProfiles -Profiles $profilesBefore))
Write-Measurement ('start: profielen (actief) ' + (Format-LiveProfiles -Profiles $activeBefore) + '; ' + $foreignBefore.Count + ' vreemde regels; ' + $riseBefore.Count + ' regels van RISE; audit Filtering Platform: ' + $auditBefore)
Write-Measurement ('het plan heeft ' + $closingPlan.Count + ' stappen: ' + $baseCreate.Count + ' regels van RISE, 3 compensatieregels en 3 profielen; de agent: ' + $agentLogPath + ' bestaat ' + [System.IO.File]::Exists($agentLogPath))

try {
    [void] [System.IO.Directory]::CreateDirectory($workDirectory)
    $acl = Invoke-LiveNative -File 'icacls.exe' -Arguments @($workDirectory, '/grant', '*S-1-5-18:(OI)(CI)F', '*S-1-5-19:(OI)(CI)M', '*S-1-5-20:(OI)(CI)M', '*S-1-5-32-544:(OI)(CI)F')
    if ($acl.Exit -ne 0) { throw ('icacls kon de werkmap niet openstellen voor de meetaccounts: ' + ($acl.Output -join ' ')) }
    [System.IO.File]::WriteAllText($probeScript, $probeText, [System.Text.Encoding]::ASCII)
    $tokens = $null
    $errors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseFile($probeScript, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw ('het meetscript parseert niet: ' + $errors[0].Message) }
    $auditOk = Set-LiveAudit -Success $true -Failure $true
    Write-Measurement ('de controle van het Filtering Platform aangezet: ' + $auditOk)

    Invoke-ImageTest -Name 'Live: netsh advfirewall export en import (de momentopname van de transactie) zetten verwijderde en gewijzigde regels terug; gemeten wat een import met een extra regel doet' -Action {
        Assert-Equal 0 $riseBefore.Count 'er zijn nog geen regels van RISE'
        $backend = & $policyModule { New-RiseFirewallBackend }
        New-NetFirewallRule -Name 'liveclosing-allow' -DisplayName 'liveclosing-allow' -Direction Outbound -Action Allow -Protocol TCP -RemoteAddress '192.0.2.1' -RemotePort 443 | Out-Null
        New-NetFirewallRule -Name 'liveclosing-block' -DisplayName 'liveclosing-block' -Direction Outbound -Action Block -Protocol UDP -RemoteAddress '192.0.2.2' -RemotePort 9 | Out-Null
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        & $backend.Export $snapshotPath
        $exportMilliseconds = $watch.ElapsedMilliseconds
        Assert-True ([System.IO.File]::Exists($snapshotPath) -and ([System.IO.FileInfo] $snapshotPath).Length -gt 0) 'het momentopnamebestand bestaat'
        Remove-NetFirewallRule -Name 'liveclosing-allow'
        Set-NetFirewallRule -Name 'liveclosing-block' -Enabled False
        New-NetFirewallRule -Name 'liveclosing-extra' -DisplayName 'liveclosing-extra' -Direction Outbound -Action Allow -Protocol TCP -RemoteAddress '192.0.2.3' -RemotePort 443 | Out-Null
        $watch.Restart()
        & $backend.Import $snapshotPath
        $importMilliseconds = $watch.ElapsedMilliseconds
        $allowBack = ($null -ne (Get-NetFirewallRule -Name 'liveclosing-allow' -ErrorAction SilentlyContinue))
        $blockEnabled = ([string] (Get-NetFirewallRule -Name 'liveclosing-block' -ErrorAction SilentlyContinue).Enabled -eq 'True')
        $extraStays = ($null -ne (Get-NetFirewallRule -Name 'liveclosing-extra' -ErrorAction SilentlyContinue))
        Write-Measurement ('export duurde ' + $exportMilliseconds + ' ms en import ' + $importMilliseconds + ' ms bij ' + $foreignBefore.Count + ' vreemde regels')
        Write-Measurement ('import: een verwijderde regel is terug ' + $allowBack + '; een uitgezette regel staat weer aan ' + $blockEnabled + '; een regel die niet in de momentopname stond blijft ' + $extraStays + ' (True is samenvoegen, False is vervangen)')
        Assert-True $allowBack 'een regel die na de momentopname is verwijderd, komt terug'
        Assert-True $blockEnabled 'een regel die na de momentopname is uitgezet, staat weer aan'
        Assert-Equal (Format-LiveProfiles -Profiles $profilesBefore) (Format-LiveProfiles -Profiles (Get-LiveProfiles)) 'de profielen zijn gelijk gebleven'
        & $backend.Discard $snapshotPath
        Assert-True (-not [System.IO.File]::Exists($snapshotPath)) 'Discard haalt de momentopname weg'
        Get-NetFirewallRule -Name 'liveclosing-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
        Assert-Equal 0 @(Get-NetFirewallRule -Name 'liveclosing-*' -ErrorAction SilentlyContinue).Count 'de proefregels zijn weg'
    }

    $baseline = $null
    Invoke-ImageTest -Name 'Live: zonder dichte firewall zijn de WireServer en de metadata-service voor SYSTEM en de beheerder gemeten, en de eigen controle als SYSTEM' -Action {
        $script:baselineWindow = Measure-LiveWindow -Label 'baseline' -Baseline
        $systemBase = $script:baselineWindow.Results['SYSTEM/connect']
        Assert-Equal 'S-1-5-18' (Get-LiveProbeValue -Result $systemBase -Name 'sid') 'de meting als SYSTEM draaide echt als SYSTEM'
        foreach ($who in @('SYSTEM', 'ADMIN')) {
            $result = $script:baselineWindow.Results[$who + '/connect']
            foreach ($field in @('wire80', 'wire32526', 'imds80')) {
                Assert-True ((Get-LiveProbeValue -Result $result -Name $field) -ne 'blocked') ('zonder dichte firewall wordt ' + $who + ' niet geblokkeerd voor ' + $field)
            }
        }
    }
    $baseline = $script:baselineWindow

    Invoke-ImageTest -Name 'Live: een mislukte controle na het dichtzetten draait de firewall terug (regels, profielen en momentopname) en geeft firewall-agent-unreachable; in het venster liet SYSTEM de WireServer wel door en een gewone gebruiker niet' -Action {
        $namesBefore = @(Get-LiveRuleNames)
        $state = @{ Window = $null; Error = $null; Seconds = 0 }
        $verify = {
            try { $state.Window = Measure-LiveWindow -Label 'venster 1' }
            catch { $state.Error = [string] $_.Exception.Message }
            return [pscustomobject]@{ Ok = $false; Code = 'firewall-agent-unreachable'; Detail = 'de toets laat de controle mislukken om het terugdraaien te meten' }
        }.GetNewClosure()
        Register-LiveWatchdog -Seconds 150 -ProfilesBefore $profilesBefore
        $thrown = $null
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try { $null = Invoke-RiseFirewallPlan -Plan $closingPlan -Apply -Verify $verify -SnapshotPath $snapshotPath }
        catch { $thrown = [string] $_.Exception.Message }
        $watch.Stop()
        Remove-LiveWatchdog
        Write-Measurement ('venster 1: het plan, de meting en het terugdraaien duurden samen ' + $watch.ElapsedMilliseconds + ' ms; de transactie meldde: ' + $thrown)

        Assert-True ($null -eq $state.Error) ('de meting in het venster mislukte niet: ' + $state.Error)
        Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-agent-unreachable: ') -and $thrown.EndsWith('(de firewall is teruggedraaid)')) ('de transactie meldt de code en dat de firewall is teruggedraaid (kreeg: ' + $thrown + ')')
        Assert-True ($null -ne $state.Window) 'er is in het venster gemeten'
        Assert-Equal (Format-LiveProfiles -Profiles $profilesBefore) (Format-LiveProfiles -Profiles (Get-LiveProfiles)) 'de opgeslagen profielen zijn terug zoals ze waren'
        Assert-Equal (Format-LiveProfiles -Profiles $activeBefore) (Format-LiveProfiles -Profiles (Get-LiveProfiles -Store 'ActiveStore')) 'de actieve profielen zijn terug zoals ze waren'
        $namesAfter = @(Get-LiveRuleNames)
        Assert-Equal 0 @($namesAfter | Where-Object { $_ -like 'rise-*' }).Count 'geen regel van RISE of compensatieregel blijft staan'
        Assert-Equal 0 @($namesBefore | Where-Object { $namesAfter -notcontains $_ }).Count 'geen regel is verdwenen'
        Assert-True (-not [System.IO.File]::Exists($snapshotPath)) 'de momentopname is weggehaald'
        Assert-LiveWindow -Window $state.Window -Baseline $baseline -Name 'venster 1'
        $after = Measure-LiveWindow -Label 'na het terugdraaien' -Baseline
        foreach ($field in @('wire80', 'wire32526', 'imds80')) {
            Assert-True ((Get-LiveProbeValue -Result $after.Results['ADMIN/connect'] -Name $field) -ne 'blocked') ('na het terugdraaien wordt de beheerder niet meer geblokkeerd voor ' + $field)
        }
    }

    Invoke-ImageTest -Name 'Live: een geslaagde controle (de eigen controle als SYSTEM) laat de firewall dicht; SYSTEM bereikt de WireServer en de metadata-service, een gewone gebruiker, LOCAL SERVICE en NETWORK SERVICE niet' -Action {
        $state = @{ Window = $null; Error = $null; Verdict = $null }
        $verify = {
            try {
                $state.Window = Measure-LiveWindow -Label 'venster 2'
                $state.Verdict = $state.Window.Results['SYSTEM/selfcheck']
            }
            catch { $state.Error = [string] $_.Exception.Message }
            if ($null -ne $state.Error -or $null -eq $state.Verdict) { return [pscustomobject]@{ Ok = $false; Code = 'firewall-apply-failed'; Detail = 'geen uitkomst van de eigen controle' } }
            $ok = ((Get-LiveProbeValue -Result $state.Verdict -Name 'ok') -eq 'True')
            return [pscustomobject]@{ Ok = $ok; Code = (Get-LiveProbeValue -Result $state.Verdict -Name 'code'); Detail = (Get-LiveProbeValue -Result $state.Verdict -Name 'detail') }
        }.GetNewClosure()
        $selfBaseOk = ((Get-LiveProbeValue -Result $baseline.Results['SYSTEM/selfcheck'] -Name 'ok') -eq 'True')
        Register-LiveWatchdog -Seconds 180 -ProfilesBefore $profilesBefore
        $thrown = $null
        $lines = @()
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try { $lines = @(Invoke-RiseFirewallPlan -Plan $closingPlan -Apply -Verify $verify -SnapshotPath $snapshotPath) }
        catch { $thrown = [string] $_.Exception.Message }
        $watch.Stop()
        Write-Measurement ('venster 2: het plan en de meting duurden samen ' + $watch.ElapsedMilliseconds + ' ms; ' + $(if ($null -eq $thrown) { 'de transactie slaagde' } else { 'de transactie meldde: ' + $thrown }))
        foreach ($line in $lines) { Write-Measurement ('venster 2: transactie: ' + $line) }
        try {
            Assert-True ($null -eq $state.Error) ('de meting in het venster mislukte niet: ' + $state.Error)
            Assert-True ($null -ne $state.Window) 'er is in het venster gemeten'
            Assert-LiveWindow -Window $state.Window -Baseline $baseline -Name 'venster 2'
            if ($selfBaseOk) {
                Assert-True ($null -eq $thrown) ('de eigen controle als SYSTEM slaagt onder de dichte firewall, dus de transactie slaagt (kreeg: ' + $thrown + ')')
            }
            else {
                Write-Measurement 'de eigen controle slaagde ook zonder dichte firewall niet: de uitkomst van de transactie is hier NIET beoordeeld'
            }
            if ($null -eq $thrown) {
                Assert-True ($lines.Count -ge 3 -and $lines[0].StartsWith('momentopname: ')) 'de transactie begint met de momentopname'
                Assert-Equal 1 @($lines | Where-Object { $_.StartsWith('controle: ') }).Count 'en meldt de controle'
                Assert-True (-not [System.IO.File]::Exists($snapshotPath)) 'de momentopname is weggehaald na een geslaagde transactie'
                foreach ($store in @('PersistentStore', 'ActiveStore')) {
                    foreach ($item in @(Get-LiveProfiles -Store $store)) {
                        Assert-Equal 'Block' $item.Out ('uitgaand staat dicht voor ' + $item.Name + ' (' + $store + ')')
                    }
                }
                $expectedNames = @($baseCreate | ForEach-Object { [string] $_.Name }) + @('rise-live-keep-1', 'rise-live-keep-2', 'rise-live-keep-3')
                Assert-Equal (($expectedNames | Sort-Object) -join ',') ((Get-LiveRuleNames -Filter 'rise-*') -join ',') 'precies de regels van het plan staan er'
                $committed = Measure-LiveWindow -Label 'na de transactie'
                Assert-LiveWindow -Window $committed -Baseline $baseline -Name 'na de transactie'
            }
        }
        finally {
            Remove-LiveWatchdog
        }
    }
}
finally {
    foreach ($item in $profilesBefore) {
        try { Set-NetFirewallProfile -Name $item.Name -Enabled $item.Enabled -DefaultOutboundAction $item.Out -ErrorAction Stop }
        catch { ('WAARSCHUWING: profiel ' + $item.Name + ' niet teruggezet: ' + $_.Exception.Message) | Out-Host }
    }
    Remove-LiveWatchdog
    Get-NetFirewallRule -Name 'rise-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    Get-NetFirewallRule -Name 'liveclosing-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    foreach ($task in @(Get-ScheduledTask -TaskName 'rise-live-*' -ErrorAction SilentlyContinue)) {
        Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    Restore-LiveAudit -Setting $auditBefore
    if (Test-Path -LiteralPath $workDirectory) { Remove-Item -LiteralPath $workDirectory -Recurse -Force -ErrorAction SilentlyContinue }
}

Invoke-ImageTest -Name 'Live: na het opruimen zijn de profielen, de regels en de controle van het Filtering Platform zoals ze waren' -Action {
    Assert-Equal (Format-LiveProfiles -Profiles $profilesBefore) (Format-LiveProfiles -Profiles (Get-LiveProfiles)) 'de opgeslagen profielen'
    Assert-Equal (Format-LiveProfiles -Profiles $activeBefore) (Format-LiveProfiles -Profiles (Get-LiveProfiles -Store 'ActiveStore')) 'de actieve profielen'
    Assert-Equal 0 @(Get-LiveRuleNames -Filter 'rise-*').Count 'geen regels van RISE'
    Assert-Equal 0 @(Get-LiveRuleNames -Filter 'liveclosing-*').Count 'geen proefregels'
    $foreignAfter = @(Get-LiveRuleNames | Where-Object { $_ -notlike 'rise-*' })
    Assert-Equal 0 @($foreignBefore | Where-Object { $foreignAfter -notcontains $_ }).Count 'geen vreemde regel is verdwenen'
    Assert-Equal 0 @(Get-ScheduledTask -TaskName 'rise-live-*' -ErrorAction SilentlyContinue).Count 'geen taken van deze test'
    Assert-Equal ([string] $auditBefore) ([string] (Get-LiveAudit)) 'de controle van het Filtering Platform'
    Assert-True (-not (Test-Path -LiteralPath $workDirectory)) 'de werkmap is weg'
}

Write-TestSummary
