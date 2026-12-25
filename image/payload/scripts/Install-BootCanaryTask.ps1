# Install-BootCanaryTask.ps1 - zet de taak 'RISE Boot Canary' klaar (draait in de build, na Install-FirstBootTask.ps1).
# De taak draait bij elke opstart (45 seconden vertraagd) als SYSTEM acceptance.ps1 -Apply -Canary -RecordState -Ladder -Phase boot: een tijdelijke standaardgebruiker start een programma dat AppLocker weigert, en
# het resultaat voor deze opstart staat in state\enforcement.json (de probe-check enforcementProven). Blijft de blokkade uit, dan draait de herstelladder (de taak PolicyConverter, de service herstarten, gpupdate).
# Anders dan de taak 'RISE First Boot' zet deze taak zichzelf nooit uit: elke opstart van een VM moet opnieuw bewijzen dat AppLocker handhaaft. Op de bouw-VM (state\build-vm.marker) en voor een geslaagde eerste start
# doet het script niets en schrijft het niets.
# Zonder -Apply is dit een plan: het script toont de taak als XML en registreert niets.
[CmdletBinding()]
param(
    [string] $TaskName = 'RISE Boot Canary',
    [string] $ScriptPath = 'C:\RISE\bin\acceptance.ps1',
    [string] $LibPath,
    [switch] $Apply,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De standaardwaarde van -LibPath staat in het lichaam en niet in param() (README, 'Geen $PSScriptRoot in param()').
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop

$xml = New-RiseBootCanaryTaskXml -ScriptPath $ScriptPath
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
