[CmdletBinding()]
param(
    [string] $InstallDir = 'C:\Program Files\RISE Testapp'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$exe = Join-Path $InstallDir 'testapp.exe'
if (-not (Test-Path -LiteralPath $exe)) {
    'FAIL: testapp.exe ontbreekt' | Out-Host
    exit 1
}

$process = Start-Process -FilePath $exe -ArgumentList '--selftest' -PassThru -Wait
if ($process.ExitCode -ne 0) {
    "FAIL: exitcode $($process.ExitCode)" | Out-Host
    exit 1
}
'OK' | Out-Host
exit 0
