Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. Hij leest alleen: de echte providers van
# de inventaris voor diensten, drivers, geplande taken en firewallregels. Wat hij eist:
#   - elke dienst heeft vier velden (naam, starttype, pad en account);
#   - elke regel voor werk van Windows zelf in Inventory.ps1 past op de echte dienst als die op de runner bestaat: dezelfde naam, een
#     toegestaan starttype, het exacte account en het exacte pad (bij Defender met de versie op de plaats van {version}). Een regel die
#     niet op een echte machine past, kan nooit meespelen; dat moet een toets laten zien en niet een bouw van een uur;
#   - de vergelijking met de echte items van de runner als uitgangspunt: BITS met het andere toegestane starttype is genegeerd, een
#     nieuwe versiemap van Defender is genegeerd, en een ander programma of account blijft een fout.
# Wat hij meet (regels METING, geen eis): de ruwe waarden van de diensten, drivers en taken waar het om ging (BITS, Defender, Edge,
# Windows Update), zodat de volgende regel op een meting rust en niet op een aanname. De runner is Windows Server 2025, geen Windows 11
# op de bouw-VM: wat hier past, is niet bewezen voor de bouw-VM.
$imageRoot = Get-ImageRoot
. (Join-Path $imageRoot 'build\vm\Inventory.ps1')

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

function Get-ServiceItemByName {
    param([string[]] $Items, [string] $Name)
    return @($Items | Where-Object { $_.StartsWith($Name + '|', [StringComparison]::OrdinalIgnoreCase) })
}

Invoke-ImageTest -Name 'Live: elke regel voor werk van Windows zelf past op de echte dienst van de runner (naam, starttype, account en pad), en een dienst heeft vier velden' -Action {
    $items = @(Get-RiseServiceItem)
    Assert-True ($items.Count -gt 20) 'de runner heeft meer dan twintig diensten'
    $incomplete = @($items | Where-Object { $null -eq (ConvertFrom-RiseServiceItem -Item $_) })
    Assert-Equal 0 $incomplete.Count ('elke dienst heeft vier velden; zonder: ' + ($incomplete -join ' ; '))

    $details = @{}
    foreach ($service in @(Get-CimInstance -ClassName Win32_Service)) { $details[[string] $service.Name] = $service }
    $names = @($script:RiseOsServiceDrift | ForEach-Object { $_.Name }) + @('Sense', 'wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'DoSvc', 'sppsvc', 'edgeupdate', 'edgeupdatem', 'MicrosoftEdgeElevationService')
    foreach ($name in $names) {
        $found = @(Get-ServiceItemByName -Items $items -Name $name)
        if ($found.Count -eq 0) {
            ('METING: dienst ' + $name + ' bestaat niet op deze runner') | Out-Host
            continue
        }
        $delayed = 'onbekend'
        if ($details.ContainsKey($name)) { $delayed = [string] $details[$name].DelayedAutoStart }
        ('METING: dienst ' + $found[0] + ' | vertraagd starten: ' + $delayed) | Out-Host
    }

    foreach ($rule in $script:RiseOsServiceDrift) {
        $found = @(Get-ServiceItemByName -Items $items -Name $rule.Name)
        if ($found.Count -eq 0) {
            ('METING: regel ' + $rule.Name + ' niet getoetst: de dienst bestaat niet op deze runner') | Out-Host
            continue
        }
        Assert-Equal 1 $found.Count ('een dienst ' + $rule.Name)
        $parsed = ConvertFrom-RiseServiceItem -Item $found[0]
        Assert-True (Test-RiseServiceDriftSide -Rule $rule -Service $parsed) ('de regel voor ' + $rule.Name + ' past niet op de echte dienst: ' + $found[0])
        ('METING: regel ' + $rule.Name + ' past op de echte dienst van de runner') | Out-Host
    }
}

Invoke-ImageTest -Name 'Live: met de echte items als uitgangspunt is werk van Windows zelf genegeerd en blijft een ander programma, account of starttype een fout' -Action {
    $items = @(Get-RiseServiceItem)

    $bits = @(Get-ServiceItemByName -Items $items -Name 'BITS')
    if ($bits.Count -eq 1) {
        $parsed = ConvertFrom-RiseServiceItem -Item $bits[0]
        $otherMode = 'Manual'
        if ($parsed.StartMode -eq 'Manual') { $otherMode = 'Auto' }
        $flipped = '{0}|{1}|{2}|{3}' -f $parsed.Name, $otherMode, $parsed.Path, $parsed.Account
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($bits[0]) }) -After (New-Snapshot -Items @{ Services = @($flipped) }) -Declares $null
        Assert-True ($result.Ok -and @($result.Allowed).Count -eq 1) 'BITS met het andere toegestane starttype is genegeerd'
        ('METING: ' + $result.Allowed[0].Text) | Out-Host

        $disabled = '{0}|Disabled|{1}|{2}' -f $parsed.Name, $parsed.Path, $parsed.Account
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($bits[0]) }) -After (New-Snapshot -Items @{ Services = @($disabled) }) -Declares $null
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) 'BITS naar Disabled blijft een fout'

        $moved = '{0}|{1}|C:\Tools\evil.exe|{2}' -f $parsed.Name, $otherMode, $parsed.Account
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($bits[0]) }) -After (New-Snapshot -Items @{ Services = @($moved) }) -Declares $null
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) 'BITS met een ander programma blijft een fout'

        $account = '{0}|{1}|{2}|NT AUTHORITY\NetworkService' -f $parsed.Name, $otherMode, $parsed.Path
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($bits[0]) }) -After (New-Snapshot -Items @{ Services = @($account) }) -Declares $null
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) 'BITS met een ander account blijft een fout'
    }
    else {
        'METING: BITS bestaat niet op deze runner; de overgang van BITS is niet getoetst met een echt item' | Out-Host
    }

    $defender = @(Get-ServiceItemByName -Items $items -Name 'WinDefend')
    if ($defender.Count -eq 1) {
        $parsed = ConvertFrom-RiseServiceItem -Item $defender[0]
        $newer = $parsed.Path -replace '\\Platform\\[^\\]+\\', '\Platform\4.18.99999.1-0\'
        Assert-True ($newer -ne $parsed.Path) 'het echte pad van Defender heeft een versiemap onder Platform'
        $updated = '{0}|{1}|{2}|{3}' -f $parsed.Name, $parsed.StartMode, $newer, $parsed.Account
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($defender[0]) }) -After (New-Snapshot -Items @{ Services = @($updated) }) -Declares $null
        Assert-True ($result.Ok -and @($result.Allowed).Count -eq 1) 'een nieuwe versiemap van Defender is genegeerd'
        ('METING: ' + $result.Allowed[0].Text) | Out-Host

        $evil = $newer -replace 'MsMpEng\.exe', 'Evil.exe'
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($defender[0]) }) -After (New-Snapshot -Items @{ Services = @('{0}|{1}|{2}|{3}' -f $parsed.Name, $parsed.StartMode, $evil, $parsed.Account) }) -Declares $null
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) 'een ander programma in een nieuwe versiemap blijft een fout'

        $disabled = '{0}|Disabled|{1}|{2}' -f $parsed.Name, $parsed.Path, $parsed.Account
        $result = Compare-RiseInventory -Before (New-Snapshot -Items @{ Services = @($defender[0]) }) -After (New-Snapshot -Items @{ Services = @($disabled) }) -Declares $null
        Assert-True ((-not $result.Ok) -and @($result.Allowed).Count -eq 0) 'Defender naar Disabled blijft een fout'
    }
    else {
        'METING: WinDefend bestaat niet op deze runner; de versiemap van Defender is niet getoetst met een echt item' | Out-Host
    }
}

Invoke-ImageTest -Name 'Live: de echte drivers, taken en firewallregels van de runner (KslD, Defender, Edge Update, Edge) staan als METING in de uitvoer' -Action {
    $drivers = @(Get-RiseDriverItem)
    Assert-True ($drivers.Count -gt 20) 'de runner heeft meer dan twintig drivers'
    foreach ($name in 'KslD', 'WdFilter', 'WdBoot', 'WdNisDrv', 'MsSecFlt') {
        $found = @($drivers | Where-Object { $_.StartsWith($name + '|', [StringComparison]::OrdinalIgnoreCase) })
        if ($found.Count -eq 0) { ('METING: driver ' + $name + ' bestaat niet op deze runner') | Out-Host }
        else { ('METING: driver ' + $found[0]) | Out-Host }
    }
    $kslD = @($drivers | Where-Object { $_.StartsWith('KslD|', [StringComparison]::OrdinalIgnoreCase) })
    if ($kslD.Count -eq 1) {
        $rule = $script:RiseOsPresenceDrift[0]
        ('METING: de regel voor KslD past op het echte item: ' + [string]::Equals($kslD[0], $rule.Item, [StringComparison]::OrdinalIgnoreCase)) | Out-Host
    }

    $tasks = @(Get-RiseScheduledTaskItem)
    Assert-True ($tasks.Count -gt 10) 'de runner heeft meer dan tien taken'
    $edge = @($tasks | Where-Object { $_ -match '^\\MicrosoftEdge' -or $_ -match 'EdgeUpdate' })
    if ($edge.Count -eq 0) { 'METING: er zijn geen taken van Edge Update op deze runner' | Out-Host }
    foreach ($task in ($edge | Select-Object -First 6)) { ('METING: taak ' + $task) | Out-Host }
    ('METING: ' + @($tasks | Where-Object { $_ -match '^\\Microsoft\\Windows\\Windows Defender\\' }).Count + ' taken van Defender onder \Microsoft\Windows\Windows Defender') | Out-Host

    # Edge zet firewallregels met een GUID als naam; op een ontwikkel-pc stonden er 53 met de naam Microsoft Edge (mDNS-In).
    $rules = @(Get-RiseFirewallRuleItem)
    Assert-True ($rules.Count -gt 50) 'de runner heeft meer dan vijftig firewallregels'
    $mdns = @($rules | Where-Object { $_.StartsWith('Microsoft Edge (mDNS-In)|', [StringComparison]::OrdinalIgnoreCase) })
    $example = 'geen'
    if ($mdns.Count -gt 0) { $example = $mdns[0] }
    ('METING: ' + $mdns.Count + ' firewallregels Microsoft Edge (mDNS-In) van ' + $rules.Count + ' regels; een voorbeeld: ' + $example) | Out-Host
}

Write-TestSummary
