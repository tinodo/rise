#Requires -Version 7.0
<#
.SYNOPSIS
Adds regions to a gallery image version of RISE, so that the engine can make VMs there.

.DESCRIPTION
The engine only plans VMs in regions where the image version has a finished replica. This script adds the asked regions to
the target regions of one image version, keeps the regions and replica counts that are already there, and waits until Azure
reports the replicas as finished. Nothing else changes and nothing is removed. A second run with the same regions changes
nothing and only waits. Runs only in the pipeline: a manual start of the workflow on main.

.PARAMETER Image
The gallery image version as gallery:<resource group>/<gallery>/<definition>/<version>.
The version can be latest-tested: the newest version that passed its tests.

.PARAMETER Regions
The regions to add, separated by commas.

.PARAMETER Replicas
The number of replicas in each added region (1 to 3). More replicas let more VMs start at the same time.

.PARAMETER DeadlineMinutes
The longest the script waits for the replication.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $Image,

    [Parameter(Mandatory)]
    [string] $Regions,

    [ValidateRange(1, 3)]
    [int] $Replicas = 1,

    [ValidateRange(5, 50)]
    [int] $DeadlineMinutes = 45
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:RepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))

if ($env:GITHUB_ACTIONS -ne 'true' -or
    $env:GITHUB_EVENT_NAME -ne 'workflow_dispatch' -or
    $env:GITHUB_REF -ne 'refs/heads/main') {
    throw 'Deze proef draait alleen in de pipeline: een handmatige start van de workflow op main.'
}
$subscription = [guid]::Empty
if (-not [guid]::TryParse([string] $env:AZURE_SUBSCRIPTION_ID, [ref] $subscription)) {
    throw 'AZURE_SUBSCRIPTION_ID ontbreekt of is geen GUID.'
}
$subscriptionId = $subscription.ToString('D').ToLowerInvariant()

Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseCommon.psm1') -Force
Import-Module (Join-Path $script:RepositoryRoot 'deploy\lib\RiseProof.psm1') -Force

$parts = Resolve-ProofGalleryVersion -Parts (Get-ProofGalleryParts -Image $Image) -SubscriptionId $subscriptionId
$requested = @(Get-ProofRegionList -Regions $Regions -Minimum 1)
$allowed = @(Get-ProofAllowedLocations -SubscriptionId $subscriptionId)
if (@($requested | Where-Object { $_ -notin $allowed }).Count -gt 0) {
    throw 'Een gevraagde regio staat niet in het beleid met toegestane regio''s.'
}

Add-ProofImageRegions `
    -Parts $parts `
    -Regions $requested `
    -Replicas $Replicas `
    -SubscriptionId $subscriptionId `
    -DeadlineUtc ([datetime]::UtcNow.AddMinutes($DeadlineMinutes)) `
    -Log { param($Line) Write-Host (Protect-RiseText -Text $Line) }

Write-Host "Klaar: versie $($parts.Version) staat in $($requested -join ', ')."
if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding utf8 -Value (
        "Image-versie $($parts.Version) staat klaar in: $($requested -join ', ').")
}
