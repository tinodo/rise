Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

$shellDirectory = Join-Path $script:RuntimePayload 'shell'
$buildScript = Join-Path $shellDirectory 'build-shell.ps1'
$sourceFile = Join-Path $shellDirectory 'RiseShell.cs'
$workspace = New-RuntimeWorkspace
$buildResult = $null

# Start RiseShell.exe met argumenten, nooit zonder argumenten: dan opent de balk. Geeft afsluitcode en uitvoer.
function Invoke-Shell {
    param([Parameter(Mandatory)][string] $Exe, [Parameter(Mandatory)][string[]] $Arguments)
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $Exe
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($argument in $Arguments) {
        if ($argument -match '[\s"]' -or $argument -eq '') { [void] $parts.Add('"' + $argument.Replace('"', '\"') + '"') } else { [void] $parts.Add($argument) }
    }
    $info.Arguments = ($parts.ToArray() -join ' ')
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($info)
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(60000)) {
        try { $process.Kill() } catch { Write-Verbose 'proces niet te stoppen' }
        throw 'shell-timeout'
    }
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = ($stdout.Result).Trim(); Error = ($stderr.Result).Trim() }
}

function New-ShellRoot {
    $root = Join-Path $workspace ('root-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    foreach ($directory in 'state', 'policy', 'packs\rise-testapp', 'packs\rise-matlab') { New-Item -ItemType Directory -Path (Join-Path $root $directory) -Force | Out-Null }
    [IO.File]::WriteAllText((Join-Path $root 'state\profile.json'), [IO.File]::ReadAllText((Join-Path $script:RuntimeExamples 'profile.sample.json')))
    [IO.File]::WriteAllText((Join-Path $root 'policy\ceiling.json'), '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]},{"name":"rise-matlab","apps":["matlab","matlab-doc"]}],"sites":["exam.example.nl","docs.example.nl"]}')
    [IO.File]::WriteAllText((Join-Path $root 'packs\rise-testapp\pack.json'), '{"schemaVersion":1,"name":"rise-testapp","displayName":"RISE testapplicatie","publisher":"RISE","version":"1.0.0","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Testapplicatie","arguments":["--vast","met spatie"]}],"canExecuteCode":false,"updatesDisabled":true}')
    [IO.File]::WriteAllText((Join-Path $root 'packs\rise-matlab\pack.json'), '{"schemaVersion":1,"name":"rise-matlab","displayName":"MATLAB","publisher":"RISE","version":"1.0.0","installDir":"C:\\Program Files\\MATLAB","startFiles":[{"id":"matlab","path":"bin\\matlab.exe","displayName":"MATLAB"},{"id":"matlab-doc","path":"help\\doc.exe","displayName":"Documentatie"}],"canExecuteCode":true,"updatesDisabled":true}')
    return $root
}

function Set-RootFile {
    param([string] $Root, [string] $Relative, [string] $Text)
    [IO.File]::WriteAllText((Join-Path $Root $Relative), $Text)
}

try {
    $outputDirectory = Join-Path $workspace 'uitvoer'

    Invoke-ImageTest -Name 'Bron: ASCII, geen WebView, geen extra assemblies en alleen vaste startbestanden' -Action {
        $bytes = [IO.File]::ReadAllBytes($sourceFile)
        foreach ($byte in $bytes) { Assert-True ($byte -le 127) 'RiseShell.cs bevat alleen ASCII' }
        $text = [IO.File]::ReadAllText($sourceFile)
        $code = (($text -split "`r?`n") | Where-Object { $_.TrimStart() -notlike '//*' }) -join "`n"
        Assert-True ($code -notmatch '(?i)WebBrowser|WebView|WebClient|HttpClient|HttpWebRequest|Assembly\.(Load|LoadFrom|LoadFile)|LoadLibrary|cmd\.exe|powershell') 'geen browser, geen netwerk, geen assembly laden, geen scripthost'
        # ShellExecute alleen voor de vaste hulpmiddelen voor toegankelijkheid (uiAccess): alle andere programma's met CreateProcess.
        $shellExecute = [regex]::Matches($text, '\bUseShellExecute\s*=\s*([^;]+);')
        Assert-Equal 1 $shellExecute.Count 'een plek waar UseShellExecute wordt gezet'
        Assert-Equal 'app.Accessibility' $shellExecute[0].Groups[1].Value.Trim() 'ShellExecute alleen voor een hulpmiddel'
        Assert-Equal 1 ([regex]::Matches($text, '\bAccessibility\s*=\s*true').Count) 'een plek die een hulpmiddel maakt'
        Assert-True ($text -match '(?s)if \(!result\.Ok\)\s*\{[^}]*if \(Environment\.UserInteractive\)\s*\{\s*MessageBox\.Show\(') 'de melding over een ongeldig profiel is alleen in een interactieve sessie (anders geeft MessageBox een uitzondering en crasht de shell in sessie 0)'
        Assert-Equal 1 ([regex]::Matches($text, 'Process\.Start\(').Count) 'een plek waar een programma start'
        Assert-True ($text -match 'new ProcessStartInfo\(app\.FullPath\)') 'het pad komt uit het pakket'
        Assert-True ($text -match 'info\.Arguments = JoinArguments\(app\.Arguments\)') 'de argumenten komen uit het pakket'
        $usings = @([regex]::Matches($text, '(?m)^using (System[A-Za-z.]*);') | ForEach-Object { $_.Groups[1].Value })
        Assert-True ($usings.Count -ge 5) 'using-regels gevonden'
        foreach ($using in $usings) { Assert-True ($using -like 'System*') "alleen System-namespaces: $using" }
        Assert-True ($text -match '(?m)^namespace Rise\.Shell') 'eigen namespace'
        Assert-True ($text -notmatch 'GetCommandLineArgs|Environment\.CommandLine') 'argumenten van de opdrachtregel komen niet bij de applicaties'
        Assert-True ($text -match 'FileMode\.CreateNew' -and $text -notmatch 'FileMode\.(Create|OpenOrCreate|Truncate|Append)\b') '--privileges overschrijft nooit een bestand'
        Assert-Equal 1 ([regex]::Matches($text, 'new FileStream\(path, FileMode\.CreateNew').Count) 'een plek waar de shell een bestand schrijft'
    }

    Invoke-ImageTest -Name 'build-shell: het plan bouwt niets' -Action {
        $plan = @(& $buildScript -OutputDirectory $outputDirectory)
        $planText = $plan -join "`n"
        Assert-True ($planText -match 'Plan \(er wordt niets gebouwd\)') 'het is een plan'
        Assert-True ($planText -match 'csc\.exe') 'noemt de compiler'
        Assert-True ($planText -match '/target:winexe') 'WinForms zonder console'
        Assert-True ($planText -match '/warnaserror\+') 'waarschuwingen zijn fouten'
        Assert-True ($planText -match 'Framework64\\v4\.0\.30319') 'de compiler uit Windows zelf'
        Assert-True ($planText -match [regex]::Escape((Join-Path $outputDirectory 'RiseShell.exe'))) 'noemt de uitvoer'
        Assert-True (-not (Test-Path -LiteralPath $outputDirectory)) 'er is niets aangemaakt'
        $default = @(& $buildScript) -join "`n"
        Assert-True ($default -match 'Program Files\\RISE\\Shell\\RiseShell\.exe') 'de standaarduitvoer op de VM'
    }

    Invoke-ImageTest -Name 'build-shell: -Apply compileert de shell echt en geeft pad en sha256' -Action {
        $result = & $buildScript -OutputDirectory $outputDirectory -Apply
        $script:buildResult = $result
        Assert-Equal (Join-Path $outputDirectory 'RiseShell.exe') $result.Path 'pad'
        Assert-True (Test-Path -LiteralPath $result.Path -PathType Leaf) 'RiseShell.exe bestaat'
        Assert-Equal (Get-FileHash -LiteralPath $result.Path -Algorithm SHA256).Hash.ToLowerInvariant() $result.Sha256 'sha256 klopt met het bestand'
        $header = [IO.File]::ReadAllBytes($result.Path)[0..1]
        Assert-True ($header[0] -eq 0x4D -and $header[1] -eq 0x5A) 'een programma (MZ)'
        Assert-Equal 1 @(Get-ChildItem -LiteralPath $outputDirectory).Count 'alleen RiseShell.exe in de uitvoermap'
        $broken = Join-Path $workspace 'kapot.cs'
        [IO.File]::WriteAllText($broken, 'class Kapot {')
        Assert-Throws { & $buildScript -OutputDirectory (Join-Path $workspace 'kapot') -SourcePath $broken -Apply } 'csc\.exe is mislukt|afsluitcode' 'een bronfout stopt de build'
    }

    $exe = (Join-Path $outputDirectory 'RiseShell.exe')

    Invoke-ImageTest -Name 'Shell --validate: het voorbeeldprofiel met een testpakket is geldig' -Action {
        $root = New-ShellRoot
        $result = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
        Assert-Equal 0 $result.ExitCode ('afsluitcode: ' + $result.Output + $result.Error)
        Assert-Equal 'OK profile=exam-sample apps=1' $result.Output 'uitvoer'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"twee","packs":["rise-testapp","rise-matlab"],"apps":["rise-testapp","matlab","matlab-doc"],"sites":[]}'
        $two = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
        Assert-Equal 'OK profile=twee apps=3' $two.Output 'drie applicaties uit twee pakketten'
        $bom = New-Object System.Text.UTF8Encoding($true)
        [IO.File]::WriteAllText((Join-Path $root 'state\profile.json'), '{"schemaVersion":1,"profileId":"bom","packs":[],"apps":[],"sites":[]}', $bom)
        Assert-Equal 'OK profile=bom apps=0' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'een BOM is geen probleem'
    }

    Invoke-ImageTest -Name 'Shell --validate: elk ongeldig bestand geeft FAIL met een korte code en afsluitcode 1' -Action {
        $cases = @(
            @{ Name = 'profiel ontbreekt'; File = 'state\profile.json'; Text = $null; Expect = 'FAIL profile-missing' },
            @{ Name = 'profiel is geen JSON'; File = 'state\profile.json'; Text = '{ kapot'; Expect = 'FAIL profile-json' },
            @{ Name = 'profiel met dubbele sleutel'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}'; Expect = 'FAIL profile-json' },
            @{ Name = 'profiel met komma aan het eind'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],}'; Expect = 'FAIL profile-json' },
            @{ Name = 'profiel met opmerking'; File = 'state\profile.json'; Text = '{"schemaVersion":1,/* x */"profileId":"x","packs":[],"apps":[],"sites":[]}'; Expect = 'FAIL profile-json' },
            @{ Name = 'profiel is een lijst'; File = 'state\profile.json'; Text = '[1,2]'; Expect = 'FAIL profile-json' },
            @{ Name = 'website buiten het plafond'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["evil.example.org"]}'; Expect = 'FAIL site-outside-ceiling' },
            @{ Name = 'startpagina buiten de websites van het profiel'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}'; Expect = 'FAIL start-page-outside-sites' },
            @{ Name = 'startpagina zonder https'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"],"startPage":"http://exam.example.nl/"}'; Expect = 'FAIL start-page' },
            @{ Name = 'pakket buiten het plafond'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-ander"],"apps":[],"sites":[]}'; Expect = 'FAIL pack-outside-ceiling' },
            @{ Name = 'applicatie buiten het plafond'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["calc"],"sites":[]}'; Expect = 'FAIL app-outside-ceiling' },
            @{ Name = 'applicatie zonder haar pakket in het profiel'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["matlab"],"sites":[]}'; Expect = 'FAIL app-pack-missing' },
            @{ Name = 'argumenten in het profiel'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"arguments":["/c","calc"]}'; Expect = 'FAIL argument-property' },
            @{ Name = 'pad in het profiel'; File = 'state\profile.json'; Text = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"path":"C:\\Windows\\System32\\cmd.exe"}'; Expect = 'FAIL unknown-property' },
            @{ Name = 'schemaversie 2'; File = 'state\profile.json'; Text = '{"schemaVersion":2,"profileId":"x","packs":[],"apps":[],"sites":[]}'; Expect = 'FAIL schema-version' },
            @{ Name = 'schemaversie als tekst'; File = 'state\profile.json'; Text = '{"schemaVersion":"1","profileId":"x","packs":[],"apps":[],"sites":[]}'; Expect = 'FAIL schema-version' },
            @{ Name = 'plafond ontbreekt'; File = 'policy\ceiling.json'; Text = $null; Expect = 'FAIL ceiling-missing' },
            @{ Name = 'plafond is geen JSON'; File = 'policy\ceiling.json'; Text = 'nee'; Expect = 'FAIL ceiling-json' },
            @{ Name = 'plafond met een onbekende eigenschap'; File = 'policy\ceiling.json'; Text = '{"schemaVersion":1,"packs":[],"sites":[],"extra":1}'; Expect = 'FAIL ceiling-invalid' },
            @{ Name = 'pakketbeschrijving ontbreekt'; File = 'packs\rise-testapp\pack.json'; Text = $null; Expect = 'FAIL pack-missing' },
            @{ Name = 'pakketbeschrijving is geen JSON'; File = 'packs\rise-testapp\pack.json'; Text = '{'; Expect = 'FAIL pack-json' },
            @{ Name = 'installatie buiten Program Files'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Temp\\app","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-install-dir' },
            @{ Name = 'startbestand wijst naar buiten de installatiemap'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"..\\..\\Windows\\System32\\cmd.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-start-path' },
            @{ Name = 'startbestand met een absoluut pad'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"C:\\Windows\\System32\\cmd.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-start-path' },
            @{ Name = 'pakketnaam wijkt af'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-ander","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-name' },
            @{ Name = 'dubbel id in het pakket'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"a.exe","displayName":"x"},{"id":"rise-testapp","path":"b.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-start-id' },
            @{ Name = 'argument dat geen tekst is'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"a.exe","displayName":"x","arguments":[1]}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL pack-invalid-start-args' },
            @{ Name = 'applicatie staat niet in het pakket'; File = 'packs\rise-testapp\pack.json'; Text = '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"andere-app","path":"a.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'; Expect = 'FAIL app-not-in-pack' }
        )
        foreach ($case in $cases) {
            $root = New-ShellRoot
            if ($null -eq $case.Text) { Remove-Item -LiteralPath (Join-Path $root $case.File) } else { Set-RootFile $root $case.File $case.Text }
            $result = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
            Assert-Equal 1 $result.ExitCode ($case.Name + ': afsluitcode 1 (' + $result.Output + ')')
            Assert-Equal $case.Expect $result.Output ($case.Name + ': uitvoer')
        }
        $missing = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', (Join-Path $workspace 'bestaat-niet'))
        Assert-Equal 1 $missing.ExitCode 'een lege map'
        Assert-Equal 'FAIL profile-missing,ceiling-missing' $missing.Output 'beide bestanden ontbreken'
    }

    Invoke-ImageTest -Name 'Shell --validate --check-files: het startbestand moet bestaan' -Action {
        $root = New-ShellRoot
        $without = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
        Assert-Equal 0 $without.ExitCode 'zonder --check-files telt het bestand niet mee'
        $with = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root, '--check-files')
        Assert-Equal 1 $with.ExitCode 'het testprogramma bestaat niet op deze machine'
        Assert-Equal 'FAIL start-file-missing' $with.Output 'code'
        $defender = Join-Path $env:ProgramW6432 'Windows Defender\MpCmdRun.exe'
        if (Test-Path -LiteralPath $defender -PathType Leaf) {
            Set-RootFile $root 'packs\rise-testapp\pack.json' '{"schemaVersion":1,"name":"rise-testapp","displayName":"Defender","publisher":"x","version":"1","installDir":"C:\\Program Files\\Windows Defender","startFiles":[{"id":"rise-testapp","path":"MpCmdRun.exe","displayName":"Defender"}],"canExecuteCode":false,"updatesDisabled":true}'
            $real = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root, '--check-files')
            Assert-Equal 0 $real.ExitCode ('een bestaand startbestand: ' + $real.Output)
        }
        else {
            'overgeslagen: Windows Defender staat niet op deze machine' | Out-Host
        }
    }

    Invoke-ImageTest -Name 'Shell: verkeerd gebruik geeft afsluitcode 2 (zonder de balk te openen)' -Action {
        foreach ($arguments in @(@('extra'), @('--validate', 'extra'), @('--validate', '--root'), @('--root', 'C:\x'), @('--validate', '--bogus'),
                @('/validate'), @('--VALIDATE'), @('--validate', '--check-files', 'x'), @('-validate'), @('--validate', '--root', 'a', 'b'),
                @('--privileges'), @('--privileges', 'relatief.txt'), @('--privileges', 'C:\x.txt', 'extra'), @('--PRIVILEGES', 'C:\x.txt'),
                @('--privileges', ('C:\' + ('a' * 300))), @('--validate', '--privileges', 'C:\x.txt'))) {
            $result = Invoke-Shell -Exe $exe -Arguments $arguments
            Assert-Equal 2 $result.ExitCode ('afsluitcode 2 voor: ' + ($arguments -join ' '))
            Assert-Equal '' $result.Output ('geen uitvoer voor: ' + ($arguments -join ' '))
        }
    }

    Invoke-ImageTest -Name 'Shell --privileges: schrijft de rechten van het eigen token naar een nieuw bestand, zoals whoami /priv' -Action {
        $file = Join-Path $workspace ('rechten-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
        $result = Invoke-Shell -Exe $exe -Arguments @('--privileges', $file)
        Assert-Equal 0 $result.ExitCode ('afsluitcode: ' + $result.Output + $result.Error)
        Assert-Equal '' $result.Output 'geen uitvoer'
        $text = [IO.File]::ReadAllText($file)
        Assert-True ($text -cmatch '\A[\x0d\x0a\x20-\x7e]+\z') 'ASCII'
        Assert-True ($text.EndsWith("END`r`n")) 'de slotregel'
        $lines = @([IO.File]::ReadAllLines($file))
        Assert-Equal 'RISE-PRIVILEGES 1' $lines[0] 'de kop'
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        try { $ownSid = $identity.User.Value } finally { $identity.Dispose() }
        Assert-Equal ('sid=' + $ownSid) $lines[1] 'de SID van de gebruiker van het token'
        $names = @($lines[2..($lines.Count - 2)])
        Assert-True ($names.Count -ge 1) 'minstens een recht'
        Assert-Equal $names.Count @($names | Select-Object -Unique).Count 'geen dubbele rechten'
        Assert-True ($names -contains 'SeChangeNotifyPrivilege') 'elke gebruiker heeft SeChangeNotifyPrivilege'

        # Dezelfde lijst als whoami /priv voor dit proces (het kindproces erft het token).
        $rows = @(& (Join-Path $env:SystemRoot 'System32\whoami.exe') /priv /fo csv /nh)
        $listed = @($rows | ForEach-Object { ($_ -split '","')[0].Trim('"') } | Where-Object { $_ -cmatch '\ASe[A-Za-z]+Privilege\z' })
        Assert-True ($listed.Count -ge 1) 'whoami /priv toont rechten'
        Assert-Equal (($listed | Sort-Object) -join ',') (($names | Sort-Object) -join ',') 'dezelfde lijst als whoami /priv'

        # De lezer van de aanvalstest accepteert het bestand en weigert het voor een andere gebruiker.
        $report = ConvertFrom-RisePrivilegeReport -Text $text -UserSid $ownSid
        Assert-True $report.Valid ('de lezer: ' + $report.Reason)
        Assert-Equal (($names | Sort-Object) -join ',') (($report.Names | Sort-Object) -join ',') 'de lezer geeft dezelfde namen'
        Assert-Equal 'report-other-user' (ConvertFrom-RisePrivilegeReport -Text $text -UserSid 'S-1-5-18').Reason 'een andere gebruiker'

        # Een bestaand bestand wordt nooit overschreven; een map die niet bestaat geeft afsluitcode 1.
        $again = Invoke-Shell -Exe $exe -Arguments @('--privileges', $file)
        Assert-Equal 1 $again.ExitCode 'een tweede keer: het bestand bestaat al'
        Assert-Equal $text ([IO.File]::ReadAllText($file)) 'het bestand is ongewijzigd'
        $missing = Invoke-Shell -Exe $exe -Arguments @('--privileges', (Join-Path $workspace 'bestaat-niet\rechten.txt'))
        Assert-Equal 1 $missing.ExitCode 'de map bestaat niet'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspace 'bestaat-niet'))) 'de shell maakt geen mappen'
    }

    Invoke-ImageTest -Name 'Shell --validate: Edge is een platformapplicatie met een vast pad, zonder pakket' -Action {
        $edgePath = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
        $root = New-ShellRoot
        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start"}'
        $result = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
        Assert-Equal 0 $result.ExitCode ('een profiel met alleen Edge en een plafond zonder pakketten: ' + $result.Output + $result.Error)
        Assert-Equal 'OK profile=web apps=1' $result.Output 'een applicatie, zonder pakket'
        $files = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root, '--check-files')
        if (Test-Path -LiteralPath $edgePath -PathType Leaf) {
            Assert-Equal 'OK profile=web apps=1' $files.Output 'Edge staat op zijn vaste pad'
        }
        else {
            Assert-Equal 1 $files.ExitCode 'Edge staat niet op deze machine'
            Assert-Equal 'FAIL start-file-missing' $files.Output 'code'
        }

        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"beide","packs":["rise-testapp"],"apps":["rise-testapp","edge"],"sites":["exam.example.nl"]}'
        Assert-Equal 'OK profile=beide apps=2' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'Edge naast de applicatie van een pakket'

        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"zonder","packs":[],"apps":["edge"],"sites":[]}'
        Assert-Equal 'FAIL edge-without-sites' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'Edge zonder websites in het profiel'
        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[],"sites":[]}'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"zonder","packs":[],"apps":["edge"],"sites":[]}'
        Assert-Equal 'FAIL app-outside-ceiling' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'het plafond heeft geen websites: Edge mag niet'
        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["edge"]}],"sites":["exam.example.nl"]}'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}'
        Assert-Equal 'FAIL ceiling-invalid' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'een pakket in het plafond mag het id edge niet gebruiken'
        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}'
        Set-RootFile $root 'packs\rise-testapp\pack.json' '{"schemaVersion":1,"name":"rise-testapp","displayName":"x","publisher":"x","version":"1","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"edge","path":"testapp.exe","displayName":"x"}],"canExecuteCode":false,"updatesDisabled":true}'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[]}'
        Assert-Equal 'FAIL pack-invalid-start-id' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'een pakket mag het id edge niet als startbestand gebruiken'
    }

    Invoke-ImageTest -Name 'Shell en Test-RiseProfile geven hetzelfde oordeel over profielen' -Action {
        $ceiling = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]},{"name":"rise-matlab","apps":["matlab","matlab-doc"]}],"sites":["exam.example.nl","docs.example.nl"]}' | ConvertFrom-Json
        $long = 'a' * 63
        $tooLong = 'a' * 64
        $sites21 = (@(1..21 | ForEach-Object { '"site' + $_ + '.example.nl"' }) -join ',')
        $cases = @(
            @{ Json = '{"schemaVersion":1,"profileId":"exam-sample","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"exam.2026-12_a","packs":["rise-testapp","rise-matlab"],"apps":["rise-testapp","matlab"],"sites":["exam.example.nl","docs.example.nl"]}'; Valid = $true },
            @{ Json = ('{"schemaVersion":1,"profileId":"' + $long + '","packs":[],"apps":[],"sites":[]}'); Valid = $true },
            @{ Json = ('{"schemaVersion":1,"profileId":"' + $tooLong + '","packs":[],"apps":[],"sites":[]}'); Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"exam sample","packs":[],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"-exam","packs":[],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"","packs":[],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp","rise-testapp"],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["Rise-Testapp"],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["ab"],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise_testapp"],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp","rise-testapp"],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["https://exam.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["*.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["Exam.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl."]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl/pad"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl","exam.example.nl"]}'; Valid = $false },
            @{ Json = ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[' + $sites21 + ']}'); Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"arguments":["-x"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"extra":1}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":"rise-testapp","apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"profileId":"x","packs":[],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"Profileid":"x","packs":[],"apps":[],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":["edge"],"sites":["exam.example.nl"]}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp","edge"],"sites":["exam.example.nl"]}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":["edge"],"sites":[]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":["edge","edge"],"sites":["exam.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":["Edge"],"sites":["exam.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":["msedge"],"sites":["exam.example.nl"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/start"}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl"}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl:443/start?a=1#top"}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl","docs.example.nl"],"startPage":"https://docs.example.nl/"}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"http://exam.example.nl/"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://docs.example.nl/"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl:8443/"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://Exam.example.nl/"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/een pad"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl?a=1"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":null}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":""}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":5}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":["https://exam.example.nl/"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startpage":"https://exam.example.nl/"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":"00000000-0000-0000-0000-000000000001"}'; Valid = $true },
            @{ Json = ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":"00000000-0000-0000-0000-0000000000' + 'AB"}'); Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":"contoso.onmicrosoft.com"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":"00000000-0000-0000-0000-00000000000g"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":"{00000000-0000-0000-0000-000000000001}"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":""}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":null}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantId":5}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"tenantid":"00000000-0000-0000-0000-000000000001"}'; Valid = $false },
            @{ Json = ('{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":["exam.example.nl"],"startPage":"https://exam.example.nl/' + ('a' * 2030) + '"}'); Valid = $false },
            # Het profielveld accessibility (een plafond zonder accessibility: aanzetten mag niet, uitzetten en leeg mogen wel).
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{}}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"magnifier":false,"osk":false,"narrator":false}}'; Valid = $true },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"magnifier":true}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"utilman":false}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"sethc":true}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"Osk":false}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":"yes"}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":1}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":null}}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":["osk"]}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":"osk"}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":null}'; Valid = $false },
            @{ Json = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"Accessibility":{"osk":false}}'; Valid = $false }
        )
        $root = New-ShellRoot
        foreach ($case in $cases) {
            Set-RootFile $root 'state\profile.json' $case.Json
            $shellVerdict = (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).ExitCode -eq 0
            $moduleVerdict = [bool] (Test-RiseProfile -Profile ($case.Json | ConvertFrom-Json) -Ceiling $ceiling).Valid
            Assert-Equal $case.Valid $moduleVerdict ('Test-RiseProfile: ' + $case.Json)
            Assert-Equal $case.Valid $shellVerdict ('RiseShell.exe --validate: ' + $case.Json)
        }
    }

    # Het plafond (policy\ceiling.json) heeft sinds Build-Policy het veld accessibility schrijft een eigenschap die de shell eerst niet kende: elke start gaf dan ceiling-invalid, ook voor een profiel
    # zonder accessibility. De shell en Test-RiseProfile geven hier hetzelfde oordeel, met de uitkomst per plafond en per profiel.
    Invoke-ImageTest -Name 'Shell en Test-RiseProfile geven hetzelfde oordeel over een plafond met accessibility en over een profiel dat hulpmiddelen aanzet' -Action {
        $packs = '"packs":[{"name":"rise-testapp","apps":["rise-testapp"]},{"name":"rise-matlab","apps":["matlab","matlab-doc"]}],"sites":["exam.example.nl","docs.example.nl"]'
        $plain = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":["exam.example.nl"]}'
        $cases = @(
            @{ Name = 'plafond met drie hulpmiddelen, profiel zonder accessibility'; Accessibility = '["magnifier","narrator","osk"]'; Profile = $plain; Valid = $true },
            @{ Name = 'plafond met een lege lijst, profiel zonder accessibility'; Accessibility = '[]'; Profile = $plain; Valid = $true },
            @{ Name = 'profiel zet magnifier aan en het plafond noemt het'; Accessibility = '["magnifier"]'; Profile = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"magnifier":true}}'; Valid = $true },
            @{ Name = 'profiel zet alles aan en het plafond noemt alles'; Accessibility = '["magnifier","narrator","osk"]'; Profile = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":true,"magnifier":true,"narrator":true}}'; Valid = $true },
            @{ Name = 'profiel zet een hulpmiddel uit dat het plafond niet noemt'; Accessibility = '["magnifier"]'; Profile = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"magnifier":true,"osk":false}}'; Valid = $true },
            @{ Name = 'profiel zet osk aan maar het plafond noemt alleen magnifier'; Accessibility = '["magnifier"]'; Profile = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":true}}'; Valid = $false },
            @{ Name = 'profiel zet narrator aan, plafond met een lege lijst'; Accessibility = '[]'; Profile = '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"narrator":true}}'; Valid = $false },
            @{ Name = 'plafond noemt utilman'; Accessibility = '["utilman"]'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond noemt sethc'; Accessibility = '["osk","sethc"]'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met een dubbel hulpmiddel'; Accessibility = '["osk","osk"]'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met vier hulpmiddelen'; Accessibility = '["magnifier","narrator","osk","osk"]'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met een hoofdletter'; Accessibility = '["Osk"]'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met een tekst in plaats van een lijst'; Accessibility = '"osk"'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met een object in plaats van een lijst'; Accessibility = '{"osk":true}'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met null'; Accessibility = 'null'; Profile = $plain; Valid = $false },
            @{ Name = 'plafond met een getal in de lijst'; Accessibility = '[1]'; Profile = $plain; Valid = $false }
        )
        $root = New-ShellRoot
        foreach ($case in $cases) {
            $ceilingJson = '{"schemaVersion":1,' + $packs + ',"accessibility":' + $case.Accessibility + '}'
            Set-RootFile $root 'policy\ceiling.json' $ceilingJson
            Set-RootFile $root 'state\profile.json' $case.Profile
            $shellVerdict = (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).ExitCode -eq 0
            $moduleVerdict = [bool] (Test-RiseProfile -Profile ($case.Profile | ConvertFrom-Json) -Ceiling ($ceilingJson | ConvertFrom-Json)).Valid
            Assert-Equal $case.Valid $moduleVerdict ('Test-RiseProfile: ' + $case.Name + ': ' + $ceilingJson)
            Assert-Equal $case.Valid $shellVerdict ('RiseShell.exe --validate: ' + $case.Name + ': ' + $ceilingJson)
        }
        # De redenen van de shell voor de twee gevallen die het meest voorkomen.
        Set-RootFile $root 'policy\ceiling.json' ('{"schemaVersion":1,' + $packs + ',"accessibility":["magnifier"]}')
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":true,"utilman":true,"narrator":"ja"}}'
        Assert-Equal 'FAIL accessibility-unknown,accessibility-value' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'een onbekend hulpmiddel en een waarde die geen boolean is'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"osk":true}}'
        Assert-Equal 'FAIL accessibility-outside-ceiling' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'aanzetten buiten het plafond'
        Set-RootFile $root 'policy\ceiling.json' ('{"schemaVersion":1,' + $packs + ',"accessibility":["utilman"]}')
        Assert-Equal 'FAIL ceiling-invalid' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output 'utilman in het plafond'
    }

    Invoke-ImageTest -Name 'De balk krijgt een knop voor elk hulpmiddel dat het profiel aanzet: een vast pad in System32 zonder argumenten' -Action {
        $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
        $load = $assembly.GetType('Rise.Shell.Loader', $true).GetMethod('Load', [Reflection.BindingFlags]'Public,Static')
        $root = [string] (New-ShellRoot)
        Set-RootFile $root 'policy\ceiling.json' '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":[],"accessibility":["magnifier","narrator","osk"]}'
        $expected = @(
            @{ Id = 'magnifier'; Name = 'Vergrootglas'; File = 'magnify.exe' },
            @{ Id = 'narrator'; Name = 'Verteller'; File = 'narrator.exe' },
            @{ Id = 'osk'; Name = 'Schermtoetsenbord'; File = 'osk.exe' }
        )
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"accessibility":{"osk":true,"narrator":true,"magnifier":true}}'
        $all = $load.Invoke($null, [object[]] @($root, $false))
        Assert-Equal 0 $all.Reasons.Count 'geldig'
        Assert-Equal 'magnifier,narrator,osk' (($all.Tools | ForEach-Object { $_.Id }) -join ',') 'vaste volgorde'
        for ($i = 0; $i -lt $expected.Count; $i++) {
            $tool = $all.Tools[$i]
            Assert-Equal $expected[$i].Name $tool.DisplayName 'naam op de knop'
            Assert-Equal (Join-Path ([Environment]::SystemDirectory) $expected[$i].File) $tool.FullPath 'vast pad in System32'
            Assert-Equal ([Environment]::SystemDirectory) $tool.WorkingDirectory 'werkmap'
            Assert-Equal 0 $tool.Arguments.Count 'geen argumenten'
            Assert-True $tool.Accessibility 'een hulpmiddel'
        }
        Assert-Equal 'rise-testapp' (($all.Apps | ForEach-Object { $_.Id }) -join ',') 'de applicaties zijn alleen die van het profiel'
        Assert-True (-not $all.Apps[0].Accessibility) 'een applicatie start niet via ShellExecute'
        Assert-Equal 'OK profile=x apps=1' (Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)).Output '--validate telt de hulpmiddelen niet mee'

        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[],"accessibility":{"magnifier":false,"osk":true}}'
        Assert-Equal 'osk' (($load.Invoke($null, [object[]] @($root, $false)).Tools | ForEach-Object { $_.Id }) -join ',') 'alleen wat aan staat'
        Set-RootFile $root 'state\profile.json' '{"schemaVersion":1,"profileId":"x","packs":[],"apps":[],"sites":[]}'
        Assert-Equal 0 $load.Invoke($null, [object[]] @($root, $false)).Tools.Count 'zonder accessibility geen knoppen'
    }

    Invoke-ImageTest -Name 'Een eigen koppeling voor .exe in HKCU: dan start de balk geen hulpmiddel' -Action {
        $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($exe))
        $overridden = $assembly.GetType('Rise.Shell.ShellForm', $true).GetMethod('ExeAssociationOverridden', [Reflection.BindingFlags]'NonPublic,Static')
        $path = 'Software\RISE-test-' + [guid]::NewGuid().ToString('N')
        $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($path)
        try {
            Assert-True (-not $overridden.Invoke($null, [object[]] @($key))) 'een lege Classes-sleutel'
            $key.CreateSubKey('.txt').Close()
            Assert-True (-not $overridden.Invoke($null, [object[]] @($key))) 'een andere extensie maakt niet uit'
            foreach ($name in '.exe', 'exefile') {
                $key.CreateSubKey($name).Close()
                Assert-True $overridden.Invoke($null, [object[]] @($key)) "$name is zelf aangepast"
                $key.DeleteSubKeyTree($name)
            }
        }
        finally {
            $key.Close()
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($path)
        }
    }

    # Het netwerk van het profiel (network.endpoints) en het veld examNetwork van het plafond: de shell mag nooit weigeren wat Test-RiseProfile aanneemt (dan wordt de VM nooit gereed: shellValidates)
    # en geeft dezelfde redenen. Het plafond zonder examNetwork (een plafond van een oudere bouw) staat geen eindpunten toe.
    Invoke-ImageTest -Name 'Shell en Test-RiseProfile geven dezelfde redenen over het netwerk van het profiel' -Action {
        $ceilingJson = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"],"examNetwork":{"profileEndpoints":"allow"}}'
        $ceiling = $ceilingJson | ConvertFrom-Json
        $endpoint = { param($Name, $HostName, $Protocol, $Ports, $Purpose, $Apps) '{"name":"' + $Name + '","host":"' + $HostName + '","protocol":"' + $Protocol + '","ports":' + $Ports + ',"purpose":"' + $Purpose + '","apps":' + $Apps + '}' }
        $good = '"rise-testapp"'
        $many = (@(1..21 | ForEach-Object { & $endpoint ('ep' + ('{0:d2}' -f $_)) 'api.example.nl' 'https' '[443]' 'service' ('[' + $good + ']') }) -join ',')
        $manyOk = (@(1..20 | ForEach-Object { & $endpoint ('ep' + ('{0:d2}' -f $_)) 'api.example.nl' 'https' '[443]' 'service' ('[' + $good + ']') }) -join ',')
        $cases = @(
            @{ Name = 'geen eindpunten'; Network = '{"endpoints":[]}'; Codes = '' },
            @{ Name = 'https met een FQDN'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = '' },
            @{ Name = 'http op poort 80 en 8080'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'http' '[80,8080]' 'service' "[$good]") + ']}'); Codes = '' },
            @{ Name = 'tcp met een IPv4-adres'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '93.184.216.34' 'tcp' '[27000,27001]' 'license' "[$good]") + ']}'); Codes = '' },
            @{ Name = 'udp met een IPv4-adres'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '93.184.216.34' 'udp' '[1234]' 'license' "[$good]") + ']}'); Codes = '' },
            @{ Name = 'twintig eindpunten'; Network = ('{"endpoints":[' + $manyOk + ']}'); Codes = '' },
            @{ Name = 'eenentwintig eindpunten'; Network = ('{"endpoints":[' + $many + ']}'); Codes = 'network-endpoint-count' },
            @{ Name = 'tcp met een hostnaam'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' 'license.example.nl' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-host-fqdn-tcp-udp' },
            @{ Name = 'udp met een hostnaam'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' 'license.example.nl' 'udp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-host-fqdn-tcp-udp' },
            @{ Name = 'https met een IPv4-adres'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' '93.184.216.34' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-host-fqdn' },
            @{ Name = 'jokerteken'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' '*.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-host-fqdn' },
            @{ Name = 'hoofdletters in de host'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'Api.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-host-fqdn' },
            @{ Name = 'host zonder punt'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'localhost' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-host-fqdn' },
            @{ Name = 'een blok in plaats van een adres'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '93.184.216.0/24' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-host-ipv4' },
            @{ Name = 'een octet boven 255'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '300.1.1.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-host-ipv4' },
            @{ Name = 'een voorloopnul'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '01.2.3.4' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-host-ipv4' },
            @{ Name = 'privenetwerk 10'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '10.1.2.3' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-private' },
            @{ Name = 'privenetwerk 172.16'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '172.31.255.255' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-private' },
            @{ Name = 'net buiten 172.16/12 is openbaar'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '172.32.0.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = '' },
            @{ Name = 'privenetwerk 192.168'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '192.168.1.1' 'udp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-private' },
            @{ Name = 'gedeeld bereik 100.64'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '100.100.1.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-private' },
            @{ Name = 'loopback'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '127.0.0.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-loopback' },
            @{ Name = 'link-local'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '169.254.1.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-link-local' },
            @{ Name = 'de metadata-service'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '169.254.169.254' 'tcp' '[80]' 'license' "[$good]") + ']}'); Codes = 'network-address-platform' },
            @{ Name = 'de WireServer'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '168.63.129.16' 'tcp' '[80]' 'license' "[$good]") + ']}'); Codes = 'network-address-platform' },
            @{ Name = 'multicast'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '224.0.0.1' 'udp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-multicast' },
            @{ Name = 'gereserveerd 240'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '240.0.0.1' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-reserved' },
            @{ Name = 'documentatiebereik'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '192.0.2.10' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-reserved' },
            @{ Name = 'het adres 0.0.0.0'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '0.0.0.0' 'tcp' '[27000]' 'license' "[$good]") + ']}'); Codes = 'network-address-reserved' },
            @{ Name = 'beheerpoort 3389'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443,3389]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-port-forbidden' },
            @{ Name = 'poort 53 en 445'; Network = ('{"endpoints":[' + (& $endpoint 'licentie' '93.184.216.34' 'tcp' '[53,445]' 'license' "[$good]") + ']}'); Codes = 'network-endpoint-port-forbidden' },
            @{ Name = 'geen poorten'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'negen poorten'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[1,2,3,4,5,6,7,8,9]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'poort 0'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[0]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'poort 65536'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[65536]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'poort als tekst'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '["443"]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'poort met een breuk'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443.5]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'dubbele poort'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443,443]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'poorten geen lijst'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '443' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-ports' },
            @{ Name = 'onbekend protocol'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'ftp' '[21]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-protocol' },
            @{ Name = 'protocol met hoofdletters'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'HTTPS' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-protocol' },
            @{ Name = 'onbekend doel'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'overig' "[$good]") + ']}'); Codes = 'network-endpoint-purpose' },
            @{ Name = 'naam met hoofdletter'; Network = ('{"endpoints":[' + (& $endpoint 'Dienst' 'api.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-name' },
            @{ Name = 'naam van een teken'; Network = ('{"endpoints":[' + (& $endpoint 'd' 'api.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-name' },
            @{ Name = 'dezelfde naam twee keer'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' "[$good]") + ',' + (& $endpoint 'dienst' 'api2.example.nl' 'https' '[443]' 'service' "[$good]") + ']}'); Codes = 'network-endpoint-duplicate' },
            @{ Name = 'geen applicaties'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' '[]') + ']}'); Codes = 'network-endpoint-apps' },
            @{ Name = 'een applicatie die niet in het profiel staat'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' '["calc"]') + ']}'); Codes = 'network-app-not-in-profile' },
            @{ Name = 'een applicatie dubbel'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' "[$good,$good]") + ']}'); Codes = 'network-endpoint-apps' },
            @{ Name = 'een applicatie-id met hoofdletters'; Network = ('{"endpoints":[' + (& $endpoint 'dienst' 'api.example.nl' 'https' '[443]' 'service' '["Rise-Testapp"]') + ']}'); Codes = 'network-endpoint-apps' },
            @{ Name = 'een onbekende eigenschap van een eindpunt'; Network = '{"endpoints":[{"name":"dienst","host":"api.example.nl","protocol":"https","ports":[443],"purpose":"service","apps":["rise-testapp"],"path":"C:\\x.exe"}]}'; Codes = 'network-endpoint-property' },
            @{ Name = 'een eindpunt zonder velden'; Network = '{"endpoints":[{}]}'; Codes = 'network-endpoint-apps,network-endpoint-name,network-endpoint-ports,network-endpoint-protocol,network-endpoint-purpose' },
            @{ Name = 'een eindpunt dat geen object is'; Network = '{"endpoints":[5]}'; Codes = 'network-endpoint-type' },
            @{ Name = 'network zonder endpoints'; Network = '{}'; Codes = 'network-endpoints-type' },
            @{ Name = 'endpoints geen lijst'; Network = '{"endpoints":"x"}'; Codes = 'network-endpoints-type' },
            @{ Name = 'network met een extra eigenschap'; Network = '{"endpoints":[],"extra":1}'; Codes = 'network-property' },
            @{ Name = 'network is een lijst'; Network = '[]'; Codes = 'network-type' },
            @{ Name = 'network is tekst'; Network = '"x"'; Codes = 'network-type' },
            @{ Name = 'network is null'; Network = 'null'; Codes = 'network-type' }
        )
        $root = New-ShellRoot
        Set-RootFile $root 'policy\ceiling.json' $ceilingJson
        foreach ($case in $cases) {
            $profileJson = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"network":' + $case.Network + '}'
            Set-RootFile $root 'state\profile.json' $profileJson
            $shell = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
            $shellCodes = @()
            if ($shell.ExitCode -ne 0) { $shellCodes = @(($shell.Output -replace '\AFAIL ', '') -split ',' | Where-Object { $_ -like 'network-*' } | Sort-Object -Unique) }
            $module = Test-RiseProfile -Profile ($profileJson | ConvertFrom-Json) -Ceiling $ceiling
            $moduleCodes = @($module.Reasons | Where-Object { $_ -like 'network-*' } | Sort-Object -Unique)
            Assert-Equal $case.Codes ($moduleCodes -join ',') ('Test-RiseProfile: ' + $case.Name)
            Assert-Equal $case.Codes ($shellCodes -join ',') ('RiseShell.exe --validate: ' + $case.Name + ' (' + $shell.Output + ')')
            Assert-Equal ([bool] $module.Valid) ($shell.ExitCode -eq 0) ('hetzelfde oordeel: ' + $case.Name)
            foreach ($detail in @($module.Details)) { Assert-True ($detail -cmatch '\A[\x20-\x7e]{1,160}\z') ('de uitleg is korte ASCII: ' + $detail) }
        }
    }

    Invoke-ImageTest -Name 'Shell en Test-RiseProfile: eindpunten in het profiel mogen alleen als het plafond examNetwork.profileEndpoints allow noemt' -Action {
        $packs = '"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]'
        $withEndpoint = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"network":{"endpoints":[{"name":"dienst","host":"api.example.nl","protocol":"https","ports":[443],"purpose":"service","apps":["rise-testapp"]}]}}'
        $withoutEndpoint = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[],"network":{"endpoints":[]}}'
        $plain = '{"schemaVersion":1,"profileId":"x","packs":["rise-testapp"],"apps":["rise-testapp"],"sites":[]}'
        $cases = @(
            @{ Name = 'allow met een eindpunt'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"allow"}'; Profile = $withEndpoint; Valid = $true; Output = 'OK profile=x apps=1' },
            @{ Name = 'none met een eindpunt'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"none"}'; Profile = $withEndpoint; Valid = $false; Output = 'FAIL network-not-allowed' },
            @{ Name = 'zonder examNetwork met een eindpunt'; ExamNetwork = ''; Profile = $withEndpoint; Valid = $false; Output = 'FAIL network-not-allowed' },
            @{ Name = 'none zonder eindpunten'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"none"}'; Profile = $withoutEndpoint; Valid = $true; Output = 'OK profile=x apps=1' },
            @{ Name = 'zonder examNetwork en zonder eindpunten'; ExamNetwork = ''; Profile = $withoutEndpoint; Valid = $true; Output = 'OK profile=x apps=1' },
            @{ Name = 'zonder examNetwork en zonder network'; ExamNetwork = ''; Profile = $plain; Valid = $true; Output = 'OK profile=x apps=1' },
            @{ Name = 'allow zonder network'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"allow"}'; Profile = $plain; Valid = $true; Output = 'OK profile=x apps=1' },
            @{ Name = 'examNetwork is tekst'; ExamNetwork = ',"examNetwork":"allow"'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'examNetwork is leeg'; ExamNetwork = ',"examNetwork":{}'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'examNetwork is null'; ExamNetwork = ',"examNetwork":null'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'examNetwork is een lijst'; ExamNetwork = ',"examNetwork":["allow"]'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'profileEndpoints is een boolean'; ExamNetwork = ',"examNetwork":{"profileEndpoints":true}'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'profileEndpoints met hoofdletters'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"Allow"}'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'profileEndpoints onbekende waarde'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"yes"}'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' },
            @{ Name = 'examNetwork met een extra eigenschap'; ExamNetwork = ',"examNetwork":{"profileEndpoints":"allow","extra":1}'; Profile = $plain; Valid = $false; Output = 'FAIL ceiling-invalid' }
        )
        $root = New-ShellRoot
        foreach ($case in $cases) {
            $ceilingJson = '{"schemaVersion":1,' + $packs + $case.ExamNetwork + '}'
            Set-RootFile $root 'policy\ceiling.json' $ceilingJson
            Set-RootFile $root 'state\profile.json' $case.Profile
            $shell = Invoke-Shell -Exe $exe -Arguments @('--validate', '--root', $root)
            $module = Test-RiseProfile -Profile ($case.Profile | ConvertFrom-Json) -Ceiling ($ceilingJson | ConvertFrom-Json)
            Assert-Equal $case.Valid ([bool] $module.Valid) ('Test-RiseProfile: ' + $case.Name + ': ' + ($module.Reasons -join ','))
            Assert-Equal $case.Valid ($shell.ExitCode -eq 0) ('RiseShell.exe --validate: ' + $case.Name + ': ' + $shell.Output)
            Assert-Equal $case.Output $shell.Output ('uitvoer van de shell: ' + $case.Name)
        }
    }
}
finally {
    Remove-RuntimeWorkspace -Path $workspace
}

Write-TestSummary
