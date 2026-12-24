# Install-FirstBootTask.ps1 - zet de taak 'RISE First Boot' klaar (draait in de build).
# De taak draait first-boot.ps1 als SYSTEM met de hoogste rechten bij het opstarten, met een beperkt
# aantal nieuwe pogingen, en zet zichzelf uit na een geslaagde eerste start.
# De taak staat ook op de bouw-VM. Bestaat daar de markering state\build-vm.marker (die Prepare-Capture.ps1 in de
# fase Mark schrijft, voor de herstart na de lockdown), dan doet first-boot.ps1 niets: zie first-boot.ps1.
# Zonder -Apply is dit een plan: het script toont de taak als XML en registreert niets.
[CmdletBinding()]
param(
    [string] $TaskName = 'RISE First Boot',
    [string] $ScriptPath = 'C:\RISE\bin\first-boot.ps1',
    [string] $LibPath,
    [switch] $Apply,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Onder -File is $PSScriptRoot in Windows PowerShell 5.1 (in een script met [CmdletBinding()]) nog leeg in de standaardwaarden van param() (PowerShell/PowerShell #4688): de standaardwaarde van
# -LibPath staat daarom hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop

$xml = New-RiseFirstBootTaskXml -ScriptPath $ScriptPath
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
