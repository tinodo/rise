Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

# Azure-stappen die de build en het opruimen delen. Elke aanroep van az loopt via Invoke-AzSafe.

# De validaties van deze run, in de volgorde waarin ze draaiden. De orchestrator zet ze in de samenvatting.
$script:DeploymentValidations = [System.Collections.Generic.List[object]]::new()

# Alleen deze signalen maken van een mislukte validatie een waarschuwing: de validatie zelf kon niet draaien. De identiteit mag de actie
# voor de validatie niet uitvoeren, de dienst is niet bereikbaar of overbelast, of de dienst meldt dat validatie niet wordt ondersteund.
# Elke andere fout is een fout in het sjabloon of de parameters en stopt de run voordat er iets is gemaakt. Welke melding Azure in
# het echt geeft als validatie niet kan, is niet vastgesteld: deze lijst is een aanname.
$script:ValidationUnavailablePattern = '(?i)Microsoft\.Resources/deployments/validate/action|ValidationNotSupported|does not support validation|validation is not supported|NotImplemented|ServiceUnavailable|InternalServerError|GatewayTimeout|RequestTimeout|TooManyRequests|timed out|Connection aborted|Max retries exceeded'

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

function ConvertTo-TagText {
    param([AllowNull()] [object] $Tags)

    if ($null -eq $Tags) { return 'geen' }
    $pairs = @($Tags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" })
    if ($pairs.Count -eq 0) { return 'geen' }
    return ($pairs -join ', ')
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
        throw 'De lijst met image templates is niet te lezen.'
    }
    $names = ConvertFrom-AzJson -Raw $result.Raw
    return @($names)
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
        $items.Add([pscustomobject]@{ Type = [string] $item.type; Name = ConvertTo-SafeText -Text ([string] $item.name) })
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
# (geen leesacties) en loopt enkele minuten achter. De uitvoer bevat de namen van de acties en een korte reden bij een mislukking,
# zonder ID's. Dit is de meting voor proef P-12: welke rolacties bleken echt nodig.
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
            $status = [string] (Get-AzObjectValue -InputObject $item -Name 'status')
            if (-not $found.ContainsKey($operation)) {
                $found[$operation] = [pscustomobject]@{ Operation = (ConvertTo-SafeText -Text $operation); Succeeded = $false; Failed = $false; Note = '' }
            }
            $entry = $found[$operation]
            if ($status -eq 'Succeeded') {
                $entry.Succeeded = $true
            }
            elseif ($status -eq 'Failed') {
                $entry.Failed = $true
                if (-not $entry.Note) {
                    $parts = @([string] (Get-AzObjectValue -InputObject $item -Name 'sub'), [string] (Get-AzObjectValue -InputObject $item -Name 'message')) | Where-Object { $_ }
                    $note = (ConvertTo-SafeText -Text ($parts -join ': ')) -replace '\s+', ' '
                    if ($note.Length -gt 300) { $note = $note.Substring(0, 300) + ' ...' }
                    $entry.Note = $note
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

        [int] $WaitMinutes = 45,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $template = Get-AzImageTemplate -ResourceGroup $ResourceGroup -Name $Name
    if ($null -eq $template) {
        return [pscustomobject]@{
            Template = $Name; Found = $false; StagingGroup = ''; StagingGone = $true; WaitedMinutes = 0; Tags = $null; ManagedBy = ''
            ResourcesBefore = 'niet gelezen'; ResourcesAfter = 'niet gelezen'; AciBefore = $null; AciAfter = $null
        }
    }
    $staging = Get-ResourceNameFromId -ResourceId ([string] (Get-AzObjectValue -InputObject $template -Name 'exactStagingResourceGroup'))
    $tags = $null
    $managedBy = ''
    $before = $null
    if ($staging -and (Test-AzResourceGroup -Name $staging)) {
        $info = Invoke-AzSafe -Arguments @('group', 'show', '--name', $staging, '--output', 'json') -AllowFailure -Quiet -Description 'staging-groep lezen'
        if ($info.Success) {
            $group = ConvertFrom-AzJson -Raw $info.Raw
            $tags = Get-AzObjectValue -InputObject $group -Name 'tags'
            $managedBy = [string] (Get-AzObjectValue -InputObject $group -Name 'managedBy')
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
    }
}

function Remove-AzRunResourceGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [int] $WaitMinutes = 30,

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

# Valideert een uitrol vooraf, voordat er iets wordt gemaakt (validate maakt niets). Een fout in het sjabloon of de parameters, zoals een
# verkeerde eigenschapsnaam, stopt de run. Kan de dienst zelf niet valideren (zie $script:ValidationUnavailablePattern), dan is dat een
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
        $state = if ($answer.SafeError -match $script:ValidationUnavailablePattern) { 'niet uitgevoerd' } else { 'mislukt' }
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
    Write-SafeLine "VM $Name is niet verwijderd: $($answer.SafeError)"
    return $false
}

# Leest alleen de sloten van een resource group. De pipeline maakt of verwijdert nooit een slot (Contributor kan dat ook niet).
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
        $locks.Add([pscustomobject]@{
                Name = ConvertTo-SafeText -Text ([string] (Get-AzObjectValue -InputObject $lock -Name 'name'))
                Level = [string] (Get-AzObjectValue -InputObject $lock -Name 'level')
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
