# Install-UpdateGuardTask.ps1 - zet de taak 'RISE Update Guard' klaar (draait in de build, na Install-BootCanaryTask.ps1).
# De taak draait als SYSTEM update-guard.ps1 -Apply bij het opstarten, elk kwartier en zodra het opstarttype van Windows Update, de Update Orchestrator of
# Edge Update verandert: die diensten en de update-taken gaan weer op Disabled, want een host doet geen updates (New-RiseUpdateGuardTaskXml).
# Op de bouw-VM (state\build-vm.marker) en voor een geslaagde eerste start doet het script niets.
# Zonder -Apply is dit een plan: het script toont de taak als XML en registreert niets.
[CmdletBinding()]
param(
    [string] $TaskName = 'RISE Update Guard',
    [string] $ScriptPath = 'C:\RISE\bin\update-guard.ps1',
    [string] $LibPath,
    [switch] $Apply,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De standaardwaarde van -LibPath staat in het lichaam en niet in param() (README, 'Geen $PSScriptRoot in param()').
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop

$xml = New-RiseUpdateGuardTaskXml -ScriptPath $ScriptPath
if (-not $Apply) {
    Write-Output ('Plan (er wordt niets gewijzigd). Met -Apply registreert dit script de taak ''' + $TaskName + ''' met deze XML:')
    Write-Output $xml
    exit 0
}

$registrar = $null
if ($null -ne $Providers -and $Providers.ContainsKey('Register')) { $registrar = $Providers['Register'] }
try {
    if ($null -ne $registrar) {
        [void] (Register-RiseFirstBootTask -TaskName $TaskName -Xml $xml -Apply -Registrar $registrar)
    }
    else {
        [void] (Register-RiseFirstBootTask -TaskName $TaskName -Xml $xml -Apply)
    }
    Write-Output ('Taak ''' + $TaskName + ''' is geregistreerd.')
    exit 0
}
catch {
    Write-Output ('Taak niet geregistreerd: ' + (ConvertTo-RiseAscii -Text $_.Exception.Message -MaxLength 200))
    exit 1
}
