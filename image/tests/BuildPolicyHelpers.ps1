Set-StrictMode -Version Latest

# Gedeeld door Test-BuildPolicy.vm.ps1 en Live-BuildPolicy.vm.ps1: een nagemaakte build-VM in een tijdelijke map
# (C:\RISE, C:\RISE-build en de map van de shell), de haken voor Build-Policy.ps1 en de controle van het contract met
# apply-profile.ps1. Alleen functies; dit bestand voert niets uit. Windows PowerShell 5.1.
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

$script:BuildPolicyImageRoot = Get-ImageRoot
$script:BuildPolicyScript = Join-Path $script:BuildPolicyImageRoot 'build\vm\Build-Policy.ps1'
$script:ApplyProfileScript = Join-Path $script:BuildPolicyImageRoot 'payload\scripts\apply-profile.ps1'

# Het woord waarmee platform-signers.json een ondertekenaar als vastgesteld telt (zie RiseAppControlPolicy.psm1). De regels met paden houden hun paden (veld paths), zoals in het echte bestand.
function Write-ResolvedPlatformSigners {
    param([Parameter(Mandatory)] [string] $Path)
    $word = 'vastgesteld'
    $ids = 'azure-guest-agent', 'azure-extension-handlers', 'avd-agent', 'avd-boot-loader', 'avd-sxs-network-stack', 'avd-geneva-agent'
    $paths = @{
        'azure-guest-agent' = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*', '%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe')
        'azure-extension-handlers' = @('%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe')
    }
    $entries = @()
    $index = 0
    foreach ($id in $ids) {
        $index++
        $entry = [ordered]@{
            id = $id
            onderdeel = $id
            status = ($word + ': test')
            signer = [ordered]@{
                name = ('Test CA ' + $index)
                publisher = ('Test Uitgever ' + $index)
                certRoot = [ordered]@{ type = 'TBS'; value = ([string] $index * 64) }
                files = @([ordered]@{ fileName = ('test' + $index + '.exe'); minimumFileVersion = '1.0.0.0' })
            }
        }
        if ($paths.ContainsKey($id)) { $entry['paths'] = $paths[$id] }
        $entries += $entry
    }
    $json = [ordered]@{ schemaVersion = 1; entries = $entries } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.Encoding]::ASCII)
}

# Het echte platform-signers.json met elk onderdeel op 'niet vastgesteld' (de toestand van voor de auditronde), met de paden erin: de tests van een weigering en van een waarschuwing gebruiken dat,
# want het echte bestand heeft alles vastgesteld of gedekt.
function Write-UnresolvedPlatformSigners {
    param([Parameter(Mandatory)] [string] $Path)
    $document = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json
    foreach ($entry in $document.entries) { $entry.status = 'niet vastgesteld; test' }
    [System.IO.File]::WriteAllText($Path, ($document | ConvertTo-Json -Depth 10), [System.Text.Encoding]::ASCII)
}

# Een build-VM in een tijdelijke map: de RISE-scripts en -modules (de echte, met de testbewaking van New-RuntimeLib),
# de echte bronnen van image/policy, de beschrijving van rise-testapp, een nepshell en de configuratie.
# -ConfigMode: audit of enforced; leeg laat de sectie appControl weg. -ResolveSigners vult platform-signers.json met vastgestelde testondertekenaars; -RealSigners laat het echte bestand
# (alles vastgesteld of gedekt) staan; zonder een van beide staat elk onderdeel op 'niet vastgesteld' (de toestand van voor de auditronde, voor de tests van een weigering en een waarschuwing).
function New-BuildPolicyEnvironment {
    param(
        [string] $ConfigMode = 'audit',
        [switch] $ResolveSigners,
        [switch] $RealSigners,
        [string] $Workspace,
        [string] $DenyBase,
        [string] $AllowList,
        [string[]] $Accessibility = @(),
        [switch] $NoVendor
    )
    if (-not $Workspace) { $Workspace = New-RuntimeWorkspace }
    $imageRoot = $script:BuildPolicyImageRoot
    $root = Join-Path $Workspace 'RISE'
    $build = Join-Path $Workspace 'RISE-build'
    $shell = Join-Path $Workspace 'Shell'
    $lib = Join-Path $root 'bin\lib'
    foreach ($directory in $lib, $shell, $build, (Join-Path $root 'packs\rise-testapp'), (Join-Path $root 'state')) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload\scripts') -Filter '*.ps1' -File)) {
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $root 'bin')
    }
    Copy-Item -LiteralPath (Join-Path $imageRoot 'payload\probe.ps1') -Destination (Join-Path $root 'probe.ps1')
    New-RuntimeLib -Path $lib
    Copy-Item -LiteralPath (Join-Path $imageRoot 'policy') -Destination (Join-Path $build 'policy') -Recurse
    Copy-Item -LiteralPath (Join-Path $imageRoot 'packs\rise-testapp\pack.json') -Destination (Join-Path $root 'packs\rise-testapp\pack.json')
    [System.IO.File]::WriteAllText((Join-Path $shell 'RiseShell.exe'), 'nep-shell', [System.Text.Encoding]::ASCII)
    New-Item -ItemType Directory -Path (Join-Path $root 'bin') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $root 'bin\RiseLaunchHelper.exe'), 'nep-helper', [System.Text.Encoding]::ASCII)
    # De installatiebestanden van de AVD-agent en de boot loader (stap vendor): nepbestanden met de bestandsnamen van de echte MSI's.
    if (-not $NoVendor) {
        New-Item -ItemType Directory -Path (Join-Path $root 'vendor') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $root 'vendor\Microsoft.RDInfra.RDAgent.Installer-x64-1.0.16170.300.msi'), 'nep-agent-msi', [System.Text.Encoding]::ASCII)
        [System.IO.File]::WriteAllText((Join-Path $root 'vendor\Microsoft.RDInfra.RDAgentBootLoader.Installer-x64-1.0.11388.1600.msi'), 'nep-bootloader-msi', [System.Text.Encoding]::ASCII)
    }

    $config = [System.IO.File]::ReadAllText((Join-Path $imageRoot 'config\rise-test.json'))
    if ($ConfigMode -eq '') { $config = [regex]::Replace($config, '"appControl"\s*:\s*\{[^}]*\}\s*,', '') }
    else { $config = $config.Replace('"mode": "audit"', ('"mode": "' + $ConfigMode + '"')) }
    # Een modus per beleid (appControl.denyBase en appControl.allowList) en het plafond van de toegankelijkheid (accessibility.allowed).
    if ($DenyBase -or $AllowList) {
        $extra = ''
        if ($DenyBase) { $extra += ', "denyBase": "' + $DenyBase + '"' }
        if ($AllowList) { $extra += ', "allowList": "' + $AllowList + '"' }
        $config = [regex]::Replace($config, '("appControl"\s*:\s*\{\s*"mode"\s*:\s*"[a-z]+")', ('${1}' + $extra))
    }
    if (@($Accessibility).Count -gt 0) {
        $listText = (@($Accessibility | ForEach-Object { '"' + $_ + '"' })) -join ', '
        $config = [regex]::Replace($config, '("edge"\s*:\s*\{[^}]*\}\s*,)', ('${1}' + "`n  " + '"accessibility": { "allowed": [' + $listText + '] },'))
    }
    [System.IO.File]::WriteAllText((Join-Path $build 'config.json'), $config, [System.Text.Encoding]::ASCII)
    if ($ResolveSigners) { Write-ResolvedPlatformSigners -Path (Join-Path $build 'policy\appcontrol\platform-signers.json') }
    elseif (-not $RealSigners) { Write-UnresolvedPlatformSigners -Path (Join-Path $build 'policy\appcontrol\platform-signers.json') }

    return [pscustomobject]@{
        Workspace = $Workspace
        Root = $root
        BuildRoot = $build
        Shell = $shell
        Lib = $lib
        Policy = (Join-Path $root 'policy')
        ShellExe = (Join-Path $shell 'RiseShell.exe')
    }
}

# Haken voor Build-Policy.ps1 zonder ConfigCI: een compiler die een kort nepbestand schrijft en een scan die hashregels
# maakt. PackSources zegt per installatiemap welke bestanden een regel krijgen (standaard testapp.exe).
function New-BuildPolicyHooks {
    $state = @{
        Compiled = (New-Object System.Collections.Generic.List[string])
        Scans = (New-Object System.Collections.Generic.List[string])
        PackSources = @{ 'C:\Program Files\RISE Testapp' = @('testapp.exe') }
        FailCompile = $false
        WritableFolders = @()
        FolderScans = 0
        LogCalls = (New-Object System.Collections.Generic.List[string])
        LogSize = 67108864
        FailLog = $false
        # De controle van de schrijfrechten op de platformpaden (stap 4b): schoon, tenzij de test Violations of Incomplete zet.
        PlatformCalls = (New-Object System.Collections.Generic.List[string])
        PlatformViolations = @()
        PlatformIncomplete = $false
    }
    $folderScanner = {
        $state.FolderScans++
        return $state.WritableFolders
    }.GetNewClosure()
    $platformChecker = {
        param($Paths)
        $entries = @()
        $first = $true
        foreach ($path in @($Paths)) {
            [void] $state.PlatformCalls.Add([string] $path.Id + '|' + [string] $path.Pattern)
            $violations = @()
            if ($first) { $violations = @($state.PlatformViolations) }
            $entries += [pscustomobject]@{
                Id = [string] $path.Id
                Pattern = [string] $path.Pattern
                Folders = 3
                Files = 2
                Reparse = 0
                Complete = (-not ($first -and $state.PlatformIncomplete))
                Violations = [string[]] $violations
                Warnings = [string[]] @()
            }
            $first = $false
        }
        $count = 0
        foreach ($entry in $entries) { $count += @($entry.Violations).Count }
        $isComplete = (@($entries | Where-Object { -not $_.Complete }).Count -eq 0)
        return [pscustomobject]@{ Ok = ($count -eq 0 -and $isComplete); Complete = $isComplete; Entries = $entries }
    }.GetNewClosure()
    # Het zetten van de grootte van het logboek van Code Integrity (wevtutil): de nep geeft de teruggelezen grootte terug.
    $logResizer = {
        param($LogName, $MaxBytes)
        [void] $state.LogCalls.Add($LogName + '|' + $MaxBytes)
        if ($state.FailLog) { throw 'wevtutil mislukt (nep)' }
        return $state.LogSize
    }.GetNewClosure()
    $compiler = {
        param($XmlPath, $CipPath)
        if ($state.FailCompile) { throw 'compileren mislukt (nep)' }
        [void] $state.Compiled.Add([System.IO.Path]::GetFileName($XmlPath))
        [System.IO.File]::WriteAllText($CipPath, ('nep-cip ' + [System.IO.Path]::GetFileName($XmlPath)), [System.Text.Encoding]::ASCII)
    }.GetNewClosure()
    $scanner = {
        param($Kind, $Files, $Directory)
        [void] $state.Scans.Add($Kind)
        $hashes = @()
        if ($Kind -eq 'rise') {
            foreach ($file in $Files) {
                $hashes += [pscustomobject]@{
                    Name = ([System.IO.Path]::GetFileName($file) + ' Hash Sha256')
                    Hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
                    Source = [System.IO.Path]::GetFileName($file)
                }
            }
        }
        else {
            $index = 0
            foreach ($source in @($state.PackSources[$Directory])) {
                $index++
                $hashes += [pscustomobject]@{ Name = ($source + ' Hash Sha256'); Hash = ([string] $index * 64); Source = $source }
            }
        }
        return (New-RiseCiInventory -Hashes $hashes)
    }.GetNewClosure()
    return [pscustomobject]@{ State = $state; Compiler = $compiler; Scanner = $scanner; FolderScanner = $folderScanner; LogResizer = $logResizer; PlatformPathChecker = $platformChecker }
}

# Draait Build-Policy.ps1 met de omgeving en de haken. Geeft de afsluitcode en de uitvoer terug.
function Invoke-BuildPolicyScript {
    param(
        [Parameter(Mandatory)] $Environment,
        $Hooks,
        [switch] $Apply,
        [string] $Mode,
        [switch] $RealTools
    )
    $arguments = @{
        Root = $Environment.Root
        BuildRoot = $Environment.BuildRoot
        ShellDirectory = $Environment.Shell
        LibPath = $Environment.Lib
        AllowSkeleton = $true
    }
    # De controle van de schrijfrechten op de platformpaden leest de echte map WindowsAzure van de machine; ook met de echte gereedschappen vervangt de test hem door de nep (de live toets Live-PlatformPaths meet ze echt).
    $platformChecker = $null
    if ($null -ne $Hooks -and $null -ne $Hooks.PSObject.Properties['PlatformPathChecker']) { $platformChecker = $Hooks.PlatformPathChecker }
    if ($null -eq $platformChecker) { $platformChecker = (New-BuildPolicyHooks).PlatformPathChecker }
    $arguments['PlatformPathChecker'] = $platformChecker
    if (-not $RealTools) {
        if ($null -eq $Hooks) { $Hooks = New-BuildPolicyHooks }
        $arguments['Compiler'] = $Hooks.Compiler
        $arguments['Scanner'] = $Hooks.Scanner
        $arguments['FolderScanner'] = $Hooks.FolderScanner
        $arguments['LogResizer'] = $Hooks.LogResizer
    }
    elseif ($null -ne $Hooks) {
        if ($null -ne $Hooks.Scanner) { $arguments['Scanner'] = $Hooks.Scanner }
    }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($Mode) { $arguments['AppControlMode'] = $Mode }
    $global:LASTEXITCODE = 0
    $output = & $script:BuildPolicyScript @arguments
    $code = [int] $global:LASTEXITCODE
    $lines = @($output | ForEach-Object { [string] $_ })
    return [pscustomobject]@{ Exit = $code; Lines = $lines; Text = ($lines -join "`n") }
}

# Het contract met de eerste start: apply-profile.ps1 in plan-modus leest de boom van Build-Policy.ps1 met de echte
# modules en een profiel dat het plafond kiest. Alle haken van de machine zijn vervangen; er verandert niets.
function Invoke-ApplyProfilePlan {
    param([Parameter(Mandatory)] $Environment)
    $profile = Join-Path $Environment.Root 'state\profile.json'
    # Het plafond komt uit rise-test.json; het voorbeeldprofiel (exam.example.nl) moet binnen dat plafond blijven.
    $sample = [System.IO.File]::ReadAllText((Join-Path $script:BuildPolicyImageRoot 'examples\profile.sample.json'))
    $ceilingSite = [string] @((ConvertFrom-Json ([System.IO.File]::ReadAllText((Join-Path $script:BuildPolicyImageRoot 'config\rise-test.json')))).edge.allowedSites)[0]
    [System.IO.File]::WriteAllText($profile, $sample.Replace('exam.example.nl', $ceilingSite), [System.Text.Encoding]::ASCII)
    $arguments = @{
        Root = $Environment.Root
        LibPath = $Environment.Lib
        GroupPolicyRoot = (Join-Path $Environment.Workspace 'GroupPolicy')
        GroupPolicyUsersRoot = (Join-Path $Environment.Workspace 'GroupPolicyUsers')
        ActivePolicyDirectory = (Join-Path $Environment.Workspace 'CiActive')
        ShellPath = $Environment.ShellExe
        ShellHash = ('c' * 64)
        Resolver = { param($HostName) return '192.0.2.10' }
        PathTester = { param($Path, $Type) return $true }
        PolicyRefresh = { return 0 }
        AppLockerRunner = { param($Action, $Arguments) return 'ok' }
        FirewallApplier = { param($Plan) }
    }
    $global:LASTEXITCODE = 0
    $output = & $script:ApplyProfileScript @arguments
    $code = [int] $global:LASTEXITCODE
    $lines = @($output | ForEach-Object { [string] $_ })
    return [pscustomobject]@{ Exit = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Remove-Environment {
    param($Environment)
    if (Get-Command Set-RiseRoot -ErrorAction SilentlyContinue) { Set-RiseRoot -Path 'C:\RISE' }
    Remove-RuntimeWorkspace -Path $Environment.Workspace
}

function Get-FileSnapshot {
    # Naam, grootte en tijd van elk bestand en de namen van de mappen. De tijd van een map telt niet mee: NTFS werkt hem
    # met vertraging bij.
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -Force)
    return @($items | ForEach-Object {
            if ($_.PSIsContainer) { $_.FullName.Substring($Path.Length) + '|dir' }
            else { $_.FullName.Substring($Path.Length) + '|' + [string] $_.Length + '|' + [string] $_.LastWriteTimeUtc.Ticks }
        })
}
