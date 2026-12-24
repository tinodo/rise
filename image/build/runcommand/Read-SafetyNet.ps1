# Read-SafetyNet.ps1 - leest safetynet.txt van het veiligheidsnet (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII), een stuk per aanroep: Run Command geeft
# hoogstens de laatste 4096 bytes terug, dus de pipeline (image/build/SafetyNet.Lib.ps1) leest het bestand in stukken van hoogstens ongeveer 3000 tekens.
# Voorvoegsels: $RiseSafetyNetSkip (het aantal regels dat al gelezen is, standaard 0) en $RiseSafetyNetBudget (standaard 3000 tekens). Het script leest alleen.
# Bestaat het bestand niet, dan toont het (bij het eerste stuk) de staat van de taken RISE-TestSafetyNet en RISE-TestSafetyNet-Restore, zodat te zien is waarom
# het net niet afging. De laatste regel is
# RISE-SAFETYNET {"ok":true,"action":"read","exists":true,"complete":true,"total":N,"next":M,"age":S}
# met complete waar als de laatste regel van het bestand met EINDE begint, next het aantal regels dat nu gelezen is (is next gelijk aan total, dan is alles
# gelezen) en age het aantal seconden sinds het bestand is bijgewerkt. Het script gebruikt alleen cmdlets en gewone operators (Constrained Language Mode).
# De tests zetten $RiseSafetyNetRoot, $RiseSafetyNetTaskName en $RiseSafetyNetProviders.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$skip = 0
if (Test-Path variable:RiseSafetyNetSkip) { $skip = [int] $RiseSafetyNetSkip }
$budget = 3000
if (Test-Path variable:RiseSafetyNetBudget) { $budget = [int] $RiseSafetyNetBudget }
$root = 'C:\RISE\state'
if (Test-Path variable:RiseSafetyNetRoot) { $root = [string] $RiseSafetyNetRoot }
$mainName = 'RISE-TestSafetyNet'
if (Test-Path variable:RiseSafetyNetTaskName) { $mainName = [string] $RiseSafetyNetTaskName }
$restoreName = $mainName + '-Restore'
$override = @{}
if (Test-Path variable:RiseSafetyNetProviders) { $override = $RiseSafetyNetProviders }
$outFile = Join-Path $root 'safetynet.txt'

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    $t = [regex]::Replace($message, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt 160) { $t = $t.Substring(0, 157) + '...' }
    return $t
}

function ConvertTo-Ascii {
    param([AllowNull()][string] $Text, [int] $Max = 200)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
}

$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['File'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false } }
    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    @{ Exists = $true; Time = $item.LastWriteTime; Lines = @(Get-Content -LiteralPath $Path -ErrorAction Stop) }
}
$script:Default['Task'] = {
    param($Name)
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop }
    catch {
        # Een module die niet laadt (Constrained Language Mode) is niet 'de taak bestaat niet': dan is de staat niet te lezen.
        if ("$($_.Exception.Message)" -match 'could not be loaded|is not recognized|command was found in the module') { throw }
        $task = $null
    }
    if ($null -eq $task) { return @{ Found = $false } }
    $last = $null
    $next = $null
    $result = ''
    try {
        $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop
        $last = $info.LastRunTime
        $next = $info.NextRunTime
        $result = '0x{0:X8}' -f ([int64] $info.LastTaskResult)
    }
    catch { $result = 'onbekend' }
    @{ Found = $true; State = "$($task.State)"; Last = $last; Next = $next; Result = $result }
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

$file = Get-Data -Name 'File' -Arguments @($outFile)
if (-not $file.Ok) {
    Write-Output ('safetynet.txt is niet te lezen: ' + $file.Error)
    Write-Output 'RISE-SAFETYNET {"ok":false,"action":"read","reason":"unreadable"}'
    exit 0
}
if (-not $file.Value.Exists) {
    if ($skip -eq 0) {
        foreach ($name in $mainName, $restoreName) {
            $task = Get-Data -Name 'Task' -Arguments @($name)
            if (-not $task.Ok) { Write-Output ('TAAK ' + $name + ': niet te lezen (' + $task.Error + ')'); continue }
            if (-not $task.Value.Found) { Write-Output ('TAAK ' + $name + ': bestaat niet (het net is weggehaald of nooit geplaatst)'); continue }
            $t = $task.Value
            Write-Output ('TAAK ' + $name + ': staat ' + $t.State + '; laatste uitvoering ' + (Format-Time $t.Last) + '; laatste resultaat ' + $t.Result + '; volgende uitvoering ' + (Format-Time $t.Next))
        }
    }
    Write-Output 'RISE-SAFETYNET {"ok":true,"action":"read","exists":false}'
    exit 0
}

$lines = @($file.Value.Lines)
$total = $lines.Count
$complete = $false
if ($total -gt 0) { $complete = ([string] $lines[$total - 1]).StartsWith('EINDE') }
$nowRead = Get-Data -Name 'Now'
$age = 0
if ($nowRead.Ok -and ($nowRead.Value -is [datetime]) -and ($file.Value.Time -is [datetime])) {
    $age = [int] ($nowRead.Value - $file.Value.Time).TotalSeconds
    if ($age -lt 0) { $age = 0 }
}
$used = 0
$index = $skip
while ($index -lt $total) {
    $text = ConvertTo-Ascii -Text ([string] $lines[$index])
    if ((($used + $text.Length + 2) -gt $budget) -and ($index -gt $skip)) { break }
    Write-Output $text
    $used = $used + $text.Length + 2
    $index = $index + 1
}
$completeWord = 'false'
if ($complete) { $completeWord = 'true' }
Write-Output ('RISE-SAFETYNET {"ok":true,"action":"read","exists":true,"complete":' + $completeWord + ',"total":' + $total + ',"next":' + $index + ',"age":' + $age + '}')
exit 0
