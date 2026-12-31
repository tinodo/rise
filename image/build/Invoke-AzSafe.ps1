Set-StrictMode -Version Latest

# Dit is de enige plek in de repository waar `az` wordt aangeroepen. Elke andere stap gebruikt Invoke-AzSafe.
# De helper geeft altijd --subscription mee en drukt nooit ruwe uitvoer af. Van een foutmelding toont ze alleen foutcodes van een
# toegestane lijst, rolacties en een paar vaste eigenschappen (zie Get-AzSafeErrorInfo), nooit de tekst zelf. Elke GUID wordt <id>.

$script:GuidBody = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$script:GuidPattern = '(?i)' + $script:GuidBody
$script:BareGuidPattern = '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])'
$script:AzRunner = $null
$script:AzSafeRoleActions = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:AzSafeSecrets = [System.Collections.Generic.List[string]]::new()

# Alleen deze opdrachten zijn nodig voor de image-keten. Alles anders weigert de helper. Sloten (lock) mag de keten alleen
# lezen. Een slot maken of verwijderen, een rol maken of toewijzen en een provider registreren staat er bewust niet op.
# Bij uitrollen mogen alleen create, show en validate in een resource group. validate maakt niets: het controleert het sjabloon
# vooraf. Een uitrol verwijderen of annuleren, what-if en uitrollen op een ander niveau (subscription, tenant) staan er niet op.
# De bouwmethode vm (zie VmBuild.Lib.ps1) voegt toe: een versie in een gallery maken (sig image-version create), de exacte versie
# van een Marketplace-image lezen (vm image show), de bouw-VM stilleggen en generaliseren (vm deallocate, vm generalize),
# Run Command met een inline script (vm run-command create, show en delete) en de extensies op de bouw-VM lezen en verwijderen
# (vm extension list en delete). Een VM maken, starten of wijzigen en een extensie zetten kan niet: dat gaat alleen via een uitrol.
# De features van een image-definitie mag de pipeline alleen lezen, met een az rest-GET op precies die definitie (Test-AzSafeRestRead): een definitie maken, wijzigen of verwijderen gaat alleen via de uitrol van
# gallery.bicep. `sig image-definition show` staat er bewust niet op: de CLI laat startsAtVersion van een feature weg (gemeten op 30 december 2026) en een uitrol die op die lezing steunt, wist de startversie van NVMe.
# De teststap leest van een VM die niet meer antwoordt de seriele log en de leesadressen van de beheerde boot diagnostics (vm boot-diagnostics get-boot-log en get-boot-log-uris, BootEvidence.Lib.ps1);
# boot diagnostics aan- of uitzetten (enable en disable) staat er niet op.
$script:AllowedAzCommands = @(
    '^group (create|delete|exists|list|show|wait)$',
    '^deployment group (create|show|validate)$',
    '^image builder (run|show|show-runs|cancel|delete|list)$',
    '^sig image-version (create|list|show|update)$',
    '^resource list$',
    '^provider show$',
    '^monitor activity-log list$',
    '^lock list$',
    '^vm (get-instance-view|restart|delete|list|deallocate|generalize)$',
    '^vm boot-diagnostics (get-boot-log|get-boot-log-uris)$',
    '^vm image show$',
    '^vm run-command (invoke|create|show|delete)$',
    '^vm extension (list|delete)$',
    # Alleen voor het legen van de vaste bouwgroep (Clear-AzBuildResourceGroup): verwijderen, niets anders.
    '^disk delete$',
    '^network (nic|vnet|public-ip|nsg) delete$',
    '^network nat gateway delete$'
)

# De controle (mode check) leest en valideert alleen. Zolang Enable-AzSafeCheckOnly aan staat, weigert de helper elke opdracht die niet
# op deze lijst staat, ook als hij op de lijst hierboven staat: een opdracht die iets maakt, wijzigt, verwijdert of uitvoert kan dan niet.
$script:CheckOnlyAzCommands = @(
    '^group (exists|list|show)$',
    '^deployment group (show|validate)$',
    '^image builder (show|show-runs|list)$',
    '^sig image-version (list|show)$',
    '^resource list$',
    '^provider show$',
    '^monitor activity-log list$',
    '^lock list$',
    '^vm (get-instance-view|list)$',
    '^vm image show$'
)
$script:AzSafeCheckOnly = $false

# De enige az rest-aanroep van de keten: een GET op de definitie van een image in een gallery (Gallery Images - Get, API 2026-03-03; dezelfde API-versie als gallery.bicep). De URL heeft een vaste vorm met de
# plaatshouder {subscriptionId}, die Invoke-AzSafe invult met het abonnement van de aanroep. Elke andere methode, URL of optie (--body, --headers, --output-file, --resource, een tweede --url, een afkorting als -m)
# wordt geweigerd, ook een GET op een andere resource. Het eerste teken van elk deel van de naam is een letter of cijfer, zodat een pad niet uit de definitie kan klimmen.
$script:AzRestGalleryImageUrlPattern = '^https://management\.azure\.com/subscriptions/\{subscriptionId\}/resourceGroups/[A-Za-z0-9][A-Za-z0-9._-]{0,89}/providers/Microsoft\.Compute/galleries/[A-Za-z0-9][A-Za-z0-9._-]{0,79}/images/[A-Za-z0-9][A-Za-z0-9._-]{0,79}\?api-version=2026-03-03\z'

function ConvertTo-SafeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }
    $safe = $Text
    foreach ($secret in $script:AzSafeSecrets) {
        $safe = $safe.Replace($secret, '<geheim>')
        $escaped = [Uri]::EscapeDataString($secret)
        if ($escaped -cne $secret) {
            $safe = $safe.Replace($escaped, '<geheim>')
        }
        $json = (ConvertTo-Json -InputObject $secret -Compress).Trim('"')
        if ($json -cne $secret) {
            $safe = $safe.Replace($json, '<geheim>')
        }
    }
    $safe = [regex]::Replace($safe, $script:GuidPattern, '<id>')
    return [regex]::Replace($safe, $script:BareGuidPattern, '<id>')
}

# Een geheim dat de pipeline zelf maakt (zoals het beheerderswachtwoord van een test-VM) moet vóór het gebruik hier staan.
# Daarna vervangt ConvertTo-SafeText het in elke tekst door <geheim>, ook in de vorm met JSON- of URL-tekens.
function Register-AzSafeSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    if ($Value.Length -lt 8) {
        throw 'Een geheim van minder dan 8 tekens is te kort om veilig weg te lakken.'
    }
    if (-not $script:AzSafeSecrets.Contains($Value)) {
        $script:AzSafeSecrets.Add($Value)
    }
}

function Clear-AzSafeSecret {
    [CmdletBinding()]
    param()

    $script:AzSafeSecrets.Clear()
}

function Get-RoleActionsFromText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text) -or
        $Text -notmatch '(?i)AuthorizationFailed|does not have authorization|not authorized|LinkedAuthorizationFailed') {
        return @()
    }
    $found = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($match in [regex]::Matches($Text, 'Microsoft\.[A-Za-z0-9]+(?:/[A-Za-z0-9*]+)+')) {
        [void] $found.Add($match.Value)
    }
    return @($found)
}

function Get-AzSafeRoleAction {
    [CmdletBinding()]
    param()

    return @($script:AzSafeRoleActions)
}

function Add-AzSafeRoleActionFromText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    foreach ($action in @(Get-RoleActionsFromText -Text $Text)) {
        [void] $script:AzSafeRoleActions.Add($action)
    }
}

# --- Wat de pipeline van een melding van Azure laat zien ---
#
# De tekst van een foutmelding, een tag of een regel in het activiteitenlogboek is vrije tekst: namen van het subscription, de tenant,
# beleid en resources, e-mailadressen, paden. Een filter dat ID's vervangt, beschermt daar niet tegen, en de uitvoer van deze
# pipeline staat in het log van een publieke repository. De pipeline toont daarom nooit de tekst van Azure. Ze leest er alleen uit:
#   - foutcodes die op de lijst $script:KnownAzureErrorCodes staan, en Entra-foutnummers (AADSTS en cijfers);
#   - de namen van rolacties (Microsoft.Compute/virtualMachines/write), alleen bij een weigering;
#   - een paar eigenschappen van het sjabloon in een vaste vorm (de naam van een onbekende eigenschap en het pad ernaartoe);
#   - een soort fout die de pipeline zelf afleidt (Timeout, ConnectionError, ...).
# Een code die niet op de lijst staat, wordt alleen geteld. Is een code nodig voor een diagnose, dan komt hij op de lijst, met een test.
# De eerste groep staat in Learn (Troubleshoot common Azure deployment errors); de tweede zijn gebruikelijke codes van Azure
# Resource Manager, Compute en Network die de keten kan tegenkomen. Geen enkele code uit deze lijst is een aanname over de tekst.
$script:KnownAzureErrorCodes = @(
    # Learn: common deployment errors
    'AccountNameInvalid', 'AccountPropertyCannotBeSet', 'AllocationFailed', 'AnotherOperationInProgress', 'AuthorizationFailed',
    'BadRequest', 'Conflict', 'DeploymentActiveAndUneditable', 'DeploymentFailed', 'DeploymentFailedCleanUp', 'DeploymentJobSizeExceeded',
    'DeploymentNameInvalidCharacters', 'DeploymentNameLengthLimitExceeded', 'DeploymentQuotaExceeded', 'DnsRecordInUse', 'ImageNotFound',
    'InaccessibleImage', 'InternalServerError', 'InUseSubnetCannotBeDeleted', 'InvalidAuthenticationTokenTenant', 'InvalidContentLink',
    'InvalidDeploymentLocation', 'InvalidParameter', 'InvalidRequestContent', 'InvalidRequestFormat', 'InvalidResourceLocation',
    'InvalidResourceNamespace', 'InvalidResourceReference', 'InvalidResourceType', 'InvalidSubscriptionRegistrationState',
    'InvalidTemplateCircularDependency', 'JobSizeExceeded', 'LinkedAuthorizationFailed', 'LinkedInvalidPropertyId', 'LocationRequired',
    'MismatchingResourceSegments', 'MissingRegistrationForLocation', 'MissingSubscriptionRegistration', 'NoRegisteredProviderFound',
    'NotFound', 'OperationNotAllowed', 'OperationNotAllowedOnVMImageAsVMsBeingProvisioned', 'ParentResourceNotFound', 'PasswordTooLong',
    'PrivateIPAddressInReservedRange', 'PrivateIPAddressNotInSubnet', 'PropertyChangeNotAllowed', 'PublicIPCountLimitReached',
    'RegionDoesNotAllowProvisioning', 'RequestDisallowedByPolicy', 'ReservedResourceName', 'ResourceGroupBeingDeleted', 'ResourceGroupNotFound',
    'ResourceNotFound', 'ResourceQuotaExceeded', 'SkuNotAvailable', 'StorageAccountInAnotherResourceGroup', 'StorageAccountNotFound',
    'SubnetIsFull', 'SubnetsNotInSameVnet', 'SubscriptionNotFound', 'SubscriptionNotRegistered', 'SubscriptionRequestsThrottled',
    'TemplateResourceCircularDependency', 'TooManyTargetResourceGroups',
    # Gebruikelijke codes van Resource Manager, Compute en Network
    'BadGateway', 'ExpiredAuthenticationToken', 'Forbidden', 'GatewayTimeout', 'InvalidAuthenticationToken', 'InvalidTemplate',
    'InvalidTemplateDeployment', 'NotImplemented', 'OSProvisioningTimedOut', 'OverconstrainedAllocationRequest', 'QuotaExceeded',
    'RequestTimeout', 'ResourceDeploymentFailure', 'ScopeLocked', 'ServiceUnavailable', 'TooManyRequests', 'Unauthorized',
    'VMExtensionProvisioningError', 'VMExtensionProvisioningTimeout', 'ZonalAllocationFailed'
)
$script:KnownAzureErrorCodeSet = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($knownCode in $script:KnownAzureErrorCodes) {
    $script:KnownAzureErrorCodeSet[$knownCode] = $knownCode
}

# Waar een foutcode in de tekst staat: "ERROR: (Code) tekst", een regel "Code: Naam" en "code": "Naam" in JSON (ook met aanhalingstekens
# die zelf zijn ontsnapt, zoals in het statusbericht van het activiteitenlogboek).
$script:AzureErrorCodePatterns = @(
    '(?m)^\s*(?:ERROR:\s*)?\((?<c>[A-Za-z][A-Za-z0-9_.]{2,80})\)(?=\s)',
    '(?mi)^\s*Code:\s*(?<c>[A-Za-z][A-Za-z0-9_.]{2,80})\s*$',
    '\\?"(?:code|errorCode|provisioningErrorCode)\\?"\s*:\s*\\?"(?<c>[A-Za-z][A-Za-z0-9_.]{2,80})\\?"'
)

# Eigenschappen van het sjabloon die een melding noemt. Elke vorm laat alleen groepen met een vaste, korte vorm door: een naam van een
# eigenschap, een type, een pad, een regel en een kolom. Wat de pipeline niet zo herkent, blijft weg.
$script:AzureFactPatterns = @(
    @{ Pattern = "Could not find member '(?<member>[A-Za-z][A-Za-z0-9_]{0,60})' on object of type '(?<type>[A-Za-z][A-Za-z0-9_.]{0,80})'"; Format = "onbekende eigenschap '{member}' op type '{type}'" },
    @{ Pattern = "Path '(?<path>[A-Za-z0-9_.\[\]-]{1,120})', line (?<line>[0-9]{1,6}), position (?<position>[0-9]{1,6})"; Format = "pad '{path}', regel {line}, positie {position}" },
    @{ Pattern = "language expression property '(?<property>[A-Za-z][A-Za-z0-9_]{0,60})' doesn't exist"; Format = "eigenschap '{property}' bestaat niet in een expressie" },
    @{ Pattern = "(?:in|at) line '(?<line>[0-9]{1,6})' and column '(?<column>[0-9]{1,6})'"; Format = 'regel {line}, kolom {column}' },
    @{ Pattern = '(?<status>[45][0-9]{2}) (?:Client|Server) Error'; Format = 'HTTP-status {status}' }
)

# Een soort fout die de pipeline zelf herkent. De naam is van de pipeline; de tekst van Azure komt er niet in terug.
$script:AzureErrorKindPatterns = [ordered]@{
    Timeout = '(?i)\btimed out\b|\bRequestTimeout\b|ReadTimeout|ConnectTimeout'
    ConnectionError = '(?i)Connection aborted|Max retries exceeded|ConnectionError|Connection reset|Failed to establish a new connection|getaddrinfo failed'
    ValidationNotSupported = '(?i)\bValidationNotSupported\b|does not support validation|validation is not supported'
    CliInternalError = '(?i)The command failed with an unexpected error|Traceback \(most recent call last\)'
}

# Wat er van een tekst van Azure te lezen is, en een samenvatting die de pipeline mag tonen (Summary). Codes zijn de codes van de
# lijst, Unlisted telt de andere, Actions zijn rolacties, Facts de eigenschappen van het sjabloon en Kinds de soorten fouten.
function Get-AzSafeErrorInfo {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $codes = [System.Collections.Generic.List[string]]::new()
    $unlisted = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $facts = [System.Collections.Generic.List[string]]::new()
    $kinds = [System.Collections.Generic.List[string]]::new()
    $actions = @()
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($pattern in $script:AzureErrorCodePatterns) {
            foreach ($match in [regex]::Matches($Text, $pattern)) {
                $candidate = $match.Groups['c'].Value
                if ($script:KnownAzureErrorCodeSet.ContainsKey($candidate)) {
                    $canonical = $script:KnownAzureErrorCodeSet[$candidate]
                    if (-not $codes.Contains($canonical)) { $codes.Add($canonical) }
                }
                else {
                    [void] $unlisted.Add($candidate)
                }
            }
        }
        foreach ($match in [regex]::Matches($Text, '\bAADSTS(?<n>[0-9]{4,7})\b')) {
            $number = 'AADSTS' + $match.Groups['n'].Value
            if (-not $codes.Contains($number)) { $codes.Add($number) }
        }
        # Een code van de lijst die ergens in de tekst staat, ook zonder een van de vormen hierboven (de melding van Image Builder heeft
        # geen vaste vorm). Alleen een code van meer dan een woord telt (BadRequest, niet Conflict), zodat een gewoon woord geen code is.
        foreach ($match in [regex]::Matches($Text, '(?<![A-Za-z0-9_])[A-Z][A-Za-z0-9]{4,80}(?![A-Za-z0-9_])')) {
            $token = $match.Value
            if ($token -cmatch '[a-z0-9][A-Z]' -and $script:KnownAzureErrorCodeSet.ContainsKey($token) -and $script:KnownAzureErrorCodeSet[$token] -ceq $token) {
                if (-not $codes.Contains($token)) { $codes.Add($token) }
            }
        }
        foreach ($fact in $script:AzureFactPatterns) {
            $regex = [regex]::new($fact.Pattern)
            foreach ($match in $regex.Matches($Text)) {
                $line = [string] $fact.Format
                foreach ($groupName in $regex.GetGroupNames()) {
                    if ($groupName -cmatch '^[a-z]+$') {
                        $line = $line.Replace('{' + $groupName + '}', $match.Groups[$groupName].Value)
                    }
                }
                if (-not $facts.Contains($line) -and $facts.Count -lt 6) { $facts.Add($line) }
            }
        }
        foreach ($kind in $script:AzureErrorKindPatterns.Keys) {
            if ($Text -match $script:AzureErrorKindPatterns[$kind]) { $kinds.Add($kind) }
        }
        $actions = @(Get-RoleActionsFromText -Text $Text | Select-Object -First 10)
    }

    $parts = [System.Collections.Generic.List[string]]::new()
    if ($codes.Count -gt 0) { $parts.Add("foutcode(s): $($codes -join ', ')") }
    if ($actions.Count -gt 0) { $parts.Add("geweigerde actie(s): $($actions -join ', ')") }
    foreach ($fact in $facts) { $parts.Add($fact) }
    if ($kinds.Count -gt 0) { $parts.Add("soort fout: $($kinds -join ', ')") }
    if ($unlisted.Count -gt 0) { $parts.Add("$($unlisted.Count) andere foutcode(s) niet getoond") }
    $summary = if ([string]::IsNullOrWhiteSpace($Text)) {
        ''
    }
    elseif ($parts.Count -eq 0) {
        'geen foutcode uit de toegestane lijst (de tekst van Azure wordt bewust niet getoond)'
    }
    else {
        $parts -join '; '
    }
    return [pscustomobject]@{
        Codes = @($codes)
        Unlisted = $unlisted.Count
        Actions = @($actions)
        Facts = @($facts)
        Kinds = @($kinds)
        Recognized = ($codes.Count + $actions.Count + $facts.Count + $kinds.Count + $unlisted.Count) -gt 0
        Summary = (ConvertTo-SafeText -Text $summary)
    }
}

# De samenvatting van een melding van een dienst die geen az-fout is (de melding van de laatste run van Image Builder, het statusbericht
# in het activiteitenlogboek), plus de namen van de eigen stappen die de melding noemt. De namen komen van de pipeline zelf (KnownName).
function Get-AzSafeMessageSummary {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [string[]] $KnownName = @()
    )

    $info = Get-AzSafeErrorInfo -Text $Text
    $named = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        foreach ($name in @($KnownName | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]{1,63}$' } | Select-Object -Unique)) {
            if ($Text -match ('(?i)(?<![A-Za-z0-9_-])' + [regex]::Escape($name) + '(?![A-Za-z0-9_-])')) { $named.Add($name) }
        }
    }
    if ($named.Count -eq 0) {
        return $info.Summary
    }
    $stepText = "genoemde stap(pen): $($named -join ', ')"
    if (-not $info.Recognized) {
        return $stepText
    }
    return "$($info.Summary); $stepText"
}

function Reset-AzSafeState {
    [CmdletBinding()]
    param()

    $script:AzSafeRoleActions.Clear()
    $script:AzSafeSecrets.Clear()
    $script:AzSafeCheckOnly = $false
}

function Enable-AzSafeCheckOnly {
    [CmdletBinding()]
    param()

    $script:AzSafeCheckOnly = $true
}

function Disable-AzSafeCheckOnly {
    [CmdletBinding()]
    param()

    $script:AzSafeCheckOnly = $false
}

function Set-AzSafeRunner {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [scriptblock] $Runner
    )

    $script:AzRunner = $Runner
}

function Invoke-AzProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        # Meer dan 0: een tijdslimiet in seconden (Invoke-AzProcessWithLimit). Zonder limiet blijft de aanroep zoals hij was.
        [int] $TimeoutSeconds = 0
    )

    if ($TimeoutSeconds -gt 0) {
        return (Invoke-AzProcessWithLimit -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds)
    }
    $previous = $ErrorActionPreference
    $output = @()
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& az @Arguments 2>&1)
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $exitVariable = Get-Variable -Scope Global -Name LASTEXITCODE -ErrorAction SilentlyContinue
    $exitCode = if ($null -eq $exitVariable) { 0 } else { [int] $exitVariable.Value }

    $stdout = [System.Collections.Generic.List[string]]::new()
    $stderr = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $output) {
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $stderr.Add([string] $item)
        }
        else {
            $stdout.Add([string] $item)
        }
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        StdOut = @($stdout)
        StdErr = @($stderr)
        TimedOut = $false
    }
}

# Een az-aanroep als eigen proces met een tijdslimiet. Een Run Command op een VM waarvan de Azure VM-agent niet meer antwoordt, kan veel langer duren dan de pipeline
# wil wachten (en az heeft er zelf geen tijdslimiet voor): na de limiet stopt de pipeline het proces met zijn kindprocessen (az.cmd start python) en is de aanroep
# mislukt met afsluitcode 124 en een melding van het soort Timeout. Wat Azure daarna met de opdracht doet, blijft aan Azure. De argumenten gaan als lijst naar het proces,
# zoals PowerShell ze zelf zou doorgeven; de uitvoer wordt gedecodeerd zoals PowerShell dat bij een opdracht doet.
function Invoke-AzProcessWithLimit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds
    )

    $command = Get-Command -Name az -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        return [pscustomobject]@{ ExitCode = 127; StdOut = @(); StdErr = @('ERROR: az is niet gevonden op het pad'); TimedOut = $false }
    }
    $info = [System.Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $command.Source
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.StandardOutputEncoding = [Console]::OutputEncoding
    $info.StandardErrorEncoding = [Console]::OutputEncoding
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        [void] $process.Start()
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()
        $finished = $process.WaitForExit([int] ($TimeoutSeconds * 1000))
        if (-not $finished) {
            try { $process.Kill($true) } catch { $null = $_ }
            [void] $process.WaitForExit(10000)
        }
        # Een kindproces dat de uitvoer openhoudt, laat de lezers hangen: na een korte wacht telt wat er is.
        [void] [System.Threading.Tasks.Task]::WaitAll(@($outTask, $errTask), 5000)
        $out = if ($outTask.IsCompleted) { $outTask.Result } else { '' }
        $err = if ($errTask.IsCompleted) { $errTask.Result } else { '' }
        $stdout = @($out -split "`r?`n")
        $stderr = @($err -split "`r?`n")
        if ($stdout.Count -gt 0 -and $stdout[$stdout.Count - 1] -eq '') { $stdout = @($stdout | Select-Object -First ($stdout.Count - 1)) }
        if ($stderr.Count -gt 0 -and $stderr[$stderr.Count - 1] -eq '') { $stderr = @($stderr | Select-Object -First ($stderr.Count - 1)) }
        if (-not $finished) {
            $stderr = @($stderr) + "ERROR: timed out: de pipeline brak de az-opdracht af na $TimeoutSeconds seconden (tijdslimiet van de pipeline)"
            return [pscustomobject]@{ ExitCode = 124; StdOut = @($stdout); StdErr = @($stderr); TimedOut = $true }
        }
        return [pscustomobject]@{ ExitCode = [int] $process.ExitCode; StdOut = @($stdout); StdErr = @($stderr); TimedOut = $false }
    }
    finally {
        $process.Dispose()
    }
}

function Test-AzSafeRestRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments
    )

    # rest, dan paren van een optie en zijn waarde: --method get en --url zijn verplicht, --output json mag erbij, elke optie hoogstens een keer en niets anders.
    if ($Arguments.Count -lt 5 -or $Arguments.Count -gt 7 -or ($Arguments.Count % 2) -eq 0 -or $Arguments[0] -cne 'rest') {
        return $false
    }
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    for ($i = 1; $i -lt $Arguments.Count; $i += 2) {
        $value = $Arguments[$i + 1]
        if (-not $seen.Add($Arguments[$i])) {
            return $false
        }
        $valid = switch -CaseSensitive ($Arguments[$i]) {
            '--method' { $value -ceq 'get' }
            '--url' { $value -match $script:AzRestGalleryImageUrlPattern }
            '--output' { $value -ceq 'json' }
            default { $false }
        }
        if (-not $valid) {
            return $false
        }
    }
    return ($seen.Contains('--method') -and $seen.Contains('--url'))
}

function Test-AzSafeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [switch] $CheckOnly
    )

    # az rest is een opdracht van een woord en staat niet in de lijsten hieronder: alleen de ene GET van Test-AzSafeRestRead, en niet in mode check.
    if ($Arguments.Count -gt 0 -and $Arguments[0] -ceq 'rest') {
        return ((-not $CheckOnly) -and (Test-AzSafeRestRead -Arguments $Arguments))
    }

    # Alleen de woorden vóór de eerste optie vormen de opdracht. Zo kan een waarde achter een optie (--name list)
    # nooit voor een deel van de opdracht doorgaan.
    $words = [System.Collections.Generic.List[string]]::new()
    foreach ($argument in $Arguments) {
        if ($argument -like '-*') {
            break
        }
        $words.Add($argument)
        if ($words.Count -ge 4) {
            break
        }
    }
    $patterns = if ($CheckOnly) { $script:CheckOnlyAzCommands } else { $script:AllowedAzCommands }
    foreach ($length in 2, 3, 4) {
        if ($words.Count -ge $length) {
            $command = ($words | Select-Object -First $length) -join ' '
            foreach ($pattern in $patterns) {
                if ($command -match $pattern) {
                    return $true
                }
            }
        }
    }
    return $false
}

function Invoke-AzSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID,

        [string] $Description,

        [switch] $AllowFailure,

        [switch] $Quiet,

        # Alleen voor een aanroep die kan blijven hangen (Run Command op een test-VM): na zoveel seconden stopt de pipeline az (Invoke-AzProcessWithLimit). 0 is geen limiet.
        [int] $TimeoutSeconds = 0
    )

    if ($SubscriptionId -notmatch ('(?i)^' + $script:GuidBody + '$')) {
        throw 'AZURE_SUBSCRIPTION_ID ontbreekt of is geen GUID. Een az-aanroep zonder --subscription is niet toegestaan.'
    }
    if ($Arguments.Count -eq 0 -or $Arguments[0] -like '-*') {
        throw 'Een az-aanroep begint met een opdracht.'
    }
    if ($Arguments -contains '--subscription' -or $Arguments -contains '-s') {
        throw 'Geef --subscription niet mee: Invoke-AzSafe voegt het zelf toe.'
    }
    if ($Arguments[0] -in @('login', 'logout', 'account')) {
        throw 'Aanmelden en het standaard-subscription wijzigen horen niet bij de pipeline: de aanmelding doet azure/login.'
    }
    if (-not (Test-AzSafeCommand -Arguments $Arguments)) {
        throw "Deze az-opdracht staat niet op de lijst van Invoke-AzSafe: $(@($Arguments | Select-Object -First 3) -join ' ')"
    }
    if ($script:AzSafeCheckOnly -and -not (Test-AzSafeCommand -Arguments $Arguments -CheckOnly)) {
        throw "De controle leest en valideert alleen. Deze az-opdracht maakt of wijzigt mogelijk iets en is daarom geweigerd: $(@($Arguments | Select-Object -First 3) -join ' ')"
    }

    $label = if ([string]::IsNullOrWhiteSpace($Description)) {
        'az ' + (@($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3) -join ' ')
    }
    else {
        $Description
    }
    $finalArguments = @($Arguments) + @('--subscription', $SubscriptionId, '--only-show-errors')
    if ($Arguments[0] -ceq 'rest') {
        # De plaatshouder is gecontroleerd (Test-AzSafeRestRead). De helptekst van az rest zegt dat az hem invult met het abonnement van `az account set`: de pipeline vult hem hier zelf in met dat van de aanroep,
        # zodat de URL en --subscription hetzelfde zeggen en de aanroep niet van de standaard van de runner afhangt.
        $finalArguments = @($Arguments | ForEach-Object { $_.Replace('{subscriptionId}', $SubscriptionId) }) + @('--subscription', $SubscriptionId, '--only-show-errors')
    }

    $result = if ($null -ne $script:AzRunner) {
        & $script:AzRunner $finalArguments
    }
    else {
        Invoke-AzProcess -Arguments $finalArguments -TimeoutSeconds $TimeoutSeconds
    }
    $timedOut = $false
    if ($null -ne $result.PSObject.Properties['TimedOut']) { $timedOut = [bool] $result.TimedOut }

    $raw = (@($result.StdOut) -join [Environment]::NewLine).Trim()
    $errorText = (@($result.StdErr) -join [Environment]::NewLine).Trim()
    $success = [int] $result.ExitCode -eq 0
    $combined = if ($errorText) { $raw + [Environment]::NewLine + $errorText } else { $raw }

    Add-AzSafeRoleActionFromText -Text $combined

    # De tekst van Azure zelf gaat nooit naar het log of de samenvatting: alleen wat Get-AzSafeErrorInfo er veilig uit leest.
    $errorInfo = Get-AzSafeErrorInfo -Text $(if ($success) { $null } else { $combined })
    $safeError = $errorInfo.Summary
    $notFound = -not $success -and $combined -match '(?i)ResourceNotFound|ResourceGroupNotFound|ParentResourceNotFound|could not be found|\(NotFound\)'
    $authorizationFailure = -not $success -and $combined -match '(?i)AuthorizationFailed|does not have authorization|not authorized'

    if (-not $Quiet) {
        Write-Host "az: $label"
        if (-not $success) {
            Write-Host "fout: $(if ($safeError) { $safeError } else { 'exitcode ' + $result.ExitCode + ', zonder melding' })"
        }
    }
    if (-not $success -and -not $AllowFailure) {
        throw "De az-opdracht is mislukt: $label (exitcode $($result.ExitCode))$(if ($safeError) { ': ' + $safeError } else { '.' })"
    }

    return [pscustomobject]@{
        Success = $success
        ExitCode = [int] $result.ExitCode
        Raw = $raw
        SafeError = $safeError
        ErrorInfo = $errorInfo
        NotFound = $notFound
        AuthorizationFailure = $authorizationFailure
        TimedOut = $timedOut
    }
}

function ConvertFrom-AzJson {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return $null
    }
    try {
        return ($Raw | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        throw 'Het antwoord van az is geen geldige JSON.'
    }
}
