# Build-LaunchHelper.ps1 - bouwt de hulp-exe van de launcher: C:\RISE\bin\RiseLaunchHelper.exe. Windows PowerShell 5.1, alleen ASCII.
#
# Waarom. RiseLaunch.psm1 start de tijdelijke student met C# die Add-Type compileert; onder een gehandhaafde toegestane lijst van applicatiecontrole werkt dat niet
# (de DLL in %TEMP% staat niet op de lijst; zie de kop van RiseLaunch.psm1). De exe doet hetzelfde als een programma dat op hash op de lijst kan staan
# (Build-Policy.ps1 doet dat) en dat SYSTEM start. Hij is gemaakt van twee bronnen: de klassen RiseStudentLaunch en RiseStudentProcess uit RiseLaunch.psm1
# (Get-RiseLauncherSource, zodat de exe en Add-Type nooit uiteenlopen) en <Root>\bin\src\RiseLaunchHelper.cs (de hoofdroutine: bestanden in een map van SYSTEM).
#
# Hoe. Zonder -Apply is dit een plan: het controleert de invoer (leest alleen) en toont wat het zou doen. Met -Apply schrijft het de samengestelde bron naast
# RiseLaunchHelper.cs (RiseStudentLaunch.generated.cs, in <Root>\bin\src: een map die alleen SYSTEM en beheerders mogen schrijven), compileert met de csc.exe van .NET Framework 4
# (C# 5; de enige compiler van het image) naar een tijdelijk bestand naast de uitvoer en zet het dan op zijn plaats. Het schrijft alleen tekst naar de uitvoer (een object op de
# pijplijn is voor de uitvoer van een Run Command een risico) en eindigt met een regel RISE-LAUNCHHELPER met JSON: {"ok":true,"path":..,"sha256":..,"bytes":..,"selftest":..}
# of {"ok":false,"reason":..}. Afsluitcode 0 bij ok, anders 1. Met -PassThru, voor de tests, komt er ook een object met Path en Sha256 terug.
#
# Let op: csc.exe (4.8) heeft geen /deterministic: elke bouw geeft een andere SHA-256, ook van dezelfde bron. Een beleid dat de hash van een eerdere bouw noemt, laat
# deze exe dus niet toe. In de bouwketen volgt de stap policy (Build-Policy.ps1) op deze stap en neemt de nieuwe hash op; wie de exe op een bestaande VM opnieuw bouwt, moet het
# beleid daarna opnieuw bouwen of uitbreiden voor er gehandhaafd wordt.
#
# Parameters (geen enkele standaard hangt af van de plek van dit script: de stap draait als C:\Windows\Temp\rise-step-<naam>.ps1):
#   -Root          de RISE-map (standaard C:\RISE)
#   -SourcePath    de hoofdroutine (standaard <Root>\bin\src\RiseLaunchHelper.cs)
#   -LibPath       de map met RiseLaunch.psm1 (standaard <Root>\bin\lib)
#   -OutputPath    de exe (standaard <Root>\bin\RiseLaunchHelper.exe)
#   -CompilerPath  csc.exe (standaard Framework64 van .NET Framework 4 onder de Windows-map)
#   -SelfTest      start de gebouwde exe met 'selftest' en eis afsluitcode 0 (alleen zinvol als het beleid hem al toestaat; uit in de bouwketen)
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $SourcePath,
    [string] $LibPath,
    [string] $OutputPath,
    [string] $CompilerPath,
    [switch] $SelfTest,
    [switch] $PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:ExitCode = 0
$script:ResultPrefix = 'RISE-LAUNCHHELPER '

function Write-Line {
    param([string] $Text)
    Write-Output $Text
}

function ConvertTo-JsonText {
    param([Parameter(Mandatory)] $Value)
    return ($Value | ConvertTo-Json -Compress -Depth 5)
}

# Een korte ASCII-tekst voor een melding: geen regeleinden en hoogstens Max tekens.
function ConvertTo-ShortText {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = [regex]::Replace([regex]::Replace($Text, '[\r\n\t]+', ' '), '[^\x20-\x7e]', '?')
    $clean = [regex]::Replace($clean, '\s{2,}', ' ').Trim()
    if ($clean.Length -gt $Max) { $clean = $clean.Substring(0, $Max) }
    return $clean
}

function Get-Sha256 {
    param([Parameter(Mandatory)][string] $Path)
    return ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant())
}

# Een fout met een korte reden (kleine letters en streepjes) voor het resultaat en een zin voor de lezer.
function New-BuildFailure {
    param([string] $Reason, [string] $Message)
    $exception = New-Object System.Exception ($Reason + ': ' + $Message)
    $exception.Data['reason'] = $Reason
    return $exception
}

function Invoke-BuildLaunchHelper {
    $mode = 'plan'
    if ($Apply) { $mode = 'apply' }
    Write-Line ('Build-LaunchHelper.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets gebouwd; met -Apply bouwt dit script RiseLaunchHelper.exe.' } else { '' }))

    $rootFull = $Root.TrimEnd('\')
    if (-not $SourcePath) { $SourcePath = Join-Path $rootFull 'bin\src\RiseLaunchHelper.cs' }
    if (-not $LibPath) { $LibPath = Join-Path $rootFull 'bin\lib' }
    if (-not $OutputPath) { $OutputPath = Join-Path $rootFull 'bin\RiseLaunchHelper.exe' }
    if (-not $CompilerPath) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $CompilerPath = Join-Path $windows 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    }
    $modulePath = Join-Path $LibPath 'RiseLaunch.psm1'
    foreach ($item in @(@('input-missing', $SourcePath), @('input-missing', $modulePath), @('compiler-missing', $CompilerPath))) {
        if (-not (Test-Path -LiteralPath $item[1] -PathType Leaf)) { throw (New-BuildFailure -Reason $item[0] -Message ($item[1] + ' ontbreekt.')) }
    }
    $generatedPath = Join-Path (Split-Path -Parent $SourcePath) 'RiseStudentLaunch.generated.cs'
    $temporaryPath = $OutputPath + '.rise-tmp'
    $flags = @('/nologo', '/target:winexe', '/optimize+', '/platform:anycpu', '/warnaserror+')
    Write-Line ('- bron: ' + $SourcePath + ' (' + (Get-Item -LiteralPath $SourcePath).Length + ' bytes) en de klassen uit ' + $modulePath)
    Write-Line ('- compiler: ' + $CompilerPath + ' ' + ($flags -join ' '))
    Write-Line ('- uitvoer: ' + $OutputPath)

    if (-not $Apply) {
        Write-Line ('PLAN: ' + $generatedPath + ' schrijven (Get-RiseLauncherSource van RiseLaunch.psm1)');
        Write-Line ('PLAN: compileren naar ' + $temporaryPath + ' en dan naar ' + $OutputPath + ' zetten; de SHA-256 komt in de uitvoer.')
        Write-Line 'PLAN: er is niets geschreven.'
        Write-Line ($script:ResultPrefix + (ConvertTo-JsonText -Value ([ordered]@{ ok = $true; plan = $true; path = $OutputPath })))
        return
    }

    Import-Module -Name $modulePath -Force -DisableNameChecking -ErrorAction Stop
    $classes = [string] (Get-RiseLauncherSource)
    if ([string]::IsNullOrWhiteSpace($classes) -or $classes -notmatch 'class RiseStudentLaunch') { throw (New-BuildFailure -Reason 'source-invalid' -Message 'Get-RiseLauncherSource gaf geen bron met RiseStudentLaunch.') }
    [System.IO.File]::WriteAllText($generatedPath, $classes, (New-Object System.Text.ASCIIEncoding))
    $outputDirectory = Split-Path -Parent $OutputPath
    if (-not (Test-Path -LiteralPath $outputDirectory -PathType Container)) { New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null }
    if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force }

    $arguments = @($flags) + @(('/out:' + $temporaryPath), $generatedPath, $SourcePath)
    $global:LASTEXITCODE = 0
    $compilerOutput = @(& $CompilerPath @arguments 2>&1 | ForEach-Object { [string] $_ })
    $compilerExit = [int] $LASTEXITCODE
    if ($compilerExit -ne 0 -or -not (Test-Path -LiteralPath $temporaryPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $temporaryPath) { Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue }
        $errors = @($compilerOutput | Where-Object { $_ -match '\berror\b' } | Select-Object -First 3)
        if ($errors.Count -eq 0) { $errors = @($compilerOutput | Select-Object -First 3) }
        throw (New-BuildFailure -Reason 'compile-failed' -Message ('csc.exe gaf afsluitcode ' + $compilerExit + ': ' + (ConvertTo-ShortText -Text ($errors -join ' | ') -Max 400)))
    }
    Move-Item -LiteralPath $temporaryPath -Destination $OutputPath -Force
    $sha = Get-Sha256 -Path $OutputPath
    $bytes = (Get-Item -LiteralPath $OutputPath).Length
    Write-Line ('RiseLaunchHelper.exe: ' + $OutputPath + ' sha256 ' + $sha)

    $selftestState = 'skipped'
    if ($SelfTest) {
        $process = Start-Process -FilePath $OutputPath -ArgumentList 'selftest' -WindowStyle Hidden -PassThru
        $null = $process.Handle
        if (-not $process.WaitForExit(30000)) {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            throw (New-BuildFailure -Reason 'selftest-failed' -Message 'RiseLaunchHelper.exe selftest gaf na 30 seconden geen antwoord.')
        }
        if ($process.ExitCode -ne 0) { throw (New-BuildFailure -Reason 'selftest-failed' -Message ('RiseLaunchHelper.exe selftest gaf afsluitcode ' + $process.ExitCode + '.')) }
        $selftestState = 'ok'
    }
    Write-Line ($script:ResultPrefix + (ConvertTo-JsonText -Value ([ordered]@{ ok = $true; path = $OutputPath; sha256 = $sha; bytes = $bytes; selftest = $selftestState })))
    if ($PassThru) { [pscustomobject]@{ Path = $OutputPath; Sha256 = $sha } }
}

try {
    Invoke-BuildLaunchHelper
}
catch {
    $script:ExitCode = 1
    $reason = 'build-failed'
    if ($_.Exception.Data.Contains('reason')) { $reason = [string] $_.Exception.Data['reason'] }
    $text = ConvertTo-ShortText -Text ([string] $_.Exception.Message) -Max 400
    Write-Line ('FOUT: ' + $text)
    Write-Line ($script:ResultPrefix + (ConvertTo-JsonText -Value ([ordered]@{ ok = $false; reason = $reason; detail = $text })))
}
exit $script:ExitCode
