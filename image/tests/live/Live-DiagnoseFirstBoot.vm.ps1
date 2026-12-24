Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de test-VM. De diagnose van een eerste start die niet klaar
# kwam (build\runcommand\Diagnose-FirstBoot.ps1) draait hier met de ECHTE bronnen in plaats van de nepbronnen van de eenheidstests: diensten,
# CIM, gebeurtenislogboeken, dsregcmd, AppLocker, Get-ScheduledTask en schtasks.exe. De map C:\RISE is een tijdelijke map en de taak RISE First
# Boot een tijdelijke taak van de runner (SYSTEM, met een BootTrigger die op de runner nooit afgaat). Elk deel draait twee keer: in FullLanguage
# en in een proces dat zichzelf in Constrained Language Mode zet (de gehandhaafde ronde van de test-VM laat Run Command daarin draaien; WDAC zelf
# is hier niet te proeven). Daarna draait het experiment (Start-FirstBootTask.ps1) tegen een tweede tijdelijke taak, op beide manieren. De taken
# gaan in finally weg.
#
# Wat de runner zelf bepaalt (welke logboeken aan staan, hoeveel fouten er zijn, de dsregcmd van een computer zonder Entra) staat in regels
# METING en laat de toets niet mislukken. Een deel boven de 3300 bytes, een teken buiten ASCII, een GUID, de naam van een lokale gebruiker, een
# blokkade van Constrained Language Mode, een ontbrekende resultaatregel en een taak die niet te vinden is of niet start laten hem wel mislukken.
$imageRoot = Get-ImageRoot
$diagnoseScript = Join-Path $imageRoot 'build\runcommand\Diagnose-FirstBoot.ps1'
$startScript = Join-Path $imageRoot 'build\runcommand\Start-FirstBootTask.ps1'
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$guidPattern = '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

# Start een kindproces in Windows PowerShell 5.1 met een tijdslimiet. Het kindproces zet zichzelf in Constrained Language Mode als
# RISE_TEST_CLM 1 is (de stuurscripts hieronder doen dat).
function Invoke-LiveChild {
    param(
        [Parameter(Mandatory)] [string] $DriverText,
        [Parameter(Mandatory)] [string] $Directory,
        [bool] $ConstrainedLanguage = $false,
        [int] $TimeoutSeconds = 240
    )
    $file = Join-Path $Directory ('driver-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($file, $DriverText, (New-Object System.Text.UTF8Encoding($false)))
    $info = New-Object System.Diagnostics.ProcessStartInfo
    $info.FileName = $windowsPowerShell
    $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.EnvironmentVariables['RISE_TEST_CLM'] = $(if ($ConstrainedLanguage) { '1' } else { '0' })
    $process = [System.Diagnostics.Process]::Start($info)
    $outputTask = $process.StandardOutput.ReadToEndAsync()
    $errorTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { }
        throw ('Het kindproces was niet klaar na ' + $TimeoutSeconds + ' seconden en is gestopt. De uitvoer tot dan toe: ' + $outputTask.Result)
    }
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = [string] $outputTask.Result; Error = [string] $errorTask.Result }
}

# De uitvoer van het stuurscript per deel: de regels na '=== DEEL n'.
function Split-DiagnoseOutput {
    param([string] $Output)
    $parts = @{}
    $current = 0
    foreach ($line in ($Output -split "`r?`n")) {
        if ($line -match '^=== DEEL (\d+)$') {
            $current = [int] $Matches[1]
            $parts[$current] = New-Object System.Collections.Generic.List[string]
            continue
        }
        if ($current -gt 0 -and $line.Length -gt 0) { $parts[$current].Add($line) }
    }
    return $parts
}

function Remove-LiveTask {
    param([string] $Name)
    try { Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue } catch { }
}

Invoke-ImageTest -Name 'Live: elk deel van Diagnose-FirstBoot.ps1 draait met de echte bronnen en een echte taak, in FullLanguage en in Constrained Language Mode, binnen 3300 bytes, in ASCII en zonder ID''s of namen' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-diagnose-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-test-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        $root = Join-Path $work 'RISE'
        foreach ($folder in 'bin\lib', 'state', 'logs', 'policy') {
            New-Item -ItemType Directory -Path (Join-Path $root $folder) -Force | Out-Null
        }

        # first-boot.ps1 als stub: zonder -Apply alleen een regel en afsluitcode 0; met -Apply zet hij applied.txt neer, zodat te zien is dat het
        # plan van de diagnose zonder -Apply draait.
        $stub = Join-Path $root 'bin\first-boot.ps1'
        $stubText = @(
            'param([switch] $Apply)',
            'if ($Apply) { Set-Content -LiteralPath (Join-Path $PSScriptRoot ''applied.txt'') -Value ''x'' }',
            '''Plan voor first-boot.ps1 (stub van de live toets)''',
            'exit 0'
        ) -join "`r`n"
        [IO.File]::WriteAllText($stub, $stubText, (New-Object System.Text.UTF8Encoding($false)))
        Set-Content -LiteralPath (Join-Path $root 'state\lockdown.json') -Value '{}'

        # Drie logboeken, het nieuwste met een regel vol dingen die gemaskeerd moeten worden. De adressen en mappen worden opgebouwd, zodat
        # geen bestand in de repository zoiets bevat.
        $when = [datetime]::UtcNow
        $mail = 'jan.jansen' + '@' + 'example.com'
        $profileFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData\Local'
        for ($n = 1; $n -le 3; $n++) {
            $lines = New-Object System.Collections.Generic.List[string]
            for ($i = 1; $i -le 60; $i++) {
                $lines.Add($when.AddSeconds($i).ToString('yyyy-MM-ddTHH:mm:ssZ') + ' [INFO] logboek ' + $n + ' regel ' + $i)
            }
            $lines.Add($when.ToString('yyyy-MM-ddTHH:mm:ssZ') + ' [WARN] gebruiker ' + $mail + ' map ' + $profileFolder + ' id 00000000-0000-0000-0000-000000000601')
            $logFile = Join-Path $root ('logs\log' + $n + '.log')
            Set-Content -LiteralPath $logFile -Value $lines
            (Get-Item -LiteralPath $logFile).LastWriteTime = $when.AddMinutes(1 - $n)
        }

        $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $stub + '" -Apply')
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal | Out-Null

        $since = $when.AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $driver = @(
            '$ErrorActionPreference = ''Stop''',
            ('$RiseDiagnoseRoot = ''' + $root + ''''),
            ('$RiseDiagnoseTaskName = ''' + $taskName + ''''),
            '$RiseDiagnosePlanSeconds = 90',
            ('$RiseDiagnoseSinceUtc = ''' + $since + ''''),
            'if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }',
            ('foreach ($n in 1..12) { Write-Output (''=== DEEL '' + $n); $RiseDiagnosePart = $n; & ''' + $diagnoseScript + ''' }')
        ) -join "`n"

        foreach ($mode in 'FullLanguage', 'ConstrainedLanguage') {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage ($mode -eq 'ConstrainedLanguage') -TimeoutSeconds 240
            $watch.Stop()
            ('METING: de 12 delen in ' + $mode + ' duurden ' + [int] $watch.Elapsed.TotalSeconds + ' seconden; afsluitcode ' + $child.ExitCode) | Out-Host
            Assert-Equal 0 $child.ExitCode ("het kindproces slaagt ($mode): " + $child.Error)

            $parts = Split-DiagnoseOutput -Output $child.Output
            $texts = @{}
            foreach ($n in 1..12) {
                Assert-True ($parts.ContainsKey($n)) "$mode : deel $n staat in de uitvoer"
                $lines = @($parts[$n])
                Assert-True ($lines.Count -gt 0) "$mode : deel $n geeft regels"
                $text = $lines -join "`r`n"
                $texts[$n] = $text
                $bytes = $text.Length + 2
                $resultLine = [string] $lines[$lines.Count - 1]
                ('METING: ' + $mode + ' deel ' + $n + ': ' + $bytes + ' bytes; ' + $resultLine) | Out-Host
                Assert-True ($resultLine -match ('^RISE-DIAGNOSE \{"ok":true,"part":' + $n + '[,}]')) "$mode : deel $n eindigt met een geldige resultaatregel ($resultLine)"
                Assert-True ($bytes -le 3300) "$mode : deel $n heeft hoogstens 3300 bytes ($bytes)"
                Assert-True ($text -cmatch '\A[\x20-\x7e\r\n]+\z') "$mode : deel $n bevat alleen ASCII"
                Assert-True ($text -notmatch $guidPattern) "$mode : deel $n bevat geen GUID"
                Assert-True ($text -notmatch '(?i)runneradmin|jan\.jansen') "$mode : deel $n bevat geen naam van een gebruiker"
                Assert-True ($text -notmatch '(?i)(\\Users\\)(?!<user>|Public|Default|All Users)\S') "$mode : deel $n bevat geen profielmap met een naam"
                Assert-True ($text -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|language mode incompatible|Cannot convert') "$mode : deel $n toont geen blokkade van Constrained Language Mode"
                foreach ($unreadable in @($lines | Where-Object { $_ -match 'niet te lezen' })) {
                    ('METING: ' + $mode + ' deel ' + $n + ' meldt: ' + $unreadable) | Out-Host
                }
            }

            # Een positieve controle dat het kindproces in de bedoelde taalmodus draaide.
            Assert-True ($texts[1] -match ('taalmodus van dit script \(Run Command\): ' + $mode)) "$mode : deel 1 meldt de taalmodus $mode"
            Assert-True ($texts[1] -match 'DIENST Schedule: ') "$mode : deel 1 toont de dienst Schedule"

            # De taak: gevonden, met de trigger, de principal en de actie uit de XML.
            Assert-True ($texts[2] -match ('TAAK ' + [regex]::Escape($taskName) + ': gevonden via (Get-ScheduledTask|schtasks\.exe); staat ')) "$mode : deel 2 vindt de taak ($($texts[2]))"
            Assert-True ($texts[2] -match 'TAAK triggers: BootTrigger \(Enabled ') "$mode : deel 2 toont de BootTrigger"
            Assert-True ($texts[2] -match 'RunLevel HighestAvailable') "$mode : deel 2 toont de principal"
            Assert-True ($texts[2] -match 'first-boot\.ps1"? -Apply') "$mode : deel 2 toont de actie met -Apply"
            Assert-True ($texts[2] -match '"task":"found"') "$mode : deel 2 meldt task found"
            ('METING: ' + $mode + ' deel 2 (de taak en het logboek van de Taakplanner):' + "`n" + $texts[2]) | Out-Host

            # Het plan van first-boot.ps1: de opdracht van de taak zonder -Apply, afsluitcode 0, de uitvoer van de stub.
            Assert-True ($texts[3] -match 'PLAN opdracht \(argumenten van de taak, zonder -Apply\): ') "$mode : deel 3 gebruikt de argumenten van de taak"
            Assert-True ($texts[3] -notmatch 'PLAN opdracht \([^)]*\): [^\r\n]*-Apply') "$mode : het plan draait zonder -Apply"
            Assert-True ($texts[3] -match 'PLAN afsluitcode: 0;') "$mode : het plan geeft afsluitcode 0 ($($texts[3]))"
            Assert-True ($texts[3] -match '\| Plan voor first-boot\.ps1 \(stub van de live toets\)') "$mode : de uitvoer van het plan staat in het deel"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'bin\applied.txt'))) "$mode : de stub kreeg geen -Apply"
            ('METING: ' + $mode + ' deel 3 (het plan):' + "`n" + $texts[3]) | Out-Host

            # De mappen en het ontbrekende staatsbestand.
            Assert-True ($texts[4] -match 'RISE bin\\first-boot\.ps1: \d+ bytes') "$mode : deel 4 toont first-boot.ps1"
            Assert-True ($texts[4] -match 'RISE state\\first-boot\.json: ONTBREEKT') "$mode : deel 4 meldt dat de staat ontbreekt"
            Assert-True ($texts[4] -match '"state":"missing"') "$mode : deel 4 meldt state missing"
            Assert-True ($texts[4] -match '\\Users\\<user>|<user>') "$mode : de tijdelijke map van de runner staat gemaskeerd in de uitvoer"

            # De logboeken: de nieuwste eerst, en wat gemaskeerd moet worden is gemaskeerd.
            Assert-True ($texts[5] -match 'LOG 1: log1\.log') "$mode : deel 5 toont het nieuwste logboek"
            Assert-True ($texts[6] -match 'LOG 2: log2\.log') "$mode : deel 6 toont het tweede logboek"
            Assert-True ($texts[7] -match 'LOG 3: log3\.log') "$mode : deel 7 toont het derde logboek"
            Assert-True ($texts[5] -match '<upn>') "$mode : het e-mailadres in het logboek is gemaskeerd"
            Assert-True ($texts[5] -match '<id>') "$mode : de GUID in het logboek is gemaskeerd"
            Assert-True ($texts[5] -match '\\Users\\<user>') "$mode : de profielmap in het logboek is gemaskeerd"

            # Het klassieke logboek: het plan van de diagnose zelf is een start van first-boot.ps1 zonder -Apply.
            Assert-True ($texts[10] -match 'OPSTARTEN ') "$mode : deel 10 toont de opstarten"
            $classic = @($parts[10] | Where-Object { $_ -match '^PSKLASSIEK ' })
            Assert-True ($classic.Count -gt 0) "$mode : deel 10 toont het klassieke logboek"
            $plain = [regex]::Match($texts[10], 'zonder -Apply \(het plan van deze diagnose\) (\d+)')
            if ($plain.Success -and [int] $plain.Groups[1].Value -ge 1) {
                ('METING: ' + $mode + ': het klassieke logboek Windows PowerShell toont ' + $plain.Groups[1].Value + ' start(s) van first-boot.ps1 zonder -Apply (het plan van deze diagnose).') | Out-Host
            }
            else {
                ('METING: ' + $mode + ': het klassieke logboek toonde geen start van het plan: ' + ($classic -join ' | ')) | Out-Host
            }

            Assert-True ($texts[11] -match 'LIJST bin\\first-boot\.ps1: \d+ bytes') "$mode : deel 11 toont bin"
            Assert-True ($texts[11] -match 'LIJST bin\\lib: 0 onderdelen') "$mode : deel 11 toont bin\lib"
            Assert-True ($texts[12] -match '"task":"found"' -and $texts[12] -match '"state":"missing"') "$mode : deel 12 meldt task found en state missing"
        }
    }
    finally {
        Remove-LiveTask -Name $taskName
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ImageTest -Name 'Live: Start-FirstBootTask.ps1 start een echte taak (Start-ScheduledTask, en schtasks.exe /run in Constrained Language Mode) en meldt de staat voor en na het starten' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-experiment-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-test-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $marker = Join-Path $work 'ran.txt'
        $runScript = Join-Path $work 'run-marker.ps1'
        [IO.File]::WriteAllText($runScript, ('Set-Content -LiteralPath ''' + $marker + ''' -Value ''x'''), (New-Object System.Text.UTF8Encoding($false)))
        $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runScript + '"')
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal | Out-Null

        $driver = @(
            '$ErrorActionPreference = ''Stop''',
            ('$RiseTaskName = ''' + $taskName + ''''),
            'if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }',
            ('& ''' + $startScript + '''')
        ) -join "`n"

        foreach ($mode in 'FullLanguage', 'ConstrainedLanguage') {
            Assert-True (-not (Test-Path -LiteralPath $marker)) "$mode : de taak heeft nog niet gedraaid"
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage ($mode -eq 'ConstrainedLanguage') -TimeoutSeconds 120
            Assert-Equal 0 $child.ExitCode ("het kindproces slaagt ($mode): " + $child.Error)
            $lines = @($child.Output -split "`r?`n" | Where-Object { $_.Length -gt 0 })
            ('METING: ' + $mode + ' Start-FirstBootTask.ps1:' + "`n" + ($lines -join "`n")) | Out-Host
            Assert-True ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq 'RISE-EXPERIMENT {"ok":true,"started":true}') "$mode : de resultaatregel ($($lines -join ' | '))"
            Assert-True (($lines -join "`n") -match ('TAAK ' + [regex]::Escape($taskName) + ' voor het starten: staat ')) "$mode : de staat voor het starten"
            Assert-True (($lines -join "`n") -match 'TAAK 5 seconden na het starten: staat ') "$mode : de staat na het starten"
            Assert-True (($lines -join "`n") -cmatch '\A[\x20-\x7e\r\n]+\z') "$mode : alleen ASCII"
            if ($mode -eq 'ConstrainedLanguage') {
                Assert-True (($lines -join "`n") -match 'schtasks\.exe /run: gelukt|Start-ScheduledTask: gelukt') "$mode : de taak is gestart ($($lines -join ' | '))"
            }

            # De taak draait als SYSTEM en zet het bestand neer; wacht hoogstens 90 seconden.
            $deadline = [datetime]::UtcNow.AddSeconds(90)
            while (-not (Test-Path -LiteralPath $marker) -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 2 }
            Assert-True (Test-Path -LiteralPath $marker) "$mode : de taak draaide echt (ran.txt is gezet)"
            Remove-Item -LiteralPath $marker -Force
        }
    }
    finally {
        Remove-LiveTask -Name $taskName
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ImageTest -Name 'Live: Start-FirstBootTask.ps1 met RiseTaskStopFirst stopt een lopende uitvoering van een echte taak en start de taak opnieuw (FullLanguage en Constrained Language Mode)' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-stopfirst-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-test-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $runs = Join-Path $work 'runs.txt'
        $runScript = Join-Path $work 'run-long.ps1'
        # Elke uitvoering van de taak schrijft een regel en blijft dan lang staan: zo draait de taak nog als de pipeline hem opnieuw wil starten.
        [IO.File]::WriteAllText($runScript, ('Add-Content -LiteralPath ''' + $runs + ''' -Value (''start '' + [guid]::NewGuid().ToString(''N''))' + "`r`n" + 'Start-Sleep -Seconds 600'), (New-Object System.Text.UTF8Encoding($false)))
        $action = New-ScheduledTaskAction -Execute $windowsPowerShell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $runScript + '"')
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal | Out-Null

        $countRuns = { if (Test-Path -LiteralPath $runs) { @(Get-Content -LiteralPath $runs).Count } else { 0 } }
        $waitForRuns = {
            param([int] $Expected)
            $deadline = [datetime]::UtcNow.AddSeconds(90)
            while ((& $countRuns) -lt $Expected -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Seconds 2 }
            return (& $countRuns)
        }
        Start-ScheduledTask -TaskName $taskName
        Assert-Equal 1 (& $waitForRuns 1) 'de taak draait (een uitvoering)'
        Assert-Equal 'Running' ([string] (Get-ScheduledTask -TaskName $taskName).State) 'en blijft lopen'

        # Zonder RiseTaskStopFirst start een taak die al draait niet nog eens (de standaard van de Taakplanner is IgnoreNew); dat is waarom het stoppen nodig is.
        $plain = @(
            '$ErrorActionPreference = ''Stop''',
            ('$RiseTaskName = ''' + $taskName + ''''),
            ('& ''' + $startScript + '''')
        ) -join "`n"
        $control = Invoke-LiveChild -DriverText $plain -Directory $work -TimeoutSeconds 120
        Assert-Equal 0 $control.ExitCode ("het kindproces slaagt zonder stoppen: " + $control.Error)
        Start-Sleep -Seconds 8
        ('METING: zonder RiseTaskStopFirst waren er na het starten van een draaiende taak ' + (& $countRuns) + ' uitvoering(en) (1 betekent: er startte geen tweede)') | Out-Host

        $expected = [int] (& $countRuns)
        foreach ($mode in 'FullLanguage', 'ConstrainedLanguage') {
            Assert-Equal 'Running' ([string] (Get-ScheduledTask -TaskName $taskName).State) "$mode : de taak draait nog voor het starten"
            $driver = @(
                '$ErrorActionPreference = ''Stop''',
                ('$RiseTaskName = ''' + $taskName + ''''),
                '$RiseTaskStopFirst = $true',
                'if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }',
                ('& ''' + $startScript + '''')
            ) -join "`n"
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage ($mode -eq 'ConstrainedLanguage') -TimeoutSeconds 120
            Assert-Equal 0 $child.ExitCode ("het kindproces slaagt ($mode): " + $child.Error)
            $text = [string] $child.Output
            ('METING: ' + $mode + ' Start-FirstBootTask.ps1 met RiseTaskStopFirst:' + "`n" + $text.Trim()) | Out-Host
            Assert-True ($text -match ('TAAK ' + [regex]::Escape($taskName) + ' voor het starten: staat Running')) "$mode : de taak draaide nog voor het starten"
            Assert-True ($text -match 'TAAK draaide nog \(de oude uitvoering\): stoppen gelukt; staat nu ') "$mode : de oude uitvoering is gestopt"
            Assert-True ($text.Trim().EndsWith('RISE-EXPERIMENT {"ok":true,"started":true}')) "$mode : de resultaatregel"
            Assert-True ($text -cmatch '\A[\x20-\x7e\r\n]+\z') "$mode : alleen ASCII"
            $expected++
            Assert-Equal $expected (& $waitForRuns $expected) "$mode : de taak is opnieuw gestart (een nieuwe uitvoering)"
        }
    }
    finally {
        try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
        Remove-LiveTask -Name $taskName
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
