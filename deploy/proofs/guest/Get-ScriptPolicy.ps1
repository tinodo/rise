# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16, at the end of the run on a host whose registration
# Run Command was refused ('Cannot dot-source this command because it was defined in a different language mode': PowerShell compares the
# language mode of the script FILE, which the system policy decides per file, with the language mode of the session). It asks PowerShell
# itself what the system policy says: the mode of the system (SystemPolicy.GetSystemLockdownPolicy) and, for every script file that the Run
# Command handler left in its Downloads folder, the mode of that file (SystemPolicy.GetLockdownPolicy: None, Audit or Enforce), next to
# the verdict for this script itself (which started fine) and for a small own script that it writes next to itself. In run 51910559200
# (read while the file of the refused Run Command was still there) the system said Enforce and every file, the refused one too, said
# Audit. It also counts the events of Code Integrity (3076, 3077, 3089) and of AppLocker for scripts (8028, 8029, 8037, 8038) whose text
# names one of our Run Command scripts, with the names that they mention.
# It reads, except for the small script that it writes and deletes again, and needs no token.
#
# Not written for Constrained Language Mode: it calls .NET methods, like Measure-LanguageMode.ps1. The output is a list of facts
# `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
param(
    [string] $DownloadsPattern = 'C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows\*\Downloads',

    [ValidateRange(1, 16)]
    [int] $MaxFiles = 10
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param([string] $Name, [string] $Value)
    Write-Output ('rise.' + $Name + '=' + $Value)
}

function Get-ShortName {
    param([string] $Text, [int] $Max)
    $clean = ([string] $Text) -replace '[^A-Za-z0-9._-]', '_'
    if ($clean.Length -gt $Max) {
        $clean = $clean.Substring(0, $Max)
    }
    return $clean
}

function Get-PolicyMode {
    # The verdict of PowerShell for a script file (or, without a path, for the whole system): None, Audit or Enforce, or a short error.
    param([string] $Path)
    try {
        if ($Path) {
            return [string] [System.Management.Automation.Security.SystemPolicy]::GetLockdownPolicy($Path, $null)
        }
        return [string] [System.Management.Automation.Security.SystemPolicy]::GetSystemLockdownPolicy()
    }
    catch {
        try {
            $flags = [System.Reflection.BindingFlags] 'Public,NonPublic,Static'
            $policyType = [psobject].Assembly.GetType('System.Management.Automation.Security.SystemPolicy')
            if ($Path) {
                return [string] $policyType.GetMethod('GetLockdownPolicy', $flags).Invoke($null, @($Path, $null))
            }
            return [string] $policyType.GetMethod('GetSystemLockdownPolicy', $flags).Invoke($null, @())
        }
        catch {
            return 'error'
        }
    }
}

Write-Fact 'langmode' ([string] $ExecutionContext.SessionState.LanguageMode)
Write-Fact 'syspol' (Get-PolicyMode -Path '')
if ($PSCommandPath) {
    Write-Fact 'selfpol' (Get-PolicyMode -Path $PSCommandPath)
}

# A small unsigned script of our own, in the same folder as this one: the verdict for a script that is known to start.
$tiny = $null
if ($PSScriptRoot) {
    $tiny = Join-Path $PSScriptRoot 'rise-tiny.ps1'
    try {
        Set-Content -LiteralPath $tiny -Value "Write-Output 'rise-tiny-ok'" -Encoding ASCII
        Write-Fact 'tinypol' (Get-PolicyMode -Path $tiny)
    }
    catch {
        Write-Fact 'tinypol' 'none'
    }
    finally {
        Remove-Item -LiteralPath $tiny -Force -ErrorAction SilentlyContinue
    }
}

# The script files that the Run Command handler left: name, size and verdict, the newest first.
$files = @(Get-ChildItem -Path ($DownloadsPattern + '\Script_*.ps1') -File -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTime -Descending | Select-Object -First $MaxFiles)
Write-Fact 'files' ([string] $files.Count)
$letters = @('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p')
for ($index = 0; $index -lt $files.Count -and $index -lt $letters.Count; $index++) {
    $file = $files[$index]
    $leaf = $file.Name -replace '^Script_rise-avd-', '' -replace '_0\.ps1$', ''
    Write-Fact ('sp' + $letters[$index]) ((Get-ShortName -Text $leaf -Max 30) + '-' + [string] $file.Length + '-' + (Get-PolicyMode -Path $file.FullName))
}

# The events that name one of our Run Command scripts: how many per kind, and which scripts.
$logs = @(
    @{ Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Ids = @(3076, 3077, 3089); Names = @('cia', 'cib', 'cic') },
    @{ Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Ids = @(8028, 8029, 8037, 8038); Names = @('ala', 'alb', 'alc', 'ald') }
)
$seen = @{}
foreach ($entry in $logs) {
    for ($position = 0; $position -lt $entry.Ids.Count; $position++) {
        $count = 0
        try {
            $events = @(Get-WinEvent -FilterHashtable @{ LogName = $entry.Log; Id = $entry.Ids[$position] } -MaxEvents 3000 -ErrorAction SilentlyContinue)
            foreach ($event in $events) {
                $text = [string] $event.Message
                $found = [regex]::Matches($text, 'Script_rise-avd-([A-Za-z0-9-]+)_0\.ps1')
                if ($found.Count -gt 0) {
                    $count++
                    foreach ($match in $found) {
                        $key = $match.Groups[1].Value
                        if ($seen.ContainsKey($key)) { $seen[$key]++ } else { $seen[$key] = 1 }
                    }
                }
            }
        }
        catch {
            $null = $_
        }
        Write-Fact $entry.Names[$position] ([string] $count)
    }
}
if ($seen.Count -gt 0) {
    $top = @($seen.GetEnumerator() | Sort-Object -Property Value -Descending | Select-Object -First 4 | ForEach-Object { (Get-ShortName -Text $_.Key -Max 14) + '.' + [string] $_.Value })
    Write-Fact 'evnames' (($top -join '-'))
}
exit 0
