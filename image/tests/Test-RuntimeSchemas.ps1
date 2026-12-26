Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$schemaDirectory = Join-Path (Get-ImageRoot) 'schemas'
$exampleDirectory = Join-Path (Get-ImageRoot) 'examples'
$moduleFile = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseVm.psm1'

function Test-Doc {
    param([Parameter(Mandatory)][string] $Json, [Parameter(Mandatory)][string] $Schema)
    return [bool] (Test-Json -Json $Json -SchemaFile (Join-Path $schemaDirectory $Schema) -ErrorAction SilentlyContinue)
}

function Assert-Valid {
    param([string] $Json, [string] $Schema, [string] $Message)
    Assert-True (Test-Doc -Json $Json -Schema $Schema) "$Schema : $Message moet geldig zijn"
}

function Assert-Invalid {
    param([string] $Json, [string] $Schema, [string] $Message)
    Assert-True (-not (Test-Doc -Json $Json -Schema $Schema)) "$Schema : $Message moet ongeldig zijn"
}

# Wijzigt een document via een scriptblok op een kopie en geeft de JSON terug. PowerShell 7 maakt van
# tijden DateTime-waarden; die worden tijdelijk beschermd, zodat ze als tekst terugkomen.
function Edit-Doc {
    param([Parameter(Mandatory)][string] $Json, [Parameter(Mandatory)][scriptblock] $Change)
    $protected = [regex]::Replace($Json, '"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)"', '"@time:$1"')
    $copy = $protected | ConvertFrom-Json
    & $Change $copy
    return (($copy | ConvertTo-Json -Depth 20 -Compress).Replace('@time:', ''))
}

$time = '2026-12-21T12:00:00Z'
$hash = 'ab' * 32

Invoke-ImageTest -Name 'Schema ceiling: geldige en ongeldige plafonds' -Action {
    $good = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl","docs.example.nl"]}'
    Assert-Valid $good 'ceiling.schema.json' 'het basisplafond'
    Assert-Valid '{"schemaVersion":1,"packs":[],"sites":[]}' 'ceiling.schema.json' 'een leeg plafond'
    Assert-Valid '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}' 'ceiling.schema.json' 'een plafond met alleen websites, zonder pakketten'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0].apps = @('edge') }) 'ceiling.schema.json' 'het gereserveerde id edge in een pakket'
    Assert-Invalid '{"schemaVersion":2,"packs":[],"sites":[]}' 'ceiling.schema.json' 'schemaVersion 2'
    Assert-Invalid '{"schemaVersion":1,"packs":[]}' 'ceiling.schema.json' 'zonder sites'
    Assert-Invalid '{"schemaVersion":1,"sites":[]}' 'ceiling.schema.json' 'zonder packs'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'ceiling.schema.json' 'een onbekende eigenschap'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0].name = 'Rise-Testapp' }) 'ceiling.schema.json' 'een naam met hoofdletters'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0].name = 'ab' }) 'ceiling.schema.json' 'een te korte naam'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0].apps = @('rise_app') }) 'ceiling.schema.json' 'een id met een underscore'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0].apps = @('rise-testapp', 'rise-testapp') }) 'ceiling.schema.json' 'dubbele ids'
    Assert-Invalid (Edit-Doc $good { param($d) $d.sites = @('https://exam.example.nl') }) 'ceiling.schema.json' 'een site met schema'
    Assert-Invalid (Edit-Doc $good { param($d) $d.sites = @('*.example.nl') }) 'ceiling.schema.json' 'een site met jokerteken'
    Assert-Invalid (Edit-Doc $good { param($d) $d.sites = @('Exam.example.nl') }) 'ceiling.schema.json' 'een site met hoofdletters'
    Assert-Invalid (Edit-Doc $good { param($d) $d.sites = @('exam.example.nl.') }) 'ceiling.schema.json' 'een site met een punt aan het eind'
    Assert-Invalid (Edit-Doc $good { param($d) $d.sites = @('exam.example.nl', 'exam.example.nl') }) 'ceiling.schema.json' 'dubbele sites'
    Assert-Invalid (Edit-Doc $good { param($d) $d.packs[0] | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'ceiling.schema.json' 'een onbekende eigenschap in een pakket'
}

Invoke-ImageTest -Name 'Schema image-info: geldige en ongeldige imagegegevens (build-info.json van de bouwketen)' -Action {
    $good = '{"schemaVersion":1,"imageVersion":"2026.12.1","windowsBuild":"26200.1000","commit":"' + ('0' * 40) + '","builtUtc":"' + $time + '"}'
    Assert-Valid $good 'image-info.schema.json' 'de imagegegevens'
    Assert-Valid (Edit-Doc $good { param($d) $d.imageVersion = '' }) 'image-info.schema.json' 'een lege imageversie (de build kreeg er geen)'
    foreach ($name in 'imageVersion', 'windowsBuild', 'commit', 'builtUtc') {
        Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove($name) }.GetNewClosure()) 'image-info.schema.json' "zonder $name"
    }
    Assert-Invalid (Edit-Doc $good { param($d) $d.builtUtc = '2026-12-21 12:00' }) 'image-info.schema.json' 'een tijd zonder T en Z'
    Assert-Invalid (Edit-Doc $good { param($d) $d.imageVersion = 'versie met spatie' }) 'image-info.schema.json' 'een versie met spaties'
    Assert-Invalid (Edit-Doc $good { param($d) $d.commit = 'main' }) 'image-info.schema.json' 'een commit die geen SHA is'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'image-info.schema.json' 'een onbekende eigenschap'
}

Invoke-ImageTest -Name 'Schema first-boot-state: stappen, uitkomst, controles en pendingReboot' -Action {
    $good = '{"schemaVersion":1,"result":"success","attempts":2,"startedTime":"' + $time + '","finishedTime":"' + $time + '","profileId":"exam-sample","profileSha256":"' + $hash + '","failure":null,"pendingReboot":true,"pending":["appcontrol-deny","applocker-service"],"bootTime":"' + $time + '","steps":[{"name":"entra-join","status":"success","time":"' + $time + '","code":"joined"}],"checks":{"cipStaged":true}}'
    Assert-Valid $good 'first-boot-state.schema.json' 'een geslaagde staat'
    $running = '{"schemaVersion":1,"result":"running","attempts":1,"startedTime":"' + $time + '","finishedTime":null,"profileId":null,"profileSha256":null,"failure":null,"pendingReboot":false,"pending":[],"bootTime":null,"steps":[],"checks":{}}'
    Assert-Valid $running 'first-boot-state.schema.json' 'een staat tijdens de eerste start'
    Assert-Valid (Edit-Doc $good { param($d) $d.result = 'failed'; $d.failure = 'profile-missing' }) 'first-boot-state.schema.json' 'een mislukte staat'
    Assert-Valid (Edit-Doc $good { param($d) $d.pendingReboot = $false; $d.pending = @() }) 'first-boot-state.schema.json' 'een staat zonder herstart'
    Assert-Invalid (Edit-Doc $good { param($d) $d.result = 'klaar' }) 'first-boot-state.schema.json' 'een onbekende uitkomst'
    Assert-Invalid (Edit-Doc $good { param($d) $d.attempts = 0 }) 'first-boot-state.schema.json' 'nul pogingen'
    Assert-Invalid (Edit-Doc $good { param($d) $d.steps[0].name = 'reboot' }) 'first-boot-state.schema.json' 'een onbekende stap'
    Assert-Invalid (Edit-Doc $good { param($d) $d.steps[0].status = 'misschien' }) 'first-boot-state.schema.json' 'een onbekende status'
    Assert-Invalid (Edit-Doc $good { param($d) $d.failure = 'Profile Missing' }) 'first-boot-state.schema.json' 'een fout met hoofdletters en spatie'
    Assert-Invalid (Edit-Doc $good { param($d) $d.profileSha256 = 'abc' }) 'first-boot-state.schema.json' 'een korte hash'
    Assert-Invalid (Edit-Doc $good { param($d) $d.checks.cipStaged = 'ja' }) 'first-boot-state.schema.json' 'een controle die geen boolean is'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName registrationToken -NotePropertyValue 'x' }) 'first-boot-state.schema.json' 'een onbekende eigenschap (er hoort nooit een token in)'
    Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove('steps') }) 'first-boot-state.schema.json' 'zonder steps'
    foreach ($name in 'pendingReboot', 'pending', 'bootTime') {
        Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove($name) }.GetNewClosure()) 'first-boot-state.schema.json' "zonder $name"
    }
    Assert-Invalid (Edit-Doc $good { param($d) $d.pendingReboot = 'ja' }) 'first-boot-state.schema.json' 'pendingReboot is een boolean'
    Assert-Invalid (Edit-Doc $good { param($d) $d.pending = @('Geen Code') }) 'first-boot-state.schema.json' 'een code met hoofdletters en spatie in pending'
    Assert-Invalid (Edit-Doc $good { param($d) $d.pending = @(1..11 | ForEach-Object { 'code-' + $_ }) }) 'first-boot-state.schema.json' 'meer dan tien codes in pending'
    Assert-Invalid (Edit-Doc $good { param($d) $d.bootTime = '2026-12-21 12:00' }) 'first-boot-state.schema.json' 'een opstarttijd zonder T en Z'

    # Het bewijs van de omzetting van AppLocker (stap 4b): proven of pending-after-restart, met de tijden en de herstelstappen. De eigenschap is niet verplicht (een bestand van voor de wijziging) en mag null zijn.
    $proof = '{"result":"pending-after-restart","code":"applocker-conversion-failed","via":"","since":"' + $time + '","finished":"' + $time + '","convertedTime":null,"seconds":255,"steps":[{"step":"gpupdate","ok":true,"after":31,"detail":"afsluitcode 0"},{"step":"service-restart","ok":false,"after":75,"detail":"NIET uitgevoerd: pid 1960 gelijk; sc stop 1051"}]}'
    $withProof = $good.Substring(0, $good.Length - 1) + ',"appLockerProof":' + $proof + '}'
    Assert-Valid $withProof 'first-boot-state.schema.json' 'een staat met een bewijs pending-after-restart'
    Assert-Valid ($good.Substring(0, $good.Length - 1) + ',"appLockerProof":null}') 'first-boot-state.schema.json' 'een staat met appLockerProof null'
    Assert-Valid (Edit-Doc $withProof { param($d) $d.appLockerProof.result = 'proven'; $d.appLockerProof.via = 'bestanden'; $d.appLockerProof.convertedTime = '2026-12-21T12:00:00Z'; $d.appLockerProof.steps = @() }) 'first-boot-state.schema.json' 'een bewijs proven zonder stappen'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.result = 'misschien' }) 'first-boot-state.schema.json' 'een onbekende uitkomst van het bewijs'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.steps[0].step = 'reboot' }) 'first-boot-state.schema.json' 'een onbekende herstelstap'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.steps[0].detail = 'caf' + [char] 233 }) 'first-boot-state.schema.json' 'een detail met een teken buiten ASCII'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.steps[0].detail = ('x' * 161) }) 'first-boot-state.schema.json' 'een detail van meer dan 160 tekens'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof | Add-Member -NotePropertyName token -NotePropertyValue 'x' }) 'first-boot-state.schema.json' 'een onbekende eigenschap in het bewijs'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.PSObject.Properties.Remove('code') }) 'first-boot-state.schema.json' 'een bewijs zonder code'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.seconds = 4000 }) 'first-boot-state.schema.json' 'meer dan 3600 seconden'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.steps = @(1..9 | ForEach-Object { [pscustomobject]@{ step = 'gpupdate'; ok = $true; after = 1; detail = 'x' } }) }) 'first-boot-state.schema.json' 'meer dan acht herstelstappen'
    Assert-Invalid (Edit-Doc $withProof { param($d) $d.appLockerProof.finished = '2026-12-21 12:00' }) 'first-boot-state.schema.json' 'een tijd zonder T en Z in het bewijs'
}

Invoke-ImageTest -Name 'Schema applied-profile en firewall-expected' -Action {
    $applied = '{"schemaVersion":1,"profileId":"exam-sample","profileSha256":"' + $hash + '","appliedTime":"' + $time + '","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}'
    Assert-Valid $applied 'applied-profile.schema.json' 'een toegepast profiel'
    Assert-Invalid (Edit-Doc $applied { param($d) $d.profileSha256 = 'XYZ' }) 'applied-profile.schema.json' 'een foute hash'
    Assert-Invalid (Edit-Doc $applied { param($d) $d.packs = @('Pakket') }) 'applied-profile.schema.json' 'een foute pakketnaam'
    Assert-Invalid (Edit-Doc $applied { param($d) $d.PSObject.Properties.Remove('appliedTime') }) 'applied-profile.schema.json' 'zonder tijd'
    Assert-Invalid (Edit-Doc $applied { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'applied-profile.schema.json' 'een onbekende eigenschap'

    $expected = '{"schemaVersion":1,"time":"' + $time + '","rules":["rise-azure-wireserver","rise-testapp-license"],"details":[{"name":"rise-azure-wireserver","direction":"Outbound","action":"Allow","protocol":"TCP","remoteAddress":["168.63.129.16"],"remotePort":["80","32526"],"program":null,"service":"WindowsAzureGuestAgent"},{"name":"rise-testapp-license","direction":"Outbound","action":"Allow","protocol":"TCP","remoteAddress":["192.0.2.10"],"remotePort":["27000"],"program":"C:\\Program Files\\RISE Testapp\\testapp.exe","service":null}]}'
    Assert-Valid $expected 'firewall-expected.schema.json' 'verwachte regels'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.rules = @() }) 'firewall-expected.schema.json' 'zonder regels'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.rules = @('rise-a', 'rise-a') }) 'firewall-expected.schema.json' 'dubbele regels'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.rules = @('azure-wireserver') }) 'firewall-expected.schema.json' 'een regel zonder voorvoegsel rise-'
    Assert-Invalid (Edit-Doc $expected { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'firewall-expected.schema.json' 'een onbekende eigenschap'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.PSObject.Properties.Remove('details') }) 'firewall-expected.schema.json' 'zonder details: de probe kan de regels dan niet per veld vergelijken'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].direction = 'Sideways' }) 'firewall-expected.schema.json' 'een onbekende richting'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].action = 'Maybe' }) 'firewall-expected.schema.json' 'een onbekende actie'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].protocol = 'ICMP' }) 'firewall-expected.schema.json' 'een ander protocol'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].remotePort = @('http') }) 'firewall-expected.schema.json' 'een poort die geen getal is'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].PSObject.Properties.Remove('service') }) 'firewall-expected.schema.json' 'zonder de binding aan een service'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0] | Add-Member -NotePropertyName owner -NotePropertyValue 'x' }) 'firewall-expected.schema.json' 'een onbekende eigenschap in een regel'
    Assert-Valid (Edit-Doc $expected { param($d) $d.details[0] | Add-Member -NotePropertyName localUser -NotePropertyValue 'D:(A;;CC;;;S-1-5-18)' }) 'firewall-expected.schema.json' 'een regel gebonden aan SYSTEM (localUser)'
    Assert-Valid (Edit-Doc $expected { param($d) $d.details[0] | Add-Member -NotePropertyName localUser -NotePropertyValue $null }) 'firewall-expected.schema.json' 'localUser mag leeg zijn'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0] | Add-Member -NotePropertyName localUser -NotePropertyValue 5 }) 'firewall-expected.schema.json' 'localUser is een tekst'
    Assert-Valid (Edit-Doc $expected { param($d) $d.details[0].direction = 'Inbound' }) 'firewall-expected.schema.json' 'een inkomende regel (het DHCP-antwoord)'
    Assert-Invalid (Edit-Doc $expected { param($d) $d.details[0].name = 'azure-wireserver' }) 'firewall-expected.schema.json' 'een regel zonder voorvoegsel rise- bij de details'
}

Invoke-ImageTest -Name 'Schema acceptance-result: uitkomsten en grenzen' -Action {
    $good = '{"schema":1,"pass":true,"setup":"ok","cleanup":true,"time":"' + $time + '","results":{"cmd":"blocked","ctl-run":"allowed","pwsh":"absent","wsl":"error"},"unexpected":[]}'
    Assert-Valid $good 'acceptance-result.schema.json' 'een geslaagd resultaat'
    Assert-Invalid (Edit-Doc $good { param($d) $d.results.cmd = 'maybe' }) 'acceptance-result.schema.json' 'een onbekende uitkomst'
    Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove('cleanup') }) 'acceptance-result.schema.json' 'zonder cleanup'
    Assert-Invalid (Edit-Doc $good { param($d) $d.setup = 'Mislukt!' }) 'acceptance-result.schema.json' 'een voorbereidingscode met hoofdletters'
    Assert-Invalid (Edit-Doc $good { param($d) $d.unexpected = @('een-veel-te-lange-code-voor-een-poging') }) 'acceptance-result.schema.json' 'een te lange code bij unexpected'
    Assert-Valid (Edit-Doc $good { param($d) $d.results | Add-Member -NotePropertyName 'no-shutdown-right' -NotePropertyValue 'blocked' }) 'acceptance-result.schema.json' 'de rechtenpoging in results'
    Assert-Valid (Edit-Doc $good { param($d) $d.pass = $false; $d.unexpected = @('no-shutdown-right') }) 'acceptance-result.schema.json' 'de lange code van de rechtenpoging (17 tekens) bij unexpected'
    Assert-Invalid (Edit-Doc $good { param($d) $d.unexpected = @('abcdefghijklmnopqrstuvwxy') }) 'acceptance-result.schema.json' 'een code van 25 tekens is te lang'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'acceptance-result.schema.json' 'een onbekende eigenschap'
    # Het optionele veld diagnose van de launcher: korte ASCII-tekst, hoogstens 300 tekens.
    Assert-Valid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue 'launcher language-mode=FullLanguage; type=BATCH; preflight exit=0; starts=37 failed=0' }) 'acceptance-result.schema.json' 'een diagnose van de launcher'
    Assert-Valid (Edit-Doc $good { param($d) $d.pass = $false; $d.setup = 'launcher-unavailable'; $d.results = [pscustomobject] @{}; $d | Add-Member -NotePropertyName diagnose -NotePropertyValue 'launcher language-mode=ConstrainedLanguage; add-type-failed: Cannot add type' }) 'acceptance-result.schema.json' 'launcher-unavailable met zijn diagnose'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue 12 }) 'acceptance-result.schema.json' 'een diagnose die geen tekst is'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue ('x' * 301) }) 'acceptance-result.schema.json' 'een diagnose van 301 tekens'
    Assert-Valid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue ('x' * 300) }) 'acceptance-result.schema.json' 'een diagnose van precies 300 tekens'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue ('tekst met ' + [char] 233) }) 'acceptance-result.schema.json' 'een diagnose met een teken buiten ASCII'
    # Het optionele veld byDesign: de aanvallen die in een auditronde bewust zijn toegestaan.
    Assert-Valid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName byDesign -NotePropertyValue @('msbuild', 'rundll32') }) 'acceptance-result.schema.json' 'byDesign met twee pogingen'
    Assert-Valid (Edit-Doc $good { param($d) $d.results | Add-Member -NotePropertyName 'acc-magnify' -NotePropertyValue 'allowed' }) 'acceptance-result.schema.json' 'een toegankelijkheidspoging in results'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName byDesign -NotePropertyValue 'msbuild' }) 'acceptance-result.schema.json' 'byDesign is een lijst'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName byDesign -NotePropertyValue @('abcdefghijklmnopqrstuvwxy') }) 'acceptance-result.schema.json' 'een code van 25 tekens bij byDesign'
}

Invoke-ImageTest -Name 'Schema canary-result: de kanarie van de aanvalstest, uitkomsten en grenzen' -Action {
    $good = '{"schema":1,"canary":true,"setup":"ok","outcome":"blocked","attempts":4,"errors":0,"blocked":{"n":4,"after":75,"sinceBoot":301,"sinceApply":420,"code":"create:1260"},"firstAttempt":{"sinceBoot":226,"sinceApply":345},"lastAttempt":{"sinceBoot":301,"sinceApply":420},"bootTime":"' + $time + '","applyTime":"' + $time + '","interval":25,"maxMinutes":6,"timeline":"226/a/R 251/a/R 276/a/R 301/b/R","cleanup":true,"time":"' + $time + '"}'
    Assert-Valid $good 'canary-result.schema.json' 'een kanarie met een blokkade'
    $never = '{"schema":1,"canary":true,"setup":"ok","outcome":"never","attempts":3,"errors":0,"blocked":null,"firstAttempt":{"sinceBoot":null,"sinceApply":null},"lastAttempt":{"sinceBoot":null,"sinceApply":null},"bootTime":null,"applyTime":null,"interval":25,"maxMinutes":6,"timeline":"-/a/R -/a/R -/a/R","cleanup":true,"time":"' + $time + '"}'
    Assert-Valid $never 'canary-result.schema.json' 'een kanarie zonder blokkade en zonder bekende opstarttijd'
    $failed = '{"schema":1,"canary":true,"setup":"launcher-unavailable","outcome":"error","attempts":0,"errors":0,"blocked":null,"firstAttempt":null,"lastAttempt":null,"bootTime":null,"applyTime":null,"interval":25,"maxMinutes":6,"timeline":"","cleanup":true,"time":"' + $time + '","diagnose":"launcher language-mode=ConstrainedLanguage"}'
    Assert-Valid $failed 'canary-result.schema.json' 'een kanarie waarvan de voorbereiding mislukte'
    Assert-Invalid (Edit-Doc $good { param($d) $d.outcome = 'maybe' }) 'canary-result.schema.json' 'een onbekende uitkomst'
    Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove('timeline') }) 'canary-result.schema.json' 'zonder tijdlijn'
    Assert-Invalid (Edit-Doc $good { param($d) $d.PSObject.Properties.Remove('blocked') }) 'canary-result.schema.json' 'zonder het veld blocked (null is toegestaan, weglaten niet)'
    Assert-Invalid (Edit-Doc $good { param($d) $d.setup = 'Mislukt!' }) 'canary-result.schema.json' 'een voorbereidingscode met hoofdletters'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'canary-result.schema.json' 'een onbekende eigenschap'
    Assert-Invalid (Edit-Doc $good { param($d) $d.canary = $false }) 'canary-result.schema.json' 'canary is altijd true'
    Assert-Invalid (Edit-Doc $good { param($d) $d.attempts = -1 }) 'canary-result.schema.json' 'een negatief aantal pogingen'
    Assert-Invalid (Edit-Doc $good { param($d) $d.interval = 4 }) 'canary-result.schema.json' 'een wachttijd onder de 5 seconden'
    Assert-Invalid (Edit-Doc $good { param($d) $d.maxMinutes = 31 }) 'canary-result.schema.json' 'een tijdslimiet boven de 30 minuten'
    Assert-Invalid (Edit-Doc $good { param($d) $d.bootTime = 'gisteren' }) 'canary-result.schema.json' 'een opstarttijd die geen tijd is'
    Assert-Invalid (Edit-Doc $good { param($d) $d.blocked.code = ('create:1260 ' + [char] 233) }) 'canary-result.schema.json' 'een foutcode met een teken buiten ASCII'
    Assert-Invalid (Edit-Doc $good { param($d) $d.blocked | Add-Member -NotePropertyName extra -NotePropertyValue 1 }) 'canary-result.schema.json' 'een onbekende eigenschap in blocked'
    Assert-Invalid (Edit-Doc $good { param($d) $d.firstAttempt.PSObject.Properties.Remove('sinceApply') }) 'canary-result.schema.json' 'firstAttempt zonder sinceApply'
    Assert-Valid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue ('x' * 300) }) 'canary-result.schema.json' 'een diagnose van precies 300 tekens'
    Assert-Invalid (Edit-Doc $good { param($d) $d | Add-Member -NotePropertyName diagnose -NotePropertyValue ('x' * 301) }) 'canary-result.schema.json' 'een diagnose van 301 tekens'
}

Invoke-ImageTest -Name 'RiseVm in PowerShell 7: wat de VM-code oplevert, volgt de schema''s' -Action {
    Import-Module -Name $moduleFile -Force -DisableNameChecking
    try {
        $stamp = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc')
        $info = [pscustomobject]@{ ImageVersion = '2026.12.1'; WindowsBuild = '26200.1000' }

        $ready = [pscustomobject]@{ Ready = $true; Checks = ([ordered]@{ firstBootCompleted = $true; winrmClosed = $true }); Reasons = [string[]] @(); Errors = @{}; ProfileId = 'exam-sample' }
        $json = New-RiseProbeResult -Readiness $ready -ImageInfo $info -ProfileId 'exam-sample' -Time $stamp
        Assert-Valid $json 'probe.schema.json' 'de probe als alles klopt'
        Assert-True (($json | ConvertFrom-Json).ready -eq $true) 'ready true'

        $reasons = New-Object System.Collections.Generic.List[string]
        foreach ($index in 1..200) { [void] $reasons.Add('reden-' + $index + '-' + ('x' * 30)) }
        $checks = [ordered]@{}
        foreach ($index in 1..40) { $checks['check' + $index] = ($index % 2 -eq 0) }
        $bad = [pscustomobject]@{ Ready = $false; Checks = $checks; Reasons = [string[]] $reasons.ToArray(); Errors = @{}; ProfileId = 'x' }
        $json = New-RiseProbeResult -Readiness $bad -ImageInfo $info -ProfileId 'x' -Time $stamp
        Assert-Valid $json 'probe.schema.json' 'de probe met heel veel redenen'
        Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'kleiner dan 3500 bytes'

        Assert-Valid (New-RiseProbeFallbackJson -Time $stamp) 'probe.schema.json' 'het noodresultaat'

        $battery = New-RiseAttackBattery -Token 'abcdef01' -Work 'C:\Werk' -StudentTemp 'C:\Leerling\Temp' -StudentDownloads 'C:\Leerling\Downloads' `
            -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true }
        $outcomes = @{}
        foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
        $result = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $stamp
        Assert-Valid $result 'acceptance-result.schema.json' 'het resultaat van de aanvalstest'
        Assert-True (Test-RiseAcceptanceResult -Json $result) 'de lezer accepteert het resultaat'
        $outcomes['cmd'] = 'allowed'
        $outcomes['no-shutdown-right'] = 'allowed'
        $deviation = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $stamp
        Assert-Valid $deviation 'acceptance-result.schema.json' 'een resultaat met afwijkingen, ook van de rechtenpoging'
        Assert-Equal 'cmd,no-shutdown-right' (@(($deviation | ConvertFrom-Json).unexpected) -join ',') 'beide afwijkingen staan in unexpected'
        Assert-Valid (ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes @{} -Setup 'not-elevated' -Cleanup $true -Time $stamp) 'acceptance-result.schema.json' 'een mislukte voorbereiding'
        Assert-Valid (ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes @{} -Setup 'launcher-unavailable' -Cleanup $true -Time $stamp -Diagnose 'launcher language-mode=ConstrainedLanguage; add-type-failed: Cannot add type') 'acceptance-result.schema.json' 'launcher-unavailable met de diagnose van de launcher'

        # De kanarie: wat de VM-code oplevert, volgt het schema (een blokkade, geen blokkade, een mislukte voorbereiding).
        $entries = @(
            [pscustomobject]@{ N = 1; Outcome = 'allowed'; After = 0.4; SinceBoot = 226.2; SinceApply = 345.1; Service = 'Running'; Code = 'ok' },
            [pscustomobject]@{ N = 2; Outcome = 'allowed'; After = 25.9; SinceBoot = 251.9; SinceApply = 370.8; Service = 'Running'; Code = 'ok' },
            [pscustomobject]@{ N = 3; Outcome = 'blocked'; After = 51.4; SinceBoot = 277.4; SinceApply = $null; Service = 'Running'; Code = 'create:1260' }
        )
        $canary = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts $entries -BootTime $stamp.AddMinutes(-5) -ApplyTime $stamp.AddMinutes(-3) -Time $stamp
        Assert-Valid $canary 'canary-result.schema.json' 'de kanarie met een blokkade'
        Assert-True (Test-RiseCanaryResult -Json $canary) 'de lezer accepteert de kanarie'
        Assert-Valid (ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts @($entries[0], $entries[1]) -Time $stamp) 'canary-result.schema.json' 'de kanarie zonder blokkade (never)'
        Assert-Valid (ConvertTo-RiseCanaryResult -Setup 'launcher-unavailable' -Time $stamp -Diagnose 'launcher language-mode=ConstrainedLanguage') 'canary-result.schema.json' 'de kanarie met een mislukte voorbereiding'
        $many = @(1..300 | ForEach-Object { [pscustomobject]@{ N = $_; Outcome = 'allowed'; After = $_; SinceBoot = (200 + $_); SinceApply = $null; Service = 'Running'; Code = 'ok' } })
        $long = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts $many -Time $stamp -Diagnose ('d' * 300)
        Assert-Valid $long 'canary-result.schema.json' 'een kanarie met heel veel pogingen'
        Assert-True ([Text.Encoding]::UTF8.GetByteCount($long) -lt 3500) 'ook dan kleiner dan 3500 bytes'

        $root = Join-Path ([IO.Path]::GetTempPath()) ('rise-image-test-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'state') -Force | Out-Null
        try {
            Set-RiseRoot -Path $root
            $state = New-RiseFirstBootState -Attempts 1 -StartedTime $time -Time $stamp
            Save-RiseFirstBootState -State $state
            Assert-Valid ([IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))) 'first-boot-state.schema.json' 'de staat tijdens de eerste start'
            Set-RiseFirstBootStep -State $state -Name 'entra-join' -Status success -Code 'joined' -Time $stamp
            Set-RiseFirstBootStep -State $state -Name 'profile' -Status failed -Code 'profile-missing' -Time $stamp
            Complete-RiseFirstBootState -State $state -Result failed -Failure 'profile-missing' -Time $stamp
            Save-RiseFirstBootState -State $state
            Assert-Valid ([IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))) 'first-boot-state.schema.json' 'de mislukte staat'
            $state['profileId'] = 'exam-sample'
            $state['profileSha256'] = $hash
            $state['checks'] = [ordered]@{ cipStaged = $true; firewallDefaultBlock = $false }
            Complete-RiseFirstBootState -State $state -Result success -Time $stamp
            Save-RiseFirstBootState -State $state
            Assert-Valid ([IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))) 'first-boot-state.schema.json' 'de geslaagde staat'
            Set-RiseFirstBootPending -State $state -Pending @('appcontrol-allow', 'applocker-service') -BootTime $stamp
            Save-RiseFirstBootState -State $state
            Assert-Valid ([IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))) 'first-boot-state.schema.json' 'de geslaagde staat met pendingReboot'

            [IO.File]::WriteAllText((Get-RisePath -Name ImageFile), ('{"schemaVersion":1,"imageVersion":"2026.12.1","windowsBuild":"26200.1000","commit":"' + ('0' * 40) + '","builtUtc":"' + $time + '"}'))
            $read = Get-RiseImageInfo
            Assert-Equal '2026.12.1' $read.ImageVersion 'imageVersion uit build-info.json'
            Assert-Equal '26200.1000' $read.WindowsBuild 'windowsBuild uit build-info.json'
        }
        finally {
            Set-RiseRoot -Path 'C:\RISE'
            Remove-TestWorkspace -Path $root
        }
    }
    finally {
        Remove-Module -Name RiseVm -Force -ErrorAction SilentlyContinue
    }
}

Invoke-ImageTest -Name 'Profiel: Test-RiseProfile en profile.schema.json zijn het eens' -Action {
    Import-Module -Name $moduleFile -Force -DisableNameChecking
    try {
        $ceiling = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]},{"name":"rise-matlab","apps":["matlab","matlab-doc"]}],"sites":["exam.example.nl","docs.example.nl"],"accessibility":["magnifier","osk"]}' | ConvertFrom-Json
        $base = '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}'
        $cases = New-Object System.Collections.Generic.List[object]
        # Test-Json van PowerShell 7.1 vergelijkt een enum los: "1" is gelijk aan 1. De code hoort dat strenger te doen.
        function Add-Case { param([string] $Name, [string] $Json, [bool] $Valid, [switch] $CodeOnly) [void] $cases.Add(@{ Name = $Name; Json = $Json; Valid = $Valid; CodeOnly = [bool] $CodeOnly }) }

        Add-Case 'basis' $base $true
        Add-Case 'lege lijsten' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}' $true
        Add-Case 'Edge als platformapplicatie zonder pakket' '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"]}' $true
        Add-Case 'Edge naast de applicatie van een pakket' '{"schemaVersion":1,"profileId":"web","packs":["rise-testapp"],"apps":["rise-testapp","edge"],"sites":["exam.example.nl"]}' $true
        Add-Case 'Edge zonder websites in het profiel' '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":[]}' $false -CodeOnly
        Add-Case 'meer pakketten en websites' '{"schemaVersion":1,"profileId":"exam.2026-12_a","packs":["rise-testapp","rise-matlab"],"apps":["rise-testapp","matlab"],"sites":["exam.example.nl","docs.example.nl"]}' $true
        Add-Case 'profileId van 63 tekens' ((Edit-Doc $base { param($d) $d.profileId = 'a' * 63 })) $true
        Add-Case 'profileId van 64 tekens' ((Edit-Doc $base { param($d) $d.profileId = 'a' * 64 })) $false
        Add-Case 'profileId met spatie' ((Edit-Doc $base { param($d) $d.profileId = 'exam sample' })) $false
        Add-Case 'profileId begint met een streepje' ((Edit-Doc $base { param($d) $d.profileId = '-exam' })) $false
        Add-Case 'lege profileId' ((Edit-Doc $base { param($d) $d.profileId = '' })) $false
        Add-Case 'schemaVersion 2' ((Edit-Doc $base { param($d) $d.schemaVersion = 2 })) $false
        Add-Case 'schemaVersion als tekst' ((Edit-Doc $base { param($d) $d.schemaVersion = '1' })) $false -CodeOnly
        Add-Case 'dubbel pakket' ((Edit-Doc $base { param($d) $d.packs = @('rise-testapp', 'rise-testapp') })) $false
        Add-Case 'pakket met hoofdletters' ((Edit-Doc $base { param($d) $d.packs = @('Rise-Testapp') })) $false
        Add-Case 'pakket van twee tekens' ((Edit-Doc $base { param($d) $d.packs = @('ab') })) $false
        Add-Case 'app met underscore' ((Edit-Doc $base { param($d) $d.apps = @('rise_testapp') })) $false
        Add-Case 'dubbele app' ((Edit-Doc $base { param($d) $d.apps = @('rise-testapp', 'rise-testapp') })) $false
        Add-Case 'site met schema' ((Edit-Doc $base { param($d) $d.sites = @('https://exam.example.nl') })) $false
        Add-Case 'site met jokerteken' ((Edit-Doc $base { param($d) $d.sites = @('*.example.nl') })) $false
        Add-Case 'site met hoofdletters' ((Edit-Doc $base { param($d) $d.sites = @('Exam.example.nl') })) $false
        Add-Case 'site met punt aan het eind' ((Edit-Doc $base { param($d) $d.sites = @('exam.example.nl.') })) $false
        Add-Case 'site met pad' ((Edit-Doc $base { param($d) $d.sites = @('exam.example.nl/pad') })) $false
        Add-Case 'dubbele site' ((Edit-Doc $base { param($d) $d.sites = @('exam.example.nl', 'exam.example.nl') })) $false
        Add-Case 'argumenten' ((Edit-Doc $base { param($d) $d | Add-Member -NotePropertyName arguments -NotePropertyValue @('-x') })) $false
        Add-Case 'onbekende eigenschap' ((Edit-Doc $base { param($d) $d | Add-Member -NotePropertyName extra -NotePropertyValue 1 })) $false
        Add-Case 'zonder apps' ((Edit-Doc $base { param($d) $d.PSObject.Properties.Remove('apps') })) $false
        Add-Case 'zonder sites' ((Edit-Doc $base { param($d) $d.PSObject.Properties.Remove('sites') })) $false
        Add-Case 'zonder profileId' ((Edit-Doc $base { param($d) $d.PSObject.Properties.Remove('profileId') })) $false
        Add-Case 'pakketten als tekst' ((Edit-Doc $base { param($d) $d.packs = 'rise-testapp' })) $false
        Add-Case '21 websites' ((Edit-Doc $base { param($d) $d.sites = @(1..21 | ForEach-Object { 'site' + $_ + '.example.nl' }) })) $false
        Add-Case '21 pakketten' ((Edit-Doc $base { param($d) $d.packs = @(1..21 | ForEach-Object { 'pakket-' + $_ + 'x' }) })) $false
        Add-Case '41 applicaties' ((Edit-Doc $base { param($d) $d.apps = @(1..41 | ForEach-Object { 'app-' + $_ + 'x' }) })) $false

        # startPage: https, host uit sites. Het schema kent geen verband tussen startPage en sites en geen poortbeperking; de code is daar strenger.
        $startPage = { param($Value) (Edit-Doc $base { param($d) $d | Add-Member -NotePropertyName startPage -NotePropertyValue $Value }.GetNewClosure()) }
        Add-Case 'startPage' (& $startPage 'https://exam.example.nl/start') $true
        Add-Case 'startPage zonder pad' (& $startPage 'https://exam.example.nl') $true
        Add-Case 'startPage met de standaardpoort' (& $startPage 'https://exam.example.nl:443/start') $true
        Add-Case 'startPage met query en fragment' (& $startPage 'https://exam.example.nl/start?a=1&b=2#top') $true
        Add-Case 'startPage van 2048 tekens' (& $startPage ('https://exam.example.nl/' + ('a' * 2024))) $true
        Add-Case 'startPage van 2049 tekens' (& $startPage ('https://exam.example.nl/' + ('a' * 2025))) $false
        Add-Case 'startPage met http' (& $startPage 'http://exam.example.nl/') $false
        Add-Case 'startPage met hoofdletters in de host' (& $startPage 'https://Exam.example.nl/') $false
        Add-Case 'startPage met een spatie in het pad' (& $startPage 'https://exam.example.nl/een pad') $false
        Add-Case 'startPage met een gebruikersnaam' (& $startPage ('https://exam.example.nl' + [char] 64 + 'example.nl/')) $false
        Add-Case 'startPage met een jokerteken' (& $startPage 'https://*.example.nl/') $false
        Add-Case 'startPage met een vraagteken direct na de host' (& $startPage 'https://exam.example.nl?a=1') $false
        Add-Case 'lege startPage' (& $startPage '') $false
        Add-Case 'startPage null' (& $startPage $null) $false
        Add-Case 'startPage als getal' (& $startPage 5) $false
        Add-Case 'startPage buiten de websites van het profiel' (& $startPage 'https://docs.example.nl/') $false -CodeOnly
        Add-Case 'startPage met een andere poort' (& $startPage 'https://exam.example.nl:8443/') $false -CodeOnly

        # tenantId: een GUID zoals dsregcmd hem toont (hoofdletters en kleine letters).
        $tenantId = { param($Value) (Edit-Doc $base { param($d) $d | Add-Member -NotePropertyName tenantId -NotePropertyValue $Value }.GetNewClosure()) }
        Add-Case 'tenantId' (& $tenantId '00000000-0000-0000-0000-000000000001') $true
        Add-Case 'tenantId met hoofdletters' (& $tenantId ('00000000-0000-0000-0000-0000000000' + 'AB')) $true
        Add-Case 'tenantId met accolades' (& $tenantId '{00000000-0000-0000-0000-000000000001}') $false
        Add-Case 'tenantId zonder streepjes' (& $tenantId (('0' * 31) + '1')) $false
        Add-Case 'tenantId met een letter buiten hex' (& $tenantId '00000000-0000-0000-0000-00000000000g') $false
        Add-Case 'tenantId als domeinnaam' (& $tenantId 'contoso.onmicrosoft.com') $false
        Add-Case 'lege tenantId' (& $tenantId '') $false
        Add-Case 'tenantId null' (& $tenantId $null) $false
        Add-Case 'tenantId als getal' (& $tenantId 5)  $false

        # accessibility: osk, narrator en magnifier (true of false, standaard uit); true mag alleen als het plafond het hulpmiddel noemt (het plafond van deze test: magnifier en osk).
        $accessibility = { param($Value) (Edit-Doc $base { param($d) $d | Add-Member -NotePropertyName accessibility -NotePropertyValue $Value }.GetNewClosure()) }
        Add-Case 'accessibility: alles uit' (& $accessibility ([pscustomobject]@{ osk = $false; narrator = $false; magnifier = $false })) $true
        Add-Case 'accessibility: een leeg object' (& $accessibility ([pscustomobject]@{})) $true
        Add-Case 'accessibility: osk aan, binnen het plafond' (& $accessibility ([pscustomobject]@{ osk = $true })) $true
        Add-Case 'accessibility: osk en magnifier aan, narrator uit' (& $accessibility ([pscustomobject]@{ osk = $true; magnifier = $true; narrator = $false })) $true
        Add-Case 'accessibility: narrator aan, buiten het plafond' (& $accessibility ([pscustomobject]@{ narrator = $true })) $false -CodeOnly
        Add-Case 'accessibility: narrator uit mag altijd' (& $accessibility ([pscustomobject]@{ narrator = $false })) $true
        Add-Case 'accessibility: utilman bestaat niet' (& $accessibility ([pscustomobject]@{ utilman = $true })) $false
        Add-Case 'accessibility: utilman uit bestaat ook niet' (& $accessibility ([pscustomobject]@{ utilman = $false })) $false
        Add-Case 'accessibility: sethc bestaat niet' (& $accessibility ([pscustomobject]@{ sethc = $true })) $false
        Add-Case 'accessibility: hoofdletters' (& $accessibility ([pscustomobject]@{ Osk = $true })) $false
        Add-Case 'accessibility: de waarde is tekst' (& $accessibility ([pscustomobject]@{ osk = 'true' })) $false
        Add-Case 'accessibility: de waarde is een getal' (& $accessibility ([pscustomobject]@{ osk = 1 })) $false
        Add-Case 'accessibility: de waarde is null' (& $accessibility ([pscustomobject]@{ osk = $null })) $false
        Add-Case 'accessibility: een lijst' (& $accessibility @('osk')) $false
        Add-Case 'accessibility: tekst' (& $accessibility 'osk') $false
        Add-Case 'accessibility: null' (& $accessibility $null) $false

        foreach ($case in $cases) {
            $profileObject = $case.Json | ConvertFrom-Json
            $byCode = [bool] (Test-RiseProfile -Profile $profileObject -Ceiling $ceiling).Valid
            Assert-Equal $case.Valid $byCode ("code (Test-RiseProfile): " + $case.Name)
            if (-not $case.CodeOnly) {
                $bySchema = Test-Doc -Json $case.Json -Schema 'profile.schema.json'
                Assert-Equal $case.Valid $bySchema ("schema: " + $case.Name)
            }
        }
    }
    finally {
        Remove-Module -Name RiseVm -Force -ErrorAction SilentlyContinue
    }
}

Invoke-ImageTest -Name 'Plafond en pakket: de code wijst niet af wat het schema toestaat' -Action {
    Import-Module -Name $moduleFile -Force -DisableNameChecking
    try {
        $ceilings = @(
            '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}',
            '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}',
            '{"schemaVersion":1,"packs":[],"sites":[]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":[]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["osk"]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["magnifier","narrator","osk"]}'
        )
        foreach ($json in $ceilings) {
            Assert-True (Test-Doc -Json $json -Schema 'ceiling.schema.json') 'plafond volgens het schema'
            Assert-True ([bool] (Test-RiseCeiling -Ceiling ($json | ConvertFrom-Json)).Valid) 'plafond volgens de code'
        }
        foreach ($json in '{"schemaVersion":1,"packs":[],"sites":["*.example.nl"]}', '{"schemaVersion":1,"packs":[{"name":"Hoofdletters","apps":[]}],"sites":[]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"extra":1}', '{"schemaVersion":1,"packs":[]}',
            '{"schemaVersion":1,"packs":[{"name":"rise-a1","apps":["edge"]}],"sites":["exam.example.nl"]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["utilman"]}', '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["sethc"]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["osk","osk"]}', '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["Osk"]}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":"osk"}', '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":null}',
            '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":{"osk":true}}') {
            Assert-True (-not (Test-Doc -Json $json -Schema 'ceiling.schema.json')) ('ongeldig plafond volgens het schema: ' + $json)
            Assert-True (-not [bool] (Test-RiseCeiling -Ceiling ($json | ConvertFrom-Json)).Valid) ('ongeldig plafond volgens de code: ' + $json)
        }

        $pack = '{"schemaVersion":1,"name":"rise-testapp","displayName":"RISE testapplicatie","publisher":"RISE","version":"1.0.0","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Testapplicatie","arguments":["--vast"]}],"canExecuteCode":false,"updatesDisabled":true}'
        Assert-True (Test-Doc -Json $pack -Schema 'pack.schema.json') 'pakket volgens het schema'
        Assert-True ([bool] (Test-RisePack -Pack ($pack | ConvertFrom-Json)).Valid) 'pakket volgens de code'
        $variants = @(
            @{ Name = 'andere installDir'; Json = (Edit-Doc $pack { param($d) $d.installDir = 'C:\Program Files (x86)\Anders\Map' }); Valid = $true },
            @{ Name = 'installDir buiten Program Files'; Json = (Edit-Doc $pack { param($d) $d.installDir = 'C:\Temp\app' }); Valid = $false },
            @{ Name = 'installDir met een jokerteken'; Json = (Edit-Doc $pack { param($d) $d.installDir = 'C:\Program Files\App*' }); Valid = $false },
            @{ Name = 'pad van het startbestand is absoluut'; Json = (Edit-Doc $pack { param($d) $d.startFiles[0].path = 'C:\Windows\System32\cmd.exe' }); Valid = $false },
            @{ Name = 'pad met een submap'; Json = (Edit-Doc $pack { param($d) $d.startFiles[0].path = 'bin\testapp.exe' }); Valid = $true },
            @{ Name = 'geen startbestanden'; Json = (Edit-Doc $pack { param($d) $d.startFiles = @() }); Valid = $false },
            @{ Name = 'id met hoofdletters'; Json = (Edit-Doc $pack { param($d) $d.startFiles[0].id = 'RiseApp' }); Valid = $false },
            @{ Name = 'lege weergavenaam'; Json = (Edit-Doc $pack { param($d) $d.startFiles[0].displayName = '' }); Valid = $false },
            @{ Name = 'argument dat geen tekst is'; Json = (Edit-Doc $pack { param($d) $d.startFiles[0].arguments = @(1) }); Valid = $false },
            @{ Name = 'naam met hoofdletters'; Json = (Edit-Doc $pack { param($d) $d.name = 'RiseTestapp' }); Valid = $false },
            @{ Name = 'schemaVersion 2'; Json = (Edit-Doc $pack { param($d) $d.schemaVersion = 2 }); Valid = $false }
        )
        foreach ($variant in $variants) {
            $bySchema = Test-Doc -Json $variant.Json -Schema 'pack.schema.json'
            $byCode = [bool] (Test-RisePack -Pack ($variant.Json | ConvertFrom-Json)).Valid
            Assert-Equal $variant.Valid $bySchema ('schema: ' + $variant.Name)
            Assert-Equal $variant.Valid $byCode ('code (Test-RisePack): ' + $variant.Name)
        }
    }
    finally {
        Remove-Module -Name RiseVm -Force -ErrorAction SilentlyContinue
    }
}

Write-TestSummary
