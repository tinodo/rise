# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, on its own (one Run Command per VM,
# deleted afterwards), after the VM was restarted. It answers one question: what do the AppLocker logs of this VM say. The image
# of RISE enforces AppLocker on some VMs and not on others; the image owner tells them apart by the number and the moments of event
# 8001 (policy applied) around the step apply-profile of the first start, and an enforced rule that blocks an agent update or a
# script of the agent would explain a host that is Available but sends no heartbeat after a restart.
#
# It reads and writes nothing: cmdlets and casts only. In FullLanguage the XML of a block event gives the path and the user
# of the event (SYSTEM or not); in Constrained Language Mode (no method calls) only the text of the event is used, without
# the user. The output is a list of short lines of a fixed shape (the pipeline drops every other line):
#   RISE-APPLOCKER boot=<yyyyMMddHHmmss> mode=<language mode> svc=<AppIDSvc status>-<start type>
#   r <Exe|Dll|Msi|Script|Appx> <0|1|none>           EnforcementMode in the policy of the registry (1: enforced, 0: audit only)
#   f <start|entra-join|profile|services|apply-profile|self-check> <seconds after the start of the first start>   (first-boot.json)
#   q <code>                                         what becomes active only after a restart (first-boot.json, field pending)
#   w <count, -1: log not readable>                  every 8001 (policy applied) of the whole history of the EXE and DLL log
#   t <o|b> <seconds>                                the moment of each of them: after the start of the first start (o) or after this boot (b)
#   c <e|m> <8001..8007> <count, -1: log not readable> <first> <last>      (e: EXE and DLL log, m: MSI and Script log; since this boot)
#   p <8003|8004|8006|8007> <count> <S|U|M|?> <path>     most frequent paths (S: SYSTEM, U: another user, M: both, ?: unknown)
# Every path is cut to its last 80 characters and masked (identifiers, user folders, long strings) before it leaves the VM.
# The script never reads the registration token.
$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

function Protect-PathText {
    param([AllowNull()] [string] $Text)

    $line = [string] $Text
    $line = $line -replace '\s+', ' '
    $line = $line -replace '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', '<id>'
    $line = $line -replace '(?i)\\USERS\\[^\\]+', '\USERS\<user>'
    $line = $line -replace '[A-Za-z0-9+/=_-]{40,}', '<long>'
    $line = $line -replace '[^A-Za-z0-9 .,:;/()=<>_\\%$~+-]', '-'
    $line = $line -replace '^\s+|\s+$', ''
    if ($line -match '^.{81,}$') {
        $line = '~' + ($line -replace '^.*?(.{79})$', '$1')
    }
    return $line
}

function ConvertTo-LocalTime {
    param($Value)

    # A moment of first-boot.json as local time. Windows PowerShell 5.1 reads an ISO text as a string, PowerShell 7 as a UTC
    # DateTime: both end up as the same local moment.
    $text = $Value
    if ($Value -is [datetime]) {
        $text = Get-Date -Date $Value -Format "yyyy-MM-dd'T'HH:mm:ss'Z'"
    }
    return [datetime] ([string] $text)
}

$language = [string] $ExecutionContext.SessionState.LanguageMode
$full = ($language -eq 'FullLanguage')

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
$bootText = 'unknown'
if ($null -ne $boot) {
    $bootText = Get-Date -Date $boot -Format 'yyyyMMddHHmmss'
}

$service = 'missing-missing'
try {
    $found = Get-Service -Name 'AppIDSvc' -ErrorAction Stop
    $service = ([string] $found.Status) + '-' + ([string] $found.StartType)
}
catch {
    $service = 'missing-missing'
}
Write-Output ('RISE-APPLOCKER boot=' + $bootText + ' mode=' + $language + ' svc=' + $service)

foreach ($name in @('Exe', 'Dll', 'Msi', 'Script', 'Appx')) {
    $enforcement = 'none'
    try {
        $value = Get-ItemProperty -Path ('HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2\' + $name) -Name 'EnforcementMode' -ErrorAction Stop
        $enforcement = [string] $value.EnforcementMode
    }
    catch {
        $enforcement = 'none'
    }
    Write-Output ('r ' + $name + ' ' + $enforcement)
}

$logs = @(
    @{ Key = 'e'; Log = 'Microsoft-Windows-AppLocker/EXE and DLL' },
    @{ Key = 'm'; Log = 'Microsoft-Windows-AppLocker/MSI and Script' }
)
$ids = @(8001, 8002, 8003, 8004, 8005, 8006, 8007)
$detailIds = @(8003, 8004, 8006, 8007)
$paths = @{}
foreach ($log in $logs) {
    $records = @()
    $readable = $true
    try {
        $records = @(Get-WinEvent -FilterHashtable @{ LogName = $log.Log; Id = $ids; StartTime = $since } -MaxEvents 6000 -ErrorAction Stop)
    }
    catch {
        $records = @()
        # "No events were found" is an answer (zero); any other error means that the log cannot be read.
        if (([string] $_.Exception.Message) -notmatch 'No events were found') {
            $readable = $false
        }
    }
    $stats = @{}
    $detail = 0
    foreach ($record in $records) {
        $id = [int] $record.Id
        $when = [int] (($record.TimeCreated - $reference).TotalSeconds)
        $stat = $stats[$id]
        if ($null -eq $stat) {
            $stats[$id] = @{ N = 1; First = $when; Last = $when }
        }
        else {
            $stat['N'] = $stat['N'] + 1
            if ($when -lt $stat['First']) {
                $stat['First'] = $when
            }
            if ($when -gt $stat['Last']) {
                $stat['Last'] = $when
            }
        }
        if (($id -in $detailIds) -and $detail -lt 400) {
            $detail++
            $path = ''
            $who = '?'
            if ($full) {
                try {
                    $xml = [xml] $record.ToXml()
                    $data = $xml.Event.UserData.RuleAndFileData
                    $path = [string] $data.FilePath
                    $user = [string] $data.TargetUser
                    if ($user -eq 'S-1-5-18') {
                        $who = 'S'
                    }
                    elseif ($user) {
                        $who = 'U'
                    }
                }
                catch {
                    $path = ''
                }
            }
            if (-not $path) {
                $path = ([string] $record.Message) -replace '\s+(was|were) (prevented|allowed).*$', ''
            }
            $text = Protect-PathText -Text $path
            $key = '{0}|{1}' -f $id, $text
            $entry = $paths[$key]
            if ($null -eq $entry) {
                $paths[$key] = @{ Id = $id; Text = $text; N = 1; Who = $who }
            }
            else {
                $entry['N'] = $entry['N'] + 1
                if ($entry['Who'] -ne $who) {
                    $entry['Who'] = 'M'
                }
            }
        }
    }
    foreach ($id in $ids) {
        $stat = $stats[$id]
        if (-not $readable) {
            Write-Output ('c {0} {1} -1 0 0' -f $log.Key, $id)
        }
        elseif ($null -eq $stat) {
            Write-Output ('c {0} {1} 0 0 0' -f $log.Key, $id)
        }
        else {
            Write-Output ('c {0} {1} {2} {3} {4}' -f $log.Key, $id, $stat['N'], $stat['First'], $stat['Last'])
        }
    }
}

# The first start of the image (first-boot.json: the moment of the start and of every step that succeeded, and what becomes active
# only after a restart) and every 8001 of the whole history of the EXE and DLL log, in seconds after the start of the first start.
# The image owner tells the VMs that enforce from the others by the number and the moments of the 8001 around the step
# apply-profile. AppLocker logs 8002 and 8004 only for a student, not for SYSTEM: a zero above says nothing about enforcement.
$state = $null
try {
    $state = Get-Content -LiteralPath 'C:\RISE\state\first-boot.json' -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
}
catch {
    $state = $null
}
$origin = $null
if ($null -ne $state) {
    try {
        $origin = ConvertTo-LocalTime -Value $state.startedTime
    }
    catch {
        $origin = $null
    }
}
if ($null -ne $origin) {
    Write-Output 'f start 0'
    foreach ($step in @($state.steps)) {
        if (([string] $step.status) -eq 'success' -and ([string] $step.name) -match '^[a-z-]{3,20}$') {
            try {
                Write-Output ('f ' + [string] $step.name + ' ' + [string] ([int] ((ConvertTo-LocalTime -Value $step.time) - $origin).TotalSeconds))
            }
            catch {
                continue
            }
        }
    }
    foreach ($code in @($state.pending | Select-Object -First 6)) {
        if (([string] $code) -match '^[a-z0-9-]{1,48}$') {
            Write-Output ('q ' + [string] $code)
        }
    }
}
$applied = @()
$appliedReadable = $true
try {
    $applied = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-AppLocker/EXE and DLL'; Id = 8001 } -MaxEvents 50 -ErrorAction Stop | Sort-Object -Property TimeCreated)
}
catch {
    $applied = @()
    if (([string] $_.Exception.Message) -notmatch 'No events were found') {
        $appliedReadable = $false
    }
}
if ($appliedReadable) {
    Write-Output ('w ' + [string] $applied.Count)
    foreach ($record in @($applied | Select-Object -First 12)) {
        if ($null -ne $origin) {
            Write-Output ('t o ' + [string] ([int] (($record.TimeCreated - $origin).TotalSeconds)))
        }
        else {
            Write-Output ('t b ' + [string] ([int] (($record.TimeCreated - $reference).TotalSeconds)))
        }
    }
}
else {
    Write-Output 'w -1'
}

# The blocked paths first (six each), then the paths that would have been blocked (three each).
foreach ($pair in @(@(8004, 6), @(8007, 6), @(8003, 3), @(8006, 3))) {
    $top = @($paths.Values | Where-Object { $_['Id'] -eq $pair[0] } | Sort-Object -Property @{ Expression = { $_['N'] }; Descending = $true }, @{ Expression = { $_['Text'] } } | Select-Object -First $pair[1])
    foreach ($entry in $top) {
        Write-Output ('p {0} {1} {2} {3}' -f $entry['Id'], $entry['N'], $entry['Who'], $entry['Text'])
    }
}
exit 0
