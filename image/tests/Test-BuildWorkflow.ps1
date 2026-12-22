Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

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

Invoke-ImageTest -Name 'Workflow: alleen workflow_dispatch met de invoer config en mode' -Action {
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
    Assert-True ($block -match '(?m)^          - build\s*$' -and $block -match '(?m)^          - check\s*$' -and $block -match '(?m)^          - cleanup\s*$') 'build, check en cleanup'
    Assert-True ($block -match '(?ms)^        default: build\s*\n        options:') 'de standaard blijft build'
    Assert-True ($block -match '(?m)^      cleanup_older_than_hours:\s*$') 'het aantal uren voor de herstelrun is instelbaar'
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
            $line -match '^      AZURE_SUBSCRIPTION_ID: \$\{\{ secrets\.AZURE_SUBSCRIPTION_ID \}\}\s*$'
        Assert-True $allowed "geheim alleen bij het aanmelden of als omgevingsvariabele: $($line.Trim())"
    }
    foreach ($script in $allRunScripts) {
        Assert-True ($script -notmatch '\$\{\{') "geen expressie in een script (injectie): $($script.Trim())"
        Assert-True ($script -notmatch '(?i)echo|Write-Host.*AZURE_|Write-Output.*AZURE_|\$env:AZURE_') "geen geheim of subscription in een script: $($script.Trim())"
    }
    Assert-True ($text -notmatch '(?i)upload-artifact|download-artifact|actions/cache') 'geen artifacts'
    Assert-True ($text -notmatch '(?i)Start-Transcript|Tee-Object|Out-File|Set-Content|Add-Content') 'geen logbestanden vanuit de workflow'
    Assert-True ($text -notmatch '(?i)ACTIONS_STEP_DEBUG|ACTIONS_RUNNER_DEBUG|--debug|-Verbose') 'geen debuguitvoer'
}

Invoke-ImageTest -Name 'Workflow: opruimen is de laatste stap en draait altijd, alleen bij build' -Action {
    $last = $azureSteps[$azureSteps.Count - 1] -join "`n"
    Assert-True ($last -match "if: \$\{\{ always\(\) && steps\.login\.outcome == 'success' && inputs\.mode == 'build' \}\}") 'de laatste stap draait altijd na een geslaagde aanmelding, maar alleen bij build'
    Assert-True ($last -match 'Invoke-ImageCleanup\.ps1 -Mode Run') 'de laatste stap ruimt de run op'
    $build = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'build' \}\}" })
    Assert-Equal 1 $build.Count 'een buildstap'
    Assert-True (($build[0] -join "`n") -notmatch "Mode = 'check'") 'de buildstap draait niet in de modus check'
    $check = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' -and ($_ -join "`n") -match "if: \$\{\{ inputs\.mode == 'check' \}\}" })
    Assert-Equal 1 $check.Count 'een controlestap'
    $checkText = $check[0] -join "`n"
    Assert-True ($checkText -match "(?m)^\s+Mode = 'check'\s*$") 'de controlestap draait in de modus check'
    Assert-True ($checkText -match "rise-check") 'de controlestap heeft een eigen werkmap'
    Assert-True ($checkText -notmatch 'Invoke-ImageCleanup') 'de controlestap ruimt niets op: er is niets gemaakt'
    Assert-Equal 2 @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageBuild\.ps1' }).Count 'alleen de build en de controle roepen Invoke-ImageBuild.ps1 aan'
    $leftover = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageCleanup\.ps1 -Mode Leftovers' })
    Assert-Equal 1 $leftover.Count 'een herstelstap'
    Assert-True (($leftover[0] -join "`n") -match "if: \$\{\{ inputs\.mode == 'cleanup' \}\}") 'de herstelstap alleen bij mode cleanup'
    $cleanupSteps = @($azureSteps | Where-Object { ($_ -join "`n") -match 'Invoke-ImageCleanup\.ps1' })
    foreach ($step in $cleanupSteps) {
        Assert-True (($step -join "`n") -notmatch "inputs\.mode == 'check'") 'geen opruimstap bij mode check'
    }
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

Write-TestSummary
