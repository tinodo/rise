# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16, on its own (one Run Command per VM,
# deleted afterwards), after the VM was restarted. It answers one question: does AppLocker enforce on this VM, and what did it
# block or would it have blocked since this boot. The image of RISE enforces AppLocker on some VMs and not on others (the image
# owner measured that VMs that are created quickly enforce), and an enforced rule that blocks an agent update or a script of
# the agent would explain a host that is Available but sends no heartbeat after a restart.
#
# It reads and writes nothing: cmdlets and casts only. In FullLanguage the XML of a block event gives the path and the user
# of the event (SYSTEM or not); in Constrained Language Mode (no method calls) only the text of the event is used, without
# the user. The output is a list of short lines of a fixed shape (the pipeline drops every other line):
#   RISE-APPLOCKER boot=<yyyyMMddHHmmss> mode=<language mode> svc=<AppIDSvc status>-<start type>
#   r <Exe|Dll|Msi|Script|Appx> <0|1|none>           EnforcementMode in the policy of the registry (1: enforced, 0: audit only)
#   s appid-start <seconds after the boot|none>      when the Application Identity service entered the running state
#   c <e|m> <8001..8007> <count, -1: log not readable> <first> <last>      (e: EXE and DLL log, m: MSI and Script log)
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

$appIdStart = 'none'
try {
    $running = @(
        Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7036; StartTime = $since } -MaxEvents 300 -ErrorAction Stop |
            Where-Object { ([string] $_.Message) -match 'Application Identity.*running' } |
            Sort-Object -Property TimeCreated
    )
    if ($running.Count -gt 0) {
        $appIdStart = [string] ([int] (($running[0].TimeCreated - $reference).TotalSeconds))
    }
}
catch {
    $appIdStart = 'none'
}
Write-Output ('s appid-start ' + $appIdStart)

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

# The blocked paths first (eight each), then the paths that would have been blocked (three each).
foreach ($pair in @(@(8004, 8), @(8007, 8), @(8003, 3), @(8006, 3))) {
    $top = @($paths.Values | Where-Object { $_['Id'] -eq $pair[0] } | Sort-Object -Property @{ Expression = { $_['N'] }; Descending = $true }, @{ Expression = { $_['Text'] } } | Select-Object -First $pair[1])
    foreach ($entry in $top) {
        Write-Output ('p {0} {1} {2} {3}' -f $entry['Id'], $entry['N'], $entry['Who'], $entry['Text'])
    }
}
exit 0
