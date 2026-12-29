Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Hij verandert niets aan deze machine:
# de vergelijking gebruikt nepgegevens en de echte providers lezen alleen.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$vmDirectory = Join-Path (Get-ImageRoot) 'build\vm'
. (Join-Path $vmDirectory 'Inventory.ps1')

function New-Snapshot {
    param([hashtable] $Items = @{})

    $provider = @{}
    foreach ($category in $script:RiseInventoryCategories) {
        $list = @()
        if ($Items.ContainsKey($category)) { $list = @($Items[$category]) }
        $captured = $list
        $provider[$category] = { $captured }.GetNewClosure()
    }
    return Get-RiseInventory -Provider $provider
}

function New-Declares {
    param([hashtable] $Values = @{})
    return [pscustomobject] $Values
}

Invoke-ImageTest -Name 'Scripts voor de VM: alleen ASCII, geldige syntaxis van Windows PowerShell 5.1 en geen syntaxis van PowerShell 7' -Action {
    $files = @(Get-ChildItem -LiteralPath $vmDirectory -Filter '*.ps1' -File)
    Assert-True ($files.Count -ge 3) 'Inventory.ps1, Install-Payload.ps1 en Install-Packs.ps1'
    foreach ($file in $files) {
        foreach ($byte in [IO.File]::ReadAllBytes($file.FullName)) {
            if ($byte -gt 127) { throw "$($file.Name) bevat een teken buiten ASCII" }
        }
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
        Assert-True ($errors.Count -eq 0) "syntaxisfout in $($file.Name)"
        $sevenOnly = @($ast.FindAll({
                    param($node)
                    $name = $node.GetType().Name
                    return ($name -eq 'TernaryExpressionAst' -or $name -eq 'PipelineChainAst')
                }, $true))
        Assert-True ($sevenOnly.Count -eq 0) "syntaxis van PowerShell 7 in $($file.Name)"
        foreach ($token in $tokens) {
            Assert-True ($token.Text -notin '??', '??=', '?.', '?[') "operator van PowerShell 7 in $($file.Name)"
        }
        $text = [IO.File]::ReadAllText($file.FullName)
        Assert-True ($text -match 'Set-StrictMode -Version Latest') "$($file.Name) gebruikt StrictMode"
    }
}

Invoke-ImageTest -Name 'Inventaris: een snapshot heeft alle categorieen, gesorteerd en zonder dubbelen' -Action {
    $snapshot = New-Snapshot -Items @{ Services = @('b|Auto|x', 'a|Auto|y', 'a|Auto|y') }
    foreach ($category in $script:RiseInventoryCategories) {
        Assert-True ($null -ne $snapshot.PSObject.Properties[$category]) "categorie $category"
    }
    Assert-Equal 'a|Auto|y,b|Auto|x' (@($snapshot.Services) -join ',') 'gesorteerd en uniek'
    Assert-Equal 0 @($snapshot.Drivers).Count 'lege categorie'
}

Invoke-ImageTest -Name 'Vergelijking: gelijk is goed; een nieuw ongenoemd onderdeel laat de build mislukken' -Action {
    $before = New-Snapshot -Items @{ Services = @('wuauserv|Manual|c:\windows\x') }
    $same = Compare-RiseInventory -Before $before -After $before -Declares (New-Declares)
    Assert-True $same.Ok 'gelijk is goed'
    Assert-Equal 0 @($same.Changes).Count 'geen wijzigingen'

    $after = New-Snapshot -Items @{ Services = @('wuauserv|Manual|c:\windows\x', 'EvilSvc|Auto|c:\program files\evil.exe') }
    $result = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-True (-not $result.Ok) 'een nieuwe service zonder verklaring is een fout'
    Assert-Equal 1 @($result.Undeclared).Count 'een ongenoemde wijziging'
    Assert-True ($result.Messages[0] -match 'Ongenoemde wijziging in services: toegevoegd EvilSvc') 'duidelijke melding'
}

Invoke-ImageTest -Name 'Vergelijking: genoemde wijzigingen zijn goed, ook zonder hoofdletters en met het pad van de taak' -Action {
    $before = New-Snapshot
    $after = New-Snapshot -Items @{
        Services = @('MatlabSvc|Auto|c:\program files\matlab\svc.exe')
        ScheduledTasks = @('\Vendor\Updater|c:\program files\v\u.exe')
        StartupKeys = @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\VendorTray|c:\program files\v\tray.exe')
        LocalUsers = @('user:svc-matlab|True')
        FirewallRules = @('Vendor licence|Outbound|Allow|True|{abc}')
        Drivers = @('vendordrv|c:\windows\system32\drivers\vendor.sys')
    }
    $declares = New-Declares @{
        services = @('matlabsvc')
        scheduledTasks = @('Updater')
        startupKeys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\VendorTray')
        localUsers = @('svc-matlab')
        firewallRules = @('Vendor licence')
        drivers = @('vendordrv')
    }
    $result = Compare-RiseInventory -Before $before -After $after -Declares $declares
    Assert-True $result.Ok 'alles is genoemd'
    Assert-Equal 6 @($result.Changes).Count 'zes genoemde wijzigingen'
    $partial = New-Declares @{ services = @('matlabsvc') }
    $notAll = Compare-RiseInventory -Before $before -After $after -Declares $partial
    Assert-True (-not $notAll.Ok) 'wat niet genoemd is, telt als fout'
    Assert-Equal 5 @($notAll.Undeclared).Count 'vijf ongenoemd'
}

Invoke-ImageTest -Name 'Vergelijking: beleidsbestanden, WMI en rechten in de RISE-mappen zijn nooit te noemen; een programma alleen met zijn exacte pad onder C:\ProgramData' -Action {
    $policy = 'c:\windows\system32\grouppolicy\machine\registry.pol|aaaa'
    $acl = 'c:\rise|D:P(A;;FA;;;SY)'
    $before = New-Snapshot -Items @{ PolicyFiles = @($policy); RiseAcls = @($acl) }
    $cases = @(
        @{ Label = 'beleidsbestanden'; After = @{ PolicyFiles = @('c:\windows\system32\grouppolicy\machine\registry.pol|bbbb'); RiseAcls = @($acl) } },
        @{ Label = 'WMI-abonnementen'; After = @{ PolicyFiles = @($policy); RiseAcls = @($acl); WmiSubscriptions = @('__EventFilter:Evil') } },
        @{ Label = 'programma'; After = @{ PolicyFiles = @($policy); RiseAcls = @($acl); Executables = @('exe:C:\Tools\x.exe|10') } },
        @{ Label = 'RISE-mappen'; After = @{ PolicyFiles = @($policy); RiseAcls = @('c:\rise|D:P(A;;FA;;;SY)(A;;FA;;;BU)') } }
    )
    # Een naam die bij geen enkel item past: alleen een programma kan nu een eigen sleutel (executables) hebben, en die is een exact pad.
    $declares = New-Declares @{ services = @('*'); policyFiles = @('x'); wmiSubscriptions = @('x'); executables = @('x'); riseAcls = @('x') }
    foreach ($case in $cases) {
        $result = Compare-RiseInventory -Before $before -After (New-Snapshot -Items $case.After) -Declares $declares
        Assert-True (-not $result.Ok) "een wijziging in $($case.Label) kan een pakket niet noemen"
        Assert-True (($result.Messages -join ' ') -match [regex]::Escape($case.Label)) "de melding noemt $($case.Label)"
    }
}

Invoke-ImageTest -Name 'Vergelijking: een programma onder C:\ProgramData (Office zet ClickToRun\...\integrator.exe) is te noemen met zijn exacte pad; een ander programma, een map of een ander pad niet' -Action {
    $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
    $before = New-Snapshot
    $after = New-Snapshot -Items @{ Executables = @("exe:$integrator|6844752") }

    $undeclared = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-True (-not $undeclared.Ok) 'zonder verklaring is een nieuw programma een fout'
    Assert-True ($undeclared.Messages[0] -match 'programma''s buiten Program Files: toegevoegd exe:C:\\ProgramData\\Microsoft\\ClickToRun\\.*integrator\.exe') 'de melding noemt het programma'
    Assert-True ($undeclared.Messages[0] -match 'declares\.executables') 'en zegt hoe je het noemt'

    $declared = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares @{ executables = @($integrator.ToLowerInvariant()) })
    Assert-True $declared.Ok 'het exacte pad is genoemd, ook zonder hoofdletters'
    Assert-Equal 1 @($declared.Changes).Count 'een genoemde wijziging'

    # Wordt het bestand door het pakket vervangen (een andere grootte), dan is dat dezelfde genoemde wijziging.
    $existing = New-Snapshot -Items @{ Executables = @("exe:$integrator|100") }
    $replaced = Compare-RiseInventory -Before $existing -After $after -Declares (New-Declares @{ executables = @($integrator) })
    Assert-True $replaced.Ok 'een vervangen bestand met hetzelfde pad is genoemd'

    # Een tweede programma in dezelfde map, een andere map en een map zelf blijven ongenoemd.
    $other = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\andere.exe'
    $mixed = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Executables = @("exe:$integrator|1", "exe:$other|2", 'dir:C:\Vendor') }) -Declares (New-Declares @{ executables = @($integrator, 'C:\Vendor') })
    Assert-True (-not $mixed.Ok) 'wat niet genoemd is, blijft een fout'
    Assert-Equal 2 @($mixed.Undeclared).Count 'het andere programma en de map'
    Assert-True (($mixed.Messages -join ' ') -match 'andere\.exe' -and ($mixed.Messages -join ' ') -match 'dir:C:\\Vendor') 'de meldingen noemen allebei'
    $tools = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Executables = @('exe:C:\Tools\x.exe|1') }) -Declares (New-Declares @{ executables = @($integrator) })
    Assert-True (-not $tools.Ok -and $tools.Messages[0] -notmatch 'declares\.executables') 'een programma buiten ProgramData wijst niet naar een sleutel die het niet kan noemen'
}
function New-CacheItem {
    param([string] $Relative, [int] $Size = 100)
    return ('exe:C:\ProgramData\Package Cache\' + $Relative + '|' + $Size)
}

Invoke-ImageTest -Name 'Package Cache: een bestand is genoemd met alleen zijn bestandsnaam (declares.packageCache), in elke map eronder, zonder letters te onderscheiden en alleen als beheerders het kunnen wijzigen' -Action {
    $exe = New-CacheItem '{00000000-0000-0000-0000-000000000101}\VC_redist.x64.exe' 630176
    $msi = New-CacheItem '{00000000-0000-0000-0000-000000000201}v14.50.35719\packages\vcRuntimeMinimum_amd64\vc_runtimeMinimum_x64.msi' 212992
    $before = New-Snapshot
    $after = New-Snapshot -Items @{ Executables = @($exe, $msi) }

    $undeclared = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-True (-not $undeclared.Ok) 'zonder verklaring zijn het ongenoemde programma''s'
    Assert-Equal 2 @($undeclared.Undeclared).Count 'twee ongenoemde bestanden'
    Assert-True ($undeclared.Messages[0] -match 'declares\.packageCache van pack\.json' -and $undeclared.Messages[0] -notmatch 'declares\.executables') 'de melding wijst naar declares.packageCache en niet naar het exacte pad'

    $reads = New-Object System.Collections.Generic.List[string]
    $adminOnly = { param($Path, $Root) $reads.Add($Path + '|' + $Root); return @() }.GetNewClosure()
    $declares = New-Declares @{ packageCache = @('vc_redist.x64.EXE', 'VC_RUNTIMEMINIMUM_X64.MSI') }
    $declared = Compare-RiseInventory -Before $before -After $after -Declares $declares -PackageCacheAcl $adminOnly
    Assert-True $declared.Ok 'de bestandsnamen zijn genoemd, ook met andere hoofdletters, in elke map eronder'
    Assert-Equal 2 @($declared.Changes).Count 'twee genoemde wijzigingen'
    Assert-Equal 2 $reads.Count 'de rechten zijn voor elk genoemd bestand gelezen'
    Assert-Equal ($exe.Substring(4).Split('|')[0] + '|C:\ProgramData\Package Cache') $reads[0] 'het volledige pad van het bestand en de map van de cache als grens'

    # De rechten: een schrijfrecht voor Users maakt het bestand ongenoemd, en de melding zegt waarom.
    $writable = { param($Path, $Root) return @(($Root + '\x: Users kan schrijven (Modify, Synchronize)')) }
    $blocked = Compare-RiseInventory -Before $before -After $after -Declares $declares -PackageCacheAcl $writable
    Assert-True (-not $blocked.Ok) 'een schrijfrecht voor Users: niet genoemd'
    Assert-Equal 2 @($blocked.Undeclared).Count 'beide bestanden'
    Assert-True ($blocked.Messages[0] -match 'declares\.packageCache, maar niet alleen beheerders kunnen dit bestand of een map erboven wijzigen: C:\\ProgramData\\Package Cache\\x: Users kan schrijven') 'de melding noemt het probleem met de rechten'
}

Invoke-ImageTest -Name 'Package Cache: wat niet genoemd is, buiten de cache ligt, direct onder de cache staat of een .. bevat, blijft ongenoemd; de rechten worden alleen voor een genoemde naam gelezen' -Action {
    $before = New-Snapshot
    $reads = New-Object System.Collections.Generic.List[string]
    $adminOnly = { param($Path, $Root) $reads.Add($Path); return @() }.GetNewClosure()
    $declares = New-Declares @{ packageCache = @('vc_runtimeMinimum_x64.msi'); executables = @('C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000301}\exact.exe') }
    $cases = @(
        @{ Label = 'een andere naam in de cache'; Item = (New-CacheItem '{00000000-0000-0000-0000-000000000101}\evil.exe'); Hint = 'alleen de bestandsnaam in declares\.packageCache' },
        @{ Label = 'een genoemde naam direct onder de cache (geen map erboven)'; Item = (New-CacheItem 'vc_runtimeMinimum_x64.msi'); Hint = 'declares\.executables' },
        @{ Label = 'een genoemde naam buiten de cache'; Item = 'exe:C:\ProgramData\Vendor\x\vc_runtimeMinimum_x64.msi|1'; Hint = 'declares\.executables' },
        @{ Label = 'een genoemde naam met een .. in het pad'; Item = (New-CacheItem 'x\..\vc_runtimeMinimum_x64.msi'); Hint = 'declares\.executables' },
        @{ Label = 'een genoemde naam met een lege deel in het pad'; Item = (New-CacheItem 'x\\vc_runtimeMinimum_x64.msi'); Hint = 'declares\.executables' },
        @{ Label = 'een andere map met dezelfde beginletters'; Item = 'exe:C:\ProgramData\Package Cache2\x\vc_runtimeMinimum_x64.msi|1'; Hint = 'declares\.executables' },
        @{ Label = 'een map in de cache'; Item = 'dir:C:\ProgramData\Package Cache\x\vc_runtimeMinimum_x64.msi'; Hint = '' }
    )
    foreach ($case in $cases) {
        $result = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Executables = @($case.Item) }) -Declares $declares -PackageCacheAcl $adminOnly
        Assert-True (-not $result.Ok) "ongenoemd: $($case.Label)"
        if ($case.Hint) { Assert-True ($result.Messages[0] -match $case.Hint) "de melding voor $($case.Label): $($result.Messages[0])" }
    }
    Assert-Equal 0 $reads.Count 'de rechten zijn voor geen van deze bestanden gelezen'

    # Het exacte pad van declares.executables blijft werken voor een bestand in de cache, zonder de rechten te lezen.
    $exact = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Executables = @((New-CacheItem '{00000000-0000-0000-0000-000000000301}\exact.exe')) }) -Declares $declares -PackageCacheAcl $adminOnly
    Assert-True $exact.Ok 'het exacte pad is genoemd'
    Assert-Equal 0 $reads.Count 'en dan zijn de rechten niet gelezen'

    # Vervangt het pakket een genoemd bestand (nieuwe grootte) of verdwijnt een genoemd bestand, dan zijn beide kanten genoemd; een bestand dat er niet meer is, heeft geen rechten om te lezen.
    $old = New-CacheItem '{00000000-0000-0000-0000-000000000401}\x\vc_runtimeMinimum_x64.msi' 100
    $new = New-CacheItem '{00000000-0000-0000-0000-000000000402}\x\vc_runtimeMinimum_x64.msi' 200
    $replaced = Compare-RiseInventory -Before (New-Snapshot -Items @{ Executables = @($old) }) -After (New-Snapshot -Items @{ Executables = @($new) }) -Declares $declares -PackageCacheAcl $adminOnly
    Assert-True $replaced.Ok 'een vervangen bestand: het oude (verwijderd) en het nieuwe (toegevoegd) zijn genoemd'
    Assert-Equal 2 @($replaced.Changes).Count 'twee kanten'
    Assert-Equal 1 $reads.Count 'alleen het nieuwe bestand heeft rechten om te lezen'
}

Invoke-ImageTest -Name 'Package Cache: Get-RiseAdminOnlyProblem keurt een bestand alleen goed als het en elke map erboven tot de cache alleen door beheerders, SYSTEM en TrustedInstaller te wijzigen is' -Action {
    $root = 'C:\ProgramData\Package Cache'
    $folder = $root + '\{00000000-0000-0000-0000-000000000101}v14.50'
    $file = $folder + '\packages\x\vc.msi'
    $admin = 'S-1-5-32-544'
    $system = 'S-1-5-18'
    $installer = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
    $users = 'S-1-5-32-545'
    function New-Rule {
        param([string] $Sid, [int] $Rights, [bool] $Allow = $true, [bool] $InheritOnly = $false)
        return [pscustomobject]@{ Sid = $Sid; Allow = $Allow; Rights = $Rights; InheritOnly = $InheritOnly; Text = ('rechten ' + $Rights) }
    }
    $full = 2032127
    $readExecute = 1179817
    $modify = 1245631
    $standard = @((New-Rule $admin $full), (New-Rule $system $full), (New-Rule $users $readExecute), (New-Rule 'S-1-1-0' $readExecute))
    function Get-Problems {
        param([hashtable] $Table, [string] $Path = $file, [string] $Top = $root)
        $captured = $Table
        $reader = { param($Target) if (-not $captured.ContainsKey($Target)) { throw 'geen toegang' }; return $captured[$Target] }.GetNewClosure()
        return , @(Get-RiseAdminOnlyProblem -Path $Path -Root $Top -Reader $reader)
    }
    function New-Table {
        param([object[]] $Rules = $standard, [string] $Owner = $admin, [hashtable] $Override = @{})
        $table = @{}
        foreach ($path in @($file, ($folder + '\packages\x'), ($folder + '\packages'), $folder, $root)) {
            $table[$path] = [pscustomobject]@{ Owner = $Owner; Rules = $Rules }
        }
        foreach ($key in $Override.Keys) { $table[$key] = $Override[$key] }
        return $table
    }

    Assert-Equal 0 (Get-Problems (New-Table)).Count 'beheerders en SYSTEM schrijven, Users en Everyone lezen en uitvoeren: goed'
    Assert-Equal 0 (Get-Problems (New-Table -Owner $installer)).Count 'TrustedInstaller als eigenaar is goed'
    Assert-Equal 0 (Get-Problems (New-Table -Owner $system)).Count 'SYSTEM als eigenaar is goed'

    $usersModify = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule $users $modify)) }
    $problems = Get-Problems (New-Table -Override @{ ($folder + '\packages') = $usersModify })
    Assert-Equal 1 $problems.Count 'een map met een schrijfrecht voor Users: een probleem'
    Assert-True ($problems[0] -match '^C:\\ProgramData\\Package Cache\\\{00000000-0000-0000-0000-000000000101\}v14\.50\\packages: Users kan schrijven') "met de map en de groep: $($problems[0])"

    $usersWrite = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule $users 2)) }
    Assert-Equal 1 (Get-Problems (New-Table -Override @{ $file = $usersWrite })).Count 'alleen WriteData (een bestand aanmaken of schrijven) telt al'
    $authenticated = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule 'S-1-5-11' 65536)) }
    $named = Get-Problems (New-Table -Override @{ $root = $authenticated })
    Assert-True ($named.Count -eq 1 -and $named[0] -match 'Authenticated Users kan schrijven') 'ook Delete telt, ook voor de cache zelf, en de groep heeft een naam'
    $unknown = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule 'S-1-5-21-1-2-3-1001' $modify)) }
    $other = Get-Problems (New-Table -Override @{ $file = $unknown })
    Assert-True ($other.Count -eq 1 -and $other[0] -match 'S-1-5-21-1-2-3-1001 kan schrijven') 'een onbekende SID die kan schrijven is een probleem (de lijst met toegestane schrijvers is gesloten)'

    $inheritOnly = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule $users $modify $true $true)) }
    Assert-Equal 0 (Get-Problems (New-Table -Override @{ $folder = $inheritOnly })).Count 'een regel die alleen voor onderliggende objecten geldt (InheritOnly) telt niet: elk object heeft zijn eigen lijst'
    $deny = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule $users $modify $false)) }
    Assert-Equal 0 (Get-Problems (New-Table -Override @{ $folder = $deny })).Count 'een weigerregel telt niet'
    $attributes = [pscustomobject]@{ Owner = $admin; Rules = @($standard + (New-Rule $users 256)) }
    Assert-Equal 0 (Get-Problems (New-Table -Override @{ $folder = $attributes })).Count 'WriteAttributes alleen verandert geen inhoud en telt niet'

    $userOwner = [pscustomobject]@{ Owner = 'S-1-5-21-1-2-3-1001'; Rules = $standard }
    $owned = Get-Problems (New-Table -Override @{ $folder = $userOwner })
    Assert-True ($owned.Count -eq 1 -and $owned[0] -match 'de eigenaar is S-1-5-21-1-2-3-1001') 'een eigenaar die geen beheerder is, kan de rechten zelf veranderen'
    $noOwner = [pscustomobject]@{ Owner = ''; Rules = $standard }
    Assert-True (@((Get-Problems (New-Table -Override @{ $file = $noOwner })) -match 'de eigenaar is onbekend').Count -ge 1) 'een eigenaar die niet te lezen is, is een probleem'

    $table = New-Table
    $table.Remove($folder)
    $unreadable = Get-Problems $table
    Assert-True ($unreadable.Count -ge 1 -and $unreadable[0] -match 'niet te lezen \(geen toegang\)') 'een lijst die niet te lezen is, is een probleem'
    $outside = Get-Problems (New-Table) -Path 'C:\ProgramData\Elders\x\vc.msi' -Top $root
    Assert-True ($outside.Count -ge 1 -and @(@($outside) -match 'ligt niet onder').Count -ge 1) 'een pad buiten de cache is een probleem'
}

Invoke-ImageTest -Name 'Package Cache: de echte leeser (Get-Acl) geeft eigenaar en regels als eenvoudige gegevens en ziet een schrijfrecht voor Users op een tijdelijke map' -Action {
    $work = New-TestWorkspace
    try {
        $folder = Join-Path $work 'versie'
        New-Item -ItemType Directory -Path $folder | Out-Null
        $file = Join-Path $folder 'vc.msi'
        [System.IO.File]::WriteAllBytes($file, [byte[]] (1, 2, 3))
        $snapshot = Get-RiseAclSnapshot -Path $folder
        Assert-True ($snapshot.Owner -match '^S-1-[0-9]+-') ('de eigenaar is een SID: ' + $snapshot.Owner)
        Assert-True (@($snapshot.Rules).Count -gt 0) 'de map heeft regels'
        foreach ($rule in @($snapshot.Rules)) {
            Assert-True ($rule.Sid -match '^S-1-') 'elke regel heeft een SID'
            Assert-True ($rule.Rights -is [int] -and $rule.Allow -is [bool] -and $rule.InheritOnly -is [bool]) 'en het recht als getal'
        }
        $acl = Get-Acl -LiteralPath $folder
        $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
        Set-Acl -LiteralPath $folder -AclObject $acl
        $problems = @(Get-RiseAdminOnlyProblem -Path $file -Root $work)
        Assert-True (@($problems | Where-Object { $_ -match 'Users kan schrijven' }).Count -ge 1) ('het schrijfrecht voor Users is gevonden: ' + ($problems -join ' | '))
    }
    finally { Remove-TestWorkspace -Path $work }
}

Invoke-ImageTest -Name 'Overzicht: alle ongenoemde wijzigingen van de eerste Office-bouw (run 52412232208: acht taken en zes bestanden in de Package Cache) in drie regels, zonder GUID' -Action {
    $items = @(
        (New-CacheItem '{00000000-0000-0000-0000-000000000101}\VC_redist.x86.exe' 629528),
        (New-CacheItem '{00000000-0000-0000-0000-000000000102}\VC_redist.x64.exe' 630176),
        (New-CacheItem '{00000000-0000-0000-0000-000000000201}v14.50.35719\packages\vcRuntimeMinimum_x86\vc_runtimeMinimum_x86.msi' 204800),
        (New-CacheItem '{00000000-0000-0000-0000-000000000202}v14.50.35719\packages\vcRuntimeMinimum_amd64\vc_runtimeMinimum_x64.msi' 212992),
        (New-CacheItem '{00000000-0000-0000-0000-000000000203}v14.50.35719\packages\vcRuntimeAdditional_x86\vc_runtimeAdditional_x86.msi' 204800),
        (New-CacheItem '{00000000-0000-0000-0000-000000000204}v14.50.35719\packages\vcRuntimeAdditional_amd64\vc_runtimeAdditional_x64.msi' 212992))
    $tasks = @('Office Actions Server', 'Office Background Push Maintenance', 'Office Feature Updates C2R Client', 'Office Feature Updates C2R Client Logon',
        'Office Performance Monitor', 'Office Serviceability Manager', 'Office Startup Maintenance', 'Office Subscription Maintenance') | ForEach-Object { '\Microsoft\Office\' + $_ + '|C:\x.exe' }
    $result = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ ScheduledTasks = $tasks; Executables = $items }) -Declares (New-Declares)
    Assert-Equal 14 @($result.Undeclared).Count 'veertien ongenoemde wijzigingen'
    $lines = @(Get-RiseUndeclaredSummary -Undeclared $result.Undeclared)
    Assert-Equal 3 $lines.Count 'een kopregel en een regel per groep'
    Assert-Equal 'OVERZICHT ongenoemd (alles in een keer): 14 stuks in 2 groepen' $lines[0] 'de kopregel met het totaal'
    Assert-True ($lines[1] -cmatch '\A  geplande taken toegevoegd, \\Microsoft\\Office \(8\): Office [^;]+; Office [^;]+; Office [^;]+; en 5 meer\z') "de taken: een groep van acht met drie namen`n$($lines[1])"
    Assert-True ($lines[2] -cmatch '\A  programma''s buiten Program Files toegevoegd, C:\\ProgramData\\Package Cache \(6\): [^;]+; [^;]+; [^;]+; en 3 meer\z') "de bestanden: een groep van zes, de map zonder GUID`n$($lines[2])"
    foreach ($line in $lines) {
        Assert-True ($line.Length -le 220 -and $line -cmatch '\A[\x20-\x7e]+\z') "alleen ASCII en kort genoeg voor de samenvatting van de pijplijn: $line"
        Assert-True ($line -notmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-' -and $line -notmatch '0000') "geen GUID: $line"
    }
    Assert-Equal 0 @(Get-RiseUndeclaredSummary -Undeclared @()).Count 'zonder wijzigingen geen overzicht'
    Assert-Equal 0 @(Get-RiseUndeclaredSummary -Undeclared $null).Count 'ook niet met $null'
}

Invoke-ImageTest -Name 'Overzicht: hoogstens zes regels (de pijplijn toont zes regels van de uitvoerder), de rest als een regel met het aantal; met meer ruimte alle groepen; namen en mappen zijn kort, ASCII en zonder GUID' -Action {
    $items = @{
        Services = @(1..3 | ForEach-Object { "Svc$_|Auto|C:\x.exe|LocalSystem" })
        ScheduledTasks = @('\Vendor\Taak1|x', '\Vendor\Taak2|x')
        StartupKeys = @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\A|x')
        LocalUsers = @('user:eve|True', 'admin:eve')
        FirewallRules = @('Regel|Outbound|Allow|True|{00000000-0000-0000-0000-000000000001}')
        Drivers = @('drv|C:\x.sys')
        WmiSubscriptions = @('__EventFilter:Evil')
        Executables = @(
            'exe:C:\Tools\a.exe|1',
            'exe:C:\ProgramData\Vendor\b.exe|2',
            'dir:C:\Vendor',
            ('exe:C:\ProgramData\Lang\' + ('n' * 100) + '.exe|3'),
            'exe:C:\ProgramData\Vendor\{00000000-0000-0000-0000-000000000002}\c.exe|4',
            ('exe:C:\ProgramData\Vendor\' + [char] 233 + '.exe|5'))
    }
    $result = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items $items) -Declares (New-Declares)
    Assert-Equal 17 @($result.Undeclared).Count 'zeventien ongenoemde wijzigingen in elf groepen'
    $lines = @(Get-RiseUndeclaredSummary -Undeclared $result.Undeclared)
    Assert-Equal 6 $lines.Count 'zes regels: kop, vier groepen en een regel voor de rest'
    Assert-Equal 'OVERZICHT ongenoemd (alles in een keer): 17 stuks in 11 groepen' $lines[0] 'de kopregel'
    Assert-Equal '  services toegevoegd (3): Svc1; Svc2; Svc3' $lines[1] 'de grootste groep, zonder map; bij gelijk aantal gaat de categorie die in de inventaris voorop staat voor'
    Assert-True ($lines[2] -cmatch '\A  programma''s buiten Program Files toegevoegd, C:\\ProgramData\\Vendor \(3\): ') "de map zonder het GUID eronder: $($lines[2])"
    Assert-True ($lines[2].Contains('?.exe')) 'een teken buiten ASCII is een vraagteken'
    Assert-Equal '  en 7 stuks in 7 andere groepen: opstartsleutels, firewallregels, drivers, WMI-abonnementen, programma''s buiten Program Files' $lines[5] 'de rest staat als een regel met het aantal; 10 + 7 is het totaal'

    $wide = @(Get-RiseUndeclaredSummary -Undeclared $result.Undeclared -MaxLines 30)
    Assert-Equal 12 $wide.Count 'met meer ruimte staan alle elf groepen erin, zonder restregel'
    $text = $wide -join "`n"
    Assert-True ($text.Contains('  programma''s buiten Program Files toegevoegd, C:\ (1): Vendor (map)')) 'een map staat als naam met (map), onder de map van C:\'
    Assert-True ($text -cmatch '  programma''s buiten Program Files toegevoegd, C:\\ProgramData\\Lang \(1\): n{37}\.\.\.\r?(\n|$)') 'een naam van honderd tekens is ingekort tot 40'
    Assert-True ($text.Contains('  opstartsleutels toegevoegd, HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run (1): A')) 'een opstartsleutel toont zijn sleutel als map'
    Assert-True ($text.Contains('  lokale gebruikers en beheerders toegevoegd (2): ') -and $text.Contains('  firewallregels toegevoegd (1): Regel')) 'gebruikers en firewallregels hebben geen map; het GUID in de regel staat er niet'
    foreach ($line in @($lines) + @($wide)) {
        Assert-True ($line.Length -le 200 -and $line -cmatch '\A[\x20-\x7e]+\z') "kort en ASCII: $line"
        Assert-True ($line -notmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-') "geen GUID: $line"
    }

    # Een regel mag nooit langer zijn dan de grens, ook niet met lange mappen en drie lange namen.
    $long = @(1..3 | ForEach-Object { 'exe:C:\ProgramData\' + ('v' * 70) + '\' + ('x' * 60) + "$_.exe|1" })
    $limited = @(Get-RiseUndeclaredSummary -Undeclared (Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ Executables = $long }) -Declares (New-Declares)).Undeclared -MaxLength 120)
    Assert-Equal 2 $limited.Count 'een kopregel en een groep'
    foreach ($line in $limited) { Assert-True ($line.Length -le 120) "ingekort tot de grens: $($line.Length)" }
    Assert-True ($limited[1].EndsWith('...')) 'ingekort met puntjes'
}

Invoke-ImageTest -Name 'Vergelijking: een beheerder toevoegen en iets verwijderen tellen mee' -Action {
    $before = New-Snapshot -Items @{ Services = @('keep|Auto|x'); LocalUsers = @('user:alice|True') }
    $afterAdmin = New-Snapshot -Items @{ Services = @('keep|Auto|x'); LocalUsers = @('user:alice|True', 'admin:alice') }
    $result = Compare-RiseInventory -Before $before -After $afterAdmin -Declares (New-Declares @{ localUsers = @('alice') })
    Assert-True (-not $result.Ok) 'lid worden van de groep beheerders kan een pakket niet noemen'
    $afterRemoved = New-Snapshot -Items @{ LocalUsers = @('user:alice|True') }
    $removed = Compare-RiseInventory -Before $before -After $afterRemoved -Declares (New-Declares)
    Assert-True (-not $removed.Ok) 'een verwijderde service telt als ongenoemde wijziging'
    Assert-True ($removed.Messages[0] -match 'verwijderd keep') 'de melding zegt verwijderd'
}

Invoke-ImageTest -Name 'Vergelijking: werk van Windows zelf en opgegeven paden worden genegeerd' -Action {
    $before = New-Snapshot
    $after = New-Snapshot -Items @{
        ScheduledTasks = @('\Microsoft\Windows\UpdateOrchestrator\Schedule Scan|usoclient.exe')
        Executables = @('exe:C:\ProgramData\Microsoft\Windows Defender\Platform\4.18\MpCmdRun.exe|100', 'exe:C:\ProgramData\Vendor\setup.exe|5')
    }
    $result = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-Equal 1 @($result.Undeclared).Count 'alleen het programma van de leverancier blijft over'
    $ignored = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares) -IgnorePath @('C:\ProgramData\Vendor\')
    Assert-True $ignored.Ok 'een opgegeven pad telt niet mee'
}

Invoke-ImageTest -Name 'Vergelijking: de VM-agent en de extensies van Azure worden genegeerd, wat er net naast zit en het tijdelijke account van sysprep niet' -Action {
    $before = New-Snapshot
    $agent = New-Snapshot -Items @{
        Services = @(
            'WindowsAzureGuestAgent|Auto|"C:\WindowsAzure\GuestAgent_2.7.1\WindowsAzureGuestAgent.exe"',
            'WindowsAzureTelemetryService|Auto|"C:\WindowsAzure\GuestAgent_2.7.1\WindowsAzureTelemetryService.exe"',
            'RdAgent|Auto|"C:\WindowsAzure\GuestAgent_2.7.1\RdAgent.exe"'
        )
        Executables = @(
            'dir:C:\Packages', 'dir:C:\Packages\Plugins\Vendor.Ext', 'exe:C:\Packages\Plugins\Vendor.Ext\1.0\run.exe|9',
            'dir:C:\WindowsAzure', 'exe:C:\WindowsAzure\GuestAgent_2.7.1\agent.exe|9',
            'dir:C:\ProgramData\GuestConfig', 'exe:C:\ProgramData\GuestConfig\bin\gc.exe|9'
        )
    }
    $ok = Compare-RiseInventory -Before $before -After $agent -Declares (New-Declares)
    Assert-True $ok.Ok 'de VM-agent en wat de extensies in hun mappen zetten, telt niet mee'
    Assert-Equal 0 @($ok.Changes).Count 'ook niet als genoemde wijziging'

    $other = New-Snapshot -Items @{
        Services = @(
            'AzureMonitorAgent|Auto|"C:\Packages\Plugins\Microsoft.Azure.Monitor.AzureMonitorWindowsAgent\1.0\agent.exe"',
            'EvilSvc|Auto|C:\Program Files\Evil\evil.exe', 'Tools|Auto|C:\Tools\Packages\x.exe',
            'RdAgentEvil|Auto|C:\x.exe', 'WindowsAzureGuestAgentX|Auto|C:\x.exe'
        )
        Executables = @('dir:C:\PackagesExtra', 'exe:C:\Packages.exe|3', 'exe:C:\WindowsAzureX\a.exe|1', 'exe:C:\ProgramData\GuestConfigX\a.exe|1', 'exe:D:\Tools\Packages\a.exe|1')
        LocalUsers = @('user:rise-sysprep|True', 'admin:rise-sysprep')
    }
    $result = Compare-RiseInventory -Before $before -After $other -Declares (New-Declares)
    Assert-True (-not $result.Ok) 'wat er net naast zit, blijft zichtbaar'
    Assert-Equal 12 @($result.Undeclared).Count 'vijf diensten, vijf programmamappen en het tijdelijke account (gebruiker en beheerder)'
    Assert-Equal 2 @($result.Undeclared | Where-Object { $_.Category -eq 'LocalUsers' }).Count 'het account rise-sysprep wordt niet genegeerd'
}

function New-ServiceItem {
    param([string] $Name, [string] $Mode, [string] $Path, [string] $Account = 'LocalSystem')
    return ('{0}|{1}|{2}|{3}' -f $Name, $Mode, $Path, $Account)
}

function New-DefenderPath {
    param([string] $Version, [string] $File)
    return ('"C:\ProgramData\Microsoft\Windows Defender\Platform\{0}\{1}"' -f $Version, $File)
}

$bitsPath = 'C:\Windows\System32\svchost.exe -k netsvcs -p'
$kslDriver = 'KslD|C:\Windows\system32\drivers\wd\KslD.sys'

Invoke-ImageTest -Name 'Windows zelf: BITS wisselt van Auto naar Manual en terug, ook met de hoofdletters van een andere machine: genegeerd, gemeld in Allowed en geen wijziging van het pakket' -Action {
    $keep = 'keep|Auto|C:\Tools\keep.exe|LocalSystem'
    $auto = New-ServiceItem 'BITS' 'Auto' $bitsPath
    $manual = New-ServiceItem 'BITS' 'Manual' $bitsPath
    $before = New-Snapshot -Items @{ Services = @($auto, $keep) }
    $after = New-Snapshot -Items @{ Services = @($manual, $keep) }

    $forward = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-True $forward.Ok 'Auto naar Manual door Windows zelf is geen fout'
    Assert-Equal 0 @($forward.Changes).Count 'en geen wijziging van het pakket'
    Assert-Equal 0 @($forward.Messages).Count 'en geen melding'
    Assert-Equal 1 @($forward.Allowed).Count 'maar wel gemeld als genegeerd'
    Assert-Equal $auto $forward.Allowed[0].Before 'de ruwe tekst van voor'
    Assert-Equal $manual $forward.Allowed[0].After 'de ruwe tekst van na'
    Assert-True ($forward.Allowed[0].Text -match [regex]::Escape('voor: ' + $auto + ' | na: ' + $manual)) 'de regel voor de uitvoer toont voor en na'
    Assert-Equal 'services BITS: starttype Auto -> Manual' $forward.Allowed[0].Summary 'de korte regel voor de WAARSCHUWING heeft de naam en de overgang'

    $back = Compare-RiseInventory -Before $after -After $before -Declares (New-Declares)
    Assert-True ($back.Ok -and @($back.Allowed).Count -eq 1) 'Manual naar Auto is ook goed'
    Assert-Equal 'services BITS: starttype Manual -> Auto' $back.Allowed[0].Summary 'en de overgang staat de andere kant op'

    $upper = New-ServiceItem 'BITS' 'Manual' 'C:\WINDOWS\System32\svchost.exe -k netsvcs -p' 'localsystem'
    $cased = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Services = @($upper, $keep) }) -Declares (New-Declares)
    Assert-True $cased.Ok 'hoofdletters in het pad en het account maken niet uit (Windows is er niet gevoelig voor)'

    $mixed = New-Snapshot -Items @{ Services = @($manual, $keep, 'EvilSvc|Auto|C:\Program Files\Evil\evil.exe|LocalSystem') }
    $result = Compare-RiseInventory -Before $before -After $mixed -Declares (New-Declares)
    Assert-True (-not $result.Ok) 'een echte wijziging ernaast blijft een fout'
    Assert-Equal 1 @($result.Undeclared).Count 'alleen de nieuwe dienst'
    Assert-True ($result.Messages[0] -match 'toegevoegd EvilSvc') 'de melding gaat over EvilSvc'
    Assert-Equal 1 @($result.Allowed).Count 'BITS blijft genegeerd'
}

Invoke-ImageTest -Name 'Windows zelf: BITS met een ander pad, ander account of ander starttype, en een andere dienst met dezelfde waarden, blijven een fout' -Action {
    $auto = New-ServiceItem 'BITS' 'Auto' $bitsPath
    $cases = @(
        @{ Label = 'een ander programma als pad'; After = (New-ServiceItem 'BITS' 'Manual' 'C:\Tools\evil.exe') },
        @{ Label = 'hetzelfde pad zonder -p'; After = (New-ServiceItem 'BITS' 'Manual' 'C:\Windows\System32\svchost.exe -k netsvcs') },
        @{ Label = 'een ander pad met -p erbij'; After = (New-ServiceItem 'BITS' 'Manual' 'C:\Windows\System32\svchost.exe -k netsvcs -p C:\Tools\evil.dll') },
        @{ Label = 'een ander account (NetworkService)'; After = (New-ServiceItem 'BITS' 'Manual' $bitsPath 'NT AUTHORITY\NetworkService') },
        @{ Label = 'een gewoon account'; After = (New-ServiceItem 'BITS' 'Manual' $bitsPath '.\student') },
        @{ Label = 'Disabled'; After = (New-ServiceItem 'BITS' 'Disabled' $bitsPath) },
        @{ Label = 'Boot'; After = (New-ServiceItem 'BITS' 'Boot' $bitsPath) },
        @{ Label = 'een item zonder account (drie velden)'; After = ('BITS|Manual|' + $bitsPath) },
        @{ Label = 'een andere dienst met dezelfde waarden'; Before = (New-ServiceItem 'wuauserv' 'Auto' $bitsPath); After = (New-ServiceItem 'wuauserv' 'Manual' $bitsPath) },
        @{ Label = 'een naam met een cijfer erachter'; Before = (New-ServiceItem 'BITS2' 'Auto' $bitsPath); After = (New-ServiceItem 'BITS2' 'Manual' $bitsPath) },
        @{ Label = 'een naam met een letter erachter'; Before = (New-ServiceItem 'BITSX' 'Auto' $bitsPath); After = (New-ServiceItem 'BITSX' 'Manual' $bitsPath) }
    )
    foreach ($case in $cases) {
        $beforeItem = $auto
        if ($case.ContainsKey('Before')) { $beforeItem = $case.Before }
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($beforeItem) }) -After (New-Snapshot -Items @{ Services = @($case.After) }) -Declares (New-Declares)
        Assert-True (-not $result.Ok) "$($case.Label): blijft een fout"
        Assert-Equal 2 @($result.Undeclared).Count "$($case.Label): beide kanten staan er"
        Assert-Equal 0 @($result.Allowed).Count "$($case.Label): niets genegeerd"
    }

    $only = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ Services = @($auto) }) -Declares (New-Declares)
    Assert-True ((-not $only.Ok) -and @($only.Undeclared).Count -eq 1 -and @($only.Allowed).Count -eq 0) 'een nieuwe dienst BITS (er was er geen) is een fout'
    $gone = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($auto) }) -After (New-Snapshot) -Declares (New-Declares)
    Assert-True ((-not $gone.Ok) -and @($gone.Undeclared).Count -eq 1 -and @($gone.Allowed).Count -eq 0) 'een verdwenen dienst BITS is een fout'

    $twoAtOnce = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($auto) }) `
        -After (New-Snapshot -Items @{ Services = @((New-ServiceItem 'BITS' 'Manual' $bitsPath), (New-ServiceItem 'BITS' 'Auto' 'C:\Tools\evil.exe')) }) -Declares (New-Declares)
    Assert-True (-not $twoAtOnce.Ok) 'twee items met de naam BITS erachteraf: niet te beoordelen, dus een fout'
}

$pcaPath = 'C:\Windows\system32\svchost.exe -k LocalSystemNetworkRestricted -p'

Invoke-ImageTest -Name 'Windows zelf: PcaSvc wisselt van Manual naar Auto (bouwrun 52445160859, de installatie van rise-office) en terug: genegeerd, gemeld in Allowed en geen wijziging van het pakket' -Action {
    $clickToRun = 'ClickToRunSvc|Auto|"C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeClickToRun.exe" /service|LocalSystem'
    $manual = New-ServiceItem 'PcaSvc' 'Manual' $pcaPath
    $auto = New-ServiceItem 'PcaSvc' 'Auto' $pcaPath
    $before = New-Snapshot -Items @{ Services = @($manual) }
    $after = New-Snapshot -Items @{ Services = @($auto, $clickToRun) }

    # Zonder de regel waren dit de twee meldingen van de bouwrun, naast de dienst die het pakket noemt.
    $forward = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares @{ services = @('ClickToRunSvc') })
    Assert-True $forward.Ok 'Manual naar Auto is geen fout meer'
    Assert-Equal 1 @($forward.Changes).Count 'alleen de dienst van het pakket is een wijziging van het pakket'
    Assert-Equal 0 @($forward.Messages).Count 'en geen melding'
    Assert-Equal 1 @($forward.Allowed).Count 'PcaSvc is gemeld als genegeerd'
    Assert-Equal $manual $forward.Allowed[0].Before 'de ruwe tekst van voor'
    Assert-Equal $auto $forward.Allowed[0].After 'de ruwe tekst van na'
    Assert-True ($forward.Allowed[0].Text -match [regex]::Escape('voor: ' + $manual + ' | na: ' + $auto)) 'de regel voor de uitvoer toont voor en na'
    Assert-True ($forward.Allowed[0].Text -match 'niet vastgesteld') 'en zegt dat niet vaststaat wie het deed'

    $back = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($auto) }) -After (New-Snapshot -Items @{ Services = @($manual) }) -Declares (New-Declares)
    Assert-True ($back.Ok -and @($back.Allowed).Count -eq 1) 'Auto naar Manual is ook goed'

    $upper = New-ServiceItem 'PcaSvc' 'Auto' 'C:\WINDOWS\system32\svchost.exe -k LocalSystemNetworkRestricted -p' 'localsystem'
    Assert-True (Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($manual) }) -After (New-Snapshot -Items @{ Services = @($upper) }) -Declares (New-Declares)).Ok 'hoofdletters in het pad en het account maken niet uit'

    $mixed = Compare-RiseInventory -Before $before -After (New-Snapshot -Items @{ Services = @($auto, 'EvilSvc|Auto|C:\Program Files\Evil\evil.exe|LocalSystem') }) -Declares (New-Declares)
    Assert-True (-not $mixed.Ok) 'een echte wijziging ernaast blijft een fout'
    Assert-Equal 1 @($mixed.Undeclared).Count 'alleen de nieuwe dienst'
    Assert-Equal 1 @($mixed.Allowed).Count 'PcaSvc blijft genegeerd'
}

Invoke-ImageTest -Name 'Windows zelf: PcaSvc met een ander pad, ander account of ander starttype, een nieuwe of verdwenen dienst en een andere dienst met dezelfde waarden blijven een fout' -Action {
    $manual = New-ServiceItem 'PcaSvc' 'Manual' $pcaPath
    $cases = @(
        @{ Label = 'een ander programma als pad'; After = (New-ServiceItem 'PcaSvc' 'Auto' 'C:\Tools\evil.exe') },
        @{ Label = 'hetzelfde pad zonder -p'; After = (New-ServiceItem 'PcaSvc' 'Auto' 'C:\Windows\system32\svchost.exe -k LocalSystemNetworkRestricted') },
        @{ Label = 'een andere groep van svchost'; After = (New-ServiceItem 'PcaSvc' 'Auto' 'C:\Windows\system32\svchost.exe -k netsvcs -p') },
        @{ Label = 'een argument erachter'; After = (New-ServiceItem 'PcaSvc' 'Auto' ($pcaPath + ' C:\Tools\evil.dll')) },
        @{ Label = 'een ander account (NetworkService)'; After = (New-ServiceItem 'PcaSvc' 'Auto' $pcaPath 'NT AUTHORITY\NetworkService') },
        @{ Label = 'een gewoon account'; After = (New-ServiceItem 'PcaSvc' 'Auto' $pcaPath '.\student') },
        @{ Label = 'Disabled'; After = (New-ServiceItem 'PcaSvc' 'Disabled' $pcaPath) },
        @{ Label = 'Boot'; After = (New-ServiceItem 'PcaSvc' 'Boot' $pcaPath) },
        @{ Label = 'een item zonder account (drie velden)'; After = ('PcaSvc|Auto|' + $pcaPath) },
        @{ Label = 'een andere dienst met dezelfde waarden'; Before = (New-ServiceItem 'wuauserv' 'Manual' $pcaPath); After = (New-ServiceItem 'wuauserv' 'Auto' $pcaPath) },
        @{ Label = 'een naam met een cijfer erachter'; Before = (New-ServiceItem 'PcaSvc2' 'Manual' $pcaPath); After = (New-ServiceItem 'PcaSvc2' 'Auto' $pcaPath) },
        @{ Label = 'een naam met een letter erachter'; Before = (New-ServiceItem 'PcaSvcX' 'Manual' $pcaPath); After = (New-ServiceItem 'PcaSvcX' 'Auto' $pcaPath) }
    )
    foreach ($case in $cases) {
        $beforeItem = $manual
        if ($case.ContainsKey('Before')) { $beforeItem = $case.Before }
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($beforeItem) }) -After (New-Snapshot -Items @{ Services = @($case.After) }) -Declares (New-Declares)
        Assert-True (-not $result.Ok) "$($case.Label): blijft een fout"
        Assert-Equal 2 @($result.Undeclared).Count "$($case.Label): beide kanten staan er"
        Assert-Equal 0 @($result.Allowed).Count "$($case.Label): niets genegeerd"
    }

    $only = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ Services = @((New-ServiceItem 'PcaSvc' 'Auto' $pcaPath)) }) -Declares (New-Declares)
    Assert-True ((-not $only.Ok) -and @($only.Undeclared).Count -eq 1 -and @($only.Allowed).Count -eq 0) 'een nieuwe dienst PcaSvc (er was er geen) is een fout'
    $gone = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($manual) }) -After (New-Snapshot) -Declares (New-Declares)
    Assert-True ((-not $gone.Ok) -and @($gone.Undeclared).Count -eq 1 -and @($gone.Allowed).Count -eq 0) 'een verdwenen dienst PcaSvc is een fout'
}

Invoke-ImageTest -Name 'Windows zelf: een beveiligingsdienst die naar Disabled of een ander starttype gaat, blijft een fout' -Action {
    $defender = New-DefenderPath '4.18.26110.10-0' 'MsMpEng.exe'
    $firewall = 'C:\Windows\System32\svchost.exe -k LocalServiceNoNetworkFirewall -p'
    $cases = @(
        @{ Label = 'Defender naar Disabled'; Before = (New-ServiceItem 'WinDefend' 'Auto' $defender); After = (New-ServiceItem 'WinDefend' 'Disabled' $defender) },
        @{ Label = 'Defender naar Manual'; Before = (New-ServiceItem 'WinDefend' 'Auto' $defender); After = (New-ServiceItem 'WinDefend' 'Manual' $defender) },
        @{ Label = 'Defender naar Disabled met een nieuwe versie'; Before = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.26100.4-0' 'MsMpEng.exe')); After = (New-ServiceItem 'WinDefend' 'Disabled' $defender) },
        @{ Label = 'de firewall naar Disabled'; Before = (New-ServiceItem 'mpssvc' 'Auto' $firewall 'NT AUTHORITY\LocalService'); After = (New-ServiceItem 'mpssvc' 'Disabled' $firewall 'NT AUTHORITY\LocalService') },
        @{ Label = 'het logboek naar Disabled'; Before = (New-ServiceItem 'EventLog' 'Auto' 'C:\Windows\System32\svchost.exe -k LocalServiceNetworkRestricted -p' 'NT AUTHORITY\LocalService'); After = (New-ServiceItem 'EventLog' 'Disabled' 'C:\Windows\System32\svchost.exe -k LocalServiceNetworkRestricted -p' 'NT AUTHORITY\LocalService') }
    )
    foreach ($case in $cases) {
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($case.Before) }) -After (New-Snapshot -Items @{ Services = @($case.After) }) -Declares (New-Declares)
        Assert-True (-not $result.Ok) "$($case.Label): blijft een fout"
        Assert-Equal 2 @($result.Undeclared).Count "$($case.Label): beide kanten staan er"
        Assert-Equal 0 @($result.Allowed).Count "$($case.Label): niets genegeerd"
    }
}

Invoke-ImageTest -Name 'Windows zelf: een platformupdate van Defender (de metingen van de runner) is genegeerd: de drie diensten met een nieuwe versiemap en de driver KslD' -Action {
    $old = '4.18.26100.4-0'
    $new = '4.18.26110.10-0'
    $beforeServices = @(
        (New-ServiceItem 'MDCoreSvc' 'Auto' (New-DefenderPath $old 'MpDefenderCoreService.exe')),
        (New-ServiceItem 'WdNisSvc' 'Manual' (New-DefenderPath $old 'NisSrv.exe') 'NT AUTHORITY\LocalService'),
        (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath $old 'MsMpEng.exe'))
    )
    $afterServices = @(
        (New-ServiceItem 'MDCoreSvc' 'Auto' (New-DefenderPath $new 'MpDefenderCoreService.exe')),
        (New-ServiceItem 'WdNisSvc' 'Manual' (New-DefenderPath $new 'NisSrv.exe') 'NT AUTHORITY\LocalService'),
        (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath $new 'MsMpEng.exe'))
    )
    $before = New-Snapshot -Items @{ Services = $beforeServices }
    $after = New-Snapshot -Items @{ Services = $afterServices; Drivers = @($kslDriver) }
    $result = Compare-RiseInventory -Before $before -After $after -Declares (New-Declares)
    Assert-True $result.Ok 'de update van Defender is geen fout'
    Assert-Equal 0 @($result.Changes).Count 'en geen wijziging van het pakket'
    Assert-Equal 4 @($result.Allowed).Count 'drie diensten en een driver, allemaal gemeld'
    Assert-Equal 3 @($result.Allowed | Where-Object { $_.Category -eq 'Services' -and $null -ne $_.Before -and $null -ne $_.After }).Count 'de diensten met voor en na'
    Assert-True (@($result.Allowed | Where-Object { $_.Text -match [regex]::Escape($old) -and $_.Text -match [regex]::Escape($new) }).Count -eq 3) 'de uitvoer toont de oude en de nieuwe versie'
    Assert-Equal 'services WinDefend: starttype Auto -> Auto, ander pad' (@($result.Allowed | Where-Object { $_.Name -eq 'WinDefend' })[0].Summary) 'een nieuwe versiemap staat als ander pad in de korte regel'
    Assert-Equal 'drivers KslD: niet aanwezig -> aanwezig' (@($result.Allowed | Where-Object { $_.Category -eq 'Drivers' })[0].Summary) 'een driver die verschijnt staat als niet aanwezig naar aanwezig'

    $driverGone = Compare-RiseInventory -Before (New-Snapshot -Items @{ Drivers = @($kslDriver) }) -After (New-Snapshot) -Declares (New-Declares)
    Assert-True ($driverGone.Ok -and @($driverGone.Allowed).Count -eq 1) 'de driver KslD die verdwijnt, is ook goed (de runner zag dat apart)'
    Assert-Equal 'drivers KslD: aanwezig -> verdwenen' $driverGone.Allowed[0].Summary 'en een driver die verdwijnt als aanwezig naar verdwenen'

    $one = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($beforeServices[2]) }) -After (New-Snapshot -Items @{ Services = @($afterServices[2]) }) -Declares (New-Declares)
    Assert-True ($one.Ok -and @($one.Allowed).Count -eq 1) 'elke dienst wordt apart beoordeeld'

    $older = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @((New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.2211.5-0' 'MsMpEng.exe'))) }) `
        -After (New-Snapshot -Items @{ Services = @((New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.23080.2006-0' 'MsMpEng.exe'))) }) -Declares (New-Declares)
    Assert-True $older.Ok 'ook de versienummers van eerdere platformen (vier cijfers, een lange laatste groep)'
}

Invoke-ImageTest -Name 'Windows zelf: Defender met een ander programma, een andere map, een rare versie, een ander starttype of account, of de driver KslD op een ander pad, blijft een fout' -Action {
    $good = New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.26100.4-0' 'MsMpEng.exe')
    $cases = @(
        @{ Label = 'een ander programma in de versiemap'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.26110.10-0' 'Evil.exe')) },
        @{ Label = 'een andere map'; After = (New-ServiceItem 'WinDefend' 'Auto' '"C:\ProgramData\Evil\Platform\4.18.26110.10-0\MsMpEng.exe"') },
        @{ Label = 'een map een niveau dieper'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.26110.10-0\sub' 'MsMpEng.exe')) },
        @{ Label = 'een pad met ..'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '..\..\Evil\4.18.26110.10-0' 'MsMpEng.exe')) },
        @{ Label = 'een versie met letters'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.evil.1-0' 'MsMpEng.exe')) },
        @{ Label = 'een andere hoofdversie'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '5.0.26110.10-0' 'MsMpEng.exe')) },
        @{ Label = 'een lege versie'; After = (New-ServiceItem 'WinDefend' 'Auto' '"C:\ProgramData\Microsoft\Windows Defender\Platform\\MsMpEng.exe"') },
        @{ Label = 'zonder aanhalingstekens'; After = (New-ServiceItem 'WinDefend' 'Auto' 'C:\ProgramData\Microsoft\Windows Defender\Platform\4.18.26110.10-0\MsMpEng.exe') },
        @{ Label = 'een argument erachter'; After = (New-ServiceItem 'WinDefend' 'Auto' ((New-DefenderPath '4.18.26110.10-0' 'MsMpEng.exe') + ' /evil')) },
        @{ Label = 'het starttype'; After = (New-ServiceItem 'WinDefend' 'Manual' (New-DefenderPath '4.18.26110.10-0' 'MsMpEng.exe')) },
        @{ Label = 'het account'; After = (New-ServiceItem 'WinDefend' 'Auto' (New-DefenderPath '4.18.26110.10-0' 'MsMpEng.exe') 'NT AUTHORITY\LocalService') }
    )
    foreach ($case in $cases) {
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($good) }) -After (New-Snapshot -Items @{ Services = @($case.After) }) -Declares (New-Declares)
        Assert-True (-not $result.Ok) "$($case.Label): blijft een fout"
        Assert-Equal 2 @($result.Undeclared).Count "$($case.Label): beide kanten staan er"
        Assert-Equal 0 @($result.Allowed).Count "$($case.Label): niets genegeerd"
    }

    $removed = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($good) }) -After (New-Snapshot) -Declares (New-Declares)
    Assert-True ((-not $removed.Ok) -and @($removed.Allowed).Count -eq 0) 'een verdwenen dienst Defender is een fout'
    $added = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ Services = @($good) }) -Declares (New-Declares)
    Assert-True ((-not $added.Ok) -and @($added.Allowed).Count -eq 0) 'een nieuwe dienst Defender is een fout'

    foreach ($driver in @('KslD|C:\Tools\KslD.sys', 'KslD|C:\Windows\system32\drivers\KslD.sys', 'KslD2|C:\Windows\system32\drivers\wd\KslD.sys', 'evildrv|C:\Windows\system32\drivers\wd\evildrv.sys')) {
        $result = Compare-RiseInventory -Before (New-Snapshot) -After (New-Snapshot -Items @{ Drivers = @($driver) }) -Declares (New-Declares)
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) "de driver '$driver' blijft een fout"
    }
    $moved = Compare-RiseInventory -Before (New-Snapshot -Items @{ Drivers = @($kslDriver) }) -After (New-Snapshot -Items @{ Drivers = @('KslD|C:\Tools\KslD.sys') }) -Declares (New-Declares)
    Assert-True (-not $moved.Ok) 'KslD die van pad wisselt, is een fout'
    Assert-Equal 1 @($moved.Undeclared).Count 'alleen de nieuwe dienst telt; dat het oude item verdween is werk van Windows'
    Assert-True ($moved.Messages[0] -match 'toegevoegd KslD\|C:\\Tools\\KslD\.sys') 'de melding noemt de nieuwe dienst'
}

Invoke-ImageTest -Name 'Windows zelf: de tabel met regels is klein, exact en heeft bewijs (geen Disabled, geen jokertekens, bron en reden bij elke regel)' -Action {
    $rules = @($script:RiseOsServiceDrift)
    Assert-Equal 'BITS,WinDefend,WdNisSvc,MDCoreSvc,PcaSvc' (($rules | ForEach-Object { $_.Name }) -join ',') 'alleen wat bewijs heeft (Learn of een meting)'
    foreach ($rule in $rules) {
        $label = "regel $($rule.Name)"
        Assert-True ($rule.Name -match '^[A-Za-z0-9]+$') "$label heeft een letterlijke naam, zonder patroon"
        Assert-True (@($rule.StartModes).Count -ge 1) "$label noemt starttypes"
        foreach ($mode in @($rule.StartModes)) {
            Assert-True ($mode -in @('Auto', 'Manual')) "$label laat alleen Auto of Manual toe, nooit Disabled, Boot of System ($mode)"
        }
        Assert-True ($rule.Account.Length -gt 0 -and $rule.Account -notmatch '[*?|]') "$label noemt een exact account"
        Assert-True ($rule.Path -match '^"?[A-Za-z]:\\') "$label heeft een volledig pad met stationsletter"
        Assert-True ($rule.Path -notmatch '[*?|]') "$label heeft geen jokertekens in het pad"
        Assert-True ($rule.Reason.Length -gt 10 -and $rule.Source.Length -gt 10) "$label noemt reden en bron"
        $placeholders = [regex]::Matches($rule.Path, '\{version\}').Count
        Assert-True ($placeholders -le 1) "$label heeft hoogstens een plaats voor een versie"
        if ($placeholders -eq 1) {
            Assert-True ($rule.Version.StartsWith('^') -and $rule.Version.EndsWith('$')) "$label heeft een versiepatroon met begin en einde"
            foreach ($bad in @('..\x', '1\2', '4.18.26100.4-0\x', '', 'x', '4.18.26100.4-0 /y')) {
                Assert-True (-not [regex]::IsMatch($bad, $rule.Version)) "$label laat '$bad' niet toe als versie"
            }
        }
        else {
            Assert-Equal '' $rule.Version "$label heeft geen versiepatroon zonder plaats ervoor"
        }
    }
    $presence = @($script:RiseOsPresenceDrift)
    Assert-Equal 1 $presence.Count 'een regel voor aanwezigheid: de driver KslD'
    foreach ($rule in $presence) {
        Assert-True ($rule.Item -match '^[A-Za-z0-9]+\|[A-Za-z]:\\[^*?|]+$') 'het hele item, naam en pad, zonder jokertekens'
        Assert-True ($rule.Reason.Length -gt 10 -and $rule.Source.Length -gt 10) 'reden en bron staan erbij'
    }
}

Invoke-ImageTest -Name 'Melding: elke ongenoemde wijziging toont de ruwe tekst van voor en na' -Action {
    $auto = New-ServiceItem 'BITS' 'Auto' $bitsPath
    $moved = New-ServiceItem 'BITS' 'Manual' 'C:\Tools\evil.exe'
    $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($auto, 'keep|Auto|C:\x.exe|LocalSystem') }) `
        -After (New-Snapshot -Items @{ Services = @($moved, 'EvilSvc|Auto|C:\Program Files\Evil\evil.exe|LocalSystem') }) -Declares (New-Declares)
    Assert-Equal 4 @($result.Messages).Count 'een melding per wijziging'
    $text = @($result.Messages)
    Assert-True (@($text | Where-Object { $_ -ceq ('Ongenoemde wijziging in services: toegevoegd ' + $moved + ' (voor: ' + $auto + ')') }).Count -eq 1) 'toegevoegd: de nieuwe tekst en wat er voor stond'
    Assert-True (@($text | Where-Object { $_ -ceq ('Ongenoemde wijziging in services: verwijderd ' + $auto + ' (na: ' + $moved + ')') }).Count -eq 1) 'verwijderd: de oude tekst en wat er nu staat'
    Assert-True (@($text | Where-Object { $_ -match 'toegevoegd EvilSvc.*\(voor: niet aanwezig\)$' }).Count -eq 1) 'een nieuw onderdeel: voor is niet aanwezig'
    Assert-True (@($text | Where-Object { $_ -match 'verwijderd keep.*\(na: niet aanwezig\)$' }).Count -eq 1) 'een verdwenen onderdeel: na is niet aanwezig'

    $hashBefore = 'c:\windows\system32\grouppolicy\machine\registry.pol|' + ('a' * 64)
    $hashAfter = 'c:\windows\system32\grouppolicy\machine\registry.pol|' + ('b' * 64)
    $policy = Compare-RiseInventory -Before (New-Snapshot -Items @{ PolicyFiles = @($hashBefore) }) -After (New-Snapshot -Items @{ PolicyFiles = @($hashAfter) }) -Declares (New-Declares)
    Assert-True ($policy.Messages[0] -match [regex]::Escape($hashAfter) -and $policy.Messages[0] -match [regex]::Escape('(voor: ' + $hashBefore + ')')) 'een bestand dat van inhoud wisselt: beide hashes zijn te zien'

    $longPath = 'C:\Program Files\' + ('Lange map\' * 30) + 'tool.exe'
    $long = Compare-RiseInventory -Before (New-Snapshot -Items @{ RiseAcls = @('c:\rise|' + $longPath + '|D:P(A;;FA;;;SY)') }) `
        -After (New-Snapshot -Items @{ RiseAcls = @('c:\rise|' + $longPath + '|D:P(A;;FA;;;SY)(A;;FA;;;BU)') }) -Declares (New-Declares)
    Assert-True (@($long.Messages | Where-Object { $_ -match '\(A;;FA;;;BU\)' }).Count -ge 1) 'een lang item wordt in het midden ingekort, het einde blijft staan'
    Assert-True (@($long.Messages | Where-Object { $_.Length -gt 600 }).Count -eq 0) 'en een melding blijft kort genoeg voor de uitvoer van Run Command'
}

Invoke-ImageTest -Name 'Echte providers: lezen de machine zonder iets te veranderen en geven tekst terug' -Action {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $snapshot = Get-RiseInventory
    foreach ($category in $script:RiseInventoryCategories) {
        $items = @($snapshot.$category)
        foreach ($item in $items) { Assert-True ($item -is [string]) "item van $category is tekst" }
        $sorted = @($items | Sort-Object -Unique -CaseSensitive)
        Assert-Equal $sorted.Count $items.Count "$category heeft geen dubbelen"
    }
    Assert-True (@($snapshot.Services).Count -gt 20) 'een Windows-machine heeft meer dan twintig services'
    Assert-Equal 0 @(@($snapshot.Services) | Where-Object { $null -eq (ConvertFrom-RiseServiceItem -Item $_) }).Count 'elke dienst heeft vier velden: naam, starttype, pad en account'
    Assert-True (@($snapshot.FirewallRules).Count -gt 0) 'er zijn firewallregels'
    Assert-True (@($snapshot.LocalUsers | Where-Object { $_ -like 'admin:*' }).Count -ge 1) 'de groep beheerders heeft leden'
    "Inventaris van de echte machine in $([int] $watch.Elapsed.TotalSeconds) seconden." | Out-Host
}

Write-TestSummary
