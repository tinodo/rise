Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

$firstBootScript = Join-Path $script:RuntimePayload 'scripts\first-boot.ps1'
$applyScript = Join-Path $script:RuntimePayload 'scripts\apply-profile.ps1'
$installScript = Join-Path $script:RuntimePayload 'scripts\Install-FirstBootTask.ps1'
$sampleProfileJson = [IO.File]::ReadAllText((Join-Path $script:RuntimeExamples 'profile.sample.json'))

function New-FirstBootEnvironment {
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    $shellHash = New-RuntimeRoot -Path $root
    $lib = Join-Path $workspace 'lib'
    New-RuntimeLib -Path $lib
    $ciActive = Join-Path $workspace 'CiActive'
    return @{
        Workspace          = $workspace
        Root               = $root
        Lib                = $lib
        Gpo                = (Join-Path $workspace 'GroupPolicy')
        GpoUsers           = (Join-Path $workspace 'GroupPolicyUsers')
        CiActive           = $ciActive
        ApplyActive        = $ciActive
        Shell              = (Join-Path $root 'shell\RiseShell.exe')
        ShellHash          = $shellHash
        Events             = (New-Object System.Collections.Generic.List[string])
        Clock              = @{ Now = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc'); Boot = [datetime]::SpecifyKind([datetime] '2026-12-21T11:55:00', 'Utc'); Sleeps = 0; JoinCalls = 0; Fetches = 0; Applies = 0; Disables = 0; Proofs = 0 }
        Seen               = @{ AppLocker = (New-Object System.Collections.Generic.List[string]); Xml = $null; Plans = (New-Object System.Collections.Generic.List[object]); ProofSince = $null }
        # Wat de machine na het toepassen laat zien. Standaard zoals op een echte VM voor de herstart: applicatiecontrole
        # is nog niet geladen en Application Identity draait nog niet; het beleid van de computer is wel verwerkt.
        AppControl         = (New-RuntimeAppControlState -AllowActive $false -DenyActive $false -PacksActive $false)
        AppLockerStatus    = 'Stopped'
        AppLockerStartType = 'Automatic'
        GroupPolicyApplied = $true
    }
}

function Remove-FirstBootEnvironment {
    param($Environment)
    Set-RiseRoot -Path 'C:\RISE'
    Remove-RuntimeWorkspace -Path $Environment.Workspace
}

function New-FakeServices {
    param($Events)
    $states = @{
        winrm    = @{ Status = 'Running'; StartType = 'Automatic'; Exists = $true }
        seclogon = @{ Status = 'Running'; StartType = 'Manual'; Exists = $true }
    }
    $provider = @{
        Get     = { param($ServiceName) $s = $states[$ServiceName.ToLowerInvariant()]; [pscustomobject]@{ Name = $ServiceName; Exists = $s.Exists; Status = $s.Status; StartType = $s.StartType } }.GetNewClosure()
        Stop    = { param($ServiceName) [void] $Events.Add('stop ' + $ServiceName); $states[$ServiceName.ToLowerInvariant()].Status = 'Stopped' }.GetNewClosure()
        Disable = { param($ServiceName) [void] $Events.Add('disable ' + $ServiceName); $states[$ServiceName.ToLowerInvariant()].StartType = 'Disabled' }.GetNewClosure()
    }
    return @{ States = $states; Provider = $provider }
}

# Alle haken die first-boot.ps1 kent. Wat hier ontbreekt, zou first-boot.ps1 echt uitvoeren (de metadata-service,
# dsregcmd, diensten, de firewall, AppLocker, CiTool, het register): daarom staat hier alles in, en vervangt een test
# er hooguit een. De echte modules draaien wel; apply-profile.ps1 draait echt met zijn eigen haken.
function New-FirstBootProviders {
    param($Environment, [string] $UserData = $null, [bool] $Joined = $true, [string] $Tenant = '00000000-0000-0000-0000-000000000007')
    $events = $Environment.Events
    $clock = $Environment.Clock
    $seen = $Environment.Seen
    if ([string]::IsNullOrEmpty($UserData)) { $UserData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($sampleProfileJson)) }
    $services = New-FakeServices -Events $events
    $applyScriptPath = $applyScript
    $gpo = $Environment.Gpo
    $gpoUsers = $Environment.GpoUsers
    $shell = $Environment.Shell
    $appLockerRunner = {
        param($Action, $Arguments)
        $seen.AppLocker.Add($Action)
        if ($Action -eq 'set-policy') { $seen.Xml = [string] $Arguments['Xml'] }
        if ($Action -eq 'local-policy') { return $seen.Xml }
        return 'ok'
    }.GetNewClosure()
    $firewallApplier = { param($Plan) $seen.Plans.Add($Plan) }.GetNewClosure()
    # De taak die de trefwoorden van de firewall vult wordt nooit echt geregistreerd.
    $taskRegistrar = { param($Name, $TaskXml) [void] $events.Add('register-task ' + $Name) }.GetNewClosure()
    $providers = @{
        JoinTest           = { $clock.JoinCalls++; [void] $events.Add('join'); $Joined }.GetNewClosure()
        TenantReader       = { $Tenant }.GetNewClosure()
        Sleep              = { param($Seconds) $clock.Sleeps++; $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure()
        Now                = { $clock.Now }.GetNewClosure()
        Fetcher            = { param($Uri, $Seconds)
            $clock.Fetches++
            [void] $events.Add('fetch')
            [pscustomobject]@{ Status = 200; Body = $UserData }
        }.GetNewClosure()
        Service            = $services.Provider
        CaptureCleanup     = { param($ApplyIt) [void] $events.Add('capture-cleanup ' + $ApplyIt); return , @() }.GetNewClosure()
        Protector          = { param($Path) [void] $events.Add('protect ' + [IO.Path]::GetFileName($Path)) }.GetNewClosure()
        TaskDisabler       = { param($Name) $clock.Disables++; [void] $events.Add('disable-task ' + $Name) }.GetNewClosure()
        ApplyProfile       = { param($ApplyRoot, $ApplyLibPath)
            $clock.Applies++
            [void] $events.Add('apply-profile')
            $arguments = @{
                Root                  = $ApplyRoot
                LibPath               = $ApplyLibPath
                Apply                 = $true
                GroupPolicyRoot       = $gpo
                GroupPolicyUsersRoot  = $gpoUsers
                ActivePolicyDirectory = $Environment.ApplyActive
                ShellPath             = $shell
                ShellHash             = ('c' * 64)
                Resolver              = { param($HostName) return '192.0.2.10' }
                PathTester            = { param($Path, $Type) $true }
                PathProtector         = { param($Path) [pscustomobject]@{ Ok = $true; Problems = @() } }
                PolicyRefresh         = { return 0 }
                AppLockerRunner       = $appLockerRunner
                FirewallApplier       = $firewallApplier
                TaskRegistrar         = $taskRegistrar
            }
            $null = & $applyScriptPath @arguments
            return [int] $LASTEXITCODE
        }.GetNewClosure()
        Listeners          = { , @(135, 445, 3389) }
        # Het bewijs van de omzetting van AppLocker (stap 4b: Invoke-RiseAppLockerProof met de echte machine) en RiseShell.exe --validate (de eigen controle): geen van beide raakt de machine aan.
        # AppLockerSetSince is het moment waarop het beleid is gezet (min een speling), waarvanaf het bewijs telt als apply-profile wordt overgeslagen; $null is onbekend (dan telt de opstart van Windows).
        AppLockerProof     = { param($ProofSince) $clock.Proofs++; $seen.ProofSince = $ProofSince; [void] $events.Add('applocker-proof'); [pscustomobject]@{ Ok = $true; Code = 'applied'; Via = 'bestanden'; Seconds = 1; Steps = @() } }.GetNewClosure()
        AppLockerSetSince  = { $null }
        ShellValidation    = { [pscustomobject]@{ ExitCode = 0; Output = 'OK profile=exam-sample apps=1'; TimedOut = $false } }
        FirewallProfiles   = { , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
                [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
                [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' }) }
        FirewallRules      = {
            if ($seen.Plans.Count -eq 0) { return , @() }
            $plan = $seen.Plans[$seen.Plans.Count - 1]
            return , @($plan | Where-Object { $_.Operation -ceq 'CreateRule' } | ForEach-Object { $_.Name })
        }.GetNewClosure()
        FirewallDetails    = {
            param($Names)
            if ($seen.Plans.Count -eq 0) { return , @() }
            return , (ConvertTo-RuntimeActualFirewallDetails -Plan $seen.Plans[$seen.Plans.Count - 1])
        }.GetNewClosure()
        AppLockerHash      = { if ($null -eq $seen.Xml) { return $null }; return (Get-RiseAppLockerSummary -Xml $seen.Xml).Fingerprint }.GetNewClosure()
        AppLockerService   = { $Environment.AppLockerStatus }.GetNewClosure()
        AppLockerStartType = { $Environment.AppLockerStartType }.GetNewClosure()
        AppControl         = { param($Profile) , $Environment.AppControl }.GetNewClosure()
        BootTime           = { $clock.Boot }.GetNewClosure()
        MachineRegistry    = {
            param($Keys)
            if (-not $Environment.GroupPolicyApplied) { return @{} }
            $pol = Join-Path $gpo 'Machine\Registry.pol'
            if (-not (Test-Path -LiteralPath $pol)) { return @{} }
            return (ConvertTo-RiseRegistryMap -Settings (Read-RiseRegistryPol -Path $pol -Scope machine) -Scope machine)
        }.GetNewClosure()
    }
    return @{ Providers = $providers; Services = $services }
}

function Invoke-FirstBoot {
    param($Environment, [hashtable] $Providers, [switch] $Apply, [int] $JoinTimeoutSeconds = 60, [int] $MaxAttempts = 5)
    $arguments = @{
        Root                 = $Environment.Root
        LibPath              = $Environment.Lib
        GroupPolicyRoot      = $Environment.Gpo
        GroupPolicyUsersRoot = $Environment.GpoUsers
        ShellPath            = $Environment.Shell
        CiPolicyActivePath   = $Environment.CiActive
        JoinTimeoutSeconds   = $JoinTimeoutSeconds
        JoinPollSeconds      = 15
        MaxAttempts          = $MaxAttempts
        Providers            = $Providers
    }
    if ($Apply) { $arguments['Apply'] = $true }
    $output = & $firstBootScript @arguments
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Lines = @($output); Text = (@($output) -join "`n") }
}

function Read-FirstBootState {
    param($Environment)
    $path = Join-Path $Environment.Root 'state\first-boot.json'
    $json = [IO.File]::ReadAllText($path)
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'first-boot-state.schema.json').Count 'first-boot.json volgens het schema'
    return ($json | ConvertFrom-Json)
}

function Get-EventIndex {
    param($Events, [string] $Name)
    return [array]::IndexOf(@($Events), $Name)
}

function Set-EnvironmentEffective {
    param($Environment)
    $Environment.AppControl = New-RuntimeAppControlState
    $Environment.AppLockerStatus = 'Running'
}

# De bestanden onder een map met lengte en tijdstip, om te zien dat er niets is geschreven.
function Get-FirstBootTree {
    param([string] $Path)
    $base = $Path.TrimEnd('\') + '\'
    $entries = @(Get-ChildItem -LiteralPath $Path -Recurse -Force | ForEach-Object {
            $kind = 'd'
            $length = 0
            $ticks = 0
            if (-not $_.PSIsContainer) { $kind = 'f'; $length = $_.Length; $ticks = $_.LastWriteTimeUtc.Ticks }
            $_.FullName.Substring($base.Length) + '|' + $kind + '|' + $length + '|' + $ticks
        })
    return (($entries | Sort-Object) -join "`n")
}

Invoke-ImageTest -Name 'first-boot: het plan leest alleen en wijzigt niets' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'Plan voor first-boot\.ps1') 'het is een plan'
        foreach ($step in '0\. Verweesde profielen', '1\. Entra-join', '2\. Profiel', '3\. Dienst WinRM', '3\. Dienst seclogon', '4\. Roept', '4b\. AppLocker-bewijs', '5\. Eigen controle', '6\. Schrijft') {
            Assert-True ($result.Text -match $step) "het plan noemt stap $step"
        }
        Assert-True ($result.Text -match 'applocker-service-failed' -and $result.Text -match 'pending-after-restart') 'het plan noemt de enige fatale fout van het AppLocker-bewijs en pending-after-restart'
        Assert-Equal 0 $environment.Clock.Proofs 'het plan roept het AppLocker-bewijs niet aan'
        Assert-True ($result.Text -match 'Nu gevonden: 0\.') 'het plan noemt hoeveel verweesde profielen er nu staan'
        Assert-Equal 'capture-cleanup False' (@($environment.Events | Where-Object { $_ -like 'capture-cleanup*' }) -join ',') 'het plan vraagt alleen een plan en verandert niets'
        Assert-True ($result.Text -match 'registreert de host niet en herstart de machine niet') 'het plan zegt dat er niet wordt geregistreerd of herstart'
        Assert-True ($result.Text -match 'pendingReboot') 'het plan noemt pendingReboot'
        Assert-Equal 0 $environment.Clock.Fetches 'de metadata-service is niet gelezen'
        Assert-Equal 0 $environment.Clock.Applies 'apply-profile is niet aangeroepen'
        Assert-Equal 0 @($environment.Events | Where-Object { $_ -like 'stop *' -or $_ -like 'disable *' }).Count 'geen dienst is gewijzigd'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\first-boot.json'))) 'geen first-boot.json'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\profile.json'))) 'geen profile.json'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'logs'))) 'geen logboek'
        foreach ($line in $result.Lines) { Assert-True (([string] $line) -cmatch '\A[\x20-\x7e]{0,400}\z') 'ASCII en niet te lang' }
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: met de markering van de bouw-VM slaapt het script, met en zonder -Apply: niets gelezen, niets geschreven, de taak blijft staan; zonder markering is het gedrag zoals het was' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $state = Join-Path $environment.Root 'state'
        [IO.File]::WriteAllText((Join-Path $state 'lockdown.json'), '{"schemaVersion":1}')
        $marker = Join-Path $state 'build-vm.marker'
        [IO.File]::WriteAllText($marker, 'RISE-BUILD-VM 1')
        $before = Get-FirstBootTree -Path $environment.Root
        $setup = New-FirstBootProviders -Environment $environment

        # De userData heeft hier wel een profiel: de bouw-VM wordt nooit ingericht, ook niet als er toevallig een profiel is.
        $apply = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $apply.Exit ('afsluitcode 0: ' + $apply.Text)
        Assert-Equal 1 $apply.Lines.Count 'een regel uitvoer'
        Assert-True ($apply.Text -match '^Slaapstand: de markering .*build-vm\.marker bestaat\.') 'de uitvoer zegt waarom het script slaapt'
        Assert-Equal 0 $environment.Events.Count ('geen haak is aangeroepen (geen join, metadata-service, dienst, opruiming of taak): ' + (@($environment.Events) -join ','))
        Assert-Equal 0 ($environment.Clock.Fetches + $environment.Clock.Applies + $environment.Clock.Disables + $environment.Clock.JoinCalls + $environment.Clock.Sleeps) 'ook geen telling in de nepklok'
        Assert-Equal $before (Get-FirstBootTree -Path $environment.Root) 'er is niets geschreven of gewijzigd onder C:\RISE'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'logs'))) 'geen logboek'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $state 'first-boot.json'))) 'geen first-boot.json'
        Assert-True (Test-Path -LiteralPath $marker) 'de markering blijft: first-boot.ps1 haalt haar nooit zelf weg'

        $plan = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers
        Assert-Equal 0 $plan.Exit 'het plan: afsluitcode 0'
        Assert-True ($plan.Text -match '^Slaapstand: ') 'ook het plan zegt dat het script slaapt'
        Assert-True ($plan.Text -notmatch 'Plan voor first-boot') 'en toont niet het plan van een eerste start'
        Assert-Equal 0 $environment.Events.Count 'het plan roept ook niets aan'
        Assert-Equal $before (Get-FirstBootTree -Path $environment.Root) 'ook het plan schrijft niets'

        Remove-Item -LiteralPath $marker
        $normal = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $normal.Exit ('zonder markering loopt de eerste start: ' + $normal.Text)
        Assert-True ($normal.Text -notmatch 'Slaapstand') 'geen slaapstand zonder markering'
        Assert-Equal 'success' (Read-FirstBootState -Environment $environment).result 'de eerste start is geslaagd'
        Assert-Equal 1 $environment.Clock.Disables 'de taak is uitgezet na het succes'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'Markering van de bouw-VM: wat Prepare-Capture.ps1 (fase Mark) schrijft, leest first-boot.ps1, ziet de probe en laat first-boot.ps1 slapen' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $state = Join-Path $environment.Root 'state'
        $lockdown = '{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[{"name":"remove-staging","changed":[],"unchanged":[],"absent":[],"skipped":[],"notes":[]}]}'
        [IO.File]::WriteAllText((Join-Path $state 'lockdown.json'), $lockdown)
        New-Item -ItemType Directory -Path (Join-Path $environment.Root 'logs') -Force | Out-Null
        $captureScript = Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1'
        # Alleen wat de machine aanraakt is nagemaakt; het schrijven en lezen van de markering zijn de echte haken van het script.
        $machine = @{
            Is64BitProcess         = { $true }
            IsElevated             = { $true }
            GetTask                = { param($Name) [pscustomobject]@{ State = 'Ready'; LastTaskResult = [int64] 0 } }
            RegistryKeyExists      = { param($Path) $false }
            GetRegistryValue       = { param($Key, $Name) $null }
            GetRegistrySubKeyNames = { param($Path) , @() }
            GetRegistryValueNames  = { param($Path) , @() }
        }
        $output = @(& $captureScript -Phase Mark -Apply -Root $environment.Root -Providers $machine | ForEach-Object { [string] $_ })
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $output[$output.Count - 1] ('de fase Mark slaagt: ' + ($output -join "`n"))
        $expectedPath = Join-Path $state 'build-vm.marker'
        Assert-True (Test-Path -LiteralPath $expectedPath -PathType Leaf) 'Prepare-Capture.ps1 schrijft de markering op state\build-vm.marker'
        Set-RiseRoot -Path $environment.Root
        Assert-Equal $expectedPath (Get-RisePath -Name BuildMarkerFile) 'dat is het pad dat RiseVm.psm1 leest'
        Assert-True (Test-RiseBuildMarker) 'Test-RiseBuildMarker ziet haar'

        # De probe ziet haar: alleen buildMarkerAbsent is onwaar.
        $good = New-RuntimeGoodProviders
        $good.BuildMarker = { Test-RiseBuildMarker }
        $readiness = Get-RiseReadiness -Providers $good
        Assert-True ($readiness.Checks['buildMarkerAbsent'] -eq $false) 'buildMarkerAbsent is onwaar zolang de markering er is'
        Assert-Equal 'build-marker-present' ($readiness.Reasons -join ',') 'met de reden build-marker-present'

        # first-boot.ps1 slaapt en schrijft niets.
        $setup = New-FirstBootProviders -Environment $environment
        $before = Get-FirstBootTree -Path $environment.Root
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode 0: ' + $result.Text)
        Assert-True ($result.Text -match '^Slaapstand: ') 'first-boot.ps1 slaapt'
        Assert-Equal 0 $environment.Events.Count 'en roept niets aan'
        Assert-Equal $before (Get-FirstBootTree -Path $environment.Root) 'en schrijft niets'

        # Zonder markering ziet de probe haar niet meer.
        Remove-Item -LiteralPath $expectedPath
        Assert-True (-not (Test-RiseBuildMarker)) 'zonder het bestand is er geen markering'
        Assert-True (Get-RiseReadiness -Providers $good).Ready 'de probe is dan weer in orde'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: de hele volgorde slaagt, in de goede volgorde, met pendingReboot en zonder te registreren of te herstarten' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'Eerste start geslaagd\. Pas na een herstart actief: appcontrol-allow,appcontrol-deny,applocker-service') 'melding met wat pas na de herstart actief is'

        $order = @('join', 'fetch', 'protect profile.json', 'stop WinRM', 'disable WinRM', 'stop seclogon', 'disable seclogon', 'apply-profile', 'applocker-proof', 'disable-task RISE First Boot')
        $previous = -1
        foreach ($name in $order) {
            $index = Get-EventIndex -Events $environment.Events -Name $name
            Assert-True ($index -gt $previous) ("volgorde: $name hoort na de vorige stap (index $index, vorige $previous)")
            $previous = $index
        }
        Assert-Equal 1 $environment.Clock.Fetches 'de metadata-service is een keer gelezen'
        Assert-True ((Get-EventIndex -Events $environment.Events -Name 'fetch') -lt (Get-EventIndex -Events $environment.Events -Name 'apply-profile')) 'het profiel is gelezen voordat de firewall dichtgaat'

        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'result'
        Assert-True ($null -eq $state.failure) 'geen fout'
        Assert-Equal 1 $state.attempts 'een poging'
        Assert-Equal 'exam-sample' $state.profileId 'profiel-id'
        Assert-Equal (Get-RiseFileSha256 -Path (Join-Path $environment.Root 'state\profile.json')) $state.profileSha256 'hash van profile.json'
        Assert-Equal 'entra-join,profile,services,apply-profile,applocker-proof,self-check' (@($state.steps | ForEach-Object { $_.name }) -join ',') 'stappen'
        Assert-True (@($state.steps | Where-Object { $_.status -ne 'success' }).Count -eq 0) 'alle stappen geslaagd'
        Assert-Equal 'applied' (@($state.steps | Where-Object { $_.name -eq 'applocker-proof' })[0]).code 'het bewijs van de omzetting van AppLocker: applied'
        Assert-Equal 'proven' $state.appLockerProof.result 'appLockerProof: proven'
        Assert-Equal 'applied|bestanden' ($state.appLockerProof.code + '|' + $state.appLockerProof.via) 'appLockerProof: code en via'
        Assert-True ($null -eq $state.appLockerProof.convertedTime -and @($state.appLockerProof.steps).Count -eq 0) 'appLockerProof: zonder tijd van omzetting uit de nepwereld en zonder herstelstappen'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\first-boot.json'))) -SchemaFile 'first-boot-state.schema.json').Count 'first-boot.json met appLockerProof volgens het schema'
        Assert-Equal 1 $environment.Clock.Proofs 'het bewijs is een keer gevraagd'
        Assert-True ($null -ne $environment.Seen.ProofSince -and ([datetime] $environment.Seen.ProofSince) -le $environment.Clock.Now -and ([datetime] $environment.Seen.ProofSince) -ge [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc')) 'het bewijs zoekt vanaf het begin van stap 4 (de eerste klokstand van die stap)'
        Assert-Equal 'pending-reboot' (@($state.steps | Where-Object { $_.name -eq 'self-check' })[0]).code 'de eigen controle meldt pending-reboot'
        $names = @($state.checks.PSObject.Properties | ForEach-Object { $_.Name }) | Sort-Object
        Assert-Equal 'appLockerAutoStart,appLockerRulesMatch,cipStaged,firewallDefaultBlock,firewallRulesMatch,machinePolicyStaged,nonAdminPolicyStaged,profileApplied,servicesDisabled,shellValidates,winrmClosed' ($names -join ',') 'de elf controles van de eigen controle'
        foreach ($property in $state.checks.PSObject.Properties) { Assert-True ($property.Value -eq $true) ('controle ' + $property.Name) }
        Assert-True ($state.pendingReboot -eq $true) 'pendingReboot'
        Assert-Equal 'appcontrol-allow,appcontrol-deny,applocker-service' (@($state.pending) -join ',') 'wat pas na de herstart actief is'
        Assert-Equal '2026-12-21T11:55:00Z' $state.bootTime 'de opstarttijd van de machine'

        $profileFile = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\profile.json'))
        Assert-Equal 'exam-sample' ($profileFile | ConvertFrom-Json).profileId 'state\profile.json bevat het profiel'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json')) 'het profiel is toegepast'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Root 'state\firewall-expected.json')) 'de verwachte firewallregels staan er'
        Assert-Equal 3 @(Get-ChildItem -LiteralPath $environment.CiActive -Filter '*.cip').Count 'de twee basisbeleiden en de aanvulling zijn gekopieerd voor de herstart'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Gpo 'Machine\Registry.pol')) 'beleid van de computer'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.GpoUsers 'S-1-5-32-545\User\Registry.pol')) 'beleid voor niet-beheerders'

        Assert-Equal 'Stopped/Disabled' ($setup.Services.States['winrm'].Status + '/' + $setup.Services.States['winrm'].StartType) 'WinRM uit'
        Assert-Equal 'Stopped/Disabled' ($setup.Services.States['seclogon'].Status + '/' + $setup.Services.States['seclogon'].StartType) 'Secondary Logon uit'
        Assert-Equal 1 $environment.Clock.Disables 'de taak is een keer uitgezet'

        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'
        Assert-True ($log -match 'pas na de herstart actief') 'het logboek noemt wat pas na de herstart actief is'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: verweesde profielen van het vastleggen worden bij de start opgeruimd, in het logboek gemeld en een fout daarin stopt de eerste start niet' -Action {
    $results = @(
        [pscustomobject]@{ Name = 'rise-sysprep'; Path = 'x'; Sid = 'S-1-5-21-1-2-3-1001'; Source = 'profile'; Result = 'removed'; Detail = '' },
        [pscustomobject]@{ Name = 'rise-lt-p1'; Path = 'y'; Sid = 'S-1-5-21-1-2-3-1002'; Source = 'profile'; Result = 'loaded'; Detail = 'het profiel is geladen' },
        [pscustomobject]@{ Name = 'rise-vast'; Path = 'z'; Sid = 'S-1-5-21-1-2-3-1003'; Source = 'folder'; Result = 'failed'; Detail = 'staat er nog' })

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $events = $environment.Events
        $setup.Providers['CaptureCleanup'] = { param($ApplyIt) [void] $events.Add('capture-cleanup ' + $ApplyIt); return , $results }.GetNewClosure()
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('de eerste start slaagt ook met profielen die blijven staan: ' + $result.Text)
        $cleanupIndex = Get-EventIndex -Events $environment.Events -Name 'capture-cleanup True'
        Assert-True ($cleanupIndex -ge 0) 'de opruiming is aangeroepen met -Apply'
        Assert-True ($cleanupIndex -lt (Get-EventIndex -Events $environment.Events -Name 'join')) 'de opruiming gebeurt voor het wachten op de Entra-join'
        Assert-Equal 1 @($environment.Events | Where-Object { $_ -like 'capture-cleanup*' }).Count 'een keer'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
        Assert-True ($log -match 'verweesd profiel van het vastleggen verwijderd: rise-sysprep') 'het logboek meldt wat is verwijderd'
        Assert-True ($log -match 'verweesd profiel van het vastleggen blijft staan: rise-lt-p1 \(loaded: het profiel is geladen\)') 'het logboek meldt een geladen profiel'
        Assert-True ($log -match 'verweesd profiel van het vastleggen blijft staan: rise-vast \(failed: staat er nog\)') 'het logboek meldt een mislukking met de reden'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'de staat is success'
        Assert-Equal 'entra-join,profile,services,apply-profile,applocker-proof,self-check' (@($state.steps | ForEach-Object { $_.name }) -join ',') 'de opruiming is geen stap in de staat'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['CaptureCleanup'] = { param($ApplyIt) throw 'WMI geweigerd' }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('een fout in de opruiming stopt de eerste start niet: ' + $result.Text)
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
        Assert-True ($log -match 'verweesde profielen van het vastleggen: opruimen niet gelukt: WMI geweigerd') 'het logboek meldt de fout'
        Assert-Equal 'success' (Read-FirstBootState -Environment $environment).result 'de staat is success'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('zonder verweesde profielen: ' + $result.Text)
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
        Assert-True ($log -match 'geen verweesde profielen van het vastleggen') 'het logboek meldt dat er niets stond'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: is alles al actief, dan is er geen herstart nodig' -Action {
    $environment = New-FirstBootEnvironment
    try {
        Set-EnvironmentEffective -Environment $environment
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'geslaagd'
        Assert-True ($state.pendingReboot -eq $false) 'geen pendingReboot'
        Assert-Equal 0 @($state.pending).Count 'niets in afwachting'
        Assert-Equal 'ok' (@($state.steps | Where-Object { $_.name -eq 'self-check' })[0]).code 'de eigen controle meldt ok'
        Assert-Equal '2026-12-21T11:55:00Z' $state.bootTime 'de opstarttijd staat er ook dan'
        Assert-True ($result.Text -notmatch 'Pas na een herstart') 'de melding zegt niets over een herstart'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: elk deel dat pas na de herstart actief wordt, staat apart in pending; een onleesbare staat telt als in afwachting' -Action {
    $cases = @(
        @{ Name = 'alleen applicatiecontrole van de toegestane lijst'; Expect = 'appcontrol-allow'; Setup = { param($e) $e.AppControl = New-RuntimeAppControlState -AllowActive $false } },
        @{ Name = 'alleen de verbodslijst'; Expect = 'appcontrol-deny'; Setup = { param($e) $e.AppControl = New-RuntimeAppControlState -DenyActive $false } },
        @{ Name = 'de aanvulling van het pakket'; Expect = 'appcontrol-allow'; Setup = { param($e) $e.AppControl = New-RuntimeAppControlState -PacksActive $false } },
        @{ Name = 'een basisbeleid in auditmodus'; Expect = 'appcontrol-deny'; Setup = { param($e) $e.AppControl = New-RuntimeAppControlState -DenyMode 'audit' } },
        @{ Name = 'Application Identity draait nog niet'; Expect = 'applocker-service'; Setup = { param($e) $e.AppLockerStatus = 'Stopped' } },
        @{ Name = 'het beleid van de computer is nog niet verwerkt'; Expect = 'group-policy'; Setup = { param($e) $e.GroupPolicyApplied = $false } }
    )
    foreach ($case in $cases) {
        $environment = New-FirstBootEnvironment
        try {
            Set-EnvironmentEffective -Environment $environment
            & $case.Setup $environment
            $setup = New-FirstBootProviders -Environment $environment
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 0 $result.Exit ($case.Name + ': ' + $result.Text)
            $state = Read-FirstBootState -Environment $environment
            Assert-Equal 'success' $state.result ($case.Name + ': geslaagd')
            Assert-True ($state.pendingReboot -eq $true) ($case.Name + ': pendingReboot')
            Assert-Equal $case.Expect (@($state.pending) -join ',') ($case.Name + ': pending')
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }

    $environment = New-FirstBootEnvironment
    try {
        Set-EnvironmentEffective -Environment $environment
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['AppControl'] = { param($Profile) throw 'CiTool ontbreekt' }
        $setup.Providers['BootTime'] = { throw 'cim stuk' }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('een onleesbare staat maakt de eerste start niet mislukt: ' + $result.Text)
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'appcontrol-allow,appcontrol-deny' (@($state.pending) -join ',') 'onleesbaar telt als in afwachting; de probe controleert het na de herstart'
        Assert-Equal '2026-12-21T12:00:00Z' $state.bootTime 'zonder opstarttijd telt het moment van de controle, zodat een herstart daarna altijd later is'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: een tweede keer na het succes doet niets meer' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $first = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $first.Exit 'eerste keer'
        $before = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\first-boot.json'))
        $environment.Events.Clear()
        $environment.Clock.Fetches = 0
        $environment.Clock.Applies = 0
        $second = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $second.Exit 'tweede keer'
        Assert-Equal 0 $environment.Clock.Fetches 'geen metadata-service'
        Assert-Equal 0 $environment.Clock.Applies 'geen apply-profile'
        Assert-Equal 0 @($environment.Events | Where-Object { $_ -like 'stop *' -or $_ -eq 'join' }).Count 'geen diensten en geen join'
        Assert-Equal $before ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\first-boot.json'))) 'de staat is gelijk gebleven'
        Assert-True ($second.Text -match 'al geslaagd') 'melding'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: wacht begrensd op de Entra-join en leest het profiel pas daarna' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $calls = $environment.Clock
        $setup.Providers['JoinTest'] = { $calls.JoinCalls++; [void] $environment.Events.Add('join'); ($calls.JoinCalls -ge 3) }.GetNewClosure()
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-Equal 3 $environment.Clock.JoinCalls 'drie keer gevraagd'
        Assert-Equal 2 $environment.Clock.Sleeps 'twee keer gewacht'
        Assert-True ((Get-EventIndex -Events $environment.Events -Name 'fetch') -gt 2) 'de metadata-service komt na de laatste join-controle'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment -Joined $false
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply -JoinTimeoutSeconds 60
        Assert-Equal 1 $result.Exit 'time-out: afsluitcode 1'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'failed' $state.result 'mislukt'
        Assert-Equal 'entra-join-timeout' $state.failure 'code'
        Assert-True ($state.pendingReboot -eq $false) 'een mislukte eerste start meldt geen pendingReboot'
        Assert-Equal 0 $environment.Clock.Fetches 'de metadata-service is niet gelezen zonder join'
        Assert-True ($environment.Clock.Sleeps -le 4) 'begrensd aantal keren wachten'
        Assert-Equal 0 $environment.Clock.Disables 'de taak blijft aan zodat de volgende start het opnieuw probeert'

        $setup = New-FirstBootProviders -Environment $environment -Joined $true
        $again = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $again.Exit ('hervatten slaagt: ' + $again.Text)
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'daarna geslaagd'
        Assert-Equal 2 $state.attempts 'tweede poging'
        Assert-Equal '2026-12-21T12:00:00Z' $state.startedTime 'de starttijd van de eerste poging blijft'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: heeft het profiel een tenantId, dan moet de tenant van de join gelijk zijn; anders wordt hij alleen gelogd' -Action {
    $tenantA = '00000000-0000-0000-0000-0000000000' + 'aa'
    $tenantB = '00000000-0000-0000-0000-0000000000' + 'bb'
    $withTenant = $sampleProfileJson | ConvertFrom-Json
    $withTenant | Add-Member -NotePropertyName 'tenantId' -NotePropertyValue $tenantA.ToUpperInvariant()
    $withTenantJson = $withTenant | ConvertTo-Json -Compress
    $withTenantData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($withTenantJson))

    # Zonder tenantId in het profiel: alleen melden.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment -Tenant $tenantB
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('zonder tenantId slaagt de eerste start: ' + $result.Text)
        $step = @((Read-FirstBootState -Environment $environment).steps | Where-Object { $_.name -eq 'entra-join' })[0]
        Assert-Equal 'joined' $step.code 'de join-stap blijft joined: de tenant is niet vergeleken'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
        Assert-True ($log.Contains('geen tenantId') -and $log.Contains($tenantB)) 'het logboek meldt de gevonden tenant'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Gelijk (hoofdletterongevoelig): ok.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment -UserData $withTenantData -Tenant $tenantA
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('dezelfde tenant: ' + $result.Text)
        $step = @((Read-FirstBootState -Environment $environment).steps | Where-Object { $_.name -eq 'entra-join' })[0]
        Assert-Equal 'tenant-ok' $step.code 'de join-stap meldt dat de tenant klopt'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Een andere tenant of een tenant die niet te lezen is: de eerste start mislukt, voordat er iets verandert.
    foreach ($case in @(@{ Name = 'andere tenant'; Tenant = $tenantB; Code = 'tenant-mismatch' }, @{ Name = 'tenant onleesbaar'; Tenant = ''; Code = 'tenant-unreadable' })) {
        $environment = New-FirstBootEnvironment
        try {
            $setup = New-FirstBootProviders -Environment $environment -UserData $withTenantData -Tenant $case.Tenant
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 1 $result.Exit ($case.Name + ': afsluitcode 1')
            $state = Read-FirstBootState -Environment $environment
            Assert-Equal $case.Code $state.failure ($case.Name + ': code')
            $step = @($state.steps | Where-Object { $_.name -eq 'entra-join' })[0]
            Assert-Equal 'failed' $step.status ($case.Name + ': de join-stap is mislukt')
            Assert-Equal 0 $environment.Clock.Applies ($case.Name + ': niets toegepast')
            Assert-Equal 0 @($environment.Events | Where-Object { $_ -like 'stop *' -or $_ -like 'disable *' }).Count ($case.Name + ': geen dienst aangeraakt')
            Assert-Equal 0 $environment.Clock.Disables ($case.Name + ': de taak blijft aan')
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }

    # Een tenantId dat geen GUID is, maakt het profiel ongeldig.
    $environment = New-FirstBootEnvironment
    try {
        $bad = $sampleProfileJson | ConvertFrom-Json
        $bad | Add-Member -NotePropertyName 'tenantId' -NotePropertyValue 'contoso.onmicrosoft.com'
        $badData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($bad | ConvertTo-Json -Compress)))
        $setup = New-FirstBootProviders -Environment $environment -UserData $badData
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'een tenantId zonder GUID'
        Assert-Equal 'profile-invalid' (Read-FirstBootState -Environment $environment).failure 'code'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: een ontbrekend of ongeldig profiel geeft een mislukte staat en de VM wordt nooit gereed' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['Fetcher'] = { param($Uri, $Seconds) [pscustomobject]@{ Status = 404; Body = '' } }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'geen profiel: afsluitcode 1'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'failed' $state.result 'mislukt'
        Assert-Equal 'profile-missing' $state.failure 'code'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\profile.json'))) 'er is geen profiel weggeschreven'
        Assert-Equal 0 @($environment.Events | Where-Object { $_ -like 'stop *' }).Count 'diensten zijn niet aangeraakt'
        Assert-Equal 0 $environment.Clock.Applies 'niets toegepast'
        Assert-Equal 0 $environment.Clock.Disables 'taak blijft aan'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $cases = @(
        @{ Name = 'buiten het plafond'; Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["evil.example.org"]}'; Code = 'profile-invalid' },
        @{ Name = 'met argumenten'; Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"arguments":["/c","calc"]}'; Code = 'profile-invalid' },
        @{ Name = 'startpagina buiten de websites'; Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}'; Code = 'profile-invalid' },
        @{ Name = 'geen JSON'; Json = 'dit is geen json'; Code = 'profile-not-json' }
    )
    foreach ($case in $cases) {
        $environment = New-FirstBootEnvironment
        try {
            $userData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($case.Json))
            $setup = New-FirstBootProviders -Environment $environment -UserData $userData
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 1 $result.Exit ($case.Name + ': afsluitcode 1')
            $state = Read-FirstBootState -Environment $environment
            Assert-Equal $case.Code $state.failure ($case.Name + ': code')
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\profile.json'))) ($case.Name + ': niets weggeschreven')
            Assert-Equal 0 $environment.Clock.Applies ($case.Name + ': niets toegepast')
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }

    $environment = New-FirstBootEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root 'policy\ceiling.json')
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'zonder plafond: afsluitcode 1'
        Assert-Equal 'ceiling-missing' (Read-FirstBootState -Environment $environment).failure 'zonder plafond kan het profiel niet worden gecontroleerd'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: hervatten na een fout leest het vastgelegde profiel niet opnieuw' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $failingApply = { param($ApplyRoot, $ApplyLibPath) return 1 }
        $setup.Providers['ApplyProfile'] = $failingApply
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'apply-profile mislukt'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'apply-profile-failed' $state.failure 'code'
        Assert-Equal 'failed' $state.result 'mislukt'
        Assert-Equal 1 $environment.Clock.Fetches 'een keer gelezen'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Root 'state\profile.json')) 'profiel is vastgelegd'
        Assert-Equal 0 $environment.Clock.Disables 'taak blijft aan'

        $setup2 = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup2.Providers -Apply
        Assert-Equal 0 $result.Exit ('hervatten slaagt: ' + $result.Text)
        Assert-Equal 1 $environment.Clock.Fetches 'de metadata-service is niet opnieuw gelezen'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'geslaagd'
        Assert-Equal 2 $state.attempts 'tweede poging'
        $profileStep = @($state.steps | Where-Object { $_.name -eq 'profile' })[0]
        Assert-Equal 'reused' $profileStep.code 'profiel hergebruikt'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: het AppLocker-bewijs (stap 4b) blijft uit na de ladder: de eerste start slaagt met pending-after-restart (de kanarie en de registratiepoort beslissen); alleen een service die niet start, mislukt de eerste start' -Action {
    # Niet bewezen is geen fout van de eerste start: appLockerProof pending-after-restart, de stap overgeslagen, de eigen controle gedraaid, pendingReboot met applocker-proof en de taak uitgezet.
    $pendingCases = @(
        @{ Code = 'applocker-conversion-failed'; Expected = 'applocker-conversion-failed' },
        @{ Code = 'Dit Is Geen Code'; Expected = 'applocker-proof-error' }
    )
    foreach ($case in $pendingCases) {
        $environment = New-FirstBootEnvironment
        try {
            $setup = New-FirstBootProviders -Environment $environment
            $proofCode = [string] $case.Code
            $setup.Providers['AppLockerProof'] = { param($ProofSince) $environment.Clock.Proofs++; [pscustomobject]@{ Ok = $false; Code = $proofCode; Via = ''; Seconds = 255; Time = $null; Steps = @([pscustomobject]@{ Step = 'gpupdate'; Ok = $true; Detail = 'afsluitcode 0'; After = 31.4 }, [pscustomobject]@{ Step = 'service-restart'; Ok = $false; Detail = 'NIET uitgevoerd: pid 1960 gelijk; sc stop 1051'; After = 75.2 }) } }.GetNewClosure()
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 0 $result.Exit ('de eerste start slaagt bij ' + $case.Code + ': ' + $result.Text)
            $state = Read-FirstBootState -Environment $environment
            Assert-Equal 'success' $state.result 'result success'
            Assert-Equal 'entra-join,profile,services,apply-profile,applocker-proof,self-check' (@($state.steps | ForEach-Object { $_.name }) -join ',') 'ook de eigen controle is gedraaid'
            $step = @($state.steps | Where-Object { $_.name -eq 'applocker-proof' })[0]
            Assert-Equal 'skipped|pending-after-restart' ($step.status + '|' + $step.code) 'de stap is overgeslagen met de code pending-after-restart'
            Assert-True ($state.pendingReboot -eq $true) 'pendingReboot'
            Assert-True (@($state.pending) -contains 'applocker-proof') 'pending noemt applocker-proof'
            Assert-Equal 'pending-after-restart' $state.appLockerProof.result 'appLockerProof: pending-after-restart'
            Assert-Equal $case.Expected $state.appLockerProof.code ('appLockerProof: de code ' + $case.Expected)
            Assert-Equal 'gpupdate,service-restart' (@($state.appLockerProof.steps | ForEach-Object { $_.step }) -join ',') 'appLockerProof: de herstelstappen'
            Assert-True ($state.appLockerProof.steps[1].ok -eq $false -and $state.appLockerProof.steps[1].detail.StartsWith('NIET uitgevoerd')) 'appLockerProof: een herstart die niet gebeurde staat als niet uitgevoerd'
            Assert-Equal 31 $state.appLockerProof.steps[0].after 'appLockerProof: de tijd van de stap in seconden'
            Assert-Equal 255 $state.appLockerProof.seconds 'appLockerProof: de duur'
            Assert-True ($null -eq $state.appLockerProof.convertedTime) 'appLockerProof: geen tijd van omzetting zonder bewijs'
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\first-boot.json'))) -SchemaFile 'first-boot-state.schema.json').Count 'first-boot.json volgens het schema'
            Assert-Equal 1 $environment.Clock.Disables 'de taak is uitgezet: de eerste start is geslaagd'
            Assert-True ($result.Text -match 'appLockerProof pending-after-restart') 'de uitvoer zegt dat het bewijs nog moet komen'
            $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))
            Assert-True ($log -match '\[WARN\] .*AppLocker-omzetting niet bewezen \(' + [regex]::Escape($case.Expected) + '\)') 'het logboek noemt het als WARN'
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }

    # Een service die niet te starten is, blijft fataal.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['AppLockerProof'] = { param($ProofSince) $environment.Clock.Proofs++; [pscustomobject]@{ Ok = $false; Code = 'applocker-service-failed'; Via = ''; Seconds = 200; Steps = @([pscustomobject]@{ Step = 'start-service'; Ok = $false; Detail = 'sc start 1058; dienst Stopped'; After = 3 }) } }.GetNewClosure()
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'de eerste start mislukt als de service niet start'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'failed' $state.result 'result failed'
        Assert-Equal 'applocker-service-failed' $state.failure 'de reden'
        Assert-Equal 'entra-join,profile,services,apply-profile,applocker-proof' (@($state.steps | ForEach-Object { $_.name }) -join ',') 'de eigen controle is niet gedraaid'
        $step = @($state.steps | Where-Object { $_.name -eq 'applocker-proof' })[0]
        Assert-Equal 'failed|applocker-service-failed' ($step.status + '|' + $step.code) 'de stap is mislukt met de code'
        Assert-Equal 'pending-after-restart' $state.appLockerProof.result 'het record van het bewijs staat ook bij een mislukte eerste start'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\first-boot.json'))) -SchemaFile 'first-boot-state.schema.json').Count 'first-boot.json volgens het schema'
        Assert-Equal 0 $environment.Clock.Disables 'de taak blijft aan: een volgende start probeert het opnieuw'
        Assert-True ($result.Text -match 'stap applocker-proof: applocker-service-failed') 'de uitvoer noemt stap en code'
        Assert-True (([IO.File]::ReadAllText((Join-Path $environment.Root 'logs\first-boot.log'))) -match 'AppLocker-bewijs mislukt') 'het logboek noemt het'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Een haak die een fout gooit, is applocker-proof-error: geen uitzondering, de eerste start slaagt met pending-after-restart.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['AppLockerProof'] = { param($ProofSince) throw 'logboek vergrendeld' }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit 'afsluitcode 0'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'applocker-proof-error' $state.appLockerProof.code 'de reden staat in het record'
        Assert-Equal 'pending-after-restart' $state.appLockerProof.result 'pending-after-restart'
        Assert-True ($result.Text -notmatch 'logboek vergrendeld') 'de tekst van de fout staat niet in de uitvoer'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: een herstelstap van het AppLocker-bewijs staat als code van de stap, en een tweede poging na een overgeslagen apply-profile zoekt vanaf het moment waarop het beleid is gezet, anders vanaf de opstart van Windows' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['AppLockerProof'] = { param($ProofSince) $environment.Clock.Proofs++; $environment.Seen.ProofSince = $ProofSince; [pscustomobject]@{ Ok = $true; Code = 'repaired-converter-task'; Via = 'bestanden'; Seconds = 90; Steps = @([pscustomobject]@{ Step = 'converter-task'; Ok = $true; Detail = 'x'; After = 30 }) } }.GetNewClosure()
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('de eerste start slaagt na een herstelstap: ' + $result.Text)
        $step = @((Read-FirstBootState -Environment $environment).steps | Where-Object { $_.name -eq 'applocker-proof' })[0]
        Assert-Equal 'success|repaired-converter-task' ($step.status + '|' + $step.code) 'de stap meldt welk herstel hielp'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Strandt de eerste poging op de eigen controle en slaagt de tweede zonder apply-profile (al toegepast), dan telt het bewijs vanaf het moment waarop het beleid is gezet (de omzetting kan in de eerste poging zijn gebeurd, ook voor een
    # herstart), en als dat niet bekend is vanaf de opstart van Windows.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $good = $setup.Providers['FirewallRules']
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        Assert-Equal 1 $environment.Clock.Proofs 'de eerste poging vroeg het bewijs'
        $setup.Providers['FirewallRules'] = $good
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('tweede poging: ' + $result.Text)
        Assert-Equal 1 $environment.Clock.Applies 'apply-profile is niet opnieuw gedraaid'
        Assert-Equal 2 $environment.Clock.Proofs 'het bewijs is opnieuw gevraagd'
        Assert-Equal $environment.Clock.Boot ([datetime] $environment.Seen.ProofSince) 'het moment van zetten is onbekend: vanaf de opstart van Windows'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Is het moment van zetten bekend (de wijzigingstijd van state\applocker.sha256 min de speling), dan telt het bewijs vanaf dat moment en niet vanaf de opstart: de omzetting kan voor de herstart zijn gebeurd.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $good = $setup.Providers['FirewallRules']
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        $setSince = [datetime]::SpecifyKind([datetime] '2026-12-21T11:40:00', 'Utc')
        $setup.Providers['AppLockerSetSince'] = { $setSince }.GetNewClosure()
        $setup.Providers['FirewallRules'] = $good
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('tweede poging: ' + $result.Text)
        Assert-Equal 1 $environment.Clock.Applies 'apply-profile is niet opnieuw gedraaid'
        Assert-Equal $setSince ([datetime] $environment.Seen.ProofSince) 'het bewijs telt vanaf het moment waarop het beleid is gezet, ruim voor de opstart van Windows'
        Assert-True ([datetime] $environment.Seen.ProofSince -lt $environment.Clock.Boot) 'dat is eerder dan de opstart'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Een haak die niet antwoordt: de opstart van Windows, geen fout.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $good = $setup.Providers['FirewallRules']
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        $setup.Providers['AppLockerSetSince'] = { throw 'state niet te lezen' }
        $setup.Providers['FirewallRules'] = $good
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('tweede poging: ' + $result.Text)
        Assert-Equal $environment.Clock.Boot ([datetime] $environment.Seen.ProofSince) 'zonder antwoord: vanaf de opstart van Windows'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: de eigen controle eist dat de RISE-shell het profiel aanneemt (shellValidates)' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['ShellValidation'] = { [pscustomobject]@{ ExitCode = 1; Output = 'FOUT: onbekend veld'; TimedOut = $false } }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'de eigen controle mislukt'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'self-check-failed' $state.failure 'de reden'
        Assert-True ($state.checks.shellValidates -eq $false) 'shellValidates is onwaar'
        Assert-True ($state.checks.winrmClosed -eq $true) 'de rest klopt'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: de afsluitcode van apply-profile (21 tot en met 25, de firewall) wordt de reden in de staat; een andere afsluitcode blijft apply-profile-failed' -Action {
    $cases = @(
        @{ Exit = 21; Code = 'firewall-agent-unreachable' },
        @{ Exit = 22; Code = 'firewall-dns-unreachable' },
        @{ Exit = 23; Code = 'firewall-apply-failed' },
        @{ Exit = 24; Code = 'firewall-rollback-failed' },
        @{ Exit = 25; Code = 'firewall-keyword-empty' },
        @{ Exit = 1; Code = 'apply-profile-failed' },
        @{ Exit = 99; Code = 'apply-profile-failed' }
    )
    foreach ($case in $cases) {
        $environment = New-FirstBootEnvironment
        try {
            $setup = New-FirstBootProviders -Environment $environment
            $exit = [int] $case.Exit
            $setup.Providers['ApplyProfile'] = { param($ApplyRoot, $ApplyLibPath) return $exit }.GetNewClosure()
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 1 $result.Exit ('first-boot mislukt bij afsluitcode ' + $exit)
            $state = Read-FirstBootState -Environment $environment
            Assert-Equal $case.Code $state.failure ('de reden bij afsluitcode ' + $exit)
            Assert-Equal 'failed' $state.result 'mislukt'
            Assert-Equal 0 $environment.Clock.Disables ('de taak blijft aan: de VM blijft bereikbaar voor een nieuwe poging (' + $exit + ')')
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }
}

Invoke-ImageTest -Name 'first-boot: een profiel dat al is toegepast wordt alleen overgeslagen als de eigen controle nu slaagt, anders opnieuw toegepast' -Action {
    # Een eerste poging die op de eigen controle strandt (de firewall heeft een extra regel), en een tweede poging waarin
    # dat is hersteld: de controle slaagt, dus de stap wordt overgeslagen.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $good = $setup.Providers['FirewallRules']
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'de eerste poging strandt op de eigen controle'
        Assert-Equal 1 $environment.Clock.Applies 'het profiel is een keer toegepast'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json')) 'en als toegepast vastgelegd'

        $setup.Providers['FirewallRules'] = $good
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('tweede poging: ' + $result.Text)
        Assert-Equal 1 $environment.Clock.Applies 'de eigen controle slaagt: het profiel wordt niet opnieuw toegepast'
        $step = @((Read-FirstBootState -Environment $environment).steps | Where-Object { $_.name -eq 'apply-profile' })[0]
        Assert-Equal 'skipped|already-applied' ($step.status + '|' + $step.code) 'de stap is overgeslagen'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Blijft de eigen controle mislukken, dan wordt het profiel opnieuw toegepast en is de fout daarna definitief.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        Assert-Equal 1 $environment.Clock.Applies 'eerste poging'
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'de controle mislukt nog steeds'
        Assert-Equal 2 $environment.Clock.Applies 'het profiel is opnieuw toegepast'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'self-check-failed' $state.failure 'een duidelijke definitieve fout'
        $step = @($state.steps | Where-Object { $_.name -eq 'apply-profile' })[0]
        Assert-Equal 'success|reapplied' ($step.status + '|' + $step.code) 'de stap meldt dat het opnieuw is toegepast'
        Assert-True ($state.checks.firewallRulesMatch -eq $false) 'de afwijkende controle staat in de staat'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Herstelt het opnieuw toepassen wat mis was, dan slaagt de eerste start. Het bewijs van AppLocker telt dan vanaf het moment waarop het beleid de eerste keer is gezet (hetzelfde profiel, hetzelfde beleid), niet vanaf het begin van de tweede poging.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $clock = $environment.Clock
        $seen = $environment.Seen
        $setup.Providers['FirewallRules'] = {
            if ($clock.Applies -lt 2) { return , @('ingebouwde-regel') }
            $plan = $seen.Plans[$seen.Plans.Count - 1]
            return , @($plan | Where-Object { $_.Operation -ceq 'CreateRule' } | ForEach-Object { $_.Name })
        }.GetNewClosure()
        $earlierSet = [datetime]::SpecifyKind([datetime] '2026-12-21T11:30:00', 'Utc')
        $setup.Providers['AppLockerSetSince'] = { $earlierSet }.GetNewClosure()
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('na het opnieuw toepassen klopt alles: ' + $result.Text)
        Assert-Equal 2 $environment.Clock.Applies 'opnieuw toegepast'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'success' $state.result 'geslaagd'
        $step = @($state.steps | Where-Object { $_.name -eq 'apply-profile' })[0]
        Assert-Equal 'reapplied' $step.code 'de stap meldt reapplied'
        Assert-Equal $earlierSet ([datetime] $environment.Seen.ProofSince) 'het bewijs telt vanaf het moment waarop het beleid de eerste keer is gezet'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Zonder dat moment (geen state\applocker.sha256) telt het begin van de stap bij opnieuw toepassen, zoals voorheen.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $clock = $environment.Clock
        $seen = $environment.Seen
        $setup.Providers['FirewallRules'] = {
            if ($clock.Applies -lt 2) { return , @('ingebouwde-regel') }
            $plan = $seen.Plans[$seen.Plans.Count - 1]
            return , @($plan | Where-Object { $_.Operation -ceq 'CreateRule' } | ForEach-Object { $_.Name })
        }.GetNewClosure()
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        $secondStart = $environment.Clock.Now
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 0 $result.Exit ('na het opnieuw toepassen klopt alles: ' + $result.Text)
        Assert-True ([datetime] $environment.Seen.ProofSince -ge $secondStart) 'zonder moment van zetten: vanaf het begin van stap 4 van deze poging'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    # Een ander profiel dan het toegepaste: apply-profile.ps1 weigert, dus de eerste start mislukt.
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['FirewallRules'] = { , @('ingebouwde-regel') }
        [void] (Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply)
        $other = '{"schemaVersion":1,"profileId":"ander","packs":[],"apps":[],"sites":["docs.example.nl"]}'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'state\profile.json'), $other)
        $state = Read-FirstBootState -Environment $environment
        $otherUserData = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($other))
        $setup2 = New-FirstBootProviders -Environment $environment -UserData $otherUserData
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup2.Providers -Apply
        Assert-Equal 1 $result.Exit 'een ander profiel op dezelfde VM'
        Assert-Equal 'apply-profile-failed' (Read-FirstBootState -Environment $environment).failure 'apply-profile weigert het'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: een dienst die niet uit wil, luisterende WinRM-poorten en te veel pogingen stoppen de eerste start' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $stubborn = @{
            Get     = { param($ServiceName) [pscustomobject]@{ Name = $ServiceName; Exists = $true; Status = 'Running'; StartType = 'Automatic' } }
            Stop    = { param($ServiceName) }
            Disable = { param($ServiceName) }
        }
        $setup.Providers['Service'] = $stubborn
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'dienst blijft draaien'
        Assert-Equal 'service-winrm' (Read-FirstBootState -Environment $environment).failure 'code'
        Assert-Equal 0 $environment.Clock.Applies 'apply-profile is niet aangeroepen'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['Listeners'] = { , @(135, 5985) }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'poort 5985 luistert'
        Assert-Equal 'winrm-listening' (Read-FirstBootState -Environment $environment).failure 'code'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $existing = '{"schemaVersion":1,"result":"failed","attempts":5,"startedTime":"2026-12-21T11:00:00Z","finishedTime":"2026-12-21T11:30:00Z","profileId":null,"profileSha256":null,"failure":"entra-join-timeout","steps":[],"checks":{}}'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'state\first-boot.json'), $existing)
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply -MaxAttempts 5
        Assert-Equal 1 $result.Exit 'te veel pogingen'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'attempts-exhausted' $state.failure 'code'
        Assert-Equal 6 $state.attempts 'poging zes'
        Assert-Equal 0 $environment.Clock.JoinCalls 'er is niets meer geprobeerd'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: de eigen controle meldt een afwijking en dan is de eerste start mislukt' -Action {
    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['FirewallProfiles'] = { , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Allow' },
                [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultOutboundAction = 'Block' },
                [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultOutboundAction = 'Block' }) }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'firewall niet standaard dicht'
        $state = Read-FirstBootState -Environment $environment
        Assert-Equal 'self-check-failed' $state.failure 'code'
        Assert-True ($state.checks.firewallDefaultBlock -eq $false) 'de afwijkende controle staat in de staat'
        Assert-True ($state.checks.winrmClosed -eq $true) 'de goede controles ook'
        Assert-True ($state.pendingReboot -eq $false) 'geen pendingReboot bij een mislukte eigen controle'
        Assert-Equal 0 $environment.Clock.Disables 'de taak blijft aan'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['FirewallRules'] = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1', 'ingebouwde-regel') }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'een extra regel'
        Assert-True ((Read-FirstBootState -Environment $environment).checks.firewallRulesMatch -eq $false) 'firewallRulesMatch onwaar'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $environment.AppLockerStartType = 'Manual'
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'Application Identity staat niet op automatisch: hij start na de herstart niet'
        Assert-True ((Read-FirstBootState -Environment $environment).checks.appLockerAutoStart -eq $false) 'appLockerAutoStart onwaar'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $setup = New-FirstBootProviders -Environment $environment
        $setup.Providers['AppLockerHash'] = { 'f' * 64 }
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'het effectieve AppLocker-beleid wijkt af van wat is vastgelegd'
        Assert-True ((Read-FirstBootState -Environment $environment).checks.appLockerRulesMatch -eq $false) 'appLockerRulesMatch onwaar'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $environment = New-FirstBootEnvironment
    try {
        $environment.ApplyActive = Join-Path $environment.Workspace 'ergens-anders'
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'de beleidsbestanden staan niet waar de eerste start ze verwacht'
        Assert-True ((Read-FirstBootState -Environment $environment).checks.cipStaged -eq $false) 'cipStaged onwaar'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }

    $layerChecks = @{ Machine = 'machinePolicyStaged'; NonAdmin = 'nonAdminPolicyStaged' }
    foreach ($layer in 'Machine', 'NonAdmin') {
        $environment = New-FirstBootEnvironment
        try {
            $setup = New-FirstBootProviders -Environment $environment
            $gpo = $environment.Gpo
            $gpoUsers = $environment.GpoUsers
            $root = $environment.Root
            $setup.Providers['PolicyFiles'] = {
                param($Profile)
                $files = Get-RisePolicyFiles -Profile $Profile -PolicyRoot (Join-Path $root 'policy') -GroupPolicyRoot $gpo -GroupPolicyUsersRoot $gpoUsers
                if ($layer -eq 'Machine') { $files.MachineActual = $null } else { $files.NonAdminActual = $null }
                return $files
            }.GetNewClosure()
            $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
            Assert-Equal 1 $result.Exit ("laag $layer ontbreekt")
            $checks = (Read-FirstBootState -Environment $environment).checks
            Assert-True ($checks.($layerChecks[$layer]) -eq $false) "de controle van laag $layer is onwaar"
            $other = @($layerChecks.Values | Where-Object { $_ -ne $layerChecks[$layer] })[0]
            Assert-True ($checks.$other -eq $true) 'de controle van de andere laag blijft waar'
        }
        finally {
            Remove-FirstBootEnvironment -Environment $environment
        }
    }
}

Invoke-ImageTest -Name 'first-boot: zonder de twee beleidsmodules mislukt de eerste start met een duidelijke code' -Action {
    $environment = New-FirstBootEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Lib 'RisePolicy.psm1')
        $setup = New-FirstBootProviders -Environment $environment
        $result = Invoke-FirstBoot -Environment $environment -Providers $setup.Providers -Apply
        Assert-Equal 1 $result.Exit 'module ontbreekt'
        Assert-Equal 'modules-missing' (Read-FirstBootState -Environment $environment).failure 'code'
        Assert-Equal 0 $environment.Clock.Fetches 'niets gelezen'
    }
    finally {
        Remove-FirstBootEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'first-boot: de code registreert de host niet en herstart de machine niet' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($firstBootScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count 'syntaxis'
    $forbidden = '(?i)restart|shutdown|stop-computer|msiexec|register-host|REGISTRATIONTOKEN|Start-Process'
    $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    foreach ($command in $commands) {
        $name = $command.GetCommandName()
        if ($name) { Assert-True ($name -notmatch $forbidden) "first-boot.ps1 roept $name niet aan" }
    }
    $strings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))
    foreach ($string in $strings) {
        Assert-True ($string.Value -notmatch '(?i)restart-computer|shutdown\.exe|msiexec|REGISTRATIONTOKEN') ("tekst in de code wijst op herstarten of registreren: " + $string.Value)
    }
}

Invoke-ImageTest -Name 'Install-FirstBootTask: plan toont de taak, -Apply registreert hem' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $registered = New-Object System.Collections.Generic.List[string]
        $registrar = { param($Name, $TaskXml) [void] $registered.Add($Name + '|' + $TaskXml.Length) }.GetNewClosure()

        $plan = @(& $installScript -LibPath $lib -Providers @{ Register = $registrar })
        Assert-Equal 0 $LASTEXITCODE 'plan: afsluitcode 0'
        $planText = $plan -join "`n"
        Assert-Equal 0 $registered.Count 'plan registreert niets'
        Assert-True ($planText -match 'Plan \(er wordt niets gewijzigd\)') 'het is een plan'
        foreach ($needle in 'S-1-5-18', 'HighestAvailable', 'BootTrigger', 'RestartOnFailure', 'first-boot.ps1', '<Count>3</Count>') {
            Assert-True ($planText.Contains($needle)) "plan toont $needle"
        }

        $applied = @(& $installScript -LibPath $lib -Apply -Providers @{ Register = $registrar })
        Assert-Equal 0 $LASTEXITCODE '-Apply: afsluitcode 0'
        Assert-Equal 1 $registered.Count 'een registratie'
        Assert-True ($registered[0] -like 'RISE First Boot|*') 'taaknaam'
        Assert-True (($applied -join ' ') -match 'geregistreerd') 'melding'

        $failing = { param($Name, $TaskXml) throw 'geen toegang' }
        $failed = @(& $installScript -LibPath $lib -Apply -Providers @{ Register = $failing })
        Assert-Equal 1 $LASTEXITCODE 'fout bij registreren: afsluitcode 1'
        Assert-True (($failed -join ' ') -match 'Taak niet geregistreerd') 'foutmelding'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
