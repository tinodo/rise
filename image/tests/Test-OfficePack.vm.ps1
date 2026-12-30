Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Toetst het Office-pakket (image/packs/rise-office) zonder Office te installeren: de gegevens van pack.json, de configuratie van de ODT, de
# functies van install.ps1 met nepproviders (geen internet, geen installatie) en smoketest.ps1 met een nepmap. Windows PowerShell 5.1.
$packDirectory = Join-Path (Get-ImageRoot) 'packs\rise-office'
. (Join-Path $packDirectory 'install.ps1')

$workspace = New-TestWorkspace
$configurationPath = Join-Path $packDirectory 'configuration.xml'
$realPack = [System.IO.File]::ReadAllText((Join-Path $packDirectory 'pack.json')) | ConvertFrom-Json

try {
    Invoke-ImageTest -Name 'Office-pakket: pack.json (map, startbestanden, geen kindprocessen, licentie, ODT met controlesom en https-adres)' -Action {
        Assert-Equal 'rise-office' $realPack.name 'naam'
        Assert-Equal 'C:\Program Files\Microsoft Office' $realPack.installDir 'installDir'
        Assert-Equal 'office-word,office-excel,office-powerpoint' (@($realPack.startFiles | ForEach-Object { $_.id }) -join ',') 'de id''s voor het profiel'
        Assert-Equal 'root\Office16\WINWORD.EXE,root\Office16\EXCEL.EXE,root\Office16\POWERPNT.EXE' (@($realPack.startFiles | ForEach-Object { $_.path }) -join ',') 'de startbestanden'
        foreach ($start in $realPack.startFiles) { Assert-Equal 0 @($start.arguments).Count ('een startbestand heeft geen argumenten: ' + $start.id) }
        Assert-Equal 0 @($realPack.children).Count 'geen kindprocessen: die komen pas na een auditronde, met het bewijs'
        Assert-Equal 'user' $realPack.license.kind 'licentie per gebruiker'
        Assert-True ($realPack.canExecuteCode -eq $false) 'Office voert geen code van de student uit (VBA staat uit)'
        Assert-True ($realPack.updatesDisabled -eq $true) 'updates uit'
        $odt = @($realPack.files)
        Assert-Equal 1 $odt.Count 'precies een installatiebestand'
        Assert-True ($odt[0].name -match '^officedeploymenttool_[0-9]+-[0-9]+\.exe$') 'de naam van de ODT'
        Assert-True ($odt[0].sha256 -match '^[0-9a-f]{64}$') 'een SHA-256'
        Assert-True ($odt[0].url.StartsWith('https://download.microsoft.com/download/')) 'de download staat bij Microsoft'
        Assert-True ($odt[0].url.EndsWith('/' + $odt[0].name)) 'het adres noemt het bestand: een nieuwe versie is een nieuw adres en dus een nieuwe controlesom'
        $found = Get-OfficeOdtFile -PackDirectory $packDirectory
        Assert-Equal $odt[0].name $found.Name 'install.ps1 vindt de ODT in pack.json'
    }

    Invoke-ImageTest -Name 'Office-pakket: eindpunten (alleen licentie, aanmelden en certificaten; geen OneDrive, SharePoint, Bing, AI, telemetrie of CDN)' -Action {
        $hosts = @($realPack.endpoints | ForEach-Object { $_.host } | Select-Object -Unique)
        foreach ($required in 'activation.sls.microsoft.com', 'officeclient.microsoft.com', 'login.microsoftonline.com') { Assert-True ($hosts -contains $required) "eindpunt $required staat erin" }
        Assert-True (@($realPack.endpoints).Count -le 20) 'hoogstens 20 eindpunten'
        $forbidden = '(?i)onedrive|sharepoint|officeapps|office\.com|office365|office\.net|\.live\.com|bing|officecdn|azureedge|aria\.microsoft|events\.data|cloud\.microsoft|microsoft365|msauth|msftauth|copilot'
        $license = @('activation.sls.microsoft.com', 'officeclient.microsoft.com', 'office15client.microsoft.com', 'login.microsoftonline.com')
        foreach ($endpoint in $realPack.endpoints) {
            Assert-True ($endpoint.host -notmatch '[*?]') "geen jokerteken: $($endpoint.host)"
            Assert-True ($endpoint.host -notmatch $forbidden) "een host die dicht moet blijven: $($endpoint.host)"
            # http en https zijn voor de VM-firewall TCP met een FQDN; een FQDN bij tcp of udp kan de centrale Azure Firewall Basic niet toestaan.
            Assert-True (@('http', 'https') -ccontains [string] $endpoint.protocol) "http of https, geen tcp of udp met een naam: $($endpoint.host)"
            $expectedPort = 80
            if ($endpoint.protocol -ceq 'https') { $expectedPort = 443 }
            Assert-Equal "$expectedPort" (@($endpoint.ports) -join ',') "poort $expectedPort bij $($endpoint.protocol): $($endpoint.host)"
            Assert-True ([string] $endpoint.purpose -ne '') "een doel bij $($endpoint.host)"
            $category = 'service'
            if ($null -ne $endpoint.PSObject.Properties['category']) { $category = [string] $endpoint.category }
            $expectedCategory = 'service'
            if ($license -contains [string] $endpoint.host) { $expectedCategory = 'license' }
            Assert-Equal $expectedCategory $category "category van $($endpoint.host): licentie en aanmelden zijn license, de certificaatlijsten service"
        }
        Assert-Equal 12 @($realPack.endpoints).Count 'twaalf eindpunten: crl.microsoft.com staat twee keer (http 80 en https 443)'
        $keys = @($realPack.endpoints | ForEach-Object { $_.host + '|' + $_.protocol })
        Assert-Equal @($keys | Select-Object -Unique).Count $keys.Count 'elke combinatie van host en protocol een keer'
    }

    Invoke-ImageTest -Name 'Office-pakket: declares noemt de dienst, de twaalf taken van Click-to-Run, het ene programma onder ProgramData en de zes bestanden van de Visual C++ Redistributable in de Package Cache, zonder jokertekens' -Action {
        $declares = $realPack.declares
        Assert-True (@($declares.services) -contains 'ClickToRunSvc') 'de dienst ClickToRunSvc'
        foreach ($task in $declares.scheduledTasks) { Assert-True ($task.StartsWith('\Microsoft\Office\')) "taak onder \Microsoft\Office\: $task" }
        # De twaalf taken die een Microsoft 365-installatie in \Microsoft\Office zet (gemeten op een werkplek, versie 16.0.20729); 'Office Automatic Updates 2.0' staat ook op Learn.
        foreach ($name in 'Office Actions Server', 'Office Automatic Updates 2.0', 'Office Background Push Maintenance', 'Office ClickToRun Service Monitor', 'Office Feature Updates', 'Office Feature Updates C2R Client',
            'Office Feature Updates C2R Client Logon', 'Office Feature Updates Logon', 'Office Performance Monitor', 'Office Serviceability Manager', 'Office Startup Maintenance', 'Office Subscription Maintenance') {
            Assert-True (@($declares.scheduledTasks) -contains ('\Microsoft\Office\' + $name)) "de taak $name"
        }
        Assert-True (@($declares.scheduledTasks).Count -le 20) 'binnen de grens van het schema (20)'
        foreach ($executable in $declares.executables) { Assert-True ($executable -cmatch '^C:\\ProgramData\\[^\\*?]+(\\[^\\*?]+)+\.exe$') "exact pad van een .exe onder ProgramData: $executable" }
        Assert-Equal 6 @($declares.packageCache).Count 'zes bestanden in de Package Cache'
        foreach ($name in 'VC_redist.x64.exe', 'VC_redist.x86.exe', 'vc_runtimeAdditional_x64.msi', 'vc_runtimeAdditional_x86.msi', 'vc_runtimeMinimum_x64.msi', 'vc_runtimeMinimum_x86.msi') {
            Assert-True (@($declares.packageCache) -ccontains $name) "de Package Cache noemt $name (run 52412232208)"
        }
        foreach ($name in $declares.packageCache) { Assert-True ($name -cmatch '^[A-Za-z0-9_][A-Za-z0-9_.+-]{0,78}\.(exe|msi)$') "alleen een bestandsnaam: $name" }
        foreach ($property in $declares.PSObject.Properties) { foreach ($entry in @($property.Value)) { Assert-True (([string] $entry) -notmatch '[*?]') "geen jokerteken in declares.$($property.Name)" } }
    }

    Invoke-ImageTest -Name 'Office-pakket: de veertien ongenoemde wijzigingen van de eerste bouw (run 52412232208: zes bestanden in de Package Cache en acht taken) zijn nu genoemd; zonder die verklaring noemt het overzicht ze in drie regels' -Action {
        . (Join-Path (Get-ImageRoot) 'build\vm\Inventory.ps1')
        $before = [pscustomobject]@{ Services = @(); ScheduledTasks = @(); StartupKeys = @(); LocalUsers = @(); FirewallRules = @(); PolicyFiles = @(); Drivers = @(); WmiSubscriptions = @(); Executables = @(); RiseAcls = @() }
        $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
        $taskNames = @('Office Actions Server', 'Office Automatic Updates 2.0', 'Office Background Push Maintenance', 'Office ClickToRun Service Monitor', 'Office Feature Updates', 'Office Feature Updates C2R Client',
            'Office Feature Updates C2R Client Logon', 'Office Feature Updates Logon', 'Office Performance Monitor', 'Office Serviceability Manager', 'Office Startup Maintenance', 'Office Subscription Maintenance')
        $cacheItems = @(
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000101}\VC_redist.x86.exe|629528',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000102}\VC_redist.x64.exe|630176',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000201}v14.50.35719\packages\vcRuntimeMinimum_x86\vc_runtimeMinimum_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000202}v14.50.35719\packages\vcRuntimeMinimum_amd64\vc_runtimeMinimum_x64.msi|212992',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000203}v14.50.35719\packages\vcRuntimeAdditional_x86\vc_runtimeAdditional_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000204}v14.50.35719\packages\vcRuntimeAdditional_amd64\vc_runtimeAdditional_x64.msi|212992')
        $after = [pscustomobject]@{
            Services = @('ClickToRunSvc|Auto|"C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeClickToRun.exe" /service|LocalSystem')
            ScheduledTasks = @($taskNames | ForEach-Object { '\Microsoft\Office\' + $_ + '|C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeC2RClient.exe' })
            StartupKeys = @(); LocalUsers = @(); FirewallRules = @(); PolicyFiles = @(); Drivers = @(); WmiSubscriptions = @()
            Executables = @(@(('exe:' + $integrator + '|6844752')) + $cacheItems)
            RiseAcls = @()
        }
        $adminOnly = { param($Path, $Root) return @() }
        $comparison = Compare-RiseInventory -Before $before -After $after -Declares $realPack.declares -PackageCacheAcl $adminOnly
        Assert-True $comparison.Ok ('alles wat Click-to-Run neerzet, is genoemd: ' + ($comparison.Messages -join ' | '))
        Assert-Equal 20 @($comparison.Changes).Count 'een dienst, twaalf taken, het programma en zes bestanden in de Package Cache'

        # Zonder de twee nieuwe verklaringen (de declares van de eerste versie van het pakket) blijven precies die veertien over, en het overzicht noemt ze in drie regels.
        $first = [pscustomobject]@{
            services = @('ClickToRunSvc')
            scheduledTasks = @('\Microsoft\Office\Office Automatic Updates 2.0', '\Microsoft\Office\Office ClickToRun Service Monitor', '\Microsoft\Office\Office Feature Updates', '\Microsoft\Office\Office Feature Updates Logon',
                '\Microsoft\Office\OfficeTelemetryAgentFallBack2016', '\Microsoft\Office\OfficeTelemetryAgentLogOn2016')
            executables = @($integrator)
        }
        $old = Compare-RiseInventory -Before $before -After $after -Declares $first -PackageCacheAcl $adminOnly
        Assert-Equal 14 @($old.Undeclared).Count 'veertien ongenoemde wijzigingen, zoals in run 52412232208'
        $lines = @(Get-RiseUndeclaredSummary -Undeclared $old.Undeclared)
        Assert-Equal 3 $lines.Count 'een kopregel en twee groepen'
        Assert-True ($lines[0] -eq 'OVERZICHT ongenoemd (alles in een keer): 14 stuks in 2 groepen') 'het totaal'
        Assert-True ($lines[1] -match '\(8\): ' -and $lines[1] -match 'geplande taken toegevoegd, \\Microsoft\\Office') 'acht taken'
        Assert-True ($lines[2] -match '\(6\): ' -and $lines[2] -match 'C:\\ProgramData\\Package Cache \(6\)') 'zes bestanden in de Package Cache'
    }

    Invoke-ImageTest -Name 'Office-pakket: de tweede bouw (run 52445160859) liet alleen PcaSvc over: dat het starttype van Manual naar Auto ging is werk dat de inventaris exact toestaat, en met een ander pad of account blijft het een fout' -Action {
        . (Join-Path (Get-ImageRoot) 'build\vm\Inventory.ps1')
        $pca = 'C:\Windows\system32\svchost.exe -k LocalSystemNetworkRestricted -p'
        $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
        $taskNames = @('Office Actions Server', 'Office Automatic Updates 2.0', 'Office Background Push Maintenance', 'Office ClickToRun Service Monitor', 'Office Feature Updates', 'Office Feature Updates C2R Client',
            'Office Feature Updates C2R Client Logon', 'Office Feature Updates Logon', 'Office Performance Monitor', 'Office Serviceability Manager', 'Office Startup Maintenance', 'Office Subscription Maintenance')
        $cacheItems = @(
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000101}\VC_redist.x86.exe|629528',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000102}\VC_redist.x64.exe|630176',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000201}v14.50.35719\packages\vcRuntimeMinimum_x86\vc_runtimeMinimum_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000202}v14.50.35719\packages\vcRuntimeMinimum_amd64\vc_runtimeMinimum_x64.msi|212992',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000203}v14.50.35719\packages\vcRuntimeAdditional_x86\vc_runtimeAdditional_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000204}v14.50.35719\packages\vcRuntimeAdditional_amd64\vc_runtimeAdditional_x64.msi|212992')
        $clickToRun = 'ClickToRunSvc|Auto|"C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeClickToRun.exe" /service|LocalSystem'
        $before = [pscustomobject]@{ Services = @('PcaSvc|Manual|' + $pca + '|LocalSystem'); ScheduledTasks = @(); StartupKeys = @(); LocalUsers = @(); FirewallRules = @(); PolicyFiles = @(); Drivers = @(); WmiSubscriptions = @(); Executables = @(); RiseAcls = @() }
        $afterWith = {
            param([string] $PcaItem)
            [pscustomobject]@{
                Services = @($PcaItem, $clickToRun)
                ScheduledTasks = @($taskNames | ForEach-Object { '\Microsoft\Office\' + $_ + '|C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeC2RClient.exe' })
                StartupKeys = @(); LocalUsers = @(); FirewallRules = @(); PolicyFiles = @(); Drivers = @(); WmiSubscriptions = @()
                Executables = @(@(('exe:' + $integrator + '|6844752')) + $cacheItems)
                RiseAcls = @()
            }
        }
        $adminOnly = { param($Path, $Root) return @() }

        $good = Compare-RiseInventory -Before $before -After (& $afterWith ('PcaSvc|Auto|' + $pca + '|LocalSystem')) -Declares $realPack.declares -PackageCacheAcl $adminOnly
        Assert-True $good.Ok ('met de twaalf taken, de Package Cache en PcaSvc als werk dat de inventaris toestaat is er niets ongenoemd: ' + ($good.Messages -join ' | '))
        Assert-Equal 20 @($good.Changes).Count 'een dienst, twaalf taken, het programma en zes bestanden in de Package Cache: PcaSvc is geen wijziging van het pakket'
        Assert-Equal 1 @($good.Allowed).Count 'PcaSvc staat als genegeerd in de uitvoer'
        Assert-True ($good.Allowed[0].Text -match 'PcaSvc\|Manual\|' -and $good.Allowed[0].Text -match 'PcaSvc\|Auto\|') 'met de ruwe tekst van voor en na'
        Assert-True (@($realPack.declares.services) -notcontains 'PcaSvc') 'het pakket noemt PcaSvc niet: het is geen dienst van het pakket (declares.services noemt alleen een naam en zou elke wijziging ervan toestaan)'

        foreach ($case in @(
                @{ Label = 'een ander programma als pad'; Item = 'PcaSvc|Auto|C:\Tools\evil.exe|LocalSystem' },
                @{ Label = 'een ander account'; Item = ('PcaSvc|Auto|' + $pca + '|NT AUTHORITY\NetworkService') },
                @{ Label = 'Disabled'; Item = ('PcaSvc|Disabled|' + $pca + '|LocalSystem') })) {
            $bad = Compare-RiseInventory -Before $before -After (& $afterWith $case.Item) -Declares $realPack.declares -PackageCacheAcl $adminOnly
            Assert-True (-not $bad.Ok) "$($case.Label): blijft een fout"
            Assert-Equal 2 @($bad.Undeclared).Count "$($case.Label): beide kanten staan in de melding"
        }
    }

    Invoke-ImageTest -Name 'Office-pakket: een mislukte bouw noemt alle ongenoemde wijzigingen in een keer en de genoemde niet (Compare-RiseInventory met de declares van pack.json)' -Action {
        . (Join-Path (Get-ImageRoot) 'build\vm\Inventory.ps1')
        $before = [pscustomobject]@{ Services = @(); ScheduledTasks = @(); StartupKeys = @(); LocalUsers = @(); FirewallRules = @(); PolicyFiles = @(); Drivers = @(); WmiSubscriptions = @(); Executables = @(); RiseAcls = @() }
        $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
        $after = [pscustomobject]@{
            Services = @('ClickToRunSvc|Auto|"C:\Program Files\Common Files\Microsoft Shared\ClickToRun\OfficeClickToRun.exe" /service|LocalSystem', 'OfficeNieuw|Manual|C:\Program Files\Nieuw\nieuw.exe|LocalSystem')
            ScheduledTasks = @('\Microsoft\Office\Office Automatic Updates 2.0|C:\x.exe', '\Microsoft\Office\Office Feature Updates|C:\x.exe', '\Microsoft\Office\Office Nieuwe Taak|C:\x.exe')
            StartupKeys = @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\OfficeNieuw|"C:\x.exe"')
            LocalUsers = @()
            FirewallRules = @('Microsoft Office Proef|Inbound|Allow|True|{00000000-0000-0000-0000-000000000001}')
            PolicyFiles = @()
            Drivers = @('Nieuwdriver|C:\Windows\System32\drivers\nieuw.sys')
            WmiSubscriptions = @()
            Executables = @(('exe:' + $integrator + '|6844752'), 'exe:C:\ProgramData\Microsoft\ClickToRun\Andere\nieuw.msi|5')
            RiseAcls = @()
        }
        $comparison = Compare-RiseInventory -Before $before -After $after -Declares $realPack.declares
        Assert-True (-not $comparison.Ok) 'er zijn ongenoemde wijzigingen'
        Assert-Equal 6 @($comparison.Undeclared).Count 'alle zes de ongenoemde wijzigingen, niet alleen de eerste'
        Assert-Equal 6 @($comparison.Messages).Count 'een melding per ongenoemde wijziging'
        foreach ($expected in 'services: toegevoegd OfficeNieuw', 'geplande taken: toegevoegd \Microsoft\Office\Office Nieuwe Taak', 'opstartsleutels: toegevoegd', 'firewallregels: toegevoegd Microsoft Office Proef', 'drivers: toegevoegd Nieuwdriver', 'programma''s buiten Program Files: toegevoegd exe:C:\ProgramData\Microsoft\ClickToRun\Andere\nieuw.msi') {
            Assert-True (@($comparison.Messages | Where-Object { $_.Contains($expected) }).Count -eq 1) "de lijst noemt: $expected"
        }
        foreach ($declared in 'ClickToRunSvc', 'Office Automatic Updates 2.0', 'Office Feature Updates|', 'integrator.exe') {
            Assert-True (@($comparison.Messages | Where-Object { $_.Contains($declared) }).Count -eq 0) "wat het pakket noemt, staat niet in de lijst: $declared"
        }
    }

    Invoke-ImageTest -Name 'Office-configuratie: de echte configuratie is goed (kanaal zonder vaste versie, alleen Word, Excel en PowerPoint, updates uit, gedeelde activering)' -Action {
        Assert-Equal 0 @(Test-OfficeConfiguration -Path $configurationPath).Count 'geen problemen'
        $xml = New-Object System.Xml.XmlDocument
        $xml.Load($configurationPath)
        $add = $xml.DocumentElement.SelectSingleNode('Add')
        Assert-Equal 'MonthlyEnterprise' $add.GetAttribute('Channel') 'kanaal Monthly Enterprise'
        Assert-True (-not $add.HasAttribute('Version')) 'geen vaste versie: het image wordt elke maand opnieuw gebouwd (zie README)'
        Assert-Equal 'en-us,nl-nl' (@($add.SelectNodes('Product/Language') | ForEach-Object { $_.GetAttribute('ID') }) -join ',') 'talen'
        $excluded = @($add.SelectNodes('Product/ExcludeApp') | ForEach-Object { $_.GetAttribute('ID') })
        Assert-Equal ($script:RequiredExcludedApps -join ',') (($excluded | Sort-Object) -join ',') 'precies de verplichte uitsluitingen'
    }

    Invoke-ImageTest -Name 'Office-configuratie: elke afwijking wordt gemeld (uitsluiting weg, Word uitgesloten, updates aan, EULA, gedeelde activering, 32 bit, andere bron, ongeldige XML)' -Action {
        $original = [System.IO.File]::ReadAllText($configurationPath)
        $cases = @(
            @{ Pattern = 'ExcludeApp OneDrive ontbreekt'; From = '<ExcludeApp ID="OneDrive" />'; To = '' }
            @{ Pattern = 'ExcludeApp Teams ontbreekt'; From = '<ExcludeApp ID="Teams" />'; To = '' }
            @{ Pattern = 'ExcludeApp Outlook ontbreekt'; From = '<ExcludeApp ID="Outlook" />'; To = '' }
            @{ Pattern = 'ExcludeApp Groove ontbreekt'; From = '<ExcludeApp ID="Groove" />'; To = '' }
            @{ Pattern = 'ExcludeApp Word hoort niet'; From = '<ExcludeApp ID="Teams" />'; To = '<ExcludeApp ID="Teams" /><ExcludeApp ID="Word" />' }
            @{ Pattern = 'Updates Enabled moet FALSE'; From = 'Updates Enabled="FALSE"'; To = 'Updates Enabled="TRUE"' }
            @{ Pattern = 'AcceptEULA TRUE'; From = 'AcceptEULA="TRUE"'; To = 'AcceptEULA="FALSE"' }
            @{ Pattern = 'Level None'; From = 'Level="None"'; To = 'Level="Full"' }
            @{ Pattern = 'SharedComputerLicensing moet 1'; From = 'Name="SharedComputerLicensing" Value="1"'; To = 'Name="SharedComputerLicensing" Value="0"' }
            @{ Pattern = 'OfficeClientEdition moet 64'; From = 'OfficeClientEdition="64"'; To = 'OfficeClientEdition="32"' }
            @{ Pattern = 'SourcePath'; From = 'OfficeClientEdition="64"'; To = 'OfficeClientEdition="64" SourcePath="\\server\share"' }
            @{ Pattern = 'Version is geen buildnummer'; From = 'OfficeClientEdition="64"'; To = 'OfficeClientEdition="64" Version="latest"' }
            @{ Pattern = 'Channel ontbreekt'; From = ' Channel="MonthlyEnterprise"'; To = '' }
            @{ Pattern = 'sluiten elkaar uit'; From = '<Property Name="SharedComputerLicensing" Value="1" />'; To = '<Property Name="SharedComputerLicensing" Value="1" /><Property Name="DeviceBasedLicensing" Value="1" />' }
            @{ Pattern = 'niet toegestaan element: RemoveMSI'; From = '<Display '; To = '<RemoveMSI /><Display ' }
            @{ Pattern = 'precies een Product'; From = '</Product>'; To = '</Product><Product ID="VisioProRetail"><Language ID="en-us" /></Product>' }
            @{ Pattern = 'O365ProPlusRetail'; From = 'Product ID="O365ProPlusRetail"'; To = 'Product ID="ProPlus2024Volume"' }
        )
        $index = 0
        foreach ($case in $cases) {
            $index++
            Assert-True ($original.Contains($case.From)) "de proef gaat uit van tekst die er staat: $($case.From)"
            $path = Join-Path $workspace ("configuratie-$index.xml")
            [System.IO.File]::WriteAllText($path, $original.Replace($case.From, $case.To))
            $problems = @(Test-OfficeConfiguration -Path $path)
            Assert-True (@($problems | Where-Object { $_ -match $case.Pattern }).Count -ge 1) ("gemeld: $($case.Pattern); kreeg: " + ($problems -join ' | '))
        }
        $broken = Join-Path $workspace 'kapot.xml'
        [System.IO.File]::WriteAllText($broken, '<Configuration><Add>')
        Assert-True (@(Test-OfficeConfiguration -Path $broken)[0] -match 'geen geldige XML') 'ongeldige XML'
    }

    # Een wereld voor Invoke-OfficePackInstall: een map met pack.json, een nep van de ODT en de echte configuratie, en nepproviders voor het starten van programma's, de handtekening en het register.
    function New-OfficeWorld {
        param([string] $Name, [hashtable] $Options = @{})
        $root = Join-Path $workspace $Name
        $pack = Join-Path $root 'pack'
        $filesDirectory = Join-Path $pack 'files'
        New-Item -ItemType Directory -Path $filesDirectory -Force | Out-Null
        $odtName = $realPack.files[0].name
        $odtPath = Join-Path $filesDirectory $odtName
        if (-not $Options.ContainsKey('NoOdt')) { [System.IO.File]::WriteAllText($odtPath, ('nep van de ODT ' + $Name)) }
        $copy = [System.IO.File]::ReadAllText((Join-Path $packDirectory 'pack.json')) | ConvertFrom-Json
        if (Test-Path -LiteralPath $odtPath) { $copy.files[0].sha256 = (Get-FileHash -LiteralPath $odtPath -Algorithm SHA256).Hash.ToLowerInvariant() }
        if ($Options.ContainsKey('WrongHash')) { $copy.files[0].sha256 = ('0' * 64) }
        [System.IO.File]::WriteAllText((Join-Path $pack 'pack.json'), ($copy | ConvertTo-Json -Depth 10))
        $configuration = [System.IO.File]::ReadAllText($configurationPath)
        if ($Options.ContainsKey('UpdatesOn')) { $configuration = $configuration.Replace('Updates Enabled="FALSE"', 'Updates Enabled="TRUE"') }
        [System.IO.File]::WriteAllText((Join-Path $pack 'configuration.xml'), $configuration)
        $world = @{
            Pack = $pack
            InstallDir = (Join-Path $root 'Program Files\Microsoft Office')
            WorkRoot = (Join-Path $root 'work')
            Calls = (New-Object System.Collections.Generic.List[string])
            Registry = $null
            ExtractDir = ''
            Options = $Options
        }
        New-Item -ItemType Directory -Path $world.WorkRoot -Force | Out-Null
        if ($Options.ContainsKey('AlreadyInstalled')) { $world.Registry = @{ VersionToReport = '16.0.1.1' } }
        $world.Provider = @{
            Process = {
                param($File, $Arguments, $WorkingDirectory, $TimeoutSeconds)
                $leaf = Split-Path -Leaf $File
                $world.Calls.Add($leaf + ' ' + $Arguments + ' @' + $TimeoutSeconds)
                if ($leaf -like 'officedeploymenttool_*') {
                    if ($world.Options.ContainsKey('NoExtract')) { return 0 }
                    $match = [regex]::Match($Arguments, '/extract:"?([^"]+)"?$')
                    $directory = $match.Groups[1].Value
                    New-Item -ItemType Directory -Path $directory -Force | Out-Null
                    [System.IO.File]::WriteAllText((Join-Path $directory 'setup.exe'), 'nep van setup')
                    $world.ExtractDir = $directory
                    return 0
                }
                if ($leaf -eq 'setup.exe') {
                    if ($world.Options.ContainsKey('SetupExit')) { return [int] $world.Options['SetupExit'] }
                    $office16 = Join-Path $world.InstallDir 'root\Office16'
                    New-Item -ItemType Directory -Path $office16 -Force | Out-Null
                    foreach ($app in 'WINWORD.EXE', 'EXCEL.EXE', 'POWERPNT.EXE') {
                        if ($app -eq 'WINWORD.EXE' -and $world.Options.ContainsKey('MissingWord')) { continue }
                        [System.IO.File]::WriteAllText((Join-Path $office16 $app), 'nep')
                    }
                    if ($world.Options.ContainsKey('Unwanted')) { [System.IO.File]::WriteAllText((Join-Path $office16 'OUTLOOK.EXE'), 'nep') }
                    $shared = '1'
                    if ($world.Options.ContainsKey('NoShared')) { $shared = '0' }
                    $world.Registry = @{ VersionToReport = '16.0.99999.20000'; Platform = 'x64'; ProductReleaseIds = 'O365ProPlusRetail'; SharedComputerLicensing = $shared; Geheim = 'mag niet in de uitvoer' }
                    return 0
                }
                throw ('onverwacht programma: ' + $leaf)
            }.GetNewClosure()
            Signature = { param($Path) if ($world.Options.ContainsKey('BadSignature')) { return $false }; return $true }.GetNewClosure()
            Registry = { $world.Registry }.GetNewClosure()
        }
        return $world
    }

    Invoke-ImageTest -Name 'Office-installatie: een geslaagde installatie met nepproviders (eerst uitpakken, dan /configure; de versie in de uitvoer; de werkmap weg)' -Action {
        $world = New-OfficeWorld -Name 'goed'
        $script:OfficeLines.Clear()
        Invoke-OfficePackInstall -PackDirectory $world.Pack -WorkRoot $world.WorkRoot -InstallDir $world.InstallDir -Provider $world.Provider
        Assert-Equal 2 $world.Calls.Count 'twee programma''s gestart'
        Assert-True ($world.Calls[0] -match '^officedeploymenttool_20527-20150\.exe /quiet /extract:\S+ @180$') "uitpakken: $($world.Calls[0])"
        Assert-Equal 'setup.exe /configure configuration.xml @4800' $world.Calls[1] 'installeren met de configuratie, hoogstens 80 minuten'
        $lines = @($script:OfficeLines)
        Assert-True (@($lines | Where-Object { $_ -match '^RISE-OFFICE odt=officedeploymenttool_20527-20150\.exe word=.* VersionToReport=16\.0\.99999\.20000 Platform=x64 ProductReleaseIds=O365ProPlusRetail SharedComputerLicensing=1$' }).Count -eq 1) ('een regel met de versie: ' + ($lines -join ' | '))
        Assert-True (-not (($lines -join ' ').Contains('Geheim'))) 'alleen een vaste lijst met waarden van het register komt in de uitvoer'
        Assert-True ($lines[-1] -match '^OK: Word, Excel en PowerPoint staan er') 'de slotregel'
        Assert-True (-not (Test-Path -LiteralPath $world.ExtractDir)) 'de werkmap met de uitgepakte tool is weg'
    }

    Invoke-ImageTest -Name 'Office-installatie: -Plan toetst alleen en start niets' -Action {
        $world = New-OfficeWorld -Name 'plan'
        $script:OfficeLines.Clear()
        Invoke-OfficePackInstall -PackDirectory $world.Pack -WorkRoot $world.WorkRoot -InstallDir $world.InstallDir -Provider $world.Provider -Plan
        Assert-Equal 0 $world.Calls.Count 'er is niets gestart'
        Assert-True (@($script:OfficeLines | Where-Object { $_ -match '^PLAN: ' }).Count -eq 1) 'een planregel'
        Assert-True (-not (Test-Path -LiteralPath $world.InstallDir)) 'er is niets geinstalleerd'
    }

    Invoke-ImageTest -Name 'Office-installatie: elke fout stopt de build met een duidelijke reden, en de fouten voor de download kosten geen uur' -Action {
        $cases = @(
            @{ Name = 'hash'; Options = @{ WrongHash = $true }; Pattern = 'SHA-256 van officedeploymenttool_20527-20150\.exe klopt niet'; Calls = 0 }
            @{ Name = 'geenodt'; Options = @{ NoOdt = $true }; Pattern = 'Office Deployment Tool ontbreekt'; Calls = 0 }
            @{ Name = 'handtekening'; Options = @{ BadSignature = $true }; Pattern = 'geen geldige handtekening van Microsoft Corporation'; Calls = 0 }
            @{ Name = 'configuratie'; Options = @{ UpdatesOn = $true }; Pattern = 'configuration\.xml is niet goed: .*Updates Enabled moet FALSE'; Calls = 0 }
            @{ Name = 'alaanwezig'; Options = @{ AlreadyInstalled = $true }; Pattern = 'al een installatie van Office'; Calls = 0 }
            @{ Name = 'uitpakken'; Options = @{ NoExtract = $true }; Pattern = 'uitpakken van de Office Deployment Tool mislukte'; Calls = 1 }
            @{ Name = 'afsluitcode'; Options = @{ SetupExit = 1 }; Pattern = 'setup\.exe /configure eindigde met afsluitcode 1'; Calls = 2 }
            @{ Name = 'uitgesloten'; Options = @{ Unwanted = $true }; Pattern = 'uitgesloten: .*OUTLOOK\.EXE'; Calls = 2 }
            @{ Name = 'woord'; Options = @{ MissingWord = $true }; Pattern = 'ontbreekt: WINWORD\.EXE'; Calls = 2 }
            @{ Name = 'gedeeld'; Options = @{ NoShared = $true }; Pattern = 'SharedComputerLicensing staat niet op 1'; Calls = 2 }
        )
        foreach ($case in $cases) {
            $world = New-OfficeWorld -Name ('fout-' + $case.Name) -Options $case.Options
            $pattern = $case.Pattern
            Assert-Throws -Action { Invoke-OfficePackInstall -PackDirectory $world.Pack -WorkRoot $world.WorkRoot -InstallDir $world.InstallDir -Provider $world.Provider } -Pattern $pattern -Message ('de reden: ' + $case.Name)
            Assert-Equal $case.Calls $world.Calls.Count ('aantal gestarte programma''s bij ' + $case.Name)
            Assert-Equal 0 @(Get-ChildItem -LiteralPath $world.WorkRoot -ErrorAction SilentlyContinue).Count ('de werkmap is ook na een fout opgeruimd: ' + $case.Name)
        }
    }

    Invoke-ImageTest -Name 'Office-installatie: Invoke-OfficeProcess geeft de afsluitcode terug en stopt een proces dat te lang duurt' -Action {
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        Assert-Equal 3 (Invoke-OfficeProcess -FilePath $cmd -Arguments '/c exit 3' -WorkingDirectory $workspace -TimeoutSeconds 30) 'afsluitcode 3'
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Assert-Throws -Action { Invoke-OfficeProcess -FilePath $powershell -Arguments '-NoProfile -Command Start-Sleep -Seconds 60' -WorkingDirectory $workspace -TimeoutSeconds 2 } `
            -Pattern 'duurde langer dan 2 seconden' -Message 'een time-out stopt het proces'
    }

    Invoke-ImageTest -Name 'Office-installatie: de handtekeningcontrole (ongetekend is een fout, Microsoft is goed) en het logboek van de ODT bij een fout' -Action {
        $unsigned = Join-Path $workspace 'ongetekend.exe'
        [System.IO.File]::WriteAllText($unsigned, 'geen programma')
        Assert-True (-not (Test-OfficeSignature -Path $unsigned)) 'een ongetekend bestand'
        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        if ((Get-AuthenticodeSignature -LiteralPath $cmd).Status -eq 'Valid') { Assert-True (Test-OfficeSignature -Path $cmd) 'een bestand van Windows (Microsoft Corporation)' }

        $logs = Join-Path $workspace 'logs'
        New-Item -ItemType Directory -Path $logs -Force | Out-Null
        $old = Join-Path $logs 'oud.log'
        [System.IO.File]::WriteAllText($old, "oude regel`n")
        (Get-Item -LiteralPath $old).LastWriteTime = (Get-Date).AddHours(-3)
        $new = Join-Path $logs 'MACHINE-20261228-2300.log'
        $text = (1..80 | ForEach-Object { "regel $_ met een teken " + [char] 233 + ' en meer' }) -join "`n"
        [System.IO.File]::WriteAllText($new, $text, [System.Text.Encoding]::UTF8)
        $tail = @(Get-OfficeLogTail -Since (Get-Date).AddMinutes(-10) -Directory @($logs, (Join-Path $workspace 'bestaat-niet')) -Lines 5)
        Assert-Equal 6 $tail.Count 'de kop en vijf regels'
        Assert-Equal 'logboek MACHINE-20261228-2300.log:' $tail[0] 'het nieuwste logboek sinds de start'
        Assert-True ($tail[5] -cmatch '^[\x20-\x7E]+$') 'alleen ASCII'
        Assert-Equal 0 @(Get-OfficeLogTail -Since (Get-Date).AddMinutes(10) -Directory @($logs)).Count 'geen logboek na een latere tijd'
    }

    Invoke-ImageTest -Name 'Office-rooktest: een nepmap met drie programma''s van versie 16.0 slaagt; een ontbrekend, onjuist of uitgesloten programma mislukt met een reden' -Action {
        $smoke = Join-Path $packDirectory 'smoketest.ps1'
        $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        Assert-True (Test-Path -LiteralPath $csc) 'csc.exe van .NET Framework 4 is aanwezig (nodig voor een nepprogramma met een versie)'
        $source = Join-Path $workspace 'nep.cs'
        [System.IO.File]::WriteAllText($source, 'using System.Reflection; [assembly: AssemblyFileVersion("16.0.99999.20000")] [assembly: AssemblyInformationalVersion("16.0.99999.20000")] class P { static void Main() { } }')
        $fake = Join-Path $workspace 'nep16.exe'
        $null = & $csc /nologo /target:exe ("/out:" + $fake) $source
        Assert-True (Test-Path -LiteralPath $fake) 'het nepprogramma is gemaakt'
        $other = Join-Path $env:WINDIR 'System32\cmd.exe'

        $installDir = Join-Path $workspace 'rooktest\Microsoft Office'
        $office16 = Join-Path $installDir 'root\Office16'
        New-Item -ItemType Directory -Path $office16 -Force | Out-Null
        foreach ($app in 'WINWORD.EXE', 'EXCEL.EXE', 'POWERPNT.EXE') { Copy-Item -LiteralPath $fake -Destination (Join-Path $office16 $app) }
        $output = @(& $powershell -NoProfile -ExecutionPolicy Bypass -File $smoke -InstallDir $installDir -SkipSystemChecks)
        Assert-Equal 0 $LASTEXITCODE ('de rooktest slaagt: ' + ($output -join ' | '))
        Assert-Equal 'OK' $output[-1] 'de slotregel'

        Remove-Item -LiteralPath (Join-Path $office16 'EXCEL.EXE') -Force
        Copy-Item -LiteralPath $other -Destination (Join-Path $office16 'POWERPNT.EXE') -Force
        [System.IO.File]::WriteAllText((Join-Path $office16 'OUTLOOK.EXE'), 'nep')
        $output = @(& $powershell -NoProfile -ExecutionPolicy Bypass -File $smoke -InstallDir $installDir -SkipSystemChecks)
        Assert-Equal 1 $LASTEXITCODE 'mislukt'
        Assert-True (@($output | Where-Object { $_ -eq 'FAIL: EXCEL.EXE ontbreekt' }).Count -eq 1) 'een ontbrekend programma'
        Assert-True (@($output | Where-Object { $_ -match "^FAIL: POWERPNT\.EXE heeft versie '.*' en niet 16\.0\.x" }).Count -eq 1) 'een programma met een andere versie'
        Assert-True (@($output | Where-Object { $_ -eq 'FAIL: OUTLOOK.EXE staat er, maar is uitgesloten' }).Count -eq 1) 'een uitgesloten programma dat er toch is'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
