[CmdletBinding()]
param(
    [string] $Config,
    [string] $Repository,
    [string] $CommitSha,
    [string] $Ref,
    [string] $RunId,
    [int] $RunAttempt = 1,
    [string] $WorkDirectory,
    [switch] $PreflightOnly,
    [switch] $PostBuildTests
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De build van het image in Azure: bouwnetwerk en galleries, per-run resource group, Image Builder-sjabloon, bouwen en wachten,
# daarna de einddatum van de versies. Het opruimen staat in Invoke-ImageCleanup.ps1 en draait altijd als aparte stap.
# Alles in Azure loopt via Invoke-AzSafe. Er komen geen ID's in het log.

. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')
. (Join-Path $PSScriptRoot 'ImageManifest.Lib.ps1')
. (Join-Path $PSScriptRoot 'Invoke-PostBuildTests.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\RisePack.Lib.ps1')

$script:TerminalRunStates = @('Succeeded', 'PartiallySucceeded', 'Failed', 'Canceled')

function Get-GitHeadSha {
    param([string] $RepositoryRoot)
    $sha = & git -C $RepositoryRoot rev-parse HEAD
    return ([string] $sha).Trim()
}

function Test-GitWorkingTreeClean {
    param([string] $RepositoryRoot)
    $status = & git -C $RepositoryRoot status --porcelain
    return [string]::IsNullOrWhiteSpace(($status -join ''))
}

function Invoke-BicepBuild {
    param(
        [Parameter(Mandatory)] [string] $BicepFile,
        [Parameter(Mandatory)] [string] $OutFile
    )

    if ($null -eq (Get-Command bicep -ErrorAction SilentlyContinue)) {
        throw 'bicep staat niet op het pad van de runner.'
    }
    $output = @(& bicep build $BicepFile --outfile $OutFile 2>&1 | ForEach-Object { $_.ToString() })
    if ($LASTEXITCODE -ne 0) {
        $output | ForEach-Object { Write-SafeLine $_ }
        throw "bicep build is mislukt voor $(Split-Path -Leaf $BicepFile)."
    }
    foreach ($line in $output) {
        if ($line -match 'Warning') {
            Write-SafeLine "bicep: $line"
        }
    }
}

function New-ImageBuildContext {
    param(
        [string] $Config,
        [string] $Repository,
        [string] $CommitSha,
        [string] $Ref,
        [string] $RunId,
        [int] $RunAttempt = 1,
        [string] $WorkDirectory,
        [string] $RepositoryRoot = (Get-ImageRepositoryRoot),
        [bool] $PostBuildTests = $false,
        [scriptblock] $Bicep = { param($File, $Out) Invoke-BicepBuild -BicepFile $File -OutFile $Out },
        [scriptblock] $GitHead = { param($Root) Get-GitHeadSha -RepositoryRoot $Root },
        [scriptblock] $GitClean = { param($Root) Test-GitWorkingTreeClean -RepositoryRoot $Root },
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    return [pscustomobject]@{
        Config = $Config
        Repository = $Repository
        CommitSha = $CommitSha
        Ref = $Ref
        RunId = $RunId
        RunAttempt = $RunAttempt
        WorkDirectory = $WorkDirectory
        RepositoryRoot = $RepositoryRoot
        PostBuildTests = $PostBuildTests
        Bicep = $Bicep
        GitHead = $GitHead
        GitClean = $GitClean
        Sleep = $Sleep
        Clock = $Clock
    }
}

function Assert-ImageBuildContext {
    param([Parameter(Mandatory)] [object] $Context, [switch] $SkipRefCheck)

    if (-not $SkipRefCheck -and $Context.Ref -ne 'refs/heads/main') {
        throw 'De Azure-stappen draaien alleen vanaf de hoofdbranch (refs/heads/main).'
    }
    if ($Context.CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'De build gebruikt een volledige commit-SHA van 40 tekens.'
    }
    if ($Context.RunId -notmatch '^[0-9]{1,20}$') {
        throw 'Het run-ID ontbreekt of bestaat niet alleen uit cijfers.'
    }
    if ([string]::IsNullOrWhiteSpace($Context.WorkDirectory)) {
        throw 'De werkmap ontbreekt.'
    }
    $head = & $Context.GitHead $Context.RepositoryRoot
    if ($head -ne $Context.CommitSha) {
        throw 'De uitgecheckte commit is niet de commit van de run. De bestanden en de controlesommen zouden niet kloppen.'
    }
    if (-not (& $Context.GitClean $Context.RepositoryRoot)) {
        throw 'De werkmap van de repository is niet schoon. Een build gebruikt alleen wat in de commit staat.'
    }
}

function Invoke-ImageBuildPreflight {
    param([Parameter(Mandatory)] [object] $Context)

    $config = Read-ImageConfig -Path $Context.Config -RepositoryRoot $Context.RepositoryRoot -CheckPacks
    Write-SafeLine "Configuratie: $(Split-Path -Leaf $Context.Config), imagedefinitie $($config.imageDefinition), $(@($config.galleries).Count) gallery's, netwerk $($config.network.mode)."

    foreach ($pack in $config.packs) {
        $directory = Join-Path $Context.RepositoryRoot "image\packs\$pack"
        $result = Test-RisePack -Pack (Get-Content -LiteralPath (Join-Path $directory 'pack.json') -Raw) -PackDirectory $directory
        if (-not $result.Valid) {
            foreach ($violation in $result.Violations) {
                Write-SafeLine "FOUT [$($violation.Code)]: $($violation.Message)"
            }
            throw "Pakket $pack is geweigerd door de toets."
        }
        Write-SafeLine "Pakket $pack voldoet aan de toets."
    }

    $steps = @(Read-PostPackStep -RepositoryRoot $Context.RepositoryRoot -Repository $Context.Repository -CommitSha $Context.CommitSha)
    Write-SafeLine "Stappen na de pakketten (beleid en lockdown): $($steps.Count)."

    $manifest = New-ImageManifest -RepositoryRoot $Context.RepositoryRoot -CommitSha $Context.CommitSha -Packs @($config.packs) -GeneratedUtc (& $Context.Clock) -ConfigSource $Context.Config
    $manifestCheck = Test-ImageManifest -Json $manifest.Json -RepositoryRoot $Context.RepositoryRoot
    if (-not $manifestCheck.Valid) {
        throw ("Het manifest is niet geldig:`n" + ($manifestCheck.Problems -join "`n"))
    }
    Write-SafeLine "Manifest: $(@($manifest.Files).Count) bestanden."

    $payloadScript = Join-Path $Context.RepositoryRoot 'image\build\vm\Install-Payload.ps1'
    if (-not (Test-Path -LiteralPath $payloadScript -PathType Leaf)) {
        throw 'image/build/vm/Install-Payload.ps1 ontbreekt.'
    }
    $payloadSha = Get-FileSha256Lf -Path $payloadScript

    New-Item -ItemType Directory -Force -Path $Context.WorkDirectory | Out-Null
    $compiled = @{}
    foreach ($name in 'gallery', 'build-network', 'image-template') {
        $out = Join-Path $Context.WorkDirectory "$name.json"
        & $Context.Bicep (Join-Path $Context.RepositoryRoot "image\bicep\$name.bicep") $out
        $compiled[$name] = $out
    }

    $probe = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
        -CommitSha $Context.CommitSha -ImageVersion '2000.1.1' -ManifestJson $manifest.Json -PayloadScriptSha256 $payloadSha `
        -PostPackSteps $steps -Now (& $Context.Clock)
    Write-SafeLine "Parameters gecontroleerd voor resource group $($probe.RunResourceGroup)."

    return [pscustomobject]@{
        Config = $config
        Manifest = $manifest
        PayloadSha = $payloadSha
        PostPackSteps = $steps
        Compiled = $compiled
    }
}

function Invoke-AzDeployment {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $TemplateFile,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Parameters,
        [Parameter(Mandatory)] [string] $WorkDirectory
    )

    $parameterFile = Join-Path $WorkDirectory "$Name.parameters.json"
    [IO.File]::WriteAllText($parameterFile, (ConvertTo-DeploymentParameterFile -Parameters $Parameters), [Text.UTF8Encoding]::new($false))
    [void] (Invoke-AzSafe -Arguments @(
            'deployment', 'group', 'create', '--name', $Name, '--resource-group', $ResourceGroup,
            '--template-file', $TemplateFile, '--parameters', "@$parameterFile", '--output', 'none') `
            -Description "uitrol $Name")
}

function Get-RunStatus {
    param([AllowNull()] [object] $Template)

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
    param([AllowNull()] [string] $Text)

    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

function Wait-ImageBuildRun {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName,
        [Parameter(Mandatory)] [datetime] $RequestedUtc,
        [Parameter(Mandatory)] [int] $TimeoutMinutes,
        [int] $IntervalSeconds = 60,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($Group, $Name, $Requested)
        $template = Get-AzImageTemplate -ResourceGroup $Group -Name $Name
        $status = Get-RunStatus -Template $template
        $started = ConvertTo-UtcTime -Text $status.Start
        $current = $null -eq $started -or $started -ge $Requested.AddMinutes(-2)
        $done = $current -and ($script:TerminalRunStates -contains $status.State)
        [pscustomobject]@{ Done = $done; Value = $status }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($ResourceGroup, $TemplateName, $RequestedUtc) `
        -TimeoutSeconds ($TimeoutMinutes * 60) -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
    return $wait
}

function Get-ImageBuildResult {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName,
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [string] $ImageVersion
    )

    $result = Invoke-AzSafe -Arguments @('image', 'builder', 'show-runs', '--name', $TemplateName, '--resource-group', $ResourceGroup, '--output', 'json') `
        -Quiet -Description 'uitvoer van de run lezen'
    $outputs = @(ConvertFrom-AzJson -Raw $result.Raw)
    $versions = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($gallery in $Config.galleries) {
        $index++
        $name = "gallery-$index"
        $output = @($outputs | Where-Object { (Get-AzObjectValue -InputObject $_ -Name 'name') -eq $name }) | Select-Object -First 1
        $state = [string] (Get-AzObjectValue -InputObject $output -Name 'provisioningState')
        $artifact = Get-VersionFromArtifactId -ArtifactId ([string] (Get-AzObjectValue -InputObject $output -Name 'artifactId'))
        $ok = $state -eq 'Succeeded' -and $null -ne $artifact -and $artifact.Version -eq $ImageVersion -and $artifact.Gallery -eq $gallery.name
        $versions.Add([pscustomobject]@{
                Gallery = $gallery.name
                ResourceGroup = $gallery.resourceGroup
                Version = if ($null -ne $artifact) { $artifact.Version } else { '' }
                State = if ($state) { $state } else { 'ontbreekt' }
                Ok = $ok
            })
    }
    return @($versions)
}

function Set-ImageVersionMetadata {
    param(
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [object[]] $Versions,
        [Parameter(Mandatory)] [datetime] $Now,
        [AllowNull()] [string] $SourceVersion
    )

    $warnings = [System.Collections.Generic.List[string]]::new()
    $days = [int] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'versioning') -Name 'endOfLifeDays' -Default 0)
    foreach ($version in $Versions) {
        if (-not $version.Ok) { continue }
        $common = @(
            'sig', 'image-version', 'update', '--resource-group', $version.ResourceGroup, '--gallery-name', $version.Gallery,
            '--gallery-image-definition', $Config.imageDefinition, '--gallery-image-version', $version.Version)
        if ($days -gt 0) {
            $end = $Now.ToUniversalTime().Date.AddDays($days).ToString("yyyy-MM-dd'T'00:00:00+00:00", [Globalization.CultureInfo]::InvariantCulture)
            $answer = Invoke-AzSafe -Arguments ($common + @('--set', "publishingProfile.endOfLifeDate=$end", '--output', 'none')) `
                -AllowFailure -Description "einddatum zetten op versie $($version.Version) van $($version.Gallery)"
            if (-not $answer.Success) {
                $warnings.Add("De einddatum van versie $($version.Version) in $($version.Gallery) is niet gezet. De einddatum is alleen informatief.")
            }
        }
        if ($SourceVersion -match '^[0-9A-Za-z._-]+$') {
            $answer = Invoke-AzSafe -Arguments ($common + @('--set', "tags.rise-source-version=$SourceVersion", '--output', 'none')) `
                -AllowFailure -Description "bronversie vastleggen op versie $($version.Version) van $($version.Gallery)"
            if (-not $answer.Success) {
                $warnings.Add("De bronversie van Windows is niet als tag op versie $($version.Version) in $($version.Gallery) gezet.")
            }
        }
    }
    return @($warnings)
}

function Get-StagingFact {
    param(
        [Parameter(Mandatory)] [string] $ResourceGroup,
        [Parameter(Mandatory)] [string] $TemplateName
    )

    $template = Get-AzImageTemplate -ResourceGroup $ResourceGroup -Name $TemplateName
    $name = Get-ResourceNameFromId -ResourceId ([string] (Get-AzObjectValue -InputObject $template -Name 'exactStagingResourceGroup'))
    $facts = [ordered]@{ Name = $name; Exists = $false; Tags = $null; ManagedBy = ''; Resources = 'niet gelezen' }
    if ($name -and (Test-AzResourceGroup -Name $name)) {
        $facts.Exists = $true
        $info = Invoke-AzSafe -Arguments @('group', 'show', '--name', $name, '--output', 'json') -AllowFailure -Quiet -Description 'staging-groep lezen'
        if ($info.Success) {
            $group = ConvertFrom-AzJson -Raw $info.Raw
            $facts.Tags = Get-AzObjectValue -InputObject $group -Name 'tags'
            $facts.ManagedBy = [string] (Get-AzObjectValue -InputObject $group -Name 'managedBy')
        }
    }
    $source = Get-AzObjectValue -InputObject $template -Name 'source'
    $facts.SourceExactVersion = [string] (Get-AzObjectValue -InputObject $source -Name 'exactVersion')
    if ($name) {
        $facts.Resources = Format-AzResourceSummary -Summary (Get-AzResourceSummary -ResourceGroup $name)
    }
    return [pscustomobject]$facts
}

function New-BuildSummaryLine {
    param([Parameter(Mandatory)] [System.Collections.IDictionary] $Facts)

    $cost = Get-RunCostEstimate -BuildStarted ([bool] $Facts.BuildStarted) -BuildVmSize ([string] $Facts.BuildVmSize) `
        -BuildMinutes ([double] $Facts.DurationMinutes) -TestVms @($Facts.TestVms)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## Image-build $($Facts.ImageVersion)")
    $lines.Add('')
    $lines.Add('| Onderdeel | Waarde |')
    $lines.Add('|---|---|')
    $lines.Add("| Resultaat | $(if ($Facts.Error) { 'mislukt' } else { 'gelukt' }) |")
    $lines.Add("| Configuratie | $($Facts.Config) |")
    $lines.Add("| Regio van het sjabloon | $($Facts.Location) |")
    $lines.Add("| Netwerk | $($Facts.NetworkMode) |")
    $lines.Add("| Staat van de run | $($Facts.RunState) $($Facts.RunSubState) |")
    $lines.Add("| Duur van de run | $([math]::Round([double] $Facts.DurationMinutes, 1)) minuten |")
    $lines.Add("| Windows-bron (exact) | $($Facts.SourceExactVersion) |")
    foreach ($version in @($Facts.Versions)) {
        $lines.Add("| Versie in $($version.Gallery) | $($version.Version) ($($version.State)) |")
    }
    if ($Facts.Error) {
        $lines.Add("| Fout | $($Facts.Error) |")
    }
    $lines.Add('')
    $lines.Add('### Telling voor het gedeelde budget')
    $lines.Add('')
    $lines.Add("- VM's aangemaakt door deze run: $($cost.VmCount) (build-VM: $(if ($Facts.BuildStarted) { 1 } else { 0 }), test-VM's: $(@($Facts.TestVms).Count))")
    $lines.Add("- Geschatte kosten van de VM's: EUR $($cost.Eur.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)) ($($cost.Basis); prijzen van 21 december 2026 voor West Europe met de Windows-meter; NAT gateway, Container Instance en opslag niet meegerekend)")
    foreach ($note in $cost.Notes) { $lines.Add("- $note") }
    $lines.Add("- RISE-BUDGET vms=$($cost.VmCount) eur=$($cost.Eur.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture))")
    $lines.Add('')
    $lines.Add('### Gemeten bij proef P-12 (Image Builder en de staging-groep)')
    $lines.Add('')
    if ($null -ne $Facts.Staging) {
        $lines.Add("- Naam van de staging-resource group: $($Facts.Staging.Name)")
        $lines.Add("- Bestond tijdens de run: $($Facts.Staging.Exists)")
        $lines.Add("- Tags van de staging-groep: $(ConvertTo-TagText -Tags $Facts.Staging.Tags)")
        $lines.Add("- managedBy van de staging-groep: $(if ($Facts.Staging.ManagedBy) { $Facts.Staging.ManagedBy } else { 'leeg' })")
        $lines.Add("- Resources in de staging-groep na de build: $($Facts.Staging.Resources)")
    }
    else {
        $lines.Add('- De staging-groep is niet vastgesteld (de run is niet gestart of het sjabloon is niet te lezen).')
    }
    $actions = @(Get-AzSafeRoleAction)
    $lines.Add("- Rolrechten die Azure weigerde tijdens deze stap: $(if ($actions.Count -gt 0) { $actions -join ', ' } else { 'geen gemeld' })")
    $lines.Add('- Welke acties de run echt gebruikte, staat in de lijst uit het activiteitenlogboek hieronder. Of de groep verdwijnt als het sjabloon wordt verwijderd, meet de opruimstap.')
    foreach ($warning in @($Facts.Warnings)) { $lines.Add("- Waarschuwing: $warning") }
    foreach ($line in @($Facts.TestLines)) { $lines.Add("- $line") }
    foreach ($line in @(Format-AzUsedOperationLine -Used $Facts.Activity)) { $lines.Add($line) }
    return @($lines)
}

function Invoke-ImageBuildAzure {
    param(
        [Parameter(Mandatory)] [object] $Context,
        [Parameter(Mandatory)] [object] $Preflight
    )

    $config = $Preflight.Config
    $facts = [ordered]@{
        Config = Split-Path -Leaf $Context.Config
        ImageVersion = '(nog niet bepaald)'
        Location = $config.galleries[0].location
        NetworkMode = $config.network.mode
        BuildVmSize = $config.buildVm.size
        BuildStarted = $false
        RunState = 'niet gestart'
        RunSubState = ''
        DurationMinutes = 0.0
        SourceExactVersion = ''
        Versions = @()
        Staging = $null
        Activity = $null
        TestVms = @()
        TestLines = @()
        Warnings = @()
        Error = ''
    }
    $now = & $Context.Clock
    $templateName = $script:TemplateName
    $runGroup = Get-RunResourceGroupName -RunId $Context.RunId -RunAttempt $Context.RunAttempt
    $collectActivity = $false
    try {
        Assert-AzResourceProviderRegistered
        foreach ($gallery in $config.galleries) {
            if (-not (Test-AzResourceGroup -Name $gallery.resourceGroup)) {
                throw "De resource group '$($gallery.resourceGroup)' voor gallery $($gallery.name) bestaat niet. De eenmalige installatie (deploy/bootstrap) maakt die groep, met het slot ertegen. Zie image/build/README.md."
            }
        }
        if ($config.network.mode -eq 'own' -and -not (Test-AzResourceGroup -Name $config.network.resourceGroup)) {
            throw "De resource group '$($config.network.resourceGroup)' voor het bouwnetwerk bestaat niet. De eenmalige installatie (deploy/bootstrap) maakt die groep. Zie image/build/README.md."
        }

        $disk = @('SCSI')
        if ($env:RISE_DISK_CONTROLLERS) {
            $disk = @($env:RISE_DISK_CONTROLLERS -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        $stub = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
            -CommitSha $Context.CommitSha -ImageVersion '2000.1.1' -ManifestJson $Preflight.Manifest.Json -PayloadScriptSha256 $Preflight.PayloadSha `
            -PostPackSteps $Preflight.PostPackSteps -Now $now -DiskControllerTypes $disk

        $collectActivity = $true
        if ($null -ne $stub.Network) {
            Invoke-AzDeployment -ResourceGroup $stub.Network.ResourceGroup -Name "rise-aibnet-$($Context.RunId)" `
                -TemplateFile $Preflight.Compiled['build-network'] -Parameters $stub.Network.Parameters -WorkDirectory $Context.WorkDirectory
        }
        $index = 0
        foreach ($gallery in $stub.Galleries) {
            $index++
            Invoke-AzDeployment -ResourceGroup $gallery.ResourceGroup -Name "rise-gallery-$index-$($Context.RunId)" `
                -TemplateFile $Preflight.Compiled['gallery'] -Parameters $gallery.Parameters -WorkDirectory $Context.WorkDirectory
        }

        $existing = [System.Collections.Generic.List[string]]::new()
        foreach ($gallery in $config.galleries) {
            $list = Invoke-AzSafe -Arguments @(
                'sig', 'image-version', 'list', '--resource-group', $gallery.resourceGroup, '--gallery-name', $gallery.name,
                '--gallery-image-definition', $config.imageDefinition, '--query', '[].name', '--output', 'json') -Quiet -Description "versies van gallery $($gallery.name) lezen"
            foreach ($name in @(ConvertFrom-AzJson -Raw $list.Raw)) { $existing.Add([string] $name) }
        }
        $version = Get-NextImageVersion -ExistingVersions @($existing) -Now $now
        $facts.ImageVersion = $version
        Write-SafeLine "Nieuwe imageversie: $version"

        $parameters = New-ImageBuildParameters -Config $config -RunId $Context.RunId -RunAttempt $Context.RunAttempt -Repository $Context.Repository `
            -CommitSha $Context.CommitSha -ImageVersion $version -ManifestJson $Preflight.Manifest.Json -PayloadScriptSha256 $Preflight.PayloadSha `
            -PostPackSteps $Preflight.PostPackSteps -Now $now -DiskControllerTypes $disk

        [void] (Invoke-AzSafe -Arguments (@('group', 'create', '--name', $parameters.RunResourceGroup, '--location', $parameters.Location) + (ConvertTo-AzTagArgument -Tags $parameters.RunResourceGroupTags) + @('--output', 'none')) `
                -Description 'resource group van deze run maken')
        Invoke-AzDeployment -ResourceGroup $parameters.RunResourceGroup -Name "rise-template-$($Context.RunId)" `
            -TemplateFile $Preflight.Compiled['image-template'] -Parameters $parameters.Template -WorkDirectory $Context.WorkDirectory

        $requested = & $Context.Clock
        [void] (Invoke-AzSafe -Arguments @('image', 'builder', 'run', '--name', $templateName, '--resource-group', $parameters.RunResourceGroup, '--no-wait', '--output', 'none') `
                -Description 'build starten')
        $facts.BuildStarted = $true
        $timeout = [int] (Get-OptionalProperty -InputObject $config.buildVm -Name 'buildTimeoutMinutes' -Default 240) + 30
        $wait = Wait-ImageBuildRun -ResourceGroup $parameters.RunResourceGroup -TemplateName $templateName -RequestedUtc $requested `
            -TimeoutMinutes $timeout -Sleep $Context.Sleep -Clock $Context.Clock
        $status = $wait.Value
        $facts.RunState = $status.State
        $facts.RunSubState = $status.SubState
        $start = ConvertTo-UtcTime -Text $status.Start
        $end = ConvertTo-UtcTime -Text $status.End
        if ($null -ne $start) {
            $finish = if ($null -ne $end) { $end } else { & $Context.Clock }
            $facts.DurationMinutes = [math]::Round(($finish - $start).TotalMinutes, 1)
        }
        if ($wait.TimedOut) {
            [void] (Invoke-AzSafe -Arguments @('image', 'builder', 'cancel', '--name', $templateName, '--resource-group', $parameters.RunResourceGroup) -AllowFailure -Description 'build annuleren na de tijdslimiet')
            throw "De build duurde langer dan $timeout minuten en is geannuleerd."
        }
        Add-AzSafeRoleActionFromText -Text $status.Message
        $facts.Staging = Get-StagingFact -ResourceGroup $parameters.RunResourceGroup -TemplateName $templateName
        $facts.SourceExactVersion = $facts.Staging.SourceExactVersion
        if ($status.State -ne 'Succeeded') {
            throw "De build eindigde met de staat $($status.State) $($status.SubState). Melding: $(ConvertTo-SafeText -Text $status.Message)"
        }

        $facts.Versions = @(Get-ImageBuildResult -ResourceGroup $parameters.RunResourceGroup -TemplateName $templateName -Config $config -ImageVersion $version)
        $failedOutputs = @($facts.Versions | Where-Object { -not $_.Ok })
        if ($failedOutputs.Count -gt 0) {
            throw "Niet elke gallery heeft de versie $version gekregen: $(@($failedOutputs | ForEach-Object { $_.Gallery }) -join ', ')."
        }
        $facts.Warnings = @(Set-ImageVersionMetadata -Config $config -Versions @($facts.Versions) -Now $now -SourceVersion $facts.SourceExactVersion)

        if ($Context.PostBuildTests) {
            $hook = Invoke-PostBuildTests -Context ([pscustomobject]@{
                    Config = $config
                    ImageVersion = $version
                    Versions = @($facts.Versions)
                    WorkDirectory = $Context.WorkDirectory
                })
            $facts.TestVms = @(Get-OptionalProperty -InputObject $hook -Name 'TestVms' -Default @())
            $facts.TestLines = @(Get-OptionalProperty -InputObject $hook -Name 'Lines' -Default @())
            if ((Get-OptionalProperty -InputObject $hook -Name 'Passed' -Default $false) -ne $true) {
                throw 'De tests na de build zijn niet geslaagd. De versie komt niet op de lijst met goedgekeurde versies.'
            }
        }
    }
    catch {
        $facts.Error = ConvertTo-SafeText -Text $_.Exception.Message
        throw
    }
    finally {
        if ($collectActivity) {
            try {
                $names = [System.Collections.Generic.List[string]]::new()
                foreach ($gallery in $config.galleries) { $names.Add($gallery.resourceGroup) }
                if ($config.network.mode -eq 'own') { $names.Add($config.network.resourceGroup) }
                $names.Add($script:AibIdentityResourceGroup)
                $names.Add($runGroup)
                if ($null -ne $facts.Staging -and $facts.Staging.Name) { $names.Add($facts.Staging.Name) }
                $facts.Activity = Get-AzUsedOperation -ResourceGroup @($names) -StartUtc $now -EndUtc (& $Context.Clock)
            }
            catch {
                $facts.Warnings = @($facts.Warnings) + "Het activiteitenlogboek is niet gelezen: $(ConvertTo-SafeText -Text $_.Exception.Message)"
            }
        }
        Add-StepSummary -Line (New-BuildSummaryLine -Facts $facts)
    }
}

function Invoke-ImageBuildMain {
    param([Parameter(Mandatory)] [object] $Context, [switch] $PreflightOnly)

    Assert-ImageBuildContext -Context $Context -SkipRefCheck:$PreflightOnly
    $preflight = Invoke-ImageBuildPreflight -Context $Context
    if ($PreflightOnly) {
        Write-SafeLine 'De controles zonder Azure zijn geslaagd.'
        return
    }
    Invoke-ImageBuildAzure -Context $Context -Preflight $preflight
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

$context = New-ImageBuildContext -Config $Config -Repository $Repository -CommitSha $CommitSha -Ref $Ref -RunId $RunId `
    -RunAttempt $RunAttempt -WorkDirectory $WorkDirectory -PostBuildTests $PostBuildTests.IsPresent
try {
    Invoke-ImageBuildMain -Context $context -PreflightOnly:$PreflightOnly
}
finally {
    if ($WorkDirectory -and (Test-Path -LiteralPath $WorkDirectory)) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
