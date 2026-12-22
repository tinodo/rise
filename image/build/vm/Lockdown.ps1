# Lockdown.ps1 - stub van de stap 'lockdown', de laatste stap na de pakketten (image/build/post-pack-steps.json).
# Windows PowerShell 5.1, alleen ASCII. De eigenaar van de instellingen (settings-agent) vervangt dit bestand door de
# echte lockdown; dit bestand zorgt dat de volgorde van de stappen compleet is (shell, policy, firstboot, lockdown).
# De stub doet niets: ook met -Apply schrijft hij alleen deze regel en geeft hij afsluitcode 0.
[CmdletBinding()]
param(
    [switch] $Apply
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Write-Output 'lockdown: nog niet gebouwd'
exit 0
