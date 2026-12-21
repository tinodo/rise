Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$imageRoot = Get-ImageRoot
$subscription = '00000000-0000-0000-0000-000000000101'

# De tests in de andere bestanden laden de scripts met dot-sourcing. Dit bestand draait de scripts zoals de workflow
# ze draait: als eigen proces. Zo valt een fout in de parameters of in de variabelen van een script op.

# De foutweergave van PowerShell breekt een melding af op de breedte van het venster en zet een streep voor elke regel.
# Voor het zoeken naar tekst maken we er weer één regel van.
function ConvertTo-FlatText {
    param([AllowEmptyString()] [string] $Text)

    $lines = foreach ($line in ($Text -split "\r?\n")) { ($line -replace '^\s*(\d+\s*)?\|\s?', '').Trim() }
    return (($lines -join ' ') -replace '\s+', ' ')
}

# Een kindproces met stderr-uitvoer mag de test niet stoppen: PowerShell maakt van stderr een fout zodra de
# foutvoorkeur Stop is.
function Invoke-ChildProcess {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [hashtable] $Environment = @{},
        [string] $PathPrefix
    )

    $saved = @{}
    foreach ($name in @($Environment.Keys) + 'PATH') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        foreach ($name in $Environment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $Environment[$name])
        }
        if ($PathPrefix) {
            [Environment]::SetEnvironmentVariable('PATH', "$PathPrefix;$($saved['PATH'])")
        }
        $output = @(& $FilePath @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
        return [pscustomobject]@{ ExitCode = $exitCode; Output = $output; Text = (ConvertTo-FlatText -Text ($output -join "`n")) }
    }
    finally {
        $ErrorActionPreference = $previous
        foreach ($name in $saved.Keys) {
            [Environment]::SetEnvironmentVariable($name, $saved[$name])
        }
    }
}

function Invoke-ChildPwsh {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [hashtable] $Environment = @{},
        [string] $PathPrefix
    )

    $pwshPath = (Get-Process -Id $PID).Path
    return Invoke-ChildProcess -FilePath $pwshPath -Arguments (@('-NoProfile') + $Arguments) -Environment $Environment -PathPrefix $PathPrefix
}

function Assert-Refused {
    param(
        [Parameter(Mandatory)] [object] $Run,
        [Parameter(Mandatory)] [string] $Pattern,
        [Parameter(Mandatory)] [string] $Message
    )

    Assert-True ($Run.ExitCode -ne 0 -and $Run.Text -match $Pattern) "$Message (exitcode $($Run.ExitCode), uitvoer: $($Run.Text))"
}

function Get-ScriptAst {
    param([Parameter(Mandatory)] [string] $Path)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) {
        throw "Het script $Path is niet te lezen: $($errors[0].Message)"
    }
    return $ast
}

Invoke-ImageTest -Name 'Scripts: wat met dot-sourcing wordt geladen heeft geen param-blok en geen variabele met de naam van een parameter' -Action {
    $files = @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'build') -Filter '*.ps1' -File) +
        @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'build\vm') -Filter '*.ps1' -File) +
        @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'tools') -Filter '*.ps1' -File)
    Assert-True ($files.Count -ge 12) 'de scripts van de build, de VM en de tools zijn gevonden'

    $byName = @{}
    $asts = @{}
    foreach ($file in $files) {
        $byName[$file.Name] = $file
        $asts[$file.Name] = Get-ScriptAst -Path $file.FullName
    }

    $loaded = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $files) {
        $dots = $asts[$file.Name].FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot
            }, $true)
        foreach ($dot in $dots) {
            $match = [regex]::Match($dot.Extent.Text, "'([A-Za-z0-9._\\-]+\.ps1)'")
            Assert-True $match.Success "de dot-source in $($file.Name) noemt een script: $($dot.Extent.Text)"
            $leaf = Split-Path -Leaf $match.Groups[1].Value
            Assert-True $byName.ContainsKey($leaf) "$($file.Name) laadt $leaf en dat bestaat"
            [void] $loaded.Add($leaf)
        }
    }
    Assert-True ($loaded.Count -ge 5) 'er worden bibliotheken geladen'

    $parameterNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($file in $files) {
        $block = $asts[$file.Name].ParamBlock
        if ($null -ne $block) {
            foreach ($parameter in $block.Parameters) { [void] $parameterNames.Add($parameter.Name.VariablePath.UserPath) }
        }
    }
    Assert-True ($parameterNames.Count -ge 15) 'de scripts met een param-blok zijn gevonden'

    foreach ($leaf in $loaded) {
        Assert-True ($null -eq $asts[$leaf].ParamBlock) "$leaf wordt geladen met dot-sourcing en heeft daarom geen param-blok: dat wist de variabelen van de aanroeper"
        $assignments = $asts[$leaf].FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left -is [System.Management.Automation.Language.VariableExpressionAst]
            }, $true)
        foreach ($assignment in $assignments) {
            $inFunction = $false
            for ($parent = $assignment.Parent; $null -ne $parent; $parent = $parent.Parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true; break }
            }
            $path = $assignment.Left.VariablePath
            if (-not $inFunction -or $path.IsScript) {
                Assert-True (-not $parameterNames.Contains($path.UserPath)) "$leaf zet `$$($path.UserPath) en een script heeft een parameter met die naam"
            }
        }
    }
}

Invoke-ImageTest -Name 'Scripts: Invoke-ImageBuild.ps1 draait als eigen proces en weigert wat niet klopt' -Action {
    if ($null -eq (Get-Command git -ErrorAction SilentlyContinue)) {
        'SKIP: git ontbreekt op deze machine.' | Out-Host
        return
    }
    $workspace = New-TestWorkspace
    try {
        $repo = Join-Path $workspace 'repo'
        New-Item -ItemType Directory -Path (Join-Path $repo 'image') -Force | Out-Null
        foreach ($folder in 'bicep', 'build', 'config', 'packs', 'payload', 'policy', 'schemas', 'tools') {
            $source = Join-Path $imageRoot $folder
            if (Test-Path -LiteralPath $source) {
                Copy-Item -LiteralPath $source -Destination (Join-Path $repo "image\$folder") -Recurse
            }
        }

        # Bicep zelf is getest in Test-BuildBicep.ps1. Hier staat een nep-bicep op het pad, zodat het script zonder Bicep draait.
        $shims = Join-Path $workspace 'shims'
        New-Item -ItemType Directory -Path $shims | Out-Null
        [IO.File]::WriteAllText((Join-Path $shims 'bicep.cmd'), "@echo off`r`necho {}>`"%~4`"`r`nexit /b 0`r`n")

        # Een vaste, onschuldige identiteit voor de testcommit (gereserveerd domein, RFC 2606).
        $testMail = 'test' + '@' + 'example.com'
        $git = { param([string[]] $GitArguments) Invoke-ChildProcess -FilePath 'git' -Arguments (@('-c', 'commit.gpgsign=false', '-C', $repo) + $GitArguments) }
        foreach ($step in @(
                @('init', '-q'),
                @('config', 'core.autocrlf', 'false'),
                @('config', 'user.email', $testMail),
                @('config', 'user.name', 'RISE test'),
                @('add', '-A'),
                @('commit', '-q', '-m', 'test'))) {
            $answer = & $git $step
            Assert-Equal 0 $answer.ExitCode "git $($step[0]) slaagt: $($answer.Text)"
        }
        $head = ((& $git @('rev-parse', 'HEAD')).Output -join '').Trim()
        Assert-True ($head -match '^[0-9a-f]{40}$') 'de testrepository heeft een commit'

        $script = Join-Path $repo 'image\build\Invoke-ImageBuild.ps1'
        $work = Join-Path $workspace 'work'
        $common = @('-File', $script, '-Config', 'image/config/rise-test.json', '-Repository', 'tinodo/rise', '-RunId', '1234567890', '-WorkDirectory', $work)

        $run = Invoke-ChildPwsh -Arguments ($common + @('-CommitSha', $head, '-PreflightOnly')) -PathPrefix $shims
        Assert-Equal 0 $run.ExitCode "de controles zonder Azure slagen: $($run.Text)"
        Assert-True ($run.Text -match 'Configuratie: rise-test\.json') 'de configuratie is gelezen'
        Assert-True ($run.Text -match 'Pakket rise-testapp voldoet aan de toets') 'het pakket is getoetst'
        Assert-True ($run.Text -match 'Manifest: [1-9][0-9]* bestanden') 'het manifest heeft bestanden'
        Assert-True ($run.Text -match 'Parameters gecontroleerd voor resource group rg-riseproof-image-1234567890') 'de parameters zijn gemaakt'
        Assert-True ($run.Text -match 'De controles zonder Azure zijn geslaagd') 'het script meldt dat het klaar is'
        Assert-True (-not (Test-Path -LiteralPath $work)) 'de werkmap is opgeruimd'

        $other = ('b' * 40)
        $run = Invoke-ChildPwsh -Arguments ($common + @('-CommitSha', $other, '-PreflightOnly')) -PathPrefix $shims
        Assert-Refused -Run $run -Pattern 'niet de commit van de run' -Message 'een andere commit dan de uitgecheckte wordt geweigerd'

        $run = Invoke-ChildPwsh -Arguments ($common + @('-PreflightOnly')) -PathPrefix $shims
        Assert-Refused -Run $run -Pattern 'volledige commit-SHA' -Message 'zonder commit wordt het geweigerd'

        $run = Invoke-ChildPwsh -Arguments ($common + @('-CommitSha', $head, '-Ref', 'refs/heads/andere')) -PathPrefix $shims
        Assert-Refused -Run $run -Pattern 'alleen vanaf de hoofdbranch' -Message 'een andere branch dan main draait de Azure-stappen niet'

        [IO.File]::WriteAllText((Join-Path $repo 'image\build\zwerf.txt'), "niet in de commit`n")
        $run = Invoke-ChildPwsh -Arguments ($common + @('-CommitSha', $head, '-PreflightOnly')) -PathPrefix $shims
        Assert-Refused -Run $run -Pattern 'niet schoon' -Message 'een werkmap met losse bestanden wordt geweigerd'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Scripts: Invoke-ImageCleanup.ps1 draait als eigen proces en geeft elke az-aanroep het abonnement mee' -Action {
    $workspace = New-TestWorkspace
    try {
        $shims = Join-Path $workspace 'shims'
        New-Item -ItemType Directory -Path $shims | Out-Null
        $calls = Join-Path $shims 'calls.txt'
        $lines = @(
            '@echo off',
            'echo %* >>"%~dp0calls.txt"',
            'if /i "%~1"=="group" if /i "%~2"=="exists" goto exists',
            'if /i "%~1"=="group" if /i "%~2"=="list" goto list',
            'exit /b 1',
            ':exists',
            'echo false',
            'exit /b 0',
            ':list',
            'echo [] ',
            'exit /b 0')
        [IO.File]::WriteAllText((Join-Path $shims 'az.cmd'), (($lines -join "`r`n") + "`r`n"))
        $script = Join-Path $imageRoot 'build\Invoke-ImageCleanup.ps1'
        $environment = @{ AZURE_SUBSCRIPTION_ID = $subscription; GITHUB_STEP_SUMMARY = $null }

        $run = Invoke-ChildPwsh -Arguments @('-File', $script, '-Mode', 'Run', '-RunId', '1234567890') -Environment $environment -PathPrefix $shims
        Assert-Equal 0 $run.ExitCode "het opruimen van een run zonder resources slaagt: $($run.Text)"
        Assert-True ($run.Text -match 'rg-riseproof-image-1234567890 bestond niet') 'het script meldt dat er niets was op te ruimen'

        $run = Invoke-ChildPwsh -Arguments @('-File', $script, '-Mode', 'Leftovers', '-OlderThanHours', '0') -Environment $environment -PathPrefix $shims
        Assert-Equal 0 $run.ExitCode "de herstelrun zonder resources slaagt: $($run.Text)"

        $recorded = @(Get-Content -LiteralPath $calls)
        Assert-True ($recorded.Count -ge 3) 'het nep-az is aangeroepen'
        foreach ($line in $recorded) {
            Assert-True ($line -match "--subscription $subscription") "elke aanroep heeft --subscription: $line"
            Assert-True ($line -match '--only-show-errors') "elke aanroep heeft --only-show-errors: $line"
            Assert-True ($line -notmatch '\b(login|account)\b') "er is geen login of account-aanroep: $line"
        }

        $run = Invoke-ChildPwsh -Arguments @('-File', $script, '-Mode', 'Run', '-RunId', '1234567890') -Environment @{ AZURE_SUBSCRIPTION_ID = $null } -PathPrefix $shims
        Assert-Refused -Run $run -Pattern 'AZURE_SUBSCRIPTION_ID' -Message 'zonder abonnement geen enkele az-aanroep'

        $run = Invoke-ChildPwsh -Arguments @('-File', $script, '-Mode', 'Verwijder') -Environment $environment -PathPrefix $shims
        Assert-True ($run.ExitCode -ne 0) 'een onbekende modus wordt geweigerd'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Write-TestSummary
