Set-StrictMode -Version Latest

# De gehandhaafde variant van mode test (postBuild.appControlVariant): de eerste gehandhaafde ronde testbaar maken zonder volle bouw van ruim 90 minuten. De test-VM heeft de beleidsbestanden van het image
# (auditversies, C:\RISE\policy) maar niet de bronnen en de generatoren. De pipeline stuurt daarom de generator van de repository (RiseAppControlPolicy.psm1 plus block-list.json voor de verbodsbasis en
# platform-signers.json voor de toegestane lijst, in stukken met SHA-256, zoals de overlay van de payload) naar een tijdelijke map op de VM, laat Build-AppControlVariant.ps1 daar per gevraagd beleid twee
# varianten maken met dezelfde beleids-ID als de auditversie (de gehandhaafde variant met een hogere versie, en een auditkopie met een nog hogere versie voor het herstel), en activeert de gehandhaafde
# varianten met CiTool.exe --update-policy (Control-AppControlVariant.ps1, deel activate): eerst de verbodsbasis (geen optie 16: werkt pas na een herstart), dan de toegestane lijst (optie 16: werkt direct, dus
# de VM-agent kan sneuvelen voor het antwoord van die stap terug is). postBuild.appControlVariant.denyBase en .allowList zeggen welke gehandhaafd worden (deny, allow of both). De toegestane lijst wordt
# gebouwd met de RISE-bestanden die op de test-VM staan (op hash) en met de platformonderdelen die platform-signers.json vaststelt (sinds #131: pad-regels voor wat ongetekend is, ondertekenaars en 'gedekt'), maar ZONDER de
# onderdelen met status 'niet vastgesteld' (een lege lijst als er geen zijn): de proef is juist om te zien wat een gehandhaafde lijst blokkeert; de post-mortem toont het per uitgever en per map.
#
# De HERSTELKNOP: voor de activering registreert Build-AppControlVariant.ps1 op een vast tijdstip (standaard 60 minuten later, postBuild.appControlVariant.recoveryMinutes) eenmalige taken als SYSTEM, alle met
# native programma's en dus zonder probleem met Constrained Language Mode: RISE-Variant-Recovery met CiTool.exe --update-policy naar de auditkopie van elk gehandhaafd beleid, en RISE-Variant-Restart met
# shutdown /r /f /t 120 (de herstart is dus gepland 120 seconden na het tijdstip van de knop) op hetzelfde tijdstip, LOS van CiTool. De herstart wacht niet op CiTool: in de proef van 26 december 2026
# keerde CiTool.exe --update-policy in de taak niet terug, Taakplanner brak de taak na de tijdslimiet van 10 minuten af en de tweede actie (de herstart) begon nooit; een taak voert haar acties na elkaar
# uit (Microsoft Learn, Task Actions, 2025-04-15). Een derde taak, de waarnemer RISE-Variant-Observer, schrijft 30 seconden voor het tijdstip tot de herstart elke 10 seconden in knob.log of CiTool.exe nog draait
# en welke versie CiTool --list-policies meldt; ze is een meetinstrument en de knop werkt zonder. Een gehandhaafd
# beleid kan de VM-agent breken (dan is de VM niet meer te lezen); de knop zet het beleid terug en herstart, en de bewaker van de VM (SafetyNet.Lib.ps1, Set-VmGuardVariant) wacht tot dat tijdstip plus de
# herstart in plaats van na 10 minuten op te geven. Komt de agent terug, dan leest de pipeline een POST-MORTEM (gebeurtenissen 3077 en 3089 van het gehandhaafde venster) en meldt 'de gehandhaafde ronde brak
# de VM-agent: dit werd geblokkeerd: ...'. Slaagt de gehandhaafde ronde, dan haalt de pipeline de taken weg na de eindstand.
#
# Wat draait waar: voor de activering (FullLanguage): de bouwstap. Na de activering draait Run Command naar verwachting in Constrained Language Mode (NIET gemeten): Control-AppControlVariant.ps1, de probe
# en de lezers zijn daarvoor geschreven; de kanarie en de aanvalstest hebben FullLanguage nodig en melden dan 'launcher-unavailable' (dat is een meting, geen fout van de pipeline).
# De test van deze VM telt nooit als geslaagd (Get-AppControlVariantProblem): het bewijst het beleid van de variant, NIET het image.

$script:VariantTaskName = 'RISE-Variant-Recovery'
$script:VariantRestartTaskName = 'RISE-Variant-Restart'
$script:VariantObserverTaskName = 'RISE-Variant-Observer'
# De herstart van de herstelknop is gepland zoveel seconden na het tijdstip van de knop (shutdown /t): CiTool krijgt zoveel tijd om de herstelversie te zetten, en de herstart wacht er niet op.
$script:VariantRestartSeconds = 120
$script:VariantBuildScriptName = 'Build-AppControlVariant.ps1'
$script:VariantControlScriptName = 'Control-AppControlVariant.ps1'
$script:VariantRoot = 'C:\Windows\Temp\rise-variant'
# De bronbestanden: de generator zelf en per beleid het bestand dat die gebruikt (de verbodslijst, de ondertekenaars van de platformonderdelen).
$script:VariantModuleFile = 'RiseAppControlPolicy.psm1'
$script:VariantRoleFile = [ordered]@{ deny = 'block-list.json'; allow = 'platform-signers.json' }
$script:VariantDefaultRecoveryMinutes = 60
$script:VariantMinimumRecoveryMinutes = 20
$script:VariantMaximumRecoveryMinutes = 90
# Wat de run nog moet hebben, naast het venster van de herstelknop, om te beginnen: de herstart na het venster, de post-mortem en het weghalen van de knop.
$script:VariantWorkMinutes = 22
# Na het tijdstip van de herstelknop: de herstart en de VM-agent die terugkomt.
$script:VariantRestartMarginMinutes = 12
$script:VariantAgentPollSeconds = 30
$script:VariantAfterRestartSeconds = 45
$script:VariantControlTimeoutSeconds = 300
$script:VariantMaxLostSeconds = 600
# Antwoordt de VM-agent zoveel seconden na de herstart nog niet, dan leest de pipeline een keer wat Azure zonder agent over de VM zegt (BootEvidence.Lib.ps1); aan het einde van de cyclus volgt de tweede lezing.
$script:VariantBootEvidenceSeconds = 600
$script:VariantPackageChunkChars = 20000

# De waarschuwing die in de samenvatting en in het probleem van de test staat; zegt welk beleid is gehandhaafd (deny, allow of both).
function Get-VariantBanner {
    [CmdletBinding()]
    param(
        [string] $Policies = 'deny'
    )

    $what = switch ($Policies) {
        'allow' { 'de toegestane lijst' }
        'both' { 'de verbodsbasis en de toegestane lijst' }
        default { 'de verbodsbasis' }
    }
    return "experiment: $what is op de test-VM gehandhaafd met een variant van het beleid uit de repository; dit bewijst dat beleid, NIET het image; de test telt nooit als geslaagd"
}

function Test-AppControlVariantRequested {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Settings
    )

    if ($null -eq $Settings) { return $false }
    $variant = Get-OptionalProperty -InputObject $Settings -Name 'AppControlVariant' -Default $null
    if ($null -eq $variant) { return $false }
    return ((Get-OptionalProperty -InputObject $variant -Name 'Active' -Default $false) -eq $true)
}

# Welke beleidsregels de variant op deze test-VM echt vervangt: wat de configuratie vraagt (enforced) en wat het image nog in audit heeft. Een beleid dat het image al gehandhaafd heeft, heeft geen auditversie
# om te vervangen. Geeft Policies (deny, allow, both of leeg) en Warnings (waarom iets is overgeslagen).
function Get-AppControlVariantPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Settings,

        [Parameter(Mandatory)]
        [object] $AppControl
    )

    $variant = Get-OptionalProperty -InputObject $Settings -Name 'AppControlVariant' -Default $null
    $warnings = [System.Collections.Generic.List[string]]::new()
    if ([string] $AppControl.Mode -ne 'audit') {
        $warnings.Add('postBuild.appControlVariant staat aan, maar de variant vervangt de auditversie van het image en werkt alleen als appControl.mode audit is; de variant is overgeslagen.')
        return [pscustomobject]@{ Policies = ''; Warnings = @($warnings) }
    }
    $wantDeny = ([string] (Get-OptionalProperty -InputObject $variant -Name 'DenyBase' -Default 'audit') -ceq 'enforced')
    $wantAllow = ([string] (Get-OptionalProperty -InputObject $variant -Name 'AllowList' -Default 'audit') -ceq 'enforced')
    $deny = $wantDeny
    $allow = $wantAllow
    if ($wantDeny -and [string] $AppControl.DenyBase -ceq 'enforced') {
        $deny = $false
        $warnings.Add('postBuild.appControlVariant.denyBase staat aan, maar de verbodsbasis van het image is al gehandhaafd (appControl.denyBase is enforced): er is geen auditversie om te vervangen; die beleidsregel van de variant is overgeslagen.')
    }
    if ($wantAllow -and [string] $AppControl.AllowList -ceq 'enforced') {
        $allow = $false
        $warnings.Add('postBuild.appControlVariant.allowList staat aan, maar de toegestane lijst van het image is al gehandhaafd (appControl.allowList is enforced): er is geen auditversie om te vervangen; die beleidsregel van de variant is overgeslagen.')
    }
    $policies = ''
    if ($deny -and $allow) { $policies = 'both' } elseif ($deny) { $policies = 'deny' } elseif ($allow) { $policies = 'allow' }
    if (-not $policies) { $warnings.Add('Er blijft geen beleidsregel over voor de variant; de variant is overgeslagen.') }
    return [pscustomobject]@{ Policies = $policies; Warnings = @($warnings) }
}

# De rollen (deny, allow) van een waarde als deny, allow of both, in de volgorde van de activering: de verbodsbasis eerst, de toegestane lijst (die direct werkt) als laatste.
function Get-VariantRole {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Policies
    )

    switch ($Policies) {
        'both' { return @('deny', 'allow') }
        'allow' { return @('allow') }
        default { return @('deny') }
    }
}

# De staat van de variant voor een test-VM. De cyclus maakt hem voor de start, zodat wat al gebeurd is bewaard blijft als een stap een fout gooit. Policies zegt welke beleidsregels de
# variant echt vervangt (deny, allow of both; zie Get-AppControlVariantPlan), standaard wat de configuratie vraagt.
function New-AppControlVariantState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Settings,

        [string] $Policies = ''
    )

    $variant = Get-OptionalProperty -InputObject $Settings -Name 'AppControlVariant' -Default $null
    $minutes = [int] (Get-OptionalProperty -InputObject $variant -Name 'RecoveryMinutes' -Default $script:VariantDefaultRecoveryMinutes)
    if (-not $Policies) { $Policies = [string] (Get-OptionalProperty -InputObject $variant -Name 'Policies' -Default 'deny') }
    return [pscustomobject]@{
        Requested = $true
        DenyBase = [string] (Get-OptionalProperty -InputObject $variant -Name 'DenyBase' -Default 'audit')
        AllowList = [string] (Get-OptionalProperty -InputObject $variant -Name 'AllowList' -Default 'audit')
        Policies = $Policies
        RecoveryMinutes = $minutes
        Outcome = 'niet-gestart'
        Phase = ''
        Notes = [System.Collections.Generic.List[string]]::new()
        Times = [System.Collections.Generic.List[object]]::new()
        Package = $null
        LaunchHelper = $null
        BlockNames = @()
        Build = $null
        Before = $null
        After = $null
        Activation = $null
        Activations = [System.Collections.Generic.List[object]]::new()
        RecoveryUtc = $null
        GraceUntilUtc = $null
        ActivatedUtc = $null
        RestartedUtc = $null
        AgentBackUtc = $null
        BootBeforeUtc = $null
        BootAfterUtc = $null
        Enforced = $false
        Fired = $null
        FiredEvidence = ''
        AgentLost = $false
        FailuresBefore = 0
        FailuresDuring = 0
        Probe = $null
        Canary = $null
        Window = $null
        Task = $null
        History = $null
        Knob = $null
        Removal = $null
        PostMortem = $false
        Seconds = 0
    }
}

function Add-VariantTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [datetime] $Utc
    )

    $State.Times.Add([pscustomobject]@{ Name = $Name; Utc = $Utc })
}

# --- Het pakket met de bronnen ---

# Het pakket: RiseAppControlPolicy.psm1 en per gevraagd beleid zijn bestand (block-list.json voor de verbodsbasis, platform-signers.json voor de toegestane lijst) uit image\policy\appcontrol, elk naar LF, gzip en
# base64 ('naam|sha256|bytes|base64', met ~ ertussen) in stukken. BlockNames zijn de namen uit block-list.json van de checkout: ALTIJD, ook als het pakket de verbodsbasis niet meestuurt (Get-VariantBlockName).
function Get-VariantBlockName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot
    )

    # Is de verbodsbasis van het image zelf gehandhaafd (de variant vervangt dan alleen de toegestane lijst), dan blokkeert die en moeten de gebeurtenissen 3077 voor die namen als verwacht tellen: in run 52303837102
    # stonden wscript, cscript, mshta en wsl onterecht als onverwacht, omdat de lijst alleen gevuld werd als het pakket block-list.json meestuurde. Een image van een andere commit kan een andere lijst hebben.
    $path = Join-Path (Join-Path $RepositoryRoot 'image\policy\appcontrol') 'block-list.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return @() }
    try { $document = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { return @() }
    return @(@(Get-OptionalProperty -InputObject $document -Name 'entries' -Default @()) | ForEach-Object { ([string] (Get-OptionalProperty -InputObject $_ -Name 'fileName' -Default '')).ToLowerInvariant() } | Where-Object { $_ })
}

function New-AppControlVariantPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [string] $Policies = 'deny',

        [int] $ChunkChars = $script:VariantPackageChunkChars
    )

    $folder = Join-Path $RepositoryRoot 'image\policy\appcontrol'
    $lines = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[object]]::new()
    $names = @($script:VariantModuleFile)
    foreach ($role in @(Get-VariantRole -Policies $Policies)) { $names += [string] $script:VariantRoleFile[$role] }
    foreach ($name in $names) {
        $path = Join-Path $folder $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Het bronbestand $name van de variant bestaat niet in de checkout (image/policy/appcontrol)."
        }
        $bytes = ConvertTo-LfBytes -Bytes ([System.IO.File]::ReadAllBytes($path))
        if (@($bytes | Where-Object { $_ -gt 127 }).Count -gt 0) {
            throw "Het bronbestand $name bevat tekens buiten ASCII; de variant stuurt alleen ASCII naar de VM."
        }
        $sha = Get-BytesSha256Hex -Bytes $bytes
        $memory = [System.IO.MemoryStream]::new()
        $gzip = [System.IO.Compression.GZipStream]::new($memory, [System.IO.Compression.CompressionLevel]::Optimal)
        try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
        $compressed = $memory.ToArray()
        $lines.Add($name + '|' + $sha + '|' + $bytes.Length + '|' + [Convert]::ToBase64String($compressed))
        $files.Add([pscustomobject]@{ Name = $name; Bytes = $bytes.Length; Sha256 = $sha; CompressedBytes = $compressed.Length })
    }
    $text = $lines -join '~'
    $chunks = [System.Collections.Generic.List[string]]::new()
    for ($offset = 0; $offset -lt $text.Length; $offset += $ChunkChars) {
        $chunks.Add($text.Substring($offset, [math]::Min($ChunkChars, $text.Length - $offset)))
    }
    return [pscustomobject]@{
        Files = @($files)
        Text = $text
        Length = $text.Length
        Sha256 = (Get-BytesSha256Hex -Bytes ([System.Text.Encoding]::ASCII.GetBytes($text)))
        Chunks = @($chunks)
        TotalBytes = [int] (@($files | Measure-Object -Property Bytes -Sum).Sum)
        BlockNames = @(Get-VariantBlockName -RepositoryRoot $RepositoryRoot)
    }
}

# --- Scripts op de VM ---

# De tekst van een Run Command met een voorvoegsel van variabelen. Een waarde is een getal of een tekst met alleen letters, cijfers en : \ { } . _ - en spatie (geen aanhalingsteken, dus geen ontsnapping nodig).
function New-VariantScriptText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Variable
    )

    $prefix = [System.Text.StringBuilder]::new()
    foreach ($key in @($Variable.Keys)) {
        if ([string] $key -notmatch '^RiseVariant[A-Za-z0-9]+$') { throw "Ongeldige naam van een variabele voor het script van de variant: $key" }
        $value = $Variable[$key]
        if ($value -is [int]) {
            [void] $prefix.Append("`$$key = $value`n")
        }
        else {
            $text = [string] $value
            if ($text -notmatch '^[A-Za-z0-9:\\{}._ -]*$') { throw "Ongeldige waarde voor $key in het script van de variant." }
            [void] $prefix.Append("`$$key = '$text'`n")
        }
    }
    return ($prefix.ToString() + (Get-RunCommandScriptText -Name $Name))
}

# PowerShell 7 maakt van een ISO-tijd in JSON een DateTime, en [string] daarvan geeft een tekst die ConvertTo-LayersUtc niet leest (de opstarttijd, de laatste uitvoering en het begin van de taak waren daardoor leeg).
# Deze functie geeft een veld van de resultaatregel als tekst, en een tijd in de vorm die het VM-script zelf gebruikt (yyyy-MM-ddTHH:mm:ssZ).
function ConvertTo-VariantFieldText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
    return [string] $Value
}

# De laatste regel '<marker> {json}' uit de uitvoer van een script, als object, of $null.
function ConvertFrom-VariantMarker {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Marker
    )

    $found = $null
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^' + [regex]::Escape($Marker) + ' (\{.*\})\s*$')
        if ($match.Success) {
            try { $found = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $found = $null }
        }
    }
    return $found
}

# Een script van de variant uitvoeren (Run Command, via de bewaker). Geeft Ok (het script antwoordde en zei ok), Reached (de VM antwoordde), Skipped (de bewaker gaf op), Json en Lines (de regels van het script).
function Invoke-VariantScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Variable,

        [Parameter(Mandatory)]
        [string] $Marker,

        [Parameter(Mandatory)]
        [string] $Description,

        [int] $TimeoutSeconds = $script:VariantControlTimeoutSeconds
    )

    $text = New-VariantScriptText -Name $Name -Variable $Variable
    $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
        -ScriptText $text -Description $Description -TimeoutSeconds $TimeoutSeconds
    if (-not $run.Success) {
        return [pscustomobject]@{ Ok = $false; Reached = [bool] $run.Reached; Skipped = [bool] $run.Skipped; Json = $null; Lines = @(); Detail = "de Run Command mislukte: $($run.Detail)" }
    }
    $json = ConvertFrom-VariantMarker -Text $run.StdOut -Marker $Marker
    $lines = @(@([string] $run.StdOut -split "`r?`n") | Where-Object { $_ -and -not $_.StartsWith($Marker, [StringComparison]::Ordinal) -and -not $_.StartsWith('VARIANT-CONTROL begin', [StringComparison]::Ordinal) } | Select-Object -First 70 | ForEach-Object { ConvertTo-DiagnoseLine -Text $_ -MaxLength 260 })
    if ($null -eq $json) {
        return [pscustomobject]@{ Ok = $false; Reached = $true; Skipped = $false; Json = $null; Lines = $lines; Detail = "geen geldige resultaatregel $Marker (uitvoer: $(Get-OutputShape -Text $run.StdOut))" }
    }
    $ok = ((Get-OptionalProperty -InputObject $json -Name 'ok' -Default $false) -eq $true)
    $detail = ''
    if (-not $ok) {
        $reason = [string] (Get-OptionalProperty -InputObject $json -Name 'reason' -Default '')
        $detail = 'het script meldt ok=false'
        if ($reason) { $detail += " (reden: $(Get-SafeName -Value $reason -MaxLength 40))" }
        $extra = [string] (Get-OptionalProperty -InputObject $json -Name 'detail' -Default '')
        if ($extra) { $detail += "; $(Get-ShortText -Text $extra -MaxLength 160)" }
    }
    return [pscustomobject]@{ Ok = $ok; Reached = $true; Skipped = $false; Json = $json; Lines = $lines; Detail = $detail }
}

function Invoke-VariantControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [ValidateSet('state', 'activate', 'task', 'remove', 'window', 'history', 'knob', 'helper')]
        [string] $Part,

        [System.Collections.IDictionary] $Extra = @{},

        [int] $TimeoutSeconds = $script:VariantControlTimeoutSeconds
    )

    $variable = [ordered]@{ RiseVariantPart = $Part; RiseVariantRoot = $script:VariantRoot; RiseVariantTaskName = $script:VariantTaskName; RiseVariantRestartTaskName = $script:VariantRestartTaskName; RiseVariantObserverTaskName = $script:VariantObserverTaskName }
    foreach ($key in @($Extra.Keys)) { $variable[$key] = $Extra[$key] }
    return (Invoke-VariantScript -Session $Session -Name $script:VariantControlScriptName -Variable $variable -Marker 'RISE-VCONTROL' -Description "variant: $Part" -TimeoutSeconds $TimeoutSeconds)
}

# De beleidsbestanden van RISE, de opstarttijd en de taalmodus op de VM (deel state).
function Get-VariantState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [int] $TimeoutSeconds = $script:VariantControlTimeoutSeconds
    )

    $run = Invoke-VariantControl -Session $Session -Part 'state' -TimeoutSeconds $TimeoutSeconds
    $json = $run.Json
    $field = { param([string] $Name) ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name $Name -Default $null) }
    $auditOf = { param([string] $Name) $t = & $field $Name; if ($t -eq 'true') { $true } elseif ($t -eq 'false') { $false } else { $null } }
    $read = ($run.Ok -and $null -ne $json)
    return [pscustomobject]@{
        Ok = $read
        Reached = $run.Reached
        Skipped = $run.Skipped
        Detail = $run.Detail
        Lines = @($run.Lines)
        DenyVersion = $(if ($read) { & $field 'denyVersion' } else { '' })
        DenyActive = $(if ($read) { & $field 'denyActive' } else { '' })
        DenyAudit = $(if ($read) { & $auditOf 'denyAudit' } else { $null })
        AllowVersion = $(if ($read) { & $field 'allowVersion' } else { '' })
        AllowActive = $(if ($read) { & $field 'allowActive' } else { '' })
        AllowAudit = $(if ($read) { & $auditOf 'allowAudit' } else { $null })
        Boot = $(if ($read) { ConvertTo-LayersUtc -Text (& $field 'boot') } else { $null })
        Now = $(if ($read) { ConvertTo-LayersUtc -Text (& $field 'now') } else { $null })
        Language = $(if ($read) { & $field 'lang' } else { '' })
        Policies = $(if ($read) { [int] (Get-OptionalProperty -InputObject $json -Name 'policies' -Default -1) } else { -1 })
    }
}

# --- Bouwen, activeren, weghalen en lezen ---

# De stukken naar de VM en dan de bouwstap. Gooit niet: Ok en Detail zeggen hoe het ging; Json heeft per beleid (deny, allow) de versies, de controlesommen en het tijdstip van de herstelknop.
function Invoke-VariantBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Package,

        [Parameter(Mandatory)]
        [int] $Minutes,

        [string] $Policies = 'deny',

        [int] $RestartSeconds = $script:VariantRestartSeconds,

        [bool] $Observer = $true
    )

    $staging = "$($script:VariantRoot)\chunks"
    for ($index = 0; $index -lt @($Package.Chunks).Count; $index++) {
        $sent = Send-OverlayChunk -Session $Session -Index $index -Data ([string] $Package.Chunks[$index]) -Staging $staging -Label 'variant'
        if (-not $sent.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'chunk'; Detail = "stuk $index van $(@($Package.Chunks).Count): $($sent.Detail)"; Json = $null; Lines = @() }
        }
    }
    $variable = [ordered]@{
        RiseVariantChunks = [int] @($Package.Chunks).Count; RiseVariantLength = [int] $Package.Length; RiseVariantSha256 = [string] $Package.Sha256; RiseVariantPolicies = $Policies; RiseVariantMinutes = $Minutes
        RiseVariantTaskName = $script:VariantTaskName; RiseVariantRestartTaskName = $script:VariantRestartTaskName; RiseVariantObserverTaskName = $script:VariantObserverTaskName
        RiseVariantRestartSeconds = $RestartSeconds; RiseVariantObserve = [int] $(if ($Observer) { 1 } else { 0 })
    }
    $run = Invoke-VariantScript -Session $Session -Name $script:VariantBuildScriptName -Variable $variable -Marker 'RISE-VARIANT' -Description 'variant: de varianten bouwen en de herstelknop plaatsen' -TimeoutSeconds 900
    $reason = ''
    if ($null -ne $run.Json) { $reason = [string] (Get-OptionalProperty -InputObject $run.Json -Name 'reason' -Default '') }
    if (-not $run.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $(if ($reason) { $reason } else { 'run-command' }); Detail = $run.Detail; Json = $run.Json; Lines = @($run.Lines) }
    }
    # Elk beleid dat de bouwstap meldt (de rol zonder auditversie die al gehandhaafd was, ontbreekt) heeft een naam van het beleidsbestand en een controlesom.
    $built = @(Get-VariantBuiltRole -Build ([pscustomobject]@{ Json = $run.Json }))
    if ($built.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = 'result'; Detail = 'de resultaatregel van de bouwstap noemt geen enkel beleid'; Json = $run.Json; Lines = @($run.Lines) }
    }
    foreach ($role in $built) {
        $entry = Get-OptionalProperty -InputObject $run.Json -Name $role -Default $null
        $cip = [string] (Get-OptionalProperty -InputObject $entry -Name 'cip' -Default '')
        if ($cip -notmatch '^\{[0-9A-Fa-f-]{36}\}\.cip$' -or [string] (Get-OptionalProperty -InputObject $entry -Name 'enforcedSha' -Default '') -notmatch '^[0-9a-f]{64}$') {
            return [pscustomobject]@{ Ok = $false; Reason = 'result'; Detail = "de resultaatregel van de bouwstap mist de naam of de controlesom van het beleidsbestand ($role)"; Json = $run.Json; Lines = @($run.Lines) }
        }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Json = $run.Json; Lines = @($run.Lines) }
}

# De rollen (deny, allow) waarvoor de bouwstap een gehandhaafde variant en een herstelvariant maakte, in de volgorde van de activering.
function Get-VariantBuiltRole {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Build
    )

    if ($null -eq $Build) { return @() }
    $json = Get-OptionalProperty -InputObject $Build -Name 'Json' -Default $null
    if ($null -eq $json) { return @() }
    $roles = [System.Collections.Generic.List[string]]::new()
    foreach ($role in @('deny', 'allow')) {
        if ($null -ne (Get-OptionalProperty -InputObject $json -Name $role -Default $null)) { $roles.Add($role) }
    }
    return @($roles)
}

# Een veld van een beleid (deny of allow) uit de resultaatregel van de bouwstap, of de standaardwaarde.
function Get-VariantBuildField {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Build,

        [Parameter(Mandatory)]
        [ValidateSet('deny', 'allow')]
        [string] $Role,

        [Parameter(Mandatory)]
        [string] $Name,

        [object] $Default = ''
    )

    if ($null -eq $Build) { return $Default }
    $json = Get-OptionalProperty -InputObject $Build -Name 'Json' -Default $null
    $entry = Get-OptionalProperty -InputObject $json -Name $Role -Default $null
    return (Get-OptionalProperty -InputObject $entry -Name $Name -Default $Default)
}

# Activeert de gehandhaafde variant van een beleid met CiTool.exe --update-policy (deel activate van het controlescript). Ok is onwaar als het script niet antwoordde of CiTool faalde; Reached zegt of de VM antwoordde:
# een antwoord dat zoek is (Reached onwaar) is onzeker, want de toegestane lijst werkt direct en kan de VM-agent breken voor het antwoord terug is.
function Invoke-VariantActivate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Build,

        [ValidateSet('deny', 'allow')]
        [string] $Role = 'deny'
    )

    $cip = [string] (Get-VariantBuildField -Build $Build -Role $Role -Name 'cip')
    $path = "$($script:VariantRoot)\enforced\$cip"
    return (Invoke-VariantControl -Session $Session -Part 'activate' -Extra ([ordered]@{ RiseVariantCip = $path; RiseVariantCipSha = [string] (Get-VariantBuildField -Build $Build -Role $Role -Name 'enforcedSha') }))
}

function Get-VariantTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-VariantControl -Session $Session -Part 'task'
    $json = $run.Json
    $found = [string] (Get-OptionalProperty -InputObject $json -Name 'found' -Default 'unknown')
    $ran = [string] (Get-OptionalProperty -InputObject $json -Name 'ran' -Default 'unknown')
    $restartFound = [string] (Get-OptionalProperty -InputObject $json -Name 'restartFound' -Default 'unknown')
    $restartRan = [string] (Get-OptionalProperty -InputObject $json -Name 'restartRan' -Default 'unknown')
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Lines = @($run.Lines)
        Found = $(if ($found -eq 'true') { $true } elseif ($found -eq 'false') { $false } else { $null })
        Ran = $(if ($ran -eq 'true') { $true } elseif ($ran -eq 'false') { $false } else { $null })
        LastRunUtc = $(if ($null -ne $json) { ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'last' -Default '')) } else { $null })
        LastResult = [string] (Get-OptionalProperty -InputObject $json -Name 'lastResult' -Default '')
        RestartFound = $(if ($restartFound -eq 'true') { $true } elseif ($restartFound -eq 'false') { $false } else { $null })
        RestartRan = $(if ($restartRan -eq 'true') { $true } elseif ($restartRan -eq 'false') { $false } else { $null })
        RestartLastUtc = $(if ($null -ne $json) { ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'restartLast' -Default '')) } else { $null })
        RestartResult = [string] (Get-OptionalProperty -InputObject $json -Name 'restartResult' -Default '')
    }
}

# De geschiedenis van de herstelknop volgens Taakplanner (deel history van het controlescript; het logboek zet Build-AppControlVariant.ps1 aan): wat Windows zelf vastlegde van de taak: wanneer ze begon, wanneer elke actie
# begon en met welke afsluitcode ze klaar was. Zo is 'afgegaan' en de afsluitcode van CiTool te lezen zonder dat de taak iets schrijft. Enabled is $null als het deel niet antwoordde. Events heeft per gebeurtenis Time, Id,
# Action (alleen de bestandsnaam van het programma), Code (ResultCode) en Error (ErrorCode); CiExits zijn de afsluitcodes van de acties met CiTool, in volgorde, en RebootExit die van de actie die de VM herstart.
function Get-VariantHistory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-VariantControl -Session $Session -Part 'history'
    $json = $run.Json
    $field = { param([string] $Name) ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name $Name -Default $null) }
    $events = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @($run.Lines)) {
        $match = [regex]::Match([string] $line, '^GEBEURTENIS (?<time>\S+) id=(?<id>[0-9]+) actie=(?<action>\S+) code=(?<code>\S+) fout=(?<error>\S+)(?: taak=(?<task>\S+))?$')
        if (-not $match.Success) { continue }
        $events.Add([pscustomobject]@{
                Time = (ConvertTo-LayersUtc -Text $match.Groups['time'].Value)
                Id = [int] $match.Groups['id'].Value
                Action = $match.Groups['action'].Value
                Code = $match.Groups['code'].Value
                Error = $match.Groups['error'].Value
                Task = $(if ($match.Groups['task'].Success) { $match.Groups['task'].Value } else { '-' })
            })
    }
    $read = ($run.Ok -and $null -ne $json)
    $enabledText = $(if ($read) { & $field 'enabled' } else { '' })
    $exits = $(if ($read) { & $field 'ciExits' } else { '' })
    $number = { param([string] $Name) $n = [int] 0; if ($read -and [int]::TryParse((& $field $Name), [ref] $n)) { $n } else { -1 } }
    return [pscustomobject]@{
        Ok = $read
        Reached = $run.Reached
        Detail = $run.Detail
        Lines = @($run.Lines)
        Enabled = $(if ($enabledText -eq 'true') { $true } elseif ($enabledText -eq 'false') { $false } else { $null })
        Events = @($events)
        Count = & $number 'events'
        Started = $(if ($read) { ConvertTo-LayersUtc -Text (& $field 'started') } else { $null })
        ActionsStarted = & $number 'actions'
        ActionsDone = & $number 'done'
        ActionFailures = & $number 'failed'
        CiExits = @($(if ($exits) { @($exits -split ':' | Where-Object { $_ }) } else { @() }))
        RebootExit = $(if ($read) { & $field 'rebootExit' } else { '' })
    }
}

# De afsluitcode van Taakplanner als tekst: 0 is 0, een groot getal (een HRESULT zonder teken) ook als hexadecimaal, een streepje of leeg is niet gemeld.
function Format-VariantResultCode {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Code
    )

    $number = [int64] 0
    if ([string]::IsNullOrEmpty($Code) -or $Code -eq '-' -or -not [int64]::TryParse($Code, [ref] $number)) { return 'niet gemeld' }
    if ($number -gt 65535) { return "$number (0x$($number.ToString('X')))" }
    return [string] $number
}

# De geschiedenis van de herstelknop in een zin voor de samenvatting, voor de variant en voor de proef: of Taakplanner ze vastlegde, wanneer de taak begon en per actie met welke afsluitcode ze klaar was.
function Get-VariantHistoryText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $History
    )

    if ($null -eq $History) { return 'de geschiedenis van Taakplanner is NIET gelezen' }
    if ((Get-OptionalProperty -InputObject $History -Name 'Ok' -Default $false) -ne $true) { return "de geschiedenis van Taakplanner is NIET gelezen ($(Get-OptionalProperty -InputObject $History -Name 'Detail' -Default 'geen antwoord'))" }
    if ((Get-OptionalProperty -InputObject $History -Name 'Enabled' -Default $null) -ne $true) { return 'de geschiedenis van Taakplanner stond NIET aan: Windows legde niet vast wat de acties van de taak deden' }
    if ($History.Count -le 0) { return 'de geschiedenis van Taakplanner staat aan maar heeft geen enkele gebeurtenis van de taak: de taak is niet gestart' }
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("de taak begon om $(if ($History.Started -is [datetime]) { Format-UtcStamp -Time $History.Started } else { 'een niet te lezen tijd' })")
    $done = @($History.Events | Where-Object { $_.Id -eq 201 })
    $started = @($History.Events | Where-Object { $_.Id -eq 200 })
    foreach ($item in $started) {
        $end = @($done | Where-Object { $_.Action -eq $item.Action } | Select-Object -First 1)
        $parts.Add("actie $($item.Action) $(if ($item.Time -is [datetime]) { "om $(Format-UtcStamp -Time $item.Time)" }) $(if ($end.Count -gt 0) { "klaar met afsluitcode $(Format-VariantResultCode -Code $end[0].Code)" } else { 'zonder bericht dat ze klaar was' })")
    }
    $failed = @($History.Events | Where-Object { $_.Id -in 101, 202, 203 })
    foreach ($item in $failed) {
        $parts.Add("MISLUKT: gebeurtenis $($item.Id)$(if ($item.Action -ne '-') { " bij $($item.Action)" }), code $(Format-VariantResultCode -Code $(if ($item.Error -ne '-') { $item.Error } else { $item.Code }))")
    }
    foreach ($item in @($History.Events | Where-Object { $_.Id -eq 329 })) {
        $parts.Add("gebeurtenis 329 (taak gestopt; afgeleid: de tijdslimiet van de taak) voor de taak $(if ($item.Task -eq 'herstel') { 'RISE-Variant-Recovery' } elseif ($item.Task -eq 'herstart') { 'RISE-Variant-Restart' } else { 'onbekend' })$(if ($item.Time -is [datetime]) { " om $(Format-UtcStamp -Time $item.Time)" })")
    }
    return ($parts -join '; ')
}

# Een regel van knob.log (zonder het voorvoegsel KNOB van het controlescript): de tijd, de soort (WAARNEMER begin of einde, of POLL) en bij POLL of CiTool.exe draaide (aantal processen), per beleid van RISE de versie,
# of de auditoptie erin staat (a) of niet (g) en of het geladen is, en hoe lang CiTool --list-policies erover deed. Geeft $null voor een regel die geen regel van de waarnemer is. Pure functie.
function ConvertFrom-VariantKnobLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Line
    )

    $match = [regex]::Match([string] $Line, '^(?<time>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z) (?<kind>WAARNEMER|POLL)(?: (?<rest>.*))?$')
    if (-not $match.Success) { return $null }
    $rest = $match.Groups['rest'].Value
    $kind = $match.Groups['kind'].Value
    $number = { param([string] $Pattern) $m = [regex]::Match($rest, $Pattern); if ($m.Success) { [int] $m.Groups[1].Value } else { -1 } }
    $policy = {
        param([string] $Role)
        $m = [regex]::Match($rest, '(?:^| )' + $Role + '=(?<version>[0-9.]+)/(?<audit>[ag])/(?<loaded>True|False)')
        if ($m.Success) { [pscustomobject]@{ Version = $m.Groups['version'].Value; Audit = ($m.Groups['audit'].Value -eq 'a'); Loaded = ($m.Groups['loaded'].Value -eq 'True') } } else { $null }
    }
    return [pscustomobject]@{
        Time = (ConvertTo-LayersUtc -Text $match.Groups['time'].Value)
        Kind = $kind
        Text = $rest
        CiTool = $(if ($kind -eq 'POLL') { & $number 'citool=([0-9]+)' } else { -1 })
        Deny = $(if ($kind -eq 'POLL') { & $policy 'deny' } else { $null })
        Allow = $(if ($kind -eq 'POLL') { & $policy 'allow' } else { $null })
        Seconds = $(if ($kind -eq 'POLL') { & $number 'lijst-duur=([0-9]+)s' } else { -1 })
        Listed = ($kind -eq 'POLL' -and $rest -notmatch 'lijst=(NIET-gelezen|fout)')
    }
}

# knob.log lezen (deel knob van het controlescript): wat de waarnemer RISE-Variant-Observer vanaf 30 seconden voor het tijdstip van de knop elke 10 seconden schreef. Alleen lezen. Gooit niet: Ok zegt of het deel antwoordde,
# Exists of het bestand er is ($null als dat niet te zeggen is), Lines de regels van het bestand (zonder voorvoegsel), Polls de regels van de waarnemer als gegevens en Notes wat het script zelf meldde.
function Get-VariantKnobLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-VariantControl -Session $Session -Part 'knob'
    $json = $run.Json
    $existsText = $(if ($null -ne $json) { [string] (Get-OptionalProperty -InputObject $json -Name 'exists' -Default 'unknown') } else { 'unknown' })
    $knobLines = @(@($run.Lines) | Where-Object { ([string] $_).StartsWith('KNOB ', [StringComparison]::Ordinal) } | ForEach-Object { ([string] $_).Substring(5) })
    $entries = @($knobLines | ForEach-Object { ConvertFrom-VariantKnobLine -Line $_ } | Where-Object { $null -ne $_ })
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Exists = $(if ($existsText -eq 'true') { $true } elseif ($existsText -eq 'false') { $false } else { $null })
        Lines = @($knobLines)
        Entries = @($entries)
        Polls = @($entries | Where-Object { $_.Kind -eq 'POLL' })
        Notes = @($knobLines | Where-Object { $null -eq (ConvertFrom-VariantKnobLine -Line $_) })
    }
}

# Wat knob.log zegt over de knop, voor een beleid (Role: deny of allow) met zijn herstelversie, naast het tijdstip van de knop op de klok van de VM (FireVm, uit de resultaatregel van de bouwstap; mag $null zijn).
# CiTool: Returned is $true als CiTool.exe te zien was en daarna weg was, $false als ze bij de laatste lezing nog draaide (de herstart wachtte er dus niet op, of ze hing), $null als ze niet te zien was (korter dan de
# 10 seconden van de peiling, of de waarnemer draaide niet). RecoveryUtc is de eerste lezing waarop de herstelversie actief was. Alleen wat gemeten is, staat erin. Pure functie.
function Get-VariantKnobFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Knob,

        [ValidateSet('deny', 'allow')]
        [string] $Role = 'deny',

        [AllowNull()]
        [string] $RecoveryVersion = '',

        [AllowNull()]
        [object] $FireVm = $null
    )

    $none = [pscustomobject]@{ Read = $false; Polls = 0; Begin = $null; End = $null; FirstPollUtc = $null; LastPollUtc = $null; CiToolFirstUtc = $null; CiToolGoneUtc = $null; CiToolLastSeenUtc = $null; CiToolReturned = $null; BaselineVersion = ''; RecoveryUtc = $null; RecoveryOffset = $null; CiToolOffset = $null; LongestListSeconds = -1; ListFailures = 0 }
    if ($null -eq $Knob -or (Get-OptionalProperty -InputObject $Knob -Name 'Ok' -Default $false) -ne $true -or (Get-OptionalProperty -InputObject $Knob -Name 'Exists' -Default $null) -ne $true) { return $none }
    $entries = @(Get-OptionalProperty -InputObject $Knob -Name 'Entries' -Default @())
    $polls = @($entries | Where-Object { $_.Kind -eq 'POLL' })
    $begin = @($entries | Where-Object { $_.Kind -eq 'WAARNEMER' -and $_.Text -like 'begin*' } | Select-Object -First 1)
    $end = @($entries | Where-Object { $_.Kind -eq 'WAARNEMER' -and $_.Text -like 'einde*' } | Select-Object -Last 1)
    $field = $(if ($Role -eq 'allow') { 'Allow' } else { 'Deny' })
    $seen = @($polls | Where-Object { $_.CiTool -ge 1 })
    $firstSeen = $(if ($seen.Count -gt 0) { $seen[0] } else { $null })
    $lastSeen = $(if ($seen.Count -gt 0) { $seen[$seen.Count - 1] } else { $null })
    $gone = $null
    if ($null -ne $firstSeen) {
        $after = @($polls | Where-Object { $_.Time -gt $lastSeen.Time -and $_.CiTool -eq 0 } | Select-Object -First 1)
        if ($after.Count -gt 0) { $gone = $after[0] }
    }
    $returned = $null
    if ($null -ne $firstSeen) { $returned = ($null -ne $gone) }
    $withVersion = @($polls | Where-Object { $null -ne $_.$field })
    $baseline = $(if ($withVersion.Count -gt 0) { [string] $withVersion[0].$field.Version } else { '' })
    $recovery = $null
    if ($RecoveryVersion) { $recovery = @($withVersion | Where-Object { $_.$field.Version -eq $RecoveryVersion } | Select-Object -First 1) }
    $recoveryPoll = $(if ($null -ne $recovery -and @($recovery).Count -gt 0) { @($recovery)[0] } else { $null })
    $offset = { param($Poll) if ($null -ne $Poll -and $FireVm -is [datetime] -and $Poll.Time -is [datetime]) { [int] [math]::Round(($Poll.Time - $FireVm).TotalSeconds) } else { $null } }
    return [pscustomobject]@{
        Read = $true
        Polls = $polls.Count
        Begin = $(if ($begin.Count -gt 0) { $begin[0].Time } else { $null })
        End = $(if ($end.Count -gt 0) { $end[0].Time } else { $null })
        FirstPollUtc = $(if ($polls.Count -gt 0) { $polls[0].Time } else { $null })
        LastPollUtc = $(if ($polls.Count -gt 0) { $polls[$polls.Count - 1].Time } else { $null })
        CiToolFirstUtc = $(if ($null -ne $firstSeen) { $firstSeen.Time } else { $null })
        CiToolLastSeenUtc = $(if ($null -ne $lastSeen) { $lastSeen.Time } else { $null })
        CiToolGoneUtc = $(if ($null -ne $gone) { $gone.Time } else { $null })
        CiToolReturned = $returned
        BaselineVersion = $baseline
        RecoveryUtc = $(if ($null -ne $recoveryPoll) { $recoveryPoll.Time } else { $null })
        RecoveryOffset = (& $offset $recoveryPoll)
        CiToolOffset = (& $offset $firstSeen)
        LongestListSeconds = $(if ($polls.Count -gt 0) { [int] (@($polls | ForEach-Object { $_.Seconds }) | Measure-Object -Maximum).Maximum } else { -1 })
        ListFailures = @($polls | Where-Object { -not $_.Listed }).Count
    }
}

# De feiten uit knob.log in zinnen voor de samenvatting (een zin per feit). Wat niet gemeten is, staat als NIET gemeten.
function Get-VariantKnobText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Knob,

        [AllowNull()]
        [object] $Facts,

        [AllowNull()]
        [object] $FireVm = $null
    )

    if ($null -eq $Knob) { return @('knob.log is NIET gelezen') }
    if ((Get-OptionalProperty -InputObject $Knob -Name 'Ok' -Default $false) -ne $true) { return @("knob.log is NIET gelezen ($(Get-OptionalProperty -InputObject $Knob -Name 'Detail' -Default 'geen antwoord'))") }
    if ((Get-OptionalProperty -InputObject $Knob -Name 'Exists' -Default $null) -ne $true) { return @('knob.log bestaat niet: de waarnemer RISE-Variant-Observer heeft niets geschreven (zij draaide niet, of zij is geblokkeerd): wat CiTool deed en wanneer de herstelversie actief werd, is NIET gemeten') }
    $stamp = { param($Time) if ($Time -is [datetime]) { Format-LayersTime -Time $Time } else { 'niet gezien' } }
    $relative = { param($Time) if ($Time -is [datetime] -and $FireVm -is [datetime]) { $s = [int] [math]::Round(($Time - $FireVm).TotalSeconds); " ($(if ($s -ge 0) { '+' })$s s ten opzichte van het tijdstip van de knop)" } else { '' } }
    $sentences = [System.Collections.Generic.List[string]]::new()
    $sentences.Add("de waarnemer schreef $($Facts.Polls) peilingen (eerste $(& $stamp $Facts.FirstPollUtc), laatste $(& $stamp $Facts.LastPollUtc)$(if ($null -eq $Facts.End) { '; ze schreef geen einde: de herstart brak haar af, of CiTool --list-policies keerde niet terug' } else { "; einde $(& $stamp $Facts.End)" }))")
    if ($null -ne $Facts.CiToolFirstUtc) {
        $sentences.Add("CiTool.exe draaide bij de eerste peiling waarop ze te zien was, om $(& $stamp $Facts.CiToolFirstUtc)$(& $relative $Facts.CiToolFirstUtc)")
        if ($Facts.CiToolReturned -eq $true) { $sentences.Add("CiTool.exe was weg bij de peiling van $(& $stamp $Facts.CiToolGoneUtc)$(& $relative $Facts.CiToolGoneUtc): ze keerde zelf terug (de laatste peiling waarop ze nog draaide: $(& $stamp $Facts.CiToolLastSeenUtc))") }
        else { $sentences.Add("CiTool.exe draaide nog bij de laatste peiling waarop ze te zien was ($(& $stamp $Facts.CiToolLastSeenUtc)$(& $relative $Facts.CiToolLastSeenUtc)) en was daarna niet meer te zien: ze keerde NIET terug voor de waarnemer ophield") }
    }
    else {
        $sentences.Add('CiTool.exe was bij geen enkele peiling te zien (ze deed er korter over dan de 10 seconden van de peiling, of ze liep niet): of CiTool terugkeerde, is hieruit NIET te zeggen')
    }
    if ($Facts.BaselineVersion) { $sentences.Add("de eerste versie die CiTool --list-policies meldde: $($Facts.BaselineVersion)") }
    if ($null -ne $Facts.RecoveryUtc) { $sentences.Add("de herstelversie werd voor het eerst gezien om $(& $stamp $Facts.RecoveryUtc)$(& $relative $Facts.RecoveryUtc)") }
    else { $sentences.Add('de herstelversie is bij geen enkele peiling gezien: wanneer ze actief werd, is NIET gemeten') }
    if ($Facts.ListFailures -gt 0) { $sentences.Add("CiTool --list-policies gaf $($Facts.ListFailures) van de $($Facts.Polls) keer geen lijst; de langste aanroep duurde $($Facts.LongestListSeconds) s") }
    elseif ($Facts.LongestListSeconds -ge 5) { $sentences.Add("de langste aanroep van CiTool --list-policies duurde $($Facts.LongestListSeconds) s") }
    return @($sentences)
}

# De regels van knob.log in een codeblok voor de samenvatting (zonder tabel, zodat een regel niet wordt afgekapt), met een kopregel. Leeg als er niets te tonen is.
function Get-VariantKnobBlockLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Knob
    )

    if ($null -eq $Knob -or (Get-OptionalProperty -InputObject $Knob -Name 'Exists' -Default $null) -ne $true) { return @() }
    $rows = @(Get-OptionalProperty -InputObject $Knob -Name 'Lines' -Default @())
    if ($rows.Count -eq 0) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('De regels van knob.log (geschreven door de waarnemer RISE-Variant-Observer, de laatste 45 regels; POLL citool=<aantal processen CiTool.exe> deny=/allow=<versie>/<a: audit, g: gehandhaafd>/<geladen> lijst-duur=<seconden van CiTool --list-policies>):')
    $lines.Add('')
    foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($rows))) { $lines.Add($line) }
    $lines.Add('')
    return @($lines)
}

function Remove-VariantTask {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $run = Invoke-VariantControl -Session $Session -Part 'remove'
    $json = $run.Json
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Lines = @($run.Lines)
        Existed = ([string] (Get-OptionalProperty -InputObject $json -Name 'existed' -Default '') -eq 'true')
        Removed = ([string] (Get-OptionalProperty -InputObject $json -Name 'removed' -Default '') -eq 'true')
    }
}

# Wat de gehandhaafde variant blokkeerde (3077) sinds een tijdstip (Utc, de klok van de runner; de pipeline zet er een marge van een minuut af).
function Read-VariantWindow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [datetime] $Since,

        [AllowEmptyCollection()]
        [string[]] $BlockNames = @()
    )

    $stamp = $Since.ToUniversalTime().AddMinutes(-1).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $run = Invoke-VariantControl -Session $Session -Part 'window' -Extra ([ordered]@{ RiseVariantSince = $stamp })
    $json = $run.Json
    $blocks = [System.Collections.Generic.List[object]]::new()
    $publishers = [System.Collections.Generic.List[object]]::new()
    $folders = [System.Collections.Generic.List[object]]::new()
    foreach ($line in @($run.Lines)) {
        $match = [regex]::Match($line, '^BLOK (?<count>[0-9]+)x (?<leaf>[^|]+?) \| pad (?<path>[^|]*?) \| proces (?<process>[^|]*?) \| uitgever (?<publisher>[^|]*?) \| niveau (?<level>[^|]*?) \| beleid (?<policy>.*)$')
        if ($match.Success) {
            $leaf = $match.Groups['leaf'].Value.Trim()
            $policy = $match.Groups['policy'].Value.Trim()
            $blocks.Add([pscustomobject]@{
                    Count = [int] $match.Groups['count'].Value
                    Leaf = $leaf
                    Path = $match.Groups['path'].Value.Trim()
                    Process = $match.Groups['process'].Value.Trim()
                    Publisher = $match.Groups['publisher'].Value.Trim()
                    Level = $match.Groups['level'].Value.Trim()
                    Policy = $policy
                    Role = $(if ($policy -match 'Deny') { 'deny' } elseif ($policy -match 'Allow') { 'allow' } else { '' })
                    InBlockList = (@($BlockNames) -contains $leaf.ToLowerInvariant())
                })
            continue
        }
        $match = [regex]::Match($line, '^(?<kind>UITGEVER|MAP) (?<name>.+?) \| (?<files>[0-9]+) bestanden, (?<blocks>[0-9]+)x \| bijv\. (?<examples>.*)$')
        if ($match.Success) {
            $row = [pscustomobject]@{
                Name = $match.Groups['name'].Value.Trim()
                Files = [int] $match.Groups['files'].Value
                Blocks = [int] $match.Groups['blocks'].Value
                Examples = $match.Groups['examples'].Value.Trim()
            }
            if ($match.Groups['kind'].Value -eq 'UITGEVER') { $publishers.Add($row) } else { $folders.Add($row) }
        }
    }
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Since = $Since
        Blocks = [int] (Get-OptionalProperty -InputObject $json -Name 'blocks' -Default 0)
        DenyBlocks = [int] (Get-OptionalProperty -InputObject $json -Name 'denyBlocks' -Default 0)
        AllowBlocks = [int] (Get-OptionalProperty -InputObject $json -Name 'allowBlocks' -Default 0)
        Distinct = [int] (Get-OptionalProperty -InputObject $json -Name 'distinct' -Default 0)
        Read = [int] (Get-OptionalProperty -InputObject $json -Name 'read' -Default 0)
        PublisherCount = [int] (Get-OptionalProperty -InputObject $json -Name 'publishers' -Default 0)
        FolderCount = [int] (Get-OptionalProperty -InputObject $json -Name 'folders' -Default 0)
        Capped = ([string] (Get-OptionalProperty -InputObject $json -Name 'capped' -Default '') -eq 'true')
        First = ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'first' -Default '')
        Last = ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'last' -Default '')
        Items = @($blocks)
        Publishers = @($publishers)
        Folders = @($folders)
    }
}

# --- De start: bouwen, de herstelknop, activeren, herstarten en de agent terug ---

# Wacht tot de VM-agent na de herstart weer antwoordt, of tot het venster van de herstelknop plus de herstart voorbij is. Eerst een korte pauze (Azure moet de herstart zien), dan elke 30 seconden de instance view
# (goedkoop) en bij Ready de staat van de VM (Run Command). Een staat met dezelfde opstarttijd als voor de activering is van voor de herstart en telt niet. Geeft Back, State (de laatste staat), Seconds en Reason: leeg
# als de agent terug is, grace (het venster is voorbij en de agent antwoordde niet), no-restart (het venster is voorbij en de VM antwoordde wel, maar Windows is niet opnieuw opgestart: er kwam geen herstart) of tijd.
function Wait-VariantAgentBack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $State
    )

    $clock = $Session.Clock
    $started = & $clock
    & $Session.Sleep $script:VariantAfterRestartSeconds
    $last = $null
    $polls = 0
    $bootRead = $false
    $answeredNoRestart = $false
    while ($true) {
        $polls++
        $answeredNoRestart = $false
        $status = Get-AzVmAgentStatusText -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
        # Een agent die na de herstart nog niet antwoordt: lees een keer wat Azure zonder agent zegt (de instance view, de seriele log en of er een screenshot is), zodat ook zonder post-mortem te zien is of de VM opstartte.
        if (-not $bootRead -and $status -ne 'Ready' -and ((& $clock) - $started).TotalSeconds -ge $script:VariantBootEvidenceSeconds) {
            $bootRead = $true
            [void] (Read-VmBootEvidence -ResourceGroup ([string] $Session.ResourceGroup) -VmName ([string] $Session.VmName) -Reason "de VM-agent antwoordt $([int] ($script:VariantBootEvidenceSeconds / 60)) minuten nadat de pipeline begon te wachten nog niet (status: $status)" -Force -Clock $clock)
        }
        if ($status -eq 'Ready') {
            $read = Get-VariantState -Session $Session
            $last = $read
            if ($read.Ok) {
                $fresh = ($null -eq $State.BootBeforeUtc) -or ($null -eq $read.Boot) -or ($read.Boot -gt $State.BootBeforeUtc)
                if ($fresh) {
                    return [pscustomobject]@{ Back = $true; State = $read; Seconds = [int] ((& $clock) - $started).TotalSeconds; Polls = $polls; Reason = '' }
                }
                # De VM antwoordt, maar Windows is niet opnieuw opgestart: er kwam geen herstart.
                $answeredNoRestart = $true
            }
        }
        $now = & $clock
        if ($now.AddSeconds($script:VariantAgentPollSeconds) -ge $State.GraceUntilUtc) {
            return [pscustomobject]@{ Back = $false; State = $last; Seconds = [int] ($now - $started).TotalSeconds; Polls = $polls; Reason = $(if ($answeredNoRestart) { 'no-restart' } else { 'grace' }) }
        }
        $remaining = Get-RunRemainingMinutes -Clock $clock
        if ($null -ne $remaining -and $remaining -lt 3) {
            return [pscustomobject]@{ Back = $false; State = $last; Seconds = [int] ($now - $started).TotalSeconds; Polls = $polls; Reason = 'tijd' }
        }
        & $Session.Sleep $script:VariantAgentPollSeconds
    }
}

# De staat van een beleid (deny of allow) uit een staat van de VM: versie, of het geladen is en of de auditoptie erin staat.
function Get-VariantRoleReading {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [ValidateSet('deny', 'allow')]
        [string] $Role
    )

    $prefix = $(if ($Role -eq 'deny') { 'Deny' } else { 'Allow' })
    return [pscustomobject]@{
        Version = [string] (Get-OptionalProperty -InputObject $Read -Name "${prefix}Version" -Default '')
        Active = [string] (Get-OptionalProperty -InputObject $Read -Name "${prefix}Active" -Default '')
        Audit = (Get-OptionalProperty -InputObject $Read -Name "${prefix}Audit" -Default $null)
    }
}

# Wat de staat na de herstart zegt over een beleid van de variant: enforced (de gehandhaafde versie is geladen en staat niet in audit), fired (de herstelversie is geladen: de herstelknop ging af),
# loaded-not-enforced (de gehandhaafde versie is er maar niet actief of in audit), unchanged (nog de versie van het image) of unknown.
function Get-VariantRoleClassification {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [object] $Build,

        [Parameter(Mandatory)]
        [ValidateSet('deny', 'allow')]
        [string] $Role
    )

    if ($null -eq $Read -or -not $Read.Ok) { return 'unknown' }
    $reading = Get-VariantRoleReading -Read $Read -Role $Role
    if ([string]::IsNullOrEmpty($reading.Version)) { return 'unknown' }
    if ($reading.Version -eq [string] (Get-VariantBuildField -Build $Build -Role $Role -Name 'recoveryVersion')) { return 'fired' }
    if ($reading.Version -eq [string] (Get-VariantBuildField -Build $Build -Role $Role -Name 'enforcedVersion')) {
        if ($reading.Audit -eq $false -and $reading.Active -eq 'True') { return 'enforced' }
        return 'loaded-not-enforced'
    }
    return 'unchanged'
}

# Wat de staat na de herstart zegt over de variant als geheel: enforced (elk gevraagd beleid is gehandhaafd), fired (een beleid heeft weer de herstelversie: de herstelknop ging af), loaded-not-enforced (een beleid is
# geladen maar niet gehandhaafd, of maar een deel is gehandhaafd), unchanged (nog de versies van het image) of unknown (een beleid is niet te lezen).
function Get-VariantClassification {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [object] $Build
    )

    $roles = @(Get-VariantBuiltRole -Build $Build)
    if ($roles.Count -eq 0) { return 'unknown' }
    $each = @($roles | ForEach-Object { Get-VariantRoleClassification -Read $Read -Build $Build -Role $_ })
    if ($each -contains 'unknown') { return 'unknown' }
    if ($each -contains 'fired') { return 'fired' }
    if (@($each | Where-Object { $_ -ne 'enforced' }).Count -eq 0) { return 'enforced' }
    if (@($each | Where-Object { $_ -ne 'unchanged' }).Count -eq 0) { return 'unchanged' }
    return 'loaded-not-enforced'
}

# De staat van elk beleid van de variant in een zin, voor de meldingen: 'verbodsbasis versie 1.0.0.1, geladen True, audit False; toegestane lijst ...'.
function Get-VariantReadingText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [object] $Build
    )

    $names = @{ deny = 'verbodsbasis'; allow = 'toegestane lijst' }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($role in @(Get-VariantBuiltRole -Build $Build)) {
        $reading = Get-VariantRoleReading -Read $Read -Role $role
        $parts.Add("$($names[$role]) versie $(if ($reading.Version) { $reading.Version } else { 'onbekend' }), geladen $(if ($reading.Active) { $reading.Active } else { 'onbekend' }), audit $(if ($null -ne $reading.Audit) { $reading.Audit } else { 'onbekend' }) ($(Get-VariantRoleClassification -Read $Read -Build $Build -Role $role))")
    }
    return ($parts -join '; ')
}

# De staat van de beleidsregels van de variant in woorden voor de melding bij het herstel: 'fired' noemt per beleid dat weer de herstelversie heeft ('de verbodsbasis heeft weer de herstelversie 1.0.0.2 (auditkopie)'),
# 'variant' noemt per beleid dat nog de versie van de variant heeft. Een beleid dat niet te lezen is, staat erbij.
function Get-VariantStateEvidence {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [object] $Build,

        [Parameter(Mandatory)]
        [ValidateSet('fired', 'variant')]
        [string] $Kind
    )

    $names = @{ deny = 'de verbodsbasis'; allow = 'de toegestane lijst' }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($role in @(Get-VariantBuiltRole -Build $Build)) {
        $class = Get-VariantRoleClassification -Read $Read -Build $Build -Role $role
        if ($Kind -eq 'fired' -and $class -eq 'fired') {
            $parts.Add("$($names[$role]) heeft weer de herstelversie $(Get-VariantBuildField -Build $Build -Role $role -Name 'recoveryVersion') (auditkopie)")
        }
        elseif ($Kind -eq 'variant' -and $class -in 'enforced', 'loaded-not-enforced') {
            $parts.Add("$($names[$role]) heeft nog de versie van de variant ($(Get-VariantBuildField -Build $Build -Role $role -Name 'enforcedVersion'))")
        }
    }
    return ($parts -join ' en ')
}

# De tekst voor de melding bij een herstelknop die afging: de belangrijkste blokkades uit het venster, en bij veel bestanden (een gehandhaafde toegestane lijst) ook per uitgever.
function Get-VariantBlockedText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Window,

        [int] $Maximum = 6
    )

    if ($null -eq $Window -or -not $Window.Ok) { return 'het venster van de gebeurtenissen is niet gelezen' }
    $items = @($Window.Items)
    if ($items.Count -eq 0) { return "geen enkele gebeurtenis 3077 in het venster ($($Window.Read) gebeurtenissen gelezen)" }
    $shown = @($items | Select-Object -First $Maximum | ForEach-Object { "$($_.Leaf) ($($_.Count)x$(if ($_.Publisher -and $_.Publisher -ne '-') { ", uitgever $($_.Publisher)" } else { ', uitgever niet gemeld' }))" })
    $text = "$($shown -join '; ')$(if ($items.Count -gt $shown.Count) { "; nog $($items.Count - $shown.Count) bestanden" } else { '' })"
    $publishers = @(Get-OptionalProperty -InputObject $Window -Name 'Publishers' -Default @())
    if ($publishers.Count -gt 0) {
        $text += "; per uitgever: $((@($publishers | Select-Object -First 4 | ForEach-Object { "$($_.Name) ($($_.Files) bestanden)" })) -join ', ')"
    }
    return $text
}

# De post-mortem als de herstelknop afging: de gebeurtenissen van het gehandhaafde venster en de staat van de taak. De VM antwoordt weer (de knop herstelde het beleid en herstartte).
function Invoke-VariantPostMortem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $State
    )

    $State.PostMortem = $true
    if ($null -eq $State.ActivatedUtc) { return }
    $State.Window = Read-VariantWindow -Session $Session -Since $State.ActivatedUtc -BlockNames @($State.BlockNames)
    $State.Task = Get-VariantTask -Session $Session
    # Wat Windows zelf vastlegde van de acties van de herstelknop (CiTool en shutdown): of de knop afging en met welke afsluitcodes.
    $State.History = Get-VariantHistory -Session $Session
    # Wat de waarnemer zag (knob.log): of CiTool terugkeerde en wanneer de herstelversie actief werd.
    $State.Knob = Get-VariantKnobLog -Session $Session
}

# Leest of de herstelknop afging (de taak en de versies van de beleidsregels) en zet Fired en FiredEvidence. Leest ook de staat van de VM.
function Update-VariantFired {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $State
    )

    $task = Get-VariantTask -Session $Session
    $read = Get-VariantState -Session $Session
    $State.Task = $task
    if ($read.Ok) { $State.After = $read }
    $classified = Get-VariantClassification -Read $(if ($read.Ok) { $read } else { $null }) -Build $State.Build
    $evidence = [System.Collections.Generic.List[string]]::new()
    $fired = $null
    if ($classified -eq 'fired') {
        $fired = $true
        $evidence.Add((Get-VariantStateEvidence -Read $(if ($read.Ok) { $read } else { $null }) -Build $State.Build -Kind 'fired'))
    }
    elseif ($classified -in 'enforced', 'loaded-not-enforced') {
        $fired = $false
        $evidence.Add((Get-VariantStateEvidence -Read $(if ($read.Ok) { $read } else { $null }) -Build $State.Build -Kind 'variant'))
    }
    if ($task.Ok -and $task.Ran -eq $true) {
        $fired = $true
        $evidence.Add("de taak ging af (laatste uitvoering $(if ($task.LastRunUtc -is [datetime]) { Format-LayersTime -Time $task.LastRunUtc } else { 'op een niet te lezen tijd' }), uitkomst $($task.LastResult))")
    }
    elseif ($task.Ok -and $task.Ran -eq $false) {
        if ($null -eq $fired) { $fired = $false }
        $evidence.Add('de taak is niet afgegaan')
    }
    $State.Fired = $fired
    $State.FiredEvidence = ($evidence -join '; ')
    return $classified
}

# Het venster waarin de herstelknop de VM niet meer mag herstarten midden in de test is voorbij: de bewaker hoeft niet meer te wachten.
function Stop-VariantGuard {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Guard
    )

    if ($null -ne $Guard) { Clear-VmGuardVariant -Guard $Guard }
}

# De launcher-helper van het image (RiseLaunchHelper.exe): een hulp-exe die bij de bouw van het IMAGE is gecompileerd (de stap launchhelper van de bouw: image/build/vm/Build-LaunchHelperStep.ps1 roept
# C:\RISE\bin\Build-LaunchHelper.ps1 van de payload aan, dat de exe met csc.exe maakt; de stap policy zet hem op hash op de lijst). De launcher van de aanvalstest en de kanarie kiezen hun route zelf (Test-RiseLauncherAvailable, auto:
# Add-Type, en lukt dat niet en bestaat de exe en slaagt zijn zelftest, dan de exe). De test-VM IS dat image, dus de pipeline bouwt niets: ze LEEST of C:\RISE\bin\RiseLaunchHelper.exe er is (deel helper van het controlescript,
# voor de variant: de VM draait dan nog in FullLanguage) en meldt de grootte en de SHA-256. Een ontbrekende helper is een melding en geen reden om te stoppen: Add-Type werkte in run 52303837102 onder de gehandhaafde lijst in een
# FullLanguage-script van het image (de launcher van acceptance.ps1: 43 starten, 24 geblokkeerd met 1260), dus de exe is geen bewezen voorwaarde voor de lijst; of de exe zelf onder een gehandhaafde lijst draait, is NIET gemeten.
# $script:VariantLaunchHelperHook vervangt de lezing (een scriptblock { param($Session, $State, $Settings) } dat { Ran; Ok; Detail } teruggeeft; voor de toetsen: alleen een haak kan de variant hier laten stoppen, uitkomst
# launcher-helper-mislukt).
$script:VariantLaunchHelperHook = $null
$script:VariantLaunchHelperFile = 'C:\RISE\bin\RiseLaunchHelper.exe'

function Invoke-VariantLaunchHelper {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $State,

        [Parameter(Mandatory)]
        [object] $Settings
    )

    if ($null -ne $script:VariantLaunchHelperHook) {
        $result = & $script:VariantLaunchHelperHook $Session $State $Settings
        $ok = ((Get-OptionalProperty -InputObject $result -Name 'Ok' -Default $false) -eq $true)
        $ran = ((Get-OptionalProperty -InputObject $result -Name 'Ran' -Default $false) -eq $true)
        return [pscustomobject]@{ Ran = $ran; Ok = $ok; Present = $(if ($ran) { $ok } else { $null }); Detail = [string] (Get-OptionalProperty -InputObject $result -Name 'Detail' -Default '') }
    }
    $run = Invoke-VariantControl -Session $Session -Part 'helper'
    $json = $run.Json
    $exists = $(if ($run.Ok -and $null -ne $json) { [string] (Get-OptionalProperty -InputObject $json -Name 'exists' -Default 'unknown') } else { 'unknown' })
    if ($exists -ceq 'true') {
        $size = ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'size' -Default '')
        $sha = ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'sha256' -Default '')
        return [pscustomobject]@{ Ran = $true; Ok = $true; Present = $true; Detail = "RiseLaunchHelper.exe staat in het image: $($script:VariantLaunchHelperFile), $size bytes$(if ($sha) { ", SHA-256 $sha" } else { ', SHA-256 niet te berekenen' })" }
    }
    if ($exists -ceq 'false') {
        return [pscustomobject]@{ Ran = $true; Ok = $true; Present = $false; Detail = "RiseLaunchHelper.exe staat niet in dit image ($($script:VariantLaunchHelperFile)): de stap launchhelper van de bouw heeft hem niet gemaakt (een versie van voor die stap); de launcher gebruikt dan Add-Type" }
    }
    return [pscustomobject]@{ Ran = $false; Ok = $true; Present = $null; Detail = "niet gelezen: de Run Command voor de launcher-helper gaf geen antwoord ($($run.Detail))" }
}

# Draait de tekst van een Run Command na de variant in Constrained Language Mode? Alleen als de variant gehandhaafd is en de taalmodus die de pipeline na de herstart mat, niet FullLanguage is. Zonder variant: onwaar.
function Test-VariantConstrainedWindow {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return $false }
    if ((Get-OptionalProperty -InputObject $State -Name 'Enforced' -Default $false) -ne $true) { return $false }
    $after = Get-OptionalProperty -InputObject $State -Name 'After' -Default $null
    $language = [string] (Get-OptionalProperty -InputObject $after -Name 'Language' -Default '')
    return [bool] ($language -and $language -cne 'FullLanguage')
}

# De start van de variant, tussen het bewijs en de aanvalstest: bouwen, de herstelknop plaatsen, activeren, herstarten, wachten op de agent, de staat controleren en in het gehandhaafde venster de probe en de
# kanarie draaien. Gooit alleen als de VM na het venster van de herstelknop niet meer te lezen is (dan kan de rest van de test niet draaien); al het andere staat in State (Outcome, Notes, ...). Wat er
# daarna in de cyclus draait (aanvalstest, lagen, eindstand) draait in het gehandhaafde venster, en Complete-AppControlVariant sluit af.
function Invoke-AppControlVariantStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Guard,

        [Parameter(Mandatory)]
        [object] $State,

        [Parameter(Mandatory)]
        [object] $Context,

        [Parameter(Mandatory)]
        [object] $Settings
    )

    Assert-ExperimentTarget -Session $Session
    $clock = $Session.Clock
    $started = & $clock
    $notes = $State.Notes
    try {
        $State.Phase = 'tijd'
        $remaining = Get-RunRemainingMinutes -Clock $clock
        $needed = $State.RecoveryMinutes + $script:VariantWorkMinutes
        if ($null -ne $remaining -and $remaining -lt $needed) {
            $State.Outcome = 'overgeslagen-tijd'
            $notes.Add("de run heeft nog $([int] [math]::Floor([math]::Max([double] 0, [double] $remaining))) minuten en de variant heeft er minstens $needed nodig (het venster van de herstelknop van $($State.RecoveryMinutes) minuten en ongeveer $($script:VariantWorkMinutes) minuten voor bouwen, herstarten en de tests)")
            return
        }
        $State.Phase = 'launcher-helper'
        $helper = Invoke-VariantLaunchHelper -Session $Session -State $State -Settings $Settings
        $State.LaunchHelper = $helper
        if (-not $helper.Ok) {
            $State.Outcome = 'launcher-helper-mislukt'
            $notes.Add("de launcher-helper kon niet worden gebouwd: $($helper.Detail); er is niets geactiveerd")
            return
        }
        if ($helper.Present -ne $true) { $notes.Add("de launcher-helper: $($helper.Detail)") }
        $State.Phase = 'pakket'
        try {
            $package = New-AppControlVariantPackage -RepositoryRoot ([string] $Context.RepositoryRoot) -Policies $State.Policies
        }
        catch {
            $State.Outcome = 'pakket-mislukt'
            $notes.Add("het pakket met de bronnen kon niet worden gemaakt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)")
            return
        }
        $State.Package = [pscustomobject]@{ Files = @($package.Files); Bytes = $package.TotalBytes; Chunks = @($package.Chunks).Count; Length = $package.Length }
        $State.BlockNames = @($package.BlockNames)

        $State.Phase = 'bouwen'
        $build = Invoke-VariantBuild -Session $Session -Package $package -Minutes $State.RecoveryMinutes -Policies $State.Policies
        $State.Build = $build
        if (-not $build.Ok) {
            $State.Outcome = 'bouwen-mislukt'
            $notes.Add("de varianten zijn niet gebouwd en er is niets geactiveerd: $($build.Detail)")
            return
        }
        $roles = @(Get-VariantBuiltRole -Build $build)
        $skippedByBuild = [string] (Get-OptionalProperty -InputObject $build.Json -Name 'skipped' -Default '')
        if ($skippedByBuild) { $notes.Add("de bouwstap sloeg een beleid over dat op de VM al gehandhaafd was ($skippedByBuild)") }
        $builtUtc = & $clock
        Add-VariantTime -State $State -Name 'gebouwd, herstelknop geplaatst' -Utc $builtUtc
        $nowVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $build.Json -Name 'nowUtc' -Default ''))
        $fireVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $build.Json -Name 'fireUtc' -Default ''))
        $State.RecoveryUtc = $(if ($null -ne $nowVm -and $null -ne $fireVm) { $builtUtc.AddSeconds(($fireVm - $nowVm).TotalSeconds) } else { $builtUtc.AddMinutes($State.RecoveryMinutes) })
        $State.GraceUntilUtc = $State.RecoveryUtc.AddMinutes($script:VariantRestartMarginMinutes)
        # Vanaf hier is de herstelknop er: de bewaker wacht op de VM tot het venster plus de herstart voorbij is, in plaats van na 10 minuten op te geven.
        if ($null -ne $Guard) {
            Set-VmGuardVariant -Guard $Guard -RecoveryUtc $State.RecoveryUtc -MarginMinutes $script:VariantRestartMarginMinutes
            $State.FailuresBefore = [int] $Guard.Reach.TotalFailures
        }

        $State.Phase = 'voor'
        $before = Get-VariantState -Session $Session
        $State.Before = $before
        $unreadable = @($roles | Where-Object { [string]::IsNullOrEmpty((Get-VariantRoleReading -Read $before -Role $_).Version) })
        if (-not $before.Ok -or $unreadable.Count -gt 0) {
            $State.Outcome = 'staat-onleesbaar'
            $notes.Add("de staat van de VM voor de activering is niet te lezen$(if ($before.Detail) { ": $($before.Detail)" } elseif ($unreadable.Count -gt 0) { " (CiTool gaf geen beleid van RISE voor: $($unreadable -join ', '))" } else { '' }); er is niets geactiveerd en de herstelknop wordt weggehaald")
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.BootBeforeUtc = $before.Boot

        # Eerst de verbodsbasis (werkt pas na de herstart), dan de toegestane lijst (optie 16: werkt direct, dus de VM-agent kan sneuvelen voor het antwoord terug is). Een antwoord dat zoek is (de VM
        # antwoordt niet) is onzeker, geen mislukking: de herstelknop staat er, dus de pipeline herstart en leest daarna wat er echt staat. Een antwoord met een fout van CiTool is wel een mislukking.
        $State.Phase = 'activeren'
        $names = @{ deny = 'verbodsbasis'; allow = 'toegestane lijst' }
        $uncertain = [System.Collections.Generic.List[string]]::new()
        foreach ($role in $roles) {
            $activation = Invoke-VariantActivate -Session $Session -Build $build -Role $role
            $State.Activation = $activation
            $State.Activations.Add([pscustomobject]@{ Role = $role; Ok = $activation.Ok; Reached = $activation.Reached; Detail = $activation.Detail; Lines = @($activation.Lines) })
            if ($activation.Ok) { continue }
            if (-not $activation.Reached) {
                $uncertain.Add($role)
                $notes.Add("het antwoord van de activering van de $($names[$role]) is niet binnengekomen ($($activation.Detail)): of CiTool het beleid zette is onzeker; de pipeline herstart en leest daarna wat er staat, met de herstelknop als vangnet")
                continue
            }
            $State.Outcome = 'activeren-mislukt'
            $notes.Add("CiTool activeerde de gehandhaafde variant niet ($($names[$role])): $($activation.Detail)$(if (@($activation.Lines).Count -gt 0) { '; ' + (@($activation.Lines) | Select-Object -First 3) -join ' | ' })")
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.ActivatedUtc = & $clock
        Add-VariantTime -State $State -Name 'geactiveerd (CiTool --update-policy)' -Utc $State.ActivatedUtc
        Write-SafeLine "De gehandhaafde variant ($(@($roles | ForEach-Object { $names[$_] }) -join ' en ')) is op de test-VM geactiveerd$(if ($uncertain.Count -gt 0) { ' (het antwoord van een stap is onzeker)' } else { '' }); de herstelknop gaat af om $(Format-UtcStamp -Time $State.RecoveryUtc) (venster tot $(Format-UtcStamp -Time $State.GraceUntilUtc))."

        $State.Phase = 'herstart'
        $restart = Restart-AzTestVm -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
        if (-not $restart.Success) {
            & $Session.Sleep 30
            $restart = Restart-AzTestVm -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
        }
        if (-not $restart.Success) {
            $State.Outcome = 'herstart-mislukt'
            $notes.Add("de herstart van de test-VM is mislukt: $($restart.SafeError); de gehandhaafde variant is geactiveerd maar niet geladen, en de herstelknop wordt weggehaald")
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.RestartedUtc = & $clock
        Add-VariantTime -State $State -Name 'herstart van de VM' -Utc $State.RestartedUtc
        if ($null -ne $Guard) { Set-VmGuardMark -Guard $Guard -Name 'variant-herstart' }

        $State.Phase = 'agent-terug'
        $wait = Wait-VariantAgentBack -Session $Session -State $State
        if (-not $wait.Back) {
            $State.Outcome = 'agent-dood-niet-hersteld'
            $State.AgentLost = $true
            $State.After = $wait.State
            $notes.Add("de VM-agent kwam na de herstart niet terug binnen het venster van de herstelknop plus de herstart (tot $(Format-UtcStamp -Time $State.GraceUntilUtc); $(Format-Minute -Seconds $wait.Seconds) minuten gewacht)")
            throw "De gehandhaafde ronde brak de VM-agent en de VM was na het venster van de herstelknop (tot $(Format-UtcStamp -Time $State.GraceUntilUtc)) niet meer te lezen. De post-mortem is niet te lezen zonder agent; de VM wordt verwijderd."
        }
        $State.AgentBackUtc = & $clock
        $State.BootAfterUtc = $wait.State.Boot
        Add-VariantTime -State $State -Name 'VM-agent weer bereikbaar' -Utc $State.AgentBackUtc
        $State.After = $wait.State
        $State.AgentLost = ($wait.Seconds -gt $script:VariantMaxLostSeconds)

        $classified = Get-VariantClassification -Read $wait.State -Build $build
        $State.Phase = 'staat'
        if ($classified -eq 'fired') {
            $State.Fired = $true
            $State.Outcome = 'herstelknop-afgegaan'
            $State.AgentLost = $true
            $State.FiredEvidence = (Get-VariantStateEvidence -Read $wait.State -Build $build -Kind 'fired')
            Invoke-VariantPostMortem -Session $Session -State $State
            $notes.Add($(if ($null -ne $State.Window) { "de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: $(Get-VariantBlockedText -Window $State.Window)" } else { 'de gehandhaafde ronde brak de VM-agent' }))
            Stop-VariantGuard -Guard $Guard
            return
        }
        if ($classified -ne 'enforced') {
            $State.Outcome = $(if ($classified -eq 'loaded-not-enforced') { 'niet-gehandhaafd' } elseif ($classified -eq 'unchanged') { 'niet-geladen' } else { 'staat-onleesbaar' })
            $notes.Add("na de herstart zijn de beleidsregels niet (allemaal) gehandhaafd ($classified): $(Get-VariantReadingText -Read $wait.State -Build $build); de tests hieronder draaien niet in een gehandhaafde ronde")
            Invoke-VariantPostMortem -Session $Session -State $State
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.Enforced = $true
        $State.Outcome = 'gehandhaafd'
        Write-SafeLine "De gehandhaafde variant is na de herstart gehandhaafd ($(Get-VariantReadingText -Read $wait.State -Build $build)); taalmodus van Run Command: $($wait.State.Language)."

        # De probe in het gehandhaafde venster. In de modus audit is elke toestand zonder first-boot-incomplete, reboot-pending en probe-error een eindtoestand.
        $State.Phase = 'probe'
        $probe = Wait-ProbeResult -Session $Session -TimeoutMinutes ([int] $Settings.FirstBootTimeoutMinutes)
        $State.Probe = $probe
        Add-VariantTime -State $State -Name 'probe in het gehandhaafde venster' -Utc (& $clock)
        if ($probe.AgentUnreachable) {
            if (-not (Update-VariantAfterLoss -Session $Session -State $State -Guard $Guard)) {
                $State.Outcome = 'agent-dood-niet-hersteld'
                $State.AgentLost = $true
                throw (Get-AgentUnreachableFailure)
            }
            return
        }
        # Antwoordde de VM tussendoor niet en kwam ze terug na de herstelknop? Dan is de opstarttijd veranderd: de rest van de test draait niet meer in de gehandhaafde ronde.
        $check = Get-VariantState -Session $Session
        if ($check.Ok -and $check.Boot -is [datetime] -and $State.BootAfterUtc -is [datetime] -and $check.Boot -gt $State.BootAfterUtc) {
            [void] (Update-VariantAfterLoss -Session $Session -State $State -Guard $Guard)
            if ($State.Outcome -eq 'gehandhaafd') {
                $State.Outcome = 'opnieuw-opgestart'
                $State.Notes.Add('de VM is tijdens de probe opnieuw opgestart (andere opstarttijd) zonder dat de herstelknop als afgegaan is vastgesteld; de rest van de test draait niet meer vast in de gehandhaafde ronde')
            }
            Stop-VariantGuard -Guard $Guard
            return
        }
        # De kanarie in het gehandhaafde venster: best effort. Ze heeft FullLanguage nodig; draait Run Command in Constrained Language Mode, dan meldt ze dat.
        $State.Phase = 'kanarie'
        $State.Canary = Invoke-EarlyCanaryStep -Session $Session -When 'in het gehandhaafde venster, direct na de herstart van de variant en de probe'
        Add-VariantTime -State $State -Name 'kanarie in het gehandhaafde venster' -Utc (& $clock)
        $State.Phase = 'klaar'
    }
    finally {
        $State.Seconds = [int] ((& $clock) - $started).TotalSeconds
    }
}

# De VM antwoordde in het gehandhaafde venster niet meer (de bewaker wachtte tot het einde van het venster en gaf op, of de agent kwam terug na het herstel): lees wat er te lezen is. Geeft $true als de staat nu
# te lezen is en de post-mortem is gedaan.
function Update-VariantAfterLoss {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $State,

        [AllowNull()]
        [object] $Guard
    )

    if ($null -ne $Guard -and (Test-VmGuardGaveUp)) { return $false }
    $classified = Update-VariantFired -Session $Session -State $State
    if ($classified -eq 'fired' -or $State.Fired -eq $true) {
        $State.Outcome = 'herstelknop-afgegaan'
        $State.AgentLost = $true
        Invoke-VariantPostMortem -Session $Session -State $State
        $State.Notes.Add($(if ($null -ne $State.Window) { "de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: $(Get-VariantBlockedText -Window $State.Window)" } else { 'de gehandhaafde ronde brak de VM-agent' }))
        Stop-VariantGuard -Guard $Guard
        return $true
    }
    return $false
}

# Het einde, na de eindstand: is de herstelknop afgegaan, dan de post-mortem; anders de 3077-lijst van het gehandhaafde venster lezen en de knop weghalen. Gooit nooit een fout.
function Complete-AppControlVariant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [object] $Guard,

        [Parameter(Mandatory)]
        [object] $State
    )

    try {
        if ($State.Outcome -ne 'gehandhaafd') {
            Stop-VariantGuard -Guard $Guard
            return
        }
        if ($null -ne $Guard -and (Test-VmGuardGaveUp)) {
            $State.Notes.Add('de VM is aan het einde niet meer te lezen: de 3077-lijst is niet gelezen en de herstelknop is niet weggehaald (de VM wordt verwijderd)')
            Stop-VariantGuard -Guard $Guard
            return
        }
        $classified = Update-VariantFired -Session $Session -State $State
        if ($State.Fired -eq $true) {
            $State.Outcome = 'herstelknop-afgegaan'
            $State.AgentLost = $true
            Invoke-VariantPostMortem -Session $Session -State $State
            $State.Notes.Add("de herstelknop ging af tijdens de tests ($(Get-VariantPolicyNames -State $State) $(if ([string] (Get-OptionalProperty -InputObject $State -Name 'Policies' -Default 'deny') -eq 'both') { 'staan' } else { 'staat' }) weer in audit): dit werd geblokkeerd: $(Get-VariantBlockedText -Window $State.Window)")
        }
        else {
            $State.Window = Read-VariantWindow -Session $Session -Since $State.ActivatedUtc -BlockNames @($State.BlockNames)
            $State.Removal = Remove-VariantTask -Session $Session
            if ($null -ne $Guard) { $State.FailuresDuring = [int] $Guard.Reach.TotalFailures - [int] $State.FailuresBefore }
        }
    }
    catch {
        $State.Notes.Add("het einde van de variant brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)")
    }
    finally {
        Stop-VariantGuard -Guard $Guard
    }
}

# --- De samenvatting ---

# De beleidsregels van deze variant in woorden: 'de verbodsbasis', 'de toegestane lijst' of 'de verbodsbasis en de toegestane lijst'. Plural is waar bij beide.
function Get-VariantPolicyNames {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    $policies = [string] (Get-OptionalProperty -InputObject $State -Name 'Policies' -Default 'deny')
    switch ($policies) {
        'allow' { return 'de toegestane lijst' }
        'both' { return 'de verbodsbasis en de toegestane lijst' }
        default { return 'de verbodsbasis' }
    }
}

function Get-AppControlVariantOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return 'niet gedraaid' }
    $notes = @($State.Notes)
    $detail = $(if ($notes.Count -gt 0) { " ($($notes -join '; '))" } else { '' })
    $names = Get-VariantPolicyNames -State $State
    $plural = ([string] (Get-OptionalProperty -InputObject $State -Name 'Policies' -Default 'deny') -eq 'both')
    switch ([string] $State.Outcome) {
        'gehandhaafd' { return "$names $(if ($plural) { 'waren' } else { 'was' }) na de herstart gehandhaafd en de agent bleef bereikbaar" + $(if ($State.Fired -eq $false) { '; de herstelknop is niet afgegaan' } else { '' }) + $detail }
        'herstelknop-afgegaan' { return "de gehandhaafde ronde brak de VM-agent, de herstelknop ging af en zette $names terug in audit$detail" }
        'agent-dood-niet-hersteld' { return "de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet binnen het venster$detail" }
        'niet-gehandhaafd' { return "de variant is geladen maar $names $(if ($plural) { 'zijn niet allebei' } else { 'is niet' }) gehandhaafd$detail" }
        'niet-geladen' { return "de variant is niet geladen na de herstart (nog de versie van het image)$detail" }
        'overgeslagen-tijd' { return "overgeslagen: te weinig tijd$detail" }
        'pakket-mislukt' { return "overgeslagen: het pakket met de bronnen kon niet worden gemaakt$detail" }
        'launcher-helper-mislukt' { return "niet geactiveerd: de launcher-helper kon niet worden gebouwd$detail" }
        'bouwen-mislukt' { return "niet geactiveerd: de bouwstap op de VM mislukte$detail" }
        'staat-onleesbaar' { return "niet geactiveerd of niet te beoordelen: de staat van de VM is niet te lezen$detail" }
        'activeren-mislukt' { return "niet geactiveerd: CiTool weigerde de variant$detail" }
        'herstart-mislukt' { return "niet geladen: de herstart mislukte$detail" }
        'niet-gestart' { return "niet gestart$detail" }
        default { return "$($State.Outcome)$detail" }
    }
}

# Een korte zin voor de regel van de test-VM.
function Get-AppControlVariantStatusText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    return (Get-AppControlVariantOutcomeText -State $State)
}

# De reden waarom de test van deze VM nooit als geslaagd telt.
function Get-AppControlVariantProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return '' }
    return "postBuild.appControlVariant staat aan, dus de test telt niet mee: $(Get-VariantBanner -Policies ([string] (Get-OptionalProperty -InputObject $State -Name 'Policies' -Default 'deny'))). Uitkomst van de variant: $(Get-AppControlVariantOutcomeText -State $State)."
}

# Een waarschuwing als de variant niet gehandhaafd werd: de aanvalstest draaide dan in de auditstand van het image of na het herstel.
function Get-AppControlVariantWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return @() }
    $outcome = [string] $State.Outcome
    if ($outcome -eq 'gehandhaafd') { return @() }
    return @("De gehandhaafde variant is niet (blijvend) gehandhaafd ($(Get-AppControlVariantOutcomeText -State $State)). De aanvalstest en de lagen hieronder draaiden daarom NIET in een gehandhaafde ronde van $(Get-VariantPolicyNames -State $State): ze zijn de auditstand van het image (of de stand na het herstel).")
}

function Get-VariantTimeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Utc
    )

    if ($Utc -is [datetime]) { return (Format-UtcStamp -Time $Utc) }
    return 'niet bereikt'
}

# De sectie 'Gehandhaafde variant (experiment)' van een test-VM. Alleen als de variant draaide (of is geprobeerd). Elke waarde is gemeten of heeft NIET gemeten erbij.
function Get-AppControlVariantSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $state = Get-OptionalProperty -InputObject $Result -Name 'Variant' -Default $null
    if ($null -eq $state) { return @() }
    $policies = [string] (Get-OptionalProperty -InputObject $state -Name 'Policies' -Default 'deny')
    $names = Get-VariantPolicyNames -State $state
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery))")
    $lines.Add('')
    $lines.Add("- $(Get-VariantBanner -Policies $policies).")
    $lines.Add("- Variant: verbodsbasis $($state.DenyBase), toegestane lijst $($state.AllowList) in de configuratie; vervangen op deze test-VM: $names (de auditversie van het image wordt vervangen door een gehandhaafde versie met dezelfde beleids-ID; wat niet genoemd is, blijft zoals het image het heeft). Herstelknop: $($state.RecoveryMinutes) minuten.")
    $helper = Get-OptionalProperty -InputObject $state -Name 'LaunchHelper' -Default $null
    if ($null -ne $helper) {
        $present = Get-OptionalProperty -InputObject $helper -Name 'Present' -Default $null
        $helperText = $(if ($present -eq $true) { 'aanwezig in het image' } elseif ($present -eq $false) { 'ONTBREEKT in het image' } else { 'niet gelezen' })
        $lines.Add("- Launcher-helper (RiseLaunchHelper.exe: de stap launchhelper van de bouw van het image compileert hem met csc.exe en het beleid zet hem op hash op de lijst; de launcher kiest zelf zijn route: Add-Type, en alleen als dat niet lukt de exe; de pipeline bouwt hem niet op de test-VM maar LEEST voor de variant of hij er is): $helperText$(if ($helper.Detail) { " ($($helper.Detail))" } else { '' }). Een ontbrekende helper is een melding en geen reden om te stoppen: Add-Type werkte in run 52303837102 onder de gehandhaafde lijst in een FullLanguage-script van het image (acceptance.ps1, versie 2026.12.9: 31 geblokkeerd, 5 toegestaan, 2 afwezig, 0 afwijkend). NIET gemeten: of de exe zelf onder een gehandhaafde lijst draait. De kanarie van de pipeline heeft FullLanguage nodig en meldt in een Run Command in Constrained Language Mode launcher-unavailable; een gehandhaafde bouw leest daarom de kanarie van het image (state\enforcement.json).")
    }
    $lines.Add("- Uitkomst: $(Get-AppControlVariantOutcomeText -State $state).")
    $build = $state.Build
    if ($null -ne $build -and $build.Ok) {
        $json = $build.Json
        $lines.Add("- Beleid per beleidsregel (alleen wat de bouwstap op de VM maakte, met dezelfde beleids-ID als de auditversie van het image; de bronnen gingen in $($state.Package.Chunks) stukken naar de VM, elk bestand en het geheel gecontroleerd op SHA-256, $($state.Package.Bytes) bytes). Gemaakt met de generatoren van de repository (New-RiseAppControlDenyPolicy en New-RiseAppControlAllowPolicy), niet met Build-Policy.ps1: dat bouwt het hele beleid van het image, de variant alleen deze beleidsregels:")
        $lines.Add('')
        $lines.Add('| Beleid | Actief in het image (versie) | Gehandhaafde variant | Herstelvariant (auditkopie) | Regels | Platformonderdelen met status niet vastgesteld (niet in de lijst) |')
        $lines.Add('|---|---|---|---|---|---|')
        foreach ($role in @(Get-VariantBuiltRole -Build $build)) {
            $entry = Get-OptionalProperty -InputObject $json -Name $role -Default $null
            $roleName = $(if ($role -eq 'deny') { 'verbodsbasis' } else { 'toegestane lijst' })
            $pathRulesText = $(if ($null -ne (Get-OptionalProperty -InputObject $entry -Name 'pathRules' -Default $null)) { ", waarvan $(Get-OptionalProperty -InputObject $entry -Name 'pathRules' -Default 0) pad-regels" } else { '' })
            $rulesText = $(if ($role -eq 'deny') { "$(Get-OptionalProperty -InputObject $entry -Name 'rules' -Default 0) verbodsregels uit block-list.json" } else { "$(Get-OptionalProperty -InputObject $entry -Name 'rules' -Default 0) regels (hash van de RISE-bestanden op de VM, de ondertekenaars en de pad-regels die platform-signers.json vaststelt$pathRulesText)" })
            $unresolved = [string] (Get-OptionalProperty -InputObject $entry -Name 'unresolved' -Default '')
            $lines.Add("| $roleName | $(Get-OptionalProperty -InputObject $entry -Name 'activeVersion' -Default '?') (audit) | $(Get-OptionalProperty -InputObject $entry -Name 'enforcedVersion' -Default '?') | $(Get-OptionalProperty -InputObject $entry -Name 'recoveryVersion' -Default '?') | $(ConvertTo-RoundCell $rulesText 90) | $(if ($role -eq 'deny') { 'n.v.t.' } elseif ($unresolved) { ConvertTo-RoundCell $unresolved 120 } else { 'geen (alle ondertekenaars bekend)' }) |")
        }
        $lines.Add('')
        $skippedByBuild = [string] (Get-OptionalProperty -InputObject $json -Name 'skipped' -Default '')
        if ($skippedByBuild) { $lines.Add("- De bouwstap sloeg over: $skippedByBuild (stond op de VM al gehandhaafd).") }
        if (@(Get-VariantBuiltRole -Build $build) -contains 'allow') {
            $lines.Add('- De toegestane lijst van de variant bevat de platformonderdelen die platform-signers.json vaststelt (sinds #131: pad-regels voor de ongetekende onderdelen van de Azure-agent en de Entra-extensie, ondertekenaars voor de Run Command-handler, en geen regel voor wat Windows zelf toestaat), maar NIET de onderdelen met status niet vastgesteld (zie de kolom hierboven; leeg als er geen zijn). Dat is bedoeld: de proef laat zien wat een gehandhaafde lijst blokkeert, zodat platform-signers.json daarmee kan worden gevuld. Een pad-regel is alleen veilig als alleen beheerders er kunnen schrijven; dat meet de ACL-meting van de auditronde (zie de sectie Schrijfrechten op de platformpaden).')
        }
        $firedText = $(if ($state.Fired -eq $true) { 'JA' } elseif ($state.Fired -eq $false) { 'nee' } else { 'niet te zeggen' })
        $lines.Add("- Herstelknop (taak als SYSTEM met CiTool --update-policy per beleid en shutdown /r): gepland om $(Get-VariantTimeText -Utc $state.RecoveryUtc) (venster van de pipeline tot $(Get-VariantTimeText -Utc $state.GraceUntilUtc)); afgegaan: $firedText$(if ($state.FiredEvidence) { " ($($state.FiredEvidence))" } else { '' }); $(if ($null -ne $state.Removal -and $state.Removal.Removed) { 'weggehaald na de tests' } elseif ($state.Fired -eq $true) { 'een eenmalige taak die is afgegaan' } else { 'niet weggehaald (zie hierboven)' }).")
        if ($null -ne $state.History) {
            $lines.Add("- Geschiedenis van de herstelknop volgens Taakplanner (Microsoft-Windows-TaskScheduler/Operational, door de bouwstap aangezet): $(Get-VariantHistoryText -History $state.History).")
        }
        $knob = Get-OptionalProperty -InputObject $state -Name 'Knob' -Default $null
        if ($null -ne $knob) {
            $fireVm = ConvertTo-LayersUtc -Text (ConvertTo-VariantFieldText -Value (Get-OptionalProperty -InputObject $json -Name 'fireUtc' -Default ''))
            $knobRoles = @(Get-VariantBuiltRole -Build $build)
            $knobFacts = Get-VariantKnobFacts -Knob $knob -Role $knobRoles[0] -RecoveryVersion ([string] (Get-VariantBuildField -Build $build -Role $knobRoles[0] -Name 'recoveryVersion')) -FireVm $fireVm
            $lines.Add("- De waarnemer van de herstelknop (knob.log; het tijdstip van de knop op de klok van de VM: $(Format-LayersTime -Time $fireVm), de herstart is gepland $($script:VariantRestartSeconds) seconden later): $((Get-VariantKnobText -Knob $knob -Facts $knobFacts -FireVm $fireVm) -join '; ').")
            foreach ($knobRole in @($knobRoles | Select-Object -Skip 1)) {
                $more = Get-VariantKnobFacts -Knob $knob -Role $knobRole -RecoveryVersion ([string] (Get-VariantBuildField -Build $build -Role $knobRole -Name 'recoveryVersion')) -FireVm $fireVm
                $lines.Add("- De herstelversie van $(if ($knobRole -eq 'deny') { 'de verbodsbasis' } else { 'de toegestane lijst' }) ($(Get-VariantBuildField -Build $build -Role $knobRole -Name 'recoveryVersion')): $(if ($null -ne $more.RecoveryUtc) { "voor het eerst gezien om $(Format-LayersTime -Time $more.RecoveryUtc)" } else { 'bij geen enkele peiling gezien (NIET gemeten wanneer ze actief werd)' }).")
            }
        }
    }
    elseif ($null -ne $build) {
        $lines.Add("- Bouwstap op de VM: mislukt ($($build.Reason)): $($build.Detail)")
    }
    $activations = @(Get-OptionalProperty -InputObject $state -Name 'Activations' -Default @())
    if ($activations.Count -gt 0) {
        $roleNames = @{ deny = 'verbodsbasis'; allow = 'toegestane lijst' }
        $lines.Add("- Activering met CiTool --update-policy (in deze volgorde): $((@($activations | ForEach-Object { "$($roleNames[[string] $_.Role]): $(if ($_.Ok) { 'gelukt' } elseif (-not $_.Reached) { 'het antwoord kwam niet binnen (onzeker)' } else { 'mislukt' })" })) -join '; ').")
    }
    $times = @($state.Times | ForEach-Object { "$($_.Name) $(Get-VariantTimeText -Utc $_.Utc)" })
    if ($times.Count -gt 0) { $lines.Add("- Tijden (klok van de runner): $($times -join '; ').") }
    if ($null -ne $state.ActivatedUtc -and $null -ne $state.AgentBackUtc -and $null -ne $state.RestartedUtc) {
        $lines.Add("- De VM-agent was $(Format-Minute -Seconds (($state.AgentBackUtc - $state.RestartedUtc).TotalSeconds)) minuten na de herstart weer bereikbaar (opstarttijd van Windows voor de activering $(Get-VariantTimeText -Utc $state.BootBeforeUtc), daarna $(Get-VariantTimeText -Utc $state.BootAfterUtc)).")
    }
    $after = $state.After
    if ($null -ne $after -and (Get-OptionalProperty -InputObject $after -Name 'Ok' -Default $false) -eq $true) {
        $lines.Add("- Staat na de herstart (CiTool): verbodsbasis versie $($after.DenyVersion), geladen $($after.DenyActive), auditoptie $($after.DenyAudit); toegestane lijst versie $($after.AllowVersion), geladen $($after.AllowActive), auditoptie $($after.AllowAudit). Taalmodus van de Run Command op de VM: $($after.Language)$(if ($after.Language -and $after.Language -ne 'FullLanguage') { ' (de kanarie en de aanvalstest hebben FullLanguage nodig en kunnen dan niet draaien)' } else { '' }).")
    }
    if ($null -ne $state.Probe) {
        $probe = $state.Probe
        $reasons = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $probe -Name 'Probe' -Default $null) -Name 'reasons' -Default @())
        $expected = switch ($policies) {
            'allow' { 'in een gehandhaafde toegestane lijst hoort appcontrol-allow-not-enforced weg te zijn en blijft appcontrol-deny-not-enforced (de verbodsbasis staat in audit of was al gehandhaafd door het image)' }
            'both' { 'bij beide gehandhaafd horen appcontrol-deny-not-enforced en appcontrol-allow-not-enforced weg te zijn' }
            default { 'in een gehandhaafde verbodsbasis hoort appcontrol-deny-not-enforced weg te zijn en blijft appcontrol-allow-not-enforced (de toegestane lijst staat in audit)' }
        }
        $lines.Add("- Probe in het gehandhaafde venster: $($probe.Kind); redenen: $(if ($reasons.Count -gt 0) { $reasons -join ', ' } else { 'geen' }); $expected.")
    }
    if ($null -ne $state.Canary) {
        $canary = Get-OptionalProperty -InputObject $state.Canary -Name 'Canary' -Default $null
        $lines.Add("- Kanarie in het gehandhaafde venster: $(Get-CanaryStatusText -Canary $canary).")
    }
    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance' -Default $null
    if ($null -ne $acceptance) {
        $counts = @{ blocked = 0; allowed = 0; absent = 0; error = 0 }
        foreach ($property in $acceptance.results.PSObject.Properties) { if ($counts.ContainsKey([string] $property.Value)) { $counts[[string] $property.Value]++ } }
        $roundText = switch ($policies) {
            'allow' { 'De toegestane lijst was gehandhaafd; de verbodsbasis stond in audit (of was al gehandhaafd door het image). Wat niet op de lijst staat, hoort geblokkeerd te zijn; een poging die toch is toegestaan, is een bevinding (zie de tabel in de sectie Welke laag deed wat).' }
            'both' { 'Beide beleidsregels waren gehandhaafd: elke poging hoort geblokkeerd of afwezig te zijn, behalve wat de lijst voor het platform en voor RISE toestaat; een poging die toch is toegestaan, is een bevinding (zie de tabel in de sectie Welke laag deed wat).' }
            default { 'De verbodsbasis was gehandhaafd; de toegestane lijst stond in audit, dus een poging die alleen de toegestane lijst blokkeert hoort nog toegestaan te zijn (zie de tabel in de sectie Welke laag deed wat).' }
        }
        $lines.Add("- Aanvalstest (late ronde van deze VM, na de start van de variant): voorbereiding $($acceptance.setup); geblokkeerd $($counts.blocked), toegestaan $($counts.allowed), afwezig $($counts.absent), niet te beoordelen $($counts.error). $(if ($state.Outcome -eq 'gehandhaafd') { $roundText } else { 'De variant was niet (meer) gehandhaafd: dit is niet de gehandhaafde ronde.' })")
    }
    $window = $state.Window
    if ($null -ne $window -and $window.Ok) {
        $lines.Add('')
        $lines.Add("Wat de gehandhaafde variant blokkeerde (gebeurtenissen 3077 van Code Integrity vanaf het activeren, $(Get-VariantTimeText -Utc $window.Since), met een marge van een minuut: $($window.Blocks) blokkades van $($window.Distinct) bestanden, waarvan door de verbodsbasis $($window.DenyBlocks) en door de toegestane lijst $($window.AllowBlocks); $($window.Read) gebeurtenissen gelezen$(if ($window.Capped) { ', afgekapt op de nieuwste' } else { '' })):")
        $lines.Add('')
        if (@($window.Items).Count -eq 0) {
            $lines.Add("- Geen enkele blokkade in het venster: $names blokkeerde niets (wat de aanvalstest probeerde, ging dus niet via 3077).")
        }
        else {
            if (@($window.Publishers).Count -gt 0) {
                $lines.Add('Per uitgever (gebeurtenissen 3089, de uitgever van het geblokkeerde bestand; de kandidaten voor platform-signers.json):')
                $lines.Add('')
                $lines.Add('| Uitgever | Bestanden | Blokkades | Voorbeelden |')
                $lines.Add('|---|---|---|---|')
                foreach ($row in @($window.Publishers)) {
                    $lines.Add("| $(ConvertTo-RoundCell $row.Name 60) | $($row.Files) | $($row.Blocks) | $(ConvertTo-RoundCell $row.Examples 90) |")
                }
                if ($window.PublisherCount -gt @($window.Publishers).Count) { $lines.Add("| (nog $($window.PublisherCount - @($window.Publishers).Count) uitgevers niet getoond: de uitvoer van Run Command is begrensd) | | | |") }
                $lines.Add('')
            }
            if (@($window.Folders).Count -gt 0) {
                $lines.Add('Per map (de eerste twee niveaus):')
                $lines.Add('')
                $lines.Add('| Map | Bestanden | Blokkades | Voorbeelden |')
                $lines.Add('|---|---|---|---|')
                foreach ($row in @($window.Folders)) {
                    $lines.Add("| $(ConvertTo-RoundCell $row.Name 70) | $($row.Files) | $($row.Blocks) | $(ConvertTo-RoundCell $row.Examples 90) |")
                }
                if ($window.FolderCount -gt @($window.Folders).Count) { $lines.Add("| (nog $($window.FolderCount - @($window.Folders).Count) mappen niet getoond) | | | |") }
                $lines.Add('')
            }
            $lines.Add('| Bestand | Aantal | In de verbodslijst | Uitgever (3089) | Niveau | Proces | Pad | Beleid |')
            $lines.Add('|---|---|---|---|---|---|---|---|')
            foreach ($item in @($window.Items)) {
                $inList = $(if ($item.Role -eq 'allow') { 'n.v.t. (toegestane lijst)' } elseif ($item.InBlockList) { 'ja (verwacht)' } else { '**nee (onverwacht)**' })
                $lines.Add("| $(ConvertTo-RoundCell $item.Leaf 40) | $($item.Count) | $inList | $(ConvertTo-RoundCell $item.Publisher 50) | $(ConvertTo-RoundCell $item.Level 20) | $(ConvertTo-RoundCell $item.Process 30) | $(ConvertTo-RoundCell $item.Path 90) | $(ConvertTo-RoundCell $item.Policy 30) |")
            }
            if ($window.Distinct -gt @($window.Items).Count) { $lines.Add("- Nog $($window.Distinct - @($window.Items).Count) geblokkeerde bestanden staan niet in deze tabel: de uitvoer van Run Command is begrensd; de tabellen per uitgever en per map hierboven tellen wel alles.") }
            $unexpected = @($window.Items | Where-Object { $_.Role -ne 'allow' -and -not $_.InBlockList })
            $lines.Add('')
            $lines.Add("- Wat een student of het systeem nodig heeft maar niet mag, is aan de eigenaar: $(if ($unexpected.Count -gt 0) { "$($unexpected.Count) door de verbodsbasis geblokkeerde bestanden staan NIET in block-list.json en zijn dus onverwacht ($((@($unexpected | Select-Object -First 8 | ForEach-Object { $_.Leaf })) -join ', ')); een deny-only beleid hoort alleen de namen uit de lijst te blokkeren" } elseif ($policies -eq 'allow') { 'bij de toegestane lijst blokkeert alles wat niet is toegestaan; welke blokkades het platform of de student nodig heeft, volgt uit de tabellen hierboven' } else { 'alle door de verbodsbasis geblokkeerde bestanden staan in block-list.json (verwacht)' }). Of een student of het platform een van deze programma's nodig heeft, is NIET vastgesteld.")
        }
    }
    elseif ($null -ne $window) {
        $lines.Add("- Het venster van de gebeurtenissen 3077 is NIET gelezen: $($window.Detail).")
    }
    if ($state.Fired -eq $true -and $null -ne $window -and $window.Ok) {
        $lines.Add("- POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: $(Get-VariantBlockedText -Window $window).")
    }
    $knobBlock = @(Get-VariantKnobBlockLine -Knob (Get-OptionalProperty -InputObject $state -Name 'Knob' -Default $null))
    if ($knobBlock.Count -gt 0) {
        $lines.Add('')
        foreach ($line in $knobBlock) { $lines.Add($line) }
    }
    $lines.Add('')
    $lines.Add("- NIET gemeten: of Run Command in het gehandhaafde venster FullLanguage of Constrained Language Mode draait (de staat hierboven meldt de taalmodus als de VM antwoordde), of CiTool --update-policy een beleid zonder optie 16 (de verbodsbasis) pas na de herstart laadt en een beleid met optie 16 (de toegestane lijst) direct, of de herstelknop onder een gehandhaafd beleid werkt: in de proef van de knop (zonder gehandhaafd beleid, 26 december 2026) keerde CiTool.exe --update-policy in een taak met twee acties niet terug en begon de herstart nooit; sindsdien is de herstart een eigen taak (RISE-Variant-Restart, shutdown /r /f /t 120) en schrijft de waarnemer knob.log, maar onder een gehandhaafd beleid is dat nog niet gemeten (de geschiedenis van Taakplanner hierboven toont per actie wat Windows vastlegde, maar alleen als de VM terugkwam), of de agent en de extensies de bestanden van de verbodslijst of de platformonderdelen van de toegestane lijst nodig hebben, en of dit beleid van de variant hetzelfde is als wat een gebouwd image krijgt: Build-Policy.ps1 maakt ook de pakketten en de AppLocker-regels; deze variant gebruikt dezelfde generatoren voor de gevraagde beleidsregels.")
    $lines.Add('')
    return @($lines)
}
