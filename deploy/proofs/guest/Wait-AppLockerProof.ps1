# Runs inside a RISE image VM, as SYSTEM, through a managed Run Command of proof P-16 (input agent_install image), right after the
# restart that follows the first start. The order of the engine on a hardened image is: first start, restart, proof from the boot
# canary, registration. The canary of the image proves in this boot that AppLocker refuses a student (state\enforcement.json,
# phase boot, state blocked, for this start of Windows); register-host.ps1 refuses to register without that proof (exit code 3).
# This script is the wait for that proof, made by the engine instead of by register-host.ps1: it needs no token, changes nothing
# and ends when the proof is there, when the canary says that it will not come (never, error) or when the time is up.
#
# While it waits it also measures what a new powershell.exe gets, every few seconds, and says only when that changes. Run Commands
# that were started in the first minutes after a restart ended in 'Cannot dot-source this command because it was defined in a
# different language mode' (run 51881202959): the handler starts every script with -File, which dot-sources it, and PowerShell
# refuses that when the session and the script are in another language mode. A Run Command that is already running is not
# affected, so this one, started as early as the VM allows, sees the whole period. Per sample: the language mode of a fresh session,
# what -File does with a small own script that sits next to this one (in the folder of the Run Command handler, like the registration
# script), what the call operator does with it when -File fails, and the state of the service Application Identity.
#
# Written to run in Constrained Language Mode, like Register-ViaImage.ps1: only cmdlets, operators, casts and property reads. A test
# parses this file and fails on anything else, and runs it in a constrained session. The output is a list of facts
# `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
param(
    [string] $RiseRoot = 'C:\RISE',

    [ValidateRange(0, 1800)]
    [int] $WaitSeconds = 600,

    [ValidateRange(1, 60)]
    [int] $IntervalSeconds = 10,

    [ValidateSet('yes', 'no')]
    [string] $Sample = 'yes'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param([string] $Name, [string] $Value)
    Write-Output ('rise.' + $Name + '=' + $Value)
}

function Get-BootSeconds {
    # Seconds since the start of Windows, or -1.
    try {
        $bootedAt = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        $seconds = [int] (New-TimeSpan -Start $bootedAt -End (Get-Date)).TotalSeconds
        if ($seconds -ge 0 -and $seconds -lt 100000000) {
            return $seconds
        }
    }
    catch {
        $null = $_
    }
    return -1
}

$script:ProofState = ''
$script:ProofAfter = ''
$script:ProofRepair = ''
function Get-ProofCode {
    # The proof of the canary for this start of Windows, in the words of Test-RiseEnforcementProven of the image: proven (phase boot,
    # state blocked, boot time within five seconds of this one), never and error (final for this boot), pending (not yet, or a record
    # of another boot) and absent (no file). Also leaves the state name, the seconds until the first block and the repair step.
    $script:ProofState = ''
    $script:ProofAfter = ''
    $script:ProofRepair = ''
    $path = Join-Path $RiseRoot 'state\enforcement.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return 'absent'
    }
    try {
        $content = Get-Content -LiteralPath $path -Raw
        $record = $content | ConvertFrom-Json
        $phase = [string] ($record | Select-Object -Property phase).phase
        $state = [string] ($record | Select-Object -Property state).state
        # The boot time is read from the text: a newer PowerShell turns a date in a JSON file into a date in another time zone.
        if ($content -notmatch '"bootTime"\s*:\s*"(?<time>[0-9TZ:.+-]{10,40})"') {
            return 'pending'
        }
        $recorded = [datetime] $Matches['time']
        $bootedAt = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime
        $difference = (New-TimeSpan -Start $bootedAt -End $recorded).TotalSeconds
        if ($difference -lt 0) {
            $difference = 0 - $difference
        }
        if ($state -match '^[a-z]{3,12}$') {
            $script:ProofState = $state
        }
        $after = [string] ($record | Select-Object -Property blockedAfterSeconds).blockedAfterSeconds
        if ($after -match '^[0-9]{1,6}$') {
            $script:ProofAfter = $after
        }
        $repair = [string] ($record | Select-Object -Property repairedBy).repairedBy
        if ($repair -match '^[a-z-]{3,30}$') {
            $script:ProofRepair = $repair
        }
        if ($difference -gt 5 -or $phase -cne 'boot') {
            return 'pending'
        }
        if ($state -ceq 'blocked') {
            return 'proven'
        }
        if ($state -ceq 'never') {
            return 'never'
        }
        if ($state -ceq 'error') {
            return 'error'
        }
        return 'pending'
    }
    catch {
        # A file that is being written, or one that is not what it should be: not a proof yet.
        $null = $_
        return 'pending'
    }
}

Write-Fact 'langmode' $ExecutionContext.SessionState.LanguageMode
$failed = $false
$tiny = ''
try {
    if (-not (Test-Path -LiteralPath $RiseRoot)) {
        throw 'NoRiseImage'
    }
    $started = Get-Date
    $startUptime = Get-BootSeconds
    if ($startUptime -ge 0) {
        Write-Fact 'uptime' ([string] $startUptime)
    }

    # An image from before the registration gate (2026.12.5 and older) has no proof to wait for.
    $registerScript = Join-Path $RiseRoot 'bin\register-host.ps1'
    $gate = $false
    if (Test-Path -LiteralPath $registerScript -PathType Leaf) {
        $gate = [bool] (Select-String -LiteralPath $registerScript -Pattern 'EnforcementWaitSeconds' -Quiet)
    }
    Write-Fact 'gate' $(if ($gate) { 'yes' } else { 'no' })

    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $tinyFolder = Join-Path $env:SystemRoot 'Temp'
    if ($PSScriptRoot -like '*\Packages\Plugins\*') {
        $tinyFolder = [string] $PSScriptRoot
    }
    $tiny = Join-Path $tinyFolder 'rise-tiny.ps1'
    $sampling = $false
    if ($gate -and $Sample -eq 'yes') {
        try {
            Set-Content -LiteralPath $tiny -Value "Write-Output 'rise-tiny-ok'" -Encoding ASCII
            $sampling = $true
        }
        catch {
            Write-Fact 'sampling' 'no'
        }
    }

    $timeline = @()
    $changes = 0
    $samples = 0
    $last = ''
    $proof = 'skipped'
    if ($gate) {
        $deadline = (Get-Date) + (New-TimeSpan -Seconds $WaitSeconds)
        $proof = Get-ProofCode
        $final = $false
        while (-not $final) {
            if ($sampling) {
                $fresh = 'u'
                try {
                    $text = (& $shell -NoProfile -NonInteractive -Command '$ExecutionContext.SessionState.LanguageMode' 2>&1 | Out-String) -replace '^\s+|\s+$', ''
                    if ($text -ceq 'FullLanguage') { $fresh = 'F' }
                    elseif ($text -ceq 'ConstrainedLanguage') { $fresh = 'C' }
                    elseif ($text -ceq 'RestrictedLanguage') { $fresh = 'R' }
                    elseif ($text -ceq 'NoLanguage') { $fresh = 'N' }
                    else { $fresh = 'x' }
                }
                catch {
                    $fresh = 'e'
                }
                $viaFile = '-'
                try {
                    $text = (& $shell -NoProfile -NonInteractive -ExecutionPolicy Unrestricted -File $tiny 2>&1 | Out-String)
                    $exitFile = $LASTEXITCODE
                    if ($text -match 'rise-tiny-ok') { $viaFile = 'ok' }
                    elseif ($text -match 'different language mode') { $viaFile = 'dot' }
                    else { $viaFile = 'x' + [string] $exitFile }
                }
                catch {
                    $viaFile = 'e'
                }
                $viaCall = '-'
                if ($viaFile -ne 'ok') {
                    try {
                        $text = (& $shell -NoProfile -NonInteractive -ExecutionPolicy Unrestricted -Command ("& '" + $tiny + "'") 2>&1 | Out-String)
                        $exitCall = $LASTEXITCODE
                        if ($text -match 'rise-tiny-ok') { $viaCall = 'ok' } else { $viaCall = 'x' + [string] $exitCall }
                    }
                    catch {
                        $viaCall = 'e'
                    }
                }
                $service = 'u'
                try {
                    $status = [string] (Get-Service -Name 'AppIDSvc' -ErrorAction Stop).Status
                    if ($status -ceq 'Running') { $service = 'R' }
                    elseif ($status -ceq 'Stopped') { $service = 'S' }
                    else { $service = 'O' }
                }
                catch {
                    $service = 'u'
                }
                $samples++
                $tuple = $fresh + '-' + $viaFile + '-' + $viaCall + '-' + $service
                if ($tuple -cne $last) {
                    $last = $tuple
                    $changes++
                    if ($timeline.Count -lt 16) {
                        $timeline += ([string] (Get-BootSeconds) + '-' + $tuple)
                    }
                }
            }
            if ($proof -cne 'pending' -and $proof -cne 'absent') {
                $final = $true
            }
            elseif ((Get-Date) -ge $deadline) {
                $final = $true
            }
            else {
                Start-Sleep -Seconds $IntervalSeconds
                $proof = Get-ProofCode
            }
        }
    }
    Write-Fact 'proof' $proof
    Write-Fact 'proofwait' ([string] [int] (New-TimeSpan -Start $started -End (Get-Date)).TotalSeconds)
    $endUptime = Get-BootSeconds
    if ($endUptime -ge 0) {
        Write-Fact 'proofat' ([string] $endUptime)
    }
    if ($script:ProofState) {
        Write-Fact 'proofstate' $script:ProofState
    }
    if ($script:ProofAfter) {
        Write-Fact 'proofafter' $script:ProofAfter
    }
    if ($script:ProofRepair) {
        Write-Fact 'proofrepair' $script:ProofRepair
    }
    if ($sampling) {
        Write-Fact 'tlsamples' ([string] $samples)
        Write-Fact 'tlchanges' ([string] $changes)
        $letters = @('a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm', 'n', 'o', 'p')
        for ($index = 0; $index -lt $timeline.Count; $index++) {
            Write-Fact ('tl' + $letters[$index]) $timeline[$index]
        }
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
finally {
    if ($tiny -and (Test-Path -LiteralPath $tiny)) {
        Remove-Item -LiteralPath $tiny -Force -ErrorAction SilentlyContinue
    }
}
if ($failed) {
    exit 1
}
exit 0
