Set-StrictMode -Version Latest

# Opstartbewijs van een test-VM die niet meer antwoordt (BootEvidence.Lib.ps1). Aanleiding: run 51865733619 (variant 'beide'): de gehandhaafde toegestane lijst brak de VM-agent, de herstelknop herstelde hem niet binnen
# het venster en een post-mortem met Run Command is dan onmogelijk. De vraag is of de VM na zo'n ronde WEL opstart (alleen de agent of een extensie geblokkeerd) of NIET (een stuurprogramma geblokkeerd).
#
# Wat de pipeline leest, alleen lezen en zonder VM-agent (dus zonder Run Command), met de beheerde boot diagnostics van Azure:
#   1. de instance view: de status van de VM (inrichting en power), van de VM-agent (status, bericht, tijd, versie) en van de extensies, en een fout van boot diagnostics zelf (Azure zet die alleen bij een fout);
#   2. de seriele log (az vm boot-diagnostics get-boot-log): de staart (laatste regels, gemaskeerd en ingekort), de grootte en het aantal keren dat Windows meldt dat SAC startte;
#   3. of er een screenshot is: de tijdelijke leesadressen (get-boot-log-uris, 10 minuten geldig) geven een HEAD-aanvraag op de blob (aanwezig of niet, grootte, wanneer het laatst gewijzigd). De inhoud van het
#      screenshot wordt NIET gelezen en de adressen worden nooit getoond: het handtekeningdeel gaat als geheim in het masker van Invoke-AzSafe.
# De beheerde boot diagnostics staan al aan in de Bicep-bestanden van de bouw-VM en de test-VM (zonder opslagaccount van ons; Learn: de blobs van een beheerd opslagaccount worden niet gefactureerd), dus dit
# verandert niets aan de kosten. Alles gaat via Invoke-AzSafe; de opdrachten staan op de lijst van die helper (alleen get-boot-log en get-boot-log-uris, nooit enable of disable).
#
# Een lezing mislukt nooit hard: wat niet te lezen is, staat als NIET gelezen met de reden. Wat de gegevens zeggen over opstarten is NIET vastgesteld: de seriele log van een Windows-VM is meestal alleen de uitvoer van
# SAC en het screenshot wordt niet bekeken. De sectie zegt dat ook.

$script:BootEvidenceTailLines = 24
$script:BootEvidenceLineLength = 150
$script:BootEvidenceExtensionLimit = 8
$script:BootEvidenceMaxReadings = 4
$script:BootEvidenceReadTimeoutSeconds = 60
$script:BootEvidenceLogTimeoutSeconds = 90
$script:BootEvidenceSasMinutes = 10
$script:BootEvidenceHead = $null
$script:BootEvidenceReadings = [System.Collections.Generic.List[object]]::new()
# Een mislukking met deze woorden is een reden om de VM te lezen, ook als de instance view nog Ready zegt (de status kan oud zijn).
$script:BootEvidenceFailurePattern = '(?i)agent|onbereikbaar|antwoordt niet|niet meer te lezen'
# Stappen waarin de VM er nog niet is of de uitrol zelf faalt: daar is niets te lezen.
$script:BootEvidenceEarlyStages = @('voorbereiding', 'replicatie', 'vm-maken')

function Reset-BootEvidence {
    [CmdletBinding()]
    param()

    $script:BootEvidenceReadings.Clear()
}

function Get-BootEvidenceReading {
    [CmdletBinding()]
    param()

    return @($script:BootEvidenceReadings)
}

# Voor tests: een eigen aanvraag voor de HEAD op een blob ({ param($Uri) } die { Ok; Status; Length; Modified; Error } geeft), zodat er in een test nooit een netwerkaanvraag is. $null herstelt de echte.
function Set-BootEvidenceHead {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [scriptblock] $Handler
    )

    $script:BootEvidenceHead = $Handler
}

# Een veld uit JSON als tekst. PowerShell 7 maakt van een ISO-tijd een DateTime en [string] daarvan is een tekst in de taal van de machine: een tijd gaat daarom terug in de vorm yyyy-MM-ddTHH:mm:ssZ.
function ConvertTo-BootText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Value
    )

    if ($null -eq $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture) }
    return [string] $Value
}

# Een regel van de seriele log of een bericht uit de instance view, voor de samenvatting: zonder besturingstekens, zonder adressen (URL, IPv4, MAC), zonder de naam van de machine (SAC meldt die in
# <name>...</name>), zonder ID's, SID's, profielmappen en e-mailadressen (ConvertTo-DiagnoseLine) en ingekort.
function ConvertTo-BootLogLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Line,

        [int] $MaxLength = $script:BootEvidenceLineLength
    )

    if ([string]::IsNullOrEmpty($Line)) { return '' }
    $text = [regex]::Replace($Line, '\x1b\[[0-9;?]*[A-Za-z]', '')
    $text = [regex]::Replace($text, '(?i)<name>.*?</name>', '<name><naam></name>')
    $text = [regex]::Replace($text, '(?i)\bhttps?://\S+', '<url>')
    $text = [regex]::Replace($text, '(?i)\b(?:sig|sv|se|sp|sr|spr|st|skoid|sktid|skt|ske)=[A-Za-z0-9%+/=_.:-]{4,}', '<sas>')
    $text = [regex]::Replace($text, '\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b', '<ip>')
    $text = [regex]::Replace($text, '(?i)\b(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}\b', '<mac>')
    $text = ConvertTo-DiagnoseLine -Text $text -MaxLength $MaxLength
    return [regex]::Replace($text, '\?{3,}', '?')
}

# De uitvoer van az vm boot-diagnostics get-boot-log als tekst. Bij beheerde opslag geeft az de bytes van de blob als resultaat en JSON-uitvoer maakt daar een tekenreeks met \r\n van; zonder JSON-aanhalingstekens
# (of met b'...') ruimt de functie de ontsnapte regeleinden zelf op. Een lege uitvoer is een lege tekst.
function ConvertFrom-BootLogOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    if ([string]::IsNullOrWhiteSpace($Raw)) { return '' }
    $text = $Raw.Trim()
    if ($text.Length -ge 2 -and $text.StartsWith('"') -and $text.EndsWith('"')) {
        $parsed = $null
        try { $parsed = $text | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
        if ($parsed -is [string]) { return $parsed }
        $text = $text.Substring(1, $text.Length - 2)
    }
    elseif ($text -match "^b(['""])(.*)\1$") {
        $text = $Matches[2]
    }
    if ($text -notmatch "[\r\n]" -and $text -match '\\r\\n|\\n') {
        $text = $text.Replace('\r\n', "`n").Replace('\n', "`n").Replace('\r', "`n").Replace('\t', ' ').Replace('\"', '"')
    }
    return $text
}

# Wat de seriele log zegt: State ('present', 'empty' of 'error'), Code (de foutcode van de opslag bij 'error', BlobNotFound als de blob er niet is: az controleert de statuscode niet en geeft de XML van de fout als log),
# Bytes, LineCount, SacStarts (hoe vaak de log 'SAC started and initialized' bevat) en Tail (de laatste regels, gemaskeerd, opeenvolgende gelijke regels als een met een teller).
function Get-BootLogFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $TailLines = $script:BootEvidenceTailLines
    )

    $clean = [string] $Text
    $facts = [ordered]@{ State = 'empty'; Code = ''; Bytes = 0; LineCount = 0; SacStarts = 0; Tail = @() }
    if ([string]::IsNullOrWhiteSpace($clean)) { return [pscustomobject]$facts }
    $facts.Bytes = [Text.Encoding]::UTF8.GetByteCount($clean)
    $failure = [regex]::Match($clean, '(?s)^\s*(?:<\?xml[^>]*\?>\s*)?<Error>\s*<Code>(?<code>[A-Za-z]{3,40})</Code>')
    if ($failure.Success) {
        $facts.State = 'error'
        $facts.Code = $failure.Groups['code'].Value
        return [pscustomobject]$facts
    }
    $facts.State = 'present'
    $rows = @([regex]::Split($clean, "\r?\n|\r") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $facts.LineCount = $rows.Count
    $facts.SacStarts = [regex]::Matches($clean, '(?i)SAC started and initialized').Count
    $tail = [System.Collections.Generic.List[string]]::new()
    $previous = $null
    $repeat = 0
    foreach ($row in @($rows | Select-Object -Last $TailLines)) {
        $line = ConvertTo-BootLogLine -Line $row
        if ($null -ne $previous -and $line -ceq $previous) { $repeat++; continue }
        if ($repeat -gt 0) { $tail[$tail.Count - 1] = "$($tail[$tail.Count - 1]) (x$($repeat + 1))"; $repeat = 0 }
        $tail.Add($line)
        $previous = $line
    }
    if ($repeat -gt 0) { $tail[$tail.Count - 1] = "$($tail[$tail.Count - 1]) (x$($repeat + 1))" }
    $facts.Tail = @($tail)
    return [pscustomobject]$facts
}

# De instance view (az vm get-instance-view --query instanceView) als feiten: de status van de inrichting en van het power, de VM-agent (status, bericht, tijd, versie), de extensies (naam en status) en een fout van
# boot diagnostics (Azure zet bootDiagnostics.status alleen bij een fout). Read is onwaar als de tekst geen instance view is.
function Get-BootInstanceFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    $facts = [ordered]@{
        Read = $false; Provisioning = ''; Power = ''; Agent = ''; AgentMessage = ''; AgentTime = ''; AgentVersion = ''
        Extensions = @(); ExtensionCount = 0; BootDiagnostics = ''
    }
    if ([string]::IsNullOrWhiteSpace($Raw)) { return [pscustomobject]$facts }
    $view = $null
    try { $view = $Raw | ConvertFrom-Json -ErrorAction Stop } catch { $view = $null }
    if ($null -eq $view -or $view -isnot [System.Management.Automation.PSCustomObject]) { return [pscustomobject]$facts }
    $facts.Read = $true
    foreach ($status in @(Get-OptionalProperty -InputObject $view -Name 'statuses' -Default @())) {
        $code = [string] (Get-OptionalProperty -InputObject $status -Name 'code' -Default '')
        $display = ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $status -Name 'displayStatus' -Default '')) -MaxLength 60
        if ($code.StartsWith('ProvisioningState/', [StringComparison]::OrdinalIgnoreCase) -and -not $facts.Provisioning) { $facts.Provisioning = $display }
        if ($code.StartsWith('PowerState/', [StringComparison]::OrdinalIgnoreCase) -and -not $facts.Power) { $facts.Power = $display }
    }
    $agent = Get-OptionalProperty -InputObject $view -Name 'vmAgent' -Default $null
    if ($null -ne $agent) {
        $facts.AgentVersion = ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $agent -Name 'vmAgentVersion' -Default '')) -MaxLength 40
        $first = @(Get-OptionalProperty -InputObject $agent -Name 'statuses' -Default @()) | Select-Object -First 1
        if ($null -ne $first) {
            $facts.Agent = ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $first -Name 'displayStatus' -Default '')) -MaxLength 40
            $facts.AgentMessage = ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $first -Name 'message' -Default '')) -MaxLength 140
            $facts.AgentTime = ConvertTo-BootText -Value (Get-OptionalProperty -InputObject $first -Name 'time' -Default '')
        }
    }
    $extensions = @(Get-OptionalProperty -InputObject $view -Name 'extensions' -Default @())
    $facts.ExtensionCount = $extensions.Count
    $rows = [System.Collections.Generic.List[string]]::new()
    foreach ($extension in @($extensions | Select-Object -First $script:BootEvidenceExtensionLimit)) {
        $name = ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $extension -Name 'name' -Default '')) -MaxLength 50
        $state = @(Get-OptionalProperty -InputObject $extension -Name 'statuses' -Default @()) | Select-Object -First 1
        $display = $(if ($null -ne $state) { ConvertTo-BootLogLine -Line ([string] (Get-OptionalProperty -InputObject $state -Name 'displayStatus' -Default '')) -MaxLength 40 } else { '' })
        $rows.Add("$name = $(if ($display) { $display } else { 'status niet gemeld' })")
    }
    $facts.Extensions = @($rows)
    $diagnostics = Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $view -Name 'bootDiagnostics' -Default $null) -Name 'status' -Default $null
    if ($null -ne $diagnostics) {
        $display = [string] (Get-OptionalProperty -InputObject $diagnostics -Name 'displayStatus' -Default '')
        $message = [string] (Get-OptionalProperty -InputObject $diagnostics -Name 'message' -Default '')
        $facts.BootDiagnostics = ConvertTo-BootLogLine -Line (("$display $message").Trim()) -MaxLength 140
    }
    return [pscustomobject]$facts
}

# De HEAD-aanvraag op een blob van boot diagnostics. De uitzondering van een aanvraag kan het adres bevatten (met de handtekening), dus alleen de soort uitzondering gaat terug; het adres nooit.
function Invoke-BootBlobHead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [int] $TimeoutSeconds = 30
    )

    try {
        $response = Invoke-WebRequest -Uri $Uri -Method Head -TimeoutSec $TimeoutSeconds -SkipHttpErrorCheck -MaximumRedirection 0 -ErrorAction Stop
        $length = [int64] -1
        $modified = $null
        if ($response.Headers.ContainsKey('Content-Length')) { [void] [int64]::TryParse([string] (@($response.Headers['Content-Length'])[0]), [ref] $length) }
        if ($response.Headers.ContainsKey('Last-Modified')) {
            $parsed = [datetime]::MinValue
            $style = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
            if ([datetime]::TryParse([string] (@($response.Headers['Last-Modified'])[0]), [Globalization.CultureInfo]::InvariantCulture, $style, [ref] $parsed)) { $modified = $parsed }
        }
        return [pscustomobject]@{ Ok = $true; Status = [int] $response.StatusCode; Length = $length; Modified = $modified; Error = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Status = 0; Length = [int64] -1; Modified = $null; Error = $_.Exception.GetType().Name }
    }
}

# Of een blob van boot diagnostics er is (de screenshot of de seriele log), uit het leesadres: State is 'present' (200 en een grootte), 'empty' (200 zonder grootte), 'missing' (404), 'unknown' (een andere status of de aanvraag
# lukte niet) of 'no-uri' (Azure gaf geen adres) of 'refused' (het adres wijst niet naar opslag van Azure en wordt niet aangeroepen). Bytes en AgeMinutes (sinds Last-Modified, op de klok van de runner) als ze bekend zijn.
function Get-BootBlobFacts {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Uri,

        [AllowNull()]
        [scriptblock] $Head = $null,

        [datetime] $Now = [DateTime]::UtcNow
    )

    $facts = [ordered]@{ State = 'no-uri'; Status = 0; Bytes = [int64] -1; AgeMinutes = $null; Error = '' }
    if ([string]::IsNullOrWhiteSpace($Uri)) { return [pscustomobject]$facts }
    if ($Uri -notmatch '^https://[a-z0-9][a-z0-9.-]*\.blob\.core\.windows\.net/') {
        $facts.State = 'refused'
        return [pscustomobject]$facts
    }
    $handler = $(if ($null -ne $Head) { $Head } elseif ($null -ne $script:BootEvidenceHead) { $script:BootEvidenceHead } else { { param($Address) Invoke-BootBlobHead -Uri $Address } })
    $answer = $null
    try { $answer = & $handler $Uri } catch { $answer = [pscustomobject]@{ Ok = $false; Status = 0; Length = [int64] -1; Modified = $null; Error = $_.Exception.GetType().Name } }
    $facts.Status = [int] (Get-OptionalProperty -InputObject $answer -Name 'Status' -Default 0)
    $facts.Error = [string] (Get-OptionalProperty -InputObject $answer -Name 'Error' -Default '')
    if ((Get-OptionalProperty -InputObject $answer -Name 'Ok' -Default $false) -ne $true) {
        $facts.State = 'unknown'
        return [pscustomobject]$facts
    }
    $length = [int64] (Get-OptionalProperty -InputObject $answer -Name 'Length' -Default -1)
    $modified = Get-OptionalProperty -InputObject $answer -Name 'Modified' -Default $null
    $facts.Bytes = $length
    if ($modified -is [datetime]) { $facts.AgeMinutes = [int] [math]::Max(0, [math]::Round(($Now.ToUniversalTime() - $modified.ToUniversalTime()).TotalMinutes, 0)) }
    if ($facts.Status -eq 404) { $facts.State = 'missing' }
    elseif ($facts.Status -ge 200 -and $facts.Status -lt 300) { $facts.State = $(if ($length -gt 0) { 'present' } else { 'empty' }) }
    else { $facts.State = 'unknown' }
    return [pscustomobject]$facts
}

# Het handtekeningdeel van een leesadres (de queryparameter sig) gaat als geheim in het masker van Invoke-AzSafe, zodat het nergens in het log kan komen, ook niet via een foutmelding.
function Register-BootSasSecret {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Uri
    )

    if ([string]::IsNullOrWhiteSpace($Uri)) { return }
    $match = [regex]::Match($Uri, '[?&]s[i]g=(?<signature>[^&\s"]+)')
    if (-not $match.Success) { return }
    $signature = $match.Groups['signature'].Value
    $decoded = [Uri]::UnescapeDataString($signature)
    foreach ($value in @($signature, $decoded) | Select-Object -Unique) {
        if ($value.Length -ge 8) { Register-AzSafeSecret -Value $value }
    }
}

# Een lezing van de VM zonder VM-agent: de instance view, de seriele log en of er een screenshot is, alleen lezen. Gooit nooit. Met SkipWhenAgentReady en een agent die Ready meldt, leest ze niets verder (Skipped).
function Get-VmBootEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [switch] $SkipWhenAgentReady,

        [scriptblock] $Clock = { [DateTime]::UtcNow },

        [AllowNull()]
        [scriptblock] $Head = $null
    )

    $started = & $Clock
    $evidence = [ordered]@{
        ReadUtc = $started; Skipped = $false; Instance = $null; InstanceNote = ''; Log = $null; LogNote = ''
        Screenshot = $null; Serial = $null; UriNote = ''; Seconds = 0
    }
    try {
        $view = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $ResourceGroup, '--name', $VmName, '--query', 'instanceView', '--output', 'json') `
            -AllowFailure -Quiet -TimeoutSeconds $script:BootEvidenceReadTimeoutSeconds -Description 'opstartbewijs: de instance view van de VM lezen'
        if ($view.Success) {
            $evidence.Instance = Get-BootInstanceFacts -Raw $view.Raw
            if (-not $evidence.Instance.Read) { $evidence.InstanceNote = 'het antwoord van Azure was geen instance view' }
        }
        else {
            $evidence.InstanceNote = "de instance view is niet gelezen (afsluitcode $($view.ExitCode)$(if ($view.SafeError) { '; ' + $view.SafeError } else { '' }))"
        }
        if ($SkipWhenAgentReady -and $null -ne $evidence.Instance -and $evidence.Instance.Read -and $evidence.Instance.Agent -eq 'Ready') {
            $evidence.Skipped = $true
            return [pscustomobject]$evidence
        }

        $log = Invoke-AzSafe -Arguments @('vm', 'boot-diagnostics', 'get-boot-log', '--resource-group', $ResourceGroup, '--name', $VmName, '--output', 'json') `
            -AllowFailure -Quiet -TimeoutSeconds $script:BootEvidenceLogTimeoutSeconds -Description 'opstartbewijs: de seriele log van de VM lezen'
        if ($log.Success) {
            $evidence.Log = Get-BootLogFacts -Text (ConvertFrom-BootLogOutput -Raw $log.Raw)
        }
        else {
            $evidence.LogNote = "de seriele log is niet gelezen (afsluitcode $($log.ExitCode)$(if ($log.SafeError) { '; ' + $log.SafeError } else { '' }))"
        }

        $uris = Invoke-AzSafe -Arguments @('vm', 'boot-diagnostics', 'get-boot-log-uris', '--resource-group', $ResourceGroup, '--name', $VmName, '--expire', [string] $script:BootEvidenceSasMinutes, '--output', 'json') `
            -AllowFailure -Quiet -TimeoutSeconds $script:BootEvidenceReadTimeoutSeconds -Description 'opstartbewijs: de leesadressen van boot diagnostics ophalen'
        if ($uris.Success) {
            $document = $null
            try { $document = $uris.Raw | ConvertFrom-Json -ErrorAction Stop } catch { $document = $null }
            $shotUri = [string] (Get-OptionalProperty -InputObject $document -Name 'consoleScreenshotBlobUri' -Default '')
            $serialUri = [string] (Get-OptionalProperty -InputObject $document -Name 'serialConsoleLogBlobUri' -Default '')
            Register-BootSasSecret -Uri $shotUri
            Register-BootSasSecret -Uri $serialUri
            $evidence.Screenshot = Get-BootBlobFacts -Uri $shotUri -Head $Head -Now (& $Clock)
            $evidence.Serial = Get-BootBlobFacts -Uri $serialUri -Head $Head -Now (& $Clock)
            if ($null -eq $document) { $evidence.UriNote = 'het antwoord van Azure had geen leesadressen' }
        }
        else {
            $evidence.UriNote = "de leesadressen zijn niet opgehaald (afsluitcode $($uris.ExitCode)$(if ($uris.SafeError) { '; ' + $uris.SafeError } else { '' }))"
        }
    }
    catch {
        $evidence.InstanceNote = "$($evidence.InstanceNote) de lezing brak af: $(Get-ShortText -Text $_.Exception.Message -MaxLength 200)".Trim()
    }
    finally {
        $evidence.Seconds = [int] ((& $Clock) - $started).TotalSeconds
    }
    return [pscustomobject]$evidence
}

# De lezing in een regel voor het log van de run: de status van de VM en van de agent, de seriele log en het screenshot.
function Get-BootEvidenceSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Evidence
    )

    $instance = $Evidence.Instance
    $vm = $(if ($null -ne $instance -and $instance.Read) { "VM: $(if ($instance.Power) { $instance.Power } else { 'power onbekend' }); VM-agent: $(if ($instance.Agent) { $instance.Agent } else { 'status onbekend' })" } else { 'instance view NIET gelezen' })
    $log = $Evidence.Log
    $logText = $(if ($null -eq $log) { 'seriele log NIET gelezen' } elseif ($log.State -eq 'present') { "seriele log: $($log.LineCount) regels, SAC-start $($log.SacStarts)x" } elseif ($log.State -eq 'error') { "seriele log: geen log ($($log.Code))" } else { 'seriele log: leeg' })
    $shot = $Evidence.Screenshot
    $shotText = $(if ($null -eq $shot) { 'screenshot: NIET gelezen' } else { "screenshot: $(Get-BootBlobStateText -Facts $shot)" })
    return "$vm; $logText; $shotText"
}

function Get-BootBlobStateText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Facts
    )

    if ($null -eq $Facts) { return 'NIET gelezen' }
    switch ([string] $Facts.State) {
        'present' { return "aanwezig ($(Format-BootBytes -Bytes $Facts.Bytes)$(if ($null -ne $Facts.AgeMinutes) { ", laatst gewijzigd $($Facts.AgeMinutes) minuten geleden" }))" }
        'empty' { return 'aanwezig maar leeg' }
        'missing' { return 'niet aanwezig (404)' }
        'no-uri' { return 'niet te zeggen (Azure gaf geen leesadres)' }
        'refused' { return 'niet te zeggen (het leesadres wees niet naar opslag van Azure en is niet aangeroepen)' }
        default { return "niet te zeggen (de aanvraag gaf $(if ($Facts.Status -gt 0) { 'status ' + $Facts.Status } else { 'geen antwoord' })$(if ($Facts.Error) { ', ' + $Facts.Error }))" }
    }
}

function Format-BootBytes {
    [CmdletBinding()]
    param(
        [int64] $Bytes
    )

    if ($Bytes -lt 0) { return 'grootte onbekend' }
    if ($Bytes -ge 1048576) { return ('{0:0.0} MB' -f ($Bytes / 1048576.0)).Replace(',', '.') }
    if ($Bytes -ge 1024) { return ('{0:0.0} KB' -f ($Bytes / 1024.0)).Replace(',', '.') }
    return "$Bytes bytes"
}

# Een lezing doen en bewaren voor de sectie van deze test-VM. Zonder Force leest ze eerst de instance view en doet ze niets (geeft $null) als de agent Ready meldt. Hoogstens $script:BootEvidenceMaxReadings
# lezingen per test-VM. Gooit nooit.
function Read-VmBootEvidence {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [Parameter(Mandatory)]
        [string] $Reason,

        [switch] $Force,

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    if ($script:BootEvidenceReadings.Count -ge $script:BootEvidenceMaxReadings) { return $null }
    try {
        $evidence = Get-VmBootEvidence -ResourceGroup $ResourceGroup -VmName $VmName -SkipWhenAgentReady:(-not $Force) -Clock $Clock
        if ($evidence.Skipped) { return $null }
        $reading = [pscustomobject]@{ Number = ($script:BootEvidenceReadings.Count + 1); Reason = (ConvertTo-DiagnoseLine -Text $Reason -MaxLength 240); Evidence = $evidence }
        $script:BootEvidenceReadings.Add($reading)
        Write-SafeLine "Opstartbewijs van de test-VM gelezen (alleen Azure, zonder VM-agent): $(Get-BootEvidenceSummary -Evidence $evidence)."
        return $reading
    }
    catch {
        Write-SafeLine "Opstartbewijs van de test-VM niet gelezen: $(Get-ShortText -Text $_.Exception.Message -MaxLength 200)"
        return $null
    }
}

# Is een lezing nodig na een mislukte test-VM? Alleen als de VM er is (na vm-maken) en de mislukking over de agent gaat of de bewaker opgaf: dan leest de pipeline ook als de instance view nog Ready zegt (die status kan oud zijn).
# Anders leest Read-VmBootEvidence alleen als de agent niet Ready meldt. Geeft $null als er niets te lezen is (de VM is er niet), $true om te forceren en $false om alleen te lezen bij een agent die niet Ready is.
function Get-BootEvidenceForce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Stage,

        [AllowNull()]
        [string] $Failure,

        [bool] $GuardGaveUp = $false
    )

    if ($Stage -in $script:BootEvidenceEarlyStages) { return $null }
    return ($GuardGaveUp -or ([string] $Failure) -match $script:BootEvidenceFailurePattern)
}

# --- De samenvatting ---

# De regels van de sectie voor een test-VM: per lezing een tabel met wat Azure zonder agent zegt, de staart van de seriele log en wat dit wel en niet zegt. Leeg als er voor deze VM niets is gelezen.
function Get-BootEvidenceSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $readings = @(Get-OptionalProperty -InputObject $Result -Name 'BootEvidence' -Default @())
    if ($readings.Count -eq 0) { return @() }
    $cell = { param([string] $Text) (ConvertTo-DiagnoseLine -Text $Text -MaxLength 500).Replace('|', '/') }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("Wat Azure zonder de VM-agent over de VM zegt: de instance view en de beheerde boot diagnostics, alleen lezen (geen Run Command). $($readings.Count) lezing$(if ($readings.Count -ne 1) { 'en' }).")
    $lines.Add('')
    foreach ($reading in $readings) {
        $evidence = $reading.Evidence
        $lines.Add("**Lezing $($reading.Number)** ($(Format-UtcStamp -Time $evidence.ReadUtc); reden: $($reading.Reason))")
        $lines.Add('')
        $lines.Add('| Wat | Wat Azure meldt |')
        $lines.Add('|---|---|')
        $add = { param([string] $What, [string] $Text) $lines.Add("| $(& $cell $What) | $(& $cell $Text) |") }
        $instance = $evidence.Instance
        if ($null -ne $instance -and $instance.Read) {
            & $add 'VM' "inrichting: $(if ($instance.Provisioning) { $instance.Provisioning } else { 'niet gemeld' }); power: $(if ($instance.Power) { $instance.Power } else { 'niet gemeld' })"
            & $add 'VM-agent' "$(if ($instance.Agent) { $instance.Agent } else { 'status niet gemeld' })$(if ($instance.AgentTime) { '; gemeld om ' + $instance.AgentTime })$(if ($instance.AgentVersion) { '; versie ' + $instance.AgentVersion })$(if ($instance.AgentMessage) { '; bericht: ' + $instance.AgentMessage })"
            & $add 'Extensies' $(if ($instance.ExtensionCount -eq 0) { 'geen gemeld' } else { "$($instance.ExtensionCount): $(@($instance.Extensions) -join '; ')$(if ($instance.ExtensionCount -gt @($instance.Extensions).Count) { '; ...' })" })
            & $add 'Boot diagnostics zelf' $(if ($instance.BootDiagnostics) { "Azure meldt een fout: $($instance.BootDiagnostics)" } else { 'geen fout gemeld (Azure meldt een status alleen bij een fout)' })
        }
        else {
            & $add 'Instance view' "NIET gelezen: $(if ($evidence.InstanceNote) { $evidence.InstanceNote } else { 'geen antwoord' })"
        }
        $log = $evidence.Log
        if ($null -eq $log) {
            & $add 'Seriele log' "NIET gelezen: $(if ($evidence.LogNote) { $evidence.LogNote } else { 'geen antwoord' })"
        }
        elseif ($log.State -eq 'present') {
            & $add 'Seriele log' "aanwezig: $(Format-BootBytes -Bytes $log.Bytes), $($log.LineCount) regels; de log bevat 'SAC started and initialized' $($log.SacStarts) keer"
        }
        elseif ($log.State -eq 'error') {
            & $add 'Seriele log' "er is geen log: de opslag antwoordde met de fout $($log.Code) (de blob bestaat niet of is niet te lezen)"
        }
        else {
            & $add 'Seriele log' 'leeg: Azure gaf geen tekst'
        }
        & $add 'Screenshot' $(if ($null -eq $evidence.Screenshot) { "NIET gelezen: $(if ($evidence.UriNote) { $evidence.UriNote } else { 'geen antwoord' })" } else { "$(Get-BootBlobStateText -Facts $evidence.Screenshot); de inhoud is niet gelezen" })
        if ($null -ne $evidence.Serial -and $evidence.Serial.State -eq 'present' -and $null -ne $evidence.Serial.AgeMinutes) {
            & $add 'Seriele log, laatst gewijzigd' "$($evidence.Serial.AgeMinutes) minuten voor deze lezing (klok van de runner)"
        }
        $lines.Add('')
        if ($null -ne $log -and $log.State -eq 'present' -and @($log.Tail).Count -gt 0) {
            $lines.Add("Staart van de seriele log (gemaskeerd, de laatste $(@($log.Tail).Count) van $($log.LineCount) regels, elke regel ingekort):")
            $lines.Add('')
            foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($log.Tail))) { $lines.Add($line) }
            $lines.Add('')
        }
    }
    $lines.Add('- Wat dit zegt: alleen wat Azure zonder de VM-agent weet. Of de VM na een gehandhaafde ronde WEL opstart (alleen de agent of een extensie is geblokkeerd) of NIET (een stuurprogramma is geblokkeerd), volgt hier NIET zeker uit: de seriele log van een Windows-VM is meestal alleen de uitvoer van SAC, het aantal keren dat ze SAC-start meldt is hooguit een aanwijzing voor het aantal keren dat Windows opstartte (NIET gemeten of dat klopt), en van het screenshot is alleen vastgesteld dat het er is en hoe oud het is, niet wat erop staat. De agentstatus uit de instance view kan ouder zijn dan de werkelijke toestand van de gast.')
    $lines.Add('- NIET gemeten: de uitvoer van `az vm boot-diagnostics get-boot-log` bij beheerde opslag op een echte VM (de vorm van de tekst, of de log van een Windows-VM iets meer bevat dan SAC), en of de HEAD-aanvraag op het leesadres van de runner af werkt; wat niet gelezen is, staat hierboven als NIET gelezen met de reden.')
    $lines.Add('')
    return @($lines)
}
