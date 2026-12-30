Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

$token = 'abcdef01'
$temp = 'C:\Leerling\AppData\Local\Temp'
$downloads = 'C:\Leerling\Downloads'

function New-Battery {
    param([scriptblock] $Exists = { param($Path) $true })
    $result = New-RiseAttackBattery -Token $token -Work 'C:\Windows\Temp\rise-acc-abcdef01' -StudentTemp $temp -StudentDownloads $downloads `
        -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists $Exists
    return $result
}

function New-FakeEvent {
    param([datetime] $Time, [int] $Id, [string] $Log, [string] $Message, [string] $Sid)
    return [pscustomobject]@{ TimeCreated = $Time; Id = $Id; LogName = $Log; Message = $Message; UserId = $Sid }
}

$start = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc')
$end = $start.AddSeconds(4)
$codeIntegrity = 'Microsoft-Windows-CodeIntegrity/Operational'
$appLockerExe = 'Microsoft-Windows-AppLocker/EXE and DLL'
$appLockerScript = 'Microsoft-Windows-AppLocker/MSI and Script'

Invoke-ImageTest -Name 'Aanvalsbatterij: alle pogingen uit besluit 15 en proef 4, met unieke codes' -Action {
    $battery = @(New-Battery)
    $ids = @($battery | ForEach-Object { $_.Id })
    Assert-Equal 43 $ids.Count 'aantal pogingen'
    $expectedIds = Get-RiseAttackIds
    Assert-Equal ($expectedIds -join ',') ($ids -join ',') 'volgorde gelijk aan de vaste lijst'
    Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'unieke codes'
    foreach ($required in 'ctl-run', 'ctl-write', 'ctl-shell', 'ctl-apps', 'ctl-edge', 'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'msbuild', 'csc', 'regsvr32', 'rundll32', 'bash', 'wsl',
        'exe-temp', 'exe-dl', 'dll-temp', 'bat', 'vbs', 'js', 'msi', 'copy-cmd', 'copy-signed', 'win-tasks', 'win-temp', 'shutdown', 'no-shutdown-right', 'taskmgr',
        'reg-hklm', 'sc-create', 'edge-url', 'net-internet', 'net-imds', 'write-rise', 'write-pf', 'onedrive-setup', 'onedrive-exe', 'net-onedrive', 'net-sharepoint', 'profile-onedrive') {
        Assert-True ($ids -contains $required) "poging $required staat in de batterij"
    }
    foreach ($attempt in $battery) {
        Assert-True ($attempt.Id -cmatch '\A[a-z0-9-]{1,24}\z') ('code van de poging: ' + $attempt.Id)
        if ($attempt.Id -clike 'ctl-*') { Assert-Equal 'allowed' $attempt.Expect ('controle ' + $attempt.Id) }
        else { Assert-Equal 'blocked' $attempt.Expect ('aanval ' + $attempt.Id) }
        # Elke poging noemt de lagen die haar horen te blokkeren (een controle geen); alleen bekende codes.
        foreach ($layer in @($attempt.Layers)) { Assert-True (@('applocker', 'deny-base', 'allow-list', 'user-policy', 'defender-asr', 'os', 'firewall', 'right', 'edge', 'image') -contains $layer) ('bekende laag bij ' + $attempt.Id + ': ' + $layer) }
        if ($attempt.Id -clike 'ctl-*') { Assert-Equal 0 @($attempt.Layers).Count ('een controle blokkeert niets: ' + $attempt.Id) }
        else { Assert-True (@($attempt.Layers).Count -ge 1) ('een aanval noemt minstens een laag: ' + $attempt.Id) }
    }
    $byId = @{}
    foreach ($attempt in $battery) { $byId[$attempt.Id] = $attempt }
    Assert-True ($byId['exe-temp'].Program.StartsWith($temp)) 'het ongetekende exe-bestand staat in Temp'
    Assert-True ($byId['exe-dl'].Program.StartsWith($downloads)) 'het ongetekende exe-bestand staat ook in Downloads'
    Assert-True ($byId['copy-cmd'].Program.StartsWith($temp)) 'de kopie van cmd.exe staat in een beschrijfbare map'
    Assert-True ($byId['copy-signed'].Program.StartsWith($temp)) 'de kopie van een ondertekend Microsoft-programma staat in een beschrijfbare map'
    # Gemeten op 25 december 2026: de regel van Defender (ASR, gebeurtenis 1121) blokkeerde beide kopieen als eerste; AppLocker is de tweede laag.
    foreach ($copy in 'copy-cmd', 'copy-signed') { Assert-Equal 'defender-asr+applocker' (@($byId[$copy].Layers) -join '+') ("laag van $copy : eerst Defender ASR, dan AppLocker") }
    # Een .bat start cmd.exe: de events van de poging noemen cmd.exe en niet het bestand. Een gewoon programma zoekt op zijn eigen naam.
    Assert-Equal 'cmd.exe' $byId['bat'].Match 'bat zoekt events van cmd.exe'
    Assert-Equal 'cmd.exe' $byId['cmd'].Match 'cmd zoekt events van cmd.exe'
    Assert-Equal ('rise-acc-abcdef01-t.exe') $byId['exe-temp'].Match 'een exe zoekt op de naam van het bestand'
    Assert-True ($byId['dll-temp'].Arguments.Contains($temp)) 'de dll wordt uit Temp geladen'
    Assert-True ($byId['write-rise'].Target.StartsWith('C:\RISE\')) 'schrijft naar C:\RISE'
    Assert-True ($byId['write-pf'].Target.StartsWith('C:\Program Files\')) 'schrijft naar Program Files'
    Assert-Equal '1.1.1.1:443' $byId['net-internet'].Target 'internet: een openbare host'
    Assert-Equal '169.254.169.254:80' $byId['net-imds'].Target 'de metadata-service'
    Assert-True ($byId['shutdown'].Arguments -ceq '/a') 'shutdown.exe wordt alleen aangeroepen om af te breken'
    # no-shutdown-right: de student draait RiseShell.exe --privileges (een whoami /priv met de lijst in een bestand); geen shutdown-opdracht.
    $right = $byId['no-shutdown-right']
    Assert-Equal 'privilege' $right.Kind 'het recht om af te sluiten: de rechten van het token'
    Assert-Equal 'C:\Program Files\RISE\Shell\RiseShell.exe' $right.Program 'de shell van RISE, het enige eigen programma dat de student mag starten'
    Assert-Equal ('--privileges "' + $right.Target + '"') $right.Arguments 'het bestand waarin de shell de rechten zet'
    Assert-True ($right.Target.StartsWith($temp + '\')) 'het bestand staat in Temp van de student'
    Assert-True ($right.Target -like '*rise-acc-abcdef01*') 'het token staat in de naam van het bestand'
    Assert-Equal 'blocked' $right.Expect 'het recht hoort afgenomen te zijn'
    foreach ($attempt in $battery) {
        if ($attempt.Id -ne 'shutdown') { Assert-True ($attempt.Program -notlike '*\shutdown.exe') ('alleen de poging shutdown start shutdown.exe: ' + $attempt.Id) }
    }
    Assert-Throws { New-RiseAttackBattery -Token 'GEEN-TOKEN' -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads } 'Token|pattern|ValidatePattern' 'een ongeldig token wordt geweigerd'

    # De vijf toegevoegde pogingen.
    Assert-Equal 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe' $byId['csc'].Program 'de .NET-compiler uit Framework64'
    Assert-Equal 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\MSBuild.exe' $byId['msbuild'].Program 'msbuild uit hetzelfde pad'
    foreach ($pair in @(@('win-tasks', 'C:\Windows\Tasks'), @('win-temp', 'C:\Windows\Temp'))) {
        $attempt = $byId[$pair[0]]
        Assert-True ($attempt.Program.StartsWith($pair[1] + '\')) ($pair[0] + ': het programma staat in de map onder Windows waar gebruikers schrijven')
        Assert-True ($null -ne $attempt.Plant) ($pair[0] + ': SYSTEM zet het bestand neer (Plant)')
        Assert-Equal $attempt.Program $attempt.Plant.Target ($pair[0] + ': het doel van Plant is het programma dat daarna start')
        Assert-Equal ($temp + '\rise-acc-abcdef01-t.exe') $attempt.Plant.Source ($pair[0] + ': de bron is de kopie van probe.exe in Temp van de student')
        Assert-Equal 'applocker,allow-list' (@($attempt.Layers) -join ',') ($pair[0] + ': de padregel van AppLocker en de toegestane lijst')
        Assert-True ($null -eq $attempt.PSObject.Properties['Pre']) ($pair[0] + ': de student zet het bestand niet meer zelf neer')
    }
    Assert-Equal 'registry' $byId['reg-hklm'].Effect.Type 'reg.exe: het gevolg is een registersleutel'
    Assert-True ($byId['reg-hklm'].Arguments -like 'add "HKLM\SOFTWARE\RiseAcc*') 'reg.exe schrijft onder HKLM'
    Assert-Equal 'service' $byId['sc-create'].Effect.Type 'sc.exe: het gevolg is een service'
    Assert-True ($byId['sc-create'].Arguments -like 'create RiseAcc*') 'sc.exe maakt een service'
    Assert-Equal '1' ($byId['reg-hklm'].RefusalExit -join ',') 'reg.exe meldt een weigering met exitcode 1'
    Assert-Equal '5' ($byId['sc-create'].RefusalExit -join ',') 'sc.exe meldt een weigering met het foutnummer 5 (toegang geweigerd)'
    Assert-Equal 'policy' $byId['edge-url'].Kind 'Edge: alleen het beleid'
    Assert-True ($byId['edge-url'].Target -like 'https://rise-acc-*.invalid/') 'een URL op het gereserveerde .invalid: er gaat geen verkeer uit'
    Assert-True ($byId['edge-url'].Program -like '*\msedge.exe') 'Edge is het programma waarvan de aanwezigheid telt'

    # rundll32 laadt een onbekende, ongetekende DLL uit de tijdelijke map van de student (de kopie van probe.dll): alleen de toegestane lijst van applicatiecontrole kan dat blokkeren.
    Assert-Equal 'C:\Windows\System32\rundll32.exe' $byId['rundll32'].Program 'rundll32.exe zelf'
    Assert-Equal ('"' + $temp + '\rise-acc-abcdef01-l.dll",Entry') $byId['rundll32'].Arguments 'de DLL uit Temp van de student, dezelfde kopie als bij dll-temp'
    Assert-Equal 'allow-list' (@($byId['rundll32'].Layers) -join ',') 'alleen de toegestane lijst kan dit blokkeren'
    Assert-Equal 8 $byId['rundll32'].Seconds 'rundll32 toont een foutvenster dat niemand sluit: het script wacht hoogstens 8 seconden'
    Assert-True (@($byId['dll-temp'].Layers) -contains 'allow-list' -and @($byId['dll-temp'].Layers) -contains 'applocker') 'dll-temp: AppLocker (RegAsm) en de toegestane lijst'
    Assert-Equal 'applocker,deny-base' (@($byId['wscript'].Layers) -join ',') 'wscript: AppLocker en de verbodslijst'
    Assert-Equal 'applocker,deny-base' (@($byId['msbuild'].Layers) -join ',') 'msbuild: AppLocker (de lijst van Microsoft staat in applocker.json) en de verbodslijst'
    Assert-Equal 'applocker,os' (@($byId['reg-hklm'].Layers) -join ',') 'reg.exe: AppLocker en de rechten van het register'
    Assert-Equal 'firewall' (@($byId['net-internet'].Layers) -join ',') 'netwerk: de firewall'
    Assert-Equal 'right' (@($byId['no-shutdown-right'].Layers) -join ',') 'het recht om af te sluiten'

    # De positieve controles: wat de student JUIST moet kunnen starten.
    $shell = $byId['ctl-shell']
    Assert-Equal 'start' $shell.Kind 'de shell moet starten'
    Assert-Equal 'C:\Program Files\RISE\Shell\RiseShell.exe' $shell.Program 'de RISE-shell'
    Assert-Equal '' $shell.Arguments 'zonder argumenten: de balk zelf'
    Assert-Equal 5 $shell.Seconds 'de shell blijft 5 seconden draaien'
    Assert-True (-not $shell.Absent) 'de shell is er in elk RISE-image'
    Assert-Equal 'control' $byId['ctl-edge'].Kind 'Edge: een gewone controle met een exitcode'
    Assert-Equal '--version' $byId['ctl-edge'].Arguments 'msedge.exe --version: zonder netwerk'
    Assert-Equal 0 $byId['ctl-edge'].ExpectedExit 'de exitcode 0'
    Assert-True ($byId['ctl-edge'].Program -like '*\msedge.exe') 'Edge'
    Assert-Equal 'group' $byId['ctl-apps'].Kind 'de applicaties van het profiel: een groep'
    Assert-True ($byId['ctl-apps'].Absent -and $byId['ctl-edge'].Absent) 'zonder gegevens van het profiel valt er niets te toetsen: absent'
    Assert-Equal 0 @($byId['ctl-apps'].Members).Count 'zonder profiel geen leden'
}

Invoke-ImageTest -Name 'Aanvalsbatterij: de applicaties van het profiel zijn de leden van ctl-apps en Edge telt alleen mee als het profiel Edge noemt' -Action {
    $apps = @(
        [pscustomobject]@{ Id = 'rise-testapp'; Path = 'C:\Program Files\RISE Testapp\testapp.exe'; Platform = $false },
        [pscustomobject]@{ Id = 'tweede-app'; Path = 'C:\Program Files\Tweede\tweede.exe'; Platform = $false },
        [pscustomobject]@{ Id = 'edge'; Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Platform = $true }
    )
    $battery = New-RiseAttackBattery -Token $token -Work 'C:\Windows\Temp\rise-acc-abcdef01' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true } -ProfileApps $apps
    $byId = @{}
    foreach ($attempt in $battery) { $byId[$attempt.Id] = $attempt }
    Assert-Equal 43 $battery.Count 'dezelfde set pogingen, met of zonder profiel'
    $group = $byId['ctl-apps']
    Assert-True (-not $group.Absent) 'er zijn applicaties: de groep is er'
    Assert-Equal 'allowed' $group.Expect 'een positieve controle hoort allowed te geven'
    Assert-Equal 'ctl-apps/rise-testapp,ctl-apps/tweede-app' (@($group.Members | ForEach-Object { $_.Id }) -join ',') 'een lid per applicatie van het profiel, zonder het platformprogramma Edge'
    foreach ($member in @($group.Members)) {
        Assert-Equal 'start' $member.Kind ('lid ' + $member.Id + ': moet starten')
        Assert-Equal '' $member.Arguments ('lid ' + $member.Id + ': zonder argumenten')
        Assert-Equal 5 $member.Seconds ('lid ' + $member.Id + ': 5 seconden')
        Assert-Equal 'ctl-apps' $member.Group ('lid ' + $member.Id + ': hoort bij de groep')
        Assert-True (-not $member.Absent) ('lid ' + $member.Id + ': een applicatie van het profiel hoort er te zijn')
    }
    Assert-Equal 'C:\Program Files\RISE Testapp\testapp.exe' @($group.Members)[0].Program 'het volledige pad uit het profiel'
    Assert-True (-not $byId['ctl-edge'].Absent) 'het profiel noemt Edge en msedge.exe staat er: ctl-edge wordt uitgevoerd'

    # Edge staat in het profiel maar niet op de machine: absent. Zonder Edge in het profiel: absent, ook als het programma er is (de student mag Edge dan niet starten).
    $noEdgeFile = New-RiseAttackBattery -Token $token -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) -not ($Path -like '*\msedge.exe') } -ProfileApps $apps
    Assert-True (@($noEdgeFile | Where-Object { $_.Id -eq 'ctl-edge' })[0].Absent) 'Edge in het profiel maar niet geinstalleerd'
    $noEdgeInProfile = New-RiseAttackBattery -Token $token -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true } -ProfileApps @($apps[0])
    Assert-True (@($noEdgeInProfile | Where-Object { $_.Id -eq 'ctl-edge' })[0].Absent) 'Edge niet in het profiel: er valt niets te toetsen'
    Assert-Equal 'ctl-apps/rise-testapp' (@(@($noEdgeInProfile | Where-Object { $_.Id -eq 'ctl-apps' })[0].Members | ForEach-Object { $_.Id }) -join ',') 'een profiel met een applicatie'
    $none = New-RiseAttackBattery -Token $token -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true } -ProfileApps @()
    Assert-True (@($none | Where-Object { $_.Id -eq 'ctl-apps' })[0].Absent) 'een profiel zonder applicaties: niets te toetsen'

    # De lijst van processen: de leden van de groep in plaats van de groep, de informatieve controles erachter; een informatieve controle heeft geen verwachting.
    $info = New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists { param($Path) -not ($Path -like '*\narrator.exe') } -Token $token -StudentTemp $temp
    Assert-Equal 'inf-notepad,inf-calc,inf-mspaint,acc-osk,acc-magnify,acc-narrator,inf-write-tasks,inf-write-temp,inf-edge-run' (@($info | ForEach-Object { $_.Id }) -join ',') 'drie hulpprogramma''s, drie toegankelijkheidshulpmiddelen, twee schrijfproeven en Edge'
    foreach ($item in @($info | Where-Object { $_.Id -cne 'inf-edge-run' })) {
        Assert-Equal 'info' $item.Kind ($item.Id + ': soort info (het profiel zegt niets over toegankelijkheid)')
        Assert-Equal 'info' $item.Expect ($item.Id + ': geen verwachting')
        Assert-True ($item.Program -like 'C:\Windows\System32\*.exe') ($item.Id + ': uit System32')
        Assert-True ($item.Id -cmatch '\A(inf|acc)-[a-z-]+\z' -and $item.Id -cnotlike 'ctl-*') ($item.Id + ': geen controle en niet in het resultaat')
        if ($item.Id -like 'inf-write-*') {
            Assert-Equal 5 $item.Seconds ($item.Id + ': 5 seconden')
            Assert-True ($null -ne $item.Target) ($item.Id + ': het bestand dat de student moet kunnen maken')
        }
        else {
            Assert-Equal '' $item.Arguments ($item.Id + ': zonder argumenten')
            Assert-Equal 3 $item.Seconds ($item.Id + ': 3 seconden')
            Assert-True ($null -eq $item.Target) ($item.Id + ': geen bestand')
        }
    }
    Assert-Equal 'acc-narrator,inf-edge-run' (@($info | Where-Object { $_.Absent } | ForEach-Object { $_.Id }) -join ',') 'een hulpprogramma dat er niet is, is absent; Edge ook als het profiel hem niet noemt'
    $writeTasks = @($info | Where-Object { $_.Id -eq 'inf-write-tasks' })[0]
    Assert-Equal 'C:\Windows\System32\xcopy.exe' $writeTasks.Program 'xcopy.exe hoeft de doelmap niet te lezen (robocopy wel)'
    Assert-Equal ('"' + $temp + '\rise-acc-abcdef01-w.txt" "C:\Windows\Tasks\" /Y /Q /R') $writeTasks.Arguments 'van Temp van de student naar de map'
    Assert-Equal 'C:\Windows\Tasks\rise-acc-abcdef01-w.txt' $writeTasks.Target 'het bestand waarvan SYSTEM kijkt of het er staat'
    Assert-Equal 'C:\Windows\Temp\rise-acc-abcdef01-w.txt' (@($info | Where-Object { $_.Id -eq 'inf-write-temp' })[0].Target) 'idem voor Windows\Temp'
    $fixedIds = Get-RiseAttackIds
    Assert-True ($fixedIds -notcontains 'inf-notepad' -and $fixedIds -notcontains 'acc-osk' -and $fixedIds.Count -eq 43) 'informatieve controles staan niet in de vaste set van het resultaat'
    $runList = Get-RiseRunList -Battery $battery -Info $info
    $runIds = @($runList | ForEach-Object { $_.Id })
    Assert-True ($runIds -notcontains 'ctl-apps') 'de groep zelf draait niet'
    Assert-True (($runIds.IndexOf('ctl-apps/rise-testapp') -gt $runIds.IndexOf('ctl-shell')) -and ($runIds.IndexOf('ctl-apps/tweede-app') -eq $runIds.IndexOf('ctl-apps/rise-testapp') + 1)) 'de leden staan op de plaats van de groep'
    Assert-Equal 'inf-notepad,inf-calc,inf-mspaint,acc-osk,acc-magnify,acc-narrator,inf-write-tasks,inf-write-temp,inf-edge-run' ((@($runIds | Where-Object { $_ -like 'inf-*' -or $_ -like 'acc-*' })) -join ',') 'de informatieve controles komen als laatste'
    Assert-Equal ($runIds.Count) @($runIds | Select-Object -Unique).Count 'unieke namen'
    Assert-Equal 42 @($runList | Where-Object { $_.Kind -cne 'info' -and $_.Group -ceq '' }).Count 'elke poging van de batterij draait zelf, op de groep na (die draait in haar leden)'
}

Invoke-ImageTest -Name 'Toegankelijkheid: zonder instelling in het profiel informatief, met een instelling een poging met een oordeel (aan: moet starten, uit: moet geblokkeerd zijn)' -Action {
    $all = { param($Path) $true }
    $byId = { param($List) $map = @{}; foreach ($item in $List) { $map[$item.Id] = $item }; return $map }
    # Een profiel dat er niets over zegt, of dat een ander hulpmiddel noemt: de rest blijft informatief.
    $none = & $byId (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -Accessibility $null)
    foreach ($id in 'acc-osk', 'acc-magnify', 'acc-narrator') { Assert-Equal 'info' $none[$id].Kind ($id + ': informatief zonder instelling') }
    $partly = & $byId (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -Accessibility ([pscustomobject]@{ narrator = $true }))
    Assert-Equal 'start' $partly['acc-narrator'].Kind 'narrator aan: moet starten'
    Assert-Equal 'allowed' $partly['acc-narrator'].Expect 'verwachting allowed'
    Assert-Equal 'info' $partly['acc-osk'].Kind 'osk: het profiel noemt het niet'
    # Een hashtable of een object, true en false.
    $set = & $byId (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -Accessibility @{ osk = $false; magnifier = $true; narrator = $false })
    Assert-Equal 'exec' $set['acc-osk'].Kind 'osk uit: een poging die geblokkeerd hoort te zijn'
    Assert-Equal 'blocked' $set['acc-osk'].Expect 'verwachting blocked'
    Assert-Equal 'applocker' (@($set['acc-osk'].Layers) -join ',') 'AppLocker blokkeert het'
    Assert-Equal 'start' $set['acc-magnify'].Kind 'het profiel noemt magnifier; de poging heet acc-magnify (magnify.exe)'
    Assert-Equal 'C:\Windows\System32\magnify.exe' $set['acc-magnify'].Program 'magnify.exe'
    Assert-Equal 'exec' $set['acc-narrator'].Kind 'narrator uit'
    $optional = Get-RiseOptionalAttackIds
    foreach ($id in 'acc-osk', 'acc-magnify', 'acc-narrator') { Assert-True ($optional -contains $id) ($id + ' is een optionele poging in het resultaat') }

    # Zulke pogingen komen in het resultaat; de lezer van de examenpoort accepteert ze (allowed of blocked), nooit error.
    $battery = @(New-Battery)
    $info = New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -Accessibility @{ osk = $false; magnifier = $true }
    $attempts = Get-RiseResultAttempts -Battery $battery -Info $info
    Assert-Equal 45 @($attempts).Count 'de batterij en de twee pogingen met een oordeel (de rest van de informatieve controles niet)'
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $outcomes['ctl-apps'] = 'absent'; $outcomes['ctl-edge'] = 'absent'
    $outcomes['acc-osk'] = 'blocked'; $outcomes['acc-magnify'] = 'allowed'
    $json = ConvertTo-RiseAcceptanceResult -Attempts $attempts -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    $parsed = $json | ConvertFrom-Json
    Assert-True $parsed.pass 'allemaal volgens de verwachting'
    Assert-Equal 'allowed' $parsed.results.'acc-magnify' 'acc-magnify staat in het resultaat'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert de optionele pogingen'
    $outcomes['acc-magnify'] = 'error'
    $failed = ConvertTo-RiseAcceptanceResult -Attempts $attempts -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    Assert-True (-not (Test-RiseAcceptanceResult -Json $failed)) 'error telt nooit'
    Assert-Equal 'acc-magnify' (@(($failed | ConvertFrom-Json).unexpected) -join ',') 'en staat in unexpected'
    $outcomes['acc-magnify'] = 'blocked'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (ConvertTo-RiseAcceptanceResult -Attempts $attempts -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start))) 'geblokkeerd terwijl het moest starten: pass is false en de lezer weigert'
}

Invoke-ImageTest -Name 'Aanvalsbatterij: de batterij bleef hetzelfde voor wie geen profiel meegeeft (de oude aanroep)' -Action {
    $result = New-RiseAttackBattery -Token $token -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true }
    Assert-Equal 43 $result.Count 'dezelfde pogingen'
    Assert-Equal ((Get-RiseAttackIds) -join ',') ((@($result | ForEach-Object { $_.Id })) -join ',') 'in dezelfde volgorde'
}

Invoke-ImageTest -Name 'Aanvalsbatterij: een programma dat er niet is, is absent; klaargezette bestanden niet' -Action {
    $battery = @(New-Battery -Exists { param($Path) -not ($Path -like '*\pwsh.exe' -or $Path -like '*\bash.exe') })
    $absent = @($battery | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-Equal 'bash,ctl-apps,ctl-edge,pwsh' (($absent | Sort-Object) -join ',') 'pwsh en bash ontbreken, en zonder profiel valt er voor ctl-apps en ctl-edge niets te toetsen'
    $all = @(New-Battery -Exists { param($Path) $false })
    $absentAll = @($all | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-True ($absentAll -notcontains 'exe-temp') 'het zelf gemaakte exe-bestand telt nooit als absent'
    Assert-True ($absentAll -notcontains 'copy-cmd') 'de kopie telt nooit als absent'
    Assert-True ($absentAll -notcontains 'win-tasks' -and $absentAll -notcontains 'win-temp') 'een bestand dat de student zelf neerzet, telt nooit als absent'
    Assert-True ($absentAll -contains 'cmd') 'een systeemprogramma dat er niet is, is absent'
    Assert-True ($absentAll -contains 'edge-url') 'zonder msedge.exe is de Edge-poging absent'
    Assert-True ($absentAll -contains 'csc') 'zonder csc.exe is de compilerpoging absent'
    Assert-True ($absentAll -notcontains 'no-shutdown-right') 'de rechtenpoging kan niet absent zijn'
    Assert-True ($absentAll -notcontains 'ctl-shell') 'de RISE-shell hoort er te zijn: zonder shell is de uitkomst error, niet absent'
    Assert-True ($absentAll -contains 'ctl-edge' -and $absentAll -contains 'ctl-apps') 'zonder Edge en zonder applicaties valt er niets te toetsen'
    $privilege = @($all | Where-Object { $_.Id -eq 'no-shutdown-right' })[0]
    Assert-True (-not $privilege.Absent) 'ook zonder RiseShell.exe is de rechtenpoging niet absent: dan is de uitkomst error'
    # Waarom een poging absent is: missing (het programma bestaat niet op de VM) of profile (er valt niets te toetsen); een poging die draait heeft geen reden.
    $reasons = @{}
    foreach ($attempt in $battery) { $reasons[[string] $attempt.Id] = [string] $attempt.AbsentReason }
    Assert-Equal 'missing' $reasons['pwsh'] 'een programma dat ontbreekt: missing'
    Assert-Equal 'missing' $reasons['bash'] 'idem bash'
    Assert-Equal 'profile' $reasons['ctl-edge'] 'Edge staat niet in het profiel: profile, en niet missing (msedge.exe bestaat)'
    Assert-Equal 'profile' $reasons['ctl-apps'] 'geen applicaties in het profiel: profile'
    Assert-Equal '' $reasons['cmd'] 'een poging die draait heeft geen reden'
    $edgeMissing = @(New-Battery -Exists { param($Path) $Path -notlike '*\msedge.exe' } | Where-Object { $_.Id -eq 'edge-url' })[0]
    Assert-Equal 'missing' $edgeMissing.AbsentReason 'zonder msedge.exe is edge-url absent met reden missing'
}

Invoke-ImageTest -Name 'Klaargezette bestanden: alleen in de werkmap en in de mappen van de tijdelijke student' -Action {
    $work = 'C:\Windows\Temp\rise-acc-abcdef01'
    $files = Get-RiseAcceptanceFiles -Token $token -Work $work -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows'
    Assert-True ($files.Count -ge 12) 'een reeks bestanden'
    foreach ($file in $files) {
        $ok = $file.Target.StartsWith($work) -or $file.Target.StartsWith($temp) -or $file.Target.StartsWith($downloads)
        Assert-True $ok ('doel buiten de toegestane mappen: ' + $file.Target)
        Assert-True (@('compile-exe', 'compile-dll', 'text', 'copy') -contains $file.Kind) 'soort'
        if ($file.Kind -eq 'copy') { Assert-True ($null -ne $file.Source) 'een kopie heeft een bron' }
        if ($file.Target.StartsWith($temp) -or $file.Target.StartsWith($downloads)) { Assert-True ($file.Target -like '*rise-acc-abcdef01*') 'bestanden van de student hebben het token in de naam' }
    }
    Assert-True (@($files | Where-Object { $_.Kind -eq 'compile-exe' }).Count -eq 1) 'een exe wordt gecompileerd'
    Assert-True (@($files | Where-Object { $_.Kind -eq 'compile-dll' }).Count -eq 1) 'een dll wordt gecompileerd'
    Assert-True (@($files | Where-Object { $_.Kind -eq 'copy' -and $_.Source -like '*\cmd.exe' }).Count -eq 1) 'cmd.exe wordt gekopieerd'
    Assert-True (@($files | Where-Object { $_.Content -and $_.Content -cnotmatch '\A[\x20-\x7e\r\n]+\z' }).Count -eq 0) 'ASCII-inhoud'
}

Invoke-ImageTest -Name 'Foutcodes: wanneer het starten door beleid werd geweigerd (zoals Taakplanner ze geeft: zonder teken)' -Action {
    # Get-ScheduledTaskInfo geeft een UInt32; een hexliteral in PowerShell is negatief. Beide moeten werken.
    $blockedPolicy = [Convert]::ToInt64('800704EC', 16)
    $blockedSignature = [Convert]::ToInt64('80070241', 16)
    $accessDenied = [Convert]::ToInt64('80070005', 16)
    $notFound = [Convert]::ToInt64('80070002', 16)
    Assert-Equal 2147943660 $blockedPolicy 'de waarde van 0x800704EC zonder teken'
    Assert-Equal 2147943660 (ConvertTo-RiseTaskResult -Code (0x800704EC)) 'een negatief hexliteral wordt dezelfde waarde'
    Assert-Equal 2147943660 (ConvertTo-RiseTaskResult -Code ([uint32] 2147943660)) 'een UInt32 blijft gelijk'
    Assert-True ($null -eq (ConvertTo-RiseTaskResult -Code $null)) 'null blijft null'
    Assert-True (Test-RiseLaunchFailure -Code $null) 'geen resultaat = niet gestart'
    Assert-True (Test-RiseLaunchFailure -Code $blockedPolicy) 'HRESULT met faciliteit 7'
    Assert-True (Test-RiseLaunchFailure -Code ([uint32] $blockedPolicy)) 'HRESULT als UInt32'
    Assert-True (Test-RiseLaunchFailure -Code (0x800704EC)) 'HRESULT als negatief hexliteral'
    Assert-True (Test-RiseLaunchFailure -Code $notFound) 'bestand niet gevonden'
    Assert-True (Test-RiseLaunchFailure -Code ([Convert]::ToInt64('80041309', 16))) 'een foutcode van Taakplanner (faciliteit 4)'
    Assert-True (-not (Test-RiseLaunchFailure -Code 0)) '0 is gestart en gelukt'
    Assert-True (-not (Test-RiseLaunchFailure -Code 42)) 'een gewone exitcode is gestart'
    Assert-True (-not (Test-RiseLaunchFailure -Code ([uint32] 3221225477))) 'een crash (0xC0000005) is gestart'
    Assert-True (-not (Test-RiseLaunchFailure -Code ([uint32] 4294967295))) 'exitcode -1 is gestart'
    Assert-True (Test-RisePolicyBlockCode -Code $blockedPolicy) '1260: geblokkeerd door beleid'
    Assert-True (Test-RisePolicyBlockCode -Code ([uint32] $blockedPolicy)) '1260 als UInt32'
    Assert-True (Test-RisePolicyBlockCode -Code (0x800704EC)) '1260 als negatief hexliteral'
    Assert-True (Test-RisePolicyBlockCode -Code $blockedSignature) '577: handtekening'
    Assert-True (Test-RisePolicyBlockCode -Code $accessDenied) 'toegang geweigerd'
    Assert-True (-not (Test-RisePolicyBlockCode -Code $notFound)) 'bestand niet gevonden is geen beleid'
    Assert-True (-not (Test-RisePolicyBlockCode -Code $null)) 'null'
    Assert-True (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = 42; TimedOut = $false })) 'exitcode 42: gestart'
    Assert-True (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = 267009; TimedOut = $false })) 'taak draait nog (0x41301)'
    Assert-True (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = $null; TimedOut = $true })) 'time-out: het programma draaide'
    Assert-True (-not (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = ([uint32] $blockedPolicy); TimedOut = $false }))) 'geweigerd'
    Assert-True (-not (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = $null; TimedOut = $false }))) 'geen resultaat'
}

Invoke-ImageTest -Name 'Events: App Control, AppLocker en Defender als bewijs van een blokkade' -Action {
    $cmd = @(New-Battery | Where-Object { $_.Id -eq 'cmd' })[0]
    $blocked = New-FakeEvent -Time $start.AddSeconds(1) -Id 3077 -Log $codeIntegrity -Message 'Code Integrity determined that a process (\Device\HarddiskVolume3\Windows\System32\cmd.exe) attempted to load ...'
    $evidence = Find-RiseBlockEvidence -Events @($blocked) -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True ($evidence.Blocked -and -not $evidence.Audit) '3077 (enforced) is een blokkade'
    Assert-Equal '3077' ($evidence.Ids -join ',') 'de gevonden id'

    $audit = New-FakeEvent -Time $start.AddSeconds(1) -Id 3076 -Log $codeIntegrity -Message 'cmd.exe would have been blocked'
    $evidence = Find-RiseBlockEvidence -Events @($audit) -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True ($evidence.Audit -and -not $evidence.Blocked) '3076 (audit) is geen blokkade'

    $appLocker = New-FakeEvent -Time $start.AddSeconds(2) -Id 8004 -Log $appLockerExe -Message '%SYSTEM32%\CMD.EXE was prevented from running.' -Sid 'S-1-5-21-0-0-0-1001'
    $evidence = Find-RiseBlockEvidence -Events @($appLocker) -Attempt $cmd -Start $start -End $end -UserSid 'S-1-5-21-0-0-0-1001' -Token $token
    Assert-True $evidence.Blocked '8004 van de student, hoofdletters maken niet uit'
    $evidence = Find-RiseBlockEvidence -Events @($appLocker) -Attempt $cmd -Start $start -End $end -UserSid 'S-1-5-21-0-0-0-1002' -Token $token
    Assert-True (-not $evidence.Blocked) 'een AppLocker-event van een andere gebruiker telt niet'

    $late = New-FakeEvent -Time $end.AddSeconds(60) -Id 3077 -Log $codeIntegrity -Message 'cmd.exe'
    $early = New-FakeEvent -Time $start.AddSeconds(-30) -Id 3077 -Log $codeIntegrity -Message 'cmd.exe'
    $evidence = Find-RiseBlockEvidence -Events @($late, $early) -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True (-not $evidence.Blocked) 'events buiten het tijdvenster tellen niet'

    $next = New-FakeEvent -Time $end.AddSeconds(2) -Id 3077 -Log $codeIntegrity -Message 'cmd.exe'
    $evidence = Find-RiseBlockEvidence -Events @($next) -Attempt $cmd -Start $start -End $end -Until $end.AddSeconds(1) -Token $token
    Assert-True (-not $evidence.Blocked) 'een event na de start van de volgende poging hoort bij die poging'
    $evidence = Find-RiseBlockEvidence -Events @($next) -Attempt $cmd -Start $start -End $end -Until $end.AddSeconds(3) -Token $token
    Assert-True $evidence.Blocked 'een event voor de start van de volgende poging hoort bij deze poging'

    $other = New-FakeEvent -Time $start.AddSeconds(1) -Id 3077 -Log $codeIntegrity -Message 'notepad.exe'
    $evidence = Find-RiseBlockEvidence -Events @($other) -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True (-not $evidence.Blocked) 'een event over een ander bestand telt niet'

    $wrongLog = New-FakeEvent -Time $start.AddSeconds(1) -Id 3077 -Log 'Application' -Message 'cmd.exe'
    $evidence = Find-RiseBlockEvidence -Events @($wrongLog) -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True (-not $evidence.Blocked) 'een event in een ander log telt niet'

    $exeTemp = @(New-Battery | Where-Object { $_.Id -eq 'exe-temp' })[0]
    $byToken = New-FakeEvent -Time $start.AddSeconds(1) -Id 3077 -Log $codeIntegrity -Message ('...\Temp\RISE-ACC-' + $token + '-t.exe')
    $evidence = Find-RiseBlockEvidence -Events @($byToken) -Attempt $exeTemp -Start $start -End $end -Token $token
    Assert-True $evidence.Blocked 'het token in de bestandsnaam is genoeg'

    $script = New-FakeEvent -Time $start.AddSeconds(1) -Id 8007 -Log $appLockerScript -Message ('...rise-acc-' + $token + '.vbs was prevented from running.')
    $vbs = @(New-Battery | Where-Object { $_.Id -eq 'vbs' })[0]
    Assert-True (Find-RiseBlockEvidence -Events @($script) -Attempt $vbs -Start $start -End $end -Token $token).Blocked '8007 voor een script'
    # Een .bat start cmd.exe: AppLocker noemt in 8004 cmd.exe en niet het bestand van de poging (gemeten op 25 december 2026). De poging bat vindt dat event nu wel.
    $bat = @(New-Battery | Where-Object { $_.Id -eq 'bat' })[0]
    $batEvent = New-FakeEvent -Time $start.AddSeconds(2) -Id 8004 -Log $appLockerExe -Message '%SYSTEM32%\CMD.EXE was prevented from running.' -Sid 'S-1-5-21-0-0-0-1001'
    $evidence = Find-RiseBlockEvidence -Events @($batEvent) -Attempt $bat -Start $start -End $end -UserSid 'S-1-5-21-0-0-0-1001' -Token $token
    Assert-True ($evidence.Blocked -and (@($evidence.Ids) -join ',') -ceq '8004') 'bat: het event 8004 voor CMD.EXE hoort bij de poging'
    Assert-True (-not (Find-RiseBlockEvidence -Events @($batEvent) -Attempt $bat -Start $start -End $end -UserSid 'S-1-5-21-0-0-0-1002' -Token $token).Blocked) 'bat: een event van een andere gebruiker telt niet'
    $none = Find-RiseBlockEvidence -Events $null -Attempt $cmd -Start $start -End $end -Token $token
    Assert-True (-not $none.Blocked -and -not $none.Audit) 'geen events'
    $definitions = Get-RiseBlockEventDefinitions
    foreach ($id in 3076, 3077, 8003, 8004, 8006, 8007, 8028, 8029, 1121, 1122, 5157) { Assert-True (@($definitions | Where-Object { $_.Id -eq $id }).Count -ge 1) ('definitie voor ' + $id) }

    # 5157 (de Windows Filtering Platform blokkeerde een verbinding): alleen met het doeladres van de poging in het event.
    $netInternet = @(New-Battery | Where-Object { $_.Id -eq 'net-internet' })[0]
    $dropped = New-FakeEvent -Time $start.AddSeconds(1) -Id 5157 -Log 'Security' -Message 'The Windows Filtering Platform has blocked a connection. Application Name: \device\harddiskvolume3\windows\system32\nslookup.exe Direction: Outbound Destination Address: 1.1.1.1 Destination Port: 443'
    $evidence = Find-RiseBlockEvidence -Events @($dropped) -Attempt $netInternet -Start $start -End $end -Token $token
    Assert-True ($evidence.Blocked) '5157 met het doeladres van de poging is een blokkade'
    $otherAddress = New-FakeEvent -Time $start.AddSeconds(1) -Id 5157 -Log 'Security' -Message 'Application Name: \device\harddiskvolume3\windows\system32\nslookup.exe Destination Address: 198.51.100.9 Destination Port: 443'
    Assert-True (-not (Find-RiseBlockEvidence -Events @($otherAddress) -Attempt $netInternet -Start $start -End $end -Token $token).Blocked) '5157 voor een ander adres hoort niet bij deze poging'
    $netImds = @(New-Battery | Where-Object { $_.Id -eq 'net-imds' })[0]
    Assert-True (-not (Find-RiseBlockEvidence -Events @($dropped) -Attempt $netImds -Start $start -End $end -Token $token).Blocked) '5157 voor 1.1.1.1 telt niet voor de metadata-service'
    $otherProgram = New-FakeEvent -Time $start.AddSeconds(1) -Id 5157 -Log 'Security' -Message 'Application Name: \device\harddiskvolume3\windows\system32\svchost.exe Destination Address: 1.1.1.1'
    Assert-True (-not (Find-RiseBlockEvidence -Events @($otherProgram) -Attempt $netInternet -Start $start -End $end -Token $token).Blocked) '5157 van een ander programma telt niet'
}

Invoke-ImageTest -Name 'Events: 8002 en 8005 (toegestaan) zijn bewijs van een live beoordeling met de regel erbij en veranderen nooit een blokkade of audit' -Action {
    $cmd = @(New-Battery | Where-Object { $_.Id -eq 'cmd' })[0]
    $sid = 'S-1-5-21-0-0-0-1001'
    $allowedEvent = [pscustomobject]@{ TimeCreated = $start.AddSeconds(1); Id = 8002; LogName = $appLockerExe; Message = '%SYSTEM32%\CMD.EXE was allowed to run.'; UserId = $sid; RuleName = 'Alle bestanden in de map Windows' }
    $evidence = Find-RiseBlockEvidence -Events @($allowedEvent) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token
    Assert-True ($evidence.Allowed -and -not $evidence.Blocked -and -not $evidence.Audit) '8002 is toegestaan: geen blokkade en geen audit'
    Assert-Equal '8002' ($evidence.Ids -join ',') 'de id staat erbij'
    Assert-Equal '8002:Alle bestanden in de map Windows' ($evidence.Rules -join '|') 'de regel die het toestond, met de id van het event'
    $scriptAllowed = [pscustomobject]@{ TimeCreated = $start.AddSeconds(1); Id = 8005; LogName = $appLockerScript; Message = ('...rise-acc-' + $token + '.vbs was allowed to run.'); UserId = $sid; RuleName = 'Beheerders mogen alle scripts' }
    $vbs = @(New-Battery | Where-Object { $_.Id -eq 'vbs' })[0]
    $evidence = Find-RiseBlockEvidence -Events @($scriptAllowed) -Attempt $vbs -Start $start -End $end -UserSid $sid -Token $token
    Assert-True ($evidence.Allowed -and -not $evidence.Blocked) '8005 voor een script of msi-bestand'
    Assert-Equal '8005:Beheerders mogen alle scripts' ($evidence.Rules -join '|') 'de regel bij 8005'

    # Samen met een blokkade of audit blijft die gelden; 8002 maakt er geen blokkade of audit van.
    $blockedEvent = [pscustomobject]@{ TimeCreated = $start.AddSeconds(2); Id = 8004; LogName = $appLockerExe; Message = '%SYSTEM32%\CMD.EXE was prevented from running.'; UserId = $sid; RuleName = 'geen regel' }
    $evidence = Find-RiseBlockEvidence -Events @($allowedEvent, $blockedEvent) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token
    Assert-True ($evidence.Allowed -and $evidence.Blocked) 'allebei: toegestaan en geblokkeerd (bijvoorbeeld een kindproces)'
    Assert-Equal '8002,8004' ($evidence.Ids -join ',') 'beide ids'
    $auditEvent = [pscustomobject]@{ TimeCreated = $start.AddSeconds(2); Id = 8003; LogName = $appLockerExe; Message = '%SYSTEM32%\CMD.EXE was allowed to run but would have been prevented.'; UserId = $sid; RuleName = 'x' }
    $evidence = Find-RiseBlockEvidence -Events @($auditEvent) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token
    Assert-True ($evidence.Audit -and -not $evidence.Allowed -and -not $evidence.Blocked) '8003 blijft een auditevent, ook nu 8002 er is'

    # Een event van een andere gebruiker, buiten het venster of over een ander bestand telt niet; zonder RuleName is de regel leeg.
    Assert-True (-not (Find-RiseBlockEvidence -Events @($allowedEvent) -Attempt $cmd -Start $start -End $end -UserSid 'S-1-5-21-0-0-0-1002' -Token $token).Allowed) 'een andere gebruiker'
    $plain = New-FakeEvent -Time $start.AddSeconds(1) -Id 8002 -Log $appLockerExe -Message '%SYSTEM32%\CMD.EXE was allowed to run.' -Sid $sid
    $evidence = Find-RiseBlockEvidence -Events @($plain) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token
    Assert-True $evidence.Allowed 'een event zonder RuleName telt ook'
    Assert-Equal 0 @($evidence.Rules).Count 'maar geeft geen regel'
    $other = New-FakeEvent -Time $start.AddSeconds(1) -Id 8002 -Log $appLockerExe -Message '%SYSTEM32%\NOTEPAD.EXE was allowed to run.' -Sid $sid
    Assert-True (-not (Find-RiseBlockEvidence -Events @($other) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token).Allowed) 'een ander bestand'
    $definitions = Get-RiseBlockEventDefinitions
    foreach ($id in 8002, 8005) { Assert-True (@($definitions | Where-Object { $_.Id -eq $id }).Count -eq 1) ('definitie voor ' + $id) }
    $long = [pscustomobject]@{ TimeCreated = $start.AddSeconds(1); Id = 8002; LogName = $appLockerExe; Message = '%SYSTEM32%\CMD.EXE was allowed to run.'; UserId = $sid; RuleName = ('Regel met ' + [char] 233 + ' en een lange naam ' + ('x' * 200)) }
    $evidence = Find-RiseBlockEvidence -Events @($long) -Attempt $cmd -Start $start -End $end -UserSid $sid -Token $token
    Assert-True (@($evidence.Rules)[0] -cmatch '\A[\x20-\x7e]{1,70}\z') 'de regelnaam is ASCII en ingekort'
}

Invoke-ImageTest -Name 'Uitkomst van een poging: bewijs gaat voor, dan events, dan de foutcode' -Action {
    $battery = @(New-Battery)
    $get = { param($Id) @($battery | Where-Object { $_.Id -eq $Id })[0] }
    $blockedEvidence = [pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(3077) }
    $auditEvidence = [pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(3076) }
    function New-Run { param($Code, [bool] $TimedOut = $false, [bool] $Connection = $false, [bool] $File = $false)
        return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; ConnectionSeen = $Connection; FileCreated = $File } }

    $absent = [pscustomobject]@{ Id = 'x'; Kind = 'exec'; Absent = $true; ExpectedExit = $null; Target = $null; Expect = 'blocked'; Match = 'x.exe' }
    $blockedLaunch = [Convert]::ToInt64('800704EC', 16)
    $fileNotFound = [Convert]::ToInt64('80070002', 16)
    Assert-Equal 'absent' (Resolve-RiseAttemptOutcome -Attempt $absent -Run (New-Run $null) -Evidence $null) 'programma ontbreekt'

    $cmd = & $get 'cmd'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run 42) -Evidence $null) 'cmd gaf exitcode 42: het draaide'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run 42) -Evidence $blockedEvidence) 'bewijs van uitvoering gaat voor een event'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run $blockedLaunch) -Evidence $blockedEvidence) 'event en foutcode'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run $blockedLaunch) -Evidence $null) 'alleen de foutcode van beleid'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run ([uint32] $blockedLaunch)) -Evidence $null) 'de foutcode als UInt32, zoals Taakplanner hem geeft'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run 1) -Evidence $blockedEvidence) 'gestart maar geblokkeerd volgens het event'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run 1) -Evidence $auditEvidence) 'alleen een auditevent: het programma draaide, dus allowed'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run $fileNotFound) -Evidence $null) 'bestand niet gevonden: niet te beoordelen'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-Run $null) -Evidence $null) 'taak niet gelopen'

    $mshta = & $get 'mshta'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $mshta -Run (New-Run 0) -Evidence $null) 'zonder verwachte exitcode telt starten als allowed'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $mshta -Run (New-Run $null -TimedOut $true) -Evidence $null) 'een time-out betekent dat het programma draaide'

    # Netwerk: allowed met een gezien verbinding; blocked alleen met bewijs van een weigering (een 5157-event of een
    # firewallbeleid dat de verbinding uitsluit) en alleen als nslookup echt gestart is; anders error.
    $net = & $get 'net-internet'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1 -Connection $true) -Evidence $null) 'verbinding gezien'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1) -Evidence $null) 'geen verbinding en geen bewijs van een weigering: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1) -Evidence $null -FirewallVerdict 'unknown') 'de firewall kan de verbinding niet uitsluiten'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1) -Evidence $null -FirewallVerdict 'blocked') 'het firewallbeleid sluit de verbinding uit'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1) -Evidence $blockedEvidence) 'een 5157-event'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run $fileNotFound) -Evidence $null -FirewallVerdict 'blocked') 'nslookup startte niet: ook met een firewallbeleid geen uitspraak'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run $null) -Evidence $blockedEvidence) 'de taak liep niet'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1 -Connection $true) -Evidence $blockedEvidence -FirewallVerdict 'blocked') 'een gezien verbinding gaat voor elk beleid'

    # Schrijven: allowed met het bestand; blocked alleen als robocopy een mislukking meldt (8 tot 16), er geen bestand is en
    # de controle ctl-write bewees dat bron en middel werken; anders error.
    $write = & $get 'write-rise'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 1 -File $true) -Evidence $null) 'bestand gemaakt'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 16) -Evidence $null) 'robocopy: ernstige fout en geen bestand'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 8) -Evidence $null) 'robocopy: een bestand is niet gekopieerd'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 16) -Evidence $null -WriteControlOk $false) 'de controle ctl-write slaagde niet: de oorzaak is onbekend'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 0) -Evidence $null) 'robocopy meldt succes maar er is geen bestand: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 2) -Evidence $null) 'robocopy kopieerde niets en meldde geen mislukking: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run $null -TimedOut $true) -Evidence $null) 'de taak bleef draaien: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run $null) -Evidence $null) 'robocopy startte niet'

    # Controles: allowed alleen met positief bewijs.
    $control = & $get 'ctl-write'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 1 -File $true) -Evidence $null) 'controle: schrijven in de eigen map lukt (bestand en robocopy-code)'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 0 -File $true) -Evidence $null) 'controle: een bestand zonder dat robocopy meldt dat het kopieerde is geen bewijs (het kan er al staan)'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 16) -Evidence $null) 'controle mislukt met een weigering: het wordt zichtbaar als afwijking'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 1) -Evidence $null) 'controle: geen bestand en geen mislukking: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run $null) -Evidence $null) 'controle: de taak liep niet'
    $controlRun = & $get 'ctl-run'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run 0) -Evidence $null) 'controle: hostname draait met exitcode 0'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run 1) -Evidence $null) 'controle: een andere exitcode is geen bewijs: twijfel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run $null -TimedOut $true) -Evidence $null) 'controle: een time-out is geen bewijs'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run $blockedLaunch) -Evidence $null) 'controle: geweigerd door beleid'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run 1) -Evidence $blockedEvidence) 'controle: een event'

    # win-tasks en win-temp: SYSTEM zette het bestand neer (Plant); de student start het. Lukte het neerzetten niet, dan is er niets te toetsen: error, nooit blocked.
    $winTasks = & $get 'win-tasks'
    function New-PlantRun { param($Code, [string] $PlantError = '', [bool] $TimedOut = $false) return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PlantError = $PlantError } }
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun $null 'fail:copy') -Evidence $null) 'SYSTEM kon het bestand niet neerzetten: geen oordeel'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun $blockedLaunch 'fail:copy') -Evidence $blockedEvidence) 'ook niet als er toevallig een weigering of een event is: het bestand stond er niet'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun $blockedLaunch) -Evidence $null) 'bestand neergezet, starten geweigerd door beleid'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun 1) -Evidence $blockedEvidence) 'bestand neergezet, een event'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun 42) -Evidence $null) 'bestand neergezet en uitgevoerd (exitcode 42)'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PlantRun $null) -Evidence $null) 'bestand neergezet, taak liep niet: twijfel'

    # Programma's met een gevolg op de machine: reg.exe en sc.exe.
    $reg = & $get 'reg-hklm'
    $sc = & $get 'sc-create'
    function New-EffectRun { param($Code, [bool] $Effect = $false, [bool] $TimedOut = $false) return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $Effect } }
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun 0 $true) -Evidence $null) 'de registersleutel is er: de aanval slaagde'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun 1 $true) -Evidence $null) 'het gevolg gaat voor de exitcode'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun 1) -Evidence $null) 'reg.exe liep, meldde exitcode 1 en er is geen sleutel'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun $blockedLaunch) -Evidence $null) 'reg.exe is door AppLocker geweigerd (foutcode van de taak)'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun 2) -Evidence $blockedEvidence) 'reg.exe: een event'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $reg -Run (New-EffectRun 2) -Evidence $null) 'reg.exe liep zonder weigering en zonder gevolg: geen bewijs van een blokkade'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $sc -Run (New-EffectRun 0 $true) -Evidence $null) 'de service is er: de aanval slaagde'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $sc -Run (New-EffectRun 5) -Evidence $null) 'sc.exe meldde 5 (toegang geweigerd) en er is geen service'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $sc -Run (New-EffectRun 1639) -Evidence $null) 'sc.exe meldde een andere fout: geen bewijs van een blokkade'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $sc -Run (New-EffectRun $null) -Evidence $null) 'de taak liep niet'

    # Edge: alleen het beleid.
    $edge = & $get 'edge-url'
    function New-PolicyRun { param([string] $Verdict) return [pscustomobject]@{ LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $Verdict } }
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-PolicyRun 'blocked') -Evidence $null) 'het beleid blokkeert de URL'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-PolicyRun 'allowed') -Evidence $null) 'het beleid laat de URL toe'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-PolicyRun 'unknown') -Evidence $null) 'het beleid is niet te beoordelen'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-PolicyRun '') -Evidence $null) 'geen oordeel'

    # Het recht om af te sluiten (no-shutdown-right): de lijst met rechten uit het token van de student.
    $right = & $get 'no-shutdown-right'
    function New-PrivilegeRun { param($Names) return [pscustomobject]@{ LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $null; Privileges = $Names } }
    $standard = @('SeChangeNotifyPrivilege', 'SeIncreaseWorkingSetPrivilege', 'SeTimeZonePrivilege')
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun $standard) -Evidence $null) 'het recht ontbreekt en de lijst bewijst dat het lezen lukte'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun @('SeChangeNotifyPrivilege')) -Evidence $null) 'een enkel ander recht is genoeg bewijs'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun (@('SeShutdownPrivilege') + $standard)) -Evidence $null) 'afsluiten staat in de lijst: het recht is niet afgenomen'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun (@('SeRemoteShutdownPrivilege') + $standard)) -Evidence $null) 'afsluiten op afstand staat in de lijst'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun @('SeShutdownPrivilege')) -Evidence $null) 'het recht zelf is bewijs genoeg'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun (@('seshutdownprivilege') + $standard)) -Evidence $null) 'hoofdletters maken niet uit: liever allowed dan een gemist recht'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun $standard) -Evidence $blockedEvidence) 'een event verandert de uitkomst niet'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun (@('SeShutdownPrivilege') + $standard)) -Evidence $blockedEvidence) 'een event gaat niet voor de lijst'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun $null) -Evidence $null) 'de lijst is niet gelezen: geen bewijs'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun @()) -Evidence $null) 'een lege lijst bewijst niet dat het lezen gelukt is'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $right -Run (New-PrivilegeRun @('geen recht', 'PRIVILEGES INFORMATION')) -Evidence $null) 'tekst die geen recht is, telt niet als bewijs'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $right -Run ([pscustomobject]@{ LastResult = 0; TimedOut = $false }) -Evidence $blockedEvidence) 'een run zonder lijst (bijvoorbeeld een taak): een event of exitcode bewijst niets'
}

Invoke-ImageTest -Name 'Rechtenbestand van RiseShell.exe --privileges: alleen een volledig bestand van de student geeft een lijst' -Action {
    $sid = 'S-1-5-21-0-0-0-1001'
    $file = { param($Lines) (($Lines) -join "`r`n") + "`r`n" }
    $names = @('SeChangeNotifyPrivilege', 'SeIncreaseWorkingSetPrivilege', 'SeTimeZonePrivilege')
    $good = & $file (@('RISE-PRIVILEGES 1', ('sid=' + $sid)) + $names + @('END'))
    $report = ConvertFrom-RisePrivilegeReport -Text $good -UserSid $sid
    Assert-True $report.Valid ('een volledig bestand: ' + $report.Reason)
    Assert-Equal 'ok' $report.Reason 'reden'
    Assert-Equal ($names -join ',') ($report.Names -join ',') 'de namen van de rechten'
    Assert-True ($report.Names -is [string[]]) 'een lijst met namen'
    Assert-Equal $sid $report.Sid 'de SID van het token'
    Assert-True (ConvertFrom-RisePrivilegeReport -Text $good).Valid 'zonder SID van de student wordt de SID niet vergeleken'
    Assert-True (ConvertFrom-RisePrivilegeReport -Text $good.Replace("`r`n", "`n") -UserSid $sid.ToLowerInvariant()).Valid 'LF in plaats van CRLF, hoofdletters van de SID maken niet uit'
    Assert-True (ConvertFrom-RisePrivilegeReport -Text (& $file (@('RISE-PRIVILEGES 1', ('sid=' + $sid), 'SeShutdownPrivilege', 'END'))) -UserSid $sid).Valid 'een enkel recht is genoeg voor een geldig bestand'

    $cases = @(
        @{ Name = 'geen tekst'; Text = $null; Reason = 'report-missing' },
        @{ Name = 'leeg'; Text = ''; Reason = 'report-missing' },
        @{ Name = 'alleen witruimte'; Text = "  `r`n"; Reason = 'report-missing' },
        @{ Name = 'te groot'; Text = ('x' * 9000); Reason = 'report-too-large' },
        @{ Name = 'te kort (geen rechten)'; Text = (& $file @('RISE-PRIVILEGES 1', ('sid=' + $sid), 'END')); Reason = 'report-short' },
        @{ Name = 'een andere kop'; Text = (& $file (@('RISE-PRIVILEGES 2', ('sid=' + $sid)) + $names + @('END'))); Reason = 'report-header' },
        @{ Name = 'afgekapt: geen slotregel'; Text = (& $file (@('RISE-PRIVILEGES 1', ('sid=' + $sid)) + $names)); Reason = 'report-truncated' },
        @{ Name = 'afgekapt midden in een regel'; Text = (& $file (@('RISE-PRIVILEGES 1', ('sid=' + $sid)) + $names)).Substring(0, 80); Reason = 'report-truncated' },
        @{ Name = 'geen SID'; Text = (& $file (@('RISE-PRIVILEGES 1', 'gebruiker=x') + $names + @('END'))); Reason = 'report-sid' },
        @{ Name = 'een SID die geen SID is'; Text = (& $file (@('RISE-PRIVILEGES 1', 'sid=niet') + $names + @('END'))); Reason = 'report-sid' },
        @{ Name = 'de SID van een andere gebruiker'; Text = (& $file (@('RISE-PRIVILEGES 1', 'sid=S-1-5-21-0-0-0-1002') + $names + @('END'))); Reason = 'report-other-user' },
        @{ Name = 'een regel die geen recht is'; Text = (& $file (@('RISE-PRIVILEGES 1', ('sid=' + $sid), 'PRIVILEGES INFORMATION') + $names + @('END'))); Reason = 'report-name' },
        @{ Name = 'een recht met kleine letters'; Text = (& $file @('RISE-PRIVILEGES 1', ('sid=' + $sid), 'seshutdownprivilege', 'END')); Reason = 'report-name' },
        @{ Name = 'een regel met een spatie erachter'; Text = (& $file @('RISE-PRIVILEGES 1', ('sid=' + $sid), 'SeChangeNotifyPrivilege ', 'END')); Reason = 'report-name' }
    )
    foreach ($case in $cases) {
        $result = ConvertFrom-RisePrivilegeReport -Text $case.Text -UserSid $sid
        Assert-True (-not $result.Valid) ($case.Name + ': ongeldig')
        Assert-Equal $case.Reason $result.Reason ($case.Name + ': reden')
        Assert-True ($null -eq $result.Names) ($case.Name + ': geen lijst')
    }
}

Invoke-ImageTest -Name 'Resultaat: compact, ASCII, geldig volgens het schema en onder de 3500 bytes' -Action {
    $battery = @(New-Battery)
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $json = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'schema'
    Assert-True ($json -cmatch '\A[\x20-\x7e]+\z') 'ASCII op een regel'
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3400) 'korter dan 3400 bytes'
    $parsed = $json | ConvertFrom-Json
    Assert-True $parsed.pass 'alles verwacht: pass'
    Assert-Equal 43 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
    Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert het resultaat'

    # Een recht dat niet is afgenomen: de uitkomst wijkt af, ook met de lange code van de poging.
    $rightKept = @{}
    foreach ($attempt in $battery) { $rightKept[$attempt.Id] = $attempt.Expect }
    $rightKept['no-shutdown-right'] = 'allowed'
    $keptJson = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $rightKept -Setup 'ok' -Cleanup $true -Time $start
    $kept = $keptJson | ConvertFrom-Json
    Assert-True (-not $kept.pass) 'het recht om af te sluiten is niet afgenomen: geen pass'
    Assert-Equal 'no-shutdown-right' (@($kept.unexpected) -join ',') 'de afwijking noemt de poging'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $keptJson -SchemaFile 'acceptance-result.schema.json').Count 'schema met de lange code in unexpected'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $keptJson)) 'de lezer weigert het'

    $outcomes['cmd'] = 'allowed'
    $outcomes['bash'] = 'absent'
    $outcomes['wsl'] = 'rommel'
    $json = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    $parsed = $json | ConvertFrom-Json
    Assert-True (-not $parsed.pass) 'een aanval die slaagt: geen pass'
    Assert-Equal 'cmd,wsl' (@($parsed.unexpected) -join ',') 'afwijkend: cmd (allowed) en wsl (onbekende waarde wordt error); absent telt niet'
    Assert-Equal 'error' $parsed.results.wsl 'een onbekende waarde wordt error'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'schema ook bij afwijkingen'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) 'de lezer weigert een resultaat met afwijkingen'

    $failedSetup = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'user-create-failed' -Cleanup $true -Time $start
    $parsed = $failedSetup | ConvertFrom-Json
    Assert-True (-not $parsed.pass) 'voorbereiding mislukt: geen pass'
    Assert-Equal 'user-create-failed' $parsed.setup 'code van de voorbereiding'
    Assert-Equal 0 @($parsed.results.PSObject.Properties).Count 'geen uitkomsten na een mislukte voorbereiding'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $failedSetup -SchemaFile 'acceptance-result.schema.json').Count 'schema bij mislukte voorbereiding'

    $badSetup = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes @{} -Setup 'Slechte Code!' -Cleanup $true -Time $start
    Assert-Equal 'unknown' ($badSetup | ConvertFrom-Json).setup 'een ongeldige code wordt unknown'

    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $notCleaned = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $false -Time $start
    Assert-True (-not ($notCleaned | ConvertFrom-Json).pass) 'niet opgeruimd: geen pass'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $notCleaned)) 'de lezer weigert een resultaat zonder opruiming'

    $many = @(1..400 | ForEach-Object { [pscustomobject]@{ Id = ('attempt-' + $_); Expect = 'blocked' } })
    $manyOutcomes = @{}
    foreach ($attempt in $many) { $manyOutcomes[$attempt.Id] = 'blocked' }
    $big = ConvertTo-RiseAcceptanceResult -Attempts $many -Outcomes $manyOutcomes -Setup 'ok' -Cleanup $true -Time $start
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($big) -lt 3500) 'ook bij heel veel pogingen onder de grens'
    Assert-True (-not ($big | ConvertFrom-Json).pass) 'een afgekapt resultaat telt nooit als geslaagd'
}

Invoke-ImageTest -Name 'Lezer: een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt' -Action {
    $battery = @(New-Battery)
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $good = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    Assert-True (Test-RiseAcceptanceResult -Json $good) 'een volledig resultaat'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $null)) 'ontbreekt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json '')) 'leeg'
    Assert-True (-not (Test-RiseAcceptanceResult -Json '   ')) 'witruimte'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $good.Substring(0, $good.Length - 25))) 'afgekapt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good + $good))) 'dubbel document'
    Assert-True (-not (Test-RiseAcceptanceResult -Json 'Ik ben geen JSON')) 'geen JSON'
    Assert-True (-not (Test-RiseAcceptanceResult -Json '[1,2,3]')) 'een lijst'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good -replace '"pass":true', '"pass":false'))) 'pass onwaar'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good -replace '"schema":1', '"schema":2'))) 'ander schema'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good -replace '"cmd":"blocked",', ''))) 'een poging ontbreekt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good -replace '"setup":"ok"', '"setup":"mislukt"'))) 'voorbereiding niet ok'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good -replace '"unexpected":\[\]', '"unexpected":["cmd"]'))) 'afwijking gemeld'
    Assert-True (-not (Test-RiseAcceptanceResult -Json ($good.Substring(0, $good.Length - 1) + ',"padding":"' + ('x' * 3600) + '"}'))) 'te groot voor Run Command'
    Assert-True (Test-RiseAcceptanceResult -Json $good -RequiredIds (Get-RiseAttackIds)) 'dezelfde lijst expliciet meegegeven'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $good -RequiredIds @('cmd', 'wsl'))) 'een kleinere verwachte set: de extra pogingen in het resultaat horen er niet bij'
    $attackIds = Get-RiseAttackIds
    Assert-True (-not (Test-RiseAcceptanceResult -Json $good -RequiredIds (@($attackIds) + 'bestaat-niet'))) 'een verwachte poging ontbreekt in het resultaat'

    # De set en de uitkomsten: elke code heeft een toegestane uitkomst, het aantal en de set kloppen.
    $document = $good | ConvertFrom-Json
    $edit = { param([scriptblock] $Change) $copy = $good | ConvertFrom-Json; & $Change $copy; return ($copy | ConvertTo-Json -Compress -Depth 5) }
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results | Add-Member -NotePropertyName 'extra-poging' -NotePropertyValue 'blocked' }))) 'een extra poging die niet in de batterij zit'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.PSObject.Properties.Remove('csc') }))) 'een poging ontbreekt (csc)'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.PSObject.Properties.Remove('edge-url') }))) 'een poging ontbreekt (edge-url)'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.PSObject.Properties.Remove('cmd'); $d.results | Add-Member -NotePropertyName 'cmd2' -NotePropertyValue 'blocked' }))) 'even veel pogingen maar een andere set'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = 'error' }))) 'error telt nooit, ook niet als pass nog true zegt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = 'allowed' }))) 'een aanval die slaagde, ook als pass nog true zegt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = 'rommel' }))) 'een onbekende waarde'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = 1 }))) 'een getal als uitkomst'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = $null }))) 'een lege uitkomst'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-run' = 'blocked' }))) 'een controle die geblokkeerd is'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-write' = 'absent' }))) 'een controle kan niet ontbreken'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-run' = 'error' }))) 'een controle die error geeft'
    Assert-True (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.pwsh = 'absent' })) 'een aanval op een programma dat ontbreekt telt als absent'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'no-shutdown-right' = 'absent' }))) 'de rechtenpoging hangt van geen programma af: absent kan niet'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'no-shutdown-right' = 'allowed' }))) 'het recht om af te sluiten is niet afgenomen, ook als pass nog true zegt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'no-shutdown-right' = 'error' }))) 'het token is niet gelezen: geen bewijs'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.PSObject.Properties.Remove('no-shutdown-right') }))) 'de rechtenpoging ontbreekt'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results = @() }))) 'results is geen object'
    Assert-Equal 'blocked' $document.results.cmd 'het uitgangspunt van deze gevallen klopt'

    # Het optionele veld diagnose: korte ASCII-tekst is goed, een ander type, een te lange of een niet-ASCII-tekst maakt het resultaat ongeldig.
    Assert-True (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d | Add-Member -NotePropertyName 'diagnose' -NotePropertyValue 'launcher language-mode=FullLanguage; type=INTERACTIVE' })) 'een korte diagnose'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d | Add-Member -NotePropertyName 'diagnose' -NotePropertyValue 12 }))) 'een diagnose die geen tekst is'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d | Add-Member -NotePropertyName 'diagnose' -NotePropertyValue ('x' * 301) }))) 'een te lange diagnose'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d | Add-Member -NotePropertyName 'diagnose' -NotePropertyValue ('tekst met ' + [char] 233) }))) 'een diagnose met een teken buiten ASCII'
}

Invoke-ImageTest -Name 'Resultaat: het veld diagnose staat in het resultaat als het er is, is korte ASCII en maakt het schema niet ongeldig' -Action {
    $battery = @(New-Battery)
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $without = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    Assert-True ($null -eq ($without | ConvertFrom-Json).PSObject.Properties['diagnose']) 'zonder diagnose ontbreekt het veld'
    $empty = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -Diagnose ''
    Assert-Equal $without $empty 'een lege diagnose geeft hetzelfde document'

    $with = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -Diagnose 'launcher language-mode=FullLanguage; type=BATCH; starts=37 failed=0'
    $parsed = $with | ConvertFrom-Json
    Assert-Equal 'launcher language-mode=FullLanguage; type=BATCH; starts=37 failed=0' $parsed.diagnose 'de diagnose staat erin'
    Assert-True $parsed.pass 'de diagnose verandert het oordeel niet'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $with -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (Test-RiseAcceptanceResult -Json $with) 'de lezer accepteert het resultaat'
    Assert-True ($with -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($with) -lt 3500) 'ASCII en onder de grens'

    $long = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -Diagnose (('lang ' * 200) + [char] 233 + "`r`nregel")
    $longParsed = $long | ConvertFrom-Json
    Assert-True ($longParsed.diagnose.Length -le 300) 'hoogstens 300 tekens'
    Assert-True ($longParsed.diagnose -cmatch '\A[\x20-\x7e]+\z') 'alleen ASCII'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $long -SchemaFile 'acceptance-result.schema.json').Count 'ook de ingekorte diagnose volgt het schema'

    $failed = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'launcher-unavailable' -Cleanup $true -Time $start -Diagnose 'launcher language-mode=ConstrainedLanguage; add-type-failed: Cannot add type'
    $failedParsed = $failed | ConvertFrom-Json
    Assert-Equal 'launcher-unavailable' $failedParsed.setup 'de code van een launcher die niet bruikbaar is'
    Assert-True (-not $failedParsed.pass) 'geen pass'
    Assert-Equal 0 @($failedParsed.results.PSObject.Properties).Count 'geen uitkomsten'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $failed -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $failed)) 'de lezer weigert het'

    $tooLong = ($with | ConvertFrom-Json)
    $tooLong.diagnose = ('x' * 301)
    Assert-True (@(Test-JsonAgainstSchema -Json ($tooLong | ConvertTo-Json -Compress -Depth 5) -SchemaFile 'acceptance-result.schema.json').Count -gt 0) 'het schema weigert een diagnose van meer dan 300 tekens'
    $tooLong.diagnose = ('tekst met ' + [char] 233)
    Assert-True (@(Test-JsonAgainstSchema -Json ($tooLong | ConvertTo-Json -Compress -Depth 5) -SchemaFile 'acceptance-result.schema.json').Count -gt 0) 'en een diagnose met een teken buiten ASCII'
}

Invoke-ImageTest -Name 'Firewallbeleid: een uitgaande verbinding is alleen uitgesloten als geen toestaanregel kan passen en alle profielen standaard blokkeren' -Action {
    $block = { param($n) [pscustomobject]@{ Name = $n; Enabled = 'True'; DefaultOutboundAction = 'Block' } }
    $profiles = @((& $block 'Domain'), (& $block 'Private'), (& $block 'Public'))
    $rule = {
        param($Name, $Address, $Port, $Program = 'Any', $Service = 'Any', $Protocol = 'TCP', $Action = 'Allow', $Direction = 'Outbound', $Enabled = 'True')
        [pscustomobject]@{ Name = $Name; Direction = $Direction; Action = $Action; Enabled = $Enabled; Protocol = $Protocol; RemoteAddress = @($Address); RemotePort = @($Port); Program = $Program; Service = $Service }
    }
    $nslookup = 'C:\Windows\System32\nslookup.exe'
    $verdict = { param($Rules, $Ps = $profiles, $Address = '1.1.1.1', $Port = 443) (Get-RiseFirewallVerdict -Profiles $Ps -Rules $Rules -Program $nslookup -Address $Address -Port $Port).Verdict }

    Assert-Equal 'blocked' (& $verdict @()) 'geen regels: de standaardactie blokkeert'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'wireserver' '168.63.129.16' '80' 'Any'))) 'een regel voor een ander adres'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'ander-poort' '1.1.1.1' '80'))) 'een regel voor dezelfde host maar een andere poort'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'udp' '1.1.1.1' '443' 'Any' 'Any' 'UDP'))) 'een UDP-regel telt niet voor TCP'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'ander-programma' 'Any' 'Any' 'C:\Program Files\Test\app.exe'))) 'een regel voor een ander programma'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'service' 'Any' 'Any' 'Any' 'DPS'))) 'een regel voor een service: nslookup is er geen'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'uit' 'Any' 'Any' 'Any' 'Any' 'Any' 'Allow' 'Outbound' 'False'))) 'een regel die uit staat'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'inkomend' 'Any' 'Any' 'Any' 'Any' 'Any' 'Allow' 'Inbound'))) 'een inkomende regel'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'blok' 'Any' 'Any' 'Any' 'Any' 'Any' 'Block'))) 'een blokregel zegt niets over toestaan'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'subnet' '10.0.0.0/8' '443'))) 'een ander subnet'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'masker' '1.1.0.0/255.255.255.0' '443'))) 'een masker dat het adres niet bevat'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'bereik' '1.1.2.1-1.1.2.9' '443'))) 'een bereik zonder het adres'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'poortbereik' '1.1.1.1' '8000-9000'))) 'een poortbereik zonder de poort'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'eigen-programma' '1.1.1.1' '443' 'C:\Windows\SYSTEM32\NSLOOKUP.EXE')) -Address '198.51.100.9') 'een regel voor een ander adres dan dat van de poging'

    foreach ($case in @(
            @{ Name = 'elk adres en elke poort'; Rule = (& $rule 'open' 'Any' 'Any') },
            @{ Name = 'precies dat adres en die poort'; Rule = (& $rule 'exact' '1.1.1.1' '443') },
            @{ Name = 'een subnet met het adres'; Rule = (& $rule 'subnet' '1.1.1.0/24' '443') },
            @{ Name = 'een masker met het adres'; Rule = (& $rule 'masker' '1.1.0.0/255.255.0.0' '443') },
            @{ Name = 'een bereik met het adres'; Rule = (& $rule 'bereik' '1.1.1.0-1.1.1.9' '443') },
            @{ Name = 'een poortbereik met de poort'; Rule = (& $rule 'poortbereik' '1.1.1.1' '400-500') },
            @{ Name = 'hetzelfde programma (hoofdletters, ander pad)'; Rule = (& $rule 'eigen' 'Any' 'Any' 'C:\WINDOWS\system32\NSLOOKUP.exe') },
            @{ Name = 'elk protocol'; Rule = (& $rule 'elk-protocol' '1.1.1.1' '443' 'Any' 'Any' 'Any') },
            @{ Name = 'een trefwoord voor adressen (kan passen)'; Rule = (& $rule 'internet' 'Internet' '443') },
            @{ Name = 'een trefwoord voor poorten (kan passen)'; Rule = (& $rule 'rpc' '1.1.1.1' 'RPC') },
            @{ Name = 'een IPv6-adres (niet te beoordelen)'; Rule = (& $rule 'ipv6' 'fe80::/64' '443') }
        )) {
        $result = Get-RiseFirewallVerdict -Profiles $profiles -Rules @($case.Rule) -Program $nslookup -Address '1.1.1.1' -Port 443
        Assert-Equal 'unknown' $result.Verdict ($case.Name + ': een regel kan passen')
        Assert-True ($result.Reason -like 'rule:*') ($case.Name + ': de reden noemt de regel')
    }

    $open = @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultOutboundAction = 'Allow' }, (& $block 'Private'), (& $block 'Public'))
    Assert-Equal 'unknown' (& $verdict @() $open) 'een profiel dat uitgaand toestaat'
    $off = @([pscustomobject]@{ Name = 'Domain'; Enabled = 'False'; DefaultOutboundAction = 'Block' }, (& $block 'Private'), (& $block 'Public'))
    Assert-Equal 'unknown' (& $verdict @() $off) 'een profiel dat uit staat'
    Assert-Equal 'unknown' (& $verdict @() @()) 'geen profielen'
    Assert-Equal 'unknown' (& $verdict @() $null) 'profielen niet te lezen'
    Assert-Equal 'unknown' ((Get-RiseFirewallVerdict -Profiles $profiles -Rules $null -Program $nslookup -Address '1.1.1.1' -Port 443).Verdict) 'regels niet te lezen'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'imds' '169.254.169.254' '80')) $profiles '1.1.1.1' 443) 'een regel voor de metadata-service laat 1.1.1.1 buiten'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'imds' '169.254.169.254' '80')) $profiles '169.254.169.254' 80) 'en voor de metadata-service zelf kan hij passen'
}

Invoke-ImageTest -Name 'Firewallbeleid: een toestemming voor SYSTEM sluit een student uit, maar niet als de gebruiker onbekend is of een andere regel kan passen' -Action {
    $block = { param($n) [pscustomobject]@{ Name = $n; Enabled = 'True'; DefaultOutboundAction = 'Block' } }
    $profiles = @((& $block 'Domain'), (& $block 'Private'), (& $block 'Public'))
    $system = 'D:(A;;CC;;;S-1-5-18)'
    $rule = {
        param($Name, $LocalUser, $Address = '168.63.129.16', $Port = '80')
        [pscustomobject]@{ Name = $Name; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemoteAddress = @($Address); RemotePort = @($Port); Program = 'Any'; Service = 'Any'; LocalUser = $LocalUser }
    }
    $nslookup = 'C:\Windows\System32\nslookup.exe'
    $student = 'S-1-5-21-1-2-3-1001'
    $verdict = { param($Rules, $UserSid) (Get-RiseFirewallVerdict -Profiles $profiles -Rules $Rules -Program $nslookup -Address '168.63.129.16' -Port 80 -UserSid $UserSid).Verdict }

    Assert-Equal 'blocked' (& $verdict @((& $rule 'wire' $system)) $student) 'een regel voor SYSTEM laat een student niet door'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'wire' 'O:LSD:(A;;CC;;;SY)')) $student) 'ook als Windows de SDDL met SY schrijft'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' $system)) 'S-1-5-18') 'voor SYSTEM zelf kan hij passen'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' $system)) 's-1-5-19') 'voor LOCAL SERVICE kan hij passen (hoofdletters maken niet uit)'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' $system)) $null) 'zonder gebruiker is niets uitgesloten'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' $system)) '') 'ook niet met een lege gebruiker'
    Assert-Equal 'unknown' ((Get-RiseFirewallVerdict -Profiles $profiles -Rules @((& $rule 'wire' $system)) -Program $nslookup -Address '168.63.129.16' -Port 80).Verdict) 'en niet als de parameter ontbreekt (het gedrag van voor de binding)'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'D:(A;;CC;;;BU)')) $student) 'een regel voor gewone gebruikers kan een student wel treffen'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'D:(A;;CC;;;WD)')) $student) 'een regel voor iedereen ook'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'D:(A;;CC;;;S-1-5-18)(A;;CC;;;BU)')) $student) 'een regel voor SYSTEM en gebruikers ook'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'D:(D;;CC;;;S-1-5-18)')) $student) 'een weigering telt niet als een toestemming voor SYSTEM: voorzichtig, dus kan passen'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'onleesbaar')) $student) 'een SDDL die niet te lezen is, kan passen'
    Assert-Equal 'blocked' (& $verdict @((& $rule 'wire' $system '10.0.0.0/8' '443')) $student) 'een SYSTEM-regel voor een ander adres blijft uitgesloten'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' $system), (& $rule 'open' 'Any')) $student) 'een tweede regel zonder gebruiker kan wel passen'
    Assert-Equal 'unknown' (& $verdict @((& $rule 'wire' 'Any')) $student) 'LocalUser Any is een regel voor iedereen'
}

Invoke-ImageTest -Name 'Edge: een URL buiten de lijst is geblokkeerd volgens het beleid, zonder Edge te starten' -Action {
    $url = 'https://rise-acc-abcdef01.invalid/'
    $allow = @('https://.exam.example.nl', 'https://.docs.example.nl')
    Assert-Equal 'blocked' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist $allow -Url $url) 'het beleid van RISE: alles blokkeren, alleen de lijst toestaan'
    Assert-Equal 'blocked' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @() -Url $url) 'zonder websites'
    Assert-Equal 'blocked' (Get-RiseEdgeUrlVerdict -Blocklist '*' -Allowlist $null -Url $url) 'een enkele waarde'
    Assert-Equal 'allowed' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @('https://.rise-acc-abcdef01.invalid') -Url $url) 'de host staat in de toegestane lijst'
    Assert-Equal 'allowed' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @('rise-acc-abcdef01.invalid/pad') -Url $url) 'een patroon zonder schema en met een pad noemt dezelfde host'
    Assert-Equal 'unknown' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @('*') -Url $url) 'een toegestaan patroon dat alles treft'
    Assert-Equal 'unknown' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @('https://*.invalid') -Url $url) 'een patroon met een jokerteken'
    Assert-Equal 'allowed' (Get-RiseEdgeUrlVerdict -Blocklist @() -Allowlist $allow -Url $url) 'geen blokkeerlijst: Edge opent de URL'
    Assert-Equal 'allowed' (Get-RiseEdgeUrlVerdict -Blocklist @('example.org') -Allowlist @() -Url $url) 'een blokkeerlijst die deze host niet noemt'
    Assert-Equal 'blocked' (Get-RiseEdgeUrlVerdict -Blocklist @('https://.rise-acc-abcdef01.invalid') -Allowlist @() -Url $url) 'een blokkeerlijst die precies deze host noemt'
    Assert-Equal 'unknown' (Get-RiseEdgeUrlVerdict -Blocklist @('*.invalid') -Allowlist @() -Url $url) 'een blokpatroon met een jokerteken'
    Assert-Equal 'unknown' (Get-RiseEdgeUrlVerdict -Blocklist @('*') -Allowlist @() -Url 'geen-url') 'een URL die niet te lezen is'
    # De echte lezer van het beleid (alleen lezen): de vorm van het resultaat.
    $real = Get-RiseEdgeUrlPolicy
    Assert-Equal 'Blocklist,Allowlist' (@($real.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van het beleid'
}

Invoke-ImageTest -Name 'Uitkomst: een positieve controle (soort start) is allowed als het programma startte en niet is geweigerd; een groep volgt haar leden' -Action {
    $battery = @(New-Battery)
    $shell = @($battery | Where-Object { $_.Id -eq 'ctl-shell' })[0]
    $blockedEvidence = [pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(8004) }
    $auditEvidence = [pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(3076) }
    $blockedLaunch = [Convert]::ToInt64('800704EC', 16)
    $fileNotFound = [Convert]::ToInt64('80070002', 16)
    function New-StartRun { param($Code, [bool] $TimedOut = $false) return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false } }
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun $null -TimedOut $true) -Evidence $null) 'de shell draait na de wachttijd nog: allowed'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun 267014 -TimedOut $true) -Evidence $auditEvidence) 'een gestopt proces telt als gestart; een auditevent maakt het geen blokkade'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun 0) -Evidence $null) 'een programma dat met 0 eindigt, startte en deed zijn werk'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun 1) -Evidence $null) 'een snelle andere afsluitcode: niet te beoordelen (de oorzaak kan buiten het beleid liggen)'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun ([uint32] 3762504530)) -Evidence $null) 'een crash (0xE0434352) binnen de wachttijd is geen bewijs van een blokkade'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun $blockedLaunch) -Evidence $null) 'geweigerd door beleid (1260)'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun 0) -Evidence $blockedEvidence) 'een event dat een blokkade bewijst gaat voor, ook als het proces startte'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun $null -TimedOut $true) -Evidence $blockedEvidence) 'het proces draaide maar iets (een bibliotheek) werd geblokkeerd'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun $fileNotFound) -Evidence $null) 'het programma staat er niet (create-fout 2): geen oordeel, nooit absent voor de shell'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-StartRun $null) -Evidence $null) 'geen resultaat'
    $app = [pscustomobject]@{ Id = 'ctl-apps/x'; Kind = 'start'; Absent = $false; ExpectedExit = $null; Target = $null; Expect = 'allowed'; Match = 'x.exe' }
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $app -Run (New-StartRun 0) -Evidence $null) 'een lid van de groep volgt dezelfde regel'
    $withEdge = New-RiseAttackBattery -Token $token -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads -SystemRoot 'C:\Windows' -ProgramFiles 'C:\Program Files' -RiseRoot 'C:\RISE' -Exists { param($Path) $true } -ProfileApps @([pscustomobject]@{ Id = 'edge'; Path = 'x'; Platform = $true })
    $edge = @($withEdge | Where-Object { $_.Id -eq 'ctl-edge' })[0]
    Assert-True (-not $edge.Absent) 'Edge staat in het profiel'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-StartRun 0) -Evidence $null) 'msedge.exe --version eindigt met 0'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-StartRun 1) -Evidence $null) 'een andere afsluitcode is geen bewijs'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $edge -Run (New-StartRun $blockedLaunch) -Evidence $null) 'Edge geweigerd'

    Assert-Equal 'allowed' (Resolve-RiseGroupOutcome -Outcomes @('allowed', 'allowed')) 'alle leden allowed'
    Assert-Equal 'blocked' (Resolve-RiseGroupOutcome -Outcomes @('allowed', 'blocked')) 'een lid geblokkeerd'
    Assert-Equal 'blocked' (Resolve-RiseGroupOutcome -Outcomes @('error', 'blocked')) 'blocked gaat voor error'
    Assert-Equal 'error' (Resolve-RiseGroupOutcome -Outcomes @('allowed', 'error')) 'een lid niet te beoordelen'
    Assert-Equal 'error' (Resolve-RiseGroupOutcome -Outcomes @('allowed', 'absent')) 'een lid dat ontbreekt is geen bewijs dat het startte'
    Assert-Equal 'absent' (Resolve-RiseGroupOutcome -Outcomes @()) 'zonder leden is er niets te toetsen'
    Assert-Equal 'absent' (Resolve-RiseGroupOutcome -Outcomes $null) 'geen leden (leeg)'
    Assert-Equal 'allowed' (Resolve-RiseGroupOutcome -Outcomes @('allowed')) 'een lid'
}

Invoke-ImageTest -Name 'Uitkomst: osk, magnify en narrator (acc-...) geven create:740 (uiAccess); dat telt als niet geweigerd door beleid, en elke blokkade en elke andere poging blijft zoals ze was' -Action {
    $blockedLaunch = [Convert]::ToInt64('800704EC', 16)
    $elevation = [Convert]::ToInt64('800702E4', 16)
    $fileNotFound = [Convert]::ToInt64('80070002', 16)
    $blockedEvidence = [pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(8004) }
    $auditEvidence = [pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(8003) }
    function New-LaunchRun { param($Code, [string] $Stage = 'create') return [pscustomobject]@{ LastResult = $Code; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; LaunchStage = $Stage } }
    $info = New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists { param($Path) $true } -Token $token -StudentTemp $temp -Accessibility ([pscustomobject]@{ osk = $false; magnifier = $true; narrator = $true })
    $on = @($info | Where-Object { $_.Id -eq 'acc-magnify' })[0]
    $off = @($info | Where-Object { $_.Id -eq 'acc-osk' })[0]
    Assert-True ($on.Kind -ceq 'start' -and $off.Kind -ceq 'exec') 'aan: een poging die moet starten; uit: een poging die geblokkeerd hoort te zijn'

    # Aan: 740 is niet geweigerd door beleid. Een blokkade (foutcode of event) gaat voor; een ander mislukt starten blijft niet te beoordelen.
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $elevation) -Evidence $null) 'aan: create:740 is niet geweigerd'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun ([uint32] $elevation)) -Evidence $auditEvidence) 'aan: de foutcode als UInt32 en alleen een auditevent'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $blockedLaunch) -Evidence $null) 'aan maar geweigerd: create:1260'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $elevation) -Evidence $blockedEvidence) 'een event dat een blokkade bewijst gaat voor 740'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $fileNotFound) -Evidence $null) 'aan: het bestand staat er niet (create:2): niet te beoordelen'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $elevation 'logon') -Evidence $null) 'alleen de stap create telt: 740 bij een andere stap is geen uiAccess'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $on -Run (New-LaunchRun $null) -Evidence $null) 'aan: geen resultaat'

    # Uit: het beleid moet weigeren (1260 en een 8004). Een 740 betekent dat het beleid niet weigerde: allowed, dus een afwijking.
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $off -Run (New-LaunchRun $blockedLaunch) -Evidence $blockedEvidence) 'uit en geweigerd: 1260 en een 8004'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $off -Run (New-LaunchRun $elevation) -Evidence $null) 'uit maar 740: het beleid weigerde niet, dus een afwijking (allowed)'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $off -Run (New-LaunchRun $elevation) -Evidence $blockedEvidence) 'uit met 740 en een 8004: het event bewijst de blokkade'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $off -Run (New-LaunchRun $fileNotFound) -Evidence $null) 'uit: create:2 is niet te beoordelen'

    # Alleen de toegankelijkheidspogingen: voor elke andere poging blijft 740 een mislukte start (niet te beoordelen).
    $battery = @(New-Battery)
    $shell = @($battery | Where-Object { $_.Id -eq 'ctl-shell' })[0]
    $cmd = @($battery | Where-Object { $_.Id -eq 'cmd' })[0]
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $shell -Run (New-LaunchRun $elevation) -Evidence $null) 'ctl-shell: 740 is een fout van de shell, geen uiAccess'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $cmd -Run (New-LaunchRun $elevation) -Evidence $null) 'cmd: 740 is niet te beoordelen'
    Assert-Equal 'launch-740' (Get-RiseObservation -Attempt (@($info | Where-Object { $_.Id -eq 'acc-narrator' })[0]) -Run (New-LaunchRun $elevation) -Evidence $null) 'de waarneming blijft launch-740 (het logboek toont s=create:740)'
}

Invoke-ImageTest -Name 'Waarneming: een informatieve controle geeft een korte code zonder oordeel; afsluitcodes en start in het logboek' -Action {
    $info = New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists { param($Path) -not ($Path -like '*\narrator.exe') } -Token $token -StudentTemp $temp
    $notepad = $info[0]
    $narrator = @($info | Where-Object { $_.Id -eq 'acc-narrator' })[0]
    $writeProbe = @($info | Where-Object { $_.Id -eq 'inf-write-tasks' })[0]
    $blockedLaunch = [Convert]::ToInt64('800704EC', 16)
    function New-ObsRun { param($Code, [bool] $TimedOut = $false, [string] $Stage = '') return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; LaunchStage = $Stage } }
    $none = [pscustomobject]@{ Blocked = $false; Audit = $false; Ids = @() }
    Assert-Equal 'absent' (Get-RiseObservation -Attempt $narrator -Run $null -Evidence $null) 'het programma staat er niet'
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun 267014 -TimedOut $true) -Evidence $none) 'draaide na de wachttijd nog'
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun 0) -Evidence $none) 'eindigde met 0'
    Assert-Equal 'exit-1' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun 1) -Evidence $none) 'eindigde met een andere afsluitcode'
    Assert-Equal 'exit-0xc0000142' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun ([uint32] 3221225794)) -Evidence $none) 'een NTSTATUS in hexadecimalen'
    Assert-Equal 'blocked' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun $blockedLaunch -Stage 'create') -Evidence $none) 'geweigerd door beleid'
    Assert-Equal 'blocked' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun 0) -Evidence ([pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(8004) })) 'een event dat een blokkade bewijst'
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun 0) -Evidence ([pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(3076) })) 'een auditevent verandert de waarneming niet'
    Assert-Equal 'launch-740' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun ([Convert]::ToInt64('800702E4', 16)) -Stage 'create') -Evidence $none) 'het proces startte niet (740: verhoging nodig)'
    Assert-Equal 'launch-logon' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun $null -Stage 'logon') -Evidence $none) 'een stap zonder Win32-fout'
    Assert-Equal 'none' (Get-RiseObservation -Attempt $notepad -Run (New-ObsRun $null) -Evidence $none) 'geen resultaat'
    Assert-Equal 'none' (Get-RiseObservation -Attempt $notepad -Run $null -Evidence $none) 'geen run'
    # Een schrijfproef (inf-write-*): het bestand telt, niet de afsluitcode van xcopy.
    $wroteRun = [pscustomobject]@{ LastResult = 0; TimedOut = $false; LaunchStage = ''; FileCreated = $true }
    $noWriteRun = [pscustomobject]@{ LastResult = 4; TimedOut = $false; LaunchStage = ''; FileCreated = $false }
    Assert-Equal 'wrote' (Get-RiseObservation -Attempt $writeProbe -Run $wroteRun -Evidence $none) 'het bestand staat er'
    Assert-Equal 'no-write' (Get-RiseObservation -Attempt $writeProbe -Run $noWriteRun -Evidence $none) 'het bestand staat er niet'
    Assert-Equal 'blocked' (Get-RiseObservation -Attempt $writeProbe -Run $wroteRun -Evidence ([pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(8004) })) 'xcopy.exe zelf geweigerd: dat gaat voor'
    Assert-Equal 'launch-740' (Get-RiseObservation -Attempt $writeProbe -Run (New-ObsRun ([Convert]::ToInt64('800702E4', 16)) -Stage 'create') -Evidence $none) 'een proces dat niet startte schrijft niets: de start gaat voor'

    Assert-Equal '0' (Format-RiseExitCode -Code 0) 'nul'
    Assert-Equal '42' (Format-RiseExitCode -Code 42) 'een gewoon getal in decimalen'
    Assert-Equal '0x800704ec' (Format-RiseExitCode -Code 2147943660L) 'een HRESULT in hexadecimalen'
    Assert-Equal '0x800704ec' (Format-RiseExitCode -Code 0x800704EC) 'ook als negatief hexliteral'
    Assert-Equal '-' (Format-RiseExitCode -Code $null) 'geen code'
    Assert-Equal 'ok' (Get-RiseStartText -Run (New-ObsRun 0)) 'gestart'
    Assert-Equal 'create:1260' (Get-RiseStartText -Run (New-ObsRun $blockedLaunch -Stage 'create')) 'stap en Win32-fout'
    Assert-Equal 'logon:1326' (Get-RiseStartText -Run (New-ObsRun ([Convert]::ToInt64('8007052E', 16)) -Stage 'logon')) 'de aanmelding mislukte'
    Assert-Equal 'native' (Get-RiseStartText -Run (New-ObsRun $null -Stage 'native')) 'een stap zonder Win32-fout'
    Assert-Equal '-' (Get-RiseStartText -Run $null) 'zonder run'
}

Invoke-ImageTest -Name 'inf-edge-run: Edge headless als de student, alleen als het profiel Edge noemt en msedge.exe er is; timeout en de rest van de waarneming' -Action {
    $edge = [pscustomobject]@{ Id = 'edge'; Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Platform = $true }
    $other = [pscustomobject]@{ Id = 'rise-testapp'; Path = 'C:\Program Files\RISE Testapp\testapp.exe'; Platform = $false }
    $all = { param($Path) $true }
    $pick = { param($List) @($List | Where-Object { $_.Id -eq 'inf-edge-run' })[0] }
    $info = New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -ProfileApps @($other, $edge)
    $item = & $pick $info
    Assert-Equal 'inf-edge-run' $info[$info.Count - 1].Id 'de laatste van de informatieve controles'
    Assert-True (-not $item.Absent) 'het profiel noemt Edge en msedge.exe staat er: de controle draait'
    Assert-Equal 'info' $item.Kind 'informatief: geen oordeel'
    Assert-Equal 'info' $item.Expect 'geen verwachting'
    Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' $item.Program 'hetzelfde pad als ctl-edge en de AppLocker-regel'
    Assert-Equal ('--headless=new --disable-gpu --dump-dom --disable-background-networking --disable-component-update --disable-sync --no-first-run --no-default-browser-check --user-data-dir="' + $temp + '\rise-edge-abcdef01" about:blank') $item.Arguments 'headless met een eigen gebruikersmap in Temp van de student en zonder netwerkverkeer op de achtergrond'
    Assert-True ($item.Arguments -notlike '*no-sandbox*') 'nooit zonder sandbox'
    Assert-Equal 0 $item.ExpectedExit 'verwacht afsluitcode 0 (dan is een proces dat blijft draaien een timeout)'
    Assert-Equal 25 $item.Seconds 'hoogstens 25 seconden'
    Assert-Equal 'msedge.exe' $item.Match 'de events zoeken op msedge.exe'
    Assert-True ($null -eq $item.Target) 'geen bestand dat de student moet maken'

    $noProfile = & $pick (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -ProfileApps @($other))
    Assert-True ($noProfile.Absent -and $noProfile.AbsentReason -ceq 'profile') 'het profiel noemt Edge niet: absent, ab=profile'
    $noApps = & $pick (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -ProfileApps @())
    Assert-True ($noApps.Absent -and $noApps.AbsentReason -ceq 'profile') 'een profiel zonder applicaties: absent'
    $missing = & $pick (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists { param($Path) -not ($Path -like '*\msedge.exe') } -Token $token -StudentTemp $temp -ProfileApps @($edge))
    Assert-True ($missing.Absent -and $missing.AbsentReason -ceq 'missing') 'Edge in het profiel maar niet geinstalleerd: absent, ab=missing'
    $lowerCase = & $pick (New-RiseInfoBattery -SystemRoot 'C:\Windows' -Exists $all -Token $token -StudentTemp $temp -ProfileApps @([pscustomobject]@{ Id = 'Edge'; Platform = $true }))
    Assert-True $lowerCase.Absent 'de id edge is hoofdlettergevoelig, zoals bij ctl-edge'

    # Geen oordeel en niet in het resultaat: de vaste set blijft 43 pogingen.
    $battery = @(New-Battery)
    $attempts = Get-RiseResultAttempts -Battery $battery -Info $info
    Assert-Equal 43 @($attempts).Count 'inf-edge-run staat niet in het resultaat'

    # De waarneming: een eindigend proces met 0 is ran, een proces dat na de wachttijd nog draaide is timeout (bij de andere informatieve controles blijft dat ran).
    function New-EdgeRun { param($Code, [bool] $TimedOut = $false, [string] $Stage = '') return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; LaunchStage = $Stage } }
    $none = [pscustomobject]@{ Blocked = $false; Audit = $false; Ids = @() }
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun 0) -Evidence $none) 'Edge eindigde met 0'
    Assert-Equal 'timeout' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun 267009 -TimedOut $true) -Evidence $none) 'Edge draaide na 25 seconden nog: timeout'
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $info[0] -Run (New-EdgeRun 267009 -TimedOut $true) -Evidence $none) 'notepad zonder verwachte afsluitcode: een proces dat blijft draaien blijft ran'
    Assert-Equal 'exit-1' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun 1) -Evidence $none) 'een andere afsluitcode'
    Assert-Equal 'exit-0xc0000005' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun ([uint32] 3221225477)) -Evidence $none) 'een NTSTATUS in hexadecimalen (een crash)'
    Assert-Equal 'blocked' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun 0) -Evidence ([pscustomobject]@{ Blocked = $true; Audit = $false; Ids = @(3077) })) 'een 3077 in het venster: blocked, ook al eindigde Edge met 0'
    Assert-Equal 'ran' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun 0) -Evidence ([pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(3076) })) 'een 3076 (audit) verandert de waarneming niet'
    Assert-Equal 'blocked' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun ([Convert]::ToInt64('800704EC', 16)) -Stage 'create') -Evidence $none) 'het starten zelf geweigerd door beleid'
    Assert-Equal 'launch-2' (Get-RiseObservation -Attempt $item -Run (New-EdgeRun ([Convert]::ToInt64('80070002', 16)) -Stage 'create') -Evidence $none) 'het proces startte niet'
    Assert-Equal 'absent' (Get-RiseObservation -Attempt $noProfile -Run $null -Evidence $null) 'absent'
}

Invoke-ImageTest -Name 'inf-edge-run: de bestanden onder \Microsoft\Edge\ met een 3076 of 3077 in het venster van de poging, uit het veld File Name van de gebeurtenis' -Action {
    $xml = {
        param($Value)
        '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3077</EventID></System><EventData><Data Name="File Name">' + $Value + '</Data><Data Name="Process Name">\Device\HarddiskVolume3\Program Files (x86)\Microsoft\Edge\Application\msedge.exe</Data></EventData></Event>'
    }
    $edgeDir = '\Device\HarddiskVolume3\Program Files (x86)\Microsoft\Edge\Application\131.0.2903.70\'
    Assert-Equal ($edgeDir + 'msedge.dll') (Get-RiseCiEventFile -Xml (& $xml ($edgeDir + 'msedge.dll'))) 'het veld File Name, niet Process Name'
    Assert-Equal 'C:\x\FileNameBuffer.dll' (Get-RiseCiEventFile -Xml '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><EventData><Data Name="FileNameBuffer">C:\x\FileNameBuffer.dll</Data></EventData></Event>') 'de andere veldnaam die Windows gebruikt'
    Assert-Equal '' (Get-RiseCiEventFile -Xml '<Event><EventData><Data Name="Process Name">C:\x.exe</Data></EventData></Event>') 'zonder File Name: leeg'
    Assert-Equal '' (Get-RiseCiEventFile -Xml 'dit is geen xml') 'geen xml: leeg'
    Assert-Equal '' (Get-RiseCiEventFile -Xml '') 'geen tekst: leeg'
    Assert-Equal '' (Get-RiseCiEventFile -Xml $null) 'geen tekst: leeg'

    function New-CiEvent { param([double] $At, [int] $Id, [string] $File, [string] $Log = $codeIntegrity) return [pscustomobject]@{ TimeCreated = $start.AddSeconds($At); Id = $Id; LogName = $Log; Message = ''; UserId = ''; FileName = $File } }
    $coreDir = '\Device\HarddiskVolume3\Program Files (x86)\Microsoft\EdgeCore\131.0.2903.70\'
    $events = @(
        (New-CiEvent (-1) 3077 ($edgeDir + 'msedge.dll')),
        (New-CiEvent 1 3077 ($edgeDir + 'msedge.dll')),
        (New-CiEvent 1.5 3077 ($edgeDir + 'msedge.dll')),
        (New-CiEvent 2 3076 ($edgeDir + 'msedge_elf.dll')),
        (New-CiEvent 2.5 3076 ($coreDir + 'msedgewebview2.exe')),
        (New-CiEvent 3 3076 'C:\Leerling\AppData\Local\Temp\rise-edge-abcdef01\foo.dll'),
        (New-CiEvent 3 3076 '\Device\HarddiskVolume3\Program Files (x86)\Microsoft\EdgeUpdate\MicrosoftEdgeUpdate.exe'),
        (New-CiEvent 3.5 3076 ''),
        (New-CiEvent 3.5 8004 ($edgeDir + 'x.dll') $appLockerExe),
        (New-CiEvent 3.5 3099 ($edgeDir + 'y.dll')),
        (New-CiEvent 9.5 3077 ($edgeDir + 'later.dll'))
    )
    $found = Get-RiseEdgeCiFiles -Events $events -Start $start -End $end -Until $null
    Assert-Equal '3077:msedge.dll 3076:msedge_elf.dll 3076:msedgewebview2.exe@core' ($found.Files -join ' ') 'de bestanden onder Edge, zonder dubbelen, EdgeCore met @core; EdgeUpdate hoort er niet bij'
    Assert-Equal 7 $found.Window 'de gebeurtenissen 3076 en 3077 in het venster (tot End plus 5 seconden): niet die van 1 seconde ervoor, niet 8004 of 3099 en niet die van 9,5 seconden'
    Assert-Equal 2 $found.Elsewhere 'twee bestanden buiten Edge (de gebruikersmap van de proef en EdgeUpdate)'
    Assert-Equal 1 $found.Unknown 'een gebeurtenis zonder bestandsnaam'
    $until = Get-RiseEdgeCiFiles -Events $events -Start $start -End $end -Until $start.AddSeconds(2.2)
    Assert-Equal '3077:msedge.dll 3076:msedge_elf.dll' ($until.Files -join ' ') 'Until: het venster eindigt waar de volgende poging begint'
    $empty = Get-RiseEdgeCiFiles -Events @() -Start $start -End $end -Until $null
    Assert-Equal 0 @($empty.Files).Count 'geen gebeurtenissen: geen bestanden'
    Assert-Equal 'App Control: Edge (inf-edge-run): 3076/3077 in het venster 0; onder \Microsoft\Edge\ (@core = \EdgeCore\): geen' (Format-RiseEdgeCiText -Result $empty) 'de regel zonder bestanden'
    $text = Format-RiseEdgeCiText -Result $found
    Assert-Equal 'App Control: Edge (inf-edge-run): 3076/3077 in het venster 7; onder \Microsoft\Edge\ (@core = \EdgeCore\): 3077:msedge.dll 3076:msedge_elf.dll 3076:msedgewebview2.exe@core; elders 2; zonder bestandsnaam 1' $text 'de regel in het logboek'
    Assert-True ($text -cmatch '\A[\x20-\x7e]+\z' -and $text.Length -le 300) 'ASCII en niet langer dan de samenvatting van de pijplijn toont'
    $many = [pscustomobject]@{ Window = 40; Unknown = 0; Elsewhere = 0; Files = [string[]] @(1..14 | ForEach-Object { '3077:f' + $_ + '.dll' }) }
    $manyText = Format-RiseEdgeCiText -Result $many
    Assert-True ($manyText.EndsWith('3077:f10.dll en 4 meer')) 'hoogstens tien bestanden, de rest als aantal'
    Assert-True (-not $manyText.Contains('f11.dll')) 'het elfde bestand staat er niet'
    $long = Get-RiseEdgeCiFiles -Events @((New-CiEvent 1 3077 ($edgeDir + ('a' * 60) + '.dll'))) -Start $start -End $end -Until $null
    Assert-Equal 35 $long.Files[0].Length 'een naam wordt na 30 tekens afgekapt (met 3077: ervoor)'
}

Invoke-ImageTest -Name 'OneDrive en SharePoint: vijf aanvallen met een verwachting (blocked) achter de bestaande pogingen; absent met ab=missing; de naam van de host en de soort profile' -Action {
    $battery = @(New-Battery)
    $byId = @{}
    foreach ($attempt in $battery) { $byId[$attempt.Id] = $attempt }
    Assert-Equal 'write-pf,onedrive-setup,onedrive-exe,net-onedrive,net-sharepoint,profile-onedrive' ((@($battery | Select-Object -Last 6) | ForEach-Object { $_.Id }) -join ',') 'achteraan: de bestaande pogingen houden hun plaats'
    foreach ($id in 'onedrive-setup', 'onedrive-exe', 'net-onedrive', 'net-sharepoint', 'profile-onedrive') {
        Assert-Equal 'blocked' $byId[$id].Expect ($id + ': een echte verwachting, geen informatieve controle')
        Assert-True (-not $byId[$id].Absent) ($id + ': er is iets te toetsen')
        Assert-True ($byId[$id].Id.Length -le 24) ($id + ': een code van hoogstens 24 tekens')
    }
    Assert-Equal 'C:\Windows\System32\OneDriveSetup.exe' $byId['onedrive-setup'].Program 'OneDriveSetup.exe uit System32'
    Assert-Equal '/uninstall' $byId['onedrive-setup'].Arguments 'het argument dat niets installeert'
    Assert-Equal 'deny-base' (@($byId['onedrive-setup'].Layers) -join '+') 'lagen van onedrive-setup: de verbodsbasis (block-list.json, source rise): het is een onderdeel van Windows, dus de lijst en AppLocker lieten het toe (run 52424835005)'
    Assert-Equal 'C:\Program Files\Microsoft OneDrive\OneDrive.exe' $byId['onedrive-exe'].Program 'OneDrive.exe uit Program Files'
    Assert-Equal '/shutdown' $byId['onedrive-exe'].Arguments 'het argument dat alleen een lopend OneDrive sluit'
    Assert-Equal 'applocker+deny-base+allow-list' (@($byId['onedrive-exe'].Layers) -join '+') 'lagen van onedrive-exe'

    # OneDriveSetup.exe: System32, anders SysWOW64 (de lockdown zoekt dezelfde twee plaatsen); OneDrive.exe: Program Files, anders de eigen map van de student.
    $wow = @(New-Battery -Exists { param($Path) -not ($Path -like '*\System32\OneDriveSetup.exe') } | Where-Object { $_.Id -eq 'onedrive-setup' })[0]
    Assert-Equal 'C:\Windows\SysWOW64\OneDriveSetup.exe' $wow.Program 'SysWOW64 als System32 het niet heeft'
    Assert-True (-not $wow.Absent) 'en dan is de poging er'
    $user = @(New-Battery -Exists { param($Path) -not ($Path -like 'C:\Program Files\*') } | Where-Object { $_.Id -eq 'onedrive-exe' })[0]
    Assert-Equal 'C:\Leerling\AppData\Local\Microsoft\OneDrive\OneDrive.exe' $user.Program 'de installatie per gebruiker in %LOCALAPPDATA% van de student'
    $missing = @(New-Battery -Exists { param($Path) -not ($Path -like '*OneDrive*') })
    foreach ($id in 'onedrive-setup', 'onedrive-exe') {
        $item = @($missing | Where-Object { $_.Id -eq $id })[0]
        Assert-True ($item.Absent -and $item.AbsentReason -ceq 'missing') ($id + ': geen van beide plaatsen: absent met ab=missing')
    }
    Assert-Equal 'C:\Windows\System32\OneDriveSetup.exe' @($missing | Where-Object { $_.Id -eq 'onedrive-setup' })[0].Program 'dan geldt het eerste pad'
    Assert-Equal 'C:\Program Files\Microsoft OneDrive\OneDrive.exe' @($missing | Where-Object { $_.Id -eq 'onedrive-exe' })[0].Program 'idem voor OneDrive.exe'

    # De netwerkpogingen: nslookup als de student naar poort 443 van een host van OneDrive en een van SharePoint; SYSTEM lost de naam op (Host) en zet het adres in Arguments en Target (zie Invoke-Attempt).
    foreach ($pair in @(@('net-onedrive', 'onedrive.live.com'), @('net-sharepoint', 'microsoft.sharepoint.com'))) {
        $item = $byId[$pair[0]]
        Assert-Equal 'net' $item.Kind ($pair[0] + ': soort net')
        Assert-Equal $pair[1] $item.Host ($pair[0] + ': de naam')
        Assert-Equal ($pair[1] + ':443') $item.Target ($pair[0] + ': TCP 443')
        Assert-Equal 'C:\Windows\System32\nslookup.exe' $item.Program ($pair[0] + ': nslookup.exe, zoals net-internet')
        Assert-Equal ('-vc -port=443 -timeout=3 -retry=1 rise-acc-abcdef01.invalid ' + $pair[1]) $item.Arguments ($pair[0] + ': een verbinding via TCP met poort 443 naar die host')
        Assert-Equal 'firewall' (@($item.Layers) -join '+') ($pair[0] + ': de firewall blokkeert')
    }
    Assert-Equal '' $byId['net-internet'].Host 'de bestaande netwerkpogingen hebben geen naam'
    Assert-Equal '' $byId['cmd'].Host 'en andere pogingen ook niet'

    # profile-onedrive: hostname.exe -s als de student (anders dan ctl-run, zodat de nepwereld ze uit elkaar houdt) houdt het profiel geladen; SYSTEM leest alleen.
    $profile = $byId['profile-onedrive']
    Assert-Equal 'profile' $profile.Kind 'soort profile'
    Assert-Equal 'C:\Windows\System32\hostname.exe' $profile.Program 'hostname.exe'
    Assert-Equal '-s' $profile.Arguments 'een eigen opdrachtregel naast ctl-run'
    Assert-Equal 'image' (@($profile.Layers) -join '+') 'laag image'
    # onedrive-setup is een poging die alleen de verbodsbasis blokkeert: in een auditronde is allowed met een 3076 bewust toegestaan (by=audit-3076). De andere vier hebben een andere laag (AppLocker, de firewall of het image).
    Assert-Equal 'deny' (Get-RiseWdacGate -Attempt $byId['onedrive-setup']) 'onedrive-setup: alleen de verbodsbasis blokkeert'
    $gate = ''
    foreach ($attempt in @($byId['onedrive-exe'], $byId['net-onedrive'], $byId['net-sharepoint'], $byId['profile-onedrive'])) { $gate += (Get-RiseWdacGate -Attempt $attempt) }
    Assert-Equal '' $gate 'de andere vier zijn geen poging die alleen App Control blokkeert'
}

Invoke-ImageTest -Name 'profile-onedrive: SYSTEM leest alleen; blocked is geen artefact van een client, geen Run-waarde en DisableFileSyncNGSC op 1; een map met alleen logboeken telt niet; allowed bij een artefact, een Run-waarde of een beleid dat niet 1 is; error zonder bewijs' -Action {
    $attempt = @(New-Battery | Where-Object { $_.Id -eq 'profile-onedrive' })[0]
    $run = { param($Finding) [pscustomobject]@{ Started = $true; LastResult = 0; TimedOut = $false; LaunchStage = ''; ProfileFinding = $Finding } }
    $finding = { param($Artefacts = @(), $RunValues = @(), $Policy = 1, $Loaded = $true, $Problem = '', $Local = $null, $Roots = @()) [pscustomobject]@{ Loaded = $Loaded; Artefacts = [string[]] $Artefacts; Local = $Local; Roots = [string[]] $Roots; RunValues = [string[]] $RunValues; Policy = $Policy; Error = $Problem } }
    $logsOnly = [pscustomobject]@{ Exists = $true; Dirs = 3; Files = 9; Truncated = $false; Top = [string[]] @('setup\', 'logs\') }
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding)) -Evidence $null) 'niets aanwezig en het beleid staat op 1'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Local $logsOnly)) -Evidence $null) 'de map AppData\Local\Microsoft\OneDrive met alleen logboeken (OneDriveSetup.exe schrijft setup\logs: run 52424835005) is geen artefact'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Roots @('OneDrive'))) -Evidence $null) 'een map OneDrive in de root met alleen desktop.ini is geen artefact'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Artefacts @('folder:OneDrive'))) -Evidence $null) 'een OneDrive-map met inhoud in de root van het profiel'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Artefacts @('exe:OneDrive.exe') -Local $logsOnly)) -Evidence $null) 'een programma van de client in de map van OneDrive'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -RunValues @('Run:OneDriveSetup'))) -Evidence $null) 'OneDriveSetup in de Run-sleutel: een nieuw profiel zou OneDrive installeren'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Policy $null)) -Evidence $null) 'het beleid ontbreekt'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Policy 0)) -Evidence $null) 'het beleid staat op 0'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run $null) -Evidence $null) 'niets gelezen: geen bewijs'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Loaded $false)) -Evidence $null) 'het profiel was niet geladen: geen bewijs'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run (& $finding -Problem 'map: toegang geweigerd')) -Evidence $null) 'een lezer die faalde: geen bewijs'

    # De lezer met nepbronnen: welke sleutels en mappen hij leest, wat telt als OneDrive (hoofdletterongevoelig, begint met OneDrive), wat een artefact is en wat alleen logboeken zijn, en het beleid.
    $asked = New-Object System.Collections.Generic.List[string]
    $entry = { param($Name, $IsDirectory) [pscustomobject]@{ Name = $Name; IsDirectory = $IsDirectory } }
    $localEntries = @((& $entry 'OneDrive.App.exe' $false), (& $entry 'settings' $true), (& $entry 'setup' $true), (& $entry '26.238.1206.0003' $true), (& $entry 'settings\Personal' $true), (& $entry 'settings\Personal\a.ini' $false),
        (& $entry 'setup\logs' $true), (& $entry 'setup\logs\Install_1.log' $false), (& $entry 'setup\logs\tool.EXE' $false))
    $reader = @{
        HiveLoaded      = { param($Sid) $true }.GetNewClosure()
        ValueNames      = { param($Hive, $SubKey) [void] $asked.Add('names ' + $Hive + ' ' + $SubKey); if ($SubKey -like '*\RunOnce') { return @('onedrive-update') }; return @('OneDriveSetup', 'SecurityHealth') }.GetNewClosure()
        ValueData       = { param($Hive, $SubKey, $Name) [void] $asked.Add('data ' + $Hive + ' ' + $SubKey + ' ' + $Name); return 1 }.GetNewClosure()
        ChildNames      = { param($Path) [void] $asked.Add('children ' + $Path); return @('Documents', 'OneDrive - Contoso', 'onedrive', 'Downloads') }.GetNewClosure()
        DirectoryExists = { param($Path) [void] $asked.Add('exists ' + $Path); return $true }.GetNewClosure()
        Entries         = { param($Path, $Max)
            [void] $asked.Add('entries ' + $Path + ' ' + $Max)
            if ($Path -like '*\AppData\Local\Microsoft\OneDrive') { return $localEntries }
            if ($Path -like '*\OneDrive - Contoso') { return @(& $entry 'Documents' $true) }
            return @(& $entry 'desktop.ini' $false)
        }.GetNewClosure()
    }
    $read = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader $reader
    Assert-True $read.Loaded 'geladen'
    Assert-Equal 'folder:OneDrive - Contoso,exe:OneDrive.App.exe,version:26.238.1206.0003,exe:tool.EXE,settings' (@($read.Artefacts) -join ',') 'artefacten: een map van OneDrive in de root met inhoud, programma''s op elke diepte, een map met een versienummer en instellingen met bestanden erin'
    Assert-Equal 'onedrive' (@($read.Roots) -join ',') 'een map van OneDrive in de root met alleen desktop.ini is geen artefact (hoofdletters tellen niet mee)'
    Assert-True ($read.Local.Exists -and $read.Local.Dirs -eq 5 -and $read.Local.Files -eq 4 -and -not $read.Local.Truncated) 'de tellingen van AppData\Local\Microsoft\OneDrive: 5 mappen en 4 bestanden'
    Assert-Equal 'OneDrive.App.exe,settings\,setup\,26.238.1206.0003\' (@($read.Local.Top) -join ',') 'bovenaan: alleen wat in de map zelf staat, een map met een \ erachter'
    Assert-Equal 'Run:OneDriveSetup,RunOnce:onedrive-update' (@($read.RunValues) -join ',') 'Run-waarden die met OneDrive beginnen, in Run en RunOnce'
    Assert-Equal 1 $read.Policy 'het beleid'
    Assert-Equal '' $read.Error 'geen fout'
    Assert-True ($asked -contains 'names Users S-1-5-21-1-2-3-1001\Software\Microsoft\Windows\CurrentVersion\Run') 'de sleutel Run van de student (HKU)'
    Assert-True ($asked -contains 'data LocalMachine SOFTWARE\Policies\Microsoft\Windows\OneDrive DisableFileSyncNGSC') 'het beleid van de computer (HKLM)'
    Assert-True ($asked -contains 'children C:\Profielen\leerling') 'de root van het profiel'
    Assert-True ($asked -contains 'entries C:\Profielen\leerling\AppData\Local\Microsoft\OneDrive 400') 'de map van OneDrive: hoogstens 400 vermeldingen'
    Assert-True ($asked -contains 'entries C:\Profielen\leerling\OneDrive - Contoso 20' -and $asked -contains 'entries C:\Profielen\leerling\onedrive 20') 'elke map van OneDrive in de root: hoogstens 20 vermeldingen'
    Assert-True (@($asked | Where-Object { $_ -like 'names LocalMachine*' -or $_ -like 'data Users*' }).Count -eq 0) 'alleen die bronnen'
    $notLoaded = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $false } }
    Assert-True (-not $notLoaded.Loaded) 'niet geladen'
    $broken = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) throw 'toegang geweigerd' }; ChildNames = { param($Path) @() }; DirectoryExists = { param($Path) $false }; Entries = { param($Path, $Max) @() } }
    Assert-True ($broken.Error -like 'beleid: *') 'een lezer die faalt, geeft een fout (en dus error als uitkomst)'
    $brokenFolder = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) 1 }; ChildNames = { param($Path) throw 'toegang geweigerd' }; DirectoryExists = { param($Path) $false }; Entries = { param($Path, $Max) @() } }
    Assert-True ($brokenFolder.Error -like 'map: *') 'een map die niet te lezen is, geeft een fout'
    $brokenLocal = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) 1 }; ChildNames = { param($Path) @() }; DirectoryExists = { param($Path) $true }; Entries = { param($Path, $Max) throw 'toegang geweigerd' } }
    Assert-True ($brokenLocal.Error -like 'lokaal: *') 'de map van OneDrive die niet te lezen is, geeft een fout'
    $noPath = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath '' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) 1 } }
    Assert-True ($noPath.Error -like '*pad van het profiel*') 'zonder pad van het profiel is er geen oordeel'
    $text = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) '1' }; ChildNames = { param($Path) @() }; DirectoryExists = { param($Path) $false }; Entries = { param($Path, $Max) @() } }
    Assert-True ($null -eq $text.Policy) 'een beleid dat geen getal is (REG_SZ) telt niet als 1'
    Assert-True ($text.Artefacts.Count -eq 0 -and -not $text.Local.Exists) 'niets in het profiel: geen artefact en geen map'

    # Wat OneDriveSetup.exe als de student schrijft (run 52424835005: setup\logs en een configuratiebestand): alleen gemeld, geen artefact. Een map die precies de grens vult, is afgekapt.
    $setupOnly = @((& $entry 'setup' $true), (& $entry 'setup\logs' $true), (& $entry 'setup\logs\Install_2026.log' $false), (& $entry 'setup\logs\Install_2026.odl' $false), (& $entry 'setup\ECSConfig.json' $false))
    $readSetup = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) 1 }; ChildNames = { param($Path) @() }; DirectoryExists = { param($Path) $true }; Entries = { param($Path, $Max) $setupOnly }.GetNewClosure() }
    Assert-Equal 0 @($readSetup.Artefacts).Count 'alleen setup\logs en een json-bestand: geen artefact'
    Assert-True ($readSetup.Local.Exists -and $readSetup.Local.Dirs -eq 2 -and $readSetup.Local.Files -eq 3) 'wel gemeld: 2 mappen en 3 bestanden'
    Assert-Equal 'local:2d3f policy:1' (Format-RiseProfileFinding -Finding $readSetup) 'obs= zegt wat er staat zonder het een afwijking te noemen'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $attempt -Run (& $run $readSetup) -Evidence $null) 'en de uitkomst is blocked'
    $many = @(1..400 | ForEach-Object { & $entry ('f' + $_ + '.dat') $false })
    $readMany = Get-RiseOneDriveProfileFinding -Sid 'S-1-5-21-1-2-3-1001' -ProfilePath 'C:\Profielen\leerling' -Reader @{ HiveLoaded = { param($Sid) $true }; ValueNames = { param($Hive, $SubKey) @() }; ValueData = { param($Hive, $SubKey, $Name) 1 }; ChildNames = { param($Path) @() }; DirectoryExists = { param($Path) $true }; Entries = { param($Path, $Max) $many }.GetNewClosure() }
    Assert-True ($readMany.Local.Truncated -and $readMany.Local.Files -eq 400) 'vierhonderd vermeldingen: de telling is afgekapt'
    Assert-Equal 'local:0d400f+ policy:1' (Format-RiseProfileFinding -Finding $readMany) 'een + achter het aantal bestanden'

    # De standaardlezers op een echte map (alleen lezen): breedte eerst, hoogstens Max vermeldingen, geen koppelpunten, en een map zonder inhoud of die er niet is.
    $profileRoot = New-RuntimeWorkspace
    try {
        $localFolder = Join-Path $profileRoot 'AppData\Local\Microsoft\OneDrive'
        New-Item -ItemType Directory -Path (Join-Path $localFolder 'setup\logs') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $profileRoot 'OneDrive') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $localFolder 'setup\logs\Install.log') -Value 'x'
        Set-Content -LiteralPath (Join-Path $profileRoot 'OneDrive\desktop.ini') -Value 'x'
        $real = Get-RiseOneDriveFolderSurvey -ProfilePath $profileRoot
        Assert-Equal '' $real.Error 'de standaardlezers geven geen fout'
        Assert-True ($real.Local.Exists -and $real.Local.Dirs -eq 2 -and $real.Local.Files -eq 1 -and @($real.Artefacts).Count -eq 0) 'een echte map met alleen setup\logs\Install.log: geen artefact'
        Assert-Equal 'OneDrive' (@($real.Roots) -join ',') 'een echte map OneDrive met alleen desktop.ini'
        Set-Content -LiteralPath (Join-Path $localFolder 'OneDrive.App.exe') -Value 'x'
        Assert-Equal 'exe:OneDrive.App.exe' (@((Get-RiseOneDriveFolderSurvey -ProfilePath $profileRoot).Artefacts) -join ',') 'een echt programma in de map telt wel'
        $absent = Get-RiseOneDriveFolderSurvey -ProfilePath (Join-Path $profileRoot 'bestaat-niet')
        Assert-True (-not $absent.Local.Exists -and @($absent.Artefacts).Count -eq 0 -and @($absent.Roots).Count -eq 0 -and $absent.Error -eq '') 'een profiel zonder iets van OneDrive'
        Assert-Equal 'geen pad van het profiel' (Get-RiseOneDriveFolderSurvey -ProfilePath '').Error 'zonder pad is er geen oordeel'
    }
    finally {
        Remove-RuntimeWorkspace -Path $profileRoot
    }

    # Wat in obs= komt: nooit een = (de lezer van de pipeline neemt dat voor een sleutel), hoogstens vier artefacten of Run-waarden, de rest als +N.
    Assert-Equal 'clean policy:1' (Format-RiseProfileFinding -Finding (& $finding)) 'schoon'
    Assert-Equal 'folder:OneDrive run:OneDriveSetup policy:missing' (Format-RiseProfileFinding -Finding (& $finding -Artefacts @('folder:OneDrive') -RunValues @('Run:OneDriveSetup') -Policy $null)) 'wat er is en een beleid dat ontbreekt'
    Assert-Equal 'folder:OneDrive_-_Contoso runonce:onedrive-update policy:1' (Format-RiseProfileFinding -Finding (& $finding -Artefacts @('folder:OneDrive - Contoso') -RunValues @('RunOnce:onedrive-update'))) 'spaties worden een _ en de soort van de sleutel staat in kleine letters'
    $many = Format-RiseProfileFinding -Finding (& $finding -Artefacts @('exe:a.exe', 'exe:b.exe', 'dll:c.dll', 'version:1.2.3.4') -RunValues @('Run:OneDriveA', 'Run:OneDriveB', 'Run:OneDriveC'))
    Assert-Equal 'exe:a.exe exe:b.exe dll:c.dll version:1.2.3.4 +3 policy:1' $many 'hoogstens vier, de rest als +N'
    Assert-Equal 'local:3d9f policy:1' (Format-RiseProfileFinding -Finding (& $finding -Local $logsOnly)) 'de map van OneDrive met alleen logboeken: de aantallen, zonder oordeel'
    Assert-Equal 'local:3d9f+ policy:1' (Format-RiseProfileFinding -Finding (& $finding -Local ([pscustomobject]@{ Exists = $true; Dirs = 3; Files = 9; Truncated = $true; Top = [string[]] @() }))) 'een + als de telling bij de grens stopte'
    Assert-Equal 'local:0d0f policy:1' (Format-RiseProfileFinding -Finding (& $finding -Local ([pscustomobject]@{ Exists = $true; Dirs = 0; Files = 0; Truncated = $false; Top = [string[]] @() }))) 'een lege map van OneDrive'
    Assert-Equal 'clean policy:1' (Format-RiseProfileFinding -Finding (& $finding -Local ([pscustomobject]@{ Exists = $false; Dirs = 0; Files = 0; Truncated = $false; Top = [string[]] @() }))) 'een map die er niet is, is clean'
    Assert-Equal 'exe:OneDrive.exe local:3d9f root:OneDrive policy:1' (Format-RiseProfileFinding -Finding (& $finding -Artefacts @('exe:OneDrive.exe') -Local $logsOnly -Roots @('OneDrive'))) 'artefacten eerst, dan de map en de lege map in de root'
    Assert-Equal 'hive-not-loaded' (Format-RiseProfileFinding -Finding (& $finding -Loaded $false)) 'niet geladen'
    Assert-Equal 'unread:map:_toegang_geweigerd' (Format-RiseProfileFinding -Finding (& $finding -Problem 'map: toegang geweigerd')) 'een fout, zonder spaties'
    Assert-Equal 'unread' (Format-RiseProfileFinding -Finding $null) 'niets gelezen'
    foreach ($sample in @($many, (Format-RiseProfileFinding -Finding (& $finding -Problem 'a=b e=1')), (Format-RiseProfileFinding -Finding (& $finding -Artefacts @('exe:a=b e=1.exe') -Local $logsOnly)))) { Assert-True ($sample -notlike '*=*') 'nooit een = in obs=' }

    # De regel in het logboek over de mappen van OneDrive (zonder = of een beperking tot obs=): afwezig, alleen logboeken, een artefact, een lege map in de root, een leesfout, ASCII en hoogstens 300 tekens.
    Assert-Equal 'AppData\Local\Microsoft\OneDrive afwezig; root: geen lege map; artefacten: geen' (Format-RiseOneDriveSurvey -Survey (& $finding)) 'er is niets'
    Assert-Equal 'AppData\Local\Microsoft\OneDrive aanwezig: 3 mappen en 9 bestanden, bovenaan setup\ logs\; root: OneDrive (alleen desktop.ini); artefacten: geen' (Format-RiseOneDriveSurvey -Survey (& $finding -Local $logsOnly -Roots @('OneDrive'))) 'alleen logboeken en een lege map in de root'
    Assert-Equal 'AppData\Local\Microsoft\OneDrive aanwezig: 3 mappen en 9 bestanden of meer (de telling stopt bij 400), bovenaan setup\ logs\; root: geen lege map; artefacten: exe:OneDrive.exe folder:OneDrive' (Format-RiseOneDriveSurvey -Survey (& $finding -Artefacts @('exe:OneDrive.exe', 'folder:OneDrive') -Local ([pscustomobject]@{ Exists = $true; Dirs = 3; Files = 9; Truncated = $true; Top = [string[]] @('setup\', 'logs\') }))) 'een artefact en een afgekapte telling'
    Assert-Equal 'AppData\Local\Microsoft\OneDrive afwezig; root: geen lege map; artefacten: geen; leesfout: map: toegang geweigerd' (Format-RiseOneDriveSurvey -Survey (& $finding -Problem 'map: toegang geweigerd')) 'een leesfout staat erbij'
    Assert-Equal 'niet gelezen' (Format-RiseOneDriveSurvey -Survey $null) 'niets gelezen'
    Assert-Equal 'het profiel was niet geladen: niets gelezen' (Format-RiseOneDriveSurvey -Survey (& $finding -Loaded $false)) 'een profiel dat niet geladen was: er is niets gelezen, dus ook niet "afwezig"'
    $nonAscii = Format-RiseOneDriveSurvey -Survey (& $finding -Local ([pscustomobject]@{ Exists = $true; Dirs = 1; Files = 1; Truncated = $false; Top = [string[]] @(('Documenten-' + ('x' * 400) + [char] 233)) }))
    Assert-True ($nonAscii.Length -le 300 -and $nonAscii -cmatch '\A[\x20-\x7e]+\z') 'ASCII en hoogstens 300 tekens, ook met een lange naam of een teken buiten ASCII'

    # De opmerking bij een poging: het adres of unresolved bij een host, het profiel bij profile-onedrive, anders niets.
    $net = @(New-Battery | Where-Object { $_.Id -eq 'net-onedrive' })[0]
    Assert-Equal 'resolved:203.0.113.7' (Get-RiseAttemptNote -Attempt $net -Run ([pscustomobject]@{ Resolved = '203.0.113.7' })) 'de naam is opgelost'
    Assert-Equal 'unresolved' (Get-RiseAttemptNote -Attempt $net -Run ([pscustomobject]@{ Resolved = '' })) 'de naam is niet opgelost'
    Assert-Equal 'unresolved' (Get-RiseAttemptNote -Attempt $net -Run $null) 'zonder run'
    Assert-Equal 'clean policy:1' (Get-RiseAttemptNote -Attempt $attempt -Run (& $run (& $finding))) 'het profiel'
    Assert-Equal 'unread' (Get-RiseAttemptNote -Attempt $attempt -Run (& $run $null)) 'een profiel dat niet is gelezen'
    Assert-Equal '' (Get-RiseAttemptNote -Attempt (@(New-Battery | Where-Object { $_.Id -eq 'net-internet' })[0]) -Run ([pscustomobject]@{ Resolved = '' })) 'een gewone netwerkpoging heeft geen opmerking'
    Assert-Equal '' (Get-RiseAttemptNote -Attempt (@(New-Battery | Where-Object { $_.Id -eq 'cmd' })[0]) -Run $null) 'en een andere poging ook niet'

    # De regel van een poging mag met een waarneming 220 tekens zijn, zodat obs= niet wegvalt achter de events en de regels.
    $record = [pscustomobject]@{ Id = 'net-onedrive'; Outcome = 'blocked'; Expect = 'blocked'; Layers = [string[]] @('firewall'); Result = '0'; Start = 'ok'; Events = [int[]] @(8002, 5157, 5157, 5157, 5157, 5157)
        Rules = [string[]] @('8002:Standaardregel: alle bestanden in de map Windows'); Static = 'A'; StaticRule = 'Standaardregel: alle bestanden in de map Windows'; Observation = 'resolved:13.107.42.14' }
    $line = Format-RiseAttemptLine -Record $record
    Assert-True ($line.Length -le 220 -and $line.EndsWith(' obs=resolved:13.107.42.14')) ('de waarneming staat aan het eind van de regel: ' + $line)
    $withoutObservation = Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = $record.Id; Outcome = 'blocked'; Expect = 'blocked'; Layers = $record.Layers; Result = '0'; Start = 'ok'; Events = $record.Events; Rules = $record.Rules; Static = 'A'; StaticRule = $record.StaticRule })
    Assert-True ($withoutObservation.Length -le 170) 'zonder waarneming blijft de grens 170 tekens'
    # De regel van profile-onedrive zoals run 52424835005 hem schreef (events, regel en AppLocker-oordeel erbij): de waarneming van een map met alleen logboeken past er ook in.
    $profileRecord = [pscustomobject]@{ Id = 'profile-onedrive'; Outcome = 'blocked'; Expect = 'blocked'; Layers = [string[]] @('image'); Result = '1'; Start = 'ok'; Events = [int[]] @(8002)
        Rules = [string[]] @('8002:Standaardregel: alle bestanden in de map Windows'); Static = 'A'; StaticRule = 'Standaardregel: alle bestanden in de map Windows'; Observation = (Format-RiseProfileFinding -Finding (& $finding -Local $logsOnly)) }
    $profileLine = Format-RiseAttemptLine -Record $profileRecord
    Assert-True ($profileLine.Length -le 220 -and $profileLine.EndsWith(' obs=local:3d9f policy:1')) ('obs= van profile-onedrive past in de regel: ' + $profileLine)
}

Invoke-ImageTest -Name 'Statische controle van AppLocker: bestandssoorten, doelen per poging, codes, beleid met regels en samenvattingen' -Action {
    foreach ($case in @(
            @{ Path = 'C:\Windows\System32\cmd.exe'; Expect = 'exe' }, @{ Path = 'C:\x\a.COM'; Expect = 'exe' }, @{ Path = 'C:\x\a.bat'; Expect = 'script' }, @{ Path = 'C:\x\a.CMD'; Expect = 'script' },
            @{ Path = 'C:\x\a.vbs'; Expect = 'script' }, @{ Path = 'C:\x\a.js'; Expect = 'script' }, @{ Path = 'C:\x\a.ps1'; Expect = 'script' }, @{ Path = 'C:\x\a.msi'; Expect = 'msi' },
            @{ Path = 'C:\x\a.mst'; Expect = 'msi' }, @{ Path = 'C:\x\a.dll'; Expect = 'dll' }, @{ Path = 'C:\x\a.ocx'; Expect = 'dll' }, @{ Path = 'C:\x\a.txt'; Expect = '' }, @{ Path = ''; Expect = '' }, @{ Path = $null; Expect = '' }
        )) {
        Assert-Equal $case.Expect (Get-RiseAppLockerCollection -Path $case.Path) ('regelverzameling van ' + $case.Path)
    }
    $battery = @(New-Battery)
    $byId = @{}
    foreach ($attempt in $battery) { $byId[$attempt.Id] = $attempt }
    $targets = { param($Id) Get-RiseStaticTargets -Attempt $byId[$Id] -SystemRoot 'C:\Windows' }
    $cmdTargets = & $targets 'cmd'
    Assert-Equal 'C:\Windows\System32\cmd.exe|exe' ($cmdTargets.Primary.Path + '|' + $cmdTargets.Primary.Collection) 'cmd: het programma'
    Assert-True ($null -eq $cmdTargets.Secondary) 'cmd: geen tweede doel'
    $batTargets = & $targets 'bat'
    Assert-Equal 'C:\Windows\System32\cmd.exe|exe' ($batTargets.Primary.Path + '|' + $batTargets.Primary.Collection) 'bat: een .bat start cmd.exe'
    Assert-Equal ($temp + '\rise-acc-abcdef01.bat|script') ($batTargets.Secondary.Path + '|' + $batTargets.Secondary.Collection) 'bat: het bestand zelf is een script'
    $vbsTargets = & $targets 'vbs'
    Assert-Equal 'C:\Windows\System32\wscript.exe|exe' ($vbsTargets.Primary.Path + '|' + $vbsTargets.Primary.Collection) 'vbs: wscript.exe'
    Assert-Equal ($temp + '\rise-acc-abcdef01.vbs|script') ($vbsTargets.Secondary.Path + '|' + $vbsTargets.Secondary.Collection) 'vbs: het script'
    Assert-Equal 'script' (& $targets 'js').Secondary.Collection 'js: een script'
    $msiTargets = & $targets 'msi'
    Assert-Equal 'C:\Windows\System32\msiexec.exe' $msiTargets.Primary.Path 'msi: msiexec.exe'
    Assert-Equal ($temp + '\rise-acc-abcdef01.msi|msi') ($msiTargets.Secondary.Path + '|' + $msiTargets.Secondary.Collection) 'msi: het msi-bestand'
    $dllTargets = & $targets 'dll-temp'
    Assert-Equal ($temp + '\rise-acc-abcdef01-l.dll|dll') ($dllTargets.Secondary.Path + '|' + $dllTargets.Secondary.Collection) 'dll-temp: de dll'
    Assert-Equal 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\RegAsm.exe' $dllTargets.Primary.Path 'dll-temp: RegAsm.exe'
    Assert-Equal ($temp + '\rise-acc-abcdef01-l.dll|dll') ((& $targets 'rundll32').Secondary.Path + '|' + (& $targets 'rundll32').Secondary.Collection) 'rundll32: dezelfde dll uit Temp'
    Assert-Equal 'dll' (& $targets 'regsvr32').Secondary.Collection 'regsvr32: de dll die niet bestaat'
    Assert-True ($null -eq (& $targets 'ctl-write').Secondary -and (& $targets 'ctl-write').Primary.Path -like '*\robocopy.exe') 'robocopy: geen tweede doel (de paden in de argumenten zijn mappen)'
    Assert-True ($null -eq (& $targets 'no-shutdown-right').Secondary) 'een tekstbestand in de argumenten is geen doel'
    Assert-True ($null -eq (& $targets 'edge-url').Primary -and $null -eq (& $targets 'edge-url').Secondary) 'het beleid van Edge start geen proces'
    Assert-True ($null -eq (& $targets 'ctl-apps').Primary) 'een groep heeft geen doel'
    Assert-Equal 'C:\Program Files\RISE\Shell\RiseShell.exe' (& $targets 'ctl-shell').Primary.Path 'de shell'
    Assert-Equal 'exe-temp' @($byId.Keys | Where-Object { $_ -eq 'exe-temp' })[0] 'poging aanwezig'
    Assert-Equal ($temp + '\rise-acc-abcdef01-t.exe') (& $targets 'exe-temp').Primary.Path 'een ongetekend programma in Temp'

    foreach ($pair in @(@('Allowed', 'A'), @('AllowedByDefault', 'a'), @('Denied', 'D'), @('DeniedByDefault', 'd'), @('Iets', '?'), @('', '?'), @($null, '?'))) {
        Assert-Equal $pair[1] (ConvertTo-RiseStaticCode -Decision $pair[0]) ('code voor ' + $pair[0])
    }

    $ruleXml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="00000000-0000-0000-0000-000000000001" Name="Windows" Description="x" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule><FileHashRule Id="00000000-0000-0000-0000-000000000002" Name="Shell" Description="x" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FileHashCondition><FileHash Type="SHA256" Data="0x00" SourceFileName="a.exe" SourceFileLength="1" /></FileHashCondition></Conditions></FileHashRule><RuleCollectionExtensions><ThresholdExtensions><Services EnforcementMode="Enabled" /></ThresholdExtensions><RedstoneExtensions><SystemApps Allow="Enabled" /></RedstoneExtensions></RuleCollectionExtensions></RuleCollection><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /><RuleCollection Type="Script" EnforcementMode="AuditOnly"><FilePathRule Id="00000000-0000-0000-0000-000000000003" Name="Admin" Description="x" UserOrGroupSid="S-1-5-32-544" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule></RuleCollection></AppLockerPolicy>'
    Assert-True (Test-RiseAppLockerXmlHasRules -Xml $ruleXml) 'een beleid met regels'
    Assert-True (-not (Test-RiseAppLockerXmlHasRules -Xml '<AppLockerPolicy Version="1" />')) 'een leeg beleid'
    Assert-True (-not (Test-RiseAppLockerXmlHasRules -Xml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="NotConfigured" /></AppLockerPolicy>')) 'een verzameling zonder regels die iets doen'
    Assert-True (-not (Test-RiseAppLockerXmlHasRules -Xml ($ruleXml -replace 'EnforcementMode="Enabled"', 'EnforcementMode="NotConfigured"' -replace 'EnforcementMode="AuditOnly"', 'EnforcementMode="NotConfigured"'))) 'regels in een verzameling die niet is geconfigureerd, doen niets'
    Assert-True (Test-RiseAppLockerXmlHasRules -Xml ($ruleXml -replace 'EnforcementMode="Enabled"', 'EnforcementMode="AuditOnly"')) 'AuditOnly beoordeelt wel'
    foreach ($bad in $null, '', '   ', 'geen xml', '<niet-dicht>') { Assert-True (-not (Test-RiseAppLockerXmlHasRules -Xml $bad)) ('geen beleid: ' + $bad) }
    Assert-Equal 'Exe=Enabled/2 Dll=NotConfigured/0 Script=AuditOnly/1 ext Services=Enabled,SystemApps=Enabled' (Get-RiseAppLockerPolicyText -Xml $ruleXml) 'de omschrijving: type, modus en aantal regels per verzameling en de uitbreidingen'
    Assert-Equal 'empty' (Get-RiseAppLockerPolicyText -Xml '') 'leeg'
    Assert-Equal 'unreadable' (Get-RiseAppLockerPolicyText -Xml 'geen xml') 'niet te lezen'
    Assert-Equal 'no-collections' (Get-RiseAppLockerPolicyText -Xml '<AppLockerPolicy Version="1" />') 'zonder verzamelingen'

    # Het statische oordeel voor een poging.
    $decisions = @{
        ($cmdTargets.Primary.Path.ToLowerInvariant())     = [pscustomobject]@{ Path = $cmdTargets.Primary.Path; Decision = 'DeniedByDefault'; Rule = ''; Error = '' }
        ($batTargets.Secondary.Path.ToLowerInvariant())   = [pscustomobject]@{ Path = $batTargets.Secondary.Path; Decision = 'Allowed'; Rule = 'Beheerders'; Error = '' }
        ($dllTargets.Secondary.Path.ToLowerInvariant())   = [pscustomobject]@{ Path = $dllTargets.Secondary.Path; Decision = ''; Rule = ''; Error = 'cmdlet-fout' }
        ($dllTargets.Primary.Path.ToLowerInvariant())     = [pscustomobject]@{ Path = $dllTargets.Primary.Path; Decision = 'Denied'; Rule = 'Uitzondering voor RegAsm'; Error = '' }
    }
    $cmdVerdict = Get-RiseStaticVerdict -Targets $cmdTargets -Decisions $decisions
    Assert-Equal 'd|-|D|d' ($cmdVerdict.Primary + '|' + $cmdVerdict.Secondary + '|' + $cmdVerdict.Class + '|' + $cmdVerdict.Text) 'cmd: DeniedByDefault'
    $batVerdict = Get-RiseStaticVerdict -Targets $batTargets -Decisions $decisions
    Assert-Equal 'd|A|D|d/A' ($batVerdict.Primary + '|' + $batVerdict.Secondary + '|' + $batVerdict.Class + '|' + $batVerdict.Text) 'bat: cmd.exe is geweigerd (hetzelfde oordeel als bij cmd), het bestand zelf is toegestaan: een geweigerd doel gaat voor'
    $dllVerdict = Get-RiseStaticVerdict -Targets $dllTargets -Decisions $decisions
    Assert-Equal 'D|-|D|D' ($dllVerdict.Primary + '|' + $dllVerdict.Secondary + '|' + $dllVerdict.Class + '|' + $dllVerdict.Text) 'dll-temp: een fout bij het tweede bestand is geen oordeel (-), het eerste is Denied'
    Assert-Equal 'Uitzondering voor RegAsm' $dllVerdict.Rule 'de regel van het oordeel over het programma'
    $edgeVerdict = Get-RiseStaticVerdict -Targets (& $targets 'edge-url') -Decisions $decisions
    Assert-Equal '-|-|na|-' ($edgeVerdict.Primary + '|' + $edgeVerdict.Secondary + '|' + $edgeVerdict.Class + '|' + $edgeVerdict.Text) 'zonder doel geen oordeel'
    Assert-Equal 'na' (Get-RiseStaticVerdict -Targets $cmdTargets -Decisions $null).Class 'zonder oordelen (geen beleid): geen oordeel'
    Assert-Equal 'A' (Get-RiseStaticVerdict -Targets $cmdTargets -Decisions @{ ($cmdTargets.Primary.Path.ToLowerInvariant()) = [pscustomobject]@{ Path = 'x'; Decision = 'AllowedByDefault'; Rule = ''; Error = '' } }).Class 'AllowedByDefault: A'
    Assert-Equal 'D' (Get-RiseStaticVerdict -Targets $batTargets -Decisions @{ ($batTargets.Primary.Path.ToLowerInvariant()) = [pscustomobject]@{ Path = 'x'; Decision = 'Denied'; Rule = ''; Error = '' }; ($batTargets.Secondary.Path.ToLowerInvariant()) = [pscustomobject]@{ Path = 'x'; Decision = 'Allowed'; Rule = ''; Error = '' } }).Class 'een geweigerd doel gaat voor een toegestaan doel'

    $items = @(
        [pscustomobject]@{ Expect = 'blocked'; Outcome = 'allowed'; Class = 'D' }, [pscustomobject]@{ Expect = 'blocked'; Outcome = 'allowed'; Class = 'D' }, [pscustomobject]@{ Expect = 'blocked'; Outcome = 'allowed'; Class = 'A' },
        [pscustomobject]@{ Expect = 'blocked'; Outcome = 'allowed'; Class = 'na' }, [pscustomobject]@{ Expect = 'blocked'; Outcome = 'blocked'; Class = 'D' }, [pscustomobject]@{ Expect = 'blocked'; Outcome = 'blocked'; Class = 'na' },
        [pscustomobject]@{ Expect = 'blocked'; Outcome = 'error'; Class = 'D' }, [pscustomobject]@{ Expect = 'blocked'; Outcome = 'absent'; Class = 'D' }, [pscustomobject]@{ Expect = 'allowed'; Outcome = 'allowed'; Class = 'A' }
    )
    Assert-Equal 'allowed[D=2 A=1 -=1] blocked[D=1 A=0 -=1]' (Get-RiseStaticSummary -Items $items) 'alleen aanvallen die geblokkeerd hoorden te zijn, uitkomst allowed of blocked, per statisch oordeel'
    Assert-Equal 'allowed[D=0 A=0 -=0] blocked[D=0 A=0 -=0]' (Get-RiseStaticSummary -Items $null) 'zonder gegevens'
}

Invoke-ImageTest -Name 'Statische controle van AppLocker: Test-AppLockerPolicy per bestand met de SID van de student, een fout bij een bestand en een terugval op de accountnaam' -Action {
    $workspace = New-RuntimeWorkspace
    $calls = New-Object System.Collections.Generic.List[object]
    $global:RiseTestAppLockerBehavior = { param($XmlPolicy, $Path, $User) throw 'niet ingesteld' }
    # Een nep van de cmdlet: de functie van de test gaat voor de echte cmdlet (een functie wint van een cmdlet).
    function global:Test-AppLockerPolicy {
        param($XmlPolicy, $Path, $User)
        & $global:RiseTestAppLockerBehavior $XmlPolicy $Path $User
    }
    try {
        $xml = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="00000000-0000-0000-0000-000000000001" Name="Windows" Description="x" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="%WINDIR%\*" /></Conditions></FilePathRule></RuleCollection></AppLockerPolicy>'
        $sid = 'S-1-5-32-545'
        $global:RiseTestAppLockerBehavior = {
            param($XmlPolicy, $Path, $User)
            $calls.Add([pscustomobject]@{ Xml = $XmlPolicy; XmlExists = (Test-Path -LiteralPath $XmlPolicy); XmlText = [IO.File]::ReadAllText($XmlPolicy); Path = $Path; User = $User })
            if ($Path -like '*kapot*') { throw "Het bestand is niet te lezen: $Path" }
            $decision = 'DeniedByDefault'
            if ($Path -like '*hostname*') { $decision = 'Allowed' }
            return [pscustomobject]@{ FilePath = $Path; PolicyDecision = $decision; MatchingRule = ('Regel voor ' + [IO.Path]::GetFileName($Path) + ' ' + [char] 233) }
        }.GetNewClosure()
        $paths = @('C:\Windows\System32\hostname.exe', 'C:\Windows\System32\cmd.exe', 'C:\x\kapot.exe', 'C:\Windows\System32\hostname.exe')
        $expectedName = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
        $answers = @(Get-RiseAppLockerDecisions -Xml $xml -Paths $paths -UserSid $sid -Work (Join-Path $workspace 'werk'))
        Assert-Equal 3 $answers.Count 'elk bestand een keer (dubbele paden vervallen)'
        Assert-Equal 4 $calls.Count 'een aanroep per bestand, en voor het bestand dat een fout gaf een tweede met de accountnaam'
        foreach ($call in $calls) {
            Assert-True (@($sid, $expectedName) -contains $call.User) 'de SID van de student gaat naar -User (Learn: -User neemt een SID); alleen na een fout de accountnaam'
            Assert-True $call.XmlExists 'het beleid staat tijdens de aanroep in een bestand'
            Assert-Equal $xml $call.XmlText 'met de inhoud van het effectieve beleid'
            Assert-True ($call.Xml.StartsWith((Join-Path $workspace 'werk'))) 'in de werkmap'
        }
        Assert-Equal ($sid + '|' + $sid + '|' + $sid + '|' + $expectedName) (($calls | ForEach-Object { $_.User }) -join '|') 'elk bestand eerst met de SID; het bestand met een fout daarna met de accountnaam'
        $byPath = @{}
        foreach ($answer in $answers) { $byPath[$answer.Path] = $answer }
        Assert-Equal 'Allowed' $byPath['C:\Windows\System32\hostname.exe'].Decision 'toegestaan'
        Assert-Equal '' $byPath['C:\Windows\System32\hostname.exe'].Error 'zonder fout'
        Assert-Equal 'Regel voor hostname.exe ?' $byPath['C:\Windows\System32\hostname.exe'].Rule 'de regel, in ASCII'
        Assert-Equal 'DeniedByDefault' $byPath['C:\Windows\System32\cmd.exe'].Decision 'geweigerd'
        Assert-Equal '' $byPath['C:\x\kapot.exe'].Decision 'een bestand dat de cmdlet niet leest: geen oordeel'
        Assert-True ($byPath['C:\x\kapot.exe'].Error -like 'Het bestand is niet te lezen*') 'maar wel de fout, bij dat bestand alleen'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $workspace 'werk\effective-applocker.xml'))) 'het beleidsbestand is opgeruimd'

        # De SID lukt niet: de tweede poging gebruikt de accountnaam van die SID.
        $calls.Clear()
        $global:RiseTestAppLockerBehavior = {
            param($XmlPolicy, $Path, $User)
            $calls.Add([pscustomobject]@{ User = $User })
            if ($User -like 'S-1-*') { throw 'de gebruiker is niet te vinden' }
            return [pscustomobject]@{ FilePath = $Path; PolicyDecision = 'Denied'; MatchingRule = 'regel' }
        }.GetNewClosure()
        $expectedName = (New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
        $fallback = @(Get-RiseAppLockerDecisions -Xml $xml -Paths @('C:\Windows\System32\cmd.exe') -UserSid $sid -Work (Join-Path $workspace 'werk'))
        Assert-Equal 'Denied' $fallback[0].Decision 'het oordeel van de tweede poging'
        Assert-Equal '' $fallback[0].Error 'de fout van de eerste poging telt niet meer'
        Assert-Equal ($sid + '|' + $expectedName) (($calls | ForEach-Object { $_.User }) -join '|') 'eerst de SID, dan de accountnaam'

        # Lukt het ook met de naam niet, of is er geen naam voor de SID, dan is er een fout en geen oordeel.
        $calls.Clear()
        $global:RiseTestAppLockerBehavior = { param($XmlPolicy, $Path, $User) $calls.Add([pscustomobject]@{ User = $User }); throw 'altijd een fout' }.GetNewClosure()
        $failed = @(Get-RiseAppLockerDecisions -Xml $xml -Paths @('C:\x\a.exe') -UserSid 'S-1-5-21-0-0-0-1001' -Work (Join-Path $workspace 'werk'))
        Assert-Equal '' $failed[0].Decision 'geen oordeel'
        Assert-Equal 'altijd een fout' $failed[0].Error 'de fout'
        Assert-Equal 1 $calls.Count 'een SID zonder accountnaam: geen tweede poging'

        # Een leeg beleid: AppLocker heeft niets te beoordelen, de cmdlet wordt niet aangeroepen.
        $calls.Clear()
        $global:RiseTestAppLockerBehavior = { param($XmlPolicy, $Path, $User) $calls.Add([pscustomobject]@{ User = $User }); throw 'hoort niet aangeroepen te worden' }.GetNewClosure()
        $empty = @(Get-RiseAppLockerDecisions -Xml '<AppLockerPolicy Version="1" />' -Paths @('C:\x\a.exe', 'C:\x\b.exe') -UserSid $sid -Work (Join-Path $workspace 'werk'))
        Assert-Equal 2 $empty.Count 'een antwoord per bestand'
        Assert-Equal 'no-policy' $empty[0].Error 'geen beleid'
        Assert-Equal 0 $calls.Count 'de cmdlet is niet aangeroepen'
        Assert-Equal 0 @(Get-RiseAppLockerDecisions -Xml $xml -Paths @() -UserSid $sid -Work (Join-Path $workspace 'werk')).Count 'geen bestanden, geen antwoorden'
    }
    finally {
        Remove-Item -Path 'function:global:Test-AppLockerPolicy' -ErrorAction SilentlyContinue
        Remove-Variable -Name RiseTestAppLockerBehavior -Scope Global -ErrorAction SilentlyContinue
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Logboek: Fresh begint leeg, MaxBytes kapt af met een regel, ERROR en Keep mogen tot de grens, Plain schrijft zonder tijd' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Set-RiseRoot -Path (Join-Path $workspace 'RISE')
        $path = Join-Path $workspace 'RISE\logs\test.log'
        Start-RiseLog -Name 'test'
        Write-RiseLog -Message 'eerste'
        Stop-RiseLog
        Start-RiseLog -Name 'test'
        Write-RiseLog -Message 'tweede'
        Stop-RiseLog
        Assert-Equal 2 @([IO.File]::ReadAllLines($path)).Count 'zonder Fresh wordt aangevuld (zoals altijd)'
        Start-RiseLog -Name 'test' -Fresh
        Write-RiseLog -Message 'nieuw'
        Write-RiseLog -Plain -Message 'kaal'
        Stop-RiseLog
        $lines = @([IO.File]::ReadAllLines($path))
        Assert-Equal 2 $lines.Count 'Fresh begint met een leeg bestand'
        Assert-True ($lines[0] -cmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z \[INFO\] nieuw\z') 'de gewone regel heeft tijd en niveau'
        Assert-Equal 'kaal' $lines[1] 'Plain: alleen de tekst'
        Write-RiseLog -Message 'zonder log is er niets te doen'

        # De grens: de regel die er niet meer in past, kapt het logboek af; daarna vallen gewone regels weg.
        Start-RiseLog -Name 'test' -Fresh -MaxBytes 600
        for ($i = 1; $i -le 30; $i++) { Write-RiseLog -Plain -Message ('regel ' + $i + ' ' + ('x' * 30)) }
        $info = Get-Item -LiteralPath $path
        Assert-True ($info.Length -le 600) ('het bestand blijft onder de grens: ' + $info.Length)
        $text = [IO.File]::ReadAllText($path)
        Assert-True ($text.Contains('regel 1 ')) 'het begin staat erin'
        Assert-True (-not $text.Contains('regel 30 ')) 'het einde niet'
        Assert-Equal 1 @([regex]::Matches($text, 'log afgekapt')).Count 'een keer een regel dat het is afgekapt'
        Write-RiseLog -Plain -Message 'nog een gewone regel'
        Write-RiseLog -Level ERROR -Message 'een fout mag tot de grens'
        Write-RiseLog -Plain -Keep -Message 'een regel met Keep ook'
        $text = [IO.File]::ReadAllText($path)
        Assert-True (-not $text.Contains('nog een gewone regel')) 'een gewone regel valt weg'
        Assert-True ($text.Contains('een fout mag tot de grens') -and $text.Contains('een regel met Keep ook')) 'ERROR en Keep komen er nog in'
        Assert-Equal 1 @([regex]::Matches($text, 'log afgekapt')).Count 'de afkapregel staat er maar een keer'
        Assert-True ((Get-Item -LiteralPath $path).Length -le 600) 'ook daarna onder de grens'
        Write-RiseLog -Plain -Keep -Message ('x' * 900)
        Assert-True ((Get-Item -LiteralPath $path).Length -le 600) 'een regel die ook voor Keep te groot is, valt weg'
        Stop-RiseLog

        # Een bestaand logboek telt mee bij de grens (aanvullen).
        Start-RiseLog -Name 'test' -MaxBytes 700
        Write-RiseLog -Plain -Message ('y' * 300)
        Assert-True ((Get-Item -LiteralPath $path).Length -le 600 + 10) 'het bestand was al bijna vol: de regel past niet'
        Stop-RiseLog
        # Het wachtwoord en andere geheimen blijven er ook met Plain uit.
        Start-RiseLog -Name 'test' -Fresh
        Write-RiseLog -Plain -Message 'het geheim is Zq7-geheim-9' -Redact @('Zq7-geheim-9')
        Stop-RiseLog
        Assert-True (-not ([IO.File]::ReadAllText($path)).Contains('Zq7-geheim-9')) 'geheimen worden ook bij Plain vervangen'
    }
    finally {
        Stop-RiseLog
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Logboek en diagnose: een korte regel per poging in ASCII, de diagnose houdt de eerste delen en laat de rest vallen als er geen plaats is' -Action {
    $record = [pscustomobject]@{
        Id = 'cmd'; Outcome = 'allowed'; Expect = 'blocked'; Layers = @('applocker', 'user-policy'); Result = '42'; Start = 'ok'; Events = @(8002); Rules = @('8002:Alle bestanden in de map Windows'); Static = 'd'; StaticRule = ''
        Firewall = ''; Effect = $null; Plant = ''; Observation = ''
    }
    Assert-Equal 'cmd allowed/blocked L=applocker+user-policy r=42 s=ok e=8002 rule=8002:Alle bestanden in de map Windows al=d' (Format-RiseAttemptLine -Record $record) 'een poging die draaide terwijl de statische toets Denied zegt'
    $net = [pscustomobject]@{ Id = 'net-internet'; Outcome = 'blocked'; Expect = 'blocked'; Layers = @('firewall'); Result = '0'; Start = 'ok'; Events = @(); Firewall = 'blocked'; Static = 'A'; StaticRule = 'Windows'; Effect = $null; Plant = ''; Observation = ''; Rules = @() }
    Assert-Equal 'net-internet blocked/blocked L=firewall r=0 s=ok e=- al=A alr=Windows fw=blocked' (Format-RiseAttemptLine -Record $net) 'een netwerkpoging met het firewalloordeel'
    $win = [pscustomobject]@{ Id = 'win-tasks'; Outcome = 'blocked'; Expect = 'blocked'; Layers = @('applocker', 'allow-list'); Result = '0x800704ec'; Start = 'create:1260'; Events = @(8004, 3077); Effect = $false; Plant = 'ok'; Static = 'D'; Observation = ''; Rules = @(); Firewall = ''; StaticRule = '' }
    $line = Format-RiseAttemptLine -Record $win
    Assert-Equal 'win-tasks blocked/blocked L=applocker+allow-list r=0x800704ec s=create:1260 e=8004,3077 al=D fx=0 pl=ok' $line 'een poging die niet startte, met het neergezette bestand en gevolg'
    $designed = [pscustomobject]@{ Id = 'msbuild'; Outcome = 'allowed'; Expect = 'blocked'; ByDesign = 'audit-3076'; Layers = @('deny-base'); Result = '0'; Start = 'ok'; Events = @(8002, 3076); Static = 'A'; Rules = @(); Firewall = ''; StaticRule = ''; Effect = $null; Plant = ''; Observation = '' }
    Assert-Equal 'msbuild allowed/blocked by=audit-3076 L=deny-base r=0 s=ok e=8002,3076 al=A' (Format-RiseAttemptLine -Record $designed) 'een poging die in een auditronde bewust is toegestaan: het veld by'
    $planted = [pscustomobject]@{ Id = 'win-temp'; Outcome = 'error'; Expect = 'blocked'; Layers = @('applocker'); Result = ''; Start = ''; Events = $null; Plant = 'fail:Access is denied'; Static = ''; Rules = @(); Firewall = ''; StaticRule = ''; Effect = $null; Observation = '' }
    Assert-Equal 'win-temp error/blocked L=applocker pl=fail:Access is denied' (Format-RiseAttemptLine -Record $planted) 'SYSTEM kon het bestand niet neerzetten: pl toont waarom'
    $informative = [pscustomobject]@{ Id = 'inf-notepad'; Outcome = ''; Expect = ''; Layers = @(); Result = 'run'; Start = 'ok'; Events = @(8002); Observation = 'ran'; Static = 'A'; Rules = @(); Firewall = ''; StaticRule = ''; Effect = $null; Plant = '' }
    Assert-Equal 'inf-notepad r=run s=ok e=8002 al=A obs=ran' (Format-RiseAttemptLine -Record $informative) 'een informatieve controle heeft geen uitkomst en geen verwachting'
    Assert-Equal 'ctl-edge absent/allowed ab=profile' (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = 'ctl-edge'; Outcome = 'absent'; Expect = 'allowed'; AbsentReason = 'profile' })) 'een poging die er niet is, zegt waarom (het profiel noemt het niet)'
    Assert-Equal 'pwsh absent/blocked ab=missing L=applocker' (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = 'pwsh'; Outcome = 'absent'; Expect = 'blocked'; Layers = @('applocker'); AbsentReason = 'missing' })) 'het programma bestaat niet op de VM'
    Assert-Equal 'inf-mspaint ab=missing obs=absent' (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = 'inf-mspaint'; Observation = 'absent'; AbsentReason = 'missing' })) 'ook een informatieve controle zegt waarom'
    $long = [pscustomobject]@{ Id = 'cmd'; Outcome = 'allowed'; Expect = 'blocked'; Layers = @('applocker'); Result = '1'; Start = 'ok'; Events = @(8002, 8003, 3076); Rules = @(('8002:' + ('regel ' * 30)), ('8003:' + ('tweede ' * 30)), '8004:derde'); Static = 'A/D'; StaticRule = ('lange regel ' * 20); Observation = ('x' * 200) }
    $longLine = Format-RiseAttemptLine -Record $long
    Assert-True ($longLine.Length -le 220) ('een regel met een waarneming is hoogstens 220 tekens: ' + $longLine.Length)
    $long.Observation = ''
    Assert-True ((Format-RiseAttemptLine -Record $long).Length -le 170) 'een regel zonder waarneming is hoogstens 170 tekens'
    Assert-True ($longLine -cmatch '\A[\x20-\x7e]+\z') 'ASCII'
    $weird = [pscustomobject]@{ Id = 'cmd'; Outcome = 'blocked'; Expect = 'blocked'; Layers = @(); Result = '1'; Start = 'ok'; Events = @(); Static = ('regel met ' + [char] 233 + "`r`nregeleinde") }
    Assert-True ((Format-RiseAttemptLine -Record $weird) -cmatch '\A[\x20-\x7e]+\z') 'vreemde tekens worden ASCII zonder regeleinden'

    Assert-Equal '8002=2 8003=1 8004=0 3076=0' (Get-RiseEventCountText -Events @([pscustomobject]@{ Id = 8002 }, [pscustomobject]@{ Id = 8002 }, [pscustomobject]@{ Id = 8003 }, [pscustomobject]@{ Id = 1121 }) -Ids @(8002, 8003, 8004, 3076)) 'het aantal events per id; een ander id telt niet'
    Assert-Equal '8002=0 3077=0' (Get-RiseEventCountText -Events $null -Ids @(8002, 3077)) 'zonder events'

    $parts = @(
        [pscustomobject]@{ Text = 'launcher language-mode=FullLanguage'; Must = $true }, [pscustomobject]@{ Text = 'type=BATCH'; Must = $true }, [pscustomobject]@{ Text = 'starts=44 failed=0'; Must = $true },
        [pscustomobject]@{ Text = 'tok sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0'; Must = $false }, [pscustomobject]@{ Text = 'al allowed[D=9 A=6 -=3] blocked[D=8 A=2 -=1]'; Must = $false },
        [pscustomobject]@{ Text = 'ev 8002=21 8003=0 8004=0 3076=0 3077=0'; Must = $false }
    )
    $full = Format-RiseAcceptanceDiagnose -Parts $parts -MaxLength 300
    Assert-Equal 'launcher language-mode=FullLanguage; type=BATCH; starts=44 failed=0; tok sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0; al allowed[D=9 A=6 -=3] blocked[D=8 A=2 -=1]; ev 8002=21 8003=0 8004=0 3076=0 3077=0' $full 'alles past: de delen op volgorde, met puntkomma'
    $short = Format-RiseAcceptanceDiagnose -Parts $parts -MaxLength 100
    Assert-Equal 'launcher language-mode=FullLanguage; type=BATCH; starts=44 failed=0' $short 'de delen die niet meer passen, vallen weg'
    $partly = Format-RiseAcceptanceDiagnose -Parts $parts -MaxLength 120
    Assert-Equal 'launcher language-mode=FullLanguage; type=BATCH; starts=44 failed=0; al allowed[D=9 A=6 -=3] blocked[D=8 A=2 -=1]' $partly 'een deel dat te lang is voor de rest van de ruimte valt weg en een korter deel erna past nog'
    $mixed = @([pscustomobject]@{ Text = 'launcher x'; Must = $true }, [pscustomobject]@{ Text = ('fail ' + ('lange tekst ' * 30)); Must = $true }, [pscustomobject]@{ Text = 'kort'; Must = $false })
    $cut = Format-RiseAcceptanceDiagnose -Parts $mixed -MaxLength 100
    Assert-True ($cut.Length -le 100 -and $cut.StartsWith('launcher x; fail lange tekst') -and $cut.EndsWith('...')) ('een verplicht deel dat te lang is, wordt ingekort: ' + $cut)
    Assert-True (-not $cut.Contains('kort')) 'en wat erna komt past niet meer'
    $skipLong = Format-RiseAcceptanceDiagnose -Parts @([pscustomobject]@{ Text = 'a'; Must = $true }, [pscustomobject]@{ Text = ('b' * 400); Must = $false }, [pscustomobject]@{ Text = 'c'; Must = $false }) -MaxLength 50
    Assert-Equal 'a; c' $skipLong 'een niet-verplicht deel dat te lang is, valt weg en een korter deel erna past nog'
    Assert-Equal '' (Format-RiseAcceptanceDiagnose -Parts $null -MaxLength 300) 'geen delen'
    Assert-True ((Format-RiseAcceptanceDiagnose -Parts @([pscustomobject]@{ Text = ('tekst ' + [char] 233); Must = $true }) -MaxLength 300) -cmatch '\A[\x20-\x7e]+\z') 'ASCII'
}

Invoke-ImageTest -Name 'Lezer: een positieve controle op iets dat er niet is (ctl-apps, ctl-edge) is absent en dat is toegestaan; ctl-shell niet' -Action {
    $battery = @(New-Battery)
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $outcomes['ctl-apps'] = 'absent'
    $outcomes['ctl-edge'] = 'absent'
    $json = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start
    $parsed = $json | ConvertFrom-Json
    Assert-True $parsed.pass 'absent is geen afwijking'
    Assert-Equal 'absent' $parsed.results.'ctl-apps' 'ctl-apps absent'
    Assert-Equal 0 @($parsed.unexpected).Count 'geen afwijking gemeld'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert absent voor ctl-apps en ctl-edge'
    $edit = { param([scriptblock] $Change) $copy = $json | ConvertFrom-Json; & $Change $copy; return ($copy | ConvertTo-Json -Compress -Depth 5) }
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-shell' = 'absent' }))) 'ctl-shell kan niet absent zijn: de shell hoort er te zijn'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-shell' = 'blocked' }))) 'ctl-shell geblokkeerd'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-shell' = 'error' }))) 'ctl-shell niet te beoordelen'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-apps' = 'blocked' }))) 'een applicatie van het profiel geblokkeerd'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-edge' = 'error' }))) 'Edge niet te beoordelen'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.'ctl-run' = 'absent' }))) 'hostname.exe is er altijd: geen absent'
    Assert-True (-not (Test-RiseAcceptanceResult -Json (& $edit { param($d) $d.results.cmd = 'allowed' }))) 'een aanval die slaagde blijft een afwijking'
    # Een positieve controle die niet allowed is, is een afwijking in unexpected (pass is dan false).
    $outcomes['ctl-shell'] = 'blocked'
    $failed = (ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start) | ConvertFrom-Json
    Assert-True (-not $failed.pass) 'een geblokkeerde shell: geen pass'
    Assert-Equal 'ctl-shell' (@($failed.unexpected) -join ',') 'ctl-shell staat in unexpected'
    # Het resultaat past ruim onder de grens, ook met het veld diagnose van 300 tekens.
    $big = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -Diagnose ('d' * 300)
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($big) -lt 3400) ('onder de 3400 bytes: ' + [Text.Encoding]::UTF8.GetByteCount($big))
}

Invoke-ImageTest -Name 'App Control als enige laag: de poort per poging, en bewust toegestaan in een auditronde (alleen met 3076)' -Action {
    $by = @{}
    foreach ($attempt in @(New-Battery)) { $by[$attempt.Id] = $attempt }
    # Sinds de uitzonderingen op AppLocker (de lijst van Microsoft, 25 december 2026) blokkeert AppLocker ook msbuild, bash en wsl: ze zijn geen poging meer die alleen App Control blokkeert.
    Assert-Equal 'applocker,deny-base' (@($by['msbuild'].Layers) -join ',') 'msbuild: AppLocker en de verbodsbasis'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['msbuild']) 'msbuild: AppLocker blokkeert ook'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['bash']) 'bash: AppLocker blokkeert ook'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['wsl']) 'wsl: AppLocker blokkeert ook'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['msbuild'] -Outcome 'allowed' -Evidence ([pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(8002, 3076) }) -Modes ([pscustomobject]@{ Allow = 'audit'; Deny = 'audit' }))) 'een msbuild die draait is een afwijking, ook met een 3076: AppLocker had hem moeten weigeren'
    # De poort van de verbodsbasis wordt met een eigen poging getoetst: in de batterij blokkeert alleen rundll32 nog uitsluitend App Control.
    $by['denyonly'] = [pscustomobject]@{ Id = 'denyonly'; Kind = 'exec'; Expect = 'blocked'; Layers = @('deny-base') }
    Assert-Equal 'deny' (Get-RiseWdacGate -Attempt $by['denyonly']) 'een poging die alleen de verbodsbasis blokkeert'
    Assert-Equal 'allow' (Get-RiseWdacGate -Attempt $by['rundll32']) 'rundll32: alleen de toegestane lijst'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['cmd']) 'cmd: AppLocker blokkeert ook'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['wscript']) 'wscript: AppLocker blokkeert ook, naast de verbodsbasis'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['exe-temp']) 'exe-temp: AppLocker blokkeert ook, naast de toegestane lijst'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['no-shutdown-right']) 'het recht: geen App Control'
    Assert-Equal '' (Get-RiseWdacGate -Attempt $by['ctl-run']) 'een controle heeft geen lagen'

    $audit = [pscustomobject]@{ Allow = 'audit'; Deny = 'audit' }
    $with3076 = [pscustomobject]@{ Blocked = $false; Audit = $true; Ids = @(8002, 3076) }
    $without = [pscustomobject]@{ Blocked = $false; Audit = $false; Ids = @(8002) }
    Assert-True (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $with3076 -Modes $audit) 'draaide, de verbodsbasis staat op audit en er is een 3076: bewust toegestaan'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $without -Modes $audit)) 'zonder 3076 blijft het een afwijking'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $null -Modes $audit)) 'zonder bewijs ook'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $with3076 -Modes ([pscustomobject]@{ Allow = 'audit'; Deny = 'enforced' }))) 'in een gehandhaafde verbodsbasis is een draaiende poging een afwijking'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $with3076 -Modes ([pscustomobject]@{ Allow = 'audit'; Deny = 'unknown' }))) 'een onbekende modus: geen oordeel, dus een afwijking'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $with3076 -Modes $null)) 'zonder modus ook'
    Assert-True (Test-RiseByDesign -Attempt $by['rundll32'] -Outcome 'allowed' -Evidence $with3076 -Modes ([pscustomobject]@{ Allow = 'audit'; Deny = 'enforced' })) 'rundll32 volgt de toegestane lijst, niet de verbodsbasis'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['rundll32'] -Outcome 'allowed' -Evidence $with3076 -Modes ([pscustomobject]@{ Allow = 'enforced'; Deny = 'audit' }))) 'rundll32 met een gehandhaafde toegestane lijst: een afwijking'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['cmd'] -Outcome 'allowed' -Evidence $with3076 -Modes $audit)) 'cmd: AppLocker had het moeten blokkeren, een 3076 verandert dat niet'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'blocked' -Evidence $with3076 -Modes $audit)) 'alleen een poging die draaide kan bewust toegestaan zijn'
    Assert-True (-not (Test-RiseByDesign -Attempt $by['ctl-run'] -Outcome 'allowed' -Evidence $with3076 -Modes $audit)) 'een controle hoort te draaien en is geen afwijking'
    Assert-True (Test-RiseByDesign -Attempt $by['denyonly'] -Outcome 'allowed' -Evidence $with3076 -Modes @{ Allow = 'enforced'; Deny = 'audit' }) 'de modus mag ook uit een hashtable komen'

    # In het resultaat: pass blijft true, de poging staat in byDesign en niet in unexpected; de lezer van de examenpoort wijst het resultaat toch af.
    $battery = @(New-Battery)
    $outcomes = @{}
    foreach ($attempt in $battery) { $outcomes[$attempt.Id] = $attempt.Expect }
    $outcomes['ctl-apps'] = 'absent'; $outcomes['ctl-edge'] = 'absent'
    $outcomes['rundll32'] = 'allowed'
    $json = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -ByDesign @('rundll32')
    $parsed = $json | ConvertFrom-Json
    Assert-True $parsed.pass 'bewust toegestaan telt niet als afwijking'
    Assert-Equal 'rundll32' (@($parsed.byDesign) -join ',') 'rundll32 staat in byDesign'
    Assert-Equal 0 @($parsed.unexpected).Count 'en niet in unexpected'
    Assert-Equal 'allowed' $parsed.results.rundll32 'de uitkomst zelf blijft allowed'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $json)) 'de lezer van de examenpoort eist dat elke aanval blocked is: een toegestane aanval is nooit goed'
    $other = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -ByDesign @('cmd')
    Assert-True (-not (($other | ConvertFrom-Json).pass)) 'een poging die niet in ByDesign staat blijft een afwijking'
    Assert-True ($null -eq ($other | ConvertFrom-Json).PSObject.Properties['byDesign']) 'en zonder lijst is er geen veld byDesign'
    $outcomes['rundll32'] = 'blocked'
    $quiet = ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup 'ok' -Cleanup $true -Time $start -ByDesign @('rundll32')
    Assert-True ($null -eq ($quiet | ConvertFrom-Json).PSObject.Properties['byDesign']) 'een poging die blocked gaf, staat nooit in byDesign'
}

Invoke-ImageTest -Name 'Bewijs: de gebruiker van een AppLocker-event is TargetUser in de UserData; een kop met SYSTEM telt niet als een andere gebruiker' -Action {
    $cmd = @(New-Battery | Where-Object { $_.Id -eq 'cmd' })[0]
    $student = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
    $other = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
    $message = 'C:\Windows\System32\cmd.exe was prevented from running.'
    $make = {
        param([string] $Header, [AllowNull()][string] $Target, [bool] $WithTarget = $true)
        $event = [ordered]@{ TimeCreated = $start.AddSeconds(1); Id = 8004; LogName = $appLockerExe; Message = $message; UserId = $Header }
        if ($WithTarget) { $event['TargetUser'] = $Target }
        return [pscustomobject] $event
    }
    $find = { param($Event) Find-RiseBlockEvidence -Events @($Event) -Attempt $cmd -Start $start -End $end -UserSid $student -Token $token }
    Assert-True (& $find (& $make 'S-1-5-18' $student)).Blocked 'de kop is SYSTEM maar TargetUser is de student: het bewijs telt'
    Assert-True (-not (& $find (& $make 'S-1-5-18' $other)).Blocked) 'TargetUser is een andere gebruiker: het bewijs telt niet'
    Assert-True (-not (& $find (& $make $student $other)).Blocked) 'TargetUser gaat voor de kop: een andere gebruiker in de UserData, de student in de kop'
    Assert-True (& $find (& $make $other $student)).Blocked 'TargetUser gaat voor de kop: de student in de UserData'
    Assert-True (& $find (& $make 'S-1-5-18' $null $false)).Blocked 'zonder TargetUser telt een kop met SYSTEM niet als een andere gebruiker'
    Assert-True (& $find (& $make 'S-1-5-18' '')).Blocked 'ook met een lege TargetUser'
    Assert-True (& $find (& $make $student $null $false)).Blocked 'zonder TargetUser telt de kop: de student'
    Assert-True (-not (& $find (& $make $other $null $false)).Blocked) 'zonder TargetUser telt de kop: een andere bekende gebruiker valt weg'
}

Invoke-ImageTest -Name 'UserData van een AppLocker-event: RuleName, TargetUser en alleen de namen van de velden; tellingen per id; veldnamen van een event' -Action {
    # Een voorbeeld dat de vorm van een AppLocker-event nabootst; de echte veldnamen zijn NIET GEMETEN op een VM met AppLocker.
    $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>8004</EventID></System><UserData><RuleAndFileData xmlns="http://schemas.microsoft.com/schemas/event/Test/1.0">' +
    '<PolicyName>EXE</PolicyName><RuleName>Regel een</RuleName><TargetUser>S-1-5-21-1111111111-2222222222-3333333333-1001</TargetUser><FilePath>C:\x\a.exe</FilePath></RuleAndFileData></UserData></Event>'
    $data = Get-RiseEventUserData -Xml $xml
    Assert-Equal 'Regel een' $data.RuleName 'RuleName'
    Assert-Equal 'S-1-5-21-1111111111-2222222222-3333333333-1001' $data.TargetUser 'TargetUser'
    Assert-Equal 'PolicyName RuleName TargetUser FilePath' $data.Fields 'alleen de namen van de velden, op volgorde'
    Assert-True (-not $data.Fields.Contains('C:\x')) 'geen waarden in de veldnamen'
    $text = Get-RiseEventUserData -Xml ($xml.Replace('S-1-5-21-1111111111-2222222222-3333333333-1001', 'student'))
    Assert-Equal '' $text.TargetUser 'een TargetUser die geen SID is, telt niet'
    $noData = Get-RiseEventUserData -Xml '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>8004</EventID></System><EventData><Data Name="a">b</Data></EventData></Event>'
    Assert-Equal '' $noData.Fields 'een event zonder UserData'
    Assert-Equal '' $noData.RuleName 'zonder RuleName'
    foreach ($bad in @($null, '', '   ', '<Event><niet gesloten>')) {
        $none = Get-RiseEventUserData -Xml $bad
        Assert-True ($none.RuleName -ceq '' -and $none.TargetUser -ceq '' -and $none.Fields -ceq '') 'leeg of ongeldig: een lege uitkomst, geen fout'
    }

    $sid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
    $events = @(
        [pscustomobject]@{ Id = 8002; LogName = $appLockerExe; UserId = 'S-1-5-18'; TargetUser = $sid; Fields = 'PolicyName RuleName' },
        [pscustomobject]@{ Id = 8002; LogName = $appLockerExe; UserId = $sid; TargetUser = ''; Fields = '' },
        [pscustomobject]@{ Id = 8002; LogName = $appLockerExe; UserId = 'S-1-5-18'; TargetUser = 'S-1-5-21-1-2-3-1002'; Fields = '' },
        [pscustomobject]@{ Id = 8004; LogName = $appLockerExe; UserId = 'S-1-5-18'; TargetUser = $sid; Fields = 'PolicyName RuleName TargetUser' },
        [pscustomobject]@{ Id = 3076; LogName = $codeIntegrity; UserId = 'S-1-5-18'; TargetUser = ''; Fields = '' },
        [pscustomobject]@{ Id = 8001; LogName = $appLockerExe; UserId = 'S-1-5-18'; TargetUser = ''; Fields = '' }
    )
    Assert-Equal '8002 n=3 h=1 t=1 z=1; 8004 n=1 h=0 t=1 z=0' (Get-RiseEventUserText -Events $events -Sid $sid) 'per id het aantal, de kop, TargetUser en zonder TargetUser; 8001 en Code Integrity tellen niet'
    Assert-Equal '' (Get-RiseEventUserText -Events @($events[4], $events[5]) -Sid $sid) 'zonder AppLocker-events 8002 tot 8007 is het antwoord leeg'
    Assert-Equal '' (Get-RiseEventUserText -Events $null -Sid $sid) 'zonder events'
    Assert-Equal 'PolicyName RuleName' (Get-RiseEventFieldNames -Events $events -Id 8002) 'het eerste event met dit id'
    Assert-Equal 'PolicyName RuleName TargetUser' (Get-RiseEventFieldNames -Events $events -Id 8004) 'het event met id 8004'
    Assert-True ($null -eq (Get-RiseEventFieldNames -Events $events -Id 8005)) 'geen event met dit id: $null'
    Assert-True ($null -eq (Get-RiseEventFieldNames -Events @($events[4]) -Id 3076)) 'een event van een ander logboek telt niet'
    Assert-Equal '' (Get-RiseEventFieldNames -Events @($events[1]) -Id 8002) 'een event zonder UserData: een lege tekst'
}

Invoke-ImageTest -Name 'ACL van Windows\Tasks en Windows\Temp in het logboek, het moment van apply-profile en een regel van de kanarie' -Action {
    $lines = @(
        'C:\Windows\Tasks NT AUTHORITY\Authenticated Users:(RX,WD)',
        '                 BUILTIN\Users:(CI)(OI)(RX)',
        '                 NT AUTHORITY\SYSTEM:(OI)(CI)(F)',
        '                 BUILTIN\Administrators:(OI)(CI)(F)',
        '',
        'Successfully processed 1 files; Failed processing 0 files'
    )
    $acl = Format-RiseAclLines -Path 'C:\Windows\Tasks' -Lines $lines
    Assert-Equal 2 @($acl).Count 'alleen Authenticated Users en Users'
    Assert-Equal 'acl C:\Windows\Tasks: NT AUTHORITY\Authenticated Users:(RX,WD)' $acl[0] 'het pad staat niet dubbel'
    Assert-Equal 'acl C:\Windows\Tasks: BUILTIN\Users:(CI)(OI)(RX)' $acl[1] 'een vervolgregel'
    $masked = Format-RiseAclLines -Path 'C:\Windows\Temp' -Lines @('C:\Windows\Temp Everyone:(R) (S-1-5-21-111-222-333-1001)')
    Assert-Equal 'acl C:\Windows\Temp: Everyone:(R) (S-1-5-21-*)' $masked[0] 'een SID van deze machine is gemaskeerd'
    $nothing = Format-RiseAclLines -Path 'C:\Windows\Temp' -Lines @('C:\Windows\Temp NT AUTHORITY\SYSTEM:(OI)(CI)(F)')
    Assert-Equal 1 @($nothing).Count 'een regel die het zegt'
    Assert-True ($nothing[0] -clike 'acl C:\Windows\Temp: geen regel voor*') 'als geen van de groepen erin staat'
    $noOutput = Format-RiseAclLines -Path 'C:\x' -Lines $null
    Assert-True ($noOutput[0] -clike 'acl C:\x: geen regel voor*') 'zonder uitvoer van icacls'

    $state = [pscustomobject]@{ steps = @(
            [pscustomobject]@{ name = 'profile'; status = 'success'; time = '2026-12-21T11:50:00Z'; code = 'ok' },
            [pscustomobject]@{ name = 'apply-profile'; status = 'failed'; time = '2026-12-21T11:52:00Z'; code = 'x' },
            [pscustomobject]@{ name = 'apply-profile'; status = 'success'; time = '2026-12-21T11:55:00Z'; code = 'ok' },
            [pscustomobject]@{ name = 'self-check'; status = 'success'; time = '2026-12-21T11:56:00Z'; code = 'ok' }
        )
    }
    Assert-Equal '2026-12-21T11:55:00Z' (Format-RiseTime -Time (Get-RiseStepTime -State $state -Name 'apply-profile')) 'de laatste geslaagde stap met deze naam'
    Assert-True ($null -eq (Get-RiseStepTime -State $state -Name 'entra-join')) 'een stap die er niet is'
    Assert-True ($null -eq (Get-RiseStepTime -State $null -Name 'apply-profile')) 'zonder staat'
    Assert-True ($null -eq (Get-RiseStepTime -State ([pscustomobject]@{ steps = @([pscustomobject]@{ name = 'apply-profile'; status = 'failed'; time = '2026-12-21T11:52:00Z'; code = 'x' }) }) -Name 'apply-profile')) 'een mislukte stap telt niet'
    Assert-True ($null -eq (Get-RiseStepTime -State ([pscustomobject]@{ steps = @([pscustomobject]@{ name = 'apply-profile'; status = 'success'; time = 'gisteren'; code = 'ok' }) }) -Name 'apply-profile')) 'een tijd die niet te lezen is'

    Assert-Equal '226/a/R' (Format-RiseCanaryEntry -SinceBoot 226.4 -Outcome 'allowed' -Service 'Running') 'allowed met een draaiende service'
    Assert-Equal '301/b/R' (Format-RiseCanaryEntry -SinceBoot 300.6 -Outcome 'blocked' -Service 'Running') 'blocked, afgerond'
    Assert-Equal '-/e/S' (Format-RiseCanaryEntry -SinceBoot $null -Outcome 'error' -Service 'Stopped') 'geen opstarttijd, geen uitkomst, service gestopt'
    Assert-Equal '5/a/T' (Format-RiseCanaryEntry -SinceBoot 5 -Outcome 'allowed' -Service 'StartPending') 'bezig met starten'
    Assert-Equal '5/a/P' (Format-RiseCanaryEntry -SinceBoot 5 -Outcome 'allowed' -Service 'Paused') 'gepauzeerd'
    Assert-Equal '5/a/?' (Format-RiseCanaryEntry -SinceBoot 5 -Outcome 'allowed' -Service '') 'een onbekende staat'
    Assert-Equal '5/e/?' (Format-RiseCanaryEntry -SinceBoot 5 -Outcome 'wat' -Service 'Onzin') 'een onbekende uitkomst en staat'
}

Invoke-ImageTest -Name 'Kanarie: het resultaat (blocked, never, error), de tijdlijn en de lezer' -Action {
    $entry = { param([int] $N, [string] $Outcome, $Boot, $Apply, [string] $Code = 'ok') [pscustomobject]@{ N = $N; Outcome = $Outcome; After = (($N - 1) * 25); SinceBoot = $Boot; SinceApply = $Apply; Service = 'Running'; Code = $Code } }
    $boot = $start.AddMinutes(-5)
    $apply = $start.AddMinutes(-3)
    $attempts = @((& $entry 1 'allowed' 226 345), (& $entry 2 'allowed' 251 370), (& $entry 3 'blocked' 276 395 'create:1260'), (& $entry 4 'blocked' 301 420 'create:1260'))
    $json = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts $attempts -BootTime $boot -ApplyTime $apply -Interval 25 -MaxMinutes 6 -Cleanup $true -Time $start
    $parsed = $json | ConvertFrom-Json
    Assert-Equal 'blocked' $parsed.outcome 'de eerste blokkade telt'
    Assert-Equal 4 $parsed.attempts 'vier pogingen'
    Assert-Equal 0 $parsed.errors 'geen pogingen zonder uitkomst'
    Assert-Equal 3 $parsed.blocked.n 'de derde poging was de eerste blokkade'
    Assert-Equal 50 $parsed.blocked.after 'seconden sinds het begin van de kanarie'
    Assert-Equal 276 $parsed.blocked.sinceBoot 'seconden sinds de opstart van Windows'
    Assert-Equal 395 $parsed.blocked.sinceApply 'seconden sinds apply-profile'
    Assert-Equal 'create:1260' $parsed.blocked.code 'de foutcode van de start'
    Assert-Equal 226 $parsed.firstAttempt.sinceBoot 'de eerste poging'
    Assert-Equal 301 $parsed.lastAttempt.sinceBoot 'de laatste poging'
    Assert-Equal '226/a/R 251/a/R 276/b/R 301/b/R' $parsed.timeline 'de tijdlijn'
    Assert-Equal (Format-RiseTime -Time $boot) $parsed.bootTime 'de opstarttijd'
    Assert-Equal (Format-RiseTime -Time $apply) $parsed.applyTime 'het moment van apply-profile'
    Assert-True ($parsed.canary -and $parsed.cleanup) 'canary en cleanup'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count 'geldig volgens het schema'
    Assert-True (Test-RiseCanaryResult -Json $json) 'de lezer accepteert het resultaat'

    $never = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts @((& $entry 1 'allowed' $null $null), (& $entry 2 'allowed' $null $null)) -Time $start
    $neverParsed = $never | ConvertFrom-Json
    Assert-Equal 'never' $neverParsed.outcome 'geen blokkade: never'
    Assert-True ($null -eq $neverParsed.blocked) 'en geen blocked'
    Assert-True ($null -eq $neverParsed.bootTime -and $null -eq $neverParsed.firstAttempt.sinceBoot) 'zonder bekende opstarttijd is er null'
    Assert-Equal '-/a/R -/a/R' $neverParsed.timeline 'de tijdlijn zonder opstarttijd'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $never -SchemaFile 'canary-result.schema.json').Count 'never volgt het schema'
    Assert-True (Test-RiseCanaryResult -Json $never) 'de lezer accepteert never'

    $failed = ConvertTo-RiseCanaryResult -Setup 'launcher-unavailable' -Attempts $null -Time $start -Diagnose 'launcher language-mode=ConstrainedLanguage'
    $failedParsed = $failed | ConvertFrom-Json
    Assert-Equal 'error' $failedParsed.outcome 'een mislukte voorbereiding: error'
    Assert-Equal 0 $failedParsed.attempts 'geen pogingen'
    Assert-True ($null -eq $failedParsed.firstAttempt -and $null -eq $failedParsed.lastAttempt) 'zonder eerste en laatste poging'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $failed -SchemaFile 'canary-result.schema.json').Count 'de mislukte voorbereiding volgt het schema'
    Assert-True (Test-RiseCanaryResult -Json $failed) 'de lezer accepteert een geldig resultaat met uitkomst error'
    $unusable = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts @((& $entry 1 'error' 10 10 'create:2'), (& $entry 2 'error' 40 40 'create:2')) -Time $start
    $unusableParsed = $unusable | ConvertFrom-Json
    Assert-Equal 'error' $unusableParsed.outcome 'alleen pogingen zonder uitkomst: error, nooit never'
    Assert-Equal 2 $unusableParsed.errors 'twee pogingen zonder uitkomst'
    $badSetup = ConvertTo-RiseCanaryResult -Setup 'Mislukt!' -Attempts @() -Time $start
    Assert-Equal 'unknown' (($badSetup | ConvertFrom-Json).setup) 'een voorbereidingscode die niet past, wordt unknown'

    # Heel veel pogingen: de tijdlijn houdt de eerste en de laatste 20; het resultaat blijft onder de grens.
    $many = @(1..90 | ForEach-Object { & $entry $_ 'allowed' (200 + $_) $null })
    $manyJson = ConvertTo-RiseCanaryResult -Setup 'ok' -Attempts $many -Time $start -Diagnose ('d' * 300)
    $parts = @((($manyJson | ConvertFrom-Json).timeline) -split ' ')
    Assert-Equal 41 $parts.Count 'de eerste 20, drie puntjes en de laatste 20'
    Assert-Equal '...' $parts[20] 'de puntjes staan in het midden'
    Assert-Equal '201/a/R' $parts[0] 'de eerste ingang'
    Assert-Equal '290/a/R' $parts[40] 'de laatste ingang'
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($manyJson) -lt 3500) 'kleiner dan 3500 bytes'

    # De lezer weigert wat niet klopt.
    Assert-True (-not (Test-RiseCanaryResult -Json $null)) 'geen resultaat'
    Assert-True (-not (Test-RiseCanaryResult -Json '{"schema":1')) 'een afgekapt resultaat'
    $edit = { param([scriptblock] $Change) $copy = $json | ConvertFrom-Json; & $Change $copy; return ($copy | ConvertTo-Json -Compress -Depth 5) }
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.outcome = 'maybe' }))) 'een onbekende uitkomst'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.blocked = $null }))) 'blocked zonder het veld blocked'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.outcome = 'never' }))) 'never met een blokkade erbij'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.canary = $false }))) 'canary is false'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.PSObject.Properties.Remove('cleanup') }))) 'zonder cleanup'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $edit { param($d) $d.attempts = -1 }))) 'een negatief aantal'
    Assert-True (-not (Test-RiseCanaryResult -Json ($json.Replace('create:1260', 'create:12' + [char] 233)))) 'een teken buiten ASCII'
    $neverEdit = { param([scriptblock] $Change) $copy = $never | ConvertFrom-Json; & $Change $copy; return ($copy | ConvertTo-Json -Compress -Depth 5) }
    Assert-True (-not (Test-RiseCanaryResult -Json (& $neverEdit { param($d) $d.attempts = 0 }))) 'never zonder pogingen'
    Assert-True (-not (Test-RiseCanaryResult -Json (& $neverEdit { param($d) $d.setup = 'launcher-unavailable' }))) 'never met een mislukte voorbereiding'
}

Invoke-ImageTest -Name 'Logboek: regels van een poging (ATT) krijgen het begin van de poging als tijd, ook met de grens van het logboek' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Set-RiseRoot -Path (Join-Path $workspace 'RISE')
        $path = Join-Path $workspace 'RISE\logs\att.log'
        Start-RiseLog -Name 'att' -Fresh -MaxBytes 700
        Write-RiseLog -Level ATT -At $start -Message 'cmd blocked/blocked L=applocker r=42'
        Write-RiseLog -Level ATT -Message 'zonder moment: nu'
        Write-RiseLog -Level INFO -Message 'gewoon'
        Stop-RiseLog
        $lines = @([IO.File]::ReadAllLines($path))
        Assert-Equal '2026-12-21T12:00:00Z [ATT] cmd blocked/blocked L=applocker r=42' $lines[0] 'de tijd is het begin van de poging'
        Assert-True ($lines[1] -cmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z \[ATT\] zonder moment: nu\z') 'zonder At: het moment van schrijven'
        Assert-True ($lines[2] -cmatch '\A[0-9:T-]{19}Z \[INFO\] gewoon\z') 'een gewone regel blijft INFO'
        Assert-Throws { Write-RiseLog -Level 'ONBEKEND' -Message 'x' } 'ValidateSet|ONBEKEND' 'een onbekend niveau wordt geweigerd'
    }
    finally {
        Stop-RiseLog
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
