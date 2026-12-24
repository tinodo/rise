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
#      apply-profile.log in de tijdelijke map). Het net stelt eerst vast of de VM-agent gezond is en herstelt de verbinding alleen als hij dat niet is: de toets draait twee
#      scenario's, een log met een geweigerde verbinding in de laatste minuten (ongezond: het herstel gebeurt echt, Set-NetFirewallProfile met de standaard voor uitgaand
#      verkeer op Allow; op deze wegwerp-runner onschadelijk, want de standaard staat er al op Allow en het inkomende beleid verandert niet) en een log met alleen een verse
#      heartbeat (gezond: er komt GEEN herstel). De tijden in de nagemaakte logs zijn die van nu, want de agent beoordeelt de laatste minuten. Elk scenario draait in FullLanguage
#      en in een proces dat zichzelf in Constrained Language Mode zet (de gehandhaafde ronde van de test-VM laat Run Command daarin draaien; WDAC zelf is hier niet te proeven); de
#      twee vormen van de tijd in WaAppAgent.log komen aan bod. In die taalmodus laadt NetSecurity niet: dan zijn netsh advfirewall, reg.exe en schtasks.exe de terugval, ook voor
#      het herstel.
#   3. Het besluit met de echte WaAppAgent.log van de runner (alleen lezen): wat de runner meldt staat in regels METING, ook de leeftijd van de nieuwste regel en de afstand tussen
#      de heartbeats; dat is de meting die de grenzen van het besluit (3 minuten, 5 minuten) onderbouwt, op een Azure-VM van GitHub en niet op de test-VM.
#
# Wat de runner zelf bepaalt (hoeveel regels, welke diensten, of Security 5157 gebeurtenissen heeft) staat in regels METING en laat de toets niet mislukken. Een afwijkende
# structuur van het bestand, een teken buiten ASCII, een GUID, een ontbrekend EINDE, een herstel dat niet slaagt (of juist wel gebeurt bij een gezonde agent) en taken die
# blijven staan laten hem wel mislukken.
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

# Een nagemaakte WaAppAgent.log met de tijden van nu (de agent beoordeelt de laatste minuten): een heartbeat van een minuut geleden en een van seconden geleden en, bij het scenario
# ongezond, een geweigerde verbinding van seconden geleden. Iso kiest de vorm van de tijd: ISO 8601 in UTC (zo schrijft de agent op de runner) of de oudere vorm in lokale tijd.
function New-FakeAgentLog {
    param([Parameter(Mandatory)] [string] $Scenario, [Parameter(Mandatory)] [bool] $Iso)
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $stamp = {
        param([int] $SecondsAgo)
        if ($Iso) { return '[0000001A] ' + (Get-Date).ToUniversalTime().AddSeconds(-1 * $SecondsAgo).ToString('yyyy-MM-ddTHH:mm:ss.ffZ', $culture) }
        return '[0000001A] [' + (Get-Date).AddSeconds(-1 * $SecondsAgo).ToString('MM/dd/yyyy HH:mm:ss.ff', $culture) + ']'
    }
    $lines = @(((& $stamp 65) + ' [INFO] Heartbeat: sent'), ((& $stamp 5) + ' [INFO] Heartbeat: sent'))
    if ($Scenario -eq 'ongezond') { $lines += ((& $stamp 4) + ' [ERROR] An attempt was made to access a socket in a way forbidden by its access permissions 168.63.129.16:80') }
    return $lines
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

Invoke-ImageTest -Name 'Live: SafetyNet.ps1 draait met alle echte bronnen: bij een ongezonde agent herstelt het echt, bij een gezonde agent doet het niets, in FullLanguage en in Constrained Language Mode (met netsh, het register en schtasks.exe als terugval)' -Action {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-net-run-' + [guid]::NewGuid().ToString('N'))
    $taskName = 'RISE-live-net-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
    try {
        New-Item -ItemType Directory -Path $work -Force | Out-Null
        $cases = @(
            @{ Scenario = 'ongezond'; Mode = 'FullLanguage' }, @{ Scenario = 'ongezond'; Mode = 'ConstrainedLanguage' },
            @{ Scenario = 'gezond'; Mode = 'FullLanguage' }, @{ Scenario = 'gezond'; Mode = 'ConstrainedLanguage' })
        foreach ($case in $cases) {
            $scenario = [string] $case.Scenario
            $clm = ($case.Mode -eq 'ConstrainedLanguage')
            $mode = $scenario + '/' + $case.Mode
            $root = Join-Path $work ($scenario + '-' + $case.Mode)
            $state = Join-Path $root 'state'
            foreach ($folder in 'state', 'logs') { New-Item -ItemType Directory -Path (Join-Path $root $folder) -Force | Out-Null }
            $agentLog = Join-Path $root 'WaAppAgent.log'
            Set-Content -LiteralPath $agentLog -Value (New-FakeAgentLog -Scenario $scenario -Iso (-not $clm)) -Encoding Ascii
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
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage $clm -TimeoutSeconds 300
            $seconds = [int] ((Get-Date) - $started).TotalSeconds
            ('METING: het net in ' + $mode + ' duurde ' + $seconds + ' seconden; afsluitcode ' + $child.ExitCode) | Out-Host
            Assert-Equal 0 $child.ExitCode ("het kindproces slaagt ($mode): " + $child.Error)
            Assert-True ($seconds -lt 150) "$mode : het net is klaar binnen het budget van 150 seconden ($seconds)"
            $file = Join-Path $state 'safetynet.txt'
            Assert-True (Test-Path -LiteralPath $file) "$mode : het bestand bestaat"
            $lines = @(Get-Content -LiteralPath $file)
            ('METING: ' + $mode + ': ' + $lines.Count + ' regels in safetynet.txt') | Out-Host
            foreach ($line in @($lines | Where-Object { $_ -match '^(PROFIEL|PROFIELEN|REGELS|REGEL |SIDTYPE|BLOKKADES|APPLOCKER|DIENST|WAAPPAGENT|APPLY-PROFILE (firewall|stap|het laatst)|BESLUIT|GEEN HERSTEL|HERSTEL|OPRUIMEN|EINDE)' })) {
                ('METING: ' + $mode + ' > ' + $line) | Out-Host
            }
            Assert-True ($lines.Count -le 290) "$mode : hoogstens ongeveer 260 regels en de regels van het besluit en het slot ($($lines.Count))"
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
            $forbiddenCount = $(if ($scenario -eq 'ongezond') { 1 } else { 0 })
            Assert-True ($lines -contains ('WAAPPAGENT regels met forbidden by its access permissions: ' + $forbiddenCount)) "$mode : WaAppAgent.log is doorzocht"
            Assert-True (@($lines | Where-Object { $_ -match '^WAAPPAGENT laatste heartbeat: .*Heartbeat: sent' }).Count -eq 1) "$mode : de laatste heartbeat staat erin"
            Assert-True (@($lines | Where-Object { $_ -match '^APPLY-PROFILE firewall toegepast: 1 keer' }).Count -eq 1) "$mode : apply-profile.log is gelezen"

            # Het besluit: een regel BESLUIT met de uitkomst, de feiten ervoor en daarna het herstel of juist niets.
            Assert-Equal 1 @($lines | Where-Object { $_ -match '^BESLUIT (gezond|ongezond): ' }).Count "$mode : een besluit"
            Assert-True (@($lines | Where-Object { $_ -match '^BESLUIT nieuwste regel: .* \(\d+ seconden oud\)$' }).Count -eq 1) "$mode : de leeftijd van de nieuwste regel staat erin (de tijd in het log is gelezen)"
            Assert-True (@($lines | Where-Object { $_ -match '^BESLUIT laatste heartbeat: .* \(\d+ seconden oud\)$' }).Count -eq 1) "$mode : de leeftijd van de laatste heartbeat staat erin"
            Assert-True ($lines -contains ('BESLUIT regels met forbidden by its access permissions in het venster: ' + $forbiddenCount)) "$mode : de geweigerde verbindingen in het venster zijn geteld"
            if ($scenario -eq 'ongezond') {
                Assert-True (@($lines | Where-Object { $_ -match '^BESLUIT ongezond: 1 regels met forbidden by its access permissions in de laatste 3 minuten; de standaard voor uitgaand verkeer gaat op Allow$' }).Count -eq 1) "$mode : ongezond, om de geweigerde verbinding"
                # Het herstel is echt gebeurd en de taken (die niet bestonden) zijn netjes afgehandeld.
                Assert-True (@($lines | Where-Object { $_ -match '^HERSTEL (Set-NetFirewallProfile -Profile Domain,Private,Public -DefaultOutboundAction Allow|netsh advfirewall set \(domainprofile, privateprofile, publicprofile\) firewallpolicy <inkomend zoals het was>,allowoutbound): gelukt$' }).Count -eq 1) "$mode : het herstel is gelukt (de regel zegt hoe)"
                Assert-True ($lines -notcontains 'HERSTEL NIET GELUKT: minstens een profiel blokkeert uitgaand nog') "$mode : geen profiel blokkeert uitgaand nog"
                Assert-True (@($lines | Where-Object { $_ -match '^HERSTEL erna: Domain=Allow, Private=Allow, Public=Allow$' }).Count -eq 1) "$mode : de lezing erna: alles Allow"
                Assert-Equal 2 @($lines | Where-Object { $_ -match '^HERSTEL taak RISE-live-net-[0-9a-f]+(-Restore)?: (bestond niet|verwijderd)' }).Count "$mode : beide taken afgehandeld"
                Assert-Equal 0 @($lines | Where-Object { $_ -match '^GEEN HERSTEL ' }).Count "$mode : geen regel die zegt dat er niets is hersteld"
            }
            else {
                Assert-True (@($lines | Where-Object { $_ -match '^BESLUIT gezond: de agent logt, de heartbeat is vers en er zijn geen geweigerde verbindingen of mislukte opvragen van de goal state in het venster; de verbinding wordt NIET hersteld$' }).Count -eq 1) "$mode : gezond"
                Assert-True ($lines -contains 'GEEN HERSTEL de standaard voor uitgaand verkeer is niet veranderd: het net deed niets aan de firewall') "$mode : het net deed niets aan de firewall"
                Assert-True (@($lines | Where-Object { $_ -match '^GEEN HERSTEL profielen nu: Domain=\w+, Private=\w+, Public=\w+$' }).Count -eq 1) "$mode : de profielen zoals ze zijn gebleven"
                Assert-Equal 0 @($lines | Where-Object { $_ -match '^HERSTEL ' }).Count "$mode : er is niets hersteld (geen enkele regel HERSTEL)"
                Assert-Equal 2 @($lines | Where-Object { $_ -match '^OPRUIMEN taak RISE-live-net-[0-9a-f]+(-Restore)?: (bestond niet|verwijderd)' }).Count "$mode : beide taken zijn alleen opgeruimd"
            }
            if ($clm) {
                $fallback = @($lines | Where-Object { $_ -match 'is de terugval' })
                ('METING: in Constrained Language Mode ' + $(if ($fallback.Count -gt 0) { 'laadt NetSecurity niet en is een terugval gebruikt (' + $fallback.Count + ' regels)' } else { 'laadt NetSecurity wel: er is geen terugval nodig geweest' }) + ' op deze runner') | Out-Host
            }
        }
        foreach ($case in $cases) {
            $profiles = @(Get-Content -LiteralPath (Join-Path $work ($case.Scenario + '-' + $case.Mode + '\state\safetynet.txt')) | Where-Object { $_ -match '^PROFIEL ' })
            ('METING: de profielen in ' + $case.Scenario + '/' + $case.Mode + ': ' + ($profiles -join ' | ')) | Out-Host
        }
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

        # Het besluit van het net over de echte log van de runner. Is de agent gezond, dan doet het net niets; anders herstelt het (op deze runner onschadelijk). Dat is een METING: de
        # toets mislukt er niet op, maar er moet wel een besluit zijn, en een gezond besluit gaat niet samen met een herstel.
        foreach ($line in @($lines | Where-Object { $_ -match '^(BESLUIT|GEEN HERSTEL|HERSTEL) ' })) { ('METING: ' + $line) | Out-Host }
        $verdict = @($lines | Where-Object { $_ -match '^BESLUIT (gezond|ongezond): ' })
        Assert-Equal 1 $verdict.Count 'het net neemt een besluit over de echte log'
        if ($verdict[0] -match '^BESLUIT gezond: ') { Assert-Equal 0 @($lines | Where-Object { $_ -match '^HERSTEL ' }).Count 'een gezonde agent geeft geen herstel' }

        # De echte log van de runner, alleen lezen: hoe oud is de nieuwste regel, hoe ver liggen de heartbeats uit elkaar en hoe ziet een regel eruit? Dat onderbouwt de grenzen van
        # het besluit (3 minuten en 5 minuten), die een keuze van de pipeline zijn en niet door Microsoft zijn gedocumenteerd. De tekst van de regels komt niet in het log: alleen
        # tijden, tellingen en de vorm van een regel met de cijfers als #.
        $realLog = 'C:\WindowsAzure\Logs\WaAppAgent.log'
        if (-not (Test-Path -LiteralPath $realLog)) { 'METING: C:\WindowsAzure\Logs\WaAppAgent.log bestaat niet op deze runner' | Out-Host }
        else {
            $tail = @(Get-Content -LiteralPath $realLog -Tail 20000)
            $pattern = '^\[[0-9A-Fa-f]+\]\s+\[?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z|\d{2}/\d{2}/\d{4} \d{2}:\d{2}:\d{2}(?:\.\d+)?)\]?\s'
            $dated = @()
            $beats = @()
            $goalShapes = @()
            $goalExact = 0
            $firstShape = ''
            foreach ($entry in $tail) {
                $text = [string] $entry
                $m = [regex]::Match($text, $pattern)
                if (-not $m.Success) { continue }
                $time = $null
                try { $time = [datetime] $m.Groups[1].Value } catch { continue }
                if ($dated.Count -eq 0) { $firstShape = [regex]::Replace($text, '\d', '#'); if ($firstShape.Length -gt 70) { $firstShape = $firstShape.Substring(0, 70) } }
                $dated += $time
                if ($text -like '*heartbeat*') { $beats += $time }
                if ($text -like '*goal state*') {
                    $shape = [regex]::Replace($text, '\d', '#')
                    if ($shape.Length -gt 110) { $shape = $shape.Substring(0, 110) }
                    $goalShapes += $shape
                }
                if ($text -like '*Unable to retrieve the Fabric goal state*') { $goalExact++ }
            }
            ('METING: WaAppAgent.log van de runner: ' + $tail.Count + ' regels gelezen (hoogstens 20000), ' + $dated.Count + ' met een tijd die het besluit kan lezen; de vorm van de eerste: ' + $firstShape) | Out-Host
            if ($dated.Count -gt 0) {
                $newest = ($dated | Sort-Object | Select-Object -Last 1)
                ('METING: de nieuwste regel in WaAppAgent.log is ' + [int] ((Get-Date) - $newest).TotalSeconds + ' seconden oud (de grens van het besluit is 180)') | Out-Host
            }
            $sortedBeats = @($beats | Sort-Object)
            ('METING: ' + $sortedBeats.Count + ' regels met heartbeat in het gelezen deel') | Out-Host
            if ($sortedBeats.Count -ge 2) {
                $recent = @($sortedBeats | Select-Object -Last 16)
                $gaps = @()
                for ($i = 1; $i -lt $recent.Count; $i++) { $gaps += [int] ($recent[$i] - $recent[$i - 1]).TotalSeconds }
                $sortedGaps = @($gaps | Sort-Object)
                ('METING: de laatste ' + $recent.Count + ' heartbeats liggen ' + $sortedGaps[0] + ' (kleinste), ' + $sortedGaps[[int] [math]::Floor($sortedGaps.Count / 2)] + ' (mediaan) en ' + $sortedGaps[$sortedGaps.Count - 1] + ' (grootste) seconden uit elkaar; de laatste is ' + [int] ((Get-Date) - $recent[$recent.Count - 1]).TotalSeconds + ' seconden oud (de grens van het besluit is 300)') | Out-Host
            }
            ('METING: regels met goal state: ' + $goalShapes.Count + ', waarvan ' + $goalExact + ' met de tekst Unable to retrieve the Fabric goal state (die tekst is in het besluit een aanname)') | Out-Host
            foreach ($shape in @($goalShapes | Select-Object -Unique | Select-Object -First 3)) { ('METING: vorm van een regel met goal state: ' + $shape) | Out-Host }
        }
    }
    finally {
        Remove-LiveTask -Name $taskName
        Remove-LiveTask -Name ($taskName + '-Restore')
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Invoke-ImageTest -Name 'Live: Read-EndState.ps1 draait met alle echte bronnen (alleen lezen) in FullLanguage en in Constrained Language Mode: geldige uitvoer van minder dan 4096 tekens, de runner verandert niet en wat de runner meldt staat in regels METING' -Action {
    $endScript = Join-Path $runcommand 'Read-EndState.ps1'
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-endstate-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null
    $profilesBefore = @(Get-NetFirewallProfile -PolicyStore ActiveStore | ForEach-Object { "$($_.Name)=$($_.Enabled)/$($_.DefaultInboundAction)/$($_.DefaultOutboundAction)" })
    $auditBefore = Get-LiveAudit
    try {
        $stamp = { param([int] $MinutesAgo) (Get-Date).ToUniversalTime().AddMinutes(-1 * $MinutesAgo).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }
        $outputs = @{}
        foreach ($mode in 'FullLanguage', 'ConstrainedLanguage') {
            # De echte bronnen: geen $RiseEndStateProviders en geen $RiseEndStateAgentLog (het echte pad C:\WindowsAzure\Logs\WaAppAgent.log). Alleen de twee tijden komen van de toets.
            $driver = @(
                '$ErrorActionPreference = ''Stop''',
                ('$RiseEndStateSince = ''' + (& $stamp 60) + ''''),
                ('$RiseEndStateSplit = ''' + (& $stamp 10) + ''''),
                'if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }',
                ('& ''' + $endScript + '''')
            ) -join "`n"
            $child = Invoke-LiveChild -DriverText $driver -Directory $work -ConstrainedLanguage ($mode -eq 'ConstrainedLanguage')
            Assert-Equal 0 $child.ExitCode ("$mode : het kindproces slaagt: " + $child.Error)
            $outputs[$mode] = $child.Output
            $lines = @($child.Output -split "`r?`n" | Where-Object { $_.Trim() })
            Assert-True ($lines.Count -ge 8) "$mode : de uitvoer heeft regels ($($lines.Count))"
            Assert-Equal 'ENDSTATE begin' $lines[0] "$mode : de eerste regel is de markering"
            Assert-True ($lines[$lines.Count - 1] -match '^RISE-ENDSTATE \{"ok":true,') "$mode : de laatste regel is de resultaatregel"
            Assert-True ($child.Output.Length -lt 4096) "$mode : de uitvoer past in de 4096 tekens van Run Command ($($child.Output.Length) tekens)"
            Assert-True ($child.Output -cmatch '\A[\x20-\x7e\r\n]+\z') "$mode : alleen ASCII"
            Assert-True ($child.Output -notmatch $guidPattern) "$mode : geen GUID in de uitvoer"
            Assert-True ($child.Output -notmatch '(?i)runneradmin') "$mode : geen naam van een gebruiker"
            Assert-True ($child.Output -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert') "$mode : geen blokkade van de taalmode"
            $json = ($lines[$lines.Count - 1] -replace '^RISE-ENDSTATE ', '') | ConvertFrom-Json
            Assert-True ($json.audit -in 'none', 'success', 'failure', 'both', 'unknown') "$mode : de controle op mislukte verbindingen is een bekende code ($($json.audit))"
            Assert-True ($json.agent -in 'healthy', 'unhealthy', 'unknown') "$mode : het besluit over de agent is een bekende code ($($json.agent))"
            $profileLines = @($lines | Where-Object { $_ -match '^PROFIEL (Domain|Private|Public): Enabled=(True|False|onbekend); In=\w+; Out=\w+' })
            Assert-Equal 3 $profileLines.Count "$mode : drie profielen"
            Assert-True ($json.outbound -in 'Block', 'Allow', 'mixed') "$mode : de standaard voor uitgaand verkeer is gelezen ($($json.outbound))"
            Assert-Equal 1 @($lines | Where-Object { $_ -match '^REGELS rise-\*: \d+ ingeschakeld van \d+' }).Count "$mode : het aantal regels rise-*"
            Assert-Equal 1 @($lines | Where-Object { $_ -match '^AGENT BESLUIT (gezond|ongezond): ' }).Count "$mode : een besluit over de agent"
            if ($mode -eq 'ConstrainedLanguage') {
                Assert-True (@($profileLines | Where-Object { $_ -match '\(netsh\)$' }).Count -eq 3) 'zonder NetSecurity (Constrained Language Mode) zijn de profielen van netsh'
            }
            else {
                Assert-True (@($profileLines | Where-Object { $_ -match '\(netsh\)$' }).Count -eq 0) 'in FullLanguage komen de profielen van de cmdlet'
            }
            # Wat de runner meldt: alleen regels zonder namen van programma's of adressen (de groepen blokkades staan niet in het log: ze noemen programma's en adressen van een VM van GitHub).
            foreach ($line in @($lines | Where-Object { $_ -match '^(TIJD|AUDIT|PROFIEL|REGELS|BLOKKADES|AGENT) ' -or $_ -match '^RISE-ENDSTATE ' })) { ("METING $mode : " + $line) | Out-Host }
        }
        # Dezelfde gegevens in beide taalmodi (op de tijden van de uitvoer na): de resultaatregel is gelijk, op de aantallen na die tussen de twee runs kunnen verschuiven.
        $jsonFull = (@($outputs['FullLanguage'] -split "`r?`n" | Where-Object { $_ -like 'RISE-ENDSTATE *' })[0] -replace '^RISE-ENDSTATE ', '') | ConvertFrom-Json
        $jsonClm = (@($outputs['ConstrainedLanguage'] -split "`r?`n" | Where-Object { $_ -like 'RISE-ENDSTATE *' })[0] -replace '^RISE-ENDSTATE ', '') | ConvertFrom-Json
        Assert-Equal $jsonFull.audit $jsonClm.audit 'de instelling van de controle is in beide taalmodi gelijk'
        Assert-Equal $jsonFull.outbound $jsonClm.outbound 'de standaard voor uitgaand verkeer is in beide taalmodi gelijk'
        Assert-Equal $jsonFull.firewallOn $jsonClm.firewallOn 'of de firewall aan staat is in beide taalmodi gelijk'
        # Alleen lezen: de profielen en de instelling van auditpol zijn na het lezen zoals ervoor.
        $profilesAfter = @(Get-NetFirewallProfile -PolicyStore ActiveStore | ForEach-Object { "$($_.Name)=$($_.Enabled)/$($_.DefaultInboundAction)/$($_.DefaultOutboundAction)" })
        Assert-Equal ($profilesBefore -join ',') ($profilesAfter -join ',') 'de firewallprofielen zijn niet veranderd'
        Assert-Equal $auditBefore (Get-LiveAudit) 'de instelling van auditpol is niet veranderd'
    }
    finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
