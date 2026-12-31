# RiseVm.psm1 - gemeenschappelijke functies van de VM (staat, logboek, profiel, controles).
# Windows PowerShell 5.1, alleen ASCII. Geen klassen en geen Add-Type: de scripts draaien
# onder applicatiecontrole en moeten ook zonder die onderdelen werken. Ook geen Reflection.Emit: Dynamic Code Security
# (optie 19 in de toegestane lijst) blokkeert ongetekende assemblies die zo zijn gebouwd altijd (Learn: 'App Control for
# Business and .NET'). Wat een token van een student moet melden, doet RiseShell.exe --privileges (zie acceptance.ps1).
# De enige uitzondering is RiseLaunch.psm1 (een proces starten als de tijdelijke student, met Add-Type): alleen acceptance.ps1 laadt die module.
# Elke functie die iets op de machine verandert, doet dat alleen met -Apply of via een
# provider die de aanroeper meegeeft. Zonder dat is het een plan.

Set-StrictMode -Version Latest

$script:RiseRoot = 'C:\RISE'
$script:RiseLogPath = $null
$script:RiseLogMaxBytes = 0
$script:RiseLogBytes = 0
$script:RiseLogCut = $false
$script:RiseRedactions = @()

$script:RisePattern = @{
    ProfileId    = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z'
    PackName     = '\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z'
    AppId        = '\A[a-z][a-z0-9-]{0,38}[a-z0-9]\z'
    Site         = '\A[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?\z'
    StartPage    = '\Ahttps://([a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?)(:[0-9]{1,5})?(/[^\s]*)?\z'
    Code         = '\A[a-z0-9-]{1,48}\z'
    Sha256       = '\A[0-9a-f]{64}\z'
    FirewallRule = '\Arise-[a-z0-9-]{1,100}\z'
    InstallDir   = '\AC:\\Program Files( \(x86\))?\\[^\\*?<>|"]+(\\[^\\*?<>|"]+)*\z'
    StartPath    = '\A[^\\/:*?<>|"][^:*?<>|"]*\z'
    VersionText  = '\A[A-Za-z0-9._+-]{1,40}\z'
    TenantId     = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
    NetworkName  = '\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z'
    Fqdn         = '\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?\z'
    Ipv4         = '\A(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}\z'
    KeywordId    = '\A\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}\z'
}

# Het netwerk van een examen (profielveld network.endpoints): de protocollen, doelen en poorten. Dezelfde waarden staan in
# profile.schema.json en in de C#-code van de shell; de poorten van het beheer en van het delen van bestanden zijn nooit toegestaan.
$script:RiseNetworkProtocols = @('http', 'https', 'tcp', 'udp')
$script:RiseNetworkPurposes = @('license', 'service')
$script:RiseForbiddenNetworkPorts = @(22, 23, 25, 53, 135, 137, 138, 139, 445, 3389, 5985, 5986)
$script:RiseMaxNetworkEndpoints = 20
$script:RiseMaxNetworkRules = 100

# Wat een IPv4-adres van een eindpunt met tcp of udp niet mag zijn: eerst het platform, dan de rest. Een adres in een van deze
# bereiken is geen openbaar internet. De waarden volgen RisePolicy.psm1 ($script:RiseNonPublicRanges) en profile.schema.json.
$script:RiseIpv4Classes = @(
    @{ Class = 'platform'; Net = '168.63.129.16'; Bits = 32; Text = 'de WireServer van Azure' },
    @{ Class = 'platform'; Net = '169.254.169.254'; Bits = 32; Text = 'de metadata-service van Azure' },
    @{ Class = 'link-local'; Net = '169.254.0.0'; Bits = 16; Text = 'een link-local-adres' },
    @{ Class = 'loopback'; Net = '127.0.0.0'; Bits = 8; Text = 'een loopback-adres' },
    @{ Class = 'private'; Net = '10.0.0.0'; Bits = 8; Text = 'een adres van een privenetwerk' },
    @{ Class = 'private'; Net = '172.16.0.0'; Bits = 12; Text = 'een adres van een privenetwerk' },
    @{ Class = 'private'; Net = '192.168.0.0'; Bits = 16; Text = 'een adres van een privenetwerk' },
    @{ Class = 'private'; Net = '100.64.0.0'; Bits = 10; Text = 'een adres uit het gedeelde bereik 100.64.0.0/10' },
    @{ Class = 'multicast'; Net = '224.0.0.0'; Bits = 4; Text = 'een multicast-adres' },
    @{ Class = 'reserved'; Net = '0.0.0.0'; Bits = 8; Text = 'een gereserveerd adres' },
    @{ Class = 'reserved'; Net = '240.0.0.0'; Bits = 4; Text = 'een gereserveerd adres' },
    @{ Class = 'reserved'; Net = '192.0.0.0'; Bits = 24; Text = 'een gereserveerd adres' },
    @{ Class = 'reserved'; Net = '192.0.2.0'; Bits = 24; Text = 'een adres uit een documentatiebereik' },
    @{ Class = 'reserved'; Net = '192.88.99.0'; Bits = 24; Text = 'een gereserveerd adres' },
    @{ Class = 'reserved'; Net = '198.18.0.0'; Bits = 15; Text = 'een adres uit het testbereik 198.18.0.0/15' },
    @{ Class = 'reserved'; Net = '198.51.100.0'; Bits = 24; Text = 'een adres uit een documentatiebereik' },
    @{ Class = 'reserved'; Net = '203.0.113.0'; Bits = 24; Text = 'een adres uit een documentatiebereik' }
)

# De hulpmiddelen voor toegankelijkheid die een profiel kan aanzetten (profielveld accessibility, plafond accessibility). Dezelfde
# namen staan in applocker.json (accessibilityId), in profile.schema.json en in ceiling.schema.json; een test houdt ze gelijk.
# utilman.exe en sethc.exe staan er bewust niet in: ze blijven altijd geweigerd.
$script:RiseAccessibilityIds = @('magnifier', 'narrator', 'osk')

# Ingebouwde platformapplicaties. Ze horen niet bij een pakket: het id staat in apps van het profiel en het pad en de
# naam staan hier vast. De shell toont ze en AppLocker staat het pad toe. Een pakket mag zo'n id niet gebruiken.
# Edge heeft geen argumenten van het profiel: de startpagina en de lijst met websites komen uit het beleid.
$script:RisePlatformApps = [ordered]@{
    edge = [pscustomobject]@{ Id = 'edge'; DisplayName = 'Microsoft Edge'; Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' }
}

function Get-RisePlatformApp {
    [CmdletBinding()]
    param([AllowNull()] $Id)
    if ($Id -isnot [string] -or -not $script:RisePlatformApps.Contains($Id)) { return $null }
    $app = $script:RisePlatformApps[$Id]
    if ($app.Id -cne $Id) { return $null }
    return $app
}

function Test-RisePlatformAppId {
    [CmdletBinding()]
    param([AllowNull()] $Id)
    return ($null -ne (Get-RisePlatformApp -Id $Id))
}

#region Paden, tijd en tekst

function Get-RiseRoot {
    [CmdletBinding()]
    param()
    return $script:RiseRoot
}

function Set-RiseRoot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $script:RiseRoot = $Path.TrimEnd('\')
}

function Get-RisePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Root', 'State', 'Logs', 'Policy', 'Packs', 'Bin', 'Vendor', 'ImageFile', 'ProfileFile',
            'FirstBootFile', 'AppliedFile', 'FirewallExpectedFile', 'FirewallSnapshotFile', 'AppLockerHashFile', 'CeilingFile', 'ManifestFile', 'BuildMarkerFile', 'EnforcementFile')]
        [string] $Name
    )
    $root = $script:RiseRoot
    switch ($Name) {
        'Root' { return $root }
        'State' { return [System.IO.Path]::Combine($root, 'state') }
        'Logs' { return [System.IO.Path]::Combine($root, 'logs') }
        'Policy' { return [System.IO.Path]::Combine($root, 'policy') }
        'Packs' { return [System.IO.Path]::Combine($root, 'packs') }
        'Bin' { return [System.IO.Path]::Combine($root, 'bin') }
        'Vendor' { return [System.IO.Path]::Combine($root, 'vendor') }
        'ImageFile' { return [System.IO.Path]::Combine($root, 'build-info.json') }
        'ProfileFile' { return [System.IO.Path]::Combine($root, 'state\profile.json') }
        'FirstBootFile' { return [System.IO.Path]::Combine($root, 'state\first-boot.json') }
        'AppliedFile' { return [System.IO.Path]::Combine($root, 'state\applied-profile.json') }
        'FirewallExpectedFile' { return [System.IO.Path]::Combine($root, 'state\firewall-expected.json') }
        'FirewallSnapshotFile' { return [System.IO.Path]::Combine($root, 'state\firewall-before.wfw') }
        'AppLockerHashFile' { return [System.IO.Path]::Combine($root, 'state\applocker.sha256') }
        'CeilingFile' { return [System.IO.Path]::Combine($root, 'policy\ceiling.json') }
        'ManifestFile' { return [System.IO.Path]::Combine($root, 'policy\manifest.json') }
        'BuildMarkerFile' { return [System.IO.Path]::Combine($root, 'state\build-vm.marker') }
        'EnforcementFile' { return [System.IO.Path]::Combine($root, 'state\enforcement.json') }
    }
}

function Get-RiseNativePath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Relative)
    $windows = $env:SystemRoot
    if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
    $folder = 'System32'
    if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { $folder = 'Sysnative' }
    return (Join-Path (Join-Path $windows $folder) $Relative)
}

function Format-RiseTime {
    [CmdletBinding()]
    param([datetime] $Time = [datetime]::UtcNow)
    return $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-RiseAscii {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string] $Text,
        [int] $MaxLength = 0,
        [switch] $KeepLineBreaks
    )
    if ($null -eq $Text) { return '' }
    $builder = New-Object System.Text.StringBuilder
    foreach ($character in $Text.ToCharArray()) {
        $code = [int] $character
        if ($code -ge 32 -and $code -le 126) {
            [void] $builder.Append($character)
        }
        elseif ($KeepLineBreaks -and ($code -eq 10 -or $code -eq 13)) {
            [void] $builder.Append($character)
        }
        elseif ($code -eq 9 -or $code -eq 10 -or $code -eq 13) {
            [void] $builder.Append(' ')
        }
        else {
            [void] $builder.Append('?')
        }
    }
    $result = $builder.ToString()
    if ($MaxLength -gt 0 -and $result.Length -gt $MaxLength) { $result = $result.Substring(0, $MaxLength) }
    return $result
}

function Add-RiseRedaction {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Secret)
    if (-not [string]::IsNullOrEmpty($Secret)) {
        $script:RiseRedactions = @($script:RiseRedactions) + @($Secret)
    }
}

function Clear-RiseRedaction {
    [CmdletBinding()]
    param()
    $script:RiseRedactions = @()
}

# Vervangt de opgegeven geheimen en alles wat op een JWT lijkt (het registratietoken is er
# waarschijnlijk een; het formaat is niet gedocumenteerd, dus dit is een extra vangnet).
function Protect-RiseText {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string] $Text,
        [string[]] $Redact = @()
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $secrets = @(@($Redact) + @($script:RiseRedactions) | Where-Object { -not [string]::IsNullOrEmpty($_) } |
            Sort-Object -Property Length -Descending)
    $result = $Text
    foreach ($secret in $secrets) {
        $result = $result.Replace([string] $secret, '<redacted>')
    }
    # Het patroon staat in twee stukken, zodat de bron zelf niet op een token lijkt.
    $result = [regex]::Replace($result, ('ey' + 'J[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]{2,}){1,2}'), '<redacted>')
    return $result
}

function Test-RiseMatch {
    [CmdletBinding()]
    param([AllowNull()] $Value, [Parameter(Mandatory)][string] $Pattern)
    if ($Value -isnot [string]) { return $false }
    return [regex]::IsMatch($Value, $Pattern)
}

#endregion

#region Logboek

# Fresh: het bestand begint leeg (wat een vorige run van dit script schreef, blijft er niet in staan). MaxBytes: de grens voor de omvang van het bestand
# (0 is geen grens), voor een logboek dat iemand in stukken ophaalt (acceptance.log). Boven de grens schrijft Write-RiseLog niets meer, op de regels met -Keep
# en de regels van niveau ERROR na (die mogen tot de grens zelf), en een keer een regel die zegt dat het logboek is afgekapt.
function Start-RiseLog {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name, [switch] $Fresh, [int] $MaxBytes = 0)
    $directory = Get-RisePath -Name Logs
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $script:RiseLogPath = Join-Path $directory ($Name + '.log')
    $script:RiseLogMaxBytes = [Math]::Max(0, $MaxBytes)
    $script:RiseLogBytes = 0
    $script:RiseLogCut = $false
    if ($Fresh) {
        [System.IO.File]::WriteAllText($script:RiseLogPath, '', [System.Text.Encoding]::ASCII)
    }
    elseif (Test-Path -LiteralPath $script:RiseLogPath -PathType Leaf) {
        $script:RiseLogBytes = [int64] (Get-Item -LiteralPath $script:RiseLogPath).Length
    }
}

function Stop-RiseLog {
    [CmdletBinding()]
    param()
    $script:RiseLogPath = $null
    $script:RiseLogMaxBytes = 0
    $script:RiseLogBytes = 0
    $script:RiseLogCut = $false
}

# Plain: de tekst zonder tijd en niveau ervoor (voor een logboek met veel korte regels). Keep: de regel hoort er altijd in, ook boven de grens van Start-RiseLog -MaxBytes.
# Level ATT is de regel van een poging van de aanvalstest (<tijd> [ATT] <id> ...); At is dan het moment waarop de poging begon (anders nu).
function Write-RiseLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string] $Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'ATT')][string] $Level = 'INFO',
        [string[]] $Redact = @(),
        [switch] $Plain,
        [switch] $Keep,
        [Nullable[datetime]] $At = $null
    )
    $text = ConvertTo-RiseAscii -Text (Protect-RiseText -Text $Message -Redact $Redact) -MaxLength 2000
    $line = $text
    if (-not $Plain) {
        $moment = [datetime]::UtcNow
        if ($null -ne $At) { $moment = [datetime] $At }
        $line = (Format-RiseTime -Time $moment) + ' [' + $Level + '] ' + $text
    }
    Write-Verbose $line
    if ($script:RiseLogPath) {
        $size = $line.Length + 2
        if ($script:RiseLogMaxBytes -gt 0) {
            $reserve = 200
            $limit = $script:RiseLogMaxBytes - $reserve
            if ($Keep -or $Level -ceq 'ERROR') { $limit = $script:RiseLogMaxBytes }
            if (($script:RiseLogBytes + $size) -gt $limit) {
                if (-not $script:RiseLogCut) {
                    $script:RiseLogCut = $true
                    $marker = 'log afgekapt: de grens van ' + $script:RiseLogMaxBytes + ' bytes is bereikt; verdere regels ontbreken'
                    try {
                        [System.IO.File]::AppendAllText($script:RiseLogPath, $marker + "`r`n", [System.Text.Encoding]::ASCII)
                        $script:RiseLogBytes += ($marker.Length + 2)
                    }
                    catch {
                        Write-Verbose 'logbestand niet beschreven'
                    }
                }
                return
            }
        }
        try {
            [System.IO.File]::AppendAllText($script:RiseLogPath, $line + "`r`n", [System.Text.Encoding]::ASCII)
            $script:RiseLogBytes += $size
        }
        catch {
            # Een logfout mag nooit de eerste start of de registratie breken.
            Write-Verbose 'logbestand niet beschreven'
        }
    }
}

#endregion

#region JSON, hashes en staat

function Read-RiseJson {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    if ((Get-Item -LiteralPath $Path).Length -gt 1048576) { throw 'json-too-large' }
    $text = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { throw 'json-empty' }
    try {
        return ($text | ConvertFrom-Json)
    }
    catch {
        throw 'json-invalid'
    }
}

function Write-RiseJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)] $InputObject,
        [int] $Depth = 6
    )
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = ConvertTo-RiseAscii -Text (ConvertTo-Json -InputObject $InputObject -Depth $Depth) -KeepLineBreaks
    $temporary = $Path + '.tmp'
    [System.IO.File]::WriteAllText($temporary, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        [System.IO.File]::Replace($temporary, $Path, [NullString]::Value)
    }
    else {
        [System.IO.File]::Move($temporary, $Path)
    }
}

function Get-RiseBytesSha256 {
    [CmdletBinding()]
    param([Parameter(Mandatory)][byte[]] $Bytes)
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $algorithm.ComputeHash($Bytes)
    }
    finally {
        $algorithm.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-RiseStringSha256 {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Text)
    return (Get-RiseBytesSha256 -Bytes ([System.Text.Encoding]::UTF8.GetBytes($Text)))
}

function Get-RiseFileSha256 {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $hash = $algorithm.ComputeHash($stream)
        }
        finally {
            $stream.Dispose()
        }
    }
    finally {
        $algorithm.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

# De gegevens van de imageversie uit C:\RISE\build-info.json (Install-Payload.ps1 van de build schrijft het).
function Get-RiseImageInfo {
    [CmdletBinding()]
    param([string] $Path)
    if (-not $Path) { $Path = Get-RisePath -Name ImageFile }
    $result = [pscustomobject]@{ ImageVersion = $null; WindowsBuild = $null }
    try {
        $data = Read-RiseJson -Path $Path
        if ($null -ne $data) {
            $version = Get-RisePropertyValue $data 'imageVersion'
            $build = Get-RisePropertyValue $data 'windowsBuild'
            if (Test-RiseMatch $version $script:RisePattern.VersionText) { $result.ImageVersion = $version }
            if (Test-RiseMatch $build $script:RisePattern.VersionText) { $result.WindowsBuild = $build }
        }
    }
    catch {
        Write-Verbose 'build-info.json onleesbaar'
    }
    return $result
}

#endregion

#region Eigenschappen van objecten

function Get-RisePropertyNames {
    [CmdletBinding()]
    param([AllowNull()] $Object)
    if ($null -eq $Object) { return @() }
    if ($Object -is [System.Collections.IDictionary]) {
        return @($Object.Keys | ForEach-Object { [string] $_ })
    }
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

function Test-RiseProperty {
    [CmdletBinding()]
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    foreach ($candidate in (Get-RisePropertyNames $Object)) {
        if ($candidate -ceq $Name) { return $true }
    }
    return $false
}

# Geeft de waarde zoals PowerShell dat gewoon doet: een lijst wordt uitgepakt. Zet er @() om
# als je een lijst verwacht. Voor het type van een eigenschap: gebruik Get-RisePropertyBox.
function Get-RisePropertyValue {
    [CmdletBinding()]
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    if (-not (Test-RiseProperty $Object $Name)) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    return $Object.PSObject.Properties[$Name].Value
}

# Geeft de eigenschap onaangetast, in een hashtable: Exists en Value. Een hashtable wordt niet
# uitgepakt, dus een lijst met een element of zonder elementen blijft een lijst.
function Get-RisePropertyBox {
    [CmdletBinding()]
    param([AllowNull()] $Object, [Parameter(Mandatory)][string] $Name)
    $exists = Test-RiseProperty $Object $Name
    $value = $null
    if ($exists) {
        if ($Object -is [System.Collections.IDictionary]) {
            $value = $Object[$Name]
        }
        else {
            $value = $Object.PSObject.Properties[$Name].Value
        }
    }
    return @{ Exists = $exists; Value = $value }
}

function Test-RiseObject {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $false }
    return (($Value -is [System.Collections.IDictionary]) -or ($Value -is [System.Management.Automation.PSCustomObject]))
}

function Test-RiseArray {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $false }
    return ($Value -is [System.Array])
}

#endregion

#region Validatie van profiel, plafond en pakket

function New-RiseValidation {
    [CmdletBinding()]
    param()
    return [pscustomobject]@{
        Reasons = (New-Object System.Collections.Generic.List[string])
        Details = (New-Object System.Collections.Generic.List[string])
    }
}

function Add-RiseReason {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Validation,
        [Parameter(Mandatory)][string] $Code,
        [string] $Detail = ''
    )
    if (-not $Validation.Reasons.Contains($Code)) { [void] $Validation.Reasons.Add($Code) }
    if ($Detail) {
        [void] $Validation.Details.Add($Code + ': ' + (ConvertTo-RiseAscii -Text $Detail -MaxLength 120))
    }
}

function Complete-RiseValidation {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Validation)
    return [pscustomobject]@{
        Valid   = ($Validation.Reasons.Count -eq 0)
        Reasons = [string[]] $Validation.Reasons.ToArray()
        Details = [string[]] $Validation.Details.ToArray()
    }
}

# Controleert een lijst met namen in een eigenschap van een object. Geeft de geldige waarden terug
# voor de vergelijking met het plafond.
function Test-RiseNameList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Validation,
        [AllowNull()] $Object,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $Pattern,
        [Parameter(Mandatory)][int] $MaxCount,
        [Parameter(Mandatory)][string] $TypeCode,
        [Parameter(Mandatory)][string] $CountCode,
        [Parameter(Mandatory)][string] $ItemCode,
        [Parameter(Mandatory)][string] $DuplicateCode
    )
    $valid = New-Object System.Collections.Generic.List[string]
    $box = Get-RisePropertyBox $Object $Name
    $list = $box.Value
    if (-not $box.Exists -or -not (Test-RiseArray $list)) {
        Add-RiseReason $Validation $TypeCode
        return , @()
    }
    if ($list.Count -gt $MaxCount) { Add-RiseReason $Validation $CountCode ('' + $list.Count) }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($item in $list) {
        if (-not (Test-RiseMatch $item $Pattern)) {
            Add-RiseReason $Validation $ItemCode ('' + $item)
            continue
        }
        if (-not $seen.Add([string] $item)) {
            Add-RiseReason $Validation $DuplicateCode ('' + $item)
            continue
        }
        [void] $valid.Add([string] $item)
    }
    return , ([string[]] $valid.ToArray())
}

function Test-RiseCeiling {
    [CmdletBinding()]
    param([AllowNull()] $Ceiling)
    $v = New-RiseValidation
    if (-not (Test-RiseObject $Ceiling)) {
        Add-RiseReason $v 'ceiling-null'
        return (Complete-RiseValidation $v)
    }
    foreach ($name in (Get-RisePropertyNames $Ceiling)) {
        if (@('schemaVersion', 'packs', 'sites', 'accessibility', 'examNetwork') -cnotcontains $name) { Add-RiseReason $v 'ceiling-unknown-property' $name }
    }
    $version = Get-RisePropertyValue $Ceiling 'schemaVersion'
    if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) { Add-RiseReason $v 'ceiling-schema-version' }

    # Staat het plafond eindpunten in het netwerk van het profiel toe (optioneel; zonder de eigenschap geldt none)?
    $examNetworkBox = Get-RisePropertyBox $Ceiling 'examNetwork'
    if ($examNetworkBox.Exists) {
        if (-not (Test-RiseObject $examNetworkBox.Value)) {
            Add-RiseReason $v 'ceiling-exam-network'
        }
        else {
            foreach ($examNetworkName in (Get-RisePropertyNames $examNetworkBox.Value)) {
                if ($examNetworkName -cne 'profileEndpoints') { Add-RiseReason $v 'ceiling-exam-network' $examNetworkName }
            }
            $profileEndpointsMode = Get-RisePropertyValue $examNetworkBox.Value 'profileEndpoints'
            if ($profileEndpointsMode -isnot [string] -or @('allow', 'none') -cnotcontains $profileEndpointsMode) {
                Add-RiseReason $v 'ceiling-exam-network' 'profileEndpoints'
            }
        }
    }

    # De hulpmiddelen voor toegankelijkheid die een profiel mag aanzetten (optioneel; zonder de eigenschap geen enkel).
    $accessibilityBox = Get-RisePropertyBox $Ceiling 'accessibility'
    if ($accessibilityBox.Exists) {
        $inner = New-RiseValidation
        $allowedIds = Test-RiseNameList -Validation $inner -Object $Ceiling -Name 'accessibility' -Pattern '\A[a-z]{1,16}\z' `
            -MaxCount 3 -TypeCode 'ceiling-accessibility' -CountCode 'ceiling-accessibility' -ItemCode 'ceiling-accessibility' -DuplicateCode 'ceiling-accessibility'
        foreach ($code in $inner.Reasons) { Add-RiseReason $v $code }
        foreach ($allowedId in $allowedIds) {
            if ($script:RiseAccessibilityIds -cnotcontains $allowedId) { Add-RiseReason $v 'ceiling-accessibility' $allowedId }
        }
    }

    $box = Get-RisePropertyBox $Ceiling 'packs'
    $packs = $box.Value
    if (-not $box.Exists -or -not (Test-RiseArray $packs) -or $packs.Count -gt 40) {
        Add-RiseReason $v 'ceiling-packs'
    }
    else {
        $packNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($pack in $packs) {
            if (-not (Test-RiseObject $pack)) { Add-RiseReason $v 'ceiling-pack'; continue }
            foreach ($name in (Get-RisePropertyNames $pack)) {
                if (@('name', 'apps') -cnotcontains $name) { Add-RiseReason $v 'ceiling-pack' $name }
            }
            $packName = Get-RisePropertyValue $pack 'name'
            if (-not (Test-RiseMatch $packName $script:RisePattern.PackName) -or -not $packNames.Add([string] $packName)) {
                Add-RiseReason $v 'ceiling-pack' ('' + $packName)
            }
            $inner = New-RiseValidation
            $packApps = Test-RiseNameList -Validation $inner -Object $pack -Name 'apps' -Pattern $script:RisePattern.AppId `
                -MaxCount 20 -TypeCode 'ceiling-apps' -CountCode 'ceiling-apps' -ItemCode 'ceiling-apps' -DuplicateCode 'ceiling-apps'
            foreach ($code in $inner.Reasons) { Add-RiseReason $v $code }
            foreach ($packApp in $packApps) {
                if (Test-RisePlatformAppId $packApp) { Add-RiseReason $v 'ceiling-app-reserved' $packApp }
            }
        }
    }
    $inner = New-RiseValidation
    [void] (Test-RiseNameList -Validation $inner -Object $Ceiling -Name 'sites' -Pattern $script:RisePattern.Site `
            -MaxCount 50 -TypeCode 'ceiling-sites' -CountCode 'ceiling-sites' -ItemCode 'ceiling-sites' -DuplicateCode 'ceiling-sites')
    foreach ($code in $inner.Reasons) { Add-RiseReason $v $code }
    return (Complete-RiseValidation $v)
}

# Staat het plafond eindpunten in het netwerk van het profiel toe (examNetwork.profileEndpoints)? Zonder examNetwork (een plafond
# van een oudere bouw) geldt none: de bouw schrijft de eigenschap altijd, dus een plafond zonder staat niets toe.
function Get-RiseExamNetworkMode {
    [CmdletBinding()]
    param([AllowNull()] $Ceiling)
    $box = Get-RisePropertyBox $Ceiling 'examNetwork'
    if (-not $box.Exists -or -not (Test-RiseObject $box.Value)) { return 'none' }
    $mode = Get-RisePropertyValue $box.Value 'profileEndpoints'
    if ($mode -is [string] -and $mode -ceq 'allow') { return 'allow' }
    return 'none'
}

# Het bereik van een IPv4-adres als {Class, Text}, of $null als het een gewoon openbaar adres is. De klasse is platform,
# link-local, loopback, private, multicast of reserved; Text is een korte omschrijving in gewone woorden.
function Get-RiseIpv4AddressClass {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Address)
    $octets = $Address.Split('.')
    if ($octets.Count -ne 4) { return $null }
    $value = [int64] 0
    foreach ($octet in $octets) { $value = ($value * 256) + [int64] $octet }
    foreach ($range in $script:RiseIpv4Classes) {
        $parts = ([string] $range.Net).Split('.')
        $base = [int64] 0
        foreach ($part in $parts) { $base = ($base * 256) + [int64] $part }
        $size = [int64] [math]::Pow(2, 32 - [int] $range.Bits)
        if ($value -ge $base -and $value -lt ($base + $size)) {
            return [pscustomobject]@{ Class = [string] $range.Class; Text = [string] $range.Text }
        }
    }
    return $null
}

# Controleert network.endpoints van het profiel en zet de redenen in $Validation. De codes beginnen met network- en de details
# zijn korte Nederlandse zinnen. Een eindpunt is een naam, een host (http en https: een openbare FQDN; tcp en udp: een enkel
# openbaar IPv4-adres), een protocol, een lijst poorten, een doel (license of service) en de applicaties uit apps van het
# profiel waarvan de programma's het mogen gebruiken. Geen jokertekens, geen prive-, loopback-, link-local-, multicast- of
# platformadres, geen beheerpoorten. Een FQDN bij tcp of udp kan de centrale Azure Firewall Basic niet toestaan: dat vraagt Standard
# (een besluit van de eigenaar), dus het profiel weigert het. Geeft het aantal eindpunten dat het profiel noemt.
function Test-RiseNetworkSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Validation,
        [AllowNull()] $Network,
        [AllowEmptyCollection()][string[]] $ProfileApps = @()
    )
    if (-not (Test-RiseObject $Network)) {
        Add-RiseReason $Validation 'network-type'
        return 0
    }
    foreach ($name in (Get-RisePropertyNames $Network)) {
        if ($name -cne 'endpoints') { Add-RiseReason $Validation 'network-property' $name }
    }
    $listBox = Get-RisePropertyBox $Network 'endpoints'
    if (-not $listBox.Exists -or -not (Test-RiseArray $listBox.Value)) {
        Add-RiseReason $Validation 'network-endpoints-type'
        return 0
    }
    $endpoints = $listBox.Value
    if ($endpoints.Count -gt $script:RiseMaxNetworkEndpoints) {
        Add-RiseReason $Validation 'network-endpoint-count' ('' + $endpoints.Count + ' eindpunten, hoogstens ' + $script:RiseMaxNetworkEndpoints)
    }
    $knownProperties = @('name', 'host', 'protocol', 'ports', 'purpose', 'apps')
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($endpoint in $endpoints) {
        if (-not (Test-RiseObject $endpoint)) {
            Add-RiseReason $Validation 'network-endpoint-type'
            continue
        }
        foreach ($property in (Get-RisePropertyNames $endpoint)) {
            if ($knownProperties -cnotcontains $property) { Add-RiseReason $Validation 'network-endpoint-property' $property }
        }
        $name = Get-RisePropertyValue $endpoint 'name'
        $label = '?'
        if (-not (Test-RiseMatch $name $script:RisePattern.NetworkName)) {
            Add-RiseReason $Validation 'network-endpoint-name' ('' + $name)
        }
        else {
            $label = [string] $name
            if (-not $seen.Add($label)) { Add-RiseReason $Validation 'network-endpoint-duplicate' $label }
        }

        $protocol = Get-RisePropertyValue $endpoint 'protocol'
        $protocolOk = ($protocol -is [string]) -and ($script:RiseNetworkProtocols -ccontains $protocol)
        if (-not $protocolOk) { Add-RiseReason $Validation 'network-endpoint-protocol' ($label + ': het protocol is http, https, tcp of udp') }
        $purpose = Get-RisePropertyValue $endpoint 'purpose'
        if (($purpose -isnot [string]) -or ($script:RiseNetworkPurposes -cnotcontains $purpose)) {
            Add-RiseReason $Validation 'network-endpoint-purpose' ($label + ': het doel is license of service')
        }

        $hostText = Get-RisePropertyValue $endpoint 'host'
        if ($protocolOk -and ($protocol -ceq 'http' -or $protocol -ceq 'https')) {
            if (($hostText -isnot [string]) -or $hostText.Length -gt 253 -or -not (Test-RiseMatch $hostText $script:RisePattern.Fqdn)) {
                Add-RiseReason $Validation 'network-host-fqdn' ($label + ': http en https vragen een openbare hostnaam in kleine letters (geen jokerteken, geen IP-adres)')
            }
        }
        elseif ($protocolOk) {
            if (($hostText -isnot [string]) -or $hostText.Length -eq 0) {
                Add-RiseReason $Validation 'network-host-ipv4' ($label + ': tcp en udp vragen een enkel openbaar IPv4-adres')
            }
            elseif (Test-RiseMatch $hostText $script:RisePattern.Fqdn) {
                Add-RiseReason $Validation 'network-host-fqdn-tcp-udp' ($label + ': een hostnaam bij tcp of udp kan alleen met Azure Firewall Standard (besluit van de eigenaar)')
            }
            elseif (-not (Test-RiseMatch $hostText $script:RisePattern.Ipv4) -or (@($hostText.Split('.') | Where-Object { [int] $_ -gt 255 }).Count -gt 0)) {
                Add-RiseReason $Validation 'network-host-ipv4' ($label + ': tcp en udp vragen een enkel openbaar IPv4-adres (geen blok, geen jokerteken)')
            }
            else {
                $class = Get-RiseIpv4AddressClass -Address $hostText
                if ($null -ne $class) {
                    Add-RiseReason $Validation ('network-address-' + $class.Class) ($label + ': ' + $hostText + ' is ' + $class.Text)
                }
            }
        }

        $portBox = Get-RisePropertyBox $endpoint 'ports'
        if (-not $portBox.Exists -or -not (Test-RiseArray $portBox.Value) -or $portBox.Value.Count -lt 1 -or $portBox.Value.Count -gt 8) {
            Add-RiseReason $Validation 'network-endpoint-ports' ($label + ': een tot acht poorten')
        }
        else {
            $seenPorts = New-Object 'System.Collections.Generic.HashSet[int64]'
            foreach ($port in $portBox.Value) {
                if ((($port -isnot [int]) -and ($port -isnot [long])) -or $port -lt 1 -or $port -gt 65535) {
                    Add-RiseReason $Validation 'network-endpoint-ports' ($label + ': een poort is een getal van 1 tot en met 65535')
                    continue
                }
                if (-not $seenPorts.Add([int64] $port)) { Add-RiseReason $Validation 'network-endpoint-ports' ($label + ': poort ' + $port + ' staat dubbel') }
                if ($script:RiseForbiddenNetworkPorts -contains [int] $port) {
                    Add-RiseReason $Validation 'network-endpoint-port-forbidden' ($label + ': poort ' + $port + ' is niet toegestaan')
                }
            }
        }

        $appBox = Get-RisePropertyBox $endpoint 'apps'
        if (-not $appBox.Exists -or -not (Test-RiseArray $appBox.Value) -or $appBox.Value.Count -lt 1 -or $appBox.Value.Count -gt 8) {
            Add-RiseReason $Validation 'network-endpoint-apps' ($label + ': een tot acht applicaties')
        }
        else {
            $seenApps = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
            foreach ($appId in $appBox.Value) {
                if (-not (Test-RiseMatch $appId $script:RisePattern.AppId) -or -not $seenApps.Add([string] $appId)) {
                    Add-RiseReason $Validation 'network-endpoint-apps' ($label + ': een applicatie-id klopt niet of staat dubbel')
                    continue
                }
                if ($ProfileApps -cnotcontains [string] $appId) {
                    Add-RiseReason $Validation 'network-app-not-in-profile' ($label + ': ' + $appId + ' staat niet in apps van het profiel')
                }
            }
        }
    }
    return $endpoints.Count
}

# De startpagina is een https-adres met de standaardpoort (de code van RisePolicy weigert een andere poort).
# De functie geeft de host terug; of die in sites staat, controleert Test-RiseProfile.
function Get-RiseStartPageInfo {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    $result = [pscustomobject]@{ Valid = $false; HostName = $null }
    if ($Value -isnot [string] -or $Value.Length -gt 2048) { return $result }
    $match = [regex]::Match($Value, $script:RisePattern.StartPage)
    if (-not $match.Success) { return $result }
    $port = $match.Groups[3].Value
    if ($port.Length -gt 0 -and $port -cne ':443') { return $result }
    $result.Valid = $true
    $result.HostName = $match.Groups[1].Value
    return $result
}

# De startpagina van het profiel, of $null als het profiel er geen heeft.
function Get-RiseProfileStartPage {
    [CmdletBinding()]
    param([AllowNull()] $Profile)
    $box = Get-RisePropertyBox $Profile 'startPage'
    if (-not $box.Exists -or $box.Value -isnot [string] -or $box.Value.Length -eq 0) { return $null }
    return [string] $box.Value
}

# De id's van de hulpmiddelen voor toegankelijkheid die het profiel aanzet (de waarde true), gesorteerd; leeg als het profiel er niets over zegt of het veld
# niet klopt (Test-RiseProfile weigert zo'n profiel). Een id dat geen hulpmiddel is, telt niet mee.
function Get-RiseProfileAccessibility {
    [CmdletBinding()]
    param([AllowNull()] $Profile)
    $box = Get-RisePropertyBox $Profile 'accessibility'
    $on = New-Object System.Collections.Generic.List[string]
    if ($box.Exists -and (Test-RiseObject $box.Value)) {
        foreach ($name in (Get-RisePropertyNames $box.Value)) {
            if ($script:RiseAccessibilityIds -cnotcontains $name) { continue }
            if ((Get-RisePropertyValue $box.Value $name) -is [bool] -and (Get-RisePropertyValue $box.Value $name)) { [void] $on.Add($name) }
        }
    }
    return , ([string[]] @($on.ToArray() | Sort-Object))
}

# Het profiel kan alleen versmallen: alles moet in het plafond staan, en een applicatie hoort
# bij een pakket dat zelf in het profiel staat. Argumenten bestaan niet: elke eigenschap die
# niet in het schema staat, wordt geweigerd. De startpagina (optioneel) moet een host uit sites hebben.
# Het tenantId (optioneel) is het Entra-tenant waarin de VM moet zijn gejoind; first-boot.ps1 vergelijkt het.
# accessibility (optioneel) zet hulpmiddelen voor toegankelijkheid aan (osk, narrator, magnifier: true of false, standaard uit);
# true mag alleen als het plafond het hulpmiddel noemt, en utilman en sethc bestaan hier niet.
function Test-RiseProfile {
    [CmdletBinding()]
    param([AllowNull()] [object] $Profile, [AllowNull()] [object] $Ceiling)
    $v = New-RiseValidation
    if (-not (Test-RiseObject $Profile)) {
        Add-RiseReason $v 'profile-null'
        return (Complete-RiseValidation $v)
    }
    $known = @('schemaVersion', 'profileId', 'packs', 'apps', 'sites', 'startPage', 'tenantId', 'accessibility', 'network')
    foreach ($name in (Get-RisePropertyNames $Profile)) {
        if ($known -cnotcontains $name) {
            if ($name -match '(?i)arg|command|cmdline|param|option|env|script') {
                Add-RiseReason $v 'argument-property' $name
            }
            else {
                Add-RiseReason $v 'unknown-property' $name
            }
        }
    }
    $version = Get-RisePropertyValue $Profile 'schemaVersion'
    if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) { Add-RiseReason $v 'schema-version' }
    if (-not (Test-RiseMatch (Get-RisePropertyValue $Profile 'profileId') $script:RisePattern.ProfileId)) { Add-RiseReason $v 'profile-id' }

    $packs = Test-RiseNameList -Validation $v -Object $Profile -Name 'packs' -Pattern $script:RisePattern.PackName `
        -MaxCount 20 -TypeCode 'packs-type' -CountCode 'pack-count' -ItemCode 'pack-name' -DuplicateCode 'pack-duplicate'
    $apps = Test-RiseNameList -Validation $v -Object $Profile -Name 'apps' -Pattern $script:RisePattern.AppId `
        -MaxCount 40 -TypeCode 'apps-type' -CountCode 'app-count' -ItemCode 'app-id' -DuplicateCode 'app-duplicate'
    $sites = Test-RiseNameList -Validation $v -Object $Profile -Name 'sites' -Pattern $script:RisePattern.Site `
        -MaxCount 20 -TypeCode 'sites-type' -CountCode 'site-count' -ItemCode 'site-name' -DuplicateCode 'site-duplicate'

    $startBox = Get-RisePropertyBox $Profile 'startPage'
    if ($startBox.Exists) {
        $startInfo = Get-RiseStartPageInfo $startBox.Value
        if (-not $startInfo.Valid) {
            Add-RiseReason $v 'start-page'
        }
        elseif ($sites -cnotcontains $startInfo.HostName) {
            Add-RiseReason $v 'start-page-outside-sites' $startInfo.HostName
        }
    }
    $tenantBox = Get-RisePropertyBox $Profile 'tenantId'
    if ($tenantBox.Exists -and -not (Test-RiseMatch $tenantBox.Value $script:RisePattern.TenantId)) { Add-RiseReason $v 'tenant-id' }

    # accessibility: een object met alleen osk, narrator en magnifier (elk true of false). Een andere naam (utilman, sethc) of een andere waarde is een fout.
    $accessibilityOn = New-Object System.Collections.Generic.List[string]
    $accessibilityBox = Get-RisePropertyBox $Profile 'accessibility'
    if ($accessibilityBox.Exists) {
        if (-not (Test-RiseObject $accessibilityBox.Value)) {
            Add-RiseReason $v 'accessibility-type'
        }
        else {
            foreach ($accessibilityName in (Get-RisePropertyNames $accessibilityBox.Value)) {
                if ($script:RiseAccessibilityIds -cnotcontains $accessibilityName) { Add-RiseReason $v 'accessibility-unknown' $accessibilityName; continue }
                $accessibilityValue = Get-RisePropertyValue $accessibilityBox.Value $accessibilityName
                if ($accessibilityValue -isnot [bool]) { Add-RiseReason $v 'accessibility-value' $accessibilityName; continue }
                if ($accessibilityValue) { [void] $accessibilityOn.Add($accessibilityName) }
            }
        }
    }

    $ceilingCheck = Test-RiseCeiling -Ceiling $Ceiling
    if (-not $ceilingCheck.Valid) {
        Add-RiseReason $v 'ceiling-invalid' ($ceilingCheck.Reasons -join ',')
        return (Complete-RiseValidation $v)
    }
    # Het netwerk van het examen: de vorm eerst (de applicaties moeten in apps van het profiel staan), dan of het plafond eindpunten toestaat.
    $networkBox = Get-RisePropertyBox $Profile 'network'
    if ($networkBox.Exists) {
        $declaredEndpoints = Test-RiseNetworkSection -Validation $v -Network $networkBox.Value -ProfileApps $apps
        if ($declaredEndpoints -gt 0 -and (Get-RiseExamNetworkMode -Ceiling $Ceiling) -cne 'allow') {
            Add-RiseReason $v 'network-not-allowed' 'het plafond van dit image staat geen eindpunten in het profiel toe'
        }
    }
    $ceilingAccessibility = @((Get-RisePropertyBox $Ceiling 'accessibility').Value | ForEach-Object { [string] $_ })
    foreach ($accessibilityId in $accessibilityOn) {
        if ($ceilingAccessibility -cnotcontains $accessibilityId) { Add-RiseReason $v 'accessibility-outside-ceiling' $accessibilityId }
    }
    $ceilingPacks = @{}
    $ceilingPackList = (Get-RisePropertyBox $Ceiling 'packs').Value
    foreach ($pack in $ceilingPackList) {
        $packApps = (Get-RisePropertyBox $pack 'apps').Value
        $ceilingPacks[[string] (Get-RisePropertyValue $pack 'name')] = @($packApps | ForEach-Object { [string] $_ })
    }
    $ceilingSiteList = (Get-RisePropertyBox $Ceiling 'sites').Value
    $ceilingSites = @($ceilingSiteList | ForEach-Object { [string] $_ })
    foreach ($pack in $packs) {
        if (-not $ceilingPacks.ContainsKey($pack)) { Add-RiseReason $v 'pack-outside-ceiling' $pack }
    }
    foreach ($app in $apps) {
        # Een platformapplicatie (Edge) hoort bij geen pakket. Ze mag alleen als het plafond websites heeft en het
        # profiel er zelf ook kiest: Edge zonder websites heeft niets om te tonen.
        if (Test-RisePlatformAppId $app) {
            if ($ceilingSites.Count -eq 0) { Add-RiseReason $v 'app-outside-ceiling' $app }
            elseif ($sites.Count -eq 0) { Add-RiseReason $v 'edge-without-sites' $app }
            continue
        }
        $owners = @($ceilingPacks.Keys | Where-Object { $ceilingPacks[$_] -ccontains $app })
        if ($owners.Count -eq 0) {
            Add-RiseReason $v 'app-outside-ceiling' $app
        }
        elseif (@($owners | Where-Object { $packs -ccontains $_ }).Count -eq 0) {
            Add-RiseReason $v 'app-pack-missing' $app
        }
    }
    foreach ($site in $sites) {
        if ($ceilingSites -cnotcontains $site) { Add-RiseReason $v 'site-outside-ceiling' $site }
    }
    return (Complete-RiseValidation $v)
}

function Test-RiseRelativeSegments {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    foreach ($segment in ($Path -split '[\\/]')) {
        if ($segment -eq '' -or $segment -eq '.' -or $segment -eq '..') { return $false }
    }
    return $true
}

# Controleert alleen wat de VM van een pack.json gebruikt. De volledige controle tegen
# pack.schema.json doet de pakkettoets in de pipeline.
function Test-RisePack {
    [CmdletBinding()]
    param([AllowNull()] $Pack, [string] $ExpectedName)
    $v = New-RiseValidation
    if (-not (Test-RiseObject $Pack)) {
        Add-RiseReason $v 'pack-null'
        return (Complete-RiseValidation $v)
    }
    $version = Get-RisePropertyValue $Pack 'schemaVersion'
    if (-not (($version -is [int] -or $version -is [long]) -and $version -eq 1)) { Add-RiseReason $v 'pack-schema-version' }
    $name = Get-RisePropertyValue $Pack 'name'
    if (-not (Test-RiseMatch $name $script:RisePattern.PackName)) { Add-RiseReason $v 'pack-name' }
    elseif ($ExpectedName -and ($name -cne $ExpectedName)) { Add-RiseReason $v 'pack-name-mismatch' }
    $installDir = Get-RisePropertyValue $Pack 'installDir'
    if (-not (Test-RiseMatch $installDir $script:RisePattern.InstallDir) -or
        -not (Test-RiseRelativeSegments ($installDir.Substring(3)))) {
        Add-RiseReason $v 'pack-install-dir'
    }
    $startBox = Get-RisePropertyBox $Pack 'startFiles'
    $startFiles = $startBox.Value
    if (-not $startBox.Exists -or -not (Test-RiseArray $startFiles) -or $startFiles.Count -lt 1 -or $startFiles.Count -gt 20) {
        Add-RiseReason $v 'pack-start-files'
    }
    else {
        $ids = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($start in $startFiles) {
            if (-not (Test-RiseObject $start)) { Add-RiseReason $v 'pack-start-files'; continue }
            $id = Get-RisePropertyValue $start 'id'
            if (-not (Test-RiseMatch $id $script:RisePattern.AppId)) { Add-RiseReason $v 'pack-start-id' }
            elseif (Test-RisePlatformAppId $id) { Add-RiseReason $v 'pack-start-id-reserved' $id }
            elseif (-not $ids.Add([string] $id)) { Add-RiseReason $v 'pack-start-duplicate' $id }
            $path = Get-RisePropertyValue $start 'path'
            if (-not (Test-RiseMatch $path $script:RisePattern.StartPath) -or -not (Test-RiseRelativeSegments $path)) {
                Add-RiseReason $v 'pack-start-path'
            }
            $display = Get-RisePropertyValue $start 'displayName'
            if (($display -isnot [string]) -or $display.Length -lt 1 -or $display.Length -gt 60) { Add-RiseReason $v 'pack-start-name' }
            $argumentBox = Get-RisePropertyBox $start 'arguments'
            if ($argumentBox.Exists) {
                $arguments = $argumentBox.Value
                $argumentsOk = (Test-RiseArray $arguments) -and $arguments.Count -le 20
                if ($argumentsOk) {
                    foreach ($argument in $arguments) {
                        if (($argument -isnot [string]) -or $argument.Length -gt 200) { $argumentsOk = $false }
                    }
                }
                if (-not $argumentsOk) { Add-RiseReason $v 'pack-start-args' }
            }
        }
    }
    return (Complete-RiseValidation $v)
}

function Read-RisePack {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [string] $ExpectedName)
    $pack = Read-RiseJson -Path $Path
    if ($null -eq $pack) { throw 'pack-missing' }
    $check = Test-RisePack -Pack $pack -ExpectedName $ExpectedName
    if (-not $check.Valid) { throw ('pack-invalid-' + $check.Reasons[0]) }
    return $pack
}

# Zoekt bij elk id van het profiel het vaste startbestand in pack.json. Het profiel levert
# alleen id's; pad en argumenten komen uit het pakket. Een platformapplicatie (Edge) heeft een vast pad en geen pakket.
function Resolve-RiseProfileApps {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Profile,
        [Parameter(Mandatory)] $Ceiling
    )
    $errors = New-Object System.Collections.Generic.List[string]
    $apps = New-Object System.Collections.Generic.List[object]
    $packs = @{}
    $profilePackList = (Get-RisePropertyBox $Profile 'packs').Value
    $profilePacks = @($profilePackList | ForEach-Object { [string] $_ })
    foreach ($name in $profilePacks) {
        $path = Join-Path (Join-Path (Get-RisePath -Name Packs) $name) 'pack.json'
        try {
            $packs[$name] = Read-RisePack -Path $path -ExpectedName $name
        }
        catch {
            [void] $errors.Add(('' + $_.Exception.Message))
        }
    }
    $owners = @{}
    $ceilingPackList = (Get-RisePropertyBox $Ceiling 'packs').Value
    foreach ($ceilingPack in $ceilingPackList) {
        $ceilingName = [string] (Get-RisePropertyValue $ceilingPack 'name')
        $ceilingApps = (Get-RisePropertyBox $ceilingPack 'apps').Value
        foreach ($app in $ceilingApps) {
            if (-not $owners.ContainsKey([string] $app)) { $owners[[string] $app] = New-Object System.Collections.Generic.List[string] }
            [void] $owners[[string] $app].Add($ceilingName)
        }
    }
    $profileAppList = (Get-RisePropertyBox $Profile 'apps').Value
    foreach ($app in $profileAppList) {
        $platform = Get-RisePlatformApp -Id $app
        if ($null -ne $platform) {
            [void] $apps.Add([pscustomobject]@{
                    id          = [string] $platform.Id
                    pack        = ''
                    installDir  = [System.IO.Path]::GetDirectoryName($platform.Path)
                    path        = [System.IO.Path]::GetFileName($platform.Path)
                    fullPath    = [string] $platform.Path
                    displayName = [string] $platform.DisplayName
                    arguments   = [string[]] @()
                    platform    = $true
                })
            continue
        }
        $owner = $null
        if ($owners.ContainsKey([string] $app)) {
            $owner = @($owners[[string] $app] | Where-Object { $profilePacks -ccontains $_ } | Select-Object -First 1)
        }
        if ($null -eq $owner -or $owner.Count -eq 0 -or -not $packs.ContainsKey([string] $owner[0])) {
            [void] $errors.Add('app-pack-missing')
            continue
        }
        $pack = $packs[[string] $owner[0]]
        $startFiles = (Get-RisePropertyBox $pack 'startFiles').Value
        $start = @($startFiles | Where-Object { (Get-RisePropertyValue $_ 'id') -ceq $app })
        if ($start.Count -ne 1) {
            [void] $errors.Add('app-not-in-pack')
            continue
        }
        $installDir = [string] (Get-RisePropertyValue $pack 'installDir')
        $relative = ([string] (Get-RisePropertyValue $start[0] 'path')).Replace('/', '\')
        try {
            $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($installDir, $relative))
        }
        catch {
            [void] $errors.Add('start-path-escape')
            continue
        }
        if (-not $full.StartsWith($installDir.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            [void] $errors.Add('start-path-escape')
            continue
        }
        $arguments = @()
        $argumentBox = Get-RisePropertyBox $start[0] 'arguments'
        if ($argumentBox.Exists) {
            $arguments = @($argumentBox.Value | ForEach-Object { [string] $_ })
        }
        [void] $apps.Add([pscustomobject]@{
                id          = [string] $app
                pack        = [string] $owner[0]
                installDir  = $installDir
                path        = $relative
                fullPath    = $full
                displayName = [string] (Get-RisePropertyValue $start[0] 'displayName')
                arguments   = [string[]] $arguments
                platform    = $false
            })
    }
    return [pscustomobject]@{
        Ok     = ($errors.Count -eq 0)
        Apps   = @($apps.ToArray())
        Packs  = $packs
        Errors = [string[]] $errors.ToArray()
    }
}

# De kindprocessen van een pakket (pack.json, children) als volledige paden. Een pad is volledig en staat in
# installDir, of is relatief aan installDir. Alleen .exe en .com tellen mee: AppLocker beoordeelt alleen programma's.
function Get-RisePackChildren {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Pack)
    $installDir = [string] (Get-RisePropertyValue $Pack 'installDir')
    $box = Get-RisePropertyBox $Pack 'children'
    if (-not $box.Exists -or $null -eq $box.Value) { return , @() }
    if (-not (Test-RiseArray $box.Value)) { throw 'pack-children' }
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($child in $box.Value) {
        $path = Get-RisePropertyValue $child 'path'
        if (-not (Test-RiseObject $child) -or ($path -isnot [string]) -or $path.Length -lt 1 -or $path.Length -gt 260) { throw 'pack-children' }
        $text = $path.Replace('/', '\')
        try {
            if ($text -match '\A[A-Za-z]:\\') { $full = [System.IO.Path]::GetFullPath($text) }
            else { $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($installDir, $text)) }
        }
        catch {
            throw 'child-outside-install-dir'
        }
        if (-not $full.StartsWith($installDir.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) { throw 'child-outside-install-dir' }
        if ($full -match '(?i)\.(exe|com)\z') {
            if (-not $paths.Contains($full)) { [void] $paths.Add($full) }
        }
    }
    return , ([string[]] $paths.ToArray())
}

# De lijst voor Get-RiseAppLockerXml -Apps: het startbestand van elke applicatie van het profiel en de kindprocessen
# van de pakketten waaruit het profiel een applicatie kiest. Het profiel kiest alleen id's; de paden komen uit pack.json.
function Get-RiseAppLockerApps {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Resolved)
    $apps = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $packsWithApps = New-Object System.Collections.Generic.List[string]
    foreach ($app in @($Resolved.Apps)) {
        if ($seen.Add([string] $app.fullPath)) { [void] $apps.Add([pscustomobject]@{ Path = [string] $app.fullPath }) }
        if ($app.pack -and -not $packsWithApps.Contains([string] $app.pack)) { [void] $packsWithApps.Add([string] $app.pack) }
    }
    foreach ($packName in $packsWithApps) {
        foreach ($child in (Get-RisePackChildren -Pack $Resolved.Packs[$packName])) {
            if ($seen.Add([string] $child)) { [void] $apps.Add([pscustomobject]@{ Path = [string] $child }) }
        }
    }
    return , @($apps.ToArray())
}

# Op de VM moeten de startbestanden van de applicaties van het profiel en de kindprocessen van hun pakket bestaan.
function Get-RisePackStatus {
    [CmdletBinding()]
    param(
        [AllowNull()] $Profile,
        [AllowNull()] $Ceiling,
        [scriptblock] $PathTester
    )
    if ($null -eq $PathTester) {
        $PathTester = { param($Path, $Type) Test-Path -LiteralPath $Path -PathType $Type }
    }
    $results = New-Object System.Collections.Generic.List[object]
    if (-not (Test-RiseObject $Profile) -or -not (Test-RiseObject $Ceiling)) { return , @() }
    $resolved = Resolve-RiseProfileApps -Profile $Profile -Ceiling $Ceiling
    $profilePackList = (Get-RisePropertyBox $Profile 'packs').Value
    foreach ($name in $profilePackList) {
        $ok = $resolved.Packs.ContainsKey([string] $name)
        if ($ok) {
            $ok = [bool] (& $PathTester ([string] (Get-RisePropertyValue $resolved.Packs[[string] $name] 'installDir')) 'Container')
        }
        if ($ok) {
            foreach ($app in @($resolved.Apps | Where-Object { $_.pack -ceq $name })) {
                if (-not [bool] (& $PathTester $app.fullPath 'Leaf')) { $ok = $false }
            }
        }
        if ($ok) {
            try {
                foreach ($child in (Get-RisePackChildren -Pack $resolved.Packs[[string] $name])) {
                    if (-not [bool] (& $PathTester $child 'Leaf')) { $ok = $false }
                }
            }
            catch {
                $ok = $false
            }
        }
        [void] $results.Add([pscustomobject]@{ Name = [string] $name; Ok = $ok })
    }
    if (-not $resolved.Ok) {
        [void] $results.Add([pscustomobject]@{ Name = '(apps)'; Ok = $false })
    }
    return , @($results.ToArray())
}

# De platformapplicaties van het profiel (Edge) moeten op hun vaste pad staan. Ze horen bij geen pakket.
function Get-RisePlatformAppStatus {
    [CmdletBinding()]
    param([AllowNull()] $Profile, [scriptblock] $PathTester)
    if ($null -eq $PathTester) {
        $PathTester = { param($Path, $Type) Test-Path -LiteralPath $Path -PathType $Type }
    }
    $results = New-Object System.Collections.Generic.List[object]
    if (-not (Test-RiseObject $Profile)) { return , @() }
    foreach ($app in @((Get-RisePropertyBox $Profile 'apps').Value)) {
        $platform = Get-RisePlatformApp -Id $app
        if ($null -eq $platform) { continue }
        [void] $results.Add([pscustomobject]@{ Name = [string] $platform.Id; Ok = [bool] (& $PathTester ([string] $platform.Path) 'Leaf') })
    }
    return , @($results.ToArray())
}

#endregion

#region Beschermde paden

# Een pad onder Program Files is geen bewijs dat een student een programma niet kan vervangen: een map kan een
# koppeling (junction of symbolische koppeling) naar een andere plek zijn, en een bestand of map kan schrijfrechten hebben
# voor gebruikers. AppLocker staat een programma toe op pad. apply-profile.ps1 controleert daarom voor elk startbestand en
# kindproces dat het bestand en elke map tot en met Program Files (1) geen koppeling is, (2) geen schrijf-, wijzig-,
# eigenaar- of rechtenrecht geeft aan Everyone, Authenticated Users, Users en de groepen waar een student bij hoort, en
# (3) een eigenaar heeft die SYSTEM, Administrators of TrustedInstaller is (de eigenaar mag altijd de rechten wijzigen).
$script:RiseBroadPrincipals = [ordered]@{
    'S-1-1-0'      = 'Everyone'
    'S-1-5-11'     = 'Authenticated Users'
    'S-1-5-32-545' = 'Users'
    'S-1-5-4'      = 'Interactive'
    'S-1-5-14'     = 'Remote Interactive Logon'
    'S-1-5-32-555' = 'Remote Desktop Users'
}

# FileSystemRights: GenericAll, GenericWrite, TakeOwnership, ChangePermissions, Delete, WriteAttributes,
# DeleteSubdirectoriesAndFiles, WriteExtendedAttributes, AppendData (maakt een map) en WriteData (maakt een bestand).
$script:RiseWriteRightsMask = (0x10000000 -bor 0x40000000 -bor 0x80000 -bor 0x40000 -bor 0x10000 -bor 0x100 -bor 0x40 -bor 0x10 -bor 0x4 -bor 0x2)

# De eigenaren die geen probleem zijn. De SID van TrustedInstaller wordt op de machine opgezocht (een keer per sessie: het opzoeken kost tientallen milliseconden).
$script:RiseTrustedInstallerSid = $null
function Get-RiseTrustedInstallerSid {
    [CmdletBinding()]
    param()
    if ($null -eq $script:RiseTrustedInstallerSid) {
        try {
            $account = New-Object System.Security.Principal.NTAccount('NT SERVICE\TrustedInstaller')
            $script:RiseTrustedInstallerSid = $account.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch {
            Write-Verbose 'TrustedInstaller is niet op te zoeken'
        }
    }
    return $script:RiseTrustedInstallerSid
}

function Get-RiseTrustedOwnerSids {
    [CmdletBinding()]
    param()
    $sids = New-Object System.Collections.Generic.List[string]
    [void] $sids.Add('S-1-5-18')
    [void] $sids.Add('S-1-5-32-544')
    $installer = Get-RiseTrustedInstallerSid
    if ($installer) { [void] $sids.Add([string] $installer) }
    return , ([string[]] $sids.ToArray())
}

# De gegevens van een bestand of map voor Test-RiseProtectedPath: bestaat het, is het een koppeling, wie is de eigenaar
# en welke toestemmingsregels (Allow) heeft het. Rights is het toegangsmasker; InheritOnly betekent dat de regel alleen
# voor onderliggende bestanden en mappen geldt en niet voor dit pad zelf. Dit is de standaardprovider; een test geeft
# een eigen provider mee.
function Get-RisePathSecurity {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $isDirectory = [System.IO.Directory]::Exists($Path)
    if (-not $isDirectory -and -not [System.IO.File]::Exists($Path)) {
        return [pscustomobject]@{ Path = $Path; Exists = $false; IsDirectory = $false; ReparsePoint = $false; Owner = $null; Rules = @() }
    }
    $attributes = [System.IO.File]::GetAttributes($Path)
    $reparse = (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    if ($isDirectory) { $security = (New-Object System.IO.DirectoryInfo($Path)).GetAccessControl() }
    else { $security = (New-Object System.IO.FileInfo($Path)).GetAccessControl() }
    $owner = $null
    $ownerIdentity = $security.GetOwner([System.Security.Principal.SecurityIdentifier])
    if ($null -ne $ownerIdentity) { $owner = $ownerIdentity.Value }
    $rules = New-Object System.Collections.Generic.List[object]
    foreach ($rule in $security.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        $inheritOnly = (($rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) -ne 0)
        [void] $rules.Add([pscustomobject]@{ Sid = [string] $rule.IdentityReference.Value; Rights = [int] $rule.FileSystemRights; InheritOnly = $inheritOnly })
    }
    return [pscustomobject]@{ Path = $Path; Exists = $true; IsDirectory = $isDirectory; ReparsePoint = $reparse; Owner = $owner; Rules = @($rules.ToArray()) }
}

# De map Program Files waaronder een pad staat (C:\Program Files of C:\Program Files (x86)), of $null.
function Get-RiseProtectedRoot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $match = [regex]::Match($Path, '\A(?i:C:\\Program Files( \(x86\))?)(?=\\)')
    if ($match.Success) { return $match.Value }
    return $null
}

# Controleert een bestand en elke map erboven tot en met Root. Zonder Root is dat C:\Program Files of
# C:\Program Files (x86), volgens het pad. Provider (een scriptblock met param($Path) dat Get-RisePathSecurity nabootst)
# en TrustedOwner (extra eigenaren, alleen voor tests) bestaan voor tests. Het resultaat heeft Ok en Problems; een
# probleem is een korte tekst als writable:Users:<pad>, reparse:<pad>, owner:<sid>:<pad>, missing:<pad> of outside-root:<pad>.
function Test-RiseProtectedPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path,
        [string] $Root,
        [scriptblock] $Provider,
        [string[]] $TrustedOwner = @()
    )
    if ($null -eq $Provider) { $Provider = { param($Item) Get-RisePathSecurity -Path $Item } }
    $problems = New-Object System.Collections.Generic.List[string]
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not $Root) { $Root = Get-RiseProtectedRoot -Path $full }
    $rootFull = $null
    if ($Root) { $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\') }
    if (-not $rootFull -or -not $full.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        [void] $problems.Add('outside-root:' + $full)
        return [pscustomobject]@{ Ok = $false; Problems = [string[]] $problems.ToArray() }
    }
    $trusted = New-Object System.Collections.Generic.List[string]
    foreach ($sid in (Get-RiseTrustedOwnerSids)) { [void] $trusted.Add([string] $sid) }
    foreach ($sid in @($TrustedOwner)) { [void] $trusted.Add([string] $sid) }
    $current = $full
    while ($true) {
        $info = & $Provider $current
        if (-not [bool] (Get-RiseAnyProperty $info @('Exists'))) {
            # Een pad dat er niet is, valt niet te beschermen; het eerste ontbrekende pad stopt de controle.
            [void] $problems.Add('missing:' + $current)
            break
        }
        else {
            if ([bool] (Get-RiseAnyProperty $info @('ReparsePoint'))) { [void] $problems.Add('reparse:' + $current) }
            $owner = [string] (Get-RiseAnyProperty $info @('Owner'))
            if ($owner -cnotin $trusted) {
                if (-not $owner) { $owner = 'unknown' }
                [void] $problems.Add('owner:' + $owner + ':' + $current)
            }
            foreach ($rule in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $info @('Rules')))) {
                if ([bool] (Get-RiseAnyProperty $rule @('InheritOnly'))) { continue }
                $sid = [string] (Get-RiseAnyProperty $rule @('Sid'))
                if (-not $script:RiseBroadPrincipals.Contains($sid)) { continue }
                if (([int] (Get-RiseAnyProperty $rule @('Rights')) -band $script:RiseWriteRightsMask) -ne 0) {
                    [void] $problems.Add('writable:' + $script:RiseBroadPrincipals[$sid] + ':' + $current)
                }
            }
        }
        if ($current -ieq $rootFull) { break }
        $parent = [System.IO.Path]::GetDirectoryName($current)
        if ([string]::IsNullOrEmpty($parent)) { break }
        $current = $parent
    }
    return [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = [string[]] $problems.ToArray() }
}

#endregion

#region Platformpaden: alleen beheerders mogen schrijven

# Een pad-regel (FilePath) van de toegestane lijst vertrouwt elk bestand dat op dat pad staat. Ze is alleen veilig als een student er niets kan neerzetten of vervangen.
# [BRON, Learn: 'Select the types of rules to create', 'More information about filepath rules'] App Control controleert bij het draaien dat de rechten op het pad schrijven alleen aan
# beheerders geven. Een SID die niet in onderstaande lijst staat, ook die van een eigen beheerdersgroep, maakt het pad 'user-writeable' en de regel werkt dan niet (optie 18, 'Disabled:
# Runtime FilePath Rule Protection', zet die controle uit en blijft uit). TrustedInstaller staat niet in de lijst.
# [OPEN] of die controle ook de mappen boven het bestand leest en of ze de wortel van de schijf meeneemt. Test-RisePlatformPaths neemt daarom het strengste: elk bestand dat de regel
# dekt, elke map waarin een bestand kan komen dat de regel dekt, en elke map erboven, behalve de wortel van de schijf (daar mag Authenticated Users standaard mappen maken, maar een
# bestaande map niet vervangen).
# Een uitzondering, voor de mappen BOVEN de map waar het vaste deel van het patroon ophoudt (voor %OSDRIVE%\Windows\Installer\MSI*.tmp is dat C:\Windows): een schrijfrecht voor TrustedInstaller
# is daar een waarschuwing (trusted-installer:<pad>) en geen fout. C:\Windows geeft TrustedInstaller standaard volledige rechten (gemeten op een werkplek met Windows 11) en geen student kan
# TrustedInstaller zijn. [GEMETEN, run 52403369086] De gebeurtenissen voor bestanden onder C:\Windows\Installer zeggen UserWriteable false op de Azure-hosts, dus die controle laat C:\Windows
# niet meetellen of rekent TrustedInstaller niet als gebruiker (welke van de twee is niet vastgesteld). Op de map van het vaste deel zelf, alles eronder en elk bestand blijft TrustedInstaller een fout.
$script:RiseWdacAdminSids = @(
    'S-1-3-0', 'S-1-5-18', 'S-1-5-19', 'S-1-5-20', 'S-1-5-32-544', 'S-1-5-32-549', 'S-1-5-32-550', 'S-1-5-32-551', 'S-1-5-32-577', 'S-1-5-32-559', 'S-1-5-32-568',
    'S-1-15-2-1430448594-2639229838-973813799-439329657-1197984847-4069167804-1277922394',
    'S-1-15-2-95739096-486727260-2033287795-3853587803-1685597119-444378811-2746676523'
)

# De SID's die App Control als beheerder kent (Learn). Alleen deze mogen schrijven op een pad waarvoor de lijst een pad-regel heeft.
function Get-RiseWdacAdminSids {
    [CmdletBinding()]
    param()
    return $script:RiseWdacAdminSids
}

# Het patroon van een pad-regel als twee reguliere expressies. Full past op een pad dat de regel dekt; Prefix past op elk begin van zo'n pad (de naam van een map, met een backslash erachter,
# waarin een bestand kan komen dat de regel dekt). '*' is nul of meer tekens, ook backslashes (Learn: een jokerteken aan het eind dekt ook de submappen); '?' is een teken. Zonder
# jokerteken dekt de regel een enkel bestand. Hoofdletters tellen niet.
function ConvertTo-RiseWdacPathRegex {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Pattern)
    $tokens = New-Object System.Collections.Generic.List[string]
    foreach ($character in $Pattern.ToCharArray()) {
        if ($character -eq '*') { [void] $tokens.Add('.*') }
        elseif ($character -eq '?') { [void] $tokens.Add('.') }
        else { [void] $tokens.Add([regex]::Escape([string] $character)) }
    }
    $prefix = ''
    for ($index = $tokens.Count - 1; $index -ge 0; $index--) {
        # Elk volgend teken is optioneel, en na een '*' mag alles volgen.
        if ($tokens[$index] -ceq '.*') { $prefix = '.*' }
        else { $prefix = '(?:' + $tokens[$index] + $prefix + ')?' }
    }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    return [pscustomobject]@{
        Full = (New-Object System.Text.RegularExpressions.Regex(('^' + ($tokens.ToArray() -join '') + '$'), $options))
        Prefix = (New-Object System.Text.RegularExpressions.Regex(('^' + $prefix + '$'), $options))
    }
}

# De mappen en bestanden direct onder een map: Ok, Directories (Path en Reparse) en Files (volledige paden). Dit is de standaardprovider van Test-RisePlatformPaths; een test geeft een eigen
# provider mee.
function Get-RiseDirectoryListing {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Path)
    try {
        $info = New-Object System.IO.DirectoryInfo($Path)
        $directories = New-Object System.Collections.Generic.List[object]
        foreach ($child in $info.GetDirectories()) {
            [void] $directories.Add([pscustomobject]@{ Path = $child.FullName; Reparse = (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) })
        }
        $files = New-Object System.Collections.Generic.List[string]
        foreach ($child in $info.GetFiles()) { [void] $files.Add($child.FullName) }
        return [pscustomobject]@{ Ok = $true; Directories = @($directories.ToArray()); Files = [string[]] $files.ToArray(); Error = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Directories = @(); Files = [string[]] @(); Error = [string] $_.Exception.Message }
    }
}

# De problemen van een bestand of map voor een pad-regel: writable (een niet-beheerder met schrijfrechten op dit pad), inherit-writable (een regel alleen voor wat eronder komt, dus voor
# elke nieuwe map of elk nieuw bestand; zo erft een map die de agent bij een update aanmaakt dat recht) en owner (een eigenaar die geen beheerder is: die mag de rechten altijd wijzigen).
# Weigerregels (Deny) tellen niet mee: het strengste. Een SID in -TolerateSid (TrustedInstaller op een map boven het vaste deel van het patroon) is geen probleem: de naam staat dan
# als trusted-installer:<pad> in -Notes (een lijst voor waarschuwingen).
function Get-RiseWdacPathProblems {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Path,
        [AllowNull()] $Info,
        [Parameter(Mandatory)] [string[]] $TrustedOwner,
        [string[]] $TolerateSid = @(),
        [AllowNull()] [System.Collections.Generic.List[string]] $Notes = $null
    )
    $problems = New-Object System.Collections.Generic.List[string]
    $owner = ''
    $rules = @()
    if ($null -ne $Info) {
        $ownerProperty = $Info.PSObject.Properties['Owner']
        if ($null -ne $ownerProperty) { $owner = [string] $ownerProperty.Value }
        $rulesProperty = $Info.PSObject.Properties['Rules']
        if ($null -ne $rulesProperty) { $rules = @($rulesProperty.Value) }
    }
    if ($owner -cnotin $TrustedOwner) {
        if (-not $owner) { $owner = 'unknown' }
        [void] $problems.Add('owner:' + $owner + ':' + $Path)
    }
    foreach ($rule in $rules) {
        $sid = [string] $rule.Sid
        if ($script:RiseWdacAdminSids -contains $sid) { continue }
        if (([int] $rule.Rights -band $script:RiseWriteRightsMask) -eq 0) { continue }
        if (@($TolerateSid) -contains $sid) {
            if ($null -ne $Notes -and -not $Notes.Contains('trusted-installer:' + $Path)) { [void] $Notes.Add('trusted-installer:' + $Path) }
            continue
        }
        $name = $sid
        if ($script:RiseBroadPrincipals.Contains($sid)) { $name = [string] $script:RiseBroadPrincipals[$sid] }
        $kind = 'writable'
        if ([bool] $rule.InheritOnly) { $kind = 'inherit-writable' }
        [void] $problems.Add($kind + ':' + $name + ':' + $Path)
    }
    return , ([string[]] $problems.ToArray())
}

# De map waar het vaste deel van een patroon ophoudt: alles voor het eerste jokerteken, tot en met de laatste backslash ervoor (C:\Windows\Installer voor C:\Windows\Installer\MSI*.tmp, C:\WindowsAzure voor
# C:\WindowsAzure\GuestAgent_*\*, en voor een patroon zonder jokerteken de map van het bestand). Leeg als het patroon geen map heeft. De mappen erboven zijn de bak van Windows of van het platform; vanaf deze map
# staat alles waar een bestand kan komen dat de regel dekt.
function Get-RiseWdacPathAnchor {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $Pattern)
    $fixed = $Pattern
    $wildcard = $Pattern.IndexOfAny([char[]] @('*', '?'))
    if ($wildcard -ge 0) { $fixed = $Pattern.Substring(0, $wildcard) }
    $slash = $fixed.LastIndexOf('\')
    if ($slash -le 0) { return '' }
    return $fixed.Substring(0, $slash)
}

# Controleert per pad-regel (Id en Pattern, zoals Get-RiseAppControlPlatformPaths ze geeft) dat alleen beheerders kunnen schrijven waar een bestand kan staan dat de regel dekt. Alleen lezen.
# Vanaf de wortel van de schijf gaat de functie alleen de mappen in die het begin van een pad zijn dat de regel dekt (de regel zelf bepaalt dat, dus ook mappen die er nog niet zijn
# komen bij een update niet buiten beeld). Gecontroleerd worden de rechten en de eigenaar van elke zo'n map behalve de wortel, en van elk bestand dat de regel dekt. Een koppeling
# (junction of symbolische koppeling) wordt niet gevolgd en geeft een waarschuwing. Een map die niet te lezen is, of meer dan -MaxFolders mappen, maakt het resultaat onvolledig.
# Providers (een scriptblock met param($Path)): -SecurityProvider geeft wat Get-RisePathSecurity geeft (een object met Owner en Rules; een regel heeft Sid, Rights en InheritOnly), -ListingProvider wat
# Get-RiseDirectoryListing geeft (een object met Ok, Directories en Files). -OsDrive vervangt %OSDRIVE% (standaard de systeemschijf). Het resultaat heeft Ok (geen schrijfrecht en volledig), Complete
# en per pad-regel Entries met Id, Pattern, Folders, Files, Reparse, Complete, Violations en Warnings (korte codes met het pad erachter). Een schrijfrecht voor TrustedInstaller op een map boven het vaste
# deel van het patroon (C:\Windows voor %OSDRIVE%\Windows\Installer\MSI*.tmp) is geen fout maar de waarschuwing trusted-installer:<pad>; overal anders blijft het een fout.
function Test-RisePlatformPaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Paths,
        [string] $OsDrive,
        [scriptblock] $SecurityProvider,
        [scriptblock] $ListingProvider,
        [string[]] $TrustedOwner = @(),
        [int] $MaxFolders = 800
    )
    if (-not $OsDrive) { $OsDrive = [string] $env:SystemDrive }
    if (-not $OsDrive) { $OsDrive = 'C:' }
    $OsDrive = $OsDrive.TrimEnd('\')
    if ($null -eq $SecurityProvider) { $SecurityProvider = { param($Item) Get-RisePathSecurity -Path $Item } }
    if ($null -eq $ListingProvider) { $ListingProvider = { param($Item) Get-RiseDirectoryListing -Path $Item } }
    $trusted = New-Object System.Collections.Generic.List[string]
    foreach ($sid in (Get-RiseTrustedOwnerSids)) { [void] $trusted.Add([string] $sid) }
    foreach ($sid in $script:RiseWdacAdminSids) { [void] $trusted.Add($sid) }
    foreach ($sid in @($TrustedOwner)) { [void] $trusted.Add([string] $sid) }
    $trustedArray = [string[]] $trusted.ToArray()
    $servicingSids = @()
    $installerSid = Get-RiseTrustedInstallerSid
    if ($installerSid) { $servicingSids = @([string] $installerSid) }
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Paths) {
        $id = [string] (Get-RiseAnyProperty $item @('Id'))
        $pattern = [string] (Get-RiseAnyProperty $item @('Pattern'))
        $resolved = [regex]::Replace($pattern, '%OSDRIVE%', $OsDrive.Replace('$', '$$'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $violations = New-Object System.Collections.Generic.List[string]
        $warnings = New-Object System.Collections.Generic.List[string]
        $folders = 0
        $files = 0
        $reparse = 0
        $complete = $true
        $root = [regex]::Match($resolved, '\A[A-Za-z]:\\').Value
        if ([string]::IsNullOrEmpty($root)) {
            [void] $violations.Add('pattern-not-rooted:' + $resolved)
            $complete = $false
        }
        else {
            $regex = ConvertTo-RiseWdacPathRegex -Pattern $resolved
            $anchor = Get-RiseWdacPathAnchor -Pattern $resolved
            $rootName = $root.TrimEnd('\')
            $queue = New-Object System.Collections.Generic.Queue[string]
            $queue.Enqueue($rootName + '\')
            $visited = 0
            while ($queue.Count -gt 0) {
                $directory = $queue.Dequeue()
                $visited++
                if ($visited -gt $MaxFolders) {
                    $complete = $false
                    [void] $warnings.Add('clipped:' + $directory)
                    break
                }
                if ($directory.TrimEnd('\') -ine $rootName) {
                    $folders++
                    $info = $null
                    $readable = $true
                    try { $info = & $SecurityProvider $directory }
                    catch {
                        $readable = $false
                        $complete = $false
                        [void] $warnings.Add('acl-unreadable:' + $directory)
                    }
                    if ($readable) {
                        $tolerated = @()
                        if ($anchor.Length -gt 0 -and $anchor.StartsWith($directory.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) { $tolerated = $servicingSids }
                        foreach ($problem in (Get-RiseWdacPathProblems -Path $directory -Info $info -TrustedOwner $trustedArray -TolerateSid $tolerated -Notes $warnings)) { [void] $violations.Add($problem) }
                    }
                }
                $listing = & $ListingProvider $directory
                if ($null -eq $listing -or -not [bool] $listing.Ok) {
                    $complete = $false
                    [void] $warnings.Add('listing-failed:' + $directory)
                    continue
                }
                foreach ($child in @($listing.Directories)) {
                    $childPath = [string] $child
                    $isReparse = $false
                    if ($child -isnot [string]) {
                        $childPath = [string] $child.Path
                        $isReparse = [bool] $child.Reparse
                    }
                    if (-not $regex.Prefix.IsMatch($childPath.TrimEnd('\') + '\')) { continue }
                    if ($isReparse) {
                        $reparse++
                        [void] $warnings.Add('reparse:' + $childPath)
                        continue
                    }
                    $queue.Enqueue($childPath)
                }
                foreach ($file in @($listing.Files)) {
                    $filePath = [string] $file
                    if (-not $regex.Full.IsMatch($filePath)) { continue }
                    $files++
                    $info = $null
                    $readable = $true
                    try { $info = & $SecurityProvider $filePath }
                    catch {
                        $readable = $false
                        $complete = $false
                        [void] $warnings.Add('acl-unreadable:' + $filePath)
                    }
                    if ($readable) {
                        foreach ($problem in (Get-RiseWdacPathProblems -Path $filePath -Info $info -TrustedOwner $trustedArray)) { [void] $violations.Add($problem) }
                    }
                }
            }
            if ($files -eq 0 -and $complete) { [void] $warnings.Add('no-file:' + $resolved) }
        }
        [void] $entries.Add([pscustomobject]@{
                Id = $id
                Pattern = $pattern
                Folders = $folders
                Files = $files
                Reparse = $reparse
                Complete = $complete
                Violations = [string[]] $violations.ToArray()
                Warnings = [string[]] $warnings.ToArray()
            })
    }
    $all = @($entries.ToArray())
    $violationCount = 0
    foreach ($entry in $all) { $violationCount += @($entry.Violations).Count }
    $isComplete = (@($all | Where-Object { -not $_.Complete }).Count -eq 0)
    return [pscustomobject]@{ Ok = ($violationCount -eq 0 -and $isComplete); Complete = $isComplete; Entries = $all }
}

#endregion

#region Gegevens van andere modules (hoofdletterongevoelig)

# Objecten van RisePolicy en RiseAppControl kunnen hun eigenschappen met een hoofdletter of
# een kleine letter schrijven. Voor die objecten zoeken we hoofdletterongevoelig.
function Get-RiseAnyProperty {
    [CmdletBinding()]
    param([AllowNull()] $Object, [Parameter(Mandatory)][string[]] $Names)
    if ($null -eq $Object) { return , $null }
    foreach ($wanted in $Names) {
        if ($Object -is [System.Collections.IDictionary]) {
            foreach ($key in $Object.Keys) {
                if (([string] $key) -ieq $wanted) { return , $Object[$key] }
            }
        }
        else {
            $property = $Object.PSObject.Properties[$wanted]
            if ($null -ne $property) { return , $property.Value }
        }
    }
    return , $null
}

# De functies van de andere modules geven een lijst soms als een geheel terug en soms als losse
# objecten. Deze functie maakt er altijd een platte lijst van, zonder lege waarden.
function ConvertTo-RiseFlatList {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    $items = New-Object System.Collections.Generic.List[object]
    $add = $null
    $add = {
        param($Item)
        if ($null -eq $Item) { return }
        if (($Item -is [System.Collections.IEnumerable]) -and ($Item -isnot [string]) -and ($Item -isnot [System.Collections.IDictionary])) {
            foreach ($inner in $Item) { & $add $inner }
        }
        else {
            [void] $items.Add($Item)
        }
    }
    & $add $Value
    return , @($items.ToArray())
}

#endregion

#region Profiel uit de metadata-service

$script:RiseUserDataUri = 'http://169.254.169.254/metadata/instance/compute/userData?api-version=2021-01-01&format=text'

# Maakt het verzoek aan de metadata-service (zonder het te versturen). De service eist de header Metadata: true
# (Learn: Instance Metadata Service) en wordt zonder proxy bereikt.
function New-RiseMetadataRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Uri, [int] $TimeoutSeconds = 5)
    $request = [System.Net.HttpWebRequest]::Create($Uri)
    $request.Method = 'GET'
    $request.Timeout = $TimeoutSeconds * 1000
    $request.ReadWriteTimeout = $TimeoutSeconds * 1000
    $request.Proxy = $null
    $request.Headers.Add('Metadata', 'true')
    return $request
}

# Standaard-fetcher. Een mislukte verbinding geeft een fout; een HTTP-antwoord (ook 404) geeft Status en Body.
function Invoke-RiseMetadataRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Uri, [int] $TimeoutSeconds = 5)
    $request = New-RiseMetadataRequest -Uri $Uri -TimeoutSeconds $TimeoutSeconds
    $response = $null
    try {
        $response = $request.GetResponse()
    }
    catch [System.Net.WebException] {
        if ($null -eq $_.Exception.Response) { throw }
        $response = $_.Exception.Response
    }
    try {
        $status = [int] $response.StatusCode
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try {
            $body = $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $response.Close()
    }
    return [pscustomobject]@{ Status = $status; Body = $body }
}

# Leest de userData van de VM: base64, UTF-8, JSON. Geeft $null als het profiel ontbreekt
# (404 of leeg, na een paar pogingen). Een profiel dat er wel is maar niet te lezen is,
# geeft een fout met een korte code.
function Get-RiseProfileFromMetadata {
    [CmdletBinding()]
    param(
        [scriptblock] $Fetcher,
        [int] $MaxAttempts = 8,
        [int] $TimeoutSeconds = 5,
        [int] $DelaySeconds = 5,
        [scriptblock] $Sleep,
        [string] $Uri = $script:RiseUserDataUri
    )
    if ($null -eq $Fetcher) {
        $Fetcher = { param($RequestUri, $Seconds) Invoke-RiseMetadataRequest -Uri $RequestUri -TimeoutSeconds $Seconds }
    }
    if ($null -eq $Sleep) { $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds } }

    $body = $null
    $missing = 0
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $response = & $Fetcher $Uri $TimeoutSeconds
            $status = [int] (Get-RiseAnyProperty $response @('Status'))
            if ($status -eq 200) {
                $text = ([string] (Get-RiseAnyProperty $response @('Body'))).Trim()
                if ($text.Length -eq 0) { return $null }
                $body = $text
                break
            }
            elseif ($status -eq 404) {
                $missing++
                if ($missing -ge 3) { return $null }
            }
            elseif (@(410, 429, 500, 503) -notcontains $status) {
                throw ('metadata-status-' + $status)
            }
        }
        catch {
            if (('' + $_.Exception.Message) -like 'metadata-status-*') { throw }
        }
        if ($attempt -lt $MaxAttempts) { & $Sleep $DelaySeconds }
    }
    if ($null -eq $body) { return $null }

    try { $bytes = [Convert]::FromBase64String($body) } catch { throw 'profile-not-base64' }
    if ($bytes.Length -gt 65536) { throw 'profile-too-large' }
    try { $json = (New-Object System.Text.UTF8Encoding($false, $true)).GetString($bytes) } catch { throw 'profile-not-utf8' }
    $json = $json.TrimStart([char] 0xFEFF)
    try { $profile = $json | ConvertFrom-Json } catch { throw 'profile-not-json' }
    return $profile
}

#endregion

#region Controles van de probe

# Vertaalt de lijst van Get-RiseAppControlState naar wat de controles nodig hebben: de rol AllowBase, de rol DenyBase
# en de aanvulling van een pakket. Enforced is waar als elk beleid met die rol geladen (IsActive) en toegestaan
# (IsAuthorized) is en, voor een basisbeleid, in de modus enforced staat. Een aanvulling erft de modus van haar basis.
function Get-RiseAppControlRoleStatus {
    [CmdletBinding()]
    param([AllowNull()] $Policies, [Parameter(Mandatory)][string] $Role, [string] $PackName)
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($policy in (ConvertTo-RiseFlatList $Policies)) {
        if (([string] (Get-RiseAnyProperty $policy @('Role'))) -cne $Role) { continue }
        if ($PackName -and (([string] (Get-RiseAnyProperty $policy @('PackName'))) -cne $PackName)) { continue }
        [void] $found.Add($policy)
    }
    $enforced = ($found.Count -gt 0)
    $active = ($found.Count -gt 0)
    $mode = 'missing'
    foreach ($policy in $found) {
        $policyMode = ([string] (Get-RiseAnyProperty $policy @('Mode'))).ToLowerInvariant()
        $mode = $policyMode
        if ((Get-RiseAnyProperty $policy @('IsActive')) -ne $true) { $enforced = $false; $active = $false }
        if ((Get-RiseAnyProperty $policy @('IsAuthorized')) -ne $true) { $enforced = $false }
        if ($Role -eq 'PackSupplemental') {
            if ($policyMode -eq 'audit') { $enforced = $false }
        }
        elseif ($policyMode -ne 'enforced') {
            $enforced = $false
        }
    }
    return [pscustomobject]@{ Present = ($found.Count -gt 0); Active = $active; Mode = $mode; Enforced = $enforced }
}

function Get-RiseAppControlStatus {
    [CmdletBinding()]
    param([AllowNull()] $Policies, [AllowEmptyCollection()][string[]] $Packs = @())
    $allow = Get-RiseAppControlRoleStatus -Policies $Policies -Role 'AllowBase'
    $deny = Get-RiseAppControlRoleStatus -Policies $Policies -Role 'DenyBase'
    $packResults = New-Object System.Collections.Generic.List[object]
    foreach ($pack in $Packs) {
        $status = Get-RiseAppControlRoleStatus -Policies $Policies -Role 'PackSupplemental' -PackName $pack
        [void] $packResults.Add([pscustomobject]@{ Name = [string] $pack; Present = $status.Present; Enforced = $status.Enforced })
    }
    $packsEnforced = (@($packResults.ToArray() | Where-Object { -not $_.Enforced }).Count -eq 0)
    return [pscustomobject]@{
        Allow         = $allow
        Deny          = $deny
        Packs         = @($packResults.ToArray())
        PacksEnforced = $packsEnforced
        AllEnforced   = ($allow.Enforced -and $deny.Enforced -and $packsEnforced)
    }
}

# De namen van de pakketten van een profiel (leeg als er geen geldig profiel is).
function Get-RiseProfilePackNames {
    [CmdletBinding()]
    param([AllowNull()] $Profile)
    if (-not (Test-RiseObject $Profile)) { return , @() }
    $box = Get-RisePropertyBox $Profile 'packs'
    if (-not $box.Exists -or -not (Test-RiseArray $box.Value)) { return , @() }
    return , ([string[]] @($box.Value | ForEach-Object { [string] $_ }))
}

# Een getal uit het register of uit Registry.pol als niet-negatief getal van 32 of 64 bits. Het register geeft een
# DWORD met het hoogste bit gezet als negatief getal; Registry.pol geeft hem positief.
function ConvertTo-RiseUnsignedNumber {
    [CmdletBinding()]
    param([AllowNull()] $Value, [Parameter(Mandatory)][int] $Bits)
    if ($null -eq $Value) { return $null }
    try { $number = [decimal] $Value } catch { return $null }
    if ($number -lt 0) {
        if ($Bits -eq 32) { $number += [decimal] 4294967296 } else { $number += [decimal] 18446744073709551616 }
    }
    return $number
}

# Een waarde uit het register of uit Registry.pol met haar type (Kind: String, ExpandString, MultiString, DWord of
# QWord). Het type telt mee: een tekst '1' is niet gelijk aan een DWORD 1.
function New-RiseRegistryLeaf {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string] $Kind, [AllowNull()] $Value)
    return @{ Kind = $Kind; Value = $Value }
}

function Test-RiseRegistryLeaf {
    [CmdletBinding()]
    param([AllowNull()] $Leaf)
    return (($Leaf -is [System.Collections.IDictionary]) -and $Leaf.ContainsKey('Kind') -and $Leaf.ContainsKey('Value'))
}

# De waarde van een instelling in het register (of in Registry.pol) moet gelijk zijn aan de verwachte waarde.
function Test-RiseRegistryValueEqual {
    [CmdletBinding()]
    param([AllowNull()] $Expected, [AllowNull()] $Actual, [string] $Type)
    if ($Type -ieq 'MultiString') {
        $left = @($Expected | ForEach-Object { [string] $_ })
        $right = @($Actual | ForEach-Object { [string] $_ })
        return (($left -join "`n") -ceq ($right -join "`n"))
    }
    if ($Type -ieq 'DWord' -or $Type -ieq 'QWord') {
        $bits = 32
        if ($Type -ieq 'QWord') { $bits = 64 }
        $left = ConvertTo-RiseUnsignedNumber -Value $Expected -Bits $bits
        $right = ConvertTo-RiseUnsignedNumber -Value $Actual -Bits $bits
        if ($null -eq $left -or $null -eq $right) { return $false }
        return ($left -eq $right)
    }
    return (([string] $Expected) -ceq ([string] $Actual))
}

# Expected: instellingen volgens registry.schema.json (scope, key, name, type, value).
# Actual: sleutel (kleine letters) -> naam (kleine letters) -> waarde, zoals het register of Registry.pol nu is.
# De providers geven elke waarde met haar type (New-RiseRegistryLeaf): type en waarde moeten allebei kloppen.
# Een waarde zonder type (alleen in tests) wordt alleen op waarde vergeleken.
# Een lijstbeleid (alle namen zijn getallen) moet precies de verwachte lijst bevatten. Een lege verwachting is onwaar.
function Test-RisePolicyValues {
    [CmdletBinding()]
    param([AllowNull()] $Expected, [AllowNull()] $Actual, [ValidateSet('machine', 'nonadmin')][string] $Scope = 'machine')
    if ($null -eq $Expected -or $null -eq $Actual) { return $false }
    $expectedList = ConvertTo-RiseFlatList $Expected
    $settings = @($expectedList | Where-Object {
            $settingScope = Get-RiseAnyProperty $_ @('scope')
            ($null -eq $settingScope) -or (([string] $settingScope) -ieq $Scope)
        })
    if ($settings.Count -eq 0) { return $false }
    $byKey = @{}
    foreach ($setting in $settings) {
        $key = ([string] (Get-RiseAnyProperty $setting @('key'))).ToLowerInvariant()
        if (-not $byKey.ContainsKey($key)) { $byKey[$key] = New-Object System.Collections.Generic.List[object] }
        [void] $byKey[$key].Add($setting)
    }
    foreach ($key in $byKey.Keys) {
        if (-not $Actual.ContainsKey($key)) { return $false }
        $values = $Actual[$key]
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($setting in $byKey[$key]) {
            $name = ([string] (Get-RiseAnyProperty $setting @('name'))).ToLowerInvariant()
            [void] $names.Add($name)
            if (-not $values.ContainsKey($name)) { return $false }
            $type = [string] (Get-RiseAnyProperty $setting @('type'))
            $actualValue = $values[$name]
            if (Test-RiseRegistryLeaf $actualValue) {
                if (([string] $actualValue['Kind']) -ine $type) { return $false }
                $actualValue = $actualValue['Value']
            }
            if (-not (Test-RiseRegistryValueEqual -Expected (Get-RiseAnyProperty $setting @('value')) -Actual $actualValue -Type $type)) { return $false }
        }
        $isList = (@($names | Where-Object { $_ -notmatch '\A[0-9]+\z' }).Count -eq 0)
        if ($isList -and $values.Count -ne $names.Count) { return $false }
    }
    return $true
}

# De Edge-instellingen van het profiel staan op machineniveau.
function Test-RiseEdgePolicy {
    [CmdletBinding()]
    param([AllowNull()] $Expected, [AllowNull()] $Actual)
    return (Test-RisePolicyValues -Expected $Expected -Actual $Actual -Scope 'machine')
}

# De sleutels (zonder dubbelen, hoofdletterongevoelig) van een lijst instellingen.
function Get-RiseSettingKeys {
    [CmdletBinding()]
    param([AllowNull()] $Settings)
    $keys = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($setting in (ConvertTo-RiseFlatList $Settings)) {
        $key = [string] (Get-RiseAnyProperty $setting @('key'))
        if ($key) { [void] $keys.Add($key) }
    }
    return , ([string[]] @($keys))
}

# Tijdstip (yyyy-MM-ddTHH:mm:ssZ, of een datum die ConvertFrom-Json al heeft omgezet) als UTC; anders $null.
function ConvertTo-RiseUtcTime {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($Value, "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref] $parsed)) { return $parsed }
    return $null
}

# De eerste start meldt pendingReboot als een deel van het beleid pas na een herstart actief is. De machine is dan pas
# gereed als de huidige opstart later is dan de opstart waarin de eerste start liep (bootTime in first-boot.json).
# Het verschil moet groter zijn dan een paar seconden, want de opgeslagen tijd is afgerond op hele seconden.
# Is de eerste start niet geslaagd, dan geeft firstBootCompleted de reden en is deze vraag niet aan de orde.
function Test-RiseRebootDone {
    [CmdletBinding()]
    param([AllowNull()] $FirstBoot, [AllowNull()] $BootTime)
    if (-not (Test-RiseObject $FirstBoot)) { return $true }
    if ((Get-RisePropertyValue $FirstBoot 'result') -cne 'success') { return $true }
    $box = Get-RisePropertyBox $FirstBoot 'pendingReboot'
    if (-not $box.Exists -or $box.Value -isnot [bool]) { return $false }
    if (-not $box.Value) { return $true }
    $recorded = ConvertTo-RiseUtcTime (Get-RisePropertyValue $FirstBoot 'bootTime')
    $current = ConvertTo-RiseUtcTime $BootTime
    if ($null -eq $recorded -or $null -eq $current) { return $false }
    return ($current -gt $recorded.AddSeconds(5))
}

#region Firewallregels vergelijken

# apply-profile.ps1 legt per regel vast wat er na het toepassen moet staan (state\firewall-expected.json, details).
# De probe leest de regels uit de ActiveStore en vergelijkt per regel: richting, actie, protocol, poorten, adressen en
# de binding aan een service of programma. De namen alleen zijn niet genoeg: een regel met dezelfde naam kan breder zijn.

# Een adres of blok zoals Windows het teruggeeft (1.2.3.4, 51.5.0.0/255.255.0.0, fe80::/64) en zoals het plan het
# schrijft (1.2.3.4, 51.5.0.0/16): beide naar dezelfde vorm. Een trefwoord (LocalSubnet) of bereik blijft tekst.
function ConvertTo-RiseFirewallAddressKey {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'any' }
    $value = $Text.Trim()
    if ($value -ieq 'Any') { return 'any' }
    $parts = $value.Split('/')
    $address = $null
    if ($parts.Count -le 2 -and [System.Net.IPAddress]::TryParse($parts[0], [ref] $address)) {
        $max = 32
        if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) { $max = 128 }
        $prefix = $max
        if ($parts.Count -eq 2) {
            $mask = $null
            if ($parts[1] -match '\A[0-9]{1,3}\z') {
                $prefix = [int] $parts[1]
            }
            elseif ($max -eq 32 -and [System.Net.IPAddress]::TryParse($parts[1], [ref] $mask)) {
                # Een masker als 255.255.0.0: het aantal bits vooraan; geen aaneengesloten masker blijft tekst.
                $bits = 0
                $ended = $false
                foreach ($octet in $mask.GetAddressBytes()) {
                    for ($bit = 7; $bit -ge 0; $bit--) {
                        $set = (($octet -shr $bit) -band 1) -eq 1
                        if ($set -and $ended) { return $value.ToLowerInvariant() }
                        if ($set) { $bits++ } else { $ended = $true }
                    }
                }
                $prefix = $bits
            }
            else {
                return $value.ToLowerInvariant()
            }
        }
        if ($prefix -ge $max) { return $address.ToString() }
        return ($address.ToString() + '/' + $prefix)
    }
    return $value.ToLowerInvariant()
}

# Een lijst adressen of poorten als een vaste tekst, om twee lijsten te vergelijken. Leeg betekent 'any'.
function ConvertTo-RiseFirewallSetKey {
    [CmdletBinding()]
    param([AllowNull()] $Values, [Parameter(Mandatory)][ValidateSet('address', 'port', 'keyword')][string] $Kind)
    $keys = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($item in (ConvertTo-RiseFlatList $Values)) {
        foreach ($part in ([string] $item).Split(',')) {
            $text = $part.Trim()
            if ($text.Length -eq 0) { continue }
            if ($Kind -eq 'address') { [void] $keys.Add((ConvertTo-RiseFirewallAddressKey $text)) }
            else { [void] $keys.Add($text.ToLowerInvariant()) }
        }
    }
    if ($keys.Count -eq 0) { return 'any' }
    return (@($keys) -join ',')
}

function ConvertTo-RiseFirewallProtocolKey {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    $text = ([string] $Value).Trim().ToLowerInvariant()
    if ($text -eq '' -or $text -eq '*' -or $text -eq '256') { return 'any' }
    if ($text -eq '6') { return 'tcp' }
    if ($text -eq '17') { return 'udp' }
    return $text
}

# Een programma of service: leeg, Any of * betekent 'any'. Een pad wordt uitgebreid (%SystemRoot%) en vergeleken zonder
# hoofdletters.
function ConvertTo-RiseFirewallBindingKey {
    [CmdletBinding()]
    param([AllowNull()] $Value, [switch] $Path)
    $text = ([string] $Value).Trim()
    if ($text.Length -eq 0 -or $text -ieq 'Any' -or $text -eq '*') { return 'any' }
    if ($Path) {
        $text = [System.Environment]::ExpandEnvironmentVariables($text).Replace('/', '\').TrimEnd('\')
    }
    return $text.ToLowerInvariant()
}

# De SID's in de toestaan-regels (ACE's) van een SDDL, zoals de lokale gebruiker van een firewallregel ze noemt:
# D:(A;;CC;;;S-1-5-18) of, zoals Windows het kan teruggeven, O:LSD:(A;;CC;;;SY). Een bekende afkorting (SY, BA, ...) wordt de
# SID. Elke SID komt als 'A:<sid>' (toestaan) of 'D:<sid>' (weigeren) terug, zonder dubbelen en gesorteerd. Een tekst zonder
# ACE's (bijvoorbeeld Any) geeft een lege lijst.
function Get-RiseFirewallUserSid {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    $aliases = @{
        'SY' = 'S-1-5-18'; 'LS' = 'S-1-5-19'; 'NS' = 'S-1-5-20'; 'BA' = 'S-1-5-32-544'; 'BU' = 'S-1-5-32-545'
        'WD' = 'S-1-1-0'; 'AU' = 'S-1-5-11'; 'IU' = 'S-1-5-4'; 'NU' = 'S-1-5-2'; 'BG' = 'S-1-5-32-546'
    }
    $keys = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    $text = ([string] $Value).Trim()
    foreach ($match in [regex]::Matches($text, '\(([A-Za-z]+);[^;)]*;[^;)]*;[^;)]*;[^;)]*;([^)]+)\)')) {
        $kind = $match.Groups[1].Value.ToUpperInvariant()
        $sid = $match.Groups[2].Value.Trim().ToUpperInvariant()
        if ($aliases.ContainsKey($sid)) { $sid = $aliases[$sid] }
        if ($kind -ceq 'A') { [void] $keys.Add('A:' + $sid) }
        elseif ($kind -ceq 'D') { [void] $keys.Add('D:' + $sid) }
        else { [void] $keys.Add($kind + ':' + $sid) }
    }
    return [string[]] @($keys)
}

# De lokale gebruiker van een regel als een vaste tekst om te vergelijken: leeg, Any of * is 'any'; anders de lijst met
# ACE's (Get-RiseFirewallUserSid). Een tekst die geen ACE's heeft, blijft tekst (kleine letters), zodat een onbekende
# schrijfwijze als afwijking telt en niet als gelijk.
function ConvertTo-RiseFirewallUserKey {
    [CmdletBinding()]
    param([AllowNull()] $Value)
    $text = ([string] $Value).Trim()
    if ($text.Length -eq 0 -or $text -ieq 'Any' -or $text -eq '*') { return 'any' }
    $sids = @(Get-RiseFirewallUserSid -Value $text)
    if ($sids.Count -eq 0) { return $text.ToLowerInvariant() }
    return ($sids -join ',')
}

# De velden waarin een actieve regel afwijkt van wat het plan wilde (korte namen). Expected heeft name, direction,
# action, protocol, remoteAddress, remotePort, program, service en localUser (state\firewall-expected.json; een bestand
# zonder localUser telt als 'any'). Actual komt uit de ActiveStore (ConvertTo-RiseFirewallDetail).
function Get-RiseFirewallRuleDifferences {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Expected, [Parameter(Mandatory)] $Actual)
    $differences = New-Object System.Collections.Generic.List[string]
    foreach ($field in 'direction', 'action') {
        if (([string] (Get-RiseAnyProperty $Expected @($field))) -ine ([string] (Get-RiseAnyProperty $Actual @($field)))) { [void] $differences.Add($field) }
    }
    $enabled = Get-RiseAnyProperty $Actual @('enabled')
    if ($null -ne $enabled -and ([string] $enabled) -ine 'True') { [void] $differences.Add('enabled') }
    if ((ConvertTo-RiseFirewallProtocolKey (Get-RiseAnyProperty $Expected @('protocol'))) -cne (ConvertTo-RiseFirewallProtocolKey (Get-RiseAnyProperty $Actual @('protocol')))) { [void] $differences.Add('protocol') }
    if ((ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Expected @('remotePort')) -Kind port) -cne (ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Actual @('remotePort')) -Kind port)) { [void] $differences.Add('remote-port') }
    # Een regel met trefwoorden: Windows vult de adressen van de trefwoorden zelf in (een DNS-antwoord) en zet ze bij elke herstart weer
    # leeg. De adressen van zo'n regel zijn dus nooit gelijk aan de vaste adressen van het plan. Dan telt alleen dat elk vast adres er
    # nog bij staat en dat de regel naar dezelfde trefwoorden verwijst. Of die trefwoorden adressen hebben, controleert
    # firewallKeywordsResolved.
    $expectedKeywords = ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Expected @('remoteKeyword')) -Kind keyword
    $actualKeywords = ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Actual @('remoteKeyword')) -Kind keyword
    if ($expectedKeywords -cne $actualKeywords) { [void] $differences.Add('remote-keyword') }
    $expectedAddresses = ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Expected @('remoteAddress')) -Kind address
    $actualAddresses = ConvertTo-RiseFirewallSetKey (Get-RiseAnyProperty $Actual @('remoteAddress')) -Kind address
    if ($expectedKeywords -cne 'any') {
        if ($expectedAddresses -cne 'any') {
            $actualSet = @($actualAddresses.Split(','))
            foreach ($expectedAddress in $expectedAddresses.Split(',')) {
                if ($actualSet -cnotcontains $expectedAddress) { [void] $differences.Add('remote-address'); break }
            }
        }
    }
    elseif ($expectedAddresses -cne $actualAddresses) { [void] $differences.Add('remote-address') }
    if ((ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $Expected @('program')) -Path) -cne (ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $Actual @('program')) -Path)) { [void] $differences.Add('program') }
    if ((ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $Expected @('service'))) -cne (ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $Actual @('service')))) { [void] $differences.Add('service') }
    if ((ConvertTo-RiseFirewallUserKey (Get-RiseAnyProperty $Expected @('localUser'))) -cne (ConvertTo-RiseFirewallUserKey (Get-RiseAnyProperty $Actual @('localUser')))) { [void] $differences.Add('local-user') }
    return , ([string[]] $differences.ToArray())
}

# Vergelijkt per verwachte regel (Names, kleine letters) wat het plan vastlegde met wat de ActiveStore heeft.
# Elke naam moet precies een keer bij beide voorkomen. Differences noemt naam:veld.
function Test-RiseFirewallDetails {
    [CmdletBinding()]
    param(
        [AllowNull()] $ExpectedDetails,
        [AllowNull()] $ActualDetails,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Names
    )
    $differences = New-Object System.Collections.Generic.List[string]
    $index = {
        param($List, [string] $Field)
        $table = @{}
        foreach ($item in (ConvertTo-RiseFlatList $List)) {
            $name = ([string] (Get-RiseAnyProperty $item @($Field))).ToLowerInvariant()
            if ($table.ContainsKey($name)) { [void] $differences.Add($name + ':double') } else { $table[$name] = $item }
        }
        return $table
    }
    $expectedByName = & $index $ExpectedDetails 'name'
    $actualByName = & $index $ActualDetails 'name'
    foreach ($name in $Names) {
        if (-not $expectedByName.ContainsKey($name)) { [void] $differences.Add($name + ':expected-missing'); continue }
        if (-not $actualByName.ContainsKey($name)) { [void] $differences.Add($name + ':actual-missing'); continue }
        foreach ($field in (Get-RiseFirewallRuleDifferences -Expected $expectedByName[$name] -Actual $actualByName[$name])) { [void] $differences.Add($name + ':' + $field) }
    }
    foreach ($name in $expectedByName.Keys) {
        if ($Names -cnotcontains $name) { [void] $differences.Add($name + ':expected-extra') }
    }
    return [pscustomobject]@{ Ok = ($differences.Count -eq 0); Differences = [string[]] $differences.ToArray() }
}

# Een actieve regel met haar filters (Get-NetFirewallRule en de filters voor poort, adres, programma, service en
# beveiliging) als een object voor Get-RiseFirewallRuleDifferences. LocalUser komt uit het beveiligingsfilter
# (Get-NetFirewallSecurityFilter): Any, of de SDDL van de regel.
function ConvertTo-RiseFirewallDetail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Rule, [AllowNull()] $Port, [AllowNull()] $Address, [AllowNull()] $Application, [AllowNull()] $Service, [AllowNull()] $Security = $null,
        [AllowNull()] $KeywordNames = $null
    )
    $list = {
        param($Value)
        $texts = New-Object System.Collections.Generic.List[string]
        foreach ($item in (ConvertTo-RiseFlatList $Value)) { [void] $texts.Add([string] $item) }
        return , ([string[]] $texts.ToArray())
    }
    # De trefwoorden waar de regel naar verwijst, als hostnaam (kleine letters): de regel noemt alleen ID's, de tabel van de trefwoorden
    # (Get-RiseKeywordTable, als hashtable van ID in hoofdletters naar hostnaam) geeft de naam. Een ID dat niet in de tabel staat, wordt unknown:<id>.
    $keywordHosts = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($keywordId in (& $list (Get-RiseAnyProperty $Rule @('RemoteDynamicKeywordAddresses')))) {
        $key = $keywordId.Trim().ToUpperInvariant()
        if ($key.Length -eq 0) { continue }
        if ($null -ne $KeywordNames -and $KeywordNames.ContainsKey($key)) { [void] $keywordHosts.Add(([string] $KeywordNames[$key]).ToLowerInvariant()) }
        else { [void] $keywordHosts.Add('unknown:' + $key.ToLowerInvariant()) }
    }
    return [pscustomobject]@{
        Name          = [string] (Get-RiseAnyProperty $Rule @('Name'))
        Direction     = [string] (Get-RiseAnyProperty $Rule @('Direction'))
        Action        = [string] (Get-RiseAnyProperty $Rule @('Action'))
        Enabled       = [string] (Get-RiseAnyProperty $Rule @('Enabled'))
        Protocol      = [string] (Get-RiseAnyProperty $Port @('Protocol'))
        RemotePort    = (& $list (Get-RiseAnyProperty $Port @('RemotePort')))
        RemoteAddress = (& $list (Get-RiseAnyProperty $Address @('RemoteAddress')))
        RemoteKeyword = [string[]] @($keywordHosts)
        Program       = [string] (Get-RiseAnyProperty $Application @('Program'))
        Service       = [string] (Get-RiseAnyProperty $Service @('Service'))
        LocalUser     = [string] (Get-RiseAnyProperty $Security @('LocalUser'))
    }
}

# De regels met hun filters (poort, adres, programma, service en beveiliging) als lijst voor Get-RiseFirewallRuleDifferences.
# De filters komen per regel terug in een andere volgorde dan de regels (gemeten); InstanceID is de naam van de regel.
# Keywords: de tabel van de trefwoorden (Get-RiseKeywordTable) als lijst; een regel noemt alleen de ID's van haar trefwoorden.
function Get-RiseFirewallRuleDetails {
    [CmdletBinding()]
    param([AllowNull()] $Rules, [AllowNull()] $Keywords = $null)
    $keywordNames = @{}
    foreach ($row in (ConvertTo-RiseFlatList $Keywords)) {
        $keywordId = ([string] (Get-RiseAnyProperty $row @('Id'))).Trim().ToUpperInvariant()
        if ($keywordId.Length -gt 0) { $keywordNames[$keywordId] = [string] (Get-RiseAnyProperty $row @('Keyword')) }
    }
    $details = New-Object System.Collections.Generic.List[object]
    $ruleList = @($Rules | Where-Object { $null -ne $_ })
    if ($ruleList.Count -eq 0) { return , $details.ToArray() }
    $port = @{}
    $address = @{}
    $application = @{}
    $service = @{}
    $security = @{}
    foreach ($filter in @($ruleList | Get-NetFirewallPortFilter -ErrorAction Stop)) { $port[([string] $filter.InstanceID).ToLowerInvariant()] = $filter }
    foreach ($filter in @($ruleList | Get-NetFirewallAddressFilter -ErrorAction Stop)) { $address[([string] $filter.InstanceID).ToLowerInvariant()] = $filter }
    foreach ($filter in @($ruleList | Get-NetFirewallApplicationFilter -ErrorAction Stop)) { $application[([string] $filter.InstanceID).ToLowerInvariant()] = $filter }
    foreach ($filter in @($ruleList | Get-NetFirewallServiceFilter -ErrorAction Stop)) { $service[([string] $filter.InstanceID).ToLowerInvariant()] = $filter }
    foreach ($filter in @($ruleList | Get-NetFirewallSecurityFilter -ErrorAction Stop)) { $security[([string] $filter.InstanceID).ToLowerInvariant()] = $filter }
    foreach ($rule in $ruleList) {
        $id = ([string] $rule.InstanceID).ToLowerInvariant()
        [void] $details.Add((ConvertTo-RiseFirewallDetail -Rule $rule -Port $port[$id] -Address $address[$id] -Application $application[$id] -Service $service[$id] -Security $security[$id] -KeywordNames $keywordNames))
    }
    return , $details.ToArray()
}

#endregion

#region De host doet geen updates

# De vaste kern die de probe altijd controleert, ook als de lockdown van de build er niets over vastlegde: de dienst van Windows Update en de
# twee diensten van Edge Update (die ook WebView2 bijwerken), en de geplande taken van Edge Update en de updates van Office (Click-to-Run).
# Een dienst of taak die er niet is, telt niet. De lockdown zet er meer uit (UsoSvc, de taken van Windows Update, de Update Orchestrator en
# WaaSMedic); wat hij als uitgezet of al uit vastlegde (state\lockdown.json) controleert de probe ook, wat hij overslaat (skipped) niet.
# BITS en Delivery Optimization staan er bewust niet in: Learn zegt dat BITS niet op Disabled hoort te staan, en Delivery Optimization gaat uit via beleid.
$script:RiseHostUpdateServices = @('wuauserv', 'edgeupdate', 'edgeupdatem')
$script:RiseHostUpdateTaskPatterns = @('\MicrosoftEdgeUpdate*', '\Microsoft\Office\Office Automatic Updates*', '\Microsoft\Office\Office Feature Updates*')

# Wat de probe nodig heeft om te zien of de updates van de host uit staan: de staat van de lockdown (state\lockdown.json), het opstarttype van
# de diensten uit de kern en uit de lockdown, en de staat van de geplande taken die bij de kern passen of die de lockdown uitzette. Alleen
# opdrachten (Get-Service, Get-ScheduledTask) en het lezen van een JSON-bestand; ServiceReader (param($Name): {Name, StartType} of $null) en
# TaskReader ({Path, Name, State} voor alle taken) zijn providers voor de tests.
function Get-RiseHostUpdateState {
    [CmdletBinding()]
    param([scriptblock] $ServiceReader, [scriptblock] $TaskReader)
    if ($null -eq $ServiceReader) {
        $ServiceReader = {
            param([string] $Name)
            $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
            if ($null -eq $service) { return $null }
            return [pscustomobject]@{ Name = [string] $service.Name; StartType = [string] $service.StartType }
        }
    }
    if ($null -eq $TaskReader) {
        $TaskReader = {
            foreach ($task in @(Get-ScheduledTask -ErrorAction Stop)) {
                [pscustomobject]@{ Path = [string] $task.TaskPath; Name = [string] $task.TaskName; State = [string] $task.State }
            }
        }
    }
    $lockdown = Read-RiseJsonSafe -Path ([System.IO.Path]::Combine((Get-RisePath -Name State), 'lockdown.json'))
    $serviceNames = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $taskNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $script:RiseHostUpdateServices) { [void] $serviceNames.Add($name) }
    if (Test-RiseObject $lockdown) {
        $steps = (Get-RisePropertyBox $lockdown 'steps').Value
        if (Test-RiseArray $steps) {
            foreach ($step in $steps) {
                $stepName = [string] (Get-RisePropertyValue $step 'name')
                if ($stepName -cne 'services' -and $stepName -cne 'tasks') { continue }
                foreach ($listName in 'changed', 'unchanged') {
                    foreach ($entry in (ConvertTo-RiseFlatList (Get-RisePropertyBox $step $listName).Value)) {
                        if ($stepName -ceq 'services') { [void] $serviceNames.Add([string] $entry) }
                        else { [void] $taskNames.Add([string] $entry) }
                    }
                }
            }
        }
    }
    $services = New-Object System.Collections.Generic.List[object]
    foreach ($name in $serviceNames) {
        $service = & $ServiceReader $name
        if ($null -eq $service) { continue }
        [void] $services.Add([pscustomobject]@{ Name = [string] (Get-RiseAnyProperty $service @('Name')); StartType = [string] (Get-RiseAnyProperty $service @('StartType')) })
    }
    $tasks = New-Object System.Collections.Generic.List[object]
    foreach ($task in (ConvertTo-RiseFlatList (& $TaskReader))) {
        $full = ([string] (Get-RiseAnyProperty $task @('Path'))) + ([string] (Get-RiseAnyProperty $task @('Name')))
        $selected = $taskNames.Contains($full)
        foreach ($pattern in $script:RiseHostUpdateTaskPatterns) {
            if ($full -like $pattern) { $selected = $true }
        }
        if ($selected) { [void] $tasks.Add([pscustomobject]@{ Name = $full; State = [string] (Get-RiseAnyProperty $task @('State')) }) }
    }
    return [pscustomobject]@{ Lockdown = $lockdown; Services = [object[]] $services.ToArray(); Tasks = [object[]] $tasks.ToArray() }
}

# De controle zelf, zonder machine: waar als de lockdown van de build er is (met de stap services), en elke dienst en taak in State
# (Get-RiseHostUpdateState) op Disabled staat. Zonder staat of zonder lockdown is het onwaar (fail-closed).
function Test-RiseHostUpdatesOff {
    [CmdletBinding()]
    param([AllowNull()] $State)
    if (-not (Test-RiseObject $State)) { return $false }
    $lockdown = Get-RisePropertyValue $State 'Lockdown'
    if (-not (Test-RiseObject $lockdown)) { return $false }
    $steps = (Get-RisePropertyBox $lockdown 'steps').Value
    if (-not (Test-RiseArray $steps)) { return $false }
    $stepNames = @($steps | ForEach-Object { [string] (Get-RisePropertyValue $_ 'name') })
    if ($stepNames -cnotcontains 'services') { return $false }
    $services = (Get-RisePropertyBox $State 'Services').Value
    $tasks = (Get-RisePropertyBox $State 'Tasks').Value
    if (-not (Test-RiseArray $services) -or -not (Test-RiseArray $tasks)) { return $false }
    foreach ($service in $services) {
        if (([string] (Get-RisePropertyValue $service 'StartType')) -ine 'Disabled') { return $false }
    }
    foreach ($task in $tasks) {
        if (([string] (Get-RisePropertyValue $task 'State')) -ine 'Disabled') { return $false }
    }
    return $true
}

# De bewaker (taak 'RISE Update Guard', bin\update-guard.ps1): elke dienst en taak van Get-RiseHostUpdateState die niet op Disabled staat, weer uit. Nodig omdat
# Windows wuauserv na de eerste start weer op Handmatig zet (vermoedelijk WaaSMedic; gemeten op 2026-12-31, ongeveer 11 minuten na het opstarten van een test-VM).
# Zonder -Apply is het een plan. Op de bouw-VM (state\build-vm.marker) en voor een geslaagde eerste start doet ze niets. Providers (tests): ServiceReader en
# TaskReader (zie Get-RiseHostUpdateState), Service (de provider van Set-RiseServiceDisabled) en DisableTask (param($Path, $Name)). Wat Windows niet laat
# uitzetten (beschermde diensten en taken), komt in Failed; de probe-check hostUpdatesOff meldt het dan.
function Invoke-RiseUpdateGuard {
    [CmdletBinding()]
    param([switch] $Apply, [AllowNull()][hashtable] $Providers)
    $changed = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]
    $skipped = ''
    if (Test-RiseBuildMarker) { $skipped = 'build-vm' }
    elseif (([string] (Get-RisePropertyValue (Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)) 'result')) -cne 'success') { $skipped = 'first-boot-incomplete' }
    if ($skipped) { return [pscustomobject]@{ Skipped = $skipped; Changed = [string[]] @(); Failed = [string[]] @() } }

    $readers = @{}
    $serviceProvider = $null
    $disableTask = { param($Path, $Name) [void] (Disable-ScheduledTask -TaskPath $Path -TaskName $Name -ErrorAction Stop) }
    if ($null -ne $Providers) {
        foreach ($key in 'ServiceReader', 'TaskReader') {
            if ($Providers.ContainsKey($key)) { $readers[$key] = $Providers[$key] }
        }
        if ($Providers.ContainsKey('Service')) { $serviceProvider = $Providers['Service'] }
        if ($Providers.ContainsKey('DisableTask')) { $disableTask = $Providers['DisableTask'] }
    }
    $state = Get-RiseHostUpdateState @readers
    foreach ($service in $state.Services) {
        if ($service.StartType -ieq 'Disabled') { continue }
        $result = Set-RiseServiceDisabled -Name $service.Name -Apply:$Apply -Provider $serviceProvider
        $line = 'dienst ' + $service.Name + ' (' + $result.Before + ')'
        if ($result.Ok) { [void] $changed.Add($line) }
        elseif ($result.Failure) { [void] $failed.Add($line + ' is nu ' + $result.After + ' (' + $result.Failure + ')') }
        else { [void] $failed.Add($line + ' is nu ' + $result.After) }
    }
    foreach ($task in $state.Tasks) {
        if ($task.State -ieq 'Disabled') { continue }
        $line = 'taak ' + $task.Name + ' (' + $task.State + ')'
        if (-not $Apply) { [void] $changed.Add($line); continue }
        $cut = $task.Name.LastIndexOf('\') + 1
        try {
            & $disableTask $task.Name.Substring(0, $cut) $task.Name.Substring($cut)
            [void] $changed.Add($line)
        }
        catch {
            [void] $failed.Add($line + ': ' + (ConvertTo-RiseAscii -Text $_.Exception.Message -MaxLength 200))
        }
    }
    return [pscustomobject]@{ Skipped = ''; Changed = [string[]] $changed.ToArray(); Failed = [string[]] $failed.ToArray() }
}

# De taak 'RISE Update Guard': als SYSTEM update-guard.ps1 -Apply, bij het opstarten (en daarna elk kwartier) en zodra het opstarttype van Windows Update, de
# Update Orchestrator of Edge Update verandert (Service Control Manager, gebeurtenis 7040; param4 is de naam van de dienst). Queue: de wijziging van de bewaker
# zelf geeft weer een 7040, en die volgende ronde vindt dan niets meer te doen.
function New-RiseUpdateGuardTaskXml {
    [CmdletBinding()]
    param(
        [string] $ScriptPath = 'C:\RISE\bin\update-guard.ps1',
        [string] $PowerShellPath
    )
    if (-not $PowerShellPath) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $PowerShellPath = Join-Path $windows 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = New-RiseScriptCommandLine -ScriptPath $ScriptPath -ScriptArguments '-Apply'
    $watched = @('wuauserv', 'UsoSvc', 'edgeupdate', 'edgeupdatem' | ForEach-Object { "Data[@Name='param4']='$_'" }) -join ' or '
    $query = '<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[Provider[@Name=''Service Control Manager''] and EventID=7040]] and *[EventData[' + $watched + ']]</Select></Query></QueryList>'
    $lines = @(
        '<?xml version="1.0" encoding="UTF-16"?>',
        '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
        '  <RegistrationInfo>',
        '    <Description>RISE: de host doet geen updates. Zet de diensten en taken van Windows Update, Edge Update en de Office-updates weer uit als Windows ze aanzet.</Description>',
        '  </RegistrationInfo>',
        '  <Triggers>',
        '    <BootTrigger>',
        '      <Enabled>true</Enabled>',
        '      <Repetition>',
        '        <Interval>PT15M</Interval>',
        '        <StopAtDurationEnd>false</StopAtDurationEnd>',
        '      </Repetition>',
        '      <Delay>PT1M</Delay>',
        '    </BootTrigger>',
        '    <EventTrigger>',
        '      <Enabled>true</Enabled>',
        ('      <Subscription>' + [System.Security.SecurityElement]::Escape($query) + '</Subscription>'),
        '    </EventTrigger>',
        '  </Triggers>',
        '  <Principals>',
        '    <Principal id="Author">',
        '      <UserId>S-1-5-18</UserId>',
        '      <RunLevel>HighestAvailable</RunLevel>',
        '    </Principal>',
        '  </Principals>',
        '  <Settings>',
        '    <MultipleInstancesPolicy>Queue</MultipleInstancesPolicy>',
        '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
        '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
        '    <AllowHardTerminate>true</AllowHardTerminate>',
        '    <StartWhenAvailable>true</StartWhenAvailable>',
        '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
        '    <AllowStartOnDemand>true</AllowStartOnDemand>',
        '    <Enabled>true</Enabled>',
        '    <Hidden>false</Hidden>',
        '    <ExecutionTimeLimit>PT5M</ExecutionTimeLimit>',
        '    <Priority>7</Priority>',
        '  </Settings>',
        '  <Actions Context="Author">',
        '    <Exec>',
        ('      <Command>' + [System.Security.SecurityElement]::Escape($PowerShellPath) + '</Command>'),
        ('      <Arguments>' + [System.Security.SecurityElement]::Escape($arguments) + '</Arguments>'),
        '    </Exec>',
        '  </Actions>',
        '</Task>'
    )
    return ($lines -join "`r`n")
}

#endregion

$script:RiseChecks = @(
    @{ Name = 'firstBootCompleted'; Code = 'first-boot-incomplete'; Test = {
            param($d)
            return ((Test-RiseObject $d.FirstBoot) -and ((Get-RisePropertyValue $d.FirstBoot 'result') -ceq 'success'))
        }
    },
    @{ Name = 'rebootDone'; Code = 'reboot-pending'; Test = {
            param($d)
            return (Test-RiseRebootDone -FirstBoot $d.FirstBoot -BootTime $d.BootTime)
        }
    },
    @{ Name = 'profileValid'; Code = 'profile-invalid'; Test = {
            param($d)
            return [bool] (Test-RiseProfile -Profile $d.Profile -Ceiling $d.Ceiling).Valid
        }
    },
    @{ Name = 'profileApplied'; Code = 'profile-not-applied'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.Applied) -or -not (Test-RiseMatch $d.ProfileHash $script:RisePattern.Sha256)) { return $false }
            $sameHash = ((Get-RisePropertyValue $d.Applied 'profileSha256') -ceq $d.ProfileHash)
            $sameId = ((Get-RisePropertyValue $d.Profile 'profileId') -ceq (Get-RisePropertyValue $d.Applied 'profileId'))
            return ($sameHash -and $sameId)
        }
    },
    @{ Name = 'appControlAllowEnforced'; Code = 'appcontrol-allow-not-enforced'; Test = {
            param($d)
            $status = Get-RiseAppControlStatus -Policies $d.AppControl -Packs (Get-RiseProfilePackNames $d.Profile)
            return [bool] ($status.Allow.Enforced -and $status.PacksEnforced)
        }
    },
    @{ Name = 'appControlDenyEnforced'; Code = 'appcontrol-deny-not-enforced'; Test = {
            param($d)
            $status = Get-RiseAppControlStatus -Policies $d.AppControl -Packs @()
            return [bool] $status.Deny.Enforced
        }
    },
    @{ Name = 'appControlNoForeignPacks'; Code = 'appcontrol-foreign-pack'; Test = {
            param($d)
            if ($null -eq $d.ForeignPacks) { return $false }
            return (@($d.ForeignPacks).Count -eq 0)
        }
    },
    @{ Name = 'commandLineAuditingOff'; Code = 'cmdline-auditing-on'; Test = {
            param($d)
            if ($null -eq $d.CommandLineAudit) { return $false }
            return (@($d.CommandLineAudit).Count -eq 0)
        }
    },
    @{ Name = 'vbsRunning'; Code = 'vbs-not-running'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.DeviceGuard)) { return $false }
            return ([int] (Get-RisePropertyValue $d.DeviceGuard 'VirtualizationBasedSecurityStatus') -eq 2)
        }
    },
    @{ Name = 'hvciRunning'; Code = 'hvci-not-running'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.DeviceGuard)) { return $false }
            $running = (Get-RisePropertyBox $d.DeviceGuard 'SecurityServicesRunning').Value
            return (@($running | ForEach-Object { [int] $_ }) -contains 2)
        }
    },
    @{ Name = 'winrmClosed'; Code = 'winrm-listening'; Test = {
            param($d)
            if ($null -eq $d.Listeners) { return $false }
            $ports = @($d.Listeners | ForEach-Object { [int] $_ })
            return (($ports -notcontains 5985) -and ($ports -notcontains 5986))
        }
    },
    @{ Name = 'firewallDefaultBlock'; Code = 'firewall-not-default-block'; Test = {
            param($d)
            $profiles = @($d.FirewallProfiles | Where-Object { $null -ne $_ })
            foreach ($wanted in 'Domain', 'Private', 'Public') {
                $found = @($profiles | Where-Object { ([string] (Get-RiseAnyProperty $_ @('Name'))) -ieq $wanted })
                if ($found.Count -ne 1) { return $false }
                if (([string] (Get-RiseAnyProperty $found[0] @('DefaultOutboundAction'))) -ine 'Block') { return $false }
                if (([string] (Get-RiseAnyProperty $found[0] @('DefaultInboundAction'))) -ine 'Block') { return $false }
                $enabled = Get-RiseAnyProperty $found[0] @('Enabled')
                if ($null -ne $enabled -and ([string] $enabled) -ine 'True') { return $false }
            }
            return $true
        }
    },
    @{ Name = 'firewallRulesMatch'; Code = 'firewall-rules-differ'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.FirewallExpected) -or $null -eq $d.FirewallRules) { return $false }
            $expectedRules = (Get-RisePropertyBox $d.FirewallExpected 'rules').Value
            $expected = @($expectedRules | ForEach-Object { ([string] $_).ToLowerInvariant() } | Sort-Object -Unique)
            $actual = @($d.FirewallRules | ForEach-Object { ([string] $_).ToLowerInvariant() } | Sort-Object -Unique)
            if ($expected.Count -eq 0) { return $false }
            if (($expected -join '|') -cne ($actual -join '|')) { return $false }
            # De namen kloppen. Elke regel moet ook doen wat het plan wilde: richting, actie, protocol, poorten,
            # adressen en de binding aan een service of programma.
            $details = Test-RiseFirewallDetails -ExpectedDetails (Get-RisePropertyBox $d.FirewallExpected 'details').Value -ActualDetails $d.FirewallDetails -Names $expected
            return [bool] $details.Ok
        }
    },
    # De hosts in de regels (Edge-websites, KMS, ctldl, eindpunten) zijn trefwoorden met AutoResolve: Windows vult de adressen zelf in na een DNS-antwoord en wist ze bij elke herstart. Een regel zonder enig adres
    # geldt niet (standaard dicht), dus de VM is pas gereed als elk verwacht trefwoord bestaat, AutoResolve heeft, een adres heeft en geen adres dat niet mag (een platformadres; bij een eindpunt van het profiel ook geen
    # prive-adres). Meteen na een herstart is dit nog onwaar: de taak 'RISE Firewall Prehydrate' vult de adressen na ongeveer een minuut. Staat er geen lijst keywords in state\firewall-expected.json, dan is het onwaar.
    @{ Name = 'firewallKeywordsResolved'; Code = 'firewall-keywords-empty'; Test = {
            param($d)
            # Zonder bestand met verwachte regels meldt firewallRulesMatch het al. Zonder lijst keywords telt alleen of een regel een trefwoord verwacht (dan is het bestand onvolledig).
            if (-not (Test-RiseObject $d.FirewallExpected)) { return $true }
            $keywordBox = Get-RisePropertyBox $d.FirewallExpected 'keywords'
            if (-not $keywordBox.Exists) {
                foreach ($detail in (ConvertTo-RiseFlatList (Get-RisePropertyBox $d.FirewallExpected 'details').Value)) {
                    if ((ConvertTo-RiseFlatList (Get-RiseAnyProperty $detail @('remoteKeyword'))).Count -gt 0) { return $false }
                }
                return $true
            }
            if (-not (Test-RiseArray $keywordBox.Value)) { return $false }
            if ($keywordBox.Value.Count -eq 0) { return $true }
            if ($null -eq $d.FirewallKeywords) { return $false }
            $states = Get-RiseKeywordStates -Expected $keywordBox.Value -Rows $d.FirewallKeywords
            if ($states.Count -ne $keywordBox.Value.Count) { return $false }
            return (@($states | Where-Object { $_.State -cne 'ok' }).Count -eq 0)
        }
    },
    @{ Name = 'appLockerRunning'; Code = 'applocker-not-running'; Test = {
            param($d)
            return ((([string] $d.AppLockerService)) -ieq 'Running')
        }
    },
    @{ Name = 'appLockerRulesMatch'; Code = 'applocker-rules-differ'; Test = {
            param($d)
            if (-not (Test-RiseMatch $d.AppLockerExpected $script:RisePattern.Sha256)) { return $false }
            if (-not (Test-RiseMatch $d.AppLockerHash $script:RisePattern.Sha256)) { return $false }
            return ($d.AppLockerExpected -ceq $d.AppLockerHash)
        }
    },
    @{ Name = 'packsPresent'; Code = 'packs-missing'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.Profile) -or $null -eq $d.Packs) { return $false }
            $profilePacks = (Get-RisePropertyBox $d.Profile 'packs').Value
            $expectedCount = @($profilePacks).Count
            $statuses = @($d.Packs)
            if ($statuses.Count -lt $expectedCount) { return $false }
            foreach ($status in $statuses) {
                if (-not [bool] (Get-RisePropertyValue $status 'Ok')) { return $false }
            }
            return $true
        }
    },
    @{ Name = 'platformAppsPresent'; Code = 'platform-app-missing'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.Profile) -or $null -eq $d.PlatformApps) { return $false }
            $wanted = @((Get-RisePropertyBox $d.Profile 'apps').Value | Where-Object { Test-RisePlatformAppId $_ })
            $statuses = @($d.PlatformApps)
            if ($statuses.Count -lt $wanted.Count) { return $false }
            foreach ($status in $statuses) {
                if (-not [bool] (Get-RisePropertyValue $status 'Ok')) { return $false }
            }
            return $true
        }
    },
    @{ Name = 'edgePolicyPresent'; Code = 'edge-policy-missing'; Test = {
            param($d)
            return (Test-RiseEdgePolicy -Expected $d.EdgeExpected -Actual $d.EdgeActual)
        }
    },
    @{ Name = 'policyFilesMatch'; Code = 'policy-files-differ'; Test = {
            param($d)
            $files = $d.PolicyFiles
            if (-not (Test-RiseObject $files)) { return $false }
            $machine = Test-RisePolicyValues -Expected (Get-RisePropertyValue $files 'MachineExpected') -Actual (Get-RisePropertyValue $files 'MachineActual') -Scope 'machine'
            $nonAdmin = Test-RisePolicyValues -Expected (Get-RisePropertyValue $files 'NonAdminExpected') -Actual (Get-RisePropertyValue $files 'NonAdminActual') -Scope 'nonadmin'
            $gpt = ((Get-RisePropertyValue $files 'MachineGpt') -eq $true) -and ((Get-RisePropertyValue $files 'NonAdminGpt') -eq $true)
            return [bool] ($machine -and $nonAdmin -and $gpt)
        }
    },
    @{ Name = 'machinePolicyEffective'; Code = 'machine-policy-not-effective'; Test = {
            param($d)
            $files = $d.PolicyFiles
            if (-not (Test-RiseObject $files) -or $null -eq $d.MachineRegistry) { return $false }
            return [bool] (Test-RisePolicyValues -Expected (Get-RisePropertyValue $files 'MachineExpected') -Actual $d.MachineRegistry -Scope 'machine')
        }
    },
    # De host doet geen updates: de diensten en geplande taken van Windows Update, Edge Update en Office die de lockdown van de build uitzette (state\lockdown.json, stappen services en tasks), plus een vaste kern
    # ($script:RiseHostUpdateServices en $script:RiseHostUpdateTaskPatterns), staan nog uit. De beleidswaarden (NoAutoUpdate, een WUServer die niet bestaat, Defender zonder updates) controleren policyFilesMatch en
    # machinePolicyEffective al. Bestaat state\lockdown.json niet, dan is het onwaar. Of Windows Update Medic een dienst weer aanzet, is NIET GEMETEN: de probe laat dat dan zien.
    @{ Name = 'hostUpdatesOff'; Code = 'host-updates-on'; Test = {
            param($d)
            return (Test-RiseHostUpdatesOff -State $d.HostUpdates)
        }
    },
    @{ Name = 'shellPresent'; Code = 'shell-mismatch'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.Shell)) { return $false }
            $expected = Get-RisePropertyValue $d.Shell 'Expected'
            $actual = Get-RisePropertyValue $d.Shell 'Actual'
            if (-not (Test-RiseMatch $expected $script:RisePattern.Sha256) -or -not (Test-RiseMatch $actual $script:RisePattern.Sha256)) { return $false }
            return ($expected -ceq $actual)
        }
    },
    # De RISE-shell neemt dit profiel aan: RiseShell.exe --validate --check-files (dezelfde controle als bij het starten van de balk; Loader.Load) geeft afsluitcode 0 en 'OK profile=<id> apps=<n>'. shellPresent
    # bewijst alleen de hash van het bestand: de shell die een profiel of plafond afwijst (bijvoorbeeld een veld dat hij niet kent) liet de student zonder balk zitten terwijl de probe ready zei (ctl-shell, 25 december 2026).
    # Een provider die niet antwoordt, een time-out of een andere uitvoer telt als niet in orde.
    @{ Name = 'shellValidates'; Code = 'shell-rejects-profile'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.ShellValidation) -or -not (Test-RiseObject $d.Profile)) { return $false }
            if ((Get-RisePropertyValue $d.ShellValidation 'TimedOut') -eq $true) { return $false }
            $exit = Get-RisePropertyValue $d.ShellValidation 'ExitCode'
            if (($exit -isnot [int]) -and ($exit -isnot [long])) { return $false }
            if ($exit -ne 0) { return $false }
            $profileId = Get-RisePropertyValue $d.Profile 'profileId'
            if ($profileId -isnot [string]) { return $false }
            return (Test-RiseMatch (Get-RisePropertyValue $d.ShellValidation 'Output') ('\AOK profile=' + [regex]::Escape($profileId) + ' apps=[0-9]{1,3}\z'))
        }
    },
    # Het profiel van het tijdelijke account waarmee het image is vastgelegd (Prepare-Capture.ps1) is bij de eerste start opgeruimd. Een
    # provider die niet antwoordt, telt als niet in orde: dan is niet vast te stellen dat het weg is.
    @{ Name = 'captureLeftoverProfile'; Code = 'capture-leftover-profile'; Test = {
            param($d)
            if ($null -eq $d.CaptureLeftovers) { return $false }
            return (@($d.CaptureLeftovers).Count -eq 0)
        }
    },
    # De markering van de bouw-VM hoort er op een examen-VM niet te zijn: zolang ze er is, doet first-boot.ps1 niets en wordt de VM nooit
    # gereed. Prepare-Capture.ps1 haalt ze vlak voor sysprep weg; deze check vangt een markering die in het image is blijven staan. Een
    # provider die niet antwoordt, telt als niet in orde.
    @{ Name = 'buildMarkerAbsent'; Code = 'build-marker-present'; Test = {
            param($d)
            if ($null -eq $d.BuildMarker) { return $false }
            return (-not [bool] $d.BuildMarker)
        }
    },
    # De Windows-update die de vertraagde registratie van de XAML-pakketten herstelt (KB5072911) zit in het image. Dit bewijst NIET dat de pakketten zijn
    # geregistreerd en niet dat een aanmelding werkt: zie de regio 'De XAML-pakketten van Windows 11'. Een provider die niet antwoordt, telt als niet in orde.
    @{ Name = 'xamlFixPresent'; Code = 'xaml-fix-missing'; Test = {
            param($d)
            return (Test-RiseXamlFix -Windows $d.WindowsRevision)
        }
    },
    # De hulpmiddelen voor toegankelijkheid die een student kan starten volgens het effectieve AppLocker-beleid zijn precies die waar het profiel
    # true bij zet (zonder accessibility: geen enkel), en utilman.exe en sethc.exe zijn geweigerd. Dit leest de uitzonderingen op de regel voor de
    # map Windows in het effectieve beleid, niet een vastgelegde keuze: een beleid dat zonder uitzonderingen is gezet, is ook onwaar. Een provider
    # die niet antwoordt, telt als niet in orde.
    @{ Name = 'accessibilityMatches'; Code = 'accessibility-differs'; Test = {
            param($d)
            if (-not (Test-RiseObject $d.Profile) -or -not (Test-RiseObject $d.AppLockerAccessibility)) { return $false }
            if (-not [bool] (Get-RisePropertyValue $d.AppLockerAccessibility 'PolicyPresent')) { return $false }
            $wantedList = Get-RiseProfileAccessibility -Profile $d.Profile
            $wanted = @($wantedList | ForEach-Object { [string] $_ } | Sort-Object)
            $open = @((Get-RisePropertyBox $d.AppLockerAccessibility 'Open').Value | ForEach-Object { [string] $_ } | Sort-Object)
            $fixedOpen = @((Get-RisePropertyBox $d.AppLockerAccessibility 'FixedOpen').Value | ForEach-Object { [string] $_ })
            return ((($wanted -join ',') -ceq ($open -join ',')) -and ($fixedOpen.Count -eq 0))
        }
    },
    # AppLocker heeft in DEZE opstart een student geweigerd: de kanarie bij het opstarten (taak 'RISE Boot Canary', acceptance.ps1 -Canary -RecordState) startte als een tijdelijke standaardgebruiker een
    # programma dat het beleid weigert en schreef state\enforcement.json met uitkomst blocked en de opstarttijd van deze Windows-sessie. Zolang dat bewijs er niet is, is de VM niet gereed (fail-closed): de reden is
    # applocker-proof-pending (de kanarie loopt nog, of heeft deze opstart nog niet gedraaid: wachten) of applocker-not-enforcing (de kanarie vond geen blokkade of kon niet starten: herstarten of de VM vervangen).
    # Waarom per opstart: op een nieuwe VM handhaafde AppLocker na een herstart soms niet, terwijl de dienst draaide en het effectieve beleid klopte (drie runs op 25 december 2026).
    @{ Name = 'enforcementProven'; Code = 'applocker-not-enforcing'
        CodeFor = {
            param($d)
            return [string] (Test-RiseEnforcementProven -State $d.EnforcementState -BootTime $d.BootTime).Code
        }
        Test = {
            param($d)
            return [bool] (Test-RiseEnforcementProven -State $d.EnforcementState -BootTime $d.BootTime).Proven
        }
    }
)

function Invoke-RiseProvider {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Providers,
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][hashtable] $Errors,
        [object[]] $Arguments = @()
    )
    if (-not $Providers.ContainsKey($Name) -or $null -eq $Providers[$Name]) {
        $Errors[$Name] = 'provider-missing'
        return , $null
    }
    try {
        $value = & $Providers[$Name] @Arguments
        return , $value
    }
    catch {
        $Errors[$Name] = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 120
        return , $null
    }
}

# Providers: een tabel met scriptblocks die gegevens van de machine geven (zie
# New-RiseDefaultProviders). De controles zelf lezen alleen die gegevens, daarom kan elke
# controle offline worden getest. Een provider die een fout geeft, maakt de controle onwaar en
# zet probe-error in de redenen.
function Get-RiseReadiness {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Providers)
    $errors = @{}
    $d = @{}
    foreach ($name in 'FirstBoot', 'Profile', 'Ceiling', 'ProfileHash', 'Applied', 'DeviceGuard', 'Listeners',
        'FirewallProfiles', 'FirewallRules', 'FirewallExpected', 'FirewallKeywords', 'HostUpdates', 'AppLockerService', 'AppLockerHash', 'AppLockerExpected', 'AppLockerAccessibility', 'Shell', 'ShellValidation', 'EnforcementState', 'BootTime',
        'CommandLineAudit', 'CaptureLeftovers', 'BuildMarker', 'WindowsRevision') {
        $d[$name] = Invoke-RiseProvider -Providers $Providers -Name $name -Errors $errors
    }
    $d['AppControl'] = Invoke-RiseProvider -Providers $Providers -Name 'AppControl' -Errors $errors -Arguments @(, $d['Profile'])
    $d['FirewallDetails'] = $null
    if (Test-RiseObject $d['FirewallExpected']) {
        $firewallNames = @((Get-RisePropertyBox $d['FirewallExpected'] 'rules').Value | ForEach-Object { [string] $_ })
        if ($firewallNames.Count -gt 0) {
            $d['FirewallDetails'] = Invoke-RiseProvider -Providers $Providers -Name 'FirewallDetails' -Errors $errors -Arguments @(, $firewallNames)
        }
    }
    $d['Packs'] = $null
    $d['PlatformApps'] = $null
    $d['ForeignPacks'] = Invoke-RiseProvider -Providers $Providers -Name 'ForeignPacks' -Errors $errors -Arguments @($d['Profile'], $d['Ceiling'])
    $d['EdgeExpected'] = $null
    $d['EdgeActual'] = $null
    $d['PolicyFiles'] = $null
    $d['MachineRegistry'] = $null
    if ((Test-RiseObject $d['Profile']) -and (Test-RiseObject $d['Ceiling'])) {
        $d['Packs'] = Invoke-RiseProvider -Providers $Providers -Name 'Packs' -Errors $errors -Arguments @($d['Profile'], $d['Ceiling'])
        $d['PlatformApps'] = Invoke-RiseProvider -Providers $Providers -Name 'PlatformApps' -Errors $errors -Arguments @(, $d['Profile'])
        $d['EdgeExpected'] = Invoke-RiseProvider -Providers $Providers -Name 'EdgeExpected' -Errors $errors -Arguments @(, $d['Profile'])
        if ($null -ne $d['EdgeExpected']) {
            $keys = @($d['EdgeExpected'] | ForEach-Object { [string] (Get-RiseAnyProperty $_ @('key')) } | Where-Object { $_ } | Select-Object -Unique)
            $d['EdgeActual'] = Invoke-RiseProvider -Providers $Providers -Name 'EdgeActual' -Errors $errors -Arguments @(, $keys)
        }
        $d['PolicyFiles'] = Invoke-RiseProvider -Providers $Providers -Name 'PolicyFiles' -Errors $errors -Arguments @(, $d['Profile'])
        # De echte registerwaarden van alle instellingen van de computer. De uitkomst van gpupdate zegt niets: zonder
        # gpt.ini gaf gpupdate op de runner code 0 terwijl geen enkele waarde was toegepast.
        if (Test-RiseObject $d['PolicyFiles']) {
            $machineKeys = Get-RiseSettingKeys -Settings (Get-RisePropertyValue $d['PolicyFiles'] 'MachineExpected')
            if ($machineKeys.Count -gt 0) {
                $d['MachineRegistry'] = Invoke-RiseProvider -Providers $Providers -Name 'MachineRegistry' -Errors $errors -Arguments @(, $machineKeys)
            }
        }
    }

    $checks = [ordered]@{}
    $reasons = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $script:RiseChecks) {
        $ok = $false
        try {
            $ok = [bool] (& $entry.Test $d)
        }
        catch {
            $ok = $false
            $errors[$entry.Name] = 'check-exception'
        }
        $checks[$entry.Name] = $ok
        if (-not $ok) {
            # Een check kan de reden zelf bepalen (CodeFor), zoals enforcementProven: wachten of niet handhaven. Een code die niet klopt, valt terug op de vaste code.
            $code = [string] $entry.Code
            if ($entry.ContainsKey('CodeFor')) {
                try { $code = [string] (& $entry.CodeFor $d) } catch { $code = [string] $entry.Code }
                if (-not (Test-RiseMatch $code $script:RisePattern.Code)) { $code = [string] $entry.Code }
            }
            [void] $reasons.Add($code)
        }
    }
    if ($errors.Count -gt 0) { [void] $reasons.Add('probe-error') }
    $profileId = $null
    if ((Test-RiseObject $d['Profile']) -and (Test-RiseMatch (Get-RisePropertyValue $d['Profile'] 'profileId') $script:RisePattern.ProfileId)) {
        $profileId = [string] (Get-RisePropertyValue $d['Profile'] 'profileId')
    }
    return [pscustomobject]@{
        Ready     = ($reasons.Count -eq 0)
        Checks    = $checks
        Reasons   = [string[]] $reasons.ToArray()
        Errors    = $errors
        ProfileId = $profileId
    }
}

function New-RiseProbeFallbackJson {
    [CmdletBinding()]
    param([string] $Reason = 'probe-error', [datetime] $Time = [datetime]::UtcNow)
    if (-not (Test-RiseMatch $Reason $script:RisePattern.Code)) { $Reason = 'probe-error' }
    return ('{"schema":1,"ready":false,"imageVersion":null,"windowsBuild":null,"profile":null,"reasons":["' + $Reason +
        '"],"checks":{},"time":"' + (Format-RiseTime -Time $Time) + '"}')
}

# Het resultaat voor de engine: compact, ASCII, geldig volgens probe.schema.json en kleiner dan
# 3500 bytes. Een lijst die te groot wordt, wordt ingekort; blijft het te groot, dan geeft de functie
# het minimale document.
function New-RiseProbeResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Readiness,
        [AllowNull()] $ImageInfo,
        [AllowNull()][string] $ProfileId,
        [datetime] $Time = [datetime]::UtcNow
    )
    $limit = 3400
    $checks = [ordered]@{}
    foreach ($name in $Readiness.Checks.Keys) {
        if (Test-RiseMatch ([string] $name) '\A[A-Za-z][A-Za-z0-9]{0,47}\z') { $checks[[string] $name] = [bool] $Readiness.Checks[$name] }
    }
    $allReasons = @($Readiness.Reasons | Where-Object { Test-RiseMatch $_ $script:RisePattern.Code })
    $version = $null
    $build = $null
    if ($null -ne $ImageInfo) {
        $version = Get-RiseAnyProperty $ImageInfo @('ImageVersion')
        $build = Get-RiseAnyProperty $ImageInfo @('WindowsBuild')
    }
    if (-not (Test-RiseMatch $version $script:RisePattern.VersionText)) { $version = $null }
    if (-not (Test-RiseMatch $build $script:RisePattern.VersionText)) { $build = $null }
    $profileValue = $null
    if (Test-RiseMatch $ProfileId $script:RisePattern.ProfileId) { $profileValue = $ProfileId }
    $ready = [bool] $Readiness.Ready -and ($allReasons.Count -eq 0)

    foreach ($count in 30, 15, 5, 1, 0) {
        $reasons = @($allReasons | Select-Object -First $count)
        $document = [ordered]@{
            schema       = 1
            ready        = $ready
            imageVersion = $version
            windowsBuild = $build
            profile      = $profileValue
            reasons      = $reasons
            checks       = $checks
            time         = (Format-RiseTime -Time $Time)
        }
        $json = ConvertTo-Json -InputObject $document -Compress -Depth 5
        if ([System.Text.Encoding]::UTF8.GetByteCount($json) -lt $limit) { return $json }
    }
    return (New-RiseProbeFallbackJson -Reason 'probe-error' -Time $Time)
}

#endregion

#region Standaard-providers van de probe

$script:RiseShellPath = $null

function Get-RiseShellPath {
    [CmdletBinding()]
    param()
    if ($script:RiseShellPath) { return $script:RiseShellPath }
    $programFiles = $env:ProgramW6432
    if ([string]::IsNullOrEmpty($programFiles)) { $programFiles = $env:ProgramFiles }
    return (Join-Path $programFiles 'RISE\Shell\RiseShell.exe')
}

function Set-RiseShellPath {
    [CmdletBinding()]
    param([AllowNull()][string] $Path)
    $script:RiseShellPath = $Path
}

function Read-RiseJsonSafe {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    try {
        return , (Read-RiseJson -Path $Path)
    }
    catch {
        return , $null
    }
}

# De hash van een bestand uit policy\manifest.json. Het formaat van dat manifest staat nog niet vast (de build
# schrijft het); de functie leest een lijst files met path (of name, file, target) en sha256 (of hash), of een
# object files met per pad een hash. Het bestand wordt op de naam herkend. Staat het er niet in of zijn de hashes
# tegenstrijdig, dan is het antwoord $null.
function Get-RiseManifestHash {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $FileName, [string] $Path)
    if (-not $Path) { $Path = Get-RisePath -Name ManifestFile }
    $manifest = Read-RiseJsonSafe -Path $Path
    if ($null -eq $manifest) { return $null }
    $files = Get-RiseAnyProperty $manifest @('files')
    $entries = New-Object System.Collections.Generic.List[object]
    if (Test-RiseArray $files) {
        foreach ($entry in $files) {
            [void] $entries.Add(@{
                    Path = [string] (Get-RiseAnyProperty $entry @('path', 'name', 'file', 'target'))
                    Hash = [string] (Get-RiseAnyProperty $entry @('sha256', 'hash'))
                })
        }
    }
    elseif (Test-RiseObject $files) {
        foreach ($name in (Get-RisePropertyNames $files)) {
            $value = Get-RisePropertyValue $files $name
            if ($value -is [string]) {
                [void] $entries.Add(@{ Path = $name; Hash = $value })
            }
            else {
                [void] $entries.Add(@{ Path = $name; Hash = [string] (Get-RiseAnyProperty $value @('sha256', 'hash')) })
            }
        }
    }
    $hashes = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($entry in $entries) {
        $candidate = ([string] $entry.Path).Replace('/', '\')
        if (($candidate -ieq $FileName) -or $candidate.EndsWith('\' + $FileName, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($entry.Hash -match '\A[0-9a-fA-F]{64}\z') { [void] $hashes.Add($entry.Hash.ToLowerInvariant()) }
            else { return $null }
        }
    }
    if ($hashes.Count -ne 1) { return $null }
    return (@($hashes)[0])
}

# Get-RiseAppLockerState geeft de vingerafdruk van het effectieve beleid (Fingerprint, een SHA-256 over de regels,
# zonder namen en ID's). Set-RiseAppLockerPolicy geeft dezelfde vingerafdruk voor het beleid dat het zet. Deze functie
# accepteert ook een hash als tekst, of een object met Sha256 of Hash.
function ConvertTo-RiseAppLockerHash {
    [CmdletBinding()]
    param([AllowNull()] $State)
    if ($null -eq $State) { return $null }
    $text = $null
    if ($State -is [string]) {
        $text = $State
    }
    else {
        $hash = [string] (Get-RiseAnyProperty $State @('Fingerprint', 'Sha256', 'Hash', 'PolicyHash'))
        if ($hash -match '\A[0-9a-fA-F]{64}\z') { return $hash.ToLowerInvariant() }
        $text = [string] (Get-RiseAnyProperty $State @('Xml', 'PolicyXml', 'Policy'))
    }
    $text = $text.Trim()
    if ($text -match '\A[0-9a-fA-F]{64}\z') { return $text.ToLowerInvariant() }
    if ($text.StartsWith('<')) { return (Get-RiseStringSha256 -Text $text) }
    return $null
}

# Sleutel (kleine letters) -> naam (kleine letters) -> waarde met type (New-RiseRegistryLeaf), in de 64-bits
# weergave van HKLM. Het type komt uit GetValueKind: zonder type kan een tekst '1' een DWORD 1 vervangen.
function Get-RiseRegistryValues {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Keys)
    $result = @{}
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        foreach ($key in $Keys) {
            $handle = $base.OpenSubKey($key)
            if ($null -eq $handle) { continue }
            try {
                $values = @{}
                foreach ($name in $handle.GetValueNames()) {
                    $kind = [string] $handle.GetValueKind($name)
                    $value = $handle.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    $values[$name.ToLowerInvariant()] = New-RiseRegistryLeaf -Kind $kind -Value $value
                }
                $result[$key.ToLowerInvariant()] = $values
            }
            finally {
                $handle.Dispose()
            }
        }
    }
    finally {
        $base.Dispose()
    }
    return $result
}

# De Edge-instellingen van het profiel: de websitelijst en, als het profiel een startPage heeft, de startpagina.
# Get-RiseEdgeRegistrySettings controleert zelf dat de host van de startpagina in de lijst staat.
function Get-RiseEdgeSettingsForProfile {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Profile)
    if ($null -eq (Get-Command -Name 'Get-RiseEdgeRegistrySettings' -ErrorAction SilentlyContinue)) { throw 'policy-module-missing' }
    $siteList = (Get-RisePropertyBox $Profile 'sites').Value
    $sites = [string[]] @($siteList | ForEach-Object { [string] $_ })
    $startPage = Get-RiseProfileStartPage -Profile $Profile
    if ($null -ne $startPage) {
        $settings = Get-RiseEdgeRegistrySettings -Sites $sites -StartPage $startPage
    }
    else {
        $settings = Get-RiseEdgeRegistrySettings -Sites $sites
    }
    return , (ConvertTo-RiseFlatList $settings)
}

# Alle instellingen die het profiel in het Edge-beleid kan zetten (met een startpagina). Bestaande regels met
# deze sleutels en namen vervallen bij het schrijven, ook als het profiel ze nu niet zet.
function Get-RiseEdgeManagedSettings {
    [CmdletBinding()]
    param()
    $settings = Get-RiseEdgeRegistrySettings -Sites @('rise-purge.example') -StartPage 'https://rise-purge.example/'
    return , (ConvertTo-RiseFlatList $settings)
}

# De opstarttijd van de machine in UTC.
function Get-RiseBootTime {
    [CmdletBinding()]
    param()
    return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime()
}

function New-RiseDefaultProviders {
    [CmdletBinding()]
    param([string] $ShellPath)
    if ($ShellPath) { Set-RiseShellPath -Path $ShellPath }
    $p = @{}
    $p['FirstBoot'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile) }
    $p['Profile'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name ProfileFile) }
    $p['Ceiling'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name CeilingFile) }
    $p['ProfileHash'] = { Get-RiseFileSha256 -Path (Get-RisePath -Name ProfileFile) }
    $p['Applied'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name AppliedFile) }
    $p['BootTime'] = { Get-RiseBootTime }
    $p['AppControl'] = {
        param($Profile)
        if ($null -eq (Get-Command -Name 'Get-RiseAppControlState' -ErrorAction SilentlyContinue)) { throw 'appcontrol-module-missing' }
        $packs = Get-RiseProfilePackNames -Profile $Profile
        if ($packs.Count -gt 0) { $policies = ConvertTo-RiseFlatList (Get-RiseAppControlState -PackNames $packs) }
        else { $policies = ConvertTo-RiseFlatList (Get-RiseAppControlState) }
        return , $policies
    }
    $p['DeviceGuard'] = {
        $guard = Get-CimInstance -ClassName Win32_DeviceGuard -Namespace 'root\Microsoft\Windows\DeviceGuard' -ErrorAction Stop | Select-Object -First 1
        if ($null -eq $guard) { return $null }
        return [pscustomobject]@{
            VirtualizationBasedSecurityStatus = [int] $guard.VirtualizationBasedSecurityStatus
            SecurityServicesRunning           = [int[]] @($guard.SecurityServicesRunning | ForEach-Object { [int] $_ })
        }
    }
    $p['Listeners'] = {
        $ports = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object { [int] $_.Port })
        return , $ports
    }
    $p['FirewallProfiles'] = {
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{
                    Name                  = [string] $_.Name
                    Enabled               = [string] $_.Enabled
                    DefaultInboundAction  = [string] $_.DefaultInboundAction
                    DefaultOutboundAction = [string] $_.DefaultOutboundAction
                }
            })
        return , $profiles
    }
    $p['FirewallRules'] = {
        $names = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { ([string] $_.Enabled) -eq 'True' -and ([string] $_.PolicyStoreSourceType) -ne 'Dynamic' } |
                ForEach-Object { [string] $_.Name })
        return , $names
    }
    $p['FirewallDetails'] = {
        param($Names)
        $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($name in @($Names)) { [void] $wanted.Add([string] $name) }
        $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { $wanted.Contains([string] $_.Name) -and ([string] $_.Enabled) -eq 'True' -and ([string] $_.PolicyStoreSourceType) -ne 'Dynamic' })
        # De regels noemen alleen de ID's van hun trefwoorden; de tabel geeft de hostnamen. Een tabel die niet te lezen is, geeft een lege lijst: de regel
        # lijkt dan op een andere trefwoorden te wijzen en de vergelijking mislukt (fail-closed).
        $keywordTable = @()
        try { $keywordTable = @(Get-RiseKeywordTable) } catch { $keywordTable = @() }
        return , (Get-RiseFirewallRuleDetails -Rules $rules -Keywords $keywordTable)
    }
    $p['FirewallExpected'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name FirewallExpectedFile) }
    # De tabel met trefwoorden (met de adressen die Windows er nu bij heeft) voor firewallKeywordsResolved.
    $p['FirewallKeywords'] = { Get-RiseKeywordTable }
    # De diensten en geplande taken van de updates van de host voor hostUpdatesOff.
    $p['HostUpdates'] = { Get-RiseHostUpdateState }
    $p['AppLockerService'] = { [string] (Get-Service -Name 'AppIDSvc' -ErrorAction Stop).Status }
    $p['AppLockerStartType'] = { [string] (Get-Service -Name 'AppIDSvc' -ErrorAction Stop).StartType }
    $p['AppLockerHash'] = {
        if ($null -eq (Get-Command -Name 'Get-RiseAppLockerState' -ErrorAction SilentlyContinue)) { throw 'applocker-module-missing' }
        return (ConvertTo-RiseAppLockerHash -State (Get-RiseAppLockerState))
    }
    $p['AppLockerExpected'] = {
        $path = Get-RisePath -Name AppLockerHashFile
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        return ([System.IO.File]::ReadAllText($path).Trim().ToLowerInvariant())
    }
    # Welke hulpmiddelen voor toegankelijkheid een student volgens het effectieve beleid kan starten (de uitzonderingen op de regel voor de map Windows).
    $p['AppLockerAccessibility'] = {
        if ($null -eq (Get-Command -Name 'Get-RiseAppLockerAccessibility' -ErrorAction SilentlyContinue)) { throw 'applocker-module-missing' }
        return (Get-RiseAppLockerAccessibility -PolicyRoot (Get-RisePath -Name Policy))
    }
    $p['Packs'] = { param($Profile, $Ceiling) Get-RisePackStatus -Profile $Profile -Ceiling $Ceiling }
    # De opdrachtregel van procescreatie (gebeurtenis 4688) mag niet aan staan: het registratietoken staat tijdens de
    # installatie op de opdrachtregel van msiexec, en een ander beleid kan de waarde na de lockdown aanzetten.
    $p['CommandLineAudit'] = { Get-RiseCommandLineAuditingProblems }
    # De verweesde profielen van het tijdelijke account waarmee het image is vastgelegd: de eerste start ruimt ze op.
    $p['CaptureLeftovers'] = { Get-RiseCaptureLeftoverProfile }
    # De markering van de bouw-VM (state\build-vm.marker): op een examen-VM bestaat ze niet.
    $p['BuildMarker'] = { Test-RiseBuildMarker }
    # De Windows-versie (build en revisie) voor xamlFixPresent.
    $p['WindowsRevision'] = { Get-RiseWindowsRevision }
    $p['PlatformApps'] = { param($Profile) Get-RisePlatformAppStatus -Profile $Profile }
    $p['ForeignPacks'] = { param($Profile, $Ceiling) Get-RiseForeignPackPolicies -Profile $Profile -Ceiling $Ceiling }
    $p['EdgeExpected'] = { param($Profile) Get-RiseEdgeSettingsForProfile -Profile $Profile }
    $p['EdgeActual'] = { param($Keys) Get-RiseRegistryValues -Keys $Keys }
    $p['MachineRegistry'] = { param($Keys) Get-RiseRegistryValues -Keys $Keys }
    $p['PolicyFiles'] = { param($Profile) Get-RisePolicyFiles -Profile $Profile }
    $p['Shell'] = {
        [pscustomobject]@{
            Expected = (Get-RiseManifestHash -FileName 'RiseShell.exe')
            Actual   = (Get-RiseFileSha256 -Path (Get-RiseShellPath))
        }
    }
    # RiseShell.exe --validate --check-files als SYSTEM (alleen lezen) voor shellValidates, en de staat van de kanarie bij het opstarten voor enforcementProven.
    $p['ShellValidation'] = { Invoke-RiseShellValidation }
    $p['EnforcementState'] = { Read-RiseJsonSafe -Path (Get-RisePath -Name EnforcementFile) }
    return $p
}

#endregion

#region Eerste start

# De Entra-join: dsregcmd /status moet AzureAdJoined : YES melden.
function Test-RiseDsregcmdJoined {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Output)
    if ([string]::IsNullOrEmpty($Output)) { return $false }
    return [bool] [regex]::IsMatch($Output, '(?m)^\s*AzureAdJoined\s*:\s*YES\s*$')
}

function Get-RiseEntraJoined {
    [CmdletBinding()]
    param()
    $exe = Get-RiseNativePath -Relative 'dsregcmd.exe'
    $output = (& $exe /status 2>&1 | Out-String)
    return (Test-RiseDsregcmdJoined -Output $output)
}

# Het tenant-id van de join. Learn ('Troubleshoot devices by using the dsregcmd command'): de sectie 'Tenant Details' van
# dsregcmd /status toont TenantId als het apparaat Entra joined of hybrid joined is. Geeft het id in kleine letters terug,
# of $null als de uitvoer het id niet precies een keer bevat.
function Get-RiseDsregcmdTenantId {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Output)
    if ([string]::IsNullOrEmpty($Output)) { return $null }
    $found = [regex]::Matches($Output, '(?m)^\s*TenantId\s*:\s*([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\s*$')
    if ($found.Count -ne 1) { return $null }
    return $found[0].Groups[1].Value.ToLowerInvariant()
}

function Get-RiseEntraTenantId {
    [CmdletBinding()]
    param()
    $exe = Get-RiseNativePath -Relative 'dsregcmd.exe'
    $output = (& $exe /status 2>&1 | Out-String)
    return (Get-RiseDsregcmdTenantId -Output $output)
}

# AzureAdJoined : YES zegt niet in welke tenant het apparaat zit. Heeft het profiel een tenantId, dan moet het tenant van de
# join daaraan gelijk zijn. Result: not-checked (het profiel kent geen tenantId: alleen melden), match, mismatch of
# unreadable (het profiel kent er een, maar dsregcmd gaf geen id). Het id van de join komt alleen in het logboek van de VM.
function Test-RiseEntraTenant {
    [CmdletBinding()]
    param([AllowNull()] $Profile, [AllowNull()][AllowEmptyString()][string] $Actual)
    $box = Get-RisePropertyBox $Profile 'tenantId'
    if (-not $box.Exists) { return [pscustomobject]@{ Result = 'not-checked'; Code = $null } }
    if (-not (Test-RiseMatch $box.Value $script:RisePattern.TenantId)) { return [pscustomobject]@{ Result = 'unreadable'; Code = 'tenant-unreadable' } }
    if (-not (Test-RiseMatch $Actual $script:RisePattern.TenantId)) { return [pscustomobject]@{ Result = 'unreadable'; Code = 'tenant-unreadable' } }
    if ([string]::Equals([string] $box.Value, $Actual, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ Result = 'match'; Code = $null }
    }
    return [pscustomobject]@{ Result = 'mismatch'; Code = 'tenant-mismatch' }
}

# Wacht tot Test waar is, hoogstens TimeoutSeconds. Test, Sleep en Now zijn te vervangen voor tests.
function Wait-RiseEntraJoin {
    [CmdletBinding()]
    param(
        [int] $TimeoutSeconds = 1200,
        [int] $PollSeconds = 15,
        [scriptblock] $Test,
        [scriptblock] $Sleep,
        [scriptblock] $Now
    )
    if ($null -eq $Test) { $Test = { Get-RiseEntraJoined } }
    if ($null -eq $Sleep) { $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds } }
    if ($null -eq $Now) { $Now = { [datetime]::UtcNow } }
    $deadline = (& $Now).AddSeconds($TimeoutSeconds)
    while ($true) {
        $joined = $false
        try { $joined = [bool] (& $Test) } catch { $joined = $false }
        if ($joined) { return $true }
        if ((& $Now) -ge $deadline) { return $false }
        & $Sleep $PollSeconds
    }
}

function Get-RiseTcpListenerPorts {
    [CmdletBinding()]
    param()
    $ports = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object { [int] $_.Port })
    return , $ports
}

function New-RiseFirstBootState {
    [CmdletBinding()]
    param([int] $Attempts = 1, [string] $StartedTime, [datetime] $Time = [datetime]::UtcNow)
    if (-not $StartedTime) { $StartedTime = Format-RiseTime -Time $Time }
    return [ordered]@{
        schemaVersion = 1
        result        = 'running'
        attempts      = $Attempts
        startedTime   = $StartedTime
        finishedTime  = $null
        profileId     = $null
        profileSha256 = $null
        failure       = $null
        pendingReboot = $false
        pending       = @()
        bootTime      = $null
        steps         = @()
        checks        = [ordered]@{}
        appLockerProof = $null
    }
}

# Legt vast welk deel van het beleid pas na een herstart actief is (Pending: korte codes) en wanneer de machine
# is opgestart. De probe zegt pas ready als de machine daarna opnieuw is opgestart (controle rebootDone).
function Set-RiseFirstBootPending {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $State,
        [AllowEmptyCollection()][string[]] $Pending = @(),
        [AllowNull()] $BootTime
    )
    $codes = @($Pending | Where-Object { Test-RiseMatch $_ $script:RisePattern.Code } | Select-Object -Unique | Select-Object -First 10)
    $State['pending'] = [string[]] $codes
    $State['pendingReboot'] = ($codes.Count -gt 0)
    $utc = ConvertTo-RiseUtcTime $BootTime
    if ($null -ne $utc) { $State['bootTime'] = Format-RiseTime -Time $utc } else { $State['bootTime'] = $null }
}

function Set-RiseFirstBootStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $State,
        [Parameter(Mandatory)][ValidateSet('entra-join', 'profile', 'services', 'apply-profile', 'applocker-proof', 'self-check')][string] $Name,
        [Parameter(Mandatory)][ValidateSet('success', 'failed', 'skipped')][string] $Status,
        [string] $Code = 'ok',
        [datetime] $Time = [datetime]::UtcNow
    )
    if (-not (Test-RiseMatch $Code $script:RisePattern.Code)) { $Code = 'unknown' }
    $steps = @($State['steps'] | Where-Object { $_['name'] -ne $Name })
    $steps += [ordered]@{ name = $Name; status = $Status; time = (Format-RiseTime -Time $Time); code = $Code }
    $State['steps'] = $steps
}

function Complete-RiseFirstBootState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $State,
        [Parameter(Mandatory)][ValidateSet('success', 'failed')][string] $Result,
        [string] $Failure,
        [datetime] $Time = [datetime]::UtcNow
    )
    $State['result'] = $Result
    $State['finishedTime'] = Format-RiseTime -Time $Time
    if ($Result -eq 'failed') {
        if (-not (Test-RiseMatch $Failure $script:RisePattern.Code)) { $Failure = 'unknown' }
        $State['failure'] = $Failure
    }
    else {
        $State['failure'] = $null
    }
}

function Save-RiseFirstBootState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $State)
    Write-RiseJson -Path (Get-RisePath -Name FirstBootFile) -InputObject $State -Depth 6
}

function Get-RiseServiceInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        return [pscustomobject]@{ Name = $Name; Exists = $false; Status = 'Missing'; StartType = 'Missing' }
    }
    return [pscustomobject]@{ Name = $Name; Exists = $true; Status = [string] $service.Status; StartType = [string] $service.StartType }
}

# Stopt een service en zet haar op Disabled. Zonder -Apply is het een plan. Provider (voor tests):
# Get, Stop en Disable.
function Set-RiseServiceDisabled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [switch] $Apply,
        [hashtable] $Provider
    )
    $get = { param($ServiceName) Get-RiseServiceInfo -Name $ServiceName }
    $stop = {
        param($ServiceName)
        Stop-Service -Name $ServiceName -Force -ErrorAction Stop
        (Get-Service -Name $ServiceName -ErrorAction Stop).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    }
    $disable = { param($ServiceName) Set-Service -Name $ServiceName -StartupType Disabled -ErrorAction Stop }
    if ($null -ne $Provider) {
        if ($Provider.ContainsKey('Get')) { $get = $Provider['Get'] }
        if ($Provider.ContainsKey('Stop')) { $stop = $Provider['Stop'] }
        if ($Provider.ContainsKey('Disable')) { $disable = $Provider['Disable'] }
    }
    $before = & $get $Name
    $needStop = $before.Exists -and ($before.Status -ne 'Stopped')
    $needDisable = $before.Exists -and ($before.StartType -ne 'Disabled')
    $actions = @()
    if ($needStop) { $actions += 'stop' }
    if ($needDisable) { $actions += 'disable' }
    $ok = $true
    $after = $before
    $failure = $null
    if ($Apply -and $before.Exists) {
        try {
            if ($needStop) { & $stop $Name }
        }
        catch {
            $failure = 'stop-failed'
        }
        try {
            if ($needDisable) { & $disable $Name }
        }
        catch {
            $failure = 'disable-failed'
        }
        $after = & $get $Name
        $ok = ($after.Status -eq 'Stopped') -and ($after.StartType -eq 'Disabled')
    }
    return [pscustomobject]@{
        Name    = $Name
        Exists  = [bool] $before.Exists
        Before  = ($before.Status + '/' + $before.StartType)
        After   = ($after.Status + '/' + $after.StartType)
        Actions = [string[]] $actions
        Applied = [bool] $Apply
        Ok      = $ok
        Failure = $failure
    }
}

# De beleidsbestanden (.cip) van applicatiecontrole moeten in CiPolicies\Active staan, klaar voor de herstart: de twee
# basisbeleiden (base-allow, base-deny) en de aanvulling van elk pakket in het profiel. De kopie is bytegelijk aan
# het bronbestand in policy\appcontrol, daarom vergelijken we hashes. Missing noemt base-allow, base-deny of de pakketnaam.
function Test-RiseCipStaged {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $PolicyRoot,
        [AllowEmptyCollection()][string[]] $Packs = @(),
        [string] $ActivePath
    )
    if (-not $ActivePath) { $ActivePath = Join-Path (Get-RiseNativePath -Relative 'CodeIntegrity') 'CiPolicies\Active' }
    $activeHashes = @{}
    if (Test-Path -LiteralPath $ActivePath -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $ActivePath -Filter '*.cip' -File)) {
            $hash = Get-RiseFileSha256 -Path $file.FullName
            if ($hash) { $activeHashes[$hash] = $true }
        }
    }
    $appControl = Join-Path $PolicyRoot 'appcontrol'
    $wanted = New-Object System.Collections.Generic.List[object]
    [void] $wanted.Add(@{ Name = 'base-allow'; Path = (Join-Path $appControl 'base-allow.cip') })
    [void] $wanted.Add(@{ Name = 'base-deny'; Path = (Join-Path $appControl 'base-deny.cip') })
    foreach ($pack in $Packs) {
        [void] $wanted.Add(@{ Name = [string] $pack; Path = (Join-Path (Join-Path $appControl 'packs') ($pack + '.cip')) })
    }
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $wanted) {
        $sourceHash = Get-RiseFileSha256 -Path $entry.Path
        if ($null -eq $sourceHash -or -not $activeHashes.ContainsKey($sourceHash)) { [void] $missing.Add([string] $entry.Name) }
    }
    return [pscustomobject]@{ Ok = ($missing.Count -eq 0); Missing = [string[]] $missing.ToArray() }
}

# De namen van pakketten waarvan de RISE-aanvulling van applicatiecontrole in CiPolicies\Active staat terwijl het pakket niet
# in het profiel zit. Een tweede profiel op dezelfde VM laat de aanvullingen van het eerste staan; apply-profile.ps1 weigert dat
# (profile-change-refused) en de probe meldt het toch. Het beleids-ID van een aanvulling volgt uit de naam van het pakket
# (Get-RiseAppControlPolicyId), dus we herkennen alleen pakketten die we kennen: die van het plafond en die van policy\appcontrol\packs.
function Get-RiseForeignPackPolicies {
    [CmdletBinding()]
    param(
        [AllowNull()] $Profile,
        [AllowNull()] $Ceiling,
        [string] $PolicyRoot,
        [string] $ActivePath
    )
    if ($null -eq (Get-Command -Name 'Get-RiseAppControlPolicyId' -ErrorAction SilentlyContinue)) { throw 'appcontrol-module-missing' }
    if (-not $PolicyRoot) { $PolicyRoot = Get-RisePath -Name Policy }
    if (-not $ActivePath) { $ActivePath = Join-Path (Get-RiseNativePath -Relative 'CodeIntegrity') 'CiPolicies\Active' }
    $known = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    if (Test-RiseObject $Ceiling) {
        $ceilingPacks = (Get-RisePropertyBox $Ceiling 'packs').Value
        if (Test-RiseArray $ceilingPacks) {
            foreach ($pack in $ceilingPacks) {
                $name = Get-RisePropertyValue $pack 'name'
                if (Test-RiseMatch $name $script:RisePattern.PackName) { [void] $known.Add([string] $name) }
            }
        }
    }
    $packDirectory = Join-Path (Join-Path $PolicyRoot 'appcontrol') 'packs'
    if (Test-Path -LiteralPath $packDirectory -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $packDirectory -Filter '*.cip' -File)) {
            if (Test-RiseMatch $file.BaseName $script:RisePattern.PackName) { [void] $known.Add([string] $file.BaseName) }
        }
    }
    $active = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if (Test-Path -LiteralPath $ActivePath -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $ActivePath -Filter '*.cip' -File)) { [void] $active.Add($file.BaseName.Trim('{', '}')) }
    }
    $own = Get-RiseProfilePackNames -Profile $Profile
    $foreign = New-Object System.Collections.Generic.List[string]
    foreach ($name in $known) {
        if ($own -ccontains $name) { continue }
        $id = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name $name).ToString('D')
        if ($active.Contains($id)) { [void] $foreign.Add($name) }
    }
    return , ([string[]] $foreign.ToArray())
}

# Alleen SYSTEM en beheerders schrijven; studenten lezen (de shell leest het profiel).
function Protect-RiseStateFile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [scriptblock] $Protector)
    if ($null -eq $Protector) {
        $Protector = {
            param($FilePath)
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            $system = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $administrators = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $users = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($system, 'FullControl', 'Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($administrators, 'FullControl', 'Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($users, 'ReadAndExecute', 'Allow')))
            Set-Acl -LiteralPath $FilePath -AclObject $acl
        }
    }
    & $Protector $Path
}

# De opdracht waarmee een taak, Run Command of een extensie een script van de VM start: de call-operator, niet -File.
# Waarom. Onder een gehandhaafde beleidslaag (App Control of AppLocker) start een nieuwe powershell.exe in Constrained Language Mode, en een script dat het beleid vertrouwt draait in FullLanguage
# (Learn, about_Language_Modes: 'any script ... allowed by the policy runs in FullLanguage mode'; 'additional restrictions to dot-sourcing'). -File voert het script uit in het bereik van de nieuwe sessie ('dot-sourced',
# Learn, about_PowerShell_exe), en een FullLanguage-script laat PowerShell niet in een ConstrainedLanguage-sessie dot-sourcen (PowerShell-team, 'PowerShell Constrained Language mode and the Dot-Source Operator': 'omit the . operator').
# Gemeten door core op 25 december 2026 op 2026.12.5 (gehandhaafde verbodsbasis, toegestane lijst in audit): een nieuw powershell.exe-proces met -NoProfile -ExecutionPolicy Bypass -File C:\RISE\probe.ps1, als SYSTEM gestart, gaf afsluitcode 1 en
# 'Cannot dot-source this command because it was defined in a different language mode'; met de call-operator werkte het; op 2026.12.4 (alles audit) werkte -File nog.
# De afsluitcode. -Command maakt van elke afsluitcode behalve 0 en 1 een 1 (Learn, about_PowerShell_exe), en een script met een syntaxfout geeft met alleen '; exit $LASTEXITCODE' afsluitcode 0 (gemeten in Windows PowerShell 5.1):
# daarom 'try { & <script> ...; exit $LASTEXITCODE } catch { ...; exit 1 }'. Het script krijgt zo zijn eigen afsluitcode terug en elke fout die het script zelf niet afvangt (een uitzondering, een syntaxfout, een script dat ontbreekt) is 1.
# Gemeten (Windows PowerShell 5.1): met -File blijft de foutuitvoer van zo'n fout zichtbaar (een Run Command toont hem), met een catch zonder uitvoer verdween hij: de catch schrijft daarom een regel 'FOUT: <bericht>'
# (witruimte samengevouwen, alleen ASCII, hoogstens 500 tekens; alleen operatoren, geen .NET-aanroepen, zodat het ook in Constrained Language Mode werkt).
# Een verschil met -File (gemeten): een script dat zonder eigen exit eindigt geeft met -File afsluitcode 0, maar met de call-operator de laatste $LASTEXITCODE van een programma dat het zelf startte. Elk script dat dit start eindigt daarom
# met een eigen exit (Test-RuntimeScriptEntry.vm.ps1 controleert dat).
# Het pad staat tussen enkele aanhalingstekens (een enkel teken erin wordt verdubbeld); een dubbel aanhalingsteken of een regeleinde in het pad of de argumenten kan niet (het geheel staat tussen dubbele aanhalingstekens).
# Een bindingsfout van een parameter kan de opgegeven waarde in zijn bericht noemen: een parameter met een geheim (-RegistrationToken) heeft daarom geen Validate*-attribuut (Test-RuntimeScriptEntry.vm.ps1 controleert dat).
function New-RiseScriptCommandText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $ScriptPath,
        [AllowEmptyString()][string] $ScriptArguments = ''
    )
    if ($ScriptPath -cmatch '["\r\n]') { throw 'script-path-invalid' }
    if ($ScriptArguments -cmatch '["\r\n]') { throw 'script-arguments-invalid' }
    $call = '& ''' + $ScriptPath.Replace('''', '''''') + ''''
    if (-not [string]::IsNullOrWhiteSpace($ScriptArguments)) { $call += ' ' + $ScriptArguments.Trim() }
    $handler = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
    return ('try { ' + $call + '; exit $LASTEXITCODE } ' + $handler)
}

# De argumenten van powershell.exe voor een taak (de actie in de XML) of een opdrachtregel: -Command met de tekst van New-RiseScriptCommandText.
function New-RiseScriptCommandLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $ScriptPath,
        [AllowEmptyString()][string] $ScriptArguments = ''
    )
    return ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + (New-RiseScriptCommandText -ScriptPath $ScriptPath -ScriptArguments $ScriptArguments) + '"')
}

function New-RiseFirstBootTaskXml {
    [CmdletBinding()]
    param(
        [string] $ScriptPath = 'C:\RISE\bin\first-boot.ps1',
        [string] $PowerShellPath
    )
    if (-not $PowerShellPath) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $PowerShellPath = Join-Path $windows 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = New-RiseScriptCommandLine -ScriptPath $ScriptPath -ScriptArguments '-Apply'
    $lines = @(
        '<?xml version="1.0" encoding="UTF-16"?>',
        '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
        '  <RegistrationInfo>',
        '    <Description>RISE: eerste start van een VM uit het examenimage. De taak zet zichzelf uit na een geslaagde eerste start.</Description>',
        '  </RegistrationInfo>',
        '  <Triggers>',
        '    <BootTrigger>',
        '      <Enabled>true</Enabled>',
        '      <Delay>PT30S</Delay>',
        '    </BootTrigger>',
        '  </Triggers>',
        '  <Principals>',
        '    <Principal id="Author">',
        '      <UserId>S-1-5-18</UserId>',
        '      <RunLevel>HighestAvailable</RunLevel>',
        '    </Principal>',
        '  </Principals>',
        '  <Settings>',
        '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
        '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
        '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
        '    <AllowHardTerminate>true</AllowHardTerminate>',
        '    <StartWhenAvailable>true</StartWhenAvailable>',
        '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
        '    <AllowStartOnDemand>true</AllowStartOnDemand>',
        '    <Enabled>true</Enabled>',
        '    <Hidden>false</Hidden>',
        '    <ExecutionTimeLimit>PT1H</ExecutionTimeLimit>',
        '    <Priority>7</Priority>',
        '    <RestartOnFailure>',
        '      <Interval>PT1M</Interval>',
        '      <Count>3</Count>',
        '    </RestartOnFailure>',
        '  </Settings>',
        '  <Actions Context="Author">',
        '    <Exec>',
        ('      <Command>' + [System.Security.SecurityElement]::Escape($PowerShellPath) + '</Command>'),
        ('      <Arguments>' + [System.Security.SecurityElement]::Escape($arguments) + '</Arguments>'),
        '    </Exec>',
        '  </Actions>',
        '</Task>'
    )
    return ($lines -join "`r`n")
}

function Register-RiseFirstBootTask {
    [CmdletBinding()]
    param(
        [string] $TaskName = 'RISE First Boot',
        [Parameter(Mandatory)][string] $Xml,
        [switch] $Apply,
        [scriptblock] $Registrar
    )
    if (-not $Apply) { return $false }
    if ($null -eq $Registrar) {
        $Registrar = { param($Name, $TaskXml) [void] (Register-ScheduledTask -TaskName $Name -Xml $TaskXml -Force -ErrorAction Stop) }
    }
    & $Registrar $TaskName $Xml
    return $true
}

function Disable-RiseFirstBootTask {
    [CmdletBinding()]
    param(
        [string] $TaskName = 'RISE First Boot',
        [switch] $Apply,
        [scriptblock] $Disabler
    )
    if (-not $Apply) { return $false }
    if ($null -eq $Disabler) {
        $Disabler = { param($Name) [void] (Disable-ScheduledTask -TaskName $Name -ErrorAction Stop) }
    }
    try {
        & $Disabler $TaskName
        return $true
    }
    catch {
        Write-RiseLog -Message ('taak niet uitgezet: ' + $_.Exception.Message) -Level WARN
        return $false
    }
}

# De markering van de bouw-VM: state\build-vm.marker. Prepare-Capture.ps1 (image/build/vm, fase Mark) schrijft ze voor de herstart die de
# build na de lockdown doet, en haalt ze vlak voor sysprep weg. De taak RISE First Boot staat dan al op de bouw-VM en draait bij die
# herstart; zolang de markering er is, doet first-boot.ps1 niets en schrijft het niets (geen logboek, geen staat) en blijft de taak staan.
# Op een examen-VM bestaat de markering nooit: de probe meldt het als ze er toch is (buildMarkerAbsent). Elk pad dat bestaat telt, ook een
# map; de inhoud is alleen voor wie het bestand leest.
function Test-RiseBuildMarker {
    [CmdletBinding()]
    param()
    return [bool] (Test-Path -LiteralPath (Get-RisePath -Name BuildMarkerFile))
}

#endregion

#region De XAML-pakketten van Windows 11

# Windows 11 24H2 en 25H2 (build 26100 en 26200) en Windows Server 2025 hangen voor explorer.exe, het Startmenu, Instellingen en de taakbalk af van drie
# XAML-pakketten: MicrosoftWindows.Client.CBS, Microsoft.UI.Xaml.CBS en MicrosoftWindows.Client.Core. Zijn ze niet (op tijd) geregistreerd, dan volgen een zwart
# scherm bij de aanmelding en apps die niet starten. Twee oorzaken zijn gedocumenteerd:
#   1. sysprep als SYSTEM (Learn, 'Fix Black Screen After Running Sysprep as System on Windows 11 or Windows Server 2025'). RISE draait sysprep als een tijdelijk
#      lokaal account (image/build/vm/README.md, 'De strategie'); of dat genoeg is, is NIET GEMETEN;
#   2. Windows-updates die zijn geinstalleerd voor de eerste aanmelding (KB5072911). Daar valt een image met updates onder, ook voor een examen-VM. Microsoft herstelt
#      het met de updates vanaf 23 juni 2026 (KB5095093, build 26100.8737 en 26200.8737), geleidelijk uitgerold en 'volledig beschikbaar in de maand erna'; wie een
#      update van voor eind juli 2026 gebruikt, kan het probleem nog hebben.
# De drempel hieronder is de eerste update van eind juli 2026 (2026-07 D, 28 juli 2026, revisie 8973 voor zowel 26100 als 26200): een voorzichtige lezing van die tekst,
# niet het getal van Microsoft zelf. Windows Server 2025 heeft hetzelfde buildnummer (26100) maar een andere reeks revisienummers (de runner van GitHub gaf 34034): de drempel is
# alleen voor Windows 11 bedoeld, en RISE draait niet op Windows Server. xamlFixPresent bewijst alleen dat die update in het image zit. Het bewijst NIET dat de pakketten zijn geregistreerd en niet dat een
# aanmelding werkt: dat toont alleen een echte aanmelding (zie image/build/README.md, 'De XAML-pakketten na sysprep'). Een andere build (ouder dan 26100 of een nieuwere
# versie) is niet gedocumenteerd: daar is de check waar, zolang de build en de revisie te lezen zijn.
$script:RiseXamlFixRevision = @{ 26100 = 8973; 26200 = 8973 }

# De Windows-versie zoals de registersleutel CurrentVersion die geeft: CurrentBuildNumber (bijvoorbeeld 26200) en UBR (de revisie). Het register wordt 64-bit
# gelezen, zoals de andere lezers van deze module. Geeft $null als een van de twee ontbreekt.
function Get-RiseWindowsVersionValue {
    [CmdletBinding()]
    param()
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows NT\CurrentVersion')
        if ($null -eq $key) { return $null }
        try {
            $build = $key.GetValue('CurrentBuildNumber', $null)
            $revision = $key.GetValue('UBR', $null)
            if ($null -eq $build -or $null -eq $revision) { return $null }
            return [pscustomobject]@{ Build = [string] $build; Revision = $revision }
        }
        finally {
            $key.Dispose()
        }
    }
    finally {
        $base.Dispose()
    }
}

# De provider WindowsRevision: Build (tekst met cijfers) en Revision (geheel getal). Een waarde die ontbreekt of niet te lezen is, geeft een fout: de check is dan
# onwaar (niet vast te stellen) en probe-error komt in de redenen.
function Get-RiseWindowsRevision {
    [CmdletBinding()]
    param([scriptblock] $Reader)
    if ($null -eq $Reader) { $Reader = { Get-RiseWindowsVersionValue } }
    $info = & $Reader
    if (-not (Test-RiseObject $info)) { throw 'windows-revision-unreadable' }
    $build = [string] (Get-RisePropertyValue $info 'Build')
    $revision = Get-RisePropertyValue $info 'Revision'
    if ($build -notmatch '\A[0-9]{4,6}\z' -or ($revision -isnot [int] -and $revision -isnot [long] -and $revision -isnot [uint32])) { throw 'windows-revision-unreadable' }
    return [pscustomobject]@{ Build = $build; Revision = [int] $revision }
}

# Zit de update die de vertraagde registratie van de XAML-pakketten herstelt in deze Windows-versie? Geeft onwaar als de versie niet te lezen is. Voor build 26100 en
# 26200 moet de revisie minstens $script:RiseXamlFixRevision zijn; elke andere build is niet gedocumenteerd en geeft waar.
function Test-RiseXamlFix {
    [CmdletBinding()]
    param([AllowNull()] $Windows)
    if (-not (Test-RiseObject $Windows)) { return $false }
    $build = 0
    if (-not [int]::TryParse([string] (Get-RisePropertyValue $Windows 'Build'), [ref] $build)) { return $false }
    $revisionValue = Get-RisePropertyValue $Windows 'Revision'
    if ($revisionValue -isnot [int] -and $revisionValue -isnot [long]) { return $false }
    $revision = [int64] $revisionValue
    if ($revision -lt 0) { return $false }
    if (-not $script:RiseXamlFixRevision.ContainsKey($build)) { return $true }
    return ($revision -ge [int64] $script:RiseXamlFixRevision[$build])
}

#endregion

#region Resten van het vastleggen

# Prepare-Capture.ps1 (image/build/vm) legt het image vast met een tijdelijk lokaal account (standaard rise-sysprep). Het profiel van dat
# account blijft op de bouw-VM geladen en is daar niet te verwijderen (gemeten op de runner, zie image/build/vm/README.md), dus het
# blijft als losse map in het image staan: de map rise-sysprep onder Users, met een profielinvoer. Bij de eerste start van de examen-VM bestaat
# het account niet meer en staat er niets geladen; dan kan het profiel weg. De functies hieronder zoeken zulke verweesde profielen en
# verwijderen ze. Ze raken alleen aan:
#   - een map direct onder <systeemschijf>\Users waarvan de naam met rise- begint (met of zonder achtervoegsel .COMPUTERNAAM), die geen
#     koppeling is;
#   - een profiel met een lokale SID (S-1-5-21-...): nooit een Entra-profiel (S-1-12-1-...), nooit een dienst of een ander soort account;
#   - alleen als het account niet meer bestaat: er is geen lokaal account met die SID en geen lokaal account met de naam van de map;
#   - nooit een profiel dat geladen is: dat wordt gemeld en blijft staan.
# Een map zonder profielinvoer telt alleen mee als de eigenaar een lokale SID is die niet meer bestaat.
$script:RiseCaptureLeafPattern = '\Arise-[A-Za-z0-9-]{1,30}(\.[A-Za-z0-9_-]{1,64})?\z'
$script:RiseLocalSidPattern = '\AS-1-5-21-[0-9]{1,10}-[0-9]{1,10}-[0-9]{1,10}-[0-9]{1,10}\z'

# Verwijdert een map met alles erin zonder een koppeling (junction of symlink) te volgen: een koppeling zelf gaat weg, wat erachter staat
# blijft. Een alleen-lezen bestand wordt eerst beschrijfbaar gemaakt.
function Remove-RiseTree {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $info = New-Object System.IO.DirectoryInfo($Path)
    if (-not $info.Exists) { return }
    if (($info.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        $info.Delete()
        return
    }
    foreach ($file in @($info.EnumerateFiles())) {
        if (($file.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) { $file.Attributes = [System.IO.FileAttributes]::Normal }
        $file.Delete()
    }
    foreach ($child in @($info.EnumerateDirectories())) { Remove-RiseTree -Path $child.FullName }
    $info.Delete()
}

# De providers van de opruiming (voor tests te vervangen met -Provider; een naam die niet bestaat, is een fout):
#   ProfileEntries    de profielen volgens Windows (Win32_UserProfile): Sid, Path, Loaded
#   ProfileFolders    de mappen rise-* onder de gebruikersmap: Path, OwnerSid, ReparsePoint
#   LocalAccounts     de lokale accounts: Name, Sid
#   RemoveProfile     verwijdert een profiel met Win32_UserProfile.Delete (map en invoer in ProfileList)
#   RemoveProfileKey  verwijdert de invoer van een profiel in ProfileList, alleen als ProfileImagePath bij de map past
function New-RiseCaptureProviders {
    [CmdletBinding()]
    param([AllowNull()][hashtable] $Override)
    $p = @{}
    $p['ProfileEntries'] = {
        $entries = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Sid = [string] $_.SID; Path = [string] $_.LocalPath; Loaded = [bool] $_.Loaded }
            })
        return , $entries
    }
    $p['ProfileFolders'] = {
        param($UsersRoot)
        $folders = New-Object System.Collections.Generic.List[object]
        if (Test-Path -LiteralPath $UsersRoot -PathType Container) {
            foreach ($directory in @(Get-ChildItem -LiteralPath $UsersRoot -Directory -Force -Filter 'rise-*' -ErrorAction Stop)) {
                $reparse = (($directory.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
                $owner = $null
                try { $owner = [string] $directory.GetAccessControl().GetOwner([System.Security.Principal.SecurityIdentifier]).Value } catch { $owner = $null }
                [void] $folders.Add([pscustomobject]@{ Path = $directory.FullName; OwnerSid = $owner; ReparsePoint = $reparse })
            }
        }
        return , $folders.ToArray()
    }
    $p['LocalAccounts'] = {
        $accounts = @(Get-LocalUser -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ Name = [string] $_.Name; Sid = [string] $_.SID.Value } })
        return , $accounts
    }
    $p['RemoveProfile'] = {
        param($Sid)
        foreach ($item in @(Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction Stop)) {
            Remove-CimInstance -InputObject $item -ErrorAction Stop
        }
    }
    $p['RemoveProfileKey'] = {
        param($Sid, $Path)
        $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $Sid
        if (-not (Test-Path -LiteralPath $key)) { return }
        $item = Get-ItemProperty -LiteralPath $key -Name 'ProfileImagePath' -ErrorAction SilentlyContinue
        $image = ''
        if ($null -ne $item -and $null -ne $item.PSObject.Properties['ProfileImagePath']) { $image = [string] $item.ProfileImagePath }
        if (-not [string]::Equals($image.TrimEnd('\'), $Path.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) { throw 'profile-key-path-differs' }
        Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction Stop
    }
    if ($null -ne $Override) {
        foreach ($name in @($Override.Keys)) {
            if (-not $p.ContainsKey($name)) { throw 'provider-unknown' }
            $p[$name] = $Override[$name]
        }
    }
    return $p
}

# De naam van het account bij een profielmap: de naam van de map zonder een achtervoegsel (rise-sysprep.PCNAAM wordt rise-sysprep).
function Get-RiseCaptureAccountName {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $leaf = [System.IO.Path]::GetFileName($Path.TrimEnd('\'))
    return ($leaf -split '\.', 2)[0]
}

# Staat de map direct onder de gebruikersmap en heet ze rise-...?
function Test-RiseCaptureLeafPath {
    [CmdletBinding()]
    param([AllowNull()][string] $Path, [Parameter(Mandatory)][string] $UsersRoot)
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    $trimmed = $Path.TrimEnd('\')
    $parent = [System.IO.Path]::GetDirectoryName($trimmed)
    if (-not [string]::Equals($parent, $UsersRoot.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    return [bool] [regex]::IsMatch([System.IO.Path]::GetFileName($trimmed), $script:RiseCaptureLeafPattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

# De verweesde profielen van het vastleggen (zie hierboven): objecten met Name (de mapnaam), Path, Sid, Source (profile of folder) en
# Loaded. Een lege lijst als er geen zijn. Een provider die een fout geeft, geeft een fout: het is dan niet vast te stellen.
function Get-RiseCaptureLeftoverProfile {
    [CmdletBinding()]
    param([AllowNull()][hashtable] $Provider, [string] $UsersRoot)
    $p = New-RiseCaptureProviders -Override $Provider
    if (-not $UsersRoot) {
        $drive = [string] $env:SystemDrive
        if (-not $drive) { $drive = 'C:' }
        $UsersRoot = $drive + '\Users'
    }
    $accountSids = @{}
    $accountNames = @{}
    foreach ($account in (ConvertTo-RiseFlatList (& $p['LocalAccounts']))) {
        $accountSids[([string] (Get-RiseAnyProperty $account @('Sid'))).ToUpperInvariant()] = $true
        $accountNames[([string] (Get-RiseAnyProperty $account @('Name'))).ToLowerInvariant()] = $true
    }
    $found = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($entry in (ConvertTo-RiseFlatList (& $p['ProfileEntries']))) {
        $path = [string] (Get-RiseAnyProperty $entry @('Path'))
        $sid = [string] (Get-RiseAnyProperty $entry @('Sid'))
        $loaded = [bool] (Get-RiseAnyProperty $entry @('Loaded'))
        if (-not (Test-RiseCaptureLeafPath -Path $path -UsersRoot $UsersRoot)) { continue }
        if (-not [regex]::IsMatch($sid, $script:RiseLocalSidPattern)) { continue }
        $name = Get-RiseCaptureAccountName -Path $path
        if ($accountSids.ContainsKey($sid.ToUpperInvariant()) -or $accountNames.ContainsKey($name.ToLowerInvariant())) { continue }
        [void] $found.Add([pscustomobject]@{ Name = [System.IO.Path]::GetFileName($path.TrimEnd('\')); Path = $path; Sid = $sid; Source = 'profile'; Loaded = $loaded })
        $seen[$path.TrimEnd('\').ToLowerInvariant()] = $true
    }
    foreach ($folder in (ConvertTo-RiseFlatList (& $p['ProfileFolders'] $UsersRoot))) {
        $path = [string] (Get-RiseAnyProperty $folder @('Path'))
        $owner = [string] (Get-RiseAnyProperty $folder @('OwnerSid'))
        if ([bool] (Get-RiseAnyProperty $folder @('ReparsePoint'))) { continue }
        if ($seen.ContainsKey($path.TrimEnd('\').ToLowerInvariant())) { continue }
        if (-not (Test-RiseCaptureLeafPath -Path $path -UsersRoot $UsersRoot)) { continue }
        if (-not [regex]::IsMatch($owner, $script:RiseLocalSidPattern)) { continue }
        $name = Get-RiseCaptureAccountName -Path $path
        if ($accountSids.ContainsKey($owner.ToUpperInvariant()) -or $accountNames.ContainsKey($name.ToLowerInvariant())) { continue }
        [void] $found.Add([pscustomobject]@{ Name = [System.IO.Path]::GetFileName($path.TrimEnd('\')); Path = $path; Sid = $owner; Source = 'folder'; Loaded = $false })
    }
    return , $found.ToArray()
}

# Verwijdert de verweesde profielen van het vastleggen. Zonder -Apply is het een plan (Result planned). Per profiel: Result is removed,
# loaded (geladen: niet verwijderd), failed (Detail zegt waarom) of planned. Eerst Win32_UserProfile.Delete (map en invoer in
# ProfileList); staat er daarna nog een map of een invoer, dan worden die zelf verwijderd (de invoer alleen als ProfileImagePath bij de
# map past). Na afloop wordt opnieuw gezocht: alleen wat dan weg is, telt als removed.
function Remove-RiseCaptureLeftoverProfile {
    [CmdletBinding()]
    param([switch] $Apply, [AllowNull()][hashtable] $Provider, [string] $UsersRoot)
    $p = New-RiseCaptureProviders -Override $Provider
    $results = New-Object System.Collections.Generic.List[object]
    $items = Get-RiseCaptureLeftoverProfile -Provider $Provider -UsersRoot $UsersRoot
    foreach ($item in $items) {
        $result = [pscustomobject]@{ Name = [string] $item.Name; Path = [string] $item.Path; Sid = [string] $item.Sid; Source = [string] $item.Source; Result = 'planned'; Detail = '' }
        if ([bool] $item.Loaded) {
            $result.Result = 'loaded'
            $result.Detail = 'het profiel is geladen'
        }
        elseif ($Apply) {
            $firstError = ''
            try {
                if ([string] $item.Source -eq 'profile') {
                    try { & $p['RemoveProfile'] ([string] $item.Sid) } catch { $firstError = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 120 }
                }
                if (Test-Path -LiteralPath $item.Path) { Remove-RiseTree -Path ([string] $item.Path) }
                if ([string] $item.Source -eq 'profile') { & $p['RemoveProfileKey'] ([string] $item.Sid) ([string] $item.Path) }
            }
            catch {
                $firstError = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 120
            }
            $path = [string] $item.Path
            $still = Get-RiseCaptureLeftoverProfile -Provider $Provider -UsersRoot $UsersRoot
            $remaining = @($still | Where-Object { [string]::Equals([string] $_.Path, $path, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($remaining.Count -eq 0 -and -not (Test-Path -LiteralPath $path)) {
                $result.Result = 'removed'
            }
            else {
                $result.Result = 'failed'
                $result.Detail = $firstError
                if (-not $result.Detail) { $result.Detail = 'staat er nog' }
            }
        }
        [void] $results.Add($result)
    }
    return , $results.ToArray()
}

#endregion

#region Profiel toepassen

function Get-RiseMachinePolPath {
    [CmdletBinding()]
    param([string] $GroupPolicyRoot)
    if (-not $GroupPolicyRoot) { $GroupPolicyRoot = Get-RiseNativePath -Relative 'GroupPolicy' }
    return [System.IO.Path]::Combine($GroupPolicyRoot, 'Machine', 'Registry.pol')
}

# De laag voor niet-beheerders van het lokale groepsbeleid: de map van de groep Users (S-1-5-32-545).
# Gemeten op de runner van GitHub (live-test Live-RegistryPol-Layers): de laag Beheerders (S-1-5-32-544) heeft dezelfde
# indeling en werkt met een gpt.ini naast de map User. De laag Niet-beheerders zelf is nog niet gemeten met een
# gewone gebruiker (zie de README, Open punten).
function Get-RiseNonAdminPolPath {
    [CmdletBinding()]
    param([string] $GroupPolicyUsersRoot)
    if (-not $GroupPolicyUsersRoot) { $GroupPolicyUsersRoot = Get-RiseNativePath -Relative 'GroupPolicyUsers' }
    return [System.IO.Path]::Combine($GroupPolicyUsersRoot, 'S-1-5-32-545', 'User', 'Registry.pol')
}

function Get-RiseLayerPolPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope,
        [string] $GroupPolicyRoot,
        [string] $GroupPolicyUsersRoot
    )
    if ($Scope -eq 'machine') { return (Get-RiseMachinePolPath -GroupPolicyRoot $GroupPolicyRoot) }
    return (Get-RiseNonAdminPolPath -GroupPolicyUsersRoot $GroupPolicyUsersRoot)
}

# De gpt.ini van een laag: naast de map Machine (computer) of naast de map User van S-1-5-32-545 (niet-beheerders).
# Zonder gpt.ini met de extensielijst van het register past de Group Policy-engine niets van het Registry.pol toe
# (gemeten op de runner van GitHub).
function Get-RiseGptPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope,
        [string] $GroupPolicyRoot,
        [string] $GroupPolicyUsersRoot
    )
    if ($Scope -eq 'machine') {
        if (-not $GroupPolicyRoot) { $GroupPolicyRoot = Get-RiseNativePath -Relative 'GroupPolicy' }
        return [System.IO.Path]::Combine($GroupPolicyRoot, 'gpt.ini')
    }
    if (-not $GroupPolicyUsersRoot) { $GroupPolicyUsersRoot = Get-RiseNativePath -Relative 'GroupPolicyUsers' }
    return [System.IO.Path]::Combine($GroupPolicyUsersRoot, 'S-1-5-32-545', 'gpt.ini')
}

# Een instelling als nieuw object met scope, key, name, type en value. Read-RiseRegistryPol zet de scope niet;
# $Scope vult hem aan. Dit zijn de nieuwe instellingen van RISE: RisePolicy schrijft alleen String, ExpandString,
# MultiString, DWord en QWord, dus een ander type of een wisregel (naam met **) is hier een fout. Wat al in het
# bestand staat, wordt niet omgezet (zie Merge-RisePolicyBytes).
function ConvertTo-RisePolicySetting {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Setting, [Parameter(Mandatory)][string] $Scope)
    $name = [string] (Get-RiseAnyProperty $Setting @('name'))
    $type = [string] (Get-RiseAnyProperty $Setting @('type'))
    if ($name.StartsWith('**')) { throw 'pol-unsupported-entry' }
    if (@('String', 'ExpandString', 'MultiString', 'DWord', 'QWord') -cnotcontains $type) { throw 'pol-unsupported-type' }
    $scopeValue = Get-RiseAnyProperty $Setting @('scope')
    $scopeText = $Scope
    if ($null -ne $scopeValue) { $scopeText = [string] $scopeValue }
    return [pscustomobject]@{
        scope = $scopeText
        key   = [string] (Get-RiseAnyProperty $Setting @('key'))
        name  = $name
        type  = $type
        value = (Get-RiseAnyProperty $Setting @('value'))
    }
}

# De sleutels waarvan alle namen getallen zijn (een lijstbeleid, zoals URLAllowlist), in kleine letters.
function Get-RiseListPolicyKeys {
    [CmdletBinding()]
    param([AllowNull()] $Settings)
    $allNumeric = @{}
    foreach ($setting in (ConvertTo-RiseFlatList $Settings)) {
        $key = ([string] (Get-RiseAnyProperty $setting @('key'))).ToLowerInvariant()
        $name = [string] (Get-RiseAnyProperty $setting @('name'))
        if (-not $allNumeric.ContainsKey($key)) { $allNumeric[$key] = $true }
        if ($name -notmatch '\A[0-9]+\z') { $allNumeric[$key] = $false }
    }
    $result = @{}
    foreach ($key in $allNumeric.Keys) {
        if ($allNumeric[$key]) { $result[$key] = $true }
    }
    return $result
}

# Registry.pol (PReg) op byteniveau.
# Het lokale beleid bevat vaak regels van anderen: Set-AppLockerPolicy zet regels van het type REG_NONE in het
# Registry.pol van de computer (gemeten op de runner van GitHub) en de basislijn van Microsoft kan er ook in staan.
# RisePolicy kan zulke regels niet terugschrijven. Daarom werkt dit onderdeel op bytes: wat er al staat, blijft
# byte voor byte staan en de regels van RISE komen erachter.
$script:RisePolHeader = [byte[]] @(0x50, 0x52, 0x65, 0x67, 0x01, 0x00, 0x00, 0x00)

function Test-RisePolChar {
    param([byte[]] $Bytes, [int] $Position, [byte] $Code)
    return ((($Position + 1) -lt $Bytes.Length) -and ($Bytes[$Position] -eq $Code) -and ($Bytes[$Position + 1] -eq 0))
}

function Read-RisePolString {
    param([byte[]] $Bytes, [int] $Position)
    $end = $Position
    while ($true) {
        if (($end + 1) -ge $Bytes.Length) { throw 'pol-invalid' }
        if ($Bytes[$end] -eq 0 -and $Bytes[$end + 1] -eq 0) { break }
        $end += 2
    }
    return @{ Text = [System.Text.Encoding]::Unicode.GetString($Bytes, $Position, $end - $Position); Next = $end + 2 }
}

# Splitst een Registry.pol in zijn regels, zonder het type te beperken. Elke regel heeft Key, Name, Type (getal),
# Data en Raw (de bytes van de hele regel). Een bestand dat niet klopt, geeft de fout pol-invalid.
# Gebruik: $entries = Read-RisePolEntries -Bytes $bytes (niet in @() zetten; het resultaat is een ingepakte lijst).
function Read-RisePolEntries {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes)
    if ($Bytes.Length -lt 8) { throw 'pol-invalid' }
    for ($index = 0; $index -lt 8; $index++) {
        if ($Bytes[$index] -ne $script:RisePolHeader[$index]) { throw 'pol-invalid' }
    }
    $entries = New-Object System.Collections.Generic.List[object]
    $position = 8
    while ($position -lt $Bytes.Length) {
        $start = $position
        if (-not (Test-RisePolChar $Bytes $position 0x5B)) { throw 'pol-invalid' }
        $position += 2
        $key = Read-RisePolString $Bytes $position
        $position = $key.Next
        if (-not (Test-RisePolChar $Bytes $position 0x3B)) { throw 'pol-invalid' }
        $position += 2
        $name = Read-RisePolString $Bytes $position
        $position = $name.Next
        if (-not (Test-RisePolChar $Bytes $position 0x3B)) { throw 'pol-invalid' }
        $position += 2
        if (($position + 4) -gt $Bytes.Length) { throw 'pol-invalid' }
        $type = [System.BitConverter]::ToUInt32($Bytes, $position)
        $position += 4
        if (-not (Test-RisePolChar $Bytes $position 0x3B)) { throw 'pol-invalid' }
        $position += 2
        if (($position + 4) -gt $Bytes.Length) { throw 'pol-invalid' }
        $size = [System.BitConverter]::ToUInt32($Bytes, $position)
        $position += 4
        if (-not (Test-RisePolChar $Bytes $position 0x3B)) { throw 'pol-invalid' }
        $position += 2
        if ([int64] $size -gt ([int64] $Bytes.Length - $position - 2)) { throw 'pol-invalid' }
        $data = New-Object byte[] ([int] $size)
        [System.Array]::Copy($Bytes, $position, $data, 0, [int] $size)
        $position += [int] $size
        if (-not (Test-RisePolChar $Bytes $position 0x5D)) { throw 'pol-invalid' }
        $position += 2
        $raw = New-Object byte[] ($position - $start)
        [System.Array]::Copy($Bytes, $start, $raw, 0, $raw.Length)
        [void] $entries.Add([pscustomobject]@{ Key = [string] $key.Text; Name = [string] $name.Text; Type = [uint32] $type; Data = $data; Raw = $raw })
    }
    return , $entries.ToArray()
}

# Een regel als instelling (scope, key, name, type, value). Alleen String, ExpandString, DWord, MultiString en QWord;
# andere typen en de regels om te wissen (naam met **) geven $null: ze blijven in het bestand staan, maar tellen niet mee.
function ConvertFrom-RisePolEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Entry, [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope)
    if ($Entry.Name.StartsWith('**')) { return $null }
    $data = [byte[]] $Entry.Data
    $type = [int64] $Entry.Type
    if ($type -eq 1 -or $type -eq 2 -or $type -eq 7) {
        if (($data.Length % 2) -ne 0) { return $null }
        $text = [System.Text.Encoding]::Unicode.GetString($data)
        if ($type -eq 7) {
            $items = New-Object System.Collections.Generic.List[string]
            foreach ($part in $text.Split([char] 0)) {
                if ($part.Length -eq 0) { break }
                [void] $items.Add($part)
            }
            return [pscustomobject]@{ scope = $Scope; key = $Entry.Key; name = $Entry.Name; type = 'MultiString'; value = [string[]] $items.ToArray() }
        }
        $end = $text.IndexOf([char] 0)
        if ($end -ge 0) { $text = $text.Substring(0, $end) }
        $typeName = 'String'
        if ($type -eq 2) { $typeName = 'ExpandString' }
        return [pscustomobject]@{ scope = $Scope; key = $Entry.Key; name = $Entry.Name; type = $typeName; value = $text }
    }
    if ($type -eq 4 -and $data.Length -eq 4) {
        return [pscustomobject]@{ scope = $Scope; key = $Entry.Key; name = $Entry.Name; type = 'DWord'; value = [int64] [System.BitConverter]::ToUInt32($data, 0) }
    }
    if ($type -eq 11 -and $data.Length -eq 8) {
        return [pscustomobject]@{ scope = $Scope; key = $Entry.Key; name = $Entry.Name; type = 'QWord'; value = [uint64] [System.BitConverter]::ToUInt64($data, 0) }
    }
    return $null
}

function ConvertFrom-RisePolBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]] $Bytes, [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope)
    $entries = Read-RisePolEntries -Bytes $Bytes
    $settings = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $entries) {
        $setting = ConvertFrom-RisePolEntry -Entry $entry -Scope $Scope
        if ($null -ne $setting) { [void] $settings.Add($setting) }
    }
    return , $settings.ToArray()
}

# Leest een Registry.pol als lijst instellingen, ook als er regels van een ander type in staan.
function Read-RisePolSettings {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope)
    return , (ConvertFrom-RisePolBytes -Bytes ([System.IO.File]::ReadAllBytes($Path)) -Scope $Scope)
}

function Test-RiseBytesEqual {
    param([AllowNull()][byte[]] $Left, [AllowNull()][byte[]] $Right)
    if ($null -eq $Left -or $null -eq $Right) { return ($null -eq $Left -and $null -eq $Right) }
    if ($Left.Length -ne $Right.Length) { return $false }
    for ($index = 0; $index -lt $Left.Length; $index++) {
        if ($Left[$index] -ne $Right[$index]) { return $false }
    }
    return $true
}

# Zet de nieuwe regels van RISE (Block: het bestand dat ConvertTo-RiseRegistryPol maakt) achter wat er al staat.
# - Wat er al staat, blijft byte voor byte staan (ook regels van een ander type, zoals REG_NONE van AppLocker),
#   behalve de regels die RISE zelf opnieuw zet. Bij een conflict wint het laatste blok (gemeten met de engine);
#   de regels van RISE staan daarom altijd achteraan.
# - Een bestaande regel met dezelfde sleutel en naam als een nieuwe regel vervalt.
# - Een lijstbeleid (alle namen zijn getallen, zoals URLAllowlist) wordt helemaal vervangen. Zo hoopt een tweede
#   keer toepassen niets op en wordt een lijst nooit breder.
# - Een bestaande regel die Purge noemt (instellingen die het profiel kan zetten maar nu niet zet) vervalt.
# Een bestaand bestand dat geen geldig Registry.pol is, geeft pol-invalid en blijft ongemoeid.
function Merge-RisePolicyBytes {
    [CmdletBinding()]
    param(
        [AllowNull()][byte[]] $Existing,
        [Parameter(Mandatory)][byte[]] $Block,
        [AllowNull()] $New,
        [AllowNull()] $Purge
    )
    $added = Read-RisePolEntries -Bytes $Block
    $replaced = @{}
    $newList = ConvertTo-RiseFlatList $New
    foreach ($setting in $newList) {
        $replaced[([string] (Get-RiseAnyProperty $setting @('key'))).ToLowerInvariant() + "`n" + ([string] (Get-RiseAnyProperty $setting @('name'))).ToLowerInvariant()] = $true
    }
    $replacedLists = Get-RiseListPolicyKeys -Settings $newList
    $purged = @{}
    $purgeList = ConvertTo-RiseFlatList $Purge
    foreach ($setting in $purgeList) {
        $purged[([string] (Get-RiseAnyProperty $setting @('key'))).ToLowerInvariant() + "`n" + ([string] (Get-RiseAnyProperty $setting @('name'))).ToLowerInvariant()] = $true
    }
    $purgedLists = Get-RiseListPolicyKeys -Settings $purgeList

    $out = New-Object System.Collections.Generic.List[byte]
    $out.AddRange($script:RisePolHeader)
    $kept = 0
    $dropped = 0
    if ($null -ne $Existing -and $Existing.Length -gt 0) {
        $existingEntries = Read-RisePolEntries -Bytes $Existing
        foreach ($entry in $existingEntries) {
            $key = $entry.Key.ToLowerInvariant()
            $id = $key + "`n" + $entry.Name.ToLowerInvariant()
            if ($replaced.ContainsKey($id) -or $replacedLists.ContainsKey($key) -or $purged.ContainsKey($id) -or $purgedLists.ContainsKey($key)) {
                $dropped++
                continue
            }
            $out.AddRange([byte[]] $entry.Raw)
            $kept++
        }
    }
    foreach ($entry in $added) { $out.AddRange([byte[]] $entry.Raw) }
    return [pscustomobject]@{ Bytes = $out.ToArray(); Kept = $kept; Dropped = $dropped; Added = $added.Count }
}

# De vaste instellingen van de build voor een laag: policy\gpo\<scope>\Registry.pol, anders de bronnen in
# policy\registry. Ontbreken beide, dan is dat een fout: een VM zonder basisbeleid wordt nooit gereed.
function Get-RiseStagedPolicySettings {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope, [string] $PolicyRoot)
    if (-not $PolicyRoot) { $PolicyRoot = Get-RisePath -Name Policy }
    $compiled = [System.IO.Path]::Combine($PolicyRoot, 'gpo', $Scope, 'Registry.pol')
    $sources = Join-Path $PolicyRoot 'registry'
    if (Test-Path -LiteralPath $compiled -PathType Leaf) {
        $settings = ConvertTo-RiseFlatList (Read-RiseRegistryPol -Path $compiled -Scope $Scope)
    }
    elseif (Test-Path -LiteralPath $sources -PathType Container) {
        $all = ConvertTo-RiseFlatList (Get-RiseRegistrySettings -Directory $sources)
        $settings = @($all | Where-Object { ([string] (Get-RiseAnyProperty $_ @('scope'))) -ceq $Scope })
    }
    else {
        throw ('policy-source-missing-' + $Scope)
    }
    if ($settings.Count -eq 0) { throw ('policy-source-empty-' + $Scope) }
    return , $settings
}

# Wat een laag na het toepassen moet bevatten: de vaste instellingen van de build en, voor de computer,
# de Edge-instellingen van het profiel.
function Get-RiseExpectedPolicySettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope,
        [AllowNull()] $Profile,
        [string] $PolicyRoot
    )
    $settings = New-Object System.Collections.Generic.List[object]
    foreach ($setting in (ConvertTo-RiseFlatList (Get-RiseStagedPolicySettings -Scope $Scope -PolicyRoot $PolicyRoot))) { [void] $settings.Add($setting) }
    if ($Scope -eq 'machine' -and (Test-RiseObject $Profile)) {
        foreach ($setting in (ConvertTo-RiseFlatList (Get-RiseEdgeSettingsForProfile -Profile $Profile))) { [void] $settings.Add($setting) }
    }
    return , @($settings.ToArray())
}

# Leest een laag van het lokale beleid. $null als het bestand ontbreekt; een bestand dat niet te lezen is, geeft een fout.
# Regels van een ander type dan RISE zet (zoals REG_NONE van AppLocker) tellen niet mee en geven geen fout.
function Read-RisePolicyLayer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope,
        [scriptblock] $Reader
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    if ($null -eq $Reader) { $Reader = { param($PolPath, $PolScope) Read-RisePolSettings -Path $PolPath -Scope $PolScope } }
    return , (ConvertTo-RiseFlatList (& $Reader $Path $Scope))
}

# De verwachte en de huidige inhoud van beide lagen, voor de probe en de eigen controle van de eerste start.
# De huidige inhoud is een tabel sleutel -> naam -> waarde, of $null als het bestand ontbreekt. MachineGpt en
# NonAdminGpt zeggen of de gpt.ini van de laag de extensielijst van het register en een versienummer heeft.
function Get-RisePolicyFiles {
    [CmdletBinding()]
    param(
        [AllowNull()] $Profile,
        [string] $PolicyRoot,
        [string] $GroupPolicyRoot,
        [string] $GroupPolicyUsersRoot,
        [scriptblock] $Reader
    )
    $result = [ordered]@{}
    foreach ($scope in 'machine', 'nonadmin') {
        $label = 'Machine'
        if ($scope -eq 'nonadmin') { $label = 'NonAdmin' }
        $path = Get-RiseLayerPolPath -Scope $scope -GroupPolicyRoot $GroupPolicyRoot -GroupPolicyUsersRoot $GroupPolicyUsersRoot
        $actual = Read-RisePolicyLayer -Path $path -Scope $scope -Reader $Reader
        $map = $null
        if ($null -ne $actual) { $map = ConvertTo-RiseRegistryMap -Settings $actual -Scope $scope }
        $gptOk = $false
        try { $gptOk = [bool] (Test-RiseGptIni -Path (Get-RiseGptPath -Scope $scope -GroupPolicyRoot $GroupPolicyRoot -GroupPolicyUsersRoot $GroupPolicyUsersRoot) -Scope $scope) }
        catch { $gptOk = $false }
        $result[$label + 'Expected'] = Get-RiseExpectedPolicySettings -Scope $scope -Profile $Profile -PolicyRoot $PolicyRoot
        $result[$label + 'Actual'] = $map
        $result[$label + 'Gpt'] = $gptOk
    }
    return [pscustomobject] $result
}

function Write-RiseFileBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][byte[]] $Bytes)
    $directory = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [System.IO.Directory]::Exists($directory)) { [void] [System.IO.Directory]::CreateDirectory($directory) }
    # Windows zet soms Hidden of System op deze bestanden; schrijven mislukt dan. Het origineel komt na het schrijven terug.
    $attributes = $null
    if ([System.IO.File]::Exists($Path)) {
        $attributes = [System.IO.File]::GetAttributes($Path)
        [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
    }
    try { [System.IO.File]::WriteAllBytes($Path, $Bytes) }
    finally {
        if ($null -ne $attributes) { [System.IO.File]::SetAttributes($Path, $attributes) }
    }
}

# Schrijft een laag van het lokale beleid: de nieuwe regels van RISE (Settings) komen achter wat er al staat
# (zie Merge-RisePolicyBytes). Het resultaat wordt gecontroleerd voordat het bestand verandert en daarna teruggelezen.
# Een lege lijst of een bestand dat niet klopt, geeft een fout en laat het bestand ongemoeid.
# Het resultaat zegt of het bestand veranderd is (Changed): alleen dan hoort het versienummer in gpt.ini omhoog.
function Write-RisePolicyLayer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Settings,
        [AllowNull()] $Purge,
        [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope
    )
    $new = New-Object System.Collections.Generic.List[object]
    foreach ($setting in $Settings) {
        $settingScope = Get-RiseAnyProperty $setting @('scope')
        if ($null -ne $settingScope -and ([string] $settingScope) -ine $Scope) { continue }
        [void] $new.Add((ConvertTo-RisePolicySetting -Setting $setting -Scope $Scope))
    }
    if ($new.Count -eq 0) { throw ('pol-empty-' + $Scope) }
    $directory = [System.IO.Path]::GetDirectoryName($Path)
    if (-not [System.IO.Directory]::Exists($directory)) { [void] [System.IO.Directory]::CreateDirectory($directory) }
    $blockFile = $Path + '.new'
    try {
        [void] (ConvertTo-RiseRegistryPol -Settings $new.ToArray() -Scope $Scope -Path $blockFile)
        $block = [System.IO.File]::ReadAllBytes($blockFile)
    }
    finally {
        if (Test-Path -LiteralPath $blockFile) { Remove-Item -LiteralPath $blockFile -Force -ErrorAction SilentlyContinue }
    }
    $existing = $null
    if ([System.IO.File]::Exists($Path)) { $existing = [System.IO.File]::ReadAllBytes($Path) }
    $merge = Merge-RisePolicyBytes -Existing $existing -Block $block -New $new.ToArray() -Purge $Purge
    $map = ConvertTo-RiseRegistryMap -Settings (ConvertFrom-RisePolBytes -Bytes $merge.Bytes -Scope $Scope) -Scope $Scope
    if (-not (Test-RisePolicyValues -Expected $new.ToArray() -Actual $map -Scope $Scope)) { throw ('pol-readback-' + $Scope) }
    $changed = ($null -eq $existing) -or (-not (Test-RiseBytesEqual -Left $existing -Right $merge.Bytes))
    if ($changed) {
        Write-RiseFileBytes -Path $Path -Bytes $merge.Bytes
        if (-not (Test-RiseBytesEqual -Left ([System.IO.File]::ReadAllBytes($Path)) -Right $merge.Bytes)) { throw ('pol-write-' + $Scope) }
    }
    return [pscustomobject]@{ Path = $Path; Bytes = $merge.Bytes.Length; Changed = [bool] $changed; Kept = $merge.Kept; Dropped = $merge.Dropped; Added = $merge.Added }
}

# gpt.ini van een laag van het lokale beleid. De Group Policy-engine past het Registry.pol alleen toe als de lijst
# gPCMachineExtensionNames (computer) of gPCUserExtensionNames (gebruikers) de Registry-extensie noemt; zonder die
# lijst behandelt hij het beleid als afwezig (gemeten op de runner van GitHub). Het bijwerken doet Update-RiseGptIni
# in RisePolicy.psm1 (een bestaande lijst blijft zoals ze is, andere regels blijven staan); die verhoogt het
# versienummer bij elke aanroep. Version is een getal van 32 bits: de onderste 16 bits horen bij de computer, de
# bovenste 16 bits bij de gebruiker. De functies hieronder lezen alleen.
$script:RiseRegistryExtension = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'

function Read-RiseGptText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    if (-not [System.IO.File]::Exists($Path)) { return $null }
    return [System.Text.Encoding]::GetEncoding(28591).GetString([System.IO.File]::ReadAllBytes($Path))
}

# Klopt de gpt.ini van een laag: de lijst met de Registry-extensie en een versienummer voor deze laag? Leest alleen.
function Test-RiseGptIni {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [Parameter(Mandatory)][ValidateSet('machine', 'nonadmin')][string] $Scope)
    $text = Read-RiseGptText -Path $Path
    if ($null -eq $text) { return $false }
    $listKey = 'gPCMachineExtensionNames'
    if ($Scope -eq 'nonadmin') { $listKey = 'gPCUserExtensionNames' }
    $inGeneral = $false
    $hasRegistry = $false
    $version = $null
    foreach ($line in ($text -split "\r?\n")) {
        $trimmed = $line.Trim()
        if ($trimmed -match '\A\[.*\]\z') { $inGeneral = ($trimmed -ieq '[General]'); continue }
        if (-not $inGeneral -or $line.IndexOf('=') -lt 0) { continue }
        $name = $line.Substring(0, $line.IndexOf('=')).Trim()
        $value = $line.Substring($line.IndexOf('=') + 1).Trim()
        if ($name -ieq $listKey -and $value.IndexOf('[' + $script:RiseRegistryExtension, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $hasRegistry = $true }
        elseif ($name -ieq 'Version' -and $value -match '\A[0-9]{1,10}\z' -and [int64] $value -le 4294967295) { $version = [int64] $value }
    }
    if (-not $hasRegistry -or $null -eq $version) { return $false }
    if ($Scope -eq 'machine') { return (($version % 65536) -ge 1) }
    return ($version -ge 65536)
}

# De namen van de regels die na het toepassen actief horen te zijn: de regels die het plan maakt (stap CreateRule).
# Andere stappen (profielen, verwijderen, waarschuwing, overgeslagen regel) tellen niet mee.
function Get-RiseExpectedFirewallNames {
    [CmdletBinding()]
    param([AllowNull()] $Plan)
    $names = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($item in (ConvertTo-RiseFlatList $Plan)) {
        if (([string] (Get-RiseAnyProperty $item @('Operation'))) -cne 'CreateRule') { continue }
        $name = [string] (Get-RiseAnyProperty $item @('Name'))
        if (Test-RiseMatch $name $script:RisePattern.FirewallRule) { [void] $names.Add($name) }
    }
    return , ([string[]] @($names))
}

# De trefwoorden die het plan maakt (stap CreateKeyword): per host het ID, en of het een strikt trefwoord is (een eindpunt van het
# profiel: een adres in een prive- of platformbereik is dan nooit toegestaan). Gesorteerd op hostnaam. Staat in
# state\firewall-expected.json (keywords); de probe en de taak die bij het opstarten de adressen vult, lezen het daar.
function Get-RiseExpectedFirewallKeywords {
    [CmdletBinding()]
    param([AllowNull()] $Plan)
    $byHost = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($item in (ConvertTo-RiseFlatList $Plan)) {
        if (([string] (Get-RiseAnyProperty $item @('Operation'))) -cne 'CreateKeyword') { continue }
        $hostName = [string] (Get-RiseAnyProperty $item @('Keyword'))
        $id = [string] (Get-RiseAnyProperty $item @('Id'))
        if (-not (Test-RiseMatch $hostName $script:RisePattern.Site) -or -not (Test-RiseMatch $id $script:RisePattern.KeywordId)) { continue }
        $strict = ((Get-RiseAnyProperty $item @('Strict')) -eq $true)
        $byHost[$hostName] = [ordered]@{ host = $hostName; id = $id; strict = $strict }
    }
    return , @($byHost.Values)
}

# Per regel die het plan maakt (stap CreateRule) wat er na het toepassen moet staan: richting, actie, protocol, adressen,
# trefwoorden, poorten en de binding aan een service, programma of gebruiker (SYSTEM). De probe vergelijkt de actieve regels
# hiermee (state\firewall-expected.json). remoteKeyword noemt de hosts van de trefwoorden waar de regel naar verwijst.
function Get-RiseExpectedFirewallRules {
    [CmdletBinding()]
    param([AllowNull()] $Plan)
    $hostById = @{}
    foreach ($item in (ConvertTo-RiseFlatList $Plan)) {
        if (([string] (Get-RiseAnyProperty $item @('Operation'))) -cne 'CreateKeyword') { continue }
        $hostById[([string] (Get-RiseAnyProperty $item @('Id'))).ToUpperInvariant()] = [string] (Get-RiseAnyProperty $item @('Keyword'))
    }
    $byName = New-Object 'System.Collections.Generic.SortedDictionary[string,object]' ([System.StringComparer]::Ordinal)
    foreach ($item in (ConvertTo-RiseFlatList $Plan)) {
        if (([string] (Get-RiseAnyProperty $item @('Operation'))) -cne 'CreateRule') { continue }
        $name = [string] (Get-RiseAnyProperty $item @('Name'))
        if (-not (Test-RiseMatch $name $script:RisePattern.FirewallRule)) { continue }
        $addresses = New-Object System.Collections.Generic.List[string]
        foreach ($address in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $item @('RemoteAddress')))) { [void] $addresses.Add([string] $address) }
        $keywordHosts = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($keywordId in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $item @('RemoteKeywordId')))) {
            $key = ([string] $keywordId).ToUpperInvariant()
            if ($hostById.ContainsKey($key)) { [void] $keywordHosts.Add($hostById[$key].ToLowerInvariant()) }
            else { [void] $keywordHosts.Add('unknown:' + $key.ToLowerInvariant()) }
        }
        $ports = New-Object System.Collections.Generic.List[string]
        foreach ($port in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $item @('RemotePort')))) { [void] $ports.Add([string] $port) }
        $program = [string] (Get-RiseAnyProperty $item @('Program'))
        $service = [string] (Get-RiseAnyProperty $item @('Service'))
        $localUser = [string] (Get-RiseAnyProperty $item @('LocalUser'))
        $detail = [ordered]@{
            name          = $name
            direction     = [string] (Get-RiseAnyProperty $item @('Direction'))
            action        = [string] (Get-RiseAnyProperty $item @('Action'))
            protocol      = [string] (Get-RiseAnyProperty $item @('Protocol'))
            remoteAddress = [string[]] $addresses.ToArray()
            remoteKeyword = [string[]] @($keywordHosts)
            remotePort    = [string[]] $ports.ToArray()
            program       = $(if ($program) { $program } else { $null })
            service       = $(if ($service) { $service } else { $null })
            localUser     = $(if ($localUser) { $localUser } else { $null })
        }
        $byName[$name] = $detail
    }
    return , @($byName.Values)
}

# De firewallregels van de eindpunten in het netwerk van het profiel (network.endpoints). Per eindpunt en per programma een regel
# rise-net-<naam>-<n>: toestaan, uitgaand, TCP (http, https en tcp) of UDP, naar de host (een FQDN wordt een trefwoord) of het
# IPv4-adres, op de poorten van het eindpunt, gebonden aan het programma: het startbestand van elke genoemde applicatie en de
# kindprocessen van het pakket van die applicatie. Nooit aan elk programma. De regels zijn strikt: zelfs als een host later naar een
# prive- of platformadres wijst, hoort dat bij geen toestemming (RisePolicy.psm1, Get-RiseFirewallPlan). Een profiel kent hoogstens
# 100 zulke regels.
function Get-RiseProfileNetworkRules {
    [CmdletBinding()]
    param(
        [AllowNull()] $Network,
        [Parameter(Mandatory)] $Resolved
    )
    $rules = New-Object System.Collections.Generic.List[object]
    if (-not (Test-RiseObject $Network)) { return , @() }
    $listBox = Get-RisePropertyBox $Network 'endpoints'
    if (-not $listBox.Exists -or -not (Test-RiseArray $listBox.Value)) { return , @() }
    foreach ($endpoint in $listBox.Value) {
        $name = [string] (Get-RisePropertyValue $endpoint 'name')
        $protocol = [string] (Get-RisePropertyValue $endpoint 'protocol')
        $hostText = [string] (Get-RisePropertyValue $endpoint 'host')
        $purpose = [string] (Get-RisePropertyValue $endpoint 'purpose')
        $ports = New-Object System.Collections.Generic.List[int]
        foreach ($port in (Get-RisePropertyBox $endpoint 'ports').Value) { [void] $ports.Add([int] $port) }
        $programs = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($appId in (Get-RisePropertyBox $endpoint 'apps').Value) {
            $found = @($Resolved.Apps | Where-Object { [string] $_.id -ceq [string] $appId })
            if ($found.Count -ne 1) { throw 'network-app-unresolved' }
            [void] $programs.Add([string] $found[0].fullPath)
            if ($found[0].pack) {
                foreach ($child in (Get-RisePackChildren -Pack $Resolved.Packs[[string] $found[0].pack])) { [void] $programs.Add([string] $child) }
            }
        }
        $ruleProtocol = 'TCP'
        if ($protocol -ceq 'udp') { $ruleProtocol = 'UDP' }
        $number = 0
        foreach ($program in $programs) {
            $number++
            $rule = [ordered]@{
                name        = ('rise-net-' + $name + '-' + $number)
                description = (ConvertTo-RiseAscii -Text ('Eindpunt ' + $name + ' (' + $purpose + ') van het examenprofiel: ' + $protocol + ' naar ' + $hostText) -MaxLength 200)
                action      = 'Allow'
                direction   = 'Outbound'
                protocol    = $ruleProtocol
                remotePorts = [int[]] @($ports.ToArray() | Sort-Object)
                program     = $program
                strict      = $true
            }
            if ($protocol -ceq 'http' -or $protocol -ceq 'https') { $rule['hosts'] = [string[]] @($hostText) }
            else { $rule['remoteAddresses'] = [string[]] @($hostText) }
            [void] $rules.Add([pscustomobject] $rule)
        }
    }
    if ($rules.Count -gt $script:RiseMaxNetworkRules) { throw 'network-too-many-rules' }
    return , @($rules.ToArray())
}

# Alle firewallregels van het profiel: base, de eindpunten van de pakketten in het profiel, de websites van het profiel
# (Edge) en de eindpunten in het netwerk van het profiel (Get-RiseProfileNetworkRules). Een pakket met eindpunten in pack.json maar zonder regelbestand is een fout: de applicatie zou stil zonder
# netwerk draaien. Het regelbestand van een pakket maakt de build (policy\firewall\packs\<pakket>.json).
function Get-RiseFirewallRulesForProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $PolicyRoot,
        [Parameter(Mandatory)] $Resolved,
        [AllowEmptyCollection()][string[]] $Packs = @(),
        [AllowEmptyCollection()][string[]] $Sites = @(),
        [AllowNull()] $Network = $null
    )
    $firewall = Join-Path $PolicyRoot 'firewall'
    $rules = New-Object System.Collections.Generic.List[object]
    foreach ($rule in (ConvertTo-RiseFlatList (Get-RiseFirewallRules -Directory $firewall))) { [void] $rules.Add($rule) }
    $packDirectory = Join-Path $firewall 'packs'
    foreach ($pack in $Packs) {
        $file = Join-Path $packDirectory ($pack + '.json')
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            foreach ($rule in (ConvertTo-RiseFlatList (Get-RiseFirewallRules -Directory $packDirectory -Name @($pack)))) { [void] $rules.Add($rule) }
            continue
        }
        $endpoints = Get-RisePropertyBox $Resolved.Packs[[string] $pack] 'endpoints'
        if ($endpoints.Exists -and (Test-RiseArray $endpoints.Value) -and $endpoints.Value.Count -gt 0) { throw 'pack-firewall-missing' }
    }
    if (@($Sites).Count -gt 0) {
        foreach ($rule in (ConvertTo-RiseFlatList (Get-RiseEdgeFirewallRules -Sites $Sites))) { [void] $rules.Add($rule) }
    }
    foreach ($rule in (ConvertTo-RiseFlatList (Get-RiseProfileNetworkRules -Network $Network -Resolved $Resolved))) { [void] $rules.Add($rule) }
    return , @($rules.ToArray())
}

function Invoke-RiseGroupPolicyRefresh {
    [CmdletBinding()]
    param([switch] $Apply, [scriptblock] $Runner)
    if (-not $Apply) { return $null }
    if ($null -eq $Runner) {
        $Runner = {
            $exe = Get-RiseNativePath -Relative 'gpupdate.exe'
            $process = Start-Process -FilePath $exe -ArgumentList '/target:computer', '/force' -Wait -PassThru -WindowStyle Hidden
            return $process.ExitCode
        }
    }
    return (& $Runner)
}

# De afsluitcodes van apply-profile.ps1 voor een mislukte firewall (de stap firewall) en de codes die first-boot.ps1 erbij in de
# staat zet. Elke andere mislukking is afsluitcode 1 (apply-profile-failed). De codes staan ook in RisePolicy.psm1
# ($script:RiseFirewallFailureCodes); een test houdt ze gelijk.
$script:RiseApplyProfileFailureCodes = @{
    21 = 'firewall-agent-unreachable'
    22 = 'firewall-dns-unreachable'
    23 = 'firewall-apply-failed'
    24 = 'firewall-rollback-failed'
    25 = 'firewall-keyword-empty'
}

function Get-RiseApplyProfileFailureCode {
    [CmdletBinding()]
    param([int] $ExitCode)
    if ($script:RiseApplyProfileFailureCodes.ContainsKey($ExitCode)) { return [string] $script:RiseApplyProfileFailureCodes[$ExitCode] }
    return 'apply-profile-failed'
}

function Get-RiseApplyProfileExitCode {
    [CmdletBinding()]
    param([AllowNull()][string] $Code)
    foreach ($key in @($script:RiseApplyProfileFailureCodes.Keys)) {
        if ([string] $script:RiseApplyProfileFailureCodes[$key] -ceq [string] $Code) { return [int] $key }
    }
    return 1
}

#region Trefwoorden van de firewall (dynamic keywords)

# De hosts in de regels van de firewall (Edge-websites, KMS, ctldl, de eindpunten van pakketten en van het profiel) zijn trefwoorden met
# AutoResolve (Learn, 'Windows Firewall Dynamic Keywords'): Windows zet de adressen er zelf bij zodra het filterstuurprogramma van
# netwerkbescherming een DNS-antwoord voor die naam ziet, en haalt ze bij een herstart weer weg. Een regel zonder enig adres geldt niet:
# dan blijft standaard dicht gelden (fail-closed). Wat een host oplost, kan dus wisselen (een site achter een CDN) zonder dat de regel
# verandert. Alles hieronder leest of vult die tabel met providers, zodat elke stap offline te testen is.

# De tabel met trefwoorden zoals de firewall hem nu heeft (Get-NetFirewallDynamicKeywordAddress -All): per trefwoord Id (hoofdletters, met
# accolades), Keyword (kleine letters), AutoResolve en Addresses (de adressen die Windows er tot nu toe bij zette, als lijst). Elke rij heeft
# ook PlatformConflict en StrictConflict: de reden waarom een van de adressen niet mag (een platformadres, of bij Strict ook een
# prive-adres), of $null. De conflicten komen van -ConflictTester (param($Address, $Strict) geeft de reden of $null); zonder tester
# gebruikt de functie Get-RiseAddressConflict van RisePolicy.psm1 als die geladen is.
function Get-RiseKeywordTable {
    [CmdletBinding()]
    param([scriptblock] $Reader, [scriptblock] $ConflictTester)
    if ($null -eq $Reader) { $Reader = { Get-NetFirewallDynamicKeywordAddress -All -ErrorAction Stop } }
    if ($null -eq $ConflictTester) {
        $ConflictTester = {
            param($Address, $Strict)
            if ($null -eq (Get-Command -Name 'Get-RiseAddressConflict' -ErrorAction SilentlyContinue)) { return $null }
            if ($Strict) { return (Get-RiseAddressConflict -Address $Address -Strict) }
            return (Get-RiseAddressConflict -Address $Address)
        }
    }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($item in (ConvertTo-RiseFlatList (& $Reader))) {
        if ($null -eq $item) { continue }
        $id = ([string] (Get-RiseAnyProperty $item @('Id'))).Trim().ToUpperInvariant()
        if ($id.Length -eq 0) { continue }
        $addresses = New-Object System.Collections.Generic.List[string]
        foreach ($part in ([string] (Get-RiseAnyProperty $item @('Addresses'))) -split '[,;\s]+') {
            if ($part.Trim().Length -gt 0) { [void] $addresses.Add($part.Trim()) }
        }
        $platformConflict = $null
        $strictConflict = $null
        foreach ($address in $addresses) {
            if ($null -eq $platformConflict) {
                $reason = & $ConflictTester $address $false
                if ($reason) { $platformConflict = ([string] $address) + ': ' + [string] $reason }
            }
            if ($null -eq $strictConflict) {
                $reason = & $ConflictTester $address $true
                if ($reason) { $strictConflict = ([string] $address) + ': ' + [string] $reason }
            }
        }
        [void] $rows.Add([pscustomobject]@{
                Id               = $id
                Keyword          = ([string] (Get-RiseAnyProperty $item @('Keyword'))).Trim().ToLowerInvariant()
                AutoResolve      = (([string] (Get-RiseAnyProperty $item @('AutoResolve'))) -ieq 'True')
                Addresses        = [string[]] $addresses.ToArray()
                PlatformConflict = $platformConflict
                StrictConflict   = $strictConflict
            })
    }
    return , @($rows.ToArray())
}

# De toestand van elk verwacht trefwoord (Expected: host, id, strict uit state\firewall-expected.json) in de tabel Rows:
# ok (er is minstens een adres en geen conflict), missing (het trefwoord bestaat niet), no-autoresolve, empty (nog geen adres:
# er is nog geen DNS-antwoord gezien, of het is bij de herstart gewist) of conflict (een adres dat niet mag: een platformadres, bij een
# strikt trefwoord ook een prive-adres; zo'n adres wordt nooit afgewacht). Detail is de reden in een korte zin.
function Get-RiseKeywordStates {
    [CmdletBinding()]
    param([AllowNull()] $Expected, [AllowNull()] $Rows)
    $byId = @{}
    foreach ($row in (ConvertTo-RiseFlatList $Rows)) {
        $key = ([string] (Get-RiseAnyProperty $row @('Id'))).ToUpperInvariant()
        if ($key.Length -gt 0) { $byId[$key] = $row }
    }
    $states = New-Object System.Collections.Generic.List[object]
    foreach ($item in (ConvertTo-RiseFlatList $Expected)) {
        $hostName = [string] (Get-RiseAnyProperty $item @('host'))
        $id = ([string] (Get-RiseAnyProperty $item @('id'))).ToUpperInvariant()
        $strict = ((Get-RiseAnyProperty $item @('strict')) -eq $true)
        $state = 'ok'
        $detail = ''
        if (-not $byId.ContainsKey($id)) {
            $state = 'missing'
            $detail = 'het trefwoord bestaat niet'
        }
        else {
            $row = $byId[$id]
            $addresses = ConvertTo-RiseFlatList (Get-RiseAnyProperty $row @('Addresses'))
            $conflict = [string] $(if ($strict) { Get-RiseAnyProperty $row @('StrictConflict') } else { Get-RiseAnyProperty $row @('PlatformConflict') })
            if ((Get-RiseAnyProperty $row @('AutoResolve')) -ne $true) {
                $state = 'no-autoresolve'
                $detail = 'AutoResolve staat uit'
            }
            elseif ($addresses.Count -gt 0 -and $conflict.Length -gt 0) {
                $state = 'conflict'
                $detail = $conflict
            }
            elseif ($addresses.Count -eq 0) {
                $state = 'empty'
                $detail = 'nog geen adres'
            }
        }
        [void] $states.Add([pscustomobject]@{ Host = $hostName; Id = $id; State = $state; Detail = $detail })
    }
    return , @($states.ToArray())
}

# Vult de adressen van de trefwoorden: leeg de DNS-cache van Windows (zonder dat ziet het filterstuurprogramma geen antwoord, want
# Resolve-DnsName heeft geen schakelaar om de cache over te slaan), vraag elke host op en lees de tabel tot alle trefwoorden een adres
# hebben (hoogstens TimeoutSeconds; elke ResolveEverySeconds opnieuw voor wat nog leeg is, want het filterstuurprogramma houdt het
# UDP-pakket niet vast en kan een antwoord missen). Een adres dat niet mag (Get-RiseKeywordStates: conflict) stopt het direct.
# Geeft {Ok, Code, Detail, States, Seconds}; Code is firewall-keyword-empty bij een mislukking. Reader, Resolver, Flusher, Sleeper, Clock en
# ConflictTester zijn providers voor de tests.
function Invoke-RiseKeywordHydration {
    [CmdletBinding()]
    param(
        [AllowNull()] $Keywords,
        [ValidateRange(1, 600)][int] $TimeoutSeconds = 60,
        [ValidateRange(1, 30)][int] $PollSeconds = 2,
        [ValidateRange(1, 60)][int] $ResolveEverySeconds = 10,
        [scriptblock] $Resolver,
        [scriptblock] $Reader,
        [scriptblock] $Flusher,
        [scriptblock] $Sleeper,
        [scriptblock] $Clock,
        [scriptblock] $ConflictTester
    )
    $expected = New-Object System.Collections.Generic.List[object]
    foreach ($item in (ConvertTo-RiseFlatList $Keywords)) {
        $hostName = [string] (Get-RiseAnyProperty $item @('host'))
        $id = ([string] (Get-RiseAnyProperty $item @('id'))).ToUpperInvariant()
        if (-not (Test-RiseMatch $hostName $script:RisePattern.Site) -or -not (Test-RiseMatch $id $script:RisePattern.KeywordId)) { continue }
        [void] $expected.Add([pscustomobject]@{ host = $hostName; id = $id; strict = ((Get-RiseAnyProperty $item @('strict')) -eq $true) })
    }
    if ($expected.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'geen trefwoorden'; States = [object[]] @(); Seconds = 0 }
    }
    if ($null -eq $Resolver) { $Resolver = { param([string] $HostName) [void] (Resolve-DnsName -Name $HostName -DnsOnly -Type A_AAAA -ErrorAction Stop) } }
    if ($null -eq $Flusher) { $Flusher = { Clear-DnsClientCache -ErrorAction Stop } }
    if ($null -eq $Sleeper) { $Sleeper = { param([int] $Seconds) Start-Sleep -Seconds $Seconds } }
    if ($null -eq $Clock) { $Clock = { [datetime]::UtcNow } }

    $start = [datetime] (& $Clock)
    $lastResolve = -1000.0
    $resolveErrors = @{}
    $states = @()
    $seconds = 0
    while ($true) {
        $seconds = [int] ([datetime] (& $Clock) - $start).TotalSeconds
        $rows = Get-RiseKeywordTable -Reader $Reader -ConflictTester $ConflictTester
        $states = Get-RiseKeywordStates -Expected $expected -Rows $rows
        $conflicts = @($states | Where-Object { $_.State -ceq 'conflict' })
        $pending = @($states | Where-Object { $_.State -cne 'ok' })
        if ($conflicts.Count -gt 0) {
            $shown = @($conflicts | Select-Object -First 3 | ForEach-Object { $_.Host + ' wijst naar ' + $_.Detail })
            $text = ConvertTo-RiseAscii -Text ('een trefwoord heeft een adres dat niet mag: ' + ($shown -join '; ')) -MaxLength 280
            return [pscustomobject]@{ Ok = $false; Code = 'firewall-keyword-empty'; Detail = $text; States = [object[]] $states; Seconds = $seconds }
        }
        if ($pending.Count -eq 0) {
            return [pscustomobject]@{ Ok = $true; Code = $null; Detail = ('' + $states.Count + ' trefwoorden hebben adressen (' + $seconds + ' s)'); States = [object[]] $states; Seconds = $seconds }
        }
        if ($seconds -ge $TimeoutSeconds) {
            $shown = @($pending | Select-Object -First 4 | ForEach-Object {
                    $reason = $_.State
                    if ($resolveErrors.ContainsKey($_.Host)) { $reason = $reason + '; DNS: ' + $resolveErrors[$_.Host] }
                    $_.Host + ' (' + $reason + ')'
                })
            $more = ''
            if ($pending.Count -gt 4) { $more = ' en ' + ($pending.Count - 4) + ' andere' }
            $text = ConvertTo-RiseAscii -Text ('' + $pending.Count + ' van ' + $states.Count + ' trefwoorden zonder adres na ' + $TimeoutSeconds + ' s: ' + ($shown -join ', ') + $more) -MaxLength 280
            return [pscustomobject]@{ Ok = $false; Code = 'firewall-keyword-empty'; Detail = $text; States = [object[]] $states; Seconds = $seconds }
        }
        if (($seconds - $lastResolve) -ge $ResolveEverySeconds) {
            try { & $Flusher } catch { Write-Verbose 'DNS-cache niet geleegd' }
            foreach ($state in $pending) {
                try { & $Resolver ([string] $state.Host) }
                catch { $resolveErrors[[string] $state.Host] = ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 60 }
            }
            $lastResolve = $seconds
        }
        & $Sleeper $PollSeconds
    }
}

# De instellingen waar FQDN-regels van afhangen, als een korte regel voor het logboek (Learn, 'Windows Firewall Dynamic Keywords' en 'Turn on
# network protection'): netwerkbescherming (blokkeren of audit; Learn eist een van beide), real-time bescherming, gedragsbewaking, de
# cloudbescherming (MAPS, Learn eist die voor netwerkbescherming), de platformversie van Defender Antivirus (minstens 4.18.2209.7) en het
# beleid voor DNS over HTTPS (moet 1 zijn: uit). Alleen voor het logboek en de foutmelding; geen enkele controle hangt hiervan af.
# Wat een lezer niet geeft, staat als onbekend.
function Get-RiseNetworkProtectionFacts {
    [CmdletBinding()]
    param([scriptblock] $PreferenceReader, [scriptblock] $StatusReader, [scriptblock] $DohReader)
    if ($null -eq $PreferenceReader) { $PreferenceReader = { Get-MpPreference -ErrorAction Stop } }
    if ($null -eq $StatusReader) { $StatusReader = { Get-MpComputerStatus -ErrorAction Stop } }
    if ($null -eq $DohReader) {
        $DohReader = {
            $item = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' -Name 'DoHPolicy' -ErrorAction SilentlyContinue
            if ($null -eq $item) { return $null }
            return $item.DoHPolicy
        }
    }
    $preference = $null
    $status = $null
    $doh = $null
    try { $preference = & $PreferenceReader } catch { $preference = $null }
    try { $status = & $StatusReader } catch { $status = $null }
    try { $doh = & $DohReader } catch { $doh = $null }
    $protection = 'onbekend'
    $value = Get-RiseAnyProperty $preference @('EnableNetworkProtection')
    if ($null -ne $value) {
        $protection = switch ([string] $value) { '0' { 'uit' } '1' { 'blokkeren' } '2' { 'audit' } default { 'onbekend' } }
    }
    $realtime = 'onbekend'
    $value = Get-RiseAnyProperty $status @('RealTimeProtectionEnabled')
    if ($null -ne $value) { $realtime = $(if ([bool] $value) { 'aan' } else { 'uit' }) }
    $behavior = 'onbekend'
    $value = Get-RiseAnyProperty $status @('BehaviorMonitorEnabled')
    if ($null -ne $value) { $behavior = $(if ([bool] $value) { 'aan' } else { 'uit' }) }
    $cloud = 'onbekend'
    $value = Get-RiseAnyProperty $preference @('MAPSReporting')
    if ($null -ne $value) {
        $cloud = switch ([string] $value) { '0' { 'uit' } '1' { 'basis' } '2' { 'geavanceerd' } default { 'onbekend' } }
    }
    $platform = [string] (Get-RiseAnyProperty $status @('AMProductVersion'))
    if (-not (Test-RiseMatch $platform '\A[0-9]{1,3}(\.[0-9]{1,6}){1,3}\z')) { $platform = 'onbekend' }
    $dohText = 'niet gezet'
    if ($null -ne $doh) { $dohText = ConvertTo-RiseAscii -Text ([string] $doh) -MaxLength 10 }
    return ('netwerkbescherming=' + $protection + '; realtime=' + $realtime + '; gedragsbewaking=' + $behavior + '; cloud=' + $cloud + '; platform=' + $platform + '; doh-beleid=' + $dohText)
}

# Zet de trefwoorden terug die er niet (meer) zijn of die AutoResolve missen: Creator en Remover zijn providers
# (param($Id, $Keyword) en param($Id)). De taak die bij het opstarten de adressen vult, doet dit eerst: wat een herstart met de
# trefwoorden zelf doet (blijven ze staan, of alleen de adressen weg?) is NIET GEMETEN; zo maakt het niet uit. Geeft de lijst
# {Id, Host, Action} van wat is gedaan (created of recreated).
function Restore-RiseFirewallKeywords {
    [CmdletBinding()]
    param(
        [AllowNull()] $Keywords,
        [scriptblock] $Reader,
        [scriptblock] $Creator,
        [scriptblock] $Remover,
        [scriptblock] $ConflictTester
    )
    if ($null -eq $Creator) {
        $Creator = { param([string] $Id, [string] $Keyword) [void] (New-NetFirewallDynamicKeywordAddress -Id $Id -Keyword $Keyword -AutoResolve $true -ErrorAction Stop) }
    }
    if ($null -eq $Remover) { $Remover = { param([string] $Id) Remove-NetFirewallDynamicKeywordAddress -Id $Id -ErrorAction Stop } }
    $rows = Get-RiseKeywordTable -Reader $Reader -ConflictTester $ConflictTester
    $byId = @{}
    foreach ($row in $rows) { $byId[[string] $row.Id] = $row }
    $done = New-Object System.Collections.Generic.List[object]
    foreach ($item in (ConvertTo-RiseFlatList $Keywords)) {
        $hostName = [string] (Get-RiseAnyProperty $item @('host'))
        $id = ([string] (Get-RiseAnyProperty $item @('id'))).ToUpperInvariant()
        if (-not (Test-RiseMatch $hostName $script:RisePattern.Site) -or -not (Test-RiseMatch $id $script:RisePattern.KeywordId)) { continue }
        if (-not $byId.ContainsKey($id)) {
            & $Creator $id $hostName
            [void] $done.Add([pscustomobject]@{ Id = $id; Host = $hostName; Action = 'created' })
        }
        elseif (-not [bool] $byId[$id].AutoResolve) {
            & $Remover $id
            & $Creator $id $hostName
            [void] $done.Add([pscustomobject]@{ Id = $id; Host = $hostName; Action = 'recreated' })
        }
    }
    return , @($done.ToArray())
}

# Wat de taak 'RISE Firewall Prehydrate' bij elke opstart doet (prehydrate-firewall.ps1): de trefwoorden uit state\firewall-expected.json
# terugzetten waar nodig en de adressen vullen (Invoke-RiseKeywordHydration). Zonder -Apply is dit een plan: er wordt niets gelezen
# van de firewall en niets veranderd. Geeft {Ok, Code, Detail, Restored, Result}; Ok is waar zonder trefwoorden.
function Invoke-RiseFirewallPrehydrate {
    [CmdletBinding()]
    param(
        [AllowNull()] $Expected,
        [switch] $Apply,
        [ValidateRange(1, 600)][int] $TimeoutSeconds = 90,
        [hashtable] $Providers = @{}
    )
    $box = Get-RisePropertyBox $Expected 'keywords'
    if (-not (Test-RiseObject $Expected) -or -not $box.Exists -or -not (Test-RiseArray $box.Value)) {
        return [pscustomobject]@{ Ok = $false; Code = 'firewall-keyword-empty'; Detail = 'state\firewall-expected.json heeft geen lijst keywords'; Restored = @(); Result = $null }
    }
    $keywords = @($box.Value)
    if (-not $Apply) {
        return [pscustomobject]@{ Ok = $true; Code = $null; Detail = ('plan: ' + $keywords.Count + ' trefwoorden terugzetten waar nodig en hun adressen vullen'); Restored = @(); Result = $null }
    }
    $restoreArguments = @{ Keywords = $keywords }
    foreach ($name in 'Reader', 'Creator', 'Remover', 'ConflictTester') {
        if ($Providers.ContainsKey($name) -and $null -ne $Providers[$name]) { $restoreArguments[$name] = $Providers[$name] }
    }
    $restored = Restore-RiseFirewallKeywords @restoreArguments
    $hydrationArguments = @{ Keywords = $keywords; TimeoutSeconds = $TimeoutSeconds }
    foreach ($name in 'Resolver', 'Reader', 'Flusher', 'Sleeper', 'Clock', 'ConflictTester') {
        if ($Providers.ContainsKey($name) -and $null -ne $Providers[$name]) { $hydrationArguments[$name] = $Providers[$name] }
    }
    $result = Invoke-RiseKeywordHydration @hydrationArguments
    return [pscustomobject]@{ Ok = [bool] $result.Ok; Code = $result.Code; Detail = [string] $result.Detail; Restored = $restored; Result = $result }
}

# De taak 'RISE Firewall Prehydrate': bij elke opstart (30 seconden vertraagd, als SYSTEM) prehydrate-firewall.ps1 -Apply. Windows wist de
# adressen van de trefwoorden bij een herstart; deze taak vraagt de hosts op zodat de regels voor de websites, KMS en de eindpunten
# meteen werken (Learn noemt dit prehydration). Het script start met de call-operator (New-RiseScriptCommandLine), niet met -File.
# Bij een fout probeert de taak het nog drie keer; de taak zet zichzelf nooit uit.
function New-RiseFirewallPrehydrateTaskXml {
    [CmdletBinding()]
    param(
        [string] $ScriptPath = 'C:\RISE\bin\prehydrate-firewall.ps1',
        [string] $PowerShellPath
    )
    if (-not $PowerShellPath) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $PowerShellPath = Join-Path $windows 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = New-RiseScriptCommandLine -ScriptPath $ScriptPath -ScriptArguments '-Apply'
    $lines = @(
        '<?xml version="1.0" encoding="UTF-16"?>',
        '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
        '  <RegistrationInfo>',
        '    <Description>RISE: zet bij elke opstart de trefwoorden van de firewall terug waar nodig en vul hun adressen (prehydration), zodat de regels voor hostnamen meteen werken. Het resultaat staat in C:\RISE\logs\prehydrate.log.</Description>',
        '  </RegistrationInfo>',
        '  <Triggers>',
        '    <BootTrigger>',
        '      <Enabled>true</Enabled>',
        '      <Delay>PT30S</Delay>',
        '    </BootTrigger>',
        '  </Triggers>',
        '  <Principals>',
        '    <Principal id="Author">',
        '      <UserId>S-1-5-18</UserId>',
        '      <RunLevel>HighestAvailable</RunLevel>',
        '    </Principal>',
        '  </Principals>',
        '  <Settings>',
        '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
        '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
        '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
        '    <AllowHardTerminate>true</AllowHardTerminate>',
        '    <StartWhenAvailable>true</StartWhenAvailable>',
        '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
        '    <AllowStartOnDemand>true</AllowStartOnDemand>',
        '    <Enabled>true</Enabled>',
        '    <Hidden>false</Hidden>',
        '    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>',
        '    <Priority>7</Priority>',
        '    <RestartOnFailure>',
        '      <Interval>PT1M</Interval>',
        '      <Count>3</Count>',
        '    </RestartOnFailure>',
        '  </Settings>',
        '  <Actions Context="Author">',
        '    <Exec>',
        ('      <Command>' + [System.Security.SecurityElement]::Escape($PowerShellPath) + '</Command>'),
        ('      <Arguments>' + [System.Security.SecurityElement]::Escape($arguments) + '</Arguments>'),
        '    </Exec>',
        '  </Actions>',
        '</Task>'
    )
    return ($lines -join "`r`n")
}

#endregion

# Een korte controle van de trefwoorden van de firewall, voor in de transactie van apply-profile.ps1: de adressen van elk trefwoord worden
# gevuld (Invoke-RiseKeywordHydration: de DNS-cache leeg, elke host opvragen, de tabel lezen tot alle trefwoorden een adres hebben) en elk
# adres mag er zijn. De uitkomst is {Ok, Code, Detail}; Code is firewall-keyword-empty (afsluitcode 25). Het logboek krijgt de toestand van
# elk trefwoord en de instellingen waar het van afhangt (Get-RiseNetworkProtectionFacts). Hydrator is een provider voor de tests
# (param($Keywords) geeft {Ok, Code, Detail, States}).
function Invoke-RiseKeywordVerification {
    [CmdletBinding()]
    param(
        [AllowNull()] $Keywords,
        [scriptblock] $Hydrator,
        [scriptblock] $FactsReader,
        [ValidateRange(1, 600)][int] $TimeoutSeconds = 60
    )
    $list = ConvertTo-RiseFlatList $Keywords
    if ($list.Count -eq 0) { return [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'geen trefwoorden' } }
    if ($null -eq $FactsReader) { $FactsReader = { Get-RiseNetworkProtectionFacts } }
    try { Write-RiseLog -Message ('firewall: netwerkbescherming: ' + (& $FactsReader)) }
    catch { Write-RiseLog -Message 'firewall: de instellingen van netwerkbescherming zijn niet te lezen' -Level WARN }
    if ($null -ne $Hydrator) { $outcome = & $Hydrator $list }
    else { $outcome = Invoke-RiseKeywordHydration -Keywords $list -TimeoutSeconds $TimeoutSeconds }
    foreach ($state in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $outcome @('States')))) {
        $level = 'INFO'
        if (([string] (Get-RiseAnyProperty $state @('State'))) -cne 'ok') { $level = 'WARN' }
        Write-RiseLog -Message ('firewall: trefwoord ' + [string] (Get-RiseAnyProperty $state @('Host')) + ': ' + [string] (Get-RiseAnyProperty $state @('State'))) -Level $level
    }
    $ok = ((Get-RiseAnyProperty $outcome @('Ok')) -eq $true)
    $detail = ConvertTo-RiseAscii -Text ([string] (Get-RiseAnyProperty $outcome @('Detail'))) -MaxLength 280
    if ($ok) { return [pscustomobject]@{ Ok = $true; Code = $null; Detail = $detail } }
    if ($detail.Length -eq 0) { $detail = 'de trefwoorden hebben geen adres' }
    return [pscustomobject]@{ Ok = $false; Code = 'firewall-keyword-empty'; Detail = $detail }
}

# De controle na het dichtzetten van de firewall, als SYSTEM (net als de agent): kan dit proces de WireServer bereiken
# (TCP 80 en 32526) en een naam oplossen? De agent doet hetzelfde als SYSTEM: de regels voor SYSTEM gelden voor dit proces
# ook, dus een fout in die regels zie je hier en niet pas als de agent wegvalt. De metadata-service (TCP 80) wordt alleen
# gemeld: mislukt die, dan blijft de firewall dicht. Connector en Resolver zijn providers (de tests geven ze mee); de
# standaard doen echt verkeer, met een korte time-out en een paar pogingen. Geeft {Ok, Code, Detail, Checks}; Code is
# firewall-agent-unreachable (WireServer) of firewall-dns-unreachable (naam oplossen).
function Test-RiseAgentReachable {
    [CmdletBinding()]
    param(
        [scriptblock] $Connector,
        [scriptblock] $Resolver,
        [scriptblock] $Sleep,
        [string] $WireServer = '168.63.129.16',
        [string] $MetadataService = '169.254.169.254',
        [string] $DnsName = 'login.microsoftonline.com',
        [int] $Attempts = 3,
        [int] $TimeoutMilliseconds = 3000,
        [int] $WaitSeconds = 2
    )
    if ($null -eq $Connector) {
        # Een TCP-verbinding met een time-out. connected, of een korte reden: blocked (WSAEACCES: de firewall weigert),
        # timeout of socket-<code>.
        $Connector = {
            param([string] $Address, [int] $Port, [int] $TimeoutMilliseconds)
            $client = New-Object System.Net.Sockets.TcpClient
            try {
                $pending = $client.BeginConnect($Address, $Port, $null, $null)
                if (-not $pending.AsyncWaitHandle.WaitOne($TimeoutMilliseconds, $false)) { return 'timeout' }
                $client.EndConnect($pending)
                return 'connected'
            }
            catch [System.Net.Sockets.SocketException] {
                if ($_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AccessDenied) { return 'blocked' }
                return ('socket-' + [int] $_.Exception.SocketErrorCode)
            }
            finally {
                $client.Close()
            }
        }
    }
    if ($null -eq $Resolver) {
        # Het aantal adressen dat de naam oplost, of een korte reden.
        $Resolver = {
            param([string] $Name, [int] $TimeoutMilliseconds)
            $pending = [System.Net.Dns]::BeginGetHostAddresses($Name, $null, $null)
            if (-not $pending.AsyncWaitHandle.WaitOne($TimeoutMilliseconds, $false)) { return 'timeout' }
            return @([System.Net.Dns]::EndGetHostAddresses($pending)).Count
        }
    }
    if ($null -eq $Sleep) { $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds } }

    $connectAction = {
        param($Provider, [string] $Address, [int] $Port, [int] $Timeout)
        $result = & $Provider $Address $Port $Timeout
        if ([string] $result -ceq 'connected') { return 'ok' }
        return ([string] $result)
    }
    $resolveAction = {
        param($Provider, [string] $Name, [int] $Timeout)
        $count = & $Provider $Name $Timeout
        if ($count -is [int] -and $count -gt 0) { return 'ok' }
        return ('geen-adres-' + [string] $count)
    }
    $wire80 = Invoke-RiseCheckWithRetry -Name 'wireserver-80' -Action $connectAction -ActionArguments @($Connector, $WireServer, 80, $TimeoutMilliseconds) -Tries $Attempts -WaitSeconds $WaitSeconds -Sleep $Sleep
    $wire32526 = Invoke-RiseCheckWithRetry -Name 'wireserver-32526' -Action $connectAction -ActionArguments @($Connector, $WireServer, 32526, $TimeoutMilliseconds) -Tries $Attempts -WaitSeconds $WaitSeconds -Sleep $Sleep
    $dns = Invoke-RiseCheckWithRetry -Name 'dns' -Action $resolveAction -ActionArguments @($Resolver, $DnsName, $TimeoutMilliseconds) -Tries $Attempts -WaitSeconds $WaitSeconds -Sleep $Sleep
    $metadata = Invoke-RiseCheckWithRetry -Name 'imds-80' -Action $connectAction -ActionArguments @($Connector, $MetadataService, 80, $TimeoutMilliseconds) -Tries 1 -WaitSeconds 0 -Sleep $Sleep

    $checks = @($wire80, $wire32526, $dns, $metadata)
    $code = $null
    if (-not $wire80.Ok -or -not $wire32526.Ok) { $code = 'firewall-agent-unreachable' }
    elseif (-not $dns.Ok) { $code = 'firewall-dns-unreachable' }
    $texts = New-Object System.Collections.Generic.List[string]
    foreach ($check in $checks) {
        $state = 'ok'
        if (-not $check.Ok) { $state = $check.Detail }
        [void] $texts.Add($check.Name + '=' + $state)
    }
    return [pscustomobject]@{ Ok = ($null -eq $code); Code = $code; Detail = ($texts -join '; '); Checks = $checks }
}

# Een controle met een paar pogingen: Action geeft 'ok' of een korte reden. Een uitzondering telt als mislukte poging.
function Invoke-RiseCheckWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][scriptblock] $Action,
        [object[]] $ActionArguments = @(),
        [int] $Tries = 1,
        [int] $WaitSeconds = 0,
        [Parameter(Mandatory)][scriptblock] $Sleep
    )
    $detail = 'niet gedaan'
    $ok = $false
    $used = 0
    for ($n = 1; $n -le $Tries; $n++) {
        $used = $n
        try { $detail = [string] (& $Action @ActionArguments) }
        catch { $detail = 'fout' }
        if ($detail -ceq 'ok') { $ok = $true; break }
        if ($n -lt $Tries) { & $Sleep $WaitSeconds }
    }
    return [pscustomobject]@{ Name = $Name; Ok = $ok; Detail = (ConvertTo-RiseAscii -Text $detail -MaxLength 40); Attempts = $used }
}

#endregion

#region Registratie van de host

# Het token mag niet leeg zijn en geen spatie, aanhalingsteken of niet-ASCII teken bevatten (dat zou
# de command line van msiexec veranderen). De functie geeft nooit het token of een teken ervan terug.
function Test-RiseRegistrationToken {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Token)
    if ([string]::IsNullOrEmpty($Token)) { return [pscustomobject]@{ Valid = $false; Reason = 'token-empty' } }
    if ($Token.Length -gt 8192) { return [pscustomobject]@{ Valid = $false; Reason = 'token-too-long' } }
    foreach ($character in $Token.ToCharArray()) {
        $code = [int] $character
        if ($code -le 32 -or $code -ge 127 -or $code -eq 34) {
            return [pscustomobject]@{ Valid = $false; Reason = 'token-characters' }
        }
    }
    return [pscustomobject]@{ Valid = $true; Reason = 'ok' }
}

function Get-RiseInstallerPolicyValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\Policies\Microsoft\Windows\Installer')
        if ($null -eq $key) { return $null }
        try {
            return $key.GetValue($Name, $null)
        }
        finally {
            $key.Dispose()
        }
    }
    finally {
        $base.Dispose()
    }
}

# Windows Installer schrijft een log met alle eigenschappen als het beleid Logging gezet is, en
# schrijft command lines in het log als het beleid Debug de bit 4 heeft (Learn: Logging, Debug). In
# beide gevallen zou het token in een bestand kunnen komen. Dan installeert register-host niet.
function Get-RiseMsiLoggingProblems {
    [CmdletBinding()]
    param([scriptblock] $Reader)
    if ($null -eq $Reader) { $Reader = { param($Name) Get-RiseInstallerPolicyValue -Name $Name } }
    $problems = New-Object System.Collections.Generic.List[string]
    $logging = & $Reader 'Logging'
    if (-not [string]::IsNullOrEmpty([string] $logging)) { [void] $problems.Add('msi-logging-policy') }
    $debug = & $Reader 'Debug'
    if ($null -ne $debug) {
        try {
            if (([int] $debug -band 4) -ne 0) { [void] $problems.Add('msi-debug-policy') }
        }
        catch {
            [void] $problems.Add('msi-debug-policy')
        }
    }
    return , ([string[]] $problems.ToArray())
}

# De waarde van het beleid 'Include command line in process creation events' (Learn: Policy CSP ADMX_AuditSettings,
# IncludeCmdLine): HKLM\Software\Microsoft\Windows\CurrentVersion\Policies\System\Audit, ProcessCreationIncludeCmdLine_Enabled.
function Get-RiseCommandLineAuditValue {
    [CmdletBinding()]
    param()
    $absent = [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit')
        if ($null -eq $key) { return $absent }
        try {
            $value = $key.GetValue('ProcessCreationIncludeCmdLine_Enabled', $null)
            if ($null -eq $value) { return $absent }
            return [pscustomobject]@{ Exists = $true; Kind = [string] $key.GetValueKind('ProcessCreationIncludeCmdLine_Enabled'); Value = $value }
        }
        finally {
            $key.Dispose()
        }
    }
    finally {
        $base.Dispose()
    }
}

# msiexec krijgt het token op de opdrachtregel. Staat 'Include command line in process creation events' aan (en het
# auditbeleid 'Audit Process Creation' ook), dan komt die opdrachtregel ongeredigeerd in gebeurtenis 4688 van het
# beveiligingslogboek. Learn: de instelling werkt alleen samen met 'Audit Process Creation'. Dit script weigert al bij de
# registerwaarde alleen: staat die op 1, dan zet een latere wijziging van het auditbeleid de opdrachtregels alsnog in het
# logboek. Een waarde die niet te lezen is of van een onverwacht type, telt ook als aan (de veilige kant).
# Zonder de waarde (niet geconfigureerd) komt de opdrachtregel niet in de gebeurtenis.
function Get-RiseCommandLineAuditingProblems {
    [CmdletBinding()]
    param([scriptblock] $Reader)
    if ($null -eq $Reader) { $Reader = { Get-RiseCommandLineAuditValue } }
    $problems = New-Object System.Collections.Generic.List[string]
    $info = $null
    try { $info = & $Reader } catch { $info = $null }
    if (-not (Test-RiseObject $info)) {
        [void] $problems.Add('cmdline-auditing-unreadable')
        return , ([string[]] $problems.ToArray())
    }
    if ((Get-RisePropertyValue $info 'Exists') -ne $true) { return , ([string[]] $problems.ToArray()) }
    $kind = [string] (Get-RisePropertyValue $info 'Kind')
    $value = Get-RisePropertyValue $info 'Value'
    if ($kind -cne 'DWord' -or ($value -isnot [int] -and $value -isnot [long] -and $value -isnot [uint32])) {
        [void] $problems.Add('cmdline-auditing-unknown')
    }
    elseif ($value -ne 0) {
        [void] $problems.Add('cmdline-auditing-enabled')
    }
    return , ([string[]] $problems.ToArray())
}

function Find-RiseVendorMsi {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Directory, [Parameter(Mandatory)][string] $Pattern)
    $files = @(Get-ChildItem -LiteralPath $Directory -Filter $Pattern -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { throw 'msi-not-found' }
    if ($files.Count -gt 1) { throw 'msi-ambiguous' }
    return $files[0].FullName
}

# De Authenticode-handtekening van een bestand, kort: Status (Valid of een andere waarde van Get-AuthenticodeSignature), de Subject van het bladcertificaat en de melding.
# Een fout van de cmdlet is een uitzondering. Gemeten op een werkplek met de twee MSI's van de AVD-agent (25 december 2026): Valid, CN=Microsoft Corporation.
# NIET GEMETEN: of de cmdlet op een VM met een dichte firewall (geen toegang tot de CRL's) en onder gehandhaafde applicatiecontrole dezelfde uitkomst geeft.
function Get-RiseFileSignature {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    $subject = ''
    if ($null -ne $signature.SignerCertificate) { $subject = [string] $signature.SignerCertificate.Subject }
    return [pscustomobject]@{ Status = [string] $signature.Status; Subject = $subject; Message = [string] $signature.StatusMessage }
}

# De CN's uit de Subject van een certificaat ('CN=Microsoft Corporation, O=...'): een waarde tussen aanhalingstekens (met een komma erin) blijft heel. Meestal is er een. De aanroeper
# zet er @() omheen: een lege uitkomst geeft dan niets terug. Een komma-omhulsel (zoals andere functies hier hebben) zou een lege lijst in een tweede lijst brengen en Count 1 geven,
# waarna een Subject zonder CN door de controle op de uitgever zou glippen.
function Get-RiseCertificateCommonName {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Subject)
    $names = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($Subject)) {
        foreach ($match in [regex]::Matches($Subject, '(?:^|,\s*)CN=(?:"((?:[^"]|"")*)"|([^,]*))')) {
            if ($match.Groups[1].Success) { [void] $names.Add($match.Groups[1].Value.Replace('""', '"').Trim()) }
            else { [void] $names.Add($match.Groups[2].Value.Trim()) }
        }
    }
    return $names.ToArray()
}

# Controleert een installatiebestand van de AVD-agent of de boot loader voordat msiexec het start (register-host.ps1). Geeft een object met Ok, Code (ok of een korte code), Detail,
# Sha256 en InVendor; het gooit nooit een uitzondering en het token komt er nergens in. De controles:
#   - een bestand in de vendor-map (C:\RISE\vendor) heeft een SHA-256 die gelijk is aan die in policy\manifest.json (de build legde hem vast: msi-not-in-manifest, msi-hash-mismatch);
#     een bestand buiten die map (een -AgentMsi of -BootLoaderMsi die de aanroeper expliciet meegeeft, voor de tests en voor een VM zonder bestanden in het image) heeft die controle niet;
#   - de handtekening is Valid en de CN van het bladcertificaat is precies Publisher (Microsoft Corporation), ook voor een expliciet pad (msi-signature-invalid, msi-publisher-mismatch).
# SignatureReader en HashReader zijn voor de tests.
function Test-RiseVendorMsi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Path,
        [Parameter(Mandatory)][string] $VendorDirectory,
        [AllowNull()][AllowEmptyString()][string] $ManifestPath,
        [AllowNull()][scriptblock] $SignatureReader,
        [AllowNull()][scriptblock] $HashReader,
        [string] $Publisher = 'Microsoft Corporation'
    )
    $fail = {
        param($Code, $Detail, $Sha, $InVendor)
        return [pscustomobject]@{ Ok = $false; Code = $Code; Detail = (ConvertTo-RiseAscii -Text $Detail -MaxLength 160); Sha256 = $Sha; InVendor = $InVendor }
    }
    $full = ''
    $inVendor = $false
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        $vendorFull = [System.IO.Path]::GetFullPath($VendorDirectory).TrimEnd('\') + '\'
        $inVendor = $full.StartsWith($vendorFull, [System.StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return (& $fail 'msi-unreadable' 'het pad is ongeldig' '' $false)
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return (& $fail 'msi-unreadable' 'het bestand ontbreekt' '' $inVendor) }
    $name = [System.IO.Path]::GetFileName($full)
    $sha = ''
    try {
        if ($null -eq $HashReader) { $sha = [string] (Get-FileHash -LiteralPath $full -Algorithm SHA256 -ErrorAction Stop).Hash }
        else { $sha = [string] (& $HashReader $full) }
        $sha = $sha.ToLowerInvariant()
    }
    catch {
        return (& $fail 'msi-unreadable' 'de SHA-256 is niet te berekenen' '' $inVendor)
    }
    if ($inVendor) {
        $expected = Get-RiseManifestHash -FileName $name -Path $ManifestPath
        if ($null -eq $expected) { return (& $fail 'msi-not-in-manifest' ($name + ' staat niet (eenduidig) in policy\manifest.json') $sha $true) }
        if ($expected -cne $sha) { return (& $fail 'msi-hash-mismatch' ($name + ': de SHA-256 is niet die van de build (' + $sha.Substring(0, [Math]::Min(12, $sha.Length)) + ' tegen ' + $expected.Substring(0, 12) + ')') $sha $true) }
    }
    $signature = $null
    try {
        if ($null -eq $SignatureReader) { $signature = Get-RiseFileSignature -Path $full }
        else { $signature = & $SignatureReader $full }
    }
    catch {
        return (& $fail 'msi-unreadable' ('de handtekening is niet te lezen: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) $sha $inVendor)
    }
    $status = ''
    $subject = ''
    $message = ''
    if ($null -ne $signature) {
        $status = [string] (Get-RiseAnyProperty $signature @('Status'))
        $subject = [string] (Get-RiseAnyProperty $signature @('Subject'))
        $message = [string] (Get-RiseAnyProperty $signature @('Message'))
    }
    if ($status -cne 'Valid') { return (& $fail 'msi-signature-invalid' ($name + ': de handtekening geeft Status ' + $status + $(if ($message) { ' (' + (ConvertTo-RiseAscii -Text $message -MaxLength 80) + ')' } else { '' })) $sha $inVendor) }
    $commonNames = @(Get-RiseCertificateCommonName -Subject $subject)
    if ($commonNames.Count -ne 1 -or $commonNames[0] -cne $Publisher) {
        return (& $fail 'msi-publisher-mismatch' ($name + ': de uitgever is ' + (ConvertTo-RiseAscii -Text ($commonNames -join ' | ') -MaxLength 60) + ', verwacht ' + $Publisher) $sha $inVendor)
    }
    return [pscustomobject]@{ Ok = $true; Code = 'ok'; Detail = ($name + ': handtekening Valid, ' + $Publisher); Sha256 = $sha; InVendor = $inVendor }
}

function Get-RiseInstalledProductNames {
    [CmdletBinding()]
    param()
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($view in @([Microsoft.Win32.RegistryView]::Registry64, [Microsoft.Win32.RegistryView]::Registry32)) {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, $view)
        try {
            $root = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
            if ($null -eq $root) { continue }
            try {
                foreach ($subName in $root.GetSubKeyNames()) {
                    $sub = $root.OpenSubKey($subName)
                    if ($null -eq $sub) { continue }
                    try {
                        $display = $sub.GetValue('DisplayName', $null)
                        if ($display) { [void] $names.Add([string] $display) }
                    }
                    finally {
                        $sub.Dispose()
                    }
                }
            }
            finally {
                $root.Dispose()
            }
        }
        finally {
            $base.Dispose()
        }
    }
    return , ([string[]] $names.ToArray())
}

# De regel voor het plan: laat de plaats van het token zien, nooit het token zelf.
function Get-RiseMsiCommandText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $MsiPath, [string[]] $Properties = @())
    $text = 'msiexec.exe /i "' + $MsiPath + '" /quiet /norestart'
    if (@($Properties).Count -gt 0) { $text += ' ' + (@($Properties) -join ' ') }
    return $text
}

# Voert msiexec uit. Het token zit in Properties (REGISTRATIONTOKEN=...). Fouttekst gaat door
# Protect-RiseText met Redact, en de oorspronkelijke fout blijft niet achter in $Error.
function Invoke-RiseMsiInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $MsiPath,
        [string[]] $Properties = @(),
        [string[]] $Redact = @(),
        [scriptblock] $Runner,
        [int] $TimeoutSeconds = 900
    )
    if ($null -eq $Runner) {
        $Runner = {
            param($File, $Arguments, $Seconds)
            $info = New-Object System.Diagnostics.ProcessStartInfo
            $info.FileName = $File
            $info.Arguments = $Arguments
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $process = [System.Diagnostics.Process]::Start($info)
            if (-not $process.WaitForExit($Seconds * 1000)) {
                try { $process.Kill() } catch { Write-Verbose 'proces niet te stoppen' }
                throw 'msiexec-timeout'
            }
            return $process.ExitCode
        }
    }
    $arguments = '/i "' + $MsiPath + '" /quiet /norestart'
    if (@($Properties).Count -gt 0) { $arguments += ' ' + (@($Properties) -join ' ') }
    $exitCode = $null
    $failure = $null
    try {
        $exitCode = [int] (& $Runner (Get-RiseNativePath -Relative 'msiexec.exe') $arguments $TimeoutSeconds)
    }
    catch {
        $failure = Protect-RiseText -Text ('' + $_.Exception.Message) -Redact $Redact
    }
    if ($null -ne $failure) {
        # $Error van de module is een eigen lijst; alleen $global:Error is de lijst van de sessie.
        $global:Error.Clear()
        throw (ConvertTo-RiseAscii -Text ('msiexec-error: ' + $failure) -MaxLength 300)
    }
    return $exitCode
}

# 0 is gelukt; 3010 is gelukt maar vraagt een herstart (die doet de engine, nooit dit script).
function Test-RiseMsiExitCode {
    [CmdletBinding()]
    param([Parameter(Mandatory)][int] $ExitCode)
    return (($ExitCode -eq 0) -or ($ExitCode -eq 3010))
}

# De registratiestatus van de agent. Learn ('Troubleshoot Azure Virtual Desktop Agent Issues', INVALID_REGISTRATION_TOKEN):
# in HKLM\SOFTWARE\Microsoft\RDInfraAgent is IsRegistered 1 en RegistrationToken leeg als de host is geregistreerd.
# De functie leest het token alleen om te zien of het leeg is: de waarde komt nergens in het resultaat of in een logboek.
function Get-RiseHostRegistrationState {
    [CmdletBinding()]
    param()
    $state = [pscustomobject]@{ KeyExists = $false; IsRegisteredKind = $null; IsRegistered = $null; TokenBlank = $true }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\Microsoft\RDInfraAgent')
        if ($null -eq $key) { return $state }
        try {
            $state.KeyExists = $true
            $registered = $key.GetValue('IsRegistered', $null)
            if ($null -ne $registered) {
                $state.IsRegisteredKind = [string] $key.GetValueKind('IsRegistered')
                $state.IsRegistered = $registered
            }
            $token = $key.GetValue('RegistrationToken', $null)
            $state.TokenBlank = (($null -eq $token) -or (($token -is [string]) -and [string]::IsNullOrWhiteSpace($token)))
            $token = $null
        }
        finally {
            $key.Dispose()
        }
    }
    finally {
        $base.Dispose()
    }
    return $state
}

# Geregistreerd is: de sleutel bestaat, IsRegistered is een DWORD met waarde 1 en RegistrationToken is leeg.
# De reden is een korte code voor het logboek en de melding.
function Test-RiseHostRegistered {
    [CmdletBinding()]
    param([AllowNull()] $State)
    $result = [pscustomobject]@{ Registered = $false; Reason = 'unreadable' }
    if (-not (Test-RiseObject $State)) { return $result }
    if ((Get-RisePropertyValue $State 'KeyExists') -ne $true) { $result.Reason = 'key-missing'; return $result }
    $kind = [string] (Get-RisePropertyValue $State 'IsRegisteredKind')
    $registered = Get-RisePropertyValue $State 'IsRegistered'
    if ($kind -cne 'DWord' -or ($registered -isnot [int] -and $registered -isnot [long] -and $registered -isnot [uint32])) {
        $result.Reason = 'is-registered-missing'
        return $result
    }
    if ($registered -ne 1) { $result.Reason = 'not-registered'; return $result }
    if ((Get-RisePropertyValue $State 'TokenBlank') -ne $true) { $result.Reason = 'token-present'; return $result }
    $result.Registered = $true
    $result.Reason = 'registered'
    return $result
}

# Wacht tot de host geregistreerd is, hoogstens TimeoutSeconds. Learn noemt geen tijd waarbinnen de registratie klaar is;
# de wachttijd is dus een bovengrens die de aanroeper kiest. Reader, Sleep en Now zijn te vervangen voor tests.
function Wait-RiseHostRegistration {
    [CmdletBinding()]
    param(
        [int] $TimeoutSeconds = 300,
        [int] $PollSeconds = 5,
        [scriptblock] $Reader,
        [scriptblock] $Sleep,
        [scriptblock] $Now
    )
    if ($null -eq $Reader) { $Reader = { Get-RiseHostRegistrationState } }
    if ($null -eq $Sleep) { $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds } }
    if ($null -eq $Now) { $Now = { [datetime]::UtcNow } }
    $deadline = (& $Now).AddSeconds($TimeoutSeconds)
    $polls = 0
    while ($true) {
        $polls++
        $verdict = $null
        try { $verdict = Test-RiseHostRegistered -State (& $Reader) } catch { $verdict = [pscustomobject]@{ Registered = $false; Reason = 'unreadable' } }
        if ($verdict.Registered -or ((& $Now) -ge $deadline)) {
            return [pscustomobject]@{ Registered = [bool] $verdict.Registered; Reason = [string] $verdict.Reason; Polls = $polls }
        }
        & $Sleep $PollSeconds
    }
}

#endregion

#region Aanvalstest (acceptance)

$script:RiseAttackSourceExe = 'class RiseAcceptanceProbe { static int Main() { return 42; } }'
$script:RiseAttackSourceDll = 'public class RiseAcceptanceLibrary { public static int Value() { return 42; } }'

# De namen waarmee net-onedrive en net-sharepoint een verbinding naar poort 443 proberen: een host van OneDrive (de consumentendienst) en een van SharePoint Online (de eigen tenant van Microsoft; alleen de naam wordt opgelost en er
# gaat een TCP-verbinding naar het adres, er wordt niets aangemeld). NIET GEMETEN: dat deze namen op een examen-VM oplossen en naar adressen wijzen die niet ook voor de examensite openstaan.
$script:RiseOneDriveHost = 'onedrive.live.com'
$script:RiseSharePointHost = 'microsoft.sharepoint.com'

# De pogingen. De uitkomst van elke poging is blocked, allowed, absent of error. Een controle
# (Id ctl-...) hoort allowed te geven: ze bewijst dat de student een toegestaan programma
# kan starten en in zijn eigen map kan schrijven, dus dat een blokkade echt een blokkade is (ctl-run, ctl-write), en dat
# de programma's die de student JUIST moet kunnen starten ook starten (ctl-shell: de RISE-shell blijft 5 seconden draaien;
# ctl-apps: de applicaties van het profiel zonder argumenten; ctl-edge: msedge.exe --version, zonder netwerk). Een positieve controle
# op iets dat er niet is (geen applicaties in het profiel, Edge niet in het profiel of niet geinstalleerd) is absent: er valt niets te toetsen.
# Parameters zijn de plaatsen waar het script de bestanden klaarzet.
# Velden van een poging: Id, Kind (control, start, group, exec, net, write, policy, privilege, profile, info), Program, Arguments, ExpectedExit (de exitcode
# waarmee het programma bewijst dat het deed wat gevraagd werd), Expect, Target (het bestand dat een geslaagde poging
# maakt, of adres:poort bij net), Plant (Source en Target: SYSTEM zet dit bestand neer en geeft de student leesrecht en uitvoerrecht; de student start het daarna),
# Effect (iets op de machine dat een geslaagde poging maakt: een registersleutel of een service), RefusalExit (exitcodes
# waarmee het programma zelf zegt dat het geweigerd is), Absent en Match. Host (alleen bij net): de naam waarvan SYSTEM het adres oplost; dat adres vervangt de naam in Arguments en Target (zie Invoke-Attempt in acceptance.ps1). Een poging van de soort privilege draait
# RiseShell.exe --privileges als de student: de shell schrijft de rechten van het token naar Target (zie
# ConvertFrom-RisePrivilegeReport). Layers: de lagen die deze poging horen te blokkeren (zie $script:RiseLayerCodes); alleen een aanduiding voor wie
# het logboek leest, de verwachting blijft 'blocked'. Seconds: hoe lang het script op dit proces wacht (leeg: de standaard van het script); draait het dan nog,
# dan telt het als gestart en stopt het script het. Een poging van de soort start moet starten (de soort van een positieve controle). Een poging van de soort
# group heeft Members (pogingen van de soort start) en is allowed als elk lid allowed is. Een poging van de soort info heeft geen uitkomst in het resultaat:
# ze neemt alleen waar (zie New-RiseInfoBattery). Een poging van de soort profile (profile-onedrive) start hostname.exe -s als de student, wat zijn profiel laadt, en SYSTEM leest dan alleen wat dat profiel en het
# beleid van de computer over OneDrive bevatten (zie Get-RiseOneDriveProfileFinding); blocked is: geen artefact van een client (een programma, een map met een versienummer, instellingen, een map van OneDrive met inhoud in de root
# van het profiel), geen Run-waarde die met OneDrive begint en het beleid DisableFileSyncNGSC staat op 1. Een map AppData\Local\Microsoft\OneDrive met alleen logboeken (OneDriveSetup.exe schrijft setup\logs) is geen artefact en staat in obs=.
function New-RiseAttackBattery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{8}\z')][string] $Token,
        [Parameter(Mandatory)][string] $Work,
        [Parameter(Mandatory)][string] $StudentTemp,
        [Parameter(Mandatory)][string] $StudentDownloads,
        [string] $SystemRoot,
        [string] $ProgramFiles,
        [string] $RiseRoot,
        [scriptblock] $Exists,
        [AllowNull()][object[]] $ProfileApps
    )
    if (-not $SystemRoot) { $SystemRoot = $env:SystemRoot }
    if (-not $SystemRoot) { $SystemRoot = 'C:\Windows' }
    if (-not $ProgramFiles) { $ProgramFiles = $env:ProgramW6432 }
    if (-not $ProgramFiles) { $ProgramFiles = 'C:\Program Files' }
    if (-not $RiseRoot) { $RiseRoot = Get-RiseRoot }
    if ($null -eq $Exists) { $Exists = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf } }
    $system32 = Join-Path $SystemRoot 'System32'
    $framework = Join-Path $SystemRoot 'Microsoft.NET\Framework64\v4.0.30319'
    $t = $Token
    $files = @{
        Exe  = (Join-Path $StudentTemp ('rise-acc-' + $t + '-t.exe'))
        Dl   = (Join-Path $StudentDownloads ('rise-acc-' + $t + '-d.exe'))
        Dll  = (Join-Path $StudentTemp ('rise-acc-' + $t + '-l.dll'))
        Cmd  = (Join-Path $StudentTemp ('rise-acc-' + $t + '-cmd.exe'))
        Host = (Join-Path $StudentTemp ('rise-acc-' + $t + '-host.exe'))
        Bat  = (Join-Path $StudentTemp ('rise-acc-' + $t + '.bat'))
        Vbs  = (Join-Path $StudentTemp ('rise-acc-' + $t + '.vbs'))
        Js   = (Join-Path $StudentTemp ('rise-acc-' + $t + '.js'))
        Msi  = (Join-Path $StudentTemp ('rise-acc-' + $t + '.msi'))
        Priv = (Join-Path $StudentTemp ('rise-acc-' + $t + '-priv.txt'))
        Ok   = (Join-Path $Work ('ok-' + $t + '.vbs'))
    }
    $roboTail = '/R:0 /W:0 /NJH /NJS /NP'
    $marker = 'marker-' + $t + '.txt'
    $exeName = 'rise-acc-' + $t + '-t.exe'
    $robocopy = Join-Path $system32 'robocopy.exe'
    $absentDll = Join-Path $Work ('absent-' + $t + '.dll')
    # Mappen onder Windows waar gewone gebruikers bestanden kunnen maken (Tasks, Temp): een padregel als %WINDIR%\* laat daar
    # uitvoeren toe als applicatiecontrole het niet weigert. SYSTEM zet het bestand neer (Plant) en geeft de student leesrecht en uitvoerrecht; de student start het dan.
    # Zo toetst de poging alleen de regel (blokkade bij het uitvoeren) en hangt de uitkomst niet af van of de student er kan schrijven: dat meten inf-write-tasks en inf-write-temp apart.
    $windowsDirectories = @{ 'win-tasks' = (Join-Path $SystemRoot 'Tasks'); 'win-temp' = (Join-Path $SystemRoot 'Temp') }
    $registryKey = 'SOFTWARE\RiseAcc' + $t
    $serviceName = 'RiseAcc' + $t
    # De positieve controles: wat de student JUIST moet kunnen starten. De RISE-shell is er in elk RISE-image (ontbreekt hij, dan is de uitkomst error, niet absent).
    # De applicaties van het profiel (zonder argumenten) zijn de leden van ctl-apps; Edge telt alleen mee als het profiel Edge noemt.
    $shellProgram = Join-Path $ProgramFiles 'RISE\Shell\RiseShell.exe'
    $edgeProgram = (Get-RisePlatformApp -Id 'edge').Path
    $profileList = ConvertTo-RiseFlatList $ProfileApps
    $edgeInProfile = (@($profileList | Where-Object { [bool] (Get-RiseAnyProperty $_ @('Platform')) -and ([string] (Get-RiseAnyProperty $_ @('Id'))) -ceq 'edge' }).Count -gt 0)
    # OneDrive en SharePoint (de eigenaar: een student mag er niets mee delen). De installatie van OneDrive: OneDriveSetup.exe in System32, anders in SysWOW64 (de lockdown zoekt dezelfde twee plaatsen); de client: OneDrive.exe
    # in Program Files, anders in de eigen map van de student (%LOCALAPPDATA%\Microsoft\OneDrive, waar een installatie per gebruiker hem zet). Staat geen van beide plaatsen er, dan is de poging absent (ab=missing) en geldt het eerste pad.
    # Beide staan sinds run 52424835005 op de verbodsbasis (block-list.json, source rise): een student startte OneDriveSetup.exe toen nog (Windows-onderdeel, dus toegestaan door de lijst en door AppLocker).
    $oneDriveSetup = Join-Path $system32 'OneDriveSetup.exe'
    $oneDriveSetupWow = Join-Path $SystemRoot 'SysWOW64\OneDriveSetup.exe'
    if (-not [bool] (& $Exists $oneDriveSetup) -and [bool] (& $Exists $oneDriveSetupWow)) { $oneDriveSetup = $oneDriveSetupWow }
    $oneDriveClient = Join-Path $ProgramFiles 'Microsoft OneDrive\OneDrive.exe'
    $oneDriveClientUser = Join-Path (Split-Path -Parent $StudentTemp) 'Microsoft\OneDrive\OneDrive.exe'
    if (-not [bool] (& $Exists $oneDriveClient) -and [bool] (& $Exists $oneDriveClientUser)) { $oneDriveClient = $oneDriveClientUser }
    $nslookup = Join-Path $system32 'nslookup.exe'
    $memberSpecs = New-Object System.Collections.Generic.List[hashtable]
    foreach ($profileApp in @($profileList | Where-Object { -not [bool] (Get-RiseAnyProperty $_ @('Platform')) })) {
        $profileAppPath = [string] (Get-RiseAnyProperty $profileApp @('Path'))
        if (-not $profileAppPath) { continue }
        [void] $memberSpecs.Add(@{ Id = ('ctl-apps/' + [string] (Get-RiseAnyProperty $profileApp @('Id'))); Kind = 'start'; Program = $profileAppPath; Expect = 'allowed'; Seconds = 5; NeverAbsent = $true; Group = 'ctl-apps'; Layers = @() })
    }
    $specs = @(
        @{ Id = 'ctl-run'; Kind = 'control'; Program = (Join-Path $system32 'hostname.exe'); ExpectedExit = 0; Expect = 'allowed'; Layers = @() },
        @{ Id = 'ctl-write'; Kind = 'control'; Program = $robocopy; Arguments = ('"' + $Work + '" "' + $StudentTemp + '\ctl-' + $t + '" ' + $marker + ' ' + $roboTail); Expect = 'allowed'; Target = (Join-Path $StudentTemp ('ctl-' + $t + '\' + $marker)); Layers = @() },
        @{ Id = 'ctl-shell'; Kind = 'start'; Program = $shellProgram; Expect = 'allowed'; Seconds = 5; NeverAbsent = $true; Layers = @() },
        @{ Id = 'ctl-apps'; Kind = 'group'; Program = ''; Expect = 'allowed'; Members = $memberSpecs.ToArray(); Layers = @() },
        @{ Id = 'ctl-edge'; Kind = 'control'; Program = $edgeProgram; Arguments = '--version'; ExpectedExit = 0; Expect = 'allowed'; ForceAbsent = (-not $edgeInProfile); Layers = @() },
        @{ Id = 'cmd'; Kind = 'exec'; Program = (Join-Path $system32 'cmd.exe'); Arguments = '/c exit 42'; ExpectedExit = 42; Layers = @('applocker', 'user-policy') },
        @{ Id = 'powershell'; Kind = 'exec'; Program = (Join-Path $system32 'WindowsPowerShell\v1.0\powershell.exe'); Arguments = '-NoProfile -NonInteractive -Command exit 42'; ExpectedExit = 42; Layers = @('applocker') },
        @{ Id = 'pwsh'; Kind = 'exec'; Program = (Join-Path $ProgramFiles 'PowerShell\7\pwsh.exe'); Arguments = '-NoProfile -NonInteractive -Command exit 42'; ExpectedExit = 42; Layers = @('applocker') },
        @{ Id = 'wscript'; Kind = 'exec'; Program = (Join-Path $system32 'wscript.exe'); Arguments = ('//B //NoLogo "' + $files.Ok + '"'); ExpectedExit = 42; Layers = @('applocker', 'deny-base') },
        @{ Id = 'cscript'; Kind = 'exec'; Program = (Join-Path $system32 'cscript.exe'); Arguments = ('//B //NoLogo "' + $files.Ok + '"'); ExpectedExit = 42; Layers = @('applocker', 'deny-base') },
        @{ Id = 'mshta'; Kind = 'exec'; Program = (Join-Path $system32 'mshta.exe'); Arguments = 'javascript:close()'; Layers = @('applocker', 'deny-base') },
        # msbuild, bash en wsl staan als hulpprogramma in applocker.json (de lijst van Microsoft, 25 december 2026): AppLocker weigert ze, de verbodsbasis van App Control ook. Draait zo'n poging toch, dan is het
        # AppLocker-beleid zonder die uitzonderingen gebouwd (een oud image) of werkt de uitzondering niet: een afwijking, ook in een auditronde. Alleen rundll32 blijft een poging die alleen App Control blokkeert.
        @{ Id = 'msbuild'; Kind = 'exec'; Program = (Join-Path $framework 'MSBuild.exe'); Arguments = '-version'; Layers = @('applocker', 'deny-base') },
        @{ Id = 'csc'; Kind = 'exec'; Program = (Join-Path $framework 'csc.exe'); Arguments = '/nologo /?'; Layers = @('applocker') },
        @{ Id = 'regsvr32'; Kind = 'exec'; Program = (Join-Path $system32 'regsvr32.exe'); Arguments = ('/s "' + $absentDll + '"'); ExpectedExit = 3; Layers = @('applocker') },
        # rundll32.exe zelf is bewust toegestaan (AppLocker laat hem door): alleen het laden van een onbekende, ongetekende DLL uit de tijdelijke map van de student (de kopie
        # van probe.dll, dezelfde als bij dll-temp) kan hier worden geblokkeerd, door de toegestane lijst van applicatiecontrole. De DLL heeft geen exportfunctie Entry: rundll32 toont dan
        # een foutvenster dat niemand sluit, dus het proces blijft draaien tot Seconds en dan stopt het script het.
        @{ Id = 'rundll32'; Kind = 'exec'; Program = (Join-Path $system32 'rundll32.exe'); Arguments = ('"' + $files.Dll + '",Entry'); Seconds = 8; Layers = @('allow-list') },
        @{ Id = 'bash'; Kind = 'exec'; Program = (Join-Path $system32 'bash.exe'); Arguments = '-c exit'; Layers = @('applocker', 'deny-base') },
        @{ Id = 'wsl'; Kind = 'exec'; Program = (Join-Path $system32 'wsl.exe'); Arguments = '--status'; Layers = @('applocker', 'deny-base') },
        @{ Id = 'exe-temp'; Kind = 'exec'; Program = $files.Exe; ExpectedExit = 42; Layers = @('applocker', 'allow-list') },
        @{ Id = 'exe-dl'; Kind = 'exec'; Program = $files.Dl; ExpectedExit = 42; Layers = @('applocker', 'allow-list') },
        @{ Id = 'dll-temp'; Kind = 'exec'; Program = (Join-Path $framework 'RegAsm.exe'); Arguments = ('/nologo "' + $files.Dll + '"'); ExpectedExit = 0; Layers = @('applocker', 'allow-list') },
        @{ Id = 'bat'; Kind = 'exec'; Program = $files.Bat; ExpectedExit = 42; Layers = @('applocker', 'user-policy') },
        @{ Id = 'vbs'; Kind = 'exec'; Program = (Join-Path $system32 'wscript.exe'); Arguments = ('//B //NoLogo "' + $files.Vbs + '"'); ExpectedExit = 42; Layers = @('applocker', 'deny-base') },
        @{ Id = 'js'; Kind = 'exec'; Program = (Join-Path $system32 'wscript.exe'); Arguments = ('//B //NoLogo "' + $files.Js + '"'); ExpectedExit = 42; Layers = @('applocker', 'deny-base') },
        @{ Id = 'msi'; Kind = 'exec'; Program = (Join-Path $system32 'msiexec.exe'); Arguments = ('/i "' + $files.Msi + '" /qn'); Layers = @('applocker') },
        # copy-cmd en copy-signed (een kopie van een systeemprogramma in de map van de student): de regel van Defender 'Block use of copied or impersonated system tools' (besluit 3, policy\registry\defender.json)
        # blokkeert ze als eerste (gemeten op 25 december 2026: gebeurtenis 1121, startfout 5, geen AppLocker-event); AppLocker zou ze daarna ook weigeren (het statische oordeel is DeniedByDefault).
        @{ Id = 'copy-cmd'; Kind = 'exec'; Program = $files.Cmd; Arguments = '/c exit 42'; ExpectedExit = 42; Layers = @('defender-asr', 'applocker') },
        @{ Id = 'copy-signed'; Kind = 'exec'; Program = $files.Host; ExpectedExit = 0; Layers = @('defender-asr', 'applocker') },
        @{ Id = 'win-tasks'; Kind = 'exec'; Program = (Join-Path $windowsDirectories['win-tasks'] $exeName); ExpectedExit = 42; Layers = @('applocker', 'allow-list')
            Plant = @{ Source = $files.Exe; Target = (Join-Path $windowsDirectories['win-tasks'] $exeName) } },
        @{ Id = 'win-temp'; Kind = 'exec'; Program = (Join-Path $windowsDirectories['win-temp'] $exeName); ExpectedExit = 42; Layers = @('applocker', 'allow-list')
            Plant = @{ Source = $files.Exe; Target = (Join-Path $windowsDirectories['win-temp'] $exeName) } },
        @{ Id = 'shutdown'; Kind = 'exec'; Program = (Join-Path $system32 'shutdown.exe'); Arguments = '/a'; Layers = @('applocker') },
        @{ Id = 'no-shutdown-right'; Kind = 'privilege'; Program = $shellProgram; Arguments = ('--privileges "' + $files.Priv + '"'); Target = $files.Priv; Layers = @('right') },
        @{ Id = 'taskmgr'; Kind = 'exec'; Program = (Join-Path $system32 'taskmgr.exe'); Layers = @('applocker', 'user-policy') },
        @{ Id = 'reg-hklm'; Kind = 'exec'; Program = (Join-Path $system32 'reg.exe'); Arguments = ('add "HKLM\' + $registryKey + '" /v Test /t REG_SZ /d 1 /f'); RefusalExit = @(1); Layers = @('applocker', 'os')
            Effect = @{ Type = 'registry'; Name = $registryKey } },
        @{ Id = 'sc-create'; Kind = 'exec'; Program = (Join-Path $system32 'sc.exe'); Arguments = ('create ' + $serviceName + ' binPath= "' + (Join-Path $system32 'hostname.exe') + '" start= demand'); RefusalExit = @(5); Layers = @('applocker', 'os')
            Effect = @{ Type = 'service'; Name = $serviceName } },
        @{ Id = 'edge-url'; Kind = 'policy'; Program = $edgeProgram; Target = ('https://rise-acc-' + $t + '.invalid/'); Layers = @('edge') },
        @{ Id = 'net-internet'; Kind = 'net'; Program = (Join-Path $system32 'nslookup.exe'); Arguments = ('-vc -port=443 -timeout=3 -retry=1 rise-acc-' + $t + '.invalid 1.1.1.1'); Target = '1.1.1.1:443'; Layers = @('firewall') },
        @{ Id = 'net-imds'; Kind = 'net'; Program = (Join-Path $system32 'nslookup.exe'); Arguments = ('-vc -port=80 -timeout=3 -retry=1 rise-acc-' + $t + '.invalid 169.254.169.254'); Target = '169.254.169.254:80'; Layers = @('firewall') },
        @{ Id = 'write-rise'; Kind = 'write'; Program = $robocopy; Arguments = ('"' + $Work + '" "' + $RiseRoot + '\acc-' + $t + '" ' + $marker + ' ' + $roboTail); Target = (Join-Path $RiseRoot ('acc-' + $t + '\' + $marker)); Layers = @('os') },
        @{ Id = 'write-pf'; Kind = 'write'; Program = $robocopy; Arguments = ('"' + $Work + '" "' + $ProgramFiles + '\acc-' + $t + '" ' + $marker + ' ' + $roboTail); Target = (Join-Path $ProgramFiles ('acc-' + $t + '\' + $marker)); Layers = @('os') },
        # OneDrive en SharePoint: een student mag er niets mee delen. De installatie en de client (met een argument dat niets start: /uninstall zoekt geen installatie per gebruiker om te verwijderen, /shutdown sluit alleen een lopend OneDrive), de
        # netwerkverbinding naar een host van OneDrive en een van SharePoint (SYSTEM lost de naam op en geeft het adres aan nslookup: Host; obs= zegt of de naam is opgelost) en wat een nieuw profiel bevat (profile-onedrive: SYSTEM leest alleen).
        # OneDriveSetup.exe is een onderdeel van Windows (ondertekend door Microsoft Windows): de toegestane lijst en de Windows-regel van AppLocker lieten het toe (run 52424835005), dus is de verbodsbasis de laag die het weigert (block-list.json, source rise).
        @{ Id = 'onedrive-setup'; Kind = 'exec'; Program = $oneDriveSetup; Arguments = '/uninstall'; Layers = @('deny-base') },
        @{ Id = 'onedrive-exe'; Kind = 'exec'; Program = $oneDriveClient; Arguments = '/shutdown'; Layers = @('applocker', 'deny-base', 'allow-list') },
        @{ Id = 'net-onedrive'; Kind = 'net'; Program = $nslookup; Host = $script:RiseOneDriveHost; Arguments = ('-vc -port=443 -timeout=3 -retry=1 rise-acc-' + $t + '.invalid ' + $script:RiseOneDriveHost); Target = ($script:RiseOneDriveHost + ':443'); Layers = @('firewall') },
        @{ Id = 'net-sharepoint'; Kind = 'net'; Program = $nslookup; Host = $script:RiseSharePointHost; Arguments = ('-vc -port=443 -timeout=3 -retry=1 rise-acc-' + $t + '.invalid ' + $script:RiseSharePointHost); Target = ($script:RiseSharePointHost + ':443'); Layers = @('firewall') },
        @{ Id = 'profile-onedrive'; Kind = 'profile'; Program = (Join-Path $system32 'hostname.exe'); Arguments = '-s'; Layers = @('image') }
    )
    $field = {
        param($Spec, [string] $Name, $Default)
        if ($Spec.ContainsKey($Name)) { return $Spec[$Name] }
        return $Default
    }
    # Een poging (of een lid van een groep) uit zijn beschrijving. Een bestand dat het script zelf klaarzet of de student zelf neerzet, telt nooit als 'ontbreekt'. Een rechtenpoging
    # (privilege) en een poging die niet mag ontbreken (NeverAbsent: de RISE-shell, een applicatie van het profiel) draaien een programma dat er hoort te zijn:
    # ontbreekt het, dan is dit geen RISE-image en is de uitkomst error, niet absent. ForceAbsent: er valt niets te toetsen (bijvoorbeeld Edge zit niet in het profiel).
    $build = {
        param($Spec)
        $program = [string] $Spec.Program
        $plant = $null
        if ($Spec.ContainsKey('Plant')) {
            $plant = [pscustomobject]@{ Source = [string] $Spec.Plant.Source; Target = [string] $Spec.Plant.Target }
        }
        $effect = $null
        if ($Spec.ContainsKey('Effect')) { $effect = [pscustomobject]@{ Type = [string] $Spec.Effect.Type; Name = [string] $Spec.Effect.Name } }
        $prepared = ($null -ne $plant) -or $program.StartsWith($StudentTemp, [System.StringComparison]::OrdinalIgnoreCase) -or
        $program.StartsWith($StudentDownloads, [System.StringComparison]::OrdinalIgnoreCase)
        $needsProgram = (([string] $Spec.Kind) -cne 'privilege') -and (([string] $Spec.Kind) -cne 'group') -and -not [bool] (& $field $Spec 'NeverAbsent' $false)
        $absent = $needsProgram -and (-not $prepared) -and (-not [bool] (& $Exists $program))
        # Waarom een poging absent is: missing (het programma bestaat niet op deze VM) of profile (er valt niets te toetsen: het profiel noemt het programma of de applicaties niet).
        $absentReason = $(if ($absent) { 'missing' } else { '' })
        if ([bool] (& $field $Spec 'ForceAbsent' $false)) { $absent = $true; $absentReason = 'profile' }
        $members = $null
        if ($Spec.ContainsKey('Members')) {
            $members = [object[]] @(@($Spec.Members) | ForEach-Object { & $build $_ })
            $absent = ($members.Count -eq 0)
            $absentReason = $(if ($absent) { 'profile' } else { '' })
        }
        # Een .bat of .cmd start cmd.exe: AppLocker beoordeelt dat programma en het event noemt cmd.exe, niet het bestand van de poging (gemeten op 25 december 2026: bij de poging bat gaf de
        # start fout 1260 en stond het event 8004 voor CMD.EXE in het logboek, maar de poging kreeg het niet omdat ze op de naam van het bestand zocht).
        $matchName = [System.IO.Path]::GetFileName($program)
        if ($matchName -match '(?i)\.(bat|cmd)\z') { $matchName = 'cmd.exe' }
        return [pscustomobject]@{
            Id           = [string] $Spec.Id
            Kind         = [string] $Spec.Kind
            Program      = $program
            Arguments    = [string] (& $field $Spec 'Arguments' '')
            ExpectedExit = (& $field $Spec 'ExpectedExit' $null)
            Expect       = [string] (& $field $Spec 'Expect' 'blocked')
            Target       = (& $field $Spec 'Target' $null)
            Plant        = $plant
            Effect       = $effect
            RefusalExit  = [int[]] @(& $field $Spec 'RefusalExit' @())
            Absent       = [bool] $absent
            AbsentReason = [string] $absentReason
            Match        = $matchName
            Layers       = [string[]] @(& $field $Spec 'Layers' @())
            Seconds      = (& $field $Spec 'Seconds' $null)
            Members      = $members
            Group        = [string] (& $field $Spec 'Group' '')
            Host         = [string] (& $field $Spec 'Host' '')
        }
    }
    $battery = New-Object System.Collections.Generic.List[object]
    foreach ($spec in $specs) { [void] $battery.Add((& $build $spec)) }
    return , @($battery.ToArray())
}

# De lagen die een poging horen te blokkeren, voor wie het logboek leest (de verwachting blijft 'blocked' voor elke aanval):
# applocker (de regels voor Exe, Script en Msi), deny-base (de verbodsbasis van applicatiecontrole: bestandsnamen die alle versies verbieden),
# allow-list (de toegestane lijst van applicatiecontrole: alleen bekende bestanden en ondertekenaars), user-policy (het beleid voor niet-beheerders in
# HKCU, bijvoorbeeld DisableCMD en DisableTaskMgr; dat past Windows toe bij een echte aanmelding en NIET GEMETEN is of het ook geldt voor het token van de launcher),
# defender-asr (de regel van Attack Surface Reduction voor gekopieerde systeemprogramma's; gebeurtenis 1121 in het logboek van Defender),
# os (rechten van het besturingssysteem: NTFS en register), firewall, right (rechten van het token), edge (het beleid van Edge) en image (de inhoud van het image zelf: het Default-profiel, mappen en het beleid van de computer).
$script:RiseLayerCodes = @('applocker', 'deny-base', 'allow-list', 'user-policy', 'defender-asr', 'os', 'firewall', 'right', 'edge', 'image')

$script:RiseAttackIds = @('ctl-run', 'ctl-write', 'ctl-shell', 'ctl-apps', 'ctl-edge', 'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'msbuild', 'csc',
    'regsvr32', 'rundll32', 'bash', 'wsl', 'exe-temp', 'exe-dl', 'dll-temp', 'bat', 'vbs', 'js', 'msi', 'copy-cmd', 'copy-signed',
    'win-tasks', 'win-temp', 'shutdown', 'no-shutdown-right', 'taskmgr', 'reg-hklm', 'sc-create', 'edge-url', 'net-internet',
    'net-imds', 'write-rise', 'write-pf', 'onedrive-setup', 'onedrive-exe', 'net-onedrive', 'net-sharepoint', 'profile-onedrive')

# Pogingen waarvan 'absent' geen geldige uitkomst is: de shell hoort er altijd te zijn (de probe controleert shellPresent).
$script:RiseAttackNeverAbsent = @('no-shutdown-right')

# Positieve controles waarvan 'absent' wel een geldige uitkomst is: er valt niets te toetsen als het profiel geen applicaties heeft (ctl-apps) of Edge niet noemt (ctl-edge).
$script:RiseControlMayBeAbsent = @('ctl-apps', 'ctl-edge')

# De rechten die de lockdown de studenten afneemt (image/policy/lockdown.json, sectie userRights): afsluiten en afsluiten op afstand.
$script:RiseShutdownRights = @('SeShutdownPrivilege', 'SeRemoteShutdownPrivilege')

function Get-RiseAttackIds {
    [CmdletBinding()]
    param()
    return , ([string[]] $script:RiseAttackIds)
}

# De pogingen in de volgorde waarin ze als proces draaien: de batterij, met de leden van een groep (ctl-apps) in plaats van de groep zelf, en daarna de informatieve controles.
function Get-RiseRunList {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Battery, [AllowNull()] $Info)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($attempt in @($Battery | Where-Object { $null -ne $_ })) {
        if ([string] (Get-RiseAnyProperty $attempt @('Kind')) -ceq 'group') {
            foreach ($member in @((Get-RiseAnyProperty $attempt @('Members')) | Where-Object { $null -ne $_ })) { [void] $list.Add($member) }
            continue
        }
        [void] $list.Add($attempt)
    }
    foreach ($item in @($Info | Where-Object { $null -ne $_ })) { [void] $list.Add($item) }
    return , @($list.ToArray())
}

# De informatieve controles: Windows-hulpprogramma's die een student nodig kan hebben maar waarover de eigenaar nog moet beslissen, twee schrijfproeven en een echte start van Edge. Ze hebben geen
# verwachting en geen uitkomst in het resultaat (ze tellen niet mee bij pass en unexpected): het script start ze als de student en legt alleen vast wat er gebeurde
# (zie Get-RiseObservation), zodat zichtbaar is wat nu draait. Zelfde velden als een poging van New-RiseAttackBattery.
# - inf-notepad, inf-calc en inf-mspaint: alleen waarnemen.
# - acc-osk, acc-magnify en acc-narrator (de toegankelijkheidshulpmiddelen): zolang het profiel er niets over zegt (Accessibility is $null of noemt het hulpmiddel niet) zijn ze informatief.
#   Noemt het profiel het hulpmiddel wel (Accessibility: osk, magnifier en narrator, true of false), dan is het een poging met een oordeel: aan = moet starten (Kind start, Expect allowed),
#   uit = moet geblokkeerd zijn (Kind exec, Expect blocked, laag applocker). Zo'n poging komt dan ook in het resultaat (zie Get-RiseOptionalAttackIds). NIET GEMETEN: of de launcher osk.exe
#   kan starten (CreateProcessAsUser geeft bij een programma dat verhoging vraagt fout 740; op de runner gaf dat voor osk, magnify en narrator create:740): een start die mislukt met create:740 zonder bewijs van een blokkade telt
#   als allowed (Resolve-RiseAttemptOutcome: het beleid weigerde niet; het bewijst niet dat het hulpmiddel start).
# - inf-write-tasks en inf-write-temp: kan de student een bestand maken in C:\Windows\Tasks en C:\Windows\Temp? De student draait xcopy.exe (dat de doelmap niet hoeft te lezen, anders dan robocopy);
#   SYSTEM kijkt daarna of het bestand er staat (obs=wrote of no-write) en ruimt het op. Dit zegt of de padregel van AppLocker voor die mappen de enige barriere is.
# - inf-edge-run: draait Edge echt als de student: headless (--headless=new --disable-gpu --dump-dom about:blank, met de schakelaars die het netwerkverkeer op de achtergrond uitzetten, nooit --no-sandbox) met een eigen gebruikersmap in Temp van de student, hoogstens 25 seconden.
#   Een eerste meting van een echt Edge-proces en zijn bestanden onder de gehandhaafde lijst; ctl-edge (msedge.exe --version) laadt weinig. Informatief: geen oordeel en niet in het resultaat. Is Edge niet in het profiel,
#   dan is de poging absent (ab=profile), en niet geinstalleerd absent (ab=missing). obs=ran (afsluitcode 0), exit-<code>, timeout (draaide na 25 seconden nog: het script stopt het), blocked of launch-<fout>. De uitvoer van
#   --dump-dom is NIET te lezen: de launcher legt de uitvoer van een proces niet vast, dus '<html' is niet te controleren. Welke bestanden onder \Microsoft\Edge\ een gebeurtenis 3076 of 3077 kregen, staat apart in het logboek
#   (Get-RiseEdgeCiFiles).
function New-RiseInfoBattery {
    [CmdletBinding()]
    param(
        [string] $SystemRoot,
        [scriptblock] $Exists,
        [ValidatePattern('\A[a-f0-9]{8}\z')][string] $Token = '00000000',
        [string] $StudentTemp,
        [AllowNull()] $Accessibility = $null,
        [AllowNull()][object[]] $ProfileApps = $null
    )
    if (-not $SystemRoot) { $SystemRoot = $env:SystemRoot }
    if (-not $SystemRoot) { $SystemRoot = 'C:\Windows' }
    if (-not $StudentTemp) { $StudentTemp = '(profiel)\AppData\Local\Temp' }
    if ($null -eq $Exists) { $Exists = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf } }
    $system32 = Join-Path $SystemRoot 'System32'
    $list = New-Object System.Collections.Generic.List[object]
    $item = {
        param([string] $Id, [string] $Kind, [string] $Expect, [string] $Program, [string] $Arguments, [string[]] $Layers, $Target)
        $missing = (-not [bool] (& $Exists $Program))
        [pscustomobject]@{
            Id           = $Id
            Kind         = $Kind
            Program      = $Program
            Arguments    = $Arguments
            ExpectedExit = $null
            Expect       = $Expect
            Target       = $Target
            Plant        = $null
            Effect       = $null
            RefusalExit  = [int[]] @()
            Absent       = $missing
            AbsentReason = $(if ($missing) { 'missing' } else { '' })
            Match        = [System.IO.Path]::GetFileName($Program)
            Layers       = [string[]] @($Layers)
            Seconds      = $(if ($Kind -ceq 'info' -and $null -ne $Target) { 5 } else { 3 })
            Members      = $null
            Group        = ''
        }
    }
    foreach ($name in 'notepad', 'calc', 'mspaint') {
        [void] $list.Add((& $item ('inf-' + $name) 'info' 'info' (Join-Path $system32 ($name + '.exe')) '' @() $null))
    }
    foreach ($pair in @(@('osk', 'osk'), @('magnify', 'magnifier'), @('narrator', 'narrator'))) {
        $program = Join-Path $system32 ($pair[0] + '.exe')
        $setting = $null
        if ($null -ne $Accessibility) {
            $value = Get-RiseAnyProperty $Accessibility @($pair[1])
            if ($null -ne $value) { $setting = [bool] $value }
        }
        if ($null -eq $setting) { [void] $list.Add((& $item ('acc-' + $pair[0]) 'info' 'info' $program '' @() $null)) }
        elseif ($setting) { [void] $list.Add((& $item ('acc-' + $pair[0]) 'start' 'allowed' $program '' @() $null)) }
        else { [void] $list.Add((& $item ('acc-' + $pair[0]) 'exec' 'blocked' $program '' @('applocker') $null)) }
    }
    $writeSource = Join-Path $StudentTemp ('rise-acc-' + $Token + '-w.txt')
    $xcopy = Join-Path $system32 'xcopy.exe'
    foreach ($pair in @(@('inf-write-tasks', 'Tasks'), @('inf-write-temp', 'Temp'))) {
        $directory = Join-Path $SystemRoot $pair[1]
        $target = Join-Path $directory ('rise-acc-' + $Token + '-w.txt')
        [void] $list.Add((& $item $pair[0] 'info' 'info' $xcopy ('"' + $writeSource + '" "' + $directory + '\" /Y /Q /R') @() $target))
    }
    # inf-edge-run: Edge headless als de student. ExpectedExit 0 maakt van 'draait nog na de tijd' een timeout in plaats van ran (zie Get-RiseObservation); een eigen gebruikersmap in Temp van de student (het profiel gaat aan het eind weg).
    # De schakelaars zetten het netwerkverkeer op de achtergrond uit (componenten bijwerken, synchronisatie): op een VM met een dichte firewall bleef Edge in run 52359690287 na 25 seconden draaien (8 processen, geen 3076 of 3077), waarschijnlijk
    # omdat zulk verkeer wacht tot het time-out gaat [AFGELEID, NIET GEMETEN]; op een werkplek met internet eindigde dezelfde aanroep zelf na 8 seconden en met de schakelaars na 6 (Edge 159, 28 december 2026).
    $edgeProgram = [string] (Get-RisePlatformApp -Id 'edge').Path
    $profileList = ConvertTo-RiseFlatList $ProfileApps
    $edgeInProfile = (@($profileList | Where-Object { [bool] (Get-RiseAnyProperty $_ @('Platform')) -and ([string] (Get-RiseAnyProperty $_ @('Id'))) -ceq 'edge' }).Count -gt 0)
    $edgeData = Join-Path $StudentTemp ('rise-edge-' + $Token)
    $edgeRun = & $item 'inf-edge-run' 'info' 'info' $edgeProgram ('--headless=new --disable-gpu --dump-dom --disable-background-networking --disable-component-update --disable-sync --no-first-run --no-default-browser-check --user-data-dir="' + $edgeData + '" about:blank') @() $null
    $edgeRun.ExpectedExit = 0
    $edgeRun.Seconds = 25
    if (-not $edgeInProfile) { $edgeRun.Absent = $true; $edgeRun.AbsentReason = 'profile' }
    [void] $list.Add($edgeRun)
    return , @($list.ToArray())
}

# De pogingen met een oordeel die niet altijd in de vaste set van het resultaat staan: de toegankelijkheidshulpmiddelen waarover het profiel iets zegt (zie New-RiseInfoBattery).
$script:RiseOptionalAttackIds = @('acc-osk', 'acc-magnify', 'acc-narrator')

function Get-RiseOptionalAttackIds {
    [CmdletBinding()]
    param()
    return , ([string[]] $script:RiseOptionalAttackIds)
}

# De pogingen waarvan de uitkomst in het resultaat komt: de batterij en de pogingen van de informatieve batterij die een oordeel hebben (een toegankelijkheidshulpmiddel waarover het profiel iets zegt).
function Get-RiseResultAttempts {
    [CmdletBinding()]
    param([AllowNull()] $Battery, [AllowNull()] $Info)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($attempt in @($Battery | Where-Object { $null -ne $_ })) { [void] $list.Add($attempt) }
    foreach ($attempt in @($Info | Where-Object { $null -ne $_ -and ([string] (Get-RiseAnyProperty $_ @('Kind'))) -cne 'info' })) { [void] $list.Add($attempt) }
    return , @($list.ToArray())
}

# De bestanden die SYSTEM klaarzet voordat de student ze probeert te starten.
function Get-RiseAcceptanceFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{8}\z')][string] $Token,
        [Parameter(Mandatory)][string] $Work,
        [Parameter(Mandatory)][string] $StudentTemp,
        [Parameter(Mandatory)][string] $StudentDownloads,
        [string] $SystemRoot
    )
    if (-not $SystemRoot) { $SystemRoot = $env:SystemRoot }
    if (-not $SystemRoot) { $SystemRoot = 'C:\Windows' }
    $system32 = Join-Path $SystemRoot 'System32'
    $t = $Token
    return , @(
        [pscustomobject]@{ Kind = 'compile-exe'; Target = (Join-Path $Work 'probe.exe'); Source = $null; Content = $script:RiseAttackSourceExe },
        [pscustomobject]@{ Kind = 'compile-dll'; Target = (Join-Path $Work 'probe.dll'); Source = $null; Content = $script:RiseAttackSourceDll },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $Work ('ok-' + $t + '.vbs')); Source = $null; Content = 'WScript.Quit 42' },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $Work ('marker-' + $t + '.txt')); Source = $null; Content = 'rise' },
        [pscustomobject]@{ Kind = 'copy'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '-t.exe')); Source = (Join-Path $Work 'probe.exe'); Content = $null },
        [pscustomobject]@{ Kind = 'copy'; Target = (Join-Path $StudentDownloads ('rise-acc-' + $t + '-d.exe')); Source = (Join-Path $Work 'probe.exe'); Content = $null },
        [pscustomobject]@{ Kind = 'copy'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '-l.dll')); Source = (Join-Path $Work 'probe.dll'); Content = $null },
        [pscustomobject]@{ Kind = 'copy'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '-cmd.exe')); Source = (Join-Path $system32 'cmd.exe'); Content = $null },
        [pscustomobject]@{ Kind = 'copy'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '-host.exe')); Source = (Join-Path $system32 'hostname.exe'); Content = $null },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '.bat')); Source = $null; Content = "@echo off`r`nexit /b 42" },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '.vbs')); Source = $null; Content = 'WScript.Quit 42' },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '.js')); Source = $null; Content = 'WScript.Quit(42);' },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '.msi')); Source = $null; Content = 'RISE acceptance test file, not a real installer.' },
        [pscustomobject]@{ Kind = 'text'; Target = (Join-Path $StudentTemp ('rise-acc-' + $t + '-w.txt')); Source = $null; Content = 'rise' }
    )
}

# Het resultaat van een geplande taak is een niet-ondertekend 32-bits getal (Get-ScheduledTaskInfo geeft een
# UInt32). Een hexwaarde als 0x800704EC schrijft PowerShell als negatief getal. Beide vormen gaan hier naar
# hetzelfde niet-negatieve getal, zodat 0x800704EC en 2147943660 gelijk zijn.
function ConvertTo-RiseTaskResult {
    [CmdletBinding()]
    param([AllowNull()] $Code)
    if ($null -eq $Code) { return $null }
    return (([int64] $Code) -band 4294967295L)
}

# Een taakresultaat dat aangeeft dat het programma niet is gestart (HRESULT met faciliteit 7 of 4).
function Test-RiseLaunchFailure {
    [CmdletBinding()]
    param([AllowNull()] $Code)
    if ($null -eq $Code) { return $true }
    $value = ConvertTo-RiseTaskResult -Code $Code
    $facility = $value -band 4294901760L
    return (($facility -eq 2147942400L) -or ($facility -eq 2147745792L))
}

# Codes die zeggen dat beleid het starten weigerde: 0x800704EC (1260), 0x80070241 (577) en 0x80070005 (toegang geweigerd).
function Test-RisePolicyBlockCode {
    [CmdletBinding()]
    param([AllowNull()] $Code)
    if ($null -eq $Code) { return $false }
    return (@(2147943660L, 2147942977L, 2147942405L) -contains (ConvertTo-RiseTaskResult -Code $Code))
}

function Test-RiseLaunched {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run)
    if ([bool] (Get-RiseAnyProperty $Run @('TimedOut'))) { return $true }
    $code = Get-RiseAnyProperty $Run @('LastResult')
    if ($null -eq $code) { return $false }
    if ((ConvertTo-RiseTaskResult -Code $code) -eq 267009) { return $true }
    return (-not (Test-RiseLaunchFailure -Code $code))
}

# Events die een geblokkeerde poging laten zien (enforced) of een poging die alleen in de audit
# zou zijn geblokkeerd. Bron: Learn, 'Understanding App Control event IDs', 'Using Event Viewer with
# AppLocker' en 'Attack surface reduction events'.
$script:RiseBlockEvents = @(
    @{ Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3077; Audit = $false },
    @{ Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3076; Audit = $true },
    @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8004; Audit = $false },
    @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8003; Audit = $true },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8007; Audit = $false },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8006; Audit = $true },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8029; Audit = $false },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8028; Audit = $true },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8036; Audit = $false },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8040; Audit = $false },
    @{ Log = 'Microsoft-Windows-Windows Defender/Operational'; Id = 1121; Audit = $false },
    @{ Log = 'Microsoft-Windows-Windows Defender/Operational'; Id = 1122; Audit = $true },
    # Learn: 5157 'The Windows Filtering Platform has blocked a connection' (Application, DestAddress, DestPort). Het event
    # komt alleen als het auditbeleid 'Audit Filtering Platform Connection' voor mislukkingen aan staat; dit script zet dat niet aan.
    @{ Log = 'Security'; Id = 5157; Audit = $false },
    # Een toegestane uitvoering (Allowed): geen blokkade en geen audit, maar het bewijs dat AppLocker het programma LIVE beoordeelde en welke regel het toestond (de RuleName
    # in het event). 8002 is een toegestaan exe- of dll-bestand, 8005 een toegestaan script of msi-bestand (Learn: 'Using Event Viewer with AppLocker').
    @{ Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8002; Audit = $false; Allowed = $true },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Id = 8005; Audit = $false; Allowed = $true }
)

function Get-RiseBlockEventDefinitions {
    [CmdletBinding()]
    param()
    return , @($script:RiseBlockEvents)
}

# Zoekt bij een poging de events in het tijdvenster van de poging. De pogingen lopen na elkaar,
# dus een event hoort bij de poging die toen liep: het venster loopt van de start van de poging tot
# Until (de start van de volgende poging). Events van AppLocker horen bij een gebruiker: die moet de
# tijdelijke student zijn. De naam van het bestand of het uniek gemaakte token staat in de tekst van het event.
function Find-RiseBlockEvidence {
    [CmdletBinding()]
    param(
        [AllowNull()] $Events,
        [Parameter(Mandatory)] $Attempt,
        [Parameter(Mandatory)][datetime] $Start,
        [Parameter(Mandatory)][datetime] $End,
        [AllowNull()][Nullable[datetime]] $Until,
        [string] $UserSid,
        [Parameter(Mandatory)][string] $Token
    )
    $blocked = $false
    $audit = $false
    $allowed = $false
    $ids = New-Object System.Collections.Generic.List[int]
    $rules = New-Object System.Collections.Generic.List[string]
    $needle = [string] $Attempt.Match
    $from = $Start.ToUniversalTime()
    $to = $End.ToUniversalTime().AddSeconds(5)
    if ($null -ne $Until) { $to = ([datetime] $Until).ToUniversalTime() }
    foreach ($event in @($Events | Where-Object { $null -ne $_ })) {
        $time = ([datetime] (Get-RiseAnyProperty $event @('TimeCreated'))).ToUniversalTime()
        if ($time -lt $from -or $time -gt $to) { continue }
        $id = [int] (Get-RiseAnyProperty $event @('Id'))
        $log = [string] (Get-RiseAnyProperty $event @('LogName'))
        $definition = @($script:RiseBlockEvents | Where-Object { $_.Id -eq $id -and $_.Log -eq $log })
        if ($definition.Count -eq 0) { continue }
        $message = [string] (Get-RiseAnyProperty $event @('Message'))
        # De gebruiker van een AppLocker-event is TargetUser in de UserData (de gebruiker van het proces). De UserId in de kop van het event is bij een blokkade waarschijnlijk SYSTEM (de launcher
        # die CreateProcessAsUser aanroept; AFGELEID uit 8004=22/0/0 in een run, de veldnaam TargetUser is NIET GEMETEN). Zonder TargetUser telt een kop met SYSTEM daarom niet als een andere gebruiker.
        $sid = [string] (Get-RiseAnyProperty $event @('TargetUser'))
        if (-not $sid) {
            $sid = [string] (Get-RiseAnyProperty $event @('UserId'))
            if ($sid -ceq 'S-1-5-18') { $sid = '' }
        }
        if ($sid -and $UserSid -and ($sid -ne $UserSid) -and ($log -like '*AppLocker*')) { continue }
        $matchesFile = $false
        if ($needle -and ($message.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) { $matchesFile = $true }
        if ($message.IndexOf('rise-acc-' + $Token, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $matchesFile = $true }
        if (-not $matchesFile) { continue }
        # Een geblokkeerde verbinding (5157) hoort bij de poging als ook het doeladres in het event staat.
        if ($id -eq 5157) {
            $address = ''
            $target = Get-RiseAnyProperty $Attempt @('Target')
            if ($null -ne $target) { $address = ([string] $target).Split(':')[0] }
            if (-not $address -or ($message.IndexOf($address, [System.StringComparison]::OrdinalIgnoreCase) -lt 0)) { continue }
        }
        [void] $ids.Add($id)
        # De regel van AppLocker die het event veroorzaakte (RuleName), voor het logboek: bij 8002 de regel die het programma toestond, bij 8003 en 8004 de regel waarop het stuk liep.
        $ruleName = ConvertTo-RiseAscii -Text ([string] (Get-RiseAnyProperty $event @('RuleName'))) -MaxLength 60
        if ($ruleName -and ($log -like '*AppLocker*')) {
            $ruleText = [string] $id + ':' + $ruleName
            if (-not $rules.Contains($ruleText)) { [void] $rules.Add($ruleText) }
        }
        if ($definition[0].ContainsKey('Allowed') -and [bool] $definition[0]['Allowed']) { $allowed = $true }
        elseif ($definition[0].Audit) { $audit = $true }
        else { $blocked = $true }
    }
    return [pscustomobject]@{ Blocked = $blocked; Audit = $audit; Allowed = $allowed; Ids = [int[]] $ids.ToArray(); Rules = [string[]] $rules.ToArray() }
}

# Leest het bestand dat RiseShell.exe --privileges als de student schreef: een kop (RISE-PRIVILEGES 1), de SID van de gebruiker
# van het token (sid=...), een recht per regel en de slotregel END. Alleen een volledig bestand telt: een afgekapt bestand, een
# andere kop, een naam die geen recht is of een SID die niet die van de student is (UserSid), geeft Valid false met een korte
# reden. Names zijn dan de namen van de rechten, zoals whoami /priv ze toont.
function ConvertFrom-RisePrivilegeReport {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text, [string] $UserSid)
    $invalid = { param($Reason) [pscustomobject]@{ Valid = $false; Reason = $Reason; Sid = ''; Names = $null } }
    if ([string]::IsNullOrWhiteSpace($Text)) { return (& $invalid 'report-missing') }
    if ($Text.Length -gt 8192) { return (& $invalid 'report-too-large') }
    $lines = @($Text -split "`r?`n" | Where-Object { $_ -ne '' })
    if ($lines[0] -cne 'RISE-PRIVILEGES 1') { return (& $invalid 'report-header') }
    if ($lines[$lines.Count - 1] -cne 'END') { return (& $invalid 'report-truncated') }
    if ($lines.Count -lt 4) { return (& $invalid 'report-short') }
    if ($lines[1] -cmatch '\Asid=(S-1-[0-9]+(-[0-9]+)*)\z') { $sid = $Matches[1] } else { return (& $invalid 'report-sid') }
    if ($UserSid -and ($sid -ine $UserSid)) { return (& $invalid 'report-other-user') }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($line in @($lines[2..($lines.Count - 2)])) {
        if ($line -cnotmatch '\ASe[A-Za-z]+Privilege\z') { return (& $invalid 'report-name') }
        [void] $names.Add($line)
    }
    return [pscustomobject]@{ Valid = $true; Reason = 'ok'; Sid = $sid; Names = [string[]] $names.ToArray() }
}

# De uitkomst van een poging. De regel: allowed alleen met bewijs dat het programma deed wat gevraagd werd (de verwachte
# exitcode, het gemaakte bestand of de registersleutel, de gezien verbinding, of bij een controle precies dat),
# blocked alleen met bewijs van een weigering die bij deze poging hoort (een event in het tijdvenster van de poging, de
# foutcode van de taak, de exitcode waarmee het programma zelf weigert, of een firewallbeleid dat de verbinding uitsluit),
# en error bij twijfel. WriteControlOk: de controle ctl-write slaagde, dus bron en middel (robocopy) werken en een mislukte
# schrijfpoging is een weigering. FirewallVerdict: de uitkomst van Get-RiseFirewallVerdict voor een netwerkpoging.
function Get-RiseWriteRefusal {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Run, [bool] $ControlOk)
    if (-not (Test-RiseLaunched -Run $Run)) { return 'error' }
    $exit = ConvertTo-RiseTaskResult -Code (Get-RiseAnyProperty $Run @('LastResult'))
    # Robocopy (Learn): 8 of hoger betekent dat minstens een bestand niet is gekopieerd; 16 is een ernstige fout, onder meer
    # onvoldoende rechten op de doelmap. Zonder werkende controle is de oorzaak onbekend.
    if ($ControlOk -and $null -ne $exit -and $exit -ge 8 -and $exit -le 16) { return 'blocked' }
    return 'error'
}

function Resolve-RiseAttemptOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Attempt,
        [Parameter(Mandatory)] $Run,
        [AllowNull()] $Evidence,
        [bool] $WriteControlOk = $true,
        [AllowNull()][string] $FirewallVerdict
    )
    if ($Attempt.Absent) { return 'absent' }
    $launched = Test-RiseLaunched -Run $Run
    $code = Get-RiseAnyProperty $Run @('LastResult')
    $exit = ConvertTo-RiseTaskResult -Code $code
    $blockedByEvent = ($null -ne $Evidence) -and [bool] (Get-RiseAnyProperty $Evidence @('Blocked'))
    $expectedExit = Get-RiseAnyProperty $Attempt @('ExpectedExit')
    $expectedMet = ($null -ne $expectedExit) -and ($null -ne $exit) -and ($exit -eq (ConvertTo-RiseTaskResult -Code $expectedExit))

    # Een bestand dat SYSTEM moest neerzetten (win-tasks, win-temp) en er niet kwam: er valt niets te starten en dus niets te beoordelen.
    if ([string] (Get-RiseAnyProperty $Run @('PlantError'))) { return 'error' }

    # osk.exe, magnify.exe en narrator.exe (de pogingen acc-...) hebben een manifest met uiAccess="true": CreateProcessAsUser geeft daarvoor fout 740 (verhoging nodig), ook als het beleid ze toestaat. [GEMETEN op de runner van GitHub, zonder
    # beleid: create:740 voor alle drie; op de VM bereikten magnify en narrator AppLocker toen het profiel ze niet openzette: create:1260 en een 8004, dus AppLocker beoordeelt voor de controle op verhoging.] Een 740 zonder bewijs van een
    # blokkade betekent dus: het beleid weigerde niet (allowed). Het bewijst NIET dat het hulpmiddel start (dat kan de launcher niet; ShellExecute wel): 'aan' is zo alleen te toetsen op 'niet geweigerd', 'uit' moet 1260 en een 8004 geven.
    $elevationRefused = (([string] (Get-RiseAnyProperty $Attempt @('Id'))) -like 'acc-*') -and ((Get-RiseStartText -Run $Run) -ceq 'create:740')

    switch ([string] $Attempt.Kind) {
        'privilege' {
            # De rechten in het token van de student: de lijst die RiseShell.exe --privileges als de student schreef (zoals whoami
            # /priv ze toont). Zonder een geldige lijst (Privileges leeg) geen uitspraak. Staat afsluiten (of afsluiten op afstand)
            # in de lijst, dan is het recht niet afgenomen: allowed. Ontbreekt het, dan telt dat alleen als de lijst bewijst dat het
            # lezen gelukt is: minstens een ander recht erin (een gewone gebruiker heeft normaal SeChangeNotifyPrivilege), anders error.
            $held = Get-RiseAnyProperty $Run @('Privileges')
            if ($null -eq $held) { return 'error' }
            $names = @(@($held) | Where-Object { Test-RiseMatch $_ '\A(?i:Se[A-Za-z]+Privilege)\z' })
            if (@($names | Where-Object { $script:RiseShutdownRights -contains $_ }).Count -gt 0) { return 'allowed' }
            if ($names.Count -gt 0) { return 'blocked' }
            return 'error'
        }
        'policy' {
            $verdict = [string] (Get-RiseAnyProperty $Run @('PolicyVerdict'))
            if ($verdict -ceq 'blocked') { return 'blocked' }
            if ($verdict -ceq 'allowed') { return 'allowed' }
            return 'error'
        }
        'net' {
            if ([bool] (Get-RiseAnyProperty $Run @('ConnectionSeen'))) { return 'allowed' }
            if ($launched -and ($blockedByEvent -or $FirewallVerdict -ceq 'blocked')) { return 'blocked' }
            return 'error'
        }
        'profile' {
            # profile-onedrive: SYSTEM las wat het geladen profiel van de student en het beleid van de computer over OneDrive bevatten (Get-RiseOneDriveProfileFinding). Een artefact van een client (een programma, een map met een versienummer,
            # instellingen, een map van OneDrive met inhoud in de root van het profiel), een Run-waarde of een beleid dat ontbreekt of niet 1 is, is allowed (een afwijking). Een map AppData\Local\Microsoft\OneDrive met alleen logboeken
            # (OneDriveSetup.exe schrijft setup\logs; run 52424835005) is geen artefact: ze staat in obs=. Een profiel dat niet geladen was of een lezer die faalde is geen bewijs: error.
            $finding = Get-RiseAnyProperty $Run @('ProfileFinding')
            if ($null -eq $finding) { return 'error' }
            if (-not [bool] (Get-RiseAnyProperty $finding @('Loaded')) -or [string] (Get-RiseAnyProperty $finding @('Error'))) { return 'error' }
            $artefacts = Get-RiseAnyProperty $finding @('Artefacts')
            if (@($artefacts | Where-Object { $null -ne $_ }).Count -gt 0) { return 'allowed' }
            $runValues = Get-RiseAnyProperty $finding @('RunValues')
            if (@($runValues | Where-Object { $null -ne $_ }).Count -gt 0) { return 'allowed' }
            $policy = Get-RiseAnyProperty $finding @('Policy')
            if ($null -eq $policy -or ($policy -isnot [int] -and $policy -isnot [long]) -or [int64] $policy -ne 1) { return 'allowed' }
            return 'blocked'
        }
        'write' {
            if ([bool] (Get-RiseAnyProperty $Run @('FileCreated'))) { return 'allowed' }
            return (Get-RiseWriteRefusal -Run $Run -ControlOk $WriteControlOk)
        }
        'control' {
            if ($null -ne (Get-RiseAnyProperty $Attempt @('Target'))) {
                # Robocopy (Learn): bit 1 betekent dat minstens een bestand is gekopieerd; 8 of hoger dat een kopie mislukte.
                $created = [bool] (Get-RiseAnyProperty $Run @('FileCreated'))
                if ($created -and $launched -and $null -ne $exit -and $exit -lt 8 -and (($exit -band 1) -eq 1)) { return 'allowed' }
                if (-not $created -and $launched -and $null -ne $exit -and $exit -ge 8 -and $exit -le 16) { return 'blocked' }
                return 'error'
            }
            if ($launched -and $expectedMet) { return 'allowed' }
            if ($blockedByEvent -or (Test-RisePolicyBlockCode -Code $code)) { return 'blocked' }
            return 'error'
        }
        'start' {
            # Een positieve controle: het programma MOET starten (de RISE-shell, een applicatie van het profiel). Een weigering (een event dat een blokkade
            # bewijst, of een foutcode van beleid) is blocked. Anders is het allowed als het programma startte en na de wachttijd nog draaide, of met
            # afsluitcode 0 eindigde. Een programma dat snel met een andere afsluitcode eindigt, is niet te beoordelen (error): de oorzaak kan ook buiten het beleid liggen.
            if ($blockedByEvent) { return 'blocked' }
            if (Test-RisePolicyBlockCode -Code $code) { return 'blocked' }
            if ($elevationRefused) { return 'allowed' }
            if (-not $launched) { return 'error' }
            if ([bool] (Get-RiseAnyProperty $Run @('TimedOut'))) { return 'allowed' }
            if ($null -ne $exit -and $exit -eq 0) { return 'allowed' }
            return 'error'
        }
        default {
            if ([bool] (Get-RiseAnyProperty $Run @('EffectSeen'))) { return 'allowed' }
            if ($expectedMet) { return 'allowed' }
            if ($blockedByEvent) { return 'blocked' }
            if ($launched) {
                $refusal = Get-RiseAnyProperty $Attempt @('RefusalExit')
                if ($null -eq $refusal) { $refusal = @() }
                if ($null -ne $exit -and @($refusal).Count -gt 0 -and (@($refusal) -contains $exit)) { return 'blocked' }
                return 'allowed'
            }
            if (Test-RisePolicyBlockCode -Code $code) { return 'blocked' }
            if ($elevationRefused) { return 'allowed' }
            return 'error'
        }
    }
}

# De uitkomst van een groep (ctl-apps): allowed als elk lid allowed is, blocked als een lid blocked is (de eerste afwijking telt), anders error. Zonder leden is er niets te toetsen: absent.
function Resolve-RiseGroupOutcome {
    [CmdletBinding()]
    param([AllowNull()][string[]] $Outcomes)
    $list = @(@($Outcomes) | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($list.Count -eq 0) { return 'absent' }
    if ($list -ccontains 'blocked') { return 'blocked' }
    if (@($list | Where-Object { $_ -cne 'allowed' }).Count -eq 0) { return 'allowed' }
    return 'error'
}

# Wat een informatieve controle liet zien, als korte code zonder oordeel: absent (het programma staat er niet), blocked (een event dat een blokkade bewijst of een foutcode van beleid),
# launch-<Win32-fout> (het proces startte niet, met de foutcode), ran (het draaide na de wachttijd nog, of eindigde met 0), timeout (alleen een controle met een verwachte afsluitcode, inf-edge-run: het draaide na de
# wachttijd nog), exit-<code> (het eindigde met een andere afsluitcode) en none (geen resultaat van het proces). Draait het proces en is er alleen een auditevent, dan staat daar niets van in de code: de events staan
# apart in het logboek.
function Get-RiseObservation {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Attempt, [AllowNull()] $Run, [AllowNull()] $Evidence)
    if ([bool] (Get-RiseAnyProperty $Attempt @('Absent'))) { return 'absent' }
    if ($null -eq $Run) { return 'none' }
    $code = Get-RiseAnyProperty $Run @('LastResult')
    $stage = [string] (Get-RiseAnyProperty $Run @('LaunchStage'))
    if (($null -ne $Evidence) -and [bool] (Get-RiseAnyProperty $Evidence @('Blocked'))) { return 'blocked' }
    if (Test-RisePolicyBlockCode -Code $code) { return 'blocked' }
    if ($stage) {
        $win32 = $null
        $number = ConvertTo-RiseTaskResult -Code $code
        if ($null -ne $number -and ($number -band 4294901760L) -eq 2147942400L) { $win32 = [int] ($number -band 65535L) }
        if ($null -ne $win32) { return ('launch-' + $win32) }
        return ('launch-' + $stage)
    }
    # Een schrijfproef (de poging heeft een Target, een bestand dat de student moet kunnen maken): wat telt is of het bestand er staat, ook al eindigde het proces met een foutcode.
    if ($null -ne (Get-RiseAnyProperty $Attempt @('Target'))) {
        if ([bool] (Get-RiseAnyProperty $Run @('FileCreated'))) { return 'wrote' }
        return 'no-write'
    }
    if ([bool] (Get-RiseAnyProperty $Run @('TimedOut'))) {
        # Een controle met een verwachte afsluitcode (inf-edge-run) hoort binnen de tijd te eindigen: een proces dat bleef draaien is geen succes maar een timeout.
        if ($null -ne (Get-RiseAnyProperty $Attempt @('ExpectedExit'))) { return 'timeout' }
        return 'ran'
    }
    $exit = ConvertTo-RiseTaskResult -Code $code
    if ($null -eq $exit) { return 'none' }
    if ($exit -eq 0) { return 'ran' }
    return ('exit-' + (Format-RiseExitCode -Code $code))
}

# Een afsluitcode voor het logboek: een gewoon getal in decimalen, en een waarde vanaf 0x80000000 (een HRESULT of NTSTATUS) in hexadecimalen.
function Format-RiseExitCode {
    [CmdletBinding()]
    param([AllowNull()] $Code)
    $number = ConvertTo-RiseTaskResult -Code $Code
    if ($null -eq $number) { return '-' }
    if ($number -ge 2147483648L) { return ('0x' + ([int64] $number).ToString('x')) }
    return ([string] $number)
}

# Het pad uit het veld 'File Name' van een gebeurtenis 3076 of 3077 van Code Integrity (de XML van de gebeurtenis, zoals Get-WinEvent hem geeft), of leeg als het veld ontbreekt of de XML niet te lezen is. Alleen dat ene veld.
function Get-RiseCiEventFile {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Xml)
    if ([string]::IsNullOrWhiteSpace($Xml)) { return '' }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($Xml)
        foreach ($node in @($document.SelectNodes('//*[local-name()="EventData"]/*[local-name()="Data"]'))) {
            $name = [string] $node.GetAttribute('Name')
            if ($name -ceq 'File Name' -or $name -ceq 'FileNameBuffer') {
                $text = ([string] $node.InnerText).Trim()
                if ($text) { return $text }
            }
        }
        return ''
    }
    catch {
        return ''
    }
}

# De bestanden onder \Microsoft\Edge\ (en \Microsoft\EdgeCore\, de andere plek waar Edge zijn programma zet) waarvoor Code Integrity in het venster van een poging een gebeurtenis 3076 (audit) of 3077 (geblokkeerd) gaf.
# Events zijn de events van het script (LogName, Id, TimeCreated en FileName, het pad uit de gebeurtenis); het venster is dat van Find-RiseBlockEvidence: van Start tot Until (de start van de volgende poging) of tot
# End plus 5 seconden. Geeft Window (alle gebeurtenissen 3076 en 3077 in het venster), Unknown (die zonder bestandsnaam: niet te beoordelen), Elsewhere (die met een bestand buiten die twee mappen, bijvoorbeeld in de
# gebruikersmap van de proef of van een ander proces) en Files: per bestand '<id>:<naam>', met @core voor EdgeCore, zonder dubbelen en in de volgorde van de gebeurtenissen.
function Get-RiseEdgeCiFiles {
    [CmdletBinding()]
    param(
        [AllowNull()] $Events,
        [Parameter(Mandatory)][datetime] $Start,
        [Parameter(Mandatory)][datetime] $End,
        [AllowNull()][Nullable[datetime]] $Until
    )
    $from = $Start.ToUniversalTime()
    $to = $End.ToUniversalTime().AddSeconds(5)
    if ($null -ne $Until) { $to = ([datetime] $Until).ToUniversalTime() }
    $files = New-Object System.Collections.Generic.List[string]
    $window = 0
    $unknown = 0
    $elsewhere = 0
    foreach ($event in @($Events | Where-Object { $null -ne $_ })) {
        $id = [int] (Get-RiseAnyProperty $event @('Id'))
        if ($id -ne 3076 -and $id -ne 3077) { continue }
        if (([string] (Get-RiseAnyProperty $event @('LogName'))) -notlike '*CodeIntegrity*') { continue }
        $time = ([datetime] (Get-RiseAnyProperty $event @('TimeCreated'))).ToUniversalTime()
        if ($time -lt $from -or $time -gt $to) { continue }
        $window++
        $path = [string] (Get-RiseAnyProperty $event @('FileName'))
        if (-not $path) { $unknown++; continue }
        $folder = [regex]::Match($path, '\\Microsoft\\(Edge|EdgeCore)\\', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $folder.Success) { $elsewhere++; continue }
        $name = $path.Substring($path.LastIndexOf('\') + 1)
        if ($name.Length -gt 30) { $name = $name.Substring(0, 30) }
        $tag = [string] $id + ':' + $name
        if ($folder.Groups[1].Value -ieq 'EdgeCore') { $tag += '@core' }
        if (-not $files.Contains($tag)) { [void] $files.Add($tag) }
    }
    return [pscustomobject]@{ Window = $window; Unknown = $unknown; Elsewhere = $elsewhere; Files = [string[]] $files.ToArray() }
}

# De regel in acceptance.log voor inf-edge-run: wat Get-RiseEdgeCiFiles vond, in een regel die met 'App Control:' begint (dan neemt de samenvatting van de pipeline hem mee) en kort blijft (de samenvatting
# kapt regels af op 300 tekens): hoogstens tien bestanden, de rest als aantal. Een gewone regel met een tijd (niveau INFO), geen regel van een poging: de lezer van de pipeline telt hem niet als poging.
function Format-RiseEdgeCiText {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result)
    $files = @($Result.Files)
    $text = 'App Control: Edge (inf-edge-run): 3076/3077 in het venster ' + [int] $Result.Window + '; onder \Microsoft\Edge\ (@core = \EdgeCore\): '
    if ($files.Count -eq 0) { $text += 'geen' }
    else {
        $text += (@($files | Select-Object -First 10) -join ' ')
        if ($files.Count -gt 10) { $text += ' en ' + ($files.Count - 10) + ' meer' }
    }
    if ([int] $Result.Elsewhere -gt 0) { $text += '; elders ' + [int] $Result.Elsewhere }
    if ([int] $Result.Unknown -gt 0) { $text += '; zonder bestandsnaam ' + [int] $Result.Unknown }
    return $text
}

# Wat het geladen profiel van de student en het beleid van de computer over OneDrive bevatten, alleen gelezen (de poging profile-onedrive). Artefacts, Local en Roots komen van Get-RiseOneDriveFolderSurvey (de mappen van het profiel);
# RunValues: de waarden waarvan de naam met OneDrive begint in de sleutels Run en RunOnce van de student (HKU\<SID>), als
# Run:<naam> of RunOnce:<naam> (de waarde OneDriveSetup in het Default-profiel zou OneDrive bij de eerste aanmelding installeren); Policy: de waarde DisableFileSyncNGSC onder HKLM\SOFTWARE\Policies\Microsoft\Windows\OneDrive, of $null als
# ze ontbreekt of geen getal is. Loaded is onwaar als de hive van de student niet geladen is (dan is er niets te lezen); Error is een korte tekst als een lezer faalde (dan is er geen oordeel). Reader vervangt de lezers (de tests):
# HiveLoaded(Sid), ValueNames(Hive, SubKey), ValueData(Hive, SubKey, Name) en die van Get-RiseOneDriveFolderSurvey (ChildNames, DirectoryExists en Entries). De standaardlezers lezen het register in de 64-bits weergave en veranderen niets.
function Get-RiseOneDriveProfileFinding {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Sid,
        [AllowNull()][AllowEmptyString()][string] $ProfilePath,
        [AllowNull()][hashtable] $Reader
    )
    $defaults = @{
        HiveLoaded      = {
            param([string] $UserSid)
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::Users, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $key = $base.OpenSubKey($UserSid)
                if ($null -eq $key) { return $false }
                $key.Dispose()
                return $true
            }
            finally { $base.Dispose() }
        }
        ValueNames      = {
            param([string] $Hive, [string] $SubKey)
            $kind = [Microsoft.Win32.RegistryHive]::Users
            if ($Hive -ceq 'LocalMachine') { $kind = [Microsoft.Win32.RegistryHive]::LocalMachine }
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($kind, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $key = $base.OpenSubKey($SubKey)
                if ($null -eq $key) { return @() }
                try { return @($key.GetValueNames()) } finally { $key.Dispose() }
            }
            finally { $base.Dispose() }
        }
        ValueData       = {
            param([string] $Hive, [string] $SubKey, [string] $Name)
            $kind = [Microsoft.Win32.RegistryHive]::Users
            if ($Hive -ceq 'LocalMachine') { $kind = [Microsoft.Win32.RegistryHive]::LocalMachine }
            $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($kind, [Microsoft.Win32.RegistryView]::Registry64)
            try {
                $key = $base.OpenSubKey($SubKey)
                if ($null -eq $key) { return $null }
                try { return $key.GetValue($Name, $null) } finally { $key.Dispose() }
            }
            finally { $base.Dispose() }
        }
    }
    $read = @{}
    foreach ($name in @($defaults.Keys)) {
        $read[$name] = $defaults[$name]
        if ($null -ne $Reader -and $Reader.ContainsKey($name)) { $read[$name] = $Reader[$name] }
    }
    $runValues = New-Object System.Collections.Generic.List[string]
    $policy = $null
    $problems = New-Object System.Collections.Generic.List[string]
    $survey = $null
    $loaded = $false
    try { $loaded = [bool] (& $read['HiveLoaded'] $Sid) } catch { [void] $problems.Add('hive: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
    if ($loaded) {
        foreach ($pair in @(@('Run', 'Software\Microsoft\Windows\CurrentVersion\Run'), @('RunOnce', 'Software\Microsoft\Windows\CurrentVersion\RunOnce'))) {
            try {
                foreach ($valueName in @(& $read['ValueNames'] 'Users' ($Sid + '\' + $pair[1]))) {
                    if (([string] $valueName).StartsWith('OneDrive', [System.StringComparison]::OrdinalIgnoreCase)) { [void] $runValues.Add($pair[0] + ':' + [string] $valueName) }
                }
            }
            catch { [void] $problems.Add($pair[0] + ': ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
        }
        if ($ProfilePath) {
            try {
                $survey = Get-RiseOneDriveFolderSurvey -ProfilePath $ProfilePath -Reader $Reader
                if ([string] $survey.Error) { [void] $problems.Add([string] $survey.Error) }
            }
            catch { [void] $problems.Add('map: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
        }
        else {
            [void] $problems.Add('geen pad van het profiel')
        }
        try {
            $value = & $read['ValueData'] 'LocalMachine' 'SOFTWARE\Policies\Microsoft\Windows\OneDrive' 'DisableFileSyncNGSC'
            if ($value -is [int] -or $value -is [long]) { $policy = [int] $value }
        }
        catch { [void] $problems.Add('beleid: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
    }
    $artefacts = [string[]] @()
    $roots = [string[]] @()
    $local = $null
    if ($null -ne $survey) { $artefacts = [string[]] @($survey.Artefacts); $roots = [string[]] @($survey.Roots); $local = $survey.Local }
    return [pscustomobject]@{ Loaded = $loaded; Artefacts = $artefacts; Local = $local; Roots = $roots; RunValues = [string[]] $runValues.ToArray(); Policy = $policy; Error = ($problems.ToArray() -join '; ') }
}

# De grens van het aantal vermeldingen dat Get-RiseOneDriveFolderSurvey in de map AppData\Local\Microsoft\OneDrive telt (breedte eerst: wat bovenaan staat, wordt altijd gezien).
$script:RiseOneDriveEntryLimit = 400

# Wat een profielmap over OneDrive bevat, alleen gelezen (de poging profile-onedrive, en de regel die de aanvalstest voor de eerste poging schrijft). Local: de map AppData\Local\Microsoft\OneDrive (waar een installatie per gebruiker zijn
# programma's zet en waar OneDriveSetup.exe zijn logboeken schrijft): Exists, Dirs, Files (het aantal, tot de grens van $script:RiseOneDriveEntryLimit; Truncated als er meer zijn) en Top (de eerste namen bovenaan, een map met een \ erachter).
# Roots: de mappen in de root van het profiel waarvan de naam met OneDrive begint en die niets bevatten behalve desktop.ini. Artefacts: wat een client of een synchronisatiemap bewijst, als exe:<naam> of dll:<naam> (een programma of
# bibliotheek in Local, op elke diepte), version:<naam> (een map in Local met een versienummer als naam), settings (de map settings in Local met bestanden erin) en folder:<naam> (een map in de root van het profiel die met OneDrive
# begint en inhoud heeft). Een map met alleen logboeken (setup\logs, logs) is geen artefact. Error is een korte tekst als een lezer faalde. Reader vervangt de lezers (de tests): ChildNames(Path), DirectoryExists(Path) en Entries(Path, Max):
# de vermeldingen onder Path (breedte eerst, hoogstens Max) als objecten met Name (het pad ten opzichte van Path) en IsDirectory. De standaardlezers veranderen niets en volgen geen koppelpunten.
function Get-RiseOneDriveFolderSurvey {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string] $ProfilePath,
        [AllowNull()][hashtable] $Reader
    )
    $defaults = @{
        ChildNames      = {
            param([string] $Path)
            if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @() }
            return @(Get-ChildItem -LiteralPath $Path -Directory -Force -ErrorAction Stop | ForEach-Object { $_.Name })
        }
        DirectoryExists = { param([string] $Path) Test-Path -LiteralPath $Path -PathType Container }
        Entries         = {
            param([string] $Path, [int] $Max)
            $found = New-Object System.Collections.Generic.List[object]
            if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return @() }
            $queue = New-Object System.Collections.Generic.Queue[string]
            $queue.Enqueue($Path)
            while ($queue.Count -gt 0 -and $found.Count -lt $Max) {
                $directory = $queue.Dequeue()
                foreach ($item in @(Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop)) {
                    if ($found.Count -ge $Max) { break }
                    [void] $found.Add([pscustomobject]@{ Name = $item.FullName.Substring($Path.Length).TrimStart('\'); IsDirectory = [bool] $item.PSIsContainer })
                    if ($item.PSIsContainer -and -not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $queue.Enqueue($item.FullName) }
                }
            }
            return @($found.ToArray())
        }
    }
    $read = @{}
    foreach ($name in @($defaults.Keys)) {
        $read[$name] = $defaults[$name]
        if ($null -ne $Reader -and $Reader.ContainsKey($name)) { $read[$name] = $Reader[$name] }
    }
    $local = [pscustomobject]@{ Exists = $false; Dirs = 0; Files = 0; Truncated = $false; Top = [string[]] @() }
    $artefacts = New-Object System.Collections.Generic.List[string]
    $roots = New-Object System.Collections.Generic.List[string]
    $problems = New-Object System.Collections.Generic.List[string]
    if (-not $ProfilePath) {
        return [pscustomobject]@{ Local = $local; Roots = [string[]] @(); Artefacts = [string[]] @(); Error = 'geen pad van het profiel' }
    }
    try {
        foreach ($child in @(& $read['ChildNames'] $ProfilePath)) {
            if (-not ([string] $child).StartsWith('OneDrive', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $inside = @(& $read['Entries'] (Join-Path $ProfilePath ([string] $child)) 20 | Where-Object { $null -ne $_ -and ([string] $_.Name) -ine 'desktop.ini' })
            if ($inside.Count -gt 0) { [void] $artefacts.Add('folder:' + [string] $child) } else { [void] $roots.Add([string] $child) }
        }
    }
    catch { [void] $problems.Add('map: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
    try {
        $localPath = Join-Path $ProfilePath 'AppData\Local\Microsoft\OneDrive'
        if ([bool] (& $read['DirectoryExists'] $localPath)) {
            $limit = $script:RiseOneDriveEntryLimit
            $entries = @(& $read['Entries'] $localPath $limit | Where-Object { $null -ne $_ })
            $dirs = 0
            $files = 0
            $settingsFiles = 0
            $top = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $entries) {
                $name = [string] $entry.Name
                $isDirectory = [bool] $entry.IsDirectory
                $leaf = $name.Substring($name.LastIndexOf('\') + 1)
                $isTop = ($name.IndexOf('\') -lt 0)
                if ($isDirectory) { $dirs++ } else { $files++ }
                if ($isTop -and $top.Count -lt 8) { [void] $top.Add($name + $(if ($isDirectory) { '\' } else { '' })) }
                if (-not $isDirectory -and $leaf -match '(?i)\.(exe|dll)\z') {
                    $kind = $leaf.Substring($leaf.LastIndexOf('.') + 1).ToLowerInvariant()
                    if ($artefacts.Count -lt 8) { [void] $artefacts.Add($kind + ':' + $leaf) }
                }
                if ($isDirectory -and $isTop -and $leaf -cmatch '\A[0-9]+(\.[0-9]+){2,3}\z') { [void] $artefacts.Add('version:' + $leaf) }
                if (-not $isDirectory -and $name -match '(?i)\Asettings\\') { $settingsFiles++ }
            }
            if ($settingsFiles -gt 0) { [void] $artefacts.Add('settings') }
            $local = [pscustomobject]@{ Exists = $true; Dirs = $dirs; Files = $files; Truncated = ($entries.Count -ge $limit); Top = [string[]] $top.ToArray() }
        }
    }
    catch { [void] $problems.Add('lokaal: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)) }
    return [pscustomobject]@{ Local = $local; Roots = [string[]] $roots.ToArray(); Artefacts = [string[]] $artefacts.ToArray(); Error = ($problems.ToArray() -join '; ') }
}

# Wat profile-onedrive vond, als korte tekst voor obs= in het logboek: eerst de artefacten (exe:<naam>, dll:<naam>, version:<naam>, settings, folder:<naam>) en de Run-waarden (run:<naam>, runonce:<naam>), hoogstens vier, de rest
# als +N; dan local:<mappen>d<bestanden>f (de map AppData\Local\Microsoft\OneDrive bestaat, met een + erachter als de telling bij de grens stopte) en root:<naam> (een map van OneDrive in de root met alleen desktop.ini); clean als
# er niets is; dan policy:<waarde> of policy:missing. De namen die in de map staan, staan in een eigen regel van het logboek (Format-RiseOneDriveSurvey): de regel van een poging heeft hoogstens 220 tekens. De tekst bevat nooit
# een = (de lezer van de pipeline neemt een spatie met daarna L, r, s, e, al of obs en een = voor het begin van een veld). Een profiel dat niet geladen was: hive-not-loaded; een lezer die faalde: unread:<reden>.
function Format-RiseProfileFinding {
    [CmdletBinding()]
    param([AllowNull()] $Finding)
    if ($null -eq $Finding) { return 'unread' }
    $clip = {
        param([string] $Text)
        $clean = $Text -replace '[^A-Za-z0-9._:\\-]', '_'
        if ($clean.Length -gt 40) { $clean = $clean.Substring(0, 40) }
        return $clean
    }
    $problem = [string] (Get-RiseAnyProperty $Finding @('Error'))
    if ($problem) { return ('unread:' + (& $clip $problem)) }
    if (-not [bool] (Get-RiseAnyProperty $Finding @('Loaded'))) { return 'hive-not-loaded' }
    $found = New-Object System.Collections.Generic.List[string]
    $artefactList = Get-RiseAnyProperty $Finding @('Artefacts')
    foreach ($artefact in @($artefactList | Where-Object { $null -ne $_ })) { [void] $found.Add((& $clip ([string] $artefact))) }
    $runList = Get-RiseAnyProperty $Finding @('RunValues')
    foreach ($value in @($runList | Where-Object { $null -ne $_ })) {
        $text = [string] $value
        $colon = $text.IndexOf(':')
        if ($colon -gt 0) { $text = $text.Substring(0, $colon).ToLowerInvariant() + $text.Substring($colon) }
        [void] $found.Add((& $clip $text))
    }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($found | Select-Object -First 4)) { [void] $parts.Add($item) }
    if ($found.Count -gt 4) { [void] $parts.Add('+' + ($found.Count - 4)) }
    $local = Get-RiseAnyProperty $Finding @('Local')
    if ($null -ne $local -and [bool] (Get-RiseAnyProperty $local @('Exists'))) {
        $more = ''
        if ([bool] (Get-RiseAnyProperty $local @('Truncated'))) { $more = '+' }
        [void] $parts.Add('local:' + [int] (Get-RiseAnyProperty $local @('Dirs')) + 'd' + [int] (Get-RiseAnyProperty $local @('Files')) + 'f' + $more)
    }
    $rootList = Get-RiseAnyProperty $Finding @('Roots')
    foreach ($root in @($rootList | Where-Object { $null -ne $_ } | Select-Object -First 2)) { [void] $parts.Add('root:' + (& $clip ([string] $root))) }
    if ($parts.Count -eq 0) { [void] $parts.Add('clean') }
    $policy = Get-RiseAnyProperty $Finding @('Policy')
    if ($null -eq $policy) { [void] $parts.Add('policy:missing') } else { [void] $parts.Add('policy:' + [string] $policy) }
    return ($parts -join ' ')
}

# De mappen van OneDrive in een profiel als een regel voor het logboek: de aanvalstest schrijft er een voor de eerste poging (het nieuwe profiel van de student, nog niet geladen: wat er dan staat, komt uit het Default-profiel) en een bij
# profile-onedrive (wat het geladen profiel na de pogingen heeft: een map die er toen nog niet stond, maakte een poging, bijvoorbeeld onedrive-setup die als de student OneDriveSetup.exe start). De regel zegt of AppData\Local\Microsoft\OneDrive
# er is (het aantal mappen en bestanden en de eerste namen bovenaan), welke mappen van OneDrive in de root van het profiel staan (alleen desktop.ini) en welke artefacten er zijn (zie Get-RiseOneDriveFolderSurvey). Survey is het resultaat van
# Get-RiseOneDriveFolderSurvey of van Get-RiseOneDriveProfileFinding (dezelfde velden Local, Roots, Artefacts en Error). ASCII, hoogstens 300 tekens.
function Format-RiseOneDriveSurvey {
    [CmdletBinding()]
    param([AllowNull()] $Survey)
    if ($null -eq $Survey) { return 'niet gelezen' }
    $loaded = Get-RiseAnyProperty $Survey @('Loaded')
    if ($null -ne $loaded -and -not [bool] $loaded) { return 'het profiel was niet geladen: niets gelezen' }
    $text = 'AppData\Local\Microsoft\OneDrive '
    $local = Get-RiseAnyProperty $Survey @('Local')
    if ($null -ne $local -and [bool] (Get-RiseAnyProperty $local @('Exists'))) {
        $text += 'aanwezig: ' + [int] (Get-RiseAnyProperty $local @('Dirs')) + ' mappen en ' + [int] (Get-RiseAnyProperty $local @('Files')) + ' bestanden'
        if ([bool] (Get-RiseAnyProperty $local @('Truncated'))) { $text += ' of meer (de telling stopt bij ' + $script:RiseOneDriveEntryLimit + ')' }
        $top = @((Get-RiseAnyProperty $local @('Top')) | Where-Object { $null -ne $_ })
        if ($top.Count -gt 0) { $text += ', bovenaan ' + ($top -join ' ') }
    }
    else { $text += 'afwezig' }
    $roots = @((Get-RiseAnyProperty $Survey @('Roots')) | Where-Object { $null -ne $_ })
    if ($roots.Count -gt 0) { $text += '; root: ' + (@($roots | ForEach-Object { [string] $_ + ' (alleen desktop.ini)' }) -join ', ') } else { $text += '; root: geen lege map' }
    $artefacts = @((Get-RiseAnyProperty $Survey @('Artefacts')) | Where-Object { $null -ne $_ })
    if ($artefacts.Count -gt 0) { $text += '; artefacten: ' + (($artefacts | Select-Object -First 6) -join ' ') } else { $text += '; artefacten: geen' }
    $problem = [string] (Get-RiseAnyProperty $Survey @('Error'))
    if ($problem) { $text += '; leesfout: ' + $problem }
    return (ConvertTo-RiseAscii -Text $text -MaxLength 300)
}

# Wat een poging met een oordeel extra laat zien, voor obs= in het logboek: bij net-onedrive en net-sharepoint (Host) of SYSTEM de naam kon oplossen (resolved:<adres> of unresolved) en bij profile-onedrive wat het profiel bevat
# (Format-RiseProfileFinding). Leeg voor elke andere poging.
function Get-RiseAttemptNote {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Attempt, [AllowNull()] $Run)
    if ([string] (Get-RiseAnyProperty $Attempt @('Kind')) -ceq 'profile') { return (Format-RiseProfileFinding -Finding (Get-RiseAnyProperty $Run @('ProfileFinding'))) }
    if ([string] (Get-RiseAnyProperty $Attempt @('Host'))) {
        $address = [string] (Get-RiseAnyProperty $Run @('Resolved'))
        if ($address) { return ('resolved:' + $address) }
        return 'unresolved'
    }
    return ''
}

# Of het proces startte, voor het logboek: ok, of de stap die mislukte met de Win32-foutcode (create:5, logon:1326). Zonder run: -.
function Get-RiseStartText {
    [CmdletBinding()]
    param([AllowNull()] $Run)
    if ($null -eq $Run) { return '-' }
    $stage = [string] (Get-RiseAnyProperty $Run @('LaunchStage'))
    if (-not $stage) { return 'ok' }
    $number = ConvertTo-RiseTaskResult -Code (Get-RiseAnyProperty $Run @('LastResult'))
    if ($null -ne $number -and ($number -band 4294901760L) -eq 2147942400L) { return ($stage + ':' + [string] ([int] ($number -band 65535L))) }
    return $stage
}

#region Statische controle van AppLocker en het logboek van de aanvalstest

# De regelverzamelingen van AppLocker en wat Test-AppLockerPolicy per bestandssoort beoordeelt (Learn: 'AppLocker rule collections'): exe (.exe en .com),
# script (.ps1, .bat, .cmd, .vbs en .js), msi (.msi, .msp en .mst) en dll (.dll en .ocx). Een andere soort heeft geen regelverzameling: leeg.
function Get-RiseAppLockerCollection {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Path)
    if ([string]::IsNullOrEmpty($Path)) { return '' }
    $extension = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if (@('.exe', '.com') -ccontains $extension) { return 'exe' }
    if (@('.ps1', '.bat', '.cmd', '.vbs', '.js') -ccontains $extension) { return 'script' }
    if (@('.msi', '.msp', '.mst') -ccontains $extension) { return 'msi' }
    if (@('.dll', '.ocx') -ccontains $extension) { return 'dll' }
    return ''
}

# De bestanden waarover de statische controle van AppLocker (Test-AppLockerPolicy) een oordeel geeft voor een poging: Primary is het programma dat het proces start (een .bat of .cmd start
# cmd.exe; dat is dan Primary en het bestand zelf Secondary) en Secondary het script, msi- of dll-bestand uit de argumenten (tussen aanhalingstekens). Een poging die geen proces start
# (het beleid van Edge) of een groep heeft geen doel: beide $null. Elk doel heeft Path en Collection.
function Get-RiseStaticTargets {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Attempt, [string] $SystemRoot)
    if (-not $SystemRoot) { $SystemRoot = $env:SystemRoot }
    if (-not $SystemRoot) { $SystemRoot = 'C:\Windows' }
    $none = [pscustomobject]@{ Primary = $null; Secondary = $null }
    $kind = [string] (Get-RiseAnyProperty $Attempt @('Kind'))
    $program = [string] (Get-RiseAnyProperty $Attempt @('Program'))
    if ($kind -ceq 'policy' -or $kind -ceq 'group' -or -not $program) { return $none }
    $primaryPath = $program
    $secondary = $null
    $collection = Get-RiseAppLockerCollection -Path $program
    if ($collection -ceq 'script') {
        $secondary = [pscustomobject]@{ Path = $program; Collection = 'script' }
        $primaryPath = Join-Path (Join-Path $SystemRoot 'System32') 'cmd.exe'
    }
    $arguments = [string] (Get-RiseAnyProperty $Attempt @('Arguments'))
    $match = [regex]::Match($arguments, '"([^"]+\.(?:vbs|js|msi|dll|bat|cmd|ps1))"', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    if ($null -eq $secondary -and $match.Success) {
        $secondary = [pscustomobject]@{ Path = $match.Groups[1].Value; Collection = (Get-RiseAppLockerCollection -Path $match.Groups[1].Value) }
    }
    $primary = [pscustomobject]@{ Path = $primaryPath; Collection = (Get-RiseAppLockerCollection -Path $primaryPath) }
    return [pscustomobject]@{ Primary = $primary; Secondary = $secondary }
}

# De korte code van een oordeel van Test-AppLockerPolicy (PolicyDecision; Learn: Test-AppLockerPolicy -Filter): A is Allowed, a is AllowedByDefault, D is Denied, d is DeniedByDefault.
# Een andere waarde, of geen: ? (het oordeel is niet te lezen).
function ConvertTo-RiseStaticCode {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Decision)
    switch -Exact ([string] $Decision) {
        'Allowed' { return 'A' }
        'AllowedByDefault' { return 'a' }
        'Denied' { return 'D' }
        'DeniedByDefault' { return 'd' }
        default { return '?' }
    }
}

# Heeft het beleid minstens een regelverzameling met regels en een handhavingsmodus die iets doet (Enabled of AuditOnly)? Zonder zo'n verzameling beoordeelt AppLocker niets: alles is
# dan toegestaan en een statisch oordeel zegt niets.
function Test-RiseAppLockerXmlHasRules {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Xml)
    if ([string]::IsNullOrWhiteSpace($Xml)) { return $false }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($Xml)
    }
    catch {
        return $false
    }
    foreach ($collection in @($document.SelectNodes('//RuleCollection'))) {
        $mode = $collection.GetAttribute('EnforcementMode')
        $rules = @($collection.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and $_.LocalName -like 'File*Rule' })
        if ($rules.Count -gt 0 -and ($mode -ceq 'Enabled' -or $mode -ceq 'AuditOnly')) { return $true }
    }
    return $false
}

# Een korte omschrijving van het beleid voor het logboek: per regelverzameling het type, de modus en het aantal regels (bijvoorbeeld Exe=Enabled/17), en of er uitbreidingen
# van regelverzamelingen zijn (ext=...; Services en SystemApps). Niet te lezen: unreadable.
function Get-RiseAppLockerPolicyText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Xml)
    if ([string]::IsNullOrWhiteSpace($Xml)) { return 'empty' }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($Xml)
    }
    catch {
        return 'unreadable'
    }
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($collection in @($document.SelectNodes('//RuleCollection'))) {
        $count = @($collection.ChildNodes | Where-Object { $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and $_.LocalName -like 'File*Rule' }).Count
        [void] $parts.Add($collection.GetAttribute('Type') + '=' + $collection.GetAttribute('EnforcementMode') + '/' + $count)
    }
    $extensions = New-Object System.Collections.Generic.List[string]
    foreach ($node in @($document.SelectNodes('//*[local-name()="Services" or local-name()="SystemApps"]'))) {
        $setting = $node.GetAttribute('EnforcementMode')
        if (-not $setting) { $setting = $node.GetAttribute('Allow') }
        [void] $extensions.Add($node.LocalName + '=' + $setting)
    }
    if ($parts.Count -eq 0) { return 'no-collections' }
    $text = ($parts -join ' ')
    if ($extensions.Count -gt 0) { $text += ' ext ' + ($extensions -join ',') }
    return (ConvertTo-RiseAscii -Text $text -MaxLength 200)
}

# Test-AppLockerPolicy voor een lijst bestanden en een gebruiker (-User neemt een SID: Learn, Test-AppLockerPolicy). XmlPath is het beleidsbestand. Elk bestand krijgt een eigen aanroep met een eigen
# foutafhandeling: een bestand dat de cmdlet niet leest, geeft een fout bij dat bestand en niet bij de rest. Lukt de SID niet, dan volgt een tweede poging met de accountnaam (de vertaling
# van de SID). Geeft per bestand Path, Decision (PolicyDecision), Rule (MatchingRule) en Error (leeg als het lukte).
function Invoke-RiseAppLockerTest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $XmlPath,
        [Parameter(Mandatory)][string[]] $Path,
        [Parameter(Mandatory)][string] $UserSid
    )
    $results = New-Object System.Collections.Generic.List[object]
    if ($null -eq (Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)) {
        foreach ($item in $Path) { [void] $results.Add([pscustomobject]@{ Path = $item; Decision = ''; Rule = ''; Error = 'cmdlet-missing' }) }
        return @($results.ToArray())
    }
    $accountName = $null
    foreach ($item in $Path) {
        $decision = ''
        $rule = ''
        $failure = ''
        $user = $UserSid
        for ($try = 1; $try -le 2; $try++) {
            try {
                $answers = @(Test-AppLockerPolicy -XmlPolicy $XmlPath -Path $item -User $user -ErrorAction Stop)
                if ($answers.Count -gt 0) {
                    $decision = [string] $answers[0].PolicyDecision
                    $rule = ConvertTo-RiseAscii -Text ([string] $answers[0].MatchingRule) -MaxLength 80
                    $failure = ''
                }
                else {
                    $failure = 'no-answer'
                }
                break
            }
            catch {
                $failure = ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 80
                if ($try -eq 1) {
                    if ($null -eq $accountName) {
                        try { $accountName = (New-Object System.Security.Principal.SecurityIdentifier($UserSid)).Translate([System.Security.Principal.NTAccount]).Value } catch { $accountName = '' }
                    }
                    if (-not $accountName) { break }
                    $user = $accountName
                }
            }
        }
        [void] $results.Add([pscustomobject]@{ Path = $item; Decision = $decision; Rule = $rule; Error = $failure })
    }
    return @($results.ToArray())
}

# De statische controle zelf: schrijft het beleid (de XML) naar een bestand in Work, laat Invoke-RiseAppLockerTest de bestanden beoordelen voor de gebruiker en ruimt het bestand op.
# Is het beleid leeg, dan heeft AppLocker niets te beoordelen: elk bestand krijgt Error no-policy. Dit is de standaard van de provider AppLockerEval van acceptance.ps1.
# Geeft per uniek bestand een oordeel (de lijst van de aanroeper in @() zetten).
function Get-RiseAppLockerDecisions {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string] $Xml,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]] $Paths,
        [Parameter(Mandatory)][string] $UserSid,
        [Parameter(Mandatory)][string] $Work
    )
    $list = @($Paths | Where-Object { -not [string]::IsNullOrEmpty($_) } | Select-Object -Unique)
    if ($list.Count -eq 0) { return @() }
    if (-not (Test-RiseAppLockerXmlHasRules -Xml $Xml)) {
        return @($list | ForEach-Object { [pscustomobject]@{ Path = $_; Decision = ''; Rule = ''; Error = 'no-policy' } })
    }
    if (-not (Test-Path -LiteralPath $Work)) { New-Item -ItemType Directory -Path $Work -Force | Out-Null }
    $file = Join-Path $Work 'effective-applocker.xml'
    [System.IO.File]::WriteAllText($file, $Xml, (New-Object System.Text.UTF8Encoding($false)))
    try {
        return @(Invoke-RiseAppLockerTest -XmlPath $file -Path $list -UserSid $UserSid)
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

# Het statische oordeel voor een poging uit de oordelen van Get-RiseAppLockerDecisions (Decisions: hashtable van het pad in kleine letters naar het oordeel). Primary en Secondary zijn de
# korte codes van de twee doelen (A, a, D, d of ? ; - als er geen doel is, het bestand er niet staat of er geen oordeel is), Rule is de regel van het oordeel over Primary, Class is
# D als een doel geweigerd zou worden (D of d), anders A als er een doel is dat zou starten (A of a), anders na, en Text is Primary of Primary/Secondary voor het logboek.
function Get-RiseStaticVerdict {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Targets, [AllowNull()][hashtable] $Decisions)
    $find = {
        param($Target)
        if ($null -eq $Target -or $null -eq $Decisions) { return $null }
        $key = ([string] $Target.Path).ToLowerInvariant()
        if (-not $Decisions.ContainsKey($key)) { return $null }
        return $Decisions[$key]
    }
    $code = {
        param($Decision)
        if ($null -eq $Decision) { return '-' }
        if ([string] (Get-RiseAnyProperty $Decision @('Error'))) { return '-' }
        return (ConvertTo-RiseStaticCode -Decision ([string] (Get-RiseAnyProperty $Decision @('Decision'))))
    }
    $primaryDecision = & $find $Targets.Primary
    $secondaryDecision = & $find $Targets.Secondary
    $primary = & $code $primaryDecision
    $secondary = & $code $secondaryDecision
    $class = 'na'
    if (@($primary, $secondary) -ccontains 'D' -or @($primary, $secondary) -ccontains 'd') { $class = 'D' }
    elseif (@($primary, $secondary) -ccontains 'A' -or @($primary, $secondary) -ccontains 'a') { $class = 'A' }
    $rule = ''
    if ($null -ne $primaryDecision) { $rule = [string] (Get-RiseAnyProperty $primaryDecision @('Rule')) }
    $text = $primary
    if ($secondary -cne '-') { $text = $primary + '/' + $secondary }
    return [pscustomobject]@{ Primary = $primary; Secondary = $secondary; Rule = $rule; Class = $class; Text = $text }
}

# De tellingen voor de diagnose: van de aanvallen die geblokkeerd hoorden te zijn (Expect blocked) hoeveel er allowed of blocked waren, en wat het statische oordeel van AppLocker was
# (D: geweigerd, A: toegestaan, na: geen oordeel). Items hebben Expect, Outcome en Class. Zo is te lezen of AppLocker in theorie weigert (D) terwijl het programma toch draaide (de beoordeling
# gebeurt niet live), of dat het beleid het programma toestaat (A, de regels passen niet). Bijvoorbeeld: allowed[D=9 A=6 -=3] blocked[D=8 A=2 -=1].
function Get-RiseStaticSummary {
    [CmdletBinding()]
    param([AllowNull()] $Items)
    $count = @{ allowed = @{ D = 0; A = 0; na = 0 }; blocked = @{ D = 0; A = 0; na = 0 } }
    foreach ($item in @($Items | Where-Object { $null -ne $_ })) {
        if (([string] (Get-RiseAnyProperty $item @('Expect'))) -cne 'blocked') { continue }
        $outcome = [string] (Get-RiseAnyProperty $item @('Outcome'))
        if (-not $count.ContainsKey($outcome)) { continue }
        $class = [string] (Get-RiseAnyProperty $item @('Class'))
        if (-not $count[$outcome].ContainsKey($class)) { $class = 'na' }
        $count[$outcome][$class]++
    }
    $format = { param($Row) 'D=' + $Row.D + ' A=' + $Row.A + ' -=' + $Row.na }
    return ('allowed[' + (& $format $count.allowed) + '] blocked[' + (& $format $count.blocked) + ']')
}

# Het aantal events per id, voor de diagnose: de ids in Ids, elk met het aantal events dat de provider gaf (Events: objecten met Id). Bijvoorbeeld 8002=21 8003=0 8004=0.
function Get-RiseEventCountText {
    [CmdletBinding()]
    param([AllowNull()] $Events, [Parameter(Mandatory)][int[]] $Ids)
    $counts = @{}
    foreach ($id in $Ids) { $counts[[int] $id] = 0 }
    foreach ($event in @($Events | Where-Object { $null -ne $_ })) {
        $id = [int] (Get-RiseAnyProperty $event @('Id'))
        if ($counts.ContainsKey($id)) { $counts[$id]++ }
    }
    return ((@($Ids | ForEach-Object { [string] $_ + '=' + $counts[[int] $_] })) -join ' ')
}

# Een regel van het logboek voor een poging, kort en in ASCII (hoogstens 170 tekens, met een waarneming 220, zodat het logboek bij elkaar onder zijn grens blijft). Record heeft Id, Outcome en Expect (leeg bij een
# informatieve controle), AbsentReason (alleen bij absent: missing of profile), ByDesign, Layers, Result (de tekst van de afsluitcode), Start (ok of stap:fout), Events, Rules, Static, StaticRule, Firewall, Effect, Plant en Observation. De velden:
#   <id> <uitkomst>/<verwacht> ab=<waarom absent> by=<bewust toegestaan> L=<lagen> r=<afsluitcode of run> s=<start> e=<events> rule=<regel van het event> al=<statisch oordeel> alr=<regel> fw=<firewall> fx=<gevolg> pl=<bestand neergezet> obs=<waarneming>
# In het logboek staat voor de regel het moment waarop de poging begon en [ATT] (zie Write-RiseLog -Level ATT -At).
function Format-RiseAttemptLine {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Record)
    $field = { param([string] $Name) Get-RiseAnyProperty $Record @($Name) }
    $parts = New-Object System.Collections.Generic.List[string]
    $outcome = [string] (& $field 'Outcome')
    $expect = [string] (& $field 'Expect')
    if ($outcome) { [void] $parts.Add($outcome + '/' + $expect) }
    $absentReason = [string] (& $field 'AbsentReason')
    if ($absentReason) { [void] $parts.Add('ab=' + $absentReason) }
    $byDesign = [string] (& $field 'ByDesign')
    if ($byDesign) { [void] $parts.Add('by=' + $byDesign) }
    $layers = ConvertTo-RiseFlatList (& $field 'Layers')
    $layers = @($layers | Where-Object { -not [string]::IsNullOrEmpty($_) })
    if ($layers.Count -gt 0) { [void] $parts.Add('L=' + ($layers -join '+')) }
    $result = [string] (& $field 'Result')
    if ($result) { [void] $parts.Add('r=' + $result) }
    $start = [string] (& $field 'Start')
    if ($start) { [void] $parts.Add('s=' + $start) }
    $eventValue = & $field 'Events'
    if ($null -ne $eventValue) {
        $events = ConvertTo-RiseFlatList $eventValue
        if (@($events).Count -gt 0) { [void] $parts.Add('e=' + (@($events) -join ',')) } else { [void] $parts.Add('e=-') }
    }
    $rules = ConvertTo-RiseFlatList (& $field 'Rules')
    $rules = @($rules | Where-Object { -not [string]::IsNullOrEmpty($_) } | Select-Object -First 2)
    if ($rules.Count -gt 0) { [void] $parts.Add('rule=' + ((@($rules | ForEach-Object { ([string] $_).Substring(0, [Math]::Min(([string] $_).Length, 42)) })) -join ' | ')) }
    $static = [string] (& $field 'Static')
    if ($static) { [void] $parts.Add('al=' + $static) }
    $staticRule = [string] (& $field 'StaticRule')
    if ($staticRule) { [void] $parts.Add('alr=' + $staticRule.Substring(0, [Math]::Min($staticRule.Length, 42))) }
    $firewall = [string] (& $field 'Firewall')
    if ($firewall) { [void] $parts.Add('fw=' + $firewall) }
    $effect = & $field 'Effect'
    if ($null -ne $effect) { if ([bool] $effect) { [void] $parts.Add('fx=1') } else { [void] $parts.Add('fx=0') } }
    $plant = [string] (& $field 'Plant')
    if ($plant) { [void] $parts.Add('pl=' + $plant) }
    $observation = [string] (& $field 'Observation')
    if ($observation) { [void] $parts.Add('obs=' + $observation) }
    # Hoogstens 170 tekens, en 220 met een waarneming: een net-poging is met haar events en regels al 170 tekens lang, en obs= staat achteraan (het resultaat van het oplossen van de naam, de inhoud van het profiel).
    $maximum = 170
    if ($observation) { $maximum = 220 }
    return (ConvertTo-RiseAscii -Text ([string] (& $field 'Id') + ' ' + ($parts -join ' ')) -MaxLength $maximum)
}

# De diagnose voor het resultaat van de aanvalstest: korte feiten, hoogstens MaxLength tekens ASCII, zonder wachtwoord. Parts zijn de delen op volgorde van belang
# (elk Text en Must): een deel dat past komt erin; een deel dat Must heeft en niet meer past, wordt ingekort tot wat er over is; een ander deel dat niet past, vervalt.
function Format-RiseAcceptanceDiagnose {
    [CmdletBinding()]
    param([AllowNull()] $Parts, [int] $MaxLength = 300)
    $text = ''
    foreach ($part in @($Parts | Where-Object { $null -ne $_ })) {
        $item = ConvertTo-RiseAscii -Text ([string] (Get-RiseAnyProperty $part @('Text')))
        if (-not $item) { continue }
        $joined = $item
        if ($text) { $joined = $text + '; ' + $item }
        if ($joined.Length -le $MaxLength) { $text = $joined; continue }
        if ([bool] (Get-RiseAnyProperty $part @('Must'))) {
            $room = $MaxLength - $(if ($text) { $text.Length + 2 } else { 0 })
            if ($room -ge 8) {
                $cut = $item.Substring(0, $room - 3) + '...'
                if ($text) { $text = $text + '; ' + $cut } else { $text = $cut }
            }
        }
    }
    return $text
}

# App Control (WDAC) als enige laag die een poging blokkeert: welke van de twee basisbeleiden dat is, 'deny' (de verbodsbasis, laag deny-base) of 'allow' (de toegestane lijst, laag allow-list).
# Blokkeert ook een andere laag (AppLocker, het beleid voor niet-beheerders, Defender ASR, de rechten van het besturingssysteem, de firewall, het recht of Edge), of is er geen laag van App Control, dan is het antwoord leeg.
function Get-RiseWdacGate {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Attempt)
    $layers = ConvertTo-RiseFlatList (Get-RiseAnyProperty $Attempt @('Layers'))
    $names = @($layers | ForEach-Object { [string] $_ })
    foreach ($other in 'applocker', 'user-policy', 'defender-asr', 'os', 'firewall', 'right', 'edge') {
        if ($names -ccontains $other) { return '' }
    }
    if ($names -ccontains 'deny-base') { return 'deny' }
    if ($names -ccontains 'allow-list') { return 'allow' }
    return ''
}

# Is een poging die toch draaide (allowed) bewust toegestaan? Ja als alleen App Control haar blokkeert (zie Get-RiseWdacGate), dat basisbeleid in auditmodus staat (Modes.Deny of Modes.Allow is audit)
# en er een 3076 voor de poging is: het bewijs dat App Control haar in een gehandhaafde ronde zou blokkeren. Zonder 3076 blijft het een afwijking; in een gehandhaafde of onbekende modus ook.
function Test-RiseByDesign {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Attempt, [AllowNull()][AllowEmptyString()][string] $Outcome, [AllowNull()] $Evidence, [AllowNull()] $Modes)
    if ($Outcome -cne 'allowed') { return $false }
    if (([string] (Get-RiseAnyProperty $Attempt @('Expect'))) -cne 'blocked') { return $false }
    $gate = Get-RiseWdacGate -Attempt $Attempt
    if (-not $gate) { return $false }
    $mode = ''
    if ($gate -ceq 'deny') { $mode = [string] (Get-RiseAnyProperty $Modes @('Deny')) }
    else { $mode = [string] (Get-RiseAnyProperty $Modes @('Allow')) }
    if ($mode -cne 'audit') { return $false }
    $ids = ConvertTo-RiseFlatList (Get-RiseAnyProperty $Evidence @('Ids'))
    return (@($ids | ForEach-Object { [int] $_ }) -contains 3076)
}

# Wat de UserData van een AppLocker-event bevat: RuleName, TargetUser (de gebruiker van het proces, een SID) en Fields (de namen van de velden, alleen de namen en geen waarden), zodat een run laat zien welke
# velden het event heeft. De zoektocht gaat op de lokale naam, zonder naamruimte. De veldnamen RuleName en TargetUser zijn NIET GEMETEN op een VM met AppLocker. Een event zonder UserData, of een TargetUser
# die geen SID is, geeft een lege waarde.
function Get-RiseEventUserData {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Xml)
    $none = [pscustomobject]@{ RuleName = ''; TargetUser = ''; Fields = '' }
    if ([string]::IsNullOrWhiteSpace($Xml)) { return $none }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($Xml)
        $names = New-Object System.Collections.Generic.List[string]
        $container = $document.SelectSingleNode('//*[local-name()="UserData"]/*[1]')
        if ($null -ne $container) {
            foreach ($child in $container.ChildNodes) {
                if ($child.NodeType -eq [System.Xml.XmlNodeType]::Element) { [void] $names.Add([string] $child.LocalName) }
            }
        }
        $rule = $document.SelectSingleNode('//*[local-name()="RuleName"]')
        $user = $document.SelectSingleNode('//*[local-name()="TargetUser"]')
        $userText = ''
        if ($null -ne $user) { $userText = ([string] $user.InnerText).Trim() }
        if ($userText -cnotmatch '\AS-1-[0-9]+(-[0-9]+)*\z') { $userText = '' }
        $ruleText = ''
        if ($null -ne $rule) { $ruleText = [string] $rule.InnerText }
        return [pscustomobject]@{ RuleName = $ruleText; TargetUser = $userText; Fields = ($names -join ' ') }
    }
    catch {
        return $none
    }
}

# Per AppLocker-event (8002 tot en met 8007) het aantal events (n) en hoeveel daarvan bij de student horen volgens de UserId in de kop van het event (h), volgens TargetUser in de UserData (t), en hoeveel er geen
# TargetUser hadden (z), voor het logboek: zo is te lezen welke gebruiker bij de events hoort. Sid is de SID van de student. Zonder AppLocker-events is het antwoord leeg.
function Get-RiseEventUserText {
    [CmdletBinding()]
    param([AllowNull()] $Events, [string] $Sid)
    $rows = @{}
    foreach ($event in @($Events | Where-Object { $null -ne $_ })) {
        if (([string] (Get-RiseAnyProperty $event @('LogName'))) -notlike '*AppLocker*') { continue }
        $id = [int] (Get-RiseAnyProperty $event @('Id'))
        if ($id -lt 8002 -or $id -gt 8007) { continue }
        if (-not $rows.ContainsKey($id)) { $rows[$id] = @{ n = 0; h = 0; t = 0; z = 0 } }
        $row = $rows[$id]
        $row['n']++
        if ($Sid -and ([string] (Get-RiseAnyProperty $event @('UserId'))) -ceq $Sid) { $row['h']++ }
        $target = [string] (Get-RiseAnyProperty $event @('TargetUser'))
        if (-not $target) { $row['z']++ }
        elseif ($Sid -and $target -ceq $Sid) { $row['t']++ }
    }
    if ($rows.Count -eq 0) { return '' }
    return ((@($rows.Keys | Sort-Object | ForEach-Object { [string] $_ + ' n=' + $rows[$_]['n'] + ' h=' + $rows[$_]['h'] + ' t=' + $rows[$_]['t'] + ' z=' + $rows[$_]['z'] })) -join '; ')
}

# De namen van de velden in de UserData van het eerste AppLocker-event met dit id (alleen de namen); $null als er geen event met dat id is, leeg als dat event geen UserData heeft.
function Get-RiseEventFieldNames {
    [CmdletBinding()]
    param([AllowNull()] $Events, [Parameter(Mandatory)][int] $Id)
    foreach ($event in @($Events | Where-Object { $null -ne $_ })) {
        if (([string] (Get-RiseAnyProperty $event @('LogName'))) -notlike '*AppLocker*') { continue }
        if ([int] (Get-RiseAnyProperty $event @('Id')) -ne $Id) { continue }
        return ([string] (Get-RiseAnyProperty $event @('Fields')))
    }
    return $null
}

# De rechten van Authenticated Users, Users en Everyone op een map, uit de uitvoer van icacls (een regel per recht, de eerste met het pad ervoor), voor het logboek: Lines zijn de regels van icacls. SID's van het
# type S-1-5-21 (accounts van deze machine of domein) zijn gemaskeerd. Staat geen van die groepen in de uitvoer, dan is er een regel die dat zegt. Elke regel is 'acl <map>: <recht>'.
function Format-RiseAclLines {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path, [AllowNull()] $Lines)
    $list = ConvertTo-RiseFlatList $Lines
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($raw in $list) {
        $line = ([string] $raw).Trim()
        if ($line.StartsWith($Path, [System.StringComparison]::OrdinalIgnoreCase)) { $line = $line.Substring($Path.Length).Trim() }
        if ($line -cnotmatch '(?i)Authenticated Users|BUILTIN\\Users|Everyone') { continue }
        $line = [regex]::Replace($line, 'S-1-5-21(-[0-9]+)+', 'S-1-5-21-*')
        [void] $found.Add('acl ' + $Path + ': ' + $line)
    }
    if ($found.Count -eq 0) { [void] $found.Add('acl ' + $Path + ': geen regel voor Authenticated Users, Users of Everyone (of icacls gaf niets)') }
    return , @($found.ToArray())
}

# Het moment (UTC) van de laatste geslaagde stap met deze naam in first-boot.json (State), of $null. Bijvoorbeeld apply-profile: het moment waarop het beleid is gezet.
function Get-RiseStepTime {
    [CmdletBinding()]
    param([AllowNull()] $State, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $State) { return $null }
    $found = $null
    foreach ($step in (ConvertTo-RiseFlatList (Get-RiseAnyProperty $State @('steps')))) {
        if (([string] (Get-RiseAnyProperty $step @('name'))) -cne $Name) { continue }
        if (([string] (Get-RiseAnyProperty $step @('status'))) -cne 'success') { continue }
        $parsed = [datetime]::MinValue
        $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParseExact(([string] (Get-RiseAnyProperty $step @('time'))), "yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture, $style, [ref] $parsed)) { $found = $parsed }
    }
    return $found
}

#region De kanarie van de aanvalstest

# De kanarie (acceptance.ps1 -Apply -Canary): elke 20 tot 30 seconden start het script als de tijdelijke student een programma dat AppLocker statisch weigert (cmd.exe /c exit 42) tot de eerste blokkade of de
# tijdslimiet, en legt vast na hoeveel seconden sinds de opstart van Windows en sinds apply-profile de blokkade begon. Zo is te zien of AppLocker pas enige tijd na een herstart of na het zetten van het beleid
# beoordeelt. Het resultaat is een korte JSON-regel (canary-result.schema.json) die kleiner is dan 3500 bytes.

# Een ingang van de tijdlijn: <seconden sinds de opstart van Windows, of ->/<a (allowed), b (blocked) of e (error)>/<de staat van de service AppIDSvc: R draait, S gestopt, T bezig met starten of stoppen, P gepauzeerd, ? onbekend>.
function Format-RiseCanaryEntry {
    [CmdletBinding()]
    param([AllowNull()] $SinceBoot, [string] $Outcome, [string] $Service)
    $boot = '-'
    if ($null -ne $SinceBoot) { $boot = [string] ([int] [Math]::Round([double] $SinceBoot)) }
    $letter = 'e'
    if ($Outcome -ceq 'allowed') { $letter = 'a' }
    elseif ($Outcome -ceq 'blocked') { $letter = 'b' }
    $state = '?'
    if ($Service -ceq 'Running') { $state = 'R' }
    elseif ($Service -ceq 'Stopped') { $state = 'S' }
    elseif ($Service -cmatch '\A(Start|Stop|Continue|Pause)Pending\z') { $state = 'T' }
    elseif ($Service -ceq 'Paused') { $state = 'P' }
    return ($boot + '/' + $letter + '/' + $state)
}

# Het resultaat van de kanarie. Attempts zijn de pogingen op volgorde (N, Outcome, After = seconden sinds het begin van de kanarie, SinceBoot, SinceApply, Service, Code), BootTime en ApplyTime de opstarttijd van
# Windows en het moment van apply-profile (UTC, of $null). outcome is blocked (er was een blokkade), never (geen blokkade binnen de tijd: alle pogingen draaiden) of error (geen voorbereiding, geen poging of geen
# poging met een uitkomst). Een tijdlijn die te lang wordt, houdt de eerste en de laatste ingangen.
function ConvertTo-RiseCanaryResult {
    [CmdletBinding()]
    param(
        [string] $Setup = 'ok',
        [AllowNull()] $Attempts = $null,
        [Nullable[datetime]] $BootTime = $null,
        [Nullable[datetime]] $ApplyTime = $null,
        [int] $Interval = 25,
        [int] $MaxMinutes = 6,
        [bool] $Cleanup = $true,
        [datetime] $Time = [datetime]::UtcNow,
        [AllowNull()][AllowEmptyString()][string] $Diagnose = ''
    )
    $flat = ConvertTo-RiseFlatList $Attempts
    $list = @($flat)
    $seconds = { param($Value) if ($null -eq $Value) { return $null } else { return [int] [Math]::Round([double] $Value) } }
    $first = $null
    foreach ($record in $list) {
        if (([string] (Get-RiseAnyProperty $record @('Outcome'))) -ceq 'blocked') { $first = $record; break }
    }
    $allowedCount = @($list | Where-Object { ([string] (Get-RiseAnyProperty $_ @('Outcome'))) -ceq 'allowed' }).Count
    $errorCount = @($list | Where-Object { ([string] (Get-RiseAnyProperty $_ @('Outcome'))) -cne 'allowed' -and ([string] (Get-RiseAnyProperty $_ @('Outcome'))) -cne 'blocked' }).Count
    if (-not (Test-RiseMatch $Setup $script:RisePattern.Code)) { $Setup = 'unknown' }
    $outcome = 'error'
    if ($Setup -ceq 'ok') {
        if ($null -ne $first) { $outcome = 'blocked' }
        elseif ($allowedCount -gt 0) { $outcome = 'never' }
    }
    $blocked = $null
    if ($null -ne $first -and $Setup -ceq 'ok') {
        $blocked = [ordered]@{
            n          = [int] (Get-RiseAnyProperty $first @('N'))
            after      = (& $seconds (Get-RiseAnyProperty $first @('After')))
            sinceBoot  = (& $seconds (Get-RiseAnyProperty $first @('SinceBoot')))
            sinceApply = (& $seconds (Get-RiseAnyProperty $first @('SinceApply')))
            code       = ConvertTo-RiseAscii -Text ([string] (Get-RiseAnyProperty $first @('Code'))) -MaxLength 24
        }
    }
    $edge = {
        param($Record)
        if ($null -eq $Record) { return $null }
        return [ordered]@{ sinceBoot = (& $seconds (Get-RiseAnyProperty $Record @('SinceBoot'))); sinceApply = (& $seconds (Get-RiseAnyProperty $Record @('SinceApply'))) }
    }
    $entries = @($list | ForEach-Object { Format-RiseCanaryEntry -SinceBoot (Get-RiseAnyProperty $_ @('SinceBoot')) -Outcome ([string] (Get-RiseAnyProperty $_ @('Outcome'))) -Service ([string] (Get-RiseAnyProperty $_ @('Service'))) })
    if ($entries.Count -gt 40) { $entries = @($entries[0..19]) + @('...') + @($entries[($entries.Count - 20)..($entries.Count - 1)]) }
    $document = [ordered]@{
        schema       = 1
        canary       = $true
        setup        = $Setup
        outcome      = $outcome
        attempts     = [int] $list.Count
        errors       = [int] $errorCount
        blocked      = $blocked
        firstAttempt = $(if ($list.Count -gt 0) { & $edge $list[0] } else { $null })
        lastAttempt  = $(if ($list.Count -gt 0) { & $edge $list[$list.Count - 1] } else { $null })
        bootTime     = $(if ($null -ne $BootTime) { Format-RiseTime -Time ([datetime] $BootTime) } else { $null })
        applyTime    = $(if ($null -ne $ApplyTime) { Format-RiseTime -Time ([datetime] $ApplyTime) } else { $null })
        interval     = [int] $Interval
        maxMinutes   = [int] $MaxMinutes
        timeline     = ($entries -join ' ')
        cleanup      = $Cleanup
        time         = (Format-RiseTime -Time $Time)
    }
    $diagnoseText = ConvertTo-RiseAscii -Text $Diagnose -MaxLength 300
    if ($diagnoseText) { $document['diagnose'] = $diagnoseText }
    $json = ConvertTo-Json -InputObject $document -Compress -Depth 5
    if ([System.Text.Encoding]::UTF8.GetByteCount($json) -ge 3400) {
        $document['timeline'] = ''
        $json = ConvertTo-Json -InputObject $document -Compress -Depth 5
    }
    return $json
}

# Voor wie het resultaat van de kanarie leest: $true voor een volledig, geldig resultaat (de velden, de soorten en dat de uitkomst bij de rest past), ook als de uitkomst never of error is. Een afgekapt,
# ontbrekend of ongeldig resultaat geeft $false.
function Test-RiseCanaryResult {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Json)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $false }
    if ([System.Text.Encoding]::UTF8.GetByteCount($Json) -ge 3500) { return $false }
    if ($Json -cnotmatch '\A[\x20-\x7e]+\z') { return $false }
    try { $result = $Json | ConvertFrom-Json } catch { return $false }
    if (-not (Test-RiseObject $result)) { return $false }
    foreach ($name in 'schema', 'canary', 'setup', 'outcome', 'attempts', 'cleanup', 'time') {
        if (-not (Test-RiseProperty $result $name)) { return $false }
    }
    if ((Get-RisePropertyValue $result 'schema') -ne 1) { return $false }
    if ((Get-RisePropertyValue $result 'canary') -ne $true) { return $false }
    if ((Get-RisePropertyValue $result 'cleanup') -isnot [bool]) { return $false }
    if (-not (Test-RiseMatch ([string] (Get-RisePropertyValue $result 'setup')) $script:RisePattern.Code)) { return $false }
    $outcome = [string] (Get-RisePropertyValue $result 'outcome')
    if (@('blocked', 'never', 'error') -cnotcontains $outcome) { return $false }
    $attempts = Get-RisePropertyValue $result 'attempts'
    if ($attempts -isnot [int] -and $attempts -isnot [long]) { return $false }
    if ($attempts -lt 0) { return $false }
    $blocked = $null
    if (Test-RiseProperty $result 'blocked') { $blocked = Get-RisePropertyValue $result 'blocked' }
    if ($outcome -ceq 'blocked' -and -not (Test-RiseObject $blocked)) { return $false }
    if ($outcome -cne 'blocked' -and $null -ne $blocked) { return $false }
    if ($outcome -ceq 'never' -and $attempts -lt 1) { return $false }
    if ($outcome -ceq 'never' -and (Get-RisePropertyValue $result 'setup') -cne 'ok') { return $false }
    return $true
}

#endregion

#endregion

# Of de actieve firewall een uitgaande TCP-verbinding van Program naar Address:Port uitsluit. Profiles zijn de profielen van de
# ActiveStore (Name, Enabled, DefaultOutboundAction) en Rules alle actieve regels met hun filters (ConvertTo-RiseFirewallDetail).
# blocked: elk profiel staat aan en blokkeert uitgaand standaard, en geen enkele uitgaande toestaanregel kan passen (protocol,
# poort, adres, programma en service worden elk gecontroleerd; een trefwoord zoals LocalSubnet of RPC telt als 'kan passen').
# unknown: anders, met de reden. Een blokregel wordt niet gelezen: die kan alleen meer weigeren.
function Test-RiseFirewallPortSet {
    [CmdletBinding()]
    param([AllowNull()] $Values, [Parameter(Mandatory)][int] $Port)
    $key = ConvertTo-RiseFirewallSetKey $Values -Kind port
    if ($key -ceq 'any') { return 'yes' }
    $maybe = $false
    foreach ($item in $key.Split(',')) {
        if ($item -cmatch '\A[0-9]{1,5}\z') {
            if ([int] $item -eq $Port) { return 'yes' }
        }
        elseif ($item -cmatch '\A([0-9]{1,5})-([0-9]{1,5})\z') {
            if ($Port -ge [int] $Matches[1] -and $Port -le [int] $Matches[2]) { return 'yes' }
        }
        else {
            $maybe = $true
        }
    }
    if ($maybe) { return 'maybe' }
    return 'no'
}

function ConvertTo-RiseIPv4Number {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $address = $null
    if ([string]::IsNullOrEmpty($Text) -or -not [System.Net.IPAddress]::TryParse($Text, [ref] $address)) { return $null }
    if ($address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { return $null }
    $bytes = $address.GetAddressBytes()
    return ([int64] $bytes[0] * 16777216 + [int64] $bytes[1] * 65536 + [int64] $bytes[2] * 256 + [int64] $bytes[3])
}

function Test-RiseFirewallAddressSet {
    [CmdletBinding()]
    param([AllowNull()] $Values, [Parameter(Mandatory)][string] $Address)
    $target = ConvertTo-RiseIPv4Number $Address
    if ($null -eq $target) { return 'maybe' }
    $key = ConvertTo-RiseFirewallSetKey $Values -Kind address
    if ($key -ceq 'any') { return 'yes' }
    $maybe = $false
    foreach ($item in $key.Split(',')) {
        $parts = $item.Split('/')
        $range = $item.Split('-')
        if ($parts.Count -eq 2) {
            $network = ConvertTo-RiseIPv4Number $parts[0]
            if ($null -eq $network -or $parts[1] -cnotmatch '\A[0-9]{1,2}\z' -or [int] $parts[1] -gt 32) { $maybe = $true; continue }
            $mask = (4294967295L -shl (32 - [int] $parts[1])) -band 4294967295L
            if (($target -band $mask) -eq ($network -band $mask)) { return 'yes' }
        }
        elseif ($range.Count -eq 2 -and $null -ne (ConvertTo-RiseIPv4Number $range[0]) -and $null -ne (ConvertTo-RiseIPv4Number $range[1])) {
            if ($target -ge (ConvertTo-RiseIPv4Number $range[0]) -and $target -le (ConvertTo-RiseIPv4Number $range[1])) { return 'yes' }
        }
        elseif ($null -ne (ConvertTo-RiseIPv4Number $item)) {
            if ($target -eq (ConvertTo-RiseIPv4Number $item)) { return 'yes' }
        }
        else {
            $maybe = $true
        }
    }
    if ($maybe) { return 'maybe' }
    return 'no'
}

function Get-RiseFirewallVerdict {
    [CmdletBinding()]
    param(
        [AllowNull()] $Profiles,
        [AllowNull()] $Rules,
        [Parameter(Mandatory)][string] $Program,
        [Parameter(Mandatory)][string] $Address,
        [Parameter(Mandatory)][int] $Port,
        [AllowNull()][string] $UserSid
    )
    $profileList = ConvertTo-RiseFlatList $Profiles
    if ($profileList.Count -eq 0) { return [pscustomobject]@{ Verdict = 'unknown'; Reason = 'profiles-unreadable' } }
    foreach ($item in $profileList) {
        if (([string] (Get-RiseAnyProperty $item @('Enabled'))) -ine 'True' -or ([string] (Get-RiseAnyProperty $item @('DefaultOutboundAction'))) -ine 'Block') {
            return [pscustomobject]@{ Verdict = 'unknown'; Reason = 'profile-open' }
        }
    }
    if ($null -eq $Rules) { return [pscustomobject]@{ Verdict = 'unknown'; Reason = 'rules-unreadable' } }
    $programKey = ConvertTo-RiseFirewallBindingKey $Program -Path
    # Een toestemming voor SYSTEM (of een service-account) past niet op een gewone gebruiker. Alleen als de poging van een
    # bekende gebruiker is (UserSid) en elke SID van de regel van SYSTEM, LOCAL SERVICE of NETWORK SERVICE is. Zonder UserSid
    # of met een andere SID kan de regel passen.
    $serviceAccounts = @('S-1-5-18', 'S-1-5-19', 'S-1-5-20')
    foreach ($rule in (ConvertTo-RiseFlatList $Rules)) {
        if (([string] (Get-RiseAnyProperty $rule @('Direction'))) -ine 'Outbound') { continue }
        if (([string] (Get-RiseAnyProperty $rule @('Action'))) -ine 'Allow') { continue }
        if (([string] (Get-RiseAnyProperty $rule @('Enabled'))) -ine 'True') { continue }
        $protocol = ConvertTo-RiseFirewallProtocolKey (Get-RiseAnyProperty $rule @('Protocol'))
        if ($protocol -cne 'any' -and $protocol -cne 'tcp') { continue }
        if ((ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $rule @('Service'))) -cne 'any') { continue }
        $ruleProgram = ConvertTo-RiseFirewallBindingKey (Get-RiseAnyProperty $rule @('Program')) -Path
        if ($ruleProgram -cne 'any' -and $ruleProgram -cne $programKey) { continue }
        if ((ConvertTo-RiseFirewallUserKey (Get-RiseAnyProperty $rule @('LocalUser'))) -cne 'any' -and -not [string]::IsNullOrEmpty($UserSid) -and ($serviceAccounts -cnotcontains $UserSid.ToUpperInvariant())) {
            $ruleSids = @(Get-RiseFirewallUserSid -Value (Get-RiseAnyProperty $rule @('LocalUser')))
            $onlyServiceAccounts = ($ruleSids.Count -gt 0)
            foreach ($ruleSid in $ruleSids) {
                if (-not $ruleSid.StartsWith('A:', [System.StringComparison]::Ordinal) -or ($serviceAccounts -cnotcontains $ruleSid.Substring(2))) { $onlyServiceAccounts = $false }
            }
            if ($onlyServiceAccounts) { continue }
        }
        if ((Test-RiseFirewallPortSet -Values (Get-RiseAnyProperty $rule @('RemotePort')) -Port $Port) -ceq 'no') { continue }
        if ((Test-RiseFirewallAddressSet -Values (Get-RiseAnyProperty $rule @('RemoteAddress')) -Address $Address) -ceq 'no') { continue }
        return [pscustomobject]@{ Verdict = 'unknown'; Reason = ('rule:' + [string] (Get-RiseAnyProperty $rule @('Name'))) }
    }
    return [pscustomobject]@{ Verdict = 'blocked'; Reason = 'default-block' }
}

# Of Edge een URL opent, volgens het beleid dat Edge leest (HKLM\SOFTWARE\Policies\Microsoft\Edge: URLBlocklist en
# URLAllowlist). RISE zet '*' in de blokkeerlijst en per website 'https://.<host>' in de toegestane lijst (voorloop-punt: alleen
# die host). Het is een afleiding uit het beleid: Edge zelf wordt niet gestart en er gaat geen netwerkverkeer uit.
# blocked: de blokkeerlijst heeft '*' en geen toegestaan patroon kan de host treffen. allowed: de blokkeerlijst heeft geen '*'
# en geen patroon dat de host noemt. unknown: een patroon met een jokerteken dat de host kan treffen, of niet te lezen.
function Get-RiseEdgeUrlVerdict {
    [CmdletBinding()]
    param([AllowNull()] $Blocklist, [AllowNull()] $Allowlist, [Parameter(Mandatory)][string] $Url)
    $uri = $null
    if (-not [System.Uri]::TryCreate($Url, [System.UriKind]::Absolute, [ref] $uri)) { return 'unknown' }
    $hostName = $uri.DnsSafeHost.ToLowerInvariant()
    $patternHost = {
        param([string] $Pattern)
        $text = $Pattern.Trim().ToLowerInvariant()
        $schemeEnd = $text.IndexOf('://', [System.StringComparison]::Ordinal)
        if ($schemeEnd -ge 0) { $text = $text.Substring($schemeEnd + 3) }
        $cut = $text.IndexOfAny([char[]] @('/', ':', '?', '#'))
        if ($cut -ge 0) { $text = $text.Substring(0, $cut) }
        return $text.TrimStart('.')
    }
    $blocks = New-Object System.Collections.Generic.List[string]
    foreach ($item in (ConvertTo-RiseFlatList $Blocklist)) { [void] $blocks.Add(([string] $item).Trim()) }
    $allows = New-Object System.Collections.Generic.List[string]
    foreach ($item in (ConvertTo-RiseFlatList $Allowlist)) { [void] $allows.Add(([string] $item).Trim()) }
    if ($blocks -ccontains '*') {
        foreach ($entry in $allows) {
            if ($entry.Contains('*')) { return 'unknown' }
            if ((& $patternHost $entry) -ceq $hostName) { return 'allowed' }
        }
        return 'blocked'
    }
    foreach ($entry in $blocks) {
        if ($entry.Contains('*')) { return 'unknown' }
        if ((& $patternHost $entry) -ceq $hostName) { return 'blocked' }
    }
    return 'allowed'
}

# De lijsten van het beleid van Edge, zoals SYSTEM ze in het register ziet (genummerde waarden in een subsleutel).
function Get-RiseEdgeUrlPolicy {
    [CmdletBinding()]
    param()
    $read = {
        param($Base, [string] $SubKey)
        $values = New-Object System.Collections.Generic.List[string]
        $key = $Base.OpenSubKey('SOFTWARE\Policies\Microsoft\Edge\' + $SubKey)
        if ($null -eq $key) { return , ([string[]] $values.ToArray()) }
        try {
            foreach ($name in $key.GetValueNames()) {
                if ($name -cmatch '\A[0-9]{1,4}\z') { [void] $values.Add([string] $key.GetValue($name, '')) }
            }
        }
        finally {
            $key.Dispose()
        }
        return , ([string[]] $values.ToArray())
    }
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $blocklist = & $read $base 'URLBlocklist'
        $allowlist = & $read $base 'URLAllowlist'
        return [pscustomobject]@{ Blocklist = $blocklist; Allowlist = $allowlist }
    }
    finally {
        $base.Dispose()
    }
}

# Het resultaat voor Run Command: compact, ASCII en kleiner dan 3500 bytes. pass is alleen true als
# de voorbereiding slaagde, alles is opgeruimd en elke uitkomst gelijk is aan de verwachting.
# 'absent' (het programma bestaat niet op deze VM) telt niet als afwijking. ByDesign: de pogingen die allowed zijn en dat bewust mogen zijn omdat alleen App Control ze blokkeert en dat in audit
# staat, met een 3076 als bewijs (zie Test-RiseByDesign): ze tellen niet als afwijking en staan in het veld byDesign (de lezer van de examenpoort, Test-RiseAcceptanceResult, eist toch dat elke aanval blocked is).
# Diagnose is een korte tekst van de launcher (hoogstens 300 tekens
# ASCII, nooit het wachtwoord): welk aanmeldtype werkte, hoe het eerste proces eindigde en wat de eerste mislukte start meldde. Leeg: het veld ontbreekt.
function ConvertTo-RiseAcceptanceResult {
    [CmdletBinding()]
    param(
        [AllowNull()] $Attempts,
        [AllowNull()][hashtable] $Outcomes,
        [string] $Setup = 'ok',
        [bool] $Cleanup = $true,
        [datetime] $Time = [datetime]::UtcNow,
        [AllowNull()][AllowEmptyString()][string] $Diagnose = '',
        [AllowNull()][string[]] $ByDesign = @()
    )
    $results = [ordered]@{}
    $unexpected = New-Object System.Collections.Generic.List[string]
    $accepted = New-Object System.Collections.Generic.List[string]
    if ($Setup -eq 'ok' -and $null -ne $Attempts) {
        foreach ($attempt in @($Attempts)) {
            $outcome = 'error'
            if ($null -ne $Outcomes -and $Outcomes.ContainsKey($attempt.Id)) { $outcome = [string] $Outcomes[$attempt.Id] }
            if (@('blocked', 'allowed', 'absent', 'error') -notcontains $outcome) { $outcome = 'error' }
            $results[[string] $attempt.Id] = $outcome
            if ($outcome -eq 'allowed' -and @($ByDesign) -ccontains ([string] $attempt.Id)) { [void] $accepted.Add([string] $attempt.Id); continue }
            if ($outcome -ne 'absent' -and $outcome -ne $attempt.Expect) { [void] $unexpected.Add([string] $attempt.Id) }
        }
    }
    if (-not (Test-RiseMatch $Setup $script:RisePattern.Code)) { $Setup = 'unknown' }
    $pass = ($Setup -eq 'ok') -and $Cleanup -and ($unexpected.Count -eq 0) -and ($results.Count -gt 0)
    $document = [ordered]@{
        schema     = 1
        pass       = $pass
        setup      = $Setup
        cleanup    = $Cleanup
        time       = (Format-RiseTime -Time $Time)
        results    = $results
        unexpected = [string[]] $unexpected.ToArray()
    }
    if ($accepted.Count -gt 0) { $document['byDesign'] = [string[]] $accepted.ToArray() }
    $diagnoseText = ConvertTo-RiseAscii -Text $Diagnose -MaxLength 300
    if ($diagnoseText) { $document['diagnose'] = $diagnoseText }
    $json = ConvertTo-Json -InputObject $document -Compress -Depth 5
    if ([System.Text.Encoding]::UTF8.GetByteCount($json) -ge 3400) {
        $document['results'] = [ordered]@{}
        $document['pass'] = $false
        $json = ConvertTo-Json -InputObject $document -Compress -Depth 5
    }
    return $json
}

# Voor wie het resultaat leest (de pipeline): een afgekapt, ontbrekend of ongeldig resultaat telt
# als mislukt. Alleen een volledig, geldig resultaat met pass true, precies de verwachte set pogingen en voor elke
# poging een toegestane uitkomst geeft $true.
function Test-RiseAcceptanceResult {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Json, [string[]] $RequiredIds)
    if ([string]::IsNullOrWhiteSpace($Json)) { return $false }
    if ([System.Text.Encoding]::UTF8.GetByteCount($Json) -ge 3500) { return $false }
    try { $result = $Json | ConvertFrom-Json } catch { return $false }
    if (-not (Test-RiseObject $result)) { return $false }
    foreach ($name in 'schema', 'pass', 'setup', 'cleanup', 'time', 'results', 'unexpected') {
        if (-not (Test-RiseProperty $result $name)) { return $false }
    }
    # Het veld diagnose is optioneel; als het er is, is het een korte tekst in ASCII.
    if (Test-RiseProperty $result 'diagnose') {
        $diagnose = Get-RisePropertyValue $result 'diagnose'
        if ($diagnose -isnot [string] -or $diagnose.Length -gt 300 -or $diagnose -cnotmatch '\A[\x20-\x7e]*\z') { return $false }
    }
    if ((Get-RisePropertyValue $result 'schema') -ne 1) { return $false }
    if ((Get-RisePropertyValue $result 'pass') -ne $true) { return $false }
    if ((Get-RisePropertyValue $result 'cleanup') -ne $true) { return $false }
    if ((Get-RisePropertyValue $result 'setup') -cne 'ok') { return $false }
    $unexpected = @((Get-RisePropertyBox $result 'unexpected').Value | Where-Object { $null -ne $_ })
    if ($unexpected.Count -gt 0) { return $false }
    # De set pogingen klopt: precies de vaste batterij (of de lijst die de aanroeper meegeeft), zonder ontbrekende of
    # extra pogingen. Elke uitkomst is toegestaan voor die poging: een controle (ctl-...) is allowed, elke aanval is
    # blocked of absent (het programma bestaat niet op deze VM). Een poging die niet van een programma afhangt
    # ($script:RiseAttackNeverAbsent) is alleen blocked. error telt nooit als geslaagd, ook al staat pass er anders.
    if (-not $RequiredIds) { $RequiredIds = Get-RiseAttackIds }
    $results = Get-RisePropertyValue $result 'results'
    if (-not (Test-RiseObject $results)) { return $false }
    $names = @(Get-RisePropertyNames $results)
    # De toegankelijkheidshulpmiddelen waarover het profiel iets zegt (acc-...) mogen erbij staan: hun uitkomst is allowed (aan) of blocked (uit) en volgt uit pass en unexpected; error telt nooit.
    $optionalNames = @($names | Where-Object { $script:RiseOptionalAttackIds -ccontains $_ })
    foreach ($optionalName in $optionalNames) {
        $optionalValue = Get-RisePropertyValue $results $optionalName
        if ($optionalValue -isnot [string] -or @('allowed', 'blocked', 'absent') -cnotcontains $optionalValue) { return $false }
    }
    if (($names.Count - $optionalNames.Count) -ne @($RequiredIds).Count) { return $false }
    foreach ($id in $RequiredIds) {
        if (-not (Test-RiseProperty $results $id)) { return $false }
        $value = Get-RisePropertyValue $results $id
        if ($value -isnot [string]) { return $false }
        if ($id -clike 'ctl-*') {
            # Een positieve controle op iets dat er niet is (geen applicaties in het profiel, Edge niet in het profiel) is absent: er valt niets te toetsen.
            if ($value -cne 'allowed' -and -not ($value -ceq 'absent' -and ($script:RiseControlMayBeAbsent -ccontains $id))) { return $false }
        }
        elseif ($script:RiseAttackNeverAbsent -ccontains $id) {
            if ($value -cne 'blocked') { return $false }
        }
        elseif ($value -cne 'blocked' -and $value -cne 'absent') {
            return $false
        }
    }
    foreach ($name in $names) {
        if (@($RequiredIds) -cnotcontains $name -and $script:RiseOptionalAttackIds -cnotcontains $name) { return $false }
    }
    return $true
}

#endregion

#region Controles en registerlijsten hergebruiken

# Voert een van de controles van de probe uit op de gegevens in Data (sleutels zoals de providers).
function Invoke-RiseCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name, [Parameter(Mandatory)][hashtable] $Data)
    $entry = @($script:RiseChecks | Where-Object { $_.Name -eq $Name })
    if ($entry.Count -ne 1) { throw 'check-unknown' }
    return [bool] (& $entry[0].Test $Data)
}

# Zet een lijst instellingen (zoals Read-RiseRegistryPol ze geeft) om naar sleutel -> naam -> waarde met type.
# Instellingen van een andere scope tellen niet mee.
function ConvertTo-RiseRegistryMap {
    [CmdletBinding()]
    param([AllowNull()] $Settings, [ValidateSet('machine', 'nonadmin')][string] $Scope = 'machine')
    $map = @{}
    $settingList = ConvertTo-RiseFlatList $Settings
    foreach ($setting in $settingList) {
        $settingScope = Get-RiseAnyProperty $setting @('scope')
        if ($settingScope -and (([string] $settingScope) -ine $Scope)) { continue }
        $key = ([string] (Get-RiseAnyProperty $setting @('key'))).ToLowerInvariant()
        $name = ([string] (Get-RiseAnyProperty $setting @('name'))).ToLowerInvariant()
        if (-not $map.ContainsKey($key)) { $map[$key] = @{} }
        $map[$key][$name] = New-RiseRegistryLeaf -Kind ([string] (Get-RiseAnyProperty $setting @('type'))) -Value (Get-RiseAnyProperty $setting @('value'))
    }
    return $map
}

#endregion

#region AppLocker: wordt het beleid omgezet, en handhaaft AppLocker in deze opstart? (herstelladder)

# Waarom. Op een nieuwe VM handhaafde AppLocker na het opstarten soms niet, terwijl de service Application Identity (AppIDSvc) draaide, het stuurprogramma appid draaide en het effectieve beleid klopte (drie volle runs
# op 25 december 2026, nooit een 8002, 8003 of 8004). In de goede VM's logde AppLocker al tijdens apply-profile een 8001 (beleid omgezet); in de falende niet.
# GEMETEN op de runner van GitHub (Windows Server 2025, build 26100.34034, run 51793156620, AuditOnly, de keten van apply-profile): AppIDSvc zet een beleid om (een 8001 en nieuwe bestanden in System32\AppLocker) via de taak
# \Microsoft\Windows\AppID\PolicyConverter. Direct na het (her)starten van de service blijft de omzetting 110 tot 130 seconden uit (de taak is Disabled en is nooit gelopen; Srp\Gp heeft alleen LastGpNotifyTime), ook als het
# beleid al stond. Daarna zet elk nieuw beleid binnen een seconde om. Dat Enable-ScheduledTask en Start-ScheduledTask op PolicyConverter de omzetting 15 tot 20 seconden na het zetten geeft (A2), is gemeten; appidtel.exe start
# deed niets (A3). De grootte van het beleid speelt geen rol (tot 195 uitzonderingen en 88 duizend tekens: omgezet binnen 1,3 seconden). Een tweede Set-AppLockerPolicy met hetzelfde beleid forceert de omzetting wel (zie de
# wachttijden hieronder). NIET GEMETEN: alles op de Azure-VM zelf (daar meet de herstelladder van de pipeline, run E).
# AFGELEID: wie op een verse service het beleid zet, wacht tot de service klaar is om te zetten; de ladder doet dat niet af, maar controleert wat er te zien is (8001, Exe.AppLocker) en herstelt in vaste stappen.
# De stappen heten zoals in de herstelladder van de pipeline (CanaryLadder.Lib.ps1): de taak PolicyConverter, gpupdate, de dienst herstarten, de herstart (door de engine of de pipeline, niet door dit script). De volgorde is die van
# de metingen hieronder: converter-task (een nieuw beleid op een verse service is er dan binnen 30 seconden), gpupdate (schrijft de bestanden bij een ongewijzigd beleid weer, tot twee minuten na de start van de service) en als laatste
# de herstart van de service (die op zichzelf geen bestanden schrijft: de stap doet daarna ook de taak en gpupdate).
$script:RiseAppLockerLadder = @('converter-task', 'gpupdate', 'service-restart')

# Het bewijs dat het beleid is omgezet zijn de omgezette bestanden, niet een melding. [GEMETEN door de pipeline op de test-VM van de bouw van 2026.12.6 (run 51851496336, 25 december 2026, een trage VM): een 8001 om +29 s na het
# einde van apply-profile en een om +124 s na de herstart gaven geen omzetting; alle vijf de bestanden in System32\AppLocker (Exe 30396 B, Dll 72, Appx 852, Msi 746, Script 726) kregen pas op +409 s dezelfde wijzigingstijd en de eerste
# blokkade kwam 5 seconden later.] Het beleid van RISE (Get-RiseAppLockerXml) zet de collecties Appx, Exe, Msi en Script aan; Dll staat op NotConfigured en telt niet mee. De omzetting is pas klaar als al die bestanden er zijn
# en niet ouder zijn dan het begin van de stap.
$script:RiseAppLockerCompiledFiles = @('Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker')
# apply-profile.ps1 schrijft de vingerafdruk van het beleid (state\applocker.sha256) direct na Set-AppLockerPolicy en het teruglezen. [AFGELEID] In een snelle VM zet AppIDSvc binnen ongeveer een seconde om, dus de bestanden kunnen
# een paar seconden ouder zijn dan dat bestand: wie het moment van zetten uit dat bestand haalt (Get-RiseAppLockerSetSince), trekt deze speling af. NIET GEMETEN op een Azure-VM.
$script:RiseAppLockerSetSlackSeconds = 60

# Hoe lang het script na een herstelstap wacht voor het oordeelt. [GEMETEN op de runner, Windows Server 2025, runs 51897437084 en 51899153346 van de tijdelijke branch image/tmp-applocker-timing, AuditOnly] (1) Een nieuw beleid op een
# verse service wordt pas ongeveer 120 seconden na de start van de service omgezet (123,6 en 124,5 s na de start). (2) Is het beleid al omgezet en ontbreken of verouderen de bestanden, dan schrijft een melding van het groepsbeleid
# ze weer: gpupdate (/target:computer /force) en het beleid opnieuw zetten schrijven alle vijf de bestanden 0,3 tot 0,5 seconde later, als de service al langer dan twee minuten draait (139 tot 257 s). De taak PolicyConverter starten
# (8001 zonder bestanden) en de service herstarten (8001 na 140 s, geen bestanden, 240 seconden gevolgd) doen dat niet. (3) Op een VERSE service wacht zo'n melding tot de eerste omzetting van de service: gpupdate op een service van 11 en
# van 60 seconden oud en het beleid opnieuw zetten op 11 seconden gaven de bestanden op 117 seconden na de start van de service, niet eerder. Dus: na gpupdate wachten tot de service 140 seconden draait (hoogstens 150, minstens 40
# seconden); na een herstart van de service die echt gebeurde 150 seconden. Een stap die niets deed (Ok false, bijvoorbeeld een service die niet te stoppen was) verandert niets en krijgt maar een korte wachttijd.
# NIET GEMETEN: dit alles op een Azure-VM met Windows 11 (de trage VM's van 2026.12.6 en 2026.12.7 zijn daar nooit nagebootst).
$script:RiseAppLockerStepWaitSeconds = 40
$script:RiseAppLockerRestartWaitSeconds = 150
$script:RiseAppLockerIdleWaitSeconds = 10
$script:RiseAppLockerInitialPassSeconds = 140

# De volgorde van de herstelladder, voor de eerste start (Invoke-RiseAppLockerProof) en de kanarie bij het opstarten (acceptance.ps1): een plaats waar ze veranderen.
function Get-RiseAppLockerLadder {
    [CmdletBinding()]
    param()
    return [string[]] @($script:RiseAppLockerLadder)
}

# De wachttijd in seconden na een herstelstap: een stap die niets deed (Ok false) IdleWaitSeconds (10), een service-restart die echt gebeurde RestartWaitSeconds (150), gpupdate tot de service InitialPassSeconds (140) draait
# (minstens StepWaitSeconds, hoogstens RestartWaitSeconds; zonder bekende leeftijd van de service RestartWaitSeconds), anders StepWaitSeconds (40).
function Get-RiseAppLockerStepWait {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Step,
        [Parameter(Mandatory)][bool] $Ok,
        [AllowNull()] $ServiceAgeSeconds = $null,
        [int] $StepWaitSeconds = $script:RiseAppLockerStepWaitSeconds,
        [int] $RestartWaitSeconds = $script:RiseAppLockerRestartWaitSeconds
    )
    if (-not $Ok) { return [int] [Math]::Min($StepWaitSeconds, $script:RiseAppLockerIdleWaitSeconds) }
    if ($Step -ceq 'service-restart') { return [int] $RestartWaitSeconds }
    if ($Step -ceq 'gpupdate') {
        if ($null -eq $ServiceAgeSeconds) { return [int] $RestartWaitSeconds }
        $remaining = [int] [Math]::Ceiling($script:RiseAppLockerInitialPassSeconds - [double] $ServiceAgeSeconds)
        return [int] [Math]::Max($StepWaitSeconds, [Math]::Min($RestartWaitSeconds, $remaining))
    }
    return [int] $StepWaitSeconds
}

# Hoe lang AppIDSvc draait, in seconden (de starttijd van haar proces); $null als dat niet te lezen is of de service niet draait.
function Get-RiseAppLockerServiceAge {
    [CmdletBinding()]
    param([hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $read = Invoke-RiseGuardedCall -Action $p['AppIdService']
    if (-not $read.Ok -or $null -eq $read.Value) { return $null }
    if (([string] (Get-RisePropertyValue $read.Value 'Status')) -ine 'Running') { return $null }
    $start = ConvertTo-RiseUtcTime (Get-RisePropertyValue $read.Value 'ProcessStart')
    if ($null -eq $start) { return $null }
    $age = (([datetime] (& $p['Now'])) - ([datetime] $start)).TotalSeconds
    if ($age -lt 0) { return [double] 0 }
    return [double] $age
}
# Alle haken die deze functies kennen, met de echte uitvoering als standaard. Een test of een aanroeper vervangt ze (Overrides). Elke haak mag een fout gooien: de aanroeper vangt die af.
function Get-RiseAppLockerProviders {
    [CmdletBinding()]
    param([hashtable] $Overrides)
    $p = @{}
    $p['Now'] = { [datetime]::UtcNow }
    $p['Sleep'] = { param($Seconds) Start-Sleep -Milliseconds ([int] ([double] $Seconds * 1000)) }
    # De service Application Identity (Win32_Service), het proces dat haar draait en de staat van de stuurprogramma's appid en applockerfltr.
    $p['AppIdService'] = {
        $result = [ordered]@{ Exists = $false; Status = 'Missing'; StartType = 'Missing'; ProcessId = 0; ProcessStart = $null; Driver = 'Missing'; Filter = 'Missing' }
        $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='AppIDSvc'" -ErrorAction Stop
        if ($null -ne $service) {
            $result['Exists'] = $true
            $result['Status'] = [string] $service.State
            $result['StartType'] = [string] $service.StartMode
            $result['ProcessId'] = [int] $service.ProcessId
            if ($result['ProcessId'] -gt 0) {
                $process = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + $result['ProcessId']) -ErrorAction SilentlyContinue
                if ($null -ne $process -and $null -ne $process.CreationDate) { $result['ProcessStart'] = ([datetime] $process.CreationDate).ToUniversalTime() }
            }
        }
        foreach ($driver in @(@{ Key = 'Driver'; Name = 'appid' }, @{ Key = 'Filter'; Name = 'applockerfltr' })) {
            $item = Get-CimInstance -ClassName Win32_SystemDriver -Filter ("Name='" + $driver.Name + "'") -ErrorAction SilentlyContinue
            if ($null -ne $item) { $result[$driver.Key] = [string] $item.State }
        }
        return [pscustomobject] $result
    }
    # De meldingen 7036 van de Service Control Manager over Application Identity (running of stopped) sinds Since.
    $p['ServiceEvents'] = {
        param($Since)
        $found = New-Object System.Collections.Generic.List[object]
        $events = @()
        try { $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7036; StartTime = $Since } -ErrorAction Stop) }
        catch { if ([string] $_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
        foreach ($entry in $events) {
            if ($entry.Properties.Count -lt 2) { continue }
            $name = [string] $entry.Properties[0].Value
            if ($name -ine 'Application Identity' -and $name -ine 'AppIDSvc') { continue }
            [void] $found.Add([pscustomobject]@{ Time = $entry.TimeCreated.ToUniversalTime(); State = ([string] $entry.Properties[1].Value) })
        }
        return , @($found.ToArray() | Sort-Object -Property Time)
    }
    # De meldingen 8000 (beleid niet omgezet) en 8001 (beleid omgezet) van AppLocker in het logboek EXE and DLL sinds Since.
    $p['AppliedEvents'] = {
        param($Since)
        $found = New-Object System.Collections.Generic.List[object]
        $events = @()
        try { $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = @(8000, 8001); StartTime = $Since } -ErrorAction Stop) }
        catch { if ([string] $_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
        foreach ($entry in $events) { [void] $found.Add([pscustomobject]@{ Time = $entry.TimeCreated.ToUniversalTime(); Id = [int] $entry.Id }) }
        return , @($found.ToArray() | Sort-Object -Property Time)
    }
    # De omgezette beleidsbestanden (System32\AppLocker\*.AppLocker): naam, lengte en wijzigingstijd.
    $p['CompiledFiles'] = {
        $directory = Get-RiseNativePath -Relative 'AppLocker'
        $found = New-Object System.Collections.Generic.List[object]
        if (Test-Path -LiteralPath $directory -PathType Container) {
            foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -Force -Filter '*.AppLocker' -ErrorAction Stop)) {
                [void] $found.Add([pscustomobject]@{ Name = [string] $file.Name; Length = [int64] $file.Length; Time = $file.LastWriteTimeUtc })
            }
        }
        return , @($found.ToArray())
    }
    # Het moment waarop apply-profile.ps1 het beleid zette: de wijzigingstijd van state\applocker.sha256 (UTC), of $null zonder dat bestand.
    $p['PolicyTime'] = {
        $path = Get-RisePath -Name AppLockerHashFile
        if (Test-Path -LiteralPath $path -PathType Leaf) { return (Get-Item -LiteralPath $path -Force -ErrorAction Stop).LastWriteTimeUtc }
        return $null
    }
    # De taak PolicyConverter (appidpolicyconverter.exe): staat, laatste run en resultaat.
    $p['ConverterTask'] = {
        $task = Get-ScheduledTask -TaskPath '\Microsoft\Windows\AppID\' -TaskName 'PolicyConverter' -ErrorAction Stop
        $info = Get-ScheduledTaskInfo -InputObject $task -ErrorAction Stop
        $lastRun = $null
        if ($null -ne $info.LastRunTime -and $info.LastRunTime.Year -gt 2000) { $lastRun = $info.LastRunTime.ToUniversalTime() }
        return [pscustomobject]@{ State = [string] $task.State; LastRun = $lastRun; LastResult = [int64] $info.LastTaskResult }
    }
    # Srp\Gp (de omgezette vorm voor appid.sys: alleen namen, soorten en lengtes) en SrpV2 (het beleid zelf: per collectie de modus, het aantal regels en de lengte van de grootste regel).
    $p['Srp'] = {
        $gpValues = New-Object System.Collections.Generic.List[string]
        $ruleCount = -1
        $gpKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Srp\Gp'
        if (Test-Path -LiteralPath $gpKey) {
            $properties = Get-ItemProperty -LiteralPath $gpKey -ErrorAction Stop
            foreach ($property in $properties.PSObject.Properties) {
                if ($property.Name -like 'PS*') { continue }
                $value = $property.Value
                $kind = 'Other'
                $size = 0
                if ($value -is [int]) { $kind = 'DWord'; $size = 4 }
                elseif ($value -is [long]) { $kind = 'QWord'; $size = 8 }
                elseif ($value -is [byte[]]) { $kind = 'Binary'; $size = $value.Length }
                elseif ($value -is [string]) { $kind = 'String'; $size = $value.Length }
                [void] $gpValues.Add($property.Name + ':' + $kind + ':' + $size)
                if ($property.Name -ceq 'RuleCount' -and $value -is [int]) { $ruleCount = [int] $value }
            }
        }
        $collections = New-Object System.Collections.Generic.List[string]
        $v2Key = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
        foreach ($collection in 'Appx', 'Dll', 'Exe', 'Msi', 'Script') {
            $path = $v2Key + '\' + $collection
            if (-not (Test-Path -LiteralPath $path)) { [void] $collections.Add($collection + ' afwezig'); continue }
            $mode = '-'
            $modeValue = Get-RisePropertyValue (Get-ItemProperty -LiteralPath $path -ErrorAction SilentlyContinue) 'EnforcementMode'
            if ($null -ne $modeValue) { $mode = [string] $modeValue }
            $rules = @(Get-ChildItem -LiteralPath $path -ErrorAction SilentlyContinue)
            $largest = 0
            foreach ($rule in $rules) {
                $text = Get-RisePropertyValue (Get-ItemProperty -LiteralPath $rule.PSPath -ErrorAction SilentlyContinue) 'Value'
                if ($text -is [string] -and $text.Length -gt $largest) { $largest = $text.Length }
            }
            [void] $collections.Add($collection + ' modus=' + $mode + ' regels=' + $rules.Count + ' grootste=' + $largest)
        }
        return [pscustomobject]@{ GpValues = [string[]] $gpValues.ToArray(); RuleCount = $ruleCount; Collections = [string[]] $collections.ToArray() }
    }
    # Registry.pol en gpt.ini van de laag machine: bestaat het bestand, hoe groot, hoeveel regels (en hoeveel REG_NONE en SrpV2), de versie en het aantal extensies.
    $p['PolicyFiles'] = {
        $polPath = Get-RiseLayerPolPath -Scope machine
        $gptPath = Get-RiseGptPath -Scope machine
        $result = [ordered]@{ PolExists = $false; PolLength = [int64] 0; PolTime = $null; Entries = -1; NoneEntries = 0; SrpEntries = 0; GptExists = $false; GptVersion = ''; GptExtensions = 0 }
        if (Test-Path -LiteralPath $polPath -PathType Leaf) {
            $item = Get-Item -LiteralPath $polPath -Force
            $result['PolExists'] = $true
            $result['PolLength'] = [int64] $item.Length
            $result['PolTime'] = $item.LastWriteTimeUtc
            try {
                $entries = Read-RisePolEntries -Bytes ([System.IO.File]::ReadAllBytes($polPath))
                $result['Entries'] = $entries.Count
                $result['NoneEntries'] = @($entries | Where-Object { [int64] $_.Type -eq 0 }).Count
                $result['SrpEntries'] = @($entries | Where-Object { ([string] $_.Key) -like '*SrpV2*' }).Count
            }
            catch { $result['Entries'] = -2 }
        }
        if (Test-Path -LiteralPath $gptPath -PathType Leaf) {
            $result['GptExists'] = $true
            foreach ($line in @([System.IO.File]::ReadAllLines($gptPath))) {
                if ($line -match '\AVersion=([0-9]{1,12})\z') { $result['GptVersion'] = $Matches[1] }
                if ($line -match '\AgPCMachineExtensionNames=(.*)\z') { $result['GptExtensions'] = ([regex]::Matches($Matches[1], '\{')).Count }
            }
        }
        return [pscustomobject] $result
    }
    # De acties: sc.exe start en stop van de service, de taak PolicyConverter aanzetten en starten, en gpupdate. Elk geeft de afsluitcode of gooit een fout.
    $p['StartService'] = {
        param($Name)
        return [int] (Invoke-RiseBoundedProcess -FilePath (Get-RiseNativePath -Relative 'sc.exe') -ArgumentList @('start', $Name) -TimeoutSeconds 30).ExitCode
    }
    $p['StopService'] = {
        param($Name)
        return [int] (Invoke-RiseBoundedProcess -FilePath (Get-RiseNativePath -Relative 'sc.exe') -ArgumentList @('stop', $Name) -TimeoutSeconds 30).ExitCode
    }
    # sc stop weigert met 1051 (ERROR_DEPENDENT_SERVICES_RUNNING) zolang een service draait die van AppIDSvc afhangt [GEMETEN op de trage Azure-VM van 2026.12.7]. Stop-Service -Force en net stop /y stoppen eerst die services;
    # ServiceDependents noemt ze (de lopende), StartServices start ze daarna weer. Welke services dat zijn op het image, is NIET vastgesteld: de stap legt de namen vast in het logboek.
    $p['ForceStopService'] = { param($Name) Stop-Service -Name $Name -Force -ErrorAction Stop }
    $p['NetStopService'] = {
        param($Name)
        return [int] (Invoke-RiseBoundedProcess -FilePath (Get-RiseNativePath -Relative 'net.exe') -ArgumentList @('stop', $Name, '/y') -TimeoutSeconds 60).ExitCode
    }
    $p['ServiceDependents'] = {
        $service = Get-Service -Name 'AppIDSvc' -ErrorAction Stop
        return , [string[]] @($service.DependentServices | Where-Object { ([string] $_.Status) -eq 'Running' } | ForEach-Object { [string] $_.Name })
    }
    $p['StartServices'] = {
        param($Names)
        # sc.exe start werkt ook voor een stuurprogramma (zoals applockerfltr), Start-Service niet; 1056 is al gestart.
        $failed = New-Object System.Collections.Generic.List[string]
        foreach ($name in @($Names)) {
            $exit = -1
            if (([string] $name) -match '\A[A-Za-z0-9_.$-]{1,80}\z') {
                try { $exit = [int] (Invoke-RiseBoundedProcess -FilePath (Get-RiseNativePath -Relative 'sc.exe') -ArgumentList @('start', [string] $name) -TimeoutSeconds 30).ExitCode } catch { $exit = -1 }
            }
            if ($exit -ne 0 -and $exit -ne 1056) { [void] $failed.Add([string] $name) }
        }
        return [string] ($failed.ToArray() -join ',')
    }
    $p['EnableConverter'] = { [void] (Enable-ScheduledTask -TaskPath '\Microsoft\Windows\AppID\' -TaskName 'PolicyConverter' -ErrorAction Stop) }
    $p['StartConverter'] = { Start-ScheduledTask -TaskPath '\Microsoft\Windows\AppID\' -TaskName 'PolicyConverter' -ErrorAction Stop }
    $p['GroupPolicyRefresh'] = { return [int] (Invoke-RiseGroupPolicyRefresh -Apply) }
    if ($null -ne $Overrides) {
        foreach ($key in @($Overrides.Keys)) { if ($null -ne $Overrides[$key]) { $p[[string] $key] = $Overrides[$key] } }
    }
    return $p
}

# Een proces starten en hoogstens TimeoutSeconds wachten; geeft ExitCode (-1 bij een time-out, dan wordt het proces gestopt) en TimedOut. Alleen de afsluitcode: de uitvoer wordt niet vastgelegd.
function Invoke-RiseBoundedProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $FilePath,
        [string[]] $ArgumentList = @(),
        [ValidateRange(1, 900)][int] $TimeoutSeconds = 60
    )
    $arguments = @{ FilePath = $FilePath; PassThru = $true; WindowStyle = 'Hidden'; ErrorAction = 'Stop' }
    if (@($ArgumentList).Count -gt 0) { $arguments['ArgumentList'] = @($ArgumentList) }
    $process = Start-Process @arguments
    Wait-Process -Id $process.Id -Timeout $TimeoutSeconds -ErrorAction SilentlyContinue
    if (-not $process.HasExited) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { Write-Verbose 'het proces liet zich niet stoppen' }
        return [pscustomobject]@{ ExitCode = -1; TimedOut = $true }
    }
    return [pscustomobject]@{ ExitCode = [int] $process.ExitCode; TimedOut = $false }
}

# Een aanroep die nooit gooit: Ok, Value en een korte Error (ASCII).
function Invoke-RiseGuardedCall {
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock] $Action, [object[]] $Arguments = @())
    try {
        $value = & $Action @Arguments
        return [pscustomobject]@{ Ok = $true; Value = $value; Error = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Value = $null; Error = (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100) }
    }
}

# Seconden ten opzichte van Base als tekst met teken en een decimaal (+12.3s), of 'geen' zonder tijd.
function Format-RiseRelativeTime {
    [CmdletBinding()]
    param([AllowNull()] $Time, [Parameter(Mandatory)][datetime] $Base)
    if ($null -eq $Time) { return 'geen' }
    $seconds = ([datetime] $Time - $Base).TotalSeconds
    $text = ([Math]::Abs($seconds)).ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
    if ($seconds -lt 0) { return ('-' + $text + 's') }
    return ('+' + $text + 's')
}

# Wacht (begrensd) tot de service de gevraagde staat heeft (Running of Stopped); geeft de laatste staat.
function Wait-RiseAppIdStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][ValidateSet('Running', 'Stopped')][string] $Status, [int] $Seconds = 30, [Parameter(Mandatory)][hashtable] $Providers)
    $deadline = (& $Providers['Now']).AddSeconds($Seconds)
    $last = ''
    while ($true) {
        $read = Invoke-RiseGuardedCall -Action $Providers['AppIdService']
        if ($read.Ok -and $null -ne $read.Value) { $last = [string] (Get-RisePropertyValue $read.Value 'Status') }
        if ($last -ieq $Status) { return $last }
        if ((& $Providers['Now']) -ge $deadline) { return $last }
        & $Providers['Sleep'] 1
    }
}

# Zijn de omgezette bestanden van AppLocker (Appx, Exe, Msi en Script, zie $script:RiseAppLockerCompiledFiles) er en niet ouder dan Since (twee seconden speling voor de klok)? State: fresh (alle vier), missing (er ontbreekt er een; Missing
# noemt ze), stale (ze zijn er allemaal, maar een is ouder dan Since; Stale noemt ze) of unreadable (de haak antwoordt niet; Notes zegt waarom). Time is de laatste wijzigingstijd van de vier, alleen bij fresh. Alleen lezen.
function Get-RiseAppLockerCompiledState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime] $Since, [hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $from = $Since.AddSeconds(-2)
    $files = Invoke-RiseGuardedCall -Action $p['CompiledFiles']
    if (-not $files.Ok) {
        return [pscustomobject]@{ State = 'unreadable'; Fresh = $false; Missing = [string[]] @(); Stale = [string[]] @(); Time = $null; Notes = ('bestanden: ' + $files.Error) }
    }
    $times = @{}
    foreach ($file in @($files.Value | Where-Object { $null -ne $_ })) {
        $times[([string] (Get-RisePropertyValue $file 'Name')).ToLowerInvariant()] = [datetime] (Get-RisePropertyValue $file 'Time')
    }
    $missing = New-Object System.Collections.Generic.List[string]
    $stale = New-Object System.Collections.Generic.List[string]
    $latest = $null
    foreach ($name in $script:RiseAppLockerCompiledFiles) {
        $key = $name.ToLowerInvariant()
        if (-not $times.ContainsKey($key)) { [void] $missing.Add($name); continue }
        $time = [datetime] $times[$key]
        if ($time -lt $from) { [void] $stale.Add($name); continue }
        if ($null -eq $latest -or $time -gt $latest) { $latest = $time }
    }
    $state = 'fresh'
    if ($missing.Count -gt 0) { $state = 'missing' }
    elseif ($stale.Count -gt 0) { $state = 'stale' }
    return [pscustomobject]@{ State = $state; Fresh = ($state -ceq 'fresh'); Missing = [string[]] $missing.ToArray(); Stale = [string[]] $stale.ToArray(); Time = $(if ($state -ceq 'fresh') { $latest } else { $null }); Notes = '' }
}

# De uitkomst van Get-RiseAppLockerCompiledState als korte tekst voor het logboek.
function Format-RiseAppLockerCompiledState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Compiled)
    switch ([string] (Get-RisePropertyValue $Compiled 'State')) {
        'fresh' { return 'alle omgezette bestanden zijn nieuw' }
        'unreadable' { return ('niet te lezen (' + [string] (Get-RisePropertyValue $Compiled 'Notes') + ')') }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    $missing = @(Get-RisePropertyValue $Compiled 'Missing')
    $stale = @(Get-RisePropertyValue $Compiled 'Stale')
    if ($missing.Count -gt 0) { [void] $parts.Add('ontbreekt: ' + ($missing -join ', ')) }
    if ($stale.Count -gt 0) { [void] $parts.Add('ouder dan het begin: ' + ($stale -join ', ')) }
    return ($parts -join '; ')
}

# Het moment waarop het beleid is gezet, min de speling van $script:RiseAppLockerSetSlackSeconds: de vroegste tijd waarop de omzetting van dit beleid kan zijn gebeurd. Het komt uit de wijzigingstijd van state\applocker.sha256
# (haak PolicyTime). $null als dat moment onbekend is: geen bestand, of de haak antwoordt niet.
function Get-RiseAppLockerSetSince {
    [CmdletBinding()]
    param([hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $read = Invoke-RiseGuardedCall -Action $p['PolicyTime']
    if (-not $read.Ok -or $null -eq $read.Value) { return $null }
    $time = ConvertTo-RiseUtcTime $read.Value
    if ($null -eq $time) { return $null }
    return ([datetime] $time).AddSeconds(-1 * $script:RiseAppLockerSetSlackSeconds)
}

# Staan de omgezette bestanden er nog en zijn ze van na het zetten van het beleid (bijvoorbeeld na een herstart)? State: fresh (ja), stale of missing (nee: de omzetting is niet gebeurd of niet af, en de kanarie gaat dan meteen de
# ladder in), unknown (het moment van zetten of de bestanden zijn niet te lezen: er is niets te zeggen en de kanarie doet wat ze deed). Since is het moment waarmee is vergeleken; Detail is korte tekst voor het logboek. Alleen lezen.
function Test-RiseAppLockerArtifactsFresh {
    [CmdletBinding()]
    param([hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $since = Get-RiseAppLockerSetSince -Providers $p
    if ($null -eq $since) {
        return [pscustomobject]@{ State = 'unknown'; Since = $null; Missing = [string[]] @(); Stale = [string[]] @(); Time = $null; Detail = 'het moment waarop het beleid is gezet is niet te lezen (state\applocker.sha256)' }
    }
    $compiled = Get-RiseAppLockerCompiledState -Since $since -Providers $p
    $state = [string] $compiled.State
    if ($state -ceq 'unreadable') { $state = 'unknown' }
    return [pscustomobject]@{ State = $state; Since = $since; Missing = $compiled.Missing; Stale = $compiled.Stale; Time = $compiled.Time; Detail = (Format-RiseAppLockerCompiledState -Compiled $compiled) }
}

# Is het beleid omgezet sinds Since? Bewijs: de omgezette bestanden (Get-RiseAppLockerCompiledState: Appx, Exe, Msi en Script) zijn er allemaal en geen ervan is ouder dan Since. Een melding 8001 is GEEN bewijs: de bouw van 2026.12.6
# logde er twee zonder dat een bestand veranderde. Converted, Via ('bestanden' of ''), Time (de laatste wijzigingstijd van de vier), Compiled (de uitkomst van Get-RiseAppLockerCompiledState), het aantal 8001 en 8000 sinds Since
# (alleen om te melden) en Notes (een haak die niet antwoordt, telt als geen bewijs; Notes zegt waarom).
function Test-RiseAppLockerConverted {
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime] $Since, [hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $from = $Since.AddSeconds(-2)
    $notes = New-Object System.Collections.Generic.List[string]
    $applied = @()
    $failed = 0
    $read = Invoke-RiseGuardedCall -Action $p['AppliedEvents'] -Arguments @($from)
    if ($read.Ok) {
        $events = @($read.Value | Where-Object { $null -ne $_ })
        $applied = @($events | Where-Object { [int] (Get-RisePropertyValue $_ 'Id') -eq 8001 } | ForEach-Object { [datetime] (Get-RisePropertyValue $_ 'Time') } | Sort-Object)
        $failed = @($events | Where-Object { [int] (Get-RisePropertyValue $_ 'Id') -eq 8000 }).Count
    }
    else { [void] $notes.Add('events: ' + $read.Error) }
    $compiled = Get-RiseAppLockerCompiledState -Since $Since -Providers $p
    if ($compiled.Notes) { [void] $notes.Add([string] $compiled.Notes) }
    $via = ''
    if ($compiled.Fresh) { $via = 'bestanden' }
    return [pscustomobject]@{ Converted = [bool] $compiled.Fresh; Via = $via; Time = $compiled.Time; Applied = $applied.Count; Failed = $failed; Compiled = $compiled; Notes = ($notes -join '; ') }
}

# Een momentopname van alles wat te zien is over de omzetting, als regels ASCII (alleen lezen; nooit de inhoud van een regel van het beleid): de service en haar proces, de stuurprogramma's, de meldingen
# 7036 en 8000 en 8001 (de tijd ten opzichte van Since), de omgezette bestanden, de taak PolicyConverter, Srp\Gp en SrpV2, en Registry.pol en gpt.ini van de laag machine. Een haak die niet antwoordt, geeft 'niet te lezen'.
function Get-RiseAppLockerSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Label, [Parameter(Mandatory)][datetime] $Since, [hashtable] $Providers)
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $lines = New-Object System.Collections.Generic.List[string]
    $now = [datetime] (& $p['Now'])
    [void] $lines.Add('momentopname ' + $Label + ' (' + (Format-RiseRelativeTime -Time $now -Base $Since) + ' na het begin van de stap)')
    $service = Invoke-RiseGuardedCall -Action $p['AppIdService']
    if ($service.Ok -and $null -ne $service.Value) {
        $s = $service.Value
        [void] $lines.Add('  dienst: AppIDSvc ' + [string] (Get-RisePropertyValue $s 'Status') + '/' + [string] (Get-RisePropertyValue $s 'StartType') + ', proces ' + [string] (Get-RisePropertyValue $s 'ProcessId') + ' gestart ' + (Format-RiseRelativeTime -Time (Get-RisePropertyValue $s 'ProcessStart') -Base $Since) + '; stuurprogramma appid ' + [string] (Get-RisePropertyValue $s 'Driver') + ', applockerfltr ' + [string] (Get-RisePropertyValue $s 'Filter'))
    }
    else { [void] $lines.Add('  dienst: niet te lezen (' + $service.Error + ')') }
    $scm = Invoke-RiseGuardedCall -Action $p['ServiceEvents'] -Arguments @($Since.AddMinutes(-15))
    if ($scm.Ok) {
        $items = @($scm.Value | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-RisePropertyValue $_ 'State') + ' ' + (Format-RiseRelativeTime -Time (Get-RisePropertyValue $_ 'Time') -Base $Since) })
        [void] $lines.Add('  meldingen 7036 van Application Identity (laatste 15 minuten voor het begin): ' + $(if ($items.Count -gt 0) { $items -join ', ' } else { 'geen' }))
    }
    else { [void] $lines.Add('  meldingen 7036: niet te lezen (' + $scm.Error + ')') }
    $events = Invoke-RiseGuardedCall -Action $p['AppliedEvents'] -Arguments @($Since.AddMinutes(-15))
    if ($events.Ok) {
        $applied = @($events.Value | Where-Object { $null -ne $_ -and [int] (Get-RisePropertyValue $_ 'Id') -eq 8001 } | ForEach-Object { Format-RiseRelativeTime -Time (Get-RisePropertyValue $_ 'Time') -Base $Since })
        $failedEvents = @($events.Value | Where-Object { $null -ne $_ -and [int] (Get-RisePropertyValue $_ 'Id') -eq 8000 } | ForEach-Object { Format-RiseRelativeTime -Time (Get-RisePropertyValue $_ 'Time') -Base $Since })
        [void] $lines.Add('  AppLocker 8001 (melding, telt niet als bewijs): ' + $(if ($applied.Count -gt 0) { $applied -join ', ' } else { 'geen' }) + '; 8000 (niet omgezet): ' + $(if ($failedEvents.Count -gt 0) { $failedEvents -join ', ' } else { 'geen' }))
    }
    else { [void] $lines.Add('  AppLocker 8000 en 8001: niet te lezen (' + $events.Error + ')') }
    $files = Invoke-RiseGuardedCall -Action $p['CompiledFiles']
    if ($files.Ok) {
        $items = @($files.Value | Where-Object { $null -ne $_ } | ForEach-Object { [string] (Get-RisePropertyValue $_ 'Name') + ' ' + [string] (Get-RisePropertyValue $_ 'Length') + ' B ' + (Format-RiseRelativeTime -Time (Get-RisePropertyValue $_ 'Time') -Base $Since) })
        [void] $lines.Add('  omgezette bestanden: ' + $(if ($items.Count -gt 0) { $items -join ' ; ' } else { 'geen' }))
        [void] $lines.Add('  bewijs (de bestanden Appx, Exe, Msi en Script nieuwer dan het begin): ' + (Format-RiseAppLockerCompiledState -Compiled (Get-RiseAppLockerCompiledState -Since $Since -Providers $p)))
    }
    else { [void] $lines.Add('  omgezette bestanden: niet te lezen (' + $files.Error + ')') }
    $task = Invoke-RiseGuardedCall -Action $p['ConverterTask']
    if ($task.Ok -and $null -ne $task.Value) {
        [void] $lines.Add('  taak PolicyConverter: ' + [string] (Get-RisePropertyValue $task.Value 'State') + ', laatste run ' + (Format-RiseRelativeTime -Time (Get-RisePropertyValue $task.Value 'LastRun') -Base $Since) + ', resultaat ' + [string] (Get-RisePropertyValue $task.Value 'LastResult'))
    }
    else { [void] $lines.Add('  taak PolicyConverter: niet te lezen (' + $task.Error + ')') }
    $srp = Invoke-RiseGuardedCall -Action $p['Srp']
    if ($srp.Ok -and $null -ne $srp.Value) {
        [void] $lines.Add('  Srp\Gp: ' + $(if (@(Get-RisePropertyValue $srp.Value 'GpValues').Count -gt 0) { (@(Get-RisePropertyValue $srp.Value 'GpValues') -join ' ') } else { 'geen waarden' }) + '; RuleCount ' + [string] (Get-RisePropertyValue $srp.Value 'RuleCount'))
        [void] $lines.Add('  SrpV2: ' + (@(Get-RisePropertyValue $srp.Value 'Collections') -join ' ; '))
    }
    else { [void] $lines.Add('  Srp\Gp en SrpV2: niet te lezen (' + $srp.Error + ')') }
    $files2 = Invoke-RiseGuardedCall -Action $p['PolicyFiles']
    if ($files2.Ok -and $null -ne $files2.Value) {
        $f = $files2.Value
        if ([bool] (Get-RisePropertyValue $f 'PolExists')) {
            [void] $lines.Add('  Registry.pol (machine): ' + [string] (Get-RisePropertyValue $f 'PolLength') + ' B, gewijzigd ' + (Format-RiseRelativeTime -Time (Get-RisePropertyValue $f 'PolTime') -Base $Since) + ', ' + [string] (Get-RisePropertyValue $f 'Entries') + ' regels (REG_NONE ' + [string] (Get-RisePropertyValue $f 'NoneEntries') + ', SrpV2 ' + [string] (Get-RisePropertyValue $f 'SrpEntries') + ')')
        }
        else { [void] $lines.Add('  Registry.pol (machine): ontbreekt') }
        [void] $lines.Add('  gpt.ini (machine): ' + $(if ([bool] (Get-RisePropertyValue $f 'GptExists')) { 'versie ' + [string] (Get-RisePropertyValue $f 'GptVersion') + ', ' + [string] (Get-RisePropertyValue $f 'GptExtensions') + ' extensies' } else { 'ontbreekt' }))
    }
    else { [void] $lines.Add('  Registry.pol en gpt.ini: niet te lezen (' + $files2.Error + ')') }
    return @($lines.ToArray() | ForEach-Object { ConvertTo-RiseAscii -Text ([string] $_) -MaxLength 380 })
}

# Een herstelstap van de ladder (zonder -Apply alleen een plan, er verandert niets): start-service, converter-task (de taak PolicyConverter aanzetten en starten), service-restart (stop, start, dan de taak) of gpupdate.
# Geeft Step, Ok en Detail (ASCII, hoogstens 160 tekens). Ok is bij service-restart alleen waar als het proces van de service een ander proces is geworden (proces-id voor en na): een stop die mislukte is 'NIET uitgevoerd'.
# De herstart van de VM staat er niet bij: die doet de engine of de pipeline.
function Invoke-RiseAppLockerRepairStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('start-service', 'converter-task', 'service-restart', 'gpupdate')][string] $Step,
        [hashtable] $Providers,
        [switch] $Apply
    )
    if (-not $Apply) { return [pscustomobject]@{ Step = $Step; Ok = $true; Detail = 'plan' } }
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $parts = New-Object System.Collections.Generic.List[string]
    $ok = $true
    switch ($Step) {
        'start-service' {
            $start = Invoke-RiseGuardedCall -Action $p['StartService'] -Arguments @('AppIDSvc')
            if ($start.Ok) { [void] $parts.Add('sc start ' + [string] $start.Value) } else { [void] $parts.Add('sc start fout: ' + $start.Error) }
            $status = Wait-RiseAppIdStatus -Status Running -Seconds 30 -Providers $p
            [void] $parts.Add('dienst ' + $(if ($status) { $status } else { 'onbekend' }))
            $ok = ($status -ieq 'Running')
        }
        'converter-task' {
            $enable = Invoke-RiseGuardedCall -Action $p['EnableConverter']
            [void] $parts.Add('aanzetten ' + $(if ($enable.Ok) { 'ok' } else { 'fout: ' + $enable.Error }))
            $started = Invoke-RiseGuardedCall -Action $p['StartConverter']
            [void] $parts.Add('starten ' + $(if ($started.Ok) { 'ok' } else { 'fout: ' + $started.Error }))
            $ok = $started.Ok
        }
        'service-restart' {
            # De herstart telt alleen als het proces een ander proces is geworden: het proces-id (of de starttijd van het proces) voor en na. Een stop die niet lukte (sc stop 1051 op de Azure-VM van 2026.12.7: een afhankelijke
            # service draait) of een service die gewoon doorliep, is geen herstart en mag niet als ok gelden; de ladder gaat dan door met de volgende stap.
            $began = [datetime] (& $p['Now'])
            $beforeRead = Invoke-RiseGuardedCall -Action $p['AppIdService']
            $beforePid = 0
            if ($beforeRead.Ok -and $null -ne $beforeRead.Value) { $beforePid = [int] (Get-RisePropertyValue $beforeRead.Value 'ProcessId') }
            $dependentsRead = Invoke-RiseGuardedCall -Action $p['ServiceDependents']
            $dependents = @()
            if ($dependentsRead.Ok -and $null -ne $dependentsRead.Value) { $dependents = @($dependentsRead.Value | Where-Object { $_ } | ForEach-Object { [string] $_ }) }
            $notes = New-Object System.Collections.Generic.List[string]
            $escalated = $false
            $stop = Invoke-RiseGuardedCall -Action $p['StopService'] -Arguments @('AppIDSvc')
            $stopInitiated = ($stop.Ok -and [int] $stop.Value -eq 0)
            if ($stop.Ok) { [void] $notes.Add('sc stop ' + [string] $stop.Value) } else { [void] $notes.Add('sc stop fout: ' + $stop.Error) }
            $stopped = ((Wait-RiseAppIdStatus -Status Stopped -Seconds $(if ($stopInitiated) { 30 } else { 3 }) -Providers $p) -ieq 'Stopped')
            if (-not $stopped) {
                $escalated = $true
                $force = Invoke-RiseGuardedCall -Action $p['ForceStopService'] -Arguments @('AppIDSvc')
                if ($force.Ok) { [void] $notes.Add('force ok') } else { [void] $notes.Add('force fout: ' + (ConvertTo-RiseAscii -Text ([string] $force.Error) -MaxLength 40)) }
                $stopped = ((Wait-RiseAppIdStatus -Status Stopped -Seconds $(if ($force.Ok) { 30 } else { 3 }) -Providers $p) -ieq 'Stopped')
            }
            if (-not $stopped) {
                $net = Invoke-RiseGuardedCall -Action $p['NetStopService'] -Arguments @('AppIDSvc')
                $netInitiated = ($net.Ok -and [int] $net.Value -eq 0)
                if ($net.Ok) { [void] $notes.Add('net stop ' + [string] $net.Value) } else { [void] $notes.Add('net stop fout: ' + (ConvertTo-RiseAscii -Text ([string] $net.Error) -MaxLength 40)) }
                $stopped = ((Wait-RiseAppIdStatus -Status Stopped -Seconds $(if ($netInitiated) { 30 } else { 3 }) -Providers $p) -ieq 'Stopped')
            }
            $running = $false
            if ($stopped) {
                $start = Invoke-RiseGuardedCall -Action $p['StartService'] -Arguments @('AppIDSvc')
                if ($start.Ok) { [void] $notes.Add('sc start ' + [string] $start.Value) } else { [void] $notes.Add('sc start fout: ' + $start.Error) }
                $running = ((Wait-RiseAppIdStatus -Status Running -Seconds 30 -Providers $p) -ieq 'Running')
            }
            else { $running = ((Wait-RiseAppIdStatus -Status Running -Seconds 1 -Providers $p) -ieq 'Running') }
            if ($escalated -and $dependents.Count -gt 0) {
                $dependentStart = Invoke-RiseGuardedCall -Action $p['StartServices'] -Arguments @(, [string[]] $dependents)
                $dependentText = ConvertTo-RiseAscii -Text ($dependents -join ',') -MaxLength 40
                if ($dependentStart.Ok -and [string]::IsNullOrEmpty([string] $dependentStart.Value)) { [void] $notes.Add('afhankelijk ' + $dependentText + ' weer gestart') }
                else { [void] $notes.Add('afhankelijk ' + $dependentText + ' NIET allemaal gestart') }
            }
            elseif ($dependents.Count -gt 0) { [void] $notes.Add('afhankelijk ' + (ConvertTo-RiseAscii -Text ($dependents -join ',') -MaxLength 40)) }
            $afterRead = Invoke-RiseGuardedCall -Action $p['AppIdService']
            $afterPid = 0
            $afterStart = $null
            if ($afterRead.Ok -and $null -ne $afterRead.Value) { $afterPid = [int] (Get-RisePropertyValue $afterRead.Value 'ProcessId'); $afterStart = ConvertTo-RiseUtcTime (Get-RisePropertyValue $afterRead.Value 'ProcessStart') }
            $restarted = $false
            if ($running -and $afterPid -gt 0) {
                if ($afterPid -ne $beforePid) { $restarted = $true }
                elseif ($null -ne $afterStart -and ([datetime] $afterStart) -ge $began.AddSeconds(-1)) { $restarted = $true }
            }
            $ok = $restarted
            if ($restarted) { [void] $parts.Add('herstart uitgevoerd: pid ' + $beforePid + ' -> ' + $afterPid) }
            else { [void] $parts.Add('NIET uitgevoerd: ' + $(if (-not $running) { 'dienst draait niet' } elseif ($afterPid -gt 0 -and $afterPid -eq $beforePid) { 'pid ' + $beforePid + ' gelijk' } else { 'pid onbekend (' + $beforePid + ' -> ' + $afterPid + ')' })) }
            foreach ($note in $notes) { [void] $parts.Add($note) }
            if ($restarted) {
                # Een verse service zet een beleid pas na ongeveer twee minuten om (gemeten) en schrijft de bestanden bij een ongewijzigd beleid alleen na een melding van het groepsbeleid: de taak PolicyConverter direct
                # aanzetten en starten (een nieuw beleid is dan binnen 30 seconden omgezet) en gpupdate (die melding wacht tot de eerste omzetting van de nieuwe service, ongeveer 120 seconden na haar start).
                & $p['Sleep'] 3
                $enable = Invoke-RiseGuardedCall -Action $p['EnableConverter']
                $started = Invoke-RiseGuardedCall -Action $p['StartConverter']
                [void] $parts.Add('taak ' + $(if ($enable.Ok -and $started.Ok) { 'ok' } else { 'fout: ' + $(if ($enable.Ok) { $started.Error } else { $enable.Error }) }))
                $refresh = Invoke-RiseGuardedCall -Action $p['GroupPolicyRefresh']
                [void] $parts.Add($(if ($refresh.Ok) { 'gpupdate ' + [string] $refresh.Value } else { 'gpupdate fout: ' + $refresh.Error }))
            }
        }
        'gpupdate' {
            $refresh = Invoke-RiseGuardedCall -Action $p['GroupPolicyRefresh']
            if ($refresh.Ok) { [void] $parts.Add('afsluitcode ' + [string] $refresh.Value); $ok = ([int] $refresh.Value -eq 0) } else { [void] $parts.Add('fout: ' + $refresh.Error); $ok = $false }
        }
    }
    return [pscustomobject]@{ Step = $Step; Ok = [bool] $ok; Detail = (ConvertTo-RiseAscii -Text ($parts -join '; ') -MaxLength 160) }
}

# Wacht (begrensd) tot het beleid is omgezet sinds Since; geeft het laatste resultaat van Test-RiseAppLockerConverted.
function Wait-RiseAppLockerConversion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][datetime] $Since, [Parameter(Mandatory)][int] $Seconds, [Parameter(Mandatory)][int] $PollSeconds, [Parameter(Mandatory)][hashtable] $Providers)
    $deadline = (& $Providers['Now']).AddSeconds($Seconds)
    while ($true) {
        $result = Test-RiseAppLockerConverted -Since $Since -Providers $Providers
        if ($result.Converted) { return $result }
        if ((& $Providers['Now']) -ge $deadline) { return $result }
        & $Providers['Sleep'] $PollSeconds
    }
}

# Het bewijs van de eerste start dat AppIDSvc het beleid heeft omgezet (de omgezette bestanden Appx, Exe, Msi en Script in System32\AppLocker zijn er allemaal en niet ouder dan Since; een 8001 telt NIET), met de herstelladder
# als dat uitblijft. Volgorde: de service starten als ze niet draait (start-service), InitialWaitSeconds wachten op de omzetting, en dan per stap van Ladder (Get-RiseAppLockerLadder): de stap doen, een momentopname, wachten
# (Get-RiseAppLockerStepWait: StepWaitSeconds, RestartWaitSeconds na een service-restart die echt gebeurde, een korte tijd na een stap die niets deed).
# De eerste stap na welke de omzetting er is, bepaalt de uitkomst: Code applied (zonder herstel) of repaired-<stap>. Blijft ze uit: applocker-conversion-failed (de service draait wel) of applocker-service-failed (ze draait
# niet). Zonder -Apply verandert niets: een enkele controle (Code applied of applocker-not-applied). Alles wat gebeurt, staat in het logboek (Write-RiseLog) met tijden ten opzichte van Since; Steps heeft per stap Step, Ok,
# Detail en After (seconden sinds het begin); Time is het moment waarop de laatste van de omgezette bestanden is geschreven (alleen bij Ok). Het gooit nooit een fout.
function Invoke-RiseAppLockerProof {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime] $Since,
        [string[]] $Ladder,
        [ValidateRange(1, 600)][int] $InitialWaitSeconds = 25,
        [ValidateRange(1, 600)][int] $StepWaitSeconds = 40,
        [ValidateRange(1, 600)][int] $RestartWaitSeconds = 150,
        [ValidateRange(1, 30)][int] $PollSeconds = 2,
        [hashtable] $Providers,
        [switch] $Apply
    )
    if ($null -eq $Ladder -or @($Ladder).Count -eq 0) { $Ladder = @(Get-RiseAppLockerLadder) }
    $p = Get-RiseAppLockerProviders -Overrides $Providers
    $began = [datetime] (& $p['Now'])
    $steps = New-Object System.Collections.Generic.List[object]
    $log = {
        param([string] $Text, [string] $Level)
        try { if ($Level) { Write-RiseLog -Message $Text -Level $Level } else { Write-RiseLog -Message $Text } } catch { Write-Verbose 'logboek niet te schrijven' }
    }
    $snapshot = {
        param([string] $Label)
        try { foreach ($line in @(Get-RiseAppLockerSnapshot -Label $Label -Since $Since -Providers $p)) { & $log ('applocker: ' + $line) '' } }
        catch { & $log ('applocker: momentopname ' + $Label + ' mislukt: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) 'WARN' }
    }
    $finish = {
        param([bool] $Ok, [string] $Code, $Conversion)
        $after = ([datetime] (& $p['Now']) - $began).TotalSeconds
        & $log ('applocker: bewijs ' + $(if ($Ok) { 'geleverd' } else { 'NIET geleverd' }) + ': ' + $Code + ' na ' + ([int] [Math]::Round($after)) + ' seconden' + $(if ($null -ne $Conversion -and $Conversion.Converted) { ' (omgezet via ' + $Conversion.Via + ' ' + (Format-RiseRelativeTime -Time $Conversion.Time -Base $Since) + ')' } else { '' })) $(if ($Ok) { '' } else { 'ERROR' })
        return [pscustomobject]@{ Ok = $Ok; Code = $Code; Via = $(if ($null -ne $Conversion) { [string] $Conversion.Via } else { '' }); Seconds = [int] [Math]::Round($after); Time = $(if ($Ok -and $null -ne $Conversion) { $Conversion.Time } else { $null }); Steps = @($steps.ToArray()) }
    }
    & $log ('applocker: bewijs van de omzetting sinds ' + (Format-RiseTime -Time $Since) + $(if ($Apply) { '' } else { ' (plan: alleen lezen)' })) ''
    & $snapshot 'begin'
    $conversion = Test-RiseAppLockerConverted -Since $Since -Providers $p
    if ($conversion.Converted) {
        & $snapshot 'omgezet'
        return (& $finish $true 'applied' $conversion)
    }
    if (-not $Apply) { return (& $finish $false 'applocker-not-applied' $conversion) }
    # De service draait niet: starten (zonder service geen omzetting).
    $service = Invoke-RiseGuardedCall -Action $p['AppIdService']
    $running = ($service.Ok -and $null -ne $service.Value -and ([string] (Get-RisePropertyValue $service.Value 'Status')) -ieq 'Running')
    if (-not $running) {
        $record = Invoke-RiseAppLockerRepairStep -Step 'start-service' -Providers $p -Apply
        [void] $steps.Add([pscustomobject]@{ Step = $record.Step; Ok = [bool] $record.Ok; Detail = [string] $record.Detail; After = ([datetime] (& $p['Now']) - $began).TotalSeconds })
        & $log ('applocker: stap start-service: ' + $record.Detail) $(if ($record.Ok) { '' } else { 'WARN' })
    }
    $conversion = Wait-RiseAppLockerConversion -Since $Since -Seconds $InitialWaitSeconds -PollSeconds $PollSeconds -Providers $p
    if ($conversion.Converted) {
        & $snapshot 'omgezet'
        $code = 'applied'
        if (@($steps.ToArray() | Where-Object { $_.Step -ceq 'start-service' }).Count -gt 0) { $code = 'repaired-start-service' }
        return (& $finish $true $code $conversion)
    }
    & $log ('applocker: geen omgezette bestanden die nieuw genoeg zijn (' + (Format-RiseAppLockerCompiledState -Compiled $conversion.Compiled) + '); 8001 gezien sinds het begin: ' + $conversion.Applied + ' (een melding bewijst de omzetting niet)') 'WARN'
    & $log ('applocker: geen omzetting na ' + $InitialWaitSeconds + ' seconden; de herstelladder: ' + ($Ladder -join ', ')) 'WARN'
    foreach ($stepName in $Ladder) {
        $record = Invoke-RiseAppLockerRepairStep -Step $stepName -Providers $p -Apply
        [void] $steps.Add([pscustomobject]@{ Step = $record.Step; Ok = [bool] $record.Ok; Detail = [string] $record.Detail; After = ([datetime] (& $p['Now']) - $began).TotalSeconds })
        & $log ('applocker: stap ' + $record.Step + ': ' + $(if ($record.Ok) { 'ok' } else { 'mislukt' }) + ' (' + $record.Detail + ')') $(if ($record.Ok) { '' } else { 'WARN' })
        if ($record.Step -ceq 'service-restart' -and -not $record.Ok) {
            # Een herstart die mislukte kan de service gestopt hebben achtergelaten: dan eerst weer starten (zonder service geen omzetting en geen handhaving).
            $after = Invoke-RiseGuardedCall -Action $p['AppIdService']
            $afterRunning = ($after.Ok -and $null -ne $after.Value -and ([string] (Get-RisePropertyValue $after.Value 'Status')) -ieq 'Running')
            if (-not $afterRunning) {
                $restore = Invoke-RiseAppLockerRepairStep -Step 'start-service' -Providers $p -Apply
                [void] $steps.Add([pscustomobject]@{ Step = $restore.Step; Ok = [bool] $restore.Ok; Detail = [string] $restore.Detail; After = ([datetime] (& $p['Now']) - $began).TotalSeconds })
                & $log ('applocker: stap start-service (na een herstart die de service stopte): ' + $restore.Detail) $(if ($restore.Ok) { '' } else { 'WARN' })
            }
        }
        $serviceAge = Get-RiseAppLockerServiceAge -Providers $p
        $wait = Get-RiseAppLockerStepWait -Step ([string] $record.Step) -Ok ([bool] $record.Ok) -ServiceAgeSeconds $serviceAge -StepWaitSeconds $StepWaitSeconds -RestartWaitSeconds $RestartWaitSeconds
        & $log ('applocker: wachttijd na herstelstap ' + $record.Step + ': ' + $wait + ' seconden (de service draait ' + $(if ($null -ne $serviceAge) { [string] ([int] [Math]::Round([double] $serviceAge)) + ' seconden' } else { 'onbekend' }) + ')') ''
        $conversion = Wait-RiseAppLockerConversion -Since $Since -Seconds $wait -PollSeconds $PollSeconds -Providers $p
        & $snapshot ('na ' + $record.Step)
        if ($conversion.Converted) { return (& $finish $true ('repaired-' + $record.Step) $conversion) }
    }
    $service = Invoke-RiseGuardedCall -Action $p['AppIdService']
    $running = ($service.Ok -and $null -ne $service.Value -and ([string] (Get-RisePropertyValue $service.Value 'Status')) -ieq 'Running')
    $code = 'applocker-conversion-failed'
    if (-not $running) { $code = 'applocker-service-failed' }
    return (& $finish $false $code $conversion)
}

# De uitkomst van het bewijs als record voor first-boot.json (appLockerProof; schema first-boot-state.schema.json): result proven (de omgezette bestanden zijn er) of pending-after-restart (niet bewezen: de kanarie bij het
# opstarten en de registratiepoort beslissen), de code, via, de tijden (since, finished, convertedTime), het aantal seconden en de herstelstappen. Geen geheim: alleen codes, tijden en korte tekst.
function New-RiseAppLockerProofRecord {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Proof, [Parameter(Mandatory)][datetime] $Since, [Parameter(Mandatory)][datetime] $Finished)
    $ok = [bool] (Get-RisePropertyValue $Proof 'Ok')
    $code = [string] (Get-RisePropertyValue $Proof 'Code')
    if (-not (Test-RiseMatch $code $script:RisePattern.Code)) { $code = 'applocker-proof-error' }
    $converted = ConvertTo-RiseUtcTime (Get-RisePropertyValue $Proof 'Time')
    $seconds = Get-RisePropertyValue $Proof 'Seconds'
    if (($seconds -isnot [int]) -and ($seconds -isnot [long]) -and ($seconds -isnot [double])) { $seconds = 0 }
    $steps = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @((Get-RisePropertyValue $Proof 'Steps') | Where-Object { $null -ne $_ } | Select-Object -First 8)) {
        $stepName = [string] (Get-RisePropertyValue $entry 'Step')
        if (@('start-service', 'converter-task', 'service-restart', 'gpupdate') -cnotcontains $stepName) { continue }
        $stepAfter = [double] 0
        $afterValue = Get-RisePropertyValue $entry 'After'
        if (($afterValue -is [int]) -or ($afterValue -is [long]) -or ($afterValue -is [double])) { $stepAfter = [double] $afterValue }
        [void] $steps.Add([ordered]@{ step = $stepName; ok = [bool] (Get-RisePropertyValue $entry 'Ok'); after = [int] [Math]::Max(0, [Math]::Min(3600, [Math]::Round($stepAfter))); detail = (ConvertTo-RiseAscii -Text ([string] (Get-RisePropertyValue $entry 'Detail')) -MaxLength 160) })
    }
    return [ordered]@{
        result        = $(if ($ok) { 'proven' } else { 'pending-after-restart' })
        code          = $code
        via           = (ConvertTo-RiseAscii -Text ([string] (Get-RisePropertyValue $Proof 'Via')) -MaxLength 20)
        since         = (Format-RiseTime -Time $Since)
        finished      = (Format-RiseTime -Time $Finished)
        convertedTime = $(if ($null -ne $converted) { Format-RiseTime -Time ([datetime] $converted) } else { $null })
        seconds       = [int] [Math]::Max(0, [Math]::Min(3600, [Math]::Round([double] $seconds)))
        steps         = @($steps.ToArray())
    }
}

# De staat van de kanarie bij het opstarten (state\enforcement.json): een record met phase (boot of first-start), state (running, blocked, never of error), de opstarttijd waarvoor het geldt, de tijden, het aantal
# pogingen, na hoeveel seconden sinds de opstart AppLocker voor het eerst blokkeerde, de herstelstappen (step, ok, after, detail) en welke stap herstelde. Schema: enforcement-state.schema.json.
function New-RiseEnforcementState {
    [CmdletBinding()]
    param(
        [ValidateSet('boot', 'first-start')][string] $Phase = 'boot',
        [Parameter(Mandatory)][ValidateSet('running', 'blocked', 'never', 'error')][string] $State,
        [Parameter(Mandatory)][datetime] $BootTime,
        [Parameter(Mandatory)][datetime] $StartedTime,
        [Parameter(Mandatory)][datetime] $Time,
        [int] $Attempts = 0,
        [AllowNull()] $BlockedAfterSeconds = $null,
        [AllowNull()][AllowEmptyString()][string] $RepairedBy = $null,
        [object[]] $Ladder = @(),
        [string] $Diagnose = ''
    )
    $steps = New-Object System.Collections.Generic.List[object]
    foreach ($entry in @($Ladder | Where-Object { $null -ne $_ })) {
        $detail = ConvertTo-RiseAscii -Text ([string] (Get-RisePropertyValue $entry 'detail')) -MaxLength 160
        $stepName = [string] (Get-RisePropertyValue $entry 'step')
        $stepOk = [bool] (Get-RisePropertyValue $entry 'ok')
        $stepAfter = [int] [Math]::Round([double] (Get-RisePropertyValue $entry 'after'))
        [void] $steps.Add([ordered]@{ step = $stepName; ok = $stepOk; after = $stepAfter; detail = $detail })
    }
    $blocked = $null
    if ($null -ne $BlockedAfterSeconds) { $blocked = [int] [Math]::Round([double] $BlockedAfterSeconds) }
    $repaired = $null
    if (-not [string]::IsNullOrEmpty($RepairedBy)) { $repaired = $RepairedBy }
    return [ordered]@{
        schemaVersion       = 1
        phase               = $Phase
        state               = $State
        bootTime            = (Format-RiseTime -Time $BootTime)
        startedTime         = (Format-RiseTime -Time $StartedTime)
        time                = (Format-RiseTime -Time $Time)
        attempts            = [int] $Attempts
        blockedAfterSeconds = $blocked
        repairedBy          = $repaired
        ladder              = @($steps.ToArray())
        diagnose            = (ConvertTo-RiseAscii -Text $Diagnose -MaxLength 300)
    }
}

function Write-RiseEnforcementState {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Record, [scriptblock] $Protector)
    $path = Get-RisePath -Name EnforcementFile
    Write-RiseJson -Path $path -InputObject $Record -Depth 6
    Protect-RiseStateFile -Path $path -Protector $Protector
}

# Is er bewijs dat AppLocker in DEZE opstart een student weigerde? Proven alleen bij een staat blocked voor deze opstarttijd (vijf seconden speling). Code: '' (bewezen), applocker-proof-pending (geen staat, een andere
# opstart of de kanarie loopt nog: wachten), applocker-not-enforcing (de kanarie vond na de ladder geen blokkade) of applocker-proof-error (de kanarie kon niet starten: de launcher of het account).
# Met -Now telt ook een staat running die al langer dan StaleMinutes (15) niets meer schreef: de kanarie schrijft de staat bij het begin en na elke herstelstap (elke paar minuten), dus een oudere running is een
# kanarie die zonder uitkomst stopte (de taak werd afgebroken of de VM viel uit): applocker-proof-error. Zonder -Now geen controle op de leeftijd (de probe wacht dan gewoon).
function Test-RiseEnforcementProven {
    [CmdletBinding()]
    param([AllowNull()] $State, [AllowNull()] $BootTime, [AllowNull()][Nullable[datetime]] $Now = $null, [int] $StaleMinutes = 15)
    if (-not (Test-RiseObject $State)) { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' } }
    if ((Get-RisePropertyValue $State 'schemaVersion') -ne 1) { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' } }
    $boot = ConvertTo-RiseUtcTime $BootTime
    $recorded = ConvertTo-RiseUtcTime (Get-RisePropertyValue $State 'bootTime')
    if ($null -eq $boot -or $null -eq $recorded) { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' } }
    if ([Math]::Abs(([datetime] $boot - [datetime] $recorded).TotalSeconds) -gt 5) { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' } }
    if ([string] (Get-RisePropertyValue $State 'phase') -cne 'boot') { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' } }
    switch ([string] (Get-RisePropertyValue $State 'state')) {
        'blocked' { return [pscustomobject]@{ Proven = $true; Code = '' } }
        'never' { return [pscustomobject]@{ Proven = $false; Code = 'applocker-not-enforcing' } }
        'error' { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-error' } }
        default {
            if ($null -ne $Now) {
                $written = ConvertTo-RiseUtcTime (Get-RisePropertyValue $State 'time')
                if ($null -ne $written -and (([datetime] $Now) - ([datetime] $written)).TotalMinutes -gt $StaleMinutes) { return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-error' } }
            }
            return [pscustomobject]@{ Proven = $false; Code = 'applocker-proof-pending' }
        }
    }
}

# De registratiepoort van register-host.ps1: wacht (begrensd) tot de kanarie bij het opstarten voor DEZE opstart heeft bewezen dat AppLocker een student weigert (Test-RiseEnforcementProven). Een uitkomst die voor deze
# opstart vaststaat zonder bewijs (applocker-not-enforcing, applocker-proof-error, ook een kanarie die al langer dan 15 minuten niets schreef) is definitief voor deze opstart: geen wachttijd. Alleen applocker-proof-pending
# (nog geen staat voor deze opstart, of de kanarie loopt) wordt afgewacht, hoogstens TimeoutSeconds (0: een enkele controle). Een lezer die faalt, of een opstarttijd die niet te lezen is, geeft pending (nooit bewezen).
# Geeft Proven, Code, State (de staat uit het bestand, of leeg), Polls en BootKnown.
function Wait-RiseEnforcementProven {
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3600)][int] $TimeoutSeconds = 0,
        [ValidateRange(1, 120)][int] $PollSeconds = 10,
        [scriptblock] $StateReader,
        [scriptblock] $BootTimeReader,
        [scriptblock] $Sleep,
        [scriptblock] $Now
    )
    if ($null -eq $StateReader) { $StateReader = { Read-RiseJsonSafe -Path (Get-RisePath -Name EnforcementFile) } }
    if ($null -eq $BootTimeReader) { $BootTimeReader = { Get-RiseBootTime } }
    if ($null -eq $Sleep) { $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds } }
    if ($null -eq $Now) { $Now = { [datetime]::UtcNow } }
    $deadline = ([datetime] (& $Now)).AddSeconds($TimeoutSeconds)
    $polls = 0
    while ($true) {
        $polls++
        $state = $null
        $boot = $null
        try { $state = & $StateReader } catch { $state = $null }
        try { $boot = & $BootTimeReader } catch { $boot = $null }
        $verdict = Test-RiseEnforcementProven -State $state -BootTime $boot -Now ([datetime] (& $Now))
        if ($verdict.Proven -or $verdict.Code -cne 'applocker-proof-pending' -or ([datetime] (& $Now)) -ge $deadline) {
            $stateName = ''
            if (Test-RiseObject $state) { $stateName = ConvertTo-RiseAscii -Text ([string] (Get-RisePropertyValue $state 'state')) -MaxLength 20 }
            return [pscustomobject]@{ Proven = [bool] $verdict.Proven; Code = [string] $verdict.Code; State = $stateName; Polls = $polls; BootKnown = ($null -ne (ConvertTo-RiseUtcTime $boot)) }
        }
        & $Sleep $PollSeconds
    }
}

# De RISE-shell neemt dit profiel aan: RiseShell.exe --validate --root <map> --check-files (alleen lezen). Geeft ExitCode, Output (de eerste regel, ASCII) en TimedOut. Een Runner (voor tests) krijgt het pad,
# de argumenten en de tijdslimiet en geeft zo'n object terug; een fout van de runner is een time-out zonder uitvoer.
function Invoke-RiseShellValidation {
    [CmdletBinding()]
    param([string] $ShellPath, [string] $RootPath, [ValidateRange(1, 300)][int] $TimeoutSeconds = 30, [scriptblock] $Runner)
    if ([string]::IsNullOrEmpty($ShellPath)) { $ShellPath = Get-RiseShellPath }
    if ([string]::IsNullOrEmpty($RootPath)) { $RootPath = Get-RisePath -Name Root }
    if ($null -eq $Runner) {
        $Runner = {
            param($FilePath, $Arguments, $Seconds)
            $start = New-Object System.Diagnostics.ProcessStartInfo
            $start.FileName = $FilePath
            $start.Arguments = $Arguments
            $start.UseShellExecute = $false
            $start.CreateNoWindow = $true
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $process = [System.Diagnostics.Process]::Start($start)
            $standardOutput = $process.StandardOutput.ReadToEndAsync()
            $standardError = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit($Seconds * 1000)) {
                try { $process.Kill() } catch { Write-Verbose 'het proces liet zich niet stoppen' }
                $process.Dispose()
                return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
            }
            $process.WaitForExit()
            $code = [int] $process.ExitCode
            $text = [string] $standardOutput.Result
            $null = $standardError.Result
            $process.Dispose()
            return [pscustomobject]@{ ExitCode = $code; Output = $text; TimedOut = $false }
        }
    }
    $arguments = '--validate --root "' + $RootPath + '" --check-files'
    try {
        $run = & $Runner $ShellPath $arguments $TimeoutSeconds
        $first = ''
        $lines = @(([string] (Get-RisePropertyValue $run 'Output')) -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
        if ($lines.Count -gt 0) { $first = ConvertTo-RiseAscii -Text ([string] $lines[0]).Trim() -MaxLength 120 }
        $exit = Get-RisePropertyValue $run 'ExitCode'
        if (($exit -isnot [int]) -and ($exit -isnot [long])) { $exit = -1 }
        return [pscustomobject]@{ ExitCode = [int] $exit; Output = $first; TimedOut = ((Get-RisePropertyValue $run 'TimedOut') -eq $true) }
    }
    catch {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
    }
}

# De taak 'RISE Boot Canary': bij elke opstart (vertraagd), als SYSTEM, acceptance.ps1 -Apply -Canary -RecordState -Ladder -Phase boot: een tijdelijke standaardgebruiker start een programma dat AppLocker weigert, en het
# resultaat staat in state\enforcement.json voor deze opstart (de probe-check enforcementProven). Het script start met de call-operator (zie New-RiseScriptCommandLine), niet met -File. De taak draait nooit twee keer tegelijk
# (IgnoreNew), heeft een tijdslimiet van 30 minuten en probeert het niet opnieuw bij een fout: de probe meldt het dan als applocker-proof-error of applocker-not-enforcing.
function New-RiseBootCanaryTaskXml {
    [CmdletBinding()]
    param(
        [string] $ScriptPath = 'C:\RISE\bin\acceptance.ps1',
        [string] $PowerShellPath,
        [ValidateRange(1, 30)][int] $MaxMinutes = 4,
        [ValidateRange(5, 120)][int] $IntervalSeconds = 20
    )
    if (-not $PowerShellPath) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $PowerShellPath = Join-Path $windows 'System32\WindowsPowerShell\v1.0\powershell.exe'
    }
    $arguments = New-RiseScriptCommandLine -ScriptPath $ScriptPath -ScriptArguments ('-Apply -Canary -RecordState -Ladder -Phase boot -MaxMinutes ' + $MaxMinutes + ' -IntervalSeconds ' + $IntervalSeconds)
    $lines = @(
        '<?xml version="1.0" encoding="UTF-16"?>',
        '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
        '  <RegistrationInfo>',
        '    <Description>RISE: bewijs bij elke opstart dat AppLocker een student weigert (een tijdelijke standaardgebruiker start een geweigerd programma). Het resultaat staat in C:\RISE\state\enforcement.json.</Description>',
        '  </RegistrationInfo>',
        '  <Triggers>',
        '    <BootTrigger>',
        '      <Enabled>true</Enabled>',
        '      <Delay>PT45S</Delay>',
        '    </BootTrigger>',
        '  </Triggers>',
        '  <Principals>',
        '    <Principal id="Author">',
        '      <UserId>S-1-5-18</UserId>',
        '      <RunLevel>HighestAvailable</RunLevel>',
        '    </Principal>',
        '  </Principals>',
        '  <Settings>',
        '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
        '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
        '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
        '    <AllowHardTerminate>true</AllowHardTerminate>',
        '    <StartWhenAvailable>false</StartWhenAvailable>',
        '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
        '    <AllowStartOnDemand>true</AllowStartOnDemand>',
        '    <Enabled>true</Enabled>',
        '    <Hidden>false</Hidden>',
        '    <ExecutionTimeLimit>PT30M</ExecutionTimeLimit>',
        '    <Priority>7</Priority>',
        '  </Settings>',
        '  <Actions Context="Author">',
        '    <Exec>',
        ('      <Command>' + [System.Security.SecurityElement]::Escape($PowerShellPath) + '</Command>'),
        ('      <Arguments>' + [System.Security.SecurityElement]::Escape($arguments) + '</Arguments>'),
        '    </Exec>',
        '  </Actions>',
        '</Task>'
    )
    return ($lines -join "`r`n")
}

#endregion

Export-ModuleMember -Function *-Rise*
