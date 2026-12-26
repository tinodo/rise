Set-StrictMode -Version Latest

# Logboeken van de test-VM op VOLLE breedte, pagina voor pagina (runcommand\Read-LogPage.ps1). Aanleiding: de regels van first-boot.log en boot-canary.log stonden in de samenvatting afgekapt op ongeveer 70 tekens, terwijl de regels
# over AppLocker (de stappen van de herstelladder, de momentopnamen, de omgezette bestanden, Srp\Gp, SrpV2, Registry.pol en gpt.ini) helemaal nodig zijn om te zien waarom stap 4b faalde. Run Command geeft hoogstens 4096 tekens
# terug; het script kort een regel daarom nauwelijks in (tot 1200 tekens) en geeft in plaats daarvan minder regels per aanroep. Deze bibliotheek leest de pagina's na elkaar, van het EINDE van het logboek naar het begin (de eerste
# pagina heeft de nieuwste regels: daar staat waarom een eerste start mislukte; een logboek dat langer is dan de grens van de aanroeper mist dus de OUDSTE regels), zet de regels op de volgorde van het logboek en toont ze in een
# codeblok, niet in een tabel. Alleen lezen; gooit nooit een fout. Wat niet gelezen is, staat als NIET gelezen met de reden; een logboek dat niet helemaal gelezen is, noemt welke regels ontbreken.

$script:LogPageScriptName = 'Read-LogPage.ps1'
$script:LogPageAttempts = 2
$script:LogPageRetrySeconds = 10
$script:LogPageTimeoutSeconds = 300
$script:LogPageMaxPages = 10
$script:LogPageLineLength = 1200
# Een volgende pagina begint alleen als de run nog zoveel minuten heeft: een Run Command duurt ongeveer een halve minuut en de rest van de test moet nog kunnen.
$script:LogPageMinimumMinutes = 6

# De scripttekst van een pagina voor Run Command: het script zonder de commentaarregels (op de eerste na, zie Get-LayersScriptText) met de voorvoegsels. File is de naam van het logboek (leeg: Index, het nummer van het
# logboek in C:\RISE\logs, het nieuwste eerst); To -1 is het einde van het logboek en Floor -1 hoogstens de laatste Tail regels.
function Get-LogPageScriptText {
    [CmdletBinding()]
    param(
        [string] $File = '',

        [int] $Index = 0,

        [ValidateSet('all', 'applocker')]
        [string] $Filter = 'all',

        [int] $To = -1,

        [int] $Floor = -1,

        [int] $Tail = 200
    )

    if ($File -and $File -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,59}$') { throw 'De naam van het logboek heeft niet de vorm van een bestandsnaam.' }
    $prefix = "`$RiseLogFile = '$File'`n`$RiseLogIndex = $Index`n`$RiseLogFilter = '$Filter'`n`$RiseLogTo = $To`n`$RiseLogFloor = $Floor`n`$RiseLogTail = $Tail`n"
    return ($prefix + (Get-LayersScriptText -Name $script:LogPageScriptName))
}

# De uitvoer van een pagina: de regels (nummer, tijd en tekst; de tekst gaat nog een keer door het masker van de pipeline), de losse meldingen (LOGPAGE ...) en de resultaatregel RISE-LOGPAGE. Valid is waar bij een
# resultaatregel met de verwachte velden; Refused is waar als het script de vraag weigerde (ok onwaar, met de reden). Truncated is waar als 'LOGPAGE begin' ontbreekt: Run Command houdt dan alleen het EINDE over.
function ConvertFrom-LogPageOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $data = $null
    $begin = $false
    $rows = [System.Collections.Generic.List[object]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-LOGPAGE (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
            continue
        }
        if ($line.StartsWith('LOGPAGE begin ', [StringComparison]::Ordinal)) { $begin = $true; continue }
        if ($line.StartsWith('LOGPAGE ', [StringComparison]::Ordinal)) { $notes.Add((ConvertTo-DiagnoseLine -Text $line.Substring(8) -MaxLength 220)); continue }
        $row = [regex]::Match($line, '^L (?<n>[0-9]+) (?<t>\S+)(?: (?<x>.*))?$')
        if ($row.Success) {
            $rows.Add([pscustomobject]@{
                    Index = [int] $row.Groups['n'].Value
                    Time = (ConvertTo-LayersUtc -Text $row.Groups['t'].Value)
                    Text = (ConvertTo-DiagnoseLine -Text $row.Groups['x'].Value -MaxLength $script:LogPageLineLength)
                })
        }
    }
    $refused = $false
    $reason = ''
    $valid = $false
    if ($null -ne $data -and (Get-OptionalProperty -InputObject $data -Name 'ok' -Default $null) -is [bool]) {
        if (-not [bool] $data.ok) {
            $refused = $true
            $reason = Get-SafeName -Value ([string] (Get-OptionalProperty -InputObject $data -Name 'reason' -Default '')) -MaxLength 30
        }
        else {
            $valid = $true
            foreach ($name in 'total', 'selected', 'floor', 'from', 'to', 'count', 'cut') {
                if (-not (Test-LayersInteger -Value (Get-OptionalProperty -InputObject $data -Name $name -Default $null) -Minimum 0)) { $valid = $false }
            }
            foreach ($name in 'read', 'more') {
                if ((Get-OptionalProperty -InputObject $data -Name $name -Default $null) -isnot [bool]) { $valid = $false }
            }
            if ([string] (Get-OptionalProperty -InputObject $data -Name 'file' -Default '') -notmatch '^[A-Za-z0-9_.-]{1,60}$') { $valid = $false }
        }
    }
    return [pscustomobject]@{ Valid = $valid; Refused = $refused; Reason = $reason; Data = $(if ($valid) { $data } else { $null }); Rows = @($rows); Notes = @($notes); Truncated = (-not $begin) }
}

# Het lege resultaat van een lezing: wat Read-VmLogPages teruggeeft als er niets te lezen was (en wat de aanroepers gebruiken voor een logboek dat ze niet probeerden).
function New-LogPageResult {
    [CmdletBinding()]
    param(
        [string] $File = '',

        [int] $Index = 0,

        [string] $Filter = 'all',

        [string] $Label = '',

        [bool] $Attempted = $true,

        [bool] $Skipped = $false,

        [string] $Detail = ''
    )

    return [pscustomobject]@{
        File = $File; Index = $Index; Filter = $Filter; Label = $(if ($Label) { $Label } elseif ($File) { $File } else { "logboek $Index" })
        Attempted = $Attempted; Ok = $false; Skipped = $Skipped; Detail = $Detail; Read = $false; Name = ''
        Total = 0; Selected = 0; Floor = 0; Lowest = 0; Pages = 0; Complete = $false; Rows = @(); Notes = @(); Cut = 0; Seconds = 0
    }
}

# Een logboek lezen, pagina voor pagina, van het eind naar het begin. Geeft altijd een object (gooit niet): Ok zegt of de eerste pagina een geldig antwoord gaf, Read of het logboek er was en te lezen was, Complete of alle
# regels van het venster zijn gelezen, Rows de regels op de volgorde van het logboek (Index, Time, Text), Total en Selected het aantal regels in het logboek en na het filter, Floor het eerste nummer van het venster, Lowest het
# laagste nummer dat gelezen is, Pages het aantal aanroepen, Skipped of de bewaker van de VM opgaf en Detail waarom er iets niet gelezen is.
function Read-VmLogPages {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [string] $File = '',

        [int] $Index = 0,

        [ValidateSet('all', 'applocker')]
        [string] $Filter = 'all',

        [int] $Tail = 200,

        [int] $MaxPages = $script:LogPageMaxPages,

        [string] $Label = ''
    )

    $result = New-LogPageResult -File $File -Index $Index -Filter $Filter -Label $Label
    $clock = $Session.Clock
    $started = & $clock
    $pages = [System.Collections.Generic.List[object]]::new()
    $stop = ''
    try {
        $to = -1
        $floor = -1
        for ($page = 1; $page -le $MaxPages; $page++) {
            if (Test-VmGuardGaveUp) {
                $result.Skipped = $true
                $stop = "de bewaker van de VM gaf op: $(Get-VmGuardGiveUpText)"
                break
            }
            if ($page -gt 1) {
                $remaining = Get-RunRemainingMinutes -Clock $clock
                if ($null -ne $remaining -and $remaining -lt $script:LogPageMinimumMinutes) {
                    $stop = "er zijn nog maar $([int] [math]::Floor([math]::Max(0.0, [double] $remaining))) minuten over in deze stap"
                    break
                }
            }
            $text = Get-LogPageScriptText -File $File -Index $Index -Filter $Filter -To $to -Floor $floor -Tail $Tail
            $parsed = $null
            $failure = ''
            for ($attempt = 1; $attempt -le $script:LogPageAttempts; $attempt++) {
                if ($attempt -gt 1) { & $Session.Sleep $script:LogPageRetrySeconds }
                $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                    -ScriptText $text -Description "logboek lezen ($($result.Label), pagina $page)" -TimeoutSeconds $script:LogPageTimeoutSeconds
                if (-not $run.Success) {
                    $failure = "de Run Command mislukte: $($run.Detail)"
                    if ($run.Skipped) { $result.Skipped = $true; break }
                    continue
                }
                $parsed = ConvertFrom-LogPageOutput -Text $run.StdOut
                if ($parsed.Valid -or $parsed.Refused) { $failure = ''; break }
                $failure = "geen geldige resultaatregel RISE-LOGPAGE (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                $parsed = $null
            }
            if ($result.Skipped) { $stop = $failure; break }
            if ($null -eq $parsed -or $parsed.Refused) {
                $stop = $(if ($null -ne $parsed -and $parsed.Refused) { "het script weigerde de vraag (reden: $($parsed.Reason))" } else { $failure })
                break
            }
            $result.Pages = $page
            $data = $parsed.Data
            foreach ($note in @($parsed.Notes)) { if (@($result.Notes) -notcontains $note) { $result.Notes = @($result.Notes) + $note } }
            if ($page -eq 1) {
                $result.Ok = $true
                $result.Name = [string] $data.file
                $result.Read = [bool] $data.read
                $result.Total = [int] $data.total
                $result.Selected = [int] $data.selected
                $result.Floor = [int] $data.floor
                $result.Lowest = [int] $data.to
                if (-not $result.Read) { break }
            }
            elseif ([int] $data.from -ge $to -and [int] $data.count -eq 0) {
                $stop = 'een pagina bracht geen oudere regels'
                break
            }
            $pages.Insert(0, @($parsed.Rows))
            $result.Cut += [int] $data.cut
            $result.Lowest = [int] $data.from
            if (-not [bool] $data.more) { $result.Complete = $true; break }
            $to = [int] $data.from
            $floor = [int] $data.floor
        }
        if ($result.Ok -and $result.Read -and $result.Selected -eq 0) { $result.Complete = $true }
        if ($result.Ok -and $result.Read -and -not $result.Complete) {
            if (-not $stop) { $stop = "de grens van $MaxPages pagina's" }
            $result.Detail = "de oudste $([int] ($result.Lowest - $result.Floor)) regels van het venster (regel $($result.Floor) tot en met $($result.Lowest - 1) van $($result.Selected)) zijn niet gelezen; reden: $stop"
        }
        elseif (-not $result.Ok) {
            $result.Detail = $(if ($stop) { $stop } else { 'geen antwoord van de VM' })
        }
    }
    catch {
        $result.Detail = "het lezen brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($set in @($pages)) { foreach ($row in @($set)) { $rows.Add($row) } }
    $result.Rows = @($rows)
    $result.Seconds = [int] ((& $clock) - $started).TotalSeconds
    return $result
}

# De regels van een logboek voor een codeblok: de tijd (UTC), tussen haakjes de seconden ten opzichte van elke referentie (een lijst van { Name; Time }: het opstarten, het begin van de eerste-start-taak, apply-profile klaar)
# en de tekst zoals het logboek hem heeft. Een regel zonder tijd heeft een streepje.
function Get-LogPageRowText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result,

        [AllowNull()]
        [object[]] $Reference = @()
    )

    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($row in @(Get-OptionalProperty -InputObject $Result -Name 'Rows' -Default @())) {
        $moment = $(if ($row.Time -is [datetime]) { Format-LayersTime -Time $row.Time } else { '-' })
        $offsets = [System.Collections.Generic.List[string]]::new()
        if ($row.Time -is [datetime]) {
            foreach ($item in @($Reference)) {
                if ($null -eq $item -or $item.Time -isnot [datetime]) { continue }
                $offsets.Add("$($item.Name) $(Format-StartOffset -Time $row.Time -Reference $item.Time)")
            }
        }
        $out.Add("$($row.Index) $moment$(if ($offsets.Count -gt 0) { ' [' + ($offsets -join '; ') + ']' }) $($row.Text)")
    }
    return @($out)
}

# De regels van een logboek als onderdeel van een sectie: een kop, wat er gelezen is (of waarom niet) en de regels in een codeblok, geen tabel. Reference is de lijst van { Name; Time } voor de seconden achter de tijd.
function Get-LogPageSectionLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Result,

        [Parameter(Mandatory)]
        [string] $Title,

        [AllowNull()]
        [object[]] $Reference = @(),

        [string] $Heading = '#####'
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("$Heading $Title")
    $lines.Add('')
    if ($null -eq $Result) {
        $lines.Add('- NIET gelezen: de pipeline las dit logboek niet.')
        $lines.Add('')
        return @($lines)
    }
    $label = [string] (Get-OptionalProperty -InputObject $Result -Name 'Label' -Default 'het logboek')
    $detail = [string] (Get-OptionalProperty -InputObject $Result -Name 'Detail' -Default '')
    $notes = @(Get-OptionalProperty -InputObject $Result -Name 'Notes' -Default @())
    if ((Get-OptionalProperty -InputObject $Result -Name 'Ok' -Default $false) -ne $true) {
        $lines.Add("- NIET gelezen ($label): $(if ($detail) { $detail } else { 'geen antwoord van de VM' }).")
        $lines.Add('')
        return @($lines)
    }
    if ((Get-OptionalProperty -InputObject $Result -Name 'Read' -Default $false) -ne $true) {
        $reasons = @($notes | ForEach-Object { $unread = [regex]::Match([string] $_, '^niet gelezen \((?<r>.*)\)$'); if ($unread.Success) { $unread.Groups['r'].Value } else { [string] $_ } })
        $lines.Add("- NIET gelezen ($label): $(if ($reasons.Count -gt 0) { $reasons -join '; ' } else { 'het logboek is er niet of is niet te lezen' }). Een image zonder dit logboek (of een eerste start die nog niet liep) heeft het niet.")
        $lines.Add('')
        return @($lines)
    }
    $rows = @(Get-OptionalProperty -InputObject $Result -Name 'Rows' -Default @())
    $filterText = $(if ([string] $Result.Filter -eq 'applocker') { "; na het filter op AppLocker en het bewijs van de omzetting (de stappen van de ladder, de momentopnamen, de omgezette bestanden, Srp\Gp, SrpV2, Registry.pol en gpt.ini): $($Result.Selected) regels" } else { '' })
    $range = $(if ($rows.Count -gt 0) { "regel $($rows[0].Index) tot en met $($rows[$rows.Count - 1].Index) van $($Result.Selected)" } else { 'geen regels' })
    $lines.Add("- ${label}: $($Result.Total) regels in het logboek$filterText; hieronder $($rows.Count) regels op volle breedte ($range), gelezen in $($Result.Pages) aanroep(en) in $($Result.Seconds) seconden.")
    if ($Result.Complete -ne $true) { $lines.Add("- NIET alles gelezen: $(if ($detail) { $detail } else { 'de pipeline hield op voor het begin van het venster' }).") }
    foreach ($note in $notes) { $lines.Add("- $note.") }
    if ([int] (Get-OptionalProperty -InputObject $Result -Name 'Cut' -Default 0) -gt 0) { $lines.Add("- $($Result.Cut) regel(s) waren langer dan $($script:LogPageLineLength) tekens en eindigen op '...'.") }
    $lines.Add('- Elke regel: het nummer van de regel (na het filter), de tijd (UTC), tussen haakjes de seconden ten opzichte van de genoemde gebeurtenis (+ is erna) en de tekst zoals het logboek hem heeft (zonder het niveau INFO); gemaskeerd (ID''s, gebruikers, e-mailadressen) en in ASCII.')
    if ($rows.Count -gt 0) {
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @(Get-LogPageRowText -Result $Result -Reference @($Reference)))) { $lines.Add($line) }
    }
    $lines.Add('')
    return @($lines)
}
