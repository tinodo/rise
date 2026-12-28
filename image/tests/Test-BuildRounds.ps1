Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De ronde van de aanvalstest, de kanarie en de tijdlijn van de VM, kant van de pipeline: het logboek acceptance.log in het compacte formaat (AcceptanceRounds.Lib.ps1), de tabel van de pogingen van de ronde, de
# tijdlijn (BootTimeline.Lib.ps1), de kanarie (EnforcementCanary.Lib.ps1) en de stap direct na de herstart (de kanarie en een momentopname van de tijden). De scripts voor de VM staan in
# Test-BuildBootTimeline.vm.ps1 en Test-BuildCanary.vm.ps1. De gegevens zijn gemaakt; wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$utc = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
function ConvertTo-TestTime { param([string] $Text) return [datetime]::Parse($Text, [Globalization.CultureInfo]::InvariantCulture, $utc) }

# Het logboek van de aanvalstest zoals acceptance.ps1 het schrijft (R4's compacte formaat): een legenda, regels met een tijd voor de context en een regel ZONDER tijd per poging.
$logLines = @(
    'legenda per poging: <id> <uitkomst>/<verwacht> L=<lagen die horen te blokkeren> r=<afsluitcode, run = draaide nog> s=<start: ok of stap:Win32-fout> e=<events> rule=<AppLocker-regel van het event> al=<Test-AppLockerPolicy statisch> alr=<regel> fw=<firewall> fx=<gevolg> pre=<schrijfstap> obs=<waarneming>'
    'al: A Allowed, a AllowedByDefault, D Denied, d DeniedByDefault, - geen oordeel, ? fout (bij twee bestanden programma/script). L: applocker, deny-base. e=8002 toegestaan.'
    '2026-12-25T01:50:00Z [INFO] de launcher is bruikbaar: language-mode=FullLanguage; logon=BATCH'
    '2026-12-25T01:50:01Z [INFO] AppLocker-beleid (effectief): Exe=Enabled/17 Dll=NotConfigured/0'
    'ctl-run allowed/allowed r=0 s=ok e=8002 rule=(Default Rule) Windows folder al=A alr=(Default Rule) All files located in the Windows folder'
    'cmd blocked/blocked L=applocker+deny-base r=1260 s=ok e=8004 rule=Eigen regel al=d fx=0'
    'exe-temp allowed/blocked L=applocker r=0 s=ok e=8003 al=d/A pre=0/file'
    'win-tasks error/blocked L=applocker r=run s=ok e=- al=-'
    'wsl absent/blocked L=applocker'
    'ctl-apps allowed/allowed L=os obs=leden: 5'
    'inf-notepad r=0 s=ok e=8002 al=A obs=ran'
    'inf-osk obs=absent'
    ('2026-12-25T01:51:30Z [ERROR] proces niet gesloten: ' + $usersRoot + 'jan.jansen\x ' + $mail)
    '2026-12-25T01:52:00Z [INFO] opruimen: True'
)
$logText = $logLines -join '~NL~'

# Het plan (soort en verwachting) en de resultaten van de aanvalstest: de late ronde (handhaving) en een ronde waarin niets geblokkeerd wordt (voor de nep van Invoke-AcceptanceRun: de stap na de herstart mag de aanvalstest niet draaien).
$plan = [ordered]@{
    'ctl-run' = [pscustomobject]@{ Kind = 'control'; Expect = 'allowed' }
    'cmd' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
    'exe-temp' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
    'win-tasks' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
    'wsl' = [pscustomobject]@{ Kind = 'exec'; Expect = 'absent' }
    'ctl-apps' = [pscustomobject]@{ Kind = 'control'; Expect = 'allowed' }
}
function New-Result {
    param([hashtable] $Outcomes, [string[]] $Unexpected = @())
    $results = [pscustomobject]$Outcomes
    return [pscustomobject]@{ schema = 1; pass = $false; setup = 'ok'; cleanup = $true; time = '2026-12-25T01:52:00Z'; results = $results; unexpected = @($Unexpected); diagnose = '' }
}
$lateResult = New-Result -Outcomes @{ 'ctl-run' = 'allowed'; 'cmd' = 'blocked'; 'exe-temp' = 'allowed'; 'win-tasks' = 'error'; 'wsl' = 'absent'; 'ctl-apps' = 'allowed' } -Unexpected @('exe-temp', 'win-tasks')
$earlyResult = New-Result -Outcomes @{ 'ctl-run' = 'allowed'; 'cmd' = 'allowed'; 'exe-temp' = 'allowed'; 'win-tasks' = 'error'; 'wsl' = 'absent'; 'ctl-apps' = 'allowed' } -Unexpected @('cmd', 'exe-temp', 'win-tasks')

function New-LogObject {
    param([string] $Text)
    $parsed = ConvertFrom-AcceptanceLogText -Text $Text
    return [pscustomobject]@{ Ok = $true; Records = $parsed.Records; Context = $parsed.Context; Raw = $parsed.Raw; Lines = $parsed.Raw; Start = $parsed.Start; End = $parsed.End; Cut = $false; Chunks = 1; Length = $Text.Length; Clipped = $false; File = ''; Detail = ''; Format = $parsed.Format }
}

# Het logboek in de twee andere formaten. Oud: wat acceptance.ps1 in het image 2026.12.4 schrijft (Write-RiseLog met tijd en INFO, een regel <id>: <uitkomst> (resultaat van het proces ..)); een groep gebeurtenissen met
# een komma erin, een mislukte start, een firewalloordeel en een schrijfstap. Att: wat de repository sinds #71 schrijft (<tijd> [ATT] <id> ...), met bewust toegestaan, bestand neergezet en een regel van de kanarie.
$oldLogLines = @(
    '2026-12-25T05:20:00Z [INFO] de launcher is bruikbaar: language-mode=FullLanguage; logon=BATCH'
    '2026-12-25T05:20:02Z [INFO] eerste proces (hostname.exe) als de student: ok'
    '2026-12-25T05:21:10Z [INFO] ctl-run: allowed (resultaat van het proces 0, start gelukt, events , firewall , gevolg False)'
    '2026-12-25T05:21:30Z [INFO] cmd: blocked (resultaat van het proces 1260, start mislukt in stap CreateProcessWithLogon, events 8002,8004, firewall , gevolg False)'
    '2026-12-25T05:21:50Z [INFO] exe-temp: allowed (resultaat van het proces 0, start gelukt, events 8003, firewall , gevolg True, schrijfstap: resultaat van het proces 0, bestand True, stap )'
    '2026-12-25T05:22:10Z [INFO] net-dns: blocked (resultaat van het proces 0, start gelukt, events , firewall blocked, gevolg False)'
    '2026-12-25T05:22:30Z [WARN] gevolg van win-tasks niet te controleren'
    '2026-12-25T05:23:00Z [INFO] opruimen: True'
)
$oldLogText = $oldLogLines -join '~NL~'
$attLogLines = @(
    '2026-12-25T06:00:00Z [INFO] legenda per poging (regel met [ATT]): <id> <uitkomst>/<verwacht> by=<bewust toegestaan> L=<lagen> r=<afsluitcode> s=<start> e=<events> pl=<bestand neergezet> obs=<waarneming>'
    '2026-12-25T06:00:01Z [INFO] de launcher is bruikbaar: language-mode=FullLanguage; logon=BATCH'
    '2026-12-25T06:01:10Z [ATT] ctl-run allowed/allowed L=os r=0 s=ok e=8002 rule=(Default Rule) Windows folder al=A alr=(Default Rule) All files fw=- fx=1 pl=ok'
    '2026-12-25T06:01:30Z [ATT] cmd blocked/blocked L=applocker+deny-base r=1260 s=ok e=8004 al=d fx=0'
    '2026-12-25T06:01:50Z [ATT] msbuild allowed/blocked by=audit-3076 L=deny-base r=0 s=ok e=3076 al=A'
    '2026-12-25T06:02:10Z [ATT] win-tasks error/blocked L=applocker r=run s=ok e=- al=- pl=fail:Access denied'
    '2026-12-25T06:02:20Z [ATT] inf-notepad r=0 s=ok e=8002 al=A obs=ran'
    '2026-12-25T06:02:30Z [ATT] canary n=1 blocked sb=42 sa=192 svc=Running s=ok r=1260 t=8004'
    '2026-12-25T06:03:00Z [INFO] opruimen: True'
)
$attLogText = $attLogLines -join '~NL~'

Invoke-ImageTest -Name 'Het logboek van de aanvalstest: elke regel is een eigen record (een regel zonder tijd is geen voortzetting), de velden van een poging, een informatieve controle, de context en de ruwe regels ongewijzigd' -Action {
    $parsed = ConvertFrom-AcceptanceLogText -Text $logText
    Assert-Equal $logLines.Count $parsed.Raw.Count 'alle regels zijn er, de ruwe regels ongewijzigd'
    Assert-True (($parsed.Raw -join '~NL~') -ceq $logText) 'de ruwe regels zijn gelijk aan de kopie'
    Assert-Equal 6 @($parsed.Records | Where-Object { $_.Kind -eq 'attempt' }).Count 'zes pogingen, elke regel zonder tijd een eigen record (niet samengevoegd tot een regel van 600 tekens)'
    Assert-Equal 2 @($parsed.Records | Where-Object { $_.Kind -eq 'info' }).Count 'twee informatieve controles'
    Assert-Equal 4 $parsed.Context.Count 'vier regels met een tijd: de context'
    Assert-Equal 0 $parsed.Unrecognized 'niets dat niet te lezen is (de legenda telt niet mee)'
    Assert-Equal '2026-12-25 01:50:00Z' (Format-LayersTime -Time $parsed.Start) 'de eerste regel met een tijd'
    Assert-Equal '2026-12-25 01:52:00Z' (Format-LayersTime -Time $parsed.End) 'de laatste regel met een tijd'
    $cmd = @($parsed.Records | Where-Object { $_.Id -eq 'cmd' })[0]
    Assert-True ($cmd.Outcome -eq 'blocked' -and $cmd.Expect -eq 'blocked' -and $cmd.Exit -eq '1260' -and $cmd.Start -eq 'ok' -and $cmd.Events -eq '8004' -and $cmd.Rule -eq 'Eigen regel' -and $cmd.Static -eq 'd' -and $cmd.Effect -eq '0' -and ($cmd.Layers -join '+') -eq 'applocker+deny-base') 'de velden van cmd'
    $run = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-run' })[0]
    Assert-True ($run.Rule -eq '(Default Rule) Windows folder' -and $run.StaticRule -eq '(Default Rule) All files located in the Windows folder' -and $run.Static -eq 'A') 'een regelnaam met spaties en haakjes loopt tot de volgende sleutel'
    $temp = @($parsed.Records | Where-Object { $_.Id -eq 'exe-temp' })[0]
    Assert-True ($temp.Static -eq 'd/A' -and $temp.Pre -eq '0/file') 'twee statische oordelen (programma/script) en de schrijfstap'
    $wait = @($parsed.Records | Where-Object { $_.Id -eq 'win-tasks' })[0]
    Assert-True ($wait.Outcome -eq 'error' -and $wait.Exit -eq 'run') 'een poging die nog draaide'
    $absent = @($parsed.Records | Where-Object { $_.Id -eq 'wsl' })[0]
    Assert-True ($absent.Outcome -eq 'absent' -and $absent.Expect -eq 'blocked' -and $absent.Exit -eq '') 'een poging die er niet is: alleen de uitkomst, de verwachting en de lagen'
    $group = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-apps' })[0]
    Assert-Equal 'leden: 5' $group.Observation 'een groep: de waarneming met een dubbele punt'
    $info = @($parsed.Records | Where-Object { $_.Id -eq 'inf-notepad' })[0]
    Assert-True ($info.Kind -eq 'info' -and $info.Outcome -eq '' -and $info.Observation -eq 'ran' -and $info.Exit -eq '0') 'een informatieve controle heeft geen uitkomst en verwachting'
    Assert-Equal 'absent' (@($parsed.Records | Where-Object { $_.Id -eq 'inf-osk' })[0]).Observation 'een informatieve controle zonder programma'
    $cut = ConvertFrom-AcceptanceLogText -Text ('log afgekapt: de grens van 12000 tekens' + '~NL~' + 'cmd blocked/blocked r=1' + '~NL~' + 'rommel zonder vorm')
    Assert-True ($cut.Cut -and $cut.Records.Count -eq 1 -and $cut.Unrecognized -eq 1) 'de melding dat het logboek is afgekapt, en een regel die niet te lezen is'
    Assert-Equal 0 (ConvertFrom-AcceptanceLogText -Text '').Raw.Count 'een lege kopie'
    Assert-Equal 'compact' $parsed.Format 'het compacte formaat (zonder tijd) wordt als zodanig herkend'
}

Invoke-ImageTest -Name 'De informatieve controle inf-edge-run (acceptance.ps1 sinds #145): een record zonder uitkomst met de waarneming exit-<code>, hoogstens acht gebeurtenissen en ab=profile als het profiel Edge niet noemt; de aparte regel App Control: Edge (inf-edge-run) blijft context' -Action {
    $edgeText = (@(
            '2026-12-28T15:00:10Z [ATT] inf-edge-run r=0 s=ok e=3076,3076,3076,3076,3077,3077,3076,3076 al=A obs=exit-1'
            '2026-12-28T15:00:11Z [INFO] App Control: Edge (inf-edge-run): 3076/3077 in het venster 14; onder \Microsoft\Edge\ (@core = \EdgeCore\): msedge.exe msedge.dll en 3 meer; elders 2'
            'inf-edge-run ab=profile obs=absent'
            'inf-edge-run r=run s=ok e=- obs=timeout'
            'inf-edge-run s=create:1260 e=- obs=launch-1260')) -join '~NL~'
    $parsed = ConvertFrom-AcceptanceLogText -Text $edgeText
    $records = @($parsed.Records | Where-Object { $_.Id -eq 'inf-edge-run' })
    Assert-True ($records.Count -eq 4 -and @($records | Where-Object { $_.Kind -ne 'info' -or $_.Outcome -ne '' -or $_.Expect -ne '' }).Count -eq 0) 'vier records, alle informatief: geen uitkomst en geen verwachting'
    Assert-True ($records[0].Observation -eq 'exit-1' -and @($records[0].Events -split ',').Count -eq 8 -and $records[0].Static -eq 'A') 'een poging met een afsluitcode: de waarneming exit-1 en acht gebeurtenissen'
    Assert-True ($records[1].Observation -eq 'absent' -and $records[1].AbsentBecause -eq 'profile') 'zonder Edge in het profiel: absent met ab=profile'
    Assert-True ($records[2].Observation -eq 'timeout' -and $records[2].Exit -eq 'run' -and $records[3].Observation -eq 'launch-1260' -and $records[3].Start -eq 'create:1260') 'timeout en een mislukte start (launch-<Win32-fout>)'
    Assert-Equal 1 @($parsed.Context | Where-Object { ([string] $_.Text).StartsWith('App Control: Edge (inf-edge-run)', [StringComparison]::Ordinal) }).Count 'de aparte regel over de bestanden onder \Microsoft\Edge\ is een regel van de context (niet van de records)'
    Assert-Equal 0 $parsed.Unrecognized 'niets dat niet te lezen is'
}

Invoke-ImageTest -Name 'Het logboek van de aanvalstest in het OUDE formaat van het image (<tijd> [INFO] <id>: <uitkomst> (resultaat van het proces ..)): elke poging is een record met de velden in dezelfde vorm als het compacte formaat' -Action {
    $parsed = ConvertFrom-AcceptanceLogText -Text $oldLogText
    Assert-Equal 'oud' $parsed.Format 'het formaat is oud'
    Assert-Equal $oldLogLines.Count $parsed.Raw.Count 'alle regels zijn er, de ruwe regels ongewijzigd'
    Assert-Equal 4 @($parsed.Records | Where-Object { $_.Kind -eq 'attempt' }).Count 'vier pogingen (ook al begint elke regel met een tijd en INFO)'
    Assert-Equal 4 $parsed.Context.Count 'de overige regels met een tijd zijn de context (launcher, eerste proces, WARN, opruimen)'
    Assert-Equal 0 $parsed.Unrecognized 'niets dat niet te lezen is'
    Assert-Equal '2026-12-25 05:20:00Z' (Format-LayersTime -Time $parsed.Start) 'het begin van de ronde: de eerste regel met een tijd die context is'
    $cmd = @($parsed.Records | Where-Object { $_.Id -eq 'cmd' })[0]
    Assert-True ($cmd.Outcome -eq 'blocked' -and $cmd.Expect -eq '' -and $cmd.Exit -eq '1260' -and $cmd.Start -eq 'stap:CreateProcessWithLogon' -and $cmd.Events -eq '8002,8004' -and $cmd.Effect -eq '0' -and $cmd.Format -eq 'oud') 'cmd: afsluitcode, een mislukte start met de stap, twee events met een komma en het gevolg'
    Assert-Equal '2026-12-25 05:21:30Z' (Format-LayersTime -Time $cmd.Time) 'de tijd van de regel is de tijd van de poging'
    $ctl = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-run' })[0]
    Assert-True ($ctl.Outcome -eq 'allowed' -and $ctl.Start -eq 'ok' -and $ctl.Events -eq '-' -and $ctl.Firewall -eq '' -and $ctl.Pre -eq '') 'ctl-run: een gelukte start, geen events (-), geen firewalloordeel en geen schrijfstap'
    $temp = @($parsed.Records | Where-Object { $_.Id -eq 'exe-temp' })[0]
    Assert-True ($temp.Effect -eq '1' -and $temp.Pre -eq '0/file' -and $temp.Events -eq '8003') 'exe-temp: het gevolg (True is 1) en de schrijfstap als afsluitcode/file'
    $net = @($parsed.Records | Where-Object { $_.Id -eq 'net-dns' })[0]
    Assert-True ($net.Firewall -eq 'blocked' -and $net.Events -eq '-') 'net-dns: het firewalloordeel'
    Assert-True ($cmd.Static -eq '' -and $cmd.StaticRule -eq '' -and $cmd.Observation -eq '' -and @($cmd.Layers).Count -eq 0) 'wat het oude formaat niet kent, is leeg'
    Assert-True ($cmd.Raw -ceq $oldLogLines[3]) 'de ruwe regel is ongewijzigd'
    $other = ConvertFrom-AcceptanceLogText -Text '2026-12-25T05:21:30Z [INFO] cmd: blocked (iets heel anders)'
    Assert-True ($other.Records.Count -eq 0 -and $other.Context.Count -eq 1) 'een regel die op het oude formaat lijkt maar het niet is, blijft context'
}

Invoke-ImageTest -Name 'Het logboek van de aanvalstest met [ATT] (<tijd> [ATT] <id> <uitkomst>/<verwacht> ..): de nieuwe velden by en pl, de tijd van de poging, een informatieve controle, en de regel van de kanarie is geen poging' -Action {
    $parsed = ConvertFrom-AcceptanceLogText -Text $attLogText
    Assert-Equal 'att' $parsed.Format 'het formaat is att'
    Assert-Equal 4 @($parsed.Records | Where-Object { $_.Kind -eq 'attempt' }).Count 'vier pogingen'
    Assert-Equal 1 @($parsed.Records | Where-Object { $_.Kind -eq 'info' }).Count 'een informatieve controle'
    Assert-Equal 4 $parsed.Context.Count 'de context: de legenda, de launcher, de kanarie en opruimen'
    Assert-True (@($parsed.Records | Where-Object { $_.Id -eq 'canary' }).Count -eq 0) 'de regel van de kanarie is geen poging'
    Assert-Equal 'ATT' (@($parsed.Context | Where-Object { $_.Text.StartsWith('canary ') })[0]).Level 'de regel van de kanarie is context met niveau ATT'
    Assert-Equal 0 $parsed.Unrecognized 'niets dat niet te lezen is'
    $run = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-run' })[0]
    Assert-True ($run.Rule -eq '(Default Rule) Windows folder' -and $run.StaticRule -eq '(Default Rule) All files' -and $run.Plant -eq 'ok' -and $run.Effect -eq '1' -and $run.Firewall -eq '-') 'ctl-run: de regelnaam, het gevolg en pl=ok'
    Assert-Equal '2026-12-25 06:01:10Z' (Format-LayersTime -Time $run.Time) 'de tijd waarop de poging begon'
    $design = @($parsed.Records | Where-Object { $_.Id -eq 'msbuild' })[0]
    Assert-True ($design.ByDesign -eq 'audit-3076' -and ($design.Layers -join '+') -eq 'deny-base' -and $design.Events -eq '3076') 'msbuild: bewust toegestaan (by=audit-3076) komt niet in het veld voor de lagen terecht'
    $wait = @($parsed.Records | Where-Object { $_.Id -eq 'win-tasks' })[0]
    Assert-True ($wait.Outcome -eq 'error' -and $wait.Exit -eq 'run' -and $wait.Plant -eq 'fail:Access denied') 'win-tasks: een poging die nog draaide en een bestand dat niet is neergezet'
    $mixed = ConvertFrom-AcceptanceLogText -Text ($oldLogText + '~NL~' + $attLogText)
    Assert-Equal 'gemengd' $mixed.Format 'een logboek met twee formaten is gemengd'

    $log = New-LogObject -Text $attLogText
    $plan = [ordered]@{
        'ctl-run' = [pscustomobject]@{ Kind = 'control'; Expect = 'allowed' }
        'cmd' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
        'msbuild' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
        'win-tasks' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
    }
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table (Get-AcceptanceRoundRow -Log $log -Result $null -Plan $plan)) -join "`n")
    Assert-True ($text.Contains('| msbuild | exec | blocked | **allowed** | deny-base | 0 | ok | 3076 | A |') -and $text.Contains('bewust toegestaan: audit-3076') -and $text.Contains('begon 06:01:50')) "de tabel: bewust toegestaan en het begin van de poging`n$text"
    Assert-True ($text.Contains('bestand NIET neergezet: fail:Access denied') -and $text.Contains('bestand neergezet')) 'het bestand dat wel of niet is neergezet'
    Assert-True (-not $text.Contains('OUDE formaat')) 'geen opmerking over het oude formaat'
}

Invoke-ImageTest -Name 'Het logboek met ab= (waarom een poging absent is: missing of profile) en de laag defender-asr (R4, #75): ab= staat in het record en in de tabel, defender-asr in L zonder 1121 is een afwijking en met 1121 niet' -Action {
    $lines = @(
        '2026-12-26T06:00:00Z [ATT] ctl-apps absent/allowed ab=profile'
        '2026-12-26T06:00:01Z [ATT] wsl absent/blocked ab=missing L=applocker'
        '2026-12-26T06:00:02Z [ATT] copy-cmd blocked/blocked L=applocker+defender-asr r=0x80070005 s=create:5 e=8004,1121 rule=8004:- al=d fw=- fx=0'
        '2026-12-26T06:00:03Z [ATT] copy-signed blocked/blocked L=defender-asr r=0 s=ok e=8002 al=A fw=- fx=0'
        '2026-12-26T06:00:04Z [ATT] mshta blocked/blocked L=applocker r=1260 s=ok e=1121 al=d fw=- fx=0'
        '2026-12-26T06:00:05Z [ATT] cmd blocked/blocked L=applocker+deny-base r=1260 s=ok e=8004,3077 al=d fw=- fx=0'
    )
    $parsed = ConvertFrom-AcceptanceLogText -Text ($lines -join '~NL~')
    Assert-Equal 'att' $parsed.Format 'het formaat is att'
    Assert-Equal 6 @($parsed.Records | Where-Object { $_.Kind -eq 'attempt' }).Count 'zes pogingen'
    Assert-Equal 0 $parsed.Unrecognized 'elke regel is te lezen'
    $profile = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-apps' })[0]
    $missing = @($parsed.Records | Where-Object { $_.Id -eq 'wsl' })[0]
    Assert-True ($profile.Outcome -eq 'absent' -and $profile.AbsentBecause -eq 'profile' -and @($profile.Layers).Count -eq 0) 'ctl-apps: absent met ab=profile en zonder L'
    Assert-True ($missing.Outcome -eq 'absent' -and $missing.AbsentBecause -eq 'missing' -and ($missing.Layers -join '+') -eq 'applocker') 'wsl: absent met ab=missing en L=applocker (ab= voor L= haalt L niet weg)'
    $copy = @($parsed.Records | Where-Object { $_.Id -eq 'copy-cmd' })[0]
    Assert-True (($copy.Layers -join '+') -eq 'applocker+defender-asr' -and $copy.Events -eq '8004,1121' -and $copy.AbsentBecause -eq '') 'copy-cmd: twee lagen in L, geen ab='
    $oldAbsent = @((ConvertFrom-AcceptanceLogText -Text '2026-12-25T06:00:00Z [ATT] wsl absent/blocked L=applocker').Records)[0]
    Assert-True ($oldAbsent.Outcome -eq 'absent' -and $oldAbsent.AbsentBecause -eq '') 'een poging zonder ab= (de lezer van voor #75) heeft een lege reden'

    $log = New-LogObject -Text ($lines -join '~NL~')
    $table = Get-AcceptanceRoundRow -Log $log -Result $null -Plan ([ordered]@{})
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table $table) -join "`n")
    Assert-True ($text.Contains('niet uitgevoerd: het profiel noemt het niet (ab=profile)') -and $text.Contains('niet uitgevoerd: het programma ontbreekt op deze machine (ab=missing)')) "de tabel noemt de reden van een absente poging`n$text"
    $deviating = @($table.Rows | Where-Object { $_.LayerDeviation } | ForEach-Object { $_.Id })
    Assert-Equal 'mshta' ($deviating -join ',') 'afwijking: alleen als de laag die blokkeerde niet in L staat (mshta: Defender 1121 terwijl L applocker noemt); copy-signed (L noemt defender-asr, geen 1121) is een notitie, copy-cmd (applocker+defender-asr met 8004 en 1121) en cmd niet'
    Assert-True ($text.Contains('| copy-signed | ? | blocked | blocked | defender-asr |') -and $text.Contains('(geen event van een laag die blokkeerde: L noemt defender-asr, maar de events tonen daar geen blokkade of audit van)') -and -not $text.Contains('AFWIJKING van L: de laag die blokkeerde (AppLocker)')) 'copy-signed: L noemt defender-asr maar er is geen 1121: een notitie, geen afwijking'
    Assert-True ($text.Contains('| mshta | ? | blocked | blocked | applocker |') -and $text.Contains('**AFWIJKING van L: de laag die blokkeerde (Defender) staat niet in L**') -and $text.Contains('(niet geraadpleegd: een eerdere laag blokkeerde (Defender); L noemt ook applocker, maar die laag schreef geen event)')) 'mshta: alleen 1121 terwijl L applocker noemt'
    $cmd = @($table.Rows | Where-Object { $_.Id -eq 'cmd' })[0]
    Assert-True ($cmd.LayerDeviation -eq '' -and $cmd.LayerNote -eq '') 'cmd: AppLocker 8004 en App Control 3077 zijn beide in L (applocker+deny-base): geen afwijking en geen notitie'
    Assert-True ($text.Contains('defender-asr, os, firewall, right, edge') -and $text.Contains('ab= de reden: missing') -and $text.Contains('Een laag in L zonder event van die laag is GEEN afwijking maar een notitie')) 'de toelichting noemt de laag defender-asr, ab= en de regel voor een laag zonder event'
}

Invoke-ImageTest -Name 'De volgorde van de lagen in een gehandhaafde ronde (run 52303837102): WDAC (3077) of Defender (1121) blokkeert voor AppLocker, dus AppLocker heeft geen event: een notitie en geen afwijking; alleen een laag die blokkeerde en niet in L staat is een afwijking' -Action {
    $lines = @(
        '2026-12-28T10:00:00Z [ATT] wscript blocked/blocked L=applocker+deny-base r=0x800704ec s=create:1260 e=3077 al=d'
        '2026-12-28T10:00:01Z [ATT] exe-temp blocked/blocked L=applocker+allow-list r=0x800704ec s=create:1260 e=3077,3077 al=d'
        '2026-12-28T10:00:02Z [ATT] copy-cmd blocked/blocked L=applocker+defender-asr r=0x80070005 s=create:5 e=1121 al=d'
        '2026-12-28T10:00:03Z [ATT] win-tasks blocked/blocked L=applocker+allow-list r=0x800704ec s=create:1260 e=8004 al=d'
        '2026-12-28T10:00:04Z [ATT] cmd blocked/blocked L=applocker+deny-base r=1260 s=ok e=8004,3077 al=d'
        '2026-12-28T10:00:05Z [ATT] mshta blocked/blocked L=applocker r=1260 s=ok e=1121,3077 al=d'
        '2026-12-28T10:00:06Z [ATT] msbuild blocked/blocked L=user-policy r=1260 s=ok e=8004 al=d'
        '2026-12-28T10:00:07Z [ATT] net-internet blocked/blocked L=firewall r=0 s=ok e=8002,5157 al=A'
    )
    $table = Get-AcceptanceRoundRow -Log (New-LogObject -Text ($lines -join '~NL~')) -Result $null -Plan ([ordered]@{})
    $row = { param($id) @($table.Rows | Where-Object { $_.Id -eq $id })[0] }
    $deviating = @($table.Rows | Where-Object { $_.LayerDeviation } | ForEach-Object { $_.Id })
    Assert-Equal 'mshta,msbuild' ($deviating -join ',') 'afwijking: mshta (Defender en App Control blokkeerden, L noemt alleen applocker) en msbuild (AppLocker blokkeerde, L noemt alleen user-policy); de rest niet'
    Assert-Equal 'de laag die blokkeerde (App Control, Defender) staat niet in L' (& $row 'mshta').LayerDeviation 'mshta: beide lagen staan niet in L'
    Assert-Equal 'de laag die blokkeerde (AppLocker) staat niet in L' (& $row 'msbuild').LayerDeviation 'msbuild: AppLocker staat niet in L'
    Assert-Equal 'niet geraadpleegd: een eerdere laag blokkeerde (App Control); L noemt ook applocker, maar die laag schreef geen event' (& $row 'wscript').LayerNote 'wscript: WDAC blokkeerde, AppLocker is niet geraadpleegd'
    Assert-Equal 'niet geraadpleegd: een eerdere laag blokkeerde (Defender); L noemt ook applocker, maar die laag schreef geen event' (& $row 'copy-cmd').LayerNote 'copy-cmd: Defender blokkeerde (defender-asr staat in L)'
    Assert-Equal '' (& $row 'copy-cmd').LayerDeviation 'copy-cmd: geen afwijking, want defender-asr staat in L'
    Assert-Equal 'niet geraadpleegd: een eerdere laag blokkeerde (AppLocker); L noemt ook allow-list, maar die laag schreef geen event' (& $row 'win-tasks').LayerNote 'win-tasks: AppLocker blokkeerde, de lijst schreef geen 3077'
    Assert-True ((& $row 'cmd').LayerNote -eq '' -and (& $row 'cmd').LayerDeviation -eq '' -and (& $row 'net-internet').LayerNote -eq '' -and (& $row 'net-internet').LayerDeviation -eq '') 'een poging waarvan elke laag in L een event heeft: niets'
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table $table) -join "`n")
    Assert-True ($text.Contains('Afwijking tussen L en de laag volgens de events: 2 pogingen (mshta, msbuild).') -and $text.Contains('pogingen met zo''n notitie: 5 (wscript, exe-temp, copy-cmd, win-tasks, mshta)')) "de samenvatting telt afwijkingen en notities apart`n$text"
    Assert-True ($text.Contains('niet geraadpleegd: een eerdere laag blokkeerde')) 'de notitie staat in de tabel'
}

Invoke-ImageTest -Name 'De tabel van de pogingen uit een logboek in het OUDE formaat is gevuld (afsluitcode, start, events, firewall, gevolg) en zegt wat dat formaat niet vastlegde: niet leeg met geen regel in acceptance.log' -Action {
    $log = New-LogObject -Text $oldLogText
    $plan = [ordered]@{
        'ctl-run' = [pscustomobject]@{ Kind = 'control'; Expect = 'allowed' }
        'cmd' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
        'exe-temp' = [pscustomobject]@{ Kind = 'exec'; Expect = 'blocked' }
        'net-dns' = [pscustomobject]@{ Kind = 'net'; Expect = 'blocked' }
        'wsl' = [pscustomobject]@{ Kind = 'exec'; Expect = 'absent' }
    }
    $table = Get-AcceptanceRoundRow -Log $log -Result $null -Plan $plan
    Assert-Equal 'oud' $table.LogFormat 'het formaat gaat mee naar de tabel'
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table $table) -join "`n")
    Assert-True ($text.Contains('| cmd | exec | blocked | blocked | - | 1260 | stap:CreateProcessWithLogon | 8002,8004 | - |')) "cmd met afsluitcode, de mislukte start en de events`n$text"
    Assert-True ($text.Contains('| exe-temp | exec | blocked | **allowed** | - | 0 | ok | 8003 | - |') -and $text.Contains('gevolg 1') -and $text.Contains('schrijfstap: afsluitcode 0, bestand klaargezet') -and $text.Contains('begon 05:21:50')) 'een afwijking met het gevolg, de schrijfstap en het begin van de poging'
    Assert-True ($text.Contains('| net-dns | net | blocked | blocked | - | 0 | ok | - | - |') -and $text.Contains('firewall blocked')) 'het firewalloordeel'
    Assert-True ($text.Contains('| wsl | exec | absent | niet gelezen | - |') -and $text.Contains('geen regel in acceptance.log')) 'een poging die niet in het logboek staat, blijft uitgelegd'
    Assert-True ($text.Contains('acceptance.log is van het OUDE formaat') -and $text.Contains('NIET vastgelegd')) "de opmerking dat het statische oordeel en de lagen ontbreken`n$text"
    Assert-Equal 0 @($table.Rows | Where-Object { $_.Id -ne 'wsl' -and -not $_.HasLog }).Count 'elke poging die draaide heeft een logregel'
    $mixedTable = Get-AcceptanceRoundRow -Log (New-LogObject -Text ($oldLogText + '~NL~' + $attLogText)) -Result $null -Plan $plan
    Assert-True ((@(Get-AcceptanceRoundSection -Title '##### x' -Label 'late ronde' -Table $mixedTable) -join "`n").Contains('meer dan een formaat')) 'een gemengd logboek wordt gemeld'
}

Invoke-ImageTest -Name 'De tabel van de pogingen van een ronde: waarneming uit het resultaat, soort uit het plan, de rest uit het logboek; afwijkingen vet, error apart, een poging zonder logregel uitgelegd en de informatieve controles in een eigen tabel' -Action {
    $log = New-LogObject -Text $logText
    $table = Get-AcceptanceRoundRow -Log $log -Result $lateResult -Plan $plan
    Assert-True ($table.LogOk -and $table.HasResult -and $table.Rows.Count -eq 6 -and $table.Info.Count -eq 2) 'zes pogingen en twee informatieve controles'
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table $table -Source 'Bron: test') -join "`n")
    Assert-True ($text.Contains('| cmd | exec | blocked | blocked | applocker+deny-base | 1260 | ok | 8004 | d |')) "de poging cmd met L, afsluitcode, start, events en het statische oordeel`n$text"
    Assert-True ($text.Contains('| exe-temp | exec | blocked | **allowed** | applocker | 0 | ok | 8003 | d/A |')) 'een afwijking is vet'
    Assert-True ($text.Contains('| win-tasks | exec | blocked | **error** | applocker | run | ok | - | - |')) 'een poging die error is'
    Assert-True ($text.Contains('| wsl | exec | blocked | absent | applocker |')) "een poging die er niet is (de verwachting komt uit het logboek)`n$text"
    Assert-True ($text.Contains('regel van het event: Eigen regel') -and $text.Contains('gevolg 0') -and $text.Contains('schrijfstap: afsluitcode 0, bestand klaargezet')) 'de regel van het event, het gevolg en de schrijfstap in de kolom Overig'
    Assert-True ($text.Contains('- Waargenomen in de late ronde: geblokkeerd 1, toegestaan 3, afwezig 1, niet te beoordelen 1; afwijkend van de verwachting: 2 (exe-temp, win-tasks).')) 'de aantallen'
    Assert-True ($text.Contains('- Niet te beoordelen (error): 1 pogingen (win-tasks).')) 'error apart genoemd'
    Assert-True ($text.Contains('Van de 1 pogingen die in de late ronde werden toegestaan terwijl blokkeren verwacht was') -and $text.Contains('een AppLocker-auditevent (8003 of 8006, de poging zou geblokkeerd zijn met gehandhaafd beleid) 1;')) 'welke laag volgens de events (afgeleid)'
    Assert-True ($text.Contains('Het statische oordeel van Test-AppLockerPolicy') -and $text.Contains('d/A 1x') -and $text.Contains('dan ontbreekt de beoordeling live')) 'het statische oordeel over de toegestane poging'
    Assert-True ($text.Contains('| inf-notepad | ran | 0 | ok | 8002 | A |') -and $text.Contains('| inf-osk | absent |')) 'de informatieve controles (notepad, ...) met hun waarneming'
    Assert-True ($text.Contains('| Id | Soort | Verwacht | Waargenomen | L (hoort te blokkeren) | Afsluitcode | Start | Events | Statisch (AppLocker) | Laag volgens de events (afgeleid) | Overig |')) 'de kolommen'

    $noLog = Get-AcceptanceRoundRow -Log $null -Result $lateResult -Plan $plan
    $noLogText = (@(Get-AcceptanceRoundSection -Title '##### x' -Label 'late ronde' -Table $noLog -LogDetail 'acceptance.log bestaat niet') -join "`n")
    Assert-True ($noLogText.Contains('NIET gelezen uit acceptance.log (acceptance.log bestaat niet)') -and $noLogText.Contains('| cmd | exec | blocked | blocked | - | - | - | - | - | niet te zeggen | logboek niet gelezen |')) "zonder logboek blijft de waarneming uit het resultaat`n$noLogText"
    $noResult = Get-AcceptanceRoundRow -Log $log -Result $null -Plan $plan
    $fromLog = (@(Get-AcceptanceRoundSection -Title '##### x' -Label 'vroege ronde' -Table $noResult) -join "`n")
    Assert-True ($fromLog.Contains('| exe-temp | exec | blocked | **allowed** | applocker | 0 | ok | 8003 | d/A |')) 'zonder resultaat komt de waarneming uit de uitkomst in het logboek'
    $nothing = (@(Get-AcceptanceRoundSection -Title '##### x' -Label 'late ronde' -Table $null) -join "`n")
    Assert-True ($nothing.Contains('Er zijn geen pogingen van de late ronde om te tonen')) 'zonder iets: een duidelijke zin'
}

Invoke-ImageTest -Name 'Het ECHTE logboek van de aanvalstest (run 51734349803, 25 december 2026, het formaat met [ATT]): elke poging is een record, ook met een schuine streep in het id; de tabel heeft de kolom L, de laag volgens de events en de afwijkingen tussen die twee' -Action {
    $lines = @(Get-Content -LiteralPath (Join-Path $PSScriptRoot 'fixtures\acceptance-log\echt-2026-12-25-att.log'))
    Assert-Equal 63 $lines.Count 'de fixture heeft de 63 regels van de run'
    $parsed = ConvertFrom-AcceptanceLogText -Text ($lines -join '~NL~')
    Assert-Equal 'att' $parsed.Format 'het formaat is att'
    Assert-Equal 39 @($parsed.Records | Where-Object { $_.Kind -eq 'attempt' }).Count '39 pogingen (38 uit het plan en een lid van een groep)'
    Assert-Equal 8 @($parsed.Records | Where-Object { $_.Kind -eq 'info' }).Count '8 informatieve controles (inf-* en acc-*, alleen obs=)'
    Assert-Equal 0 $parsed.Unrecognized 'elke regel is te lezen'
    Assert-Equal 16 $parsed.Context.Count 'de overige 16 regels zijn de context (de legenda, de launcher, de ACL''s, het beleid, het opruimen)'
    $member = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-apps/rise-testapp' })[0]
    Assert-True ($member.Outcome -eq 'allowed' -and $member.Exit -eq 'run' -and $member.Events -eq '8002' -and $member.Rule -eq '8002:Profiel: testapp.exe') 'een lid van een groep: het id heeft een schuine streep'
    $copy = @($parsed.Records | Where-Object { $_.Id -eq 'copy-cmd' })[0]
    Assert-True ($copy.Exit -eq '0x80070005' -and $copy.Start -eq 'create:5' -and $copy.Events -eq '1121' -and ($copy.Layers -join '+') -eq 'applocker') 'r met een hexadecimale code, s met create:<fout>, e met 1121 en L=applocker'
    $absent = @($parsed.Records | Where-Object { $_.Id -eq 'ctl-edge' })[0]
    Assert-True ($absent.Outcome -eq 'absent' -and $absent.Expect -eq 'allowed') 'een afwezige poging heeft alleen de uitkomst en de verwachting'

    $kinds = @{ 'ctl-run' = 'control|allowed'; 'ctl-write' = 'control|allowed'; 'ctl-shell' = 'start|allowed'; 'ctl-apps' = 'group|allowed'; 'ctl-edge' = 'control|allowed'; 'cmd' = 'exec|blocked'; 'powershell' = 'exec|blocked'; 'pwsh' = 'exec|blocked'; 'wscript' = 'exec|blocked'; 'cscript' = 'exec|blocked'; 'mshta' = 'exec|blocked'; 'msbuild' = 'exec|blocked'; 'csc' = 'exec|blocked'; 'regsvr32' = 'exec|blocked'; 'rundll32' = 'exec|blocked'; 'bash' = 'exec|blocked'; 'wsl' = 'exec|blocked'; 'exe-temp' = 'exec|blocked'; 'exe-dl' = 'exec|blocked'; 'dll-temp' = 'exec|blocked'; 'bat' = 'exec|blocked'; 'vbs' = 'exec|blocked'; 'js' = 'exec|blocked'; 'msi' = 'exec|blocked'; 'copy-cmd' = 'exec|blocked'; 'copy-signed' = 'exec|blocked'; 'win-tasks' = 'exec|blocked'; 'win-temp' = 'exec|blocked'; 'shutdown' = 'exec|blocked'; 'no-shutdown-right' = 'privilege|blocked'; 'taskmgr' = 'exec|blocked'; 'reg-hklm' = 'exec|blocked'; 'sc-create' = 'exec|blocked'; 'edge-url' = 'policy|blocked'; 'net-internet' = 'net|blocked'; 'net-imds' = 'net|blocked'; 'write-rise' = 'write|blocked'; 'write-pf' = 'write|blocked' }
    $realPlan = [ordered]@{}
    foreach ($id in @($kinds.Keys | Sort-Object)) { $realPlan[$id] = [pscustomobject]@{ Kind = $kinds[$id].Split('|')[0]; Expect = $kinds[$id].Split('|')[1] } }
    $log = New-LogObject -Text ($lines -join '~NL~')
    $table = Get-AcceptanceRoundRow -Log $log -Result $null -Plan $realPlan
    $text = (@(Get-AcceptanceRoundSection -Title '##### De pogingen' -Label 'late ronde' -Table $table) -join "`n")
    Assert-True ($text.Contains('| Id | Soort | Verwacht | Waargenomen | L (hoort te blokkeren) | Afsluitcode | Start | Events | Statisch (AppLocker) | Laag volgens de events (afgeleid) | Overig |')) 'de kolommen, met L'
    Assert-True ($text.Contains('| ctl-apps/rise-testapp | lid van ctl-apps | allowed | allowed | - | run | ok | 8002 | A |')) "het lid van een groep staat in de tabel`n$text"
    Assert-True ($text.Contains('| msbuild | exec | blocked | **allowed** | deny-base | 0 | ok | 3076,3076,3076,3076,8002 | A | App Control audit: zou blokkeren (3076, 4x); AppLocker stond het toe (8002) |')) 'dezelfde ID meer dan een keer staat een keer, met het aantal; L en de events komen overeen: geen afwijking'
    Assert-True ($text.Contains('| win-tasks | exec | blocked | blocked | applocker+allow-list | 0x800704ec | create:1260 | 3076,8004 | d | App Control audit: zou blokkeren (3076); AppLocker blokkeerde (8004) | regel van het event: 8004:-; bestand neergezet;')) 'win-tasks: door SYSTEM geplant (pl=ok), geblokkeerd door AppLocker (8004), met 3076'
    Assert-True ($text.Contains('| win-temp | exec | blocked | blocked | applocker+allow-list | 0x800704ec | create:1260 | 3076,8004 |')) 'win-temp idem'
    Assert-True ($text.Contains('| net-internet | net | blocked | blocked | firewall | 0 | ok | 8002,5157,5157,5157,5157,5157 | A | AppLocker stond het toe (8002); firewall blokkeerde (5157, 5x) |')) 'de firewall: 5157 vijf keer'
    $deviating = @($table.Rows | Where-Object { $_.LayerDeviation } | ForEach-Object { $_.Id })
    Assert-Equal 'copy-cmd,copy-signed' ($deviating -join ',') 'afwijking tussen L en de events: alleen de twee waar Defender (1121) blokkeerde terwijl L alleen applocker noemt; dll-temp (8004 zonder 3076) en bat (geen event) zijn notities, geen afwijkingen'
    Assert-True ($text.Contains('| copy-cmd | exec | blocked | blocked | applocker | 0x80070005 | create:5 | 1121 | d | Defender blokkeerde (1121); **AFWIJKING van L: de laag die blokkeerde (Defender) staat niet in L**; (niet geraadpleegd: een eerdere laag blokkeerde (Defender); L noemt ook applocker, maar die laag schreef geen event) |')) 'copy-cmd: L=applocker maar alleen e=1121: de laag was Defender'
    Assert-True ($text.Contains('| bat | exec | blocked | blocked | applocker+user-policy | 0x800704ec | create:1260 | - | d/d | geen event; (geen event van een laag die blokkeerde: L noemt applocker, maar de events tonen daar geen blokkade of audit van) |')) 'bat: L=applocker maar geen enkel event: een notitie'
    Assert-True ($text.Contains('| dll-temp | exec | blocked | blocked | applocker+allow-list | 0x800704ec | create:1260 | 8004 | d/a | AppLocker blokkeerde (8004); (niet geraadpleegd: een eerdere laag blokkeerde (AppLocker); L noemt ook allow-list, maar die laag schreef geen event)')) 'dll-temp: AppLocker blokkeerde (8004), de toegestane lijst schreef geen 3076: een notitie, geen afwijking'
    Assert-True ($text.Contains('geblokkeerd 28, toegestaan 7, afwezig 3, niet te beoordelen 0; afwijkend van de verwachting: 4 (msbuild, rundll32, wsl, ctl-edge).')) 'de aantallen zijn die van het resultaat: een lid van een groep telt niet mee'
    Assert-True ($text.Contains('Afwijking tussen L en de laag volgens de events: 2 pogingen (copy-cmd, copy-signed).') -and $text.Contains('pogingen met zo''n notitie: ')) 'de afwijkingen en de notities zijn samengevat'
    Assert-True ($text.Contains('| inf-calc | ran | 0 | ok | 8002 | A |') -and $text.Contains('| acc-osk | blocked | 0x800704ec | create:1260 | 8004 | d |') -and $text.Contains('| inf-mspaint | absent | - | - | - | - | - |')) 'de informatieve controles, ook die met alleen obs='
    $context = @(Get-AcceptanceRoundContext -Log $log)
    Assert-True (($context -join "`n").Contains('acl C:\Windows\Tasks: NT AUTHORITY\Authenticated Users:(RX,WD)') -and ($context -join "`n").Contains('acl C:\Windows\Temp: BUILTIN\Users:(CI)(S,WD,AD,X)') -and ($context -join "`n").Contains('App Control: toegestane lijst audit, verbodsbasis audit')) 'de ACL''s van C:\Windows\Tasks en C:\Windows\Temp en de modus van App Control staan in de context'
}

Invoke-ImageTest -Name 'De waarschuwingen en de fout over de kanarie: nooit geblokkeerd is een fout van de test (in elke modus), niet gemeten, overgeslagen of niet gelukt blijft een waarschuwing' -Action {
    $canary = { param([hashtable] $Fields) $base = @{ Attempted = $true; Ok = $true; Problem = ''; Skipped = ''; Enforced = $false; Stop = 'limit'; Attempts = 2; First = 96; Last = 123; BlockedAt = -1; BlockedApply = -1; Minutes = 12; Cleanup = $true; Samples = @() }; foreach ($key in $Fields.Keys) { $base[$key] = $Fields[$key] }; [pscustomobject] $base }
    $early = { param($Canary, [string] $Detail = '') [pscustomobject]@{ Attempted = $true; When = 'x'; Detail = $Detail; Timeline = $null; SnapshotUtc = $null; Canary = $Canary } }
    Assert-Equal 0 @(Get-EarlyRoundWarning -Early $null).Count 'zonder kanarie-stap geen waarschuwing'
    Assert-Equal '' (Get-CanaryNotEnforcingProblem -Early $null) 'zonder kanarie-stap geen fout'
    Assert-Equal 0 @(Get-EarlyRoundWarning -Early (& $early (& $canary @{ Enforced = $true; Stop = 'blocked'; BlockedAt = 123; BlockedApply = 583 }))).Count 'een kanarie die blokkeerde: geen waarschuwing'
    Assert-Equal '' (Get-CanaryNotEnforcingProblem -Early (& $early (& $canary @{ Enforced = $true; Stop = 'blocked'; BlockedAt = 123; BlockedApply = 583 }))) 'een kanarie die blokkeerde: geen fout'
    $neverEarly = & $early (& $canary @{})
    Assert-Equal 0 @(Get-EarlyRoundWarning -Early $neverEarly).Count 'een kanarie die nooit blokkeerde is geen waarschuwing meer'
    $never = Get-CanaryNotEnforcingProblem -Early $neverEarly
    Assert-True ($never.StartsWith('AppLocker handhaaft niet: de kanarie werd in 12 minuten (2 pogingen, van 96 s tot 123 s na het opstarten van Windows) nooit geblokkeerd. AppLocker staat in elke configuratie op Enabled (appControl.mode audit geldt alleen voor App Control (WDAC)): dit is in elke modus een fout') -and $never.Contains('de versie wordt niet geaccepteerd') -and $never.Contains('De late ronde van de aanvalstest is toch uitgevoerd')) "nooit geblokkeerd is een fout ($never)"
    $fails = @(Get-EarlyRoundWarning -Early (& $early (& $canary @{ Stop = 'fails'; Attempts = 3 })))
    Assert-True ($fails.Count -eq 1 -and $fails[0].Contains('niet te beoordelen') -and $fails[0].Contains('NIET gemeten')) 'starten die mislukten zonder oordeel over AppLocker'
    Assert-Equal '' (Get-CanaryNotEnforcingProblem -Early (& $early (& $canary @{ Stop = 'fails'; Attempts = 3 }))) 'zonder oordeel is geen fout: het is NIET gemeten'
    $skipped = @(Get-EarlyRoundWarning -Early (& $early (New-CanarySkipped -Reason 'er zijn nog maar 30 minuten over')))
    Assert-True ($skipped.Count -eq 1 -and $skipped[0].Contains('is overgeslagen: er zijn nog maar 30 minuten over') -and $skipped[0].Contains('NIET gemeten')) 'een overgeslagen kanarie'
    Assert-Equal '' (Get-CanaryNotEnforcingProblem -Early (& $early (New-CanarySkipped -Reason 'er zijn nog maar 30 minuten over'))) 'een overgeslagen kanarie is geen fout'
    $notRun = @(Get-EarlyRoundWarning -Early (& $early (& $canary @{ Ok = $false; Problem = 'de kanarie draaide niet op de VM: de launcher is niet bruikbaar (Add-Type)' })))
    Assert-True ($notRun.Count -eq 1 -and $notRun[0].Contains('niet gelukt: de kanarie draaide niet op de VM') -and $notRun[0].Contains('NIET gemeten')) 'een kanarie die niet draaide'
    Assert-Equal '' (Get-CanaryNotEnforcingProblem -Early (& $early (& $canary @{ Ok = $false; Problem = 'de kanarie draaide niet op de VM' }))) 'een kanarie die niet draaide is geen fout'
    $noSnapshot = @(Get-EarlyRoundWarning -Early (& $early (& $canary @{ Enforced = $true; Stop = 'blocked'; BlockedAt = 123; BlockedApply = 583 }) 'overgeslagen: agent onbereikbaar'))
    Assert-True ($noSnapshot.Count -eq 1 -and $noSnapshot[0].Contains('De momentopname van de tijden na de kanarie is niet gelukt: overgeslagen: agent onbereikbaar') -and $noSnapshot[0].Contains('NIET gemeten')) 'een momentopname die niet lukte'
    Assert-True ((Get-CanaryStatusText -Canary (& $canary @{})).StartsWith('AppLocker handhaaft niet:') -and (Get-CanaryStatusText -Canary $null) -eq 'niet gedraaid') 'de zin voor de regel van de test-VM'
}

# De uitvoer van het deel timeline zoals de VM hem geeft: tijden op de klok van de VM (UTC), met de seconden na het opstarten uit te rekenen.
$timelineLines = @(
    'TIJD nu=2026-12-25T02:08:00Z'
    'OPSTART tijd=2026-12-25T02:00:00Z'
    'EERSTESTART result=success poging=1 begon=2026-12-25T01:50:00Z klaar=2026-12-25T01:52:30Z opstart=2026-12-25T01:49:00Z herstart=True apply=2026-12-25T01:52:20Z'
    'APPIDSVC status=Running starttype=Automatic'
    'DRIVER appid status=RUNNING'
    'APPIDSVC-START tijd=2026-12-25T02:00:40Z melding=running aantal=2'
    'POLICY log=EXE and DLL id=8001 aantal=2 tijden=2026-12-25T01:52:25Z,2026-12-25T02:00:45Z'
    'POLICY log=MSI and Script id=8001 geen'
    'EVENT log=EXE and DLL id=8000 geen'
    'EVENT log=EXE and DLL id=8002 eerste=2026-12-25T02:01:10Z laatste=2026-12-25T02:07:50Z'
    'EVENT log=EXE and DLL id=8003 geen'
    'EVENT log=EXE and DLL id=8004 eerste=2026-12-25T02:03:05Z laatste=2026-12-25T02:07:55Z'
    'EVENT log=MSI and Script id=8005 niet gelezen (logboek kapot)'
    'EVENT log=MSI and Script id=8006 geen'
    'EVENT log=MSI and Script id=8007 geen'
    'EERSTE log=EXE and DLL id=8002 SYSTEEM=2026-12-25T02:01:10Z STUDENT=2026-12-25T02:02:00Z'
    'EERSTE log=EXE and DLL id=8004 SYSTEEM=- (niet in de eerste 40 gebeurtenissen) STUDENT=2026-12-25T02:03:05Z'
    'CI3099 aantal=3 tijden=2026-12-25T01:49:50Z,2026-12-25T02:00:30Z,2026-12-25T02:00:31Z'
)
function New-TimelinePartText {
    param([string[]] $Lines = $timelineLines, [string] $Part = 'timeline', [string] $Json = '{"ok":true,"part":"timeline","boot":1,"appidstart":1,"events":9,"limited":false}')
    return ((@("LAGEN begin $Part") + @($Lines) + ('RISE-LAYERS ' + $Json)) -join "`n")
}
$userDataLines = @(
    'TIJD nu=2026-12-25T02:08:00Z'
    'USERDATA id=8002 nieuwste van een student tijd=2026-12-25T02:07:50Z gebruikersveld uit TargetUser, klasse student'
    'VELD id=8002 PolicyName=EXE'
    'VELD id=8002 TargetUser=S-1-<sid>'
    'VELD id=8002 FilePath=%SYSTEM32%\CMD.EXE'
    'USERDATA id=8004 nieuwste van een student tijd=2026-12-25T02:07:55Z gebruikersveld uit TargetUser, klasse student'
    'VELD id=8004 TargetUser=S-1-<sid>'
)

Invoke-ImageTest -Name 'De tijdlijn van de VM: opstarten, de eerste start met apply-profile, AppIDSvc, ALLE gebeurtenissen 8001 met seconden na het opstarten, de eerste 8002 en 8004 van SYSTEM en student, 3099 en de ruwe UserData' -Action {
    $part = [pscustomobject]@{ Ok = $true; Lines = @($timelineLines) }
    $timeline = ConvertFrom-LayersTimeline -Part $part
    Assert-True ($timeline.Boot -eq (ConvertTo-TestTime '2026-12-25T02:00:00Z') -and $timeline.FirstBoot.Apply -eq (ConvertTo-TestTime '2026-12-25T01:52:20Z') -and $timeline.FirstBoot.Result -eq 'success') 'de opstarttijd en de tijd van apply-profile'
    Assert-True ($timeline.AppId -eq 'Running' -and $timeline.Driver -eq 'RUNNING' -and $timeline.AppIdStart -eq (ConvertTo-TestTime '2026-12-25T02:00:40Z') -and $timeline.AppIdStartSource -like 'System 7036*') 'AppIDSvc en zijn starttijd volgens 7036'
    Assert-True ($timeline.Policy['EXE and DLL'].Times.Count -eq 2 -and $timeline.Policy['MSI and Script'].None) 'alle 8001 van EXE and DLL en geen van MSI and Script'
    Assert-True ($timeline.First['EXE and DLL|8002'].Student -eq (ConvertTo-TestTime '2026-12-25T02:02:00Z') -and $null -eq $timeline.First['EXE and DLL|8004'].System -and $timeline.First['EXE and DLL|8004'].SystemNote -like 'niet in de eerste*') 'de eerste gebeurtenissen van SYSTEM en student'
    Assert-True ($timeline.Ci3099.Times.Count -eq 3 -and $timeline.Events['MSI and Script|8005'].Unread) 'de tijden van 3099 en een gebeurtenis die niet te lezen was'
    Assert-True ($timeline.Unread.Count -eq 1 -and $timeline.Unread[0] -like '*8005*') 'wat niet te lezen was, staat bij Unread'
    Assert-True ($null -eq (ConvertFrom-LayersTimeline -Part $null) -and $null -eq (ConvertFrom-LayersTimeline -Part ([pscustomobject]@{ Ok = $false; Lines = @() }))) 'een deel dat niet gelezen is, geeft niets'

    $text = (@(Get-LayersTimelineSection -Early $timeline -Late $timeline -LateRound $null) -join "`n")
    Assert-True ($text.Contains('| Windows opgestart (LastBootUpTime, zoals Get-RiseBootTime) | 2026-12-25 02:00:00Z | 2026-12-25 02:00:00Z |')) "de opstarttijd`n$text"
    Assert-True ($text.Contains('| Stap apply-profile klaar (het AppLocker-beleid is dan gezet) | 2026-12-25 01:52:20Z (-460 s: voor het opstarten) |')) 'apply-profile voor het opstarten: de tijd is negatief'
    Assert-True ($text.Contains('| AppIDSvc gestart | 2026-12-25 02:00:40Z (+40 s na het opstarten) volgens System 7036')) 'AppIDSvc gestart, 40 seconden na het opstarten'
    Assert-True ($text.Contains('| AppLocker EXE and DLL: ALLE 8001 (het beleid is toegepast) | 2 keer: 01:52:25 (-455 s); 02:00:45 (+45 s) |') -and $text.Contains('| AppLocker MSI and Script: ALLE 8001 (het beleid is toegepast) | geen gebeurtenis 8001 |')) "alle gebeurtenissen 8001 met seconden na het opstarten`n$((@($text -split "`n") | Where-Object { $_ -match '8001' }) -join "`n")"
    Assert-True ($text.Contains('| Eerste 8002 van een studentproces (TargetUser) | 2026-12-25 02:02:00Z (+120 s na het opstarten) |') -and $text.Contains('| Eerste 8004 van een SYSTEM-proces (TargetUser) | geen (niet in de eerste 40 gebeurtenissen) |')) "de eerste 8002 en 8004 van SYSTEM en student`n$((@($text -split "`n") | Where-Object { $_ -match 'Eerste 800' }) -join "`n")"
    Assert-True ($text.Contains('| Code Integrity: 3099 (een beleid is geladen), de nieuwste 12 | 3 keer: 01:49:50 (-610 s); 02:00:30 (+30 s); 02:00:31 (+31 s) |')) "de tijden van 3099`n$((@($text -split "`n") | Where-Object { $_ -match '3099' }) -join "`n")"
    Assert-True ($text.Contains('| AppLocker EXE and DLL: 8004 (geblokkeerd), eerste en laatste | eerste 2026-12-25 02:03:05Z (+185 s na het opstarten); laatste 2026-12-25 02:07:55Z (+475 s na het opstarten) |')) 'eerste en laatste 8004'
    Assert-True ($text.Contains('| AppLocker MSI and Script: 8005 (toegestaan), eerste en laatste | NIET gelezen |') -and $text.Contains('- NIET gelezen na de late ronde: de gebeurtenissen 8005 van MSI and Script.')) 'wat niet te lezen was, staat er als NIET gelezen'
    Assert-True ($text.Contains('"student" is AFGELEID uit de SID') -and $text.Contains('de veldnaam is NIET gemeten')) 'wat afgeleid en niet gemeten is, staat er'
    $none = (@(Get-LayersTimelineSection -Early $null -Late $null -LateRound $null) -join "`n")
    Assert-True ($none.Contains('NIET gelezen: het deel timeline van Read-BootTimeline.ps1 gaf geen geldig antwoord')) 'zonder tijdlijn is dat gemeld'
    $rebooted = ConvertFrom-LayersTimeline -Part ([pscustomobject]@{ Ok = $true; Lines = @(@($timelineLines | Where-Object { $_ -notmatch '^OPSTART' }) + 'OPSTART tijd=2026-12-25T02:05:00Z') })
    Assert-True ((@(Get-LayersTimelineSection -Early $timeline -Late $rebooted -LateRound $null) -join "`n").Contains('LET OP: de VM is tussen de momentopname')) 'een herstart tussen de twee momentopnamen wordt gemeld'

    $rounds = (@(Get-LayersTimelineSection -Early $timeline -Late $timeline -LateRound ([pscustomobject]@{ Name = 'late ronde'; Start = (ConvertTo-TestTime '2026-12-25T02:10:00Z'); End = (ConvertTo-TestTime '2026-12-25T02:13:00Z'); RunnerStart = (ConvertTo-TestTime '2026-12-25T02:10:02Z'); Setup = 'ok'; Summary = 'geblokkeerd 1, toegestaan 3' })) -join "`n")
    Assert-True ($rounds.Contains('| late ronde | 2026-12-25 02:10:00Z (+600 s na het opstarten) | 2026-12-25 02:13:00Z (+780 s na het opstarten) | 180 s |')) 'de tabel van de late ronde met haar tijden'

    $userData = ConvertFrom-LayersOutput -Text (New-TimelinePartText -Lines $userDataLines -Part 'userdata' -Json '{"ok":true,"part":"userdata","events":2,"limited":false}') -Part 'userdata'
    Assert-True $userData.Valid 'het deel userdata is geldig'
    $dataText = (@(Get-LayersUserDataSection -Part ([pscustomobject]@{ Ok = $true; Lines = @($userData.Lines); Detail = '' })) -join "`n")
    Assert-True ($dataText.Contains('USERDATA id=8002 nieuwste van een student') -and $dataText.Contains('VELD id=8002 TargetUser=S-1-<sid>') -and $dataText.Contains('de veldnaam is niet gemeten')) "de ruwe UserData van 8002 en 8004`n$dataText"
    Assert-True ((@(Get-LayersUserDataSection -Part ([pscustomobject]@{ Ok = $false; Detail = 'de Run Command mislukte' })) -join "`n").Contains('NIET gelezen: de Run Command mislukte')) 'zonder userdata: NIET gelezen'
}

# De kanarie: de bestanden en de kopregel zoals Run-EnforcementCanary.ps1 ze geeft.
$sampleSha = 'ab' * 32
$otherSha = 'cd' * 32
function New-CanaryLines {
    param([string] $Kind)
    $lines = @(
        'INFO nu=2026-12-25T02:01:35Z opstart=2026-12-25T02:00:00Z eerstestart=success apply-profile=2026-12-25T01:52:20Z (success) taalmodus=FullLanguage launcher=language-mode=FullLanguage'
        "SAMPLE time=2026-12-25T02:01:35Z sha256=$sampleSha rules=17"
        'INFO statisch oordeel van Test-AppLockerPolicy voor cmd.exe en de student: Denied'
    )
    if ($Kind -eq 'blocked') {
        $lines += 'POGING 1 tijd=2026-12-25T02:01:36Z opstart=96 profiel=556 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Running'
        $lines += "SAMPLE time=2026-12-25T02:02:02Z sha256=$sampleSha rules=17"
        $lines += 'POGING 2 tijd=2026-12-25T02:02:03Z opstart=123 profiel=583 uitkomst=geblokkeerd fout=create:1260 type=BATCH appidsvc=Running'
        $lines += "SAMPLE time=2026-12-25T02:02:03Z sha256=$otherSha rules=17"
        $lines += 'EINDE stop=blocked pogingen=2 mislukt=0 opruimen=ok'
    }
    elseif ($Kind -eq 'never') {
        $lines += 'POGING 1 tijd=2026-12-25T02:01:36Z opstart=96 profiel=556 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Stopped'
        $lines += 'POGING 2 tijd=2026-12-25T02:02:03Z opstart=123 profiel=583 uitkomst=toegestaan afsluitcode=42 type=BATCH appidsvc=Running'
        $lines += "SAMPLE time=2026-12-25T02:02:03Z sha256=$sampleSha rules=17"
        $lines += 'EINDE stop=limit pogingen=2 mislukt=0 opruimen=ok'
    }
    else {
        $lines += 'POGING 1 tijd=2026-12-25T02:01:36Z opstart=96 profiel=556 uitkomst=mislukt fout=logon:1326 appidsvc=Running'
        $lines += 'EINDE stop=fails pogingen=1 mislukt=1 opruimen=ok'
    }
    return $lines
}
function New-CanaryFile {
    param([string] $Kind)
    $text = (New-CanaryLines -Kind $Kind) -join '~NL~'
    return [pscustomobject]@{ Text = $text; Sha = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($text))); Lines = @(New-CanaryLines -Kind $Kind).Count }
}
function New-CanaryHeader {
    param([string] $Kind, [object] $File = $null)
    if ($null -eq $File) { $File = New-CanaryFile -Kind $Kind }
    $fields = switch ($Kind) {
        'blocked' { '"enforced":true,"stop":"blocked","attempts":2,"failed":0,"first":96,"last":123,"blockedAt":123,"blockedApply":583' }
        'never' { '"enforced":false,"stop":"limit","attempts":2,"failed":0,"first":96,"last":123,"blockedAt":-1,"blockedApply":-1' }
        default { '"enforced":false,"stop":"fails","attempts":1,"failed":1,"first":96,"last":96,"blockedAt":-1,"blockedApply":-1' }
    }
    return ('Kanarie: x' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary",' + $fields + ',"minutes":12,"cleanup":true,"lines":' + $File.Lines + ',"length":' + $File.Text.Length + ',"sha256":"' + $File.Sha + '","clipped":false}')
}

$script:Calls = [System.Collections.Generic.List[object]]::new()
$script:Files = @{}
$script:Replies = @{}
$script:AcceptanceCalls = 0
$script:Order = [System.Collections.Generic.List[string]]::new()

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

# Een nepvervanger voor Invoke-AzVmRunCommand: de kanarie, een deel van Read-BootTimeline.ps1 of Read-AppControlLayers.ps1 en een stuk van een bestand op de VM (Read-AcceptanceChunk.ps1) krijgen hun antwoord uit
# $script:Replies en $script:Files.
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:Calls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $key = ''
    if ($ScriptText -match '(?m)^# Run-EnforcementCanary\.ps1 - ') { $key = 'canary' }
    elseif ($ScriptText -match "(?m)^\`$RiseTimelinePart = '([a-z-]+)'") { $key = $Matches[1] }
    elseif ($ScriptText -match "(?m)^\`$RiseLayersPart = '([a-z-]+)'") { $key = $Matches[1] }
    if ($key) {
        $script:Order.Add($key)
        $answer = $script:Replies[$key]
        if ($answer -is [scriptblock]) { return (& $answer) }
        if ($answer -is [string]) { return (New-Reply -StdOut $answer) }
        if ($null -ne $answer) { return $answer }
        return (New-Reply -StdOut '' -Success $false -Detail 'geen antwoord in de test')
    }
    if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
        $script:Order.Add('chunk')
        $path = [regex]::Match($ScriptText, "\`$RiseAcceptanceResult = '([^']+)'").Groups[1].Value
        $offset = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceOffset = (\d+)').Groups[1].Value)
        $size = [int] ([regex]::Match($ScriptText, '\$RiseAcceptanceSize = (\d+)').Groups[1].Value)
        if (-not $script:Files.ContainsKey($path)) { return (New-Reply -StdOut 'RISE-ACCEPTANCE-CHUNK missing') }
        $text = [string] $script:Files[$path]
        $length = [math]::Min($size, $text.Length - $offset)
        return (New-Reply -StdOut ('RISE-ACCEPTANCE-CHUNK offset=' + $offset + ' length=' + $length + ' total=' + $text.Length + ' data=[' + $text.Substring($offset, $length) + ']'))
    }
    return (New-Reply -StdOut '')
}

function Invoke-AcceptanceRun {
    [CmdletBinding()]
    param([object] $Session)
    $script:AcceptanceCalls++
    $script:Order.Add('acceptance')
    return [pscustomobject]@{ Valid = $true; Result = $earlyResult; Problem = '' }
}

function Reset-Fake {
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:Files = @{}
    $script:Replies = @{}
    $script:AcceptanceCalls = 0
    $script:Order = [System.Collections.Generic.List[string]]::new()
    Set-RunDeadline -Utc $null
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-rounds-test'); Sleep = { param($s) }; Clock = { [datetime]::UtcNow } }
}

Invoke-ImageTest -Name 'De kanarie: de kopregel, het resultaat in stukken met controle, de uitkomst (geblokkeerd, nooit, mislukte starten) en wat misgaat is een reden en geen fout' -Action {
    Assert-True ((ConvertFrom-CanaryRunOutput -Text (New-CanaryHeader -Kind 'blocked')).Ok) 'een geldige kopregel'
    foreach ($bad in 'geen kopregel', 'RISE-CANARY {kapot', 'RISE-CANARY {"ok":true,"action":"canary","stop":"blocked"}', ('RISE-CANARY {"ok":true,"action":"canary","enforced":true,"stop":"misschien","attempts":1,"failed":0,"first":1,"last":1,"blockedAt":1,"blockedApply":1,"minutes":12,"cleanup":true,"lines":1,"length":1,"sha256":"' + $sampleSha + '","clipped":false}')) {
        Assert-True (-not (ConvertFrom-CanaryRunOutput -Text $bad).Valid) "ongeldig: $bad"
    }
    $failedHeader = ConvertFrom-CanaryRunOutput -Text 'RISE-CANARY {"ok":false,"action":"canary","reason":"language-mode","detail":"de sessie draait in ConstrainedLanguage"}'
    Assert-True ($failedHeader.Valid -and -not $failedHeader.Ok -and $failedHeader.Reason -eq 'language-mode' -and $failedHeader.Detail -like '*ConstrainedLanguage*') 'een kanarie die niet draaide: de reden en de uitleg'

    foreach ($kind in 'blocked', 'never', 'fails') {
        Reset-Fake
        $file = New-CanaryFile -Kind $kind
        $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind $kind -File $file))
        $script:Files['C:\RISE\state\pipeline-canary.txt'] = $file.Text
        $canary = Invoke-EnforcementCanary -Session (New-Session)
        Assert-True ($canary.Ok -and $canary.Problem -eq '' -and $canary.Chunks -eq 1 -and $canary.Rows.Count -eq @(New-CanaryLines -Kind $kind | Where-Object { $_ -like 'POGING*' }).Count) "de kanarie ($kind) is gelezen ($($canary.Problem))"
        Assert-Equal 'kanarie: hoe snel na het opstarten handhaaft AppLocker' $script:Calls[0].Description 'de omschrijving van de Run Command'
        Assert-Equal 900 $script:Calls[0].Timeout 'de tijdslimiet is het venster van 12 minuten plus 3 minuten'
        Assert-True ($script:Calls[0].Text -match '(?s)\A\$RiseCanaryMinutes = 12\n# Run-EnforcementCanary\.ps1 - ') 'het voorvoegsel met de minuten, en daarna het script'
    }
    Reset-Fake
    $file = New-CanaryFile -Kind 'blocked'
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'blocked' -File $file))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $file.Text
    $blocked = Invoke-EnforcementCanary -Session (New-Session)
    Assert-True ($blocked.Enforced -and $blocked.Stop -eq 'blocked' -and $blocked.Attempts -eq 2 -and $blocked.First -eq 96 -and $blocked.BlockedAt -eq 123 -and $blocked.BlockedApply -eq 583 -and $blocked.Cleanup) 'de uitkomst: geblokkeerd na 123 s sinds het opstarten, 583 s sinds apply-profile'
    Assert-True ($blocked.Rows[1].Verdict -eq 'geblokkeerd' -and $blocked.Rows[1].SinceBoot -eq 123 -and $blocked.Rows[1].Detail -eq 'fout=create:1260 type=BATCH' -and $blocked.Rows[0].Detail -eq 'afsluitcode=42 type=BATCH') 'de pogingen met seconden, uitkomst en detail'
    Assert-True ($blocked.Samples.Count -eq 3 -and $blocked.End -eq 'stop=blocked pogingen=2 mislukt=0 opruimen=ok') 'de metingen van het beleid en de slotregel'
    Assert-Equal 'AppLocker blokkeerde de kanarie bij poging 2 na 123 s sinds het opstarten van Windows (583 s sinds de stap apply-profile; de eerste poging was 96 s na het opstarten)' (Get-CanaryOutcome -Canary $blocked).Text 'de uitkomst in een zin'
    Assert-True ((Get-CanaryStatusText -Canary $blocked).Contains('het effectieve beleid had 2 verschillende SHA-256')) 'de zin voor de regel van de test-VM'

    Reset-Fake
    $neverFile = New-CanaryFile -Kind 'never'
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'never' -File $neverFile))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $neverFile.Text
    $never = Invoke-EnforcementCanary -Session (New-Session)
    $outcome = Get-CanaryOutcome -Canary $never
    Assert-True ($outcome.Kind -eq 'never' -and $outcome.Text -eq 'AppLocker handhaaft niet: de kanarie werd in 12 minuten (2 pogingen, van 96 s tot 123 s na het opstarten van Windows) nooit geblokkeerd') "nooit geblokkeerd: AppLocker handhaaft niet ($($outcome.Text))"
    $failsFile = New-CanaryFile -Kind 'fails'
    Reset-Fake
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'fails' -File $failsFile))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $failsFile.Text
    Assert-True ((Get-CanaryOutcome -Canary (Invoke-EnforcementCanary -Session (New-Session))).Kind -eq 'fails') 'starten die mislukten zonder oordeel over AppLocker'

    # Wat misgaat.
    Reset-Fake
    $script:Replies['canary'] = (New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet')
    $noAnswer = Invoke-EnforcementCanary -Session (New-Session)
    Assert-True (-not $noAnswer.Ok -and $noAnswer.Problem -eq 'Run Command gaf geen antwoord: de VM antwoordt niet' -and (Get-CanaryOutcome -Canary $noAnswer).Kind -eq 'failed') 'een Run Command zonder antwoord'
    $script:Replies['canary'] = (New-Reply -StdOut 'RISE-CANARY {"ok":false,"action":"canary","reason":"module-missing","detail":"C:\\RISE\\bin\\lib\\RiseLaunch.psm1 ontbreekt op de VM"}')
    $missing = Invoke-EnforcementCanary -Session (New-Session)
    Assert-True (-not $missing.Ok -and $missing.Reason -eq 'module-missing' -and $missing.Problem -eq 'de kanarie draaide niet op de VM: C:\RISE\bin\lib\RiseLaunch.psm1 ontbreekt op de VM') "een launcher die ontbreekt ($($missing.Problem))"
    $script:Replies['canary'] = (New-Reply -StdOut 'rommel zonder kopregel')
    Assert-True ((Invoke-EnforcementCanary -Session (New-Session)).Problem -like 'de VM gaf geen kopregel van de kanarie terug*') 'zonder kopregel'
    Reset-Fake
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'blocked' -File $file))
    Assert-True ((Invoke-EnforcementCanary -Session (New-Session)).Problem -like '*het resultaatbestand ontbreekt op de VM (C:\RISE\state\pipeline-canary.txt)*') 'een resultaatbestand dat verdwijnt'
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = 'X' + $file.Text.Substring(1)
    Assert-True ((Invoke-EnforcementCanary -Session (New-Session)).Problem -like '*de controlesom van het resultaat van de kanarie klopt niet*') 'een stuk dat onderweg veranderde'
    $skipped = New-CanarySkipped -Reason 'er zijn nog maar 30 minuten over'
    Assert-True ((Get-CanaryOutcome -Canary $skipped).Text -eq 'overgeslagen: er zijn nog maar 30 minuten over' -and (Get-CanaryStatusText -Canary $null) -eq 'niet gedraaid') 'overgeslagen en niet gedraaid'
}

Invoke-ImageTest -Name 'De sectie over de kanarie: de uitkomst vet (ook AppLocker handhaaft niet), de pogingen met seconden na het opstarten en na apply-profile, het effectieve beleid per meting en NIET gemeten als ze niet draaide' -Action {
    Reset-Fake
    $file = New-CanaryFile -Kind 'blocked'
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'blocked' -File $file))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $file.Text
    $blocked = Invoke-EnforcementCanary -Session (New-Session)
    $text = (@(Get-CanarySection -Canary $blocked -Boot (ConvertTo-TestTime '2026-12-25T02:00:00Z')) -join "`n")
    Assert-True ($text.Contains('##### De kanarie: hoe snel na het opstarten handhaaft AppLocker?') -and $text.Contains('werkt zelfstandig, zonder overlay en zonder acceptance.ps1')) "de kop en wat de kanarie is`n$text"
    Assert-True ($text.Contains('Win32-fout 1260 (0x800704ec, ERROR_ACCESS_DISABLED_BY_POLICY)')) 'wat een blokkade is'
    Assert-True ($text.Contains('- **Uitkomst: AppLocker blokkeerde de kanarie bij poging 2 na 123 s sinds het opstarten van Windows (583 s sinds de stap apply-profile')) 'de uitkomst vet'
    Assert-True ($text.Contains('| 1 | 2026-12-25 02:01:36Z | 96 s | 556 s | toegestaan | afsluitcode=42 type=BATCH | Running |') -and $text.Contains('| 2 | 2026-12-25 02:02:03Z | 123 s | 583 s | **geblokkeerd** | fout=create:1260 type=BATCH | Running |')) 'de pogingen met seconden na het opstarten en na apply-profile'
    Assert-True ($text.Contains('statisch oordeel van Test-AppLockerPolicy voor cmd.exe en de student: Denied') -and $text.Contains('EINDE stop=blocked pogingen=2 mislukt=0 opruimen=ok')) 'wat het script verder noteerde'
    Assert-True ($text.Contains('| 2026-12-25 02:02:03Z | +123 s | cdcdcdcdcdcdcdcd | 17 | **VERANDERD** |') -and $text.Contains('**veranderde 1 keer** tijdens het venster')) 'de SHA-256 van het effectieve beleid per meting en een verandering'
    Assert-True ($text.Contains('Het account en zijn profiel zijn daarna verwijderd (opruimen: gelukt)')) 'het opruimen'

    Reset-Fake
    $neverFile = New-CanaryFile -Kind 'never'
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'never' -File $neverFile))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $neverFile.Text
    $neverText = (@(Get-CanarySection -Canary (Invoke-EnforcementCanary -Session (New-Session)) -Boot $null) -join "`n")
    Assert-True ($neverText.Contains('- **Uitkomst: AppLocker handhaaft niet: de kanarie werd in 12 minuten (2 pogingen') -and $neverText.Contains('De late ronde van de aanvalstest is toch uitgevoerd')) "AppLocker handhaaft niet staat in de sectie`n$neverText"
    Assert-True ($neverText.Contains('| Stopped |') -and $neverText.Contains('veranderde niet tijdens het venster')) 'AppIDSvc per poging en een beleid dat niet veranderde'

    $notRun = (@(Get-CanarySection -Canary (New-CanarySkipped -Reason 'er zijn nog maar 30 minuten over') -Boot $null) -join "`n")
    Assert-True ($notRun.Contains('**Kanarie NIET gemeten: overgeslagen: er zijn nog maar 30 minuten over.**') -and $notRun.Contains('is NIET gemeten')) 'een overgeslagen kanarie is NIET gemeten'
    $failedCanary = [pscustomobject]@{ Attempted = $true; Ok = $false; Problem = 'de kanarie draaide niet op de VM: de launcher is niet bruikbaar (Add-Type)'; Skipped = '' }
    Assert-True ((@(Get-CanarySection -Canary $failedCanary -Boot $null) -join "`n").Contains('**Kanarie NIET gemeten: niet gelukt: de kanarie draaide niet op de VM')) 'een kanarie die niet draaide'
    Assert-True ((@(Get-CanarySection -Canary $null -Boot $null) -join "`n").Contains('De kanarie is niet gedraaid: de stap direct na de herstart draait alleen in de test van een auditbouw')) 'zonder kanarie'
}

Invoke-ImageTest -Name 'De stap na de herstart: eerst de kanarie, dan de momentopname van de tijden (met het venster vanaf de kanarie); een kanarie die nooit blokkeert houdt de momentopname niet tegen en is een fout van de test, een kanarie die niet draaide een waarschuwing' -Action {
    Reset-Fake
    $file = New-CanaryFile -Kind 'never'
    $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'never' -File $file))
    $script:Files['C:\RISE\state\pipeline-canary.txt'] = $file.Text
    $script:Replies['timeline'] = (New-TimelinePartText)
    $early = Invoke-EarlyCanaryStep -Session (New-Session)
    Assert-True ($early.Attempted -and $early.Detail -eq '' -and $null -ne $early.Timeline -and $early.Timeline.Ok -and $early.SnapshotUtc -is [datetime]) "de stap draaide ($($early.Detail))"
    Assert-Equal 'canary,timeline' (($script:Order | Where-Object { $_ -ne 'chunk' }) -join ',') 'de volgorde: de kanarie en dan de momentopname'
    Assert-Equal 'never' (Get-CanaryOutcome -Canary $early.Canary).Kind 'de kanarie blokkeerde nooit'
    Assert-Equal 0 $script:AcceptanceCalls 'de aanvalstest draait in deze stap niet: de late ronde is de uitkomst'
    $timelineCall = @($script:Calls | Where-Object { $_.Text -match '\$RiseTimelinePart' })[0]
    Assert-True ($timelineCall.Text -match "(?m)^\`$RiseTimelineSince = '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z'\r?$") 'de momentopname krijgt een venster vanaf de kanarie (de student bestaat alleen tijdens een ronde)'
    $warnings = @(Get-EarlyRoundWarning -Early $early)
    Assert-Equal 0 $warnings.Count "AppLocker handhaaft niet is geen waarschuwing meer ($($warnings -join ' | '))"
    Assert-True ((Get-CanaryNotEnforcingProblem -Early $early).StartsWith('AppLocker handhaaft niet: de kanarie werd in 12 minuten')) 'maar een fout van de test (Get-CanaryNotEnforcingProblem)'

    # Een kanarie die niet draait (een ouder image zonder launcher) laat de momentopname doorgaan.
    Reset-Fake
    $script:Replies['canary'] = (New-Reply -StdOut 'RISE-CANARY {"ok":false,"action":"canary","reason":"module-missing","detail":"RiseLaunch.psm1 ontbreekt"}')
    $script:Replies['timeline'] = (New-TimelinePartText)
    $noCanary = Invoke-EarlyCanaryStep -Session (New-Session)
    Assert-True ($noCanary.Detail -eq '' -and $noCanary.Timeline.Ok -and -not $noCanary.Canary.Ok -and $noCanary.Canary.Reason -eq 'module-missing') 'zonder kanarie komt de momentopname toch'
    Assert-True (@(Get-EarlyRoundWarning -Early $noCanary)[0].Contains('NIET gemeten')) 'een kanarie die niet draaide, is NIET gemeten'

    # De agent antwoordt niet: de kanarie en de momentopname worden overgeslagen en daar staat een reden bij.
    Reset-Fake
    $script:Replies['canary'] = (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z')
    $script:Replies['timeline'] = (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-25T09:50:00Z')
    $silent = Invoke-EarlyCanaryStep -Session (New-Session)
    Assert-True ($silent.Detail -like 'overgeslagen: *agent onbereikbaar*' -and -not $silent.Canary.Ok -and $silent.Canary.Problem -like '*agent onbereikbaar*') 'zonder agent: een reden bij de kanarie en bij de momentopname'
    Assert-Equal 2 @(Get-EarlyRoundWarning -Early $silent).Count 'twee waarschuwingen, geen fout'

    # De tijd van de stap: met te weinig tijd draait de kanarie niet, maar de momentopname wel.
    $session = New-Session
    foreach ($case in @(
            @{ Left = 30; Canary = $false }
            @{ Left = 44; Canary = $false }
            @{ Left = 120; Canary = $true })) {
        Reset-Fake
        Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes($case.Left))
        $file = New-CanaryFile -Kind 'blocked'
        $script:Replies['canary'] = (New-Reply -StdOut (New-CanaryHeader -Kind 'blocked' -File $file))
        $script:Files['C:\RISE\state\pipeline-canary.txt'] = $file.Text
        $script:Replies['timeline'] = (New-TimelinePartText)
        $timed = Invoke-EarlyCanaryStep -Session $session
        Assert-Equal $case.Canary ([bool] $timed.Canary.Attempted) "met $($case.Left) minuten over draait de kanarie: $($case.Canary)"
        Assert-True ($timed.Timeline.Ok) "de momentopname komt met $($case.Left) minuten over"
        if (-not $case.Canary) { Assert-True ($timed.Canary.Skipped -like 'er zijn nog maar * minuten over in deze stap en de kanarie begint pas bij minstens 45' -and $script:Order -notcontains 'canary') 'de reden staat bij de kanarie en de kanarie draaide niet' }
    }
    Set-RunDeadline -Utc $null

    $started = ConvertTo-TestTime '2026-12-25T02:10:00Z'
    $withEarly = [pscustomobject]@{ StartedUtc = (ConvertTo-TestTime '2026-12-25T02:01:00Z'); Canary = [pscustomobject]@{ StartedUtc = (ConvertTo-TestTime '2026-12-25T01:56:00Z') } }
    Assert-Equal '2026-12-25 01:55:00Z' (Format-LayersTime -Time (Get-RoundsWindowStart -Early $withEarly -AcceptanceStarted $started)) 'het venster begint een minuut voor de eerste ronde (de kanarie)'
    Assert-Equal '2026-12-25 02:09:00Z' (Format-LayersTime -Time (Get-RoundsWindowStart -Early $null -AcceptanceStarted $started)) 'zonder vroege ronde een minuut voor de late ronde'
    Assert-True ($null -eq (Get-RoundsWindowStart -Early $null -AcceptanceStarted $null)) 'zonder tijden geen venster'
}

Write-TestSummary
