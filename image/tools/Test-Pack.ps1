[CmdletBinding()]
param(
    [string[]] $Path = @(),
    [switch] $All
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De toets van een applicatiepakket (image/packs/<naam>) als script: exitcode 1 als een pakket wordt geweigerd.
# De functie Test-RisePack staat in RisePack.Lib.ps1. Met dot-sourcing van dit script krijg je de functie, maar ook
# de variabelen $Path en $All: gebruik daarom liever RisePack.Lib.ps1.

. (Join-Path $PSScriptRoot 'RisePack.Lib.ps1')

if ($MyInvocation.InvocationName -eq '.') {
    return
}

$directories = [System.Collections.Generic.List[string]]::new()
if ($All) {
    $root = Join-Path $script:RisePackImageRoot 'packs'
    if (Test-Path -LiteralPath $root) {
        foreach ($directory in Get-ChildItem -LiteralPath $root -Directory) {
            if (Test-Path -LiteralPath (Join-Path $directory.FullName 'pack.json')) { $directories.Add($directory.FullName) }
        }
    }
}
foreach ($item in $Path) {
    $full = [IO.Path]::GetFullPath($item)
    if ((Test-Path -LiteralPath $full -PathType Leaf) -and (Split-Path -Leaf $full) -eq 'pack.json') {
        $full = Split-Path -Parent $full
    }
    $directories.Add($full)
}
if ($directories.Count -eq 0) {
    throw 'Gebruik: Test-Pack.ps1 -Path <map van het pakket> of -All'
}

$failed = $false
foreach ($directory in $directories) {
    $packJson = Join-Path $directory 'pack.json'
    if (-not (Test-Path -LiteralPath $packJson -PathType Leaf)) {
        Write-Output "FOUT [pack-json]: $directory bevat geen pack.json."
        $failed = $true
        continue
    }
    $result = Test-RisePack -Pack (Get-Content -LiteralPath $packJson -Raw) -PackDirectory $directory
    if ($result.Valid) {
        Write-Output "OK: pakket $($result.Name)"
        foreach ($warning in @($result.Warnings)) {
            Write-Output "WAARSCHUWING [$($warning.Code)]: $($warning.Message)"
        }
    }
    else {
        $failed = $true
        Write-Output "GEWEIGERD: pakket $($result.Name) ($(@($result.Violations).Count) overtredingen)"
        foreach ($violation in $result.Violations) {
            Write-Output "FOUT [$($violation.Code)]: $($violation.Message)"
        }
    }
}
if ($failed) {
    exit 1
}
