# Disarm-SafetyNet.ps1 - haalt het veiligheidsnet weg (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII). De pipeline doet dit zodra de eerste start van
# de test-VM klaar is: dan is het net niet nodig, en een net dat later afgaat, zou de firewall van een VM veranderen die nog wordt getest. Alleen op de wegwerp
# test-VM van een run (image/build/SafetyNet.Lib.ps1). Het script:
#   - meldt fired=true als het net al afging of nu draait: safetynet.txt bestaat of de taak RISE-TestSafetyNet staat op Running. Dan verandert het niets meer, want
#     het bestand is wat de pipeline wil lezen;
#   - anders haalt het de taken RISE-TestSafetyNet en RISE-TestSafetyNet-Restore weg, verwijdert safetynet.ps1 en zet de controle op mislukte verbindingen
#     terug naar wat hij was ($RiseSafetyNetAuditBefore: Success, Failure, Success and Failure of No Auditing; de pipeline kreeg de waarde van Install-SafetyNet.ps1),
#     tenzij de pipeline $RiseSafetyNetKeepAudit op 'true' zet: dan blijft de controle aan (de VM wordt toch verwijderd) en leest de pipeline er na de aanvalstest
#     de geblokkeerde verbindingen van de eindstand uit (Read-EndState.ps1).
# De laatste regel is RISE-SAFETYNET {"ok":true,"action":"disarm","fired":false,"removed":2,"audit":"restored|unchanged|kept|failed|skipped"}. Het script gebruikt alleen
# cmdlets en gewone operators (Constrained Language Mode). De tests zetten $RiseSafetyNetRoot, $RiseSafetyNetTaskName en $RiseSafetyNetProviders.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$auditBefore = ''
if (Test-Path variable:RiseSafetyNetAuditBefore) { $auditBefore = [string] $RiseSafetyNetAuditBefore }
$keepAudit = $false
if (Test-Path variable:RiseSafetyNetKeepAudit) { $keepAudit = (([string] $RiseSafetyNetKeepAudit) -eq 'true') }
$root = 'C:\RISE\state'
if (Test-Path variable:RiseSafetyNetRoot) { $root = [string] $RiseSafetyNetRoot }
$mainName = 'RISE-TestSafetyNet'
if (Test-Path variable:RiseSafetyNetTaskName) { $mainName = [string] $RiseSafetyNetTaskName }
$restoreName = $mainName + '-Restore'
$override = @{}
if (Test-Path variable:RiseSafetyNetProviders) { $override = $RiseSafetyNetProviders }
$subcategory = 'Filtering Platform Connection'
# De subcategorie op GUID, niet op naam (zie Install-SafetyNet.ps1).
$subcategoryGuid = '{0CCE9226-69AE-11D9-BED3-505054503030}'
$outFile = Join-Path $root 'safetynet.txt'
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

$script:Default = @{}
$script:Default['PathExists'] = { param($Path) [bool] (Test-Path -LiteralPath $Path) }
$script:Default['TaskState'] = {
    param($Name)
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop }
    catch {
        # Een module die niet laadt (Constrained Language Mode) is niet 'de taak bestaat niet': dan gaat de fout door naar de terugval met schtasks.exe.
        if ("$($_.Exception.Message)" -match 'could not be loaded|is not recognized|command was found in the module') { throw }
        $task = $null
    }
    if ($null -eq $task) { return 'ontbreekt' }
    "$($task.State)"
}
$script:Default['RemoveTask'] = { param($Name) Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction Stop }
# De terugvallen met schtasks.exe, voor een sessie waarin de module ScheduledTasks niet laadt. De status staat in het derde veld van de CSV-regel (Ready, Running of Disabled).
$script:Default['TaskStateSchtasks'] = {
    param($Name)
    $exe = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $lines = @(& $exe /Query /TN $Name /FO CSV /NH 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { return 'ontbreekt' }
    $fields = @(([string] $lines[0]).Split(','))
    if ($fields.Count -lt 3) { return 'onbekend' }
    ([string] $fields[2]).Trim().Trim('"')
}
$script:Default['RemoveTaskSchtasks'] = {
    param($Name)
    $exe = Join-Path $env:SystemRoot 'System32\schtasks.exe'
    $null = @(& $exe /Delete /TN $Name /F 2>&1)
    if ($LASTEXITCODE -ne 0) { throw ('schtasks /Delete mislukte (afsluitcode ' + $LASTEXITCODE + ')') }
}
$script:Default['RemoveFile'] = { param($Path) Remove-Item -LiteralPath $Path -Force -ErrorAction Stop }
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

Write-Output 'VEILIGHEIDSNET weghalen'
# De staat van een taak: met de cmdlet, en als die niet laadt met schtasks.exe.
function Get-TaskState {
    param([string] $Name)
    $s = Get-Data -Name 'TaskState' -Arguments @($Name)
    if (-not $s.Ok) { $s = Get-Data -Name 'TaskStateSchtasks' -Arguments @($Name) }
    return $s
}
$fileExists = Get-Data -Name 'PathExists' -Arguments @($outFile)
$mainState = Get-TaskState -Name $mainName
$fired = $false
if ($fileExists.Ok -and $fileExists.Value) { $fired = $true; Write-Output 'safetynet.txt bestaat: het net ging al af' }
if ($mainState.Ok -and ([string] $mainState.Value -eq 'Running')) { $fired = $true; Write-Output ('de taak ' + $mainName + ' draait nu: het net gaat nu af') }
if ($fired) {
    Write-Output 'Er wordt niets weggehaald: het bestand is wat de pipeline wil lezen.'
    Write-Output 'RISE-SAFETYNET {"ok":true,"action":"disarm","fired":true,"removed":0,"audit":"skipped"}'
    exit 0
}

$removed = 0
$failed = 0
foreach ($name in $mainName, $restoreName) {
    $state = Get-TaskState -Name $name
    if ($state.Ok -and ([string] $state.Value -eq 'ontbreekt')) { Write-Output ('TAAK ' + $name + ': bestond niet'); continue }
    $gone = Get-Data -Name 'RemoveTask' -Arguments @($name)
    if (-not $gone.Ok) { $gone = Get-Data -Name 'RemoveTaskSchtasks' -Arguments @($name) }
    if ($gone.Ok) { $removed = $removed + 1; Write-Output ('TAAK ' + $name + ': verwijderd') }
    else { $failed = $failed + 1; Write-Output ('TAAK ' + $name + ': niet te verwijderen (' + $gone.Error + ')') }
}
$scriptFile = Get-Data -Name 'PathExists' -Arguments @($scriptPath)
if ($scriptFile.Ok -and $scriptFile.Value) {
    $deleted = Get-Data -Name 'RemoveFile' -Arguments @($scriptPath)
    if ($deleted.Ok) { Write-Output 'SCRIPT safetynet.ps1: verwijderd' } else { Write-Output ('SCRIPT safetynet.ps1: niet te verwijderen (' + $deleted.Error + ')') }
}

# De controle op mislukte verbindingen terug naar wat hij was. Alleen als de installatie hem veranderde: bij No Auditing of Success. Met $RiseSafetyNetKeepAudit blijft hij aan.
$audit = 'unchanged'
if ($keepAudit) {
    $audit = 'kept'
    Write-Output ('AUDIT ' + $subcategory + ': blijft aan tot de VM wordt verwijderd (de pipeline leest er na de aanvalstest de eindstand uit)')
}
elseif (($auditBefore -eq 'No Auditing') -or ($auditBefore -eq 'Success')) {
    $keepSuccess = ($auditBefore -eq 'Success')
    $reset = Get-Data -Name 'AuditSet' -Arguments @($keepSuccess, $false)
    if ($reset.Ok) { $audit = 'restored'; Write-Output ('AUDIT ' + $subcategory + ': teruggezet naar ' + $auditBefore) }
    else { $audit = 'failed'; Write-Output ('AUDIT ' + $subcategory + ': terugzetten mislukte (' + $reset.Error + ')') }
}
elseif ($auditBefore -eq '') { $audit = 'skipped' }
$okWord = 'true'
if ($failed -gt 0) { $okWord = 'false' }
Write-Output ('RISE-SAFETYNET {"ok":' + $okWord + ',"action":"disarm","fired":false,"removed":' + $removed + ',"audit":"' + $audit + '"}')
exit 0
