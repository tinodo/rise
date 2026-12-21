Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1 en (via Test-SettingsHosts.ps1) in PowerShell 7.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

function Write-JsonFile {
    param([string] $Directory, [string] $Name, [string] $Json, [switch] $Bom)
    $encoding = New-Object System.Text.UTF8Encoding([bool] $Bom)
    [System.IO.File]::WriteAllText((Join-Path $Directory $Name), $Json, $encoding)
}

$fileA = @'
{ "schemaVersion": 1, "settings": [
  { "scope": "machine", "key": "SOFTWARE\\A", "name": "X", "type": "DWord", "value": 1, "note": "eerste" },
  { "scope": "nonadmin", "key": "Software\\B", "name": "Y", "type": "String", "value": "tekst" } ] }
'@
$fileB = @'
{ "schemaVersion": 1, "settings": [
  { "scope": "machine", "key": "SOFTWARE\\A", "name": "Z", "type": "MultiString", "value": ["een"], "note": "lijst van een" } ] }
'@

Invoke-ImageTest -Name 'Loader: bestanden worden samengevoegd, de bron staat erbij en andere bestanden tellen niet mee' -Action {
    $workspace = New-TestWorkspace
    try {
        Write-JsonFile $workspace 'b.json' $fileB
        Write-JsonFile $workspace 'a.json' $fileA
        [System.IO.File]::WriteAllText((Join-Path $workspace 'README.md'), 'geen json', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $workspace 'x.json.bak'), '{ongeldig', (New-Object System.Text.UTF8Encoding($false)))
        $settings = @(Get-RiseRegistrySettings -Directory $workspace)
        Assert-Equal 3 $settings.Count 'drie instellingen'
        Assert-Equal 'a.json,a.json,b.json' (($settings | ForEach-Object { $_.source }) -join ',') 'volgorde op bestandsnaam en bron'
        Assert-Equal 'X,Y,Z' (($settings | ForEach-Object { $_.name }) -join ',') 'volgorde van de instellingen'
        Assert-True ($null -eq $settings[1].note) 'zonder note is note leeg'
        Assert-Equal 'eerste' $settings[0].note 'note blijft'
        Assert-True ($settings[0].value -is [int64]) 'een DWord is een int64'
        Assert-True ($settings[2].value -is [System.Array] -and @($settings[2].value).Count -eq 1) 'een lijst met een tekst blijft een lijst'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Loader: dezelfde waarde in twee bestanden is geen conflict; een andere waarde geeft een fout met beide bestanden' -Action {
    $workspace = New-TestWorkspace
    try {
        Write-JsonFile $workspace 'a.json' $fileA
        Write-JsonFile $workspace 'b.json' $fileA.Replace('"tekst"', '"tekst"')
        Assert-Equal 2 @(Get-RiseRegistrySettings -Directory $workspace).Count 'dezelfde waarde wordt een instelling'
        Write-JsonFile $workspace 'b.json' $fileA.Replace('"value": 1', '"value": 2')
        Assert-Throws -Action { Get-RiseRegistrySettings -Directory $workspace } -Pattern 'Conflict.*a\.json.*b\.json' -Message 'conflict met beide bestanden'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Loader: ongeldige bestanden worden geweigerd' -Action {
    $workspace = New-TestWorkspace
    try {
        $one = '{ "scope": "machine", "key": "A", "name": "B", "type": "DWord", "value": 1 }'
        $cases = @(
            @{ n = 'ongeldige JSON'; j = '{ "schemaVersion": 1, '; p = 'Ongeldige JSON' },
            @{ n = 'bovenste laag is een lijst'; j = '[ 1, 2 ]'; p = 'object' },
            @{ n = 'onbekende eigenschap bovenin'; j = '{ "schemaVersion": 1, "settings": [], "extra": 1 }'; p = 'onbekende eigenschap' },
            @{ n = 'schemaVersion 2'; j = '{ "schemaVersion": 2, "settings": [] }'; p = 'schemaVersion' },
            @{ n = 'schemaVersion als tekst'; j = '{ "schemaVersion": "1", "settings": [] }'; p = 'schemaVersion' },
            @{ n = 'settings ontbreekt'; j = '{ "schemaVersion": 1 }'; p = "'settings' ontbreekt" },
            @{ n = 'settings is geen lijst'; j = '{ "schemaVersion": 1, "settings": {} }'; p = 'lijst' },
            @{ n = 'onbekende eigenschap in een instelling'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"value": 1', '"value": 1, "extra": true') + ' ] }'); p = 'onbekende eigenschap' },
            @{ n = 'note te lang'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"value": 1', '"value": 1, "note": "' + ('x' * 301) + '"') + ' ] }'); p = '300' },
            @{ n = 'note is geen tekst'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"value": 1', '"value": 1, "note": 5') + ' ] }'); p = 'tekenreeks' },
            @{ n = 'DWord als tekst'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"value": 1', '"value": "1"') + ' ] }'); p = 'geheel getal' },
            @{ n = 'DWord als lijst'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"value": 1', '"value": [1]') + ' ] }'); p = 'geheel getal' },
            @{ n = 'scope onbekend'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('machine', 'user') + ' ] }'); p = 'scope' },
            @{ n = 'key met hive'; j = ('{ "schemaVersion": 1, "settings": [ ' + $one.Replace('"A"', '"HKLM\\A"') + ' ] }'); p = 'hive' }
        )
        foreach ($case in $cases) {
            Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
            Write-JsonFile $workspace 'x.json' $case.j
            Assert-Throws -Action { Get-RiseRegistrySettings -Directory $workspace } -Pattern $case.p -Message $case.n
        }
        Assert-Throws -Action { Get-RiseRegistrySettings -Directory (Join-Path $workspace 'bestaat-niet') } -Pattern 'niet gevonden' -Message 'map bestaat niet'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Loader: UTF-8 met en zonder BOM blijft heel, ook in Windows PowerShell 5.1' -Action {
    $workspace = New-TestWorkspace
    try {
        $accent = [string] [char] 0x00E9
        $json = '{ "schemaVersion": 1, "settings": [ { "scope": "machine", "key": "A", "name": "B", "type": "String", "value": "caf' + $accent + '", "note": "offici' + $accent + 'le" } ] }'
        foreach ($bom in $false, $true) {
            Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
            if ($bom) { Write-JsonFile $workspace 'x.json' $json -Bom } else { Write-JsonFile $workspace 'x.json' $json }
            $setting = @(Get-RiseRegistrySettings -Directory $workspace)[0]
            Assert-Equal ('caf' + $accent) $setting.value "waarde (BOM: $bom)"
            Assert-Equal ('offici' + $accent + 'le') $setting.note "note (BOM: $bom)"
        }
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Loader: een lege map, een relatief pad en grote getallen' -Action {
    $workspace = New-TestWorkspace
    Push-Location -LiteralPath $workspace
    try {
        New-Item -ItemType Directory -Path (Join-Path $workspace 'leeg') | Out-Null
        Assert-Equal 0 @(Get-RiseRegistrySettings -Directory '.\leeg').Count 'lege map'
        New-Item -ItemType Directory -Path (Join-Path $workspace 'data') | Out-Null
        $json = '{ "schemaVersion": 1, "settings": [ ' +
        '{ "scope": "machine", "key": "A", "name": "D", "type": "DWord", "value": 4294967295 }, ' +
        '{ "scope": "machine", "key": "A", "name": "Q", "type": "QWord", "value": 18446744073709551615 }, ' +
        '{ "scope": "machine", "key": "A", "name": "M", "type": "MultiString", "value": [] } ] }'
        Write-JsonFile (Join-Path $workspace 'data') 'x.json' $json
        $settings = @(Get-RiseRegistrySettings -Directory '.\data')
        Assert-Equal 3 $settings.Count 'relatief pad'
        Assert-Equal '4294967295' ([string] $settings[0].value) 'grootste DWord'
        Assert-Equal '18446744073709551615' ([string] $settings[1].value) 'grootste QWord'
        Assert-Equal 0 @($settings[2].value).Count 'lege lijst'
    }
    finally {
        Pop-Location
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Edge: exacte hosts met voorloop-punt, alles geblokkeerd, gesorteerd en zonder dubbelen' -Action {
    $settings = @(Get-RiseEdgeRegistrySettings -Sites @('b.example.nl', 'A.Example.nl', 'a.example.nl') -StartPage 'https://a.example.nl/start?x=1')
    $base = 'SOFTWARE\Policies\Microsoft\Edge'
    $byName = @{}
    foreach ($s in $settings) {
        Assert-Equal 'machine' $s.scope 'Edge-beleid is machineniveau'
        $byName[($s.key + '|' + $s.name)] = $s
    }
    Assert-Equal '*' $byName["$base\URLBlocklist|1"].value 'blokkeer alles'
    Assert-Equal 'https://.a.example.nl' $byName["$base\URLAllowlist|1"].value 'eerste host'
    Assert-Equal 'https://.b.example.nl' $byName["$base\URLAllowlist|2"].value 'tweede host'
    Assert-True (-not $byName.ContainsKey("$base\URLAllowlist|3")) 'geen derde regel: dubbelen en hoofdletters vallen weg'
    Assert-Equal 'https://a.example.nl/start?x=1' $byName["$base|HomepageLocation"].value 'startpagina'
    Assert-Equal 'https://a.example.nl/start?x=1' $byName["$base|NewTabPageLocation"].value 'nieuw tabblad'
    Assert-Equal 'https://a.example.nl/start?x=1' $byName["$base\RestoreOnStartupURLs|1"].value 'URL bij het starten'
    Assert-Equal '4' ([string] $byName["$base|RestoreOnStartup"].value) 'RestoreOnStartup 4 = lijst met URL''s'
    Assert-Equal 'DWord' $byName["$base|HomepageIsNewTabPage"].type 'boolean is een DWORD'
    Assert-Equal 'String' $byName["$base\URLAllowlist|1"].type 'lijstwaarden zijn String'
    foreach ($s in $settings) { Assert-True (-not [string]::IsNullOrWhiteSpace($s.note)) "note bij $($s.name)" }

    $reversed = @(Get-RiseEdgeRegistrySettings -Sites @('a.example.nl', 'b.example.nl') -StartPage 'https://a.example.nl/start?x=1')
    $left = ConvertTo-RiseRegistryPolBytes -Settings $settings -Scope machine
    $right = ConvertTo-RiseRegistryPolBytes -Settings $reversed -Scope machine
    Assert-Equal ([System.BitConverter]::ToString($left)) ([System.BitConverter]::ToString($right)) 'andere volgorde, dezelfde bytes'
    $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes $left)
    Assert-Equal 8 $read.Count 'alle Edge-regels komen in Registry.pol'
}

Invoke-ImageTest -Name 'Edge: zonder sites of zonder startpagina' -Action {
    foreach ($sites in @(), $null) {
        $settings = @(Get-RiseEdgeRegistrySettings -Sites $sites)
        Assert-Equal 1 $settings.Count 'alleen de blokkade'
        Assert-Equal 'SOFTWARE\Policies\Microsoft\Edge\URLBlocklist' $settings[0].key 'de blokkade'
    }
    $without = @(Get-RiseEdgeRegistrySettings -Sites @('a.example.nl'))
    Assert-Equal 2 $without.Count 'blokkade en een host, geen startpagina'
    Assert-Equal 2 @(Get-RiseEdgeRegistrySettings -Sites @('a.example.nl') -StartPage '').Count 'een lege startpagina telt als geen'
}

Invoke-ImageTest -Name 'Edge: een jokerteken, schema, pad, poort, spatie of IP-adres als site wordt geweigerd' -Action {
    $bad = @(
        '*.example.nl', 'https://exam.example.nl', 'exam.example.nl/pad', 'exam.example.nl:8443', 'exam example.nl',
        '10.0.0.1', '1.2.3', '', '.example.nl', 'example..nl', '-a.example.nl', 'a-.example.nl', 'example.nl.',
        ('ex' + [char] 64 + 'mple.nl'), ("exam.example.nl" + "`n"), ('a' * 64 + '.nl'), (('a' * 60 + '.') * 5 + 'nl'),
        ('m' + [char] 0x00FC + 'nchen.example.nl'), 'exam.example.nl?x=1', 'exam.example.nl#top', '%41.example.nl'
    )
    foreach ($site in $bad) {
        Assert-Throws -Action { Get-RiseEdgeRegistrySettings -Sites @($site) } -Pattern 'Site|site' -Message "site '$site'"
    }
}

Invoke-ImageTest -Name 'Edge: een ongeldige startpagina wordt geweigerd' -Action {
    $sites = @('a.example.nl')
    $cases = @(
        @{ u = 'http://a.example.nl/'; p = 'https' },
        @{ u = 'ftp://a.example.nl/'; p = 'https' },
        @{ u = 'a.example.nl'; p = 'geldige URL' },
        @{ u = ('https://student' + [char] 64 + 'a.example.nl/'); p = 'gebruikersnaam' },
        @{ u = 'https://a.example.nl:8443/'; p = 'standaardpoort' },
        @{ u = 'https://b.example.nl/'; p = 'staat niet in de lijst' },
        @{ u = 'https://10.0.0.1/'; p = 'hostnaam' },
        @{ u = 'https://a.example.nl/met spatie'; p = 'spaties' },
        @{ u = ('https://a.example.nl/' + ('x' * 2100)); p = '2048' }
    )
    foreach ($case in $cases) {
        Assert-Throws -Action { Get-RiseEdgeRegistrySettings -Sites $sites -StartPage $case.u } -Pattern $case.p -Message $case.u
    }
    Assert-Throws -Action { Get-RiseEdgeRegistrySettings -Sites @() -StartPage 'https://a.example.nl/' } -Pattern 'staat niet in de lijst' -Message 'startpagina zonder sites'
    $many = 1..1001 | ForEach-Object { "h$_.example.nl" }
    Assert-Throws -Action { Get-RiseEdgeRegistrySettings -Sites $many } -Pattern '1000' -Message 'meer dan 1000 sites'
}

Write-TestSummary
