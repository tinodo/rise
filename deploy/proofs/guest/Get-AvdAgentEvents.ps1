# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, on its own (one Run Command per VM,
# deleted afterwards), for a host that did not get through the chain and, as the comparison, for a host that did. It answers
# one question: what did the AVD agent, its boot loader, the Windows Installer, the Service Control Manager, AppLocker and Code
# Integrity write down since this boot, and which of the agent programs run. Without this a host that is Available but sends
# no heartbeat after a restart cannot be told from a host whose agent is stuck, whose update was interrupted or whose
# installer was blocked.
#
# Cmdlets and casts only, so that the script also runs in Constrained Language Mode: no method calls, no types, no files.
# The output is a list of short lines of a fixed shape (the pipeline drops every other line):
#   RISE-AGENT-EVENTS boot=<yyyyMMddHHmmss> events=<n> groups=<n>
#   g <first> <last> <count> <level E|W|I|O> <source w|b|m|s|a|c> <id> <text>     (seconds after the boot; a minus sign: before it)
#   p <program> <count> <seconds after the boot of the oldest one>
#   n <applocker-exe|applocker-msi|ci-block> <count of the events that mean: would be, or was, blocked; -1: log not readable>
#   u <count, -1: log not readable>                  every 3701 of the agent (the URLs that it can reach) of the whole log
#   v <seconds after the boot; a minus sign: before it>     the moment of each of them
# Every text is masked (identifiers, mail addresses, private addresses, long strings) and cut at 80 characters before it
# leaves the VM. The script never reads the registration token.
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Protect-EventText {
    param([AllowNull()] [string] $Text)

    $line = [string] $Text
    $line = $line -replace '\s+', ' '
    $line = $line -replace '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', '<id>'
    $line = $line -replace '(?i)[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}', '<mail>'
    $line = $line -replace '\b(10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b', '<ip>'
    $line = $line -replace '[A-Za-z0-9+/=_-]{32,}', '<long>'
    $line = $line -replace '[^A-Za-z0-9 .,:;/()=<>_-]', '-'
    $line = $line -replace '^\s+|\s+$', ''
    return ($line -replace '^(.{0,80}).*$', '$1')
}

function Get-LevelLetter {
    param($Level)

    $number = 0
    if ($null -ne $Level) {
        $number = [int] $Level
    }
    switch ($number) {
        1 { return 'E' }
        2 { return 'E' }
        3 { return 'W' }
        0 { return 'I' }
        4 { return 'I' }
        5 { return 'I' }
        default { return 'O' }
    }
}

$boot = $null
try {
    $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
}
catch {
    $boot = $null
}
$reference = $boot
$since = (Get-Date) - (New-TimeSpan -Hours 1)
if ($null -ne $boot) {
    $since = $boot - (New-TimeSpan -Minutes 2)
}
else {
    $reference = Get-Date
}

$sources = @(
    @{ Letter = 'w'; Log = 'Application'; Provider = 'WVD-Agent'; Ids = $null; Pattern = $null },
    @{ Letter = 'b'; Log = 'Application'; Provider = 'RDAgentBootLoader'; Ids = $null; Pattern = $null },
    @{ Letter = 'm'; Log = 'Application'; Provider = 'MsiInstaller'; Ids = $null; Pattern = $null },
    @{ Letter = 's'; Log = 'System'; Provider = 'Service Control Manager'; Ids = $null; Pattern = 'RDAgent|Remote Desktop' },
    @{ Letter = 'a'; Log = 'Microsoft-Windows-AppLocker/EXE and DLL'; Provider = $null; Ids = @(8003, 8004); Pattern = $null },
    @{ Letter = 'a'; Log = 'Microsoft-Windows-AppLocker/MSI and Script'; Provider = $null; Ids = @(8006, 8007); Pattern = $null },
    @{ Letter = 'c'; Log = 'Microsoft-Windows-CodeIntegrity/Operational'; Provider = $null; Ids = @(3077); Pattern = $null }
)

$groups = @{}
$total = 0
$blockedExe = -1
$blockedMsi = -1
$blockedCi = -1
foreach ($source in $sources) {
    $filter = @{ LogName = $source.Log; StartTime = $since }
    if ($source.Provider) {
        $filter['ProviderName'] = $source.Provider
    }
    if ($source.Ids) {
        $filter['Id'] = $source.Ids
    }
    $records = @()
    $readable = $true
    try {
        $records = @(Get-WinEvent -FilterHashtable $filter -MaxEvents 400 -ErrorAction Stop)
    }
    catch {
        $records = @()
        # "No events were found" is an answer (zero); any other error means that the log cannot be read.
        if (([string] $_.Exception.Message) -notmatch 'No events were found') {
            $readable = $false
        }
    }
    $matched = 0
    foreach ($record in $records) {
        $message = [string] $record.Message
        if ($source.Pattern -and $message -notmatch $source.Pattern) {
            continue
        }
        $matched++
        $total++
        $when = [int] (($record.TimeCreated - $reference).TotalSeconds)
        $key = '{0}|{1}|{2}' -f $source.Letter, $record.Id, (Get-LevelLetter -Level $record.Level)
        $group = $groups[$key]
        if ($null -eq $group) {
            $groups[$key] = @{
                First = $when
                Last = $when
                N = 1
                Level = (Get-LevelLetter -Level $record.Level)
                Source = [string] $source.Letter
                Id = [int] $record.Id
                Text = (Protect-EventText -Text $message)
            }
            continue
        }
        $group['N'] = $group['N'] + 1
        if ($when -gt $group['Last']) {
            $group['Last'] = $when
        }
        if ($when -lt $group['First']) {
            $group['First'] = $when
            $group['Text'] = (Protect-EventText -Text $message)
        }
    }
    $count = $(if ($readable) { $matched } else { -1 })
    if ($source.Letter -eq 'a' -and $source.Log -like '*EXE*') { $blockedExe = $count }
    if ($source.Letter -eq 'a' -and $source.Log -like '*MSI*') { $blockedMsi = $count }
    if ($source.Letter -eq 'c') { $blockedCi = $count }
}

$bootText = 'unknown'
if ($null -ne $boot) {
    $bootText = Get-Date -Date $boot -Format 'yyyyMMddHHmmss'
}
Write-Output ('RISE-AGENT-EVENTS boot=' + $bootText + ' events=' + [string] $total + ' groups=' + [string] @($groups.Values).Count)

# At most 22 groups: errors and warnings first, then the rest, and in the order of the first moment.
$all = @($groups.Values)
$important = @($all | Where-Object { $_['Level'] -eq 'E' -or $_['Level'] -eq 'W' } | Sort-Object -Property @{ Expression = { $_['First'] } })
$other = @($all | Where-Object { $_['Level'] -ne 'E' -and $_['Level'] -ne 'W' } | Sort-Object -Property @{ Expression = { $_['First'] } })
$chosen = @($important | Select-Object -First 22)
$room = 22 - $chosen.Count
if ($room -gt 0) {
    $chosen = @($chosen) + @($other | Select-Object -First $room)
}
foreach ($group in @($chosen | Sort-Object -Property @{ Expression = { $_['First'] } })) {
    Write-Output ('g {0} {1} {2} {3} {4} {5} {6}' -f $group['First'], $group['Last'], $group['N'], $group['Level'], $group['Source'], $group['Id'], $group['Text'])
}

foreach ($program in @('RDAgent.exe', 'RDAgentBootLoader.exe', 'msiexec.exe')) {
    $found = @()
    try {
        $found = @(Get-CimInstance -ClassName Win32_Process -Filter ("Name='" + $program + "'") -ErrorAction Stop)
    }
    catch {
        $found = @()
    }
    $oldest = 0
    if ($found.Count -gt 0) {
        $starts = @($found | Where-Object { $null -ne $_.CreationDate } | Sort-Object -Property CreationDate)
        if ($starts.Count -gt 0) {
            $oldest = [int] (($starts[0].CreationDate - $reference).TotalSeconds)
        }
    }
    Write-Output ('p {0} {1} {2}' -f $program, $found.Count, $oldest)
}

Write-Output ('n applocker-exe ' + [string] $blockedExe)
Write-Output ('n applocker-msi ' + [string] $blockedMsi)
Write-Output ('n ci-block ' + [string] $blockedCi)

# Every 3701 of the agent (the report of the URLs that it can reach) of the whole log, in seconds after this boot (a minus sign:
# before it): the time between two of them on a healthy host is how often the agent repeats the check that the AVD service
# turns into the health check UrlsAccessibleCheck.
$urlChecks = @()
$urlReadable = $true
try {
    $urlChecks = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'WVD-Agent'; Id = 3701 } -MaxEvents 50 -ErrorAction Stop | Sort-Object -Property TimeCreated)
}
catch {
    $urlChecks = @()
    if (([string] $_.Exception.Message) -notmatch 'No events were found') {
        $urlReadable = $false
    }
}
if ($urlReadable) {
    Write-Output ('u ' + [string] $urlChecks.Count)
    foreach ($record in @($urlChecks | Select-Object -First 12)) {
        Write-Output ('v ' + [string] ([int] (($record.TimeCreated - $reference).TotalSeconds)))
    }
}
else {
    Write-Output 'u -1'
}
exit 0
