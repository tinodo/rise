$ErrorActionPreference = "Stop"
$buildRoot = Split-Path -Parent $PSScriptRoot
$executable = Join-Path $buildRoot "src\Rise.Plan\bin\Release\net10.0\rise-plan.exe"

& dotnet build (Join-Path $buildRoot "Rise.sln") -c Release --nologo
if ($LASTEXITCODE -ne 0) {
    throw "Release build failed."
}

$scenarios = @(
    @{ Directory = "1000-two-regions"; IncludeStats = $false },
    @{ Directory = "100-places"; IncludeStats = $true },
    @{ Directory = "5000-places"; IncludeStats = $false },
    @{ Directory = "blocked-pool"; IncludeStats = $false },
    @{ Directory = "below-target"; IncludeStats = $false }
)

foreach ($scenario in $scenarios) {
    $directory = Join-Path $buildRoot "samples\$($scenario.Directory)"
    $arguments = @(
        "--exam", (Join-Path $directory "exam.json"),
        "--pools", (Join-Path $directory "pools.json"),
        "--params", (Join-Path $directory "params.json"),
        "--format", "json"
    )
    if ($scenario.IncludeStats) {
        $arguments += @("--stats", (Join-Path $directory "stats.json"))
    }

    $lines = & $executable @arguments
    if ($LASTEXITCODE -ne 0) {
        throw "rise-plan failed for '$($scenario.Directory)'."
    }

    $output = ($lines -join "`n") + "`n"
    [IO.File]::WriteAllText(
        (Join-Path $directory "expected.json"),
        $output,
        [Text.UTF8Encoding]::new($false))
}
