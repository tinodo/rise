Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Join-Path (Get-ImageRoot) 'build') 'Invoke-ImageBuild.ps1')

# De controle zonder iets te maken (mode check). Alles draait met een nep-az: er gaat niets naar Azure.

$subscription = '00000000-0000-0000-0000-000000000101'
$leak = '00000000-0000-0000-0000-000000000777'
$sha = ('a' * 40)
$readCommands = @('group list', 'provider show', 'group show', 'lock list', 'deployment group validate')
$galleryLocks = @{
    'rg-rise-gallery-primary' = @(@{ name = 'lock-gallery-primary'; level = 'CanNotDelete' })
    'rg-rise-gallery-standby' = @(@{ name = 'lock-gallery-standby'; level = 'CanNotDelete' })
}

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
    param([string] $Text = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Text) { @($Text) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-CheckContext {
    param([string] $WorkDirectory, [string] $Ref = 'refs/heads/main', [bool] $Clean = $true, [string] $Head = $sha)

    $script:TestHead = $Head
    $script:TestClean = $Clean
    return New-ImageBuildContext -Config 'image/config/rise-test-aib.json' -Repository 'tinodo/rise' -CommitSha $sha `
        -Ref $Ref -RunId '1234567890' -RunAttempt 1 -WorkDirectory $WorkDirectory -RepositoryRoot (Get-RepositoryRoot) `
        -Bicep { param($File, $Out) [IO.File]::WriteAllText($Out, '{}') } `
        -GitHead { param($Root) $script:TestHead } -GitClean { param($Root) $script:TestClean } `
        -Sleep { param($Seconds) } -Clock { [datetime]::Parse('2026-12-23T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) } `
        -ResolveHost { param($Name) [pscustomobject]@{ Outcome = 'resolved'; Detail = '' } }
}

# Outcome per uitrol: template (fout in het sjabloon), unavailable (de dienst kan niet valideren), authorization (rechten ontbreken).
function New-CheckHandler {
    param(
        [hashtable] $Missing = @{},
        [hashtable] $ProviderState = @{},
        [hashtable] $ValidateOutcome = @{},
        [hashtable] $Locks = @{},
        [hashtable] $GroupTags = @{},
        [switch] $GroupListFails,
        [switch] $LocksUnreadable,
        [switch] $ProbeGuard
    )

    $script:Existing = @{
        'rg-rise-gallery-primary' = $true
        'rg-rise-gallery-standby' = $true
        'rg-rise-aibnet' = $true
        'rg-rise-aib-we' = $true
    }
    foreach ($name in $Missing.Keys) { $script:Existing[$name] = $false }
    $script:GroupTags = $GroupTags
    $script:ProviderState = $ProviderState
    $script:ValidateOutcome = $ValidateOutcome
    $script:LockData = $Locks
    $script:GroupListFails = $GroupListFails.IsPresent
    $script:LocksUnreadable = $LocksUnreadable.IsPresent
    $script:ProbeGuard = $ProbeGuard.IsPresent
    $script:GuardOutcome = 'niet geprobeerd'
    $script:Unexpected = [System.Collections.Generic.List[string]]::new()
    return {
        param($Command, $Arguments)
        switch ($Command) {
            'group list' {
                if ($script:ProbeGuard -and $script:GuardOutcome -eq 'niet geprobeerd') {
                    # Tijdens de controle moet de helper een opdracht die iets maakt zelf al weigeren.
                    $script:GuardOutcome = 'niet geweigerd'
                    try { [void] (Invoke-AzSafe -Arguments @('group', 'create', '--name', 'rg-sluipt', '--location', 'westeurope')) } catch { $script:GuardOutcome = $_.Exception.Message }
                }
                if ($script:GroupListFails) {
                    return New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client '$leak' with object id '$leak' does not have authorization to perform action 'Microsoft.Resources/subscriptions/resourcegroups/read' over scope '/subscriptions/$subscription' or the scope is invalid."
                }
                return New-Answer -Text '["rg-rise-gallery-primary","rg-rise-gallery-standby","rg-rise-aibnet","rg-rise-aib-we","rg-other"]'
            }
            'provider show' {
                $namespace = Get-OptionValue -Arguments $Arguments -Name '--namespace'
                $state = if ($script:ProviderState.ContainsKey($namespace)) { $script:ProviderState[$namespace] } else { 'Registered' }
                return New-Answer -Text $state
            }
            'group show' {
                $name = Get-OptionValue -Arguments $Arguments -Name '--name'
                if (-not ($script:Existing.ContainsKey($name) -and $script:Existing[$name])) {
                    return New-Answer -ExitCode 3 -Error "ERROR: (ResourceGroupNotFound) Resource group '$name' could not be found."
                }
                $tags = if ($script:GroupTags.ContainsKey($name)) { $script:GroupTags[$name] }
                elseif ($name -eq 'rg-rise-aibnet') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'image-network' } }
                elseif ($name -eq 'rg-rise-aib-we') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' } }
                else { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'gallery' } }
                return New-Answer -Text (([ordered]@{ name = $name; managedBy = $null; tags = $tags }) | ConvertTo-Json -Depth 5 -Compress)
            }
            'lock list' {
                if ($script:LocksUnreadable) {
                    return New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client '$leak' does not have authorization to perform action 'Microsoft.Authorization/locks/read'."
                }
                $name = Get-OptionValue -Arguments $Arguments -Name '--resource-group'
                $items = if ($script:LockData.ContainsKey($name)) { @($script:LockData[$name]) } else { @() }
                return New-Answer -Text (ConvertTo-Json -InputObject @($items) -Compress -Depth 4)
            }
            'deployment group validate' {
                $deployment = Get-OptionValue -Arguments $Arguments -Name '--name'
                $outcome = if ($script:ValidateOutcome.ContainsKey($deployment)) { $script:ValidateOutcome[$deployment] } else { '' }
                if ($outcome -eq 'template') {
                    return New-Answer -ExitCode 1 -Error "ERROR: {""code"": ""InvalidTemplateDeployment"", ""message"": ""The template deployment '$deployment' is not valid according to the validation procedure. The tracking id is '$leak'. See inner errors for details."", ""details"": [{""code"": ""InvalidTemplate"", ""message"": ""Deployment template validation failed: 'Could not find member 'osDiskSizeGb' on object of type 'ImageTemplateVmProfile'. Path 'properties.vmProfile.osDiskSizeGb', line 1, position 410.'.""}]}"
                }
                if ($outcome -eq 'unavailable') {
                    return New-Answer -ExitCode 1 -Error "ERROR: (ServiceUnavailable) De dienst is tijdelijk niet bereikbaar voor de validatie. RequestId: $leak"
                }
                if ($outcome -eq 'authorization') {
                    return New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client '$leak' with object id '$leak' does not have authorization to perform action 'Microsoft.Compute/galleries/write' over scope '/subscriptions/$subscription/resourceGroups/rg-rise-gallery-primary' or the scope is invalid."
                }
                return $null
            }
            default {
                $script:Unexpected.Add($Command)
                return $null
            }
        }
    }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    try {
        & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) }
    }
    catch {
        $failure = $_.Exception.Message
    }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure }
}

# Draait de controle met een eigen werkmap en geeft de samenvatting, het log en de fout terug.
function Invoke-CheckRun {
    param([Parameter(Mandatory)] [string] $Name, [Parameter(Mandatory)] [scriptblock] $Handler, [hashtable] $ContextOption = @{}, [switch] $PreflightOnly)

    $summaryFile = Join-Path $work "summary-$Name.md"
    $env:GITHUB_STEP_SUMMARY = $summaryFile
    Reset-AzSafeState
    Set-FakeAz -Handler $Handler
    $options = $ContextOption
    $captured = Invoke-Capture -Action {
        Invoke-ImageBuildMain -Context (New-CheckContext -WorkDirectory (Join-Path $work $Name) @options) -Mode check -PreflightOnly:$PreflightOnly
    }
    $summary = if (Test-Path -LiteralPath $summaryFile) { Get-Content -LiteralPath $summaryFile -Raw } else { '' }
    return [pscustomobject]@{ Summary = $summary; Output = $captured.Output; Error = $captured.Error }
}

function Get-CallCount {
    param([string] $Command)
    return @($script:Calls | Where-Object { $_ -eq $Command }).Count
}

function Get-RowState {
    param([string] $Summary, [string] $NamePattern)
    $match = [regex]::Match($Summary, '(?m)^\| ' + $NamePattern + ' \| (gelukt|mislukt|niet beantwoord) \|')
    Assert-True $match.Success "de tabel heeft een rij voor: $NamePattern"
    return $match.Groups[1].Value
}

function Get-RowDetail {
    param([string] $Summary, [string] $NamePattern)
    $match = [regex]::Match($Summary, '(?m)^\| ' + $NamePattern + ' \| (?:gelukt|mislukt|niet beantwoord) \| (.*) \|$')
    Assert-True $match.Success "de tabel heeft een toelichting voor: $NamePattern"
    return $match.Groups[1].Value
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousDisk = $env:RISE_DISK_CONTROLLERS
$env:AZURE_SUBSCRIPTION_ID = $subscription
$env:RISE_DISK_CONTROLLERS = ''
try {
    Invoke-ImageTest -Name 'Check: alles slaagt, er wordt alleen gelezen en gevalideerd, in de samenvatting staan geen ID''s' -Action {
        $run = Invoke-CheckRun -Name 'ok' -Handler (New-CheckHandler -Locks $galleryLocks -ProbeGuard)
        Assert-Equal '' $run.Error 'de controle slaagt'
        Assert-Equal 0 $script:Unexpected.Count 'geen opdracht buiten de lijst van de controle'
        foreach ($command in @($script:Calls | Select-Object -Unique)) {
            Assert-True ($readCommands -contains $command) "alleen lezen en valideren: $command"
        }
        Assert-True ($script:GuardOutcome -match 'De controle leest en valideert alleen') 'tijdens de controle weigert de helper zelf een opdracht die iets maakt'
        Assert-Equal 1 (Get-CallCount 'group list') 'de aanmelding en de leesrechten zijn een keer getoetst'
        Assert-Equal 7 (Get-CallCount 'provider show') 'alle zeven resource providers zijn gelezen'
        Assert-Equal 4 (Get-CallCount 'group show') 'twee galleries, het netwerk en de identiteit, met hun tags'
        Assert-Equal 3 (Get-CallCount 'lock list') 'sloten van de twee galleries en het netwerk'
        Assert-Equal 4 (Get-CallCount 'deployment group validate') 'twee galleries, het netwerk en het sjabloon'
        foreach ($call in $script:CallArgs) {
            Assert-Equal 1 @($call | Where-Object { $_ -eq '--subscription' }).Count 'elke aanroep heeft --subscription'
        }

        $byDeployment = @{}
        for ($i = 0; $i -lt $script:Calls.Count; $i++) {
            if ($script:Calls[$i] -ne 'deployment group validate') { continue }
            $arguments = @($script:CallArgs[$i])
            $byDeployment[(Get-OptionValue -Arguments $arguments -Name '--name')] = Get-OptionValue -Arguments $arguments -Name '--resource-group'
            Assert-Equal 'none' (Get-OptionValue -Arguments $arguments -Name '--output') 'de validatie schrijft niets uit'
        }
        Assert-Equal 'rg-rise-gallery-primary' $byDeployment['rise-check-gallery-1-1234567890'] 'de eerste gallery wordt in haar eigen groep gevalideerd'
        Assert-Equal 'rg-rise-gallery-standby' $byDeployment['rise-check-gallery-2-1234567890'] 'de tweede gallery ook'
        Assert-Equal 'rg-rise-aibnet' $byDeployment['rise-check-aibnet-1234567890'] 'het bouwnetwerk in de netwerkgroep'
        Assert-Equal 'rg-rise-aib-we' $byDeployment['rise-check-template-1234567890'] 'het sjabloon in de bestaande groep van de identiteit en niet in een nieuwe groep'

        $summary = $run.Summary
        Assert-True ($summary -match '\*\*Uitkomst: gelukt\.\*\* Gelukt: 14, mislukt: 0, niet beantwoord: 0 \(van 14 controles\)\.') 'alle veertien controles zijn gelukt'
        Assert-Equal 14 ([regex]::Matches($summary, '(?m)^\| .* \| gelukt \|')).Count 'veertien rijen met gelukt'
        Assert-True ($summary.Contains('Deze run leest en valideert alleen. Er is niets gemaakt, er zijn geen VM''s en er zijn geen kosten.')) 'de samenvatting zegt dat er niets is gemaakt'
        Assert-True ($summary -match 'Sloten op rg-rise-gallery-primary: lock-gallery-primary \(CanNotDelete\)') 'de sloten met naam en niveau'
        Assert-True ($summary -match 'Sloten op rg-rise-aibnet: geen') 'geen slot op het netwerk is geen fout'
        Assert-True ($summary.Contains('Wat deze controle niet laat zien')) 'de samenvatting noemt wat ze niet laat zien'
        Assert-True ($summary.Contains('test-vm.bicep is niet gevalideerd')) 'het sjabloon van de test-VM is niet gevalideerd en dat staat er'
        Assert-True ($summary -match 'RISE-BUDGET vms=0 eur=0\.00') 'de telling voor het gedeelde budget'
        Assert-True ($summary -match "VM's aangemaakt door deze run: 0") 'geen VM'
        Assert-True ($summary.Contains('De build kan starten (mode build).')) 'de volgende stap'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'
        Assert-True ($run.Output -match 'De controle is geslaagd') 'het log meldt de uitkomst'
        $names = @('Run: branch, commit en schone werkmap', 'Configuratie, pakketten, manifest en Bicep \(zonder Azure\)', 'Aanmelding en leesrechten op het subscription', 'Resource providers staan op Registered')
        foreach ($name in $names) { Assert-Equal 'gelukt' (Get-RowState -Summary $summary -NamePattern $name) "rij $name" }

        # De beperking blijft niet hangen: na de controle werkt de helper voor een build weer.
        Set-FakeAz -Handler { param($Command, $Arguments) $null }
        [void] (Invoke-AzSafe -Arguments @('group', 'create', '--name', 'rg-x', '--location', 'westeurope') -Quiet)
        Assert-Equal 'group create' $script:Calls[0] 'na de controle mag een build weer iets maken'
    }

    Invoke-ImageTest -Name 'Check: een ontbrekende resource group is een fout met uitleg; er wordt niets gemaakt en niets gevalideerd in die groep' -Action {
        $run = Invoke-CheckRun -Name 'missing' -Handler (New-CheckHandler -Missing @{ 'rg-rise-gallery-primary' = $true; 'rg-rise-aib-we' = $true } -Locks $galleryLocks)
        Assert-True ($run.Error -match 'De controle is mislukt\. Mislukte controles \(2 van 14\)') 'de run faalt en noemt het aantal'
        Assert-True ($run.Error -match 'rg-rise-gallery-primary' -and $run.Error -match 'rg-rise-aib-we') 'en de groepen'
        $summary = $run.Summary
        Assert-True ($summary -match '\*\*Uitkomst: mislukt\.\*\* Gelukt: 8, mislukt: 2, niet beantwoord: 4 \(van 14 controles\)\.') 'de telling'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern 'Resource group rg-rise-gallery-primary is van de installatie \(gallery rise_exam_primary\)') 'de gallery-groep ontbreekt'
        Assert-True ((Get-RowDetail -Summary $summary -NamePattern 'Resource group rg-rise-gallery-primary is van de installatie \(gallery rise_exam_primary\)') -match 'deploy/bootstrap.*Deze controle maakt niets aan') 'de melding verwijst naar de installatie en zegt dat de controle niets maakt'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern 'Resource group rg-rise-aib-we is van de installatie \(identiteit van Image Builder\)') 'de identiteitsgroep ontbreekt'
        Assert-Equal 'gelukt' (Get-RowState -Summary $summary -NamePattern 'Resource group rg-rise-aibnet is van de installatie \(bouwnetwerk\)') 'het netwerk is er wel'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Validatie van gallery rise_exam_primary in rg-rise-gallery-primary') 'geen validatie in een groep die er niet is'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Validatie van het Image Builder-sjabloon in rg-rise-aib-we \(de groep van een run bestaat nog niet\)') 'het sjabloon is niet gevalideerd zonder bestaande groep'
        Assert-True ((Get-RowDetail -Summary $summary -NamePattern 'Validatie van het Image Builder-sjabloon in rg-rise-aib-we \(de groep van een run bestaat nog niet\)') -match 'Deze controle maakt geen groep') 'en dat staat erbij'
        Assert-Equal 'gelukt' (Get-RowState -Summary $summary -NamePattern 'Validatie van gallery rise_exam_standby in rg-rise-gallery-standby') 'de andere groepen zijn wel gevalideerd'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Sloten op de groepen van de galleries en het bouwnetwerk gelezen \(proef P-12\)') 'de sloten van een ontbrekende groep zijn niet gelezen'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Mag de identiteit van de workflow in de groepen schrijven\? \(afgeleid uit de validaties\)') 'het schrijfantwoord is niet compleet'
        Assert-Equal 2 (Get-CallCount 'deployment group validate') 'twee validaties (het netwerk en de tweede gallery)'
        Assert-Equal 2 (Get-CallCount 'lock list') 'sloten van de twee groepen die er zijn'
        Assert-Equal 0 $script:Unexpected.Count 'geen opdracht die iets maakt'
        Assert-True ($summary -match 'RISE-BUDGET vms=0 eur=0\.00') 'geen kosten'
        Assert-True ($summary.Contains('Los de mislukte controles op')) 'de volgende stap is oplossen'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output + $run.Error))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Check: een resource provider die niet op Registered staat, is een fout; de rest van de controle draait door' -Action {
        $run = Invoke-CheckRun -Name 'provider' -Handler (New-CheckHandler -Locks $galleryLocks -ProviderState @{ 'Microsoft.KeyVault' = 'NotRegistered' })
        Assert-True ($run.Error -match 'Resource providers staan op Registered') 'de run faalt op de providers'
        Assert-Equal 'mislukt' (Get-RowState -Summary $run.Summary -NamePattern 'Resource providers staan op Registered') 'de rij is mislukt'
        Assert-True ((Get-RowDetail -Summary $run.Summary -NamePattern 'Resource providers staan op Registered') -match 'Microsoft\.KeyVault \(NotRegistered\).*registreert ze.*registreert niets') 'de melding noemt de provider en dat de installatie registreert'
        Assert-Equal 13 ([regex]::Matches($run.Summary, '(?m)^\| .* \| gelukt \|')).Count 'alle andere controles zijn gelukt'
        Assert-Equal 7 (Get-CallCount 'provider show') 'alle providers zijn gelezen'
        Assert-Equal 4 (Get-CallCount 'deployment group validate') 'de validaties draaien toch'
    }

    Invoke-ImageTest -Name 'Check: een fout in het sjabloon valt op in de validatie, met de reden uit Azure' -Action {
        $run = Invoke-CheckRun -Name 'template' -Handler (New-CheckHandler -Locks $galleryLocks -ValidateOutcome @{ 'rise-check-template-1234567890' = 'template' })
        Assert-True ($run.Error -match 'De controle is mislukt\. Mislukte controles \(1 van 14\)') 'een controle is mislukt'
        $name = 'Validatie van het Image Builder-sjabloon in rg-rise-aib-we \(de groep van een run bestaat nog niet\)'
        Assert-Equal 'mislukt' (Get-RowState -Summary $run.Summary -NamePattern $name) 'het sjabloon is mislukt'
        Assert-True ((Get-RowDetail -Summary $run.Summary -NamePattern $name) -match "InvalidTemplate.*onbekende eigenschap 'osDiskSizeGb' op type 'ImageTemplateVmProfile'") 'met de foutcodes en de verkeerde eigenschapsnaam uit Azure'
        Assert-True ((Get-RowDetail -Summary $run.Summary -NamePattern $name) -notmatch 'tracking id|validation procedure|inner errors') 'maar niet de tekst van Azure'
        Assert-Equal 'gelukt' (Get-RowState -Summary $run.Summary -NamePattern 'Mag de identiteit van de workflow in de groepen schrijven\? \(afgeleid uit de validaties\)') 'het schrijfantwoord komt uit de groepen van de galleries en het netwerk'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output + $run.Error))) 'geen ID''s in de melding'
    }

    Invoke-ImageTest -Name 'Check: kan de dienst niet valideren, dan is dat niet beantwoord en geen fout' -Action {
        $run = Invoke-CheckRun -Name 'unavailable' -Handler (New-CheckHandler -Locks $galleryLocks -ValidateOutcome @{ 'rise-check-template-1234567890' = 'unavailable'; 'rise-check-gallery-2-1234567890' = 'unavailable' })
        Assert-Equal '' $run.Error 'de run slaagt'
        $summary = $run.Summary
        Assert-True ($summary -match '\*\*Uitkomst: gelukt, met open vragen\.\*\* Gelukt: 11, mislukt: 0, niet beantwoord: 3 \(van 14 controles\)\.') 'gelukt met drie open vragen: twee validaties en het schrijfantwoord'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Validatie van gallery rise_exam_standby in rg-rise-gallery-standby') 'de gallery is niet gevalideerd'
        Assert-True ((Get-RowDetail -Summary $summary -NamePattern 'Validatie van gallery rise_exam_standby in rg-rise-gallery-standby') -match 'De dienst kon deze uitrol niet valideren.*ServiceUnavailable') 'met de reden'
        Assert-Equal 'gelukt' (Get-RowState -Summary $summary -NamePattern 'Validatie van gallery rise_exam_primary in rg-rise-gallery-primary') 'de andere validaties slaagden'
        Assert-True ($summary.Contains('Bekijk de controles die niet beantwoord zijn.')) 'de volgende stap'
        Assert-True ($run.Output -match 'De controle is geslaagd') 'het log meldt de uitkomst'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Check: ontbrekende rechten bij de validatie beantwoorden de vraag of de identiteit mag schrijven, met de rolactie en zonder ID''s' -Action {
        $run = Invoke-CheckRun -Name 'denied' -Handler (New-CheckHandler -Locks $galleryLocks -ValidateOutcome @{ 'rise-check-gallery-1-1234567890' = 'authorization' })
        Assert-True ($run.Error -match 'De controle is mislukt\. Mislukte controles \(2 van 14\)') 'de validatie en het schrijfantwoord zijn mislukt'
        $answer = 'Mag de identiteit van de workflow in de groepen schrijven\? \(afgeleid uit de validaties\)'
        Assert-Equal 'mislukt' (Get-RowState -Summary $run.Summary -NamePattern $answer) 'de identiteit mag niet schrijven'
        $detail = Get-RowDetail -Summary $run.Summary -NamePattern $answer
        Assert-True ($detail -match 'rg-rise-gallery-primary' -and $detail -match 'Microsoft\.Compute/galleries/write') 'de groep en de rolactie die ontbreekt'
        Assert-True ($run.Summary -match 'Rolrechten die Azure weigerde tijdens deze controle: Microsoft\.Compute/galleries/write') 'de rolactie staat ook bij de rolrechten'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output + $run.Error))) 'geen ID''s'
        Assert-True ($run.Summary -notmatch 'does not have authorization|the scope is invalid') 'de tekst van Azure staat er niet in, alleen de code en de actie'
    }

    Invoke-ImageTest -Name 'Check: als aanmelden of lezen niet lukt, staat de reden zonder ID''s in de samenvatting' -Action {
        $run = Invoke-CheckRun -Name 'login' -Handler (New-CheckHandler -Locks $galleryLocks -GroupListFails)
        $name = 'Aanmelding en leesrechten op het subscription'
        Assert-Equal 'mislukt' (Get-RowState -Summary $run.Summary -NamePattern $name) 'de aanmelding is mislukt'
        $detail = Get-RowDetail -Summary $run.Summary -NamePattern $name
        Assert-True ($detail -match 'AuthorizationFailed' -and $detail -match 'resourcegroups/read') 'de reden uit Azure staat er'
        Assert-True ($run.Summary -match 'Rolrechten die Azure weigerde tijdens deze controle: Microsoft\.Resources/subscriptions/resourcegroups/read') 'de rolactie die ontbreekt'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output + $run.Error))) 'geen ID''s'
        Assert-Equal 13 ([regex]::Matches($run.Summary, '(?m)^\| .* \| gelukt \|')).Count 'de andere controles draaien toch'
    }

    Invoke-ImageTest -Name 'Check: sloten worden alleen gelezen; een slot op het netwerk of een gallery zonder CanNotDelete krijgt een opmerking, geen fout' -Action {
        $locks = @{
            'rg-rise-gallery-primary' = @(@{ name = 'lock-gallery-primary'; level = 'CanNotDelete' })
            'rg-rise-aibnet' = @(@{ name = 'lock-network'; level = 'CanNotDelete' })
        }
        $run = Invoke-CheckRun -Name 'locks' -Handler (New-CheckHandler -Locks $locks)
        Assert-Equal '' $run.Error 'sloten maken de controle niet rood'
        $detail = Get-RowDetail -Summary $run.Summary -NamePattern 'Sloten op de groepen van de galleries en het bouwnetwerk gelezen \(proef P-12\)'
        Assert-True ($detail -match 'rg-rise-gallery-primary: lock-gallery-primary \(CanNotDelete\)') 'naam en niveau van het slot op de gallery'
        Assert-True ($detail -match 'rg-rise-aibnet: lock-network \(CanNotDelete\)') 'naam en niveau van het slot op het netwerk'
        Assert-True ($detail -match 'rg-rise-gallery-standby: geen slot') 'een groep zonder slot'
        Assert-True ($detail -match 'let op: op rg-rise-gallery-standby staat geen slot CanNotDelete') 'een gallery zonder slot krijgt een opmerking'
        Assert-True ($detail -match 'let op: op rg-rise-aibnet staat een slot.*Container Instance') 'een slot op het netwerk kan het opruimen blokkeren'
        Assert-Equal 'gelukt' (Get-RowState -Summary $run.Summary -NamePattern 'Sloten op de groepen van de galleries en het bouwnetwerk gelezen \(proef P-12\)') 'de uitkomst blijft gelukt'
        Assert-Equal 3 (Get-CallCount 'lock list') 'alleen lezen'

        $run = Invoke-CheckRun -Name 'locks2' -Handler (New-CheckHandler -LocksUnreadable)
        Assert-Equal '' $run.Error 'sloten die niet te lezen zijn, maken de controle ook niet rood'
        $name = 'Sloten op de groepen van de galleries en het bouwnetwerk gelezen \(proef P-12\)'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $run.Summary -NamePattern $name) 'niet beantwoord'
        Assert-True ((Get-RowDetail -Summary $run.Summary -NamePattern $name) -match 'niet te lezen.*AuthorizationFailed.*locks/read') 'met de reden'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Check: als de controles van de run mislukken, wordt er niets in Azure gelezen' -Action {
        foreach ($case in @(
                @{ Name = 'dirty'; Option = @{ Clean = $false }; Pattern = 'niet schoon' },
                @{ Name = 'branch'; Option = @{ Ref = 'refs/heads/andere' }; Pattern = 'alleen vanaf de hoofdbranch' },
                @{ Name = 'commit'; Option = @{ Head = ('b' * 40) }; Pattern = 'niet de commit van de run' })) {
            $run = Invoke-CheckRun -Name $case.Name -Handler (New-CheckHandler) -ContextOption $case.Option
            Assert-True ($run.Error -match 'De controle is mislukt\. Mislukte controles \(1 van 8\)') "de run faalt: $($case.Name)"
            Assert-Equal 0 $script:Calls.Count "geen enkele az-aanroep: $($case.Name)"
            Assert-Equal 'mislukt' (Get-RowState -Summary $run.Summary -NamePattern 'Run: branch, commit en schone werkmap') 'de controle van de run is mislukt'
            Assert-True ((Get-RowDetail -Summary $run.Summary -NamePattern 'Run: branch, commit en schone werkmap') -match $case.Pattern) "de reden: $($case.Pattern)"
            Assert-Equal 7 ([regex]::Matches($run.Summary, '(?m)^\| .* \| niet beantwoord \|')).Count 'de rest is niet beantwoord'
            Assert-True ($run.Summary -match 'het is niet in Azure gelezen|niets in Azure gelezen of gevalideerd') 'en de samenvatting zegt dat er niets in Azure is gelezen'
            Assert-True ($run.Summary -match 'RISE-BUDGET vms=0 eur=0\.00') 'geen kosten'
        }
    }

    Invoke-ImageTest -Name 'Check: een ongeldige configuratie stopt de controle voor Azure, met de rest als niet beantwoord' -Action {
        $summaryFile = Join-Path $work 'summary-badconfig.md'
        $env:GITHUB_STEP_SUMMARY = $summaryFile
        Reset-AzSafeState
        Set-FakeAz -Handler (New-CheckHandler)
        $context = New-CheckContext -WorkDirectory (Join-Path $work 'badconfig')
        $context.Config = 'image/config/bestaat-niet.json'
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode check }
        Assert-True ($captured.Error -match 'Mislukte controles \(1 van 9\)') 'een controle is mislukt (zonder leesbare configuratie geldt de standaardbouwmethode vm, met zeven Azure-controles)'
        Assert-Equal 0 $script:Calls.Count 'geen az-aanroep zonder geldige configuratie'
        $summary = Get-Content -LiteralPath $summaryFile -Raw
        Assert-Equal 'gelukt' (Get-RowState -Summary $summary -NamePattern 'Run: branch, commit en schone werkmap') 'de controle van de run slaagde'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern 'Configuratie, pakketten, manifest en Bicep \(zonder Azure\)') 'de configuratie is mislukt'
        Assert-Equal 7 ([regex]::Matches($summary, '(?m)^\| .* \| niet beantwoord \|')).Count 'de Azure-controles zijn niet beantwoord'
        Assert-True ($summary.Contains('Zonder geldige configuratie zijn de namen van de groepen niet bekend')) 'met de reden'
    }

    Invoke-ImageTest -Name 'Check: -PreflightOnly met mode check doet alleen de controles zonder Azure' -Action {
        $run = Invoke-CheckRun -Name 'offline' -Handler (New-CheckHandler) -PreflightOnly
        Assert-Equal '' $run.Error 'de offline controle slaagt'
        Assert-Equal 0 $script:Calls.Count 'geen az-aanroep'
        Assert-True ($run.Output -match 'De controles zonder Azure zijn geslaagd') 'het log meldt de uitkomst'
        Assert-Equal '' $run.Summary 'geen samenvatting van de controle'
    }

    Invoke-ImageTest -Name 'Check: een groep die bestaat maar niet van de installatie is (naam en tags), is een fout en er wordt niets naartoe gevalideerd' -Action {
        $tags = @{
            'rg-rise-gallery-primary' = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' }
            'rg-rise-aibnet' = [ordered]@{ 'rise-owner' = 'rise'; 'rise-purpose' = 'Geheime tekst van iemand' }
            'rg-rise-aib-we' = $null
        }
        $run = Invoke-CheckRun -Name 'provenance' -Handler (New-CheckHandler -Locks $galleryLocks -GroupTags $tags)
        Assert-True ($run.Error -match 'De controle is mislukt\. Mislukte controles \(3 van 14\)') 'drie groepen zijn niet van de installatie'
        $summary = $run.Summary
        $gallery = 'Resource group rg-rise-gallery-primary is van de installatie \(gallery rise_exam_primary\)'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern $gallery) 'de gallery-groep zonder rise-purpose'
        Assert-True ((Get-RowDetail -Summary $summary -NamePattern $gallery) -match 'de tag rise-purpose ontbreekt \(verwacht: gallery\).*De pipeline schrijft er niets naartoe') 'met wat er mist en dat er niets naartoe gaat'
        $network = 'Resource group rg-rise-aibnet is van de installatie \(bouwnetwerk\)'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern $network) 'het bouwnetwerk met een vreemd doel'
        Assert-True ((Get-RowDetail -Summary $summary -NamePattern $network) -match 'de tag rise-purpose is \(andere waarde, niet getoond\) en moet image-network zijn') 'een andere waarde wordt niet getoond'
        Assert-True ($summary -notmatch 'Geheime') 'de tekst van een tag staat niet in de samenvatting'
        $identity = 'Resource group rg-rise-aib-we is van de installatie \(identiteit van Image Builder\)'
        Assert-Equal 'mislukt' (Get-RowState -Summary $summary -NamePattern $identity) 'de identiteitsgroep zonder tags'
        Assert-Equal 'niet beantwoord' (Get-RowState -Summary $summary -NamePattern 'Validatie van gallery rise_exam_primary in rg-rise-gallery-primary') 'er wordt niets gevalideerd in een groep die niet van de installatie is'
        Assert-Equal 1 (Get-CallCount 'deployment group validate') 'alleen de tweede gallery is gevalideerd'
        Assert-Equal 0 $script:Unexpected.Count 'er is niets gemaakt'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output + $run.Error))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Check: de bouwstenen (uitkomst van een stap, schrijfantwoord, sloten, tabelcel)' -Action {
        $checks = [System.Collections.Generic.List[object]]::new()
        $none = Invoke-CheckStep -Checks $checks -Name 'a' -Action { param($x) }
        Assert-Equal 'gelukt' $none.State 'een actie zonder uitkomst is gelukt'
        $open = Invoke-CheckStep -Checks $checks -Name 'b' -Argument 5 -Action { param($x) [pscustomobject]@{ State = 'niet beantwoord'; Detail = "waarde $x" } }
        Assert-Equal 'niet beantwoord' $open.State 'de actie bepaalt de uitkomst'
        Assert-Equal 'waarde 5' $open.Detail 'de actie krijgt het argument'
        $failed = Invoke-CheckStep -Checks $checks -Name 'c' -Action { param($x) throw "kapot met $leak" }
        Assert-Equal 'mislukt' $failed.State 'een fout is mislukt'
        Assert-True ($failed.Detail -match 'kapot met <id>') 'zonder ID in de toelichting'
        $skipped = Invoke-CheckStep -Checks $checks -Name 'd' -SkipReason 'omdat het kan' -Action { throw 'mag niet draaien' }
        Assert-Equal 'niet beantwoord' $skipped.State 'overgeslagen is niet beantwoord'
        Assert-Equal 'omdat het kan' $skipped.Detail 'met de reden'
        $stray = Invoke-CheckStep -Checks $checks -Name 'e' -Action { param($x) 'tekst'; 42; [pscustomobject]@{ State = 'gelukt'; Detail = 'ok' } }
        Assert-Equal 'ok' $stray.Detail 'uitvoer zonder uitkomst wordt genegeerd'
        $unknown = Invoke-CheckStep -Checks $checks -Name 'f' -Action { param($x) [pscustomobject]@{ State = 'geslaagd' } }
        Assert-Equal 'mislukt' $unknown.State 'een onbekende uitkomst is mislukt'
        Assert-Equal 6 $checks.Count 'elke stap staat in de lijst'
        $verdict = Get-CheckVerdict -Check @($checks)
        Assert-True ($verdict.Total -eq 6 -and $verdict.Passed -eq 2 -and $verdict.Failed -eq 2 -and $verdict.Open -eq 2) 'het oordeel telt per uitkomst'

        $ok = @{ Group = 'rg-a'; State = 'geslaagd'; Authorization = $false }
        $denied = @{ Group = 'rg-b'; State = 'mislukt'; Authorization = $true }
        $template = @{ Group = 'rg-c'; State = 'mislukt'; Authorization = $false }
        $service = @{ Group = 'rg-d'; State = 'niet uitgevoerd'; Authorization = $false }
        $answer = Get-WriteAccessAnswer -Validation @($ok) -ExpectedGroup @('rg-a')
        Assert-Equal 'gelukt' $answer.State 'alles gevalideerd is gelukt'
        Assert-True ($answer.Detail -match 'geen bewijs dat schrijven lukt') 'met de beperking van validate'
        $answer = Get-WriteAccessAnswer -Validation @($ok, $denied) -ExpectedGroup @('rg-a', 'rg-b') -RoleAction @('Microsoft.Compute/galleries/write')
        Assert-Equal 'mislukt' $answer.State 'een geweigerde groep is mislukt'
        Assert-True ($answer.Detail -match 'rg-b' -and $answer.Detail -match 'Microsoft\.Compute/galleries/write') 'met de groep en de rolactie'
        Assert-Equal 'niet beantwoord' (Get-WriteAccessAnswer -Validation @($ok) -ExpectedGroup @('rg-a', 'rg-x')).State 'een groep zonder validatie maakt het antwoord niet beantwoord'
        Assert-Equal 'niet beantwoord' (Get-WriteAccessAnswer -Validation @($ok, $template) -ExpectedGroup @('rg-a', 'rg-c')).State 'een sjabloonfout zegt niets over de rechten'
        Assert-Equal 'niet beantwoord' (Get-WriteAccessAnswer -Validation @($ok, $service) -ExpectedGroup @('rg-a', 'rg-d')).State 'een dienst die niet kan valideren zegt niets over de rechten'
        Assert-Equal 'niet beantwoord' (Get-WriteAccessAnswer -Validation @() -ExpectedGroup @('rg-a')).State 'zonder validaties geen antwoord'

        $summaries = @(
            [pscustomobject]@{ ResourceGroup = 'rg-gallery'; Readable = $true; Locks = @([pscustomobject]@{ Name = 'slot'; Level = 'ReadOnly' }); Error = '' },
            [pscustomobject]@{ ResourceGroup = 'rg-net'; Readable = $false; Locks = @(); Error = 'geen toegang' })
        $text = Format-LockCheckDetail -Summary $summaries -GalleryGroup @('rg-gallery') -NetworkGroup 'rg-net'
        Assert-True ($text -match 'rg-gallery: slot \(ReadOnly\)' -and $text -match 'rg-net: niet te lezen \(geen toegang\)') 'naam, niveau en een groep die niet te lezen is'
        Assert-True ($text -match 'let op: op rg-gallery staat geen slot CanNotDelete') 'een ReadOnly-slot is geen CanNotDelete'
        Assert-Equal 'a / b c' (Format-CheckCell -Text "a | b`nc") 'een tabelcel heeft geen kolomteken en geen regeleinde'
        $lines = @(New-CheckSummaryLine -Check @($checks) -Config 'rise-test.json')
        Assert-True (@($lines | Where-Object { $_ -eq '| a | gelukt |  |' }).Count -eq 1) 'een rij zonder toelichting'
    }

    Invoke-ImageTest -Name 'Check: de samenvatting en het log bevatten nooit een GUID, ook niet uit een raar antwoord van Azure' -Action {
        $weird = New-CheckHandler -Locks $galleryLocks -ValidateOutcome @{ 'rise-check-aibnet-1234567890' = 'template'; 'rise-check-gallery-2-1234567890' = 'authorization' }
        $run = Invoke-CheckRun -Name 'weird' -Handler $weird -ContextOption @{}
        Assert-True ($run.Error.Length -gt 0) 'de run faalt'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output + $run.Error))) 'geen GUID in de samenvatting, het log en de fout'
        Assert-True ($run.Summary -notmatch 'tracking id|does not have authorization|validation procedure') 'de tekst van Azure staat er niet in'
        Assert-True ($run.Summary -notmatch '00000000-0000-0000') 'ook de gereserveerde ID''s zijn weg'
    }
}
finally {
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    $env:GITHUB_STEP_SUMMARY = $previousSummary
    $env:RISE_DISK_CONTROLLERS = $previousDisk
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
