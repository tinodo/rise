# Diagnose-FirstBoot.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII) als diagnose van een eerste
# start die niet klaar kwam. Het script leest alleen: het wijzigt niets aan de VM (geen taak, geen staat, geen markering, geen beleid) en draait
# first-boot.ps1 alleen zonder -Apply, het plan. De pipeline (image/build/FirstBootDiagnose.Lib.ps1) roept het een keer per deel aan, met voor
# het script een regel $RiseDiagnosePart = <1 tot en met 12> en $RiseDiagnoseSinceUtc = <tijd van de uitrol van de VM>: Run Command geeft
# hoogstens de laatste 4096 bytes terug, dus elk deel is hoogstens 3300 bytes ASCII met een resultaatregel
# RISE-DIAGNOSE {"ok":true,"part":N,"empty":false} (met voor de delen 2, 4 en 12 de vaste woorden "task" en "state").
#   1 basis: opstarttijd en uptime, de markering build-vm.marker, taalmodus, uitvoerbeleid, diensten, Entra-join, AppLocker en App Control
#   2 de taak RISE First Boot: staat, laatste en volgende uitvoering, principal, triggers en actie, en het logboek van de Taakplanner
#   3 het plan van first-boot.ps1 (zonder -Apply) als SYSTEM, met de opdracht van de taak en een tijdslimiet: bewijst of het script zelf laadt
#   4 C:\RISE: namen, grootte en tijden (bin, state, logs, policy)
#   5 tot en met 7 de laatste 40 regels van het nieuwste, het tweede en het derde logboek in C:\RISE\logs
#   8 fouten in de logboeken System en Application van het laatste uur
#   9 het logboek Microsoft-Windows-PowerShell/Operational, als het aan staat
#   10 het aantal opstarten sinds de uitrol (System: Event 12, 6005, 6006, 6008) en de gebeurtenissen 400 en 403 van het klassieke logboek
#      Windows PowerShell met first-boot.ps1 als HostApplication: met -Apply (na -File, of in de tekst van -Command) is dat de taak, zonder -Apply het plan van deze diagnose
#   11 de inhoud van C:\RISE\bin en C:\RISE\bin\lib
#   12 de compacte staat voor en na een experiment: state\first-boot.json, de markering, de taak, de opstarten, het klassieke logboek, de
#      mappen state en logs en de laatste 12 regels van het nieuwste logboek
# Alles wat het script toont, is ruw en afgekapt, en ID's (GUID's, ook van de tenant en het subscription), SID's van accounts, namen van
# gebruikers en e-mailadressen zijn gemaskeerd. Het script gebruikt alleen cmdlets en gewone operators, geen .NET-typen buiten de kern en
# geen [math], [pscustomobject] of generieke lijsten: zo werkt het ook in Constrained Language Mode, waarin een script dat Run Command meegeeft
# valt zodra applicatiecontrole gehandhaafd wordt. Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het deel breekt
# nooit af. De tests zetten $RiseDiagnoseRoot (in plaats van C:\RISE), $RiseDiagnoseTaskName, $RiseDiagnosePlanSeconds en
# $RiseDiagnoseProviders (een hashtable met scriptblokken per bron).
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Continue'

$RiseDiagnoseMaxPart = 12
$part = 1
if (Test-Path variable:RiseDiagnosePart) { $part = [int] $RiseDiagnosePart }
$root = 'C:\RISE'
if (Test-Path variable:RiseDiagnoseRoot) { $root = [string] $RiseDiagnoseRoot }
$override = @{}
if (Test-Path variable:RiseDiagnoseProviders) { $override = $RiseDiagnoseProviders }

$taskName = 'RISE First Boot'
if (Test-Path variable:RiseDiagnoseTaskName) { $taskName = [string] $RiseDiagnoseTaskName }
$script:Lines = @()
$script:SoftFlags = @()
$script:MaskNames = @()
$script:ComputerName = ''
$script:Budget = 3300
$script:Empty = $false
$script:DropOldest = $false
$script:Signals = @()

# Een woord in de resultaatregel voor de pipeline (alleen vaste woorden uit dit script, nooit tekst van de VM).
function Set-Signal {
    param([string] $Name, [string] $Value)
    $script:Signals += ('"' + $Name + '":"' + $Value + '"')
}

function Get-Smaller {
    param([int] $A, [int] $B)
    if ($A -lt $B) { return $A }
    return $B
}

# Maskeert wat niet in een samenvatting van een publieke repository hoort: GUID's (ook zonder streepjes of met accolades), SID's van
# accounts, profielmappen, e-mailadressen en tenantdomeinen, domein\naam, en de namen van de lokale gebruikers.
function Protect-Text {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = $Text
    $t = [regex]::Replace($t, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '(?i)[A-Za-z0-9-]+\.onmicrosoft\.com', '<tenant>.onmicrosoft.com')
    $t = [regex]::Replace($t, '(?i)AzureAD\\[^\s\\,;"''<>]+(?: [A-Za-z][^\s\\,;"''<>]*)?', 'AzureAD\<user>')
    if ($script:ComputerName.Length -ge 3) {
        $t = [regex]::Replace($t, '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($script:ComputerName) + '\\[^\s\\,;"''<>$]+', '<computer>\<user>')
    }
    foreach ($name in $script:MaskNames) {
        $t = [regex]::Replace($t, '(?i)(?<![A-Za-z0-9])' + [regex]::Escape($name) + '(?![A-Za-z0-9])', '<user>')
    }
    return $t
}

function ConvertTo-Ascii {
    param([AllowNull()][string] $Text, [int] $Max = 400)
    if ($null -eq $Text) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ')
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# Een stuk tekst voor de uitvoer: eerst maskeren, dan pas inkorten, zodat een afgekapt ID geen restant achterlaat.
function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 200)
    return (ConvertTo-Ascii -Text (Protect-Text -Text $Text) -Max $Max)
}

function Add-Line {
    param([AllowNull()][string] $Text, [int] $Max = 400, [switch] $Soft)
    $script:Lines += (Get-Excerpt -Text $Text -Max $Max)
    $script:SoftFlags += [bool] $Soft
}

function Get-ErrorText {
    param($ErrorRecord)
    $message = ''
    try { $message = [string] $ErrorRecord.Exception.Message } catch { $message = 'onbekende fout' }
    return (Get-Excerpt -Text $message -Max 160)
}

function Format-Time {
    param($Time)
    if ($Time -is [datetime]) { return ($Time.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z') }
    return 'onbekend'
}

# Een bron lezen: de standaardbron, of de bron die de test meegaf. Het resultaat is @{ Ok; Value } of @{ Ok = $false; Error }.
function Get-Data {
    param([string] $Name, [object[]] $Arguments = @())
    try {
        $block = $null
        if ($override.ContainsKey($Name)) { $block = $override[$Name] } else { $block = $script:Default[$Name] }
        if ($null -eq $block) { throw ('bron ' + $Name + ' is onbekend') }
        $value = & $block @Arguments
        return @{ Ok = $true; Value = $value }
    }
    catch {
        return @{ Ok = $false; Error = (Get-ErrorText -ErrorRecord $_) }
    }
}

# Leest een bron en meldt een fout als regel met het label. Geeft $null bij een fout.
function Read-Value {
    param([string] $Label, [string] $Name, [object[]] $Arguments = @())
    $r = Get-Data -Name $Name -Arguments $Arguments
    if (-not $r.Ok) {
        Add-Line ($Label + ': niet te lezen (' + $r.Error + ')')
        return $null
    }
    return $r.Value
}

# Voert een scriptblok uit als taak met een tijdslimiet, zodat een opdracht die blijft hangen het deel niet blokkeert. Het blok krijgt zijn
# argumenten via -ArgumentList en geeft een waarde terug. Start de taak niet (bijvoorbeeld door applicatiecontrole) of mislukt ze, dan draait
# het blok daarna zonder limiet in dit proces. Na een time-out kan een kindproces blijven staan: de test-VM wordt direct daarna verwijderd.
function Invoke-Limited {
    param([scriptblock] $Block, [object[]] $Arguments = @(), [int] $Seconds = 60)
    $job = $null
    $note = ''
    try { $job = Start-Job -ScriptBlock $Block -ArgumentList $Arguments -ErrorAction Stop }
    catch { $note = 'de taak startte niet: ' + (Get-ErrorText -ErrorRecord $_) }
    if ($null -ne $job) {
        $done = Wait-Job -Job $job -Timeout $Seconds
        if ($null -eq $done) {
            Stop-Job -Job $job -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            return @{ TimedOut = $true; Value = $null; Note = ('niet klaar na ' + $Seconds + ' seconden; afgebroken') }
        }
        $value = $null
        $failed = $false
        try { $value = Receive-Job -Job $job -ErrorAction Stop } catch { $failed = $true; $note = 'de taak mislukte: ' + (Get-ErrorText -ErrorRecord $_) }
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        if (-not $failed) { return @{ TimedOut = $false; Value = $value; Note = '' } }
    }
    $direct = & $Block @Arguments
    return @{ TimedOut = $false; Value = $direct; Note = ($note + '; zonder tijdslimiet uitgevoerd') }
}

# De uitvoer past in de laatste 4096 bytes die Run Command teruggeeft. Regels zonder -Soft (koppen en vaste regels) blijven zo lang mogelijk heel;
# de regels met -Soft (logboekregels, gebeurtenissen, uitvoer van het plan) worden eerst korter gemaakt, tot 40 tekens, en daarna weggelaten:
# bij een logboek de oudste, anders de laatste. De resultaatregel staat altijd onderaan.
function Write-Report {
    param([string] $Final)
    $texts = @($script:Lines)
    $flags = @($script:SoftFlags)
    $hardLimit = 230
    $softLimit = 230
    $omitted = 0
    while ($true) {
        $total = $Final.Length + 2
        if ($omitted -gt 0) { $total += 60 }
        for ($i = 0; $i -lt $texts.Count; $i++) {
            if ($flags[$i]) { $total += (Get-Smaller -A $texts[$i].Length -B $softLimit) + 2 }
            else { $total += (Get-Smaller -A $texts[$i].Length -B $hardLimit) + 2 }
        }
        if ($total -le $script:Budget) { break }
        if ($softLimit -gt 40) { $softLimit = $softLimit - 5; continue }
        if ($hardLimit -gt 80) { $hardLimit = $hardLimit - 10; continue }
        if ($texts.Count -le 1) { break }
        $drop = $texts.Count - 1
        $found = $false
        for ($i = 0; $i -lt $texts.Count; $i++) {
            if ($flags[$i]) {
                if ($script:DropOldest) { if (-not $found) { $drop = $i; $found = $true } }
                else { $drop = $i; $found = $true }
            }
        }
        $keepTexts = @()
        $keepFlags = @()
        for ($i = 0; $i -lt $texts.Count; $i++) {
            if ($i -ne $drop) { $keepTexts += $texts[$i]; $keepFlags += $flags[$i] }
        }
        $texts = $keepTexts
        $flags = $keepFlags
        $omitted = $omitted + 1
    }
    for ($i = 0; $i -lt $texts.Count; $i++) {
        $limit = $hardLimit
        if ($flags[$i]) { $limit = $softLimit }
        if ($texts[$i].Length -gt $limit) { Write-Output ($texts[$i].Substring(0, $limit - 3) + '...') } else { Write-Output $texts[$i] }
    }
    if ($omitted -gt 0) { Write-Output ('... ' + $omitted + ' regel(s) weggelaten (uitvoergrens)') }
    Write-Output $Final
}

function Get-XmlValue {
    param([string] $Xml, [string] $Name)
    $m = [regex]::Match($Xml, '<' + $Name + '>([^<]*)</' + $Name + '>')
    if ($m.Success) { return (Restore-XmlText -Text $m.Groups[1].Value) }
    return ''
}

function Get-XmlBlock {
    param([string] $Xml, [string] $Name)
    $m = [regex]::Match($Xml, '(?s)<' + $Name + '>(.*?)</' + $Name + '>')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function Restore-XmlText {
    param([string] $Text)
    $t = $Text.Replace('&quot;', '"').Replace('&apos;', "'").Replace('&lt;', '<').Replace('&gt;', '>')
    return $t.Replace('&amp;', '&')
}

function Get-ResultText {
    param($Result)
    if ($null -eq $Result) { return 'onbekend' }
    $number = 0
    try { $number = [int64] $Result } catch { return 'onbekend' }
    # schtasks.exe geeft een HRESULT als negatief getal van 32 bits; Get-ScheduledTaskInfo geeft het zonder teken.
    if ($number -lt 0) { $number = $number + 4294967296 }
    $hex = '0x{0:X8}' -f $number
    $meaning = ''
    # De betekenis volgens Task Scheduler error and success constants (Microsoft Learn, WinError.h) en twee systeemfouten.
    switch ($hex) {
        '0x00000000' { $meaning = ' (gelukt)' }
        '0x00041300' { $meaning = ' (klaar voor de volgende geplande uitvoering)' }
        '0x00041301' { $meaning = ' (de taak draait)' }
        '0x00041302' { $meaning = ' (de taak is uitgezet)' }
        '0x00041303' { $meaning = ' (de taak is nog nooit gestart)' }
        '0x00041304' { $meaning = ' (geen uitvoeringen meer gepland)' }
        '0x00041305' { $meaning = ' (eigenschappen voor een schema ontbreken)' }
        '0x00041306' { $meaning = ' (de laatste uitvoering is beeindigd)' }
        '0x00041307' { $meaning = ' (geen geldige triggers)' }
        '0x00041308' { $meaning = ' (een gebeurtenistrigger heeft geen starttijd)' }
        '0x8004130F' { $meaning = ' (geen accountgegevens voor de taak)' }
        '0x80041310' { $meaning = ' (het account bestaat niet)' }
        '0x80041315' { $meaning = ' (de Taakplanner draait niet)' }
        '0x8004131F' { $meaning = ' (er draait al een instantie)' }
        '0x80041320' { $meaning = ' (de gebruiker is niet aangemeld)' }
        '0x80041324' { $meaning = ' (de taak draaide niet door een voorwaarde)' }
        '0x80041326' { $meaning = ' (de taak is uitgezet)' }
        '0x80070002' { $meaning = ' (bestand niet gevonden)' }
        '0x80070005' { $meaning = ' (toegang geweigerd)' }
        '0x8007010B' { $meaning = ' (ongeldige mapnaam)' }
        default { }
    }
    return ($hex + $meaning)
}

# De standaardbronnen: alleen cmdlets en native opdrachten die lezen. Een bron geeft hashtables en tekst terug, nooit objecten van een type
# dat Constrained Language Mode niet toestaat.
$script:Default = @{}
$script:Default['ComputerName'] = { [string] $env:COMPUTERNAME }
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = { (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime }
$script:Default['MarkerExists'] = { param($Path) [bool] (Test-Path -LiteralPath $Path) }
$script:Default['LanguageMode'] = { [string] $ExecutionContext.SessionState.LanguageMode }
$script:Default['ExecutionPolicy'] = { @(Get-ExecutionPolicy -List | ForEach-Object { "$($_.Scope)=$($_.ExecutionPolicy)" }) }
$script:Default['Service'] = {
    param($Name)
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $s) { return @{ Name = $Name; Found = $false } }
    return @{ Name = $Name; Found = $true; Status = "$($s.Status)"; StartType = "$($s.StartType)" }
}
$script:Default['DsRegCmd'] = {
    $exe = Join-Path $env:SystemRoot 'System32\dsregcmd.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'dsregcmd.exe ontbreekt' }
    $run = Invoke-Limited -Block { param($Exe) @(& $Exe /status 2>&1 | ForEach-Object { "$_" }) } -Arguments @($exe) -Seconds 60
    if ($run.TimedOut) { throw ('dsregcmd /status ' + $run.Note) }
    @($run.Value)
}
$script:Default['AppLocker'] = {
    $base = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\SrpV2'
    if (-not (Test-Path -LiteralPath $base)) { return @() }
    @(Get-ChildItem -LiteralPath $base -ErrorAction Stop | ForEach-Object {
            $mode = $null
            try { $mode = (Get-ItemProperty -LiteralPath $_.PSPath -Name EnforcementMode -ErrorAction Stop).EnforcementMode } catch { $mode = $null }
            $rules = @(Get-ChildItem -LiteralPath $_.PSPath -ErrorAction SilentlyContinue).Count
            @{ Name = "$($_.PSChildName)"; Mode = $mode; Rules = $rules }
        })
}
$script:Default['CiPolicies'] = {
    $dir = Join-Path $env:SystemRoot 'System32\CodeIntegrity\CiPolicies\Active'
    $count = 0
    if (Test-Path -LiteralPath $dir) { $count = @(Get-ChildItem -LiteralPath $dir -Filter '*.cip' -File -ErrorAction SilentlyContinue).Count }
    $kernel = $null
    $user = $null
    try {
        $guard = Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop
        $kernel = $guard.CodeIntegrityPolicyEnforcementStatus
        $user = $guard.UsermodeCodeIntegrityPolicyEnforcementStatus
    }
    catch { $kernel = $null }
    @{ Count = $count; Kernel = $kernel; User = $user }
}
$script:Default['RiseItems'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false; Items = @() } }
    $items = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop | Sort-Object Name | ForEach-Object {
            $isDir = [bool] $_.PSIsContainer
            $count = 0
            $bytes = 0
            if ($isDir) {
                $files = @(Get-ChildItem -LiteralPath $_.FullName -Recurse -Force -File -ErrorAction SilentlyContinue)
                $count = $files.Count
                foreach ($f in $files) { $bytes += [int64] $f.Length }
            }
            else { $bytes = [int64] $_.Length }
            @{ Name = "$($_.Name)"; Dir = $isDir; Items = $count; Bytes = $bytes; Time = $_.LastWriteTime }
        })
    @{ Exists = $true; Items = $items }
}
$script:Default['RiseFiles'] = {
    param($Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false; Items = @() } }
    $items = @(Get-ChildItem -LiteralPath $Path -Force -File -ErrorAction Stop | Sort-Object LastWriteTime -Descending | ForEach-Object {
            @{ Name = "$($_.Name)"; Bytes = [int64] $_.Length; Time = $_.LastWriteTime; Path = "$($_.FullName)" }
        })
    @{ Exists = $true; Items = $items }
}
$script:Default['LogTail'] = { param($Path, $Count) @(Get-Content -LiteralPath $Path -Tail $Count -ErrorAction Stop) }
$script:Default['Task'] = {
    param($Name)
    $found = $false
    $source = ''
    $note = ''
    $state = ''
    $lastRun = $null
    $nextRun = $null
    $lastResult = $null
    $missed = $null
    $xml = ''
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop | Select-Object -First 1 } catch { $note = "$($_.Exception.Message)" }
    if ($null -ne $task) {
        $found = $true
        $source = 'Get-ScheduledTask'
        $state = "$($task.State)"
        try {
            $info = $task | Get-ScheduledTaskInfo -ErrorAction Stop
            $lastRun = $info.LastRunTime
            $nextRun = $info.NextRunTime
            $lastResult = $info.LastTaskResult
            $missed = $info.NumberOfMissedRuns
        }
        catch { $note = "$($_.Exception.Message)" }
        try { $xml = [string] ($task | Export-ScheduledTask -ErrorAction Stop) } catch { $xml = '' }
    }
    if (-not $found -or $xml.Length -eq 0) {
        $text = @(& schtasks.exe /query /tn $Name /xml 2>&1 | ForEach-Object { "$_" })
        if ($LASTEXITCODE -eq 0 -and (($text -join "`n") -match '<Task')) {
            $xml = ($text -join "`n")
            if (-not $found) {
                $found = $true
                $source = 'schtasks.exe'
                $rows = @(& schtasks.exe /query /tn $Name /v /fo csv 2>&1 | ForEach-Object { "$_" } | ConvertFrom-Csv)
                if ($rows.Count -gt 0) {
                    $row = $rows[0]
                    $state = "$($row.Status)"
                    $lastResult = $row.'Last Result'
                    $lastRun = $row.'Last Run Time'
                    $nextRun = $row.'Next Run Time'
                }
            }
        }
    }
    @{ Found = $found; Source = $source; Note = $note; State = $state; LastRun = $lastRun; NextRun = $nextRun; LastResult = $lastResult; Missed = $missed; Xml = $xml }
}
$script:Default['TaskEvents'] = {
    param($Name, $Since)
    $log = 'Microsoft-Windows-TaskScheduler/Operational'
    $info = Get-WinEvent -ListLog $log -ErrorAction Stop
    if (-not $info.IsEnabled) { return @{ Enabled = $false; Events = @() } }
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $Since } -MaxEvents 3000 -ErrorAction SilentlyContinue |
            Where-Object { "$($_.Message)" -like "*$Name*" } | Select-Object -First 40 | ForEach-Object {
                @{ Time = $_.TimeCreated; Id = $_.Id; Source = "$($_.ProviderName)"; Message = "$($_.Message)" }
            })
    @{ Enabled = $true; Events = $events }
}
$script:Default['Events'] = {
    param($LogName, $Since)
    @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; Level = 1, 2; StartTime = $Since } -MaxEvents 600 -ErrorAction SilentlyContinue | ForEach-Object {
            @{ Time = $_.TimeCreated; Id = $_.Id; Source = "$($_.ProviderName)"; Message = "$($_.Message)" }
        })
}
$script:Default['PowerShellLog'] = {
    param($Since)
    $log = 'Microsoft-Windows-PowerShell/Operational'
    $info = Get-WinEvent -ListLog $log -ErrorAction Stop
    if (-not $info.IsEnabled) { return @{ Enabled = $false; Events = @(); Skipped = 0 } }
    $all = @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $Since } -MaxEvents 1500 -ErrorAction SilentlyContinue)
    $blocks = @($all | Where-Object { $_.Id -eq 4104 })
    $events = @($all | Where-Object { $_.Id -ne 4104 -and (($_.Level -le 3) -or ("$($_.Message)" -like '*first-boot*')) } | Select-Object -First 40 | ForEach-Object {
            @{ Time = $_.TimeCreated; Id = $_.Id; Level = "$($_.LevelDisplayName)"; Message = "$($_.Message)" }
        })
    @{ Enabled = $true; Events = $events; Skipped = $blocks.Count }
}
# De opstarten van de VM uit het logboek System: Event 12 van Kernel-General (het besturingssysteem startte) en 6005, 6006 en 6008 van EventLog.
$script:Default['BootEvents'] = {
    param($Since)
    $found = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 12, 6005, 6006, 6008 } -MaxEvents 600 -ErrorAction SilentlyContinue |
            Where-Object {
                (($_.Id -eq 12) -and ($_.ProviderName -eq 'Microsoft-Windows-Kernel-General')) -or
                (($_.Id -ne 12) -and ($_.ProviderName -eq 'EventLog'))
            } | ForEach-Object { @{ Time = $_.TimeCreated; Id = $_.Id } })
    if ($Since -is [datetime]) { $found = @($found | Where-Object { $_.Time.ToUniversalTime() -ge $Since }) }
    @{ Items = $found }
}
# Het klassieke logboek Windows PowerShell: de gebeurtenissen 400 en 403 (de engine start en stopt) met first-boot.ps1 in HostApplication. Een
# start met -Apply is de taak; een start zonder -Apply is het plan van deze diagnose.
$script:Default['ClassicLog'] = {
    param($Since)
    $log = 'Windows PowerShell'
    $info = Get-WinEvent -ListLog $log -ErrorAction Stop
    if (-not $info.IsEnabled) { return @{ Enabled = $false; Events = @() } }
    $events = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = 400, 403 } -MaxEvents 4000 -ErrorAction SilentlyContinue |
            Where-Object { "$($_.Message)" -like '*first-boot.ps1*' } | ForEach-Object {
                $hostApplication = ''
                $m = [regex]::Match("$($_.Message)", 'HostApplication=([^\r\n]*)')
                if ($m.Success) { $hostApplication = $m.Groups[1].Value }
                @{ Time = $_.TimeCreated; Id = $_.Id; HostApplication = $hostApplication }
            })
    if ($Since -is [datetime]) { $events = @($events | Where-Object { $_.Time.ToUniversalTime() -ge $Since }) }
    @{ Enabled = $true; Events = $events }
}
# De staat van de eerste start (state\first-boot.json): de velden zoals Read-FirstBootState.ps1 ze toont, zonder vrije tekst.
$script:Default['StateFile'] = {
    param($Path)
    Set-StrictMode -Off
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Exists = $false } }
    $item = Get-Item -LiteralPath $Path
    $state = $null
    $problem = ''
    try { $state = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json } catch { $problem = "$($_.Exception.Message)" }
    $steps = @()
    $proof = $null
    $fields = @{ Result = ''; Failure = ''; Attempts = ''; Pending = '' }
    if ($null -ne $state) {
        $fields = @{ Result = "$($state.result)"; Failure = "$($state.failure)"; Attempts = "$($state.attempts)"; Pending = "$($state.pendingReboot)" }
        foreach ($s in @($state.steps)) { $steps += @{ Name = "$($s.name)"; Status = "$($s.status)"; Code = "$($s.code)"; Time = "$($s.time)" } }
        # Het bewijs van stap 4b (appLockerProof): $null als de eigenschap er niet is of null is (een image van voor deze eigenschap, of de stap is nog niet gedaan).
        $p = $state.appLockerProof
        if ($null -ne $p) {
            $proofSteps = @()
            foreach ($ps in @($p.steps)) { $proofSteps += @{ Step = "$($ps.step)"; Ok = "$($ps.ok)"; After = "$($ps.after)"; Detail = "$($ps.detail)" } }
            $proof = @{ Result = "$($p.result)"; Code = "$($p.code)"; Via = "$($p.via)"; Seconds = "$($p.seconds)"; Since = "$($p.since)"; Finished = "$($p.finished)"; Converted = "$($p.convertedTime)"; Steps = $proofSteps }
        }
    }
    @{ Exists = $true; Bytes = [int64] $item.Length; Time = $item.LastWriteTime; Fields = $fields; Steps = $steps; Proof = $proof; Problem = $problem }
}
$script:Default['LocalUsers'] = {
    $names = @()
    try { $names = @(Get-LocalUser -ErrorAction Stop | ForEach-Object { "$($_.Name)" }) }
    catch {
        $inList = $false
        foreach ($line in @(& net.exe user 2>&1 | ForEach-Object { "$_" })) {
            if ($line -match '^-{5,}') { $inList = $true; continue }
            if (-not $inList) { continue }
            if ($line -match '^The command|^Het commando') { break }
            foreach ($word in ($line -split '\s{2,}')) { if ($word.Trim().Length -gt 0) { $names += $word.Trim() } }
        }
    }
    $names
}
# Het plan van first-boot.ps1 (zonder -Apply) met de opdracht van de taak, als SYSTEM, met een tijdslimiet (standaard 120 seconden). De uitvoer en de fouten komen in een lijst, de afsluitcode erbij.
# De taak van het image gebruikt de call-operator (-Command "try { & 'pad' -Apply; exit $LASTEXITCODE } catch { ... }"), niet -File (gemeten door core op 2026.12.5: onder gehandhaafd beleid geeft -File 'Cannot
# dot-source this command ...'); het plan draait dezelfde tekst zonder -Apply, een oude taak met -File zoals die was. Anders (taak of opdracht niet te herkennen) maakt het plan zelf de opdracht, nooit met -Apply.
$script:Default['PlanRun'] = {
    param($Root, $TaskArguments)
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $tokens = @()
    $recognized = $false
    if (-not [string]::IsNullOrEmpty($TaskArguments)) {
        foreach ($m in [regex]::Matches($TaskArguments, '"[^"]*"|\S+')) {
            $token = $m.Value.Trim('"')
            if ($token -ieq '-Apply') { continue }
            $tokens += $token
        }
        $commandAt = -1
        for ($i = 0; $i -lt ($tokens.Count - 1); $i++) {
            if (($commandAt -lt 0) -and ($tokens[$i] -ieq '-Command')) { $commandAt = $i }
        }
        if ($commandAt -ge 0) {
            $text = [regex]::Replace([string] $tokens[$commandAt + 1], '(?i)(&\s*''(?:[^'']|'''')*'')\s+-Apply(?![\w-])', '$1')
            if ($text -notmatch '(?i)-Apply') { $tokens[$commandAt + 1] = $text; $recognized = $true }
        }
        elseif ($tokens -contains '-File') { $recognized = $true }
    }
    if (-not $recognized) {
        $path = (Join-Path $Root 'bin\first-boot.ps1').Replace('''', '''''')
        $handler = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
        $tokens = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-Command', ('try { & ''' + $path + '''; exit $LASTEXITCODE } ' + $handler))
    }
    $seconds = 120
    if (Test-Path variable:RiseDiagnosePlanSeconds) { $seconds = [int] $RiseDiagnosePlanSeconds }
    $shown = @()
    foreach ($token in $tokens) {
        if ($token -match '\s') { $shown += ('"' + $token + '"') } else { $shown += $token }
    }
    $command = [regex]::Replace((Split-Path -Leaf $exe) + ' ' + ($shown -join ' '), 'catch \{.*\}', 'catch { ... }')
    $run = Invoke-Limited -Seconds $seconds -Arguments @($exe, $tokens) -Block {
        param($Exe, $Tokens)
        $global:LASTEXITCODE = 0
        $output = @(& $Exe @Tokens 2>&1 | ForEach-Object { "$_" })
        @{ Code = $LASTEXITCODE; Lines = $output }
    }
    if ($run.TimedOut) {
        return @{ Command = $command; FromTask = $recognized; Code = 'geen'; Lines = @('Het plan was ' + $run.Note + '. Dat wijst op een script dat blijft hangen.'); TimedOut = $true; Note = $run.Note }
    }
    $value = $run.Value
    if ($null -eq $value) { $value = @{ Code = 'onbekend'; Lines = @() } }
    @{ Command = $command; FromTask = $recognized; Code = $value.Code; Lines = @($value.Lines); TimedOut = $false; Note = $run.Note }
}

function Initialize-Mask {
    $name = Read-Value -Label 'MASKER computernaam' -Name 'ComputerName'
    if ($null -ne $name) { $script:ComputerName = [string] $name }
    $r = Get-Data -Name 'LocalUsers'
    if ($r.Ok) {
        $builtin = @('Administrator', 'Guest', 'DefaultAccount', 'WDAGUtilityAccount', 'SYSTEM')
        foreach ($user in @($r.Value)) {
            $u = [string] $user
            if ($u.Length -ge 4 -and ($builtin -notcontains $u)) { $script:MaskNames += $u }
        }
    }
}

# --- Deel 1: basis ---
function Invoke-PartBasis {
    $now = Read-Value -Label 'BASIS tijd' -Name 'Now'
    $boot = Read-Value -Label 'BASIS opstarttijd' -Name 'BootTime'
    $uptime = 'onbekend'
    if (($now -is [datetime]) -and ($boot -is [datetime])) {
        $span = $now - $boot
        $uptime = ('{0} d {1:D2}:{2:D2}:{3:D2}' -f [int] $span.Days, [int] $span.Hours, [int] $span.Minutes, [int] $span.Seconds)
    }
    Add-Line ('BASIS computer ' + $script:ComputerName + '; nu ' + (Format-Time $now) + '; opgestart ' + (Format-Time $boot) + '; uptime ' + $uptime)
    Add-MarkerLine
    $mode = Read-Value -Label 'BASIS taalmodus' -Name 'LanguageMode'
    if ($null -ne $mode) { Add-Line ('BASIS taalmodus van dit script (Run Command): ' + $mode) }
    $policy = Read-Value -Label 'BASIS uitvoerbeleid' -Name 'ExecutionPolicy'
    if ($null -ne $policy) { Add-Line ('BASIS uitvoerbeleid: ' + (@($policy) -join '; ')) }
    foreach ($name in 'Schedule', 'WinRM', 'seclogon', 'AppIDSvc', 'WindowsAzureGuestAgent', 'RdAgent') {
        $s = Read-Value -Label ('DIENST ' + $name) -Name 'Service' -Arguments @($name)
        if ($null -eq $s) { continue }
        if ($s.Found) { Add-Line ('DIENST ' + $name + ': ' + $s.Status + ' / starttype ' + $s.StartType) }
        else { Add-Line ('DIENST ' + $name + ': niet aanwezig') }
    }
    $ds = Read-Value -Label 'ENTRA dsregcmd' -Name 'DsRegCmd'
    if ($null -ne $ds) {
        $azure = 'niet gemeld'
        $domain = 'niet gemeld'
        $tenant = 'nee'
        foreach ($line in @($ds)) {
            $text = [string] $line
            $m = [regex]::Match($text, '^\s*AzureAdJoined\s*:\s*(\S+)')
            if ($m.Success) { $azure = $m.Groups[1].Value }
            $m = [regex]::Match($text, '^\s*DomainJoined\s*:\s*(\S+)')
            if ($m.Success) { $domain = $m.Groups[1].Value }
            if ($text -match '^\s*TenantId\s*:\s*\S+') { $tenant = 'ja' }
        }
        Add-Line ('ENTRA AzureAdJoined=' + $azure + '; DomainJoined=' + $domain + '; TenantId aanwezig: ' + $tenant)
    }
    $collections = Read-Value -Label 'APPLOCKER' -Name 'AppLocker'
    if ($null -ne $collections) {
        $list = @($collections | Where-Object { $null -ne $_ })
        if ($list.Count -eq 0) { Add-Line 'APPLOCKER: geen beleid in het register (SrpV2)' }
        else {
            $texts = @()
            foreach ($c in $list) {
                $word = 'niet gezet'
                if ($null -ne $c.Mode) {
                    if ([string] $c.Mode -eq '0') { $word = 'AuditOnly' } elseif ([string] $c.Mode -eq '1') { $word = 'Enabled (gehandhaafd)' } else { $word = ('modus ' + [string] $c.Mode) }
                }
                $texts += ($c.Name + ' ' + $word + ', ' + $c.Rules + ' regel(s)')
            }
            Add-Line ('APPLOCKER ' + ($texts -join '; '))
        }
    }
    $ci = Read-Value -Label 'APPCONTROL' -Name 'CiPolicies'
    if ($null -ne $ci) {
        $kernel = 'niet gemeld'
        if ($null -ne $ci.Kernel) { $kernel = [string] $ci.Kernel }
        $userMode = 'niet gemeld'
        if ($null -ne $ci.User) { $userMode = [string] $ci.User }
        Add-Line ('APPCONTROL ' + $ci.Count + ' bestand(en) .cip in CiPolicies\Active; handhaving kernel ' + $kernel + ', gebruikersmodus ' + $userMode + ' (0 uit, 1 audit, 2 gehandhaafd)')
    }
}

# --- Deel 2: de taak ---
function Add-TaskLines {
    param([switch] $Brief)
    $t = Read-Value -Label ('TAAK ' + $taskName) -Name 'Task' -Arguments @($taskName)
    if ($null -eq $t) { Set-Signal -Name 'task' -Value 'unknown'; return }
    if (-not $t.Found) {
        Set-Signal -Name 'task' -Value 'missing'
        Add-Line ('TAAK ' + $taskName + ': NIET GEVONDEN. De taak is niet in het image gekomen of is verwijderd (' + (Get-Excerpt -Text $t.Note -Max 120) + ')')
        return
    }
    Set-Signal -Name 'task' -Value 'found'
    Add-Line ('TAAK ' + $taskName + ': gevonden via ' + $t.Source + '; staat ' + $t.State)
    $lastRun = $t.LastRun
    if ($lastRun -is [datetime]) { $lastRun = Format-Time $lastRun } else { $lastRun = [string] $lastRun }
    $nextRun = $t.NextRun
    if ($nextRun -is [datetime]) { $nextRun = Format-Time $nextRun } else { $nextRun = [string] $nextRun }
    $missed = 'niet beschikbaar'
    if ($null -ne $t.Missed) { $missed = [string] $t.Missed }
    Add-Line ('TAAK laatste uitvoering ' + $lastRun + '; resultaat ' + (Get-ResultText $t.LastResult) + '; volgende ' + $nextRun + '; gemiste uitvoeringen ' + $missed)
    $xml = [string] $t.Xml
    if ($xml.Length -eq 0) { Add-Line 'TAAK XML: niet te lezen'; return }
    $triggers = @()
    # Een trigger zonder eigenschappen staat in de XML van schtasks.exe als <BootTrigger />, want Enabled is dan de standaard (aan).
    foreach ($m in [regex]::Matches($xml, '(?s)<(\w+Trigger)(?:\s*/>|>(.*?)</\1>)')) {
        $inner = $m.Groups[2].Value
        $enabled = Get-XmlValue $inner 'Enabled'
        if ($enabled.Length -eq 0) { $enabled = 'niet in de XML (standaard aan)' }
        $delay = Get-XmlValue $inner 'Delay'
        if ($delay.Length -eq 0) { $delay = 'geen' }
        $triggers += ($m.Groups[1].Value + ' (Enabled ' + $enabled + '; Delay ' + $delay + ')')
    }
    if ($triggers.Count -eq 0) { Add-Line 'TAAK triggers: GEEN in de XML' } else { Add-Line ('TAAK triggers: ' + ($triggers -join '; ')) }
    if ($Brief) { return }
    $runLevel = Get-XmlValue $xml 'RunLevel'
    if ($runLevel.Length -eq 0) { $runLevel = 'niet in de XML (standaard LeastPrivilege)' }
    $logonType = Get-XmlValue $xml 'LogonType'
    if ($logonType.Length -eq 0) { $logonType = 'niet in de XML' }
    $settingsEnabled = Get-XmlValue (Get-XmlBlock $xml 'Settings') 'Enabled'
    if ($settingsEnabled.Length -eq 0) { $settingsEnabled = 'niet in de XML (standaard aan)' }
    Add-Line ('TAAK principal: UserId ' + (Get-XmlValue $xml 'UserId') + '; RunLevel ' + $runLevel + '; LogonType ' + $logonType)
    Add-Line ('TAAK instelling: Enabled ' + $settingsEnabled)
    Add-Line ('TAAK actie: ' + (Get-XmlValue $xml 'Command') + ' ' + [regex]::Replace((Get-XmlValue $xml 'Arguments'), 'catch \{.*\}', 'catch { ... }'))
}

function Invoke-PartTask {
    Add-TaskLines
    $since = Read-Value -Label 'TAAKLOG tijd' -Name 'Now'
    if ($since -is [datetime]) { $since = $since.AddDays(-1) } else { $since = (Get-Date).AddDays(-1) }
    $ev = Read-Value -Label 'TAAKLOG Microsoft-Windows-TaskScheduler/Operational' -Name 'TaskEvents' -Arguments @($taskName, $since)
    if ($null -ne $ev) {
        if (-not $ev.Enabled) { Add-Line 'TAAKLOG Microsoft-Windows-TaskScheduler/Operational: UIT (standaard op een client): er zijn geen gebeurtenissen over de taak' }
        else {
            $list = @($ev.Events | Where-Object { $null -ne $_ })
            Add-Line ('TAAKLOG Microsoft-Windows-TaskScheduler/Operational: aan; ' + $list.Count + ' gebeurtenis(sen) over de taak (laatste 24 uur)')
            foreach ($e in @($list | Select-Object -First 14)) {
                Add-Line ('TAAKLOG ' + (Format-Time $e.Time) + ' id ' + $e.Id + ': ' + (Get-Excerpt -Text $e.Message -Max 150)) -Soft
            }
        }
    }
}

# --- Deel 3: het plan van first-boot.ps1 ---
function Invoke-PartPlan {
    $arguments = ''
    $t = Get-Data -Name 'Task' -Arguments @($taskName)
    if ($t.Ok -and $t.Value.Found) { $arguments = Get-XmlValue ([string] $t.Value.Xml) 'Arguments' }
    $r = Get-Data -Name 'PlanRun' -Arguments @($root, $arguments)
    if (-not $r.Ok) { Add-Line ('PLAN first-boot.ps1: niet uitgevoerd (' + $r.Error + ')'); return }
    $run = $r.Value
    $origin = 'standaardopdracht met de call-operator; de taak is niet gelezen of de opdracht niet herkend'
    if ($run.FromTask) { $origin = 'argumenten van de taak, zonder -Apply' }
    Add-Line ('PLAN opdracht (' + $origin + '): ' + $run.Command)
    if ($run.TimedOut) {
        Add-Line ('PLAN TIJDSLIMIET: ' + (@($run.Lines) -join ' '))
        return
    }
    if (-not [string]::IsNullOrEmpty([string] $run.Note)) { Add-Line ('PLAN let op: ' + $run.Note) }
    Add-Line ('PLAN afsluitcode: ' + $run.Code + '; uitvoer en fouten, de eerste 40 regels van ' + @($run.Lines).Count)
    foreach ($line in @($run.Lines | Select-Object -First 40)) { Add-Line ('| ' + [string] $line) -Soft }
}

# --- Deel 4: C:\RISE ---
function Invoke-PartRise {
    $r = Get-Data -Name 'RiseItems' -Arguments @($root)
    if (-not $r.Ok) { Add-Line ('RISE ' + $root + ': niet te lezen (' + $r.Error + ')') }
    elseif (-not $r.Value.Exists) { Add-Line ('RISE ' + $root + ': BESTAAT NIET') }
    else {
        $list = @($r.Value.Items | Where-Object { $null -ne $_ })
        Add-Line ('RISE ' + $root + ': ' + $list.Count + ' onderdelen')
        foreach ($i in $list) {
            if ($i.Dir) { Add-Line ('RISE ' + $i.Name + ': map, ' + $i.Items + ' bestand(en), ' + $i.Bytes + ' bytes, gewijzigd ' + (Format-Time $i.Time)) }
            else { Add-Line ('RISE ' + $i.Name + ': bestand, ' + $i.Bytes + ' bytes, gewijzigd ' + (Format-Time $i.Time)) }
        }
    }
    $hasFirstBoot = $false
    foreach ($folder in 'state', 'logs', 'bin') {
        $files = Get-Data -Name 'RiseFiles' -Arguments @(Join-Path $root $folder)
        if (-not $files.Ok) { Add-Line ('RISE ' + $folder + ': niet te lezen (' + $files.Error + ')'); continue }
        if (-not $files.Value.Exists) { Add-Line ('RISE ' + $folder + ': de map bestaat niet'); continue }
        $list = @($files.Value.Items | Where-Object { $null -ne $_ })
        if ($folder -eq 'state') { $hasFirstBoot = (@($list | Where-Object { $_.Name -eq 'first-boot.json' }).Count -gt 0) }
        if ($folder -eq 'bin') {
            $script1 = @($list | Where-Object { $_.Name -eq 'first-boot.ps1' }) | Select-Object -First 1
            if ($null -ne $script1) { Add-Line ('RISE bin\first-boot.ps1: ' + $script1.Bytes + ' bytes, gewijzigd ' + (Format-Time $script1.Time)) }
            else { Add-Line 'RISE bin\first-boot.ps1: ONTBREEKT' }
            continue
        }
        if ($list.Count -eq 0) { Add-Line ('RISE ' + $folder + ': de map is leeg'); continue }
        foreach ($f in @($list | Select-Object -First 12)) { Add-Line ('RISE ' + $folder + '\' + $f.Name + ': ' + $f.Bytes + ' bytes, ' + (Format-Time $f.Time)) -Soft }
    }
    if ($hasFirstBoot) { Set-Signal -Name 'state' -Value 'present'; Add-Line 'RISE state\first-boot.json: aanwezig' }
    else { Set-Signal -Name 'state' -Value 'missing'; Add-Line 'RISE state\first-boot.json: ONTBREEKT (first-boot.ps1 schrijft het vlak na het starten)' }
}

# --- Delen 5 tot en met 7: de logboeken in C:\RISE\logs; ook voor deel 12 (de nieuwste, met minder regels) ---
function Add-LogTailLines {
    param([int] $Index, [int] $Count = 40)
    $files = Get-Data -Name 'RiseFiles' -Arguments @(Join-Path $root 'logs')
    if (-not $files.Ok) { Add-Line ('LOG ' + $Index + ': niet te lezen (' + $files.Error + ')'); $script:Empty = $true; return }
    $list = @()
    if ($files.Value.Exists) { $list = @($files.Value.Items | Where-Object { $null -ne $_ }) }
    if ($list.Count -lt $Index) {
        Add-Line ('LOG ' + $Index + ': geen logboek (er zijn ' + $list.Count + ' bestand(en) in logs)')
        $script:Empty = $true
        return
    }
    $file = $list[$Index - 1]
    Add-Line ('LOG ' + $Index + ': ' + $file.Name + ', ' + $file.Bytes + ' bytes, gewijzigd ' + (Format-Time $file.Time) + '; de laatste ' + $Count + ' regels (de datum staat alleen bij de eerste regel van een dag)')
    $tail = Get-Data -Name 'LogTail' -Arguments @($file.Path, $Count)
    if (-not $tail.Ok) { Add-Line ('LOG ' + $Index + ': niet te lezen (' + $tail.Error + ')'); return }
    $lines = @($tail.Value | Where-Object { $null -ne $_ })
    if ($lines.Count -eq 0) { Add-Line 'LOG: het bestand is leeg'; return }
    $script:DropOldest = $true
    $day = ''
    foreach ($line in $lines) {
        $text = [string] $line
        $m = [regex]::Match($text, '^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})[0-9.]*Z?\s+')
        if ($m.Success) {
            if ($m.Groups[1].Value -eq $day) { $text = $m.Groups[2].Value + ' ' + $text.Substring($m.Length) }
            $day = $m.Groups[1].Value
        }
        Add-Line ('| ' + $text) -Soft
    }
}

function Invoke-PartLog {
    param([int] $Index)
    Add-LogTailLines -Index $Index -Count 40
}

# --- Deel 8: fouten van het laatste uur ---
function Invoke-PartErrors {
    $now = Read-Value -Label 'FOUTEN tijd' -Name 'Now'
    if ($now -isnot [datetime]) { $now = Get-Date }
    $since = $now.AddHours(-1)
    foreach ($log in 'System', 'Application') {
        $r = Get-Data -Name 'Events' -Arguments @($log, $since)
        if (-not $r.Ok) { Add-Line ('FOUTEN ' + $log + ': niet te lezen (' + $r.Error + ')'); continue }
        $events = @($r.Value | Where-Object { $null -ne $_ })
        if ($events.Count -eq 0) { Add-Line ('FOUTEN ' + $log + ': geen fouten in het laatste uur'); continue }
        $groups = @($events | Group-Object { "$($_.Id)|$($_.Source)" })
        Add-Line ('FOUTEN ' + $log + ': ' + $events.Count + ' fout(en) in het laatste uur, ' + $groups.Count + ' soort(en); de nieuwste eerst, per id en bron')
        $ordered = @($groups | Sort-Object { @($_.Group | Sort-Object { $_.Time } -Descending)[0].Time } -Descending)
        foreach ($g in @($ordered | Select-Object -First 6)) {
            $newest = @($g.Group | Sort-Object { $_.Time } -Descending)[0]
            Add-Line ('FOUT ' + $log + ' id ' + $newest.Id + ' bron ' + $newest.Source + ' x' + $g.Count + ' ' + (Format-Time $newest.Time) + ': ' + (Get-Excerpt -Text $newest.Message -Max 200)) -Soft
        }
    }
}

# --- Deel 9: het logboek van PowerShell ---
function Invoke-PartPowerShell {
    $now = Read-Value -Label 'POWERSHELL tijd' -Name 'Now'
    if ($now -isnot [datetime]) { $now = Get-Date }
    $ev = Read-Value -Label 'POWERSHELL Microsoft-Windows-PowerShell/Operational' -Name 'PowerShellLog' -Arguments @($now.AddHours(-1))
    if ($null -eq $ev) { return }
    if (-not $ev.Enabled) { Add-Line 'POWERSHELL Microsoft-Windows-PowerShell/Operational: UIT of niet aanwezig; geen gebeurtenissen'; return }
    $list = @($ev.Events | Where-Object { $null -ne $_ })
    $skipped = 0
    if ($null -ne $ev.Skipped) { $skipped = [int] $ev.Skipped }
    Add-Line ('POWERSHELL Microsoft-Windows-PowerShell/Operational: aan; ' + $list.Count + ' gebeurtenis(sen) in het laatste uur (fouten, waarschuwingen en vermeldingen van first-boot); ' + $skipped + ' scriptblok-gebeurtenis(sen) (id 4104) overgeslagen')
    foreach ($e in @($list | Select-Object -First 16)) {
        Add-Line ('PS ' + (Format-Time $e.Time) + ' id ' + $e.Id + ' ' + $e.Level + ': ' + (Get-Excerpt -Text $e.Message -Max 170)) -Soft
    }
}

# --- Gedeelde regels voor de delen 10 en 12 ---
function Get-SinceTime {
    $since = $null
    if (Test-Path variable:RiseDiagnoseSinceUtc) {
        try { $since = ([datetime] ([string] $RiseDiagnoseSinceUtc)).ToUniversalTime() } catch { $since = $null }
    }
    return $since
}

function Add-MarkerLine {
    $marker = Read-Value -Label 'BASIS markering state\build-vm.marker' -Name 'MarkerExists' -Arguments @(Join-Path (Join-Path $root 'state') 'build-vm.marker')
    if ($null -eq $marker) { return }
    if ($marker) { Add-Line 'BASIS markering state\build-vm.marker: JA. first-boot.ps1 doet dan niets en schrijft niets (slaapstand van de bouw-VM).' }
    else { Add-Line 'BASIS markering state\build-vm.marker: nee' }
}

function Add-StateFileLines {
    $path = Join-Path (Join-Path $root 'state') 'first-boot.json'
    $r = Get-Data -Name 'StateFile' -Arguments @($path)
    if (-not $r.Ok) { Set-Signal -Name 'state' -Value 'unknown'; Add-Line ('STAAT first-boot.json: niet te lezen (' + $r.Error + ')'); return }
    $s = $r.Value
    if (-not $s.Exists) {
        Set-Signal -Name 'state' -Value 'missing'
        Add-Line 'STAAT first-boot.json: ONTBREEKT (first-boot.ps1 schrijft het vlak na het starten, voor de wachtlus op Entra)'
        return
    }
    Set-Signal -Name 'state' -Value 'present'
    Add-Line ('STAAT first-boot.json: AANWEZIG, ' + $s.Bytes + ' bytes, gewijzigd ' + (Format-Time $s.Time))
    if (-not [string]::IsNullOrEmpty([string] $s.Problem)) { Add-Line ('STAAT first-boot.json: niet te lezen als JSON (' + (Get-Excerpt -Text $s.Problem -Max 100) + ')'); return }
    $f = $s.Fields
    Add-Line ('STAAT result=' + $f.Result + ' failure=' + $f.Failure + ' attempts=' + $f.Attempts + ' pendingReboot=' + $f.Pending)
    foreach ($step in @($s.Steps | Select-Object -First 10)) { Add-Line ('STAAT stap ' + $step.Name + '=' + $step.Status + ' (' + $step.Code + ') ' + $step.Time) }
    # Het bewijs van stap 4b: de uitkomst, de tijden en de herstelstappen van de ladder; ontbreekt het veld, dan zegt de regel dat.
    $proof = $s['Proof']
    if ($null -eq $proof) {
        Add-Line 'STAAT appLockerProof: ONTBREEKT in first-boot.json (stap 4b is nog niet gedaan, of het image is van voor deze eigenschap)'
        return
    }
    Add-Line ('STAAT appLockerProof result=' + $proof.Result + ' code=' + $proof.Code + ' via=' + $proof.Via + ' seconds=' + $proof.Seconds + ' since=' + $proof.Since + ' finished=' + $proof.Finished + ' convertedTime=' + $(if ($proof.Converted) { $proof.Converted } else { 'null' }) + ' stappen=' + @($proof.Steps).Count)
    foreach ($proofStep in @($proof.Steps | Select-Object -First 8)) { Add-Line ('STAAT appLockerProof stap ' + $proofStep.Step + ' ok=' + $proofStep.Ok + ' after=' + $proofStep.After + ' detail=' + $proofStep.Detail) }
    if (@($proof.Steps).Count -gt 8) { Add-Line ('STAAT appLockerProof nog ' + (@($proof.Steps).Count - 8) + ' stappen niet getoond') }
}

function Add-BootLines {
    $since = Get-SinceTime
    $r = Get-Data -Name 'BootEvents' -Arguments @($since)
    if (-not $r.Ok) { Add-Line ('OPSTARTEN logboek System: niet te lezen (' + $r.Error + ')'); return }
    $items = @($r.Value.Items | Where-Object { $null -ne $_ })
    $from = 'sinds het begin van het logboek'
    if ($since -is [datetime]) { $from = 'sinds de uitrol van de VM (' + (Format-Time $since) + ')' }
    $kernel = @($items | Where-Object { $_.Id -eq 12 } | Sort-Object { $_.Time } -Descending)
    $started = @($items | Where-Object { $_.Id -eq 6005 })
    $stopped = @($items | Where-Object { $_.Id -eq 6006 })
    $dirty = @($items | Where-Object { $_.Id -eq 6008 })
    Add-Line ('OPSTARTEN ' + $from + ': Event 12 (Kernel-General, het besturingssysteem startte) x' + $kernel.Count + '; 6005 (logboekdienst gestart) x' + $started.Count + '; 6006 (netjes gestopt) x' + $stopped.Count + '; 6008 (onverwacht gestopt) x' + $dirty.Count)
    $times = @()
    foreach ($e in @($kernel | Select-Object -First 6)) { $times += (Format-Time $e.Time) }
    if ($times.Count -gt 0) { Add-Line ('OPSTARTEN de laatste Event 12, nieuwste eerst: ' + ($times -join '; ')) }
}

function Add-ClassicLogLines {
    $since = Get-SinceTime
    $r = Get-Data -Name 'ClassicLog' -Arguments @($since)
    if (-not $r.Ok) { Add-Line ('PSKLASSIEK logboek Windows PowerShell: niet te lezen (' + $r.Error + ')'); return }
    if (-not $r.Value.Enabled) { Add-Line 'PSKLASSIEK logboek Windows PowerShell: UIT, dus geen bewijs of de taak powershell startte'; return }
    $events = @($r.Value.Events | Where-Object { $null -ne $_ } | Sort-Object { $_.Time } -Descending)
    $apply = @($events | Where-Object { $_.HostApplication -match '(?i)\s-Apply(?![\w-])' })
    $plain = @($events | Where-Object { $_.HostApplication -notmatch '(?i)\s-Apply(?![\w-])' })
    Add-Line ('PSKLASSIEK Windows PowerShell, 400 en 403 met first-boot.ps1: ' + $events.Count + ' gebeurtenis(sen); met -Apply (de taak) ' + $apply.Count + '; zonder -Apply (het plan van deze diagnose) ' + $plain.Count)
    if ($apply.Count -eq 0) { Add-Line 'PSKLASSIEK geen gebeurtenis 400 of 403 met first-boot.ps1 en -Apply: in dit logboek staat geen start van de taak' }
    foreach ($e in @($apply | Select-Object -First 4)) { Add-Line ('PSKLASSIEK taak ' + (Format-Time $e.Time) + ' id ' + $e.Id + ': ' + [regex]::Replace([string] $e.HostApplication, 'catch \{.*\}', 'catch { ... }')) -Soft }
}

function Add-DirectoryLines {
    param([string] $Label, [string] $Path)
    $r = Get-Data -Name 'RiseItems' -Arguments @($Path)
    if (-not $r.Ok) { Add-Line ('LIJST ' + $Label + ': niet te lezen (' + $r.Error + ')'); return }
    if (-not $r.Value.Exists) { Add-Line ('LIJST ' + $Label + ': de map bestaat niet'); return }
    $list = @($r.Value.Items | Where-Object { $null -ne $_ })
    Add-Line ('LIJST ' + $Label + ': ' + $list.Count + ' onderdelen')
    foreach ($i in $list) {
        if ($i.Dir) { Add-Line ('LIJST ' + $Label + '\' + $i.Name + ': map, ' + $i.Items + ' bestand(en), ' + $i.Bytes + ' bytes') -Soft }
        else { Add-Line ('LIJST ' + $Label + '\' + $i.Name + ': ' + $i.Bytes + ' bytes, ' + (Format-Time $i.Time)) -Soft }
    }
}

function Add-FolderNamesLine {
    param([string] $Label, [string] $Folder)
    $r = Get-Data -Name 'RiseFiles' -Arguments @(Join-Path $root $Folder)
    if (-not $r.Ok) { Add-Line ('STAAT ' + $Label + ': niet te lezen (' + $r.Error + ')'); return }
    if (-not $r.Value.Exists) { Add-Line ('STAAT ' + $Label + ': de map bestaat niet'); return }
    $names = @()
    foreach ($f in @($r.Value.Items | Where-Object { $null -ne $_ } | Select-Object -First 8)) { $names += ($f.Name + ' ' + $f.Bytes + ' bytes') }
    if ($names.Count -eq 0) { Add-Line ('STAAT ' + $Label + ': leeg') } else { Add-Line ('STAAT ' + $Label + ': ' + ($names -join '; ')) }
}

# --- Deel 10: de opstarten en het klassieke logboek Windows PowerShell ---
function Invoke-PartBoots {
    Add-BootLines
    Add-ClassicLogLines
}

# --- Deel 11: C:\RISE\bin en C:\RISE\bin\lib ---
function Invoke-PartBin {
    Add-DirectoryLines -Label 'bin' -Path (Join-Path $root 'bin')
    Add-DirectoryLines -Label 'bin\lib' -Path (Join-Path (Join-Path $root 'bin') 'lib')
}

# --- Deel 12: de compacte staat, voor en na een experiment van de pipeline ---
function Invoke-PartState {
    Add-StateFileLines
    Add-MarkerLine
    Add-TaskLines -Brief
    Add-BootLines
    Add-ClassicLogLines
    Add-FolderNamesLine -Label 'state' -Folder 'state'
    Add-FolderNamesLine -Label 'logs' -Folder 'logs'
    Add-LogTailLines -Index 1 -Count 12
}

$final = ''
try {
    if ($part -lt 1 -or $part -gt $RiseDiagnoseMaxPart) {
        $final = 'RISE-DIAGNOSE {"ok":false,"reason":"part-unknown","part":' + $part + '}'
    }
    else {
        Initialize-Mask
        switch ($part) {
            1 { Invoke-PartBasis }
            2 { Invoke-PartTask }
            3 { Invoke-PartPlan }
            4 { Invoke-PartRise }
            5 { Invoke-PartLog -Index 1 }
            6 { Invoke-PartLog -Index 2 }
            7 { Invoke-PartLog -Index 3 }
            8 { Invoke-PartErrors }
            9 { Invoke-PartPowerShell }
            10 { Invoke-PartBoots }
            11 { Invoke-PartBin }
            12 { Invoke-PartState }
        }
        $emptyText = 'false'
        if ($script:Empty) { $emptyText = 'true' }
        $extra = ''
        if ($script:Signals.Count -gt 0) { $extra = ',' + ($script:Signals -join ',') }
        $final = 'RISE-DIAGNOSE {"ok":true,"part":' + $part + ',"empty":' + $emptyText + $extra + '}'
    }
}
catch {
    Add-Line ('DIAGNOSE deel ' + $part + ': mislukt (' + (Get-ErrorText -ErrorRecord $_) + ')')
    $final = 'RISE-DIAGNOSE {"ok":false,"reason":"unexpected-error","part":' + $part + '}'
}
Write-Report -Final $final
