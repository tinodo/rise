Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. Er draait GEEN sysprep. Hij toetst wat
# de gewone toets met een nepwereld niet kan toetsen: de echte providers van Prepare-Capture.ps1.
#   1. Een meting van de taak van het tijdelijke account met de echte providers, de echte wachtlus en de echte opruiming, met
#      cmd.exe en whoami in plaats van sysprep, als SYSTEM (zoals Run Command op de build-VM): met een opgeslagen wachtwoord (P1),
#      met S4U en het wachtwoord bij het registreren (S1) en met S4U zonder wachtwoord (S2). De meting schrijft regels METING en
#      RESULT; de eisen staan in 4. Het plan draait ook als SYSTEM.
#   2. Het plan (zonder -Apply) leest de echte machine, geeft alle controles en een geldige planregel en wijzigt niets.
#   3. De overige providers: de Store-autoupdate als DWORD 2 (daarna teruggezet), de RDP-waarde, de WinHTTP-proxy en de leesopdrachten.
#   4. De eis: een taak voor het tijdelijke account, als SYSTEM geregistreerd, draait met een verhoogd beheerderstoken (met een
#      opgeslagen wachtwoord en met S4U) en het account en de taak zijn na het opruimen weg. Gemeten, niet afgedwongen: het profiel van
#      het account blijft geladen staan (zie de README), ook met S4U, en dat is een waarschuwing van het script.
# De functies en de $script:-waarden komen uit het script zelf (de parser leest ze eruit), dus de toets draait de code die op de
# VM draait. Wat hij meet, staat in de uitvoer (regels METING); de README noemt het onder 'Wat niet is gemeten'.
$captureScript = Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1'
$liveTestFile = $PSCommandPath
$workspace = New-TestWorkspace
$script:MeasureFile = ''
$script:Measured = @{}
$script:SystemPlan = $null

# De functies en de toewijzingen aan $script: van het script, als tekst. Wie ze wil gebruiken, zet ze in zijn eigen scope met
# . ([scriptblock]::Create($tekst)).
function Get-ScriptDefinition {
    param([string] $Path)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw 'Prepare-Capture.ps1 parseert niet' }
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($statement in $ast.EndBlock.Statements) {
        if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
            [void] $result.Add($statement.Extent.Text)
        }
        elseif ($statement -is [System.Management.Automation.Language.AssignmentStatementAst] -and $statement.Left.Extent.Text.StartsWith('$script:')) {
            [void] $result.Add($statement.Extent.Text)
        }
    }
    return , $result.ToArray()
}

# De tekst van een paar functies van dit testbestand zelf, om ze samen met de functies van het script in het meetscript voor SYSTEM te zetten.
function Get-FunctionText {
    param([string] $Path, [string[]] $Name)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw 'het testbestand parseert niet' }
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($statement in $ast.EndBlock.Statements) {
        if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $Name -contains $statement.Name) { [void] $found.Add($statement.Extent.Text) }
    }
    if ($found.Count -ne $Name.Count) { throw 'niet alle functies van het meetscript staan in het testbestand' }
    return , $found.ToArray()
}

function Write-LiveFile {
    param([string] $Path, [string] $Text = 'x')
    [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [System.IO.File]::WriteAllText($Path, $Text)
}

function Get-Tree {
    param([string] $Path)
    $base = $Path.TrimEnd('\') + '\'
    $entries = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $ticks = 0
            $length = 0
            if (-not $_.PSIsContainer) { $ticks = $_.LastWriteTimeUtc.Ticks; $length = $_.Length }
            $_.FullName.Substring($base.Length) + '|' + $length + '|' + $ticks
        })
    return ($entries | Sort-Object) -join "`n"
}

# Wat een plan niet mag veranderen: de starttypes van de diensten (de status van wuauserv en usosvc wisselt vanzelf), de Store-autoupdate,
# het account en de taak van sysprep en de WinHTTP-proxy.
function Get-MachineSettings {
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($name in 'wuauserv', 'usosvc') {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($null -eq $service) { [void] $parts.Add($name + '=afwezig') } else { [void] $parts.Add($name + '=' + [string] $service.StartType) }
    }
    $store = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' -Name 'AutoDownload' -ErrorAction SilentlyContinue
    if ($null -eq $store) { [void] $parts.Add('store=afwezig') } else { [void] $parts.Add('store=' + [string] $store.AutoDownload) }
    [void] $parts.Add('account=' + [bool] (Get-LocalUser -Name 'rise-sysprep' -ErrorAction SilentlyContinue))
    [void] $parts.Add('taak=' + [bool] (Get-ScheduledTask -TaskName 'RISE Sysprep' -ErrorAction SilentlyContinue))
    [void] $parts.Add('proxy=' + ((& (Join-Path $env:WINDIR 'System32\netsh.exe') winhttp show proxy | Out-String) -replace '\s+', ' ').Trim())
    return ($parts -join ';')
}

# Een regel voor de log. In het meetscript voor SYSTEM (waar $script:MeasureFile gezet is) gaat ze naar het uitvoerbestand dat de toets
# daarna leest; anders naar de log.
function Write-Meting {
    param([string] $Text)
    $line = [string] ($Text -replace '[^\x20-\x7E]', '?')
    if ($script:MeasureFile) { [System.IO.File]::AppendAllText($script:MeasureFile, $line + "`r`n") }
    else { $line | Out-Host }
}

function Get-Prop {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return '(afwezig)' }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return '(afwezig)' }
    return [string] $property.Value
}

# De gebeurtenissen van de User Profile Service sinds een tijdstip (onder meer 1530: de registerbestanden zijn nog in gebruik en het
# noemt het proces dat een handle vasthoudt), hoogstens tien, elk ingekort. Uit het logboek Application alleen wat met profielen te
# maken heeft; uit een ander logboek (bijvoorbeeld het operationele logboek van de User Profile Service) alles.
function Get-ProfileEvents {
    param([datetime] $Since, [string] $LogName = 'Application')
    $lines = New-Object System.Collections.Generic.List[string]
    try {
        $entries = @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; StartTime = $Since } -ErrorAction Stop)
        foreach ($entry in $entries) {
            if ($LogName -eq 'Application' -and $entry.ProviderName -notlike '*Profile*' -and @(1511, 1515, 1530, 1542) -notcontains [int] $entry.Id) { continue }
            $text = ([string] $entry.Message) -replace '\s+', ' '
            if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }
            [void] $lines.Add('id ' + $entry.Id + ' ' + $entry.ProviderName + ': ' + $text)
        }
    }
    catch {
        [void] $lines.Add('geen gebeurtenissen in ' + $LogName + ': ' + ([string] $_.Exception.Message).Trim())
    }
    return , @($lines | Select-Object -First 10)
}

# De staat van het profiel van een account na een taak: Win32_UserProfile, ProfileList, de hive in HKEY_USERS, de profielmappen, de
# aanmeldsessies en de processen van het account. Een fout hier is geen fout van de toets: ze wordt als METING getoond.
function Get-ProfileEvidence {
    param([string] $Sid, [string] $Name)
    $facts = @{ profileExists = 'False'; profileLoaded = 'False'; hiveLoaded = 'False'; profileListKey = 'False'; profileFolder = 'False'; sessions = '0'; processes = '0' }
    try {
        $found = @(Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction Stop)
        if ($found.Count -gt 0) {
            $facts['profileExists'] = 'True'
            $facts['profileLoaded'] = [string] $found[0].Loaded
            Write-Meting ('METING: Win32_UserProfile: Loaded=' + (Get-Prop $found[0] 'Loaded') + ' Status=' + (Get-Prop $found[0] 'Status') + ' LocalPath=' + (Get-Prop $found[0] 'LocalPath'))
        }
        else {
            Write-Meting 'METING: Win32_UserProfile: geen profiel'
        }
        $facts['hiveLoaded'] = [string] (Test-Path -LiteralPath ('Registry::HKEY_USERS\' + $Sid))
        $list = Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $Sid) -ErrorAction SilentlyContinue
        if ($null -ne $list) {
            $facts['profileListKey'] = 'True'
            Write-Meting ('METING: ProfileList: State=' + (Get-Prop $list 'State') + ' RefCount=' + (Get-Prop $list 'RefCount') + ' ProfileImagePath=' + (Get-Prop $list 'ProfileImagePath'))
        }
        else {
            Write-Meting 'METING: ProfileList: de sleutel ontbreekt'
        }
        $folders = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -Force -Filter ($Name + '*') -ErrorAction SilentlyContinue)
        $facts['profileFolder'] = [string] ($folders.Count -gt 0)
        $sessions = @(Get-CimInstance -ClassName Win32_LoggedOnUser | Where-Object { $_.Antecedent.Name -eq $Name } | ForEach-Object { [string] $_.Dependent.LogonId })
        $facts['sessions'] = [string] $sessions.Count
        $owned = New-Object System.Collections.Generic.List[string]
        foreach ($process in @(Get-CimInstance -ClassName Win32_Process)) {
            $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
            if ($null -ne $owner -and [string] $owner.Sid -eq $Sid) { [void] $owned.Add($process.Name + '(' + $process.ProcessId + ')') }
        }
        $facts['processes'] = [string] $owned.Count
        Write-Meting ('METING: aanmeldsessies ' + $sessions.Count + ' (' + ($sessions -join ',') + '), processen ' + $owned.Count + ' ' + ($owned -join ', '))
    }
    catch {
        Write-Meting ('METING: de diagnose van het profiel mislukte: ' + ([string] $_.Exception.Message).Trim())
    }
    return $facts
}

# Meet een taak voor een tijdelijk account met de echte providers, de echte wachtlus en de echte opruiming van Prepare-Capture.ps1,
# met cmd.exe en whoami in plaats van sysprep: lukt het registreren (en met welk logontype en met of zonder wachtwoord), met welk
# token draait de taak (whoami) en wat blijft er na afloop over van de aanmeldsessie, de hive en het profiel. Schrijft regels METING
# en regels RESULT <id> <sleutel>=<waarde>; geeft dezelfde waarden terug. Gooit nooit: wat misgaat, staat als sleutel error.
function Measure-TaskLogon {
    param([string] $Id, [string] $Logon, [bool] $WithPassword, [string] $Directory)
    $AccountName = 'rise-lt-' + $Id.ToLowerInvariant()
    $TaskName = 'RISE LiveTest ' + $Id
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $facts = @{}
    $tempSecret = ''
    function Add-Fact {
        param([string] $Key, $Value)
        $text = [string] $Value
        if ($tempSecret) { $text = $text.Replace($tempSecret, '***') }
        $facts[$Key] = $text
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + $text)
    }
    Write-Meting ('METING: [' + $Id + '] logontype ' + $Logon + ', wachtwoord bij het registreren: ' + $WithPassword + ', als ' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $script:Lines.Clear()
    $p = New-DefaultProvider
    $tempSecret = New-RandomPassword
    [void] $script:Secrets.Add($tempSecret)
    $since = Get-Date
    $userFile = Join-Path $Directory ($Id + '-user.csv')
    $groupsFile = Join-Path $Directory ($Id + '-groups.csv')
    $sid = ''
    try {
        [void] (Remove-TempAccount -P $p)
        $script:Lines.Clear()
        & $p['CreateAccount'] $AccountName $tempSecret
        $sid = [string] (& $p['GetAccount'] $AccountName).Sid
        Add-Fact 'sid' $sid
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $arguments = '/c "whoami /user /fo csv /nh > ' + $userFile + ' & whoami /groups /fo csv /nh > ' + $groupsFile + '"'
        $xml = (New-SysprepTaskXml -Account $full -SysprepPath $cmd -Arguments $arguments -LogonType $Logon) -join "`r`n"
        $storedSecret = $null
        if ($WithPassword) { $storedSecret = $tempSecret }
        $registered = $true
        try { & $p['RegisterTask'] $TaskName $xml $full $storedSecret $Logon } catch { $registered = $false; Add-Fact 'registerError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        Add-Fact 'registered' $registered
        if ($registered) {
            $waitProvider = @{}
            foreach ($key in $p.Keys) { $waitProvider[$key] = $p[$key] }
            $getTask = $p['GetTask']
            $watchedTask = $TaskName
            $waitProvider['GetImageState'] = {
                $task = & $getTask $watchedTask
                if ($null -ne $task -and [string] $task.State -eq 'Ready' -and $null -ne $task.LastTaskResult -and [int64] $task.LastTaskResult -eq 0) { return 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE' }
                return 'IMAGE_STATE_COMPLETE'
            }.GetNewClosure()
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            & $p['StartTask'] $TaskName
            $outcome = Wait-ForSysprep -P $waitProvider
            Add-Fact 'outcome' $outcome
            Add-Fact 'seconds' ([int] $watch.Elapsed.TotalSeconds)
            $final = & $p['GetTask'] $TaskName
            Add-Fact 'taskResult' (Get-TaskResultText $final.LastTaskResult)
            foreach ($line in $script:Lines) { Write-Meting ('METING: [' + $Id + '] wachtlus: ' + $line) }
            $script:Lines.Clear()

            $userText = ''
            if ([System.IO.File]::Exists($userFile)) { $userText = [System.IO.File]::ReadAllText($userFile) }
            $groupsText = ''
            if ([System.IO.File]::Exists($groupsFile)) { $groupsText = [System.IO.File]::ReadAllText($groupsFile) }
            Add-Fact 'evidenceFiles' ($userText.Length -gt 0 -and $groupsText.Length -gt 0)
            $userSid = ''
            $userRows = @($userText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Sid')
            if ($userRows.Count -gt 0) { $userSid = [string] $userRows[0].Sid }
            Add-Fact 'userIsAccount' ($userSid -eq $sid)
            $groups = @($groupsText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Type', 'Sid', 'Attributes')
            Add-Fact 'highIntegrity' (@($groups | Where-Object { $_.Sid -eq 'S-1-16-12288' }).Count -gt 0)
            $adminRows = @($groups | Where-Object { $_.Sid -eq 'S-1-5-32-544' })
            $adminAttributes = ''
            if ($adminRows.Count -gt 0) { $adminAttributes = [string] $adminRows[0].Attributes }
            Write-Meting ('METING: [' + $Id + '] Administrators in het token: ' + $adminAttributes)
            Add-Fact 'administratorsEnabled' ($adminAttributes -match 'Enabled group' -and $adminAttributes -notmatch 'deny only')

            $evidence = Get-ProfileEvidence -Sid $sid -Name $AccountName
            foreach ($key in @($evidence.Keys | Sort-Object)) { Add-Fact $key $evidence[$key] }
            foreach ($line in (Get-ProfileEvents -Since $since)) { Write-Meting ('METING: [' + $Id + '] gebeurtenis ' + $line) }
            foreach ($line in (Get-ProfileEvents -Since $since -LogName 'Microsoft-Windows-User Profile Service/Operational')) { Write-Meting ('METING: [' + $Id + '] profielservice ' + $line) }
        }
    }
    catch {
        Add-Fact 'error' (([string] $_.Exception.Message) -replace '\s+', ' ')
    }
    finally {
        $codes = @()
        try { $codes = ConvertTo-List (Remove-TempAccount -P $p) } catch { Add-Fact 'cleanupError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        Add-Fact 'cleanupCodes' ($codes -join ',')
        foreach ($line in $script:Lines) { Write-Meting ('METING: [' + $Id + '] opruimen: ' + $line) }
        $script:Lines.Clear()
        try {
            $leftAccounts = 0
            foreach ($name in (ConvertTo-List (& $p['GetRiseAccounts']))) { if ([string] $name -eq $AccountName) { $leftAccounts++ } }
            $leftProfiles = 0
            foreach ($path in (ConvertTo-List (& $p['GetRiseProfileLeftovers']))) {
                if (([System.IO.Path]::GetFileName(([string] $path).TrimEnd('\'))) -like ($AccountName + '*')) { $leftProfiles++ }
            }
            Add-Fact 'leftAccounts' $leftAccounts
            Add-Fact 'leftProfiles' $leftProfiles
        }
        catch {
            Add-Fact 'leftError' (([string] $_.Exception.Message) -replace '\s+', ' ')
        }
    }
    return $facts
}

# Draait een script als SYSTEM, zoals Run Command op de bouw-VM, met een eenmalige taak, en geeft de regels terug die het script naar
# het uitvoerbestand schreef (de laatste is KLAAR). Een taak die niet klaar komt, wordt gestopt.
function Invoke-AsSystem {
    param([string] $ScriptText, [string] $Directory, [int] $TimeoutSeconds)
    [void] [System.IO.Directory]::CreateDirectory($Directory)
    $scriptPath = Join-Path $Directory 'measure.ps1'
    $outPath = Join-Path $Directory 'out.txt'
    [System.IO.File]::WriteAllText($scriptPath, $ScriptText)
    $tokens = $null
    $errors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw ('het meetscript parseert niet: ' + $errors[0].Message + ' (regel ' + $errors[0].Extent.StartLineNumber + ')') }
    $taskName = 'RISE LiveSystem'
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $powershell -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $scriptPath + '"')
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 12) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    [void] (Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force)
    $taskResult = $null
    $finished = $false
    try {
        Start-ScheduledTask -TaskName $taskName
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
            Start-Sleep -Seconds 3
            $text = ''
            try { if ([System.IO.File]::Exists($outPath)) { $text = [System.IO.File]::ReadAllText($outPath) } } catch { $text = '' }
            if ($text.Contains('KLAAR')) { $finished = $true; break }
            $task = Get-ScheduledTask -TaskName $taskName
            $info = Get-ScheduledTaskInfo -TaskName $taskName
            if ([string] $task.State -eq 'Ready' -and [int64] $info.LastTaskResult -ne 267011L -and $watch.Elapsed.TotalSeconds -gt 15) { break }
        }
        # Even wachten tot de taak zelf klaar is, zodat het resultaat te lezen is.
        for ($i = 0; $i -lt 10; $i++) {
            if ([string] (Get-ScheduledTask -TaskName $taskName).State -ne 'Running') { break }
            Start-Sleep -Seconds 3
        }
        if ([string] (Get-ScheduledTask -TaskName $taskName).State -eq 'Running') { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue }
        $taskResult = [int64] (Get-ScheduledTaskInfo -TaskName $taskName).LastTaskResult
    }
    finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    }
    $lines = @()
    if ([System.IO.File]::Exists($outPath)) { $lines = @([System.IO.File]::ReadAllLines($outPath)) }
    return [pscustomobject]@{ Lines = $lines; TaskResult = $taskResult; Finished = $finished }
}

try {
    # De toets van het plan staat hier als scriptblok en draait pas na de meting hieronder: een fout in een toets stopt de rest van het
    # bestand en de meting is het kostbaarste deel van de run.
    $planAction = {
        $directory = Join-Path $workspace 'plan'
        Write-LiveFile (Join-Path $directory 'Temp\oud.tmp') 'x'
        $before = Get-MachineSettings
        $treeBefore = Get-Tree $directory

        $global:LASTEXITCODE = $null
        $lines = @(& $captureScript -Root (Join-Path $directory 'RISE') -StagingRoot (Join-Path $directory 'RISE-build') -TempDirectory @((Join-Path $directory 'Temp')) | ForEach-Object { [string] $_ })
        $exit = $global:LASTEXITCODE
        foreach ($line in $lines) { if (-not $line.StartsWith('XML: ')) { ('METING: ' + $line) | Out-Host } }

        Assert-Equal 0 $exit 'een plan geeft afsluitcode 0'
        $last = $lines[$lines.Count - 1]
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true}' $last 'op de runner ontbreekt de staat van de lockdown: dat is de eerste reden'
        Assert-Equal 1 @($lines | Where-Object { $_.StartsWith('RISE-CAPTURE ') }).Count 'precies een resultaatregel'
        foreach ($line in $lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }

        $checks = @{}
        foreach ($line in $lines) {
            $match = [regex]::Match($line, '^CONTROLE ([a-z0-9-]+): (OK|FOUT ([a-z0-9-]+))')
            if ($match.Success) {
                $outcome = 'OK'
                if ($match.Groups[3].Success) { $outcome = $match.Groups[3].Value }
                $checks[$match.Groups[1].Value] = $outcome
            }
        }
        $expectedChecks = @('proces-64-bit', 'lockdown-klaar', 'bouw-markering', 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'eerste-start-taak', 'bouwmap-weg', 'geen-herstart-nodig', 'geen-openstaande-servicing',
            'geen-extensies', 'bitlocker-ontsleuteld', 'dvd-driver-aan', 'vm-agent-aanwezig', 'image-state-klaar', 'geen-rise-resten', 'aanmeldrecht-batchtaak', 'sysprep')
        foreach ($name in $expectedChecks) {
            Assert-True ($checks.ContainsKey($name)) "de controle $name staat in de uitvoer"
        }
        Assert-Equal $expectedChecks.Count $checks.Count 'het plan toont alle controles en geen andere, ook als de eerste al faalt'
        Assert-Equal 18 $checks.Count 'achttien controles'
        Assert-Equal 'lockdown-state-missing' $checks['lockdown-klaar'] 'de staat van de lockdown ontbreekt in de tijdelijke map'
        Assert-Equal 'build-marker-missing' $checks['bouw-markering'] 'de markering van de bouw-VM ontbreekt in de tijdelijke map'
        foreach ($name in 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'bouwmap-weg') { Assert-Equal 'OK' $checks[$name] "controle $name in een lege tijdelijke map" }
        Assert-True (@('OK', 'first-boot-task-missing', 'first-boot-task-disabled', 'first-boot-task-running') -contains $checks['eerste-start-taak']) 'de echte taaklezer geeft een bekende uitkomst'
        Assert-True ($checks['bitlocker-ontsleuteld'] -ne 'bitlocker-unknown') 'de BitLocker-lezer (WMI) geeft een uitkomst: een naamruimte die ontbreekt telt als niets versleuteld'
        Assert-True (@('OK', 'sysprep-running') -contains $checks['sysprep']) 'sysprep.exe bestaat op de runner en draait niet'
        Assert-True ($checks['geen-rise-resten'] -ne 'rise-leftovers-unknown') 'de lijsten met rise-accounts en -profielen zijn te lezen'

        # Een eigen lezing van de rechten, onafhankelijk van het script: het oordeel over het recht moet erbij passen.
        Assert-True ($checks['aanmeldrecht-batchtaak'] -ne 'user-rights-unreadable') 'de gebruikersrechten zijn te lezen (secedit /export)'
        $inf = Join-Path $workspace 'secedit\rights.inf'
        [void] [System.IO.Directory]::CreateDirectory((Split-Path -Parent $inf))
        $null = & (Join-Path $env:WINDIR 'System32\secedit.exe') /export /cfg $inf /areas USER_RIGHTS
        $rights = [System.IO.File]::ReadAllText($inf)
        $batch = [regex]::Match($rights, '(?m)^SeBatchLogonRight\s*=\s*(.*)$')
        $administrators = ($batch.Success -and $batch.Groups[1].Value.Contains('*S-1-5-32-544'))
        ('METING: SeBatchLogonRight in de export: ' + $batch.Groups[1].Value + ' => Administrators ' + $administrators) | Out-Host
        if ($administrators) { Assert-True ($checks['aanmeldrecht-batchtaak'] -ne 'batch-logon-right-missing') 'Administrators hebben het recht en het script ziet dat' }
        else { Assert-Equal 'batch-logon-right-missing' $checks['aanmeldrecht-batchtaak'] 'Administrators hebben het recht niet en het script ziet dat' }

        Assert-True ($lines -contains 'PLAN: account rise-sysprep maken (lid van Administrators, willekeurig wachtwoord van 32 tekens, nergens getoond)') 'het plan noemt het account'
        $xmlText = (($lines | Where-Object { $_.StartsWith('XML: ') } | ForEach-Object { $_.Substring(5) }) -join "`r`n")
        $xml = [xml] ($xmlText -replace 'encoding="UTF-16"', 'encoding="UTF-8"')
        Assert-Equal 'Password' $xml.Task.Principals.Principal.LogonType 'de taak in het plan heeft het logontype Password (S4U kan met -TaskLogonType)'
        Assert-Equal 'HighestAvailable' $xml.Task.Principals.Principal.RunLevel 'met de hoogste rechten'
        Assert-True ($xml.Task.Actions.Exec.WorkingDirectory -like '*\System32\Sysprep') 'met de Sysprep-map als werkmap'
        Assert-Equal 1 @($lines | Where-Object { $_ -cmatch '^PLAN: de waarde SSLCertificateSHA1Hash onder .*RDP-Tcp verwijderen als ze bestaat \(nu (aanwezig|ontbreekt)\)$' }).Count 'het plan noemt de RDP-certificaatverwijzing'
        Assert-Equal 1 @($lines | Where-Object { $_ -cmatch '^PLAN: de markering .*build-vm\.marker verwijderen als laatste actie voor de taak start \(nu afwezig\)' }).Count 'het plan noemt het weghalen van de markering'
        Assert-Equal 1 @($lines | Where-Object { $_ -cmatch '^PLAN: wachten tot de VM 120 seconden draait, .* \(nu [0-9]+ seconden\)$' }).Count 'het plan noemt hoe lang de VM draait (de echte opstarttijd is te lezen)'

        # De fase Mark als plan, met de echte lezers van het register voor de diagnose van een openstaande herstart.
        $global:LASTEXITCODE = $null
        $markLines = @(& $captureScript -Phase Mark -Root (Join-Path $directory 'RISE') -StagingRoot (Join-Path $directory 'RISE-build') -TempDirectory @((Join-Path $directory 'Temp')) | ForEach-Object { [string] $_ })
        $markExit = $global:LASTEXITCODE
        foreach ($line in $markLines) { ('METING: [Mark] ' + $line) | Out-Host }
        Assert-Equal 0 $markExit 'het plan van de fase Mark geeft afsluitcode 0'
        Assert-Equal 'RISE-MARK {"ok":false,"reason":"lockdown-state-missing","plan":true}' $markLines[$markLines.Count - 1] 'op de runner ontbreekt de staat van de lockdown: dat is de eerste reden'
        Assert-Equal 1 @($markLines | Where-Object { $_.StartsWith('RISE-') }).Count 'precies een resultaatregel'
        foreach ($line in $markLines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line); Assert-True ($line.Length -le 200) 'hoogstens 200 tekens' }
        Assert-Equal 0 @($markLines | Where-Object { $_ -match 'bouw-markering' }).Count 'de fase Mark eist de markering niet'
        $diagnosis = @($markLines | Where-Object { $_.StartsWith('DIAGNOSE herstart: ') })
        Assert-True ($diagnosis.Count -ge 3) 'de diagnose van de herstart staat erbij'
        Assert-True ($diagnosis[0] -cmatch '^DIAGNOSE herstart: CBS RebootPending (ja|nee), RebootInProgress (ja|nee), PackagesPending (ja|nee)') 'de CBS-sleutels zijn gelezen'
        Assert-True ($diagnosis[1] -cmatch '^DIAGNOSE herstart: Windows Update RebootRequired (ja|nee)') 'de sleutel van Windows Update is gelezen'
        Assert-True (@($diagnosis | Where-Object { $_ -match 'niet te lezen|onbekend' }).Count -eq 0) 'elke bron van de diagnose is op de runner te lezen'
        Assert-Equal 1 @($markLines | Where-Object { $_ -cmatch '^PLAN: de markering .*build-vm\.marker schrijven \(nu afwezig\)' }).Count 'het plan noemt de markering'

        Assert-Equal $before (Get-MachineSettings) 'de diensten, de Store-autoupdate, het account, de taak en de proxy zijn ongewijzigd'
        Assert-Equal $treeBefore (Get-Tree $directory) 'de tijdelijke map is ongewijzigd'
    }

    # Geen toets maar een meting: de taak van het tijdelijke account met de echte providers als SYSTEM, want zo draait Prepare-Capture.ps1 in
    # Run Command. P1 is een opgeslagen wachtwoord (logontype Password, de standaard), S1 is S4U met het wachtwoord bij het registreren en
    # S2 is S4U zonder wachtwoord (de Taakplanner weigert dat voor een ander account: Learn, Security Contexts for Tasks). Het plan draait
    # ook als SYSTEM. De uitkomsten staan in $script:Measured en worden in de toets hieronder getoetst.
    Invoke-ImageTest -Name 'Live: meting van de taak van het tijdelijke account als SYSTEM: een opgeslagen wachtwoord en S4U' -Action {
        foreach ($definition in (Get-ScriptDefinition $captureScript)) { . ([scriptblock]::Create($definition)) }
        $script:PollSeconds = 2
        $script:TimeoutSeconds = 150
        $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        try {
            $helpers = Get-FunctionText -Path $liveTestFile -Name @('Write-Meting', 'Get-Prop', 'Get-ProfileEvents', 'Get-ProfileEvidence', 'Measure-TaskLogon')
            $outPath = Join-Path $directory 'out.txt'
            $text = New-Object System.Collections.Generic.List[string]
            [void] $text.Add('Set-StrictMode -Version Latest')
            [void] $text.Add('$ErrorActionPreference = ''Stop''')
            [void] $text.Add('$script:MeasureFile = ''' + $outPath + '''')
            foreach ($definition in (Get-ScriptDefinition $captureScript)) { [void] $text.Add($definition) }
            foreach ($helper in $helpers) { [void] $text.Add($helper) }
            foreach ($line in @(
                    '$script:PollSeconds = 2',
                    '$script:TimeoutSeconds = 150',
                    '$TaskName = ''RISE LiveTest''',
                    '$AccountName = ''rise-livetest''',
                    '$Apply = $true',
                    '$TaskLogonType = ''Password''',
                    '$RequireProfileRemoval = $false',
                    '$WindowsDirectory = $env:WINDIR',
                    'try {',
                    '    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()',
                    '    Write-Meting (''METING: het meetscript draait als '' + $identity.Name + '' (SYSTEM: '' + $identity.IsSystem + '')'')',
                    '    $global:LASTEXITCODE = $null',
                    ('    $planOutput = @(& ''' + $captureScript + ''' -Root ''' + (Join-Path $directory 'RISE') + ''' -StagingRoot ''' + (Join-Path $directory 'RISE-build') + ''' -TempDirectory @(''' + (Join-Path $directory 'Temp') + ''') | ForEach-Object { [string] $_ })'),
                    '    Write-Meting (''PLANEXIT '' + $global:LASTEXITCODE)',
                    '    foreach ($line in $planOutput) { if (-not $line.StartsWith(''XML: '')) { Write-Meting (''PLAN '' + $line) } }',
                    ('    [void] (Measure-TaskLogon -Id ''P1'' -Logon ''Password'' -WithPassword $true -Directory ''' + $directory + ''')'),
                    ('    [void] (Measure-TaskLogon -Id ''S1'' -Logon ''S4U'' -WithPassword $true -Directory ''' + $directory + ''')'),
                    ('    [void] (Measure-TaskLogon -Id ''S2'' -Logon ''S4U'' -WithPassword $false -Directory ''' + $directory + ''')'),
                    '}',
                    'catch {',
                    '    Write-Meting (''FOUT in het meetscript: '' + $_.Exception.Message)',
                    '}',
                    'finally {',
                    '    Write-Meting ''KLAAR''',
                    '}')) { [void] $text.Add($line) }

            $run = Invoke-AsSystem -ScriptText ($text -join "`r`n") -Directory $directory -TimeoutSeconds 420
            ('METING: het meetscript als SYSTEM: klaar ' + $run.Finished + ', resultaat van de taak 0x' + ([int64] $run.TaskResult).ToString('x') + ', ' + $run.Lines.Count + ' regels') | Out-Host
            $plan = New-Object System.Collections.Generic.List[string]
            $planExit = ''
            foreach ($line in $run.Lines) {
                $result = [regex]::Match($line, '^RESULT (\S+) (\w+)=(.*)$')
                if ($result.Success) {
                    $id = $result.Groups[1].Value
                    if (-not $script:Measured.ContainsKey($id)) { $script:Measured[$id] = @{} }
                    $script:Measured[$id][$result.Groups[2].Value] = $result.Groups[3].Value
                    ('METING: [SYSTEM] ' + $line) | Out-Host
                    continue
                }
                if ($line.StartsWith('PLANEXIT ')) { $planExit = $line.Substring(9); continue }
                if ($line.StartsWith('PLAN ')) { [void] $plan.Add($line.Substring(5)); ('METING: [plan als SYSTEM] ' + $line.Substring(5)) | Out-Host; continue }
                ('METING: [SYSTEM] ' + $line) | Out-Host
            }
            $script:SystemPlan = [pscustomobject]@{ Lines = $plan.ToArray(); Exit = $planExit }
        }
        catch {
            ('METING: de meting mislukte: ' + $_.Exception.Message) | Out-Host
        }
        finally {
            foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'RISE LiveTest*' -or $_.TaskName -eq 'RISE LiveSystem' })) {
                Unregister-ScheduledTask -TaskName $task.TaskName -Confirm:$false -ErrorAction SilentlyContinue
            }
            foreach ($user in @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lt-*' })) { Remove-LocalUser -Name $user.Name -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
        Assert-Equal 0 @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -like 'RISE LiveTest*' -or $_.TaskName -eq 'RISE LiveSystem' }).Count 'er blijft geen taak van de meting staan'
        Assert-Equal 0 @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lt-*' }).Count 'er blijft geen account van de meting staan'
    }

    Invoke-ImageTest -Name 'Live: Prepare-Capture zonder -Apply leest de echte machine, geeft alle controles en een geldige planregel en wijzigt niets' -Action $planAction

    Invoke-ImageTest -Name 'Live: de echte providers voor de Store-autoupdate, de RDP-waarde, de WinHTTP-proxy en de leesopdrachten' -Action {
        foreach ($definition in (Get-ScriptDefinition $captureScript)) { . ([scriptblock]::Create($definition)) }
        $p = New-DefaultProvider
        $key = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
        $keyExisted = Test-Path -LiteralPath $key
        $old = Get-ItemProperty -LiteralPath $key -Name 'AutoDownload' -ErrorAction SilentlyContinue
        try {
            & $p['SetRegistryValue'] $key 'AutoDownload' 2
            Assert-Equal '2' ([string] (& $p['GetRegistryValue'] $key 'AutoDownload')) 'de Store-autoupdate is 2'
            Assert-Equal 'DWord' ([string] (Get-Item -LiteralPath $key).GetValueKind('AutoDownload')) 'als DWORD'
            & $p['SetRegistryValue'] $key 'AutoDownload' 2
            Assert-Equal '2' ([string] (& $p['GetRegistryValue'] $key 'AutoDownload')) 'een tweede keer schrijven mag'
        }
        finally {
            if ($null -ne $old) { Set-ItemProperty -LiteralPath $key -Name 'AutoDownload' -Value ([int] $old.AutoDownload) }
            else {
                Remove-ItemProperty -LiteralPath $key -Name 'AutoDownload' -ErrorAction SilentlyContinue
                if (-not $keyExisted) { Remove-Item -LiteralPath $key -ErrorAction SilentlyContinue }
            }
        }
        Assert-True ($null -eq (& $p['GetRegistryValue'] 'HKLM:\SOFTWARE\Policies\Microsoft\RiseDoesNotExist' 'Nope')) 'een waarde die niet bestaat geeft niets'

        # De RDP-certificaatverwijzing is een REG_BINARY: lezen geeft een waarde (ook een lege), verwijderen laat de rest van de sleutel staan.
        $scratch = 'HKLM:\SOFTWARE\RiseLiveTestScratch'
        [void] (New-Item -Path $scratch -Force)
        try {
            [void] (New-ItemProperty -LiteralPath $scratch -Name 'SSLCertificateSHA1Hash' -PropertyType Binary -Value ([byte[]] (1, 2, 3, 4)) -Force)
            [void] (New-ItemProperty -LiteralPath $scratch -Name 'Andere' -PropertyType DWord -Value 7 -Force)
            Assert-True ($null -ne (& $p['GetRegistryValue'] $scratch 'SSLCertificateSHA1Hash')) 'een binaire waarde is te lezen'
            & $p['RemoveRegistryValue'] $scratch 'SSLCertificateSHA1Hash'
            Assert-True ($null -eq (& $p['GetRegistryValue'] $scratch 'SSLCertificateSHA1Hash')) 'de waarde is weg'
            Assert-Equal '7' ([string] (& $p['GetRegistryValue'] $scratch 'Andere')) 'een andere waarde in de sleutel blijft'
            $failed = $false
            try { & $p['RemoveRegistryValue'] $scratch 'SSLCertificateSHA1Hash' } catch { $failed = $true }
            Assert-True $failed 'een waarde die er niet is verwijderen geeft een fout (het script kijkt eerst of ze bestaat)'
        }
        finally {
            Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
        }

        & $p['ResetWinHttpProxy']
        'METING: netsh winhttp reset proxy is gelukt' | Out-Host

        $state = & $p['GetImageState']
        ('METING: ImageState: ' + $state) | Out-Host
        Assert-True ($state -is [string]) 'ImageState is tekst'
        $volumes = & $p['GetEncryptedVolumes']
        foreach ($volume in @($volumes)) { ('METING: volume ' + $volume.Volume + ' ConversionStatus ' + $volume.ConversionStatus) | Out-Host }
        $rights = & $p['GetUserRights']
        Assert-True ($rights -is [hashtable]) 'de gebruikersrechten zijn een hashtable'
        ('METING: ' + $rights.Keys.Count + ' rechten in de export van secedit') | Out-Host
        $service = & $p['GetService'] 'wuauserv'
        ('METING: wuauserv bestaat ' + $service.Exists + ', status ' + $service.Status + ', start ' + $service.StartType) | Out-Host
        Assert-True ($service.Exists -is [bool]) 'GetService geeft Exists'
        $agent = & $p['GetService'] 'WindowsAzureGuestAgent'
        ('METING: WindowsAzureGuestAgent bestaat ' + $agent.Exists) | Out-Host
        Assert-True ((& $p['ProcessRunning'] 'RiseDoesNotRun') -eq $false) 'een proces dat niet draait'
        Assert-True ($null -eq (& $p['GetTask'] 'RISE Bestaat Niet')) 'een taak die niet bestaat geeft niets'
        Assert-True ($null -eq (& $p['GetAccount'] 'rise-bestaatniet')) 'een account dat niet bestaat geeft niets'
        Assert-True ($null -eq (& $p['GetProfile'] 'S-1-5-21-1-2-3-9999')) 'een profiel dat niet bestaat geeft niets'
        Assert-True ((& $p['RegistryKeyExists'] 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion') -eq $true) 'een sleutel die bestaat'
        $accounts = ConvertTo-List (& $p['GetRiseAccounts'])
        $leftovers = ConvertTo-List (& $p['GetRiseProfileLeftovers'])
        ('METING: rise-accounts ' + $accounts.Count + ', rise-profielen en -mappen ' + $leftovers.Count + ' (' + ($leftovers -join ', ') + ')') | Out-Host
        Assert-Equal 0 @($accounts | Where-Object { ([string] $_) -like 'rise-lt-*' }).Count 'de meting heeft geen account laten staan'
        $WindowsDirectory = $env:WINDIR
        $command = & $p['GetSysprepCommand']
        ('METING: sysprep-commando: ' + $command.Path + ' ' + $command.Arguments) | Out-Host
        Assert-True ([System.IO.File]::Exists($command.Path)) 'sysprep.exe bestaat op het afgesproken pad'
        Assert-Equal '/oobe /generalize /quiet /quit' $command.Arguments 'met de afgesproken argumenten'
    }

    # Wat vaststaat na de meting hierboven: de taak van het tijdelijke account draait als SYSTEM geregistreerd met een verhoogd beheerderstoken,
    # zowel met een opgeslagen wachtwoord als met S4U (met het wachtwoord bij het registreren); S4U zonder wachtwoord wordt geweigerd; het
    # account en de taak zijn na het opruimen weg en het opruimen geeft geen fout (een profiel dat geladen blijft staan is een waarschuwing).
    # Dat profiel zelf wordt hier niet afgedwongen: het blijft op de runner geladen staan (zie de regels METING en de README).
    Invoke-ImageTest -Name 'Live: een taak voor het tijdelijke account, als SYSTEM geregistreerd, draait verhoogd als beheerder (opgeslagen wachtwoord en S4U) en account en taak gaan weg' -Action {
        Assert-True ($null -ne $script:SystemPlan) 'het plan als SYSTEM heeft gedraaid'
        Assert-Equal '0' $script:SystemPlan.Exit 'het plan als SYSTEM geeft afsluitcode 0'
        Assert-True ($script:SystemPlan.Lines.Count -gt 0) 'het plan als SYSTEM heeft uitvoer'
        $planLast = $script:SystemPlan.Lines[$script:SystemPlan.Lines.Count - 1]
        Assert-True ($planLast -cmatch '^RISE-CAPTURE \{"ok":(true|false)(,"reason":"[a-z0-9-]+")?,"plan":true\}$') ('de planregel als SYSTEM: ' + $planLast)
        Assert-Equal 18 @($script:SystemPlan.Lines | Where-Object { $_ -cmatch '^CONTROLE [a-z0-9-]+: (OK|FOUT )' }).Count 'het plan als SYSTEM toont alle 18 controles'

        foreach ($id in 'P1', 'S1') {
            Assert-True ($script:Measured.ContainsKey($id)) ('de meting van ' + $id + ' heeft resultaten')
            $m = $script:Measured[$id]
            $registerError = ''
            if ($m.ContainsKey('registerError')) { $registerError = [string] $m['registerError'] }
            Assert-Equal 'True' $m['registered'] ($id + ': de taak voor een ander account registreren als SYSTEM lukt: ' + $registerError)
            Assert-Equal '' $m['outcome'] ($id + ': de wachtlus ziet de taak slagen')
            Assert-Equal '0x0' $m['taskResult'] ($id + ': de taak eindigt met 0')
            Assert-Equal 'True' $m['evidenceFiles'] ($id + ': de taak heeft whoami-uitvoer geschreven')
            Assert-Equal 'True' $m['userIsAccount'] ($id + ': de taak draait als het tijdelijke account')
            Assert-Equal 'True' $m['highIntegrity'] ($id + ': het token is verhoogd (High Mandatory Level)')
            Assert-Equal 'True' $m['administratorsEnabled'] ($id + ': Administrators staat aan in het token')
            Assert-Equal '' $m['cleanupCodes'] ($id + ': het opruimen geeft geen fout (een profiel dat blijft staan is een waarschuwing)')
            Assert-Equal '0' $m['leftAccounts'] ($id + ': het account is weg')
            ('METING: ' + $id + ': het profiel na het opruimen: geladen ' + $m['profileLoaded'] + ', hive ' + $m['hiveLoaded'] + ', profielmap ' + $m['profileFolder'] + ', blijft staan ' + $m['leftProfiles']) | Out-Host
        }
        Assert-True ($script:Measured.ContainsKey('S2')) 'de meting van S2 (S4U zonder wachtwoord) heeft resultaten'
        $s2 = $script:Measured['S2']
        Assert-Equal 'False' $s2['registered'] 'S4U zonder wachtwoord voor een ander account wordt geweigerd, ook als SYSTEM'
        Assert-True (([string] $s2['registerError']) -match 'E_ACCESSDENIED|0x80070005|Access is denied') ('de fout is toegang geweigerd: ' + [string] $s2['registerError'])
        Assert-Equal '' $s2['cleanupCodes'] 'S2: het opruimen geeft geen fout'
        Assert-Equal '0' $s2['leftAccounts'] 'S2: het account is weg'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
