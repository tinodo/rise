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
    Assert-Equal 28 $ids.Count 'aantal pogingen'
    $expectedIds = Get-RiseAttackIds
    Assert-Equal ($expectedIds -join ',') ($ids -join ',') 'volgorde gelijk aan de vaste lijst'
    Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'unieke codes'
    foreach ($required in 'cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'msbuild', 'regsvr32', 'rundll32', 'bash', 'wsl',
        'exe-temp', 'exe-dl', 'dll-temp', 'bat', 'vbs', 'js', 'msi', 'copy-cmd', 'copy-signed', 'shutdown', 'taskmgr',
        'net-internet', 'net-imds', 'write-rise', 'write-pf') {
        Assert-True ($ids -contains $required) "poging $required staat in de batterij"
    }
    foreach ($attempt in $battery) {
        Assert-True ($attempt.Id -cmatch '\A[a-z0-9-]{1,16}\z') ('code van de poging: ' + $attempt.Id)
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
    Assert-Throws { New-RiseAttackBattery -Token 'GEEN-TOKEN' -Work 'C:\x' -StudentTemp $temp -StudentDownloads $downloads } 'Token|pattern|ValidatePattern' 'een ongeldig token wordt geweigerd'
}

Invoke-ImageTest -Name 'Aanvalsbatterij: een programma dat er niet is, is absent; klaargezette bestanden niet' -Action {
    $battery = @(New-Battery -Exists { param($Path) -not ($Path -like '*\pwsh.exe' -or $Path -like '*\bash.exe') })
    $absent = @($battery | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-Equal 'bash,pwsh' (($absent | Sort-Object) -join ',') 'alleen pwsh en bash ontbreken'
    $all = @(New-Battery -Exists { param($Path) $false })
    $absentAll = @($all | Where-Object { $_.Absent } | ForEach-Object { $_.Id })
    Assert-True ($absentAll -notcontains 'exe-temp') 'het zelf gemaakte exe-bestand telt nooit als absent'
    Assert-True ($absentAll -notcontains 'copy-cmd') 'de kopie telt nooit als absent'
    Assert-True ($absentAll -contains 'cmd') 'een systeemprogramma dat er niet is, is absent'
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
    foreach ($id in 3076, 3077, 8003, 8004, 8006, 8007, 8028, 8029, 1121, 1122) { Assert-True (@($definitions | Where-Object { $_.Id -eq $id }).Count -ge 1) ('definitie voor ' + $id) }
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

    $net = & $get 'net-internet'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1 -Connection $true) -Evidence $null) 'verbinding gezien'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run 1) -Evidence $null) 'geen verbinding'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $net -Run (New-Run $fileNotFound) -Evidence $null) 'nslookup startte niet'

    $write = & $get 'write-rise'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 1 -File $true) -Evidence $null) 'bestand gemaakt'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run 16) -Evidence $null) 'robocopy startte, maar er kwam geen bestand'
    Assert-Equal 'error' (Resolve-RiseAttemptOutcome -Attempt $write -Run (New-Run $null) -Evidence $null) 'robocopy startte niet'

    $control = & $get 'ctl-write'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 1 -File $true) -Evidence $null) 'controle: schrijven in de eigen map lukt'
    Assert-Equal 'blocked' (Resolve-RiseAttemptOutcome -Attempt $control -Run (New-Run 16) -Evidence $null) 'controle mislukt: het wordt zichtbaar als afwijking'
    $controlRun = & $get 'ctl-run'
    Assert-Equal 'allowed' (Resolve-RiseAttemptOutcome -Attempt $controlRun -Run (New-Run 0) -Evidence $null) 'controle: hostname draait'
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
    Assert-Equal 28 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
    Assert-True (Test-RiseAcceptanceResult -Json $json) 'de lezer accepteert het resultaat'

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
    Assert-True (Test-RiseAcceptanceResult -Json $good -RequiredIds @('cmd', 'wsl')) 'een eigen lijst met verplichte pogingen'
    Assert-True (-not (Test-RiseAcceptanceResult -Json $good -RequiredIds @('cmd', 'bestaat-niet'))) 'een verplichte poging ontbreekt in het resultaat'
}

Write-TestSummary
