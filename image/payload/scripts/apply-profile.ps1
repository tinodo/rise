# apply-profile.ps1 - past het profiel van de VM toe (op de VM: C:\RISE\bin\apply-profile.ps1).
# first-boot.ps1 roept dit script aan. Het leest state\profile.json en policy\ceiling.json en doet dan:
#   0. controleren dat het profiel niet verschilt van een eerder toegepast profiel (state\applied-profile.json:
#      profile-change-refused), en dat de startbestanden en kindprocessen van de applicaties bestaan en dat een
#      student ze en hun mappen tot Program Files niet kan wijzigen of omleiden (profile-path-writable)
#   1. het firewallplan maken (de namen worden nu omgezet, voordat het verkeer wordt beperkt)
#   2. applicatiecontrole: de twee basisbeleiden en de aanvulling van elk pakket in het profiel naar
#      CiPolicies\Active kopieren (Enable-RiseAppControlBase en Enable-RiseAppControlPack); ze worden actief
#      na een herstart
#   3. AppLocker: de regels maken met alleen de applicaties van het profiel (met de kindprocessen van hun
#      pakketten) en de RISE-shell op hash, en de vingerafdruk van het beleid vastleggen (state\applocker.sha256)
#   4. het lokale groepsbeleid: twee lagen. De vaste instellingen van de build (policy\gpo\<laag>\Registry.pol) en, voor
#      de computer, de Edge-instellingen van het profiel komen achter wat er al staat (bijvoorbeeld de regels die
#      AppLocker zelf zet); bestaande regels blijven byte voor byte staan, behalve die RISE zelf zet
#         computer          %SystemRoot%\System32\GroupPolicy\Machine\Registry.pol
#         niet-beheerders   %SystemRoot%\System32\GroupPolicyUsers\S-1-5-32-545\User\Registry.pol
#      Elke laag krijgt een gpt.ini met de extensielijst van het register; zonder die lijst past de engine niets toe.
#      Daarna een beleidsverversing voor de computer (gpupdate /target:computer /force)
#   5. de firewall, als een transactie en als laatste: eerst de trefwoorden (elke host in een regel is een trefwoord met AutoResolve: Windows
#      zet de adressen zelf in na een DNS-antwoord), dan alle toestaanregels (de regels van base, van de pakketten, van de websites van het
#      profiel en de eindpunten in het netwerk van het profiel), dan de vreemde regels weg, en pas daarna uitgaand en inkomend standaard dicht.
#      Daarna een controle als SYSTEM (TCP 80 en 32526 naar de WireServer, een naam oplossen en de adressen van alle trefwoorden vullen); de namen van de
#      verwachte regels en de trefwoorden komen in state\firewall-expected.json. Mislukt een stap of de controle, dan draait het script
#      de firewall terug naar de momentopname van voor stap 5 (state\firewall-before.wfw): de VM blijft bereikbaar.
#      Afsluitcodes: 21 firewall-agent-unreachable, 22 firewall-dns-unreachable, 23 firewall-apply-failed,
#      24 firewall-rollback-failed (het terugzetten mislukte; uitgaand is dan toch open gezet), 25 firewall-keyword-empty (een trefwoord
#      kreeg geen adres, of een adres dat niet mag); 1 voor elke andere fout
#   5b. de taak 'RISE Firewall Prehydrate' (prehydrate-firewall.ps1, bij elke opstart): Windows wist de adressen van de trefwoorden bij een herstart
#   6. vastleggen dat dit profiel is toegepast (state\applied-profile.json)
# Zonder -Apply is dit een plan: het script leest alleen, schrijft op wat het zou doen en wijzigt niets.
# -SkipUnresolved laat het plan hosts zonder adres overslaan (de VM blijft dan dicht voor die host). Standaard is
# een host zonder adres een fout, nog voordat er iets verandert.
[CmdletBinding()]
param(
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [switch] $Apply,
    [switch] $SkipUnresolved,
    [string] $GroupPolicyRoot,
    [string] $GroupPolicyUsersRoot,
    [string] $ShellPath,
    [string] $ShellHash,
    [string] $ActivePolicyDirectory,
    [scriptblock] $Resolver,
    [scriptblock] $PathTester,
    [scriptblock] $PathProtector,
    [scriptblock] $PolicyRefresh,
    [scriptblock] $AppLockerRunner,
    [scriptblock] $FirewallApplier,
    [scriptblock] $FirewallVerifier,
    [scriptblock] $KeywordHydrator,
    [scriptblock] $TaskRegistrar
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Onder -File is $PSScriptRoot in Windows PowerShell 5.1 (in een script met [CmdletBinding()]) nog leeg in de standaardwaarden van param() (PowerShell/PowerShell #4688): de standaardwaarde van
# -LibPath staat daarom hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

foreach ($moduleName in 'RiseVm', 'RisePolicy', 'RiseAppControl') {
    try {
        Import-Module -Name (Join-Path $LibPath ($moduleName + '.psm1')) -Force -Global -DisableNameChecking -ErrorAction Stop
    }
    catch {
        Write-Output ('FOUT: de module ' + $moduleName + ' is niet te laden uit ' + $LibPath + '.')
        exit 1
    }
}
Set-RiseRoot -Path $Root

$script:Lines = New-Object System.Collections.Generic.List[string]

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text $Text -MaxLength 400))
}

function Write-StateText {
    param([string] $Path, [string] $Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text + "`r`n", [System.Text.Encoding]::ASCII)
}

function Invoke-ApplyProfile {
    $step = 'start'
    $mode = 'plan'
    if ($Apply) {
        $mode = 'apply'
        Start-RiseLog -Name 'apply-profile'
    }
    try {
        Add-Line ('apply-profile.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets gewijzigd; met -Apply past het script dit toe.' } else { '' }))
        $policyRoot = Get-RisePath -Name Policy

        $step = 'profile'
        $profile = Read-RiseJsonSafe -Path (Get-RisePath -Name ProfileFile)
        $ceiling = Read-RiseJsonSafe -Path (Get-RisePath -Name CeilingFile)
        $check = Test-RiseProfile -Profile $profile -Ceiling $ceiling
        if (-not $check.Valid) {
            Add-Line ('FOUT: het profiel is ongeldig: ' + ($check.Reasons -join ','))
            Write-RiseLog -Message ('profiel ongeldig: ' + ($check.Reasons -join ',')) -Level ERROR
            return 1
        }
        $profileHash = Get-RiseFileSha256 -Path (Get-RisePath -Name ProfileFile)

        # Een tweede profiel op dezelfde VM laat de aanvullingen van applicatiecontrole van het eerste profiel staan. Dat is
        # niet veilig te herstellen: apply-profile past op een VM maar een profiel toe. Hetzelfde profiel opnieuw toepassen mag.
        $step = 'previous-profile'
        $appliedFile = Get-RisePath -Name AppliedFile
        if (Test-Path -LiteralPath $appliedFile -PathType Leaf) {
            $previous = Read-RiseJsonSafe -Path $appliedFile
            $previousHash = $null
            if (Test-RiseObject $previous) { $previousHash = Get-RisePropertyValue $previous 'profileSha256' }
            if (($previousHash -isnot [string]) -or ($previousHash -cne $profileHash)) {
                Add-Line 'FOUT: profile-change-refused: op deze VM is al een profiel toegepast (state\applied-profile.json) en dat is een ander profiel dan dit. Een tweede profiel laat de aanvullingen van applicatiecontrole en de regels van het eerste staan. Maak een nieuwe VM.'
                Write-RiseLog -Message 'profile-change-refused: er is al een ander profiel toegepast' -Level ERROR
                return 1
            }
        }
        $profileId = [string] (Get-RisePropertyValue $profile 'profileId')
        $profilePacks = [string[]] @((Get-RisePropertyBox $profile 'packs').Value | ForEach-Object { [string] $_ })
        $profileApps = [string[]] @((Get-RisePropertyBox $profile 'apps').Value | ForEach-Object { [string] $_ })
        $profileSites = [string[]] @((Get-RisePropertyBox $profile 'sites').Value | ForEach-Object { [string] $_ })
        $profileNetwork = (Get-RisePropertyBox $profile 'network').Value
        $networkText = 'geen'
        if ($null -ne $profileNetwork) { $networkText = '' + @((Get-RisePropertyBox $profileNetwork 'endpoints').Value).Count + ' eindpunten' }
        $profileAccessibility = Get-RiseProfileAccessibility -Profile $profile
        $startPage = Get-RiseProfileStartPage -Profile $profile
        $startText = 'geen'
        if ($null -ne $startPage) { $startText = $startPage }
        $accessibilityText = 'geen'
        if ($profileAccessibility.Count -gt 0) { $accessibilityText = ($profileAccessibility -join ',') }
        Add-Line ('profiel ' + $profileId + ': pakketten ' + ($profilePacks -join ',') + '; applicaties ' + ($profileApps -join ',') + '; websites ' + ($profileSites -join ',') + '; startpagina ' + $startText + '; toegankelijkheid ' + $accessibilityText + '; netwerk ' + $networkText)

        $step = 'apps'
        $resolved = Resolve-RiseProfileApps -Profile $profile -Ceiling $ceiling
        if (-not $resolved.Ok) {
            Add-Line ('FOUT: de pakketbeschrijvingen kloppen niet: ' + ($resolved.Errors -join ','))
            return 1
        }
        $exists = $PathTester
        if ($null -eq $exists) { $exists = { param($Path, $Type) Test-Path -LiteralPath $Path -PathType $Type } }
        $apps = Get-RiseAppLockerApps -Resolved $resolved
        foreach ($app in @($apps)) {
            if (-not [bool] (& $exists $app.Path 'Leaf')) {
                Add-Line ('FOUT: het programma ontbreekt: ' + $app.Path)
                return 1
            }
        }

        # Een pad onder Program Files bewijst niet dat een student het niet kan wijzigen: elk startbestand en kindproces
        # (en elke map erboven tot Program Files) moet vrij zijn van koppelingen en van schrijfrechten voor gebruikers.
        $step = 'protected-paths'
        $protector = $PathProtector
        if ($null -eq $protector) { $protector = { param($Path) Test-RiseProtectedPath -Path $Path } }
        foreach ($app in @($apps)) {
            $verdict = & $protector $app.Path
            # Of het bestand bestaat, controleert de stap hierboven al ($exists); hier telt alleen wat een student kan wijzigen.
            $all = New-Object System.Collections.Generic.List[string]
            foreach ($item in (ConvertTo-RiseFlatList (Get-RisePropertyBox $verdict 'Problems').Value)) { [void] $all.Add([string] $item) }
            $problems = @($all | Where-Object { $_ -notlike 'missing:*' })
            if (-not [bool] (Get-RisePropertyValue $verdict 'Ok') -and $all.Count -eq 0) { $problems = @('unknown') }
            if ($problems.Count -gt 0) {
                $shown = @($problems | Select-Object -First 6)
                Add-Line ('FOUT: profile-path-writable: een student kan ' + $app.Path + ' of een map erboven wijzigen of omleiden (' + ($shown -join '; ') + ').')
                Write-RiseLog -Message ('profile-path-writable: ' + $app.Path + ': ' + ($shown -join '; ')) -Level ERROR
                return 1
            }
        }

        $step = 'shell'
        $shellPath = $ShellPath
        if (-not $shellPath) { $shellPath = Get-RiseShellPath }
        $shellExpected = Get-RiseManifestHash -FileName 'RiseShell.exe'
        $shellActual = Get-RiseFileSha256 -Path $shellPath
        if (-not $shellExpected -or $shellExpected -cne $shellActual) {
            Add-Line ('FOUT: de hash van ' + $shellPath + ' komt niet overeen met policy\manifest.json.')
            return 1
        }

        # Het firewallplan komt eerst: DNS werkt nu nog. Na het sluiten van de firewall zou het omzetten van namen mislukken.
        $step = 'firewall-plan'
        $plan = @()
        $expectedNames = @()
        $expectedRules = @()
        $expectedKeywords = @()
        $planFailure = $null
        try {
            $rules = Get-RiseFirewallRulesForProfile -PolicyRoot $policyRoot -Resolved $resolved -Packs $profilePacks -Sites $profileSites -Network $profileNetwork
            $resolver = $Resolver
            if ($null -eq $resolver) { $resolver = { param($HostName) Resolve-RiseHostAddress -HostName $HostName } }
            $planArguments = @{ Rules = $rules; Resolver = $resolver }
            if ($SkipUnresolved) { $planArguments['SkipUnresolved'] = $true }
            $plan = @(Get-RiseFirewallPlan @planArguments)
            $expectedNames = Get-RiseExpectedFirewallNames -Plan $plan
            $expectedRules = Get-RiseExpectedFirewallRules -Plan $plan
            $expectedKeywords = Get-RiseExpectedFirewallKeywords -Plan $plan
        }
        catch {
            if ($Apply) { throw }
            $planFailure = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 250
        }
        if ($null -ne $planFailure) {
            Add-Line ('WAARSCHUWING: het firewallplan is niet te maken: ' + $planFailure)
        }
        else {
            Add-Line ('- firewall: plan met ' + $plan.Count + ' stappen; verwachte regels: ' + ($expectedNames -join ',') + '; trefwoorden (hosts die Windows zelf omzet): ' + $expectedKeywords.Count)
            foreach ($line in @(Invoke-RiseFirewallPlan -Plan $plan)) { Add-Line ('    ' + $line) }
            Add-Line '  Met -Apply: eerst een momentopname van de firewall, dan deze stappen (uitgaand en inkomend gaat als laatste dicht), dan een controle als SYSTEM (TCP 80 en 32526 naar de WireServer, een naam oplossen en de adressen van de trefwoorden vullen). Mislukt een stap of de controle, dan wordt de momentopname teruggezet en blijft de VM bereikbaar (afsluitcode 21 tot 25).'
            Add-Line '  Daarna de taak RISE Firewall Prehydrate (bij elke opstart; Windows wist de adressen van de trefwoorden bij een herstart).'
        }

        $step = 'appcontrol'
        $copyArguments = @{ PolicyRoot = $policyRoot }
        if ($Apply) { $copyArguments['Apply'] = $true }
        if ($ActivePolicyDirectory) { $copyArguments['ActivePolicyDirectory'] = $ActivePolicyDirectory }
        $copies = New-Object System.Collections.Generic.List[object]
        foreach ($copy in @(Enable-RiseAppControlBase @copyArguments)) { [void] $copies.Add($copy) }
        foreach ($pack in $profilePacks) {
            foreach ($copy in @(Enable-RiseAppControlPack -Name $pack @copyArguments)) { [void] $copies.Add($copy) }
        }
        foreach ($copy in $copies) {
            Add-Line ('- applicatiecontrole: ' + $copy.Kind + ' ' + $copy.Name + ': ' + $copy.Action + ' (' + $copy.Mode + ') naar ' + $copy.Destination)
        }
        Add-Line '  De beleidsbestanden van applicatiecontrole worden actief na een herstart; de engine herstart de VM na de registratie.'
        if ($Apply) { Write-RiseLog -Message ('applicatiecontrole: ' + $copies.Count + ' beleidsbestanden klaargezet') }

        $step = 'applocker'
        $xmlArguments = @{ PolicyRoot = $policyRoot; Apps = @($apps); ShellPath = $shellPath }
        if ($ShellHash) { $xmlArguments['ShellHash'] = $ShellHash }
        if ($profileAccessibility.Count -gt 0) { $xmlArguments['Accessibility'] = $profileAccessibility }
        $xml = Get-RiseAppLockerXml @xmlArguments
        $setArguments = @{ Xml = $xml }
        if ($Apply) { $setArguments['Apply'] = $true }
        if ($null -ne $AppLockerRunner) { $setArguments['Runner'] = $AppLockerRunner }
        $applocker = Set-RiseAppLockerPolicy @setArguments
        $fingerprint = ConvertTo-RiseAppLockerHash -State $applocker
        if (-not $fingerprint) { throw 'applocker-fingerprint-invalid' }
        Add-Line ('- AppLocker: ' + @($apps).Count + ' programma''s van het profiel (met kindprocessen) en de RISE-shell; vingerafdruk ' + $fingerprint.Substring(0, 12))
        if ($Apply) {
            # De wijzigingstijd van dit bestand is het moment waarop dit beleid voor het eerst is gezet: first-boot.ps1 en de kanarie leggen er de omgezette bestanden van AppLocker langs (Get-RiseAppLockerSetSince). Een omzetting van
            # een gelijk gebleven beleid schrijft de bestanden niet opnieuw: [GEMETEN op de runner (Windows Server 2025), run 51873055290] na het herstarten van de service met de taak PolicyConverter erachter liep de taak (resultaat 0) en
            # logde AppLocker drie keer 8001, maar bleven alle vijf de bestanden staan met de wijzigingstijd van de eerste omzetting. Dit bestand blijft daarom bij een tweede keer toepassen van hetzelfde beleid staan, zodat de omzetting
            # van de eerste keer bewijs blijft (na een herstart, bij een tweede poging van de eerste start).
            $hashPath = Get-RisePath -Name AppLockerHashFile
            $previousFingerprint = ''
            if (Test-Path -LiteralPath $hashPath -PathType Leaf) {
                try { $previousFingerprint = ([System.IO.File]::ReadAllText($hashPath)).Trim() } catch { $previousFingerprint = '' }
            }
            if ($previousFingerprint -cne $fingerprint) {
                Write-StateText -Path $hashPath -Text $fingerprint
                Write-RiseLog -Message 'vingerafdruk van het AppLocker-beleid vastgelegd'
            }
            else {
                Write-RiseLog -Message 'vingerafdruk van het AppLocker-beleid is ongewijzigd; het bestand blijft zoals het was'
            }
        }

        $step = 'policy'
        $purge = Get-RiseEdgeManagedSettings
        foreach ($scope in 'machine', 'nonadmin') {
            $polPath = Get-RiseLayerPolPath -Scope $scope -GroupPolicyRoot $GroupPolicyRoot -GroupPolicyUsersRoot $GroupPolicyUsersRoot
            $gptPath = Get-RiseGptPath -Scope $scope -GroupPolicyRoot $GroupPolicyRoot -GroupPolicyUsersRoot $GroupPolicyUsersRoot
            $expected = Get-RiseExpectedPolicySettings -Scope $scope -Profile $profile
            $existingCount = 0
            if (Test-Path -LiteralPath $polPath -PathType Leaf) {
                $existingCount = (Read-RisePolEntries -Bytes ([System.IO.File]::ReadAllBytes($polPath))).Count
            }
            $purgeList = @()
            if ($scope -eq 'machine') { $purgeList = $purge }
            Add-Line ('- beleid ' + $scope + ': ' + @($expected).Count + ' instellingen van de build en het profiel komen achter de ' + $existingCount + ' bestaande regels in ' + $polPath + '; wat er al staat blijft staan, behalve wat RISE zelf zet')
            Add-Line ('  gpt.ini ' + $scope + ': ' + $gptPath + ' krijgt de extensielijst van het register en een hoger versienummer')
            if ($Apply) {
                $written = Write-RisePolicyLayer -Path $polPath -Settings $expected -Purge $purgeList -Scope $scope
                # Update-RiseGptIni (RisePolicy) verhoogt het versienummer bij elke aanroep: alleen als het beleid
                # veranderd is of de gpt.ini nog niet klopt, zodat een tweede keer toepassen dezelfde bestanden geeft.
                $gptText = 'ongewijzigd'
                if ([bool] $written.Changed -or -not (Test-RiseGptIni -Path $gptPath -Scope $scope)) {
                    $gpt = Update-RiseGptIni -Path $gptPath -Scope $scope
                    $gptText = 'versie ' + $gpt.OldVersion + ' naar ' + $gpt.NewVersion
                }
                Write-RiseLog -Message ('Registry.pol van de laag ' + $scope + ': ' + $written.Kept + ' bestaande regels behouden, ' + $written.Dropped + ' vervangen, ' + $written.Added + ' van RISE; veranderd ' + $written.Changed)
                Write-RiseLog -Message ('gpt.ini van de laag ' + $scope + ': ' + $gptText)
            }
        }
        if ($Apply) {
            $refreshArguments = @{ Apply = $true }
            if ($null -ne $PolicyRefresh) { $refreshArguments['Runner'] = $PolicyRefresh }
            $refresh = Invoke-RiseGroupPolicyRefresh @refreshArguments
            Write-RiseLog -Message ('gpupdate gaf ' + $refresh)
            if ($refresh -ne 0) { Add-Line ('WAARSCHUWING: gpupdate gaf code ' + $refresh + '; het beleid van de computer geldt uiterlijk na de herstart.') }
        }
        else {
            Add-Line '  Daarna vraagt het script een beleidsverversing voor de computer: gpupdate /target:computer /force (alleen met -Apply). Het beleid voor niet-beheerders geldt bij de aanmelding van een student.'
        }

        # De firewall gaat als laatste dicht, als transactie: de stappen staan in een vaste volgorde (eerst de regels, dan de vreemde
        # regels weg, dan standaard dicht), daarna de controle als SYSTEM. Mislukt een stap of de controle, dan zet
        # Invoke-RiseFirewallPlan de momentopname terug en gooit het een fout met een code (firewall-agent-unreachable, ...).
        # Na deze stap zijn er alleen nog bestanden te schrijven.
        $step = 'firewall'
        if ($Apply) {
            if ($expectedNames.Count -lt 1) { throw 'firewall-expected-empty' }
            $verify = $FirewallVerifier
            if ($null -eq $verify) {
                # De controle als SYSTEM: de agent moet de WireServer bereiken en een naam oplossen, en daarna moeten de adressen van alle trefwoorden gevuld zijn
                # (anders geldt een regel voor een host niet en staat de VM dicht voor die host). De sluiting (GetNewClosure) legt de lijst en de provider vast.
                $keywordList = $expectedKeywords
                $keywordHydrator = $KeywordHydrator
                $verify = {
                    $result = Test-RiseAgentReachable
                    $level = 'INFO'
                    if (-not $result.Ok) { $level = 'ERROR' }
                    Write-RiseLog -Message ('firewall: controle als SYSTEM: ' + $result.Detail) -Level $level
                    if (-not $result.Ok) { return $result }
                    $verification = @{ Keywords = $keywordList }
                    if ($null -ne $keywordHydrator) { $verification['Hydrator'] = $keywordHydrator }
                    $keywordResult = Invoke-RiseKeywordVerification @verification
                    $keywordLevel = 'INFO'
                    if (-not $keywordResult.Ok) { $keywordLevel = 'ERROR' }
                    Write-RiseLog -Message ('firewall: trefwoorden: ' + $keywordResult.Detail) -Level $keywordLevel
                    return $keywordResult
                }.GetNewClosure()
            }
            $applied = @()
            if ($null -ne $FirewallApplier) { $applied = @(& $FirewallApplier $plan $verify) }
            else { $applied = @(Invoke-RiseFirewallPlan -Plan $plan -Apply -Verify $verify -SnapshotPath (Get-RisePath -Name FirewallSnapshotFile)) }
            foreach ($line in $applied) { Write-RiseLog -Message ('firewall: ' + (ConvertTo-RiseAscii -Text ([string] $line) -MaxLength 300)) }
            Write-RiseJson -Path (Get-RisePath -Name FirewallExpectedFile) -InputObject ([ordered]@{
                    schemaVersion = 1
                    time          = (Format-RiseTime)
                    rules         = [string[]] $expectedNames
                    details       = @($expectedRules)
                    keywords      = [object[]] @($expectedKeywords)
                })
            Write-RiseLog -Message ('firewall toegepast: ' + $expectedNames.Count + ' regels, ' + $expectedKeywords.Count + ' trefwoorden')

            # Windows wist de adressen van de trefwoorden bij een herstart: een taak vult ze bij elke opstart opnieuw (prehydrate-firewall.ps1).
            $step = 'prehydrate-task'
            $taskXml = New-RiseFirewallPrehydrateTaskXml -ScriptPath (Join-Path $PSScriptRoot 'prehydrate-firewall.ps1')
            $taskArguments = @{ TaskName = 'RISE Firewall Prehydrate'; Xml = $taskXml; Apply = $true }
            if ($null -ne $TaskRegistrar) { $taskArguments['Registrar'] = $TaskRegistrar }
            [void] (Register-RiseFirstBootTask @taskArguments)
            Write-RiseLog -Message 'taak RISE Firewall Prehydrate geregistreerd'
        }

        $step = 'record'
        if ($Apply) {
            Write-RiseJson -Path (Get-RisePath -Name AppliedFile) -InputObject ([ordered]@{
                    schemaVersion = 1
                    profileId     = $profileId
                    profileSha256 = $profileHash
                    appliedTime   = (Format-RiseTime)
                    packs         = $profilePacks
                    apps          = $profileApps
                    sites         = $profileSites
                })
            Write-RiseLog -Message ('profiel ' + $profileId + ' toegepast')
            Add-Line ('Profiel ' + $profileId + ' toegepast.')
        }
        return 0
    }
    catch {
        $message = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 250
        Write-RiseLog -Message ('stap ' + $step + ' mislukt: ' + $message) -Level ERROR
        Add-Line ('FOUT: stap ' + $step + ' mislukt: ' + $message)
        # Een mislukte firewall heeft een eigen afsluitcode (de foutmelding begint met de code); first-boot.ps1 maakt er de reden van.
        if ($step -ceq 'firewall' -and $message -match '\A(firewall-[a-z]+(-[a-z]+){0,3})(: |\z)') { return (Get-RiseApplyProfileExitCode -Code $Matches[1]) }
        return 1
    }
    finally {
        Stop-RiseLog
    }
}

$exitCode = Invoke-ApplyProfile
foreach ($line in $script:Lines) { Write-Output $line }
exit $exitCode
