Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, met Windows PowerShell 5.1: de host van de VM. De scripts van de VM draaien daar niet met & of via dot-sourcing maar als eigen proces: de taak
# RISE First Boot start first-boot.ps1 met  powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & 'C:\RISE\bin\first-boot.ps1' -Apply; exit $LASTEXITCODE } catch { ... }"
# (New-RiseScriptCommandLine), Run Command en de extensies starten acceptance.ps1, register-host.ps1 en probe.ps1 op dezelfde manier: met de call-operator en niet met -File, omdat -File het script
# dot-sourcet en een nieuwe powershell.exe onder een gehandhaafd beleid dat in Constrained Language Mode weigert voor een script dat het beleid vertrouwt (core, 25 december 2026, op 2026.12.5; README,
# 'Een script van de VM starten'). Die weigering kan deze runner niet nabootsen (alleen een beleid in audit; er is hier geen gehandhaafd beleid): hij toetst wat een runner wel kan, namelijk
# dat elk script met deze opdrachtregel zijn parameters bindt, zijn eigen eerste regel schrijft en zijn afsluitcode teruggeeft.
# Onder -File (een mens, een oudere opdracht) vult Windows PowerShell 5.1 in een script met [CmdletBinding()] (alle scripts van de VM) $PSScriptRoot pas in het scriptlichaam en nog niet in de standaardwaarden van
# param() (PowerShell/PowerShell #4688). Een standaardwaarde als (Join-Path $PSScriptRoot 'lib') faalt dan voor er een logboek of een staat is: zo schreef de eerste test-VM nooit een
# state\first-boot.json. De gewone toetsen starten de scripts met & of geven -LibPath mee en zagen dit niet.
#
# Deze toets start elk script dat zo kan starten ZOALS DE TAAK DAT DOET, zonder -Apply (een plan: alleen lezen, er wordt niets gewijzigd) en zonder -LibPath, zodat de standaardwaarden werken,
# en legt de afsluitcode en de uitvoer vast (regels METING). Hij eist dat de parameters binden (geen 'Cannot bind argument') en dat het script zijn eigen eerste regel schrijft. Een plan van
# first-boot.ps1 eindigt met afsluitcode 0. Het plan van apply-profile.ps1, prehydrate-firewall.ps1 en register-host.ps1 eindigt op de runner terecht met een eigen FOUT (er is geen profiel en geen eerste start):
# dat bewijst dat het lichaam draait. Voor first-boot.ps1 start hij ook de actie van de taak zelf (de Arguments uit de XML van New-RiseFirstBootTaskXml, zonder -Apply). Controles laten zien dat
# een script met de oude vorm onder -File faalt en met de call-operator werkt, en dat de afsluitcode van het script (7, een uitzondering, een syntaxfout) de afsluitcode van het proces wordt.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Start een powershell.exe met opgegeven argumenten. Geeft de afsluitcode en de uitvoer (standaarduitvoer en foutuitvoer).
function Invoke-PowerShellProcess {
    param([Parameter(Mandatory)][string] $Arguments, [int] $TimeoutSeconds = 240)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $windowsPowerShell
    $start.Arguments = $Arguments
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

# Start een script zoals de taak: de opdrachtregel van New-RiseScriptCommandLine (de call-operator). Met -Form File de oude vorm (-File <pad> <argumenten>), alleen voor de controles.
function Invoke-AsTask {
    param([Parameter(Mandatory)][string] $Path, [string] $Arguments = '', [int] $TimeoutSeconds = 240, [ValidateSet('Command', 'File')][string] $Form = 'Command')
    if ($Form -eq 'File') {
        $line = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Path + '" ' + $Arguments).TrimEnd()
    }
    else {
        $line = New-RiseScriptCommandLine -ScriptPath $Path -ScriptArguments $Arguments
    }
    return Invoke-PowerShellProcess -Arguments $line -TimeoutSeconds $TimeoutSeconds
}

function Get-ShortLine {
    param([string] $Text, [int] $Length = 110)
    $line = ($Text -replace '[^\x20-\x7E]', '?')
    if ($line.Length -gt $Length) { $line = $line.Substring(0, $Length) + '...' }
    return $line
}

# Elk script dat de taak, Run Command of een extensie start en een plan heeft dat alleen leest. Header: de eerste regel die het script zelf schrijft. Exit: de afsluitcodes die op de runner kloppen.
$targets = @(
    @{ Name = 'first-boot.ps1'; Path = 'payload\scripts\first-boot.ps1'; Arguments = ''; Header = '^Plan voor first-boot\.ps1 \('; Exit = @(0) },
    @{ Name = 'Install-FirstBootTask.ps1'; Path = 'payload\scripts\Install-FirstBootTask.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gewijzigd\)\. Met -Apply registreert dit script de taak'; Exit = @(0) },
    @{ Name = 'Install-BootCanaryTask.ps1'; Path = 'payload\scripts\Install-BootCanaryTask.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gewijzigd\)\. Met -Apply registreert dit script de taak'; Exit = @(0) },
    @{ Name = 'Install-UpdateGuardTask.ps1'; Path = 'payload\scripts\Install-UpdateGuardTask.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gewijzigd\)\. Met -Apply registreert dit script de taak'; Exit = @(0) },
    @{ Name = 'update-guard.ps1'; Path = 'payload\scripts\update-guard.ps1'; Arguments = ''; Header = '^update-guard\.ps1 \(plan\)'; Exit = @(0) },
    @{ Name = 'acceptance.ps1'; Path = 'payload\scripts\acceptance.ps1'; Arguments = ''; Header = '^Plan voor acceptance\.ps1 \('; Exit = @(0) },
    @{ Name = 'apply-profile.ps1'; Path = 'payload\scripts\apply-profile.ps1'; Arguments = ''; Header = '^apply-profile\.ps1 \(plan\)'; Exit = @(0, 1) },
    @{ Name = 'prehydrate-firewall.ps1'; Path = 'payload\scripts\prehydrate-firewall.ps1'; Arguments = ''; Header = '^prehydrate-firewall\.ps1 \(plan\)'; Exit = @(0, 1) },
    @{ Name = 'register-host.ps1'; Path = 'payload\scripts\register-host.ps1'; Arguments = '-RegistrationToken plan-token'; Header = '^register-host\.ps1 \(plan\)'; Exit = @(0, 1) },
    @{ Name = 'build-shell.ps1'; Path = 'payload\shell\build-shell.ps1'; Arguments = ''; Header = '^Plan \(er wordt niets gebouwd\)'; Exit = @(0) },
    @{ Name = 'probe.ps1'; Path = 'payload\probe.ps1'; Arguments = ''; Header = '^\{"schema":1,'; Exit = @(0) })

foreach ($target in $targets) {
    Invoke-ImageTest -Name ('Live: ' + $target.Name + ' start met de call-operator zoals de taak en bindt zijn parameters (plan, afsluitcode, eerste regel)') -Action {
        $path = Join-Path $imageRoot $target.Path
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) ('het script bestaat: ' + $target.Path)
        $run = Invoke-AsTask -Path $path -Arguments $target.Arguments
        $first = ''
        if ($run.Lines.Count -gt 0) { $first = [string] $run.Lines[0] }
        ('METING: ' + $target.Name + ' als de taak: afsluitcode ' + $run.ExitCode + ', ' + $run.Lines.Count + ' regels, eerste regel: ' + (Get-ShortLine $first)) | Out-Host
        foreach ($line in @($run.Lines | Select-Object -Skip 1 -First 3)) { ('METING: ' + $target.Name + ': ' + (Get-ShortLine ([string] $line))) | Out-Host }
        if ($run.Error.Trim().Length -gt 0) { ('METING: ' + $target.Name + ' foutuitvoer: ' + (Get-ShortLine ($run.Error -replace '\s+', ' ') 300)) | Out-Host }
        Assert-True (-not $run.TimedOut) ($target.Name + ' kwam binnen de tijd klaar')
        Assert-True ($run.Text -notmatch 'Cannot bind argument') ($target.Name + ' bindt zijn parameters (geen standaardwaarde met $PSScriptRoot in param()): ' + (Get-ShortLine ($run.Text -replace '\s+', ' ') 300))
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

# De actie van de taak zelf: de Arguments uit de XML van New-RiseFirstBootTaskXml, zonder -Apply (een plan: alleen lezen). Zo start de taak first-boot.ps1 bij elke start van de VM.
Invoke-ImageTest -Name 'Live: de actie van de taak RISE First Boot (zonder -Apply) start first-boot.ps1 en geeft zijn afsluitcode terug' -Action {
    $path = Join-Path $imageRoot 'payload\scripts\first-boot.ps1'
    $xmlText = New-RiseFirstBootTaskXml -ScriptPath $path
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($xmlText.Substring($xmlText.IndexOf('<Task')))
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $arguments = [string] $xml.SelectSingleNode('//t:Exec/t:Arguments', $namespace).InnerText
    Assert-True ($arguments.Contains(' -Apply; exit $LASTEXITCODE }')) 'de actie van de taak draagt -Apply'
    Assert-True ($arguments -cnotmatch '(?i)(^|\s)-File\b') 'de actie van de taak gebruikt geen -File'
    $plan = $arguments.Replace(' -Apply; exit $LASTEXITCODE }', '; exit $LASTEXITCODE }')
    Assert-True (-not $plan.Contains('-Apply')) 'het plan heeft geen -Apply'
    $run = Invoke-PowerShellProcess -Arguments $plan
    ('METING: de actie van de taak zonder -Apply: afsluitcode ' + $run.ExitCode + ', ' + $run.Lines.Count + ' regels, eerste regel: ' + (Get-ShortLine ([string] @($run.Lines)[0]))) | Out-Host
    Assert-True (-not $run.TimedOut) 'de actie kwam binnen de tijd klaar'
    Assert-Equal 0 $run.ExitCode ('het plan eindigt met afsluitcode 0: ' + (Get-ShortLine ($run.Text -replace '\s+', ' ') 300))
    Assert-True (([string] @($run.Lines)[0]) -match '^Plan voor first-boot\.ps1 \(') 'first-boot.ps1 schreef zelf zijn eerste regel'
}

# De controles. Zonder deze zou de toets niets bewijzen als Windows PowerShell dit gedrag ooit verandert; dan wijst de melding hier precies aan wat er veranderd is.
#   1. Een script met de oude vorm (een standaardwaarde met $PSScriptRoot in param()) faalt op deze runner onder -File, en werkt met de call-operator; de vorm van de oplossing (de standaard in het lichaam) werkt onder allebei.
#   2. De afsluitcode van het script is de afsluitcode van het proces, en een fout die het script niet afving geeft afsluitcode 1 en een regel FOUT.
# NIET te reproduceren op de runner: de weigering van -File onder een gehandhaafd beleid (een nieuw powershell.exe in Constrained Language Mode tegenover een script dat het beleid vertrouwt): de runner heeft geen
# gehandhaafd beleid, en de taalmodus van een script volgt de sessie zolang er geen beleid is (op deze runner gemeten: een scriptblock uit FullLanguage laat zich in een sessie die op ConstrainedLanguage is gezet gewoon dot-sourcen).
Invoke-ImageTest -Name 'Live: een standaardwaarde met $PSScriptRoot in param() faalt onder -File op deze runner en werkt met de call-operator, en de standaard in het lichaam werkt onder allebei' -Action {
    $workspace = New-TestWorkspace
    try {
        $old = Join-Path $workspace 'old-form.ps1'
        [System.IO.File]::WriteAllText($old, "[CmdletBinding()]`r`nparam([string] `$LibPath = (Join-Path `$PSScriptRoot 'lib'))`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        $oldRun = Invoke-AsTask -Path $old -Form File
        ('METING: de oude vorm onder -File: afsluitcode ' + $oldRun.ExitCode + ', ' + (Get-ShortLine ($oldRun.Text -replace '\s+', ' ') 200)) | Out-Host
        Assert-Equal 1 $oldRun.ExitCode 'de oude vorm eindigt onder -File met afsluitcode 1'
        Assert-True ($oldRun.Text -match "Cannot bind argument to parameter 'Path' because it is an empty string") 'met de fout die de eerste test-VM gaf: $PSScriptRoot is leeg in de standaardwaarden van param()'
        $oldCall = Invoke-AsTask -Path $old
        ('METING: de oude vorm met de call-operator: afsluitcode ' + $oldCall.ExitCode + ', ' + (Get-ShortLine ($oldCall.Text -replace '\s+', ' ') 200)) | Out-Host
        Assert-Equal 0 $oldCall.ExitCode ('de oude vorm werkt met de call-operator: ' + (Get-ShortLine ($oldCall.Text -replace '\s+', ' ') 200))
        Assert-Equal 'lib' (Split-Path -Leaf (([string] $oldCall.Lines[0]).Substring('LibPath='.Length))) 'met de call-operator is $PSScriptRoot gevuld in de standaardwaarden van param()'

        # Zonder [CmdletBinding()] (een eenvoudig script) is $PSScriptRoot wel gevuld: dat is een gemeten detail van Windows PowerShell 5.1 en geen eis. Alle scripts van de VM hebben [CmdletBinding()].
        $simple = Join-Path $workspace 'simple-form.ps1'
        [System.IO.File]::WriteAllText($simple, "param([string] `$LibPath = (Join-Path `$PSScriptRoot 'lib'))`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        $simpleRun = Invoke-AsTask -Path $simple -Form File
        ('METING: dezelfde vorm zonder [CmdletBinding()] onder -File: afsluitcode ' + $simpleRun.ExitCode + ', ' + (Get-ShortLine ($simpleRun.Text -replace '\s+', ' ') 200)) | Out-Host

        $new = Join-Path $workspace 'new-form.ps1'
        [System.IO.File]::WriteAllText($new, "[CmdletBinding()]`r`nparam([string] `$LibPath)`r`nif ([string]::IsNullOrEmpty(`$LibPath)) { `$LibPath = Join-Path `$PSScriptRoot 'lib' }`r`nWrite-Output ('LibPath=' + `$LibPath)`r`n")
        foreach ($form in 'Command', 'File') {
            $newRun = Invoke-AsTask -Path $new -Form $form
            Assert-Equal 0 $newRun.ExitCode ('de vorm met de standaard in het lichaam eindigt met afsluitcode 0 (' + $form + '): ' + (Get-ShortLine ($newRun.Text -replace '\s+', ' ') 200))
            $printed = ([string] $newRun.Lines[0]).Substring('LibPath='.Length)
            Assert-Equal 'lib' (Split-Path -Leaf $printed) ('en vult de map lib in (' + $form + ')')
            Assert-True (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $printed) 'new-form.ps1') -PathType Leaf) ('naast het script zelf (' + $form + ')')
            $given = Invoke-AsTask -Path $new -Arguments '-LibPath C:\opgegeven' -Form $form
            Assert-Equal 'LibPath=C:\opgegeven' ([string] $given.Lines[0]) ('een opgegeven waarde blijft gelden (' + $form + ')')
        }
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Live: de afsluitcode van het script is de afsluitcode van het proces, en een fout die het script niet afving geeft afsluitcode 1 en een regel FOUT' -Action {
    $workspace = New-TestWorkspace
    try {
        $stub = Join-Path $workspace 'stub.ps1'
        [System.IO.File]::WriteAllText($stub, "[CmdletBinding()]`r`nparam([string] `$Mode = 'ok')`r`nswitch (`$Mode) {`r`n    'exit7' { exit 7 }`r`n    'throw' { throw 'boem' }`r`n    default { Write-Output 'klaar' }`r`n}`r`n")
        $broken = Join-Path $workspace 'broken.ps1'
        [System.IO.File]::WriteAllText($broken, "param([string] `$Mode = 'x')`r`nthis is not valid powershell {{{ (`r`n")
        $leak = Join-Path $workspace 'leak.ps1'
        [System.IO.File]::WriteAllText($leak, "& cmd.exe /c 'exit 5'`r`nWrite-Output 'klaar'`r`n")
        $cases = @(
            @{ Name = 'exit 7'; Path = $stub; Arguments = '-Mode exit7'; Exit = 7; Match = $null },
            @{ Name = 'klaar zonder exit'; Path = $stub; Arguments = ''; Exit = 0; Match = $null },
            @{ Name = 'een uitzondering'; Path = $stub; Arguments = '-Mode throw'; Exit = 1; Match = '^FOUT: boem$' },
            @{ Name = 'een syntaxfout'; Path = $broken; Arguments = ''; Exit = 1; Match = '^FOUT: .*broken\.ps1' },
            @{ Name = 'een script dat ontbreekt'; Path = (Join-Path $workspace 'ontbreekt.ps1'); Arguments = ''; Exit = 1; Match = '^FOUT: .*ontbreekt\.ps1' },
            @{ Name = 'zonder exit na een programma met afsluitcode 5 (met -File zou dat 0 zijn)'; Path = $leak; Arguments = ''; Exit = 5; Match = $null })
        foreach ($case in $cases) {
            $run = Invoke-AsTask -Path $case.Path -Arguments $case.Arguments
            $last = ''
            if ($run.Lines.Count -gt 0) { $last = [string] $run.Lines[$run.Lines.Count - 1] }
            ('METING: ' + $case.Name + ': afsluitcode ' + $run.ExitCode + ', laatste regel: ' + (Get-ShortLine $last 200)) | Out-Host
            Assert-Equal $case.Exit $run.ExitCode ($case.Name + ': afsluitcode; uitvoer: ' + (Get-ShortLine ($run.Text -replace '\s+', ' ') 300))
            if ($null -ne $case.Match) { Assert-True ($last -match $case.Match) ($case.Name + ': de laatste regel: ' + (Get-ShortLine $last 300)) }
        }
        # De vergelijking met -File (alleen een METING): -File geeft een script zonder exit afsluitcode 0 en geeft de foutuitvoer van een uitzondering, geen regel FOUT.
        $fileLeak = Invoke-AsTask -Path $leak -Form File
        ('METING: zonder exit na een programma met afsluitcode 5, onder -File: afsluitcode ' + $fileLeak.ExitCode) | Out-Host
        $fileThrow = Invoke-AsTask -Path $stub -Arguments '-Mode throw' -Form File
        ('METING: een uitzondering onder -File: afsluitcode ' + $fileThrow.ExitCode + ', ' + (Get-ShortLine ($fileThrow.Text -replace '\s+', ' ') 160)) | Out-Host
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Write-TestSummary
