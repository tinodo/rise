Set-StrictMode -Version Latest

# Inventaris van de build-VM, vooraf en achteraf per pakket. De providers zijn los te vervangen, zodat de tests
# met nepgegevens draaien. De echte providers lezen alleen de machine; ze veranderen niets.
# Een item is een tekst. Het deel voor het eerste | is de naam waarmee een pakket het in pack.json kan noemen.

$script:RiseInventoryCategories = @(
    'Services', 'ScheduledTasks', 'StartupKeys', 'LocalUsers', 'FirewallRules',
    'PolicyFiles', 'Drivers', 'WmiSubscriptions', 'Executables', 'RiseAcls'
)

# Categorie naar sleutel in declares van pack.json. Zonder sleutel kan een pakket de wijziging nooit noemen.
$script:RiseDeclareKey = @{
    Services = 'services'
    ScheduledTasks = 'scheduledTasks'
    StartupKeys = 'startupKeys'
    LocalUsers = 'localUsers'
    FirewallRules = 'firewallRules'
    Drivers = 'drivers'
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
    return $name
}

function Get-RiseServiceItem {
    foreach ($service in @(Get-CimInstance -ClassName Win32_Service)) {
        $name = [string] $service.Name -replace '_[0-9a-fA-F]{4,8}$', '_*'
        '{0}|{1}|{2}' -f $name, $service.StartMode, $service.PathName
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
    foreach ($category in $script:RiseInventoryCategories) {
        $beforeItems = @($Before.$category)
        $afterItems = @($After.$category)
        $beforeSet = New-Object 'System.Collections.Generic.HashSet[string]' (, [string[]] $beforeItems)
        $afterSet = New-Object 'System.Collections.Generic.HashSet[string]' (, [string[]] $afterItems)
        $patterns = @()
        if ($script:RiseInventoryIgnore.ContainsKey($category)) {
            $patterns = @($script:RiseInventoryIgnore[$category])
        }
        $kinds = @(
            @{ Kind = 'toegevoegd'; Items = @($afterItems | Where-Object { -not $beforeSet.Contains($_) }) },
            @{ Kind = 'verwijderd'; Items = @($beforeItems | Where-Object { -not $afterSet.Contains($_) }) }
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
                if ($ignored) {
                    continue
                }
                $changes.Add([pscustomobject]@{
                        Category = $category
                        Kind = $entry.Kind
                        Item = $item
                        Declared = (Test-RiseItemDeclared -Category $category -Item $item -Declares $Declares)
                    })
            }
        }
    }
    $undeclared = @($changes | Where-Object { -not $_.Declared })
    $messages = New-Object System.Collections.Generic.List[string]
    foreach ($change in $undeclared) {
        $text = $change.Item
        if ($text.Length -gt 220) {
            $text = $text.Substring(0, 220) + '...'
        }
        $messages.Add(('Ongenoemde wijziging in {0}: {1} {2}' -f $script:RiseCategoryLabel[$change.Category], $change.Kind, $text))
    }
    return [pscustomobject]@{
        Ok = ($undeclared.Count -eq 0)
        Changes = $changes.ToArray()
        Undeclared = $undeclared
        Messages = @($messages)
    }
}
