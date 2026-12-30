Set-StrictMode -Version Latest

# Bibliotheek zonder param-blok: een script met een param-blok wist bij dot-sourcing de variabelen van de aanroeper
# met dezelfde naam. Test-Pack.ps1 is het script erboven.

# Toets van een applicatiepakket (image/packs/<naam>). De toets volgt de regels van ontwerp 6, "Wat de pipeline weigert".
# Ze weigert met een duidelijke melding en kent geen uitzondering: ook niet voor een tweede goedkeurder.
# De toets beschermt tegen vergissingen en tegen een pakket dat meer vraagt dan het mag. Een kwaadwillend pakket
# houdt ze niet tegen: een pakket draait als beheerder (zie image/README.md).
#
# De aanvullende toets op de applicatiecontrole zelf (opties 13, 14 en 18, COM) hoort bij RiseAppControl en staat hier niet.

$script:RisePackImageRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:PackSchemaPath = Join-Path $script:RisePackImageRoot 'schemas\pack.schema.json'
$script:BlockListPath = Join-Path $script:RisePackImageRoot 'policy\appcontrol\block-list.json'

# Genoemd in ontwerp 6, in de AppLocker-regels van bijlage C en in proef 4. Staat er een verbodslijst van de
# applicatiecontrole in de repository, dan komt die erbij.
$script:ShellAndScriptHosts = @(
    'cmd', 'powershell', 'powershell_ise', 'pwsh', 'wscript', 'cscript', 'mshta', 'msiexec', 'regsvr32', 'rundll32',
    'certutil', 'curl', 'ssh', 'mstsc', 'reg', 'regedit', 'hh', 'schtasks', 'taskmgr', 'shutdown', 'msbuild', 'bash', 'wsl'
)
$script:Compilers = @('csc', 'vbc', 'jsc', 'msbuild', 'ilasm', 'cl', 'gcc', 'g++', 'clang', 'javac')

$script:BinaryExtensions = @(
    '.exe', '.dll', '.msi', '.msp', '.msix', '.appx', '.cab', '.zip', '.7z', '.gz', '.tar', '.iso', '.jar', '.bin', '.dat', '.sys', '.cat', '.mst'
)
$script:ExceptionPropertyPattern = '(?i)^(exception|exceptions|waiver|waivers|override|overrides|approvedby|secondapprover|bypass|skiplint|ignorelint)$'

function Get-RiseOptionalProperty {
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }
    return $property.Value
}

function Get-RiseProgramKey {
    param([AllowNull()] [string] $Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }
    $clean = $Path.Trim().Trim('"').TrimEnd('.', ' ')
    $leaf = ($clean -split '[\\/]')[-1].ToLowerInvariant()
    return ($leaf -replace '\.(exe|com)$', '')
}

function Get-AppControlBlockedName {
    param([string] $Path = $script:BlockListPath)

    $names = [System.Collections.Generic.List[string]]::new()
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    $walk = $null
    $walk = {
        param($Node)
        if ($null -eq $Node) { return }
        if ($Node -is [string]) {
            $leaf = ($Node -split '[\\/]')[-1]
            if ($leaf -match '^[A-Za-z0-9_.+-]+\.(exe|com|scr|msi|bat|cmd|ps1|vbs|js|jse|wsf|hta)$') {
                $names.Add(($leaf.ToLowerInvariant() -replace '\.(exe|com)$', ''))
            }
            return
        }
        if ($Node -is [System.Collections.IEnumerable]) {
            foreach ($item in $Node) { & $walk $item }
            return
        }
        foreach ($property in $Node.PSObject.Properties) { & $walk $property.Value }
    }
    & $walk (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
    return @($names | Select-Object -Unique)
}

function Get-RisePropertyNameDeep {
    param([AllowNull()] [object] $Node)

    if ($null -eq $Node -or $Node -is [string] -or $Node.GetType().IsPrimitive) {
        return @()
    }
    $result = [System.Collections.Generic.List[string]]::new()
    if ($Node -is [System.Collections.IEnumerable]) {
        foreach ($item in $Node) {
            foreach ($name in @(Get-RisePropertyNameDeep -Node $item)) { $result.Add($name) }
        }
        return @($result)
    }
    foreach ($property in $Node.PSObject.Properties) {
        $result.Add($property.Name)
        foreach ($name in @(Get-RisePropertyNameDeep -Node $property.Value)) { $result.Add($name) }
    }
    return @($result)
}

# Een pakket mag het platform nooit adresseren: de eigen machine, interne netwerken, de metadata-service van Azure (169.254.169.254)
# en de WireServer (168.63.129.16). Een openbaar IPv4-adres mag wel: een licentieserver heeft vaak een vast adres. De documentatiebereiken
# (192.0.2.0/24, 198.51.100.0/24 en 203.0.113.0/24) zijn niet te routeren en blijven toegestaan, voor voorbeelden.
# De toets ziet de naam en niet het adres waarnaar een naam verwijst. Een tweede controle op de omgezette adressen hoort bij het plan van
# de firewallregels op de VM (de instellingen).
$script:RisePlatformRange = @(
    @{ Network = '0.0.0.0'; Bits = 8; Label = '0.0.0.0/8 (dit netwerk)' },
    @{ Network = '10.0.0.0'; Bits = 8; Label = '10.0.0.0/8 (intern netwerk, RFC 1918)' },
    @{ Network = '100.64.0.0'; Bits = 10; Label = '100.64.0.0/10 (gedeeld adresbereik van providers)' },
    @{ Network = '127.0.0.0'; Bits = 8; Label = '127.0.0.0/8 (loopback, de machine zelf)' },
    @{ Network = '168.63.129.16'; Bits = 32; Label = '168.63.129.16 (WireServer van Azure)' },
    @{ Network = '169.254.0.0'; Bits = 16; Label = '169.254.0.0/16 (link-local, met de metadata-service van Azure)' },
    @{ Network = '172.16.0.0'; Bits = 12; Label = '172.16.0.0/12 (intern netwerk, RFC 1918)' },
    @{ Network = '192.0.0.0'; Bits = 24; Label = '192.0.0.0/24 (gereserveerd voor het protocol)' },
    @{ Network = '192.168.0.0'; Bits = 16; Label = '192.168.0.0/16 (intern netwerk, RFC 1918)' },
    @{ Network = '198.18.0.0'; Bits = 15; Label = '198.18.0.0/15 (meetbereik)' },
    @{ Network = '224.0.0.0'; Bits = 4; Label = '224.0.0.0/4 (multicast)' },
    @{ Network = '240.0.0.0'; Bits = 4; Label = '240.0.0.0/4 (gereserveerd, met het broadcastadres)' }
)
$script:RisePlatformSuffix = @('.localhost', '.local', '.localdomain', '.internal')

# Leest een tekst als IPv4-adres, ook in de vormen die een besturingssysteem accepteert (een getal, hexadecimaal, octaal, drie delen).
# Geeft $null als de tekst geen IPv4-adres is. Canonical is waar bij vier decimale delen zonder voorloopnul.
function ConvertTo-RiseIPv4 {
    param([AllowNull()] [string] $Text)

    if ([string]::IsNullOrEmpty($Text)) {
        return $null
    }
    $parts = @($Text.Split('.'))
    if ($parts.Count -gt 4) {
        return $null
    }
    $numbers = [System.Collections.Generic.List[double]]::new()
    $canonical = $parts.Count -eq 4
    foreach ($part in $parts) {
        if ($part -match '^0x[0-9a-f]{1,8}$') {
            $numbers.Add([double] [Convert]::ToUInt64($part.Substring(2), 16))
            $canonical = $false
        }
        elseif ($part -match '^0[0-7]+$') {
            if ($part.Length -gt 12) { return $null }
            $numbers.Add([double] [Convert]::ToUInt64($part, 8))
            $canonical = $false
        }
        elseif ($part -match '^[0-9]{1,10}$') {
            $numbers.Add([double] [uint64] $part)
            if ($part.Length -gt 1 -and $part.StartsWith('0')) { $canonical = $false }
            if ($part -match '^[0-9]{4,}$') { $canonical = $false }
        }
        else {
            return $null
        }
    }
    $count = $numbers.Count
    for ($index = 0; $index -lt $count - 1; $index++) {
        if ($numbers[$index] -gt 255) { return $null }
    }
    if ($numbers[$count - 1] -gt ([math]::Pow(256, 5 - $count) - 1)) {
        return $null
    }
    $value = [double] 0
    for ($index = 0; $index -lt $count - 1; $index++) {
        $value += $numbers[$index] * [math]::Pow(256, 3 - $index)
    }
    $value += $numbers[$count - 1]
    if ($canonical) {
        foreach ($number in $numbers) {
            if ($number -gt 255) { $canonical = $false }
        }
    }
    return [pscustomobject]@{ Value = [uint64] $value; Canonical = $canonical }
}

# Geeft $null als de host geen platform adresseert, anders een object met Code en Message.
function Get-RiseEndpointHostProblem {
    param([Parameter(Mandatory)] [string] $HostName)

    $name = $HostName.Trim().TrimEnd('.').ToLowerInvariant()
    if ($name -eq 'localhost' -or $name.EndsWith('.localhost')) {
        return [pscustomobject]@{ Code = 'eindpunt-platform'; Message = "Eindpunt '$HostName' is localhost: de machine zelf. Een pakket mag het platform nooit adresseren." }
    }
    if ($name -match '^(0x[0-9a-f]+|[0-9]+)(\.(0x[0-9a-f]+|[0-9]+)){0,3}$') {
        $address = ConvertTo-RiseIPv4 -Text $name
        if ($null -eq $address -or -not $address.Canonical) {
            return [pscustomobject]@{ Code = 'eindpunt-ip-vorm'; Message = "Eindpunt '$HostName' is geen IPv4-adres in de gewone vorm a.b.c.d. Een getal, een hexadecimale of octale vorm wordt geweigerd: zo is een intern adres te verbergen." }
        }
        foreach ($range in $script:RisePlatformRange) {
            $network = (ConvertTo-RiseIPv4 -Text $range.Network).Value
            $size = [math]::Pow(2, 32 - $range.Bits)
            if ($address.Value -ge $network -and $address.Value -lt ($network + $size)) {
                return [pscustomobject]@{ Code = 'eindpunt-platform'; Message = "Eindpunt '$HostName' ligt in $($range.Label). Een pakket mag het platform en interne netwerken nooit adresseren." }
            }
        }
        return $null
    }
    if ($name -notmatch '\.') {
        return [pscustomobject]@{ Code = 'eindpunt-platform'; Message = "Eindpunt '$HostName' is geen volledige hostnaam (er staat geen punt in). Zo'n naam verwijst naar een machine op het interne netwerk." }
    }
    foreach ($suffix in $script:RisePlatformSuffix) {
        if ($name.EndsWith($suffix)) {
            return [pscustomobject]@{ Code = 'eindpunt-platform'; Message = "Eindpunt '$HostName' eindigt op ${suffix}: een naam voor het interne netwerk. Een pakket mag het platform nooit adresseren." }
        }
    }
    if (($name.Split('.')[-1]) -match '^[0-9]+$') {
        return [pscustomobject]@{ Code = 'eindpunt-ip-vorm'; Message = "Eindpunt '$HostName' eindigt op een getal en is geen geldige hostnaam of geen IPv4-adres." }
    }
    return $null
}

function Test-RisePack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Pack,

        [string] $PackDirectory,

        [string[]] $BlockedProgram,

        [string[]] $AllowedComObject = @()
    )

    $violations = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string] $Code, [string] $Message)
        $violations.Add([pscustomobject]@{ Code = $Code; Message = $Message })
    }
    $warnings = [System.Collections.Generic.List[object]]::new()
    $warn = {
        param([string] $Code, [string] $Message)
        $warnings.Add([pscustomobject]@{ Code = $Code; Message = $Message })
    }

    $json = if ($Pack -is [string]) { $Pack } else { $Pack | ConvertTo-Json -Depth 20 }
    try {
        $object = $json | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{
            Name = ''
            Valid = $false
            Violations = @([pscustomobject]@{ Code = 'json'; Message = 'pack.json is geen geldige JSON.' })
        }
    }

    if ($null -eq $BlockedProgram) {
        $BlockedProgram = @($script:ShellAndScriptHosts) + @(Get-AppControlBlockedName)
    }
    $blocked = @($BlockedProgram | ForEach-Object { $_.ToLowerInvariant() -replace '\.(exe|com)$', '' } | Select-Object -Unique)

    $schemaErrors = @()
    $schemaValid = [bool] (Test-Json -Json $json -SchemaFile $script:PackSchemaPath -ErrorAction SilentlyContinue -ErrorVariable schemaErrors)
    if (-not $schemaValid) {
        $detail = if (@($schemaErrors).Count -gt 0) { ' ' + @($schemaErrors)[0].Exception.Message } else { '' }
        & $add 'schema' "pack.json volgt het schema niet.$detail"
    }

    $name = [string] (Get-RiseOptionalProperty -InputObject $object -Name 'name' -Default '')
    $installDir = [string] (Get-RiseOptionalProperty -InputObject $object -Name 'installDir' -Default '')
    $canExecuteCode = (Get-RiseOptionalProperty -InputObject $object -Name 'canExecuteCode' -Default $false) -eq $true

    if ($installDir -notmatch '^C:\\Program Files( \(x86\))?\\[^\\*?<>|"]+') {
        & $add 'installdir' "installDir '$installDir' ligt niet onder Program Files. Een pakket installeert alleen onder Program Files."
    }
    elseif ($installDir -match '(^|\\)\.\.(\\|$)') {
        & $add 'installdir' "installDir '$installDir' bevat '..'."
    }
    elseif ($installDir -imatch '^C:\\Program Files( \(x86\))?\\RISE(\\|$)') {
        & $add 'installdir' "installDir '$installDir' ligt in de map van RISE zelf. Die is voor de RISE-shell."
    }

    if ((Get-RiseOptionalProperty -InputObject $object -Name 'updatesDisabled' -Default $null) -ne $true) {
        & $add 'updater-aan' 'Een updater die aanstaat wordt geweigerd: zet updatesDisabled op true.'
    }

    $startFiles = @(Get-RiseOptionalProperty -InputObject $object -Name 'startFiles' -Default @())
    if ($startFiles.Count -eq 0) {
        & $add 'startbestand' 'Een pakket heeft minstens een startbestand.'
    }
    $startIds = @{}
    foreach ($start in $startFiles) {
        $startPath = [string] (Get-RiseOptionalProperty -InputObject $start -Name 'path' -Default '')
        $startId = [string] (Get-RiseOptionalProperty -InputObject $start -Name 'id' -Default '')
        $key = Get-RiseProgramKey -Path $startPath
        if ($blocked -contains $key) {
            & $add 'start-shell' "Startbestand '$startPath' is een shell of scripthost ($key). Een student start geen shell of scripthost."
        }
        if ($startPath -notmatch '(?i)\.exe[ .]*$') {
            & $add 'start-geen-programma' "Startbestand '$startPath' is geen programma (.exe)."
        }
        if ($startPath -match '(^|[\\/])\.\.([\\/]|$)' -or $startPath -match '^[\\/]' -or $startPath -match ':') {
            & $add 'start-pad' "Startbestand '$startPath' wijst buiten de installatiemap. Het pad is relatief aan installDir, zonder '..'."
        }
        if ($startId) {
            if ($startIds.ContainsKey($startId)) {
                & $add 'start-dubbel' "Het id '$startId' komt meer dan een keer voor bij de startbestanden."
            }
            $startIds[$startId] = $true
        }
    }

    foreach ($child in @(Get-RiseOptionalProperty -InputObject $object -Name 'children' -Default @())) {
        $childPath = [string] (Get-RiseOptionalProperty -InputObject $child -Name 'path' -Default '')
        $key = Get-RiseProgramKey -Path $childPath
        if ($blocked -contains $key) {
            & $add 'kind-shell' "Kindproces '$childPath' is een shell of scripthost ($key)."
        }
        if ($childPath -match '[*?]') {
            & $add 'kind-pad' "Kindproces '$childPath' bevat een jokerteken."
        }
        elseif ($childPath -match '%' -or $childPath -match '^\\\\') {
            & $add 'kind-pad' "Kindproces '$childPath' gebruikt een variabele of een netwerkpad. Noem een vast pad onder Program Files."
        }
        elseif ($childPath -match '(^|[\\/])\.\.([\\/]|$)') {
            & $add 'kind-pad' "Kindproces '$childPath' bevat '..'."
        }
        elseif ($childPath -match '^[A-Za-z]:' -and $childPath -inotmatch '^C:\\Program Files( \(x86\))?\\') {
            & $add 'kind-pad' "Kindproces '$childPath' staat buiten Program Files."
        }
        if ($canExecuteCode) {
            if ($script:Compilers -contains $key) {
                & $add 'code-kind-compiler' "Een applicatie die code kan uitvoeren mag geen compiler als kindproces hebben ('$childPath')."
            }
            $inside = $childPath -notmatch '^[A-Za-z]:' -or
                ($installDir -and $childPath.StartsWith($installDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))
            if (-not $inside) {
                & $add 'code-kind-buiten-eigen-map' "Een applicatie die code kan uitvoeren heeft alleen kindprocessen in haar eigen map ($installDir). '$childPath' ligt daarbuiten."
            }
        }
    }

    $endpoints = @(Get-RiseOptionalProperty -InputObject $object -Name 'endpoints' -Default @())
    $hosts = [System.Collections.Generic.List[string]]::new()
    foreach ($endpoint in $endpoints) {
        $hostName = [string] (Get-RiseOptionalProperty -InputObject $endpoint -Name 'host' -Default '')
        $ports = @(Get-RiseOptionalProperty -InputObject $endpoint -Name 'ports' -Default @())
        if ([string]::IsNullOrWhiteSpace($hostName)) {
            & $add 'poort-zonder-host' 'Een eindpunt zonder host is niet toegestaan: poorten gelden alleen voor een genoemde host.'
            continue
        }
        $hosts.Add($hostName.ToLowerInvariant())
        if ($hostName -match '[*?]') {
            & $add 'eindpunt-jokerteken' "Eindpunt '$hostName' bevat een jokerteken."
        }
        elseif ($hostName -match '[/\\:]' -or $hostName -match '^(0\.0\.0\.0|255\.255\.255\.255|any|all|internet)$') {
            & $add 'eindpunt-heel-netwerk' "Eindpunt '$hostName' is een heel netwerk of geen enkele host. Noem een vaste host."
        }
        else {
            $problem = Get-RiseEndpointHostProblem -HostName $hostName
            if ($null -ne $problem) {
                & $add $problem.Code $problem.Message
            }
        }
        if ($ports.Count -eq 0) {
            & $add 'eindpunt-poorten' "Eindpunt '$hostName' noemt geen poorten."
        }
        # http en https zijn voor de VM-firewall TCP met een FQDN; tcp en udp vragen een enkel IPv4-adres. Een naam bij tcp of udp
        # (bijvoorbeeld een licentieserver) blijft mogelijk, maar de centrale Azure Firewall Basic kan daar geen netwerkregel voor
        # maken: FQDN in netwerkregels vraagt Azure Firewall Standard, een besluit van de eigenaar. Dat is een waarschuwing, geen fout.
        $protocolName = ([string] (Get-RiseOptionalProperty -InputObject $endpoint -Name 'protocol' -Default '')).ToLowerInvariant()
        $isIpv4Text = ($hostName -match '^[0-9]{1,3}(\.[0-9]{1,3}){3}$')
        if (($protocolName -eq 'http' -or $protocolName -eq 'https') -and $isIpv4Text) {
            & $add 'eindpunt-http-fqdn' "Eindpunt '$hostName' is een IPv4-adres bij $protocolName. http en https vragen een FQDN; het adres hoort bij tcp of udp."
        }
        if (($protocolName -eq 'tcp' -or $protocolName -eq 'udp') -and -not $isIpv4Text -and $hostName -notmatch '[*?]') {
            & $warn 'eindpunt-naam-tcp-udp' "Eindpunt '$hostName' is een naam bij $protocolName. De VM-firewall staat het toe, maar de centrale Azure Firewall Basic kan er geen netwerkregel voor maken (een FQDN bij tcp of udp vraagt Azure Firewall Standard, een besluit van de eigenaar)."
        }
        foreach ($port in $ports) {
            if ($port -isnot [int] -and $port -isnot [long] -or $port -lt 1 -or $port -gt 65535) {
                & $add 'eindpunt-poorten' "Eindpunt '$hostName' heeft een ongeldige poort: $port."
            }
        }
    }

    $files = @(Get-RiseOptionalProperty -InputObject $object -Name 'files' -Default @())
    $fileNames = @{}
    foreach ($file in $files) {
        $fileName = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'name' -Default '')
        $hash = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'sha256' -Default '')
        $url = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'url' -Default '')
        if ($fileName -match '[\\/:*?"<>|]' -or $fileName -match '^\.\.?$') {
            & $add 'bestandsnaam' "De bestandsnaam '$fileName' bevat een pad of een teken dat niet mag."
        }
        if ($hash -notmatch '^[0-9a-f]{64}$') {
            & $add 'geen-controlesom' "Installatiebestand '$fileName' heeft geen geldige controlesom (SHA-256 van 64 kleine hexadecimale tekens)."
        }
        if ($fileNames.ContainsKey($fileName.ToLowerInvariant())) {
            & $add 'bestand-dubbel' "Het bestand '$fileName' staat meer dan een keer in files."
        }
        $fileNames[$fileName.ToLowerInvariant()] = $true
        if ($url) {
            if ($url -notmatch '^https://') {
                & $add 'download-niet-https' "De download van '$fileName' gebruikt geen https."
            }
            if ($url -match '^[a-z]+://[^/]*@' -or $url -match '(?i)[?&](sig|token|key|secret|sas|password)=') {
                & $add 'download-geheim' "De URL van '$fileName' bevat een gebruikersnaam of een sleutel. Zet geen geheimen in een pakket."
            }
        }
    }

    $license = Get-RiseOptionalProperty -InputObject $object -Name 'license' -Default $null
    $licenseKind = [string] (Get-RiseOptionalProperty -InputObject $license -Name 'kind' -Default 'none')
    if ($canExecuteCode) {
        $distinctHosts = @($hosts | Select-Object -Unique)
        if ($distinctHosts.Count -gt 1) {
            & $add 'code-eindpunten' "Een applicatie die code kan uitvoeren mag alleen de licentieserver bereiken, een vast adres. Dit pakket noemt $($distinctHosts.Count) hosts."
        }
        elseif ($distinctHosts.Count -eq 1 -and $licenseKind -ne 'server') {
            & $add 'code-eindpunten' "Een applicatie die code kan uitvoeren mag alleen de licentieserver bereiken. De licentie is '$licenseKind', niet 'server'."
        }
    }

    $comObjects = @(Get-RiseOptionalProperty -InputObject $object -Name 'comObjects' -Default @())
    foreach ($com in $comObjects) {
        if (@($AllowedComObject | ForEach-Object { $_.ToLowerInvariant() }) -notcontains ([string] $com).ToLowerInvariant()) {
            & $add 'com-niet-toegestaan' "COM-object $com staat niet op de vaste lijst van de toets. De lijst is nog leeg; wat COM nodig heeft, volgt uit proef 13."
        }
    }

    $declares = Get-RiseOptionalProperty -InputObject $object -Name 'declares' -Default $null
    if ($null -ne $declares) {
        foreach ($property in $declares.PSObject.Properties) {
            foreach ($entry in @($property.Value)) {
                if ([string] $entry -match '[*?]') {
                    & $add 'declares-jokerteken' "declares.$($property.Name) bevat een jokerteken ('$entry'). Noem exacte namen."
                }
            }
        }
        # Een programma buiten Program Files is alleen te noemen als exact pad van een .exe in een map onder C:\ProgramData (Office zet er
        # ClickToRun\...\integrator.exe). Elke andere plek, een map zelf of een ander bestandstype blijft een ongenoemde wijziging en laat de build mislukken.
        foreach ($entry in @(Get-RiseOptionalProperty -InputObject $declares -Name 'executables' -Default @())) {
            if ([string] $entry -cnotmatch '^C:\\ProgramData\\[^\\*?<>|"]+(\\[^\\*?<>|"]+)+\.exe$' -or [string] $entry -match '(^|\\)\.\.(\\|$)') {
                & $add 'declares-programma' "declares.executables noemt '$entry'. Alleen het exacte pad van een .exe in een map onder C:\ProgramData\ (C:\ProgramData\<map>\...\programma.exe) is toegestaan."
            }
        }
        # Een bestand in de Package Cache (de installers van de Visual C++ Redistributable) is alleen te noemen met zijn bestandsnaam: de mapnamen met GUID en versie wisselen per release.
        foreach ($entry in @(Get-RiseOptionalProperty -InputObject $declares -Name 'packageCache' -Default @())) {
            if ([string] $entry -cnotmatch '^[A-Za-z0-9_][A-Za-z0-9_.+-]{0,78}\.(exe|msi)$') {
                & $add 'declares-pakketcache' "declares.packageCache noemt '$entry'. Alleen de bestandsnaam van een .exe of .msi, zonder pad en zonder jokerteken, is toegestaan."
            }
        }
    }

    foreach ($propertyName in @(Get-RisePropertyNameDeep -Node $object)) {
        if ($propertyName -match $script:ExceptionPropertyPattern) {
            & $add 'geen-uitzondering' "De eigenschap '$propertyName' bestaat niet. De toets kent geen uitzondering, ook niet met een tweede goedkeurder."
        }
    }

    if ($PackDirectory) {
        $directoryName = Split-Path -Leaf $PackDirectory
        if ($name -and $directoryName -ne $name) {
            & $add 'naam-map' "De mapnaam '$directoryName' is niet de naam van het pakket '$name'."
        }
        foreach ($required in 'install.ps1', 'smoketest.ps1') {
            $requiredPath = Join-Path $PackDirectory $required
            if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
                & $add 'bestand-ontbreekt' "$required ontbreekt in de map van het pakket."
            }
            elseif (@([IO.File]::ReadAllBytes($requiredPath) | Where-Object { $_ -gt 127 }).Count -gt 0) {
                & $add 'script-niet-ascii' "$required bevat een teken buiten ASCII. Scripts van een pakket draaien in Windows PowerShell 5.1 en bevatten alleen ASCII."
            }
        }
        $filesDirectory = Join-Path $PackDirectory 'files'
        foreach ($file in $files) {
            $fileName = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'name' -Default '')
            $hash = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'sha256' -Default '')
            $url = [string] (Get-RiseOptionalProperty -InputObject $file -Name 'url' -Default '')
            if ($url -or $fileName -match '[\\/:*?"<>|]') { continue }
            $local = Join-Path $filesDirectory $fileName
            if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
                & $add 'bestand-ontbreekt' "Het installatiebestand files\$fileName ontbreekt en heeft geen url."
            }
            elseif ($hash -match '^[0-9a-f]{64}$' -and (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
                & $add 'controlesom-klopt-niet' "De SHA-256 van files\$fileName komt niet overeen met pack.json."
            }
        }
        if (Test-Path -LiteralPath $filesDirectory -PathType Container) {
            $listed = @($files | ForEach-Object { ([string] (Get-RiseOptionalProperty -InputObject $_ -Name 'name' -Default '')).ToLowerInvariant() })
            foreach ($item in Get-ChildItem -LiteralPath $filesDirectory -File -Recurse) {
                $relative = $item.FullName.Substring($filesDirectory.TrimEnd('\').Length + 1)
                if ($script:BinaryExtensions -contains $item.Extension.ToLowerInvariant() -and $listed -notcontains $relative.ToLowerInvariant()) {
                    & $add 'bestand-zonder-controlesom' "files\$relative is een installatiebestand zonder controlesom in pack.json."
                }
            }
        }
    }

    return [pscustomobject]@{
        Name = $name
        Valid = ($violations.Count -eq 0)
        Violations = @($violations)
        Warnings = @($warnings)
    }
}
