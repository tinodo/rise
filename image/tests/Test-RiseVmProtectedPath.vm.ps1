Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# Tests voor Test-RiseProtectedPath: kan een student een programma vervangen of omleiden dat AppLocker toestaat?
# Een deel draait met een nepprovider (zodat de tests niet van echte ACL's afhangen), een deel met echte tijdelijke
# mappen (alleen de eigen testmap krijgt rechten; er verandert niets aan de machine).
$system = 'S-1-5-18'
$administrators = 'S-1-5-32-544'
$users = 'S-1-5-32-545'
$everyone = 'S-1-1-0'
$authenticated = 'S-1-5-11'
$readExecute = 0x1200A9

$root = 'C:\Program Files'
$vendor = 'C:\Program Files\Vendor'
$app = 'C:\Program Files\Vendor\App'
$file = 'C:\Program Files\Vendor\App\app.exe'

function New-Rule {
    param([string] $Sid, [int] $Rights, [bool] $InheritOnly = $false)
    return [pscustomobject]@{ Sid = $Sid; Rights = $Rights; InheritOnly = $InheritOnly }
}

function New-Info {
    param([string] $Owner = $system, [object[]] $Rules = $null, [bool] $Reparse = $false, [bool] $Exists = $true)
    if ($null -eq $Rules) { $Rules = @((New-Rule $system 0x1F01FF), (New-Rule $administrators 0x1F01FF), (New-Rule $users $readExecute)) }
    return [pscustomobject]@{ Exists = $Exists; IsDirectory = $true; ReparsePoint = $Reparse; Owner = $Owner; Rules = $Rules }
}

# Een nepprovider: dezelfde keten als bij een pakket onder Program Files. Overrides vervangt de gegevens van een pad.
function New-FakeProvider {
    param([hashtable] $Overrides = @{})
    $table = @{}
    foreach ($path in $root, $vendor, $app, $file) { $table[$path.ToLowerInvariant()] = New-Info }
    foreach ($key in $Overrides.Keys) { $table[([string] $key).ToLowerInvariant()] = $Overrides[$key] }
    $calls = New-Object System.Collections.Generic.List[string]
    $provider = {
        param($Item)
        [void] $calls.Add($Item)
        $key = $Item.ToLowerInvariant()
        if ($table.ContainsKey($key)) { return $table[$key] }
        return [pscustomobject]@{ Exists = $false }
    }.GetNewClosure()
    return @{ Provider = $provider; Calls = $calls }
}

function Get-Problems {
    param([hashtable] $Overrides = @{}, [string] $Path = $file, [string[]] $TrustedOwner = @())
    $fake = New-FakeProvider -Overrides $Overrides
    $result = Test-RiseProtectedPath -Path $Path -Provider $fake.Provider -TrustedOwner $TrustedOwner
    return , @($result.Problems)
}

Invoke-ImageTest -Name 'Beschermde paden: een goede keten van bestand en mappen tot en met Program Files is in orde' -Action {
    $fake = New-FakeProvider
    $result = Test-RiseProtectedPath -Path $file -Provider $fake.Provider
    Assert-True $result.Ok ('een schone keten: ' + ($result.Problems -join '; '))
    Assert-Equal 0 $result.Problems.Count 'geen problemen'
    Assert-Equal ($file + '|' + $app + '|' + $vendor + '|' + $root) ($fake.Calls -join '|') 'het bestand, elke map erboven en Program Files zelf, niet hoger'
    $x86 = Test-RiseProtectedPath -Path 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' -Provider { param($Item) New-Info }
    Assert-True $x86.Ok 'ook Program Files (x86)'
    Assert-Equal 'C:\Program Files (x86)' (Get-RiseProtectedRoot -Path 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe') 'de map Program Files (x86)'
    Assert-Equal 'C:\Program Files' (Get-RiseProtectedRoot -Path 'C:\Program Files\Vendor\a.exe') 'de map Program Files'
    Assert-Equal 'C:\PROGRAM FILES' (Get-RiseProtectedRoot -Path 'C:\PROGRAM FILES\Vendor\a.exe') 'hoofdletters maken niets uit'
    Assert-True ($null -eq (Get-RiseProtectedRoot -Path 'C:\Program Files Extra\a.exe')) 'een map met dezelfde beginletters is een andere map'
}

Invoke-ImageTest -Name 'Beschermde paden: schrijf-, wijzig-, eigenaar- en rechtenrecht voor gebruikers is een fout, op het bestand en op elke map erboven' -Action {
    $principals = @(@($users, 'Users'), @($authenticated, 'Authenticated Users'), @($everyone, 'Everyone'), @('S-1-5-4', 'Interactive'), @('S-1-5-14', 'Remote Interactive Logon'), @('S-1-5-32-555', 'Remote Desktop Users'))
    $rights = @(
        @(0x2, 'schrijven of een bestand maken'), @(0x4, 'toevoegen of een map maken'), @(0x10, 'uitgebreide kenmerken schrijven'),
        @(0x40, 'bestanden in een map verwijderen'), @(0x100, 'kenmerken schrijven'), @(0x10000, 'verwijderen'),
        @(0x40000, 'rechten wijzigen'), @(0x80000, 'eigenaar worden'), @(0x40000000, 'GenericWrite'), @(0x10000000, 'GenericAll'), @(0x1301BF, 'Modify')
    )
    foreach ($path in $file, $app, $vendor, $root) {
        foreach ($principal in $principals) {
            foreach ($right in $rights) {
                $info = New-Info -Rules @((New-Rule $system 0x1F01FF), (New-Rule $principal[0] $readExecute), (New-Rule $principal[0] $right[0]))
                $problems = Get-Problems -Overrides @{ $path = $info }
                Assert-True ($problems -contains ('writable:' + $principal[1] + ':' + $path)) ($principal[1] + ' met "' + $right[1] + '" op ' + $path + ' geeft writable (kreeg ' + ($problems -join '; ') + ')')
            }
        }
    }
    # Twee fouten op een keer worden allebei genoemd.
    $two = Get-Problems -Overrides @{ $file = (New-Info -Rules @((New-Rule $everyone 0x2))); $vendor = (New-Info -Rules @((New-Rule $users 0x4))) }
    Assert-Equal ('writable:Everyone:' + $file + '|writable:Users:' + $vendor) ($two -join '|') 'elke fout met zijn pad'
}

Invoke-ImageTest -Name 'Beschermde paden: wat geen probleem is' -Action {
    $info = New-Info -Rules @((New-Rule $system 0x1F01FF), (New-Rule $administrators 0x1F01FF), (New-Rule $users $readExecute), (New-Rule $users 0x120089), (New-Rule $everyone 0x1200A0), (New-Rule $authenticated $readExecute))
    Assert-Equal 0 (Get-Problems -Overrides @{ $file = $info; $app = $info; $vendor = $info; $root = $info }).Count 'alleen lezen en uitvoeren voor gebruikers'
    $inheritOnly = New-Info -Rules @((New-Rule $system 0x1F01FF), (New-Rule $users 0x1F01FF $true), (New-Rule $everyone 0x2 $true))
    Assert-Equal 0 (Get-Problems -Overrides @{ $app = $inheritOnly; $vendor = $inheritOnly }).Count 'een regel die alleen voor onderliggende objecten geldt (InheritOnly), telt niet voor de map zelf'
    $admin = New-Info -Rules @((New-Rule $administrators 0x1F01FF), (New-Rule $system 0x1F01FF), (New-Rule 'S-1-5-80-1' 0x1F01FF), (New-Rule 'S-1-3-0' 0x1F01FF))
    Assert-Equal 0 (Get-Problems -Overrides @{ $file = $admin }).Count 'beheerders, SYSTEM en andere groepen die geen student zijn, mogen schrijven'
    $none = New-Info -Rules @()
    Assert-Equal 0 (Get-Problems -Overrides @{ $file = $none }).Count 'geen regels'
}

Invoke-ImageTest -Name 'Beschermde paden: een koppeling (junction of symbolische koppeling) in het pad is een fout' -Action {
    foreach ($path in $file, $app, $vendor, $root) {
        $problems = Get-Problems -Overrides @{ $path = (New-Info -Reparse $true) }
        Assert-True ($problems -contains ('reparse:' + $path)) ('koppeling op ' + $path + ' (kreeg ' + ($problems -join '; ') + ')')
        Assert-Equal 1 $problems.Count ('alleen de koppeling op ' + $path)
    }
}

Invoke-ImageTest -Name 'Beschermde paden: de eigenaar moet SYSTEM, Administrators of TrustedInstaller zijn' -Action {
    $student = 'S-1-5-21-1-2-3-1001'
    foreach ($owner in $users, $everyone, $authenticated, $student, '') {
        $problems = Get-Problems -Overrides @{ $app = (New-Info -Owner $owner) }
        $shown = $owner
        if (-not $shown) { $shown = 'unknown' }
        Assert-True ($problems -contains ('owner:' + $shown + ':' + $app)) ('eigenaar ' + $shown + ' (kreeg ' + ($problems -join '; ') + ')')
    }
    Assert-Equal 0 (Get-Problems -Overrides @{ $app = (New-Info -Owner $administrators) }).Count 'Administrators'
    Assert-Equal 0 (Get-Problems -Overrides @{ $app = (New-Info -Owner $student) } -TrustedOwner @($student)).Count 'een extra eigenaar (alleen voor tests)'
    $trusted = Get-RiseTrustedOwnerSids
    Assert-True ($trusted -contains $system -and $trusted -contains $administrators) 'SYSTEM en Administrators'
    $installer = $null
    try { $installer = (New-Object System.Security.Principal.NTAccount('NT SERVICE\TrustedInstaller')).Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { Write-Verbose 'TrustedInstaller niet op te zoeken' }
    if ($installer) {
        Assert-True ($trusted -contains $installer) 'TrustedInstaller'
        Assert-Equal 0 (Get-Problems -Overrides @{ $app = (New-Info -Owner $installer) }).Count 'een map van TrustedInstaller'
    }
}

Invoke-ImageTest -Name 'Beschermde paden: ontbrekend pad, pad buiten Program Files, Root en een pad met ..' -Action {
    $missing = Get-Problems -Overrides @{ $file = (New-Info -Exists $false) }
    Assert-Equal ('missing:' + $file) ($missing -join '|') 'een ontbrekend bestand stopt de controle'
    $fake = New-FakeProvider -Overrides @{ $file = (New-Info -Exists $false) }
    [void] (Test-RiseProtectedPath -Path $file -Provider $fake.Provider)
    Assert-Equal 1 $fake.Calls.Count 'na een ontbrekend bestand worden de mappen niet gelezen'

    $outside = Test-RiseProtectedPath -Path 'C:\Tools\app.exe' -Provider { param($Item) New-Info }
    Assert-True (-not $outside.Ok -and $outside.Problems[0] -eq 'outside-root:C:\Tools\app.exe') 'een pad buiten Program Files'
    $near = Test-RiseProtectedPath -Path 'C:\Program Files Extra\app.exe' -Provider { param($Item) New-Info }
    Assert-True (-not $near.Ok) 'een map met dezelfde beginletters telt niet'

    $custom = New-Object System.Collections.Generic.List[string]
    $provider = { param($Item) [void] $custom.Add($Item); New-Info }.GetNewClosure()
    $withRoot = Test-RiseProtectedPath -Path 'D:\Programma\Map\app.exe' -Root 'D:\Programma' -Provider $provider
    Assert-True $withRoot.Ok 'een eigen Root'
    Assert-Equal 'D:\Programma\Map\app.exe|D:\Programma\Map|D:\Programma' ($custom -join '|') 'de keten stopt bij Root'
    $escape = Test-RiseProtectedPath -Path 'C:\Program Files\Vendor\..\..\Windows\System32\cmd.exe' -Provider { param($Item) New-Info }
    Assert-True (-not $escape.Ok -and $escape.Problems[0] -like 'outside-root:*') 'met .. wordt het pad eerst genormaliseerd: dit ligt buiten Program Files'
    $upper = Test-RiseProtectedPath -Path 'c:\PROGRAM FILES\vendor\app.exe' -Provider { param($Item) New-Info }
    Assert-True $upper.Ok 'hoofdletters maken niets uit'

    $nullInfo = Test-RiseProtectedPath -Path $file -Provider { param($Item) $null }
    Assert-True (-not $nullInfo.Ok) 'een provider zonder gegevens is geen bewijs'
    Assert-Throws { Test-RiseProtectedPath -Path $file -Provider { param($Item) throw 'toegang geweigerd' } } 'toegang geweigerd' 'een fout van de provider stopt de controle (apply-profile faalt dan)'
}

Invoke-ImageTest -Name 'Beschermde paden: echte tijdelijke mappen (eigenaar, rechten en koppelingen uit het bestandssysteem)' -Action {
    $workspace = New-RuntimeWorkspace
    $junction = $null
    try {
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $sidAdministrators = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $sidUsers = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $sidEveryone = New-Object System.Security.Principal.SecurityIdentifier('S-1-1-0')
        $inherit = [System.Security.AccessControl.InheritanceFlags] 'ContainerInherit, ObjectInherit'
        $none = [System.Security.AccessControl.PropagationFlags]::None
        $allow = [System.Security.AccessControl.AccessControlType]::Allow
        $newRoot = {
            param([string] $Name)
            $base = Join-Path $workspace $Name
            New-Item -ItemType Directory -Path $base | Out-Null
            $rootDirectory = New-Object System.IO.DirectoryInfo($base)
            $acl = $rootDirectory.GetAccessControl()
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in $sidSystem, $sidAdministrators, $me) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inherit, $none, $allow)))
            }
            $rootDirectory.SetAccessControl($acl)
            $appDirectory = Join-Path $base 'Vendor\App'
            New-Item -ItemType Directory -Path $appDirectory -Force | Out-Null
            $exe = Join-Path $appDirectory 'app.exe'
            [IO.File]::WriteAllText($exe, 'x')
            return @{ Root = $base; Vendor = (Join-Path $base 'Vendor'); App = $appDirectory; File = $exe }
        }.GetNewClosure()

        # De eigen gegevens van het bestandssysteem.
        $tree = & $newRoot 'schoon'
        $info = Get-RisePathSecurity -Path $tree.File
        Assert-True ($info.Exists -and -not $info.IsDirectory -and -not $info.ReparsePoint) 'een gewoon bestand'
        Assert-True ($info.Owner -match '\AS-1-') 'de eigenaar is een SID'
        $mine = @($info.Rules | Where-Object { $_.Sid -eq $me.Value })
        Assert-True ($mine.Count -ge 1 -and (($mine[0].Rights -band 0x1F01FF) -eq 0x1F01FF)) 'de regel van de eigen gebruiker: volledige controle'
        Assert-True (@($info.Rules | Where-Object { $_.Sid -eq 'S-1-5-32-545' }).Count -eq 0) 'geen regel voor Users in de testmap'
        $directory = Get-RisePathSecurity -Path $tree.Vendor
        Assert-True ($directory.Exists -and $directory.IsDirectory) 'een map'
        Assert-True (-not (Get-RisePathSecurity -Path (Join-Path $tree.Root 'bestaat-niet.exe')).Exists) 'een pad dat er niet is'

        $clean = Test-RiseProtectedPath -Path $tree.File -Root $tree.Root -TrustedOwner @($me.Value)
        Assert-True $clean.Ok ('een schone boom: ' + ($clean.Problems -join '; '))

        # Users mogen schrijven in de map Vendor: een fout op die map en op wat daaronder erft.
        $tree = & $newRoot 'users'
        $vendorInfo = New-Object System.IO.DirectoryInfo($tree.Vendor)
        $acl = $vendorInfo.GetAccessControl()
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidUsers, [System.Security.AccessControl.FileSystemRights]::Modify, $inherit, $none, $allow)))
        $vendorInfo.SetAccessControl($acl)
        $result = Test-RiseProtectedPath -Path $tree.File -Root $tree.Root -TrustedOwner @($me.Value)
        Assert-True (-not $result.Ok) 'Users met Modify op een map erboven'
        Assert-True ($result.Problems -contains ('writable:Users:' + $tree.Vendor)) ('de map Vendor wordt genoemd: ' + ($result.Problems -join '; '))

        # Everyone mag het bestand zelf schrijven.
        $tree = & $newRoot 'iedereen'
        $fileInfo = New-Object System.IO.FileInfo($tree.File)
        $acl = $fileInfo.GetAccessControl()
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidEveryone, [System.Security.AccessControl.FileSystemRights]::Write, $allow)))
        $fileInfo.SetAccessControl($acl)
        $result = Test-RiseProtectedPath -Path $tree.File -Root $tree.Root -TrustedOwner @($me.Value)
        Assert-Equal ('writable:Everyone:' + $tree.File) ($result.Problems -join '|') 'alleen het bestand wordt genoemd'

        # De eigenaar is een gewone gebruiker: zonder TrustedOwner is dat een fout, ook als verder alles klopt.
        $tree = & $newRoot 'eigenaar'
        $owned = Get-RisePathSecurity -Path $tree.File
        if (@('S-1-5-18', 'S-1-5-32-544') -notcontains $owned.Owner) {
            $strict = Test-RiseProtectedPath -Path $tree.File -Root $tree.Root
            Assert-True ($strict.Problems -contains ('owner:' + $owned.Owner + ':' + $tree.File)) 'een eigenaar die geen beheerder is, is een fout'
        }

        # Een junction in het pad.
        $tree = & $newRoot 'koppeling'
        $junction = Join-Path $tree.Root 'Link'
        New-Item -ItemType Junction -Path $junction -Value $tree.Vendor | Out-Null
        $result = Test-RiseProtectedPath -Path (Join-Path $junction 'App\app.exe') -Root $tree.Root -TrustedOwner @($me.Value)
        Assert-True (-not $result.Ok) 'een pad via een junction'
        Assert-True ($result.Problems -contains ('reparse:' + $junction)) ('de junction wordt genoemd: ' + ($result.Problems -join '; '))
        Assert-True ((Get-RisePathSecurity -Path $junction).ReparsePoint) 'de lezer ziet de junction'
    }
    finally {
        if ($junction -and [System.IO.Directory]::Exists($junction)) { [System.IO.Directory]::Delete($junction) }
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
