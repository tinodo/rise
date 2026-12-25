# Install-SafetyNet.ps1 - plaatst het veiligheidsnet op de test-VM (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII). Alleen de pipeline van een run doet
# dit, alleen op de wegwerp test-VM van die run (image/build/SafetyNet.Lib.ps1, met dezelfde bewaking als de experimenten: Assert-ExperimentTarget). Het net is
# bedoeld voor een test-VM die na de eerste start zijn Azure VM-agent verliest: dan is hij niet meer te lezen met Run Command. De pipeline geeft het script
# twee voorvoegsels: $RiseSafetyNetMinutes (5 tot en met 30) en $RiseSafetyNetBody (de tekst van SafetyNet.ps1). Het script:
#   a. zet met auditpol de subcategorie 'Filtering Platform Connection' (op GUID, dus onafhankelijk van de taal) op failure, zodat Windows een geblokkeerde verbinding in
#      Security vastlegt (gebeurtenis 5157; het image zet dat zelf niet aan); wat de instelling was, staat in de resultaatregel, zodat de pipeline hem kan terugzetten als
#      het net niet nodig blijkt;
#   a2. zet de maximale grootte van het logboek Microsoft-Windows-CodeIntegrity/Operational op 64 MB (wevtutil sl /ms:67108864). Het logboek is standaard 1 MB groot en circulair: het loopt vol en dan
#      verdwijnen de oudste gebeurtenissen (het laden van de beleidsbestanden, de start van de Azure-agent). Het geldt alleen voor deze wegwerp test-VM; een image dat dit zelf instelt (gebakken in de
#      bouw) is een zaak van de payload. De gebeurtenissen die er al uit zijn, komen niet terug;
#   b. schrijft SafetyNet.ps1 naar C:\RISE\state\safetynet.ps1;
#   c. registreert de eenmalige taak RISE-TestSafetyNet (SYSTEM, TimeTrigger over N minuten, StartWhenAvailable, tijdslimiet 3 minuten) en de eenmalige taak
#      RISE-TestSafetyNet-Restore (4 minuten later, neemt alleen het besluit over als de eerste taak blijft hangen: een ongezonde agent herstelt, een gezonde niet).
#      De taken starten het script met de call-operator, niet met -File (zie New-TaskArgument).
# De laatste regel is RISE-SAFETYNET {"ok":true,"action":"install","minutes":N,"auditBefore":"...","audit":"set|already|failed|unreadable","ciLog":"set|unverified|failed"} of
# RISE-SAFETYNET {"ok":false,"reason":"..."}. Het script gebruikt alleen cmdlets en gewone operators (Constrained Language Mode). De subcategorie wordt op GUID gezocht en
# gezet, maar de tekst van de instelling die auditpol toont, is Engels: op een VM in een andere taal blijft de instelling ongemoeid. De tests zetten $RiseSafetyNetRoot,
# $RiseSafetyNetTaskName en $RiseSafetyNetProviders.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$minutes = 12
if (Test-Path variable:RiseSafetyNetMinutes) { $minutes = [int] $RiseSafetyNetMinutes }
$body = ''
if (Test-Path variable:RiseSafetyNetBody) { $body = [string] $RiseSafetyNetBody }
$root = 'C:\RISE\state'
if (Test-Path variable:RiseSafetyNetRoot) { $root = [string] $RiseSafetyNetRoot }
$mainName = 'RISE-TestSafetyNet'
if (Test-Path variable:RiseSafetyNetTaskName) { $mainName = [string] $RiseSafetyNetTaskName }
$restoreName = $mainName + '-Restore'
$override = @{}
if (Test-Path variable:RiseSafetyNetProviders) { $override = $RiseSafetyNetProviders }
$subcategory = 'Filtering Platform Connection'
# De subcategorie op GUID, niet op naam: de naam is per taal anders. Het is de GUID van 'Audit Filtering Platform Connection' (Learn, Advanced Security Audit Policy Settings).
$subcategoryGuid = '{0CCE9226-69AE-11D9-BED3-505054503030}'
$scriptPath = Join-Path $root 'safetynet.ps1'

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    $t = [regex]::Replace($message, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt 160) { $t = $t.Substring(0, 157) + '...' }
    return $t
}

# De argumenten van powershell.exe voor een taak: het script met de call-operator, niet met -File (onder een gehandhaafde beleidslaag geeft -File 'Cannot dot-source this command because it was
# defined in a different language mode', gemeten door core op 2026.12.5). Dezelfde vorm als New-RiseScriptCommandText in de payload (RiseVm.psm1): de afsluitcode van het script komt terug, een fout
# die het script niet zelf afvangt is afsluitcode 1 met een regel FOUT, en het script eindigt met een eigen exit (SafetyNet.ps1 doet dat). Het pad staat tussen enkele aanhalingstekens.
function New-TaskArgument {
    param([string] $ScriptPath, [string] $ScriptArguments)
    $handler = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
    $call = '& ''' + $ScriptPath.Replace('''', '''''') + ''' ' + $ScriptArguments
    return ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { ' + $call + '; exit $LASTEXITCODE } ' + $handler + '"')
}

# De standaardbronnen: alleen cmdlets en native opdrachten.
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['EnsureDirectory'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Force -Path $Path | Out-Null }
}
$script:Default['WriteScript'] = { param($Path, $Text) Set-Content -LiteralPath $Path -Value $Text -Encoding Ascii -ErrorAction Stop }
# De maximale grootte van een logboek zetten (wevtutil sl /ms:<bytes>) en teruglezen (wevtutil gl, de regel maxSize). wevtutil werkt in elke taalmodus.
$script:Default['CiLogSize'] = {
    param($Log, $Bytes)
    $exe = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    $null = @(& $exe sl $Log ('/ms:' + $Bytes) 2>&1)
    if ($LASTEXITCODE -ne 0) { throw ('wevtutil sl mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $max = ''
    foreach ($line in @(& $exe gl $Log 2>&1 | ForEach-Object { "$_" })) {
        $m = [regex]::Match([string] $line, '^\s*maxSize:\s*([0-9]+)')
        if ($m.Success) { $max = $m.Groups[1].Value }
    }
    $max
}
# De instelling van de subcategorie: de tekst van auditpol /get ... /r (Success, Failure, Success and Failure of No Auditing), of $null als die niet te lezen is. De rij
# wordt gevonden op de GUID (het vierde veld); de tekst van de instelling is Engels.
$script:Default['AuditGet'] = {
    $exe = Join-Path $env:SystemRoot 'System32\auditpol.exe'
    $lines = @(& $exe /get "/subcategory:$subcategoryGuid" /r 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('auditpol /get mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
    $text = $null
    foreach ($line in $lines) {
        $fields = @($line.Split(','))
        if (($fields.Count -ge 5) -and ([regex]::Replace(([string] $fields[3]).Trim(), '[{}]', '') -ieq [regex]::Replace($subcategoryGuid, '[{}]', ''))) { $text = ([string] $fields[4]).Trim() }
    }
    $text
}
$script:Default['AuditSet'] = {
    param($Success, $Failure)
    $exe = Join-Path $env:SystemRoot 'System32\auditpol.exe'
    $successText = 'disable'
    if ($Success) { $successText = 'enable' }
    $failureText = 'disable'
    if ($Failure) { $failureText = 'enable' }
    $null = @(& $exe /set "/subcategory:$subcategoryGuid" "/success:$successText" "/failure:$failureText" 2>&1)
    if ($LASTEXITCODE -ne 0) { throw ('auditpol /set mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
}
# Een eenmalige taak als SYSTEM die powershell.exe met het script start, op het gegeven tijdstip, met een tijdslimiet in minuten.
$script:Default['RegisterTask'] = {
    param($Name, $When, $Argument, $LimitMinutes)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $Argument
    $trigger = New-ScheduledTaskTrigger -Once -At $When
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes $LimitMinutes) -MultipleInstances IgnoreNew
    $null = Register-ScheduledTask -TaskName $Name -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop
}
$script:Default['TaskInfo'] = {
    param($Name)
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop } catch { $task = $null }
    if ($null -eq $task) { return @{ Found = $false } }
    $next = $null
    try { $next = (Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop).NextRunTime } catch { $next = $null }
    @{ Found = $true; State = "$($task.State)"; Next = $next }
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
        return @{ Ok = $false; Error = (Get-ErrorText -ErrorRecord $_) }
    }
}

function Write-Result {
    param([string] $Json)
    Write-Output ('RISE-SAFETYNET ' + $Json)
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToString('yyyy-MM-dd HH:mm:ss') + ' (lokale tijd van de VM)') }
    return 'onbekend'
}

Write-Output ('VEILIGHEIDSNET installeren: ' + $minutes + ' minuten')
if (($minutes -lt 5) -or ($minutes -gt 30)) {
    Write-Output 'Het aantal minuten moet 5 tot en met 30 zijn.'
    Write-Result '{"ok":false,"reason":"minutes-out-of-range"}'
    exit 0
}
if ([string]::IsNullOrEmpty($body) -or [regex]::IsMatch($body, '[^\x09\x0A\x0D\x20-\x7E]')) {
    Write-Output 'De tekst van het net ontbreekt of is niet ASCII.'
    Write-Result '{"ok":false,"reason":"body-invalid"}'
    exit 0
}

# a. De controle op mislukte verbindingen.
$auditBefore = 'onbekend'
$auditResult = 'unreadable'
$read = Get-Data -Name 'AuditGet'
if ($read.Ok -and ($null -ne $read.Value) -and (@('Success', 'Failure', 'Success and Failure', 'No Auditing') -contains [string] $read.Value)) {
    $auditBefore = [string] $read.Value
    $auditResult = 'already'
    if (($auditBefore -eq 'No Auditing') -or ($auditBefore -eq 'Success')) {
        $keepSuccess = ($auditBefore -eq 'Success')
        $set = Get-Data -Name 'AuditSet' -Arguments @($keepSuccess, $true)
        if ($set.Ok) { $auditResult = 'set' } else { $auditResult = 'failed'; Write-Output ('AUDIT zetten mislukte: ' + $set.Error) }
    }
    Write-Output ('AUDIT ' + $subcategory + ': voor ' + $auditBefore + '; resultaat ' + $auditResult)
}
else {
    $why = 'de tekst is niet te lezen (alleen Engelse tekst wordt herkend)'
    if (-not $read.Ok) { $why = [string] $read.Error }
    Write-Output ('AUDIT ' + $subcategory + ': niet te lezen, de instelling blijft ongemoeid (' + $why + ')')
}

# a2. Het logboek Code Integrity op 64 MB, zodat de gebeurtenissen van deze test blijven staan (zie de kop van dit script).
$ciLog = 'Microsoft-Windows-CodeIntegrity/Operational'
$ciBytes = 67108864
$ciResult = 'failed'
$sized = Get-Data -Name 'CiLogSize' -Arguments @($ciLog, $ciBytes)
if ($sized.Ok) {
    $ciResult = 'unverified'
    if ([string] $sized.Value -eq [string] $ciBytes) { $ciResult = 'set' }
    Write-Output ('CILOG ' + $ciLog + ': maximale grootte gezet op ' + $ciBytes + ' bytes (daarna gelezen: ' + [string] $sized.Value + '); resultaat ' + $ciResult)
}
else {
    Write-Output ('CILOG ' + $ciLog + ': de maximale grootte zetten mislukte (' + $sized.Error + ')')
}

# b. Het script van het net.
$null = Get-Data -Name 'EnsureDirectory' -Arguments @($root)
$wrote = Get-Data -Name 'WriteScript' -Arguments @($scriptPath, $body)
if (-not $wrote.Ok) {
    Write-Output ('SCRIPT ' + $scriptPath + ': schrijven mislukte (' + $wrote.Error + ')')
    Write-Result '{"ok":false,"reason":"script-write-failed"}'
    exit 0
}
Write-Output ('SCRIPT ' + $scriptPath + ': geschreven (' + $body.Length + ' tekens)')

# c. De twee eenmalige taken.
$now = Get-Data -Name 'Now'
$base = Get-Date
if ($now.Ok -and ($now.Value -is [datetime])) { $base = $now.Value }
$when = $base.AddMinutes($minutes)
$whenRestore = $base.AddMinutes($minutes + 4)
$main = Get-Data -Name 'RegisterTask' -Arguments @($mainName, $when, (New-TaskArgument -ScriptPath $scriptPath -ScriptArguments ('-Minutes ' + $minutes)), 3)
if (-not $main.Ok) {
    Write-Output ('TAAK ' + $mainName + ': registreren mislukte (' + $main.Error + ')')
    Write-Result '{"ok":false,"reason":"task-register-failed"}'
    exit 0
}
$restore = Get-Data -Name 'RegisterTask' -Arguments @($restoreName, $whenRestore, (New-TaskArgument -ScriptPath $scriptPath -ScriptArguments '-RestoreOnly'), 3)
$mainInfo = Get-Data -Name 'TaskInfo' -Arguments @($mainName)
$nextText = 'onbekend'
if ($mainInfo.Ok -and $mainInfo.Value.Found) { $nextText = Format-Time $mainInfo.Value.Next }
Write-Output ('TAAK ' + $mainName + ': geregistreerd; gaat af om ' + $nextText)
$restoreOk = $restore.Ok
if ($restoreOk) { Write-Output ('TAAK ' + $restoreName + ': geregistreerd; gaat af om ' + (Format-Time $whenRestore)) }
else { Write-Output ('TAAK ' + $restoreName + ': registreren mislukte (' + $restore.Error + '); zonder die taak neemt alleen de eerste taak het besluit') }
$restoreWord = 'true'
if (-not $restoreOk) { $restoreWord = 'false' }
Write-Result ('{"ok":true,"action":"install","minutes":' + $minutes + ',"auditBefore":"' + $auditBefore + '","audit":"' + $auditResult + '","ciLog":"' + $ciResult + '","restoreTask":' + $restoreWord + '}')
exit 0
