Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in PowerShell 7. Hij controleert de gegevens van de lockdown (image/policy/lockdown.json) tegen het
# schema en tegen de afspraken uit de opdracht en het ontwerp, en dat de bouwketen het script en het gegevensbestand
# oppakt. Er verandert niets aan deze machine.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageManifest.Lib.ps1')

$imageRoot = Get-ImageRoot
$dataPath = Join-Path $imageRoot 'policy\lockdown.json'
$scriptPath = Join-Path $imageRoot 'build\vm\Lockdown.ps1'
$schemaDirectory = Join-Path $imageRoot 'schemas'
$dataText = Get-Content -LiteralPath $dataPath -Raw
$data = $dataText | ConvertFrom-Json
$evidenceValues = @('BRON', 'AFGELEID', 'ANECDOTE', 'AANNAME')

function Test-AgainstSchema {
    param([string] $Json, [string] $Schema)
    return [bool] (Test-Json -Json $Json -SchemaFile (Join-Path $schemaDirectory $Schema) -ErrorAction SilentlyContinue)
}

function Get-AllItems {
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($list in @(
            $data.appx.remove, $data.appx.keep, $data.services.disable, $data.services.keep, $data.scheduledTasks.disable, $data.scheduledTasks.keep,
            $data.features.disable,
            $data.features.keep, $data.capabilities.remove, $data.capabilities.keep, $data.audit.checks,
            $data.audit.decisions, $data.userRights.set, $data.userRights.keep, $data.eventLogs.clear, $data.eventLogs.keep,
            $data.cleanup.tempFilePatterns, $data.cleanup.keep, $data.oneDrive.defaultUser.runValues)) {
        foreach ($item in @($list)) { $items.Add($item) }
    }
    $items.Add($data.oneDrive.uninstall)
    return , $items.ToArray()
}

function Get-Names {
    param([object[]] $Items)
    return , @($Items | ForEach-Object { [string] $_.name })
}

function Test-Overlap {
    param([object[]] $Remove, [object[]] $Keep)
    $hits = @()
    foreach ($removeName in (Get-Names $Remove)) {
        foreach ($keepName in (Get-Names $Keep)) {
            if ($removeName -like $keepName) { $hits += "$removeName ~ $keepName" }
        }
    }
    return $hits
}

Invoke-ImageTest -Name 'Gegevens: lockdown.json volgt het schema en weigert een slechte status, een onbekende sleutel en een ontbrekende sectie' -Action {
    Assert-True (Test-AgainstSchema $dataText 'lockdown.schema.json') 'het gegevensbestand volgt het schema'

    $bad = $dataText -replace '"evidence": "BRON"', '"evidence": "ZEKER"'
    Assert-True (-not (Test-AgainstSchema $bad 'lockdown.schema.json')) 'een onbekende bewijsstatus'

    $copy = $dataText | ConvertFrom-Json
    $copy | Add-Member -NotePropertyName extra -NotePropertyValue 1
    Assert-True (-not (Test-AgainstSchema ($copy | ConvertTo-Json -Depth 12) 'lockdown.schema.json')) 'een onbekende sleutel'

    $copy = $dataText | ConvertFrom-Json
    $copy.PSObject.Properties.Remove('audit')
    Assert-True (-not (Test-AgainstSchema ($copy | ConvertTo-Json -Depth 12) 'lockdown.schema.json')) 'een ontbrekende sectie'

    $copy = $dataText | ConvertFrom-Json
    $copy.appx.remove[0].PSObject.Properties.Remove('reason')
    Assert-True (-not (Test-AgainstSchema ($copy | ConvertTo-Json -Depth 12) 'lockdown.schema.json')) 'een punt zonder reden'

    $copy = $dataText | ConvertFrom-Json
    $copy.schemaVersion = 2
    Assert-True (-not (Test-AgainstSchema ($copy | ConvertTo-Json -Depth 12) 'lockdown.schema.json')) 'een onbekende schemaVersion'
}

Invoke-ImageTest -Name 'Gegevens: elk punt heeft een reden en een bewijsstatus, en een bron tenzij het een AANNAME is' -Action {
    $items = Get-AllItems
    Assert-True ($items.Count -ge 80) 'de lijsten zijn gevonden'
    $counts = @{ BRON = 0; AFGELEID = 0; ANECDOTE = 0; AANNAME = 0 }
    foreach ($item in $items) {
        $label = if ($null -ne $item.PSObject.Properties['name']) { $item.name } else { $item.reason }
        Assert-True (-not [string]::IsNullOrWhiteSpace([string] $item.reason)) "$label heeft een reden"
        Assert-True ($evidenceValues -ccontains [string] $item.evidence) "$label heeft een geldige bewijsstatus"
        $counts[[string] $item.evidence]++
        if ($item.evidence -cne 'AANNAME') {
            Assert-True (-not [string]::IsNullOrWhiteSpace([string] $item.source)) "$label is $($item.evidence) en heeft dus een bron"
        }
    }
    "Gegevens: $($items.Count) punten: BRON=$($counts['BRON']) AFGELEID=$($counts['AFGELEID']) ANECDOTE=$($counts['ANECDOTE']) AANNAME=$($counts['AANNAME'])" | Out-Host
    Assert-True ($counts['AANNAME'] -gt 0) 'de aannames zijn als aanname gemarkeerd'
}

Invoke-ImageTest -Name 'Gegevens: niets wat wordt verwijderd of uitgezet staat in de lijst niet aanraken' -Action {
    Assert-Equal 0 @(Test-Overlap $data.appx.remove $data.appx.keep).Count 'apps'
    Assert-Equal 0 @(Test-Overlap $data.services.disable $data.services.keep).Count 'diensten'
    Assert-Equal 0 @(Test-Overlap $data.features.disable $data.features.keep).Count 'onderdelen'
    Assert-Equal 0 @(Test-Overlap $data.capabilities.remove $data.capabilities.keep).Count 'mogelijkheden'
    Assert-Equal 0 @(Test-Overlap $data.eventLogs.clear $data.eventLogs.keep).Count 'logboeken'

    foreach ($pair in @(
            @($data.appx.remove, 'apps'), @($data.services.disable, 'diensten'), @($data.features.disable, 'onderdelen'),
            @($data.capabilities.remove, 'mogelijkheden'), @($data.eventLogs.clear, 'logboeken'))) {
        $names = Get-Names $pair[0]
        Assert-Equal $names.Count @($names | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique).Count "geen dubbele namen bij $($pair[1])"
        foreach ($name in $names) {
            Assert-True ($name -notmatch '[*?\[\]]') "$name bij $($pair[1]) heeft geen jokerteken"
        }
    }
    # Geplande taken: patronen met jokertekens, dus de vergelijking met de lijst niet aanraken gaat twee kanten op.
    $taskPatterns = Get-Names $data.scheduledTasks.disable
    Assert-Equal $taskPatterns.Count @($taskPatterns | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique).Count 'geen dubbele patronen bij taken'
    foreach ($keepName in (Get-Names $data.scheduledTasks.keep)) {
        foreach ($pattern in $taskPatterns) {
            Assert-True (-not (($pattern -like $keepName) -or ($keepName -like $pattern))) "de taak $keepName staat in niet aanraken en past bij $pattern"
        }
    }
    foreach ($item in @($data.cleanup.tempFilePatterns)) {
        Assert-True ($item.name -like '*rise*') "het patroon $($item.name) voor tijdelijke bestanden bevat rise"
    }
    $keptRights = Get-Names $data.userRights.keep
    foreach ($item in @($data.userRights.set)) {
        Assert-True ($keptRights -notcontains [string] $item.right) "het recht $($item.right) wordt gezet en staat niet in de lijst niet aanraken"
    }
}

Invoke-ImageTest -Name 'Gegevens: afsluiten, afsluiten op afstand en uit een dockingstation halen zijn alleen voor Administrators; de tijdzone en aanmelden blijven ongemoeid' -Action {
    $set = @{}
    foreach ($item in @($data.userRights.set)) { $set[[string] $item.right] = (@($item.principals) -join ',') }
    Assert-Equal 3 $set.Count 'alleen deze drie rechten staan in de lijst om te zetten'
    Assert-Equal '*S-1-5-32-544' $set['SeShutdownPrivilege'] 'SeShutdownPrivilege: alleen Administrators (S-1-5-32-544)'
    Assert-Equal '*S-1-5-32-544' $set['SeRemoteShutdownPrivilege'] 'SeRemoteShutdownPrivilege: alleen Administrators (S-1-5-32-544)'
    Assert-Equal '*S-1-5-32-544' $set['SeUndockPrivilege'] 'SeUndockPrivilege: alleen Administrators (S-1-5-32-544); een VM heeft geen dockingstation'
    $keep = Get-Names $data.userRights.keep
    foreach ($name in 'SeNetworkLogonRight', 'SeRemoteInteractiveLogonRight', 'SeServiceLogonRight') {
        Assert-True ($keep -contains $name) "$name staat in de lijst niet aanraken: zonder dit recht werkt WinRM, AVD of een dienst niet"
    }
    # De tijdzone blijft bij Users: of AVD (tijdzone-omleiding) of het automatisch instellen het nodig heeft, is niet gemeten. De reden staat in de lijst.
    Assert-True ($keep -contains 'SeTimeZonePrivilege' -and -not $set.ContainsKey('SeTimeZonePrivilege')) 'SeTimeZonePrivilege wordt niet gezet maar staat in de lijst niet aanraken'
    $timeZone = @($data.userRights.keep | Where-Object { $_.name -ceq 'SeTimeZonePrivilege' })[0]
    Assert-True ($timeZone.reason -match 'niet gemeten' -and $timeZone.source -match 'Learn') 'de reden zegt wat niet gemeten is en de bron is Learn'
    $undock = @($data.userRights.set | Where-Object { $_.right -ceq 'SeUndockPrivilege' })[0]
    Assert-True ($undock.reason -match 'dockingstation' -and $undock.source -match 'Learn') 'de reden noemt het dockingstation en de bron is Learn'
    $shutdown = @($data.userRights.set | Where-Object { $_.right -ceq 'SeShutdownPrivilege' })[0]
    Assert-True ($shutdown.source -match 'besluit 2' -and $shutdown.source -match 'Learn') 'de bron noemt het ontwerp en Learn'
    Assert-True ($shutdown.reason -match 'NoClose') 'de reden noemt dat NoClose alleen de knop verbergt'
    $noClose = @((Get-Content -LiteralPath (Join-Path $imageRoot 'policy\registry\shell.json') -Raw | ConvertFrom-Json).settings | Where-Object { $_.name -ceq 'NoClose' })
    Assert-Equal 1 $noClose.Count 'NoClose staat in shell.json'
    Assert-True ($noClose[0].note -match 'SeShutdownPrivilege' -and $noClose[0].note -match 'lockdown') 'de note van NoClose wijst naar het recht en de lockdown'
}

Invoke-ImageTest -Name 'Gegevens: de lijst niet aanraken noemt wat de opdracht noemt en alle diensten waaraan de firewall regels bindt' -Action {
    $keep = Get-Names $data.services.keep
    foreach ($name in 'RdAgent', 'WindowsAzureGuestAgent', 'TermService', 'Dnscache', 'Dhcp', 'sppsvc', 'CryptSvc', 'AppIDSvc', 'gpsvc', 'EventLog', 'Winmgmt', 'BITS', 'DoSvc',
        'WinRM', 'seclogon', 'RDAgentBootLoader', 'msiserver', 'Schedule', 'TrustedInstaller') {
        Assert-True ($keep -contains $name) "$name staat in de lijst niet aanraken"
    }
    $firewall = Get-Content -LiteralPath (Join-Path $imageRoot 'policy\firewall\base.json') -Raw | ConvertFrom-Json
    $bound = @($firewall.rules | Where-Object { $null -ne $_.PSObject.Properties['service'] } | ForEach-Object { $_.service } | Select-Object -Unique)
    Assert-True ($bound.Count -ge 6) 'de firewall bindt regels aan diensten'
    foreach ($service in $bound) {
        Assert-True ($keep -contains $service) "de firewall bindt een regel aan $service; de lockdown mag die dienst niet uitzetten"
    }
    $appKeep = Get-Names $data.appx.keep
    foreach ($name in 'Microsoft.WindowsStore', 'Microsoft.DesktopAppInstaller', 'Microsoft.VCLibs*', 'Microsoft.UI.Xaml*', 'Microsoft.SecHealthUI', 'Microsoft.WindowsCalculator', 'Microsoft.WindowsNotepad', 'Microsoft.Paint') {
        Assert-True ($appKeep -contains $name) "$name staat in de lijst niet aanraken voor apps"
    }
    foreach ($name in 'Security', 'System', 'Application') {
        Assert-True ((Get-Names $data.eventLogs.keep) -contains $name) "het logboek $name blijft"
    }
    Assert-True ((Get-Names $data.features.keep) -contains 'Microsoft-Hyper-V*') 'Hyper-V blijft: VBS en HVCI hebben het nodig'
}

Invoke-ImageTest -Name 'Gegevens: de lijst om te verwijderen noemt wat de opdracht noemt' -Action {
    $apps = Get-Names $data.appx.remove
    foreach ($name in 'Microsoft.Copilot', 'Microsoft.MicrosoftOfficeHub', 'MSTeams', 'MicrosoftWindows.Client.WebExperience', 'Microsoft.YourPhone', 'MicrosoftWindows.CrossDevice',
        'MicrosoftCorporationII.QuickAssist', 'Clipchamp.Clipchamp', 'Microsoft.WindowsFeedbackHub', 'Microsoft.GamingApp', 'Microsoft.XboxIdentityProvider',
        'Microsoft.XboxSpeechToTextOverlay', 'Microsoft.Xbox.TCUI', 'Microsoft.BingNews', 'Microsoft.BingWeather', 'Microsoft.MicrosoftSolitaireCollection', 'Microsoft.BingSearch') {
        Assert-True ($apps -contains $name) "$name staat in de lijst om te verwijderen"
    }
    Assert-True ((Get-Names $data.services.disable) -contains 'WebClient') 'WebClient gaat uit (verzoek van applicatiecontrole)'
    $features = Get-Names $data.features.disable
    foreach ($name in 'SMB1Protocol', 'MicrosoftWindowsPowerShellV2Root', 'TelnetClient', 'TFTP', 'Containers-DisposableClientVM', 'Microsoft-Windows-Subsystem-Linux', 'Printing-PrintToPDFServices-Features', 'Printing-XPSServices-Features') {
        Assert-True ($features -contains $name) "$name gaat uit"
    }
    Assert-True ((Get-Names $data.capabilities.remove) -contains 'App.Support.QuickAssist') 'Quick Assist als mogelijkheid'
    $logs = Get-Names $data.eventLogs.clear
    Assert-True ($logs -contains 'Microsoft-Windows-CodeIntegrity/Operational') 'CodeIntegrity'
    Assert-True ($logs -contains 'Windows PowerShell') 'Windows PowerShell'
    Assert-Equal 4 @($logs | Where-Object { $_ -like 'Microsoft-Windows-AppLocker/*' }).Count 'de vier AppLocker-logboeken'
    Assert-Equal 'Users\Default\NTUSER.DAT' $data.oneDrive.defaultUser.hive 'de Default-hive, relatief aan de systeemschijf'
    Assert-Equal 'OneDriveSetup' @($data.oneDrive.defaultUser.runValues)[0].name 'de Run-waarde van OneDrive'
}

Invoke-ImageTest -Name 'Gegevens: de host doet geen updates (diensten en taken van Windows Update, Edge Update en Office uit; BITS blijft volgens Learn) en elk punt dat mag mislukken is gemarkeerd' -Action {
    $disable = @{}
    foreach ($item in @($data.services.disable)) { $disable[[string] $item.name] = $item }
    foreach ($name in 'wuauserv', 'UsoSvc', 'WaaSMedicSvc', 'edgeupdate', 'edgeupdatem') {
        Assert-True ($disable.ContainsKey($name)) "$name gaat uit"
        Assert-True ($null -ne $disable[$name].PSObject.Properties['optional'] -and $disable[$name].optional -eq $true) "$name heeft optional: een dienst die niet uit wil, laat de build niet falen"
    }
    Assert-True ($null -eq $data.services.disable[0].PSObject.Properties['optional']) 'WebClient heeft geen optional: dat blijft een fout'
    Assert-True (-not $disable.ContainsKey('BITS') -and -not $disable.ContainsKey('DoSvc') -and -not $disable.ContainsKey('ClickToRunSvc')) 'BITS, Delivery Optimization en ClickToRunSvc gaan niet uit'
    $bits = @($data.services.keep | Where-Object { $_.name -ceq 'BITS' })[0]
    Assert-True ($bits.evidence -ceq 'BRON' -and $bits.source -match 'bits-startup-type' -and $bits.reason -match 'Disabled') 'BITS blijft met Learn als bron: het starttype hoort niet op Disabled'
    Assert-True ($disable['WaaSMedicSvc'].reason -match 'NIET GEMETEN' -and $disable['WaaSMedicSvc'].evidence -ceq 'AANNAME') 'van WaaSMedicSvc is niet gemeten of hij de diensten weer aanzet'

    $patterns = @($data.scheduledTasks.disable | ForEach-Object { [string] $_.name })
    foreach ($pattern in '\MicrosoftEdgeUpdate*', '\Microsoft\Office\Office Automatic Updates*', '\Microsoft\Office\Office Feature Updates*', '\Microsoft\Windows\WindowsUpdate\*',
        '\Microsoft\Windows\UpdateOrchestrator\*', '\Microsoft\Windows\WaaSMedic\*') {
        Assert-True ($patterns -contains $pattern) "de taken $pattern gaan uit"
    }
    foreach ($item in @($data.scheduledTasks.disable)) {
        Assert-True ($item.optional -eq $true) "$($item.name) heeft optional"
        Assert-True (([string] $item.name).StartsWith('\')) "$($item.name) begint met een backslash"
    }
    Assert-Equal 0 @($data.scheduledTasks.keep).Count 'er is geen taak die bewust blijft'

    # De taken die het pakket van Office zelf noemt: de updates gaan uit, de monitor van ClickToRun blijft.
    $office = Get-Content -LiteralPath (Join-Path $imageRoot 'packs\rise-office\pack.json') -Raw | ConvertFrom-Json
    $officeTasks = @($office.declares.scheduledTasks)
    Assert-True ($officeTasks.Count -ge 5) 'het pakket noemt taken'
    foreach ($task in $officeTasks) {
        $hit = @($patterns | Where-Object { ([string] $task) -like $_ }).Count -gt 0
        if ($task -match 'Updates') { Assert-True $hit "de taak $task gaat uit" }
        if ($task -match 'Service Monitor') { Assert-True (-not $hit) "de taak $task blijft" }
    }
}

Invoke-ImageTest -Name 'Gegevens: de lockdown herhaalt geen beleid en zet de opdrachtregel van procescreatie nergens aan' -Action {
    foreach ($value in @($data.oneDrive.defaultUser.runValues)) {
        Assert-True ($value.key -like 'Software\Microsoft\Windows\CurrentVersion\Run') 'alleen de Run-sleutel van de Default-hive'
    }
    $allItems = Get-AllItems
    Assert-True (@($allItems | Where-Object { $null -ne $_.PSObject.Properties['name'] -and $_.name -eq 'DisableFileSyncNGSC' }).Count -eq 0) 'het beleid van OneDrive staat in windows.json en niet hier'

    # De pakketten die windows.json met beleid tegen terugkeer blokkeert, moeten de lockdown ook verwijderen.
    $windows = Get-Content -LiteralPath (Join-Path $imageRoot 'policy\registry\windows.json') -Raw | ConvertFrom-Json
    $blocked = @(
        $windows.settings | Where-Object { $_.key -match 'RemoveDefaultMicrosoftStorePackages\\[^\\]+_[a-z0-9]{13}$' } |
            ForEach-Object { ($_.key -split '\\')[-1] -replace '_[a-z0-9]{13}$', '' } | Select-Object -Unique
    )
    Assert-True ($blocked.Count -ge 3) 'windows.json blokkeert pakketten tegen terugkeer'
    $apps = Get-Names $data.appx.remove
    foreach ($name in $blocked) {
        Assert-True ($apps -contains $name) "windows.json blokkeert $name en de lockdown verwijdert hem"
    }

    $check = @($data.audit.checks)[0]
    Assert-Equal 'ProcessCreationIncludeCmdLine_Enabled' $check.name 'de controle op de opdrachtregel'
    Assert-Equal 1 ([int] $check.forbiddenValue) 'waarde 1 is verboden'
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $imageRoot 'policy\registry') -Filter '*.json') {
        $settings = @((Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json).settings)
        foreach ($setting in $settings | Where-Object { $_.name -eq 'ProcessCreationIncludeCmdLine_Enabled' }) {
            Assert-Equal 0 ([int] $setting.value) "$($file.Name) zet de opdrachtregel van procescreatie aan"
        }
    }
    $decisions = @($data.audit.decisions | ForEach-Object { $_.decision })
    Assert-True ($decisions -contains 'niet aanzetten') 'de keuze om de opdrachtregel niet aan te zetten is vastgelegd'
}

Invoke-ImageTest -Name 'Staat: het schema van state\lockdown.json accepteert de uitvoer en weigert een plan, ontbrekende stappen en onbekende sleutels' -Action {
    $hash = ('a' * 64)
    $valid = @{
        schemaVersion = 1
        mode = 'apply'
        dataSha256 = $hash
        steps = @(
            @{ name = 'services'; changed = @('WebClient'); unchanged = @(); absent = @(); skipped = @(); notes = @() },
            @{ name = 'features'; changed = @(); unchanged = @('TelnetClient'); absent = @('TFTP'); skipped = @(@{ name = 'x'; reason = 'NonRemovable' }); restartNeeded = $false; notes = @('een notitie') },
            @{ name = 'remove-staging'; changed = @('C:\RISE-build'); unchanged = @(); absent = @(); skipped = @(); notes = @() }
        )
    }
    Assert-True (Test-AgainstSchema ($valid | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json') 'een geldige staat'

    $bad = $valid.Clone(); $bad.mode = 'plan'
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json')) 'een plan schrijft geen staat'
    $bad = $valid.Clone(); $bad.Remove('steps')
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json')) 'stappen zijn verplicht'
    $bad = $valid.Clone(); $bad.dataSha256 = 'abc'
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json')) 'een hash heeft 64 tekens'
    $bad = $valid.Clone(); $bad.profileId = 'x'
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json')) 'geen profielgegevens in de staat'
    $bad = $valid.Clone(); $bad.steps = @(@{ name = 'x'; changed = @() })
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 8) 'lockdown-state.schema.json')) 'een stap heeft alle lijsten'
}

Invoke-ImageTest -Name 'Bouwketen: Read-PostPackStep neemt Lockdown.ps1 aan en het manifest zet lockdown.json in de bouwmap' -Action {
    $workspace = New-TestWorkspace
    try {
        New-Item -ItemType Directory -Path (Join-Path $workspace 'image\build\vm') -Force | Out-Null
        Copy-Item -LiteralPath $scriptPath -Destination (Join-Path $workspace 'image\build\vm\Lockdown.ps1')
        [IO.File]::WriteAllText((Join-Path $workspace 'image\build\post-pack-steps.json'), '{ "schemaVersion": 1, "steps": [ { "name": "lockdown", "path": "image/build/vm/Lockdown.ps1" } ] }')
        $sha = ('d' * 40)
        $steps = @(Read-PostPackStep -RepositoryRoot $workspace -Repository 'voorbeeld/rise' -CommitSha $sha)
        Assert-Equal 1 $steps.Count 'een stap'
        Assert-Equal 'lockdown' $steps[0].name 'naam'
        Assert-True ($steps[0].scriptUri -ceq "https://raw.githubusercontent.com/voorbeeld/rise/$sha/image/build/vm/Lockdown.ps1") 'URL bij de vaste commit'
        $text = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($scriptPath)) -replace "`r`n", "`n"
        $expected = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($text))
        Assert-Equal $expected $steps[0].sha256Checksum 'de controlesom is die van de inhoud met LF'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }

    $manifest = New-ImageManifest -RepositoryRoot (Get-RepositoryRoot) -CommitSha ('e' * 40) -Packs @() -GeneratedUtc ([datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal))
    $entries = @($manifest.Files)
    $dataEntry = @($entries | Where-Object { $_.target -eq 'C:\RISE-build\policy\lockdown.json' })
    Assert-Equal 1 $dataEntry.Count 'lockdown.json komt in C:\RISE-build\policy'
    Assert-Equal 'build' $dataEntry[0].class 'en blijft niet in het image'
    Assert-True (@($entries | Where-Object { $_.target -eq 'C:\RISE-build\vm\Lockdown.ps1' }).Count -eq 1) 'het script komt ook in de bouwmap'
}

Invoke-ImageTest -Name 'Script: de staat die het script in PowerShell 7 schrijft, volgt het schema' -Action {
    $workspace = New-TestWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        $staging = Join-Path $workspace 'RISE-build'
        New-Item -ItemType Directory -Path (Join-Path $root 'state'), (Join-Path $staging 'policy'), (Join-Path $workspace 'Temp') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $root 'build-info.json') -Value '{}'
        Copy-Item -LiteralPath $dataPath -Destination (Join-Path $staging 'policy\lockdown.json')
        $global:LockdownDataTestRemoved = $false
        $global:LockdownDataTestRights = @{
            SeShutdownPrivilege = [string[]] @('*S-1-5-32-544', '*S-1-5-32-545', '*S-1-5-32-551')
            SeRemoteShutdownPrivilege = [string[]] @('*S-1-5-32-544')
            SeUndockPrivilege = [string[]] @('*S-1-5-32-544', '*S-1-5-32-545')
            SeTimeZonePrivilege = [string[]] @('*S-1-5-32-544', '*S-1-5-19', '*S-1-5-32-545')
            SeNetworkLogonRight = [string[]] @('*S-1-1-0', '*S-1-5-32-544')
        }
        $provider = @{
            IsElevated = { $true }
            GetProvisionedApps = {
                if ($global:LockdownDataTestRemoved) { return }
                [pscustomobject]@{ Name = 'Microsoft.Copilot'; PackageName = 'Microsoft.Copilot_1.0_neutral_~_8wekyb3d8bbwe' }
            }
            RemoveProvisionedApp = { param($PackageName) $global:LockdownDataTestRemoved = $true }
            GetInstalledApps = { @() }
            RemoveInstalledApp = { param($PackageFullName) }
            RunProgram = { param($Path, $Arguments) 0 }
            TestDefaultUserValue = { param($Hive, $Key, $Name) $false }
            RemoveDefaultUserValue = { param($Hive, $Key, $Name) }
            ProtectDirectory = { param($Path) }
            GetDirectoryAccess = { param($Path) [pscustomobject]@{ Protected = $true; Sids = @('S-1-5-18', 'S-1-5-32-544') } }
            GetUserRights = {
                $copy = @{}
                foreach ($name in @($global:LockdownDataTestRights.Keys)) { $copy[$name] = [string[]] @($global:LockdownDataTestRights[$name]) }
                return $copy
            }
            SetUserRights = {
                param($Rights)
                foreach ($name in @($Rights.Keys)) { $global:LockdownDataTestRights[$name] = [string[]] @($Rights[$name]) }
            }
            GetService = { param($Name) $null }
            DisableService = { param($Name) $true }
            GetScheduledTasks = { @() }
            DisableScheduledTask = { param($Path, $Name) 'Disabled' }
            GetFeatures = { @() }
            DisableFeature = { param($Name) $false }
            GetCapabilities = { @() }
            RemoveCapability = { param($Name) $false }
            GetRegistryValue = { param($Key, $Name) $null }
            ClearEventLog = { param($Name) 'cleared' }
            Sleep = { param($Seconds) }
        }
        $lines = @(& $scriptPath -Apply -Root $root -StagingRoot $staging -WindowsDirectory $workspace -TempDirectory (Join-Path $workspace 'Temp') -Provider $provider)
        Assert-True ($lines[-1] -like 'RISE lockdown klaar*') 'het script slaagt in PowerShell 7'
        $stateText = Get-Content -LiteralPath (Join-Path $root 'state\lockdown.json') -Raw
        Assert-True (Test-AgainstSchema $stateText 'lockdown-state.schema.json') 'de staat volgt het schema'
        $state = $stateText | ConvertFrom-Json
        Assert-Equal 'appx-provisioned,appx-installed,onedrive,services,tasks,features,capabilities,audit,user-rights,temp-files,logs,state-empty,event-logs,remove-staging' (@($state.steps | ForEach-Object { $_.name }) -join ',') 'de stappen'
        Assert-Equal 'SeShutdownPrivilege,SeUndockPrivilege' (@(($state.steps | Where-Object { $_.name -eq 'user-rights' })[0].changed) -join ',') 'de staat noemt de rechten die veranderden'
        Assert-Equal '*S-1-5-32-544,*S-1-5-19,*S-1-5-32-545' (@($global:LockdownDataTestRights['SeTimeZonePrivilege']) -join ',') 'de tijdzone is ongemoeid'
        Assert-True (-not (Test-Path -LiteralPath $staging)) 'de bouwmap is weg'
        Assert-True (@(($stateText | ConvertFrom-Json).steps | Where-Object { $_.name -eq 'appx-provisioned' })[0].changed -contains 'Microsoft.Copilot') 'de staat noemt wat is verwijderd'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
        Remove-Variable -Name LockdownDataTestRemoved -Scope Global -ErrorAction SilentlyContinue
        Remove-Variable -Name LockdownDataTestRights -Scope Global -ErrorAction SilentlyContinue
    }
}

Write-TestSummary
