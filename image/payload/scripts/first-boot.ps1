# first-boot.ps1 - de eerste start van een VM uit het examenimage (op de VM: C:\RISE\bin\first-boot.ps1).
# Volgorde (zie image/README.md):
#   0. verweesde profielen van het vastleggen opruimen (rise-* onder Users van een lokaal account dat niet meer bestaat; geen stap in
#      de staat, een fout stopt niets: de probe meldt het met captureLeftoverProfile)
#   1. wachten op de Entra-join
#   2. het profiel uit de userData lezen, tegen het plafond controleren en wegschrijven (state\profile.json);
#      heeft het profiel een tenantId, dan moet de tenant van de join daaraan gelijk zijn
#   3. WinRM en Secondary Logon uitzetten
#   4. apply-profile.ps1 aanroepen
#   4b. het bewijs dat AppLocker het beleid heeft omgezet (de omgezette bestanden in System32\AppLocker, nieuwer dan het begin van stap 4; een 8001 telt niet), met de herstelladder; blijft het uit, dan slaagt de eerste start
#       toch met pendingReboot en appLockerProof pending-after-restart (de kanarie bij het opstarten en de registratiepoort bewijzen het na de herstart); alleen een service die niet te starten is, mislukt de eerste start
#   5. controleren wat meteen actief is en of de rest klaarstaat voor de herstart (ook: de RISE-shell neemt het profiel aan)
#   6. de staat wegschrijven (state\first-boot.json), met pendingReboot en de opstarttijd
# Het script registreert de host niet en herstart de machine niet: de engine roept register-host.ps1 aan
# en herstart de VM na het succes van die extensie. Wat pas na de herstart actief wordt (applicatiecontrole,
# de service Application Identity, het beleid van de computer), staat als pendingReboot in de staat; de probe zegt
# dan pas ready als de machine daarna is herstart.
# Bestaat de markering van de bouw-VM (state\build-vm.marker), dan doet het script niets en schrijft het niets: zie Invoke-FirstBoot.
# Zonder -Apply is dit een plan: het script leest de huidige stand en schrijft op wat het zou doen.
# Het is herhaalbaar: een tweede keer na een geslaagde eerste start doet niets, en na een fout gaat het
# verder zonder de metadata-service opnieuw te lezen als het profiel al is vastgelegd.
[CmdletBinding()]
param(
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [switch] $Apply,
    [int] $JoinTimeoutSeconds = 1200,
    [int] $JoinPollSeconds = 15,
    [int] $MaxAttempts = 5,
    [string] $GroupPolicyRoot,
    [string] $GroupPolicyUsersRoot,
    [string] $ShellPath,
    [string] $CiPolicyActivePath,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De taak start dit script met de call-operator (New-RiseScriptCommandLine), niet met -File: onder een gehandhaafd beleid weigert -File een script dat in een andere taalmodus is gedefinieerd (README, 'Een script van de VM
# starten'). Onder -File (een mens op een VM zonder beleid) vult Windows PowerShell 5.1 in een script met [CmdletBinding()] $PSScriptRoot pas in het scriptlichaam en nog niet in de standaardwaarden van param()
# (PowerShell/PowerShell #4688): een standaardwaarde met $PSScriptRoot in param() faalt dan met 'Cannot bind argument to parameter Path because it is an
# empty string', voor er een logboek of een staat is. Daarom staat de standaardwaarde hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
$script:ModulesMissing = $false
foreach ($moduleName in 'RisePolicy', 'RiseAppControl') {
    try {
        Import-Module -Name (Join-Path $LibPath ($moduleName + '.psm1')) -Force -Global -DisableNameChecking -ErrorAction Stop
    }
    catch {
        $script:ModulesMissing = $true
    }
}
Set-RiseRoot -Path $Root

$script:Lines = New-Object System.Collections.Generic.List[string]

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text $Text -MaxLength 400))
}

function Get-Provider {
    param([string] $Name, [scriptblock] $Default)
    if ($null -ne $Providers -and $Providers.ContainsKey($Name) -and $null -ne $Providers[$Name]) { return $Providers[$Name] }
    return $Default
}

function Get-ErrorCode {
    param([string] $Message, [string] $Fallback)
    if (Test-RiseMatch $Message '\A[a-z0-9-]{1,48}\z') { return $Message }
    return $Fallback
}

function Stop-WithFailure {
    param($State, [string] $Step, [string] $Code)
    Set-RiseFirstBootStep -State $State -Name $Step -Status failed -Code $Code
    Complete-RiseFirstBootState -State $State -Result failed -Failure $Code
    Save-RiseFirstBootState -State $State
    Write-RiseLog -Message ('eerste start mislukt: stap ' + $Step + ', code ' + $Code) -Level ERROR
    Add-Line ('FOUT: stap ' + $Step + ': ' + $Code)
    return 1
}

# De providers van de probe, aangevuld met wat de tests meegeven (dezelfde namen).
function Get-ReadinessProviders {
    $merged = New-RiseDefaultProviders -ShellPath $ShellPath
    $policyRoot = Get-RisePath -Name Policy
    $groupPolicyRoot = $GroupPolicyRoot
    $groupPolicyUsersRoot = $GroupPolicyUsersRoot
    $merged['PolicyFiles'] = {
        param($Profile)
        Get-RisePolicyFiles -Profile $Profile -PolicyRoot $policyRoot -GroupPolicyRoot $groupPolicyRoot -GroupPolicyUsersRoot $groupPolicyUsersRoot
    }.GetNewClosure()
    if ($null -ne $Providers) {
        foreach ($name in @($merged.Keys)) {
            if ($Providers.ContainsKey($name) -and $null -ne $Providers[$name]) { $merged[$name] = $Providers[$name] }
        }
    }
    return $merged
}

function Get-Fact {
    param($ReadinessProviders, [string] $Name, [hashtable] $Errors, [object[]] $Arguments = @())
    return (Invoke-RiseProvider -Providers $ReadinessProviders -Name $Name -Errors $Errors -Arguments $Arguments)
}

# De provider van de opruiming van verweesde profielen: een scriptblock met een parameter die zegt of er echt iets verandert (true) of
# dat het een plan is (false). De tests vervangen hem met Providers['CaptureCleanup'].
function Get-CaptureCleanupProvider {
    return (Get-Provider 'CaptureCleanup' { param($ApplyIt) if ($ApplyIt) { Remove-RiseCaptureLeftoverProfile -Apply } else { Remove-RiseCaptureLeftoverProfile } })
}

# Het profiel van het tijdelijke account waarmee het image is vastgelegd (Prepare-Capture.ps1) blijft als losse map in het image staan.
# Hier bestaat het account niet meer en staat er niets geladen: verwijder zulke verweesde profielen (alleen rise-* onder Users van een
# lokaal account dat niet meer bestaat). Een fout hierin stopt de eerste start niet: de probe (captureLeftoverProfile) meldt wat blijft staan.
function Invoke-CaptureLeftoverCleanup {
    try {
        $results = & (Get-CaptureCleanupProvider) $true
        $count = 0
        foreach ($result in @($results)) {
            if ($null -eq $result) { continue }
            $count++
            $name = [string] (Get-RisePropertyValue $result 'Name')
            $outcome = [string] (Get-RisePropertyValue $result 'Result')
            $detail = [string] (Get-RisePropertyValue $result 'Detail')
            if ($outcome -ceq 'removed') {
                Write-RiseLog -Message ('verweesd profiel van het vastleggen verwijderd: ' + $name)
            }
            else {
                Write-RiseLog -Message ('verweesd profiel van het vastleggen blijft staan: ' + $name + ' (' + $outcome + $(if ($detail) { ': ' + $detail } else { '' }) + ')') -Level WARN
            }
        }
        if ($count -eq 0) { Write-RiseLog -Message 'geen verweesde profielen van het vastleggen' }
    }
    catch {
        Write-RiseLog -Message ('verweesde profielen van het vastleggen: opruimen niet gelukt: ' + $_.Exception.Message) -Level WARN
    }
}

# Stap 5: wat nu al werkt, wat klaarstaat voor de herstart en wat pas na de herstart actief wordt.
# Checks zijn de dingen die nu moeten kloppen; elke onwaar is een fout. Pending noemt wat pas na de herstart actief is:
# de beleidsbestanden van applicatiecontrole, de service Application Identity en het beleid van de computer.
# Daarvan staat dan alleen vast dat het klaarstaat (cipStaged, appLockerAutoStart, machinePolicyStaged);
# de probe controleert het na de herstart.
function Invoke-SelfCheck {
    param($Profile, $Ceiling, $ServiceResults)
    $readinessProviders = Get-ReadinessProviders
    $errors = @{}
    $checks = [ordered]@{}
    $d = @{}
    foreach ($name in 'Profile', 'Ceiling', 'ProfileHash', 'Applied', 'Listeners', 'FirewallProfiles', 'FirewallRules',
        'FirewallExpected', 'AppLockerExpected', 'AppLockerHash', 'AppLockerService', 'AppLockerStartType', 'BootTime', 'ShellValidation') {
        $d[$name] = Get-Fact -ReadinessProviders $readinessProviders -Name $name -Errors $errors
    }
    $d['FirewallDetails'] = $null
    if (Test-RiseObject $d['FirewallExpected']) {
        $firewallNames = @((Get-RisePropertyBox $d['FirewallExpected'] 'rules').Value | ForEach-Object { [string] $_ })
        if ($firewallNames.Count -gt 0) {
            $d['FirewallDetails'] = Get-Fact -ReadinessProviders $readinessProviders -Name 'FirewallDetails' -Errors $errors -Arguments @(, $firewallNames)
        }
    }
    foreach ($name in 'firewallDefaultBlock', 'winrmClosed', 'appLockerRulesMatch', 'firewallRulesMatch', 'profileApplied', 'shellValidates') {
        try { $checks[$name] = [bool] (Invoke-RiseCheck -Name $name -Data $d) } catch { $checks[$name] = $false }
    }
    $checks['servicesDisabled'] = (@($ServiceResults | Where-Object { -not $_.Ok }).Count -eq 0)
    $checks['appLockerAutoStart'] = ((([string] $d['AppLockerStartType'])) -ieq 'Automatic')

    $packNames = Get-RiseProfilePackNames -Profile $Profile
    $staged = Test-RiseCipStaged -PolicyRoot (Get-RisePath -Name Policy) -Packs $packNames -ActivePath $CiPolicyActivePath
    $checks['cipStaged'] = [bool] $staged.Ok

    $files = Get-Fact -ReadinessProviders $readinessProviders -Name 'PolicyFiles' -Errors $errors -Arguments @(, $Profile)
    $machineOk = $false
    $nonAdminOk = $false
    try {
        if (Test-RiseObject $files) {
            $machineOk = Test-RisePolicyValues -Expected (Get-RisePropertyValue $files 'MachineExpected') -Actual (Get-RisePropertyValue $files 'MachineActual') -Scope 'machine'
            $nonAdminOk = Test-RisePolicyValues -Expected (Get-RisePropertyValue $files 'NonAdminExpected') -Actual (Get-RisePropertyValue $files 'NonAdminActual') -Scope 'nonadmin'
            $machineOk = ($machineOk -and ((Get-RisePropertyValue $files 'MachineGpt') -eq $true))
            $nonAdminOk = ($nonAdminOk -and ((Get-RisePropertyValue $files 'NonAdminGpt') -eq $true))
        }
    }
    catch {
        $machineOk = $false
        $nonAdminOk = $false
    }
    $checks['machinePolicyStaged'] = [bool] $machineOk
    $checks['nonAdminPolicyStaged'] = [bool] $nonAdminOk

    $pending = New-Object System.Collections.Generic.List[string]
    $policies = Get-Fact -ReadinessProviders $readinessProviders -Name 'AppControl' -Errors $errors -Arguments @(, $Profile)
    $status = Get-RiseAppControlStatus -Policies $policies -Packs $packNames
    if (-not ($status.Allow.Enforced -and $status.PacksEnforced)) { [void] $pending.Add('appcontrol-allow') }
    if (-not $status.Deny.Enforced) { [void] $pending.Add('appcontrol-deny') }
    if ((([string] $d['AppLockerService'])) -ine 'Running') { [void] $pending.Add('applocker-service') }
    # Staat het beleid van de computer echt in het register? De uitkomst van gpupdate zegt daar niets over.
    $policyEffective = $false
    try {
        if (Test-RiseObject $files) {
            $machineExpected = Get-RisePropertyValue $files 'MachineExpected'
            $machineKeys = Get-RiseSettingKeys -Settings $machineExpected
            if ($machineKeys.Count -gt 0) {
                $machineRegistry = Get-Fact -ReadinessProviders $readinessProviders -Name 'MachineRegistry' -Errors $errors -Arguments @(, $machineKeys)
                $policyEffective = [bool] (Test-RisePolicyValues -Expected $machineExpected -Actual $machineRegistry -Scope 'machine')
            }
        }
    }
    catch {
        $policyEffective = $false
    }
    if (-not $policyEffective) { [void] $pending.Add('group-policy') }
    foreach ($name in $errors.Keys) { Write-RiseLog -Message ('eigen controle: provider ' + $name + ': ' + $errors[$name]) -Level WARN }
    return [pscustomobject]@{ Checks = $checks; Pending = [string[]] $pending.ToArray(); BootTime = $d['BootTime'] }
}

function Invoke-FirstBoot {
    # Op de bouw-VM bestaat de markering state\build-vm.marker (Prepare-Capture.ps1, fase Mark, schrijft ze voor de herstart na de lockdown):
    # de taak RISE First Boot staat daar al en draait bij die herstart, maar de VM is geen examen-VM. Dan doet dit script niets en schrijft het
    # niets: geen logboek, geen staat, geen wijziging, en de taak blijft staan. Dit staat vooraan, voor elke schrijfactie. Zonder markering is
    # het gedrag zoals het was.
    if (Test-RiseBuildMarker) {
        Add-Line ('Slaapstand: de markering ' + (Get-RisePath -Name BuildMarkerFile) + ' bestaat. Dit is de bouw-VM, geen examen-VM: dit script doet niets en schrijft niets (geen logboek, geen staat) en de taak blijft staan.')
        return 0
    }
    $ceilingFile = Get-RisePath -Name CeilingFile
    $profileFile = Get-RisePath -Name ProfileFile
    $previous = Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)
    $previousResult = [string] (Get-RisePropertyValue $previous 'result')
    $joinTest = Get-Provider 'JoinTest' { Get-RiseEntraJoined }
    $sleep = Get-Provider 'Sleep' { param($Seconds) Start-Sleep -Seconds $Seconds }
    $now = Get-Provider 'Now' { [datetime]::UtcNow }
    $listeners = Get-Provider 'Listeners' { Get-RiseTcpListenerPorts }
    $serviceProvider = $null
    if ($null -ne $Providers -and $Providers.ContainsKey('Service')) { $serviceProvider = $Providers['Service'] }
    $state = $null

    if (-not $Apply) {
        $joined = $false
        try { $joined = [bool] (& $joinTest) } catch { $joined = $false }
        Add-Line 'Plan voor first-boot.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):'
        $leftoverCount = 'onbekend'
        try {
            $planned = & (Get-CaptureCleanupProvider) $false
            $leftoverCount = [string] @($planned | Where-Object { $null -ne $_ }).Count
        }
        catch {
            $leftoverCount = 'onbekend'
        }
        Add-Line ('0. Verweesde profielen van het vastleggen: verwijdert een profiel rise-* onder Users van een lokaal account dat niet meer bestaat (nooit een geladen profiel, een Entra-profiel of een map van een bestaand account). Nu gevonden: ' + $leftoverCount + '. Een fout stopt de eerste start niet; de probe (captureLeftoverProfile) meldt wat blijft staan.')
        Add-Line ('1. Entra-join: wacht tot dsregcmd /status AzureAdJoined : YES meldt, hoogstens ' + $JoinTimeoutSeconds + ' seconden, elke ' + $JoinPollSeconds + ' seconden. Nu: ' + $(if ($joined) { 'gejoind' } else { 'nog niet gejoind' }) + '.')
        Add-Line ('2. Profiel: leest de userData uit de metadata-service (169.254.169.254), controleert het tegen ' + $ceilingFile + ' en schrijft ' + $profileFile + ' (alleen SYSTEM en beheerders schrijven). Is het profiel al vastgelegd, dan wordt het niet opnieuw gelezen. Heeft het profiel een tenantId, dan moet TenantId van dsregcmd /status daaraan gelijk zijn; anders wordt de tenant alleen gelogd.')
        foreach ($name in 'WinRM', 'seclogon') {
            $info = Get-RiseServiceInfo -Name $name
            Add-Line ('3. Dienst ' + $name + ': stoppen en op Disabled zetten (nu: ' + $info.Status + '/' + $info.StartType + ').')
        }
        Add-Line '3. Controleert dat niets luistert op TCP 5985 en 5986.'
        Add-Line ('4. Roept ' + (Join-Path $PSScriptRoot 'apply-profile.ps1') + ' -Apply aan (zie het plan van dat script). De firewall gaat daarin als transactie en als laatste dicht, met een controle als SYSTEM (WireServer, DNS) en een controle dat de trefwoorden voor de sites hun adressen krijgen; mislukt een van beide, dan wordt alles teruggedraaid en is de reden firewall-agent-unreachable, firewall-dns-unreachable, firewall-keyword-empty, firewall-apply-failed of firewall-rollback-failed. Is dit profiel al toegepast en slaagt de eigen controle (stap 5) nu, dan wordt de stap overgeslagen; anders wordt het profiel opnieuw toegepast.')
        Add-Line '4b. AppLocker-bewijs: start Application Identity als ze niet draait en wacht begrensd tot de omgezette bestanden (Appx, Exe, Msi en Script in System32\AppLocker) er allemaal zijn en niet ouder dan het begin van stap 4; een melding 8001 bewijst niets.'
        Add-Line '    Anders de herstelladder (de taak PolicyConverter, de service echt herstarten en 150 seconden wachten, gpupdate). Blijft het uit, dan slaagt de eerste start toch (pendingReboot, appLockerProof pending-after-restart): de kanarie bij het opstarten en de registratiepoort bewijzen het na de herstart. Alleen applocker-service-failed (de service start niet) mislukt.'
        Add-Line '5. Eigen controle. Moet nu kloppen: firewall standaard dicht op de drie profielen, actieve regels gelijk aan de verwachte lijst, AppLocker-regels gelijk aan de vastgelegde vingerafdruk, Application Identity op automatisch, profiel toegepast, de RISE-shell neemt het profiel aan (RiseShell.exe --validate --check-files), WinRM en Secondary Logon uit, de .cip-bestanden van applicatiecontrole (twee basisbeleiden en de aanvullingen) gekopieerd, beide lagen van Registry.pol compleet en elk met een gpt.ini met de extensielijst van het register. Mag na de herstart pas actief zijn (pendingReboot): applicatiecontrole, de service Application Identity en het beleid van de computer.'
        Add-Line ('6. Schrijft ' + (Get-RisePath -Name FirstBootFile) + ' (met pendingReboot en de opstarttijd) en zet de taak ''RISE First Boot'' uit. Het script registreert de host niet en herstart de machine niet; de probe zegt pas ready na een herstart als pendingReboot waar is.')
        if ($previousResult -eq 'success') { Add-Line 'Let op: de eerste start is al geslaagd; een uitvoering met -Apply doet niets meer.' }
        return 0
    }

    Start-RiseLog -Name 'first-boot'
    try {
        if ($previousResult -eq 'success') {
            Write-RiseLog -Message 'eerste start was al geslaagd; niets te doen'
            Add-Line 'De eerste start was al geslaagd. Niets te doen.'
            [void] (Disable-RiseFirstBootTask -Apply -Disabler (Get-Provider 'TaskDisabler' $null))
            return 0
        }
        $attempts = 1
        $startedTime = $null
        if (Test-RiseObject $previous) {
            $count = Get-RisePropertyValue $previous 'attempts'
            if ($count -is [int] -or $count -is [long]) { $attempts = [int] $count + 1 }
            $started = Get-RisePropertyValue $previous 'startedTime'
            if (Test-RiseMatch $started '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z') { $startedTime = $started }
        }
        $state = New-RiseFirstBootState -Attempts $attempts -StartedTime $startedTime -Time (& $now)
        Save-RiseFirstBootState -State $state
        Write-RiseLog -Message ('eerste start, poging ' + $attempts)
        Invoke-CaptureLeftoverCleanup
        if ($attempts -gt $MaxAttempts) {
            return (Stop-WithFailure -State $state -Step 'entra-join' -Code 'attempts-exhausted')
        }
        if ($script:ModulesMissing) {
            return (Stop-WithFailure -State $state -Step 'entra-join' -Code 'modules-missing')
        }

        # 1. Entra-join
        $joined = Wait-RiseEntraJoin -TimeoutSeconds $JoinTimeoutSeconds -PollSeconds $JoinPollSeconds -Test $joinTest -Sleep $sleep -Now $now
        if (-not $joined) { return (Stop-WithFailure -State $state -Step 'entra-join' -Code 'entra-join-timeout') }
        Set-RiseFirstBootStep -State $state -Name 'entra-join' -Status success -Code 'joined' -Time (& $now)
        Save-RiseFirstBootState -State $state

        # 2. Profiel
        $ceiling = Read-RiseJsonSafe -Path $ceilingFile
        if (-not (Test-RiseObject $ceiling)) { return (Stop-WithFailure -State $state -Step 'profile' -Code 'ceiling-missing') }
        $profile = $null
        $reuse = $false
        $recordedHash = [string] (Get-RisePropertyValue $previous 'profileSha256')
        if ($recordedHash -and (Test-Path -LiteralPath $profileFile -PathType Leaf) -and ((Get-RiseFileSha256 -Path $profileFile) -ceq $recordedHash)) {
            $existing = Read-RiseJsonSafe -Path $profileFile
            if ((Test-RiseProfile -Profile $existing -Ceiling $ceiling).Valid) {
                $profile = $existing
                $reuse = $true
            }
        }
        if (-not $reuse) {
            $fetchArguments = @{}
            $fetcher = Get-Provider 'Fetcher' $null
            if ($null -ne $fetcher) { $fetchArguments['Fetcher'] = $fetcher }
            $fetchArguments['Sleep'] = $sleep
            try {
                $profile = Get-RiseProfileFromMetadata @fetchArguments
            }
            catch {
                return (Stop-WithFailure -State $state -Step 'profile' -Code (Get-ErrorCode -Message ('' + $_.Exception.Message) -Fallback 'profile-unreadable'))
            }
            if ($null -eq $profile) { return (Stop-WithFailure -State $state -Step 'profile' -Code 'profile-missing') }
            $validation = Test-RiseProfile -Profile $profile -Ceiling $ceiling
            if (-not $validation.Valid) {
                Write-RiseLog -Message ('profiel ongeldig: ' + ($validation.Reasons -join ',')) -Level ERROR
                return (Stop-WithFailure -State $state -Step 'profile' -Code 'profile-invalid')
            }
            Write-RiseJson -Path $profileFile -InputObject $profile
            Protect-RiseStateFile -Path $profileFile -Protector (Get-Provider 'Protector' $null)
        }
        $profileHash = Get-RiseFileSha256 -Path $profileFile
        $state['profileId'] = [string] (Get-RisePropertyValue $profile 'profileId')
        $state['profileSha256'] = $profileHash
        $profileStepCode = 'read'
        if ($reuse) { $profileStepCode = 'reused' }
        Set-RiseFirstBootStep -State $state -Name 'profile' -Status success -Code $profileStepCode -Time (& $now)
        Save-RiseFirstBootState -State $state
        Write-RiseLog -Message ('profiel ' + $state['profileId'] + ' vastgelegd')

        # Tenant van de join. AzureAdJoined : YES zegt niet in welke tenant het apparaat zit. Alleen als het profiel een
        # tenantId heeft, is een afwijking een fout; anders wordt de tenant alleen gemeld.
        $tenantReader = Get-Provider 'TenantReader' { Get-RiseEntraTenantId }
        $actualTenant = $null
        try { $actualTenant = [string] (& $tenantReader) } catch { $actualTenant = $null }
        $tenant = Test-RiseEntraTenant -Profile $profile -Actual $actualTenant
        if ($tenant.Result -ceq 'not-checked') {
            Write-RiseLog -Message ('het profiel heeft geen tenantId; de tenant van de join is niet vergeleken (gevonden: ' + $(if ($actualTenant) { $actualTenant } else { 'onbekend' }) + ')') -Level WARN
        }
        elseif ($tenant.Result -ceq 'match') {
            Write-RiseLog -Message 'de tenant van de join is gelijk aan het tenantId van het profiel'
            Set-RiseFirstBootStep -State $state -Name 'entra-join' -Status success -Code 'tenant-ok' -Time (& $now)
            Save-RiseFirstBootState -State $state
        }
        else {
            Write-RiseLog -Message ('tenant van de join: ' + $tenant.Result + ' (profiel: ' + [string] (Get-RisePropertyValue $profile 'tenantId') + ', join: ' + $(if ($actualTenant) { $actualTenant } else { 'onbekend' }) + ')') -Level ERROR
            return (Stop-WithFailure -State $state -Step 'entra-join' -Code $tenant.Code)
        }

        # 3. Diensten
        $serviceResults = @()
        foreach ($name in 'WinRM', 'seclogon') {
            $arguments = @{ Name = $name; Apply = $true }
            if ($null -ne $serviceProvider) { $arguments['Provider'] = $serviceProvider }
            $result = Set-RiseServiceDisabled @arguments
            $serviceResults += $result
            Write-RiseLog -Message ('dienst ' + $name + ': ' + $result.Before + ' -> ' + $result.After)
            if (-not $result.Ok) { return (Stop-WithFailure -State $state -Step 'services' -Code ('service-' + $name.ToLowerInvariant())) }
        }
        $portList = & $listeners
        $ports = @($portList)
        if (($ports -contains 5985) -or ($ports -contains 5986)) { return (Stop-WithFailure -State $state -Step 'services' -Code 'winrm-listening') }
        Set-RiseFirstBootStep -State $state -Name 'services' -Status success -Code 'disabled' -Time (& $now)
        Save-RiseFirstBootState -State $state

        # 4. Profiel toepassen
        # Is dit profiel al toegepast (dezelfde hash), dan slaat een nieuwe poging de stap alleen over als de eigen controle
        # nu slaagt. Strandde de vorige poging op de firewall of het beleid, dan klopt de controle niet en wordt het profiel
        # opnieuw toegepast: apply-profile.ps1 is herhaalbaar voor hetzelfde profiel. Een ander profiel weigert het script.
        $self = $null
        $skipApply = $false
        $reapply = $false
        # Het begin van stap 4: het bewijs van de omzetting van AppLocker (stap 4b) zoekt omgezette bestanden die nieuwer zijn dan dit moment.
        $proofSince = [datetime] (& $now)
        $applied = Read-RiseJsonSafe -Path (Get-RisePath -Name AppliedFile)
        if ((Test-RiseObject $applied) -and ((Get-RisePropertyValue $applied 'profileSha256') -ceq $profileHash)) {
            # Het beleid van AppLocker is in een eerdere poging gezet (hetzelfde profiel geeft hetzelfde beleid) en de omzetting kan sindsdien, ook voor een herstart, zijn gebeurd: de bestanden van die omzetting zijn bewijs.
            # Het bewijs telt daarom vanaf het moment waarop het beleid toen is gezet (state\applocker.sha256, min een speling), ook als het profiel opnieuw wordt toegepast; pas als dat moment niet bekend is geldt de opstart
            # van Windows (stap overgeslagen) of het begin van deze stap (opnieuw toegepast). Oudere bestanden zijn geen bewijs: dan volgt de herstelladder.
            $setSince = $null
            try { $setSince = & (Get-Provider 'AppLockerSetSince' { Get-RiseAppLockerSetSince }) } catch { $setSince = $null }
            if ($null -ne $setSince) { $proofSince = [datetime] $setSince }
            $self = Invoke-SelfCheck -Profile $profile -Ceiling $ceiling -ServiceResults $serviceResults
            $failedBefore = @($self.Checks.Keys | Where-Object { -not $self.Checks[$_] })
            if ($failedBefore.Count -eq 0) {
                $skipApply = $true
                if ($null -eq $setSince -and $null -ne $self.BootTime -and $null -ne (ConvertTo-RiseUtcTime $self.BootTime)) { $proofSince = [datetime] (ConvertTo-RiseUtcTime $self.BootTime) }
            }
            else {
                Write-RiseLog -Message ('profiel was al toegepast maar de eigen controle mislukt (' + ($failedBefore -join ',') + '); het wordt opnieuw toegepast') -Level WARN
                $reapply = $true
                $self = $null
            }
        }
        if ($skipApply) {
            Set-RiseFirstBootStep -State $state -Name 'apply-profile' -Status skipped -Code 'already-applied' -Time (& $now)
        }
        else {
            $applyProfile = Get-Provider 'ApplyProfile' {
                param($ApplyRoot, $ApplyLibPath)
                $arguments = @{ Root = $ApplyRoot; LibPath = $ApplyLibPath; Apply = $true }
                if ($GroupPolicyRoot) { $arguments['GroupPolicyRoot'] = $GroupPolicyRoot }
                if ($GroupPolicyUsersRoot) { $arguments['GroupPolicyUsersRoot'] = $GroupPolicyUsersRoot }
                if ($CiPolicyActivePath) { $arguments['ActivePolicyDirectory'] = $CiPolicyActivePath }
                if ($ShellPath) { $arguments['ShellPath'] = $ShellPath }
                $output = & (Join-Path $PSScriptRoot 'apply-profile.ps1') @arguments
                return [int] $LASTEXITCODE
            }
            $code = [int] (& $applyProfile $Root $LibPath)
            # apply-profile.ps1 laadt de modules opnieuw en sluit het logboek af; hier gaat het eigen logboek verder.
            Set-RiseRoot -Path $Root
            Start-RiseLog -Name 'first-boot'
            if ($code -ne 0) { return (Stop-WithFailure -State $state -Step 'apply-profile' -Code (Get-RiseApplyProfileFailureCode -ExitCode $code)) }
            $applyCode = 'applied'
            if ($reapply) { $applyCode = 'reapplied' }
            Set-RiseFirstBootStep -State $state -Name 'apply-profile' -Status success -Code $applyCode -Time (& $now)
        }
        Save-RiseFirstBootState -State $state

        # 4b. Het bewijs dat AppLocker het beleid heeft omgezet (de omgezette bestanden in System32\AppLocker zijn nieuwer dan het begin van stap 4; een melding 8001 telt niet), met de herstelladder (de taak PolicyConverter, de
        # service herstarten, gpupdate). Blijft de omzetting uit, dan is dat NIET fataal: de ladder is begrensd, de uitkomst staat in first-boot.json (appLockerProof: proven of pending-after-restart, met de tijden en de stappen), de
        # eerste start slaagt met pendingReboot en de VM kan herstarten. De kanarie bij het opstarten (RISE Boot Canary, state\enforcement.json, 45 seconden na het opstarten, direct met de ladder bij oude bestanden) en de
        # registratiepoort van register-host.ps1 blijven het fail-closed gezag: zonder bewijs na de herstart wordt de host niet geregistreerd. Alleen een service die niet te starten is (applocker-service-failed) mislukt de eerste start.
        $proofProvider = Get-Provider 'AppLockerProof' {
            param($ProofSince)
            return (Invoke-RiseAppLockerProof -Since $ProofSince -Apply)
        }
        $proof = $null
        try { $proof = & $proofProvider $proofSince }
        catch { $proof = [pscustomobject]@{ Ok = $false; Code = 'applocker-proof-error'; Via = ''; Seconds = 0; Steps = @() } }
        $proofCode = [string] (Get-RisePropertyValue $proof 'Code')
        if (-not (Test-RiseMatch $proofCode '\A[a-z0-9-]{1,48}\z')) { $proofCode = 'applocker-proof-error' }
        $proofOk = [bool] (Get-RisePropertyValue $proof 'Ok')
        $state['appLockerProof'] = New-RiseAppLockerProofRecord -Proof $proof -Since ([datetime] $proofSince) -Finished (& $now)
        $proofPending = $false
        if ($proofOk) {
            Set-RiseFirstBootStep -State $state -Name 'applocker-proof' -Status success -Code $proofCode -Time (& $now)
        }
        elseif ($proofCode -ceq 'applocker-service-failed') {
            Write-RiseLog -Message ('AppLocker-bewijs mislukt: ' + $proofCode) -Level ERROR
            return (Stop-WithFailure -State $state -Step 'applocker-proof' -Code $proofCode)
        }
        else {
            $proofPending = $true
            Write-RiseLog -Message ('AppLocker-omzetting niet bewezen (' + $proofCode + '); de eerste start gaat door met pendingReboot: de kanarie bij het opstarten en de registratiepoort bewijzen na de herstart dat AppLocker handhaaft') -Level WARN
            Set-RiseFirstBootStep -State $state -Name 'applocker-proof' -Status skipped -Code 'pending-after-restart' -Time (& $now)
        }
        Save-RiseFirstBootState -State $state
        if ($null -eq $self) { $self = Invoke-SelfCheck -Profile $profile -Ceiling $ceiling -ServiceResults $serviceResults }
        $checks = $self.Checks
        $state['checks'] = $checks
        $failed = @($checks.Keys | Where-Object { -not $checks[$_] })
        if ($failed.Count -gt 0) {
            Write-RiseLog -Message ('eigen controle mislukt: ' + ($failed -join ',')) -Level ERROR
            return (Stop-WithFailure -State $state -Step 'self-check' -Code 'self-check-failed')
        }
        # Wat pas na de herstart actief is, staat als pendingReboot in de staat. De opstarttijd is de ijkwaarde voor de probe. Een omzetting van AppLocker die nog niet is bewezen (stap 4b) hoort daarbij: pending applocker-proof.
        $bootTime = $self.BootTime
        if ($null -eq (ConvertTo-RiseUtcTime $bootTime)) { $bootTime = & $now }
        $pendingCodes = @($self.Pending)
        if ($proofPending) { $pendingCodes += 'applocker-proof' }
        Set-RiseFirstBootPending -State $state -Pending ([string[]] $pendingCodes) -BootTime $bootTime
        $selfCode = 'ok'
        if ($state['pendingReboot']) { $selfCode = 'pending-reboot' }
        Set-RiseFirstBootStep -State $state -Name 'self-check' -Status success -Code $selfCode -Time (& $now)

        # 6. Klaar
        Complete-RiseFirstBootState -State $state -Result success -Time (& $now)
        Save-RiseFirstBootState -State $state
        [void] (Disable-RiseFirstBootTask -Apply -Disabler (Get-Provider 'TaskDisabler' $null))
        if ($state['pendingReboot']) {
            Write-RiseLog -Message ('eerste start geslaagd; pas na de herstart actief: ' + (@($state['pending']) -join ','))
            Add-Line ('Eerste start geslaagd. Pas na een herstart actief: ' + (@($state['pending']) -join ',') + '. De host is niet geregistreerd en de machine is niet herstart.')
            if ($proofPending) { Add-Line 'AppLocker: de omzetting van het beleid is nog niet bewezen (appLockerProof pending-after-restart); de kanarie bij het opstarten bewijst na de herstart dat AppLocker handhaaft, en zonder dat bewijs registreert register-host.ps1 de host niet.' }
        }
        else {
            Write-RiseLog -Message 'eerste start geslaagd'
            Add-Line 'Eerste start geslaagd. De host is niet geregistreerd en de machine is niet herstart.'
        }
        return 0
    }
    catch {
        $unexpected = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 200
        Write-RiseLog -Message ('onverwachte fout: ' + $unexpected) -Level ERROR
        try {
            if ($null -ne $state) {
                Complete-RiseFirstBootState -State $state -Result failed -Failure 'unexpected-error'
                Save-RiseFirstBootState -State $state
            }
        }
        catch {
            Write-Verbose 'staat niet bijgewerkt'
        }
        Add-Line ('FOUT: onverwachte fout: ' + $unexpected)
        return 1
    }
    finally {
        Stop-RiseLog
    }
}

$exitCode = Invoke-FirstBoot
foreach ($line in $script:Lines) { Write-Output $line }
exit $exitCode
