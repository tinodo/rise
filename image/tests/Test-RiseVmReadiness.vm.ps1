Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

$sampleProfileJson = [IO.File]::ReadAllText((Join-Path $script:RuntimeExamples 'profile.sample.json'))
$ceilingJson = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}'
$fixedCheckNames = @('firstBootCompleted', 'rebootDone', 'profileValid', 'profileApplied', 'appControlAllowEnforced', 'appControlDenyEnforced',
    'appControlNoForeignPacks', 'commandLineAuditingOff', 'vbsRunning', 'hvciRunning', 'winrmClosed', 'firewallDefaultBlock', 'firewallRulesMatch', 'firewallKeywordsResolved', 'appLockerRunning',
    'appLockerRulesMatch', 'packsPresent', 'platformAppsPresent', 'edgePolicyPresent', 'policyFilesMatch', 'machinePolicyEffective', 'hostUpdatesOff', 'shellPresent', 'shellValidates', 'captureLeftoverProfile', 'buildMarkerAbsent', 'xamlFixPresent',
    'accessibilityMatches', 'enforcementProven')

# Providers waarbij alles klopt. Een test verandert een provider om een fout na te bootsen.
function New-GoodProviders {
    return (New-RuntimeGoodProviders -ProfileJson $sampleProfileJson -CeilingJson $ceilingJson)
}

function Assert-OnlyFails {
    param([hashtable] $Providers, [string] $Check, [string] $Code, [string] $Message)
    $readiness = Get-RiseReadiness -Providers $Providers
    Assert-True (-not $readiness.Ready) "$Message : niet gereed"
    Assert-True ($readiness.Checks[$Check] -eq $false) "$Message : check $Check is onwaar"
    Assert-Equal $Code ($readiness.Reasons -join ',') "$Message : alleen de reden $Code"
}

Invoke-ImageTest -Name 'Gereed: alle checks waar, in de vaste volgorde en met de vaste namen' -Action {
    $readiness = Get-RiseReadiness -Providers (New-GoodProviders)
    Assert-True $readiness.Ready ('gereed: ' + ($readiness.Reasons -join ','))
    Assert-Equal 0 $readiness.Reasons.Count 'geen redenen'
    Assert-Equal ($fixedCheckNames -join ',') (@($readiness.Checks.Keys) -join ',') 'namen en volgorde van de 29 checks'
    foreach ($name in $fixedCheckNames) { Assert-True ($readiness.Checks[$name] -eq $true) "$name is waar" }
    Assert-Equal 'exam-sample' $readiness.ProfileId 'profiel-id'
    Assert-Equal 0 $readiness.Errors.Count 'geen providerfouten'
}

Invoke-ImageTest -Name 'Gereed: elke check wordt onwaar als de stand niet klopt (een fout per keer)' -Action {
    $p = New-GoodProviders; $p.FirstBoot = { [pscustomobject]@{ schemaVersion = 1; result = 'failed' } }
    Assert-OnlyFails $p 'firstBootCompleted' 'first-boot-incomplete' 'eerste start mislukt'
    $p = New-GoodProviders; $p.FirstBoot = { $null }
    Assert-OnlyFails $p 'firstBootCompleted' 'first-boot-incomplete' 'geen first-boot.json'
    $p = New-GoodProviders; $p.FirstBoot = { [pscustomobject]@{ schemaVersion = 1; result = 'success'; pendingReboot = $true; pending = @('appcontrol-deny'); bootTime = '2026-12-21T12:30:00Z' } }
    Assert-OnlyFails $p 'rebootDone' 'reboot-pending' 'de machine is na de eerste start niet herstart'

    $p = New-GoodProviders; $p.Profile = { '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["nep"],"sites":[]}' | ConvertFrom-Json }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['profileValid'] -eq $false -and $readiness.Reasons -contains 'profile-invalid') 'profiel buiten het plafond is ongeldig'
    $p = New-GoodProviders; $p.Profile = { '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}' | ConvertFrom-Json }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['profileValid'] -eq $false) 'een startpagina buiten de websites van het profiel is ongeldig'

    $p = New-GoodProviders; $p.ProfileHash = { 'c' * 64 }
    Assert-OnlyFails $p 'profileApplied' 'profile-not-applied' 'profiel gewijzigd na het toepassen'
    $p = New-GoodProviders; $p.Applied = { $null }
    Assert-OnlyFails $p 'profileApplied' 'profile-not-applied' 'niet toegepast'
    $p = New-GoodProviders; $p.Applied = { [pscustomobject]@{ schemaVersion = 1; profileId = 'ander'; profileSha256 = ('a' * 64) } }
    Assert-OnlyFails $p 'profileApplied' 'profile-not-applied' 'ander profiel toegepast'

    $audit = New-RuntimeAppControlState -AllowMode 'audit'
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $audit }.GetNewClosure()
    Assert-OnlyFails $p 'appControlAllowEnforced' 'appcontrol-allow-not-enforced' 'toegestane lijst in auditmodus'
    $auditDeny = New-RuntimeAppControlState -DenyMode 'audit'
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $auditDeny }.GetNewClosure()
    Assert-OnlyFails $p 'appControlDenyEnforced' 'appcontrol-deny-not-enforced' 'verbodslijst in auditmodus'
    $noDeny = New-RuntimeAppControlState -WithDeny $false
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $noDeny }.GetNewClosure()
    Assert-OnlyFails $p 'appControlDenyEnforced' 'appcontrol-deny-not-enforced' 'verbodslijst ontbreekt'
    $notLoaded = New-RuntimeAppControlState -DenyActive $false
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $notLoaded }.GetNewClosure()
    Assert-OnlyFails $p 'appControlDenyEnforced' 'appcontrol-deny-not-enforced' 'verbodslijst nog niet geladen (komt pas na de herstart)'
    $noPack = New-RuntimeAppControlState -Packs @()
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $noPack }.GetNewClosure()
    Assert-OnlyFails $p 'appControlAllowEnforced' 'appcontrol-allow-not-enforced' 'de aanvulling van het pakket ontbreekt'
    $inactivePack = New-RuntimeAppControlState -PacksActive $false
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , $inactivePack }.GetNewClosure()
    Assert-OnlyFails $p 'appControlAllowEnforced' 'appcontrol-allow-not-enforced' 'de aanvulling van het pakket is nog niet actief'
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , @() }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'appcontrol-allow-not-enforced,appcontrol-deny-not-enforced' ($readiness.Reasons -join ',') 'geen beleid'
    $p = New-GoodProviders; $p.AppControl = { param($Profile) , @([pscustomobject]@{ Role = 'System'; IsActive = $true; IsAuthorized = $true; Mode = 'enforced' }) }
    Assert-Equal 'appcontrol-allow-not-enforced,appcontrol-deny-not-enforced' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'een systeembeleid telt niet mee'

    $p = New-GoodProviders; $p.DeviceGuard = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 1; SecurityServicesRunning = @(1, 2) } }
    Assert-OnlyFails $p 'vbsRunning' 'vbs-not-running' 'VBS aan maar niet actief'
    $p = New-GoodProviders; $p.DeviceGuard = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 2; SecurityServicesRunning = @(1) } }
    Assert-OnlyFails $p 'hvciRunning' 'hvci-not-running' 'HVCI niet actief'
    $p = New-GoodProviders; $p.DeviceGuard = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 2; SecurityServicesRunning = @() } }
    Assert-OnlyFails $p 'hvciRunning' 'hvci-not-running' 'geen enkele beveiligingsdienst'

    $p = New-GoodProviders; $p.Listeners = { , @(135, 5985) }
    Assert-OnlyFails $p 'winrmClosed' 'winrm-listening' 'poort 5985'
    $p = New-GoodProviders; $p.Listeners = { , @(5986) }
    Assert-OnlyFails $p 'winrmClosed' 'winrm-listening' 'poort 5986'
    $p = New-GoodProviders; $p.Listeners = { $null }
    Assert-OnlyFails $p 'winrmClosed' 'winrm-listening' 'onbekend telt als niet gesloten'

    $p = New-GoodProviders; $p.FirewallProfiles = {
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultOutboundAction = 'Allow' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' })
    }
    Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' 'een profiel laat uitgaand toe'
    $p = New-GoodProviders; $p.FirewallProfiles = {
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Private'; Enabled = 'False'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' })
    }
    Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' 'firewall uit voor een profiel'
    $p = New-GoodProviders; $p.FirewallProfiles = {
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' })
    }
    Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' 'een profiel ontbreekt'
    $p = New-GoodProviders; $p.FirewallProfiles = {
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'NotConfigured' }, [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' })
    }
    Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' 'NotConfigured is niet Block'

    $p = New-GoodProviders; $p.FirewallRules = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'Core Networking - DNS') }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'een extra regel'
    $p = New-GoodProviders; $p.FirewallRules = { , @('rise-azure-wireserver', 'rise-edge-sites-1') }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'een regel ontbreekt'
    $p = New-GoodProviders; $p.FirewallRules = { , @('RISE-Testapp-License', 'rise-azure-wireserver', 'Rise-Edge-Sites-1') }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'hoofdletters in regelnamen maken niets uit'
    $p = New-GoodProviders; $p.FirewallExpected = { $null }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'geen verwachte lijst'
    $p = New-GoodProviders; $p.FirewallExpected = { [pscustomobject]@{ schemaVersion = 1; time = 'x'; rules = @() } }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'een lege verwachte lijst is verdacht'

    $p = New-GoodProviders; $p.AppLockerService = { 'Stopped' }
    Assert-OnlyFails $p 'appLockerRunning' 'applocker-not-running' 'Application Identity gestopt'
    $p = New-GoodProviders; $p.AppLockerHash = { 'd' * 64 }
    Assert-OnlyFails $p 'appLockerRulesMatch' 'applocker-rules-differ' 'andere AppLocker-regels'
    $p = New-GoodProviders; $p.AppLockerExpected = { $null }
    Assert-OnlyFails $p 'appLockerRulesMatch' 'applocker-rules-differ' 'geen vastgelegde hash'
    $p = New-GoodProviders; $p.AppLockerHash = { $null }
    Assert-OnlyFails $p 'appLockerRulesMatch' 'applocker-rules-differ' 'geen effectieve regels'

    $p = New-GoodProviders; $p.Packs = { param($Profile, $Ceiling) , @([pscustomobject]@{ Name = 'rise-testapp'; Ok = $false }) }
    Assert-OnlyFails $p 'packsPresent' 'packs-missing' 'pakket niet aanwezig'
    $p = New-GoodProviders; $p.Packs = { param($Profile, $Ceiling) , @() }
    Assert-OnlyFails $p 'packsPresent' 'packs-missing' 'geen enkel pakket gevonden'

    $p = New-GoodProviders; $p.Shell = { [pscustomobject]@{ Expected = ('b' * 64); Actual = ('e' * 64) } }
    Assert-OnlyFails $p 'shellPresent' 'shell-mismatch' 'andere shell'
    $p = New-GoodProviders; $p.Shell = { [pscustomobject]@{ Expected = $null; Actual = ('e' * 64) } }
    Assert-OnlyFails $p 'shellPresent' 'shell-mismatch' 'geen hash in het manifest'

    # Het profiel van het tijdelijke account waarmee het image is vastgelegd moet na de eerste start weg zijn.
    $leftover = [pscustomobject]@{ Name = 'rise-sysprep'; Path = (Join-Path (Join-Path 'C:\' 'Users') 'rise-sysprep'); Sid = 'S-1-5-21-1-2-3-1001'; Source = 'profile'; Loaded = $false }
    $p = New-GoodProviders; $p.CaptureLeftovers = { , @($leftover) }.GetNewClosure()
    Assert-OnlyFails $p 'captureLeftoverProfile' 'capture-leftover-profile' 'een verweesd profiel van het vastleggen staat er nog'
    $p = New-GoodProviders; $p.CaptureLeftovers = { , @([pscustomobject]@{ Name = 'rise-sysprep'; Path = 'x'; Sid = 'S-1-5-21-1-2-3-1001'; Source = 'profile'; Loaded = $true }) }
    Assert-OnlyFails $p 'captureLeftoverProfile' 'capture-leftover-profile' 'ook een geladen profiel telt'
    $p = New-GoodProviders; $p.CaptureLeftovers = { throw 'WMI geweigerd' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['captureLeftoverProfile'] -eq $false) 'een provider die niet antwoordt: niet vast te stellen, dus onwaar'
    Assert-Equal 'capture-leftover-profile,probe-error' ($readiness.Reasons -join ',') 'de reden en probe-error'
    $p = New-GoodProviders; $p.CaptureLeftovers = { $null }
    Assert-OnlyFails $p 'captureLeftoverProfile' 'capture-leftover-profile' 'geen antwoord (null) is niet vast te stellen'
    $p = New-GoodProviders; $p.CaptureLeftovers = { , @() }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'een lege lijst is in orde'

    # De markering van de bouw-VM hoort er op een examen-VM niet te zijn: zolang ze er is, doet first-boot.ps1 niets.
    $p = New-GoodProviders; $p.BuildMarker = { $true }
    Assert-OnlyFails $p 'buildMarkerAbsent' 'build-marker-present' 'de markering van de bouw-VM staat nog in het image'
    $p = New-GoodProviders; $p.BuildMarker = { throw 'schijf onleesbaar' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['buildMarkerAbsent'] -eq $false) 'een provider die niet antwoordt: niet vast te stellen, dus onwaar'
    Assert-Equal 'build-marker-present,probe-error' ($readiness.Reasons -join ',') 'de reden en probe-error'
    $p = New-GoodProviders; $p.BuildMarker = { $null }
    Assert-OnlyFails $p 'buildMarkerAbsent' 'build-marker-present' 'geen antwoord (null) is niet vast te stellen'
    $p = New-GoodProviders; $p.Remove('BuildMarker')
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['buildMarkerAbsent'] -eq $false) 'zonder provider is niet vast te stellen dat de markering weg is'
    Assert-Equal 'build-marker-present,probe-error' ($readiness.Reasons -join ',') 'zonder provider: de reden en probe-error'
    $p = New-GoodProviders; $p.BuildMarker = { $false }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'geen markering is in orde'

    # De Windows-update die de vertraagde registratie van de XAML-pakketten herstelt (KB5072911): build 26100 en 26200 vanaf revisie 8973 (2026-07 D, 28 juli 2026), niet meer
    # dan dat. De check bewijst niet dat de pakketten zijn geregistreerd en niet dat een aanmelding werkt.
    foreach ($case in @(
            @{ Build = '26200'; Revision = 8973; Ok = $true; Text = 'de eerste update van eind juli 2026 (26200.8973)' },
            @{ Build = '26200'; Revision = 10253; Ok = $true; Text = 'de nieuwste update van december 2026 (26200.10253)' },
            @{ Build = '26100'; Revision = 8973; Ok = $true; Text = 'ook 24H2 heeft dezelfde revisie (26100.8973)' },
            @{ Build = '26200'; Revision = 8972; Ok = $false; Text = 'een revisie eronder (26200.8972)' },
            @{ Build = '26200'; Revision = 8737; Ok = $false; Text = 'de preview van 23 juni 2026 (KB5095093, 26200.8737) is geleidelijk uitgerold en telt niet' },
            @{ Build = '26100'; Revision = 4946; Ok = $false; Text = 'een 24H2-build van augustus 2025 (26100.4946)' },
            @{ Build = '26300'; Revision = 1; Ok = $true; Text = 'een nieuwere versie is niet gedocumenteerd en telt niet mee (26300.1)' },
            @{ Build = '22631'; Revision = 1; Ok = $true; Text = 'Windows 11 23H2 heeft deze XAML-pakketten niet (22631.1)' })) {
        $windows = [pscustomobject]@{ Build = $case.Build; Revision = $case.Revision }
        $p = New-GoodProviders; $p.WindowsRevision = { $windows }.GetNewClosure()
        if ($case.Ok) { Assert-True (Get-RiseReadiness -Providers $p).Ready ('xamlFixPresent: ' + $case.Text) }
        else { Assert-OnlyFails $p 'xamlFixPresent' 'xaml-fix-missing' $case.Text }
    }
    foreach ($case in @(
            @{ Name = 'geen antwoord (null)'; Block = { $null } },
            @{ Name = 'een leeg object'; Block = { [pscustomobject]@{} } },
            @{ Name = 'een revisie als tekst'; Block = { [pscustomobject]@{ Build = '26200'; Revision = '10253' } } },
            @{ Name = 'een build zonder cijfers'; Block = { [pscustomobject]@{ Build = 'x'; Revision = 10253 } } },
            @{ Name = 'een negatieve revisie'; Block = { [pscustomobject]@{ Build = '26200'; Revision = -1 } } })) {
        $p = New-GoodProviders; $p.WindowsRevision = $case.Block
        Assert-OnlyFails $p 'xamlFixPresent' 'xaml-fix-missing' ('niet vast te stellen: ' + $case.Name)
    }
    $p = New-GoodProviders; $p.WindowsRevision = { throw 'register onleesbaar' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['xamlFixPresent'] -eq $false) 'een provider die niet antwoordt: niet vast te stellen, dus onwaar'
    Assert-Equal 'xaml-fix-missing,probe-error' ($readiness.Reasons -join ',') 'de reden en probe-error'
    $p = New-GoodProviders; $p.Remove('WindowsRevision')
    Assert-Equal 'xaml-fix-missing,probe-error' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'zonder provider is niet vast te stellen dat de update erin zit'

    $machineExpected = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 })
    $nonAdminExpected = @([pscustomobject]@{ scope = 'nonadmin'; key = 'K'; name = 'N'; type = 'String'; value = 'x' })
    $files = {
        param($MachineActual, $NonAdminActual, $MachineGpt = $true, $NonAdminGpt = $true)
        return [pscustomobject]@{ MachineExpected = $machineExpected; MachineActual = $MachineActual; MachineGpt = $MachineGpt; NonAdminExpected = $nonAdminExpected; NonAdminActual = $NonAdminActual; NonAdminGpt = $NonAdminGpt }
    }
    $p = New-GoodProviders
    $p.MachineRegistry = { param($Keys) @{ 'k' = @{ 'n' = 1 } } }
    $p.PolicyFiles = { param($Profile) & $files @{ 'k' = @{ 'n' = 1 } } @{ 'k' = @{ 'n' = 'x' } } }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'beide lagen komen overeen'
    $p.PolicyFiles = { param($Profile) & $files @{ 'k' = @{ 'n' = 1 } } @{ 'k' = @{ 'n' = 'x' } } $false $true }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'de gpt.ini van de computer klopt niet (zonder die lijst past de engine het beleid niet toe)'
    $p.PolicyFiles = { param($Profile) & $files @{ 'k' = @{ 'n' = 1 } } @{ 'k' = @{ 'n' = 'x' } } $true $false }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'de gpt.ini van de laag voor niet-beheerders klopt niet'
    $p.PolicyFiles = { param($Profile) [pscustomobject]@{ MachineExpected = $machineExpected; MachineActual = @{ 'k' = @{ 'n' = 1 } }; NonAdminExpected = $nonAdminExpected; NonAdminActual = @{ 'k' = @{ 'n' = 'x' } } } }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'zonder gegevens over de gpt.ini is het niet gelukt'
    $p.PolicyFiles = { param($Profile) & $files $null @{ 'k' = @{ 'n' = 'x' } } }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'het bestand van de computer ontbreekt'
    $p.PolicyFiles = { param($Profile) & $files @{ 'k' = @{ 'n' = 1 } } @{ 'k' = @{ 'n' = 'y' } } }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'een andere waarde in de laag voor niet-beheerders'
    $p.PolicyFiles = { param($Profile) & $files @{ 'k' = @{ 'n' = 1 } } @{} }.GetNewClosure()
    Assert-OnlyFails $p 'policyFilesMatch' 'policy-files-differ' 'de laag voor niet-beheerders mist de sleutel'
    $p.PolicyFiles = { param($Profile) $null }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'policy-files-differ,machine-policy-not-effective' ($readiness.Reasons -join ',') 'geen gegevens over het beleid: beide controles van het beleid mislukken'
}

Invoke-ImageTest -Name 'Gereed: de Edge-controle vergelijkt het register met wat het profiel vraagt' -Action {
    $p = New-GoodProviders; $p.EdgeActual = { param($Keys) @{ 'software\policies\microsoft\edge\urlblocklist' = @{ '1' = '*' } } }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'toegestane lijst ontbreekt in het register'
    $p = New-GoodProviders; $p.EdgeActual = { param($Keys)
        @{ 'software\policies\microsoft\edge\urlblocklist' = @{ '1' = '*' }
            'software\policies\microsoft\edge\urlallowlist' = @{ '1' = 'https://.exam.example.nl'; '2' = 'https://.elders.example.nl' }
            'software\policies\microsoft\edge'              = @{ 'homepagelocation' = 'https://exam.example.nl/start' } }
    }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'een bredere lijst dan het profiel'
    $p = New-GoodProviders; $p.EdgeActual = { param($Keys)
        @{ 'software\policies\microsoft\edge\urlblocklist' = @{ '1' = '*' }
            'software\policies\microsoft\edge\urlallowlist' = @{ '1' = 'https://.exam.example.nl' }
            'software\policies\microsoft\edge'              = @{ 'homepagelocation' = 'https://elders.example.nl/' } }
    }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'een andere startpagina'
    $p = New-GoodProviders; $p.EdgeActual = { param($Keys)
        @{ 'software\policies\microsoft\edge\urlblocklist' = @{ '1' = '*' }
            'software\policies\microsoft\edge\urlallowlist' = @{ '1' = 'https://.EXAM.example.nl' }
            'software\policies\microsoft\edge'              = @{ 'homepagelocation' = 'https://exam.example.nl/start' } }
    }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'waarden zijn hoofdlettergevoelig'
    $p = New-GoodProviders; $p.EdgeExpected = { param($Profile) , @() }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'zonder verwachte instellingen is het niet gelukt'
    $p = New-GoodProviders; $p.EdgeExpected = { param($Profile)
        , @([pscustomobject]@{ Scope = 'machine'; Key = 'SOFTWARE\Policies\Microsoft\Edge'; Name = 'Lijst'; Type = 'MultiString'; Value = @('a', 'b') }) }
    $p.EdgeActual = { param($Keys) @{ 'software\policies\microsoft\edge' = @{ 'lijst' = [string[]] @('a', 'b') } } }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'hoofdletters in de eigenschappen van de andere module (Key, Name, Value) en MultiString'
    $p.EdgeActual = { param($Keys) @{ 'software\policies\microsoft\edge' = @{ 'lijst' = [string[]] @('b', 'a') } } }
    Assert-OnlyFails $p 'edgePolicyPresent' 'edge-policy-missing' 'MultiString in een andere volgorde'
}

Invoke-ImageTest -Name 'Gereed: de controle van de computer vergelijkt de echte registerwaarden met alle instellingen van de computer, ook buiten Policies' -Action {
    $outside = [pscustomobject]@{ scope = 'machine'; key = 'SYSTEM\CurrentControlSet\Control\DeviceGuard'; name = 'EnableVirtualizationBasedSecurity'; type = 'DWord'; value = 1 }
    $edge = [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge'; name = 'DownloadRestrictions'; type = 'DWord'; value = 3 }
    $nonAdmin = @([pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Microsoft\Windows NT\Terminal Services'; name = 'fInheritInitialProgram'; type = 'DWord'; value = 0 })
    $files = [pscustomobject]@{
        MachineExpected  = @($edge, $outside)
        MachineActual    = @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 }; 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = 1 } }
        MachineGpt       = $true
        NonAdminExpected = $nonAdmin
        NonAdminActual   = @{ 'software\policies\microsoft\windows nt\terminal services' = @{ 'finheritinitialprogram' = 0 } }
        NonAdminGpt      = $true
    }
    $captured = @{ Keys = $null }
    $p = New-GoodProviders
    $p.PolicyFiles = { param($Profile) $files }.GetNewClosure()
    $p.MachineRegistry = {
        param($Keys)
        $captured.Keys = $Keys
        @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 }; 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = [int] 1 } }
    }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'alle waarden staan in het register'
    Assert-Equal 'SOFTWARE\Policies\Microsoft\Edge,SYSTEM\CurrentControlSet\Control\DeviceGuard' ($captured.Keys -join ',') 'de provider krijgt de sleutels van alle instellingen van de computer, ook die buiten Policies'

    $p.MachineRegistry = { param($Keys) @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 } } }
    Assert-OnlyFails $p 'machinePolicyEffective' 'machine-policy-not-effective' 'een waarde buiten Policies ontbreekt in het register'
    $p.MachineRegistry = { param($Keys) @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 }; 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = 0 } } }
    Assert-OnlyFails $p 'machinePolicyEffective' 'machine-policy-not-effective' 'een waarde buiten Policies is gewijzigd'
    $p.MachineRegistry = { param($Keys) $null }
    Assert-OnlyFails $p 'machinePolicyEffective' 'machine-policy-not-effective' 'geen gegevens uit het register'
    $p.MachineRegistry = { param($Keys) throw 'register onleesbaar' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'machine-policy-not-effective,probe-error' ($readiness.Reasons -join ',') 'een fout bij het lezen geeft ook probe-error'

    # Een laag voor niet-beheerders (HKCU van een student) is niet te lezen zonder aangemelde student: daar geldt alleen het bestand.
    $p = New-GoodProviders
    $p.PolicyFiles = { param($Profile) [pscustomobject]@{ MachineExpected = @($edge); MachineActual = @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 } }; MachineGpt = $true; NonAdminExpected = $nonAdmin; NonAdminActual = @{ 'software\policies\microsoft\windows nt\terminal services' = @{ 'finheritinitialprogram' = 0 } }; NonAdminGpt = $true } }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'de laag voor niet-beheerders hoeft niet in het register te staan'
}

Invoke-ImageTest -Name 'Firewall: de probe vergelijkt per regel richting, actie, protocol, poorten, adressen en binding, en de standaardacties van alle profielen' -Action {
    $inbound = {
        param([string] $Domain, [string] $Private, [string] $Public)
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = $Domain; DefaultOutboundAction = 'Block' },
            [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultInboundAction = $Private; DefaultOutboundAction = 'Block' },
            [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultInboundAction = $Public; DefaultOutboundAction = 'Block' })
    }
    foreach ($case in @(@('Allow', 'Block', 'Block'), @('Block', 'NotConfigured', 'Block'), @('Block', 'Block', ''))) {
        $p = New-GoodProviders
        $profiles = & $inbound $case[0] $case[1] $case[2]
        $p.FirewallProfiles = { , $profiles }.GetNewClosure()
        Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' ('inkomend verkeer is niet overal Block: ' + ($case -join '/'))
    }
    $p = New-GoodProviders
    $p.FirewallProfiles = { , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' }) }
    Assert-OnlyFails $p 'firewallDefaultBlock' 'firewall-not-default-block' 'zonder de standaardactie voor inkomend verkeer is het niet gelukt'

    # Windows geeft de poorten en adressen in een andere volgorde en schrijfwijze: de goede stand blijft gereed.
    Assert-True (Get-RiseReadiness -Providers (New-GoodProviders)).Ready 'de goede stand, met een masker en een andere volgorde, is gereed'

    $changes = @(
        @{ Rule = 'rise-testapp-license'; Field = 'Direction'; Value = 'Inbound'; Name = 'een andere richting' },
        @{ Rule = 'rise-testapp-license'; Field = 'Action'; Value = 'Block'; Name = 'een andere actie' },
        @{ Rule = 'rise-testapp-license'; Field = 'Protocol'; Value = 'UDP'; Name = 'een ander protocol' },
        @{ Rule = 'rise-testapp-license'; Field = 'Protocol'; Value = 'Any'; Name = 'elk protocol' },
        @{ Rule = 'rise-testapp-license'; Field = 'RemotePort'; Value = @('27000', '27001'); Name = 'een extra poort' },
        @{ Rule = 'rise-testapp-license'; Field = 'RemotePort'; Value = @('Any'); Name = 'elke poort' },
        @{ Rule = 'rise-testapp-license'; Field = 'RemoteAddress'; Value = @('Any'); Name = 'elk adres' },
        @{ Rule = 'rise-testapp-license'; Field = 'RemoteAddress'; Value = @('192.0.2.10', '198.51.100.7'); Name = 'een extra adres' },
        @{ Rule = 'rise-testapp-license'; Field = 'RemoteAddress'; Value = @('192.0.2.10', '192.0.2.0/255.255.0.0'); Name = 'een breder blok' },
        @{ Rule = 'rise-testapp-license'; Field = 'Program'; Value = 'Any'; Name = 'niet meer aan het programma gebonden' },
        @{ Rule = 'rise-testapp-license'; Field = 'Program'; Value = 'C:\Windows\System32\cmd.exe'; Name = 'een ander programma' },
        @{ Rule = 'rise-azure-wireserver'; Field = 'Service'; Value = 'Any'; Name = 'niet meer aan de service gebonden' },
        @{ Rule = 'rise-azure-wireserver'; Field = 'Service'; Value = 'Dnscache'; Name = 'een andere service' },
        @{ Rule = 'rise-testapp-license'; Field = 'Enabled'; Value = 'False'; Name = 'de regel staat uit' }
    )
    foreach ($case in $changes) {
        $actual = New-RuntimeFirewallActualDetails
        $rule = @($actual | Where-Object { $_.Name -eq $case.Rule })[0]
        $rule.($case.Field) = $case.Value
        $p = New-GoodProviders
        $p.FirewallDetails = { param($Names) , $actual }.GetNewClosure()
        Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' $case.Name
    }

    $all = New-RuntimeFirewallActualDetails
    $actual = @($all | Where-Object { $_.Name -ne 'rise-edge-sites-1' })
    $p = New-GoodProviders; $p.FirewallDetails = { param($Names) , $actual }.GetNewClosure()
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'de gegevens van een regel ontbreken'
    $p = New-GoodProviders; $p.FirewallDetails = { param($Names) $null }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'geen gegevens van de regels'
    $p = New-GoodProviders; $p.FirewallDetails = { param($Names) throw 'netwerkstack onleesbaar' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'firewall-rules-differ,probe-error' ($readiness.Reasons -join ',') 'een fout bij het lezen van de filters geeft ook probe-error'
    $p = New-GoodProviders
    $p.FirewallExpected = { [pscustomobject]@{ schemaVersion = 1; time = 'x'; rules = @('rise-testapp-license', 'rise-azure-wireserver', 'rise-edge-sites-1') } }
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'een bestand zonder details kan niet worden gecontroleerd'
    $allExpected = New-RuntimeFirewallExpectedDetails
    $expectedDetails = @($allExpected | Where-Object { $_.name -ne 'rise-edge-sites-1' })
    $p.FirewallExpected = { [pscustomobject]@{ schemaVersion = 1; time = 'x'; rules = @('rise-testapp-license', 'rise-azure-wireserver', 'rise-edge-sites-1'); details = $expectedDetails } }.GetNewClosure()
    Assert-OnlyFails $p 'firewallRulesMatch' 'firewall-rules-differ' 'details van een regel ontbreken'

    $captured = @{ Names = $null }
    $p = New-GoodProviders
    $p.FirewallDetails = { param($Names) $captured.Names = $Names; , (New-RuntimeFirewallActualDetails) }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'gereed met een provider die de namen vastlegt'
    Assert-Equal 'rise-testapp-license,rise-azure-wireserver,rise-edge-sites-1' (@($captured.Names) -join ',') 'de provider krijgt de verwachte namen'
}

Invoke-ImageTest -Name 'Firewall: adressen, poorten, protocol en binding worden voor de vergelijking naar een vaste vorm gebracht' -Action {
    Assert-Equal '51.5.0.0/16' (ConvertTo-RiseFirewallAddressKey '51.5.0.0/255.255.0.0') 'masker naar prefix'
    Assert-Equal '51.5.0.0/16' (ConvertTo-RiseFirewallAddressKey '51.5.0.0/16') 'prefix blijft'
    Assert-Equal '1.2.3.4' (ConvertTo-RiseFirewallAddressKey '1.2.3.4/32') '/32 is een adres'
    Assert-Equal '1.2.3.4' (ConvertTo-RiseFirewallAddressKey '1.2.3.4/255.255.255.255') 'volledig masker is een adres'
    Assert-Equal '1.2.3.4' (ConvertTo-RiseFirewallAddressKey '1.2.3.4') 'een adres'
    Assert-Equal 'fe80::/64' (ConvertTo-RiseFirewallAddressKey 'FE80::/64') 'IPv6 met prefix'
    Assert-Equal '2001:db8::1' (ConvertTo-RiseFirewallAddressKey '2001:0db8:0:0:0:0:0:1/128') 'IPv6 in de korte vorm'
    Assert-Equal 'localsubnet' (ConvertTo-RiseFirewallAddressKey 'LocalSubnet') 'een trefwoord blijft tekst'
    Assert-Equal '10.0.0.0/255.0.255.0' (ConvertTo-RiseFirewallAddressKey '10.0.0.0/255.0.255.0') 'een masker dat niet aaneengesloten is, blijft tekst'
    Assert-Equal 'any' (ConvertTo-RiseFirewallAddressKey 'Any') 'Any'
    Assert-Equal 'any' (ConvertTo-RiseFirewallAddressKey $null) 'leeg'
    Assert-Equal 'any' (ConvertTo-RiseFirewallSetKey -Values @() -Kind port) 'geen poorten is elke poort'
    Assert-Equal '443,80' (ConvertTo-RiseFirewallSetKey -Values @('80', '443') -Kind port) 'een vaste volgorde'
    Assert-Equal '443,80' (ConvertTo-RiseFirewallSetKey -Values '443, 80' -Kind port) 'een lijst als een tekst'
    Assert-Equal '1.2.3.4,5.6.7.0/24' (ConvertTo-RiseFirewallSetKey -Values @('5.6.7.0/255.255.255.0', '1.2.3.4') -Kind address) 'adressen in een vaste volgorde'
    Assert-Equal 'tcp' (ConvertTo-RiseFirewallProtocolKey '6') 'protocol 6'
    Assert-Equal 'udp' (ConvertTo-RiseFirewallProtocolKey 'UDP') 'protocol UDP'
    Assert-Equal 'any' (ConvertTo-RiseFirewallProtocolKey '') 'geen protocol'
    Assert-Equal 'icmpv6' (ConvertTo-RiseFirewallProtocolKey 'ICMPv6') 'een ander protocol blijft'
    Assert-Equal 'any' (ConvertTo-RiseFirewallBindingKey 'Any' -Path) 'geen binding'
    Assert-Equal ((Join-Path $env:SystemRoot 'system32\svchost.exe').ToLowerInvariant()) (ConvertTo-RiseFirewallBindingKey '%SystemRoot%\System32\SvcHost.exe' -Path) 'omgevingsvariabele en hoofdletters'
    Assert-Equal 'dnscache' (ConvertTo-RiseFirewallBindingKey 'DnsCache') 'een service zonder hoofdletters'

    $rule = [pscustomobject]@{ Name = 'rise-x'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True' }
    $detail = ConvertTo-RiseFirewallDetail -Rule $rule -Port ([pscustomobject]@{ Protocol = 'TCP'; RemotePort = @('443', '80') }) -Address ([pscustomobject]@{ RemoteAddress = '1.2.3.4' }) -Application ([pscustomobject]@{ Program = 'Any' }) -Service ([pscustomobject]@{ Service = 'Dnscache' })
    Assert-Equal 'rise-x|Outbound|Allow|True|TCP|443,80|1.2.3.4|Any|Dnscache' (@($detail.Name, $detail.Direction, $detail.Action, $detail.Enabled, $detail.Protocol, ($detail.RemotePort -join ','), ($detail.RemoteAddress -join ','), $detail.Program, $detail.Service) -join '|') 'de velden van een actieve regel'
    Assert-True ($detail.RemotePort -is [string[]] -and $detail.RemoteAddress -is [string[]]) 'poorten en adressen zijn altijd een lijst'
    $empty = ConvertTo-RiseFirewallDetail -Rule $rule -Port $null -Address $null -Application $null -Service $null
    Assert-Equal 0 $empty.RemotePort.Count 'geen filter geeft een lege lijst'

    $plan = @(
        [pscustomobject]@{ Operation = 'SetProfile'; Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-b'; DisplayName = 'rise-b'; Description = ''; Direction = 'Outbound'; Action = 'Allow'; Protocol = 'TCP'; RemoteAddress = [string[]] @('1.2.3.4'); RemotePort = [string[]] @('443'); Service = $null; Program = 'C:\Program Files\B\b.exe'; LocalUser = $null; Hosts = @(); Profile = 'Any'; Enabled = 'True' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-a'; DisplayName = 'rise-a'; Description = ''; Direction = 'Outbound'; Action = 'Allow'; Protocol = 'UDP'; RemoteAddress = [string[]] @(); RemotePort = [string[]] @('53'); Service = 'Dnscache'; Program = $null; LocalUser = $null; Hosts = @(); Profile = 'Any'; Enabled = 'True' },
        [pscustomobject]@{ Operation = 'SkipRule'; Name = 'rise-c'; Reason = 'x' }
    )
    $expected = Get-RiseExpectedFirewallRules -Plan $plan
    Assert-Equal 'rise-a,rise-b' (@($expected | ForEach-Object { $_.name }) -join ',') 'alleen de regels die het plan maakt, op naam gesorteerd'
    Assert-Equal 'UDP|53|Dnscache' ($expected[0].protocol + '|' + ($expected[0].remotePort -join ',') + '|' + $expected[0].service) 'een regel gebonden aan een service'
    Assert-True ($null -eq $expected[0].program -and $null -eq $expected[1].service) 'een lege binding is null'
    Assert-Equal 'C:\Program Files\B\b.exe' $expected[1].program 'een regel gebonden aan een programma'
    Assert-Equal 0 (Get-RiseExpectedFirewallRules -Plan $null).Count 'zonder plan geen regels'
}

Invoke-ImageTest -Name 'Firewall: de lokale gebruiker van een regel (SYSTEM) wordt als SID vergeleken, ook als Windows hem anders schrijft' -Action {
    Assert-Equal 'A:S-1-5-18' (@(Get-RiseFirewallUserSid -Value 'D:(A;;CC;;;S-1-5-18)') -join ',') 'de SDDL van RISE'
    Assert-Equal 'A:S-1-5-18' (@(Get-RiseFirewallUserSid -Value 'O:LSD:(A;;CC;;;SY)') -join ',') 'de afkorting SY met een eigenaar'
    Assert-Equal 'A:S-1-5-18' (@(Get-RiseFirewallUserSid -Value 'D:(A;;CC;;;SY)') -join ',') 'de afkorting SY'
    Assert-Equal 'A:S-1-5-18,A:S-1-5-32-545' (@(Get-RiseFirewallUserSid -Value 'D:(A;;CC;;;BU)(A;;CC;;;SY)') -join ',') 'meer SID''s, gesorteerd'
    Assert-Equal 'A:S-1-5-18,D:S-1-5-32-545' (@(Get-RiseFirewallUserSid -Value 'D:(D;;CC;;;BU)(A;;CC;;;S-1-5-18)') -join ',') 'toestaan en weigeren blijven verschillend'
    Assert-Equal 'A:S-1-5-18' (@(Get-RiseFirewallUserSid -Value 'D:(A;;CC;;;SY)(A;;CC;;;S-1-5-18)') -join ',') 'dezelfde SID in twee schrijfwijzen telt een keer'
    Assert-Equal 0 @(Get-RiseFirewallUserSid -Value 'Any').Count 'Any heeft geen ACE''s'
    Assert-Equal 0 @(Get-RiseFirewallUserSid -Value $null).Count 'leeg'
    Assert-Equal 'any' (ConvertTo-RiseFirewallUserKey 'Any') 'Any'
    Assert-Equal 'any' (ConvertTo-RiseFirewallUserKey '') 'leeg'
    Assert-Equal 'any' (ConvertTo-RiseFirewallUserKey $null) 'null'
    Assert-Equal 'any' (ConvertTo-RiseFirewallUserKey '*') 'een ster'
    Assert-Equal (ConvertTo-RiseFirewallUserKey 'D:(A;;CC;;;S-1-5-18)') (ConvertTo-RiseFirewallUserKey 'O:LSD:(A;;CC;;;SY)') 'SYSTEM is SYSTEM'
    Assert-True ((ConvertTo-RiseFirewallUserKey 'D:(A;;CC;;;S-1-5-18)') -cne (ConvertTo-RiseFirewallUserKey 'D:(A;;CC;;;S-1-5-19)')) 'een andere SID is een andere gebruiker'
    Assert-True ((ConvertTo-RiseFirewallUserKey 'onbekend') -cne 'any') 'een tekst zonder ACE''s is geen Any'

    $base = [pscustomobject]@{ name = 'rise-x'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = @('168.63.129.16'); remotePort = @('80'); program = $null; service = $null; localUser = 'D:(A;;CC;;;S-1-5-18)' }
    $actual = { param($User) [pscustomobject]@{ Name = 'rise-x'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('80'); RemoteAddress = @('168.63.129.16'); Program = 'Any'; Service = 'Any'; LocalUser = $User } }
    Assert-Equal 0 (Get-RiseFirewallRuleDifferences -Expected $base -Actual (& $actual 'O:LSD:(A;;CC;;;SY)')).Count 'gelijk, met de SDDL van Windows'
    Assert-Equal 'local-user' ((Get-RiseFirewallRuleDifferences -Expected $base -Actual (& $actual 'Any')) -join ',') 'een regel voor iedereen is een afwijking'
    Assert-Equal 'local-user' ((Get-RiseFirewallRuleDifferences -Expected $base -Actual (& $actual $null)) -join ',') 'een regel zonder gebruiker ook'
    Assert-Equal 'local-user' ((Get-RiseFirewallRuleDifferences -Expected $base -Actual (& $actual 'D:(A;;CC;;;S-1-5-19)')) -join ',') 'een andere gebruiker ook'
    Assert-Equal 'local-user' ((Get-RiseFirewallRuleDifferences -Expected $base -Actual (& $actual 'D:(A;;CC;;;S-1-5-18)(A;;CC;;;BU)')) -join ',') 'een extra gebruiker ook'
    $noUser = [pscustomobject]@{ name = 'rise-x'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = @('168.63.129.16'); remotePort = @('80'); program = $null; service = $null }
    Assert-Equal 0 (Get-RiseFirewallRuleDifferences -Expected $noUser -Actual (& $actual 'Any')).Count 'een bestand van voor de binding (geen localUser) betekent Any'
    Assert-Equal 'local-user' ((Get-RiseFirewallRuleDifferences -Expected $noUser -Actual (& $actual 'D:(A;;CC;;;S-1-5-18)')) -join ',') 'en wijkt af als de regel nu aan SYSTEM gebonden is'

    $rule = [pscustomobject]@{ Name = 'rise-x'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True' }
    $withSecurity = ConvertTo-RiseFirewallDetail -Rule $rule -Port $null -Address $null -Application $null -Service $null -Security ([pscustomobject]@{ LocalUser = 'O:LSD:(A;;CC;;;SY)' })
    Assert-Equal 'O:LSD:(A;;CC;;;SY)' $withSecurity.LocalUser 'het beveiligingsfilter geeft LocalUser'
    Assert-Equal '' (ConvertTo-RiseFirewallDetail -Rule $rule -Port $null -Address $null -Application $null -Service $null).LocalUser 'zonder filter is LocalUser leeg (en dat is Any)'

    $plan = @([pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-wireserver-system'; DisplayName = 'x'; Description = ''; Direction = 'Outbound'; Action = 'Allow'; Protocol = 'TCP'; RemoteAddress = [string[]] @('168.63.129.16'); RemotePort = [string[]] @('80', '32526'); Service = $null; Program = $null; LocalUser = 'D:(A;;CC;;;S-1-5-18)'; Hosts = @(); Profile = 'Any'; Enabled = 'True' })
    $expected = Get-RiseExpectedFirewallRules -Plan $plan
    Assert-Equal 'D:(A;;CC;;;S-1-5-18)' $expected[0].localUser 'het plan legt de gebruiker vast'
    Assert-True ($null -eq $expected[0].service -and $null -eq $expected[0].program) 'en geen service of programma'
}

Invoke-ImageTest -Name 'Gereed: een provider die HKLM leest geeft het type van elke waarde, en het type telt mee' -Action {
    $leaf = New-RiseRegistryLeaf -Kind 'DWord' -Value 1
    Assert-True (Test-RiseRegistryLeaf $leaf) 'een waarde met type'
    Assert-True (-not (Test-RiseRegistryLeaf 1)) 'een kale waarde is geen waarde met type'
    $expected = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 })
    Assert-True (Test-RisePolicyValues -Expected $expected -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'DWord' -Value 1) } }) 'DWORD 1 is gelijk aan DWORD 1'
    Assert-True (-not (Test-RisePolicyValues -Expected $expected -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'String' -Value '1') } })) 'een tekst 1 is geen DWORD 1'
    Assert-True (-not (Test-RisePolicyValues -Expected $expected -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'QWord' -Value 1) } })) 'QWORD 1 is geen DWORD 1'
    Assert-True (-not (Test-RisePolicyValues -Expected $expected -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'Binary' -Value ([byte[]] @(1, 0, 0, 0))) } })) 'Binary is geen DWORD'
    Assert-True (Test-RisePolicyValues -Expected $expected -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'dword' -Value 1) } }) 'de naam van het type is niet hoofdlettergevoelig'
    $text = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'String'; value = '1' })
    Assert-True (-not (Test-RisePolicyValues -Expected $text -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'DWord' -Value 1) } })) 'een DWORD 1 is geen tekst 1'
    $list = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'MultiString'; value = @('a', 'b') })
    Assert-True (Test-RisePolicyValues -Expected $list -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'MultiString' -Value ([string[]] @('a', 'b'))) } }) 'MultiString met dezelfde regels'
    Assert-True (-not (Test-RisePolicyValues -Expected $list -Actual @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'String' -Value 'a b') } })) 'een tekst is geen MultiString'

    # Het type komt uit het register en uit Registry.pol, niet uit de waarde.
    $values = Get-RiseRegistryValues -Keys @('SOFTWARE\Microsoft\Windows NT\CurrentVersion')
    $leafProduct = $values['software\microsoft\windows nt\currentversion']['productname']
    Assert-True (Test-RiseRegistryLeaf $leafProduct) 'het register geeft waarden met type'
    Assert-Equal 'String' $leafProduct['Kind'] 'ProductName is een tekst'
    Assert-Equal 'DWord' $values['software\microsoft\windows nt\currentversion']['currentmajorversionnumber']['Kind'] 'CurrentMajorVersionNumber is een DWORD'
    $dword = [pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = [int64] 1 }
    $map = ConvertTo-RiseRegistryMap -Settings @($dword)
    Assert-Equal 'DWord' $map['k']['n']['Kind'] 'Registry.pol geeft ook het type'
    $wrongType = [pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'String'; value = '1' }
    Assert-True (-not (Test-RisePolicyValues -Expected @($dword) -Actual (ConvertTo-RiseRegistryMap -Settings @($wrongType)))) 'een tekst in Registry.pol voor een DWORD telt niet'

    # De probe weigert een tekst op de plaats van een DWORD.
    $outside = [pscustomobject]@{ scope = 'machine'; key = 'SYSTEM\CurrentControlSet\Control\DeviceGuard'; name = 'EnableVirtualizationBasedSecurity'; type = 'DWord'; value = 1 }
    $files = [pscustomobject]@{
        MachineExpected = @($outside); MachineActual = @{ 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = (New-RiseRegistryLeaf -Kind 'DWord' -Value 1) } }; MachineGpt = $true
        NonAdminExpected = @([pscustomobject]@{ scope = 'nonadmin'; key = 'K'; name = 'N'; type = 'DWord'; value = 0 }); NonAdminActual = @{ 'k' = @{ 'n' = (New-RiseRegistryLeaf -Kind 'DWord' -Value 0) } }; NonAdminGpt = $true
    }
    $p = New-GoodProviders
    $p.PolicyFiles = { param($Profile) $files }.GetNewClosure()
    $p.MachineRegistry = { param($Keys) @{ 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = (New-RiseRegistryLeaf -Kind 'DWord' -Value 1) } } }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'een DWORD 1 uit het register is goed'
    $p.MachineRegistry = { param($Keys) @{ 'system\currentcontrolset\control\deviceguard' = @{ 'enablevirtualizationbasedsecurity' = (New-RiseRegistryLeaf -Kind 'String' -Value '1') } } }
    Assert-OnlyFails $p 'machinePolicyEffective' 'machine-policy-not-effective' 'een tekst 1 op de plaats van een DWORD 1'
}

Invoke-ImageTest -Name 'Gereed: Edge als platformapplicatie moet op zijn pad staan, en een aanvulling van een ander pakket mag er niet zijn' -Action {
    $edgeProfile = '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start"}'
    $edgeCeiling = '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}'
    $webApplied = [pscustomobject]@{ schemaVersion = 1; profileId = 'web'; profileSha256 = ('a' * 64) }
    $noPackState = New-RuntimeAppControlState -Packs @()
    $make = {
        param($Applied, $State)
        $p = New-RuntimeGoodProviders -ProfileJson $edgeProfile -CeilingJson $edgeCeiling
        $p.Applied = { $Applied }.GetNewClosure()
        $p.AppControl = { param($Profile) , $State }.GetNewClosure()
        $p.Packs = { param($Profile, $Ceiling) , @() }
        $p.PlatformApps = { param($Profile) , @([pscustomobject]@{ Name = 'edge'; Ok = $true }) }
        return $p
    }
    $readiness = Get-RiseReadiness -Providers (& $make $webApplied $noPackState)
    Assert-True $readiness.Ready ('een profiel met alleen Edge, zonder pakketten, is gereed: ' + ($readiness.Reasons -join ','))
    $p = & $make $webApplied $noPackState; $p.PlatformApps = { param($Profile) , @([pscustomobject]@{ Name = 'edge'; Ok = $false }) }
    Assert-OnlyFails $p 'platformAppsPresent' 'platform-app-missing' 'Edge staat niet op zijn vaste pad'
    $p = & $make $webApplied $noPackState; $p.PlatformApps = { param($Profile) , @() }
    Assert-OnlyFails $p 'platformAppsPresent' 'platform-app-missing' 'de status van Edge ontbreekt'
    $p = & $make $webApplied $noPackState; $p.PlatformApps = { param($Profile) $null }
    Assert-OnlyFails $p 'platformAppsPresent' 'platform-app-missing' 'geen gegevens over Edge'
    $p = & $make $webApplied $noPackState; $p.PlatformApps = { param($Profile) throw 'pad onleesbaar' }
    Assert-Equal 'platform-app-missing,probe-error' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'een fout bij het lezen geeft ook probe-error'
    Assert-True (Get-RiseReadiness -Providers (New-GoodProviders)).Ready 'een profiel zonder platformapplicatie heeft geen status nodig'

    $p = New-GoodProviders; $p.ForeignPacks = { param($Profile, $Ceiling) , [string[]] @('rise-matlab') }
    Assert-OnlyFails $p 'appControlNoForeignPacks' 'appcontrol-foreign-pack' 'de aanvulling van een pakket dat niet in het profiel zit staat in CiPolicies\Active'
    $p = New-GoodProviders; $p.ForeignPacks = { param($Profile, $Ceiling) $null }
    Assert-OnlyFails $p 'appControlNoForeignPacks' 'appcontrol-foreign-pack' 'geen gegevens over de aanvullingen'
    $p = New-GoodProviders; $p.ForeignPacks = { param($Profile, $Ceiling) throw 'map onleesbaar' }
    Assert-Equal 'appcontrol-foreign-pack,probe-error' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'een fout bij het lezen geeft ook probe-error'
    $captured = @{ Profile = $null; Ceiling = $null }
    $p = New-GoodProviders; $p.ForeignPacks = { param($Profile, $Ceiling) $captured.Profile = $Profile; $captured.Ceiling = $Ceiling; , [string[]] @() }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'gereed'
    Assert-Equal 'exam-sample' $captured.Profile.profileId 'de provider krijgt het profiel'
    Assert-Equal 'rise-testapp' $captured.Ceiling.packs[0].name 'en het plafond'

    # De opdrachtregel van procescreatie mag niet aan staan (het token staat op de opdrachtregel van msiexec).
    $p = New-GoodProviders; $p.CommandLineAudit = { , [string[]] @('cmdline-auditing-enabled') }
    Assert-OnlyFails $p 'commandLineAuditingOff' 'cmdline-auditing-on' 'ProcessCreationIncludeCmdLine_Enabled staat op 1'
    $p = New-GoodProviders; $p.CommandLineAudit = { , [string[]] @('cmdline-auditing-unreadable') }
    Assert-OnlyFails $p 'commandLineAuditingOff' 'cmdline-auditing-on' 'de waarde is niet te lezen'
    $p = New-GoodProviders; $p.CommandLineAudit = { $null }
    Assert-OnlyFails $p 'commandLineAuditingOff' 'cmdline-auditing-on' 'geen gegevens'
    $p = New-GoodProviders; $p.CommandLineAudit = { throw 'register geweigerd' }
    Assert-Equal 'cmdline-auditing-on,probe-error' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'een fout bij het lezen geeft ook probe-error'
    $p = New-GoodProviders; $p.CommandLineAudit = { , [string[]] @() }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'uit of niet geconfigureerd: gereed'
}

Invoke-ImageTest -Name 'Gereed: accessibilityMatches vergelijkt het effectieve AppLocker-beleid met het profiel (utilman en sethc nooit)' -Action {
    $profileOn = '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start","accessibility":{"osk":true,"magnifier":true,"narrator":false}}'
    $ceilingWith = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"],"accessibility":["magnifier","osk"]}'
    $state = { param([bool] $Present, [string[]] $Open, [string[]] $Fixed) [pscustomobject]@{ PolicyPresent = $Present; Open = [string[]] $Open; FixedOpen = [string[]] $Fixed } }

    # Zonder het veld in het profiel: geen enkel hulpmiddel open.
    Assert-True (Get-RiseReadiness -Providers (New-GoodProviders)).Ready 'zonder het veld en met alles geweigerd: gereed'
    $p = New-GoodProviders; $open = & $state $true @('osk') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'osk is open terwijl het profiel er niets over zegt'
    $p = New-GoodProviders; $open = & $state $true @() @('sethc.exe')
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'sethc is open: dat mag nooit'
    $p = New-GoodProviders; $open = & $state $true @() @('utilman.exe', 'sethc.exe')
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'utilman en sethc zijn open'

    # Met het veld: precies de hulpmiddelen met true zijn open.
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson $ceilingWith; $open = & $state $true @('magnifier', 'osk') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'osk en magnifier aan en open: gereed'
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson $ceilingWith; $open = & $state $true @('osk', 'magnifier') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'de volgorde van de lijst doet er niet toe'
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson $ceilingWith; $open = & $state $true @('osk') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'magnifier aan in het profiel maar geweigerd in AppLocker'
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson $ceilingWith; $open = & $state $true @() @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'het profiel zet ze aan maar AppLocker weigert alles'
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson $ceilingWith; $open = & $state $true @('magnifier', 'narrator', 'osk') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'narrator is open terwijl het profiel hem uitzet'

    # Het beleid is niet gelezen of de provider antwoordt niet: niet in orde.
    $p = New-GoodProviders; $open = & $state $false @() @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'de regel voor de map Windows is niet gevonden in het effectieve beleid'
    $p = New-GoodProviders; $p.AppLockerAccessibility = { $null }
    Assert-OnlyFails $p 'accessibilityMatches' 'accessibility-differs' 'geen antwoord'
    $p = New-GoodProviders; $p.AppLockerAccessibility = { throw 'boem' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'accessibility-differs,probe-error' ($readiness.Reasons -join ',') 'een providerfout geeft de reden en probe-error'
    $p = New-GoodProviders; $p.Remove('AppLockerAccessibility')
    Assert-Equal 'accessibility-differs,probe-error' ((Get-RiseReadiness -Providers $p).Reasons -join ',') 'een ontbrekende provider'

    # Een profiel dat buiten het plafond valt, is al profile-invalid; de check zelf vergelijkt alleen de stand.
    $p = New-RuntimeGoodProviders -ProfileJson $profileOn -CeilingJson '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}'; $open = & $state $true @('magnifier', 'osk') @()
    $p.AppLockerAccessibility = { $open }.GetNewClosure()
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'profile-invalid' ($readiness.Reasons -join ',') 'zonder plafond voor toegankelijkheid is het profiel ongeldig; de stand komt wel overeen met het profiel'
}

Invoke-ImageTest -Name 'Gereed: shellValidates eist dat de RISE-shell het profiel aanneemt' -Action {
    $p = New-GoodProviders; $p.ShellValidation = { [pscustomobject]@{ ExitCode = 1; Output = 'FOUT: onbekend veld accessibility'; TimedOut = $false } }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'de shell weigert het profiel (afsluitcode 1)'
    $p = New-GoodProviders; $p.ShellValidation = { [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true } }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'de shell antwoordt niet (time-out)'
    $p = New-GoodProviders; $p.ShellValidation = { [pscustomobject]@{ ExitCode = 0; Output = 'OK profile=een-ander-profiel apps=1'; TimedOut = $false } }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'de shell noemt een ander profiel'
    $p = New-GoodProviders; $p.ShellValidation = { [pscustomobject]@{ ExitCode = 0; Output = 'OK profile=exam-sample apps=veel'; TimedOut = $false } }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'het aantal applicaties is geen getal'
    $p = New-GoodProviders; $p.ShellValidation = { [pscustomobject]@{ ExitCode = 0; Output = 'prima'; TimedOut = $false } }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'andere uitvoer dan OK profile=<id> apps=<n>'
    $p = New-GoodProviders; $p.ShellValidation = { $null }
    Assert-OnlyFails $p 'shellValidates' 'shell-rejects-profile' 'geen antwoord'
    $p = New-GoodProviders; $p.Remove('ShellValidation')
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'shell-rejects-profile,probe-error' ($readiness.Reasons -join ',') 'een ontbrekende provider'
    $p = New-GoodProviders; $p.ShellValidation = { throw 'RiseShell.exe ontbreekt' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'shell-rejects-profile,probe-error' ($readiness.Reasons -join ',') 'een provider die een fout gooit'
}

Invoke-ImageTest -Name 'Gereed: enforcementProven eist een kanarie van deze opstart met uitkomst blocked (wachten, niet handhaven of niet te bewijzen)' -Action {
    $good = New-GoodProviders
    $record = { param($Changes) $base = [ordered]@{ schemaVersion = 1; phase = 'boot'; state = 'blocked'; bootTime = '2026-12-21T12:30:00Z'; startedTime = '2026-12-21T12:31:00Z'; time = '2026-12-21T12:32:00Z'; attempts = 2; blockedAfterSeconds = 95; repairedBy = $null; ladder = @(); diagnose = '' }; foreach ($key in $Changes.Keys) { $base[$key] = $Changes[$key] }; [pscustomobject] $base }
    $cases = @(
        @{ Name = 'geen bestand'; State = $null; Code = 'applocker-proof-pending' },
        @{ Name = 'de kanarie loopt nog'; State = (& $record @{ state = 'running' }); Code = 'applocker-proof-pending' },
        @{ Name = 'bewijs van een eerdere opstart'; State = (& $record @{ bootTime = '2026-12-21T11:00:00Z' }); Code = 'applocker-proof-pending' },
        @{ Name = 'bewijs van een andere opstart, zes seconden ernaast'; State = (& $record @{ bootTime = '2026-12-21T12:29:54Z' }); Code = 'applocker-proof-pending' },
        @{ Name = 'de fase first-start telt niet'; State = (& $record @{ phase = 'first-start' }); Code = 'applocker-proof-pending' },
        @{ Name = 'een onbekende versie'; State = (& $record @{ schemaVersion = 2 }); Code = 'applocker-proof-pending' },
        @{ Name = 'een opstarttijd die geen tijd is'; State = (& $record @{ bootTime = 'gisteren' }); Code = 'applocker-proof-pending' },
        @{ Name = 'geen blokkade na de ladder'; State = (& $record @{ state = 'never'; blockedAfterSeconds = $null }); Code = 'applocker-not-enforcing' },
        @{ Name = 'de kanarie kon niet starten'; State = (& $record @{ state = 'error'; blockedAfterSeconds = $null }); Code = 'applocker-proof-error' },
        @{ Name = 'een staat die niet bestaat'; State = (& $record @{ state = 'misschien' }); Code = 'applocker-proof-pending' }
    )
    foreach ($case in $cases) {
        $p = New-GoodProviders; $state = $case.State; $p.EnforcementState = { $state }.GetNewClosure()
        Assert-OnlyFails $p 'enforcementProven' $case.Code $case.Name
    }
    foreach ($ok in @(
            @{ Name = 'blocked voor deze opstart'; State = (& $record @{}) },
            @{ Name = 'blocked, vijf seconden ernaast (de klok)'; State = (& $record @{ bootTime = '2026-12-21T12:30:05Z' }) },
            @{ Name = 'blocked na een herstelstap'; State = (& $record @{ repairedBy = 'converter-task'; ladder = @([pscustomobject]@{ step = 'converter-task'; ok = $true; after = 20; detail = 'aanzetten ok; starten ok' }) }) })) {
        $p = New-GoodProviders; $state = $ok.State; $p.EnforcementState = { $state }.GetNewClosure()
        $readiness = Get-RiseReadiness -Providers $p
        Assert-True ($readiness.Ready -and $readiness.Checks['enforcementProven']) ($ok.Name + ': gereed')
    }
    $p = New-GoodProviders; $p.Remove('EnforcementState')
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'applocker-proof-pending,probe-error' ($readiness.Reasons -join ',') 'een ontbrekende provider: wachten en probe-error'
    $p = New-GoodProviders; $p.EnforcementState = { throw 'bestand vergrendeld' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'applocker-proof-pending,probe-error' ($readiness.Reasons -join ',') 'een provider die een fout gooit'
}

Invoke-ImageTest -Name 'Gereed: een providerfout maakt de check onwaar en voegt probe-error toe' -Action {
    $p = New-GoodProviders; $p.Listeners = { throw 'boem' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True (-not $readiness.Ready) 'niet gereed'
    Assert-Equal 'winrm-listening,probe-error' ($readiness.Reasons -join ',') 'de check en probe-error'
    Assert-True ($readiness.Errors.ContainsKey('Listeners')) 'de fout is genoteerd'
    foreach ($name in $fixedCheckNames) {
        if ($name -ne 'winrmClosed') { Assert-True ($readiness.Checks[$name] -eq $true) "$name blijft waar" }
    }
    $p = New-GoodProviders; $p.Remove('Shell')
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'shell-mismatch,probe-error' ($readiness.Reasons -join ',') 'een ontbrekende provider'
    $p = New-GoodProviders; $p.Profile = { throw 'kapot' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Reasons -contains 'probe-error' -and -not $readiness.Ready) 'profiel niet te lezen'
}

Invoke-ImageTest -Name 'Gereed: als alles onwaar is, zijn alle redenen unieke korte codes' -Action {
    $p = @{}
    foreach ($name in 'FirstBoot', 'Profile', 'Ceiling', 'ProfileHash', 'Applied', 'AppControl', 'DeviceGuard', 'Listeners', 'FirewallProfiles',
        'FirewallRules', 'FirewallExpected', 'AppLockerService', 'AppLockerHash', 'AppLockerExpected', 'Shell', 'BootTime') { $p[$name] = { $null } }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True (-not $readiness.Ready) 'niet gereed'
    Assert-Equal ($fixedCheckNames.Count - 2) @($readiness.Reasons | Where-Object { $_ -ne 'probe-error' }).Count 'een reden per check; rebootDone hoort er niet bij zolang de eerste start niet is geslaagd, en firewallKeywordsResolved niet zonder bestand met verwachte regels (firewallRulesMatch meldt dat al)'
    Assert-True (-not ($readiness.Reasons -contains 'firewall-keywords-empty') -and $readiness.Reasons -contains 'firewall-rules-differ') 'zonder bestand met verwachte regels meldt alleen firewallRulesMatch'
    Assert-True (-not ($readiness.Reasons -contains 'reboot-pending')) 'zonder geslaagde eerste start is een herstart niet aan de orde'
    Assert-Equal $readiness.Reasons.Count @($readiness.Reasons | Select-Object -Unique).Count 'unieke redenen'
    foreach ($code in $readiness.Reasons) { Assert-True ($code -cmatch '^[a-z0-9-]{1,48}$') "geldige code: $code" }
}

Invoke-ImageTest -Name 'Probe-resultaat: geldig volgens het schema, compact, ASCII en kleiner dan 3500 bytes' -Action {
    $info = [pscustomobject]@{ ImageVersion = '2026.12.1'; WindowsBuild = '26200.1000' }
    $time = [datetime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc)
    $json = New-RiseProbeResult -Readiness (Get-RiseReadiness -Providers (New-GoodProviders)) -ImageInfo $info -ProfileId 'exam-sample' -Time $time
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'probe.schema.json').Count 'geldig volgens probe.schema.json'
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'kleiner dan 3500 bytes'
    Assert-True ($json -notmatch '[\r\n]') 'een regel'
    Assert-True ($json -notmatch '":\s|,\s"') 'compact'
    $parsed = $json | ConvertFrom-Json
    Assert-True ($parsed.ready -eq $true) 'ready'
    Assert-Equal '2026-12-21T12:00:00Z' $parsed.time 'tijd'
    Assert-Equal '2026.12.1' $parsed.imageVersion 'imageVersion'
    Assert-Equal '26200.1000' $parsed.windowsBuild 'windowsBuild'
    Assert-Equal 'exam-sample' $parsed.profile 'profiel'
    Assert-Equal 29 @($parsed.checks.PSObject.Properties).Count 'negenentwintig checks'

    $p = New-GoodProviders; $p.Listeners = { , @(5986) }
    $json = New-RiseProbeResult -Readiness (Get-RiseReadiness -Providers $p) -ImageInfo $info -ProfileId 'exam-sample'
    $parsed = $json | ConvertFrom-Json
    Assert-True ($parsed.ready -eq $false) 'ready is onwaar bij een mislukte check'
    Assert-Equal 'winrm-listening' (@($parsed.reasons) -join ',') 'reden'
    Assert-True ($parsed.checks.winrmClosed -eq $false) 'check onwaar'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'probe.schema.json').Count 'ook dit resultaat is geldig'
}

Invoke-ImageTest -Name 'Probe-resultaat: absurde invoer blijft geldig en onder de grens' -Action {
    $reasons = New-Object System.Collections.Generic.List[string]
    foreach ($index in 1..200) { [void] $reasons.Add('reden-' + $index + '-' + ('x' * 30)) }
    [void] $reasons.Add('Ongeldig Met Spaties')
    $checks = [ordered]@{}
    foreach ($index in 1..40) { $checks['check' + $index] = ($index % 2 -eq 0) }
    $readiness = [pscustomobject]@{ Ready = $true; Checks = $checks; Reasons = [string[]] $reasons.ToArray(); Errors = @{}; ProfileId = 'x' }
    $info = [pscustomobject]@{ ImageVersion = ('1' * 500); WindowsBuild = "kwaad`"; drop" }
    $json = New-RiseProbeResult -Readiness $readiness -ImageInfo $info -ProfileId ('p' * 200)
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'kleiner dan 3500 bytes'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'probe.schema.json').Count ('geldig volgens het schema: ' + (@(Test-JsonAgainstSchema -Json $json -SchemaFile 'probe.schema.json') -join '; '))
    $parsed = $json | ConvertFrom-Json
    Assert-True ($parsed.ready -eq $false) 'met redenen kan ready niet waar zijn'
    Assert-True (@($parsed.reasons).Count -le 30) 'redenen zijn begrensd'
    Assert-True ($null -eq $parsed.imageVersion -and $null -eq $parsed.windowsBuild -and $null -eq $parsed.profile) 'ongeldige teksten worden null'
    foreach ($byte in [Text.Encoding]::UTF8.GetBytes($json)) { Assert-True ($byte -le 127) 'ASCII' }

    $fallback = New-RiseProbeFallbackJson -Reason 'probe-error' -Time ([datetime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc))
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $fallback -SchemaFile 'probe.schema.json').Count 'het minimale document is geldig'
    Assert-True (($fallback | ConvertFrom-Json).ready -eq $false) 'het minimale document is niet gereed'
    $bad = New-RiseProbeFallbackJson -Reason 'Dit Is Slecht'
    Assert-True ((($bad | ConvertFrom-Json).reasons -join ',') -eq 'probe-error') 'een ongeldige reden wordt probe-error'
}

Invoke-ImageTest -Name 'Edge: Test-RiseEdgePolicy en Test-RisePolicyValues (lijsten, types, hoofdletters en lagen)' -Action {
    $expected = @(
        [pscustomobject]@{ scope = 'machine'; key = 'K\Lijst'; name = '1'; type = 'String'; value = 'a' },
        [pscustomobject]@{ scope = 'machine'; key = 'K\Lijst'; name = '2'; type = 'String'; value = 'b' },
        [pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'Aantal'; type = 'DWord'; value = 3 },
        [pscustomobject]@{ scope = 'nonadmin'; key = 'Anders'; name = 'x'; type = 'String'; value = 'y' }
    )
    $actual = @{ 'k\lijst' = @{ '1' = 'a'; '2' = 'b' }; 'k' = @{ 'aantal' = [int64] 3; 'rest' = 'z' } }
    Assert-True (Test-RiseEdgePolicy -Expected $expected -Actual $actual) 'gelijk (scope nonadmin telt niet mee, QWord en DWord zijn getallen)'
    $actual['k\lijst']['3'] = 'c'
    Assert-True (-not (Test-RiseEdgePolicy -Expected $expected -Actual $actual)) 'een extra regel in een lijst'
    Assert-True (-not (Test-RiseEdgePolicy -Expected $null -Actual $actual)) 'zonder verwachting'
    Assert-True (-not (Test-RiseEdgePolicy -Expected $expected -Actual $null)) 'zonder register'
    Assert-True (-not (Test-RiseEdgePolicy -Expected @() -Actual $actual)) 'lege verwachting'

    $nonAdmin = @{ 'anders' = @{ 'x' = 'y' } }
    Assert-True (Test-RisePolicyValues -Expected $expected -Actual $nonAdmin -Scope 'nonadmin') 'de laag voor niet-beheerders kijkt alleen naar haar eigen instellingen'
    Assert-True (-not (Test-RisePolicyValues -Expected $expected -Actual @{ 'anders' = @{ 'x' = 'z' } } -Scope 'nonadmin')) 'een andere waarde'
    Assert-True (-not (Test-RisePolicyValues -Expected @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'N'; type = 'DWord'; value = 1 }) -Actual $nonAdmin -Scope 'nonadmin')) 'zonder instellingen voor deze laag is de verwachting leeg'

    # Het register geeft een DWORD met het hoogste bit gezet als negatief getal; Registry.pol geeft hem positief.
    $high = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'Hoog'; type = 'DWord'; value = [int64] 4294967295 })
    Assert-True (Test-RisePolicyValues -Expected $high -Actual @{ 'k' = @{ 'hoog' = [int] -1 } }) 'DWORD 0xFFFFFFFF uit het register is -1'
    Assert-True (-not (Test-RisePolicyValues -Expected $high -Actual @{ 'k' = @{ 'hoog' = [int] 1 } })) 'en 1 is iets anders'
    $big = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = 'Groot'; type = 'QWord'; value = [uint64] 18446744073709551615 })
    Assert-True (Test-RisePolicyValues -Expected $big -Actual @{ 'k' = @{ 'groot' = [int64] -1 } }) 'QWORD met alle bits gezet'
    Assert-True (-not (Test-RisePolicyValues -Expected $high -Actual @{ 'k' = @{ 'hoog' = 'geen getal' } })) 'een tekst is geen getal'
}

Invoke-ImageTest -Name 'Providers: staat, profiel en hashes uit een voorbeeldmap' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $shellHash = New-RuntimeRoot -Path $workspace -WithProfile
        Set-RiseRoot -Path $workspace
        $p = New-RiseDefaultProviders -ShellPath (Join-Path $workspace 'shell\RiseShell.exe')
        Assert-True ($null -eq (& $p.FirstBoot)) 'geen first-boot.json'
        Assert-Equal 'exam-sample' (& $p.Profile).profileId 'profiel'
        Assert-Equal 2 @((& $p.Ceiling).sites).Count 'plafond'
        Assert-Equal (Get-RiseFileSha256 -Path (Join-Path $workspace 'state\profile.json')) (& $p.ProfileHash) 'hash van het profielbestand'
        Assert-True ($null -eq (& $p.Applied)) 'nog niet toegepast'
        Assert-True ($null -eq (& $p.FirewallExpected)) 'nog geen verwachte regels'
        Assert-True ($null -eq (& $p.AppLockerExpected)) 'nog geen AppLocker-hash'
        [IO.File]::WriteAllText((Join-Path $workspace 'state\applocker.sha256'), (('AB' * 32) + "`r`n"))
        Assert-Equal ('ab' * 32) (& $p.AppLockerExpected) 'AppLocker-hash: opgeschoond en kleine letters'
        [IO.File]::WriteAllText((Join-Path $workspace 'state\first-boot.json'), '{ kapot')
        Assert-True ($null -eq (& $p.FirstBoot)) 'een kapot bestand geeft $null'
        $shell = & $p.Shell
        Assert-Equal $shellHash $shell.Expected 'verwachte hash uit het manifest'
        Assert-Equal $shellHash $shell.Actual 'hash van de shell'
        [IO.File]::WriteAllText((Join-Path $workspace 'shell\RiseShell.exe'), 'andere shell')
        $shell = & $p.Shell
        Assert-True ($shell.Expected -cne $shell.Actual) 'gewijzigde shell wordt zichtbaar'
        $packs = & $p.Packs (& $p.Profile) (& $p.Ceiling)
        Assert-Equal 1 @($packs).Count 'een pakket'
        Assert-True (-not @($packs)[0].Ok) 'het pakket staat niet in Program Files op deze machine'
        foreach ($moduleName in 'RisePolicy', 'RiseAppControl') { if (Get-Module -Name $moduleName) { Remove-Module -Name $moduleName -Force } }
        Assert-Throws { & $p.AppControl } 'appcontrol-module-missing' 'zonder module van de applicatiecontrole'
        Assert-Throws { & $p.AppLockerHash } 'applocker-module-missing' 'zonder module van AppLocker'
        Assert-Throws { & $p.EdgeExpected (& $p.Profile) } 'policy-module-missing' 'zonder beleidsmodule'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Set-RiseShellPath -Path $null
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Providers: de machinegegevens zijn lezers zonder neveneffecten' -Action {
    $p = New-RiseDefaultProviders
    $ports = & $p.Listeners
    Assert-True ($ports -is [array]) 'luisterende poorten zijn een lijst'
    foreach ($port in $ports) { Assert-True ($port -is [int] -and $port -ge 1 -and $port -le 65535) 'poortnummers' }
    $profiles = & $p.FirewallProfiles
    Assert-Equal 'Domain,Private,Public' ((@($profiles | ForEach-Object { $_.Name }) | Sort-Object) -join ',') 'drie firewallprofielen'
    foreach ($profile in $profiles) { Assert-True ($profile.DefaultOutboundAction -is [string] -and $profile.DefaultOutboundAction.Length -gt 0) 'standaardactie uitgaand' }
    foreach ($profile in $profiles) { Assert-True ($profile.DefaultInboundAction -is [string] -and $profile.DefaultInboundAction.Length -gt 0) 'standaardactie inkomend' }
    $rules = & $p.FirewallRules
    Assert-True ($rules -is [array]) 'firewallregels zijn een lijst'
    $sample = @($rules | Select-Object -First 3)
    if ($sample.Count -gt 0) {
        $details = & $p.FirewallDetails $sample
        Assert-Equal ($sample.Count) @($details).Count 'van elke gevraagde regel komen de gegevens'
        foreach ($detail in @($details)) {
            Assert-True ($sample -contains $detail.Name) 'alleen gevraagde regels'
            Assert-True (@('Inbound', 'Outbound') -contains $detail.Direction -and @('Allow', 'Block') -contains $detail.Action) 'richting en actie'
            Assert-True ($detail.RemotePort -is [string[]] -and $detail.RemoteAddress -is [string[]]) 'poorten en adressen zijn een lijst'
            Assert-True ($detail.Protocol.Length -gt 0 -and $detail.Program.Length -gt 0 -and $detail.Service.Length -gt 0) 'protocol en binding zijn gevuld (Any als er geen is)'
        }
    }
    $none = & $p.FirewallDetails @('rise-bestaat-niet-echt')
    Assert-Equal 0 @($none).Count 'een regel die niet bestaat geeft niets'
    $service = & $p.AppLockerService
    Assert-True ($service -is [string] -and $service.Length -gt 0) 'status van Application Identity'
    $guard = & $p.DeviceGuard
    Assert-True ($null -eq $guard -or $guard.VirtualizationBasedSecurityStatus -is [int]) 'Win32_DeviceGuard'
    Assert-True ((& $p.BootTime) -is [datetime]) 'opstarttijd van de machine'
    # De Windows-versie (build en revisie) voor xamlFixPresent: de echte lezer geeft cijfers, een geheel getal en een waar of onwaar zonder neveneffect.
    $windows = & $p.WindowsRevision
    Assert-True ($windows.Build -is [string] -and $windows.Build -match '\A[0-9]{4,6}\z') ('de build van deze machine: ' + $windows.Build)
    Assert-True ($windows.Revision -is [int] -and $windows.Revision -ge 0) ('de revisie van deze machine: ' + $windows.Revision)
    Assert-True ((Test-RiseXamlFix -Windows $windows) -is [bool]) 'Test-RiseXamlFix geeft een bool'
    foreach ($name in 'AppLockerStartType', 'PolicyFiles', 'BootTime', 'AppControl', 'WindowsRevision', 'FirewallKeywords', 'HostUpdates') { Assert-True $p.ContainsKey($name) "de provider $name bestaat" }
    $keywordRows = & $p.FirewallKeywords
    Assert-True ($keywordRows -is [array]) 'de tabel met trefwoorden is een lijst (op deze machine meestal leeg)'
    foreach ($row in $keywordRows) {
        Assert-True ($row.Id -cmatch '^\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}$' -and $row.Addresses -is [string[]] -and $row.AutoResolve -is [bool]) 'een rij heeft een ID, een lijst adressen en AutoResolve'
    }
    $updates = & $p.HostUpdates
    Assert-True ($updates.Services -is [array] -and $updates.Tasks -is [array]) 'de diensten en taken van de updates zijn lijsten'
    Assert-True (@($updates.Services | Where-Object { $_.Name -eq 'wuauserv' }).Count -le 1) 'wuauserv komt hoogstens een keer voor'
    Assert-True (-not (Test-RiseHostUpdatesOff -State $updates)) 'zonder lockdown van de build (state\lockdown.json) is de host niet gereed'
}

Invoke-ImageTest -Name 'Windows-revisie: de lezer geeft build en revisie, en een waarde die ontbreekt of vreemd is, is een fout' -Action {
    $good = Get-RiseWindowsRevision -Reader { [pscustomobject]@{ Build = '26200'; Revision = 10253 } }
    Assert-Equal '26200' $good.Build 'build'
    Assert-Equal 10253 $good.Revision 'revisie'
    Assert-True ($good.Revision -is [int]) 'de revisie is een geheel getal'
    $dword = Get-RiseWindowsRevision -Reader { [pscustomobject]@{ Build = '26100'; Revision = [uint32] 8737 } }
    Assert-Equal 8737 $dword.Revision 'ook een DWORD als uint32 wordt een geheel getal'
    foreach ($case in @(
            @{ Name = 'null'; Reader = { $null } },
            @{ Name = 'een leeg object'; Reader = { [pscustomobject]@{} } },
            @{ Name = 'een build met letters'; Reader = { [pscustomobject]@{ Build = '26x00'; Revision = 1 } } },
            @{ Name = 'een revisie als tekst'; Reader = { [pscustomobject]@{ Build = '26200'; Revision = '1' } } },
            @{ Name = 'een revisie zonder waarde'; Reader = { [pscustomobject]@{ Build = '26200'; Revision = $null } } })) {
        Assert-Throws { Get-RiseWindowsRevision -Reader $case.Reader } 'windows-revision-unreadable' ('een fout bij ' + $case.Name)
    }
    Assert-Throws { Get-RiseWindowsRevision -Reader { throw 'register geweigerd' } } 'register geweigerd' 'een lezer die faalt, geeft zijn fout door'
    # De drempel: build 26100 en 26200 vanaf 8973, niets anders.
    foreach ($case in @(
            @{ Build = '26200'; Revision = 8973; Expected = $true }, @{ Build = '26200'; Revision = 8972; Expected = $false },
            @{ Build = '26100'; Revision = 8973; Expected = $true }, @{ Build = '26100'; Revision = 8972; Expected = $false },
            @{ Build = '26100'; Revision = [long] 10253; Expected = $true }, @{ Build = '25398'; Revision = 0; Expected = $true },
            @{ Build = '28000'; Revision = 1; Expected = $true })) {
        $windows = [pscustomobject]@{ Build = $case.Build; Revision = $case.Revision }
        Assert-Equal $case.Expected (Test-RiseXamlFix -Windows $windows) ('Test-RiseXamlFix ' + $case.Build + '.' + $case.Revision)
    }
    foreach ($bad in $null, 'tekst', 5, [pscustomobject]@{}) {
        Assert-Equal $false (Test-RiseXamlFix -Windows $bad) 'zonder bruikbare versie is het onwaar'
    }
}

Invoke-ImageTest -Name 'Providers: AppLocker-hash uit de vingerafdruk, tekst, hash of object, en het register' -Action {
    $xml = '<AppLockerPolicy Version="1"></AppLockerPolicy>'
    $expected = Get-RiseStringSha256 -Text $xml
    Assert-Equal $expected (ConvertTo-RiseAppLockerHash -State $xml) 'xml als tekst'
    Assert-Equal $expected (ConvertTo-RiseAppLockerHash -State ([pscustomobject]@{ Xml = $xml })) 'object met Xml'
    Assert-Equal ('f' * 64) (ConvertTo-RiseAppLockerHash -State ([pscustomobject]@{ Sha256 = ('F' * 64) })) 'object met Sha256'
    Assert-Equal ('e' * 64) (ConvertTo-RiseAppLockerHash -State ([pscustomobject]@{ Fingerprint = ('E' * 64); ServiceRunning = $true })) 'de staat van RiseAppControl: Fingerprint (in kleine letters)'
    Assert-Equal ('f' * 64) (ConvertTo-RiseAppLockerHash -State ('F' * 64)) 'hash als tekst'
    Assert-True ($null -eq (ConvertTo-RiseAppLockerHash -State $null)) 'null'
    Assert-True ($null -eq (ConvertTo-RiseAppLockerHash -State 'geen xml')) 'onbekende tekst'
    Assert-True ($null -eq (ConvertTo-RiseAppLockerHash -State ([pscustomobject]@{ Fingerprint = ''; ServiceRunning = $false }))) 'een lege vingerafdruk (geen beleid) is geen hash'

    $values = Get-RiseRegistryValues -Keys @('SOFTWARE\Microsoft\Windows NT\CurrentVersion', 'SOFTWARE\BestaatNiet\Echt')
    Assert-True ($values.ContainsKey('software\microsoft\windows nt\currentversion')) 'sleutel in kleine letters'
    Assert-True ($values['software\microsoft\windows nt\currentversion'].ContainsKey('productname')) 'naam in kleine letters'
    Assert-True (-not $values.ContainsKey('software\bestaatniet\echt')) 'een sleutel die er niet is, ontbreekt'
}

Invoke-ImageTest -Name 'Herstart: Test-RiseRebootDone, ConvertTo-RiseUtcTime en de opstarttijd van de machine' -Action {
    $before = [datetime]::SpecifyKind([datetime]::new(2026, 12, 21, 12, 0, 0), [System.DateTimeKind]::Utc)
    $pending = [pscustomobject]@{ result = 'success'; pendingReboot = $true; bootTime = '2026-12-21T12:00:00Z' }
    Assert-True (-not (Test-RiseRebootDone -FirstBoot $pending -BootTime $before)) 'dezelfde opstart: nog niet herstart'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot $pending -BootTime $before.AddSeconds(5))) 'vijf seconden later is dezelfde opstart'
    Assert-True (Test-RiseRebootDone -FirstBoot $pending -BootTime $before.AddSeconds(6)) 'zes seconden later is een nieuwe opstart'
    Assert-True (Test-RiseRebootDone -FirstBoot $pending -BootTime $before.AddMinutes(10)) 'een latere opstart: herstart gedaan'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot $pending -BootTime $before.AddMinutes(-10))) 'een vroegere opstart telt niet'
    Assert-True (Test-RiseRebootDone -FirstBoot $pending -BootTime ([datetime]::SpecifyKind($before.AddHours(1), [System.DateTimeKind]::Utc).ToLocalTime())) 'een lokale tijd wordt naar UTC omgezet'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot $pending -BootTime $null)) 'onbekende opstarttijd'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'success'; pendingReboot = $true; bootTime = $null }) -BootTime $before.AddHours(1))) 'geen opgeslagen opstarttijd'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'success'; pendingReboot = $true; bootTime = 'gisteren' }) -BootTime $before.AddHours(1))) 'een onleesbare opgeslagen opstarttijd'
    Assert-True (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'success'; pendingReboot = $false; bootTime = $null }) -BootTime $null) 'zonder pendingReboot is er geen herstart nodig'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'success' }) -BootTime $before.AddHours(1))) 'een geslaagde staat zonder pendingReboot telt niet'
    Assert-True (-not (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'success'; pendingReboot = 'ja' }) -BootTime $before.AddHours(1))) 'pendingReboot is een boolean'
    Assert-True (Test-RiseRebootDone -FirstBoot ([pscustomobject]@{ result = 'failed'; pendingReboot = $true }) -BootTime $null) 'na een mislukte eerste start meldt firstBootCompleted de reden'
    Assert-True (Test-RiseRebootDone -FirstBoot $null -BootTime $null) 'zonder eerste start ook'
    Assert-Equal '2026-12-21T12:00:00Z' (Format-RiseTime -Time (ConvertTo-RiseUtcTime '2026-12-21T12:00:00Z')) 'de tekst van de staat'
    Assert-True ($null -eq (ConvertTo-RiseUtcTime '2026-12-21 12:00')) 'een andere notatie wordt geweigerd'
    Assert-True ($null -eq (ConvertTo-RiseUtcTime 12)) 'een getal is geen tijd'
    Assert-Equal 'Utc' (ConvertTo-RiseUtcTime ([datetime]::new(2026, 12, 21, 12, 0, 0)) ).Kind.ToString() 'een datum zonder soort geldt als UTC'

    $boot = Get-RiseBootTime
    Assert-Equal 'Utc' $boot.Kind.ToString() 'de opstarttijd van de machine is UTC'
    Assert-True ($boot -lt [datetime]::UtcNow -and $boot -gt [datetime]::UtcNow.AddYears(-5)) 'en ligt in het verleden'

    $state = New-RiseFirstBootState
    Assert-True ($state['pendingReboot'] -eq $false -and @($state['pending']).Count -eq 0 -and $null -eq $state['bootTime']) 'een nieuwe staat heeft geen pendingReboot'
    Set-RiseFirstBootPending -State $state -Pending @('applocker-service', 'applocker-service', 'Geen Code', 'appcontrol-deny') -BootTime $before.ToLocalTime()
    Assert-Equal 'applocker-service,appcontrol-deny' (@($state['pending']) -join ',') 'unieke geldige codes'
    Assert-True ($state['pendingReboot'] -eq $true) 'pendingReboot'
    Assert-Equal '2026-12-21T12:00:00Z' $state['bootTime'] 'de opstarttijd in UTC'
    Set-RiseFirstBootPending -State $state -Pending @() -BootTime $null
    Assert-True ($state['pendingReboot'] -eq $false -and @($state['pending']).Count -eq 0 -and $null -eq $state['bootTime']) 'leeg geeft geen pendingReboot'
    Set-RiseFirstBootPending -State $state -Pending @(1..20 | ForEach-Object { 'code-' + $_ }) -BootTime $before
    Assert-Equal 10 @($state['pending']).Count 'hoogstens tien codes'
}

Invoke-ImageTest -Name 'Applicatiecontrole: Get-RiseAppControlStatus leest de rollen van Get-RiseAppControlState' -Action {
    $good = New-RuntimeAppControlState
    $status = Get-RiseAppControlStatus -Policies $good -Packs @('rise-testapp')
    Assert-True ($status.Allow.Present -and $status.Allow.Active -and $status.Allow.Enforced -and $status.Allow.Mode -eq 'enforced') 'toegestane lijst'
    Assert-True ($status.Deny.Present -and $status.Deny.Enforced) 'verbodslijst'
    Assert-True ($status.PacksEnforced -and $status.Packs.Count -eq 1 -and $status.Packs[0].Name -eq 'rise-testapp' -and $status.AllEnforced) 'aanvulling van het pakket'
    $withoutPacks = Get-RiseAppControlStatus -Policies $good
    Assert-True ($withoutPacks.PacksEnforced -and $withoutPacks.Packs.Count -eq 0) 'zonder pakketten is er niets te controleren'
    Assert-True (-not (Get-RiseAppControlStatus -Policies $good -Packs @('rise-testapp', 'ander-pakket')).PacksEnforced) 'een pakket zonder aanvulling'

    $none = Get-RiseAppControlStatus -Policies $null
    Assert-True (-not $none.Allow.Present -and $none.Allow.Mode -eq 'missing' -and -not $none.AllEnforced) 'zonder staat'
    $unknown = New-RuntimeAppControlState -AllowMode 'unknown'
    Assert-True (-not (Get-RiseAppControlStatus -Policies $unknown).Allow.Enforced) 'een onbekende modus telt niet als afgedwongen'
    $notAuthorized = New-RuntimeAppControlState
    $notAuthorized[1].IsAuthorized = $false
    Assert-True ((Get-RiseAppControlStatus -Policies $notAuthorized).Allow.Active -and -not (Get-RiseAppControlStatus -Policies $notAuthorized).Allow.Enforced) 'geladen maar niet toegestaan telt niet'
    $twice = New-RuntimeAppControlState
    $twice += $twice[1].PSObject.Copy()
    $twice[$twice.Count - 1].Mode = 'audit'
    Assert-True (-not (Get-RiseAppControlStatus -Policies $twice).Allow.Enforced) 'elk beleid met de rol moet afdwingen'
    $nested = @(, (New-RuntimeAppControlState))
    Assert-True ((Get-RiseAppControlStatus -Policies $nested -Packs @('rise-testapp')).AllEnforced) 'ook een lijst in een lijst'
    $names = Get-RiseProfilePackNames -Profile ([pscustomobject]@{ packs = @('rise-testapp', 'ander') })
    Assert-Equal 'rise-testapp,ander' ($names -join ',') 'pakketnamen van een profiel'
    Assert-Equal 0 (Get-RiseProfilePackNames -Profile $null).Count 'geen profiel, geen pakketten'
    Assert-Equal 0 (Get-RiseProfilePackNames -Profile ([pscustomobject]@{ packs = 'tekst' })).Count 'packs is geen lijst'
}

Invoke-ImageTest -Name 'Manifest: de hash van de shell uit verschillende vormen van manifest.json' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $path = Join-Path $workspace 'manifest.json'
        $hash = 'a1' * 32
        [IO.File]::WriteAllText($path, ('{"files":[{"path":"shell/RiseShell.exe","sha256":"' + $hash.ToUpperInvariant() + '"},{"path":"x.json","sha256":"' + ('0' * 64) + '"}]}'))
        Assert-Equal $hash (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path) 'lijst met path en sha256'
        [IO.File]::WriteAllText($path, ('{"files":{"C:\\Program Files\\RISE\\Shell\\RiseShell.exe":"' + $hash + '"}}'))
        Assert-Equal $hash (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path) 'object met pad en hash'
        [IO.File]::WriteAllText($path, ('{"files":[{"name":"RiseShell.exe","hash":"' + $hash + '"}]}'))
        Assert-Equal $hash (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path) 'name en hash'
        [IO.File]::WriteAllText($path, ('{"schemaVersion":1,"commit":"x","files":[{"source":"a/b.ps1","target":"C:\\RISE\\bin\\b.ps1","sha256":"' + ('0' * 64) + '","class":"runtime"},{"source":"c","target":"C:\\Program Files\\RISE\\Shell\\RiseShell.exe","sha256":"' + $hash + '","class":"runtime"}]}'))
        Assert-Equal $hash (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path) 'target en sha256, zoals het manifest van de bouwketen'
        [IO.File]::WriteAllText($path, ('{"files":[{"path":"a\\RiseShell.exe","sha256":"' + $hash + '"},{"path":"b\\RiseShell.exe","sha256":"' + ('c' * 64) + '"}]}'))
        Assert-True ($null -eq (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path)) 'tegenstrijdige hashes geven $null'
        [IO.File]::WriteAllText($path, '{"files":[{"path":"RiseShell.exe","sha256":"geen-hash"}]}')
        Assert-True ($null -eq (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path)) 'een ongeldige hash geeft $null'
        [IO.File]::WriteAllText($path, '{"files":[]}')
        Assert-True ($null -eq (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $path)) 'niet in het manifest'
        Assert-True ($null -eq (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path (Join-Path $workspace 'weg.json'))) 'geen manifest'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Trefwoorden: een regel met trefwoorden wordt vergeleken op hosts en vaste adressen, niet op de adressen die Windows zelf invult' -Action {
    $idEdge = $script:RuntimeKeywordIds['exam.example.nl']
    $detail = ConvertTo-RiseFirewallDetail -Rule ([pscustomobject]@{ Name = 'rise-x'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; RemoteDynamicKeywordAddresses = [string[]] @($idEdge.ToLowerInvariant(), '{00000000-0000-0000-0000-000000000066}') }) `
        -Port $null -Address $null -Application $null -Service $null -KeywordNames @{ $idEdge = 'EXAM.example.nl' }
    Assert-Equal 'exam.example.nl,unknown:{00000000-0000-0000-0000-000000000066}' ($detail.RemoteKeyword -join ',') 'ID naar hostnaam (kleine letters, ook als Windows het ID anders schrijft); een onbekend ID blijft zichtbaar'
    Assert-Equal 0 @((ConvertTo-RiseFirewallDetail -Rule ([pscustomobject]@{ Name = 'rise-x'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True' }) -Port $null -Address $null -Application $null -Service $null).RemoteKeyword).Count 'een regel zonder trefwoorden heeft een lege lijst'

    $expected = { param($Addresses, $Keywords) [pscustomobject]@{ name = 'rise-edge-sites-1'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = $Addresses; remoteKeyword = $Keywords; remotePort = @('443'); program = 'C:\x\msedge.exe'; service = $null } }
    $actual = { param($Addresses, $Keywords) [pscustomobject]@{ Name = 'rise-edge-sites-1'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('443'); RemoteAddress = $Addresses; RemoteKeyword = $Keywords; Program = 'C:\x\msedge.exe'; Service = 'Any' } }
    $keywordOnly = & $expected @() @('exam.example.nl')
    Assert-Equal 0 (Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @('192.0.2.10', '192.0.2.0/255.255.255.0') @('exam.example.nl'))).Count 'de adressen die Windows invult maken geen verschil'
    Assert-Equal 0 (Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @() @('exam.example.nl'))).Count 'ook zolang er nog geen adres is (dat controleert firewallKeywordsResolved)'
    Assert-Equal 'remote-keyword' ((Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @('192.0.2.10') @())) -join ',') 'een regel zonder het trefwoord (alleen adressen) wijkt af'
    Assert-Equal 'remote-keyword' ((Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @('192.0.2.10') @('ander.example.nl'))) -join ',') 'een ander trefwoord wijkt af'
    Assert-Equal 'remote-keyword' ((Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @('192.0.2.10') @('exam.example.nl', 'extra.example.nl'))) -join ',') 'een extra trefwoord wijkt af'
    Assert-Equal 'remote-keyword' ((Get-RiseFirewallRuleDifferences -Expected $keywordOnly -Actual (& $actual @() @('unknown:{x}'))) -join ',') 'een trefwoord dat niet in de tabel staat wijkt af'
    $both = & $expected @('203.0.113.0/24') @('exam.example.nl')
    Assert-Equal 0 (Get-RiseFirewallRuleDifferences -Expected $both -Actual (& $actual @('203.0.113.0/24', '192.0.2.10') @('exam.example.nl'))).Count 'vaste adressen blijven, met de adressen van Windows erbij'
    Assert-Equal 'remote-address' ((Get-RiseFirewallRuleDifferences -Expected $both -Actual (& $actual @('192.0.2.10') @('exam.example.nl'))) -join ',') 'een vast adres dat ontbreekt wijkt af'
    $staticOnly = & $expected @('203.0.113.0/24') @()
    Assert-Equal 'remote-address' ((Get-RiseFirewallRuleDifferences -Expected $staticOnly -Actual (& $actual @('203.0.113.0/24', '192.0.2.10') @())) -join ',') 'zonder trefwoorden blijft de vergelijking van adressen exact'
    Assert-Equal 'remote-keyword' ((Get-RiseFirewallRuleDifferences -Expected $staticOnly -Actual (& $actual @('203.0.113.0/24') @('exam.example.nl'))) -join ',') 'een trefwoord dat het plan niet wilde wijkt af'

    # Het plan legt de trefwoorden en de verwijzingen vast (state\firewall-expected.json).
    $plan = @(
        [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'b.example.nl'; Keyword = 'b.example.nl'; Id = '{00000000-0000-0000-0000-000000000022}'; AutoResolve = 'True'; Strict = $true },
        [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'a.example.nl'; Keyword = 'a.example.nl'; Id = '{00000000-0000-0000-0000-000000000021}'; AutoResolve = 'True'; Strict = $false },
        [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'slecht'; Keyword = 'Geen Host'; Id = 'geen-id'; AutoResolve = 'True'; Strict = $false },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-h'; DisplayName = 'rise-h'; Description = ''; Direction = 'Outbound'; Action = 'Allow'; Protocol = 'TCP'; RemoteAddress = [string[]] @('203.0.113.0/24'); RemoteKeywordId = [string[]] @('{00000000-0000-0000-0000-000000000022}', '{00000000-0000-0000-0000-000000000021}'); RemotePort = [string[]] @('443'); Service = $null; Program = 'C:\Program Files\A\a.exe'; LocalUser = $null; Hosts = @('a.example.nl', 'b.example.nl'); Profile = 'Any'; Enabled = 'True' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-v'; DisplayName = 'rise-v'; Description = ''; Direction = 'Outbound'; Action = 'Allow'; Protocol = 'TCP'; RemoteAddress = [string[]] @(); RemoteKeywordId = [string[]] @('{00000000-0000-0000-0000-000000000066}'); RemotePort = [string[]] @('443'); Service = $null; Program = 'C:\Program Files\A\a.exe'; LocalUser = $null; Hosts = @(); Profile = 'Any'; Enabled = 'True' }
    )
    $keywords = Get-RiseExpectedFirewallKeywords -Plan $plan
    Assert-Equal 'a.example.nl,b.example.nl' (($keywords | ForEach-Object { $_.host }) -join ',') 'de trefwoorden, op hostnaam gesorteerd; een ongeldig trefwoord telt niet'
    Assert-Equal '{00000000-0000-0000-0000-000000000021}|False,{00000000-0000-0000-0000-000000000022}|True' (($keywords | ForEach-Object { $_.id + '|' + $_.strict }) -join ',') 'ID en strikt per trefwoord'
    $rules = Get-RiseExpectedFirewallRules -Plan $plan
    Assert-Equal 'a.example.nl,b.example.nl' ($rules[0].remoteKeyword -join ',') 'de regel verwijst naar de hosts van haar trefwoorden, gesorteerd'
    Assert-Equal '203.0.113.0/24' ($rules[0].remoteAddress -join ',') 'en houdt haar vaste adressen'
    Assert-Equal 'unknown:{00000000-0000-0000-0000-000000000066}' ($rules[1].remoteKeyword -join ',') 'een verwijzing naar een ID zonder trefwoord in het plan blijft zichtbaar'
    Assert-Equal 0 (Get-RiseExpectedFirewallKeywords -Plan $null).Count 'zonder plan geen trefwoorden'
}

Invoke-ImageTest -Name 'Trefwoorden: Get-RiseKeywordTable leest ID, host, AutoResolve en de adressen in elke schrijfwijze, met de reden van een adres dat niet mag' -Action {
    $reader = {
        @(
            [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000031}'; Keyword = 'A.Example.NL'; AutoResolve = $true; Addresses = '192.0.2.1,192.0.2.2' },
            [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000032}'; Keyword = 'b.example.nl'; AutoResolve = $false; Addresses = '192.0.2.3; 192.0.2.4  192.0.2.5' },
            [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000033}'; Keyword = 'c.example.nl'; AutoResolve = $true; Addresses = '' },
            [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000034}'; Keyword = 'd.example.nl'; AutoResolve = 'True'; Addresses = '10.1.2.3,168.63.129.16' },
            [pscustomobject]@{ Id = ''; Keyword = 'zonder-id'; AutoResolve = $true; Addresses = '' }
        )
    }
    $seen = New-Object System.Collections.Generic.List[string]
    $tester = {
        param($Address, $Strict)
        $seen.Add($Address + '|' + $Strict)
        if ($Address -eq '168.63.129.16') { return 'de WireServer van Azure' }
        if ($Strict -and $Address -like '10.*') { return 'het privenetwerk 10.0.0.0/8' }
        return $null
    }.GetNewClosure()
    $rows = Get-RiseKeywordTable -Reader $reader -ConflictTester $tester
    Assert-Equal 4 $rows.Count 'een rij zonder ID telt niet'
    Assert-Equal '{00000000-0000-0000-0000-000000000031}|a.example.nl|True|192.0.2.1,192.0.2.2' ($rows[0].Id + '|' + $rows[0].Keyword + '|' + $rows[0].AutoResolve + '|' + ($rows[0].Addresses -join ',')) 'ID in hoofdletters, host in kleine letters'
    Assert-Equal '192.0.2.3,192.0.2.4,192.0.2.5' ($rows[1].Addresses -join ',') 'adressen gescheiden door een puntkomma of spaties'
    Assert-Equal $false $rows[1].AutoResolve 'AutoResolve uit'
    Assert-Equal 0 $rows[2].Addresses.Count 'een lege tekst is een lege lijst'
    Assert-True ($rows[3].AutoResolve -eq $true) 'AutoResolve als tekst True'
    Assert-True ($null -eq $rows[0].PlatformConflict -and $null -eq $rows[0].StrictConflict) 'gewone adressen zonder conflict'
    Assert-True ($rows[3].PlatformConflict -match '168\.63\.129\.16: de WireServer van Azure') 'een platformadres is altijd een conflict'
    Assert-Equal '10.1.2.3: het privenetwerk 10.0.0.0/8' $rows[3].StrictConflict 'een privenetwerk alleen bij strikt (het eerste conflict telt)'
    Assert-True ($seen -contains '192.0.2.1|False' -and $seen -contains '192.0.2.1|True') 'elk adres wordt met en zonder strikt getoetst'

    # Zonder tester: Get-RiseAddressConflict van RisePolicy als die geladen is, anders geen conflicten.
    $plain = Get-RiseKeywordTable -Reader { @([pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000035}'; Keyword = 'e.example.nl'; AutoResolve = $true; Addresses = '168.63.129.16' }) }
    if ($null -eq (Get-Command -Name 'Get-RiseAddressConflict' -ErrorAction SilentlyContinue)) {
        Assert-True ($null -eq $plain[0].PlatformConflict) 'zonder RisePolicy geen conflicten'
    }
    else {
        Assert-True ($plain[0].PlatformConflict -match 'WireServer') 'met RisePolicy het platform'
    }
    $empty = Get-RiseKeywordTable -Reader { @() }
    Assert-Equal 0 $empty.Count 'geen trefwoorden'
    Assert-Throws { Get-RiseKeywordTable -Reader { throw 'cmdlet ontbreekt' } } 'cmdlet ontbreekt' 'een lezer die faalt, geeft zijn fout door'
}

Invoke-ImageTest -Name 'Trefwoorden: firewallKeywordsResolved eist per verwacht trefwoord een bestaand trefwoord met AutoResolve, een adres en geen adres dat niet mag' -Action {
    $idEdge = $script:RuntimeKeywordIds['exam.example.nl']
    $withKeywords = {
        param($Keywords)
        $details = New-RuntimeFirewallExpectedDetails
        { [pscustomobject]@{ schemaVersion = 1; time = 'x'; rules = @('rise-testapp-license', 'rise-azure-wireserver', 'rise-edge-sites-1'); details = $details; keywords = $Keywords } }.GetNewClosure()
    }
    $row = { param($Addresses, $Auto, $Platform, $Strict) , @([pscustomobject]@{ Id = $idEdge; Keyword = 'exam.example.nl'; AutoResolve = $Auto; Addresses = [string[]] $Addresses; PlatformConflict = $Platform; StrictConflict = $Strict }) }
    Assert-True (Get-RiseReadiness -Providers (New-GoodProviders)).Ready 'de goede stand: het trefwoord heeft een adres'

    $p = New-GoodProviders; $rows = & $row @() $true $null $null; $p.FirewallKeywords = { , $rows }.GetNewClosure()
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'een trefwoord zonder adres (bijvoorbeeld meteen na een herstart)'
    $p = New-GoodProviders; $p.FirewallKeywords = { , @() }
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'het trefwoord bestaat niet'
    $p = New-GoodProviders; $p.FirewallKeywords = { $null }
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'geen tabel'
    $p = New-GoodProviders; $rows = & $row @('192.0.2.10') $false $null $null; $p.FirewallKeywords = { , $rows }.GetNewClosure()
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'AutoResolve staat uit'
    $p = New-GoodProviders; $rows = & $row @('168.63.129.16') $true '168.63.129.16: de WireServer van Azure' '168.63.129.16: de WireServer van Azure'; $p.FirewallKeywords = { , $rows }.GetNewClosure()
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'een platformadres in een trefwoord'
    $p = New-GoodProviders; $rows = & $row @('10.0.0.5') $true $null '10.0.0.5: het privenetwerk 10.0.0.0/8'; $p.FirewallKeywords = { , $rows }.GetNewClosure()
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'een privenetwerk is bij een gewoon trefwoord (Edge, pakket) toegestaan'
    $strictKeywords = @([pscustomobject]@{ host = 'exam.example.nl'; id = $idEdge; strict = $true })
    $p.FirewallExpected = & $withKeywords $strictKeywords
    Assert-OnlyFails $p 'firewallKeywordsResolved' 'firewall-keywords-empty' 'een privenetwerk is bij een strikt trefwoord (eindpunt van het profiel) niet toegestaan'

    $p = New-GoodProviders; $p.FirewallExpected = & $withKeywords @()
    $p.FirewallKeywords = { $null }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'zonder verwachte trefwoorden is er niets om te vullen'
    $p = New-GoodProviders; $details = New-RuntimeFirewallExpectedDetails
    $p.FirewallExpected = { [pscustomobject]@{ schemaVersion = 1; time = 'x'; rules = @('rise-testapp-license', 'rise-azure-wireserver', 'rise-edge-sites-1'); details = $details } }.GetNewClosure()
    $readiness = Get-RiseReadiness -Providers $p
    Assert-True ($readiness.Checks['firewallKeywordsResolved'] -eq $false -and $readiness.Reasons -contains 'firewall-keywords-empty') 'een bestand zonder lijst keywords kan niet worden gecontroleerd'
    $p = New-GoodProviders; $p.FirewallKeywords = { throw 'cmdlet ontbreekt' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'firewall-keywords-empty,probe-error' ($readiness.Reasons -join ',') 'een tabel die niet te lezen is geeft ook probe-error'
}

Invoke-ImageTest -Name 'Updates: hostUpdatesOff eist de lockdown van de build en dat elke dienst en taak van de updates uit staat' -Action {
    Assert-True (Get-RiseReadiness -Providers (New-GoodProviders)).Ready 'de goede stand'
    $good = New-RuntimeHostUpdates
    $mutate = {
        param([scriptblock] $Change)
        $state = New-RuntimeHostUpdates
        & $Change $state
        return { $state }.GetNewClosure()
    }
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Services[0].StartType = 'Manual' }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'wuauserv staat op Manual (Windows Update Medic kan dat herstellen)'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Services[1].StartType = 'Automatic' }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'een dienst die de lockdown uitzette staat weer aan'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Tasks[0].State = 'Ready' }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'een taak van Edge Update staat weer aan'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Services[0].StartType = 'disabled' }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'Disabled zonder hoofdletter telt ook'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Lockdown = $null }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'er is geen lockdown van de build (state\lockdown.json ontbreekt)'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Lockdown.steps = @($s.Lockdown.steps | Where-Object { $_.name -ne 'services' }) }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'de lockdown draaide zonder de stap services'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Services = $null }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'geen lijst met diensten'
    $p = New-GoodProviders; $p.HostUpdates = { $null }
    Assert-OnlyFails $p 'hostUpdatesOff' 'host-updates-on' 'geen gegevens'
    $p = New-GoodProviders; $p.HostUpdates = { throw 'taken niet te lezen' }
    $readiness = Get-RiseReadiness -Providers $p
    Assert-Equal 'host-updates-on,probe-error' ($readiness.Reasons -join ',') 'een provider die faalt geeft ook probe-error'
    $p = New-GoodProviders; $p.HostUpdates = & $mutate { param($s) $s.Services = @(); $s.Tasks = @() }
    Assert-True (Get-RiseReadiness -Providers $p).Ready 'een image zonder een van die diensten (Edge Update ontbreekt) is gereed'
    Assert-True (-not (Test-RiseHostUpdatesOff -State $null)) 'zonder gegevens'
    Assert-True (-not (Test-RiseHostUpdatesOff -State ([pscustomobject]@{ Lockdown = 'tekst'; Services = @(); Tasks = @() }))) 'een lockdown die geen object is'
}

Invoke-ImageTest -Name 'Updates: Get-RiseHostUpdateState leest de kern en wat de lockdown uitzette; wat de lockdown overslaat, BITS en andere taken niet' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        New-Item -ItemType Directory -Path (Join-Path $workspace 'state') | Out-Null
        Set-RiseRoot -Path $workspace
        $asked = New-Object System.Collections.Generic.List[string]
        $serviceReader = {
            param([string] $Name)
            $asked.Add($Name)
            if ($Name -eq 'edgeupdatem') { return $null }
            return [pscustomobject]@{ Name = $Name; StartType = 'Disabled' }
        }.GetNewClosure()
        $tasks = @(
            [pscustomobject]@{ Path = '\'; Name = 'MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld'; State = 'Disabled' },
            [pscustomobject]@{ Path = '\Microsoft\Office\'; Name = 'Office Automatic Updates 2.0'; State = 'Ready' },
            [pscustomobject]@{ Path = '\Microsoft\Office\'; Name = 'Office Feature Updates Logon'; State = 'Disabled' },
            [pscustomobject]@{ Path = '\Microsoft\Office\'; Name = 'Office ClickToRun Service Monitor'; State = 'Ready' },
            [pscustomobject]@{ Path = '\Microsoft\Windows\WindowsUpdate\'; Name = 'Scheduled Start'; State = 'Disabled' },
            [pscustomobject]@{ Path = '\Microsoft\Windows\WaaSMedic\'; Name = 'PerformRemediation'; State = 'Ready' },
            [pscustomobject]@{ Path = '\Microsoft\Windows\Defrag\'; Name = 'ScheduledDefrag'; State = 'Ready' }
        )
        $taskReader = { $tasks }.GetNewClosure()

        $none = Get-RiseHostUpdateState -ServiceReader $serviceReader -TaskReader $taskReader
        Assert-True ($null -eq $none.Lockdown) 'zonder state\lockdown.json is Lockdown $null'
        Assert-Equal 'edgeupdate,edgeupdatem,wuauserv' (($asked | Sort-Object) -join ',') 'alleen de kern van drie diensten'
        Assert-Equal 'edgeupdate,wuauserv' (($none.Services | ForEach-Object { $_.Name } | Sort-Object) -join ',') 'een dienst die er niet is telt niet'
        $selected = @($none.Tasks | ForEach-Object { $_.Name })
        Assert-Equal 3 $selected.Count 'drie taken: die van Edge Update en van Office; de monitor van ClickToRun en andere taken niet'
        foreach ($name in '\MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld', '\Microsoft\Office\Office Automatic Updates 2.0', '\Microsoft\Office\Office Feature Updates Logon') {
            Assert-True ($selected -contains $name) "de taak $name hoort bij de kern"
        }
        Assert-True (-not (Test-RiseHostUpdatesOff -State $none)) 'zonder lockdown niet gereed'

        $lockdown = '{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[{"name":"services","changed":["UsoSvc"],"unchanged":["edgeupdatem"],"absent":[],"skipped":[{"name":"WaaSMedicSvc","reason":"toegang geweigerd"}],"notes":[]},{"name":"tasks","changed":["\\Microsoft\\Windows\\WindowsUpdate\\Scheduled Start"],"unchanged":[],"absent":[],"skipped":[{"name":"\\Microsoft\\Windows\\WaaSMedic\\PerformRemediation","reason":"toegang geweigerd"}],"notes":[]}]}'
        [IO.File]::WriteAllText((Join-Path $workspace 'state\lockdown.json'), $lockdown)
        $asked.Clear()
        $state = Get-RiseHostUpdateState -ServiceReader $serviceReader -TaskReader $taskReader
        Assert-Equal 'UsoSvc' ($state.Lockdown.steps[0].changed -join ',') 'de lockdown is gelezen'
        Assert-Equal 'edgeupdate,edgeupdatem,usosvc,wuauserv' ((($asked | ForEach-Object { $_.ToLowerInvariant() }) | Sort-Object) -join ',') 'de kern plus wat de lockdown uitzette of al uit vond; niet wat hij oversloeg (WaaSMedicSvc) en niet BITS'
        Assert-True ((@($state.Tasks | ForEach-Object { $_.Name }) -contains '\Microsoft\Windows\WindowsUpdate\Scheduled Start')) 'een taak die de lockdown uitzette telt mee'
        Assert-True (-not (@($state.Tasks | ForEach-Object { $_.Name }) -contains '\Microsoft\Windows\WaaSMedic\PerformRemediation')) 'een taak die de lockdown oversloeg telt niet'
        Assert-True (-not (Test-RiseHostUpdatesOff -State $state)) 'de taak Office Automatic Updates staat nog aan: niet gereed'
        $tasks[1].State = 'Disabled'
        $state = Get-RiseHostUpdateState -ServiceReader $serviceReader -TaskReader $taskReader
        Assert-True (Test-RiseHostUpdatesOff -State $state) 'alles uit: gereed'
        $failing = { throw 'geen toegang tot de taakplanner' }
        Assert-Throws { Get-RiseHostUpdateState -ServiceReader $serviceReader -TaskReader $failing } 'geen toegang tot de taakplanner' 'een lezer die faalt, geeft zijn fout door'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

# Een nepwereld voor de bewaker: wuauserv en UsoSvc weer op Handmatig, de taak van de Office-updates aan. Disable en DisableTask veranderen de tabel, tenzij
# World.Protected waar is (een beschermde dienst of taak).
function New-GuardWorld {
    param([string] $Workspace)
    New-Item -ItemType Directory -Path (Join-Path $Workspace 'state') -Force | Out-Null
    $lockdown = '{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[{"name":"services","changed":["UsoSvc"],"unchanged":[],"absent":[],"skipped":[],"notes":[]},{"name":"tasks","changed":["\\Microsoft\\Windows\\WindowsUpdate\\Scheduled Start"],"unchanged":[],"absent":[],"skipped":[],"notes":[]}]}'
    [IO.File]::WriteAllText((Join-Path $Workspace 'state\lockdown.json'), $lockdown)
    $world = @{
        Calls     = (New-Object System.Collections.Generic.List[string])
        Protected = $false
        Services  = @{ wuauserv = 'Manual'; edgeupdate = 'Disabled'; UsoSvc = 'Manual' }
        Tasks     = [ordered]@{ '\Microsoft\Office\Office Automatic Updates 2.0' = 'Ready'; '\Microsoft\Windows\WindowsUpdate\Scheduled Start' = 'Disabled' }
    }
    $world.Providers = @{
        ServiceReader = { param($Name) if ($world.Services.ContainsKey($Name)) { [pscustomobject]@{ Name = $Name; StartType = $world.Services[$Name] } } }.GetNewClosure()
        TaskReader    = { foreach ($full in $world.Tasks.Keys) { $cut = $full.LastIndexOf('\') + 1; [pscustomobject]@{ Path = $full.Substring(0, $cut); Name = $full.Substring($cut); State = $world.Tasks[$full] } } }.GetNewClosure()
        Service       = @{
            Get     = { param($Name) [pscustomobject]@{ Name = $Name; Exists = $true; Status = 'Stopped'; StartType = $world.Services[$Name] } }.GetNewClosure()
            Stop    = { param($Name) $world.Calls.Add('stop ' + $Name) }.GetNewClosure()
            Disable = { param($Name) $world.Calls.Add('disable ' + $Name); if (-not $world.Protected) { $world.Services[$Name] = 'Disabled' } }.GetNewClosure()
        }
        DisableTask   = { param($Path, $Name) if ($world.Protected) { throw ('Toegang geweigerd ' + [char] 233) }; $world.Calls.Add('task ' + $Path + '|' + $Name); $world.Tasks[$Path + $Name] = 'Disabled' }.GetNewClosure()
    }
    return $world
}

Invoke-ImageTest -Name 'Updates: de bewaker doet niets op de bouw-VM of voor een geslaagde eerste start; een plan verandert niets en -Apply zet ze weer uit' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $world = New-GuardWorld -Workspace $workspace
        Set-RiseRoot -Path $workspace
        $result = Invoke-RiseUpdateGuard -Apply -Providers $world.Providers
        Assert-Equal 'first-boot-incomplete' $result.Skipped 'zonder first-boot.json'
        [IO.File]::WriteAllText((Join-Path $workspace 'state\first-boot.json'), '{"schemaVersion":1,"result":"failed"}')
        Assert-Equal 'first-boot-incomplete' (Invoke-RiseUpdateGuard -Apply -Providers $world.Providers).Skipped 'een mislukte eerste start'
        [IO.File]::WriteAllText((Join-Path $workspace 'state\first-boot.json'), '{"schemaVersion":1,"result":"success"}')
        [IO.File]::WriteAllText((Join-Path $workspace 'state\build-vm.marker'), 'x')
        Assert-Equal 'build-vm' (Invoke-RiseUpdateGuard -Apply -Providers $world.Providers).Skipped 'de bouw-VM werkt zichzelf juist wel bij'
        Assert-Equal 0 $world.Calls.Count 'er is niets gebeurd'
        Remove-Item -LiteralPath (Join-Path $workspace 'state\build-vm.marker')

        $expected = 'dienst UsoSvc (Stopped/Manual),dienst wuauserv (Stopped/Manual),taak \Microsoft\Office\Office Automatic Updates 2.0 (Ready)'
        $plan = Invoke-RiseUpdateGuard -Providers $world.Providers
        Assert-True ($plan.Skipped -ceq '' -and $plan.Failed.Count -eq 0) 'plan zonder fouten'
        Assert-Equal $expected ($plan.Changed -join ',') 'het plan noemt wat niet uit staat'
        Assert-Equal 0 $world.Calls.Count 'een plan verandert niets'

        $apply = Invoke-RiseUpdateGuard -Apply -Providers $world.Providers
        Assert-Equal $expected ($apply.Changed -join ',') 'de diensten en de taak zijn weer uitgezet'
        Assert-Equal 0 $apply.Failed.Count 'niets mislukt'
        Assert-Equal 'disable UsoSvc,disable wuauserv,task \Microsoft\Office\|Office Automatic Updates 2.0' ($world.Calls -join ',') 'de taak met haar map en haar naam'
        $again = Invoke-RiseUpdateGuard -Apply -Providers $world.Providers
        Assert-True ($again.Changed.Count -eq 0 -and $again.Failed.Count -eq 0) 'daarna is er niets meer te doen'

        $world.Protected = $true
        $world.Services['wuauserv'] = 'Manual'
        $world.Tasks['\Microsoft\Office\Office Automatic Updates 2.0'] = 'Ready'
        $failed = Invoke-RiseUpdateGuard -Apply -Providers $world.Providers
        Assert-Equal 0 $failed.Changed.Count 'niets uitgezet'
        Assert-Equal 'dienst wuauserv (Stopped/Manual) is nu Stopped/Manual,taak \Microsoft\Office\Office Automatic Updates 2.0 (Ready): Toegang geweigerd ?' ($failed.Failed -join ',') 'een beschermde dienst en taak staan als mislukt, in ASCII'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Taak RISE Update Guard: bij het opstarten, elk kwartier en bij een nieuw opstarttype van een update-dienst, als SYSTEM; de Taakplanner accepteert de XML' -Action {
    $xmlText = New-RiseUpdateGuardTaskXml
    Assert-True ($xmlText -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($xmlText.Substring($xmlText.IndexOf('<Task')))
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    Assert-Equal 'PT15M' $xml.SelectSingleNode('//t:BootTrigger/t:Repetition/t:Interval', $namespace).InnerText 'elk kwartier na het opstarten'
    $query = [string] $xml.SelectSingleNode('//t:EventTrigger/t:Subscription', $namespace).InnerText
    Assert-True ($query -match 'EventID=7040') 'bij een nieuw opstarttype van een dienst'
    foreach ($name in 'wuauserv', 'UsoSvc', 'edgeupdate', 'edgeupdatem') { Assert-True ($query.Contains("Data[@Name='param4']='$name'")) "ook $name" }
    Assert-Equal 'S-1-5-18' $xml.SelectSingleNode('//t:Principal/t:UserId', $namespace).InnerText 'SYSTEM'
    Assert-Equal (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\update-guard.ps1' -ScriptArguments '-Apply') $xml.SelectSingleNode('//t:Exec/t:Arguments', $namespace).InnerText 'de call-operator, zonder -File'
    $scheduler = $null
    try { $scheduler = New-Object -ComObject Schedule.Service; $scheduler.Connect() }
    catch { Write-Output 'METING: de Taakplanner is hier niet te benaderen; de XML is niet tegen het schema van Windows getoetst' }
    if ($null -ne $scheduler) {
        $definition = $scheduler.NewTask(0)
        $definition.XmlText = $xmlText
        Assert-Equal 2 $definition.Triggers.Count 'Windows leest beide triggers'
    }
}

Invoke-ImageTest -Name 'update-guard.ps1 en Install-UpdateGuardTask.ps1: plan, -Apply met een regel in het logboek, en de taak alleen via de haak van de test' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $world = New-GuardWorld -Workspace $workspace
        [IO.File]::WriteAllText((Join-Path $workspace 'state\first-boot.json'), '{"schemaVersion":1,"result":"success"}')
        $guard = Join-Path $script:RuntimePayload 'scripts\update-guard.ps1'
        $global:LASTEXITCODE = 0
        $plan = @(& $guard -Root $workspace -LibPath $lib -Providers $world.Providers)
        Assert-Equal 0 $global:LASTEXITCODE ('plan: afsluitcode 0: ' + ($plan -join ' '))
        Assert-True ($plan[0] -ceq 'update-guard.ps1 (plan)' -and ($plan -join "`n") -match 'zou uitzetten: dienst wuauserv') 'het plan'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspace 'logs\update-guard.log'))) 'een plan schrijft geen logboek'
        $global:LASTEXITCODE = 0
        $apply = @(& $guard -Apply -Root $workspace -LibPath $lib -Providers $world.Providers)
        Assert-Equal 0 $global:LASTEXITCODE ('apply: afsluitcode 0: ' + ($apply -join ' '))
        Assert-True ((Get-Content -LiteralPath (Join-Path $workspace 'logs\update-guard.log') -Raw) -match '\[WARN\] uitgezet: dienst wuauserv') 'met een regel in het logboek'
        $world.Protected = $true
        $world.Services['wuauserv'] = 'Manual'
        $global:LASTEXITCODE = 0
        $fail = @(& $guard -Apply -Root $workspace -LibPath $lib -Providers $world.Providers)
        Assert-Equal 1 $global:LASTEXITCODE ('niet uitgezet geeft afsluitcode 1: ' + ($fail -join ' '))

        $install = Join-Path $script:RuntimePayload 'scripts\Install-UpdateGuardTask.ps1'
        $registered = New-Object System.Collections.Generic.List[string]
        $providers = @{ Register = { param($Name, $Xml) [void] $registered.Add($Name + '|' + ($Xml -match 'update-guard\.ps1')) }.GetNewClosure() }
        $global:LASTEXITCODE = 0
        $taskPlan = @(& $install -LibPath $lib)
        Assert-True ($global:LASTEXITCODE -eq 0 -and $registered.Count -eq 0 -and ($taskPlan -join "`n") -match 'RISE Update Guard') 'een plan registreert niets'
        $global:LASTEXITCODE = 0
        $null = @(& $install -LibPath $lib -Apply -Providers $providers)
        Assert-Equal 0 $global:LASTEXITCODE 'apply'
        Assert-Equal 'RISE Update Guard|True' ($registered -join ',') 'een keer geregistreerd, met de XML van de bewaker'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
    }
}

# Een nepwereld voor de trefwoorden: een tabel die Windows nabootst. De resolver vult het adres van een host pas als een DNS-antwoord is gezien,
# en alleen als de DNS-cache eerst is geleegd; de klok loopt op met elke slaap.
function New-KeywordWorld {
    param([string[]] $Hosts, [hashtable] $Options = @{})
    $world = @{
        Table     = @{}
        Calls     = (New-Object System.Collections.Generic.List[string])
        Now       = [datetime]::new(2026, 12, 21, 12, 0, 0, [DateTimeKind]::Utc)
        Cached    = $false
        Addresses = @{}
        Drop      = @{}
        Failing   = @{}
        Options   = $Options
    }
    $index = 0
    foreach ($hostName in $Hosts) {
        $index++
        $id = '{00000000-0000-0000-0000-0000000001' + $index.ToString('X2') + '}'
        $world.Table[$id] = @{ Id = $id; Keyword = $hostName; AutoResolve = $true; Addresses = '' }
        $world.Addresses[$hostName] = '192.0.2.' + $index
    }
    return $world
}

function New-KeywordProviders {
    param([hashtable] $World)
    $w = $World
    return @{
        Reader         = { $w.Calls.Add('read'); @($w.Table.Values | ForEach-Object { [pscustomobject]$_ }) }.GetNewClosure()
        Flusher        = { $w.Calls.Add('flush'); $w.Cached = $false }.GetNewClosure()
        Resolver       = {
            param([string] $HostName)
            $w.Calls.Add('resolve ' + $HostName)
            if ($w.Failing.ContainsKey($HostName)) { throw $w.Failing[$HostName] }
            if ($w.Drop.ContainsKey($HostName) -and $w.Drop[$HostName] -gt 0) { $w.Drop[$HostName] = $w.Drop[$HostName] - 1; return }
            foreach ($entry in $w.Table.Values) {
                if ($entry.Keyword -eq $HostName) { $entry.Addresses = [string] $w.Addresses[$HostName] }
            }
        }.GetNewClosure()
        Sleeper        = { param($Seconds) $w.Calls.Add('sleep ' + $Seconds); $w.Now = $w.Now.AddSeconds($Seconds) }.GetNewClosure()
        Clock          = { $w.Now }.GetNewClosure()
        ConflictTester = {
            param($Address, $Strict)
            if ($Address -eq '168.63.129.16') { return 'de WireServer van Azure' }
            if ($Strict -and $Address -like '10.*') { return 'het privenetwerk 10.0.0.0/8' }
            return $null
        }
    }
}

Invoke-ImageTest -Name 'Trefwoorden: Invoke-RiseKeywordHydration leegt de DNS-cache, vraagt elke host op en wacht tot alle trefwoorden een adres hebben' -Action {
    $hosts = @('a.example.nl', 'b.example.nl')
    $world = New-KeywordWorld -Hosts $hosts
    $providers = New-KeywordProviders -World $world
    $expected = @($world.Table.Values | ForEach-Object { [pscustomobject]@{ host = $_.Keyword; id = $_.Id; strict = $false } })
    $result = Invoke-RiseKeywordHydration -Keywords $expected @providers
    Assert-True ($result.Ok -eq $true -and $null -eq $result.Code) ('gelukt: ' + $result.Detail)
    Assert-True ($result.Detail -match '^2 trefwoorden hebben adressen') 'de uitkomst noemt het aantal'
    $order = $world.Calls -join '|'
    Assert-True ($order -match '^read\|flush\|resolve a\.example\.nl\|resolve b\.example\.nl\|sleep 2\|read$') "eerst de tabel, dan de cache leeg, dan elke host, dan wachten en opnieuw lezen ($order)"

    # Windows mist een antwoord: de tweede ronde (na 10 seconden) vraagt de host opnieuw op en dan lukt het.
    $world = New-KeywordWorld -Hosts $hosts
    $world.Drop['b.example.nl'] = 1
    $providers = New-KeywordProviders -World $world
    $result = Invoke-RiseKeywordHydration -Keywords $expected @providers
    Assert-True ($result.Ok -eq $true) 'een gemist antwoord wordt opnieuw geprobeerd'
    Assert-Equal 2 @($world.Calls | Where-Object { $_ -eq 'resolve b.example.nl' }).Count 'b is twee keer opgevraagd'
    Assert-Equal 1 @($world.Calls | Where-Object { $_ -eq 'resolve a.example.nl' }).Count 'a maar een keer: die was al gevuld'
    Assert-Equal 2 @($world.Calls | Where-Object { $_ -eq 'flush' }).Count 'de cache is voor elke ronde geleegd'

    # Het adres komt nooit: na de tijd een fout met de code, de host en de reden.
    $world = New-KeywordWorld -Hosts $hosts
    $world.Drop['b.example.nl'] = 99
    $world.Failing['a.example.nl'] = 'DNS name does not exist'
    $providers = New-KeywordProviders -World $world
    $result = Invoke-RiseKeywordHydration -Keywords $expected -TimeoutSeconds 25 @providers
    Assert-True ($result.Ok -eq $false -and $result.Code -ceq 'firewall-keyword-empty') 'mislukt met de code firewall-keyword-empty'
    Assert-True ($result.Detail -match '^2 van 2 trefwoorden zonder adres na 25 s: ' -and $result.Detail -match 'a\.example\.nl \(empty; DNS: DNS name does not exist\)' -and $result.Detail -match 'b\.example\.nl \(empty\)') ('de melding noemt hosts en reden: ' + $result.Detail)
    Assert-True ($result.Seconds -ge 25) 'er is tot de grens gewacht'
    Assert-True ($result.Detail.Length -le 300 -and $result.Detail -cmatch '^[\x20-\x7E]+$') 'korte ASCII-tekst'

    # Een trefwoord dat niet bestaat (de tabel kent het niet) komt ook niet vanzelf.
    $world = New-KeywordWorld -Hosts @('a.example.nl')
    $providers = New-KeywordProviders -World $world
    $result = Invoke-RiseKeywordHydration -Keywords @([pscustomobject]@{ host = 'weg.example.nl'; id = '{00000000-0000-0000-0000-000000000966}'; strict = $false }) -TimeoutSeconds 5 @providers
    Assert-True ($result.Ok -eq $false -and $result.Detail -match 'weg\.example\.nl \(missing\)') 'een trefwoord dat ontbreekt'

    # Een adres dat niet mag stopt meteen, zonder te wachten.
    $world = New-KeywordWorld -Hosts @('a.example.nl', 'b.example.nl')
    $world.Addresses['a.example.nl'] = '168.63.129.16'
    $providers = New-KeywordProviders -World $world
    $result = Invoke-RiseKeywordHydration -Keywords $expected @providers
    Assert-True ($result.Ok -eq $false -and $result.Detail -match 'a\.example\.nl wijst naar 168\.63\.129\.16: de WireServer van Azure') 'een platformadres is direct een fout'
    Assert-True ($result.Seconds -le 2) 'zonder tijdslimiet af te wachten'

    # Een prive-adres: alleen een fout bij een strikt trefwoord.
    $world = New-KeywordWorld -Hosts @('a.example.nl')
    $world.Addresses['a.example.nl'] = '10.20.30.40'
    $providers = New-KeywordProviders -World $world
    $loose = @([pscustomobject]@{ host = 'a.example.nl'; id = (@($world.Table.Keys)[0]); strict = $false })
    Assert-True ((Invoke-RiseKeywordHydration -Keywords $loose @providers).Ok -eq $true) 'een privenetwerk mag bij een gewoon trefwoord'
    $world = New-KeywordWorld -Hosts @('a.example.nl')
    $world.Addresses['a.example.nl'] = '10.20.30.40'
    $providers = New-KeywordProviders -World $world
    $strict = @([pscustomobject]@{ host = 'a.example.nl'; id = (@($world.Table.Keys)[0]); strict = $true })
    $result = Invoke-RiseKeywordHydration -Keywords $strict @providers
    Assert-True ($result.Ok -eq $false -and $result.Detail -match 'a\.example\.nl wijst naar 10\.20\.30\.40: het privenetwerk') 'maar niet bij een strikt trefwoord (eindpunt van het profiel)'

    # Zonder trefwoorden is er niets te doen en wordt geen provider aangeraakt.
    $world = New-KeywordWorld -Hosts @()
    $providers = New-KeywordProviders -World $world
    $result = Invoke-RiseKeywordHydration -Keywords @() @providers
    Assert-True ($result.Ok -eq $true -and $world.Calls.Count -eq 0) 'geen trefwoorden, geen aanroepen'
    $result = Invoke-RiseKeywordHydration -Keywords @([pscustomobject]@{ host = 'Geen Host'; id = 'x'; strict = $false }) @providers
    Assert-True ($result.Ok -eq $true -and $world.Calls.Count -eq 0) 'een ongeldig trefwoord wordt overgeslagen'
}

Invoke-ImageTest -Name 'Trefwoorden: Restore-RiseFirewallKeywords zet terug wat ontbreekt of AutoResolve mist; Invoke-RiseFirewallPrehydrate plant zonder -Apply en vult met -Apply' -Action {
    $table = @(
        [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000211}'; Keyword = 'a.example.nl'; AutoResolve = $true; Addresses = '' },
        [pscustomobject]@{ Id = '{00000000-0000-0000-0000-000000000212}'; Keyword = 'b.example.nl'; AutoResolve = $false; Addresses = '192.0.2.2' }
    )
    $keywords = @(
        [pscustomobject]@{ host = 'a.example.nl'; id = '{00000000-0000-0000-0000-000000000211}'; strict = $false },
        [pscustomobject]@{ host = 'b.example.nl'; id = '{00000000-0000-0000-0000-000000000212}'; strict = $false },
        [pscustomobject]@{ host = 'c.example.nl'; id = '{00000000-0000-0000-0000-000000000213}'; strict = $true }
    )
    $log = New-Object System.Collections.Generic.List[string]
    $reader = { , $table }.GetNewClosure()
    $creator = { param($Id, $Keyword) $log.Add('create ' + $Id + ' ' + $Keyword) }.GetNewClosure()
    $remover = { param($Id) $log.Add('remove ' + $Id) }.GetNewClosure()
    $done = Restore-RiseFirewallKeywords -Keywords $keywords -Reader $reader -Creator $creator -Remover $remover -ConflictTester { $null }
    Assert-Equal 'remove {00000000-0000-0000-0000-000000000212}|create {00000000-0000-0000-0000-000000000212} b.example.nl|create {00000000-0000-0000-0000-000000000213} c.example.nl' ($log -join '|') 'b zonder AutoResolve wordt opnieuw gemaakt, c ontbreekt, a blijft'
    Assert-Equal 'b.example.nl:recreated,c.example.nl:created' (($done | ForEach-Object { $_.Host + ':' + $_.Action }) -join ',') 'de uitkomst noemt wat is gedaan'
    $log.Clear()
    Assert-Equal 0 (Restore-RiseFirewallKeywords -Keywords @() -Reader $reader -Creator $creator -Remover $remover -ConflictTester { $null }).Count 'zonder trefwoorden niets terugzetten'

    $expectedFile = [pscustomobject]@{ schemaVersion = 1; rules = @('rise-x'); details = @(); keywords = $keywords }
    $plan = Invoke-RiseFirewallPrehydrate -Expected $expectedFile
    Assert-True ($plan.Ok -eq $true -and $plan.Detail -match '^plan: 3 trefwoorden') 'zonder -Apply een plan'
    $broken = Invoke-RiseFirewallPrehydrate -Expected ([pscustomobject]@{ schemaVersion = 1; rules = @() }) -Apply
    Assert-True ($broken.Ok -eq $false -and $broken.Code -ceq 'firewall-keyword-empty' -and $broken.Detail -match 'geen lijst keywords') 'een bestand zonder lijst keywords is een fout'
    Assert-True ((Invoke-RiseFirewallPrehydrate -Expected $null -Apply).Ok -eq $false) 'geen bestand is een fout'

    $world = New-KeywordWorld -Hosts @('a.example.nl', 'b.example.nl')
    $providers = New-KeywordProviders -World $world
    $logCreator = { param($Id, $Keyword) $world.Calls.Add('create ' + $Keyword); $world.Table[$Id] = @{ Id = $Id; Keyword = $Keyword; AutoResolve = $true; Addresses = '' }; $world.Addresses[$Keyword] = '192.0.2.99' }.GetNewClosure()
    $providers['Creator'] = $logCreator
    $providers['Remover'] = { param($Id) $world.Calls.Add('remove') }.GetNewClosure()
    $ids = @($world.Table.Keys | Sort-Object)
    $withMissing = [pscustomobject]@{ schemaVersion = 1; rules = @('rise-x'); keywords = @(
            [pscustomobject]@{ host = 'a.example.nl'; id = $ids[0]; strict = $false },
            [pscustomobject]@{ host = 'b.example.nl'; id = $ids[1]; strict = $false },
            [pscustomobject]@{ host = 'nieuw.example.nl'; id = '{00000000-0000-0000-0000-000000000219}'; strict = $false }) }
    $outcome = Invoke-RiseFirewallPrehydrate -Expected $withMissing -Apply -TimeoutSeconds 20 -Providers $providers
    Assert-True ($outcome.Ok -eq $true) ('met -Apply: een trefwoord dat ontbrak is teruggezet en alle adressen zijn gevuld: ' + $outcome.Detail)
    Assert-Equal 'nieuw.example.nl:created' (($outcome.Restored | ForEach-Object { $_.Host + ':' + $_.Action }) -join ',') 'het ontbrekende trefwoord is gemaakt'
    Assert-True ($world.Calls.IndexOf('create nieuw.example.nl') -lt $world.Calls.IndexOf('flush')) 'eerst terugzetten, dan de cache leeg en opvragen'
}

Invoke-ImageTest -Name 'Trefwoorden: Invoke-RiseKeywordVerification (de controle in de transactie van apply-profile) geeft de code firewall-keyword-empty en logt per trefwoord' -Action {
    $good = Invoke-RiseKeywordVerification -FactsReader { 'netwerkbescherming=test' } -Keywords @([pscustomobject]@{ host = 'a.example.nl'; id = '{00000000-0000-0000-0000-000000000311}'; strict = $false }) -Hydrator {
        param($Keywords)
        [pscustomobject]@{ Ok = $true; Code = $null; Detail = '1 trefwoorden hebben adressen (3 s)'; States = @([pscustomobject]@{ Host = 'a.example.nl'; Id = 'x'; State = 'ok'; Detail = '' }) }
    }
    Assert-True ($good.Ok -eq $true -and $good.Detail -match 'hebben adressen') 'gelukt'
    $bad = Invoke-RiseKeywordVerification -FactsReader { throw 'Defender niet te lezen' } -Keywords @([pscustomobject]@{ host = 'a.example.nl'; id = '{00000000-0000-0000-0000-000000000311}'; strict = $false }) -Hydrator {
        param($Keywords)
        [pscustomobject]@{ Ok = $false; Code = 'wat-dan-ook'; Detail = '1 van 1 trefwoorden zonder adres na 60 s: a.example.nl (empty)'; States = @([pscustomobject]@{ Host = 'a.example.nl'; Id = 'x'; State = 'empty'; Detail = 'nog geen adres' }) }
    }
    Assert-True ($bad.Ok -eq $false -and $bad.Code -ceq 'firewall-keyword-empty' -and $bad.Detail -match 'a\.example\.nl') 'mislukt: altijd de code firewall-keyword-empty'
    $none = Invoke-RiseKeywordVerification -Keywords @() -Hydrator { throw 'niet nodig' }
    Assert-True ($none.Ok -eq $true -and $none.Detail -eq 'geen trefwoorden') 'zonder trefwoorden is er niets te doen'
    Assert-Equal 25 (Get-RiseApplyProfileExitCode -Code 'firewall-keyword-empty') 'afsluitcode 25'
    Assert-Equal 'firewall-keyword-empty' (Get-RiseApplyProfileFailureCode -ExitCode 25) 'en terug naar de code'
}

Invoke-ImageTest -Name 'Trefwoorden: Get-RiseNetworkProtectionFacts noemt de instellingen waar FQDN-regels van afhangen, en onbekend wat niet te lezen is' -Action {
    $text = Get-RiseNetworkProtectionFacts `
        -PreferenceReader { [pscustomobject]@{ EnableNetworkProtection = 2; MAPSReporting = 2 } } `
        -StatusReader { [pscustomobject]@{ RealTimeProtectionEnabled = $true; BehaviorMonitorEnabled = $false; AMProductVersion = '4.18.26110.10' } } `
        -DohReader { 1 }
    Assert-Equal 'netwerkbescherming=audit; realtime=aan; gedragsbewaking=uit; cloud=geavanceerd; platform=4.18.26110.10; doh-beleid=1' $text 'alle waarden'
    $unknown = Get-RiseNetworkProtectionFacts -PreferenceReader { throw 'geen toegang' } -StatusReader { $null } -DohReader { $null }
    Assert-Equal 'netwerkbescherming=onbekend; realtime=onbekend; gedragsbewaking=onbekend; cloud=onbekend; platform=onbekend; doh-beleid=niet gezet' $unknown 'onbekend, zonder fout'
    $blocking = Get-RiseNetworkProtectionFacts -PreferenceReader { [pscustomobject]@{ EnableNetworkProtection = 1; MAPSReporting = 0 } } -StatusReader { [pscustomobject]@{ AMProductVersion = 'geen versie' } } -DohReader { 0 }
    Assert-True ($blocking -match 'netwerkbescherming=blokkeren; ' -and $blocking -match 'cloud=uit' -and $blocking -match 'platform=onbekend' -and $blocking -match 'doh-beleid=0') 'blokkeren, cloud uit, een versie die geen versie is'
    Assert-True ($text -cmatch '^[\x20-\x7E]+$') 'ASCII'
}

Invoke-ImageTest -Name 'Trefwoorden: de taak RISE Firewall Prehydrate draait bij elke opstart als SYSTEM met de call-operator en probeert het opnieuw bij een fout' -Action {
    $xml = New-RiseFirewallPrehydrateTaskXml -ScriptPath 'C:\RISE\bin\prehydrate-firewall.ps1' -PowerShellPath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $document = New-Object System.Xml.XmlDocument
    $document.LoadXml($xml)
    $ns = New-Object System.Xml.XmlNamespaceManager($document.NameTable)
    $ns.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    Assert-Equal 'PT30S' $document.SelectSingleNode('//t:BootTrigger/t:Delay', $ns).InnerText 'bij het opstarten, 30 seconden vertraagd'
    Assert-Equal 'S-1-5-18' $document.SelectSingleNode('//t:Principal/t:UserId', $ns).InnerText 'als SYSTEM'
    Assert-Equal 'HighestAvailable' $document.SelectSingleNode('//t:Principal/t:RunLevel', $ns).InnerText 'met alle rechten'
    $arguments = $document.SelectSingleNode('//t:Exec/t:Arguments', $ns).InnerText
    Assert-True ($arguments -match '-Command' -and $arguments -match 'prehydrate-firewall\.ps1' -and $arguments -match '-Apply') 'de opdracht roept het script aan met -Apply'
    Assert-True ($arguments -notmatch '(^|\s)-File(\s|$)') 'niet met -File: de call-operator (zie New-RiseScriptCommandLine)'
    Assert-Equal 'IgnoreNew' $document.SelectSingleNode('//t:MultipleInstancesPolicy', $ns).InnerText 'nooit twee tegelijk'
    Assert-Equal '3' $document.SelectSingleNode('//t:RestartOnFailure/t:Count', $ns).InnerText 'drie nieuwe pogingen bij een fout'
    Assert-Equal 'PT10M' $document.SelectSingleNode('//t:ExecutionTimeLimit', $ns).InnerText 'een tijdslimiet'
    Assert-True ($xml -cmatch '^[\x20-\x7E\r\n]+$') 'ASCII'
    Assert-True ($null -ne $document.SelectSingleNode('//t:Settings/t:Enabled[text()="true"]', $ns)) 'de taak staat aan en zet zichzelf nooit uit'
    $log = New-Object System.Collections.Generic.List[string]
    $registered = Register-RiseFirstBootTask -TaskName 'RISE Firewall Prehydrate' -Xml $xml -Apply -Registrar { param($Name, $TaskXml) $log.Add($Name + '|' + ($TaskXml -like '*prehydrate-firewall.ps1*')) }.GetNewClosure()
    Assert-True ($registered -and $log[0] -ceq 'RISE Firewall Prehydrate|True') 'dezelfde registratie als de andere taken'
}

Write-TestSummary
