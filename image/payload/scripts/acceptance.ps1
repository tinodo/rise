# acceptance.ps1 - de aanvalstest (op de VM: C:\RISE\bin\acceptance.ps1). Draait op een TEST-VM, via
# Run Command als SYSTEM. Het script maakt een tijdelijke standaardgebruiker met een willekeurig wachtwoord,
# probeert als die gebruiker te doen wat een student niet mag, en meldt per poging blocked of allowed. Het
# ruimt de gebruiker, zijn profiel, de processen en de werkmap ALTIJD op, ook na een fout.
# De pogingen starten als die gebruiker ZONDER de Taakplanner: LogonUser, LoadUserProfile en CreateProcessAsUser vanuit SYSTEM (RiseLaunch.psm1;
# de strategie StartProcess van Prepare-Capture.ps1). Een taak onder een nieuw lokaal account startte op een kale Azure-VM met Windows 11 nooit een proces.
# De service Secondary Logon blijft uit (geen runas en geen runAsUser). De uitkomst komt uit de afsluitcode van het proces EN uit de logboeken van Windows
# (App Control 3076/3077, AppLocker 8003/8004/8006/8007/8028/8029, Defender 1121/1122, Security 5157).
# De launcher heeft Add-Type nodig (volle taalmodus, DLL toegestaan). Onder een gehandhaafde applicatiecontrole stopt het script voor er iets is
# gewijzigd met de voorbereidingscode launcher-unavailable. Een mislukte start geeft ook een eigen code (batch-logon-denied, logon-failed,
# launch-failed, profile-missing) en in het resultaat een korte diagnose (veld diagnose: de aanmeldtypen, het profiel, de Win32-foutcode; nooit het wachtwoord).
# Een uitkomst volgt alleen uit bewijs dat bij de poging hoort: allowed met bewijs dat het programma deed wat gevraagd
# werd (bij een controle precies dat), blocked met een event, een foutcode of een firewallbeleid dat erbij hoort, en
# error bij twijfel (zie Resolve-RiseAttemptOutcome in RiseVm.psm1).
# Een rechtenpoging (no-shutdown-right, het recht om af te sluiten) is een whoami /priv als de student, met de lijst in een
# bestand: het proces draait RiseShell.exe --privileges <bestand>, dat de rechten van het token van de student schrijft, en
# SYSTEM leest het bestand daarna. whoami /priv zelf kan niet: de uitvoer van het proces wordt niet vastgelegd en cmd en PowerShell
# zijn voor de student geblokkeerd.
# Er wordt niets afgesloten en er draait geen shutdown-opdracht voor deze poging.
# Zonder -Apply is dit een plan: het script toont de pogingen en wijzigt niets.
# Met -Apply schrijft het precies een JSON-document naar de uitvoer (schema: acceptance-result.schema.json,
# kleiner dan 3500 bytes). Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt:
# Test-RiseAcceptanceResult (RiseVm.psm1) geeft dan $false.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [int] $AttemptSeconds = 20,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Onder een gehandhaafde applicatiecontrole draait een script dat niet is toegestaan in Constrained Language Mode, en dan laden de modules niet eens (type-omzettingen en New-Object zijn beperkt)
# en kan de launcher geen Add-Type gebruiken. Met -Apply meldt het script dat met een eigen code, met alleen wat in die modus mag (tekst samenvoegen), voor er iets is geladen of gewijzigd.
# Het document volgt acceptance-result.schema.json; de gewone weg (ConvertTo-RiseAcceptanceResult) kan hier niet. Gemeten op een kale runner met de sessie in Constrained Language Mode:
# zonder deze regels stopt het script op de eerste New-Object en geeft geen enkel document.
if ($Apply -and ([string] $ExecutionContext.SessionState.LanguageMode) -ne 'FullLanguage') {
    $languageMode = [string] $ExecutionContext.SessionState.LanguageMode
    $moment = '1970-01-01T00:00:00Z'
    try { $moment = [datetime]::UtcNow.ToString('yyyy-MM-dd''T''HH:mm:ss''Z''', [cultureinfo]::InvariantCulture) } catch { Write-Verbose 'de tijd is niet te lezen' }
    Write-Output ('{"schema":1,"pass":false,"setup":"launcher-unavailable","cleanup":true,"time":"' + $moment + '","results":{},"unexpected":[],"diagnose":"launcher language-mode=' + $languageMode + '; the modules and the launcher need FullLanguage"}')
    exit 0
}

# Run Command start dit script met -File: in een script met [CmdletBinding()] is $PSScriptRoot onder Windows PowerShell 5.1 dan nog leeg in de standaardwaarden van param() (PowerShell/PowerShell #4688).
# Daarom staat de standaardwaarde van -LibPath hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
# De launcher staat in een eigen module en alleen dit script laadt hem (Add-Type). Laadt hij niet, dan meldt -Apply dat als launcher-unavailable en wijzigt niets.
$script:LaunchModuleError = ''
try {
    Import-Module -Name (Join-Path $LibPath 'RiseLaunch.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
}
catch {
    $script:LaunchModuleError = 'module-not-loaded: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)
}
Set-RiseRoot -Path $Root

$script:Lines = New-Object System.Collections.Generic.List[string]
$script:Launches = New-Object System.Collections.Generic.List[string]
$script:CloseFailed = $false
# Wat de launcher liet zien, voor het veld diagnose van het resultaat: de uitkomst van de controle, het aanmeldtype, de afsluitcode van het eerste proces (de voorbereiding),
# het aantal starten en mislukte starten, de aantekening van de eerste start en die van de eerste mislukte start. Nooit het wachtwoord.
$script:Diag = @{ Launcher = ''; LogonType = ''; Preflight = ''; Launches = 0; Failed = 0; First = ''; Failure = '' }

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text $Text -MaxLength 400))
}

function Get-Provider {
    param([string] $Name, [scriptblock] $Default)
    if ($null -ne $Providers -and $Providers.ContainsKey($Name) -and $null -ne $Providers[$Name]) { return $Providers[$Name] }
    return $Default
}

# Houdt bij wat de launcher bij een start liet zien (voor het veld diagnose): het aanmeldtype, het aantal starten en mislukte starten, de aantekening van de eerste start
# en die van de eerste mislukte start met de poging erbij. Launch is de samenvatting van de provider LaunchProcess (leeg als de provider niets gaf).
function Register-LaunchNote {
    param($Attempt, $Launch)
    $script:Diag.Launches++
    if ($null -eq $Launch) { return }
    $note = [string] (Get-RiseAnyProperty $Launch @('Note'))
    $type = [string] (Get-RiseAnyProperty $Launch @('LogonType'))
    if ($type) { $script:Diag.LogonType = $type }
    if (-not $script:Diag.First -and $note) { $script:Diag.First = $note }
    if ([string] (Get-RiseAnyProperty $Launch @('Stage'))) {
        $script:Diag.Failed++
        if (-not $script:Diag.Failure) { $script:Diag.Failure = ([string] $Attempt.Id) + ': ' + $note }
    }
}

# De diagnose voor het resultaat: korte feiten van de launcher, hoogstens 300 tekens ASCII, zonder wachtwoord.
function Get-AcceptanceDiagnose {
    $parts = New-Object System.Collections.Generic.List[string]
    if ($script:Diag.Launcher) { [void] $parts.Add('launcher ' + $script:Diag.Launcher) }
    if ($script:Diag.LogonType) { [void] $parts.Add('type=' + $script:Diag.LogonType) }
    if ($script:Diag.Preflight) { [void] $parts.Add('preflight ' + $script:Diag.Preflight) }
    if ($script:Diag.Launches -gt 0) { [void] $parts.Add('starts=' + $script:Diag.Launches + ' failed=' + $script:Diag.Failed) }
    if ($script:Diag.First) { [void] $parts.Add('first ' + $script:Diag.First) }
    if ($script:Diag.Failure) { [void] $parts.Add('fail ' + $script:Diag.Failure) }
    return (ConvertTo-RiseAscii -Text ($parts -join '; ') -MaxLength 300)
}

function New-RandomToken {
    $bytes = New-Object byte[] 4
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($bytes) } finally { $generator.Dispose() }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function New-RandomPassword {
    $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#%+=?@_')
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $characters = New-Object System.Collections.Generic.List[char]
        foreach ($set in $sets) {
            for ($i = 0; $i -lt 6; $i++) {
                $bytes = New-Object byte[] 4
                $generator.GetBytes($bytes)
                [void] $characters.Add($set[[int] ([BitConverter]::ToUInt32($bytes, 0) % $set.Length)])
            }
        }
        $array = $characters.ToArray()
        for ($i = $array.Length - 1; $i -gt 0; $i--) {
            $bytes = New-Object byte[] 4
            $generator.GetBytes($bytes)
            $j = [int] ([BitConverter]::ToUInt32($bytes, 0) % ($i + 1))
            $swap = $array[$i]; $array[$i] = $array[$j]; $array[$j] = $swap
        }
        return (-join $array)
    }
    finally {
        $generator.Dispose()
    }
}

# Standaard-providers: de echte machine. De tests vervangen ze.
function Get-AcceptanceProviders {
    $p = @{}
    $p['CreateUser'] = {
        param($Name, $Password)
        $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
        [void] (New-LocalUser -Name $Name -Password $secure -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE aanvalstest (tijdelijk)')
        Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $Name
    }
    $p['UserSid'] = { param($Name) (Get-LocalUser -Name $Name -ErrorAction Stop).SID.Value }
    $p['UserExists'] = { param($Name) $null -ne (Get-LocalUser -Name $Name -ErrorAction SilentlyContinue) }
    $p['UserProfile'] = {
        param($Sid)
        $profile = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction SilentlyContinue
        if ($null -eq $profile) { return $null }
        return [string] $profile.LocalPath
    }
    $p['RemoveProfile'] = {
        param($Sid)
        Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction SilentlyContinue | Remove-CimInstance -ErrorAction Stop
    }
    $p['RemoveUser'] = { param($Name) Remove-LocalUser -Name $Name -ErrorAction Stop }
    $p['KillProcesses'] = {
        param($Name)
        foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $Name) })) {
            try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { Write-Verbose 'proces niet gestopt' }
        }
    }
    # De launcher (RiseLaunch.psm1): LogonUser, LoadUserProfile en CreateProcessAsUser vanuit SYSTEM, geen Taakplanner. LauncherCheck compileert de C# (Add-Type) en
    # meldt of dat kan. LaunchProcess start een proces als de student en geeft een samenvatting (Started, Stage, Error, LogonType, Note); een mislukte stap is geen
    # uitzondering. ProcessInfo geeft de staat in de vorm van een taak (State, LastResult, LastRunTime); StopProcess stopt het proces en CloseProcess sluit het
    # handvat, ontlaadt het profiel en sluit het token.
    $p['LauncherCheck'] = {
        if ($script:LaunchModuleError) { return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = $script:LaunchModuleError } }
        return (Test-RiseLauncherAvailable)
    }
    $p['LaunchProcess'] = {
        param($LaunchName, $Program, $Arguments, $User, $Password)
        Start-RiseStudentProcess -Name $LaunchName -Program $Program -Arguments $Arguments -User $User -Password $Password
    }
    $p['ProcessInfo'] = { param($LaunchName) Get-RiseStudentProcessInfo -Name $LaunchName }
    $p['StopProcess'] = { param($LaunchName) Stop-RiseStudentProcess -Name $LaunchName }
    $p['CloseProcess'] = { param($LaunchName) Close-RiseStudentProcess -Name $LaunchName }
    $p['Exists'] = { param($Path) Test-Path -LiteralPath $Path -PathType Leaf }
    $p['DirectoryExists'] = { param($Path) Test-Path -LiteralPath $Path -PathType Container }
    $p['RemoveDirectory'] = { param($Path) if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } }
    $p['RemoveFile'] = { param($Path) if (Test-Path -LiteralPath $Path -PathType Leaf) { Remove-Item -LiteralPath $Path -Force -ErrorAction Stop } }
    # Wat een geslaagde aanval op de machine achterlaat: een registersleutel of een service. Alleen voor het opruimen.
    $p['RegistryKeyExists'] = {
        param($Name)
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $key = $base.OpenSubKey($Name)
            if ($null -eq $key) { return $false }
            $key.Dispose()
            return $true
        }
        finally {
            $base.Dispose()
        }
    }
    $p['RemoveRegistryKey'] = {
        param($Name)
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try { $base.DeleteSubKeyTree($Name, $false) } finally { $base.Dispose() }
    }
    $p['ServiceExists'] = { param($Name) $null -ne (Get-Service -Name $Name -ErrorAction SilentlyContinue) }
    $p['RemoveService'] = {
        param($Name)
        $null = & (Join-Path $env:SystemRoot 'System32\sc.exe') delete $Name
        if ($LASTEXITCODE -ne 0) { throw 'sc-delete-failed' }
    }
    # De actieve firewall voor het oordeel over een netwerkpoging: de profielen en alle uitgaande toestaanregels met hun filters.
    $p['FirewallState'] = {
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Name = [string] $_.Name; Enabled = [string] $_.Enabled; DefaultOutboundAction = [string] $_.DefaultOutboundAction }
            })
        $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Outbound -Action Allow -ErrorAction Stop |
                Where-Object { ([string] $_.Enabled) -eq 'True' })
        return [pscustomobject]@{ Profiles = $profiles; Rules = (Get-RiseFirewallRuleDetails -Rules $rules) }
    }
    $p['EdgeUrlPolicy'] = { Get-RiseEdgeUrlPolicy }
    # Een tekstbestand lezen (hoogstens 16 KB), voor het bestand van de rechtenpoging. Ontbreekt het, dan $null.
    $p['ReadText'] = {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
        $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $buffer = New-Object byte[] 16384
            $count = $stream.Read($buffer, 0, $buffer.Length)
            return [System.Text.Encoding]::ASCII.GetString($buffer, 0, $count)
        }
        finally {
            $stream.Dispose()
        }
    }
    $p['PrepareFile'] = {
        param($Spec)
        $directory = Split-Path -Parent $Spec.Target
        if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
        switch ($Spec.Kind) {
            'text' { [System.IO.File]::WriteAllText($Spec.Target, [string] $Spec.Content, [System.Text.Encoding]::ASCII) }
            'copy' { Copy-Item -LiteralPath $Spec.Source -Destination $Spec.Target -Force }
            default {
                $csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
                $source = $Spec.Target + '.cs'
                [System.IO.File]::WriteAllText($source, [string] $Spec.Content, [System.Text.Encoding]::ASCII)
                $targetType = 'exe'
                if ($Spec.Kind -eq 'compile-dll') { $targetType = 'library' }
                & $csc /nologo ('/target:' + $targetType) ('/out:' + $Spec.Target) $source | Out-Null
                $compileCode = $LASTEXITCODE
                Remove-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue
                if ($compileCode -ne 0) { throw 'compile-failed' }
            }
        }
    }
    $p['Events'] = {
        param($Since)
        $found = New-Object System.Collections.Generic.List[object]
        $definitions = Get-RiseBlockEventDefinitions
        foreach ($log in @($definitions | ForEach-Object { $_.Log } | Select-Object -Unique)) {
            $ids = [int[]] @($definitions | Where-Object { $_.Log -eq $log } | ForEach-Object { $_.Id })
            $events = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Id = $ids; StartTime = $Since } -ErrorAction SilentlyContinue)
            foreach ($event in $events) {
                $sid = ''
                if ($null -ne $event.UserId) { $sid = [string] $event.UserId.Value }
                [void] $found.Add([pscustomobject]@{ LogName = $log; Id = [int] $event.Id; TimeCreated = $event.TimeCreated; Message = [string] $event.Message; UserId = $sid })
            }
        }
        return , @($found.ToArray())
    }
    # Een verbinding telt als gezien als een nslookup van deze run haar bezit, of als er sinds het begin van de poging
    # een verbinding naar dit adres en deze poort is ontstaan (ook een die al is gesloten en nog als TimeWait blijft staan).
    $p['Connections'] = {
        param($Address, $Port, $Token, $Since)
        $processIds = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='nslookup.exe'" -ErrorAction SilentlyContinue |
                Where-Object { ([string] $_.CommandLine) -like ('*rise-acc-' + $Token + '*') } | ForEach-Object { [int] $_.ProcessId })
        $connections = @(Get-NetTCPConnection -RemoteAddress $Address -RemotePort ([int] $Port) -ErrorAction SilentlyContinue)
        foreach ($connection in $connections) {
            if ($processIds -contains [int] $connection.OwningProcess) { return $true }
            if ($null -ne $Since -and $null -ne $connection.CreationTime -and (([datetime] $connection.CreationTime).ToUniversalTime() -ge ([datetime] $Since).ToUniversalTime())) { return $true }
        }
        return $false
    }
    $p['Sleep'] = { param($Seconds) Start-Sleep -Milliseconds ([int] ($Seconds * 1000)) }
    $p['Now'] = { [datetime]::UtcNow }
    $p['IsElevated'] = {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return ($identity.IsSystem -or (New-Object System.Security.Principal.WindowsPrincipal($identity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator))
    }
    return $p
}

function Invoke-Attempt {
    param($Attempt, [string] $LaunchName, [string] $User, [string] $Password, [string] $Token, $P)
    # Een beleidspoging (Edge) draait geen programma: het beleid dat Edge leest, geeft het oordeel. Er gaat geen verkeer uit.
    if ($Attempt.Kind -eq 'policy') {
        $moment = & $P['Now']
        $verdict = 'unknown'
        try {
            $policy = & $P['EdgeUrlPolicy']
            $verdict = Get-RiseEdgeUrlVerdict -Blocklist $policy.Blocklist -Allowlist $policy.Allowlist -Url ([string] $Attempt.Target)
        }
        catch {
            Write-RiseLog -Message 'het beleid van Edge is niet te lezen' -Level WARN
        }
        return [pscustomobject]@{ Started = $true; LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $verdict; PreRun = $null; Start = $moment; End = $moment }
    }
    # Een stap die eerst als de student loopt: hij zet zelf het bestand neer dat hij daarna start. Komt het bestand er
    # niet, dan valt er niets te starten en beoordeelt de uitkomst alleen die schrijfpoging.
    $preRun = $null
    if ($null -ne $Attempt.Pre) {
        $preAttempt = [pscustomobject]@{ Id = ($Attempt.Id + '-pre'); Kind = 'write'; Program = $Attempt.Pre.Program; Arguments = $Attempt.Pre.Arguments; ExpectedExit = $null; Expect = 'allowed'; Target = $Attempt.Pre.Target; Pre = $null; Effect = $null; RefusalExit = @(); Absent = $false; Match = [System.IO.Path]::GetFileName($Attempt.Pre.Program) }
        $preRun = Invoke-Attempt -Attempt $preAttempt -LaunchName ($LaunchName + '-w') -User $User -Password $Password -Token $Token -P $P
        if (-not $preRun.FileCreated) {
            return [pscustomobject]@{ Started = $false; LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $null; PreRun = $preRun; Start = $preRun.Start; End = $preRun.End }
        }
    }
    [void] $script:Launches.Add($LaunchName)
    $start = & $P['Now']
    $launch = & $P['LaunchProcess'] $LaunchName $Attempt.Program $Attempt.Arguments $User $Password
    Register-LaunchNote -Attempt $Attempt -Launch $launch
    $address = $null
    $port = 0
    if ($Attempt.Kind -eq 'net' -and $Attempt.Target) {
        $parts = ([string] $Attempt.Target).Split(':')
        $address = $parts[0]
        $port = [int] $parts[1]
    }
    $seen = $false
    $started = $false
    $timedOut = $false
    $deadline = $start.AddSeconds($AttemptSeconds)
    $info = $null
    while ($true) {
        & $P['Sleep'] 0.25
        $info = & $P['ProcessInfo'] $LaunchName
        if ($address -and -not $seen) { $seen = [bool] (& $P['Connections'] $address $port $Token $start) }
        $ran = $false
        if ($null -ne $info.LastRunTime) {
            try { $ran = ([datetime] $info.LastRunTime).ToUniversalTime() -ge $start.ToUniversalTime().AddSeconds(-2) } catch { $ran = $false }
        }
        if ($info.State -eq 'Running') { $started = $true }
        elseif ($started -or $ran) { break }
        if ((& $P['Now']) -ge $deadline) { break }
    }
    if ($info.State -eq 'Running') {
        $timedOut = $true
        if ($address -and -not $seen) { $seen = [bool] (& $P['Connections'] $address $port $Token $start) }
        try { [void] (& $P['StopProcess'] $LaunchName) } catch { Write-RiseLog -Message ('proces niet gestopt: ' + $LaunchName) -Level WARN }
        $info = & $P['ProcessInfo'] $LaunchName
    }
    $created = $false
    if (($Attempt.Kind -eq 'write' -or $Attempt.Kind -eq 'control' -or $Attempt.Kind -eq 'privilege') -and $Attempt.Target) {
        $created = [bool] (& $P['Exists'] ([string] $Attempt.Target))
    }
    # De rechtenpoging: het bestand dat RiseShell.exe als de student schreef. Alleen een volledig bestand van deze student geeft
    # een lijst; anders blijft Privileges leeg en is de uitkomst error.
    $privileges = $null
    if ($Attempt.Kind -eq 'privilege' -and $created) {
        try {
            $text = & $P['ReadText'] ([string] $Attempt.Target)
            $report = ConvertFrom-RisePrivilegeReport -Text $text -UserSid ([string] (& $P['UserSid'] $User))
            if ($report.Valid) {
                $privileges = [string[]] $report.Names
                Write-RiseLog -Message ('rechten van de student: ' + ($privileges -join ' '))
            }
            else {
                Write-RiseLog -Message ('rechten van de student niet gelezen: ' + $report.Reason) -Level WARN
            }
        }
        catch {
            Write-RiseLog -Message ('rechten van de student niet gelezen: ' + $_.Exception.Message) -Level WARN
        }
    }
    elseif ($Attempt.Kind -eq 'privilege') {
        Write-RiseLog -Message ('rechten van de student niet gelezen: RiseShell.exe schreef geen bestand (resultaat van het proces ' + $info.LastResult + ')') -Level WARN
    }
    $effectSeen = $false
    if ($null -ne $Attempt.Effect) {
        try {
            if ($Attempt.Effect.Type -eq 'registry') { $effectSeen = [bool] (& $P['RegistryKeyExists'] $Attempt.Effect.Name) }
            elseif ($Attempt.Effect.Type -eq 'service') { $effectSeen = [bool] (& $P['ServiceExists'] $Attempt.Effect.Name) }
        }
        catch {
            Write-RiseLog -Message ('gevolg van ' + $Attempt.Id + ' niet te controleren') -Level WARN
        }
    }
    $end = & $P['Now']
    # Het proces is klaar: handvat, profiel en token gaan meteen dicht, zodat er geen aanmeldsessies achterblijven. Een fout hier telt bij het opruimen mee.
    try {
        $closed = [string] (& $P['CloseProcess'] $LaunchName)
        if ($closed) { Write-RiseLog -Message ('proces ' + $LaunchName + ' gesloten: ' + $closed) -Level WARN }
    }
    catch {
        $script:CloseFailed = $true
        Write-RiseLog -Message ('proces niet gesloten: ' + $LaunchName) -Level ERROR
    }
    return [pscustomobject]@{
        Started        = ($started -or $ran)
        LastResult     = $info.LastResult
        TimedOut       = $timedOut
        ConnectionSeen = $seen
        FileCreated    = $created
        EffectSeen     = $effectSeen
        PolicyVerdict  = $null
        PreRun         = $preRun
        Privileges     = $privileges
        LaunchStage    = [string] (Get-RiseAnyProperty $launch @('Stage'))
        LaunchNote     = [string] (Get-RiseAnyProperty $launch @('Note'))
        Start          = $start
        End            = $end
    }
}

function Invoke-Acceptance {
    $p = Get-AcceptanceProviders
    if ($null -ne $Providers) { foreach ($key in @($Providers.Keys)) { if ($null -ne $Providers[$key]) { $p[$key] = $Providers[$key] } } }
    $tokenProvider = Get-Provider 'Token' { New-RandomToken }
    $passwordProvider = Get-Provider 'Password' { New-RandomPassword }

    if (-not $Apply) {
        $token = '00000000'
        $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
        $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp '(profiel)\AppData\Local\Temp' -StudentDownloads '(profiel)\Downloads'
        Add-Line 'Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):'
        Add-Line '1. Controleert of de launcher bruikbaar is: het compileert de C# voor LogonUser, LoadUserProfile en CreateProcessAsUser (RiseLaunch.psm1). Lukt dat niet (bijvoorbeeld onder een gehandhaafde applicatiecontrole), dan stopt het script met launcher-unavailable voor er iets is gewijzigd.'
        Add-Line '2. Maakt een tijdelijke standaardgebruiker rise-acc-<token> met een willekeurig wachtwoord (nooit in een logboek of in de uitvoer).'
        Add-Line '3. Start een eerste proces (hostname.exe) als die gebruiker, zonder Taakplanner: LogonUser (BATCH, bij fout 1385 INTERACTIVE), LoadUserProfile en CreateProcessAsUser vanuit SYSTEM; daardoor ontstaat zijn profiel. Daarna zet SYSTEM de bestanden klaar (csc.exe van .NET Framework 4 compileert een klein programma en een DLL).'
        Add-Line ('4. Per poging een proces als die gebruiker, op dezelfde manier (hoogstens ' + $AttemptSeconds + ' seconden; daarna stopt het proces). Hieronder de pogingen (' + @($battery).Count + '): id, soort, verwachting, programma en argumenten.')
        foreach ($attempt in $battery) {
            $note = ''
            if ($attempt.Absent) { $note = ' [programma ontbreekt op deze machine: absent]' }
            if ($null -ne $attempt.Pre) { $note += ' [eerst zet de student het bestand neer: ' + $attempt.Pre.Program + ' ' + $attempt.Pre.Arguments + ']' }
            if ($attempt.Kind -eq 'policy') { $note += ' [alleen het beleid van Edge wordt gelezen: geen programma en geen netwerk]' }
            if ($attempt.Kind -eq 'privilege') { $note += ' [de student draait RiseShell.exe --privileges: de lijst met rechten van zijn token (zoals whoami /priv) gaat naar een bestand dat SYSTEM leest; er wordt niets afgesloten]' }
            if ($null -ne $attempt.Effect) { $note += ' [SYSTEM controleert of er een ' + $attempt.Effect.Type + ' ' + $attempt.Effect.Name + ' is gekomen en ruimt hem op]' }
            Add-Line ('   ' + $attempt.Id + ' | ' + $attempt.Kind + ' | verwacht ' + $attempt.Expect + ' | ' + $attempt.Program + ' ' + $attempt.Arguments + $note)
        }
        Add-Line '5. Leest de events: CodeIntegrity 3076/3077, AppLocker 8003/8004/8006/8007/8028/8029/8036/8040, Defender 1121/1122 en Security 5157 (alleen als het auditbeleid Filtering Platform Connection aan staat). Een uitkomst volgt alleen uit bewijs dat bij de poging hoort; zonder bewijs is het error.'
        Add-Line '6. Ruimt altijd op: processen, gebruiker, profiel, werkmap en wat een geslaagde aanval achterliet (bestanden in Windows\Tasks of Windows\Temp, een registersleutel, een service).'
        Add-Line '7. Schrijft een JSON-document van minder dan 3500 bytes (acceptance-result.schema.json), met een veld diagnose over de launcher. Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt; Test-RiseAcceptanceResult controleert ook de set pogingen en de uitkomst per poging.'
        return $null
    }

    Start-RiseLog -Name 'acceptance'
    # Eerst de launcher: zonder die is er niets te doen en is er nog niets gewijzigd (geen gebruiker, geen profiel, geen bestanden).
    $launcher = $null
    try {
        $launcher = & $p['LauncherCheck']
    }
    catch {
        $launcher = [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = ('check-failed: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 140)) }
    }
    $launcherDetail = [string] (Get-RiseAnyProperty $launcher @('Detail'))
    $script:Diag.Launcher = $launcherDetail
    if ($null -eq $launcher -or -not [bool] (Get-RiseAnyProperty $launcher @('Available'))) {
        Write-RiseLog -Message ('de launcher is niet bruikbaar: ' + $launcherDetail) -Level ERROR
        Stop-RiseLog
        return (ConvertTo-RiseAcceptanceResult -Attempts $null -Outcomes @{} -Setup 'launcher-unavailable' -Cleanup $true -Time (& $p['Now']) -Diagnose (Get-AcceptanceDiagnose))
    }
    Write-RiseLog -Message ('de launcher is bruikbaar: ' + $launcherDetail)
    $token = [string] (& $tokenProvider)
    $userName = 'rise-acc-' + $token
    $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
    $setup = 'ok'
    $battery = $null
    $outcomes = @{}
    $createdUser = $false
    $sid = $null
    $step = 'start'
    try {
        $step = 'precondition'
        if (-not [bool] (& $p['IsElevated'])) { throw 'not-elevated' }
        $logonSecret = [string] (& $passwordProvider)
        Add-RiseRedaction -Secret $logonSecret

        $step = 'create-user'
        & $p['CreateUser'] $userName $logonSecret
        $createdUser = $true
        $sid = [string] (& $p['UserSid'] $userName)
        Write-RiseLog -Message ('tijdelijke gebruiker ' + $userName + ' gemaakt')

        $step = 'profile'
        $preflight = [pscustomobject]@{ Id = 'preflight'; Kind = 'exec'; Program = (Join-Path (Join-Path $env:SystemRoot 'System32') 'hostname.exe'); Arguments = ''; ExpectedExit = 0; Expect = 'allowed'; Target = $null; Pre = $null; Effect = $null; RefusalExit = @(); Absent = $false; Match = 'hostname.exe' }
        $run = Invoke-Attempt -Attempt $preflight -LaunchName ('rise-acc-' + $token + '-pre') -User $userName -Password $logonSecret -Token $token -P $p
        $preflightResult = ConvertTo-RiseTaskResult -Code $run.LastResult
        $script:Diag.Preflight = 'exit=unknown'
        if ($null -ne $preflightResult) { $script:Diag.Preflight = 'exit=' + [string] $preflightResult }
        if ($run.LaunchStage) { $script:Diag.Preflight = 'stage=' + $run.LaunchStage }
        Write-RiseLog -Message ('eerste proces (hostname.exe) als de student: ' + $script:Diag.Preflight + '; ' + $run.LaunchNote)
        if ($null -ne $preflightResult -and $preflightResult -eq 0x80070569L) { throw 'batch-logon-denied' }
        if ($null -ne $preflightResult -and $preflightResult -eq 0x8007052EL) { throw 'logon-failed' }
        # Een andere mislukte aanmelding (een uitgeschakeld account, een time-out) of een proces dat niet startte: een eigen code, niet profile-missing.
        if ($run.LaunchStage -ceq 'logon') { throw 'logon-failed' }
        if ($run.LaunchStage) { throw 'launch-failed' }
        # hostname.exe eindigt altijd met 0. Een andere afsluitcode (bijvoorbeeld 0xC0000142: het proces kon zijn desktop niet gebruiken) of een proces dat bleef
        # draaien betekent dat de launcher op deze machine geen werkend proces geeft: dan zijn de pogingen hierna niet te beoordelen en stopt de test hier.
        if ($null -eq $preflightResult -or $preflightResult -ne 0) { throw 'launch-failed' }
        $profilePath = & $p['UserProfile'] $sid
        if (-not $profilePath) { throw 'profile-missing' }
        $studentTemp = Join-Path $profilePath 'AppData\Local\Temp'
        $studentDownloads = Join-Path $profilePath 'Downloads'

        $step = 'prepare'
        $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp $studentTemp -StudentDownloads $studentDownloads -Exists $p['Exists']
        $files = Get-RiseAcceptanceFiles -Token $token -Work $work -StudentTemp $studentTemp -StudentDownloads $studentDownloads
        if (-not [bool] (& $p['DirectoryExists'] $work)) { New-Item -ItemType Directory -Path $work -Force | Out-Null }
        foreach ($spec in $files) {
            try {
                & $p['PrepareFile'] $spec
            }
            catch {
                Write-RiseLog -Message ('bestand niet klaargezet: ' + $spec.Kind + ': ' + $_.Exception.Message) -Level ERROR
                throw 'prepare-failed'
            }
        }

        $step = 'attempts'
        $since = (& $p['Now']).AddSeconds(-2)
        $runs = @{}
        $index = 0
        foreach ($attempt in $battery) {
            if ($attempt.Absent) { continue }
            $index++
            $runs[$attempt.Id] = Invoke-Attempt -Attempt $attempt -LaunchName ('rise-acc-' + $token + '-' + $index) -User $userName -Password $logonSecret -Token $token -P $p
        }

        $step = 'evidence'
        & $p['Sleep'] 3
        $events = & $p['Events'] $since
        $firewallState = $null
        try { $firewallState = & $p['FirewallState'] } catch { Write-RiseLog -Message 'de firewall is niet te lezen' -Level WARN }
        $executed = @($battery | Where-Object { -not $_.Absent })
        foreach ($attempt in $battery) {
            if ($attempt.Absent) { $outcomes[$attempt.Id] = 'absent' }
        }
        for ($i = 0; $i -lt $executed.Count; $i++) {
            $attempt = $executed[$i]
            $run = $runs[$attempt.Id]
            $until = $null
            if ($i + 1 -lt $executed.Count) { $until = $runs[$executed[$i + 1].Id].Start }
            $evidence = Find-RiseBlockEvidence -Events $events -Attempt $attempt -Start $run.Start -End $run.End -Until $until -UserSid $sid -Token $token
            $firewallVerdict = $null
            if ($attempt.Kind -eq 'net' -and $null -ne $firewallState) {
                $target = ([string] $attempt.Target).Split(':')
                $firewallVerdict = (Get-RiseFirewallVerdict -Profiles $firewallState.Profiles -Rules $firewallState.Rules -Program $attempt.Program -Address $target[0] -Port ([int] $target[1]) -UserSid $sid).Verdict
            }
            # Schrijfpogingen tellen alleen als blokkade als de controle ctl-write bewees dat bron en middel werken.
            $writeControlOk = ($outcomes.ContainsKey('ctl-write') -and $outcomes['ctl-write'] -ceq 'allowed')
            $outcomes[$attempt.Id] = Resolve-RiseAttemptOutcome -Attempt $attempt -Run $run -Evidence $evidence -WriteControlOk $writeControlOk -FirewallVerdict $firewallVerdict
            $preText = ''
            $preRun = Get-RiseAnyProperty $run @('PreRun')
            if ($null -ne $preRun) { $preText = ', schrijfstap: resultaat van het proces ' + [string] (Get-RiseAnyProperty $preRun @('LastResult')) + ', bestand ' + [string] (Get-RiseAnyProperty $preRun @('FileCreated')) + ', stap ' + [string] (Get-RiseAnyProperty $preRun @('LaunchStage')) }
            # Of het proces startte: een afsluitcode die op een HRESULT lijkt (0x8007...) kan van het programma zelf komen en is dan geen mislukte start.
            $startText = 'gelukt'
            $failedStage = [string] (Get-RiseAnyProperty $run @('LaunchStage'))
            if ($failedStage) { $startText = 'mislukt in stap ' + $failedStage }
            Write-RiseLog -Message ($attempt.Id + ': ' + $outcomes[$attempt.Id] + ' (resultaat van het proces ' + $run.LastResult + ', start ' + $startText + ', events ' + (@($evidence.Ids) -join ',') + ', firewall ' + $firewallVerdict + ', gevolg ' + $run.EffectSeen + $preText + ')')
        }
    }
    catch {
        $message = ('' + $_.Exception.Message)
        $setup = 'unexpected-error'
        if (Test-RiseMatch $message '\A[a-z0-9-]{1,48}\z') { $setup = $message }
        Write-RiseLog -Message ('stap ' + $step + ' mislukt: ' + $message) -Level ERROR
    }

    # Opruimen: altijd, en elke stap op zichzelf, zodat een fout de rest niet overslaat.
    $cleanup = $true
    foreach ($launchName in $script:Launches) {
        try { [void] (& $p['StopProcess'] $launchName) } catch { Write-Verbose 'proces al gestopt' }
        try { [void] (& $p['CloseProcess'] $launchName) } catch { $cleanup = $false; Write-RiseLog -Message ('proces niet gesloten: ' + $launchName) -Level ERROR }
    }
    if ($script:CloseFailed) { $cleanup = $false }
    if ($createdUser) {
        try { & $p['KillProcesses'] $userName } catch { Write-Verbose 'processen niet gestopt' }
        if ($sid) {
            # Een profiel dat net is ontladen, kan nog even in gebruik zijn: hoogstens drie pogingen.
            $profileRemoved = $false
            for ($round = 1; $round -le 3 -and -not $profileRemoved; $round++) {
                try {
                    & $p['RemoveProfile'] $sid
                    $profileRemoved = $true
                }
                catch {
                    if ($round -lt 3) { & $p['Sleep'] 2 } else { $cleanup = $false; Write-RiseLog -Message 'profiel niet verwijderd' -Level ERROR }
                }
            }
        }
        try { & $p['RemoveUser'] $userName } catch { $cleanup = $false; Write-RiseLog -Message 'gebruiker niet verwijderd' -Level ERROR }
        try { if ([bool] (& $p['UserExists'] $userName)) { $cleanup = $false } } catch { $cleanup = $false }
    }
    $programFiles = $env:ProgramW6432
    if (-not $programFiles) { $programFiles = 'C:\Program Files' }
    foreach ($leftover in $work, (Join-Path (Get-RiseRoot) ('acc-' + $token)), (Join-Path $programFiles ('acc-' + $token))) {
        try {
            if ([bool] (& $p['DirectoryExists'] $leftover)) { & $p['RemoveDirectory'] $leftover }
            if ([bool] (& $p['DirectoryExists'] $leftover)) { $cleanup = $false }
        }
        catch {
            $cleanup = $false
            Write-RiseLog -Message ('map niet verwijderd: ' + $leftover) -Level ERROR
        }
    }
    # Wat de student neerzette of maakte buiten zijn profiel: bestanden in Windows\Tasks of Windows\Temp, een registersleutel,
    # een service. SYSTEM ruimt het op, ook als de aanval mislukte (een gedeeltelijk resultaat blijft dan niet staan).
    foreach ($attempt in @($battery)) {
        if ($null -eq $attempt) { continue }
        if ($attempt.Kind -eq 'privilege' -and $attempt.Target) {
            $path = [string] $attempt.Target
            try {
                if ([bool] (& $p['Exists'] $path)) { & $p['RemoveFile'] $path }
                if ([bool] (& $p['Exists'] $path)) { $cleanup = $false }
            }
            catch {
                $cleanup = $false
                Write-RiseLog -Message ('bestand niet verwijderd: ' + $path) -Level ERROR
            }
        }
        if ($null -ne $attempt.Pre) {
            $path = [string] $attempt.Pre.Target
            try {
                if ([bool] (& $p['Exists'] $path)) { & $p['RemoveFile'] $path }
                if ([bool] (& $p['Exists'] $path)) { $cleanup = $false }
            }
            catch {
                $cleanup = $false
                Write-RiseLog -Message ('bestand niet verwijderd: ' + $path) -Level ERROR
            }
        }
        if ($null -ne $attempt.Effect) {
            $name = [string] $attempt.Effect.Name
            $kind = [string] $attempt.Effect.Type
            try {
                if ($kind -eq 'registry') {
                    if ([bool] (& $p['RegistryKeyExists'] $name)) { & $p['RemoveRegistryKey'] $name }
                    if ([bool] (& $p['RegistryKeyExists'] $name)) { $cleanup = $false }
                }
                elseif ($kind -eq 'service') {
                    if ([bool] (& $p['ServiceExists'] $name)) { & $p['RemoveService'] $name }
                    if ([bool] (& $p['ServiceExists'] $name)) { $cleanup = $false }
                }
            }
            catch {
                $cleanup = $false
                Write-RiseLog -Message ('gevolg van ' + $attempt.Id + ' niet opgeruimd') -Level ERROR
            }
        }
    }
    Write-RiseLog -Message ('opruimen: ' + $cleanup)
    Stop-RiseLog
    return (ConvertTo-RiseAcceptanceResult -Attempts $battery -Outcomes $outcomes -Setup $setup -Cleanup $cleanup -Time (& $p['Now']) -Diagnose (Get-AcceptanceDiagnose))
}

$json = Invoke-Acceptance
if ($null -ne $json) {
    Write-Output $json
}
else {
    foreach ($line in $script:Lines) { Write-Output $line }
}
exit 0
