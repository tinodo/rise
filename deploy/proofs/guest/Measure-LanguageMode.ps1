# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, after the VM was restarted, on its
# own (one Run Command per VM, deleted afterwards). It answers one question with facts: what does PowerShell allow here,
# and what happens when a script is started in the ways that matter for RISE. It is the measurement behind the language
# mode of a RISE image with an enforced allow list: scripts that the list does not allow run in Constrained Language Mode.
#
# Part one tries a few constructs, each inside its own try, and reports `ok` or `refused-` and the first 50 characters of
# the error: so every refused method call or type has a short reason in the summary of the proof. Part two starts a new
# powershell.exe in three ways (a fresh session, an unsigned script with -File, and the RISE probe with -File and with the
# call operator) and reports exit code and sizes: -File runs a script dot-sourced, and PowerShell refuses to dot-source a
# script that the policy trusts into a session in another language mode (measured on 2026.12.5: exit code 1, no output).
# It writes one small script to C:\Windows\Temp (and, when the Run Command handler started this script, one next to it) and deletes
# it again; it never reads the registration token. It also reports how long the VM has been up (uptime).
# The output is a list of facts `rise.<name>=<value>`: the pipeline reads those lines and nothing else.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param([string] $Name, [string] $Value)
    Write-Output ('rise.' + $Name + '=' + $Value)
}

function Get-ShortText {
    param([AllowNull()] [string] $Text, [int] $Max)

    $line = (([string] $Text) -split "`r?`n" | Where-Object { $_ -match '\S' } | Select-Object -First 1)
    if (-not $line) {
        return 'none'
    }
    $line = ([string] $line) -replace '[^A-Za-z0-9._-]', '-'
    return ($line -replace ('^(.{1,' + $Max + '}).*$'), '$1')
}

function Invoke-Child {
    param([string[]] $Arguments)

    $errorFile = Join-Path $env:SystemRoot 'Temp\rise-clm-child-error.txt'
    $result = @{ Summary = 'unknown'; ErrorText = 'none'; Output = '' }
    try {
        $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $text = (& $shell @Arguments 2> $errorFile | Out-String)
        $exit = [string] $LASTEXITCODE
        $failure = [string] (Get-Content -LiteralPath $errorFile -Raw -ErrorAction SilentlyContinue)
        $result.Output = $text -replace '^\s+|\s+$', ''
        $result.Summary = 'exit' + $exit + '-out' + ([string] $text.Length) + '-err' + ([string] $failure.Length)
        $result.ErrorText = Get-ShortText -Text $failure -Max 55
    }
    catch {
        $result.Summary = 'error-' + (Get-ShortText -Text ([string] $_.Exception.Message) -Max 45)
    }
    finally {
        Remove-Item -LiteralPath $errorFile -Force -ErrorAction SilentlyContinue
    }
    return $result
}

Write-Fact 'clmthis' ([string] $ExecutionContext.SessionState.LanguageMode)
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

$constructs = [ordered]@{
    clmstrmethod = { 'abc'.ToUpper() }
    clmdatemethod = { (Get-Date).AddDays(1) }
    clmregexstatic = { [regex]::Escape('a.b') }
    clmenvstatic = { [System.Environment]::MachineName }
    clmfilestatic = { [System.IO.File]::Exists('C:\Windows') }
    clmprocstatic = { [System.Diagnostics.Process]::GetCurrentProcess() }
    clmnewobject = { New-Object -TypeName System.Net.Sockets.TcpClient }
    clmaddtype = { Add-Type -TypeDefinition 'public class RiseClmProbe { }' }
}
foreach ($name in $constructs.Keys) {
    try {
        $null = & $constructs[$name]
        Write-Fact $name 'ok'
    }
    catch {
        Write-Fact $name ('refused-' + (Get-ShortText -Text ([string] $_.Exception.Message) -Max 50))
    }
}

$fresh = Invoke-Child -Arguments @('-NoProfile', '-Command', '$ExecutionContext.SessionState.LanguageMode')
$freshMode = $fresh.Output
if ($freshMode -cnotmatch '^(FullLanguage|ConstrainedLanguage|RestrictedLanguage|NoLanguage)$') {
    $freshMode = 'unknown'
}
Write-Fact 'clmfresh' $freshMode

$unsigned = Join-Path $env:SystemRoot 'Temp\rise-clm-unsigned.ps1'
try {
    Set-Content -LiteralPath $unsigned -Value "Write-Output 'rise-clm-unsigned-ok'" -Encoding ASCII
    $viaFile = Invoke-Child -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $unsigned)
    Write-Fact 'clmfileown' $viaFile.Summary
    if ($viaFile.ErrorText -ne 'none') {
        Write-Fact 'clmfileownerr' $viaFile.ErrorText
    }
}
catch {
    Write-Fact 'clmfileown' ('error-' + (Get-ShortText -Text ([string] $_.Exception.Message) -Max 45))
}
finally {
    Remove-Item -LiteralPath $unsigned -Force -ErrorAction SilentlyContinue
}

# The same two starts for an own script that sits next to this one, in the folder of the Run Command handler: that is where the
# handler puts every script it starts (with -File, like the registration). Only when this script was started by the handler.
$handlerFolder = ''
if ($PSScriptRoot) {
    $handlerFolder = [string] $PSScriptRoot
}
if ($handlerFolder -like '*\Packages\Plugins\*') {
    $tiny = Join-Path $handlerFolder 'rise-clm-tiny.ps1'
    try {
        Set-Content -LiteralPath $tiny -Value "Write-Output 'rise-clm-tiny-ok'" -Encoding ASCII
        $viaHandlerFile = Invoke-Child -Arguments @('-NoProfile', '-ExecutionPolicy', 'Unrestricted', '-File', $tiny)
        Write-Fact 'clmfilehandler' $viaHandlerFile.Summary
        if ($viaHandlerFile.ErrorText -ne 'none') {
            Write-Fact 'clmfilehandlererr' $viaHandlerFile.ErrorText
        }
        $viaHandlerCall = Invoke-Child -Arguments @('-NoProfile', '-ExecutionPolicy', 'Unrestricted', '-Command', ("& '" + $tiny + "'"))
        Write-Fact 'clmcallhandler' $viaHandlerCall.Summary
    }
    catch {
        Write-Fact 'clmfilehandler' ('error-' + (Get-ShortText -Text ([string] $_.Exception.Message) -Max 45))
    }
    finally {
        Remove-Item -LiteralPath $tiny -Force -ErrorAction SilentlyContinue
    }
}

$probe = Join-Path $env:SystemDrive 'RISE\probe.ps1'
if (Test-Path -LiteralPath $probe -PathType Leaf) {
    $probeFile = Invoke-Child -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probe)
    Write-Fact 'clmfileprobe' $probeFile.Summary
    if ($probeFile.ErrorText -ne 'none') {
        Write-Fact 'clmfileprobeerr' $probeFile.ErrorText
    }
    $probeCall = Invoke-Child -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ("& '" + $probe + "'"))
    Write-Fact 'clmcallprobe' $probeCall.Summary
    if ($probeCall.ErrorText -ne 'none') {
        Write-Fact 'clmcallprobeerr' $probeCall.ErrorText
    }
}
else {
    Write-Fact 'clmfileprobe' 'none'
}
exit 0
