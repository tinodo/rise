Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

$probePath = Join-Path $script:RuntimePayload 'probe.ps1'

function Invoke-Probe {
    param([string] $Root, [string] $Lib, [hashtable] $Providers)
    $output = & $probePath -Root $Root -LibPath $Lib -Providers $Providers
    return , @($output)
}

function Assert-ValidProbeJson {
    param([string] $Json, [string] $Message)
    Assert-True ($Json -cmatch '\A[\x20-\x7e]+\z') "$Message : ASCII op een regel"
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($Json) -lt 3500) "$Message : kleiner dan 3500 bytes"
    $violations = @(Test-JsonAgainstSchema -Json $Json -SchemaFile 'probe.schema.json')
    Assert-Equal 0 $violations.Count ("$Message : geldig volgens probe.schema.json " + ($violations -join '; '))
}

Invoke-ImageTest -Name 'Probe: alles in orde geeft ready true, een regel JSON, geldig volgens het schema' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $output = Invoke-Probe -Root $root -Lib $lib -Providers (New-RuntimeGoodProviders)
        Assert-Equal 1 $output.Count 'precies een uitvoerregel'
        Assert-True ($output[0] -is [string]) 'tekst'
        Assert-ValidProbeJson -Json $output[0] -Message 'gereed'
        $probe = $output[0] | ConvertFrom-Json
        Assert-True $probe.ready 'ready'
        Assert-Equal 0 @($probe.reasons).Count 'geen redenen'
        Assert-Equal '2026.12.1' $probe.imageVersion 'imageVersion uit build-info.json'
        Assert-Equal '26200.1000' $probe.windowsBuild 'windowsBuild uit build-info.json'
        Assert-Equal 'exam-sample' $probe.profile 'profiel-id'
        Assert-Equal 29 @($probe.checks.PSObject.Properties).Count 'negenentwintig checks: de vijftien vaste, rebootDone, policyFilesMatch, machinePolicyEffective, platformAppsPresent, appControlNoForeignPacks, commandLineAuditingOff, shellValidates, captureLeftoverProfile, buildMarkerAbsent, xamlFixPresent, accessibilityMatches, enforcementProven, firewallKeywordsResolved en hostUpdatesOff'
        Assert-Equal 0 $LASTEXITCODE 'afsluitcode 0'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: een mislukte check geeft ready false met de juiste korte reden' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $inactiveAllow = New-RuntimeAppControlState -AllowActive $false
        $inactiveDeny = New-RuntimeAppControlState -DenyActive $false
        $auditDeny = New-RuntimeAppControlState -DenyMode 'audit'
        $inactivePack = New-RuntimeAppControlState -PacksActive $false
        $withoutDeny = New-RuntimeAppControlState -WithDeny $false
        $samePending = '{"schemaVersion":1,"result":"success","pendingReboot":true,"pending":["appcontrol-deny"],"bootTime":"2026-12-21T12:30:00Z"}' | ConvertFrom-Json
        $noMachine = [pscustomobject]@{ MachineExpected = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 }); MachineActual = @{ 'k' = @{ 'n' = 1 } }; NonAdminExpected = @([pscustomobject]@{ scope = 'nonadmin'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 }); NonAdminActual = $null }
        $differentMachine = [pscustomobject]@{ MachineExpected = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 }); MachineActual = @{ 'k' = @{ 'n' = 2 } }; NonAdminExpected = @([pscustomobject]@{ scope = 'nonadmin'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 }); NonAdminActual = @{ 'k' = @{ 'n' = 1 } } }
        $cases = @(
            @{ Name = 'FirstBoot'; Block = { $null }; Check = 'firstBootCompleted'; Reason = 'first-boot-incomplete' },
            @{ Name = 'FirstBoot'; Block = { $samePending }.GetNewClosure(); Check = 'rebootDone'; Reason = 'reboot-pending' },
            @{ Name = 'Listeners'; Block = { , @(5985) }; Check = 'winrmClosed'; Reason = 'winrm-listening' },
            @{ Name = 'DeviceGuard'; Block = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 1; SecurityServicesRunning = @(1, 2) } }; Check = 'vbsRunning'; Reason = 'vbs-not-running' },
            @{ Name = 'DeviceGuard'; Block = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 2; SecurityServicesRunning = @(1) } }; Check = 'hvciRunning'; Reason = 'hvci-not-running' },
            @{ Name = 'AppLockerService'; Block = { 'Stopped' }; Check = 'appLockerRunning'; Reason = 'applocker-not-running' },
            @{ Name = 'AppLockerHash'; Block = { 'f' * 64 }; Check = 'appLockerRulesMatch'; Reason = 'applocker-rules-differ' },
            @{ Name = 'AppControl'; Block = { param($Profile) , $inactiveAllow }.GetNewClosure(); Check = 'appControlAllowEnforced'; Reason = 'appcontrol-allow-not-enforced' },
            @{ Name = 'AppControl'; Block = { param($Profile) , $inactivePack }.GetNewClosure(); Check = 'appControlAllowEnforced'; Reason = 'appcontrol-allow-not-enforced' },
            @{ Name = 'AppControl'; Block = { param($Profile) , $inactiveDeny }.GetNewClosure(); Check = 'appControlDenyEnforced'; Reason = 'appcontrol-deny-not-enforced' },
            @{ Name = 'AppControl'; Block = { param($Profile) , $auditDeny }.GetNewClosure(); Check = 'appControlDenyEnforced'; Reason = 'appcontrol-deny-not-enforced' },
            @{ Name = 'AppControl'; Block = { param($Profile) , $withoutDeny }.GetNewClosure(); Check = 'appControlDenyEnforced'; Reason = 'appcontrol-deny-not-enforced' },
            @{ Name = 'Packs'; Block = { param($Profile, $Ceiling) , @([pscustomobject]@{ Name = 'rise-testapp'; Ok = $false }) }; Check = 'packsPresent'; Reason = 'packs-missing' },
            @{ Name = 'PlatformApps'; Block = { param($Profile) , @([pscustomobject]@{ Name = 'edge'; Ok = $false }) }; Check = 'platformAppsPresent'; Reason = 'platform-app-missing' },
            @{ Name = 'ForeignPacks'; Block = { param($Profile, $Ceiling) , [string[]] @('rise-matlab') }; Check = 'appControlNoForeignPacks'; Reason = 'appcontrol-foreign-pack' },
            @{ Name = 'CommandLineAudit'; Block = { , [string[]] @('cmdline-auditing-enabled') }; Check = 'commandLineAuditingOff'; Reason = 'cmdline-auditing-on' },
            @{ Name = 'FirewallDetails'; Block = { param($Names) $null }; Check = 'firewallRulesMatch'; Reason = 'firewall-rules-differ' },
            @{ Name = 'FirewallProfiles'; Block = { , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Allow'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' }) }; Check = 'firewallDefaultBlock'; Reason = 'firewall-not-default-block' },
            @{ Name = 'FirewallKeywords'; Block = { , @([pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000011}'; Keyword = 'exam.example.nl'; AutoResolve = $true; Addresses = [string[]] @(); PlatformConflict = $null; StrictConflict = $null }) }; Check = 'firewallKeywordsResolved'; Reason = 'firewall-keywords-empty' },
            @{ Name = 'HostUpdates'; Block = { $state = New-RuntimeHostUpdates; $state.Services = @([pscustomobject]@{ Name = 'wuauserv'; StartType = 'Manual' }, [pscustomobject]@{ Name = 'edgeupdate'; StartType = 'Disabled' }, [pscustomobject]@{ Name = 'edgeupdatem'; StartType = 'Disabled' }); $state }; Check = 'hostUpdatesOff'; Reason = 'host-updates-on' },
            @{ Name = 'PolicyFiles'; Block = { param($Profile) $noMachine }.GetNewClosure(); Check = 'policyFilesMatch'; Reason = 'policy-files-differ'; Also = @{ Name = 'MachineRegistry'; Block = { param($Keys) @{ 'k' = @{ 'n' = 1 } } } } },
            @{ Name = 'PolicyFiles'; Block = { param($Profile) $differentMachine }.GetNewClosure(); Check = 'policyFilesMatch'; Reason = 'policy-files-differ'; Also = @{ Name = 'MachineRegistry'; Block = { param($Keys) @{ 'k' = @{ 'n' = 1 } } } } },
            @{ Name = 'MachineRegistry'; Block = { param($Keys) @{} }; Check = 'machinePolicyEffective'; Reason = 'machine-policy-not-effective' },
            @{ Name = 'MachineRegistry'; Block = { param($Keys) @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 0 } } }; Check = 'machinePolicyEffective'; Reason = 'machine-policy-not-effective' },
            @{ Name = 'Shell'; Block = { [pscustomobject]@{ Expected = ('b' * 64); Actual = ('c' * 64) } }; Check = 'shellPresent'; Reason = 'shell-mismatch' },
            @{ Name = 'ShellValidation'; Block = { [pscustomobject]@{ ExitCode = 1; Output = 'FOUT: onbekend veld'; TimedOut = $false } }; Check = 'shellValidates'; Reason = 'shell-rejects-profile' },
            @{ Name = 'EnforcementState'; Block = { $null }; Check = 'enforcementProven'; Reason = 'applocker-proof-pending' },
            @{ Name = 'EnforcementState'; Block = { [pscustomobject]@{ schemaVersion = 1; phase = 'boot'; state = 'never'; bootTime = '2026-12-21T12:30:00Z'; startedTime = '2026-12-21T12:31:00Z'; time = '2026-12-21T12:40:00Z'; attempts = 20; blockedAfterSeconds = $null; repairedBy = $null; ladder = @(); diagnose = '' } }; Check = 'enforcementProven'; Reason = 'applocker-not-enforcing' },
            @{ Name = 'CaptureLeftovers'; Block = { , @([pscustomobject]@{ Name = 'rise-sysprep'; Path = 'x'; Sid = 'S-1-5-21-1-2-3-1001'; Source = 'profile'; Loaded = $false }) }; Check = 'captureLeftoverProfile'; Reason = 'capture-leftover-profile' },
            @{ Name = 'BuildMarker'; Block = { $true }; Check = 'buildMarkerAbsent'; Reason = 'build-marker-present' },
            @{ Name = 'WindowsRevision'; Block = { [pscustomobject]@{ Build = '26200'; Revision = 8737 } }; Check = 'xamlFixPresent'; Reason = 'xaml-fix-missing' }
        )
        foreach ($case in $cases) {
            $providers = New-RuntimeGoodProviders
            $providers[$case.Name] = $case.Block
            if ($case.ContainsKey('Also')) { $providers[$case.Also.Name] = $case.Also.Block }
            $output = Invoke-Probe -Root $root -Lib $lib -Providers $providers
            Assert-Equal 1 $output.Count ('een regel voor ' + $case.Check)
            Assert-ValidProbeJson -Json $output[0] -Message $case.Check
            $probe = $output[0] | ConvertFrom-Json
            Assert-True (-not $probe.ready) ($case.Check + ': niet gereed')
            Assert-Equal $case.Reason (@($probe.reasons) -join ',') ($case.Check + ': alleen deze reden')
            Assert-True ($probe.checks.($case.Check) -eq $false) ($case.Check + ': check onwaar')
        }
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: voor de herstart is de machine niet gereed (pendingReboot), na de herstart wel' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $pending = '{"schemaVersion":1,"result":"success","pendingReboot":true,"pending":["appcontrol-allow","appcontrol-deny","applocker-service"],"bootTime":"2026-12-21T12:00:00Z"}' | ConvertFrom-Json
        $notActive = New-RuntimeAppControlState -AllowActive $false -DenyActive $false -PacksActive $false

        # Voor de herstart: dezelfde opstart als waarin de eerste start liep, applicatiecontrole nog niet geladen.
        $before = New-RuntimeGoodProviders
        $before['FirstBoot'] = { $pending }.GetNewClosure()
        $before['BootTime'] = { [datetime]::SpecifyKind([datetime]::new(2026, 12, 21, 12, 0, 0), [System.DateTimeKind]::Utc) }
        $before['AppControl'] = { param($Profile) , $notActive }.GetNewClosure()
        $before['AppLockerService'] = { 'Stopped' }
        $output = Invoke-Probe -Root $root -Lib $lib -Providers $before
        Assert-ValidProbeJson -Json $output[0] -Message 'voor de herstart'
        $probe = $output[0] | ConvertFrom-Json
        Assert-True (-not $probe.ready) 'niet gereed voor de herstart'
        Assert-Equal 'reboot-pending,appcontrol-allow-not-enforced,appcontrol-deny-not-enforced,applocker-not-running,applocker-proof-pending' (@($probe.reasons) -join ',') 'de redenen: herstart nodig, wat nog niet actief is en het bewijs van de kanarie voor deze opstart dat er nog niet is'
        Assert-True ($probe.checks.rebootDone -eq $false) 'rebootDone onwaar'

        # Na de herstart: de machine is later opgestart en alles is actief; de kanarie bij het opstarten heeft voor deze opstart bewezen dat AppLocker weigert.
        $after = New-RuntimeGoodProviders
        $after['FirstBoot'] = { $pending }.GetNewClosure()
        $after['BootTime'] = { [datetime]::SpecifyKind([datetime]::new(2026, 12, 21, 12, 20, 0), [System.DateTimeKind]::Utc) }
        $after['EnforcementState'] = { [pscustomobject]@{ schemaVersion = 1; phase = 'boot'; state = 'blocked'; bootTime = '2026-12-21T12:20:00Z'; startedTime = '2026-12-21T12:21:00Z'; time = '2026-12-21T12:22:00Z'; attempts = 1; blockedAfterSeconds = 70; repairedBy = $null; ladder = @(); diagnose = '' } }
        $output = Invoke-Probe -Root $root -Lib $lib -Providers $after
        Assert-ValidProbeJson -Json $output[0] -Message 'na de herstart'
        $probe = $output[0] | ConvertFrom-Json
        Assert-True $probe.ready 'gereed na de herstart'
        Assert-True ($probe.checks.rebootDone -eq $true) 'rebootDone waar'

        # Een herstart die niet is gebeurd, maar waarvan de opstarttijd alleen een paar seconden afwijkt, telt niet.
        $jitter = New-RuntimeGoodProviders
        $jitter['FirstBoot'] = { $pending }.GetNewClosure()
        $jitter['BootTime'] = { [datetime]::SpecifyKind([datetime]::new(2026, 12, 21, 12, 0, 1), [System.DateTimeKind]::Utc) }
        $output = Invoke-Probe -Root $root -Lib $lib -Providers $jitter
        Assert-True (-not ($output[0] | ConvertFrom-Json).ready) 'een opstarttijd een seconde later is dezelfde opstart'

        # Zonder pendingReboot is er geen herstart nodig. Een geslaagde staat zonder dat veld telt niet.
        $none = New-RuntimeGoodProviders
        $none['FirstBoot'] = { '{"schemaVersion":1,"result":"success","pendingReboot":false,"pending":[],"bootTime":"2026-12-21T12:30:00Z"}' | ConvertFrom-Json }
        Assert-True ((Invoke-Probe -Root $root -Lib $lib -Providers $none)[0] | ConvertFrom-Json).ready 'pendingReboot false: gereed zonder herstart'
        $legacy = New-RuntimeGoodProviders
        $legacy['FirstBoot'] = { '{"schemaVersion":1,"result":"success"}' | ConvertFrom-Json }
        $legacyProbe = (Invoke-Probe -Root $root -Lib $lib -Providers $legacy)[0] | ConvertFrom-Json
        Assert-True (-not $legacyProbe.ready) 'een geslaagde staat zonder pendingReboot telt niet'
        Assert-Equal 'reboot-pending' (@($legacyProbe.reasons) -join ',') 'met de reden reboot-pending'
        $noBootTime = New-RuntimeGoodProviders
        $noBootTime['FirstBoot'] = { $pending }.GetNewClosure()
        $noBootTime['BootTime'] = { $null }
        Assert-True (-not ((Invoke-Probe -Root $root -Lib $lib -Providers $noBootTime)[0] | ConvertFrom-Json).ready) 'een onbekende opstarttijd telt niet als herstart'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: een fout in een provider geeft probe-error en de rest blijft werken' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $providers = New-RuntimeGoodProviders
        $providers['Listeners'] = { throw 'poortlijst kapot' }
        $output = Invoke-Probe -Root $root -Lib $lib -Providers $providers
        Assert-ValidProbeJson -Json $output[0] -Message 'providerfout'
        $probe = $output[0] | ConvertFrom-Json
        Assert-True (-not $probe.ready) 'niet gereed'
        Assert-True (@($probe.reasons) -contains 'probe-error') 'probe-error staat in de redenen'
        Assert-True (@($probe.reasons) -contains 'winrm-listening') 'de bijbehorende check is onwaar'
        Assert-True ($probe.checks.firewallDefaultBlock -eq $true) 'de andere checks zijn gewoon uitgevoerd'
        Assert-True ($output[0] -notmatch 'poortlijst') 'de tekst van de fout staat niet in de uitvoer'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: de module ontbreekt of de map klopt niet: ready false met probe-error, geen fout' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $empty = Join-Path $workspace 'leeg'
        New-Item -ItemType Directory -Path $empty | Out-Null
        $output = Invoke-Probe -Root (Join-Path $workspace 'RISE') -Lib $empty -Providers (New-RuntimeGoodProviders)
        Assert-Equal 1 $output.Count 'een uitvoerregel zonder module'
        Assert-ValidProbeJson -Json $output[0] -Message 'zonder module'
        $probe = $output[0] | ConvertFrom-Json
        Assert-True (-not $probe.ready) 'niet gereed'
        Assert-Equal 'probe-error' (@($probe.reasons) -join ',') 'alleen probe-error'
        Assert-True ($null -eq $probe.imageVersion -and $null -eq $probe.profile) 'onbekend is null'
        Assert-Equal 0 $LASTEXITCODE 'afsluitcode 0'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: in een eigen proces komt er een regel JSON op de uitvoer, niets op de foutuitvoer, afsluitcode 0' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $support = Join-Path $script:RuntimeTestsRoot 'Test-RuntimeContract.vm.ps1'
        $wrapper = Join-Path $workspace 'wrapper.ps1'
        $lines = @(
            'param([string] $Probe, [string] $Root, [string] $Lib, [string] $Support)',
            '. $Support',
            '$providers = New-RuntimeGoodProviders',
            '& $Probe -Root $Root -LibPath $Lib -Providers $providers',
            'exit $LASTEXITCODE'
        )
        [IO.File]::WriteAllText($wrapper, ($lines -join "`r`n"), [Text.Encoding]::ASCII)
        $result = Invoke-RuntimeChildScript -Script $wrapper -Arguments @('-Probe', $probePath, '-Root', $root, '-Lib', $lib, '-Support', $support)
        Assert-Equal 0 $result.ExitCode 'afsluitcode'
        Assert-Equal '' $result.Stderr.Trim() 'niets op de foutuitvoer'
        $text = $result.Stdout.TrimEnd("`r", "`n")
        Assert-True ($text -cnotmatch "[\r\n]") 'een regel'
        Assert-ValidProbeJson -Json $text -Message 'kindproces'
        Assert-True ($text | ConvertFrom-Json).ready 'ready true met goede providers'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Probe: met de echte providers en zonder de andere modules is het resultaat nog steeds geldig JSON' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        $lib = Join-Path $workspace 'lib'
        New-Item -ItemType Directory -Path $lib | Out-Null
        Copy-Item -LiteralPath (Join-Path $script:RuntimeLib 'RiseVm.psm1') -Destination (Join-Path $lib 'RiseVm.psm1')
        $result = Invoke-RuntimeChildScript -Script $probePath -Arguments @('-Root', $root, '-LibPath', $lib)
        Assert-Equal 0 $result.ExitCode 'afsluitcode'
        Assert-Equal '' $result.Stderr.Trim() 'niets op de foutuitvoer'
        $text = $result.Stdout.TrimEnd("`r", "`n")
        Assert-True ($text -cnotmatch "[\r\n]") 'een regel'
        Assert-ValidProbeJson -Json $text -Message 'echte providers'
        $probe = $text | ConvertFrom-Json
        Assert-True (-not $probe.ready) 'een machine zonder eerste start is niet gereed'
        Assert-True (@($probe.reasons) -contains 'first-boot-incomplete') 'eerste start niet gedaan'
        Assert-True (@($probe.reasons) -contains 'probe-error') 'ontbrekende modules geven probe-error'
        Assert-Equal 29 @($probe.checks.PSObject.Properties).Count 'alle checks aanwezig'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
