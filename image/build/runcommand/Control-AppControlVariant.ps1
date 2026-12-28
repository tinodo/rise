# Control-AppControlVariant.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII), alleen voor de gehandhaafde variant van mode test (postBuild.appControlVariant) en
# alleen op de wegwerp test-VM van de run. Het script gebruikt alleen cmdlets, native opdrachten en gewone operators, zodat het ook draait als Run Command onder de gehandhaafde variant in Constrained
# Language Mode loopt (Build-AppControlVariant.ps1 heeft FullLanguage nodig en draait daarom alleen voor de activering). De pipeline zet voor dit script $RiseVariantPart en de gegevens van het deel:
#   state     de beleidsbestanden van RISE volgens CiTool (verbodsbasis en toegestane lijst: versie, geladen, auditoptie), de opstarttijd en de taalmodus van deze sessie;
#   activate  CiTool.exe --update-policy met de gehandhaafde variant ($RiseVariantCip, $RiseVariantCipSha): het pad moet onder $RiseVariantRoot\enforced of \recovery staan en de SHA-256 moet kloppen;
#   task      de staat van de herstelknop: de taak RISE-Variant-Recovery (CiTool) en de taak RISE-Variant-Restart (de herstart, los van CiTool): bestaat ze, is ze afgegaan (laatste uitvoering en uitkomst) en wanneer gaat ze af;
#   remove    de taken van de herstelknop weghalen (RISE-Variant-Recovery, RISE-Variant-Restart en de waarnemer RISE-Variant-Observer; Unregister-ScheduledTask, anders schtasks /delete) en controleren dat ze weg zijn;
#   window    wat de gehandhaafde variant blokkeerde vanaf $RiseVariantSince (yyyy-MM-ddTHH:mm:ssZ): gebeurtenissen 3077 van Code Integrity, per bestand geteld, met de uitgever uit 3089 (zelfde
#             ActivityID), het proces, het ondertekeningsniveau en het beleid (de rol volgt uit de naam: RISE-AppControl-Deny of -Allow). Bij meer dan 8 bestanden (een gehandhaafde toegestane lijst)
#             eerst per uitgever (UITGEVER) en per map (MAP) het aantal bestanden en voorbeelden. Alleen lezen; de XML komt van wevtutil qe.
#   history   de geschiedenis van de herstelknop volgens Taakplanner (het logboek Microsoft-Windows-TaskScheduler/Operational, dat Build-AppControlVariant.ps1 aanzet): of ze aan staat en per
#             gebeurtenis van de taken Recovery en Restart (taak gestart, actie gestart, actie klaar met haar afsluitcode, actie mislukt, taak gestopt) de tijd, het nummer, het programma (alleen de bestandsnaam),
#             de code en de taak (herstel of herstart), plus wat de pipeline nodig heeft: wanneer de taak begon, hoeveel acties begonnen, klaar waren of mislukten, en de afsluitcode van CiTool (ciExits: bij meer dan
#             een actie met een dubbele punt ertussen, in volgorde) en van de actie die de VM herstart (rebootExit). Alleen lezen; de XML komt van wevtutil qe.
#   knob      knob.log onder de map van de variant (geschreven door de waarnemer RISE-Variant-Observer): per regel een tijd en wat de waarnemer zag, de laatste regels. Alleen lezen.
#   helper    de launcher-helper van het image (C:\RISE\bin\RiseLaunchHelper.exe, bij de bouw van het image met csc.exe gecompileerd): bestaat hij, hoeveel bytes en de SHA-256. Alleen lezen.
# De uitvoer is korter dan 4096 tekens (de grens van Run Command), gemaskeerd (GUID's, SID's, gebruikersmappen, namen van e-mailadressen) en eindigt met
# RISE-VCONTROL {"ok":true,"part":"state",...}. De tests zetten $RiseVariantProviders (nepbronnen) en $RiseVariantRoot.
$ErrorActionPreference = 'Continue'
$part = ''
if (Test-Path variable:RiseVariantPart) { $part = [string] $RiseVariantPart }
$root = 'C:\Windows\Temp\rise-variant'
if (Test-Path variable:RiseVariantRoot) { $root = [string] $RiseVariantRoot }
$taskName = 'RISE-Variant-Recovery'
if (Test-Path variable:RiseVariantTaskName) { $taskName = [string] $RiseVariantTaskName }
$restartName = 'RISE-Variant-Restart'
if (Test-Path variable:RiseVariantRestartTaskName) { $restartName = [string] $RiseVariantRestartTaskName }
$observerName = 'RISE-Variant-Observer'
if (Test-Path variable:RiseVariantObserverTaskName) { $observerName = [string] $RiseVariantObserverTaskName }
$sinceText = ''
if (Test-Path variable:RiseVariantSince) { $sinceText = [string] $RiseVariantSince }
$cipPath = ''
if (Test-Path variable:RiseVariantCip) { $cipPath = [string] $RiseVariantCip }
$cipSha = ''
if (Test-Path variable:RiseVariantCipSha) { $cipSha = [string] $RiseVariantCipSha }
$override = @{}
if (Test-Path variable:RiseVariantProviders) { $override = $RiseVariantProviders }
$script:Lines = @()
$script:Chars = 0
$script:Skipped = 0
$script:MaxChars = 3500
$ciLog = 'Microsoft-Windows-CodeIntegrity/Operational'

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's, SID's, profielmappen en e-mailadressen.
function Protect-Text {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = [regex]::Replace($Text, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '(?i)\\Device\\HarddiskVolume[0-9]+', '<vol>')
    return $t
}

function ConvertTo-Ascii {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ')
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 150)
    return (ConvertTo-Ascii -Text (Protect-Text -Text $Text) -Max $Max)
}

function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 160)
    $line = Get-Excerpt -Text $Text -Max $Max
    if (($script:Chars + $line.Length + 1) -gt $script:MaxChars) {
        $script:Skipped = $script:Skipped + 1
        return
    }
    $script:Lines += $line
    $script:Chars = $script:Chars + $line.Length + 1
}

# Een woord of getal voor een JSON-waarde: alleen letters, cijfers, punt, min, underscore en dubbele punt (de tijden).
function ConvertTo-Token {
    param([AllowNull()][string] $Text, [int] $Max = 40)
    $t = [regex]::Replace([string] $Text, '[^A-Za-z0-9._:-]', '')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max) }
    return $t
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

function Get-List {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return @() }
    if ($Object -is [hashtable]) {
        if ($Object.ContainsKey($Name)) { return @($Object[$Name]) }
        return @()
    }
    return @($Object | Select-Object -ExpandProperty $Name -ErrorAction SilentlyContinue)
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
}

# De standaardbronnen: alleen cmdlets en native opdrachten.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = {
    $os = @(Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1)
    if ($os.Count -eq 0) { throw 'Win32_OperatingSystem gaf geen exemplaar' }
    $os[0].LastBootUpTime
}
$script:Default['CiTool'] = {
    $exe = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'CiTool.exe bestaat niet' }
    $out = @('' | & $exe --list-policies -json 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('CiTool gaf afsluitcode ' + $LASTEXITCODE) }
    $text = ($out -join "`n").Trim()
    $brace = $text.IndexOf('{')
    if ($brace -lt 0) { throw 'de uitvoer van CiTool bevat geen JSON' }
    $data = $text.Substring($brace) | ConvertFrom-Json
    $list = @($data | Select-Object -ExpandProperty Policies -ErrorAction SilentlyContinue)
    if ($list.Count -eq 0) { $list = @($data) }
    @($list | ForEach-Object {
            @{ Name = (Get-Scalar $_ 'FriendlyName'); Version = (Get-Scalar $_ 'VersionString'); Enforced = (Get-Scalar $_ 'IsEnforced'); Authorized = (Get-Scalar $_ 'IsAuthorized'); Options = @(Get-List $_ 'PolicyOptions') }
        })
}
# CiTool.exe --update-policy <pad>: de afsluitcode en de eerste regels van de uitvoer.
$script:Default['CiToolUpdate'] = {
    param($Path)
    $exe = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'CiTool.exe bestaat niet' }
    $out = @('' | & $exe --update-policy $Path 2>&1 | ForEach-Object { "$_" })
    @{ Exit = [int] $LASTEXITCODE; Lines = @($out | Select-Object -First 4) }
}
$script:Default['Sha256'] = {
    param($Path)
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
    throw 'de controlesom kon niet worden berekend'
}
# De herstelknop: Get-ScheduledTask en Get-ScheduledTaskInfo (laatste uitvoering en uitkomst, volgende uitvoering).
$script:Default['TaskInfo'] = {
    param($Name)
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop } catch { $task = $null }
    if ($null -eq $task) { return @{ Found = $false } }
    $info = $null
    try { $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop } catch { $info = $null }
    @{ Found = $true; State = (Get-Scalar $task 'State'); Last = (Get-Scalar $info 'LastRunTime'); Result = (Get-Scalar $info 'LastTaskResult'); Next = (Get-Scalar $info 'NextRunTime') }
}
$script:Default['RemoveTask'] = {
    param($Name)
    try { Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction Stop }
    catch {
        $exe = Join-Path $env:SystemRoot 'System32\schtasks.exe'
        $null = @(& $exe /delete /tn $Name /f 2>&1)
    }
}
# De gebeurtenissen als XML-tekst (wevtutil qe werkt in elke taalmodus), een element per gebeurtenis, de nieuwste eerst.
$script:Default['Events'] = {
    param($Log, $Since, $Max)
    $query = '*[System[(EventID=3077 or EventID=3089)'
    if ($null -ne $Since) { $query = $query + " and TimeCreated[@SystemTime>='" + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.000Z') + "']" }
    $query = $query + ']]'
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $lines = @(& $exe qe $Log ('/q:' + $query) ('/c:' + $Max) '/rd:true' '/f:xml' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil qe mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    @([regex]::Matches(($lines -join "`n"), '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value })
}
# De geschiedenis van de taken volgens Taakplanner: of het logboek aan staat (wevtutil gl) en de gebeurtenissen van de taken, de oudste eerst (wevtutil qe; de naam van de taak staat in de gegevens als \naam).
$script:Default['History'] = {
    param($Names, $Max)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $logName = 'Microsoft-Windows-TaskScheduler/Operational'
    $info = @(& $exe gl $logName 2>&1 | ForEach-Object { "$_" })
    $enabled = [regex]::IsMatch(($info -join "`n"), '(?im)^\s*enabled:\s*true\s*$')
    $terms = @()
    foreach ($taskLeaf in @($Names)) { $terms += ("Data[@Name='TaskName']='\" + $taskLeaf + "' or Data[@Name='TaskName']='" + $taskLeaf + "'") }
    $query = '*[EventData[' + ($terms -join ' or ') + ']]'
    $lines = @(& $exe qe $logName ('/q:' + $query) ('/c:' + $Max) '/rd:false' '/f:xml' 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil qe mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    @{ Enabled = $enabled; Events = @([regex]::Matches(($lines -join "`n"), '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value }) }
}
# knob.log (de waarnemer schrijft er elke 10 seconden een regel in): de laatste regels; een bestand dat er niet is, geeft Exists false.
$script:Default['KnobLog'] = {
    param($Path, $Tail)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Exists = $false; Lines = @() } }
    @{ Exists = $true; Lines = @(Get-Content -LiteralPath $Path -Tail $Tail -ErrorAction Stop | ForEach-Object { [string] $_ }) }
}
# De launcher-helper van het image: bestaat het bestand en hoeveel bytes heeft het (de SHA-256 komt van de bron Sha256).
$script:Default['HelperFile'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @{ Exists = $false; Size = 0 } }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    @{ Exists = $true; Size = [int64] $item.Length }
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
        $message = ''
        try { $message = [string] $_.Exception.Message } catch { $message = 'onbekende fout' }
        return @{ Ok = $false; Error = (Get-Excerpt -Text $message -Max 120) }
    }
}

function ConvertFrom-StampText {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return $null }
    if (-not [regex]::IsMatch($Text, '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')) { return $null }
    $time = $null
    try { $time = [datetime] $Text } catch { $time = $null }
    return $time
}

function Get-XmlData {
    param([string] $Event, [object[]] $Names)
    foreach ($name in $Names) {
        $m = [regex]::Match($Event, '(?s)<Data Name=[''"]' + [regex]::Escape($name) + '[''"]>(.*?)</Data>')
        if ($m.Success) {
            $t = [string] $m.Groups[1].Value
            return $t.Replace('&lt;', '<').Replace('&gt;', '>').Replace('&quot;', '"').Replace('&apos;', "'").Replace('&amp;', '&')
        }
    }
    return ''
}

function Get-Leaf {
    param([string] $Path)
    $m = [regex]::Match([string] $Path, '[^\\/]*$')
    return $m.Value
}

# Telt een bestand mee in een samenvattende tabel (per uitgever of per map): het aantal bestanden, het aantal blokkades en tot vier voorbeelden.
function Add-Aggregate {
    param($Table, [string] $Key, [int] $Count, [string] $Example)
    if (-not $Table.ContainsKey($Key)) { $Table[$Key] = @{ Files = 0; Blocks = 0; Examples = @() } }
    $row = $Table[$Key]
    $row['Files'] = 1 + [int] $row['Files']
    $row['Blocks'] = $Count + [int] $row['Blocks']
    if (@($row['Examples']).Count -lt 4) { $row['Examples'] = @($row['Examples']) + @($Example) }
}

# Een beleid van RISE: de rol (deny of allow, anders leeg), uit de naam die de generator zet (RISE-AppControl-Deny[-Audit] en RISE-AppControl-Allow[-Audit]).
function Get-Role {
    param([string] $Name)
    if ($Name -like 'RISE-AppControl-Deny*') { return 'deny' }
    if ($Name -like 'RISE-AppControl-Allow*') { return 'allow' }
    return ''
}

$stats = @{ ok = 'true' }
$extra = ''

function Invoke-StatePart {
    $now = Get-Data -Name 'Now'
    $nowTime = Get-Date
    if ($now.Ok -and ($now.Value -is [datetime])) { $nowTime = $now.Value }
    $lang = [string] $ExecutionContext.SessionState.LanguageMode
    $boot = Get-Data -Name 'BootTime'
    $bootTime = $null
    if ($boot.Ok -and ($boot.Value -is [datetime])) { $bootTime = $boot.Value }
    Add-Line ('TIJD nu ' + (Format-Time $nowTime) + '; opgestart ' + (Format-Time $bootTime) + '; taalmodus van deze sessie ' + $lang)
    $extra = ',"now":"' + (ConvertTo-Token ($nowTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') 30) + '","boot":"' + $(if ($bootTime -is [datetime]) { ConvertTo-Token ($bootTime.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') 30 } else { '' }) + '","lang":"' + (ConvertTo-Token $lang 30) + '"'
    $citool = Get-Data -Name 'CiTool'
    $count = 0
    $seen = @{}
    if (-not $citool.Ok) {
        Add-Line ('BELEID niet gelezen (' + $citool.Error + ')')
        $extra = $extra + ',"policies":-1'
        return $extra
    }
    foreach ($row in @($citool.Value)) {
        $name = Get-Scalar $row 'Name'
        $role = Get-Role -Name $name
        if ($role -eq '') { continue }
        $count = $count + 1
        $options = @(Get-List $row 'Options' | ForEach-Object { [string] $_ })
        $audit = 'false'
        foreach ($option in $options) { if (([string] $option).Trim() -ieq 'Enabled:Audit Mode') { $audit = 'true' } }
        $version = Get-Scalar $row 'Version'
        $active = Get-Scalar $row 'Enforced'
        Add-Line ('BELEID ' + $role + ' ' + $name + ' versie ' + $version + ' geladen ' + $active + ' toegestaan ' + (Get-Scalar $row 'Authorized') + ' audit ' + $audit + ' opties ' + $options.Count)
        if (-not $seen.ContainsKey($role)) {
            $seen[$role] = 'x'
            $extra = $extra + ',"' + $role + 'Version":"' + (ConvertTo-Token $version 30) + '","' + $role + 'Active":"' + (ConvertTo-Token $active 10) + '","' + $role + 'Audit":"' + $audit + '"'
        }
    }
    $extra = $extra + ',"policies":' + $count
    if ($count -eq 0) { Add-Line 'BELEID geen beleid van RISE in de lijst van CiTool' }
    return $extra
}

function Invoke-ActivatePart {
    $prefix = $root.TrimEnd('\') + '\'
    $pattern = '^' + [regex]::Escape($prefix) + '(enforced|recovery)\\\{[0-9A-Fa-f-]{36}\}\.cip$'
    if (-not [regex]::IsMatch($cipPath, $pattern) -or -not [regex]::IsMatch($cipSha, '^[0-9a-f]{64}$')) {
        Add-Line 'ACTIVEER geweigerd: het pad of de controlesom klopt niet met wat de pipeline mag vragen'
        $script:stats['ok'] = 'false'
        return ',"reason":"param"'
    }
    $sha = Get-Data -Name 'Sha256' -Arguments @($cipPath)
    if (-not $sha.Ok) {
        Add-Line ('ACTIVEER geweigerd: de controlesom van het beleidsbestand is niet te berekenen (' + $sha.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"reason":"sha256-unreadable"'
    }
    if ([string] $sha.Value -ne $cipSha) {
        Add-Line 'ACTIVEER geweigerd: de SHA-256 van het beleidsbestand is niet die van de bouwstap'
        $script:stats['ok'] = 'false'
        return ',"reason":"sha256"'
    }
    $run = Get-Data -Name 'CiToolUpdate' -Arguments @($cipPath)
    if (-not $run.Ok) {
        Add-Line ('ACTIVEER CiTool draaide niet (' + $run.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"reason":"citool"'
    }
    $exit = [int] (Get-Scalar $run.Value 'Exit')
    Add-Line ('ACTIVEER CiTool --update-policy gaf afsluitcode ' + $exit)
    foreach ($line in @(Get-List $run.Value 'Lines')) { Add-Line ('ACTIVEER uitvoer: ' + [string] $line) }
    if ($exit -ne 0) { $script:stats['ok'] = 'false' }
    return (',"exit":' + $exit)
}

$taskKeys = @{ Found = 'found'; Ran = 'ran'; State = 'state'; Result = 'lastResult'; Last = 'last' }
$restartKeys = @{ Found = 'restartFound'; Ran = 'restartRan'; State = 'restartState'; Result = 'restartResult'; Last = 'restartLast' }

# De staat van een taak van de herstelknop: een regel in de uitvoer en de velden van de resultaatregel (de sleutels per taak staan in $Keys).
function Get-OneTask {
    param([string] $Name, $Keys)
    $info = Get-Data -Name 'TaskInfo' -Arguments @($Name)
    if (-not $info.Ok) {
        Add-Line ('TAAK niet gelezen (' + $info.Error + ')')
        $script:stats['ok'] = 'false'
        return (',"' + $Keys['Found'] + '":"unknown"')
    }
    if ((Get-Scalar $info.Value 'Found') -ne 'True') {
        Add-Line ('TAAK ' + $Name + ' bestaat niet')
        return (',"' + $Keys['Found'] + '":"false","' + $Keys['Ran'] + '":"false"')
    }
    $last = $null
    $lastText = Get-Scalar $info.Value 'Last'
    if ($lastText -ne '') { try { $last = [datetime] $lastText } catch { $last = $null } }
    $ran = 'false'
    if (($last -is [datetime]) -and ($last.Year -gt 2000)) { $ran = 'true' }
    $next = $null
    $nextText = Get-Scalar $info.Value 'Next'
    if ($nextText -ne '') { try { $next = [datetime] $nextText } catch { $next = $null } }
    $result = Get-Scalar $info.Value 'Result'
    Add-Line ('TAAK ' + $Name + ' bestaat; staat ' + (Get-Scalar $info.Value 'State') + '; laatste uitvoering ' + $(if ($ran -eq 'true') { Format-Time $last } else { 'nooit' }) + ' met uitkomst ' + $result + '; volgende ' + $(if ($next -is [datetime]) { Format-Time $next } else { 'geen' }))
    return (',"' + $Keys['Found'] + '":"true","' + $Keys['Ran'] + '":"' + $ran + '","' + $Keys['State'] + '":"' + (ConvertTo-Token (Get-Scalar $info.Value 'State') 20) + '","' + $Keys['Result'] + '":"' + (ConvertTo-Token $result 20) + '","' + $Keys['Last'] + '":"' + $(if ($ran -eq 'true') { ConvertTo-Token ($last.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') + 'Z') 30 } else { '' }) + '"')
}

function Invoke-TaskPart {
    return ((Get-OneTask -Name $taskName -Keys $taskKeys) + (Get-OneTask -Name $restartName -Keys $restartKeys))
}

function Invoke-RemovePart {
    $existedAny = $false
    $allGone = $true
    foreach ($name in @($taskName, $restartName, $observerName)) {
        $before = Get-Data -Name 'TaskInfo' -Arguments @($name)
        $existed = $false
        if ($before.Ok -and ((Get-Scalar $before.Value 'Found') -eq 'True')) { $existed = $true }
        if ($existed) {
            $existedAny = $true
            $removed = Get-Data -Name 'RemoveTask' -Arguments @($name)
            if (-not $removed.Ok) { Add-Line ('HERSTELKNOP weghalen gaf een fout (' + $removed.Error + ')') }
        }
        $after = Get-Data -Name 'TaskInfo' -Arguments @($name)
        $gone = ($after.Ok -and ((Get-Scalar $after.Value 'Found') -ne 'True'))
        Add-Line ('HERSTELKNOP ' + $name + ': ' + $(if (-not $existed) { 'was er niet' } elseif ($gone) { 'weggehaald' } else { 'NIET weggehaald' }))
        if (-not $gone) { $allGone = $false }
    }
    if (-not $allGone) { $script:stats['ok'] = 'false' }
    return (',"existed":"' + $existedAny.ToString().ToLower() + '","removed":"' + $allGone.ToString().ToLower() + '"')
}

function Invoke-WindowPart {
    $since = ConvertFrom-StampText -Text $sinceText
    if ($null -eq $since) {
        Add-Line 'VENSTER geen geldige begintijd van het venster: er is niets gelezen'
        $script:stats['ok'] = 'false'
        return ',"reason":"since"'
    }
    $max = 1500
    $read = Get-Data -Name 'Events' -Arguments @($ciLog, $since, $max)
    if (-not $read.Ok) {
        Add-Line ('VENSTER ' + $ciLog + ' niet gelezen (' + $read.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"reason":"read"'
    }
    $events = @($read.Value)
    $publishers = @{}
    $groups = @{}
    $blocks = 0
    $denyBlocks = 0
    $allowBlocks = 0
    $first = ''
    $last = ''
    foreach ($item in $events) {
        $e = [string] $item
        $id = ''
        $m = [regex]::Match($e, '<EventID[^>]*>(\d+)</EventID>')
        if ($m.Success) { $id = $m.Groups[1].Value }
        $activity = ''
        $m = [regex]::Match($e, '<Correlation[^>]*ActivityID=[''"]\{?([0-9A-Fa-f-]+)\}?[''"]')
        if ($m.Success) { $activity = $m.Groups[1].Value.ToLower() }
        $time = ''
        $m = [regex]::Match($e, '<TimeCreated SystemTime=[''"]([^''"]+)[''"]')
        if ($m.Success) { $time = $m.Groups[1].Value }
        if ($id -eq '3089') {
            $publisher = Get-XmlData -Event $e -Names @('PublisherName')
            if (($activity -ne '') -and ($publisher -ne '') -and -not $publishers.ContainsKey($activity)) { $publishers[$activity] = $publisher }
            continue
        }
        if ($id -ne '3077') { continue }
        $blocks = $blocks + 1
        if ($time -ne '') {
            if (($first -eq '') -or ($time -lt $first)) { $first = $time }
            if (($last -eq '') -or ($time -gt $last)) { $last = $time }
        }
        $file = Get-XmlData -Event $e -Names @('File Name', 'FileNameBuffer', 'FileName')
        $key = (Get-Leaf -Path $file).ToLower()
        if ($key -eq '') { $key = '(geen bestandsnaam)' }
        $policyName = Get-XmlData -Event $e -Names @('PolicyName', 'PolicyNameBuffer')
        $roleName = Get-Role -Name $policyName
        if ($roleName -eq 'deny') { $denyBlocks = $denyBlocks + 1 }
        if ($roleName -eq 'allow') { $allowBlocks = $allowBlocks + 1 }
        if (-not $groups.ContainsKey($key)) {
            $groups[$key] = @{ Count = 0; File = $file; Process = (Get-Leaf -Path (Get-XmlData -Event $e -Names @('Process Name'))); Level = (Get-XmlData -Event $e -Names @('Validated Signing Level')); Policy = $policyName; Activity = $activity }
        }
        $groups[$key]['Count'] = 1 + [int] $groups[$key]['Count']
    }
    Add-Line ('VENSTER 3077 vanaf ' + (Format-Time $since) + ': ' + $blocks + ' blokkades van ' + $groups.Count + ' bestanden (' + $events.Count + ' gebeurtenissen gelezen, nieuwste eerst; deny ' + $denyBlocks + ', allow ' + $allowBlocks + ')')
    # Bij veel bestanden (een gehandhaafde toegestane lijst) past niet elk bestand in de uitvoer: eerst per uitgever (uit 3089) en per map wat geblokkeerd werd, dan de bestanden zelf.
    $publisherCount = 0
    $folderCount = 0
    if ($groups.Count -gt 8) {
        $byPublisher = @{}
        $byFolder = @{}
        foreach ($key in @($groups.Keys)) {
            $g = $groups[$key]
            $publisher = '-'
            if (($g['Activity'] -ne '') -and $publishers.ContainsKey($g['Activity'])) { $publisher = [string] $publishers[$g['Activity']] }
            Add-Aggregate -Table $byPublisher -Key $publisher -Count ([int] $g['Count']) -Example $key
            $folder = '(hoofdmap)'
            $fm = [regex]::Match([string] $g['File'], '^(?:\\Device\\HarddiskVolume[0-9]+|[A-Za-z]:)?((?:\\[^\\]+){1,2})\\')
            if ($fm.Success) { $folder = $fm.Groups[1].Value }
            Add-Aggregate -Table $byFolder -Key $folder -Count ([int] $g['Count']) -Example $key
        }
        $publisherCount = $byPublisher.Count
        $folderCount = $byFolder.Count
        $shownPublishers = 0
        foreach ($key in @($byPublisher.Keys | Sort-Object { - [int] $byPublisher[$_]['Files'] }, { $_ })) {
            if ($shownPublishers -ge 5) { break }
            $shownPublishers = $shownPublishers + 1
            $row = $byPublisher[$key]
            Add-Line ('UITGEVER ' + $key + ' | ' + $row['Files'] + ' bestanden, ' + $row['Blocks'] + 'x | bijv. ' + (@($row['Examples']) -join ', ')) 170
        }
        if ($byPublisher.Count -gt $shownPublishers) { Add-Line ('UITGEVER nog ' + ($byPublisher.Count - $shownPublishers) + ' uitgevers niet getoond') }
        $shownFolders = 0
        foreach ($key in @($byFolder.Keys | Sort-Object { - [int] $byFolder[$_]['Files'] }, { $_ })) {
            if ($shownFolders -ge 5) { break }
            $shownFolders = $shownFolders + 1
            $row = $byFolder[$key]
            Add-Line ('MAP ' + $key + ' | ' + $row['Files'] + ' bestanden, ' + $row['Blocks'] + 'x | bijv. ' + (@($row['Examples']) -join ', ')) 150
        }
        if ($byFolder.Count -gt $shownFolders) { Add-Line ('MAP nog ' + ($byFolder.Count - $shownFolders) + ' mappen niet getoond') }
    }
    $shown = 0
    foreach ($key in @($groups.Keys | Sort-Object { - [int] $groups[$_]['Count'] }, { $_ })) {
        if ($shown -ge 22) { break }
        $shown = $shown + 1
        $g = $groups[$key]
        $publisher = '-'
        if (($g['Activity'] -ne '') -and $publishers.ContainsKey($g['Activity'])) { $publisher = [string] $publishers[$g['Activity']] }
        $level = [string] $g['Level']
        if ($level -eq '') { $level = '-' }
        $policy = [string] $g['Policy']
        if ($policy -eq '') { $policy = '-' }
        Add-Line ('BLOK ' + $g['Count'] + 'x ' + $key + ' | pad ' + [string] $g['File'] + ' | proces ' + [string] $g['Process'] + ' | uitgever ' + $publisher + ' | niveau ' + $level + ' | beleid ' + $policy) 200
    }
    if ($groups.Count -gt $shown) { Add-Line ('BLOK nog ' + ($groups.Count - $shown) + ' bestanden niet getoond') }
    $capped = 'false'
    if ($events.Count -ge $max) { $capped = 'true' }
    return (',"blocks":' + $blocks + ',"distinct":' + $groups.Count + ',"read":' + $events.Count + ',"denyBlocks":' + $denyBlocks + ',"allowBlocks":' + $allowBlocks + ',"publishers":' + $publisherCount + ',"folders":' + $folderCount + ',"capped":"' + $capped + '","first":"' + (ConvertTo-Token $first 30) + '","last":"' + (ConvertTo-Token $last 30) + '"')
}

# Een code uit Taakplanner (ResultCode of ErrorCode: een decimaal getal, een HRESULT als getal zonder teken): alleen cijfers en een min, hoogstens 12 tekens; een streepje als er geen is.
function Get-HistoryCode {
    param([AllowNull()][string] $Text)
    $t = [regex]::Replace([string] $Text, '[^0-9-]', '')
    if ($t.Length -gt 12) { $t = $t.Substring(0, 12) }
    if ($t -eq '') { return '-' }
    return $t
}

function Invoke-HistoryPart {
    $read = Get-Data -Name 'History' -Arguments @(@($taskName, $restartName), 60)
    if (-not $read.Ok) {
        Add-Line ('GESCHIEDENIS niet gelezen (' + $read.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"enabled":"unknown","events":0'
    }
    $enabled = 'false'
    if ((Get-Scalar $read.Value 'Enabled') -eq 'True') { $enabled = 'true' }
    $events = @(Get-List $read.Value 'Events')
    $rows = @()
    $started = ''
    $actions = 0
    $done = 0
    $failed = 0
    $ciExits = @()
    $rebootExit = ''
    foreach ($item in $events) {
        $e = [string] $item
        $id = ''
        $m = [regex]::Match($e, '<EventID[^>]*>(\d+)</EventID>')
        if ($m.Success) { $id = $m.Groups[1].Value }
        $time = ''
        $m = [regex]::Match($e, '<TimeCreated SystemTime=[''"](\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})')
        if ($m.Success) { $time = $m.Groups[1].Value + 'T' + $m.Groups[2].Value + 'Z' }
        $action = Get-Leaf -Path (Get-XmlData -Event $e -Names @('ActionName'))
        if ($action -eq '') { $action = '-' }
        $taskLeaf = Get-Leaf -Path (Get-XmlData -Event $e -Names @('TaskName'))
        $taskLabel = '-'
        if ($taskLeaf -eq $taskName) { $taskLabel = 'herstel' }
        if ($taskLeaf -eq $restartName) { $taskLabel = 'herstart' }
        $result = Get-HistoryCode -Text (Get-XmlData -Event $e -Names @('ResultCode'))
        $errorCode = Get-HistoryCode -Text (Get-XmlData -Event $e -Names @('ErrorCode'))
        if ((($id -eq '100') -or ($id -eq '129') -or ($id -eq '200')) -and ($started -eq '')) { $started = $time }
        if ($id -eq '200') { $actions = $actions + 1 }
        if ($id -eq '201') {
            $done = $done + 1
            if ($action -like 'citool*') { $ciExits = $ciExits + @($result) }
            if ($action -like 'shutd*') { $rebootExit = $result }
        }
        if (($id -eq '101') -or ($id -eq '202') -or ($id -eq '203')) { $failed = $failed + 1 }
        $rows = $rows + @('GEBEURTENIS ' + $(if ($time -ne '') { $time } else { 'onbekend' }) + ' id=' + $id + ' actie=' + $action + ' code=' + $result + ' fout=' + $errorCode + ' taak=' + $taskLabel)
    }
    Add-Line ('GESCHIEDENIS van Taakplanner ' + $(if ($enabled -eq 'true') { 'aan' } else { 'UIT (er is niets vastgelegd)' }) + '; ' + $events.Count + ' gebeurtenissen van de taken ' + $taskName + ' en ' + $restartName + '; acties gestart ' + $actions + ', klaar ' + $done + ', mislukt ' + $failed)
    $shown = 0
    foreach ($row in $rows) {
        if ($shown -ge 24) { break }
        $shown = $shown + 1
        Add-Line $row 140
    }
    if ($rows.Count -gt $shown) { Add-Line ('GESCHIEDENIS nog ' + ($rows.Count - $shown) + ' gebeurtenissen niet getoond') }
    return (',"enabled":"' + $enabled + '","events":' + $events.Count + ',"started":"' + (ConvertTo-Token $started 30) + '","actions":' + $actions + ',"done":' + $done + ',"failed":' + $failed + ',"ciExits":"' + (ConvertTo-Token ($ciExits -join ':') 60) + '","rebootExit":"' + (ConvertTo-Token $rebootExit 14) + '"')
}

function Invoke-KnobPart {
    $path = $root.TrimEnd('\') + '\knob.log'
    $read = Get-Data -Name 'KnobLog' -Arguments @($path, 45)
    if (-not $read.Ok) {
        Add-Line ('KNOB knob.log niet gelezen (' + $read.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"exists":"unknown","lines":0'
    }
    if ((Get-Scalar $read.Value 'Exists') -ne 'True') {
        Add-Line 'KNOB knob.log bestaat niet: de waarnemer heeft niets geschreven'
        return ',"exists":"false","lines":0'
    }
    $lines = @(Get-List $read.Value 'Lines')
    foreach ($line in $lines) { Add-Line ('KNOB ' + [string] $line) 170 }
    return (',"exists":"true","lines":' + $lines.Count)
}

function Invoke-HelperPart {
    $helperPath = 'C:\RISE\bin\RiseLaunchHelper.exe'
    if (Test-Path variable:RiseVariantHelperPath) { $helperPath = [string] $RiseVariantHelperPath }
    $read = Get-Data -Name 'HelperFile' -Arguments @($helperPath)
    if (-not $read.Ok) {
        Add-Line ('HELPER RiseLaunchHelper.exe niet gelezen (' + $read.Error + ')')
        $script:stats['ok'] = 'false'
        return ',"exists":"unknown","size":0,"sha256":""'
    }
    if ((Get-Scalar $read.Value 'Exists') -ne 'True') {
        Add-Line 'HELPER RiseLaunchHelper.exe bestaat niet op deze VM (de stap launchhelper van de bouw van het image heeft hem niet gemaakt)'
        return ',"exists":"false","size":0,"sha256":""'
    }
    $size = Get-Scalar $read.Value 'Size'
    if (-not [regex]::IsMatch($size, '^[0-9]{1,12}$')) { $size = '0' }
    $hash = Get-Data -Name 'Sha256' -Arguments @($helperPath)
    $sha = ''
    if ($hash.Ok) { $sha = [string] $hash.Value }
    if (-not [regex]::IsMatch($sha, '^[0-9a-f]{64}$')) { $sha = '' }
    Add-Line ('HELPER RiseLaunchHelper.exe aanwezig, ' + $size + ' bytes, sha256 ' + $(if ($sha) { $sha } else { 'niet te berekenen' }))
    return (',"exists":"true","size":' + $size + ',"sha256":"' + $sha + '"')
}

$tail = ''
$known = $true
if ($part -eq 'state') { $tail = Invoke-StatePart }
elseif ($part -eq 'activate') { $tail = Invoke-ActivatePart }
elseif ($part -eq 'task') { $tail = Invoke-TaskPart }
elseif ($part -eq 'remove') { $tail = Invoke-RemovePart }
elseif ($part -eq 'window') { $tail = Invoke-WindowPart }
elseif ($part -eq 'history') { $tail = Invoke-HistoryPart }
elseif ($part -eq 'knob') { $tail = Invoke-KnobPart }
elseif ($part -eq 'helper') { $tail = Invoke-HelperPart }
else { $known = $false }

Write-Output ('VARIANT-CONTROL begin ' + (ConvertTo-Token $part 20))
foreach ($line in $script:Lines) { Write-Output $line }
if ($script:Skipped -gt 0) { Write-Output ('(nog ' + $script:Skipped + ' regels niet getoond: de uitvoer is begrensd)') }
if (-not $known) {
    Write-Output ('RISE-VCONTROL {"ok":false,"part":"' + (ConvertTo-Token $part 20) + '","reason":"unknown-part"}')
}
else {
    Write-Output ('RISE-VCONTROL {"ok":' + $stats['ok'] + ',"part":"' + $part + '"' + $tail + '}')
}
