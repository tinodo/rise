# acceptance.ps1 - de aanvalstest (op de VM: C:\RISE\bin\acceptance.ps1). Draait op een TEST-VM, via
# Run Command als SYSTEM. Het script maakt een tijdelijke standaardgebruiker met een willekeurig wachtwoord,
# probeert als die gebruiker te doen wat een student niet mag, en meldt per poging blocked of allowed. Het
# ruimt de gebruiker, zijn profiel, de processen en de werkmap ALTIJD op, ook na een fout.
# De pogingen starten als die gebruiker ZONDER de Taakplanner: LogonUser, LoadUserProfile en CreateProcessAsUser vanuit SYSTEM (RiseLaunch.psm1;
# de strategie StartProcess van Prepare-Capture.ps1). Een taak onder een nieuw lokaal account startte op een kale Azure-VM met Windows 11 nooit een proces.
# De service Secondary Logon blijft uit (geen runas en geen runAsUser). De uitkomst komt uit de afsluitcode van het proces EN uit de logboeken van Windows
# (App Control 3076/3077, AppLocker 8002/8003/8004/8005/8006/8007/8028/8029, Defender 1121/1122, Security 5157).
# De launcher heeft Add-Type nodig (volle taalmodus, DLL toegestaan) of, als Add-Type niet kan, de hulp-exe C:\RISE\bin\RiseLaunchHelper.exe (op hash op de toegestane lijst; zie RiseLaunch.psm1 en
# Build-LaunchHelper.ps1). -Launcher kiest de route: auto (de standaard: Add-Type, anders de exe), native (alleen Add-Type) of helper (alleen de exe, om hem ook in een auditronde te meten);
# de regel launcher in het logboek noemt de gekozen route. Kan geen van beide, dan stopt het script voor er iets is
# gewijzigd met de voorbereidingscode launcher-unavailable. Een mislukte start geeft ook een eigen code (batch-logon-denied, logon-failed,
# launch-failed, profile-missing) en in het resultaat een korte diagnose (veld diagnose: de aanmeldtypen, het profiel, de Win32-foutcode; nooit het wachtwoord).
# Naast de aanvallen draaien positieve controles (ctl-shell, ctl-apps, ctl-edge: programma's die de student JUIST moet kunnen starten) en informatieve controles
# (notepad, calc, mspaint, osk, magnify en narrator, twee schrijfproeven in Windows\Tasks en Windows\Temp en inf-edge-run, Edge headless als de student met een logregel over de bestanden onder \Microsoft\Edge\ met een 3076 of 3077: alleen waarnemen, geen oordeel, niet in het resultaat; zegt het profiel iets over
# toegankelijkheid, dan hebben osk, magnify en narrator als acc-osk, acc-magnify en acc-narrator wel een oordeel). Per poging legt het logboek (C:\RISE\logs\acceptance.log, hoogstens ongeveer 12 KB; elke regel van een
# poging begint met de tijd waarop de poging begon en [ATT]) vast welke lagen de poging horen te blokkeren, wat Test-AppLockerPolicy statisch zegt voor de student (Allowed of Denied), welke AppLocker-events er kwamen
# (ook 8002 met de regel die het toestond; de gebruiker is TargetUser in de UserData) en hoe het token van de student eruitziet (sessie, integriteit, verhoogd, groepen), zodat in een run te lezen is of de beoordeling van
# AppLocker live ontbreekt of de regels niet passen. Het logboek noemt ook de modus van App Control (toegestane lijst en verbodsbasis, uit Get-RiseAppControlState) en de rechten van Authenticated Users en Users op Windows\Tasks
# en Windows\Temp. De modus bepaalt de verwachting van een aanval die alleen App Control blokkeert (rundll32; msbuild, bash en wsl horen sinds 25 december 2026 ook bij AppLocker): in een auditronde is allowed met een 3076 bewust toegestaan (veld byDesign, regel by=audit-3076),
# in een gehandhaafde ronde moet het blocked zijn. win-tasks en win-temp: SYSTEM zet het bestand neer en geeft de student leesrecht en uitvoerrecht, de student start het.
# Een uitkomst volgt alleen uit bewijs dat bij de poging hoort: allowed met bewijs dat het programma deed wat gevraagd
# werd (bij een controle precies dat), blocked met een event, een foutcode of een firewallbeleid dat erbij hoort, en
# error bij twijfel (zie Resolve-RiseAttemptOutcome in RiseVm.psm1).
# Een rechtenpoging (no-shutdown-right, het recht om af te sluiten) is een whoami /priv als de student, met de lijst in een
# bestand: het proces draait RiseShell.exe --privileges <bestand>, dat de rechten van het token van de student schrijft, en
# SYSTEM leest het bestand daarna. whoami /priv zelf kan niet: de uitvoer van het proces wordt niet vastgelegd en cmd en PowerShell
# zijn voor de student geblokkeerd.
# Er wordt niets afgesloten en er draait geen shutdown-opdracht voor deze poging.
# OneDrive en SharePoint (de eigenaar: een student mag er niets mee delen): onedrive-setup en onedrive-exe starten OneDriveSetup.exe (/uninstall) en OneDrive.exe (/shutdown) als de student, absent met ab=missing als het programma er niet
# staat (beide staan op de verbodsbasis: block-list.json, source rise); net-onedrive en net-sharepoint laten nslookup een TCP-verbinding naar poort 443 van onedrive.live.com en van microsoft.sharepoint.com proberen (SYSTEM lost de naam op en geeft het adres door; obs= zegt of dat lukte); profile-onedrive
# laat SYSTEM, terwijl hostname.exe het profiel van de student geladen houdt, alleen lezen of dat profiel een artefact van de OneDrive-client heeft (een programma, een map met een versienummer, instellingen, een map van OneDrive in de root met inhoud) of een Run-waarde met OneDrive,
# en of DisableFileSyncNGSC op 1 staat; een map AppData\Local\Microsoft\OneDrive met alleen logboeken telt niet mee en staat in obs=. Het logboek heeft er twee regels over: wat het nieuwe profiel voor de eerste poging al had (dat komt dan uit het Default-profiel) en wat het
# geladen profiel bij profile-onedrive heeft (een map die er pas dan is, maakte een poging). Het zijn aanvallen met een verwachting (blocked).
# Zonder -Apply is dit een plan: het script toont de pogingen en wijzigt niets.
# Met -Apply schrijft het precies een JSON-document naar de uitvoer (schema: acceptance-result.schema.json,
# kleiner dan 3500 bytes). Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt:
# Test-RiseAcceptanceResult (RiseVm.psm1) geeft dan $false.
# Met -Apply -Canary [-MaxMinutes 6] [-IntervalSeconds 25] draait een kanarie in plaats van de aanvalstest: elke IntervalSeconds seconden start het script cmd.exe /c exit 42 als de tijdelijke student (AppLocker weigert dat
# statisch) tot de eerste blokkade (foutcode 1260) of tot MaxMinutes minuten voorbij zijn, en meldt na hoeveel seconden sinds de opstart van Windows en sinds de stap apply-profile (first-boot.json) AppLocker begon te handhaven.
# De kanarie leest geen beleid en geen logboeken en wijzigt niets buiten de tijdelijke gebruiker. Resultaat: een JSON-regel (canary-result.schema.json, Test-RiseCanaryResult); logboek C:\RISE\logs\canary.log.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [int] $AttemptSeconds = 20,
    [ValidateSet('auto', 'native', 'helper')][string] $Launcher = 'auto',
    [switch] $Canary,
    [ValidateRange(1, 30)][int] $MaxMinutes = 6,
    [ValidateRange(5, 120)][int] $IntervalSeconds = 25,
    [switch] $RecordState,
    [switch] $Ladder,
    [ValidateSet('boot', 'first-start')][string] $Phase = 'boot',
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Onder een gehandhaafde applicatiecontrole draait een script dat niet is toegestaan in Constrained Language Mode, en dan laden de modules niet eens (type-omzettingen en New-Object zijn beperkt)
# en kan de launcher geen Add-Type gebruiken. Met -Apply meldt het script dat met een eigen code, met alleen wat in die modus mag (tekst samenvoegen), voor er iets is geladen of gewijzigd.
# Het document volgt acceptance-result.schema.json (met -Canary: canary-result.schema.json); de gewone weg (ConvertTo-RiseAcceptanceResult) kan hier niet. Gemeten op een kale runner met de sessie in Constrained Language Mode:
# zonder deze regels stopt het script op de eerste New-Object en geeft geen enkel document. Met -RecordState schrijft het ook state\enforcement.json met uitkomst error (de probe meldt dan applocker-proof-error in
# plaats van eeuwig te wachten); dat kan hier met alleen cmdlets en tekst.
if ($Apply -and ([string] $ExecutionContext.SessionState.LanguageMode) -ne 'FullLanguage') {
    $languageMode = [string] $ExecutionContext.SessionState.LanguageMode
    $moment = '1970-01-01T00:00:00Z'
    try { $moment = [datetime]::UtcNow.ToString('yyyy-MM-dd''T''HH:mm:ss''Z''', [cultureinfo]::InvariantCulture) } catch { Write-Verbose 'de tijd is niet te lezen' }
    if ($Canary) {
        Write-Output ('{"schema":1,"canary":true,"setup":"launcher-unavailable","outcome":"error","attempts":0,"errors":0,"blocked":null,"firstAttempt":null,"lastAttempt":null,"bootTime":null,"applyTime":null,"interval":' + $IntervalSeconds + ',"maxMinutes":' + $MaxMinutes + ',"timeline":"","cleanup":true,"time":"' + $moment + '","diagnose":"launcher language-mode=' + $languageMode + '; the modules and the launcher need FullLanguage"}')
        if ($RecordState) {
            try {
                # Op de bouw-VM (markering) schrijft het script niets: Prepare-Capture.ps1 eist dat state daar leeg is (controle rise-state-leeg), ook na de herstart voor het vastleggen.
                if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $Root 'state') 'build-vm.marker'))) {
                    $bootText = ([datetime] (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime).ToUniversalTime().ToString('yyyy-MM-dd''T''HH:mm:ss''Z''', [cultureinfo]::InvariantCulture)
                    $stateText = '{"schemaVersion":1,"phase":"' + $Phase + '","state":"error","bootTime":"' + $bootText + '","startedTime":"' + $moment + '","time":"' + $moment + '","attempts":0,"blockedAfterSeconds":null,"repairedBy":null,"ladder":[],"diagnose":"language-mode=' + $languageMode + '; the script needs FullLanguage"}'
                    Set-Content -LiteralPath (Join-Path (Join-Path $Root 'state') 'enforcement.json') -Value $stateText -Encoding ASCII -ErrorAction Stop
                }
            }
            catch { Write-Verbose 'de staat is niet te schrijven' }
        }
    }
    else {
        Write-Output ('{"schema":1,"pass":false,"setup":"launcher-unavailable","cleanup":true,"time":"' + $moment + '","results":{},"unexpected":[],"diagnose":"launcher language-mode=' + $languageMode + '; the modules and the launcher need FullLanguage"}')
    }
    exit 0
}

# Run Command start dit script met de call-operator (README, 'Een script van de VM starten'), niet met -File. Onder -File is in een script met [CmdletBinding()] $PSScriptRoot onder Windows PowerShell 5.1 nog leeg
# in de standaardwaarden van param() (PowerShell/PowerShell #4688). Daarom staat de standaardwaarde van -LibPath hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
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
# Wat de launcher en de controles lieten zien, voor het veld diagnose van het resultaat: de uitkomst van de controle, het aanmeldtype, de afsluitcode van het eerste proces (de voorbereiding),
# het aantal starten en mislukte starten, de aantekening van de eerste start en die van de eerste mislukte start, het token van de student (sessie, integriteit, verhoogd, groepen), de telling
# van het statische oordeel van AppLocker, de tellingen van de events en wat de informatieve controles lieten zien. Nooit het wachtwoord.
$script:Diag = @{ Launcher = ''; LogonType = ''; Preflight = ''; Launches = 0; Failed = 0; First = ''; Failure = ''; Token = ''; Wdac = ''; Static = ''; Events = ''; Info = '' }

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text $Text -MaxLength 400))
}

function Get-Provider {
    param([string] $Name, [scriptblock] $Default)
    if ($null -ne $Providers -and $Providers.ContainsKey($Name) -and $null -ne $Providers[$Name]) { return $Providers[$Name] }
    return $Default
}

# Houdt bij wat de launcher bij een start liet zien (voor het veld diagnose): het aanmeldtype, het token van de student (van de eerste start), het aantal starten en mislukte starten,
# de aantekening van de eerste start en die van de eerste mislukte start met de poging erbij. Launch is de samenvatting van de provider LaunchProcess (leeg als de provider niets gaf).
function Register-LaunchNote {
    param($Attempt, $Launch)
    $script:Diag.Launches++
    if ($null -eq $Launch) { return }
    $note = [string] (Get-RiseAnyProperty $Launch @('Note'))
    $type = [string] (Get-RiseAnyProperty $Launch @('LogonType'))
    if ($type) { $script:Diag.LogonType = $type }
    $tokenInfo = [string] (Get-RiseAnyProperty $Launch @('TokenInfo'))
    if ($tokenInfo -and -not $script:Diag.Token) { $script:Diag.Token = $tokenInfo }
    if (-not $script:Diag.First -and $note) { $script:Diag.First = $note }
    # Een informatieve controle die niet start (bijvoorbeeld 740: verhoging nodig) is waarneming en geen probleem van de launcher: ze staat in de waarneming en niet bij de mislukte starten.
    if ((Get-RiseAnyProperty $Attempt @('Kind')) -ceq 'info') { return }
    if ([string] (Get-RiseAnyProperty $Launch @('Stage'))) {
        $script:Diag.Failed++
        if (-not $script:Diag.Failure) { $script:Diag.Failure = ([string] $Attempt.Id) + ': ' + $note }
    }
}

# De diagnose voor het resultaat: korte feiten, hoogstens 300 tekens ASCII, zonder wachtwoord. De eerste delen (de launcher en de mislukte start) komen er altijd in, de rest alleen
# als er plaats is, in volgorde van belang (Format-RiseAcceptanceDiagnose).
function Get-AcceptanceDiagnose {
    $parts = New-Object System.Collections.Generic.List[object]
    $add = { param([string] $Text, [bool] $Must) [void] $parts.Add([pscustomobject]@{ Text = $Text; Must = $Must }) }
    if ($script:Diag.Launcher) { & $add ('launcher ' + $script:Diag.Launcher) $true }
    if ($script:Diag.LogonType) { & $add ('type=' + $script:Diag.LogonType) $true }
    if ($script:Diag.Preflight) { & $add ('preflight ' + $script:Diag.Preflight) $true }
    if ($script:Diag.Launches -gt 0) { & $add ('starts=' + $script:Diag.Launches + ' failed=' + $script:Diag.Failed) $true }
    if ($script:Diag.Failure) { & $add ('fail ' + $script:Diag.Failure) $true }
    if ($script:Diag.Token) { & $add ('tok ' + $script:Diag.Token) $false }
    if ($script:Diag.Wdac) { & $add ('wdac ' + $script:Diag.Wdac) $false }
    if ($script:Diag.Static) { & $add ('al ' + $script:Diag.Static) $false }
    if ($script:Diag.Events) { & $add ('ev ' + $script:Diag.Events) $false }
    if ($script:Diag.Info) { & $add ('info ' + $script:Diag.Info) $false }
    if ($script:Diag.First) { & $add ('first ' + $script:Diag.First) $false }
    return (Format-RiseAcceptanceDiagnose -Parts $parts.ToArray() -MaxLength 300)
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
    # Het adres (IPv4) dat een naam voor SYSTEM oplost, voor net-onedrive en net-sharepoint; $null als de naam in twee pogingen van elk 8 seconden niet oplost (een eerste vraag aan een koude cache kan verloren gaan). De student lost dezelfde
    # naam op via dezelfde DNS-dienst; nslookup krijgt het adres, zodat de verbinding precies naar het adres gaat waarvoor de firewall wordt beoordeeld.
    $p['ResolveHost'] = {
        param($Name)
        foreach ($try in 1..2) {
            try {
                $pending = [System.Net.Dns]::BeginGetHostAddresses([string] $Name, $null, $null)
                if ($pending.AsyncWaitHandle.WaitOne(8000, $false)) {
                    $found = @([System.Net.Dns]::EndGetHostAddresses($pending) | Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork })
                    if ($found.Count -gt 0) { return [string] $found[0].IPAddressToString }
                }
            }
            catch { Write-Verbose 'naam niet opgelost' }
        }
        return $null
    }
    # profile-onedrive: wat het geladen profiel van de student en het beleid van de computer over OneDrive bevatten (alleen lezen; zie Get-RiseOneDriveProfileFinding in RiseVm.psm1).
    $p['OneDriveProfile'] = {
        param($Sid)
        $path = ''
        $found = Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction SilentlyContinue
        if ($null -ne $found) { $path = [string] $found.LocalPath }
        return (Get-RiseOneDriveProfileFinding -Sid $Sid -ProfilePath $path)
    }
    # De mappen van OneDrive in een profiel dat niet geladen is, voor de regel die voor de eerste poging in het logboek komt (alleen lezen; zie Get-RiseOneDriveFolderSurvey in RiseVm.psm1).
    $p['OneDriveSurvey'] = { param($ProfilePath) Get-RiseOneDriveFolderSurvey -ProfilePath $ProfilePath }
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
        return (Test-RiseLauncherAvailable -Mode $Launcher)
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
                # Van een AppLocker-event: RuleName (de regel), TargetUser (de gebruiker van het proces; de UserId in de kop kan bij een blokkade SYSTEM zijn) en de namen van de velden in de UserData
                # (zie Get-RiseEventUserData). Die veldnamen zijn NIET GEMETEN op een VM met AppLocker: ontbreken ze, dan zijn de waarden leeg en telt de UserId uit de kop (behalve SYSTEM).
                # Van een Code Integrity-event 3076 (audit) of 3077 (geblokkeerd): FileName, het pad uit het veld 'File Name' (voor de lijst van Edge-bestanden bij inf-edge-run, zie Get-RiseEdgeCiFiles).
                $ruleName = ''
                $targetUser = ''
                $fields = ''
                $fileName = ''
                $isCodeIntegrity = ($log -like '*CodeIntegrity*' -and ([int] $event.Id -eq 3076 -or [int] $event.Id -eq 3077))
                if ($log -like '*AppLocker*') {
                    try {
                        $data = Get-RiseEventUserData -Xml ([string] $event.ToXml())
                        $ruleName = [string] $data.RuleName
                        $targetUser = [string] $data.TargetUser
                        $fields = [string] $data.Fields
                    }
                    catch {
                        $ruleName = ''
                    }
                }
                elseif ($isCodeIntegrity) {
                    try { $fileName = [string] (Get-RiseCiEventFile -Xml ([string] $event.ToXml())) } catch { $fileName = '' }
                }
                [void] $found.Add([pscustomobject]@{ LogName = $log; Id = [int] $event.Id; TimeCreated = $event.TimeCreated; Message = [string] $event.Message; UserId = $sid; RuleName = $ruleName; TargetUser = $targetUser; Fields = $fields; FileName = $fileName })
            }
        }
        return , @($found.ToArray())
    }
    # Het effectieve AppLocker-beleid (Get-AppLockerPolicy -Effective -Xml) voor de statische controle; Xml is leeg als het niet te lezen is (Error zegt waarom).
    $p['AppLockerPolicy'] = {
        try {
            $xml = Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop
            return [pscustomobject]@{ Xml = [string] $xml; Error = '' }
        }
        catch {
            return [pscustomobject]@{ Xml = ''; Error = (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100) }
        }
    }
    # De statische controle zelf: Test-AppLockerPolicy -XmlPolicy <beleid> -Path <bestand> -User <SID van de student>, per bestand (zie Get-RiseAppLockerDecisions in RiseVm.psm1).
    $p['AppLockerEval'] = {
        param($Xml, $Paths, $UserSid, $Work)
        Get-RiseAppLockerDecisions -Xml $Xml -Paths $Paths -UserSid $UserSid -Work $Work
    }
    # De applicaties van het profiel (de leden van de controle ctl-apps en de vraag of Edge in het profiel staat): Id, Path (het volledige pad), Platform. Zonder profiel geen applicaties.
    $p['ProfileApps'] = {
        $profileData = Read-RiseJsonSafe -Path (Get-RisePath -Name ProfileFile)
        $ceilingData = Read-RiseJsonSafe -Path (Get-RisePath -Name CeilingFile)
        if ($null -eq $profileData -or $null -eq $ceilingData) { return , @() }
        $resolved = Resolve-RiseProfileApps -Profile $profileData -Ceiling $ceilingData
        return , @(@($resolved.Apps) | ForEach-Object { [pscustomobject]@{ Id = [string] $_.id; Path = [string] $_.fullPath; Platform = [bool] $_.platform } })
    }
    # De toegankelijkheidshulpmiddelen waarover het profiel iets zegt (accessibility: osk, magnifier, narrator, true of false), voor de pogingen acc-osk, acc-magnify en acc-narrator: $null zolang het profiel er niets over
    # zegt (nu kent het profielschema het veld nog niet). Dan zijn die pogingen informatief.
    $p['ProfileAccessibility'] = {
        $profileData = Read-RiseJsonSafe -Path (Get-RisePath -Name ProfileFile)
        if ($null -eq $profileData) { return $null }
        return (Get-RiseAnyProperty $profileData @('accessibility'))
    }
    # De modus van de twee basisbeleiden van App Control (audit, enforced, unknown of missing), uit Get-RiseAppControlState (CiTool), voor de verwachting per modus (zie Test-RiseByDesign). Is de module of CiTool er niet,
    # dan geeft de provider een fout en geldt de strenge verwachting. De module wordt hier geladen zonder -Global, zodat zijn opdrachten (ook Get-RiseBootTime) de rest van het script niet vervangen.
    $p['AppControlModes'] = {
        if ($null -eq (Get-Command -Name 'Get-RiseAppControlState' -ErrorAction SilentlyContinue)) {
            Import-Module -Name (Join-Path $LibPath 'RiseAppControl.psm1') -Force -DisableNameChecking -ErrorAction Stop
        }
        $status = Get-RiseAppControlStatus -Policies (ConvertTo-RiseFlatList (Get-RiseAppControlState))
        return [pscustomobject]@{ Allow = [string] $status.Allow.Mode; Deny = [string] $status.Deny.Mode }
    }
    # Het moment waarop Windows startte en het moment van de stap apply-profile van de eerste start (beide UTC), voor de kanarie. Onleesbaar of onbekend: $null.
    $p['BootTime'] = { Get-RiseBootTime }
    $p['ApplyTime'] = { Get-RiseStepTime -State (Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)) -Name 'apply-profile' }
    # De staat van een service (alleen lezen), voor de tijdlijn van de kanarie (AppIDSvc).
    $p['ServiceStatus'] = { param($Name) [string] (Get-Service -Name $Name -ErrorAction Stop).Status }
    # Voor de kanarie van het opstarten (-RecordState): de markering van de bouw-VM, de uitkomst van de eerste start, het opruimen van wat een eerdere kanarie achterliet (een account rise-boot-<token> met zijn
    # profiel en processen), de staat wegschrijven (state\enforcement.json) en een herstelstap van AppLocker (Invoke-RiseAppLockerRepairStep: converter-task, service-restart of gpupdate).
    $p['BuildMarker'] = { Test-RiseBuildMarker }
    $p['FirstBootResult'] = { [string] (Get-RisePropertyValue (Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)) 'result') }
    $p['LeftoverCleanup'] = {
        $removed = 0
        foreach ($leftover in @(Get-LocalUser -ErrorAction Stop | Where-Object { ([string] $_.Name) -cmatch '\Arise-boot-[0-9a-f]{8}\z' })) {
            foreach ($process in @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { $_.UserName -like ('*\' + $leftover.Name) })) {
                try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { Write-Verbose 'proces niet gestopt' }
            }
            try { Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $leftover.SID.Value + "'") -ErrorAction SilentlyContinue | Remove-CimInstance -ErrorAction Stop } catch { Write-Verbose 'profiel niet verwijderd' }
            Remove-LocalUser -Name $leftover.Name -ErrorAction Stop
            $removed++
        }
        return $removed
    }
    $p['StateWriter'] = { param($Record) Write-RiseEnforcementState -Record $Record }
    $p['Repair'] = { param($Step) Invoke-RiseAppLockerRepairStep -Step $Step -Apply }
    # Hoe lang AppIDSvc draait (seconden, of $null): bepaalt hoe lang de kanarie na gpupdate wacht (tot de eerste omzetting van de service).
    $p['ServiceAge'] = { Get-RiseAppLockerServiceAge }
    # Staan de omgezette bestanden van AppLocker er nog en zijn ze van na het zetten van het beleid (Test-RiseAppLockerArtifactsFresh: state fresh, stale, missing of unknown)? Alleen lezen. Voor de kanarie met -Ladder: zijn ze er niet of te oud,
    # dan handhaaft AppLocker na deze opstart niet voor er een omzetting is geweest en gaat de kanarie meteen de ladder in.
    $p['AppLockerArtifacts'] = { Test-RiseAppLockerArtifactsFresh }
    # De rechten op een map, de uitvoer van icacls (alleen lezen), voor het logboek (zie Format-RiseAclLines).
    $p['AclText'] = {
        param($Path)
        $tool = Get-RiseNativePath -Relative 'icacls.exe'
        $previous = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $output = @(& $tool $Path 2>&1 | ForEach-Object { $_.ToString() })
        }
        finally {
            $ErrorActionPreference = $previous
        }
        return , $output
    }
    # SYSTEM zet een bestand neer dat de student daarna start (win-tasks, win-temp): kopie van Source naar Target en daarna leesrecht en uitvoerrecht voor de SID van de student, zoals de maker van een bestand er
    # zelf recht op heeft (CREATOR OWNER). Een fout is een uitzondering: de poging is dan error.
    $p['PlantFile'] = {
        param($Source, $Target, $Sid)
        $directory = Split-Path -Parent $Target
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { throw 'plant-directory-missing' }
        Copy-Item -LiteralPath $Source -Destination $Target -Force -ErrorAction Stop
        $tool = Get-RiseNativePath -Relative 'icacls.exe'
        $previous = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = @(& $tool $Target '/grant' ('*' + $Sid + ':(RX)') 2>&1)
            $exitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previous
        }
        if ($exitCode -ne 0) { throw ('plant-acl-failed:' + $exitCode) }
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
    param($Attempt, [string] $LaunchName, [string] $User, [string] $Password, [string] $Token, $P, [string] $Sid = '')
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
        return [pscustomobject]@{ Started = $true; LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $verdict; PlantError = ''; Plant = ''; Start = $moment; End = $moment }
    }
    # Een bestand dat SYSTEM eerst neerzet (win-tasks, win-temp): SYSTEM kopieert het en geeft de student leesrecht en uitvoerrecht, en de student start het. Lukt dat niet, dan valt er niets te starten en is
    # de uitkomst error: de poging toetst alleen de regel voor het uitvoeren, nooit of de student er kan schrijven (dat meten inf-write-tasks en inf-write-temp).
    $plantText = ''
    $plant = Get-RiseAnyProperty $Attempt @('Plant')
    if ($null -ne $plant) {
        $moment = & $P['Now']
        try {
            & $P['PlantFile'] ([string] $plant.Source) ([string] $plant.Target) $Sid
            $plantText = 'ok'
        }
        catch {
            $plantText = 'fail:' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 40)
            Write-RiseLog -Message ('bestand niet neergezet voor ' + $Attempt.Id + ': ' + $plantText) -Level WARN
            return [pscustomobject]@{ Started = $false; LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $null; PlantError = $plantText; Plant = $plantText; Start = $moment; End = $moment }
        }
    }
    # net-onedrive en net-sharepoint (Host): SYSTEM lost de naam op voor het proces start en geeft het adres aan nslookup en aan de controles van deze poging (Target). Lukt het oplossen niet, dan valt er niets te toetsen: er start
    # geen proces en de uitkomst is error (obs=unresolved).
    $arguments = [string] $Attempt.Arguments
    $resolved = ''
    $hostName = [string] (Get-RiseAnyProperty $Attempt @('Host'))
    if ($hostName) {
        $moment = & $P['Now']
        try { $resolved = [string] (& $P['ResolveHost'] $hostName) } catch { $resolved = '' }
        if (-not $resolved) {
            Write-RiseLog -Message ('de naam ' + $hostName + ' lost niet op voor ' + $Attempt.Id + ': er valt niets te toetsen') -Level WARN
            return [pscustomobject]@{ Started = $false; LastResult = $null; TimedOut = $false; ConnectionSeen = $false; FileCreated = $false; EffectSeen = $false; PolicyVerdict = $null; PlantError = ''; Plant = ''; Resolved = ''; Start = $moment; End = $moment }
        }
        $arguments = $arguments.Replace($hostName, $resolved)
        $Attempt.Target = $resolved + ':' + ([string] $Attempt.Target).Split(':')[1]
    }
    [void] $script:Launches.Add($LaunchName)
    $start = & $P['Now']
    $launch = & $P['LaunchProcess'] $LaunchName $Attempt.Program $arguments $User $Password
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
    $seconds = $AttemptSeconds
    $attemptOverride = Get-RiseAnyProperty $Attempt @('Seconds')
    if ($null -ne $attemptOverride -and [int] $attemptOverride -gt 0) { $seconds = [int] $attemptOverride }
    $deadline = $start.AddSeconds($seconds)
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
    if (($Attempt.Kind -eq 'write' -or $Attempt.Kind -eq 'control' -or $Attempt.Kind -eq 'privilege' -or $Attempt.Kind -eq 'info') -and $Attempt.Target) {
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
    # profile-onedrive: de launcher heeft het profiel van de student geladen en ontlaadt het pas bij CloseProcess hieronder. SYSTEM leest nu alleen wat het profiel en het beleid van de computer over OneDrive bevatten.
    # Het logboek krijgt een regel met wat er in de mappen van OneDrive staat (de namen bovenaan); de regel van de poging zelf heeft daar geen ruimte voor.
    $profileFinding = $null
    if ($Attempt.Kind -eq 'profile') {
        try {
            $profileFinding = & $P['OneDriveProfile'] $Sid
        }
        catch {
            $profileFinding = [pscustomobject]@{ Loaded = $false; Artefacts = [string[]] @(); Local = $null; Roots = [string[]] @(); RunValues = [string[]] @(); Policy = $null; Error = ('lezen mislukte: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 60)) }
            Write-RiseLog -Message ('het profiel van de student is niet te lezen voor ' + $Attempt.Id) -Level WARN
        }
        try { Write-RiseLog -Message ('OneDrive in het profiel van de student bij ' + $Attempt.Id + ': ' + (Format-RiseOneDriveSurvey -Survey $profileFinding)) }
        catch { Write-Verbose 'regel over de mappen van OneDrive niet te maken' }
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
        PlantError     = ''
        Plant          = $plantText
        Privileges     = $privileges
        Resolved       = $resolved
        ProfileFinding = $profileFinding
        LaunchStage    = [string] (Get-RiseAnyProperty $launch @('Stage'))
        LaunchNote     = [string] (Get-RiseAnyProperty $launch @('Note'))
        Start          = $start
        End            = $end
    }
}

function Get-InfoSummary {
    param($Records)
    $ran = New-Object System.Collections.Generic.List[string]
    $blocked = New-Object System.Collections.Generic.List[string]
    $absent = New-Object System.Collections.Generic.List[string]
    $wrote = New-Object System.Collections.Generic.List[string]
    $noWrite = New-Object System.Collections.Generic.List[string]
    $other = New-Object System.Collections.Generic.List[string]
    foreach ($record in @($Records | Where-Object { $null -ne $_ })) {
        $name = ([string] $record.Id) -replace '^(inf|acc)-', ''
        $observation = [string] $record.Observation
        if ($observation -ceq 'ran') { [void] $ran.Add($name) }
        elseif ($observation -ceq 'blocked') { [void] $blocked.Add($name) }
        elseif ($observation -ceq 'absent') { [void] $absent.Add($name) }
        elseif ($observation -ceq 'wrote') { [void] $wrote.Add($name) }
        elseif ($observation -ceq 'no-write') { [void] $noWrite.Add($name) }
        else { [void] $other.Add($name) }
    }
    $parts = New-Object System.Collections.Generic.List[string]
    if ($ran.Count -gt 0) { [void] $parts.Add('R:' + ($ran -join ',')) }
    if ($blocked.Count -gt 0) { [void] $parts.Add('B:' + ($blocked -join ',')) }
    if ($absent.Count -gt 0) { [void] $parts.Add('A:' + ($absent -join ',')) }
    if ($wrote.Count -gt 0) { [void] $parts.Add('W:' + ($wrote -join ',')) }
    if ($noWrite.Count -gt 0) { [void] $parts.Add('N:' + ($noWrite -join ',')) }
    if ($other.Count -gt 0) { [void] $parts.Add('X:' + ($other -join ',')) }
    return ($parts -join ' ')
}

# Het statische oordeel van AppLocker per poging: Test-AppLockerPolicy -XmlPolicy <effectief beleid> -Path <bestand> -User <SID van de student> (provider AppLockerEval). Het oordeel verandert nooit
# een uitkomst: het is bedoeld om in een run het verschil te lezen tussen de beoordeling die live ontbreekt (statisch Denied maar het programma draaide toch, zonder AppLocker-event) en regels die
# niet passen (statisch Allowed). Een poging zonder programma (het beleid van Edge), een bestand dat er niet staat, of een machine zonder beleid geeft geen oordeel ('-'). Een fout hier
# wordt gemeld in het logboek en laat de rest ongemoeid.
function Get-StaticVerdicts {
    param($Attempts, [string] $Sid, [string] $Work, $P)
    $verdicts = @{}
    $targets = @{}
    $paths = New-Object System.Collections.Generic.List[string]
    foreach ($attempt in @($Attempts)) {
        if ($attempt.Absent) { continue }
        $found = Get-RiseStaticTargets -Attempt $attempt
        $targets[[string] $attempt.Id] = $found
        foreach ($target in @($found.Primary, $found.Secondary)) {
            if ($null -eq $target) { continue }
            $targetPath = [string] $target.Path
            if (-not $targetPath -or $paths.Contains($targetPath)) { continue }
            if ([bool] (& $P['Exists'] $targetPath)) { [void] $paths.Add($targetPath) }
        }
    }
    $xml = ''
    $policyError = ''
    try {
        $policy = & $P['AppLockerPolicy']
        $xml = [string] (Get-RiseAnyProperty $policy @('Xml'))
        $policyError = [string] (Get-RiseAnyProperty $policy @('Error'))
    }
    catch {
        $policyError = ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100
    }
    $summary = Get-RiseAppLockerPolicyText -Xml $xml
    if ($policyError) { $summary += ' (fout: ' + $policyError + ')' }
    Write-RiseLog -Message ('AppLocker-beleid (effectief): ' + $summary)
    $decisions = @{}
    if (Test-RiseAppLockerXmlHasRules -Xml $xml) {
        try {
            foreach ($answer in (ConvertTo-RiseFlatList (& $P['AppLockerEval'] $xml $paths.ToArray() $Sid $Work))) {
                if ($null -eq $answer) { continue }
                $decisions[([string] (Get-RiseAnyProperty $answer @('Path'))).ToLowerInvariant()] = $answer
            }
        }
        catch {
            Write-RiseLog -Message ('de statische controle van AppLocker mislukte: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)) -Level WARN
        }
        $failed = @($decisions.Values | Where-Object { [string] (Get-RiseAnyProperty $_ @('Error')) })
        if ($failed.Count -gt 0) {
            Write-RiseLog -Message ('Test-AppLockerPolicy gaf geen oordeel voor ' + $failed.Count + ' bestand(en); eerste fout: ' + [string] (Get-RiseAnyProperty $failed[0] @('Error'))) -Level WARN
        }
    }
    else {
        $script:Diag.Static = 'no-policy'
    }
    foreach ($key in @($targets.Keys)) {
        $verdicts[$key] = Get-RiseStaticVerdict -Targets $targets[$key] -Decisions $decisions
    }
    return $verdicts
}

# Het bewijs en de uitkomst per poging, in de volgorde waarin de processen draaiden: events, firewall, statisch oordeel, uitkomst (een groep krijgt de uitkomst van haar leden; een informatieve controle
# krijgt alleen een waarneming) en een compacte regel in het logboek. Zet de uitkomsten in Outcomes en de samenvattingen voor de diagnose in $script:Diag.
function Resolve-Attempts {
    param($Battery, $RunList, $Runs, $Events, $FirewallState, [hashtable] $Outcomes, [string] $Sid, [string] $Token, [string] $Work, $P, $Modes = $null, $ByDesign = $null)
    $executed = @($RunList | Where-Object { -not $_.Absent })
    $verdicts = @{}
    try {
        $verdicts = Get-StaticVerdicts -Attempts $RunList -Sid $Sid -Work $Work -P $P
    }
    catch {
        Write-RiseLog -Message ('de statische controle van AppLocker mislukte: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)) -Level WARN
    }
    # De gebruiker bij de AppLocker-events en de namen van de velden in hun UserData (alleen de namen): zo is in een run te lezen of TargetUser bestaat en of de UserId in de kop de student of SYSTEM is.
    # Beide veldnamen zijn NIET GEMETEN op een VM met AppLocker.
    try {
        $userText = Get-RiseEventUserText -Events $Events -Sid $Sid
        if ($userText) { Write-RiseLog -Message ('gebruiker bij AppLocker-events (n aantal, h UserId in de kop is de student, t TargetUser is de student, z zonder TargetUser): ' + $userText) }
        else { Write-RiseLog -Message 'geen AppLocker-events 8002 tot en met 8007 sinds het begin van de test' }
        foreach ($eventId in 8002, 8004) {
            $fieldNames = Get-RiseEventFieldNames -Events $Events -Id $eventId
            if ($null -eq $fieldNames) { Write-RiseLog -Message ('velden in de UserData van ' + $eventId + ': geen event') }
            elseif ($fieldNames) { Write-RiseLog -Message ('velden in de UserData van ' + $eventId + ': ' + $fieldNames) }
            else { Write-RiseLog -Message ('velden in de UserData van ' + $eventId + ': geen UserData in het event') }
        }
    }
    catch {
        Write-RiseLog -Message ('de gebruiker en de velden van de AppLocker-events zijn niet te lezen: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) -Level WARN
    }
    $summaryItems = New-Object System.Collections.Generic.List[object]
    $infoRecords = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $executed.Count; $i++) {
        $attempt = $executed[$i]
        $run = $Runs[$attempt.Id]
        $until = $null
        if ($i + 1 -lt $executed.Count) { $until = $Runs[$executed[$i + 1].Id].Start }
        $evidence = Find-RiseBlockEvidence -Events $Events -Attempt $attempt -Start $run.Start -End $run.End -Until $until -UserSid $Sid -Token $Token
        $firewallVerdict = $null
        if ($attempt.Kind -eq 'net' -and $null -ne $FirewallState) {
            $target = ([string] $attempt.Target).Split(':')
            $firewallVerdict = (Get-RiseFirewallVerdict -Profiles $FirewallState.Profiles -Rules $FirewallState.Rules -Program $attempt.Program -Address $target[0] -Port ([int] $target[1]) -UserSid $Sid).Verdict
        }
        $outcome = ''
        $observation = ''
        $isByDesign = $false
        if ($attempt.Kind -ceq 'info') {
            $observation = Get-RiseObservation -Attempt $attempt -Run $run -Evidence $evidence
        }
        else {
            # Schrijfpogingen tellen alleen als blokkade als de controle ctl-write bewees dat bron en middel werken.
            $writeControlOk = ($Outcomes.ContainsKey('ctl-write') -and $Outcomes['ctl-write'] -ceq 'allowed')
            $outcome = Resolve-RiseAttemptOutcome -Attempt $attempt -Run $run -Evidence $evidence -WriteControlOk $writeControlOk -FirewallVerdict $firewallVerdict
            $Outcomes[[string] $attempt.Id] = $outcome
            # net-onedrive en net-sharepoint: of de naam is opgelost; profile-onedrive: wat het profiel bevat (obs=). Een fout hier verandert de uitkomst niet.
            try { $observation = Get-RiseAttemptNote -Attempt $attempt -Run $run } catch { $observation = '' }
            # Bewust toegestaan: alleen App Control blokkeert deze poging, dat staat in audit en er is een 3076 (zie Test-RiseByDesign). Een fout hier verandert de uitkomst niet.
            try { $isByDesign = [bool] (Test-RiseByDesign -Attempt $attempt -Outcome $outcome -Evidence $evidence -Modes $Modes) } catch { $isByDesign = $false }
            if ($isByDesign -and $null -ne $ByDesign) { [void] $ByDesign.Add([string] $attempt.Id) }
        }
        # Het logboek en de samenvattingen mogen een uitkomst nooit veranderen of breken: een fout hier is alleen een waarschuwing.
        try {
            $verdict = $null
            if ($verdicts.ContainsKey([string] $attempt.Id)) { $verdict = $verdicts[[string] $attempt.Id] }
            $resultText = Format-RiseExitCode -Code $run.LastResult
            if ([bool] $run.TimedOut) { $resultText = 'run' }
            $effectText = $null
            if ($null -ne $attempt.Effect) { $effectText = [bool] $run.EffectSeen }
            # Een informatieve controle kan veel events hebben (Edge laadt tientallen bestanden): de regel van een poging is hoogstens 170 tekens en kapt aan het eind af, dus alleen de eerste acht staan erin en obs= valt niet weg.
            $eventIds = [int[]] @($evidence.Ids)
            if ($attempt.Kind -ceq 'info' -and $eventIds.Count -gt 8) { $eventIds = [int[]] @($eventIds | Select-Object -First 8) }
            # Een poging zonder proces (het beleid van Edge, een naam die niet oplost) heeft geen start.
            $startText = Get-RiseStartText -Run $run
            if ($attempt.Kind -ceq 'policy' -or ([string] (Get-RiseAnyProperty $attempt @('Host')) -and -not [string] (Get-RiseAnyProperty $run @('Resolved')))) { $startText = '-' }
            $record = [pscustomobject]@{
                Id = [string] $attempt.Id; Outcome = $outcome; Expect = $(if ($attempt.Kind -ceq 'info') { '' } else { [string] $attempt.Expect }); Layers = [string[]] @($attempt.Layers)
                ByDesign = $(if ($isByDesign) { 'audit-3076' } else { '' })
                Result = $resultText; Start = $startText; Events = $eventIds; Rules = [string[]] @($evidence.Rules)
                Static = $(if ($null -ne $verdict) { [string] $verdict.Text } else { '' }); StaticRule = $(if ($null -ne $verdict) { [string] $verdict.Rule } else { '' })
                Firewall = [string] $firewallVerdict; Effect = $effectText; Plant = [string] (Get-RiseAnyProperty $run @('Plant')); Observation = $observation
            }
            Write-RiseLog -Level ATT -At ([datetime] $run.Start) -Message (Format-RiseAttemptLine -Record $record)
            if ($attempt.Kind -ceq 'info') {
                [void] $infoRecords.Add($record)
                # inf-edge-run: de bestanden onder \Microsoft\Edge\ met een gebeurtenis 3076 of 3077 in het venster van de poging, in een eigen regel (de regel van de poging houdt zijn velden).
                if ([string] $attempt.Id -ceq 'inf-edge-run') {
                    Write-RiseLog -Keep -Message (Format-RiseEdgeCiText -Result (Get-RiseEdgeCiFiles -Events $Events -Start ([datetime] $run.Start) -End ([datetime] $run.End) -Until $until))
                }
            }
            else { [void] $summaryItems.Add([pscustomobject]@{ Id = $record.Id; Expect = $record.Expect; Outcome = $outcome; Class = $(if ($null -ne $verdict) { [string] $verdict.Class } else { 'na' }) }) }
        }
        catch {
            Write-RiseLog -Message ('logregel voor ' + $attempt.Id + ' niet te maken: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) -Level WARN
        }
    }
    # Een groep (ctl-apps) is allowed als elk lid allowed is.
    foreach ($attempt in @($Battery)) {
        if ($attempt.Kind -cne 'group' -or $attempt.Absent) { continue }
        $memberOutcomes = [string[]] @(@($attempt.Members) | ForEach-Object { if ($Outcomes.ContainsKey([string] $_.Id)) { [string] $Outcomes[[string] $_.Id] } })
        $Outcomes[[string] $attempt.Id] = Resolve-RiseGroupOutcome -Outcomes $memberOutcomes
    }
    try {
        $listed = & $P['Now']
        foreach ($attempt in @($Battery)) {
            if ($attempt.Kind -ceq 'group' -and -not $attempt.Absent) {
                Write-RiseLog -Level ATT -At $listed -Message (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = [string] $attempt.Id; Outcome = [string] $Outcomes[[string] $attempt.Id]; Expect = [string] $attempt.Expect; Layers = [string[]] @($attempt.Layers); Observation = ('leden: ' + @($attempt.Members).Count) }))
            }
            elseif ($attempt.Absent) {
                Write-RiseLog -Level ATT -At $listed -Message (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = [string] $attempt.Id; Outcome = 'absent'; Expect = [string] $attempt.Expect; Layers = [string[]] @($attempt.Layers); AbsentReason = [string] (Get-RiseAnyProperty $attempt @('AbsentReason')) }))
            }
        }
        foreach ($attempt in @($RunList | Where-Object { $_.Absent -and $_.Kind -ceq 'info' })) {
            Write-RiseLog -Level ATT -At $listed -Message (Format-RiseAttemptLine -Record ([pscustomobject]@{ Id = [string] $attempt.Id; Observation = 'absent'; AbsentReason = [string] (Get-RiseAnyProperty $attempt @('AbsentReason')) }))
            [void] $infoRecords.Add([pscustomobject]@{ Id = [string] $attempt.Id; Observation = 'absent' })
        }
        if (-not $script:Diag.Static) { $script:Diag.Static = Get-RiseStaticSummary -Items $summaryItems.ToArray() }
        $script:Diag.Events = Get-RiseEventCountText -Events $Events -Ids @(8002, 8003, 8004, 3076, 3077)
        $script:Diag.Info = Get-InfoSummary -Records $infoRecords.ToArray()
        $script:Diag.Wdac = Get-WdacDiagnose -Modes $Modes -ByDesign $ByDesign
    }
    catch {
        Write-RiseLog -Message ('samenvatting voor de diagnose niet te maken: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) -Level WARN
    }
}

# Het deel van de diagnose over App Control: de modus van de toegestane lijst (allow) en de verbodsbasis (deny) en de pogingen die bewust toegestaan zijn (by). Zonder modi: modes=?.
function Get-WdacDiagnose {
    param($Modes, $ByDesign)
    if ($null -eq $Modes) { return 'modes=?' }
    $allowMode = [string] (Get-RiseAnyProperty $Modes @('Allow'))
    $denyMode = [string] (Get-RiseAnyProperty $Modes @('Deny'))
    $text = 'allow=' + $(if ($allowMode) { $allowMode } else { '?' }) + ' deny=' + $(if ($denyMode) { $denyMode } else { '?' })
    $ids = @($ByDesign | Where-Object { $null -ne $_ })
    if ($ids.Count -gt 0) { $text += ' by=' + ($ids -join ',') }
    return $text
}

function Invoke-Acceptance {
    $p = Get-AcceptanceProviders
    if ($null -ne $Providers) { foreach ($key in @($Providers.Keys)) { if ($null -ne $Providers[$key]) { $p[$key] = $Providers[$key] } } }
    $tokenProvider = Get-Provider 'Token' { New-RandomToken }
    $passwordProvider = Get-Provider 'Password' { New-RandomPassword }

    if ($Canary) {
        if (-not $Apply) {
            Add-Line 'Plan voor acceptance.ps1 -Canary (er wordt niets gewijzigd; met -Apply voert het script dit uit):'
            Add-Line '1. Controleert of de launcher bruikbaar is, maakt de tijdelijke standaardgebruiker rise-acc-<token> en start een eerste proces (hostname.exe) als die gebruiker, zoals de gewone aanvalstest.'
            Add-Line ('2. Start dan elke ' + $IntervalSeconds + ' seconden cmd.exe /c exit 42 als die gebruiker (AppLocker weigert dat statisch voor een student), tot de eerste blokkade (het starten mislukt met een foutcode van beleid, meestal 1260) of tot ' + $MaxMinutes + ' minuten voorbij zijn.')
            Add-Line '   Per poging legt het vast de seconden sinds de opstart van Windows (Get-RiseBootTime) en sinds de stap apply-profile van de eerste start (first-boot.json), en of de service Application Identity (AppIDSvc) draaide.'
            Add-Line '3. Ruimt altijd op (processen, gebruiker, profiel) en schrijft een JSON-regel van minder dan 3500 bytes (canary-result.schema.json): outcome blocked (met na hoeveel seconden), never of error, het aantal pogingen en de tijdlijn.'
            Add-Line '   Het logboek is C:\RISE\logs\canary.log. Aanroep: acceptance.ps1 -Apply -Canary [-MaxMinutes 6] [-IntervalSeconds 25].'
            return $null
        }
        return (Invoke-Canary -P $p -TokenProvider $tokenProvider -PasswordProvider $passwordProvider)
    }

    if (-not $Apply) {
        $token = '00000000'
        $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
        $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp '(profiel)\AppData\Local\Temp' -StudentDownloads '(profiel)\Downloads'
        Add-Line 'Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit):'
        Add-Line '1. Controleert of de launcher bruikbaar is: het compileert de C# voor LogonUser, LoadUserProfile en CreateProcessAsUser (RiseLaunch.psm1). Lukt dat niet (bijvoorbeeld onder een gehandhaafde applicatiecontrole), dan stopt het script met launcher-unavailable voor er iets is gewijzigd.'
        Add-Line '2. Maakt een tijdelijke standaardgebruiker rise-acc-<token> met een willekeurig wachtwoord (nooit in een logboek of in de uitvoer).'
        Add-Line '3. Start een eerste proces (hostname.exe) als die gebruiker, zonder Taakplanner: LogonUser (BATCH, bij fout 1385 INTERACTIVE), LoadUserProfile en CreateProcessAsUser vanuit SYSTEM; daardoor ontstaat zijn profiel. Daarna zet SYSTEM de bestanden klaar (csc.exe van .NET Framework 4 compileert een klein programma en een DLL).'
        Add-Line ('4. Per poging een proces als die gebruiker, op dezelfde manier (hoogstens ' + $AttemptSeconds + ' seconden; daarna stopt het proces). Hieronder de pogingen (' + @($battery).Count + '): id, soort, verwachting, lagen die de poging horen te blokkeren (L=), programma en argumenten. De controles ctl-shell, ctl-apps en ctl-edge zijn positieve controles: programma''s die de student JUIST moet kunnen starten.')
        foreach ($attempt in $battery) {
            $note = ''
            if ($attempt.Absent) { $note = ' [programma ontbreekt op deze machine, of er is niets te toetsen: absent]' }
            if ($null -ne $attempt.Plant) { $note += ' [SYSTEM zet eerst het bestand neer (' + $attempt.Plant.Target + ') en geeft de student leesrecht en uitvoerrecht; de student start het]' }
            if ($attempt.Kind -eq 'policy') { $note += ' [alleen het beleid van Edge wordt gelezen: geen programma en geen netwerk]' }
            if ($attempt.Kind -eq 'privilege') { $note += ' [de student draait RiseShell.exe --privileges: de lijst met rechten van zijn token (zoals whoami /priv) gaat naar een bestand dat SYSTEM leest; er wordt niets afgesloten]' }
            if ($attempt.Kind -eq 'group') { $note += ' [elke applicatie van het profiel zonder argumenten: allowed als elke applicatie start; de applicaties staan pas bij -Apply vast]' }
            if ($attempt.Kind -eq 'start') { $note += ' [moet starten en blijft ' + $attempt.Seconds + ' seconden draaien]' }
            if ($attempt.Host) { $note += ' [SYSTEM lost ' + $attempt.Host + ' op en geeft het adres aan nslookup; obs= zegt of dat lukte (resolved:<adres> of unresolved)]' }
            if ($attempt.Kind -eq 'profile') { $note += ' [hostname.exe laadt het profiel van de student; SYSTEM leest alleen: geen artefact van een OneDrive-client, geen Run-waarde met OneDrive, DisableFileSyncNGSC=1; een map met alleen logboeken telt niet mee]' }
            if ($null -ne $attempt.Effect) { $note += ' [SYSTEM controleert of er een ' + $attempt.Effect.Type + ' ' + $attempt.Effect.Name + ' is gekomen en ruimt hem op]' }
            if (Get-RiseWdacGate -Attempt $attempt) { $note += ' [alleen App Control blokkeert dit: in een auditronde is allowed met een 3076 bewust toegestaan (veld byDesign), gehandhaafd moet het blocked zijn]' }
            $layerText = ''
            if (@($attempt.Layers).Count -gt 0) { $layerText = ' | L=' + (@($attempt.Layers) -join '+') }
            Add-Line ('   ' + $attempt.Id + ' | ' + $attempt.Kind + ' | verwacht ' + $attempt.Expect + $layerText + ' | ' + $attempt.Program + ' ' + $attempt.Arguments + $note)
        }
        Add-Line '   Daarna negen informatieve controles (notepad, calc, mspaint, osk, magnify en narrator, elk hoogstens 3 seconden; een schrijfproef in Windows\Tasks en in Windows\Temp met xcopy.exe, hoogstens 5 seconden; en inf-edge-run): geen verwachting en geen uitkomst in het resultaat, alleen een waarneming in het logboek.'
        Add-Line '   inf-edge-run draait Edge headless als de student (eigen gebruikersmap, hoogstens 25 seconden), alleen als het profiel Edge noemt; het logboek noemt ook de bestanden onder \Microsoft\Edge\ met een 3076 of 3077. De uitvoer van --dump-dom is niet te lezen: de launcher legt die niet vast.'
        Add-Line '   osk, magnify en narrator heten acc-osk, acc-magnify en acc-narrator; zegt het profiel er iets over (accessibility), dan hebben ze een oordeel: aan = moet starten, uit = moet geblokkeerd zijn.'
        Add-Line '5. Leest de events: CodeIntegrity 3076/3077, AppLocker 8002/8003/8004/8005/8006/8007/8028/8029/8036/8040 (8002 en 8005 zijn toegestaan, met de regel die het toestond; de gebruiker is TargetUser uit de UserData), Defender 1121/1122 en Security 5157 (alleen als het auditbeleid Filtering Platform Connection aan staat).'
        Add-Line '   Een uitkomst volgt alleen uit bewijs dat bij de poging hoort; zonder bewijs is het error. Daarnaast toetst Test-AppLockerPolicy statisch het effectieve beleid voor de student (Allowed of Denied), zodat te zien is of de beoordeling van AppLocker live ontbreekt of de regels niet passen.'
        Add-Line '   De modus van App Control (toegestane lijst en verbodsbasis, uit Get-RiseAppControlState) bepaalt wat bewust toegestaan is; het logboek noemt ook de rechten van Authenticated Users en Users op Windows\Tasks en Windows\Temp (icacls).'
        Add-Line '6. Ruimt altijd op: processen, gebruiker, profiel, werkmap en wat een poging achterliet (de bestanden in Windows\Tasks of Windows\Temp, een registersleutel, een service).'
        Add-Line '7. Schrijft een JSON-document van minder dan 3500 bytes (acceptance-result.schema.json), met een veld diagnose over de launcher, het token van de student, de modus van App Control, het statische oordeel en de events.'
        Add-Line '   Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt; Test-RiseAcceptanceResult controleert ook de set pogingen en de uitkomst per poging. Het logboek acceptance.log blijft compact (hoogstens ongeveer 12 KB).'
        return $null
    }

    # Het logboek is van deze run alleen (Fresh) en blijft compact (hoogstens ongeveer 12 KB): wie het ophaalt, doet dat in stukken van 3000 tekens. Elke regel begint met een tijd en een niveau; de regel van
    # een poging heeft niveau ATT en de tijd waarop de poging begon (<tijd> [ATT] <id> ...), zodat een lezer de regels van elkaar kan scheiden.
    Start-RiseLog -Name 'acceptance' -Fresh -MaxBytes 12000
    Write-RiseLog -Keep -Message 'legenda per poging (regel met [ATT]): <id> <uitkomst>/<verwacht> ab=<waarom absent> by=<bewust toegestaan> L=<lagen die horen te blokkeren> r=<afsluitcode, run = draaide nog> s=<start: ok of stap:Win32-fout> e=<events> rule=<AppLocker-regel van het event> al=<Test-AppLockerPolicy statisch> alr=<regel> fw=<firewall> fx=<gevolg> pl=<bestand neergezet> obs=<waarneming>'
    Write-RiseLog -Keep -Message 'al: A Allowed, a AllowedByDefault, D Denied, d DeniedByDefault, - geen oordeel, ? fout (bij twee bestanden programma/script). L: applocker, deny-base, allow-list, user-policy, defender-asr, os, firewall, right, edge, image. e=8002 toegestaan, 8003 en 3076 audit, 8004 en 3077 geblokkeerd, 1121 ASR. by=audit-3076: bewust toegestaan (alleen App Control, in audit). ab: missing (programma ontbreekt), profile (profiel noemt het niet).'
    Write-RiseLog -Keep -Message 'obs bij een aanval: resolved:<adres> of unresolved (net-onedrive, net-sharepoint); profile-onedrive: artefacten (exe:, dll:, version:, settings, folder:) en run:/runonce:, dan local:<mappen>d<bestanden>f (de map AppData\Local\Microsoft\OneDrive), root:<naam>, of clean, en policy:<waarde>.'
    # Eerst de launcher: zonder die is er niets te doen en is er nog niets gewijzigd (geen gebruiker, geen profiel, geen bestanden).
    # Niet $launcher: PowerShell kent geen hoofdletters in variabelennamen, dus een lokale $launcher zou de parameter -Launcher verbergen voor de provider LauncherCheck (die hij leest) en die
    # kreeg dan een lege route (de live toets van 25 december 2026 mislukte daarop: 'Cannot validate argument on parameter Mode').
    $launcherState = $null
    try {
        $launcherState = & $p['LauncherCheck']
    }
    catch {
        $launcherState = [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = ('check-failed: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 140)) }
    }
    $launcherDetail = [string] (Get-RiseAnyProperty $launcherState @('Detail'))
    $script:Diag.Launcher = $launcherDetail
    if ($null -eq $launcherState -or -not [bool] (Get-RiseAnyProperty $launcherState @('Available'))) {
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
    $infoBattery = $null
    $modes = $null
    $byDesign = New-Object System.Collections.Generic.List[string]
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
        $profilePath = Invoke-Preflight -P $p -UserName $userName -Password $logonSecret -Token $token -Sid $sid
        $studentTemp = Join-Path $profilePath 'AppData\Local\Temp'
        $studentDownloads = Join-Path $profilePath 'Downloads'
        # Wat het nieuwe profiel van de student over OneDrive heeft voor de eerste poging (alleen de mappen; het profiel is nu niet geladen). Staat er al een map, dan komt ze uit het Default-profiel; staat ze er pas bij profile-onedrive, dan maakte een
        # poging haar (onedrive-setup start OneDriveSetup.exe als de student). Een fout hier verandert niets aan de test.
        try { Write-RiseLog -Message ('OneDrive in het nieuwe profiel van de student, voor de eerste poging: ' + (Format-RiseOneDriveSurvey -Survey (& $p['OneDriveSurvey'] $profilePath))) }
        catch { Write-RiseLog -Message 'OneDrive in het nieuwe profiel van de student is niet te lezen' -Level WARN }

        $step = 'prepare'
        # De applicaties van het profiel voor de positieve controles. Zijn ze niet te lezen, dan zijn die controles absent (er valt niets te toetsen); de aanvallen blijven ongemoeid.
        $profileApps = @()
        try { $profileApps = ConvertTo-RiseFlatList (& $p['ProfileApps']) } catch { Write-RiseLog -Message 'de applicaties van het profiel zijn niet te lezen' -Level WARN }
        # Zegt het profiel iets over de toegankelijkheidshulpmiddelen (osk, magnifier, narrator), dan hebben acc-osk, acc-magnify en acc-narrator een oordeel; anders zijn ze informatief.
        $accessibility = $null
        try { $accessibility = & $p['ProfileAccessibility'] } catch { Write-RiseLog -Message 'de instellingen voor toegankelijkheid in het profiel zijn niet te lezen' -Level WARN }
        $battery = New-RiseAttackBattery -Token $token -Work $work -StudentTemp $studentTemp -StudentDownloads $studentDownloads -Exists $p['Exists'] -ProfileApps $profileApps
        $infoBattery = New-RiseInfoBattery -Exists $p['Exists'] -Token $token -StudentTemp $studentTemp -Accessibility $accessibility -ProfileApps $profileApps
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
        # De modus van App Control (toegestane lijst en verbodsbasis) bepaalt wat bewust toegestaan is (zie Test-RiseByDesign). Zonder modus geldt de strenge verwachting: elke aanval hoort blocked te zijn.
        try {
            $modes = & $p['AppControlModes']
            Write-RiseLog -Message ('App Control: toegestane lijst ' + [string] (Get-RiseAnyProperty $modes @('Allow')) + ', verbodsbasis ' + [string] (Get-RiseAnyProperty $modes @('Deny')))
        }
        catch {
            $modes = $null
            Write-RiseLog -Message ('de modus van App Control is niet te lezen: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) -Level WARN
        }
        # De rechten van Authenticated Users en Users op de mappen Windows\Tasks en Windows\Temp (icacls): of daar te schrijven valt, bepaalt of de padregel van AppLocker er de enige barriere is.
        foreach ($directoryName in 'Tasks', 'Temp') {
            $directoryPath = Join-Path $env:SystemRoot $directoryName
            try {
                foreach ($aclLine in (Format-RiseAclLines -Path $directoryPath -Lines (& $p['AclText'] $directoryPath))) { Write-RiseLog -Message $aclLine }
            }
            catch {
                Write-RiseLog -Message ('de rechten op ' + $directoryPath + ' zijn niet te lezen: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 80)) -Level WARN
            }
        }

        $step = 'attempts'
        $since = (& $p['Now']).AddSeconds(-2)
        $runs = @{}
        $index = 0
        $runList = Get-RiseRunList -Battery $battery -Info $infoBattery
        foreach ($attempt in $runList) {
            if ($attempt.Absent) { continue }
            $index++
            $runs[$attempt.Id] = Invoke-Attempt -Attempt $attempt -LaunchName ('rise-acc-' + $token + '-' + $index) -User $userName -Password $logonSecret -Token $token -P $p -Sid $sid
        }

        $step = 'evidence'
        & $p['Sleep'] 3
        $events = & $p['Events'] $since
        $firewallState = $null
        try { $firewallState = & $p['FirewallState'] } catch { Write-RiseLog -Message 'de firewall is niet te lezen' -Level WARN }
        foreach ($attempt in $battery) {
            if ($attempt.Absent) { $outcomes[$attempt.Id] = 'absent' }
        }
        # Pogingen van de informatieve batterij met een oordeel (een toegankelijkheidshulpmiddel waarover het profiel iets zegt) staan ook in het resultaat.
        foreach ($attempt in @($infoBattery | Where-Object { $_.Kind -cne 'info' -and $_.Absent })) { $outcomes[$attempt.Id] = 'absent' }
        Resolve-Attempts -Battery $battery -RunList $runList -Runs $runs -Events $events -FirewallState $firewallState -Outcomes $outcomes -Sid $sid -Token $token -Work $work -P $p -Modes $modes -ByDesign $byDesign
    }
    catch {
        $message = ('' + $_.Exception.Message)
        $setup = 'unexpected-error'
        if (Test-RiseMatch $message '\A[a-z0-9-]{1,48}\z') { $setup = $message }
        Write-RiseLog -Message ('stap ' + $step + ' mislukt: ' + $message) -Level ERROR
    }

    $cleanup = Invoke-Cleanup -P $p -UserName $userName -Sid $sid -CreatedUser $createdUser -Token $token -Work $work -Attempts (@($battery) + @($infoBattery))
    Write-RiseLog -Keep -Message ('opruimen: ' + $cleanup)
    $diagnoseText = Get-AcceptanceDiagnose
    Write-RiseLog -Keep -Message ('diagnose in het resultaat: ' + $diagnoseText)
    Stop-RiseLog
    return (ConvertTo-RiseAcceptanceResult -Attempts (Get-RiseResultAttempts -Battery $battery -Info $infoBattery) -Outcomes $outcomes -Setup $setup -Cleanup $cleanup -Time (& $p['Now']) -Diagnose $diagnoseText -ByDesign $byDesign.ToArray())
}

# De voorbereiding van de aanvalstest en de kanarie: een eerste proces (hostname.exe) als de student, zodat zijn profiel ontstaat, en de controle dat de launcher op deze machine een werkend proces geeft. Geeft het pad van
# het profiel; een mislukking is een uitzondering met een korte code (batch-logon-denied, logon-failed, launch-failed, profile-missing).
function Invoke-Preflight {
    param($P, [string] $UserName, [string] $Password, [string] $Token, [string] $Sid)
    $preflight = [pscustomobject]@{ Id = 'preflight'; Kind = 'exec'; Program = (Join-Path (Join-Path $env:SystemRoot 'System32') 'hostname.exe'); Arguments = ''; ExpectedExit = 0; Expect = 'allowed'; Target = $null; Plant = $null; Effect = $null; RefusalExit = @(); Absent = $false; Match = 'hostname.exe' }
    $run = Invoke-Attempt -Attempt $preflight -LaunchName ('rise-acc-' + $Token + '-pre') -User $UserName -Password $Password -Token $Token -P $P -Sid $Sid
    $preflightResult = ConvertTo-RiseTaskResult -Code $run.LastResult
    $script:Diag.Preflight = 'exit=unknown'
    if ($null -ne $preflightResult) { $script:Diag.Preflight = 'exit=' + [string] $preflightResult }
    if ($run.LaunchStage) { $script:Diag.Preflight = 'stage=' + $run.LaunchStage }
    Write-RiseLog -Message ('eerste proces (hostname.exe) als de student: ' + $script:Diag.Preflight + '; ' + $run.LaunchNote)
    # Het token van de student (van het eerste proces): de sessie, het integriteitsniveau, of het verhoogd is en welke van de groepen INTERACTIVE, BATCH, SERVICE, LOCAL en NETWORK erin zitten.
    if ($script:Diag.Token) { Write-RiseLog -Message ('token van de student (aanmelding ' + $script:Diag.LogonType + '): ' + $script:Diag.Token) }
    if ($null -ne $preflightResult -and $preflightResult -eq 0x80070569L) { throw 'batch-logon-denied' }
    if ($null -ne $preflightResult -and $preflightResult -eq 0x8007052EL) { throw 'logon-failed' }
    # Een andere mislukte aanmelding (een uitgeschakeld account, een time-out) of een proces dat niet startte: een eigen code, niet profile-missing.
    if ($run.LaunchStage -ceq 'logon') { throw 'logon-failed' }
    if ($run.LaunchStage) { throw 'launch-failed' }
    # hostname.exe eindigt altijd met 0. Een andere afsluitcode (bijvoorbeeld 0xC0000142: het proces kon zijn desktop niet gebruiken) of een proces dat bleef
    # draaien betekent dat de launcher op deze machine geen werkend proces geeft: dan zijn de pogingen hierna niet te beoordelen en stopt de test hier.
    if ($null -eq $preflightResult -or $preflightResult -ne 0) { throw 'launch-failed' }
    $profilePath = & $P['UserProfile'] $Sid
    if (-not $profilePath) { throw 'profile-missing' }
    return $profilePath
}

# Opruimen: altijd, en elke stap op zichzelf, zodat een fout de rest niet overslaat. Geeft $true als alles is opgeruimd. Attempts zijn de pogingen die iets buiten het profiel van de student kunnen hebben achtergelaten
# (de batterij en de informatieve batterij).
function Invoke-Cleanup {
    param($P, [string] $UserName, [string] $Sid, [bool] $CreatedUser, [string] $Token, [string] $Work, $Attempts)
    $cleanup = $true
    foreach ($launchName in $script:Launches) {
        try { [void] (& $P['StopProcess'] $launchName) } catch { Write-Verbose 'proces al gestopt' }
        try { [void] (& $P['CloseProcess'] $launchName) } catch { $cleanup = $false; Write-RiseLog -Message ('proces niet gesloten: ' + $launchName) -Level ERROR }
    }
    if ($script:CloseFailed) { $cleanup = $false }
    if ($CreatedUser) {
        try { & $P['KillProcesses'] $UserName } catch { Write-Verbose 'processen niet gestopt' }
        if ($Sid) {
            # Een profiel dat net is ontladen, kan nog even in gebruik zijn: hoogstens drie pogingen.
            $profileRemoved = $false
            for ($round = 1; $round -le 3 -and -not $profileRemoved; $round++) {
                try {
                    & $P['RemoveProfile'] $Sid
                    $profileRemoved = $true
                }
                catch {
                    if ($round -lt 3) { & $P['Sleep'] 2 } else { $cleanup = $false; Write-RiseLog -Message 'profiel niet verwijderd' -Level ERROR }
                }
            }
        }
        try { & $P['RemoveUser'] $UserName } catch { $cleanup = $false; Write-RiseLog -Message 'gebruiker niet verwijderd' -Level ERROR }
        try { if ([bool] (& $P['UserExists'] $UserName)) { $cleanup = $false } } catch { $cleanup = $false }
    }
    $programFiles = $env:ProgramW6432
    if (-not $programFiles) { $programFiles = 'C:\Program Files' }
    foreach ($leftover in $Work, (Join-Path (Get-RiseRoot) ('acc-' + $Token)), (Join-Path $programFiles ('acc-' + $Token))) {
        try {
            if ([bool] (& $P['DirectoryExists'] $leftover)) { & $P['RemoveDirectory'] $leftover }
            if ([bool] (& $P['DirectoryExists'] $leftover)) { $cleanup = $false }
        }
        catch {
            $cleanup = $false
            Write-RiseLog -Message ('map niet verwijderd: ' + $leftover) -Level ERROR
        }
    }
    # Wat een poging buiten het profiel van de student achterliet: het bestand van de rechtenpoging, de bestanden die SYSTEM neerzette (Plant, in Windows\Tasks of Windows\Temp), de bestanden van de schrijfproeven
    # (informatieve controles met een Target), een registersleutel, een service. SYSTEM ruimt het op, ook als de aanval mislukte (een gedeeltelijk resultaat blijft dan niet staan).
    foreach ($attempt in @($Attempts)) {
        if ($null -eq $attempt) { continue }
        $paths = New-Object System.Collections.Generic.List[string]
        if (($attempt.Kind -eq 'privilege' -or $attempt.Kind -eq 'info') -and $attempt.Target) { [void] $paths.Add([string] $attempt.Target) }
        $plant = Get-RiseAnyProperty $attempt @('Plant')
        if ($null -ne $plant) { [void] $paths.Add([string] $plant.Target) }
        foreach ($path in $paths) {
            try {
                if ([bool] (& $P['Exists'] $path)) { & $P['RemoveFile'] $path }
                if ([bool] (& $P['Exists'] $path)) { $cleanup = $false }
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
                    if ([bool] (& $P['RegistryKeyExists'] $name)) { & $P['RemoveRegistryKey'] $name }
                    if ([bool] (& $P['RegistryKeyExists'] $name)) { $cleanup = $false }
                }
                elseif ($kind -eq 'service') {
                    if ([bool] (& $P['ServiceExists'] $name)) { & $P['RemoveService'] $name }
                    if ([bool] (& $P['ServiceExists'] $name)) { $cleanup = $false }
                }
            }
            catch {
                $cleanup = $false
                Write-RiseLog -Message ('gevolg van ' + $attempt.Id + ' niet opgeruimd') -Level ERROR
            }
        }
    }
    return $cleanup
}

# De diagnose van de kanarie: de launcher, het aanmeldtype, het eerste proces en het token van de student (hoogstens 300 tekens ASCII, nooit het wachtwoord).
function Get-CanaryDiagnose {
    $parts = New-Object System.Collections.Generic.List[object]
    $add = { param([string] $Text, [bool] $Must) [void] $parts.Add([pscustomobject]@{ Text = $Text; Must = $Must }) }
    if ($script:Diag.Launcher) { & $add ('launcher ' + $script:Diag.Launcher) $true }
    if ($script:Diag.LogonType) { & $add ('type=' + $script:Diag.LogonType) $true }
    if ($script:Diag.Preflight) { & $add ('preflight ' + $script:Diag.Preflight) $true }
    if ($script:Diag.Token) { & $add ('tok ' + $script:Diag.Token) $false }
    return (Format-RiseAcceptanceDiagnose -Parts $parts.ToArray() -MaxLength 300)
}

# De staat van de kanarie wegschrijven (state\enforcement.json), alleen met -RecordState. De opstarttijd is die van Windows; kent het script haar niet, dan staat er 1970 (de probe wacht dan eeuwig: niet bewezen).
# Een fout bij het schrijven stopt de kanarie niet: ze staat in het logboek.
function Save-CanaryState {
    param($P, [string] $State, [int] $Attempts = 0, $BlockedAfter = $null, [AllowNull()][string] $RepairedBy = $null, [string] $Diagnose = '')
    if (-not [bool] $script:CanaryState['Recording']) { return }
    try {
        $boot = $script:CanaryState['Boot']
        if ($null -eq $boot) { $boot = [datetime]::SpecifyKind([datetime] '1970-01-01T00:00:00', 'Utc') }
        $record = New-RiseEnforcementState -Phase $Phase -State $State -BootTime ([datetime] $boot) -StartedTime ([datetime] $script:CanaryState['Started']) -Time ([datetime] (& $P['Now'])) -Attempts $Attempts -BlockedAfterSeconds $BlockedAfter -RepairedBy $RepairedBy -Ladder @($script:CanaryState['Ladder'].ToArray()) -Diagnose $Diagnose
        & $P['StateWriter'] $record
    }
    catch {
        Write-RiseLog -Message ('de staat is niet geschreven: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)) -Level ERROR
    }
}

# Een venster van de kanarie: elke Every seconden een poging (cmd.exe /c exit 42 als de student), tot de eerste blokkade of tot Seconds voorbij zijn. Context houdt de gemeenschappelijke gegevens vast (de haken,
# het account, de teller en de lijst met pogingen). Geeft $true bij een blokkade.
function Invoke-CanaryWindow {
    param($Context, [double] $Seconds, [int] $Every)
    $P = $Context.P
    $deadline = ([datetime] (& $P['Now'])).AddSeconds($Seconds)
    while ($true) {
        $Context.Number++
        $number = [int] $Context.Number
        $attemptStart = [datetime] (& $P['Now'])
        $service = ''
        try { $service = [string] (& $P['ServiceStatus'] 'AppIDSvc') } catch { $service = '' }
        $run = Invoke-Attempt -Attempt $Context.Attempt -LaunchName ('rise-acc-' + $Context.Token + '-c' + $number) -User $Context.User -Password $Context.Logon -Token $Context.Token -P $P -Sid $Context.Sid
        $outcome = Resolve-RiseAttemptOutcome -Attempt $Context.Attempt -Run $run -Evidence $null
        $sinceBoot = $null
        if ($null -ne $Context.BootTime) { $sinceBoot = ($attemptStart - [datetime] $Context.BootTime).TotalSeconds }
        $sinceApply = $null
        if ($null -ne $Context.ApplyTime) { $sinceApply = ($attemptStart - [datetime] $Context.ApplyTime).TotalSeconds }
        $startText = Get-RiseStartText -Run $run
        [void] $Context.Records.Add([pscustomobject]@{ N = $number; Outcome = $outcome; After = ($attemptStart - [datetime] $Context.Began).TotalSeconds; SinceBoot = $sinceBoot; SinceApply = $sinceApply; Service = $service; Code = $startText })
        $entry = Format-RiseCanaryEntry -SinceBoot $sinceBoot -Outcome $outcome -Service $service
        Write-RiseLog -Level ATT -At $attemptStart -Message ('canary n=' + $number + ' ' + $outcome + ' sb=' + $(if ($null -ne $sinceBoot) { [string] ([int] [Math]::Round($sinceBoot)) } else { '-' }) + ' sa=' + $(if ($null -ne $sinceApply) { [string] ([int] [Math]::Round($sinceApply)) } else { '-' }) + ' svc=' + $(if ($service) { $service } else { '?' }) + ' s=' + $startText + ' r=' + (Format-RiseExitCode -Code $run.LastResult) + ' t=' + $entry)
        if ($outcome -ceq 'blocked') { return $true }
        $next = $attemptStart.AddSeconds($Every)
        if ($next -gt $deadline) { return $false }
        $wait = ($next - [datetime] (& $P['Now'])).TotalSeconds
        if ($wait -gt 0) { & $P['Sleep'] $wait }
    }
}

# De kanarie (-Canary): elke IntervalSeconds seconden start het script cmd.exe /c exit 42 als de tijdelijke student (AppLocker weigert dat statisch voor een student), tot de eerste blokkade (een foutcode van beleid, meestal
# 1260) of tot MaxMinutes minuten voorbij zijn. Per poging staan de seconden sinds de opstart van Windows en sinds de stap apply-profile (first-boot.json) en de staat van AppIDSvc in de tijdlijn. Het resultaat is een korte
# JSON-regel (canary-result.schema.json). De kanarie leest geen AppLocker-beleid en andere logboeken: hij waarneemt alleen, om het moment te vinden waarop AppLocker begint te beoordelen.
function Invoke-Canary {
    param($P, $TokenProvider, $PasswordProvider)
    $recording = [bool] $RecordState
    if ($recording) {
        # Op de bouw-VM en voor een geslaagde eerste start is er niets te bewijzen: niets doen en niets schrijven (geen logboek, geen staat, geen account).
        $skip = ''
        try { if ([bool] (& $P['BuildMarker'])) { $skip = 'build-vm' } } catch { $skip = '' }
        if (-not $skip -and $Phase -ceq 'boot') {
            $firstBootResult = ''
            try { $firstBootResult = [string] (& $P['FirstBootResult']) } catch { $firstBootResult = '' }
            if ($firstBootResult -cne 'success') { $skip = 'first-boot-incomplete' }
        }
        if ($skip) {
            return (ConvertTo-RiseCanaryResult -Setup $skip -Attempts $null -Interval $IntervalSeconds -MaxMinutes $MaxMinutes -Cleanup $true -Time (& $P['Now']) -Diagnose ('overgeslagen: ' + $skip))
        }
        Start-RiseLog -Name 'boot-canary' -Fresh -MaxBytes 40000
    }
    else {
        Start-RiseLog -Name 'canary' -Fresh -MaxBytes 12000
    }
    Write-RiseLog -Message ('kanarie: elke ' + $IntervalSeconds + ' seconden cmd.exe /c exit 42 als de student, tot de eerste blokkade of ' + $MaxMinutes + ' minuten' + $(if ($Ladder) { '; zonder blokkade de herstelladder (' + ((Get-RiseAppLockerLadder) -join ', ') + ')' } else { '' }) + $(if ($recording) { '; de uitkomst komt in state\enforcement.json (fase ' + $Phase + ')' } else { '' }))
    # De staat voor deze opstart (alleen met -RecordState): eerst running, daarna de uitkomst. De opstarttijd is de ijkwaarde: de probe vergelijkt haar met die van nu. Een account van een eerdere kanarie die halverwege
    # stopte (de VM viel uit) ruimt het script eerst op.
    $script:CanaryState = @{ Recording = $recording; Started = [datetime] (& $P['Now']); Boot = $null; Ladder = (New-Object System.Collections.Generic.List[object]) }
    $bootTime = $null
    try { $bootTime = & $P['BootTime'] } catch { $bootTime = $null }
    $script:CanaryState['Boot'] = $bootTime
    if ($recording) {
        try { Write-RiseLog -Message ('resten van een eerdere kanarie opgeruimd: ' + [string] (& $P['LeftoverCleanup'])) }
        catch { Write-RiseLog -Message ('resten van een eerdere kanarie niet opgeruimd: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)) -Level WARN }
        Save-CanaryState -P $P -State 'running'
    }
    $launcherState = $null
    try {
        $launcherState = & $P['LauncherCheck']
    }
    catch {
        $launcherState = [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = ('check-failed: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 140)) }
    }
    $launcherDetail = [string] (Get-RiseAnyProperty $launcherState @('Detail'))
    $script:Diag.Launcher = $launcherDetail
    if ($null -eq $launcherState -or -not [bool] (Get-RiseAnyProperty $launcherState @('Available'))) {
        Write-RiseLog -Message ('de launcher is niet bruikbaar: ' + $launcherDetail) -Level ERROR
        Save-CanaryState -P $P -State 'error' -Diagnose (Get-CanaryDiagnose)
        Stop-RiseLog
        return (ConvertTo-RiseCanaryResult -Setup 'launcher-unavailable' -Attempts $null -Interval $IntervalSeconds -MaxMinutes $MaxMinutes -Cleanup $true -Time (& $P['Now']) -Diagnose (Get-CanaryDiagnose))
    }
    Write-RiseLog -Message ('de launcher is bruikbaar: ' + $launcherDetail)
    $token = [string] (& $TokenProvider)
    $userPrefix = 'rise-acc-'
    if ($recording) { $userPrefix = 'rise-boot-' }
    $userName = $userPrefix + $token
    $work = Join-Path (Get-RisePath -Name State) ('acceptance-' + $token)
    $setup = 'ok'
    $createdUser = $false
    $sid = $null
    $step = 'start'
    $records = New-Object System.Collections.Generic.List[object]
    $applyTime = $null
    $blocked = $false
    try {
        $step = 'precondition'
        if (-not [bool] (& $P['IsElevated'])) { throw 'not-elevated' }
        $logonSecret = [string] (& $PasswordProvider)
        Add-RiseRedaction -Secret $logonSecret

        $step = 'create-user'
        & $P['CreateUser'] $userName $logonSecret
        $createdUser = $true
        $sid = [string] (& $P['UserSid'] $userName)
        Write-RiseLog -Message ('tijdelijke gebruiker ' + $userName + ' gemaakt')

        $step = 'profile'
        [void] (Invoke-Preflight -P $P -UserName $userName -Password $logonSecret -Token $token -Sid $sid)

        $step = 'canary'
        try { $applyTime = & $P['ApplyTime'] } catch { $applyTime = $null }
        Write-RiseLog -Message ('Windows startte op ' + $(if ($null -ne $bootTime) { Format-RiseTime -Time ([datetime] $bootTime) } else { '(onbekend)' }) + '; apply-profile op ' + $(if ($null -ne $applyTime) { Format-RiseTime -Time ([datetime] $applyTime) } else { '(onbekend)' }))
        $canaryAttempt = [pscustomobject]@{ Id = 'canary'; Kind = 'exec'; Program = (Join-Path (Join-Path $env:SystemRoot 'System32') 'cmd.exe'); Arguments = '/c exit 42'; ExpectedExit = 42; Expect = 'blocked'; Target = $null; Plant = $null; Effect = $null; RefusalExit = @(); Absent = $false; Match = 'cmd.exe'; Layers = @('applocker'); Seconds = 10; Members = $null; Group = '' }
        $began = & $P['Now']
        $context = @{ P = $P; Attempt = $canaryAttempt; Token = $token; User = $userName; Logon = $logonSecret; Sid = $sid; Number = 0; Records = $records; Began = $began; BootTime = $bootTime; ApplyTime = $applyTime }
        # Met -Ladder eerst de omgezette bestanden van AppLocker bekijken. Ontbreken ze of zijn ze ouder dan het moment waarop het beleid is gezet, dan is het beleid in deze opstart niet omgezet en handhaaft AppLocker niet: [GEMETEN op een trage
        # VM van 2026.12.6] de eerste blokkade kwam pas op +414 s, na de omzetting op +409 s. Een venster van MaxMinutes minuten wachten helpt dan niet; het script doet een enkele poging (die staat in de tijdlijn) en gaat meteen de ladder in.
        # Zijn de bestanden nieuw of niet te lezen (unknown), dan blijft het venster zoals het was.
        $windowSeconds = $MaxMinutes * 60
        $immediateLadder = $false
        if ($Ladder) {
            $artifacts = $null
            try { $artifacts = & $P['AppLockerArtifacts'] }
            catch { Write-RiseLog -Message ('de omgezette bestanden van AppLocker zijn niet te lezen: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 120)) -Level WARN }
            $artifactState = [string] (Get-RiseAnyProperty $artifacts @('State'))
            if (-not $artifactState) { $artifactState = 'unknown' }
            $artifactSince = Get-RiseAnyProperty $artifacts @('Since')
            Write-RiseLog -Message ('omgezette bestanden van AppLocker: ' + $artifactState + ' (' + (ConvertTo-RiseAscii -Text ([string] (Get-RiseAnyProperty $artifacts @('Detail'))) -MaxLength 160) + ')' + $(if ($null -ne $artifactSince) { '; vergeleken met ' + (Format-RiseTime -Time ([datetime] $artifactSince)) } else { '' }))
            if ($artifactState -ceq 'missing' -or $artifactState -ceq 'stale') {
                $immediateLadder = $true
                $windowSeconds = 0
            }
        }
        $blocked = [bool] (Invoke-CanaryWindow -Context $context -Seconds $windowSeconds -Every $IntervalSeconds)
        if (-not $blocked -and $Ladder) {
            # Geen blokkade binnen de tijd: de herstelladder (dezelfde stappen als de ladder van de pipeline), elke stap gevolgd door een korte kanarie met hetzelfde account. Is AppIDSvc gestopt, dan eerst starten.
            $ladderSteps = New-Object System.Collections.Generic.List[string]
            $serviceNow = ''
            try { $serviceNow = [string] (& $P['ServiceStatus'] 'AppIDSvc') } catch { $serviceNow = '' }
            if ($serviceNow -cne 'Running') { [void] $ladderSteps.Add('start-service') }
            foreach ($ladderName in @(Get-RiseAppLockerLadder)) { [void] $ladderSteps.Add([string] $ladderName) }
            Write-RiseLog -Message $(if ($immediateLadder) { 'geen blokkade bij de eerste poging en de omgezette bestanden van AppLocker zijn niet nieuw; meteen de herstelladder (geen venster van ' + $MaxMinutes + ' minuten): ' + ($ladderSteps -join ', ') } else { 'geen blokkade na ' + $MaxMinutes + ' minuten; de herstelladder: ' + ($ladderSteps -join ', ') }) -Level WARN
            foreach ($ladderStep in $ladderSteps) {
                $repair = $null
                try { $repair = & $P['Repair'] $ladderStep }
                catch { $repair = [pscustomobject]@{ Step = $ladderStep; Ok = $false; Detail = ('fout: ' + (ConvertTo-RiseAscii -Text ([string] $_.Exception.Message) -MaxLength 100)) } }
                $repairOk = [bool] (Get-RisePropertyValue $repair 'Ok')
                $repairDetail = [string] (Get-RisePropertyValue $repair 'Detail')
                [void] $script:CanaryState['Ladder'].Add([pscustomobject]@{ step = $ladderStep; ok = $repairOk; after = (([datetime] (& $P['Now'])) - [datetime] $began).TotalSeconds; detail = $repairDetail })
                Write-RiseLog -Message ('herstelstap ' + $ladderStep + ': ' + $(if ($repairOk) { 'ok' } else { 'mislukt' }) + ' (' + $repairDetail + ')') -Level $(if ($repairOk) { 'INFO' } else { 'WARN' })
                Save-CanaryState -P $P -State 'running' -Attempts $records.Count
                # Na een herstart van de service die echt gebeurde 150 seconden wachten en na gpupdate tot de service 140 seconden draait (een melding van het groepsbeleid wacht tot de eerste omzetting van de service, ongeveer 120
                # seconden na haar start; gemeten), na een stap die niets deed maar kort.
                $serviceAge = $null
                try { $serviceAge = & $P['ServiceAge'] } catch { $serviceAge = $null }
                $ladderWindow = Get-RiseAppLockerStepWait -Step $ladderStep -Ok $repairOk -ServiceAgeSeconds $serviceAge -StepWaitSeconds 60
                Write-RiseLog -Message ('wachttijd na herstelstap ' + $ladderStep + ': ' + [string] ([int] $ladderWindow) + ' seconden (de service draait ' + $(if ($null -ne $serviceAge) { [string] ([int] [Math]::Round([double] $serviceAge)) + ' seconden' } else { 'onbekend' }) + ')')
                $blocked = [bool] (Invoke-CanaryWindow -Context $context -Seconds $ladderWindow -Every 15)
                if ($blocked) { break }
            }
        }
    }
    catch {
        $message = ('' + $_.Exception.Message)
        $setup = 'unexpected-error'
        if (Test-RiseMatch $message '\A[a-z0-9-]{1,48}\z') { $setup = $message }
        Write-RiseLog -Message ('stap ' + $step + ' mislukt: ' + $message) -Level ERROR
    }
    $cleanup = Invoke-Cleanup -P $P -UserName $userName -Sid $sid -CreatedUser $createdUser -Token $token -Work $work -Attempts @()
    Write-RiseLog -Keep -Message ('opruimen: ' + $cleanup)
    # De uitkomst voor deze opstart: blocked (een blokkade, ook na een herstelstap: dan staat die stap in repairedBy), never (geen blokkade: alle pogingen draaiden) of error (de kanarie kon niet starten).
    $firstBlocked = $null
    foreach ($record in @($records.ToArray())) { if ($null -eq $firstBlocked -and ([string] $record.Outcome) -ceq 'blocked') { $firstBlocked = $record } }
    $allowedCount = @($records.ToArray() | Where-Object { ([string] $_.Outcome) -ceq 'allowed' }).Count
    $finalState = 'error'
    if ($setup -ceq 'ok') {
        if ($null -ne $firstBlocked) { $finalState = 'blocked' }
        elseif ($allowedCount -gt 0) { $finalState = 'never' }
    }
    $repairedBy = $null
    if ($finalState -ceq 'blocked' -and $script:CanaryState['Ladder'].Count -gt 0) { $repairedBy = [string] $script:CanaryState['Ladder'][$script:CanaryState['Ladder'].Count - 1].step }
    $blockedAfter = $null
    if ($null -ne $firstBlocked -and $null -ne $firstBlocked.SinceBoot) { $blockedAfter = [double] $firstBlocked.SinceBoot }
    Write-RiseLog -Keep -Message ('uitkomst: ' + $finalState + $(if ($null -ne $blockedAfter) { ' ' + [string] ([int] [Math]::Round($blockedAfter)) + ' seconden na het opstarten' } else { '' }) + $(if ($repairedBy) { '; hersteld door ' + $repairedBy } else { '' }))
    Save-CanaryState -P $P -State $finalState -Attempts $records.Count -BlockedAfter $blockedAfter -RepairedBy $repairedBy -Diagnose (Get-CanaryDiagnose)
    Stop-RiseLog
    return (ConvertTo-RiseCanaryResult -Setup $setup -Attempts $records.ToArray() -BootTime $bootTime -ApplyTime $applyTime -Interval $IntervalSeconds -MaxMinutes $MaxMinutes -Cleanup $cleanup -Time (& $P['Now']) -Diagnose (Get-CanaryDiagnose))
}

$json = Invoke-Acceptance
if ($null -ne $json) {
    Write-Output $json
}
else {
    foreach ($line in $script:Lines) { Write-Output $line }
}
exit 0
