Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, met Windows PowerShell 5.1: de host van de VM. De scripts van de VM draaien daar niet met & of via dot-sourcing maar met -File: de taak
# RISE First Boot start first-boot.ps1 met  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\RISE\bin\first-boot.ps1 -Apply, Run Command en de extensies starten
# acceptance.ps1, register-host.ps1 en probe.ps1 op dezelfde manier. In een script met [CmdletBinding()] (alle scripts van de VM) vult Windows PowerShell 5.1 $PSScriptRoot onder -File pas in het scriptlichaam en nog niet in de standaardwaarden van
# param() (PowerShell/PowerShell #4688). Een standaardwaarde als (Join-Path $PSScriptRoot 'lib') faalt dan voor er een logboek of een staat is: zo schreef de eerste test-VM nooit een
# state\first-boot.json. De gewone toetsen starten de scripts met & of geven -LibPath mee en zagen dit niet.
#
# Deze toets start elk script dat zo kan starten ZOALS DE TAAK DAT DOET, zonder -Apply (een plan: alleen lezen, er wordt niets gewijzigd) en zonder -LibPath, zodat de standaardwaarden werken,
# en legt de afsluitcode en de uitvoer vast (regels METING). Hij eist dat de parameters binden (geen 'Cannot bind argument') en dat het script zijn eigen eerste regel schrijft. Een plan van
# first-boot.ps1 eindigt met afsluitcode 0. Het plan van apply-profile.ps1 en register-host.ps1 eindigt op de runner terecht met een eigen FOUT (er is geen profiel en geen eerste start):
# dat bewijst dat het lichaam draait. Een controle (een script met de oude vorm) laat zien dat dit de fout op de runner echt geeft.
$imageRoot = Get-ImageRoot
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Start een script zoals de taak: powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File <pad> <argumenten>. Geeft de afsluitcode en de uitvoer (standaarduitvoer en foutuitvoer).
function Invoke-AsTask {
    param([Parameter(Mandatory)][string] $Path, [string] $Arguments = '', [int] $TimeoutSeconds = 240)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $windowsPowerShell
    $start.Arguments = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Path + '" ' + $Arguments).TrimEnd()
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    $standardOutput = $process.StandardOutput.ReadToEndAsync()
    $standardError = $process.StandardError.ReadToEndAsync()
    $finished = $process.WaitForExit($TimeoutSeconds * 1000)
    if (-not $finished) {
        try { $process.Kill() } catch { $null = $_ }
        $process.WaitForExit(10000) | Out-Null
    }
    $exitCode = -1
    if ($finished) { $exitCode = [int] $process.ExitCode }
    $out = [string] $standardOutput.Result
    $err = [string] $standardError.Result
    $process.Dispose()
    $lines = @(($out -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 })
    return [pscustomobject]@{ ExitCode = $exitCode; TimedOut = (-not $finished); Lines = $lines; Text = ($out + "`n" + $err); Error = $err }
}

function Get-ShortLine {
    param([string] $Text, [int] $Length = 110)
    $line = ($Text -replace '[^\x20-\x7E]', '?')
    if ($line.Length -gt $Length) { $line = $line.Substring(0, $Length) + '...' }
    return $line
}

# Elk script dat met -File kan starten en een plan heeft dat alleen leest. Header: de eerste regel die het script zelf schrijft. Exit: de afsluitcodes die op de runner kloppen.
$targets = @(
    @{ Name = 'first-boot.ps1'; Path = 'payload\scripts\first-boot.ps1'; Arguments = ''; Header = '^Plan voor first-boot\.ps1 \('; Exit = @(0) },
    @{ Name = 'Install-FirstBootTask.ps1'; Path = 'payload\scripts\Install-FirstBootTask.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gewijzigd\)\. Met -Apply registreert dit script de taak'; Exit = @(0) },
    @{ Name = 'acceptance.ps1'; Path = 'payload\scripts\acceptance.ps1'; Arguments = ''; Header = '^Plan voor acceptance\.ps1 \('; Exit = @(0) },
    @{ Name = 'apply-profile.ps1'; Path = 'payload\scripts\apply-profile.ps1'; Arguments = ''; Header = '^apply-profile\.ps1 \(plan\)'; Exit = @(0, 1) },
    @{ Name = 'register-host.ps1'; Path = 'payload\scripts\register-host.ps1'; Arguments = '-RegistrationToken plan-token'; Header = '^register-host\.ps1 \(plan\)'; Exit = @(0, 1) },
    @{ Name = 'build-shell.ps1'; Path = 'payload\shell\build-shell.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gebouwd\)'; Exit = @(0) },
    @{ Name = 'probe.ps1'; Path = 'payload\probe.ps1'; Arguments = ''; Header = '^\{"schema":1,'; Exit = @(0) })

foreach ($target in $targets) {
    Invoke-ImageTest -Name ('Live: ' + $target.Name + ' start met -File zoals de taak en bindt zijn parameters (plan, afsluitcode, eerste regel)') -Action {
        $path = Join-Path $imageRoot $target.Path
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) ('het script bestaat: ' + $target.Path)
        $run = Invoke-AsTask -Path $path -Arguments $target.Arguments
        $first = ''
        if ($run.Lines.Count -gt 0) { $first = [string] $run.Lines[0] }
        ('METING: ' + $target.Name + ' als de taak: afsluitcode ' + $run.ExitCode + ', ' + $run.Lines.Count + ' regels, eerste regel: ' + (Get-ShortLine $first)) | Out-Host
        foreach ($line in @($run.Lines | Select-Object -Skip 1 -First 3)) { ('METING: ' + $target.Name + ': ' + (Get-ShortLine ([string] $line))) | Out-Host }
        if ($run.Error.Trim().Length -gt 0) { ('METING: ' + $target.Name + ' foutuitvoer: ' + (Get-ShortLine ($run.Error -replace '\s+', ' ') 300)) | Out-Host }
        Assert-True (-not $run.TimedOut) ($target.Name + ' kwam binnen de tijd klaar')
        Assert-True ($run.Text -notmatch 'Cannot bind argument') ($target.Name + ' bindt zijn parameters onder -File (geen standaardwaarde met $PSScriptRoot in param()): ' + (Get-ShortLine ($run.Text -replace '\s+', ' ') 300))
        Assert-True ($first -match $target.Header) ($target.Name + ' schrijft zelf zijn eerste regel (het lichaam draait): ' + (Get-ShortLine $first))
        Assert-True (@($target.Exit) -contains $run.ExitCode) ($target.Name + ': afsluitcode ' + $run.ExitCode + ' hoort bij een plan op de runner (' + (@($target.Exit) -join ' of ') + ')')
        if ($run.ExitCode -ne 0) {
            Assert-True (@($run.Lines | Where-Object { ([string] $_).StartsWith('FOUT: ') }).Count -gt 0) ($target.Name + ': een afsluitcode anders dan 0 komt van een eigen regel FOUT, niet van een fout bij het starten')
        }
        if ($target.Name -eq 'first-boot.ps1') {
            Assert-Equal 0 $run.ExitCode 'het plan van first-boot.ps1 eindigt met afsluitcode 0'
            Assert-Equal 0 @($run.Lines | Where-Object { ([string] $_).StartsWith('FOUT') }).Count 'het plan van first-boot.ps1 meldt geen fout'
        }
        if ($target.Name -eq 'probe.ps1') {
            $json = $run.Lines[0] | ConvertFrom-Json
            Assert-Equal 1 ([int] $json.schema) 'de probe geeft een JSON-document'
        }
    }
}

# De controle: een script met de oude vorm faalt op deze runner wel, en de vorm van de oplossing (de standaard in het lichaam) werkt. Zonder deze controle zou de toets niets bewijzen als Windows
# PowerShell dit gedrag ooit verandert; dan wijst de melding hier precies aan wat er veranderd is.
Invoke-ImageTest -Name 'Live: een standaardwaarde met $PSScriptRoot in param() faalt onder -File op deze runner, en de standaard in het lichaam werkt' -Action {
    $workspace = New-TestWorkspace
    try {
        $old = Join-Path $workspace 'old-form.ps1'
        [System.IO.File]::WriteAllText($old, "[CmdletBinding()]`r`nparam([string] `$LibPath = (Join-Path `$PSScriptRoot 'lib'))`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        $oldRun = Invoke-AsTask -Path $old
        ('METING: de oude vorm onder -File: afsluitcode ' + $oldRun.ExitCode + ', ' + (Get-ShortLine ($oldRun.Text -replace '\s+', ' ') 200)) | Out-Host
        Assert-Equal 1 $oldRun.ExitCode 'de oude vorm eindigt onder -File met afsluitcode 1'
        Assert-True ($oldRun.Text -match "Cannot bind argument to parameter 'Path' because it is an empty string") 'met de fout die de eerste test-VM gaf: $PSScriptRoot is leeg in de standaardwaarden van param()'

        # Zonder [CmdletBinding()] (een eenvoudig script) is $PSScriptRoot wel gevuld: dat is een gemeten detail van Windows PowerShell 5.1 en geen eis. Alle scripts van de VM hebben [CmdletBinding()].
        $simple = Join-Path $workspace 'simple-form.ps1'
        [System.IO.File]::WriteAllText($simple, "param([string] `$LibPath = (Join-Path `$PSScriptRoot 'lib'))`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        $simpleRun = Invoke-AsTask -Path $simple
        ('METING: dezelfde vorm zonder [CmdletBinding()] onder -File: afsluitcode ' + $simpleRun.ExitCode + ', ' + (Get-ShortLine ($simpleRun.Text -replace '\s+', ' ') 200)) | Out-Host

        $new = Join-Path $workspace 'new-form.ps1'
        [System.IO.File]::WriteAllText($new, "[CmdletBinding()]`r`nparam([string] `$LibPath)`r`nif ([string]::IsNullOrEmpty(`$LibPath)) { `$LibPath = Join-Path `$PSScriptRoot 'lib' }`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        $newRun = Invoke-AsTask -Path $new
        Assert-Equal 0 $newRun.ExitCode ('de vorm met de standaard in het lichaam eindigt met afsluitcode 0: ' + (Get-ShortLine ($newRun.Text -replace '\s+', ' ') 200))
        $printed = ([string] $newRun.Lines[0]).Substring('LibPath='.Length)
        Assert-Equal 'lib' (Split-Path -Leaf $printed) 'en vult de map lib in'
        Assert-True (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $printed) 'new-form.ps1') -PathType Leaf) 'naast het script zelf'
        $given = Invoke-AsTask -Path $new -Arguments '-LibPath C:\opgegeven'
        Assert-Equal 'LibPath=C:\opgegeven' ([string] $given.Lines[0]) 'een opgegeven waarde blijft gelden'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Write-TestSummary
