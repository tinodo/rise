Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

$sampleProfileJson = [IO.File]::ReadAllText((Join-Path $script:RuntimeExamples 'profile.sample.json'))
$ceilingJson = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]},{"name":"rise-matlab","apps":["matlab","matlab-doc"]}],"sites":["exam.example.nl","docs.example.nl"]}'

function Get-ProfileReasons {
    param([AllowNull()][string] $ProfileJson, [string] $CeilingJson = $ceilingJson)
    $profileObject = $null
    if ($null -ne $ProfileJson) { $profileObject = $ProfileJson | ConvertFrom-Json }
    $result = Test-RiseProfile -Profile $profileObject -Ceiling ($CeilingJson | ConvertFrom-Json)
    return , @($result.Reasons)
}

function New-FakeFetcher {
    param([object[]] $Responses, $Calls)
    $queue = New-Object System.Collections.Generic.Queue[object]
    foreach ($response in $Responses) { $queue.Enqueue($response) }
    return { param($Uri, $Seconds)
        [void] $Calls.Add($Uri + '|' + $Seconds)
        $next = $queue.Dequeue()
        if ($next -is [scriptblock]) { return (& $next) }
        return $next
    }.GetNewClosure()
}

function ConvertTo-UserData {
    param([string] $Json)
    return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Json))
}

Invoke-ImageTest -Name 'Paden: Set-RiseRoot bepaalt alle paden' -Action {
    Set-RiseRoot -Path 'D:\Proef\'
    try {
        Assert-Equal 'D:\Proef' (Get-RiseRoot) 'root zonder slash aan het eind'
        Assert-Equal 'D:\Proef\state\first-boot.json' (Get-RisePath -Name FirstBootFile) 'first-boot.json'
        Assert-Equal 'D:\Proef\state\profile.json' (Get-RisePath -Name ProfileFile) 'profile.json'
        Assert-Equal 'D:\Proef\state\applied-profile.json' (Get-RisePath -Name AppliedFile) 'applied-profile.json'
        Assert-Equal 'D:\Proef\state\firewall-expected.json' (Get-RisePath -Name FirewallExpectedFile) 'firewall-expected.json'
        Assert-Equal 'D:\Proef\state\applocker.sha256' (Get-RisePath -Name AppLockerHashFile) 'applocker.sha256'
        Assert-Equal 'D:\Proef\policy\ceiling.json' (Get-RisePath -Name CeilingFile) 'ceiling.json'
        Assert-Equal 'D:\Proef\build-info.json' (Get-RisePath -Name ImageFile) 'build-info.json'
        Assert-Equal 'D:\Proef\vendor' (Get-RisePath -Name Vendor) 'vendor'
        Assert-Equal 'D:\Proef\state\build-vm.marker' (Get-RisePath -Name BuildMarkerFile) 'de markering van de bouw-VM'
        Assert-True (-not (Test-RiseBuildMarker)) 'zonder de map bestaat de markering niet'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
    }
    Assert-Equal 'C:\RISE' (Get-RiseRoot) 'standaard C:\RISE'
}

Invoke-ImageTest -Name 'Markering van de bouw-VM: Test-RiseBuildMarker kijkt alleen of het pad bestaat' -Action {
    $workspace = New-TestWorkspace
    try {
        Set-RiseRoot -Path $workspace
        Assert-True (-not (Test-RiseBuildMarker)) 'geen map state: geen markering'
        $state = Join-Path $workspace 'state'
        New-Item -ItemType Directory -Path $state | Out-Null
        Assert-True (-not (Test-RiseBuildMarker)) 'een lege map state: geen markering'
        [IO.File]::WriteAllText((Join-Path $state 'lockdown.json'), '{}')
        Assert-True (-not (Test-RiseBuildMarker)) 'een ander bestand in state is geen markering'
        [IO.File]::WriteAllText((Join-Path $state 'build-vm.marker'), 'x')
        Assert-True (Test-RiseBuildMarker) 'het bestand state\build-vm.marker is de markering'
        Remove-Item -LiteralPath (Join-Path $state 'build-vm.marker')
        Assert-True (-not (Test-RiseBuildMarker)) 'zonder het bestand is ze weg'
        New-Item -ItemType Directory -Path (Join-Path $state 'build-vm.marker') | Out-Null
        Assert-True (Test-RiseBuildMarker) 'elk pad dat bestaat telt, ook een map'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Tekst: ASCII, lengte en tijd' -Action {
    $text = 'caf' + [char] 233 + [char] 0x20AC + "`tx"
    Assert-Equal 'caf?? x' (ConvertTo-RiseAscii -Text $text) 'tekens buiten ASCII worden een vraagteken'
    Assert-Equal 'abc' (ConvertTo-RiseAscii -Text 'abcdef' -MaxLength 3) 'lengte'
    Assert-Equal '' (ConvertTo-RiseAscii -Text $null) 'null is leeg'
    $kept = ConvertTo-RiseAscii -Text "a`r`nb" -KeepLineBreaks
    Assert-Equal "a`r`nb" $kept 'regeleinden blijven op verzoek'
    Assert-Equal '2026-12-21T12:00:05Z' (Format-RiseTime -Time ([datetime]::new(2026, 12, 21, 12, 0, 5, [DateTimeKind]::Utc))) 'tijd in UTC met Z'
}

Invoke-ImageTest -Name 'Geheimen: Protect-RiseText verbergt opgegeven waarden en een JWT' -Action {
    Clear-RiseRedaction
    $jwt = [string]::Join('.', @(('ey' + 'J' + 'hbGciOiJIUzI1NiJ9'), 'cGF5bG9hZHBheWxvYWQ', 'c2lnbmF0dXJl'))
    $text = Protect-RiseText -Text ('fout met ' + $jwt + ' en geheim-een en geheim-twee') -Redact @('geheim-een')
    Assert-True ($text -notmatch [regex]::Escape($jwt)) 'JWT is weg'
    Assert-True ($text -notmatch 'geheim-een') 'opgegeven geheim is weg'
    Assert-True ($text -match 'geheim-twee') 'andere tekst blijft'
    Add-RiseRedaction -Secret 'geheim-twee'
    try {
        Assert-True ((Protect-RiseText -Text 'a geheim-twee b') -notmatch 'geheim-twee') 'Add-RiseRedaction werkt overal'
    }
    finally {
        Clear-RiseRedaction
    }
    Assert-Equal 'a geheim-twee b' (Protect-RiseText -Text 'a geheim-twee b') 'na Clear-RiseRedaction blijft de tekst staan'
    Assert-Equal '' (Protect-RiseText -Text $null) 'null is leeg'
}

Invoke-ImageTest -Name 'Logboek: ASCII, geen token, en niets zonder Start-RiseLog' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Set-RiseRoot -Path $workspace
        Write-RiseLog -Message 'voor het starten'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspace 'logs'))) 'zonder Start-RiseLog komt er geen logmap'
        Start-RiseLog -Name 'proef'
        Write-RiseLog -Message ('token abc123geheim en caf' + [char] 233) -Redact @('abc123geheim')
        Write-RiseLog -Message 'een waarschuwing' -Level WARN
        Stop-RiseLog
        Write-RiseLog -Message 'na het stoppen'
        $path = Join-Path $workspace 'logs\proef.log'
        $bytes = [IO.File]::ReadAllBytes($path)
        foreach ($byte in $bytes) { Assert-True ($byte -le 127) 'logboek is ASCII' }
        $text = [IO.File]::ReadAllText($path)
        Assert-True ($text -notmatch 'abc123geheim') 'het token staat niet in het logboek'
        Assert-True ($text -match '\[WARN\] een waarschuwing') 'niveau staat erbij'
        Assert-True ($text -notmatch 'na het stoppen') 'na Stop-RiseLog wordt niets meer geschreven'
        Assert-True ($text -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z \[INFO\]') 'tijd en niveau vooraan'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'JSON: atomair schrijven zonder BOM, terug lezen, ongeldige JSON geeft een code' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $path = Join-Path $workspace 'map\bestand.json'
        Write-RiseJson -Path $path -InputObject ([ordered]@{ naam = ('caf' + [char] 233); lijst = @('een') })
        Write-RiseJson -Path $path -InputObject ([ordered]@{ naam = 'twee'; lijst = @('een', 'twee') })
        $bytes = [IO.File]::ReadAllBytes($path)
        Assert-True (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) 'geen BOM'
        foreach ($byte in $bytes) { Assert-True ($byte -le 127) 'ASCII' }
        Assert-True (-not (Test-Path -LiteralPath ($path + '.tmp'))) 'geen tijdelijk bestand over'
        $data = Read-RiseJson -Path $path
        Assert-Equal 'twee' $data.naam 'tweede schrijfbeurt wint'
        Assert-Equal 2 @($data.lijst).Count 'lijst'
        Assert-True ($null -eq (Read-RiseJson -Path (Join-Path $workspace 'bestaat-niet.json'))) 'ontbrekend bestand geeft $null'
        [IO.File]::WriteAllText((Join-Path $workspace 'kapot.json'), '{ "a": ')
        Assert-Throws { Read-RiseJson -Path (Join-Path $workspace 'kapot.json') } 'json-invalid' 'ongeldige JSON'
        [IO.File]::WriteAllText((Join-Path $workspace 'leeg.json'), '   ')
        Assert-Throws { Read-RiseJson -Path (Join-Path $workspace 'leeg.json') } 'json-empty' 'leeg bestand'
        Assert-True ($null -eq (Read-RiseJsonSafe -Path (Join-Path $workspace 'kapot.json'))) 'Read-RiseJsonSafe geeft $null bij een fout'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Hash: sha256 van tekst en bestand' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $expected = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
        Assert-Equal $expected (Get-RiseStringSha256 -Text 'abc') 'bekende waarde van abc'
        [IO.File]::WriteAllText((Join-Path $workspace 'abc.txt'), 'abc', [Text.Encoding]::ASCII)
        Assert-Equal $expected (Get-RiseFileSha256 -Path (Join-Path $workspace 'abc.txt')) 'bestand'
        Assert-True ($null -eq (Get-RiseFileSha256 -Path (Join-Path $workspace 'weg.txt'))) 'ontbrekend bestand'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Imageinfo: versie en build uit build-info.json, ongeldige waarden worden null' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $path = Join-Path $workspace 'build-info.json'
        [IO.File]::WriteAllText($path, ('{"schemaVersion":1,"imageVersion":"2026.12.1","windowsBuild":"26200.1000","commit":"' + ('0' * 40) + '","builtUtc":"2026-12-21T12:00:00Z"}'))
        $info = Get-RiseImageInfo -Path $path
        Assert-Equal '2026.12.1' $info.ImageVersion 'versie'
        Assert-Equal '26200.1000' $info.WindowsBuild 'build'
        [IO.File]::WriteAllText($path, '{"imageVersion":"kwaad <script>","windowsBuild":12}')
        $info = Get-RiseImageInfo -Path $path
        Assert-True ($null -eq $info.ImageVersion -and $null -eq $info.WindowsBuild) 'ongeldige waarden'
        [IO.File]::WriteAllText($path, '{"schemaVersion":1,"imageVersion":"","windowsBuild":"26100.1"}')
        $info = Get-RiseImageInfo -Path $path
        Assert-True ($null -eq $info.ImageVersion) 'een lege imageversie (de build kan hem leeg laten) is geen versie'
        Assert-Equal '26100.1' $info.WindowsBuild 'de build blijft'
        $info = Get-RiseImageInfo -Path (Join-Path $workspace 'weg.json')
        Assert-True ($null -eq $info.ImageVersion) 'ontbrekend bestand'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Profiel: geldige profielen (voorbeeld, een element, leeg, twee pakketten, met startpagina)' -Action {
    Assert-Equal 0 (Get-ProfileReasons $sampleProfileJson).Count 'voorbeeldprofiel'
    Assert-True ($sampleProfileJson -match '"startPage"') 'het voorbeeldprofiel heeft een startpagina'
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"een","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}').Count 'lijsten met een element'
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"leeg","packs":[],"apps":[],"sites":[]}').Count 'lege lijsten'
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"p2","packs":["rise-testapp","rise-matlab"],"apps":["rise-testapp","matlab"],"sites":["docs.example.nl"]}').Count 'twee pakketten'
    foreach ($startPage in 'https://exam.example.nl', 'https://exam.example.nl/', 'https://exam.example.nl/start?a=1&b=2#top', 'https://exam.example.nl:443/start') {
        $json = '{"schemaVersion":1,"profileId":"sp","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"' + $startPage + '"}'
        Assert-Equal 0 (Get-ProfileReasons $json).Count ('startpagina ' + $startPage)
    }
    Assert-Equal 0 (Get-ProfileReasons ('{"schemaVersion":1,"profileId":"sp","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/' + ('a' * 2000) + '"}')).Count 'een lang pad past nog (2048 tekens)'
}

Invoke-ImageTest -Name 'Profiel: vorm, schema en onbekende eigenschappen worden geweigerd' -Action {
    $cases = @(
        @('schemaVersion 2', '{"schemaVersion":2,"profileId":"x","packs":[],"apps":[],"sites":[]}', 'schema-version'),
        @('schemaVersion als tekst', '{"schemaVersion":"1","profileId":"x","packs":[],"apps":[],"sites":[]}', 'schema-version'),
        @('schemaVersion ontbreekt', '{"profileId":"x","packs":[],"apps":[],"sites":[]}', 'schema-version'),
        @('profileId met spatie', '{"schemaVersion":1,"profileId":"een twee","packs":[],"apps":[],"sites":[]}', 'profile-id'),
        @('profileId met regeleinde', '{"schemaVersion":1,"profileId":"ok\n","packs":[],"apps":[],"sites":[]}', 'profile-id'),
        @('profileId te lang', ('{"schemaVersion":1,"profileId":"' + ('a' * 64) + '","packs":[],"apps":[],"sites":[]}'), 'profile-id'),
        @('onbekende eigenschap', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"extra":1}', 'unknown-property'),
        @('argumenten', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"arguments":["-x"]}', 'argument-property'),
        @('commandLine', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"commandLine":"x"}', 'argument-property'),
        @('hoofdletter in de naam van een eigenschap', '{"schemaVersion":1,"profileId":"x","Packs":[],"apps":[],"sites":[]}', 'unknown-property'),
        @('pakketten ontbreken door die hoofdletter', '{"schemaVersion":1,"profileId":"x","Packs":[],"apps":[],"sites":[]}', 'packs-type'),
        @('packs is een tekst', '{"schemaVersion":1,"profileId":"x","packs":"rise-testapp","apps":[],"sites":[]}', 'packs-type'),
        @('packs is null', '{"schemaVersion":1,"profileId":"x","packs":null,"apps":[],"sites":[]}', 'packs-type'),
        @('pakketnaam met hoofdletters', '{"schemaVersion":1,"profileId":"x","packs":["Rise-TestApp"],"apps":[],"sites":[]}', 'pack-name'),
        @('dubbel pakket', '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp","rise-testapp"],"apps":[],"sites":[]}', 'pack-duplicate'),
        @('dubbele applicatie', '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp","rise-testapp"],"sites":[]}', 'app-duplicate'),
        @('dubbele website', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl","exam.example.nl"]}', 'site-duplicate'),
        @('applicatie als object met argumenten', '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":[{"id":"rise-testapp","args":["-x"]}],"sites":[]}', 'app-id'),
        @('website met jokerteken', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["*.example.nl"]}', 'site-name'),
        @('website met schema', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["https://exam.example.nl"]}', 'site-name'),
        @('website met hoofdletters', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["Exam.example.nl"]}', 'site-name'),
        @('website met pad', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl/pad"]}', 'site-name'),
        @('startpagina zonder https', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"http://exam.example.nl/"}', 'start-page'),
        @('startpagina is geen tekst', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":["https://exam.example.nl/"]}', 'start-page'),
        @('startpagina is null', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":null}', 'start-page'),
        @('startpagina is leeg', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":""}', 'start-page'),
        @('startpagina met hoofdletters in de host', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://Exam.example.nl/"}', 'start-page'),
        @('startpagina met een andere poort', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl:8443/"}', 'start-page'),
        @('startpagina met gebruikersnaam', ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl' + [char] 64 + 'example.nl/"}'), 'start-page'),
        @('startpagina met spatie', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/een pad"}', 'start-page'),
        @('startpagina met een vraagteken direct na de host', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl?a=1"}', 'start-page'),
        @('startpagina met jokerteken', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://*.example.nl/"}', 'start-page'),
        @('startpagina te lang', ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/' + ('a' * 2030) + '"}'), 'start-page'),
        @('startpagina buiten de websites van het profiel', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}', 'start-page-outside-sites'),
        @('startpagina zonder websites', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"startPage":"https://exam.example.nl/"}', 'start-page-outside-sites'),
        @('startpagina met een subdomein van een website', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://www.exam.example.nl/"}', 'start-page-outside-sites'),
        @('hoofdletter in de naam van startPage', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startpage":"https://exam.example.nl/"}', 'unknown-property'),
        @('profiel is geen object', '[]', 'profile-null')
    )
    foreach ($case in $cases) {
        $reasons = Get-ProfileReasons $case[1]
        Assert-True ($reasons -contains $case[2]) ('"' + $case[0] + '" geeft ' + $case[2] + ' (kreeg ' + ($reasons -join ',') + ')')
    }
    $many = '{"schemaVersion":1,"profileId":"x","packs":[' + ((1..21 | ForEach-Object { '"pack-a' + $_ + 'b"' }) -join ',') + '],"apps":[],"sites":[]}'
    Assert-True ((Get-ProfileReasons $many) -contains 'pack-count') 'meer dan 20 pakketten'
    Assert-True ((Get-ProfileReasons $null) -contains 'profile-null') 'geen profiel'
}

Invoke-ImageTest -Name 'Profiel: het profiel kan alleen versmallen (plafond)' -Action {
    $cases = @(
        @('pakket buiten het plafond', '{"schemaVersion":1,"profileId":"x","packs":["rise-ander"],"apps":[],"sites":[]}', 'pack-outside-ceiling'),
        @('applicatie buiten het plafond', '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["onbekend"],"sites":[]}', 'app-outside-ceiling'),
        @('applicatie van een pakket dat niet in het profiel staat', '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["matlab"],"sites":[]}', 'app-pack-missing'),
        @('website buiten het plafond', '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["elders.example.nl"]}', 'site-outside-ceiling')
    )
    foreach ($case in $cases) {
        $reasons = Get-ProfileReasons $case[1]
        Assert-True ($reasons -contains $case[2]) ('"' + $case[0] + '" geeft ' + $case[2] + ' (kreeg ' + ($reasons -join ',') + ')')
    }
    Assert-True ((Get-ProfileReasons $sampleProfileJson '{"schemaVersion":2,"packs":[],"sites":[]}') -contains 'ceiling-invalid') 'een ongeldig plafond maakt het profiel ongeldig'
    Assert-True ((Get-ProfileReasons $sampleProfileJson 'null') -contains 'ceiling-invalid') 'een ontbrekend plafond'
    $result = Test-RiseProfile -Profile ($sampleProfileJson | ConvertFrom-Json) -Ceiling ($ceilingJson | ConvertFrom-Json)
    Assert-True $result.Valid 'het voorbeeldprofiel is geldig'
    Assert-Equal 0 $result.Details.Count 'zonder details'
    $bad = Test-RiseProfile -Profile ('{"schemaVersion":1,"profileId":"x","packs":["rise-ander"],"apps":[],"sites":[]}' | ConvertFrom-Json) -Ceiling ($ceilingJson | ConvertFrom-Json)
    Assert-True (-not $bad.Valid) 'ongeldig'
    Assert-True ($bad.Details[0] -match 'rise-ander') 'de details noemen de waarde'
    foreach ($code in $bad.Reasons) { Assert-True ($code -match '^[a-z0-9-]{1,48}$') 'redenen zijn korte codes' }
}

Invoke-ImageTest -Name 'Profiel: accessibility zet hulpmiddelen voor toegankelijkheid aan, alleen binnen het plafond; utilman en sethc bestaan niet' -Action {
    $head = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":'
    $withOsk = '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["magnifier","osk"]}'
    $noAccessibility = '{"schemaVersion":1,"packs":[],"sites":[]}'
    $empty = '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":[]}'
    # Valide: standaard uit; aan binnen het plafond; uit mag altijd.
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}' $noAccessibility).Count 'zonder het veld: alles uit, ook zonder plafond voor toegankelijkheid'
    Assert-Equal 0 (Get-ProfileReasons ($head + '{"osk":true,"magnifier":true,"narrator":false}}') $withOsk).Count 'osk en magnifier aan binnen het plafond, narrator uit'
    Assert-Equal 0 (Get-ProfileReasons ($head + '{"osk":false,"narrator":false,"magnifier":false}}') $noAccessibility).Count 'alles uit mag zonder plafond voor toegankelijkheid'
    Assert-Equal 0 (Get-ProfileReasons ($head + '{}}') $noAccessibility).Count 'een leeg object'
    # Buiten het plafond: een profiel kan alleen versmallen.
    Assert-True ((Get-ProfileReasons ($head + '{"narrator":true}}') $withOsk) -contains 'accessibility-outside-ceiling') 'narrator staat niet in het plafond'
    Assert-True ((Get-ProfileReasons ($head + '{"osk":true}}') $noAccessibility) -contains 'accessibility-outside-ceiling') 'zonder plafond voor toegankelijkheid mag er niets aan'
    Assert-True ((Get-ProfileReasons ($head + '{"osk":true}}') $empty) -contains 'accessibility-outside-ceiling') 'een leeg plafond voor toegankelijkheid ook niet'
    # Vorm.
    foreach ($case in @(
            @('utilman', '{"utilman":true}', 'accessibility-unknown'),
            @('utilman uit', '{"utilman":false}', 'accessibility-unknown'),
            @('sethc', '{"sethc":true}', 'accessibility-unknown'),
            @('hoofdletters', '{"Osk":true}', 'accessibility-unknown'),
            @('een argument', '{"osk":true,"arguments":"x"}', 'accessibility-unknown'),
            @('tekst als waarde', '{"osk":"true"}', 'accessibility-value'),
            @('een getal als waarde', '{"osk":1}', 'accessibility-value'),
            @('null als waarde', '{"osk":null}', 'accessibility-value'),
            @('een lijst', '["osk"]', 'accessibility-type'),
            @('tekst', '"osk"', 'accessibility-type'),
            @('null', 'null', 'accessibility-type')
        )) {
        $reasons = Get-ProfileReasons ($head + $case[1] + '}') $withOsk
        Assert-True ($reasons -contains $case[2]) ('"' + $case[0] + '" geeft ' + $case[2] + ' (kreeg ' + ($reasons -join ',') + ')')
    }
    # Een plafond dat utilman of sethc noemt, is ongeldig; het profiel is dan ook ongeldig.
    foreach ($badCeiling in '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["utilman"]}', '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":["osk","osk"]}', '{"schemaVersion":1,"packs":[],"sites":[],"accessibility":"osk"}') {
        Assert-True (-not (Test-RiseCeiling -Ceiling ($badCeiling | ConvertFrom-Json)).Valid) ('weigert ' + $badCeiling)
        Assert-True ((Get-ProfileReasons ($head + '{"osk":false}}') $badCeiling) -contains 'ceiling-invalid') ('een profiel bij ' + $badCeiling)
    }
    foreach ($code in (Get-ProfileReasons ($head + '{"utilman":1,"narrator":true}}') $noAccessibility)) { Assert-True ($code -cmatch '^[a-z0-9-]{1,48}$') "geldige code: $code" }
    # Get-RiseProfileAccessibility: de id's met true, gesorteerd; een veld dat niet klopt telt niet. De functie geeft een lijst terug met een komma: eerst toewijzen, niet in @() zetten.
    $on = Get-RiseProfileAccessibility -Profile ($head + '{"osk":true,"narrator":false,"magnifier":true}}' | ConvertFrom-Json)
    Assert-Equal 'magnifier,osk' ($on -join ',') 'de id''s die aan staan, gesorteerd'
    $on = Get-RiseProfileAccessibility -Profile ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}' | ConvertFrom-Json)
    Assert-Equal 0 $on.Count 'zonder het veld: niets'
    $on = Get-RiseProfileAccessibility -Profile ($head + '{"utilman":true,"osk":"true"}}' | ConvertFrom-Json)
    Assert-Equal 0 $on.Count 'een onbekende naam of een waarde die geen boolean is, telt niet'
    $on = Get-RiseProfileAccessibility -Profile $null
    Assert-Equal 0 $on.Count 'geen profiel'
}

Invoke-ImageTest -Name 'Plafond: Test-RiseCeiling weigert wat niet klopt' -Action {
    Assert-True (Test-RiseCeiling -Ceiling ($ceilingJson | ConvertFrom-Json)).Valid 'geldig plafond'
    Assert-True (-not (Test-RiseCeiling -Ceiling $null).Valid) 'null'
    $cases = @(
        '{"schemaVersion":2,"packs":[],"sites":[]}',
        '{"schemaVersion":1,"packs":[],"sites":[],"extra":1}',
        '{"schemaVersion":1,"packs":"x","sites":[]}',
        '{"schemaVersion":1,"packs":[{"name":"rise-a1","apps":[]},{"name":"rise-a1","apps":[]}],"sites":[]}',
        '{"schemaVersion":1,"packs":[{"name":"rise-a1","apps":["Slecht"]}],"sites":[]}',
        '{"schemaVersion":1,"packs":[{"name":"rise-a1","apps":[],"extra":1}],"sites":[]}',
        '{"schemaVersion":1,"packs":[],"sites":["*.example.nl"]}',
        '{"schemaVersion":1,"packs":[]}'
    )
    foreach ($json in $cases) {
        Assert-True (-not (Test-RiseCeiling -Ceiling ($json | ConvertFrom-Json)).Valid) ('weigert ' + $json)
    }
}

Invoke-ImageTest -Name 'Pakket: Test-RisePack weigert onveilige beschrijvingen' -Action {
    $base = '{"schemaVersion":1,"name":"rise-testapp","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Test","arguments":["--examen"]}]}'
    Assert-True (Test-RisePack -Pack ($base | ConvertFrom-Json) -ExpectedName 'rise-testapp').Valid 'geldig pakket'
    $cases = @(
        @('map buiten Program Files', $base.Replace('C:\\Program Files\\RISE Testapp', 'C:\\Tools\\x'), 'pack-install-dir'),
        @('map met ..', $base.Replace('C:\\Program Files\\RISE Testapp', 'C:\\Program Files\\..\\Windows'), 'pack-install-dir'),
        @('absoluut pad als startbestand', $base.Replace('"testapp.exe"', '"C:\\Windows\\System32\\cmd.exe"'), 'pack-start-path'),
        @('startbestand met ..', $base.Replace('"testapp.exe"', '"..\\evil.exe"'), 'pack-start-path'),
        @('startbestand met ADS', $base.Replace('"testapp.exe"', '"testapp.exe:x"'), 'pack-start-path'),
        @('slecht id', $base.Replace('"rise-testapp","path"', '"Rise","path"'), 'pack-start-id'),
        @('argumenten zijn geen lijst', $base.Replace('["--examen"]', '"--examen"'), 'pack-start-args'),
        @('argument is geen tekst', $base.Replace('["--examen"]', '[1]'), 'pack-start-args'),
        @('geen startbestanden', $base.Replace('[{"id":"rise-testapp","path":"testapp.exe","displayName":"Test","arguments":["--examen"]}]', '[]'), 'pack-start-files'),
        @('schemaVersion 2', $base.Replace('"schemaVersion":1', '"schemaVersion":2'), 'pack-schema-version'),
        @('andere naam dan de map', $base.Replace('"name":"rise-testapp"', '"name":"rise-ander"'), 'pack-name-mismatch')
    )
    foreach ($case in $cases) {
        $reasons = @((Test-RisePack -Pack ($case[1] | ConvertFrom-Json) -ExpectedName 'rise-testapp').Reasons)
        Assert-True ($reasons -contains $case[2]) ('"' + $case[0] + '" geeft ' + $case[2] + ' (kreeg ' + ($reasons -join ',') + ')')
    }
}

Invoke-ImageTest -Name 'Pakket: Resolve-RiseProfileApps neemt pad en argumenten uit pack.json' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        [void] (New-RuntimeRoot -Path $workspace -WithProfile)
        Set-RiseRoot -Path $workspace
        $packPath = Join-Path $workspace 'packs\rise-testapp\pack.json'
        $pack = [IO.File]::ReadAllText($packPath).Replace('"arguments":[]', '"arguments":["--examen","C:\\Mijn Map\\x"]')
        [IO.File]::WriteAllText($packPath, $pack)
        $profileObject = Read-RiseJson -Path (Get-RisePath -Name ProfileFile)
        $ceiling = Read-RiseJson -Path (Get-RisePath -Name CeilingFile)
        $resolved = Resolve-RiseProfileApps -Profile $profileObject -Ceiling $ceiling
        Assert-True $resolved.Ok ('opgelost zonder fouten: ' + ($resolved.Errors -join ','))
        Assert-Equal 1 @($resolved.Apps).Count 'een applicatie'
        $app = @($resolved.Apps)[0]
        Assert-Equal 'rise-testapp' $app.id 'id'
        Assert-Equal 'rise-testapp' $app.pack 'pakket'
        Assert-Equal 'C:\Program Files\RISE Testapp\testapp.exe' $app.fullPath 'volledig pad'
        Assert-Equal 'testapp.exe' $app.path 'relatief pad zoals in pack.json'
        Assert-Equal 'C:\Program Files\RISE Testapp' $app.installDir 'installDir'
        Assert-Equal '--examen|C:\Mijn Map\x' ($app.arguments -join '|') 'vaste argumenten'

        [IO.File]::WriteAllText($packPath, $pack.Replace('"path":"testapp.exe"', '"path":"..\\evil.exe"'))
        $resolved = Resolve-RiseProfileApps -Profile $profileObject -Ceiling $ceiling
        Assert-True (-not $resolved.Ok) 'een pad met .. wordt geweigerd'
        Assert-True (@($resolved.Errors) -contains 'pack-invalid-pack-start-path') 'met de code van het pakket'

        Remove-Item -LiteralPath $packPath
        $resolved = Resolve-RiseProfileApps -Profile $profileObject -Ceiling $ceiling
        Assert-True (@($resolved.Errors) -contains 'pack-missing') 'een ontbrekend pakket'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Pakket: kindprocessen (Get-RisePackChildren) en de lijst voor AppLocker (Get-RiseAppLockerApps)' -Action {
    $installDir = 'C:\\Program Files\\RISE Testapp'
    $pack = {
        param([string] $Children)
        '{"schemaVersion":1,"name":"rise-testapp","installDir":"' + $installDir + '","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Test"}]' + $Children + '}' | ConvertFrom-Json
    }
    $none = Get-RisePackChildren -Pack (& $pack '')
    Assert-Equal 0 $none.Count 'zonder children'
    $kids = Get-RisePackChildren -Pack (& $pack ',"children":[{"path":"helper\\testhelper.exe","reason":"x"},{"path":"C:\\Program Files\\RISE Testapp\\bin\\tweede.COM","reason":"y"},{"path":"helper\\testhelper.exe","reason":"dubbel"},{"path":"lib\\iets.dll","reason":"geen programma"},{"path":"scripts\\x.cmd","reason":"geen programma"}]')
    Assert-Equal 'C:\Program Files\RISE Testapp\helper\testhelper.exe,C:\Program Files\RISE Testapp\bin\tweede.COM' ($kids -join ',') 'relatief en volledig pad, zonder dubbele en zonder wat geen .exe of .com is'
    Assert-Equal 0 (Get-RisePackChildren -Pack (& $pack ',"children":[]')).Count 'lege lijst'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":[{"path":"C:\\Windows\\System32\\cmd.exe","reason":"x"}]') } 'child-outside-install-dir' 'een kindproces buiten installDir'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":[{"path":"..\\buiten.exe","reason":"x"}]') } 'child-outside-install-dir' 'een kindproces dat met .. ontsnapt'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":[{"path":"C:\\Program Files\\RISE Testapp2\\x.exe","reason":"x"}]') } 'child-outside-install-dir' 'een map met dezelfde beginletters is een andere map'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":"x.exe"') } 'pack-children' 'children is geen lijst'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":[{"reden":"x"}]') } 'pack-children' 'een kindproces zonder pad'
    Assert-Throws { Get-RisePackChildren -Pack (& $pack ',"children":["x.exe"]') } 'pack-children' 'een kindproces dat geen object is'

    $workspace = New-RuntimeWorkspace
    try {
        [void] (New-RuntimeRoot -Path $workspace -WithProfile)
        Set-RiseRoot -Path $workspace
        $profileObject = Read-RiseJson -Path (Get-RisePath -Name ProfileFile)
        $ceiling = Read-RiseJson -Path (Get-RisePath -Name CeilingFile)
        $resolved = Resolve-RiseProfileApps -Profile $profileObject -Ceiling $ceiling
        $apps = Get-RiseAppLockerApps -Resolved $resolved
        Assert-Equal 'C:\Program Files\RISE Testapp\testapp.exe,C:\Program Files\RISE Testapp\helper\testhelper.exe' (@($apps | ForEach-Object { $_.Path }) -join ',') 'het startbestand en het kindproces, alleen met een pad'
        Assert-Equal 'Path' (@($apps[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de vorm die Get-RiseAppLockerXml verwacht'

        # Een pakket dat in het profiel staat maar waaruit geen applicatie komt, brengt zijn kindprocessen niet mee.
        $noApps = [pscustomobject]@{ Apps = @(); Packs = $resolved.Packs }
        Assert-Equal 0 (Get-RiseAppLockerApps -Resolved $noApps).Count 'zonder applicaties geen programma''s'

        $status = Get-RisePackStatus -Profile $profileObject -Ceiling $ceiling -PathTester { param($Path, $Type) $true }
        Assert-True (@($status)[0].Ok) 'alles aanwezig, ook het kindproces'
        $status = Get-RisePackStatus -Profile $profileObject -Ceiling $ceiling -PathTester { param($Path, $Type) $Path -notlike '*testhelper.exe' }
        Assert-True (-not @($status)[0].Ok) 'een kindproces dat ontbreekt maakt het pakket onvolledig'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Pakket: Get-RisePackStatus controleert het startbestand' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        [void] (New-RuntimeRoot -Path $workspace -WithProfile)
        Set-RiseRoot -Path $workspace
        $profileObject = Read-RiseJson -Path (Get-RisePath -Name ProfileFile)
        $ceiling = Read-RiseJson -Path (Get-RisePath -Name CeilingFile)
        $status = Get-RisePackStatus -Profile $profileObject -Ceiling $ceiling -PathTester { param($Path, $Type) $true }
        Assert-Equal 1 @($status).Count 'een pakket'
        Assert-True (@($status)[0].Ok) 'alles aanwezig'
        $status = Get-RisePackStatus -Profile $profileObject -Ceiling $ceiling -PathTester { param($Path, $Type) $Type -eq 'Container' }
        Assert-True (-not @($status)[0].Ok) 'startbestand ontbreekt'
        $status = Get-RisePackStatus -Profile $profileObject -Ceiling $ceiling -PathTester { param($Path, $Type) $false }
        Assert-True (-not @($status)[0].Ok) 'map ontbreekt'
        $none = Get-RisePackStatus -Profile $null -Ceiling $ceiling
        Assert-Equal 0 $none.Count 'zonder profiel geen status'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Edge: een platformapplicatie zonder pakket, met een vast pad en alleen als er websites zijn' -Action {
    $good = '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start"}'
    Assert-Equal 0 (Get-ProfileReasons $good).Count 'Edge zonder pakket'
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"met-pakket","packs":["rise-testapp"],"apps":["rise-testapp","edge"],"sites":["exam.example.nl"]}').Count 'Edge naast de applicatie van een pakket'

    # Het plafond mag geen pakketten hebben: een profiel met alleen websites en Edge past erin.
    $noPacks = '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}'
    Assert-True (Test-RiseCeiling -Ceiling ($noPacks | ConvertFrom-Json)).Valid 'een plafond met lege packs is geldig'
    Assert-Equal 0 (Get-ProfileReasons $good $noPacks).Count 'een profiel met Edge past in een plafond zonder pakketten'

    Assert-True ((Get-ProfileReasons $good '{"schemaVersion":1,"packs":[],"sites":[]}') -contains 'app-outside-ceiling') 'het plafond heeft geen websites: Edge mag niet'
    Assert-True ((Get-ProfileReasons '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":[]}') -contains 'edge-without-sites') 'Edge zonder websites in het profiel'
    Assert-True ((Get-ProfileReasons '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge","edge"],"sites":["exam.example.nl"]}') -contains 'app-duplicate') 'Edge twee keer'
    Assert-True ((Get-ProfileReasons '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["Edge"],"sites":["exam.example.nl"]}') -contains 'app-id') 'hoofdletters in het id'
    Assert-True ((Get-ProfileReasons '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["msedge"],"sites":["exam.example.nl"]}') -contains 'app-outside-ceiling') 'een ander id is geen platformapplicatie'
    Assert-Equal 0 (Get-ProfileReasons '{"schemaVersion":1,"profileId":"zonder","packs":[],"apps":[],"sites":["exam.example.nl"]}').Count 'websites zonder Edge blijven geldig: ze doen dan niets, want de student kan Edge niet starten'

    $reserved = '{"schemaVersion":1,"packs":[{"name":"rise-x1","apps":["edge"]}],"sites":["exam.example.nl"]}'
    Assert-True ((Test-RiseCeiling -Ceiling ($reserved | ConvertFrom-Json)).Reasons -contains 'ceiling-app-reserved') 'een pakket mag het id edge niet gebruiken (plafond)'
    $base = '{"schemaVersion":1,"name":"rise-testapp","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"edge","path":"testapp.exe","displayName":"Test"}]}'
    Assert-True ((Test-RisePack -Pack ($base | ConvertFrom-Json) -ExpectedName 'rise-testapp').Reasons -contains 'pack-start-id-reserved') 'een pakket mag het id edge niet gebruiken (startbestand)'

    Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' (Get-RisePlatformApp -Id 'edge').Path 'het vaste pad van Edge'
    Assert-True ($null -eq (Get-RisePlatformApp -Id 'rise-testapp') -and $null -eq (Get-RisePlatformApp -Id $null) -and $null -eq (Get-RisePlatformApp -Id 'EDGE')) 'alleen het id edge, in kleine letters'

    $workspace = New-RuntimeWorkspace
    try {
        [void] (New-RuntimeRoot -Path $workspace -WithProfile)
        Set-RiseRoot -Path $workspace
        $ceiling = $ceilingJson | ConvertFrom-Json
        $edgeOnly = $good | ConvertFrom-Json
        $resolved = Resolve-RiseProfileApps -Profile $edgeOnly -Ceiling $ceiling
        Assert-True $resolved.Ok ('opgelost zonder pakket: ' + ($resolved.Errors -join ','))
        $app = @($resolved.Apps)[0]
        Assert-Equal 'edge|C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe|Microsoft Edge||True' ($app.id + '|' + $app.fullPath + '|' + $app.displayName + '|' + ($app.arguments -join ',') + '|' + $app.platform) 'het vaste pad, de naam en geen argumenten'
        Assert-Equal 0 $app.arguments.Count 'Edge krijgt nooit argumenten'
        $lockerApps = Get-RiseAppLockerApps -Resolved $resolved
        Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' (@($lockerApps | ForEach-Object { $_.Path }) -join ',') 'alleen het pad van Edge voor AppLocker, zonder kindprocessen'

        $both = '{"schemaVersion":1,"profileId":"beide","packs":["rise-testapp"],"apps":["edge","rise-testapp"],"sites":["exam.example.nl"]}' | ConvertFrom-Json
        $resolved = Resolve-RiseProfileApps -Profile $both -Ceiling $ceiling
        Assert-True $resolved.Ok ('opgelost met pakket: ' + ($resolved.Errors -join ','))
        $lockerApps = Get-RiseAppLockerApps -Resolved $resolved
        Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe,C:\Program Files\RISE Testapp\testapp.exe,C:\Program Files\RISE Testapp\helper\testhelper.exe' (@($lockerApps | ForEach-Object { $_.Path }) -join ',') 'Edge, het startbestand en het kindproces'

        $status = Get-RisePlatformAppStatus -Profile $edgeOnly -PathTester { param($Path, $Type) $Path -like '*msedge.exe' }
        Assert-Equal 'edge|True' (@($status)[0].Name + '|' + @($status)[0].Ok) 'Edge staat er'
        $status = Get-RisePlatformAppStatus -Profile $edgeOnly -PathTester { param($Path, $Type) $false }
        Assert-True (-not @($status)[0].Ok) 'Edge ontbreekt'
        $none = Get-RisePlatformAppStatus -Profile ($sampleProfileJson | ConvertFrom-Json)
        Assert-Equal 0 $none.Count 'zonder platformapplicatie geen status'
        Assert-Equal 0 (Get-RisePlatformAppStatus -Profile $null).Count 'zonder profiel geen status'
        $packStatus = Get-RisePackStatus -Profile $edgeOnly -Ceiling $ceiling -PathTester { param($Path, $Type) $true }
        Assert-Equal 0 @($packStatus).Count 'een profiel zonder pakketten heeft geen pakketstatus'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Metadata: het verzoek heeft de header Metadata: true, geen proxy en de vaste URL' -Action {
    $request = New-RiseMetadataRequest -Uri 'http://169.254.169.254/metadata/instance/compute/userData?api-version=2021-01-01&format=text' -TimeoutSeconds 7
    Assert-Equal 'true' $request.Headers['Metadata'] 'header Metadata'
    Assert-Equal 'GET' $request.Method 'methode'
    Assert-True ($null -eq $request.Proxy) 'geen proxy'
    Assert-Equal 7000 $request.Timeout 'time-out'
    Assert-True ($request.RequestUri.AbsoluteUri -match '/metadata/instance/compute/userData\?api-version=2021-01-01&format=text$') 'URL'
}

Invoke-ImageTest -Name 'Metadata: Get-RiseProfileFromMetadata leest base64 en UTF-8 JSON' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $sleeps = New-Object System.Collections.Generic.List[int]
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = (ConvertTo-UserData $sampleProfileJson) + "`n" })
    $profileObject = Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep { param($Seconds) [void] $sleeps.Add($Seconds) }.GetNewClosure()
    Assert-Equal 'exam-sample' $profileObject.profileId 'profiel gelezen'
    Assert-Equal 1 $calls.Count 'een verzoek'
    Assert-True ($calls[0] -match 'userData\?api-version=2021-01-01&format=text\|5$') 'URL en time-out aan de fetcher'
    Assert-Equal 0 $sleeps.Count 'geen wachttijd'
    $bom = [Convert]::ToBase64String(([Text.Encoding]::UTF8.GetPreamble() + [Text.Encoding]::UTF8.GetBytes($sampleProfileJson)))
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = $bom })
    Assert-Equal 'exam-sample' (Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep { param($Seconds) }).profileId 'BOM wordt genegeerd'
}

Invoke-ImageTest -Name 'Metadata: ontbrekend profiel geeft $null, na een paar pogingen' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $sleeps = New-Object System.Collections.Generic.List[int]
    $sleep = { param($Seconds) [void] $sleeps.Add($Seconds) }.GetNewClosure()
    $notFound = [pscustomobject]@{ Status = 404; Body = '' }
    $fetcher = New-FakeFetcher -Calls $calls -Responses @($notFound, $notFound, $notFound, $notFound)
    Assert-True ($null -eq (Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep -DelaySeconds 3)) '404 geeft $null'
    Assert-Equal 3 $calls.Count 'drie pogingen bij 404'
    Assert-Equal 2 $sleeps.Count 'tussen de pogingen wachten'
    Assert-Equal 3 $sleeps[0] 'wachttijd'

    $calls.Clear()
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = '' })
    Assert-True ($null -eq (Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep)) 'een leeg antwoord geeft $null'
    Assert-Equal 1 $calls.Count 'leeg is meteen duidelijk'
}

Invoke-ImageTest -Name 'Metadata: tijdelijke fouten worden begrensd herhaald' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $sleeps = New-Object System.Collections.Generic.List[int]
    $sleep = { param($Seconds) [void] $sleeps.Add($Seconds) }.GetNewClosure()
    $body = ConvertTo-UserData $sampleProfileJson
    $throwing = { throw 'time-out' }
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 429; Body = '' }, [pscustomobject]@{ Status = 500; Body = '' }, [pscustomobject]@{ Status = 410; Body = '' }, $throwing, [pscustomobject]@{ Status = 200; Body = $body })
    $profileObject = Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep -MaxAttempts 8
    Assert-Equal 'exam-sample' $profileObject.profileId 'na vier tijdelijke fouten lukt het'
    Assert-Equal 5 $calls.Count 'vijf pogingen'
    Assert-Equal 4 $sleeps.Count 'vier keer gewacht'

    $calls.Clear()
    $sleeps.Clear()
    $fetcher = New-FakeFetcher -Calls $calls -Responses @($throwing, $throwing, $throwing)
    Assert-True ($null -eq (Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep -MaxAttempts 3)) 'altijd een fout: $null'
    Assert-Equal 3 $calls.Count 'hoogstens het opgegeven aantal pogingen'
    Assert-Equal 2 $sleeps.Count 'na de laatste poging niet meer wachten'
}

Invoke-ImageTest -Name 'Metadata: een profiel dat er is maar niet te lezen is, geeft een korte code' -Action {
    $sleep = { param($Seconds) }
    $calls = New-Object System.Collections.Generic.List[string]
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 400; Body = '' })
    Assert-Throws { Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep } '^metadata-status-400$' 'status 400'
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = 'dit is geen base64 !!' })
    Assert-Throws { Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep } '^profile-not-base64$' 'geen base64'
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = (ConvertTo-UserData 'dit is geen json') })
    Assert-Throws { Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep } '^profile-not-json$' 'geen JSON'
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = ([Convert]::ToBase64String((New-Object byte[] 70000))) })
    Assert-Throws { Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep } '^profile-too-large$' 'te groot'
    $fetcher = New-FakeFetcher -Calls $calls -Responses @([pscustomobject]@{ Status = 200; Body = ([Convert]::ToBase64String([byte[]] (0xC3, 0x28))) })
    Assert-Throws { Get-RiseProfileFromMetadata -Fetcher $fetcher -Sleep $sleep } '^profile-not-utf8$' 'geen UTF-8'
}

Write-TestSummary
