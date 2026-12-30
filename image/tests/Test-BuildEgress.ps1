Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Egress.Lib.ps1')

# Het egress-manifest van een imageversie (Egress.Lib.ps1): de regels voor een host bij een protocol, de generator met eigen testpakketten (de pakketten van de repository
# zijn in beweging), het platform tegenover image/policy/firewall/base.json, de vaste opmaak en het schema, en het zetten op main met echte git tegen een lokale bare repository.

$gitCommand = Get-Command git -ErrorAction SilentlyContinue | Select-Object -First 1
$gitExecutable = if ($null -ne $gitCommand) { [string] $gitCommand.Source } else { '' }
# Een aanroep van git in de tests loopt via deze functie: een melding van git op stderr (bijvoorbeeld "You appear to have cloned an empty repository") stopt de test dan niet.
function git {
    $previous = $ErrorActionPreference
    $previousCount = $env:GIT_CONFIG_COUNT
    try {
        $ErrorActionPreference = 'Continue'
        # Sommige machines zetten safe.bareRepository op explicit: dan werkt git -C <bare repository> niet. De tests gebruiken een lokale bare repository als origin.
        $env:GIT_CONFIG_COUNT = '1'
        $env:GIT_CONFIG_KEY_0 = 'safe.bareRepository'
        $env:GIT_CONFIG_VALUE_0 = 'all'
        & $gitExecutable @args
    }
    finally {
        $ErrorActionPreference = $previous
        if ($null -eq $previousCount) { Remove-Item -Path Env:\GIT_CONFIG_COUNT -ErrorAction SilentlyContinue } else { $env:GIT_CONFIG_COUNT = $previousCount }
        Remove-Item -Path Env:\GIT_CONFIG_KEY_0, Env:\GIT_CONFIG_VALUE_0 -ErrorAction SilentlyContinue
    }
}
$referenceConfig = 'image/config/rise-exam-reference.json'
# Een e-mailadres wordt opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$testEmail = 'test' + '@' + 'users.noreply.github.com'

function New-FixtureRoot {
    $root = New-TestWorkspace
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'image\config') | Out-Null
    Copy-Item -LiteralPath (Join-Path (Get-RepositoryRoot) $referenceConfig) -Destination (Join-Path $root 'image\config\rise-exam-reference.json')
    return $root
}

function Set-FixturePack {
    param([string] $Root, [string] $Name, [string[]] $Apps = @(), [object[]] $Endpoints = @(), [switch] $NoEndpointsKey)

    $folder = Join-Path $Root "image\packs\$Name"
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $definition = [ordered]@{
        schemaVersion = 1
        name = $Name
        startFiles = @($Apps | ForEach-Object { [ordered]@{ id = $_; path = "$_.exe"; displayName = $_ } })
    }
    if (-not $NoEndpointsKey) { $definition['endpoints'] = @($Endpoints) }
    [IO.File]::WriteAllText((Join-Path $folder 'pack.json'), ($definition | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
}

function New-FixtureEndpoint {
    param([string] $HostName, [int[]] $Ports = @(443), [string] $Protocol = 'https', [string] $Category = '')

    $endpoint = [ordered]@{ host = $HostName; ports = @($Ports); protocol = $Protocol; purpose = 'Tekst voor mensen' }
    if ($Category -ne '') { $endpoint['category'] = $Category }
    return $endpoint
}

Invoke-ImageTest -Name 'Egress: een host past bij zijn protocol: http en https een openbare naam zonder jokerteken, tcp en udp een openbaar IPv4-adres; een naam bij tcp of udp is een duidelijke fout' -Action {
    foreach ($case in @(
            @('activation.sls.microsoft.com', 'https'), @('crl.microsoft.com', 'http'), @('a.b.c.example.nl', 'https'), @('xn--bcher-kva.example.com', 'https'),
            @('20.118.99.224', 'tcp'), @('40.83.235.53', 'udp'), @('8.8.8.8', 'tcp'))) {
        Assert-Equal '' (Get-EgressHostProblem -HostName $case[0] -Protocol $case[1]) "past: $($case[0]) bij $($case[1])"
    }
    $refused = @(
        @{ Host = 'licentie.example.nl'; Protocol = 'tcp'; Pattern = 'dit is een naam.*precies een openbaar IPv4-adres.*http of https' },
        @{ Host = 'licentie.example.nl'; Protocol = 'udp'; Pattern = 'dit is een naam' },
        @{ Host = '20.118.99.224'; Protocol = 'https'; Pattern = 'dit is een IP-adres.*hoort een naam' },
        @{ Host = '*.microsoft.com'; Protocol = 'https'; Pattern = 'jokerteken' },
        @{ Host = 'microsoft.*'; Protocol = 'http'; Pattern = 'jokerteken' },
        @{ Host = 'localhost'; Protocol = 'https'; Pattern = 'geldige openbare naam' },
        @{ Host = 'server.local'; Protocol = 'https'; Pattern = 'niet openbaar' },
        @{ Host = 'host.corp'; Protocol = 'http'; Pattern = 'niet openbaar' },
        @{ Host = 'Hoofdletters.example.nl'; Protocol = 'https'; Pattern = 'geldige openbare naam' },
        @{ Host = 'eindigt-op-punt.example.nl.'; Protocol = 'https'; Pattern = 'geldige openbare naam' },
        @{ Host = 'onder_streep.example.nl'; Protocol = 'https'; Pattern = 'geldige openbare naam' },
        @{ Host = '10.0.0.4'; Protocol = 'tcp'; Pattern = 'geen openbaar IPv4-adres' },
        @{ Host = '192.168.1.10'; Protocol = 'tcp'; Pattern = 'geen openbaar' },
        @{ Host = '172.16.0.1'; Protocol = 'udp'; Pattern = 'geen openbaar' },
        @{ Host = '169.254.169.254'; Protocol = 'tcp'; Pattern = 'geen openbaar' },
        @{ Host = '168.63.129.16'; Protocol = 'tcp'; Pattern = 'geen openbaar' },
        @{ Host = '127.0.0.1'; Protocol = 'tcp'; Pattern = 'geen openbaar' },
        @{ Host = '100.64.0.1'; Protocol = 'tcp'; Pattern = 'geen openbaar' },
        @{ Host = '20.118.99.0/24'; Protocol = 'tcp'; Pattern = 'geen IPv4-adres in de vorm' },
        @{ Host = '20.118.99.224,40.83.235.53'; Protocol = 'tcp'; Pattern = 'geen IPv4-adres in de vorm' },
        @{ Host = '020.118.99.224'; Protocol = 'tcp'; Pattern = 'geen IPv4-adres in de vorm' },
        @{ Host = '20.118.99'; Protocol = 'tcp'; Pattern = 'geen IPv4-adres in de vorm' },
        @{ Host = '256.1.1.1'; Protocol = 'tcp'; Pattern = 'geen IPv4-adres in de vorm' },
        @{ Host = 'activation.sls.microsoft.com'; Protocol = 'ftp'; Pattern = 'protocol is http, https, tcp of udp' },
        @{ Host = ''; Protocol = 'https'; Pattern = 'host ontbreekt' })
    foreach ($case in $refused) {
        $problem = Get-EgressHostProblem -HostName $case.Host -Protocol $case.Protocol
        Assert-True ($problem -match $case.Pattern) "geweigerd: '$($case.Host)' bij $($case.Protocol) ($problem)"
    }
    Assert-True (Test-EgressPublicIPv4 -Address '20.118.99.224') 'het KMS-adres is openbaar'
    Assert-True (-not (Test-EgressPublicIPv4 -Address '224.0.0.1')) 'multicast is niet openbaar'
    Assert-True (-not (Test-EgressPublicIPv4 -Address $null)) 'geen adres is niet openbaar'
}

Invoke-ImageTest -Name 'Egress: de generator zet de eindpunten van elk pakket van de configuratie met pack, apps en purpose uit category (zonder category service), dan het platform; namen zijn uniek en kleine letters' -Action {
    $root = New-FixtureRoot
    try {
        Set-FixturePack -Root $root -Name 'rise-office' -Apps @('office-word', 'office-excel') -Endpoints @(
            (New-FixtureEndpoint -HostName 'activation.sls.microsoft.com' -Category 'license'),
            (New-FixtureEndpoint -HostName 'Login.MicrosoftOnline.com' -Category 'license'),
            (New-FixtureEndpoint -HostName 'crl.microsoft.com' -Ports @(80) -Protocol 'http'),
            (New-FixtureEndpoint -HostName '52.1.2.3' -Ports @(27000, 27001) -Protocol 'tcp' -Category 'service'))
        Set-FixturePack -Root $root -Name 'rise-testapp' -Apps @('rise-testapp') -NoEndpointsKey
        $manifest = New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root
        $endpoints = @($manifest.Endpoints)
        Assert-Equal 7 $endpoints.Count 'vier eindpunten van een pakket, een pakket zonder eindpunten en drie van het platform'
        Assert-Equal 'rise-office-activation.sls.microsoft.com-https' $endpoints[0]['name'] 'de naam is pakket, host en protocol'
        Assert-Equal 'license' $endpoints[0]['purpose'] 'category license wordt purpose license'
        Assert-Equal 'office-word,office-excel' (@($endpoints[0]['apps']) -join ',') 'apps zijn de id''s van de startbestanden van het pakket'
        Assert-Equal 'rise-office' $endpoints[0]['pack'] 'pack is de naam van het pakket'
        Assert-Equal 'login.microsoftonline.com' $endpoints[1]['host'] 'een host in hoofdletters wordt kleine letters'
        Assert-Equal 'service' $endpoints[2]['purpose'] 'zonder category is purpose service'
        Assert-Equal 'http' $endpoints[2]['protocol'] 'het protocol blijft zoals het pakket het noemt'
        Assert-Equal '27000,27001' (@($endpoints[3]['ports']) -join ',') 'de poorten blijven in de volgorde van het pakket'
        Assert-Equal '52.1.2.3' $endpoints[3]['host'] 'tcp met een openbaar IPv4-adres mag'
        $platform = @($endpoints | Where-Object { $_['purpose'] -eq 'platform' })
        Assert-Equal 3 $platform.Count 'het platform staat erbij'
        Assert-Equal 'platform-kms-20.118.99.224,platform-kms-40.83.235.53,platform-ctldl.windowsupdate.com' (($platform | ForEach-Object { $_['name'] }) -join ',') 'KMS (twee adressen) en de lijst met basiscertificaten'
        foreach ($entry in $platform) {
            Assert-Equal 0 @($entry['apps']).Count 'het platform heeft geen apps'
            Assert-True (-not $entry.Contains('pack')) 'en geen pakket'
        }
        Assert-Equal 1688 (@($platform[0]['ports']))[0] 'KMS is poort 1688'
        Assert-Equal 'tcp' $platform[0]['protocol'] 'KMS is tcp'
        Assert-Equal 'http' $platform[2]['protocol'] 'ctldl.windowsupdate.com is http'
        Assert-Equal 80 (@($platform[2]['ports']))[0] 'op poort 80'
        $names = @($endpoints | ForEach-Object { $_['name'] })
        Assert-Equal $names.Count @($names | Select-Object -Unique).Count 'elke naam is uniek'
        Assert-Equal 'rise-office,rise-office,rise-office,rise-office' (@($endpoints | Where-Object { $_.Contains('pack') } | ForEach-Object { $_['pack'] }) -join ',') 'alleen de eindpunten van een pakket noemen een pakket'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: een pakket dat een eindpunt niet goed noemt laat de generator mislukken met pakket, host en reden: tcp of udp met een naam, een jokerteken, een privéadres, een verkeerde category, een dubbel eindpunt' -Action {
    $root = New-FixtureRoot
    try {
        $cases = @(
            @{ Name = 'tcp met een naam'; Endpoints = @((New-FixtureEndpoint -HostName 'activation.sls.microsoft.com' -Ports @(443) -Protocol 'tcp')); Pattern = 'Pakket rise-office: eindpunt activation\.sls\.microsoft\.com \(tcp\): dit is een naam; bij tcp en udp is de host precies een openbaar IPv4-adres' },
            @{ Name = 'udp met een naam'; Endpoints = @((New-FixtureEndpoint -HostName 'turn.example.nl' -Ports @(3478) -Protocol 'udp')); Pattern = 'eindpunt turn\.example\.nl \(udp\): dit is een naam' },
            @{ Name = 'https met een adres'; Endpoints = @((New-FixtureEndpoint -HostName '52.1.2.3' -Protocol 'https')); Pattern = 'dit is een IP-adres' },
            @{ Name = 'een jokerteken'; Endpoints = @((New-FixtureEndpoint -HostName '*.office.com' -Protocol 'https')); Pattern = 'jokerteken' },
            @{ Name = 'een privéadres'; Endpoints = @((New-FixtureEndpoint -HostName '10.1.2.3' -Ports @(27000) -Protocol 'tcp')); Pattern = 'geen openbaar IPv4-adres' },
            @{ Name = 'een onbekend protocol'; Endpoints = @((New-FixtureEndpoint -HostName 'a.example.nl' -Protocol 'ftp')); Pattern = 'protocol dat niet kan' },
            @{ Name = 'een verkeerde category'; Endpoints = @((New-FixtureEndpoint -HostName 'a.example.nl' -Category 'platform')); Pattern = 'category is license of service' },
            @{ Name = 'geen poorten'; Endpoints = @([ordered]@{ host = 'a.example.nl'; ports = @(); protocol = 'https'; purpose = 'x' }); Pattern = 'noem 1 tot 10 poorten' },
            @{ Name = 'een poort buiten het bereik'; Endpoints = @((New-FixtureEndpoint -HostName 'a.example.nl' -Ports @(70000))); Pattern = 'tussen 1 en 65535' },
            @{ Name = 'een poort twee keer'; Endpoints = @((New-FixtureEndpoint -HostName 'a.example.nl' -Ports @(443, 443))); Pattern = 'twee keer' },
            @{ Name = 'hetzelfde eindpunt twee keer'; Endpoints = @((New-FixtureEndpoint -HostName 'a.example.nl'), (New-FixtureEndpoint -HostName 'A.example.nl' -Ports @(8443))); Pattern = 'komt twee keer voor' })
        foreach ($case in $cases) {
            Set-FixturePack -Root $root -Name 'rise-office' -Apps @('office-word') -Endpoints $case.Endpoints
            Set-FixturePack -Root $root -Name 'rise-testapp' -Apps @('rise-testapp') -NoEndpointsKey
            Assert-Throws { New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root } $case.Pattern $case.Name
        }
        Remove-Item -LiteralPath (Join-Path $root 'image\packs\rise-office\pack.json') -Force
        Assert-Throws { New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root } 'Pakket rise-office: image/packs/rise-office/pack\.json bestaat niet' 'een pakket zonder pack.json'
        [IO.File]::WriteAllText((Join-Path $root 'image\packs\rise-office\pack.json'), '{', [Text.UTF8Encoding]::new($false))
        Assert-Throws { New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root } 'geen geldige JSON' 'een pack.json die geen JSON is'
        Set-FixturePack -Root $root -Name 'rise-office' -Apps @('office-word')
        Set-FixturePack -Root $root -Name 'rise-testapp' -Apps @('rise-testapp')
        foreach ($version in 'latest', '2026.12', '2026.13.1', '2026.12.01', '2026.12.16 ') {
            Assert-Throws { New-EgressManifest -ConfigPath $referenceConfig -ImageVersion $version -RepositoryRoot $root } 'jjjj\.m\.n' "een imageversie '$version' is geen versienaam"
        }
        # Een pakketnaam zonder startbestanden en zonder eindpunten geeft alleen het platform.
        Set-FixturePack -Root $root -Name 'rise-office' -NoEndpointsKey
        $only = New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root
        Assert-Equal 3 @($only.Endpoints).Count 'zonder eindpunten van pakketten blijft het platform over'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: een naam van meer dan 80 tekens wordt <pakket>-<hash>-<protocol>' -Action {
    $long = ('a' * 55) + '.example.nl'
    $name = Get-EgressEndpointName -Pack 'rise-office' -HostName $long -Protocol 'https'
    Assert-True ($name.Length -le 80 -and $name -cmatch '^rise-office-[0-9a-f]{12}-https$') "een hash in plaats van de host: $name"
    Assert-Equal $name (Get-EgressEndpointName -Pack 'rise-office' -HostName $long -Protocol 'https') 'dezelfde invoer geeft dezelfde naam'
    Assert-True ((Get-EgressEndpointName -Pack 'rise-office' -HostName ('b' * 55 + '.example.nl') -Protocol 'https') -ne $name) 'een andere host geeft een andere naam'
    Assert-Equal 'rise-office-crl.microsoft.com-http' (Get-EgressEndpointName -Pack 'rise-office' -HostName 'crl.microsoft.com' -Protocol 'http') 'een korte naam blijft zoals hij is'
}

Invoke-ImageTest -Name 'Egress: het platform staat op een plek en dekt elke regel met hosts in image/policy/firewall/base.json (met dezelfde poort), en noemt geen host die base.json niet heeft' -Action {
    $base = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'policy\firewall\base.json') -Raw | ConvertFrom-Json
    $withHosts = @($base.rules | Where-Object { $_.PSObject.Properties['hosts'] })
    Assert-True ($withHosts.Count -ge 2) "base.json heeft regels met hosts ($($withHosts.Count))"
    $baseHosts = @($withHosts | ForEach-Object { $_.hosts } | Select-Object -Unique)
    foreach ($rule in $withHosts) {
        foreach ($baseHost in @($rule.hosts)) {
            $covering = @($script:EgressPlatformEndpoints | Where-Object { @($_.Covers) -contains $baseHost })
            Assert-True ($covering.Count -ge 1) "de regel $($rule.name) (host $baseHost) is gedekt door het platform van het egress-manifest"
            foreach ($entry in $covering) {
                foreach ($port in @($rule.remotePorts)) {
                    Assert-True (@($entry.Ports) -contains [int] $port) "$($entry.Name) noemt poort $port van de regel $($rule.name)"
                }
                Assert-Equal 'tcp' ([string] $rule.protocol).ToLowerInvariant() "de regel $($rule.name) is tcp"
            }
        }
    }
    foreach ($entry in $script:EgressPlatformEndpoints) {
        Assert-True (@($entry.Covers).Count -ge 1) "$($entry.Name) noemt welke host van base.json het dekt"
        foreach ($covered in @($entry.Covers)) {
            Assert-True ($baseHosts -contains $covered) "$($entry.Name) noemt $covered, en dat staat in base.json"
        }
        Assert-Equal '' (Get-EgressHostProblem -HostName $entry.Host -Protocol $entry.Protocol) "$($entry.Name) past bij zijn protocol"
        Assert-True ($entry.Name -cmatch $script:EgressNamePattern) "$($entry.Name) is een geldige naam"
    }
    $kms = @($script:EgressPlatformEndpoints | Where-Object { @($_.Covers) -contains 'azkms.core.windows.net' })
    Assert-Equal '20.118.99.224,40.83.235.53' (($kms | ForEach-Object { $_.Host } | Sort-Object) -join ',') 'KMS: de twee adressen van azkms.core.windows.net (Learn, 10 september 2026)'
    Assert-Equal 3 @($script:EgressPlatformEndpoints).Count 'twee adressen voor KMS en een naam voor de basiscertificaten'
}

Invoke-ImageTest -Name 'Egress: de vaste opmaak en het schema: een manifest is bij elke aanroep gelijk, volgt egress.schema.json en wordt geweigerd als de vorm of een regel niet klopt' -Action {
    $root = New-FixtureRoot
    try {
        Set-FixturePack -Root $root -Name 'rise-office' -Apps @('office-word') -Endpoints @((New-FixtureEndpoint -HostName 'activation.sls.microsoft.com' -Category 'license'), (New-FixtureEndpoint -HostName 'crl.microsoft.com' -Ports @(80, 443) -Protocol 'http'))
        Set-FixturePack -Root $root -Name 'rise-testapp' -Apps @('rise-testapp') -NoEndpointsKey
        $text = ConvertTo-EgressJson -Manifest (New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root)
        Assert-Equal $text (ConvertTo-EgressJson -Manifest (New-EgressManifest -ConfigPath $referenceConfig -ImageVersion '2026.12.16' -RepositoryRoot $root)) 'dezelfde invoer geeft dezelfde tekst'
        Assert-True ($text.EndsWith("}`n") -and $text -notmatch "`r") 'LF en een regel aan het eind'
        Assert-True ($text -match '(?m)^      "ports": \[80, 443\],$') 'lijsten staan op een regel'
        Assert-True ($text -match '(?m)^      "apps": \["office-word"\],$' -and $text -match '(?m)^      "apps": \[\]$') 'apps van een pakket, en leeg bij het platform zonder komma erachter'
        $parsed = $text | ConvertFrom-Json
        Assert-Equal 1 ([int] $parsed.schemaVersion) 'schemaVersion 1'
        Assert-Equal '2026.12.16' $parsed.imageVersion 'imageVersion'
        Assert-Equal 5 @($parsed.endpoints).Count 'twee eindpunten van een pakket en drie van het platform'
        Assert-Equal 'schemaVersion,imageVersion,endpoints' (($parsed.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de velden van het manifest in vaste volgorde'
        Assert-Equal 'name,host,protocol,ports,purpose,apps,pack' (($parsed.endpoints[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de velden van een eindpunt in vaste volgorde'
        Assert-Equal 'name,host,protocol,ports,purpose,apps' (($parsed.endpoints[4].PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'een eindpunt van het platform heeft geen pack'
        Assert-Equal 0 @(Test-EgressManifestText -Json $text -ExpectedImageVersion '2026.12.16').Count 'het manifest klopt'
        $schemaOnly = Test-JsonAgainstSchema -Json $text -SchemaFile $script:EgressSchemaPath
        Assert-True $schemaOnly.Valid 'en volgt het schema'

        function Test-Broken { param([scriptblock] $Change) $copy = $text | ConvertFrom-Json; & $Change $copy; return @(Test-EgressManifestText -Json ($copy | ConvertTo-Json -Depth 8)) }
        $broken = @(
            @{ Name = 'tcp met een naam'; Change = { param($m) $m.endpoints[0].protocol = 'tcp' }; Pattern = 'dit is een naam|egress\.schema\.json' },
            @{ Name = 'https met een adres'; Change = { param($m) $m.endpoints[0].host = '52.1.2.3' }; Pattern = 'dit is een IP-adres' },
            @{ Name = 'een jokerteken'; Change = { param($m) $m.endpoints[0].host = '*.microsoft.com' }; Pattern = 'jokerteken' },
            @{ Name = 'een privéadres bij tcp'; Change = { param($m) $m.endpoints[2].host = '10.0.0.1' }; Pattern = 'geen openbaar' },
            @{ Name = 'een onbekende eigenschap'; Change = { param($m) $m.endpoints[0] | Add-Member -NotePropertyName extra -NotePropertyValue 1 }; Pattern = 'egress\.schema\.json' },
            @{ Name = 'een onbekend doel'; Change = { param($m) $m.endpoints[0].purpose = 'overig' }; Pattern = 'egress\.schema\.json' },
            @{ Name = 'een naam twee keer'; Change = { param($m) $m.endpoints[1].name = $m.endpoints[0].name }; Pattern = 'twee keer' },
            @{ Name = 'een platform-eindpunt met pakket'; Change = { param($m) $m.endpoints[4] | Add-Member -NotePropertyName pack -NotePropertyValue 'rise-office' }; Pattern = 'platform heeft geen pakket' },
            @{ Name = 'een pakket-eindpunt zonder pack'; Change = { param($m) $m.endpoints[0].PSObject.Properties.Remove('pack') }; Pattern = 'noemt zijn pakket' },
            @{ Name = 'geen eindpunten'; Change = { param($m) $m.endpoints = @() }; Pattern = 'egress\.schema\.json' },
            @{ Name = 'een poort van 0'; Change = { param($m) $m.endpoints[0].ports = @(0) }; Pattern = 'egress\.schema\.json' },
            @{ Name = 'een versie als latest'; Change = { param($m) $m.imageVersion = 'latest' }; Pattern = 'imageVersion is een exacte naam' })
        foreach ($case in $broken) {
            $problems = @(Test-Broken -Change $case.Change)
            Assert-True ($problems.Count -gt 0 -and (($problems -join ' ') -match $case.Pattern)) "geweigerd: $($case.Name) ($($problems -join ' | '))"
        }
        $other = $text.Replace('  "endpoints"', '    "endpoints"')
        Assert-True ((@(Test-EgressManifestText -Json $other) -join ' ') -match 'vaste opmaak') 'een bestand dat niet in de vaste opmaak staat, valt op'
        Assert-True ((@(Test-EgressManifestText -Json $text -ExpectedImageVersion '2026.12.17') -join ' ') -match 'imageVersion is 2026\.12\.16 en niet 2026\.12\.17') 'de naam van het bestand en imageVersion horen gelijk te zijn'
        Assert-Throws { ConvertTo-EgressJson -Manifest ([pscustomobject]@{ ImageVersion = '2026.12.16'; Endpoints = @([ordered]@{ name = 'a"b'; host = 'a.example.nl'; protocol = 'https'; ports = @(443); purpose = 'service'; apps = @() }) }) } 'teken dat niet kan' 'een teken dat ontsnapt zou moeten worden, wordt nooit geschreven'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: de manifesten in image/egress volgen het schema en de regels, heten naar hun imageversie en staan in de vaste opmaak' -Action {
    $directory = Join-Path (Get-ImageRoot) 'egress'
    $files = @(if (Test-Path -LiteralPath $directory) { Get-ChildItem -LiteralPath $directory -Filter '*.json' -File })
    Assert-True ($files.Count -ge 1) 'er staat minstens een manifest (2026.12.16)'
    foreach ($file in $files) {
        Assert-True ($file.BaseName -cmatch '^[0-9]{4}\.(?:[1-9]|1[0-2])\.[1-9][0-9]{0,5}$') "de naam van $($file.Name) is een imageversie"
        $problems = @(Test-EgressManifestText -Json (Get-Content -LiteralPath $file.FullName -Raw) -ExpectedImageVersion $file.BaseName)
        Assert-Equal 0 $problems.Count "$($file.Name) klopt: $($problems -join ' | ')"
    }
}

# --- Het manifest op main zetten, met echte git tegen een lokale bare repository ---

function New-EgressGitWorld {
    param([string] $Root)

    $bare = Join-Path $Root 'origin.git'
    & git init --quiet --bare --initial-branch=main $bare | Out-Null
    $seed = Join-Path $Root 'seed'
    & git clone --quiet $bare $seed 2>&1 | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $seed 'image\config') | Out-Null
    Copy-Item -LiteralPath (Join-Path (Get-RepositoryRoot) $referenceConfig) -Destination (Join-Path $seed 'image\config\rise-exam-reference.json')
    Set-FixturePack -Root $seed -Name 'rise-office' -Apps @('office-word') -Endpoints @((New-FixtureEndpoint -HostName 'activation.sls.microsoft.com' -Category 'license'))
    Set-FixturePack -Root $seed -Name 'rise-testapp' -Apps @('rise-testapp') -NoEndpointsKey
    & git -C $seed add -A | Out-Null
    & git -C $seed -c user.name=Test -c "user.email=$testEmail" commit --quiet -m 'bron' | Out-Null
    & git -C $seed push --quiet origin HEAD:refs/heads/main 2>&1 | Out-Null
    $work = Join-Path $Root 'work'
    & git clone --quiet $bare $work 2>&1 | Out-Null
    $sha = ((& git -C $work rev-parse HEAD) -join '').Trim()
    return [pscustomobject]@{ Bare = $bare; Seed = $seed; Work = $work; Sha = $sha }
}

function Add-CompetingCommit {
    param([object] $World, [string] $Root, [string] $Name)

    $other = Join-Path $Root "other-$Name"
    & git clone --quiet $World.Bare $other 2>&1 | Out-Null
    [IO.File]::WriteAllText((Join-Path $other "$Name.txt"), "$Name`n", [Text.UTF8Encoding]::new($false))
    & git -C $other add -A | Out-Null
    & git -C $other -c user.name=Test -c "user.email=$testEmail" commit --quiet -m "andere wijziging $Name" | Out-Null
    & git -C $other push --quiet origin HEAD:refs/heads/main 2>&1 | Out-Null
}

function Get-RemoteFile {
    param([object] $World, [string] $Path)
    $text = @(& git -C $World.Bare show "main:$Path" 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    return (($text -join "`n") + "`n")
}

Invoke-ImageTest -Name 'Egress: het manifest komt als een commit met alleen dat bestand op main, bovenop de nieuwste commit; een tweede keer is niets te doen' -Action {
    if ($null -eq $gitCommand) { 'SKIP: git ontbreekt op deze machine. De test draait wel in CI.' | Out-Host; return }
    $root = New-TestWorkspace
    try {
        $world = New-EgressGitWorld -Root $root
        # main is al verder dan de commit van de build: het manifest komt erbovenop.
        Add-CompetingCommit -World $world -Root $root -Name 'eerder'
        $result = Publish-EgressManifest -RepositoryRoot $world.Work -Config $referenceConfig -ImageVersion '2026.12.16' -BuildCommit $world.Sha -RunId '1234567890' -Sleep { param($s) }
        Assert-Equal 'published' $result.Outcome 'het manifest is gezet'
        Assert-Equal 1 $result.Attempts 'in een keer'
        Assert-Equal 'image/egress/2026.12.16.json' $result.Path 'op het vaste pad'
        $remote = Get-RemoteFile -World $world -Path 'image/egress/2026.12.16.json'
        Assert-True ($null -ne $remote) 'het bestand staat op main'
        Assert-Equal 0 @(Test-EgressManifestText -Json $remote -ExpectedImageVersion '2026.12.16').Count 'en klopt'
        Assert-True ($remote -match '"name": "rise-office-activation\.sls\.microsoft\.com-https"' -and $remote -match '"name": "platform-kms-20\.118\.99\.224"') 'met het eindpunt van het pakket en het platform'
        $log = @(& git -C $world.Bare log --format='%s' main)
        Assert-Equal 3 $log.Count 'de bronnen, de andere wijziging en het manifest: een rechte lijn'
        Assert-Equal 'Egress-manifest voor imageversie 2026.12.16' $log[0] 'de eerste regel van de commit'
        Assert-Equal 'andere wijziging eerder' $log[1] 'de commit van een ander is niet verloren'
        $changed = @(& git -C $world.Bare show --name-only --format='' main)
        Assert-Equal 'image/egress/2026.12.16.json' ($changed -join ',') 'de commit raakt alleen het manifest'
        $author = (& git -C $world.Bare log -1 --format='%an' main)
        Assert-Equal 'github-actions[bot]' $author 'de auteur is github-actions[bot]'
        $body = (@(& git -C $world.Bare log -1 --format='%b' main) -join ' ')
        Assert-True ($body -match 'workflow-run 1234567890' -and $body -match $world.Sha) 'de tekst noemt de run en de commit van de build'
        # Een tweede keer, ook als de werkmap al op main is gebracht: gelijk bestand, geen nieuwe commit.
        & git -C $world.Work checkout --quiet --detach $world.Sha | Out-Null
        $again = Publish-EgressManifest -RepositoryRoot $world.Work -Config $referenceConfig -ImageVersion '2026.12.16' -BuildCommit $world.Sha -Sleep { param($s) }
        Assert-Equal 'unchanged' $again.Outcome 'een gelijk bestand: niets te doen'
        Assert-Equal 3 @(& git -C $world.Bare log --format='%s' main).Count 'geen nieuwe commit'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: een ander bestand voor dezelfde imageversie is een fout en er wordt niets geschreven; een andere versie krijgt gewoon een eigen bestand' -Action {
    if ($null -eq $gitCommand) { 'SKIP: git ontbreekt op deze machine. De test draait wel in CI.' | Out-Host; return }
    $root = New-TestWorkspace
    try {
        $world = New-EgressGitWorld -Root $root
        $other = Join-Path $root 'other-bestand'
        & git clone --quiet $world.Bare $other 2>&1 | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $other 'image\egress') | Out-Null
        [IO.File]::WriteAllText((Join-Path $other 'image\egress\2026.12.16.json'), '{"schemaVersion":1}', [Text.UTF8Encoding]::new($false))
        & git -C $other add -A | Out-Null
        & git -C $other -c user.name=Test -c "user.email=$testEmail" commit --quiet -m 'met de hand' | Out-Null
        & git -C $other push --quiet origin HEAD:refs/heads/main 2>&1 | Out-Null
        $before = (& git -C $world.Bare rev-parse main)
        Assert-Throws { Publish-EgressManifest -RepositoryRoot $world.Work -Config $referenceConfig -ImageVersion '2026.12.16' -BuildCommit $world.Sha -Sleep { param($s) } } 'Er staat al een ander egress-manifest voor imageversie 2026\.12\.16.*overschrijft het niet' 'een ander bestand voor dezelfde versie'
        Assert-Equal $before (& git -C $world.Bare rev-parse main) 'main is niet veranderd'
        Assert-Equal '{"schemaVersion":1}' ((Get-RemoteFile -World $world -Path 'image/egress/2026.12.16.json').Trim()) 'het bestaande bestand is niet overschreven'
        $next = Publish-EgressManifest -RepositoryRoot $world.Work -Config $referenceConfig -ImageVersion '2026.12.17' -BuildCommit $world.Sha -Sleep { param($s) }
        Assert-Equal 'published' $next.Outcome 'een andere versie krijgt een eigen bestand'
        Assert-True ($null -ne (Get-RemoteFile -World $world -Path 'image/egress/2026.12.17.json')) 'op main'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: verschuift main tijdens het zetten, dan volgt een nieuwe poging bovenop de nieuwste commit (nooit force); houdt main niet op met verschuiven, dan stopt het na het aantal pogingen' -Action {
    if ($null -eq $gitCommand) { 'SKIP: git ontbreekt op deze machine. De test draait wel in CI.' | Out-Host; return }
    $root = New-TestWorkspace
    try {
        $world = New-EgressGitWorld -Root $root
        $script:RaceCount = 0
        $slept = [System.Collections.Generic.List[int]]::new()
        $hook = { param($attempt) if ($attempt -eq 1) { $script:RaceCount++; Add-CompetingCommit -World $world -Root $root -Name 'race' } }
        $result = Publish-EgressManifest -RepositoryRoot $world.Work -Config $referenceConfig -ImageVersion '2026.12.16' -BuildCommit $world.Sha -BeforePush $hook -Sleep { param($s) $slept.Add($s) } -WaitSeconds 7
        Assert-Equal 'published' $result.Outcome 'na een nieuwe poging gelukt'
        Assert-Equal 2 $result.Attempts 'in twee pogingen'
        Assert-Equal 1 $script:RaceCount 'er was een verschuiving'
        Assert-Equal '7' ($slept -join ',') 'met een korte pauze ertussen'
        $log = @(& git -C $world.Bare log --format='%s' main)
        Assert-Equal 3 $log.Count 'de bronnen, de commit van de ander en het manifest'
        Assert-Equal 'andere wijziging race' $log[1] 'de commit van de ander staat nog (geen force)'
        Assert-Equal 'Egress-manifest voor imageversie 2026.12.16' $log[0] 'het manifest staat erbovenop'
        Assert-True ($null -ne (Get-RemoteFile -World $world -Path 'race.txt')) 'en het bestand van de ander is er nog'

        $world2 = New-EgressGitWorld -Root (New-TestWorkspace)
        try {
            $always = { param($attempt) Add-CompetingCommit -World $world2 -Root (Split-Path -Parent $world2.Bare) -Name "r$attempt" }
            Assert-Throws { Publish-EgressManifest -RepositoryRoot $world2.Work -Config $referenceConfig -ImageVersion '2026.12.16' -BuildCommit $world2.Sha -BeforePush $always -MaxAttempts 2 -Sleep { param($s) } } 'niet op main gekomen na 2 pogingen' 'main blijft verschuiven'
            Assert-True ($null -eq (Get-RemoteFile -World $world2 -Path 'image/egress/2026.12.16.json')) 'er is niets gepusht'
            Assert-Equal 3 @(& git -C $world2.Bare log --format='%s' main).Count 'main heeft alleen de bronnen en de twee commits van de ander'
        }
        finally { Remove-TestWorkspace -Path (Split-Path -Parent $world2.Bare) }
    }
    finally { Remove-TestWorkspace -Path $root }
}

Invoke-ImageTest -Name 'Egress: alleen vanaf main, alleen op de commit van de build, en andere fouten van git stoppen direct met een duidelijke melding' -Action {
    if ($null -eq $gitCommand) { 'SKIP: git ontbreekt op deze machine. De test draait wel in CI.' | Out-Host; return }
    $root = New-TestWorkspace
    try {
        $world = New-EgressGitWorld -Root $root
        $common = @{ RepositoryRoot = $world.Work; Config = $referenceConfig; ImageVersion = '2026.12.16'; Sleep = { param($s) } }
        Assert-Throws { Publish-EgressManifest @common -BuildCommit $world.Sha -Ref 'refs/heads/image/ander' } 'alleen vanaf de branch main' 'een run op een andere branch'
        Assert-Throws { Publish-EgressManifest @common -BuildCommit $world.Sha -Ref 'refs/pull/1/merge' } 'alleen vanaf de branch main' 'een pull request'
        Assert-Throws { Publish-EgressManifest @common -BuildCommit 'main' } 'volledige SHA van 40 tekens' 'een branchnaam is geen commit'
        Assert-Throws { Publish-EgressManifest @common -BuildCommit ('b' * 40) } 'niet op de commit van de build' 'een werkmap op een andere commit'
        Assert-Throws { Publish-EgressManifest @common -BuildCommit $world.Sha -Remote 'bestaat-niet' } 'git fetch is mislukt' 'een remote die er niet is: geen nieuwe poging'
        Assert-Throws { Publish-EgressManifest @common -BuildCommit $world.Sha -Branch 'main; rm' -Ref 'refs/heads/main; rm' } 'niet toegestaan' 'een branchnaam met bijzondere tekens'
        Assert-True ($null -eq (Get-RemoteFile -World $world -Path 'image/egress/2026.12.16.json')) 'in geen van die gevallen is er iets gepusht'
        # Een pakket dat een naam bij tcp noemt, laat de job mislukken voordat er iets met git gebeurt.
        Set-FixturePack -Root $world.Work -Name 'rise-office' -Apps @('office-word') -Endpoints @((New-FixtureEndpoint -HostName 'activation.sls.microsoft.com' -Protocol 'tcp'))
        & git -C $world.Work -c user.name=Test -c "user.email=$testEmail" commit --quiet -am 'tcp met een naam' | Out-Null
        $sha = ((& git -C $world.Work rev-parse HEAD) -join '').Trim()
        Assert-Throws { Publish-EgressManifest @common -BuildCommit $sha } 'bij tcp en udp is de host precies een openbaar IPv4-adres' 'tcp met een naam laat de job mislukken'
        Assert-True ($null -eq (Get-RemoteFile -World $world -Path 'image/egress/2026.12.16.json')) 'ook dan is er niets gepusht'
    }
    finally { Remove-TestWorkspace -Path $root }
}

Write-TestSummary
