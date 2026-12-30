Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$imageRoot = Get-ImageRoot
$repositoryRoot = Get-RepositoryRoot

# Publieke GUID's van Microsoft die geen Azure-ID's zijn staan in policy\public-guids.txt.
# De publicatiescan van de repository leest dezelfde lijst (--allow-guid-file).
$allowedGuids = @(
    Get-Content -LiteralPath (Join-Path $imageRoot 'policy\public-guids.txt') |
        ForEach-Object { $_.Trim().ToLowerInvariant() } |
        Where-Object { $_ -and -not $_.StartsWith('#') }
)

$textExtensions = @(
    '.md', '.json', '.ps1', '.psm1', '.psd1', '.xml', '.yml', '.yaml',
    '.bicep', '.bicepparam', '.cs', '.txt', '.html', '.css', '.csv'
)
$forbiddenExtensions = @(
    '.exe', '.dll', '.msi', '.msix', '.zip', '.cab', '.cip', '.pol',
    '.vhd', '.vhdx', '.iso', '.pfx', '.cer', '.p12', '.snk'
)

function Get-ImageFiles {
    return @(
        Get-ChildItem -LiteralPath $imageRoot -Recurse -File |
            Where-Object { $_.FullName -notmatch '\\tests\\fixtures\\' }
    )
}

function Get-TextFiles {
    return @(
        Get-ImageFiles |
            Where-Object { $textExtensions -contains $_.Extension.ToLowerInvariant() }
    )
}

Invoke-ImageTest -Name 'Geen binaire bestanden en geen grote bestanden in image/' -Action {
    foreach ($file in Get-ImageFiles) {
        Assert-True ($forbiddenExtensions -notcontains $file.Extension.ToLowerInvariant()) `
            "binair bestand hoort niet in de repository: $($file.Name)"
        Assert-True ($file.Length -lt 1MB) "bestand is te groot: $($file.Name)"
    }
}

Invoke-ImageTest -Name 'Geen echte ID''s, persoonlijke paden, adressen of geheimen' -Action {
    $guidPattern = '(?<![0-9A-Fa-f-])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?![0-9A-Fa-f-])'
    $secretPatterns = @(
        ('-----BEG' + 'IN [A-Z ]*PRIVATE KEY-----'),
        ('Account' + 'Key='),
        ('SharedAccess' + 'Signature='),
        ('client' + '_secret'),
        ('(?i)pass' + 'word\s*[:=]\s*[''"][^''"\s]{6,}[''"]')
    )
    $personalPath = '[A-Za-z]:\\Users\\(?!Public\b|Default\b)'
    $emailPattern = '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}'

    foreach ($file in Get-TextFiles) {
        if ($file.FullName -eq $PSCommandPath) { continue }
        $text = Get-Content -LiteralPath $file.FullName -Raw
        if ([string]::IsNullOrEmpty($text)) { continue }

        foreach ($match in [regex]::Matches($text, $guidPattern)) {
            $value = $match.Value.ToLowerInvariant()
            $synthetic = $value -match '^00000000-0000-0000-0000-0{9}[0-9]{3}$'
            $zero = $value -eq '00000000-0000-0000-0000-000000000000'
            $allowed = $allowedGuids -contains $value
            Assert-True ($synthetic -or $zero -or $allowed) `
                "mogelijk een echt ID in $($file.Name): $value"
        }

        foreach ($match in [regex]::Matches($text, '(?<![0-9A-Fa-f])[0-9A-Fa-f]{32}(?![0-9A-Fa-f])')) {
            throw "mogelijk een GUID zonder streepjes in $($file.Name)"
        }

        Assert-True (-not [regex]::IsMatch($text, $personalPath)) "persoonlijk pad in $($file.Name)"
        Assert-True (-not [regex]::IsMatch($text, '/home/[a-z]|/Users/[A-Za-z]')) "persoonlijk pad in $($file.Name)"

        foreach ($pattern in $secretPatterns) {
            Assert-True (-not [regex]::IsMatch($text, $pattern)) "mogelijk een geheim in $($file.Name)"
        }

        if ($file.Extension -ne '.yml' -and $file.Extension -ne '.yaml') {
            foreach ($match in [regex]::Matches($text, $emailPattern)) {
                $address = $match.Value.ToLowerInvariant()
                Assert-True ($address -match '@(example\.(nl|com|org)|users\.noreply\.github\.com)$') `
                    "e-mailadres in $($file.Name): $address"
            }
        }
    }
}

Invoke-ImageTest -Name 'Lijst met publieke GUID''s: alleen geldige regels' -Action {
    Assert-True ($allowedGuids.Count -ge 1) 'de lijst is niet leeg'
    foreach ($value in $allowedGuids) {
        Assert-True ($value -match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') `
            "geen GUID: $value"
    }
}

Invoke-ImageTest -Name 'Geen mappen of bestanden die de publicatiescan overslaat' -Action {
    $excludedDirectories = @('bin', 'obj', '.vs', 'testresults', 'scratch', 'node_modules', '__pycache__')
    foreach ($directory in (Get-ChildItem -LiteralPath $imageRoot -Recurse -Directory)) {
        Assert-True ($excludedDirectories -notcontains $directory.Name.ToLowerInvariant()) `
            "de publicatiescan slaat deze map over: $($directory.Name)"
    }
    $excludedPatterns = @('*.user', '*.suo', '*.log', '*.nupkg', '*.pdb', '*.jsonl', '*-report.json', '*-ledger*')
    foreach ($file in (Get-ImageFiles)) {
        foreach ($pattern in $excludedPatterns) {
            Assert-True ($file.Name -notlike $pattern) `
                "de publicatiescan slaat dit bestand over: $($file.Name)"
        }
    }
}

Invoke-ImageTest -Name 'JSON-bestanden zijn geldige JSON' -Action {
    foreach ($file in (Get-ImageFiles | Where-Object { $_.Extension -eq '.json' })) {
        $null = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
    }
}

Invoke-ImageTest -Name 'Scripts voor de VM en de pakketten: alleen ASCII, geldige syntaxis, geen syntaxis van PowerShell 7' -Action {
    $scripts = @()
    foreach ($folder in @('payload', 'packs')) {
        $scripts += @(
            Get-ChildItem -LiteralPath (Join-Path $imageRoot $folder) -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Extension -in '.ps1', '.psm1', '.psd1', '.cs' }
        )
    }
    foreach ($file in $scripts) {
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        foreach ($byte in $bytes) {
            if ($byte -gt 127) {
                throw "$($file.Name) bevat een teken buiten ASCII; Windows PowerShell 5.1 leest dat verkeerd."
            }
        }
        if ($file.Extension -eq '.cs') { continue }
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            $file.FullName, [ref] $tokens, [ref] $errors)
        Assert-True ($errors.Count -eq 0) "syntaxisfout in $($file.Name): $($errors | Select-Object -First 1)"

        $sevenOnly = @(
            $ast.FindAll({
                    param($node)
                    $name = $node.GetType().Name
                    if ($name -eq 'TernaryExpressionAst' -or $name -eq 'PipelineChainAst') {
                        return $true
                    }
                    if ($name -eq 'ForEachStatementAst') {
                        return ($node.Flags.ToString() -match 'Parallel')
                    }
                    return $false
                }, $true)
        )
        Assert-True ($sevenOnly.Count -eq 0) "syntaxis van PowerShell 7 in $($file.Name)"
        foreach ($token in $tokens) {
            Assert-True ($token.Text -notin '??', '??=', '?.', '?[') `
                "operator van PowerShell 7 in $($file.Name): $($token.Text)"
        }
    }
}

Invoke-ImageTest -Name 'Workflows van het image: vaste versies, goedkeuring en concurrency' -Action {
    $workflowDirectory = Join-Path $repositoryRoot '.github\workflows'
    $workflows = @(
        Get-ChildItem -LiteralPath $workflowDirectory -Filter 'image-*.yml' -File -ErrorAction SilentlyContinue
    )
    Assert-True ($workflows.Count -ge 1) 'minstens een workflow van het image'
    foreach ($workflow in $workflows) {
        $text = Get-Content -LiteralPath $workflow.FullName -Raw
        foreach ($line in ($text -split "`n")) {
            if ($line -match '^\s*-?\s*uses:\s*(\S+)') {
                Assert-True ($Matches[1] -match '@[0-9a-f]{40}$') `
                    "$($workflow.Name): actie niet vastgezet op een commit: $($Matches[1])"
            }
        }
        $usesAzure = $text -match '(?m)^\s*id-token:\s*write' -or
            $text -match '(?m)^\s*environment:\s*azure-proof'
        if ($usesAzure) {
            # De enige afwijking: het onderhoud (image-maintenance.yml) leest de environment uit de repositoryvariabele RISE_MAINTENANCE_ENVIRONMENT en valt terug op azure-proof.
            $environmentFromVariable = "(?m)^\s*environment:\s*\`$\{\{ vars\.RISE_MAINTENANCE_ENVIRONMENT \|\| 'azure-proof' \}\}\s*$"
            Assert-True ($text -match '(?m)^\s*environment:\s*azure-proof\s*$' -or ($workflow.Name -eq 'image-maintenance.yml' -and $text -match $environmentFromVariable)) `
                "$($workflow.Name): een Azure-job hoort in de environment azure-proof"
            Assert-True ($text -match '(?m)^\s*group:\s*rise-azure\s*$') `
                "$($workflow.Name): concurrency group rise-azure ontbreekt"
            Assert-True ($text -match '(?m)^\s*cancel-in-progress:\s*false\s*$') `
                "$($workflow.Name): cancel-in-progress moet false zijn"
        }
        else {
            Assert-True ($text -match '(?m)^#\s*Deze workflow raakt Azure nooit\.') `
                "$($workflow.Name): zonder Azure hoort dat bovenaan te staan"
        }
    }
}

Invoke-ImageTest -Name 'Live tests: elke live test begint met de controle op de wegwerp-runner' -Action {
    $liveRoot = Join-Path $imageRoot 'tests\live'
    $liveTests = @(
        Get-ChildItem -LiteralPath $liveRoot -Filter 'Live-*.ps1' -File -ErrorAction SilentlyContinue
    )
    foreach ($file in $liveTests) {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            $file.FullName, [ref] $tokens, [ref] $errors)
        Assert-True ($errors.Count -eq 0) "syntaxisfout in $($file.Name)"
        $guardSeen = $false
        $checked = $false
        foreach ($statement in @($ast.EndBlock.Statements)) {
            $text = $statement.Extent.Text.Trim()
            if ($text -match '^\.\s+.*LiveGuard\.ps1') {
                $guardSeen = $true
                continue
            }
            if ($text -match '^Set-StrictMode\b' -or
                $text -match '^\$ErrorActionPreference\s*=' -or
                $text -match '^\.\s+.*TestHelpers\.ps1') {
                continue
            }
            Assert-True ($guardSeen -and $text -match '^Assert-LiveEnvironment\b') `
                "$($file.Name): de eerste stap moet LiveGuard.ps1 laden en Assert-LiveEnvironment aanroepen"
            $checked = $true
            break
        }
        Assert-True $checked "$($file.Name): ontbrekende controle Assert-LiveEnvironment"
    }
}

Invoke-ImageTest -Name 'Live tests weigeren te draaien zonder de wegwerp-runner' -Action {
    $previous = $env:RISE_LIVE_TESTS
    $env:RISE_LIVE_TESTS = $null
    try {
        $pwshPath = (Get-Process -Id $PID).Path
        $previousPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = @(
            & $pwshPath -NoProfile -File (Join-Path $PSScriptRoot 'Run-LiveTests.ps1') 2>&1 |
                ForEach-Object { $_.ToString() }
        )
        $exitCode = [int] $global:LASTEXITCODE
        $ErrorActionPreference = $previousPreference
    }
    finally {
        $env:RISE_LIVE_TESTS = $previous
    }
    Assert-True ($exitCode -ne 0) 'Run-LiveTests moet falen zonder RISE_LIVE_TESTS'
    Assert-True ((($output -join "`n") -match 'Weigert een live test')) 'de foutmelding noemt de reden'
}

Write-TestSummary
