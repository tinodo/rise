Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-ImageBuild.ps1')
. (Join-Path $buildRoot 'Invoke-ImageCleanup.ps1')

# Mode test van de image-build: een bestaande imageversie testen, zonder te bouwen. Alles draait met een nep-az en een nepteststap; er gaat
# niets naar Azure en alle wachttijden zijn nep. De echte teststap (Invoke-PostBuildTests, met de diagnose en de experimenten) wordt in
# Test-BuildPostBuild.ps1 en Test-BuildDiagnose.ps1 getest; hier staat een nepversie die onthoudt wat ze kreeg.

$subscription = '00000000-0000-0000-0000-000000000101'
$sha = ('a' * 40)
$runGroup = 'rg-riseproof-image-1234567890'
$galleryGroup = 'rg-rise-gallery-primary'
$baseTime = [datetime]::Parse('2026-12-24T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$testConfig = 'image/config/rise-smoke-test.json'

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

# Een nep van Azure voor mode test: de galleries, de versie, de groep van de run en een VM die de nepteststap maakt.
function Set-ModeFake {
    param([hashtable] $Option = @{})

    $defaults = @{
        VersionExists = $true
        Provisioning = 'Succeeded'
        Regions = @{ 'West Europe' = 'Completed' }
        NoReplicationStatus = $false
        ShowFails = $false
        GalleryTags = @{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'gallery' }
        RunGroupExists = $false
        GroupCreateFails = $false
        DeleteVmFails = $false
        Hook = @{ Passed = $true; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): GESLAAGD'); DiagnoseLines = @("- Test-VM 1 (gallery rise_exam_primary, regio westeurope): de eerste start slaagde; geen diagnose nodig."); Vms = 1 }
    }
    foreach ($key in $Option.Keys) { $defaults[$key] = $Option[$key] }
    Reset-AzSafeState
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:CallArgs = [System.Collections.Generic.List[object]]::new()
    $script:Fake = [pscustomobject]@{ Options = $defaults; Groups = @{}; Vms = [System.Collections.Generic.List[string]]::new() }
    if ($defaults.RunGroupExists) { $script:Fake.Groups[$runGroup] = $true }
    $script:Fake.Groups[$galleryGroup] = $true
    $script:HookContext = $null
    $script:HookRemaining = $null
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $script:CallArgs.Add(@($Arguments))
        $answer = Invoke-ModeFakeCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function Invoke-ModeFakeCommand {
    param([string] $Command, [object[]] $Arguments)

    $fake = $script:Fake
    $o = $fake.Options
    switch ($Command) {
        'provider show' { return New-Answer -Json 'Registered' }
        'group list' { return New-Answer -Json '[]' }
        'monitor activity-log' { return New-Answer -Json '[]' }
        'image builder list' { return New-Answer -Json '[]' }
        'resource list' { return New-Answer -Json '[]' }
        'group exists' {
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            return New-Answer -Json $(if ($fake.Groups.ContainsKey($name) -and $fake.Groups[$name]) { 'true' } else { 'false' })
        }
        'group create' {
            if ($o.GroupCreateFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (AuthorizationFailed) Microsoft.Resources/subscriptions/resourcegroups/write' }
            $fake.Groups[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $true
            return $null
        }
        'group delete' { $fake.Groups[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $false; return $null }
        'group show' {
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            if (-not ($fake.Groups.ContainsKey($name) -and $fake.Groups[$name])) { return New-Answer -ExitCode 3 -Error "ERROR: (ResourceGroupNotFound) Resource group '$name' could not be found." }
            $tags = if ($name -eq $runGroup) { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-24T08:00:00Z'; 'delete-after' = '2026-12-24T16:00:00Z' } } else { $o.GalleryTags }
            return New-Answer -Json (([ordered]@{ name = $name; managedBy = $null; tags = $tags }) | ConvertTo-Json -Depth 5 -Compress)
        }
        'sig image-version show' {
            if ($o.ShowFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (InternalServerError) probeer het later opnieuw' }
            if (-not $o.VersionExists) { return New-Answer -ExitCode 3 -Error 'ERROR: (ResourceNotFound) de versie bestaat niet' }
            $summary = @($o.Regions.Keys | ForEach-Object { [ordered]@{ region = $_; state = $o.Regions[$_]; progress = 100 } })
            $document = [ordered]@{ provisioningState = $o.Provisioning }
            if (-not $o.NoReplicationStatus) { $document['replicationStatus'] = [ordered]@{ aggregatedState = 'Completed'; summary = $summary } }
            return New-Answer -Json ($document | ConvertTo-Json -Depth 6 -Compress)
        }
        'vm list' { return New-Answer -Json (@($fake.Vms) | ConvertTo-Json -Compress -AsArray) }
        'vm delete' {
            if ($o.DeleteVmFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM is bezig' }
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            [void] $fake.Vms.Remove([string] $name)
            return $null
        }
        default { return $null }
    }
}

# De nepteststap: onthoudt de context die ze kreeg, maakt (naar de opties) een VM die telt, en geeft de uitkomst terug. Ze vervangt
# Invoke-PostBuildTests in deze test; de echte functie draait in Test-BuildPostBuild.ps1 en Test-BuildDiagnose.ps1.
function Invoke-PostBuildTests {
    param([Parameter(Mandatory)] [object] $Context)

    $script:HookContext = $Context
    $script:HookRemaining = Get-RunRemainingMinutes -Clock $Context.Clock
    $hook = $script:Fake.Options.Hook
    for ($i = 1; $i -le [int] $hook.Vms; $i++) {
        $Context.TestVmSink.Add(@{ Size = 'Standard_D4s_v5'; Minutes = [double] 30; NetworkMinutes = [double] 30; Region = 'westeurope'; Gallery = 'rise_exam_primary' })
        $script:Fake.Vms.Add("vm-risetest-$i")
    }
    return [pscustomobject]@{ Passed = [bool] $hook.Passed; FailureReason = $(if ($hook.ContainsKey('FailureReason')) { [string] $hook.FailureReason } else { '' }); TestVms = @($Context.TestVmSink); Lines = @($hook.Lines); Results = $(if ($hook.ContainsKey('Results')) { @($hook.Results) } else { @() }); DiagnoseLines = @($hook.DiagnoseLines); SafetyNetLines = $(if ($hook.ContainsKey('SafetyNetLines')) { @($hook.SafetyNetLines) } else { @() }); OverlayLines = $(if ($hook.ContainsKey('OverlayLines')) { @($hook.OverlayLines) } else { @() }); VariantLines = $(if ($hook.ContainsKey('VariantLines')) { @($hook.VariantLines) } else { @() }); ExperimentLines = $(if ($hook.ContainsKey('ExperimentLines')) { @($hook.ExperimentLines) } else { @() }); BootLines = $(if ($hook.ContainsKey('BootLines')) { @($hook.BootLines) } else { @() }) }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    try { & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) } } catch { $failure = $_.Exception.Message }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure }
}

function New-ModeContext {
    param([string] $Name, [string] $Config = $testConfig, [string] $Mode = 'test', [string] $Version = '2026.12.1')

    $script:Now = $baseTime
    return New-ImageBuildContext -Config $Config -Repository 'tinodo/rise' -CommitSha $sha -Ref 'refs/heads/main' -RunId '1234567890' -RunAttempt 1 `
        -WorkDirectory (Join-Path $work $Name) -RepositoryRoot (Get-RepositoryRoot) -Mode $Mode -Version $Version `
        -Bicep { param($File, $Out) [IO.File]::WriteAllText($Out, '{}') } -GitHead { param($Root) $sha } -GitClean { param($Root) $true } `
        -Sleep { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) } -Clock { $script:Now = $script:Now.AddSeconds(1); $script:Now } `
        -ResolveHost { param($Name) [pscustomobject]@{ Outcome = 'resolved'; Detail = '' } }
}

# Een hele run van mode test via Invoke-ImageBuildMain, met de nep-az en de nepteststap. Geeft de samenvatting, het log en de fout.
function Invoke-ModeRun {
    param([Parameter(Mandatory)] [string] $Name, [hashtable] $Option = @{}, [string] $Version = '2026.12.1', [string] $Config = $testConfig, [switch] $PreflightOnly)

    $summaryFile = Join-Path $work "summary-$Name.md"
    $env:GITHUB_STEP_SUMMARY = $summaryFile
    Set-ModeFake -Option $Option
    $context = New-ModeContext -Name $Name -Version $Version -Config $Config
    $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode test -PreflightOnly:$PreflightOnly }
    $summary = if (Test-Path -LiteralPath $summaryFile) { Get-Content -LiteralPath $summaryFile -Raw } else { '' }
    return [pscustomobject]@{ Summary = $summary; Output = $captured.Output; Error = $captured.Error; Context = $context }
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousDisk = $env:RISE_DISK_CONTROLLERS
$env:AZURE_SUBSCRIPTION_ID = $subscription
$env:RISE_DISK_CONTROLLERS = ''
$env:GITHUB_STEP_SUMMARY = ''
try {
    Invoke-ImageTest -Name 'Invoer: de versie is een exacte naam jaar.maand.nummer, nooit latest, en hoort alleen bij mode test' -Action {
        foreach ($good in '2026.12.1', '2027.1.12', '2026.9.999999', '2030.11.7') {
            Assert-True (Test-ImageVersionName -Version $good) "geldig: $good"
            Assert-ImageBuildInput -Mode test -Version $good
        }
        $bad = @('', 'latest', 'LATEST', 'Latest', '2026.12', '2026.12.1.1', '2026.012.1', '2026.12.01', '2026.13.1', '2026.0.1', '2026.12.0', '2026.12.1000000', ' 2026.12.1', '2026.12.1 ',
            "2026.12.1`n", "2026.12.1`r`n", '2026.12.1;whoami', '../2026.12.1', '2026-12-1', '26.12.1', '2026.12.1-beta', 'v2026.12.1', '00000000-0000-0000-0000-000000000301', ('2026.12.' + [string] [char] 0x0661))
        foreach ($item in $bad) {
            Assert-True (-not (Test-ImageVersionName -Version $item)) "ongeldig: '$($item -replace "`r", '\r' -replace "`n", '\n')'"
            Assert-Throws { Assert-ImageBuildInput -Mode test -Version $item } 'version' 'mode test weigert een versie die geen exacte naam is'
        }
        Assert-True (-not (Test-ImageVersionName -Version $null)) 'geen versie'
        # De melding noemt de invoer nooit zelf: alleen de lengte. Een ID dat als versie wordt meegegeven, komt dus niet in het log.
        $secret = '00000000-0000-0000-0000-000000000301'
        $captured = Invoke-Capture -Action { Assert-ImageBuildInput -Mode test -Version $secret }
        Assert-True ($captured.Error -ne '' -and -not $captured.Error.Contains($secret)) 'de ongeldige invoer staat niet in de melding'
        Assert-True ($captured.Error -match '\(36 tekens\)') 'wel de lengte'
        Assert-Throws { Assert-ImageBuildInput -Mode test -Version '' } 'heeft de invoer .version. nodig' 'mode test zonder versie'
        foreach ($mode in 'build', 'check') {
            Assert-ImageBuildInput -Mode $mode -Version ''
            Assert-Throws { Assert-ImageBuildInput -Mode $mode -Version '2026.12.1' } "alleen bij mode test.*Bij mode $mode is hij leeg" "een versie bij mode $mode"
        }
    }

    Invoke-ImageTest -Name 'Invoer: de offline controle weigert een ongeldige versie, een versie bij een andere mode en een configuratie zonder tests, en laat een geldige door' -Action {
        $good = Invoke-ModeRun -Name 'p1' -PreflightOnly
        Assert-Equal '' $good.Error "een geldige versie met rise-smoke-test.json (fout: '$($good.Error)')"
        Assert-True ($good.Output -match 'De controles zonder Azure zijn geslaagd') 'de offline controle slaagt'
        Assert-Equal 0 $script:Calls.Count 'de offline controle vraagt niets aan Azure'
        foreach ($item in 'latest', '2026.12', "2026.12.1`n") {
            $bad = Invoke-ModeRun -Name 'p2' -Version $item -PreflightOnly
            Assert-True ($bad.Error -match "invoer 'version'") "de offline controle weigert '$($item -replace "`n", '\n')'"
            Assert-Equal 0 $script:Calls.Count 'en vraagt niets aan Azure'
        }
        $none = Invoke-ModeRun -Name 'p3' -Version '' -PreflightOnly
        Assert-True ($none.Error -match "heeft de invoer 'version' nodig") 'mode test zonder versie wordt vooraf geweigerd'
        # Een tekst bij een andere mode: de offline controle draait dan als build en weigert de stray versie.
        $context = New-ModeContext -Name 'p4' -Mode build -Version '2026.12.1'
        $stray = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode build -PreflightOnly }
        Assert-True ($stray.Error -match "alleen bij mode test.*Bij mode build is hij leeg") 'een versie bij mode build wordt vooraf geweigerd'
        # De configuratie zonder tests na de build: mode test heeft ze nodig.
        $disabled = Invoke-ModeRun -Name 'p5' -Config 'image/config/rise-test.json' -PreflightOnly
        Assert-True ($disabled.Error -match 'postBuild\.enabled staat niet op true') 'zonder postBuild.enabled is er niets te testen'
    }

    Invoke-ImageTest -Name 'Configuratie: elke gallery die getest wordt staat in een groep die met rg-rise-gallery- begint' -Action {
        $config = Read-ImageConfig -Path $testConfig -CheckPacks
        Assert-ImageTestConfig -Config $config
        Assert-Equal 'rg-rise-gallery-primary' $config.galleries[0].resourceGroup 'de groep van de rooktest'
        $config.galleries[0].resourceGroup = 'rg-rise-aib-we'
        Assert-Throws { Assert-ImageTestConfig -Config $config } 'rg-rise-gallery-' 'een groep die niet van de galleries is, wordt geweigerd'
        $config.galleries[0].resourceGroup = 'RG-RISE-GALLERY-X'
        Assert-Throws { Assert-ImageTestConfig -Config $config } 'rg-rise-gallery-' 'ook in hoofdletters niet (de naam wordt letterlijk vergeleken)'
        $off = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
        Assert-Throws { Assert-ImageTestConfig -Config $off } 'postBuild\.enabled' 'de tests moeten aan staan'
    }

    Invoke-ImageTest -Name 'Mode test: leest de versie, maakt alleen de groep van de run, test met de nepteststap en bouwt niets (geen bouw-VM, geen versie, geen wijziging in de galleries)' -Action {
        $run = Invoke-ModeRun -Name 'm1'
        Assert-Equal '' $run.Error "de run slaagt (fout: '$($run.Error)')"
        $allowed = @('provider show', 'group show', 'sig image-version show', 'group exists', 'group create', 'monitor activity-log')
        $unexpected = @($script:Calls | Where-Object { $_ -notin $allowed } | Select-Object -Unique)
        Assert-Equal 0 $unexpected.Count "alleen lezen, de groep van de run en de nepteststap: $($unexpected -join ', ')"
        foreach ($forbidden in 'sig image-version create', 'sig image-version update', 'sig image-version delete', 'vm create', 'image builder run', 'group delete', 'lock delete', 'lock create', 'deployment group create', 'deployment group validate') {
            Assert-True ($script:Calls -notcontains $forbidden) "geen $forbidden"
        }
        Assert-Equal 1 @($script:Calls | Where-Object { $_ -eq 'group create' }).Count 'een groep gemaakt'
        $createIndex = $script:Calls.IndexOf('group create')
        Assert-Equal $runGroup (Get-OptionValue -Arguments $script:CallArgs[$createIndex] -Name '--name') 'de groep van deze run'
        Assert-True (($script:CallArgs[$createIndex] -join ' ') -match 'rise-run=1234567890') 'met de tag van deze run'
        # Het lezen van de versie gebeurt in de groep van de gallery, met de definitie en de exacte naam.
        $showIndex = $script:Calls.IndexOf('sig image-version show')
        Assert-Equal $galleryGroup (Get-OptionValue -Arguments $script:CallArgs[$showIndex] -Name '--resource-group') 'gelezen in de groep van de gallery'
        Assert-Equal '2026.12.1' (Get-OptionValue -Arguments $script:CallArgs[$showIndex] -Name '--gallery-image-version') 'de exacte versie, niet latest'
        Assert-Equal 'rise-win11-exam' (Get-OptionValue -Arguments $script:CallArgs[$showIndex] -Name '--gallery-image-definition') 'de imagedefinitie uit de configuratie'
        # Wat de teststap kreeg.
        $hook = $script:HookContext
        Assert-True ($null -ne $hook) 'de teststap draaide'
        Assert-Equal '2026.12.1' $hook.ImageVersion 'de versie die getest wordt'
        Assert-Equal 1 @($hook.Versions).Count 'een gallery'
        Assert-True ($hook.Versions[0].Ok -eq $true -and $hook.Versions[0].Gallery -eq 'rise_exam_primary' -and $hook.Versions[0].Version -eq '2026.12.1') 'de lezing als geslaagde versie van de gallery'
        Assert-Equal $runGroup $hook.RunResourceGroup 'in de groep van de run'
        Assert-True ($hook.Experiments -eq $true) 'de experimenten van de diagnose zijn toegestaan (alleen mode test)'
        Assert-True ($hook.RunTags.'rise-run' -eq '1234567890') 'met de tags van de run'
        Assert-True ($script:HookRemaining -gt 120 -and $script:HookRemaining -le ($script:TestStepTimeoutMinutes - $script:BuildStepReserveMinutes)) "de teststap heeft zijn eigen tijdslimiet ($([int] $script:HookRemaining) minuten over)"
        # De samenvatting.
        $summary = $run.Summary
        Assert-True ($summary -match '## Test van bestaande versie 2026\.12\.1') 'de koptekst noemt Test van bestaande versie'
        Assert-True ($summary -match '\| Resultaat \| gelukt \|') 'gelukt'
        Assert-True ($summary -match 'geen bouw-VM, geen nieuwe versie en geen wijziging in de galleries') 'de modus staat erin'
        Assert-True ($summary -match '### Versie in de galleries \(alleen gelezen\)') 'de sectie met de gelezen versie'
        Assert-True ($summary -match 'Gallery rise_exam_primary \(groep rg-rise-gallery-primary\), versie 2026\.12\.1: provisioningState Succeeded, replica in westeurope: Completed; klaar voor de test') 'met de staat van de replica'
        Assert-True ($summary -match '### Tests na de build') 'de sectie Tests na de build'
        Assert-True ($summary -match '### Diagnose eerste start') 'de sectie Diagnose eerste start'
        Assert-True ($summary.IndexOf('### Tests na de build') -lt $summary.IndexOf('### Diagnose eerste start')) 'de diagnose staat na de tests'
        Assert-True ($summary -match 'VM''s aangemaakt door deze run: 1 \(build-VM: 0, test-VM''s: 1\)') 'geen bouw-VM in de telling'
        Assert-True ($summary -match 'RISE-BUDGET vms=1 eur=\d+\.\d\d') 'de telling voor het gedeelde budget'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'
        Assert-True ($summary -notmatch '2026\.12\.2') 'er is geen nieuwe versie bepaald'
    }

    Invoke-ImageTest -Name 'Mode test: wat niet klaar is of ontbreekt wordt geweigerd voordat er een groep of VM is gemaakt, met de reden in de samenvatting' -Action {
        $cases = @(
            @{ Name = 'r1'; Option = @{ VersionExists = $false }; Pattern = 'bestaat niet in gallery rise_exam_primary \(groep rg-rise-gallery-primary\)' },
            @{ Name = 'r2'; Option = @{ Provisioning = 'Creating' }; Pattern = "provisioningState 'Creating' en moet Succeeded zijn" },
            @{ Name = 'r3'; Option = @{ Regions = @{ 'West Europe' = 'Replicating' } }; Pattern = 'geen afgeronde replica in regio westeurope \(staat: Replicating\)' },
            @{ Name = 'r4'; Option = @{ Regions = @{ 'Sweden Central' = 'Completed' } }; Pattern = 'geen afgeronde replica in regio westeurope \(staat: niet gemeld\)' },
            @{ Name = 'r5'; Option = @{ NoReplicationStatus = $true }; Pattern = 'geen afgeronde replica in regio westeurope \(staat: niet gemeld\)' },
            @{ Name = 'r6'; Option = @{ ShowFails = $true }; Pattern = 'niet te lezen' },
            @{ Name = 'r7'; Option = @{ GalleryTags = @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'image-network' } }; Pattern = 'niet zoals de eenmalige installatie hem maakt' },
            @{ Name = 'r8'; Option = @{ GalleryTags = @{ workload = 'rise' } }; Pattern = 'rise-owner=rise ontbreekt' }
        )
        foreach ($case in $cases) {
            $run = Invoke-ModeRun -Name $case.Name -Option $case.Option
            Assert-True ($run.Error -match 'kan niet getest worden; er is niets gemaakt') "$($case.Name): de run weigert (fout: '$($run.Error)')"
            Assert-True ($run.Error -match $case.Pattern) "$($case.Name): de reden past op '$($case.Pattern)' (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'group create', 'vm create', 'deployment group create' }).Count "$($case.Name): er is niets gemaakt"
            Assert-True ($null -eq $script:HookContext) "$($case.Name): de teststap is niet gestart"
            Assert-True ($run.Summary -match '\| Resultaat \| mislukt \|') "$($case.Name): de samenvatting zegt mislukt"
            Assert-True ($run.Summary -match 'NIET klaar voor de test') "$($case.Name): en dat de versie niet klaar is"
            Assert-True ($run.Summary -match 'RISE-BUDGET vms=0 eur=0\.00') "$($case.Name): er zijn geen VM's en geen kosten"
            Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output + $run.Error))) "$($case.Name): geen ID's"
        }
    }

    Invoke-ImageTest -Name 'Mode test: een groep van de run die al bestaat wordt niet overgenomen, en een groep die niet gemaakt kan worden stopt de run zonder VM' -Action {
        $exists = Invoke-ModeRun -Name 'g1' -Option @{ RunGroupExists = $true }
        Assert-True ($exists.Error -match 'bestaat al\. De pipeline maakt de groep van een run alleen als hij nog niet bestaat') 'een bestaande groep wordt geweigerd'
        Assert-True ($null -eq $script:HookContext) 'de teststap is niet gestart'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'group create' }).Count 'er is niets gemaakt'
        $denied = Invoke-ModeRun -Name 'g2' -Option @{ GroupCreateFails = $true }
        Assert-True ($denied.Error -ne '') 'een groep die niet te maken is, stopt de run'
        Assert-True ($null -eq $script:HookContext) 'de teststap is niet gestart'
        Assert-True ($denied.Summary -match '\| Resultaat \| mislukt \|') 'de samenvatting staat er ook dan'
    }

    Invoke-ImageTest -Name 'Mode test: een mislukte teststap laat de run mislukken met de samenvatting, de diagnose en de kosten van de VM; daarna ruimt de opruimstap de VM en de groep op' -Action {
        $hook = @{ Passed = $false; FailureReason = 'Test-VM 1 (gallery rise_exam_primary): AppLocker handhaaft niet: de kanarie werd in 12 minuten (29 pogingen, van 57 s tot 777 s na het opstarten van Windows) nooit geblokkeerd. AppLocker staat in elke configuratie op Enabled.'; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT', '  - Fout in stap eerste-start: De eerste start was na 10 minuten niet klaar.'); DiagnoseLines = @('#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)', '', 'Alles is ruw en afgekapt.'); Vms = 1 }
        $run = Invoke-ModeRun -Name 'f1' -Option @{ Hook = $hook }
        Assert-True ($run.Error -match 'De tests van versie 2026\.12\.1 zijn niet geslaagd') "de run mislukt (fout: '$($run.Error)')"
        Assert-True ($run.Error.Contains('Reden: Test-VM 1 (gallery rise_exam_primary): AppLocker handhaaft niet: de kanarie werd in 12 minuten')) "de reden van de teststap staat in de fout (fout: '$($run.Error)')"
        $topTable = ($run.Summary -split "`n" | Select-Object -First 16) -join "`n"
        Assert-True ($topTable -match '\| Resultaat \| mislukt \|' -and $topTable -match '\| Fout \| De tests van versie 2026\.12\.1 zijn niet geslaagd\. Reden: Test-VM 1 \(gallery rise_exam_primary\): AppLocker handhaaft niet:') 'de reden staat bovenaan de samenvatting, in de rij Fout van de tabel'
        Assert-True ($run.Summary -match '\| Resultaat \| mislukt \|') 'de samenvatting zegt mislukt'
        Assert-True ($run.Summary -match 'Fout in stap eerste-start') 'met de regels van de teststap'
        Assert-True ($run.Summary -match '### Diagnose eerste start\s+#### Test-VM 1') 'en de diagnose'
        Assert-True ($run.Summary -match 'VM''s aangemaakt door deze run: 1 \(build-VM: 0, test-VM''s: 1\)') 'de VM telt mee'
        Assert-True ($run.Summary -match 'RISE-BUDGET vms=1 eur=0\.\d\d') 'en de kosten'
        Assert-True ($script:Fake.Groups[$runGroup] -eq $true -and $script:Fake.Vms.Count -eq 1) 'de VM en de groep staan er nog: de opruimstap van de workflow ruimt ze op'

        # De opruimstap (Invoke-ImageCleanup.ps1 -Mode Run) is voor mode test dezelfde als voor de build: eerst de VM, dan de groep van de run.
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-cleanup.md'
        $script:Now = $baseTime
        $cleanup = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -ActivityDelaySeconds 0 -Sleep { param($s) $script:Now = $script:Now.AddSeconds($s) } -Clock { $script:Now = $script:Now.AddSeconds(5); $script:Now } }
        Assert-Equal '' $cleanup.Error "het opruimen slaagt (fout: '$($cleanup.Error)')"
        $vmDelete = $script:Calls.IndexOf('vm delete')
        $groupDelete = $script:Calls.IndexOf('group delete')
        Assert-True ($vmDelete -ge 0 -and $groupDelete -gt $vmDelete) 'eerst de test-VM, dan de groep'
        Assert-Equal $runGroup (Get-OptionValue -Arguments $script:CallArgs[$groupDelete] -Name '--name') 'alleen de groep van deze run'
        Assert-True ($script:Fake.Vms.Count -eq 0 -and $script:Fake.Groups[$runGroup] -eq $false) 'de VM en de groep zijn weg'
        Assert-True ($script:Fake.Groups[$galleryGroup] -eq $true) 'de groep van de gallery is ongemoeid'
        Assert-Equal 0 @($script:CallArgs | Where-Object { (Get-OptionValue -Arguments $_ -Name '--resource-group') -eq $galleryGroup -and ($_ -contains 'delete') }).Count 'er is niets uit de gallery verwijderd'
        $cleanupSummary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        Assert-True ($cleanupSummary -match 'Opruimen van de VM''s en de resource group van de run: geslaagd') 'de samenvatting van het opruimen zegt geslaagd'
        Assert-True ($cleanupSummary -match 'expliciet verwijderd: 1 \(vm-risetest-1\)') 'de test-VM is expliciet verwijderd'
    }

    Invoke-ImageTest -Name 'Samenvatting: de sectie Diagnose eerste start staat bij mode build alleen als er regels zijn, na Tests na de build' -Action {
        $facts = [ordered]@{
            Config = 'rise-test.json'; ImageVersion = '2026.12.2'; Location = 'westeurope'; BuildMethod = 'vm'; NetworkMode = 'eigen'; BuildVmSize = 'Standard_D4ds_v5'; BuildStarted = $true
            RunState = 'Succeeded'; RunSubState = ''; DurationMinutes = 60.0; BuildNetworkMinutes = 60.0; BuildSteps = @(); BuildNotes = @(); StepResults = @(); SourceExactVersion = '26200.1'
            Versions = @(); Staging = $null; Activity = $null; Locks = @(); Validations = @(); TestVms = @(); TestLines = @('- Test-VM 1: MISLUKT'); Warnings = @(); Error = ''
        }
        $without = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($without -notmatch 'Diagnose eerste start') 'zonder regels geen sectie'
        $facts['DiagnoseLines'] = @('- Test-VM 1 (gallery g, regio r): de eerste start slaagde; geen diagnose nodig.')
        $with = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($with -match '### Tests na de build[\s\S]*### Diagnose eerste start\s+- Test-VM 1 \(gallery g, regio r\): de eerste start slaagde; geen diagnose nodig\.') 'met een regel: de sectie na de tests'
        Assert-True ($with.IndexOf('### Diagnose eerste start') -lt $with.IndexOf('### Telling voor het gedeelde budget')) 'en voor de telling'
        $mode = New-TestModeSummaryLine -Facts ([ordered]@{ Config = 'c.json'; Version = '2026.12.1'; Readings = @(); TestVms = @(); TestLines = @(); DiagnoseLines = @(); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = 'iets' })
        $modeText = $mode -join "`n"
        Assert-True ($modeText -match '\| Resultaat \| mislukt \|' -and $modeText -notmatch '### Tests na de build' -and $modeText -notmatch '### Diagnose eerste start') 'mode test: zonder regels geen secties'
        Assert-True ($modeText -match 'De versie is niet gelezen: de run stopte voor het lezen') 'en met de uitleg dat de versie niet is gelezen'
    }

    Invoke-ImageTest -Name 'Samenvatting: een auditversie heeft vlak onder Resultaat de regel AUDITVERSIE (bouw en test), en de sectie Welke laag deed wat staat na Geblokkeerd in de eindstand en voor de diagnose' -Action {
        $facts = [ordered]@{
            Config = 'rise-smoke.json'; ImageVersion = '2026.12.4'; Location = 'westeurope'; BuildMethod = 'vm'; NetworkMode = 'eigen'; BuildVmSize = 'Standard_D4ds_v5'; BuildStarted = $true
            RunState = 'Succeeded'; RunSubState = ''; DurationMinutes = 60.0; BuildNetworkMinutes = 60.0; BuildSteps = @(); BuildNotes = @(); StepResults = @(); SourceExactVersion = '26200.1'
            Versions = @(); Staging = $null; Activity = $null; Locks = @(); Validations = @(); TestVms = @(); TestLines = @('- Test-VM 1: GESLAAGD', '- Uitkomst van de tests na de build: geslaagd (auditversie)')
            EndStateLines = @('- eindstand'); LayersLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- laag'); LadderLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder'); DiagnoseLines = @('- diagnose'); Warnings = @(); Error = ''
        }
        $banner = 'AUDITVERSIE: applicatiecontrole staat in audit; deze versie is nooit bruikbaar voor een examen'
        Assert-True (((New-BuildSummaryLine -Facts $facts) -join "`n") -cnotmatch 'AUDITVERSIE') 'een bouw zonder audit: de regel staat er niet'
        $facts['AuditVersion'] = $true
        $build = @(New-BuildSummaryLine -Facts $facts)
        $resultIndex = [array]::IndexOf($build, '| Resultaat | gelukt |')
        Assert-True ($resultIndex -ge 0) 'de rij Resultaat'
        Assert-Equal "| Auditversie | **$banner** |" $build[$resultIndex + 1] 'bouw: de regel AUDITVERSIE staat direct onder Resultaat'
        $buildText = $build -join "`n"
        Assert-True ($buildText.IndexOf('### Geblokkeerd in de eindstand') -lt $buildText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -and $buildText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $buildText.IndexOf('### Diagnose eerste start') -and $buildText.IndexOf('### Diagnose eerste start') -lt $buildText.IndexOf('### Telling voor het gedeelde budget')) 'bouw: de sectie Welke laag deed wat na de eindstand en voor de diagnose'
        Assert-True ($buildText -match '### Welke laag deed wat \(applicatiecontrole, alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)') 'bouw: de regels van de teststap staan in de sectie'
        Assert-True ($buildText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $buildText.IndexOf('### Herstelladder van de kanarie') -and $buildText.IndexOf('### Herstelladder van de kanarie') -lt $buildText.IndexOf('### Diagnose eerste start') -and $buildText -match '### Herstelladder van de kanarie\s+#### Test-VM 1 \(gallery g, regio r\)\s+- ladder') 'bouw: de sectie Herstelladder van de kanarie staat na Welke laag deed wat en voor de diagnose'
        $facts['LadderLines'] = @()
        Assert-True (((New-BuildSummaryLine -Facts $facts) -join "`n") -notmatch 'Herstelladder') 'bouw zonder regels van de ladder (de gewone, goede run): geen sectie'
        $facts['LadderLines'] = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder')
        # De sectie Platformonderdelen onder de toegestane lijst (alleen in de auditronde): na de herstelladder en voor de diagnose; zonder regels geen sectie.
        Assert-True (((New-BuildSummaryLine -Facts $facts) -join "`n") -notmatch 'Platformonderdelen onder de toegestane lijst') 'bouw zonder regels van de platformonderdelen: geen sectie'
        $facts['PlatformLines'] = @('#### Test-VM 1 (gallery g, regio r)', '', '- platform')
        $buildPlatform = (@(New-BuildSummaryLine -Facts $facts)) -join "`n"
        Assert-True ($buildPlatform.IndexOf('### Herstelladder van de kanarie') -lt $buildPlatform.IndexOf('### Platformonderdelen onder de toegestane lijst (alleen lezen)') -and $buildPlatform.IndexOf('### Platformonderdelen onder de toegestane lijst (alleen lezen)') -lt $buildPlatform.IndexOf('### Diagnose eerste start') -and $buildPlatform -match '### Platformonderdelen onder de toegestane lijst \(alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)\s+- platform') 'bouw: de sectie Platformonderdelen staat na de herstelladder en voor de diagnose'
        $facts['PlatformLines'] = @()
        Assert-True ($buildText -notmatch 'Waarschuwing') 'het woord Waarschuwing is voor echte waarschuwingen'

        $mode = [ordered]@{ Config = 'rise-smoke-test.json'; Version = '2026.12.4'; Readings = @(); TestVms = @(); TestLines = @('- t'); EndStateLines = @('- eindstand'); LayersLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- laag'); LadderLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = ''; AuditVersion = $true }
        $test = @(New-TestModeSummaryLine -Facts $mode)
        $testResult = [array]::IndexOf($test, '| Resultaat | gelukt |')
        Assert-True ($test[$testResult + 1].StartsWith("| Auditversie | **$banner** (in mode test volgt dit uit appControl.mode van de configuratie van deze run;")) 'test: de regel AUDITVERSIE staat direct onder Resultaat, met de aantekening dat de modus uit de configuratie komt'
        $testText = $test -join "`n"
        Assert-True ($testText.IndexOf('### Geblokkeerd in de eindstand') -lt $testText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -and $testText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $testText.IndexOf('### Diagnose eerste start')) 'test: de sectie Welke laag deed wat na de eindstand en voor de diagnose'
        Assert-True ($testText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $testText.IndexOf('### Herstelladder van de kanarie') -and $testText.IndexOf('### Herstelladder van de kanarie') -lt $testText.IndexOf('### Diagnose eerste start') -and $testText -match '### Herstelladder van de kanarie\s+#### Test-VM 1 \(gallery g, regio r\)\s+- ladder') 'test: de sectie Herstelladder van de kanarie staat na Welke laag deed wat en voor de diagnose'
        $mode['LadderLines'] = @()
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'Herstelladder') 'test zonder regels van de ladder: geen sectie'
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'Platformonderdelen onder de toegestane lijst') 'test zonder regels van de platformonderdelen: geen sectie'
        $mode['LadderLines'] = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder')
        $mode['PlatformLines'] = @('#### Test-VM 1 (gallery g, regio r)', '', '- platform')
        $testPlatform = (@(New-TestModeSummaryLine -Facts $mode)) -join "`n"
        Assert-True ($testPlatform.IndexOf('### Herstelladder van de kanarie') -lt $testPlatform.IndexOf('### Platformonderdelen onder de toegestane lijst (alleen lezen)') -and $testPlatform.IndexOf('### Platformonderdelen onder de toegestane lijst (alleen lezen)') -lt $testPlatform.IndexOf('### Diagnose eerste start') -and $testPlatform -match '### Platformonderdelen onder de toegestane lijst \(alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)\s+- platform') 'test: de sectie Platformonderdelen staat na de herstelladder en voor de diagnose'
        $mode['PlatformLines'] = @()
        $mode['LadderLines'] = @()
        $mode['AuditVersion'] = $false
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -cnotmatch 'AUDITVERSIE') 'test zonder audit: de regel staat er niet'
        Assert-True (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'audit' } })) 'een configuratie met mode audit is een auditversie'
        Assert-True (-not (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'enforced' } }))) 'mode enforced is dat niet'
        Assert-True (Test-AuditVersion -Config ([pscustomobject]@{})) 'zonder appControl geldt audit (de standaard)'
        Assert-True (-not (Test-AuditVersion -Config ([pscustomobject]@{ appControl = [pscustomobject]@{ mode = 'misschien' } }))) 'een ongeldige modus gooit niet en is geen auditversie'
    }

    Invoke-ImageTest -Name 'Samenvatting: de rijen VM aanmaken en Opstartpatroon staan onder Resultaat en Auditversie, en de sectie Opstart en AppLocker staat na Welke laag deed wat en voor de herstelladder (bouw en test); zonder regels geen rijen en geen sectie' -Action {
        $rows = @([pscustomobject]@{ Name = 'VM aanmaken'; Text = 'VM 1 (gallery g) 2.1 min: traag t.o.v. 1.2 min' }, [pscustomobject]@{ Name = 'Opstartpatroon'; Text = 'VM 1 (gallery g): vm-maken 2.1 min (traag t.o.v. 1.2 min); eerste 8001 +6 s na start eerste-start-taak; 8001 tijdens apply-profile: 0' })
        $startLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- opstart')
        $facts = [ordered]@{
            Config = 'rise-smoke.json'; ImageVersion = '2026.12.4'; Location = 'westeurope'; BuildMethod = 'vm'; NetworkMode = 'eigen'; BuildVmSize = 'Standard_D4ds_v5'; BuildStarted = $true
            RunState = 'Succeeded'; RunSubState = ''; DurationMinutes = 60.0; BuildNetworkMinutes = 60.0; BuildSteps = @(); BuildNotes = @(); StepResults = @(); SourceExactVersion = '26200.1'
            Versions = @(); Staging = $null; Activity = $null; Locks = @(); Validations = @(); TestVms = @(); TestLines = @('- Test-VM 1: GESLAAGD')
            LayersLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- laag'); LadderLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder'); DiagnoseLines = @('- diagnose'); Warnings = @(); Error = ''; AuditVersion = $true
            PatternRows = $rows; StartLines = $startLines
        }
        $build = @(New-BuildSummaryLine -Facts $facts)
        $resultIndex = [array]::IndexOf($build, '| Resultaat | gelukt |')
        Assert-True ($build[$resultIndex + 1].StartsWith('| Auditversie | ') -and $build[$resultIndex + 2] -eq "| VM aanmaken | $($rows[0].Text) |" -and $build[$resultIndex + 3] -eq "| Opstartpatroon | $($rows[1].Text) |") 'bouw: de regel AUDITVERSIE blijft direct onder Resultaat, daaronder de twee rijen van het patroon'
        $buildText = $build -join "`n"
        Assert-True ($buildText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $buildText.IndexOf('### Opstart en AppLocker (evidentie, alleen lezen)') -and $buildText.IndexOf('### Opstart en AppLocker (evidentie, alleen lezen)') -lt $buildText.IndexOf('### Herstelladder van de kanarie') -and $buildText -match '### Opstart en AppLocker \(evidentie, alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)\s+- opstart') 'bouw: de sectie Opstart en AppLocker staat na Welke laag deed wat en voor de herstelladder'
        $facts['PatternRows'] = @()
        $facts['StartLines'] = @()
        $plain = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($plain -notmatch 'VM aanmaken|Opstartpatroon|Opstart en AppLocker') 'bouw zonder rijen en regels (geen test-VM of geen auditronde): geen rijen en geen sectie'

        $mode = [ordered]@{ Config = 'rise-smoke-test.json'; Version = '2026.12.4'; Readings = @(); TestVms = @(); TestLines = @('- t'); LayersLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- laag'); LadderLines = @('#### Test-VM 1 (gallery g, regio r)', '', '- ladder'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = ''; AuditVersion = $true; PatternRows = $rows; StartLines = $startLines }
        $test = @(New-TestModeSummaryLine -Facts $mode)
        $testResult = [array]::IndexOf($test, '| Resultaat | gelukt |')
        Assert-True ($test[$testResult + 1].StartsWith('| Auditversie | ') -and $test[$testResult + 2] -eq "| VM aanmaken | $($rows[0].Text) |" -and $test[$testResult + 3] -eq "| Opstartpatroon | $($rows[1].Text) |") 'test: de regel AUDITVERSIE blijft direct onder Resultaat, daaronder de twee rijen van het patroon'
        $testText = $test -join "`n"
        Assert-True ($testText.IndexOf('### Welke laag deed wat (applicatiecontrole, alleen lezen)') -lt $testText.IndexOf('### Opstart en AppLocker (evidentie, alleen lezen)') -and $testText.IndexOf('### Opstart en AppLocker (evidentie, alleen lezen)') -lt $testText.IndexOf('### Herstelladder van de kanarie') -and $testText -match '### Opstart en AppLocker \(evidentie, alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)\s+- opstart') 'test: de sectie Opstart en AppLocker staat na Welke laag deed wat en voor de herstelladder'
        $mode['PatternRows'] = @()
        $mode['StartLines'] = @()
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'VM aanmaken|Opstartpatroon|Opstart en AppLocker') 'test zonder rijen en regels: geen rijen en geen sectie'
        $mode.Remove('PatternRows')
        $mode.Remove('StartLines')
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'Opstartpatroon') 'facts zonder de velden (een oudere haak): niets gaat stuk'
    }

    Invoke-ImageTest -Name 'Samenvatting: de sectie Veiligheidsnet (alleen test-VM) staat bij mode build en mode test alleen als de teststap regels geeft, na de diagnose en voor de telling' -Action {
        $net = @('#### Test-VM 1 (gallery g, regio r)', '', '- de pipeline heeft na 12 minuten de standaard voor uitgaand verkeer op Allow gezet om te kunnen lezen; de VM is daarna NIET representatief; dit bewijst het image niet')
        $facts = [ordered]@{
            Config = 'rise-test.json'; ImageVersion = '2026.12.2'; Location = 'westeurope'; BuildMethod = 'vm'; NetworkMode = 'eigen'; BuildVmSize = 'Standard_D4ds_v5'; BuildStarted = $true
            RunState = 'Succeeded'; RunSubState = ''; DurationMinutes = 60.0; BuildNetworkMinutes = 60.0; BuildSteps = @(); BuildNotes = @(); StepResults = @(); SourceExactVersion = '26200.1'
            Versions = @(); Staging = $null; Activity = $null; Locks = @(); Validations = @(); TestVms = @(); TestLines = @('- Test-VM 1: MISLUKT'); DiagnoseLines = @('- diagnose'); Warnings = @(); Error = ''
        }
        $without = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($without -notmatch 'Veiligheidsnet') 'mode build zonder regels: geen sectie'
        $facts['SafetyNetLines'] = $net
        $with = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($with -match '### Veiligheidsnet \(alleen test-VM\)\s+#### Test-VM 1 \(gallery g, regio r\)') 'mode build met regels: de sectie'
        Assert-True ($with.IndexOf('### Diagnose eerste start') -lt $with.IndexOf('### Veiligheidsnet (alleen test-VM)') -and $with.IndexOf('### Veiligheidsnet (alleen test-VM)') -lt $with.IndexOf('### Telling voor het gedeelde budget')) 'na de diagnose en voor de telling'
        $mode = [ordered]@{ Config = 'c.json'; Version = '2026.12.1'; Readings = @(); TestVms = @(); TestLines = @('- t'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = '' }
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'Veiligheidsnet') 'mode test zonder regels en zonder instelling: niets'
        $mode['SafetyNetMinutes'] = 12
        $mode['SafetyNetLines'] = $net
        $modeText = (New-TestModeSummaryLine -Facts $mode) -join "`n"
        Assert-True ($modeText -match '\| Veiligheidsnet \| aan in deze configuratie \(postBuild\.safetyNetMinutes = 12\)') 'mode test: de tabel noemt de instelling'
        Assert-True ($modeText -match '### Veiligheidsnet \(alleen test-VM\)\s+#### Test-VM 1') 'en de sectie met de regels'
        Assert-True ($modeText.Contains('de pipeline heeft na 12 minuten de standaard voor uitgaand verkeer op Allow gezet om te kunnen lezen; de VM is daarna NIET representatief; dit bewijst het image niet')) 'met de vaste tekst'
        Assert-True ($modeText.IndexOf('### Diagnose eerste start') -lt $modeText.IndexOf('### Veiligheidsnet (alleen test-VM)') -and $modeText.IndexOf('### Veiligheidsnet (alleen test-VM)') -lt $modeText.IndexOf('### Telling voor het gedeelde budget')) 'mode test: na de diagnose en voor de telling'

        # Een hele run van mode test: de regels van de teststap komen in de samenvatting en de instelling van de configuratie in de tabel.
        $hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @('- diagnose'); SafetyNetLines = $net; Vms = 1 }
        $run = Invoke-ModeRun -Name 'n1' -Option @{ Hook = $hook }
        Assert-True ($run.Summary -match '\| Veiligheidsnet \| aan in deze configuratie \(postBuild\.safetyNetMinutes = 12\)') 'rise-smoke-test.json zet het net aan (12 minuten)'
        Assert-True ($run.Summary -match '### Veiligheidsnet \(alleen test-VM\)') 'de sectie staat in de samenvatting van de run'
        Assert-True ($run.Output -match 'Veiligheidsnet \(alleen test-VM\): aan \(postBuild\.safetyNetMinutes = 12\)') 'het log van de controle noemt het net'
        Assert-True ($run.Output -match 'tot 22 minuten na het plaatsen van het net') 'en hoe lang de pipeline een onbereikbare VM verdraagt (N plus 10)'
    }

    Invoke-ImageTest -Name 'Samenvatting: de sectie Opstartbewijs zonder agent staat bij mode build en mode test alleen als de teststap regels geeft, na de diagnose en voor het veiligheidsnet' -Action {
        $boot = @('#### Test-VM 1 (gallery g, regio r)', '', '**Lezing 1** (2026-12-26T10:00:00Z; reden: de VM-agent antwoordt niet)', '', '| Wat | Wat Azure meldt |', '|---|---|', '| VM | inrichting: Provisioning succeeded; power: VM running |')
        $net = @('#### Test-VM 1 (gallery g, regio r)', '', '- net')
        $facts = [ordered]@{
            Config = 'rise-test.json'; ImageVersion = '2026.12.2'; Location = 'westeurope'; BuildMethod = 'vm'; NetworkMode = 'eigen'; BuildVmSize = 'Standard_D4ds_v5'; BuildStarted = $true
            RunState = 'Succeeded'; RunSubState = ''; DurationMinutes = 60.0; BuildNetworkMinutes = 60.0; BuildSteps = @(); BuildNotes = @(); StepResults = @(); SourceExactVersion = '26200.1'
            Versions = @(); Staging = $null; Activity = $null; Locks = @(); Validations = @(); TestVms = @(); TestLines = @('- Test-VM 1: MISLUKT'); DiagnoseLines = @('- diagnose'); Warnings = @(); Error = ''
        }
        Assert-True (((New-BuildSummaryLine -Facts $facts) -join "`n") -notmatch 'Opstartbewijs') 'mode build zonder regels: geen sectie'
        $facts['BootLines'] = $boot
        $facts['SafetyNetLines'] = $net
        $with = (New-BuildSummaryLine -Facts $facts) -join "`n"
        Assert-True ($with -match '### Opstartbewijs zonder agent \(boot diagnostics, alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)\s+\*\*Lezing 1\*\*') 'mode build met regels: de sectie'
        Assert-True ($with.IndexOf('### Diagnose eerste start') -lt $with.IndexOf('### Opstartbewijs zonder agent') -and $with.IndexOf('### Opstartbewijs zonder agent') -lt $with.IndexOf('### Veiligheidsnet (alleen test-VM)') -and $with.IndexOf('### Veiligheidsnet (alleen test-VM)') -lt $with.IndexOf('### Telling voor het gedeelde budget')) 'bouw: na de diagnose, voor het veiligheidsnet en voor de telling'
        $mode = [ordered]@{ Config = 'c.json'; Version = '2026.12.1'; Readings = @(); TestVms = @(); TestLines = @('- t'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = '' }
        Assert-True (((New-TestModeSummaryLine -Facts $mode) -join "`n") -notmatch 'Opstartbewijs') 'mode test zonder regels (ook een oudere haak): niets'
        $mode['BootLines'] = $boot
        $mode['SafetyNetMinutes'] = 12
        $mode['SafetyNetLines'] = $net
        $modeText = (New-TestModeSummaryLine -Facts $mode) -join "`n"
        Assert-True ($modeText -match '### Opstartbewijs zonder agent \(boot diagnostics, alleen lezen\)\s+#### Test-VM 1') 'mode test met regels: de sectie'
        Assert-True ($modeText.IndexOf('### Diagnose eerste start') -lt $modeText.IndexOf('### Opstartbewijs zonder agent') -and $modeText.IndexOf('### Opstartbewijs zonder agent') -lt $modeText.IndexOf('### Veiligheidsnet (alleen test-VM)') -and $modeText.IndexOf('### Veiligheidsnet (alleen test-VM)') -lt $modeText.IndexOf('### Telling voor het gedeelde budget')) 'test: na de diagnose, voor het veiligheidsnet en voor de telling'

        # Een hele run van mode test: de regels van de teststap komen in de samenvatting.
        $run = Invoke-ModeRun -Name 'n1b' -Option @{ Hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @('- diagnose'); BootLines = $boot; Vms = 1 } }
        Assert-True ($run.Summary -match '### Opstartbewijs zonder agent \(boot diagnostics, alleen lezen\)\s+#### Test-VM 1 \(gallery g, regio r\)') 'de sectie staat in de samenvatting van de run'
    }

    Invoke-ImageTest -Name 'Mode test met postBuild.payloadOverlay: de teststap krijgt de bestanden van het manifest en de commit, een gewone configuratie krijgt niets, en de samenvatting noemt de overlay' -Action {
        $overlayConfig = 'image/config/rise-smoke-test-overlay.json'
        $banner = 'experiment: payload uit de repository over het image gezet; dit bewijst de scripts, NIET het image'
        $afterBanner = 'experiment: scripts uit de repository; dit bewijst de scripts, NIET het image; de test telt nooit als geslaagd'
        $plain = Invoke-ModeRun -Name 'o0'
        Assert-Equal '' $plain.Error "een gewone configuratie slaagt (fout: '$($plain.Error)')"
        Assert-True ($null -eq $script:HookContext.PayloadOverlay) 'een gewone configuratie: de teststap krijgt geen bestanden voor de overlay'
        Assert-True ($plain.Summary -notmatch 'Payload-overlay' -and $plain.Summary -notmatch 'Overlay van de payload') 'en de samenvatting noemt de overlay niet'

        $run = Invoke-ModeRun -Name 'o1' -Config $overlayConfig
        Assert-Equal '' $run.Error "met de overlay-configuratie slaagt de run als de teststap slaagt (fout: '$($run.Error)')"
        $given = $script:HookContext.PayloadOverlay
        Assert-True ($null -ne $given) 'de teststap krijgt de bestanden voor de overlay'
        Assert-Equal $sha $given.CommitSha 'van de gecheckte commit'
        Assert-Equal (Get-RepositoryRoot) $given.RepositoryRoot 'uit de gecheckte repository'
        Assert-Equal 1 @($given.Files | Where-Object { $_.target -eq 'C:\RISE\bin\first-boot.ps1' -and $_.class -eq 'runtime' -and $_.sha256 -match '^[0-9a-f]{64}$' }).Count 'met de records van het manifest (first-boot.ps1, runtime, SHA-256)'
        Assert-True ($script:HookContext.Experiments -eq $true) 'in mode test, met de experimenten'
        Assert-Equal 'rise_exam_primary' $script:HookContext.Versions[0].Gallery 'nog steeds alleen een bestaande versie'
        Assert-True ($run.Output -match 'postBuild\.payloadOverlay staat aan: de pipeline zet de payload uit de repository over het image heen op de test-VM, na een geslaagde eerste start voor de rest van de test') 'het log meldt dat de overlay aan staat'
        Assert-True ($run.Output.Contains('de test van de versie telt nooit als geslaagd')) 'en dat de test nooit als geslaagd telt'
        Assert-True ($run.Summary -match '\| Payload-overlay \| aan in deze configuratie \(postBuild\.payloadOverlay\), niet toegepast: de VM bereikte de eerste start niet, of het neerzetten mislukte, of er was te weinig tijd') 'de samenvatting: aan, niet toegepast'
        Assert-True ($run.Summary.Contains($afterBanner)) 'met het kader van de overlay na een geslaagde eerste start'
        Assert-True ($run.Summary -notmatch '### Overlay van de payload') 'zonder regels van de teststap geen sectie'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'sig image-version create', 'sig image-version update', 'sig image-version delete', 'vm create', 'deployment group create' }).Count 'nog steeds niets gebouwd en niets in de galleries gewijzigd'

        # De teststap meldt dat de overlay na een mislukte eerste start draaide (experiment D): de samenvatting zegt toegepast, en de run mislukt omdat de test mislukt is.
        $overlayRan = [pscustomobject]@{ Diagnose = [pscustomobject]@{ Experiments = @([pscustomobject]@{ Id = 'D' }) } }
        $hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @('#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)'); Vms = 1; Results = @($overlayRan) }
        $applied = Invoke-ModeRun -Name 'o2' -Config $overlayConfig -Option @{ Hook = $hook }
        Assert-True ($applied.Error -match 'De tests van versie 2026\.12\.1 zijn niet geslaagd') 'de run mislukt'
        Assert-True ($applied.Summary -match '\| Resultaat \| mislukt \|') 'de samenvatting zegt mislukt'
        Assert-True ($applied.Summary -match '\| Payload-overlay \| aan in deze configuratie \(postBuild\.payloadOverlay\), toegepast na een mislukte eerste start: de eerste start van een test-VM kwam niet klaar, dus de scripts van deze commit zijn over het image gezet voor de diagnose') 'en dat de overlay is toegepast, na een mislukte eerste start'
        Assert-True ($applied.Summary.Contains($banner) -and $applied.Summary -match 'De test van de versie telt dan nooit als geslaagd') 'met het kader van experiment D'

        # De teststap meldt dat de overlay na een GESLAAGDE eerste start de scripts neerzette: de rij zegt dat, de sectie staat na Tests na de build en voor de firewall, en de run mislukt omdat de test nooit slaagt.
        $afterStart = [pscustomobject]@{ Overlay = [pscustomobject]@{ Applied = $true; Outcome = 'applied' } }
        $sectionLines = @('#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)', '', "**$afterBanner.**", '', '- Uitkomst: de scripts zijn neergezet.')
        $hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @(); Vms = 1; Results = @($afterStart); OverlayLines = $sectionLines }
        $after = Invoke-ModeRun -Name 'o3' -Config $overlayConfig -Option @{ Hook = $hook }
        Assert-True ($after.Error -match 'De tests van versie 2026\.12\.1 zijn niet geslaagd') 'de run mislukt, want de test slaagt nooit met de overlay'
        Assert-True ($after.Summary -match '\| Payload-overlay \| aan in deze configuratie \(postBuild\.payloadOverlay\), toegepast na een geslaagde eerste start: de scripts van deze commit zijn voor de herstart, de probe, de aanvalstest en de eindstand over het image gezet') 'de rij: toegepast na een geslaagde eerste start'
        Assert-True ($after.Summary.Contains($afterBanner)) 'met het kader'
        Assert-True ($after.Summary -notmatch 'toegepast na een mislukte eerste start') 'en niet als experiment D'
        $tests = $after.Summary.IndexOf('### Tests na de build')
        $section = $after.Summary.IndexOf('### Overlay van de payload (experiment)')
        $telling = $after.Summary.IndexOf('### Telling voor het gedeelde budget')
        Assert-True ($tests -ge 0 -and $section -gt $tests -and $telling -gt $section) 'de sectie Overlay van de payload staat na Tests na de build en voor de telling'
        Assert-True ($after.Summary -match '(?s)### Overlay van de payload \(experiment\)\s+#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'met de regels van de teststap'
    }

    Invoke-ImageTest -Name 'Configuratie: postBuild.payloadOverlay staat alleen in de eigen configuraties rise-smoke-test-overlay.json (een kopie van rise-smoke-test.json) en rise-smoke-deny-audit-edge-overlay.json, en alleen mode test accepteert die configuratie' -Action {
        $overlayConfig = 'image/config/rise-smoke-test-overlay.json'
        $withOverlay = @(Get-ChildItem -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config') -Filter '*.json' -File | Where-Object {
                $json = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
                $postBuild = Get-OptionalProperty -InputObject $json -Name 'postBuild'
                (Get-OptionalProperty -InputObject $postBuild -Name 'payloadOverlay' -Default $false) -eq $true
            } | ForEach-Object { $_.Name } | Sort-Object)
        Assert-Equal 'rise-smoke-deny-audit-edge-overlay.json,rise-smoke-test-overlay.json' ($withOverlay -join ',') 'alleen de eigen configuraties vragen de overlay, nooit een gewone (de kopie voor de auditronde wordt in Test-BuildPlatformApps.ps1 vergeleken met haar basis)'
        $base = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test.json') -Raw | ConvertFrom-Json
        $copy = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) $overlayConfig) -Raw | ConvertFrom-Json
        foreach ($document in $base, $copy) {
            $document.postBuild.PSObject.Properties.Remove('firstBootTimeoutMinutes')
            $document.postBuild.PSObject.Properties.Remove('payloadOverlay')
        }
        Assert-Equal ($base | ConvertTo-Json -Depth 20) ($copy | ConvertTo-Json -Depth 20) 'verder is het rise-smoke-test.json'
        $settings = Get-PostBuildSettings -Config (Read-ImageConfig -Path $overlayConfig -CheckPacks)
        Assert-True ($settings.PayloadOverlay -and $settings.Enabled -and $settings.FirstBootTimeoutMinutes -eq 5) 'de instellingen: overlay aan, een korte eerste start'
        Assert-Equal 12 $settings.SafetyNetMinutes 'met het veiligheidsnet van 12 minuten, net als rise-smoke-test.json'
        Assert-True (-not (Get-PostBuildSettings -Config (Read-ImageConfig -Path $testConfig -CheckPacks)).PayloadOverlay) 'de gewone rooktest heeft hem niet'

        # De offline controle: mode test laat hem door, een build en een controle weigeren hem voordat er iets gebeurt.
        $ok = Invoke-ModeRun -Name 'p6' -Config $overlayConfig -PreflightOnly
        Assert-Equal '' $ok.Error "mode test laat hem door (fout: '$($ok.Error)')"
        Assert-True ($ok.Output -match 'De controles zonder Azure zijn geslaagd') 'de offline controle slaagt'
        Assert-Equal 0 $script:Calls.Count 'en vraagt niets aan Azure'
        foreach ($mode in 'build', 'check') {
            $context = New-ModeContext -Name "p7$mode" -Mode $mode -Version '' -Config $overlayConfig
            $refused = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode $mode -PreflightOnly }
            Assert-True ($refused.Error -match 'postBuild\.payloadOverlay staat aan, maar dat is alleen voor mode test') "mode $mode weigert de overlay (fout: '$($refused.Error)')"
            Assert-True ($refused.Error -match 'bewijst de scripts, niet het image') "mode ${mode}: met de reden"
        }
    }

    Invoke-ImageTest -Name 'Mode test met postBuild.appControlVariant: alleen in de drie eigen configuraties (rise-smoke-test-variant.json, -lijst en -beide, kopieen van rise-smoke-test.json), mode build en check weigeren die configuraties vóór er iets gebeurt, en de samenvatting noemt de variant en toont de sectie' -Action {
        $variantConfig = 'image/config/rise-smoke-test-variant.json'
        $banner = 'experiment: de verbodsbasis is op de test-VM gehandhaafd met een variant van het beleid uit de repository; dit bewijst dat beleid, NIET het image; de test telt nooit als geslaagd'
        $withVariant = @(Get-ChildItem -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config') -Filter '*.json' -File | Where-Object {
                $json = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
                $null -ne (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $json -Name 'postBuild') -Name 'appControlVariant' -Default $null)
            } | ForEach-Object { $_.Name } | Sort-Object)
        Assert-Equal 'rise-smoke-test-variant-beide.json,rise-smoke-test-variant-lijst.json,rise-smoke-test-variant.json' ($withVariant -join ',') 'alleen de eigen configuraties vragen de variant, nooit een gewone'
        $settings = Get-PostBuildSettings -Config (Read-ImageConfig -Path $variantConfig -CheckPacks)
        Assert-True ($settings.AppControlVariant.Active -and $settings.AppControlVariant.DenyBase -eq 'enforced' -and $settings.AppControlVariant.AllowList -eq 'audit' -and $settings.AppControlVariant.RecoveryMinutes -eq 60) 'de instellingen: de verbodsbasis gehandhaafd, de toegestane lijst audit, 60 minuten'
        Assert-True (-not (Get-PostBuildSettings -Config (Read-ImageConfig -Path $testConfig -CheckPacks)).AppControlVariant.Active) 'de gewone rooktest heeft hem niet'

        $plain = Invoke-ModeRun -Name 'v0'
        Assert-True ($plain.Summary -notmatch 'Gehandhaafde variant') 'een gewone configuratie: geen rij en geen sectie in de samenvatting'

        # De offline controle: mode test laat hem door, een build en een controle weigeren hem voordat er iets gebeurt.
        $ok = Invoke-ModeRun -Name 'v1' -Config $variantConfig -PreflightOnly
        Assert-Equal '' $ok.Error "mode test laat hem door (fout: '$($ok.Error)')"
        Assert-True ($ok.Output -match 'De controles zonder Azure zijn geslaagd' -and $ok.Output.Contains('postBuild.appControlVariant staat aan: de pipeline activeert op de test-VM een gehandhaafde variant van de verbodsbasis (denyBase enforced, allowList audit) met een herstelknop na 60 minuten')) 'de offline controle slaagt en het log meldt de variant'
        Assert-Equal 0 $script:Calls.Count 'en vraagt niets aan Azure'
        foreach ($mode in 'build', 'check') {
            $context = New-ModeContext -Name "v2$mode" -Mode $mode -Version '' -Config $variantConfig
            $refused = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode $mode -PreflightOnly }
            Assert-True ($refused.Error -match 'postBuild\.appControlVariant heeft een beleidsregel op enforced, maar dat is alleen voor mode test') "mode $mode weigert de variant (fout: '$($refused.Error)')"
            Assert-True ($refused.Error -match 'bewijst dat beleid|bewijst het image|niet het image') "mode ${mode}: met de reden"
        }

        # Een hele run: de teststap kreeg Experiments, de samenvatting zegt dat de variant niet is gestart als de teststap niets meldt, en toont rij en sectie als ze draaide.
        $run = Invoke-ModeRun -Name 'v3' -Config $variantConfig
        Assert-Equal '' $run.Error "met de variantconfiguratie slaagt de run als de teststap slaagt (fout: '$($run.Error)')"
        Assert-True ($script:HookContext.Experiments -eq $true) 'in mode test, met de experimenten'
        Assert-True ($run.Summary -match '\| Gehandhaafde variant \| aan in deze configuratie \(postBuild\.appControlVariant\): niet gestart: de VM bereikte de stap niet') 'de rij: aan, niet gestart'
        Assert-True ($run.Summary.Contains($banner)) 'met het kader van de variant'
        Assert-True ($run.Summary -notmatch '### Gehandhaafde variant \(experiment\)') 'zonder regels van de teststap geen sectie'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'sig image-version create', 'sig image-version update', 'sig image-version delete', 'vm create', 'deployment group create' }).Count 'nog steeds niets gebouwd en niets in de galleries gewijzigd'

        $ran = [pscustomobject]@{ Variant = [pscustomobject]@{ Outcome = 'gehandhaafd' } }
        $sectionLines = @('#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)', '', "- $banner.", '- Uitkomst: de verbodsbasis was na de herstart gehandhaafd.')
        $hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @(); Vms = 1; Results = @($ran); VariantLines = $sectionLines }
        $after = Invoke-ModeRun -Name 'v4' -Config $variantConfig -Option @{ Hook = $hook }
        Assert-True ($after.Error -match 'De tests van versie 2026\.12\.1 zijn niet geslaagd') 'de run mislukt, want de test slaagt nooit met de variant'
        Assert-True ($after.Summary -match '\| Gehandhaafde variant \| aan in deze configuratie \(postBuild\.appControlVariant\): op de test-VM is de verbodsbasis vervangen door een gehandhaafde variant met een herstelknop') 'de rij: aan en op de test-VM gedraaid'
        $tests = $after.Summary.IndexOf('### Tests na de build')
        $section = $after.Summary.IndexOf('### Gehandhaafde variant (experiment)')
        $telling = $after.Summary.IndexOf('### Telling voor het gedeelde budget')
        Assert-True ($tests -ge 0 -and $section -gt $tests -and $telling -gt $section) 'de sectie Gehandhaafde variant staat na Tests na de build en voor de telling'
        Assert-True ($after.Summary -match '(?s)### Gehandhaafde variant \(experiment\)\s+#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)') 'met de regels van de teststap'
    }

    Invoke-ImageTest -Name 'Mode test met postBuild.experiment: alleen in de vier eigen configuraties (rise-smoke-deny-appid-prestart.json, -appid-disabled.json, -appid-meting.json en -knop-proef.json), mode build en check weigeren die configuraties vóór er iets gebeurt, en de samenvatting zegt bovenaan dat de test nooit als geslaagd telt en toont de sectie' -Action {
        $prestartConfig = 'image/config/rise-smoke-deny-appid-prestart.json'
        $disabledConfig = 'image/config/rise-smoke-deny-appid-disabled.json'
        $metingConfig = 'image/config/rise-smoke-deny-appid-meting.json'
        $knopConfig = 'image/config/rise-smoke-deny-knop-proef.json'
        $banner = 'EXPERIMENT: foutinjectie appid-prestart; de test telt nooit als geslaagd'
        $plain = Invoke-ModeRun -Name 'e0'
        Assert-Equal '' $plain.Error "een gewone configuratie slaagt (fout: '$($plain.Error)')"
        Assert-True ($plain.Summary -notmatch '\| Experiment \|' -and $plain.Summary -notmatch 'Foutinjectie' -and $plain.Output -notmatch 'postBuild\.experiment') 'een gewone configuratie: geen rij, geen sectie en geen regel in het log'

        # De offline controle: mode test laat beide door en meldt de foutinjectie, een build en een controle weigeren ze voordat er iets gebeurt.
        $ok = Invoke-ModeRun -Name 'e1' -Config $prestartConfig -PreflightOnly
        Assert-Equal '' $ok.Error "mode test laat appid-prestart door (fout: '$($ok.Error)')"
        Assert-True ($ok.Output -match 'De controles zonder Azure zijn geslaagd' -and $ok.Output.Contains("postBuild.experiment staat aan: $banner. De pipeline start op de test-VM direct nadat de VM-agent antwoordt de dienst Application Identity (voor het veiligheidsnet en de Entra-join, dus ruim voor apply-profile). Het beleid verandert niet.")) 'de offline controle slaagt en het log meldt de foutinjectie'
        Assert-Equal 0 $script:Calls.Count 'en vraagt niets aan Azure'
        $okDisabled = Invoke-ModeRun -Name 'e1b' -Config $disabledConfig -PreflightOnly
        Assert-Equal '' $okDisabled.Error "mode test laat appid-disabled door (fout: '$($okDisabled.Error)')"
        Assert-True ($okDisabled.Output.Contains('postBuild.experiment staat aan: EXPERIMENT: foutinjectie appid-disabled; de test telt nooit als geslaagd. De pipeline zet op de test-VM na de geslaagde eerste start en voor de herstart de dienst Application Identity op disabled en stopt hem. Het beleid verandert niet.')) 'ook het log van appid-disabled'
        $okMeting = Invoke-ModeRun -Name 'e1c' -Config $metingConfig -PreflightOnly
        Assert-Equal '' $okMeting.Error "mode test laat appid-meting door (fout: '$($okMeting.Error)')"
        Assert-True ($okMeting.Output.Contains('postBuild.experiment staat aan: EXPERIMENT: foutinjectie appid-meting; de test telt nooit als geslaagd. De pipeline draait als laatste stap op de test-VM') -and $okMeting.Output.Contains('Run-AppIdMeasurement.ps1 van de eigenaar van de payload). Het beleid verandert niet.')) 'ook het log van appid-meting'
        $okKnop = Invoke-ModeRun -Name 'e1d' -Config $knopConfig -PreflightOnly
        Assert-Equal '' $okKnop.Error "mode test laat knop-proef door (fout: '$($okKnop.Error)')"
        Assert-True ($okKnop.Output.Contains('postBuild.experiment staat aan: EXPERIMENT: foutinjectie knop-proef; de test telt nooit als geslaagd. De pipeline plaatst als laatste stap op de test-VM de herstelknop van de gehandhaafde variant') -and $okKnop.Output.Contains('de VM wordt door de knop herstart). Het beleid verandert niet.')) 'ook het log van knop-proef'
        foreach ($config in $prestartConfig, $disabledConfig, $metingConfig, $knopConfig) {
            foreach ($mode in 'build', 'check') {
                $context = New-ModeContext -Name "e2$mode" -Mode $mode -Version '' -Config $config
                $refused = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode $mode -PreflightOnly }
                Assert-True ($refused.Error -match 'postBuild\.experiment staat aan \((appid-(prestart|disabled|meting)|knop-proef)\), maar dat is alleen voor mode test') "mode $mode weigert $config (fout: '$($refused.Error)')"
                Assert-True ($refused.Error -match 'bewijst niets over het image') "mode ${mode}: met de reden"
            }
        }

        # Een hele run: de teststap kreeg Experiments, de samenvatting zegt bovenaan dat de test nooit slaagt, en de rij zegt dat de injectie niet is gestart als de teststap niets meldt.
        $run = Invoke-ModeRun -Name 'e3' -Config $prestartConfig
        Assert-Equal '' $run.Error "met de configuratie slaagt de run als de teststap slaagt (fout: '$($run.Error)')"
        Assert-True ($script:HookContext.Experiments -eq $true) 'in mode test, met de experimenten'
        $resultRow = [array]::IndexOf(@($run.Summary -split "`r?`n"), '| Resultaat | gelukt |')
        $rows = @($run.Summary -split "`r?`n")
        Assert-True ($resultRow -ge 0 -and $rows[$resultRow + 1] -eq "| Experiment | **$banner** (postBuild.experiment in deze configuratie): niet gestart: de VM bereikte de stap niet (zie de fout en de tests). Het beleid is niet veranderd; dit bewijst niets over het image. |") "de rij Experiment staat vlak onder Resultaat, met het kader`n$($rows[$resultRow + 1])"
        Assert-True ($run.Summary -notmatch '### Foutinjectie \(experiment\)') 'zonder regels van de teststap geen sectie'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'sig image-version create', 'sig image-version update', 'sig image-version delete', 'vm create', 'deployment group create' }).Count 'nog steeds niets gebouwd en niets in de galleries gewijzigd'

        $ran = [pscustomobject]@{ Experiment = [pscustomobject]@{ Name = 'appid-prestart'; Ok = $true } }
        $sectionLines = @('#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)', '', "**$banner.**", '', '- Uitkomst van de injectie: uitgevoerd.')
        $hook = @{ Passed = $false; Lines = @('- Test-VM 1 (gallery rise_exam_primary, regio westeurope): MISLUKT'); DiagnoseLines = @(); Vms = 1; Results = @($ran); ExperimentLines = $sectionLines; FailureReason = "Test-VM 1 (gallery rise_exam_primary): postBuild.experiment staat aan (appid-prestart), dus de test telt niet mee: $banner." }
        $after = Invoke-ModeRun -Name 'e4' -Config $prestartConfig -Option @{ Hook = $hook }
        Assert-True ($after.Error -match 'De tests van versie 2026\.12\.1 zijn niet geslaagd' -and $after.Error.Contains("Reden: Test-VM 1 (gallery rise_exam_primary): postBuild.experiment staat aan (appid-prestart), dus de test telt niet mee: $banner.")) 'de run mislukt, want de test slaagt nooit met een foutinjectie, en de reden met het kader staat in de fout (dus bovenaan de samenvatting)'
        $afterRows = @($after.Summary -split "`r?`n")
        $afterResult = [array]::IndexOf($afterRows, '| Resultaat | mislukt |')
        Assert-True ($afterResult -ge 0 -and $afterRows[$afterResult + 1] -eq "| Experiment | **$banner** (postBuild.experiment in deze configuratie): de foutinjectie is op de test-VM gestart; de uitkomst staat in de sectie Foutinjectie (experiment). Het beleid is niet veranderd; dit bewijst niets over het image. |") 'de rij: de foutinjectie is gestart'
        $tests = $after.Summary.IndexOf('### Tests na de build')
        $section = $after.Summary.IndexOf('### Foutinjectie (experiment)')
        $telling = $after.Summary.IndexOf('### Telling voor het gedeelde budget')
        Assert-True ($tests -ge 0 -and $section -gt $tests -and $telling -gt $section) 'de sectie Foutinjectie staat na Tests na de build en voor de telling'
        Assert-True ($after.Summary -match '(?s)### Foutinjectie \(experiment\)\s+#### Test-VM 1 \(gallery rise_exam_primary, regio westeurope\)\s+\*\*EXPERIMENT: foutinjectie appid-prestart; de test telt nooit als geslaagd\.\*\*') 'met de regels van de teststap'

        # Een auditversie: de rij Experiment staat boven de rij Auditversie en de rijen van het patroon (het kader is het eerste dat de lezer ziet).
        $auditRows = @((New-TestModeSummaryLine -Facts ([ordered]@{ Config = 'rise-smoke-deny-appid-prestart.json'; Version = '2026.12.4'; Readings = @(); TestVms = @(); TestLines = @('- t'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = ''; AuditVersion = $true; Experiment = 'appid-disabled'; ExperimentRan = $true; PatternRows = @([pscustomobject]@{ Name = 'VM aanmaken'; Text = 'VM 1 2.1 min' }) })) )
        $auditResult = [array]::IndexOf($auditRows, '| Resultaat | gelukt |')
        Assert-True ($auditRows[$auditResult + 1].StartsWith('| Experiment | **EXPERIMENT: foutinjectie appid-disabled; de test telt nooit als geslaagd** ') -and $auditRows[$auditResult + 2].StartsWith('| Auditversie | ') -and $auditRows[$auditResult + 3].StartsWith('| VM aanmaken | ')) 'de volgorde onder Resultaat: Experiment, Auditversie, VM aanmaken'
        $noFacts = @((New-TestModeSummaryLine -Facts ([ordered]@{ Config = 'c.json'; Version = '2026.12.1'; Readings = @(); TestVms = @(); TestLines = @('- t'); DiagnoseLines = @('- d'); Warnings = @(); Activity = $null; DurationMinutes = 1.0; Error = '' }))) -join "`n"
        Assert-True ($noFacts -notmatch 'Experiment' -and $noFacts -notmatch 'Foutinjectie') 'facts zonder de velden (een oudere haak): niets gaat stuk'
    }

    Invoke-ImageTest -Name 'Context: de stap van mode test heeft een eigen tijdslimiet en de versie en mode zitten in de context' -Action {
        $test = New-ModeContext -Name 'c1'
        Assert-Equal 'test' $test.Mode 'de mode'
        Assert-Equal '2026.12.1' $test.Version 'de versie'
        Assert-Equal ($script:TestStepTimeoutMinutes - $script:BuildStepReserveMinutes) ([int] ($test.DeadlineUtc - $test.StartedUtc).TotalMinutes) 'de teststap eindigt zelf 15 minuten voor het einde'
        $build = New-ModeContext -Name 'c2' -Mode build -Version ''
        Assert-Equal ($script:BuildStepTimeoutMinutes - $script:BuildStepReserveMinutes) ([int] ($build.DeadlineUtc - $build.StartedUtc).TotalMinutes) 'de bouwstap houdt zijn eigen tijd'
        Assert-True ($script:TestStepTimeoutMinutes -lt $script:BuildStepTimeoutMinutes) 'een test is korter dan een build'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    $env:GITHUB_STEP_SUMMARY = $previousSummary
    $env:RISE_DISK_CONTROLLERS = $previousDisk
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
