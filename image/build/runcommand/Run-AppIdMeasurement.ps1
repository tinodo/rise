# Run-AppIdMeasurement.ps1 - de METING voor de bewaking van AppLocker midden in een examen (Run Command, SYSTEM, Windows PowerShell 5.1, FullLanguage, alleen ASCII, alleen op de wegwerp test-VM van een run).
# Vragen (opdracht van de coordinator, 25 december 2026): (1) kan de herstelactie van de dienst Application Identity (appidsvc) worden ingesteld ('sc failure'), en wat staat er standaard? (2) staat AppLocker
# open als de dienst stopt? (3) loopt de handhaving door na een herstart van de dienst, en hoe snel is ze terug? Daarmee beslist de bewaking (watchdog) wat ze mag herstarten en hoe lang het venster zonder handhaving is.
# [BRON, Learn: 'Configure the Application Identity service', bijgewerkt 24 februari 2025] Stopping this service prevents AppLocker policies from being enforced; de dienst is sinds Windows 10 een beschermd proces.
# [BRON, Learn: SERVICE_FAILURE_ACTIONS_FLAG] Een herstelactie wordt alleen ingepland als het proces van de dienst eindigt zonder SERVICE_STOPPED te melden (een crash), of met de vlag aan ook als de dienst stopt met een
# afsluitcode anders dan 0. Een gewone stop ('sc stop', afsluitcode 0) geeft dus nooit een herstelactie.
# Wat het script doet, in de volgorde van $RiseAppIdStages (standaard query,baseline,stopped,restart; elke naam hoogstens een keer, behalve crash):
#   query      alleen lezen: sc query, queryex, qc, qfailure, qfailureflag, qtriggerinfo en sdshow van appidsvc en sc query van het stuurprogramma appid, en welke diensten in het proces van appidsvc draaien.
#              Uit de SDDL volgt of Users, Authenticated Users, Everyone of INTERACTIVE de dienst mogen stoppen of starten (de student mag dat nooit).
#   baseline   een tijdelijke student (lid van Users) start elke $RiseAppIdIntervalSeconds seconden 'cmd.exe /c exit 42', hoogstens $RiseAppIdBaselineAttempts keer, tot de eerste blokkade. Geen blokkade: AppLocker
#              handhaaft nu niet, de stappen die de dienst aanraken worden overgeslagen en er verandert niets.
#   stopped    appidsvc stoppen zoals de herstelstap service-restart van het image: sc stop; weigert dat (1051: een afhankelijke dienst draait, het stuurprogramma applockerfltr), dan Stop-Service -Force, dat die dienst eerst stopt.
#              Daarna wachten tot STOPPED (hoogstens 30 seconden per poging) en $RiseAppIdStoppedSeconds seconden pogingen. Antwoord op vraag 1 van 26 december: staat AppLocker open zolang de dienst gestopt is
#              (de pogingen blokkeren nog of lukken)? De diensten die draaiden en meestopten (applockerfltr) staan in het rapport en worden aan het eind altijd teruggezet.
#   restart    appidsvc starten (draait de dienst nog, dan eerst dezelfde stop), de gestopte afhankelijke diensten direct erachter starten (sc start, zoals het image), dan $RiseAppIdRestartSeconds seconden pogingen elke
#              $RiseAppIdIntervalSeconds seconden. Antwoord op vraag 2: hoe lang duurt het tot de eerste blokkade (een verse dienst zet een beleid pas 110 tot 130 seconden na het starten om; gemeten)?
#   Bij elke stap staan regels INFO toestand met de toestand van de dienst en van de stuurprogramma's appid en applockerfltr (voor en na de stap, na de stop en na de start).
#   crash      alleen als het proces van appidsvc alleen die dienst draait: taskkill /f op dat proces ('een crash'), dan $RiseAppIdCrashSeconds seconden pogingen en de toestand van de dienst per poging. Komt de dienst niet
#              terug, dan start het script hem met sc start. Een beschermd proces laat zich vermoedelijk niet stoppen (dan staat er kill=denied: ook een antwoord). Twee keer is zinvol: voor en na 'failure'.
#   failure    sc failure appidsvc reset= 86400 actions= restart/5000/restart/5000/restart/30000 en sc failureflag appidsvc 1, en teruglezen met qfailure en qfailureflag. De test-VM gaat na de run weg: er wordt niets teruggezet.
# Het script raakt alleen de dienst appidsvc, de diensten die van haar afhangen en meestoppen (applockerfltr; het stuurprogramma appid wordt alleen gelezen), nooit het beleid, de firewall, een andere dienst of 'sc config'.
# Wat het stopte, zet het aan het eind altijd terug (ook bij een fout of een overgeslagen stap): appidsvc en die diensten starten met sc start (feit restored). Het account en zijn profiel worden altijd opgeruimd.
# Run Command geeft hoogstens de laatste 4096 tekens terug. Daarom schrijft het script alle regels (INFO, SC, POGING, STAGE, EINDE) als een regel met ~NL~ ertussen naar C:\RISE\state\pipeline-appid-measure.txt (hoogstens
# 20000 tekens) en geeft het alleen een kopregel terug: RISE-APPID {"ok":true,"action":"appid-measure","stages":"query,baseline,...","baseline":"blocked",...,"lines":N,"length":N,"sha256":"<64 tekens>","clipped":false}, of
# RISE-APPID {"ok":false,"action":"appid-measure","reason":"<code>","detail":"<korte tekst>"} met reden stages-invalid, language-mode, module-missing, module-not-loaded, launcher-unavailable, user-failed, write-failed
# of hash-failed. De pipeline haalt het bestand in stukken van 3000 tekens op met Read-EvidenceChunk.ps1 ($RiseChunkFile) en controleert de lengte en de SHA-256. Seconden die niet te bepalen zijn, staan als -1.
# Variabelen die de pipeline of de tests voor het script zetten: $RiseAppIdStages, $RiseAppIdIntervalSeconds (5), $RiseAppIdBaselineAttempts (8), $RiseAppIdStoppedSeconds (60), $RiseAppIdRestartSeconds (180),
# $RiseAppIdCrashSeconds (90), $RiseAppIdMaxMinutes (30, daarna worden de volgende stappen overgeslagen), $RiseAppIdModule, $RiseAppIdResult en $RiseAppIdProviders (een hashtable met scriptblokken per bron; de bronnen
# Dependents en ForceStop moet een test zelf geven: zonder eigen bron draait ze niet de echte Stop-Service -Force op deze machine).
# [GEMETEN door de pipeline, run 51906405953, snelle VM van 2026.12.6] sc stop gaf 1051; een gewone gebruiker mag de dienst niet stoppen of starten (alleen SY en BA, IU en SU alleen query); taskkill en sc failure op de dienst
# gaven toegang geweigerd, ook voor SYSTEM; de herstelacties staan standaard op RESTART na 120 s en dan na 300 s; AppLocker bleef blokkeren (48 van 48). Dat de stap stopped en restart daar niets konden doen, kwam door 1051.
# [GEMETEN op de Azure-VM van bouw 2026.12.8] Stop-Service -Force stopte de dienst en applockerfltr (het enige afhankelijke deel), daarna gaf sc start 0 en startte applockerfltr met sc start weer. Niet gemeten (deze versie
# van het script is nog nooit op een VM gedraaid): wat AppLocker doet zolang de dienst gestopt is en hoe snel de blokkade terug is na een herstart. De tests (Test-RuntimeAppIdMeasurement.vm.ps1) draaien het met nepbronnen en een nepklok.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$stageText = 'query,baseline,stopped,restart'
$interval = 5
$baselineAttempts = 8
$stoppedSeconds = 60
$restartSeconds = 180
$crashSeconds = 90
$maxMinutes = 30
$modulePath = 'C:\RISE\bin\lib\RiseLaunch.psm1'
$resultFile = 'C:\RISE\state\pipeline-appid-measure.txt'
$maxChars = 20000
$maxAttempts = 260
$exitWaitSeconds = 10
$override = @{}
if (Test-Path variable:RiseAppIdStages) { $stageText = [string] $RiseAppIdStages }
if (Test-Path variable:RiseAppIdIntervalSeconds) { $interval = [int] $RiseAppIdIntervalSeconds }
if (Test-Path variable:RiseAppIdBaselineAttempts) { $baselineAttempts = [int] $RiseAppIdBaselineAttempts }
if (Test-Path variable:RiseAppIdStoppedSeconds) { $stoppedSeconds = [int] $RiseAppIdStoppedSeconds }
if (Test-Path variable:RiseAppIdRestartSeconds) { $restartSeconds = [int] $RiseAppIdRestartSeconds }
if (Test-Path variable:RiseAppIdCrashSeconds) { $crashSeconds = [int] $RiseAppIdCrashSeconds }
if (Test-Path variable:RiseAppIdMaxMinutes) { $maxMinutes = [int] $RiseAppIdMaxMinutes }
if (Test-Path variable:RiseAppIdModule) { $modulePath = [string] $RiseAppIdModule }
if (Test-Path variable:RiseAppIdResult) { $resultFile = [string] $RiseAppIdResult }
if (Test-Path variable:RiseAppIdProviders) { $override = $RiseAppIdProviders }

$script:Report = @()
$script:Facts = [ordered] @{}
$script:AttemptCount = 0
$script:ScCalls = 0
$script:DependentNames = @()
$script:StopTouched = $false
# Bronnen die een test met nepbronnen zelf moet geven: zonder eigen bron draait er niet de echte (Stop-Service -Force op appidsvc, de echte lijst van de machine). Zonder nepbronnen (de VM) gelden de standaardbronnen.
$script:NeedsOverride = @('Dependents', 'ForceStop')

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
    Write-Output ('RISE-APPID ' + $Json)
}

function Write-Failure {
    param([string] $Reason, [string] $Detail)
    Write-Output ('De meting draaide niet: ' + $Reason + ': ' + (ConvertTo-JsonText -Text $Detail -Max 200))
    Write-Header ('{"ok":false,"action":"appid-measure","reason":"' + $Reason + '","detail":"' + (ConvertTo-JsonText -Text $Detail -Max 160) + '"}')
}

function Add-Report {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    $script:Report += (ConvertTo-Line -Text $Text -Max $Max)
}

function Set-Fact {
    param([string] $Name, $Value)
    $script:Facts[$Name] = $Value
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

# De seconden tussen twee tijden, of -1 als een van beide niet bekend is.
function Get-SecondsSince {
    param($Then, $Now)
    if (($Then -isnot [datetime]) -or ($Now -isnot [datetime])) { return -1 }
    $seconds = [int] [math]::Round(($Now - $Then).TotalSeconds)
    if ($seconds -lt 0) { return -1 }
    return $seconds
}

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
$script:Default['Password'] = { New-RandomPassword }
$script:Default['LanguageMode'] = { [string] $ExecutionContext.SessionState.LanguageMode }
$script:Default['ModuleExists'] = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf }
$script:Default['LoadLauncher'] = {
    param($Path)
    Import-Module -Name $Path -Force -Global -DisableNameChecking -ErrorAction Stop
    Test-RiseLauncherAvailable
}
# sc.exe met argumenten: de afsluitcode en de regels. Alleen sc.exe; het script geeft hem alleen opdrachten voor appidsvc, het stuurprogramma appid (lezen) en de diensten die van appidsvc afhangen (lezen en starten).
$script:Default['Sc'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $text = @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
    @{ Exit = $LASTEXITCODE; Lines = $text }
}
# De namen van de diensten die in een proces draaien (tasklist /svc), voor de controle dat appidsvc zijn proces niet deelt.
$script:Default['ServicesInProcess'] = {
    param($ProcessId)
    $exe = Join-Path $env:SystemRoot 'System32\tasklist.exe'
    $names = @()
    foreach ($line in @(& $exe /svc /fi ('PID eq ' + [int] $ProcessId) /fo csv /nh 2>&1 | ForEach-Object { "$_" })) {
        $match = [regex]::Match($line, '^"[^"]*","(\d+)","([^"]*)"')
        if ($match.Success -and ([int] $match.Groups[1].Value -eq [int] $ProcessId)) { $names += @($match.Groups[2].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    }
    $names
}
# Een crash nabootsen: taskkill /f /pid. Alleen op het nummer van het proces van appidsvc, nadat is gebleken dat dat proces geen andere dienst draait.
$script:Default['KillPid'] = {
    param($ProcessId)
    $exe = Join-Path $env:SystemRoot 'System32\taskkill.exe'
    $text = @(& $exe /f /pid ([int] $ProcessId) 2>&1 | ForEach-Object { "$_" })
    @{ Exit = $LASTEXITCODE; Lines = $text }
}
# De lopende diensten die van appidsvc afhangen (op het image: het stuurprogramma applockerfltr). sc stop weigert met 1051 zolang er een draait.
$script:Default['Dependents'] = {
    @((Get-Service -Name 'appidsvc' -ErrorAction Stop).DependentServices | Where-Object { [string] $_.Status -eq 'Running' } | ForEach-Object { [string] $_.Name })
}
# Stop-Service -Force op appidsvc: stopt eerst de afhankelijke diensten. Het enige dat dit script met Stop-Service doet.
$script:Default['ForceStop'] = { Stop-Service -Name 'appidsvc' -Force -ErrorAction Stop }
$script:Default['StaleUsers'] = {
    @(Get-LocalUser -ErrorAction Stop | Where-Object { [string] $_.Name -like 'riseapp*' } | ForEach-Object { @{ Name = [string] $_.Name; Sid = [string] $_.SID.Value } })
}
$script:Default['CreateUser'] = {
    param($Name, $Password)
    $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
    [void] (New-LocalUser -Name $Name -Password $secure -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE meting appidsvc (tijdelijk)')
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
$script:Default['Hash'] = { param($Path) Get-Sha256Text -Path $Path }

function Get-Data {
    param([string] $Name, [object[]] $Arguments = @())
    try {
        $block = $null
        if ($override.ContainsKey($Name)) { $block = $override[$Name] }
        elseif ($override.Count -gt 0 -and $script:NeedsOverride -contains $Name) { throw ('bron ' + $Name + ' ontbreekt in de nagebootste wereld van deze test') }
        else { $block = $script:Default[$Name] }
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

function Invoke-Pause {
    param([double] $Seconds)
    $null = Get-Data -Name 'Sleep' -Arguments @($Seconds)
}

# sc.exe met argumenten: de afsluitcode en de regels. Een bron die faalt, is afsluitcode -1 met de reden als regel.
function Invoke-Sc {
    param([string[]] $Arguments)
    $script:ScCalls = $script:ScCalls + 1
    $r = Get-Data -Name 'Sc' -Arguments @(, $Arguments)
    if (-not $r.Ok) { return @{ Exit = -1; Lines = @($r.Error) } }
    $code = -1
    $lines = @()
    if ($r.Value -is [hashtable]) {
        if ($r.Value.ContainsKey('Exit')) { $code = [int] $r.Value['Exit'] }
        if ($r.Value.ContainsKey('Lines')) { $lines = @($r.Value['Lines']) }
    }
    return @{ Exit = $code; Lines = $lines }
}

# De eerste regels van een antwoord van sc.exe op een regel: lege regels weg, de binnenste witruimte samengevouwen, hoogstens $Count regels.
function Join-ScLine {
    param($Lines, [int] $Count = 6)
    $kept = @()
    foreach ($line in @($Lines)) {
        $text = ([regex]::Replace(([string] $line).Trim(), '\s+', ' '))
        if ($text.Length -gt 0) { $kept += $text }
    }
    if ($kept.Count -gt $Count) { $kept = @($kept | Select-Object -First $Count) }
    if ($kept.Count -eq 0) { return '(geen uitvoer)' }
    return ($kept -join ' / ')
}

function Add-ScReport {
    param([string] $Label, $Answer, [int] $Count = 6, [int] $Max = 420)
    Add-Report -Text ('SC ' + $Label + ' exit=' + $Answer.Exit + ' uitvoer=' + (Join-ScLine -Lines $Answer.Lines -Count $Count)) -Max $Max
}

# De toestand en het procesnummer van de dienst uit sc queryex: STATE (RUNNING, STOPPED, START_PENDING, ...) en PID. ONBEKEND en 0 als het er niet staat.
function Get-ServiceFacts {
    $answer = Invoke-Sc -Arguments @('queryex', 'appidsvc')
    $state = 'ONBEKEND'
    $processId = 0
    foreach ($line in @($answer.Lines)) {
        $match = [regex]::Match([string] $line, '^\s*STATE\s*:\s*[0-9]+\s+([A-Z_]+)')
        if ($match.Success) { $state = $match.Groups[1].Value }
        $pidMatch = [regex]::Match([string] $line, '^\s*PID\s*:\s*([0-9]+)')
        if ($pidMatch.Success) { $processId = [int] $pidMatch.Groups[1].Value }
    }
    return @{ State = $state; Pid = $processId }
}

# Wacht tot de dienst de gevraagde toestand heeft, hoogstens $Limit seconden. Geeft of hij bereikt is en na hoeveel seconden (op de klok van de VM).
function Wait-ServiceState {
    param([string] $Wanted, [int] $Limit)
    $started = Get-Now
    $state = (Get-ServiceFacts).State
    while ($state -ne $Wanted) {
        if ((Get-SecondsSince -Then $started -Now (Get-Now)) -ge $Limit) { break }
        Invoke-Pause -Seconds 1
        $state = (Get-ServiceFacts).State
    }
    return @{ Reached = ($state -eq $Wanted); Seconds = (Get-SecondsSince -Then $started -Now (Get-Now)); State = $state }
}

# De toestand (RUNNING, STOPPED, ...) van een stuurprogramma of een dienst die van appidsvc afhangt, uit sc query. ONBEKEND als het er niet staat. Alleen een naam van tekens die in een dienstnaam horen.
function Get-ScState {
    param([string] $Name)
    if ($Name -notmatch '^[A-Za-z0-9_.$-]{1,60}$') { return 'ONBEKEND' }
    $answer = Invoke-Sc -Arguments @('query', $Name)
    foreach ($line in @($answer.Lines)) {
        $match = [regex]::Match([string] $line, '^\s*STATE\s*:\s*[0-9]+\s+([A-Z_]+)')
        if ($match.Success) { return $match.Groups[1].Value }
    }
    return 'ONBEKEND'
}

# Een regel INFO met wat de dienst en de stuurprogramma's appid en applockerfltr nu doen; geeft de toestanden terug.
function Add-StateReport {
    param([string] $Label)
    $facts = Get-ServiceFacts
    $appid = Get-ScState -Name 'appid'
    $filter = Get-ScState -Name 'applockerfltr'
    Add-Report -Text ('INFO toestand ' + $Label + ': dienst=' + $facts.State + ' pid=' + $facts.Pid + ' appid=' + $appid + ' applockerfltr=' + $filter)
    return @{ Service = $facts.State; Pid = $facts.Pid; Appid = $appid; Filter = $filter }
}

# Stopt appidsvc zoals de herstelstap service-restart van het image: sc stop; weigert dat (1051: een afhankelijke dienst draait) of lukt het niet binnen de tijd, dan Stop-Service -Force, dat die diensten eerst stopt. De lopende
# afhankelijke diensten gaan voor de stop in $script:DependentNames: het script zet ze aan het eind terug. Geeft de afsluitcode van sc stop, of STOPPED is bereikt, na hoeveel seconden en via sc, force of none.
# StopLabel is het label van de regel SC met het antwoord van sc stop (de pipeline leest 'stop' voor de stap stopped).
function Stop-AppIdService {
    param([string] $Label, [string] $StopLabel = '')
    if (-not $StopLabel) { $StopLabel = $Label + '-stop' }
    $facts = Get-ServiceFacts
    $listed = Get-Data -Name 'Dependents'
    $running = @()
    $note = ''
    if ($listed.Ok) { $running = @(@($listed.Value) | Where-Object { $_ -and ([string] $_ -match '^[A-Za-z0-9_.$-]{1,60}$') } | ForEach-Object { [string] $_ }) }
    else {
        # Niet te lezen: het stuurprogramma applockerfltr is het bekende afhankelijke deel; draait het, dan gaat het mee op de lijst om terug te zetten.
        $note = ' (niet te lezen: ' + (ConvertTo-Line -Text ([string] $listed.Error) -Max 100) + '; applockerfltr geldt als het draait)'
        if ((Get-ScState -Name 'applockerfltr') -eq 'RUNNING') { $running = @('applockerfltr') }
    }
    foreach ($name in $running) { if ($script:DependentNames -notcontains $name) { $script:DependentNames = @($script:DependentNames) + $name } }
    Add-Report -Text ('INFO ' + $Label + ': dienst=' + $facts.State + ' pid=' + $facts.Pid + ' afhankelijk=' + $(if ($running.Count -gt 0) { ($running -join ',') } else { 'geen' }) + $note)
    $script:StopTouched = $true
    $stop = Invoke-Sc -Arguments @('stop', 'appidsvc')
    Add-ScReport -Label $StopLabel -Answer $stop
    $via = 'sc'
    $limit = 3
    if ($stop.Exit -eq 0) { $limit = 30 }
    $waited = Wait-ServiceState -Wanted 'STOPPED' -Limit $limit
    if (-not $waited.Reached) {
        $via = 'force'
        $force = Get-Data -Name 'ForceStop'
        Add-Report -Text ('INFO ' + $Label + ': Stop-Service -Force ' + $(if ($force.Ok) { 'ok' } else { 'fout: ' + $force.Error }))
        $limit = 3
        if ($force.Ok) { $limit = 30 }
        $waited = Wait-ServiceState -Wanted 'STOPPED' -Limit $limit
    }
    if (-not $waited.Reached) { $via = 'none' }
    Add-Report -Text ('INFO ' + $Label + ' wachten op STOPPED: bereikt=' + $waited.Reached + ' seconden=' + $waited.Seconds + ' toestand=' + $waited.State + ' via=' + $via)
    return @{ Exit = $stop.Exit; Reached = [bool] $waited.Reached; Seconds = $waited.Seconds; Via = $via }
}

# Start de diensten die het script met appidsvc stopte (sc start; 1056 is al gestart) en wacht per dienst hoogstens $Limit seconden op RUNNING. Geeft of ze allemaal draaien.
function Start-Dependents {
    param([string] $Label, [int] $Limit = 15)
    $all = $true
    foreach ($name in @($script:DependentNames)) {
        if ((Get-ScState -Name $name) -ne 'RUNNING') {
            $start = Invoke-Sc -Arguments @('start', $name)
            Add-ScReport -Label ($Label + '-' + $name) -Answer $start -Count 3
            $began = Get-Now
            $state = Get-ScState -Name $name
            while ($state -ne 'RUNNING' -and (Get-SecondsSince -Then $began -Now (Get-Now)) -lt $Limit) {
                Invoke-Pause -Seconds 1
                $state = Get-ScState -Name $name
            }
            if ($state -ne 'RUNNING') { $all = $false }
        }
    }
    return $all
}

# Aan het eind van de meting, altijd (ook na een fout of een overgeslagen stap): wat het script stopte weer draaien: appidsvc en de afhankelijke diensten die liepen. Raakte het script niets aan, dan gebeurt er niets.
function Restore-AppIdService {
    if (-not $script:StopTouched) { return $true }
    $ok = $true
    $facts = Get-ServiceFacts
    if ($facts.State -eq 'STOP_PENDING') {
        $null = Wait-ServiceState -Wanted 'STOPPED' -Limit 30
        $facts = Get-ServiceFacts
    }
    if ($facts.State -ne 'RUNNING') {
        if ($facts.State -ne 'START_PENDING') { Add-ScReport -Label 'herstel-start' -Answer (Invoke-Sc -Arguments @('start', 'appidsvc')) -Count 3 }
        $waited = Wait-ServiceState -Wanted 'RUNNING' -Limit 60
        if (-not $waited.Reached) { $ok = $false }
    }
    if (-not (Start-Dependents -Label 'herstel-start')) { $ok = $false }
    return $ok
}

# De uitkomst van een start: blokkade (Win32-fout 1260, HRESULT 0x800704ec), toegestaan (het proces startte) of mislukt (een andere stap mislukte: geen oordeel over AppLocker).
function Get-LaunchVerdict {
    param($Launch)
    if ((Get-Scalar $Launch 'Started') -eq 'True') { return 'toegestaan' }
    $error1 = -1
    $text = Get-Scalar $Launch 'Error'
    if ([regex]::IsMatch($text, '^\d{1,10}$')) { $error1 = [int64] $text }
    if (($error1 -eq 1260) -or ((Get-Scalar $Launch 'Code') -eq '2147943660')) { return 'geblokkeerd' }
    return 'mislukt'
}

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

# Een poging: een proces als de tijdelijke student. Geeft @{ Verdict; Detail; State } en schrijft een regel POGING met de stap, de seconden sinds het begin van de stap en de toestand van de dienst.
function Invoke-Attempt {
    param([string] $Stage, $StageStart)
    $script:AttemptCount = $script:AttemptCount + 1
    $facts = Get-ServiceFacts
    $seconds = Get-SecondsSince -Then $StageStart -Now (Get-Now)
    $launchName = 'appid' + $script:AttemptCount
    $launched = Get-Data -Name 'Launch' -Arguments @($launchName, $script:UserName, $script:LogonSecret)
    $verdict = 'mislukt'
    $detail = ''
    if (-not $launched.Ok) {
        $detail = 'uitzondering=' + $launched.Error
    }
    else {
        $verdict = Get-LaunchVerdict -Launch $launched.Value
        if ($verdict -eq 'toegestaan') {
            $exitText = 'draait nog'
            $waited = 0.0
            while ($waited -lt $exitWaitSeconds) {
                $info = Get-Data -Name 'ProcessInfo' -Arguments @($launchName)
                if ($info.Ok -and ((Get-Scalar $info.Value 'State') -eq 'Ready')) {
                    $exitText = Get-Scalar $info.Value 'LastResult'
                    if (-not $exitText) { $exitText = 'onbekend' }
                    break
                }
                Invoke-Pause -Seconds 0.5
                $waited = $waited + 0.5
            }
            if ($exitText -eq 'draait nog') { $null = Get-Data -Name 'StopProcess' -Arguments @($launchName) }
            $detail = 'afsluitcode=' + $exitText
        }
        else {
            $detail = 'fout=' + (Get-Scalar $launched.Value 'Stage') + ':' + (Get-Scalar $launched.Value 'Error')
        }
    }
    $null = Get-Data -Name 'CloseProcess' -Arguments @($launchName)
    Add-Report -Text ('POGING ' + $script:AttemptCount + ' stap=' + $Stage + ' t=' + $seconds + ' dienst=' + $facts.State + ' pid=' + $facts.Pid + ' uitkomst=' + $verdict + ' ' + $detail)
    return @{ Verdict = $verdict; Detail = $detail; State = $facts.State; Seconds = $seconds }
}

# Pogingen elke $interval seconden, tot $Seconds seconden na $Start, ook als er al een blokkade was: zo is te zien of de handhaving blijft. Tussen de pogingen leest het script elke seconde de toestand van de dienst
# (dat geeft RunningAt: na hoeveel seconden de dienst weer draaide). Geeft de tellingen, na hoeveel seconden de eerste en de laatste blokkade en de laatste toegestane poging kwamen, de laatste uitkomst en RunningAt.
function Watch-Enforcement {
    param([string] $Stage, [int] $Seconds, $Start)
    $result = @{ Blocked = 0; Allowed = 0; Failed = 0; FirstBlock = -1; LastBlock = -1; LastAllowed = -1; Last = 'geen'; RunningAt = -1; Attempts = 0 }
    while ($true) {
        if ($script:AttemptCount -ge $maxAttempts) { Add-Report -Text ('INFO stap ' + $Stage + ': het hoogste aantal pogingen (' + $maxAttempts + ') is bereikt'); break }
        $attempt = Invoke-Attempt -Stage $Stage -StageStart $Start
        $result.Attempts = $result.Attempts + 1
        $result.Last = $attempt.Verdict
        if ($attempt.Verdict -eq 'geblokkeerd') {
            $result.Blocked = $result.Blocked + 1
            if ($result.FirstBlock -lt 0) { $result.FirstBlock = $attempt.Seconds }
            $result.LastBlock = $attempt.Seconds
        }
        elseif ($attempt.Verdict -eq 'toegestaan') {
            $result.Allowed = $result.Allowed + 1
            $result.LastAllowed = $attempt.Seconds
        }
        else { $result.Failed = $result.Failed + 1 }
        if (($result.RunningAt -lt 0) -and ($attempt.State -eq 'RUNNING')) { $result.RunningAt = $attempt.Seconds }
        $nextAt = (Get-SecondsSince -Then $Start -Now (Get-Now)) + $interval
        if ($nextAt -gt $Seconds) { break }
        $pauseStart = Get-Now
        while ((Get-SecondsSince -Then $pauseStart -Now (Get-Now)) -lt $interval) {
            Invoke-Pause -Seconds 1
            if ($result.RunningAt -lt 0) {
                $state = (Get-ServiceFacts).State
                if ($state -eq 'RUNNING') { $result.RunningAt = Get-SecondsSince -Then $Start -Now (Get-Now) }
            }
        }
    }
    Add-Report -Text ('STAGE ' + $Stage + ' pogingen=' + $result.Attempts + ' geblokkeerd=' + $result.Blocked + ' toegestaan=' + $result.Allowed + ' mislukt=' + $result.Failed + ' eerste-blokkade=' + $result.FirstBlock + ' laatste-toegestaan=' + $result.LastAllowed + ' laatste=' + $result.Last + ' draaide-na=' + $result.RunningAt)
    return $result
}

# De regels van sdshow: wie de dienst mag stoppen (WP) of starten (RP). Users (BU), Authenticated Users (AU), Everyone (WD) en INTERACTIVE (IU) horen dat niet te mogen.
function Get-SddlRights {
    param($Lines)
    $text = ([string] (@($Lines) -join '')).Trim()
    $report = @{ Stop = $false; Start = $false; Aces = 0 }
    $parts = @()
    foreach ($match in [regex]::Matches($text, '\(A;[^;]*;([A-Z]*);[^;]*;[^;]*;([A-Z0-9-]+)\)')) {
        $report.Aces = $report.Aces + 1
        $rights = $match.Groups[1].Value
        $trustee = $match.Groups[2].Value
        $tokens = @([regex]::Matches($rights, '..') | ForEach-Object { $_.Value })
        $canStop = (($tokens -contains 'WP') -or ($tokens -contains 'GA') -or ($tokens -contains 'GW'))
        $canStart = (($tokens -contains 'RP') -or ($tokens -contains 'GA') -or ($tokens -contains 'GX'))
        if ($trustee -in @('BU', 'AU', 'WD', 'IU', 'S-1-5-4', 'S-1-1-0', 'S-1-5-11', 'S-1-5-32-545')) {
            if ($canStop) { $report.Stop = $true }
            if ($canStart) { $report.Start = $true }
            $parts += ($trustee + ':' + $(if ($canStop) { 'stop' } else { '-' }) + '/' + $(if ($canStart) { 'start' } else { '-' }))
        }
    }
    $report['Text'] = $(if ($parts.Count -gt 0) { ($parts -join ' ') } else { 'geen ACE voor gewone gebruikers' })
    return $report
}

# --- De stappen ---

function Invoke-QueryStage {
    Add-Report -Text 'STAGE query (alleen lezen)'
    foreach ($command in @('query', 'qc', 'qfailure', 'qfailureflag', 'qtriggerinfo')) {
        $count = 6
        if ($command -eq 'qfailure') { $count = 8 }
        Add-ScReport -Label $command -Answer (Invoke-Sc -Arguments @($command, 'appidsvc')) -Count $count
    }
    $queryex = Invoke-Sc -Arguments @('queryex', 'appidsvc')
    Add-ScReport -Label 'queryex' -Answer $queryex
    $facts = Get-ServiceFacts
    Add-ScReport -Label 'query-appid-driver' -Answer (Invoke-Sc -Arguments @('query', 'appid')) -Count 4
    $sd = Invoke-Sc -Arguments @('sdshow', 'appidsvc')
    Add-ScReport -Label 'sdshow' -Answer $sd -Count 2 -Max 600
    $rights = Get-SddlRights -Lines $sd.Lines
    Add-Report -Text ('INFO sdshow: ' + $rights.Aces + ' ACE(s); gewone gebruikers: ' + $rights.Text)
    Set-Fact 'studentStop' ([bool] $rights.Stop)
    Set-Fact 'studentStart' ([bool] $rights.Start)
    $shared = 'onbekend'
    if ($facts.Pid -gt 0) {
        $services = Get-Data -Name 'ServicesInProcess' -Arguments @($facts.Pid)
        if ($services.Ok) {
            $names = @($services.Value | Where-Object { $_ })
            Add-Report -Text ('INFO diensten in het proces van appidsvc (pid ' + $facts.Pid + '): ' + $(if ($names.Count -gt 0) { ($names -join ',') } else { 'geen antwoord' }))
            $others = @($names | Where-Object { [string] $_ -ne 'AppIDSvc' })
            if ($names.Count -eq 0) { $shared = 'onbekend' } elseif ($others.Count -eq 0) { $shared = 'alleen' } else { $shared = 'gedeeld' }
        }
        else { Add-Report -Text ('INFO de diensten in het proces zijn niet te lezen: ' + $services.Error) }
    }
    else { Add-Report -Text 'INFO appidsvc draait niet (geen procesnummer)' }
    Set-Fact 'process' $shared
}

function Invoke-BaselineStage {
    Add-Report -Text 'STAGE baseline (een student, elke poging tot de eerste blokkade)'
    $start = Get-Now
    $blocked = 0
    $allowed = 0
    $failed = 0
    $attempts = 0
    for ($i = 1; $i -le $baselineAttempts; $i++) {
        $attempt = Invoke-Attempt -Stage 'baseline' -StageStart $start
        $attempts = $attempts + 1
        if ($attempt.Verdict -eq 'geblokkeerd') { $blocked = $blocked + 1; break }
        if ($attempt.Verdict -eq 'toegestaan') { $allowed = $allowed + 1 } else { $failed = $failed + 1 }
        if ($i -lt $baselineAttempts) { Invoke-Pause -Seconds $interval }
    }
    $word = 'allowed'
    if ($blocked -gt 0) { $word = 'blocked' } elseif ($allowed -eq 0) { $word = 'failed' }
    Add-Report -Text ('STAGE baseline pogingen=' + $attempts + ' geblokkeerd=' + $blocked + ' toegestaan=' + $allowed + ' mislukt=' + $failed + ' uitkomst=' + $word)
    Set-Fact 'baseline' $word
    Set-Fact 'baselineAttempts' $attempts
    return $word
}

function Invoke-StoppedStage {
    Add-Report -Text 'STAGE stopped (sc stop of Stop-Service -Force, dan pogingen)'
    $stop = Stop-AppIdService -Label 'stopped' -StopLabel 'stop'
    Set-Fact 'stopExit' $stop.Exit
    Set-Fact 'stopVia' $stop.Via
    Set-Fact 'stopReached' ([bool] $stop.Reached)
    if (@($script:DependentNames).Count -gt 0) { Set-Fact 'dependents' (@($script:DependentNames) -join ',') }
    $after = Add-StateReport -Label 'na-stop'
    Set-Fact 'stopAppid' $after.Appid
    Set-Fact 'stopFilter' $after.Filter
    if (-not $stop.Reached) {
        Add-Report -Text 'INFO de dienst is niet gestopt: er is niets te observeren zonder stop'
        Set-Fact 'stoppedAttempts' 0
        return
    }
    $watch = Watch-Enforcement -Stage 'stopped' -Seconds $stoppedSeconds -Start (Get-Now)
    Set-Fact 'stoppedAttempts' $watch.Attempts
    Set-Fact 'stoppedBlocked' $watch.Blocked
    Set-Fact 'stoppedAllowed' $watch.Allowed
    Set-Fact 'stoppedFailed' $watch.Failed
}

function Invoke-RestartStage {
    Add-Report -Text 'STAGE restart (sc start en de afhankelijke diensten, dan pogingen)'
    $facts = Get-ServiceFacts
    Add-Report -Text ('INFO voor het starten: dienst=' + $facts.State + ' pid=' + $facts.Pid)
    if ($facts.State -eq 'RUNNING') {
        $null = Stop-AppIdService -Label 'voor-herstart'
    }
    $startAt = Get-Now
    $start = Invoke-Sc -Arguments @('start', 'appidsvc')
    Add-ScReport -Label 'start' -Answer $start
    Set-Fact 'startExit' $start.Exit
    $afterStart = Get-ServiceFacts
    Add-Report -Text ('INFO direct na sc start (na ' + (Get-SecondsSince -Then $startAt -Now (Get-Now)) + ' seconden): dienst=' + $afterStart.State + ' pid=' + $afterStart.Pid)
    # De afhankelijke diensten die het script stopte direct erachter, zoals de herstelstap van het image doet.
    $dependentsUp = Start-Dependents -Label 'start'
    if (@($script:DependentNames).Count -gt 0) { Set-Fact 'dependentsUp' ([bool] $dependentsUp) }
    $started = Add-StateReport -Label 'na-start'
    Set-Fact 'startAppid' $started.Appid
    Set-Fact 'startFilter' $started.Filter
    $watch = Watch-Enforcement -Stage 'restart' -Seconds $restartSeconds -Start $startAt
    Set-Fact 'startRunningAfter' $watch.RunningAt
    Set-Fact 'restartAttempts' $watch.Attempts
    Set-Fact 'restartBlocked' $watch.Blocked
    Set-Fact 'restartAllowed' $watch.Allowed
    Set-Fact 'restartFailed' $watch.Failed
    Set-Fact 'restartFirstBlock' $watch.FirstBlock
    Set-Fact 'restartLastAllowed' $watch.LastAllowed
    Set-Fact 'restartEnd' $watch.Last
}

function Invoke-CrashStage {
    param([int] $Index)
    $label = 'crash' + $Index
    Add-Report -Text ('STAGE ' + $label + ' (taskkill /f op het proces van appidsvc)')
    $prefix = 'c' + $Index
    $qfailure = Invoke-Sc -Arguments @('qfailure', 'appidsvc')
    Add-ScReport -Label ($label + '-qfailure') -Answer $qfailure -Count 8
    $facts = Get-ServiceFacts
    if ($facts.State -ne 'RUNNING' -or $facts.Pid -le 0) {
        Add-Report -Text ('INFO de dienst draait niet (' + $facts.State + '): niets te stoppen')
        Set-Fact ($prefix + 'Kill') 'skipped'
        return
    }
    $services = Get-Data -Name 'ServicesInProcess' -Arguments @($facts.Pid)
    $names = @()
    if ($services.Ok) { $names = @($services.Value | Where-Object { $_ }) }
    $others = @($names | Where-Object { [string] $_ -ne 'AppIDSvc' })
    if (-not $services.Ok -or $names.Count -eq 0 -or $others.Count -gt 0) {
        Add-Report -Text ('INFO het proces (pid ' + $facts.Pid + ') is niet alleen van appidsvc of de diensten zijn niet te lezen: niet gestopt (' + $(if ($services.Ok) { ($names -join ',') } else { $services.Error }) + ')')
        Set-Fact ($prefix + 'Kill') 'skipped'
        return
    }
    $kill = Get-Data -Name 'KillPid' -Arguments @($facts.Pid)
    $killExit = -1
    $killLines = @()
    if ($kill.Ok) {
        $exitText = Get-Scalar $kill.Value 'Exit'
        if ([regex]::IsMatch($exitText, '^-?\d{1,10}$')) { $killExit = [int] $exitText }
        $killLines = @(Get-ListItem -Object $kill.Value -Name 'Lines')
    }
    else { $killLines = @($kill.Error) }
    Add-Report -Text ('SC ' + $label + '-taskkill exit=' + $killExit + ' uitvoer=' + (Join-ScLine -Lines $killLines -Count 3))
    Set-Fact ($prefix + 'Exit') $killExit
    if ($killExit -ne 0) {
        Set-Fact ($prefix + 'Kill') 'denied'
        return
    }
    Set-Fact ($prefix + 'Kill') 'killed'
    $killedAt = Get-Now
    $watch = Watch-Enforcement -Stage $label -Seconds $crashSeconds -Start $killedAt
    Set-Fact ($prefix + 'Recovered') $watch.RunningAt
    Set-Fact ($prefix + 'Blocked') $watch.Blocked
    Set-Fact ($prefix + 'Allowed') $watch.Allowed
    $after = Get-ServiceFacts
    Set-Fact ($prefix + 'Manual') $false
    if ($after.State -ne 'RUNNING') {
        $start = Invoke-Sc -Arguments @('start', 'appidsvc')
        Add-ScReport -Label ($label + '-start-met-de-hand') -Answer $start
        $null = Wait-ServiceState -Wanted 'RUNNING' -Limit 60
        Set-Fact ($prefix + 'Manual') $true
    }
}

function Invoke-FailureStage {
    Add-Report -Text 'STAGE failure (herstelacties instellen en teruglezen)'
    $set = Invoke-Sc -Arguments @('failure', 'appidsvc', 'reset=', '86400', 'actions=', 'restart/5000/restart/5000/restart/30000')
    Add-ScReport -Label 'failure' -Answer $set
    Set-Fact 'failureSetExit' $set.Exit
    $flag = Invoke-Sc -Arguments @('failureflag', 'appidsvc', '1')
    Add-ScReport -Label 'failureflag' -Answer $flag
    Set-Fact 'failureFlagExit' $flag.Exit
    Add-ScReport -Label 'qfailure-na' -Answer (Invoke-Sc -Arguments @('qfailure', 'appidsvc')) -Count 8
    Add-ScReport -Label 'qfailureflag-na' -Answer (Invoke-Sc -Arguments @('qfailureflag', 'appidsvc'))
}

# --- Voorwaarden ---

$allowedStages = @('query', 'baseline', 'stopped', 'restart', 'crash', 'failure')
$stages = @($stageText -split ',' | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
$invalid = @($stages | Where-Object { $allowedStages -notcontains $_ })
$duplicates = @($stages | Group-Object | Where-Object { $_.Count -gt 1 -and $_.Name -ne 'crash' })
if ($stages.Count -eq 0 -or $invalid.Count -gt 0 -or $duplicates.Count -gt 0 -or $stages.Count -gt 12) {
    Write-Failure 'stages-invalid' ('de stappen zijn onbekend of komen dubbel voor: ' + $stageText)
    exit 0
}
$language = Get-Data -Name 'LanguageMode'
$languageText = 'onbekend'
if ($language.Ok) { $languageText = [string] $language.Value }
$needsStudent = (@($stages | Where-Object { $_ -ne 'query' -and $_ -ne 'failure' }).Count -gt 0)
$launcherDetail = '-'
if ($needsStudent) {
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
}
if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }

$script:UserName = ''
$script:LogonSecret = ''
$userSid = ''
if ($needsStudent) {
    $staleRead = Get-Data -Name 'StaleUsers'
    if ($staleRead.Ok) {
        foreach ($stale in @($staleRead.Value)) {
            if ($null -ne $stale) { $null = Invoke-Cleanup -Name (Get-Scalar $stale 'Name') -Sid (Get-Scalar $stale 'Sid') }
        }
    }
    $script:UserName = 'riseapp' + (([guid]::NewGuid().ToString('N')).Substring(0, 6))
    $passwordRead = Get-Data -Name 'Password'
    if (-not $passwordRead.Ok) {
        Write-Failure 'user-failed' ('het wachtwoord kon niet worden gemaakt: ' + $passwordRead.Error)
        exit 0
    }
    $script:LogonSecret = [string] $passwordRead.Value
    $created = Get-Data -Name 'CreateUser' -Arguments @($script:UserName, $script:LogonSecret)
    if (-not $created.Ok) {
        $null = Invoke-Cleanup -Name $script:UserName -Sid ''
        Write-Failure 'user-failed' $created.Error
        exit 0
    }
    $userSid = [string] $created.Value
}

# --- De meting ---

$begin = Get-Now
Add-Report -Text ('INFO nu=' + (Format-Stamp $begin) + ' stappen=' + ($stages -join ',') + ' interval=' + $interval + ' taalmodus=' + $languageText + ' launcher=' + $launcherDetail)
$done = @()
$crashIndex = 0
$dynamicOk = $true
try {
    foreach ($stage in $stages) {
        if ((Get-SecondsSince -Then $begin -Now (Get-Now)) -ge ($maxMinutes * 60)) {
            Add-Report -Text ('INFO stap ' + $stage + ' overgeslagen: de tijdslimiet van ' + $maxMinutes + ' minuten is om')
            continue
        }
        # Bij elke stap wat de dienst en de stuurprogramma's appid en applockerfltr doen: voor en na.
        $null = Add-StateReport -Label ('voor-' + $stage)
        if ($stage -eq 'query') { Invoke-QueryStage; $done += $stage; $null = Add-StateReport -Label 'na-query'; continue }
        if ($stage -eq 'failure') { Invoke-FailureStage; $done += $stage; $null = Add-StateReport -Label 'na-failure'; continue }
        if ($stage -eq 'baseline') {
            $word = Invoke-BaselineStage
            if ($word -ne 'blocked') {
                $dynamicOk = $false
                Add-Report -Text 'INFO AppLocker handhaaft nu niet (geen blokkade): de stappen die de dienst aanraken worden overgeslagen'
            }
            $done += $stage
            $null = Add-StateReport -Label 'na-baseline'
            continue
        }
        if (-not $dynamicOk) {
            Add-Report -Text ('INFO stap ' + $stage + ' overgeslagen: de basislijn gaf geen blokkade')
            continue
        }
        if ($stage -eq 'stopped') { Invoke-StoppedStage }
        elseif ($stage -eq 'restart') { Invoke-RestartStage }
        elseif ($stage -eq 'crash') { $crashIndex = $crashIndex + 1; Invoke-CrashStage -Index $crashIndex }
        $done += $stage
        $null = Add-StateReport -Label ('na-' + $stage)
    }
}
catch {
    $message = ConvertTo-Line -Text ([string] $_.Exception.Message) -Max 150
    Add-Report -Text ('FOUT in het script: ' + $message)
    Set-Fact 'error' $message
}
finally {
    # Wat het script stopte weer draaien, ook na een fout of een overgeslagen stap.
    $restored = $false
    try { $restored = [bool] (Restore-AppIdService) }
    catch { Add-Report -Text ('FOUT bij het terugzetten: ' + (ConvertTo-Line -Text ([string] $_.Exception.Message) -Max 150)) }
    Set-Fact 'restored' $restored
    $cleanup = @{ Ok = $true; Notes = @() }
    if ($needsStudent) { $cleanup = Invoke-Cleanup -Name $script:UserName -Sid $userSid }
}
$final = Get-ServiceFacts
$endStates = Add-StateReport -Label 'eind'
$cleanupWord = 'ok'
if (-not $cleanup.Ok) { $cleanupWord = (@($cleanup.Notes) -join '; ') }
Add-Report -Text ('EINDE dienst=' + $final.State + ' pid=' + $final.Pid + ' appid=' + $endStates.Appid + ' applockerfltr=' + $endStates.Filter + ' pogingen=' + $script:AttemptCount + ' sc-opdrachten=' + $script:ScCalls + ' opruimen=' + $cleanupWord)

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
$pairs = @()
foreach ($key in $script:Facts.Keys) {
    $value = $script:Facts[$key]
    if ($value -is [bool]) { $pairs += ('"' + $key + '":' + $(if ($value) { 'true' } else { 'false' })) }
    elseif ($value -is [int] -or $value -is [long]) { $pairs += ('"' + $key + '":' + [string] $value) }
    else { $pairs += ('"' + $key + '":"' + (ConvertTo-JsonText -Text ([string] $value) -Max 30) + '"') }
}
$cleanupJson = 'true'
if (-not $cleanup.Ok) { $cleanupJson = 'false' }
$factsJson = ''
if ($pairs.Count -gt 0) { $factsJson = ',' + ($pairs -join ',') }
Write-Output ('Meting van appidsvc: ' + ($done -join ',') + '; ' + $script:AttemptCount + ' pogingen; de dienst is nu ' + $final.State)
Write-Header ('{"ok":true,"action":"appid-measure","stages":"' + ($done -join ',') + '","attempts":' + $script:AttemptCount + ',"scCalls":' + $script:ScCalls + ',"endState":"' + (ConvertTo-JsonText -Text $final.State -Max 20) + '","cleanup":' + $cleanupJson + $factsJson + ',"lines":' + @($script:Report).Count + ',"length":' + $text.Length + ',"sha256":"' + $sha + '","clipped":' + $clipped + '}')
exit 0
