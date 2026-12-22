# Build-Shell.ps1 - bouwt de RISE-shell op de build-VM. Dit is de stap 'shell' na de pakketten
# (image/build/post-pack-steps.json). Windows PowerShell 5.1, alleen ASCII.
# Zonder -Apply is dit een plan: het toont de opdracht van build-shell.ps1 en bouwt niets.
# Met -Apply compileert build-shell.ps1 de shell naar C:\Program Files\RISE\Shell\RiseShell.exe en schrijft dit script een regel met het
# pad en de SHA-256. De stap schrijft alleen tekst naar de uitvoer: een object op de pijplijn is voor de uitvoer van een Run Command een
# risico (zie ConvertTo-VmRunScript in image/build/VmBuild.Lib.ps1). Met -PassThru, voor de tests, komt er ook een object met Path en
# Sha256 terug. De stap 'policy' (Build-Policy.ps1) leest het bestand zelf en legt de hash vast.
# -BuildRoot verlegt C:\RISE-build, -OutputDirectory de map van de shell (voor tests).
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $BuildRoot = 'C:\RISE-build',
    [string] $OutputDirectory,
    [switch] $PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$exitCode = 0
try {
    $buildScript = Join-Path $BuildRoot 'shell\build-shell.ps1'
    if (-not (Test-Path -LiteralPath $buildScript -PathType Leaf)) {
        throw ('input-missing: ' + $buildScript + ' ontbreekt. De manifestregels van image/payload/shell zetten hem neer.')
    }
    $arguments = @{}
    if ($OutputDirectory) { $arguments['OutputDirectory'] = $OutputDirectory }
    if ($Apply) { $arguments['Apply'] = $true }
    $result = @(& $buildScript @arguments)
    if (-not $Apply) {
        Write-Output 'Build-Shell.ps1 (plan): er wordt niets gebouwd; met -Apply bouwt dit script RiseShell.exe.'
        foreach ($line in $result) { Write-Output ([string] $line) }
    }
    else {
        $found = @($result | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['Sha256'] -and $null -ne $_.PSObject.Properties['Path'] })
        if ($found.Count -ne 1) { throw 'shell-result: build-shell.ps1 gaf niet precies een resultaat met Path en Sha256.' }
        $item = $found[0]
        if ([string] $item.Sha256 -cnotmatch '\A[0-9a-f]{64}\z') { throw 'shell-result: de hash van RiseShell.exe is geen SHA-256.' }
        if (-not (Test-Path -LiteralPath ([string] $item.Path) -PathType Leaf)) { throw ('shell-missing: ' + [string] $item.Path + ' bestaat niet.') }
        Write-Output ('RiseShell.exe: ' + [string] $item.Path + ' sha256 ' + [string] $item.Sha256)
        if ($PassThru) {
            [pscustomobject]@{ Path = [string] $item.Path; Sha256 = [string] $item.Sha256 }
        }
    }
}
catch {
    $exitCode = 1
    $text = [regex]::Replace([string] $_.Exception.Message, '[^\x20-\x7e]', '?')
    if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
    Write-Output ('FOUT: ' + $text)
}
exit $exitCode
