Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Build-Policy.ps1 draait met de echte generators
# en de echte bronnen van image/policy in een tijdelijke map (-Root, -BuildRoot en -ShellDirectory zijn verlegd).
# ConfigCI is niet nodig: een nep-compiler en een nep-scan vervangen ConvertFrom-CIPolicy en New-CIPolicy (de haken
# -Compiler en -Scanner). De live test Live-BuildPolicy.vm.ps1 doet het met de echte compiler. Er verandert niets aan
# deze machine: geen CiPolicies, AppLocker, firewall, register of geplande taken.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'BuildPolicyHelpers.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
Import-RuntimeModule -Path (Join-Path (Get-ImageRoot) 'policy\appcontrol\RiseAppControlPolicy.psm1')

$imageRoot = Get-ImageRoot
$vmDirectory = Join-Path $imageRoot 'build\vm'
$expectedFiles = @(
    'appcontrol\base-allow.cip', 'appcontrol\base-deny.cip', 'appcontrol\packs\rise-testapp.cip', 'applocker\applocker.json',
    'firewall\base.json', 'gpo\machine\Registry.pol', 'gpo\nonadmin\Registry.pol', 'ceiling.json', 'manifest.json'
)
$packWithEndpoints = '{"schemaVersion":1,"name":"rise-testapp","displayName":"RISE testapplicatie","publisher":"RISE","version":"1.0.0","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Testapplicatie","arguments":[]}],"children":[{"path":"helper\\testhelper.exe","reason":"De testapplicatie start dit hulpprogramma zelf."}],"endpoints":[{"host":"license.example.nl","ports":[27000],"protocol":"tcp","purpose":"Licentieserver van de test"},{"host":"192.0.2.5","ports":[443,8443],"protocol":"udp","purpose":"Een vast adres"}],"canExecuteCode":false,"updatesDisabled":true}'

function Read-Json {
    param([string] $Path)
    return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json)
}

function Get-TreeHashes {
    param([string] $Path)
    $map = @{}
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -Recurse -File)) {
        $map[$file.FullName.Substring($Path.Length)] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return $map
}

function Assert-Ascii {
    param([string] $Path, [string] $Name)
    foreach ($byte in [System.IO.File]::ReadAllBytes($Path)) {
        if ($byte -gt 127) { throw "$Name bevat een teken buiten ASCII." }
    }
}

Invoke-ImageTest -Name 'Build-Policy: het plan schrijft niets en noemt elk bestand van de boom' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        $hooks = New-BuildPolicyHooks
        $before = (Get-FileSnapshot -Path $environment.Workspace) -join "`n"
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'Build-Policy\.ps1 \(plan\)') 'het is een plan'
        foreach ($relative in $expectedFiles) {
            Assert-True ($result.Text.Contains('PLAN: ' + (Join-Path $environment.Policy $relative))) "het plan noemt $relative"
        }
        Assert-True ($result.Text -match 'modus van applicatiecontrole: audit \(configuratie\)') 'het plan noemt de modus en de bron'
        Assert-True ($result.Text -match 'pakket rise-testapp: 1 applicatie\(s\), 1 programma\(s\), 0 eindpunt\(en\), 0 firewallregel\(s\)') 'het plan noemt het pakket'
        Assert-True ($result.Text -match 'WAARSCHUWING: platformonderdelen zonder vastgestelde ondertekenaar') 'een auditbouw mag onopgeloste ondertekenaars hebben, met een waarschuwing'
        Assert-Equal 0 $hooks.State.Compiled.Count 'niets gecompileerd'
        Assert-Equal 0 $hooks.State.Scans.Count 'niets gescand'
        Assert-Equal $before ((Get-FileSnapshot -Path $environment.Workspace) -join "`n") 'er is niets veranderd in de omgeving'
        Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) 'policy\ bestaat niet na een plan'
        foreach ($line in $result.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,700}\z') 'ASCII en niet te lang' }
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy -Apply (audit): de boom van het runtime-contract, met auditversies van beide basisbeleiden' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit'
    try {
        $hooks = New-BuildPolicyHooks
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        $policy = $environment.Policy
        foreach ($relative in $expectedFiles) {
            Assert-True (Test-Path -LiteralPath (Join-Path $policy $relative) -PathType Leaf) "bestaat: $relative"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $policy 'firewall\packs\rise-testapp.json'))) 'rise-testapp heeft geen eindpunten, dus geen firewallbestand'
        Assert-Equal 'base-allow.xml,base-deny.xml,rise-testapp.xml' ($hooks.State.Compiled -join ',') 'drie beleidsbestanden gecompileerd'
        Assert-Equal 'rise,pack' ($hooks.State.Scans -join ',') 'de RISE-bestanden en de map van het pakket zijn gescand'
        # De omvang van de aanvulling per pakket staat in de uitvoer, en als regel die met WAARSCHUWING begint: alleen die regels komen van een geslaagde stap in de samenvatting van de pijplijn.
        Assert-True ($result.Text -match '(?m)^- aanvulling rise-testapp: \d+ hashregels, \d+ ondertekenaarsregels, \d+ bestandsregels \(naam en versie\); mappen erbij: geen; XML \d+ bytes, \.cip \d+ bytes; scan \d+ s, regels maken \d+ s \(met de mappen erbij\), compileren \d+ s\r?$') ('de aanvulling staat in de uitvoer: ' + $result.Text)
        $infoLines = @($result.Lines | Where-Object { $_ -cmatch '\AWAARSCHUWING: informatie, geen fout: aanvulling rise-testapp: \d+ hashregels, \d+ ondertekenaarsregels, \d+ bestandsregels, 0 map\(pen\) erbij, XML \d+ bytes, \.cip \d+ bytes, scan \d+ s, regels maken \d+ s, compileren \d+ s\z' })
        Assert-Equal 1 $infoLines.Count 'een WAARSCHUWING-regel met de omvang per pakket'
        Assert-True ($infoLines[0].Length -le 240) 'kort genoeg voor de samenvatting'
        Assert-True ($result.Lines.IndexOf($infoLines[0]) -gt $result.Lines.IndexOf('Build-Policy.ps1 klaar.') - 3) 'helemaal aan het eind, binnen de laatste 4 KB van de uitvoer'

        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        $modes = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-allow.xml'), (Join-Path $work 'base-deny.xml')))
        Assert-Equal 'audit,audit' (($modes | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden in auditmodus'
        foreach ($mode in $modes) { Assert-True ($mode.Options -contains 3) ('optie 3 in ' + $mode.Name) }
        Assert-True ($modes[0].Options -contains 17) 'optie 17 in de toegestane lijst'
        Assert-True (-not ($modes[1].Options -contains 17)) 'optie 17 niet in de verbodslijst'
        foreach ($mode in $modes) { Assert-True (-not ($mode.Options -contains 11)) ('optie 11 niet in ' + $mode.Name) }
        $supplementalPath = Join-Path $work 'packs\rise-testapp.xml'
        $lint = Test-RiseAppControlSupplemental -Path $supplementalPath
        Assert-True $lint.IsValid ('de aanvulling voldoet aan de toets: ' + ($lint.Errors -join '; '))
        $supplemental = [xml] [System.IO.File]::ReadAllText($supplementalPath)
        Assert-Equal $modes[0].PolicyId ([string] $supplemental.SiPolicy.BasePolicyID).ToUpperInvariant() 'de aanvulling hoort bij de toegestane lijst'

        $ceiling = Read-Json (Join-Path $policy 'ceiling.json')
        Assert-Equal 1 @($ceiling.packs).Count 'een pakket in het plafond'
        Assert-Equal 'rise-testapp' $ceiling.packs[0].name 'naam van het pakket'
        Assert-Equal 'rise-testapp' (@($ceiling.packs[0].apps) -join ',') 'het id van het startbestand'
        Assert-Equal 'example.com' (@($ceiling.sites) -join ',') 'de websites uit de configuratie'
        $violations = @(Test-JsonAgainstSchema -Json ([System.IO.File]::ReadAllText((Join-Path $policy 'ceiling.json'))) -SchemaFile 'ceiling.schema.json')
        Assert-Equal 0 $violations.Count ('ceiling.json volgt het schema: ' + ($violations -join '; '))

        Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $imageRoot 'policy\applocker\applocker.json'))) ([System.IO.File]::ReadAllText((Join-Path $policy 'applocker\applocker.json'))) 'applocker.json is de bron'
        Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $imageRoot 'policy\firewall\base.json'))) ([System.IO.File]::ReadAllText((Join-Path $policy 'firewall\base.json'))) 'firewall\base.json is de bron'
        foreach ($scope in 'machine', 'nonadmin') {
            $settings = @(Read-RiseRegistryPol -Path (Join-Path $policy ('gpo\' + $scope + '\Registry.pol')) -Scope $scope)
            Assert-True ($settings.Count -gt 0) "Registry.pol van de laag $scope bevat instellingen"
            Assert-True (@($settings | Where-Object { $_.key -like '*\Microsoft\Edge' -and $_.name -eq 'URLAllowlist' }).Count -eq 0) 'de websites van Edge komen niet uit de build'
        }
        $edge = @(Read-RiseRegistryPol -Path (Join-Path $policy 'gpo\machine\Registry.pol') -Scope machine | Where-Object { $_.key -like '*\Edge\URLAllowlist' -or $_.key -like '*\Edge\URLBlocklist' -or $_.name -eq 'HomepageLocation' })
        Assert-Equal 0 $edge.Count 'geen websitelijst en geen startpagina in Registry.pol van de build'

        $manifestPath = Join-Path $policy 'manifest.json'
        $shellSha = (Get-FileHash -LiteralPath $environment.ShellExe -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal $shellSha (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path $manifestPath) 'de runtime leest de hash van RiseShell.exe uit manifest.json'
        $manifest = Read-Json $manifestPath
        Assert-Equal 1 $manifest.schemaVersion 'schemaVersion 1'
        $byPath = @{}
        foreach ($entry in $manifest.files) {
            Assert-True ([string] $entry.sha256 -cmatch '\A[0-9a-f]{64}\z') "sha256 van $($entry.path) is 64 kleine hexadecimale tekens"
            $byPath[[string] $entry.path] = [string] $entry.sha256
        }
        Assert-Equal $shellSha $byPath['C:\Program Files\RISE\Shell\RiseShell.exe'] 'het pad van de shell is het pad op de VM'
        $helperSha = (Get-FileHash -LiteralPath (Join-Path $environment.Root 'bin\RiseLaunchHelper.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal $helperSha $byPath['C:\RISE\bin\RiseLaunchHelper.exe'] 'de hulp-exe van de launcher staat op zijn pad op de VM met zijn SHA-256'
        Assert-Equal $helperSha (Get-RiseManifestHash -FileName 'RiseLaunchHelper.exe' -Path $manifestPath) 'de runtime leest de hash van RiseLaunchHelper.exe uit manifest.json'
        # De installatiebestanden van de AVD-agent (stap vendor): pad, SHA-256 en de versie uit de bestandsnaam; register-host.ps1 controleert ze hiertegen.
        $agentMsi = 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.16170.300.msi'
        $bootLoaderMsi = 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64-1.0.11388.1600.msi'
        foreach ($msi in @(@{ Name = $agentMsi; Version = '1.0.16170.300' }, @{ Name = $bootLoaderMsi; Version = '1.0.11388.1600' })) {
            $msiSha = (Get-FileHash -LiteralPath (Join-Path $environment.Root ('vendor\' + $msi.Name)) -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-Equal $msiSha $byPath['C:\RISE\vendor\' + $msi.Name] ('het manifest noemt ' + $msi.Name + ' met zijn SHA-256')
            Assert-Equal $msiSha (Get-RiseManifestHash -FileName $msi.Name -Path $manifestPath) ('de runtime leest de hash van ' + $msi.Name)
            $entry = @($manifest.files | Where-Object { $_.path -eq ('C:\RISE\vendor\' + $msi.Name) })[0]
            Assert-Equal $msi.Version ([string] $entry.version) ('de versie van ' + $msi.Name + ' staat in het manifest')
        }
        Assert-True (@($manifest.files | Where-Object { $_.path -notlike 'C:\RISE\vendor\*' -and $null -ne $_.PSObject.Properties['version'] }).Count -eq 0) 'alleen de installatiebestanden hebben een versie'
        Assert-True (($hooks.State.Scans -contains 'rise')) 'de RISE-bestanden zijn gescand'
        foreach ($file in @(Get-ChildItem -LiteralPath $policy -Recurse -File)) {
            if ($file.Name -eq 'manifest.json') { continue }
            $logical = 'C:\RISE' + $file.FullName.Substring($environment.Root.Length)
            Assert-True ($byPath.ContainsKey($logical)) "het manifest noemt $logical"
            Assert-Equal (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant() $byPath[$logical] "sha256 van $logical"
        }
        Assert-Equal ($expectedFiles.Count + 3) $manifest.files.Count 'het manifest noemt de bestanden van policy\ (zonder zichzelf), de shell, de hulp-exe en de twee installatiebestanden van de AVD-agent'
        $paths = @($manifest.files | ForEach-Object { ([string] $_.path).ToLowerInvariant() })
        $sorted = @($paths | Sort-Object)
        Assert-Equal ($sorted -join '|') ($paths -join '|') 'het manifest is gesorteerd'

        foreach ($relative in 'ceiling.json', 'manifest.json') {
            $path = Join-Path $policy $relative
            Assert-Ascii -Path $path -Name $relative
            Assert-True (-not ([System.IO.File]::ReadAllText($path).Contains("`r"))) "$relative heeft LF als regeleinde"
        }
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy -Apply: de scan van de map Windows voegt een nieuwe beschrijfbare map toe aan applocker.json en laat mappen met een uitzondering met rust' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        Import-Module -Name (Join-Path $environment.Lib 'RiseAppControl.psm1') -Force -Global -DisableNameChecking
        $source = [System.IO.File]::ReadAllText((Join-Path $imageRoot 'policy\applocker\applocker.json'))
        $sourceData = $source | ConvertFrom-Json
        $hooks = New-BuildPolicyHooks
        $hooks.State.WritableFolders = @(
            [pscustomobject]@{ Relative = '%WINDIR%\Temp\sub'; Rights = 'Users: FullControl' }
            [pscustomobject]@{ Relative = '%WINDIR%\Vendor\Cache\Deep'; Rights = 'Users: CreateFiles' }
            [pscustomobject]@{ Relative = '%WINDIR%\Vendor\Cache'; Rights = 'Users: Modify' }
            [pscustomobject]@{ Relative = '%WINDIR%\Andere'; Rights = '' }
        )
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match 'de scan van de map Windows vond 4 beschrijfbare map\(pen\), 2 nog geen uitzondering') 'de uitvoer noemt wat gevonden en wat nieuw is'
        Assert-Equal 1 $hooks.State.FolderScans 'een scan'
        $stagedPath = Join-Path $environment.Policy 'applocker\applocker.json'
        Assert-Ascii -Path $stagedPath -Name 'applocker.json'
        Assert-True (-not ([System.IO.File]::ReadAllText($stagedPath).Contains("`r"))) 'applocker.json heeft LF als regeleinde'
        $staged = Read-Json $stagedPath
        $paths = @($staged.windowsFolder.pathExceptions | ForEach-Object { [string] $_.path })
        $sourcePaths = @($sourceData.windowsFolder.pathExceptions | ForEach-Object { [string] $_.path })
        Assert-Equal ($sourcePaths.Count + 2) $paths.Count 'twee uitzonderingen erbij: de bovenste nieuwe mappen'
        Assert-Equal ($sourcePaths -join '|') ((@($paths | Select-Object -First $sourcePaths.Count)) -join '|') 'de bestaande uitzonderingen staan er nog in dezelfde volgorde'
        Assert-Equal '%WINDIR%\Andere\*|%WINDIR%\Vendor\Cache\*' ((@($paths | Select-Object -Last 2)) -join '|') 'de nieuwe uitzonderingen op pad, gesorteerd en zonder de submap'
        $added = @($staged.windowsFolder.pathExceptions | Select-Object -Last 2)
        foreach ($entry in $added) {
            Assert-Equal 'gemeten' ([string] $entry.evidence) 'evidence'
            Assert-Equal 'meting-bouw' (@($entry.source) -join ',') 'bron'
        }
        Assert-True (([string] $added[1].note).Contains('Users: Modify')) 'de rechten staan in de toelichting'
        Assert-Equal ($sourceData.toolRules.tools.Count) $staged.toolRules.tools.Count 'de hulpprogramma''s zijn niet veranderd'
        Assert-Equal (($sourceData.bronnen.PSObject.Properties.Name) -join ',') (($staged.bronnen.PSObject.Properties.Name) -join ',') 'de bronnen zijn niet veranderd'
        $xml = Get-RiseAppLockerXml -PolicyRoot $environment.Policy -Apps @()
        Assert-True ($xml.Contains('Path="%WINDIR%\Vendor\Cache\*"')) 'de generator maakt er een uitzondering op de regel voor Windows van'

        $one = Get-TreeHashes -Path $environment.Policy
        $again = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $again.Exit ('tweede keer: ' + $again.Text)
        $two = Get-TreeHashes -Path $environment.Policy
        foreach ($key in $one.Keys) { Assert-Equal $one[$key] $two[$key] "ongewijzigd: $key" }

        # Een map buiten Windows of met .. in de naam laat de build mislukken, en een gedekte map doet niets.
        foreach ($case in @(@{ Relative = 'C:\Elders\Map'; Pattern = 'writable-folder-invalid' }, @{ Relative = '%WINDIR%\a..b'; Pattern = 'writable-folder-invalid' })) {
            $badHooks = New-BuildPolicyHooks
            $badHooks.State.WritableFolders = @([pscustomobject]@{ Relative = $case.Relative; Rights = '' })
            $bad = Invoke-BuildPolicyScript -Environment $environment -Hooks $badHooks -Apply
            Assert-Equal 1 $bad.Exit ('een ongeldige map stopt de build: ' + $case.Relative)
            Assert-True ($bad.Text -match $case.Pattern) ('de melding noemt de reden: ' + $bad.Text)
        }
        $quietHooks = New-BuildPolicyHooks
        $quietHooks.State.WritableFolders = @([pscustomobject]@{ Relative = '%WINDIR%\Temp'; Rights = 'Users: FullControl' }, [pscustomobject]@{ Relative = '%WINDIR%\System32\Tasks\Mozilla'; Rights = '' })
        $quiet = Invoke-BuildPolicyScript -Environment $environment -Hooks $quietHooks -Apply
        Assert-Equal 0 $quiet.Exit ('gedekte mappen: ' + $quiet.Text)
        Assert-Equal $source ([System.IO.File]::ReadAllText($stagedPath)) 'zonder nieuwe mappen is applocker.json een kopie van de bron'
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy -Apply: een tweede keer geeft precies dezelfde bestanden' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        $first = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $first.Exit ('eerste keer: ' + $first.Text)
        $one = Get-TreeHashes -Path $environment.Policy
        $second = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $second.Exit ('tweede keer: ' + $second.Text)
        $two = Get-TreeHashes -Path $environment.Policy
        Assert-Equal ($one.Count) ($two.Count) 'hetzelfde aantal bestanden'
        foreach ($key in $one.Keys) { Assert-Equal $one[$key] $two[$key] "ongewijzigd: $key" }
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy: een gehandhaafde bouw heeft optie 3 nergens en weigert onopgeloste ondertekenaars' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced'
    try {
        $refused = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 1 $refused.Exit 'enforced met onopgeloste ondertekenaars is een fout'
        Assert-True ($refused.Text -match 'FOUT: platform-signers-unresolved') ('de reden: ' + $refused.Text)
        Assert-True ($refused.Text -match 'azure-guest-agent') 'de fout noemt de onderdelen'
        Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) 'er is niets geschreven'
        $plan = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
        Assert-Equal 1 $plan.Exit 'ook het plan weigert al'
    }
    finally { Remove-Environment $environment }

    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -ResolveSigners
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('met vastgestelde ondertekenaars slaagt het: ' + $result.Text)
        Assert-True ($result.Text -match 'modus van applicatiecontrole: enforced \(configuratie\)') 'de modus komt uit de configuratie'
        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        $modes = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-allow.xml'), (Join-Path $work 'base-deny.xml')) -RequireEnforced)
        Assert-Equal 'enforced,enforced' (($modes | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden gehandhaafd'
        foreach ($mode in $modes) { Assert-True (-not ($mode.Options -contains 3)) ('optie 3 niet in ' + $mode.Name) }
        $supplemental = Test-RiseAppControlPolicyMode -Path (Join-Path $work 'packs\rise-testapp.xml') -RequireEnforced
        Assert-True (-not ($supplemental.Options -contains 3)) 'optie 3 niet in de aanvulling'
        foreach ($name in 'base-allow.xml', 'base-deny.xml') {
            Assert-True (-not ([System.IO.File]::ReadAllText((Join-Path $work $name)) -match '(?i)Enabled:Audit Mode')) "$name noemt auditmodus nergens"
        }
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy stap 4b: de platformpaden uit platform-signers.json worden gecontroleerd, ook in het plan; een schrijfrecht voor een niet-beheerder of een onvolledige controle stopt een gehandhaafde toegestane lijst en is een waarschuwing in een auditversie' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit'
    try {
        $hooks = New-BuildPolicyHooks
        $plan = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks
        Assert-Equal 0 $plan.Exit ('het plan: ' + $plan.Text)
        Assert-Equal 8 $hooks.State.PlatformCalls.Count 'de controle draait ook in het plan (alleen lezen) voor de acht pad-regels'
        Assert-Equal 'azure-guest-agent|%OSDRIVE%\WindowsAzure\GuestAgent_*\*,azure-guest-agent|%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe,azure-extension-handlers|%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe,azure-run-command-v1|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\ExtensionEventLogger.dll,azure-run-command-v1|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\Newtonsoft.Json.dll,azure-run-command-v1|%OSDRIVE%\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\*\RunCommandExtension.exe,windows-installer-custom-actions|%OSDRIVE%\Windows\Installer\MSI*.tmp,windows-installer-custom-actions|%OSDRIVE%\Windows\Installer\MSI*.tmp-*\*' ($hooks.State.PlatformCalls -join ',') 'de echte patronen met het id van hun regel'
        Assert-True ($plan.Text.Contains('- platformpad azure-guest-agent %OSDRIVE%\WindowsAzure\GuestAgent_*\*: 3 map(pen) en 2 bestand(en) gecontroleerd, 0 probleem/problemen')) ('de regel per pad: ' + $plan.Text)
        Assert-True ($plan.Text -notmatch 'platform-path') 'geen fout'

        # Een auditversie: een schrijfrecht is een waarschuwing en de bouw gaat door.
        $dirty = New-BuildPolicyHooks
        $dirty.State.PlatformViolations = @('writable:Users:C:\WindowsAzure\GuestAgent_2.7.1', 'inherit-writable:Authenticated Users:C:\WindowsAzure')
        $audit = Invoke-BuildPolicyScript -Environment $environment -Hooks $dirty -Apply
        Assert-Equal 0 $audit.Exit ('een auditbouw gaat door: ' + $audit.Text)
        Assert-True ($audit.Text.Contains('    writable:Users:C:\WindowsAzure\GuestAgent_2.7.1')) 'het probleem staat in het logboek'
        Assert-True ($audit.Text -match 'WAARSCHUWING: 2 schrijfrecht\(en\) voor niet-beheerders op platformpaden \(alleen toegestaan zolang de toegestane lijst in audit staat') ('de waarschuwing: ' + $audit.Text)
        $incomplete = New-BuildPolicyHooks
        $incomplete.State.PlatformIncomplete = $true
        $unfinished = Invoke-BuildPolicyScript -Environment $environment -Hooks $incomplete
        Assert-Equal 0 $unfinished.Exit ('ook een onvolledige controle is in audit een waarschuwing: ' + $unfinished.Text)
        Assert-True ($unfinished.Text -match 'WAARSCHUWING: de controle van de platformpaden is onvolledig voor azure-guest-agent' -and $unfinished.Text.Contains(', ONVOLLEDIG')) 'de waarschuwing noemt de regel'
    }
    finally { Remove-Environment $environment }

    # Een gehandhaafde toegestane lijst weigert, en laat niets achter.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -ResolveSigners
    try {
        $dirty = New-BuildPolicyHooks
        $dirty.State.PlatformViolations = @('writable:Users:C:\WindowsAzure\GuestAgent_2.7.1')
        $refused = Invoke-BuildPolicyScript -Environment $environment -Hooks $dirty -Apply
        Assert-Equal 1 $refused.Exit 'een schrijfrecht stopt de gehandhaafde bouw'
        Assert-True ($refused.Text -match 'FOUT: platform-path-writable: .*\(1\): azure-guest-agent: writable:Users:C:\\WindowsAzure\\GuestAgent_2\.7\.1\.') ('de reden en het eerste probleem: ' + $refused.Text)
        Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) 'er is niets geschreven'
        $incomplete = New-BuildPolicyHooks
        $incomplete.State.PlatformIncomplete = $true
        $unfinished = Invoke-BuildPolicyScript -Environment $environment -Hooks $incomplete
        Assert-Equal 1 $unfinished.Exit 'een onvolledige controle stopt ook het plan'
        Assert-True ($unfinished.Text -match 'FOUT: platform-paths-incomplete: .* voor azure-guest-agent ') ('de reden: ' + $unfinished.Text)
        $clean = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $clean.Exit ('zonder problemen slaagt de gehandhaafde bouw: ' + $clean.Text)
    }
    finally { Remove-Environment $environment }

    # Alleen de toegestane lijst telt: met de verbodsbasis gehandhaafd en de lijst in audit blijft het een waarschuwing; met de lijst gehandhaafd en de verbodsbasis in audit niet.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -DenyBase 'enforced' -ResolveSigners
    try {
        $dirty = New-BuildPolicyHooks
        $dirty.State.PlatformViolations = @('writable:Users:C:\WindowsAzure\SecAgent')
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $dirty
        Assert-Equal 0 $result.Exit ('de lijst staat in audit: ' + $result.Text)
    }
    finally { Remove-Environment $environment }
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -AllowList 'enforced' -ResolveSigners
    try {
        $dirty = New-BuildPolicyHooks
        $dirty.State.PlatformViolations = @('writable:Users:C:\WindowsAzure\SecAgent')
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $dirty
        Assert-Equal 1 $result.Exit ('de lijst is gehandhaafd: ' + $result.Text)
        Assert-True ($result.Text -match 'FOUT: platform-path-writable') 'de reden'
    }
    finally { Remove-Environment $environment }

    # Zonder pad-regels (een bestand zonder veld paths) is er niets te controleren, en de controle wordt niet eens aangeroepen.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit'
    try {
        $signersPath = Join-Path $environment.BuildRoot 'policy\appcontrol\platform-signers.json'
        $document = [System.IO.File]::ReadAllText($signersPath) | ConvertFrom-Json
        foreach ($entry in $document.entries) { if ($null -ne $entry.PSObject.Properties['paths']) { $entry.PSObject.Properties.Remove('paths') } }
        [System.IO.File]::WriteAllText($signersPath, ($document | ConvertTo-Json -Depth 10), [System.Text.Encoding]::ASCII)
        $hooks = New-BuildPolicyHooks
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks
        Assert-Equal 0 $result.Exit ('zonder paden: ' + $result.Text)
        Assert-Equal 0 $hooks.State.PlatformCalls.Count 'de controle is niet aangeroepen'
        Assert-True ($result.Text.Contains('- platformpaden: platform-signers.json heeft geen pad-regels')) 'de regel zegt het'
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy: met de echte platformgegevens (vastgesteld en gedekt) slaagt een gehandhaafde bouw en staan er pad-regels en FilePublisher-regels in de toegestane lijst' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -RealSigners
    try {
        $hooks = New-BuildPolicyHooks
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('een gehandhaafde bouw met de echte gegevens: ' + $result.Text)
        Assert-True ($result.Text -notmatch 'platformonderdelen zonder vastgestelde ondertekenaar') 'niets onopgelost'
        Assert-Equal 8 $hooks.State.PlatformCalls.Count 'de controle van de schrijfrechten kreeg de acht pad-regels'
        $allowText = [System.IO.File]::ReadAllText((Join-Path $environment.BuildRoot 'work\appcontrol\base-allow.xml'))
        Assert-Equal 8 @([regex]::Matches($allowText, '<Allow ID="ID_ALLOW_RISE_PATH_\d+"[^>]*FilePath="')).Count 'acht pad-regels in de toegestane lijst'
        Assert-True ($allowText -notmatch '(?i)Runtime FilePath Rule Protection') 'optie 18 staat er niet in'
        Assert-Equal 2 @([regex]::Matches($allowText, 'Name="(Microsoft Code Signing PCA 2024|Azure RSA Public Services Code Signing PCA)"')).Count 'twee platformondertekenaars (FilePublisher)'
        Assert-Equal 'enforced,enforced' ((@(Test-RiseAppControlPolicyMode -Path @((Join-Path $environment.BuildRoot 'work\appcontrol\base-allow.xml'), (Join-Path $environment.BuildRoot 'work\appcontrol\base-deny.xml')) -RequireEnforced) | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden gehandhaafd'
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy: de modus komt uit de parameter, anders uit de configuratie, anders is hij audit' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced'
    try {
        $override = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Mode audit
        Assert-Equal 0 $override.Exit ('de parameter wint: ' + $override.Text)
        Assert-True ($override.Text -match 'modus van applicatiecontrole: audit \(parameter\)') 'audit uit de parameter'
    }
    finally { Remove-Environment $environment }
    $environment = New-BuildPolicyEnvironment -ConfigMode ''
    try {
        $default = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
        Assert-Equal 0 $default.Exit ('zonder sectie: ' + $default.Text)
        Assert-True ($default.Text -match 'modus van applicatiecontrole: audit \(standaard\)') 'zonder sectie is de modus audit'
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy: een modus per beleid (appControl.denyBase en appControl.allowList): de eerste gehandhaafde bouw handhaaft alleen de verbodsbasis, en wat een auditversie is, zegt de bouw' -Action {
    # Verbodsbasis gehandhaafd, toegestane lijst in audit: onopgeloste ondertekenaars zijn dan toegestaan (de toegestane lijst staat in audit).
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -DenyBase 'enforced'
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('alleen de verbodsbasis gehandhaafd: ' + $result.Text)
        Assert-True ($result.Text -match 'modus van applicatiecontrole: audit \(configuratie\)') 'de modus voor beide blijft audit'
        Assert-True ($result.Text -match 'modus per beleid: verbodsbasis enforced \(configuratie\), toegestane lijst audit \(configuratie\); een van beide is audit: dit is een auditversie en nooit bruikbaar voor een examen') ('de regel per beleid: ' + $result.Text)
        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        $denyText = [System.IO.File]::ReadAllText((Join-Path $work 'base-deny.xml'))
        $allowText = [System.IO.File]::ReadAllText((Join-Path $work 'base-allow.xml'))
        Assert-True (-not ($denyText -match '(?i)Enabled:Audit Mode')) 'de verbodsbasis heeft optie 3 niet'
        Assert-True ($allowText -match '(?i)Enabled:Audit Mode') 'de toegestane lijst heeft optie 3 wel'
        $deny = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-deny.xml')) -RequireEnforced)
        Assert-Equal 'enforced' $deny[0].Mode 'de verbodsbasis is gehandhaafd'
        $allow = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-allow.xml')))
        Assert-Equal 'audit' $allow[0].Mode 'de toegestane lijst is audit'
        Assert-True ($deny[0].Name -notmatch 'Audit' -and $allow[0].Name -match 'Audit') ('de namen volgen de modus: ' + $deny[0].Name + ' en ' + $allow[0].Name)
        $plan = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
        Assert-Equal 0 $plan.Exit 'het plan slaagt ook'
        Assert-True ($plan.Text -match 'modus per beleid: verbodsbasis enforced') 'het plan noemt de modus per beleid'
    }
    finally { Remove-Environment $environment }

    # Een override wint van de parameter -AppControlMode (de pipeline geeft de modus van de configuratie door): audit uit de parameter laat de override staan.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -DenyBase 'enforced' -AllowList 'enforced' -ResolveSigners
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('beide gehandhaafd met een override die hetzelfde zegt: ' + $result.Text)
        Assert-True ($result.Text -match 'modus per beleid: verbodsbasis enforced \(configuratie\), toegestane lijst enforced \(configuratie\)\r?\n') 'de regel per beleid noemt geen auditversie'
        Assert-True (-not ($result.Text -match 'auditversie')) 'een gehandhaafde bouw noemt geen auditversie'
        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        $modes = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-allow.xml'), (Join-Path $work 'base-deny.xml')) -RequireEnforced)
        Assert-Equal 'enforced,enforced' (($modes | ForEach-Object { $_.Mode }) -join ',') 'allebei gehandhaafd'
    }
    finally { Remove-Environment $environment }
    $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -DenyBase 'enforced'
    try {
        $viaParameter = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Mode audit -Apply
        Assert-Equal 0 $viaParameter.Exit ('de parameter audit met de override enforced: ' + $viaParameter.Text)
        Assert-True ($viaParameter.Text -match 'modus van applicatiecontrole: audit \(parameter\)') 'de modus komt uit de parameter'
        Assert-True ($viaParameter.Text -match 'modus per beleid: verbodsbasis enforced \(configuratie\), toegestane lijst audit \(parameter\)') ('de override wint van de parameter: ' + $viaParameter.Text)
    }
    finally { Remove-Environment $environment }

    # De toegestane lijst gehandhaafd en de verbodsbasis in audit kan ook; de toegestane lijst weigert dan onopgeloste ondertekenaars.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -AllowList 'enforced'
    try {
        $refused = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 1 $refused.Exit 'een gehandhaafde toegestane lijst weigert onopgeloste ondertekenaars, ook als de modus audit is'
        Assert-True ($refused.Text -match 'FOUT: platform-signers-unresolved') ('de reden: ' + $refused.Text)
        Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) 'er is niets geschreven'
    }
    finally { Remove-Environment $environment }
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -AllowList 'enforced' -ResolveSigners
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('met vastgestelde ondertekenaars slaagt het: ' + $result.Text)
        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        Assert-True ([System.IO.File]::ReadAllText((Join-Path $work 'base-deny.xml')) -match '(?i)Enabled:Audit Mode') 'de verbodsbasis staat in audit'
        Assert-True (-not ([System.IO.File]::ReadAllText((Join-Path $work 'base-allow.xml')) -match '(?i)Enabled:Audit Mode')) 'de toegestane lijst is gehandhaafd'
    }
    finally { Remove-Environment $environment }

    # Een productiebouw (mode enforced) met een beleid in audit bestaat niet: dat is een fout, in het plan en bij -Apply, en er wordt niets geschreven.
    foreach ($case in @(@{ Name = 'denyBase'; Deny = 'audit'; Allow = '' }, @{ Name = 'allowList'; Deny = ''; Allow = 'audit' })) {
        $environment = New-BuildPolicyEnvironment -ConfigMode 'enforced' -DenyBase $case.Deny -AllowList $case.Allow -ResolveSigners
        try {
            foreach ($apply in $false, $true) {
                $label = $case.Name + $(if ($apply) { ' (apply)' } else { ' (plan)' })
                $result = if ($apply) { Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply } else { Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) }
                Assert-Equal 1 $result.Exit "mode enforced met $label op audit is een fout"
                Assert-True ($result.Text -match 'FOUT: mode-override-audit') ('de reden bij ' + $label + ': ' + $result.Text)
                Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) "$label schrijft niets"
            }
        }
        finally { Remove-Environment $environment }
    }
    # Ook de parameter -AppControlMode enforced met een override audit uit de configuratie.
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -DenyBase 'audit' -ResolveSigners
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Mode enforced
        Assert-Equal 1 $result.Exit 'de parameter enforced met denyBase audit is een fout'
        Assert-True ($result.Text -match 'FOUT: mode-override-audit') ('de reden: ' + $result.Text)
    }
    finally { Remove-Environment $environment }

    # Een onbekende waarde is een fout van de configuratie.
    foreach ($case in @(@{ Key = 'denyBase'; Pattern = 'config-mode-deny-base'; Deny = 'bijna'; Allow = '' }, @{ Key = 'allowList'; Pattern = 'config-mode-allow-list'; Deny = ''; Allow = 'bijna' })) {
        $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -DenyBase $case.Deny -AllowList $case.Allow
        try {
            $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
            Assert-Equal 1 $result.Exit ('een onbekende waarde voor ' + $case.Key)
            Assert-True ($result.Text -match ('FOUT: ' + $case.Pattern)) ('de reden: ' + $result.Text)
        }
        finally { Remove-Environment $environment }
    }
}

Invoke-ImageTest -Name 'Build-Policy: het plafond krijgt de toegankelijkheid uit de configuratie en volgt ceiling.schema.json; zonder de sectie blijft het plafond zoals het was' -Action {
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -Accessibility @('osk', 'magnifier')
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('met toegankelijkheid in het plafond: ' + $result.Text)
        Assert-True ($result.Text -match 'toegankelijkheid in het plafond: magnifier,osk') 'de bouw noemt de hulpmiddelen, gesorteerd'
        $json = [System.IO.File]::ReadAllText((Join-Path $environment.Policy 'ceiling.json'))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'ceiling.schema.json').Count 'ceiling.json volgt het schema'
        $ceiling = $json | ConvertFrom-Json
        Assert-Equal 'magnifier,osk' (@($ceiling.accessibility) -join ',') 'het plafond noemt magnifier en osk'
        Assert-True ($json -cmatch '"accessibility": \[\r?\n\s+"magnifier",\r?\n\s+"osk"\r?\n\s+\]') 'vaste volgorde en inspringing'
        # De runtime leest het plafond met zijn eigen lezer: een profiel dat osk aanzet, is geldig; narrator niet.
        $profile = ConvertFrom-Json '{"schemaVersion":1,"profileId":"p1","packs":[],"apps":[],"sites":[],"accessibility":{"osk":true,"narrator":false}}'
        Assert-True (Test-RiseProfile -Profile $profile -Ceiling $ceiling).Valid 'een profiel binnen het plafond'
        $outside = ConvertFrom-Json '{"schemaVersion":1,"profileId":"p1","packs":[],"apps":[],"sites":[],"accessibility":{"narrator":true}}'
        Assert-True (@((Test-RiseProfile -Profile $outside -Ceiling $ceiling).Reasons) -contains 'accessibility-outside-ceiling') 'narrator staat niet in het plafond'
    }
    finally { Remove-Environment $environment }

    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit'
    try {
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 0 $result.Exit ('zonder de sectie: ' + $result.Text)
        Assert-True ($result.Text -match 'toegankelijkheid in het plafond: geen') 'de bouw noemt geen hulpmiddelen'
        $json = [System.IO.File]::ReadAllText((Join-Path $environment.Policy 'ceiling.json'))
        Assert-True ($json -notmatch 'accessibility') 'ceiling.json heeft de eigenschap niet'
    }
    finally { Remove-Environment $environment }

    foreach ($case in @(@{ Name = 'utilman'; List = @('utilman'); Pattern = 'config-accessibility' }, @{ Name = 'sethc'; List = @('sethc'); Pattern = 'config-accessibility' }, @{ Name = 'dubbel'; List = @('osk', 'osk'); Pattern = 'config-accessibility-duplicate' })) {
        $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -Accessibility $case.List
        try {
            $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
            Assert-Equal 1 $result.Exit ($case.Name + ' staat buiten het plafond')
            Assert-True ($result.Text -match ('FOUT: ' + $case.Pattern)) ('de reden bij ' + $case.Name + ': ' + $result.Text)
        }
        finally { Remove-Environment $environment }
    }
}

Invoke-ImageTest -Name 'Build-Policy: het logboek van Code Integrity krijgt 64 MB en wordt teruggelezen; een mislukking of een andere grootte stopt de bouw' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        $hooks = New-BuildPolicyHooks
        $plan = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks
        Assert-Equal 0 $plan.Exit ('het plan: ' + $plan.Text)
        Assert-Equal 0 $hooks.State.LogCalls.Count 'het plan zet niets'
        Assert-True ($plan.Text -match 'PLAN: het logboek Microsoft-Windows-CodeIntegrity/Operational krijgt een maximale grootte van 64 MB') 'het plan noemt de stap'
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('-Apply: ' + $result.Text)
        Assert-Equal 1 $hooks.State.LogCalls.Count 'een keer gezet'
        Assert-Equal 'Microsoft-Windows-CodeIntegrity/Operational|67108864' $hooks.State.LogCalls[0] 'het logboek van Code Integrity, 64 MB'
        Assert-True ($result.Text -match '- logboek Microsoft-Windows-CodeIntegrity/Operational: maximale grootte 67108864 bytes') 'de bouw meldt de teruggelezen grootte'
        $lines = @($result.Lines)
        Assert-Equal 'Build-Policy.ps1 klaar.' $lines[$lines.Count - 1] 'de laatste regel blijft klaar'
    }
    finally { Remove-Environment $environment }

    foreach ($case in @(@{ Name = 'wevtutil mislukt'; Fail = $true; Size = 67108864; Pattern = 'FOUT: ci-log-size: wevtutil mislukt \(nep\)' }, @{ Name = 'een andere grootte teruggelezen'; Fail = $false; Size = 1052672; Pattern = 'FOUT: ci-log-size: de grootte van Microsoft-Windows-CodeIntegrity/Operational is 1052672 bytes' })) {
        $environment = New-BuildPolicyEnvironment
        try {
            $hooks = New-BuildPolicyHooks
            $hooks.State.FailLog = $case.Fail
            $hooks.State.LogSize = $case.Size
            $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
            Assert-Equal 1 $result.Exit ($case.Name + ': de bouw stopt')
            Assert-True ($result.Text -match $case.Pattern) ($case.Name + ': ' + $result.Text)
            foreach ($line in $result.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,700}\z') ($case.Name + ': ASCII') }
        }
        finally { Remove-Environment $environment }
    }
}

Invoke-ImageTest -Name 'Build-Policy: firewallregels per eindpunt en per programma van het pakket, gebonden aan het programma' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        [System.IO.File]::WriteAllText((Join-Path $environment.Root 'packs\rise-testapp\pack.json'), $packWithEndpoints, [System.Text.Encoding]::ASCII)
        $hooks = New-BuildPolicyHooks
        $hooks.State.PackSources['C:\Program Files\RISE Testapp'] = @('testapp.exe', 'helper\testhelper.exe')
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-True ($result.Text -match '2 programma\(s\), 2 eindpunt\(en\), 4 firewallregel\(s\)') 'twee programma''s keer twee eindpunten'
        $path = Join-Path $environment.Policy 'firewall\packs\rise-testapp.json'
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) 'firewall\packs\rise-testapp.json bestaat'
        $violations = @(Test-JsonAgainstSchema -Json ([System.IO.File]::ReadAllText($path)) -SchemaFile 'firewall.schema.json')
        Assert-Equal 0 $violations.Count ('het volgt firewall.schema.json: ' + ($violations -join '; '))
        $document = Read-Json $path
        $rules = @($document.rules)
        Assert-Equal 4 $rules.Count 'vier regels'
        Assert-Equal 'rise-pack-rise-testapp-1-1,rise-pack-rise-testapp-1-2,rise-pack-rise-testapp-2-1,rise-pack-rise-testapp-2-2' (($rules | ForEach-Object { $_.name }) -join ',') 'vaste namen: eindpunt en programma'
        $programs = @($rules | ForEach-Object { $_.program } | Sort-Object -Unique)
        Assert-Equal 'C:\Program Files\RISE Testapp\helper\testhelper.exe,C:\Program Files\RISE Testapp\testapp.exe' ($programs -join ',') 'de regels zijn aan de startbestanden en de kindprocessen gebonden'
        foreach ($rule in $rules) {
            Assert-Equal 'Allow' $rule.action 'toestemming'
            Assert-Equal 'Outbound' $rule.direction 'uitgaand'
            Assert-True ([string] $rule.program -ne '') 'elke regel heeft een programma'
        }
        $first = @($rules | Where-Object { $_.name -like '*-1-*' })
        Assert-Equal 'license.example.nl' (@($first[0].hosts) -join ',') 'een hostnaam staat in hosts'
        Assert-Equal 'TCP' $first[0].protocol 'tcp wordt TCP'
        Assert-Equal '27000' (@($first[0].remotePorts) -join ',') 'poort'
        $second = @($rules | Where-Object { $_.name -like '*-2-*' })
        Assert-Equal '192.0.2.5' (@($second[0].remoteAddresses) -join ',') 'een IPv4-adres staat in remoteAddresses'
        Assert-True ($null -eq $second[0].PSObject.Properties['hosts']) 'en niet in hosts'
        Assert-Equal 'UDP' $second[0].protocol 'udp wordt UDP'
        Assert-Equal '443,8443' (@($second[0].remotePorts) -join ',') 'poorten'
        $real = @(Get-RiseFirewallRules -Directory (Join-Path $environment.Policy 'firewall\packs') -Name @('rise-testapp'))
        Assert-Equal 4 $real.Count 'de echte lezer van de eerste start accepteert de regels'
        $baseNames = @(Get-RiseFirewallRules -Directory (Join-Path $environment.Policy 'firewall') | ForEach-Object { $_.name })
        foreach ($rule in $rules) { Assert-True ($baseNames -notcontains $rule.name) "de naam $($rule.name) botst niet met base.json" }
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Build-Policy: elke fout stopt met afsluitcode 1 en een korte ASCII-melding' -Action {
    $cases = @(
        @{ Name = 'de configuratie ontbreekt'; Pattern = 'config-missing'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.BuildRoot 'config.json') } }
        @{ Name = 'een onbekende modus in de configuratie'; Pattern = 'config-mode'; Prepare = { param($e) $p = Join-Path $e.BuildRoot 'config.json'; [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p).Replace('"mode": "audit"', '"mode": "bijna"'))) } }
        @{ Name = 'pack.json ontbreekt'; Pattern = 'pack-missing'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.Root 'packs\rise-testapp\pack.json') } }
        @{ Name = 'pack.json is ongeldig (installDir buiten Program Files)'; Pattern = 'pack-invalid'; Prepare = { param($e) $p = Join-Path $e.Root 'packs\rise-testapp\pack.json'; [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p).Replace('C:\\Program Files\\RISE Testapp', 'C:\\Temp\\Testapp'))) } }
        @{ Name = 'de shell ontbreekt'; Pattern = 'shell-missing'; Prepare = { param($e) Remove-Item -LiteralPath $e.ShellExe } }
        @{ Name = 'de hulp-exe van de launcher ontbreekt'; Pattern = 'helper-missing'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.Root 'bin\RiseLaunchHelper.exe') } }
        @{ Name = 'een bron ontbreekt'; Pattern = 'input-missing'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.BuildRoot 'policy\appcontrol\block-list.json') } }
        @{ Name = 'een module van de runtime ontbreekt'; Pattern = 'input-missing'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.Lib 'RisePolicy.psm1') } }
        @{ Name = 'eindpunten zonder programma om aan te binden'; Pattern = 'pack-endpoints-no-program'; Prepare = { param($e) [System.IO.File]::WriteAllText((Join-Path $e.Root 'packs\rise-testapp\pack.json'), $packWithEndpoints.Replace('"path":"testapp.exe"', '"path":"start.bat"').Replace('"children":[{"path":"helper\\testhelper.exe","reason":"De testapplicatie start dit hulpprogramma zelf."}]', '"children":[]')) } }
    )
    foreach ($case in $cases) {
        foreach ($apply in $false, $true) {
            $environment = New-BuildPolicyEnvironment
            try {
                & $case.Prepare $environment
                $result = if ($apply) { Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply } else { Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) }
                $label = $case.Name + $(if ($apply) { ' (apply)' } else { ' (plan)' })
                Assert-Equal 1 $result.Exit "$label geeft afsluitcode 1"
                Assert-True ($result.Text -match ('FOUT: ' + $case.Pattern)) "$label noemt $($case.Pattern): $($result.Text)"
                foreach ($line in $result.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,700}\z') "$label geeft ASCII" }
                Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) "$label schrijft niets in policy\"
            }
            finally { Remove-Environment $environment }
        }
    }

    $environment = New-BuildPolicyEnvironment
    try {
        $hooks = New-BuildPolicyHooks
        $hooks.State.FailCompile = $true
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 1 $result.Exit 'een compiler die mislukt, laat de stap mislukken'
        Assert-True ($result.Text -match 'FOUT: compileren mislukt') 'met de melding van de compiler'
    }
    finally { Remove-Environment $environment }

    $environment = New-BuildPolicyEnvironment
    try {
        $path = Join-Path $environment.Root 'packs\rise-testapp\pack.json'
        [System.IO.File]::WriteAllText($path, ([System.IO.File]::ReadAllText($path).Replace('"updatesDisabled": true', '"updatesDisabled": true, "comObjects": ["{00000000-0000-0000-0000-000000000001}"]')), [System.Text.Encoding]::ASCII)
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks) -Apply
        Assert-Equal 1 $result.Exit 'een pakket met COM-objecten, terwijl de lijst leeg is, wordt geweigerd'
        Assert-True ($result.Text -match 'COM-object') ('de generator zegt waarom: ' + $result.Text)
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Contract: apply-profile.ps1 in plan-modus leest de boom van Build-Policy.ps1, ook met eindpunten' -Action {
    foreach ($withEndpoints in $false, $true) {
        $environment = New-BuildPolicyEnvironment
        try {
            $hooks = New-BuildPolicyHooks
            if ($withEndpoints) {
                [System.IO.File]::WriteAllText((Join-Path $environment.Root 'packs\rise-testapp\pack.json'), $packWithEndpoints, [System.Text.Encoding]::ASCII)
                $hooks.State.PackSources['C:\Program Files\RISE Testapp'] = @('testapp.exe', 'helper\testhelper.exe')
            }
            $built = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
            Assert-Equal 0 $built.Exit ('Build-Policy: ' + $built.Text)
            $plan = Invoke-ApplyProfilePlan -Environment $environment
            Assert-Equal 0 $plan.Exit ('apply-profile.ps1: ' + $plan.Text)
            Assert-True ($plan.Text -match 'apply-profile\.ps1 \(plan\)') 'het is een plan'
            Assert-True (-not ($plan.Text -match 'FOUT')) ('zonder fout: ' + $plan.Text)
            Assert-True (-not ($plan.Text -match 'WAARSCHUWING')) ('zonder waarschuwing: ' + $plan.Text)
            foreach ($name in 'base-allow', 'base-deny', 'rise-testapp') {
                Assert-True ($plan.Text -match ('applicatiecontrole: \w+ ' + $name + ': copy \(plan\)')) "het plan noemt het beleidsbestand $name"
            }
            $programCount = 1
            if ($withEndpoints) { $programCount = 2 }
            Assert-True ($plan.Text -match ('AppLocker: ' + $programCount + ' programma')) "AppLocker krijgt $programCount programma(s): het startbestand en het kindproces"
            Assert-True ($plan.Text -match 'beleid machine: \d+ instellingen') 'het plan leest de laag machine uit de boom'
            Assert-True ($plan.Text -match 'beleid nonadmin: \d+ instellingen') 'het plan leest de laag nonadmin uit de boom'
            Assert-True ($plan.Text -match 'firewall: plan met \d+ stappen') 'het firewallplan is gemaakt'
            if ($withEndpoints) {
                Assert-True ($plan.Text -match 'rise-pack-rise-testapp-1-1') 'het plan noemt de firewallregels van het pakket'
                Remove-Item -LiteralPath (Join-Path $environment.Policy 'firewall\packs\rise-testapp.json')
                $broken = Invoke-ApplyProfilePlan -Environment $environment
                Assert-True ($broken.Text -match 'pack-firewall-missing') 'zonder het firewallbestand van het pakket meldt de eerste start dat het ontbreekt'
            }
            Remove-Item -LiteralPath (Join-Path $environment.Policy 'manifest.json')
            $noManifest = Invoke-ApplyProfilePlan -Environment $environment
            Assert-Equal 1 $noManifest.Exit 'zonder manifest.json weigert apply-profile.ps1'
            Assert-True ($noManifest.Text -match 'manifest\.json') 'en noemt manifest.json'
        }
        finally { Remove-Environment $environment }
    }
}

Invoke-ImageTest -Name 'Build-Policy: de installatiebestanden van de AVD-agent (C:\RISE\vendor): een onbekend bestand of twee van een soort is een fout, zonder de map is het een waarschuwing' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        [System.IO.File]::WriteAllText((Join-Path $environment.Root 'vendor\setup.exe'), 'nep', [System.Text.Encoding]::ASCII)
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
        Assert-True ($result.Exit -eq 1 -and $result.Text -match 'FOUT: vendor-unexpected') ('een bestand dat geen installatiebestand van de AVD-agent is: ' + $result.Text)
        Remove-Item -LiteralPath (Join-Path $environment.Root 'vendor\setup.exe')
        [System.IO.File]::WriteAllText((Join-Path $environment.Root 'vendor\Microsoft.RDInfra.RDAgent.Installer-x64-1.0.16999.100.msi'), 'nep-nieuwer', [System.Text.Encoding]::ASCII)
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks (New-BuildPolicyHooks)
        Assert-True ($result.Exit -eq 1 -and $result.Text -match 'FOUT: vendor-ambiguous') ('twee agents: ' + $result.Text)
        Assert-True (-not (Test-Path -LiteralPath $environment.Policy)) 'een fout schrijft niets in policy\'
    }
    finally { Remove-Environment $environment }

    $environment = New-BuildPolicyEnvironment -NoVendor
    try {
        $hooks = New-BuildPolicyHooks
        $result = Invoke-BuildPolicyScript -Environment $environment -Hooks $hooks -Apply
        Assert-Equal 0 $result.Exit ('zonder de map vendor slaagt de bouw: ' + $result.Text)
        Assert-True ($result.Text -match 'WAARSCHUWING: geen installatiebestanden van de AVD-agent') ('met een waarschuwing: ' + $result.Text)
        $manifestPath = Join-Path $environment.Policy 'manifest.json'
        Assert-True (@((Read-Json $manifestPath).files | Where-Object { $_.path -like 'C:\RISE\vendor\*' }).Count -eq 0) 'het manifest noemt dan geen installatiebestand'
        Assert-True ($null -eq (Get-RiseManifestHash -FileName 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.16170.300.msi' -Path $manifestPath)) 'en register-host.ps1 vindt er geen hash voor'
    }
    finally { Remove-Environment $environment }
}

Invoke-ImageTest -Name 'Stappen na de pakketten: shell, launchhelper, vendor, policy, firstboot, lockdown; elk bestand bestaat, is ASCII en Windows PowerShell 5.1' -Action {
    $document = Read-Json (Join-Path $imageRoot 'build\post-pack-steps.json')
    Assert-Equal 1 $document.schemaVersion 'schemaVersion 1'
    Assert-Equal 'shell,launchhelper,vendor,policy,firstboot,lockdown' (@($document.steps | ForEach-Object { $_.name }) -join ',') 'de volgorde: de hulp-exe en de installatiebestanden van de AVD-agent staan voor het beleid (dat hun hash opneemt)'
    foreach ($step in $document.steps) {
        Assert-True ([string] $step.name -cmatch '\A[a-z0-9][a-z0-9-]{0,62}\z') "naam van stap $($step.name)"
        Assert-True ([string] $step.path -cmatch '\Aimage/[A-Za-z0-9._/-]+\.ps1\z') "pad van stap $($step.name)"
        $full = Join-Path (Get-RepositoryRoot) (([string] $step.path) -replace '/', '\')
        Assert-True (Test-Path -LiteralPath $full -PathType Leaf) "het bestand bestaat: $($step.path)"
        Assert-Ascii -Path $full -Name $step.path
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($full, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 @($errors).Count "$($step.path) is geldige syntaxis voor Windows PowerShell 5.1: $(@($errors) | Select-Object -First 1)"
        Assert-True ($null -ne $ast.ParamBlock) "$($step.path) heeft een param-blok"
        $names = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        Assert-True ($names -contains 'Apply') "$($step.path) heeft -Apply (zonder -Apply is het een plan)"
        $text = [System.IO.File]::ReadAllText($full)
        Assert-True ($text -notmatch '(?i)-ComObject\b|Scripting\.FileSystemObject|Scripting\.Dictionary') "$($step.path) gebruikt geen COM-objecten"
        Assert-True ($text -notmatch '(?m)^\s*Set-AppLockerPolicy|CiTool|Register-ScheduledTask\s+-TaskName') "$($step.path) raakt de machine niet buiten zijn eigen stap aan"
    }
}

Invoke-ImageTest -Name 'Build-Shell, Install-FirstBoot en Lockdown: plan-modus, -Apply en fouten' -Action {
    $environment = New-BuildPolicyEnvironment
    try {
        $buildShell = Join-Path $vmDirectory 'Build-Shell.ps1'
        $installFirstBoot = Join-Path $vmDirectory 'Install-FirstBoot.ps1'
        $lockdown = Join-Path $vmDirectory 'Lockdown.ps1'

        # Build-Shell met de echte build-shell.ps1 in plan-modus: er wordt niets gebouwd.
        $shellSource = Join-Path $environment.BuildRoot 'shell'
        New-Item -ItemType Directory -Path $shellSource -Force | Out-Null
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload\shell') -File)) { Copy-Item -LiteralPath $file.FullName -Destination $shellSource }
        $global:LASTEXITCODE = 0
        $plan = @(& $buildShell -BuildRoot $environment.BuildRoot -OutputDirectory (Join-Path $environment.Workspace 'ShellPlan'))
        Assert-Equal 0 $global:LASTEXITCODE 'Build-Shell in plan-modus slaagt'
        Assert-True ((@($plan) -join "`n") -match 'Build-Shell\.ps1 \(plan\)') 'het is een plan'
        Assert-True ((@($plan) -join "`n") -match 'csc\.exe') 'het plan toont de opdracht van build-shell.ps1'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Workspace 'ShellPlan'))) 'er is niets gebouwd'

        # Build-Shell -Apply met een nepbouwer: zonder -PassThru komt er alleen tekst op de pijplijn (geen object: zie ConvertTo-VmRunScript),
        # met -PassThru komen Path en Sha256 ook als object terug.
        $fake = @'
param([string] $OutputDirectory, [switch] $Apply)
if (-not $Apply) { 'plan van de nepbouwer'; return }
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
$path = Join-Path $OutputDirectory 'RiseShell.exe'
[IO.File]::WriteAllText($path, 'nep', [Text.Encoding]::ASCII)
[pscustomobject]@{ Path = $path; Sha256 = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() }
'@
        [System.IO.File]::WriteAllText((Join-Path $shellSource 'build-shell.ps1'), $fake, [System.Text.Encoding]::ASCII)
        $out = Join-Path $environment.Workspace 'ShellApply'
        $global:LASTEXITCODE = 0
        $plain = @(& $buildShell -Apply -BuildRoot $environment.BuildRoot -OutputDirectory $out)
        Assert-Equal 0 $global:LASTEXITCODE 'Build-Shell -Apply slaagt'
        Assert-Equal 0 @($plain | Where-Object { $_ -isnot [string] }).Count 'de stap schrijft alleen tekst naar de uitvoer, geen object'
        $expectedHash = (Get-FileHash -LiteralPath (Join-Path $out 'RiseShell.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal ('RiseShell.exe: ' + (Join-Path $out 'RiseShell.exe') + ' sha256 ' + $expectedHash) (@($plain) -join "`n") 'met een regel met het pad en de SHA-256'
        Remove-Item -LiteralPath $out -Recurse -Force
        $global:LASTEXITCODE = 0
        $result = @(& $buildShell -Apply -PassThru -BuildRoot $environment.BuildRoot -OutputDirectory $out)
        Assert-Equal 0 $global:LASTEXITCODE 'Build-Shell -Apply -PassThru slaagt'
        $object = @($result | Where-Object { $_ -isnot [string] -and $null -ne $_.PSObject.Properties['Sha256'] })
        Assert-Equal 1 $object.Count 'een resultaat met Path en Sha256'
        Assert-Equal (Join-Path $out 'RiseShell.exe') $object[0].Path 'het pad van de shell'
        Assert-Equal $expectedHash $object[0].Sha256 'de SHA-256 van RiseShell.exe'

        # Een bouwer die niets teruggeeft, een shell zonder bestand en een ontbrekende bouwer zijn fouten.
        [System.IO.File]::WriteAllText((Join-Path $shellSource 'build-shell.ps1'), "param([string] `$OutputDirectory, [switch] `$Apply)`n'niets'`n", [System.Text.Encoding]::ASCII)
        $global:LASTEXITCODE = 0
        $bad = @(& $buildShell -Apply -BuildRoot $environment.BuildRoot -OutputDirectory $out)
        Assert-Equal 1 $global:LASTEXITCODE 'een bouwer zonder resultaat is een fout'
        Assert-True ((@($bad) -join ' ') -match 'FOUT: shell-result') 'met de reden'
        Remove-Item -LiteralPath (Join-Path $shellSource 'build-shell.ps1')
        $global:LASTEXITCODE = 0
        $missing = @(& $buildShell -BuildRoot $environment.BuildRoot)
        Assert-Equal 1 $global:LASTEXITCODE 'zonder build-shell.ps1 een fout'
        Assert-True ((@($missing) -join ' ') -match 'FOUT: input-missing') 'met de reden'

        # Install-FirstBoot: plan toont de taak, -Apply registreert hem alleen via de haak van de test.
        $global:LASTEXITCODE = 0
        $taskPlan = @(& $installFirstBoot -Root $environment.Root)
        Assert-Equal 0 $global:LASTEXITCODE ('Install-FirstBoot in plan-modus: ' + (@($taskPlan) -join ' '))
        Assert-True ((@($taskPlan) -join "`n") -match 'Install-FirstBoot\.ps1 \(plan\)') 'het is een plan'
        Assert-True ((@($taskPlan) -join "`n") -match '<Task') 'het plan toont de taak als XML'
        Assert-Equal 3 ([regex]::Matches((@($taskPlan) -join "`n"), '<Task ').Count) 'het plan toont drie taken als XML (RISE First Boot, RISE Boot Canary en RISE Update Guard)'
        Assert-True ((@($taskPlan) -join "`n") -match 'Install-BootCanaryTask|-Canary -RecordState -Ladder -Phase boot') 'het plan toont de taak van de kanarie bij het opstarten'
        Assert-True ((@($taskPlan) -join "`n") -match 'update-guard\.ps1') 'het plan toont de taak van de bewaker van de updates'
        $registered = New-Object System.Collections.Generic.List[string]
        $providers = @{ Register = { param($Name, $Xml) [void] $registered.Add($Name) }.GetNewClosure() }
        $global:LASTEXITCODE = 0
        $taskApply = @(& $installFirstBoot -Apply -Root $environment.Root -Providers $providers)
        Assert-Equal 0 $global:LASTEXITCODE ('Install-FirstBoot -Apply: ' + (@($taskApply) -join ' '))
        Assert-Equal 'RISE First Boot,RISE Boot Canary,RISE Update Guard' ($registered -join ',') 'de drie taken zijn elk een keer geregistreerd, in die volgorde'
        $failing = @{ Register = { param($Name, $Xml) throw 'registratie mislukt (nep)' } }
        $global:LASTEXITCODE = 0
        $taskFail = @(& $installFirstBoot -Apply -Root $environment.Root -Providers $failing)
        Assert-Equal 1 $global:LASTEXITCODE 'een mislukte registratie geeft afsluitcode 1'
        Assert-True ((@($taskFail) -join ' ') -match 'FOUT: firstboot-task') 'met de reden'
        # Een mislukte registratie van de tweede taak is een eigen reden.
        $failSecond = @{ Register = { param($Name, $Xml) if ($Name -ceq 'RISE Boot Canary') { throw 'registratie mislukt (nep)' } } }
        $global:LASTEXITCODE = 0
        $taskFailSecond = @(& $installFirstBoot -Apply -Root $environment.Root -Providers $failSecond)
        Assert-Equal 1 $global:LASTEXITCODE 'een mislukte registratie van de tweede taak geeft afsluitcode 1'
        Assert-True ((@($taskFailSecond) -join ' ') -match 'FOUT: bootcanary-task') 'met een eigen reden'
        Remove-Item -LiteralPath (Join-Path $environment.Root 'bin\Install-UpdateGuardTask.ps1')
        $global:LASTEXITCODE = 0
        $registered.Clear()
        $noGuard = @(& $installFirstBoot -Apply -Root $environment.Root -Providers $providers)
        Assert-Equal 1 $global:LASTEXITCODE 'zonder Install-UpdateGuardTask.ps1 een fout'
        Assert-Equal 0 $registered.Count 'en er is niets geregistreerd'
        Remove-Item -LiteralPath (Join-Path $environment.Root 'bin\Install-BootCanaryTask.ps1')
        $global:LASTEXITCODE = 0
        $registered.Clear()
        $noCanary = @(& $installFirstBoot -Apply -Root $environment.Root -Providers $providers)
        Assert-Equal 1 $global:LASTEXITCODE 'zonder Install-BootCanaryTask.ps1 een fout'
        Assert-Equal 0 $registered.Count 'en er is niets geregistreerd (eerst worden alle scripts gecontroleerd)'
        Remove-Item -LiteralPath (Join-Path $environment.Root 'bin\Install-FirstBootTask.ps1')
        $global:LASTEXITCODE = 0
        $none = @(& $installFirstBoot -Root $environment.Root)
        Assert-Equal 1 $global:LASTEXITCODE 'zonder Install-FirstBootTask.ps1 een fout'

        # Lockdown is het echte script (Test-Lockdown.vm.ps1 toetst het uitgebreid). Hier alleen het contract met de stappen:
        # -Apply weigert zonder beheerder en buiten een build-VM, en raakt dan niets aan.
        $lockdownData = Join-Path $imageRoot 'policy\lockdown.json'
        $refusal = ''
        try {
            $null = @(& $lockdown -Apply -Root $environment.Root -StagingRoot $environment.BuildRoot -DataPath $lockdownData -Provider @{ IsElevated = { $false } })
        }
        catch {
            $refusal = $_.Exception.Message
        }
        Assert-True ($refusal -match 'Uitvoeren geweigerd') 'Lockdown -Apply weigert zonder beheerder en buiten een build-VM'
        Assert-True ((Get-Content -LiteralPath $lockdown -Raw) -notmatch 'nog niet gebouwd') 'Lockdown is geen stub meer'
    }
    finally { Remove-Environment $environment }
}

Write-TestSummary
