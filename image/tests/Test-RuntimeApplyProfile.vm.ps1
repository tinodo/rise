Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')

$applyScript = Join-Path $script:RuntimePayload 'scripts\apply-profile.ps1'
$machinePol = 'Machine\Registry.pol'
$nonAdminPol = 'S-1-5-32-545\User\Registry.pol'
$edgeKey = 'SOFTWARE\Policies\Microsoft\Edge'
$appPath = 'C:\Program Files\RISE Testapp\testapp.exe'
$childPath = 'C:\Program Files\RISE Testapp\helper\testhelper.exe'

function New-ApplyEnvironment {
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    $shellHash = New-RuntimeRoot -Path $root -WithProfile
    $lib = Join-Path $workspace 'lib'
    New-RuntimeLib -Path $lib
    return @{
        Workspace = $workspace
        Root      = $root
        Lib       = $lib
        Gpo       = (Join-Path $workspace 'GroupPolicy')
        GpoUsers  = (Join-Path $workspace 'GroupPolicyUsers')
        Active    = (Join-Path $workspace 'CiActive')
        Shell     = (Join-Path $root 'shell\RiseShell.exe')
        ShellHash = $shellHash
        Seen      = @{ AppLocker = (New-Object System.Collections.Generic.List[string]); Xml = $null; Plans = (New-Object System.Collections.Generic.List[object]); Refresh = 0; Protected = (New-Object System.Collections.Generic.List[string]); Tasks = (New-Object System.Collections.Generic.List[object]) }
    }
}

function Remove-ApplyEnvironment {
    param($Environment)
    Set-RiseRoot -Path 'C:\RISE'
    Remove-RuntimeWorkspace -Path $Environment.Workspace
}

function Invoke-Apply {
    param(
        $Environment,
        [switch] $Apply,
        [switch] $SkipUnresolved,
        [scriptblock] $PathTester,
        [scriptblock] $PathProtector,
        [switch] $RealProtector,
        [scriptblock] $Resolver,
        [scriptblock] $AppLockerRunner,
        [scriptblock] $FirewallApplier,
        [scriptblock] $FirewallVerifier,
        [scriptblock] $KeywordHydrator,
        [scriptblock] $TaskRegistrar
    )
    $seen = $Environment.Seen
    $seen.AppLocker.Clear()
    $seen.Plans.Clear()
    $seen.Tasks.Clear()
    $seen.Protected = (New-Object System.Collections.Generic.List[string])
    if ($null -eq $Resolver) { $Resolver = { param($HostName) return '192.0.2.10' } }
    if ($null -eq $PathTester) { $PathTester = { param($Path, $Type) $true } }
    if ($null -eq $PathProtector) { $PathProtector = { param($Path) [pscustomobject]@{ Ok = $true; Problems = @() } } }
    $checked = $seen.Protected
    $protector = { param($Path) [void] $checked.Add($Path); & $PathProtector $Path }.GetNewClosure()
    if ($null -eq $AppLockerRunner) {
        $AppLockerRunner = {
            param($Action, $Arguments)
            $seen.AppLocker.Add($Action)
            if ($Action -eq 'set-policy') { $seen.Xml = [string] $Arguments['Xml'] }
            if ($Action -eq 'local-policy') { return $seen.Xml }
            return 'ok'
        }.GetNewClosure()
    }
    if ($null -eq $FirewallApplier) { $FirewallApplier = { param($Plan) $seen.Plans.Add($Plan) }.GetNewClosure() }
    # De taak voor het vullen van de trefwoorden wordt nooit echt geregistreerd: de test legt vast wat het script zou registreren.
    if ($null -eq $TaskRegistrar) { $TaskRegistrar = { param($Name, $TaskXml) $seen.Tasks.Add([pscustomobject]@{ Name = $Name; Xml = $TaskXml }) }.GetNewClosure() }
    $refresh = { $seen.Refresh++; return 0 }.GetNewClosure()
    $arguments = @{
        Root                 = $Environment.Root
        LibPath              = $Environment.Lib
        GroupPolicyRoot      = $Environment.Gpo
        GroupPolicyUsersRoot = $Environment.GpoUsers
        ActivePolicyDirectory = $Environment.Active
        ShellPath            = $Environment.Shell
        ShellHash            = ('c' * 64)
        Resolver             = $Resolver
        PathTester           = $PathTester
        PathProtector        = $protector
        PolicyRefresh        = $refresh
        AppLockerRunner      = $AppLockerRunner
        FirewallApplier      = $FirewallApplier
        TaskRegistrar        = $TaskRegistrar
    }
    if ($RealProtector) { $arguments.Remove('PathProtector') }
    if ($null -ne $FirewallVerifier) { $arguments['FirewallVerifier'] = $FirewallVerifier }
    if ($null -ne $KeywordHydrator) { $arguments['KeywordHydrator'] = $KeywordHydrator }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($SkipUnresolved) { $arguments['SkipUnresolved'] = $true }
    $output = & $applyScript @arguments
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Lines = @($output); Text = (@($output) -join "`n") }
}

function Reset-ApplyOutputs {
    param($Environment)
    foreach ($path in $Environment.Gpo, $Environment.GpoUsers, $Environment.Active) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
    }
    foreach ($name in 'applocker.sha256', 'firewall-expected.json', 'applied-profile.json') {
        $path = Join-Path $Environment.Root ('state\' + $name)
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    }
}

function Get-PolEntry {
    param($Settings, [string] $Key, [string] $Name)
    return @($Settings | Where-Object { $_.key -ieq $Key -and $_.name -ieq $Name }) | Select-Object -First 1
}

function Read-TestLayer {
    param([string] $Path, [string] $Scope)
    $settings = Read-RisePolSettings -Path $Path -Scope $Scope
    return @($settings)
}

function Write-TestLayer {
    param([string] $Path, [string] $Scope, [object[]] $Settings)
    Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
    $null = ConvertTo-RiseRegistryPol -Settings $Settings -Scope $Scope -Path $Path
}

Invoke-ImageTest -Name 'apply-profile: het plan schrijft op wat er zou gebeuren en wijzigt niets' -Action {
    $environment = New-ApplyEnvironment
    try {
        $result = Invoke-Apply -Environment $environment
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'apply-profile\.ps1 \(plan\)') 'het is een plan'
        Assert-True ($result.Text.Contains((Join-Path $environment.Gpo $machinePol))) 'het plan noemt het pad van Registry.pol van de computer'
        Assert-True ($result.Text.Contains((Join-Path $environment.GpoUsers $nonAdminPol))) 'het plan noemt het pad van Registry.pol voor niet-beheerders'
        Assert-True ($result.Text -match 'gpupdate /target:computer /force') 'het plan noemt de beleidsverversing'
        Assert-True ($result.Text.Contains((Join-Path $environment.Gpo 'gpt.ini')) -and $result.Text.Contains((Join-Path $environment.GpoUsers 'S-1-5-32-545\gpt.ini'))) 'het plan noemt de gpt.ini van beide lagen'
        Assert-True ($result.Text -match 'startpagina https://exam\.example\.nl/start') 'het plan noemt de startpagina van het profiel'
        foreach ($name in 'rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1') { Assert-True ($result.Text.Contains($name)) "het plan noemt de verwachte firewallregel $name" }
        Assert-True ($result.Text -match 'plan: Maak regel rise-edge-sites-1') 'het plan toont de stappen van het firewallplan'
        foreach ($name in 'base-allow', 'base-deny', 'rise-testapp') { Assert-True ($result.Text -match ('applicatiecontrole: \w+ ' + $name + ': copy \(plan\)')) "het plan noemt het beleidsbestand $name" }
        Assert-True ($result.Text -match 'AppLocker: 2 programma') 'het plan noemt de programma''s voor AppLocker: het startbestand en het kindproces'
        foreach ($line in $result.Lines) { Assert-True (([string] $line) -cmatch '\A[\x20-\x7e]{0,400}\z') 'ASCII en niet te lang' }

        foreach ($path in 'state\applocker.sha256', 'state\firewall-expected.json', 'state\applied-profile.json', 'logs') {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root $path))) "$path bestaat niet na een plan"
        }
        foreach ($path in $environment.Gpo, $environment.GpoUsers, $environment.Active) {
            Assert-True (-not (Test-Path -LiteralPath $path)) "$path is niet aangemaakt"
        }
        Assert-Equal 0 $environment.Seen.Refresh 'geen beleidsverversing'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'AppLocker is niet aangeroepen'
        Assert-Equal 0 $environment.Seen.Plans.Count 'de firewall is niet aangepast'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: met -Apply worden de beleidsbestanden, AppLocker, beide lagen van het beleid, de firewall en de staat geschreven' -Action {
    $environment = New-ApplyEnvironment
    try {
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'toegepast') 'meldt dat het profiel is toegepast'
        Assert-Equal 1 $environment.Seen.Refresh 'een beleidsverversing'

        # Applicatiecontrole: twee basisbeleiden en de aanvulling van het pakket, bytegelijk aan de bron.
        $policy = Join-Path $environment.Root 'policy\appcontrol'
        $sourceHashes = @(
            (Get-RiseFileSha256 -Path (Join-Path $policy 'base-allow.cip')),
            (Get-RiseFileSha256 -Path (Join-Path $policy 'base-deny.cip')),
            (Get-RiseFileSha256 -Path (Join-Path $policy 'packs\rise-testapp.cip'))
        )
        $copied = @(Get-ChildItem -LiteralPath $environment.Active -Filter '*.cip' | ForEach-Object { Get-RiseFileSha256 -Path $_.FullName })
        Assert-Equal 3 $copied.Count 'drie beleidsbestanden in de map CiPolicies\Active van de test'
        foreach ($hash in $sourceHashes) { Assert-True ($copied -contains $hash) 'elk beleidsbestand is bytegelijk gekopieerd' }
        Assert-Equal 3 @(Get-ChildItem -LiteralPath $environment.Active -Filter '{*}.cip').Count 'de bestandsnaam is het beleids-ID tussen accolades'

        # AppLocker: de stappen van Set-RiseAppLockerPolicy, de regels en de vingerafdruk.
        Assert-Equal 'validate-policy,appid-auto,set-policy,local-policy' ($environment.Seen.AppLocker -join ',') 'de stappen van AppLocker'
        $applockerXml = [xml] $environment.Seen.Xml
        $exe = $applockerXml.SelectSingleNode('//RuleCollection[@Type="Exe"]')
        $paths = @($exe.SelectNodes('FilePathRule/Conditions/FilePathCondition') | ForEach-Object { $_.GetAttribute('Path') })
        Assert-True ($paths -contains $appPath) 'regel voor het startbestand van de applicatie'
        Assert-True ($paths -contains $childPath) 'regel voor het kindproces van het pakket'
        Assert-True (@($paths | Where-Object { $_ -like '*Program Files*\*' -and $_ -notlike '*RISE Testapp*' }).Count -eq 0) 'geen standaardregel voor heel Program Files'
        $hashRules = @($exe.SelectNodes('FileHashRule/Conditions/FileHashCondition/FileHash'))
        Assert-Equal 1 $hashRules.Count 'een hash-regel: de RISE-shell'
        Assert-Equal 'RiseShell.exe' $hashRules[0].GetAttribute('SourceFileName') 'de hash-regel is voor de shell'
        $fingerprint = (Get-RiseAppLockerSummary -Xml $environment.Seen.Xml).Fingerprint
        Assert-Equal ($fingerprint + "`r`n") ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\applocker.sha256'))) 'vingerafdruk van het AppLocker-beleid vastgelegd'

        # Beide lagen van het lokale beleid.
        $machine = Read-TestLayer -Path (Join-Path $environment.Gpo $machinePol) -Scope machine
        Assert-Equal ([int64] 1) (Get-PolEntry $machine 'SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot').value 'vaste instelling van de build in de laag van de computer'
        Assert-Equal 'https://.exam.example.nl' (Get-PolEntry $machine "$edgeKey\URLAllowlist" '1').value 'website van het profiel'
        Assert-Equal '*' (Get-PolEntry $machine "$edgeKey\URLBlocklist" '1').value 'al het andere geblokkeerd'
        Assert-Equal 'https://exam.example.nl/start' (Get-PolEntry $machine $edgeKey 'HomepageLocation').value 'startpagina van het profiel (niet de eerste website)'
        Assert-Equal 'https://exam.example.nl/start' (Get-PolEntry $machine "$edgeKey\RestoreOnStartupURLs" '1').value 'startpagina bij het starten'
        Assert-True ($null -eq (Get-PolEntry $machine 'Software\Policies\Microsoft\Windows NT\Terminal Services' 'WorkDirectory')) 'geen instelling van de laag voor niet-beheerders in de laag van de computer'
        $nonAdmin = Read-TestLayer -Path (Join-Path $environment.GpoUsers $nonAdminPol) -Scope nonadmin
        Assert-Equal 'C:\RISE' (Get-PolEntry $nonAdmin 'Software\Policies\Microsoft\Windows NT\Terminal Services' 'WorkDirectory').value 'instelling voor niet-beheerders'
        Assert-True ($null -eq (Get-PolEntry $nonAdmin "$edgeKey\URLAllowlist" '1')) 'geen Edge-lijst in de laag voor niet-beheerders'
        foreach ($path in (Join-Path $environment.Gpo $machinePol), (Join-Path $environment.GpoUsers $nonAdminPol)) {
            Assert-True (-not (Test-Path -LiteralPath ($path + '.new'))) 'de tijdelijke .new is weg'
        }

        # gpt.ini: zonder de extensielijst van het register past de engine het beleid niet toe.
        $machineGptPath = Join-Path $environment.Gpo 'gpt.ini'
        $userGptPath = Join-Path $environment.GpoUsers 'S-1-5-32-545\gpt.ini'
        $machineGpt = [IO.File]::ReadAllText($machineGptPath)
        $userGpt = [IO.File]::ReadAllText($userGptPath)
        Assert-True ($machineGpt -match '\A\[General\]\r\ngPCMachineExtensionNames=\[\{35378EAC-683F-11D2-A89A-00C04FBBCFA2\}\{[0-9A-F-]{36}\}\]\r\nVersion=1\r\n\z') 'gpt.ini van de computer: de Registry-extensie en versie 1'
        Assert-True ($userGpt -match '\A\[General\]\r\ngPCUserExtensionNames=\[\{35378EAC-683F-11D2-A89A-00C04FBBCFA2\}\{[0-9A-F-]{36}\}\]\r\nVersion=65536\r\n\z') 'gpt.ini van niet-beheerders: de Registry-extensie en versie 65536 (gebruikersversie 1)'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Gpo 'User'))) 'de laag voor gebruikers van het lokale beleid (map User) is niet aangemaakt'

        # Firewall: het plan is toegepast en de verwachte namen zijn alleen de regels die het plan maakt.
        Assert-Equal 1 $environment.Seen.Plans.Count 'het firewallplan is toegepast'
        $created = @($environment.Seen.Plans[0] | Where-Object { $_.Operation -ceq 'CreateRule' } | ForEach-Object { $_.Name })
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1,rise-testapp-license' ($created -join ',') 'de regels van het plan'
        $expectedJson = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\firewall-expected.json'))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $expectedJson -SchemaFile 'firewall-expected.schema.json').Count 'firewall-expected.json volgens het schema'
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1,rise-testapp-license' (@(($expectedJson | ConvertFrom-Json).rules) -join ',') 'verwachte regelnamen'
        # Per regel wat het plan wilde: de probe vergelijkt de actieve regels hiermee (richting, actie, protocol, poorten, adressen, binding).
        $expectedDetails = @(($expectedJson | ConvertFrom-Json).details)
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1,rise-testapp-license' (@($expectedDetails | ForEach-Object { $_.name }) -join ',') 'details van elke regel, op naam'
        $wire = $expectedDetails | Where-Object { $_.name -eq 'rise-azure-wireserver' }
        Assert-Equal 'Outbound|Allow|TCP|168.63.129.16|80,32526|WindowsAzureGuestAgent|' ($wire.direction + '|' + $wire.action + '|' + $wire.protocol + '|' + (@($wire.remoteAddress) -join ',') + '|' + (@($wire.remotePort) -join ',') + '|' + $wire.service + '|' + $wire.program) 'regel gebonden aan een service'
        $edgeRule = $expectedDetails | Where-Object { $_.name -eq 'rise-edge-sites-1' }
        Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe||443|exam.example.nl' ($edgeRule.program + '|' + (@($edgeRule.remoteAddress) -join ',') + '|' + (@($edgeRule.remotePort) -join ',') + '|' + (@($edgeRule.remoteKeyword) -join ',')) 'regel gebonden aan Edge, met een trefwoord voor de website en geen vast adres'
        Assert-True ($null -eq $edgeRule.service -and $null -eq $wire.program) 'een lege binding is null'
        $licenseRule = $expectedDetails | Where-Object { $_.name -eq 'rise-testapp-license' }
        Assert-Equal 'license.example.nl' (@($licenseRule.remoteKeyword) -join ',') 'ook de licentiehost van het pakket is een trefwoord'
        Assert-Equal 0 @($wire.remoteKeyword).Count 'een regel met een vast adres heeft geen trefwoord'

        # De trefwoorden: een per host, met het vaste ID uit de hostnaam; de probe en de taak bij het opstarten lezen ze hier.
        $expectedKeywords = @(($expectedJson | ConvertFrom-Json).keywords)
        Assert-Equal 'exam.example.nl,license.example.nl' (($expectedKeywords | ForEach-Object { $_.host }) -join ',') 'trefwoorden op host gesorteerd'
        foreach ($keyword in $expectedKeywords) {
            Assert-Equal (Get-RiseKeywordId -HostName $keyword.host) $keyword.id ('het ID van ' + $keyword.host + ' volgt uit de hostnaam')
            Assert-True ($keyword.strict -eq $false) ($keyword.host + ': niet strikt (geen eindpunt van het profiel)')
        }
        $createdKeywords = @($environment.Seen.Plans[0] | Where-Object { $_.Operation -ceq 'CreateKeyword' } | ForEach-Object { $_.Keyword })
        Assert-Equal 'exam.example.nl,license.example.nl' ($createdKeywords -join ',') 'het plan maakt dezelfde trefwoorden'

        # Na de firewall komt de taak die de adressen van de trefwoorden bij elke opstart opnieuw vult; ze wordt hier niet echt geregistreerd.
        Assert-Equal 1 $environment.Seen.Tasks.Count 'een taak geregistreerd'
        Assert-Equal 'RISE Firewall Prehydrate' $environment.Seen.Tasks[0].Name 'de naam van de taak'
        $prehydratePath = Join-Path (Split-Path -Parent $applyScript) 'prehydrate-firewall.ps1'
        Assert-True ($environment.Seen.Tasks[0].Xml.Contains([Security.SecurityElement]::Escape($prehydratePath))) 'de taak start prehydrate-firewall.ps1 uit de map van de scripts'
        Assert-True ($environment.Seen.Tasks[0].Xml -match '<BootTrigger>' -and $environment.Seen.Tasks[0].Xml -match '<UserId>S-1-5-18</UserId>') 'bij het opstarten, als SYSTEM'

        $appliedJson = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\applied-profile.json'))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $appliedJson -SchemaFile 'applied-profile.schema.json').Count 'applied-profile.json volgens het schema'
        $applied = $appliedJson | ConvertFrom-Json
        Assert-Equal (Get-RiseFileSha256 -Path (Join-Path $environment.Root 'state\profile.json')) $applied.profileSha256 'hash van het profiel'
        Assert-Equal 'exam-sample' $applied.profileId 'profiel-id'
        Assert-Equal 'exam.example.nl' (@($applied.sites) -join ',') 'websites'

        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\apply-profile.log'))
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'

        # Een tweede keer geeft hetzelfde. De vingerafdruk van het AppLocker-beleid blijft dan staan met zijn oude wijzigingstijd (het moment waarop dit beleid voor het eerst is gezet); een andere vingerafdruk wordt wel vervangen.
        $firstMachine = [IO.File]::ReadAllBytes((Join-Path $environment.Gpo $machinePol))
        $firstNonAdmin = [IO.File]::ReadAllBytes((Join-Path $environment.GpoUsers $nonAdminPol))
        $hashPath = Join-Path $environment.Root 'state\applocker.sha256'
        $hashText = [IO.File]::ReadAllText($hashPath)
        $firstSetTime = [datetime]::SpecifyKind([datetime] '2026-12-01T10:00:00', 'Utc')
        [IO.File]::SetLastWriteTimeUtc($hashPath, $firstSetTime)
        $second = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $second.Exit 'een tweede keer toepassen gaat goed'
        Assert-Equal $hashText ([IO.File]::ReadAllText($hashPath)) 'de vingerafdruk is dezelfde'
        Assert-Equal $firstSetTime ([IO.File]::GetLastWriteTimeUtc($hashPath)) 'en het bestand is niet opnieuw geschreven: de wijzigingstijd blijft het moment van het eerste zetten'
        Assert-True ([IO.File]::ReadAllText((Join-Path $environment.Root 'logs\apply-profile.log')) -match 'vingerafdruk van het AppLocker-beleid is ongewijzigd') 'het logboek zegt dat het bestand blijft zoals het was'
        [IO.File]::WriteAllText($hashPath, (('0' * 64) + "`r`n"))
        [IO.File]::SetLastWriteTimeUtc($hashPath, $firstSetTime)
        $third = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $third.Exit 'toepassen met een andere vingerafdruk in het bestand gaat goed'
        Assert-Equal $hashText ([IO.File]::ReadAllText($hashPath)) 'een andere vingerafdruk wordt vervangen door die van het beleid'
        Assert-True ([IO.File]::GetLastWriteTimeUtc($hashPath) -gt $firstSetTime.AddDays(1)) 'met een nieuwe wijzigingstijd'
        $second = $third
        Assert-True ($second.Text -match 'applicatiecontrole: \w+ base-allow: none') 'de beleidsbestanden zijn al gelijk: geen kopie'
        Assert-Equal ([BitConverter]::ToString($firstMachine)) ([BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $environment.Gpo $machinePol)))) 'Registry.pol van de computer blijft gelijk'
        Assert-Equal ([BitConverter]::ToString($firstNonAdmin)) ([BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $environment.GpoUsers $nonAdminPol)))) 'Registry.pol voor niet-beheerders blijft gelijk'
        Assert-Equal $machineGpt ([IO.File]::ReadAllText($machineGptPath)) 'gpt.ini van de computer blijft gelijk: het versienummer gaat alleen omhoog bij een wijziging'
        Assert-Equal $userGpt ([IO.File]::ReadAllText($userGptPath)) 'gpt.ini van niet-beheerders blijft gelijk'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: bestaand beleid blijft staan, lijsten worden vervangen en de startpagina van een eerder profiel verdwijnt' -Action {
    $environment = New-ApplyEnvironment
    try {
        $profilePath = Join-Path $environment.Root 'state\profile.json'
        [IO.File]::WriteAllText($profilePath, '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}')
        Write-TestLayer -Path (Join-Path $environment.Gpo $machinePol) -Scope machine -Settings @(
            [pscustomobject]@{ scope = 'machine'; key = "$edgeKey\URLAllowlist"; name = '1'; type = 'String'; value = 'oud.example.nl' },
            [pscustomobject]@{ scope = 'machine'; key = "$edgeKey\URLAllowlist"; name = '2'; type = 'String'; value = 'nog-een-oude.example.nl' },
            [pscustomobject]@{ scope = 'machine'; key = "$edgeKey\RestoreOnStartupURLs"; name = '1'; type = 'String'; value = 'https://oud.example.nl/' },
            [pscustomobject]@{ scope = 'machine'; key = $edgeKey; name = 'HomepageLocation'; type = 'String'; value = 'https://oud.example.nl/' },
            [pscustomobject]@{ scope = 'machine'; key = $edgeKey; name = 'RestoreOnStartup'; type = 'DWord'; value = 4 },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Overig'; name = 'Blijft'; type = 'DWord'; value = 1 },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Overig'; name = 'Lijst'; type = 'MultiString'; value = @('een', 'twee') }
        )
        Write-TestLayer -Path (Join-Path $environment.GpoUsers $nonAdminPol) -Scope nonadmin -Settings @(
            [pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Overig'; name = 'BlijftOok'; type = 'String'; value = 'ja' },
            [pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Microsoft\Windows NT\Terminal Services'; name = 'WorkDirectory'; type = 'String'; value = 'D:\oud' }
        )
        # Wat AppLocker en Windows zelf in het lokale beleid zetten: een regel van het type REG_NONE, een wisregel en
        # een Binary-waarde. RisePolicy kan ze niet terugschrijven; ze moeten byte voor byte blijven staan.
        $foreign = @(
            (New-PolEntryBytes 'Software\Policies\Microsoft\Windows\SrpV2' '' 0),
            (New-PolEntryBytes $edgeKey '**del.OudeWaarde' 1 (New-PolText ' ')),
            (New-PolEntryBytes 'SOFTWARE\Policies\Binair' 'Blob' 3 ([byte[]] @(1, 2)))
        )
        $machineFile = Join-Path $environment.Gpo $machinePol
        $existingBytes = New-Object System.Collections.Generic.List[byte]
        $existingBytes.AddRange([IO.File]::ReadAllBytes($machineFile))
        foreach ($entry in $foreign) { $existingBytes.AddRange([byte[]] $entry) }
        [IO.File]::WriteAllBytes($machineFile, $existingBytes.ToArray())
        [IO.File]::SetAttributes($machineFile, ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::Archive))
        # De gpt.ini die AppLocker zet (op de runner met een andere tweede extensie): blijft staan, alleen de versie gaat omhoog.
        $registryExtension = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
        $otherTool = '{00000000-0000-0000-0000-000000000062}'
        [IO.File]::WriteAllText((Join-Path $environment.Gpo 'gpt.ini'), ("[General]`r`ngPCMachineExtensionNames=[" + $registryExtension + $otherTool + "]`r`nVersion=2`r`n"), [Text.Encoding]::ASCII)
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $machine = Read-TestLayer -Path $machineFile -Scope machine
        $rawEntries = @((Read-RisePolEntries -Bytes ([IO.File]::ReadAllBytes($machineFile))) | ForEach-Object { [BitConverter]::ToString($_.Raw) })
        foreach ($entry in $foreign) { Assert-True ($rawEntries -contains [BitConverter]::ToString([byte[]] $entry)) 'een regel van AppLocker of Windows blijft byte voor byte staan' }
        $entryList = Read-RisePolEntries -Bytes ([IO.File]::ReadAllBytes($machineFile))
        $lastForeign = -1
        $firstRise = -1
        for ($index = 0; $index -lt $entryList.Count; $index++) {
            if ($rawEntries[$index] -in @($foreign | ForEach-Object { [BitConverter]::ToString([byte[]] $_) })) { $lastForeign = $index }
            if ($entryList[$index].Key -ieq "$edgeKey\URLAllowlist" -and $firstRise -lt 0) { $firstRise = $index }
        }
        Assert-True ($firstRise -gt $lastForeign -and $lastForeign -ge 0) 'de regels van RISE staan achter wat er al stond: bij een conflict wint het laatste blok'
        Assert-True ([IO.File]::GetAttributes($machineFile).HasFlag([IO.FileAttributes]::Hidden)) 'de kenmerken van het bestand komen terug'
        Assert-Equal ("[General]`r`ngPCMachineExtensionNames=[" + $registryExtension + $otherTool + "]`r`nVersion=3`r`n") ([IO.File]::ReadAllText((Join-Path $environment.Gpo 'gpt.ini'))) 'gpt.ini blijft zoals ze was; alleen de versie gaat omhoog'
        Assert-Equal ([int64] 1) (Get-PolEntry $machine 'SOFTWARE\Policies\Overig' 'Blijft').value 'een andere instelling blijft'
        Assert-Equal 'een,twee' ((Get-PolEntry $machine 'SOFTWARE\Policies\Overig' 'Lijst').value -join ',') 'een MultiString blijft heel'
        Assert-Equal 'https://.exam.example.nl' (Get-PolEntry $machine "$edgeKey\URLAllowlist" '1').value 'de nieuwe website staat erin'
        Assert-True ($null -eq (Get-PolEntry $machine "$edgeKey\URLAllowlist" '2')) 'de oude lijst is helemaal vervangen'
        Assert-True ($null -eq (Get-PolEntry $machine $edgeKey 'HomepageLocation')) 'de startpagina van een eerder profiel is weg'
        Assert-True ($null -eq (Get-PolEntry $machine $edgeKey 'RestoreOnStartup')) 'RestoreOnStartup van een eerder profiel is weg'
        Assert-True ($null -eq (Get-PolEntry $machine "$edgeKey\RestoreOnStartupURLs" '1')) 'de startlijst van een eerder profiel is weg'
        $nonAdmin = Read-TestLayer -Path (Join-Path $environment.GpoUsers $nonAdminPol) -Scope nonadmin
        Assert-Equal 'ja' (Get-PolEntry $nonAdmin 'Software\Policies\Overig' 'BlijftOok').value 'een bestaande instelling voor niet-beheerders blijft'
        Assert-Equal 'C:\RISE' (Get-PolEntry $nonAdmin 'Software\Policies\Microsoft\Windows NT\Terminal Services' 'WorkDirectory').value 'de vaste instelling van de build wint van de oude waarde'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een bestaand bestand dat geen geldig Registry.pol is, geeft een fout voordat de firewall verandert en blijft ongemoeid' -Action {
    $environment = New-ApplyEnvironment
    try {
        $path = Join-Path $environment.Gpo $machinePol
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        $broken = [Text.Encoding]::ASCII.GetBytes('dit is geen Registry.pol')
        [IO.File]::WriteAllBytes($path, $broken)
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'afsluitcode 1'
        Assert-True ($result.Text -match 'stap policy mislukt: pol-invalid') 'de melding noemt de stap en de code'
        Assert-Equal 0 $environment.Seen.Plans.Count 'de firewall is niet aangepast'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) 'niet als toegepast vastgelegd'
        Assert-Equal ([BitConverter]::ToString($broken)) ([BitConverter]::ToString([IO.File]::ReadAllBytes($path))) 'het bestaande bestand is ongemoeid'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Gpo 'gpt.ini'))) 'en er is geen gpt.ini geschreven'

        # Ook een afgekapte regel telt als ongeldig.
        $truncated = (New-PolBytes @((New-PolEntryBytes 'SOFTWARE\Policies\Overig' 'Waarde' 4 (New-PolDword 1))))[0..30]
        [IO.File]::WriteAllBytes($path, [byte[]] $truncated)
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'afsluitcode 1 bij een afgekapt bestand'
        Assert-True ($result.Text -match 'pol-invalid') 'de melding noemt de code'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: alles wat het profiel in het beleid zet, staat onder een Policies-sleutel (anders blijft het staan als het beleid verdwijnt)' -Action {
    $environment = New-ApplyEnvironment
    try {
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $machine = Read-TestLayer -Path (Join-Path $environment.Gpo $machinePol) -Scope machine
        $edge = @($machine | Where-Object { $_.key -like 'SOFTWARE\Policies\Microsoft\Edge*' })
        Assert-True ($edge.Count -ge 4) 'de Edge-instellingen van het profiel staan in de laag'
        $managed = Get-RiseEdgeManagedSettings
        Assert-True (@($managed).Count -ge 4) 'alle instellingen die een profiel kan zetten'
        $outside = @($managed | Where-Object { ([string] $_.key) -notmatch '\ASOFTWARE\\Policies\\' })
        Assert-Equal 0 $outside.Count ('een instelling van het profiel buiten een Policies-sleutel verdwijnt niet als het beleid verdwijnt: ' + (($outside | ForEach-Object { $_.key + '\' + $_.name }) -join ', '))
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een profiel met alleen Edge en een plafond zonder pakketten (Edge als platformapplicatie)' -Action {
    $environment = New-ApplyEnvironment
    try {
        $edgePath = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'state\profile.json'), '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start"}')
        [IO.File]::WriteAllText((Join-Path $environment.Root 'policy\ceiling.json'), '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}')

        $plan = Invoke-Apply -Environment $environment
        Assert-Equal 0 $plan.Exit ('het plan: ' + $plan.Text)
        Assert-True ($plan.Text -match 'AppLocker: 1 programma') 'het plan noemt een programma voor AppLocker: Edge'
        Assert-True ($plan.Text -match 'pakketten ; applicaties edge;') 'het plan noemt geen pakketten en de applicatie edge'

        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $applockerXml = [xml] $environment.Seen.Xml
        $exe = $applockerXml.SelectSingleNode('//RuleCollection[@Type="Exe"]')
        $paths = @($exe.SelectNodes('FilePathRule/Conditions/FilePathCondition') | ForEach-Object { $_.GetAttribute('Path') })
        Assert-True ($paths -contains $edgePath) 'AppLocker staat het vaste pad van Edge toe'
        Assert-True (@($paths | Where-Object { $_ -like '*RISE Testapp*' }).Count -eq 0) 'geen regel voor een pakket dat niet in het profiel zit'

        $copied = @(Get-ChildItem -LiteralPath $environment.Active -Filter '*.cip')
        Assert-Equal 2 $copied.Count 'zonder pakketten alleen de twee basisbeleiden'

        $machine = Read-TestLayer -Path (Join-Path $environment.Gpo $machinePol) -Scope machine
        Assert-Equal 'https://.exam.example.nl' (Get-PolEntry $machine "$edgeKey\URLAllowlist" '1').value 'de websitelijst van Edge staat in het beleid'
        Assert-Equal 'https://exam.example.nl/start' (Get-PolEntry $machine $edgeKey 'HomepageLocation').value 'de startpagina komt uit het beleid, niet uit een argument'

        $expected = (([IO.File]::ReadAllText((Join-Path $environment.Root 'state\firewall-expected.json'))) | ConvertFrom-Json)
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1' (@($expected.rules) -join ',') 'de regels van base en van de websites, geen regel van een pakket'
        $edgeRule = @($expected.details | Where-Object { $_.name -eq 'rise-edge-sites-1' })[0]
        Assert-Equal $edgePath $edgeRule.program 'de firewallregel van de websites is aan Edge gebonden'

        $applied = ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\applied-profile.json'))) | ConvertFrom-Json
        Assert-Equal 0 @($applied.packs).Count 'geen pakketten toegepast'
        Assert-Equal 'edge' (@($applied.apps) -join ',') 'de applicatie edge'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: accessibility in het profiel haalt de uitzonderingen van die hulpmiddelen uit AppLocker; zonder het veld blijven ze geweigerd; utilman en sethc blijven altijd geweigerd; buiten het plafond is het profiel ongeldig' -Action {
    $environment = New-ApplyEnvironment
    try {
        $profilePath = Join-Path $environment.Root 'state\profile.json'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'policy\ceiling.json'), '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"],"accessibility":["magnifier","osk"]}')
        $base = '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]'
        # De originele bestandsnamen die AppLocker voor studenten weigert (uitzonderingen op de regel voor de map Windows).
        $refused = {
            param([string] $Xml)
            $document = [xml] $Xml
            $rule = $document.SelectSingleNode('//RuleCollection[@Type="Exe"]/FilePathRule[Conditions/FilePathCondition/@Path="%WINDIR%\*"]')
            return @($rule.SelectNodes('Exceptions/FilePublisherCondition') | ForEach-Object { $_.GetAttribute('BinaryName') })
        }
        $tools = @{ osk = 'OSK.EXE'; narrator = 'SR.EXE'; magnifier = 'SCREENMAGNIFIER.EXE' }

        # Zonder het veld: alles geweigerd.
        [IO.File]::WriteAllText($profilePath, ($base + '}'))
        $none = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $none.Exit ('zonder het veld: ' + $none.Text)
        Assert-True ($none.Text -match 'startpagina geen; toegankelijkheid geen') 'het overzicht noemt geen hulpmiddelen'
        $names = & $refused $environment.Seen.Xml
        foreach ($name in (@($tools.Values) + @('UTILMAN2.EXE', 'SETHC.EXE'))) { Assert-True ($names -contains $name) "geweigerd zonder het veld: $name" }

        # osk en magnifier aan, narrator uit: alleen die twee zijn niet meer geweigerd.
        Reset-ApplyOutputs -Environment $environment
        [IO.File]::WriteAllText($profilePath, ($base + ',"accessibility":{"osk":true,"magnifier":true,"narrator":false}}'))
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('met osk en magnifier: ' + $result.Text)
        Assert-True ($result.Text -match 'toegankelijkheid magnifier,osk') ('het overzicht noemt de hulpmiddelen: ' + $result.Text)
        $names = & $refused $environment.Seen.Xml
        Assert-True ($names -notcontains $tools.osk -and $names -notcontains $tools.magnifier) 'osk en magnifier staan niet meer tussen de uitzonderingen'
        Assert-True ($names -contains $tools.narrator) 'narrator blijft geweigerd'
        Assert-True ($names -contains 'UTILMAN2.EXE' -and $names -contains 'SETHC.EXE') 'utilman en sethc blijven geweigerd'
        $fingerprint = ([IO.File]::ReadAllText((Join-Path $environment.Root 'state\applocker.sha256'))).Trim()
        Assert-True ($fingerprint -match '^[0-9a-f]{64}$') 'de vingerafdruk is vastgelegd'

        # Buiten het plafond: ongeldig, en er verandert niets.
        Reset-ApplyOutputs -Environment $environment
        [IO.File]::WriteAllText($profilePath, ($base + ',"accessibility":{"narrator":true}}'))
        $outside = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $outside.Exit 'narrator staat niet in het plafond'
        Assert-True ($outside.Text -match 'FOUT: het profiel is ongeldig: accessibility-outside-ceiling') ('de reden: ' + $outside.Text)
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'AppLocker is niet aangeraakt'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) 'niets vastgelegd als toegepast'
        # utilman bestaat niet in het profiel.
        [IO.File]::WriteAllText($profilePath, ($base + ',"accessibility":{"utilman":true}}'))
        $utilman = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $utilman.Exit 'utilman bestaat niet'
        Assert-True ($utilman.Text -match 'accessibility-unknown') ('de reden: ' + $utilman.Text)
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: zonder startpagina wordt er geen startpagina gezet' -Action {
    $environment = New-ApplyEnvironment
    try {
        [IO.File]::WriteAllText((Join-Path $environment.Root 'state\profile.json'), '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}')
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'startpagina geen') 'het overzicht noemt geen startpagina'
        $machine = Read-TestLayer -Path (Join-Path $environment.Gpo $machinePol) -Scope machine
        Assert-Equal 'https://.exam.example.nl' (Get-PolEntry $machine "$edgeKey\URLAllowlist" '1').value 'de websitelijst staat er wel'
        foreach ($name in 'HomepageLocation', 'HomepageIsNewTabPage', 'NewTabPageLocation', 'RestoreOnStartup') {
            Assert-True ($null -eq (Get-PolEntry $machine $edgeKey $name)) "geen $name zonder startpagina"
        }
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een startpagina buiten de websites van het profiel wordt geweigerd' -Action {
    $environment = New-ApplyEnvironment
    try {
        [IO.File]::WriteAllText((Join-Path $environment.Root 'state\profile.json'), '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}')
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'afsluitcode 1'
        Assert-True ($result.Text -match 'FOUT: het profiel is ongeldig: start-page-outside-sites') 'de melding noemt de reden'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'er is niets gewijzigd'
        Assert-True (-not (Test-Path -LiteralPath $environment.Gpo)) 'geen beleid geschreven'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: het firewallplan komt eerst; een host zonder adres is een fout voordat er iets verandert, tenzij -SkipUnresolved' -Action {
    $environment = New-ApplyEnvironment
    try {
        $failing = { param($HostName) if ($HostName -eq 'license.example.nl') { throw 'dns-down' }; return '192.0.2.10' }
        $result = Invoke-Apply -Environment $environment -Apply -Resolver $failing
        Assert-Equal 1 $result.Exit 'afsluitcode 1'
        Assert-True ($result.Text -match 'stap firewall-plan mislukt: .*geen adres voor host license\.example\.nl') 'de melding noemt de stap en de host'
        Assert-True (-not (Test-Path -LiteralPath $environment.Active)) 'geen beleidsbestanden gekopieerd'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'AppLocker is niet aangeroepen'
        Assert-True (-not (Test-Path -LiteralPath $environment.Gpo)) 'geen beleid geschreven'
        Assert-Equal 0 $environment.Seen.Plans.Count 'de firewall is niet aangepast'

        $plan = Invoke-Apply -Environment $environment -Resolver $failing
        Assert-Equal 0 $plan.Exit 'een plan zonder DNS faalt niet'
        Assert-True ($plan.Text -match 'WAARSCHUWING: het firewallplan is niet te maken') 'het plan waarschuwt'

        $skipped = Invoke-Apply -Environment $environment -Apply -Resolver $failing -SkipUnresolved
        Assert-Equal 0 $skipped.Exit ('met -SkipUnresolved: ' + $skipped.Text)
        Assert-True ($skipped.Text -match 'Waarschuwing bij regel rise-testapp-license') 'het plan toont de waarschuwing'
        $expected = (([IO.File]::ReadAllText((Join-Path $environment.Root 'state\firewall-expected.json'))) | ConvertFrom-Json).rules
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1' (@($expected) -join ',') 'de overgeslagen regel staat niet in de verwachte lijst'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een pakket met eindpunten maar zonder firewallbestand is een fout' -Action {
    $environment = New-ApplyEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root 'policy\firewall\packs\rise-testapp.json')
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'afsluitcode 1'
        Assert-True ($result.Text -match 'pack-firewall-missing') 'de melding noemt de reden'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'er is niets gewijzigd'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een ongeldig profiel, een afwijkende shell of een ontbrekend programma wijzigt niets' -Action {
    $environment = New-ApplyEnvironment
    try {
        $profilePath = Join-Path $environment.Root 'state\profile.json'
        $original = [IO.File]::ReadAllText($profilePath)

        [IO.File]::WriteAllText($profilePath, $original.Replace('"sites": ["exam.example.nl"]', '"sites": ["evil.example.org"]'))
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'profiel buiten het plafond: afsluitcode 1'
        Assert-True ($result.Text -match 'FOUT: het profiel is ongeldig') 'melding'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'er is niets aangeroepen'
        [IO.File]::WriteAllText($profilePath, $original)

        Remove-Item -LiteralPath (Join-Path $environment.Root 'policy\ceiling.json')
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'zonder plafond: afsluitcode 1'
        Assert-True ($result.Text -match 'FOUT: het profiel is ongeldig') 'melding zonder plafond'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'policy\ceiling.json'), '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl","docs.example.nl"]}')

        [IO.File]::WriteAllText($environment.Shell, 'een andere shell')
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'shell wijkt af van het manifest'
        Assert-True ($result.Text -match 'komt niet overeen met policy\\manifest\.json') 'melding over de hash'
        [IO.File]::WriteAllText($environment.Shell, 'nep-shell')

        $result = Invoke-Apply -Environment $environment -Apply -PathTester { param($Path, $Type) $false }
        Assert-Equal 1 $result.Exit 'startbestand ontbreekt'
        Assert-True ($result.Text -match 'het programma ontbreekt: .*testapp\.exe') 'melding over het startbestand'

        $result = Invoke-Apply -Environment $environment -Apply -PathTester { param($Path, $Type) $Path -notlike '*testhelper.exe' }
        Assert-Equal 1 $result.Exit 'kindproces ontbreekt'
        Assert-True ($result.Text -match 'het programma ontbreekt: .*testhelper\.exe') 'melding over het kindproces'

        Assert-Equal 0 $environment.Seen.AppLocker.Count 'niets aangeroepen na al deze fouten'
        foreach ($path in 'state\applocker.sha256', 'state\firewall-expected.json', 'state\applied-profile.json') {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root $path))) "$path bestaat niet na een fout"
        }
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een startbestand of kindproces dat een student kan wijzigen of omleiden is een fout voordat er iets verandert (profile-path-writable)' -Action {
    $environment = New-ApplyEnvironment
    try {
        $good = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $good.Exit ('een schoon pad: ' + $good.Text)
        Assert-Equal ($appPath + '|' + $childPath) ($environment.Seen.Protected -join '|') 'elk startbestand en elk kindproces is gecontroleerd'
        Reset-ApplyOutputs -Environment $environment

        $writable = { param($Path) if ($Path -like '*testhelper.exe') { return [pscustomobject]@{ Ok = $false; Problems = @('writable:Users:C:\Program Files\RISE Testapp\helper') } }; return [pscustomobject]@{ Ok = $true; Problems = @() } }
        foreach ($mode in 'apply', 'plan') {
            if ($mode -eq 'apply') { $result = Invoke-Apply -Environment $environment -Apply -PathProtector $writable } else { $result = Invoke-Apply -Environment $environment -PathProtector $writable }
            Assert-Equal 1 $result.Exit ($mode + ': afsluitcode 1')
            Assert-True ($result.Text -match 'FOUT: profile-path-writable: een student kan C:\\Program Files\\RISE Testapp\\helper\\testhelper\.exe .* wijzigen of omleiden \(writable:Users:') ($mode + ': de melding noemt de code, het pad en het probleem: ' + $result.Text)
            Assert-Equal 0 $environment.Seen.AppLocker.Count ($mode + ': AppLocker is niet aangeroepen')
            Assert-Equal 0 $environment.Seen.Plans.Count ($mode + ': de firewall is niet aangepast')
            Assert-True (-not (Test-Path -LiteralPath $environment.Active)) ($mode + ': geen beleidsbestanden gekopieerd')
            Assert-True (-not (Test-Path -LiteralPath $environment.Gpo)) ($mode + ': geen beleid geschreven')
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) ($mode + ': niet als toegepast vastgelegd')
        }
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\apply-profile.log'))
        Assert-True ($log -match 'ERROR\] profile-path-writable: ') 'het logboek noemt de fout'

        $reparse = { param($Path) [pscustomobject]@{ Ok = $false; Problems = @(('reparse:' + $Path), 'owner:S-1-5-21-1-2-3-1001:C:\Program Files\RISE Testapp') } }
        $linked = Invoke-Apply -Environment $environment -Apply -PathProtector $reparse
        Assert-Equal 1 $linked.Exit 'een koppeling in het pad'
        Assert-True ($linked.Text -match 'profile-path-writable: .*testapp\.exe .*reparse:.*owner:S-1-5-21') 'de melding noemt alle problemen van het eerste pad'

        $unknown = Invoke-Apply -Environment $environment -Apply -PathProtector { param($Path) [pscustomobject]@{ Ok = $false } }
        Assert-Equal 1 $unknown.Exit 'afgekeurd zonder reden'
        Assert-True ($unknown.Text -match 'wijzigen of omleiden \(unknown\)') 'de reden is onbekend maar de fout blijft'

        $missing = Invoke-Apply -Environment $environment -Apply -PathProtector { param($Path) [pscustomobject]@{ Ok = $false; Problems = @(('missing:' + $Path)) } }
        Assert-Equal 0 $missing.Exit 'een ontbrekend pad is geen schrijfrecht: of het bestand bestaat, controleert de stap daarvoor al'

        # De echte functie op de testpaden: die staan niet op deze machine, dus er valt niets te controleren.
        Reset-ApplyOutputs -Environment $environment
        $real = Invoke-Apply -Environment $environment -Apply -RealProtector
        Assert-Equal 0 $real.Exit ('de echte functie op paden die niet bestaan: ' + $real.Text)
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een ander profiel dan het toegepaste wordt geweigerd (profile-change-refused), hetzelfde profiel mag opnieuw' -Action {
    $environment = New-ApplyEnvironment
    try {
        $first = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $first.Exit ('het eerste profiel: ' + $first.Text)
        $same = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $same.Exit ('hetzelfde profiel opnieuw: ' + $same.Text)
        $appliedPath = Join-Path $environment.Root 'state\applied-profile.json'
        $appliedBefore = [IO.File]::ReadAllText($appliedPath)
        $polBefore = [BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $environment.Gpo $machinePol)))
        $cipBefore = @(Get-ChildItem -LiteralPath $environment.Active -Filter '*.cip' | ForEach-Object { $_.Name } | Sort-Object) -join ','

        $profilePath = Join-Path $environment.Root 'state\profile.json'
        $firstProfile = [IO.File]::ReadAllText($profilePath)
        [IO.File]::WriteAllText($profilePath, '{"schemaVersion":1,"profileId":"ander","packs":[],"apps":[],"sites":["docs.example.nl"]}')
        foreach ($mode in 'apply', 'plan') {
            if ($mode -eq 'apply') { $other = Invoke-Apply -Environment $environment -Apply } else { $other = Invoke-Apply -Environment $environment }
            Assert-Equal 1 $other.Exit ($mode + ': een ander profiel: afsluitcode 1')
            Assert-True ($other.Text -match 'FOUT: profile-change-refused: ') ($mode + ': de melding noemt de code: ' + $other.Text)
            Assert-Equal 0 $environment.Seen.AppLocker.Count ($mode + ': AppLocker is niet aangeroepen')
            Assert-Equal 0 $environment.Seen.Plans.Count ($mode + ': de firewall is niet aangepast')
        }
        Assert-Equal $appliedBefore ([IO.File]::ReadAllText($appliedPath)) 'applied-profile.json is niet veranderd'
        Assert-Equal $polBefore ([BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $environment.Gpo $machinePol)))) 'het beleid is niet veranderd'
        Assert-Equal $cipBefore ((@(Get-ChildItem -LiteralPath $environment.Active -Filter '*.cip' | ForEach-Object { $_.Name } | Sort-Object)) -join ',') 'de beleidsbestanden van applicatiecontrole zijn niet veranderd'
        Assert-True ([IO.File]::ReadAllText((Join-Path $environment.Root 'logs\apply-profile.log')) -match 'ERROR\] profile-change-refused') 'het logboek noemt de fout'

        # Een toegepast-bestand dat niet te lezen is, geeft geen vrijbrief.
        [IO.File]::WriteAllText($profilePath, $firstProfile)
        [IO.File]::WriteAllText($appliedPath, '{ kapot')
        $broken = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $broken.Exit 'een kapot applied-profile.json'
        Assert-True ($broken.Text -match 'profile-change-refused') 'wordt geweigerd'
        [IO.File]::WriteAllText($appliedPath, '{"schemaVersion":1,"profileId":"exam-sample","profileSha256":"geen-hash"}')
        Assert-Equal 1 (Invoke-Apply -Environment $environment -Apply).Exit 'een toegepast-bestand zonder geldige hash'
        Remove-Item -LiteralPath $appliedPath
        Assert-Equal 0 (Invoke-Apply -Environment $environment -Apply).Exit 'zonder toegepast-bestand is er niets dat in de weg zit'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een fout in een stap geeft afsluitcode 1 en legt het profiel niet vast als toegepast' -Action {
    $environment = New-ApplyEnvironment
    try {
        $result = Invoke-Apply -Environment $environment -Apply -FirewallApplier { param($Plan) throw 'firewall-kapot' }
        Assert-Equal 1 $result.Exit 'fout in de firewall'
        Assert-True ($result.Text -match 'stap firewall mislukt: firewall-kapot') 'de stap staat in de melding'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) 'niet als toegepast vastgelegd'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\firewall-expected.json'))) 'geen verwachte regels na een fout'

        $broken = { param($Action, $Arguments) if ($Action -eq 'set-policy') { throw 'applocker-kapot' }; return 'ok' }
        Reset-ApplyOutputs -Environment $environment
        $result = Invoke-Apply -Environment $environment -Apply -AppLockerRunner $broken
        Assert-Equal 1 $result.Exit 'fout bij AppLocker'
        Assert-True ($result.Text -match 'stap applocker mislukt: applocker-kapot') 'de stap staat in de melding'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applocker.sha256'))) 'geen vingerafdruk na een fout'
        Assert-True (-not (Test-Path -LiteralPath $environment.Gpo)) 'het beleid is niet geschreven na de fout'

        Remove-Item -LiteralPath (Join-Path $environment.Root 'policy\appcontrol\packs\rise-testapp.cip')
        Reset-ApplyOutputs -Environment $environment
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 1 $result.Exit 'fout bij het klaarzetten van een beleidsbestand'
        Assert-True ($result.Text -match 'stap appcontrol mislukt') 'de stap staat in de melding'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'AppLocker is niet verder gegaan na de fout'

        $empty = Join-Path $environment.Workspace 'leeg'
        New-Item -ItemType Directory -Path $empty | Out-Null
        $output = & $applyScript -Root $environment.Root -LibPath $empty
        Assert-Equal 1 $LASTEXITCODE 'ontbrekende module: afsluitcode 1'
        Assert-True ((@($output) -join ' ') -match 'FOUT: de module RiseVm is niet te laden') 'melding over de module'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een mislukte firewall krijgt een eigen afsluitcode en wordt niet als toegepast vastgelegd; first-boot maakt er de reden van' -Action {
    $environment = New-ApplyEnvironment
    try {
        $cases = @(
            @{ Message = 'firewall-agent-unreachable: wireserver-80=blocked (de firewall is teruggedraaid)'; Exit = 21; Code = 'firewall-agent-unreachable' },
            @{ Message = 'firewall-dns-unreachable: dns=timeout (de firewall is teruggedraaid)'; Exit = 22; Code = 'firewall-dns-unreachable' },
            @{ Message = 'firewall-apply-failed: regel maken kan niet (de firewall is teruggedraaid)'; Exit = 23; Code = 'firewall-apply-failed' },
            @{ Message = 'firewall-rollback-failed: firewall-agent-unreachable (x); uitgaand weer open'; Exit = 24; Code = 'firewall-rollback-failed' },
            @{ Message = 'firewall-keyword-empty: exam.example.nl=leeg (de firewall is teruggedraaid)'; Exit = 25; Code = 'firewall-keyword-empty' },
            @{ Message = 'firewall-kapot'; Exit = 1; Code = 'apply-profile-failed' },
            @{ Message = 'iets anders'; Exit = 1; Code = 'apply-profile-failed' }
        )
        foreach ($case in $cases) {
            Reset-ApplyOutputs -Environment $environment
            $message = [string] $case.Message
            $result = Invoke-Apply -Environment $environment -Apply -FirewallApplier { param($Plan, $Verify) throw $message }.GetNewClosure()
            Assert-Equal $case.Exit $result.Exit ('afsluitcode voor: ' + $message)
            Assert-True ($result.Text -match 'stap firewall mislukt: ') ('de stap staat in de melding: ' + $message)
            Assert-Equal $case.Code (Get-RiseApplyProfileFailureCode -ExitCode $result.Exit) ('de reden in de staat van de eerste start: ' + $message)
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) 'niet als toegepast vastgelegd'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\firewall-expected.json'))) 'geen verwachte regels na een mislukte firewall'
        }
        # Een mislukking in een andere stap houdt afsluitcode 1, ook als de melding op een firewallcode lijkt.
        Reset-ApplyOutputs -Environment $environment
        $broken = { param($Action, $Arguments) if ($Action -eq 'set-policy') { throw 'firewall-agent-unreachable: nep' }; return 'ok' }
        $result = Invoke-Apply -Environment $environment -Apply -AppLockerRunner $broken
        Assert-Equal 1 $result.Exit 'alleen de stap firewall geeft een firewallcode'
        Assert-Equal 'apply-profile-failed' (Get-RiseApplyProfileFailureCode -ExitCode 0x10) 'een onbekende afsluitcode'
        Assert-Equal 1 (Get-RiseApplyProfileExitCode -Code $null) 'geen code geeft afsluitcode 1'
        Assert-Equal 1 (Get-RiseApplyProfileExitCode -Code 'firewall-agent-unreachable-x') 'een code die er alleen op lijkt geeft afsluitcode 1'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: de firewall krijgt het plan, de controle en het pad van de momentopname; de uitvoer komt in het logboek' -Action {
    $environment = New-ApplyEnvironment
    try {
        $captured = @{ Plan = $null; Verify = $null }
        $applier = {
            param($Plan, $Verify)
            $captured.Plan = $Plan
            $captured.Verify = $Verify
            return @('momentopname: 3 regels en 3 profielen vastgelegd', 'gedaan: stap', 'controle: wireserver-80=ok')
        }.GetNewClosure()
        $verifier = { [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'nep' } }
        $result = Invoke-Apply -Environment $environment -Apply -FirewallApplier $applier -FirewallVerifier $verifier
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ([object]::ReferenceEquals($verifier, $captured.Verify)) 'de controle van de aanroeper gaat naar de applier'
        $operations = @($captured.Plan | ForEach-Object { $_.Operation })
        Assert-Equal 'RemoveRiseRules' $operations[0] 'het plan begint met de eigen regels'
        Assert-Equal 'RemoveForeignRules,SetProfile,SetProfile,SetProfile' ($operations[($operations.Count - 4)..($operations.Count - 1)] -join ',') 'en eindigt met de vreemde regels en standaard dicht'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\apply-profile.log'))
        Assert-True ($log.Contains('firewall: momentopname: 3 regels en 3 profielen vastgelegd') -and $log.Contains('firewall: controle: wireserver-80=ok')) 'wat de firewall deed staat in het logboek'
        Assert-True ($log.Contains('firewall toegepast: 3 regels')) 'en het aantal regels'

        # Zonder eigen controle maakt apply-profile er een die als SYSTEM de WireServer en DNS probeert.
        $captured.Verify = $null
        Reset-ApplyOutputs -Environment $environment
        $result = Invoke-Apply -Environment $environment -Apply -FirewallApplier $applier
        Assert-Equal 0 $result.Exit 'afsluitcode zonder eigen controle'
        Assert-True ($captured.Verify -is [scriptblock] -and $captured.Verify.ToString().Contains('Test-RiseAgentReachable')) 'de standaardcontrole roept Test-RiseAgentReachable aan'
        Assert-True ($captured.Verify.ToString().Contains('Invoke-RiseKeywordVerification')) 'en daarna de controle van de trefwoorden (hun adressen vullen)'
        Assert-True ($captured.Verify.ToString().Contains('Write-RiseLog')) 'en schrijft de uitkomst in het logboek'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: de taak die de trefwoorden bij het opstarten vult wordt na de firewall geregistreerd; mislukt dat, dan is het profiel niet als toegepast vastgelegd' -Action {
    $environment = New-ApplyEnvironment
    try {
        $failing = { param($Name, $TaskXml) throw 'toegang geweigerd' }
        $result = Invoke-Apply -Environment $environment -Apply -TaskRegistrar $failing
        Assert-Equal 1 $result.Exit 'afsluitcode 1'
        Assert-True ($result.Text -match 'stap prehydrate-task mislukt: toegang geweigerd') 'de melding noemt de stap en de reden'
        Assert-True (Test-Path -LiteralPath (Join-Path $environment.Root 'state\firewall-expected.json')) 'de firewall zelf is wel toegepast en vastgelegd'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'state\applied-profile.json'))) 'maar het profiel is niet als toegepast vastgelegd, dus de eerste start probeert het opnieuw'

        # In een plan (zonder -Apply) wordt er niets geregistreerd en niets gemeld over de taak, behalve de regel in het plan.
        Reset-ApplyOutputs -Environment $environment
        $plan = Invoke-Apply -Environment $environment
        Assert-Equal 0 $plan.Exit 'plan'
        Assert-Equal 0 $environment.Seen.Tasks.Count 'geen taak geregistreerd in een plan'
        Assert-True ($plan.Text -match 'Daarna de taak RISE Firewall Prehydrate') 'het plan noemt de taak'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: een toestemming voor SYSTEM en een inkomende regel komen met localUser en richting in state\firewall-expected.json en in de vergelijking van de probe' -Action {
    $environment = New-ApplyEnvironment
    try {
        $base = '{"schemaVersion":1,"rules":[' +
        '{"name":"rise-azure-wireserver","action":"Allow","direction":"Outbound","protocol":"TCP","remoteAddresses":["168.63.129.16"],"remotePorts":[80,32526],"localUser":"D:(A;;CC;;;S-1-5-18)"},' +
        '{"name":"rise-dhcp-client-reply","action":"Allow","direction":"Inbound","protocol":"UDP","remotePorts":[67],"service":"Dhcp"}]}'
        [IO.File]::WriteAllText((Join-Path $environment.Root 'policy\firewall\base.json'), $base, [Text.Encoding]::ASCII)
        $result = Invoke-Apply -Environment $environment -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $expectedJson = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\firewall-expected.json'))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $expectedJson -SchemaFile 'firewall-expected.schema.json').Count 'firewall-expected.json volgens het schema'
        $details = @(($expectedJson | ConvertFrom-Json).details)
        $wire = $details | Where-Object { $_.name -eq 'rise-azure-wireserver' }
        Assert-Equal 'D:(A;;CC;;;S-1-5-18)' $wire.localUser 'de platformregel is aan SYSTEM gebonden'
        Assert-True ($null -eq $wire.service -and $null -eq $wire.program) 'en noemt geen service en geen programma'
        $reply = $details | Where-Object { $_.name -eq 'rise-dhcp-client-reply' }
        Assert-Equal 'Inbound|UDP|67|Dhcp' ($reply.direction + '|' + $reply.protocol + '|' + (@($reply.remotePort) -join ',') + '|' + $reply.service) 'het DHCP-antwoord is inkomend en aan de service gebonden'
        Assert-True ($null -eq $reply.localUser) 'zonder gebruiker'

        # De probe vergelijkt de actieve regels met wat het plan vastlegde, ook de gebruiker (en Windows schrijft SYSTEM als SY).
        $plan = $environment.Seen.Plans[0]
        $actual = @(ConvertTo-RuntimeActualFirewallDetails -Plan $plan)
        $names = @($actual | ForEach-Object { $_.Name.ToLowerInvariant() })
        $same = Test-RiseFirewallDetails -ExpectedDetails $details -ActualDetails $actual -Names $names
        Assert-True $same.Ok ('het plan en de actieve regels zijn gelijk: ' + ($same.Differences -join ','))
        ($actual | Where-Object { $_.Name -eq 'rise-azure-wireserver' }).LocalUser = 'O:LSD:(A;;CC;;;SY)'
        Assert-True (Test-RiseFirewallDetails -ExpectedDetails $details -ActualDetails $actual -Names $names).Ok 'SYSTEM als SY in de SDDL van Windows is dezelfde gebruiker'
        ($actual | Where-Object { $_.Name -eq 'rise-azure-wireserver' }).LocalUser = 'Any'
        Assert-Equal 'rise-azure-wireserver:local-user' ((Test-RiseFirewallDetails -ExpectedDetails $details -ActualDetails $actual -Names $names).Differences -join ',') 'een regel die niet meer aan SYSTEM gebonden is, wijkt af'
        ($actual | Where-Object { $_.Name -eq 'rise-azure-wireserver' }).LocalUser = 'O:LSD:(A;;CC;;;WD)'
        Assert-Equal 'rise-azure-wireserver:local-user' ((Test-RiseFirewallDetails -ExpectedDetails $details -ActualDetails $actual -Names $names).Differences -join ',') 'een regel voor iedereen wijkt af'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'apply-profile: het netwerk van het profiel wordt strikte regels aan de programma''s van de applicaties; zonder toestemming in het plafond is het profiel ongeldig' -Action {
    $environment = New-ApplyEnvironment
    try {
        $profilePath = Join-Path $environment.Root 'state\profile.json'
        $ceilingPath = Join-Path $environment.Root 'policy\ceiling.json'
        $withNetwork = '{"schemaVersion":1,"profileId":"exam-net","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start","network":{"endpoints":[' +
        '{"name":"licentie","host":"93.184.216.34","protocol":"tcp","ports":[27000],"purpose":"license","apps":["rise-testapp"]},' +
        '{"name":"dienst","host":"api.example.nl","protocol":"https","ports":[443],"purpose":"service","apps":["rise-testapp"]}]}}'
        [IO.File]::WriteAllText($profilePath, $withNetwork, [Text.Encoding]::ASCII)
        $resolver = { param($HostName) if ($HostName -eq 'api.example.nl') { return '93.184.216.34' }; return '192.0.2.10' }

        # Het plafond van de testmap noemt examNetwork niet: dan zijn er geen eindpunten van het profiel toegestaan.
        $result = Invoke-Apply -Environment $environment -Apply -Resolver $resolver
        Assert-Equal 1 $result.Exit 'zonder examNetwork in het plafond: afsluitcode 1'
        Assert-True ($result.Text -match 'FOUT: het profiel is ongeldig: network-not-allowed') ('de reden: ' + $result.Text)
        Assert-Equal 0 $environment.Seen.Plans.Count 'de firewall is niet aangepast'

        [IO.File]::WriteAllText($ceilingPath, '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl","docs.example.nl"],"examNetwork":{"profileEndpoints":"none"}}', [Text.Encoding]::ASCII)
        $none = Invoke-Apply -Environment $environment -Apply -Resolver $resolver
        Assert-True ($none.Exit -eq 1 -and $none.Text -match 'network-not-allowed') 'ook met profileEndpoints none'

        [IO.File]::WriteAllText($ceilingPath, '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl","docs.example.nl"],"examNetwork":{"profileEndpoints":"allow"}}', [Text.Encoding]::ASCII)
        $result = Invoke-Apply -Environment $environment -Apply -Resolver $resolver
        Assert-Equal 0 $result.Exit ('met allow: ' + $result.Text)
        $plan = $environment.Seen.Plans[0]
        $rules = @($plan | Where-Object { $_.Operation -ceq 'CreateRule' })
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1,rise-net-dienst-1,rise-net-dienst-2,rise-net-licentie-1,rise-net-licentie-2,rise-testapp-license' (($rules | ForEach-Object { $_.Name }) -join ',') 'per eindpunt en per programma een regel'
        $helper = 'C:\Program Files\RISE Testapp\helper\testhelper.exe'
        $starter = 'C:\Program Files\RISE Testapp\testapp.exe'
        foreach ($rule in @($rules | Where-Object { $_.Name -like 'rise-net-*' })) {
            Assert-True ($rule.Program -ceq $helper -or $rule.Program -ceq $starter) ($rule.Name + ': gebonden aan het startbestand of een kindproces van de applicatie')
            Assert-Equal 'Outbound|Allow|TCP' ($rule.Direction + '|' + $rule.Action + '|' + $rule.Protocol) ($rule.Name + ': uitgaand, toestaan, TCP')
        }
        $license = @($rules | Where-Object { $_.Name -eq 'rise-net-licentie-2' })[0]
        Assert-Equal '93.184.216.34|27000|' ((@($license.RemoteAddress) -join ',') + '|' + (@($license.RemotePort) -join ',') + '|' + (@($license.RemoteKeywordId) -join ',')) 'een IPv4-adres is een vast adres, zonder trefwoord'
        $service = @($rules | Where-Object { $_.Name -eq 'rise-net-dienst-2' })[0]
        Assert-Equal '|443|1' ((@($service.RemoteAddress) -join ',') + '|' + (@($service.RemotePort) -join ',') + '|' + @($service.RemoteKeywordId).Count) 'een FQDN is een trefwoord, zonder vast adres'
        $keywords = @($plan | Where-Object { $_.Operation -ceq 'CreateKeyword' })
        $strictByHost = @{}
        foreach ($keyword in $keywords) { $strictByHost[[string] $keyword.Keyword] = [bool] $keyword.Strict }
        Assert-Equal 'api.example.nl=True,exam.example.nl=False,license.example.nl=False' (($strictByHost.Keys | Sort-Object | ForEach-Object { $_ + '=' + $strictByHost[$_] }) -join ',') 'alleen het trefwoord van een eindpunt van het profiel is strikt'

        $expectedJson = [IO.File]::ReadAllText((Join-Path $environment.Root 'state\firewall-expected.json'))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $expectedJson -SchemaFile 'firewall-expected.schema.json').Count 'firewall-expected.json volgens het schema'
        $expectedKeywords = @(($expectedJson | ConvertFrom-Json).keywords)
        Assert-Equal 'api.example.nl=True,exam.example.nl=False,license.example.nl=False' (($expectedKeywords | ForEach-Object { $_.host + '=' + $_.strict }) -join ',') 'de trefwoorden en hun strengheid staan in de verwachte staat'

        # Een host die bij het plan al naar een prive-adres wijst, is voor een eindpunt van het profiel een fout voordat er iets verandert.
        Reset-ApplyOutputs -Environment $environment
        $private = { param($HostName) return '10.1.2.3' }
        $rejected = Invoke-Apply -Environment $environment -Apply -Resolver $private
        Assert-Equal 1 $rejected.Exit 'een prive-adres bij een eindpunt van het profiel'
        Assert-True ($rejected.Text -match 'stap firewall-plan mislukt') 'de stap staat in de melding'
        Assert-Equal 0 $environment.Seen.Plans.Count 'de firewall is niet aangepast'
        Assert-Equal 0 $environment.Seen.AppLocker.Count 'er is niets gewijzigd'
    }
    finally {
        Remove-ApplyEnvironment -Environment $environment
    }
}

Write-TestSummary
