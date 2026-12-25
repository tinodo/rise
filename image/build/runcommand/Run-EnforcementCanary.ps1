# Run-EnforcementCanary.ps1 - de KANARIE: hoe snel na het opstarten handhaaft AppLocker? (Run Command, SYSTEM, Windows PowerShell 5.1, FullLanguage, alleen ASCII.)
# Aanleiding: in de eerste auditbouw (2026.12.4) werden 20 van 35 pogingen van de aanvalstest toegestaan; twee testruns op hetzelfde image (met de scripts van de repository over het image gezet, de herstart
# ongeveer 8 minuten na de eerste start) blokkeerden er 26. Hypothese (NIET gemeten): AppLocker handhaaft pas als het beleid enige tijd voor de herstart was gezet, of als de herstart niet te kort na de eerste
# start van een gegeneraliseerd image komt. Dit script meet dat zonder overlay en zonder acceptance.ps1, dus op het image zoals het is: de pipeline draait het direct nadat de VM-agent na de herstart weer
# antwoordt, voor de probe, de controle van het image en het bewijs (image/build/EnforcementCanary.Lib.ps1, AcceptanceRounds.Lib.ps1).
# Wat het doet: het laadt de launcher van het image (C:\RISE\bin\lib\RiseLaunch.psm1: Start-RiseStudentProcess en Get-RiseStudentProcessInfo, LogonUser en CreateProcessAsUser vanuit SYSTEM), maakt een
# tijdelijk lokaal studentaccount (lid van Users, zoals de aanvalstest), en start elke 20 tot 30 seconden 'cmd.exe /c exit 42' als dat account, tot de eerste blokkade of tot de tijdslimiet (12 minuten).
# Een BLOKKADE is een start die mislukt met Win32-fout 1260 (0x800704ec, ERROR_ACCESS_DISABLED_BY_POLICY): de fout die AppLocker geeft. Een start die lukt is 'toegestaan' (afsluitcode 42), elke andere mislukte
# start (aanmelding, profiel) is 'mislukt': die is geen oordeel over AppLocker, en drie mislukte starten achter elkaar stoppen de meting. Bij elke poging staan de seconden sinds de start van Windows
# (LastBootUpTime) en sinds de stap apply-profile van first-boot.json, de toestand van AppIDSvc en, elke poging (dus ongeveer elke 30 seconden), de SHA-256 van de tekst van het effectieve AppLocker-beleid
# (Get-AppLockerPolicy -Effective -Xml, als ASCII-bestand gehasht: zo is te zien of het beleid tijdens het venster veranderde). Eenmaal, na het maken van het account, het statische oordeel van
# Test-AppLockerPolicy voor cmd.exe en de student. Het account en zijn profiel worden altijd opgeruimd; het script wijzigt verder niets (alleen bestanden van de pipeline in C:\RISE\state).
# Run Command geeft hoogstens de laatste 4096 tekens terug. Daarom schrijft dit script alle regels (INFO, SAMPLE, POGING en EINDE) als een regel met ~NL~ ertussen naar C:\RISE\state\pipeline-canary.txt en geeft het alleen
# een kopregel: RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"blocked","attempts":3,"failed":0,"first":95,"last":148,"blockedAt":148,"blockedApply":61,"minutes":12,"cleanup":true,
# "lines":14,"length":N,"sha256":"<64 hexadecimale tekens>","clipped":false}, of RISE-CANARY {"ok":false,"action":"canary","reason":"<code>","detail":"<korte tekst>"} met als reden language-mode, module-missing,
# module-not-loaded, launcher-unavailable, user-failed, write-failed of hash-failed. Seconden die niet te bepalen zijn staan als -1. De pipeline haalt het bestand in stukken van 3000 tekens op met een controlesom.
# De launcher heeft de taalmodus FullLanguage nodig (Add-Type): onder een gehandhaafde applicatiecontrole (Constrained Language Mode) meldt het script language-mode of launcher-unavailable en meet het niets.
# De pipeline kan het venster ook in seconden geven ($RiseCanarySeconds, bijvoorbeeld 90 met $RiseCanaryInterval = 15 en $RiseCanaryJitter = 0): de korte kanaries van de herstelladder (image/build/CanaryLadder.Lib.ps1). De kopregel heeft dan
# seconds (het venster in seconden); zonder $RiseCanarySeconds is dat minutes maal 60.
# De tests zetten $RiseCanaryProviders (een hashtable met scriptblokken per bron) en $RiseCanaryMinutes, $RiseCanarySeconds, $RiseCanaryInterval, $RiseCanaryJitter, $RiseCanaryModule, $RiseCanaryFirstBoot, $RiseCanaryResult en $RiseCanaryPolicyFile.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$minutes = 12
$windowSeconds = 0
$interval = 20
$jitter = 10
$modulePath = 'C:\RISE\bin\lib\RiseLaunch.psm1'
$firstBootFile = 'C:\RISE\state\first-boot.json'
$resultFile = 'C:\RISE\state\pipeline-canary.txt'
$policyFile = 'C:\RISE\state\pipeline-canary-policy.xml'
$maxChars = 20000
$maxFailures = 3
$exitWaitSeconds = 15
$override = @{}
if (Test-Path variable:RiseCanaryMinutes) { $minutes = [int] $RiseCanaryMinutes }
if (Test-Path variable:RiseCanarySeconds) { $windowSeconds = [int] $RiseCanarySeconds }
if (Test-Path variable:RiseCanaryInterval) { $interval = [int] $RiseCanaryInterval }
if (Test-Path variable:RiseCanaryJitter) { $jitter = [int] $RiseCanaryJitter }
if (Test-Path variable:RiseCanaryModule) { $modulePath = [string] $RiseCanaryModule }
if (Test-Path variable:RiseCanaryFirstBoot) { $firstBootFile = [string] $RiseCanaryFirstBoot }
if (Test-Path variable:RiseCanaryResult) { $resultFile = [string] $RiseCanaryResult }
if (Test-Path variable:RiseCanaryPolicyFile) { $policyFile = [string] $RiseCanaryPolicyFile }
if (Test-Path variable:RiseCanaryProviders) { $override = $RiseCanaryProviders }

function ConvertTo-JsonText {
    param([AllowNull()][string] $Text, [int] $Max = 160)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return [regex]::Replace($t, '(["\\])', '\$1')
}

function Write-Header {
    param([string] $Json)
    Write-Output ('RISE-CANARY ' + $Json)
}

function Write-Failure {
    param([string] $Reason, [string] $Detail)
    Write-Output ('De kanarie draaide niet: ' + $Reason + ': ' + (ConvertTo-JsonText -Text $Detail -Max 200))
    Write-Header ('{"ok":false,"action":"canary","reason":"' + $Reason + '","detail":"' + (ConvertTo-JsonText -Text $Detail -Max 160) + '"}')
}

# Een tekst als ASCII op een regel: tabs en regeleinden worden spaties, tekens buiten ASCII een vraagteken, ingekort.
function ConvertTo-Line {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# De controlesom: Get-FileHash, en zo niet certutil.exe -hashfile (zoals Run-Acceptance.ps1).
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

# Een eigenschap van een object of een sleutel van een hashtable als tekst ('' als ze er niet is).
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

# Een tijd als yyyy-MM-ddTHH:mm:ssZ (UTC, op de seconde) uit een datetime of uit een tekst met die vorm; '-' als het geen tijd is.
function ConvertTo-StampField {
    param($Value)
    if ($Value -is [datetime]) { return ($Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    $m = [regex]::Match([string] $Value, '^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z$')
    if ($m.Success) { return ($m.Groups[1].Value + 'Z') }
    return '-'
}

function Format-Stamp {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    return 'onbekend'
}

# Een tijd uit een tekst yyyy-MM-ddTHH:mm:ssZ, of $null. De cast geeft de lokale tijd van de VM, net als Get-Date en LastBootUpTime.
function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if (-not [regex]::IsMatch([string] $Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

# De seconden tussen twee tijden, of -1 als een van beide niet bekend is.
function Get-SecondsSince {
    param($Then, $Now)
    if (($Then -isnot [datetime]) -or ($Now -isnot [datetime])) { return -1 }
    $seconds = [int] [math]::Round(($Now - $Then).TotalSeconds)
    if ($seconds -lt 0) { return -1 }
    return $seconds
}

# Een wachtwoord dat aan de eisen voldoet (hoofdletters, kleine letters, cijfers en tekens), uit een cryptografische generator. Het komt in geen enkele uitvoer.
function New-RandomPassword {
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#%+=?@_')
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $characters = New-Object System.Collections.Generic.List[char]
        foreach ($set in $sets) {
            for ($i = 0; $i -lt 6; $i++) {
                $bytes = New-Object byte[] 4
                $generator.GetBytes($bytes)
                [void] $characters.Add($set[[int] ([BitConverter]::ToUInt32($bytes, 0) % $set.Length)])
            }
        }
        $array = $characters.ToArray()
        for ($i = $array.Length - 1; $i -gt 0; $i--) {
            $bytes = New-Object byte[] 4
            $generator.GetBytes($bytes)
            $j = [int] ([BitConverter]::ToUInt32($bytes, 0) % ($i + 1))
            $swap = $array[$i]; $array[$i] = $array[$j]; $array[$j] = $swap
        }
        return (-join $array)
    }
    finally {
        $generator.Dispose()
    }
}

# De bronnen: een standaardbron, of de bron die de test meegaf. Een bron geeft @{ Ok; Value } of @{ Ok = $false; Error }.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['Sleep'] = { param($Seconds) Start-Sleep -Milliseconds ([int] ([double] $Seconds * 1000)) }
$script:Default['Random'] = { param($Max) Get-Random -Minimum 0 -Maximum ([int] $Max + 1) }
$script:Default['Password'] = { New-RandomPassword }
$script:Default['LanguageMode'] = { [string] $ExecutionContext.SessionState.LanguageMode }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
# first-boot.json: de uitkomst en de tijd van de stap apply-profile (het beleid is dan gezet) en van de hele eerste start.
$script:Default['FirstBoot'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw 'first-boot.json bestaat niet' }
    $d = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    $apply = @(@($d.steps) | Where-Object { [string] $_.name -eq 'apply-profile' })
    $applyTime = '-'
    $applyStatus = '-'
    if ($apply.Count -gt 0) { $applyTime = ConvertTo-StampField $apply[0].time; $applyStatus = [string] $apply[0].status }
    @{ Result = [string] $d.result; Apply = $applyTime; ApplyStatus = $applyStatus; Finished = (ConvertTo-StampField $d.finishedTime) }
}
$script:Default['AppId'] = { [string] (Get-Service -Name 'appidsvc' -ErrorAction Stop).Status }
# De tekst van het effectieve AppLocker-beleid; de pipeline vergelijkt alleen de metingen onderling.
$script:Default['Policy'] = {
    Import-Module AppLocker -ErrorAction Stop
    [string] (Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
}
$script:Default['Hash'] = { param($Path) Get-Sha256Text -Path $Path }
# Het statische oordeel van AppLocker voor een bestand en de student (PolicyDecision), met de SID en anders de accountnaam (zoals acceptance.ps1).
$script:Default['Static'] = {
    param($XmlFile, $Path, $Sid, $Name)
    Import-Module AppLocker -ErrorAction Stop
    $answers = @()
    try { $answers = @(Test-AppLockerPolicy -XmlPolicy $XmlFile -Path $Path -User $Sid -ErrorAction Stop) }
    catch { $answers = @(Test-AppLockerPolicy -XmlPolicy $XmlFile -Path $Path -User ($env:COMPUTERNAME + '\' + $Name) -ErrorAction Stop) }
    if ($answers.Count -eq 0) { throw 'Test-AppLockerPolicy gaf geen antwoord' }
    [string] $answers[0].PolicyDecision
}
$script:Default['ModuleExists'] = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf }
# De launcher laden en controleren: Test-RiseLauncherAvailable compileert de C# (Add-Type) en geeft Available, Code en Detail.
$script:Default['LoadLauncher'] = {
    param($Path)
    Import-Module -Name $Path -Force -Global -DisableNameChecking -ErrorAction Stop
    Test-RiseLauncherAvailable
}
$script:Default['StaleUsers'] = {
    @(Get-LocalUser -ErrorAction Stop | Where-Object { [string] $_.Name -like 'risecan*' } | ForEach-Object { @{ Name = [string] $_.Name; Sid = [string] $_.SID.Value } })
}
$script:Default['CreateUser'] = {
    param($Name, $Password)
    $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
    [void] (New-LocalUser -Name $Name -Password $secure -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE kanarie (tijdelijk)')
    Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $Name
    [string] (Get-LocalUser -Name $Name -ErrorAction Stop).SID.Value
}
$script:Default['Launch'] = {
    param($LaunchName, $User, $Password)
    Start-RiseStudentProcess -Name $LaunchName -Program (Join-Path $env:SystemRoot 'System32\cmd.exe') -Arguments '/c exit 42' -User $User -Password $Password
}
$script:Default['ProcessInfo'] = { param($LaunchName) Get-RiseStudentProcessInfo -Name $LaunchName }
$script:Default['StopProcess'] = { param($LaunchName) Stop-RiseStudentProcess -Name $LaunchName }
$script:Default['CloseProcess'] = { param($LaunchName) Close-RiseStudentProcess -Name $LaunchName }
$script:Default['KillProcesses'] = {
    param($Name)
    foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { [string] $_.UserName -like ('*\' + $Name) })) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { Write-Verbose 'proces niet gestopt' }
    }
}
$script:Default['RemoveUser'] = { param($Name) Remove-LocalUser -Name $Name -ErrorAction Stop }
$script:Default['UserExists'] = { param($Name) $null -ne (Get-LocalUser -Name $Name -ErrorAction SilentlyContinue) }
$script:Default['RemoveProfile'] = {
    param($Sid)
    Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction SilentlyContinue | Remove-CimInstance -ErrorAction Stop
}
$script:Default['ProfileExists'] = {
    param($Sid)
    $null -ne (Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction SilentlyContinue)
}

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

function Get-Now {
    $r = Get-Data -Name 'Now'
    if ($r.Ok -and ($r.Value -is [datetime])) { return $r.Value }
    return (Get-Date)
}

# Een meting van het effectieve AppLocker-beleid: de tijd, de SHA-256 van de tekst (als ASCII-bestand) en het aantal regels. Een regel SAMPLE; bij een fout staat de reden erin.
function Get-PolicySample {
    $stamp = Format-Stamp (Get-Now)
    $policy = Get-Data -Name 'Policy'
    if (-not $policy.Ok) { return ('SAMPLE time=' + $stamp + ' fout=' + $policy.Error) }
    $xml = [string] $policy.Value
    $rules = [regex]::Matches($xml, '<File(?:Path|Publisher|Hash)Rule\s').Count
    try {
        $directory = Split-Path -Parent $policyFile
        if ($directory -and -not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Force -Path $directory | Out-Null }
        Set-Content -LiteralPath $policyFile -Value $xml -Encoding Ascii -NoNewline -ErrorAction Stop
    }
    catch { return ('SAMPLE time=' + $stamp + ' fout=het beleid is niet naar een bestand te schrijven') }
    $hash = Get-Data -Name 'Hash' -Arguments @($policyFile)
    if (-not $hash.Ok) { return ('SAMPLE time=' + $stamp + ' fout=' + $hash.Error) }
    $sha = [string] $hash.Value
    if ($sha -notmatch '^[0-9a-f]{64}$') { return ('SAMPLE time=' + $stamp + ' fout=de controlesom kon niet worden berekend') }
    return ('SAMPLE time=' + $stamp + ' sha256=' + $sha + ' rules=' + $rules)
}

# De uitkomst van een start: de samenvatting van Start-RiseStudentProcess (Started, Stage, Error, Code, LogonType) als blokkade (Win32-fout 1260, HRESULT 0x800704ec), toegestaan (het proces startte) of mislukt (een
# andere stap mislukte: geen oordeel over AppLocker).
function Get-LaunchVerdict {
    param($Launch)
    $started = (Get-Scalar $Launch 'Started') -eq 'True'
    if ($started) { return 'toegestaan' }
    $error1 = -1
    $text = Get-Scalar $Launch 'Error'
    if ([regex]::IsMatch($text, '^\d{1,10}$')) { $error1 = [int64] $text }
    $code = Get-Scalar $Launch 'Code'
    if (($error1 -eq 1260) -or ($code -eq '2147943660')) { return 'geblokkeerd' }
    return 'mislukt'
}

# De opruiming: processen van het account stoppen, het account en zijn profiel verwijderen en nagaan dat ze weg zijn. Geeft @{ Ok; Notes }.
function Invoke-Cleanup {
    param([string] $Name, [string] $Sid)
    $notes = @()
    $null = Get-Data -Name 'KillProcesses' -Arguments @($Name)
    $removed = Get-Data -Name 'RemoveUser' -Arguments @($Name)
    if (-not $removed.Ok) { $notes += ('het account is niet verwijderd: ' + $removed.Error) }
    if ($Sid) {
        $profile = Get-Data -Name 'RemoveProfile' -Arguments @($Sid)
        if (-not $profile.Ok) { $notes += ('het profiel is niet verwijderd: ' + $profile.Error) }
    }
    $exists = Get-Data -Name 'UserExists' -Arguments @($Name)
    if ($exists.Ok -and [bool] $exists.Value) { $notes += 'het account bestaat nog' }
    if ($Sid) {
        $profileLeft = Get-Data -Name 'ProfileExists' -Arguments @($Sid)
        if ($profileLeft.Ok -and [bool] $profileLeft.Value) { $notes += 'het profiel bestaat nog' }
    }
    return @{ Ok = (@($notes).Count -eq 0); Notes = @($notes) }
}

# --- Voorwaarden ---

$language = Get-Data -Name 'LanguageMode'
$languageText = 'onbekend'
if ($language.Ok) { $languageText = [string] $language.Value }
if ($languageText -ne 'FullLanguage') {
    Write-Failure 'language-mode' ('de sessie draait in ' + $languageText + '; de launcher compileert C# met Add-Type en heeft FullLanguage nodig')
    exit 0
}
$moduleExists = Get-Data -Name 'ModuleExists' -Arguments @($modulePath)
if (-not ($moduleExists.Ok -and [bool] $moduleExists.Value)) {
    Write-Failure 'module-missing' 'C:\RISE\bin\lib\RiseLaunch.psm1 ontbreekt op de VM'
    exit 0
}
$loaded = Get-Data -Name 'LoadLauncher' -Arguments @($modulePath)
if (-not $loaded.Ok) {
    Write-Failure 'module-not-loaded' $loaded.Error
    exit 0
}
if ((Get-Scalar $loaded.Value 'Available') -ne 'True') {
    Write-Failure 'launcher-unavailable' ((Get-Scalar $loaded.Value 'Code') + ' ' + (Get-Scalar $loaded.Value 'Detail'))
    exit 0
}
$launcherDetail = ConvertTo-Line -Text (Get-Scalar $loaded.Value 'Detail') -Max 80

$staleRead = Get-Data -Name 'StaleUsers'
if ($staleRead.Ok) {
    foreach ($stale in @($staleRead.Value)) {
        if ($null -ne $stale) { $null = Invoke-Cleanup -Name (Get-Scalar $stale 'Name') -Sid (Get-Scalar $stale 'Sid') }
    }
}
if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }

$bootRead = Get-Data -Name 'BootTime'
$boot = $null
if ($bootRead.Ok -and ($bootRead.Value -is [datetime])) { $boot = $bootRead.Value }
$firstBoot = Get-Data -Name 'FirstBoot' -Arguments @($firstBootFile)
$applyText = '-'
$applyStatus = '-'
$firstBootResult = 'onbekend'
if ($firstBoot.Ok) {
    $applyText = Get-Scalar $firstBoot.Value 'Apply'
    $applyStatus = Get-Scalar $firstBoot.Value 'ApplyStatus'
    $firstBootResult = Get-Scalar $firstBoot.Value 'Result'
}
$applyTime = ConvertFrom-StampText -Text $applyText

$userName = 'risecan' + (([guid]::NewGuid().ToString('N')).Substring(0, 6))
$passwordRead = Get-Data -Name 'Password'
if (-not $passwordRead.Ok) {
    Write-Failure 'user-failed' ('het wachtwoord kon niet worden gemaakt: ' + $passwordRead.Error)
    exit 0
}
$logonSecret = [string] $passwordRead.Value
$created = Get-Data -Name 'CreateUser' -Arguments @($userName, $logonSecret)
if (-not $created.Ok) {
    $null = Invoke-Cleanup -Name $userName -Sid ''
    Write-Failure 'user-failed' $created.Error
    exit 0
}
$userSid = [string] $created.Value

# --- De meting ---

$report = @()
$report += ('INFO nu=' + (Format-Stamp (Get-Now)) + ' opstart=' + (Format-Stamp $boot) + ' eerstestart=' + $firstBootResult + ' apply-profile=' + $applyText + ' (' + $applyStatus + ') taalmodus=' + $languageText + ' launcher=' + $launcherDetail)
$samples = @()
$first = Get-PolicySample
$samples += $first
$report += $first
$staticText = 'niet gelezen'
$staticRead = Get-Data -Name 'Static' -Arguments @($policyFile, (Join-Path $env:SystemRoot 'System32\cmd.exe'), $userSid, $userName)
if ($staticRead.Ok) { $staticText = ConvertTo-Line -Text ([string] $staticRead.Value) -Max 40 } else { $staticText = 'niet gelezen: ' + $staticRead.Error }
$report += ('INFO statisch oordeel van Test-AppLockerPolicy voor cmd.exe en de student: ' + $staticText)

$begin = Get-Now
$limit = $minutes * 60
if ($windowSeconds -gt 0) { $limit = $windowSeconds }
$attempts = 0
$failed = 0
$consecutive = 0
$blockedAt = -1
$blockedApply = -1
$firstAt = -1
$lastAt = -1
$stop = 'limit'
try {
    while ($true) {
        $attempts = $attempts + 1
        $now = Get-Now
        $sinceBoot = Get-SecondsSince -Then $boot -Now $now
        $sinceApply = Get-SecondsSince -Then $applyTime -Now $now
        if ($firstAt -lt 0) { $firstAt = $sinceBoot }
        $lastAt = $sinceBoot
        if ($attempts -gt 1) { $sample = Get-PolicySample; $samples += $sample; $report += $sample }
        $appId = 'onbekend'
        $appIdRead = Get-Data -Name 'AppId'
        if ($appIdRead.Ok) { $appId = ConvertTo-Line -Text ([string] $appIdRead.Value) -Max 24 }
        $launchName = 'canary' + $attempts
        $launched = Get-Data -Name 'Launch' -Arguments @($launchName, $userName, $logonSecret)
        $verdict = 'mislukt'
        $detail = ''
        if (-not $launched.Ok) {
            $detail = 'uitzondering=' + $launched.Error
        }
        else {
            $verdict = Get-LaunchVerdict -Launch $launched.Value
            $type = Get-Scalar $launched.Value 'LogonType'
            if ($verdict -eq 'toegestaan') {
                $exitText = 'draait nog'
                $waited = 0
                while ($waited -lt $exitWaitSeconds) {
                    $info = Get-Data -Name 'ProcessInfo' -Arguments @($launchName)
                    if ($info.Ok -and ((Get-Scalar $info.Value 'State') -eq 'Ready')) {
                        $exitText = (Get-Scalar $info.Value 'LastResult')
                        if (-not $exitText) { $exitText = 'onbekend' }
                        break
                    }
                    $null = Get-Data -Name 'Sleep' -Arguments @(0.5)
                    $waited = $waited + 0.5
                }
                if ($exitText -eq 'draait nog') { $null = Get-Data -Name 'StopProcess' -Arguments @($launchName) }
                $detail = 'afsluitcode=' + $exitText
            }
            else {
                $detail = 'fout=' + (Get-Scalar $launched.Value 'Stage') + ':' + (Get-Scalar $launched.Value 'Error')
            }
            if ($type) { $detail = $detail + ' type=' + $type }
        }
        $null = Get-Data -Name 'CloseProcess' -Arguments @($launchName)
        $report += ('POGING ' + $attempts + ' tijd=' + (Format-Stamp $now) + ' opstart=' + $sinceBoot + ' profiel=' + $sinceApply + ' uitkomst=' + $verdict + ' ' + $detail + ' appidsvc=' + $appId)
        if ($verdict -eq 'geblokkeerd') {
            $blockedAt = $sinceBoot
            $blockedApply = $sinceApply
            $stop = 'blocked'
            break
        }
        if ($verdict -eq 'mislukt') {
            $failed = $failed + 1
            $consecutive = $consecutive + 1
            if ($consecutive -ge $maxFailures) { $stop = 'fails'; break }
        }
        else { $consecutive = 0 }
        $elapsed = [int] ((Get-Now) - $begin).TotalSeconds
        if ($elapsed -ge $limit) { break }
        $wait = $interval
        if ($jitter -gt 0) { $random = Get-Data -Name 'Random' -Arguments @($jitter); if ($random.Ok) { $wait = $wait + [int] $random.Value } }
        if (($elapsed + $wait) -gt $limit) { $wait = [math]::Max(0, ($limit - $elapsed)) }
        $null = Get-Data -Name 'Sleep' -Arguments @($wait)
    }
}
finally {
    $last = Get-PolicySample
    $samples += $last
    $report += $last
    $cleanup = Invoke-Cleanup -Name $userName -Sid $userSid
}
$cleanupWord = 'ok'
if (-not $cleanup.Ok) { $cleanupWord = (@($cleanup.Notes) -join '; ') }
$report += ('EINDE stop=' + $stop + ' pogingen=' + $attempts + ' mislukt=' + $failed + ' opruimen=' + $cleanupWord)

# --- Het resultaat ---

$all = @($report | ForEach-Object { ConvertTo-Line -Text ([string] $_) -Max 400 })
$text = ($all -join '~NL~')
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
$sha = ''
$hashed = Get-Data -Name 'Hash' -Arguments @($resultFile)
if ($hashed.Ok) { $sha = [string] $hashed.Value }
if ($sha -notmatch '^[0-9a-f]{64}$') {
    Write-Failure 'hash-failed' 'de controlesom van het resultaat kon op de VM niet worden berekend'
    exit 0
}
$enforcedWord = 'false'
if ($blockedAt -ge 0 -or $stop -eq 'blocked') { $enforcedWord = 'true' }
$cleanupJson = 'true'
if (-not $cleanup.Ok) { $cleanupJson = 'false' }
Write-Output ('Kanarie: ' + $stop + ' na ' + $attempts + ' pogingen; AppLocker blokkeerde ' + $(if ($enforcedWord -eq 'true') { ('na ' + $blockedAt + ' s sinds het opstarten') } else { 'niet' }))
Write-Header ('{"ok":true,"action":"canary","enforced":' + $enforcedWord + ',"stop":"' + $stop + '","attempts":' + $attempts + ',"failed":' + $failed + ',"first":' + $firstAt + ',"last":' + $lastAt + ',"blockedAt":' + $blockedAt + ',"blockedApply":' + $blockedApply + ',"minutes":' + $minutes + ',"seconds":' + $limit + ',"cleanup":' + $cleanupJson + ',"lines":' + @($all).Count + ',"length":' + $text.Length + ',"sha256":"' + $sha + '","clipped":' + $clipped + '}')
exit 0
