# Start-FirstBootTask.ps1 - experiment op de test-VM (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII): start de taak RISE First Boot
# met Start-ScheduledTask, om te zien of de taak zelf werkt als de trigger niet start. Dit WIJZIGT de VM: first-boot.ps1 draait dan echt, met
# -Apply. De pipeline gebruikt het script alleen in mode test, alleen na een mislukte eerste start (experiment C: waarvan state\first-boot.json ontbreekt;
# experiment D: ook als de staat wel bestaat) en alleen op de test-VM van de run; die VM wordt daarna verwijderd. Het script gebruikt alleen cmdlets en gewone operators (Constrained
# Language Mode), valt terug op schtasks.exe en meldt kort wat er gebeurde, zonder ID's. De laatste regel is
# RISE-EXPERIMENT {"ok":true,"started":true} of RISE-EXPERIMENT {"ok":false,"reason":"task-missing"} of ...{"reason":"start-failed"}.
# Met $RiseTaskStopFirst = $true (experiment D, de overlay van de payload) stopt het script eerst een uitvoering die nog loopt: een taak die al draait
# start niet nog eens, en dan zou de oude uitvoering met de oude scripts doorlopen en lijken te bewijzen wat de nieuwe scripts doen.
$ErrorActionPreference = 'Continue'
$name = 'RISE First Boot'
if (Test-Path variable:RiseTaskName) { $name = [string] $RiseTaskName }
$stopFirst = $false
if (Test-Path variable:RiseTaskStopFirst) { $stopFirst = [bool] $RiseTaskStopFirst }

function Get-TaskStateText {
    param([string] $TaskName)
    $found = $false
    $state = ''
    $result = ''
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop | Select-Object -First 1 } catch { $task = $null }
    if ($null -ne $task) {
        $found = $true
        $state = [string] $task.State
        try { $result = '0x{0:X8}' -f ([int64] (($task | Get-ScheduledTaskInfo -ErrorAction Stop).LastTaskResult)) } catch { $result = 'onbekend' }
    }
    else {
        $rows = @(& schtasks.exe /query /tn $TaskName /v /fo csv 2>&1 | ForEach-Object { "$_" } | ConvertFrom-Csv)
        if ($LASTEXITCODE -eq 0 -and $rows.Count -gt 0) {
            $found = $true
            $state = [string] $rows[0].Status
            $result = [string] $rows[0].'Last Result'
        }
    }
    return @{ Found = $found; State = $state; Result = $result }
}

$final = ''
$before = Get-TaskStateText -TaskName $name
if (-not $before.Found) {
    Write-Output ('TAAK ' + $name + ': NIET GEVONDEN, dus niet te starten')
    $final = 'RISE-EXPERIMENT {"ok":false,"reason":"task-missing"}'
}
else {
    Write-Output ('TAAK ' + $name + ' voor het starten: staat ' + $before.State + '; laatste resultaat ' + $before.Result)
    if ($stopFirst -and $before.State -eq 'Running') {
        $stopped = $false
        try { Stop-ScheduledTask -TaskName $name -ErrorAction Stop; $stopped = $true } catch { $stopped = $false }
        if (-not $stopped) {
            $null = @(& schtasks.exe /end /tn $name 2>&1)
            if ($LASTEXITCODE -eq 0) { $stopped = $true }
        }
        Start-Sleep -Seconds 3
        $middle = Get-TaskStateText -TaskName $name
        Write-Output ('TAAK draaide nog (de oude uitvoering): stoppen ' + $(if ($stopped) { 'gelukt' } else { 'MISLUKT' }) + '; staat nu ' + $middle.State)
    }
    $started = $false
    $problem = ''
    try { Start-ScheduledTask -TaskName $name -ErrorAction Stop; $started = $true; Write-Output 'Start-ScheduledTask: gelukt' }
    catch { $problem = [string] $_.Exception.Message }
    if (-not $started) {
        $out = @(& schtasks.exe /run /tn $name 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0) { $started = $true; Write-Output 'schtasks.exe /run: gelukt (Start-ScheduledTask lukte niet)' }
        else { $problem = $problem + ' | schtasks.exe: ' + ($out -join ' ') }
    }
    if ($started) {
        Start-Sleep -Seconds 5
        $after = Get-TaskStateText -TaskName $name
        Write-Output ('TAAK 5 seconden na het starten: staat ' + $after.State + '; laatste resultaat ' + $after.Result)
        $final = 'RISE-EXPERIMENT {"ok":true,"started":true}'
    }
    else {
        $text = [regex]::Replace($problem, '[^\x20-\x7E]', '?')
        if ($text.Length -gt 300) { $text = $text.Substring(0, 297) + '...' }
        Write-Output ('Het starten van de taak mislukte: ' + $text)
        $final = 'RISE-EXPERIMENT {"ok":false,"reason":"start-failed"}'
    }
}
Write-Output $final
