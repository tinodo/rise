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

Invoke-ImageTest -Name 'Vergelijking: beleidsbestanden, WMI, programma''s buiten Program Files en rechten zijn nooit te noemen' -Action {
    $policy = 'c:\windows\system32\grouppolicy\machine\registry.pol|aaaa'
    $acl = 'c:\rise|D:P(A;;FA;;;SY)'
    $before = New-Snapshot -Items @{ PolicyFiles = @($policy); RiseAcls = @($acl) }
    $cases = @(
        @{ Label = 'beleidsbestanden'; After = @{ PolicyFiles = @('c:\windows\system32\grouppolicy\machine\registry.pol|bbbb'); RiseAcls = @($acl) } },
        @{ Label = 'WMI-abonnementen'; After = @{ PolicyFiles = @($policy); RiseAcls = @($acl); WmiSubscriptions = @('__EventFilter:Evil') } },
        @{ Label = 'programma'; After = @{ PolicyFiles = @($policy); RiseAcls = @($acl); Executables = @('exe:C:\Tools\x.exe|10') } },
        @{ Label = 'RISE-mappen'; After = @{ PolicyFiles = @($policy); RiseAcls = @('c:\rise|D:P(A;;FA;;;SY)(A;;FA;;;BU)') } }
    )
    $declares = New-Declares @{ services = @('*'); policyFiles = @('x'); wmiSubscriptions = @('x'); executables = @('x'); riseAcls = @('x') }
    foreach ($case in $cases) {
        $result = Compare-RiseInventory -Before $before -After (New-Snapshot -Items $case.After) -Declares $declares
        Assert-True (-not $result.Ok) "een wijziging in $($case.Label) kan een pakket niet noemen"
        Assert-True (($result.Messages -join ' ') -match [regex]::Escape($case.Label)) "de melding noemt $($case.Label)"
    }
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
    Assert-True (@($snapshot.FirewallRules).Count -gt 0) 'er zijn firewallregels'
    Assert-True (@($snapshot.LocalUsers | Where-Object { $_ -like 'admin:*' }).Count -ge 1) 'de groep beheerders heeft leden'
    "Inventaris van de echte machine in $([int] $watch.Elapsed.TotalSeconds) seconden." | Out-Host
}

Write-TestSummary
