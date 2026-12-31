# Install-FirstBoot.ps1 - zet de taken 'RISE First Boot', 'RISE Boot Canary' en 'RISE Update Guard' klaar op de build-VM. Dit is de stap 'firstboot' na de
# pakketten (image/build/post-pack-steps.json). Windows PowerShell 5.1, alleen ASCII.
# Zonder -Apply is dit een plan: het toont de taken als XML en registreert niets.
# Met -Apply roept het C:\RISE\bin\Install-FirstBootTask.ps1, Install-BootCanaryTask.ps1 en Install-UpdateGuardTask.ps1 aan, elk met -Apply. De eerste taak draait
# first-boot.ps1 bij het opstarten van elke nieuwe VM; de build schrijft alleen bestanden en deze taken (besluit 13). De tweede taak bewijst bij elke opstart dat
# AppLocker een student weigert (state\enforcement.json). De derde houdt de updates van de host uit (bin\update-guard.ps1).
# -Root verlegt C:\RISE, -LibPath de modules; -Providers geeft een test door aan de scripts.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $LibPath = (Join-Path $Root 'bin\lib'),
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exitCode = 0
try {
    $taskScripts = @(
        @{ Name = 'Install-FirstBootTask.ps1'; Label = 'firstboot-task' },
        @{ Name = 'Install-BootCanaryTask.ps1'; Label = 'bootcanary-task' },
        @{ Name = 'Install-UpdateGuardTask.ps1'; Label = 'updateguard-task' }
    )
    foreach ($taskScriptInfo in $taskScripts) {
        $taskScript = Join-Path $Root ('bin\' + $taskScriptInfo.Name)
        if (-not (Test-Path -LiteralPath $taskScript -PathType Leaf)) { throw ('input-missing: ' + $taskScript + ' ontbreekt.') }
    }
    Write-Output ('Install-FirstBoot.ps1 (' + $(if ($Apply) { 'apply' } else { 'plan' }) + ')')
    foreach ($taskScriptInfo in $taskScripts) {
        $taskScript = Join-Path $Root ('bin\' + $taskScriptInfo.Name)
        $arguments = @{ LibPath = $LibPath }
        if ($Apply) { $arguments['Apply'] = $true }
        if ($null -ne $Providers) { $arguments['Providers'] = $Providers }
        $global:LASTEXITCODE = 0
        $output = @(& $taskScript @arguments)
        $code = [int] $global:LASTEXITCODE
        foreach ($line in $output) { Write-Output ([string] $line) }
        if ($code -ne 0) { throw ($taskScriptInfo.Label + ': ' + $taskScriptInfo.Name + ' gaf afsluitcode ' + $code + '.') }
    }
}
catch {
    $exitCode = 1
    $text = [regex]::Replace([string] $_.Exception.Message, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Output ('FOUT: ' + $text)
}
exit $exitCode
