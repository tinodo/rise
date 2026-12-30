Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-ImageBuild.ps1')
. (Join-Path $buildRoot 'Invoke-ImageCleanup.ps1')

$subscription = '00000000-0000-0000-0000-000000000101'
$stagingId = '00000000-0000-0000-0000-000000000777'
$sha = ('a' * 40)
# Een e-mailadres wordt opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$mail = 'jan' + '@' + 'example.com'
$runGroup = 'rg-riseproof-image-1234567890'
$stagingName = "IT_${runGroup}_it-rise_$stagingId"
$baseTime = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

# Alles hieronder draait met een nep-az. Er gaat niets naar Azure en de wachttijden zijn nep.
function Set-FakeAz {
    param([Parameter(Mandatory)] [scriptblock] $Handler)

    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:CallArgs = [System.Collections.Generic.List[object]]::new()
    $script:FakeHandler = $Handler
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $script:CallArgs.Add(@($Arguments))
        $answer = & $script:FakeHandler $command @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function Reset-FakeClock {
    $script:Now = $baseTime
}

function New-TestContext {
    param([string] $WorkDirectory)

    Reset-FakeClock
    return New-ImageBuildContext -Config 'image/config/rise-test-aib.json' -Repository 'tinodo/rise' -CommitSha $sha `
        -Ref 'refs/heads/main' -RunId '1234567890' -RunAttempt 1 -WorkDirectory $WorkDirectory -RepositoryRoot (Get-RepositoryRoot) `
        -Bicep { param($File, $Out) [IO.File]::WriteAllText($Out, '{}') } `
        -GitHead { param($Root) $sha } -GitClean { param($Root) $true } `
        -Sleep { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) } `
        -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } `
        -ResolveHost { param($Name) [pscustomobject]@{ Outcome = 'resolved'; Detail = '' } }
}

# De tests na de build staan in rise-test.json uit. Deze hulp zet ze voor een run aan, zoals een eigenaar dat in de configuratie doet.
function Invoke-BuildWithPostBuild {
    param([Parameter(Mandatory)] [object] $Context, [hashtable] $PostBuild = @{}, [hashtable] $AppControl = $null)

    Assert-ImageBuildContext -Context $Context
    $preflight = Invoke-ImageBuildPreflight -Context $Context
    $preflight.Config.postBuild.enabled = $true
    foreach ($key in $PostBuild.Keys) {
        $preflight.Config.postBuild | Add-Member -NotePropertyName $key -NotePropertyValue $PostBuild[$key] -Force
    }
    if ($null -ne $AppControl) {
        $preflight.Config | Add-Member -NotePropertyName appControl -NotePropertyValue ([pscustomobject] $AppControl) -Force
    }
    Invoke-ImageBuildAzure -Context $Context -Preflight $preflight
}

# De schijfcontrollers staan in rise-test-aib.json niet aan. Deze hulp zet ze voor een run aan, zoals een eigenaar dat in de configuratie doet (diskControllers: types en startsAtVersion).
function Invoke-BuildWithDiskControllers {
    param([Parameter(Mandatory)] [object] $Context, [string[]] $Types = @('SCSI'), [string] $StartsAtVersion = '')

    Assert-ImageBuildContext -Context $Context
    $preflight = Invoke-ImageBuildPreflight -Context $Context
    $section = [ordered]@{ types = @($Types) }
    if ($StartsAtVersion -ne '') { $section['startsAtVersion'] = $StartsAtVersion }
    $preflight.Config | Add-Member -NotePropertyName diskControllers -NotePropertyValue ([pscustomobject] $section) -Force
    Invoke-ImageBuildAzure -Context $Context -Preflight $preflight
}

# De waarde van diskControllerFeatures in het parameterbestand van de uitrol van een gallery (1 of 2), als lijst.
function Get-GalleryFeature {
    param([Parameter(Mandatory)] [string] $WorkDirectory, [Parameter(Mandatory)] [int] $Index)

    $file = Join-Path $WorkDirectory "rise-gallery-$Index-1234567890.parameters.json"
    Assert-True (Test-Path -LiteralPath $file) "het parameterbestand van gallery $Index bestaat"
    return @((Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).parameters.diskControllerFeatures.value)
}

function New-BuildHandler {
    param(
        [hashtable] $Missing = @{},
        [string] $FinalState = 'Succeeded',
        [int] $RunningPolls = 2,
        [string] $Message = '',
        [hashtable] $ProviderState = @{},
        [hashtable] $ValidateOutcome = @{},
        [hashtable] $GroupTags = @{},
        [hashtable] $LiveFeatures = @{},
        [string[]] $ExistingVersions = @('2026.12.1', '2026.11.4'),
        [string] $ArtifactVersion = '2026.12.2',
        [switch] $VersionListMissing,
        [switch] $UnreadableActivityLog
    )

    $script:ValidateOutcome = $ValidateOutcome
    $script:LiveFeatures = $LiveFeatures
    $script:ExistingVersions = @($ExistingVersions)
    $script:ArtifactVersion = $ArtifactVersion
    $script:VersionListMissing = $VersionListMissing.IsPresent
    $script:GroupTags = $GroupTags
    $script:Existing = @{
        'rg-rise-gallery-primary' = (-not $Missing.ContainsKey('rg-rise-gallery-primary'))
        'rg-rise-gallery-standby' = $true
        'rg-rise-aibnet' = $true
    }
    $script:ShowCount = 0
    $script:TemplateDeleted = $false
    $script:RunStarted = $false
    $script:FinalState = $FinalState
    $script:RunningPolls = $RunningPolls
    $script:RunMessage = $Message
    $script:ProviderState = $ProviderState
    $script:UnreadableActivityLog = $UnreadableActivityLog.IsPresent
    $script:LockMessage = "{""status"":""Failed"",""error"":{""code"":""ScopeLocked"",""message"":""The scope '/subscriptions/$subscription/resourcegroups/rg-rise-aibnet/providers/Microsoft.Network/virtualNetworks/vnet-rise-aib' cannot perform delete operation because following scope(s) are locked""}}"
    $script:ActivityByGroup = @{
        'rg-rise-gallery-primary' = @(@{ operation = 'Microsoft.Compute/galleries/images/versions/write'; status = 'Succeeded' })
        'rg-rise-gallery-standby' = @(@{ operation = 'Microsoft.Compute/galleries/images/versions/write'; status = 'Succeeded' })
        'rg-rise-aibnet' = @(
            @{ operation = 'Microsoft.Network/virtualNetworks/write'; status = 'Succeeded' },
            @{ operation = 'Microsoft.Network/virtualNetworks/subnets/join/action'; status = 'Succeeded' },
            @{ operation = 'Microsoft.Network/virtualNetworks/subnets/join/action'; status = 'Started' })
        'rg-rise-aib-we' = @(@{ operation = 'Microsoft.ManagedIdentity/userAssignedIdentities/assign/action'; status = 'Succeeded' })
        $runGroup = @(
            @{ operation = 'Microsoft.VirtualMachineImages/imageTemplates/write'; status = 'Succeeded' },
            @{ operation = 'Microsoft.VirtualMachineImages/imageTemplates/run/action'; status = 'Succeeded' },
            @{ operation = 'Microsoft.VirtualMachineImages/imageTemplates/delete'; status = 'Succeeded' })
        $stagingName = @(
            @{ operation = 'Microsoft.Authorization/roleAssignments/write'; status = 'Succeeded' },
            @{ operation = 'Microsoft.ContainerInstance/containerGroups/write'; status = 'Succeeded' })
    }
    return {
        param($Command, $Arguments)
        switch ($Command) {
            'provider show' {
                $namespace = Get-OptionValue -Arguments $Arguments -Name '--namespace'
                if ($script:ProviderState.ContainsKey($namespace) -and $script:ProviderState[$namespace] -eq 'FOUT') {
                    return New-Answer -ExitCode 1 -Error "(AuthorizationFailed) ... $stagingId ..."
                }
                $state = if ($script:ProviderState.ContainsKey($namespace)) { $script:ProviderState[$namespace] } else { 'Registered' }
                return New-Answer -Json $state
            }
            'resource list' {
                $name = Get-OptionValue -Arguments $Arguments -Name '--resource-group'
                if ($name -eq $stagingName -and ($script:RunStarted)) {
                    $items = @(
                        [ordered]@{ type = 'Microsoft.Storage/storageAccounts'; name = "aibstorage$stagingId" },
                        [ordered]@{ type = 'Microsoft.ContainerInstance/containerGroups'; name = "vmimagebuilder-build-container-$stagingId" })
                    return New-Answer -Json ($items | ConvertTo-Json -Depth 4 -Compress)
                }
                return New-Answer -Json '[]'
            }
            'monitor activity-log' {
                if ($script:UnreadableActivityLog) { return New-Answer -ExitCode 1 -Error 'ERROR: (BadRequest) niet te lezen' }
                $name = Get-OptionValue -Arguments $Arguments -Name '--resource-group'
                $events = if ($script:ActivityByGroup.ContainsKey($name)) { @($script:ActivityByGroup[$name]) } else { @() }
                $projected = @($events | ForEach-Object {
                        [ordered]@{
                            operation = $_.operation
                            status = $_.status
                            sub = $(if ($_.ContainsKey('sub')) { $_.sub } else { $null })
                            message = $(if ($_.ContainsKey('message')) { $_.message } else { $null })
                        }
                    })
                return New-Answer -Json (ConvertTo-Json -InputObject $projected -Depth 4 -Compress)
            }
            'group exists' {
                $name = Get-OptionValue -Arguments $Arguments -Name '--name'
                $exists = $script:Existing.ContainsKey($name) -and $script:Existing[$name]
                if ($name -eq $stagingName) { $exists = $script:RunStarted -and -not $script:TemplateDeleted }
                return New-Answer -Json $(if ($exists) { 'true' } else { 'false' })
            }
            'group create' { $script:Existing[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $true; return $null }
            'deployment group validate' {
                $deployment = Get-OptionValue -Arguments $Arguments -Name '--name'
                $outcome = if ($script:ValidateOutcome.ContainsKey($deployment)) { $script:ValidateOutcome[$deployment] } else { '' }
                if ($outcome -eq 'template') {
                    return New-Answer -ExitCode 1 -Error "ERROR: {""code"": ""InvalidTemplateDeployment"", ""message"": ""The template deployment '$deployment' is not valid according to the validation procedure. The tracking id is '$stagingId'. See inner errors for details."", ""details"": [{""code"": ""InvalidTemplate"", ""message"": ""Deployment template validation failed: 'Could not find member 'osDiskSizeGb' on object of type 'ImageTemplateVmProfile'. Path 'properties.vmProfile.osDiskSizeGb', line 1, position 410.'.""}]}"
                }
                if ($outcome -eq 'unavailable') {
                    return New-Answer -ExitCode 1 -Error "ERROR: (ServiceUnavailable) De dienst is tijdelijk niet bereikbaar voor de validatie. RequestId: $stagingId"
                }
                return $null
            }
            'sig image-version list' {
                if ($script:VersionListMissing) {
                    # De eerste run van de primaire gallery: de gallery of de definitie bestaat nog niet. De reservegallery heeft al een versie, zodat het volgende nummer 2026.12.2 blijft.
                    if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') {
                        return New-Answer -ExitCode 3 -Error "ERROR: (ResourceNotFound) The Resource 'Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam' under resource group 'rg-rise-gallery-primary' was not found."
                    }
                    return New-Answer -Json '["2026.12.1"]'
                }
                if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') { return New-Answer -Json (ConvertTo-Json -InputObject @($script:ExistingVersions) -Compress) }
                return New-Answer -Json '[]'
            }
            'rest get' {
                # De lezing van de definitie (az rest, GET): het antwoord is de definitie met properties.features, zoals Azure het geeft, met startsAtVersion. LiveFeatures is per gallery de lijst features als JSON,
                # of een van de woorden notfound (404), unreadable (403), empty (geen antwoord) en other (geen definitie).
                $url = [string] (Get-OptionValue -Arguments $Arguments -Name '--url')
                if (-not ($url -match '/galleries/(?<gallery>[^/]+)/images/(?<definition>[^/?]+)\?api-version=2026-03-03$')) {
                    return New-Answer -ExitCode 1 -Error 'ERROR: (BadRequest) onbekende aanroep'
                }
                $galleryName = $Matches['gallery']
                $definitionName = $Matches['definition']
                $live = if ($script:LiveFeatures.ContainsKey($galleryName)) { [string] $script:LiveFeatures[$galleryName] } else { '[{"name":"SecurityType","value":"TrustedLaunchSupported"}]' }
                if ($live -eq 'notfound') {
                    return New-Answer -ExitCode 1 -Error "ERROR: Not Found({""error"":{""code"":""ResourceNotFound"",""message"":""The Resource 'Microsoft.Compute/galleries/images/$definitionName' under resource group 'rg-rise-gallery' was not found. For more details please go to https://aka.ms/ARMResourceNotFoundFix""}})"
                }
                if ($live -eq 'unreadable') {
                    return New-Answer -ExitCode 1 -Error "ERROR: Forbidden({""error"":{""code"":""AuthorizationFailed"",""message"":""The client does not have authorization to perform action 'Microsoft.Compute/galleries/images/read' over scope '/subscriptions/$subscription'.""}})"
                }
                if ($live -eq 'empty') { return New-Answer }
                if ($live -eq 'other') { return New-Answer -Json '{"value":[]}' }
                if ($live -eq 'othername') { return New-Answer -Json '{"name":"andere-definitie","properties":{"features":[]}}' }
                return New-Answer -Json ('{"id":"/subscriptions/' + $subscription + '/resourceGroups/rg-rise-gallery/providers/Microsoft.Compute/galleries/' + $galleryName + '/images/' + $definitionName + '","name":"' + $definitionName + '","properties":{"provisioningState":"Succeeded","features":' + $live + '}}')
            }
            'image builder run' { $script:RunStarted = $true; return $null }
            'image builder show' {
                $script:ShowCount++
                $running = $script:ShowCount -le $script:RunningPolls
                $status = [ordered]@{
                    runState = $(if ($running) { 'Running' } else { $script:FinalState })
                    runSubState = $(if ($running) { 'Customizing' } else { 'Distributing' })
                    message = $script:RunMessage
                    startTime = $script:Now.AddMinutes(-30).ToString('o')
                    endTime = $(if ($running) { $null } else { $script:Now.ToString('o') })
                }
                $template = [ordered]@{
                    name = 'it-rise'
                    exactStagingResourceGroup = "/subscriptions/$subscription/resourceGroups/$stagingName"
                    source = [ordered]@{ type = 'PlatformImage'; version = 'latest'; exactVersion = '26200.1234.5678' }
                    lastRunStatus = $status
                }
                return New-Answer -Json ($template | ConvertTo-Json -Depth 8 -Compress)
            }
            'image builder show-runs' {
                $outputs = @(
                    [ordered]@{ name = 'gallery-1'; provisioningState = 'Succeeded'; artifactId = "/subscriptions/$subscription/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam/versions/$($script:ArtifactVersion)" },
                    [ordered]@{ name = 'gallery-2'; provisioningState = 'Succeeded'; artifactId = "/subscriptions/$subscription/resourceGroups/rg-rise-gallery-standby/providers/Microsoft.Compute/galleries/rise_exam_standby/images/rise-win11-exam/versions/$($script:ArtifactVersion)" }
                )
                return New-Answer -Json ($outputs | ConvertTo-Json -Depth 5 -Compress)
            }
            'group show' {
                $name = Get-OptionValue -Arguments $Arguments -Name '--name'
                $managedBy = "/subscriptions/$subscription/resourceGroups/x/providers/Microsoft.VirtualMachineImages/imageTemplates/it-rise"
                if ($name -eq $stagingName) {
                    $group = [ordered]@{ name = $stagingName; managedBy = $managedBy; tags = [ordered]@{ imageTemplateName = 'it-rise'; 'rise-owner' = 'rise'; trace = $stagingId } }
                    return New-Answer -Json ($group | ConvertTo-Json -Depth 5 -Compress)
                }
                if (-not ($script:Existing.ContainsKey($name) -and $script:Existing[$name])) {
                    return New-Answer -ExitCode 3 -Error "ERROR: (ResourceGroupNotFound) Resource group '$name' could not be found."
                }
                $tags = if ($script:GroupTags.ContainsKey($name)) { $script:GroupTags[$name] }
                elseif ($name -eq $runGroup) { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-21T20:00:00Z'; 'delete-after' = '2026-12-22T02:00:00Z' } }
                elseif ($name -eq 'rg-rise-aibnet') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'image-network' } }
                elseif ($name -eq 'rg-rise-aib-we') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' } }
                else { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'gallery' } }
                $group = [ordered]@{ name = $name; managedBy = $null; tags = $tags }
                return New-Answer -Json ($group | ConvertTo-Json -Depth 5 -Compress)
            }
            'image builder delete' { $script:TemplateDeleted = $true; return $null }
            'image builder list' {
                if ($script:TemplateDeleted -or -not $script:RunStarted) { return New-Answer -Json '[]' }
                return New-Answer -Json '["it-rise"]'
            }
            'group list' { return New-Answer -Json '[]' }
            'group delete' { $script:Existing[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $false; return $null }
            default { return $null }
        }
    }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $error = ''
    try {
        & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) }
    }
    catch {
        $error = $_.Exception.Message
    }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $error }
}

function Get-FirstCallIndex {
    param([string] $Command, [int] $After = -1)
    for ($index = $After + 1; $index -lt $script:Calls.Count; $index++) {
        if ($script:Calls[$index] -eq $Command) { return $index }
    }
    return -1
}

# De aanroepen die het testresultaat op een versie zetten (de tag rise-tests met deze waarde), als lijst met indexen.
function Get-TestResultCallIndex {
    param([Parameter(Mandatory)] [string] $Value)
    $found = [System.Collections.Generic.List[int]]::new()
    for ($index = 0; $index -lt $script:Calls.Count; $index++) {
        if ($script:Calls[$index] -eq 'sig image-version update' -and @($script:CallArgs[$index]) -contains "tags.rise-tests=$Value") { $found.Add($index) }
    }
    return @($found)
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousOutput = $env:GITHUB_OUTPUT
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Build: de volgorde van de Azure-stappen, het versienummer en de samenvatting zonder ID''s' -Action {
        $summaryFile = Join-Path $work 'summary.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-BuildHandler)
        $context = New-TestContext -WorkDirectory (Join-Path $work 'a')
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context }
        Assert-Equal '' $captured.Error 'de build slaagt'

        $groupShow = Get-FirstCallIndex 'group show'
        $versions = Get-FirstCallIndex 'sig image-version list'
        $definitions = Get-FirstCallIndex 'rest get'
        $network = Get-FirstCallIndex 'deployment group create'
        $galleryOne = Get-FirstCallIndex 'deployment group create' $network
        $galleryTwo = Get-FirstCallIndex 'deployment group create' $galleryOne
        $runGroupExists = Get-FirstCallIndex 'group exists'
        $groupCreate = Get-FirstCallIndex 'group create'
        $template = Get-FirstCallIndex 'deployment group create' $galleryTwo
        $run = Get-FirstCallIndex 'image builder run'
        $show = Get-FirstCallIndex 'image builder show' $run
        $runs = Get-FirstCallIndex 'image builder show-runs'
        $update = Get-FirstCallIndex 'sig image-version update'
        $order = @($groupShow, $versions, $definitions, $network, $galleryOne, $galleryTwo, $runGroupExists, $groupCreate, $template, $run, $show, $runs, $update)
        Assert-True (@($order | Where-Object { $_ -lt 0 }).Count -eq 0) 'elke stap komt voor'
        for ($i = 1; $i -lt $order.Count; $i++) { Assert-True ($order[$i] -gt $order[$i - 1]) "stap $i komt na stap $($i - 1)" }
        Assert-Equal 2 @(0..($script:Calls.Count - 1) | Where-Object { $script:Calls[$_] -eq 'rest get' }).Count 'de definitie van elke gallery is gelezen, voordat er iets is uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'sig image-definition show') 'niet met de CLI-opdracht die startsAtVersion weglaat'
        $definitionArgs = @($script:CallArgs[$definitions])
        Assert-Equal 'get' (Get-OptionValue -Arguments $definitionArgs -Name '--method') 'een GET'
        Assert-True ((Get-OptionValue -Arguments $definitionArgs -Name '--url') -ceq "https://management.azure.com/subscriptions/$subscription/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam?api-version=2026-03-03") 'op de definitie uit de configuratie, in de resource group en de gallery, met het abonnement ingevuld'
        Assert-Equal $runGroup (Get-OptionValue -Arguments $script:CallArgs[$runGroupExists] -Name '--name') 'de groep van de run wordt eerst gecontroleerd en pas daarna gemaakt'
        $shownGroups = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'group show' -and $i -lt $groupCreate) { Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--name' } })
        foreach ($expected in 'rg-rise-gallery-primary', 'rg-rise-gallery-standby', 'rg-rise-aibnet') {
            Assert-True ($shownGroups -contains $expected) "de groep $expected is gelezen met zijn tags voordat er iets naartoe gaat"
        }
        $afterCreate = @(for ($i = $groupCreate + 1; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'group show' -and (Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--name') -eq $runGroup) { $i } })
        Assert-True ($afterCreate.Count -ge 1 -and $afterCreate[0] -lt $template) 'de tags van de groep van de run worden na het maken gecontroleerd, voor het sjabloon'

        $createArgs = @($script:CallArgs[$groupCreate])
        Assert-Equal $runGroup (Get-OptionValue -Arguments $createArgs -Name '--name') 'groep van deze run'
        Assert-Equal 'westeurope' (Get-OptionValue -Arguments $createArgs -Name '--location') 'in de primaire regio'
        Assert-True (($createArgs -contains 'rise-owner=rise') -and ($createArgs -contains 'workload=rise')) 'de tags van het project'
        Assert-True (@($createArgs | Where-Object { $_ -like 'delete-after=*' }).Count -eq 1) 'delete-after voor het verwijderscript'
        foreach ($call in $script:CallArgs) {
            Assert-Equal 1 @($call | Where-Object { $_ -eq '--subscription' }).Count 'elke aanroep heeft --subscription'
        }

        $parameterFile = Join-Path $work 'a\rise-template-1234567890.parameters.json'
        Assert-True (Test-Path -LiteralPath $parameterFile) 'het parameterbestand van het sjabloon'
        $parameters = (Get-Content -LiteralPath $parameterFile -Raw | ConvertFrom-Json).parameters
        Assert-Equal '2026.12.2' $parameters.imageVersion.value 'het volgende nummer na 2026.12.1'
        Assert-True (-not (Test-TextContainsGuid -Text (Get-Content -LiteralPath $parameterFile -Raw))) 'geen ID''s in het parameterbestand'
        foreach ($galleryIndex in 1, 2) {
            Assert-Equal 0 @(Get-GalleryFeature -WorkDirectory (Join-Path $work 'a') -Index $galleryIndex).Count "definitie zonder NVMe en configuratie zonder NVMe: geen feature voor schijfcontrollers in gallery $galleryIndex"
        }

        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
        Assert-True (-not (Test-TextContainsGuid -Text $captured.Output)) 'geen ID''s in het log'
        Assert-True ($summary -match 'RISE-BUDGET vms=1 eur=\d+\.\d\d') 'de telling voor het gedeelde budget'
        Assert-True ($summary -match "VM's aangemaakt door deze run: 1") 'een VM'
        Assert-True ($summary.Contains('2026.12.2')) 'de versie'
        Assert-True ($summary.Contains('26200.1234.5678')) 'de exacte versie van de Windows-bron'
        Assert-True ($summary.Contains('IT_rg-riseproof-image-1234567890_it-rise_<id>')) 'naam van de staging-groep met <id>'
        Assert-True ($summary.Contains('rise-owner=rise')) 'tags van de staging-groep'
        Assert-True ($summary.Contains('managedBy')) 'managedBy van de staging-groep'
        $metadata = @($script:CallArgs | Where-Object { $_ -contains 'update' -and ($_ -join ' ') -match 'endOfLifeDate' })
        Assert-Equal 2 $metadata.Count 'een einddatum per gallery'
        Assert-True (($metadata[0] -join ' ') -match 'endOfLifeDate=2027-01-20T00:00:00\+00:00') 'einddatum 30 dagen na vandaag'
        Assert-True ($summary -notmatch 'Waarschuwing') 'geen waarschuwingen'
        Assert-True ($summary -notmatch 'Schijfcontrollers van de definitie') 'en geen regel over schijfcontrollers bij alleen SCSI'

        $validateCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'deployment group validate') { $i } })
        $createCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'deployment group create') { $i } })
        Assert-Equal 4 $validateCalls.Count 'vier validaties: het netwerk, twee galleries en het sjabloon'
        Assert-Equal 4 $createCalls.Count 'vier uitrollen'
        for ($i = 0; $i -lt 4; $i++) {
            Assert-True ($validateCalls[$i] -lt $createCalls[$i]) "validatie $i komt vlak voor uitrol $i"
            if ($i -gt 0) { Assert-True ($createCalls[$i - 1] -lt $validateCalls[$i]) "elke uitrol heeft een eigen validatie: uitrol $($i - 1) komt voor validatie $i" }
            $validateArgs = @($script:CallArgs[$validateCalls[$i]])
            $createArgs = @($script:CallArgs[$createCalls[$i]])
            foreach ($option in '--name', '--resource-group', '--template-file', '--parameters') {
                Assert-Equal (Get-OptionValue -Arguments $createArgs -Name $option) (Get-OptionValue -Arguments $validateArgs -Name $option) "validatie en uitrol $i delen $option"
            }
            Assert-Equal 'none' (Get-OptionValue -Arguments $validateArgs -Name '--output') 'de validatie schrijft niets uit'
        }
        Assert-True ($validateCalls[3] -gt $groupCreate) 'het sjabloon wordt gevalideerd nadat de groep van de run bestaat'
        Assert-True ($validateCalls[3] -lt $run) 'en voordat de build start'
        Assert-True ($summary -match '### Validatie van de uitrollen \(deployment group validate, vooraf\)') 'de samenvatting heeft een eigen kop voor de validaties'
        Assert-True ($summary -match '- Geslaagd: 4 van 4') 'alle vier de validaties slaagden'
        foreach ($name in 'rise-aibnet-1234567890', 'rise-gallery-1-1234567890', 'rise-gallery-2-1234567890', 'rise-template-1234567890') {
            Assert-True ($summary -match "- ${name}: geslaagd") "de samenvatting noemt de validatie van $name"
        }
        Assert-True ($summary -notmatch 'niet uitgevoerd') 'geen validatie die niet kon draaien'
        $providerCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'provider show') { $i } })
        Assert-Equal 7 $providerCalls.Count 'alle zeven resource providers zijn gelezen'
        Assert-True ($providerCalls[-1] -lt $groupShow) 'de providers zijn gelezen voordat de groepen zijn gecontroleerd'
        $namespaces = @($providerCalls | ForEach-Object { Get-OptionValue -Arguments $script:CallArgs[$_] -Name '--namespace' })
        foreach ($expected in 'Microsoft.VirtualMachineImages', 'Microsoft.Compute', 'Microsoft.KeyVault', 'Microsoft.Storage', 'Microsoft.Network', 'Microsoft.ContainerInstance', 'Microsoft.ManagedIdentity') {
            Assert-True ($namespaces -contains $expected) "provider $expected is gelezen"
        }

        $activityCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'monitor activity-log') { $i } })
        Assert-Equal 6 $activityCalls.Count 'het logboek is gelezen van twee galleries, het netwerk, de identiteit, de run en de staging-groep'
        $groupsRead = @($activityCalls | ForEach-Object { Get-OptionValue -Arguments $script:CallArgs[$_] -Name '--resource-group' })
        foreach ($expected in 'rg-rise-gallery-primary', 'rg-rise-gallery-standby', 'rg-rise-aibnet', 'rg-rise-aib-we', $runGroup, $stagingName) {
            Assert-True ($groupsRead -contains $expected) "het logboek van $expected is gelezen"
        }
        Assert-True ((Get-OptionValue -Arguments $script:CallArgs[$activityCalls[0]] -Name '--start-time') -match '^2026-12-21T20:00:\d\d\+00:00$') 'het venster begint bij de start van de run'
        Assert-True ($summary -match 'Resources in de staging-groep na de build: Microsoft\.ContainerInstance/containerGroups \(1\), Microsoft\.Storage/storageAccounts \(1\)') 'de soorten resources in de staging-groep'
        Assert-True ($summary.Contains('<details>')) 'de lijst met acties staat ingeklapt'
        Assert-True ($summary.Contains('Microsoft.Compute/galleries/images/versions/write: gelukt')) 'de actie voor de gallery'
        Assert-True ($summary.Contains('Microsoft.Network/virtualNetworks/subnets/join/action: gelukt')) 'de netwerkactie die de run gebruikte'
        Assert-True ($summary.Contains('Microsoft.ManagedIdentity/userAssignedIdentities/assign/action: gelukt')) 'het koppelen van de identiteit'
        Assert-True ($summary.Contains('Microsoft.Authorization/roleAssignments/write: gelukt')) 'het toewijzen van een rol door Image Builder'
        Assert-True (@([regex]::Matches($summary, 'subnets/join/action: gelukt')).Count -eq 1) 'een actie staat één keer in de lijst, ook als er meer gebeurtenissen zijn'
    }

    # Gemeten op 30 december 2026 (az rest, API 2026-03-03): NVMe erbij op een bestaande definitie lukt alleen met startsAtVersion, en een uitrol die een bestaande feature weglaat wordt geweigerd.
    # De run leest daarom de definitie van elke gallery voor de uitrol en houdt wat er staat.
    Invoke-ImageTest -Name 'Schijfcontrollers: de run leest de definitie voor de uitrol en schrijft de feature met startsAtVersion; wat de definitie al heeft blijft staan, een lagere start verlaagt en een hogere laat de bestaande staan' -Action {
        $nvmeLive = '[{"name":"SecurityType","startsAtVersion":null,"value":"TrustedLaunchSupported"},{"name":"DiskControllerTypes","startsAtVersion":"2026.12.1","value":"SCSI, NVMe"}]'
        $laterLive = '[{"name":"SecurityType","startsAtVersion":null,"value":"TrustedLaunchSupported"},{"name":"DiskControllerTypes","startsAtVersion":"2026.12.2","value":"SCSI, NVMe"}]'
        # De definitie na run 52612572441 (versie 2026.12.15), zoals az rest haar geeft: SCSI, NVMe vanaf 2026.12.15.
        $nvme15Live = '[{"name":"SecurityType","value":"TrustedLaunchSupported"},{"name":"DiskControllerTypes","value":"SCSI, NVMe","startsAtVersion":"2026.12.15"}]'
        $cases = @(
            @{ Name = 'nieuw'; Why = 'definitie zonder NVMe en configuratie met NVMe vanaf deze versie'; Live = @{}; Types = @('SCSI', 'NVMe'); Start = '2026.12.2'
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.2' }, @{ Value = 'SCSI,NVMe'; Start = '2026.12.2' }); Warning = ''; Row = 'SCSI en NVMe vanaf 2026\.12\.2 \(uit de configuratie\)' },
            @{ Name = 'behouden'; Why = 'definitie met NVMe en configuratie zonder NVMe: de feature blijft in de uitrol'; Live = @{ rise_exam_primary = $nvmeLive }; Types = @('SCSI'); Start = ''
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.1' }, $null); Warning = 'Gallery rise_exam_primary: de definitie houdt NVMe vanaf 2026\.12\.1: een feature is niet te verwijderen'; Row = 'SCSI en NVMe vanaf 2026\.12\.1 \(zo staat het in de definitie\)' },
            @{ Name = 'lager'; Why = 'een eerdere start in de configuratie verlaagt de start van de definitie'; Live = @{ rise_exam_primary = $laterLive }; Types = @('SCSI', 'NVMe'); Start = '2026.12.1'
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.1' }, @{ Value = 'SCSI,NVMe'; Start = '2026.12.1' }); Warning = ''; Row = 'SCSI en NVMe vanaf 2026\.12\.1 \(uit de configuratie, de start is verlaagd van 2026\.12\.2\)' },
            @{ Name = 'hoger'; Why = 'een latere start in de configuratie laat de bestaande start staan'; Live = @{ rise_exam_primary = $nvmeLive }; Types = @('SCSI', 'NVMe'); Start = '2026.12.2'
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.1' }, @{ Value = 'SCSI,NVMe'; Start = '2026.12.2' }); Warning = 'Gallery rise_exam_primary: de definitie houdt NVMe vanaf 2026\.12\.1; de configuratie noemt een latere start \(2026\.12\.2\)'; Row = 'SCSI en NVMe vanaf 2026\.12\.1 \(zo staat het in de definitie\)' },
            @{ Name = 'referentiebouw'; Why = 'de definitie heeft NVMe vanaf 2026.12.15 en de configuratie noemt dezelfde start (run 52612572441: de startversie ging verloren): de uitrol stuurt 2026.12.15 mee'; Live = @{ rise_exam_primary = $nvme15Live }; Types = @('SCSI', 'NVMe'); Start = '2026.12.15'; Versions = @('2026.12.14'); RunVersion = '2026.12.15'
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.15' }, @{ Value = 'SCSI,NVMe'; Start = '2026.12.15' }); Warning = ''; Row = 'SCSI en NVMe vanaf 2026\.12\.15 \(uit de configuratie\)' },
            @{ Name = 'zonder-start'; Why = 'de definitie heeft NVMe vanaf 2026.12.15 en de configuratie noemt geen NVMe (de oudere rooktests): de uitrol stuurt 2026.12.15 mee'; Live = @{ rise_exam_primary = $nvme15Live }; Types = @('SCSI'); Start = ''
                Expect = @(@{ Value = 'SCSI,NVMe'; Start = '2026.12.15' }, $null); Warning = 'Gallery rise_exam_primary: de definitie houdt NVMe vanaf 2026\.12\.15: een feature is niet te verwijderen'; Row = 'SCSI en NVMe vanaf 2026\.12\.15 \(zo staat het in de definitie\)' }
        )
        foreach ($case in $cases) {
            $summaryFile = Join-Path $work "summary-disk-$($case.Name).md"
            $env:GITHUB_STEP_SUMMARY = $summaryFile
            Reset-AzSafeState
            $caseVersions = if ($case.ContainsKey('Versions')) { @($case.Versions) } else { @('2026.12.1', '2026.11.4') }
            $caseArtifact = if ($case.ContainsKey('RunVersion')) { [string] $case.RunVersion } else { '2026.12.2' }
            Set-FakeAz -Handler (New-BuildHandler -LiveFeatures $case.Live -ExistingVersions $caseVersions -ArtifactVersion $caseArtifact)
            $directory = Join-Path $work "disk-$($case.Name)"
            $captured = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory $directory) -Types $case.Types -StartsAtVersion $case.Start }
            Assert-Equal '' $captured.Error "$($case.Why): de build slaagt"
            Assert-True ((Get-FirstCallIndex 'rest get') -ge 0 -and (Get-FirstCallIndex 'rest get') -lt (Get-FirstCallIndex 'deployment group create')) "$($case.Why): de definitie is gelezen voordat er iets is uitgerold"
            for ($galleryIndex = 1; $galleryIndex -le 2; $galleryIndex++) {
                $features = @(Get-GalleryFeature -WorkDirectory $directory -Index $galleryIndex)
                $expected = $case.Expect[$galleryIndex - 1]
                if ($null -eq $expected) {
                    Assert-Equal 0 $features.Count "$($case.Why): gallery $galleryIndex krijgt geen feature"
                    continue
                }
                Assert-Equal 1 $features.Count "$($case.Why): gallery $galleryIndex krijgt een feature"
                Assert-Equal 'DiskControllerTypes' $features[0].name "$($case.Why): de naam in gallery $galleryIndex"
                Assert-Equal $expected.Value $features[0].value "$($case.Why): de waarde in gallery $galleryIndex"
                Assert-Equal $expected.Start $features[0].startsAtVersion "$($case.Why): de startversie in gallery $galleryIndex"
            }
            $summary = Get-Content -LiteralPath $summaryFile -Raw
            if ($case.Warning -ne '') {
                Assert-True ($captured.Output -match ('Waarschuwing: ' + $case.Warning.Replace('Gallery ', 'gallery '))) "$($case.Why): het log noemt de waarschuwing"
                Assert-True ($summary -match ('- Waarschuwing: ' + $case.Warning)) "$($case.Why): de samenvatting noemt de waarschuwing"
            }
            else {
                Assert-True ($summary -notmatch 'Waarschuwing') "$($case.Why): geen waarschuwing"
            }
            Assert-True ($summary -match ('\| Schijfcontrollers van de definitie in rise_exam_primary \| ' + $case.Row + ' \|')) "$($case.Why): de samenvatting noemt de schijfcontrollers"
            Assert-True (-not (Test-TextContainsGuid -Text ($summary + $captured.Output))) "$($case.Why): geen ID's in de samenvatting en het log"
        }
    }

    Invoke-ImageTest -Name 'Schijfcontrollers: een startversie die de run niet haalt, stopt de run voordat er iets is gemaakt' -Action {
        $summaryFile = Join-Path $work 'summary-disk-early.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory (Join-Path $work 'disk-early')) -Types 'SCSI', 'NVMe' -StartsAtVersion '2026.12.3' }
        Assert-True ($captured.Error -match 'rise_exam_primary: de configuratie laat NVMe beginnen bij versie 2026\.12\.3.*maakt versie 2026\.12\.2.*Er is niets gemaakt') 'de melding noemt de startversie en de versie van de run'
        foreach ($forbidden in 'deployment group validate', 'deployment group create', 'group create', 'group exists', 'image builder run') {
            Assert-Equal (-1) (Get-FirstCallIndex $forbidden) "geen aanroep van $forbidden"
        }
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '\| Resultaat \| mislukt \|') 'de samenvatting meldt de mislukking'
        Assert-True ($summary -match '\| Fout \|.*maakt versie 2026\.12\.2') 'met de reden'
        Assert-True ($summary -match 'RISE-BUDGET vms=0 ') 'er is geen VM gemaakt'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $captured.Error))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Schijfcontrollers: bestaat de gallery of de definitie nog niet (de eerste run), dan is er niets te lezen en volgt de run de configuratie' -Action {
        $summaryFile = Join-Path $work 'summary-disk-first.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-BuildHandler -LiveFeatures @{ rise_exam_primary = 'notfound'; rise_exam_standby = 'notfound' } -VersionListMissing)
        $directory = Join-Path $work 'disk-first'
        $captured = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory $directory) -Types 'SCSI', 'NVMe' -StartsAtVersion '2026.12.2' }
        Assert-Equal '' $captured.Error 'de build slaagt'
        $parameters = (Get-Content -LiteralPath (Join-Path $directory 'rise-template-1234567890.parameters.json') -Raw | ConvertFrom-Json).parameters
        Assert-Equal '2026.12.2' $parameters.imageVersion.value 'het versienummer volgt uit de gallery die wel versies heeft: de primaire gallery bestaat nog niet en geeft geen fout'
        foreach ($galleryIndex in 1, 2) {
            $features = @(Get-GalleryFeature -WorkDirectory $directory -Index $galleryIndex)
            Assert-True ($features.Count -eq 1 -and $features[0].value -ceq 'SCSI,NVMe' -and $features[0].startsAtVersion -ceq '2026.12.2') "gallery ${galleryIndex}: de feature volgt de configuratie"
        }
        Assert-True ((Get-Content -LiteralPath $summaryFile -Raw) -notmatch 'Waarschuwing') 'geen waarschuwing'
    }

    Invoke-ImageTest -Name 'Schijfcontrollers: een definitie die niet te lezen is of een waarde heeft die de pipeline niet kent, stopt de run voordat er iets is uitgerold, zonder de tekst van Azure' -Action {
        $summaryFile = Join-Path $work 'summary-disk-bad.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-BuildHandler -LiveFeatures @{ rise_exam_primary = 'unreadable' })
        $unreadable = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory (Join-Path $work 'disk-bad-1')) }
        Assert-True ($unreadable.Error -match 'De az-opdracht is mislukt: features van de definitie in gallery rise_exam_primary lezen \(exitcode 1\)') 'de melding noemt de aanroep'
        Assert-True ($unreadable.Error -notmatch 'does not have authorization' -and -not (Test-TextContainsGuid -Text $unreadable.Error)) 'maar niet de tekst van Azure en geen ID''s'
        Assert-Equal (-1) (Get-FirstCallIndex 'deployment group create') 'er is niets uitgerold'

        Set-FakeAz -Handler (New-BuildHandler -LiveFeatures @{ rise_exam_primary = '[{"name":"DiskControllerTypes","startsAtVersion":"2026.12.1","value":"SCSI, Geheim"}]' })
        $unknown = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory (Join-Path $work 'disk-bad-2')) }
        Assert-True ($unknown.Error -match 'schijfcontroller die de pipeline niet kent' -and $unknown.Error -notmatch 'Geheim') 'een onbekende schijfcontroller stopt de run, zonder de waarde uit Azure te herhalen'
        Assert-Equal (-1) (Get-FirstCallIndex 'deployment group create') 'er is niets uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'group create') 'en geen groep gemaakt'
    }

    # De CLI-lezing van run 52612572441 gaf geen startversie: de pipeline hield "wat er stond" zonder start en stuurde een PUT die de start van de definitie wiste. Nu stopt de run als ze niet zeker weet wat ze moet behouden.
    Invoke-ImageTest -Name 'Schijfcontrollers: wat de pipeline niet zeker weet, stopt de run voordat er iets is uitgerold: NVMe zonder startversie in het antwoord, een antwoord dat de definitie niet is, een andere definitie of geen antwoord' -Action {
        $summaryFile = Join-Path $work 'summary-disk-failclosed.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $withoutStart = '[{"name":"SecurityType","value":"TrustedLaunchSupported"},{"name":"DiskControllerTypes","value":"SCSI, NVMe"}]'
        $cases = @(
            @{ Why = 'NVMe zonder startversie, configuratie met dezelfde NVMe-start'; Live = $withoutStart; Types = @('SCSI', 'NVMe'); Start = '2026.12.15'; Message = 'Gallery rise_exam_primary: de definitie noemt NVMe zonder startversie.*wist die van de definitie.*Er is niets gemaakt' },
            @{ Why = 'NVMe zonder startversie, configuratie zonder NVMe'; Live = $withoutStart; Types = @('SCSI'); Start = ''; Message = 'Gallery rise_exam_primary: de definitie noemt NVMe zonder startversie' },
            @{ Why = 'een antwoord zonder properties'; Live = 'other'; Types = @('SCSI'); Start = ''; Message = 'gaf voor gallery rise_exam_primary niet de definitie rise-win11-exam terug' },
            @{ Why = 'het antwoord van een andere definitie'; Live = 'othername'; Types = @('SCSI'); Start = ''; Message = 'gaf voor gallery rise_exam_primary niet de definitie rise-win11-exam terug' },
            @{ Why = 'een geslaagde aanroep zonder antwoord'; Live = 'empty'; Types = @('SCSI'); Start = ''; Message = 'gaf voor gallery rise_exam_primary niet de definitie rise-win11-exam terug' })
        $number = 0
        foreach ($case in $cases) {
            $number++
            Reset-AzSafeState
            Set-FakeAz -Handler (New-BuildHandler -LiveFeatures @{ rise_exam_primary = $case.Live } -ExistingVersions @('2026.12.14'))
            $captured = Invoke-Capture -Action { Invoke-BuildWithDiskControllers -Context (New-TestContext -WorkDirectory (Join-Path $work "disk-fc-$number")) -Types $case.Types -StartsAtVersion $case.Start }
            Assert-True ($captured.Error -match $case.Message) "$($case.Why): de melding is duidelijk ($($captured.Error))"
            Assert-True (-not (Test-TextContainsGuid -Text ($captured.Error + $captured.Output))) "$($case.Why): geen ID's"
            Assert-True ((Get-FirstCallIndex 'rest get') -ge 0) "$($case.Why): de definitie is gelezen"
            foreach ($forbidden in 'deployment group validate', 'deployment group create', 'group create', 'group exists', 'image builder run') {
                Assert-Equal (-1) (Get-FirstCallIndex $forbidden) "$($case.Why): geen aanroep van $forbidden"
            }
            Assert-True ((Get-Content -LiteralPath $summaryFile -Raw) -match '\| Resultaat \| mislukt \|') "$($case.Why): de samenvatting meldt de mislukking"
        }
    }

    Invoke-ImageTest -Name 'Build: een resource provider die niet op Registered staat stopt de run vóór er iets is gemaakt' -Action {
        $summaryFile = Join-Path $work 'summary-provider.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Set-FakeAz -Handler (New-BuildHandler -ProviderState @{ 'Microsoft.KeyVault' = 'NotRegistered'; 'Microsoft.ContainerInstance' = 'FOUT' })
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'p')) }
        Assert-True ($captured.Error -match 'Microsoft\.KeyVault \(NotRegistered\)') 'de melding noemt de provider en de staat'
        Assert-True ($captured.Error -match 'Microsoft\.ContainerInstance \(onbekend\)') 'een provider die niet te lezen is, telt als niet geregistreerd'
        Assert-True ($captured.Error -match 'installatie.*registreert ze.*registreert niets') 'de melding zegt dat de installatie registreert en de workflow niet'
        Assert-True (-not (Test-TextContainsGuid -Text $captured.Error)) 'geen ID''s in de melding'
        foreach ($forbidden in 'deployment group create', 'group create', 'group exists', 'image builder run', 'monitor activity-log') {
            Assert-Equal (-1) (Get-FirstCallIndex $forbidden) "geen aanroep van $forbidden"
        }
        Assert-True ((Get-Content -LiteralPath $summaryFile -Raw) -match 'mislukt') 'de samenvatting meldt de mislukking'
    }

    Invoke-ImageTest -Name 'Validatie: een sjabloonfout stopt de run voordat er iets is gemaakt en staat in de samenvatting' -Action {
        $summaryFile = Join-Path $work 'summary-validate-template.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Set-FakeAz -Handler (New-BuildHandler -ValidateOutcome @{ 'rise-template-1234567890' = 'template' })
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'v1')) }
        Assert-True ($captured.Error -match 'De validatie van uitrol rise-template-1234567890 is mislukt, voordat er iets is gemaakt') 'de melding noemt de uitrol'
        Assert-True ($captured.Error -match 'InvalidTemplateDeployment, InvalidTemplate') 'en de foutcodes uit Azure'
        Assert-True ($captured.Error -match "onbekende eigenschap 'osDiskSizeGb' op type 'ImageTemplateVmProfile'") 'en de verkeerde eigenschapsnaam, in een vaste vorm'
        Assert-True ($captured.Error -notmatch 'tracking id|validation procedure|inner errors') 'maar niet de tekst van Azure'
        Assert-True (-not (Test-TextContainsGuid -Text $captured.Error)) 'zonder ID''s in de melding'
        Assert-Equal 3 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'het sjabloon is niet uitgerold; alleen het netwerk en de galleries'
        Assert-Equal (-1) (Get-FirstCallIndex 'image builder run') 'de build is niet gestart'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '- Geslaagd: 3 van 4') 'drie validaties slaagden'
        Assert-True ($summary -match '- rise-aibnet-1234567890: geslaagd') 'het netwerk slaagde'
        Assert-True ($summary -match "- rise-template-1234567890: mislukt \(.*InvalidTemplate.*onbekende eigenschap 'osDiskSizeGb'") 'het sjabloon mislukte, met de reden'
        Assert-True ($summary -match '\| Resultaat \| mislukt \|') 'de samenvatting meldt de mislukking'
        Assert-True ($summary -match 'RISE-BUDGET vms=0 ') 'er is geen VM gemaakt'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $captured.Output))) 'geen ID''s in de samenvatting en het log'
        Assert-True ($captured.Output -match 'Validatie van uitrol rise-template-1234567890: MISLUKT') 'het log noemt de mislukte validatie'

        Set-FakeAz -Handler (New-BuildHandler -ValidateOutcome @{ 'rise-aibnet-1234567890' = 'template' })
        $network = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'v2')) }
        Assert-True ($network.Error -match 'rise-aibnet-1234567890 is mislukt') 'een fout in het bouwnetwerk valt ook op'
        Assert-Equal (-1) (Get-FirstCallIndex 'deployment group create') 'er is niets uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'group create') 'er is geen groep van de run gemaakt'
    }

    Invoke-ImageTest -Name 'Validatie: kan de dienst zelf niet valideren, dan is het een waarschuwing en geen fout' -Action {
        $summaryFile = Join-Path $work 'summary-validate-unavailable.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Set-FakeAz -Handler (New-BuildHandler -ValidateOutcome @{ 'rise-template-1234567890' = 'unavailable'; 'rise-gallery-2-1234567890' = 'unavailable' })
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'v3')) }
        Assert-Equal '' $captured.Error 'de build slaagt'
        Assert-Equal 4 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'alle vier de uitrollen zijn gedaan'
        Assert-True ((Get-FirstCallIndex 'image builder run') -gt 0) 'de build is gestart'
        Assert-True ($captured.Output -match 'Waarschuwing: de validatie van uitrol rise-template-1234567890 kon niet draaien') 'het log noemt de waarschuwing'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '- Geslaagd: 2 van 4') 'twee validaties slaagden'
        Assert-True ($summary -match '- rise-template-1234567890: niet uitgevoerd \(.*ServiceUnavailable') 'de samenvatting noemt welke validatie niet draaide en waarom'
        Assert-True ($summary -match '- rise-gallery-1-1234567890: geslaagd') 'en welke wel slaagden'
        Assert-True ($summary -match 'is een waarschuwing en geen fout') 'met de uitleg'
        Assert-True ($summary -match '\| Resultaat \| gelukt \|') 'het resultaat is gelukt'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $captured.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Build: een logboek dat niet te lezen is, laat de build niet mislukken' -Action {
        $summaryFile = Join-Path $work 'summary-log.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Set-FakeAz -Handler (New-BuildHandler -UnreadableActivityLog)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'q')) }
        Assert-Equal '' $captured.Error 'de build slaagt'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'Niet te lezen: rg-rise-gallery-primary') 'de samenvatting noemt de groepen die niet te lezen waren'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Build: een ontbrekende resource group stopt vóór er iets wordt gemaakt, met een duidelijke melding' -Action {
        $summaryFile = Join-Path $work 'summary-missing.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Set-FakeAz -Handler (New-BuildHandler -Missing @{ 'rg-rise-gallery-primary' = $true })
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'b')) }
        Assert-True ($captured.Error -match 'rg-rise-gallery-primary.*bestaat niet.*deploy/bootstrap') 'de melding noemt de groep en de installatie'
        Assert-Equal (-1) (Get-FirstCallIndex 'deployment group create') 'er is niets uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'group create') 'er is geen groep gemaakt'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'RISE-BUDGET vms=0 eur=0\.00') 'geen VM, geen kosten'
        Assert-True ($summary -match 'mislukt') 'de samenvatting meldt de mislukking'
    }

    Invoke-ImageTest -Name 'Build: een mislukte run telt de VM mee, noemt de ontbrekende rolactie en slaagt niet' -Action {
        $summaryFile = Join-Path $work 'summary-failed.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        $message = "Failed: AuthorizationFailed ($stagingId) does not have authorization to perform action 'Microsoft.Network/virtualNetworks/subnets/join/action'. Stap install-payload faalde voor tenant Contoso Directory, mail $mail, beleid 'Contoso allowed locations'."
        Set-FakeAz -Handler (New-BuildHandler -FinalState 'Failed' -Message $message)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'c')) }
        Assert-True ($captured.Error -match 'Failed') 'de fout noemt de staat'
        Assert-True ($captured.Error -match 'AuthorizationFailed') 'en de foutcode uit de melding'
        Assert-True ($captured.Error -match 'genoemde stap\(pen\): install-payload') 'en onze eigen stap die erin voorkomt'
        Assert-True ($captured.Error -notmatch 'Contoso|jan@|Directory|does not have authorization|allowed locations') 'maar niet de tekst van Image Builder'
        Assert-True (-not (Test-TextContainsGuid -Text $captured.Error)) 'de fout bevat geen ID'
        Assert-Equal (-1) (Get-FirstCallIndex 'sig image-version update') 'bij een mislukte run geen metadata'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -notmatch 'Contoso|jan@|Directory|allowed locations') 'ook de samenvatting bevat de tekst van Image Builder niet'
        Assert-True ($summary -match '1 andere tag\(s\), niet getoond') 'een tag die niet op de lijst staat, wordt geteld en niet getoond'
        Assert-True ($summary -notmatch 'trace=') 'en de naam en waarde ervan staan er niet in'
        Assert-True ($summary -match 'RISE-BUDGET vms=1 ') 'de build-VM telt mee'
        Assert-True ($summary.Contains('Microsoft.Network/virtualNetworks/subnets/join/action')) 'de rolactie die ontbrak'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Build: de wachtlus is begrensd; na de tijdslimiet wordt de run geannuleerd' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-timeout.md'
        Set-FakeAz -Handler (New-BuildHandler -RunningPolls 100000)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'd')) }
        Assert-True ($captured.Error -match 'langer dan 210 minuten') 'tijdslimiet: bouwtijd 180 plus 30 minuten'
        Assert-True ((Get-FirstCallIndex 'image builder cancel') -gt 0) 'de run wordt geannuleerd'
        Assert-True ($script:ShowCount -le 400) 'het aantal metingen is begrensd'
    }

    Invoke-ImageTest -Name 'Build: de wachttijd is nooit langer dan wat de bouwstap nog heeft; daarna wordt de build geannuleerd' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-deadline.md'
        Set-FakeAz -Handler (New-BuildHandler -RunningPolls 100000)
        $context = New-TestContext -WorkDirectory (Join-Path $work 'd2')
        Assert-Equal ($script:BuildStepTimeoutMinutes - $script:BuildStepReserveMinutes) ([int] ($context.DeadlineUtc - $context.StartedUtc).TotalMinutes) 'het einde van de run is de bouwstap min de reserve'
        # Een stap die lang over de voorbereiding deed: er zijn nog ongeveer 55 minuten over, minder dan de 210 van de configuratie.
        $script:Now = $script:Now.AddMinutes(200)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context }
        Assert-True ($captured.Error -match 'langer dan (5[0-5]) minuten en is geannuleerd') "de wachttijd is hoogstens de tijd die over was, niet 210: $($captured.Error)"
        Assert-True ((Get-FirstCallIndex 'image builder cancel') -gt 0) 'de run wordt geannuleerd, nog binnen de tijd van de stap'
        Assert-True ($script:ShowCount -le 70) 'het wachten stopte binnen een uur'
        Assert-True ($null -eq $script:RunDeadlineUtc) 'het einde van de run blijft niet hangen voor een volgende run'
    }

    Invoke-ImageTest -Name 'Build: de tests na de build staan uit zolang postBuild.enabled niet true is' -Action {
        $summaryFile = Join-Path $work 'summary-hook.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $script:HookCalls = 0
        function Invoke-PostBuildTests {
            param([object] $Context)
            $script:HookCalls++
            return [pscustomobject]@{ Passed = $true; TestVms = @(); Lines = @('- mag niet gebeuren') }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $off = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'e1')) }
        Assert-Equal '' $off.Error 'zonder de instelling slaagt de build'
        Assert-Equal 0 $script:HookCalls 'het haakpunt wordt niet aangeroepen'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -notmatch 'Tests na de build') 'geen kop voor tests die niet draaiden'
        Assert-True ($summary -match 'RISE-BUDGET vms=1 ') 'alleen de build-VM'
        Assert-True ($off.Output -match 'Tests na de build: uit') 'het log zegt dat de tests uit staan'
        Assert-Equal (-1) (Get-FirstCallIndex 'vm run-command') 'geen Run Command'
    }

    Invoke-ImageTest -Name 'Build: de tests na de build staan in de configuratie, niet in een omgevingsvariabele' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-hook-env.md'
        $script:HookCalls = 0
        function Invoke-PostBuildTests {
            param([object] $Context)
            $script:HookCalls++
            return [pscustomobject]@{ Passed = $true; TestVms = @(); Lines = @() }
        }
        $previous = $env:RISE_POSTBUILD_TESTS
        try {
            $env:RISE_POSTBUILD_TESTS = 'true'
            Set-FakeAz -Handler (New-BuildHandler)
            $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'e3')) }
            Assert-Equal '' $captured.Error 'de build slaagt'
            Assert-Equal 0 $script:HookCalls 'de omgevingsvariabele telt niet meer'
        }
        finally {
            $env:RISE_POSTBUILD_TESTS = $previous
        }
    }

    Invoke-ImageTest -Name 'Build: een ingevuld haakpunt krijgt de context en telt de test-VM''s, het testnetwerk en de kosten mee' -Action {
        $summaryFile = Join-Path $work 'summary-hook2.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            $script:HookContext = $Context
            $Context.TestVmSink.Add(@{ Size = 'Standard_D4s_v5'; Minutes = 60; Region = 'westeurope'; Gallery = 'rise_exam_primary' })
            return [pscustomobject]@{ Passed = $true; TestVms = @($Context.TestVmSink); Lines = @('- Rooktest geslaagd', '  - een regel van de test-VM') }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'f')) }
        Assert-Equal '' $captured.Error 'de build slaagt met een werkend haakpunt'
        Assert-Equal '2026.12.2' $script:HookContext.ImageVersion 'het haakpunt krijgt de versie'
        Assert-Equal 2 @($script:HookContext.Versions).Count 'en de versies per gallery'
        Assert-Equal $runGroup $script:HookContext.RunResourceGroup 'en de resource group van de run'
        Assert-Equal 'rise' $script:HookContext.RunTags['rise-owner'] 'en de tags van de run'
        Assert-True ($script:HookContext.RunTags.Contains('rise-run')) 'ook het run-nummer'
        Assert-True ($script:HookContext.TestVmTemplate.EndsWith('test-vm.json')) 'en het gecompileerde sjabloon van de test-VM'
        Assert-True ($null -ne $script:HookContext.Sleep -and $null -ne $script:HookContext.Clock) 'en de klok en het wachten van de run'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'RISE-BUDGET vms=2 ') 'build-VM en test-VM'
        Assert-True ($summary -match '### Tests na de build\s+- Rooktest geslaagd\s+  - een regel van de test-VM') 'de regels van de test staan onder een eigen kop'
        Assert-True ($summary -match 'test-VM''s: 1\)') 'de telling noemt een test-VM'
        Assert-True ($summary -match 'testnetwerk van de test-VM''s \(NAT gateway en openbaar IP\) EUR 0\.05') 'de kosten van het testnetwerk staan erin'
        Assert-True ($summary -match 'RISE-BUDGET vms=2 eur=0\.6\d') 'de kosten tellen de build-VM van 30 minuten, de test-VM van een uur en het testnetwerk'
        Assert-True ($summary -match "VM's EUR 0\.5\d met de Windows-meter") 'de VM''s apart'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Build: mislukte tests, of een haakpunt dat stukgaat, laten de build mislukken en tellen de VM''s toch mee' -Action {
        $summaryFile = Join-Path $work 'summary-hook3.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            return [pscustomobject]@{ Passed = $false; TestVms = @(); Lines = @('- Test-VM 1: MISLUKT') }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $failed = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'g')) }
        Assert-True ($failed.Error -match 'niet geslaagd') 'mislukte tests laten de build mislukken'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'Test-VM 1: MISLUKT') 'de regels van de mislukte test staan in de samenvatting'
        Assert-True ($summary -match '\| Resultaat \| mislukt \|') 'de samenvatting meldt de mislukking'

        function Invoke-PostBuildTests {
            param([object] $Context)
            $Context.TestVmSink.Add(@{ Size = 'Standard_D4s_v5'; Minutes = 30 })
            throw 'onverwachte fout in het haakpunt'
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $crashed = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'g2')) }
        Assert-True ($crashed.Error -match 'onverwachte fout') 'de fout komt door'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'RISE-BUDGET vms=2 ') 'de test-VM telt mee, ook na een onverwachte fout'
        Assert-True ($summary -match 'onverwachte fout in het haakpunt') 'de samenvatting noemt de fout'
    }

    # Het resultaat van de tests staat als tag rise-tests op elke versie van de run (ImageLifecycle.Lib.ps1), zodat de RISE-kern de nieuwste geslaagde versie kan kiezen. Een gehandhaafde bouw krijgt
    # passed na geslaagde tests; een bouw met de applicatiecontrole (deels) in audit krijgt audit, ook als de tests slaagden; mislukte tests geven failed. Alleen passed meldt de versie als uitvoer van de run.
    Invoke-ImageTest -Name 'Build: slagen de tests van een gehandhaafde bouw, dan krijgt elke versie de tag rise-tests=passed, meldt de run de versie als uitvoer en toont de samenvatting het resultaat en de levenscyclus, zonder iets te verwijderen' -Action {
        $summaryFile = Join-Path $work 'summary-verdict.md'
        $outputFile = Join-Path $work 'output-verdict.txt'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $env:GITHUB_OUTPUT = $outputFile
        $script:CallsAtHook = -1
        function Invoke-PostBuildTests {
            param([object] $Context)
            $script:CallsAtHook = $script:Calls.Count
            return [pscustomobject]@{ Passed = $true; TestVms = @(); Lines = @('- Rooktest geslaagd') }
        }
        $base = New-BuildHandler
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'sig image-version list' -and [string] (Get-OptionValue -Arguments $Arguments -Name '--query') -match 'eol:') {
                if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') {
                    return New-Answer -Json '[{"name":"2026.11.4","eol":"2026-12-10T00:00:00+00:00","tags":{"rise-tests":"passed"}},{"name":"2026.12.2","eol":"2027-01-20T00:00:00+00:00","tags":{"rise-tests":"passed"}}]'
                }
                return New-Answer -Json '[]'
            }
            & $base $Command $Arguments
        }
        $captured = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'v1')) -AppControl @{ mode = 'enforced' } }
        Assert-Equal '' $captured.Error 'de build slaagt'
        $tagCalls = @(Get-TestResultCallIndex -Value 'passed')
        Assert-Equal 2 $tagCalls.Count 'de tag staat op elke versie van de run'
        $galleries = @($tagCalls | ForEach-Object { Get-OptionValue -Arguments $script:CallArgs[$_] -Name '--gallery-name' })
        Assert-True (($galleries -contains 'rise_exam_primary') -and ($galleries -contains 'rise_exam_standby')) 'in beide galleries'
        Assert-True ($tagCalls[0] -ge $script:CallsAtHook -and $script:CallsAtHook -gt 0) "pas nadat de tests klaar zijn (eerste tag: aanroep $($tagCalls[0]), einde van de tests: aanroep $($script:CallsAtHook))"
        Assert-Equal 0 @(Get-TestResultCallIndex -Value 'failed').Count 'niet als failed'
        Assert-Equal 0 @(Get-TestResultCallIndex -Value 'audit').Count 'en niet als audit'
        foreach ($index in $tagCalls) {
            Assert-Equal 'tags.rise-tests=passed' (Get-OptionValue -Arguments $script:CallArgs[$index] -Name '--set') 'een wijziging per aanroep'
            Assert-True (@($script:CallArgs[$index] | Where-Object { $_ -like '--exclude-from-latest*' }).Count -eq 0) 'excludeFromLatest blijft ongemoeid'
        }
        Assert-Equal 'image_version=2026.12.2' (@(Get-Content -LiteralPath $outputFile) -join '|') 'de run meldt de versie als uitvoer voor de taak egress'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '\| Testresultaat op de versies \| rise-tests=passed op 2 versie\(s\) \|') 'het resultaat staat in de samenvatting'
        Assert-True ($summary -match '### Versies in de galleries \(levenscyclus, alleen lezen\)') 'de levenscyclus van de versies'
        Assert-True ($summary -match 'Nieuwste geslaagde versie: 2026\.12\.2 \(einddatum 2027-01-20\)') 'de nieuwste geslaagde versie'
        Assert-True ($summary -match 'Voorbij hun einddatum in gallery rise_exam_primary \(1; niet verwijderd[^)]*\): 2026\.11\.4 \(einddatum 2026-12-10\)') 'de versie voorbij zijn einddatum, zonder verwijdering'
        Assert-True ($summary -notmatch '\| Fout \|') 'geen fout'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
        Assert-Equal (-1) (Get-FirstCallIndex 'sig image-version delete') 'er wordt nooit een versie verwijderd'
    }

    Invoke-ImageTest -Name 'Build: mislukken de tests, dan krijgt elke versie de tag rise-tests=failed en meldt de run geen versie; een tag die niet lukt is dan een waarschuwing en de run mislukt om de tests' -Action {
        $summaryFile = Join-Path $work 'summary-verdict-failed.md'
        $outputFile = Join-Path $work 'output-verdict-failed.txt'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $env:GITHUB_OUTPUT = $outputFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            return [pscustomobject]@{ Passed = $false; TestVms = @(); Lines = @('- Test-VM 1: MISLUKT') }
        }
        $base = New-BuildHandler
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'sig image-version update' -and @($Arguments) -contains 'tags.rise-tests=failed' -and (Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_standby') {
                return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) tijdelijk niet bereikbaar'
            }
            & $base $Command $Arguments
        }
        $captured = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'v2')) -AppControl @{ mode = 'enforced' } }
        Assert-True ($captured.Error -match 'De tests na de build zijn niet geslaagd') 'de run mislukt om de tests, niet om de tag'
        Assert-Equal 2 @(Get-TestResultCallIndex -Value 'failed').Count 'de tag failed is op beide versies geprobeerd'
        Assert-Equal 0 @(Get-TestResultCallIndex -Value 'passed').Count 'nooit passed'
        Assert-True (-not (Test-Path -LiteralPath $outputFile)) 'geen versie als uitvoer: de taak egress draait niet'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '\| Testresultaat op de versies \| rise-tests=failed op 1 versie\(s\) \|') 'het resultaat staat in de samenvatting'
        Assert-True ($summary -match '- Waarschuwing: Het testresultaat \(rise-tests=failed\) staat niet op versie 2026\.12\.2 in rise_exam_standby\.') 'de tag die niet lukte is een waarschuwing'
        Assert-True ($summary -match '### Versies in de galleries') 'de levenscyclus staat er ook na mislukte tests'
    }

    Invoke-ImageTest -Name 'Build: een auditbouw met geslaagde tests krijgt de tag rise-tests=audit en meldt geen versie als uitvoer; zonder tests na de build komt er geen tag' -Action {
        $summaryFile = Join-Path $work 'summary-verdict-audit.md'
        $outputFile = Join-Path $work 'output-verdict-audit.txt'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $env:GITHUB_OUTPUT = $outputFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            return [pscustomobject]@{ Passed = $true; TestVms = @(); Lines = @('- Rooktest geslaagd') }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'v3')) }
        Assert-Equal '' $captured.Error 'een geslaagde auditbouw slaagt'
        Assert-Equal 2 @(Get-TestResultCallIndex -Value 'audit').Count 'beide versies krijgen audit'
        Assert-Equal 0 @(Get-TestResultCallIndex -Value 'passed').Count 'nooit passed: een auditversie is nooit bruikbaar voor een examen'
        Assert-True (-not (Test-Path -LiteralPath $outputFile)) 'geen versie als uitvoer: er komt geen egress-manifest voor een auditversie'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '\| Testresultaat op de versies \| rise-tests=audit op 2 versie\(s\) \|') 'het resultaat staat in de samenvatting'

        $off = Join-Path $work 'output-verdict-off.txt'
        $env:GITHUB_OUTPUT = $off
        Set-FakeAz -Handler (New-BuildHandler)
        $plain = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'v4')) }
        Assert-Equal '' $plain.Error 'zonder tests na de build slaagt de build'
        Assert-Equal 0 (@(Get-TestResultCallIndex -Value 'passed').Count + @(Get-TestResultCallIndex -Value 'failed').Count + @(Get-TestResultCallIndex -Value 'audit').Count) 'zonder tests geen tag: een versie zonder tag is niet getest'
        Assert-True (-not (Test-Path -LiteralPath $off)) 'en geen uitvoer'
    }

    Invoke-ImageTest -Name 'Build: slagen de tests maar lukt de tag rise-tests=passed niet op elke versie, dan mislukt de run (de RISE-kern kan de versie dan niet kiezen) en komt er geen uitvoer' -Action {
        $summaryFile = Join-Path $work 'summary-verdict-tagfail.md'
        $outputFile = Join-Path $work 'output-verdict-tagfail.txt'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $env:GITHUB_OUTPUT = $outputFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            return [pscustomobject]@{ Passed = $true; TestVms = @(); Lines = @('- Rooktest geslaagd') }
        }
        $base = New-BuildHandler
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'sig image-version update' -and @($Arguments) -contains 'tags.rise-tests=passed' -and (Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_standby') {
                return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) tijdelijk niet bereikbaar'
            }
            & $base $Command $Arguments
        }
        $captured = Invoke-Capture -Action { Invoke-BuildWithPostBuild -Context (New-TestContext -WorkDirectory (Join-Path $work 'v5')) -AppControl @{ mode = 'enforced' } }
        Assert-True ($captured.Error -match 'geslaagd, maar het resultaat is niet op elke versie vastgelegd') 'een duidelijke fout'
        Assert-True ($captured.Error -match 'rise_exam_standby') 'met de gallery'
        Assert-True (-not (Test-Path -LiteralPath $outputFile)) 'geen uitvoer: de taak egress draait niet'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match '\| Fout \| .*niet op elke versie vastgelegd') 'de fout staat in de samenvatting'
        Assert-True ($summary -match 'rise-tests=passed op 1 versie\(s\)') 'en hoeveel versies de tag wel kregen'
    }

    Invoke-ImageTest -Name 'Build: de sloten van de galleries en het bouwnetwerk worden alleen gelezen en gemeld' -Action {
        $summaryFile = Join-Path $work 'summary-locks.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        $base = New-BuildHandler
        $script:LockCalls = [System.Collections.Generic.List[string]]::new()
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'lock list') {
                $name = Get-OptionValue -Arguments $Arguments -Name '--resource-group'
                $script:LockCalls.Add($name)
                if ($name -eq 'rg-rise-gallery-primary') { return New-Answer -Json '[{"name":"lock-gallery","level":"CanNotDelete"}]' }
                if ($name -eq 'rg-rise-aibnet') { return New-Answer -ExitCode 1 -Error 'ERROR: (AuthorizationFailed) niet te lezen' }
                return New-Answer -Json '[]'
            }
            & $base $Command $Arguments
        }
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'lk')) }
        Assert-Equal '' $captured.Error 'een slot, of geen, of een lijst die niet te lezen is, laat de build niet mislukken'
        Assert-Equal 3 $script:LockCalls.Count 'twee galleries en het bouwnetwerk'
        Assert-True ($script:LockCalls -contains 'rg-rise-gallery-standby') 'ook de reservegallery'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'Sloten op rg-rise-gallery-primary: lock-gallery \(CanNotDelete\)') 'naam en niveau van het slot'
        Assert-True ($summary -match 'Sloten op rg-rise-gallery-standby: geen') 'geen sloten is geen fout'
        Assert-True ($summary -match 'Sloten op rg-rise-aibnet: niet te lezen') 'een lijst die niet te lezen is, wordt gemeld'
        Assert-True ($summary -match 'maakt of verwijdert nooit een slot') 'de samenvatting zegt dat de pipeline sloten nooit wijzigt'
        foreach ($call in $script:CallArgs) {
            Assert-True (-not (($call -contains 'lock') -and ($call -contains 'create' -or $call -contains 'delete' -or $call -contains 'update'))) 'er is nooit een slot gemaakt, gewijzigd of verwijderd'
        }
    }

    Invoke-ImageTest -Name 'Build: de context weigert een andere branch, een onbekende commit en een vuile werkmap' -Action {
        $context = New-TestContext -WorkDirectory (Join-Path $work 'h')
        $context.Ref = 'refs/heads/andere'
        Assert-Throws { Assert-ImageBuildContext -Context $context } 'hoofdbranch' 'alleen main'
        Assert-True ($null -eq (Assert-ImageBuildContext -Context $context -SkipRefCheck)) 'de controles zonder Azure draaien ook op een andere branch'
        $context.Ref = 'refs/heads/main'
        $context.GitHead = { param($Root) ('b' * 40) }
        Assert-Throws { Assert-ImageBuildContext -Context $context } 'uitgecheckte commit' 'de commit moet kloppen'
        $context.GitHead = { param($Root) $sha }
        $context.GitClean = { param($Root) $false }
        Assert-Throws { Assert-ImageBuildContext -Context $context } 'niet schoon' 'een vuile werkmap wordt geweigerd'
        $context.GitClean = { param($Root) $true }
        $context.CommitSha = 'main'
        Assert-Throws { Assert-ImageBuildContext -Context $context } 'commit-SHA' 'een branchnaam is geen commit'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: sjabloon eerst, dan wachten op de IT_-groep, dan de groep' -Action {
        $summaryFile = Join-Path $work 'summary-clean.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        Set-FakeAz -Handler (New-BuildHandler)
        $script:Existing[$runGroup] = $true
        $script:RunStarted = $true
        $gone = 0
        $baseHandler = $script:FakeHandler
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'group exists' -and (Get-OptionValue -Arguments $Arguments -Name '--name') -eq $stagingName -and $script:TemplateDeleted) {
                $script:GoneChecks++
                return New-Answer -Json $(if ($script:GoneChecks -ge 3) { 'false' } else { 'true' })
            }
            & $baseHandler $Command $Arguments
        }
        $script:GoneChecks = 0
        Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 45 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } *>&1 | Out-Null
        $delete = Get-FirstCallIndex 'image builder delete'
        $groupDelete = Get-FirstCallIndex 'group delete'
        Assert-True ($delete -gt 0 -and $groupDelete -gt $delete) 'eerst het sjabloon, dan de groep'
        Assert-Equal $runGroup (Get-OptionValue -Arguments $script:CallArgs[$groupDelete] -Name '--name') 'alleen de groep van deze run'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'verdwenen na het verwijderen van het sjabloon: ja') 'P-12: de groep verdwijnt met het sjabloon'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
        Assert-True ($summary.Contains('IT_rg-riseproof-image-1234567890_it-rise_<id>')) 'de IT_-groep staat erin met <id>'
        Assert-True ($summary -match 'resources in de staging-groep voor het verwijderen: Microsoft\.ContainerInstance/containerGroups \(1\), Microsoft\.Storage/storageAccounts \(1\)') 'wat er in de staging-groep stond'
        Assert-True ($summary -match 'resources in de staging-groep daarna: groep verdwenen') 'de groep is weg met alles erin'
        Assert-True ($summary -match 'Container Instance: aanwezig voor het verwijderen: ja; daarna: weg') 'de Container Instance is opgeruimd'
        Assert-True ($summary -match 'Opruimen van sjabloon, Container Instance en IT_-groep: geslaagd') 'de samenvatting zegt dat het opruimen slaagde'
        Assert-True ($summary -notmatch 'slot op de resource group') 'zonder probleem geen verwijzing naar het slot'
        Assert-True ($summary.Contains('Microsoft.VirtualMachineImages/imageTemplates/delete: gelukt')) 'de acties van het opruimen staan in de lijst'
        $activityCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'monitor activity-log') { $i } })
        Assert-Equal 2 $activityCalls.Count 'het logboek van de groep van de run en van de staging-groep'
        Assert-True ($activityCalls[0] -gt $groupDelete) 'het logboek is gelezen na het verwijderen'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: de test-VM''s gaan expliciet weg, voor het sjabloon en de groep' -Action {
        $summaryFile = Join-Path $work 'summary-clean-vm.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        Set-FakeAz -Handler (New-BuildHandler)
        $script:Existing[$runGroup] = $true
        $script:RunStarted = $true
        $baseHandler = $script:FakeHandler
        $script:VmsLeft = @('vm-risetest-1', 'vm-risetest-2')
        $script:GoneChecks = 0
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            switch ($Command) {
                'vm list' { return New-Answer -Json (ConvertTo-Json -InputObject @($script:VmsLeft) -Compress) }
                'vm delete' {
                    $vmName = Get-OptionValue -Arguments $Arguments -Name '--name'
                    if ($vmName -eq 'vm-risetest-2') { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM is bezig' }
                    $script:VmsLeft = @($script:VmsLeft | Where-Object { $_ -ne $vmName })
                    return $null
                }
                'group exists' {
                    if ((Get-OptionValue -Arguments $Arguments -Name '--name') -eq $stagingName -and $script:TemplateDeleted) {
                        $script:GoneChecks++
                        return New-Answer -Json $(if ($script:GoneChecks -ge 2) { 'false' } else { 'true' })
                    }
                    & $baseHandler $Command $Arguments
                }
                default { & $baseHandler $Command $Arguments }
            }
        }
        Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 45 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } *>&1 | Out-Null
        $vmDelete = Get-FirstCallIndex 'vm delete'
        $templateDelete = Get-FirstCallIndex 'image builder delete'
        $groupDelete = Get-FirstCallIndex 'group delete'
        Assert-True ($vmDelete -gt 0 -and $vmDelete -lt $templateDelete -and $templateDelete -lt $groupDelete) 'eerst de VM''s, dan het sjabloon, dan de groep'
        $deletedVms = @($script:CallArgs | Where-Object { $_[0] -eq 'vm' -and $_[1] -eq 'delete' } | ForEach-Object { Get-OptionValue -Arguments $_ -Name '--name' })
        Assert-Equal 2 $deletedVms.Count 'elke VM in de groep van de run'
        foreach ($call in @($script:CallArgs | Where-Object { $_[0] -eq 'vm' -and $_[1] -eq 'delete' })) {
            Assert-Equal $runGroup (Get-OptionValue -Arguments $call -Name '--resource-group') 'alleen in de groep van deze run'
            Assert-True ($call -contains '--yes') 'zonder vraag'
        }
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match "Test-VM's in de groep voor het opruimen: 2; expliciet verwijderd: 1 \(vm-risetest-1\)") 'de samenvatting telt de VM''s'
        Assert-True ($summary -match 'NIET expliciet verwijderd: VM vm-risetest-2') 'een VM die niet weggaat, wordt genoemd'
        Assert-True ($summary -match 'Opruimen van sjabloon, Container Instance en IT_-groep: geslaagd') 'de groep verdwijnt toch met alles erin'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: blijft de IT_-groep staan, dan mislukt de stap en blijft de groep van de run' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean2.md'
        Reset-FakeClock
        Set-FakeAz -Handler (New-BuildHandler)
        $script:Existing[$runGroup] = $true
        $script:RunStarted = $true
        $script:ActivityByGroup[$stagingName] = @($script:ActivityByGroup[$stagingName]) + @(@{ operation = 'Microsoft.ContainerInstance/containerGroups/delete'; status = 'Failed'; sub = 'Conflict'; message = $script:LockMessage })
        $baseHandler = $script:FakeHandler
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'group exists' -and (Get-OptionValue -Arguments $Arguments -Name '--name') -eq $stagingName) { return New-Answer -Json 'true' }
            & $baseHandler $Command $Arguments
        }
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 2 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
        Assert-True ($captured.Error -match 'achtergebleven') 'de stap faalt als er iets achterblijft'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'de groep van de run blijft staan zolang de staging-groep er is'
        $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        Assert-True ($summary -match 'NIET opgeruimd') 'de samenvatting zegt wat blijft staan'
        Assert-True ($summary -match 'resources in de staging-groep daarna: Microsoft\.ContainerInstance/containerGroups \(1\), Microsoft\.Storage/storageAccounts \(1\)') 'de samenvatting zegt wat er in de staging-groep blijft'
        Assert-True ($summary -match 'Container Instance: aanwezig voor het verwijderen: ja; daarna: nog aanwezig \(1\)') 'de Container Instance blijft staan'
        Assert-True ($summary -match 'Opruimen van sjabloon, Container Instance en IT_-groep: NIET geslaagd') 'de samenvatting zegt dat het opruimen niet slaagde'
        Assert-True ($summary -match 'slot op de resource group van het bouwnetwerk kan het opruimen van de Container Instance blokkeren') 'de samenvatting noemt het slot als mogelijke oorzaak'
        Assert-True ($summary.Contains('Microsoft.ContainerInstance/containerGroups/delete: MISLUKT (Conflict: foutcode(s): ScopeLocked)')) 'de mislukte actie met de HTTP-status en de foutcode uit het logboek'
        Assert-True ($summary -notmatch 'vnet-rise-aib|cannot perform delete|following scope') 'de tekst van het logboek staat er niet in, ook niet het scope'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: een groep die niet bestaat is niets te doen' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean3.md'
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' }
        Assert-Equal '' $captured.Error 'geen fout'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'niets verwijderd'
    }

    Invoke-ImageTest -Name 'Herstelrun: alleen objecten van het project, met de tags die bij de naam passen en ouder dan het aantal uren' -Action {
        $summaryFile = Join-Path $work 'summary-left.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        $old = $baseTime.AddHours(-10).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        $young = $baseTime.AddHours(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        $groups = @(
            [ordered]@{ name = 'rg-riseproof-image-1'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '1'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-2'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '2'; 'rise-created-utc' = $young } },
            [ordered]@{ name = 'rg-riseproof-image-3'; tags = [ordered]@{ 'rise-run' = '3'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-4'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '4' } },
            [ordered]@{ name = 'rg-riseproof-image-5'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-6'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '99'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-7'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '7'; 'rise-created-utc' = 'gisteren' } },
            [ordered]@{ name = 'rg-riseproof-image-abc'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = 'abc'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-12-x'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '12'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-13'; tags = $null },
            [ordered]@{ name = 'rg-van-een-ander'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '1'; 'rise-created-utc' = $old } },
            # De groepen van de proef van de engine (rg-riseproof-r<run>a<poging>-<regio>) kunnen tijdens een image-run bestaan en dezelfde tags hebben: de herstelrun raakt ze niet.
            [ordered]@{ name = 'rg-riseproof-r1234567890a1-westeurope'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-r1234567891a2-northeurope'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '1234567891'; 'rise-created-utc' = $old } },
            [ordered]@{ name = "IT_rg-riseproof-image-9_it-rise_$stagingId"; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '9'; 'rise-created-utc' = $old } },
            [ordered]@{ name = "IT_rg-riseproof-image-8_it-rise_$stagingId"; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '77'; 'rise-created-utc' = $old } },
            [ordered]@{ name = "IT_rg-riseproof-image-10_it-rise_$stagingId"; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'IT_rg-ander_it_x'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '5'; 'rise-created-utc' = $old } }
        )
        $script:Alive = @{}
        foreach ($group in $groups) { $script:Alive[$group.name] = $true }
        $groupJson = ($groups | ConvertTo-Json -Depth 6 -Compress)
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            switch ($Command) {
                'group list' { return New-Answer -Json $groupJson }
                'group exists' { $n = Get-OptionValue -Arguments $Arguments -Name '--name'; return New-Answer -Json $(if ($script:Alive.ContainsKey($n) -and $script:Alive[$n]) { 'true' } else { 'false' }) }
                'image builder list' { return New-Answer -Json '[]' }
                'group delete' { $script:Alive[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $false; return $null }
                default { return $null }
            }
        }
        Invoke-LeftoverCleanup -OlderThanHours 3 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } *>&1 | Out-Null
        $deleted = @($script:CallArgs | Where-Object { $_[0] -eq 'group' -and $_[1] -eq 'delete' } | ForEach-Object { Get-OptionValue -Arguments $_ -Name '--name' })
        Assert-Equal 2 $deleted.Count 'twee objecten verwijderd'
        Assert-True ($deleted -contains 'rg-riseproof-image-1') 'de oude groep met alle tags'
        Assert-True ($deleted -contains "IT_rg-riseproof-image-9_it-rise_$stagingId") 'de achtergebleven staging-groep met alle tags'
        foreach ($untouched in 'rg-riseproof-image-2', 'rg-riseproof-image-3', 'rg-riseproof-image-4', 'rg-riseproof-image-5', 'rg-riseproof-image-6', 'rg-riseproof-image-7',
            'rg-riseproof-image-abc', 'rg-riseproof-image-12-x', 'rg-riseproof-image-13', 'rg-van-een-ander', 'IT_rg-ander_it_x', "IT_rg-riseproof-image-8_it-rise_$stagingId", "IT_rg-riseproof-image-10_it-rise_$stagingId",
            'rg-riseproof-r1234567890a1-westeurope', 'rg-riseproof-r1234567891a2-northeurope') {
            Assert-True ($deleted -notcontains $untouched) "$untouched blijft staan"
        }
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
        Assert-True ($summary -match 'jonger dan 3 uur') 'de samenvatting zegt waarom iets is overgeslagen'
        Assert-True ($summary -match 'rg-riseproof-image-3 heeft de tag rise-owner=rise niet') 'zonder eigenaarstag blijft een groep staan'
        Assert-True ($summary -match 'rg-riseproof-image-4 heeft geen leesbare tag rise-created-utc') 'zonder leeftijd blijft een groep staan'
        Assert-True ($summary -match 'rg-riseproof-image-7 heeft geen leesbare tag rise-created-utc') 'een onleesbare leeftijd telt als geen leeftijd'
        Assert-True ($summary -match 'tag rise-run van rg-riseproof-image-5 past niet bij de naam') 'zonder rise-run blijft een groep staan'
        Assert-True ($summary -match 'tag rise-run van rg-riseproof-image-6 past niet bij de naam') 'met de rise-run van een andere run blijft een groep staan'
        Assert-True ($summary -match 'niet de naam van een groep van een run') 'een naam die niet de vorm van een groep van een run heeft, blijft staan'

        $script:Alive = @{}
        foreach ($group in $groups) { $script:Alive[$group.name] = $true }
        Invoke-LeftoverCleanup -OlderThanHours 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } *>&1 | Out-Null
        $everything = @($script:CallArgs | Where-Object { $_[0] -eq 'group' -and $_[1] -eq 'delete' } | ForEach-Object { Get-OptionValue -Arguments $_ -Name '--name' })
        Assert-True ($everything -contains 'rg-riseproof-image-2') 'met 0 uur telt de leeftijd niet'
        Assert-True ($everything -notcontains 'rg-riseproof-image-4' -and $everything -notcontains 'rg-riseproof-image-7') 'maar een leesbare leeftijd is er altijd bij nodig, ook met 0 uur'
        Assert-True ($everything -notcontains 'rg-riseproof-image-3' -and $everything -notcontains 'rg-van-een-ander') 'zonder tag of voorvoegsel blijft het staan'
        Assert-True ($everything -notcontains 'rg-riseproof-r1234567890a1-westeurope' -and $everything -notcontains 'rg-riseproof-r1234567891a2-northeurope') 'de groepen van de proef van de engine blijven staan, ook met alle tags en zonder leeftijdsgrens'
        Assert-Throws { Invoke-LeftoverCleanup -OlderThanHours 5000 } 'tussen 0 en 720' 'het aantal uren is begrensd'
    }

    Invoke-ImageTest -Name 'Build: de groepen van de galleries en het bouwnetwerk moeten van de installatie zijn voordat er iets naartoe gaat' -Action {
        $cases = @(
            @{ Name = 'zonder rise-purpose'; Tags = @{ 'rg-rise-gallery-primary' = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' } }; Expect = 'rg-rise-gallery-primary.*de tag rise-purpose ontbreekt \(verwacht: gallery\)' },
            @{ Name = 'zonder rise-owner'; Tags = @{ 'rg-rise-gallery-standby' = [ordered]@{ 'rise-purpose' = 'gallery' } }; Expect = 'rg-rise-gallery-standby.*de tag rise-owner=rise ontbreekt' },
            @{ Name = 'zonder tags'; Tags = @{ 'rg-rise-aibnet' = $null }; Expect = 'rg-rise-aibnet.*de tag rise-owner=rise ontbreekt; de tag rise-purpose ontbreekt \(verwacht: image-network\)' },
            @{ Name = 'met het doel van een ander soort groep'; Tags = @{ 'rg-rise-aibnet' = [ordered]@{ 'rise-owner' = 'rise'; 'rise-purpose' = 'gallery' } }; Expect = 'rg-rise-aibnet.*de tag rise-purpose is gallery en moet image-network zijn' },
            @{ Name = 'met een eigenaar die geen rise is'; Tags = @{ 'rg-rise-gallery-primary' = [ordered]@{ 'rise-owner' = 'iemand-anders'; 'rise-purpose' = 'gallery' } }; Expect = 'rg-rise-gallery-primary.*de tag rise-owner=rise ontbreekt' }
        )
        $number = 0
        foreach ($case in $cases) {
            $number++
            $env:GITHUB_STEP_SUMMARY = Join-Path $work "summary-provenance-$number.md"
            Set-FakeAz -Handler (New-BuildHandler -GroupTags $case.Tags)
            $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work "pv$number")) }
            Assert-True ($captured.Error -match 'niet zoals de eenmalige installatie hem maakt') "$($case.Name): de melding legt uit wat er mist"
            Assert-True ($captured.Error -match $case.Expect) "$($case.Name): de melding noemt de groep en de tag: $($captured.Error)"
            Assert-Equal (-1) (Get-FirstCallIndex 'deployment group create') "$($case.Name): er is niets naar een groep geschreven"
            Assert-Equal (-1) (Get-FirstCallIndex 'group create') "$($case.Name): er is geen groep gemaakt"
            Assert-Equal (-1) (Get-FirstCallIndex 'image builder run') "$($case.Name): de build is niet gestart"
        }
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-provenance-free.md'
        Set-FakeAz -Handler (New-BuildHandler -GroupTags @{ 'rg-rise-gallery-primary' = [ordered]@{ 'rise-owner' = 'rise'; 'rise-purpose' = 'Geheime tekst van iemand' } })
        $free = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'pvfree')) }
        Assert-True ($free.Error -match 'de tag rise-purpose is \(andere waarde, niet getoond\) en moet gallery zijn') 'een andere waarde wordt niet getoond'
        Assert-True ($free.Error -notmatch 'Geheime') 'vrije tekst uit een tag komt niet in de melding'
    }

    Invoke-ImageTest -Name 'Build: de groep van de run wordt alleen gemaakt als hij nog niet bestaat en wordt nooit overgenomen' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-existing-run-group.md'
        Set-FakeAz -Handler (New-BuildHandler)
        $script:Existing[$runGroup] = $true
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'rg1')) }
        Assert-True ($captured.Error -match 'bestaat al.*neemt een bestaande groep niet over') 'een duidelijke melding: geen overname'
        Assert-Equal (-1) (Get-FirstCallIndex 'group create') 'az group create is niet aangeroepen: dat zou de tags van een bestaande groep wijzigen'
        Assert-Equal 3 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'het sjabloon is niet uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'image builder run') 'de build is niet gestart'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'er is niets verwijderd'

        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-wrong-run-tags.md'
        Set-FakeAz -Handler (New-BuildHandler -GroupTags @{ $runGroup = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '5' } })
        $wrong = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'rg2')) }
        Assert-True ($wrong.Error -match 'na het maken niet de tags van deze run.*hoort bij een andere run') 'tags die niet van deze run zijn, worden na het maken herkend'
        Assert-Equal 3 @($script:Calls | Where-Object { $_ -eq 'deployment group create' }).Count 'het sjabloon wordt niet in zo''n groep uitgerold'
        Assert-Equal (-1) (Get-FirstCallIndex 'image builder run') 'de build is niet gestart'
        Assert-True ($wrong.Error -notmatch '\b5\b') 'de waarde van een tag komt niet in de melding'
    }

    function New-ScriptedShowHandler {
        param([string[]] $State)

        $script:ScriptedStates = [System.Collections.Generic.Queue[string]]::new()
        foreach ($item in $State) { $script:ScriptedStates.Enqueue($item) }
        $script:LastScripted = $State[$State.Count - 1]
        $script:ScriptedBase = New-BuildHandler
        $script:Existing[$runGroup] = $true
        $script:RunStarted = $true
        return {
            param($Command, $Arguments)
            if ($Command -eq 'image builder show') {
                $current = if ($script:ScriptedStates.Count -gt 0) { $script:ScriptedStates.Dequeue() } else { $script:LastScripted }
                $template = [ordered]@{
                    name = 'it-rise'
                    exactStagingResourceGroup = "/subscriptions/$subscription/resourceGroups/$stagingName"
                    source = [ordered]@{ type = 'PlatformImage'; exactVersion = '26200.1234.5678' }
                }
                if ($current) {
                    $template['lastRunStatus'] = [ordered]@{ runState = $current; runSubState = 'Customizing'; message = ''; startTime = $script:Now.AddMinutes(-30).ToString('o') }
                }
                return New-Answer -Json ($template | ConvertTo-Json -Depth 8 -Compress)
            }
            & $script:ScriptedBase $Command $Arguments
        }
    }

    Invoke-ImageTest -Name 'Opruimen van de run: een lopende build wordt eerst geannuleerd en het sjabloon pas verwijderd na een eindstatus' -Action {
        $summaryFile = Join-Path $work 'summary-cancel-first.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        Set-FakeAz -Handler (New-ScriptedShowHandler -State @('Running', 'Running', 'Canceling', 'Canceled'))
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
        Assert-Equal '' $captured.Error 'het opruimen slaagt'
        $cancel = Get-FirstCallIndex 'image builder cancel'
        $delete = Get-FirstCallIndex 'image builder delete'
        $groupDelete = Get-FirstCallIndex 'group delete'
        Assert-True ($cancel -gt 0 -and $delete -gt $cancel -and $groupDelete -gt $delete) 'eerst annuleren, dan het sjabloon, dan de groep'
        Assert-Equal 1 @($script:Calls | Where-Object { $_ -eq 'image builder cancel' }).Count 'een aanvraag om te annuleren'
        $showsBetween = @(for ($i = $cancel + 1; $i -lt $delete; $i++) { if ($script:Calls[$i] -eq 'image builder show') { $i } })
        Assert-True ($showsBetween.Count -ge 2) 'tussen annuleren en verwijderen wordt de status gelezen tot er een eindstatus is'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'de build draaide nog \(staat Running\)\. Annuleren aangevraagd: ja; eindstatus: Canceled') 'de samenvatting meldt het annuleren en de eindstatus'
        Assert-True ($summary -match 'Opruimen van sjabloon, Container Instance en IT_-groep: geslaagd') 'en dat het opruimen slaagde'

        Reset-FakeClock
        Set-FakeAz -Handler (New-ScriptedShowHandler -State @('Canceling', 'Canceled'))
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-canceling.md'
        $second = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
        Assert-Equal '' $second.Error 'ook een build die al wordt geannuleerd, wordt opgeruimd'
        Assert-Equal (-1) (Get-FirstCallIndex 'image builder cancel') 'een build in de staat Canceling krijgt geen tweede aanvraag'
        Assert-True ((Get-FirstCallIndex 'image builder delete') -gt 0) 'het sjabloon wordt daarna verwijderd'

        foreach ($quiet in @(@('Succeeded'), @('Failed'), @('Canceled'), @('PartiallySucceeded'), @(''))) {
            Reset-FakeClock
            Set-FakeAz -Handler (New-ScriptedShowHandler -State $quiet)
            $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-quiet.md'
            $done = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
            Assert-Equal '' $done.Error "een sjabloon in de staat '$($quiet[0])' wordt opgeruimd"
            Assert-Equal (-1) (Get-FirstCallIndex 'image builder cancel') "geen annuleren bij de staat '$($quiet[0])' (een eindstatus of een build die nooit liep)"
            Assert-True ((Get-FirstCallIndex 'image builder delete') -gt 0) "het sjabloon in de staat '$($quiet[0])' wordt verwijderd"
        }
    }

    Invoke-ImageTest -Name 'Opruimen van de run: heeft de build na het annuleren geen eindstatus, dan blijft het sjabloon en de groep staan en mislukt de stap' -Action {
        $summaryFile = Join-Path $work 'summary-cancel-stuck.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        Set-FakeAz -Handler (New-ScriptedShowHandler -State @('Running', 'Canceling'))
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -CancelWaitMinutes 3 -ActivityDelaySeconds 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
        Assert-True ($captured.Error -match 'achtergebleven') 'de stap faalt'
        Assert-True ((Get-FirstCallIndex 'image builder cancel') -gt 0) 'er is wel geannuleerd'
        Assert-Equal (-1) (Get-FirstCallIndex 'image builder delete') 'het sjabloon is niet verwijderd terwijl de build nog draaide'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'de groep van de run blijft staan'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'is NIET verwijderd: de build had na het annuleren geen eindstatus') 'de samenvatting zegt waarom'
        Assert-True ($summary -match 'eindstatus: nog geen na') 'en dat er geen eindstatus kwam'
        Assert-True ($summary -match 'NIET opgeruimd: sjabloon it-rise: de build draait nog na het annuleren') 'en wat er blijft staan'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: een groep die niet van deze run is, wordt niet aangeraakt' -Action {
        $cases = @(
            @{ Name = 'met de rise-run van een andere run'; Tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-run' = '999' }; Expect = 'hoort bij een andere run' },
            @{ Name = 'zonder rise-run'; Tags = [ordered]@{ 'rise-owner' = 'rise' }; Expect = 'de tag rise-run ontbreekt' },
            @{ Name = 'zonder rise-owner'; Tags = [ordered]@{ 'rise-run' = '1234567890' }; Expect = 'de tag rise-owner=rise ontbreekt' },
            @{ Name = 'zonder tags'; Tags = $null; Expect = 'de tag rise-owner=rise ontbreekt' }
        )
        $number = 0
        foreach ($case in $cases) {
            $number++
            $summaryFile = Join-Path $work "summary-refuse-$number.md"
            $env:GITHUB_STEP_SUMMARY = $summaryFile
            Reset-FakeClock
            Set-FakeAz -Handler (New-BuildHandler -GroupTags @{ $runGroup = $case.Tags })
            $script:Existing[$runGroup] = $true
            $script:RunStarted = $true
            $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 }
            Assert-True ($captured.Error -match 'niet de tags van deze run') "$($case.Name): de stap weigert"
            Assert-True ($captured.Error -match $case.Expect) "$($case.Name): de melding noemt wat er mist"
            foreach ($forbidden in 'group delete', 'image builder delete', 'image builder cancel', 'vm delete') {
                Assert-Equal (-1) (Get-FirstCallIndex $forbidden) "$($case.Name): geen aanroep van $forbidden"
            }
            Assert-True ((Get-Content -LiteralPath $summaryFile -Raw) -match 'GEWEIGERD') "$($case.Name): de samenvatting meldt de weigering"
        }
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-refuse-unreadable.md'
        Set-FakeAz -Handler {
            param($Command, $Arguments)
            if ($Command -eq 'group show') { return New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client '$stagingId' does not have authorization" }
            return $null
        }
        $unreadable = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 }
        Assert-True ($unreadable.Error -match 'niet te lezen.*Er is niets verwijderd') 'een groep die niet te lezen is, wordt ook niet verwijderd'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'niets verwijderd'
    }

    Invoke-ImageTest -Name 'Opruimen: de pipeline verwijdert alleen groepen met het voorvoegsel van het project' -Action {
        Set-FakeAz -Handler (New-BuildHandler)
        Assert-Throws { Remove-AzRunResourceGroup -Name 'rg-rise-gallery-primary' } 'rg-riseproof-image-' 'een gallery-groep wordt nooit verwijderd'
        Assert-Throws { Remove-AzRunResourceGroup -Name 'rg-andere' } 'rg-riseproof-image-' 'een vreemde groep ook niet'
        Assert-Throws { Remove-AzRunResourceGroup -Name 'rg-riseproof-r1234567890a1-westeurope' } 'rg-riseproof-image-' 'een groep van de proef van de engine ook niet'
        Assert-Throws { Remove-AzOrphanStagingGroup -Name 'IT_rg-rise-gallery-primary_x' } 'IT_rg-riseproof-image-' 'een vreemde IT_-groep ook niet'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'er is niets aan az doorgegeven'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    $env:GITHUB_STEP_SUMMARY = $previousSummary
    $env:GITHUB_OUTPUT = $previousOutput
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
