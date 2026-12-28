[CmdletBinding()]
param(
    [string] $InstallDir = 'C:\Program Files\Microsoft Office',

    # Alleen voor tests: slaat de controles over die een echte installatie nodig hebben (handtekening, dienst en register).
    [switch] $SkipSystemChecks
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Rooktest van het Office-pakket (net als rise-testapp: exitcode 0 als het werkt, 1 als niet, en een korte regel). De build draait hem niet;
# draai hem als beheerder op een VM waarop het pakket is geinstalleerd. Hij start Word niet: dat vraagt om een aanmelding.
$office16 = Join-Path (Join-Path $InstallDir 'root') 'Office16'
$wanted = @('WINWORD.EXE', 'EXCEL.EXE', 'POWERPNT.EXE')
$unwanted = @('OUTLOOK.EXE', 'ONENOTE.EXE', 'MSACCESS.EXE', 'MSPUB.EXE', 'LYNC.EXE', 'GROOVE.EXE')
$problems = New-Object System.Collections.Generic.List[string]

foreach ($name in $wanted) {
    $path = Join-Path $office16 $name
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $problems.Add("$name ontbreekt"); continue }
    $version = [string] [System.Diagnostics.FileVersionInfo]::GetVersionInfo($path).ProductVersion
    if ($version -notmatch '^16\.0\.') { $problems.Add("$name heeft versie '$version' en niet 16.0.x") }
    if (-not $SkipSystemChecks) {
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate -or [string] $signature.SignerCertificate.Subject -notmatch '(^|, )O=Microsoft Corporation(,|$)') {
            $problems.Add("$name heeft geen geldige handtekening van Microsoft Corporation")
        }
    }
}
foreach ($name in $unwanted) {
    if (Test-Path -LiteralPath (Join-Path $office16 $name) -PathType Leaf) { $problems.Add("$name staat er, maar is uitgesloten") }
}

if (-not $SkipSystemChecks) {
    $service = Get-Service -Name 'ClickToRunSvc' -ErrorAction SilentlyContinue
    if ($null -eq $service) { $problems.Add('de dienst ClickToRunSvc ontbreekt') }
    $key = 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration'
    if (-not (Test-Path -LiteralPath $key)) { $problems.Add("de sleutel $key ontbreekt") }
    else {
        $shared = [string] (Get-ItemProperty -LiteralPath $key).PSObject.Properties['SharedComputerLicensing'].Value
        if ($shared -ne '1') { $problems.Add('SharedComputerLicensing staat niet op 1') }
    }
}

if ($problems.Count -gt 0) {
    foreach ($problem in $problems) { "FAIL: $problem" | Out-Host }
    exit 1
}
'OK' | Out-Host
exit 0
