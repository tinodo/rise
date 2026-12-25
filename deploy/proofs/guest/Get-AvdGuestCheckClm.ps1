# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, after the VM was restarted: the
# pipeline puts this text in front of guest\Get-AvdGuestCheck.ps1. When the session is in FullLanguage nothing here
# happens and that script (which uses .NET) runs. When the language mode is anything else (an enforced allow list of the
# image runs a script that it does not allow in Constrained Language Mode), this part answers instead and ends the script,
# with the same facts for what the proof needs: did the VM really start again, are the AVD services up, is the agent
# registered, did the first start of the image succeed, is the firewall closed, what does the probe of the image say, what
# does the log say about the agent. It leaves out what needs .NET (the TCP tests, the address tool of the agent, the list
# of dropped connections); `clmreduced=yes` says so, and the summary of the proof says so too.
#
# Only cmdlets, operators and property reads: no method calls, no type literals outside a cast, no Add-Type, no
# New-Object, no Invoke-Expression. A test parses this file and fails on anything else, and runs it in a constrained
# session. Facts are written at the top level only (never from a function that returns a value). Nothing is changed and
# the registration token is never read: the registry is asked only whether the agent is registered. The probe runs
# through the call operator in a new powershell.exe (-File would dot-source the script, see Measure-LanguageMode.ps1).
if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    function Write-Fact {
        param([string] $Name, [string] $Value)
        Write-Output ('rise.' + $Name + '=' + $Value)
    }

    function Get-ShortText {
        param([AllowNull()] [string] $Text, [int] $Max)

        $line = (([string] $Text) -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -First 1)
        if (-not $line) {
            return 'none'
        }
        $line = ([string] $line) -replace '[^A-Za-z0-9._-]', '-'
        return ($line -replace ('^(.{1,' + $Max + '}).*$'), '$1')
    }

    function Get-ServiceFact {
        param([string] $Name)

        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) {
            return 'Missing'
        }
        return [string] $service.Status
    }

    function Get-JsonField {
        param([AllowNull()] [object] $Object, [string] $Name)

        if ($null -eq $Object) {
            return $null
        }
        $property = $Object.PSObject.Properties[$Name]
        if ($null -eq $property) {
            return $null
        }
        return $property.Value
    }

    function Get-EventCountFact {
        param([string] $LogName, [int[]] $Id, [datetime] $Since, [string[]] $Provider = @(), [string] $MessagePattern = '')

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

    Write-Fact 'langmode' ([string] $ExecutionContext.SessionState.LanguageMode)
    Write-Fact 'clmreduced' 'yes'

    $localBoot = $null
    try {
        $system = Get-CimInstance -ClassName Win32_OperatingSystem
        $localBoot = $system.LastBootUpTime
        $offsetMinutes = [int] $system.CurrentTimeZone
        Write-Fact 'boottime' ([string] [long] ((($localBoot.Ticks - 621355968000000000) / 10000000) - ($offsetMinutes * 60)))
        Write-Fact 'uptime' ([string] [int] ($system.LocalDateTime - $localBoot).TotalSeconds)
    }
    catch {
        Write-Fact 'boottime' 'unknown'
    }

    Write-Fact 'bootloader' (Get-ServiceFact -Name 'RDAgentBootLoader')
    Write-Fact 'rdagent' (Get-ServiceFact -Name 'RdAgent')
    Write-Fact 'termservice' (Get-ServiceFact -Name 'TermService')
    Write-Fact 'guestagent' (Get-ServiceFact -Name 'WindowsAzureGuestAgent')

    $registered = 'unknown'
    try {
        $key = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent' -Name 'IsRegistered' -ErrorAction Stop
        $registered = [string] [int] $key.IsRegistered
    }
    catch {
        $registered = 'unknown'
    }
    Write-Fact 'registered' $registered

    $joined = 'unknown'
    try {
        $joined = $(
            if ((& (Join-Path $env:SystemRoot 'System32\dsregcmd.exe') /status 2>&1 | Out-String) -match '(?m)^\s*AzureAdJoined\s*:\s*YES\s*$') { 'YES' } else { 'NO' }
        )
    }
    catch {
        $joined = 'unknown'
    }
    Write-Fact 'aadjoined' $joined

    $firstResult = 'none'
    $firstFailure = 'none'
    $firstReboot = 'unknown'
    $firstFirewall = 'unknown'
    try {
        $firstPath = Join-Path $env:SystemDrive 'RISE\state\first-boot.json'
        if (Test-Path -LiteralPath $firstPath -PathType Leaf) {
            $first = (Get-Content -LiteralPath $firstPath -Raw) | ConvertFrom-Json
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
    Write-Fact 'fbresult' $firstResult
    Write-Fact 'fbfailure' $firstFailure
    Write-Fact 'fbreboot' $firstReboot
    Write-Fact 'fbfirewall' $firstFirewall

    $firewallOut = 'unknown'
    $firewallOn = 'unknown'
    $firewallSource = 'cmdlet'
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
        # The module of the firewall cmdlets may not load in a constrained session: read the same two values from the local
        # firewall policy in the registry (1 blocks outbound by default and 1 switches the profile on; absent means allow and on).
        try {
            $policyPath = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy'
            $outList = @()
            $onList = @()
            foreach ($profileKey in @('DomainProfile', 'StandardProfile', 'PublicProfile')) {
                $values = Get-ItemProperty -Path ($policyPath + '\' + $profileKey) -ErrorAction Stop
                $outAction = Get-JsonField -Object $values -Name 'DefaultOutboundAction'
                $enabled = Get-JsonField -Object $values -Name 'EnableFirewall'
                $outList += $(if ($null -ne $outAction -and [int] $outAction -eq 1) { 'Block' } else { 'Allow' })
                $onList += $(if ($null -ne $enabled -and [int] $enabled -eq 0) { 'False' } else { 'True' })
            }
            $firewallOut = $outList -join '-'
            $firewallOn = $onList -join '-'
            $firewallSource = 'registry'
        }
        catch {
            $firewallOut = 'unknown'
        }
    }
    Write-Fact 'fwout' $firewallOut
    Write-Fact 'fwon' $firewallOn
    Write-Fact 'fwsource' $firewallSource

    $probeState = 'none'
    $probeReady = 'unknown'
    $probeVersion = 'unknown'
    $probeReasons = @()
    $probeExit = 'unknown'
    $probeOutLength = 'unknown'
    $probeErrLength = 'unknown'
    $probeErrText = 'none'
    $probeKeys = 'none'
    $probePath = Join-Path $env:SystemDrive 'RISE\probe.ps1'
    $probeErrFile = Join-Path $env:SystemRoot 'Temp\rise-probe-error.txt'
    try {
        if (Test-Path -LiteralPath $probePath -PathType Leaf) {
            $probeState = 'error'
            $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $probeText = (& $shell -NoProfile -ExecutionPolicy Bypass -Command ("& '" + $probePath + "'") 2> $probeErrFile | Out-String)
            $probeExit = [string] $LASTEXITCODE
            $probeFailure = [string] (Get-Content -LiteralPath $probeErrFile -Raw -ErrorAction SilentlyContinue)
            $probeOutLength = [string] $probeText.Length
            $probeErrLength = [string] $probeFailure.Length
            $probeErrText = Get-ShortText -Text $probeFailure -Max 55
            $document = ($probeText -replace '^\s+|\s+$', '') | ConvertFrom-Json
            $probeState = 'ran'
            if ($null -ne $document) {
                $names = (@($document.PSObject.Properties | ForEach-Object { $_.Name }) -join '.') -replace '[^A-Za-z0-9._-]', '-'
                if ($names) {
                    $probeKeys = $names -replace '^(.{1,55}).*$', '$1'
                }
            }
            $readyText = [string] (Get-JsonField -Object $document -Name 'ready')
            if ($readyText -cmatch '^(True|False)$') {
                $probeReady = $(if ($readyText -ceq 'True') { 'true' } else { 'false' })
            }
            $versionText = [string] (Get-JsonField -Object $document -Name 'imageVersion')
            if ($versionText -cmatch '^[0-9]+(\.[0-9]+){1,3}$') {
                $probeVersion = $versionText
            }
            $probeReasons = @(Get-JsonField -Object $document -Name 'reasons' | Where-Object { ([string] $_) -cmatch '^[a-z0-9-]{1,48}$' } | ForEach-Object { [string] $_ })
        }
    }
    catch {
        $null = $_
    }
    finally {
        Remove-Item -LiteralPath $probeErrFile -Force -ErrorAction SilentlyContinue
    }
    Write-Fact 'probestate' $probeState
    if ($probeState -ne 'none') {
        Write-Fact 'probeexit' $probeExit
        Write-Fact 'probeoutlen' $probeOutLength
        Write-Fact 'probeerrlen' $probeErrLength
        Write-Fact 'probeerrtext' $probeErrText
        Write-Fact 'probekeys' $probeKeys
    }
    if ($probeState -eq 'ran') {
        Write-Fact 'probeready' $probeReady
        Write-Fact 'probeversion' $probeVersion
        Write-Fact 'probecount' ([string] $probeReasons.Count)
        $reasonNames = @('probereasona', 'probereasonb', 'probereasonc', 'probereasond')
        $reasonSlot = 0
        foreach ($reason in @($probeReasons | Select-Object -First 4)) {
            Write-Fact $reasonNames[$reasonSlot] ([string] $reason)
            $reasonSlot++
        }
    }

    $errors = @()
    try {
        $errors = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = @('WVD-Agent', 'RDAgentBootLoader'); Level = 2; StartTime = ((Get-Date) - (New-TimeSpan -Hours 1)) } -ErrorAction SilentlyContinue)
    }
    catch {
        $errors = @()
    }
    Write-Fact 'agenterrors' ([string] $errors.Count)
    $last = 0
    if ($errors.Count -gt 0) {
        $last = [int] $errors[0].Id
    }
    Write-Fact 'lasterrorid' ([string] $last)

    $drops = 'unknown'
    try {
        $dropped = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 5157; StartTime = ((Get-Date) - (New-TimeSpan -Hours 2)) } -MaxEvents 3000 -ErrorAction SilentlyContinue |
            Where-Object { [string] $_.Properties[2].Value -eq '%%14593' })
        $drops = [string] $dropped.Count
    }
    catch {
        $drops = 'unknown'
    }
    Write-Fact 'fwdrops' $drops

    $audit = 'unknown'
    try {
        $policy = & (Join-Path $env:SystemRoot 'System32\auditpol.exe') /get '/subcategory:{0CCE9226-69AE-11D9-BED3-505054503030}' /r 2>&1 | Out-String
        $audit = $(if ($policy -match '(?i)failure') { 'failure' } elseif ($policy -match '(?i)no auditing') { 'none' } else { 'unknown' })
    }
    catch {
        $audit = 'unknown'
    }
    Write-Fact 'fwaudit' $audit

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
    Write-Fact 'bootstart' $bootStart

    $since = (Get-Date) - (New-TimeSpan -Hours 1)
    if ($null -ne $localBoot) {
        $since = $localBoot
    }
    $agentProviders = @('WVD-Agent', 'RDAgentBootLoader')
    Write-Fact 'evgateway' (Get-EventCountFact -LogName 'Application' -Id @(3703) -Since $since -Provider $agentProviders)
    Write-Fact 'evsocket' (Get-EventCountFact -LogName 'Application' -Id @(3019) -Since $since -Provider $agentProviders)
    Write-Fact 'evbroker' (Get-EventCountFact -LogName 'Application' -Id @(3277) -Since $since -Provider $agentProviders)
    Write-Fact 'svctimeouts' (Get-EventCountFact -LogName 'System' -Id @(7000, 7009, 7011) -Since $since -Provider @('Service Control Manager') -MessagePattern 'RDAgentBootLoader|Remote Desktop Agent Loader')
    exit 0
}
