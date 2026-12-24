Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De eindstand van de firewall, kant van de pipeline (EndState.Lib.ps1): de resultaatregel van Read-EndState.ps1, het moment vanaf wanneer Security 5157 wordt gelezen, de telling van de
# Run Commands uit het logboek van de bewaker, het lezen met Run Command (een nepfunctie voor de aanroep zelf) en de sectie 'Geblokkeerd in de eindstand'. Het script voor de VM staat in
# Test-BuildEndStateScript.vm.ps1; hier draait het ook een keer in Windows PowerShell 5.1 en gaat zijn echte uitvoer door de parser. De hele teststap met een nep-az staat in
# Test-BuildPostBuild.ps1 en Test-BuildSafetyNet.ps1. De gegevens zijn gemaakt: wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue
$utc = [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal
$deployed = [datetime]::Parse('2026-12-24T15:50:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)

# De uitvoer van het script voor de VM: ruwe regels en de resultaatregel. Fields past velden van de resultaatregel aan, Lines vervangt de ruwe regels.
function New-EndStateText {
    param([hashtable] $Fields = @{}, [string[]] $Lines = $null)
    $values = [ordered]@{ ok = $true; audit = 'failure'; outbound = 'Block'; firewallOn = 'true'; riseRules = 14; blocked = 8; blockedBefore = 3; blockedAfter = 5; groups = 2; capped = $false; agent = 'healthy'; forbidden = 0; goalState = 0; newestAge = 3; heartbeatAge = 40 }
    foreach ($key in $Fields.Keys) { $values[$key] = $Fields[$key] }
    if ($null -eq $Lines) {
        $Lines = @(
            'ENDSTATE begin',
            'TIJD nu 2026-12-24 16:40:00Z; 5157 gelezen sinds 2026-12-24 16:03:53Z; de aanvalstest begon om 16:30:00Z',
            'AUDIT Filtering Platform Connection: Failure',
            'PROFIEL Domain: Enabled=True; In=Block; Out=Block',
            'BLOKKADES 5157: 8 gebeurtenissen in 2 groepen; voor de aanvalstest 3, vanaf het begin ervan 5',
            'BLOKKADE 5x uit \windowsazure\guestagent_2.7.0_1\waappagent.exe -> 168.63.129.16:80 TCP filter 7 (voor 0, vanaf 5; laatst 16:35:00Z)',
            'BLOKKADE 3x uit \windows\system32\svchost.exe -> 203.0.113.7:443 TCP filter 9 (voor 3, vanaf 0; laatst 16:20:00Z)',
            $(if ($values.agent -eq 'unhealthy') { 'AGENT BESLUIT ongezond: 7 regels met forbidden by its access permissions in de laatste 3 minuten; de heartbeat is oud' } else { 'AGENT BESLUIT gezond: de agent logt, de heartbeat is vers' }))
    }
    return ((@($Lines) + ('RISE-ENDSTATE ' + ($values | ConvertTo-Json -Compress))) -join "`n")
}

function New-TestGuard {
    $session = [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; Clock = { [datetime]::UtcNow }; Sleep = { param($s) } }
    return (New-VmGuard -Session $session)
}

# Een nepvervanger voor Invoke-AzVmRunCommand: elke aanroep geeft het volgende antwoord uit $script:FakeAnswers (het laatste blijft gelden) en onthoudt de aanroepen.
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $index = [math]::Min($script:FakeCalls.Count - 1, $script:FakeAnswers.Count - 1)
    $answer = $script:FakeAnswers[$index]
    if ($answer -is [scriptblock]) { return (& $answer) }
    return $answer
}

function Set-FakeAnswer {
    param([object[]] $Answer)
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:FakeAnswers = @($Answer)
}

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

function New-Session {
    $slept = [System.Collections.Generic.List[int]]::new()
    $script:Slept = $slept
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-endstate-test'); Sleep = { param($s) $script:Slept.Add([int] $s) }; Clock = { [datetime]::UtcNow } }
}

$work = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Uitvoer van de eindstand: de resultaatregel en de ruwe regels ervoor, ingekort en gemaskeerd; een afgekapt begin is te zien en een ongeldige resultaatregel telt niet' -Action {
        $good = ConvertFrom-EndStateOutput -Text (New-EndStateText)
        Assert-True ($good.Valid -and -not $good.Truncated) 'een geldige uitvoer met begin'
        Assert-True ($good.Data.agent -eq 'healthy' -and $good.Data.audit -eq 'failure' -and [int] $good.Data.groups -eq 2 -and $good.Data.capped -eq $false) 'de velden van de resultaatregel'
        Assert-Equal 7 $good.Lines.Count 'de ruwe regels, zonder de markering en zonder de resultaatregel'
        Assert-True (@($good.Lines | Where-Object { $_ -match 'ENDSTATE begin|RISE-ENDSTATE' }).Count -eq 0) 'de markering en de resultaatregel staan er niet tussen'
        $secret = ConvertFrom-EndStateOutput -Text (New-EndStateText -Lines @('ENDSTATE begin', "BLOKKADE 1x uit $userFolder\x.exe -> 203.0.113.7:443 TCP filter 7 $mail"))
        $secretText = $secret.Lines -join ' '
        Assert-True ($secret.Valid -and $secretText -notmatch 'jan\.jansen|example\.com' -and $secretText.Contains('<upn>') -and $secretText.Contains('\Users\<user>')) "e-mailadres en profielmap zijn gemaskeerd ($secretText)"
        $long = ConvertFrom-EndStateOutput -Text (New-EndStateText -Lines @('ENDSTATE begin', ('x' * 500)))
        Assert-True ($long.Lines[0].Length -le 230) 'een lange regel wordt ingekort'

        # Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE: de resultaatregel blijft heel en het begin ontbreekt.
        $cut = ConvertFrom-EndStateOutput -Text (New-EndStateText -Lines @('BLOKKADE 1x uit \x.exe -> 203.0.113.7:443 TCP filter 7'))
        Assert-True ($cut.Valid -and $cut.Truncated) 'zonder markering is het begin afgekapt, maar de resultaatregel is geldig'

        foreach ($case in @(
                @{ Name = 'geen resultaatregel'; Text = "ENDSTATE begin`nAUDIT Failure" },
                @{ Name = 'leeg'; Text = '' },
                @{ Name = 'kapotte JSON'; Text = "ENDSTATE begin`nRISE-ENDSTATE {kapot" },
                @{ Name = 'ok onwaar'; Text = New-EndStateText -Fields @{ ok = $false } },
                @{ Name = 'onbekende audit'; Text = New-EndStateText -Fields @{ audit = 'misschien' } },
                @{ Name = 'onbekend uitgaand'; Text = New-EndStateText -Fields @{ outbound = 'Open; Remove-Item' } },
                @{ Name = 'onbekende agent'; Text = New-EndStateText -Fields @{ agent = 'ok' } },
                @{ Name = 'firewallOn als getal'; Text = New-EndStateText -Fields @{ firewallOn = 1 } },
                @{ Name = 'een aantal onder -1'; Text = New-EndStateText -Fields @{ blocked = -5 } },
                @{ Name = 'een aantal dat tekst is'; Text = New-EndStateText -Fields @{ groups = 'veel' } },
                @{ Name = 'capped als tekst'; Text = New-EndStateText -Fields @{ capped = 'false' } })) {
            Assert-True (-not (ConvertFrom-EndStateOutput -Text $case.Text).Valid) "ongeldig: $($case.Name)"
        }
        $missing = (New-EndStateText) -replace '"agent":"healthy",', ''
        Assert-True (-not (ConvertFrom-EndStateOutput -Text $missing).Valid) 'ongeldig: een veld ontbreekt'
        Assert-True ((ConvertFrom-EndStateOutput -Text (New-EndStateText -Fields @{ blocked = -1; groups = -1; riseRules = -1; newestAge = -1; heartbeatAge = -1 })).Valid) '-1 (niet gelezen) is geldig'
    }

    Invoke-ImageTest -Name 'Vanaf wanneer: het moment van de stap apply-profile uit first-boot.json, anders de uitrol van de VM' -Action {
        $firewall = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ applyStamp = '2026-12-24T16:03:53Z' } }
        $since = Get-EndStateSince -Firewall $firewall -DeployedUtc $deployed
        Assert-Equal 'apply-profile' $since.Source 'de bron is de stap apply-profile'
        Assert-Equal ([datetime]::Parse('2026-12-24T16:03:53Z', [Globalization.CultureInfo]::InvariantCulture, $utc)) $since.Time.ToUniversalTime() 'het moment van de stap'
        foreach ($case in @(
                @{ Name = 'geen firewall'; Firewall = $null },
                @{ Name = 'firewall niet gelezen'; Firewall = [pscustomobject]@{ Ok = $false; Data = $null } },
                @{ Name = 'zonder tijd'; Firewall = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ applyStamp = '' } } },
                @{ Name = 'een oudere pipeline zonder het veld'; Firewall = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ result = 'success' } } },
                @{ Name = 'een tijd in een andere vorm'; Firewall = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ applyStamp = 'morgen; Remove-Item' } } })) {
            $fallback = Get-EndStateSince -Firewall $case.Firewall -DeployedUtc $deployed
            Assert-True ($fallback.Source -eq 'vm-uitrol' -and $fallback.Time.ToUniversalTime() -eq $deployed) "terugval op de uitrol van de VM: $($case.Name)"
        }
    }

    Invoke-ImageTest -Name 'Firewall van de eerste start: applyTime komt uit first-boot.json, ook als PowerShell 7 er een [datetime] van maakt, en ontbreekt in een oudere uitvoer' -Action {
        $base = 'RISE-FIREWALLSTART {"ok":true,"firstBoot":"found","result":"success","failure":"","applyStatus":"success","applyCode":"applied","failedStep":"","failedCode":"",%TIME%"log":true,"selfCheck":"info","applied":true,"stepFailed":false,"expected":true,"expectedRules":31,"snapshot":false}'
        $with = ConvertFrom-FirstBootFirewallOutput -Text $base.Replace('%TIME%', '"applyTime":"2026-12-24T16:03:53Z",')
        Assert-True $with.Valid 'geldig met applyTime'
        Assert-Equal '2026-12-24T16:03:53Z' $with.Data.applyStamp 'de genormaliseerde tijd als tekst (ConvertFrom-Json maakte er in PowerShell 7 een [datetime] van)'
        $empty = ConvertFrom-FirstBootFirewallOutput -Text $base.Replace('%TIME%', '"applyTime":"",')
        Assert-True ($empty.Valid -and $empty.Data.applyStamp -eq '') 'een lege tijd is geldig'
        $old = ConvertFrom-FirstBootFirewallOutput -Text $base.Replace('%TIME%', '')
        Assert-True ($old.Valid -and $old.Data.applyStamp -eq '') 'zonder het veld (een oudere uitvoer) is het ook geldig'
        $bad = ConvertFrom-FirstBootFirewallOutput -Text $base.Replace('%TIME%', '"applyTime":"gisteren; Remove-Item",')
        Assert-True (-not $bad.Valid) 'een tijd in een andere vorm is ongeldig'
    }

    Invoke-ImageTest -Name 'Logboek van de bewaker: Run Commands na een markering, per soort stap geteld; een ontbrekende markering is niet vast te stellen' -Action {
        $guard = New-TestGuard
        Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true
        Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true
        Assert-True ($null -eq (Get-VmGuardJournalAfter -Guard $guard -Mark 'firewall-dicht')) 'zonder markering is er niets na te tellen'
        Assert-True ($null -eq (Get-RunCommandJournalSummary -Guard $guard -Mark 'firewall-dicht')) 'en de samenvatting is $null'
        Set-VmGuardMark -Guard $guard -Name 'firewall-dicht'
        Assert-Equal 0 (Get-VmGuardJournalAfter -Guard $guard -Mark 'firewall-dicht').Count 'direct na de markering is er niets: een lege lijst en geen $null'
        Assert-True ($null -ne (Get-VmGuardJournalAfter -Guard $guard -Mark 'firewall-dicht')) 'de markering is gezet, dus de lijst bestaat'
        Assert-Equal 0 (Get-RunCommandJournalSummary -Guard $guard -Mark 'firewall-dicht').Total 'nul aanroepen'
        Assert-Equal 'er waren geen Run Commands na dat moment' (Get-RunCommandJournalText -Summary (Get-RunCommandJournalSummary -Guard $guard -Mark 'firewall-dicht')) 'de tekst bij nul'
        Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true
        Add-VmGuardJournal -Guard $guard -Description 'stuk 1 van het bewijs ophalen' -Success $true
        Add-VmGuardJournal -Guard $guard -Description 'stuk 2 van het bewijs ophalen' -Success $false
        Set-VmGuardMark -Guard $guard -Name 'herstart'
        Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true
        $closed = Get-RunCommandJournalSummary -Guard $guard -Mark 'firewall-dicht'
        Assert-True ($closed.Total -eq 4 -and $closed.Succeeded -eq 3) 'vier aanroepen na het dichtzetten, drie geslaagd'
        Assert-Equal 'probe uitvoeren: 2 van 2,stuk N van het bewijs ophalen: 1 van 2' (@($closed.Steps | ForEach-Object { "$($_.Name): $($_.Succeeded) van $($_.Total)" }) -join ',') 'per soort stap, zonder de getallen in de omschrijving'
        Assert-Equal '3 van 4 slaagden (probe uitvoeren: 2 van 2; stuk N van het bewijs ophalen: 1 van 2)' (Get-RunCommandJournalText -Summary $closed) 'de tekst'
        $restart = Get-RunCommandJournalSummary -Guard $guard -Mark 'herstart'
        Assert-True ($restart.Total -eq 1 -and $restart.Succeeded -eq 1) 'een aanroep na de herstart'
        Assert-Equal 'niet vast te stellen' (Get-RunCommandJournalText -Summary $null) 'zonder samenvatting'
        Assert-True ($null -eq (Get-RunCommandJournalSummary -Guard $null -Mark 'herstart')) 'zonder bewaker'
        foreach ($i in 1..15) { Add-VmGuardJournal -Guard $guard -Description ('soort ' + [char] (96 + $i)) -Success $true }
        $text = Get-RunCommandJournalText -Summary (Get-RunCommandJournalSummary -Guard $guard -Mark 'firewall-dicht')
        Assert-True ($text -match '; en 5 andere soorten\)$') "bij veel soorten stappen een korte lijst en het aantal andere ($text)"
    }

    Invoke-ImageTest -Name 'Eindstand lezen: het script krijgt de tijden als voorvoegsel, een mislukte aanroep wordt herhaald, en wat misgaat is een reden en geen fout' -Action {
        $session = New-Session
        $guard = New-TestGuard
        $since = [datetime]::Parse('2026-12-24T16:03:53Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
        $split = [datetime]::Parse('2026-12-24T16:30:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
        Set-Variable -Name VmGuard -Scope Script -Value $null
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText)))
        $state = Get-EndState -Session $session -Guard $guard -Since $since -SinceSource 'apply-profile' -Split $split
        Assert-True ($state.Ok -and $state.Detail -eq '' -and $state.Data.agent -eq 'healthy' -and -not $state.Truncated) "een geldige uitvoer ($($state.Detail))"
        Assert-Equal 1 $script:FakeCalls.Count 'een aanroep'
        $call = $script:FakeCalls[0]
        Assert-Equal 'eindstand van de firewall lezen' $call.Description 'met een omschrijving'
        Assert-Equal 420 $call.Timeout 'en een eigen tijdslimiet van 7 minuten'
        Assert-True ($call.Text -match "(?s)\A\`$RiseEndStateSince = '2026-12-24T16:03:53Z'\n\`$RiseEndStateSplit = '2026-12-24T16:30:00Z'\n# Read-EndState\.ps1 - ") 'het voorvoegsel met de twee tijden en daarna het script'
        Assert-True (-not $call.Text.Contains('Since = ''2026-12-24T16:03:53Z'' Remove')) 'geen vrije tekst in het voorvoegsel'
        Assert-Equal '2026-12-24T16:30:00Z' $state.Split.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) 'het begin van de aanvalstest in UTC'
        Assert-Equal 'apply-profile' $state.SinceSource 'de bron van het begin'

        # Zonder begin van de aanvalstest: een leeg voorvoegsel.
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText)))
        $noSplit = Get-EndState -Session $session -Guard $guard -Since $since
        Assert-True ($script:FakeCalls[0].Text -match "(?m)^\`$RiseEndStateSplit = ''\r?$" -and $null -eq $noSplit.Split) 'zonder begin van de aanvalstest is Split leeg'

        # Een mislukte aanroep wordt een keer herhaald, na een korte pauze.
        Set-FakeAnswer -Answer @((New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet'), (New-Reply -StdOut (New-EndStateText)))
        $session = New-Session
        $retry = Get-EndState -Session $session -Guard $guard -Since $since
        Assert-True ($retry.Ok -and $script:FakeCalls.Count -eq 2) 'de tweede poging slaagt'
        Assert-Equal '10' (($script:Slept | ForEach-Object { [string] $_ }) -join ',') 'met 10 seconden pauze'

        # Een bewaker die heeft opgegeven (Skipped): geen tweede poging.
        Set-FakeAnswer -Answer @((New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-24T16:00:00Z'))
        $skipped = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        Assert-True (-not $skipped.Ok -and $script:FakeCalls.Count -eq 1 -and $skipped.Detail -eq 'de Run Command mislukte: agent onbereikbaar sinds 2026-12-24T16:00:00Z') 'een VM die de pipeline opgaf, wordt niet nog eens geprobeerd'

        # Geen geldige resultaatregel: twee pogingen en alleen de omvang in de reden.
        $invalidText = "ENDSTATE begin`nAUDIT Failure geheim"
        Set-FakeAnswer -Answer @((New-Reply -StdOut $invalidText))
        $invalid = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        Assert-True (-not $invalid.Ok -and $script:FakeCalls.Count -eq 2) 'twee pogingen'
        Assert-True ($invalid.Detail -eq "geen geldige resultaatregel RISE-ENDSTATE (uitvoer: $($invalidText.Length) tekens in 2 regel(s); de tekst zelf wordt niet getoond)") "alleen de omvang van de uitvoer ($($invalid.Detail))"
        $cutOutput = ('x' * 4090)
        Set-FakeAnswer -Answer @((New-Reply -StdOut $cutOutput))
        $big = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        Assert-True ($big.Detail -match 'Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt') 'een uitvoer van bijna 4096 tekens zonder resultaatregel: de reden noemt de grens'

        # Een afgekapt begin met een heel resultaat telt wel.
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText -Lines @('BLOKKADE 1x uit \x.exe -> 203.0.113.7:443 TCP filter 7'))))
        $cut = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        Assert-True ($cut.Ok -and $cut.Truncated) 'een afgekapt begin met een heel resultaat'

        # Een fout in de aanroep zelf gooit niet.
        Set-FakeAnswer -Answer @({ throw 'de aanroep brak af' })
        $threw = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        Assert-True (-not $threw.Ok -and $threw.Detail -match '^het lezen brak af: .*de aanroep brak af') 'het lezen brak af is een reden, geen fout'
    }

    Invoke-ImageTest -Name 'Sectie Geblokkeerd in de eindstand: de vaste regel over de agent, het aantal Run Commands, de eindstand van de profielen en de groepen' -Action {
        $guard = New-TestGuard
        Add-VmGuardJournal -Guard $guard -Description 'veiligheidsnet van de test-VM weghalen' -Success $true
        Set-VmGuardMark -Guard $guard -Name 'firewall-dicht'
        foreach ($i in 1..4) { Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true }
        Set-VmGuardMark -Guard $guard -Name 'herstart'
        foreach ($i in 1..2) { Add-VmGuardJournal -Guard $guard -Description 'probe uitvoeren' -Success $true }
        $firewallOk = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ applyStamp = '2026-12-24T16:03:53Z' }; Outcome = [pscustomobject]@{ State = 'geslaagd' } }
        $since = [datetime]::Parse('2026-12-24T16:03:53Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
        $split = [datetime]::Parse('2026-12-24T16:30:00Z', [Globalization.CultureInfo]::InvariantCulture, $utc)
        $result = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Region = 'westeurope'; Restarted = $true; Firewall = $firewallOk; EndState = $null }
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText)))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $guard -Since $since -SinceSource 'apply-profile' -Split $split
        $text = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($text -match '(?m)^#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)$') 'de test-VM'
        Assert-True ($text -match '(?m)^- agent aan het einde: gezond\. \(WaAppAgent\.log van de laatste 3 minuten') 'de vaste regel over de agent: gezond'
        Assert-True ($text -match 'Run Command-stappen nadat de eerste start de firewall had dichtgezet: 6 van 6 slaagden \(probe uitvoeren: 6 van 6\)\. Na de herstart: 2 van 2 slaagden \(probe uitvoeren: 2 van 2\)\.') "het aantal Run Commands na het dichtzetten en na de herstart ($text)"
        Assert-True ($text -match 'terwijl de firewall dicht stond: dat is het bewijs dat de agent bleef werken \(de zelfcontrole van de firewalltransactie bewijst dat niet\)\. Het bewijst niet dat er niets wordt geblokkeerd') 'wat het bewijst en wat niet'
        Assert-True ($text -match 'Eindstand van de firewall op de VM \(gelezen na de aanvalstest\): uitgaand standaard Block op alle profielen \(de firewall is dicht\); firewall aan op alle profielen; 14 regels rise-\* ingeschakeld\.') 'de eindstand van de profielen'
        Assert-True ($text -match 'vanaf 2026-12-24T16:03:53Z \(het moment van de stap apply-profile in first-boot\.json, dus het dichtzetten van de firewall\): 8 gebeurtenissen in 2 groepen; 3 voor het begin van de aanvalstest \(om 2026-12-24T16:30:00Z, op de klok van de runner\), 5 vanaf het begin ervan') 'het venster en de verdeling voor en vanaf het begin van de aanvalstest'
        Assert-True ($text -match '(?s)```text\n.*BLOKKADE 5x uit \\windowsazure\\guestagent_2\.7\.0_1\\waappagent\.exe -> 168\.63\.129\.16:80 TCP filter 7.*\n```') 'de ruwe regels in een codeblok'
        Assert-True ($text -match 'Wat een gezond image hier toont, is niet vastgesteld' -and $text -match 'Niet gemeten: welk filter of welke regel blokkeerde') 'wat niet is gemeten'
        Assert-Equal 0 @(Get-EndStateWarning -EndState $result.EndState).Count 'gezond en gelezen: geen waarschuwing'
        Assert-Equal 'agent aan het einde: gezond; 8 geblokkeerde verbindingen in 2 groepen (Security 5157); 6 van 6 Run Commands slaagden na het dichtzetten van de firewall' (Get-EndStateStatusText -EndState $result.EndState) 'de korte zin voor de regel van de test-VM'

        # Een ongezonde agent: de reden uit het besluit staat in de vaste regel en het is een waarschuwing.
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText -Fields @{ agent = 'unhealthy'; forbidden = 7 })))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $guard -Since $since -SinceSource 'apply-profile' -Split $split
        $unhealthy = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($unhealthy -match '(?m)^- agent aan het einde: ongezond\. \(7 regels met forbidden by its access permissions in de laatste 3 minuten; de heartbeat is oud\. Alleen gelezen: er is niets hersteld\.\)$') 'de vaste regel: ongezond, met de reden uit het besluit'
        $warnings = @(Get-EndStateWarning -EndState $result.EndState)
        Assert-True ($warnings.Count -eq 1 -and $warnings[0] -match '^Aan het einde van de test is de VM-agent ongezond volgens WaAppAgent\.log .* De pipeline heeft niets hersteld\.$') 'een waarschuwing, geen mislukte test'

        # De controle op mislukte verbindingen staat uit (geen net): de blokkade is niet gemeten.
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText -Fields @{ audit = 'none'; blocked = 0; blockedBefore = 0; blockedAfter = 0; groups = 0 } -Lines @('ENDSTATE begin', 'AUDIT Filtering Platform Connection: No Auditing', 'AGENT BESLUIT gezond: de agent logt'))))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $guard -Since $since -Split $split
        $off = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($off -match 'Geblokkeerde verbindingen \(Security 5157\): NIET gemeten\. De controle op mislukte verbindingen staat niet aan \(instelling: none\)') 'zonder controle: niet gemeten'
        Assert-True ($off -notmatch 'vanaf 2026-12-24') 'en geen venster dat iets suggereert'
        Assert-True ((Get-EndStateStatusText -EndState $result.EndState) -match 'blokkades NIET gemeten \(de controle op mislukte verbindingen stond niet aan\)') 'ook in de korte zin'

        # Uitgaand staat open (het veiligheidsnet herstelde de verbinding) of de firewall is uit.
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText -Fields @{ outbound = 'Allow'; firewallOn = 'false'; riseRules = -1 })))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $guard -Since $since -Split $split
        $open = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($open -match 'uitgaand standaard ALLOW op alle profielen: de firewall is aan het einde NIET dicht' -and $open -match 'de firewall staat op minstens een profiel UIT' -and $open -match 'het aantal regels rise-\* is niet gelezen') 'een open firewall wordt benoemd'

        # Zonder markeringen (de eerste start sloot de firewall niet af) en een firewall-stap die niet is geslaagd.
        $bare = New-TestGuard
        Add-VmGuardJournal -Guard $bare -Description 'probe uitvoeren' -Success $true
        Set-FakeAnswer -Answer @((New-Reply -StdOut (New-EndStateText)))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $bare -Since $since -Split $split
        $result.Firewall = [pscustomobject]@{ Ok = $true; Data = [pscustomobject]@{ applyStamp = '' }; Outcome = [pscustomobject]@{ State = 'mislukt' } }
        $result.Restarted = $false
        $noMark = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($noMark -match 'Run Command-stappen nadat de eerste start klaar was: niet vast te stellen\. Na de herstart: er was geen herstart in deze test\.') 'zonder markering: niet vast te stellen'
        Assert-True ($noMark -match 'De firewall-stap van de eerste start is niet als geslaagd vastgesteld' -and $noMark -notmatch 'terwijl de firewall dicht stond: dat is het bewijs') 'en geen bewijs dat de firewall dicht stond'

        # De eindstand die niet te lezen was.
        Set-FakeAnswer -Answer @((New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet'))
        $result.EndState = Get-EndState -Session (New-Session) -Guard $guard -Since $since
        $unread = (Get-EndStateSectionLine -Result $result) -join "`n"
        Assert-True ($unread -match '(?m)^- agent aan het einde: niet vast te stellen \(de eindstand is NIET gelezen: de Run Command mislukte: de VM antwoordt niet\)\.$' -and $unread -notmatch 'BLOKKADE|```text') 'niet gelezen: de vaste regel zegt dat het niet vast te stellen is'
        $unreadWarnings = @(Get-EndStateWarning -EndState $result.EndState)
        Assert-True ($unreadWarnings.Count -eq 1 -and $unreadWarnings[0] -match '^De eindstand van de firewall is niet gelezen: de Run Command mislukte: de VM antwoordt niet\.') 'met een waarschuwing'
        Assert-True ((Get-EndStateStatusText -EndState $result.EndState) -match '^niet gelezen \(') 'en de korte zin'
        Assert-Equal 0 @(Get-EndStateSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; EndState = $null })).Count 'zonder eindstand (de VM kwam er niet aan toe) is er geen sectie'
        Assert-Equal 0 @(Get-EndStateWarning -EndState $null).Count 'en geen waarschuwing'
    }

    if ($null -ne $windowsPowerShell) {
        Invoke-ImageTest -Name 'Het echte script in Windows PowerShell 5.1 en de parser van de pipeline: de uitvoer van de VM is geldig en geeft de sectie, ook bij een ongezonde agent' -Action {
            foreach ($mode in 'healthy', 'unhealthy') {
                $driverLines = [System.Collections.Generic.List[string]]::new()
                $driverLines.Add('$ErrorActionPreference = ''Stop''')
                $driverLines.Add('$RiseEndStateSince = ''2026-12-24T16:03:53Z''')
                $driverLines.Add('$RiseEndStateSplit = ''2026-12-24T16:30:00Z''')
                $driverLines.Add('$RiseEndStateAgentLog = ''C:\RISE-test\WaAppAgent.log''')
                $driverLines.Add('$mode = ''' + $mode + '''')
                $driverLines.Add('$app = ''\device\harddiskvolume4\windowsazure\guestagent_2.7.0_1\waappagent.exe''')
                $driverLines.Add('$RiseEndStateProviders = @{')
                $driverLines.Add('    Now = { [datetime] ''2026-12-24T16:40:00Z'' }')
                $driverLines.Add('    AuditGet = { ''Failure'' }')
                $driverLines.Add('    Profiles = { @(@{ Name = ''Domain''; Enabled = ''True''; In = ''Block''; Out = ''Block'' }, @{ Name = ''Private''; Enabled = ''True''; In = ''Block''; Out = ''Block'' }, @{ Name = ''Public''; Enabled = ''True''; In = ''Block''; Out = ''Block'' }) }')
                $driverLines.Add('    RiseRules = { @{ Total = 14; Enabled = 14 } }')
                $driverLines.Add('    Events = { param($Log, $Ids, $Since, $Max) $r = @(); for ($i = 0; $i -lt 5; $i++) { $r += @{ Time = ([datetime] ''2026-12-24T16:35:00Z'').AddSeconds(-1 * $i); Id = 5157; Props = @(''1'', $app, ''%%14593'', ''10.0.0.4'', ''49152'', ''168.63.129.16'', ''80'', ''6'', ''7'', ''%%14610'', ''48''); Message = '''' } }; $r }')
                $driverLines.Add('    AgentHealth = { param($Path, $Now, $WindowMinutes, $TailLines) $h = @{ Exists = $true; Read = 4000; Dated = 3990; InWindow = 41; Forbidden = 0; GoalState = 0; Newest = $Now.AddSeconds(-3); Heartbeat = $Now.AddSeconds(-40) }; if ($mode -eq ''unhealthy'') { $h.Forbidden = 7 }; $h }')
                $driverLines.Add('}')
                $driverLines.Add('& ''' + (Join-Path (Get-ImageRoot) 'build\runcommand\Read-EndState.ps1') + '''')
                $driver = $driverLines -join "`n"
                $file = Join-Path $work "end-$mode.ps1"
                [IO.File]::WriteAllText($file, $driver, [Text.UTF8Encoding]::new($false))
                $info = [Diagnostics.ProcessStartInfo]::new($windowsPowerShell.Source, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`"")
                [void] $info.EnvironmentVariables.Remove('PSModulePath')
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.UseShellExecute = $false
                $process = [Diagnostics.Process]::Start($info)
                $stdout = $process.StandardOutput.ReadToEnd()
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                Assert-Equal 0 $process.ExitCode "het script slaagt ($mode): $stderr"
                $parsed = ConvertFrom-EndStateOutput -Text $stdout.Trim()
                Assert-True ($parsed.Valid -and -not $parsed.Truncated) "de pipeline leest de echte uitvoer ($mode): $($stdout.Substring(0, [math]::Min(300, $stdout.Length)))"
                Assert-Equal $(if ($mode -eq 'healthy') { 'healthy' } else { 'unhealthy' }) $parsed.Data.agent "het besluit over de agent ($mode)"
                Assert-True ($parsed.Data.audit -eq 'failure' -and [int] $parsed.Data.blocked -eq 5 -and [int] $parsed.Data.blockedAfter -eq 5 -and [int] $parsed.Data.groups -eq 1 -and [int] $parsed.Data.riseRules -eq 14) "de aantallen ($mode)"
                Assert-True ($stdout.Length -lt 4096) 'de uitvoer past in de 4096 tekens van Run Command'
                $result = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Region = 'westeurope'; Restarted = $false; Firewall = $null; EndState = [pscustomobject]@{ Attempted = $true; Ok = $true; Detail = ''; Data = $parsed.Data; Lines = @($parsed.Lines); Truncated = $false; Since = $deployed; SinceSource = 'vm-uitrol'; Split = $null; AfterClosed = $null; AfterRestart = $null } }
                $section = (Get-EndStateSectionLine -Result $result) -join "`n"
                Assert-True ($section -match "(?m)^- agent aan het einde: $(if ($mode -eq 'healthy') { 'gezond' } else { 'ongezond' })\.") "de vaste regel in de sectie ($mode)"
                Assert-True ($section -match 'BLOKKADE 5x uit \\windowsazure\\guestagent_2\.7\.0_1\\waappagent\.exe -> 168\.63\.129\.16:80 TCP filter 7') "de groep van de VM staat in de sectie ($mode)"
            }
        }
    }
    else {
        'SKIP: powershell.exe ontbreekt; het echte script is niet in Windows PowerShell 5.1 gedraaid.' | Out-Host
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
