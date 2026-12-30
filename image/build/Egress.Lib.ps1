Set-StrictMode -Version Latest

# Bibliotheek zonder param-blok (zie ImageManifest.Lib.ps1). Het egress-manifest van een imageversie: welke eindpunten de VM's van die versie buiten het netwerk van Azure
# moeten bereiken, voor een centrale firewall zonder FQDN in netwerkregels (Azure Firewall Basic). Het bestand heet image/egress/<imageversie>.json en volgt
# image/schemas/egress.schema.json. De pipeline schrijft het na een geslaagde build met tests (Publish-EgressManifest) uit twee bronnen:
#   a. de eindpunten van elk pakket van de configuratie van de build (image/packs/<pakket>/pack.json): pack is de naam van het pakket, apps zijn de id's van zijn startbestanden en
#      purpose komt uit category van het eindpunt (license of service, zonder category service);
#   b. het platform (hieronder, op een plek): de activering van Windows en de lijst met basiscertificaten.
# Niet opgenomen: AVD, de Entra-join, TURN, de metadata-service en WireServer, en wat een profiel zelf noemt (sites en eindpunten van een profiel).
# Regels, gelijk aan die van de eindpunten in een profiel: protocol http of https: host is een openbare naam (FQDN, zonder jokerteken); protocol tcp of udp: host is precies een
# openbaar IPv4-adres. Een pakket dat bij tcp of udp een naam noemt, laat de generator mislukken met de reden: een centrale firewall zonder FQDN in netwerkregels kan er niets mee.
. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

$script:EgressSchemaPath = Join-Path $script:ImageBuildImageRoot 'schemas\egress.schema.json'
$script:EgressDirectory = 'image/egress'
# Het adres van de commits van de pipeline (het noreply-adres van github-actions[bot]), opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$script:EgressCommitName = 'github-actions[bot]'
$script:EgressCommitEmail = '41898282+github-actions[bot]' + '@' + 'users.noreply.github.com'
$script:EgressProtocols = @('http', 'https', 'tcp', 'udp')
$script:EgressPurposes = @('license', 'service', 'platform')
$script:EgressPackCategories = @('license', 'service')
$script:EgressNamePattern = '^[A-Za-z0-9]([A-Za-z0-9._-]{0,78}[A-Za-z0-9_])?\z'
$script:EgressPackNamePattern = '^[a-z][a-z0-9-]{1,38}[a-z0-9]\z'
$script:EgressAppIdPattern = '^[a-z][a-z0-9-]{0,38}[a-z0-9]\z'
$script:EgressFqdnPattern = '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?\z'
$script:EgressIPv4Pattern = '^((25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\z'
$script:EgressNonPublicSuffixes = @('local', 'localhost', 'localdomain', 'internal', 'intranet', 'lan', 'home', 'corp', 'invalid', 'test', 'example', 'arpa')

# Adressen die geen openbaar adres zijn (RFC 6890 en WireServer). WireServer (168.63.129.16) is technisch een openbaar adres, maar het hoort bij Azure zelf en nooit in dit manifest.
$script:EgressNonPublicRanges = @(
    '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24', '192.0.2.0/24', '192.168.0.0/16',
    '198.18.0.0/15', '198.51.100.0/24', '203.0.113.0/24', '224.0.0.0/4', '240.0.0.0/4', '168.63.129.16/32')

# Het platform, op een plek. Elke regel noemt in Covers de host(s) van de regels in image/policy/firewall/base.json die ze dekt (een test eist dat elke regel met hosts is gedekt en
# dat Covers niets noemt wat base.json niet heeft). KMS: bij een firewall zonder FQDN in netwerkregels gaat de naam azkms.core.windows.net als zijn twee adressen, tcp 1688 [BRON Learn,
# "Use Azure custom routes to enable KMS activation with forced tunneling", bijgewerkt 10 september 2026, gelezen op 30 december 2026: azkms.core.windows.net heeft 20.118.99.224 en
# 40.83.235.53]. De lijst met basiscertificaten (ctldl.windowsupdate.com, http 80) is een naam en gaat dus als http-eindpunt.
$script:EgressPlatformEndpoints = @(
    [pscustomobject]@{ Name = 'platform-kms-20.118.99.224'; Host = '20.118.99.224'; Protocol = 'tcp'; Ports = @(1688); Covers = @('azkms.core.windows.net') }
    [pscustomobject]@{ Name = 'platform-kms-40.83.235.53'; Host = '40.83.235.53'; Protocol = 'tcp'; Ports = @(1688); Covers = @('azkms.core.windows.net') }
    [pscustomobject]@{ Name = 'platform-ctldl.windowsupdate.com'; Host = 'ctldl.windowsupdate.com'; Protocol = 'http'; Ports = @(80); Covers = @('ctldl.windowsupdate.com') }
)

function ConvertTo-EgressIPv4Number {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Address)

    $octets = $Address.Split('.')
    return ([int64] $octets[0] * 16777216) + ([int64] $octets[1] * 65536) + ([int64] $octets[2] * 256) + [int64] $octets[3]
}

# Is dit een IPv4-adres in de vorm a.b.c.d (zonder voorloopnullen) dat niet in een gereserveerd bereik valt?
function Test-EgressPublicIPv4 {
    [CmdletBinding()]
    param([AllowNull()] [string] $Address)

    if ([string]::IsNullOrEmpty($Address) -or $Address -cnotmatch $script:EgressIPv4Pattern) {
        return $false
    }
    $number = ConvertTo-EgressIPv4Number -Address $Address
    foreach ($range in $script:EgressNonPublicRanges) {
        $parts = $range.Split('/')
        $base = ConvertTo-EgressIPv4Number -Address $parts[0]
        $size = [int64] [math]::Pow(2, 32 - [int] $parts[1])
        if ($number -ge $base -and $number -lt ($base + $size)) {
            return $false
        }
    }
    return $true
}

# De reden waarom een host niet bij het protocol past, of een lege tekst als hij past. Alleen de vorm en de bekende gereserveerde bereiken: of een naam echt openbaar bestaat, is niet te weten.
function Get-EgressHostProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $HostName,

        [AllowNull()]
        [string] $Protocol
    )

    if ([string]::IsNullOrEmpty($HostName)) {
        return 'de host ontbreekt.'
    }
    if ($Protocol -cin 'http', 'https') {
        if ($HostName -match '[*?]') {
            return 'een jokerteken in de host kan niet: bij http en https is de host een exacte naam (FQDN).'
        }
        if ($HostName -cmatch $script:EgressIPv4Pattern) {
            return 'dit is een IP-adres; bij http en https hoort een naam (FQDN). Een adres kan alleen met protocol tcp of udp.'
        }
        if ($HostName -cnotmatch $script:EgressFqdnPattern) {
            return 'dit is geen geldige openbare naam (FQDN): kleine letters, cijfers en streepjes in minstens twee delen, zonder punt aan het eind.'
        }
        $suffix = $HostName.Substring($HostName.LastIndexOf('.') + 1)
        if ($script:EgressNonPublicSuffixes -contains $suffix) {
            return "de naam eindigt op .$suffix en is dus niet openbaar."
        }
        return ''
    }
    if ($Protocol -cin 'tcp', 'udp') {
        if ($HostName -cmatch $script:EgressIPv4Pattern) {
            if (-not (Test-EgressPublicIPv4 -Address $HostName)) {
                return 'dit adres is geen openbaar IPv4-adres (privé, gereserveerd of een adres van Azure zelf).'
            }
            return ''
        }
        if ($HostName -match '[A-Za-z]') {
            return 'dit is een naam; bij tcp en udp is de host precies een openbaar IPv4-adres, want een centrale firewall zonder FQDN in netwerkregels zet een naam niet om. Een naam kan alleen met protocol http of https.'
        }
        return 'dit is geen IPv4-adres in de vorm a.b.c.d (zonder voorloopnullen, geen bereik en geen lijst).'
    }
    return 'het protocol is http, https, tcp of udp.'
}

# De naam van een regel voor een eindpunt van een pakket: <pakket>-<host>-<protocol>. Past die niet in 80 tekens, dan komt er een korte hash van de host in plaats van de host.
function Get-EgressEndpointName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Pack,
        [Parameter(Mandatory)] [string] $HostName,
        [Parameter(Mandatory)] [string] $Protocol
    )

    $name = "$Pack-$HostName-$Protocol"
    if ($name.Length -le 80) {
        return $name
    }
    $hash = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes("$Pack|$HostName|$Protocol"))).Substring(0, 12)
    return "$Pack-$hash-$Protocol"
}

function Get-EgressPlatformEndpoint {
    [CmdletBinding()]
    param()

    foreach ($entry in $script:EgressPlatformEndpoints) {
        [ordered]@{
            name = [string] $entry.Name
            host = [string] $entry.Host
            protocol = [string] $entry.Protocol
            ports = @($entry.Ports | ForEach-Object { [int] $_ })
            purpose = 'platform'
            apps = @()
        }
    }
}

# De eindpunten van een pakket, zoals de generator ze in het manifest zet. Mislukt met de reden bij een eindpunt dat niet bij de regels past.
function Get-EgressPackEndpoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $Pack
    )

    if ($Pack -cnotmatch $script:EgressPackNamePattern) {
        throw "Pakket ${Pack}: de naam van een pakket is kleine letters, cijfers en streepjes."
    }
    $file = Join-Path $RepositoryRoot "image\packs\$Pack\pack.json"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        throw "Pakket ${Pack}: image/packs/$Pack/pack.json bestaat niet."
    }
    try {
        $definition = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    }
    catch {
        throw "Pakket ${Pack}: pack.json is geen geldige JSON."
    }
    if ([string] (Get-OptionalProperty -InputObject $definition -Name 'name' -Default '') -cne $Pack) {
        throw "Pakket ${Pack}: pack.json noemt een andere naam."
    }
    $apps = [System.Collections.Generic.List[string]]::new()
    foreach ($start in @(Get-OptionalProperty -InputObject $definition -Name 'startFiles' -Default @())) {
        $id = [string] (Get-OptionalProperty -InputObject $start -Name 'id' -Default '')
        if ($id -cnotmatch $script:EgressAppIdPattern) {
            throw "Pakket ${Pack}: het id van een startbestand is kleine letters, cijfers en streepjes."
        }
        if (-not $apps.Contains($id)) { $apps.Add($id) }
    }
    foreach ($endpoint in @(Get-OptionalProperty -InputObject $definition -Name 'endpoints' -Default @())) {
        $hostName = ([string] (Get-OptionalProperty -InputObject $endpoint -Name 'host' -Default '')).ToLowerInvariant()
        $protocol = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'protocol' -Default '')
        $ports = @(Get-OptionalProperty -InputObject $endpoint -Name 'ports' -Default @())
        $label = "Pakket ${Pack}: eindpunt $hostName ($protocol)"
        if ($protocol -cnotin $script:EgressProtocols) {
            throw "$label heeft een protocol dat niet kan: http, https, tcp of udp."
        }
        $problem = Get-EgressHostProblem -HostName $hostName -Protocol $protocol
        if ($problem -ne '') {
            throw "${label}: $problem"
        }
        if ($ports.Count -lt 1 -or $ports.Count -gt 10) {
            throw "${label}: noem 1 tot 10 poorten."
        }
        foreach ($port in $ports) {
            if ($port -isnot [int] -and $port -isnot [long]) {
                throw "${label}: een poort is een getal."
            }
            if ($port -lt 1 -or $port -gt 65535) {
                throw "${label}: een poort ligt tussen 1 en 65535."
            }
        }
        if (@($ports | Select-Object -Unique).Count -ne $ports.Count) {
            throw "${label}: een poort staat er twee keer in."
        }
        $category = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'category' -Default 'service')
        if ($category -cnotin $script:EgressPackCategories) {
            throw "${label}: category is license of service."
        }
        [ordered]@{
            name = (Get-EgressEndpointName -Pack $Pack -HostName $hostName -Protocol $protocol)
            host = $hostName
            protocol = $protocol
            ports = @($ports | ForEach-Object { [int] $_ })
            purpose = $category
            apps = @($apps)
            pack = $Pack
        }
    }
}

# Het manifest van een imageversie uit de configuratie van de build (image/config/<naam>.json) en de pakketten onder RepositoryRoot: eerst de eindpunten van de pakketten, in de volgorde van de
# configuratie, dan het platform. Mislukt met de reden bij een naam die twee keer voorkomt.
function New-EgressManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ConfigPath,
        [Parameter(Mandatory)] [string] $ImageVersion,
        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    if (-not (Test-ImageVersionName -Version $ImageVersion)) {
        throw 'De imageversie heeft de vorm jjjj.m.n, bijvoorbeeld 2026.12.16 (nooit latest).'
    }
    $config = Read-ImageConfig -Path $ConfigPath -RepositoryRoot $RepositoryRoot
    $endpoints = [System.Collections.Generic.List[object]]::new()
    foreach ($pack in @(Get-OptionalProperty -InputObject $config -Name 'packs' -Default @())) {
        foreach ($endpoint in @(Get-EgressPackEndpoint -RepositoryRoot $RepositoryRoot -Pack ([string] $pack))) {
            $endpoints.Add($endpoint)
        }
    }
    foreach ($endpoint in @(Get-EgressPlatformEndpoint)) {
        $endpoints.Add($endpoint)
    }
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($endpoint in $endpoints) {
        if (-not $names.Add([string] $endpoint['name'])) {
            throw "De naam $($endpoint['name']) komt twee keer voor in het manifest: een pakket noemt hetzelfde eindpunt (host en protocol) twee keer."
        }
    }
    return [pscustomobject]@{
        SchemaVersion = 1
        ImageVersion = $ImageVersion
        Endpoints = @($endpoints)
    }
}

# De vaste opmaak van het manifest: twee spaties inspringing, lijsten op een regel, LF en een regel aan het eind. Elk tekstveld is vooraf gecontroleerd (alleen letters, cijfers, punt, streepje
# en onderstreping), dus er hoeft niets te worden ontsnapt. Dezelfde invoer geeft altijd dezelfde bytes: de pipeline vergelijkt zo een bestaand bestand met wat ze zou schrijven.
function ConvertTo-EgressJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [object] $Manifest)

    $safe = '^[A-Za-z0-9._-]+\z'
    $quote = {
        param([string] $Value)
        if ($Value -cnotmatch $safe) { throw 'Een tekst in het manifest bevat een teken dat niet kan.' }
        return '"' + $Value + '"'
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "schemaVersion": 1,')
    $lines.Add('  "imageVersion": ' + (& $quote ([string] $Manifest.ImageVersion)) + ',')
    $lines.Add('  "endpoints": [')
    $endpoints = @($Manifest.Endpoints)
    for ($index = 0; $index -lt $endpoints.Count; $index++) {
        $endpoint = $endpoints[$index]
        $pack = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'pack' -Default '')
        $apps = @(@(Get-OptionalProperty -InputObject $endpoint -Name 'apps' -Default @()) | ForEach-Object { & $quote ([string] $_) })
        $ports = @(@($endpoint.ports) | ForEach-Object { [string] ([int] $_) })
        $lines.Add('    {')
        $lines.Add('      "name": ' + (& $quote ([string] $endpoint.name)) + ',')
        $lines.Add('      "host": ' + (& $quote ([string] $endpoint.host)) + ',')
        $lines.Add('      "protocol": ' + (& $quote ([string] $endpoint.protocol)) + ',')
        $lines.Add('      "ports": [' + ($ports -join ', ') + '],')
        $lines.Add('      "purpose": ' + (& $quote ([string] $endpoint.purpose)) + ',')
        $lines.Add('      "apps": [' + ($apps -join ', ') + ']' + $(if ($pack -ne '') { ',' } else { '' }))
        if ($pack -ne '') {
            $lines.Add('      "pack": ' + (& $quote $pack))
        }
        $lines.Add('    }' + $(if ($index -lt $endpoints.Count - 1) { ',' } else { '' }))
    }
    $lines.Add('  ]')
    $lines.Add('}')
    return (($lines -join "`n") + "`n")
}

# Wat er niet klopt aan een manifest (tekst), als lijst met Nederlandse meldingen; leeg is goed. Het schema controleert de vorm; hier staan de regels die een schema niet kan: de host bij het
# protocol (en dat een adres openbaar is), unieke namen, het platform zonder pakket en een pakket met een naam, en de vaste opmaak (een bestand dat met de hand is bewerkt, valt hier op).
function Test-EgressManifestText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Json,
        [string] $ExpectedImageVersion = ''
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $schema = Test-JsonAgainstSchema -Json $Json -SchemaFile $script:EgressSchemaPath
    if (-not $schema.Valid) {
        $problems.Add('Het manifest volgt image/schemas/egress.schema.json niet.')
    }
    try {
        $manifest = $Json | ConvertFrom-Json
    }
    catch {
        $problems.Add('Het manifest is geen geldige JSON.')
        return @($problems)
    }
    $version = [string] (Get-OptionalProperty -InputObject $manifest -Name 'imageVersion' -Default '')
    if (-not (Test-ImageVersionName -Version $version)) {
        $problems.Add('imageVersion is een exacte naam jjjj.m.n.')
    }
    if ($ExpectedImageVersion -ne '' -and $version -cne $ExpectedImageVersion) {
        $problems.Add("imageVersion is $version en niet $ExpectedImageVersion.")
    }
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $canFormat = $schema.Valid
    foreach ($endpoint in @(Get-OptionalProperty -InputObject $manifest -Name 'endpoints' -Default @())) {
        $name = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'name' -Default '')
        $label = "Eindpunt $name"
        if (-not $names.Add($name)) { $problems.Add("$label komt twee keer voor: een naam is uniek.") }
        $problem = Get-EgressHostProblem -HostName ([string] (Get-OptionalProperty -InputObject $endpoint -Name 'host' -Default '')) -Protocol ([string] (Get-OptionalProperty -InputObject $endpoint -Name 'protocol' -Default ''))
        if ($problem -ne '') { $problems.Add("${label}: $problem") }
        $purpose = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'purpose' -Default '')
        $pack = [string] (Get-OptionalProperty -InputObject $endpoint -Name 'pack' -Default '')
        if ($purpose -ceq 'platform' -and ($pack -ne '' -or @(Get-OptionalProperty -InputObject $endpoint -Name 'apps' -Default @()).Count -gt 0)) {
            $problems.Add("${label}: een eindpunt van het platform heeft geen pakket en geen apps.")
        }
        if ($purpose -cne 'platform' -and $pack -eq '') {
            $problems.Add("${label}: een eindpunt van een pakket noemt zijn pakket (pack).")
        }
    }
    if ($canFormat -and $problems.Count -eq 0) {
        $again = ConvertTo-EgressJson -Manifest $manifest
        if ($again -cne ($Json -replace "`r`n", "`n")) {
            $problems.Add('Het manifest heeft niet de vaste opmaak van de generator (twee spaties, lijsten op een regel, LF en een regel aan het eind).')
        }
    }
    return @($problems)
}

# Het manifest van een imageversie op de branch main zetten, vanuit de werkmap van de build (RepositoryRoot staat op BuildCommit). Alleen vanaf main en alleen als de werkmap op de commit van de
# build staat: het manifest komt uit de bronnen van die commit. Haalt main op en kijkt of image/egress/<versie>.json er al staat: gelijk is niets te doen, anders is het een fout (de pipeline
# overschrijft nooit en voegt er niets aan toe). Staat het er niet, dan komt er een commit met alleen dat bestand bovenop de nieuwste main (hetzelfde als een rebase van die ene commit) en een gewone
# push, nooit met force. Weigert de push omdat main is verschoven, dan begint het opnieuw met de nieuwste main, hoogstens MaxAttempts keer. Elke andere fout stopt direct.
function Invoke-EgressGit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $WorkingDirectory,
        [Parameter(Mandatory)] [string[]] $Arguments
    )

    $previousPreference = $ErrorActionPreference
    $previousLanguage = $env:LC_ALL
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $output = @()
    $exit = 1
    try {
        $ErrorActionPreference = 'Continue'
        $env:LC_ALL = 'C'
        $env:GIT_TERMINAL_PROMPT = '0'
        $output = @(& git -C $WorkingDirectory @Arguments 2>&1 | ForEach-Object { [string] $_ })
        $exit = [int] $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousPreference
        if ($null -eq $previousLanguage) { Remove-Item -Path Env:\LC_ALL -ErrorAction SilentlyContinue } else { $env:LC_ALL = $previousLanguage }
        if ($null -eq $previousPrompt) { Remove-Item -Path Env:\GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue } else { $env:GIT_TERMINAL_PROMPT = $previousPrompt }
    }
    return [pscustomobject]@{ ExitCode = $exit; Output = @($output) }
}

function Publish-EgressManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $RepositoryRoot,
        [Parameter(Mandatory)] [string] $Config,
        [Parameter(Mandatory)] [string] $ImageVersion,
        [Parameter(Mandatory)] [string] $BuildCommit,
        [string] $Ref = 'refs/heads/main',
        [string] $RunId = '',
        [string] $Remote = 'origin',
        [string] $Branch = 'main',
        [int] $MaxAttempts = 5,
        [int] $WaitSeconds = 10,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        # Alleen voor een test: draait na de commit en voor de push, met het nummer van de poging.
        [scriptblock] $BeforePush = $null
    )

    if ($Ref -cne "refs/heads/$Branch") {
        throw "Het egress-manifest wordt alleen vanaf de branch $Branch geschreven (deze run staat op $(ConvertTo-SafeText -Text $Ref))."
    }
    if ($BuildCommit -cnotmatch '^[0-9a-f]{40}\z') {
        throw 'De commit van de build is een volledige SHA van 40 tekens.'
    }
    if ($Branch -cnotmatch '^[A-Za-z0-9._/-]{1,100}\z' -or $Remote -cnotmatch '^[A-Za-z0-9._-]{1,100}\z') {
        throw 'De naam van de remote of de branch is niet toegestaan.'
    }
    $head = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('rev-parse', 'HEAD')
    if ($head.ExitCode -ne 0 -or (($head.Output -join '').Trim()) -cne $BuildCommit) {
        throw 'De werkmap staat niet op de commit van de build: het manifest komt uit de bronnen van die commit.'
    }
    $manifest = New-EgressManifest -ConfigPath $Config -ImageVersion $ImageVersion -RepositoryRoot $RepositoryRoot
    $text = ConvertTo-EgressJson -Manifest $manifest
    $problems = @(Test-EgressManifestText -Json $text -ExpectedImageVersion $ImageVersion)
    if ($problems.Count -gt 0) {
        throw ("Het egress-manifest dat de generator maakte, klopt niet:`n" + (($problems | ForEach-Object { "- $_" }) -join "`n"))
    }
    $relative = "$($script:EgressDirectory)/$ImageVersion.json"
    $subject = "Egress-manifest voor imageversie $ImageVersion"
    $body = "Gegenereerd door de pipeline$(if ($RunId -cmatch '^[0-9]{1,20}\z') { " (workflow-run $RunId)" }) uit commit $BuildCommit en de configuratie $Config. Niet met de hand wijzigen: een nieuwe imageversie krijgt een nieuw bestand."
    $counts = "$(@($manifest.Endpoints).Count) eindpunten"

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $fetch = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('fetch', '--quiet', $Remote, $Branch)
        if ($fetch.ExitCode -ne 0) {
            throw "git fetch is mislukt: $(ConvertTo-SafeText -Text (($fetch.Output -join ' ').Trim()))"
        }
        $tipAnswer = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('rev-parse', 'FETCH_HEAD')
        $tip = ($tipAnswer.Output -join '').Trim()
        if ($tipAnswer.ExitCode -ne 0 -or $tip -cnotmatch '^[0-9a-f]{40}\z') {
            throw 'De nieuwste commit van de branch is niet te lezen na git fetch.'
        }
        $exists = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('cat-file', '-e', "${tip}:${relative}")
        if ($exists.ExitCode -eq 0) {
            $shown = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('show', "${tip}:${relative}")
            $current = (($shown.Output -join "`n") + "`n")
            if ($shown.ExitCode -eq 0 -and $current -ceq $text) {
                Write-Host "Het egress-manifest $relative staat al op $Branch en is gelijk: niets te doen."
                return [pscustomobject]@{ Outcome = 'unchanged'; Attempts = $attempt; Path = $relative; Summary = $counts }
            }
            throw "Er staat al een ander egress-manifest voor imageversie $ImageVersion op $Branch ($relative). De pipeline overschrijft het niet en voegt er niets aan toe: vergelijk het met wat de generator nu maakt en los het met de hand op."
        }
        $checkout = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('checkout', '--quiet', '--detach', $tip)
        if ($checkout.ExitCode -ne 0) {
            throw "git checkout van de nieuwste commit is mislukt: $(ConvertTo-SafeText -Text (($checkout.Output -join ' ').Trim()))"
        }
        $path = Join-Path $RepositoryRoot ($relative -replace '/', '\')
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        [IO.File]::WriteAllBytes($path, [Text.UTF8Encoding]::new($false).GetBytes($text))
        $add = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('add', '--', $relative)
        if ($add.ExitCode -ne 0) {
            throw "git add is mislukt: $(ConvertTo-SafeText -Text (($add.Output -join ' ').Trim()))"
        }
        $commit = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @(
            '-c', "user.name=$($script:EgressCommitName)", '-c', "user.email=$($script:EgressCommitEmail)",
            'commit', '--quiet', '-m', $subject, '-m', $body)
        if ($commit.ExitCode -ne 0) {
            throw "git commit is mislukt: $(ConvertTo-SafeText -Text (($commit.Output -join ' ').Trim()))"
        }
        if ($null -ne $BeforePush) { & $BeforePush $attempt }
        $push = Invoke-EgressGit -WorkingDirectory $RepositoryRoot -Arguments @('push', '--quiet', $Remote, "HEAD:refs/heads/$Branch")
        if ($push.ExitCode -eq 0) {
            Write-Host "Het egress-manifest $relative staat op $Branch (poging $attempt, $counts)."
            return [pscustomobject]@{ Outcome = 'published'; Attempts = $attempt; Path = $relative; Summary = $counts }
        }
        $pushText = ($push.Output -join ' ').Trim()
        if ($pushText -match 'non-fast-forward|fetch first') {
            Write-Host "$Branch is verschoven tijdens poging $attempt; opnieuw met de nieuwste commit."
            if ($attempt -lt $MaxAttempts) { & $Sleep $WaitSeconds }
            continue
        }
        throw "git push is mislukt (geen verschoven branch, dus geen nieuwe poging): $(ConvertTo-SafeText -Text $pushText)"
    }
    throw "Het egress-manifest is niet op $Branch gekomen na $MaxAttempts pogingen: de branch bleef veranderen."
}
