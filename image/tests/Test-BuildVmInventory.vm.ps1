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

    $back = Compare-RiseInventory -Before $after -After $before -Declares (New-Declares)
    Assert-True ($back.Ok -and @($back.Allowed).Count -eq 1) 'Manual naar Auto is ook goed'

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

    $driverGone = Compare-RiseInventory -Before (New-Snapshot -Items @{ Drivers = @($kslDriver) }) -After (New-Snapshot) -Declares (New-Declares)
    Assert-True ($driverGone.Ok -and @($driverGone.Allowed).Count -eq 1) 'de driver KslD die verdwijnt, is ook goed (de runner zag dat apart)'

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
    Assert-Equal 'BITS,WinDefend,WdNisSvc,MDCoreSvc' (($rules | ForEach-Object { $_.Name }) -join ',') 'alleen wat bewijs heeft (Learn of een meting)'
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
