Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De HERSTEL- EN DIAGNOSELADDER van de kanarie, kant van de pipeline (CanaryLadder.Lib.ps1): de uitvoer van het script, de stappen (de staat lezen, de dienst herstarten, gpupdate, de herstart van de VM) met na elke stap een korte
# kanarie, de plaats in de test (stap 1 direct na de kanarie, de rest aan het einde), de tijdsbewaking, de bewaker van de VM en de sectie. De ladder draait alleen als de kanarie nooit blokkeerde. Het script voor de VM staat in
# Test-BuildLadderScript.vm.ps1. De gegevens zijn gemaakt; wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd. Wat de echte VM bij sc stop appidsvc, gpupdate en een herstart doet, is hier NIET gemeten.

$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$guid = '00000000-0000-0000-0000-000000000802'
$sha = 'ab' * 32
$script:Now = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', [DateTimeKind]::Utc)
$script:Calls = [System.Collections.Generic.List[object]]::new()
$script:Order = [System.Collections.Generic.List[string]]::new()
$script:Sleeps = [System.Collections.Generic.List[double]]::new()
$script:CanaryKinds = [System.Collections.Generic.List[string]]::new()
$script:PartReplies = @{}
$script:RestartOk = $true
$script:RestartThrows = $false
$script:AgentReady = $true

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

# De kopregel van de kanarie zoals Run-EnforcementCanary.ps1 hem geeft, met een leeg resultaatbestand (lengte 0: er zijn geen stukken om op te halen).
function New-CanaryReply {
    param([string] $Kind, [int] $Seconds)
    $fields = switch ($Kind) {
        'blocked' { '"enforced":true,"stop":"blocked","attempts":3,"failed":0,"first":30,"last":60,"blockedAt":60,"blockedApply":520' }
        'fails' { '"enforced":false,"stop":"fails","attempts":3,"failed":3,"first":30,"last":60,"blockedAt":-1,"blockedApply":-1' }
        default { '"enforced":false,"stop":"limit","attempts":7,"failed":0,"first":30,"last":120,"blockedAt":-1,"blockedApply":-1' }
    }
    return ('Kanarie: x' + "`n" + 'RISE-CANARY {"ok":true,"action":"canary",' + $fields + ',"minutes":12,"seconds":' + $Seconds + ',"cleanup":true,"lines":0,"length":0,"sha256":"' + $sha + '","clipped":false}')
}

# De uitvoer van een deel van Run-CanaryLadder.ps1.
function New-LadderReply {
    param([string] $Part, [string[]] $Lines = @(), [string] $Json = '')
    if (-not $Json) {
        $Json = switch ($Part) {
            'service' { '{"ok":true,"part":"service","boot":1,"services":2,"events":3,"limited":false}' }
            'policy' { '{"ok":true,"part":"policy","keys":2,"files":2,"effective":5,"limited":false}' }
            'grouppolicy' { '{"ok":true,"part":"grouppolicy","entries":13,"srpv2":6,"edge":6,"gptVersion":65537,"extensions":4,"limited":false}' }
            'appidsvc' { '{"ok":true,"part":"appidsvc","stopExit":5,"startExit":1056,"stopped":false,"running":true,"pidBefore":1234,"pidAfter":1234,"reloads":0,"limited":false}' }
            'gpupdate' { '{"ok":true,"part":"gpupdate","exit":0,"seconds":12,"reloads":1,"limited":false}' }
            default { '{"ok":true,"part":"' + $Part + '","limited":false}' }
        }
    }
    if ($Lines.Count -eq 0) { $Lines = @("TIJD nu=2026-12-25T12:00:00Z", "REGEL deel $Part") }
    return (("LADDER begin $Part") + "`n" + ($Lines -join "`n") + "`n" + 'RISE-LADDER ' + $Json)
}

# Een nepvervanger voor Invoke-AzVmRunCommand: de kanarie (een soort per aanroep uit $script:CanaryKinds, standaard never), een deel van Run-CanaryLadder.ps1 en de momentopname van de tijden. Elke aanroep telt als een
# stap in $script:Order.
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:Calls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    if ($ScriptText -match '(?m)^# Run-EnforcementCanary\.ps1 - ') {
        $seconds = 720
        if ($ScriptText -match '(?m)^\$RiseCanarySeconds = (\d+)') { $seconds = [int] $Matches[1] }
        $kind = 'never'
        if ($script:CanaryKinds.Count -gt 0) { $kind = $script:CanaryKinds[0]; $script:CanaryKinds.RemoveAt(0) }
        $script:Order.Add("canary:${seconds}:$kind")
        $script:Now = $script:Now.AddSeconds($seconds + 60)
        if ($kind -eq 'skipped') { return (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'de bewaker van de VM gaf op') }
        if ($kind -eq 'run-fails') { return (New-Reply -StdOut '' -Success $false -Detail 'Run Command mislukte') }
        return (New-Reply -StdOut (New-CanaryReply -Kind $kind -Seconds $seconds))
    }
    if ($ScriptText -match "(?m)^\`$RiseLadderPart = '([a-z]+)'") {
        $part = $Matches[1]
        $script:Order.Add("ladder:$part")
        $script:Now = $script:Now.AddSeconds(45)
        $answer = $script:PartReplies[$part]
        if ($answer -is [scriptblock]) { return (& $answer) }
        if ($answer -is [string]) { return (New-Reply -StdOut $answer) }
        if ($null -ne $answer) { return $answer }
        return (New-Reply -StdOut (New-LadderReply -Part $part))
    }
    if ($ScriptText -match "(?m)^\`$RiseTimelinePart = '([a-z]+)'") {
        $script:Order.Add("timeline")
        return (New-Reply -StdOut '' -Success $false -Detail 'geen antwoord in de test')
    }
    return (New-Reply -StdOut '')
}

function Restart-AzTestVm {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName)
    $script:Order.Add('restart')
    if ($script:RestartThrows) { throw 'az kapot' }
    return [pscustomobject]@{ Success = $script:RestartOk; SafeError = $(if ($script:RestartOk) { '' } else { 'herstart mislukt' }) }
}

function Wait-AzVmAgentReady {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [int] $TimeoutMinutes = 15, [int] $IntervalSeconds = 30, [scriptblock] $Sleep, [scriptblock] $Clock)
    $script:Order.Add('agent-ready')
    $script:Now = $script:Now.AddSeconds(95)
    return [pscustomobject]@{ Ready = $script:AgentReady; Status = $(if ($script:AgentReady) { 'Ready' } else { 'Not Ready' }); WaitedSeconds = 95 }
}

function Reset-Fake {
    $script:Now = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', [DateTimeKind]::Utc)
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:Order = [System.Collections.Generic.List[string]]::new()
    $script:Sleeps = [System.Collections.Generic.List[double]]::new()
    $script:CanaryKinds = [System.Collections.Generic.List[string]]::new()
    $script:PartReplies = @{}
    $script:RestartOk = $true
    $script:RestartThrows = $false
    $script:AgentReady = $true
    Set-RunDeadline -Utc $null
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-ladder-test'); Sleep = { param($s) $script:Sleeps.Add([double] $s) }; Clock = { $script:Now } }
}

# Een kanarie die na het hele venster nooit blokkeerde (de aanleiding van de ladder) en de staat van stap 1 zoals Invoke-EarlyCanaryStep hem bewaart.
function New-NeverCanary {
    $canary = New-CanarySkipped -Reason ''
    $canary.Attempted = $true
    $canary.Ok = $true
    $canary.Stop = 'limit'
    $canary.Attempts = 29
    $canary.First = 42
    $canary.Last = 762
    $canary.Cleanup = $true
    return $canary
}
function New-ReadObject {
    $read = [pscustomobject]@{ Attempted = $true; Detail = ''; StartedUtc = $null; FinishedUtc = $null; Parts = @() }
    $read.Parts = @(
        [pscustomobject]@{ Part = 'service'; Attempted = $true; Ok = $true; Skipped = $false; Detail = ''; Data = $null; Lines = @('SERVICE appidsvc sc=0 toestand=RUNNING win32=0 pid=1234', ('EVENTS EXE and DLL gelezen=3 8001=3[x] ' + $mail + ' {' + $guid + '} ' + $usersRoot + 'jan.jansen\x')); StartedUtc = $null; FinishedUtc = $null }
        [pscustomobject]@{ Part = 'policy'; Attempted = $true; Ok = $true; Skipped = $false; Detail = ''; Data = $null; Lines = @('REGISTER Srp\Gp waarden=0 sleutels=2 onderliggende=Exe(sleutels=3,waarden=1)', 'EFFECTIEF Exe EnforcementMode=Enabled regels=45'); StartedUtc = $null; FinishedUtc = $null }
        [pscustomobject]@{ Part = 'grouppolicy'; Attempted = $true; Ok = $true; Skipped = $false; Detail = ''; Data = $null; Lines = @('SERVICE gpsvc sc=0 toestand=RUNNING win32=0 pid=980', 'POL Registry.pol kop=PReg versie=1 ingangen=13 sleutels=10 aanwijzingen=1', 'GPT gpt.ini versie=65537 computer=1 gebruiker=1 overige-velden=geen'); StartedUtc = $null; FinishedUtc = $null })
    return $read
}
function New-NeverEarly {
    param([object] $Read = $null)
    return [pscustomobject]@{ Attempted = $true; When = 'x'; Detail = ''; Timeline = $null; SnapshotUtc = $null; Canary = (New-NeverCanary); Ladder = $(if ($null -ne $Read) { $Read } else { (New-ReadObject) }) }
}

Invoke-ImageTest -Name 'De uitvoer van het script: de resultaatregel RISE-LADDER moet kloppen (ok, het deel en limited), de regels zijn gemaskeerd en een afgekapte uitvoer wordt herkend' -Action {
    $ok = ConvertFrom-LadderOutput -Text (New-LadderReply -Part 'service' -Lines @(("EVENTS x $mail {$guid} $usersRoot" + 'jan.jansen\x'), 'REGEL twee')) -Part 'service'
    Assert-True ($ok.Valid -and -not $ok.Truncated -and $ok.Data.events -eq 3 -and $ok.Lines.Count -eq 2) 'een geldig deel'
    $text = $ok.Lines -join "`n"
    Assert-True (-not $text.Contains($mail) -and -not $text.Contains($guid) -and -not $text.Contains('jan.jansen')) "de regels zijn gemaskeerd`n$text"
    Assert-True (-not (ConvertFrom-LadderOutput -Text (New-LadderReply -Part 'service') -Part 'policy').Valid) 'het deel moet het gevraagde deel zijn'
    Assert-True (-not (ConvertFrom-LadderOutput -Text (New-LadderReply -Part 'service' -Json '{"ok":true,"part":"service"}') -Part 'service').Valid) 'zonder limited is de resultaatregel ongeldig'
    Assert-True (-not (ConvertFrom-LadderOutput -Text (New-LadderReply -Part 'service' -Json '{"ok":false,"part":"service","limited":false}') -Part 'service').Valid) 'ok moet true zijn'
    Assert-True (-not (ConvertFrom-LadderOutput -Text 'RISE-LADDER {kapot' -Part 'service').Valid) 'geen geldige JSON'
    Assert-True (-not (ConvertFrom-LadderOutput -Text '' -Part 'service').Valid -and -not (ConvertFrom-LadderOutput -Text $null -Part 'service').Valid) 'lege uitvoer'
    $cut = ConvertFrom-LadderOutput -Text ("REGEL laatste`nRISE-LADDER " + '{"ok":true,"part":"service","limited":false}') -Part 'service'
    Assert-True ($cut.Valid -and $cut.Truncated) 'zonder de beginregel is de uitvoer afgekapt (Run Command houdt het einde over)'
}

Invoke-ImageTest -Name 'Een deel lezen: het voorvoegsel van de pipeline, de resultaatregel, een tweede poging voor wat leest, geen tweede poging voor wat iets doet en de bewaker van de VM' -Action {
    Reset-Fake
    $part = Read-LadderPart -Session (New-Session) -Part 'service' -Description 'x' -Attempts 2
    Assert-True ($part.Ok -and $part.Attempted -and -not $part.Skipped -and $part.Lines.Count -eq 2 -and $part.Data.part -eq 'service') 'het deel is gelezen'
    Assert-Equal 1 $script:Calls.Count 'een Run Command'
    Assert-True ($script:Calls[0].Text.StartsWith("`$RiseLadderPart = 'service'`n# Run-CanaryLadder.ps1 - ") -and $script:Calls[0].Timeout -eq 300) 'het voorvoegsel, dan de eerste regel van het script (het kenmerk), en de limiet'
    Assert-True ($script:Calls[0].Text.Length -lt 40000) "de scripttekst blijft onder ongeveer 40 KB ($($script:Calls[0].Text.Length) tekens)"
    Assert-True (@($script:Calls[0].Text -split "`n" | Where-Object { $_.TrimStart().StartsWith('#') }).Count -eq 1) 'zonder commentaar, op de eerste regel na'
    Assert-True (@($script:Calls[0].Text -split "`n" | Where-Object { $_ -match '^\s' }).Count -eq 0) 'en zonder inspringing (dat houdt de tekst onder de 40 KB)'
    $tokenize = {
        param([string] $Source)
        $tokens = $null
        $errors = $null
        [void] [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref] $tokens, [ref] $errors)
        [pscustomobject]@{ Errors = @($errors).Count; Tokens = @($tokens | Where-Object { $_.Kind -notin 'Comment', 'NewLine', 'EndOfInput' } | ForEach-Object { $_.Text }) }
    }
    $sentTokens = & $tokenize (Get-LayersScriptText -Name 'Run-CanaryLadder.ps1' -TrimIndent)
    $originalTokens = & $tokenize (Get-RunCommandScriptText -Name 'Run-CanaryLadder.ps1')
    Assert-True ($sentTokens.Errors -eq 0 -and $originalTokens.Errors -eq 0 -and $sentTokens.Tokens.Count -eq $originalTokens.Tokens.Count -and (($sentTokens.Tokens -join "`n") -ceq ($originalTokens.Tokens -join "`n"))) 'de tokens van de verzonden tekst zijn gelijk aan die van het script (alleen commentaar en inspringing vallen weg)'

    Reset-Fake
    $count = 0
    $script:PartReplies['service'] = { $script:ReplyCount = $script:ReplyCount + 1; if ($script:ReplyCount -eq 1) { New-Reply -StdOut 'geen resultaatregel' } else { New-Reply -StdOut (New-LadderReply -Part 'service') } }
    $script:ReplyCount = 0
    $again = Read-LadderPart -Session (New-Session) -Part 'service' -Description 'x' -Attempts 2
    Assert-True ($again.Ok -and $script:Calls.Count -eq 2 -and @($script:Sleeps).Count -eq 1 -and $script:Sleeps[0] -eq 10) 'een tweede poging na 10 seconden voor wat leest'
    Reset-Fake
    $script:PartReplies['appidsvc'] = (New-Reply -StdOut 'rommel')
    $once = Read-LadderPart -Session (New-Session) -Part 'appidsvc' -Description 'x'
    Assert-True (-not $once.Ok -and $script:Calls.Count -eq 1 -and $once.Detail -match 'geen geldige resultaatregel RISE-LADDER voor het deel appidsvc') "een deel dat iets doet, draait een keer`n$($once.Detail)"
    Reset-Fake
    $script:PartReplies['gpupdate'] = (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'de bewaker van de VM gaf op')
    $skipped = Read-LadderPart -Session (New-Session) -Part 'gpupdate' -Description 'x' -Attempts 2
    Assert-True ($skipped.Skipped -and -not $skipped.Ok -and $script:Calls.Count -eq 1) 'de bewaker die opgaf: geen tweede poging'
    Reset-Fake
    $script:PartReplies['gpupdate'] = (New-Reply -StdOut '' -Success $false -Detail 'Run Command mislukte')
    $failed = Read-LadderPart -Session (New-Session) -Part 'gpupdate' -Description 'x'
    Assert-True (-not $failed.Ok -and -not $failed.Skipped -and $failed.Detail -eq 'de Run Command mislukte: Run Command mislukte') 'een Run Command die mislukte'
}

Invoke-ImageTest -Name 'Wanneer de ladder draait: alleen als de kanarie nooit blokkeerde; direct na de kanarie wordt de staat gelezen (stap 1, alleen lezen) en in elke andere uitkomst gebeurt er niets' -Action {
    $kinds = @{ blocked = $false; fails = $false; never = $true }
    foreach ($kind in 'blocked', 'fails', 'never') {
        Reset-Fake
        $script:CanaryKinds.Add($kind)
        $early = Invoke-EarlyCanaryStep -Session (New-Session) -When 'test'
        $ladder = $early.Ladder
        if ($kinds[$kind]) {
            Assert-True ($null -ne $ladder -and @($ladder.Parts).Count -eq 3 -and @($ladder.Parts | Where-Object { $_.Ok }).Count -eq 3) "de kanarie ($kind): de staat is gelezen"
            Assert-Equal 'canary:720:never,timeline,timeline,ladder:service,ladder:policy,ladder:grouppolicy' ($script:Order -join ',') 'eerst de kanarie, dan de momentopname van de tijden (twee pogingen: de nep geeft geen antwoord), dan de staat (de delen service, policy en grouppolicy)'
            Assert-True (Test-CanaryLadderTriggered -Early $early) 'de ladder is nodig'
        }
        else {
            Assert-True ($null -eq $ladder -and -not (Test-CanaryLadderTriggered -Early $early)) "de kanarie ($kind): geen ladder"
            Assert-Equal 0 @($script:Order | Where-Object { $_ -like 'ladder:*' }).Count 'en er draait niets van de ladder'
        }
    }
    foreach ($kind in 'run-fails', 'skipped') {
        Reset-Fake
        $script:CanaryKinds.Add($kind)
        $early = Invoke-EarlyCanaryStep -Session (New-Session) -When 'test'
        Assert-True ($null -eq $early.Ladder -and -not (Test-CanaryLadderTriggered -Early $early)) "een kanarie die niet draaide ($kind): NIET gemeten, dus ook geen ladder"
    }
    Reset-Fake
    Set-RunDeadline -Utc $script:Now.AddMinutes(10)
    $short = Invoke-EarlyCanaryStep -Session (New-Session) -When 'test'
    Assert-True ($null -eq $short.Ladder -and -not (Test-CanaryLadderTriggered -Early $short) -and $short.Canary.Skipped) 'een kanarie die door tijdgebrek is overgeslagen: geen ladder'
    Assert-True (-not (Test-CanaryLadderTriggered -Early $null) -and -not (Test-CanaryLadderTriggered -Early ([pscustomobject]@{ Attempted = $true })) -and -not (Invoke-CanaryLadder -Session (New-Session) -Early ([pscustomobject]@{ Attempted = $true; Canary = $null }))) 'zonder kanarie of zonder uitkomst never: geen ladder (Invoke-CanaryLadder geeft $null)'
    Reset-Fake
    $script:CanaryKinds.Add('never')
    $broken = Invoke-EarlyCanaryStep -Session (New-Session) -When 'test'
    Assert-True ($broken.Canary.Ok) 'de kanarie zelf is intact na het lezen van de staat'
    Reset-Fake
    $script:CanaryKinds.Add('never')
    $script:PartReplies['service'] = (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'de bewaker van de VM gaf op')
    $guarded = Invoke-EarlyCanaryStep -Session (New-Session) -When 'test'
    Assert-True (@($guarded.Ladder.Parts).Count -eq 3 -and $guarded.Ladder.Parts[0].Skipped -and -not $guarded.Ladder.Parts[1].Attempted -and -not $guarded.Ladder.Parts[2].Attempted -and $guarded.Ladder.Parts[1].Detail -match 'bewaker' -and $guarded.Ladder.Parts[2].Detail -match 'bewaker' -and @($script:Order | Where-Object { $_ -in 'ladder:policy', 'ladder:grouppolicy' }).Count -eq 0) 'de bewaker die opgaf: de overige delen zijn overgeslagen'
}

Invoke-ImageTest -Name 'De ladder, alles zonder herstel: vier stappen in volgorde, elke stap met een korte kanarie (90 seconden, elke 15 seconden; na de herstart 180), en geen herstel vastgesteld' -Action {
    Reset-Fake
    $early = New-NeverEarly
    $ladder = Invoke-CanaryLadder -Session (New-Session) -Early $early
    Assert-True ($ladder.Attempted -and $ladder.Triggered -and $ladder.Skipped -eq '' -and $ladder.Detail -eq '' -and @($ladder.Steps).Count -eq 4 -and $ladder.FirstRepair -eq 0) "vier stappen, geen herstel`n$($ladder | ConvertTo-Json -Depth 3 -Compress)"
    Assert-Equal 'canary:90:never,ladder:appidsvc,canary:90:never,ladder:gpupdate,canary:90:never,restart,agent-ready,canary:180:never' ($script:Order -join ',') 'de volgorde: de baseline, de dienst, gpupdate en de herstart, elk met een kanarie'
    $canaries = @($script:Calls | Where-Object { $_.Text -match '(?m)^# Run-EnforcementCanary\.ps1 - ' })
    Assert-Equal 4 $canaries.Count 'vier korte kanaries'
    foreach ($index in 0..2) {
        Assert-True ($canaries[$index].Text.StartsWith("`$RiseCanaryMinutes = 12`n`$RiseCanarySeconds = 90`n`$RiseCanaryInterval = 15`n`$RiseCanaryJitter = 0`n# Run-EnforcementCanary.ps1 - ") -and $canaries[$index].Timeout -eq 270) "kanarie $($index + 1): 90 seconden, een poging elke 15 seconden, zonder uitloop, limiet 270"
    }
    Assert-True ($canaries[3].Text.StartsWith("`$RiseCanaryMinutes = 12`n`$RiseCanarySeconds = 180`n`$RiseCanaryInterval = 15`n`$RiseCanaryJitter = 0`n") -and $canaries[3].Timeout -eq 360) 'na de herstart: 180 seconden'
    $steps = @($ladder.Steps)
    Assert-True ($steps[0].Executed -eq $false -and $steps[1].Executed -and $steps[2].Executed -and $steps[3].Executed -and $steps[1].Part.Data.stopExit -eq 5 -and $steps[2].Part.Data.exit -eq 0 -and $steps[3].Restart.Ok -and $steps[3].Restart.Ready -and $steps[3].Restart.WaitedSeconds -eq 95) 'wat elke stap deed'
    foreach ($step in $steps) { Assert-True ($step.Canary.Ok -and -not $step.Skipped -and (Get-LadderStepOutcome -Step $step).Kind -eq 'never') "stap $($step.Number): de kanarie blokkeerde niet" }
    Assert-Equal 'geen enkele stap herstelde de handhaving: de kanarie werd na elke stap (ook na de herstart van de VM) niet geblokkeerd' (Get-CanaryLadderConclusion -Ladder $ladder) 'de uitkomst'
    Assert-True ($ladder.Read -eq $early.Ladder) 'de staat van stap 1 hoort bij de ladder'
    Assert-Equal 0 @($script:Sleeps).Count 'zonder herstart van de kanarie geen pauzes'
}

Invoke-ImageTest -Name 'De ladder: blokkeert AppLocker aan het einde al bij stap 1, dan is er niets te herstellen en blijven de stappen 2 tot 4 achterwege; blokkeert een latere stap, dan is dat het eerste herstel' -Action {
    Reset-Fake
    $script:CanaryKinds.Add('blocked')
    $ladder = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-Equal 'canary:90:blocked' ($script:Order -join ',') 'alleen de baseline draait'
    $steps = @($ladder.Steps)
    Assert-True ($ladder.FirstRepair -eq 1 -and $steps.Count -eq 4 -and (Get-LadderStepOutcome -Step $steps[0]).Kind -eq 'blocked' -and $steps[1].Skipped -match 'niets te herstellen' -and $steps[2].Skipped -and $steps[3].Skipped) 'stap 1 blokkeerde al: de rest is niet uitgevoerd, met de reden'
    Assert-True ((Get-CanaryLadderConclusion -Ladder $ladder) -match 'herstelde zich vanzelf in de tijd tussen de kanarie en het einde van de test') 'de uitkomst zegt dat de handhaving zich vanzelf herstelde'

    foreach ($repair in 2, 3, 4) {
        Reset-Fake
        foreach ($i in 1..4) { $script:CanaryKinds.Add($(if ($i -eq $repair) { 'blocked' } else { 'never' })) }
        $ladder = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
        Assert-True ($ladder.FirstRepair -eq $repair -and @($ladder.Steps | Where-Object { $_.Executed -or $_.Number -eq 1 }).Count -eq 4) "het eerste herstel kwam na stap $repair, alle stappen zijn doorlopen"
        $conclusion = Get-CanaryLadderConclusion -Ladder $ladder
        Assert-True ($conclusion -match "^het eerste herstel kwam na stap $repair \(" -and $conclusion.Contains([string] $script:LadderStepName[$repair])) "de uitkomst noemt stap ${repair}: $conclusion"
    }
    Reset-Fake
    foreach ($i in 1..4) { $script:CanaryKinds.Add($(if ($i -ge 3) { 'blocked' } else { 'never' })) }
    $later = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-Equal 3 $later.FirstRepair 'een blokkade na een latere stap telt niet als eerste herstel'
}

Invoke-ImageTest -Name 'De ladder: een Run Command die mislukt, een herstart die mislukt of een agent die niet terugkomt is NIET gemeten en geen fout, en een tweede poging van de kanarie na de herstart' -Action {
    Reset-Fake
    $script:PartReplies['appidsvc'] = (New-Reply -StdOut '' -Success $false -Detail 'Run Command mislukte')
    $ladder = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $steps = @($ladder.Steps)
    Assert-True (-not $steps[1].Executed -and $steps[1].Canary.Ok -and (Get-LadderStepCodeText -Step $steps[1]) -match 'NIET vastgesteld' -and $steps[2].Executed) 'stap 2: het script gaf geen antwoord, dus NIET vastgesteld dat hij is uitgevoerd; de kanarie en de volgende stappen draaien toch'

    Reset-Fake
    $script:RestartOk = $false
    $failedRestart = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $step4 = @($failedRestart.Steps)[3]
    Assert-True (-not $step4.Executed -and $null -eq $step4.Canary -and $step4.Detail -eq 'de herstart mislukte: herstart mislukt' -and (Get-LadderStepOutcome -Step $step4).Text -match 'NIET gemeten: er is geen kanarie gedraaid \(de herstart mislukte') 'een herstart die mislukt: geen kanarie'
    Assert-True ((Get-CanaryLadderConclusion -Ladder $failedRestart) -match 'geen herstel vastgesteld, maar 1 van de 4 stappen zijn niet \(volledig\) gemeten: stap 4') 'de uitkomst zegt dat stap 4 niet gemeten is'

    Reset-Fake
    $script:AgentReady = $false
    $noAgent = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $step4 = @($noAgent.Steps)[3]
    Assert-True ($step4.Executed -and -not $step4.Restart.Ready -and $null -eq $step4.Canary -and $step4.Detail -match 'niet Ready binnen') 'een agent die niet terugkomt: geen kanarie, wel gemeld'
    Assert-True ((Get-LadderStepCodeText -Step $step4) -match 'VM-agent Ready: NIET binnen de tijd') 'de tabel zegt het'

    Reset-Fake
    $script:CanaryKinds.AddRange([string[]] @('never', 'never', 'never', 'run-fails', 'never'))
    $retried = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $step4 = @($retried.Steps)[3]
    Assert-True ($step4.Canary.Ok -and $retried.FirstRepair -eq 0 -and @($script:Order | Where-Object { $_ -like 'canary:180:*' }).Count -eq 2 -and @($script:Sleeps).Count -eq 1 -and $script:Sleeps[0] -eq 30) 'na de herstart een tweede poging van de kanarie na 30 seconden (de agent meldt Ready iets voor hij Run Commands uitvoert)'
    Reset-Fake
    $script:CanaryKinds.AddRange([string[]] @('never', 'never', 'never', 'run-fails', 'run-fails'))
    $twice = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-True (-not @($twice.Steps)[3].Canary.Ok -and (Get-LadderStepOutcome -Step @($twice.Steps)[3]).Kind -eq 'failed' -and @($script:Order | Where-Object { $_ -like 'canary:180:*' }).Count -eq 2) 'twee mislukte pogingen: de kanarie van stap 4 is NIET gemeten'

    Reset-Fake
    $script:RestartThrows = $true
    $threw = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-True ($threw.Detail -eq '' -and @($threw.Steps)[3].Detail -match '^de stap brak af: az kapot' -and @($threw.Steps).Count -eq 4) 'een uitzondering in een stap breekt de ladder niet af'
}

Invoke-ImageTest -Name 'De ladder en de bewaker van de VM: zodra de agent niet antwoordt (de bewaker gaf op) gaat de ladder niet verder en wordt de VM niet herstart' -Action {
    Reset-Fake
    $script:CanaryKinds.AddRange([string[]] @('never', 'skipped'))
    $ladder = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $steps = @($ladder.Steps)
    Assert-Equal 'canary:90:never,ladder:appidsvc,canary:90:skipped' ($script:Order -join ',') 'na de kanarie van stap 2 gaat het niet verder'
    Assert-True ($steps[1].Canary.RunSkipped -and $steps[2].Skipped -match 'bewaker van de VM gaf op' -and $steps[3].Skipped -match 'bewaker van de VM gaf op' -and @($script:Order | Where-Object { $_ -eq 'restart' }).Count -eq 0) 'stap 3 en 4 zijn niet uitgevoerd en de VM is niet herstart'
    Reset-Fake
    $script:PartReplies['appidsvc'] = (New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'de bewaker van de VM gaf op')
    $partGuard = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-Equal 'canary:90:never,ladder:appidsvc' ($script:Order -join ',') 'ook een deel dat door de bewaker wordt overgeslagen stopt de ladder'
    Assert-True (@($partGuard.Steps)[1].Part.Skipped -and $null -eq @($partGuard.Steps)[1].Canary -and @($partGuard.Steps)[2].Skipped) 'en geen kanarie na een deel dat niet draaide'
}

Invoke-ImageTest -Name 'De ladder en de tijd: te weinig tijd bij de start geeft geen stappen, en een stap die niet meer past, en alles daarna, wordt overgeslagen met de reden' -Action {
    Reset-Fake
    Set-RunDeadline -Utc $script:Now.AddMinutes(11)
    $none = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-True (@($none.Steps).Count -eq 0 -and $none.Skipped -match '^er zijn nog maar 11 minuten over in deze stap en de herstelladder begint pas bij minstens 12$' -and $script:Calls.Count -eq 0) 'bij de start te weinig tijd: niets draait'
    Assert-True ((Get-CanaryLadderConclusion -Ladder $none) -match 'alleen de staat is gelezen \(stap 1\); de stappen 2 tot 4 zijn NIET gedraaid: er zijn nog maar 11 minuten over') 'de uitkomst zegt het'
    Reset-Fake
    Set-RunDeadline -Utc $script:Now.AddMinutes(13)
    $partial = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    $steps = @($partial.Steps)
    Assert-Equal 'canary:90:never,ladder:appidsvc,canary:90:never' ($script:Order -join ',') 'de stappen 1 en 2 passen (nodig: 4 en 8 minuten), daarna is er nog 7,25 minuut'
    Assert-True ($steps[2].Skipped -eq 'er zijn nog maar 7 minuten over in deze stap en stap 3 heeft er minstens 8 nodig') "stap 3 past niet meer (nodig: 8): $($steps[2].Skipped)"
    Assert-True ($steps[3].Skipped -eq $steps[2].Skipped -and $steps[1].Executed -and -not $steps[2].Executed) 'en alles daarna ook niet'
    Reset-Fake
    Set-RunDeadline -Utc $script:Now.AddMinutes(23)
    $restartLate = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly)
    Assert-True (@($restartLate.Steps)[3].Skipped -eq 'er zijn nog maar 14 minuten over in deze stap en stap 4 heeft er minstens 15 nodig' -and @($restartLate.Steps)[2].Executed -and @($script:Order | Where-Object { $_ -eq 'restart' }).Count -eq 0) 'de herstart (nodig: 15 minuten) wordt overgeslagen als de stap bijna afloopt'
    Reset-Fake
    $variantLadder = Invoke-CanaryLadder -Session (New-Session) -Early (New-NeverEarly) -SkipReason 'op deze test-VM draaide de gehandhaafde variant'
    Assert-True (@($variantLadder.Steps).Count -eq 0 -and $variantLadder.Skipped -eq 'op deze test-VM draaide de gehandhaafde variant' -and $script:Calls.Count -eq 0 -and $null -ne $variantLadder.Read) 'met een reden om over te slaan (de gehandhaafde variant draaide op de VM) draait er niets en blijft de staat van stap 1 over'
    Assert-True ((Get-CanaryLadderConclusion -Ladder $variantLadder) -eq 'alleen de staat is gelezen (stap 1); de stappen 2 tot 4 zijn NIET gedraaid: op deze test-VM draaide de gehandhaafde variant') 'de uitkomst zegt waarom'
}

Invoke-ImageTest -Name 'Het beeld van de ladder bij een test-VM (Get-CanaryLadderView): de stappen uit Result.Ladder, alleen de staat uit Result.Early.Ladder als de stappen niet draaiden, en niets zonder ladder' -Action {
    Assert-True ($null -eq (Get-CanaryLadderView -Result $null) -and $null -eq (Get-CanaryLadderView -Result ([pscustomobject]@{ Ladder = $null; Early = $null })) -and $null -eq (Get-CanaryLadderView -Result ([pscustomobject]@{ Early = [pscustomobject]@{ Ladder = $null } })) -and $null -eq (Get-CanaryLadderView -Result ([pscustomobject]@{ Index = 1 }))) 'zonder ladder: $null'
    Reset-Fake
    $early = New-NeverEarly
    $onlyRead = Get-CanaryLadderView -Result ([pscustomobject]@{ Ladder = $null; Early = $early })
    Assert-True ($null -ne $onlyRead -and @($onlyRead.Steps).Count -eq 0 -and $onlyRead.Read -eq $early.Ladder -and $onlyRead.Skipped -match 'stappen 2 tot 4 zijn niet gedraaid') 'alleen de staat'
    Assert-True ((Get-CanaryLadderConclusion -Ladder $onlyRead) -match '^alleen de staat is gelezen \(stap 1\); de stappen 2 tot 4 zijn NIET gedraaid: de stappen 2 tot 4 zijn niet gedraaid') 'de uitkomst voor alleen de staat'
    $full = Invoke-CanaryLadder -Session (New-Session) -Early $early
    $view = Get-CanaryLadderView -Result ([pscustomobject]@{ Ladder = $full; Early = $early })
    Assert-True ([object]::ReferenceEquals($view, $full)) 'met stappen: de ladder zelf'
    $warning = @(Get-CanaryLadderWarning -Result ([pscustomobject]@{ Ladder = $full; Early = $early }))
    Assert-True ($warning.Count -eq 1 -and $warning[0].Contains('Herstelladder van de kanarie (AppLocker handhaafde op deze test-VM in de kanarie niet): geen enkele stap herstelde de handhaving') -and $warning[0].Contains("Zie de sectie 'Herstelladder van de kanarie'")) 'de waarschuwing'
    Assert-Equal 0 @(Get-CanaryLadderWarning -Result ([pscustomobject]@{ Ladder = $null; Early = $null })).Count 'zonder ladder geen waarschuwing'
    Assert-Equal 0 @(Get-CanaryLadderSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Ladder = $null; Early = $null })).Count 'zonder ladder geen sectie'
}

Invoke-ImageTest -Name 'De sectie Herstelladder van de kanarie: de aanleiding, de plaats in de test, de tabel per stap (wat is uitgevoerd, afsluitcodes, kanarie erna, eerste blokkade), de uitkomst, de staat van stap 1 gemaskeerd en wat NIET gemeten is' -Action {
    Reset-Fake
    foreach ($kind in 'never', 'blocked', 'blocked', 'blocked') { $script:CanaryKinds.Add($kind) }
    $early = New-NeverEarly
    $ladder = Invoke-CanaryLadder -Session (New-Session) -Early $early
    $result = [pscustomobject]@{ Index = 1; Gallery = 'gal-a'; Region = 'westeurope'; Ladder = $ladder; Early = $early }
    $lines = @(Get-CanaryLadderSectionLine -Result $result)
    $text = $lines -join "`n"
    Assert-Equal '#### Test-VM 1 (gallery gal-a, regio westeurope)' $lines[0] 'de kop per test-VM'
    Assert-True ($text.Contains('de kanarie (hoe snel na het opstarten handhaaft AppLocker) werd op deze test-VM in het hele venster nooit geblokkeerd') -and $text.Contains('alleen op de wegwerp test-VM; in een gewone, goede run verandert er niets')) 'de aanleiding'
    Assert-True ($text.Contains('stap 1 (alleen lezen) direct na de kanarie') -and $text.Contains('pas aan het EINDE van de test, na de late ronde van de aanvalstest, de lagen en de eindstand') -and $text.Contains('de officiele uitkomst')) 'de plaats in de test en waarom'
    Assert-True ($text.Contains('NIET gemeten voordat deze ladder draaide') -and $text.Contains('beschermde dienst') -and $text.Contains('WINDOWS LIGHT')) 'wat niet gemeten was: de beschermde dienst'
    Assert-True ($text.Contains('| Stap | Wat is uitgevoerd | Afsluitcode(s) en gevolg | Kanarie erna | Eerste blokkade |')) 'de tabel'
    $rows = @($lines | Where-Object { $_ -match '^\| [1-4] \|' })
    Assert-Equal 4 $rows.Count 'vier rijen'
    Assert-True ($rows[0].Contains('alleen lezen (de staat staat hieronder') -and $rows[0].Contains('niet geblokkeerd (7 pogingen in 90 s)') -and $rows[0].EndsWith('| nee |')) "stap 1`n$($rows[0])"
    Assert-True ($rows[1].Contains('sc.exe stop en start appidsvc') -and $rows[1].Contains('sc stop: 5; sc start: 1056; gestopt: False; draait: True; PID 1234 naar 1234; nieuwe 8001: 0') -and $rows[1].Contains('**geblokkeerd** bij poging 3, 60 s na het opstarten') -and $rows[1].EndsWith('| ja |')) "stap 2`n$($rows[1])"
    Assert-True ($rows[2].Contains('gpupdate: 0 in 12 s; nieuwe 8001: 1') -and $rows[3].Contains('az vm restart: gelukt; VM-agent Ready: ja na 95 s') -and $rows[3].Contains('geblokkeerd')) "stap 3 en 4`n$($rows[2])`n$($rows[3])"
    Assert-True ($text.Contains('**Uitkomst: het eerste herstel kwam na stap 2 (sc.exe stop en start appidsvc)') -and $text.Contains('Een blokkade na een latere stap zegt niets meer over die stap zelf')) 'de uitkomst'
    Assert-True ($text.Contains('Stap 1, de staat direct na de kanarie') -and $text.Contains('SERVICE appidsvc sc=0 toestand=RUNNING win32=0 pid=1234') -and $text.Contains('EFFECTIEF Exe EnforcementMode=Enabled regels=45')) 'de staat van stap 1'
    Assert-True ($text.Contains('Het groepsbeleid van de machine (gpsvc, de gebeurtenissen van het groepsbeleid, de inhoud van Registry.pol en gpt.ini: alleen namen, aantallen en de eerste 8 tekens van de GUID''s van de extensies):') -and $text.Contains('POL Registry.pol kop=PReg versie=1 ingangen=13 sleutels=10 aanwijzingen=1') -and $text.Contains('GPT gpt.ini versie=65537 computer=1 gebruiker=1')) 'het groepsbeleid: gpsvc, Registry.pol en gpt.ini'
    Assert-True ($text.Contains('Stap 2, sc.exe stop en start appidsvc: de uitvoer van het script op de VM:') -and $text.Contains('Stap 3, gpupdate /target:computer /force: de uitvoer van het script op de VM:') -and $text.Contains('REGEL deel appidsvc')) 'de uitvoer van de stappen'
    Assert-True (-not $text.Contains($mail) -and -not $text.Contains($guid) -and -not $text.Contains($usersRoot + 'jan.jansen') -and $text -cnotmatch '[^\x20-\x7e\n]') "gemaskeerd en alleen ASCII`n$text"
    Assert-True ($text.Contains('```text') -and $text.Contains('<upn>') -and $text.Contains('<id>')) 'de regels staan in codeblokken, gemaskeerd'

    # Alleen de staat gelezen, of een deel dat niet is gelezen: NIET gemeten.
    $partial = [pscustomobject]@{ Index = 2; Gallery = 'g'; Region = 'r'; Ladder = $null; Early = (New-NeverEarly -Read ([pscustomobject]@{ Attempted = $true; Detail = 'het lezen brak af: x'; StartedUtc = $null; FinishedUtc = $null; Parts = @((New-LadderPart -Part 'service' -Attempted $true -Detail 'de Run Command mislukte: x'), (New-LadderPart -Part 'policy' -Skipped $true -Detail 'overgeslagen: de bewaker van de VM gaf op (de agent antwoordt niet)')) })) }
    $partialText = (@(Get-CanaryLadderSectionLine -Result $partial)) -join "`n"
    Assert-True ($partialText.Contains('**Uitkomst: alleen de staat is gelezen (stap 1); de stappen 2 tot 4 zijn NIET gedraaid') -and $partialText.Contains('- Stap 1: het lezen brak af: x') -and $partialText.Contains('- NIET gemeten: de Run Command mislukte: x.') -and $partialText.Contains('- NIET gemeten: overgeslagen: de bewaker van de VM gaf op (de agent antwoordt niet).')) "wat niet gelezen is, staat als NIET gemeten`n$partialText"
    Assert-True (-not $partialText.Contains('| Stap |')) 'zonder stappen geen tabel'
    $noRead = [pscustomobject]@{ Attempted = $true; Triggered = $true; Skipped = 'er zijn nog maar 5 minuten over'; Detail = ''; Read = $null; Steps = @(); FirstRepair = 0; StartedUtc = $null; FinishedUtc = $null }
    $noReadText = (@(Get-CanaryLadderSectionLine -Result ([pscustomobject]@{ Index = 3; Gallery = 'g'; Region = 'r'; Ladder = $noRead; Early = $null }))) -join "`n"
    Assert-True ($noReadText.Contains('- De staat van stap 1 is NIET gemeten: de stap direct na de kanarie heeft geen resultaat.') -and $noReadText.Contains('er zijn nog maar 5 minuten over')) 'zonder staat: NIET gemeten'
    Assert-True ((Get-CanaryLadderStatusText -Ladder $ladder) -match '^het eerste herstel kwam na stap 2' -and (Get-CanaryLadderStatusText -Ladder $null) -eq 'niet gedraaid') 'de zin voor de regel van de test-VM'
    $skippedStep = Get-LadderStepOutcome -Step @($ladder.Steps)[0]
    Assert-Equal 'blocked' (Get-LadderStepOutcome -Step @($ladder.Steps)[1]).Kind 'de uitkomst van een stap'
    Assert-Equal 'never' $skippedStep.Kind 'de uitkomst van stap 1'
}

Write-TestSummary
