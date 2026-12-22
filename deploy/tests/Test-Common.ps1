[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Initialize-TestRuntime

try {
Invoke-RiseTest -Name 'Common: een argument met een dubbel aanhalingsteken wordt geweigerd' -Action {
    $refused = $false
    try {
        Assert-RiseNativeArguments -Arguments @(
            'role', 'definition', 'create',
            '--role-definition', '{"Name":"x"}')
    }
    catch {
        $refused = $true
    }
    Assert-True -Condition $refused `
        -Message 'inline JSON met dubbele aanhalingstekens wordt geweigerd'
    Assert-RiseNativeArguments -Arguments @(
        'policy', 'definition', 'list',
        '--query', "[?policyType=='Custom']",
        '--rules', '@C:\temp\rules.json')
    Assert-RiseNativeArguments -Arguments @()
}

Invoke-RiseTest -Name 'Common: JSON-bestand met een spatie in het pad bereikt een .cmd als één argument' -Action {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) (
        'rise test ' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    $previousTemp = $env:TEMP
    $previousTmp = $env:TMP
    try {
        Set-Content `
            -LiteralPath (Join-Path $root 'second.cmd') `
            -Value '@echo %~2' `
            -Encoding ASCII
        $env:TEMP = $root
        $env:TMP = $root
        $json = '{"Name":"x y","Value":[1,2]}'
        $argument = New-RiseJsonArgument -Json $json
        Assert-True -Condition (
            $argument.StartsWith('@') -and $argument.Contains('rise test ')
        ) -Message 'het argument is @pad in de tijdelijke map'
        $path = $argument.Substring(1)
        Assert-Equal $json ([System.IO.File]::ReadAllText($path)) `
            'het bestand bevat de JSON'
        $echoed = @(& (Join-Path $root 'second.cmd') '--body' $argument)
        Assert-Equal $argument (($echoed -join '').Trim()) `
            'het pad met een spatie blijft één argument'
        Remove-RiseJsonArgumentFiles
        Assert-True -Condition (
            -not (Test-Path -LiteralPath (Split-Path -Parent $path))
        ) -Message 'de tijdelijke map is opgeruimd'
    }
    finally {
        $env:TEMP = $previousTemp
        $env:TMP = $previousTmp
        Remove-RiseJsonArgumentFiles
        Remove-Item -LiteralPath $root -Recurse -Force `
            -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'Common: allowlist gebruikt objecten en toont geen ID in fouten' -Action {
    $allowed = New-TestAllowedSubscriptions
    $entry = Assert-RiseAllowedSubscription `
        -SubscriptionId '00000000-0000-0000-0000-000000000000' `
        -AllowedSubscriptionsFile $allowed
    Assert-Equal 'RISE Test Subscription' $entry.displayName `
        'weergavenaam komt uit allowlist'
}

Invoke-RiseTest -Name 'Common: canonieke hash is stabiel' -Action {
    $one = Get-RiseObjectFingerprint -Value @{
        z = 2
        a = 1
        nested = @{ b = 2; a = 1 }
    }
    $two = Get-RiseObjectFingerprint -Value @{
        nested = @{ a = 1; b = 2 }
        a = 1
        z = 2
    }
    Assert-Equal $one $two 'sleutelvolgorde verandert hash niet'
}

Invoke-RiseTest -Name 'Common: wildcard- en notAction-evaluatie' -Action {
    $permissions = @(
        [pscustomobject]@{
            actions = @('Microsoft.Authorization/*')
            notActions = @('Microsoft.Authorization/locks/*')
        }
    )
    Assert-True -Condition (
        Test-RiseActionAllowed `
            -RequiredAction 'Microsoft.Authorization/roleAssignments/delete' `
            -Permissions $permissions
    ) 'providerjoker toestaan'
    Assert-True -Condition (
        -not (
            Test-RiseActionAllowed `
                -RequiredAction 'Microsoft.Authorization/locks/delete' `
                -Permissions $permissions
        )
    ) 'notAction aftrekken'
}

Invoke-RiseTest -Name 'Common: deterministische GUID is stabiel en geldig' -Action {
    $one = Get-RiseDeterministicGuid -Value 'scope|role|principal'
    $two = Get-RiseDeterministicGuid -Value 'scope|role|principal'
    Assert-Equal $one $two 'gelijke invoer'
    $parsed = [guid]::Empty
    Assert-True -Condition (
        [guid]::TryParse($one, [ref] $parsed)
    ) 'uitvoer is GUID'
}

Invoke-RiseTest -Name 'Common: planpad in repository wordt geweigerd' -Action {
    $inside = Join-Path $script:RepositoryRoot 'deploy\tests\plan.json'
    $refused = $false
    try {
        [void] (Assert-RisePathOutsideRepository -Path $inside)
    }
    catch {
        $refused = $true
    }
    Assert-True -Condition $refused 'pad binnen git is verboden'
}

Invoke-RiseTest -Name 'Common: tekst beschermt subscription-, resource-, tenant- en conditie-ID''s' -Action {
    $id = '00000000-0000-0000-0000-000000000011'
    $text = "/subscriptions/$id/resourceGroups/example/providers/test/$id"
    $safe = Protect-RiseText -Text $text
    Assert-True -Condition (
        -not $safe.Contains($id)
    ) 'geen GUID blijft zichtbaar'
    Assert-True -Condition (
        $safe.Contains('/subscriptions/<subscription>')
    ) 'subscriptionpad gebruikt een placeholder'
}

Invoke-RiseTest -Name 'Common: afwezigheid vereist een gestructureerde foutcode' -Action {
    Reset-FakeCloud
    $global:RISE_FAKE.FailAzPrefix =
        'group show --name rg-riseproof-old-we'
    $global:RISE_FAKE.FailAzText =
        'AuthorizationFailed: HTTP 403, referentie bevat 404 en Not Found'
    $ambiguous = Invoke-RiseAz `
        -Arguments @(
            'group', 'show',
            '--name', 'rg-riseproof-old-we',
            '--output', 'json'
        ) `
        -SubscriptionId '00000000-0000-0000-0000-000000000000' `
        -AllowFailure
    Assert-True -Condition (-not $ambiguous.NotFound) `
        '403 met toevallige 404 blijft Onbekend'

    $global:RISE_FAKE.FailAzText =
        'AuthorizationFailure: ResourceNotFound'
    $conflict = Invoke-RiseAz `
        -Arguments @(
            'group', 'show',
            '--name', 'rg-riseproof-old-we',
            '--output', 'json'
        ) `
        -SubscriptionId '00000000-0000-0000-0000-000000000000' `
        -AllowFailure
    Assert-True -Condition (-not $conflict.NotFound) `
        'authorization failure wins over a missing-resource code'

    $global:RISE_FAKE.FailAzText = 'ResourceNotFound: (Code: ResourceNotFound)'
    $missing = Invoke-RiseAz `
        -Arguments @(
            'group', 'show',
            '--name', 'rg-riseproof-old-we',
            '--output', 'json'
        ) `
        -SubscriptionId '00000000-0000-0000-0000-000000000000' `
        -AllowFailure
    Assert-True -Condition $missing.NotFound `
        'expliciete servicecode bewijst afwezigheid'

    Reset-FakeCloud
    $global:RISE_FAKE.GhFailEnvironmentRead = $true
    $global:RISE_FAKE.GhFailEnvironmentText =
        'HTTP 403: Forbidden; path Not Found/404'
    $github = Invoke-RiseGhJson `
        -Arguments @(
            'api',
            'repos/owner/repository/environments/azure-proof'
        ) `
        -AllowFailure
    Assert-True -Condition (-not $github.NotFound) `
        'GitHub 403 met 404 in tekst blijft Onbekend'
}

Invoke-RiseTest -Name 'Common: repository en delete-after worden exact gebonden' -Action {
    $allowed = New-TestAllowedSubscriptions `
        -GitHubRepository 'owner/allowed'
    $binding = Assert-RiseGitHubRepository `
        -AllowedEntry (
            Get-Content -LiteralPath $allowed -Raw |
                ConvertFrom-Json |
                Select-Object -First 1
        ) `
        -GitHubRepository 'owner/other'
    Assert-True -Condition (-not $binding.Success) `
        'andere repository blokkeert GitHub-acties'

    $date = Get-RiseDeleteAfterUtc -Value '2026-12-20'
    Assert-Equal '00:00:00' $date.Offset.ToString() `
        'delete-after is UTC'
    Assert-Equal '2026-12-20 00:00:00 +00:00' `
        $date.ToString('yyyy-MM-dd HH:mm:ss zzz') `
        'grensmoment is onafhankelijk van een positieve of negatieve lokale tijdzone'
}

Invoke-RiseTest -Name 'Common: mutatieclassificatie omvat REST, Graph en GitHub' -Action {
    Reset-FakeCloud
    $global:RISE_FAKE.Calls.Add(@(
        'rest', '--method', 'put', '--url',
        'https://management.azure.com/example'
    ))
    $global:RISE_FAKE.RestCalls.Add(
        'Delete https://graph.microsoft.com/device')
    $global:RISE_FAKE.GhCalls.Add(@(
        'api', '-X', 'DELETE',
        'repos/owner/repository/environments/azure-proof'
    ))
    $global:RISE_FAKE.GhCalls.Add(@(
        'secret', 'set', 'AZURE_CLIENT_ID',
        '--repo', 'owner/repository'
    ))
    $mutations = @(Get-AzMutationCalls)
    Assert-Equal 4 $mutations.Count `
        'all remote writes and deletes are classified'
}

Invoke-RiseTest -Name 'Common: GitHub-aanroepen pinnen github.com en herstellen GH_HOST' -Action {
    Reset-FakeCloud
    $oldHost = [Environment]::GetEnvironmentVariable(
        'GH_HOST',
        [EnvironmentVariableTarget]::Process)
    $env:GH_HOST = 'example.invalid'
    try {
        $result = Invoke-RiseGhJson `
            -Arguments @(
                'run', 'list',
                '--repo', 'owner/repository',
                '--status', 'queued',
                '--limit', '1',
                '--json', 'databaseId,status'
            )
        Assert-True -Condition $result.Success `
            'fake gh run list succeeds'
        Assert-Equal 'github.com' $global:RISE_FAKE.GhHosts[0] `
            'GH_HOST is pinned during the call'
        Assert-Equal 'example.invalid' $env:GH_HOST `
            'the previous GH_HOST is restored'
    }
    finally {
        [Environment]::SetEnvironmentVariable(
            'GH_HOST',
            $oldHost,
            [EnvironmentVariableTarget]::Process)
    }
}

Invoke-RiseTest -Name 'Common: stderr-waarschuwingen blijven uit geslaagde JSON' -Action {
    $oldAz = ${function:global:az}
    $oldGh = ${function:global:gh}
    try {
        Set-Item -Path Function:global:az -Value {
            Write-Error `
                -Message 'WARNING: preview command' `
                -ErrorAction Continue
            $global:LASTEXITCODE = 0
            $global:RISE_NATIVE_JSON
        }
        $global:RISE_NATIVE_JSON = '[]'
        $empty = Invoke-RiseAzJson `
            -Arguments @(
                'consumption', 'budget', 'list',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $empty.Success 'az warning plus [] succeeds'
        Assert-Equal '[]' $empty.Output 'az Output contains only stdout JSON'
        Assert-Equal 0 @($empty.Data).Count `
            'empty JSON array remains an empty list'
        Assert-True -Condition (
            -not $empty.Output.Contains('WARNING')
        ) 'az warning is not part of successful Output'
        Assert-Equal 'empty-array' $empty.JsonKind `
            'clean stdout keeps the JSON kind'

        $global:RISE_NATIVE_JSON =
            '[{"id":"item-one"},{"id":"item-two"}]'
        $nonEmpty = Invoke-RiseAzJson `
            -Arguments @(
                'resource', 'list',
                '--resource-group', 'rg-rise-example',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $nonEmpty.Success `
            'az non-empty list with warning succeeds'
        Assert-Equal 2 @($nonEmpty.Data).Count `
            'non-empty JSON list is preserved'
        Assert-True -Condition (
            -not $nonEmpty.Output.Contains('WARNING')
        ) 'warning stays outside non-empty Output'

        $global:RISE_NATIVE_JSON = '{"id":"rest-one"}'
        $rest = Invoke-RiseAzJson `
            -Arguments @(
                'rest',
                '--method', 'get',
                '--url', 'https://management.azure.com/example',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $rest.Success `
            'az rest warning plus object succeeds'
        Assert-Equal 'rest-one' $rest.Data.id `
            'az rest stdout JSON is parsed'

        Set-Item -Path Function:global:gh -Value {
            Write-Error `
                -Message 'warning: gh extension status' `
                -ErrorAction Continue
            $global:LASTEXITCODE = 0
            $global:RISE_NATIVE_GH_JSON
        }
        $global:RISE_NATIVE_GH_JSON = '[]'
        $gh = Invoke-RiseGhJson `
            -Arguments @(
                'run', 'list',
                '--repo', 'owner/repository',
                '--status', 'queued',
                '--limit', '1',
                '--json', 'databaseId,status'
            ) `
            -AllowFailure
        Assert-True -Condition $gh.Success 'gh warning plus [] succeeds'
        Assert-Equal '[]' $gh.Output 'gh Output contains only stdout JSON'
        Assert-True -Condition (
            -not $gh.Output.Contains('warning:')
        ) 'gh warning is not part of successful Output'

        Set-Item -Path Function:global:az -Value {
            Write-Error `
                -Message 'ResourceNotFound: requested object' `
                -ErrorAction Continue
            $global:LASTEXITCODE = 1
        }
        $failedAz = Invoke-RiseAz `
            -Arguments @(
                'resource', 'show',
                '--ids', '/resource/missing',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition (-not $failedAz.Success) `
            'stderr az failure remains a failure'
        Assert-True -Condition (
            $failedAz.FailureText -like
                '*ResourceNotFound: requested object*'
        ) 'az stderr is retained in FailureText'
        Assert-True -Condition $failedAz.NotFound `
            'az stderr ResourceNotFound remains classified as absent'
        Assert-Equal '' $failedAz.Output `
            'failed az Output remains empty'

        Set-Item -Path Function:global:gh -Value {
            Write-Error -Message 'HTTP 404: environment missing' `
                -ErrorAction Continue
            $global:LASTEXITCODE = 1
        }
        $failedGh = Invoke-RiseGhJson `
            -Arguments @(
                'api',
                'repos/owner/repository/environments/missing'
            ) `
            -AllowFailure
        Assert-True -Condition $failedGh.NotFound `
            'gh stderr HTTP 404 remains classified as absent'
        Assert-True -Condition (
            $failedGh.FailureText -like
                '*HTTP 404: environment missing*'
        ) 'gh stderr is retained in FailureText'
    }
    finally {
        if ($null -ne $oldAz) {
            Set-Item -Path Function:global:az -Value $oldAz
        }
        else {
            Remove-Item `
                -Path Function:global:az `
                -ErrorAction SilentlyContinue
        }
        if ($null -ne $oldGh) {
            Set-Item -Path Function:global:gh -Value $oldGh
        }
        else {
            Remove-Item `
                -Path Function:global:gh `
                -ErrorAction SilentlyContinue
        }
        Remove-Variable `
            -Name RISE_NATIVE_JSON `
            -Scope Global `
            -ErrorAction SilentlyContinue
        Remove-Variable `
            -Name RISE_NATIVE_GH_JSON `
            -Scope Global `
            -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'Common: timeout-job scheidt native stderr van JSON' -Action {
    $oldAz = ${function:global:az}
    $oldPath = $env:PATH
    $fakeAz = Get-TestRuntimePath -Name 'az.cmd'
    @(
        '@echo off'
        'echo WARNING: preview command 1^>^&2'
        'echo []'
        'exit /b 0'
    ) | Set-Content `
        -LiteralPath $fakeAz `
        -Encoding ascii
    Remove-Item `
        -Path Function:global:az `
        -ErrorAction SilentlyContinue
    $env:PATH = "$(Split-Path $fakeAz -Parent);$oldPath"
    try {
        $result = Invoke-RiseAz `
            -Arguments @(
                'consumption', 'budget', 'list',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -TimeoutSeconds 30 `
            -AllowFailure
        Assert-True -Condition $result.Success `
            'timeout job reports the native command as successful'
        Assert-Equal '[]' $result.Output `
            'timeout job keeps only stdout in Output'
        Assert-True -Condition (
            -not $result.Output.Contains('WARNING')
        ) 'timeout job separates native stderr'
    }
    finally {
        $env:PATH = $oldPath
        if ($null -ne $oldAz) {
            Set-Item -Path Function:global:az -Value $oldAz
        }
        else {
            Remove-Item `
                -Path Function:global:az `
                -ErrorAction SilentlyContinue
        }
        Remove-Item `
            -LiteralPath $fakeAz `
            -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'Common: externe stderr blijft veilig onder ErrorActionPreference Stop' -Action {
    $oldAz = ${function:global:az}
    $oldGh = ${function:global:gh}
    $oldPath = $env:PATH
    $oldMode = [Environment]::GetEnvironmentVariable(
        'RISE_NATIVE_STREAM_MODE',
        [EnvironmentVariableTarget]::Process)
    $child = Get-TestRuntimePath `
        -Name 'native-stream-child.ps1'
    @'
$mode = [Environment]::GetEnvironmentVariable(
    'RISE_NATIVE_STREAM_MODE',
    [EnvironmentVariableTarget]::Process)
switch ($mode) {
    'az-empty' {
        [Console]::Error.WriteLine('WARNING: preview command')
        [Console]::Out.WriteLine('[]')
        exit 0
    }
    'az-list' {
        [Console]::Error.WriteLine('WARNING: preview command')
        [Console]::Out.WriteLine('[{"id":"item-one"},{"id":"item-two"}]')
        exit 0
    }
    'az-rest' {
        [Console]::Error.WriteLine('WARNING: preview command')
        [Console]::Out.WriteLine('{"id":"rest-one"}')
        exit 0
    }
    'az-fail' {
        [Console]::Error.WriteLine(
            'ResourceNotFound: requested object')
        exit 1
    }
    'gh-empty' {
        [Console]::Error.WriteLine('warning: gh extension status')
        [Console]::Out.WriteLine('[]')
        exit 0
    }
    'gh-fail' {
        [Console]::Error.WriteLine(
            'HTTP 404: environment missing')
        exit 1
    }
    default {
        [Console]::Error.WriteLine('unknown native test mode')
        exit 2
    }
}
'@ | Set-Content -LiteralPath $child -Encoding utf8NoBOM
    $powerShell = (Get-Process -Id $PID).Path
    $launcher = @(
        '@echo off',
        ('"{0}" -NoLogo -NoProfile -NonInteractive -File "%~dp0native-stream-child.ps1"' -f
            $powerShell),
        'exit /b %ERRORLEVEL%'
    ) -join "`r`n"
    $fakeAz = Get-TestRuntimePath -Name 'az.cmd'
    $fakeGh = Get-TestRuntimePath -Name 'gh.cmd'
    $launcher | Set-Content -LiteralPath $fakeAz -Encoding ascii
    $launcher | Set-Content -LiteralPath $fakeGh -Encoding ascii
    Remove-Item `
        -Path 'Function:\az' `
        -ErrorAction SilentlyContinue
    Remove-Item `
        -Path 'Function:\gh' `
        -ErrorAction SilentlyContinue
    $oldErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Stop'
    $env:PATH =
        "$(Split-Path $fakeAz -Parent);$oldPath"
    try {
        $env:RISE_NATIVE_STREAM_MODE = 'az-empty'
        $empty = Invoke-RiseAzJson `
            -Arguments @(
                'consumption', 'budget', 'list',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $empty.Success `
            'extern az with stderr warning succeeds under Stop'
        Assert-Equal '[]' $empty.Output `
            'extern az exposes only stdout'
        Assert-Equal 0 @($empty.Data).Count `
            'extern az empty JSON list is preserved'
        Assert-True -Condition (
            -not $empty.Output.Contains('WARNING')
        ) 'extern az warning is not JSON'

        $env:RISE_NATIVE_STREAM_MODE = 'az-list'
        $list = Invoke-RiseAzJson `
            -Arguments @(
                'resource', 'list',
                '--resource-group', 'rg-rise-example',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $list.Success `
            'extern az non-empty list succeeds'
        Assert-Equal 2 @($list.Data).Count `
            'extern az non-empty JSON list is parsed'
        Assert-True -Condition (
            -not $list.Output.Contains('WARNING')
        ) 'extern az non-empty warning is removed'

        $env:RISE_NATIVE_STREAM_MODE = 'az-rest'
        $rest = Invoke-RiseAzJson `
            -Arguments @(
                'rest',
                '--method', 'get',
                '--url', 'https://management.azure.com/example',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition $rest.Success `
            'extern az rest succeeds under Stop'
        Assert-Equal 'rest-one' $rest.Data.id `
            'extern az rest JSON is parsed'

        $env:RISE_NATIVE_STREAM_MODE = 'az-fail'
        $azFailure = Invoke-RiseAz `
            -Arguments @(
                'resource', 'show',
                '--ids', '/resource/missing',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -AllowFailure
        Assert-True -Condition (-not $azFailure.Success) `
            'extern az stderr failure remains unsuccessful'
        Assert-True -Condition (
            $azFailure.FailureText -like
                '*ResourceNotFound: requested object*'
        ) 'extern az stderr is retained in FailureText'
        Assert-True -Condition $azFailure.NotFound `
            'extern az stderr classification remains absent'

        $env:RISE_NATIVE_STREAM_MODE = 'az-empty'
        $jobResult = Invoke-RiseAz `
            -Arguments @(
                'consumption', 'budget', 'list',
                '--output', 'json'
            ) `
            -SubscriptionId '00000000-0000-0000-0000-000000000000' `
            -TimeoutSeconds 30 `
            -AllowFailure
        Assert-True -Condition $jobResult.Success `
            'external timeout-job stderr warning succeeds'
        Assert-Equal '[]' $jobResult.Output `
            'external timeout-job keeps only JSON stdout'

        $env:RISE_NATIVE_STREAM_MODE = 'gh-empty'
        $gh = Invoke-RiseGhJson `
            -Arguments @(
                'run', 'list',
                '--repo', 'owner/repository',
                '--status', 'queued',
                '--limit', '1',
                '--json', 'databaseId,status'
            ) `
            -AllowFailure
        Assert-True -Condition $gh.Success `
            'extern gh warning plus [] succeeds under Stop'
        Assert-Equal '[]' $gh.Output `
            'extern gh Output contains only stdout'
        Assert-True -Condition (
            -not $gh.Output.Contains('warning:')
        ) 'extern gh warning is not JSON'

        $env:RISE_NATIVE_STREAM_MODE = 'gh-fail'
        $ghFailure = Invoke-RiseGhJson `
            -Arguments @(
                'api',
                'repos/owner/repository/environments/missing'
            ) `
            -AllowFailure
        Assert-True -Condition $ghFailure.NotFound `
            'extern gh stderr HTTP 404 stays classified as absent'
        Assert-True -Condition (
            $ghFailure.FailureText -like
                '*HTTP 404: environment missing*'
        ) 'extern gh stderr is retained in FailureText'
    }
    finally {
        $ErrorActionPreference = $oldErrorActionPreference
        $env:PATH = $oldPath
        [Environment]::SetEnvironmentVariable(
            'RISE_NATIVE_STREAM_MODE',
            $oldMode,
            [EnvironmentVariableTarget]::Process)
        if ($null -ne $oldAz) {
            Set-Item -Path Function:global:az -Value $oldAz
        }
        else {
            Remove-Item `
                -Path 'Function:\az' `
                -ErrorAction SilentlyContinue
        }
        if ($null -ne $oldGh) {
            Set-Item -Path Function:global:gh -Value $oldGh
        }
        else {
            Remove-Item `
                -Path 'Function:\gh' `
                -ErrorAction SilentlyContinue
        }
    }
}

Invoke-RiseTest -Name 'Common: geen PowerShell-bestand leest een variabele met een onbekend drive-voorvoegsel' -Action {
    # PowerShell reads "repo:$name:environment" as the variable $name:environment
    # in the drive "name". That drive does not exist, so the text silently loses
    # the value. Write ${name} or use -f. The drives and scopes that exist pass.
    $knownDrives = @(
        'env', 'global', 'script', 'local', 'private', 'using',
        'variable', 'function', 'alias'
    )
    $files = @(
        Get-ChildItem `
            -LiteralPath $script:RepositoryRoot `
            -Recurse -File -Include '*.ps1', '*.psm1' |
            Where-Object { $_.FullName -notmatch '[\\/](\.git|bin|obj)[\\/]' }
    )
    Assert-True -Condition ($files.Count -gt 20) `
        -Message 'de scan vindt de PowerShell-bestanden'
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            $file.FullName, [ref] $tokens, [ref] $errors)
        if ($errors.Count -gt 0) {
            continue
        }
        $qualified = $ast.FindAll({
            param($item)
            $item -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $item.VariablePath.IsDriveQualified
        }, $true)
        foreach ($node in $qualified) {
            $drive = $node.VariablePath.DriveName.ToLowerInvariant()
            if ($knownDrives -notcontains $drive) {
                $problems.Add((
                    '{0}:{1}' -f @(
                        $file.FullName.Substring($script:RepositoryRoot.Length),
                        $node.Extent.StartLineNumber
                    )))
            }
        }
    }
    Assert-True -Condition ($problems.Count -eq 0) `
        -Message ('variabele met onbekend drive-voorvoegsel in: ' + ($problems -join ', '))

    $sample = [System.Management.Automation.Language.Parser]::ParseInput(
        '"repo:$GitHubRepository:environment:$script:Name"', [ref] $null, [ref] $null)
    $sampleNodes = @($sample.FindAll({
        param($item)
        $item -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $item.VariablePath.IsDriveQualified -and
            $knownDrives -notcontains $item.VariablePath.DriveName.ToLowerInvariant()
    }, $true))
    Assert-Equal 1 $sampleNodes.Count 'de scan herkent de bedoelde fout in een voorbeeldtekst'
}

Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
