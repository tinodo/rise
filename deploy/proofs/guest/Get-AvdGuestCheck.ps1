# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, after the VM was
# restarted. It answers two questions with facts: did the VM really start again (boot time), and what
# do the AVD services and the outbound connections look like. It reads, it changes nothing, and it
# prints nothing but the facts at the end of this file: the pipeline reads those lines and nothing else.
# It never reads the registration token: it asks the registry only whether the agent is registered.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-Fact {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Value
    )

    # Straight to standard output, so that a fact never ends up in the return value of a function.
    [Console]::Out.WriteLine(('rise.{0}={1}' -f $Name, $Value))
}

function Get-ServiceFact {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if ($null -eq $service) {
        return 'Missing'
    }
    return [string] $service.Status
}

function Test-Tcp443 {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($Name, 443)
        return ($task.Wait(8000) -and $client.Connected)
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

try {
    $system = Get-CimInstance -ClassName Win32_OperatingSystem
    $boot = $system.LastBootUpTime.ToUniversalTime()
    Write-Fact -Name 'boottime' -Value ([string] [DateTimeOffset]::new($boot).ToUnixTimeSeconds())
    Write-Fact -Name 'uptime' -Value ([string] [int] ([DateTime]::UtcNow - $boot).TotalSeconds)
}
catch {
    Write-Fact -Name 'boottime' -Value 'unknown'
}

Write-Fact -Name 'bootloader' -Value (Get-ServiceFact -Name 'RDAgentBootLoader')
Write-Fact -Name 'rdagent' -Value (Get-ServiceFact -Name 'RdAgent')
Write-Fact -Name 'termservice' -Value (Get-ServiceFact -Name 'TermService')
Write-Fact -Name 'guestagent' -Value (Get-ServiceFact -Name 'WindowsAzureGuestAgent')

$registered = 'unknown'
try {
    $key = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\RDInfraAgent' -Name 'IsRegistered' -ErrorAction Stop
    $registered = [string] [int] $key.IsRegistered
}
catch {
    $registered = 'unknown'
}
Write-Fact -Name 'registered' -Value $registered

$joined = (& "$env:SystemRoot\System32\dsregcmd.exe" /status 2>&1 | Out-String) -match '(?m)^\s*AzureAdJoined\s*:\s*YES\s*$'
Write-Fact -Name 'aadjoined' -Value $(if ($joined) { 'YES' } else { 'NO' })

$errors = @(
    Get-WinEvent -FilterHashtable @{
        LogName = 'Application'
        ProviderName = @('WVD-Agent', 'RDAgentBootLoader')
        Level = 2
        StartTime = (Get-Date).AddHours(-1)
    } -ErrorAction SilentlyContinue
)
Write-Fact -Name 'agenterrors' -Value ([string] $errors.Count)
$last = 0
if ($errors.Count -gt 0) {
    $last = [int] $errors[0].Id
}
Write-Fact -Name 'lasterrorid' -Value ([string] $last)

Write-Fact -Name 'egresslogin' -Value ([string] (Test-Tcp443 -Name 'login.microsoftonline.com'))
Write-Fact -Name 'egresscatalog' -Value ([string] (Test-Tcp443 -Name 'catalogartifact.azureedge.net'))
exit 0
