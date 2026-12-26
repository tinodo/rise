# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16, on a host where an earlier Run Command ended
# without a single fact in its output (the script never ran). It reads what the Run Command handler itself wrote down: the files
# it left (names and sizes), the start of its stdout and stderr files, the starts of powershell.exe for a script file (time, script name
# and options, and of its parameters only the names and the lengths of their values) and the lines of its logs that name one of our
# Run Commands or an error. It changes nothing and needs no token.
#
# Written to run in Constrained Language Mode: only cmdlets, operators, casts and property reads. Every line it prints is cut
# to a short ASCII text; the pipeline masks it again and shows nothing of another form.
#
# The output of a managed Run Command is cut to its last 4 KB, so the lines that matter most come last: the files, the start of the
# stdout and stderr files, the lines of the logs, and at the end the starts of powershell.exe, oldest first (script name and the
# options in front of it, never the parameters).
param(
    [string] $LogRoot = 'C:\WindowsAzure\Logs\Plugins',

    [string] $PackageRoot = 'C:\Packages\Plugins',

    [ValidateRange(1, 20)]
    [int] $MaxLogLines = 10,

    [ValidateRange(1, 30)]
    [int] $MaxStartLines = 16
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Format-Text {
    param([string] $Text, [int] $Max)
    $clean = ($Text -replace '[^A-Za-z0-9 ._:\\/=,;()\[\]|-]', '_') -replace '\s+', ' '
    $clean = $clean -replace '[A-Za-z0-9+/=_-]{40,}', '<long>'
    return ($clean -replace ('^(.{1,' + $Max + '}).*$'), '$1')
}

$directories = @()
foreach ($root in @($LogRoot, $PackageRoot)) {
    if (Test-Path -LiteralPath $root) {
        $directories += @(Get-ChildItem -LiteralPath $root -Directory -Filter 'Microsoft.CPlat.Core.RunCommand*' -ErrorAction SilentlyContinue)
    }
}
Write-Output ('RISE-HANDLER-LOG dirs=' + [string] @($directories).Count)

$logFiles = @()
$outputFiles = @()
foreach ($directory in $directories) {
    $files = @(Get-ChildItem -LiteralPath $directory.FullName -Recurse -File -ErrorAction SilentlyContinue | Sort-Object -Property LastWriteTime -Descending)
    foreach ($file in @($files | Select-Object -First 4)) {
        $relative = $file.FullName -replace '^.*Microsoft\.CPlat\.Core\.', ''
        Write-Output ('f ' + [string] $file.Length + ' ' + (Format-Text $relative 80))
    }
    $logFiles += @($files | Where-Object { $_.Name -match '\.log$' } | Select-Object -First 2)
    $outputFiles += @($files | Where-Object { $_.Name -match '^(stdout|stderr)' } | Select-Object -First 3)
}

foreach ($file in @($outputFiles | Select-Object -First 4)) {
    $first = @(Get-Content -LiteralPath $file.FullName -TotalCount 2 -ErrorAction SilentlyContinue)
    Write-Output ('o ' + (Format-Text $file.Name 12) + ' ' + (Format-Text ($first -join ' | ') 110))
}

$wanted = @()
foreach ($file in $logFiles) {
    $tail = @(Get-Content -LiteralPath $file.FullName -Tail 400 -ErrorAction SilentlyContinue)
    $wanted += @($tail | Where-Object { $_ -match 'rise-avd|rror|ail|xception|enied|ecrypt|ertificate|imeout|Cannot' } | Select-Object -Last 6)
}
foreach ($line in @($wanted | Select-Object -Last $MaxLogLines)) {
    Write-Output ('l ' + (Format-Text $line 120))
}

# Did the handler start powershell.exe at all, and when? The classic log of Windows PowerShell has an event 400 for every start of the
# engine, with the command line of the host application: only what comes before the first .ps1 is used (the part after it can hold
# parameters, and a registration token is one). The time is in seconds after the start of Windows.
$bootedAt = $null
try {
    $bootedAt = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
}
catch {
    $null = $_
}
$starts = @(Get-WinEvent -FilterHashtable @{ LogName = 'Windows PowerShell'; Id = 400 } -MaxEvents 600 -ErrorAction SilentlyContinue)
$found = @()
foreach ($start in $starts) {
    if ($found.Count -ge $MaxStartLines) {
        break
    }
    if ([string] $start.Message -match 'HostApplication=(?<host>[^\r\n]*?\.ps1)(?<rest>[^\r\n]*)') {
        $hostText = [string] $Matches['host']
        $restText = [string] $Matches['rest']
        $leaf = $hostText -replace '^.*[\\/]', ''
        # The measuring Run Command of the pipeline starts a small script of its own every few seconds: those starts are no news.
        if ($leaf -match '^rise-tiny\.ps1') {
            continue
        }
        $options = ($hostText -replace '^.*?powershell\.exe', '') -replace '\s+\S*\.ps1$', ''
        # Of the parameters only their names and the lengths of their values: how the handler passes a parameter, never what it holds.
        $words = @($restText -split '\s+' | Where-Object { $_ })
        $argText = ''
        for ($position = 0; $position -lt $words.Count -and $position -lt 8; $position++) {
            if ($words[$position] -match '^-[A-Za-z]{2,30}$') {
                $valueLength = 0
                if ($position + 1 -lt $words.Count -and $words[$position + 1] -notmatch '^-[A-Za-z]') {
                    $valueLength = $words[$position + 1].Length
                }
                $argText += ' ' + $words[$position] + '(' + [string] $valueLength + ')'
            }
        }
        $since = ''
        if ($null -ne $bootedAt) {
            $since = '+' + [string] [int] (New-TimeSpan -Start $bootedAt -End $start.TimeCreated).TotalSeconds + ' s '
        }
        $found += ('p ' + $since + (Format-Text $leaf 48) + ' ' + (Format-Text $options 50) + $(if ($argText) { ' args' + (Format-Text $argText 40) } else { '' }))
    }
}
# The events come newest first; the summary reads them oldest first.
if ($found.Count -gt 0) {
    foreach ($index in ($found.Count - 1)..0) {
        Write-Output $found[$index]
    }
}
exit 0
