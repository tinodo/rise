Set-StrictMode -Version Latest

# De gehandhaafde variant van mode test (postBuild.appControlVariant): de eerste gehandhaafde ronde testbaar maken zonder volle bouw van ruim 90 minuten. De test-VM heeft de beleidsbestanden van het image
# (auditversies, C:\RISE\policy) maar niet de bronnen en de generatoren. De pipeline stuurt daarom de generator van de repository (RiseAppControlPolicy.psm1 en block-list.json, in stukken met SHA-256, zoals de
# overlay van de payload) naar een tijdelijke map op de VM, laat Build-AppControlVariant.ps1 daar twee varianten van de VERBODSBASIS maken met dezelfde beleids-ID als de auditversie (de gehandhaafde variant
# met een hogere versie, en een auditkopie met een nog hogere versie voor het herstel), en activeert de gehandhaafde variant met CiTool.exe --update-policy (Control-AppControlVariant.ps1, deel activate); de
# verbodsbasis heeft geen optie 16 en werkt daarom pas na een herstart. Fase 1 doet alleen de verbodsbasis (postBuild.appControlVariant.denyBase enforced, allowList audit): de toegestane lijst weigert
# zolang platform-signers.json onopgeloste onderdelen heeft en volgt in fase 2.
#
# De HERSTELKNOP: voor de activering registreert Build-AppControlVariant.ps1 een eenmalige taak als SYSTEM op een vast tijdstip (standaard 60 minuten later, postBuild.appControlVariant.recoveryMinutes) die niets
# anders doet dan CiTool.exe --update-policy met de auditkopie en daarna shutdown /r: twee native programma's, geen script, dus geen probleem met Constrained Language Mode. Een gehandhaafde verbodsbasis kan de
# VM-agent breken (dan is de VM niet meer te lezen); de knop zet het beleid terug en herstart, en de bewaker van de VM (SafetyNet.Lib.ps1, Set-VmGuardVariant) wacht tot dat tijdstip plus de herstart in plaats van
# na 10 minuten op te geven. Komt de agent terug, dan leest de pipeline een POST-MORTEM (gebeurtenissen 3077 en 3089 van het gehandhaafde venster) en meldt 'de gehandhaafde ronde brak de VM-agent: dit werd
# geblokkeerd: ...'. Slaagt de gehandhaafde ronde, dan haalt de pipeline de taak weg na de eindstand.
#
# Wat draait waar: voor de activering (FullLanguage): de bouwstap. Na de activering draait Run Command naar verwachting in Constrained Language Mode (NIET gemeten): Control-AppControlVariant.ps1, de probe
# en de lezers zijn daarvoor geschreven; de kanarie en de aanvalstest hebben FullLanguage nodig en melden dan 'launcher-unavailable' (dat is een meting, geen fout van de pipeline).
# De test van deze VM telt nooit als geslaagd (Get-AppControlVariantProblem): het bewijst het beleid van de variant, NIET het image.

$script:VariantTaskName = 'RISE-Variant-Recovery'
$script:VariantBuildScriptName = 'Build-AppControlVariant.ps1'
$script:VariantControlScriptName = 'Control-AppControlVariant.ps1'
$script:VariantRoot = 'C:\Windows\Temp\rise-variant'
$script:VariantSourceFiles = @('RiseAppControlPolicy.psm1', 'block-list.json')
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
$script:VariantBanner = 'experiment: de verbodsbasis is op de test-VM gehandhaafd met een variant van het beleid uit de repository; dit bewijst dat beleid, NIET het image; de test telt nooit als geslaagd'
$script:VariantPackageChunkChars = 20000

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

# De staat van de variant voor een test-VM. De cyclus maakt hem voor de start, zodat wat al gebeurd is bewaard blijft als een stap een fout gooit.
function New-AppControlVariantState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Settings
    )

    $variant = Get-OptionalProperty -InputObject $Settings -Name 'AppControlVariant' -Default $null
    $minutes = [int] (Get-OptionalProperty -InputObject $variant -Name 'RecoveryMinutes' -Default $script:VariantDefaultRecoveryMinutes)
    return [pscustomobject]@{
        Requested = $true
        DenyBase = [string] (Get-OptionalProperty -InputObject $variant -Name 'DenyBase' -Default 'audit')
        AllowList = [string] (Get-OptionalProperty -InputObject $variant -Name 'AllowList' -Default 'audit')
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

# Het pakket: RiseAppControlPolicy.psm1 en block-list.json uit image\policy\appcontrol, elk naar LF, gzip en base64 ('naam|sha256|bytes|base64', met ~ ertussen) in stukken. BlockNames zijn de namen uit de verbodslijst.
function New-AppControlVariantPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [int] $ChunkChars = $script:VariantPackageChunkChars
    )

    $folder = Join-Path $RepositoryRoot 'image\policy\appcontrol'
    $lines = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[object]]::new()
    $blockNames = @()
    foreach ($name in $script:VariantSourceFiles) {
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
        if ($name -eq 'block-list.json') {
            $document = [System.Text.Encoding]::ASCII.GetString($bytes) | ConvertFrom-Json
            $blockNames = @(@(Get-OptionalProperty -InputObject $document -Name 'entries' -Default @()) | ForEach-Object { ([string] (Get-OptionalProperty -InputObject $_ -Name 'fileName' -Default '')).ToLowerInvariant() } | Where-Object { $_ })
        }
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
        BlockNames = @($blockNames)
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
        [ValidateSet('state', 'activate', 'task', 'remove', 'window')]
        [string] $Part,

        [System.Collections.IDictionary] $Extra = @{},

        [int] $TimeoutSeconds = $script:VariantControlTimeoutSeconds
    )

    $variable = [ordered]@{ RiseVariantPart = $Part; RiseVariantRoot = $script:VariantRoot; RiseVariantTaskName = $script:VariantTaskName }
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
    $field = { param([string] $Name) $v = Get-OptionalProperty -InputObject $json -Name $Name -Default $null; if ($null -eq $v) { '' } else { [string] $v } }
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

# De stukken naar de VM en dan de bouwstap. Gooit niet: Ok en Detail zeggen hoe het ging; Json heeft de versies, de controlesommen en het tijdstip van de herstelknop.
function Invoke-VariantBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Package,

        [Parameter(Mandatory)]
        [int] $Minutes
    )

    $staging = "$($script:VariantRoot)\chunks"
    for ($index = 0; $index -lt @($Package.Chunks).Count; $index++) {
        $sent = Send-OverlayChunk -Session $Session -Index $index -Data ([string] $Package.Chunks[$index]) -Staging $staging -Label 'variant'
        if (-not $sent.Ok) {
            return [pscustomobject]@{ Ok = $false; Reason = 'chunk'; Detail = "stuk $index van $(@($Package.Chunks).Count): $($sent.Detail)"; Json = $null; Lines = @() }
        }
    }
    $variable = [ordered]@{ RiseVariantChunks = [int] @($Package.Chunks).Count; RiseVariantLength = [int] $Package.Length; RiseVariantSha256 = [string] $Package.Sha256; RiseVariantMinutes = $Minutes }
    $run = Invoke-VariantScript -Session $Session -Name $script:VariantBuildScriptName -Variable $variable -Marker 'RISE-VARIANT' -Description 'variant: de varianten bouwen en de herstelknop plaatsen' -TimeoutSeconds 900
    $reason = ''
    if ($null -ne $run.Json) { $reason = [string] (Get-OptionalProperty -InputObject $run.Json -Name 'reason' -Default '') }
    if (-not $run.Ok) {
        return [pscustomobject]@{ Ok = $false; Reason = $(if ($reason) { $reason } else { 'run-command' }); Detail = $run.Detail; Json = $run.Json; Lines = @($run.Lines) }
    }
    $cip = [string] (Get-OptionalProperty -InputObject $run.Json -Name 'cip' -Default '')
    if ($cip -notmatch '^\{[0-9A-Fa-f-]{36}\}\.cip$' -or [string] (Get-OptionalProperty -InputObject $run.Json -Name 'enforcedSha' -Default '') -notmatch '^[0-9a-f]{64}$') {
        return [pscustomobject]@{ Ok = $false; Reason = 'result'; Detail = 'de resultaatregel van de bouwstap mist de naam of de controlesom van het beleidsbestand'; Json = $run.Json; Lines = @($run.Lines) }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Detail = ''; Json = $run.Json; Lines = @($run.Lines) }
}

function Invoke-VariantActivate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Build
    )

    $cip = [string] $Build.Json.cip
    $path = "$($script:VariantRoot)\enforced\$cip"
    return (Invoke-VariantControl -Session $Session -Part 'activate' -Extra ([ordered]@{ RiseVariantCip = $path; RiseVariantCipSha = [string] $Build.Json.enforcedSha }))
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
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Lines = @($run.Lines)
        Found = $(if ($found -eq 'true') { $true } elseif ($found -eq 'false') { $false } else { $null })
        Ran = $(if ($ran -eq 'true') { $true } elseif ($ran -eq 'false') { $false } else { $null })
        LastRunUtc = $(if ($null -ne $json) { ConvertTo-LayersUtc -Text ([string] (Get-OptionalProperty -InputObject $json -Name 'last' -Default '')) } else { $null })
        LastResult = [string] (Get-OptionalProperty -InputObject $json -Name 'lastResult' -Default '')
    }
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
    foreach ($line in @($run.Lines)) {
        $match = [regex]::Match($line, '^BLOK (?<count>[0-9]+)x (?<leaf>[^|]+?) \| pad (?<path>[^|]*?) \| proces (?<process>[^|]*?) \| uitgever (?<publisher>[^|]*?) \| niveau (?<level>[^|]*?) \| beleid (?<policy>.*)$')
        if ($match.Success) {
            $leaf = $match.Groups['leaf'].Value.Trim()
            $blocks.Add([pscustomobject]@{
                    Count = [int] $match.Groups['count'].Value
                    Leaf = $leaf
                    Path = $match.Groups['path'].Value.Trim()
                    Process = $match.Groups['process'].Value.Trim()
                    Publisher = $match.Groups['publisher'].Value.Trim()
                    Level = $match.Groups['level'].Value.Trim()
                    Policy = $match.Groups['policy'].Value.Trim()
                    InBlockList = (@($BlockNames) -contains $leaf.ToLowerInvariant())
                })
        }
    }
    return [pscustomobject]@{
        Ok = ($run.Ok -and $null -ne $json)
        Reached = $run.Reached
        Detail = $run.Detail
        Since = $Since
        Blocks = [int] (Get-OptionalProperty -InputObject $json -Name 'blocks' -Default 0)
        Distinct = [int] (Get-OptionalProperty -InputObject $json -Name 'distinct' -Default 0)
        Read = [int] (Get-OptionalProperty -InputObject $json -Name 'read' -Default 0)
        Capped = ([string] (Get-OptionalProperty -InputObject $json -Name 'capped' -Default '') -eq 'true')
        First = [string] (Get-OptionalProperty -InputObject $json -Name 'first' -Default '')
        Last = [string] (Get-OptionalProperty -InputObject $json -Name 'last' -Default '')
        Items = @($blocks)
    }
}

# --- De start: bouwen, de herstelknop, activeren, herstarten en de agent terug ---

# Wacht tot de VM-agent na de herstart weer antwoordt, of tot het venster van de herstelknop plus de herstart voorbij is. Eerst een korte pauze (Azure moet de herstart zien), dan elke 30 seconden de instance view
# (goedkoop) en bij Ready de staat van de VM (Run Command). Een staat met dezelfde opstarttijd als voor de activering is van voor de herstart en telt niet. Geeft Back, State (de laatste staat) en Seconds.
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
    while ($true) {
        $polls++
        $status = Get-AzVmAgentStatusText -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
        if ($status -eq 'Ready') {
            $read = Get-VariantState -Session $Session
            $last = $read
            if ($read.Ok) {
                $fresh = ($null -eq $State.BootBeforeUtc) -or ($null -eq $read.Boot) -or ($read.Boot -gt $State.BootBeforeUtc)
                if ($fresh) {
                    return [pscustomobject]@{ Back = $true; State = $read; Seconds = [int] ((& $clock) - $started).TotalSeconds; Polls = $polls; Reason = '' }
                }
            }
        }
        $now = & $clock
        if ($now.AddSeconds($script:VariantAgentPollSeconds) -ge $State.GraceUntilUtc) {
            return [pscustomobject]@{ Back = $false; State = $last; Seconds = [int] ($now - $started).TotalSeconds; Polls = $polls; Reason = 'grace' }
        }
        $remaining = Get-RunRemainingMinutes -Clock $clock
        if ($null -ne $remaining -and $remaining -lt 3) {
            return [pscustomobject]@{ Back = $false; State = $last; Seconds = [int] ($now - $started).TotalSeconds; Polls = $polls; Reason = 'tijd' }
        }
        & $Session.Sleep $script:VariantAgentPollSeconds
    }
}

# Wat de staat na de herstart zegt over de variant: enforced (de gehandhaafde versie is geladen en staat niet in audit), fired (de herstelversie is geladen: de herstelknop ging af), loaded-not-enforced (de gehandhaafde
# versie is er maar niet actief of in audit) of unchanged (nog de versie van het image).
function Get-VariantClassification {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Read,

        [Parameter(Mandatory)]
        [object] $Build
    )

    if ($null -eq $Read -or -not $Read.Ok -or [string]::IsNullOrEmpty([string] $Read.DenyVersion)) { return 'unknown' }
    $enforcedVersion = [string] $Build.Json.enforcedVersion
    $recoveryVersion = [string] $Build.Json.recoveryVersion
    if ($Read.DenyVersion -eq $recoveryVersion) { return 'fired' }
    if ($Read.DenyVersion -eq $enforcedVersion) {
        if ($Read.DenyAudit -eq $false -and $Read.DenyActive -eq 'True') { return 'enforced' }
        return 'loaded-not-enforced'
    }
    return 'unchanged'
}

# De tekst voor de melding bij een herstelknop die afging: de belangrijkste blokkades uit het venster.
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
    return "$($shown -join '; ')$(if ($items.Count -gt $shown.Count) { "; nog $($items.Count - $shown.Count) bestanden" } else { '' })"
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
}

# Leest of de herstelknop afging (de taak en de versie van de verbodsbasis) en zet Fired en FiredEvidence. Leest ook de staat van de VM.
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
        $evidence.Add("de verbodsbasis heeft weer de herstelversie $($State.Build.Json.recoveryVersion) (auditkopie)")
    }
    elseif ($classified -in 'enforced', 'loaded-not-enforced') {
        $fired = $false
        $evidence.Add("de verbodsbasis heeft nog de versie van de variant ($($State.Build.Json.enforcedVersion))")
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

# De haak voor de launcher-helper (RiseLaunch.exe) van de eigenaar van de payload. Onder een gehandhaafde toegestane lijst werkt Add-Type niet meer, dus de launcher van de aanvalstest en de kanarie hebben een helper nodig
# die bij de bouw met csc.exe is gecompileerd. Die helper moet op de test-VM staan VOORDAT de variant wordt gebouwd, want de VM draait dan nog in FullLanguage. Het VM-kant script (Build-LaunchHelper.ps1, een plan-modus
# en -Apply, als SYSTEM) is er nog niet: deze functie is de PLAATSHOUDER en doet niets. Zodra de interface bekend is, zet een volgende commit in $script:VariantLaunchHelperHook een scriptblock
# { param($Session, $State, $Settings) } dat het script draait en { Ran; Ok; Detail } teruggeeft; zonder codewijziging in de keten zelf. Ok onwaar stopt de variant voor er iets is gebouwd of geactiveerd.
$script:VariantLaunchHelperHook = $null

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

    if ($null -eq $script:VariantLaunchHelperHook) {
        return [pscustomobject]@{ Ran = $false; Ok = $true; Detail = 'plaatshouder: Build-LaunchHelper.ps1 van de eigenaar van de payload is er nog niet, dus de stap doet niets' }
    }
    $result = & $script:VariantLaunchHelperHook $Session $State $Settings
    return [pscustomobject]@{ Ran = ((Get-OptionalProperty -InputObject $result -Name 'Ran' -Default $false) -eq $true); Ok = ((Get-OptionalProperty -InputObject $result -Name 'Ok' -Default $false) -eq $true); Detail = [string] (Get-OptionalProperty -InputObject $result -Name 'Detail' -Default '') }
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
        $State.Phase = 'pakket'
        try {
            $package = New-AppControlVariantPackage -RepositoryRoot ([string] $Context.RepositoryRoot)
        }
        catch {
            $State.Outcome = 'pakket-mislukt'
            $notes.Add("het pakket met de bronnen kon niet worden gemaakt: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)")
            return
        }
        $State.Package = [pscustomobject]@{ Files = @($package.Files); Bytes = $package.TotalBytes; Chunks = @($package.Chunks).Count; Length = $package.Length }
        $State.BlockNames = @($package.BlockNames)

        $State.Phase = 'bouwen'
        $build = Invoke-VariantBuild -Session $Session -Package $package -Minutes $State.RecoveryMinutes
        $State.Build = $build
        if (-not $build.Ok) {
            $State.Outcome = 'bouwen-mislukt'
            $notes.Add("de varianten zijn niet gebouwd en er is niets geactiveerd: $($build.Detail)")
            return
        }
        $builtUtc = & $clock
        Add-VariantTime -State $State -Name 'gebouwd, herstelknop geplaatst' -Utc $builtUtc
        $nowVm = ConvertTo-LayersUtc -Text ([string] $build.Json.nowUtc)
        $fireVm = ConvertTo-LayersUtc -Text ([string] $build.Json.fireUtc)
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
        if (-not $before.Ok -or [string]::IsNullOrEmpty([string] $before.DenyVersion)) {
            $State.Outcome = 'staat-onleesbaar'
            $notes.Add("de staat van de VM voor de activering is niet te lezen$(if ($before.Detail) { ": $($before.Detail)" } else { ' (CiTool gaf geen verbodsbasis van RISE)' }); er is niets geactiveerd en de herstelknop wordt weggehaald")
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.BootBeforeUtc = $before.Boot

        $State.Phase = 'activeren'
        $activation = Invoke-VariantActivate -Session $Session -Build $build
        $State.Activation = $activation
        if (-not $activation.Ok) {
            $State.Outcome = 'activeren-mislukt'
            $notes.Add("CiTool activeerde de gehandhaafde variant niet: $($activation.Detail)$(if (@($activation.Lines).Count -gt 0) { '; ' + (@($activation.Lines) | Select-Object -First 3) -join ' | ' })")
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.ActivatedUtc = & $clock
        Add-VariantTime -State $State -Name 'geactiveerd (CiTool --update-policy)' -Utc $State.ActivatedUtc
        Write-SafeLine "De gehandhaafde variant (verbodsbasis) is op de test-VM geactiveerd; de herstelknop gaat af om $(Format-UtcStamp -Time $State.RecoveryUtc) (venster tot $(Format-UtcStamp -Time $State.GraceUntilUtc))."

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
            $State.FiredEvidence = "de verbodsbasis heeft weer de herstelversie $($build.Json.recoveryVersion) (auditkopie)"
            Invoke-VariantPostMortem -Session $Session -State $State
            $notes.Add($(if ($null -ne $State.Window) { "de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: $(Get-VariantBlockedText -Window $State.Window)" } else { 'de gehandhaafde ronde brak de VM-agent' }))
            Stop-VariantGuard -Guard $Guard
            return
        }
        if ($classified -ne 'enforced') {
            $State.Outcome = $(if ($classified -eq 'loaded-not-enforced') { 'niet-gehandhaafd' } elseif ($classified -eq 'unchanged') { 'niet-geladen' } else { 'staat-onleesbaar' })
            $notes.Add("na de herstart is de verbodsbasis niet gehandhaafd ($classified): versie $($wait.State.DenyVersion), geladen $($wait.State.DenyActive), audit $($wait.State.DenyAudit); de tests hieronder draaien niet in een gehandhaafde ronde")
            Invoke-VariantPostMortem -Session $Session -State $State
            [void] (Remove-VariantTask -Session $Session)
            Stop-VariantGuard -Guard $Guard
            return
        }
        $State.Enforced = $true
        $State.Outcome = 'gehandhaafd'
        Write-SafeLine "De verbodsbasis is na de herstart gehandhaafd (versie $($wait.State.DenyVersion)); taalmodus van Run Command: $($wait.State.Language)."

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
            $State.Notes.Add("de herstelknop ging af tijdens de tests (de verbodsbasis staat weer in audit): dit werd geblokkeerd: $(Get-VariantBlockedText -Window $State.Window)")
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

function Get-AppControlVariantOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $State
    )

    if ($null -eq $State) { return 'niet gedraaid' }
    $notes = @($State.Notes)
    $detail = $(if ($notes.Count -gt 0) { " ($($notes -join '; '))" } else { '' })
    switch ([string] $State.Outcome) {
        'gehandhaafd' { return 'de verbodsbasis was na de herstart gehandhaafd en de agent bleef bereikbaar' + $(if ($State.Fired -eq $false) { '; de herstelknop is niet afgegaan' } else { '' }) + $detail }
        'herstelknop-afgegaan' { return "de gehandhaafde ronde brak de VM-agent, de herstelknop ging af en zette de verbodsbasis terug in audit$detail" }
        'agent-dood-niet-hersteld' { return "de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet binnen het venster$detail" }
        'niet-gehandhaafd' { return "de variant is geladen maar de verbodsbasis is niet gehandhaafd$detail" }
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
    return "postBuild.appControlVariant staat aan, dus de test telt niet mee: $($script:VariantBanner). Uitkomst van de variant: $(Get-AppControlVariantOutcomeText -State $State)."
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
    return @("De gehandhaafde variant is niet (blijvend) gehandhaafd ($(Get-AppControlVariantOutcomeText -State $State)). De aanvalstest en de lagen hieronder draaiden daarom NIET in een gehandhaafde ronde van de verbodsbasis: ze zijn de auditstand van het image (of de stand na het herstel).")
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
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery))")
    $lines.Add('')
    $lines.Add("- $($script:VariantBanner).")
    $lines.Add("- Variant: verbodsbasis $($state.DenyBase) (de auditversie van het image wordt vervangen door een gehandhaafde versie met dezelfde beleids-ID), toegestane lijst $($state.AllowList) (niet gewijzigd). Herstelknop: $($state.RecoveryMinutes) minuten.")
    $helper = Get-OptionalProperty -InputObject $state -Name 'LaunchHelper' -Default $null
    if ($null -ne $helper) {
        $helperText = $(if ($helper.Ran -and $helper.Ok) { 'gebouwd op de test-VM voor de variant' } elseif ($helper.Ran) { 'NIET gebouwd' } else { 'niet gebouwd' })
        $lines.Add("- Launcher-helper (RiseLaunch.exe, bij de bouw met csc.exe gecompileerd, nodig omdat Add-Type onder een gehandhaafde toegestane lijst niet werkt): $helperText$(if ($helper.Detail) { " ($($helper.Detail))" } else { '' }). De verbodsbasis van fase 1 heeft hem naar verwachting niet nodig voor het beleid zelf; of de launcher van de kanarie en de aanvalstest in het gehandhaafde venster werkt, is NIET gemeten (draait Run Command dan in Constrained Language Mode, dan melden ze launcher-unavailable).")
    }
    $lines.Add("- Uitkomst: $(Get-AppControlVariantOutcomeText -State $state).")
    $build = $state.Build
    if ($null -ne $build -and $build.Ok) {
        $json = $build.Json
        $lines.Add("- Beleid: actieve versie van de verbodsbasis $($json.activeVersion) ($(if ($json.activeAudit -eq $true) { 'audit' } else { 'gehandhaafd' })), gehandhaafde variant $($json.enforcedVersion), herstelvariant (auditkopie) $($json.recoveryVersion); $($json.denyRules) verbodsregels uit block-list.json van deze commit; alleen de verbodsbasis, met dezelfde beleids-ID als de auditversie. De bronnen gingen in $($state.Package.Chunks) stukken naar de VM, elk bestand en het geheel gecontroleerd op SHA-256 ($($state.Package.Bytes) bytes). Het beleid is gemaakt met de generator van de repository (New-RiseAppControlDenyPolicy), niet met Build-Policy.ps1: dat volgt in fase 2 voor de toegestane lijst.")
        $firedText = $(if ($state.Fired -eq $true) { 'JA' } elseif ($state.Fired -eq $false) { 'nee' } else { 'niet te zeggen' })
        $lines.Add("- Herstelknop (taak als SYSTEM met CiTool --update-policy en shutdown /r): gepland om $(Get-VariantTimeText -Utc $state.RecoveryUtc) (venster van de pipeline tot $(Get-VariantTimeText -Utc $state.GraceUntilUtc)); afgegaan: $firedText$(if ($state.FiredEvidence) { " ($($state.FiredEvidence))" } else { '' }); $(if ($null -ne $state.Removal -and $state.Removal.Removed) { 'weggehaald na de tests' } elseif ($state.Fired -eq $true) { 'een eenmalige taak die is afgegaan' } else { 'niet weggehaald (zie hierboven)' }).")
    }
    elseif ($null -ne $build) {
        $lines.Add("- Bouwstap op de VM: mislukt ($($build.Reason)): $($build.Detail)")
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
        $lines.Add("- Probe in het gehandhaafde venster: $($probe.Kind); redenen: $(if ($reasons.Count -gt 0) { $reasons -join ', ' } else { 'geen' }); in een gehandhaafde verbodsbasis hoort appcontrol-deny-not-enforced weg te zijn en blijft appcontrol-allow-not-enforced (de toegestane lijst staat in audit).")
    }
    if ($null -ne $state.Canary) {
        $canary = Get-OptionalProperty -InputObject $state.Canary -Name 'Canary' -Default $null
        $lines.Add("- Kanarie in het gehandhaafde venster: $(Get-CanaryStatusText -Canary $canary).")
    }
    $acceptance = Get-OptionalProperty -InputObject $Result -Name 'Acceptance' -Default $null
    if ($null -ne $acceptance) {
        $counts = @{ blocked = 0; allowed = 0; absent = 0; error = 0 }
        foreach ($property in $acceptance.results.PSObject.Properties) { if ($counts.ContainsKey([string] $property.Value)) { $counts[[string] $property.Value]++ } }
        $lines.Add("- Aanvalstest (late ronde van deze VM, na de start van de variant): voorbereiding $($acceptance.setup); geblokkeerd $($counts.blocked), toegestaan $($counts.allowed), afwezig $($counts.absent), niet te beoordelen $($counts.error). $(if ($state.Outcome -eq 'gehandhaafd') { 'De verbodsbasis was gehandhaafd; de toegestane lijst stond in audit, dus een poging die alleen de toegestane lijst blokkeert hoort nog toegestaan te zijn (zie de tabel in de sectie Welke laag deed wat).' } else { 'De variant was niet (meer) gehandhaafd: dit is niet de gehandhaafde ronde.' })")
    }
    $window = $state.Window
    if ($null -ne $window -and $window.Ok) {
        $lines.Add('')
        $lines.Add("Wat de gehandhaafde variant blokkeerde (gebeurtenissen 3077 van Code Integrity vanaf het activeren, $(Get-VariantTimeText -Utc $window.Since), met een marge van een minuut: $($window.Blocks) blokkades van $($window.Distinct) bestanden; $($window.Read) gebeurtenissen gelezen$(if ($window.Capped) { ', afgekapt op de nieuwste' } else { '' })):")
        $lines.Add('')
        if (@($window.Items).Count -eq 0) {
            $lines.Add('- Geen enkele blokkade in het venster: de verbodsbasis blokkeerde niets (wat de aanvalstest probeerde, ging dus niet via 3077).')
        }
        else {
            $lines.Add('| Bestand | Aantal | In de verbodslijst | Uitgever (3089) | Niveau | Proces | Pad |')
            $lines.Add('|---|---|---|---|---|---|---|')
            foreach ($item in @($window.Items)) {
                $lines.Add("| $(ConvertTo-RoundCell $item.Leaf 40) | $($item.Count) | $(if ($item.InBlockList) { 'ja (verwacht)' } else { '**nee (onverwacht)**' }) | $(ConvertTo-RoundCell $item.Publisher 50) | $(ConvertTo-RoundCell $item.Level 20) | $(ConvertTo-RoundCell $item.Process 30) | $(ConvertTo-RoundCell $item.Path 90) |")
            }
            $unexpected = @($window.Items | Where-Object { -not $_.InBlockList })
            $lines.Add('')
            $lines.Add("- Wat een student of het systeem nodig heeft maar niet mag, is aan de eigenaar: $(if ($unexpected.Count -gt 0) { "$($unexpected.Count) geblokkeerde bestanden staan NIET in block-list.json en zijn dus onverwacht ($((@($unexpected | Select-Object -First 8 | ForEach-Object { $_.Leaf })) -join ', ')); een deny-only beleid hoort alleen de namen uit de lijst te blokkeren" } else { 'alle geblokkeerde bestanden staan in block-list.json (verwacht)' }). Of een student een van deze programma's nodig heeft, is NIET vastgesteld.")
        }
    }
    elseif ($null -ne $window) {
        $lines.Add("- Het venster van de gebeurtenissen 3077 is NIET gelezen: $($window.Detail).")
    }
    if ($state.Fired -eq $true -and $null -ne $window -and $window.Ok) {
        $lines.Add("- POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: $(Get-VariantBlockedText -Window $window).")
    }
    $lines.Add('')
    $lines.Add("- NIET gemeten: of Run Command in het gehandhaafde venster FullLanguage of Constrained Language Mode draait (de staat hierboven meldt de taalmodus als de VM antwoordde), of CiTool --update-policy een beleid zonder optie 16 pas na de herstart laadt (dat is hier de uitkomst), of de agent en de extensies de bestanden van de verbodslijst nodig hebben, en of dit beleid van de variant hetzelfde is als wat een gebouwd image krijgt: Build-Policy.ps1 maakt ook de pakketten en de AppLocker-regels; deze variant is alleen de verbodsbasis uit dezelfde generator.")
    $lines.Add('')
    return @($lines)
}
