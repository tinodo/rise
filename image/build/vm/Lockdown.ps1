[CmdletBinding()]
param(
    [switch] $Apply,
    [switch] $Plan,
    [string] $Root = 'C:\RISE',
    [string] $StagingRoot = 'C:\RISE-build',
    [string] $DataPath,
    [string] $WindowsDirectory = $env:WINDIR,
    [string[]] $TempDirectory,
    [hashtable] $Provider
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# De laatste stap van de build, vlak voor sysprep. Het haalt ingebouwde apps weg (uit de provisioning en per gebruiker),
# deinstalleert OneDrive, zet WebClient en enkele Windows-onderdelen uit, controleert dat de opdrachtregel van
# procescreatie niet in het logboek komt, neemt iedereen behalve beheerders het recht af om de VM af te sluiten
# (secedit), ruimt op en verwijdert als allerlaatste C:\RISE-build. Wat er gebeurt,
# staat in image\policy\lockdown.json (elk punt met reden, bron en bewijsstatus). Uitleg: image\policy\lockdown.md.
#
# Er komt GEEN herstart. WinRM, de Azure-agent en C:\Windows\Temp blijven ongemoeid: Image Builder heeft ze nodig
# tot sysprep. Elke fout laat het script falen, ook als andere punten wel slaagden; de uitvoer noemt alle fouten.
#
# Modus: -Plan toont wat het zou doen en verandert niets. -Apply voert uit. Image Builder start dit script ZONDER
# parameters. Zonder -Apply en -Plan kiest het script daarom zelf: staat C:\RISE-build\policy\lockdown.json er en is
# geen -DataPath opgegeven, dan voert het uit; anders is het plan-modus. Uitvoeren eist altijd beheerdersrechten en
# C:\RISE\build-info.json (dat schrijft Install-Payload.ps1), zodat het op een werkplek nooit iets doet.
#
# -Root, -StagingRoot, -WindowsDirectory, -TempDirectory en -Provider verleggen de machine voor de tests. Een
# provider is een scriptblock dat een stuk van de machine vervangt; een onbekende naam is een fout.

function Write-RiseLine {
    param([string] $Text)
    Write-Output $Text
}

# Foutmeldingen van Windows hebben soms regeleinden; in de uitvoer wil ik een regel.
function Get-LockdownErrorText {
    param($ErrorRecord)
    $text = [string] $ErrorRecord.Exception.Message
    return (($text -replace '\s+', ' ').Trim())
}

$script:EvidenceValues = @('BRON', 'AFGELEID', 'ANECDOTE', 'AANNAME')

# --- De machine ------------------------------------------------------------------------------------------------

function Invoke-LockdownNative {
    param([string] $FilePath, [string[]] $Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @Arguments 2>&1 | ForEach-Object { [string] $_ })
        $exitCode = [int] $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

# Laadt de Default-hive, zoekt de waarde, verwijdert hem desgevraagd en laadt de hive weer. reg.exe houdt de
# PowerShell-provider buiten de hive, zodat het ontladen lukt.
function Invoke-LockdownDefaultHive {
    param([string] $Hive, [string] $Key, [string] $Name, [bool] $Remove)
    $mount = 'HKU\RiseLockdownDefault'
    $load = Invoke-LockdownNative -FilePath 'reg.exe' -Arguments @('load', $mount, $Hive)
    if ($load.ExitCode -ne 0) {
        throw ('reg load van ' + $Hive + ' mislukte (exitcode ' + $load.ExitCode + ').')
    }
    $present = $false
    $failure = $null
    $unloaded = $false
    try {
        $path = $mount + '\' + $Key
        $query = Invoke-LockdownNative -FilePath 'reg.exe' -Arguments @('query', $path, '/v', $Name)
        $present = ($query.ExitCode -eq 0)
        if ($present -and $Remove) {
            $delete = Invoke-LockdownNative -FilePath 'reg.exe' -Arguments @('delete', $path, '/v', $Name, '/f')
            if ($delete.ExitCode -ne 0) {
                throw ('reg delete mislukte (exitcode ' + $delete.ExitCode + ').')
            }
        }
    }
    catch {
        $failure = Get-LockdownErrorText $_
    }
    finally {
        [System.GC]::Collect()
        [System.GC]::WaitForPendingFinalizers()
        for ($attempt = 1; $attempt -le 5 -and -not $unloaded; $attempt++) {
            $unload = Invoke-LockdownNative -FilePath 'reg.exe' -Arguments @('unload', $mount)
            if ($unload.ExitCode -eq 0) {
                $unloaded = $true
            }
            else {
                Start-Sleep -Seconds 1
            }
        }
    }
    if (-not $unloaded) {
        throw 'reg unload van de Default-hive mislukte; de hive blijft geladen.'
    }
    if ($null -ne $failure) {
        throw $failure
    }
    return $present
}

# Zet de rechten van een map: erfelijkheid uit, alleen SYSTEM en beheerders (volledig). Zoals Set-RiseDirectoryAcl in
# Install-Payload.ps1. SetAccessControl schrijft alleen de lijst met toegangsregels; Set-Acl vraagt ook het recht voor het
# auditlogboek.
function Set-LockdownDirectoryAcl {
    param([string] $Path)
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $propagation = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($text in 'S-1-5-18', 'S-1-5-32-544') {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($text)
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, $propagation, $allow)))
    }
    (New-Object System.IO.DirectoryInfo($Path)).SetAccessControl($acl)
}

# Leest wie toegang heeft: of de erfelijkheid uit staat en de SID's met een toestemming, op volgorde.
function Get-LockdownDirectoryAccess {
    param([string] $Path)
    $acl = (New-Object System.IO.DirectoryInfo($Path)).GetAccessControl()
    $sids = New-Object System.Collections.Generic.List[string]
    foreach ($rule in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Allow -and -not $sids.Contains([string] $rule.IdentityReference.Value)) {
            $sids.Add([string] $rule.IdentityReference.Value)
        }
    }
    $sorted = $sids.ToArray()
    [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
    return [pscustomobject]@{ Protected = [bool] $acl.AreAccessRulesProtected; Sids = $sorted }
}

# Leest het deel [Privilege Rights] van een export van secedit ('SeNaam = *S-1-5-32-544,*S-1-5-32-545'). Het geeft een
# hashtable van recht naar een lijst met accounts, zoals ze in de export staan. Andere delen worden genegeerd.
function ConvertFrom-LockdownRightsInf {
    param([string] $Text)
    $rights = @{}
    $inSection = $false
    foreach ($line in ($Text -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -eq 0 -or $trimmed.StartsWith(';')) { continue }
        if ($trimmed.StartsWith('[')) {
            $inSection = ($trimmed -ieq '[Privilege Rights]')
            continue
        }
        if (-not $inSection) { continue }
        $separator = $trimmed.IndexOf('=')
        if ($separator -lt 1) {
            throw ('een regel in [Privilege Rights] heeft niet de vorm Naam = waarde: ' + $trimmed)
        }
        $name = $trimmed.Substring(0, $separator).Trim()
        if ($name -cnotmatch '^Se[A-Za-z]{3,60}$') {
            throw ('ongeldige naam van een recht in de export van secedit: ' + $name)
        }
        $accounts = New-Object System.Collections.ArrayList
        foreach ($part in $trimmed.Substring($separator + 1).Split(',')) {
            $value = $part.Trim()
            if ($value.Length -gt 0) { [void] $accounts.Add($value) }
        }
        $rights[$name] = [string[]] $accounts.ToArray()
    }
    return $rights
}

# Maakt het beveiligingssjabloon dat secedit /configure leest. Alleen de rechten in $Rights staan erin, dus alleen die
# veranderen. De namen en SID's zijn gecontroleerd: er kan geen extra regel of sectie in het sjabloon komen.
function ConvertTo-LockdownRightsInf {
    param([hashtable] $Rights)
    $names = [string[]] @($Rights.Keys)
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    $lines = New-Object System.Collections.ArrayList
    foreach ($header in '[Unicode]', 'Unicode=yes', '[Version]', 'signature="$CHICAGO$"', 'Revision=1', '[Privilege Rights]') {
        [void] $lines.Add($header)
    }
    foreach ($name in $names) {
        if ($name -cnotmatch '^Se[A-Za-z]{3,60}$') { throw ('ongeldige naam van een recht: ' + $name) }
        $accounts = @($Rights[$name] | ForEach-Object { [string] $_ })
        foreach ($account in $accounts) {
            if ($account -cnotmatch '^\*S-1-[0-9]+(-[0-9]+)+$') { throw ('ongeldige SID voor ' + $name + ': ' + $account) }
        }
        [void] $lines.Add($name + ' = ' + ($accounts -join ','))
    }
    return (($lines.ToArray() -join "`r`n") + "`r`n")
}

# Zelfde lijst met accounts, ongeacht volgorde en hoofdletters.
function Test-LockdownSameSet {
    param([string[]] $Left, [string[]] $Right)
    $a = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Left) { [void] $a.Add($item) }
    $b = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Right) { [void] $b.Add($item) }
    return $a.SetEquals($b)
}

$script:DefaultSecedit = {
    param([string[]] $Arguments)
    return (Invoke-LockdownNative -FilePath 'secedit.exe' -Arguments $Arguments)
}

# De huidige gebruikersrechten (alleen lezen): secedit /export schrijft ze naar een tijdelijke map en die gaat daarna weg.
# $Secedit vervangt secedit.exe in de tests.
function Get-LockdownUserRights {
    param([scriptblock] $Secedit = $script:DefaultSecedit)
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-secedit-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    try {
        $inf = Join-Path $directory 'export.inf'
        $run = & $Secedit @('/export', '/cfg', $inf, '/areas', 'user_rights', '/log', (Join-Path $directory 'export.log'), '/quiet')
        if ([int] $run.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $inf -PathType Leaf)) {
            throw ('secedit /export mislukte (exitcode ' + $run.ExitCode + '): ' + ((@($run.Output) -join ' ').Trim()))
        }
        return (ConvertFrom-LockdownRightsInf -Text ([System.IO.File]::ReadAllText($inf)))
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Zet de rechten in $Rights met secedit /configure en een nieuwe, tijdelijke database. Zo is de database zonder andere
# instellingen en verandert niets anders dan wat in het sjabloon staat. De sjabloon is UTF-16 met BOM, zoals de exports
# van secedit zelf.
function Set-LockdownUserRights {
    param([hashtable] $Rights, [scriptblock] $Secedit = $script:DefaultSecedit)
    $text = ConvertTo-LockdownRightsInf -Rights $Rights
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-secedit-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    try {
        $inf = Join-Path $directory 'rights.inf'
        $log = Join-Path $directory 'rights.log'
        [System.IO.File]::WriteAllText($inf, $text, [System.Text.Encoding]::Unicode)
        $run = & $Secedit @('/configure', '/db', (Join-Path $directory 'rights.sdb'), '/cfg', $inf, '/areas', 'user_rights', '/log', $log, '/quiet')
        if ([int] $run.ExitCode -ne 0) {
            $detail = ''
            if (Test-Path -LiteralPath $log -PathType Leaf) {
                $detail = ' ' + ((@(Get-Content -LiteralPath $log -Tail 5 -ErrorAction SilentlyContinue) -join ' ').Trim())
            }
            throw ('secedit /configure mislukte (exitcode ' + $run.ExitCode + '): ' + ((@($run.Output) -join ' ').Trim()) + $detail)
        }
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Alles wat de machine leest of verandert zit in een provider. De tests vervangen ze allemaal.
function New-LockdownProvider {
    $provider = @{}

    $provider.IsElevated = {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
        return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    $provider.GetProvisionedApps = {
        foreach ($package in @(Get-AppxProvisionedPackage -Online -ErrorAction Stop)) {
            [pscustomobject]@{ Name = [string] $package.DisplayName; PackageName = [string] $package.PackageName }
        }
    }
    $provider.RemoveProvisionedApp = {
        param([string] $PackageName)
        $null = Remove-AppxProvisionedPackage -Online -PackageName $PackageName -ErrorAction Stop
    }
    $provider.GetInstalledApps = {
        foreach ($package in @(Get-AppxPackage -AllUsers -ErrorAction Stop)) {
            [pscustomobject]@{
                Name = [string] $package.Name
                PackageFullName = [string] $package.PackageFullName
                NonRemovable = [bool] $package.NonRemovable
                IsFramework = [bool] $package.IsFramework
            }
        }
    }
    $provider.RemoveInstalledApp = {
        param([string] $PackageFullName)
        Remove-AppxPackage -Package $PackageFullName -AllUsers -ErrorAction Stop
    }

    $provider.RunProgram = {
        param([string] $Path, [string] $Arguments)
        $process = Start-Process -FilePath $Path -ArgumentList $Arguments -PassThru -WindowStyle Hidden
        if (-not $process.WaitForExit(600000)) {
            try { $process.Kill() } catch { Write-Verbose 'Het proces was al weg.' }
            throw ($Path + ' draaide langer dan 10 minuten en is gestopt.')
        }
        return [int] $process.ExitCode
    }
    $provider.TestDefaultUserValue = {
        param([string] $Hive, [string] $Key, [string] $Name)
        return [bool] (Invoke-LockdownDefaultHive -Hive $Hive -Key $Key -Name $Name -Remove $false)
    }
    $provider.RemoveDefaultUserValue = {
        param([string] $Hive, [string] $Key, [string] $Name)
        $null = Invoke-LockdownDefaultHive -Hive $Hive -Key $Key -Name $Name -Remove $true
    }
    $provider.ProtectDirectory = {
        param([string] $Path)
        Set-LockdownDirectoryAcl -Path $Path
    }
    $provider.GetDirectoryAccess = {
        param([string] $Path)
        return (Get-LockdownDirectoryAccess -Path $Path)
    }
    $provider.GetUserRights = {
        return (Get-LockdownUserRights)
    }
    $provider.SetUserRights = {
        param([hashtable] $Rights)
        Set-LockdownUserRights -Rights $Rights
    }

    $provider.GetService = {
        param([string] $Name)
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { return $null }
        return [pscustomobject]@{ Status = [string] $service.Status; StartType = [string] $service.StartType }
    }
    $provider.DisableService = {
        param([string] $Name)
        Set-Service -Name $Name -StartupType Disabled -ErrorAction Stop
        $service = Get-Service -Name $Name -ErrorAction Stop
        if ([string] $service.Status -eq 'Stopped') { return $true }
        try {
            Stop-Service -Name $Name -Force -ErrorAction Stop
            return $true
        }
        catch {
            return $false
        }
    }

    # Geplande taken (Get-ScheduledTask en Disable-ScheduledTask): Path is het pad met een slotbackslash, Name de naam van de taak.
    $provider.GetScheduledTasks = {
        foreach ($task in @(Get-ScheduledTask -ErrorAction Stop)) {
            [pscustomobject]@{ Path = [string] $task.TaskPath; Name = [string] $task.TaskName; State = [string] $task.State }
        }
    }
    $provider.DisableScheduledTask = {
        param([string] $Path, [string] $Name)
        $null = Disable-ScheduledTask -TaskPath $Path -TaskName $Name -ErrorAction Stop
        $after = Get-ScheduledTask -TaskPath $Path -TaskName $Name -ErrorAction Stop
        return [string] $after.State
    }

    $provider.GetFeatures = {
        foreach ($feature in @(Get-WindowsOptionalFeature -Online -ErrorAction Stop)) {
            [pscustomobject]@{ Name = [string] $feature.FeatureName; State = [string] $feature.State }
        }
    }
    $provider.DisableFeature = {
        param([string] $Name)
        $result = Disable-WindowsOptionalFeature -Online -FeatureName $Name -NoRestart -ErrorAction Stop
        return [bool] $result.RestartNeeded
    }
    $provider.GetCapabilities = {
        foreach ($capability in @(Get-WindowsCapability -Online -ErrorAction Stop)) {
            [pscustomobject]@{ Name = [string] $capability.Name; State = [string] $capability.State }
        }
    }
    $provider.RemoveCapability = {
        param([string] $Name)
        $result = Remove-WindowsCapability -Online -Name $Name -ErrorAction Stop
        return [bool] $result.RestartNeeded
    }

    $provider.GetRegistryValue = {
        param([string] $Key, [string] $Name)
        $subKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($Key)
        if ($null -eq $subKey) { return $null }
        try { return $subKey.GetValue($Name, $null) }
        finally { $subKey.Close() }
    }

    $provider.ClearEventLog = {
        param([string] $Name)
        try {
            $configuration = New-Object System.Diagnostics.Eventing.Reader.EventLogConfiguration($Name)
            $configuration.Dispose()
        }
        catch {
            $inner = $_.Exception
            while ($null -ne $inner) {
                if ($inner -is [System.Diagnostics.Eventing.Reader.EventLogNotFoundException]) { return 'absent' }
                $inner = $inner.InnerException
            }
            throw
        }
        $session = New-Object System.Diagnostics.Eventing.Reader.EventLogSession
        try { $session.ClearLog($Name) }
        finally { $session.Dispose() }
        return 'cleared'
    }

    $provider.Sleep = {
        param([int] $Seconds)
        Start-Sleep -Seconds $Seconds
    }

    return $provider
}

# --- De gegevens -----------------------------------------------------------------------------------------------

function Get-LockdownSha256 {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Bytes)
    }
    finally {
        $sha.Dispose()
    }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Assert-LockdownField {
    param($Item, [string] $Field, [string] $Where)
    $property = $Item.PSObject.Properties[$Field]
    if ($null -eq $property -or [string]::IsNullOrWhiteSpace([string] $property.Value)) {
        throw ('Het gegevensbestand is ongeldig: ' + $Where + ' mist ' + $Field + '.')
    }
}

function Assert-LockdownItem {
    param($Item, [string] $Where, [string] $NameField = 'name')
    Assert-LockdownField -Item $Item -Field $NameField -Where $Where
    Assert-LockdownField -Item $Item -Field 'reason' -Where $Where
    Assert-LockdownField -Item $Item -Field 'evidence' -Where $Where
    $evidence = [string] $Item.evidence
    if ($script:EvidenceValues -cnotcontains $evidence) {
        throw ('Het gegevensbestand is ongeldig: ' + $Where + ' heeft een onbekende bewijsstatus: ' + $evidence + '.')
    }
    if ($evidence -cne 'AANNAME') {
        Assert-LockdownField -Item $Item -Field 'source' -Where $Where
    }
}

function Get-LockdownSection {
    param($Parent, [string] $Name, [string] $Where)
    $property = $Parent.PSObject.Properties[$Name]
    if ($null -eq $property) {
        throw ('Het gegevensbestand is ongeldig: ' + $Where + ' mist ' + $Name + '.')
    }
    return , $property.Value
}

function Get-LockdownItems {
    param($Parent, [string] $Name, [string] $Where)
    $value = Get-LockdownSection -Parent $Parent -Name $Name -Where $Where
    return , @($value)
}

function Test-LockdownName {
    param([string] $Name, [string] $Kind, [bool] $AllowWildcard)
    $text = $Name
    if ($AllowWildcard) { $text = $Name.Replace('*', '') }
    if ($Kind -eq 'task') {
        # Een pad met de naam van de taak: begint met een backslash, jokertekens alleen als de lijst ze toestaat.
        if (-not $Name.StartsWith('\')) { return $false }
        return ($text -match '^[A-Za-z0-9 ._\\{}-]+$' -and $text.Length -ge 3)
    }
    if ($text.Length -lt 3) { return $false }
    if ($Kind -eq 'eventlog') { return ($text -match '^[A-Za-z0-9 ._/-]+$') }
    if ($Kind -eq 'path') { return ($text -match '^[A-Za-z0-9 :._\\-]+$') }
    return ($text -match '^[A-Za-z0-9._-]+$')
}

# Controleert een paar lijsten 'remove' en 'keep': vorm van de namen, dubbele namen en overlap. Een punt dat wordt
# aangepakt en tegelijk in 'niet aanraken' staat, maakt het gegevensbestand ongeldig.
function Assert-LockdownNames {
    param($Remove, $Keep, [string] $Where, [string] $Kind, [bool] $RemoveHasWildcard = $false)
    $seen = @{}
    foreach ($item in $Keep) {
        Assert-LockdownItem -Item $item -Where ($Where + '.keep')
        if (-not (Test-LockdownName -Name ([string] $item.name) -Kind $Kind -AllowWildcard $true)) {
            throw ('Het gegevensbestand is ongeldig: ' + $Where + '.keep heeft een ongeldige naam: ' + $item.name + '.')
        }
    }
    foreach ($item in $Remove) {
        Assert-LockdownItem -Item $item -Where ($Where + '.remove')
        $name = [string] $item.name
        $optionalProperty = $item.PSObject.Properties['optional']
        if ($null -ne $optionalProperty -and $optionalProperty.Value -isnot [bool]) {
            throw ('Het gegevensbestand is ongeldig: ' + $Where + ' ' + $name + ' heeft een optional die geen true of false is.')
        }
        if (-not (Test-LockdownName -Name $name -Kind $Kind -AllowWildcard $RemoveHasWildcard)) {
            throw ('Het gegevensbestand is ongeldig: ' + $Where + ' heeft een ongeldige naam: ' + $name + '.')
        }
        $key = $name.ToLowerInvariant()
        if ($seen.ContainsKey($key)) {
            throw ('Het gegevensbestand is ongeldig: ' + $name + ' staat dubbel in ' + $Where + '.')
        }
        $seen[$key] = $true
        foreach ($kept in $Keep) {
            $keptName = [string] $kept.name
            if (($name -like $keptName) -or ($RemoveHasWildcard -and ($keptName -like $name))) {
                throw ('Het gegevensbestand is ongeldig: ' + $name + ' wordt aangepakt in ' + $Where + ' en staat in de lijst niet aanraken (' + $keptName + ').')
            }
        }
    }
}

function Assert-LockdownData {
    param($Data)
    $version = $Data.PSObject.Properties['schemaVersion']
    if ($null -eq $version -or $version.Value -ne 1) {
        throw 'Het gegevensbestand heeft een onbekende schemaVersion.'
    }

    $appx = Get-LockdownSection -Parent $Data -Name 'appx' -Where 'het bestand'
    Assert-LockdownNames -Remove (Get-LockdownItems $appx 'remove' 'appx') -Keep (Get-LockdownItems $appx 'keep' 'appx') -Where 'appx' -Kind 'appx'

    $services = Get-LockdownSection -Parent $Data -Name 'services' -Where 'het bestand'
    Assert-LockdownNames -Remove (Get-LockdownItems $services 'disable' 'services') -Keep (Get-LockdownItems $services 'keep' 'services') -Where 'services' -Kind 'service'

    # Optioneel: geplande taken (alleen de bestanden van de bouw hebben ze; een gegevensbestand zonder de sectie slaat de stap over).
    if ($null -ne $Data.PSObject.Properties['scheduledTasks']) {
        $tasks = Get-LockdownSection -Parent $Data -Name 'scheduledTasks' -Where 'het bestand'
        Assert-LockdownNames -Remove (Get-LockdownItems $tasks 'disable' 'scheduledTasks') -Keep (Get-LockdownItems $tasks 'keep' 'scheduledTasks') -Where 'scheduledTasks' -Kind 'task' -RemoveHasWildcard $true
    }

    $features = Get-LockdownSection -Parent $Data -Name 'features' -Where 'het bestand'
    Assert-LockdownNames -Remove (Get-LockdownItems $features 'disable' 'features') -Keep (Get-LockdownItems $features 'keep' 'features') -Where 'features' -Kind 'feature'

    $capabilities = Get-LockdownSection -Parent $Data -Name 'capabilities' -Where 'het bestand'
    Assert-LockdownNames -Remove (Get-LockdownItems $capabilities 'remove' 'capabilities') -Keep (Get-LockdownItems $capabilities 'keep' 'capabilities') -Where 'capabilities' -Kind 'capability'

    $eventLogs = Get-LockdownSection -Parent $Data -Name 'eventLogs' -Where 'het bestand'
    Assert-LockdownNames -Remove (Get-LockdownItems $eventLogs 'clear' 'eventLogs') -Keep (Get-LockdownItems $eventLogs 'keep' 'eventLogs') -Where 'eventLogs' -Kind 'eventlog'

    # Een tijdelijk bestand wordt alleen gewist als de naam 'rise' bevat: een patroon als * kan niet.
    $cleanup = Get-LockdownSection -Parent $Data -Name 'cleanup' -Where 'het bestand'
    $patterns = Get-LockdownItems $cleanup 'tempFilePatterns' 'cleanup'
    foreach ($item in $patterns) {
        Assert-LockdownItem -Item $item -Where 'cleanup.tempFilePatterns'
        $pattern = [string] $item.name
        if (-not (Test-LockdownName -Name $pattern -Kind 'appx' -AllowWildcard $true) -or $pattern -notlike '*rise*') {
            throw ('Het gegevensbestand is ongeldig: het patroon ' + $pattern + ' voor tijdelijke bestanden moet rise bevatten.')
        }
    }
    foreach ($item in (Get-LockdownItems $cleanup 'keep' 'cleanup')) {
        Assert-LockdownItem -Item $item -Where 'cleanup.keep'
        if (-not (Test-LockdownName -Name ([string] $item.name) -Kind 'path' -AllowWildcard $false)) {
            throw ('Het gegevensbestand is ongeldig: cleanup.keep heeft een ongeldige naam: ' + $item.name + '.')
        }
    }

    $oneDrive = Get-LockdownSection -Parent $Data -Name 'oneDrive' -Where 'het bestand'
    $uninstall = Get-LockdownSection -Parent $oneDrive -Name 'uninstall' -Where 'oneDrive'
    Assert-LockdownItem -Item $uninstall -Where 'oneDrive.uninstall' -NameField 'arguments'
    foreach ($relative in (Get-LockdownItems $uninstall 'setupPaths' 'oneDrive.uninstall')) {
        if (([string] $relative) -notmatch '^[A-Za-z0-9._-]+(\\[A-Za-z0-9._-]+)*$') {
            throw ('Het gegevensbestand is ongeldig: oneDrive.uninstall heeft een ongeldig pad: ' + $relative + '.')
        }
    }
    $defaultUser = Get-LockdownSection -Parent $oneDrive -Name 'defaultUser' -Where 'oneDrive'
    Assert-LockdownField -Item $defaultUser -Field 'hive' -Where 'oneDrive.defaultUser'
    $hivePath = [string] $defaultUser.hive
    if ($hivePath -notmatch '^[A-Za-z0-9._-]+(\\[A-Za-z0-9._-]+)*$' -or $hivePath -match '(^|\\)\.\.?(\\|$)') {
        throw ('Het gegevensbestand is ongeldig: oneDrive.defaultUser.hive is geen pad relatief aan de systeemschijf: ' + $hivePath + '.')
    }
    foreach ($value in (Get-LockdownItems $defaultUser 'runValues' 'oneDrive.defaultUser')) {
        Assert-LockdownItem -Item $value -Where 'oneDrive.defaultUser.runValues'
        Assert-LockdownField -Item $value -Field 'key' -Where 'oneDrive.defaultUser.runValues'
    }

    $audit = Get-LockdownSection -Parent $Data -Name 'audit' -Where 'het bestand'
    foreach ($check in (Get-LockdownItems $audit 'checks' 'audit')) {
        Assert-LockdownItem -Item $check -Where 'audit.checks'
        Assert-LockdownField -Item $check -Field 'key' -Where 'audit.checks'
        if ($null -eq $check.PSObject.Properties['forbiddenValue']) {
            throw 'Het gegevensbestand is ongeldig: audit.checks mist forbiddenValue.'
        }
    }
    foreach ($decision in (Get-LockdownItems $audit 'decisions' 'audit')) {
        Assert-LockdownItem -Item $decision -Where 'audit.decisions'
        Assert-LockdownField -Item $decision -Field 'decision' -Where 'audit.decisions'
    }

    $userRights = Get-LockdownSection -Parent $Data -Name 'userRights' -Where 'het bestand'
    $keepRights = Get-LockdownItems $userRights 'keep' 'userRights'
    foreach ($item in $keepRights) {
        Assert-LockdownItem -Item $item -Where 'userRights.keep'
        if ([string] $item.name -cnotmatch '^Se[A-Za-z]{3,60}$') {
            throw ('Het gegevensbestand is ongeldig: userRights.keep heeft een ongeldige naam: ' + $item.name + '.')
        }
    }
    $setRights = Get-LockdownItems $userRights 'set' 'userRights'
    if ($setRights.Count -lt 1) {
        throw 'Het gegevensbestand is ongeldig: userRights.set is leeg.'
    }
    $seenRights = @{}
    foreach ($item in $setRights) {
        Assert-LockdownItem -Item $item -Where 'userRights.set' -NameField 'right'
        $right = [string] $item.right
        if ($right -cnotmatch '^Se[A-Za-z]{3,60}$') {
            throw ('Het gegevensbestand is ongeldig: userRights.set heeft een ongeldig recht: ' + $right + '.')
        }
        if ($seenRights.ContainsKey($right.ToLowerInvariant())) {
            throw ('Het gegevensbestand is ongeldig: ' + $right + ' staat dubbel in userRights.set.')
        }
        $seenRights[$right.ToLowerInvariant()] = $true
        foreach ($kept in $keepRights) {
            if ($right -ieq [string] $kept.name) {
                throw ('Het gegevensbestand is ongeldig: ' + $right + ' wordt gezet in userRights.set en staat in de lijst niet aanraken.')
            }
        }
        $principals = Get-LockdownItems $item 'principals' 'userRights.set'
        if ($principals.Count -lt 1) {
            throw ('Het gegevensbestand is ongeldig: ' + $right + ' heeft geen principals.')
        }
        foreach ($principal in $principals) {
            if (([string] $principal) -cnotmatch '^\*S-1-[0-9]+(-[0-9]+)+$') {
                throw ('Het gegevensbestand is ongeldig: ' + $right + ' heeft een principal die geen SID met voorloop-sterretje is: ' + $principal + '.')
            }
        }
    }
}

function Read-LockdownData {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('Het gegevensbestand ontbreekt: ' + $Path + '. Geef bij een plan op een werkplek -DataPath op.')
    }
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    $bytes = [System.IO.File]::ReadAllBytes($full)
    if ($bytes.Length -gt 1MB) {
        throw 'Het gegevensbestand is groter dan 1 MB.'
    }
    $offset = 0
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $offset = 3
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes, $offset, $bytes.Length - $offset)
    try {
        $data = $text | ConvertFrom-Json
    }
    catch {
        throw ('Het gegevensbestand is geen geldige JSON: ' + $Path)
    }
    Assert-LockdownData -Data $data
    return [pscustomobject]@{ Data = $data; Sha256 = (Get-LockdownSha256 -Bytes $bytes) }
}

# --- Hulpfuncties voor de stappen ------------------------------------------------------------------------------
# Een functie die een waarde teruggeeft, schrijft nooit een regel. Een functie die regels schrijft, geeft niets terug.

function New-LockdownStep {
    param([string] $Name)
    return [ordered]@{
        name = $Name
        changed = (New-Object System.Collections.ArrayList)
        unchanged = (New-Object System.Collections.ArrayList)
        absent = (New-Object System.Collections.ArrayList)
        skipped = (New-Object System.Collections.ArrayList)
        notes = (New-Object System.Collections.ArrayList)
    }
}

function Add-LockdownFailure {
    param([hashtable] $Context, [string] $Message)
    [void] $Context.Failures.Add($Message)
    Write-RiseLine ('FOUT: ' + $Message)
}

function Assert-LockdownNoFailures {
    param([hashtable] $Context, [string] $After)
    if ($Context.Failures.Count -gt 0) {
        throw ('De lockdown is mislukt na ' + $After + ': ' + $Context.Failures.Count + ' fout(en). Zie de regels met FOUT.')
    }
}

function Read-LockdownList {
    param([hashtable] $Context, [scriptblock] $Reader, [string] $What)
    try {
        return [pscustomobject]@{ Ok = $true; Items = @(& $Reader); Error = '' }
    }
    catch {
        if ($Context.Apply) {
            throw ('Kan ' + $What + ' niet lezen: ' + (Get-LockdownErrorText $_))
        }
        return [pscustomobject]@{ Ok = $false; Items = @(); Error = (Get-LockdownErrorText $_) }
    }
}

function Find-LockdownByName {
    param([object[]] $Items, [string] $Name)
    $Items | Where-Object { [string]::Equals([string] $_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) }
}

function Get-LockdownCapabilityBase {
    param([string] $Name)
    return $Name.Split('~')[0]
}

# --- De stappen ------------------------------------------------------------------------------------------------

function Invoke-LockdownAppxPass {
    param(
        [hashtable] $Context,
        [System.Collections.IDictionary] $Step,
        [string] $Label,
        [object] $Source,
        [scriptblock] $Remover,
        [string] $RemoveProperty,
        [hashtable] $Blocked
    )
    foreach ($item in @($Context.Data.appx.remove)) {
        $name = [string] $item.name
        if ($Blocked.ContainsKey($name)) {
            Write-RiseLine ('OVERGESLAGEN: ' + $name + ' (' + $Blocked[$name] + ')')
            [void] $Step.skipped.Add([ordered]@{ name = $name; reason = [string] $Blocked[$name] })
            continue
        }
        if (-not $Source.Ok) {
            Write-RiseLine ('PLAN: ' + $Label + ': ' + $name + ' verwijderen als aanwezig (de lijst is niet gelezen)')
            continue
        }
        $found = @(Find-LockdownByName -Items $Source.Items -Name $name)
        if ($found.Count -eq 0) {
            [void] $Step.absent.Add($name)
            continue
        }
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: ' + $Label + ': ' + $name + ' verwijderen')
            continue
        }
        try {
            foreach ($package in $found) {
                $null = & $Remover ([string] $package.$RemoveProperty)
            }
            [void] $Step.changed.Add($name)
            Write-RiseLine ('OK: ' + $Label + ': ' + $name + ' verwijderd')
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ($Label + ': ' + $name + ' verwijderen mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
    # De namen die er niet zijn, staan op een regel: bijna alle namen van de lijst ontbreken op een kale Windows.
    if ($Step.absent.Count -gt 0) {
        Write-RiseLine ('AFWEZIG (' + $Label + ', ' + $Step.absent.Count + '): ' + (@($Step.absent) -join ', '))
    }
}

function Invoke-LockdownAppx {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 1: ingebouwde apps verwijderen (provisioning en alle gebruikers)'
    $provisionedStep = New-LockdownStep -Name 'appx-provisioned'
    $installedStep = New-LockdownStep -Name 'appx-installed'
    [void] $Context.Steps.Add($provisionedStep)
    [void] $Context.Steps.Add($installedStep)

    $provisioned = Read-LockdownList -Context $Context -Reader $p.GetProvisionedApps -What 'de apps in de provisioning'
    $installed = Read-LockdownList -Context $Context -Reader $p.GetInstalledApps -What 'de apps van alle gebruikers'
    if (-not $provisioned.Ok) {
        Write-RiseLine ('PLAN: de apps in de provisioning zijn niet gelezen (' + $provisioned.Error + ')')
    }
    if (-not $installed.Ok) {
        Write-RiseLine ('PLAN: de apps van alle gebruikers zijn niet gelezen (' + $installed.Error + ')')
    }

    # Een pakket dat Windows als niet te verwijderen of als raamwerk markeert, blijft staan, ook als het in de lijst staat.
    $blocked = @{}
    if ($installed.Ok) {
        foreach ($item in @($Context.Data.appx.remove)) {
            $name = [string] $item.name
            $hits = @(Find-LockdownByName -Items $installed.Items -Name $name)
            if (@($hits | Where-Object { $_.NonRemovable }).Count -gt 0) {
                $blocked[$name] = 'NonRemovable'
            }
            elseif (@($hits | Where-Object { $_.IsFramework }).Count -gt 0) {
                $blocked[$name] = 'IsFramework'
            }
        }
    }

    Invoke-LockdownAppxPass -Context $Context -Step $provisionedStep -Label 'provisioning' -Source $provisioned `
        -Remover $p.RemoveProvisionedApp -RemoveProperty 'PackageName' -Blocked $blocked
    Invoke-LockdownAppxPass -Context $Context -Step $installedStep -Label 'alle gebruikers' -Source $installed `
        -Remover $p.RemoveInstalledApp -RemoveProperty 'PackageFullName' -Blocked $blocked

    $removed = @($provisionedStep.changed) + @($installedStep.changed)
    if ($Context.Apply -and $removed.Count -gt 0) {
        $provisionedAfter = Read-LockdownList -Context $Context -Reader $p.GetProvisionedApps -What 'de apps in de provisioning'
        $installedAfter = Read-LockdownList -Context $Context -Reader $p.GetInstalledApps -What 'de apps van alle gebruikers'
        foreach ($name in @($removed | Select-Object -Unique)) {
            $left = @(Find-LockdownByName -Items $provisionedAfter.Items -Name $name) + @(Find-LockdownByName -Items $installedAfter.Items -Name $name)
            if ($left.Count -gt 0) {
                Add-LockdownFailure -Context $Context -Message ($name + ' staat na het verwijderen nog in de lijst van Windows.')
            }
        }
    }
}

function Invoke-LockdownOneDrive {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 2: OneDrive deinstalleren en de start voor nieuwe profielen voorkomen'
    $step = New-LockdownStep -Name 'onedrive'
    [void] $Context.Steps.Add($step)
    $oneDrive = $Context.Data.oneDrive

    $setup = $null
    foreach ($relative in @($oneDrive.uninstall.setupPaths)) {
        $candidate = Join-Path $Context.WindowsDirectory ([string] $relative)
        if ($null -eq $setup -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $setup = $candidate
        }
    }
    $uninstallId = 'OneDriveSetup ' + [string] $oneDrive.uninstall.arguments
    if ($null -eq $setup) {
        Write-RiseLine 'AFWEZIG: OneDriveSetup.exe (geen OneDrive om te deinstalleren)'
        [void] $step.absent.Add($uninstallId)
    }
    elseif (-not $Context.Apply) {
        Write-RiseLine ('PLAN: ' + $setup + ' ' + $oneDrive.uninstall.arguments + ' draaien')
    }
    else {
        try {
            $exitCode = [int] (& $p.RunProgram $setup ([string] $oneDrive.uninstall.arguments))
            [void] $step.changed.Add($uninstallId)
            [void] $step.notes.Add($uninstallId + ' gaf exitcode ' + $exitCode)
            if ($exitCode -ne 0) {
                Write-RiseLine ('WAARSCHUWING: ' + $setup + ' gaf exitcode ' + $exitCode + '; de betekenis van die code is niet gemeten')
            }
            else {
                Write-RiseLine ('OK: ' + $setup + ' ' + $oneDrive.uninstall.arguments + ' (exitcode 0)')
            }
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ('OneDrive deinstalleren mislukte: ' + (Get-LockdownErrorText $_))
        }
    }

    # De hive staat in het gegevensbestand relatief aan de systeemschijf (de map boven de Windows-map).
    $hive = Join-Path (([string] $Context.WindowsDirectory).TrimEnd('\') | Split-Path -Parent) ([string] $oneDrive.defaultUser.hive)
    foreach ($value in @($oneDrive.defaultUser.runValues)) {
        $key = [string] $value.key
        $name = [string] $value.name
        $id = 'Default-hive Run: ' + $name
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: ' + $name + ' uit de Run-sleutel van de Default-hive verwijderen als aanwezig')
            continue
        }
        try {
            $present = [bool] (& $p.TestDefaultUserValue $hive $key $name)
            if (-not $present) {
                Write-RiseLine ('AFWEZIG: ' + $name + ' (Run-sleutel van de Default-hive)')
                [void] $step.absent.Add($id)
                continue
            }
            $null = & $p.RemoveDefaultUserValue $hive $key $name
            if ([bool] (& $p.TestDefaultUserValue $hive $key $name)) {
                throw 'de waarde staat er na het verwijderen nog'
            }
            [void] $step.changed.Add($id)
            Write-RiseLine ('OK: ' + $name + ' uit de Run-sleutel van de Default-hive verwijderd')
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ($name + ' uit de Default-hive verwijderen mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
}

function Test-LockdownOptional {
    param($Item)
    $property = $Item.PSObject.Properties['optional']
    return ($null -ne $property -and $property.Value -eq $true)
}

# Een mislukking bij een punt met optional:true is een waarschuwing met een regel in skipped; anders is het een fout die de
# lockdown stopt.
function Add-LockdownProblem {
    param([hashtable] $Context, $Step, [string] $Name, [bool] $Optional, [string] $Message)
    if (-not $Optional) {
        Add-LockdownFailure -Context $Context -Message $Message
        return
    }
    $reason = ($Message -replace '\s+', ' ').Trim()
    if ($reason.Length -gt 190) { $reason = $reason.Substring(0, 190) }
    [void] $Step.skipped.Add([ordered]@{ name = $Name; reason = $reason })
    Write-RiseLine ('WAARSCHUWING: ' + $Message + ' (optioneel: de lockdown gaat door)')
}

function Invoke-LockdownServices {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 3: diensten uitzetten'
    $step = New-LockdownStep -Name 'services'
    [void] $Context.Steps.Add($step)
    foreach ($item in @($Context.Data.services.disable)) {
        $name = [string] $item.name
        $optional = Test-LockdownOptional -Item $item
        try {
            $service = & $p.GetService $name
        }
        catch {
            Add-LockdownProblem -Context $Context -Step $step -Name $name -Optional $optional -Message ('de dienst ' + $name + ' lezen mislukte: ' + (Get-LockdownErrorText $_))
            continue
        }
        if ($null -eq $service) {
            Write-RiseLine ('AFWEZIG: ' + $name + ' (dienst)')
            [void] $step.absent.Add($name)
            continue
        }
        if ([string] $service.StartType -eq 'Disabled' -and [string] $service.Status -eq 'Stopped') {
            Write-RiseLine ('AL KLAAR: ' + $name + ' (dienst staat uit)')
            [void] $step.unchanged.Add($name)
            continue
        }
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: dienst ' + $name + ' uitzetten (opstarttype Disabled en stoppen)')
            continue
        }
        try {
            $stopped = [bool] (& $p.DisableService $name)
            $after = & $p.GetService $name
            if ($null -eq $after -or [string] $after.StartType -ne 'Disabled') {
                throw 'het opstarttype is na het uitzetten geen Disabled'
            }
            [void] $step.changed.Add($name)
            Write-RiseLine ('OK: dienst ' + $name + ' staat uit')
            if (-not $stopped) {
                [void] $step.notes.Add($name + ' draait nog tot de volgende start; het opstarttype is Disabled')
                Write-RiseLine ('WAARSCHUWING: dienst ' + $name + ' is niet gestopt; hij is wel uitgezet')
            }
        }
        catch {
            Add-LockdownProblem -Context $Context -Step $step -Name $name -Optional $optional -Message ('dienst ' + $name + ' uitzetten mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
}

# Geplande taken uitzetten (de taken van Windows Update, Edge Update en Office). Een patroon met jokertekens vergelijkt met het
# pad plus de naam van de taak (hoofdletters maken niet uit). De sectie is optioneel in het gegevensbestand.
function Invoke-LockdownTasks {
    param([hashtable] $Context)
    $p = $Context.P
    $section = $Context.Data.PSObject.Properties['scheduledTasks']
    if ($null -eq $section) { return }
    Write-RiseLine 'Stap 3b: geplande taken van updates uitzetten'
    $step = New-LockdownStep -Name 'tasks'
    [void] $Context.Steps.Add($step)
    $tasks = Read-LockdownList -Context $Context -Reader $p.GetScheduledTasks -What 'de geplande taken'
    if (-not $tasks.Ok) {
        Write-RiseLine ('PLAN: de geplande taken zijn niet gelezen (' + $tasks.Error + ')')
    }
    foreach ($item in @($section.Value.disable)) {
        $pattern = [string] $item.name
        $optional = Test-LockdownOptional -Item $item
        if (-not $tasks.Ok) {
            Write-RiseLine ('PLAN: taken die passen bij ' + $pattern + ' uitzetten (de lijst is niet gelezen)')
            continue
        }
        $hits = @($tasks.Items | Where-Object { (([string] $_.Path) + ([string] $_.Name)) -like $pattern })
        if ($hits.Count -eq 0) {
            Write-RiseLine ('AFWEZIG: ' + $pattern + ' (geen taak past)')
            [void] $step.absent.Add($pattern)
            continue
        }
        foreach ($hit in $hits) {
            $full = ([string] $hit.Path) + ([string] $hit.Name)
            if ([string] $hit.State -eq 'Disabled') {
                Write-RiseLine ('AL KLAAR: ' + $full + ' (taak staat uit)')
                [void] $step.unchanged.Add($full)
                continue
            }
            if (-not $Context.Apply) {
                Write-RiseLine ('PLAN: taak ' + $full + ' uitzetten (nu ' + $hit.State + ')')
                continue
            }
            try {
                $state = [string] (& $p.DisableScheduledTask ([string] $hit.Path) ([string] $hit.Name))
                if ($state -ne 'Disabled') {
                    throw ('de taak staat na het uitzetten op ' + $state)
                }
                [void] $step.changed.Add($full)
                Write-RiseLine ('OK: taak ' + $full + ' staat uit')
            }
            catch {
                Add-LockdownProblem -Context $Context -Step $step -Name $full -Optional $optional -Message ('taak ' + $full + ' uitzetten mislukte: ' + (Get-LockdownErrorText $_))
            }
        }
    }
}

function Invoke-LockdownFeatures {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 4: optionele Windows-onderdelen uitzetten'
    $step = New-LockdownStep -Name 'features'
    [void] $Context.Steps.Add($step)
    $features = Read-LockdownList -Context $Context -Reader $p.GetFeatures -What 'de optionele onderdelen'
    if (-not $features.Ok) {
        Write-RiseLine ('PLAN: de optionele onderdelen zijn niet gelezen (' + $features.Error + ')')
    }
    $offStates = @('Disabled', 'DisabledWithPayloadRemoved', 'DisablePending')
    $restart = $false
    foreach ($item in @($Context.Data.features.disable)) {
        $name = [string] $item.name
        if (-not $features.Ok) {
            Write-RiseLine ('PLAN: onderdeel ' + $name + ' uitzetten als het aan staat (de lijst is niet gelezen)')
            continue
        }
        $hit = @(Find-LockdownByName -Items $features.Items -Name $name)
        if ($hit.Count -eq 0) {
            Write-RiseLine ('AFWEZIG: ' + $name + ' (onderdeel bestaat niet op deze Windows)')
            [void] $step.absent.Add($name)
            continue
        }
        $state = [string] $hit[0].State
        if ($offStates -contains $state) {
            Write-RiseLine ('AL KLAAR: ' + $name + ' (' + $state + ')')
            [void] $step.unchanged.Add($name)
            continue
        }
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: onderdeel ' + $name + ' uitzetten (nu ' + $state + ')')
            continue
        }
        try {
            $needsRestart = [bool] (& $p.DisableFeature $name)
            [void] $step.changed.Add($name)
            Write-RiseLine ('OK: onderdeel ' + $name + ' uitgezet')
            if ($needsRestart) {
                $restart = $true
                [void] $step.notes.Add($name + ' vraagt een herstart; de lockdown herstart niet')
                Write-RiseLine ('WAARSCHUWING: onderdeel ' + $name + ' vraagt een herstart; de lockdown herstart niet')
            }
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ('onderdeel ' + $name + ' uitzetten mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
    $step['restartNeeded'] = $restart

    if ($Context.Apply -and $step.changed.Count -gt 0) {
        $after = Read-LockdownList -Context $Context -Reader $p.GetFeatures -What 'de optionele onderdelen'
        foreach ($name in @($step.changed)) {
            $hit = @(Find-LockdownByName -Items $after.Items -Name $name)
            if ($hit.Count -gt 0 -and $offStates -notcontains ([string] $hit[0].State)) {
                Add-LockdownFailure -Context $Context -Message ('onderdeel ' + $name + ' staat na het uitzetten op ' + $hit[0].State + '.')
            }
        }
    }
}

function Invoke-LockdownCapabilities {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 5: Windows-mogelijkheden (Features on Demand) verwijderen'
    $step = New-LockdownStep -Name 'capabilities'
    [void] $Context.Steps.Add($step)
    $capabilities = Read-LockdownList -Context $Context -Reader $p.GetCapabilities -What 'de Windows-mogelijkheden'
    if (-not $capabilities.Ok) {
        Write-RiseLine ('PLAN: de Windows-mogelijkheden zijn niet gelezen (' + $capabilities.Error + ')')
    }
    $restart = $false
    foreach ($item in @($Context.Data.capabilities.remove)) {
        $name = [string] $item.name
        if (-not $capabilities.Ok) {
            Write-RiseLine ('PLAN: mogelijkheid ' + $name + ' verwijderen als hij is geinstalleerd (de lijst is niet gelezen)')
            continue
        }
        $hits = @($capabilities.Items | Where-Object { [string]::Equals((Get-LockdownCapabilityBase -Name ([string] $_.Name)), $name, [System.StringComparison]::OrdinalIgnoreCase) })
        if ($hits.Count -eq 0) {
            Write-RiseLine ('AFWEZIG: ' + $name + ' (mogelijkheid bestaat niet op deze Windows)')
            [void] $step.absent.Add($name)
            continue
        }
        $installed = @($hits | Where-Object { [string] $_.State -eq 'Installed' })
        if ($installed.Count -eq 0) {
            Write-RiseLine ('AL KLAAR: ' + $name + ' (niet geinstalleerd)')
            [void] $step.unchanged.Add($name)
            continue
        }
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: mogelijkheid ' + $name + ' verwijderen')
            continue
        }
        try {
            foreach ($capability in $installed) {
                if ([bool] (& $p.RemoveCapability ([string] $capability.Name))) {
                    $restart = $true
                    [void] $step.notes.Add($name + ' vraagt een herstart; de lockdown herstart niet')
                    Write-RiseLine ('WAARSCHUWING: mogelijkheid ' + $name + ' vraagt een herstart; de lockdown herstart niet')
                }
            }
            [void] $step.changed.Add($name)
            Write-RiseLine ('OK: mogelijkheid ' + $name + ' verwijderd')
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ('mogelijkheid ' + $name + ' verwijderen mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
    $step['restartNeeded'] = $restart
}

function Invoke-LockdownAudit {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 6: auditbeleid controleren (alleen lezen)'
    $step = New-LockdownStep -Name 'audit'
    [void] $Context.Steps.Add($step)
    foreach ($check in @($Context.Data.audit.checks)) {
        $name = [string] $check.name
        try {
            $value = & $p.GetRegistryValue ([string] $check.key) $name
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ($name + ' lezen mislukte: ' + (Get-LockdownErrorText $_))
            continue
        }
        $text = 'niet gezet'
        if ($null -ne $value) { $text = [string] $value }
        if ($null -ne $value -and $text -eq [string] $check.forbiddenValue) {
            $message = $name + ' staat op ' + $text + ': de opdrachtregel van elk proces komt dan in gebeurtenis 4688, ook het registratietoken op de opdrachtregel van msiexec. Zet de waarde uit en bouw opnieuw'
            if ($Context.Apply) {
                Add-LockdownFailure -Context $Context -Message $message
            }
            else {
                Write-RiseLine ('WAARSCHUWING: ' + $message)
            }
            continue
        }
        Write-RiseLine ('OK: ' + $name + ' is ' + $text + ' (de lockdown zet hem nooit aan)')
        [void] $step.unchanged.Add($name + '=' + $text)
    }
}

function Invoke-LockdownUserRights {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 7: gebruikersrechten aanpassen (alleen de rechten in de lijst, met secedit)'
    $step = New-LockdownStep -Name 'user-rights'
    [void] $Context.Steps.Add($step)
    $items = @($Context.Data.userRights.set)
    try {
        $before = & $p.GetUserRights
    }
    catch {
        $message = 'de gebruikersrechten lezen (secedit /export) mislukte: ' + (Get-LockdownErrorText $_)
        if ($Context.Apply) {
            Add-LockdownFailure -Context $Context -Message $message
            return
        }
        Write-RiseLine ('PLAN: ' + $message)
        foreach ($item in $items) {
            Write-RiseLine ('PLAN: recht ' + $item.right + ' instellen op ' + (@($item.principals) -join ',') + ' (de huidige waarde is niet gelezen)')
        }
        return
    }
    Write-RiseLine ('GELEZEN: ' + @($before.Keys).Count + ' rechten in de export van secedit')

    $wanted = @{}
    $counts = @{}
    foreach ($item in $items) {
        $right = [string] $item.right
        $target = @($item.principals | ForEach-Object { [string] $_ })
        $current = @()
        if ($before.ContainsKey($right)) { $current = @($before[$right] | ForEach-Object { [string] $_ }) }
        $currentText = 'niemand'
        if ($current.Count -gt 0) { $currentText = $current -join ',' }
        Write-RiseLine ('GELEZEN: ' + $right + ' = ' + $currentText)
        if (Test-LockdownSameSet -Left $current -Right $target) {
            Write-RiseLine ('AL KLAAR: ' + $right + ' is ' + ($target -join ','))
            [void] $step.unchanged.Add($right)
            continue
        }
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: recht ' + $right + ' instellen op ' + ($target -join ',') + ' (nu: ' + $currentText + ')')
            continue
        }
        $wanted[$right] = $target
        $counts[$right] = $current.Count
    }
    if (-not $Context.Apply -or $wanted.Count -eq 0) { return }

    try {
        $null = & $p.SetUserRights $wanted
        $after = & $p.GetUserRights
        $problems = New-Object System.Collections.ArrayList
        foreach ($right in @($wanted.Keys | Sort-Object)) {
            $now = @()
            if ($after.ContainsKey($right)) { $now = @($after[$right] | ForEach-Object { [string] $_ }) }
            if (Test-LockdownSameSet -Left $now -Right $wanted[$right]) {
                [void] $step.changed.Add($right)
                [void] $step.notes.Add($right + ': ' + $counts[$right] + ' account(s) voor, ' + @($wanted[$right]).Count + ' erna')
                Write-RiseLine ('OK: ' + $right + ' is nu ' + ($wanted[$right] -join ','))
            }
            else {
                $nowText = 'niemand'
                if ($now.Count -gt 0) { $nowText = $now -join ',' }
                [void] $problems.Add($right + ' is na het schrijven ' + $nowText + ' in plaats van ' + ($wanted[$right] -join ','))
            }
        }
        # Alles wat niet gezet werd, moet na het schrijven gelijk zijn aan wat het was.
        $names = New-Object 'System.Collections.Generic.SortedSet[string]' ([System.StringComparer]::Ordinal)
        foreach ($name in @($before.Keys)) { [void] $names.Add([string] $name) }
        foreach ($name in @($after.Keys)) { [void] $names.Add([string] $name) }
        $others = New-Object System.Collections.ArrayList
        foreach ($name in $names) {
            if ($wanted.ContainsKey($name)) { continue }
            $was = @()
            if ($before.ContainsKey($name)) { $was = @($before[$name] | ForEach-Object { [string] $_ }) }
            $is = @()
            if ($after.ContainsKey($name)) { $is = @($after[$name] | ForEach-Object { [string] $_ }) }
            if (-not (Test-LockdownSameSet -Left $was -Right $is)) { [void] $others.Add($name) }
        }
        if ($others.Count -gt 0) {
            [void] $problems.Add('andere rechten zijn veranderd: ' + ($others -join ', '))
        }
        if ($problems.Count -gt 0) {
            throw ($problems -join '; ')
        }
    }
    catch {
        Add-LockdownFailure -Context $Context -Message ('de gebruikersrechten zetten mislukte: ' + (Get-LockdownErrorText $_))
    }
}

function Invoke-LockdownTempFiles {
    param([hashtable] $Context)
    Write-RiseLine 'Stap 8: tijdelijke bestanden van RISE opruimen'
    $step = New-LockdownStep -Name 'temp-files'
    [void] $Context.Steps.Add($step)
    $files = New-Object System.Collections.ArrayList
    $seen = @{}
    $patterns = @($Context.Data.cleanup.tempFilePatterns | ForEach-Object { [string] $_.name })
    foreach ($directory in @($Context.TempDirectory)) {
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($pattern in $patterns) {
            foreach ($file in @(Get-ChildItem -LiteralPath $directory -Filter $pattern -File -Force -ErrorAction SilentlyContinue)) {
                if (-not $seen.ContainsKey($file.FullName.ToLowerInvariant())) {
                    $seen[$file.FullName.ToLowerInvariant()] = $true
                    [void] $files.Add($file.FullName)
                }
            }
        }
    }
    # Onder C:\RISE alleen de eigen tijdelijke extensie: een patroon als rise-* kan daar een echt bestand raken.
    if (Test-Path -LiteralPath $Context.Root -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $Context.Root -Filter '*.rise-tmp' -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            if (-not $seen.ContainsKey($file.FullName.ToLowerInvariant())) {
                $seen[$file.FullName.ToLowerInvariant()] = $true
                [void] $files.Add($file.FullName)
            }
        }
    }
    if ($files.Count -eq 0) {
        Write-RiseLine 'AFWEZIG: geen tijdelijke bestanden van RISE'
        return
    }
    $removedCount = 0
    $failedCount = 0
    foreach ($path in $files) {
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: tijdelijk bestand verwijderen: ' + $path)
            continue
        }
        try {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
            $removedCount++
            Write-RiseLine ('OK: tijdelijk bestand verwijderd: ' + $path)
        }
        catch {
            $failedCount++
            Write-RiseLine ('WAARSCHUWING: ' + $path + ' is niet te verwijderen: ' + (Get-LockdownErrorText $_))
        }
    }
    # De staat noemt alleen een aantal: de namen hebben soms een GUID en horen niet in het image.
    if ($removedCount -gt 0) {
        [void] $step.changed.Add($removedCount.ToString() + ' bestand(en)')
    }
    if ($failedCount -gt 0) {
        [void] $step.notes.Add($failedCount.ToString() + ' bestand(en) niet te verwijderen')
    }
}

function Invoke-LockdownLogs {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 9: C:\RISE\logs leegmaken en alleen toegankelijk maken voor SYSTEM en beheerders'
    $step = New-LockdownStep -Name 'logs'
    [void] $Context.Steps.Add($step)
    $logs = Join-Path $Context.Root 'logs'
    $children = @()
    if (Test-Path -LiteralPath $logs -PathType Container) {
        $children = @(Get-ChildItem -LiteralPath $logs -Force)
    }
    $removedCount = 0
    foreach ($child in $children) {
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: ' + $child.Name + ' uit logs verwijderen')
            continue
        }
        try {
            Remove-Item -LiteralPath $child.FullName -Recurse -Force -ErrorAction Stop
            $removedCount++
            Write-RiseLine ('OK: ' + $child.Name + ' uit logs verwijderd')
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ($child.Name + ' uit logs verwijderen mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
    if ($removedCount -gt 0) {
        [void] $step.changed.Add($removedCount.ToString() + ' item(s) uit logs')
    }

    # De build zet de rechten van logs (image/payload/README.md): alleen SYSTEM en beheerders. Zonder deze stap maakt de
    # eerste start de map zelf aan, met de rechten van C:\RISE, en dan kan een student de logs lezen.
    if (-not $Context.Apply) {
        Write-RiseLine ('PLAN: ' + $logs + ' aanmaken als hij ontbreekt en de rechten zetten: alleen SYSTEM en beheerders')
        return
    }
    try {
        if (-not (Test-Path -LiteralPath $logs -PathType Container)) {
            New-Item -ItemType Directory -Path $logs -Force | Out-Null
            [void] $step.changed.Add('map logs aangemaakt')
        }
        $null = & $p.ProtectDirectory $logs
        $access = & $p.GetDirectoryAccess $logs
        $sids = @($access.Sids | ForEach-Object { [string] $_ }) -join ','
        if (-not [bool] $access.Protected -or $sids -ne 'S-1-5-18,S-1-5-32-544') {
            throw ('de rechten van logs zijn niet alleen SYSTEM en beheerders (overerving ' + $(if ([bool] $access.Protected) { 'uit' } else { 'aan' }) + ', toegang voor ' + $sids + ')')
        }
        [void] $step.changed.Add('rechten: alleen SYSTEM en beheerders')
        Write-RiseLine ('OK: ' + $logs + ' is alleen toegankelijk voor SYSTEM en beheerders')
    }
    catch {
        Add-LockdownFailure -Context $Context -Message ('de rechten van logs zetten mislukte: ' + (Get-LockdownErrorText $_))
    }
}

# Het image mag geen profielgegevens van een eerdere VM meenemen. Alleen de namen staan in de melding, nooit de inhoud.
function Invoke-LockdownStateCheck {
    param([hashtable] $Context)
    Write-RiseLine 'Stap 10: controleren dat C:\RISE\state geen gegevens van een eerdere VM bevat'
    $step = New-LockdownStep -Name 'state-empty'
    [void] $Context.Steps.Add($step)
    $state = Join-Path $Context.Root 'state'
    $others = @()
    if (Test-Path -LiteralPath $state -PathType Container) {
        $others = @(Get-ChildItem -LiteralPath $state -Force | Where-Object { $_.Name -ne 'lockdown.json' })
    }
    if ($others.Count -gt 0) {
        $names = (@($others | ForEach-Object { $_.Name }) -join ', ')
        $message = 'state bevat bestanden die er op een build-VM niet horen te staan: ' + $names
        if ($Context.Apply) {
            Add-LockdownFailure -Context $Context -Message $message
        }
        else {
            Write-RiseLine ('WAARSCHUWING: ' + $message)
        }
        return
    }
    Write-RiseLine 'OK: state is leeg (op lockdown.json na)'
    [void] $step.unchanged.Add('state')
}

function Invoke-LockdownEventLogs {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine 'Stap 11: logboeken van de build leegmaken (niet Security, System en Application)'
    $step = New-LockdownStep -Name 'event-logs'
    [void] $Context.Steps.Add($step)
    foreach ($item in @($Context.Data.eventLogs.clear)) {
        $name = [string] $item.name
        if (-not $Context.Apply) {
            Write-RiseLine ('PLAN: logboek ' + $name + ' leegmaken')
            continue
        }
        try {
            $result = [string] (& $p.ClearEventLog $name)
            if ($result -eq 'absent') {
                Write-RiseLine ('AFWEZIG: ' + $name + ' (logboek)')
                [void] $step.absent.Add($name)
            }
            else {
                Write-RiseLine ('OK: logboek ' + $name + ' leeggemaakt')
                [void] $step.changed.Add($name)
            }
        }
        catch {
            Add-LockdownFailure -Context $Context -Message ('logboek ' + $name + ' leegmaken mislukte: ' + (Get-LockdownErrorText $_))
        }
    }
}

# De allerlaatste stap die iets uit de build haalt. Alleen de naam van de map telt: een verkeerd -StagingRoot kan
# nooit een andere map wissen (zie Assert-LockdownApplyAllowed).
function Invoke-LockdownRemoveStaging {
    param([hashtable] $Context)
    $p = $Context.P
    Write-RiseLine ('Stap 12: ' + $Context.StagingRoot + ' verwijderen (als laatste)')
    $step = New-LockdownStep -Name 'remove-staging'
    [void] $Context.Steps.Add($step)
    $path = $Context.StagingRoot
    if (-not (Test-Path -LiteralPath $path)) {
        Write-RiseLine ('AFWEZIG: ' + $path)
        [void] $step.absent.Add($path)
        return
    }
    if (-not $Context.Apply) {
        Write-RiseLine ('PLAN: ' + $path + ' verwijderen')
        return
    }
    $lastError = ''
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
        }
        catch {
            $lastError = Get-LockdownErrorText $_
        }
        if (-not (Test-Path -LiteralPath $path)) { break }
        $null = & $p.Sleep (2 * $attempt)
    }
    if (Test-Path -LiteralPath $path) {
        throw ($path + ' is niet te verwijderen: ' + $lastError)
    }
    [void] $step.changed.Add($path)
    Write-RiseLine ('OK: ' + $path + ' verwijderd')
}

# De uitvoer bestaat alleen na een lockdown die volledig slaagde. Het schrijven van dit bestand is het laatste dat
# het script doet; het staat buiten C:\RISE-build.
function Write-LockdownState {
    param([hashtable] $Context)
    $directory = Join-Path $Context.Root 'state'
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $document = [ordered]@{
        schemaVersion = 1
        mode = 'apply'
        dataSha256 = $Context.DataSha256
        steps = $Context.Steps.ToArray()
    }
    $json = (($document | ConvertTo-Json -Depth 8) -replace "`r`n", "`n") + "`n"
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    $target = Join-Path $directory 'lockdown.json'
    $temporary = $target + '.rise-tmp'
    [System.IO.File]::WriteAllBytes($temporary, $bytes)
    Move-Item -LiteralPath $temporary -Destination $target -Force
    Write-RiseLine ('OK: ' + $target + ' geschreven')
}

function Assert-LockdownApplyAllowed {
    param([hashtable] $Context)
    $problems = New-Object System.Collections.ArrayList
    if (-not [bool] (& $Context.P.IsElevated)) {
        [void] $problems.Add('het script draait niet als beheerder')
    }
    if (-not (Test-Path -LiteralPath (Join-Path $Context.Root 'build-info.json') -PathType Leaf)) {
        [void] $problems.Add('build-info.json ontbreekt in ' + $Context.Root + ': dit is geen build-VM van RISE')
    }
    if ((Split-Path -Leaf $Context.Root.TrimEnd('\')) -ne 'RISE') {
        [void] $problems.Add('-Root moet een map RISE zijn')
    }
    if ((Split-Path -Leaf $Context.StagingRoot.TrimEnd('\')) -ne 'RISE-build') {
        [void] $problems.Add('-StagingRoot moet een map RISE-build zijn')
    }
    if ($problems.Count -gt 0) {
        throw ('Uitvoeren geweigerd: ' + ($problems -join '; ') + '.')
    }
}

# --- De uitvoering ---------------------------------------------------------------------------------------------

if ($Apply -and $Plan) {
    throw 'Kies -Apply of -Plan, niet allebei.'
}
$dataGiven = $PSBoundParameters.ContainsKey('DataPath')
$defaultData = Join-Path $StagingRoot 'policy\lockdown.json'
if (-not $dataGiven) {
    $DataPath = $defaultData
}
$applyMode = $false
if ($Apply) {
    $applyMode = $true
}
elseif (-not $Plan -and -not $dataGiven -and (Test-Path -LiteralPath $defaultData -PathType Leaf)) {
    $applyMode = $true
}

$providers = New-LockdownProvider
if ($null -ne $Provider) {
    foreach ($key in $Provider.Keys) {
        if (-not $providers.ContainsKey($key)) {
            throw ('Onbekende provider: ' + $key)
        }
        $providers[$key] = $Provider[$key]
    }
}

if (-not $PSBoundParameters.ContainsKey('TempDirectory')) {
    $TempDirectory = @([System.IO.Path]::GetTempPath(), (Join-Path $WindowsDirectory 'Temp'))
}
$tempDirectories = New-Object System.Collections.ArrayList
$tempSeen = @{}
foreach ($directory in $TempDirectory) {
    $normalized = ([string] $directory).TrimEnd('\')
    if ($normalized -and -not $tempSeen.ContainsKey($normalized.ToLowerInvariant())) {
        $tempSeen[$normalized.ToLowerInvariant()] = $true
        [void] $tempDirectories.Add($normalized)
    }
}

$modeText = 'PLAN'
if ($applyMode) { $modeText = 'UITVOEREN' }
Write-RiseLine ('RISE lockdown (' + $modeText + ')')

$loaded = Read-LockdownData -Path $DataPath
Write-RiseLine ('Gegevens: ' + $DataPath + ' (SHA-256 ' + $loaded.Sha256.Substring(0, 12) + ')')

$context = @{
    Apply = $applyMode
    Data = $loaded.Data
    DataSha256 = $loaded.Sha256
    P = $providers
    Root = $Root
    StagingRoot = $StagingRoot
    WindowsDirectory = $WindowsDirectory
    TempDirectory = $tempDirectories.ToArray()
    Steps = (New-Object System.Collections.ArrayList)
    Failures = (New-Object System.Collections.ArrayList)
}
if ($applyMode) {
    Assert-LockdownApplyAllowed -Context $context
}

Invoke-LockdownAppx -Context $context
Invoke-LockdownOneDrive -Context $context
Invoke-LockdownServices -Context $context
Invoke-LockdownTasks -Context $context
Invoke-LockdownFeatures -Context $context
Invoke-LockdownCapabilities -Context $context
Invoke-LockdownAudit -Context $context
Invoke-LockdownUserRights -Context $context
Assert-LockdownNoFailures -Context $context -After 'de stappen die iets verwijderen of uitzetten'

Invoke-LockdownTempFiles -Context $context
Invoke-LockdownLogs -Context $context
Invoke-LockdownStateCheck -Context $context
Invoke-LockdownEventLogs -Context $context
Assert-LockdownNoFailures -Context $context -After 'het opruimen'

Invoke-LockdownRemoveStaging -Context $context
if ($applyMode) {
    Write-LockdownState -Context $context
    Write-RiseLine 'RISE lockdown klaar. Er is niet herstart; WinRM blijft aan tot sysprep.'
}
else {
    Write-RiseLine ('PLAN: ' + (Join-Path $Root 'state\lockdown.json') + ' schrijven (na het verwijderen van ' + $StagingRoot + ')')
    Write-RiseLine 'RISE lockdown (PLAN): er is niets gewijzigd.'
}
