[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Initialize-TestRuntime

function Get-CommandContract {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('az', 'gh')]
        [string] $Tool,

        [Parameter(Mandatory)]
        [string[]] $Words
    )

    $path = if ($Tool -eq 'az') {
        $end = 0
        while ($end -lt $Words.Count -and
            -not $Words[$end].StartsWith('-')) {
            $end++
        }
        @($Words | Select-Object -First $end)
    }
    elseif ($Words.Count -gt 0 -and $Words[0] -eq 'api') {
        @('api')
    }
    else {
        @($Words | Select-Object -First 2)
    }
    $options = @(
        $Words | Where-Object {
            $_.StartsWith('--') -or
            ($_ -match '^-[A-Za-z]$')
        } |
            Sort-Object -Unique
    )
    return [pscustomobject]@{
        Path = @($path)
        Options = @($options)
    }
}

function Assert-RiseAzRestContract {
    param(
        [Parameter(Mandatory)]
        [string[]] $Words
    )

    $method = [string] (Get-FakeOption -Words $Words -Name '--method')
    $url = [string] (Get-FakeOption -Words $Words -Name '--url')
    Assert-True -Condition (
        $method -and $url -and
        $url.StartsWith(
            'https://management.azure.com/',
            [StringComparison]::OrdinalIgnoreCase)
    ) 'az rest gebruikt alleen de vaste ARM-host met een methode'

    $contracts = @(
        @('get',
            '^https://management\.azure\.com/subscriptions/[^/]+\?api-version=2022-12-01$'),
        @('get',
            '^https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.ManagedServices/registrationAssignments\?api-version=2022-10-01$'),
        @('put',
            '^https://management\.azure\.com/.+/providers/Microsoft\.Authorization/roleAssignments/[^/?]+\?api-version=2022-04-01$'),
        @('put',
            '^https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Consumption/budgets/[^/?]+\?api-version=2024-08-01$'),
        @('delete',
            '^https://management\.azure\.com/.+/providers/Microsoft\.Authorization/(policyAssignments|policyDefinitions|roleDefinitions)/[^/?]+\?api-version=[0-9-]+$'),
        @('delete',
            '^https://management\.azure\.com/subscriptions/[^/]+/providers/Microsoft\.Consumption/budgets/[^/?]+\?api-version=2024-08-01$')
    )
    $methodLower = $method.ToLowerInvariant()
    Assert-True -Condition (
        @($contracts | Where-Object {
            $_[0] -eq $methodLower -and $url -match $_[1]
        }).Count -eq 1
    ) "az rest-contract ontbreekt voor $method $url"
}

function Assert-RiseGhApiContract {
    param(
        [Parameter(Mandatory)]
        [string[]] $Words
    )

    $path = [string] (
        @($Words | Where-Object {
            $_ -like 'repos/*' -or $_ -like 'users/*'
        }) | Select-Object -First 1
    )
    $method = [string] (
        Get-FakeOption -Words $Words -Name '--method'
    )
    if (-not $method) {
        $method = [string] (
            Get-FakeOption -Words $Words -Name '-X'
        )
    }
    if (-not $method) {
        $method = 'GET'
    }
    $method = $method.ToUpperInvariant()
    $pathWithoutQuery = $path.Split('?')[0]
    $contracts = @(
        @('GET', '^users/[^/]+$'),
        @('GET', '^repos/[^/]+/[^/]+$'),
        @('GET', '^repos/[^/]+/[^/]+/actions/oidc/customization/sub$'),
        @('GET', '^repos/[^/]+/[^/]+/environments/[^/]+$'),
        @('PUT', '^repos/[^/]+/[^/]+/environments/[^/]+$'),
        @('DELETE', '^repos/[^/]+/[^/]+/environments/[^/]+$'),
        @('GET', '^repos/[^/]+/[^/]+/environments/[^/]+/secrets$'),
        @('GET', '^repos/[^/]+/[^/]+/environments/[^/]+/deployment-branch-policies$'),
        @('POST', '^repos/[^/]+/[^/]+/environments/[^/]+/deployment-branch-policies$'),
        @('GET', '^repos/[^/]+/[^/]+/actions/variables/[^/]+$'),
        @('DELETE', '^repos/[^/]+/[^/]+/actions/variables/[^/]+$')
    )
    Assert-True -Condition (
        @($contracts | Where-Object {
            $_[0] -eq $method -and $pathWithoutQuery -match $_[1]
        }).Count -eq 1
    ) "gh api-contract ontbreekt voor $method $pathWithoutQuery"
}

function Assert-RiseLocalHelpContracts {
    param(
        [Parameter(Mandatory)]
        [string] $Tool,

        [Parameter(Mandatory)]
        [string] $Executable,

        [Parameter(Mandatory)]
        [System.Collections.Generic.List[string[]]] $Calls
    )

    $contracts = @{}
    foreach ($call in $Calls) {
        $contract = Get-CommandContract -Tool $Tool -Words @($call)
        $key = $contract.Path -join ' '
        if (-not $contracts.ContainsKey($key)) {
            $contracts[$key] =
                [System.Collections.Generic.HashSet[string]]::new(
                    [StringComparer]::Ordinal)
        }
        foreach ($option in $contract.Options) {
            [void] $contracts[$key].Add([string] $option)
        }
    }
    foreach ($entry in $contracts.GetEnumerator()) {
        $words = @($entry.Key -split ' ')
        $helpArgument = if ($Tool -eq 'az') { '-h' } else { '--help' }
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $helpOutput = @(
                & $Executable @words $helpArgument 2>&1
            ) -join [Environment]::NewLine
        }
        finally {
            $ErrorActionPreference =
                $previousErrorActionPreference
        }
        if ($global:LASTEXITCODE -ne 0 -or
            $helpOutput -match
                'extension.*(install|not found)|login|az login') {
            throw "Lokale $Tool-help is niet offline en zelfstandig beschikbaar voor '$($entry.Key)'."
        }
        $known = @(
            [Regex]::Matches(
                $helpOutput,
                '(?m)(?<!\S)(--[A-Za-z0-9-]+|-[A-Za-z])(?=\s|,)'
            ) |
                ForEach-Object { $_.Groups[1].Value }
        )
        foreach ($option in $entry.Value) {
            Assert-True -Condition ($option -in $known) `
                -Message "$Tool $($entry.Key) kent optie $option niet"
        }
    }
}

$environmentNames = @(
    'AZURE_CORE_COLLECT_TELEMETRY',
    'AZURE_EXTENSION_USE_DYNAMIC_INSTALL',
    'AZURE_CORE_NO_COLOR'
)
$oldEnvironment = @{}
try {
    foreach ($name in $environmentNames) {
        $oldEnvironment[$name] =
            [Environment]::GetEnvironmentVariable(
                $name,
                [EnvironmentVariableTarget]::Process)
    }
    $env:AZURE_CORE_COLLECT_TELEMETRY = 'false'
    $env:AZURE_EXTENSION_USE_DYNAMIC_INSTALL = 'no'
    $env:AZURE_CORE_NO_COLOR = 'true'

    Invoke-RiseTest `
        -Name 'CLI contract: dry-run en execute aanroepen volgen lokale contracts' `
        -Action {
            $native = @{}
            foreach ($tool in @('az', 'gh')) {
                $application = @(
                    Get-Command `
                        -Name $tool `
                        -CommandType Application `
                        -ErrorAction SilentlyContinue
                ) | Select-Object -First 1
                $native[$tool] = if ($null -ne $application) {
                    $application.Source
                }
                else {
                    "SKIP $tool contract: native programma ontbreekt." |
                        Out-Host
                    $null
                }
            }

            $teardownAz =
                [System.Collections.Generic.List[string[]]]::new()
            $teardownGh =
                [System.Collections.Generic.List[string[]]]::new()
            Reset-FakeCloud
            @(
                $global:RISE_FAKE.Groups | Where-Object {
                    $_.name -in @(
                        'rg-rise-name-only',
                        'rg-riseproof-future-we'
                    )
                }
            ) | ForEach-Object {
                $global:RISE_FAKE.Groups.Remove($_) | Out-Null
            }
            $teardownDry = Invoke-TeardownScript `
                -PlanName 'cli-teardown-dry.json' `
                -GitHubRepository 'owner/repository' `
                -SkipEntra `
                -IncludeGitHub
            Assert-Equal 0 $teardownDry.ExitCode `
                'teardown contract dry run'
            $teardownPlan =
                Get-Content $teardownDry.PlanPath -Raw |
                    ConvertFrom-Json
            $teardownExecute = Invoke-TeardownScript `
                -PlanName 'cli-teardown-execute.json' `
                -GitHubRepository 'owner/repository' `
                -SkipEntra `
                -IncludeGitHub `
                -Execute `
                -ConfirmPlanHash $teardownPlan.sha256
            Assert-Equal 3 $teardownExecute.ExitCode `
                'teardown contract execute reports Entra skipped'
            foreach ($call in $global:RISE_FAKE.Calls) {
                $teardownAz.Add([string[]] @($call))
            }
            foreach ($call in $global:RISE_FAKE.GhCalls) {
                $teardownGh.Add([string[]] @($call))
            }
            Assert-True -Condition (
                $teardownAz.Count -gt 0 -and $teardownGh.Count -gt 0
            ) 'teardown records dry-run and execute calls'

            $bootstrapAz =
                [System.Collections.Generic.List[string[]]]::new()
            $bootstrapGh =
                [System.Collections.Generic.List[string[]]]::new()
            Reset-FakeBootstrapCloud
            $bootstrapDry = Invoke-BootstrapScript `
                -PlanName 'cli-bootstrap-dry.json' `
                -BudgetEmail 'nep-budget-ontvanger'
            Assert-Equal 0 $bootstrapDry.ExitCode `
                'bootstrap contract dry run'
            $bootstrapPlan =
                Get-Content $bootstrapDry.PlanPath -Raw |
                    ConvertFrom-Json
            $bootstrapExecute = Invoke-BootstrapScript `
                -PlanName 'cli-bootstrap-execute.json' `
                -BudgetEmail 'nep-budget-ontvanger' `
                -Execute `
                -ConfirmPlanHash $bootstrapPlan.sha256
            Assert-Equal 0 $bootstrapExecute.ExitCode `
                'bootstrap contract execute'
            foreach ($call in $global:RISE_FAKE.Calls) {
                $bootstrapAz.Add([string[]] @($call))
            }
            foreach ($call in $global:RISE_FAKE.GhCalls) {
                $bootstrapGh.Add([string[]] @($call))
            }
            Assert-True -Condition (
                $bootstrapAz.Count -gt 0 -and
                $bootstrapGh.Count -gt 0
            ) 'bootstrap records dry-run and execute calls'

            Reset-FakeBootstrapCloud
            $global:RISE_FAKE.ArmTokenTenant =
                '00000000-0000-0000-0000-000000000011'
            $global:RISE_FAKE.Subscription.managedByTenants = @(
                [pscustomobject]@{
                    tenantId = $global:RISE_FAKE.ArmTokenTenant
                }
            )
            $lighthouseDry = Invoke-BootstrapScript `
                -PlanName 'cli-lighthouse-dry.json'
            Assert-Equal 0 $lighthouseDry.ExitCode `
                'lighthouse contract dry run'
            $lighthousePlan =
                Get-Content $lighthouseDry.PlanPath -Raw |
                    ConvertFrom-Json
            $lighthouseExecute = Invoke-BootstrapScript `
                -PlanName 'cli-lighthouse-execute.json' `
                -Execute `
                -ConfirmPlanHash $lighthousePlan.sha256
            Assert-Equal 0 $lighthouseExecute.ExitCode `
                'lighthouse contract execute'
            foreach ($call in $global:RISE_FAKE.Calls) {
                $bootstrapAz.Add([string[]] @($call))
            }

            $allAz =
                [System.Collections.Generic.List[string[]]]::new()
            foreach ($call in $teardownAz) {
                $allAz.Add($call)
            }
            foreach ($call in $bootstrapAz) {
                $allAz.Add($call)
            }
            $allGh =
                [System.Collections.Generic.List[string[]]]::new()
            foreach ($call in $teardownGh) {
                $allGh.Add($call)
            }
            foreach ($call in $bootstrapGh) {
                $allGh.Add($call)
            }

            foreach ($call in $allAz) {
                if ($call[0] -eq 'rest') {
                    Assert-RiseAzRestContract -Words @($call)
                }
            }
            foreach ($call in $allGh) {
                if ($call[0] -eq 'api') {
                    Assert-RiseGhApiContract -Words @($call)
                }
            }
            if ($native.az) {
                Assert-RiseLocalHelpContracts `
                    -Tool az `
                    -Executable $native.az `
                    -Calls $allAz
            }
            if ($native.gh) {
                Assert-RiseLocalHelpContracts `
                    -Tool gh `
                    -Executable $native.gh `
                    -Calls $allGh
            }
        }

    Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    foreach ($name in $environmentNames) {
        if ($null -eq $oldEnvironment[$name]) {
            [Environment]::SetEnvironmentVariable(
                $name,
                $null,
                [EnvironmentVariableTarget]::Process)
        }
        else {
            [Environment]::SetEnvironmentVariable(
                $name,
                [string] $oldEnvironment[$name],
                [EnvironmentVariableTarget]::Process)
        }
    }
    Remove-TestRuntime
}
