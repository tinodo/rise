Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# Wat de eerste start deed met de firewall (image/build/FirstBootFirewall.Lib.ps1): de resultaatregel van Read-FirstBootFirewall.ps1 lezen, de uitkomst en de zelfcontrole van
# de firewalltransactie bepalen, waarschuwen als de gegevens niet bij elkaar passen en de sectie van de samenvatting schrijven. De echte VM-scripts in Windows PowerShell 5.1 en
# in Constrained Language Mode staan in Test-BuildRunCommand.ps1; een volledige teststap met de scenario's (agent-unreachable, dns-unreachable, apply-failed, rollback-failed)
# staat in Test-BuildPostBuild.ps1. Er gaat niets naar Azure en alle wachttijden zijn nep.

$work = New-TestWorkspace
$script:Replies = [System.Collections.Generic.Queue[object]]::new()
$script:RunCalls = 0
$script:Slept = [System.Collections.Generic.List[int]]::new()

function New-ResultLine {
    param([hashtable] $Override = @{})
    $data = [ordered]@{
        ok = $true; firstBoot = 'found'; result = 'success'; failure = ''; applyStatus = 'success'; applyCode = 'applied'; failedStep = ''; failedCode = ''
        log = $true; selfCheck = 'info'; applied = $true; stepFailed = $false; expected = $true; expectedRules = 31; snapshot = $false
    }
    foreach ($key in $Override.Keys) { $data[$key] = $Override[$key] }
    return 'RISE-FIREWALLSTART ' + ($data | ConvertTo-Json -Compress)
}

# Een rapport zoals Get-FirstBootFirewallReport het maakt, uit een resultaatregel (en ruwe regels ervoor).
function New-Report {
    param([hashtable] $Override = @{}, [string[]] $Raw = @())
    $parsed = ConvertFrom-FirstBootFirewallOutput -Text ((@($Raw) + (New-ResultLine -Override $Override)) -join "`n")
    if (-not $parsed.Valid) { throw 'de testregel is ongeldig' }
    $outcome = Get-FirstBootFirewallOutcome -Data $parsed.Data
    return [pscustomobject]@{ Ok = $true; Detail = ''; Data = $parsed.Data; Lines = @($parsed.Lines); Outcome = $outcome; SelfCheck = (Get-FirstBootFirewallSelfCheck -Data $parsed.Data -Outcome $outcome) }
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-riseproof-image-1'; VmName = 'vm-risetest-1'; WorkDirectory = $work; Sleep = { param($Seconds) $script:Slept.Add([int] $Seconds) } }
}

# Run Command van de nep-VM: het volgende antwoord uit de rij (een object met Success, StdOut en Detail, of een scriptblock dat een fout gooit).
function Invoke-AzVmRunCommand {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $VmName,
        [Parameter(Mandatory)] [string] $ScriptText,
        [Parameter(Mandatory)] [string] $WorkDirectory,
        [string] $Description = '',
        [int] $TimeoutSeconds = 0
    )
    $script:RunCalls++
    if ($ScriptText -notmatch '(?m)^# Read-FirstBootFirewall\.ps1 - ') { throw 'het verkeerde script voor de VM' }
    $reply = $script:Replies.Dequeue()
    if ($reply -is [scriptblock]) { & $reply }
    return $reply
}

function New-Reply {
    param([string] $StdOut = '', [bool] $Success = $true, [string] $Detail = '', [bool] $Skipped = $false)
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

try {
    Invoke-ImageTest -Name 'De resultaatregel: geldig met alleen codes, getallen en true of false; elke afwijking maakt hem ongeldig' -Action {
        $text = "EERSTE START result=success; failure=; attempts=1; pendingReboot=False`nZELFCONTROLE 2026-12-24T09:07:50Z [INFO] firewall: controle als SYSTEM: wireserver-80=ok`n   `n" + (New-ResultLine)
        $parsed = ConvertFrom-FirstBootFirewallOutput -Text $text
        Assert-True $parsed.Valid 'een geldige regel'
        Assert-Equal 2 @($parsed.Lines).Count 'de ruwe regels komen mee (zonder lege regels)'
        Assert-True ($parsed.Lines[1] -match '^ZELFCONTROLE ') 'in volgorde'
        Assert-Equal 'applied' $parsed.Data.applyCode 'de code van de stap'
        Assert-Equal 31 ([int] $parsed.Data.expectedRules) 'het aantal regels'
        Assert-True ((ConvertFrom-FirstBootFirewallOutput -Text "$text`r`n").Valid) 'ook met CRLF'

        $invalid = @(
            @{ Name = 'result met een punt'; Override = @{ result = 'suc.cess' } },
            @{ Name = 'failure met een spatie'; Override = @{ failure = 'firewall agent' } },
            @{ Name = 'applyCode te lang'; Override = @{ applyCode = ('a' * 49) } },
            @{ Name = 'failedStep met een punt'; Override = @{ failedStep = 'a.b' } },
            @{ Name = 'firstBoot onbekend'; Override = @{ firstBoot = 'misschien' } },
            @{ Name = 'selfCheck onbekend'; Override = @{ selfCheck = 'fatal' } },
            @{ Name = 'log als tekst'; Override = @{ log = 'true' } },
            @{ Name = 'snapshot als getal'; Override = @{ snapshot = 1 } },
            @{ Name = 'expectedRules is geen getal'; Override = @{ expectedRules = 'veel' } })
        foreach ($case in $invalid) {
            Assert-True (-not (ConvertFrom-FirstBootFirewallOutput -Text (New-ResultLine -Override $case.Override)).Valid) "ongeldig: $($case.Name)"
        }
        foreach ($text in @('', 'geen resultaatregel', 'RISE-FIREWALLSTART {niet json}', 'RISE-FIREWALLSTART {"ok":true}')) {
            Assert-True (-not (ConvertFrom-FirstBootFirewallOutput -Text $text).Valid) "ongeldig: '$text'"
        }
        Assert-True (-not (ConvertFrom-FirstBootFirewallOutput -Text $null).Valid) 'geen tekst'
    }

    Invoke-ImageTest -Name 'De uitkomst van de firewall-stap: geslaagd, de vijf codes van apply-profile.ps1, een andere mislukking, een eerste start die er niet kwam en een die nog liep' -Action {
        $cases = @(
            @{ Name = 'geslaagd'; Override = @{}; State = 'geslaagd'; Code = ''; Text = 'de firewall-stap is GESLAAGD (stap apply-profile: applied)' },
            @{ Name = 'agent'; Override = @{ result = 'failed'; failure = 'firewall-agent-unreachable'; applyStatus = 'failed'; applyCode = 'firewall-agent-unreachable' }; State = 'mislukt'; Code = 'firewall-agent-unreachable'; Text = 'de firewall-stap MISLUKTE met de reden firewall-agent-unreachable' },
            @{ Name = 'dns'; Override = @{ result = 'failed'; failure = 'firewall-dns-unreachable'; applyStatus = 'failed'; applyCode = 'firewall-dns-unreachable' }; State = 'mislukt'; Code = 'firewall-dns-unreachable'; Text = 'de firewall-stap MISLUKTE met de reden firewall-dns-unreachable' },
            @{ Name = 'apply'; Override = @{ result = 'failed'; failure = 'firewall-apply-failed'; applyStatus = 'failed'; applyCode = 'firewall-apply-failed' }; State = 'mislukt'; Code = 'firewall-apply-failed'; Text = 'de firewall-stap MISLUKTE met de reden firewall-apply-failed' },
            @{ Name = 'rollback'; Override = @{ result = 'failed'; failure = 'firewall-rollback-failed'; applyStatus = 'failed'; applyCode = 'firewall-rollback-failed' }; State = 'mislukt'; Code = 'firewall-rollback-failed'; Text = 'de firewall-stap MISLUKTE met de reden firewall-rollback-failed' },
            @{ Name = 'trefwoord'; Override = @{ result = 'failed'; failure = 'firewall-keyword-empty'; applyStatus = 'failed'; applyCode = 'firewall-keyword-empty' }; State = 'mislukt'; Code = 'firewall-keyword-empty'; Text = 'de firewall-stap MISLUKTE met de reden firewall-keyword-empty' },
            @{ Name = 'andere code, firewall-stap'; Override = @{ result = 'failed'; failure = 'apply-profile-failed'; applyStatus = 'failed'; applyCode = 'apply-profile-failed'; stepFailed = $true }; State = 'mislukt'; Code = 'apply-profile-failed'; Text = 'de stap firewall van apply-profile.ps1 mislukte zonder een code die de pipeline kent' },
            @{ Name = 'andere stap van apply-profile'; Override = @{ result = 'failed'; failure = 'apply-profile-failed'; applyStatus = 'failed'; applyCode = 'apply-profile-failed'; stepFailed = $false }; State = 'mislukt'; Code = 'apply-profile-failed'; Text = 'apply-profile.ps1 mislukte in een andere stap dan de firewall' },
            @{ Name = 'apply failed zonder failure'; Override = @{ result = 'running'; failure = ''; applyStatus = 'failed'; applyCode = 'apply-error' }; State = 'mislukt'; Code = 'apply-error'; Text = '(reden in first-boot.json: apply-error)' },
            @{ Name = 'eerdere stap mislukt'; Override = @{ result = 'failed'; failure = 'entra-join-timeout'; applyStatus = 'absent'; applyCode = ''; failedStep = 'entra-join'; failedCode = 'entra-join-timeout' }; State = 'niet-bereikt'; Code = ''; Text = 'de eerste start stopte voor de firewall bij entra-join (entra-join-timeout) (reden in first-boot.json: entra-join-timeout)' },
            @{ Name = 'mislukt zonder stap'; Override = @{ result = 'failed'; failure = 'onbekend'; applyStatus = 'absent'; applyCode = '' }; State = 'niet-bereikt'; Code = ''; Text = 'de eerste start stopte voor de firewall bij een eerdere stap' },
            @{ Name = 'nog bezig'; Override = @{ result = 'running'; applyStatus = 'absent'; applyCode = ''; selfCheck = 'none'; applied = $false; expected = $false }; State = 'niet-klaar'; Code = ''; Text = 'de eerste start was nog niet klaar (result=running); de firewall-stap is niet vastgesteld' },
            @{ Name = 'first-boot.json ontbreekt'; Override = @{ firstBoot = 'missing'; result = ''; applyStatus = 'absent'; applyCode = ''; log = $false; selfCheck = 'none'; applied = $false; expected = $false }; State = 'niet-bereikt'; Code = ''; Text = 'first-boot.json ontbreekt: de eerste start heeft niets vastgelegd, dus de firewall is niet aan de beurt geweest' },
            @{ Name = 'first-boot.json onleesbaar'; Override = @{ firstBoot = 'unreadable'; result = ''; applyStatus = 'absent'; applyCode = '' }; State = 'onbekend'; Code = ''; Text = 'first-boot.json is niet te lezen als JSON: niet vast te stellen wat de firewall-stap deed' })
        foreach ($case in $cases) {
            $report = New-Report -Override $case.Override
            Assert-Equal $case.State $report.Outcome.State "$($case.Name): de uitkomst"
            Assert-Equal $case.Code $report.Outcome.Code "$($case.Name): de code"
            Assert-True ($report.Outcome.Text.Contains($case.Text)) "$($case.Name): de tekst ($($report.Outcome.Text))"
        }
    }

    Invoke-ImageTest -Name 'De zelfcontrole van de transactie: gelopen (info, warn, error) of niet gelopen met de reden, of niet vast te stellen' -Action {
        $cases = @(
            @{ Name = 'info'; Override = @{ selfCheck = 'info' }; Ran = $true; Text = 'gelopen en geslaagd' },
            @{ Name = 'warn'; Override = @{ selfCheck = 'warn' }; Ran = $true; Text = 'gelopen (met een waarschuwing)' },
            @{ Name = 'error'; Override = @{ selfCheck = 'error'; result = 'failed'; failure = 'firewall-agent-unreachable'; applyStatus = 'failed'; applyCode = 'firewall-agent-unreachable' }; Ran = $true; Text = 'gelopen en MISLUKT' },
            @{ Name = 'geen logboek'; Override = @{ selfCheck = 'none'; log = $false }; Ran = $null; Text = 'niet vast te stellen: apply-profile.log bestaat niet op de VM' },
            @{ Name = 'already-applied'; Override = @{ selfCheck = 'none'; applyCode = 'already-applied' }; Ran = $false; Text = 'niet gelopen in deze poging: apply-profile.ps1 sloeg het toepassen over (already-applied); de zelfcontrole van een eerdere poging telt' },
            @{ Name = 'niet bij de firewall'; Override = @{ selfCheck = 'none'; result = 'failed'; failure = 'entra-join-timeout'; applyStatus = 'absent'; applyCode = ''; failedStep = 'entra-join'; failedCode = 'entra-join-timeout' }; Ran = $false; Text = 'NIET gelopen: de eerste start kwam niet bij de firewall-stap' },
            @{ Name = 'apply-failed'; Override = @{ selfCheck = 'none'; result = 'failed'; failure = 'firewall-apply-failed'; applyStatus = 'failed'; applyCode = 'firewall-apply-failed' }; Ran = $false; Text = 'NIET gelopen: de transactie stopte voor de zelfcontrole (firewall-apply-failed)' },
            @{ Name = 'geslaagd zonder regel'; Override = @{ selfCheck = 'none' }; Ran = $false; Text = 'NIET gelopen: er staat geen regel "firewall: controle als SYSTEM" in apply-profile.log' })
        foreach ($case in $cases) {
            $report = New-Report -Override $case.Override
            Assert-True ($report.SelfCheck.Ran -eq $case.Ran) "$($case.Name): gelopen is $($case.Ran)"
            Assert-Equal $case.Text $report.SelfCheck.Text "$($case.Name): de tekst"
        }
        $status = Get-FirstBootFirewallStatusText -Firewall (New-Report -Override @{ selfCheck = 'info' })
        Assert-Equal 'de firewall-stap is GESLAAGD (stap apply-profile: applied); zelfcontrole van de transactie: gelopen en geslaagd' $status 'de zin voor de regel van de test-VM'
        Assert-Equal '' (Get-FirstBootFirewallStatusText -Firewall $null) 'zonder rapport geen zin'
        $unread = [pscustomobject]@{ Ok = $false; Detail = 'de Run Command mislukte: time-out'; Data = $null; Lines = @(); Outcome = $null; SelfCheck = $null }
        Assert-Equal 'niet gelezen (de Run Command mislukte: time-out)' (Get-FirstBootFirewallStatusText -Firewall $unread) 'een rapport dat niet gelezen is'
    }

    Invoke-ImageTest -Name 'Waarschuwingen: een geslaagde eerste start zonder zelfcontrole in het logboek en een momentopname die is blijven staan' -Action {
        $noCheck = New-Report -Override @{ selfCheck = 'none' }
        $warnings = @(Get-FirstBootFirewallWarning -Firewall $noCheck -FirstStartSucceeded $true)
        Assert-Equal 1 $warnings.Count 'een waarschuwing'
        Assert-True ($warnings[0] -match 'geen regel "firewall: controle als SYSTEM"') 'over de zelfcontrole'
        Assert-Equal 0 @(Get-FirstBootFirewallWarning -Firewall $noCheck -FirstStartSucceeded $false).Count 'bij een mislukte eerste start staat de reden al in de uitkomst'
        Assert-Equal 0 @(Get-FirstBootFirewallWarning -Firewall (New-Report -Override @{ selfCheck = 'none'; applyCode = 'already-applied' }) -FirstStartSucceeded $true).Count 'already-applied is geen waarschuwing: de zelfcontrole van een eerdere poging telt'
        Assert-Equal 0 @(Get-FirstBootFirewallWarning -Firewall (New-Report) -FirstStartSucceeded $true).Count 'een gewone geslaagde eerste start geeft geen waarschuwing'
        $left = @(Get-FirstBootFirewallWarning -Firewall (New-Report -Override @{ snapshot = $true }) -FirstStartSucceeded $true)
        Assert-Equal 1 $left.Count 'een momentopname die blijft staan'
        Assert-True ($left[0] -match 'firewall-before\.wfw .* staat nog op de VM terwijl de eerste start slaagde') 'met de tekst'
        Assert-Equal 0 @(Get-FirstBootFirewallWarning -Firewall $null -FirstStartSucceeded $true).Count 'zonder rapport'
        Assert-Equal 0 @(Get-FirstBootFirewallWarning -Firewall ([pscustomobject]@{ Ok = $false; Detail = 'x'; Data = $null; Lines = @(); Outcome = $null; SelfCheck = $null }) -FirstStartSucceeded $true).Count 'zonder gelezen rapport'
    }

    Invoke-ImageTest -Name 'Lezen: twee pogingen met wachten ertussen, een Run Command die niet antwoordt stopt bij Skipped, en een fout breekt het lezen niet af' -Action {
        $script:Slept.Clear()
        $script:RunCalls = 0
        $script:Replies.Clear()
        $script:Replies.Enqueue((New-Reply -StdOut 'RISE-FIREWALLSTART {"ok":true}'))
        $script:Replies.Enqueue((New-Reply -StdOut ("ZELFCONTROLE 2026-12-24T09:07:50Z [INFO] firewall: controle als SYSTEM: wireserver-80=ok`n" + (New-ResultLine))))
        $report = Get-FirstBootFirewallReport -Session (New-Session)
        Assert-True $report.Ok "de tweede poging slaagt ($($report.Detail))"
        Assert-Equal 2 $script:RunCalls 'twee Run Commands'
        Assert-Equal '5' ($script:Slept -join ' ') 'met vijf seconden ertussen (nepklok)'
        Assert-Equal 'geslaagd' $report.Outcome.State 'de uitkomst'
        Assert-Equal 1 @($report.Lines).Count 'de ruwe regel'

        $script:Slept.Clear(); $script:RunCalls = 0; $script:Replies.Clear()
        $script:Replies.Enqueue((New-Reply -StdOut 'onzin'))
        $script:Replies.Enqueue((New-Reply -StdOut 'nog meer onzin'))
        $report = Get-FirstBootFirewallReport -Session (New-Session)
        Assert-True (-not $report.Ok) 'geen geldige regel'
        Assert-True ($report.Detail -match '^geen geldige resultaatregel RISE-FIREWALLSTART \(uitvoer: 14 tekens in 1 regel\(s\); de tekst zelf wordt niet getoond\)$') "de reden: $($report.Detail)"
        Assert-Equal 2 $script:RunCalls 'twee pogingen'

        $script:Slept.Clear(); $script:RunCalls = 0; $script:Replies.Clear()
        $script:Replies.Enqueue((New-Reply -Success $false -Detail 'de aanroep verliep' -Skipped $true))
        $script:Replies.Enqueue((New-Reply -StdOut (New-ResultLine)))
        $report = Get-FirstBootFirewallReport -Session (New-Session)
        Assert-True (-not $report.Ok) 'een VM die niet bereikt wordt'
        Assert-Equal 1 $script:RunCalls 'Skipped: de bewaker gaf op, dus geen tweede aanroep'
        Assert-True ($report.Detail -match '^de Run Command mislukte: de aanroep verliep$') "de reden: $($report.Detail)"

        $script:RunCalls = 0; $script:Replies.Clear()
        $script:Replies.Enqueue((New-Reply -Success $false -Detail 'time-out'))
        $script:Replies.Enqueue((New-Reply -Success $false -Detail 'time-out'))
        $report = Get-FirstBootFirewallReport -Session (New-Session)
        Assert-True (-not $report.Ok -and $script:RunCalls -eq 2) 'twee pogingen zonder antwoord'

        $script:RunCalls = 0; $script:Replies.Clear()
        $script:Replies.Enqueue({ throw 'de test gooit een fout met id 00000000-0000-0000-0000-000000000777' })
        $report = Get-FirstBootFirewallReport -Session (New-Session)
        Assert-True (-not $report.Ok) 'een fout is geen uitkomst'
        Assert-True ($report.Detail -match '^het lezen brak af: ') 'het lezen brak af'
        Assert-True ((-not $report.Detail.Contains('000000000777')) -and $report.Detail.Contains('<id>')) 'het ID in de fout is gemaskeerd'
    }

    Invoke-ImageTest -Name 'De sectie van de samenvatting: wat de firewall-stap deed, de reden, wat die betekent, de zelfcontrole, de bestanden en de ruwe regels' -Action {
        $raw = @(
            'EERSTE START result=failed; failure=firewall-agent-unreachable; attempts=1; pendingReboot=False',
            'ZELFCONTROLE 2026-12-24T09:07:50Z [ERROR] firewall: controle als SYSTEM: wireserver-80=blocked; dns=ok',
            'TRANSACTIE 2026-12-24T09:07:55Z [ERROR] stap firewall mislukt: firewall-agent-unreachable: wireserver-80=blocked')
        $failed = New-Report -Raw $raw -Override @{ result = 'failed'; failure = 'firewall-agent-unreachable'; applyStatus = 'failed'; applyCode = 'firewall-agent-unreachable'; selfCheck = 'error'; applied = $false; stepFailed = $true; expected = $false; failedStep = 'apply-profile'; failedCode = 'firewall-agent-unreachable' }
        $result = [pscustomobject]@{ Index = 2; Gallery = 'rise_exam_standby'; Region = 'swedencentral'; Firewall = $failed }
        $section = (Get-FirstBootFirewallSectionLine -Result $result) -join "`n"
        Assert-True ($section -match '^#### Test-VM 2 \(gallery rise_exam_standby, regio swedencentral\)') 'de kop'
        Assert-True ($section -match '- Firewall-stap van de eerste start: de firewall-stap MISLUKTE met de reden firewall-agent-unreachable\. \(uit first-boot\.json en apply-profile\.log op de test-VM, die daarna wordt verwijderd\)') 'wat de stap deed, met de herkomst'
        Assert-True ($section -match '- Reden uit first-boot\.json: result=failed; failure=firewall-agent-unreachable; stap apply-profile=failed \(firewall-agent-unreachable\); eerste mislukte stap: apply-profile \(firewall-agent-unreachable\)\.') 'de reden'
        Assert-True ($section -match 'Wat die reden betekent \(volgens image/payload/README\.md, niet door de pipeline gemeten\): afsluitcode 21') 'wat de code betekent, met de bron'
        Assert-True ($section -match 'Zelfcontrole van de transactie \(Test-RiseAgentReachable als SYSTEM.*\): gelopen en MISLUKT\.') 'de zelfcontrole'
        Assert-True ($section -match 'er staat een regel "stap firewall mislukt"') 'de transactie'
        Assert-True ($section -match 'state\\firewall-expected\.json ontbreekt \(de transactie is niet geslaagd of niet gedraaid\); state\\firewall-before\.wfw ontbreekt') 'de bestanden'
        Assert-True ($section -match '(?s)```text\r?\nEERSTE START .*ZELFCONTROLE .*TRANSACTIE .*```') 'de ruwe regels in een blok'
        Assert-True ($section -match 'Niet gemeten: de zelfcontrole bewijst alleen de WireServer en DNS als SYSTEM') 'met de grens van wat ze bewijst'

        $ok = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Region = 'westeurope'; Firewall = (New-Report -Raw @('ZELFCONTROLE 2026-12-24T09:07:50Z [INFO] firewall: controle als SYSTEM: wireserver-80=ok')) }
        $okSection = (Get-FirstBootFirewallSectionLine -Result $ok) -join "`n"
        Assert-True ($okSection -match 'de firewall-stap is GESLAAGD \(stap apply-profile: applied\)') 'geslaagd'
        Assert-True (-not ($okSection -match 'Wat die reden betekent')) 'zonder uitleg van een code: er is geen mislukking'
        Assert-True ($okSection -match 'state\\firewall-expected\.json bestaat \(31 regels;') 'het bestand van de transactie'

        $unread = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Region = 'westeurope'; Firewall = [pscustomobject]@{ Ok = $false; Detail = 'de Run Command mislukte: time-out'; Data = $null; Lines = @(); Outcome = $null; SelfCheck = $null } }
        $unreadSection = (Get-FirstBootFirewallSectionLine -Result $unread) -join "`n"
        Assert-True ($unreadSection -match 'De firewall van de eerste start is NIET gelezen: de Run Command mislukte: time-out\. Wat de eerste start met de firewall deed, is dus niet vastgesteld\.') 'niet gelezen is niet vastgesteld, niet "geslaagd"'
        Assert-Equal 0 @(Get-FirstBootFirewallSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r' })).Count 'zonder rapport geen sectie'

        foreach ($text in @($section, $okSection, $unreadSection)) {
            Assert-True ($text -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII in de sectie (Nederlandse tekst zonder accenten)'
            Assert-True ($text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen GUID in de sectie'
        }
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
