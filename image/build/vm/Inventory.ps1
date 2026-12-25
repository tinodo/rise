Set-StrictMode -Version Latest

# Inventaris van de build-VM, vooraf en achteraf per pakket. De providers zijn los te vervangen, zodat de tests
# met nepgegevens draaien. De echte providers lezen alleen de machine; ze veranderen niets.
# Een item is een tekst. Het deel voor het eerste | is de naam waarmee een pakket het in pack.json kan noemen.
# Een dienst is naam|starttype|pad|account (het pad kan zelf een | bevatten; een accountnaam nooit).

$script:RiseInventoryCategories = @(
    'Services', 'ScheduledTasks', 'StartupKeys', 'LocalUsers', 'FirewallRules',
    'PolicyFiles', 'Drivers', 'WmiSubscriptions', 'Executables', 'RiseAcls'
)

# Categorie naar sleutel in declares van pack.json. Zonder sleutel kan een pakket de wijziging nooit noemen.
# Executables: alleen een programma (.exe) onder C:\ProgramData, met het exacte pad (pack.schema.json en Test-RisePack weigeren de rest).
$script:RiseDeclareKey = @{
    Services = 'services'
    ScheduledTasks = 'scheduledTasks'
    StartupKeys = 'startupKeys'
    LocalUsers = 'localUsers'
    FirewallRules = 'firewallRules'
    Drivers = 'drivers'
    Executables = 'executables'
}

$script:RiseCategoryLabel = @{
    Services = 'services'
    ScheduledTasks = 'geplande taken'
    StartupKeys = 'opstartsleutels'
    LocalUsers = 'lokale gebruikers en beheerders'
    FirewallRules = 'firewallregels'
    PolicyFiles = 'beleidsbestanden'
    Drivers = 'drivers'
    WmiSubscriptions = 'WMI-abonnementen'
    Executables = 'programma''s buiten Program Files'
    RiseAcls = 'bestanden en rechten in de RISE-mappen'
}

# Werk van Windows zelf dat tijdens een build verschijnt en geen pakket is. Dit is een eerste inschatting,
# niet gemeten op een echte build-VM.
# Ook de VM-agent van Azure en de extensies die Azure op de build-VM zet (bijvoorbeeld door een beleid van de tenant) zijn
# geen pakket: de mappen C:\Packages, C:\WindowsAzure en C:\ProgramData\GuestConfig en de diensten van de VM-agent
# WindowsAzureGuestAgent, WindowsAzureTelemetryService en RdAgent. Een extensie die beleid zet laat de build zo niet mislukken.
# De orchestrator verwijdert de extensies voor sysprep (Prepare-Capture.ps1 controleert dat). Een dienst met een andere naam
# (van een extensie) en het tijdelijke account van Prepare-Capture.ps1 horen hier niet: ze blijven zichtbaar.
# Alleen de mappen zelf en wat eronder staat tellen: C:\Packages.exe of C:\PackagesX valt er niet onder.
$script:RiseInventoryIgnore = @{
    ScheduledTasks = @(
        '^\\Microsoft\\Windows\\(WindowsUpdate|UpdateOrchestrator|WaaSMedic|Servicing|Windows Defender|Application Experience|SoftwareProtectionPlatform)\\'
    )
    Executables = @(
        '^exe:[A-Za-z]:\\ProgramData\\Microsoft\\Windows Defender\\',
        '^(dir|exe):[A-Za-z]:\\(Packages|WindowsAzure)(\\|$|\|)',
        '^(dir|exe):[A-Za-z]:\\ProgramData\\GuestConfig(\\|$|\|)'
    )
    Services = @(
        '^(WindowsAzureGuestAgent|WindowsAzureTelemetryService|RdAgent)\|'
    )
}

# Werk van Windows zelf op bestaande onderdelen. Het telt niet als wijziging van het pakket en het pakket hoeft het niet te
# noemen, maar ALLEEN als de waarden PRECIES bij een regel passen. Dit is dus geen patroon dat een heel item negeert:
#   - een dienst: de naam, de toegestane starttypes, het pad en het account. Alleen waar Windows het pad zelf verandert (de versie
#     van Defender) staat {version} in het pad, met een eigen patroon voor alleen de versie. Een ander pad, een ander account, een
#     nieuwe of verdwenen dienst en elk ander starttype (ook Disabled) blijven een wijziging;
#   - een aanwezigheid: het hele item (naam en pad) mag verschijnen of verdwijnen.
# Er staat hier alleen wat bewijs heeft (Learn of een meting). Het bewijs, de metingen en wat een pakket er nog mee kan verbergen
# staan in image/build/vm/README.md ('Werk van Windows zelf'). Voeg niets toe zonder bewijs.
$script:RiseDefenderPlatformVersion = '^4\.18\.[0-9]{4,5}\.[0-9]{1,5}-[0-9]{1,3}$'
$script:RiseOsServiceDrift = @(
    [pscustomobject]@{
        Name = 'BITS'
        StartModes = @('Auto', 'Manual')
        Path = 'C:\Windows\System32\svchost.exe -k netsvcs -p'
        Version = ''
        Account = 'LocalSystem'
        Reason = 'BITS wisselt zelf van starttype, al naar gelang er taken zijn'
        Source = 'Learn: BITS Startup Type; gemeten op de bouw-VM (bouwrun 51647598386)'
    },
    [pscustomobject]@{
        Name = 'WinDefend'
        StartModes = @('Auto')
        Path = '"C:\ProgramData\Microsoft\Windows Defender\Platform\{version}\MsMpEng.exe"'
        Version = $script:RiseDefenderPlatformVersion
        Account = 'LocalSystem'
        Reason = 'een platformupdate van Defender zet de dienst op een nieuwe versiemap'
        Source = 'Learn: Defender updates; gemeten op de runner (live toetsen 51165380614 en 51492323669)'
    },
    [pscustomobject]@{
        Name = 'WdNisSvc'
        StartModes = @('Manual')
        Path = '"C:\ProgramData\Microsoft\Windows Defender\Platform\{version}\NisSrv.exe"'
        Version = $script:RiseDefenderPlatformVersion
        Account = 'NT AUTHORITY\LocalService'
        Reason = 'een platformupdate van Defender zet de dienst op een nieuwe versiemap'
        Source = 'Learn: Defender updates; gemeten op de runner (live toetsen 51165380614 en 51492323669)'
    },
    [pscustomobject]@{
        Name = 'MDCoreSvc'
        StartModes = @('Auto')
        Path = '"C:\ProgramData\Microsoft\Windows Defender\Platform\{version}\MpDefenderCoreService.exe"'
        Version = $script:RiseDefenderPlatformVersion
        Account = 'LocalSystem'
        Reason = 'een platformupdate van Defender zet de dienst op een nieuwe versiemap'
        Source = 'Learn: Defender updates; gemeten op de runner (live toetsen 51165380614 en 51492323669)'
    }
)
$script:RiseOsPresenceDrift = @(
    [pscustomobject]@{
        Category = 'Drivers'
        Item = 'KslD|C:\Windows\system32\drivers\wd\KslD.sys'
        Reason = 'de driver KslD in de map van Defender verschijnt of verdwijnt zonder dat een pakket iets doet'
        Source = 'gemeten op de runner (live toetsen 51165380614 en 51233698455)'
    }
)

function Get-RiseItemIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Category,

        [Parameter(Mandatory)]
        [string] $Item
    )

    $name = ($Item -split '\|', 2)[0]
    if ($Category -eq 'LocalUsers' -and $name.StartsWith('user:')) {
        $name = $name.Substring(5)
    }
    # Een programma staat als exe:<pad>|<grootte>; een pakket noemt alleen het pad. Een map (dir:<pad>) blijft zoals ze is en is dus nooit te noemen.
    if ($Category -eq 'Executables' -and $name.StartsWith('exe:')) {
        $name = $name.Substring(4)
    }
    return $name
}

function Get-RiseServiceItem {
    foreach ($service in @(Get-CimInstance -ClassName Win32_Service)) {
        $name = [string] $service.Name -replace '_[0-9a-fA-F]{4,8}$', '_*'
        '{0}|{1}|{2}|{3}' -f $name, $service.StartMode, $service.PathName, $service.StartName
    }
}

function Get-RiseScheduledTaskItem {
    foreach ($task in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        $actions = @($task.Actions | ForEach-Object {
                if ($_.PSObject.Properties['Execute']) {
                    ('{0} {1}' -f $_.Execute, $_.Arguments).Trim()
                }
                elseif ($_.PSObject.Properties['ClassId']) {
                    'com:' + $_.ClassId
                }
                else {
                    [string] $_.PSObject.TypeNames[0]
                }
            }) -join ';'
        '{0}{1}|{2}' -f $task.TaskPath, $task.TaskName, $actions
    }
}

function Get-RiseRegistryValueItem {
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [string[]] $ValueName = @()
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    $key = Get-Item -LiteralPath $Path
    $display = ($key.Name -replace '^HKEY_LOCAL_MACHINE', 'HKLM') -replace '^HKEY_CURRENT_USER', 'HKCU'
    $names = @($key.GetValueNames())
    if ($ValueName.Count -gt 0) {
        $names = @($names | Where-Object { $ValueName -contains $_ })
    }
    foreach ($name in $names) {
        $value = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($value -is [array]) {
            $value = ($value | ForEach-Object { [string] $_ }) -join ';'
        }
        '{0}\{1}|{2}' -f $display, $name, $value
    }
}

function Get-RiseStartupKeyItem {
    $run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
    $wow = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion'
    foreach ($path in @(
            "$run\Run", "$run\RunOnce", "$wow\Run", "$wow\RunOnce",
            "$run\Policies\Explorer\Run",
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce')) {
        Get-RiseRegistryValueItem -Path $path
    }
    Get-RiseRegistryValueItem -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' `
        -ValueName 'Userinit', 'Shell', 'Taskman', 'AppSetup', 'VmApplet', 'GinaDLL'
    Get-RiseRegistryValueItem -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows' `
        -ValueName 'AppInit_DLLs', 'LoadAppInit_DLLs', 'Load', 'Run'
    Get-RiseRegistryValueItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
        -ValueName 'BootExecute', 'SetupExecute', 'PlatformExecute', 'Execute'
    Get-RiseRegistryValueItem -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' `
        -ValueName 'Authentication Packages', 'Notification Packages', 'Security Packages'
    foreach ($parent in @(
            @{ Path = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components'; Values = @('StubPath') },
            @{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options'; Values = @('Debugger', 'VerifierDlls') })) {
        if (Test-Path -LiteralPath $parent.Path) {
            foreach ($child in @(Get-ChildItem -LiteralPath $parent.Path -ErrorAction SilentlyContinue)) {
                Get-RiseRegistryValueItem -Path $child.PSPath -ValueName $parent.Values
            }
        }
    }
}

function Get-RiseLocalUserItem {
    # CIM en ADSI staan op elke Windows-versie; de module LocalAccounts niet.
    foreach ($user in @(Get-CimInstance -ClassName Win32_UserAccount -Filter 'LocalAccount=True')) {
        'user:{0}|{1}' -f $user.Name, (-not $user.Disabled)
    }
    $sid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $groupName = ($sid.Translate([System.Security.Principal.NTAccount]).Value -split '\\')[-1]
    $group = [ADSI] ('WinNT://./' + $groupName + ',group')
    foreach ($member in @($group.psbase.Invoke('Members'))) {
        'admin:{0}' -f $member.GetType().InvokeMember('Name', 'GetProperty', $null, $member, $null)
    }
}

function Get-RiseFirewallRuleItem {
    foreach ($rule in @(Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
        '{0}|{1}|{2}|{3}|{4}' -f $rule.DisplayName, $rule.Direction, $rule.Action, $rule.Enabled, $rule.Name
    }
}

function Get-RisePolicyFileItem {
    $system32 = Join-Path $env:WINDIR 'System32'
    $files = New-Object System.Collections.Generic.List[string]
    foreach ($relative in @(
            'GroupPolicy\Machine\Registry.pol', 'GroupPolicy\User\Registry.pol', 'GroupPolicy\gpt.ini',
            'CodeIntegrity\SiPolicy.p7b')) {
        $files.Add((Join-Path $system32 $relative))
    }
    foreach ($directory in @(
            @{ Path = (Join-Path $system32 'GroupPolicyUsers'); Filter = 'Registry.pol' },
            @{ Path = (Join-Path $system32 'CodeIntegrity\CiPolicies\Active'); Filter = '*.cip' })) {
        if (Test-Path -LiteralPath $directory.Path) {
            foreach ($file in @(Get-ChildItem -LiteralPath $directory.Path -Filter $directory.Filter -Recurse -File -ErrorAction SilentlyContinue)) {
                $files.Add($file.FullName)
            }
        }
    }
    foreach ($path in $files) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            '{0}|{1}' -f $path, (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    foreach ($root in @('HKLM:\SOFTWARE\Policies', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies')) {
        if (Test-Path -LiteralPath $root) {
            $keys = @(Get-Item -LiteralPath $root) + @(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue)
            foreach ($key in $keys) {
                foreach ($name in @($key.GetValueNames())) {
                    $value = $key.GetValue($name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($value -is [array]) {
                        $value = ($value | ForEach-Object { [string] $_ }) -join ';'
                    }
                    'reg:{0}\{1}|{2}' -f $key.Name, $name, $value
                }
            }
        }
    }
}

function Get-RiseDriverItem {
    foreach ($driver in @(Get-CimInstance -ClassName Win32_SystemDriver)) {
        '{0}|{1}' -f $driver.Name, $driver.PathName
    }
}

function Get-RiseWmiSubscriptionItem {
    foreach ($class in @('__EventFilter', '__EventConsumer', '__FilterToConsumerBinding')) {
        foreach ($instance in @(Get-CimInstance -Namespace 'root\subscription' -ClassName $class -ErrorAction SilentlyContinue)) {
            $label = [string] $instance.CimClass.CimClassName
            if ($instance.PSObject.Properties['Name']) {
                $label = [string] $instance.Name
            }
            elseif ($instance.PSObject.Properties['Filter'] -and $instance.PSObject.Properties['Consumer']) {
                $label = '{0}>{1}' -f $instance.Filter.Name, $instance.Consumer.Name
            }
            '{0}:{1}' -f $class, $label
        }
    }
}

function Get-RiseFileInfo {
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [switch] $Recurse
    )

    # Een eigen telling van mappen is veel sneller dan Get-ChildItem. DirectoryInfo geeft de grootte mee
    # zonder het bestand nog eens te openen. Koppelingen (junctions) slaat ze over.
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $directory = New-Object System.IO.DirectoryInfo($stack.Pop())
        try {
            foreach ($file in $directory.EnumerateFiles()) {
                $file
            }
            if ($Recurse) {
                foreach ($child in $directory.EnumerateDirectories()) {
                    if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                        $stack.Push($child.FullName)
                    }
                }
            }
        }
        catch {
            continue
        }
    }
}

function Get-RiseExecutableItem {
    $drive = $env:SystemDrive + '\'
    $extensions = @('.exe', '.scr', '.com', '.bat', '.cmd', '.ps1', '.vbs', '.js', '.wsf', '.hta', '.msi', '.msp')
    foreach ($directory in @(Get-ChildItem -LiteralPath $drive -Directory -Force -ErrorAction SilentlyContinue)) {
        'dir:{0}' -f $directory.FullName
    }
    $flat = @($drive, $env:WINDIR, (Join-Path $env:WINDIR 'System32'), (Join-Path $env:WINDIR 'SysWOW64'))
    $deep = @($env:ProgramData, (Join-Path $env:SystemDrive 'Users\Public'), (Join-Path $env:SystemDrive 'Users\Default'))
    foreach ($path in $flat) {
        if (Test-Path -LiteralPath $path) {
            foreach ($file in Get-RiseFileInfo -Path $path) {
                if ($extensions -contains $file.Extension.ToLowerInvariant()) { 'exe:{0}|{1}' -f $file.FullName, $file.Length }
            }
        }
    }
    foreach ($path in $deep) {
        if (Test-Path -LiteralPath $path) {
            foreach ($file in Get-RiseFileInfo -Path $path -Recurse) {
                if ($extensions -contains $file.Extension.ToLowerInvariant()) { 'exe:{0}|{1}' -f $file.FullName, $file.Length }
            }
        }
    }
}
function Get-RiseAclItem {
    param(
        [string[]] $Root = @((Join-Path $env:SystemDrive 'RISE'), (Join-Path $env:ProgramFiles 'RISE'))
    )

    foreach ($path in $Root) {
        if (Test-Path -LiteralPath $path) {
            $items = @(Get-Item -LiteralPath $path -Force) + @(Get-ChildItem -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue)
            foreach ($item in $items) {
                '{0}|{1}' -f $item.FullName, (Get-Acl -LiteralPath $item.FullName).Sddl
            }
        }
    }
}

$script:RiseDefaultProvider = @{
    Services = { Get-RiseServiceItem }
    ScheduledTasks = { Get-RiseScheduledTaskItem }
    StartupKeys = { Get-RiseStartupKeyItem }
    LocalUsers = { Get-RiseLocalUserItem }
    FirewallRules = { Get-RiseFirewallRuleItem }
    PolicyFiles = { Get-RisePolicyFileItem }
    Drivers = { Get-RiseDriverItem }
    WmiSubscriptions = { Get-RiseWmiSubscriptionItem }
    Executables = { Get-RiseExecutableItem }
    RiseAcls = { Get-RiseAclItem }
}

function Get-RiseInventory {
    [CmdletBinding()]
    param(
        [hashtable] $Provider
    )

    $snapshot = [ordered]@{}
    foreach ($category in $script:RiseInventoryCategories) {
        $block = $script:RiseDefaultProvider[$category]
        if ($null -ne $Provider -and $Provider.ContainsKey($category)) {
            $block = $Provider[$category]
        }
        $items = New-Object System.Collections.Generic.List[string]
        foreach ($item in @(& $block)) {
            if ($null -ne $item) {
                $items.Add([string] $item)
            }
        }
        $unique = @($items | Sort-Object -Unique -CaseSensitive)
        $snapshot[$category] = $unique
    }
    return [pscustomobject] $snapshot
}

function Get-RiseDeclaredName {
    param(
        [AllowNull()]
        [object] $Declares,

        [Parameter(Mandatory)]
        [string] $Key
    )

    if ($null -eq $Declares) {
        return @()
    }
    $property = $Declares.PSObject.Properties[$Key]
    if ($null -eq $property -or $null -eq $property.Value) {
        return @()
    }
    return @($property.Value | ForEach-Object { ([string] $_).Replace('HKLM:\', 'HKLM\').Trim() })
}

function Test-RiseItemDeclared {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Category,

        [Parameter(Mandatory)]
        [string] $Item,

        [AllowNull()]
        [object] $Declares
    )

    if (-not $script:RiseDeclareKey.ContainsKey($Category)) {
        return $false
    }
    $identity = Get-RiseItemIdentity -Category $Category -Item $Item
    foreach ($declared in @(Get-RiseDeclaredName -Declares $Declares -Key $script:RiseDeclareKey[$Category])) {
        if ($declared.Length -eq 0) {
            continue
        }
        if ([string]::Equals($identity, $declared, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
        if ($Category -eq 'ScheduledTasks' -and
            $identity.EndsWith('\' + $declared, [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Get-RiseInventoryText {
    # Kort een tekst in voor een melding en laat het einde staan: bij een bestand of een recht zit het verschil achteraan (de hash).
    param(
        [AllowEmptyString()]
        [string] $Text,

        [int] $Max = 220
    )

    if ($Text.Length -le $Max) {
        return $Text
    }
    $tail = 60
    return $Text.Substring(0, $Max - $tail - 3) + '...' + $Text.Substring($Text.Length - $tail)
}

function ConvertFrom-RiseServiceItem {
    # naam|starttype|pad|account. Een pad kan een | bevatten, een accountnaam kan dat niet. Een item met minder dan vier delen
    # (zonder account) is niet te beoordelen en geeft $null.
    param(
        [AllowEmptyString()]
        [string] $Item
    )

    $parts = @($Item -split '\|')
    if ($parts.Count -lt 4) {
        return $null
    }
    return [pscustomobject]@{
        Name = $parts[0]
        StartMode = $parts[1]
        Path = ($parts[2..($parts.Count - 2)] -join '|')
        Account = $parts[$parts.Count - 1]
    }
}

function Test-RiseServiceDriftSide {
    # Past een dienst (een kant van de overgang) precies bij een regel? Naam, starttype, account en pad moeten alle vier kloppen.
    param(
        [Parameter(Mandatory)]
        [object] $Rule,

        [Parameter(Mandatory)]
        [object] $Service
    )

    if (-not [string]::Equals($Service.Name, $Rule.Name, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $modeAllowed = @($Rule.StartModes | Where-Object { [string]::Equals($_, $Service.StartMode, [StringComparison]::OrdinalIgnoreCase) })
    if ($modeAllowed.Count -eq 0) {
        return $false
    }
    if (-not [string]::Equals($Service.Account, $Rule.Account, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $marker = '{version}'
    $index = $Rule.Path.IndexOf($marker, [StringComparison]::Ordinal)
    if ($index -lt 0) {
        return [string]::Equals($Service.Path, $Rule.Path, [StringComparison]::OrdinalIgnoreCase)
    }
    $prefix = $Rule.Path.Substring(0, $index)
    $suffix = $Rule.Path.Substring($index + $marker.Length)
    if ($Service.Path.Length -le ($prefix.Length + $suffix.Length)) {
        return $false
    }
    if (-not $Service.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    if (-not $Service.Path.EndsWith($suffix, [StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    $version = $Service.Path.Substring($prefix.Length, $Service.Path.Length - $prefix.Length - $suffix.Length)
    return [regex]::IsMatch($version, $Rule.Version)
}

function Get-RiseOsDrift {
    # Zoekt in wat er verdween en wat erbij kwam naar werk van Windows zelf dat exact bij een regel past. Een dienst telt alleen als
    # er voor die naam precies een item verdween en een item erbij kwam en beide kanten bij dezelfde regel passen.
    param(
        [Parameter(Mandatory)]
        [string] $Category,

        [string[]] $Removed = @(),

        [string[]] $Added = @()
    )

    $found = New-Object System.Collections.Generic.List[object]
    if ($Category -eq 'Services') {
        foreach ($rule in $script:RiseOsServiceDrift) {
            $beforeItems = @($Removed | Where-Object {
                    [string]::Equals((Get-RiseItemIdentity -Category $Category -Item $_), $rule.Name, [StringComparison]::OrdinalIgnoreCase)
                })
            $afterItems = @($Added | Where-Object {
                    [string]::Equals((Get-RiseItemIdentity -Category $Category -Item $_), $rule.Name, [StringComparison]::OrdinalIgnoreCase)
                })
            if ($beforeItems.Count -ne 1 -or $afterItems.Count -ne 1) {
                continue
            }
            $before = ConvertFrom-RiseServiceItem -Item $beforeItems[0]
            $after = ConvertFrom-RiseServiceItem -Item $afterItems[0]
            if ($null -eq $before -or $null -eq $after) {
                continue
            }
            if (-not (Test-RiseServiceDriftSide -Rule $rule -Service $before) -or
                -not (Test-RiseServiceDriftSide -Rule $rule -Service $after)) {
                continue
            }
            $found.Add([pscustomobject]@{
                    Category = $Category
                    Name = $rule.Name
                    Before = $beforeItems[0]
                    After = $afterItems[0]
                    Reason = $rule.Reason
                    Source = $rule.Source
                })
        }
    }
    foreach ($rule in $script:RiseOsPresenceDrift) {
        if ($rule.Category -ne $Category) {
            continue
        }
        $name = Get-RiseItemIdentity -Category $Category -Item $rule.Item
        foreach ($item in @($Added | Where-Object { [string]::Equals($_, $rule.Item, [StringComparison]::OrdinalIgnoreCase) })) {
            $found.Add([pscustomobject]@{
                    Category = $Category; Name = $name; Before = $null; After = $item; Reason = $rule.Reason; Source = $rule.Source
                })
        }
        foreach ($item in @($Removed | Where-Object { [string]::Equals($_, $rule.Item, [StringComparison]::OrdinalIgnoreCase) })) {
            $found.Add([pscustomobject]@{
                    Category = $Category; Name = $name; Before = $item; After = $null; Reason = $rule.Reason; Source = $rule.Source
                })
        }
    }
    return $found.ToArray()
}

function Compare-RiseInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Before,

        [Parameter(Mandatory)]
        [object] $After,

        [AllowNull()]
        [object] $Declares,

        [string[]] $IgnorePath = @()
    )

    $changes = New-Object System.Collections.Generic.List[object]
    $allowed = New-Object System.Collections.Generic.List[object]
    foreach ($category in $script:RiseInventoryCategories) {
        $beforeItems = @($Before.$category)
        $afterItems = @($After.$category)
        $beforeSet = New-Object 'System.Collections.Generic.HashSet[string]' (, [string[]] $beforeItems)
        $afterSet = New-Object 'System.Collections.Generic.HashSet[string]' (, [string[]] $afterItems)
        $patterns = @()
        if ($script:RiseInventoryIgnore.ContainsKey($category)) {
            $patterns = @($script:RiseInventoryIgnore[$category])
        }
        $addedItems = @($afterItems | Where-Object { -not $beforeSet.Contains($_) })
        $removedItems = @($beforeItems | Where-Object { -not $afterSet.Contains($_) })

        # Werk van Windows zelf: alleen wat exact bij een regel past. Het telt niet mee, maar komt wel in Allowed (en in de uitvoer).
        $osItems = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($drift in @(Get-RiseOsDrift -Category $category -Removed $removedItems -Added $addedItems)) {
            foreach ($raw in @($drift.Before, $drift.After)) {
                if ($null -ne $raw) {
                    [void] $osItems.Add([string] $raw)
                }
            }
            $beforeText = 'niet aanwezig'
            if ($null -ne $drift.Before) { $beforeText = Get-RiseInventoryText -Text $drift.Before }
            $afterText = 'niet aanwezig'
            if ($null -ne $drift.After) { $afterText = Get-RiseInventoryText -Text $drift.After }
            $allowed.Add([pscustomobject]@{
                    Category = $drift.Category
                    Name = $drift.Name
                    Before = $drift.Before
                    After = $drift.After
                    Reason = $drift.Reason
                    Source = $drift.Source
                    Text = ('Windows zelf wijzigde {0}: voor: {1} | na: {2} ({3})' -f $script:RiseCategoryLabel[$category], $beforeText, $afterText, $drift.Reason)
                })
        }

        $kinds = @(
            @{ Kind = 'toegevoegd'; Items = $addedItems; Other = $removedItems },
            @{ Kind = 'verwijderd'; Items = $removedItems; Other = $addedItems }
        )
        foreach ($entry in $kinds) {
            foreach ($item in $entry.Items) {
                $ignored = $false
                foreach ($pattern in $patterns) {
                    if ($item -match $pattern) { $ignored = $true }
                }
                foreach ($prefix in $IgnorePath) {
                    if ($item.IndexOf($prefix, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $ignored = $true }
                }
                if ($ignored -or $osItems.Contains($item)) {
                    continue
                }
                # De andere kant van dezelfde wijziging: wat er voor stond (bij toegevoegd) of wat er achteraf staat (bij verwijderd).
                $identity = Get-RiseItemIdentity -Category $category -Item $item
                $other = @($entry.Other | Where-Object {
                        [string]::Equals((Get-RiseItemIdentity -Category $category -Item $_), $identity, [StringComparison]::OrdinalIgnoreCase)
                    })
                $changes.Add([pscustomobject]@{
                        Category = $category
                        Kind = $entry.Kind
                        Item = $item
                        Other = $other
                        Declared = (Test-RiseItemDeclared -Category $category -Item $item -Declares $Declares)
                    })
            }
        }
    }
    $undeclared = @($changes | Where-Object { -not $_.Declared })
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($change in $undeclared) {
        # Elke melding toont de ruwe tekst van beide kanten: het onderdeel zelf en wat er aan de andere kant stond.
        $side = 'na'
        if ($change.Kind -eq 'toegevoegd') { $side = 'voor' }
        $otherText = 'niet aanwezig'
        if (@($change.Other).Count -gt 0) {
            $otherText = (@($change.Other | ForEach-Object { Get-RiseInventoryText -Text $_ }) -join ' ; ')
        }
        $hint = ''
        if ($change.Category -eq 'Executables' -and $change.Kind -eq 'toegevoegd' -and
            (Get-RiseItemIdentity -Category 'Executables' -Item $change.Item).StartsWith('C:\ProgramData\', [StringComparison]::OrdinalIgnoreCase)) {
            $hint = ' Een programma onder C:\ProgramData noem je met het exacte pad in declares.executables van pack.json.'
        }
        $messages.Add(('Ongenoemde wijziging in {0}: {1} {2} ({3}: {4}){5}' -f
                $script:RiseCategoryLabel[$change.Category], $change.Kind, (Get-RiseInventoryText -Text $change.Item), $side, $otherText, $hint))
    }
    return [pscustomobject]@{
        Ok = ($undeclared.Count -eq 0)
        Changes = $changes.ToArray()
        Undeclared = $undeclared
        Allowed = $allowed.ToArray()
        Messages = @($messages)
    }
}
