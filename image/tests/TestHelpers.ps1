Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ImageRoot = [IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..'))
$script:RepositoryRoot = [IO.Path]::GetFullPath(
    (Join-Path $PSScriptRoot '..\..'))
$script:TestCount = 0
$script:PassedCount = 0

function Get-ImageRoot {
    return $script:ImageRoot
}

function Get-RepositoryRoot {
    return $script:RepositoryRoot
}

function Assert-True {
    param(
        [Parameter(Mandatory)]
        [bool] $Condition,

        [Parameter(Mandatory)]
        [string] $Message
    )

    if (-not $Condition) {
        throw "Assertie mislukt: $Message"
    }
}

function Assert-Equal {
    param(
        [AllowNull()]
        [object] $Expected,

        [AllowNull()]
        [object] $Actual,

        [Parameter(Mandatory)]
        [string] $Message
    )

    if (-not [object]::Equals($Expected, $Actual)) {
        throw "Assertie mislukt: $Message (verwacht '$Expected', kreeg '$Actual')."
    }
}

function Assert-Throws {
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Action,

        [Parameter(Mandatory)]
        [string] $Pattern,

        [Parameter(Mandatory)]
        [string] $Message
    )

    $thrown = $null
    try {
        & $Action | Out-Null
    }
    catch {
        $thrown = $_.Exception.Message
    }
    if ($null -eq $thrown) {
        throw "Assertie mislukt: $Message (er kwam geen fout)."
    }
    if ($thrown -notmatch $Pattern) {
        throw "Assertie mislukt: $Message (fout '$thrown' past niet op '$Pattern')."
    }
}

function Invoke-ImageTest {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [scriptblock] $Action
    )

    $script:TestCount++
    try {
        & $Action
        $script:PassedCount++
        "PASS $Name" | Out-Host
    }
    catch {
        "FAIL $Name" | Out-Host
        "  $($_.Exception.Message)" | Out-Host
        throw
    }
}

function New-TestWorkspace {
    $path = Join-Path ([IO.Path]::GetTempPath()) `
        ('rise-image-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path | Out-Null
    return $path
}

function Remove-TestWorkspace {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $full = [IO.Path]::GetFullPath($Path)
    if (-not $full.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or
        -not ([IO.Path]::GetFileName($full)).StartsWith('rise-image-test-')) {
        throw "Weigert een map te verwijderen die geen testmap is: $Path"
    }
    if (Test-Path -LiteralPath $full) {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}

function Write-TestSummary {
    $summary = [pscustomobject]@{
        Total = $script:TestCount
        Passed = $script:PassedCount
    }
    ($summary | ConvertTo-Json -Compress) | Out-Host
}
