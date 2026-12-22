Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. Er draait GEEN sysprep. Hij toetst wat
# de gewone toets met een nepwereld niet kan toetsen: de echte providers van Prepare-Capture.ps1.
#   1. Het plan (zonder -Apply) leest de echte machine, geeft alle controles en een geldige planregel en wijzigt niets.
#   2. Het tijdelijke account, de taak met een opgeslagen wachtwoord en de hoogste rechten, de wachtlus op de echte taak en de echte
#      opruiming (taak, profiel, account) werken, met cmd.exe /c exit 0 in plaats van sysprep en een eigen account en taaknaam.
#   3. De overige providers: de Store-autoupdate als DWORD 2 (daarna teruggezet), de WinHTTP-proxy en de leesopdrachten.
# De functies en de $script:-waarden komen uit het script zelf (de parser leest ze eruit), dus de toets draait de code die op de
# VM draait. Wat hij meet, staat in de uitvoer (regels METING); de README noemt het onder 'Open punten'.
$captureScript = Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1'
$workspace = New-TestWorkspace
$liveAccount = 'rise-livetest'
$liveTask = 'RISE LiveTest'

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

# Meet wat het profiel geladen houdt na een taak met een opgeslagen wachtwoord: de staat in Win32_UserProfile en ProfileList, de hive in
# HKEY_USERS, de aanmeldsessies en de processen van het account. Een fout hier is geen fout van de toets: ze wordt alleen getoond.
function Show-ProfileDiagnostics {
    param([string] $Sid, [string] $Name)
    $read = { param($Object, $Property) $found = $Object.PSObject.Properties[$Property]; if ($null -eq $found) { return '(afwezig)' }; return [string] $found.Value }
    try {
        $cim = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'")
        if ($null -eq $cim) { 'METING: Win32_UserProfile: geen profiel' | Out-Host }
        else { ('METING: Win32_UserProfile: Loaded=' + (& $read $cim 'Loaded') + ' Status=' + (& $read $cim 'Status') + ' LocalPath=' + (& $read $cim 'LocalPath') + ' LastUseTime=' + (& $read $cim 'LastUseTime')) | Out-Host }
        $item = Get-ItemProperty -LiteralPath ('HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $Sid) -ErrorAction SilentlyContinue
        if ($null -eq $item) { 'METING: ProfileList: de sleutel ontbreekt' | Out-Host }
        else { ('METING: ProfileList: RefCount=' + (& $read $item 'RefCount') + ' State=' + (& $read $item 'State') + ' ProfileImagePath=' + (& $read $item 'ProfileImagePath')) | Out-Host }
        ('METING: HKEY_USERS\<SID> bestaat: ' + (Test-Path -LiteralPath ('Registry::HKEY_USERS\' + $Sid))) | Out-Host
        $sessions = @(Get-CimInstance -ClassName Win32_LoggedOnUser | Where-Object { $_.Antecedent.Name -eq $Name } | ForEach-Object { [string] $_.Dependent.LogonId })
        ('METING: aanmeldsessies van het account: ' + $sessions.Count + ' (' + ($sessions -join ',') + ')') | Out-Host
        $owned = New-Object System.Collections.Generic.List[string]
        foreach ($process in @(Get-CimInstance -ClassName Win32_Process)) {
            $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction SilentlyContinue
            if ($null -ne $owner -and [string] $owner.Sid -eq $Sid) { [void] $owned.Add($process.Name + '(' + $process.ProcessId + ')') }
        }
        ('METING: processen van het account: ' + $owned.Count + ' ' + ($owned -join ', ')) | Out-Host
        return [string] ($sessions | Select-Object -First 1)
    }
    catch {
        ('METING: de diagnose van het profiel mislukte: ' + $_.Exception.Message) | Out-Host
        return ''
    }
}

# Een korte regel met de staat van de aanmeldsessie, de hive en het profiel, voor het wachten tot het profiel loskomt.
function Get-ProfileStateText {
    param([string] $Sid, [string] $SessionId)
    $parts = New-Object System.Collections.Generic.List[string]
    try {
        if ($SessionId) { [void] $parts.Add('sessie bestaat ' + [bool] (Get-CimInstance -ClassName Win32_LogonSession -Filter ("LogonId='" + $SessionId + "'"))) }
        [void] $parts.Add('hive geladen ' + (Test-Path -LiteralPath ('Registry::HKEY_USERS\' + $Sid)))
        $cim = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'")
        if ($null -eq $cim) { [void] $parts.Add('profiel weg') } else { [void] $parts.Add('Loaded ' + $cim.Loaded) }
    }
    catch {
        [void] $parts.Add('fout: ' + $_.Exception.Message)
    }
    return ($parts -join ', ')
}

try {
    Invoke-ImageTest -Name 'Live: Prepare-Capture zonder -Apply leest de echte machine, geeft alle controles en een geldige planregel en wijzigt niets' -Action {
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
        $expectedChecks = @('proces-64-bit', 'lockdown-klaar', 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'eerste-start-taak', 'bouwmap-weg', 'geen-herstart-nodig', 'geen-openstaande-servicing',
            'geen-extensies', 'bitlocker-ontsleuteld', 'dvd-driver-aan', 'vm-agent-aanwezig', 'image-state-klaar', 'aanmeldrecht-batchtaak', 'sysprep')
        foreach ($name in $expectedChecks) {
            Assert-True ($checks.ContainsKey($name)) "de controle $name staat in de uitvoer"
        }
        Assert-Equal $expectedChecks.Count $checks.Count 'het plan toont alle controles en geen andere, ook als de eerste al faalt'
        Assert-Equal 'lockdown-state-missing' $checks['lockdown-klaar'] 'de staat van de lockdown ontbreekt in de tijdelijke map'
        foreach ($name in 'rise-state-leeg', 'rise-logs-leeg', 'rise-tijdelijke-bestanden', 'bouwmap-weg') { Assert-Equal 'OK' $checks[$name] "controle $name in een lege tijdelijke map" }
        Assert-True (@('OK', 'first-boot-task-missing', 'first-boot-task-disabled', 'first-boot-task-running') -contains $checks['eerste-start-taak']) 'de echte taaklezer geeft een bekende uitkomst'
        Assert-True ($checks['bitlocker-ontsleuteld'] -ne 'bitlocker-unknown') 'de BitLocker-lezer (WMI) geeft een uitkomst: een naamruimte die ontbreekt telt als niets versleuteld'
        Assert-True (@('OK', 'sysprep-running') -contains $checks['sysprep']) 'sysprep.exe bestaat op de runner en draait niet'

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
        Assert-Equal 'Password' $xml.Task.Principals.Principal.LogonType 'de taak in het plan heeft een opgeslagen wachtwoord'

        Assert-Equal $before (Get-MachineSettings) 'de diensten, de Store-autoupdate, het account, de taak en de proxy zijn ongewijzigd'
        Assert-Equal $treeBefore (Get-Tree $directory) 'de tijdelijke map is ongewijzigd'
    }

    Invoke-ImageTest -Name 'Live: het tijdelijke account en de taak als dat account draaien een onschuldig commando; de echte wachtlus en opruiming laten niets achter' -Action {
        foreach ($definition in (Get-ScriptDefinition $captureScript)) { . ([scriptblock]::Create($definition)) }
        $TaskName = $liveTask
        $AccountName = $liveAccount
        $script:SysprepArguments = '/c exit 0'
        $script:PollSeconds = 3
        $script:TimeoutSeconds = 180
        $p = New-DefaultProvider
        $full = $env:COMPUTERNAME + '\' + $AccountName
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $tempSecret = New-RandomPassword
        [void] $script:Secrets.Add($tempSecret)

        $codes = Remove-TempAccount -P $p
        Assert-Equal 0 $codes.Count 'er stond nog niets van een eerdere run'
        $cleanup = @()
        $sessionId = ''
        $accountSid = ''
        $watch = [Diagnostics.Stopwatch]::StartNew()
        try {
            & $p['CreateAccount'] $AccountName $tempSecret
            $account = & $p['GetAccount'] $AccountName
            $accountSid = $account.Sid
            Assert-True ($null -ne $account) 'het account bestaat'
            Assert-True ($account.Sid -cmatch '\AS-1-5-21-[0-9-]+\z') ('de SID van het account: ' + $account.Sid)
            $members = @()
            try {
                $members = @(Get-LocalGroupMember -SID 'S-1-5-32-544' | ForEach-Object { [string] $_.Name })
            }
            catch {
                # Een groep met een SID die niet te herleiden is, laat Get-LocalGroupMember falen; net.exe leest hem wel.
                $members = @(& (Join-Path $env:WINDIR 'System32\net.exe') localgroup Administrators | ForEach-Object { $env:COMPUTERNAME + '\' + ([string] $_).Trim() })
            }
            Assert-True ($members -contains $full) ('het account is lid van Administrators: ' + ($members -join ', '))

            $xml = (New-SysprepTaskXml -Account $full -SysprepPath $cmd) -join "`r`n"
            & $p['RegisterTask'] $TaskName $xml $full $tempSecret
            $registered = & $p['GetTask'] $TaskName
            Assert-True ($null -ne $registered) 'de taak is geregistreerd'
            Assert-Equal 267011L $registered.LastTaskResult 'de taak heeft nog nooit gedraaid (0x41303)'
            $real = Get-ScheduledTask -TaskName $TaskName
            Assert-Equal 'Password' ([string] $real.Principal.LogonType) 'de taak heeft een opgeslagen wachtwoord'
            Assert-Equal 'Highest' ([string] $real.Principal.RunLevel) 'met de hoogste rechten'
            Assert-True (([string] $real.Principal.UserId).EndsWith($AccountName)) ('als het tijdelijke account: ' + [string] $real.Principal.UserId)
            Assert-Equal 0 @($real.Triggers | Where-Object { $null -ne $_ }).Count 'zonder trigger'

            # De wachtlus ziet de taak slagen en neemt dan ImageState over als bereikt; alle andere onderdelen zijn de echte.
            $waitProvider = @{}
            foreach ($key in $p.Keys) { $waitProvider[$key] = $p[$key] }
            $getTask = $p['GetTask']
            $name = $TaskName
            $waitProvider['GetImageState'] = {
                $task = & $getTask $name
                if ($null -ne $task -and $task.State -eq 'Ready' -and $task.LastTaskResult -eq 0) { return 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE' }
                return 'IMAGE_STATE_COMPLETE'
            }.GetNewClosure()
            & $p['StartTask'] $TaskName
            $outcome = Wait-ForSysprep -P $waitProvider
            ('METING: wachtlus: ' + $outcome + ' na ' + [int] $watch.Elapsed.TotalSeconds + ' seconden') | Out-Host
            Assert-Equal '' $outcome ('de wachtlus ziet de taak slagen: ' + ($script:Lines -join ' | '))
            $final = & $p['GetTask'] $TaskName
            ('METING: de taak eindigde met resultaat 0x' + ([int64] $final.LastTaskResult).ToString('x') + ' en staat op ' + $final.State) | Out-Host
            Assert-Equal 0L $final.LastTaskResult 'cmd /c exit 0 als het tijdelijke account eindigt met 0'
            $userProfile = & $p['GetProfile'] $account.Sid
            if ($null -eq $userProfile) { 'METING: het profiel van het account is niet gemaakt door de taak' | Out-Host } else { ('METING: profiel gemaakt: ' + $userProfile.LocalPath + ' (geladen ' + $userProfile.Loaded + ')') | Out-Host }
            $sessionId = Show-ProfileDiagnostics -Sid $account.Sid -Name $AccountName
        }
        finally {
            # Gemeten op de runner: het profiel blijft geladen nadat de taak is afgelopen. De opruiming wacht hier vijf minuten en toont om de
            # dertig seconden of de aanmeldsessie, de hive en het profiel nog bestaan: zo is te zien hoe lang het duurt.
            $script:PollSeconds = 5
            $script:ProfileTries = 60
            $cleanupProvider = @{}
            foreach ($key in $p.Keys) { $cleanupProvider[$key] = $p[$key] }
            $realSleep = $p['Sleep']
            $stateText = ${function:Get-ProfileStateText}
            $meter = @{ Seconds = 0 }
            $cleanupProvider['Sleep'] = {
                param($Seconds)
                & $realSleep $Seconds
                $meter.Seconds = $meter.Seconds + $Seconds
                if (($meter.Seconds % 30) -lt $Seconds) { ('METING: na ' + $meter.Seconds + ' seconden wachten: ' + (& $stateText -Sid $accountSid -SessionId $sessionId)) | Out-Host }
            }.GetNewClosure()
            $cleanup = Remove-TempAccount -P $cleanupProvider
            ('METING: na het opruimen: ' + $(if ($accountSid) { Get-ProfileStateText -Sid $accountSid -SessionId $sessionId } else { 'geen account' })) | Out-Host
        }
        foreach ($line in $script:Lines) { ('METING: ' + $line) | Out-Host }
        Assert-Equal 0 $cleanup.Count ('het opruimen geeft geen fout: ' + ($cleanup -join ','))
        Assert-True ($null -eq (Get-LocalUser -Name $AccountName -ErrorAction SilentlyContinue)) 'het account is weg'
        Assert-True ($null -eq (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) 'de taak is weg'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path (Join-Path $env:SystemDrive 'Users') $AccountName))) 'de profielmap is weg'
        Assert-True (-not (($script:Lines -join "`n").Contains($tempSecret))) 'het wachtwoord staat nergens in de uitvoer'
    }

    Invoke-ImageTest -Name 'Live: de echte providers voor de Store-autoupdate, de WinHTTP-proxy en de leesopdrachten' -Action {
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
        $WindowsDirectory = $env:WINDIR
        $command = & $p['GetSysprepCommand']
        ('METING: sysprep-commando: ' + $command.Path + ' ' + $command.Arguments) | Out-Host
        Assert-True ([System.IO.File]::Exists($command.Path)) 'sysprep.exe bestaat op het afgesproken pad'
        Assert-Equal '/oobe /generalize /quiet /quit' $command.Arguments 'met de afgesproken argumenten'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
