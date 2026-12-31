# update-guard.ps1 - de bewaker van de updates van de host (op de VM: C:\RISE\bin\update-guard.ps1, taak 'RISE Update Guard'). Een host doet geen updates: die
# komen met een nieuw image. Windows zet wuauserv na de eerste start weer op Handmatig; de bewaker zet de diensten en geplande taken van Windows Update, Edge
# Update en de Office-updates weer op Disabled (Invoke-RiseUpdateGuard). Op de bouw-VM en voor een geslaagde eerste start doet hij niets.
# Zonder -Apply is het een plan. Met -Apply komt er alleen een regel in logs\update-guard.log als er iets uit te zetten was of iets mislukte.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De standaardwaarde van -LibPath staat in het lichaam en niet in param() (README, 'Geen $PSScriptRoot in param()').
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

$exitCode = 0
try {
    Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
    Set-RiseRoot -Path $Root
    $mode = 'plan'
    $verb = 'zou uitzetten: '
    if ($Apply) { $mode = 'apply'; $verb = 'uitgezet: ' }
    Write-Output ('update-guard.ps1 (' + $mode + ')')
    $guard = Invoke-RiseUpdateGuard -Apply:$Apply -Providers $Providers
    if ($guard.Skipped) {
        Write-Output ('Niets gedaan: ' + $guard.Skipped)
    }
    elseif ($guard.Changed.Count -eq 0 -and $guard.Failed.Count -eq 0) {
        Write-Output 'Alle diensten en taken staan uit.'
    }
    else {
        if ($Apply) {
            $logFile = Join-Path (Get-RisePath -Name Logs) 'update-guard.log'
            $full = (Test-Path -LiteralPath $logFile -PathType Leaf) -and ((Get-Item -LiteralPath $logFile).Length -gt 100000)
            Start-RiseLog -Name 'update-guard' -Fresh:$full
        }
        foreach ($line in $guard.Changed) {
            Write-Output ($verb + $line)
            if ($Apply) { Write-RiseLog -Message ($verb + $line) -Level WARN }
        }
        foreach ($line in $guard.Failed) {
            $exitCode = 1
            Write-Output ('niet uitgezet: ' + $line)
            if ($Apply) { Write-RiseLog -Message ('niet uitgezet: ' + $line) -Level ERROR }
        }
    }
}
catch {
    $exitCode = 1
    $text = 'FOUT: ' + [regex]::Replace([string] $_.Exception.Message, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Output $text
}
exit $exitCode
