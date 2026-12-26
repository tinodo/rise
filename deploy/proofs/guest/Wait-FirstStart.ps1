# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16 (input agent_install image).
# The order of the engine on a hardened image is: first start, restart, proof from the boot canary, registration
# (register-host.ps1 of the image refuses to register before the restart). This script is the first step: it waits until
# the first start of the image is over and says how it ended. It changes nothing and needs no token.
#
# Written to run in Constrained Language Mode, like Register-ViaImage.ps1: only cmdlets, operators, casts and property reads.
# A test parses this file and fails on anything else, and runs it in a constrained session. The output is a list of facts
# `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
param(
    [string] $RiseRoot = 'C:\RISE',

    [ValidateRange(0, 60)]
    [int] $FirstStartMinutes = 12
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param([string] $Name, [string] $Value)
    Write-Output ('rise.' + $Name + '=' + $Value)
}

# The language mode that this Run Command got: FullLanguage, or ConstrainedLanguage under an enforced allow list.
Write-Fact 'langmode' $ExecutionContext.SessionState.LanguageMode

$failed = $false
try {
    if (-not (Test-Path -LiteralPath $RiseRoot)) {
        throw 'NoRiseImage'
    }

    $firstBoot = 'timeout'
    $first = $null
    $statePath = Join-Path $RiseRoot 'state\first-boot.json'
    $deadline = (Get-Date) + (New-TimeSpan -Minutes $FirstStartMinutes)
    while ($firstBoot -eq 'timeout' -and (Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $statePath -PathType Leaf) {
            try {
                $first = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                $result = [string] $first.result
                if ($result -ceq 'success' -or $result -ceq 'failed') {
                    $firstBoot = $result
                }
            }
            catch {
                # A file that is being written: try again.
                $null = $_
            }
        }
        if ($firstBoot -eq 'timeout') {
            Start-Sleep -Seconds 10
        }
    }
    Write-Fact 'firstboot' $firstBoot

    # How long the VM has been up: after the restart of the pipeline this says how soon the Run Command was answered. Not fatal.
    try {
        $bootedAt = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        $uptime = [int] (New-TimeSpan -Start $bootedAt -End (Get-Date)).TotalSeconds
        if ($uptime -ge 0 -and $uptime -lt 100000000) {
            Write-Fact 'uptime' ([string] $uptime)
        }
    }
    catch {
        $null = $_
    }
    if ($null -ne $first -and $firstBoot -ne 'timeout') {
        # How long the first start took, and how many parts of the policy still wait for a restart. A missing field is no problem.
        try {
            $started = ($first | Select-Object -Property startedTime).startedTime
            $finished = ($first | Select-Object -Property finishedTime).finishedTime
            if ($started -and $finished) {
                $seconds = [int] (New-TimeSpan -Start ([datetime] $started) -End ([datetime] $finished)).TotalSeconds
                if ($seconds -ge 0 -and $seconds -lt 100000) {
                    Write-Fact 'firstseconds' ([string] $seconds)
                }
            }
            $pending = @(($first | Select-Object -Property pending).pending | Where-Object { $_ })
            Write-Fact 'firstpending' ([string] $pending.Count)
        }
        catch {
            $null = $_
        }
    }
    if ($firstBoot -cne 'success') {
        throw 'FirstStartNotDone'
    }
    Write-Fact 'result' 'ok'
}
catch {
    # Only a short name reaches the output: the text of an exception can hold a path or a URL.
    $name = [string] $_.Exception.Message
    if ($name -notmatch '^[A-Za-z]{3,40}$') {
        $name = 'Unexpected'
    }
    Write-Fact 'error' $name
    $failed = $true
}
if ($failed) {
    exit 1
}
exit 0
