Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-ImageBuild.ps1')
. (Join-Path $buildRoot 'Invoke-ImageCleanup.ps1')

$subscription = '00000000-0000-0000-0000-000000000101'
$stagingId = '00000000-0000-0000-0000-000000000777'
$sha = ('a' * 40)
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
    param([bool] $PostBuildTests = $false, [string] $WorkDirectory)

    Reset-FakeClock
    return New-ImageBuildContext -Config 'image/config/rise-test.json' -Repository 'tinodo/rise' -CommitSha $sha `
        -Ref 'refs/heads/main' -RunId '1234567890' -RunAttempt 1 -WorkDirectory $WorkDirectory -RepositoryRoot (Get-RepositoryRoot) `
        -PostBuildTests $PostBuildTests `
        -Bicep { param($File, $Out) [IO.File]::WriteAllText($Out, '{}') } `
        -GitHead { param($Root) $sha } -GitClean { param($Root) $true } `
        -Sleep { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) } `
        -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now }
}

function New-BuildHandler {
    param(
        [hashtable] $Missing = @{},
        [string] $FinalState = 'Succeeded',
        [int] $RunningPolls = 2,
        [string] $Message = '',
        [hashtable] $ProviderState = @{},
        [switch] $UnreadableActivityLog
    )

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
    $script:LockMessage = "ScopeLocked: The scope '/subscriptions/$subscription/resourcegroups/rg-rise-aibnet/providers/Microsoft.Network/virtualNetworks/vnet-rise-aib' cannot perform delete operation because following scope(s) are locked"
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
            'sig image-version list' {
                if ((Get-OptionValue -Arguments $Arguments -Name '--gallery-name') -eq 'rise_exam_primary') { return New-Answer -Json '["2026.12.1","2026.11.4"]' }
                return New-Answer -Json '[]'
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
                    [ordered]@{ name = 'gallery-1'; provisioningState = 'Succeeded'; artifactId = "/subscriptions/$subscription/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam/versions/2026.12.2" },
                    [ordered]@{ name = 'gallery-2'; provisioningState = 'Succeeded'; artifactId = "/subscriptions/$subscription/resourceGroups/rg-rise-gallery-standby/providers/Microsoft.Compute/galleries/rise_exam_standby/images/rise-win11-exam/versions/2026.12.2" }
                )
                return New-Answer -Json ($outputs | ConvertTo-Json -Depth 5 -Compress)
            }
            'group show' {
                $group = [ordered]@{ name = $stagingName; managedBy = "/subscriptions/$subscription/resourceGroups/x/providers/Microsoft.VirtualMachineImages/imageTemplates/it-rise"; tags = [ordered]@{ imageTemplateName = 'it-rise'; 'rise-owner' = 'rise'; trace = $stagingId } }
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

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousDisk = $env:RISE_DISK_CONTROLLERS
$env:AZURE_SUBSCRIPTION_ID = $subscription
$env:RISE_DISK_CONTROLLERS = ''
try {
    Invoke-ImageTest -Name 'Build: de volgorde van de Azure-stappen, het versienummer en de samenvatting zonder ID''s' -Action {
        $summaryFile = Join-Path $work 'summary.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-BuildHandler)
        $context = New-TestContext -WorkDirectory (Join-Path $work 'a')
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context }
        Assert-Equal '' $captured.Error 'de build slaagt'

        $groupExists = Get-FirstCallIndex 'group exists'
        $network = Get-FirstCallIndex 'deployment group create'
        $galleryOne = Get-FirstCallIndex 'deployment group create' $network
        $galleryTwo = Get-FirstCallIndex 'deployment group create' $galleryOne
        $versions = Get-FirstCallIndex 'sig image-version list'
        $groupCreate = Get-FirstCallIndex 'group create'
        $template = Get-FirstCallIndex 'deployment group create' $galleryTwo
        $run = Get-FirstCallIndex 'image builder run'
        $show = Get-FirstCallIndex 'image builder show' $run
        $runs = Get-FirstCallIndex 'image builder show-runs'
        $update = Get-FirstCallIndex 'sig image-version update'
        $order = @($groupExists, $network, $galleryOne, $galleryTwo, $versions, $groupCreate, $template, $run, $show, $runs, $update)
        Assert-True (@($order | Where-Object { $_ -lt 0 }).Count -eq 0) 'elke stap komt voor'
        for ($i = 1; $i -lt $order.Count; $i++) { Assert-True ($order[$i] -gt $order[$i - 1]) "stap $i komt na stap $($i - 1)" }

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

        $providerCalls = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'provider show') { $i } })
        Assert-Equal 7 $providerCalls.Count 'alle zeven resource providers zijn gelezen'
        Assert-True ($providerCalls[-1] -lt $groupExists) 'de providers zijn gelezen voordat de groepen zijn gecontroleerd'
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
        $message = "Failed: AuthorizationFailed ($stagingId) does not have authorization to perform action 'Microsoft.Network/virtualNetworks/subnets/join/action'"
        Set-FakeAz -Handler (New-BuildHandler -FinalState 'Failed' -Message $message)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'c')) }
        Assert-True ($captured.Error -match 'Failed') 'de fout noemt de staat'
        Assert-True (-not (Test-TextContainsGuid -Text $captured.Error)) 'de fout bevat geen ID'
        Assert-Equal (-1) (Get-FirstCallIndex 'sig image-version update') 'bij een mislukte run geen metadata'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'RISE-BUDGET vms=1 ') 'de build-VM telt mee'
        Assert-True ($summary.Contains('Microsoft.Network/virtualNetworks/subnets/join/action')) 'de rolactie die ontbrak'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Build: de wachtlus is begrensd; na de tijdslimiet wordt de run geannuleerd' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-timeout.md'
        Set-FakeAz -Handler (New-BuildHandler -RunningPolls 100000)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -WorkDirectory (Join-Path $work 'd')) }
        Assert-True ($captured.Error -match 'langer dan 270 minuten') 'tijdslimiet: bouwtijd 240 plus 30 minuten'
        Assert-True ((Get-FirstCallIndex 'image builder cancel') -gt 0) 'de run wordt geannuleerd'
        Assert-True ($script:ShowCount -le 400) 'het aantal metingen is begrensd'
    }

    Invoke-ImageTest -Name 'Build: het haakpunt voor de tests na de build is uit, en bij aanzetten zonder inhoud een duidelijke fout' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-hook.md'
        $script:HookCalls = 0
        Set-FakeAz -Handler (New-BuildHandler)
        $off = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -PostBuildTests $false -WorkDirectory (Join-Path $work 'e1')) }
        Assert-Equal '' $off.Error 'zonder de vlag slaagt de build'
        Set-FakeAz -Handler (New-BuildHandler)
        $on = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -PostBuildTests $true -WorkDirectory (Join-Path $work 'e2')) }
        Assert-True ($on.Error -match 'nog niet gebouwd') 'met de vlag en zonder inhoud stopt de build met een duidelijke melding'
    }

    Invoke-ImageTest -Name 'Build: een ingevuld haakpunt telt de test-VM''s en de kosten mee' -Action {
        $summaryFile = Join-Path $work 'summary-hook2.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        function Invoke-PostBuildTests {
            param([object] $Context)
            $script:HookContext = $Context
            return [pscustomobject]@{ Passed = $true; TestVms = @(@{ Size = 'Standard_D4s_v5'; Minutes = 60 }); Lines = @('Rooktest geslaagd') }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -PostBuildTests $true -WorkDirectory (Join-Path $work 'f')) }
        Assert-Equal '' $captured.Error 'de build slaagt met een werkend haakpunt'
        Assert-Equal '2026.12.2' $script:HookContext.ImageVersion 'het haakpunt krijgt de versie'
        Assert-Equal 2 @($script:HookContext.Versions).Count 'en de versies per gallery'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True ($summary -match 'RISE-BUDGET vms=2 ') 'build-VM en test-VM'
        Assert-True ($summary.Contains('Rooktest geslaagd')) 'de regels van de test staan in de samenvatting'
        function Invoke-PostBuildTests {
            param([object] $Context)
            return [pscustomobject]@{ Passed = $false; TestVms = @(); Lines = @() }
        }
        Set-FakeAz -Handler (New-BuildHandler)
        $failed = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-TestContext -PostBuildTests $true -WorkDirectory (Join-Path $work 'g')) }
        Assert-True ($failed.Error -match 'niet geslaagd') 'mislukte tests laten de build mislukken'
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
        Assert-True ($summary.Contains('Microsoft.ContainerInstance/containerGroups/delete: MISLUKT (Conflict: ScopeLocked')) 'de mislukte actie met de reden uit het logboek'
        Assert-True ($summary -match 'rg-rise-aibnet/providers/Microsoft\.Network/virtualNetworks/vnet-rise-aib') 'de reden noemt het scope zonder ID''s'
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
    }

    Invoke-ImageTest -Name 'Opruimen van de run: een groep die niet bestaat is niets te doen' -Action {
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean3.md'
        Set-FakeAz -Handler (New-BuildHandler)
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' }
        Assert-Equal '' $captured.Error 'geen fout'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'niets verwijderd'
    }

    Invoke-ImageTest -Name 'Herstelrun: alleen objecten van het project, met de tag en ouder dan het aantal uren' -Action {
        $summaryFile = Join-Path $work 'summary-left.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-FakeClock
        $old = $baseTime.AddHours(-10).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        $young = $baseTime.AddHours(-1).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        $groups = @(
            [ordered]@{ name = 'rg-riseproof-image-1'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-2'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $young } },
            [ordered]@{ name = 'rg-riseproof-image-3'; tags = [ordered]@{ 'rise-created-utc' = $old } },
            [ordered]@{ name = 'rg-riseproof-image-4'; tags = [ordered]@{ 'rise-owner' = 'rise' } },
            [ordered]@{ name = 'rg-van-een-ander'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } },
            [ordered]@{ name = "IT_rg-riseproof-image-9_it-rise_$stagingId"; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } },
            [ordered]@{ name = 'IT_rg-ander_it_x'; tags = [ordered]@{ 'rise-owner' = 'rise'; 'rise-created-utc' = $old } }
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
        Assert-True ($deleted -contains 'rg-riseproof-image-1') 'de oude groep met de tag'
        Assert-True ($deleted -contains "IT_rg-riseproof-image-9_it-rise_$stagingId") 'de achtergebleven staging-groep met de tag'
        foreach ($untouched in 'rg-riseproof-image-2', 'rg-riseproof-image-3', 'rg-riseproof-image-4', 'rg-van-een-ander', 'IT_rg-ander_it_x') {
            Assert-True ($deleted -notcontains $untouched) "$untouched blijft staan"
        }
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-True (-not (Test-TextContainsGuid -Text $summary)) 'geen ID''s in de samenvatting'
        Assert-True ($summary -match 'jonger dan 3 uur') 'de samenvatting zegt waarom iets is overgeslagen'

        $script:Alive = @{}
        foreach ($group in $groups) { $script:Alive[$group.name] = $true }
        Invoke-LeftoverCleanup -OlderThanHours 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } *>&1 | Out-Null
        $everything = @($script:CallArgs | Where-Object { $_[0] -eq 'group' -and $_[1] -eq 'delete' } | ForEach-Object { Get-OptionValue -Arguments $_ -Name '--name' })
        Assert-True ($everything -contains 'rg-riseproof-image-2' -and $everything -contains 'rg-riseproof-image-4') 'met 0 uur telt de leeftijd niet'
        Assert-True ($everything -notcontains 'rg-riseproof-image-3' -and $everything -notcontains 'rg-van-een-ander') 'zonder tag of voorvoegsel blijft het staan'
        Assert-Throws { Invoke-LeftoverCleanup -OlderThanHours 5000 } 'tussen 0 en 720' 'het aantal uren is begrensd'
    }

    Invoke-ImageTest -Name 'Opruimen: de pipeline verwijdert alleen groepen met het voorvoegsel van het project' -Action {
        Set-FakeAz -Handler (New-BuildHandler)
        Assert-Throws { Remove-AzRunResourceGroup -Name 'rg-rise-gallery-primary' } 'rg-riseproof-image-' 'een gallery-groep wordt nooit verwijderd'
        Assert-Throws { Remove-AzRunResourceGroup -Name 'rg-andere' } 'rg-riseproof-image-' 'een vreemde groep ook niet'
        Assert-Throws { Remove-AzOrphanStagingGroup -Name 'IT_rg-rise-gallery-primary_x' } 'IT_rg-riseproof-image-' 'een vreemde IT_-groep ook niet'
        Assert-Equal (-1) (Get-FirstCallIndex 'group delete') 'er is niets aan az doorgegeven'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    $env:GITHUB_STEP_SUMMARY = $previousSummary
    $env:RISE_DISK_CONTROLLERS = $previousDisk
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
