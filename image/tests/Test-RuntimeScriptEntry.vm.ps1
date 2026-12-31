Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# Hoe een script van de VM start. De taak RISE First Boot, Run Command en de extensies starten een RISE-script met de call-operator en niet met -File: onder een gehandhaafde beleidslaag start een nieuwe
# powershell.exe in Constrained Language Mode, -File dot-sourcet het script ('dot-sourced', Learn: about_PowerShell_exe) en PowerShell laat een script dat het beleid vertrouwt (FullLanguage) niet in zo'n sessie
# dot-sourcen: 'Cannot dot-source this command because it was defined in a different language mode' (gemeten door core op 2026.12.5, 25 december 2026: afsluitcode 1 en geen uitvoer; zie New-RiseScriptCommandText in RiseVm.psm1).
# Deze toets bewaakt drie dingen:
#   1. de opdrachtregel die New-RiseScriptCommandLine maakt (de actie van de taak) doet echt wat ze moet, als een ruwe opdrachtregel zoals de Taakplanner ze geeft: de afsluitcode van het script komt terug, een fout of een
#      syntaxfout in het script is afsluitcode 1 (zonder try/catch gaf een syntaxfout afsluitcode 0), een pad met spaties en een apostrof werkt, en dit geldt ook in een sessie in Constrained Language Mode (nagebootst);
#   2. de taak RISE First Boot gebruikt die opdrachtregel;
#   3. geen enkel bestand dat een opdrachtregel voor een RISE-script beschrijft (de modules en scripts van de payload, de README's) noemt nog powershell.exe met -File voor een RISE-script.
# NIET GEMETEN: een echte gehandhaafde beleidslaag. De runner van GitHub kan App Control alleen in audit zetten en daar verandert PowerShell niets aan de taalmodus; de Constrained Language Mode van deze toets is nagebootst
# ($ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage') en kent het verschil tussen een script dat het beleid vertrouwt en een script dat het niet vertrouwt niet.
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

# Start powershell.exe met een ruwe opdrachtregel (zoals de Taakplanner) en geeft de afsluitcode en de uitvoer.
function Invoke-RawPowerShell {
    param([Parameter(Mandatory)][string] $Arguments, [int] $TimeoutSeconds = 120)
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
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { $null = $_ }
        throw 'powershell-timeout'
    }
    $process.WaitForExit()
    $exitCode = [int] $process.ExitCode
    $text = [string] $standardOutput.Result
    $errorText = [string] $standardError.Result
    $process.Dispose()
    return [pscustomobject]@{ ExitCode = $exitCode; Text = $text; Error = $errorText }
}

Invoke-ImageTest -Name 'Opdrachtregel: de tekst en de argumenten van een script dat met de call-operator start' -Action {
    # De vaste tekst van de afhandeling van een fout die het script zelf niet afving: een regel 'FOUT: <bericht>' (ASCII, op een regel, hoogstens 500 tekens) en afsluitcode 1.
    $handler = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
    Assert-Equal ('try { & ''C:\RISE\bin\first-boot.ps1'' -Apply; exit $LASTEXITCODE } ' + $handler) (New-RiseScriptCommandText -ScriptPath 'C:\RISE\bin\first-boot.ps1' -ScriptArguments '-Apply') 'met argumenten'
    Assert-Equal ('try { & ''C:\RISE\bin\probe.ps1''; exit $LASTEXITCODE } ' + $handler) (New-RiseScriptCommandText -ScriptPath 'C:\RISE\bin\probe.ps1') 'zonder argumenten'
    Assert-Equal ('try { & ''C:\RISE\bin\probe.ps1''; exit $LASTEXITCODE } ' + $handler) (New-RiseScriptCommandText -ScriptPath 'C:\RISE\bin\probe.ps1' -ScriptArguments '  ') 'witruimte telt niet als argument'
    Assert-Equal ('try { & ''C:\Map met spatie\o''''brien\x.ps1'' -A 1; exit $LASTEXITCODE } ' + $handler) (New-RiseScriptCommandText -ScriptPath 'C:\Map met spatie\o''brien\x.ps1' -ScriptArguments '-A 1') 'een apostrof in het pad wordt verdubbeld'
    Assert-Equal ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply; exit $LASTEXITCODE } ' + $handler + '"') (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\first-boot.ps1' -ScriptArguments '-Apply') 'de argumenten van powershell.exe'
    Assert-True (-not (New-RiseScriptCommandText -ScriptPath 'C:\RISE\bin\probe.ps1').Contains('"')) 'de tekst heeft geen dubbel aanhalingsteken (het geheel staat tussen dubbele aanhalingstekens)'
    foreach ($bad in 'C:\a"b.ps1', "C:\a`r`nb.ps1") {
        $failed = $false
        try { [void] (New-RiseScriptCommandText -ScriptPath $bad) } catch { $failed = ([string] $_.Exception.Message) -ceq 'script-path-invalid' }
        Assert-True $failed 'een dubbel aanhalingsteken of een regeleinde in het pad wordt geweigerd'
    }
    foreach ($bad in '-Mode "x"', "-Mode x`r`n-Apply") {
        $failed = $false
        try { [void] (New-RiseScriptCommandText -ScriptPath 'C:\RISE\bin\probe.ps1' -ScriptArguments $bad) } catch { $failed = ([string] $_.Exception.Message) -ceq 'script-arguments-invalid' }
        Assert-True $failed 'een dubbel aanhalingsteken of een regeleinde in de argumenten wordt geweigerd'
    }
}

Invoke-ImageTest -Name 'Opdrachtregel: een ruwe opdrachtregel (zoals de Taakplanner) geeft de afsluitcode van het script terug, ook in Constrained Language Mode (nagebootst)' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $folder = Join-Path $workspace 'map met spatie en o''brien'
        [void] (New-Item -ItemType Directory -Path $folder -Force)
        $stub = Join-Path $folder 'stub.ps1'
        # Een script zoals die van de VM: [CmdletBinding()], parameters, uitvoer en een eigen afsluitcode.
        [IO.File]::WriteAllText($stub, "[CmdletBinding()]`r`nparam([string] `$Mode = 'ok', [switch] `$Apply)`r`nWrite-Output ('mode=' + `$Mode + ' apply=' + [bool] `$Apply + ' root=' + `$PSScriptRoot)`r`nswitch (`$Mode) {`r`n    'exit7' { exit 7 }`r`n    'exit1' { exit 1 }`r`n    'throw' { throw 'boem' }`r`n    'long' { throw ('x' * 2000) }`r`n    'accent' { throw ('caf' + [char] 0xE9 + [char] 13 + [char] 10 + 'twee') }`r`n    default { }`r`n}`r`n", [Text.Encoding]::ASCII)
        $broken = Join-Path $folder 'broken.ps1'
        [IO.File]::WriteAllText($broken, "param([string] `$Mode = 'x')`r`nthis is not valid powershell {{{ (`r`n", [Text.Encoding]::ASCII)
        # Een script dat zonder eigen exit eindigt na een programma dat het startte.
        $leak = Join-Path $folder 'leak.ps1'
        [IO.File]::WriteAllText($leak, "& cmd.exe /c 'exit 5'`r`nWrite-Output 'klaar'`r`n", [Text.Encoding]::ASCII)
        $missing = Join-Path $folder 'ontbreekt.ps1'
        $cases = @(
            @{ Name = 'afsluitcode 7'; Path = $stub; Arguments = '-Mode exit7 -Apply'; Exit = 7; Output = 'mode=exit7 apply=True'; Root = $true },
            @{ Name = 'afsluitcode 1'; Path = $stub; Arguments = '-Mode exit1'; Exit = 1; Output = 'mode=exit1 apply=False'; Root = $true },
            @{ Name = 'klaar zonder afsluitcode'; Path = $stub; Arguments = '-Apply'; Exit = 0; Output = 'mode=ok apply=True'; Root = $true },
            @{ Name = 'een uitzondering in het script'; Path = $stub; Arguments = '-Mode throw'; Exit = 1; Output = 'FOUT: boem'; Root = $false },
            @{ Name = 'een bericht van meer dan 500 tekens'; Path = $stub; Arguments = '-Mode long'; Exit = 1; Output = ('FOUT: ' + ('x' * 500)); Root = $false },
            @{ Name = 'een bericht met een teken buiten ASCII en een regeleinde'; Path = $stub; Arguments = '-Mode accent'; Exit = 1; Output = 'FOUT: caf? twee'; Root = $false },
            @{ Name = 'een syntaxfout in het script (zonder try/catch is dat afsluitcode 0)'; Path = $broken; Arguments = ''; Exit = 1; Output = 'FOUT: '; Root = $false },
            @{ Name = 'een script dat ontbreekt'; Path = $missing; Arguments = ''; Exit = 1; Output = 'FOUT: '; Root = $false },
            @{ Name = 'een script dat zonder exit eindigt geeft de laatste afsluitcode van een programma door (met -File zou dat 0 zijn: elk script van de VM eindigt daarom met een eigen exit)'; Path = $leak; Arguments = ''; Exit = 5; Output = 'klaar'; Root = $false }
        )
        foreach ($mode in 'volledig', 'constrained') {
            foreach ($case in $cases) {
                $text = New-RiseScriptCommandText -ScriptPath $case.Path -ScriptArguments $case.Arguments
                $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + $text + '"'
                if ($mode -ceq 'constrained') {
                    $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''; ' + $text + '"'
                }
                $run = Invoke-RawPowerShell -Arguments $arguments
                Assert-Equal $case.Exit $run.ExitCode ($case.Name + ' (' + $mode + '): afsluitcode; uitvoer: ' + ($run.Text -replace '\s+', ' ') + ' ' + ($run.Error -replace '\s+', ' '))
                if ($case.Output.StartsWith('FOUT: ')) {
                    # Een fout die het script niet afving komt als laatste regel op de standaarduitvoer: een regel, alleen ASCII, hoogstens 500 tekens bericht.
                    $line = @($run.Text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -Last 1)[0]
                    Assert-True ($line -cmatch '^FOUT: [\x20-\x7E]{0,500}$') ($case.Name + ' (' + $mode + '): een regel FOUT in ASCII: ' + ($run.Text -replace '\s+', ' '))
                    Assert-True ($line.StartsWith($case.Output)) ($case.Name + ' (' + $mode + '): het bericht: ' + $line)
                    if ($case.Output -ceq 'FOUT: caf? twee') { Assert-Equal 'FOUT: caf? twee' $line 'het regeleinde is een spatie en het teken buiten ASCII een vraagteken' }
                    if ($case.Name -like '*meer dan 500*') { Assert-Equal ($case.Output.Length) $line.Length 'het bericht is op 500 tekens afgekapt' }
                    if ($case.Path -ceq $broken -or $case.Path -ceq $missing) { Assert-True ($line.Contains([IO.Path]::GetFileName($case.Path))) ($case.Name + ' (' + $mode + '): het bericht noemt het script: ' + $line) }
                }
                else {
                    Assert-True ($run.Text.Contains($case.Output)) ($case.Name + ' (' + $mode + '): het script schreef zijn uitvoer: ' + ($run.Text -replace '\s+', ' '))
                }
                # Met de call-operator is $PSScriptRoot gevuld (de map van het script).
                if ($case.Root) { Assert-True ($run.Text.Contains('root=' + $folder)) ($case.Name + ' (' + $mode + '): $PSScriptRoot is gevuld: ' + ($run.Text -replace '\s+', ' ')) }
            }
        }
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Taak: RISE First Boot start first-boot.ps1 met de opdrachtregel van New-RiseScriptCommandLine, nooit met -File' -Action {
    $xmlText = New-RiseFirstBootTaskXml
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($xmlText.Substring($xmlText.IndexOf('<Task')))
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    $arguments = [string] $xml.SelectSingleNode('//t:Exec/t:Arguments', $namespace).InnerText
    Assert-Equal (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\first-boot.ps1' -ScriptArguments '-Apply') $arguments 'de actie is de opdrachtregel van New-RiseScriptCommandLine'
    Assert-True ($arguments -cnotmatch '(?i)(^|\s)-File\b') 'geen -File'
    Assert-True ($arguments.Contains('-Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply;')) 'de call-operator'
    # De tekst na -Command is geldige PowerShell en roept het script aan met de call-operator, niet met een punt.
    $command = $arguments.Substring($arguments.IndexOf('-Command "') + '-Command "'.Length).TrimEnd('"')
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($command, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 @($errors).Count ('de opdracht parseert: ' + $command)
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    Assert-True (@($calls | Where-Object { $_.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand }).Count -eq 1) 'precies een aanroep met de call-operator'
    Assert-True (@($calls | Where-Object { $_.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot }).Count -eq 0) 'geen dot-sourcing'
}

# Elke plek waar de payload of een README een opdrachtregel voor een RISE-script beschrijft: powershell.exe met -File en een RISE-script (of een pad onder C:\RISE) is niet meer toegestaan. De tests, de scripts van
# de pijplijn (image\build) en de hulpmiddelen starten hun eigen scripts op de runner of op een test-VM met -File; dat valt niet onder de gehandhaafde beleidslaag van het image en wordt hier niet gelezen.
Invoke-ImageTest -Name 'Geen opdrachtregel in de payload of de README met powershell.exe -File voor een RISE-script' -Action {
    $imageRoot = Split-Path -Parent $PSScriptRoot
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload') -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1', '.md' })) { [void] $files.Add($file.FullName) }
    foreach ($name in 'README.md', 'AGENTS.md') { [void] $files.Add((Join-Path $imageRoot $name)) }
    [void] $files.Add((Join-Path $imageRoot 'build\vm\Install-FirstBoot.ps1'))
    $names = 'first-boot|apply-profile|acceptance|register-host|probe|update-guard|Install-FirstBootTask|Install-BootCanaryTask|Install-UpdateGuardTask|build-shell|Build-LaunchHelper'
    # powershell.exe, dan alleen opties (met eventueel een waarde, zoals -ExecutionPolicy Bypass), dan -File met een script van het image. Een zin die powershell.exe noemt en elders -File uitlegt, valt hier niet onder.
    $pattern = '(?i)powershell(\.exe)?"?\s+(-[A-Za-z]+(\s+[A-Za-z]+)?\s+)*-File\s+["'']?(C:\\RISE\\|([^\s"'']*\\)?(' + $names + ')\.ps1)'
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($path in $files) {
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) ('het bestand bestaat: ' + $path)
        $number = 0
        foreach ($line in [IO.File]::ReadAllLines($path)) {
            $number++
            if ($line -match $pattern) { [void] $found.Add(($path.Substring($imageRoot.Length + 1)) + ':' + $number + ': ' + $line.Trim().Substring(0, [Math]::Min(140, $line.Trim().Length))) }
        }
    }
    Assert-Equal 0 $found.Count ('een RISE-script start niet met -File (gebruik New-RiseScriptCommandLine / de call-operator): ' + ($found -join ' | '))
    # De regel zelf werkt: bewust slechte regels worden gevonden, de goede vorm en een zin over -File niet.
    foreach ($bad in 'powershell.exe -NoProfile -File C:\RISE\bin\probe.ps1',
        'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\RISE\bin\first-boot.ps1" -Apply',
        'powershell -File register-host.ps1 -RegistrationToken x',
        '"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -File D:\Map\apply-profile.ps1') {
        Assert-True ($bad -match $pattern) ('de controle herkent de oude vorm: ' + $bad)
    }
    foreach ($good in 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\probe.ps1''; exit $LASTEXITCODE } catch { exit 1 }"',
        '& ''C:\RISE\bin\probe.ps1''',
        'Een nieuw `powershell.exe`-proces met `-NoProfile -File C:\RISE\probe.ps1` faalt',
        'pwsh -NoProfile -File image\tests\Run-AllTests.ps1') {
        Assert-True (-not ($good -match $pattern)) ('en laat de goede vorm met rust: ' + $good)
    }
}

Invoke-ImageTest -Name 'Scripts: elk script dat de taak, Run Command of een extensie start eindigt met een eigen exit, en -RegistrationToken heeft geen Validate*-attribuut' -Action {
    $imageRoot = Split-Path -Parent $PSScriptRoot
    $paths = New-Object System.Collections.Generic.List[string]
    [void] $paths.Add((Join-Path $imageRoot 'payload\probe.ps1'))
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload\scripts') -Filter '*.ps1' -File)) { [void] $paths.Add($file.FullName) }
    Assert-True ($paths.Count -ge 6) ('de scripts van de VM zijn gevonden: ' + $paths.Count)
    # Het laatste statement van het script is exit, of een try waarvan het blok en elke catch met exit eindigen.
    $endsWithExit = $null
    $endsWithExit = {
        param($Statements)
        $list = @($Statements)
        if ($list.Count -eq 0) { return $false }
        $last = $list[$list.Count - 1]
        if ($last -is [System.Management.Automation.Language.ExitStatementAst]) { return $true }
        if ($last -is [System.Management.Automation.Language.TryStatementAst]) {
            if (-not (& $endsWithExit $last.Body.Statements)) { return $false }
            foreach ($catchClause in @($last.CatchClauses)) { if (-not (& $endsWithExit $catchClause.Body.Statements)) { return $false } }
            return $true
        }
        return $false
    }
    # De controle zelf werkt: bewust slechte en goede bronnen.
    foreach ($sample in @(
            @{ Source = "Write-Output 1`r`nexit 0"; Expected = $true },
            @{ Source = "try { Write-Output 1; exit 0 } catch { exit 1 }"; Expected = $true },
            @{ Source = "Write-Output 1"; Expected = $false },
            @{ Source = "try { Write-Output 1; exit 0 } catch { Write-Output 2 }"; Expected = $false },
            @{ Source = "exit 0`r`nWrite-Output 1"; Expected = $false })) {
        $sampleTokens = $null
        $sampleErrors = $null
        $sampleAst = [System.Management.Automation.Language.Parser]::ParseInput($sample.Source, [ref] $sampleTokens, [ref] $sampleErrors)
        Assert-Equal $sample.Expected ([bool] (& $endsWithExit $sampleAst.EndBlock.Statements)) ('de controle op een eigen exit: ' + ($sample.Source -replace '\s+', ' '))
    }
    foreach ($path in $paths) {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $errors)
        $name = [IO.Path]::GetFileName($path)
        Assert-Equal 0 @($errors).Count ($name + ' parseert')
        Assert-True (& $endsWithExit $ast.EndBlock.Statements) ($name + ' eindigt niet met een eigen exit: met de call-operator geeft een script zonder exit de laatste afsluitcode van een programma door (-File geeft dan 0)')
    }
    # Een bindingsfout noemt de opgegeven waarde in zijn bericht en de opdrachtregel van de taak schrijft dat bericht: een parameter met een geheim heeft daarom geen Validate*-attribuut.
    $tokens = $null
    $errors = $null
    $register = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $imageRoot 'payload\scripts\register-host.ps1'), [ref] $tokens, [ref] $errors)
    $parameter = @($register.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'RegistrationToken' })
    Assert-Equal 1 $parameter.Count 'register-host.ps1 heeft de parameter RegistrationToken'
    $validators = @($parameter[0].Attributes | Where-Object { $_.TypeName.Name -like 'Validate*' })
    Assert-Equal 0 $validators.Count ('geen Validate*-attribuut op -RegistrationToken: ' + (@($validators | ForEach-Object { $_.TypeName.Name }) -join ', '))
}

Write-TestSummary
