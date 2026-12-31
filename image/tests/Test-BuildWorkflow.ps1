Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageBuild.Lib.ps1')

$repositoryRoot = Get-RepositoryRoot
$workflowPath = Join-Path $repositoryRoot '.github\workflows\image-build.yml'
$ciPath = Join-Path $repositoryRoot '.github\workflows\ci.yml'
$text = Get-Content -LiteralPath $workflowPath -Raw
$lines = @($text -split "`r?`n")

# Een kleine, tekstuele lezer voor de vaste opmaak van dit bestand: inspringing van twee spaties,
# stappen als lijst onder steps en scripts als blokken met |. Het is geen volledige YAML-lezer.
function Get-JobLine {
    param([Parameter(Mandatory)] [string] $Name)

    $start = -1
    for ($index = 0; $index -lt $lines.Count; $index++) {
        if ($lines[$index] -match "^  ${Name}:\s*$") { $start = $index; break }
    }
    Assert-True ($start -ge 0) "job $Name bestaat"
    $result = @()
    for ($index = $start; $index -lt $lines.Count; $index++) {
        if ($index -gt $start -and $lines[$index] -match '^  [A-Za-z0-9_-]+:\s*$') { break }
        if ($index -gt $start -and $lines[$index] -match '^\S') { break }
        $result += $lines[$index]
    }
    return $result
}

function Get-StepBlock {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $JobLine)

    $steps = @()
    $current = $null
    foreach ($line in $JobLine) {
        if ($line -match '^      - ') {
            if ($null -ne $current) { $steps += , @($current) }
            $current = @($line)
        }
        elseif ($null -ne $current) {
            $current += $line
        }
    }
    if ($null -ne $current) { $steps += , @($current) }
    return $steps
}

function Get-RunScript {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $Block)

    $result = @()
    for ($index = 0; $index -lt $Block.Count; $index++) {
        if ($Block[$index] -match '^(\s*)(- )?run:\s*(\|[-+]?|>)?\s*(.*)$') {
            $keyIndent = $Matches[1].Length + $(if ($Matches[2]) { 2 } else { 0 })
            if ($Matches[3]) {
                for ($next = $index + 1; $next -lt $Block.Count; $next++) {
                    $indent = ($Block[$next] -replace '\S.*$', '').Length
                    if ($Block[$next].Trim().Length -gt 0 -and $indent -le $keyIndent) { break }
                    $result += $Block[$next]
                }
            }
            else {
                $result += $Matches[4]
            }
        }
    }
    return $result
}

$offline = Get-JobLine -Name 'offline'
$azure = Get-JobLine -Name 'azure'
$azureSteps = @(Get-StepBlock -JobLine $azure)
$offlineSteps = @(Get-StepBlock -JobLine $offline)
$allRunScripts = @((Get-RunScript -Block $lines))

Invoke-ImageTest -Name 'Workflow: alleen workflow_dispatch met de invoer config, mode en version' -Action {
    $onBlock = @()
    $inside = $false
    foreach ($line in $lines) {
        if ($line -match '^on:\s*$') { $inside = $true; continue }
        if ($inside -and $line -match '^\S') { break }
        if ($inside) { $onBlock += $line }
    }
    $triggers = @($onBlock | Where-Object { $_ -match '^  [A-Za-z_]+:\s*$' } | ForEach-Object { $_.Trim().TrimEnd(':') })
    Assert-Equal 'workflow_dispatch' ($triggers -join ',') 'alleen een handmatige start'
    $block = $onBlock -join "`n"
    Assert-True ($block -match '(?m)^      config:\s*$') 'invoer config'
    Assert-True ($block -match '(?m)^        default: image/config/rise-test\.json\s*$') 'de standaardconfiguratie'
    Assert-True ($block -match '(?m)^      mode:\s*$') 'invoer mode'
    Assert-True ($block -match '(?m)^        type: choice\s*$') 'mode is een keuze'
    Assert-True ($block -match '(?m)^          - build\s*$' -and $block -match '(?m)^          - check\s*$' -and $block -match '(?m)^          - test\s*$' -and $block -match '(?m)^          - cleanup\s*$') 'build, check, test en cleanup'
    Assert-True ($block -match '(?ms)^        default: build\s*\n        options:') 'de standaard blijft build'
    Assert-True ($block -match '(?m)^      cleanup_older_than_hours:\s*$') 'het aantal uren voor de herstelrun is instelbaar'
    # De invoer version hoort bij mode test: een tekst zonder standaardwaarde die op een versie lijkt, nooit een keuze met latest.
    Assert-True ($block -match '(?ms)^      version:\s*\n        description: [^\n]*mode test[^\n]*\n        type: string\s*\n        required: false\s*\n        default: ''''\s*\n') 'invoer version: een tekst, niet verplicht, standaard leeg'
    Assert-True ($block -notmatch '(?m)^\s+- latest\s*$') 'latest is geen optie van een invoer'
}

Invoke-ImageTest -Name 'Workflow: rechten, environment en concurrency van de Azure-job' -Action {
    Assert-True ($text -match '(?ms)^permissions:\s*\r?\n  contents: read\s*\r?\n\r?\n') 'bovenaan alleen contents: read'
    $azureText = $azure -join "`n"
    Assert-True ($azureText -match '(?m)^    environment: azure-proof\s*$') 'environment azure-proof'
    Assert-True ($azureText -match '(?ms)^    permissions:\s*\n      id-token: write\s*\n      contents: read\s*\n') 'id-token: write en contents: read'
    Assert-True ($azureText -match '(?ms)^    concurrency:\s*\n      group: rise-azure\s*\n      cancel-in-progress: false\s*\n') 'concurrency rise-azure zonder annuleren'
    Assert-True ($azureText -match '(?m)^    needs: offline\s*$') 'de Azure-job wacht op de controles zonder Azure'
    Assert-True ($azureText -match '(?m)^    timeout-minutes: \d+\s*$') 'een tijdslimiet voor de job'
    $offlineText = $offline -join "`n"
    Assert-True ($offlineText -notmatch 'id-token') 'de job zonder Azure vraagt geen token'
    Assert-True ($offlineText -notmatch 'environment:') 'de job zonder Azure staat niet in de environment'
    Assert-Equal 1 ([regex]::Matches($text, '(?m)^\s*id-token:\s*write').Count) 'alleen een job vraagt id-token: write'
}

Invoke-ImageTest -Name 'Workflow: elke actie staat vast op 40 tekens met een versieopmerking' -Action {
    $uses = @($lines | Where-Object { $_ -match '^\s*-?\s*uses:' })
    Assert-True ($uses.Count -ge 3) 'checkout en aanmelden komen voor'
    foreach ($line in $uses) {
        Assert-True ($line -match 'uses:\s*\S+@[0-9a-f]{40}\s+#\s*v[0-9]+\.[0-9]+\.[0-9]+\s*$') "vastgezet met versie: $($line.Trim())"
    }
    $ci = Get-Content -LiteralPath $ciPath -Raw
    $checkout = [regex]::Match($ci, 'actions/checkout@([0-9a-f]{40})').Groups[1].Value
    Assert-True ($checkout.Length -eq 40) 'checkout in ci.yml gevonden'
    Assert-True ($text.Contains("actions/checkout@$checkout")) 'dezelfde checkout als ci.yml'
    Assert-True ($text -match 'azure/login@[0-9a-f]{40}') 'azure/login'
}

Invoke-ImageTest -Name 'Workflow: aanmelden met OIDC en de drie geheimen, zonder wachtwoord of certificaat' -Action {
    $login = @($azureSteps | Where-Object { ($_ -join "`n") -match 'azure/login@' })
    Assert-Equal 1 $login.Count 'een aanmeldstap'
    $loginText = $login[0] -join "`n"
    foreach ($pair in @(@('client-id', 'AZURE_CLIENT_ID'), @('tenant-id', 'AZURE_TENANT_ID'), @('subscription-id', 'AZURE_SUBSCRIPTION_ID'))) {
        Assert-True ($loginText -match ('(?m)^\s+' + $pair[0] + ':\s*\$\{\{\s*secrets\.' + $pair[1] + '\s*\}\}\s*$')) "$($pair[0]) komt uit de environment"
    }
    Assert-True ($loginText -notmatch '(?i)client-secret|creds:|certificate|password|secret:') 'geen wachtwoord en geen certificaat'
    Assert-True ($text -notmatch '(?i)az\s+login|az\s+account\s+set') 'geen az login en geen az account set'
    Assert-True ($text -notmatch '(?i)\baz\s+(group|deployment|image|sig|resource|role|provider|bicep|vm|network)\b') 'geen directe az-opdracht in de workflow'
}

Invoke-ImageTest -Name 'Workflow: geheimen staan niet in scripts, er worden geen logs of artifacts geupload en geen invoer in scripts gezet' -Action {
    $secretLines = @($lines | Where-Object { $_ -match 'secrets\.' })
    foreach ($line in $secretLines) {
        $allowed = $line -match '^\s+(client-id|tenant-id|subscription-id):\s*\$\{\{ secrets\.AZURE_(CLIENT|TENANT|SUBSCRIPTION)_ID \}\}\s*$' -or
            $line -match '^      AZURE_SUBSCRIPTION_ID: \$\{\{ secrets\.AZURE_SUBSCRIPTION_ID \}\}\s*$' -or
            $line -match '^          RISE_ID_(CLIENT|TENANT|SUBSCRIPTION): \$\{\{ secrets\.AZURE_(CLIENT|TENANT|SUBSCRIPTION)_ID \}\}\s*$'
        Assert-True $allowed "geheim alleen bij het aanmelden, bij het maskeren of als omgevingsvariabele: $($line.Trim())"
    }
    foreach ($script in $allRunScripts) {
        Assert-True ($script -notmatch '\$\{\{') "geen expressie in een script (injectie): $($script.Trim())"
        Assert-True ($script -notmatch '(?i)echo|Write-Host.*AZURE_|Write-Output.*AZURE_|\$env:AZURE_') "geen geheim of subscription in een script: $($script.Trim())"
        Assert-True ($script -notmatch '\$env:RISE_ID_') "de waarden van de maskers staan niet in een script van de workflow: $($script.Trim())"
    }
    Assert-True ($text -notmatch '(?i)upload-artifact|download-artifact|actions/cache') 'geen artifacts'
    Assert-True ($text -notmatch '(?i)Start-Transcript|Tee-Object|Out-File|Set-Content|Add-Content') 'geen logbestanden vanuit de workflow'
    Assert-True ($text -notmatch '(?i)ACTIONS_STEP_DEBUG|ACTIONS_RUNNER_DEBUG|--debug|-Verbose') 'geen debuguitvoer'
}

Invoke-ImageTest -Name 'Workflow: een stap maskeert de ID''s in het log, voordat azure/login draait' -Action {
    $maskIndex = -1
    $loginIndex = -1
    for ($index = 0; $index -lt $azureSteps.Count; $index++) {
        $stepText = $azureSteps[$index] -join "`n"
        if ($stepText -match 'Add-LogMask\.ps1') { $maskIndex = $index }
        if ($stepText -match 'azure/login@') { $loginIndex = $index }
    }
    Assert-True ($maskIndex -ge 0) 'een maskeerstap'
    Assert-True ($loginIndex -ge 0) 'een aanmeldstap'
    Assert-True ($maskIndex -lt $loginIndex) 'de maskeerstap draait voor de aanmelding'
    $mask = $azureSteps[$maskIndex] -join "`n"
    Assert-True ($mask -notmatch '(?m)^\s+if:') 'de maskeerstap draait in elke modus'
    foreach ($name in 'CLIENT', 'TENANT', 'SUBSCRIPTION') {
        Assert-True ($mask -match "(?m)^\s+RISE_ID_${name}: \`$\{\{ secrets\.AZURE_${name}_ID \}\}\s*$") "het ID $name komt uit het geheim"
    }
    Assert-True ($mask -match 'Add-LogMask\.ps1 -EnvironmentVariable RISE_ID_CLIENT, RISE_ID_TENANT, RISE_ID_SUBSCRIPTION') 'de drie waarden gaan naar het script'
    Assert-True ($mask -notmatch '(?m)^\s+AZURE_[A-Z_]+:') 'de maskeerstap zet geen AZURE_-variabele (de Azure-bibliotheken lezen die)'
    $login = $azureSteps[$loginIndex] -join "`n"
    Assert-True ($login -match '(?m)^\s+mask-client-id: true\s*$') 'de actie maskeert het client-ID ook zelf, uitdrukkelijk aan'
}

Invoke-ImageTest -Name 'Workflow: de tijden van de job, de stappen, het opruimen en het schema passen bij elkaar' -Action {
    $azureText = $azure -join "`n"
    $job = [int] ([regex]::Match($azureText, '(?m)^    timeout-minutes: (\d+)\s*$').Groups[1].Value)
    Assert-Equal $script:JobTimeoutMinutes $job 'de tijd van de job staat ook in de bibliotheek'
    Assert-True ($job -le 360) 'een job op een door GitHub gehoste runner draait hoogstens 360 minuten'
    function Get-StepTimeout {
        param([string] $Pattern)
        $matching = @($azureSteps | Where-Object { ($_ -join "`n") -match $Pattern })
        Assert-Equal 1 $matching.Count "een stap past bij $Pattern"
        $value = [regex]::Match(($matching[0] -join "`n"), '(?m)^        timeout-minutes: (\d+)\s*$').Groups[1].Value
        Assert-True ($value -ne '') "de stap heeft een tijdslimiet: $Pattern"
        return [int] $value
    }
    $buildSteps = @($azureSteps | Where-Object { ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'build' \}\}" -and ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' })
    Assert-Equal 1 $buildSteps.Count 'een buildstap'
    $build = [int] ([regex]::Match(($buildSteps[0] -join "`n"), '(?m)^        timeout-minutes: (\d+)\s*$').Groups[1].Value)
    $cleanup = Get-StepTimeout -Pattern 'Invoke-ImageCleanup\.ps1 -Mode Run '
    $leftovers = Get-StepTimeout -Pattern 'Invoke-ImageCleanup\.ps1 -Mode Leftovers'
    $check = Get-StepTimeout -Pattern "Mode = 'check'"
    $test = Get-StepTimeout -Pattern "Mode = 'test'"
    Assert-Equal $script:BuildStepTimeoutMinutes $build 'de bouwstap'
    Assert-Equal $script:CleanupStepTimeoutMinutes $cleanup 'de opruimstap'
    Assert-Equal $script:TestStepTimeoutMinutes $test 'de teststap van mode test staat ook in de bibliotheek'
    Assert-True ($build + $cleanup -le $job - 5) 'bouwen en opruimen passen in de job, met tijd over voor het uitchecken en aanmelden'
    Assert-True ($test + $cleanup -le $job - 5) 'testen en opruimen passen in de job, met tijd over voor het uitchecken en aanmelden'
    Assert-True ($script:TestStepTimeoutMinutes - $script:BuildStepReserveMinutes -ge $script:MinimumTestVmMinutes) 'in de teststap past minstens een test-VM, ook na de reserve van het einde'
    Assert-True ($leftovers -le $job -and $check -le $job) 'de herstelrun en de controle passen in de job'

    # De bouwstap eindigt zelf voor het einde, en de limiet van de build past erin.
    Assert-Equal ($build - $script:BuildStepReserveMinutes - $script:BuildPreparationMinutes - $script:BuildWaitMarginMinutes) $script:MaxBuildTimeoutMinutes 'het maximum van de build volgt uit de bouwstap'
    Assert-True ($script:DefaultBuildTimeoutMinutes -le $script:MaxBuildTimeoutMinutes) 'de standaardlimiet van de build past'
    $schema = Get-Content -LiteralPath (Join-Path $repositoryRoot 'image\schemas\image-config.schema.json') -Raw | ConvertFrom-Json
    Assert-Equal $script:MaxBuildTimeoutMinutes ([int] $schema.properties.buildVm.properties.buildTimeoutMinutes.maximum) 'het schema laat niet meer toe dan de bouwstap aankan'
    foreach ($file in 'image\config\rise-test.json', 'image\config\rise-smoke.json', 'image\config\rise-smoke-deny.json', 'image\config\rise-smoke-deny-appid-prestart.json', 'image\config\rise-smoke-deny-appid-disabled.json', 'image\config\rise-smoke-deny-appid-meting.json', 'image\config\rise-smoke-deny-knop-proef.json', 'image\config\rise-smoke-enforced.json', 'image\config\rise-smoke-office-audit.json', 'image\config\rise-smoke-enforced-office.json', 'image\config\rise-smoke-enforced-wu.json', 'image\config\rise-smoke-enforced-nvme.json', 'image\config\rise-exam-reference.json', 'image\config\rise-smoke-test.json', 'image\config\rise-smoke-test-overlay.json', 'image\config\rise-smoke-test-variant.json', 'image\config\rise-smoke-test-variant-lijst.json', 'image\config\rise-smoke-test-variant-beide.json', 'image\config\rise-smoke-control.json', 'image\config\rise-test-aib.json', 'image\examples\image.sample.json') {
        $config = Get-Content -LiteralPath (Join-Path $repositoryRoot $file) -Raw | ConvertFrom-Json
        Assert-True ($config.buildVm.buildTimeoutMinutes -le $script:MaxBuildTimeoutMinutes) "de limiet in $file past in de bouwstap"
    }

    # Het opruimen: de wachttijden samen blijven onder de tijd van de opruimstap, en het script gebruikt precies deze getallen.
    $waits = $script:CleanupCancelWaitMinutes + $script:CleanupTemplateWaitMinutes + $script:CleanupGroupWaitMinutes + $script:CleanupVmAllowanceMinutes + $script:CleanupActivityDelayMinutes
    Assert-True ($waits -le $script:CleanupStepTimeoutMinutes) "de wachttijden van het opruimen ($waits minuten) passen in de opruimstap ($($script:CleanupStepTimeoutMinutes) minuten)"
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path (Get-ImageRoot) 'build\Invoke-ImageCleanup.ps1'), [ref] $tokens, [ref] $parseErrors)
    $defaults = @{}
    foreach ($parameter in $ast.ParamBlock.Parameters) {
        $defaults[$parameter.Name.VariablePath.UserPath] = $parameter.DefaultValue
    }
    Assert-Equal "$($script:CleanupTemplateWaitMinutes)" $defaults['WaitMinutes'].Extent.Text 'de standaardwachttijd van het script voor het sjabloon'
    Assert-Equal "$($script:CleanupCancelWaitMinutes)" $defaults['CancelWaitMinutes'].Extent.Text 'de standaardwachttijd van het script voor het annuleren'
}

Invoke-ImageTest -Name 'Workflow: opruimen is de laatste stap en draait altijd, bij build en bij test' -Action {
    $last = $azureSteps[$azureSteps.Count - 1] -join "`n"
    Assert-True ($last -match "if: \$\{\{ always\(\) && steps\.login\.outcome == 'success' && \(inputs\.mode == 'build' \|\| inputs\.mode == 'test'\) \}\}") 'de laatste stap draait altijd na een geslaagde aanmelding, maar alleen bij build en bij test'
    Assert-True ($last -match 'Invoke-ImageCleanup\.ps1 -Mode Run') 'de laatste stap ruimt de run op'
    $build = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'build' \}\}" })
    Assert-Equal 1 $build.Count 'een buildstap'
    Assert-True (($build[0] -join "`n") -notmatch "Mode = 'check'|Mode = 'test'") 'de buildstap draait niet in de modus check of test'
    $check = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'check' \}\}" })
    Assert-Equal 1 $check.Count 'een controlestap'
    $checkText = $check[0] -join "`n"
    Assert-True ($checkText -match "(?m)^\s+Mode = 'check'\s*$") 'de controlestap draait in de modus check'
    Assert-True ($checkText -match "rise-check") 'de controlestap heeft een eigen werkmap'
    Assert-True ($checkText -notmatch 'Invoke-ImageCleanup') 'de controlestap ruimt niets op: er is niets gemaakt'
    $testStep = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'test' \}\}" })
    Assert-Equal 1 $testStep.Count 'een teststap voor een bestaande versie'
    $testText = $testStep[0] -join "`n"
    Assert-True ($testText -match "(?m)^\s+Mode = 'test'\s*$") 'de teststap draait in de modus test'
    Assert-True ($testText -match '(?m)^\s+Version = \$env:INPUT_VERSION\s*$') 'de versie komt uit de omgeving, niet uit een expressie in het script'
    Assert-True ($testText -match 'rise-test') 'de teststap heeft een eigen werkmap'
    Assert-True ($testText -notmatch 'Invoke-ImageCleanup') 'het opruimen is de laatste stap van de job, niet de teststap'
    Assert-Equal 3 @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' }).Count 'alleen de build, de controle en de test roepen Invoke-ImageBuild.ps1 aan'
    $leftover = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageCleanup\.ps1 -Mode Leftovers' })
    Assert-Equal 1 $leftover.Count 'een herstelstap'
    Assert-True (($leftover[0] -join "`n") -match "if: \$\{\{ inputs\.mode == 'cleanup' \}\}") 'de herstelstap alleen bij mode cleanup'
    $cleanupSteps = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageCleanup\.ps1' })
    foreach ($step in $cleanupSteps) {
        Assert-True (($step -join "`n") -notmatch "inputs\.mode == 'check'") 'geen opruimstap bij mode check'
    }
}

Invoke-ImageTest -Name 'Workflow: een geannuleerde run laat de opruimstap afmaken (always() op jobniveau en alleen op de opruimstap), en een stap die de tijd overschrijdt laat hem ook lopen' -Action {
    $azureText = $azure -join "`n"
    # Zonder voorwaarde op de job beeindigt de server de job 5 minuten na een annulering, ook midden in de opruimstap (gemeten: 5 min 2 s; de opruiming van deze pipeline duurt 3,8 tot 4,8 minuten).
    # Met always() op de job loopt de lopende stap bij een annulering wel door (gemeten door de proef-workflow van de engine): de keuze is dat de opruiming altijd compleet is.
    Assert-True ($azureText -match "(?m)^    if: \$\{\{ always\(\) && needs\.offline\.result == 'success' \}\}\s*$") 'de Azure-job heeft always() op jobniveau, met de controles zonder Azure als voorwaarde'
    Assert-True ($azureText -match '(?m)^    needs: offline\s*$') 'en wacht nog steeds op die controles'
    Assert-True (($offline -join "`n") -notmatch 'always\(\)|cancelled\(\)') 'de job zonder Azure stopt bij annuleren: hij heeft geen always()'
    # Alleen de opruimstap heeft always(); de stappen die bouwen of testen hebben geen voorwaarde op een annulering (een !cancelled() stopt de lopende stap niet: gemeten door de proef-workflow).
    $withAlways = @($azureSteps | Where-Object { ($_ -join "`n") -match '(?m)^\s+if: .*(always|cancelled)\(\)' })
    Assert-Equal 1 $withAlways.Count 'precies een stap met always()'
    Assert-True (($withAlways[0] -join "`n") -match 'Invoke-ImageCleanup\.ps1 -Mode Run') 'en dat is de opruimstap'
    Assert-True (($azureSteps[$azureSteps.Count - 1] -join "`n") -eq ($withAlways[0] -join "`n")) 'die als laatste staat'
    Assert-True ((($withAlways[0] -join "`n") -notmatch '!cancelled\(\)') -and (($withAlways[0] -join "`n") -notmatch "if: \`$\{\{ success\(\)")) 'de opruimstap wacht niet op success() of !cancelled()'
    # De stap die de tijd overschrijdt, faalt gewoon (geen annulering): de volgende stap met always() draait dan zonder de grens van 5 minuten.
    foreach ($pattern in "Mode = 'test'", "Mode = 'check'", 'Invoke-ImageCleanup\.ps1 -Mode Leftovers') {
        $step = @($azureSteps | Where-Object { ($_ -join "`n") -match $pattern })
        Assert-Equal 1 $step.Count "een stap voor $pattern"
        Assert-True (($step[0] -join "`n") -match '(?m)^        timeout-minutes: \d+\s*$') "de stap voor $pattern heeft een eigen tijdslimiet (die de job niet laat afbreken)"
    }
}

# De buitenstaander die een run goedkeurt (approve-run.ps1 van de eigenaar) zoekt de run op deze kenmerken: de naam van de workflow, de
# job zonder Azure die geslaagd moet zijn, de branch main, de gebeurtenis workflow_dispatch en precies een wachtende uitrol op de environment
# azure-proof. Mode test mag daar niets aan veranderen: dezelfde poort, dezelfde concurrency-groep en dezelfde namen.
Invoke-ImageTest -Name 'Workflow: mode test houdt de poort, de namen en de concurrency van de build, zodat approve-run.ps1 hem kan goedkeuren' -Action {
    Assert-True ($lines[0] -eq 'name: Image build (Azure)') 'de naam van de workflow is ongewijzigd'
    Assert-True (($offline -join "`n") -match '(?m)^    name: Controles zonder Azure\s*$') 'de job zonder Azure heet ongewijzigd Controles zonder Azure'
    $azureText = $azure -join "`n"
    Assert-True ($azureText -match '(?m)^    environment: azure-proof\s*$') 'dezelfde environment'
    Assert-True ($azureText -match '(?ms)group: rise-azure\s*\n      cancel-in-progress: false') 'dezelfde concurrency-groep, zonder annuleren'
    Assert-Equal 1 ([regex]::Matches($text, '(?m)^\s+environment:').Count) 'een job met een environment: er is een wachtende uitrol'
    Assert-True ($text -notmatch '(?m)^\s+if: .*github\.event_name') 'geen voorwaarde op de gebeurtenis in de workflow'
    foreach ($job in $offline, $azure) {
        Assert-True (($job -join "`n") -match '(?m)^      INPUT_VERSION: \$\{\{ inputs\.version \}\}\s*$') 'de invoer version komt als omgevingsvariabele binnen'
    }
    # De offline controle weigert een version bij elke andere mode dan test, en een ongeldige versie bij mode test, voor de goedkeuring.
    $offlineScript = (@($offlineSteps | ForEach-Object { Get-RunScript -Block $_ }) -join "`n")
    Assert-True ($offlineScript -match '(?m)^\s+-Mode \$mode `\s*$') 'de offline controle geeft de mode door'
    Assert-True ($offlineScript -match '(?m)^\s+-Version \$env:INPUT_VERSION `\s*$') 'de offline controle geeft de versie door'
    Assert-True ($offlineScript -match "\`$mode = if \(\`$env:INPUT_MODE -eq 'test'\) \{ 'test' \} else \{ 'build' \}") 'mode test wordt alleen bij test doorgegeven'
}

Invoke-ImageTest -Name 'Workflow: de scripts die de stappen noemen bestaan en de controles lopen vooraf' -Action {
    foreach ($script in $allRunScripts) {
        foreach ($match in [regex]::Matches($script, '\./(image/[A-Za-z0-9._/-]+\.ps1)')) {
            Assert-True (Test-Path -LiteralPath (Join-Path $repositoryRoot ($match.Groups[1].Value -replace '/', '\'))) "script bestaat: $($match.Groups[1].Value)"
        }
    }
    $offlineText = $offline -join "`n"
    Assert-True ($offlineText -match 'Run-AllTests\.ps1') 'de tests draaien vóór de goedkeuring'
    Assert-True ($offlineText -match '-PreflightOnly') 'configuratie, pakketten, manifest en Bicep worden vooraf gecontroleerd'
    Assert-True ($text -notmatch 'RISE_POSTBUILD_TESTS') 'geen omgevingsvariabele voor de tests na de build: postBuild.enabled in de configuratie beslist'
    Assert-True ($text -notmatch 'PostBuildTests') 'de workflow geeft geen vlag voor de tests na de build door'
    Assert-True ($text -match 'postBuild\.enabled') 'de workflow noemt waar de tests na de build aan staan'
}

# --- De taak egress en het maandelijkse onderhoud (image-maintenance.yml) ---

$maintenancePath = Join-Path $repositoryRoot '.github\workflows\image-maintenance.yml'
$maintenanceText = Get-Content -LiteralPath $maintenancePath -Raw
$maintenanceLines = @($maintenanceText -split "`r?`n")

function Get-JobLineOf {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $Source, [Parameter(Mandatory)] [string] $Name)

    $start = -1
    for ($index = 0; $index -lt $Source.Count; $index++) {
        if ($Source[$index] -match "^  ${Name}:\s*$") { $start = $index; break }
    }
    Assert-True ($start -ge 0) "job $Name bestaat"
    $result = @()
    for ($index = $start; $index -lt $Source.Count; $index++) {
        if ($index -gt $start -and $Source[$index] -match '^  [A-Za-z0-9_-]+:\s*$') { break }
        if ($index -gt $start -and $Source[$index] -match '^\S') { break }
        $result += $Source[$index]
    }
    return $result
}

# De regels van een blok (bijvoorbeeld permissions) onder een sleutel van een job: alles met meer inspringing dan de sleutel.
function Get-KeyBlock {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $JobLine, [Parameter(Mandatory)] [string] $Key)

    $block = @()
    $inside = $false
    foreach ($line in $JobLine) {
        if (-not $inside -and $line -match "^    ${Key}:\s*$") { $inside = $true; continue }
        if ($inside -and $line -match '^      \S') { $block += $line.Trim(); continue }
        if ($inside) { break }
    }
    return $block
}

$maintenancePlanJob = Get-JobLineOf -Source $maintenanceLines -Name 'plan'
$maintenanceAzure = Get-JobLineOf -Source $maintenanceLines -Name 'azure'
$maintenanceEgress = Get-JobLineOf -Source $maintenanceLines -Name 'egress'
$buildEgress = Get-JobLineOf -Source $lines -Name 'egress'
$maintenanceSteps = @(Get-StepBlock -JobLine $maintenanceAzure)
$maintenancePlanSteps = @(Get-StepBlock -JobLine $maintenancePlanJob)

Invoke-ImageTest -Name 'Onderhoud: een schema op de 16e van de maand na Patch Tuesday (op een tijd die niet het hele uur is) en een handmatige start met alleen dry_run, zonder een keuze van de configuratie' -Action {
    $onBlock = @()
    $inside = $false
    foreach ($line in $maintenanceLines) {
        if ($line -match '^on:\s*$') { $inside = $true; continue }
        if ($inside -and $line -match '^\S') { break }
        if ($inside) { $onBlock += $line }
    }
    $triggers = @($onBlock | Where-Object { $_ -match '^  [A-Za-z_]+:\s*$' } | ForEach-Object { $_.Trim().TrimEnd(':') })
    Assert-Equal 'schedule,workflow_dispatch' ($triggers -join ',') 'een schema en een handmatige start'
    $crons = @($onBlock | Where-Object { $_ -match '^\s+- cron:' })
    Assert-Equal 1 $crons.Count 'een schema'
    Assert-True ($crons[0] -match "^\s+- cron: '(?<minute>[0-9]{1,2}) (?<hour>[0-9]{1,2}) (?<day>[0-9]{1,2}) \* \*'\s*$") 'minuut, uur en dag van de maand, elke maand en elke dag van de week'
    $minute = [int] $Matches['minute']
    $hour = [int] $Matches['hour']
    $day = [int] $Matches['day']
    Assert-True ($minute -ge 1 -and $minute -le 59) 'niet op het hele uur: GitHub kan een geplande run dan vertragen of laten vallen (GitHub Docs, schedule)'
    Assert-True ($hour -ge 0 -and $hour -le 23) 'een uur van de dag (UTC)'
    Assert-True ($day -ge 15 -and $day -le 28) 'na Patch Tuesday (de tweede dinsdag: de 8e tot en met de 14e) en in elke maand een dag die bestaat'
    $block = $onBlock -join "`n"
    Assert-True ($block -match '(?m)^      dry_run:\s*$') 'de invoer dry_run'
    Assert-Equal 1 @($onBlock | Where-Object { $_ -match '^      [a-z_]+:\s*$' }).Count 'dry_run is de enige invoer'
    Assert-True ($block -match '(?ms)^      dry_run:\s*\n        description: [^\n]*\n        type: boolean\s*\n        required: false\s*\n        default: false\s*\n') 'een boolean, niet verplicht, standaard uit'
    Assert-True ($block -notmatch '(?m)^      (config|mode|version):') 'geen keuze van de configuratie: die staat in image/config/rise-maintenance.json'
}

Invoke-ImageTest -Name 'Onderhoud: rechten per taak: alleen de Azure-taak vraagt id-token, alleen de taak egress mag schrijven, en de taak plan en de Azure-taak alleen lezen' -Action {
    Assert-True ($maintenanceText -match '(?ms)^permissions:\s*\r?\n  contents: read\s*\r?\n\r?\n') 'bovenaan alleen contents: read'
    Assert-Equal 1 ([regex]::Matches($maintenanceText, '(?m)^\s*id-token:\s*write').Count) 'alleen een taak vraagt id-token: write'
    Assert-Equal 1 ([regex]::Matches($maintenanceText, '(?m)^\s*contents:\s*write').Count) 'alleen een taak mag schrijven'
    Assert-Equal 'id-token: write|contents: read' ((Get-KeyBlock -JobLine $maintenanceAzure -Key 'permissions') -join '|') 'de Azure-taak: id-token: write en contents: read'
    Assert-Equal 'contents: write' ((Get-KeyBlock -JobLine $maintenanceEgress -Key 'permissions') -join '|') 'de taak egress: alleen contents: write'
    Assert-Equal 0 @(Get-KeyBlock -JobLine $maintenancePlanJob -Key 'permissions').Count 'de taak plan heeft geen eigen rechten: alleen lezen van bovenaf'
    foreach ($job in $maintenancePlanJob, $maintenanceEgress) {
        $jobText = $job -join "`n"
        Assert-True ($jobText -notmatch 'id-token|azure/login|AZURE_|secrets\.') 'zonder aanmelding bij Azure en zonder geheimen'
        Assert-True ($jobText -notmatch '(?m)^    environment:') 'zonder environment'
    }
    Assert-Equal 'contents: write' ((Get-KeyBlock -JobLine $buildEgress -Key 'permissions') -join '|') 'ook in image-build.yml mag de taak egress alleen schrijven'
    Assert-True ((($buildEgress -join "`n") -notmatch 'id-token|azure/login|AZURE_|secrets\.|(?m)^    environment:')) 'en heeft daar ook geen aanmelding, geheimen of environment'
    Assert-True ((($azure -join "`n") -notmatch 'contents:\s*write')) 'de Azure-taak van image-build.yml schrijft nooit in de repository'
}

Invoke-ImageTest -Name 'Onderhoud: de environment van de Azure-taak komt uit de repositoryvariabele RISE_MAINTENANCE_ENVIRONMENT met azure-proof als standaard; image-build.yml houdt azure-proof, en niets in deze workflow maakt een environment, identiteit of rol' -Action {
    $azureText = $maintenanceAzure -join "`n"
    Assert-True ($azureText -match "(?m)^    environment: \`$\{\{ vars\.RISE_MAINTENANCE_ENVIRONMENT \|\| 'azure-proof' \}\}\s*$") 'environment: de variabele, anders azure-proof'
    Assert-Equal 1 ([regex]::Matches($maintenanceText, '(?m)^\s+environment:').Count) 'een taak met een environment'
    Assert-True ([regex]::Matches($maintenanceText, 'RISE_MAINTENANCE_ENVIRONMENT').Count -gt 0) 'de variabele wordt gebruikt'
    Assert-True ($text -match '(?m)^    environment: azure-proof\s*$') 'handmatige bouwen in image-build.yml houden de goedkeuring van azure-proof (een run door een agent heeft de poort van de eigenaar nodig)'
    Assert-True ($text -notmatch 'vars\.') 'image-build.yml leest geen variabele voor de environment'
    foreach ($forbidden in '(?i)\bgh\s+api', '(?i)/environments', '(?i)az\s+(role|identity|ad)\b', '(?i)New-Az', '(?i)federated', '(?i)roleAssignment') {
        Assert-True ($maintenanceText -notmatch $forbidden) "de workflow maakt geen environment, identiteit of rol ($forbidden)"
    }
}

Invoke-ImageTest -Name 'Onderhoud: een Azure-taak per configuratie uit de matrix van het plan, een tegelijk, zonder dat een mislukking de andere tegenhoudt, met uitvoer per taak en dezelfde wachtrij als image-build.yml' -Action {
    $azureText = $maintenanceAzure -join "`n"
    Assert-True ($azureText -match '(?m)^    needs: plan\s*$') 'wacht op de taak plan'
    Assert-True ($azureText -match "(?m)^    if: \`$\{\{ always\(\) && needs\.plan\.result == 'success' && needs\.plan\.outputs\.enabled == 'true' && !inputs\.dry_run \}\}\s*$") 'always() (de opruiming blijft lopen), een geslaagd plan, enabled true en geen dry_run'
    Assert-True ($azureText -match '(?ms)^    strategy:\s*\n      max-parallel: 1\s*\n      fail-fast: false\s*\n      matrix: \$\{\{ fromJSON\(needs\.plan\.outputs\.matrix\) \}\}\s*\n') 'max-parallel 1, fail-fast false en de matrix uit het plan'
    Assert-True ($azureText -match '(?ms)^    concurrency:\s*\n      group: rise-azure\s*\n      cancel-in-progress: false\s*\n') 'dezelfde wachtrij als image-build.yml, zonder annuleren'
    Assert-True ($azureText -match "(?m)^      version_1: \`$\{\{ matrix\.slot == 1 && steps\.build\.outputs\.image_version \|\| '' \}\}\s*$") 'de uitvoer van de eerste taak'
    Assert-True ($azureText -match "(?m)^      version_2: \`$\{\{ matrix\.slot == 2 && steps\.build\.outputs\.image_version \|\| '' \}\}\s*$") 'en van de tweede'
    Assert-True ($azureText -match '(?m)^      INPUT_CONFIG: \$\{\{ matrix\.config \}\}\s*$') 'de configuratie komt uit de matrix, als omgevingsvariabele'
    Assert-Equal 2 @($maintenanceAzure | Where-Object { $_ -match '^      version_[0-9]+:' }).Count 'twee uitvoeren: de lijst heeft hoogstens twee configuraties'
    $schema = Get-Content -LiteralPath (Join-Path $repositoryRoot 'image\schemas\maintenance.schema.json') -Raw | ConvertFrom-Json
    Assert-Equal 2 ([int] $schema.properties.configs.maxItems) 'het schema laat hoogstens twee configuraties toe (zoveel uitvoeren heeft de workflow)'
    $egressText = $maintenanceEgress -join "`n"
    Assert-True ($egressText -match '(?m)^    needs: \[plan, azure\]\s*$') 'egress wacht op het plan en op de Azure-taken'
    Assert-True ($egressText -match "(?m)^    if: \`$\{\{ always\(\) && github\.ref == 'refs/heads/main' && \(needs\.azure\.outputs\.version_1 != '' \|\| needs\.azure\.outputs\.version_2 != ''\) \}\}\s*$") 'egress draait ook als een andere configuratie mislukte, alleen vanaf main en alleen als een versie is gebouwd en getest'
    foreach ($name in 'PLAN_MATRIX: ${{ needs.plan.outputs.matrix }}', 'VERSION_1: ${{ needs.azure.outputs.version_1 }}', 'VERSION_2: ${{ needs.azure.outputs.version_2 }}') {
        Assert-True ($egressText.Contains("      $name")) "egress krijgt $name als omgevingsvariabele"
    }
}

Invoke-ImageTest -Name 'Onderhoud: de Azure-taak heeft dezelfde maskering, aanmelding, bouwstap, opruimstap, tijden en actie-versies als image-build.yml' -Action {
    function Get-StepMatching { param($Steps, [string] $Pattern) $found = @($Steps | Where-Object { ($_ -join "`n") -match $Pattern }); Assert-Equal 1 $found.Count "een stap past bij $Pattern"; return $found[0] }
    $mask = Get-StepMatching -Steps $maintenanceSteps -Pattern 'Add-LogMask\.ps1'
    $login = Get-StepMatching -Steps $maintenanceSteps -Pattern 'azure/login@'
    $build = Get-StepMatching -Steps $maintenanceSteps -Pattern 'Invoke-ImageBuild\.ps1'
    $cleanup = Get-StepMatching -Steps $maintenanceSteps -Pattern 'Invoke-ImageCleanup\.ps1'
    $checkout = Get-StepMatching -Steps $maintenanceSteps -Pattern 'actions/checkout@'
    Assert-Equal 5 $maintenanceSteps.Count 'vijf stappen: uitchecken, maskeren, aanmelden, bouwen en opruimen'
    Assert-Equal (@(Get-StepMatching -Steps $azureSteps -Pattern 'Add-LogMask\.ps1') -join "`n") ($mask -join "`n") 'de maskering is gelijk aan die van image-build.yml'
    Assert-Equal (@(Get-StepMatching -Steps $azureSteps -Pattern 'azure/login@') -join "`n") ($login -join "`n") 'de aanmelding is gelijk'
    Assert-Equal (@(Get-StepMatching -Steps $azureSteps -Pattern 'actions/checkout@') -join "`n") ($checkout -join "`n") 'het uitchecken is gelijk'
    $buildInBuild = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \`$\{\{ inputs\.mode == 'build' \}\}" })
    Assert-Equal 1 $buildInBuild.Count 'de buildstap van image-build.yml'
    # Het enige verschil: het onbewaakte onderhoud bouwt in de vaste bouwgroep; image-build.yml maakt een eigen groep per run.
    $maintenanceBuildScript = @(Get-RunScript -Block $build)
    $groupLine = @($maintenanceBuildScript | Where-Object { $_ -match '^\s+BuildResourceGroup = \$env:INPUT_BUILD_GROUP\s*$' })
    Assert-Equal 1 $groupLine.Count 'de bouwstap van het onderhoud geeft de vaste bouwgroep door'
    Assert-Equal ((Get-RunScript -Block $buildInBuild[0]) -join "`n") (@($maintenanceBuildScript | Where-Object { $_ -ne $groupLine[0] }) -join "`n") 'de bouwstap roept Invoke-ImageBuild.ps1 verder met dezelfde argumenten aan'
    Assert-True (($build -join "`n") -match '(?m)^        id: build\s*$') 'de bouwstap heeft id build (de uitvoer image_version)'
    Assert-True (($build -join "`n") -notmatch '(?m)^\s+if:') 'de bouwstap heeft geen voorwaarde: elke taak bouwt zijn configuratie'
    $cleanupInBuild = Get-StepMatching -Steps $azureSteps -Pattern 'Invoke-ImageCleanup\.ps1 -Mode Run '
    $maintenanceCleanupScript = (Get-RunScript -Block $cleanup) -join "`n"
    Assert-True ($maintenanceCleanupScript.Contains(' -BuildResourceGroup $env:INPUT_BUILD_GROUP')) 'de opruimstap van het onderhoud geeft de vaste bouwgroep door'
    Assert-Equal ((Get-RunScript -Block $cleanupInBuild) -join "`n") ($maintenanceCleanupScript.Replace(' -BuildResourceGroup $env:INPUT_BUILD_GROUP', '')) 'de opruimstap draait verder hetzelfde script'
    Assert-True (($maintenanceAzure -join "`n") -match '(?m)^      INPUT_BUILD_GROUP: \$\{\{ matrix\.buildResourceGroup \}\}\s*$') 'de vaste bouwgroep komt uit de matrix, als omgevingsvariabele'
    $leftovers = (Get-StepMatching -Steps $azureSteps -Pattern '-Mode Leftovers') -join "`n"
    Assert-True ($leftovers.Contains('./image/config/rise-maintenance.json') -and $leftovers.Contains('-BuildResourceGroup $maintenance.buildResourceGroup')) 'de herstelrun leegt ook de vaste bouwgroep uit rise-maintenance.json'
    Assert-True (($cleanup -join "`n") -match "(?m)^        if: \`$\{\{ always\(\) && steps\.login\.outcome == 'success' \}\}\s*$") 'de opruimstap draait altijd na een geslaagde aanmelding'
    Assert-Equal ($cleanup -join "`n") ($maintenanceSteps[$maintenanceSteps.Count - 1] -join "`n") 'en is de laatste stap'
    Assert-Equal 1 @($maintenanceSteps | Where-Object { ($_ -join "`n") -match '(?m)^\s+if: .*(always|cancelled)\(\)' }).Count 'alleen de opruimstap heeft always()'
    $maskIndex = -1
    $loginIndex = -1
    for ($index = 0; $index -lt $maintenanceSteps.Count; $index++) {
        $stepText = $maintenanceSteps[$index] -join "`n"
        if ($stepText -match 'Add-LogMask\.ps1') { $maskIndex = $index }
        if ($stepText -match 'azure/login@') { $loginIndex = $index }
    }
    Assert-True ($maskIndex -ge 0 -and $loginIndex -gt $maskIndex) 'de ID''s worden gemaskeerd voor de aanmelding'
    $maintenanceAzureText = $maintenanceAzure -join "`n"
    Assert-Equal $script:JobTimeoutMinutes ([int] ([regex]::Match($maintenanceAzureText, '(?m)^    timeout-minutes: (\d+)\s*$').Groups[1].Value)) 'de tijd van de job is die van de bibliotheek'
    Assert-Equal $script:BuildStepTimeoutMinutes ([int] ([regex]::Match(($build -join "`n"), '(?m)^        timeout-minutes: (\d+)\s*$').Groups[1].Value)) 'de tijd van de bouwstap is die van de bibliotheek'
    Assert-Equal $script:CleanupStepTimeoutMinutes ([int] ([regex]::Match(($cleanup -join "`n"), '(?m)^        timeout-minutes: (\d+)\s*$').Groups[1].Value)) 'de tijd van de opruimstap is die van de bibliotheek'
    $usesLines = @($maintenanceLines | Where-Object { $_ -match '^\s*-?\s*uses:' })
    Assert-True ($usesLines.Count -ge 4) 'de acties staan erin (uitchecken in drie taken en de aanmelding)'
    $known = @($lines | Where-Object { $_ -match '^\s*-?\s*uses:' } | ForEach-Object { $_.Trim() -replace '^- ', '' })
    foreach ($line in $usesLines) {
        Assert-True ($line -match 'uses:\s*\S+@[0-9a-f]{40}\s+#\s*v[0-9]+\.[0-9]+\.[0-9]+\s*$') "vastgezet met versie: $($line.Trim())"
        Assert-True ($known -contains ($line.Trim() -replace '^- ', '')) "dezelfde actie en versie als in image-build.yml: $($line.Trim())"
    }
}

Invoke-ImageTest -Name 'Onderhoud: de taak plan draait zonder Azure, schrijft het plan en controleert elke configuratie voor de Azure-taak; geheimen, artifacts en scripts voldoen aan dezelfde regels als image-build.yml' -Action {
    $planText = $maintenancePlanJob -join "`n"
    Assert-True ($planText -match '(?m)^    name: Plan en controles zonder Azure\s*$') 'de naam van de taak'
    Assert-True ($planText -match '(?ms)^    outputs:\s*\n      enabled: \$\{\{ steps\.plan\.outputs\.enabled \}\}\s*\n      matrix: \$\{\{ steps\.plan\.outputs\.matrix \}\}\s*\n') 'de uitvoer enabled en matrix'
    $planStep = @($maintenancePlanSteps | Where-Object { ($_ -join "`n") -match 'Get-MaintenancePlan\.ps1' })
    Assert-Equal 1 $planStep.Count 'een stap leest het plan'
    Assert-True (($planStep[0] -join "`n") -match '(?m)^        id: plan\s*$') 'met id plan'
    $preflight = @($maintenancePlanSteps | Where-Object { ($_ -join "`n") -match '-PreflightOnly' })
    Assert-Equal 1 $preflight.Count 'een stap controleert elke configuratie vooraf'
    $preflightText = $preflight[0] -join "`n"
    Assert-True ($preflightText -match "(?m)^        if: \`$\{\{ steps\.plan\.outputs\.enabled == 'true' \}\}\s*$") 'alleen als het onderhoud aan staat'
    Assert-True ($preflightText -match '(?ms)^        env:\s*\n          PLAN_MATRIX: \$\{\{ steps\.plan\.outputs\.matrix \}\}') 'de matrix komt als omgevingsvariabele binnen'
    foreach ($needle in '-Mode build', '-Config $item.config', '-CommitSha $env:GITHUB_SHA', '-Ref $env:GITHUB_REF') {
        Assert-True ($preflightText.Contains($needle)) "de controle geeft $needle door"
    }
    Assert-True ($planText -notmatch 'Run-AllTests') 'de tests van de repository draaien in de CI van elke merge, niet bij elke maandrun'

    $secretLines = @($maintenanceLines | Where-Object { $_ -match 'secrets\.' })
    Assert-True ($secretLines.Count -ge 7) 'de geheimen staan erin'
    foreach ($line in $secretLines) {
        $allowed = $line -match '^\s+(client-id|tenant-id|subscription-id):\s*\$\{\{ secrets\.AZURE_(CLIENT|TENANT|SUBSCRIPTION)_ID \}\}\s*$' -or
            $line -match '^      AZURE_SUBSCRIPTION_ID: \$\{\{ secrets\.AZURE_SUBSCRIPTION_ID \}\}\s*$' -or
            $line -match '^          RISE_ID_(CLIENT|TENANT|SUBSCRIPTION): \$\{\{ secrets\.AZURE_(CLIENT|TENANT|SUBSCRIPTION)_ID \}\}\s*$'
        Assert-True $allowed "geheim alleen bij het aanmelden, bij het maskeren of als omgevingsvariabele: $($line.Trim())"
    }
    $scripts = @(Get-RunScript -Block $maintenanceLines)
    Assert-True ($scripts.Count -ge 5) 'de scripts staan erin'
    foreach ($script in $scripts) {
        Assert-True ($script -notmatch '\$\{\{') "geen expressie in een script (injectie): $($script.Trim())"
        Assert-True ($script -notmatch '(?i)echo|Write-Host.*AZURE_|Write-Output.*AZURE_|\$env:AZURE_|\$env:RISE_ID_') "geen geheim of subscription in een script: $($script.Trim())"
        foreach ($match in [regex]::Matches($script, '\./(image/[A-Za-z0-9._/-]+\.ps1)')) {
            Assert-True (Test-Path -LiteralPath (Join-Path $repositoryRoot ($match.Groups[1].Value -replace '/', '\'))) "script bestaat: $($match.Groups[1].Value)"
        }
    }
    Assert-True ($maintenanceText -notmatch '(?i)upload-artifact|download-artifact|actions/cache') 'geen artifacts'
    Assert-True ($maintenanceText -notmatch '(?i)Start-Transcript|Tee-Object|Out-File|Set-Content|Add-Content') 'geen logbestanden vanuit de workflow'
    Assert-True ($maintenanceText -notmatch '(?i)ACTIONS_STEP_DEBUG|ACTIONS_RUNNER_DEBUG|--debug|-Verbose') 'geen debuguitvoer'
    Assert-True ($maintenanceText -notmatch '(?i)az\s+login|az\s+account\s+set') 'geen az login en geen az account set'
    Assert-True ($maintenanceText -notmatch '(?i)\baz\s+(group|deployment|image|sig|resource|role|provider|bicep|vm|network)\b') 'geen directe az-opdracht in de workflow'
    Assert-True ($maintenanceText -notmatch '(?m)^\s+if: .*github\.event_name') 'geen voorwaarde op de gebeurtenis: een geplande run en een handmatige start gaan hetzelfde'
}

Invoke-ImageTest -Name 'Egress: de taak egress (in image-build.yml en in het onderhoud) is een aparte taak na de Azure-taak, zonder Azure en environment, die alleen na een versie met geslaagde tests draait, alleen vanaf main, en het script nooit met force pusht' -Action {
    Assert-True ((($azure -join "`n") -match "(?ms)^    outputs:\s*\n      image_version: \`$\{\{ steps\.build\.outputs\.image_version \}\}\s*\n")) 'image-build.yml: de Azure-taak geeft image_version uit de bouwstap door'
    $buildStep = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \`$\{\{ inputs\.mode == 'build' \}\}" })
    Assert-True (($buildStep[0] -join "`n") -match '(?m)^        id: build\s*$') 'image-build.yml: de bouwstap heeft id build'
    $buildEgressText = $buildEgress -join "`n"
    Assert-True ($buildEgressText -match '(?m)^    name: Egress-manifest\s*$') 'de taak heet Egress-manifest'
    Assert-True ($buildEgressText -match '(?m)^    needs: azure\s*$') 'image-build.yml: egress wacht op de Azure-taak'
    Assert-True ($buildEgressText -match "(?m)^    if: \`$\{\{ always\(\) && github\.ref == 'refs/heads/main' && needs\.azure\.outputs\.image_version != '' \}\}\s*$") 'image-build.yml: alleen vanaf main en alleen als de bouw een versie met geslaagde tests meldde'
    Assert-True ($buildEgressText -match '(?m)^      IMAGE_VERSION: \$\{\{ needs\.azure\.outputs\.image_version \}\}\s*$' -and $buildEgressText -match '(?m)^      INPUT_CONFIG: \$\{\{ inputs\.config \}\}\s*$') 'image-build.yml: versie en configuratie als omgevingsvariabele'
    foreach ($pair in @(@('image-build.yml', $buildEgress), @('image-maintenance.yml', $maintenanceEgress))) {
        $jobText = $pair[1] -join "`n"
        $name = $pair[0]
        Assert-True ($jobText -match '(?m)^    timeout-minutes: [0-9]+\s*$') "$name`: een tijdslimiet"
        Assert-True ($jobText -match '(?ms)uses: actions/checkout@[0-9a-f]{40} # v[0-9.]+\s*\n        with:\s*\n          fetch-depth: 0\s*\n') "$name`: uitchecken met de hele geschiedenis (voor de push bovenop de nieuwste main)"
        Assert-True ($jobText -notmatch 'persist-credentials') "$name`: de standaard: de token van de taak blijft beschikbaar voor de push"
        Assert-True ($jobText -match 'Publish-EgressManifest\.ps1' -and $jobText.Contains('-BuildCommit $env:GITHUB_SHA') -and $jobText.Contains('-Ref $env:GITHUB_REF')) "$name`: het script krijgt de commit van de build en de ref"
        Assert-True ($jobText -match '(?m)^    runs-on: windows-latest\s*$') "$name`: windows-latest, zoals de andere taken"
        Assert-True ($jobText -match "github\.ref == 'refs/heads/main'") "$name`: alleen vanaf main"
    }
    # Het manifest komt nooit met force op main.
    foreach ($file in 'Egress.Lib.ps1', 'Publish-EgressManifest.ps1', 'Write-EgressManifest.ps1') {
        $code = (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "build\$file") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        Assert-True ($code -notmatch "--force|force-with-lease|'-f'|'\+HEAD|push\s+-f") "$file pusht nooit met force"
    }
    Assert-True ($text -notmatch '(?i)\bgit\s+(push|fetch|commit|rebase|checkout)\b|force-with-lease' -and $maintenanceText -notmatch '(?i)\bgit\s+(push|fetch|commit|rebase|checkout)\b|force-with-lease') 'de workflows roepen git niet zelf aan: dat doet het script'
    Assert-True (($text.Contains('persist-credentials: false')) -and ($maintenanceText.Contains('persist-credentials: false'))) 'de andere taken bewaren de token niet (persist-credentials: false)'
}

Write-TestSummary
