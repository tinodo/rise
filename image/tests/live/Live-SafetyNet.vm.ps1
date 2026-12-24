Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de test-VM. Het veiligheidsnet van de test-VM (build\runcommand\Install-SafetyNet.ps1,
# SafetyNet.ps1 en Disarm-SafetyNet.ps1) draait hier met de ECHTE bronnen in plaats van de nepbronnen van de eenheidstests:
#   1. Het plaatsen registreert twee echte eenmalige taken (SYSTEM, TimeTrigger over 30 minuten, StartWhenAvailable) met een onschuldig script (alleen 'exit 0') en zet met
#      auditpol de subcategorie Filtering Platform Connection op failure; het weghalen haalt de taken en het script weg en zet de instelling terug. Een tijdelijke map in plaats
#      van C:\RISE\state en een tijdelijke taaknaam; in finally gaan de taken weg en wordt de instelling van auditpol hersteld.
#   2. Het net zelf draait met alle echte bronnen (firewallprofielen en -regels, sc.exe qsidtype, Security en AppLocker, diensten, een nagemaakte WaAppAgent.log en
#      apply-profile.log in de tijdelijke map) en voert ook het herstel echt uit (Set-NetFirewallProfile met de standaard voor uitgaand verkeer op Allow). Dat is op deze
#      wegwerp-runner onschadelijk: de standaard staat er al op Allow en het inkomende beleid verandert niet. Elk van de twee manieren draait in FullLanguage en in een proces dat
#      zichzelf in Constrained Language Mode zet (de gehandhaafde ronde van de test-VM laat Run Command daarin draaien; WDAC zelf is hier niet te proeven). In die taalmodus laadt
#      NetSecurity niet: dan zijn netsh advfirewall, reg.exe en schtasks.exe de terugval, ook voor het herstel.
#
# Wat de runner zelf bepaalt (hoeveel regels, welke diensten, of Security 5157 gebeurtenissen heeft) staat in regels METING en laat de toets niet mislukken. Een afwijkende
# structuur van het bestand, een teken buiten ASCII, een GUID, een ontbrekend EINDE, een herstel dat niet slaagt en taken die blijven staan laten hem wel mislukken.
$imageRoot = Get-ImageRoot
$runcommand = Join-Path $imageRoot 'build\runcommand'
$netScript = Join-Path $runcommand 'SafetyNet.ps1'
$installScript = Join-Path $runcommand 'Install-SafetyNet.ps1'
$disarmScript = Join-Path $runcommand 'Disarm-SafetyNet.ps1'
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$guidPattern = '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$auditGuid = '{0CCE9226-69AE-11D9-BED3-505054503030}'

# Start een kindproces in Windows PowerShell 5.1 met een tijdslimiet. Het kindproces zet zichzelf in Constrained Language Mode als RISE_TEST_CLM 1 is (de stuurscripts doen dat).
function Invoke-LiveChild {
    param(
        [Parameter(Mandatory)] [string] $DriverText,
        [Parameter(Mandatory)] [string] $Directory,
        [bool] $ConstrainedLanguage = $false,
        [int] $TimeoutSeconds = 300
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

function Remove-LiveTask {
    param([string] $Name)
    try { Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue } catch { }
}

# De instelling van de subcategorie zoals auditpol ze toont (No Auditing, Success, Failure of Success and Failure), of $null.
function Get-LiveAudit {
    $exe = Join-Path $env:SystemRoot 'System32\auditpol.exe'
    $lines = @(& $exe /get ('/subcategory:' + $auditGuid) /r 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { return $null }
    foreach ($line in $lines) {
        $fields = @($line.Split(','))
        if (($fields.Count -ge 5) -and (($fields[3].Trim() -replace '[{}]', '') -ieq ($auditGuid -replace '[{}]', ''))) { return $fields[4].Trim() }
    }
    return $null
}

function Set-LiveAudit {
    param([string] $Setting)
    $success = if ($Setting -in 'Success', 'Success and Failure') { 'enable' } else { 'disable' }
    $failure = if ($Setting -in 'Failure', 'Success and Failure') { 'enable' } else { 'disable' }
    $exe = Join-Path $env:SystemRoot 'System32\auditpol.exe'
    & $exe /set ('/subcategory:' + $auditGuid) ('/success:' + $success) ('/failure:' + $failure) 2>&1 | Out-Null
}

Invoke-ImageTest -Name 'Live: Install-SafetyNet.ps1 registreert twee echte eenmalige taken en zet de controle op mislukte verbindingen aan; Disarm-SafetyNet.ps1 haalt alles weg en zet de instelling terug' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-net-install-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-net-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    $auditStart = Get-LiveAudit
    try {
        $state = Join-Path $work 'state'
        New-Item -ItemType Directory -Path $state -Force | Out-Null
        $installDriver = @(
            '$ErrorActionPreference = ''Stop''',
            '$RiseSafetyNetMinutes = 30',
            '$RiseSafetyNetBody = ''exit 0''',
            ('$RiseSafetyNetRoot = ''' + $state + ''''),
            ('$RiseSafetyNetTaskName = ''' + $taskName + ''''),
            ('& ''' + $installScript + '''')
        ) -join "`n"
        $child = Invoke-LiveChild -DriverText $installDriver -Directory $work
        Assert-Equal 0 $child.ExitCode ('het plaatsen slaagt: ' + $child.Error)
        $resultLine = @($child.Output -split "`r?`n" | Where-Object { $_ -like 'RISE-SAFETYNET *' } | Select-Object -Last 1)
        Assert-Equal 1 $resultLine.Count ('een resultaatregel: ' + $child.Output)
        $result = ($resultLine[0] -replace '^RISE-SAFETYNET ', '') | ConvertFrom-Json
        Assert-True ($result.ok -eq $true -and $result.action -eq 'install' -and $result.minutes -eq 30) ('het plaatsen is gelukt: ' + $resultLine[0])
        Assert-True ($result.restoreTask -eq $true) 'ook de tweede taak is geregistreerd'
        ('METING: het plaatsen: auditBefore ' + $result.auditBefore + ', audit ' + $result.audit + '; uitvoer van het script:' + "`n" + $child.Output) | Out-Host

        # De taken zoals Windows ze kent.
        foreach ($name in $taskName, ($taskName + '-Restore')) {
            $task = Get-ScheduledTask -TaskName $name -ErrorAction Stop
            Assert-Equal 'SYSTEM' ([string] $task.Principal.UserId) "$name draait als SYSTEM"
            Assert-True ($task.Settings.StartWhenAvailable -eq $true) "$name heeft StartWhenAvailable"
            Assert-True ([string] $task.Settings.ExecutionTimeLimit -eq 'PT3M') "$name heeft een tijdslimiet van 3 minuten ($($task.Settings.ExecutionTimeLimit))"
            $triggers = @($task.Triggers)
            Assert-Equal 1 $triggers.Count "$name heeft een trigger"
            Assert-True ($triggers[0].CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger') "$name heeft een TimeTrigger ($($triggers[0].CimClass.CimClassName))"
            $start = [datetime] $triggers[0].StartBoundary
            $minutes = ($start - (Get-Date)).TotalMinutes
            $expected = if ($name -like '*-Restore') { 34 } else { 30 }
            Assert-True ($minutes -gt ($expected - 3) -and $minutes -lt ($expected + 1)) "$name gaat over ongeveer $expected minuten af ($([math]::Round($minutes, 1)))"
            $actions = @($task.Actions)
            Assert-True ($actions[0].Execute -like '*powershell.exe' -and $actions[0].Arguments -match 'safetynet\.ps1') "$name start powershell.exe met safetynet.ps1 ($($actions[0].Arguments))"
            if ($name -like '*-Restore') { Assert-True ($actions[0].Arguments -match '-RestoreOnly') 'de tweede taak herstelt alleen' }
            else { Assert-True ($actions[0].Arguments -match '-Minutes 30') 'de eerste taak krijgt het aantal minuten' }
            ('METING: taak ' + $name + ': staat ' + $task.State + ', volgende start ' + $triggers[0].StartBoundary) | Out-Host
        }
        Assert-True ((Get-Content -LiteralPath (Join-Path $state 'safetynet.ps1') -Raw).Trim() -eq 'exit 0') 'het script van het net staat in de map'
        $auditNow = Get-LiveAudit
        ('METING: auditpol voor ' + $auditStart + ', na het plaatsen ' + $auditNow) | Out-Host
        if ($null -ne $auditStart) {
            Assert-True ($auditNow -in 'Failure', 'Success and Failure') 'geblokkeerde verbindingen worden nu vastgelegd (failure aan)'
        }

        $disarmDriver = @(
            '$ErrorActionPreference = ''Stop''',
            ('$RiseSafetyNetAuditBefore = ''' + [string] $result.auditBefore + ''''),
            ('$RiseSafetyNetRoot = ''' + $state + ''''),
            ('$RiseSafetyNetTaskName = ''' + $taskName + ''''),
            ('& ''' + $disarmScript + '''')
        ) -join "`n"
        $disarm = Invoke-LiveChild -DriverText $disarmDriver -Directory $work
        Assert-Equal 0 $disarm.ExitCode ('het weghalen slaagt: ' + $disarm.Error)
        $disarmLine = @($disarm.Output -split "`r?`n" | Where-Object { $_ -like 'RISE-SAFETYNET *' } | Select-Object -Last 1)
        $disarmResult = ($disarmLine[0] -replace '^RISE-SAFETYNET ', '') | ConvertFrom-Json
        Assert-True ($disarmResult.ok -eq $true -and $disarmResult.fired -eq $false -and $disarmResult.removed -eq 2) ('het weghalen is gelukt: ' + $disarmLine[0])
        ('METING: het weghalen: ' + $disarmLine[0]) | Out-Host
        foreach ($name in $taskName, ($taskName + '-Restore')) {
            Assert-True ($null -eq (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue)) "$name is weg"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $state 'safetynet.ps1'))) 'het script is weg'
        $auditAfter = Get-LiveAudit
        if ($null -ne $auditStart) { Assert-Equal $auditStart $auditAfter 'de instelling van auditpol is teruggezet' }

        # Een net dat al afging, blijft met rust: met een bestand safetynet.txt verandert het weghalen niets.
        New-Item -ItemType Directory -Path $state -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $state 'safetynet.txt') -Value 'EINDE veiligheidsnet' -Encoding Ascii
        $fired = Invoke-LiveChild -DriverText $disarmDriver -Directory $work
        $firedLine = @($fired.Output -split "`r?`n" | Where-Object { $_ -like 'RISE-SAFETYNET *' } | Select-Object -Last 1)
        $firedResult = ($firedLine[0] -replace '^RISE-SAFETYNET ', '') | ConvertFrom-Json
        Assert-True ($firedResult.fired -eq $true) ('een bestand betekent: het net ging af: ' + $firedLine[0])
        Assert-True (Test-Path -LiteralPath (Join-Path $state 'safetynet.txt')) 'en het bestand blijft staan'
    }
    finally {
        Remove-LiveTask -Name $taskName
        Remove-LiveTask -Name ($taskName + '-Restore')
        if ($null -ne $auditStart -and (Get-LiveAudit) -ne $auditStart) { Set-LiveAudit -Setting $auditStart }
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ImageTest -Name 'Live: SafetyNet.ps1 draait met alle echte bronnen en het echte herstel, in FullLanguage en in Constrained Language Mode (met netsh, het register en schtasks.exe als terugval)' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-net-run-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-net-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        foreach ($mode in 'FullLanguage', 'ConstrainedLanguage') {
            $root = Join-Path $work $mode
            $state = Join-Path $root 'state'
            foreach ($folder in 'state', 'logs') { New-Item -ItemType Directory -Path (Join-Path $root $folder) -Force | Out-Null }
            $agentLog = Join-Path $root 'WaAppAgent.log'
            Set-Content -LiteralPath $agentLog -Value @('[00000011] [12/24/2026 09:03:01.55] [INFO] Heartbeat: sent', '[00000010] [12/24/2026 09:08:59.12] [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80') -Encoding Ascii
            Set-Content -LiteralPath (Join-Path $root 'logs\apply-profile.log') -Value @('2026-12-24T09:07:00Z start', '2026-12-24T09:08:00Z firewall toegepast: 31 stappen') -Encoding Ascii
            $driver = @(
                '$ErrorActionPreference = ''Stop''',
                ('$RiseSafetyNetRoot = ''' + $state + ''''),
                ('$RiseSafetyNetRiseRoot = ''' + $root + ''''),
                ('$RiseSafetyNetAgentLog = ''' + $agentLog + ''''),
                ('$RiseSafetyNetTaskName = ''' + $taskName + ''''),
                'if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }',
                ('& ''' + $netScript + ''' -Minutes 12')
            ) -join "`n"
            $started = Get-Date
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage ($mode -eq 'ConstrainedLanguage') -TimeoutSeconds 300
            $seconds = [int] ((Get-Date) - $started).TotalSeconds
            ('METING: het net in ' + $mode + ' duurde ' + $seconds + ' seconden; afsluitcode ' + $child.ExitCode) | Out-Host
            Assert-Equal 0 $child.ExitCode ("het kindproces slaagt ($mode): " + $child.Error)
            Assert-True ($seconds -lt 150) "$mode : het net is klaar binnen het budget van 150 seconden ($seconds)"
            $file = Join-Path $state 'safetynet.txt'
            Assert-True (Test-Path -LiteralPath $file) "$mode : het bestand bestaat"
            $lines = @(Get-Content -LiteralPath $file)
            ('METING: ' + $mode + ': ' + $lines.Count + ' regels in safetynet.txt') | Out-Host
            foreach ($line in @($lines | Where-Object { $_ -match '^(PROFIEL|PROFIELEN|REGELS|REGEL |SIDTYPE|BLOKKADES|APPLOCKER|DIENST|WAAPPAGENT|APPLY-PROFILE (firewall|stap|het laatst)|HERSTEL|EINDE)' })) {
                ('METING: ' + $mode + ' > ' + $line) | Out-Host
            }
            Assert-True ($lines.Count -le 275) "$mode : hoogstens ongeveer 260 regels ($($lines.Count))"
            Assert-True ($lines[0] -match '^== RISE veiligheidsnet') "$mode : het bestand begint met de kop"
            Assert-True ($lines[$lines.Count - 1] -match '^EINDE veiligheidsnet \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}Z$') "$mode : het bestand eindigt met EINDE ($($lines[$lines.Count - 1]))"
            Assert-True (@($lines | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode : alleen ASCII"
            Assert-True (@($lines | Where-Object { $_ -match $guidPattern }).Count -eq 0) "$mode : geen GUID"
            Assert-True (@($lines | Where-Object { $_ -match '(?i)runneradmin' }).Count -eq 0) "$mode : geen naam van een gebruiker"

            # Drie profielen, ook als de cmdlet niet laadt (dan van netsh).
            $profileLines = @($lines | Where-Object { $_ -match '^PROFIEL (Domain|Private|Public): ' })
            Assert-Equal 3 $profileLines.Count "$mode : drie firewallprofielen"
            $ruleLines = @($lines | Where-Object { $_ -match '^REGELS in de (ActiveStore|PersistentStore)' })
            Assert-Equal 1 $ruleLines.Count "$mode : een regel met het aantal firewallregels ($($ruleLines -join ' | '))"
            Assert-Equal 4 @($lines | Where-Object { $_ -match '^REGEL rise-(wireserver-guest-agent|wireserver-rdagent|imds-guest-agent|azure-https-guest-agent): ' }).Count "$mode : de vier regels van de agent hebben een regel"
            Assert-Equal 4 @($lines | Where-Object { $_ -match '^SIDTYPE (WindowsAzureGuestAgent|RdAgent|RDAgentBootLoader|TermService): ' }).Count "$mode : het type service-SID van vier diensten"
            Assert-True (@($lines | Where-Object { $_ -match '^SIDTYPE TermService: ' }).Count -eq 1) "$mode : sc.exe qsidtype is geprobeerd voor TermService"
            Assert-Equal 5 @($lines | Where-Object { $_ -match '^DIENST ' }).Count "$mode : vijf diensten"
            Assert-True ($lines -contains 'WAAPPAGENT regels met forbidden by its access permissions: 1') "$mode : WaAppAgent.log is doorzocht"
            Assert-True (@($lines | Where-Object { $_ -match '^WAAPPAGENT laatste heartbeat: .*Heartbeat: sent' }).Count -eq 1) "$mode : de laatste heartbeat staat erin"
            Assert-True (@($lines | Where-Object { $_ -match '^APPLY-PROFILE firewall toegepast: 1 keer' }).Count -eq 1) "$mode : apply-profile.log is gelezen"

            # Het herstel is echt gebeurd en de taken (die niet bestonden) zijn netjes afgehandeld.
            Assert-True (@($lines | Where-Object { $_ -match '^HERSTEL (Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow|netsh advfirewall set \(domainprofile, privateprofile, publicprofile\) firewallpolicy <inkomend zoals het was>,allowoutbound): gelukt$' }).Count -eq 1) "$mode : het herstel is gelukt (de regel zegt hoe)"
            Assert-True ($lines -notcontains 'HERSTEL NIET GELUKT: minstens een profiel blokkeert uitgaand nog') "$mode : geen profiel blokkeert uitgaand nog"
            Assert-True (@($lines | Where-Object { $_ -match '^HERSTEL erna: Domain=Allow, Private=Allow, Public=Allow$' }).Count -eq 1) "$mode : de lezing erna: alles Allow"
            Assert-Equal 2 @($lines | Where-Object { $_ -match '^HERSTEL taak RISE-live-net-[0-9a-f]+(-Restore)?: (bestond niet|verwijderd)' }).Count "$mode : beide taken afgehandeld"
            if ($mode -eq 'ConstrainedLanguage') {
                $fallback = @($lines | Where-Object { $_ -match 'is de terugval' })
                ('METING: in Constrained Language Mode ' + $(if ($fallback.Count -gt 0) { 'laadt NetSecurity niet en is een terugval gebruikt (' + $fallback.Count + ' regels)' } else { 'laadt NetSecurity wel: er is geen terugval nodig geweest' }) + ' op deze runner') | Out-Host
            }
        }
        $inboundLines = @(Get-Content -LiteralPath (Join-Path $work 'FullLanguage\state\safetynet.txt') | Where-Object { $_ -match '^PROFIEL ' })
        $inboundLinesClm = @(Get-Content -LiteralPath (Join-Path $work 'ConstrainedLanguage\state\safetynet.txt') | Where-Object { $_ -match '^PROFIEL ' })
        ('METING: de profielen in FullLanguage: ' + ($inboundLines -join ' | ')) | Out-Host
        ('METING: de profielen in Constrained Language Mode: ' + ($inboundLinesClm -join ' | ')) | Out-Host
    }
    finally {
        Remove-LiveTask -Name $taskName
        Remove-LiveTask -Name ($taskName + '-Restore')
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ImageTest -Name 'Live: SafetyNet.ps1 leest de echte WaAppAgent.log van de runner (alleen lezen, de runner is zelf een Azure-VM) en meldt wat erin staat' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-net-agentlog-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-net-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        $state = Join-Path $work 'state'
        New-Item -ItemType Directory -Path $state -Force | Out-Null
        # Geen $RiseSafetyNetAgentLog: het script gebruikt het echte pad C:\WindowsAzure\Logs\WaAppAgent.log. Alleen de tijdelijke map en de taaknaam zijn van de toets.
        $driver = @(
            '$ErrorActionPreference = ''Stop''',
            ('$RiseSafetyNetRoot = ''' + $state + ''''),
            ('$RiseSafetyNetRiseRoot = ''' + $work + ''''),
            ('$RiseSafetyNetTaskName = ''' + $taskName + ''''),
            ('& ''' + $netScript + ''' -Minutes 12')
        ) -join "`n"
        $child = Invoke-LiveChild -DriverText $driver -Directory $work
        Assert-Equal 0 $child.ExitCode ('het kindproces slaagt: ' + $child.Error)
        $lines = @(Get-Content -LiteralPath (Join-Path $state 'safetynet.txt'))
        Assert-True ($lines[$lines.Count - 1] -match '^EINDE veiligheidsnet ') 'het bestand eindigt met EINDE'
        # Alleen de samenvattende regels komen in het log, niet de laatste 40 regels van het logboek: dat is tekst van een VM van GitHub.
        $agent = @($lines | Where-Object { $_ -match '^WAAPPAGENT (het bestand bestaat niet|doorzocht|regels met|laatste)' })
        Assert-True ($agent.Count -ge 1) 'het net meldt iets over WaAppAgent.log'
        foreach ($line in $agent) { ('METING: ' + $line) | Out-Host }
        $services = @($lines | Where-Object { $_ -match '^DIENST (WindowsAzureGuestAgent|RdAgent): ' })
        foreach ($line in $services) { ('METING: ' + $line) | Out-Host }
        $sid = @($lines | Where-Object { $_ -match '^SIDTYPE (WindowsAzureGuestAgent|RdAgent|RDAgentBootLoader): ' })
        foreach ($line in $sid) { ('METING: ' + $line) | Out-Host }
        Assert-True (@($lines | Where-Object { $_ -match $guidPattern }).Count -eq 0) 'geen GUID in het bestand'
    }
    finally {
        Remove-LiveTask -Name $taskName
        Remove-LiveTask -Name ($taskName + '-Restore')
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
