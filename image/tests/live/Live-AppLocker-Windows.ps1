Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot '..\AppLockerEvalHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub: de AppLocker-uitzonderingen voor de map Windows (policy\applocker\applocker.json).
# 1. Welke mappen onder %WINDIR% kunnen gewone gebruikers beschrijven? (alleen ACL's lezen, volledige scan)
# 2. Staat elk hulpprogramma uit applocker.json op de runner, en noemt het bestand zelf dezelfde originele bestandsnaam?
# 3. Een kopie van een toegestaan programma in een beschrijfbare map onder Windows: start dat voor een student? (Test-AppLockerPolicy
#    leest en zet niets; de kopieen worden gemaakt en weer verwijderd.)
# De uitkomsten staan in de log met de voorvoegsels SCAN, TOOL en E2E.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
$policyRoot = Join-Path $imageRoot 'policy'
$data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
$studentsSid = 'S-1-5-32-545'
$administrators = 'S-1-5-32-544'
$script:scan = $null

function Test-CoveredByException {
    # Valt deze map (%WINDIR%\...) onder een uitzondering op pad uit applocker.json?
    param([Parameter(Mandatory)] [string] $Relative, [Parameter(Mandatory)] [object[]] $Exceptions)
    foreach ($exception in $Exceptions) {
        $cover = ([string] $exception.path).TrimEnd('*').TrimEnd('\')
        if ($Relative -ieq $cover -or $Relative.StartsWith($cover + '\', [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

Invoke-ImageTest -Name 'Live: de mappen onder %WINDIR% waarin Users, Authenticated Users, Everyone of INTERACTIVE kunnen schrijven (alleen ACL''s lezen)' -Action {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $result = Get-RiseWritableWindowsFolders
    $script:scan = $result
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin = (New-Object System.Security.Principal.WindowsPrincipal($identity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    ('SCAN: Windows ' + [Environment]::OSVersion.Version + ', beheerder: ' + $isAdmin + ', ' + $result.Scanned + ' mappen gelezen, ' + $result.Unreadable + ' niet te lezen, ' + @($result.Folders).Count + ' beschrijfbaar, ' + [int] $watch.Elapsed.TotalSeconds + ' s') | Out-Host
    foreach ($folder in $result.Folders) { ('SCAN: beschrijfbaar | ' + $folder.Relative + ' | ' + $folder.Rights) | Out-Host }
    $exceptions = @($data.windowsFolder.pathExceptions)
    $uncovered = @($result.Folders | Where-Object { -not (Test-CoveredByException -Relative $_.Relative -Exceptions $exceptions) })
    foreach ($folder in $uncovered) { ('SCAN: NIET GEDEKT door een uitzondering | ' + $folder.Relative + ' | ' + $folder.Rights) | Out-Host }
    foreach ($exception in $exceptions) {
        $cover = ([string] $exception.path).TrimEnd('*').TrimEnd('\')
        $hit = @($result.Folders | Where-Object { $_.Relative -ieq $cover -or $_.Relative.StartsWith($cover + '\', [System.StringComparison]::OrdinalIgnoreCase) })
        $onDisk = Test-Path -LiteralPath ($cover.Replace('%WINDIR%', $env:WINDIR))
        ('SCAN: uitzondering ' + $exception.path + ' | bewijs ' + $exception.evidence + ' | map bestaat: ' + $onDisk + ' | op de runner beschrijfbaar: ' + ($hit.Count -gt 0)) | Out-Host
    }
    Assert-True ($result.Scanned -gt 1000) 'er zijn mappen gelezen'
    Assert-Equal 0 $uncovered.Count ('elke beschrijfbare map onder Windows is een uitzondering op de regel voor Windows: ' + (($uncovered | ForEach-Object { $_.Relative }) -join ', '))
}

Invoke-ImageTest -Name 'Live: de hulpprogramma''s uit applocker.json staan op de runner, met de originele bestandsnaam die het bestand zelf noemt' -Action {
    $work = New-TestWorkspace
    try {
        $wanted = @{}
        foreach ($tool in $data.toolRules.tools) { $wanted[([string] $tool.file).ToLowerInvariant()] = $true }
        $copies = @{}
        $winsxs = Join-Path $env:WINDIR 'WinSxS'
        $stack = New-Object 'System.Collections.Generic.Stack[string]'
        $stack.Push($env:WINDIR)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($stack.Count -gt 0) {
            $current = $stack.Pop()
            try {
                foreach ($file in [System.IO.Directory]::GetFiles($current)) {
                    $name = [System.IO.Path]::GetFileName($file).ToLowerInvariant()
                    if ($wanted.ContainsKey($name)) {
                        if (-not $copies.ContainsKey($name)) { $copies[$name] = New-Object System.Collections.Generic.List[string] }
                        $copies[$name].Add($file)
                    }
                }
                foreach ($child in [System.IO.Directory]::GetDirectories($current)) {
                    if (([System.IO.File]::GetAttributes($child) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                    $stack.Push($child)
                }
            }
            catch { }
        }
        ('TOOL: zoektocht naar ' + $wanted.Count + ' bestandsnamen onder ' + $env:WINDIR + ' in ' + [int] $watch.Elapsed.TotalSeconds + ' s') | Out-Host

        # Per bestandsnaam alle kopieen buiten WinSxS en hoogstens drie in WinSxS.
        $selected = New-Object System.Collections.Generic.List[string]
        $winsxsCount = @{}
        foreach ($name in $copies.Keys) {
            $inSxs = @($copies[$name] | Where-Object { $_.StartsWith($winsxs + '\', [System.StringComparison]::OrdinalIgnoreCase) })
            $outside = @($copies[$name] | Where-Object { -not $_.StartsWith($winsxs + '\', [System.StringComparison]::OrdinalIgnoreCase) })
            $winsxsCount[$name] = $inSxs.Count
            foreach ($file in $outside) { $selected.Add($file) }
            foreach ($file in @($inSxs | Select-Object -First 3)) { $selected.Add($file) }
        }
        $facts = Get-AppLockerFileFacts -Paths $selected.ToArray() -Workspace $work
        Assert-True ($null -ne $facts) 'de module AppLocker staat op de runner'
        $factByPath = @{}
        foreach ($fact in $facts) { $factByPath[$fact.Path] = $fact }

        $problems = New-Object System.Collections.Generic.List[string]
        $files = @($data.toolRules.tools | ForEach-Object { [string] $_.file } | Select-Object -Unique)
        foreach ($file in $files) {
            $name = $file.ToLowerInvariant()
            $entries = @($data.toolRules.tools | Where-Object { ([string] $_.file) -ieq $file })
            $listed = @($entries | ForEach-Object { if ($null -ne $_.PSObject.Properties['binaryName']) { ([string] $_.binaryName).ToUpperInvariant() } })
            $listedPaths = @($entries | ForEach-Object { if ($null -ne $_.PSObject.Properties['paths']) { $_.paths } } | ForEach-Object { ([string] $_).Replace('%WINDIR%', $env:WINDIR).ToLowerInvariant() })
            $evidence = ($entries | ForEach-Object { $_.evidence } | Select-Object -Unique) -join '/'
            if (-not $copies.ContainsKey($name)) {
                ('TOOL: ' + $file + ' | ontbreekt op de runner | in applocker.json: ' + ($listed -join ',') + ' | bewijs ' + $evidence) | Out-Host
                continue
            }
            $seenNames = New-Object System.Collections.Generic.List[string]
            foreach ($path in @($copies[$name] | Where-Object { $factByPath.ContainsKey($_) })) {
                $fact = $factByPath[$path]
                $binary = $fact.BinaryName.ToUpperInvariant()
                $covered = ($binary -ne '' -and ($listed -contains $binary -or $listed -contains '*')) -or ($listedPaths -contains $path.ToLowerInvariant())
                $relative = $path.Replace($env:WINDIR, '%WINDIR%')
                ('TOOL: ' + $file + ' | ' + $relative + ' | uitgever ' + $fact.Publisher + ' | product ' + $fact.Product + ' | origineel ' + $binary + ' | gedekt: ' + $covered + $(if ($fact.Error) { ' | fout ' + $fact.Error } else { '' })) | Out-Host
                if ($binary -ne '') { $seenNames.Add($binary) }
                if (-not $covered) { $problems.Add($file + ': ' + $relative + ' heeft originele naam "' + $binary + '", die niet in applocker.json staat') }
            }
            foreach ($entryName in $listed) {
                if ($entryName -ne '*' -and $seenNames -notcontains $entryName) { ('TOOL: ' + $file + ' | NIET BEVESTIGD: geen kopie op de runner met originele naam ' + $entryName + ' | bewijs ' + $evidence) | Out-Host }
            }
            if ($winsxsCount[$name] -gt 0) { ('TOOL: ' + $file + ' | kopieen in WinSxS: ' + $winsxsCount[$name]) | Out-Host }
        }
        foreach ($problem in $problems) { ('TOOL: PROBLEEM | ' + $problem) | Out-Host }
        Assert-Equal 0 $problems.Count ('elke kopie van een hulpprogramma heeft een originele naam uit applocker.json: ' + ($problems -join '; '))
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Live: een kopie van een toegestaan programma in een beschrijfbare map onder Windows start niet voor een student' -Action {
    $work = New-TestWorkspace
    $created = New-Object System.Collections.Generic.List[string]
    $createdFolders = New-Object System.Collections.Generic.List[string]
    try {
        $source = Join-Path $env:WINDIR 'System32\whoami.exe'
        Assert-True (Test-Path -LiteralPath $source -PathType Leaf) 'whoami.exe staat op de runner'
        $exceptionFolders = @($data.windowsFolder.pathExceptions | ForEach-Object { ([string] $_.path).TrimEnd('*').TrimEnd('\').Replace('%WINDIR%', $env:WINDIR) })
        $scanFolders = @()
        if ($null -ne $script:scan) { $scanFolders = @($script:scan.Folders | ForEach-Object { $_.Path }) }
        $folders = @($exceptionFolders + $scanFolders | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -Unique)
        $control = Join-Path $env:WINDIR ('rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path $control | Out-Null
        $createdFolders.Add($control)

        $targets = New-Object System.Collections.Generic.List[object]
        foreach ($folder in $folders) {
            $target = Join-Path $folder ('rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.exe')
            try {
                Copy-Item -LiteralPath $source -Destination $target -ErrorAction Stop
                $created.Add($target)
                $targets.Add([pscustomobject]@{ Label = $folder.Replace($env:WINDIR, '%WINDIR%'); Path = $target; Expected = 'Denied' })
            }
            catch {
                ('E2E: ' + $folder.Replace($env:WINDIR, '%WINDIR%') + ' | kopie niet te maken: ' + ($_.Exception.Message -replace '\s+', ' ')) | Out-Host
            }
        }
        $controlTarget = Join-Path $control 'whoami.exe'
        Copy-Item -LiteralPath $source -Destination $controlTarget
        $created.Add($controlTarget)
        $targets.Add([pscustomobject]@{ Label = '%WINDIR%\rise-live-... (een map die geen uitzondering is)'; Path = $controlTarget; Expected = 'Allowed' })
        $targets.Add([pscustomobject]@{ Label = '%WINDIR%\System32 (het origineel)'; Path = $source; Expected = 'Allowed' })

        $realPath = Join-Path $work 'real-policy.xml'
        Set-Content -LiteralPath $realPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()) -Encoding UTF8
        # Tegenproef: hetzelfde beleid zonder de uitzonderingen op pad.
        $controlRoot = Join-Path $work 'policy-copy'
        New-Item -ItemType Directory -Path (Join-Path $controlRoot 'applocker') -Force | Out-Null
        $copy = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $copy.windowsFolder.pathExceptions = @()
        Set-Content -LiteralPath (Join-Path $controlRoot 'applocker\applocker.json') -Value ($copy | ConvertTo-Json -Depth 10) -Encoding UTF8
        $controlPolicy = Join-Path $work 'control-policy.xml'
        Set-Content -LiteralPath $controlPolicy -Value (Get-RiseAppLockerXml -PolicyRoot $controlRoot -Apps @()) -Encoding UTF8

        $queries = New-Object System.Collections.Generic.List[object]
        foreach ($target in $targets) {
            $queries.Add([pscustomobject]@{ Id = 'echt|student|' + $target.Path; Xml = $realPath; User = $studentsSid; Path = $target.Path })
            $queries.Add([pscustomobject]@{ Id = 'zonder|student|' + $target.Path; Xml = $controlPolicy; User = $studentsSid; Path = $target.Path })
            $queries.Add([pscustomobject]@{ Id = 'echt|beheerder|' + $target.Path; Xml = $realPath; User = $administrators; Path = $target.Path })
        }
        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $work
        Assert-True ($null -ne $answers) 'de module AppLocker staat op de runner'
        $denied = 0
        foreach ($target in $targets) {
            $real = $answers['echt|student|' + $target.Path]
            $without = $answers['zonder|student|' + $target.Path]
            $admin = $answers['echt|beheerder|' + $target.Path]
            foreach ($answer in $real, $without, $admin) { Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $target.Label + ': ' + $(if ($null -ne $answer) { $answer.Rule } else { 'geen' })) }
            ('E2E: ' + $target.Label + ' | student: ' + $real.Decision + ' | zonder uitzonderingen op pad: ' + $without.Decision + ' | beheerder: ' + $admin.Decision) | Out-Host
            Assert-Equal 'Allowed' $admin.Decision ($target.Label + ': een beheerder mag altijd')
            if ($target.Expected -eq 'Denied') {
                Assert-True ($real.Decision -in 'Denied', 'DeniedByDefault') ($target.Label + ': de kopie mag niet starten voor een student, kreeg ' + $real.Decision)
                Assert-Equal 'Allowed' $without.Decision ($target.Label + ': zonder de uitzonderingen op pad start de kopie wel (tegenproef)')
                $denied++
            }
            else {
                Assert-Equal 'Allowed' $real.Decision ($target.Label + ': mag wel starten voor een student')
            }
        }
        ('E2E: ' + $denied + ' mappen onder Windows waarin een kopie voor een student wordt geweigerd') | Out-Host
        Assert-True ($denied -ge 5) 'er zijn kopieen in beschrijfbare mappen getoetst'
    }
    finally {
        foreach ($file in $created) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        foreach ($folder in $createdFolders) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
        Remove-TestWorkspace -Path $work
    }
    $left = @($created | Where-Object { Test-Path -LiteralPath $_ })
    Assert-Equal 0 $left.Count 'alle proefkopieen zijn verwijderd'
}

Write-TestSummary
