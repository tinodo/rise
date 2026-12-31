Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

# Azure-stappen die de build en het opruimen delen. Elke aanroep van az loopt via Invoke-AzSafe.

# De validaties van deze run, in de volgorde waarin ze draaiden. De orchestrator zet ze in de samenvatting.
$script:DeploymentValidations = [System.Collections.Generic.List[object]]::new()

# Alleen deze signalen maken van een mislukte validatie een waarschuwing: de validatie zelf kon niet draaien. De identiteit mag de actie
# voor de validatie niet uitvoeren, de dienst is niet bereikbaar of overbelast, of de dienst meldt dat validatie niet wordt ondersteund.
# Elke andere fout is een fout in het sjabloon of de parameters en stopt de run voordat er iets is gemaakt. De signalen zijn foutcodes,
# rolacties en soorten fouten die Get-AzSafeErrorInfo uit de melding leest, niet de tekst van de melding. Welke melding Azure in het echt
# geeft als validatie niet kan, is niet vastgesteld: deze lijst is een aanname.
$script:ValidationUnavailableCodes = @('ServiceUnavailable', 'InternalServerError', 'GatewayTimeout', 'RequestTimeout', 'TooManyRequests', 'NotImplemented', 'BadGateway')
$script:ValidationUnavailableKinds = @('ValidationNotSupported', 'Timeout', 'ConnectionError')
$script:ValidationUnavailableActions = @('Microsoft.Resources/deployments/validate/action')

function Write-SafeLine {
    param([string] $Text)
    Write-Host (ConvertTo-SafeText -Text $Text)
}

# Een tekst van een regel, zonder ID's en ingekort, voor een melding of de samenvatting.
function Get-ShortText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $MaxLength = 200
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }
    $flat = ([regex]::Replace((ConvertTo-SafeText -Text $Text), '\s+', ' ')).Trim()
    if ($flat.Length -gt $MaxLength) {
        return $flat.Substring(0, $MaxLength) + ' ...'
    }
    return $flat
}

# Het antwoord van een leesaanroep die 'bestaat niet' mag zeggen omdat de run nog niets heeft gemaakt (de gallery of de definitie van de eerste run). Gelukt geeft $true,
# ResourceNotFound geeft $false, elke andere fout geeft dezelfde fout als Invoke-AzSafe zonder -AllowFailure. De aanroep zelf staat bij de aanroeper, zodat de test van de az-vlaggen hem ziet.
function Assert-AzReadAnswer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Answer,

        [Parameter(Mandatory)]
        [string] $Description
    )

    if ($Answer.Success) {
        return $true
    }
    if ($Answer.NotFound) {
        return $false
    }
    throw "De az-opdracht is mislukt: $Description (exitcode $($Answer.ExitCode))$(if ($Answer.SafeError) { ': ' + $Answer.SafeError } else { '.' })"
}

# Alleen lezen: de feature DiskControllerTypes van de definitie zoals ze nu in de gallery staat, voordat de run de gallery uitrolt. $null als de gallery, de definitie of de feature er niet is (de eerste run).
# De lezing is een GET op de definitie (az rest, Gallery Images - Get, API 2026-03-03, zoals gallery.bicep) en niet `az sig image-definition show`: de CLI vraagt de definitie met een oudere API-versie en laat
# startsAtVersion van een feature weg (gemeten op 30 december 2026, na run 52612572441), en een uitrol die op die lezing steunt, wist de startversie van NVMe. Elke andere fout dan 'bestaat niet' stopt de run,
# en ook een antwoord dat niet de definitie is: zonder te weten wat er staat kan de pipeline niets behouden, en Azure weigert een uitrol die een feature weglaat.
$script:GalleryImageApiVersion = '2026-03-03'

function Get-LiveDiskControllerFeature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Gallery,

        [Parameter(Mandatory)]
        [string] $ImageDefinition
    )

    $description = "features van de definitie in gallery $Gallery lezen"
    # {subscriptionId} vult Invoke-AzSafe in.
    $url = "https://management.azure.com/subscriptions/{subscriptionId}/resourceGroups/$ResourceGroup/providers/Microsoft.Compute/galleries/$Gallery/images/${ImageDefinition}?api-version=$script:GalleryImageApiVersion"
    $answer = Invoke-AzSafe -Arguments @('rest', '--method', 'get', '--url', $url, '--output', 'json') -AllowFailure -Quiet -Description $description
    if (-not (Assert-AzReadAnswer -Answer $answer -Description $description)) {
        return $null
    }
    $definition = ConvertFrom-AzJson -Raw $answer.Raw
    $properties = Get-OptionalProperty -InputObject $definition -Name 'properties'
    if ($null -eq $properties -or [string] (Get-OptionalProperty -InputObject $definition -Name 'name' -Default '') -ine $ImageDefinition) {
        throw "De az-opdracht gaf voor gallery $Gallery niet de definitie $ImageDefinition terug (geen properties of een andere naam): de pipeline weet niet wat ze moet behouden. Er is niets gemaakt."
    }
    return (ConvertTo-DiskControllerFeatureState -Features (Get-OptionalProperty -InputObject $properties -Name 'features'))
}

# De tags die de pipeline toont, met een vaste lijst van namen: de eigen tags van het project en de tags die Image Builder op zijn
# staging-groep zet. Een andere tag kan van beleid of van iemand anders komen en wordt alleen geteld. Een waarde die niet de vorm van
# een korte, gewone waarde heeft, wordt niet getoond (zie Get-SafeTagValue).
$script:ShownTagNames = @(
    'rise-owner', 'rise-purpose', 'rise-run', 'rise-created-utc', 'rise-commit', 'rise-image-version', 'rise-windows', 'rise-source-version',
    'workload', 'delete-after', 'createdBy', 'imageTemplateName', 'imageTemplateResourceGroupName')

function ConvertTo-TagText {
    param([AllowNull()] [object] $Tags)

    if ($null -eq $Tags) { return 'geen' }
    $properties = @($Tags.PSObject.Properties)
    if ($properties.Count -eq 0) { return 'geen' }
    $shown = [System.Collections.Generic.List[string]]::new()
    $other = 0
    foreach ($property in $properties) {
        if ($script:ShownTagNames -contains $property.Name) {
            $shown.Add("$($property.Name)=$(Get-SafeTagValue -Value ([string] $property.Value))")
        }
        else {
            $other++
        }
    }
    if ($other -gt 0) { $shown.Add("$other andere tag(s), niet getoond") }
    return ($shown -join ', ')
}

# Een naam van een object in Azure (een slot, een staging-groep) die de pipeline toont: alleen de vorm van een naam, geen tekst met
# spaties of bijzondere tekens. Elke andere naam is vrije tekst van iemand anders.
function Get-SafeName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value,

        [int] $MaxLength = 90
    )

    if ([string]::IsNullOrEmpty($Value)) {
        return ''
    }
    $text = ConvertTo-SafeText -Text $Value
    if ($text.Length -le $MaxLength -and $text -match '^[A-Za-z0-9][A-Za-z0-9._<>()-]*$') {
        return $text
    }
    return '(naam niet getoond)'
}

# Het veld managedBy van een staging-groep: leeg, of van welk soort resource de groep is. De naam van die resource blijft weg.
function Get-SafeManagedByText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return 'leeg'
    }
    $match = [regex]::Match($Value, '/providers/(?<type>Microsoft\.[A-Za-z0-9]+/[A-Za-z0-9]+)/[^/]+/?$')
    if ($match.Success) {
        return "ingevuld (resource van het type $($match.Groups['type'].Value))"
    }
    return 'ingevuld (soort onbekend)'
}

function Get-AzObjectValue {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }
    $direct = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $direct) {
        return $direct.Value
    }
    $properties = $InputObject.PSObject.Properties['properties']
    if ($null -ne $properties -and $null -ne $properties.Value) {
        $nested = $properties.Value.PSObject.Properties[$Name]
        if ($null -ne $nested) {
            return $nested.Value
        }
    }
    return $null
}

function ConvertTo-AzTagArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags
    )

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('--tags')
    foreach ($key in $Tags.Keys) {
        $value = [string] $Tags[$key]
        if ($key -notmatch '^[A-Za-z0-9._-]+$' -or $value -notmatch '^[A-Za-z0-9._:+/-]*$') {
            throw "Een tag bevat tekens die de pipeline niet doorgeeft: $key"
        }
        $arguments.Add("$key=$value")
    }
    return @($arguments)
}

function Test-AzResourceGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $result = Invoke-AzSafe -Arguments @('group', 'exists', '--name', $Name) -Quiet -Description 'controleer of een resource group bestaat'
    return $result.Raw.Trim().ToLowerInvariant() -eq 'true'
}

function Get-AzResourceGroupInfo {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $NamePrefix
    )

    $result = Invoke-AzSafe -Arguments @('group', 'list', '--query', '[].{name:name,tags:tags,managedBy:managedBy}', '--output', 'json') -Quiet -Description 'lijst met resource groups lezen'
    $items = @(ConvertFrom-AzJson -Raw $result.Raw)
    if ($NamePrefix) {
        $items = @($items | Where-Object { $_.name.StartsWith($NamePrefix, [StringComparison]::Ordinal) })
    }
    return $items
}

function Get-TagValue {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Tags,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Tags) {
        return $null
    }
    $property = $Tags.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return [string] $property.Value
}

# Wat de pipeline van een resource group leest: de naam en de tags. Found is false als de groep niet bestaat of niet te lezen is
# (NotFound onderscheidt die twee). Een groep bestaat alleen voor de pipeline als hij te lezen is.
function Get-AzGroupDetail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', $Name, '--query', '{name:name,tags:tags,managedBy:managedBy}', '--output', 'json') `
        -AllowFailure -Quiet -Description 'resource group lezen'
    if (-not $answer.Success) {
        return [pscustomobject]@{ Name = $Name; Found = $false; NotFound = [bool] $answer.NotFound; Tags = $null; ManagedBy = ''; Error = (Get-ShortText -Text $answer.SafeError -MaxLength 400) }
    }
    $group = ConvertFrom-AzJson -Raw $answer.Raw
    return [pscustomobject]@{
        Name = $Name
        Found = $true
        NotFound = $false
        Tags = (Get-AzObjectValue -InputObject $group -Name 'tags')
        ManagedBy = [string] (Get-AzObjectValue -InputObject $group -Name 'managedBy')
        Error = ''
    }
}

# Een waarde van een tag die de pipeline toont: alleen korte, gewone tekens. Elke andere waarde is vrije tekst van iemand anders.
function Get-SafeTagValue {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Value
    )

    if ($null -eq $Value) {
        return ''
    }
    $text = ConvertTo-SafeText -Text $Value
    if ($text -match '^[A-Za-z0-9._:+/ -]{0,100}$') {
        return $text
    }
    return '(niet getoond)'
}

# De groepen die de eenmalige installatie maakte voor de image-keten (de galleries en het bouwnetwerk): er gaat pas iets naartoe als
# de groep is zoals de installatie hem maakt. De naam begint met rg-rise, de tag rise-owner is rise en de tag rise-purpose noemt het
# doel: gallery voor een gallery en image-network voor het bouwnetwerk. De groep van de identiteit heeft geen doel (Purpose leeg).
function Get-AzGroupProvenanceProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Tags,

        [AllowEmptyString()]
        [string] $Purpose = ''
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($Name -notmatch '^rg-rise') {
        $problems.Add('de naam begint niet met rg-rise')
    }
    if ((Get-TagValue -Tags $Tags -Name 'rise-owner') -cne 'rise') {
        $problems.Add('de tag rise-owner=rise ontbreekt')
    }
    if ($Purpose) {
        $actual = Get-TagValue -Tags $Tags -Name 'rise-purpose'
        if ([string]::IsNullOrEmpty($actual)) {
            $problems.Add("de tag rise-purpose ontbreekt (verwacht: $Purpose)")
        }
        elseif ($actual -cne $Purpose) {
            $shownPurpose = if (@('gallery', 'image-network', 'image-build') -ccontains $actual) { $actual } else { '(andere waarde, niet getoond)' }
            $problems.Add("de tag rise-purpose is $shownPurpose en moet $Purpose zijn")
        }
    }
    return @($problems)
}

# Controleert een groep van de image-keten voordat er iets naartoe wordt geschreven. Geeft de groep terug, of gooit een melding.
function Assert-AzChainGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Purpose,

        [Parameter(Mandatory)]
        [string] $What
    )

    $detail = Get-AzGroupDetail -Name $Name
    if (-not $detail.Found) {
        if ($detail.NotFound) {
            # De vaste bouwgroep hoort niet bij deploy/bootstrap: de eigenaar maakt hem een keer aan voor het onbewaakte onderhoud.
            $maker = if ($Purpose -ceq 'image-build') { 'De eenmalige inrichting van het onbewaakte onderhoud' } else { 'De eenmalige installatie (deploy/bootstrap)' }
            throw "De resource group '$Name' voor $What bestaat niet. $maker maakt die groep, met de tags rise-owner en rise-purpose=$Purpose erop. Zie image/build/README.md."
        }
        throw "De resource group '$Name' voor $What is niet te lezen: $($detail.Error)"
    }
    $problems = @(Get-AzGroupProvenanceProblem -Name $Name -Tags $detail.Tags -Purpose $Purpose)
    if ($problems.Count -gt 0) {
        throw "De resource group '$Name' voor $What is niet zoals de eenmalige installatie hem maakt: $($problems -join '; '). De pipeline schrijft er niets naartoe. Zie image/build/README.md."
    }
    return $detail
}

# De groep van een run is van deze run als de tags rise-owner=rise en rise-run=<het run-ID> erop staan. Alleen dan verwijdert het
# opruimen er iets uit. Een tag is te wijzigen: daarom hoort ook de naam van de groep erbij (zie Remove-AzRunResourceGroup).
function Get-AzRunGroupTagProblem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Tags,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    if ((Get-TagValue -Tags $Tags -Name 'rise-owner') -cne 'rise') {
        $problems.Add('de tag rise-owner=rise ontbreekt')
    }
    $run = Get-TagValue -Tags $Tags -Name 'rise-run'
    if ([string]::IsNullOrEmpty($run)) {
        $problems.Add('de tag rise-run ontbreekt')
    }
    elseif ($run -cne $RunId) {
        $problems.Add('de tag rise-run hoort bij een andere run dan deze')
    }
    return @($problems)
}

# De groep van een run maken, en alleen als hij nog niet bestaat. De pipeline neemt een bestaande groep niet over: az group create zou een
# bestaande groep bijwerken (de tags) in plaats van te weigeren, en het opruimen verwijdert later alles in deze groep. Na het maken leest ze
# de tags terug: alleen een groep met de tags van deze run wordt gebruikt. Mode build en mode test maken hun groep hiermee.
function New-AzRunResourceGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Parameters,

        [Parameter(Mandatory)]
        [string] $RunId
    )

    if (Test-AzResourceGroup -Name $Parameters.RunResourceGroup) {
        throw "De resource group $($Parameters.RunResourceGroup) bestaat al. De pipeline maakt de groep van een run alleen als hij nog niet bestaat en neemt een bestaande groep niet over. Verwijder de groep als hij van een eerdere poging is, of start de run opnieuw."
    }
    [void] (Invoke-AzSafe -Arguments (@('group', 'create', '--name', $Parameters.RunResourceGroup, '--location', $Parameters.Location) + (ConvertTo-AzTagArgument -Tags $Parameters.RunResourceGroupTags) + @('--output', 'none')) `
            -Description 'resource group van deze run maken')
    $created = Get-AzGroupDetail -Name $Parameters.RunResourceGroup
    $createdProblems = @(if ($created.Found) { Get-AzRunGroupTagProblem -Tags $created.Tags -RunId $RunId } else { 'de groep is na het maken niet te lezen' })
    if ($createdProblems.Count -gt 0) {
        throw "De resource group $($Parameters.RunResourceGroup) heeft na het maken niet de tags van deze run ($($createdProblems -join '; ')). De pipeline gebruikt hem niet."
    }
}

# De staat van de laatste run van een Image Builder-sjabloon. De staten Succeeded, PartiallySucceeded, Failed en Canceled zijn
# eindstaten. Een andere staat (Running, Canceling) betekent dat de build nog draait.
$script:TerminalRunStates = @('Succeeded', 'PartiallySucceeded', 'Failed', 'Canceled')

function Get-RunStatus {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Template
    )

    $status = Get-AzObjectValue -InputObject $Template -Name 'lastRunStatus'
    return [pscustomobject]@{
        State = [string] (Get-AzObjectValue -InputObject $status -Name 'runState')
        SubState = [string] (Get-AzObjectValue -InputObject $status -Name 'runSubState')
        Message = [string] (Get-AzObjectValue -InputObject $status -Name 'message')
        Start = [string] (Get-AzObjectValue -InputObject $status -Name 'startTime')
        End = [string] (Get-AzObjectValue -InputObject $status -Name 'endTime')
    }
}

function ConvertTo-UtcTime {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

function Get-AzImageTemplate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $result = Invoke-AzSafe -Arguments @('image', 'builder', 'show', '--name', $Name, '--resource-group', $ResourceGroup, '--output', 'json') `
        -AllowFailure -Quiet -Description 'image template lezen'
    if (-not $result.Success) {
        if ($result.NotFound) {
            return $null
        }
        throw 'Het image template is niet te lezen. De melding staat in het log zonder ID''s.'
    }
    return ConvertFrom-AzJson -Raw $result.Raw
}

function Get-AzImageTemplateName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup
    )

    $result = Invoke-AzSafe -Arguments @('image', 'builder', 'list', '--resource-group', $ResourceGroup, '--query', '[].name', '--output', 'json') `
        -AllowFailure -Quiet -Description 'image templates in een groep lezen'
    if (-not $result.Success) {
        if ($result.NotFound) {
            return @()
        }
        # Staat Microsoft.VirtualMachineImages niet op Registered (de bouwmethode vm heeft die provider niet nodig), dan bestaat er geen sjabloon.
        $codes = @(Get-OptionalProperty -InputObject $result.ErrorInfo -Name 'Codes' -Default @())
        if (@($codes | Where-Object { $_ -in 'MissingSubscriptionRegistration', 'SubscriptionNotRegistered', 'NoRegisteredProviderFound' }).Count -gt 0) {
            return @()
        }
        throw 'De lijst met image templates is niet te lezen.'
    }
    $names = ConvertFrom-AzJson -Raw $result.Raw
    return @($names | Where-Object { -not [string]::IsNullOrWhiteSpace([string] $_) })
}

function Get-ResourceNameFromId {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $ResourceId
    )

    if ([string]::IsNullOrWhiteSpace($ResourceId)) {
        return ''
    }
    return ($ResourceId.TrimEnd('/') -split '/')[-1]
}

function Get-AzProviderState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Namespace
    )

    $result = Invoke-AzSafe -Arguments @('provider', 'show', '--namespace', $Namespace, '--query', 'registrationState', '--output', 'tsv') `
        -AllowFailure -Quiet -Description "registratie van $Namespace lezen"
    if (-not $result.Success -or [string]::IsNullOrWhiteSpace($result.Raw)) {
        return 'onbekend'
    }
    return $result.Raw.Trim()
}

# De workflow leest alleen. Registreren doet de eenmalige installatie (deploy/bootstrap).
function Assert-AzResourceProviderRegistered {
    [CmdletBinding()]
    param(
        [string[]] $Namespace = $script:RequiredResourceProviders
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $Namespace) {
        $state = Get-AzProviderState -Namespace $name
        if ($state -ne 'Registered') {
            $problems.Add("$name ($state)")
        }
    }
    if ($problems.Count -gt 0) {
        throw "Deze resource providers staan niet op Registered: $($problems -join ', '). De eenmalige installatie (deploy/bootstrap) registreert ze. De workflow registreert niets. Zie image/build/README.md."
    }
    Write-SafeLine "Resource providers: alle $(@($Namespace).Count) staan op Registered."
}

# Geeft een object met Readable en Items (type en naam), zodat een lege groep te onderscheiden is van een groep die niet te lezen is.
function Get-AzResourceSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup
    )

    $result = Invoke-AzSafe -Arguments @('resource', 'list', '--resource-group', $ResourceGroup, '--query', '[].{type:type,name:name}', '--output', 'json') `
        -AllowFailure -Quiet -Description 'resources in een groep lezen'
    if (-not $result.Success) {
        return [pscustomobject]@{ Readable = $false; Items = @() }
    }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @(ConvertFrom-AzJson -Raw $result.Raw)) {
        if ($null -eq $item) { continue }
        # Getoond wordt alleen het type (zie Format-AzResourceSummary); een type heeft altijd de vorm Microsoft.Provider/soort. De naam is er voor het legen van de vaste bouwgroep.
        $type = [string] $item.type
        if ($type -notmatch '^[A-Za-z0-9.]+(/[A-Za-z0-9.]+)+$') { $type = '(onbekend type)' }
        $items.Add([pscustomobject]@{ Type = $type; Name = [string] (Get-AzObjectValue -InputObject $item -Name 'name') })
    }
    return [pscustomobject]@{ Readable = $true; Items = @($items) }
}

function Format-AzResourceSummary {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Summary
    )

    if ($null -eq $Summary -or -not $Summary.Readable) {
        return 'niet te lezen'
    }
    $items = @($Summary.Items)
    if ($items.Count -eq 0) {
        return 'geen'
    }
    $groups = @($items | Group-Object -Property Type | Sort-Object -Property Name)
    return (@($groups | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join ', ')
}

function Get-AzContainerInstanceCount {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Summary
    )

    if ($null -eq $Summary -or -not $Summary.Readable) {
        return $null
    }
    return @($Summary.Items | Where-Object { $_.Type -ieq 'Microsoft.ContainerInstance/containerGroups' }).Count
}

# Welke acties zijn in deze resource groups uitgevoerd? Het activiteitenlogboek toont alleen schrijf- en uitvoeracties
# (geen leesacties) en loopt enkele minuten achter. De uitvoer bevat de namen van de acties en bij een mislukking de HTTP-status en
# de foutcodes en rolacties uit het statusbericht, nooit de tekst van het logboek zelf. Dit is de meting voor proef P-12: welke
# rolacties bleken echt nodig.
$script:KnownHttpStatusNames = @(
    'OK', 'Created', 'Accepted', 'NoContent', 'BadRequest', 'Unauthorized', 'Forbidden', 'NotFound', 'MethodNotAllowed', 'RequestTimeout',
    'Conflict', 'Gone', 'PreconditionFailed', 'Locked', 'TooManyRequests', 'InternalServerError', 'BadGateway', 'ServiceUnavailable', 'GatewayTimeout')
function Get-AzUsedOperation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $ResourceGroup,

        [Parameter(Mandatory)]
        [datetime] $StartUtc,

        [Parameter(Mandatory)]
        [datetime] $EndUtc,

        [int] $MaxEvents = 1000
    )

    $format = "yyyy-MM-dd'T'HH:mm:ss'+00:00'"
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $start = $StartUtc.ToUniversalTime().ToString($format, $culture)
    $end = $EndUtc.ToUniversalTime().ToString($format, $culture)
    $found = @{}
    $unreadable = [System.Collections.Generic.List[string]]::new()
    foreach ($group in @($ResourceGroup | Where-Object { $_ } | Select-Object -Unique)) {
        $result = Invoke-AzSafe -Arguments @(
            'monitor', 'activity-log', 'list', '--resource-group', $group, '--start-time', $start, '--end-time', $end,
            '--max-events', "$MaxEvents", '--select', 'operationName', 'status', 'subStatus', 'properties',
            '--query', '[].{operation:operationName.value,status:status.value,sub:subStatus.value,message:properties.statusMessage}',
            '--output', 'json') -AllowFailure -Quiet -Description "activiteitenlogboek van $group lezen"
        if (-not $result.Success) {
            $unreadable.Add($group)
            continue
        }
        foreach ($item in @(ConvertFrom-AzJson -Raw $result.Raw)) {
            if ($null -eq $item) { continue }
            $operation = [string] (Get-AzObjectValue -InputObject $item -Name 'operation')
            if ([string]::IsNullOrWhiteSpace($operation)) { continue }
            # Een actie heeft altijd de vorm Microsoft.Provider/soort/actie. Een andere tekst is vrije tekst en wordt niet getoond.
            if ($operation -notmatch '^Microsoft\.[A-Za-z0-9]+(/[A-Za-z0-9._-]+)+$') { $operation = '(onbekende actie)' }
            $status = [string] (Get-AzObjectValue -InputObject $item -Name 'status')
            if (-not $found.ContainsKey($operation)) {
                $found[$operation] = [pscustomobject]@{ Operation = $operation; Succeeded = $false; Failed = $false; Note = '' }
            }
            $entry = $found[$operation]
            if ($status -eq 'Succeeded') {
                $entry.Succeeded = $true
            }
            elseif ($status -eq 'Failed') {
                $entry.Failed = $true
                if (-not $entry.Note) {
                    # De reden is de HTTP-status van de actie en de foutcodes en rolacties uit het statusbericht, nooit de tekst zelf.
                    $parts = [System.Collections.Generic.List[string]]::new()
                    $sub = [string] (Get-AzObjectValue -InputObject $item -Name 'sub')
                    if ($script:KnownHttpStatusNames -contains $sub) { $parts.Add($sub) }
                    $info = Get-AzSafeErrorInfo -Text ([string] (Get-AzObjectValue -InputObject $item -Name 'message'))
                    if ($info.Recognized) { $parts.Add($info.Summary) }
                    $entry.Note = $parts -join ': '
                }
            }
        }
    }
    return [pscustomobject]@{
        Operations = @($found.Values | Sort-Object -Property Operation)
        Unreadable = @($unreadable)
    }
}

function Format-AzUsedOperationLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Used,

        [int] $Limit = 150
    )

    if ($null -eq $Used) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $operations = @($Used.Operations)
    $failed = @($operations | Where-Object { $_.Failed })
    $lines.Add('')
    $lines.Add("<details><summary>Acties in het activiteitenlogboek: $($operations.Count), waarvan $($failed.Count) met een mislukking</summary>")
    $lines.Add('')
    foreach ($operation in @($operations | Select-Object -First $Limit)) {
        $state = if ($operation.Failed -and -not $operation.Succeeded) { 'MISLUKT' } elseif ($operation.Failed) { 'gelukt en ook mislukt' } else { 'gelukt' }
        $reason = if ($operation.Note) { " ($($operation.Note))" } else { '' }
        $lines.Add("- $($operation.Operation): $state$reason")
    }
    if ($operations.Count -gt $Limit) {
        $lines.Add("- en nog $($operations.Count - $Limit) andere")
    }
    $lines.Add('')
    $lines.Add('</details>')
    $lines.Add('')
    $lines.Add('Het activiteitenlogboek toont alleen schrijf- en uitvoeracties van de resource groups van de run, geen leesacties. Het loopt enkele minuten achter, dus de lijst kan onvolledig zijn.')
    if (@($Used.Unreadable).Count -gt 0) {
        $lines.Add("Niet te lezen: $(@($Used.Unreadable) -join ', ')")
    }
    return @($lines)
}

function Wait-AzResourceGroupGone {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [int] $TimeoutMinutes = 45,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($GroupName)
        $exists = Test-AzResourceGroup -Name $GroupName
        [pscustomobject]@{ Done = (-not $exists); Value = $exists }
    }
    return Invoke-WithPolling -Probe $probe -ProbeArgument @($Name) -TimeoutSeconds ($TimeoutMinutes * 60) -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
}

function Remove-AzImageTemplateWithStaging {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [int] $WaitMinutes = $script:CleanupTemplateWaitMinutes,

        [int] $CancelWaitMinutes = $script:CleanupCancelWaitMinutes,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $template = Get-AzImageTemplate -ResourceGroup $ResourceGroup -Name $Name
    if ($null -eq $template) {
        return [pscustomobject]@{
            Template = $Name; Found = $false; StagingGroup = ''; StagingGone = $true; WaitedMinutes = 0; Tags = $null; ManagedBy = ''
            ResourcesBefore = 'niet gelezen'; ResourcesAfter = 'niet gelezen'; AciBefore = $null; AciAfter = $null
            RunState = ''; Cancel = $null; StillRunning = $false
        }
    }
    $staging = Get-ResourceNameFromId -ResourceId ([string] (Get-AzObjectValue -InputObject $template -Name 'exactStagingResourceGroup'))
    $runState = (Get-RunStatus -Template $template).State
    # Een build die nog draait, wordt eerst geannuleerd en het opruimen wacht tot er een eindstatus is: een sjabloon dat wordt
    # verwijderd terwijl de build draait, laat de build-VM en de staging-groep achter.
    $cancel = $null
    if ($runState -and ($script:TerminalRunStates -notcontains $runState)) {
        $cancel = Stop-AzImageBuildRun -ResourceGroup $ResourceGroup -Name $Name -State $runState -WaitMinutes $CancelWaitMinutes -Sleep $Sleep -Clock $Clock
        if (-not $cancel.Ended) {
            return [pscustomobject]@{
                Template = $Name; Found = $true; StagingGroup = $staging; StagingGone = $false; WaitedMinutes = 0; Tags = $null; ManagedBy = ''
                ResourcesBefore = 'niet gelezen'; ResourcesAfter = 'niet gelezen'; AciBefore = $null; AciAfter = $null
                RunState = $runState; Cancel = $cancel; StillRunning = $true
            }
        }
    }
    $tags = $null
    $managedBy = ''
    $before = $null
    if ($staging -and (Test-AzResourceGroup -Name $staging)) {
        $info = Get-AzGroupDetail -Name $staging
        if ($info.Found) {
            $tags = $info.Tags
            $managedBy = $info.ManagedBy
        }
        $before = Get-AzResourceSummary -ResourceGroup $staging
    }
    [void] (Invoke-AzSafe -Arguments @('image', 'builder', 'delete', '--name', $Name, '--resource-group', $ResourceGroup) `
            -Description 'image template verwijderen')
    $gone = $true
    $waited = 0
    if ($staging) {
        $wait = Wait-AzResourceGroupGone -Name $staging -TimeoutMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock
        $gone = -not $wait.TimedOut
        $waited = [math]::Round($wait.WaitedSeconds / 60.0, 1)
    }
    # Blijft de staging-groep staan, dan laat de lijst zien wat er nog in zit. Een Container Instance die blijft staan kan
    # komen door een slot op de resource group van het bouwnetwerk: dat staat niet in de documentatie en dit is de meting.
    $after = $null
    $aciAfter = $null
    if ($staging -and $gone) {
        $aciAfter = 0
    }
    elseif ($staging) {
        $after = Get-AzResourceSummary -ResourceGroup $staging
        $aciAfter = Get-AzContainerInstanceCount -Summary $after
    }
    return [pscustomobject]@{
        Template = $Name
        Found = $true
        StagingGroup = $staging
        StagingGone = $gone
        WaitedMinutes = $waited
        Tags = $tags
        ManagedBy = $managedBy
        ResourcesBefore = Format-AzResourceSummary -Summary $before
        ResourcesAfter = $(if ($staging -and $gone) { 'groep verdwenen' } else { Format-AzResourceSummary -Summary $after })
        AciBefore = Get-AzContainerInstanceCount -Summary $before
        AciAfter = $aciAfter
        RunState = $runState
        Cancel = $cancel
        StillRunning = $false
    }
}

# Annuleert de lopende build van een sjabloon en wacht tot er een eindstatus is. Een build die al wordt geannuleerd (Canceling)
# krijgt geen tweede aanvraag. Ended is false als er na de wachttijd nog geen eindstatus is; het sjabloon blijft dan staan.
function Stop-AzImageBuildRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [string] $State = 'Running',

        [int] $WaitMinutes = $script:CleanupCancelWaitMinutes,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $requested = $State -ne 'Canceling'
    $accepted = $true
    if ($requested) {
        $answer = Invoke-AzSafe -Arguments @('image', 'builder', 'cancel', '--name', $Name, '--resource-group', $ResourceGroup, '--output', 'none') `
            -AllowFailure -Description 'lopende build annuleren'
        $accepted = $answer.Success
    }
    $probe = {
        param($Group, $TemplateName)
        $current = Get-AzImageTemplate -ResourceGroup $Group -Name $TemplateName
        if ($null -eq $current) {
            return [pscustomobject]@{ Done = $true; Value = 'verdwenen' }
        }
        $now = (Get-RunStatus -Template $current).State
        [pscustomobject]@{ Done = ((-not $now) -or ($script:TerminalRunStates -contains $now)); Value = $now }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($ResourceGroup, $Name) -TimeoutSeconds ($WaitMinutes * 60) -IntervalSeconds 30 -Sleep $Sleep -Clock $Clock
    return [pscustomobject]@{
        Requested = $requested
        Accepted = $accepted
        Ended = (-not $wait.TimedOut)
        FinalState = [string] $wait.Value
        WaitedMinutes = [math]::Round($wait.WaitedSeconds / 60.0, 1)
    }
}

function Remove-AzRunResourceGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [int] $WaitMinutes = $script:CleanupGroupWaitMinutes,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    if (-not $Name.StartsWith($script:RunResourceGroupPrefix, [StringComparison]::Ordinal)) {
        throw 'De pipeline verwijdert alleen resource groups die met rg-riseproof-image- beginnen.'
    }
    if (-not (Test-AzResourceGroup -Name $Name)) {
        return $true
    }
    [void] (Invoke-AzSafe -Arguments @('group', 'delete', '--name', $Name, '--yes', '--no-wait') -Description 'resource group van deze run verwijderen')
    $wait = Wait-AzResourceGroupGone -Name $Name -TimeoutMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock
    return (-not $wait.TimedOut)
}

# De vaste bouwgroep van het onbewaakte onderhoud (buildResourceGroup in rise-maintenance.json). De identiteit daarvan kan geen resource group maken of verwijderen: de pipeline leegt de groep en
# verwijdert hem nooit. De volgorde: eerst de VM (met zijn schijf en NIC), dan wat daarvan achterblijft en dan het netwerk, want het netwerk verwijst naar de NAT gateway en de NSG en de NAT gateway
# naar zijn IP-adres. Een verwijdering die mislukt, probeert de volgende ronde opnieuw: Azure houdt een NIC of netwerk soms nog enkele minuten vast nadat de VM weg is.
$script:BuildGroupDeleteTypes = @(
    'Microsoft.Compute/virtualMachines'
    'Microsoft.Compute/disks'
    'Microsoft.Network/networkInterfaces'
    'Microsoft.Network/virtualNetworks'
    'Microsoft.Network/natGateways'
    'Microsoft.Network/publicIPAddresses'
    'Microsoft.Network/networkSecurityGroups'
)
$script:BuildGroupClearRounds = 5
$script:BuildGroupClearPauseSeconds = 45

# Elke opdracht staat voluit (geen samengestelde lijst): Test-AzFlags leest de woorden en de vlaggen uit de broncode.
function Remove-AzBuildGroupResource {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Type,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $text = 'resource uit de vaste bouwgroep verwijderen'
    switch ($Type) {
        'Microsoft.Compute/virtualMachines' { return (Invoke-AzSafe -Arguments @('vm', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--yes', '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Compute/disks' { return (Invoke-AzSafe -Arguments @('disk', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--yes', '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Network/networkInterfaces' { return (Invoke-AzSafe -Arguments @('network', 'nic', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Network/virtualNetworks' { return (Invoke-AzSafe -Arguments @('network', 'vnet', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Network/natGateways' { return (Invoke-AzSafe -Arguments @('network', 'nat', 'gateway', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Network/publicIPAddresses' { return (Invoke-AzSafe -Arguments @('network', 'public-ip', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--output', 'none') -AllowFailure -Quiet -Description $text) }
        'Microsoft.Network/networkSecurityGroups' { return (Invoke-AzSafe -Arguments @('network', 'nsg', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--output', 'none') -AllowFailure -Quiet -Description $text) }
        default { throw "Voor het type $Type heeft de pipeline geen verwijderopdracht." }
    }
}

# Cleared is pas waar als er niets meer in de groep staat dat de pipeline maakt. Een ander type blijft staan en komt in Unknown. Een groep zonder de tags van de inrichting wordt niet aangeraakt.
function Clear-AzBuildResourceGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds }
    )

    if ($Name -cnotmatch $script:BuildResourceGroupPattern) {
        throw 'De pipeline leegt alleen een vaste bouwgroep waarvan de naam met rg-rise-imagebuild- begint.'
    }
    [void] (Assert-AzChainGroup -Name $Name -Purpose 'image-build' -What 'de vaste bouwgroep')
    $deleted = [System.Collections.Generic.List[string]]::new()
    $remaining = @()
    $unknown = @()
    for ($round = 1; $true; $round++) {
        if ($round -gt 1) { & $Sleep $script:BuildGroupClearPauseSeconds }
        $summary = Get-AzResourceSummary -ResourceGroup $Name
        if (-not $summary.Readable) {
            throw "De resources in de vaste bouwgroep $Name zijn niet te lezen; de pipeline gebruikt de groep niet."
        }
        # Een onderliggende resource (een extensie of een Run Command van een VM) verdwijnt met zijn ouder.
        $items = @($summary.Items | Where-Object { $_.Type -notmatch '^[^/]+/[^/]+/' })
        $remaining = @($items | Where-Object { $script:BuildGroupDeleteTypes -contains $_.Type })
        $unknown = @($items | Where-Object { $script:BuildGroupDeleteTypes -notcontains $_.Type })
        if ($remaining.Count -eq 0 -or $round -gt $script:BuildGroupClearRounds) { break }
        foreach ($type in $script:BuildGroupDeleteTypes) {
            foreach ($item in @($remaining | Where-Object { $_.Type -ieq $type })) {
                $answer = Remove-AzBuildGroupResource -ResourceGroup $Name -Type $type -Name $item.Name
                if ($answer.Success -or $answer.NotFound) {
                    $label = "$(Get-SafeName -Value $item.Name) ($type)"
                    if (-not $deleted.Contains($label)) { $deleted.Add($label) }
                }
                else {
                    Write-SafeLine "$(Get-SafeName -Value $item.Name) ($type) is nog niet verwijderd: $($answer.SafeError)"
                }
            }
        }
    }
    $remainingLabels = @($remaining | ForEach-Object { "$(Get-SafeName -Value $_.Name) ($($_.Type))" })
    $unknownLabels = @($unknown | ForEach-Object { "$(Get-SafeName -Value $_.Name) ($($_.Type))" })
    return [pscustomobject]@{
        Cleared = ($remaining.Count -eq 0)
        Deleted = @($deleted)
        Remaining = $remainingLabels
        Unknown = $unknownLabels
    }
}

# Een uitrol in een resource group. Het parameterbestand staat in de werkmap. -RemoveParameterFile haalt het weg zodra de uitrol
# klaar is, voor een bestand met een geheim (het wachtwoord van een test-VM).
function Invoke-AzDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $TemplateFile,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [switch] $RemoveParameterFile
    )

    $parameterFile = Join-Path $WorkDirectory "$Name.parameters.json"
    [IO.File]::WriteAllText($parameterFile, (ConvertTo-DeploymentParameterFile -Parameters $Parameters), [Text.UTF8Encoding]::new($false))
    try {
        [void] (Invoke-AzSafe -Arguments @(
                'deployment', 'group', 'create', '--name', $Name, '--resource-group', $ResourceGroup,
                '--template-file', $TemplateFile, '--parameters', "@$parameterFile", '--output', 'none') `
                -Description "uitrol $Name")
    }
    finally {
        if ($RemoveParameterFile) {
            Remove-Item -LiteralPath $parameterFile -Force -ErrorAction SilentlyContinue
        }
    }
}

function Clear-AzDeploymentValidation {
    [CmdletBinding()]
    param()

    $script:DeploymentValidations.Clear()
}

function Get-AzDeploymentValidation {
    [CmdletBinding()]
    param()

    return @($script:DeploymentValidations)
}

# Kon de dienst de validatie niet uitvoeren (zie $script:ValidationUnavailableCodes)? Dan is dat een waarschuwing en geen fout in het sjabloon.
function Test-AzValidationUnavailable {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $ErrorInfo
    )

    if ($null -eq $ErrorInfo) {
        return $false
    }
    foreach ($code in @($ErrorInfo.Codes)) {
        if ($script:ValidationUnavailableCodes -contains $code) { return $true }
    }
    foreach ($kind in @($ErrorInfo.Kinds)) {
        if ($script:ValidationUnavailableKinds -contains $kind) { return $true }
    }
    foreach ($action in @($ErrorInfo.Actions)) {
        if ($script:ValidationUnavailableActions -contains $action) { return $true }
    }
    return $false
}

# Valideert een uitrol vooraf, voordat er iets wordt gemaakt (validate maakt niets). Een fout in het sjabloon of de parameters, zoals een
# verkeerde eigenschapsnaam, stopt de run. Kan de dienst zelf niet valideren (zie $script:ValidationUnavailableCodes), dan is dat een
# waarschuwing en gaat de uitrol door. De uitkomst komt in het logboek van de validaties voor de samenvatting. Authorization is true als
# Azure de aanroep weigerde wegens ontbrekende rechten. Learn (Preflight: Server-side validation before deployment) zegt dat validate
# ook toetst of de aanroeper de resources in het sjabloon mag maken of wijzigen; de controle is een poging (best effort), geen bewijs.
function Test-AzDeploymentTemplate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $TemplateFile,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [switch] $RemoveParameterFile
    )

    $parameterFile = Join-Path $WorkDirectory "$Name.parameters.json"
    [IO.File]::WriteAllText($parameterFile, (ConvertTo-DeploymentParameterFile -Parameters $Parameters), [Text.UTF8Encoding]::new($false))
    try {
        $answer = Invoke-AzSafe -Arguments @(
            'deployment', 'group', 'validate', '--name', $Name, '--resource-group', $ResourceGroup,
            '--template-file', $TemplateFile, '--parameters', "@$parameterFile", '--output', 'none') `
            -AllowFailure -Quiet -Description "validatie van $Name"
    }
    finally {
        if ($RemoveParameterFile) {
            Remove-Item -LiteralPath $parameterFile -Force -ErrorAction SilentlyContinue
        }
    }

    $detail = ''
    $state = 'geslaagd'
    if (-not $answer.Success) {
        $detail = Get-ShortText -Text $answer.SafeError -MaxLength 700
        $state = if (Test-AzValidationUnavailable -ErrorInfo $answer.ErrorInfo) { 'niet uitgevoerd' } else { 'mislukt' }
    }
    $outcome = [pscustomobject]@{ Name = $Name; Group = $ResourceGroup; State = $state; Detail = $detail; Authorization = [bool] $answer.AuthorizationFailure }
    $script:DeploymentValidations.Add($outcome)
    if ($state -eq 'geslaagd') {
        Write-SafeLine "Validatie van uitrol ${Name}: geslaagd."
    }
    elseif ($state -eq 'niet uitgevoerd') {
        Write-SafeLine "Waarschuwing: de validatie van uitrol ${Name} kon niet draaien ($detail). De uitrol gaat door zonder deze controle."
    }
    else {
        Write-SafeLine "Validatie van uitrol ${Name}: MISLUKT. $detail"
        throw "De validatie van uitrol $Name is mislukt, voordat er iets is gemaakt: $detail"
    }
    return $outcome
}

# Eerst valideren, dan uitrollen.
function Invoke-ValidatedAzDeployment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $TemplateFile,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [switch] $RemoveParameterFile
    )

    [void] (Test-AzDeploymentTemplate -ResourceGroup $ResourceGroup -Name $Name -TemplateFile $TemplateFile -Parameters $Parameters `
            -WorkDirectory $WorkDirectory -RemoveParameterFile:$RemoveParameterFile)
    Invoke-AzDeployment -ResourceGroup $ResourceGroup -Name $Name -TemplateFile $TemplateFile -Parameters $Parameters `
        -WorkDirectory $WorkDirectory -RemoveParameterFile:$RemoveParameterFile
}

# De regels voor de samenvatting: welke validaties slaagden, en welke niet.
function Format-AzDeploymentValidationLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Validation
    )

    $items = @($Validation | Where-Object { $null -ne $_ })
    if ($items.Count -eq 0) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add('### Validatie van de uitrollen (deployment group validate, vooraf)')
    $lines.Add('')
    $lines.Add("- Geslaagd: $(@($items | Where-Object { $_.State -eq 'geslaagd' }).Count) van $($items.Count)")
    foreach ($item in $items) {
        $lines.Add("- $($item.Name): $($item.State)$(if ($item.Detail) { ' (' + $item.Detail + ')' } else { '' })")
    }
    if (@($items | Where-Object { $_.State -eq 'niet uitgevoerd' }).Count -gt 0) {
        $lines.Add('- Een validatie die de dienst niet kon uitvoeren, is een waarschuwing en geen fout: de uitrol ging door zonder die controle.')
    }
    return @($lines)
}

# De namen van de VM's in een resource group. Readable is false als de lijst niet te lezen is.
function Get-AzVmName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup
    )

    $result = Invoke-AzSafe -Arguments @('vm', 'list', '--resource-group', $ResourceGroup, '--query', '[].name', '--output', 'json') `
        -AllowFailure -Quiet -Description 'VM''s in een groep lezen'
    if (-not $result.Success) {
        return [pscustomobject]@{ Readable = [bool] $result.NotFound; Names = @() }
    }
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @(ConvertFrom-AzJson -Raw $result.Raw)) {
        if (-not [string]::IsNullOrWhiteSpace([string] $name)) {
            $names.Add([string] $name)
        }
    }
    return [pscustomobject]@{ Readable = $true; Names = @($names) }
}

# Verwijdert een VM en wacht tot dat klaar is. Een VM die al weg is, telt als verwijderd.
function Remove-AzVirtualMachine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $answer = Invoke-AzSafe -Arguments @('vm', 'delete', '--resource-group', $ResourceGroup, '--name', $Name, '--yes', '--output', 'none') `
        -AllowFailure -Quiet -Description "VM $Name verwijderen"
    if ($answer.Success -or $answer.NotFound) {
        return $true
    }
    Write-SafeLine "VM $(Get-SafeName -Value $Name) is niet verwijderd: $($answer.SafeError)"
    return $false
}

# Leest alleen de sloten van een resource group. De pipeline maakt of verwijdert nooit een slot (haar rol kan dat ook niet).
function Get-AzLockSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup
    )

    $result = Invoke-AzSafe -Arguments @('lock', 'list', '--resource-group', $ResourceGroup, '--query', '[].{name:name,level:level}', '--output', 'json') `
        -AllowFailure -Quiet -Description 'sloten van een groep lezen'
    if (-not $result.Success) {
        return [pscustomobject]@{ ResourceGroup = $ResourceGroup; Readable = $false; Locks = @(); Error = (Get-ShortText -Text $result.SafeError -MaxLength 400) }
    }
    $locks = [System.Collections.Generic.List[object]]::new()
    foreach ($lock in @(ConvertFrom-AzJson -Raw $result.Raw)) {
        if ($null -eq $lock) { continue }
        $level = [string] (Get-AzObjectValue -InputObject $lock -Name 'level')
        $locks.Add([pscustomobject]@{
                Name = Get-SafeName -Value ([string] (Get-AzObjectValue -InputObject $lock -Name 'name'))
                Level = $(if (@('CanNotDelete', 'ReadOnly') -ccontains $level) { $level } else { 'onbekend' })
            })
    }
    return [pscustomobject]@{ ResourceGroup = $ResourceGroup; Readable = $true; Locks = @($locks); Error = '' }
}

function Format-AzLockLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]] $Summary
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Summary)) {
        if ($null -eq $item) { continue }
        if (-not $item.Readable) {
            $lines.Add("- Sloten op $($item.ResourceGroup): niet te lezen")
        }
        elseif (@($item.Locks).Count -eq 0) {
            $lines.Add("- Sloten op $($item.ResourceGroup): geen")
        }
        else {
            $lines.Add("- Sloten op $($item.ResourceGroup): $(@($item.Locks | ForEach-Object { "$($_.Name) ($($_.Level))" }) -join ', ')")
        }
    }
    return @($lines)
}
