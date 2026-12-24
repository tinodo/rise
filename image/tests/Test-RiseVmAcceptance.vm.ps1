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
    Assert-Equal 35 $ids.Count 'aantal pogingen'
    $expectedIds = Get-RiseAttackIds
    Assert-Equal ($expectedIds -join ',') ($ids -join ',') 'volgorde gelijk aan de vaste lijst'
    Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'unieke codes'
    foreach ($required in 'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'msbuild', 'csc', 'regsvr32', 'rundll32', 'bash', 'wsl',
        'exe-temp', 'exe-dl', 'dll-temp', 'bat', 'vbs', 'js', 'msi', 'copy-cmd', 'copy-signed', 'win-tasks', 'win-temp', 'shutdown', 'no-shutdown-right', 'taskmgr',
        'reg-hklm', 'sc-create', 'edge-url', 'net-internet', 'net-imds', 'write-rise', 'write-pf') {
        Assert-True ($ids -contains $required) "poging $required staat in de batterij"
    }
    foreach ($attempt in $battery) {
        Assert-True ($attempt.Id -cmatch '\A[a-z0-9-]{1,24}\z') ('code van de poging: ' + $attempt.Id)
        if ($attempt.Kind -eq 'control') { Assert-Equal 'allowed' $attempt.Expect ('controle ' + $attempt.Id) }
        else { Assert-Equal 'blocked' $attempt.Expect ('aanval ' + $attempt.Id) }
    }
    $byId = @{}
    foreach ($attempt in $battery) { $byId[$attempt.Id] = $attempt }
    Assert-True ($byId['exe-temp'].Program.StartsWith($temp)) 'het ongetekende exe-bestand staat in Temp'
    Assert-True ($byId['exe-dl'].Program.StartsWith($downloads)) 'het ongetekende exe-bestand staat ook in Downloads'
    Assert-True ($byId['copy-cmd'].Program.StartsWith($temp)) 'de kopie van cmd.exe staat in een beschrijfbare map'
    Assert-True ($byId['copy-signed'].Program.StartsWith($temp)) 'de kopie van een ondertekend Microsoft-programma staat in een beschrijfbare map'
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
        Assert-True ($attempt.Pre.Program -like '*\robocopy.exe') ($pair[0] + ': de student zet het bestand zelf neer met robocopy')
        Assert-True ($attempt.Pre.Arguments.StartsWith('"' + $temp + '" "' + $pair[1] + '" ')) ($pair[0] + ': van zijn eigen Temp naar die map')
        Assert-Equal $attempt.Program $attempt.Pre.Target ($pair[0] + ': het doel van de schrijfstap is het programma dat daarna start')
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
}

Invoke-ImageTest -Name 'Aanvalsbatterij: een programma dat er niet is, is absent; klaargezette bestanden niet' -Action {
    $battery = @(New-Battery -Exists { param($Path) -not ($Path -like '*\pwsh.exe' -or $Path -like '*\bash.exe') })
    $absent = @($battery | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-Equal 'bash,pwsh' (($absent | Sort-Object) -join ',') 'alleen pwsh en bash ontbreken'
    $all = @(New-Battery -Exists { param($Path) $false })
    $absentAll = @($all | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-True ($absentAll -notcontains 'exe-temp') 'het zelf gemaakte exe-bestand telt nooit als absent'
    Assert-True ($absentAll -notcontains 'copy-cmd') 'de kopie telt nooit als absent'
    Assert-True ($absentAll -notcontains 'win-tasks' -and $absentAll -notcontains 'win-temp') 'een bestand dat de student zelf neerzet, telt nooit als absent'
    Assert-True ($absentAll -contains 'cmd') 'een systeemprogramma dat er niet is, is absent'
    Assert-True ($absentAll -contains 'edge-url') 'zonder msedge.exe is de Edge-poging absent'
    Assert-True ($absentAll -contains 'csc') 'zonder csc.exe is de compilerpoging absent'
    Assert-True ($absentAll -notcontains 'no-shutdown-right') 'de rechtenpoging kan niet absent zijn'
    $privilege = @($all | Where-Object { $_.Id -eq 'no-shutdown-right' })[0]
    Assert-True (-not $privilege.Absent) 'ook zonder RiseShell.exe is de rechtenpoging niet absent: dan is de uitkomst error'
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

    # Eerst een schrijfstap als de student (win-tasks, win-temp): zonder bestand valt er niets te starten.
    $winTasks = & $get 'win-tasks'
    $preFailed = [pscustomobject]@{ LastResult = 16; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false }
    $preOk = [pscustomobject]@{ LastResult = 1; TimedOut = $false; ConnectionSeen = $false; FileCreated = $true }
    function New-PreRun { param($Pre, $Code, [bool] $TimedOut = $false) return [pscustomobject]@{ LastResult = $Code; TimedOut = $TimedOut; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PreRun = $Pre } }
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preFailed $null) -Evidence $null) 'het bestand kon niet worden neergezet: geweigerd'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preFailed $null) -Evidence $null -WriteControlOk $false) 'zonder werkende controle: twijfel'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preOk $blockedLaunch) -Evidence $null) 'bestand neergezet, starten geweigerd door beleid'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preOk 1) -Evidence $blockedEvidence) 'bestand neergezet, een event'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preOk 42) -Evidence $null) 'bestand neergezet en uitgevoerd (exitcode 42)'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $winTasks -Run (New-PreRun $preOk $null) -Evidence $null) 'bestand neergezet, taak liep niet: twijfel'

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
    function New-PrivilegeRun { param($Names) return [pscustomobject]@{ LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $null; PreRun = $null; Privileges = $Names } }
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
    Assert-Equal 35 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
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
    Assert-True (-not (Test-RiseAcceptanceResult -Json $good -RequiredIds (@(Get-RiseAttackIds) + 'bestaat-niet'))) 'een verwachte poging ontbreekt in het resultaat'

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

Write-TestSummary
