Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'RiseCommon.psm1')
Import-Module (Join-Path $PSScriptRoot 'RiseProof.psm1')

# The AVD phase of the VM-creation proof (P-16). It turns VMs that the proof placed over several
# sizes and regions into hosts of one Azure Virtual Desktop host pool, and shows that they register,
# stay healthy after a restart and can be drained. Everything goes through Invoke-RiseAz, so the
# tests run it with a fake az. Design: avd-proof/P16-ontwerp-v1.1 (private record).
#
# Secrets: the registration token lives in one local variable of Invoke-ProofAvd. It is registered
# as a secret of the run the moment it exists, goes to a VM only as a protected parameter of a Run
# Command, is revoked as soon as the hosts registered, and is never printed. Nothing here prints an
# answer of Azure, a body or an ID: only counts, names of our own and allow-listed values.

$script:ComputeApiVersion = '2024-07-01'
$script:ExtensionName = 'AADLoginForWindows'
# The registration is tried again under another name when the Run Command ended without a single fact (it never ran its script):
# 'rise-avd-join', then 'rise-avd-join-b' up to 'rise-avd-join-f'. No name has 'agent' in it: in run 51896765050 the handler started the
# registration six times, under names with 'agent', and PowerShell refused it every time, while Run Commands under other names started.
$script:RunCommandNames = @('rise-avd-join') + @('b', 'c', 'd', 'e', 'f' | ForEach-Object { "rise-avd-join-$_" })
# After a refused registration the script policy of PowerShell is read (rise-avd-policy) and harmless Run Commands say what in the combination
# of the script text and its argument is refused (see Invoke-ProofAvdRegistrationControls). That happens after the chain: every Run Command
# costs the VM agent time, and run 51910559200 made about ten of them in front of the restart, after which az vm restart took more than
# eight minutes.
$script:PolicyRunCommandName = 'rise-avd-policy'
$script:ControlBodyProtectedRunCommand = 'rise-avd-bodyp'
$script:ControlBodyShortRunCommand = 'rise-avd-bodys'
$script:ControlTinyMandatoryRunCommand = 'rise-avd-tinym'
# The made-up values of the protected parameters of the controls: one as long as a registration token and with the same characters
# (letters, digits, '-', '_' and '.' between three parts), one short; no secret.
$script:ControlProtectedValue = ('Zx9Qm3Tp-_' * 30) + '.' + ('Kd4Wn7Vc-_' * 70) + '.' + ('Ab3Zq_' * 60)
$script:ControlShortValue = 'Zx9Qm3Tp-_' * 4
$script:FirstRunCommandName = 'rise-avd-first'
# The wait for the proof of the boot canary after the restart that follows the first start (guest\Wait-AppLockerProof.ps1), under
# its own name per attempt: 'rise-avd-settle1', 'rise-avd-settle2' ...
$script:SettleRunCommandName = 'rise-avd-settle'
$script:SettleWaitSeconds = 600
$script:SettleMaxAttempts = 8
$script:CheckRunCommandName = 'rise-avd-check'
$script:CiRunCommandName = 'rise-avd-ci'
# The Code Integrity log is 1 MB and circular by default: the events about the AVD components, which come after the
# first start, would push out older ones. One line with a native command and cmdlets, so that it also runs in
# Constrained Language Mode. The size is the one that the image asks for (64 MB).
$script:CiLogScript = @'
$null = & (Join-Path $env:SystemRoot 'System32\wevtutil.exe') sl 'Microsoft-Windows-CodeIntegrity/Operational' '/ms:67108864' 2>&1
if ($LASTEXITCODE -eq 0) { Write-Output 'rise.cilog=on' } else { Write-Output 'rise.cilog=failed' }
'@
$script:CiChunkChars = 3000
$script:CiMaxXmlChars = 64000000
# The export of the whole log (scope all) takes bigger chunks (Run Command returns at most 4096 bytes) and only as many as
# fit before the deadline: a chunk is one Run Command of about 40 to 45 seconds (measured), and some time stays for the rest.
$script:CiAllChunkChars = 3900
$script:CiSecondsPerChunk = 45
$script:CiReserveSeconds = 180
# What a host without a heartbeat gets first, in the repair measurement: a restart of the boot loader service (which restarts
# the agent) and, when the agent service stays down, a start of it. Cmdlets only.
$script:RestartAgentScript = @'
$ErrorActionPreference = 'Stop'
try {
    Restart-Service -Name 'RDAgentBootLoader' -Force
    $agent = Get-Service -Name 'RdAgent' -ErrorAction SilentlyContinue
    if ($null -ne $agent -and [string] $agent.Status -ne 'Running') { Start-Service -Name 'RdAgent' }
    Write-Output 'rise.fixservice=restarted'
}
catch {
    Write-Output 'rise.fixservice=failed'
}
'@
# Upper bound of what a NAT gateway and a Standard public IP cost together per hour: the list price
# of a NAT gateway is about 0.045 USD and of the address 0.005 USD. The data volume is negligible.
$script:EgressUsdPerHourPerRegion = [decimal] 0.06
# The service domains of Microsoft whose names may appear in a report of a failed check. A tenant domain
# (contoso.onmicrosoft.com) or the name of a VM is not in it.
$script:ServiceDomainPattern = '(?:^|\.)(?:microsoft\.com|windows\.net|azureedge\.net|microsoftonline\.com|azure\.com|azure\.net|windowsazure\.com|digicert\.com|windowsupdate\.com|msftconnecttest\.com|msocsp\.com|msauth\.net|live\.com|office\.com|windows\.com|trafficmanager\.net|azure-dns\.com|azure-dns\.net|sfx\.ms|aka\.ms|microsoft)$'

function Write-ProofAvdLog {
    param(
        [AllowNull()]
        [string] $Message
    )

    Write-Host (Protect-RiseText -Text $Message)
}

function New-ProofAvdNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^r[0-9]{1,14}a[0-9]{1,3}$')]
        [string] $RunTag
    )

    return [pscustomobject]@{
        ResourceGroup = "rg-riseproof-$RunTag-avd"
        HostPool = "rise-hp-$RunTag"
        ApplicationGroup = "rise-dag-$RunTag"
        Workspace = "rise-ws-$RunTag"
    }
}

function New-ProofAvdState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Requested,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $ApiVersion
    )

    return [pscustomobject]@{
        Requested = $Requested
        Region = $Region
        ApiVersion = $ApiVersion
        Passed = $false
        Verdict = 'De AVD-fase is niet uitgevoerd.'
        Hosts = @()
        EgressRegions = @()
        Phases = [ordered]@{}
        TokenRevoked = $false
        LeftBehindDevices = @()
        PossibleDevices = @()
        Inventory = $null
        EgressStartedUtc = $null
        RiseProfileId = ''
        AgentInstall = 'script'
        RestartGate = 'none'
        CiSigners = $null
        # Minutes that the host was registered, and minutes since its restart, when the audit events were fetched (with a wait).
        CiSoak = $null
        Notes = [System.Collections.Generic.List[string]]::new()
    }
}

function Get-ProofAvdLockdownProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Facts
    )

    # Did the lockdown of a RISE image really apply on this VM? From the facts of the guest check: the
    # first start must have ended with success, and the firewall must block outbound by default on all
    # three profiles. An empty answer means yes; otherwise a short text says what is the matter. A run on
    # a RISE image without a lockdown says nothing about a closed firewall, and must never pass as if it did.
    if ($null -eq $Facts -or $Facts -isnot [System.Collections.IDictionary]) {
        return 'geen meting van de eerste start en de firewall'
    }
    $problems = [System.Collections.Generic.List[string]]::new()
    $result = if ($Facts.Contains('fbresult')) { [string] $Facts['fbresult'] } else { 'onbekend' }
    if ($result -cne 'success') {
        $why = if ($Facts.Contains('fbfailure') -and $Facts['fbfailure'] -ne 'none') { " ($($Facts['fbfailure']))" } else { '' }
        $problems.Add("eerste start van het image: $result$why")
    }
    $outbound = if ($Facts.Contains('fwout')) { [string] $Facts['fwout'] } else { 'onbekend' }
    if ($outbound -cne 'Block-Block-Block') {
        $problems.Add("firewall standaard uitgaand: $outbound")
    }
    return ($problems -join '; ')
}

function Get-ProofAvdEgressCost {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $RegionCount,

        [Parameter(Mandatory)]
        [double] $Hours
    )

    if ($RegionCount -lt 1 -or $Hours -le 0) {
        return [decimal] 0
    }
    return [math]::Round(
        $script:EgressUsdPerHourPerRegion * [decimal] $RegionCount * [decimal] $Hours,
        2)
}

function Get-ProofAvdVmId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [object] $Vm
    )

    return "/subscriptions/$SubscriptionId/resourceGroups/$($Vm.ResourceGroup)" +
        "/providers/Microsoft.Compute/virtualMachines/$($Vm.Name)"
}

function Select-ProofAvdHosts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Vms,

        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int] $Count
    )

    # Cover as many regions as possible, then as many different sizes in a region, then fill up.
    # The choice is deterministic: the same VMs always give the same hosts.
    $pool = @($Vms | Sort-Object { $_.Region }, { $_.VmSize }, { $_.Name })
    $chosen = [System.Collections.Generic.List[object]]::new()
    $regions = @{}
    $combinations = @{}
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        if (-not $regions.ContainsKey($vm.Region)) {
            $regions[$vm.Region] = $true
            $combinations["$($vm.Region)|$($vm.VmSize)"] = $true
            $chosen.Add($vm)
        }
    }
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        $combination = "$($vm.Region)|$($vm.VmSize)"
        if (-not $combinations.ContainsKey($combination) -and -not $chosen.Contains($vm)) {
            $combinations[$combination] = $true
            $chosen.Add($vm)
        }
    }
    foreach ($vm in $pool) {
        if ($chosen.Count -ge $Count) {
            break
        }
        if (-not $chosen.Contains($vm)) {
            $chosen.Add($vm)
        }
    }
    return @($chosen | Sort-Object { $_.Name })
}

function Assert-ProofAvdRegion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Region,

        [Parameter(Mandatory)]
        [string[]] $ProviderLocations,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $AllowedLocations
    )

    # A person designates the region of the AVD objects; there is no default. The messages
    # never repeat the input: they reach the public log.
    $name = $Region.Trim().ToLowerInvariant()
    if ($name -notmatch '^[a-z]{4,30}[0-9]{0,2}$') {
        throw 'avd_region heeft niet de vorm van een regionaam: kleine letters, hooguit twee cijfers aan het eind.'
    }
    if ($name -notin @($ProviderLocations)) {
        throw 'In de aangewezen regio kan Microsoft.DesktopVirtualization geen host pools maken. Kies een regio waar AVD-objecten bestaan, bijvoorbeeld northeurope of uksouth.'
    }
    if ($name -notin @($AllowedLocations)) {
        throw 'Het beleid met de toegestane regio''s staat de aangewezen AVD-regio niet toe.'
    }
    return $name
}

function Get-ProofAvdProviderLocations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(0, 3600)]
        [int] $RegisterTimeoutSeconds = 600
    )

    $arguments = @('provider', 'show', '--namespace', 'Microsoft.DesktopVirtualization', '--output', 'json')
    $show = Invoke-RiseAzJson -Arguments $arguments -SubscriptionId $SubscriptionId -AllowFailure
    if (-not $show.Success) {
        throw 'De resource provider Microsoft.DesktopVirtualization is niet te lezen.'
    }
    if ((Get-ProofValue -InputObject $show.Data -Name 'registrationState') -ne 'Registered') {
        Write-ProofAvdLog 'De resource provider Microsoft.DesktopVirtualization is nog niet geregistreerd; de proef registreert hem.'
        $register = Invoke-RiseAz `
            -Arguments @('provider', 'register', '--namespace', 'Microsoft.DesktopVirtualization', '--wait') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds $RegisterTimeoutSeconds
        if (-not $register.Success) {
            throw 'Het registreren van de resource provider Microsoft.DesktopVirtualization mislukte.'
        }
        $show = Invoke-RiseAzJson -Arguments $arguments -SubscriptionId $SubscriptionId -AllowFailure
        if (-not $show.Success -or
            (Get-ProofValue -InputObject $show.Data -Name 'registrationState') -ne 'Registered') {
            throw 'De resource provider Microsoft.DesktopVirtualization staat na het registreren niet op Registered.'
        }
    }
    $type = @(
        @(Get-ProofValue -InputObject $show.Data -Name 'resourceTypes' -Default @()) |
            Where-Object { (Get-ProofValue -InputObject $_ -Name 'resourceType' -Default '') -eq 'hostPools' }
    ) | Select-Object -First 1
    $locations = @(
        @(Get-ProofValue -InputObject $type -Name 'locations' -Default @()) |
            ForEach-Object { ([string] $_).ToLowerInvariant() -replace '\s', '' } |
            Where-Object { $_ }
    )
    if ($locations.Count -eq 0) {
        throw 'Microsoft.DesktopVirtualization noemt geen regio''s voor host pools.'
    }
    return $locations
}

function ConvertFrom-ProofAvdFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    # The guest script prints `rise.<name>=<value>` lines. Only a line of exactly that shape
    # counts, and only short values: nothing else of the output is ever used or shown.
    $facts = @{}
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        $match = [regex]::Match(
            $line,
            '^\s*rise\.(?<name>[a-z]{2,20})=(?<value>[A-Za-z0-9._-]{1,60})\s*$')
        if ($match.Success) {
            $facts[$match.Groups['name'].Value] = $match.Groups['value'].Value
        }
    }
    return $facts
}

function Test-ProofAvdSessionHostMatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $SessionHost,

        [Parameter(Mandatory)]
        [object] $HostItem
    )

    # By the resource ID of the VM, which the agent reports. When Azure gives a resource ID it must be
    # ours: a session host with the right name but another VM is not ours. Only when Azure gives no
    # resource ID yet, the computer name in the name of the session host decides.
    $properties = Get-ProofValue -InputObject $SessionHost -Name 'properties'
    $resourceId = [string] (Get-ProofValue -InputObject $properties -Name 'resourceId' -Default '')
    if ($resourceId) {
        return ($resourceId -ieq $HostItem.VmId)
    }
    $leaf = ([string] (Get-ProofValue -InputObject $SessionHost -Name 'name' -Default '')).Split('/')[-1].Split('.')[0]
    return ($leaf -ieq $HostItem.ComputerName)
}

function Get-ProofAvdUnmatchedCount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $SessionHosts,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts
    )

    # How many session hosts in the pool are none of our hosts.
    return @(
        @($SessionHosts) | Where-Object {
            $sessionHost = $_
            @($Hosts | Where-Object { Test-ProofAvdSessionHostMatch -SessionHost $sessionHost -HostItem $_ }).Count -eq 0
        }
    ).Count
}

function Get-ProofAvdHostStates {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $SessionHosts,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts
    )

    # Matches the session hosts of the answer to our hosts (see Test-ProofAvdSessionHostMatch).
    foreach ($item in $Hosts) {
        $match = @(
            @($SessionHosts) | Where-Object { Test-ProofAvdSessionHostMatch -SessionHost $_ -HostItem $item }
        ) | Select-Object -First 1
        if ($null -eq $match) {
            [pscustomobject]@{
                ComputerName = $item.ComputerName
                Found = $false
                Status = '-'
                FailedChecks = @()
                FailedDetails = @()
                FailedCheckedUtc = $null
                AgentVersion = ''
                UpdateState = ''
                Heartbeat = $null
                StatusTimestamp = $null
                Checks = ''
                UrlsCheckOk = $false
                AllowNewSession = $null
                Id = ''
            }
            continue
        }
        $properties = Get-ProofValue -InputObject $match -Name 'properties'
        $failed = @(
            @(Get-ProofValue -InputObject $properties -Name 'sessionHostHealthCheckResults' -Default @()) |
                Where-Object { (Get-ProofValue -InputObject $_ -Name 'healthCheckResult' -Default '') -eq 'HealthCheckFailed' } |
                ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'healthCheckName' -Default '') } |
                Where-Object { $_ -match '^[A-Za-z0-9]{3,60}$' }
        )
        # What Azure says about a failed check: the code, the Microsoft service addresses in the message
        # (for example the address that a URL check could not reach) and when the check ran. Nothing else
        # of the text is ever used.
        $checkedAt = [System.Collections.Generic.List[datetime]]::new()
        $details = @(
            foreach ($check in @(Get-ProofValue -InputObject $properties -Name 'sessionHostHealthCheckResults' -Default @())) {
                if ((Get-ProofValue -InputObject $check -Name 'healthCheckResult' -Default '') -ne 'HealthCheckFailed') {
                    continue
                }
                $checkName = [string] (Get-ProofValue -InputObject $check -Name 'healthCheckName' -Default '')
                if ($checkName -notmatch '^[A-Za-z0-9]{3,60}$') {
                    continue
                }
                $info = Get-ProofValue -InputObject $check -Name 'additionalFailureDetails'
                $code = [string] (Get-ProofValue -InputObject $info -Name 'errorCode' -Default '')
                $serviceHosts = @(Get-ProofAvdServiceHosts -Text ([string] (Get-ProofValue -InputObject $info -Name 'message' -Default '')))
                $stamp = [datetimeoffset]::MinValue
                if ([datetimeoffset]::TryParse(
                        [string] (Get-ProofValue -InputObject $info -Name 'lastHealthCheckDateTime' -Default ''),
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::AssumeUniversal,
                        [ref] $stamp)) {
                    $checkedAt.Add($stamp.UtcDateTime)
                }
                $text = $checkName
                if ($code -match '^-?[0-9]{1,10}$') {
                    $text += " (code $code)"
                }
                if ($serviceHosts.Count -gt 0) {
                    $text += ': ' + ($serviceHosts -join ', ')
                }
                $text
            }
        )
        $heartbeat = $null
        $beat = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse(
                [string] (Get-ProofValue -InputObject $properties -Name 'lastHeartBeat' -Default ''),
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref] $beat)) {
            $heartbeat = $beat.UtcDateTime
        }
        $reported = $null
        $reportedAt = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse(
                [string] (Get-ProofValue -InputObject $properties -Name 'statusTimestamp' -Default ''),
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal,
                [ref] $reportedAt)) {
            $reported = $reportedAt.UtcDateTime
        }
        $status = [string] (Get-ProofValue -InputObject $properties -Name 'status' -Default '-')
        # Every check that the AVD service lists, with its result (ok, fail or unk), and whether the check of the URLs succeeded.
        $checkList = @(
            foreach ($check in @(Get-ProofValue -InputObject $properties -Name 'sessionHostHealthCheckResults' -Default @())) {
                $checkName = [string] (Get-ProofValue -InputObject $check -Name 'healthCheckName' -Default '')
                if ($checkName -notmatch '^[A-Za-z0-9]{3,60}$') {
                    continue
                }
                $checkResult = [string] (Get-ProofValue -InputObject $check -Name 'healthCheckResult' -Default '')
                $short = $(switch ($checkResult) { 'HealthCheckSucceeded' { 'ok' } 'HealthCheckFailed' { 'fail' } default { 'unk' } })
                "$checkName=$short"
            }
        ) | Select-Object -First 14
        $agentVersion = [string] (Get-ProofValue -InputObject $properties -Name 'agentVersion' -Default '')
        $updateState = [string] (Get-ProofValue -InputObject $properties -Name 'updateState' -Default '')
        [pscustomobject]@{
            ComputerName = $item.ComputerName
            Found = $true
            Status = $(if ($status -match '^[A-Za-z]{3,40}$') { $status } else { 'onbekend' })
            FailedChecks = $failed
            FailedDetails = $details
            FailedCheckedUtc = $(if ($checkedAt.Count -gt 0) { ($checkedAt | Measure-Object -Maximum).Maximum } else { $null })
            AgentVersion = $(if ($agentVersion -match '^[0-9.]{1,30}$') { $agentVersion } else { '' })
            UpdateState = $(if ($updateState -match '^[A-Za-z]{3,30}$') { $updateState } else { '' })
            Heartbeat = $heartbeat
            StatusTimestamp = $reported
            Checks = ($checkList -join ',')
            UrlsCheckOk = (@($checkList | Where-Object { $_ -ceq 'UrlsAccessibleCheck=ok' }).Count -gt 0)
            AllowNewSession = Get-ProofValue -InputObject $properties -Name 'allowNewSession'
            Id = [string] (Get-ProofValue -InputObject $match -Name 'id' -Default '')
        }
    }
}

function Get-ProofAvdServiceHosts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    # The addresses of Microsoft services that a text names, at most four, in lower case. Only the
    # known service domains count: a name of the tenant (contoso.onmicrosoft.com) or of a VM never
    # passes, and nothing else of the text is ever used.
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @()
    }
    return @(
        [regex]::Matches(
            $Text,
            '(?i)(?<![A-Za-z0-9.-])[a-z0-9][a-z0-9-]{0,40}(?:\.[a-z0-9][a-z0-9-]{0,40}){1,5}(?![A-Za-z0-9-])') |
            ForEach-Object { $_.Value.ToLowerInvariant() } |
            Where-Object {
                $_.Length -le 60 -and $_ -match $script:ServiceDomainPattern
            } |
            Select-Object -Unique -First 4
    )
}

function Test-ProofAvdRestartGateSettled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $HostState,

        [Parameter(Mandatory)]
        [double] $WaitedSeconds,

        [Parameter(Mandatory)]
        [double] $MinimumSeconds
    )

    # Is a host calm enough to be restarted? It must be Available without a failed check, and the AVD service must list the
    # check of the URLs as succeeded; if the service never lists a check that succeeded, the minimum wait has to pass instead.
    if (-not [bool] $HostState.Found -or $HostState.Status -ne 'Available' -or @($HostState.FailedChecks).Count -gt 0) {
        return $false
    }
    return ([bool] $HostState.UrlsCheckOk -or $WaitedSeconds -ge $MinimumSeconds)
}

function Wait-ProofAvdCondition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Condition,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # Polls until the condition holds, the budget of this wait ends, or the deadline of the whole
    # proof passes, whichever comes first. The condition returns a bool as its last output. After the
    # deadline of the whole proof no call is made at all, so that the cleanup gets the time that is
    # left; a sleep never runs past the end of the budget.
    $end = [datetime]::UtcNow.AddMinutes($TimeoutMinutes)
    if ($end -gt $DeadlineUtc) {
        $end = $DeadlineUtc
    }
    while ($true) {
        if ([datetime]::UtcNow -ge $DeadlineUtc) {
            return $false
        }
        $output = @(& $Condition)
        if ($output.Count -gt 0 -and [bool] $output[-1]) {
            return $true
        }
        $now = [datetime]::UtcNow
        if ($now -ge $end) {
            return $false
        }
        if ($PollSeconds -gt 0) {
            $left = ($end - $now).TotalSeconds
            Start-Sleep -Milliseconds ([int] ([math]::Min($PollSeconds, $left) * 1000))
        }
    }
}

function Stop-ProofAvdHostsAtDeadline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string[]] $Stages,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [Parameter(Mandatory)]
        [string] $What
    )

    # After the deadline of the whole proof no new step starts: the hosts that still wait for this
    # step stop here, with the reason, and the cleanup gets the time that is left.
    if ([datetime]::UtcNow -lt $DeadlineUtc) {
        return 0
    }
    $stopped = 0
    foreach ($item in @($Hosts | Where-Object { $_.Stage -in $Stages })) {
        $item.Failure = "${What}: tijdslimiet van de hele proef bereikt"
        $item.Stage = 'failed'
        $stopped++
    }
    return $stopped
}

function Restart-ProofAvdVms {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(1, 3600)]
        [int] $TimeoutSeconds = 900
    )

    # `az vm restart` waits for the restart operation. A plain REST POST answers 202 at once and says
    # nothing about the moment that the VM is back, so a heartbeat from a VM that has not restarted
    # yet could pass for proof of a restart. The completion time of the operation is the cutoff for
    # the heartbeat of that VM. In the pipeline the restarts run next to each other, as jobs; with a
    # fake az (a function, which a job cannot see) they run one after the other.
    $results = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Hosts) {
        if ($item.Vm.ResourceGroup -notmatch '^[A-Za-z0-9._()-]{1,90}$' -or $item.VmName -notmatch '^[A-Za-z0-9-]{1,64}$') {
            throw 'Een VM heeft een naam of groep met een andere vorm dan verwacht.'
        }
    }
    $azCommand = Get-Command 'az' -ErrorAction SilentlyContinue
    if ($null -ne $azCommand -and $azCommand.CommandType -eq 'Application') {
        $jobs = @{}
        foreach ($item in $Hosts) {
            $jobs[$item.VmName] = Start-Job `
                -ArgumentList $item.Vm.ResourceGroup, $item.VmName, $SubscriptionId `
                -ScriptBlock {
                    param($Group, $Name, $Subscription)
                    $previous = $ErrorActionPreference
                    try {
                        $ErrorActionPreference = 'Continue'
                        $null = @(& az vm restart --resource-group $Group --name $Name --subscription $Subscription --output none 2>&1)
                    }
                    finally {
                        $ErrorActionPreference = $previous
                    }
                    # No exit code at all (az did not even start) is a failure, not a success.
                    if ($null -eq $global:LASTEXITCODE) { 1 } else { [int] $global:LASTEXITCODE }
                }
        }
        $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
        $pending = [System.Collections.Generic.List[string]]::new()
        foreach ($name in @($jobs.Keys)) {
            $pending.Add($name)
        }
        while ($pending.Count -gt 0 -and [datetime]::UtcNow -lt $deadline) {
            foreach ($name in @($pending)) {
                $job = $jobs[$name]
                if ($job.State -in @('Running', 'NotStarted')) {
                    continue
                }
                $exit = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)
                Remove-Job -Job $job -Force
                $results.Add([pscustomobject]@{
                    VmName = $name
                    Success = ($exit.Count -gt 0 -and [int] $exit[-1] -eq 0)
                    CompletedUtc = [datetime]::UtcNow
                })
                [void] $pending.Remove($name)
            }
            if ($pending.Count -gt 0) {
                Start-Sleep -Seconds 2
            }
        }
        foreach ($name in @($pending)) {
            Stop-Job -Job $jobs[$name]
            Remove-Job -Job $jobs[$name] -Force
            $results.Add([pscustomobject]@{ VmName = $name; Success = $false; CompletedUtc = [datetime]::UtcNow })
        }
        return @($results)
    }
    foreach ($item in $Hosts) {
        $restart = Invoke-RiseAz `
            -Arguments @('vm', 'restart', '--resource-group', $item.Vm.ResourceGroup, '--name', $item.VmName, '--output', 'none') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        $results.Add([pscustomobject]@{
            VmName = $item.VmName
            Success = $restart.Success
            CompletedUtc = [datetime]::UtcNow
        })
    }
    return @($results)
}

function New-ProofAvdParametersJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Values
    )

    $parameters = [ordered]@{}
    foreach ($key in $Values.Keys) {
        $parameters[$key] = @{ value = $Values[$key] }
    }
    return ConvertTo-Json -Depth 8 -InputObject ([ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $parameters
    })
}

function Submit-ProofAvdDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $TemplatePath,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Values,

        [Parameter(Mandatory)]
        [string] $SubscriptionId
    )

    $parameterArgument = New-RiseJsonArgument -Json (New-ProofAvdParametersJson -Values $Values)
    $submit = Invoke-RiseAz `
        -Arguments @(
            'deployment', 'group', 'create',
            '--resource-group', $ResourceGroup,
            '--name', $Name,
            '--template-file', $TemplatePath,
            '--parameters', $parameterArgument,
            '--no-wait',
            '--output', 'none'
        ) `
        -SubscriptionId $SubscriptionId `
        -AllowFailure `
        -TimeoutSeconds 180
    if (-not $submit.Success) {
        throw "De deployment '$Name' kon niet worden gestart: $(Get-ProofFailureReason -Text $submit.FailureText)."
    }
}

function Wait-ProofAvdDeployments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Items,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # Items: @{ Group; Name }. Returns the failures as text without IDs: one entry per failed deployment.
    $done = @{}
    $failures = [System.Collections.Generic.List[string]]::new()
    $finished = Wait-ProofAvdCondition `
        -TimeoutMinutes $TimeoutMinutes `
        -DeadlineUtc $DeadlineUtc `
        -PollSeconds $PollSeconds `
        -Condition {
            foreach ($item in $Items) {
                if ($done.ContainsKey($item.Name)) {
                    continue
                }
                $show = Invoke-RiseAzJson `
                    -Arguments @(
                        'deployment', 'group', 'show',
                        '--resource-group', $item.Group,
                        '--name', $item.Name,
                        '--output', 'json'
                    ) `
                    -SubscriptionId $SubscriptionId `
                    -AllowFailure
                if (-not $show.Success) {
                    continue
                }
                $properties = Get-ProofValue -InputObject $show.Data -Name 'properties'
                $state = [string] (Get-ProofValue -InputObject $properties -Name 'provisioningState' -Default '')
                if ($state -eq 'Succeeded') {
                    $done[$item.Name] = $true
                }
                elseif ($state -in @('Failed', 'Canceled')) {
                    $done[$item.Name] = $true
                    $errorText = ConvertTo-Json `
                        -InputObject (Get-ProofValue -InputObject $properties -Name 'error') `
                        -Depth 12 `
                        -Compress
                    $failures.Add("$($item.Name): $(Get-ProofFailureReason -Text $errorText)")
                }
            }
            return ($done.Count -ge @($Items).Count)
        }
    if (-not $finished) {
        foreach ($item in $Items) {
            if (-not $done.ContainsKey($item.Name)) {
                $failures.Add("$($item.Name): niet klaar binnen de tijd")
            }
        }
    }
    return @($failures)
}

function ConvertFrom-ProofAvdBootTime {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [hashtable] $Facts
    )

    # The boot time that the guest script reports, in seconds since 1 January 1970 (UTC), or $null.
    if ($null -eq $Facts -or -not $Facts.ContainsKey('boottime')) {
        return $null
    }
    $seconds = [long] 0
    if ([long]::TryParse(
            [string] $Facts['boottime'],
            [System.Globalization.NumberStyles]::None,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [ref] $seconds) -and $seconds -gt 1000000000 -and $seconds -lt 4000000000) {
        return [DateTimeOffset]::FromUnixTimeSeconds($seconds).UtcDateTime
    }
    return $null
}

function ConvertTo-ProofAvdSafeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [AllowNull()]
        [string] $Secret = '',

        [ValidateRange(10, 1000)]
        [int] $MaxLength = 200
    )

    # A short, single-line, ASCII version of a text that a VM wrote (an error stream, a message of the Run Command handler) and
    # that is shown in the summary: the secret itself, anything that looks like a token or a long key, identifiers, mail
    # addresses and private addresses are masked, and a workflow command (a line that starts with two colons) cannot form.
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }
    $safe = [string] $Text
    if ($Secret -and $Secret.Length -ge 8) {
        $safe = $safe.Replace($Secret, '<token>')
    }
    $safe = Protect-RiseText -Text $safe
    $safe = [regex]::Replace($safe, '[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]{8,})?', '<token>')
    $safe = [regex]::Replace($safe, '[A-Za-z0-9+/=_-]{32,}', '<lang>')
    $safe = [regex]::Replace($safe, '(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}', '<mail>')
    $safe = [regex]::Replace($safe, '\b(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}\b', '<ip>')
    $safe = [regex]::Replace($safe, '(?i)([A-Z]:\\Users\\)[^\\\s]+', '${1}<user>')
    $safe = [regex]::Replace($safe, '\s+', ' ')
    $safe = [regex]::Replace($safe, '[^\x20-\x7E]', '?')
    $safe = $safe.Replace('::', ': :').Trim()
    if ($safe.Length -gt $MaxLength) {
        $safe = $safe.Substring(0, $MaxLength) + '...'
    }
    return $safe
}

function Get-ProofAvdRunCommandStart {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $View
    )

    # The moment that the script of a Run Command started, by the clock of the VM (UTC), or $null.
    if ($null -eq $View) {
        return $null
    }
    $started = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse(
            [string] (Get-ProofValue -InputObject $View -Name 'startTime' -Default ''),
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal,
            [ref] $started)) {
        return $started.UtcDateTime
    }
    return $null
}

function Get-ProofAvdRunCommandDetail {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $View,

        [AllowNull()]
        [string] $Secret = '',

        [AllowNull()]
        [object] $RestartDoneUtc = $null
    )

    # What a Run Command says about itself when it did not end well: the exit code, when it started (seconds after the end of the
    # restart of the VM, when that is known: the VM had been up about that long plus the time that the restart still took),
    # how long it ran, the message of the handler, the start of the error stream and, when the script printed no fact at all,
    # of the output. Short, single-line and masked (ConvertTo-ProofAvdSafeText). Without this a Run Command that fails before
    # its script runs says nothing but Failed.
    if ($null -eq $View) {
        return 'geen uitvoeringsgegevens van het Run Command'
    }
    $parts = [System.Collections.Generic.List[string]]::new()
    $exit = [string] (Get-ProofValue -InputObject $View -Name 'exitCode' -Default '')
    if ($exit -match '^-?[0-9]{1,10}$') {
        $parts.Add("exitcode $exit")
    }
    $startedUtc = Get-ProofAvdRunCommandStart -View $View
    if ($null -ne $startedUtc -and $RestartDoneUtc -is [datetime]) {
        $offset = [int] [math]::Round(($startedUtc - [datetime] $RestartDoneUtc).TotalSeconds)
        if ($offset -gt -3600 -and $offset -lt 36000) {
            $parts.Add("begon $offset s na het einde van de herstart")
        }
    }
    $started = [datetimeoffset]::MinValue
    $ended = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParse(
            [string] (Get-ProofValue -InputObject $View -Name 'startTime' -Default ''),
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal,
            [ref] $started) -and
        [datetimeoffset]::TryParse(
            [string] (Get-ProofValue -InputObject $View -Name 'endTime' -Default ''),
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::AssumeUniversal,
            [ref] $ended) -and $ended -ge $started) {
        $parts.Add("liep $([int] [math]::Round(($ended - $started).TotalSeconds)) s")
    }
    $message = ConvertTo-ProofAvdSafeText -Text ([string] (Get-ProofValue -InputObject $View -Name 'executionMessage' -Default '')) -Secret $Secret -MaxLength 120
    if ($message) {
        $parts.Add("melding: $message")
    }
    $errorText = ConvertTo-ProofAvdSafeText -Text ([string] (Get-ProofValue -InputObject $View -Name 'error' -Default '')) -Secret $Secret -MaxLength 240
    $parts.Add($(if ($errorText) { "foutstroom: $errorText" } else { 'foutstroom leeg' }))
    $output = [string] (Get-ProofValue -InputObject $View -Name 'output' -Default '')
    if ((ConvertFrom-ProofAvdFacts -Output $output).Count -eq 0) {
        $outputText = ConvertTo-ProofAvdSafeText -Text $output -Secret $Secret -MaxLength 160
        $parts.Add($(if ($outputText) { "uitvoer zonder feiten: $outputText" } else { 'uitvoer leeg' }))
    }
    return ($parts -join '; ')
}

function ConvertFrom-ProofAvdHandlerLog {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [AllowNull()]
        [string] $Secret = ''
    )

    # The lines of guest\Get-RunCommandLog.ps1: a header and lines of four kinds (f: a file that the Run Command handler left, o: the
    # start of one of its stdout or stderr files, p: a start of powershell.exe for a script file, l: a line of its logs). Only a line
    # of exactly one of these shapes counts, and each is masked once more here; at most 40 lines.
    $header = ''
    $rows = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-HANDLER-LOG dirs=(?<dirs>[0-9]{1,3})\s*$')
        if ($match.Success) {
            $header = "$($match.Groups['dirs'].Value) map(pen) van de Run Command-handler gevonden"
            continue
        }
        $match = [regex]::Match($line, '^(?<kind>[folp]) (?<rest>[ -~]{1,170})\s*$')
        if ($match.Success -and $rows.Count -lt 40) {
            $text = ConvertTo-ProofAvdSafeText -Text $match.Groups['rest'].Value -Secret $Secret -MaxLength 170
            if ($text) {
                $rows.Add("$($match.Groups['kind'].Value) $text")
            }
        }
    }
    return [pscustomobject]@{ Header = $header; Rows = @($rows) }
}

function Invoke-ProofAvdGuestCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $ScriptText,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [string] $Name = '',

        [ValidateRange(30, 3600)]
        [int] $ScriptTimeoutSeconds = 300,

        [hashtable] $ProtectedParameters = @{},

        [hashtable] $Parameters = @{}
    )

    # Asks every VM what it looks like from inside: one managed Run Command per VM, read until it ends, deleted again. The answer
    # per VM is a state, the allow-listed facts, the moment that the script started (StartedUtc, from the VM) and, when the Run
    # Command did not end well, a short masked detail. A Run Command that is deleted is deleted in the background: a call that
    # needs another one gives it a name of its own. Parameters are plain settings of the script (never a secret); protected
    # parameters are for the ones that are.
    $runName = $(if ($Name) { $Name } else { $script:CheckRunCommandName })
    $results = @{}
    $submitted = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Hosts) {
        $properties = @{
            source = @{ script = $ScriptText }
            asyncExecution = $true
            timeoutInSeconds = $ScriptTimeoutSeconds
        }
        if ($Parameters.Count -gt 0) {
            $properties['parameters'] = @(
                foreach ($key in @($Parameters.Keys)) {
                    @{ name = [string] $key; value = [string] $Parameters[$key] }
                }
            )
        }
        if ($ProtectedParameters.Count -gt 0) {
            $properties['protectedParameters'] = @(
                foreach ($key in @($ProtectedParameters.Keys)) {
                    @{ name = [string] $key; value = [string] $ProtectedParameters[$key] }
                }
            )
        }
        $put = Invoke-ProofAvdRest `
            -Method put -ResourceId "$($item.VmId)/runCommands/$runName" `
            -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
            -Body @{
                location = $item.Region
                properties = $properties
            } `
            -RetrySeconds $PollSeconds
        if ($put.Success) {
            $submitted.Add($item)
        }
        else {
            $results[$item.VmName] = [pscustomobject]@{
                State = 'niet gestart'; Facts = @{}; Output = ''; Reason = (Get-ProofFailureReason -Text $put.FailureText)
                Detail = (Get-ProofFailureReason -Text $put.FailureText)
            }
        }
    }
    [void] (Wait-ProofAvdCondition `
        -TimeoutMinutes $TimeoutMinutes -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
        -Condition {
            foreach ($item in @($submitted | Where-Object { -not $results.ContainsKey($_.VmName) })) {
                $get = Invoke-ProofAvdRest `
                    -Method get -ResourceId "$($item.VmId)/runCommands/$runName" `
                    -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                    -QueryParameters @('$expand=instanceView') -Attempts 1
                if (-not $get.Success) {
                    continue
                }
                $view = Get-ProofValue -InputObject (
                    Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'instanceView'
                $execution = [string] (Get-ProofValue -InputObject $view -Name 'executionState' -Default '')
                if ($execution -notin @('Succeeded', 'Failed', 'TimedOut', 'Canceled')) {
                    continue
                }
                $viewOutput = [string] (Get-ProofValue -InputObject $view -Name 'output' -Default '')
                $viewFacts = ConvertFrom-ProofAvdFacts -Output $viewOutput
                $results[$item.VmName] = [pscustomobject]@{
                    State = $execution
                    Facts = $viewFacts
                    Output = $viewOutput
                    Reason = ''
                    StartedUtc = Get-ProofAvdRunCommandStart -View $view
                    Detail = $(if ($execution -ne 'Succeeded' -or $viewFacts.Count -eq 0) { Get-ProofAvdRunCommandDetail -View $view -RestartDoneUtc (Get-ProofValue -InputObject $item -Name 'FirstRestartDoneUtc') } else { '' })
                }
            }
            return (@($submitted | Where-Object { -not $results.ContainsKey($_.VmName) }).Count -eq 0)
        })
    foreach ($item in $submitted) {
        if (-not $results.ContainsKey($item.VmName)) {
            $results[$item.VmName] = [pscustomobject]@{ State = 'tijdslimiet'; Facts = @{}; Output = ''; Reason = ''; Detail = 'niet klaar binnen de tijd' }
        }
        [void] (Invoke-ProofAvdRest `
            -Method delete -ResourceId "$($item.VmId)/runCommands/$runName" `
            -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
            -Attempts 2 -RetrySeconds $PollSeconds)
    }
    return $results
}

function ConvertTo-ProofAvdInlineScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Script,

        [Parameter(Mandatory)]
        [string] $Token
    )

    # The registration script with the token as the default of its parameter, for a handler that refuses a Run Command that has an argument
    # (run 51910559200: the token as a protected parameter gave no answer from the script, the same script with the token in its text
    # started on every host): the token is then in the text of the script, which is deleted with the Run Command after each attempt.
    # Nothing comes back for a token with an unusual character or a script of another shape: the caller then keeps a parameter.
    if ($Token -notmatch '^[A-Za-z0-9_.~+/=-]{20,4000}$') {
        return $null
    }
    $match = ([regex] '(?:\[Parameter\(Mandatory\)\]\s*)?\[string\]\s*\$RegistrationToken\s*,').Match($Script)
    $anchor = [regex]::Match($Script, '(?m)^Set-StrictMode -Version Latest[ \t]*\r?$')
    if (-not $match.Success -or -not $anchor.Success -or $anchor.Index -lt $match.Index) {
        return $null
    }
    # The file that the handler writes from this text holds the token as well: the script removes it first thing (the registration
    # script is dot-sourced, so $PSCommandPath is that file).
    $removal = "if (`$PSCommandPath) { Remove-Item -LiteralPath `$PSCommandPath -Force -ErrorAction SilentlyContinue }`n"
    return $Script.Substring(0, $match.Index) + "[string] `$RegistrationToken = '" + $Token + "'," +
        $Script.Substring($match.Index + $match.Length, $anchor.Index - ($match.Index + $match.Length)) + $removal + $Script.Substring($anchor.Index)
}

function Get-ProofAvdScriptPolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $ProofDirectory,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [double] $BudgetScale = 1
    )

    # The registration Run Command was refused on these hosts (it is deleted by now, and its script file with it): what does PowerShell
    # itself say about the language mode of the script files that the handler still has, and what did Code Integrity and AppLocker
    # write down about our scripts? In run 51910559200 (where the policy was read while the file of the refused Run Command was still
    # there) every file had the verdict Audit, the registration file too. One plain Run Command per host (guest\Get-ScriptPolicy.ps1);
    # the answer is a few lines per host, allow-listed facts only. Never a reason to fail the proof.
    if ($Hosts.Count -eq 0) {
        return
    }
    $policyText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-ScriptPolicy.ps1'))
    $answers = Invoke-ProofAvdGuestCheck `
        -Hosts $Hosts -SubscriptionId $SubscriptionId -ScriptText $policyText `
        -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
        -Name $script:PolicyRunCommandName -ScriptTimeoutSeconds 180
    foreach ($item in $Hosts) {
        $answer = $answers[$item.VmName]
        if ($null -eq $answer -or $answer.State -ne 'Succeeded' -or $answer.Facts.Count -eq 0) {
            $why = $(if ($null -eq $answer) { 'geen antwoord' } else { "$($answer.State): $($answer.Detail)" })
            $item.ScriptPolicy.Add("niet opgehaald ($why)")
            continue
        }
        $facts = $answer.Facts
        $value = { param([string] $Key) if ($facts.ContainsKey($Key)) { [string] $facts[$Key] } else { '-' } }
        $item.ScriptPolicy.Add(("systeem {0}; dit script {1}; een eigen klein script {2}; taalmodus van de sessie {3}" -f (& $value 'syspol'), (& $value 'selfpol'), (& $value 'tinypol'), (& $value 'langmode')))
        $files = [System.Collections.Generic.List[string]]::new()
        foreach ($letter in 'abcdefghijklmnop'.ToCharArray()) {
            $key = "sp$letter"
            if (-not $facts.ContainsKey($key)) {
                break
            }
            $match = [regex]::Match([string] $facts[$key], '^(?<leaf>.+)-(?<size>[0-9]{1,9})-(?<mode>[A-Za-z]{1,12})$')
            $files.Add($(if ($match.Success) { "$($match.Groups['leaf'].Value) ($($match.Groups['size'].Value) B): $($match.Groups['mode'].Value)" } else { [string] $facts[$key] }))
        }
        $item.ScriptPolicy.Add("scriptbestanden van de handler ($(& $value 'files')), nieuwste eerst: " + $(if ($files.Count -gt 0) { $files -join '; ' } else { 'geen' }))
        $item.ScriptPolicy.Add(("gebeurtenissen die een script van de proef noemen: Code Integrity 3076 {0}x, 3077 {1}x, 3089 {2}x; AppLocker MSI en Script 8028 {3}x, 8029 {4}x, 8037 {5}x, 8038 {6}x; scripts: {7}" -f `
            (& $value 'cia'), (& $value 'cib'), (& $value 'cic'), (& $value 'ala'), (& $value 'alb'), (& $value 'alc'), (& $value 'ald'), (& $value 'evnames')))
    }
}

function Invoke-ProofAvdRegistrationControls {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $ProofDirectory,

        [Parameter(Mandatory)]
        [string] $RegistrationScript,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [double] $BudgetScale = 1
    )

    # The registration Run Command was refused on these hosts: the handler started powershell.exe with -File and PowerShell said that it
    # cannot dot-source the script because it was defined in a different language mode. Run 51910559200 showed that a small script with a
    # long protected parameter starts, and that the text of the registration script (with [Parameter(Mandatory)]) does not start with an
    # argument but does without one. This runs after the chain and never in front of the restart (every Run Command costs the VM agent
    # time), and says what else in that combination is refused, with harmless Run Commands: (1) the text of the registration script
    # itself, with an exit in front of everything else so that nothing of it runs, and a protected parameter of the length of the token
    # (a made-up value shaped like a token), (2) that text with a short protected parameter, and (3) a small script with the attribute
    # [Parameter(Mandatory)] and the long protected parameter. Never a reason to fail the proof.
    if ($Hosts.Count -eq 0) {
        return
    }
    $tinyText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Control-Tiny.ps1'))
    $longValue = $script:ControlProtectedValue
    $shortValue = $script:ControlShortValue
    $controls = [System.Collections.Generic.List[object]]::new()
    $early = "Write-Output 'rise.ctlbody=started'`nif (`$RegistrationToken) { Write-Output ('rise.secretlen=' + `$RegistrationToken.Length) }`nexit 0`n"
    $anchor = [regex]::Match($RegistrationScript, '(?m)^Set-StrictMode -Version Latest[ \t]*\r?$')
    if ($anchor.Success) {
        $withExit = $RegistrationScript.Substring(0, $anchor.Index) + $early + $RegistrationScript.Substring($anchor.Index)
        $controls.Add(@{ Key = 'longarg'; Name = $script:ControlBodyProtectedRunCommand; Script = $withExit; Protected = @{ RegistrationToken = $longValue }; Fact = 'ctlbody'; Length = $longValue.Length
            Text = "de scripttekst van de registratie met een beschermde parameter van $($longValue.Length) tekens (een nepwaarde), waarvan niets wordt uitgevoerd" })
        $controls.Add(@{ Key = 'shortarg'; Name = $script:ControlBodyShortRunCommand; Script = $withExit; Protected = @{ RegistrationToken = $shortValue }; Fact = 'ctlbody'; Length = $shortValue.Length
            Text = "dezelfde scripttekst met een beschermde parameter van $($shortValue.Length) tekens" })
    }
    else {
        foreach ($item in $Hosts) {
            $item.RegisterControls.Add('de controles met de scripttekst van de registratie zijn niet uitgevoerd: het anker in het script ontbreekt')
        }
    }
    $tinyMandatory = ([regex] '\[string\]\s*\$Secret\s*=\s*''''').Replace($tinyText, '[Parameter(Mandatory)] [string] $Secret', 1)
    if ($tinyMandatory -ne $tinyText) {
        $controls.Add(@{ Key = 'tinymandatory'; Name = $script:ControlTinyMandatoryRunCommand; Script = $tinyMandatory; Protected = @{ Secret = $longValue }; Fact = 'ctl'; Length = $longValue.Length
            Text = "een klein script met [Parameter(Mandatory)] en een beschermde parameter van $($longValue.Length) tekens (een nepwaarde)" })
    }
    foreach ($control in $controls) {
        if ([datetime]::UtcNow -ge $DeadlineUtc) {
            break
        }
        $answers = Invoke-ProofAvdGuestCheck `
            -Hosts $Hosts -SubscriptionId $SubscriptionId -ScriptText $control.Script `
            -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Name $control.Name -ScriptTimeoutSeconds 120 -ProtectedParameters $control.Protected
        foreach ($item in $Hosts) {
            $answer = $answers[$item.VmName]
            $facts = $(if ($null -ne $answer) { $answer.Facts } else { @{} })
            if ($null -ne $answer -and $answer.State -eq 'Succeeded' -and $facts.ContainsKey($control.Fact) -and $facts[$control.Fact] -eq 'started') {
                $mode = $(if ($facts.ContainsKey('langmode')) { ", taalmodus $($facts['langmode'])" } else { '' })
                $received = $(if ($facts.ContainsKey('secretlen') -and $facts['secretlen'] -eq [string] $control.Length) { ', de parameter kwam heel aan' } else { ', de parameter kwam NIET heel aan' })
                $item.RegisterControls.Add("$($control.Text): gestart$mode$received")
                $item.ControlResults[$control.Key] = $true
            }
            else {
                $why = $(if ($null -eq $answer) { 'geen antwoord' } else { "$($answer.State): $($answer.Detail)" })
                $item.RegisterControls.Add("$($control.Text): niet gestart ($why)")
                $item.ControlResults[$control.Key] = $false
            }
        }
    }
}

function Get-ProofAvdVmView {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [ValidateRange(0, 300)]
        [int] $RetrySeconds = 10
    )

    # What Azure itself says about the VM: power state, provisioning state and the VM agent. Only
    # short values of a fixed shape reach the text.
    $get = Invoke-ProofAvdRest `
        -Method get -ResourceId $Item.VmId -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
        -QueryParameters @('$expand=instanceView') -Attempts 2 -RetrySeconds $RetrySeconds
    if (-not $get.Success) {
        return 'VM niet te lezen'
    }
    $view = Get-ProofValue -InputObject (Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'instanceView'
    $codes = @(
        @(Get-ProofValue -InputObject $view -Name 'statuses' -Default @()) |
            ForEach-Object { [string] (Get-ProofValue -InputObject $_ -Name 'code' -Default '') } |
            Where-Object { $_ -match '^[A-Za-z]{3,30}/[A-Za-z]{3,30}$' }
    )
    $agent = Get-ProofValue -InputObject $view -Name 'vmAgent'
    $agentStatus = [string] (Get-ProofValue -InputObject @(Get-ProofValue -InputObject $agent -Name 'statuses' -Default @())[0] -Name 'displayStatus' -Default '')
    if ($agentStatus -notmatch '^[A-Za-z ]{1,30}$') {
        $agentStatus = 'onbekend'
    }
    $agentVersion = [string] (Get-ProofValue -InputObject $agent -Name 'vmAgentVersion' -Default '')
    if ($agentVersion -notmatch '^[0-9.]{1,30}$') {
        $agentVersion = ''
    }
    return ("VM: $($codes -join ', '); VM-agent: $agentStatus $agentVersion").Trim()
}

function Format-ProofAvdSigned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [double] $Seconds
    )

    # Whole seconds with a plus or minus sign: +41, -31 or 0.
    return ('{0:+#;-#;0}' -f [int] [math]::Round($Seconds))
}

function Add-ProofAvdTimeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [object] $Current
    )

    # The restart as the AVD service shows it, one line per change, in seconds after the request to restart: the status, how old the
    # last heartbeat and the last status report are against the boot of the VM (a minus sign: from before the boot), and the state
    # of the agent update. It shows whether the service ever noticed the restart. At most twelve lines per host.
    if ($null -eq $Item.RestartStartedUtc -or @($Item.Timeline).Count -ge 12) {
        return
    }
    $reference = $(if ($null -ne $Item.BootUtc) { $Item.BootUtc } else { $Item.RestartStartedUtc })
    $beat = $(if ($null -ne $Current.Heartbeat) { 'hartslag ' + (Format-ProofAvdSigned -Seconds (($Current.Heartbeat - $reference).TotalSeconds)) + ' s' } else { 'geen hartslag bekend' })
    $report = $(if ($null -ne $Current.StatusTimestamp) { ', statusmelding ' + (Format-ProofAvdSigned -Seconds (($Current.StatusTimestamp - $reference).TotalSeconds)) + ' s' } else { '' })
    $update = $(if ($Current.UpdateState) { [string] $Current.UpdateState } else { '-' })
    $key = "$($Current.Status)|$beat|$report|$update"
    if ($key -eq $Item.TimelineKey) {
        return
    }
    $Item.TimelineKey = $key
    $since = [int] [math]::Round(([datetime]::UtcNow - $Item.RestartStartedUtc).TotalSeconds)
    $Item.Timeline.Add("+$since s: $($Current.Status), $beat$report, bijwerken $update")
}

function ConvertFrom-ProofAvdAgentEvents {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    # The list that guest\Get-AvdAgentEvents.ps1 prints, as lines for the summary. A line that does not have the exact shape of
    # the script is dropped: only numbers, fixed words and short texts of allowed characters get through.
    $sources = @{ w = 'WVD-Agent'; b = 'RDAgentBootLoader'; m = 'Windows Installer'; s = 'Service Control Manager'; a = 'AppLocker'; c = 'Code Integrity' }
    $levels = @{ E = 'fout'; W = 'waarschuwing'; I = 'informatie'; O = 'overig' }
    $counters = @{
        'applocker-exe' = 'AppLocker, EXE en DLL (gebeurtenissen 8003 en 8004)'
        'applocker-msi' = 'AppLocker, MSI en script (gebeurtenissen 8006 en 8007)'
        'ci-block' = 'Code Integrity, geblokkeerd (gebeurtenis 3077)'
    }
    $header = ''
    $urlCount = $null
    $urlTimes = [System.Collections.Generic.List[string]]::new()
    $rows = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        if ($rows.Count -ge 40) {
            break
        }
        $text = $line.Trim()
        if ($text -match '^RISE-AGENT-EVENTS boot=(?:[0-9]{14}|unknown) events=(?<events>[0-9]{1,6}) groups=(?<groups>[0-9]{1,4})$') {
            $header = "$($Matches['events']) gebeurtenis(sen) in $($Matches['groups']) groep(en)"
        }
        elseif ($text -match '^g (?<first>-?[0-9]{1,6}) (?<last>-?[0-9]{1,6}) (?<count>[0-9]{1,5}) (?<level>[EWIO]) (?<source>[wbmsac]) (?<id>[0-9]{1,6})(?: (?<text>[A-Za-z0-9 .,:;/()=<>_-]{0,80}))?$') {
            $first = Format-ProofAvdSigned -Seconds ([double] $Matches['first'])
            $last = Format-ProofAvdSigned -Seconds ([double] $Matches['last'])
            $when = $(if ($first -eq $last) { "$first s" } else { "$first tot $last s" })
            $detail = $(if ($Matches['text'] -and $Matches['text'].Trim()) { ': ' + $Matches['text'].Trim() } else { '' })
            $rows.Add("$when, $($Matches['count'])x $($levels[$Matches['level']]), $($sources[$Matches['source']]) $($Matches['id'])$detail")
        }
        elseif ($text -match '^p (?<name>RDAgent\.exe|RDAgentBootLoader\.exe|msiexec\.exe) (?<count>[0-9]{1,4}) (?<start>-?[0-9]{1,6})$') {
            $rows.Add($(if ([int] $Matches['count'] -gt 0) {
                "programma $($Matches['name']): $($Matches['count']) actief, het oudste gestart $(Format-ProofAvdSigned -Seconds ([double] $Matches['start'])) s"
            }
            else {
                "programma $($Matches['name']): niet actief"
            }))
        }
        elseif ($text -match '^n (?<name>applocker-exe|applocker-msi|ci-block) (?<count>-?[0-9]{1,5})$') {
            $rows.Add("$($counters[$Matches['name']]): $(if ([int] $Matches['count'] -lt 0) { 'het logboek was niet te lezen' } else { $Matches['count'] })")
        }
        elseif ($text -match '^u (?<count>-?[0-9]{1,4})$') {
            $urlCount = [int] $Matches['count']
        }
        elseif ($text -match '^v (?<seconds>-?[0-9]{1,7})$') {
            if ($urlTimes.Count -lt 12) {
                $urlTimes.Add("$(Format-ProofAvdSigned -Seconds ([double] $Matches['seconds'])) s")
            }
        }
    }
    if ($null -ne $urlCount) {
        $rows.Add($(if ($urlCount -lt 0) {
            'gebeurtenis 3701 van de agent (de bereikbare adressen) in de hele geschiedenis van het logboek: het logboek was niet te lezen'
        }
        elseif ($urlCount -eq 0) {
            'gebeurtenis 3701 van de agent (de bereikbare adressen) in de hele geschiedenis van het logboek: 0x'
        }
        else {
            "gebeurtenis 3701 van de agent (de bereikbare adressen) in de hele geschiedenis van het logboek: ${urlCount}x, op " + ($urlTimes -join ', ') + ' ten opzichte van het opstarten'
        }))
    }
    return [pscustomobject]@{ Header = $header; Rows = @($rows) }
}

function ConvertFrom-ProofAvdAppLockerEvents {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    # The list of guest\Get-AvdAppLockerEvents.ps1, as lines for the summary: what the policy in the registry says, how many events
    # of every number each AppLocker log has since the boot, and the paths that were (or would have been) blocked. A line that
    # does not have the exact shape of the script is dropped.
    $header = ''
    $enforcement = [System.Collections.Generic.List[string]]::new()
    $steps = [System.Collections.Generic.List[string]]::new()
    $pending = [System.Collections.Generic.List[string]]::new()
    $appliedCount = $null
    $appliedBase = ''
    $appliedTimes = [System.Collections.Generic.List[string]]::new()
    $counts = @{ e = [System.Collections.Generic.List[string]]::new(); m = [System.Collections.Generic.List[string]]::new() }
    $paths = [System.Collections.Generic.List[string]]::new()
    $enforcementNames = @{ '1' = 'gehandhaafd'; '0' = 'alleen audit'; 'none' = 'niet ingesteld' }
    $idNames = @{
        '8001' = 'beleid toegepast'; '8002' = 'toegestaan'; '8003' = 'audit: zou zijn geblokkeerd'; '8004' = 'geblokkeerd'
        '8005' = 'toegestaan'; '8006' = 'audit: zou zijn geblokkeerd'; '8007' = 'geblokkeerd'
    }
    $whoNames = @{ S = 'SYSTEM'; U = 'een andere gebruiker'; M = 'SYSTEM en anderen'; '?' = 'gebruiker onbekend' }
    $pathNames = @{ '8003' = 'EXE of DLL, audit'; '8004' = 'EXE of DLL, geblokkeerd'; '8006' = 'MSI of script, audit'; '8007' = 'MSI of script, geblokkeerd' }
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        $text = $line.Trim()
        if ($text -match '^RISE-APPLOCKER boot=(?:[0-9]{14}|unknown) mode=(?<mode>[A-Za-z]{3,30}) svc=(?<status>[A-Za-z]{3,20})-(?<start>[A-Za-z]{3,20})$') {
            $header = "Application Identity (AppIDSvc): $($Matches['status']), starttype $($Matches['start']); taalmodus van het script: $($Matches['mode'])"
        }
        elseif ($text -match '^r (?<name>Exe|Dll|Msi|Script|Appx) (?<mode>[0-9]{1,2}|none)$') {
            $label = $(if ($enforcementNames.ContainsKey($Matches['mode'])) { $enforcementNames[$Matches['mode']] } else { "waarde $($Matches['mode'])" })
            $enforcement.Add("$($Matches['name']) $label")
        }
        elseif ($text -match '^f (?<name>start|entra-join|profile|services|apply-profile|self-check) (?<seconds>-?[0-9]{1,7})$') {
            if ($Matches['name'] -ne 'start' -and $steps.Count -lt 8) {
                $steps.Add("$($Matches['name']) $(Format-ProofAvdSigned -Seconds ([double] $Matches['seconds']))")
            }
        }
        elseif ($text -match '^q (?<code>[a-z0-9-]{1,48})$') {
            if ($pending.Count -lt 6) {
                $pending.Add($Matches['code'])
            }
        }
        elseif ($text -match '^w (?<count>-?[0-9]{1,4})$') {
            $appliedCount = [int] $Matches['count']
        }
        elseif ($text -match '^t (?<base>[ob]) (?<seconds>-?[0-9]{1,7})$') {
            if ($appliedTimes.Count -lt 12) {
                $appliedBase = $Matches['base']
                $appliedTimes.Add("$(Format-ProofAvdSigned -Seconds ([double] $Matches['seconds'])) s")
            }
        }
        elseif ($text -match '^c (?<log>[em]) (?<id>800[1-7]) (?<count>[0-9]{1,5}|-1) (?<first>-?[0-9]{1,6}) (?<last>-?[0-9]{1,6})$') {
            $count = [int] $Matches['count']
            $label = "$($Matches['id']) ($($idNames[$Matches['id']]))"
            if ($count -lt 0) {
                $counts[$Matches['log']].Add("${label}: logboek niet te lezen")
            }
            elseif ($count -eq 0) {
                $counts[$Matches['log']].Add("${label}: 0x")
            }
            else {
                $first = Format-ProofAvdSigned -Seconds ([double] $Matches['first'])
                $last = Format-ProofAvdSigned -Seconds ([double] $Matches['last'])
                $counts[$Matches['log']].Add("${label}: ${count}x ($(if ($first -eq $last) { "$first s" } else { "$first tot $last s" }))")
            }
        }
        elseif ($text -match '^p (?<id>800[3467]) (?<count>[0-9]{1,5}) (?<who>[SUM?]) (?<path>[A-Za-z0-9 .,:;/()=<>_\\%$~+-]{1,81})$') {
            if ($paths.Count -lt 30) {
                $paths.Add("$($pathNames[$Matches['id']]): $($Matches['count'])x door $($whoNames[$Matches['who']]): $($Matches['path'].Trim())")
            }
        }
    }
    $rows = [System.Collections.Generic.List[string]]::new()
    if ($enforcement.Count -gt 0) {
        $rows.Add('beleid in het register (EnforcementMode): ' + ($enforcement -join ', '))
    }
    if ($steps.Count -gt 0) {
        $rows.Add('eerste start van het image (first-boot.json), seconden na het begin: ' + ($steps -join '; '))
    }
    if ($pending.Count -gt 0) {
        $rows.Add('pas na een herstart actief volgens first-boot.json: ' + ($pending -join ', '))
    }
    if ($null -ne $appliedCount) {
        $rows.Add($(if ($appliedCount -lt 0) {
            '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: logboek niet te lezen'
        }
        elseif ($appliedCount -eq 0) {
            '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: 0x'
        }
        else {
            "8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: ${appliedCount}x, op " + ($appliedTimes -join ', ') +
                $(if ($appliedBase -eq 'o') { ' na het begin van de eerste start' } else { ' na deze opstart (first-boot.json was niet te lezen)' })
        }))
    }
    if ($counts['e'].Count -gt 0) {
        $rows.Add('logboek EXE en DLL: ' + ($counts['e'] -join '; '))
    }
    if ($counts['m'].Count -gt 0) {
        $rows.Add('logboek MSI en script: ' + ($counts['m'] -join '; '))
    }
    foreach ($row in $paths) {
        $rows.Add($row)
    }
    return [pscustomobject]@{ Header = $header; Rows = @($rows) }
}

function Wait-ProofAvdHeartbeat {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]] $Items,

        [Parameter(Mandatory)]
        [hashtable] $After,

        [Parameter(Mandatory)]
        [string] $PoolId,

        [Parameter(Mandatory)]
        [string] $ApiVersion,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20
    )

    # Per host (by computer name): the seconds after the moment in $After at which the session host was Available with a
    # heartbeat from after that moment. A host that did not get there in time is not in the answer.
    $seen = @{}
    [void] (Wait-ProofAvdCondition `
        -TimeoutMinutes $TimeoutMinutes -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
        -Condition {
            $list = Invoke-ProofAvdRest `
                -Method get -ResourceId "$PoolId/sessionHosts" -ApiVersion $ApiVersion `
                -SubscriptionId $SubscriptionId -Attempts 1
            if (-not $list.Success) {
                return $false
            }
            $found = @(Get-ProofAvdHostStates `
                -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) -Hosts $Items)
            foreach ($current in $found) {
                if ($current.Found -and
                    -not $seen.ContainsKey($current.ComputerName) -and
                    $current.Status -eq 'Available' -and
                    $current.FailedChecks.Count -eq 0 -and
                    $null -ne $current.Heartbeat -and
                    $current.Heartbeat -gt $After[$current.ComputerName]) {
                    $seen[$current.ComputerName] = ([datetime]::UtcNow - $After[$current.ComputerName]).TotalSeconds
                }
            }
            return (@($Items | Where-Object { -not $seen.ContainsKey($_.ComputerName) }).Count -eq 0)
        })
    return $seen
}

function Invoke-ProofAvdRecovery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Hosts,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $PoolId,

        [Parameter(Mandatory)]
        [string] $ApiVersion,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [ValidateRange(0.0001, 10)]
        [double] $BudgetScale = 1
    )

    # A measurement for a host that stays Available but shows no heartbeat after the restart, never part of the verdict: what
    # brings such a host back? First a restart of the agent service in the VM; a host that does not come back from that is
    # restarted once more as a VM. The answer per host says what was tried and after how many seconds a heartbeat came, or that
    # none came. A repair step of RISE needs to know this before it exists.
    $recovered = @{}
    $afterService = @{}
    $waiting = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Hosts) {
        $item.Recovery = [pscustomobject]@{ Service = ''; Vm = '' }
        if ([datetime]::UtcNow -ge $DeadlineUtc) {
            $item.Recovery.Service = 'niet geprobeerd: de tijd van de hele proef was op'
            continue
        }
        $run = Invoke-ProofAvdVmScript `
            -Item $item -SubscriptionId $SubscriptionId -Name 'rise-avd-fix' -ScriptText $script:RestartAgentScript `
            -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -ScriptTimeoutSeconds 120
        if ($run.State -eq 'Succeeded' -and $run.Output -match '(?m)^rise\.fixservice=restarted\s*$') {
            $waiting.Add($item)
            $afterService[$item.ComputerName] = [datetime]::UtcNow
        }
        else {
            $why = $(if ($run.State -eq 'Succeeded') { 'het script meldde een fout' } else { [string] $run.State })
            $item.Recovery.Service = "de dienst herstarten lukte niet ($why)"
        }
    }
    if ($waiting.Count -gt 0) {
        $startedWaiting = [datetime]::UtcNow
        $seen = Wait-ProofAvdHeartbeat `
            -Items @($waiting) -After $afterService -PoolId $PoolId -ApiVersion $ApiVersion -SubscriptionId $SubscriptionId `
            -TimeoutMinutes (2.5 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
        $waited = [int] [math]::Round(([datetime]::UtcNow - $startedWaiting).TotalSeconds)
        foreach ($item in $waiting) {
            if ($seen.ContainsKey($item.ComputerName)) {
                $recovered[$item.ComputerName] = $true
                $item.Recovery.Service = "weer Available zonder mislukte controle, $([int] [math]::Round($seen[$item.ComputerName])) s na het herstarten van de dienst"
            }
            else {
                $item.Recovery.Service = "niet weer Available zonder mislukte controle na $waited s wachten"
            }
        }
    }

    $again = @($Hosts | Where-Object { -not $recovered.ContainsKey($_.ComputerName) -and $_.Recovery.Service -notlike 'niet geprobeerd*' })
    if ($again.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
        $afterVm = @{}
        $vmWaiting = [System.Collections.Generic.List[object]]::new()
        $restarted = @(Restart-ProofAvdVms -Hosts $again -SubscriptionId $SubscriptionId)
        foreach ($item in $again) {
            $done = @($restarted | Where-Object { $_.VmName -eq $item.VmName })[0]
            if ($null -ne $done -and $done.Success) {
                $vmWaiting.Add($item)
                $afterVm[$item.ComputerName] = $done.CompletedUtc
            }
            else {
                $item.Recovery.Vm = 'de tweede herstart van de VM lukte niet'
            }
        }
        if ($vmWaiting.Count -gt 0) {
            $startedWaiting = [datetime]::UtcNow
            $seenVm = Wait-ProofAvdHeartbeat `
                -Items @($vmWaiting) -After $afterVm -PoolId $PoolId -ApiVersion $ApiVersion -SubscriptionId $SubscriptionId `
                -TimeoutMinutes (5 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
            $waited = [int] [math]::Round(([datetime]::UtcNow - $startedWaiting).TotalSeconds)
            foreach ($item in $vmWaiting) {
                $item.Recovery.Vm = $(if ($seenVm.ContainsKey($item.ComputerName)) {
                    "weer Available zonder mislukte controle, $([int] [math]::Round($seenVm[$item.ComputerName])) s na de tweede herstart"
                }
                else {
                    "niet weer Available zonder mislukte controle na $waited s wachten"
                })
            }
        }
    }
}

function Invoke-ProofAvdVmScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $ScriptText,

        [Parameter(Mandatory)]
        [double] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [ValidateRange(30, 3600)]
        [int] $ScriptTimeoutSeconds = 300
    )

    # One managed Run Command on one VM, without a secret: submitted, read until it ends, deleted again. The answer is
    # the state and the raw output; the caller uses only what it can check (a header, a chunk of exactly the expected length).
    $resource = "$($Item.VmId)/runCommands/$Name"
    $put = Invoke-ProofAvdRest `
        -Method put -ResourceId $resource -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
        -Body @{
            location = $Item.Region
            properties = @{
                source = @{ script = $ScriptText }
                asyncExecution = $true
                timeoutInSeconds = $ScriptTimeoutSeconds
            }
        } `
        -RetrySeconds $PollSeconds
    if (-not $put.Success) {
        return [pscustomobject]@{ State = 'niet gestart'; Output = ''; Reason = (Get-ProofFailureReason -Text $put.FailureText) }
    }
    $answer = @{ State = 'tijdslimiet'; Output = '' }
    [void] (Wait-ProofAvdCondition `
        -TimeoutMinutes $TimeoutMinutes -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
        -Condition {
            $get = Invoke-ProofAvdRest `
                -Method get -ResourceId $resource -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -QueryParameters @('$expand=instanceView') -Attempts 1
            if (-not $get.Success) {
                return $false
            }
            $view = Get-ProofValue -InputObject (
                Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'instanceView'
            $execution = [string] (Get-ProofValue -InputObject $view -Name 'executionState' -Default '')
            if ($execution -notin @('Succeeded', 'Failed', 'TimedOut', 'Canceled')) {
                return $false
            }
            $answer.State = $execution
            $answer.Output = [string] (Get-ProofValue -InputObject $view -Name 'output' -Default '')
            return $true
        })
    [void] (Invoke-ProofAvdRest `
        -Method delete -ResourceId $resource -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
        -Attempts 2 -RetrySeconds $PollSeconds)
    return [pscustomobject]@{ State = [string] $answer.State; Output = [string] $answer.Output; Reason = '' }
}

function ConvertFrom-ProofAvdEvidenceHeader {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    # The one header line of Export-CodeIntegrityEvents.ps1 of the image: RISE-EVIDENCE read=.. groups=.. unique=..
    # kept=.. truncated=0|1 length=.. sha256=<64 hex>. Anything else is no header.
    $line = @(([string] $Output) -split "`r?`n" | Where-Object { $_ -match '^\s*RISE-EVIDENCE\s' }) | Select-Object -First 1
    if ($null -eq $line) {
        return $null
    }
    $fields = @{}
    foreach ($pair in ($line.Trim() -split '\s+')) {
        if ($pair -match '^([a-z0-9]+)=(.*)$') {
            $fields[$Matches[1]] = $Matches[2]
        }
    }
    $numbers = @{}
    foreach ($name in 'read', 'groups', 'unique', 'kept', 'length') {
        $value = 0
        if (-not $fields.ContainsKey($name) -or -not [int]::TryParse($fields[$name], [ref] $value) -or $value -lt 0) {
            return $null
        }
        $numbers[$name] = $value
    }
    if (-not $fields.ContainsKey('sha256') -or $fields['sha256'] -notmatch '^[0-9a-f]{64}$' -or
        -not $fields.ContainsKey('truncated') -or $fields['truncated'] -notin '0', '1') {
        return $null
    }
    return [pscustomobject]@{
        Read = $numbers['read']
        Groups = $numbers['groups']
        Unique = $numbers['unique']
        Kept = $numbers['kept']
        Truncated = ($fields['truncated'] -eq '1')
        Length = $numbers['length']
        Sha256 = $fields['sha256']
    }
}

function Get-ProofAvdEvidenceChunk {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [Parameter(Mandatory)]
        [int] $ExpectedLength
    )

    # A chunk is one line of base64 text of exactly the length that the header implies; the lines around it that
    # Run Command adds are never one. Anything else is no chunk.
    foreach ($line in @(([string] $Output) -split "`r?`n")) {
        $text = $line.Trim()
        if ($text.Length -eq $ExpectedLength -and $text -match '^[A-Za-z0-9+/=]+$') {
            return $text
        }
    }
    return $null
}

function ConvertFrom-ProofAvdEvidencePayload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Base64,

        [Parameter(Mandatory)]
        [string] $ExpectedSha256,

        [Parameter(Mandatory)]
        [int] $ExpectedLength
    )

    # Checks length and checksum of the joined chunks and unpacks them (gzip, bounded).
    if ($Base64.Length -ne $ExpectedLength) {
        throw "De lengte van de gebeurtenissen ($($Base64.Length)) is niet de lengte die de VM meldde ($ExpectedLength)."
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($Base64))
    }
    finally {
        $sha.Dispose()
    }
    if ([System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant() -ne $ExpectedSha256.ToLowerInvariant()) {
        throw 'De controlesom van de gebeurtenissen klopt niet: een stuk is verloren gegaan of veranderd.'
    }
    try {
        $compressed = [System.Convert]::FromBase64String($Base64)
    }
    catch {
        throw 'De gebeurtenissen zijn geen geldige base64.'
    }
    $source = [System.IO.MemoryStream]::new($compressed)
    $gzip = [System.IO.Compression.GZipStream]::new($source, [System.IO.Compression.CompressionMode]::Decompress)
    $reader = [System.IO.StreamReader]::new($gzip, [System.Text.UTF8Encoding]::new($false))
    $builder = [System.Text.StringBuilder]::new()
    $buffer = [char[]]::new(65536)
    try {
        while (($count = $reader.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void] $builder.Append($buffer, 0, $count)
            if ($builder.Length -gt $script:CiMaxXmlChars) {
                throw 'De uitgepakte gebeurtenissen zijn groter dan de grens van 64 miljoen tekens.'
            }
        }
    }
    catch [System.IO.InvalidDataException] {
        throw 'De gebeurtenissen zijn geen geldige gzip.'
    }
    finally {
        $reader.Dispose()
    }
    return $builder.ToString()
}

function ConvertTo-ProofAvdSealedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Path,

        # RSA public key (SubjectPublicKeyInfo, base64). Only the holder of the private key can open the result.
        [Parameter(Mandatory)]
        [string] $PublicKey,

        [Parameter(Mandatory)]
        [string] $OutFile
    )

    # The raw events never leave the runner readable: the repository is public, so an artifact of a run can be read by
    # others. The files are zipped, encrypted with a fresh AES-256-GCM key, and that key with the given RSA key.
    $rsa = [System.Security.Cryptography.RSA]::Create()
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $read = 0
        $rsa.ImportSubjectPublicKeyInfo([Convert]::FromBase64String($PublicKey), [ref] $read)
        if ($rsa.KeySize -lt 3072) {
            throw 'De openbare sleutel is korter dan 3072 bits.'
        }
        $memory = [System.IO.MemoryStream]::new()
        $zip = [System.IO.Compression.ZipArchive]::new($memory, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        foreach ($file in $Path) {
            $stream = $zip.CreateEntry((Split-Path -Leaf $file)).Open()
            $bytes = [System.IO.File]::ReadAllBytes($file)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Dispose()
        }
        $zip.Dispose()
        $plain = $memory.ToArray()
        $memory.Dispose()

        $key = [byte[]]::new(32)
        $rng.GetBytes($key)
        $nonce = [byte[]]::new(12)
        $rng.GetBytes($nonce)
        $cipher = [byte[]]::new($plain.Length)
        $tag = [byte[]]::new(16)
        $aes = New-ProofAvdAesGcm -Key $key
        $aes.Encrypt($nonce, $plain, $cipher, $tag)
        $aes.Dispose()
        $sealed = [ordered]@{
            version = 1
            algorithm = 'RSA-OAEP-SHA256+AES-256-GCM'
            key = [Convert]::ToBase64String($rsa.Encrypt($key, [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256))
            nonce = [Convert]::ToBase64String($nonce)
            tag = [Convert]::ToBase64String($tag)
            data = [Convert]::ToBase64String($cipher)
        }
        [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $OutFile))
        [System.IO.File]::WriteAllText($OutFile, (ConvertTo-Json -InputObject $sealed -Compress))
    }
    finally {
        $rsa.Dispose()
        $rng.Dispose()
    }
}

function ConvertFrom-ProofAvdSealedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        # RSA private key (PKCS#8, base64) that belongs to the public key of the run.
        [Parameter(Mandatory)]
        [string] $PrivateKey,

        [Parameter(Mandatory)]
        [string] $Destination
    )

    $sealed = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    if ($sealed.version -ne 1) {
        throw 'Onbekende versie van het verzegelde bestand.'
    }
    $rsa = [System.Security.Cryptography.RSA]::Create()
    try {
        $read = 0
        $rsa.ImportPkcs8PrivateKey([Convert]::FromBase64String($PrivateKey), [ref] $read)
        $key = $rsa.Decrypt([Convert]::FromBase64String($sealed.key), [System.Security.Cryptography.RSAEncryptionPadding]::OaepSHA256)
        $cipher = [Convert]::FromBase64String($sealed.data)
        $plain = [byte[]]::new($cipher.Length)
        $aes = New-ProofAvdAesGcm -Key $key
        $aes.Decrypt([Convert]::FromBase64String($sealed.nonce), $cipher, [Convert]::FromBase64String($sealed.tag), $plain)
        $aes.Dispose()
    }
    finally {
        $rsa.Dispose()
    }
    [void] [System.IO.Directory]::CreateDirectory($Destination)
    $zip = [System.IO.Compression.ZipArchive]::new([System.IO.MemoryStream]::new($plain), [System.IO.Compression.ZipArchiveMode]::Read)
    try {
        foreach ($entry in $zip.Entries) {
            $target = Join-Path $Destination $entry.Name
            $source = $entry.Open()
            $file = [System.IO.File]::Create($target)
            try { $source.CopyTo($file) }
            finally {
                $file.Dispose()
                $source.Dispose()
            }
            $target
        }
    }
    finally {
        $zip.Dispose()
    }
}

function New-ProofAvdAesGcm {
    param([Parameter(Mandatory)] [byte[]] $Key)

    # .NET 8 wants the size of the tag; older versions do not have that constructor.
    if ([System.Environment]::Version.Major -ge 8) {
        return [System.Security.Cryptography.AesGcm]::new($Key, 16)
    }
    return [System.Security.Cryptography.AesGcm]::new($Key)
}

function Invoke-ProofAvdCiEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [string] $ProofDirectory,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [ValidateRange(0.0001, 1)]
        [double] $BudgetScale = 1,

        [ValidateRange(1, 200)]
        [int] $MaxChunks = 40,

        [string] $ToolPath = '',

        [string] $SignersFile = '',

        # platform: only the events about the AVD and Azure components, for candidate signers. all: every event 3076, 3077
        # and 3089 of the log, for whoever writes the rules of the allow list.
        [ValidateSet('platform', 'all')]
        [string] $Scope = 'platform',

        # Scope all: where the sealed file with the raw events and the output of the tool goes, and the public key for it.
        [string] $ExportDirectory = '',

        [string] $ExportKey = ''
    )

    # The audit events of App Control (Code Integrity) of one registered host, for the owner of the allow list of the image:
    # the events 3076, 3077 and 3089. With scope platform only about files under the AVD and Azure folders, which the VM
    # selects (guest\Select-AvdCiEvents.ps1); with scope all the whole log. The export script of the image groups,
    # compresses and summarises them (image\build\runcommand\Export-CodeIntegrityEvents.ps1); the pipeline fetches the
    # result in chunks (Run Command returns at most 4 KB), checks length and SHA-256, unpacks it on the runner and lets
    # image\tools\Get-AppControlAuditSigners.ps1 (PowerShell 7) turn it into candidate signers. Never a reason to fail the
    # proof: what goes wrong becomes a note.
    $all = ($Scope -eq 'all')
    $chunkChars = $(if ($all) { $script:CiAllChunkChars } else { $script:CiChunkChars })
    $result = [pscustomobject]@{
        Status = 'not-run'
        Notes = [System.Collections.Generic.List[string]]::new()
        Header = $null
        Selected = $null
        Chunks = 0
        Json = ''
        Scope = $Scope
        ChunkChars = $chunkChars
        FactLines = @()
        SealedFile = ''
    }
    $repository = [System.IO.Path]::GetFullPath((Join-Path $ProofDirectory '..\..'))
    $exportFile = Join-Path $repository 'image\build\runcommand\Export-CodeIntegrityEvents.ps1'
    $chunkFile = Join-Path $repository 'image\build\runcommand\Read-EvidenceChunk.ps1'
    if (-not $ToolPath) {
        $ToolPath = Join-Path $repository 'image\tools\Get-AppControlAuditSigners.ps1'
    }
    if (-not $SignersFile) {
        $SignersFile = Join-Path $repository 'image\policy\appcontrol\platform-signers.json'
    }
    foreach ($needed in @($exportFile, $chunkFile, $ToolPath)) {
        if (-not (Test-Path -LiteralPath $needed -PathType Leaf)) {
            $result.Status = 'missing'
            $result.Notes.Add("Het bestand $(Split-Path -Leaf $needed) ontbreekt in deze versie van de repository: de gebeurtenissen van Code Integrity zijn niet opgehaald.")
            return $result
        }
    }

    if ($all) {
        $affordable = [int] [math]::Floor((($DeadlineUtc - [datetime]::UtcNow).TotalSeconds - $script:CiReserveSeconds) / $script:CiSecondsPerChunk)
        $allowed = [math]::Min($MaxChunks, [math]::Max(1, $affordable))
        $exportText = "`$RiseEvidenceMaxChars = $($allowed * $chunkChars)`n" + [System.IO.File]::ReadAllText($exportFile)
    }
    else {
        $exportText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Select-AvdCiEvents.ps1')) +
            [System.IO.File]::ReadAllText($exportFile)
    }
    $export = Invoke-ProofAvdVmScript `
        -Item $Item -SubscriptionId $SubscriptionId -Name "$script:CiRunCommandName-export" `
        -ScriptText $exportText `
        -TimeoutMinutes (8 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -ScriptTimeoutSeconds 600
    $selected = ConvertFrom-ProofAvdFacts -Output $export.Output
    # The fact lines of the export script only hold letters, digits and a few signs (it sanitises names itself); anything
    # else is dropped.
    $result.FactLines = @(
        @(([string] $export.Output) -split "`r?`n") |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -cmatch '^RISE-EVIDENCE-(?:LOG|IDS|READ|DIR|POLICY) [A-Za-z0-9._=: -]{0,900}$' -and $_ -notmatch '::' } |
            Select-Object -First 10
    )
    $directories = @(
        @('cidira', 'cidirb', 'cidirc', 'cidird', 'cidire', 'cidirf') |
            Where-Object { $selected.ContainsKey($_) } |
            ForEach-Object { $selected[$_] }
    )
    $signatures = @(
        foreach ($letter in @('a', 'b', 'c', 'd', 'e', 'f')) {
            if ($selected.ContainsKey("cisig$letter")) {
                $issuer = $(if ($selected.ContainsKey("cisigi$letter")) { $selected["cisigi$letter"] } else { '-' })
                $subject = $(if ($selected.ContainsKey("cisigs$letter")) { $selected["cisigs$letter"] } else { '-' })
                $folder = $(if ($selected.ContainsKey("cisigf$letter")) { $selected["cisigf$letter"] } else { '-' })
                "$($selected["cisig$letter"]), CA $issuer, uitgever $subject, eerste bestand in map $folder"
            }
        }
    )
    $result.Selected = [pscustomobject]@{
        Source = $(if ($selected.ContainsKey('cisource')) { $selected['cisource'] } else { '?' })
        Files = $(if ($selected.ContainsKey('cifiles')) { $selected['cifiles'] } else { '?' })
        Hits = $(if ($selected.ContainsKey('cihits')) { $selected['cihits'] } else { '?' })
        Azure = $(if ($selected.ContainsKey('ciazure')) { $selected['ciazure'] } else { '?' })
        Matched = $(if ($selected.ContainsKey('cimatched')) { $selected['cimatched'] } else { '?' })
        Installers = $(if ($selected.ContainsKey('cimsi')) { $selected['cimsi'] } else { '?' })
        Directories = @($directories)
        SignedFound = $(if ($selected.ContainsKey('cisigfound')) { $selected['cisigfound'] } else { '?' })
        SignedFiles = $(if ($selected.ContainsKey('cisigfiles')) { $selected['cisigfiles'] } else { '?' })
        SignatureCut = ($selected.ContainsKey('cisigcut') -and $selected['cisigcut'] -eq 'yes')
        Signatures = @($signatures)
    }
    $header = ConvertFrom-ProofAvdEvidenceHeader -Output $export.Output
    if ($null -eq $header) {
        $result.Status = 'no-header'
        $result.Notes.Add("De VM gaf geen kopregel van de gebeurtenissen terug (toestand van het Run Command: $($export.State)).")
        return $result
    }
    $result.Header = $header
    if ($header.Length -eq 0) {
        $result.Status = 'empty'
        return $result
    }
    $chunkCount = [int] [math]::Ceiling($header.Length / [double] $chunkChars)
    $result.Chunks = $chunkCount
    if ($chunkCount -gt $MaxChunks) {
        $result.Status = 'too-large'
        $result.Notes.Add("De gebeurtenissen zijn $($header.Length) tekens lang: $chunkCount stukken van $chunkChars tekens, meer dan de grens van $MaxChunks. Alleen de aantallen zijn opgehaald.")
        return $result
    }

    $chunkScript = [System.IO.File]::ReadAllText($chunkFile)
    if ($all) {
        $chunkScript = "`$RiseChunkSize = $chunkChars`n" + $chunkScript
    }
    $parts = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $chunkCount; $index++) {
        $expected = if ($index -lt $chunkCount - 1) { $chunkChars } else { $header.Length - ($index * $chunkChars) }
        $chunk = $null
        $lastProblem = ''
        for ($attempt = 1; $attempt -le 3 -and $null -eq $chunk -and [datetime]::UtcNow -lt $DeadlineUtc; $attempt++) {
            # A name of its own for every call: a Run Command that was just deleted is deleted in the background, and
            # a new one with the same name right behind it can fail (run 51802084416: chunk 1 of 8, three times).
            $answer = Invoke-ProofAvdVmScript `
                -Item $Item -SubscriptionId $SubscriptionId -Name "$script:CiRunCommandName-c$index-a$attempt" `
                -ScriptText ("`$RiseChunkIndex = $index`n" + $chunkScript) `
                -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -ScriptTimeoutSeconds 120
            $chunk = Get-ProofAvdEvidenceChunk -Output $answer.Output -ExpectedLength $expected
            if ($null -eq $chunk) {
                $lastProblem = $(if ($answer.State -eq 'niet gestart') { "het Run Command startte niet ($($answer.Reason))" } else { "Run Command $($answer.State), $(([string] $answer.Output).Length) tekens uitvoer, $expected verwacht" })
            }
        }
        if ($null -eq $chunk) {
            $result.Status = 'chunk-lost'
            $result.Notes.Add("Stuk $($index + 1) van $chunkCount van de gebeurtenissen is niet binnengekomen$(if ($lastProblem) { ": $lastProblem" } else { '' }).")
            return $result
        }
        $parts.Add($chunk)
    }
    try {
        $xml = ConvertFrom-ProofAvdEvidencePayload -Base64 ($parts -join '') -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length
    }
    catch {
        $result.Status = 'invalid'
        $result.Notes.Add((Protect-RiseText -Text $_.Exception.Message))
        return $result
    }

    $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-ci-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($folder)
    try {
        $eventsFile = Join-Path $folder 'code-integrity-events.xml'
        [System.IO.File]::WriteAllText($eventsFile, $xml, [System.Text.UTF8Encoding]::new($false))
        $exportFiles = [System.Collections.Generic.List[string]]::new()
        $exportFiles.Add($eventsFile)
        try {
            $arguments = @{ Path = $eventsFile; Compress = $true }
            if (Test-Path -LiteralPath $SignersFile -PathType Leaf) {
                $arguments['ExistingSigners'] = $SignersFile
            }
            $output = @(& $ToolPath @arguments)
            $result.Json = (($output | ForEach-Object { [string] $_ }) -join "`n")
            $result.Status = 'ok'
            $signersOutput = Join-Path $folder 'signers.json'
            [System.IO.File]::WriteAllText($signersOutput, $result.Json, [System.Text.UTF8Encoding]::new($false))
            $exportFiles.Add($signersOutput)
        }
        catch {
            $result.Status = 'tool-failed'
            $result.Notes.Add("De tool Get-AppControlAuditSigners.ps1 mislukte ($($_.Exception.GetType().Name)); de tekst van de fout wordt niet getoond.")
        }
        if ($all -and $ExportDirectory -and $ExportKey) {
            try {
                $sealed = Join-Path $ExportDirectory 'ci-export.sealed.json'
                ConvertTo-ProofAvdSealedFiles -Path $exportFiles -PublicKey $ExportKey -OutFile $sealed
                $result.SealedFile = $sealed
            }
            catch {
                $result.Notes.Add("De gebeurtenissen zijn niet versleuteld klaargezet ($($_.Exception.GetType().Name)).")
            }
        }
    }
    finally {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $result
}

function Invoke-ProofAvd {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $ReadyVms,

        [Parameter(Mandatory)]
        [object[]] $Networks,

        [Parameter(Mandatory)]
        [string] $SubscriptionId,

        [Parameter(Mandatory)]
        [ValidatePattern('^r[0-9]{1,14}a[0-9]{1,3}$')]
        [string] $RunTag,

        [Parameter(Mandatory)]
        [string] $AvdRegion,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $AllowedLocations,

        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int] $HostCount,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $ProofDirectory,

        [Parameter(Mandatory)]
        [datetime] $DeadlineUtc,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]] $GroupsToDelete,

        [ValidateRange(0, 300)]
        [int] $PollSeconds = 20,

        [ValidateRange(0.0001, 1)]
        [double] $BudgetScale = 1,

        [ValidatePattern('^$|^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$')]
        [string] $RiseProfileId = '',

        # script: the proof installs the agent with its own script (any image). image: the proof lets
        # C:\RISE\bin\register-host.ps1 of a RISE image do it, as the engine will.
        [ValidateSet('script', 'image')]
        [string] $AgentInstall = 'script',

        # Also fetch the audit events of App Control about the AVD components from one host (needs a RISE image
        # that runs the allow list in audit mode) and let the tool of the image turn them into candidate signers.
        [switch] $CollectCiSigners,

        # healthy: before the restart, wait until the AVD service lists the check of the URLs of the agent as succeeded (the first
        # check of the agent that a restart can cancel: measured, error 1223), or until 150 seconds have passed, and at most four
        # minutes. none: restart at once, as the proof did before.
        [ValidateSet('healthy', 'none')]
        [string] $RestartGate = 'healthy',

        [ValidateRange(1, 200)]
        [int] $CiMaxChunks = 40,

        [string] $CiToolPath = '',

        [string] $CiSignersFile = '',

        # platform: the events about the AVD and Azure components only, as candidate signers. all: every event of the log, with
        # the raw events in a sealed file for whoever writes the rules.
        [ValidateSet('platform', 'all')]
        [string] $CiScope = 'platform',

        # Wait, before the events are fetched, until the host has been registered this long (0: do not wait).
        [ValidateRange(0, 30)]
        [int] $CiSoakMinutes = 0,

        [string] $CiExportDirectory = '',

        [string] $CiExportKey = ''
    )

    $api = Get-ProofAvdApiVersion
    $names = New-ProofAvdNames -RunTag $RunTag
    $state = New-ProofAvdState -Requested $HostCount -Region $AvdRegion -ApiVersion $api
    $state.RiseProfileId = $RiseProfileId
    $state.AgentInstall = $AgentInstall
    $state.RestartGate = $RestartGate
    $poolId = "/subscriptions/$SubscriptionId/resourceGroups/$($names.ResourceGroup)" +
        "/providers/Microsoft.DesktopVirtualization/hostPools/$($names.HostPool)"
    $hosts = [System.Collections.Generic.List[object]]::new()
    $token = $null
    $tokenRevoked = $false
    $phaseStart = [datetime]::UtcNow

    try {
        # 1. Provider, region, hosts.
        if ([datetime]::UtcNow -ge $DeadlineUtc) {
            throw 'De tijd van de hele proef was al op voordat de AVD-fase kon beginnen.'
        }
        $locations = @(Get-ProofAvdProviderLocations -SubscriptionId $SubscriptionId)
        $region = Assert-ProofAvdRegion `
            -Region $AvdRegion `
            -ProviderLocations $locations `
            -AllowedLocations $AllowedLocations
        $selected = @(Select-ProofAvdHosts -Vms $ReadyVms -Count $HostCount)
        if ($selected.Count -lt $HostCount) {
            throw "Er zijn $($selected.Count) VM's klaar en $HostCount nodig voor de AVD-fase."
        }
        foreach ($vm in $selected) {
            $hosts.Add([pscustomobject]@{
                Vm = $vm
                VmName = [string] $vm.Name
                ComputerName = Get-ProofComputerName -RunTag $RunTag -VmName $vm.Name
                VmId = Get-ProofAvdVmId -SubscriptionId $SubscriptionId -Vm $vm
                Region = [string] $vm.Region
                VmSize = [string] $vm.VmSize
                DiskController = [string] (Get-ProofValue -InputObject $vm -Name 'DiskController' -Default '')
                CreateSeconds = Get-ProofValue -InputObject $vm -Name 'Seconds'
                Extension = '-'
                AadJoined = '-'
                AgentExit = '-'
                BootLoaderExit = '-'
                RegisterExit = '-'
                InstallVia = ''
                LanguageMode = '-'
                AuditSet = '-'
                Registered = $false
                RegisteredSeconds = $null
                Status = '-'
                FailedChecks = @()
                FailedDetails = @()
                FailedCheckedUtc = $null
                AgentVersion = ''
                UpdateState = ''
                RestartSeconds = $null
                StatusAfterRestart = '-'
                Drained = $false
                Failure = ''
                Stage = 'new'
                ScriptDoneUtc = $null
                SessionHostId = ''
                RunCommand = 'none'
                NeedsReboot = $false
                BootstrapRestart = $false
                RestartStartedUtc = $null
                RestartDoneUtc = $null
                BootUtc = $null
                BootAfterRequestSeconds = $null
                Guest = $null
                Language = $null
                Diagnosis = ''
                LastHeartbeat = $null
                LockdownProblem = ''
                Timeline = [System.Collections.Generic.List[string]]::new()
                TimelineKey = ''
                GateSeconds = $null
                GateCheck = $false
                Checks = ''
                FirstSeconds = '-'
                FirstPending = '-'
                FirstRestartSeconds = $null
                FirstRestartDoneUtc = $null
                SettleAttempts = 0
                SettleDone = $false
                SettleSeconds = '-'
                SettleUptime = '-'
                SettleLang = '-'
                SettleGate = '-'
                SettleProof = '-'
                SettleProofAt = '-'
                SettleState = '-'
                SettleAfter = '-'
                SettleRepair = '-'
                SettleSamples = '-'
                SettleChanges = '-'
                SettleTimeline = [System.Collections.Generic.List[string]]::new()
                SettleDetails = [System.Collections.Generic.List[string]]::new()
                RegisterAttempts = 0
                RegisterDetails = [System.Collections.Generic.List[string]]::new()
                RegisterControls = [System.Collections.Generic.List[string]]::new()
                ControlResults = @{}
                ScriptPolicy = [System.Collections.Generic.List[string]]::new()
                TokenVia = 'protected'
                HandlerLogWanted = $false
                HandlerLog = $null
                RegisterGate = '-'
                Vendor = '-'
                RegisterSeconds = '-'
                EnforceState = '-'
                EnforceAfter = '-'
                EnforceRepair = '-'
                AgentEvents = $null
                AppLocker = $null
                Recovery = $null
            })
        }
        $state.Hosts = @($hosts)
        $hostRegions = @($hosts | ForEach-Object { $_.Region } | Sort-Object -Unique)
        Write-ProofAvdLog ("AVD: {0} VM's gekozen uit {1} regio('s); de AVD-objecten komen in {2}." -f $hosts.Count, $hostRegions.Count, $region)

        # 2. Outbound access per region and the AVD objects, in parallel.
        $groupExists = Invoke-RiseAz `
            -Arguments @('group', 'exists', '--name', $names.ResourceGroup, '--output', 'tsv') `
            -SubscriptionId $SubscriptionId `
            -AllowFailure
        if (-not $groupExists.Success -or $groupExists.Output.Trim() -ne 'false') {
            throw 'De resource group voor de AVD-objecten bestaat al of de controle erop mislukte.'
        }
        $GroupsToDelete.Add($names.ResourceGroup)
        $tagArguments = ConvertTo-ProofTagArguments -Tags $Tags
        $createGroup = Invoke-RiseAz `
            -Arguments (@(
                'group', 'create',
                '--name', $names.ResourceGroup,
                '--location', $region,
                '--tags'
            ) + $tagArguments + @('--output', 'none')) `
            -SubscriptionId $SubscriptionId `
            -AllowFailure `
            -TimeoutSeconds 300
        if (-not $createGroup.Success) {
            throw "De resource group voor de AVD-objecten kon niet worden gemaakt: $(Get-ProofFailureReason -Text $createGroup.FailureText)."
        }
        $state.EgressStartedUtc = [datetime]::UtcNow
        $deployments = [System.Collections.Generic.List[object]]::new()
        foreach ($hostRegion in $hostRegions) {
            $network = @($Networks | Where-Object { $_.Region -eq $hostRegion }) | Select-Object -First 1
            if ($null -eq $network) {
                throw 'Een gekozen VM staat in een regio zonder testnetwerk.'
            }
            Submit-ProofAvdDeployment `
                -ResourceGroup $network.ResourceGroup `
                -Name "egress-$hostRegion" `
                -TemplatePath (Join-Path $ProofDirectory 'egress.template.json') `
                -Values ([ordered]@{
                    location = $hostRegion
                    virtualNetworkName = $network.VirtualNetwork
                    subnetName = $network.Subnet
                    subnetPrefix = $network.SubnetPrefix
                    networkSecurityGroupName = $network.Nsg
                    publicIpName = "pip-riseproof-$hostRegion"
                    natGatewayName = "nat-riseproof-$hostRegion"
                    tags = $Tags
                }) `
                -SubscriptionId $SubscriptionId
            $deployments.Add([pscustomobject]@{ Group = $network.ResourceGroup; Name = "egress-$hostRegion" })
        }
        $state.EgressRegions = $hostRegions
        Submit-ProofAvdDeployment `
            -ResourceGroup $names.ResourceGroup `
            -Name 'avd-objects' `
            -TemplatePath (Join-Path $ProofDirectory 'avd.template.json') `
            -Values ([ordered]@{
                location = $region
                hostPoolName = $names.HostPool
                applicationGroupName = $names.ApplicationGroup
                workspaceName = $names.Workspace
                tags = $Tags
            }) `
            -SubscriptionId $SubscriptionId
        $deployments.Add([pscustomobject]@{ Group = $names.ResourceGroup; Name = 'avd-objects' })
        $failures = @(Wait-ProofAvdDeployments `
            -Items @($deployments) `
            -SubscriptionId $SubscriptionId `
            -TimeoutMinutes (12 * $BudgetScale) `
            -DeadlineUtc $DeadlineUtc `
            -PollSeconds $PollSeconds)
        $state.Phases['netwerk'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        if ($failures.Count -gt 0) {
            throw "Het uitgaande verkeer of de AVD-objecten zijn niet gemaakt: $($failures -join '; ')."
        }
        Write-ProofAvdLog 'AVD: NAT-gateways en AVD-objecten zijn klaar.'

        # 3. The registration token: in memory, masked at once.
        $phaseStart = [datetime]::UtcNow
        $expiry = [datetime]::UtcNow.AddHours(2).ToString(
            'yyyy-MM-ddTHH:mm:ss.fffZ',
            [System.Globalization.CultureInfo]::InvariantCulture)
        $update = Invoke-ProofAvdRest `
            -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
            -Body @{ properties = @{ registrationInfo = @{ expirationTime = $expiry; registrationTokenOperation = 'Update' } } } `
            -RetrySeconds $PollSeconds
        if (-not $update.Success) {
            throw "Een registratietoken voor de host pool is niet te maken: $(Get-ProofFailureReason -Text $update.FailureText)."
        }
        $retrieve = Invoke-ProofAvdRest `
            -Method post -ResourceId "$poolId/retrieveRegistrationToken" -ApiVersion $api -SubscriptionId $SubscriptionId `
            -RetrySeconds $PollSeconds
        if ($retrieve.Success) {
            $token = [string] (Get-ProofValue -InputObject $retrieve.Data -Name 'token' -Default '')
        }
        if ([string]::IsNullOrWhiteSpace($token)) {
            $registrationInfo = Get-ProofValue -InputObject (Get-ProofValue -InputObject $update.Data -Name 'properties') -Name 'registrationInfo'
            $token = [string] (Get-ProofValue -InputObject $registrationInfo -Name 'token' -Default '')
        }
        if ([string]::IsNullOrWhiteSpace($token)) {
            throw 'Azure gaf geen registratietoken voor de host pool.'
        }
        Register-ProofSecretMask -Value $token
        $state.Phases['token'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 4. SYSTEM identity exists since the VM was made; the Entra login extension joins the VM.
        $phaseStart = [datetime]::UtcNow
        [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('new') -DeadlineUtc $DeadlineUtc -What 'extensie')
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'new' })) {
            $put = Invoke-ProofAvdRest `
                -Method put -ResourceId "$($item.VmId)/extensions/$script:ExtensionName" `
                -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -Body @{
                    location = $item.Region
                    properties = @{
                        publisher = 'Microsoft.Azure.ActiveDirectory'
                        type = $script:ExtensionName
                        typeHandlerVersion = '2.0'
                        autoUpgradeMinorVersion = $true
                    }
                } `
                -RetrySeconds $PollSeconds
            if ($put.Success) {
                $item.Stage = 'extension'
            }
            else {
                $item.Extension = 'niet gestart'
                $item.Failure = "extensie: $(Get-ProofFailureReason -Text $put.FailureText)"
                $item.Stage = 'failed'
            }
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (12 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'extension' })) {
                    $get = Invoke-ProofAvdRest `
                        -Method get -ResourceId "$($item.VmId)/extensions/$script:ExtensionName" `
                        -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                        -Attempts 1
                    if (-not $get.Success) {
                        continue
                    }
                    $provisioning = [string] (Get-ProofValue -InputObject (
                        Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'provisioningState' -Default '')
                    if ($provisioning -eq 'Succeeded') {
                        $item.Extension = 'geslaagd'
                        $item.Stage = 'extension-done'
                    }
                    elseif ($provisioning -in @('Failed', 'Canceled')) {
                        $item.Extension = 'mislukt'
                        $item.Failure = 'extensie: provisioningState ' + $provisioning
                        $item.Stage = 'failed'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'extension' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'extension' })) {
            $item.Extension = 'tijdslimiet'
            $item.Failure = 'extensie: niet klaar binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['extensie'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 4b. The order of the engine on a RISE image: first start, restart, proof from the boot canary, registration. The
        # registration gate of the image (register-host.ps1) refuses to register before the restart that follows the first
        # start, so on the image route the proof waits for the first start, restarts the VM, and lets the Run Command of
        # the registration wait for the canary of the new boot. An image without the gate does not mind the extra restart.
        if ($AgentInstall -eq 'image') {
            $phaseStart = [datetime]::UtcNow
            [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('extension-done') -DeadlineUtc $DeadlineUtc -What 'eerste start')
            $firstHosts = @($hosts | Where-Object { $_.Stage -eq 'extension-done' })
            if ($firstHosts.Count -gt 0) {
                Write-ProofAvdLog ("AVD: de eerste start van {0} VM('s) wordt afgewacht; daarna herstart de proef ze, zoals de motor straks doet." -f $firstHosts.Count)
                $firstScript = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Wait-FirstStart.ps1'))
                $firstAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $firstHosts -SubscriptionId $SubscriptionId -ScriptText $firstScript `
                    -TimeoutMinutes (16 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
                    -Name $script:FirstRunCommandName -ScriptTimeoutSeconds 900
                foreach ($item in $firstHosts) {
                    $answer = $firstAnswers[$item.VmName]
                    $facts = if ($null -ne $answer) { $answer.Facts } else { @{} }
                    foreach ($pair in @(@('firstseconds', 'FirstSeconds'), @('firstpending', 'FirstPending'))) {
                        if ($facts.ContainsKey($pair[0])) {
                            $item.($pair[1]) = $facts[$pair[0]]
                        }
                    }
                    if ($null -ne $answer -and $answer.State -eq 'Succeeded' -and $facts.ContainsKey('result') -and $facts['result'] -eq 'ok') {
                        continue
                    }
                    $reason = if ($null -eq $answer) {
                        'geen antwoord'
                    }
                    elseif ($answer.State -eq 'niet gestart') {
                        "niet gestart ($($answer.Reason))"
                    }
                    elseif ($answer.State -eq 'tijdslimiet') {
                        'niet klaar binnen de tijd'
                    }
                    elseif ($facts.ContainsKey('error')) {
                        [string] $facts['error'] + $(if ($facts.ContainsKey('firstboot')) { " ($($facts['firstboot']))" } else { '' })
                    }
                    else {
                        [string] $answer.State
                    }
                    $item.Failure = "eerste start: $reason"
                    $item.Stage = 'failed'
                }
                [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('extension-done') -DeadlineUtc $DeadlineUtc -What 'herstart na de eerste start')
                $restartHosts = @($firstHosts | Where-Object { $_.Stage -eq 'extension-done' })
                if ($restartHosts.Count -gt 0) {
                    $restartStart = [datetime]::UtcNow
                    foreach ($done in @(Restart-ProofAvdVms -Hosts $restartHosts -SubscriptionId $SubscriptionId)) {
                        $item = @($restartHosts | Where-Object { $_.VmName -eq $done.VmName })[0]
                        if ($done.Success) {
                            $item.FirstRestartSeconds = ($done.CompletedUtc - $restartStart).TotalSeconds
                            $item.FirstRestartDoneUtc = $done.CompletedUtc
                        }
                        else {
                            $item.Failure = 'herstart na de eerste start: niet gelukt'
                            $item.Stage = 'failed'
                        }
                    }
                }

                # After the restart the engine waits for the proof of the boot canary before it sends the token: register-host.ps1 refuses
                # without that proof (exit code 3). Run Commands that started in the first minutes after a restart ended in 'Cannot
                # dot-source this command because it was defined in a different language mode' (run 51881202959: the registration, with
                # the token, failed twice per host within a second; Run Commands that were already running, and the ones that came after
                # about four minutes, did not). So the wait is a Run Command of its own, without a token, sent right after the restart
                # and tried again when it ends without a single fact (it never ran its script): while it runs it waits for the proof
                # and measures what a new powershell.exe gets (guest\Wait-AppLockerProof.ps1). A Run Command that is already running is not
                # affected by that refusal (the image owner sees it so with her own canary; not measured here), so it can see the whole period.
                $state.Phases['eerste-start'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
                $phaseStart = [datetime]::UtcNow
                $settleHosts = @($firstHosts | Where-Object { $_.Stage -eq 'extension-done' })
                $settleText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Wait-AppLockerProof.ps1'))
                for ($settleAttempt = 1; $settleAttempt -le $script:SettleMaxAttempts; $settleAttempt++) {
                    $waiting = @($settleHosts | Where-Object { $_.Stage -eq 'extension-done' -and -not $_.SettleDone })
                    if ($waiting.Count -eq 0 -or [datetime]::UtcNow -ge $DeadlineUtc) {
                        break
                    }
                    if ($settleAttempt -gt 1) {
                        Write-ProofAvdLog ("AVD: het wachten op de kanarie gaf bij {0} VM('s) geen antwoord van het script; poging {1}." -f $waiting.Count, $settleAttempt)
                    }
                    $settleAnswers = Invoke-ProofAvdGuestCheck `
                        -Hosts $waiting -SubscriptionId $SubscriptionId -ScriptText $settleText `
                        -TimeoutMinutes ((($script:SettleWaitSeconds + 240) / 60) * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
                        -Name "$script:SettleRunCommandName$settleAttempt" -ScriptTimeoutSeconds ($script:SettleWaitSeconds + 180) `
                        -Parameters @{ WaitSeconds = $script:SettleWaitSeconds }
                    foreach ($item in $waiting) {
                        $item.SettleAttempts = $settleAttempt
                        $answer = $settleAnswers[$item.VmName]
                        $facts = if ($null -ne $answer) { $answer.Facts } else { @{} }
                        if ($null -ne $answer -and $answer.State -eq 'Succeeded' -and $facts.ContainsKey('result') -and $facts['result'] -eq 'ok') {
                            $item.SettleDone = $true
                            foreach ($pair in @(
                                @('uptime', 'SettleUptime'), @('langmode', 'SettleLang'), @('gate', 'SettleGate'), @('proof', 'SettleProof'),
                                @('proofwait', 'SettleSeconds'), @('proofat', 'SettleProofAt'), @('proofstate', 'SettleState'),
                                @('proofafter', 'SettleAfter'), @('proofrepair', 'SettleRepair'), @('tlsamples', 'SettleSamples'), @('tlchanges', 'SettleChanges')
                            )) {
                                if ($facts.ContainsKey($pair[0])) {
                                    $item.($pair[1]) = $facts[$pair[0]]
                                }
                            }
                            foreach ($letter in @('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p')) {
                                if ($facts.ContainsKey("tl$letter")) {
                                    $item.SettleTimeline.Add([string] $facts["tl$letter"])
                                }
                            }
                            continue
                        }
                        if ($null -ne $answer -and $facts.Count -gt 0 -and $facts.ContainsKey('error')) {
                            # The script ran and said why it stopped: not a Run Command that failed to start, so no new attempt.
                            $item.SettleDone = $true
                            $item.Failure = "na de eerste herstart: $($facts['error'])"
                            $item.Stage = 'failed'
                            continue
                        }
                        $why = if ($null -eq $answer) {
                            'geen antwoord'
                        }
                        elseif ($answer.State -eq 'Succeeded') {
                            'antwoord zonder het verwachte feit'
                        }
                        else {
                            "$($answer.State): $($answer.Detail)"
                        }
                        $item.SettleDetails.Add("poging ${settleAttempt}: $why")
                        if ($null -ne $answer -and $facts.Count -eq 0) {
                            $item.HandlerLogWanted = $true
                        }
                    }
                    if ($settleAttempt -lt $script:SettleMaxAttempts -and $PollSeconds -gt 0 -and
                        @($settleHosts | Where-Object { $_.Stage -eq 'extension-done' -and -not $_.SettleDone }).Count -gt 0) {
                        Start-Sleep -Seconds $PollSeconds
                    }
                }
                foreach ($item in @($settleHosts | Where-Object { $_.Stage -eq 'extension-done' -and -not $_.SettleDone })) {
                    $item.Failure = "na de eerste herstart: de VM draait geen Run Command ($($item.SettleAttempts) poging(en))"
                    $item.Stage = 'failed'
                }
                $state.Phases['kanarie'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
            }
            if (-not $state.Phases.Contains('eerste-start')) {
                $state.Phases['eerste-start'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
            }
        }
        # 5. The agent: one managed Run Command per VM; the token is a protected parameter. With -AgentInstall image
        # the Run Command waits for the first start of the image and lets register-host.ps1 of the image do the work.
        $phaseStart = [datetime]::UtcNow
        # ReadAllText, not Get-Content: Get-Content decorates the string with provider properties
        # and ConvertTo-Json then walks the whole drive object (very slow, and it runs out of memory).
        $installFile = if ($AgentInstall -eq 'image') { 'Register-ViaImage.ps1' } else { 'Install-AvdAgent.ps1' }
        $guestScript = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory "guest\$installFile"))
        # The check after the restart: a part for a session that is not in FullLanguage (cmdlets only) in front of the
        # part that uses .NET; in FullLanguage the first does nothing.
        $guestCheckScript = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdGuestCheckClm.ps1')) + "`n" +
            [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdGuestCheck.ps1'))
        Write-ProofAvdLog ("AVD: de agent wordt geinstalleerd {0}." -f $(if ($AgentInstall -eq 'image') { 'door register-host.ps1 van het image' } else { 'door het script van de proef' }))
        foreach ($item in $hosts) {
            $item.InstallVia = $AgentInstall
        }
        $removeRunCommand = {
            param($Item, $RunName)
            $delete = Invoke-ProofAvdRest `
                -Method delete -ResourceId "$($Item.VmId)/runCommands/$RunName" `
                -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                -Attempts 2 -RetrySeconds $PollSeconds
            $Item.RunCommand = if ($delete.Success -or $delete.NotFound) { 'deleted' } else { 'delete-failed' }
        }
        [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('extension-done') -DeadlineUtc $DeadlineUtc -What 'agent')
        # The events about the AVD components come after the registration: the log of Code Integrity must be big
        # enough by then (it is 1 MB and circular by default), so on the host that the events are read from it is set now.
        $ciHostName = ''
        if ($CollectCiSigners) {
            $ciHost = @($hosts | Where-Object { $_.Stage -eq 'extension-done' })[0]
            if ($null -eq $ciHost) {
                $state.Notes.Add('Er was geen host om de gebeurtenissen van Code Integrity van op te halen.')
            }
            else {
                $ciHostName = $ciHost.VmName
                $logAnswer = Invoke-ProofAvdVmScript `
                    -Item $ciHost -SubscriptionId $SubscriptionId -Name "$script:CiRunCommandName-log" -ScriptText $script:CiLogScript `
                    -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -ScriptTimeoutSeconds 120
                $logFacts = ConvertFrom-ProofAvdFacts -Output $logAnswer.Output
                if (-not ($logFacts.ContainsKey('cilog') -and $logFacts['cilog'] -eq 'on')) {
                    $state.Notes.Add('De grootte van het logboek van Code Integrity zetten mislukte op de host waarvan de gebeurtenissen worden opgehaald: het logboek is dan 1 MB en cirkelvormig, zodat oudere gebeurtenissen kunnen ontbreken.')
                }
            }
        }
        # The registration is tried again when the Run Command ended without a single fact in its output: it never ran its script (a
        # failure of the Run Command itself, like the one of run 51881202959: 'Cannot dot-source this command because it was defined in
        # a different language mode', in the start of the script by the handler). The image owner says that such a refusal is
        # temporary in the first minutes after a restart. Every attempt has a name of its own, up to six, with a pause in between;
        # what the Run Command said about itself, and when it started, is kept for the summary.
        $registerNames = @($script:RunCommandNames)
        for ($registerAttempt = 1; $registerAttempt -le $registerNames.Count; $registerAttempt++) {
            $runName = $registerNames[$registerAttempt - 1]
            $registering = @($hosts | Where-Object { $_.Stage -eq 'extension-done' })
            if ($registering.Count -eq 0 -or [datetime]::UtcNow -ge $DeadlineUtc) {
                break
            }
            if ($registerAttempt -gt 1) {
                Write-ProofAvdLog ("AVD: de registratie van {0} VM('s) gaf geen antwoord van het script; poging {1} onder een andere naam." -f $registering.Count, $registerAttempt)
                if ($PollSeconds -gt 0) {
                    Start-Sleep -Seconds $PollSeconds
                }
            }
            foreach ($item in $registering) {
                $item.RegisterAttempts = $registerAttempt
                $registerProperties = @{
                    source = @{ script = $guestScript }
                    asyncExecution = $true
                    timeoutInSeconds = 1500
                }
                # The token is a protected parameter. After an attempt that gave no fact the next one carries it in the text of the script
                # (TokenVia inline), without an argument: the Run Command then holds the token in plain sight, for the minutes until it
                # is deleted. A plain argument is not used: it was refused like the protected one (run 51910559200).
                if ($item.TokenVia -eq 'inline') {
                    $inlineScript = ConvertTo-ProofAvdInlineScript -Script $guestScript -Token $token
                    if ($null -eq $inlineScript) {
                        $state.Notes.Add("Bij $($item.ComputerName) kon het token niet in de tekst van het script worden gezet; de registratie gebruikt weer een beschermde parameter.")
                        $item.TokenVia = 'protected'
                        $registerProperties['protectedParameters'] = @(@{ name = 'RegistrationToken'; value = $token })
                    }
                    else {
                        $registerProperties['source'] = @{ script = $inlineScript }
                    }
                }
                else {
                    $registerProperties['protectedParameters'] = @(@{ name = 'RegistrationToken'; value = $token })
                }
                $put = Invoke-ProofAvdRest `
                    -Method put -ResourceId "$($item.VmId)/runCommands/$runName" `
                    -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                    -Body @{
                        location = $item.Region
                        properties = $registerProperties
                    } `
                    -RetrySeconds $PollSeconds
                if ($put.Success) {
                    $item.RunCommand = 'submitted'
                    $item.Stage = 'script'
                }
                else {
                    $item.Failure = "agent: $(Get-ProofFailureReason -Text $put.FailureText)"
                    $item.Stage = 'failed'
                }
            }
            [void] (Wait-ProofAvdCondition `
                -TimeoutMinutes (18 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
                -Condition {
                    foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script' })) {
                        $get = Invoke-ProofAvdRest `
                            -Method get -ResourceId "$($item.VmId)/runCommands/$runName" `
                            -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                            -QueryParameters @('$expand=instanceView') -Attempts 1
                        if (-not $get.Success) {
                            continue
                        }
                        $view = Get-ProofValue -InputObject (
                            Get-ProofValue -InputObject $get.Data -Name 'properties') -Name 'instanceView'
                        $execution = [string] (Get-ProofValue -InputObject $view -Name 'executionState' -Default '')
                        if ($execution -notin @('Succeeded', 'Failed', 'TimedOut', 'Canceled')) {
                            continue
                        }
                        $facts = ConvertFrom-ProofAvdFacts -Output ([string] (Get-ProofValue -InputObject $view -Name 'output' -Default ''))
                        foreach ($pair in @(
                            @('aadjoined', 'AadJoined'),
                            @('agentexit', 'AgentExit'),
                            @('bootloaderexit', 'BootLoaderExit'),
                            @('regexit', 'RegisterExit'),
                            @('langmode', 'LanguageMode'),
                            @('auditset', 'AuditSet'),
                            @('regate', 'RegisterGate'),
                            @('vendor', 'Vendor'),
                            @('regseconds', 'RegisterSeconds'),
                            @('enfstate', 'EnforceState'),
                            @('enfafter', 'EnforceAfter'),
                            @('enfrepair', 'EnforceRepair')
                        )) {
                            if ($facts.ContainsKey($pair[0])) {
                                $item.($pair[1]) = $facts[$pair[0]]
                            }
                        }
                        if ($AgentInstall -eq 'image' -and $facts.ContainsKey('regexit')) {
                            # One script installs both: the columns of the table show the exit code of that script.
                            $item.AgentExit = $facts['regexit']
                            $item.BootLoaderExit = $facts['regexit']
                        }
                        $item.ScriptDoneUtc = [datetime]::UtcNow
                        if ($execution -eq 'Succeeded' -and $facts['result'] -eq 'ok' -and $item.AadJoined -eq 'YES') {
                            $item.NeedsReboot = ($item.AgentExit -eq '3010' -or $item.BootLoaderExit -eq '3010')
                            $item.Stage = 'script-done'
                            if ($item.RegisterDetails.Count -gt 0) {
                                $state.Notes.Add("Bij $($item.ComputerName) gaf de registratie $($item.RegisterDetails.Count) keer geen antwoord van het script; poging $registerAttempt slaagde.")
                            }
                        }
                        else {
                            if ($facts.Count -eq 0) {
                                $item.RegisterDetails.Add("poging ${registerAttempt}: $execution; $(Get-ProofAvdRunCommandDetail -View $view -Secret $token -RestartDoneUtc $item.FirstRestartDoneUtc)")
                                $item.HandlerLogWanted = $true
                            }
                            if ($facts.Count -eq 0 -and $registerAttempt -lt $registerNames.Count) {
                                $item.Stage = 'extension-done'
                                # A start that gave no fact on the protected parameter: the next attempt carries the token in the text of
                                # the script, which started on every host in run 51910559200 (a measured deviation, in the summary).
                                if ($item.TokenVia -eq 'protected') {
                                    $item.TokenVia = 'inline'
                                }
                            }
                            else {
                                $reason = if ($facts.ContainsKey('error')) { $facts['error'] } else { $execution }
                                if ($facts.ContainsKey('reason') -and $facts['reason'] -ne 'none') {
                                    $reason += " ($($facts['reason']))"
                                }
                                if ($item.RegisterAttempts -gt 1) {
                                    $reason += " ($($item.RegisterAttempts) pogingen)"
                                }
                                $item.Failure = "agent: $reason"
                                $item.Stage = 'failed'
                            }
                        }
                        # The Run Command holds the token: it goes now.
                        & $removeRunCommand $item $runName
                    }
                    return (@($hosts | Where-Object { $_.Stage -eq 'script' }).Count -eq 0)
                })
            foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script' })) {
                $item.Failure = 'agent: niet klaar binnen de tijd'
                $item.Stage = 'failed'
                # The script may still be running in the VM: take the Run Command away with its token.
                & $removeRunCommand $item $runName
            }
        }
        $state.Phases['agent'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 5b. An installer that asks for a reboot (exit code 3010) gets it before we wait for the
        # registration; the proof restart further on is a separate one.
        $rebooting = @($hosts | Where-Object { $_.Stage -eq 'script-done' -and $_.NeedsReboot })
        if ($rebooting.Count -gt 0) {
            [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('script-done') -DeadlineUtc $DeadlineUtc -What 'herstart na installatie')
            $rebooting = @($rebooting | Where-Object { $_.Stage -eq 'script-done' })
        }
        if ($rebooting.Count -gt 0) {
            Write-ProofAvdLog ("AVD: {0} VM('s) vragen na de installatie om een herstart; die gebeurt eerst." -f $rebooting.Count)
            foreach ($done in @(Restart-ProofAvdVms -Hosts $rebooting -SubscriptionId $SubscriptionId)) {
                $item = @($rebooting | Where-Object { $_.VmName -eq $done.VmName })[0]
                if ($done.Success) {
                    $item.BootstrapRestart = $true
                    $item.ScriptDoneUtc = $done.CompletedUtc
                }
                else {
                    $item.Failure = 'herstart na installatie: niet gelukt'
                    $item.Stage = 'failed'
                }
            }
        }

        # 6. Registration: every host must show up Available, without a failed health check.
        $phaseStart = [datetime]::UtcNow
        [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('script-done') -DeadlineUtc $DeadlineUtc -What 'registratie')
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'script-done' })) {
            $item.Stage = 'registering'
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (12 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                $waiting = @($hosts | Where-Object { $_.Stage -eq 'registering' })
                if ($waiting.Count -eq 0) {
                    return $true
                }
                $list = Invoke-ProofAvdRest `
                    -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                    -SubscriptionId $SubscriptionId -Attempts 1
                if (-not $list.Success) {
                    return $false
                }
                $found = @(Get-ProofAvdHostStates `
                    -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) `
                    -Hosts $waiting)
                foreach ($item in $waiting) {
                    $current = @($found | Where-Object { $_.ComputerName -eq $item.ComputerName })[0]
                    if (-not $current.Found) {
                        continue
                    }
                    $item.Status = $current.Status
                    $item.FailedChecks = @($current.FailedChecks)
                    $item.FailedDetails = @($current.FailedDetails)
                    $item.FailedCheckedUtc = $current.FailedCheckedUtc
                    $item.AgentVersion = $current.AgentVersion
                    $item.UpdateState = $current.UpdateState
                    $item.SessionHostId = $current.Id
                    if ($current.Status -eq 'Available' -and $current.FailedChecks.Count -eq 0) {
                        $item.Registered = $true
                        $item.RegisteredSeconds = ([datetime]::UtcNow - $item.ScriptDoneUtc).TotalSeconds
                        $item.Stage = 'registered'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'registering' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'registering' })) {
            $item.Failure = 'registratie: niet Available binnen de tijd'
            $item.Stage = 'failed'
        }
        $state.Phases['registratie'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 7. The token has done its work: revoke it before anything else happens.
        $revoke = Invoke-ProofAvdRest `
            -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
            -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } `
            -RetrySeconds $PollSeconds
        $tokenRevoked = $revoke.Success
        $token = $null
        $state.TokenRevoked = $tokenRevoked

        # 7b. The restart waits for the first health check of the agent. A restart that arrives while that check runs cancels it
        # (error 1223, measured on hosts that were created fast), and the AVD service keeps that failed result for more than ten
        # minutes. Until the service lists the check of the URLs as succeeded, or 150 seconds have passed, the hosts are left alone.
        $gateHosts = @($hosts | Where-Object { $_.Stage -eq 'registered' })
        if ($RestartGate -ne 'none' -and $gateHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            $gateStart = [datetime]::UtcNow
            $gateMinimum = 150 * $BudgetScale
            [void] (Wait-ProofAvdCondition `
                -TimeoutMinutes (4 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
                -Condition {
                    $list = Invoke-ProofAvdRest `
                        -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                        -SubscriptionId $SubscriptionId -Attempts 1
                    if (-not $list.Success) {
                        return $false
                    }
                    $found = @(Get-ProofAvdHostStates `
                        -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) -Hosts $gateHosts)
                    $waited = ([datetime]::UtcNow - $gateStart).TotalSeconds
                    foreach ($item in $gateHosts) {
                        if ($null -ne $item.GateSeconds) {
                            continue
                        }
                        $current = @($found | Where-Object { $_.ComputerName -eq $item.ComputerName })[0]
                        if (-not $current.Found) {
                            continue
                        }
                        $item.Checks = $current.Checks
                        if (Test-ProofAvdRestartGateSettled -HostState $current -WaitedSeconds $waited -MinimumSeconds $gateMinimum) {
                            $item.GateSeconds = $waited
                            $item.GateCheck = [bool] $current.UrlsCheckOk
                        }
                    }
                    return (@($gateHosts | Where-Object { $null -eq $_.GateSeconds }).Count -eq 0)
                })
            foreach ($item in @($gateHosts | Where-Object { $null -eq $_.GateSeconds })) {
                $state.Notes.Add("Bij $($item.ComputerName) was er na het wachten voor de herstart geen rustige, gezonde staat: de herstart gaat toch door.")
            }
            $state.Phases['wachten'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
            Write-ProofAvdLog ("AVD: herstartpoort: {0} van {1} host(s) waren rustig na {2} s; de herstart gaat door." -f
                @($gateHosts | Where-Object { $null -ne $_.GateSeconds }).Count, $gateHosts.Count, [math]::Round($state.Phases['wachten']))
        }

        # 8. A restart. Three things must hold, in this order: the restart operation ends (az vm restart
        # waits for it); the VM says from the inside that it booted after our request (a Run Command reads
        # the boot time, and the state of the AVD services and the outbound connections along with it); and
        # the session host shows Available, without a failed check, with a heartbeat from after that boot.
        $phaseStart = [datetime]::UtcNow
        [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('registered') -DeadlineUtc $DeadlineUtc -What 'herstart')
        $toRestart = @($hosts | Where-Object { $_.Stage -eq 'registered' })
        if ($toRestart.Count -gt 0) {
            foreach ($item in $toRestart) {
                $item.RestartStartedUtc = [datetime]::UtcNow
            }
            foreach ($done in @(Restart-ProofAvdVms -Hosts $toRestart -SubscriptionId $SubscriptionId)) {
                $item = @($toRestart | Where-Object { $_.VmName -eq $done.VmName })[0]
                if ($done.Success) {
                    $item.RestartDoneUtc = $done.CompletedUtc
                    $item.Stage = 'restarting'
                }
                else {
                    $item.Failure = 'herstart: de herstart van de VM is niet gelukt'
                    $item.Stage = 'failed'
                }
            }
        }
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $need = @($hosts | Where-Object { $_.Stage -eq 'restarting' -and $null -eq $_.BootUtc })
            if ($need.Count -eq 0 -or [datetime]::UtcNow -ge $DeadlineUtc) {
                break
            }
            $answers = Invoke-ProofAvdGuestCheck `
                -Hosts $need -SubscriptionId $SubscriptionId -ScriptText $guestCheckScript `
                -TimeoutMinutes (4 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
            foreach ($item in $need) {
                $answer = $answers[$item.VmName]
                if ($null -eq $answer -or $answer.State -ne 'Succeeded') {
                    continue
                }
                $item.Guest = $answer.Facts
                $boot = ConvertFrom-ProofAvdBootTime -Facts $answer.Facts
                if ($null -ne $boot -and $boot -ge $item.RestartStartedUtc.AddSeconds(-10)) {
                    $item.BootUtc = $boot
                    $item.BootAfterRequestSeconds = [math]::Round(($boot - $item.RestartStartedUtc).TotalSeconds)
                }
            }
            if ($attempt -lt 3 -and $PollSeconds -gt 0 -and
                @($hosts | Where-Object { $_.Stage -eq 'restarting' -and $null -eq $_.BootUtc }).Count -gt 0) {
                Start-Sleep -Seconds $PollSeconds
            }
        }
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'restarting' -and $null -eq $_.BootUtc })) {
            $reason = if ($null -eq $item.Guest) {
                'de VM antwoordt niet na de herstart'
            }
            elseif ($null -eq (ConvertFrom-ProofAvdBootTime -Facts $item.Guest)) {
                'de VM meldt geen geldige starttijd'
            }
            else {
                'de VM is niet opnieuw opgestart na het verzoek'
            }
            $item.Failure = "herstart: $reason"
            $item.Stage = 'failed'
        }
        [void] (Wait-ProofAvdCondition `
            -TimeoutMinutes (10 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds `
            -Condition {
                $waiting = @($hosts | Where-Object { $_.Stage -eq 'restarting' })
                if ($waiting.Count -eq 0) {
                    return $true
                }
                $list = Invoke-ProofAvdRest `
                    -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                    -SubscriptionId $SubscriptionId -Attempts 1
                if (-not $list.Success) {
                    return $false
                }
                $found = @(Get-ProofAvdHostStates `
                    -SessionHosts @(Get-ProofValue -InputObject $list.Data -Name 'value' -Default @()) `
                    -Hosts $waiting)
                foreach ($item in $waiting) {
                    $current = @($found | Where-Object { $_.ComputerName -eq $item.ComputerName })[0]
                    if ($current.Found) {
                        $item.StatusAfterRestart = $current.Status
                        $item.FailedChecks = @($current.FailedChecks)
                        $item.FailedDetails = @($current.FailedDetails)
                        $item.FailedCheckedUtc = $current.FailedCheckedUtc
                        $item.AgentVersion = $current.AgentVersion
                        $item.UpdateState = $current.UpdateState
                        $item.LastHeartbeat = $current.Heartbeat
                        Add-ProofAvdTimeline -Item $item -Current $current
                    }
                    if ($current.Found -and
                        $current.Status -eq 'Available' -and
                        $current.FailedChecks.Count -eq 0 -and
                        $null -ne $current.Heartbeat -and
                        $current.Heartbeat -gt $item.BootUtc) {
                        $item.RestartSeconds = ([datetime]::UtcNow - $item.RestartStartedUtc).TotalSeconds
                        $item.Stage = 'restarted'
                    }
                }
                return (@($hosts | Where-Object { $_.Stage -eq 'restarting' }).Count -eq 0)
            })
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'restarting' })) {
            $why = if (@($item.FailedChecks).Count -gt 0) {
                $text = 'gezondheidscontrole mislukt: ' + $(
                    if (@($item.FailedDetails).Count -gt 0) { @($item.FailedDetails) -join '; ' } else { @($item.FailedChecks) -join ', ' })
                if ($null -ne $item.FailedCheckedUtc -and $null -ne $item.BootUtc) {
                    $text += ' (laatst gecontroleerd ' +
                        [int] [math]::Abs(($item.FailedCheckedUtc - $item.BootUtc).TotalSeconds) + ' s ' +
                        $(if ($item.FailedCheckedUtc -lt $item.BootUtc) { 'vóór' } else { 'na' }) + ' het opstarten)'
                }
                $text
            }
            elseif ($item.StatusAfterRestart -ne 'Available') {
                "status $($item.StatusAfterRestart)"
            }
            elseif ($null -ne $item.LastHeartbeat) {
                'geen hartslag na het opstarten (de laatste was ' +
                    [int] [math]::Abs(($item.LastHeartbeat - $item.BootUtc).TotalSeconds) + ' s ' +
                    $(if ($item.LastHeartbeat -lt $item.BootUtc) { 'vóór' } else { 'na' }) + ' het opstarten)'
            }
            else {
                'de session host is niet gevonden'
            }
            $item.Failure = "herstart: $why"
            $item.Stage = 'failed'
        }
        $state.Phases['herstart'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 9. Drain: no new sessions; read it back.
        $phaseStart = [datetime]::UtcNow
        [void] (Stop-ProofAvdHostsAtDeadline -Hosts @($hosts) -Stages @('restarted') -DeadlineUtc $DeadlineUtc -What 'drain')
        foreach ($item in @($hosts | Where-Object { $_.Stage -eq 'restarted' })) {
            $patch = Invoke-ProofAvdRest `
                -Method patch -ResourceId $item.SessionHostId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -Body @{ properties = @{ allowNewSession = $false } } -RetrySeconds $PollSeconds
            $readBack = Invoke-ProofAvdRest `
                -Method get -ResourceId $item.SessionHostId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -RetrySeconds $PollSeconds
            $allow = Get-ProofValue -InputObject (
                Get-ProofValue -InputObject $readBack.Data -Name 'properties') -Name 'allowNewSession'
            if ($patch.Success -and $readBack.Success -and $null -ne $allow -and -not [bool] $allow) {
                $item.Drained = $true
                $item.Stage = 'drained'
            }
            else {
                $item.Failure = 'drain: niet bevestigd'
                $item.Stage = 'failed'
            }
        }
        $state.Phases['drain'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 9b. For a host that did not get through the registration or the restart: what is the matter?
        # What Azure says about the VM, and, when the VM still answers, what it says about itself.
        $phaseStart = [datetime]::UtcNow
        $diagnose = @($hosts | Where-Object {
            $_.Stage -eq 'failed' -and
            ($_.Failure -like 'agent:*' -or $_.Failure -like 'registratie:*' -or $_.Failure -like 'herstart:*' -or $_.Failure -like 'na de eerste herstart:*')
        })
        if ($diagnose.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $answers = Invoke-ProofAvdGuestCheck `
                -Hosts $diagnose -SubscriptionId $SubscriptionId -ScriptText $guestCheckScript `
                -TimeoutMinutes (4 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
            foreach ($item in $diagnose) {
                $answer = $answers[$item.VmName]
                $diagnosis = Get-ProofAvdVmView -Item $item -SubscriptionId $SubscriptionId -RetrySeconds $PollSeconds
                if ($null -ne $answer -and $answer.State -eq 'Succeeded') {
                    $item.Guest = $answer.Facts
                }
                elseif ($null -ne $answer) {
                    $diagnosis += "; de VM zelf: $($answer.State)"
                }
                $item.Diagnosis = $diagnosis
            }
            # What the agent and AppLocker wrote down since the boot, from every host that still answers: one Run Command per script,
            # all hosts next to each other.
            $answering = @($diagnose | Where-Object { $null -ne $_.Guest })
            if ($answering.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
                $eventsText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdAgentEvents.ps1'))
                $eventAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $answering -SubscriptionId $SubscriptionId -ScriptText $eventsText -Name 'rise-avd-events' `
                    -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
                foreach ($item in $answering) {
                    $answer = $eventAnswers[$item.VmName]
                    $parsed = $(if ($null -ne $answer -and $answer.State -eq 'Succeeded') { ConvertFrom-ProofAvdAgentEvents -Output $answer.Output } else { $null })
                    if ($null -ne $parsed -and $parsed.Header) {
                        $item.AgentEvents = $parsed
                    }
                    else {
                        $state.Notes.Add("De gebeurtenissen van de agent zijn van $($item.ComputerName) niet opgehaald: de VM gaf geen bruikbaar antwoord.")
                    }
                }
            }
            if ($answering.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
                $lockerText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdAppLockerEvents.ps1'))
                $lockerAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $answering -SubscriptionId $SubscriptionId -ScriptText $lockerText -Name 'rise-avd-applocker' `
                    -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
                foreach ($item in $answering) {
                    $answer = $lockerAnswers[$item.VmName]
                    $parsed = $(if ($null -ne $answer -and $answer.State -eq 'Succeeded') { ConvertFrom-ProofAvdAppLockerEvents -Output $answer.Output } else { $null })
                    if ($null -ne $parsed -and $parsed.Header) {
                        $item.AppLocker = $parsed
                    }
                    else {
                        $state.Notes.Add("De meting van AppLocker is van $($item.ComputerName) niet opgehaald: de VM gaf geen bruikbaar antwoord.")
                    }
                }
            }
            $state.Phases['diagnose'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 9b1. A host whose registration gave no fact at least once: what does PowerShell say about the script files that the handler
        # left, and what in the combination of the script text and its argument is refused? Only now, after the chain and in front of the
        # log of the handler (so that the starts of these Run Commands show there): every Run Command costs the VM agent time, and run
        # 51910559200 made about ten of them in front of the restart, after which az vm restart took more than eight minutes.
        $refusedHosts = @($hosts | Where-Object { $_.RegisterDetails.Count -gt 0 -and -not [string]::IsNullOrEmpty($_.VmId) })
        if ($refusedHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            try {
                Get-ProofAvdScriptPolicy `
                    -Hosts $refusedHosts -SubscriptionId $SubscriptionId -ProofDirectory $ProofDirectory `
                    -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -BudgetScale $BudgetScale
                Invoke-ProofAvdRegistrationControls `
                    -Hosts $refusedHosts -SubscriptionId $SubscriptionId -ProofDirectory $ProofDirectory -RegistrationScript $guestScript `
                    -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -BudgetScale $BudgetScale
            }
            catch {
                $state.Notes.Add('De meting na een geweigerde registratie (beleid van PowerShell en controles) is niet gelukt: ' + (Protect-RiseText -Text $_.Exception.Message))
            }
            $state.Phases['weigering'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 9b2. A Run Command that ended without a single fact never ran its script: what did the Run Command handler in the VM write
        # down about it? One Run Command for every host where that happened, also for a host that got through on the second attempt.
        $handlerHosts = @($hosts | Where-Object { $_.HandlerLogWanted })
        if ($handlerHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            $handlerText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-RunCommandLog.ps1'))
            $handlerAnswers = Invoke-ProofAvdGuestCheck `
                -Hosts $handlerHosts -SubscriptionId $SubscriptionId -ScriptText $handlerText -Name 'rise-avd-handler' `
                -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
            foreach ($item in $handlerHosts) {
                $answer = $handlerAnswers[$item.VmName]
                $parsed = $(if ($null -ne $answer -and $answer.State -eq 'Succeeded') { ConvertFrom-ProofAvdHandlerLog -Output $answer.Output } else { $null })
                if ($null -ne $parsed -and $parsed.Header) {
                    $item.HandlerLog = $parsed
                }
                else {
                    $state.Notes.Add("Het logboek van de Run Command-handler is van $($item.ComputerName) niet opgehaald: de VM gaf geen bruikbaar antwoord.")
                }
            }
            $state.Phases['handlerlog'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 9c. A host that stays Available but sends no heartbeat after the restart, or that keeps a failed health check from before the
        # restart: what brings it back (a measurement for the repair step that RISE will need; never part of the verdict).
        $silent = @($hosts | Where-Object {
            $_.Stage -eq 'failed' -and $null -ne $_.Guest -and
            (([string] $_.Failure) -like 'herstart: geen hartslag*' -or ([string] $_.Failure) -like 'herstart: gezondheidscontrole mislukt*')
        })
        if ($silent.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            try {
                Invoke-ProofAvdRecovery `
                    -Hosts $silent -SubscriptionId $SubscriptionId -PoolId $poolId -ApiVersion $api `
                    -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds -BudgetScale $BudgetScale
            }
            catch {
                $state.Notes.Add('De herstelproef voor een host zonder hartslag stopte: ' + (Protect-RiseText -Text $_.Exception.Message))
            }
            $state.Phases['herstelproef'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 10. One last look at the whole pool, in one answer: exactly our hosts and no others, each
        # Available without a failed check and drained. A host that was healthy once but is not now,
        # or a session host that is not ours, fails the proof.
        $phaseStart = [datetime]::UtcNow
        $inventoryOk = $false
        $inventory = [pscustomobject]@{ Checked = $false; SessionHosts = 0; NotOurs = 0; Unhealthy = 0 }
        if ([datetime]::UtcNow -lt $DeadlineUtc) {
            $last = Invoke-ProofAvdRest `
                -Method get -ResourceId "$poolId/sessionHosts" -ApiVersion $api `
                -SubscriptionId $SubscriptionId -Attempts 2 -RetrySeconds $PollSeconds
            if ($last.Success) {
                $everyone = @(Get-ProofValue -InputObject $last.Data -Name 'value' -Default @())
                $inventory.Checked = $true
                $inventory.SessionHosts = $everyone.Count
                $inventory.NotOurs = Get-ProofAvdUnmatchedCount -SessionHosts $everyone -Hosts @($hosts)
                $finalStates = @(Get-ProofAvdHostStates -SessionHosts $everyone -Hosts @($hosts | Where-Object { $_.Stage -eq 'drained' }))
                foreach ($current in $finalStates) {
                    if (-not ($current.Found -and
                        $current.Status -eq 'Available' -and
                        $current.FailedChecks.Count -eq 0 -and
                        $null -ne $current.AllowNewSession -and
                        -not [bool] $current.AllowNewSession)) {
                        $inventory.Unhealthy++
                        $item = @($hosts | Where-Object { $_.ComputerName -eq $current.ComputerName })[0]
                        $item.Failure = 'eindcontrole: niet meer Available, met een mislukte controle of niet gedraind'
                        $item.Stage = 'failed'
                    }
                }
                $inventoryOk = ($inventory.NotOurs -eq 0 -and $inventory.Unhealthy -eq 0 -and $inventory.SessionHosts -eq $HostCount)
            }
        }
        $state.Inventory = $inventory
        $state.Phases['eindcontrole'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds

        # 10a. What PowerShell allows in the VM and what happens when a script is started in the ways that matter for RISE
        # (guest\Measure-LanguageMode.ps1), one Run Command for all drained hosts. Never a reason to fail the proof.
        $languageHosts = @($hosts | Where-Object { $_.Stage -eq 'drained' })
        if ($languageHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            try {
                $languageText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Measure-LanguageMode.ps1'))
                $languageAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $languageHosts -SubscriptionId $SubscriptionId -ScriptText $languageText -Name 'rise-avd-lang' `
                    -TimeoutMinutes (4 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
                foreach ($item in $languageHosts) {
                    $answer = $languageAnswers[$item.VmName]
                    if ($null -ne $answer -and $answer.State -eq 'Succeeded' -and $answer.Facts.ContainsKey('clmthis')) {
                        $item.Language = $answer.Facts
                    }
                    else {
                        $why = $(if ($null -eq $answer) { 'geen antwoord' } elseif ($answer.State -eq 'Succeeded') { 'het antwoord had niet het verwachte feit' } else { $answer.State })
                        $state.Notes.Add("De meting van de taalmodus gaf van $($item.ComputerName) geen bruikbaar antwoord: $why$(if ($null -ne $answer -and $answer.Reason) { " ($($answer.Reason))" } else { '' }).")
                    }
                }
            }
            catch {
                $state.Notes.Add('De meting van de taalmodus in de VM is niet gelukt: ' + (Protect-RiseText -Text $_.Exception.Message))
            }
            $state.Phases['taalmodus'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 10a2. AppLocker in the VM after the restart (guest\Get-AvdAppLockerEvents.ps1), one Run Command for all drained hosts: does the
        # policy enforce on this VM, and what did it block? The image enforces AppLocker on some VMs and not on others, and a host that
        # stops sending heartbeats may be one that enforces. Never a reason to fail the proof.
        $lockerHosts = @($hosts | Where-Object { $_.Stage -eq 'drained' })
        if ($lockerHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            try {
                $lockerText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdAppLockerEvents.ps1'))
                $lockerAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $lockerHosts -SubscriptionId $SubscriptionId -ScriptText $lockerText -Name 'rise-avd-applocker' `
                    -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
                foreach ($item in $lockerHosts) {
                    $answer = $lockerAnswers[$item.VmName]
                    $parsed = $(if ($null -ne $answer -and $answer.State -eq 'Succeeded') { ConvertFrom-ProofAvdAppLockerEvents -Output $answer.Output } else { $null })
                    if ($null -ne $parsed -and $parsed.Header) {
                        $item.AppLocker = $parsed
                    }
                    else {
                        $why = $(if ($null -eq $answer) { 'geen antwoord' } elseif ($answer.State -eq 'Succeeded') { 'het antwoord had niet de verwachte vorm' } else { $answer.State })
                        $state.Notes.Add("De meting van AppLocker gaf van $($item.ComputerName) geen bruikbaar antwoord: $why.")
                    }
                }
            }
            catch {
                $state.Notes.Add('De meting van AppLocker in de VM is niet gelukt: ' + (Protect-RiseText -Text $_.Exception.Message))
            }
            $state.Phases['applocker'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 10a3. The list of the agent (guest\Get-AvdAgentEvents.ps1) also for the hosts that did get through the chain: the comparison
        # for a host that did not. Never a reason to fail the proof.
        $baselineHosts = @($hosts | Where-Object { $_.Stage -eq 'drained' })
        if ($baselineHosts.Count -gt 0 -and [datetime]::UtcNow -lt $DeadlineUtc) {
            $phaseStart = [datetime]::UtcNow
            try {
                $baselineText = [System.IO.File]::ReadAllText((Join-Path $ProofDirectory 'guest\Get-AvdAgentEvents.ps1'))
                $baselineAnswers = Invoke-ProofAvdGuestCheck `
                    -Hosts $baselineHosts -SubscriptionId $SubscriptionId -ScriptText $baselineText -Name 'rise-avd-events' `
                    -TimeoutMinutes (3 * $BudgetScale) -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds
                foreach ($item in $baselineHosts) {
                    $answer = $baselineAnswers[$item.VmName]
                    $parsed = $(if ($null -ne $answer -and $answer.State -eq 'Succeeded') { ConvertFrom-ProofAvdAgentEvents -Output $answer.Output } else { $null })
                    if ($null -ne $parsed -and $parsed.Header) {
                        $item.AgentEvents = $parsed
                    }
                    else {
                        $state.Notes.Add("De gebeurtenissen van de agent gaven van $($item.ComputerName) geen bruikbaar antwoord.")
                    }
                }
            }
            catch {
                $state.Notes.Add('De gebeurtenissen van de agent in de VM zijn niet opgehaald: ' + (Protect-RiseText -Text $_.Exception.Message))
            }
            $state.Phases['agent-gebeurtenissen'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
        }

        # 10b. The audit events of App Control, from the host whose log was made bigger (with scope platform only about the AVD
        # and Azure components). Meant for the owner of the allow list of the image; never a reason to fail the proof: a problem
        # is a note.
        if ($CollectCiSigners -and $ciHostName) {
            $ciItem = @($hosts | Where-Object { $_.VmName -eq $ciHostName -and $_.Stage -ne 'new' })[0]
            if ($CiSoakMinutes -gt 0 -and $null -ne $ciItem) {
                # What the agent and the extensions of AVD and Azure do after a while (health checks, updates) is in the log only
                # later, so the host keeps running until it has been registered this long, as far as the time of the proof allows.
                if ($ciItem.Registered -and $ciItem.ScriptDoneUtc -is [datetime] -and $null -ne $ciItem.RegisteredSeconds) {
                    $phaseStart = [datetime]::UtcNow
                    $registeredUtc = $ciItem.ScriptDoneUtc.AddSeconds($ciItem.RegisteredSeconds)
                    $until = $registeredUtc.AddMinutes($CiSoakMinutes * $BudgetScale)
                    $latest = $DeadlineUtc.AddMinutes(-12 * $BudgetScale)
                    if ($until -gt $latest) {
                        $until = $latest
                    }
                    $wait = [int] [math]::Ceiling(($until - [datetime]::UtcNow).TotalSeconds)
                    if ($wait -gt 0) {
                        Write-ProofAvdLog "Wachten voor de gebeurtenissen van Code Integrity, tot de host $CiSoakMinutes minuten geregistreerd is: nog $wait s."
                        Start-Sleep -Seconds $wait
                    }
                    $state.CiSoak = [pscustomobject]@{
                        Requested = $CiSoakMinutes
                        Registered = [math]::Round(([datetime]::UtcNow - $registeredUtc).TotalMinutes, 1)
                        SinceRestart = $(if ($ciItem.RestartDoneUtc -is [datetime]) { [math]::Round(([datetime]::UtcNow - $ciItem.RestartDoneUtc).TotalMinutes, 1) } else { $null })
                    }
                    $state.Phases['wachten-ci'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
                }
                else {
                    $state.Notes.Add("Er is niet gewacht met de gebeurtenissen van Code Integrity: $($ciItem.ComputerName) registreerde niet.")
                }
            }
            if ($null -eq $ciItem -or [datetime]::UtcNow -ge $DeadlineUtc) {
                $state.Notes.Add('De gebeurtenissen van Code Integrity zijn niet opgehaald: de host kwam niet zo ver, of de tijd van de hele proef was op.')
            }
            else {
                $phaseStart = [datetime]::UtcNow
                try {
                    $state.CiSigners = Invoke-ProofAvdCiEvidence `
                        -Item $ciItem -SubscriptionId $SubscriptionId -ProofDirectory $ProofDirectory -DeadlineUtc $DeadlineUtc `
                        -PollSeconds $PollSeconds -BudgetScale $BudgetScale -MaxChunks $CiMaxChunks `
                        -ToolPath $CiToolPath -SignersFile $CiSignersFile -Scope $CiScope `
                        -ExportDirectory $CiExportDirectory -ExportKey $CiExportKey
                }
                catch {
                    $state.Notes.Add('De gebeurtenissen van Code Integrity zijn niet opgehaald: ' + (Protect-RiseText -Text $_.Exception.Message))
                }
                $state.Phases['code-integrity'] = ([datetime]::UtcNow - $phaseStart).TotalSeconds
            }
        }

        # With a profile in the user data of the VM the lockdown of the image must have applied. A run that
        # did not apply it does not pass, whatever the AVD chain did: it would say nothing about a closed firewall.
        $lockdownOk = $true
        if ($RiseProfileId) {
            foreach ($item in $hosts) {
                $item.LockdownProblem = Get-ProofAvdLockdownProblem -Facts $item.Guest
            }
            $lockdownOk = (@($hosts | Where-Object { $_.LockdownProblem }).Count -eq 0)
        }

        $drained = @($hosts | Where-Object { $_.Stage -eq 'drained' }).Count
        $state.Passed = ($drained -eq $HostCount) -and $tokenRevoked -and $inventoryOk -and $lockdownOk
        $state.Verdict = if ($state.Passed) {
            "Alle $HostCount session hosts doorliepen de keten: Entra-join, registratie, herstart, drain, en de eindcontrole van de pool klopt" +
            $(if ($RiseProfileId) { '. De lockdown van het image was bij elke host toegepast' } else { '' }) + '.'
        }
        else {
            "$drained van de $HostCount session hosts doorliepen de hele keten" +
            $(if (-not $tokenRevoked) { '; het registratietoken is niet bevestigd ingetrokken' } else { '' }) +
            $(if (-not $inventoryOk) { '; de eindcontrole van de pool klopt niet of kon niet worden gedaan' } else { '' }) +
            $(if (-not $lockdownOk) { "; de lockdown van het image was bij $(@($hosts | Where-Object { $_.LockdownProblem }).Count) host(s) niet toegepast, zodat deze run niets zegt over een dichte firewall" } else { '' }) + '.'
        }
    }
    catch {
        $state.Passed = $false
        $state.Verdict = 'De AVD-fase stopte: ' + (Protect-RiseText -Text $_.Exception.Message)
        Write-ProofAvdLog $state.Verdict
    }
    finally {
        # A token that is still in memory goes out of the pool at once, without waiting for the cleanup.
        if ($null -ne $token) {
            $late = Invoke-ProofAvdRest `
                -Method patch -ResourceId $poolId -ApiVersion $api -SubscriptionId $SubscriptionId `
                -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } `
                -Attempts 2 -RetrySeconds $PollSeconds
            $state.TokenRevoked = $late.Success
            $token = $null
        }
        # A Run Command that was submitted and not yet removed (an error or a stop halfway) goes too.
        foreach ($item in @($hosts | Where-Object { $_.RunCommand -in @('submitted', 'delete-failed') })) {
            $goneAll = $true
            foreach ($leftoverName in @($script:RunCommandNames)) {
                $gone = Invoke-ProofAvdRest `
                    -Method delete -ResourceId "$($item.VmId)/runCommands/$leftoverName" `
                    -ApiVersion $script:ComputeApiVersion -SubscriptionId $SubscriptionId `
                    -Attempts 2 -RetrySeconds $PollSeconds
                if (-not ($gone.Success -or $gone.NotFound)) {
                    $goneAll = $false
                }
            }
            $item.RunCommand = if ($goneAll) { 'deleted' } else { 'delete-failed' }
        }
        if (@($hosts | Where-Object { $_.RunCommand -eq 'delete-failed' }).Count -gt 0) {
            $state.Notes.Add('Het Run Command van een of meer VM''s is niet verwijderd; het gaat mee met het verwijderen van de groep, en het registratietoken is ingetrokken.')
        }
        if ($hosts.Count -gt 0 -and @($hosts | Where-Object { $_.BootstrapRestart }).Count -gt 0) {
            $state.Notes.Add("$(@($hosts | Where-Object { $_.BootstrapRestart }).Count) VM('s) vroegen na de installatie om een herstart en kregen die voordat de registratie werd afgewacht.")
        }
        $state.Hosts = @($hosts)
        $state.LeftBehindDevices = @(
            $hosts | Where-Object { $_.AadJoined -eq 'YES' } | ForEach-Object { $_.ComputerName }
        )
        $state.PossibleDevices = @(
            $hosts |
                Where-Object { $_.AadJoined -ne 'YES' -and $_.Extension -in @('geslaagd', 'mislukt', 'tijdslimiet') } |
                ForEach-Object { $_.ComputerName }
        )
    }
    return $state
}

Export-ModuleMember -Function @(
    'Assert-ProofAvdRegion',
    'ConvertFrom-ProofAvdFacts',
    'Get-ProofAvdEgressCost',
    'Get-ProofAvdHostStates',
    'Get-ProofAvdLockdownProblem',
    'Get-ProofAvdProviderLocations',
    'Invoke-ProofAvd',
    'Invoke-ProofAvdVmScript',
    'Invoke-ProofAvdCiEvidence',
    'ConvertFrom-ProofAvdEvidenceHeader',
    'Get-ProofAvdEvidenceChunk',
    'ConvertFrom-ProofAvdEvidencePayload',
    'ConvertTo-ProofAvdSealedFiles',
    'ConvertFrom-ProofAvdSealedFiles',
    'New-ProofAvdNames',
    'New-ProofAvdState',
    'Select-ProofAvdHosts',
    'Stop-ProofAvdHostsAtDeadline',
    'Test-ProofAvdSessionHostMatch',
    'Test-ProofAvdRestartGateSettled',
    'Get-ProofAvdUnmatchedCount',
    'Get-ProofAvdVmView',
    'ConvertFrom-ProofAvdBootTime',
    'ConvertFrom-ProofAvdAgentEvents',
    'ConvertFrom-ProofAvdAppLockerEvents',
    'Add-ProofAvdTimeline',
    'Invoke-ProofAvdGuestCheck',
    'ConvertTo-ProofAvdSafeText',
    'Get-ProofAvdRunCommandDetail',
    'Get-ProofAvdRunCommandStart',
    'ConvertFrom-ProofAvdHandlerLog',
    'ConvertTo-ProofAvdInlineScript',
    'Restart-ProofAvdVms',
    'Submit-ProofAvdDeployment',
    'Wait-ProofAvdCondition',
    'Wait-ProofAvdDeployments'
)
