# Run-PlatformAclMeasurement.ps1 - de METING van de schrijfrechten op de platformpaden van de toegestane lijst (Run Command, SYSTEM, Windows PowerShell 5.1, FullLanguage, alleen ASCII, alleen LEZEN).
# Vragen (opdracht van de coordinator, 26 december 2026): (1) kan een niet-beheerder schrijven op een pad waarvoor de toegestane lijst een pad-regel (FilePath) heeft: WindowsAzure\GuestAgent_*, SecAgent, de handler
# van de Entra-extensie? (2) hebben de mappen GuestAgent_<versie> dezelfde rechten, zodat een nieuwe map die de agent bij een update aanmaakt ze ook heeft? Een pad-regel is alleen veilig, en App Control past haar bij het
# draaien alleen toe, als alleen beheerders er kunnen schrijven [BRON, Learn: Select the types of rules to create, 'More information about filepath rules'].
# Wat het script doet: het laadt RiseVm.psm1 van het image (C:\RISE\bin\lib) en roept Test-RisePlatformPaths aan, dezelfde controle als Build-Policy.ps1 stap 4b: vanaf de wortel van de schijf alleen de mappen die het
# begin zijn van een pad dat de regel dekt, de rechten en de eigenaar van elke zo'n map en van elk bestand dat de regel dekt. Een schrijfrecht voor een SID die niet in de lijst van App Control staat (ook niet voor Users,
# Authenticated Users of een eigen beheerdersgroep) is een SCHRIJFRECHT-regel. Daarna leest het de mappen WindowsAzure\GuestAgent_*: per map de aanmaaktijd, de eigenaar, het aantal eigen en overgenomen regels en de
# SHA-256 van de SDDL van de rechten, en of alle mappen dezelfde rechten hebben (twee mappen of meer is een agent-update die al heeft plaatsgevonden; met een map is dat NIET GEMETEN).
# Het script verandert niets aan de machine: geen rechten, geen beleid, geen firewall, geen dienst, geen account. Het schrijft alleen het resultaatbestand.
# Run Command geeft hoogstens de laatste 4096 tekens terug. Daarom schrijft het script alle regels (INFO, PAD, SCHRIJFRECHT, WAARSCHUWING, AGENT, EINDE) als een regel met ~NL~ ertussen naar
# C:\RISE\state\pipeline-platform-acl.txt (hoogstens 20000 tekens) en geeft het alleen een kopregel terug: RISE-PLATFORMACL {"ok":true,"action":"platform-acl","patterns":N,"folders":N,"files":N,"violations":N,
# "warnings":N,"complete":true,"agentFolders":N,"agentSameAcl":"ja|nee|onbekend","lines":N,"length":N,"sha256":"<64 tekens>","clipped":false}, of RISE-PLATFORMACL {"ok":false,"action":"platform-acl","reason":"<code>",
# "detail":"<korte tekst>"} met reden patterns-invalid, language-mode, module-missing, module-not-loaded, function-missing, check-failed, write-failed of hash-failed. De pipeline haalt het bestand in stukken van
# 3000 tekens op met Read-EvidenceChunk.ps1 ($RiseChunkFile) en controleert de lengte en de SHA-256.
# Variabelen die de pipeline of de tests voor het script zetten: $RisePlatformPatterns (verplicht: de patronen, de velden paths van de regels in image\policy\appcontrol\platform-signers.json van de te testen versie,
# bijvoorbeeld '%OSDRIVE%\WindowsAzure\GuestAgent_*\*'), $RisePlatformAclModule (standaard C:\RISE\bin\lib\RiseVm.psm1), $RisePlatformAclResult en $RisePlatformAclProviders (een hashtable met scriptblokken per bron).
# Niet gemeten (dit script is nog nooit op een VM gedraaid): alles hierboven. Of App Control de mappen boven het bestand en de wortel van de schijf meeneemt in zijn controle is [OPEN] (Learn zegt het niet): het
# script neemt daarom het strengste (elke map van het begin van het pad tot en met het bestand, behalve de wortel).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$modulePath = 'C:\RISE\bin\lib\RiseVm.psm1'
$resultFile = 'C:\RISE\state\pipeline-platform-acl.txt'
$maxChars = 20000
$maxViolationLines = 40
$patterns = @()
$override = @{}
if (Test-Path variable:RisePlatformPatterns) { $patterns = @($RisePlatformPatterns | ForEach-Object { [string] $_ }) }
if (Test-Path variable:RisePlatformAclModule) { $modulePath = [string] $RisePlatformAclModule }
if (Test-Path variable:RisePlatformAclResult) { $resultFile = [string] $RisePlatformAclResult }
if (Test-Path variable:RisePlatformAclProviders) { $override = $RisePlatformAclProviders }

$script:Report = @()

function ConvertTo-JsonText {
    param([AllowNull()][string] $Text, [int] $Max = 160)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return [regex]::Replace($t, '(["\\])', '\$1')
}

function ConvertTo-Line {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Write-Header {
    param([string] $Json)
    Write-Output ('RISE-PLATFORMACL ' + $Json)
}

function Write-Failure {
    param([string] $Reason, [string] $Detail)
    Write-Output ('De meting draaide niet: ' + $Reason + ': ' + (ConvertTo-JsonText -Text $Detail -Max 200))
    Write-Header ('{"ok":false,"action":"platform-acl","reason":"' + $Reason + '","detail":"' + (ConvertTo-JsonText -Text $Detail -Max 160) + '"}')
}

function Add-Report {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    $script:Report += (ConvertTo-Line -Text $Text -Max $Max)
}

function Get-Sha256Text {
    param([string] $Path)
    try {
        $hash = [string] (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -match '^[0-9A-Fa-f]{64}$') { return $hash.ToLower() }
    }
    catch { $hash = '' }
    $exe = Join-Path $env:SystemRoot 'System32\certutil.exe'
    foreach ($line in @(& $exe -hashfile $Path SHA256 2>&1 | ForEach-Object { "$_" })) {
        $candidate = [regex]::Replace($line, '\s', '')
        if ($candidate -match '^[0-9A-Fa-f]{64}$') { return $candidate.ToLower() }
    }
    return ''
}

function Get-Scalar {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return '' }
    if ($Object -is [hashtable]) {
        if ($Object.ContainsKey($Name)) { return [string] $Object[$Name] }
        return ''
    }
    $items = @($Object | Select-Object -ExpandProperty $Name -ErrorAction SilentlyContinue)
    if ($items.Count -eq 0) { return '' }
    return [string] $items[0]
}

function Get-ListItem {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return @() }
    if ($Object -is [hashtable]) {
        if ($Object.ContainsKey($Name)) { return @($Object[$Name]) }
        return @()
    }
    return @($Object | Select-Object -ExpandProperty $Name -ErrorAction SilentlyContinue)
}

function Format-Stamp {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    return 'onbekend'
}

# De bronnen: een standaardbron, of de bron die de test meegaf. Een bron geeft de waarde, of gooit een fout.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['OsDrive'] = { [string] $env:SystemDrive }
$script:Default['LanguageMode'] = { [string] $ExecutionContext.SessionState.LanguageMode }
$script:Default['ModuleExists'] = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf }
$script:Default['LoadModule'] = {
    param($Path)
    Import-Module -Name $Path -Force -Global -DisableNameChecking -ErrorAction Stop
    [bool] (Get-Command -Name 'Test-RisePlatformPaths' -ErrorAction SilentlyContinue)
}
# De controle zelf: dezelfde functie als Build-Policy.ps1 stap 4b.
$script:Default['Check'] = { param($Paths) Test-RisePlatformPaths -Paths $Paths }
# De mappen WindowsAzure\GuestAgent_*: aanmaaktijd, eigenaar, aantal eigen en overgenomen regels en de SHA-256 (12 tekens) van de SDDL van de rechten. Alleen lezen.
$script:Default['AgentFolders'] = {
    param($Drive)
    $base = $Drive + '\WindowsAzure'
    $found = @()
    if (-not (Test-Path -LiteralPath $base -PathType Container)) { return $found }
    foreach ($directory in @(Get-ChildItem -LiteralPath $base -Directory -Filter 'GuestAgent_*' -ErrorAction Stop | Sort-Object -Property CreationTimeUtc)) {
        $security = $directory.GetAccessControl()
        $explicit = 0
        $inherited = 0
        foreach ($rule in $security.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
            if ($rule.IsInherited) { $inherited = $inherited + 1 } else { $explicit = $explicit + 1 }
        }
        $sddl = [string] $security.GetSecurityDescriptorSddlForm([System.Security.AccessControl.AccessControlSections]::Access)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($sddl))).Replace('-', '').ToLower().Substring(0, 12) }
        finally { $sha.Dispose() }
        $found += @{ Name = [string] $directory.Name; Created = $directory.CreationTimeUtc; Owner = [string] $security.GetOwner([System.Security.Principal.SecurityIdentifier]).Value; Explicit = $explicit; Inherited = $inherited; Sddl = $digest }
    }
    return $found
}
$script:Default['Hash'] = { param($Path) Get-Sha256Text -Path $Path }

function Get-Data {
    param([string] $Name, [object[]] $Arguments = @())
    try {
        $block = $null
        if ($override.ContainsKey($Name)) { $block = $override[$Name] } else { $block = $script:Default[$Name] }
        if ($null -eq $block) { throw ('bron ' + $Name + ' is onbekend') }
        $value = & $block @Arguments
        return @{ Ok = $true; Value = $value }
    }
    catch {
        return @{ Ok = $false; Error = (ConvertTo-Line -Text ([string] $_.Exception.Message) -Max 120) }
    }
}

# --- De voorwaarden ---

$prefixes = @('%OSDRIVE%\WindowsAzure\', '%OSDRIVE%\Packages\Plugins\', '%OSDRIVE%\Windows\Installer\')
$badPatterns = @()
foreach ($pattern in $patterns) {
    $allowed = $false
    foreach ($prefix in $prefixes) {
        if ($pattern.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { $allowed = $true }
    }
    if ((-not $allowed) -or $pattern.Contains('..') -or $pattern -cmatch '[^\x21-\x7E]') { $badPatterns += $pattern }
}
if ($patterns.Count -eq 0 -or $patterns.Count -gt 10 -or $badPatterns.Count -gt 0) {
    Write-Failure 'patterns-invalid' ('de patronen ontbreken, zijn er meer dan 10 of liggen buiten WindowsAzure, Packages\Plugins en Windows\Installer: ' + (($badPatterns | Select-Object -First 3) -join ' | '))
    exit 0
}
$language = Get-Data -Name 'LanguageMode'
$languageText = 'onbekend'
if ($language.Ok) { $languageText = [string] $language.Value }
if ($languageText -ne 'FullLanguage') {
    Write-Failure 'language-mode' ('de sessie draait in ' + $languageText + '; RiseVm.psm1 en de ACL-lezers hebben FullLanguage nodig')
    exit 0
}
$moduleExists = Get-Data -Name 'ModuleExists' -Arguments @($modulePath)
if (-not ($moduleExists.Ok -and [bool] $moduleExists.Value)) {
    Write-Failure 'module-missing' ($modulePath + ' ontbreekt op de VM (een image van voor de controle van de platformpaden)')
    exit 0
}
$loaded = Get-Data -Name 'LoadModule' -Arguments @($modulePath)
if (-not $loaded.Ok) {
    Write-Failure 'module-not-loaded' $loaded.Error
    exit 0
}
if (-not [bool] $loaded.Value) {
    Write-Failure 'function-missing' 'RiseVm.psm1 heeft Test-RisePlatformPaths niet'
    exit 0
}
if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }

# --- De meting ---

$begin = Get-Data -Name 'Now'
$driveRead = Get-Data -Name 'OsDrive'
$drive = 'C:'
if ($driveRead.Ok -and [string] $driveRead.Value) { $drive = ([string] $driveRead.Value).TrimEnd('\') }
Add-Report -Text ('INFO nu=' + (Format-Stamp $begin.Value) + ' patronen=' + $patterns.Count + ' schijf=' + $drive + ' taalmodus=' + $languageText)
$paths = @()
$index = 0
foreach ($pattern in $patterns) {
    $index = $index + 1
    $paths += [pscustomobject]@{ Id = ('pad' + $index); Pattern = $pattern }
}
$checked = Get-Data -Name 'Check' -Arguments @(, $paths)
if (-not $checked.Ok) {
    Write-Failure 'check-failed' $checked.Error
    exit 0
}
$folders = 0
$files = 0
$violationCount = 0
$warningCount = 0
$shown = 0
$complete = $true
foreach ($entry in @(Get-ListItem $checked.Value 'Entries')) {
    $entryViolations = @(Get-ListItem $entry 'Violations')
    $entryWarnings = @(Get-ListItem $entry 'Warnings')
    $entryComplete = ((Get-Scalar $entry 'Complete') -eq 'True')
    $folders = $folders + [int] (Get-Scalar $entry 'Folders')
    $files = $files + [int] (Get-Scalar $entry 'Files')
    $violationCount = $violationCount + $entryViolations.Count
    $warningCount = $warningCount + $entryWarnings.Count
    if (-not $entryComplete) { $complete = $false }
    $completeWord = 'ja'
    if (-not $entryComplete) { $completeWord = 'nee' }
    Add-Report -Text ('PAD ' + (Get-Scalar $entry 'Pattern') + ' mappen=' + (Get-Scalar $entry 'Folders') + ' bestanden=' + (Get-Scalar $entry 'Files') + ' koppelingen=' + (Get-Scalar $entry 'Reparse') + ' schrijfrechten=' + $entryViolations.Count + ' volledig=' + $completeWord)
    foreach ($violation in $entryViolations) {
        if ($shown -lt $maxViolationLines) { Add-Report -Text ('SCHRIJFRECHT ' + (Get-Scalar $entry 'Id') + ' ' + [string] $violation) }
        $shown = $shown + 1
    }
    foreach ($warning in $entryWarnings) { Add-Report -Text ('WAARSCHUWING ' + (Get-Scalar $entry 'Id') + ' ' + [string] $warning) }
}
if ($shown -gt $maxViolationLines) { Add-Report -Text ('SCHRIJFRECHT ... en ' + ($shown - $maxViolationLines) + ' meer') }

# De mappen van de agent: dezelfde rechten bij elke versie?
$agentRead = Get-Data -Name 'AgentFolders' -Arguments @($drive)
$agentFolders = 0
$sameWord = 'onbekend'
if (-not $agentRead.Ok) {
    Add-Report -Text ('AGENT niet te lezen: ' + $agentRead.Error)
}
else {
    $agents = @($agentRead.Value | Where-Object { $null -ne $_ })
    $agentFolders = $agents.Count
    $hashes = @()
    foreach ($agent in $agents) {
        $hashes += (Get-Scalar $agent 'Sddl')
        Add-Report -Text ('AGENT ' + (Get-Scalar $agent 'Name') + ' aangemaakt=' + (Format-Stamp $agent.Created) + ' eigenaar=' + (Get-Scalar $agent 'Owner') + ' regels=' + (Get-Scalar $agent 'Explicit') + ' eigen/' + (Get-Scalar $agent 'Inherited') + ' overgenomen sddl=' + (Get-Scalar $agent 'Sddl'))
    }
    if ($agentFolders -ge 2) {
        $sameWord = 'nee'
        if (@($hashes | Sort-Object -Unique).Count -eq 1) { $sameWord = 'ja' }
        Add-Report -Text ('AGENT-VERGELIJKING mappen=' + $agentFolders + ' gelijk=' + $sameWord)
    }
    elseif ($agentFolders -eq 1) {
        Add-Report -Text 'AGENT-VERGELIJKING NIET GEMETEN: er is maar een map GuestAgent_*; wat een nieuwe map bij een agent-update erft, is hier niet te zien'
    }
    else {
        Add-Report -Text 'AGENT-VERGELIJKING NIET GEMETEN: er is geen map GuestAgent_* onder WindowsAzure'
    }
}
$final = Get-Data -Name 'Now'
$completeText = 'ja'
if (-not $complete) { $completeText = 'nee' }
Add-Report -Text ('EINDE nu=' + (Format-Stamp $final.Value) + ' mappen=' + $folders + ' bestanden=' + $files + ' schrijfrechten=' + $violationCount + ' waarschuwingen=' + $warningCount + ' volledig=' + $completeText)

# --- Het resultaat ---

$text = ($script:Report -join '~NL~')
$clipped = 'false'
if ($text.Length -gt $maxChars) {
    $text = $text.Substring(0, $maxChars)
    $clipped = 'true'
}
try {
    $directory = Split-Path -Parent $resultFile
    if ($directory -and -not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
    Set-Content -LiteralPath $resultFile -Value $text -Encoding Ascii -NoNewline -ErrorAction Stop
}
catch {
    Write-Failure 'write-failed' ([string] $_.Exception.Message)
    exit 0
}
$hashed = Get-Data -Name 'Hash' -Arguments @($resultFile)
$sha = ''
if ($hashed.Ok) { $sha = [string] $hashed.Value }
if ($sha -notmatch '^[0-9a-f]{64}$') {
    Write-Failure 'hash-failed' 'de controlesom van het resultaat kon op de VM niet worden berekend'
    exit 0
}
$completeJson = 'true'
if (-not $complete) { $completeJson = 'false' }
Write-Output ('Meting van de platformpaden: ' + $patterns.Count + ' patroon/patronen, ' + $folders + ' map(pen), ' + $files + ' bestand(en), ' + $violationCount + ' schrijfrecht(en) voor niet-beheerders; agentmappen ' + $agentFolders + ', gelijke rechten: ' + $sameWord)
Write-Header ('{"ok":true,"action":"platform-acl","patterns":' + $patterns.Count + ',"folders":' + $folders + ',"files":' + $files + ',"violations":' + $violationCount + ',"warnings":' + $warningCount + ',"complete":' + $completeJson + ',"agentFolders":' + $agentFolders + ',"agentSameAcl":"' + $sameWord + '","lines":' + @($script:Report).Count + ',"length":' + $text.Length + ',"sha256":"' + $sha + '","clipped":' + $clipped + '}')
exit 0
