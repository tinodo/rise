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
#   5. De waarneming en het laboratorium met de echte providers: het statusbestand van de wachtlus (formaat, rechten, verwijderen), het
#      meetscript van AccountXaml als tijdelijk account (met cmd.exe in plaats van sysprep, een SystemApps-map die ontbreekt of ongeldige
#      manifesten heeft), de strategie System (een taak als SYSTEM zonder wachtwoord), de strategie StartProcess (Start-Process -Credential
#      vanuit SYSTEM, met een foutmelding als het starten mislukt), de fase Diagnose (zes delen, alleen lezen) en de weigeringen van het
#      laboratorium.
#   6. De diagnose van de aanmelding met de echte providers (het ingebouwde beheerdersaccount op SID, accountvlaggen, leden van Administrators,
#      auditpol, het Security-log, de LSA- en DeviceGuard-waarden, de gegevens van de taak) en het logboek van de Taakplanner dat tijdelijk
#      aan gaat en daarna terug op de oorspronkelijke stand, met de gebeurtenissen van een onschuldige taak als SYSTEM.
#   7. De registratie van de drie XAML-pakketten van Windows, alleen als METING (Measure-XamlRegistration): wat SYSTEM ziet en wat er voor een nieuw tijdelijk
#      account gebeurt dat via het pad van StartProcess een proces start. Geen eis, want wat een gezonde machine toont, is niet vastgesteld.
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
# daarna leest; anders naar de log. De toets leest dat bestand terwijl het script nog schrijft: een schrijfpoging die precies dan op een
# deelschending stuit, wordt een paar keer herhaald (anders stopt het meetscript en komt er nooit een KLAAR).
function Write-Meting {
    param([string] $Text)
    $line = [string] ($Text -replace '[^\x20-\x7E]', '?')
    if ($script:MeasureFile) {
        for ($attempt = 1; $attempt -le 5; $attempt++) {
            try { [System.IO.File]::AppendAllText($script:MeasureFile, $line + "`r`n"); break }
            catch [System.IO.IOException] { if ($attempt -ge 5) { throw }; Start-Sleep -Milliseconds 100 }
        }
    }
    else { $line | Out-Host }
}

# Leest een bestand waar een ander proces nog in schrijft, zonder die schrijver te blokkeren: de lezer deelt schrijftoegang (de gewone
# ReadAllText niet, en dan faalt AppendAllText van het meetscript op een deelschending als de toets precies dan leest).
function Read-SharedText {
    param([string] $Path)
    $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
        $reader = New-Object System.IO.StreamReader($stream)
        return $reader.ReadToEnd()
    }
    finally {
        $stream.Dispose()
    }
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
    # Het statusbestand van de wachtlus (echte provider AppendStatusLine) begint bij elke meting leeg.
    & $p['RemoveFile'] (Get-StatusPath)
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

            # Het statusbestand dat de wachtlus met de echte provider schreef: regels WACHT, alleen SYSTEM en Administrators.
            $statusPath = Get-StatusPath
            $statusExists = [System.IO.File]::Exists($statusPath)
            Add-Fact 'statusFile' $statusExists
            if ($statusExists) {
                $statusLines = @([System.IO.File]::ReadAllLines($statusPath))
                Add-Fact 'statusLines' $statusLines.Count
                Add-Fact 'statusFirst' $statusLines[0]
                $acl = Get-Acl -LiteralPath $statusPath
                Add-Fact 'statusProtected' $acl.AreAccessRulesProtected
                $sids = @($acl.Access | ForEach-Object { ([System.Security.Principal.NTAccount] $_.IdentityReference.Value).Translate([System.Security.Principal.SecurityIdentifier]).Value } | Sort-Object)
                Add-Fact 'statusSids' ($sids -join ',')
                Add-Fact 'statusRights' ((@($acl.Access | ForEach-Object { [string] $_.FileSystemRights }) | Sort-Object -Unique) -join ',')
            }
            & $p['RemoveFile'] $statusPath
            Add-Fact 'statusRemoved' (-not [System.IO.File]::Exists($statusPath))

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

# Meet het meetscript van het laboratorium (strategie AccountXaml) als tijdelijk account, met de echte providers en de echte Taakplanner (opgeslagen wachtwoord, verhoogd):
# cmd.exe met afsluitcode 7 in plaats van sysprep, en een SystemApps-map die ontbreekt (met -WithManifests $false) of pakketten heeft waarvan het manifest ongeldig is (de
# registratie mislukt dan snel en schaadt niets). Schrijft regels RESULT <id> <sleutel>=<waarde>. Gooit nooit: wat misgaat, staat als sleutel error.
function Measure-LabScript {
    param([string] $Id, [string] $Directory, [bool] $WithManifests)
    $AccountName = 'rise-lt-' + $Id.ToLowerInvariant()
    $TaskName = 'RISE LiveTest ' + $Id
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $tempSecret = ''
    function Add-Fact {
        param([string] $Key, $Value)
        $text = [string] $Value
        if ($tempSecret) { $text = $text.Replace($tempSecret, '***') }
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + ($text -replace '\s+', ' '))
    }
    $script:Lines.Clear()
    $p = New-DefaultProvider
    $tempSecret = New-RandomPassword
    [void] $script:Secrets.Add($tempSecret)
    $labDirectory = Join-Path $Directory $Id
    $systemApps = Join-Path $labDirectory 'SystemApps'
    $labLog = Join-Path $labDirectory 'lab.log'
    $labScript = Join-Path $labDirectory 'lab.ps1'
    try {
        [void] (Remove-TempAccount -P $p)
        $script:Lines.Clear()
        [void] [System.IO.Directory]::CreateDirectory($systemApps)
        if ($WithManifests) {
            foreach ($package in $script:XamlPackages) {
                $folder = Join-Path $systemApps $package[1]
                [void] [System.IO.Directory]::CreateDirectory($folder)
                [System.IO.File]::WriteAllText((Join-Path $folder 'appxmanifest.xml'), 'dit is geen manifest')
            }
        }
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        [System.IO.File]::WriteAllText($labScript, (New-LabScript -SysprepPath $cmd -SysprepArguments '/c exit 7' -LogPath $labLog -SystemAppsRoot $systemApps -AppxSeconds 60 -QuerySeconds 60))
        & $p['CreateAccount'] $AccountName $tempSecret
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $xml = (New-SysprepTaskXml -Account $full -SysprepPath $powershell -Arguments ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $labScript + '"') -LogonType 'Password' -WorkingDirectory $labDirectory -TimeLimitMinutes 10) -join "`r`n"
        & $p['RegisterTask'] $TaskName $xml $full $tempSecret 'Password'
        & $p['StartTask'] $TaskName
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = $null
        while ($watch.Elapsed.TotalSeconds -lt 360) {
            Start-Sleep -Seconds 3
            $task = & $p['GetTask'] $TaskName
            if ($null -eq $task -or $null -eq $task.LastTaskResult) { continue }
            if ([string] $task.State -eq 'Running' -or [string] $task.State -eq 'Queued') { continue }
            if ([int64] $task.LastTaskResult -eq 267009 -or [int64] $task.LastTaskResult -eq 267011) { continue }
            $result = [int64] $task.LastTaskResult
            break
        }
        $resultText = 'geen'
        if ($null -ne $result) { $resultText = '0x' + $result.ToString('x') }
        Add-Fact 'taskResult' $resultText
        Add-Fact 'seconds' ([int] $watch.Elapsed.TotalSeconds)
        $logText = ''
        if ([System.IO.File]::Exists($labLog)) { $logText = [System.IO.File]::ReadAllText($labLog) }
        $logLines = @($logText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
        Add-Fact 'logLines' $logLines.Count
        foreach ($line in $logLines) { Write-Meting ('METING: [' + $Id + '] lab: ' + $line) }
        $user = [regex]::Match($logText, 'whoami /user: "([^"]+)","(S-1-5-21-[0-9-]+)"')
        Add-Fact 'whoamiIsAccount' ($user.Success -and $user.Groups[1].Value -ieq $full)
        $integrity = [regex]::Match($logText, 'integriteitsniveau: (S-1-16-[0-9]+)')
        Add-Fact 'integrity' $integrity.Groups[1].Value
        $elevated = [regex]::Match($logText, 'verhoogd token: (True|False)')
        Add-Fact 'elevated' $elevated.Groups[1].Value
        $session = [regex]::Match($logText, 'sessie-ID: ([0-9]+)')
        Add-Fact 'session' $session.Groups[1].Value
        Add-Fact 'queries' ([regex]::Matches($logText, '(?m)\] (Get-AppxPackage [A-Za-z.]+: klaar in|Get-AppxPackage hangt: )').Count)
        Add-Fact 'skipped' ([regex]::Matches($logText, '(?m)\] Add-AppxPackage [A-Za-z.]+: .* bestaat niet; overgeslagen').Count)
        Add-Fact 'registered' ([regex]::Matches($logText, '(?m)\] Add-AppxPackage [A-Za-z.]+: klaar in').Count)
        Add-Fact 'registrationHangs' ([regex]::Matches($logText, '(?m)\] AppX-registratie hangt: ').Count)
        $sysprep = [regex]::Match($logText, 'sysprep geeindigd, afsluitcode ([0-9]+)')
        Add-Fact 'sysprepExit' $sysprep.Groups[1].Value
    }
    catch {
        Add-Fact 'error' $_.Exception.Message
    }
    finally {
        $codes = @()
        try { $codes = ConvertTo-List (Remove-TempAccount -P $p) } catch { Add-Fact 'cleanupError' $_.Exception.Message }
        Add-Fact 'cleanupCodes' ($codes -join ',')
        $script:Lines.Clear()
        $left = 0
        foreach ($name in (ConvertTo-List (& $p['GetRiseAccounts']))) { if ([string] $name -eq $AccountName) { $left++ } }
        Add-Fact 'leftAccounts' $left
    }
}

# Meet de strategie System van het laboratorium: de taak wordt als SYSTEM geregistreerd zonder account en zonder wachtwoord (logontype ServiceAccount, de echte provider
# RegisterTask met de gebruiker SYSTEM) en draait als SYSTEM. Een harmloos programma schrijft wie hij is. Schrijft regels RESULT <id> <sleutel>=<waarde>.
function Measure-SystemStrategy {
    param([string] $Id, [string] $Directory)
    $TaskName = 'RISE LiveTest ' + $Id
    function Add-Fact {
        param([string] $Key, $Value)
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + (([string] $Value) -replace '\s+', ' '))
    }
    $p = New-DefaultProvider
    $outFile = Join-Path $Directory ($Id + '-whoami.csv')
    try {
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $xml = (New-SysprepTaskXml -Account $script:SystemSid -SysprepPath $cmd -Arguments ('/c "whoami /user /fo csv /nh > ' + $outFile + '"') -LogonType 'ServiceAccount' -WorkingDirectory $Directory -TimeLimitMinutes 5) -join "`r`n"
        $registered = $true
        try { & $p['RegisterTask'] $TaskName $xml $script:SystemAccount $null 'ServiceAccount' } catch { $registered = $false; Add-Fact 'registerError' $_.Exception.Message }
        Add-Fact 'registered' $registered
        if ($registered) {
            $principal = (Get-ScheduledTask -TaskName $TaskName).Principal
            Add-Fact 'principal' ([string] $principal.UserId + '/' + [string] $principal.LogonType + '/' + [string] $principal.RunLevel)
            & $p['StartTask'] $TaskName
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $result = $null
            while ($watch.Elapsed.TotalSeconds -lt 120) {
                Start-Sleep -Seconds 2
                $task = & $p['GetTask'] $TaskName
                if ($null -eq $task -or $null -eq $task.LastTaskResult) { continue }
                if ([string] $task.State -eq 'Running' -or [string] $task.State -eq 'Queued') { continue }
                if ([int64] $task.LastTaskResult -eq 267009 -or [int64] $task.LastTaskResult -eq 267011) { continue }
                $result = [int64] $task.LastTaskResult
                break
            }
            $resultText = 'geen'
            if ($null -ne $result) { $resultText = '0x' + $result.ToString('x') }
            Add-Fact 'taskResult' $resultText
            $csv = ''
            if ([System.IO.File]::Exists($outFile)) { $csv = [System.IO.File]::ReadAllText($outFile) }
            $row = @($csv -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Sid')
            $sid = ''
            if ($row.Count -gt 0) { $sid = [string] $row[0].Sid }
            Add-Fact 'whoamiSid' $sid
        }
    }
    catch {
        Add-Fact 'error' $_.Exception.Message
    }
    finally {
        try { if ($null -ne (& $p['GetTask'] $TaskName)) { & $p['UnregisterTask'] $TaskName } } catch { Add-Fact 'cleanupError' $_.Exception.Message }
        Add-Fact 'taskLeft' ($null -ne (& $p['GetTask'] $TaskName))
    }
}

# Meet de strategie StartProcess van het laboratorium met de echte providers (StartProcessAs, GetStartedProcess, CloseStartedProcess) en met de echte wachtlus voor een gestart proces,
# vanuit SYSTEM (zoals Run Command): LogonUser (eerst BATCH), LoadUserProfile, CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop (poging 2 met ACE's als dat 0xC0000142
# geeft), als een nieuw tijdelijk account, met cmd.exe en whoami in plaats van sysprep. Met -Launcher Current start het proces als de huidige gebruiker (SYSTEM) met dezelfde klasse
# (RiseNative.StartCurrent): een launcher met een bekende afsluitcode voor het contract van de wachtlus, onafhankelijk van wat Windows met een ander account doet. Het starten mag
# mislukken: de volledige tekst staat dan als sleutel startError. Schrijft regels RESULT <id> <sleutel>=<waarde>. Gooit nooit.
function Measure-StartProcess {
    param([string] $Id, [string] $Directory, [int64] $ExitCode = 0, [string] $Launcher = 'Native')
    $AccountName = 'rise-lt-' + $Id.ToLowerInvariant()
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $tempSecret = ''
    function Add-Fact {
        param([string] $Key, $Value)
        $text = [string] $Value
        if ($tempSecret) { $text = $text.Replace($tempSecret, '***') }
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + ($text -replace '\s+', ' '))
    }
    Write-Meting ('METING: [' + $Id + '] ' + $Launcher + ': een proces als ' + $full + ', vanuit ' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name + ', het programma eindigt met ' + $ExitCode)
    $script:Lines.Clear()
    $p = New-DefaultProvider
    if ($Launcher -eq 'Current') {
        $p['StartProcessAs'] = {
            param($FilePath, $Arguments, $UserName, $Secret, $WorkingDirectory)
            Initialize-RiseNative
            $script:StartedProcess = [RiseNative]::StartCurrent($FilePath, $Arguments, $WorkingDirectory)
            return [int] $script:StartedProcess.ProcessId
        }
    }
    $tempSecret = New-RandomPassword
    [void] $script:Secrets.Add($tempSecret)
    $userFile = Join-Path $Directory ($Id + '-user.csv')
    $groupsFile = Join-Path $Directory ($Id + '-groups.csv')
    $icacls = Join-Path $env:WINDIR 'System32\icacls.exe'
    try {
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $Directory 'Temp'))
        [void] (Remove-TempAccount -P $p)
        $script:Lines.Clear()
        & $p['CreateAccount'] $AccountName $tempSecret
        $sid = [string] (& $p['GetAccount'] $AccountName).Sid
        Add-Fact 'sid' $sid
        # De map is van SYSTEM: het account krijgt er expliciet schrijfrechten, zodat het bewijs niet van geerfde rechten afhangt.
        $grant = Invoke-NativeText $icacls ('"' + $Directory + '" /grant "' + $full + ':(OI)(CI)M"')
        Add-Fact 'grantExit' $grant.ExitCode
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $arguments = '/c "whoami /user /fo csv /nh > ' + $userFile + ' & whoami /groups /fo csv /nh > ' + $groupsFile + ' & exit ' + $ExitCode + '"'
        $started = $true
        try { [void] (& $p['StartProcessAs'] $cmd $arguments $full $tempSecret $Directory) }
        catch { $started = $false; Add-Fact 'startError' (Get-FullExceptionText $_) }
        Add-Fact 'started' $started
        $logonType = ''
        foreach ($note in (ConvertTo-List (& $p['GetStartNotes']))) {
            Write-Meting ('METING: [' + $Id + '] ' + ([string] $note))
            $typeMatch = [regex]::Match([string] $note, '^LogonUser (\w+) gelukt')
            if ($typeMatch.Success) { $logonType = $typeMatch.Groups[1].Value }
        }
        Add-Fact 'logonType' $logonType
        if ($started) {
            $waitProvider = @{}
            foreach ($key in $p.Keys) { $waitProvider[$key] = $p[$key] }
            $getStarted = $p['GetStartedProcess']
            $waitProvider['GetImageState'] = {
                $info = & $getStarted
                if ($null -ne $info -and [bool] $info.HasExited -and $null -ne $info.ExitCode -and [int64] $info.ExitCode -eq 0) { return 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE' }
                return 'IMAGE_STATE_COMPLETE'
            }.GetNewClosure()
            $script:LaunchKind = 'process'
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $outcome = ''
            try { $outcome = Wait-ForSysprep -P $waitProvider } finally { $script:LaunchKind = 'task' }
            Add-Fact 'outcome' $outcome
            Add-Fact 'seconds' ([int] $watch.Elapsed.TotalSeconds)
            $info = & $p['GetStartedProcess']
            Add-Fact 'exitCode' (Get-TaskResultText $info.ExitCode)
            $sysprepLines = @($script:Lines | Where-Object { ([string] $_).StartsWith('SYSPREP:') })
            Add-Fact 'sysprepLine' ($sysprepLines -join ' | ')
            foreach ($line in $script:Lines) { Write-Meting ('METING: [' + $Id + '] wachtlus: ' + $line) }
            $script:Lines.Clear()
            $listing = @(Get-ChildItem -LiteralPath $Directory -Filter ($Id + '-*') -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name + ':' + $_.Length })
            Add-Fact 'files' ($listing -join ',')
            $acl = Invoke-NativeText $icacls ('"' + $Directory + '"')
            foreach ($line in ($acl.Text -split "`r?`n")) { if ($line.Trim().Length -gt 0) { Write-Meting ('METING: [' + $Id + '] rechten van de map: ' + $line.Trim()) } }
            $userText = ''
            if ([System.IO.File]::Exists($userFile)) { $userText = [System.IO.File]::ReadAllText($userFile) }
            $groupsText = ''
            if ([System.IO.File]::Exists($groupsFile)) { $groupsText = [System.IO.File]::ReadAllText($groupsFile) }
            Add-Fact 'evidenceFiles' ($userText.Length -gt 0 -and $groupsText.Length -gt 0)
            $userRows = @($userText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Sid')
            $userSid = ''
            if ($userRows.Count -gt 0) { $userSid = [string] $userRows[0].Sid }
            Add-Fact 'userIsAccount' ($userSid -eq $sid)
            $groups = @($groupsText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Type', 'Sid', 'Attributes')
            Add-Fact 'highIntegrity' (@($groups | Where-Object { $_.Sid -eq 'S-1-16-12288' }).Count -gt 0)
            $adminRows = @($groups | Where-Object { $_.Sid -eq 'S-1-5-32-544' })
            $adminAttributes = ''
            if ($adminRows.Count -gt 0) { $adminAttributes = [string] $adminRows[0].Attributes }
            Add-Fact 'administratorsEnabled' ($adminAttributes -match 'Enabled group' -and $adminAttributes -notmatch 'deny only')
            Write-Meting ('METING: [' + $Id + '] Administrators in het token: ' + $adminAttributes)
        }
    }
    catch {
        Add-Fact 'error' (([string] $_.Exception.Message) -replace '\s+', ' ')
    }
    finally {
        # Zoals Invoke-Capture: eerst alles van het proces sluiten (het geladen profiel ontladen), dan het account opruimen.
        try {
            foreach ($note in (ConvertTo-List (& $p['CloseStartedProcess']))) { Write-Meting ('METING: [' + $Id + '] ' + ([string] $note)) }
        }
        catch { Add-Fact 'closeError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        $codes = @()
        try { $codes = ConvertTo-List (Remove-TempAccount -P $p) } catch { Add-Fact 'cleanupError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        Add-Fact 'cleanupCodes' ($codes -join ',')
        $script:Lines.Clear()
        try {
            $leftAccounts = 0
            foreach ($name in (ConvertTo-List (& $p['GetRiseAccounts']))) { if ([string] $name -eq $AccountName) { $leftAccounts++ } }
            Add-Fact 'leftAccounts' $leftAccounts
        }
        catch {
            Add-Fact 'leftError' (([string] $_.Exception.Message) -replace '\s+', ' ')
        }
        if ('RiseNative' -as [type]) { Add-Fact 'openHandles' ([RiseNative]::OpenHandles) }
    }
}

# Meet de LOGONPROBE met de echte providers vanuit SYSTEM: LogonUser met BATCH, INTERACTIVE en NETWORK voor een nieuw tijdelijk account, eerst met het goede wachtwoord (ook de
# regels zoals het script ze toont, met de echte rechten van secedit en de leden van Administrators) en dan met een fout wachtwoord. Schrijft regels RESULT <id> <sleutel>=<waarde>.
# Gooit nooit.
function Measure-LogonProbe {
    param([string] $Id, [string] $Directory)
    $AccountName = 'rise-lt-' + $Id.ToLowerInvariant()
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $tempSecret = ''
    function Add-Fact {
        param([string] $Key, $Value)
        $text = [string] $Value
        if ($tempSecret) { $text = $text.Replace($tempSecret, '***') }
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + ($text -replace '\s+', ' '))
    }
    Write-Meting ('METING: [' + $Id + '] LOGONPROBE voor ' + $full + ', vanuit ' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $script:Lines.Clear()
    $p = New-DefaultProvider
    $tempSecret = New-RandomPassword
    [void] $script:Secrets.Add($tempSecret)
    try {
        [void] (Remove-TempAccount -P $p)
        $script:Lines.Clear()
        & $p['CreateAccount'] $AccountName $tempSecret
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Initialize-RiseNative
        Add-Fact 'compiled' ([bool] ('RiseNative' -as [type]))
        Add-Fact 'compileSeconds' ([int] $watch.Elapsed.TotalSeconds)
        $good = ConvertTo-List (& $p['LogonProbe'] $full $tempSecret)
        Add-Fact 'goodTypes' (@($good | ForEach-Object { [string] $_.Type }) -join ',')
        Add-Fact 'goodOk' (@($good | ForEach-Object { [string] [bool] $_.Ok }) -join ',')
        Add-Fact 'goodErrors' (@($good | ForEach-Object { [string] [int] $_.Error }) -join ',')
        Add-Fact 'goodMs' (@($good | ForEach-Object { [string] [int64] $_.Ms }) -join ',')
        $lines = ConvertTo-List (Get-LogonProbeLine -P $p -Account $full -Secret $tempSecret)
        foreach ($line in $lines) { Write-Meting ('METING: [' + $Id + '] ' + ([string] $line)) }
        Add-Fact 'lineCount' $lines.Count
        Add-Fact 'firstLine' ([string] $lines[0])
        Add-Fact 'secretInLines' (@($lines | Where-Object { ([string] $_).Contains($tempSecret) }).Count -gt 0)
        $wrong = ConvertTo-List (& $p['LogonProbe'] $full ($tempSecret + 'x'))
        Add-Fact 'wrongOk' (@($wrong | ForEach-Object { [string] [bool] $_.Ok }) -join ',')
        Add-Fact 'wrongErrors' (@($wrong | ForEach-Object { [string] [int] $_.Error }) -join ',')
        Add-Fact 'wrongTexts' (@($wrong | ForEach-Object { [string] $_.Text }) -join ' | ')
    }
    catch {
        Add-Fact 'error' (([string] $_.Exception.Message) -replace '\s+', ' ')
    }
    finally {
        $codes = @()
        try { $codes = ConvertTo-List (Remove-TempAccount -P $p) } catch { Add-Fact 'cleanupError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        Add-Fact 'cleanupCodes' ($codes -join ',')
        $script:Lines.Clear()
        try {
            $leftAccounts = 0
            foreach ($name in (ConvertTo-List (& $p['GetRiseAccounts']))) { if ([string] $name -eq $AccountName) { $leftAccounts++ } }
            Add-Fact 'leftAccounts' $leftAccounts
        }
        catch {
            Add-Fact 'leftError' (([string] $_.Exception.Message) -replace '\s+', ' ')
        }
        if ('RiseNative' -as [type]) { Add-Fact 'openHandles' ([RiseNative]::OpenHandles) }
    }
}

# Meet de gewone Capture (het productiepad, zonder -Lab) met een vervanger voor sysprep, vanuit SYSTEM zoals Run Command: het echte script Prepare-Capture.ps1 met -Apply -Phase Capture
# -Strategy X, alle controles, de echte providers voor het tijdelijke account, het profiel, het proces (LogonUser en CreateProcessAsUser), de taak (Account en TaskS4U), de wachtlus en de
# opruiming, op een nagemaakte map voor RISE, Windows en de pakketten. Nagemaakt is alleen wat de runner niet heeft of niet mag wijzigen: de staat van de lockdown en de markering (in de
# nepmap), de taak RISE First Boot, TiWorker en een openstaande herstart (die hebben hun eigen toets), de diensten wuauserv en usosvc, de opstarttijd, het register van de Store en van
# RDP, de WinHTTP-proxy en ImageState (een bestand). Het commando is cmd.exe in plaats van sysprep.exe: het schrijft zijn bewijs (wie het is) naar een map en zet daar ImageState (niet
# bij -StandInExit anders dan 0). NOOIT het echte sysprep. Schrijft regels RESULT <id> <sleutel>=<waarde> en SCRIPT [<id>] <regel>. Gooit nooit: wat misgaat, staat als sleutel error.
function Measure-ProductionCapture {
    param([string] $Id, [string] $Directory, [string] $CaptureScript, [string] $Strategy, [int] $StandInExit = 0)
    $AccountName = 'rise-lp-' + $Id.ToLowerInvariant()
    $TaskName = 'RISE LivePrep ' + $Id
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $base = Join-Path $Directory $Id
    $root = Join-Path $base 'RISE'
    $staging = Join-Path $base 'RISE-build'
    $windows = Join-Path $base 'Windows'
    $packages = Join-Path $base 'Packages'
    $evidence = Join-Path $base 'evidence'
    $tempOne = Join-Path $windows 'Temp'
    $tempTwo = Join-Path $base 'tmp'
    $marker = Join-Path $root 'state\build-vm.marker'
    $stateFile = Join-Path $root 'state\lockdown.json'
    $statusFile = Join-Path $tempOne 'rise-capture-status.log'
    $ranFile = Join-Path $evidence 'ran.txt'
    $userFile = Join-Path $evidence 'user.csv'
    $stateText = Join-Path $evidence 'imagestate.txt'
    $stateJson = '{"schemaVersion":1,"mode":"apply","dataSha256":"' + ('a' * 64) + '","steps":[{"name":"logs","changed":[],"unchanged":[],"absent":[],"skipped":[],"notes":[]},{"name":"remove-staging","changed":[],"unchanged":[],"absent":[],"skipped":[],"notes":[]}]}'
    function Add-Fact {
        param([string] $Key, $Value)
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + (([string] $Value) -replace '\s+', ' '))
    }
    Write-Meting ('METING: [' + $Id + '] de gewone Capture (productiepad, zonder -Lab) met de strategie ' + $Strategy + ' en een vervanger voor sysprep (afsluitcode ' + $StandInExit + '), vanuit ' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    try {
        foreach ($folder in @((Join-Path $root 'state'), (Join-Path $root 'logs'), (Join-Path $root 'bin'), (Join-Path $windows 'System32\Sysprep\Panther'), $tempOne, $tempTwo, $packages, $evidence)) { [void] [System.IO.Directory]::CreateDirectory($folder) }
        [System.IO.File]::WriteAllText($stateFile, $stateJson)
        [System.IO.File]::WriteAllText($marker, 'RISE-BUILD-VM 1')
        # De map voor het bewijs: het tijdelijke account is nog niet gemaakt, dus Administrators krijgen schrijfrechten (het account wordt er lid van en heeft een verhoogd token).
        $null = & (Join-Path $env:WINDIR 'System32\icacls.exe') $evidence /grant '*S-1-5-32-544:(OI)(CI)M'
        Add-Fact 'grantExit' $LASTEXITCODE
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $arguments = '/c "echo ran> ' + $ranFile + ' & whoami /user /fo csv /nh > ' + $userFile
        if ($StandInExit -eq 0) { $arguments += ' & echo IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE> ' + $stateText }
        $arguments += ' & exit ' + $StandInExit + '"'
        $fake = @{ Store = $null }
        $overrides = @{}
        $overrides['GetSysprepCommand'] = { return [pscustomobject]@{ Path = $cmd; Arguments = $arguments } }.GetNewClosure()
        $overrides['GetImageState'] = {
            if ([System.IO.File]::Exists($stateText)) { return ([System.IO.File]::ReadAllText($stateText)).Trim() }
            return 'IMAGE_STATE_COMPLETE'
        }.GetNewClosure()
        $overrides['ProcessRunning'] = {
            param($Name)
            if ($Name -eq 'TiWorker') { return $false }
            return (@(Get-Process -Name $Name -ErrorAction SilentlyContinue).Count -gt 0)
        }
        $overrides['RegistryKeyExists'] = {
            param($Path)
            if ($Path -like '*Component Based Servicing*' -or $Path -like '*RebootRequired*') { return $false }
            return (Test-Path -LiteralPath $Path)
        }
        $overrides['GetRegistryValue'] = {
            param($Key, $Name)
            if ($Name -eq 'AutoDownload') {
                if ($null -eq $fake.Store) { return $null }
                return , $fake.Store
            }
            if ($Name -eq 'SSLCertificateSHA1Hash' -or $Name -eq 'PendingFileRenameOperations') { return $null }
            $item = Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction SilentlyContinue
            if ($null -eq $item) { return $null }
            return , $item.$Name
        }.GetNewClosure()
        $overrides['SetRegistryValue'] = { param($Key, $Name, $Value) $fake.Store = [int] $Value }.GetNewClosure()
        $overrides['ResetWinHttpProxy'] = { }
        $overrides['GetService'] = {
            param($Name)
            if ($Name -eq 'wuauserv' -or $Name -eq 'usosvc') { return [pscustomobject]@{ Exists = $true; Status = 'Stopped'; StartType = 'Manual' } }
            $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
            if ($null -eq $service) { return [pscustomobject]@{ Exists = $false; Status = ''; StartType = '' } }
            return [pscustomobject]@{ Exists = $true; Status = [string] $service.Status; StartType = [string] $service.StartType }
        }
        $overrides['GetBootTime'] = { return [DateTimeOffset]::Now.AddHours(-1) }
        $overrides['GetTask'] = {
            param($Name)
            if ($Name -eq 'RISE First Boot') { return [pscustomobject]@{ State = 'Ready'; LastTaskResult = [int64] 0 } }
            $task = @(Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue)
            if ($task.Count -eq 0) { return $null }
            $result = $null
            $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction SilentlyContinue
            if ($null -ne $info) { $result = [int64] $info.LastTaskResult }
            return [pscustomobject]@{ State = [string] $task[0].State; LastTaskResult = $result }
        }
        # De accounts en profielen van EEN run: de resten van andere toetsen (profielen die niet meer te verwijderen zijn) horen er niet bij.
        $overrides['GetRiseAccounts'] = {
            $names = @(Get-LocalUser -ErrorAction Stop | Where-Object { $_.Name -like ($AccountName + '*') } | ForEach-Object { [string] $_.Name })
            return , $names
        }.GetNewClosure()
        $overrides['GetRiseProfileLeftovers'] = {
            $paths = New-Object System.Collections.Generic.List[string]
            foreach ($item in @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop)) {
                $path = [string] $item.LocalPath
                if ($path -and ([System.IO.Path]::GetFileName($path)) -like ($AccountName + '*')) { [void] $paths.Add($path) }
            }
            foreach ($directory in @(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -Force -Filter ($AccountName + '*') -ErrorAction SilentlyContinue)) {
                if (-not ($paths -contains $directory.FullName)) { [void] $paths.Add($directory.FullName) }
            }
            return , $paths.ToArray()
        }.GetNewClosure()

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $global:LASTEXITCODE = $null
        $lines = @(& $CaptureScript -Apply -Phase Capture -Strategy $Strategy -Root $root -StagingRoot $staging -WindowsDirectory $windows -PackagesRoot $packages -TempDirectory @($tempOne, $tempTwo) -AccountName $AccountName -TaskName $TaskName -SysprepTimeoutSeconds 120 -StartGraceSeconds 120 -Providers $overrides | ForEach-Object { [string] $_ })
        $exit = $global:LASTEXITCODE
        Add-Fact 'seconds' ([int] $watch.Elapsed.TotalSeconds)
        Add-Fact 'exit' $exit
        Add-Fact 'last' $lines[$lines.Count - 1]
        Add-Fact 'lineCount' $lines.Count
        $bytes = 0
        foreach ($line in $lines) { $bytes += $line.Length + 2; Write-Meting ('SCRIPT [' + $Id + '] ' + $line) }
        Add-Fact 'bytes' $bytes
        Add-Fact 'ascii' (@($lines | Where-Object { $_ -cnotmatch '\A[\x20-\x7E]*\z' }).Count -eq 0)

        Add-Fact 'markerLeft' ([System.IO.File]::Exists($marker))
        Add-Fact 'lockdownLeft' ([System.IO.File]::Exists($stateFile))
        Add-Fact 'stateFiles' (@(Get-ChildItem -LiteralPath (Join-Path $root 'state') -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object) -join ',')
        Add-Fact 'logFiles' (@(Get-ChildItem -LiteralPath (Join-Path $root 'logs') -Force -ErrorAction SilentlyContinue).Count)
        Add-Fact 'statusFile' ([System.IO.File]::Exists($statusFile))
        Add-Fact 'storeValue' $fake.Store
        Add-Fact 'evidenceRan' ([System.IO.File]::Exists($ranFile))
        $userText = ''
        if ([System.IO.File]::Exists($userFile)) { $userText = [System.IO.File]::ReadAllText($userFile) }
        $userRows = @($userText -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 } | ConvertFrom-Csv -Header 'Name', 'Sid')
        $userName = ''
        if ($userRows.Count -gt 0) { $userName = [string] $userRows[0].Name }
        Add-Fact 'evidenceUser' $userName
        Add-Fact 'userIsAccount' ($userName -ieq $full)
        Add-Fact 'accountLeft' (@(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $AccountName }).Count)
        Add-Fact 'taskLeft' ($null -ne (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue))
        Add-Fact 'profileFolderLeft' (@(Get-ChildItem -LiteralPath (Join-Path $env:SystemDrive 'Users') -Directory -Force -Filter ($AccountName + '*') -ErrorAction SilentlyContinue).Count)
        if ('RiseNative' -as [type]) { Add-Fact 'openHandles' ([RiseNative]::OpenHandles) }
    }
    catch {
        Add-Fact 'error' (([string] $_.Exception.Message) -replace '\s+', ' ')
    }
    finally {
        # Wat een mislukte toets achterlaat, gaat toch weg: het account en de taak van deze run.
        try { if (@(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $AccountName }).Count -gt 0) { Remove-LocalUser -Name $AccountName -ErrorAction SilentlyContinue; Add-Fact 'forcedCleanup' 'account' } } catch { $null = $_ }
        try { if ($null -ne (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue; Add-Fact 'forcedCleanup' 'taak' } } catch { $null = $_ }
    }
}

# Meet de registratie van de drie XAML-pakketten van Windows (MicrosoftWindows.Client.CBS, Microsoft.UI.Xaml.CBS en MicrosoftWindows.Client.Core) vanuit SYSTEM, zoals Run Command:
#   1. wat Get-AppxPackage -AllUsers van de pakketten zegt (versie, Status, IsPartiallyStaged, NonRemovable, SignatureKind en hoeveel gebruikers ze hebben geinstalleerd of gestaged, zonder SID's)
#      en wat Get-AppxProvisionedPackage -Online zegt;
#   2. wat er met de registratie gebeurt voor een nieuw tijdelijk account dat met het pad van de strategie StartProcess (LogonUser, LoadUserProfile, CreateEnvironmentBlock en
#      CreateProcessAsUser) een proces start dat 16 seconden lang vraagt welke van de drie pakketten voor zijn eigen profiel zijn geregistreerd (Get-AppxPackage -Name), en wat
#      Get-AppxPackage -AllUsers daarna van dat account zegt;
#   3. de gebeurtenissen van de AppX-deployment-server sinds het begin van de meting die een van de pakketten noemen (ID en een korte tekst, zonder GUID's en SID's).
# Dit is een METING, geen eis: wat een gezonde machine toont, is niet vastgesteld, en de runner is Windows Server 2025 en geen Windows 11. Schrijft regels RESULT <id> <sleutel>=<waarde>
# en METING. Gooit nooit.
function Measure-XamlRegistration {
    param([string] $Id, [string] $Directory)
    $AccountName = 'rise-xm-' + $Id.ToLowerInvariant()
    $full = $env:COMPUTERNAME + '\' + $AccountName
    $names = @('MicrosoftWindows.Client.CBS', 'Microsoft.UI.Xaml.CBS', 'MicrosoftWindows.Client.Core')
    $short = @{ 'MicrosoftWindows.Client.CBS' = 'ClientCBS'; 'Microsoft.UI.Xaml.CBS' = 'XamlCBS'; 'MicrosoftWindows.Client.Core' = 'ClientCore' }
    $tempSecret = ''
    $accountSid = ''
    $startedAt = Get-Date
    function Add-Fact {
        param([string] $Key, $Value)
        $text = [string] $Value
        if ($tempSecret) { $text = $text.Replace($tempSecret, '***') }
        Write-Meting ('RESULT ' + $Id + ' ' + $Key + '=' + ($text -replace '\s+', ' '))
    }
    function Add-PackageFacts {
        param([string] $Prefix)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $all = @(Get-AppxPackage -AllUsers -ErrorAction Stop | Where-Object { $names -contains $_.Name })
            Add-Fact ($Prefix + '.seconds') ([int] $watch.Elapsed.TotalSeconds)
            foreach ($name in $names) {
                $key = $Prefix + '.' + $short[$name]
                $items = @($all | Where-Object { $_.Name -eq $name })
                Add-Fact ($key + '.found') $items.Count
                if ($items.Count -eq 0) { continue }
                $item = $items[0]
                Add-Fact ($key + '.version') (Get-Prop $item 'Version')
                Add-Fact ($key + '.status') (Get-Prop $item 'Status')
                Add-Fact ($key + '.partial') (Get-Prop $item 'IsPartiallyStaged')
                Add-Fact ($key + '.nonRemovable') (Get-Prop $item 'NonRemovable')
                Add-Fact ($key + '.signatureKind') (Get-Prop $item 'SignatureKind')
                $users = New-Object System.Collections.Generic.List[string]
                foreach ($entry in $items) {
                    $infoProperty = $entry.PSObject.Properties['PackageUserInformation']
                    $infoItems = @()
                    if ($null -ne $infoProperty -and $null -ne $infoProperty.Value) { $infoItems = @($infoProperty.Value) }
                    foreach ($user in $infoItems) {
                        # De SID en de InstallState uit de eigenschappen, en als het object die niet geeft uit de tekst ("SID[naam]: Installed").
                        $sidText = ''
                        $stateText = ''
                        $sidProperty = $user.PSObject.Properties['UserSecurityId']
                        if ($null -ne $sidProperty -and $null -ne $sidProperty.Value) { $sidText = [string] (Get-Prop $sidProperty.Value 'Sid') }
                        $stateProperty = $user.PSObject.Properties['InstallState']
                        if ($null -ne $stateProperty) { $stateText = [string] $stateProperty.Value }
                        $entryText = [string] $user
                        if ($users.Count -eq 0) { Add-Fact ($key + '.sample') ([regex]::Replace($entryText, 'S-1-[0-9-]+', '<sid>')) }
                        if ($sidText -notmatch '^S-1-[0-9-]+$') {
                            $sidMatch = [regex]::Match($entryText, 'S-1-[0-9-]+')
                            $sidText = ''
                            if ($sidMatch.Success) { $sidText = $sidMatch.Value }
                        }
                        if (-not $stateText) {
                            $stateMatch = [regex]::Match($entryText, ':\s*([A-Za-z]+)\s*$')
                            if ($stateMatch.Success) { $stateText = $stateMatch.Groups[1].Value }
                        }
                        $kind = 'other'
                        if ($sidText -eq 'S-1-5-18') { $kind = 'system' }
                        elseif ($accountSid -and $sidText -eq $accountSid) { $kind = 'temp' }
                        [void] $users.Add($kind + ':' + $stateText)
                    }
                }
                Add-Fact ($key + '.users') ($users -join ',')
            }
        }
        catch {
            Add-Fact ($Prefix + '.error') (([string] $_.Exception.Message) -replace '\s+', ' ')
        }
    }
    Write-Meting ('METING: [' + $Id + '] de XAML-pakketten op deze machine, vanuit ' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
    $script:Lines.Clear()
    $p = New-DefaultProvider
    $tempSecret = New-RandomPassword
    [void] $script:Secrets.Add($tempSecret)
    $icacls = Join-Path $env:WINDIR 'System32\icacls.exe'
    $procId = 0
    try {
        $version = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        Add-Fact 'windows' ([string] $version.CurrentBuildNumber + '.' + [string] $version.UBR + ' ' + [string] $version.ProductName)
        Add-PackageFacts 'before'
        try {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $provisioned = @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)
            Add-Fact 'provisioned.count' $provisioned.Count
            Add-Fact 'provisioned.seconds' ([int] $watch.Elapsed.TotalSeconds)
            foreach ($name in $names) { Add-Fact ('provisioned.' + $short[$name]) (@($provisioned | Where-Object { $_.DisplayName -eq $name }).Count) }
        }
        catch { Add-Fact 'provisioned.error' (([string] $_.Exception.Message) -replace '\s+', ' ') }

        [void] (Remove-TempAccount -P $p)
        $script:Lines.Clear()
        & $p['CreateAccount'] $AccountName $tempSecret
        $accountSid = [string] (& $p['GetAccount'] $AccountName).Sid
        $grant = Invoke-NativeText $icacls ('"' + $Directory + '" /grant "' + $full + ':(OI)(CI)M"')
        Add-Fact 'grantExit' $grant.ExitCode
        $outFile = Join-Path $Directory ($Id + '-user.txt')
        $userScript = Join-Path $Directory ($Id + '-user.ps1')
        $userText = @'
$ErrorActionPreference = 'Continue'
$out = '@@OUT@@'
function W { param([string] $Text) [System.IO.File]::AppendAllText($out, $Text + "`r`n") }
$names = @('MicrosoftWindows.Client.CBS', 'Microsoft.UI.Xaml.CBS', 'MicrosoftWindows.Client.Core')
$short = @{ 'MicrosoftWindows.Client.CBS' = 'ClientCBS'; 'Microsoft.UI.Xaml.CBS' = 'XamlCBS'; 'MicrosoftWindows.Client.Core' = 'ClientCore' }
W ('whoami=' + [System.Security.Principal.WindowsIdentity]::GetCurrent().Name)
W ('session=' + [System.Diagnostics.Process]::GetCurrentProcess().SessionId)
$watch = [System.Diagnostics.Stopwatch]::StartNew()
$errorShown = $false
while ($true) {
    $cells = @()
    foreach ($name in $names) {
        $count = 0
        $status = '-'
        try {
            $found = @(Get-AppxPackage -Name $name -ErrorAction Stop)
            $count = $found.Count
            if ($count -gt 0) { $status = [string] $found[0].Status }
        }
        catch {
            $status = 'fout'
            if (-not $errorShown) { $errorShown = $true; W ('fout=' + ([string] $_.Exception.Message -replace '\s+', ' ')) }
        }
        $cells += ($short[$name] + '=' + $count + '/' + $status)
    }
    W ('t=' + [int] $watch.Elapsed.TotalSeconds + ' ' + ($cells -join ' '))
    if ($watch.Elapsed.TotalSeconds -ge 16) { break }
    Start-Sleep -Seconds 2
}
W 'KLAAR'
'@
        [System.IO.File]::WriteAllText($userScript, $userText.Replace('@@OUT@@', $outFile))
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $userScript + '"'
        $started = $true
        try { $procId = [int] (& $p['StartProcessAs'] $powershell $arguments $full $tempSecret $Directory) }
        catch { $started = $false; Add-Fact 'startError' (Get-FullExceptionText $_) }
        Add-Fact 'started' $started
        foreach ($note in (ConvertTo-List (& $p['GetStartNotes']))) { Write-Meting ('METING: [' + $Id + '] ' + ([string] $note)) }
        if ($started) {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $ended = $false
            while ($watch.Elapsed.TotalSeconds -lt 90) {
                $info = & $p['GetStartedProcess']
                if ($null -ne $info -and [bool] $info.HasExited) { $ended = $true; break }
                Start-Sleep -Seconds 2
            }
            Add-Fact 'processEnded' $ended
            Add-Fact 'processSeconds' ([int] $watch.Elapsed.TotalSeconds)
            $info = & $p['GetStartedProcess']
            if ($null -ne $info -and $null -ne $info.ExitCode) { Add-Fact 'exitCode' (Get-TaskResultText $info.ExitCode) }
            $rows = @()
            if ([System.IO.File]::Exists($outFile)) { $rows = @([System.IO.File]::ReadAllLines($outFile)) }
            foreach ($row in $rows) { Write-Meting ('METING: [' + $Id + '] gebruiker: ' + $row) }
            $dataRows = @($rows | Where-Object { $_ -match '^t=' })
            Add-Fact 'user.rounds' $dataRows.Count
            if ($dataRows.Count -gt 0) {
                Add-Fact 'user.first' $dataRows[0]
                Add-Fact 'user.last' $dataRows[$dataRows.Count - 1]
            }
            Add-Fact 'user.finished' ($rows -contains 'KLAAR')
        }
        # Het account bestaat nog: wat staat er nu voor zijn SID in Get-AppxPackage -AllUsers?
        Add-PackageFacts 'after'
        $raw = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-AppXDeploymentServer/Operational'; StartTime = $startedAt } -ErrorAction SilentlyContinue)
        $events = @($raw | Where-Object { $eventText = [string] $_.Message; ($names | Where-Object { $eventText.Contains($_) }).Count -gt 0 })
        Add-Fact 'events.all' $raw.Count
        Add-Fact 'events.count' $events.Count
        foreach ($logEntry in @($events | Select-Object -First 12)) {
            $line = ([string] $logEntry.Message -replace '\s+', ' ')
            $line = [regex]::Replace($line, 'S-1-[0-9-]+', '<sid>')
            $line = [regex]::Replace($line, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}', '<guid>')
            if ($line.Length -gt 150) { $line = $line.Substring(0, 150) }
            Write-Meting ('METING: [' + $Id + '] AppX-gebeurtenis ' + $logEntry.TimeCreated.ToString('HH:mm:ss') + ' ' + $logEntry.Id + ' n' + $logEntry.Level + ': ' + $line)
        }
    }
    catch {
        Add-Fact 'error' (([string] $_.Exception.Message) -replace '\s+', ' ')
    }
    finally {
        if ($procId -gt 0) { try { Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue } catch { $null = $_ } }
        try {
            foreach ($note in (ConvertTo-List (& $p['CloseStartedProcess']))) { Write-Meting ('METING: [' + $Id + '] ' + ([string] $note)) }
        }
        catch { Add-Fact 'closeError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        $codes = @()
        try { $codes = ConvertTo-List (Remove-TempAccount -P $p) } catch { Add-Fact 'cleanupError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        Add-Fact 'cleanupCodes' ($codes -join ',')
        $script:Lines.Clear()
        try {
            $leftAccounts = 0
            foreach ($name in (ConvertTo-List (& $p['GetRiseAccounts']))) { if ([string] $name -eq $AccountName) { $leftAccounts++ } }
            Add-Fact 'leftAccounts' $leftAccounts
        }
        catch { Add-Fact 'leftError' (([string] $_.Exception.Message) -replace '\s+', ' ') }
        if ('RiseNative' -as [type]) { Add-Fact 'openHandles' ([RiseNative]::OpenHandles) }
    }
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
            try { if ([System.IO.File]::Exists($outPath)) { $text = Read-SharedText -Path $outPath } } catch { $text = '' }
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
    if ([System.IO.File]::Exists($outPath)) {
        $lines = @((Read-SharedText -Path $outPath) -split "`r?`n")
        if ($lines.Count -ge 1 -and $lines[$lines.Count - 1] -eq '') { $lines = @($lines | Select-Object -First ($lines.Count - 1)) }
    }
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
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"lockdown-state-missing","plan":true,"strategy":"Account"}' $last 'op de runner ontbreekt de staat van de lockdown: dat is de eerste reden; het plan noemt de strategie'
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
        Assert-Equal 1 @($lines | Where-Object { $_ -cmatch '^PLAN: als laatste actie voor de taak start de markering verwijderen \(nu afwezig\): ' }).Count 'het plan noemt het weghalen van de markering'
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
        Assert-Equal 1 @($markLines | Where-Object { $_ -cmatch '^PLAN: de markering schrijven \(nu afwezig\)' }).Count 'het plan noemt de markering'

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
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $directory 'Windows\Temp'))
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
                    '$Lab = $false',
                    '$Strategy = ''Account''',
                    ('$WindowsDirectory = ''' + (Join-Path $directory 'Windows') + ''''),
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
        Assert-True ($planLast -cmatch '^RISE-CAPTURE \{"ok":(true|false)(,"reason":"[a-z0-9-]+")?,"plan":true,"strategy":"Account"\}$') ('de planregel als SYSTEM: ' + $planLast)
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
            Assert-Equal 'True' $m['statusFile'] ($id + ': de wachtlus heeft het statusbestand geschreven (echte provider AppendStatusLine)')
            Assert-True ([int] $m['statusLines'] -ge 1) ($id + ': minstens een statusregel')
            Assert-True ($m['statusFirst'] -cmatch '^WACHT: 0 s, ImageState IMAGE_STATE_[A-Z_]+, taak (Running|Queued|Ready)/0x[0-9a-f]+, sysprep-proces [0-9]+( \(CPU [0-9.]+ s, threads [0-9]+, start [0-9]{2}:[0-9]{2}:[0-9]{2}\))?, kinderen \S+, setupact (-|[0-9]+/[0-9]+), setuperr (-|[0-9]+/[0-9]+)$') ($id + ': de eerste statusregel heeft het afgesproken formaat: ' + $m['statusFirst'])
            Assert-True ($m['statusFirst'].Length -le 230) ($id + ': hoogstens 230 tekens')
            Assert-Equal 'True' $m['statusProtected'] ($id + ': het statusbestand erft geen rechten')
            Assert-Equal 'S-1-5-18,S-1-5-32-544' $m['statusSids'] ($id + ': alleen SYSTEM en Administrators hebben toegang')
            Assert-Equal 'FullControl' $m['statusRights'] ($id + ': met volledige toegang')
            Assert-Equal 'True' $m['statusRemoved'] ($id + ': de provider RemoveFile verwijdert het statusbestand')
            ('METING: ' + $id + ': het profiel na het opruimen: geladen ' + $m['profileLoaded'] + ', hive ' + $m['hiveLoaded'] + ', profielmap ' + $m['profileFolder'] + ', blijft staan ' + $m['leftProfiles']) | Out-Host
        }
        Assert-True ($script:Measured.ContainsKey('S2')) 'de meting van S2 (S4U zonder wachtwoord) heeft resultaten'
        $s2 = $script:Measured['S2']
        Assert-Equal 'False' $s2['registered'] 'S4U zonder wachtwoord voor een ander account wordt geweigerd, ook als SYSTEM'
        Assert-True (([string] $s2['registerError']) -match 'E_ACCESSDENIED|0x80070005|Access is denied') ('de fout is toegang geweigerd: ' + [string] $s2['registerError'])
        Assert-Equal '' $s2['cleanupCodes'] 'S2: het opruimen geeft geen fout'
        Assert-Equal '0' $s2['leftAccounts'] 'S2: het account is weg'
    }

    # Het meetscript van het laboratorium (strategie AccountXaml) en de strategie System, echt gedraaid: als tijdelijk account met een verhoogd token (met cmd.exe in
    # plaats van sysprep), met een SystemApps-map die ontbreekt (L1) en met pakketten waarvan het manifest ongeldig is (L2: de registratie mislukt snel en schaadt niets), en
    # een taak als SYSTEM zonder wachtwoord (Y1).
    Invoke-ImageTest -Name 'Live: het meetscript van AccountXaml draait als tijdelijk account, verhoogd, en de strategie System registreert een taak als SYSTEM zonder wachtwoord' -Action {
        $directory = Join-Path $env:WINDIR ('Temp\rise-lab-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        $measured = @{}
        try {
            $helpers = Get-FunctionText -Path $liveTestFile -Name @('Write-Meting', 'Measure-LabScript', 'Measure-SystemStrategy')
            $outPath = Join-Path $directory 'out.txt'
            $text = New-Object System.Collections.Generic.List[string]
            [void] $text.Add('Set-StrictMode -Version Latest')
            [void] $text.Add('$ErrorActionPreference = ''Stop''')
            [void] $text.Add('$script:MeasureFile = ''' + $outPath + '''')
            foreach ($definition in (Get-ScriptDefinition $captureScript)) { [void] $text.Add($definition) }
            foreach ($helper in $helpers) { [void] $text.Add($helper) }
            foreach ($line in @(
                    '$TaskName = ''RISE LiveTest''',
                    '$AccountName = ''rise-livetest''',
                    '$Apply = $true',
                    '$TaskLogonType = ''Password''',
                    '$RequireProfileRemoval = $false',
                    '$Lab = $true',
                    '$Strategy = ''AccountXaml''',
                    ('$WindowsDirectory = ''' + $directory + ''''),
                    'try {',
                    ('    Measure-LabScript -Id ''L1'' -Directory ''' + $directory + ''' -WithManifests $false'),
                    ('    Measure-LabScript -Id ''L2'' -Directory ''' + $directory + ''' -WithManifests $true'),
                    ('    Measure-SystemStrategy -Id ''Y1'' -Directory ''' + $directory + ''''),
                    '}',
                    'catch {',
                    '    Write-Meting (''FOUT in het meetscript: '' + $_.Exception.Message)',
                    '}',
                    'finally {',
                    '    Write-Meting ''KLAAR''',
                    '}')) { [void] $text.Add($line) }

            $run = Invoke-AsSystem -ScriptText ($text -join "`r`n") -Directory $directory -TimeoutSeconds 700
            ('METING: het laboratorium als SYSTEM: klaar ' + $run.Finished + ', resultaat van de taak 0x' + ([int64] $run.TaskResult).ToString('x') + ', ' + $run.Lines.Count + ' regels') | Out-Host
            foreach ($line in $run.Lines) {
                $result = [regex]::Match($line, '^RESULT (\S+) (\w+)=(.*)$')
                if ($result.Success) {
                    $id = $result.Groups[1].Value
                    if (-not $measured.ContainsKey($id)) { $measured[$id] = @{} }
                    $measured[$id][$result.Groups[2].Value] = $result.Groups[3].Value
                }
                ('METING: [lab] ' + $line) | Out-Host
            }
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

        foreach ($id in 'L1', 'L2') {
            Assert-True ($measured.ContainsKey($id)) ('de meting van ' + $id + ' heeft resultaten')
            $m = $measured[$id]
            $measureError = ''
            if ($m.ContainsKey('error')) { $measureError = [string] $m['error'] }
            Assert-Equal '' $measureError ($id + ': het meetscript als tijdelijk account draaide zonder fout in de meting')
            Assert-Equal '0x7' $m['taskResult'] ($id + ': de taak eindigt met de afsluitcode van het programma dat sysprep vervangt (7)')
            Assert-Equal '7' $m['sysprepExit'] ($id + ': het meetscript meldt dezelfde afsluitcode')
            Assert-Equal 'True' $m['whoamiIsAccount'] ($id + ': het meetscript draait als het tijdelijke account')
            Assert-Equal 'S-1-16-12288' $m['integrity'] ($id + ': met een hoog integriteitsniveau')
            Assert-Equal 'True' $m['elevated'] ($id + ': met een verhoogd beheerderstoken')
            Assert-True ($m['session'] -match '^[0-9]+$') ($id + ': het meetscript meldt de sessie')
            Assert-Equal '3' $m['queries'] ($id + ': elk van de drie pakketten is bevraagd (in een eigen kindproces, met limiet)')
            Assert-Equal '0' $m['registrationHangs'] ($id + ': geen registratie die hangt')
            Assert-Equal '' $m['cleanupCodes'] ($id + ': het opruimen geeft geen fout')
            Assert-Equal '0' $m['leftAccounts'] ($id + ': het account is weg')
        }
        Assert-Equal '3' $measured['L1']['skipped'] 'L1: de drie manifesten ontbreken: de registratie wordt overgeslagen en gemeld'
        Assert-Equal '3' $measured['L2']['registered'] 'L2: elk van de drie registraties is in een eigen kindproces gedraaid (en mislukt snel op het ongeldige manifest)'
        Assert-Equal '0' $measured['L2']['skipped'] 'L2: geen enkele is overgeslagen'

        Assert-True ($measured.ContainsKey('Y1')) 'de meting van de strategie System heeft resultaten'
        $y = $measured['Y1']
        $registerError = ''
        if ($y.ContainsKey('registerError')) { $registerError = [string] $y['registerError'] }
        Assert-Equal 'True' $y['registered'] ('Y1: een taak als SYSTEM registreren zonder wachtwoord lukt: ' + $registerError)
        Assert-True (([string] $y['principal']) -match '^(S-1-5-18|SYSTEM|NT AUTHORITY\\SYSTEM)/(ServiceAccount|5)/(Highest|HighestAvailable|1)$') ('Y1: de taak is van SYSTEM, ServiceAccount, met de hoogste rechten: ' + [string] $y['principal'])
        Assert-Equal '0x0' $y['taskResult'] 'Y1: de taak eindigt met 0'
        Assert-Equal 'S-1-5-18' $y['whoamiSid'] 'Y1: het programma draait als SYSTEM'
        Assert-Equal 'False' $y['taskLeft'] 'Y1: de taak is opgeruimd'
    }

    # De fase Diagnose met de echte providers (processen, taken, diensten, gebeurtenissen, accounts, rechten) en echte bestanden in een tijdelijke Windows-map: elk deel is hoogstens 3300 bytes ASCII
    # en de machine en de map blijven ongewijzigd. Wat de runner aan gebeurtenissen en taken heeft, verschilt per run: de toets controleert de vorm en niet de inhoud.
    Invoke-ImageTest -Name 'Live: de fase Diagnose leest de echte machine in zes delen van hoogstens 3300 bytes ASCII en wijzigt niets' -Action {
        $directory = Join-Path $workspace 'diagnose'
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $status = @(1..60 | ForEach-Object { 'WACHT: ' + (($_ - 1) * 30) + ' s, ImageState IMAGE_STATE_COMPLETE, taak Running/0x41301, sysprep-proces 1 (CPU ' + ([double] $_ * 0.4).ToString('0.0', $inv) + ' s, threads 14, start 12:00:05), kinderen dism, setupact ' + (1000 * $_) + '/' + $_ + ', setuperr 0/30' })
        Write-LiveFile (Join-Path $directory 'Temp\rise-capture-status.log') (($status -join "`r`n") + "`r`n")
        $act = @(1..400 | ForEach-Object { '2026-12-22 12:00:00, Info                  SYSPRP regel-' + $_.ToString('000') + ' {00000000-0000-0000-0000-000000000042} ' + ('x' * 60) })
        Write-LiveFile (Join-Path $directory 'System32\Sysprep\Panther\setupact.log') (($act -join "`r`n") + "`r`n")
        $err = @(1..30 | ForEach-Object { '2026-12-22 12:00:01, Error                 SYSPRP fout-' + $_.ToString('000') + ' 0x80073cf2 ' + ('y' * 80) })
        Write-LiveFile (Join-Path $directory 'System32\Sysprep\Panther\setuperr.log') (($err -join "`r`n") + "`r`n")
        $cbs = @(1..25 | ForEach-Object { '2026-12-22 12:00:02, Info                  CBS    cbs-' + $_.ToString('000') + ' Exec: Processing complete. ' + ('z' * 100) })
        Write-LiveFile (Join-Path $directory 'Logs\CBS\CBS.log') (($cbs -join "`r`n") + "`r`n")
        $before = Get-MachineSettings
        $treeBefore = Get-Tree $directory

        $parts = @{}
        foreach ($part in 1..6) {
            $global:LASTEXITCODE = $null
            $lines = @(& $captureScript -Phase Diagnose -Part $part -WindowsDirectory $directory | ForEach-Object { [string] $_ })
            $exit = $global:LASTEXITCODE
            $parts[$part] = $lines
            foreach ($line in $lines) { ('METING: [deel ' + $part + '] ' + $line) | Out-Host }
            Assert-Equal 0 $exit ('deel ' + $part + ': afsluitcode 0')
            Assert-Equal ('RISE-DIAGNOSE {"ok":true,"part":' + $part + '}') $lines[$lines.Count - 1] ('deel ' + $part + ': de resultaatregel')
            Assert-Equal 1 @($lines | Where-Object { $_.StartsWith('RISE-') }).Count ('deel ' + $part + ': precies een resultaatregel')
            $bytes = 0
            foreach ($line in $lines) { $bytes += $line.Length + 2; Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('deel ' + $part + ': ASCII: ' + $line) }
            Assert-True ($bytes -le 3300) ('deel ' + $part + ': hoogstens 3300 bytes, nu ' + $bytes)
        }
        Assert-True ($parts[1][0] -cmatch '^DEEL 1/6: rise-capture-status\.log: bestaat, [0-9]+ bytes') 'deel 1: de kop van het statusbestand'
        Assert-Equal 26 @($parts[1] | Where-Object { $_ -cmatch '^W[0-9]+s IS=' }).Count 'deel 1: de eerste 6 en de laatste 20 regels, korter geschreven met een legenda'
        Assert-True ($parts[2][0] -cmatch '^DEEL 2/6: setupact\.log: bestaat, [0-9]+ bytes') 'deel 2: de kop van setupact.log'
        Assert-Equal 40 @($parts[2] | Where-Object { $_ -match 'regel-[0-9]{3} ' }).Count 'deel 2: de eerste 15 en de laatste 25 regels'
        Assert-True ($parts[2] -contains '  ... (360 regel(s) overgeslagen)') 'deel 2: het aantal regels ertussen'
        Assert-True (($parts[2] -join "`n") -notmatch '000000000042') 'deel 2: de GUID is vervangen'
        Assert-True ($parts[3][0] -cmatch '^DEEL 3/6: setuperr\.log: bestaat, ' -and @($parts[3] | Where-Object { $_ -cmatch '^CBS\.log: bestaat, ' }).Count -eq 1) 'deel 3: setuperr.log en CBS.log'
        Assert-Equal 20 @($parts[3] | Where-Object { $_ -match 'fout-[0-9]{3} ' }).Count 'deel 3: de laatste 20 regels van setuperr.log'
        Assert-Equal 10 @($parts[3] | Where-Object { $_ -match 'cbs-[0-9]{3} ' }).Count 'deel 3: de laatste 10 regels van CBS.log'
        Assert-True ($parts[4][0] -cmatch '^DEEL 4/6: processen, taken en diensten \([0-9]{2}:[0-9]{2}:[0-9]{2}\)$') 'deel 4: de kop'
        Assert-True ($parts[4] -contains 'DIAG: PROC naam#id pOuder sSessie eigenaar cpu(s) tThreads start werkset') 'deel 4: de legenda van de processen'
        Assert-True (@($parts[4] | Where-Object { $_ -cmatch '^PROC \S+#[0-9]+ p[0-9]+ s[0-9]+ ' }).Count -ge 1) 'deel 4: processen uit de lijst, met ouder en sessie'
        Assert-True (@($parts[4] | Where-Object { $_ -cmatch '^(TAKEN: |TAAK )' }).Count -ge 1) 'deel 4: de taken met RISE in de naam (of de melding dat er geen zijn)'
        $services = ($parts[4] | Where-Object { $_.StartsWith('DIENSTEN:') }) -join ' '
        foreach ($name in 'AppXSvc', 'ClipSVC', 'StateRepository', 'TrustedInstaller', 'wuauserv', 'UsoSvc', 'CryptSvc', 'Winmgmt', 'ProfSvc', 'Schedule') { Assert-True ($services -match ([regex]::Escape($name) + ' ')) ('deel 4: de dienst ' + $name) }
        Assert-True ($services -match 'Schedule Running/Automatic;') 'deel 4: de Taakplanner draait en staat op automatisch'
        Assert-True ($parts[5][0] -cmatch '^DEEL 5/6: gebeurtenissen van de laatste 30 minuten \(vanaf [0-9]{2}:[0-9]{2}:[0-9]{2}\)$') 'deel 5: de kop'
        Assert-True (@($parts[5] | Where-Object { $_ -cmatch '^EV (Application|System|App/Sys): ' -or $_ -cmatch '^EV (Application|System) [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]+ ' }).Count -ge 1) 'deel 5: Application en System'
        Assert-True (@($parts[5] | Where-Object { $_ -cmatch '^EV Setup' }).Count -ge 1) 'deel 5: Setup'
        Assert-True (@($parts[5] | Where-Object { $_ -cmatch '^EV Profiel' }).Count -ge 1) 'deel 5: de User Profile Service'

        # Deel 6: de aanmelding en de taak, met de echte providers (accounts, rechten, Administrators, auditpol, Security, WMI en het register).
        Assert-True ($parts[6][0] -cmatch '^DEEL 6/6: aanmelding en taak \([0-9]{2}:[0-9]{2}:[0-9]{2}\)$') 'deel 6: de kop'
        Assert-True ($parts[6] -contains 'TAAKINFO: de taak RISE Sysprep bestaat niet (meer)') 'deel 6: er is geen taak RISE Sysprep op de runner'
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^ACCOUNT rise-sysprep: bestaat niet$' }).Count -eq 1) 'deel 6: het tijdelijke account bestaat niet'
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^ACCOUNT \S+: Enabled (ja|nee), PasswordExpires \S+( [0-9:]+)?, PasswordRequired (ja|nee), UserMayChangePassword (ja|nee), AccountExpires \S+( [0-9:]+)?, PasswordLastSet ' }).Count -ge 1) 'deel 6: de vlaggen van het ingebouwde beheerdersaccount (RID 500)'
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^LSA: DisableDomainCreds=\S+ LsaCfgFlags=\S+ RunAsPPL=\S+ RunAsPPLBoot=\S+ LimitBlankPasswordUse=\S+ NoLMHash=\S+ ForceGuest=\S+$' }).Count -eq 1) 'deel 6: de LSA-instellingen, elke waarde als naam=waarde of afwezig'
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^DEVICEGUARD: EnableVirtualizationBasedSecurity=\S+ RequirePlatformSecurityFeatures=\S+ CredentialGuard\.Enabled=\S+$' }).Count -eq 1) 'deel 6: de Device Guard-instellingen'
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^Win32_DeviceGuard: ' }).Count -eq 1) 'deel 6: Win32_DeviceGuard (de waarden, afwezig of de reden dat het niet te lezen is)'
        foreach ($label in 'Batch', 'DenyBatch', 'Interactive', 'DenyInteractive', 'Network') { Assert-Equal 1 @($parts[6] | Where-Object { $_.StartsWith('RECHT ' + $label + ': ') }).Count ('deel 6: het recht ' + $label) }
        Assert-True (@($parts[6] | Where-Object { $_ -cmatch '^RECHT Batch: .*Administrators' }).Count -eq 1) 'deel 6: Administrators hebben het recht Aanmelden als batchtaak, met een naam in plaats van een SID'
        Assert-True (@($parts[6] | Where-Object { $_.StartsWith('ADMINS: ') -and $_ -notmatch 'niet te lezen' }).Count -eq 1) 'deel 6: de leden van Administrators zijn te lezen'
        Assert-True (@($parts[6] | Where-Object { $_.StartsWith('AUDIT Logon: ') }).Count -eq 1) 'deel 6: de controle op aanmelden'
        Assert-True (@($parts[6] | Where-Object { $_.StartsWith('LOGBOEK Taken: ') }).Count -eq 1) 'deel 6: het logboek van de Taakplanner (aan, uit of ontbreekt)'
        Assert-True (@($parts[6] | Where-Object { $_.StartsWith('SEC: ') -and $_ -notmatch 'niet te lezen' }).Count -eq 1) 'deel 6: Security is te lezen als beheerder'
        Assert-True (($parts[6] -join "`n") -notmatch 'S-1-5-21|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'deel 6: geen SID en geen GUID'

        # Een logboek dat vastgehouden wordt zonder delen: de reden is een sharing violation en de fase breekt niet af.
        $locked = New-Object System.IO.FileStream((Join-Path $directory 'System32\Sysprep\Panther\setuperr.log'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        try {
            $global:LASTEXITCODE = $null
            $lockedLines = @(& $captureScript -Phase Diagnose -Part 3 -WindowsDirectory $directory | ForEach-Object { [string] $_ })
            Assert-Equal 0 $global:LASTEXITCODE 'een vergrendeld logboek stopt de fase niet'
            Assert-True (($lockedLines -join "`n") -match 'setuperr\.log: bestaat, [0-9]+ bytes, .*niet te lezen \(IOException 0x80070020\)') ('de reden: een sharing violation: ' + ($lockedLines -join ' | '))
        }
        finally {
            $locked.Dispose()
        }

        Assert-Equal $before (Get-MachineSettings) 'de diensten, de Store-autoupdate, het account, de taak en de proxy zijn ongewijzigd'
        Assert-Equal $treeBefore (Get-Tree $directory) 'de map is ongewijzigd'
    }

    # De providers van de aanmelding met de echte machine, alleen lezen (op een taak na die de toets zelf maakt en weer verwijdert): het ingebouwde beheerdersaccount op de SID, de
    # vlaggen van een account, de leden van Administrators, een SID naar een naam, de controle op aanmelden, Security, Win32_DeviceGuard, het register en een taak volgens de
    # Taakplanner en schtasks. Wat de runner aan waarden heeft, verschilt per run: de toets controleert de vorm en niet de inhoud.
    Invoke-ImageTest -Name 'Live: de echte providers van de aanmelding (RID 500 op de SID, vlaggen, Administrators, auditpol, Security, LSA, taakgegevens) lezen de machine' -Action {
        foreach ($definition in (Get-ScriptDefinition $captureScript)) { . ([scriptblock]::Create($definition)) }
        $p = New-DefaultProvider
        $builtin = & $p['GetBuiltinAdmin']
        Assert-True ($null -ne $builtin) 'er is een account met RID 500'
        Assert-True ($builtin.Sid -cmatch '^S-1-5-21-[0-9-]+-500$') ('het is op de SID gevonden: ' + $builtin.Sid)
        ('METING: het ingebouwde beheerdersaccount (RID 500) heet ' + $builtin.Name + ', ingeschakeld ' + $builtin.Enabled) | Out-Host
        $flags = & $p['GetAccountFlags'] $builtin.Name
        Assert-True ($null -ne $flags -and $flags.Name -eq $builtin.Name -and $flags.Enabled -is [bool] -and $flags.PasswordRequired -is [bool]) 'de vlaggen van het account zijn te lezen'
        Assert-True ($null -eq (& $p['GetAccountFlags'] 'rise-bestaatniet')) 'een account dat niet bestaat geeft niets'
        $members = ConvertTo-List (& $p['GetGroupMembers'] 'S-1-5-32-544')
        ('METING: de leden van Administrators: ' + (@($members | ForEach-Object { [string] $_ }) -join ', ')) | Out-Host
        Assert-True ($members.Count -ge 1) 'Administrators heeft leden'
        Assert-True (@($members | Where-Object { ([string] $_) -eq $builtin.Name -or ([string] $_) -like ('*\' + $builtin.Name) }).Count -ge 1) 'het ingebouwde beheerdersaccount is lid van Administrators (net localgroup toont een lokaal account zonder de naam van de computer)'
        Assert-Equal 'BUILTIN\Administrators' (& $p['ConvertSidToName'] 'S-1-5-32-544') 'een SID wordt een naam'
        Assert-True ($null -eq (& $p['ConvertSidToName'] 'S-1-5-21-1-2-3-9999')) 'een SID die Windows niet kent geeft niets'
        $audit = & $p['GetAuditLogon']
        ('METING: de controle op aanmelden (Logon): ' + $audit.Text + ' (Success ' + [string] $audit.Success + ', Failure ' + [string] $audit.Failure + ')') | Out-Host
        Assert-True (@('Success and Failure', 'Success', 'Failure', 'No Auditing') -contains $audit.Text) ('de Engelse tekst van auditpol wordt herkend: ' + $audit.Text)
        Assert-True (($null -ne $audit.Success) -and ($null -ne $audit.Failure)) 'en Success en Failure zijn bekend'
        $events = ConvertTo-List (& $p['GetSecurityLogons'] @($env:USERNAME, $builtin.Name) ([DateTime]::UtcNow.AddMinutes(-10)) 6)
        ('METING: Security 4624, 4625 en 4648 van de laatste 10 minuten voor ' + $env:USERNAME + ' en ' + $builtin.Name + ': ' + $events.Count) | Out-Host
        Assert-True ($events.Count -le 6) 'hoogstens 6'
        try {
            $guard = & $p['GetDeviceGuard']
            if ($null -eq $guard) { 'METING: Win32_DeviceGuard: geen instantie' | Out-Host }
            else { ('METING: Win32_DeviceGuard: ingesteld ' + (@($guard.Configured) -join ',') + ', draait ' + (@($guard.Running) -join ',') + ', VBS-status ' + $guard.Status) | Out-Host }
        }
        catch { ('METING: Win32_DeviceGuard is niet te lezen: ' + $_.Exception.Message) | Out-Host }
        foreach ($name in $script:LsaValues) { ('METING: Lsa ' + $name + ' = ' + [string] (& $p['GetRegistryValue'] $script:LsaKey $name)) | Out-Host }
        foreach ($name in $script:DeviceGuardValues) { ('METING: DeviceGuard ' + $name + ' = ' + [string] (& $p['GetRegistryValue'] $script:DeviceGuardKey $name)) | Out-Host }
        ('METING: DeviceGuard CredentialGuard Enabled = ' + [string] (& $p['GetRegistryValue'] $script:CredentialGuardKey 'Enabled')) | Out-Host

        # Een taak volgens de Taakplanner en volgens schtasks, en zoals het script ze toont.
        $taskName = 'RISE LiveTest Detail'
        $TaskName = $taskName
        $script:LogonUsers = @($builtin.Name)
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        try {
            $action = New-ScheduledTaskAction -Execute $cmd -Argument '/c exit 0'
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            [void] (Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force)
            $detail = & $p['GetTaskDetail'] $taskName
            Assert-True ($null -ne $detail) 'de taak is te lezen'
            Assert-True ($detail.LogonType -match '^(ServiceAccount|5)$' -and $detail.RunLevel -match '^(Highest|1)$' -and $detail.UserId -match '^(SYSTEM|S-1-5-18|NT AUTHORITY\\SYSTEM)$') ('de gegevens van de taak: ' + $detail.LogonType + '/' + $detail.RunLevel + '/' + $detail.UserId)
            Assert-True ($detail.Priority -match '^[0-9]+$' -and $detail.MultipleInstances -ne '' -and $detail.IdleSettings -ne '') 'met de prioriteit, wat er bij een tweede start gebeurt en de instellingen voor stilstand'
            $lines = ConvertTo-List (& $p['GetSchtasksLines'] $taskName)
            foreach ($field in 'Status', 'Last Run Time', 'Last Result', 'Logon Mode', 'Run As User', 'Schedule Type', 'Scheduled Task State') {
                Assert-True (@($lines | Where-Object { ([string] $_) -match ('^\s*' + [regex]::Escape($field) + '\s*:') }).Count -ge 1) ('schtasks geeft het veld ' + $field)
            }
            $items = ConvertTo-List (Get-TaskDetailItem -P $p)
            foreach ($item in $items) { ('METING: ' + $item.Text) | Out-Host }
            Assert-True (@($items | Where-Object { $_.Text -match '^TAAKINFO RISE LiveTest Detail: LogonType=\S+ RunLevel=\S+ UserId=\S+ Priority=[0-9]+ MultipleInstances=\S+ IdleSettings=' }).Count -eq 1) 'de regel TAAKINFO'
            Assert-True (@($items | Where-Object { $_.Text -match '^SCHTASKS Status=\S+; Last Run Time=.+; Last Result=\S+; Scheduled Task State=Enabled$' }).Count -eq 1) 'de eerste regel SCHTASKS'
            Assert-True (@($items | Where-Object { $_.Text -match '^SCHTASKS Logon Mode=.+; Run As User=.+; Schedule Type=.+$' }).Count -eq 1) 'de tweede regel SCHTASKS'
            $account = ConvertTo-List (Get-AccountFlagItem -P $p)
            Assert-True ($account.Count -eq 1 -and $account[0].Text -cmatch ('^ACCOUNT ' + [regex]::Escape($builtin.Name) + ': Enabled (ja|nee), PasswordExpires ')) 'de regel ACCOUNT voor het ingebouwde beheerdersaccount'
            $security = ConvertTo-List (Get-SecuritySettingItem -P $p)
            Assert-Equal 3 $security.Count 'drie regels voor LSA, Device Guard en Win32_DeviceGuard'
            $rights = ConvertTo-List (Get-RightItem -P $p)
            Assert-True (@($rights | Where-Object { $_.Text -cmatch '^RECHT Batch: .*Administrators' }).Count -eq 1) 'het recht Batch noemt Administrators met een naam'
        }
        finally {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            $script:LogonUsers = $null
        }
        Assert-True ($null -eq (& $p['GetTaskDetail'] $taskName)) 'de taak is weer weg'
    }

    # Het logboek van de Taakplanner en de controle op aanmelden aan en weer terug, met de echte providers (wevtutil en auditpol), en de gebeurtenissen van een taak lezen.
    Invoke-ImageTest -Name 'Live: het logboek van de Taakplanner en de controle op aanmelden gaan tijdelijk aan en daarna terug naar de oorspronkelijke stand, en de gebeurtenissen van een taak zijn te lezen' -Action {
        foreach ($definition in (Get-ScriptDefinition $captureScript)) { . ([scriptblock]::Create($definition)) }
        $p = New-DefaultProvider
        $script:Lines.Clear()
        $logName = $script:TaskEventLogName
        $original = ConvertTo-List (& $p['FindEventLog'] $logName)
        Assert-Equal 1 $original.Count 'het logboek van de Taakplanner bestaat'
        $wasEnabled = [bool] $original[0].Enabled
        $auditBefore = & $p['GetAuditLogon']
        ('METING: voor de run: ' + $logName + ' aan ' + $wasEnabled + ', auditpol Logon: ' + $auditBefore.Text) | Out-Host
        $taskName = 'RISE LiveTest Gebeurtenis'
        $TaskName = $taskName
        $state = $null
        try {
            $state = Enable-DiagLogging -P $p
            foreach ($line in $script:Lines) { ('METING: ' + $line) | Out-Host }
            $script:Lines.Clear()
            $during = ConvertTo-List (& $p['FindEventLog'] $logName)
            Assert-True ([bool] $during[0].Enabled) 'tijdens de run staat het logboek aan'
            if ($null -ne $auditBefore.Success) {
                $auditDuring = & $p['GetAuditLogon']
                Assert-True ([bool] $auditDuring.Success -and [bool] $auditDuring.Failure) 'en de controle op aanmelden staat op Success en Failure'
            }
            # Een taak die iets doet: de Taakplanner schrijft er gebeurtenissen over, en het script leest ze (alleen die van de taak).
            $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
            $action = New-ScheduledTaskAction -Execute $cmd -Argument '/c exit 0'
            $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
            [void] (Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Force)
            Start-ScheduledTask -TaskName $taskName
            $found = @()
            for ($i = 0; $i -lt 20 -and $found.Count -lt 2; $i++) {
                Start-Sleep -Seconds 2
                $taskEvents = ConvertTo-List (Get-TaskEventItem -P $p -Max 10)
                $found = @($taskEvents | Where-Object { $_.Text -match '^TAAKEV ' })
            }
            foreach ($item in $found) { ('METING: ' + $item.Text) | Out-Host }
            Assert-True ($found.Count -ge 1) 'de Taakplanner heeft gebeurtenissen van de taak geschreven en het script leest ze'
            Assert-True ($found.Count -le 10) 'hoogstens 10'
            foreach ($item in $found) { Assert-True ($item.Text -cmatch '^TAAKEV [0-9]{2}:[0-9]{2}:[0-9]{2} [0-9]+ n[0-9?]: .+' -and $item.Text.Length -le 175) ('de vorm van een gebeurtenis: ' + $item.Text) }
            Assert-True (@($found | Where-Object { $_.Text -cmatch '^TAAKEV [0-9:]{8} (100|102|107|110|129|200|201) n' }).Count -ge 1) 'met een bekende gebeurtenis van de taak (100, 102, 107, 110, 129, 200 of 201)'
        }
        finally {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
            Restore-DiagLogging -P $p -State $state
        }
        foreach ($line in $script:Lines) { ('METING: ' + $line) | Out-Host }
        $after = ConvertTo-List (& $p['FindEventLog'] $logName)
        Assert-Equal $wasEnabled ([bool] $after[0].Enabled) 'het logboek van de Taakplanner staat weer zoals het stond'
        $auditAfter = & $p['GetAuditLogon']
        Assert-Equal $auditBefore.Text $auditAfter.Text 'en de controle op aanmelden ook'
    }

    Invoke-ImageTest -Name 'Live: het laboratorium weigert zonder -Apply en zonder -WeggegooideVm, de strategieen van alleen het laboratorium weigeren zonder -Lab en een strategie buiten de fase Capture bestaat niet; niets wijzigt' -Action {
        $before = Get-MachineSettings
        $cases = @(
            @{ Arguments = @{ Lab = $true; WeggegooideVm = $true }; Reason = 'lab-needs-apply'; Last = 'RISE-CAPTURE {"ok":false,"reason":"lab-needs-apply","strategy":"Account","lab":true}' },
            @{ Arguments = @{ Lab = $true; Apply = $true }; Reason = 'lab-needs-disposable-vm'; Last = 'RISE-CAPTURE {"ok":false,"reason":"lab-needs-disposable-vm","strategy":"Account","lab":true}' },
            @{ Arguments = @{ Lab = $true; Apply = $true; Strategy = 'System' }; Reason = 'lab-needs-disposable-vm'; Last = 'RISE-CAPTURE {"ok":false,"reason":"lab-needs-disposable-vm","strategy":"System","lab":true}' },
            @{ Arguments = @{ Strategy = 'AccountXaml'; Apply = $true }; Reason = 'strategy-needs-lab'; Last = 'RISE-CAPTURE {"ok":false,"reason":"strategy-needs-lab","strategy":"AccountXaml"}' },
            @{ Arguments = @{ Strategy = 'System'; Apply = $true }; Reason = 'strategy-needs-lab'; Last = 'RISE-CAPTURE {"ok":false,"reason":"strategy-needs-lab","strategy":"System"}' },
            @{ Arguments = @{ Strategy = 'TaskBuiltinAdmin'; Apply = $true }; Reason = 'strategy-needs-lab'; Last = 'RISE-CAPTURE {"ok":false,"reason":"strategy-needs-lab","strategy":"TaskBuiltinAdmin"}' },
            @{ Arguments = @{ Strategy = 'StartProcessBuiltinAdmin'; Apply = $true }; Reason = 'strategy-needs-lab'; Last = 'RISE-CAPTURE {"ok":false,"reason":"strategy-needs-lab","strategy":"StartProcessBuiltinAdmin"}' },
            @{ Arguments = @{ Lab = $true; Apply = $true; Strategy = 'StartProcessBuiltinAdmin' }; Reason = 'lab-needs-disposable-vm'; Last = 'RISE-CAPTURE {"ok":false,"reason":"lab-needs-disposable-vm","strategy":"StartProcessBuiltinAdmin","lab":true}' },
            @{ Arguments = @{ Phase = 'Mark'; Strategy = 'StartProcess'; Apply = $true }; Reason = 'strategy-needs-capture-phase'; Last = 'RISE-MARK {"ok":false,"reason":"strategy-needs-capture-phase"}' },
            @{ Arguments = @{ Phase = 'Diagnose'; Part = 1; Strategy = 'TaskS4U' }; Reason = 'strategy-needs-capture-phase'; Last = 'RISE-DIAGNOSE {"ok":false,"reason":"strategy-needs-capture-phase"}' },
            @{ Arguments = @{ Phase = 'Diagnose'; Apply = $true }; Reason = 'part-required'; Last = 'RISE-DIAGNOSE {"ok":false,"reason":"part-required"}' },
            @{ Arguments = @{ Phase = 'Diagnose'; Part = 6; TaskEventLog = $true }; Reason = 'task-event-log-needs-capture'; Last = 'RISE-DIAGNOSE {"ok":false,"reason":"task-event-log-needs-capture"}' }
        )
        foreach ($entry in $cases) {
            $global:LASTEXITCODE = $null
            $arguments = $entry.Arguments
            $lines = @(& $captureScript @arguments | ForEach-Object { [string] $_ })
            $exit = $global:LASTEXITCODE
            Assert-Equal 1 $exit ($entry.Reason + ': afsluitcode 1')
            Assert-Equal $entry.Last $lines[$lines.Count - 1] ($entry.Reason + ': de resultaatregel')
            Assert-Equal 0 @($lines | Where-Object { $_.StartsWith('CONTROLE') }).Count ($entry.Reason + ': geen controle gedaan')
        }
        Assert-Equal $before (Get-MachineSettings) 'de diensten, de Store-autoupdate, het account, de taak en de proxy zijn ongewijzigd'
    }

    # De native aanmelding, als laatste (een mislukking hier houdt de toetsen hierboven niet tegen). Alles vanuit SYSTEM, zoals Run Command, met cmd.exe en whoami in plaats van sysprep:
    #   1. De LOGONPROBE met de echte providers (LogonUser, secedit, net localgroup): de native hulpklasse compileert met Add-Type, de drie logontypes geven een resultaat per type (ja of nee,
    #      Win32-foutcode, duur), een fout wachtwoord geeft overal mislukt met 1326, het wachtwoord staat nergens in de regels en alle handvatten zijn daarna dicht.
    #   2. De strategie StartProcess met LogonUser en CreateProcessAsUser als een nieuw tijdelijk account (T1 en T2, het programma eindigt met 0 en met 42). Wat Windows daarmee op de runner
    #      doet, is een METING (Learn: CreateProcessWithLogonW werkt niet vanuit SYSTEM, CreateProcessAsUser wel; of het kind op de runner start, is niet vooraf te weten). Vast staat: het starten
    #      lukt of geeft een volledige foutmelding met de Win32-foutcode, de wachtlus meldt de afsluitcode zoals het proces hem gaf (0 geeft geen code, een andere code geeft sysprep-failed met
    #      de code in hex), het account is weg en alle handvatten zijn dicht. Draaide het proces als het account en met onze code, dan is de afsluitcode ook de verwachte.
    #   3. Het contract van de wachtlus met een eigen launcher (C1, C2, C3: dezelfde klasse, als de huidige gebruiker, met bekende afsluitcodes 0, 42 en 0xC0000142 als UInt32): 0 geeft geen
    #      code, elke andere code geeft sysprep-failed met de code in hex, het account wordt opgeruimd en de handvatten zijn dicht. Dit hangt niet af van wat Windows met een ander account doet.
    Invoke-ImageTest -Name 'Live: de native aanmelding: de LOGONPROBE, de strategie StartProcess met LogonUser en CreateProcessAsUser, en het afsluitcode-contract van de wachtlus met een eigen launcher' -Action {
        $directory = Join-Path $env:WINDIR ('Temp\rise-lab-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        $measured = @{}
        try {
            $helpers = Get-FunctionText -Path $liveTestFile -Name @('Write-Meting', 'Measure-StartProcess', 'Measure-LogonProbe')
            $outPath = Join-Path $directory 'out.txt'
            $text = New-Object System.Collections.Generic.List[string]
            [void] $text.Add('Set-StrictMode -Version Latest')
            [void] $text.Add('$ErrorActionPreference = ''Stop''')
            [void] $text.Add('$script:MeasureFile = ''' + $outPath + '''')
            foreach ($definition in (Get-ScriptDefinition $captureScript)) { [void] $text.Add($definition) }
            foreach ($helper in $helpers) { [void] $text.Add($helper) }
            foreach ($line in @(
                    '$TaskName = ''RISE LiveTest''',
                    '$AccountName = ''rise-livetest''',
                    '$Apply = $true',
                    '$TaskLogonType = ''Password''',
                    '$RequireProfileRemoval = $false',
                    '$Lab = $true',
                    '$Strategy = ''StartProcess''',
                    ('$WindowsDirectory = ''' + $directory + ''''),
                    'try {',
                    ('    Measure-LogonProbe -Id ''P1'' -Directory ''' + $directory + ''''),
                    ('    Measure-StartProcess -Id ''T1'' -Directory ''' + $directory + ''''),
                    ('    Measure-StartProcess -Id ''T2'' -Directory ''' + $directory + ''' -ExitCode 42'),
                    ('    Measure-StartProcess -Id ''C1'' -Directory ''' + $directory + ''' -Launcher Current'),
                    ('    Measure-StartProcess -Id ''C2'' -Directory ''' + $directory + ''' -ExitCode 42 -Launcher Current'),
                    ('    Measure-StartProcess -Id ''C3'' -Directory ''' + $directory + ''' -ExitCode 3221225794 -Launcher Current'),
                    '}',
                    'catch {',
                    '    Write-Meting (''FOUT in het meetscript: '' + $_.Exception.Message)',
                    '}',
                    'finally {',
                    '    Write-Meting ''KLAAR''',
                    '}')) { [void] $text.Add($line) }

            $run = Invoke-AsSystem -ScriptText ($text -join "`r`n") -Directory $directory -TimeoutSeconds 600
            ('METING: de native aanmelding als SYSTEM: klaar ' + $run.Finished + ', resultaat van de taak 0x' + ([int64] $run.TaskResult).ToString('x') + ', ' + $run.Lines.Count + ' regels') | Out-Host
            foreach ($line in $run.Lines) {
                $result = [regex]::Match($line, '^RESULT (\S+) (\w+)=(.*)$')
                if ($result.Success) {
                    $id = $result.Groups[1].Value
                    if (-not $measured.ContainsKey($id)) { $measured[$id] = @{} }
                    $measured[$id][$result.Groups[2].Value] = $result.Groups[3].Value
                }
                ('METING: [lab] ' + $line) | Out-Host
            }
        }
        finally {
            foreach ($user in @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lt-*' })) { Remove-LocalUser -Name $user.Name -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
        Assert-Equal 0 @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lt-*' }).Count 'er blijft geen account van de meting staan'

        # 1. De LOGONPROBE.
        Assert-True ($measured.ContainsKey('P1')) 'de meting van de LOGONPROBE heeft resultaten'
        $probe = $measured['P1']
        $probeError = ''
        if ($probe.ContainsKey('error')) { $probeError = [string] $probe['error'] }
        Assert-Equal '' $probeError ('de LOGONPROBE draaide zonder fout in de meting: ' + $probeError)
        Assert-Equal 'True' $probe['compiled'] 'de native hulpklasse compileert met Add-Type (zonder dat is er geen LogonUser)'
        ('METING: de LOGONPROBE: Add-Type duurde ' + [string] $probe['compileSeconds'] + ' s; met het goede wachtwoord ' + [string] $probe['goodTypes'] + ' gelukt ' + [string] $probe['goodOk'] + ' fouten ' + [string] $probe['goodErrors'] + ' ms ' + [string] $probe['goodMs'] + '; met een fout wachtwoord gelukt ' + [string] $probe['wrongOk'] + ' fouten ' + [string] $probe['wrongErrors'] + ' (' + [string] $probe['wrongTexts'] + ')') | Out-Host
        Assert-Equal 'BATCH,INTERACTIVE,NETWORK' $probe['goodTypes'] 'drie logontypes, in die volgorde'
        $goodOk = @(([string] $probe['goodOk']) -split ',')
        $goodErrors = @(([string] $probe['goodErrors']) -split ',')
        for ($i = 0; $i -lt 3; $i++) {
            if ($goodOk[$i] -eq 'True') { Assert-Equal '0' $goodErrors[$i] ('een logontype dat slaagt, geeft foutcode 0 (type ' + ($i + 1) + ')') }
            else { Assert-True ([int] $goodErrors[$i] -gt 0) ('een logontype dat mislukt, geeft een foutcode (type ' + ($i + 1) + ')') }
        }
        Assert-Equal 'False,False,False' $probe['wrongOk'] 'met een fout wachtwoord mislukt elk logontype'
        Assert-Equal '1326,1326,1326' $probe['wrongErrors'] 'met ERROR_LOGON_FAILURE (1326): de Win32-foutcode komt zoals Windows hem geeft in het resultaat'
        Assert-True ([int] $probe['lineCount'] -ge 3) 'de regels: het resultaat per type en de rechten in twee regels'
        Assert-True (([string] $probe['firstLine']) -cmatch '^LOGONPROBE rise-lt-p1: BATCH (ja|nee) [0-9]+/0x[0-9a-f]+ [0-9]+ ms, INTERACTIVE (ja|nee) [0-9]+/0x[0-9a-f]+ [0-9]+ ms, NETWORK (ja|nee) [0-9]+/0x[0-9a-f]+ [0-9]+ ms$') ('de eerste regel heeft de afgesproken vorm: ' + [string] $probe['firstLine'])
        Assert-Equal 'False' $probe['secretInLines'] 'het wachtwoord staat nergens in de regels'
        Assert-Equal '' $probe['cleanupCodes'] 'P1: het opruimen geeft geen fout'
        Assert-Equal '0' $probe['leftAccounts'] 'P1: het account is weg'
        Assert-Equal '0' $probe['openHandles'] 'P1: alle handvatten van de LOGONPROBE zijn dicht'

        # 2. De strategie StartProcess met LogonUser en CreateProcessAsUser als een nieuw tijdelijk account (een meting; de vaste eisen staan hierboven).
        foreach ($entry in @(@{ Id = 'T1'; ExitText = '0x0'; Outcome = '' }, @{ Id = 'T2'; ExitText = '0x2a'; Outcome = 'sysprep-failed' })) {
            $id = [string] $entry.Id
            Assert-True ($measured.ContainsKey($id)) ('de meting van de strategie StartProcess (' + $id + ') heeft resultaten')
            $t = $measured[$id]
            $startError = ''
            if ($t.ContainsKey('startError')) { $startError = [string] $t['startError'] }
            ('METING: StartProcess ' + $id + ': gestart ' + [string] $t['started'] + ', logontype ' + [string] $t['logonType'] + ', fout ' + $startError + ', wachtlus ' + [string] $t['outcome'] + ', afsluitcode ' + [string] $t['exitCode'] + ', bewijs ' + [string] $t['evidenceFiles'] + ', proces als het account ' + [string] $t['userIsAccount'] + ', Administrators aan ' + [string] $t['administratorsEnabled'] + ', hoog integriteitsniveau ' + [string] $t['highIntegrity'] + ', bestanden ' + [string] $t['files']) | Out-Host
            Assert-True (($t['started'] -eq 'True') -or ($startError.Length -gt 0)) ($id + ': het starten lukt of geeft een foutmelding met tekst')
            if ($t['started'] -eq 'True') {
                Assert-True ($t['logonType'] -in 'BATCH', 'INTERACTIVE') ($id + ': het gebruikte logontype is gemeld: ' + [string] $t['logonType'])
                Assert-True (([string] $t['exitCode']) -cmatch '^(0x[0-9a-f]+|onleesbaar)$') ($id + ': de afsluitcode in hex: ' + [string] $t['exitCode'])
                # Het contract, voor elke code: 0 geeft geen code, al het andere sysprep-failed met de code in hex.
                if ($t['exitCode'] -eq '0x0') { Assert-Equal '' $t['outcome'] ($id + ': afsluitcode 0: de wachtlus meldt geen fout') }
                else {
                    Assert-Equal 'sysprep-failed' $t['outcome'] ($id + ': een afsluitcode anders dan 0: sysprep-failed')
                    Assert-True (([string] $t['sysprepLine']).Contains('resultaat ' + [string] $t['exitCode'])) ($id + ': de uitvoer noemt de code in hex: ' + [string] $t['sysprepLine'])
                }
                if ($t['exitCode'] -eq $entry.ExitText) {
                    # Het proces voerde onze opdracht uit: dan was het ook het tijdelijke account.
                    Assert-Equal 'True' $t['evidenceFiles'] ($id + ': het proces schreef zijn bewijs')
                    Assert-Equal 'True' $t['userIsAccount'] ($id + ': het proces draait als het tijdelijke account')
                    Assert-Equal $entry.Outcome $t['outcome'] ($id + ': de uitkomst van de wachtlus')
                }
                else {
                    ('METING: StartProcess ' + $id + ': het proces eindigde met ' + [string] $t['exitCode'] + ' in plaats van ' + $entry.ExitText + ': het kind van CreateProcessAsUser draaide onze opdracht niet (op deze runner)') | Out-Host
                }
            }
            else {
                Assert-True ($startError -match 'Win32Exception' -and $startError -match 'NativeErrorCode [0-9]+') ($id + ': de foutmelding noemt de uitzondering en de Win32-foutcode: ' + $startError)
                Assert-True ($startError -notmatch '[A-Za-z0-9!#*+=?@_-]{32}') ($id + ': het wachtwoord staat niet in de foutmelding')
            }
            Assert-Equal '' $t['cleanupCodes'] ($id + ': het opruimen geeft geen fout')
            Assert-Equal '0' $t['leftAccounts'] ($id + ': het account is weg')
            Assert-Equal '0' $t['openHandles'] ($id + ': alle handvatten zijn dicht (proces, token, profiel, omgevingsblok)')
        }

        # 3. Het contract van de wachtlus met een eigen launcher: dit hangt niet af van wat Windows met een ander account doet.
        foreach ($entry in @(@{ Id = 'C1'; ExitText = '0x0'; Outcome = '' }, @{ Id = 'C2'; ExitText = '0x2a'; Outcome = 'sysprep-failed' }, @{ Id = 'C3'; ExitText = '0xc0000142'; Outcome = 'sysprep-failed' })) {
            $id = [string] $entry.Id
            Assert-True ($measured.ContainsKey($id)) ('de meting met de eigen launcher (' + $id + ') heeft resultaten')
            $c = $measured[$id]
            $launchError = ''
            if ($c.ContainsKey('startError')) { $launchError = [string] $c['startError'] }
            Assert-Equal 'True' $c['started'] ($id + ': de eigen launcher start het proces: ' + $launchError)
            Assert-Equal $entry.ExitText $c['exitCode'] ($id + ': de wachtlus leest de afsluitcode zoals het proces hem gaf (UInt32, in hex)')
            Assert-Equal $entry.Outcome $c['outcome'] ($id + ': 0 geeft geen code, al het andere sysprep-failed')
            if ($entry.Outcome -ne '') { Assert-True (([string] $c['sysprepLine']).Contains('resultaat ' + $entry.ExitText)) ($id + ': de uitvoer noemt de code in hex: ' + [string] $c['sysprepLine']) }
            Assert-Equal 'True' $c['evidenceFiles'] ($id + ': het proces voerde zijn opdracht uit')
            Assert-Equal '' $c['cleanupCodes'] ($id + ': het opruimen geeft geen fout')
            Assert-Equal '0' $c['leftAccounts'] ($id + ': het account is weg')
            Assert-Equal '0' $c['openHandles'] ($id + ': alle handvatten zijn dicht')
        }
    }

    # De gewone Capture (het productiepad, zonder -Lab), als laatste: het echte script met -Apply -Phase Capture -Strategy X en alle controles, vanuit SYSTEM, met een vervanger voor sysprep (cmd.exe
    # in plaats van sysprep.exe; NOOIT het echte sysprep op de runner) op een nagemaakte map voor RISE, Windows en de pakketten (zie Measure-ProductionCapture voor wat nagemaakt is). Vast staat:
    #   P1  StartProcess, de vervanger slaagt: afsluitcode 0 en RISE-CAPTURE ok met de ImageState en de strategie, de vervanger draaide als het tijdelijke account (LogonUser en CreateProcessAsUser),
    #       de markering is weg (als laatste voor het proces startte), lockdown.json blijft, het statusbestand is weg, het account en alle handvatten zijn weg, er is geen taak.
    #   P2  StartProcess, de vervanger eindigt met 42: sysprep-failed met de code in hex, de LOGONPROBE bij een mislukking, het statusbestand blijft, account en handvatten zijn toch opgeruimd.
    #   P3  TaskS4U, de vervanger slaagt: dezelfde eisen met een taak als het tijdelijke account (logontype S4U); de taak en het account zijn weg.
    # Gemeten (METING, niet afgedwongen): of het profiel van het account na UnloadUserProfile (StartProcess) of na de taak (TaskS4U) te verwijderen is.
    Invoke-ImageTest -Name 'Live: de gewone Capture (productiepad, zonder -Lab) draait met StartProcess en TaskS4U een vervanger voor sysprep als het tijdelijke account, met alle controles, en ruimt alles op' -Action {
        $directory = Join-Path $env:WINDIR ('Temp\rise-prod-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        $measured = @{}
        $scriptLines = @{}
        try {
            $copy = Join-Path $directory 'Prepare-Capture.ps1'
            Copy-Item -LiteralPath $captureScript -Destination $copy
            $helpers = Get-FunctionText -Path $liveTestFile -Name @('Write-Meting', 'Measure-ProductionCapture')
            $outPath = Join-Path $directory 'out.txt'
            $text = New-Object System.Collections.Generic.List[string]
            [void] $text.Add('Set-StrictMode -Version Latest')
            [void] $text.Add('$ErrorActionPreference = ''Stop''')
            [void] $text.Add('$script:MeasureFile = ''' + $outPath + '''')
            foreach ($helper in $helpers) { [void] $text.Add($helper) }
            foreach ($line in @(
                    'try {',
                    ('    Measure-ProductionCapture -Id ''P1'' -Directory ''' + $directory + ''' -CaptureScript ''' + $copy + ''' -Strategy ''StartProcess'''),
                    ('    Measure-ProductionCapture -Id ''P2'' -Directory ''' + $directory + ''' -CaptureScript ''' + $copy + ''' -Strategy ''StartProcess'' -StandInExit 42'),
                    ('    Measure-ProductionCapture -Id ''P3'' -Directory ''' + $directory + ''' -CaptureScript ''' + $copy + ''' -Strategy ''TaskS4U'''),
                    '}',
                    'catch {',
                    '    Write-Meting (''FOUT in het meetscript: '' + $_.Exception.Message)',
                    '}',
                    'finally {',
                    '    Write-Meting ''KLAAR''',
                    '}')) { [void] $text.Add($line) }

            $run = Invoke-AsSystem -ScriptText ($text -join "`r`n") -Directory $directory -TimeoutSeconds 600
            ('METING: de gewone Capture als SYSTEM: klaar ' + $run.Finished + ', resultaat van de taak 0x' + ([int64] $run.TaskResult).ToString('x') + ', ' + $run.Lines.Count + ' regels') | Out-Host
            foreach ($line in $run.Lines) {
                $result = [regex]::Match($line, '^RESULT (\S+) (\w+)=(.*)$')
                if ($result.Success) {
                    $id = $result.Groups[1].Value
                    if (-not $measured.ContainsKey($id)) { $measured[$id] = @{} }
                    $measured[$id][$result.Groups[2].Value] = $result.Groups[3].Value
                }
                ('METING: [productie] ' + $line) | Out-Host
            }
        }
        finally {
            foreach ($user in @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lp-*' })) { Remove-LocalUser -Name $user.Name -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
        Assert-Equal 0 @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-lp-*' }).Count 'er blijft geen account van de meting staan'

        foreach ($entry in @(
                @{ Id = 'P1'; Strategy = 'StartProcess'; Exit = '0'; Ok = $true; Reason = '' },
                @{ Id = 'P2'; Strategy = 'StartProcess'; Exit = '1'; Ok = $false; Reason = 'sysprep-failed' },
                @{ Id = 'P3'; Strategy = 'TaskS4U'; Exit = '0'; Ok = $true; Reason = '' })) {
            $id = [string] $entry.Id
            Assert-True ($measured.ContainsKey($id)) ($id + ': de meting heeft resultaten')
            $m = $measured[$id]
            $errorText = ''
            if ($m.ContainsKey('error')) { $errorText = [string] $m['error'] }
            Assert-Equal '' $errorText ($id + ': de meting draaide zonder fout: ' + $errorText)
            ('METING: ' + $id + ' (' + $entry.Strategy + '): ' + [string] $m['seconds'] + ' s, afsluitcode ' + [string] $m['exit'] + ', ' + [string] $m['last'] + ', het bewijs draaide als ' + [string] $m['evidenceUser'] + ', profielmap blijft ' + [string] $m['profileFolderLeft'] + ', openstaande handvatten ' + [string] $m['openHandles']) | Out-Host

            # De resultaatregel en de afsluitcode, met de strategie.
            Assert-Equal $entry.Exit $m['exit'] ($id + ': de afsluitcode')
            if ($entry.Ok) { Assert-Equal ('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"' + $entry.Strategy + '"}') $m['last'] ($id + ': de resultaatregel: ok, de ImageState en de strategie, zonder lab') }
            else { Assert-Equal ('RISE-CAPTURE {"ok":false,"reason":"' + $entry.Reason + '","strategy":"' + $entry.Strategy + '"}') $m['last'] ($id + ': de resultaatregel met de reden en de strategie, zonder lab') }
            Assert-Equal 'True' $m['ascii'] ($id + ': alleen ASCII')
            Assert-True ([int] $m['bytes'] -lt 3500) ($id + ': de uitvoer past in de 4 KB van Run Command: ' + [string] $m['bytes'] + ' bytes')

            # Wat er van RISE op de VM blijft: de markering is weg, lockdown.json blijft, er is niets van een eerste start, en alles van de run is opgeruimd.
            Assert-Equal 'False' $m['markerLeft'] ($id + ': de markering van de bouw-VM is weg (als laatste voor sysprep startte)')
            Assert-Equal 'True' $m['lockdownLeft'] ($id + ': lockdown.json blijft')
            Assert-Equal 'lockdown.json' $m['stateFiles'] ($id + ': state bevat alleen lockdown.json')
            Assert-Equal '0' $m['logFiles'] ($id + ': logs is leeg')
            Assert-Equal '0' $m['accountLeft'] ($id + ': het tijdelijke account is weg')
            Assert-Equal 'False' $m['taskLeft'] ($id + ': er is geen taak van de run meer')
            Assert-True (-not $m.ContainsKey('forcedCleanup')) ($id + ': het script ruimde zelf alles op (geen opruiming door de toets)')
            Assert-Equal '2' $m['storeValue'] ($id + ': de Store-autoupdate is gezet (in het nepregister)')
            if ($m.ContainsKey('openHandles')) { Assert-Equal '0' $m['openHandles'] ($id + ': alle handvatten van het proces zijn dicht') }
            # De vervanger draaide, en als het tijdelijke account (niet als SYSTEM).
            Assert-Equal 'True' $m['evidenceRan'] ($id + ': de vervanger voor sysprep draaide')
            Assert-Equal 'True' $m['userIsAccount'] ($id + ': en draaide als het tijdelijke account: ' + [string] $m['evidenceUser'])
            if ($entry.Ok) { Assert-Equal 'False' $m['statusFile'] ($id + ': het statusbestand gaat weg bij een succes') }
            else { Assert-Equal 'True' $m['statusFile'] ($id + ': het statusbestand blijft bij een mislukking (de fase Diagnose deel 1 toont het)') }
        }

        # De uitvoer van het script zelf: wat bij de resultaatregel hoort. StartProcess noemt LogonUser en CreateProcessAsUser en sluit het profiel; een mislukking toont de LOGONPROBE.
        $p1 = @($run.Lines | Where-Object { $_.StartsWith('SCRIPT [P1] ') } | ForEach-Object { $_.Substring(12) })
        $p2 = @($run.Lines | Where-Object { $_.StartsWith('SCRIPT [P2] ') } | ForEach-Object { $_.Substring(12) })
        $p3 = @($run.Lines | Where-Object { $_.StartsWith('SCRIPT [P3] ') } | ForEach-Object { $_.Substring(12) })
        Assert-True ($p1.Count -gt 3 -and $p2.Count -gt 3 -and $p3.Count -gt 3) 'de uitvoer van de drie runs is er'
        Assert-Equal 'RISE capture-voorbereiding (UITVOEREN, strategie StartProcess)' $p1[0] 'P1: de eerste regel noemt de strategie'
        Assert-Equal 'RISE capture-voorbereiding (UITVOEREN, strategie TaskS4U)' $p3[0] 'P3: de eerste regel noemt de strategie'
        Assert-True (@($p1 | Where-Object { $_ -match '^STARTPROC: LogonUser (BATCH|INTERACTIVE) gelukt' }).Count -eq 1) 'P1: LogonUser slaagde (en het type staat in de uitvoer)'
        Assert-True (@($p1 | Where-Object { $_ -eq 'STARTPROC: profiel ontladen (UnloadUserProfile)' }).Count -eq 1) 'P1: het profiel is ontladen voor het account werd opgeruimd'
        Assert-True (@($p1 | Where-Object { $_.StartsWith('LOGONPROBE') }).Count -eq 0) 'P1: geen LOGONPROBE bij een succes'
        Assert-True (@($p2 | Where-Object { $_ -match '^SYSPREP: het gestarte proces is geeindigd met resultaat 0x2a zonder dat ImageState is bereikt$' }).Count -eq 1) 'P2: de afsluitcode in hex'
        Assert-True (@($p2 | Where-Object { $_ -match '^LOGONPROBE rise-lp-p2: BATCH (ja|nee) ' }).Count -eq 1) 'P2: de LOGONPROBE staat bij de mislukking'
        Assert-True (@($p3 | Where-Object { $_.StartsWith('STARTPROC:') }).Count -eq 0) 'P3: een taak en geen gestart proces'
        foreach ($tail in @(@{ Id = 'P1'; Lines = $p1 }, @{ Id = 'P3'; Lines = $p3 })) {
            Assert-True (@($tail.Lines | Where-Object { $_ -match '^OK: na het opruimen is ImageState nog IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE, markering weg, state en logs schoon, geen rise-account' }).Count -eq 1) ($tail.Id + ': de eindcontrole van de productie')
        }
        foreach ($id in 'P1', 'P2', 'P3') { Assert-True ([string] $measured[$id]['exit'] -ne '') ($id + ': het script gaf een afsluitcode') }
    }

    # De registratie van de XAML-pakketten van Windows (Learn: 'Fix Black Screen After Running Sysprep as System on Windows 11 or Windows Server 2025'), als laatste, ALLEEN ALS METING: wat de runner
    # (Windows Server 2025, geen Windows 11) van MicrosoftWindows.Client.CBS, Microsoft.UI.Xaml.CBS en MicrosoftWindows.Client.Core zegt voor SYSTEM (Get-AppxPackage -AllUsers, Get-AppxProvisionedPackage
    # -Online) en wat er voor een NIEUW tijdelijk account gebeurt dat via het pad van StartProcess (LogonUser, LoadUserProfile, CreateProcessAsUser, batch-aanmelding in sessie 0) een proces start dat
    # zestien seconden lang vraagt welke pakketten voor zijn profiel zijn geregistreerd. De uitkomst gaat naar de log (regels METING) en naar de documentatie; niets ervan is een eis, want wat een gezonde
    # machine toont, is niet vastgesteld. Vast staat alleen dat de meting klaar kwam en dat account en handvatten weg zijn.
    Invoke-ImageTest -Name 'Live: meting van de XAML-pakketten van Windows als SYSTEM en voor een nieuw tijdelijk account via het pad van StartProcess (alleen een meting; het account en de handvatten zijn daarna weg)' -Action {
        $directory = Join-Path $env:WINDIR ('Temp\rise-xaml-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        $measured = @{}
        $run = $null
        try {
            $helpers = Get-FunctionText -Path $liveTestFile -Name @('Write-Meting', 'Get-Prop', 'Measure-XamlRegistration')
            $outPath = Join-Path $directory 'out.txt'
            $text = New-Object System.Collections.Generic.List[string]
            [void] $text.Add('Set-StrictMode -Version Latest')
            [void] $text.Add('$ErrorActionPreference = ''Stop''')
            [void] $text.Add('$script:MeasureFile = ''' + $outPath + '''')
            foreach ($definition in (Get-ScriptDefinition $captureScript)) { [void] $text.Add($definition) }
            foreach ($helper in $helpers) { [void] $text.Add($helper) }
            foreach ($line in @(
                    '$TaskName = ''RISE LiveTest''',
                    '$AccountName = ''rise-livetest''',
                    '$Apply = $true',
                    '$TaskLogonType = ''Password''',
                    '$RequireProfileRemoval = $false',
                    '$Lab = $true',
                    '$Strategy = ''StartProcess''',
                    ('$WindowsDirectory = ''' + $directory + ''''),
                    'try {',
                    ('    Measure-XamlRegistration -Id ''X1'' -Directory ''' + $directory + ''''),
                    '}',
                    'catch {',
                    '    Write-Meting (''FOUT in het meetscript: '' + $_.Exception.Message)',
                    '}',
                    'finally {',
                    '    Write-Meting ''KLAAR''',
                    '}')) { [void] $text.Add($line) }

            $run = Invoke-AsSystem -ScriptText ($text -join "`r`n") -Directory $directory -TimeoutSeconds 420
            ('METING: de XAML-pakketten als SYSTEM: klaar ' + $run.Finished + ', resultaat van de taak 0x' + ([int64] $run.TaskResult).ToString('x') + ', ' + $run.Lines.Count + ' regels') | Out-Host
            foreach ($line in $run.Lines) {
                $result = [regex]::Match($line, '^RESULT (\S+) ([\w.]+)=(.*)$')
                if ($result.Success) {
                    $id = $result.Groups[1].Value
                    if (-not $measured.ContainsKey($id)) { $measured[$id] = @{} }
                    $measured[$id][$result.Groups[2].Value] = $result.Groups[3].Value
                }
                ('METING: [xaml] ' + $line) | Out-Host
            }
        }
        finally {
            foreach ($user in @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-xm-*' })) { Remove-LocalUser -Name $user.Name -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
        }
        Assert-Equal 0 @(Get-LocalUser -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'rise-xm-*' }).Count 'er blijft geen account van de meting staan'

        Assert-True ($null -ne $run -and $run.Finished) 'de meting kwam klaar binnen de tijd'
        Assert-True ($measured.ContainsKey('X1')) 'de meting heeft resultaten'
        $x = $measured['X1']
        $failure = ''
        if ($x.ContainsKey('error')) { $failure = [string] $x['error'] }
        Assert-Equal '' $failure ('de meting draaide zonder onverwachte fout: ' + $failure)
        foreach ($when in 'before', 'after') {
            foreach ($package in 'ClientCBS', 'XamlCBS', 'ClientCore') {
                $key = $when + '.' + $package
                $found = '(niet gemeten)'
                if ($x.ContainsKey($key + '.found')) { $found = [string] $x[$key + '.found'] }
                $status = ''
                if ($x.ContainsKey($key + '.status')) { $status = [string] $x[$key + '.status'] }
                $users = ''
                if ($x.ContainsKey($key + '.users')) { $users = [string] $x[$key + '.users'] }
                ('METING: XAML-pakket ' + $package + ' (' + $when + '): gevonden ' + $found + ', status ' + $status + ', gebruikers ' + $users) | Out-Host
            }
        }
        ('METING: XAML: Windows ' + [string] $x['windows'] + '; gestart ' + [string] $x['started'] + '; afsluitcode ' + [string] $x['exitCode'] + '; de eerste ronde van het account: ' + [string] $x['user.first'] + '; de laatste: ' + [string] $x['user.last']) | Out-Host
        Assert-Equal '0' $x['leftAccounts'] 'het tijdelijke account is weg'
        if ($x.ContainsKey('openHandles')) { Assert-Equal '0' $x['openHandles'] 'alle handvatten van het proces zijn dicht' }
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
