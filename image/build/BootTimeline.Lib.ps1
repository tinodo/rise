Set-StrictMode -Version Latest

# De tijdlijn van de VM: het deel timeline en het deel userdata van runcommand\Read-BootTimeline.ps1, gelezen en als tabel in de sectie 'Welke laag deed wat'. De regels van de VM zijn 'SLEUTEL veld=waarde ...' met
# tijden als yyyy-MM-ddTHH:mm:ssZ op de klok van de VM; hier worden ze gelezen en omgerekend naar de seconden na het opstarten van Windows. De pipeline neemt de momentopname direct na de kanarie (de VM is dan net
# opgestart) en een tweede na de late ronde, zodat te zien is wanneer AppIDSvc startte, wanneer het AppLocker-beleid werd toegepast (8001), wanneer AppLocker voor het eerst iets beoordeelde (8002, 8004) voor een
# SYSTEM-proces en voor een studentproces en wanneer Code Integrity zijn beleid laadde (3099), naast de tijden van de kanarie en de late ronde. Het doel: zien of handhaving van het moment na het opstarten afhangt.

# Het deel timeline als object. $null als het deel niet gelezen is.
function ConvertFrom-LayersTimeline {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    if ($null -eq $Part -or (Get-OptionalProperty -InputObject $Part -Name 'Ok' -Default $false) -ne $true) { return $null }
    $timeline = [pscustomobject]@{
        Now = $null
        Boot = $null
        FirstBoot = $null
        AppId = ''
        AppIdStartType = ''
        Driver = ''
        AppIdStart = $null
        AppIdStartSource = ''
        AppIdStartCount = 0
        Policy = [ordered]@{}
        Events = [ordered]@{}
        First = [ordered]@{}
        Ci3099 = $null
        Unread = [System.Collections.Generic.List[string]]::new()
    }
    $value = { param([string] $Line, [string] $Key) $m = [regex]::Match($Line, "(?:^| )$Key=(?<v>\S*)"); if ($m.Success) { $m.Groups['v'].Value } else { '' } }
    $timeList = { param([string] $Text) @(($Text -split ',') | ForEach-Object { ConvertTo-LayersUtc -Text $_ } | Where-Object { $null -ne $_ }) }
    foreach ($line in @($Part.Lines)) {
        $text = [string] $line
        if ($text.StartsWith('TIJD ', [StringComparison]::Ordinal)) { $timeline.Now = ConvertTo-LayersUtc -Text (& $value $text 'nu') }
        elseif ($text.StartsWith('OPSTART ', [StringComparison]::Ordinal)) {
            $time = ConvertTo-LayersUtc -Text (& $value $text 'tijd')
            if ($null -ne $time) { $timeline.Boot = $time } else { $timeline.Unread.Add('de opstarttijd van Windows') }
        }
        elseif ($text.StartsWith('EERSTESTART ', [StringComparison]::Ordinal)) {
            if ($text -match '^EERSTESTART niet gelezen') { $timeline.Unread.Add('first-boot.json') }
            else {
                $timeline.FirstBoot = [pscustomobject]@{
                    Result = (& $value $text 'result'); Attempts = (& $value $text 'poging'); Started = (ConvertTo-LayersUtc -Text (& $value $text 'begon')); Finished = (ConvertTo-LayersUtc -Text (& $value $text 'klaar'))
                    Boot = (ConvertTo-LayersUtc -Text (& $value $text 'opstart')); PendingReboot = (& $value $text 'herstart'); Apply = (ConvertTo-LayersUtc -Text (& $value $text 'apply'))
                    Previous = (ConvertTo-LayersUtc -Text (& $value $text 'vorige'))
                }
            }
        }
        elseif ($text.StartsWith('APPIDSVC-START ', [StringComparison]::Ordinal)) {
            $time = ConvertTo-LayersUtc -Text (& $value $text 'tijd')
            if ($null -ne $time) {
                $timeline.AppIdStart = $time
                $timeline.AppIdStartSource = 'System 7036 (de dienst kwam in de toestand running)'
                $count = 0
                if ([int]::TryParse((& $value $text 'aantal'), [ref] $count)) { $timeline.AppIdStartCount = $count }
            }
        }
        elseif ($text.StartsWith('APPIDSVC-PROCES ', [StringComparison]::Ordinal)) {
            $time = ConvertTo-LayersUtc -Text (& $value $text 'tijd')
            if ($null -ne $time -and $null -eq $timeline.AppIdStart) {
                $timeline.AppIdStart = $time
                $timeline.AppIdStartSource = 'het proces dat de dienst draait (een gedeeld svchost-proces kan eerder zijn gestart dan de dienst)'
            }
        }
        elseif ($text.StartsWith('APPIDSVC ', [StringComparison]::Ordinal)) {
            if ($text -match '^APPIDSVC niet te lezen') { $timeline.Unread.Add('de toestand van AppIDSvc') }
            else { $timeline.AppId = (& $value $text 'status'); $timeline.AppIdStartType = (& $value $text 'starttype') }
        }
        elseif ($text.StartsWith('DRIVER ', [StringComparison]::Ordinal)) {
            if ($text -match 'niet te lezen|gaf geen status') { $timeline.Unread.Add('de toestand van de driver appid') } else { $timeline.Driver = (& $value $text 'status') }
        }
        elseif ($text.StartsWith('POLICY ', [StringComparison]::Ordinal)) {
            $unread = [regex]::Match($text, '^POLICY log=(?<log>.+?) niet gelezen')
            if ($unread.Success) {
                $timeline.Policy[$unread.Groups['log'].Value] = [pscustomobject]@{ Times = @(); None = $false; Unread = $true }
                $timeline.Unread.Add("de gebeurtenissen 8001 van $($unread.Groups['log'].Value)")
                continue
            }
            $match = [regex]::Match($text, '^POLICY log=(?<log>.+?) id=8001(?: (?<rest>.*))?$')
            if (-not $match.Success) { continue }
            $rest = $match.Groups['rest'].Value
            $log = $match.Groups['log'].Value
            if ($rest -eq 'geen') { $timeline.Policy[$log] = [pscustomobject]@{ Times = @(); None = $true; Unread = $false } }
            else { $timeline.Policy[$log] = [pscustomobject]@{ Times = @(& $timeList (& $value $rest 'tijden')); None = $false; Unread = $false } }
        }
        elseif ($text.StartsWith('EVENT ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($text, '^EVENT log=(?<log>.+?) id=(?<id>[0-9]+)(?: (?<rest>.*))?$')
            if (-not $match.Success) { continue }
            $key = "$($match.Groups['log'].Value)|$($match.Groups['id'].Value)"
            $rest = $match.Groups['rest'].Value
            $item = [pscustomobject]@{ Log = $match.Groups['log'].Value; Id = $match.Groups['id'].Value; None = $false; Unread = $false; First = $null; Last = $null }
            if ($rest -eq 'geen') { $item.None = $true }
            elseif ($rest -match '^niet gelezen') { $item.Unread = $true; $timeline.Unread.Add("de gebeurtenissen $($match.Groups['id'].Value) van $($match.Groups['log'].Value)") }
            else { $item.First = ConvertTo-LayersUtc -Text (& $value $rest 'eerste'); $item.Last = ConvertTo-LayersUtc -Text (& $value $rest 'laatste') }
            $timeline.Events[$key] = $item
        }
        elseif ($text.StartsWith('EERSTE ', [StringComparison]::Ordinal)) {
            $match = [regex]::Match($text, '^EERSTE log=(?<log>.+?) id=(?<id>[0-9]+) (?<rest>.*)$')
            if (-not $match.Success) { continue }
            $key = "$($match.Groups['log'].Value)|$($match.Groups['id'].Value)"
            $rest = $match.Groups['rest'].Value
            $pair = [regex]::Match($rest, '^SYSTEEM=(?<sys>\S+)(?: \((?<sysnote>[^)]*)\))? STUDENT=(?<stu>\S+)(?: \((?<stunote>[^)]*)\))?')
            if (-not $pair.Success) {
                $timeline.First[$key] = [pscustomobject]@{ Log = $match.Groups['log'].Value; Id = $match.Groups['id'].Value; Unread = $true; System = $null; SystemNote = ''; Student = $null; StudentNote = '' }
                $timeline.Unread.Add("de eerste gebeurtenissen $($match.Groups['id'].Value) van een SYSTEM-proces en een studentproces")
                continue
            }
            $timeline.First[$key] = [pscustomobject]@{
                Log = $match.Groups['log'].Value; Id = $match.Groups['id'].Value; Unread = $false
                System = (ConvertTo-LayersUtc -Text $pair.Groups['sys'].Value); SystemNote = $pair.Groups['sysnote'].Value
                Student = (ConvertTo-LayersUtc -Text $pair.Groups['stu'].Value); StudentNote = $pair.Groups['stunote'].Value
            }
        }
        elseif ($text.StartsWith('CI3099 ', [StringComparison]::Ordinal)) {
            if ($text -match '^CI3099 niet gelezen') { $timeline.Ci3099 = [pscustomobject]@{ Times = @(); None = $false; Unread = $true }; $timeline.Unread.Add('de gebeurtenissen 3099') }
            elseif ($text -match '^CI3099 geen') { $timeline.Ci3099 = [pscustomobject]@{ Times = @(); None = $true; Unread = $false } }
            else { $timeline.Ci3099 = [pscustomobject]@{ Times = @(& $timeList (& $value $text 'tijden')); None = $false; Unread = $false } }
        }
    }
    return $timeline
}

function Test-LayersSameTime {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $First,

        [AllowNull()]
        [object] $Second
    )

    if ($First -isnot [datetime] -or $Second -isnot [datetime]) { return $false }
    return ($First -eq $Second)
}

# De seconden ten opzichte van het opstarten als tekst: '+45 s' of '-455 s'.
function Format-LayersSeconds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $Seconds
    )

    if ($Seconds -ge 0) { return "+$Seconds s" }
    return "$Seconds s"
}

# Een lijst tijden voor een cel: elke tijd met de seconden na het opstarten, alleen het uur van de dag als de datum die van het opstarten is.
function Format-LayersTimeList {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Times,

        [AllowNull()]
        [object] $Boot
    )

    $items = @(@($Times) | Where-Object { $_ -is [datetime] } | ForEach-Object {
            $clock = $_.ToUniversalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
            if ($Boot -is [datetime]) { "$clock ($(Format-LayersSeconds -Seconds ([int] [math]::Round(($_.ToUniversalTime() - $Boot.ToUniversalTime()).TotalSeconds))))" } else { $clock }
        })
    return ($items -join '; ')
}

# Een cel voor een gebeurtenis in de tabel van de tijden: eerste en laatste, met de seconden na het opstarten.
function Format-LayersEventCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline,

        [Parameter(Mandatory)]
        [string] $Key
    )

    if ($null -eq $Timeline) { return 'NIET gelezen' }
    if (-not $Timeline.Events.Contains($Key)) { return 'NIET gelezen' }
    $event = $Timeline.Events[$Key]
    if ($event.Unread) { return 'NIET gelezen' }
    if ($event.None) { return 'geen gebeurtenis' }
    if (Test-LayersSameTime -First $event.First -Second $event.Last) { return (Format-LayersMoment -Time $event.First -Boot $Timeline.Boot) }
    return "eerste $(Format-LayersMoment -Time $event.First -Boot $Timeline.Boot); laatste $(Format-LayersMoment -Time $event.Last -Boot $Timeline.Boot)"
}

# De cel voor alle gebeurtenissen 8001 van een logboek.
function Format-LayersPolicyCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline,

        [Parameter(Mandatory)]
        [string] $Log
    )

    if ($null -eq $Timeline -or -not $Timeline.Policy.Contains($Log)) { return 'NIET gelezen' }
    $policy = $Timeline.Policy[$Log]
    if ($policy.Unread) { return 'NIET gelezen' }
    if ($policy.None) { return 'geen gebeurtenis 8001' }
    return "$(@($policy.Times).Count) keer: $(Format-LayersTimeList -Times @($policy.Times) -Boot $Timeline.Boot)"
}

# De cel voor de eerste gebeurtenis van een SYSTEM-proces of van een studentproces.
function Format-LayersFirstCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline,

        [Parameter(Mandatory)]
        [string] $Key,

        [Parameter(Mandatory)]
        [ValidateSet('System', 'Student')]
        [string] $Who
    )

    if ($null -eq $Timeline -or -not $Timeline.First.Contains($Key)) { return 'NIET gelezen' }
    $item = $Timeline.First[$Key]
    if ($item.Unread) { return 'NIET gelezen' }
    $time = $(if ($Who -eq 'System') { $item.System } else { $item.Student })
    $note = $(if ($Who -eq 'System') { $item.SystemNote } else { $item.StudentNote })
    if ($time -is [datetime]) { return (Format-LayersMoment -Time $time -Boot $Timeline.Boot) }
    return "geen$(if ($note) { " ($note)" } else { '' })"
}

# De marge na het einde van de stap apply-profile (seconden): de tijd van een stap in first-boot.json is het moment waarop first-boot.ps1 hem als klaar noteerde, dus een 8001 van de stap staat er meestal vlak voor.
$script:LayersApplyMarginSeconds = 10

# Wanneer het AppLocker-beleid (gebeurtenis 8001, het beleid is toegepast) in de eerste start werd toegepast, uit de tijden van een momentopname (het deel timeline): (1) het eerste 8001 vanaf de opstart waarin de eerste
# start liep, in seconden na het begin van de eerste-start-taak (negatief: ervoor), en (2) het aantal 8001 tijdens apply-profile: vanaf het einde van de stap ervoor tot LayersApplyMarginSeconds na het einde van de stap
# apply-profile. Het zijn tellingen van wat het logboek zegt (de nieuwste 20 gebeurtenissen); of een 8001 het beleid ook in het geheugen van AppIDSvc laadde, is niet gemeten. Geeft altijd een object en gooit niet.
# FirstState en ApplyState zijn read (gemeten), none (gelezen: er is geen) of unknown (niet te lezen; de reden staat erbij).
function Get-LayersStartFact {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline,

        [string] $Log = 'EXE and DLL'
    )

    $fact = [pscustomobject]@{
        Log = $Log
        FirstState = 'unknown'; FirstTime = $null; FirstSeconds = $null; FirstReason = ''
        ApplyState = 'unknown'; ApplyCount = $null; ApplyTimes = @(); ApplyReason = ''
    }
    if ($null -eq $Timeline) {
        $fact.FirstReason = 'het deel timeline is niet gelezen'
        $fact.ApplyReason = $fact.FirstReason
        return $fact
    }
    $policy = $(if ($Timeline.Policy.Contains($Log)) { $Timeline.Policy[$Log] } else { $null })
    if ($null -eq $policy -or $policy.Unread) {
        $fact.FirstReason = "de gebeurtenissen 8001 van $Log zijn niet gelezen"
        $fact.ApplyReason = $fact.FirstReason
        return $fact
    }
    $times = @(@($policy.Times) | Where-Object { $_ -is [datetime] } | Sort-Object)
    $first = $Timeline.FirstBoot
    if ($null -eq $first) {
        $fact.FirstReason = 'first-boot.json is niet gelezen'
        $fact.ApplyReason = $fact.FirstReason
        return $fact
    }
    if ($first.Started -isnot [datetime]) {
        $fact.FirstReason = 'het begin van de eerste start staat niet in first-boot.json'
    }
    else {
        $since = $(if ($first.Boot -is [datetime]) { $first.Boot } else { $first.Started })
        $after = @($times | Where-Object { $_ -ge $since })
        if ($after.Count -eq 0) {
            $fact.FirstState = 'none'
        }
        else {
            $fact.FirstState = 'read'
            $fact.FirstTime = $after[0]
            $fact.FirstSeconds = [int] [math]::Round(($after[0] - $first.Started).TotalSeconds)
        }
    }
    if ($first.Apply -isnot [datetime]) {
        $fact.ApplyReason = 'de tijd van de stap apply-profile staat niet in first-boot.json'
    }
    elseif ($first.Previous -isnot [datetime]) {
        $fact.ApplyReason = 'de tijd van de stap voor apply-profile is niet gelezen (een script van de VM van voor deze meting, of apply-profile was de eerste stap)'
    }
    else {
        $end = $first.Apply.AddSeconds($script:LayersApplyMarginSeconds)
        $inside = @($times | Where-Object { $_ -ge $first.Previous -and $_ -le $end })
        $fact.ApplyState = $(if ($inside.Count -gt 0) { 'read' } else { 'none' })
        $fact.ApplyCount = $inside.Count
        $fact.ApplyTimes = @($inside)
    }
    return $fact
}

# De cel met het eerste 8001 vanaf de opstart van de eerste start, ten opzichte van het begin van de eerste-start-taak.
function Format-LayersStartFirstCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline
    )

    if ($null -eq $Timeline) { return 'NIET gelezen' }
    $fact = Get-LayersStartFact -Timeline $Timeline
    if ($fact.FirstState -eq 'read') {
        return "$(Format-LayersSeconds -Seconds $fact.FirstSeconds) na het begin van de eerste-start-taak ($($fact.FirstTime.ToUniversalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)))"
    }
    if ($fact.FirstState -eq 'none') { return 'geen gebeurtenis 8001 vanaf de opstart van de eerste start' }
    return "NIET vast te stellen: $($fact.FirstReason)"
}

# De cel met het aantal 8001 tijdens apply-profile.
function Format-LayersStartApplyCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Timeline
    )

    if ($null -eq $Timeline) { return 'NIET gelezen' }
    $fact = Get-LayersStartFact -Timeline $Timeline
    if ($fact.ApplyState -eq 'read') { return "$($fact.ApplyCount) keer: $(Format-LayersTimeList -Times @($fact.ApplyTimes) -Boot $Timeline.Boot)" }
    if ($fact.ApplyState -eq 'none') { return '0 keer: geen gebeurtenis 8001 tijdens apply-profile' }
    return "NIET vast te stellen: $($fact.ApplyReason)"
}

# De tabel van de tijden: wat er gebeurde direct na de kanarie (de momentopname vlak daarna, de VM is net opgestart) en na de late ronde, op de klok van de VM, met de seconden na het opstarten van Windows; daarna
# de late ronde zelf. Early en Late zijn de objecten van ConvertFrom-LayersTimeline (of $null als het deel niet gelezen is); LateRound is dat van Get-AcceptanceRoundInfo.
function Get-LayersTimelineSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Early,

        [AllowNull()]
        [object] $Late,

        [AllowNull()]
        [object] $LateRound
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### Tijden (klok van de VM, UTC; seconden na het opstarten van Windows)')
    $lines.Add('')
    if ($null -eq $Early -and $null -eq $Late) {
        $lines.Add('- NIET gelezen: het deel timeline van Read-BootTimeline.ps1 gaf geen geldig antwoord, direct na de kanarie niet en na de late ronde niet. Er zijn dus geen tijden van het opstarten, de eerste start, AppIDSvc en de gebeurtenissen 8001, 8002 en 8004.')
        $lines.Add('')
    }
    else {
        $moment = { param($Timeline, $Time) if ($null -eq $Timeline) { 'NIET gelezen' } else { Format-LayersMoment -Time $Time -Boot $Timeline.Boot } }
        $text = { param($Timeline, [scriptblock] $Pick) if ($null -eq $Timeline) { 'NIET gelezen' } else { & $Pick $Timeline } }
        $both = { param([string] $Label, [scriptblock] $Pick) @($Label, (& $text $Early $Pick), (& $text $Late $Pick)) }
        $lines.Add('| Wat | Direct na de kanarie | Na de late ronde |')
        $lines.Add('|---|---|---|')
        $rows = [System.Collections.Generic.List[object]]::new()
        $rows.Add(@('Momentopname genomen', (& $moment $Early $(if ($null -ne $Early) { $Early.Now } else { $null })), (& $moment $Late $(if ($null -ne $Late) { $Late.Now } else { $null }))))
        $rows.Add((& $both 'Windows opgestart (LastBootUpTime, zoals Get-RiseBootTime)' { param($t) Format-LayersTime -Time $t.Boot }))
        $rows.Add((& $both 'Eerste start (first-boot.json)' { param($t) if ($null -eq $t.FirstBoot) { 'first-boot.json niet gelezen' } else { "result $($t.FirstBoot.Result), poging $($t.FirstBoot.Attempts), herstart nodig: $($t.FirstBoot.PendingReboot)" } }))
        $rows.Add((& $both 'Eerste start begon' { param($t) if ($null -eq $t.FirstBoot) { 'onbekend' } else { Format-LayersMoment -Time $t.FirstBoot.Started -Boot $t.Boot } }))
        $rows.Add((& $both 'Eerste start klaar' { param($t) if ($null -eq $t.FirstBoot) { 'onbekend' } else { Format-LayersMoment -Time $t.FirstBoot.Finished -Boot $t.Boot } }))
        $rows.Add((& $both 'Stap apply-profile klaar (het AppLocker-beleid is dan gezet)' { param($t) if ($null -eq $t.FirstBoot) { 'onbekend' } else { Format-LayersMoment -Time $t.FirstBoot.Apply -Boot $t.Boot } }))
        $rows.Add(@('AppLocker EXE and DLL: eerste 8001 vanaf de opstart van de eerste start, na het begin van de eerste-start-taak', (Format-LayersStartFirstCell -Timeline $Early), (Format-LayersStartFirstCell -Timeline $Late)))
        $rows.Add(@("AppLocker EXE and DLL: 8001 tijdens apply-profile (van het einde van de stap ervoor tot $($script:LayersApplyMarginSeconds) s na het einde van apply-profile)", (Format-LayersStartApplyCell -Timeline $Early), (Format-LayersStartApplyCell -Timeline $Late)))
        $rows.Add((& $both 'AppIDSvc (Application Identity)' { param($t) if (-not $t.AppId) { 'onbekend' } else { "Status $($t.AppId), starttype $($t.AppIdStartType)" } }))
        $rows.Add((& $both 'Driver appid' { param($t) if ($t.Driver) { "STATE $($t.Driver)" } else { 'onbekend' } }))
        $rows.Add((& $both 'AppIDSvc gestart' { param($t) if ($null -eq $t.AppIdStart) { 'niet vastgesteld' } else { "$(Format-LayersMoment -Time $t.AppIdStart -Boot $t.Boot) volgens $($t.AppIdStartSource)" } }))
        foreach ($log in 'EXE and DLL', 'MSI and Script') {
            $rows.Add(@("AppLocker $($log): ALLE 8001 (het beleid is toegepast)", (Format-LayersPolicyCell -Timeline $Early -Log $log), (Format-LayersPolicyCell -Timeline $Late -Log $log)))
        }
        $labels = @{ '8000' = 'beleid NIET toegepast'; '8002' = 'toegestaan'; '8003' = 'audit: zou blokkeren'; '8004' = 'geblokkeerd'; '8005' = 'toegestaan'; '8006' = 'audit: zou blokkeren'; '8007' = 'geblokkeerd' }
        foreach ($key in @('EXE and DLL|8000', 'EXE and DLL|8002', 'EXE and DLL|8003', 'EXE and DLL|8004', 'MSI and Script|8005', 'MSI and Script|8006', 'MSI and Script|8007')) {
            $parts = $key -split '\|'
            $rows.Add(@("AppLocker $($parts[0]): $($parts[1]) ($($labels[$parts[1]])), eerste en laatste", (Format-LayersEventCell -Timeline $Early -Key $key), (Format-LayersEventCell -Timeline $Late -Key $key)))
        }
        foreach ($id in '8002', '8004') {
            $key = "EXE and DLL|$id"
            $rows.Add(@("Eerste $id van een SYSTEM-proces (TargetUser)", (Format-LayersFirstCell -Timeline $Early -Key $key -Who System), (Format-LayersFirstCell -Timeline $Late -Key $key -Who System)))
            $rows.Add(@("Eerste $id van een studentproces (TargetUser)", (Format-LayersFirstCell -Timeline $Early -Key $key -Who Student), (Format-LayersFirstCell -Timeline $Late -Key $key -Who Student)))
        }
        $ciCell = { param($t) if ($null -eq $t.Ci3099) { 'NIET gelezen' } elseif ($t.Ci3099.Unread) { 'NIET gelezen' } elseif ($t.Ci3099.None) { 'geen gebeurtenis 3099' } else { "$(@($t.Ci3099.Times).Count) keer: $(Format-LayersTimeList -Times @($t.Ci3099.Times) -Boot $t.Boot)" } }
        $rows.Add((& $both 'Code Integrity: 3099 (een beleid is geladen), de nieuwste 12' $ciCell))
        foreach ($row in $rows) {
            $lines.Add("| $(ConvertTo-RoundCell $row[0] 130) | $(ConvertTo-RoundCell $row[1] 420) | $(ConvertTo-RoundCell $row[2] 420) |")
        }
        $lines.Add('')
        $bootEarly = $(if ($null -ne $Early) { $Early.Boot } else { $null })
        $bootLate = $(if ($null -ne $Late) { $Late.Boot } else { $null })
        if ($bootEarly -is [datetime] -and $bootLate -is [datetime] -and $bootEarly -ne $bootLate) {
            $lines.Add("- LET OP: de VM is tussen de momentopname direct na de kanarie en die na de late ronde opnieuw opgestart (boottijd $(Format-LayersTime -Time $bootEarly) en $(Format-LayersTime -Time $bootLate)): de seconden na het opstarten horen bij de eigen boottijd van elke kolom.")
        }
        $lines.Add('- De eerste 8002 en 8004 van een studentproces zijn gezocht vanaf het begin van de kanarie (de student bestaat alleen tijdens de kanarie en de aanvalstest en wordt daarna verwijderd; "student" is AFGELEID uit de SID: een lokaal account met RID 1000 of hoger dat niet meer bestaat). De gebruiker van een gebeurtenis is TargetUser in UserData (de veldnaam is NIET gemeten: zie "Het gebruikersveld van AppLocker-gebeurtenissen"); zonder dat veld valt de lezing terug op de SID in de kop, en die is bij AppLocker de aanroeper (de SYSTEM-launcher).')
        foreach ($item in @(@('direct na de kanarie', $Early), @('na de late ronde', $Late))) {
            if ($null -ne $item[1] -and $item[1].Unread.Count -gt 0) { $lines.Add("- NIET gelezen $($item[0]): $(($item[1].Unread | Select-Object -Unique) -join '; ').") }
        }
        $lines.Add('')
    }
    if ($null -ne $LateRound) {
        $lines.Add('De late ronde zelf (acceptance.log: de eerste en de laatste regel met een tijd, op de klok van de VM; de kanarie heeft hierboven en hieronder een eigen tabel):')
        $lines.Add('')
        $lines.Add('| Ronde | Begon (VM) | Klaar (VM) | Duur | Begon (klok van de runner) | Voorbereiding | Resultaat |')
        $lines.Add('|---|---|---|---|---|---|---|')
        $bootLateValue = $(if ($null -ne $Late) { $Late.Boot } else { $null })
        $duration = $(if ($LateRound.Start -is [datetime] -and $LateRound.End -is [datetime]) { "$([int] [math]::Round(($LateRound.End - $LateRound.Start).TotalSeconds)) s" } else { 'onbekend' })
        $lines.Add("| $($LateRound.Name) | $(Format-LayersMoment -Time $LateRound.Start -Boot $bootLateValue) | $(Format-LayersMoment -Time $LateRound.End -Boot $bootLateValue) | $duration | $(Format-LayersTime -Time $LateRound.RunnerStart) | $(ConvertTo-RoundCell $LateRound.Setup 30) | $(ConvertTo-RoundCell $LateRound.Summary 60) |")
        $lines.Add('')
    }
    return @($lines)
}

# De ruwe, gemaskeerde UserData van een gebeurtenis 8002 en 8004 (deel userdata): zo wordt het veld met de gebruiker (TargetUser) gemeten, in plaats van aangenomen.
function Get-LayersUserDataSection {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Part
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('##### Het gebruikersveld van AppLocker-gebeurtenissen (UserData van een 8002 en een 8004)')
    $lines.Add('')
    if ($null -eq $Part -or -not $Part.Ok) {
        $lines.Add("- NIET gelezen: $(if ($null -ne $Part) { $Part.Detail } else { 'het deel userdata is niet gelezen' }). Of het veld TargetUser bestaat en wat het bevat, is NIET gemeten.")
        $lines.Add('')
        return @($lines)
    }
    $lines.Add('- De eigenaar van de payload zegt dat de SID in de kop van een gebeurtenis 8004 de SYSTEM-launcher is en dat de gebruiker van de poging in UserData staat als TargetUser; de veldnaam is niet gemeten. Hieronder staan de velden van een ruwe UserData per ID (veldnamen en waarden, SID''s en namen gemaskeerd; de klasse van de gebruiker staat in de regel USERDATA).')
    $lines.Add('')
    $lines.Add('```text')
    foreach ($line in @($Part.Lines | Where-Object { $_ -match '^(USERDATA|VELD) ' })) { $lines.Add($line) }
    $lines.Add('```')
    $lines.Add('')
    return @($lines)
}
