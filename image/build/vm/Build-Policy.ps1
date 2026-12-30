# Build-Policy.ps1 - bouwt C:\RISE\policy\ op de build-VM, precies zoals de eerste start het verwacht.
# Windows PowerShell 5.1, alleen ASCII. Dit is de stap 'policy' na de pakketten (image/build/post-pack-steps.json).
# Zonder -Apply is dit een plan: het script leest alleen, controleert de invoer en schrijft op wat het zou doen.
#
# Invoer (op de VM):
#   C:\RISE-build\config.json            de gekozen configuratie van de build (klasse build in het manifest)
#   C:\RISE-build\policy\**               de bronnen en de generatoren van image/policy
#   C:\RISE\bin\** en C:\RISE\probe.ps1   de RISE-scripts en -modules (runtime, al neergezet)
#   C:\RISE\packs\<pakket>\pack.json      de beschrijving van elk pakket van de configuratie
#   C:\Program Files\RISE\Shell\RiseShell.exe   de gecompileerde shell (stap 'shell')
#   C:\RISE\bin\RiseLaunchHelper.exe     de hulp-exe van de launcher (stap 'launchhelper'); hij staat op hash op de toegestane lijst
#                                        en zijn hash staat in manifest.json (elke bouw geeft een andere hash: draai deze stap na 'launchhelper')
#   C:\RISE\vendor\*.msi                 de installatiebestanden van de AVD-agent en de boot loader (stap 'vendor', Add-AvdVendor.ps1; mag ontbreken): op hash op de
#                                        toegestane lijst en in manifest.json met pad, SHA-256 en versie; register-host.ps1 controleert ze daartegen voor msiexec
# Uitvoer: C:\RISE\policy\ (zie image/build/vm/README.md voor de boom en de vorm van manifest.json).
# -Root en -BuildRoot verleggen de twee mappen, -ShellDirectory de map van de shell, -LibPath de modules van de
# runtime. -Compiler, -Scanner, -FolderScanner, -LogResizer en -PlatformPathChecker zijn haken voor tests: ze vervangen ConvertFrom-CIPolicy, de scan van
# ConfigCI, de scan van de map Windows (Get-RiseWritableWindowsFolders), het zetten van de grootte van het logboek van Code Integrity (wevtutil) en de controle van de schrijfrechten op de
# platformpaden (Test-RisePlatformPaths, stap 4b).
#
# Modus van applicatiecontrole: appControl.mode van de configuratie geldt voor de verbodsbasis en de toegestane lijst samen;
# appControl.denyBase en appControl.allowList overschrijven hem per beleid (zodat de eerste gehandhaafde bouw alleen de verbodsbasis
# kan handhaven). -AppControlMode wint van mode, niet van een override. Een bouw waarin een van beide nog audit is, is een auditversie
# en nooit bruikbaar voor een examen; mode enforced met een override audit is een fout (mode-override-audit).
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $BuildRoot = 'C:\RISE-build',
    [ValidateSet('audit', 'enforced')]
    [string] $AppControlMode,
    [string] $ShellDirectory = (Join-Path $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }) 'RISE\Shell'),
    [string] $LibPath = (Join-Path $Root 'bin\lib'),
    [string] $ConfigPath = (Join-Path $BuildRoot 'config.json'),
    [switch] $AllowSkeleton,
    [scriptblock] $Compiler,
    [scriptblock] $Scanner,
    [scriptblock] $FolderScanner,
    [scriptblock] $LogResizer,
    [scriptblock] $PlatformPathChecker
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:ExitCode = 0

function Write-Line {
    param([string] $Text)
    Write-Output $Text
}

# --- JSON schrijven: vaste volgorde, vaste inspringing, LF, alleen ASCII ----------------------------------------------

function ConvertTo-JsonString {
    param([string] $Text)
    $builder = New-Object System.Text.StringBuilder
    [void] $builder.Append('"')
    foreach ($character in $Text.ToCharArray()) {
        $code = [int] $character
        if ($code -eq 34) { [void] $builder.Append('\"') }
        elseif ($code -eq 92) { [void] $builder.Append('\\') }
        elseif ($code -eq 10) { [void] $builder.Append('\n') }
        elseif ($code -eq 13) { [void] $builder.Append('\r') }
        elseif ($code -eq 9) { [void] $builder.Append('\t') }
        elseif ($code -lt 32 -or $code -gt 126) { [void] $builder.Append('\u' + $code.ToString('x4')) }
        else { [void] $builder.Append($character) }
    }
    [void] $builder.Append('"')
    return $builder.ToString()
}

function ConvertTo-JsonText {
    param($Value, [int] $Level = 0)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long]) { return ([string] $Value) }
    if ($Value -is [string]) { return (ConvertTo-JsonString -Text $Value) }
    $inner = '  ' * ($Level + 1)
    $outer = '  ' * $Level
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Count -eq 0) { return '{}' }
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($key in $Value.Keys) {
            [void] $parts.Add($inner + (ConvertTo-JsonString -Text ([string] $key)) + ': ' + (ConvertTo-JsonText -Value $Value[$key] -Level ($Level + 1)))
        }
        return ('{' + "`n" + ($parts -join (',' + "`n")) + "`n" + $outer + '}')
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = @($Value)
        if ($items.Count -eq 0) { return '[]' }
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($item in $items) { [void] $parts.Add($inner + (ConvertTo-JsonText -Value $item -Level ($Level + 1))) }
        return ('[' + "`n" + ($parts -join (',' + "`n")) + "`n" + $outer + ']')
    }
    throw ('json-type: ' + $Value.GetType().FullName)
}

function Write-TextFile {
    param([string] $Path, [string] $Text)
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.ASCIIEncoding))
}

function Get-Sha256 {
    param([string] $Path)
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $algorithm = [System.Security.Cryptography.SHA256]::Create()
        try { return (($algorithm.ComputeHash($stream) | ForEach-Object { $_.ToString('x2') }) -join '') }
        finally { $algorithm.Dispose() }
    }
    finally { $stream.Dispose() }
}

function Get-Member2 {
    # Een eigenschap van een JSON-object, of de standaardwaarde als ze ontbreekt (werkt onder StrictMode).
    param($Object, [string] $Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

# --- Invoer lezen -------------------------------------------------------------------------------------------------------

function Read-BuildConfig {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('config-missing: ' + $Path + ' ontbreekt. De manifestregel voor de configuratie (klasse build, C:\RISE-build\config.json) zet hem neer.')
    }
    $config = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    $packs = @(Get-Member2 $config 'packs' @() | ForEach-Object { [string] $_ })
    if ($packs.Count -lt 1) { throw 'config-packs: de configuratie noemt geen pakketten.' }
    $seen = @{}
    foreach ($name in $packs) {
        if ($name -cnotmatch '\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z') { throw ('config-pack-name: ongeldige pakketnaam ' + $name) }
        if ($seen.ContainsKey($name)) { throw ('config-pack-duplicate: ' + $name) }
        $seen[$name] = $true
    }
    $edge = Get-Member2 $config 'edge' $null
    $sites = @(Get-Member2 $edge 'allowedSites' @() | ForEach-Object { ([string] $_).ToLowerInvariant() })
    $siteSeen = @{}
    $uniqueSites = New-Object System.Collections.Generic.List[string]
    foreach ($site in $sites) {
        if ($site -cnotmatch '\A[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?\z') { throw ('config-site: ongeldige hostnaam ' + $site) }
        if (-not $siteSeen.ContainsKey($site)) { $siteSeen[$site] = $true; [void] $uniqueSites.Add($site) }
    }
    $appControl = Get-Member2 $config 'appControl' $null
    $mode = [string] (Get-Member2 $appControl 'mode' '')
    if ($mode -ne '' -and $mode -cne 'audit' -and $mode -cne 'enforced') { throw ('config-mode: appControl.mode is audit of enforced, niet ' + $mode) }
    # Per beleid een eigen modus: de verbodsbasis (denyBase) en de toegestane lijst (allowList). Zonder sleutel geldt mode.
    $denyBase = [string] (Get-Member2 $appControl 'denyBase' '')
    if ($denyBase -ne '' -and $denyBase -cne 'audit' -and $denyBase -cne 'enforced') { throw ('config-mode-deny-base: appControl.denyBase is audit of enforced, niet ' + $denyBase) }
    $allowList = [string] (Get-Member2 $appControl 'allowList' '')
    if ($allowList -ne '' -and $allowList -cne 'audit' -and $allowList -cne 'enforced') { throw ('config-mode-allow-list: appControl.allowList is audit of enforced, niet ' + $allowList) }
    # Het plafond van de hulpmiddelen voor toegankelijkheid (ceiling.json, accessibility): welke een profiel mag aanzetten.
    $accessibilitySection = Get-Member2 $config 'accessibility' $null
    $accessibilityList = New-Object System.Collections.Generic.List[string]
    foreach ($tool in @(Get-Member2 $accessibilitySection 'allowed' @())) {
        $toolName = [string] $tool
        if (@('magnifier', 'narrator', 'osk') -cnotcontains $toolName) { throw ('config-accessibility: accessibility.allowed noemt ' + $toolName + '; toegestaan zijn magnifier, narrator en osk (utilman en sethc staan buiten het plafond).') }
        if ($accessibilityList.Contains($toolName)) { throw ('config-accessibility-duplicate: ' + $toolName) }
        [void] $accessibilityList.Add($toolName)
    }
    $sortedAccessibility = $accessibilityList.ToArray()
    [System.Array]::Sort($sortedAccessibility, [System.StringComparer]::Ordinal)
    # De hosts doen geen updates (hostUpdates, standaard niets); alleen de definities van Microsoft Defender Antivirus zijn een keuze.
    $hostUpdates = Get-Member2 $config 'hostUpdates' $null
    $defenderDefinitions = Get-Member2 $hostUpdates 'defenderDefinitions' $false
    if ($defenderDefinitions -isnot [bool]) { throw 'config-host-updates: hostUpdates.defenderDefinitions is true of false.' }
    # Het netwerk per examen: mag een profiel eigen eindpunten noemen (network.endpoints)? Standaard allow; de keuze komt in ceiling.json.
    $examNetwork = Get-Member2 $config 'examNetwork' $null
    $profileEndpoints = [string] (Get-Member2 $examNetwork 'profileEndpoints' 'allow')
    if ($profileEndpoints -cne 'allow' -and $profileEndpoints -cne 'none') { throw ('config-exam-network: examNetwork.profileEndpoints is allow of none, niet ' + $profileEndpoints) }
    return [pscustomobject]@{ Packs = $packs; Sites = $uniqueSites.ToArray(); Mode = $mode; DenyBase = $denyBase; AllowList = $allowList; Accessibility = $sortedAccessibility; DefenderDefinitions = [bool] $defenderDefinitions; ProfileEndpoints = $profileEndpoints }
}

function Get-PackProgram {
    # De programma's van een pakket waaraan een firewallregel kan worden gebonden: de startbestanden en de
    # kindprocessen (.exe en .com), als volledige paden. De paden volgen dezelfde regels als de AppLocker-regels van
    # apply-profile.ps1 (Get-RisePackChildren en het pad van een startbestand).
    param($Pack)
    $installDir = ([string] $Pack.installDir).TrimEnd('\')
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($start in @($Pack.startFiles)) {
        $relative = ([string] $start.path).Replace('/', '\')
        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($installDir, $relative))
        if ($full -match '(?i)\.(exe|com)\z') { [void] $paths.Add($full) }
    }
    foreach ($child in (Get-RisePackChildren -Pack $Pack)) { [void] $paths.Add([string] $child) }
    $unique = @{}
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($path in $paths) {
        $key = $path.ToLowerInvariant()
        if (-not $unique.ContainsKey($key)) { $unique[$key] = $true; [void] $result.Add($path) }
    }
    $sorted = $result.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::OrdinalIgnoreCase)
    return , $sorted
}

function New-PackFirewallRules {
    # Een regel per eindpunt en per programma: pack.json koppelt een eindpunt niet aan een programma, dus elk programma van
    # het pakket mag elk eindpunt van het pakket bereiken. De regel is altijd aan een programma gebonden.
    param([string] $PackName, $Pack, [string[]] $Programs)
    $endpoints = @(Get-Member2 $Pack 'endpoints' @())
    $rules = New-Object System.Collections.Generic.List[object]
    if ($endpoints.Count -eq 0) { return , @() }
    if ($Programs.Count -eq 0) { throw ('pack-endpoints-no-program: ' + $PackName + ' heeft eindpunten maar geen programma (.exe of .com) om de regels aan te binden.') }
    $endpointIndex = 0
    foreach ($endpoint in $endpoints) {
        $endpointIndex++
        $hostName = ([string] $endpoint.host).ToLowerInvariant()
        # http en https zijn voor de VM-firewall TCP: het protocol van het eindpunt zegt de centrale firewall welke regel het wordt.
        $protocolName = ([string] $endpoint.protocol).ToLowerInvariant()
        if (@('http', 'https', 'tcp', 'udp') -cnotcontains $protocolName) { throw ('pack-endpoint-protocol: ' + $PackName + ' eindpunt ' + $endpointIndex) }
        if (($protocolName -ceq 'http' -or $protocolName -ceq 'https') -and $hostName -match '\A[0-9]{1,3}(\.[0-9]{1,3}){3}\z') {
            throw ('pack-endpoint-host: ' + $PackName + ' eindpunt ' + $endpointIndex + ': http en https vragen een FQDN, geen IPv4-adres.')
        }
        $protocol = 'TCP'
        if ($protocolName -ceq 'udp') { $protocol = 'UDP' }
        $purpose = [string] (Get-Member2 $endpoint 'purpose' '')
        $description = ('Eindpunt van ' + $PackName + ': ' + $purpose)
        if ($description.Length -gt 200) { $description = $description.Substring(0, 200) }
        $programIndex = 0
        foreach ($program in $Programs) {
            $programIndex++
            $rule = [ordered]@{
                name = ('rise-pack-' + $PackName + '-' + $endpointIndex + '-' + $programIndex)
                description = $description
                action = 'Allow'
                direction = 'Outbound'
                protocol = $protocol
            }
            # Een IPv4-adres als eindpunt is een remoteAddress; hosts in een regel zijn hostnamen.
            if ($hostName -match '\A[0-9]{1,3}(\.[0-9]{1,3}){3}\z') { $rule['remoteAddresses'] = @($hostName) }
            else { $rule['hosts'] = @($hostName) }
            $rule['remotePorts'] = @($endpoint.ports | ForEach-Object { [int] $_ })
            $rule['program'] = $program
            [void] $rules.Add($rule)
        }
    }
    return , $rules.ToArray()
}

# --- Stappen ------------------------------------------------------------------------------------------------------------

function ConvertTo-PlainObject {
    # Maakt van de uitkomst van ConvertFrom-Json (PSCustomObject en arrays) geordende woordenboeken en arrays, zodat
    # ConvertTo-JsonText ze in dezelfde volgorde kan schrijven.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $map = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $map[[string] $property.Name] = ConvertTo-PlainObject -Value $property.Value }
        return $map
    }
    if ($Value -is [System.Array]) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Value) { [void] $list.Add((ConvertTo-PlainObject -Value $item)) }
        return , $list.ToArray()
    }
    return $Value
}

function Add-WritableFolders {
    # De scan van de map Windows op deze build-VM (na de installatie van de pakketten): een map waarin gebruikers kunnen
    # schrijven en die nog geen uitzondering op de regel voor Windows is, komt als uitzondering op pad in het gekopieerde
    # applocker.json. Zo dekt het beleid ook mappen die software op dit image heeft gemaakt. Is er niets nieuws, dan blijft
    # het bestand een kopie van de bron. Geeft het aantal gevonden en toegevoegde mappen terug.
    param([string] $PolicyRoot, [scriptblock] $Scanner, [string] $LibPath)
    $targetPath = Join-Path $PolicyRoot 'applocker\applocker.json'
    if ($null -ne $Scanner) { $found = @(& $Scanner) }
    else {
        Import-Module -Name (Join-Path $LibPath 'RiseAppControl.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $found = @((Get-RiseWritableWindowsFolders).Folders)
    }
    $document = [System.IO.File]::ReadAllText($targetPath) | ConvertFrom-Json
    $windowsFolder = Get-Member2 $document 'windowsFolder' $null
    $covered = @(@(Get-Member2 $windowsFolder 'pathExceptions' @()) | ForEach-Object { ([string] $_.path).TrimEnd('*') })
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($folder in $found) {
        $relative = ([string] $folder.Relative).TrimEnd('\')
        if ($relative -cnotmatch '\A%WINDIR%\\[^*?<>|"]+\z' -or $relative.Contains('..')) { throw ('writable-folder-invalid: ' + $relative + ' is geen map onder %WINDIR% die als pad-uitzondering kan.') }
        $isCovered = $false
        foreach ($cover in $covered) {
            if (($relative + '\').StartsWith($cover, [System.StringComparison]::OrdinalIgnoreCase)) { $isCovered = $true; break }
        }
        if (-not $isCovered) { [void] $candidates.Add([pscustomobject]@{ Relative = $relative; Rights = [string] (Get-Member2 $folder 'Rights' '') }) }
    }
    # Alleen de bovenste nieuwe mappen: een uitzondering op X\* dekt ook alles onder X.
    $kept = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($candidates | Sort-Object -Property @{ Expression = { $_.Relative.ToLowerInvariant() } })) {
        $isBelow = $false
        foreach ($other in $kept) {
            if (($item.Relative + '\').StartsWith(($other.Relative + '\'), [System.StringComparison]::OrdinalIgnoreCase)) { $isBelow = $true; break }
        }
        if (-not $isBelow) { [void] $kept.Add($item) }
    }
    if ($kept.Count -gt 500) { throw ('writable-folders-many: de scan vond ' + $kept.Count + ' nieuwe beschrijfbare mappen onder Windows; dat is geen normaal image.') }
    if ($kept.Count -gt 0) {
        $plain = ConvertTo-PlainObject -Value $document
        foreach ($item in $kept) {
            $rights = $item.Rights
            if ($rights.Length -gt 120) { $rights = $rights.Substring(0, 120) }
            $note = 'Gevonden door de scan tijdens de bouw'
            if ($rights -ne '') { $note = $note + ': ' + $rights }
            $plain['windowsFolder']['pathExceptions'] = @($plain['windowsFolder']['pathExceptions']) + , ([ordered]@{ path = ($item.Relative + '\*'); evidence = 'gemeten'; source = @('meting-bouw'); note = ($note + '.') })
        }
        Write-TextFile -Path $targetPath -Text ((ConvertTo-JsonText -Value $plain) + "`n")
        # Dezelfde lezer als de eerste start: wat die niet kan lezen, laat de build mislukken.
        Import-Module -Name (Join-Path $LibPath 'RiseAppControl.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
        $null = Get-RiseAppLockerXml -PolicyRoot $PolicyRoot -Apps @()
    }
    return [pscustomobject]@{ Found = $found.Count; Added = $kept.Count; Folders = @($kept | ForEach-Object { $_.Relative }) }
}

$script:CodeIntegrityLogName = 'Microsoft-Windows-CodeIntegrity/Operational'
$script:CodeIntegrityLogBytes = 67108864

function Set-CodeIntegrityLogSize {
    # Zet de maximale grootte van het logboek van Code Integrity op 64 MB (wevtutil sl) en leest haar terug (wevtutil gl, regel maxSize). De haak
    # -LogResizer (tests) krijgt de naam en de grootte en geeft de teruggelezen grootte terug. Een mislukking of een andere grootte is een fout (ci-log-size).
    $size = 0
    try {
        if ($null -ne $LogResizer) {
            $size = [long] (& $LogResizer $script:CodeIntegrityLogName $script:CodeIntegrityLogBytes)
        }
        else {
            $tool = Get-RiseNativePath -Relative 'wevtutil.exe'
            $previous = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $setOutput = @(& $tool sl $script:CodeIntegrityLogName ('/ms:' + $script:CodeIntegrityLogBytes) 2>&1 | ForEach-Object { $_.ToString() })
                $setExit = [int] $LASTEXITCODE
                $getOutput = @(& $tool gl $script:CodeIntegrityLogName 2>&1 | ForEach-Object { $_.ToString() })
                $getExit = [int] $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $previous }
            if ($setExit -ne 0) { throw ('wevtutil sl gaf afsluitcode ' + $setExit + ': ' + (($setOutput -join ' ').Trim())) }
            if ($getExit -ne 0) { throw ('wevtutil gl gaf afsluitcode ' + $getExit + ': ' + (($getOutput -join ' ').Trim())) }
            $line = @($getOutput | Where-Object { $_ -match '^\s*maxSize:\s*[0-9]+\s*$' } | Select-Object -First 1)
            if ($line.Count -eq 0) { throw 'wevtutil gl noemt maxSize niet.' }
            $size = [long] ([regex]::Match([string] $line[0], '[0-9]+').Value)
        }
    }
    catch {
        throw ('ci-log-size: ' + $_.Exception.Message)
    }
    if ($size -ne $script:CodeIntegrityLogBytes) { throw ('ci-log-size: de grootte van ' + $script:CodeIntegrityLogName + ' is ' + $size + ' bytes na het zetten, gevraagd was ' + $script:CodeIntegrityLogBytes + '.') }
    return $size
}

function Invoke-BuildPolicy {
    $rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    $buildFull = [System.IO.Path]::GetFullPath($BuildRoot).TrimEnd('\')
    $shellFull = [System.IO.Path]::GetFullPath($ShellDirectory).TrimEnd('\')
    $policyRoot = Join-Path $rootFull 'policy'
    $sourceRoot = Join-Path $buildFull 'policy'
    $mode = 'plan'
    if ($Apply) { $mode = 'apply' }
    Write-Line ('Build-Policy.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets geschreven; met -Apply bouwt dit script C:\RISE\policy.' } else { '' }))

    # 1. De invoer
    $config = Read-BuildConfig -Path $ConfigPath
    $selected = $AppControlMode
    $modeSource = 'parameter'
    if (-not $selected) { $selected = $config.Mode; $modeSource = 'configuratie' }
    if (-not $selected) { $selected = 'audit'; $modeSource = 'standaard' }
    Write-Line ('- modus van applicatiecontrole: ' + $selected + ' (' + $modeSource + ')')
    # Per beleid: een override van de configuratie wint van de modus voor beide.
    $denyMode = $selected
    $allowMode = $selected
    $denySource = $modeSource
    $allowSource = $modeSource
    if ($config.DenyBase) { $denyMode = $config.DenyBase; $denySource = 'configuratie' }
    if ($config.AllowList) { $allowMode = $config.AllowList; $allowSource = 'configuratie' }
    if ($selected -ceq 'enforced' -and ($denyMode -ceq 'audit' -or $allowMode -ceq 'audit')) {
        throw ('mode-override-audit: de modus is enforced, maar ' + $(if ($denyMode -ceq 'audit') { 'de verbodsbasis' } else { 'de toegestane lijst' }) + ' staat op audit. Een gehandhaafde bouw heeft geen van beide beleidsregels in auditmodus. Kies mode audit met een override enforced (een testbouw, nooit voor een examen) of haal de override weg.')
    }
    $denyAudit = ($denyMode -ceq 'audit')
    $allowAudit = ($allowMode -ceq 'audit')
    if ($config.DenyBase -or $config.AllowList) {
        Write-Line ('- modus per beleid: verbodsbasis ' + $denyMode + ' (' + $denySource + '), toegestane lijst ' + $allowMode + ' (' + $allowSource + ')' + $(if ($denyAudit -or $allowAudit) { '; een van beide is audit: dit is een auditversie en nooit bruikbaar voor een examen' } else { '' }))
    }
    Write-Line ('- pakketten: ' + ($config.Packs -join ', ') + '; websites in het plafond: ' + $config.Sites.Count + '; toegankelijkheid in het plafond: ' + $(if ($config.Accessibility.Count -gt 0) { $config.Accessibility -join ',' } else { 'geen' }))

    $required = @(
        (Join-Path $sourceRoot 'appcontrol\RiseAppControlPolicy.psm1'),
        (Join-Path $sourceRoot 'appcontrol\block-list.json'),
        (Join-Path $sourceRoot 'appcontrol\platform-signers.json'),
        (Join-Path $sourceRoot 'applocker\applocker.json'),
        (Join-Path $sourceRoot 'firewall\base.json'),
        (Join-Path $LibPath 'RiseVm.psm1'),
        (Join-Path $LibPath 'RisePolicy.psm1'),
        (Join-Path $rootFull 'probe.ps1')
    )
    foreach ($path in $required) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw ('input-missing: ' + $path) }
    }
    if (-not (Test-Path -LiteralPath (Join-Path $sourceRoot 'registry') -PathType Container)) { throw ('input-missing: ' + (Join-Path $sourceRoot 'registry')) }
    if (-not (Test-Path -LiteralPath (Join-Path $rootFull 'bin') -PathType Container)) { throw ('input-missing: ' + (Join-Path $rootFull 'bin')) }
    $shellExe = Join-Path $shellFull 'RiseShell.exe'
    if (-not (Test-Path -LiteralPath $shellExe -PathType Leaf)) { throw ('shell-missing: ' + $shellExe + ' ontbreekt. Draai eerst de stap shell (Build-Shell.ps1).') }
    # De hulp-exe van de launcher (RiseLaunchHelper.exe, stap launchhelper): de tweede route van de launcher, voor als Add-Type niet lukt (Constrained Language Mode, of een beleid dat de gecompileerde klasse weigert); SYSTEM start de student dan via deze exe.
    # Add-Type zelf werkte onder de gehandhaafde toegestane lijst, die optie 19 (Dynamic Code Security) heeft, in een FullLanguage-script van het image [GEMETEN, runs 52303837102 en 52359690287: de launcher meldt language-mode=FullLanguage, 43 en 44 starten;
    # de route is AFGELEID uit het Detail: zonder launcher=helper is het Add-Type]. De exe staat daarom alleen als terugval op hash op de lijst; of hij zelf onder de gehandhaafde lijst draait, is NIET gemeten.
    $helperExe = Join-Path $rootFull 'bin\RiseLaunchHelper.exe'
    if (-not (Test-Path -LiteralPath $helperExe -PathType Leaf)) { throw ('helper-missing: ' + $helperExe + ' ontbreekt. Draai eerst de stap launchhelper (Build-LaunchHelperStep.ps1 of C:\RISE\bin\Build-LaunchHelper.ps1).') }
    # De installatiebestanden van de AVD-agent en de boot loader (stap vendor, Add-AvdVendor.ps1): op hash op de toegestane lijst en in manifest.json, zodat register-host.ps1 ze controleert.
    # C:\RISE\vendor bevat alleen die twee bestanden, een van elke soort; een bouw zonder de stap vendor heeft de map niet (register-host.ps1 heeft dan -AgentMsi en -BootLoaderMsi nodig).
    $vendorDirectory = Join-Path $rootFull 'vendor'
    $vendorFiles = @()
    if (Test-Path -LiteralPath $vendorDirectory -PathType Container) { $vendorFiles = @(Get-ChildItem -LiteralPath $vendorDirectory -File | Sort-Object -Property Name) }
    $vendorKinds = @{}
    foreach ($vendorFile in $vendorFiles) {
        $vendorMatch = [regex]::Match($vendorFile.Name, '^Microsoft\.RDInfra\.(RDAgent|RDAgentBootLoader)\.Installer-x64-(?<version>[0-9]+(\.[0-9]+){3})\.msi$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if (-not $vendorMatch.Success) { throw ('vendor-unexpected: ' + $vendorFile.FullName + ' is geen installatiebestand van de AVD-agent of de boot loader; C:\RISE\vendor bevat alleen die twee.') }
        $kind = $vendorMatch.Groups[1].Value.ToLowerInvariant()
        if ($vendorKinds.ContainsKey($kind)) { throw ('vendor-ambiguous: er is meer dan een installatiebestand van ' + $kind + ' in ' + $vendorDirectory + '.') }
        $vendorKinds[$kind] = $vendorMatch.Groups['version'].Value
    }

    foreach ($moduleFile in @((Join-Path $LibPath 'RiseVm.psm1'), (Join-Path $LibPath 'RisePolicy.psm1'), (Join-Path $sourceRoot 'appcontrol\RiseAppControlPolicy.psm1'))) {
        Import-Module -Name $moduleFile -Force -Global -DisableNameChecking -ErrorAction Stop
    }

    # 2. De pakketten
    $packs = New-Object System.Collections.Generic.List[object]
    foreach ($name in $config.Packs) {
        $packFile = Join-Path $rootFull ('packs\' + $name + '\pack.json')
        if (-not (Test-Path -LiteralPath $packFile -PathType Leaf)) { throw ('pack-missing: ' + $packFile + ' ontbreekt.') }
        $pack = [System.IO.File]::ReadAllText($packFile) | ConvertFrom-Json
        $check = Test-RisePack -Pack $pack -ExpectedName $name
        if (-not $check.Valid) { throw ('pack-invalid: ' + $name + ' (' + ($check.Reasons -join ',') + ')') }
        # Get-PackProgram en New-PackFirewallRules geven een array met een komma terug; zet er daarom geen @() omheen.
        $programs = Get-PackProgram -Pack $pack
        $rules = New-PackFirewallRules -PackName $name -Pack $pack -Programs $programs
        $apps = @($pack.startFiles | ForEach-Object { [string] $_.id })
        [void] $packs.Add([pscustomobject]@{ Name = $name; Pack = $pack; InstallDir = [string] $pack.installDir; Programs = $programs; Rules = $rules; Apps = $apps })
        Write-Line ('- pakket ' + $name + ': ' + $apps.Count + ' applicatie(s), ' + $programs.Count + ' programma(s), ' + @($pack.endpoints).Count + ' eindpunt(en), ' + $rules.Count + ' firewallregel(s)')
    }

    # 3. De RISE-bestanden die het basisbeleid op hash toestaat
    $riseFiles = New-Object System.Collections.Generic.List[string]
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $rootFull 'bin') -Recurse -File)) {
        if ($file.Extension -in '.ps1', '.psm1', '.psd1') { [void] $riseFiles.Add($file.FullName) }
    }
    [void] $riseFiles.Add((Join-Path $rootFull 'probe.ps1'))
    [void] $riseFiles.Add($shellExe)
    [void] $riseFiles.Add($helperExe)
    foreach ($vendorFile in $vendorFiles) { [void] $riseFiles.Add($vendorFile.FullName) }
    $sortedRise = $riseFiles.ToArray()
    [System.Array]::Sort($sortedRise, [System.StringComparer]::OrdinalIgnoreCase)
    Write-Line ('- RISE-bestanden op hash: ' + $sortedRise.Count + ' (scripts, modules, probe.ps1, RiseShell.exe, RiseLaunchHelper.exe en ' + $vendorFiles.Count + ' installatiebestand(en) van de AVD-agent)')
    foreach ($vendorFile in $vendorFiles) {
        $vendorVersion = ([regex]::Match($vendorFile.Name, '-(?<version>[0-9]+(\.[0-9]+){3})\.msi$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)).Groups['version'].Value
        Write-Line ('- AVD-installatiebestand: ' + $vendorFile.Name + ' (versie ' + $vendorVersion + ', ' + $vendorFile.Length + ' bytes)')
    }
    if ($vendorFiles.Count -eq 0) { Write-Line '- WAARSCHUWING: geen installatiebestanden van de AVD-agent in C:\RISE\vendor (stap vendor niet gedraaid): register-host.ps1 heeft dan -AgentMsi en -BootLoaderMsi nodig en de toegestane lijst kent ze niet.' }

    # 4. De ondertekenaars van de platformonderdelen: een gehandhaafde toegestane lijst weigert ze onopgelost
    $signers = @(Get-RiseAppControlPlatformSigners -Path (Join-Path $sourceRoot 'appcontrol\platform-signers.json'))
    $unresolved = @($signers | Where-Object { -not $_.IsResolved } | ForEach-Object { $_.Id })
    if ($unresolved.Count -gt 0) {
        if (-not $allowAudit) { throw ('platform-signers-unresolved: een gehandhaafd beleid weigert zolang platform-signers.json onopgeloste onderdelen heeft: ' + ($unresolved -join ', ') + '. Bouw eerst een auditversie (appControl.mode audit, of appControl.allowList audit met alleen de verbodsbasis gehandhaafd) en vul het bestand (proef 2).') }
        Write-Line ('- WAARSCHUWING: platformonderdelen zonder vastgestelde ondertekenaar (alleen toegestaan zolang de toegestane lijst in audit staat): ' + ($unresolved -join ', '))
    }

    # 4b. De pad-regels van de platformonderdelen (veld paths van platform-signers.json). Een pad-regel vertrouwt elk bestand op dat pad, dus alleen beheerders mogen erin schrijven
    # (Learn: App Control weigert de regel anders zelf ook). Een gehandhaafde toegestane lijst weigert een schrijfrecht voor een niet-beheerder en een controle die niet kon worden afgerond.
    # In een auditversie is het een waarschuwing: er wordt dan niets vertrouwd, en de bouw moet de meting van de auditronde nog kunnen leveren. Alleen lezen, dus ook in het plan.
    $platformPaths = @(Get-RiseAppControlPlatformPaths -Path (Join-Path $sourceRoot 'appcontrol\platform-signers.json'))
    if ($platformPaths.Count -eq 0) {
        Write-Line '- platformpaden: platform-signers.json heeft geen pad-regels (veld paths); er is niets te controleren.'
    }
    else {
        if ($null -ne $PlatformPathChecker) { $pathCheck = & $PlatformPathChecker $platformPaths }
        else { $pathCheck = Test-RisePlatformPaths -Paths $platformPaths }
        $pathProblems = New-Object System.Collections.Generic.List[string]
        $pathIncomplete = New-Object System.Collections.Generic.List[string]
        foreach ($pathEntry in @($pathCheck.Entries)) {
            $entryProblems = @($pathEntry.Violations)
            Write-Line ('- platformpad ' + $pathEntry.Id + ' ' + $pathEntry.Pattern + ': ' + $pathEntry.Folders + ' map(pen) en ' + $pathEntry.Files + ' bestand(en) gecontroleerd, ' + $entryProblems.Count + ' probleem/problemen' + $(if (-not $pathEntry.Complete) { ', ONVOLLEDIG' } else { '' }))
            foreach ($problem in @($entryProblems | Select-Object -First 8)) { Write-Line ('    ' + $problem) }
            if ($entryProblems.Count -gt 8) { Write-Line ('    ... en ' + ($entryProblems.Count - 8) + ' meer') }
            foreach ($note in @($pathEntry.Warnings)) { Write-Line ('    waarschuwing: ' + $note) }
            foreach ($problem in $entryProblems) { [void] $pathProblems.Add($pathEntry.Id + ': ' + $problem) }
            if (-not $pathEntry.Complete) { [void] $pathIncomplete.Add($pathEntry.Id) }
        }
        if ($pathProblems.Count -gt 0) {
            $sample = (@($pathProblems | Select-Object -First 3)) -join '; '
            if (-not $allowAudit) { throw ('platform-path-writable: een gehandhaafde toegestane lijst vertrouwt paden waarin een niet-beheerder kan schrijven (' + $pathProblems.Count + '): ' + $sample + '. Herstel de rechten in het image of haal het pad uit platform-signers.json.') }
            Write-Line ('- WAARSCHUWING: ' + $pathProblems.Count + ' schrijfrecht(en) voor niet-beheerders op platformpaden (alleen toegestaan zolang de toegestane lijst in audit staat; een gehandhaafde bouw weigert dit): ' + $sample)
        }
        if ($pathIncomplete.Count -gt 0) {
            if (-not $allowAudit) { throw ('platform-paths-incomplete: de controle van de platformpaden kon niet worden afgerond voor ' + ($pathIncomplete -join ', ') + ' (een map was niet te lezen of er waren te veel mappen); een gehandhaafde bouw weigert dat.') }
            Write-Line ('- WAARSCHUWING: de controle van de platformpaden is onvolledig voor ' + ($pathIncomplete -join ', '))
        }
    }

    $outputs = New-Object System.Collections.Generic.List[string]
    [void] $outputs.Add('appcontrol\base-allow.cip')
    [void] $outputs.Add('appcontrol\base-deny.cip')
    foreach ($item in $packs) { [void] $outputs.Add('appcontrol\packs\' + $item.Name + '.cip') }
    [void] $outputs.Add('applocker\applocker.json')
    [void] $outputs.Add('firewall\base.json')
    foreach ($item in $packs) { if ($item.Rules.Count -gt 0) { [void] $outputs.Add('firewall\packs\' + $item.Name + '.json') } }
    [void] $outputs.Add('gpo\machine\Registry.pol')
    [void] $outputs.Add('gpo\nonadmin\Registry.pol')
    [void] $outputs.Add('ceiling.json')
    [void] $outputs.Add('manifest.json')

    if (-not $Apply) {
        foreach ($relative in $outputs) { Write-Line ('PLAN: ' + (Join-Path $policyRoot $relative)) }
        Write-Line 'PLAN: de map Windows wordt gescand op mappen waarin gebruikers kunnen schrijven; wat nog geen uitzondering is, komt in applocker\applocker.json.'
        Write-Line ('PLAN: het logboek ' + $script:CodeIntegrityLogName + ' krijgt een maximale grootte van 64 MB (wevtutil sl); het script leest de grootte terug.')
        Write-Line 'PLAN: de modules en bronnen zijn gelezen en de pakketten gecontroleerd; er is niets geschreven.'
        return
    }

    # 5. Applicatiecontrole: XML maken, controleren en compileren
    $work = Join-Path $buildFull 'work\appcontrol'
    New-Item -ItemType Directory -Path (Join-Path $work 'packs') -Force | Out-Null
    $compile = $Compiler
    if ($null -eq $compile) { $compile = { param($XmlPath, $CipPath) ConvertTo-RiseCip -XmlPath $XmlPath -CipPath $CipPath } }
    $scan = $Scanner
    $skeleton = @{}
    if ($AllowSkeleton) { $skeleton['AllowSkeleton'] = $true }

    if ($null -ne $scan) { $riseInventory = & $scan 'rise' $sortedRise $null }
    else { $riseInventory = Get-RiseCiFileInventory -Files $sortedRise -Level Hash -IncludeScripts }
    $allowXml = Join-Path $work 'base-allow.xml'
    $denyXml = Join-Path $work 'base-deny.xml'
    $allow = New-RiseAppControlAllowPolicy -OutputPath $allowXml -Audit:$allowAudit -RiseFileInventory $riseInventory -PlatformSignersPath (Join-Path $sourceRoot 'appcontrol\platform-signers.json') @skeleton
    $deny = New-RiseAppControlDenyPolicy -OutputPath $denyXml -Audit:$denyAudit -BlockListPath (Join-Path $sourceRoot 'appcontrol\block-list.json') @skeleton
    $xmlFiles = New-Object System.Collections.Generic.List[string]
    [void] $xmlFiles.Add($allowXml)
    [void] $xmlFiles.Add($denyXml)
    $packXml = @{}
    $packStats = @{}
    foreach ($item in $packs) {
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        if ($null -ne $scan) { $inventory = & $scan 'pack' @() $item.InstallDir }
        else { $inventory = Get-RiseCiFileInventory -Directory $item.InstallDir -Level FilePublisher }
        $scanSeconds = [int] [math]::Round($clock.Elapsed.TotalSeconds)
        $clock.Restart()
        $xml = Join-Path $work ('packs\' + $item.Name + '.xml')
        $supplemental = New-RisePackSupplemental -Pack $item.Pack -BasePolicyId $allow.PolicyId -OutputPath $xml -Inventory $inventory -ScanRoot $item.InstallDir -AllowedComObjects @()
        $generateSeconds = [int] [math]::Round($clock.Elapsed.TotalSeconds)
        $packXml[$item.Name] = $xml
        $packStats[$item.Name] = [pscustomobject]@{
            Supplemental = $supplemental
            ScanSeconds = $scanSeconds
            GenerateSeconds = $generateSeconds
            CompileSeconds = 0
            XmlBytes = (Get-Item -LiteralPath $xml).Length
            CipBytes = 0
        }
        [void] $xmlFiles.Add($xml)
    }
    # Een bouw met een beleid in gehandhaafde modus heeft optie 3 (auditmodus) daar nergens; een beleid in auditmodus heeft hem wel. Elk basisbeleid
    # volgt zijn eigen modus: de toegestane lijst (allow) en de verbodsbasis (deny).
    $allowEntry = @(Test-RiseAppControlPolicyMode -Path @($allowXml) -RequireEnforced:(-not $allowAudit))
    $denyEntry = @(Test-RiseAppControlPolicyMode -Path @($denyXml) -RequireEnforced:(-not $denyAudit))
    foreach ($entry in $allowEntry) {
        if ($entry.Mode -cne $allowMode) { throw ('mode-mismatch: ' + $entry.Name + ' heeft modus ' + $entry.Mode + ', gevraagd was ' + $allowMode) }
    }
    foreach ($entry in $denyEntry) {
        if ($entry.Mode -cne $denyMode) { throw ('mode-mismatch: ' + $entry.Name + ' heeft modus ' + $entry.Mode + ', gevraagd was ' + $denyMode) }
    }
    Write-Line ('- beleid gemaakt: ' + $allow.Name + ' (' + $allow.HashRules + ' hashregels, ' + $allow.SignerRules + ' ondertekenaarsregels), ' + $deny.Name + ' (' + $deny.DenyRules + ' verbodsregels)')

    $cipDirectory = Join-Path $policyRoot 'appcontrol'
    New-Item -ItemType Directory -Path (Join-Path $cipDirectory 'packs') -Force | Out-Null
    $null = & $compile $allowXml (Join-Path $cipDirectory 'base-allow.cip')
    $null = & $compile $denyXml (Join-Path $cipDirectory 'base-deny.cip')
    foreach ($item in $packs) {
        $cipPath = Join-Path $cipDirectory ('packs\' + $item.Name + '.cip')
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $null = & $compile $packXml[$item.Name] $cipPath
        $packStats[$item.Name].CompileSeconds = [int] [math]::Round($clock.Elapsed.TotalSeconds)
        if (Test-Path -LiteralPath $cipPath -PathType Leaf) { $packStats[$item.Name].CipBytes = (Get-Item -LiteralPath $cipPath).Length }
    }
    foreach ($relative in @($outputs | Where-Object { $_ -like '*.cip' })) {
        $cip = Join-Path $policyRoot $relative
        if (-not (Test-Path -LiteralPath $cip -PathType Leaf) -or (Get-Item -LiteralPath $cip).Length -eq 0) { throw ('cip-missing: ' + $cip + ' is niet gemaakt of leeg.') }
    }
    Write-Line ('- gecompileerd: ' + (@($outputs | Where-Object { $_ -like '*.cip' }).Count) + ' .cip-bestand(en)')
    # Per pakket de omvang van de aanvulling: de eerste meting van een groot pakket (Office) en de basis voor een grens als die er ooit komt.
    foreach ($item in $packs) {
        $stats = $packStats[$item.Name]
        $companions = @($stats.Supplemental.Companions | ForEach-Object {
                if ($_.Present) { $_.Path + ' (' + $_.HashRules + ' hash, ' + $_.SignerRules + ' ondertekenaar)' } else { $_.Path + ' (niet aanwezig)' }
            })
        $companionText = 'geen'
        if ($companions.Count -gt 0) { $companionText = $companions -join '; ' }
        Write-Line ('- aanvulling ' + $item.Name + ': ' + $stats.Supplemental.HashRules + ' hashregels, ' + $stats.Supplemental.SignerRules + ' ondertekenaarsregels, ' + $stats.Supplemental.FileRules +
            ' bestandsregels (naam en versie); mappen erbij: ' + $companionText + '; XML ' + $stats.XmlBytes + ' bytes, .cip ' + $stats.CipBytes + ' bytes; scan ' + $stats.ScanSeconds + ' s, regels maken ' +
            $stats.GenerateSeconds + ' s (met de mappen erbij), compileren ' + $stats.CompileSeconds + ' s')
    }

    # 6. AppLocker en firewall: de vaste gegevens kopieren, de regels van de pakketten maken
    New-Item -ItemType Directory -Path (Join-Path $policyRoot 'applocker') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'applocker\applocker.json') -Destination (Join-Path $policyRoot 'applocker\applocker.json') -Force
    $folderScan = Add-WritableFolders -PolicyRoot $policyRoot -Scanner $FolderScanner -LibPath $LibPath
    Write-Line ('- AppLocker: de scan van de map Windows vond ' + $folderScan.Found + ' beschrijfbare map(pen), ' + $folderScan.Added + ' nog geen uitzondering in applocker.json' + $(if ($folderScan.Added -gt 0) { ' (nu toegevoegd: ' + (($folderScan.Folders | Select-Object -First 10) -join ', ') + ')' } else { '' }))
    New-Item -ItemType Directory -Path (Join-Path $policyRoot 'firewall\packs') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $sourceRoot 'firewall\base.json') -Destination (Join-Path $policyRoot 'firewall\base.json') -Force
    foreach ($item in $packs) {
        if ($item.Rules.Count -eq 0) { continue }
        $document = [ordered]@{ schemaVersion = 1; rules = @($item.Rules) }
        Write-TextFile -Path (Join-Path $policyRoot ('firewall\packs\' + $item.Name + '.json')) -Text ((ConvertTo-JsonText -Value $document) + "`n")
    }

    # 7. Het lokale groepsbeleid: de vaste instellingen van de build, per laag. De Edge-sites en de startpagina komen
    # niet uit de build maar uit het profiel bij de eerste start.
    $skipGroups = @()
    if ($config.DefenderDefinitions) { $skipGroups = @('defender-definitions-off') }
    $settings = @(Get-RiseRegistrySettings -Directory (Join-Path $sourceRoot 'registry') -SkipGroup $skipGroups)
    foreach ($scope in 'machine', 'nonadmin') {
        $written = ConvertTo-RiseRegistryPol -Settings $settings -Scope $scope -Path (Join-Path $policyRoot ('gpo\' + $scope + '\Registry.pol'))
        if ($written.Entries -lt 1) { throw ('policy-empty-' + $scope + ': de laag ' + $scope + ' heeft geen instellingen.') }
        Write-Line ('- Registry.pol ' + $scope + ': ' + $written.Entries + ' instellingen')
    }
    if ($config.DefenderDefinitions) { Write-Line '- hostUpdates.defenderDefinitions is true: de instellingen die het bijwerken van de definities van Microsoft Defender Antivirus uitzetten, staan niet in het beleid.' }

    # 8. Het plafond (de hulpmiddelen voor toegankelijkheid staan er alleen in als de configuratie er een noemt; examNetwork staat er altijd in)
    $ceilingPacks = @()
    foreach ($item in $packs) { $ceilingPacks += , ([ordered]@{ name = $item.Name; apps = @($item.Apps) }) }
    $ceiling = [ordered]@{ schemaVersion = 1; packs = @($ceilingPacks); sites = @($config.Sites) }
    if ($config.Accessibility.Count -gt 0) { $ceiling['accessibility'] = @($config.Accessibility) }
    $ceiling['examNetwork'] = [ordered]@{ profileEndpoints = [string] $config.ProfileEndpoints }
    Write-TextFile -Path (Join-Path $policyRoot 'ceiling.json') -Text ((ConvertTo-JsonText -Value $ceiling) + "`n")

    # 9. Het manifest: alles onder policy\ en de shell, met de SHA-256 van elk bestand
    $entries = New-Object System.Collections.Generic.List[object]
    foreach ($file in @(Get-ChildItem -LiteralPath $policyRoot -Recurse -File)) {
        if ($file.FullName -ieq (Join-Path $policyRoot 'manifest.json')) { continue }
        [void] $entries.Add([pscustomobject]@{ Path = ('C:\RISE' + $file.FullName.Substring($rootFull.Length)); Sha256 = (Get-Sha256 -Path $file.FullName); Version = '' })
    }
    $shellSha = Get-Sha256 -Path $shellExe
    [void] $entries.Add([pscustomobject]@{ Path = 'C:\Program Files\RISE\Shell\RiseShell.exe'; Sha256 = $shellSha; Version = '' })
    $helperSha = Get-Sha256 -Path $helperExe
    [void] $entries.Add([pscustomobject]@{ Path = 'C:\RISE\bin\RiseLaunchHelper.exe'; Sha256 = $helperSha; Version = '' })
    # De installatiebestanden van de AVD-agent: pad (de bestandsnaam), SHA-256 en de versie uit de bestandsnaam (Add-AvdVendor.ps1 controleerde die tegen ProductVersion van het MSI).
    foreach ($vendorFile in $vendorFiles) {
        $vendorVersion = ([regex]::Match($vendorFile.Name, '-(?<version>[0-9]+(\.[0-9]+){3})\.msi$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)).Groups['version'].Value
        [void] $entries.Add([pscustomobject]@{ Path = ('C:\RISE\vendor\' + $vendorFile.Name); Sha256 = (Get-Sha256 -Path $vendorFile.FullName); Version = $vendorVersion })
    }
    $sortedEntries = @($entries | Sort-Object -Property @{ Expression = { $_.Path.ToLowerInvariant() } })
    $manifestFiles = @()
    foreach ($entry in $sortedEntries) {
        $manifestEntry = [ordered]@{ path = $entry.Path; sha256 = $entry.Sha256 }
        if ($entry.Version) { $manifestEntry['version'] = $entry.Version }
        $manifestFiles += , $manifestEntry
    }
    $manifest = [ordered]@{ schemaVersion = 1; files = @($manifestFiles) }
    Write-TextFile -Path (Join-Path $policyRoot 'manifest.json') -Text ((ConvertTo-JsonText -Value $manifest) + "`n")

    # 10. Terugleggen met dezelfde functies als de eerste start: wat de VM niet kan lezen, laat de build mislukken
    $null = @(Get-RiseFirewallRules -Directory (Join-Path $policyRoot 'firewall'))
    foreach ($item in $packs) {
        if ($item.Rules.Count -gt 0) { $null = @(Get-RiseFirewallRules -Directory (Join-Path $policyRoot 'firewall\packs') -Name @($item.Name)) }
    }
    foreach ($scope in 'machine', 'nonadmin') {
        $read = @(Read-RiseRegistryPol -Path (Join-Path $policyRoot ('gpo\' + $scope + '\Registry.pol')) -Scope $scope)
        if ($read.Count -lt 1) { throw ('policy-unreadable-' + $scope) }
    }
    $recorded = Get-RiseManifestHash -FileName 'RiseShell.exe' -Path (Join-Path $policyRoot 'manifest.json')
    if ($recorded -cne $shellSha) { throw 'manifest-shell: de hash van RiseShell.exe in manifest.json is niet te lezen.' }
    $recordedHelper = Get-RiseManifestHash -FileName 'RiseLaunchHelper.exe' -Path (Join-Path $policyRoot 'manifest.json')
    if ($recordedHelper -cne $helperSha) { throw 'manifest-helper: de hash van RiseLaunchHelper.exe in manifest.json is niet te lezen.' }
    Write-Line ('- manifest.json: ' + $manifestFiles.Count + ' bestanden; RiseShell.exe ' + $shellSha.Substring(0, 12) + ', RiseLaunchHelper.exe ' + $helperSha.Substring(0, 12))

    # 11. Het logboek van Code Integrity op 64 MB. De standaardgrootte (1 MB) loopt in een auditronde of een gehandhaafde ronde vol en overschrijft dan
    # de oudste gebeurtenissen (3076, 3077 en 3089): het bewijs van wat het beleid blokkeerde of zou blokkeren. De instelling staat in het register van
    # de logboekservice; of ze sysprep (generalize) en het vastleggen overleeft, is NIET GEMETEN (de test-VM zet de grootte zelf nog eens in het veiligheidsnet).
    $logResult = Set-CodeIntegrityLogSize
    Write-Line ('- logboek ' + $script:CodeIntegrityLogName + ': maximale grootte ' + $logResult + ' bytes (wevtutil sl en teruggelezen)')
    # Het overzicht van de aanvullingen komt aan het eind nog een keer als regel die met WAARSCHUWING begint: de pijplijn leest van een geslaagde stap alleen die regels
    # (Get-VmWarningLine, hoogstens vijf) en alleen de laatste 4 KB van de uitvoer. Het is informatie, geen fout; het kanaal is er niet voor gemaakt maar het enige dat de samenvatting toont.
    foreach ($item in $packs) {
        $stats = $packStats[$item.Name]
        Write-Line ('WAARSCHUWING: informatie, geen fout: aanvulling ' + $item.Name + ': ' + $stats.Supplemental.HashRules + ' hashregels, ' + $stats.Supplemental.SignerRules + ' ondertekenaarsregels, ' +
            $stats.Supplemental.FileRules + ' bestandsregels, ' + @($stats.Supplemental.Companions).Count + ' map(pen) erbij, XML ' + $stats.XmlBytes + ' bytes, .cip ' + $stats.CipBytes + ' bytes, scan ' +
            $stats.ScanSeconds + ' s, regels maken ' + $stats.GenerateSeconds + ' s, compileren ' + $stats.CompileSeconds + ' s')
    }
    Write-Line 'Build-Policy.ps1 klaar.'
}

try {
    Invoke-BuildPolicy
}
catch {
    $script:ExitCode = 1
    $text = [string] $_.Exception.Message
    $text = [regex]::Replace($text, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Line ('FOUT: ' + $text)
}
exit $script:ExitCode
