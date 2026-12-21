Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

# Azure-stappen die de build en het opruimen delen. Elke aanroep van az loopt via Invoke-AzSafe.

function Write-SafeLine {
    param([string] $Text)
    Write-Host (ConvertTo-SafeText -Text $Text)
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
