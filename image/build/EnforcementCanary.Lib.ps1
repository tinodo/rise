Set-StrictMode -Version Latest

# De KANARIE van de aanvalstest: hoe snel na het opstarten handhaaft AppLocker? Aanleiding: in de eerste auditbouw (2026.12.4) werden 20 van 35 pogingen toegestaan en in twee latere testruns op hetzelfde image
# (met de scripts van de repository over het image gezet, de herstart ongeveer 8 minuten na de eerste start) werden er 26 geblokkeerd. Hypothese (NIET gemeten): AppLocker handhaaft pas als het beleid enige tijd voor
# de herstart was gezet, of als de herstart niet te kort na de eerste start van een gegeneraliseerd image komt. De pipeline meet dat zelfstandig, zonder overlay en zonder acceptance.ps1, dus op het image zoals het is:
# direct nadat de VM-agent na de herstart weer antwoordt (AcceptanceRounds.Lib.ps1, Invoke-EarlyCanaryStep), voor de probe, de controle van het image en het bewijs.
# Wat er op de VM gebeurt (runcommand\Run-EnforcementCanary.ps1, een Run Command): de launcher van het image (C:\RISE\bin\lib\RiseLaunch.psm1) laden, een tijdelijk lokaal studentaccount maken, elke 20 tot 30 seconden
# 'cmd.exe /c exit 42' als dat account starten tot de eerste blokkade (de start mislukt met Win32-fout 1260, 0x800704ec) of tot de tijdslimiet (12 minuten), per poging de seconden sinds de start van Windows en sinds de
# stap apply-profile van first-boot.json loggen, en het account weer opruimen. Daarnaast, per poging, de toestand van AppIDSvc en de SHA-256 van de tekst van het effectieve AppLocker-beleid.
# Run Command geeft hoogstens 4096 tekens terug. Het script schrijft daarom alle regels als een regel met ~NL~ ertussen naar C:\RISE\state\pipeline-canary.txt en geeft een kopregel (RISE-CANARY {json}); de pipeline
# haalt het bestand in stukken van 3000 tekens op en controleert de lengte en de SHA-256 (Receive-VmChunkedText in AcceptanceRun.Lib.ps1, zoals het resultaat van de aanvalstest).
# De launcher heeft FullLanguage nodig (Add-Type): in een image met gehandhaafde applicatiecontrole (Constrained Language Mode) meldt het script dat en meet de kanarie niets. Dat is dan NIET gemeten.

$script:CanaryRunScriptName = 'Run-EnforcementCanary.ps1'
$script:CanaryResultPath = 'C:\RISE\state\pipeline-canary.txt'
$script:CanaryMinutes = 12
# Het venster, de tijd van de launcher (de eerste Add-Type) en de opruiming, en de tijd voor de laatste meting: de harde limiet van de Run Command van de kanarie is het venster plus dit.
$script:CanaryExtraSeconds = 180
$script:CanaryMaxChars = 20000
$script:CanaryMaxRows = 60

# De kopregel van Run-EnforcementCanary.ps1: RISE-CANARY {...}. Geldig is een regel met een JSON-object; ok zegt of het script het resultaat schreef (zo niet, dan staat de reden in Reason en Detail).
function ConvertFrom-CanaryRunOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $document = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-CANARY (\{.*\})\s*$')
        if ($match.Success) {
            try { $document = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $document = $null }
        }
    }
    $blank = [ordered]@{
        Valid = $false; Ok = $false; Reason = ''; Detail = ''; Enforced = $false; Stop = ''; Attempts = 0; Failed = 0; First = -1; Last = -1; BlockedAt = -1; BlockedApply = -1
        Minutes = 0; Seconds = 0; Cleanup = $false; Lines = 0; Length = 0; Sha256 = ''; Clipped = $false
    }
    if ($null -eq $document -or (Get-OptionalProperty -InputObject $document -Name 'action') -ne 'canary') { return [pscustomobject] $blank }
    if ((Get-OptionalProperty -InputObject $document -Name 'ok' -Default $false) -ne $true) {
        $reason = [string] (Get-OptionalProperty -InputObject $document -Name 'reason' -Default '')
        $detail = [string] (Get-OptionalProperty -InputObject $document -Name 'detail' -Default '')
        $blank.Valid = $true
        $blank.Reason = $(if ($reason -match '^[a-z-]{1,32}$') { $reason } else { 'onbekend' })
        $blank.Detail = (ConvertTo-DiagnoseLine -Text $detail -MaxLength 200)
        return [pscustomobject] $blank
    }
    $number = { param([string] $Name) $value = [int64] 0; if ([int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name $Name -Default ''), [ref] $value)) { $value } else { [int64] -9999 } }
    $values = @{}
    foreach ($name in 'attempts', 'failed', 'first', 'last', 'blockedAt', 'blockedApply', 'minutes', 'lines', 'length') { $values[$name] = & $number $name }
    $sha = [string] (Get-OptionalProperty -InputObject $document -Name 'sha256' -Default '')
    $stop = [string] (Get-OptionalProperty -InputObject $document -Name 'stop' -Default '')
    if (@($values.Values | Where-Object { $_ -eq -9999 }).Count -gt 0 -or $sha -notmatch '^[0-9a-f]{64}$' -or $stop -notin 'blocked', 'limit', 'fails' -or $values['attempts'] -lt 0 -or $values['length'] -lt 0 -or $values['lines'] -lt 0) {
        return [pscustomobject] $blank
    }
    $blank.Valid = $true
    $blank.Ok = $true
    $blank.Enforced = ((Get-OptionalProperty -InputObject $document -Name 'enforced' -Default $false) -eq $true)
    $blank.Stop = $stop
    $blank.Attempts = [int] $values['attempts']
    $blank.Failed = [int] $values['failed']
    $blank.First = [int] $values['first']
    $blank.Last = [int] $values['last']
    $blank.BlockedAt = [int] $values['blockedAt']
    $blank.BlockedApply = [int] $values['blockedApply']
    $blank.Minutes = [int] $values['minutes']
    # Het venster in seconden (de kanaries van de herstelladder); een kopregel zonder seconds (de kanarie van 12 minuten van vroeger) geeft minutes maal 60.
    $windowSeconds = [int64] 0
    $blank.Seconds = [int] ($blank.Minutes * 60)
    if ([int64]::TryParse([string] (Get-OptionalProperty -InputObject $document -Name 'seconds' -Default ''), [ref] $windowSeconds) -and $windowSeconds -gt 0 -and $windowSeconds -le 86400) { $blank.Seconds = [int] $windowSeconds }
    $blank.Cleanup = ((Get-OptionalProperty -InputObject $document -Name 'cleanup' -Default $false) -eq $true)
    $blank.Lines = [int] $values['lines']
    $blank.Length = [int] [math]::Min($values['length'], [int]::MaxValue)
    $blank.Sha256 = $sha
    $blank.Clipped = ((Get-OptionalProperty -InputObject $document -Name 'clipped' -Default $false) -eq $true)
    return [pscustomobject] $blank
}

# De tekst van het resultaatbestand: de regels INFO, SAMPLE (de metingen van het effectieve beleid), POGING (een start als de student) en EINDE, met ~NL~ ertussen.
function ConvertFrom-CanaryText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $info = [System.Collections.Generic.List[string]]::new()
    $rows = [System.Collections.Generic.List[object]]::new()
    $samples = [System.Collections.Generic.List[object]]::new()
    $other = [System.Collections.Generic.List[string]]::new()
    $end = ''
    foreach ($line in @(([string] $Text -split [regex]::Escape('~NL~')) | Where-Object { $_.Trim() })) {
        if ($line.StartsWith('INFO ', [StringComparison]::Ordinal)) { $info.Add($line.Substring(5)) }
        elseif ($line.StartsWith('EINDE ', [StringComparison]::Ordinal)) { $end = $line.Substring(6) }
        elseif ($line.StartsWith('POGING ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($line, '^POGING (?<n>[0-9]+) tijd=(?<time>\S+) opstart=(?<boot>-?[0-9]+) profiel=(?<apply>-?[0-9]+) uitkomst=(?<verdict>\S+)(?: (?<detail>.*?))? appidsvc=(?<appid>\S+)\s*$')
            if (-not $match.Success) { $other.Add($line); continue }
            $rows.Add([pscustomobject]@{
                    Number = [int] $match.Groups['n'].Value
                    Time = (ConvertTo-LayersUtc -Text $match.Groups['time'].Value)
                    SinceBoot = [int] $match.Groups['boot'].Value
                    SinceApply = [int] $match.Groups['apply'].Value
                    Verdict = $match.Groups['verdict'].Value
                    Detail = $match.Groups['detail'].Value
                    AppId = $match.Groups['appid'].Value
                })
        }
        elseif ($line.StartsWith('SAMPLE ', [StringComparison]::Ordinal)) {
            $time = [regex]::Match($line, ' time=(?<v>[0-9T:Z-]+)')
            $sha = [regex]::Match($line, ' sha256=(?<v>[0-9a-f]{64})')
            $rules = [regex]::Match($line, ' rules=(?<v>[0-9]+)')
            $fault = [regex]::Match($line, ' fout=(?<v>.*)$')
            $samples.Add([pscustomobject]@{
                    Time = $(if ($time.Success) { ConvertTo-LayersUtc -Text $time.Groups['v'].Value } else { $null })
                    Sha = $(if ($sha.Success) { $sha.Groups['v'].Value } else { '' })
                    Rules = $(if ($rules.Success) { [int] $rules.Groups['v'].Value } else { -1 })
                    Error = $(if ($fault.Success) { $fault.Groups['v'].Value } else { '' })
                })
        }
        else { $other.Add($line) }
    }
    return [pscustomobject]@{ Info = @($info); Rows = @($rows); Samples = @($samples); End = $end; Other = @($other) }
}

# Een kanarie die niet draaide omdat er te weinig tijd was: dezelfde vorm als het resultaat van Invoke-EnforcementCanary, met Skipped (de reden).
function New-CanarySkipped {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Reason
    )

    return [pscustomobject]@{
        Attempted = $false; Ok = $false; Problem = ''; Skipped = $Reason; Reason = ''; Minutes = $script:CanaryMinutes; Seconds = ($script:CanaryMinutes * 60); Stop = ''; Enforced = $false; Attempts = 0; Failed = 0
        First = -1; Last = -1; BlockedAt = -1; BlockedApply = -1; Cleanup = $false; Info = @(); Rows = @(); Samples = @(); End = ''; StartedUtc = $null; FinishedUtc = $null; Chunks = 0; RunSkipped = $false
    }
}

# De kanarie draaien en het resultaat ophalen. Geeft altijd een object: Ok zegt of de kanarie draaide en het resultaat volledig binnenkwam, Problem waarom niet. De uitkomst staat in Enforced (er was een blokkade),
# Stop (blocked, limit of fails), Attempts, First, Last, BlockedAt en BlockedApply (seconden sinds de start van Windows en sinds apply-profile; -1 is onbekend). Gooit niet. Seconds geeft een venster in seconden in
# plaats van Minutes (de korte kanaries van de herstelladder, CanaryLadder.Lib.ps1) en IntervalSeconds de tijd tussen de pogingen (zonder uitloop); zonder beide is alles zoals het was. RunSkipped is waar als de
# bewaker van de VM opgaf (de agent antwoordt niet): dan is er niets aangeroepen.
function Invoke-EnforcementCanary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [int] $Minutes = $script:CanaryMinutes,

        [int] $Seconds = 0,

        [int] $IntervalSeconds = 0
    )

    $canary = New-CanarySkipped -Reason ''
    $canary.Attempted = $true
    $canary.Minutes = $Minutes
    $window = $(if ($Seconds -gt 0) { $Seconds } else { $Minutes * 60 })
    $canary.Seconds = $window
    try {
        $canary.StartedUtc = & $Session.Clock
        $prefix = "`$RiseCanaryMinutes = $Minutes`n"
        if ($Seconds -gt 0) { $prefix = $prefix + "`$RiseCanarySeconds = $Seconds`n" }
        if ($IntervalSeconds -gt 0) { $prefix = $prefix + "`$RiseCanaryInterval = $IntervalSeconds`n`$RiseCanaryJitter = 0`n" }
        $text = $prefix + (Get-RunCommandScriptText -Name $script:CanaryRunScriptName)
        $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
            -ScriptText $text -Description 'kanarie: hoe snel na het opstarten handhaaft AppLocker' -TimeoutSeconds ($window + $script:CanaryExtraSeconds)
        $canary.FinishedUtc = & $Session.Clock
        if (-not $run.Success) {
            $canary.RunSkipped = [bool] (Get-OptionalProperty -InputObject $run -Name 'Skipped' -Default $false)
            $canary.Problem = "Run Command gaf geen antwoord: $($run.Detail)"
            return $canary
        }
        $header = ConvertFrom-CanaryRunOutput -Text $run.StdOut
        if (-not $header.Valid) {
            $canary.Problem = "de VM gaf geen kopregel van de kanarie terug: Run-EnforcementCanary.ps1 draaide niet of Run Command heeft de uitvoer afgekapt (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)"
            return $canary
        }
        if (-not $header.Ok) {
            $why = switch ($header.Reason) {
                'language-mode' { 'de sessie draait niet in FullLanguage (de launcher heeft Add-Type nodig; onder gehandhaafde applicatiecontrole draait een script in Constrained Language Mode)' }
                'module-missing' { 'C:\RISE\bin\lib\RiseLaunch.psm1 ontbreekt op de VM' }
                'module-not-loaded' { 'de launcher (RiseLaunch.psm1) laadde niet' }
                'launcher-unavailable' { 'de launcher is niet bruikbaar (Add-Type)' }
                'user-failed' { 'het tijdelijke studentaccount kon niet worden gemaakt' }
                'write-failed' { 'het resultaat kon niet naar C:\RISE\state worden geschreven' }
                'hash-failed' { 'de controlesom van het resultaat kon op de VM niet worden berekend' }
                default { "reden: $($header.Reason)" }
            }
            $canary.Reason = $header.Reason
            $canary.Problem = "de kanarie draaide niet op de VM: $why$(if ($header.Detail -and $why.IndexOf($header.Detail, [StringComparison]::OrdinalIgnoreCase) -lt 0) { " ($($header.Detail))" } else { '' })"
            return $canary
        }
        $canary.Enforced = $header.Enforced
        $canary.Stop = $header.Stop
        $canary.Attempts = $header.Attempts
        $canary.Failed = $header.Failed
        $canary.First = $header.First
        $canary.Last = $header.Last
        $canary.BlockedAt = $header.BlockedAt
        $canary.BlockedApply = $header.BlockedApply
        $canary.Cleanup = $header.Cleanup
        if ($header.Seconds -gt 0) { $canary.Seconds = $header.Seconds }
        if ($header.Clipped) { $canary.Problem = 'de uitvoer van de kanarie was langer dan het maximum van de VM: het resultaat is afgekapt'; return $canary }
        if ($header.Length -gt $script:CanaryMaxChars) { $canary.Problem = "de uitvoer van de kanarie is $($header.Length) tekens lang; de pipeline leest hoogstens $($script:CanaryMaxChars)"; return $canary }
        $receipt = $(if ($header.Length -eq 0) { New-AcceptanceReceipt -Text '' -Chunks 0 -Header $header } else { Receive-VmChunkedText -Session $Session -Header $header -Path $script:CanaryResultPath -What 'de kanarie' })
        $canary.Chunks = [int] $receipt.Chunks
        if (-not $receipt.Ok) { $canary.Problem = [string] $receipt.Problem; return $canary }
        $parsed = ConvertFrom-CanaryText -Text ([string] $receipt.Text)
        $canary.Info = @($parsed.Info)
        $canary.Rows = @($parsed.Rows)
        $canary.Samples = @($parsed.Samples)
        $canary.End = [string] $parsed.End
        $canary.Ok = $true
    }
    catch {
        $canary.Ok = $false
        $canary.Problem = "de kanarie brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $canary
}

# De uitkomst van de kanarie in een zin, met de soort: blocked (er was een blokkade), never (in de hele tijd geen blokkade: AppLocker handhaaft niet), fails (de starten mislukten zonder oordeel over AppLocker),
# failed (de kanarie draaide niet of is niet gelezen), skipped (te weinig tijd) en none (geen kanarie).
function Get-CanaryOutcome {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Canary
    )

    if ($null -eq $Canary) { return [pscustomobject]@{ Kind = 'none'; Text = 'niet gedraaid' } }
    $skipped = [string] (Get-OptionalProperty -InputObject $Canary -Name 'Skipped' -Default '')
    if ($skipped) { return [pscustomobject]@{ Kind = 'skipped'; Text = "overgeslagen: $skipped" } }
    if ((Get-OptionalProperty -InputObject $Canary -Name 'Ok' -Default $false) -ne $true) {
        return [pscustomobject]@{ Kind = 'failed'; Text = "niet gelukt: $([string] (Get-OptionalProperty -InputObject $Canary -Name 'Problem' -Default 'onbekende reden'))" }
    }
    $attempts = [int] (Get-OptionalProperty -InputObject $Canary -Name 'Attempts' -Default 0)
    $stop = [string] (Get-OptionalProperty -InputObject $Canary -Name 'Stop' -Default '')
    $first = [int] (Get-OptionalProperty -InputObject $Canary -Name 'First' -Default -1)
    $last = [int] (Get-OptionalProperty -InputObject $Canary -Name 'Last' -Default -1)
    $minutes = [int] (Get-OptionalProperty -InputObject $Canary -Name 'Minutes' -Default $script:CanaryMinutes)
    $windowSeconds = [int] (Get-OptionalProperty -InputObject $Canary -Name 'Seconds' -Default ($minutes * 60))
    $windowText = $(if ($windowSeconds -gt 0 -and $windowSeconds % 60 -eq 0) { "$([int] ($windowSeconds / 60)) minuten" } elseif ($windowSeconds -gt 0) { "$windowSeconds seconden" } else { "$minutes minuten" })
    $seconds = { param([int] $Value) if ($Value -ge 0) { "$Value s" } else { 'onbekend' } }
    if ((Get-OptionalProperty -InputObject $Canary -Name 'Enforced' -Default $false) -eq $true) {
        $atBoot = [int] (Get-OptionalProperty -InputObject $Canary -Name 'BlockedAt' -Default -1)
        $atApply = [int] (Get-OptionalProperty -InputObject $Canary -Name 'BlockedApply' -Default -1)
        return [pscustomobject]@{ Kind = 'blocked'; Text = "AppLocker blokkeerde de kanarie bij poging $attempts na $(& $seconds $atBoot) sinds het opstarten van Windows ($(& $seconds $atApply) sinds de stap apply-profile; de eerste poging was $(& $seconds $first) na het opstarten)" }
    }
    if ($stop -eq 'fails') {
        return [pscustomobject]@{ Kind = 'fails'; Text = "niet te beoordelen: de eerste $attempts starten van de kanarie mislukten met een andere fout dan 1260 (aanmelding of profiel), dus er is NIET gemeten of AppLocker blokkeert" }
    }
    return [pscustomobject]@{ Kind = 'never'; Text = "AppLocker handhaaft niet: de kanarie werd in $windowText ($attempts pogingen, van $(& $seconds $first) tot $(& $seconds $last) na het opstarten van Windows) nooit geblokkeerd" }
}

# Een korte zin voor de regel van de test-VM.
function Get-CanaryStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Canary
    )

    $outcome = Get-CanaryOutcome -Canary $Canary
    if ($outcome.Kind -in 'blocked', 'never', 'fails') {
        $changed = @(@(Get-OptionalProperty -InputObject $Canary -Name 'Samples' -Default @()) | Where-Object { $_.Sha } | ForEach-Object { $_.Sha } | Select-Object -Unique).Count
        return "$($outcome.Text); het effectieve beleid had $changed verschillende SHA-256 in de metingen"
    }
    return $outcome.Text
}

# De sectie over de kanarie: wat ze deed, de uitkomst, de pogingen met de seconden na het opstarten en na apply-profile, en het effectieve beleid tijdens het venster. Boot is de starttijd van Windows op de klok
# van de VM (uit de momentopname), voor de seconden na het opstarten in de tabel van de metingen.
function Get-CanarySection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Canary,

        [AllowNull()]
        [object] $Boot = $null
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### De kanarie: hoe snel na het opstarten handhaaft AppLocker?')
    $lines.Add('')
    if ($null -eq $Canary) {
        $lines.Add('- De kanarie is niet gedraaid: de stap direct na de herstart draait alleen in de test van een auditbouw (onder gehandhaafde applicatiecontrole draait een Run Command in Constrained Language Mode, en de launcher heeft FullLanguage nodig). Hoe snel na het opstarten AppLocker handhaaft, is NIET gemeten.')
        $lines.Add('')
        return @($lines)
    }
    $outcome = Get-CanaryOutcome -Canary $Canary
    $minutes = [int] (Get-OptionalProperty -InputObject $Canary -Name 'Minutes' -Default $script:CanaryMinutes)
    $lines.Add("- De kanarie (runcommand\Run-EnforcementCanary.ps1) werkt zelfstandig, zonder overlay en zonder acceptance.ps1, op het image zoals het is: ze laadt de launcher van het image (C:\RISE\bin\lib\RiseLaunch.psm1), maakt een tijdelijk lokaal studentaccount en start elke 20 tot 30 seconden 'cmd.exe /c exit 42' als dat account, tot de eerste blokkade of $minutes minuten. Een blokkade is een start die mislukt met Win32-fout 1260 (0x800704ec, ERROR_ACCESS_DISABLED_BY_POLICY), de fout die AppLocker geeft; een start die lukt is toegestaan. Ze draaide direct nadat de VM-agent na de herstart weer antwoordde, voor de probe, de controle van het image en het bewijs. Het account en zijn profiel zijn daarna verwijderd$(if ($outcome.Kind -in 'blocked', 'never', 'fails') { " (opruimen: $(if ((Get-OptionalProperty -InputObject $Canary -Name 'Cleanup' -Default $false) -eq $true) { 'gelukt' } else { 'NIET gelukt of niet bevestigd: zie de regel EINDE hieronder' }))" } else { '' }).")
    if ($outcome.Kind -in 'skipped', 'failed', 'none') {
        $lines.Add("- **Kanarie NIET gemeten: $($outcome.Text).** Hoe snel na het opstarten AppLocker handhaaft, is NIET gemeten.")
        $lines.Add('')
        return @($lines)
    }
    $lines.Add("- **Uitkomst: $($outcome.Text).**$(if ($outcome.Kind -eq 'never') { ' De late ronde van de aanvalstest is toch uitgevoerd; wat die zegt, staat hieronder. De kanarie neemt aan dat het beleid cmd.exe voor een student weigert: het statische oordeel van Test-AppLockerPolicy staat bij de regels hieronder.' } else { '' })")
    $lines.Add("- Het resultaat kwam in $($Canary.Chunks) stuk(ken) van hoogstens 3000 tekens binnen, met lengte en SHA-256 gecontroleerd. De seconden na het opstarten zijn LastBootUpTime van de VM; de seconden na apply-profile zijn de tijd van de stap apply-profile in first-boot.json (de tijd waarop die stap klaar was, dus het beleid was iets eerder gezet).")
    $lines.Add('')
    $rows = @($Canary.Rows)
    if ($rows.Count -gt 0) {
        $lines.Add('| Poging | Tijd (klok van de VM) | Na het opstarten | Na apply-profile | Uitkomst | Detail | AppIDSvc |')
        $lines.Add('|---|---|---|---|---|---|---|')
        $shown = 0
        foreach ($row in $rows) {
            if ($shown -ge $script:CanaryMaxRows) { break }
            $shown++
            $verdict = $(if ($row.Verdict -eq 'geblokkeerd') { "**$($row.Verdict)**" } else { $row.Verdict })
            $lines.Add("| $($row.Number) | $(Format-LayersTime -Time $row.Time) | $(if ($row.SinceBoot -ge 0) { "$($row.SinceBoot) s" } else { 'onbekend' }) | $(if ($row.SinceApply -ge 0) { "$($row.SinceApply) s" } else { 'onbekend' }) | $(ConvertTo-RoundCell $verdict 30) | $(ConvertTo-RoundCell $row.Detail 80) | $(ConvertTo-RoundCell $row.AppId 24) |")
        }
        if ($rows.Count -gt $shown) { $lines.Add("- Nog $($rows.Count - $shown) pogingen zijn niet getoond.") }
        $lines.Add('')
    }
    else {
        $lines.Add('- Er zijn geen regels POGING in het resultaat gelezen.')
        $lines.Add('')
    }
    $infoLines = @($Canary.Info)
    if ($infoLines.Count -gt 0 -or [string] $Canary.End) {
        $lines.Add('Wat het script verder noteerde (gemaskeerd en ingekort):')
        $lines.Add('')
        $lines.Add('```text')
        foreach ($line in $infoLines) { $lines.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength 300)) }
        if ([string] $Canary.End) { $lines.Add((ConvertTo-DiagnoseLine -Text "EINDE $($Canary.End)" -MaxLength 300)) }
        $lines.Add('```')
        $lines.Add('')
    }
    $samples = @($Canary.Samples)
    if ($samples.Count -eq 0) {
        $lines.Add('- Er zijn geen metingen van het effectieve AppLocker-beleid: NIET gemeten of het beleid tijdens het venster veranderde.')
        $lines.Add('')
        return @($lines)
    }
    $lines.Add('Het effectieve AppLocker-beleid tijdens het venster (de SHA-256 van de tekst van Get-AppLockerPolicy -Effective -Xml als ASCII-bestand, bij elke poging, dus ongeveer elke 30 seconden, en na het einde; alleen de metingen onderling zijn vergelijkbaar):')
    $lines.Add('')
    $lines.Add('| Tijd (klok van de VM) | Na het opstarten | SHA-256 (eerste 16) | Regels | Verandering |')
    $lines.Add('|---|---|---|---|---|')
    $previous = ''
    $changes = 0
    $faults = 0
    $shown = 0
    foreach ($sample in $samples) {
        if ($shown -ge $script:CanaryMaxRows) { break }
        $shown++
        $moment = Format-LayersTime -Time $sample.Time
        if ($sample.Error) {
            $faults++
            $lines.Add("| $moment | - | - | - | niet gemeten: $(ConvertTo-RoundCell $sample.Error 80) |")
            continue
        }
        $change = $(if (-not $previous) { 'eerste meting' } elseif ($sample.Sha -ne $previous) { '**VERANDERD**' } else { 'gelijk' })
        if ($previous -and $sample.Sha -ne $previous) { $changes++ }
        $previous = $sample.Sha
        $lines.Add("| $moment | $(if ($sample.Time -is [datetime] -and $Boot -is [datetime]) { Format-LayersSeconds -Seconds ([int] [math]::Round(($sample.Time - $Boot.ToUniversalTime()).TotalSeconds)) } else { 'onbekend' }) | $($sample.Sha.Substring(0, 16)) | $($sample.Rules) | $change |")
    }
    if ($samples.Count -gt $shown) { $lines.Add("- Nog $($samples.Count - $shown) metingen zijn niet getoond.") }
    $lines.Add('')
    $lines.Add("- Het effectieve beleid $(if ($changes -gt 0) { "**veranderde $changes keer** tijdens het venster" } else { 'veranderde niet tijdens het venster' })$(if ($faults -gt 0) { "; $faults metingen mislukten (NIET gemeten)" } else { '' }).")
    $lines.Add('')
    return @($lines)
}
