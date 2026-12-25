# Run-AppIdExperiment.ps1 - de foutinjectie van postBuild.experiment, alleen voor mode test en alleen op de wegwerp test-VM van die run (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# De pipeline (image/build/Experiment.Lib.ps1) draait het script met het voorvoegsel $RiseExperimentName en zet de uitkomst in de sectie 'Foutinjectie (experiment)' van de samenvatting. Aanleiding: AppLocker handhaafde op
# sommige test-VM's niet en op andere wel, en een trage VM laat zich niet op commando vangen. Met deze injectie bootst de pipeline de toestand van een trage VM na, zodat de zelfcontrole van de eerste start en de ladder
# van de kanarie op elke gewenste run getest kunnen worden. Er zit niets in het image: een bestand dat handhaving uitzet hoort niet in een beveiligd image.
#   appid-prestart   direct nadat de VM-agent antwoordt (voor de extensie van de Entra-join en dus ruim voor apply-profile): sc.exe start appidsvc, wachten tot de dienst RUNNING is (hoogstens 60 seconden), en de tijd en
#                    de uitvoer van sc.exe vastleggen. Hypothese (NIET gemeten): in trage VM's start de dienst rond de start van de eerste-start-taak en pakt dan het beleid in apply-profile niet op.
#   appid-disabled   na de geslaagde eerste start en voor de herstart: sc.exe config appidsvc start= disabled en sc.exe stop appidsvc, wachten tot de dienst STOPPED is (hoogstens 30 seconden) en het starttype teruglezen.
#                    Verwacht: na de herstart handhaaft AppLocker niet.
# De uitvoer begint met 'EXPERIMENT begin <naam>' en eindigt met RISE-EXPERIMENT {"ok":true,"name":"<naam>",...} met alleen getallen, afsluitcodes, toestanden en true of false. Het script verandert alleen de dienst Application Identity
# (starten, het starttype en stoppen) en nooit het beleid. Het gebruikt alleen cmdlets, sc.exe en gewone operators, geen .NET-typen buiten de kern: zo werkt het ook in Constrained Language Mode. Een opdracht die faalt, geeft
# een regel met zijn afsluitcode en het script breekt nooit af. De tests zetten $RiseExperimentProviders (een hashtable met scriptblokken voor Now, Sc en Sleep) en $RiseExperimentWaitSeconds.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$name = 'appid-prestart'
if (Test-Path variable:RiseExperimentName) { $name = ([string] $RiseExperimentName).Trim() }
$override = @{}
if (Test-Path variable:RiseExperimentProviders) { $override = $RiseExperimentProviders }
$waitSeconds = 60
if ($name -eq 'appid-disabled') { $waitSeconds = 30 }
if (Test-Path variable:RiseExperimentWaitSeconds) { $waitSeconds = [int] $RiseExperimentWaitSeconds }

$script:Lines = @()

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's (ook zonder streepjes of met accolades), SID's van accounts, profielmappen, e-mailadressen en tenantdomeinen en de naam van deze computer
# met een gebruiker erachter.
function Protect-Text {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    $t = [regex]::Replace($t, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '(?i)[A-Za-z0-9-]+\.onmicrosoft\.com', '<tenant>.onmicrosoft.com')
    $t = [regex]::Replace($t, '(?i)AzureAD\\[^\s\\,;"''<>]+(?: [A-Za-z][^\s\\,;"''<>]*)?', 'AzureAD\<user>')
    $computer = [string] $env:COMPUTERNAME
    if ($computer.Length -ge 3) {
        $t = [regex]::Replace($t, '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($computer) + '\\[^\s\\,;"''<>$]+', '<computer>\<user>')
    }
    return $t
}

function ConvertTo-Ascii {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ')
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# Eerst maskeren, dan pas inkorten, zodat een afgekapt ID geen restant achterlaat.
function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    return (ConvertTo-Ascii -Text (Protect-Text -Text $Text) -Max $Max)
}

# De uitvoer wordt eerst verzameld en pas aan het einde geschreven. Elke regel is hoogstens 300 tekens en er zijn er hoogstens 11, dus de uitvoer blijft ruim onder de 4096 tekens van Run Command (een test controleert dat).
function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 220)
    $script:Lines += (Get-Excerpt -Text $Text -Max $Max)
}

# Een woord uit de uitvoer van sc.exe (een toestand of een starttype): letters, cijfers en onderstrepingstekens, hoogstens 30 tekens; leeg wordt 'ONBEKEND'.
function ConvertTo-Word {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9_]', '')
    if ($t.Length -gt 30) { $t = $t.Substring(0, 30) }
    if ($t.Length -eq 0) { return 'ONBEKEND' }
    return $t
}

# Een tijd als yyyy-MM-ddTHH:mm:ssZ (UTC, op de seconde).
function Format-Stamp {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') }
    return 'onbekend'
}

# De bronnen. De standaardbron, of de bron die de test meegaf.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['Sc'] = {
    param($ScArguments)
    $exe = Join-Path $env:SystemRoot 'System32\sc.exe'
    $text = @(& $exe @ScArguments 2>&1 | ForEach-Object { "$_" })
    @{ Exit = $LASTEXITCODE; Lines = $text }
}
$script:Default['Sleep'] = { param($Seconds) Start-Sleep -Seconds $Seconds }

function Get-Source {
    param([string] $SourceName)
    if ($override.ContainsKey($SourceName)) { return $override[$SourceName] }
    return $script:Default[$SourceName]
}

function Get-Now {
    $block = Get-Source -SourceName 'Now'
    try {
        $value = & $block
        if ($value -is [datetime]) { return $value }
    }
    catch {
        return (Get-Date)
    }
    return (Get-Date)
}

function Invoke-Pause {
    param([int] $Seconds)
    $block = Get-Source -SourceName 'Sleep'
    try { & $block $Seconds } catch { Start-Sleep -Seconds $Seconds }
}

# sc.exe met argumenten: de afsluitcode en de regels. Een uitzondering is afsluitcode -1 met de reden als regel.
function Invoke-Sc {
    param([string[]] $Arguments)
    $block = Get-Source -SourceName 'Sc'
    try {
        $answer = & $block $Arguments
        $code = -1
        if ($answer -is [hashtable] -and $answer.ContainsKey('Exit')) { $code = [int] $answer['Exit'] }
        $lines = @()
        if ($answer -is [hashtable] -and $answer.ContainsKey('Lines')) { $lines = @($answer['Lines']) }
        return @{ Exit = $code; Lines = $lines }
    }
    catch {
        $message = ''
        try { $message = [string] $_.Exception.Message } catch { $message = 'onbekende fout' }
        return @{ Exit = -1; Lines = @($message) }
    }
}

# De toestand van de dienst uit sc.exe query: het woord achter STATE (RUNNING, STOPPED, START_PENDING, ...), of ONBEKEND.
function Get-ServiceState {
    $answer = Invoke-Sc -Arguments @('query', 'appidsvc')
    foreach ($line in @($answer.Lines)) {
        $match = [regex]::Match([string] $line, '^\s*STATE\s*:\s*[0-9]+\s+([A-Z_]+)')
        if ($match.Success) { return (ConvertTo-Word $match.Groups[1].Value) }
    }
    return 'ONBEKEND'
}

# Het starttype uit sc.exe qc: het woord achter START_TYPE (AUTO_START, DEMAND_START, DISABLED, ...), of ONBEKEND.
function Get-StartType {
    $answer = Invoke-Sc -Arguments @('qc', 'appidsvc')
    foreach ($line in @($answer.Lines)) {
        $match = [regex]::Match([string] $line, '^\s*START_TYPE\s*:\s*[0-9]+\s+([A-Z_]+)')
        if ($match.Success) { return (ConvertTo-Word $match.Groups[1].Value) }
    }
    return 'ONBEKEND'
}

# De eerste regels uit de uitvoer van sc.exe op een regel: de lege regels weg, hoogstens vier.
function Join-ScLine {
    param($Lines)
    $kept = @()
    foreach ($line in @($Lines)) {
        $text = ([string] $line).Trim()
        if ($text.Length -gt 0) { $kept += $text }
    }
    if ($kept.Count -gt 4) { $kept = @($kept | Select-Object -First 4) }
    if ($kept.Count -eq 0) { return '(geen uitvoer)' }
    return ($kept -join ' / ')
}

# Wacht tot de dienst de gevraagde toestand heeft, hoogstens $waitSeconds seconden. Geeft de laatste toestand, of hij bereikt is en de seconden die het duurde (op de klok van de VM).
function Wait-ServiceState {
    param([string] $Wanted)
    $started = Get-Now
    $deadline = $started.AddSeconds($waitSeconds)
    $state = Get-ServiceState
    $reached = ($state -eq $Wanted)
    while (-not $reached) {
        if ((Get-Now) -ge $deadline) { break }
        Invoke-Pause -Seconds 1
        $state = Get-ServiceState
        $reached = ($state -eq $Wanted)
    }
    $span = (Get-Now) - $started
    $seconds = [int] $span.TotalSeconds
    return @{ State = $state; Reached = $reached; Seconds = $seconds }
}

# --- De uitvoer ---

Add-Line ('EXPERIMENT begin ' + $name)
$begin = Get-Now
Add-Line ('TIJD begin=' + (Format-Stamp $begin))
$json = ''
if ($name -eq 'appid-prestart') {
    $before = Get-ServiceState
    $beforeType = Get-StartType
    Add-Line ('VOOR toestand=' + $before + ' starttype=' + $beforeType)
    $start = Invoke-Sc -Arguments @('start', 'appidsvc')
    Add-Line ('SC start exit=' + $start.Exit + ' uitvoer=' + (Join-ScLine $start.Lines)) -Max 300
    $waited = Wait-ServiceState -Wanted 'RUNNING'
    $reachedWord = 'false'
    if ($waited.Reached) { $reachedWord = 'true' }
    Add-Line ('WACHT bereikt=' + $reachedWord + ' seconden=' + $waited.Seconds + ' toestand=' + $waited.State)
    Add-Line ('TIJD einde=' + (Format-Stamp (Get-Now)))
    $json = '"startExit":' + [int] $start.Exit + ',"reached":' + $reachedWord + ',"seconds":' + [int] $waited.Seconds + ',"before":"' + $before + '","state":"' + $waited.State + '"'
}
elseif ($name -eq 'appid-disabled') {
    $before = Get-ServiceState
    $beforeType = Get-StartType
    Add-Line ('VOOR toestand=' + $before + ' starttype=' + $beforeType)
    $config = Invoke-Sc -Arguments @('config', 'appidsvc', 'start=', 'disabled')
    Add-Line ('SC config exit=' + $config.Exit + ' uitvoer=' + (Join-ScLine $config.Lines)) -Max 300
    $stop = Invoke-Sc -Arguments @('stop', 'appidsvc')
    Add-Line ('SC stop exit=' + $stop.Exit + ' uitvoer=' + (Join-ScLine $stop.Lines)) -Max 300
    $waited = Wait-ServiceState -Wanted 'STOPPED'
    $reachedWord = 'false'
    if ($waited.Reached) { $reachedWord = 'true' }
    $afterType = Get-StartType
    Add-Line ('WACHT gestopt=' + $reachedWord + ' seconden=' + $waited.Seconds + ' toestand=' + $waited.State)
    Add-Line ('NA starttype=' + $afterType)
    Add-Line ('TIJD einde=' + (Format-Stamp (Get-Now)))
    $json = '"configExit":' + [int] $config.Exit + ',"stopExit":' + [int] $stop.Exit + ',"stopped":' + $reachedWord + ',"seconds":' + [int] $waited.Seconds + ',"before":"' + $before + '","state":"' + $waited.State + '","startType":"' + $afterType + '"'
}
else {
    Add-Line ('EXPERIMENT onbekende naam: ' + $name)
}

foreach ($line in $script:Lines) { Write-Output $line }
$nameWord = 'unknown'
if ($name -eq 'appid-prestart' -or $name -eq 'appid-disabled') { $nameWord = $name }
$tail = ''
if ($json.Length -gt 0) { $tail = ',' + $json }
Write-Output ('RISE-EXPERIMENT {"ok":true,"name":"' + $nameWord + '"' + $tail + '}')
exit 0
