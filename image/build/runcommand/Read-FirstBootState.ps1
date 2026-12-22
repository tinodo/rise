# Draait met Run Command op de test-VM als hulp bij een mislukte eerste start (SYSTEM, Windows PowerShell 5.1, alleen ASCII).
# Het script leest alleen en gebruikt alleen cmdlets, geen .NET-typen. Zo werkt het ook in Constrained Language Mode,
# waarin een script dat Run Command meegeeft valt zodra applicatiecontrole gehandhaafd wordt.
$file = 'C:\RISE\state\first-boot.json'
if (Test-Path variable:RiseStateFile) { $file = [string] $RiseStateFile }
if (-not (Test-Path -LiteralPath $file)) {
    Write-Output 'first-boot.json ontbreekt'
}
else {
    $state = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    Write-Output ('result=' + $state.result + ' failure=' + $state.failure + ' attempts=' + $state.attempts + ' pendingReboot=' + $state.pendingReboot)
    foreach ($step in @($state.steps)) {
        Write-Output ('stap ' + $step.name + '=' + $step.status + ' (' + $step.code + ') ' + $step.time)
    }
}
