Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# Wat de toegestane lijst in de auditronde nog blokkeert (CodeIntegrityBlocks.Lib.ps1): de gebeurtenissen 3076, 3077 en 3089 uit het XML-bestand van het bewijs gelezen, per gebeurtenis de map (de eerste twee delen van
# het pad), de bestandsnaam, de ondertekenaar in het kort en UserWriteable, de aantallen, de verwachting van de eigenaar van de payload naast de meting en de sectie. De gegevens zijn gemaakt (XML in het formaat van
# image/tests/fixtures/appcontrol-audit); wat een profielmap lijkt, wordt hier opgebouwd. NIET gemeten: een echt bewijs van een auditronde met de lijst v2.

$usersRoot = 'C:\' + 'Users\'
$volume = '\Device\HarddiskVolume3\'
$root = Get-RepositoryRoot

function New-EventXml {
    param([int] $Id, [string] $Activity, [hashtable] $Data, [string] $Time = '2026-12-26T08:00:00.0000000Z', [int] $Record = 0)
    $items = New-Object System.Collections.Generic.List[string]
    foreach ($name in $Data.Keys) { $items.Add('    <Data Name="' + $name + '">' + [Security.SecurityElement]::Escape([string] $Data[$name]) + '</Data>') }
    $recordLine = $(if ($Record -gt 0) { "    <EventRecordID>$Record</EventRecordID>" } else { '' })
    return @(
        '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event">'
        '  <System>'
        '    <Provider Name="Microsoft-Windows-CodeIntegrity" Guid="{4ee76bd8-3cf4-44a0-a0ac-3937643e37a3}" />'
        "    <EventID>$Id</EventID>"
        "    <TimeCreated SystemTime=`"$Time`" />"
        $recordLine
        "    <Correlation ActivityID=`"{$Activity}`" />"
        '    <Channel>Microsoft-Windows-CodeIntegrity/Operational</Channel>'
        '  </System>'
        '  <EventData>'
        ($items -join "`n")
        '  </EventData>'
        '</Event>') -join "`n"
}

function New-BlockEvent {
    param([int] $Id = 3076, [string] $Activity, [string] $Path, [string] $Writeable = 'false', [string] $Policy = 'RISE-AppControl-Allow-Audit', [int] $Record = 0)
    return (New-EventXml -Id $Id -Activity $Activity -Record $Record -Data ([ordered]@{ 'File Name' = $Path; 'Process Name' = ($volume + 'Windows\System32\svchost.exe'); PolicyName = $Policy; UserWriteable = $Writeable }))
}

function New-SignatureEvent {
    param([string] $Activity, [string] $Publisher = 'Microsoft Corporation', [string] $Type = '1', [int] $Record = 0)
    return (New-EventXml -Id 3089 -Activity $Activity -Record $Record -Data ([ordered]@{ SignatureType = $Type; PublisherName = $Publisher; IssuerName = 'Microsoft Code Signing PCA 2024' }))
}

# Een bewijs met van alles: de gastagent (twee keer, ondertekend), een ongetekend programma in System32, een gehandhaafde blokkade onder Users (een profielmap), de Run Command-handler (een bekend bestand en een extra
# bestand), de Entra-handler met UserWriteable true (een pad dat een pad-regel dekt) en een gebeurtenis zonder 3089.
function New-EvidenceText {
    $parts = New-Object System.Collections.Generic.List[string]
    $a1 = '00000000-0000-0000-0000-000000000101'
    $parts.Add((New-BlockEvent -Activity $a1 -Path ($volume + 'WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341\WaAppAgent.exe')))
    $parts.Add((New-SignatureEvent -Activity $a1))
    $a2 = '00000000-0000-0000-0000-000000000102'
    $parts.Add((New-BlockEvent -Activity $a2 -Path ($volume + 'WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341\WaAppAgent.exe')))
    $parts.Add((New-SignatureEvent -Activity $a2))
    $c1 = '00000000-0000-0000-0000-000000000103'
    $parts.Add((New-BlockEvent -Activity $c1 -Path ($volume + 'Windows\System32\foo.exe')))
    $parts.Add((New-SignatureEvent -Activity $c1 -Publisher 'Unknown' -Type '0'))
    $d1 = '00000000-0000-0000-0000-000000000104'
    $parts.Add((New-BlockEvent -Id 3077 -Activity $d1 -Path ($volume + 'Users\jan.jansen\AppData\Local\Temp\x.exe') -Writeable 'true' -Policy 'RISE-AppControl-Deny-Base'))
    $e1 = '00000000-0000-0000-0000-000000000105'
    $parts.Add((New-BlockEvent -Activity $e1 -Path ($volume + 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows\2.8.6.542\bin\RunCommandHandler.exe')))
    $parts.Add((New-SignatureEvent -Activity $e1))
    $f1 = '00000000-0000-0000-0000-000000000106'
    $parts.Add((New-BlockEvent -Activity $f1 -Path ($volume + 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows\2.8.6.542\bin\Extra.Helper.dll')))
    $parts.Add((New-SignatureEvent -Activity $f1 -Publisher 'Contoso Ltd.'))
    $g1 = '00000000-0000-0000-0000-000000000107'
    $parts.Add((New-BlockEvent -Activity $g1 -Path ('C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\1.0.0.1\AADLoginForWindowsHandler.exe') -Writeable 'true'))
    $parts.Add((New-SignatureEvent -Activity $g1 -Publisher 'Unknown' -Type '0'))
    $h1 = '00000000-0000-0000-0000-000000000108'
    $parts.Add((New-BlockEvent -Activity $h1 -Path ($volume + 'Program Files\Tool\bar.dll')))
    return ($parts -join "`n")
}

$defaultPatterns = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*', '%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe', '%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe')

$work = New-TestWorkspace
try {
    $file = Join-Path $work 'codeintegrity-events.xml'
    [IO.File]::WriteAllText($file, (New-EvidenceText), [Text.UTF8Encoding]::new($false))

    Invoke-ImageTest -Name 'Pad, map en bestand: het volume valt weg in drie vormen, de map is de eerste twee delen, onder Users alleen Users, en een GUID of een rare naam wordt niet getoond' -Action {
        Assert-Equal 'Windows\x.exe' (ConvertTo-CiRelativePath -Path '\Device\HarddiskVolume3\Windows\x.exe') 'het volume van het apparaat'
        Assert-Equal 'Windows\x.exe' (ConvertTo-CiRelativePath -Path 'C:\Windows\x.exe') 'een stationsletter'
        Assert-Equal 'Windows\x.exe' (ConvertTo-CiRelativePath -Path '\??\C:\Windows\x.exe') 'het voorvoegsel van de kernel'
        Assert-Equal '' (ConvertTo-CiRelativePath -Path $null) 'zonder pad'
        Assert-Equal 'WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341' (Get-CiFolderLabel -RelativePath 'WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341\WaAppAgent.exe') 'de eerste twee delen'
        Assert-Equal 'Windows\System32' (Get-CiFolderLabel -RelativePath 'Windows\System32\drivers\x.sys') 'ook bij een diepere map'
        Assert-Equal 'Windows' (Get-CiFolderLabel -RelativePath 'Windows\x.exe') 'een bestand direct in een map: een deel'
        Assert-Equal '(wortel)' (Get-CiFolderLabel -RelativePath 'x.exe') 'een bestand zonder map'
        Assert-Equal 'Users' (Get-CiFolderLabel -RelativePath 'Users\jan.jansen\AppData\x.exe') 'onder Users alleen Users: de profielmap blijft weg'
        Assert-Equal 'Program Files\(niet getoond)' (Get-CiFolderLabel -RelativePath 'Program Files\{00000000-0000-0000-0000-000000000001}\x.exe') 'een GUID als map wordt niet getoond'
        Assert-Equal '(niet getoond)' (Get-CiFileLabel -RelativePath 'Windows\bestand$@.exe') 'een bestandsnaam met rare tekens'
        Assert-Equal 'x.exe' (Get-CiFileLabel -RelativePath 'Windows\System32\x.exe') 'de bestandsnaam is het laatste deel'
        # Onder Packages\Plugins is de pluginmap (het derde deel) de map: geen versienummer en geen verdere delen; alleen letters, cijfers, punt, streepje en underscore, hoogstens 60 tekens.
        Assert-Equal 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows' (Get-CiFolderLabel -RelativePath 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.19\bin\RunCommandExtension.exe') 'de pluginmap, zonder versie en zonder de rest'
        Assert-Equal 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows' (Get-CiFolderLabel -RelativePath 'packages\plugins\Microsoft.CPlat.Core.RunCommandWindows\x.dll') 'ook als het bestand direct in de pluginmap staat en met andere hoofdletters in Packages\Plugins'
        Assert-Equal 'Packages\Plugins' (Get-CiFolderLabel -RelativePath 'Packages\Plugins\x.exe') 'een bestand direct onder Packages\Plugins heeft geen pluginmap'
        Assert-Equal 'Packages\Plugins\(niet getoond)' (Get-CiFolderLabel -RelativePath 'Packages\Plugins\bestand$@\1.0\x.exe') 'een pluginmap met rare tekens'
        Assert-Equal 'Packages\Plugins\(niet getoond)' (Get-CiFolderLabel -RelativePath ('Packages\Plugins\' + ('A' * 61) + '\1.0\x.exe')) 'een pluginmap van 61 tekens'
        Assert-Equal ('Packages\Plugins\' + ('A' * 60)) (Get-CiFolderLabel -RelativePath ('Packages\Plugins\' + ('A' * 60) + '\1.0\x.exe')) 'een pluginmap van 60 tekens'
        Assert-Equal 'Packages\Plugins\(niet getoond)' (Get-CiFolderLabel -RelativePath 'Packages\Plugins\{00000000-0000-0000-0000-000000000001}\1.0\x.exe') 'een GUID als pluginmap'
        Assert-Equal 'Program Files (x86)\Microsoft\Edge' (Get-CiFolderLabel -RelativePath 'Program Files (x86)\Microsoft\Edge\Application\msedge.exe' -Depth 3) 'met Depth 3 de eerste drie delen'
        Assert-Equal 'Program Files\Contoso' (Get-CiFolderLabel -RelativePath 'Program Files\Contoso\app.exe' -Depth 3) 'met Depth 3 en een korter pad alleen wat er is'
    }

    Invoke-ImageTest -Name 'Lezen: 3076, 3077 en 3089 uit XML-fragmenten (ook onder een wortelelement), de aantallen per ID, de ondertekenaars per ActivityID en een bestand dat er niet is of geen XML is' -Action {
        $read = Read-CiBlockEvent -EventsFile $file
        Assert-Equal '' $read.Problem "het bestand is te lezen ($($read.Problem))"
        Assert-True ($read.Counts['3076'] -eq 7 -and $read.Counts['3077'] -eq 1 -and $read.Counts['3089'] -eq 6) "de aantallen: 7 keer 3076, 1 keer 3077 en 6 keer 3089 ($($read.Counts['3076']), $($read.Counts['3077']), $($read.Counts['3089']))"
        Assert-Equal 8 @($read.Blocks).Count 'acht blokkades (3076 en 3077)'
        $guest = @($read.Blocks | Where-Object { $_.Relative -like 'WindowsAzure\GuestAgent_*' })
        Assert-True ($guest.Count -eq 2 -and $guest[0].UserWriteable -eq 'false' -and $guest[0].Policy -eq 'RISE-AppControl-Allow-Audit') 'de velden van een gebeurtenis'
        Assert-Equal 'Microsoft Corporation' ([string] $read.Signatures['00000000-0000-0000-0000-000000000101'][0]) 'de uitgever uit de gebeurtenis 3089'
        Assert-Equal '' ([string] $read.Signatures['00000000-0000-0000-0000-000000000103'][0]) 'Unknown met SignatureType 0 is geen uitgever'
        $wrapped = Join-Path $work 'wrapped.xml'
        [IO.File]::WriteAllText($wrapped, ('<Events>' + (New-EvidenceText) + '</Events>'), [Text.UTF8Encoding]::new($false))
        Assert-Equal 7 ((Read-CiBlockEvent -EventsFile $wrapped).Counts['3076']) 'ook onder een wortelelement'
        Assert-True ((Read-CiBlockEvent -EventsFile (Join-Path $work 'bestaat-niet.xml')).Problem -match 'bestaat niet') 'een bestand dat er niet is'
        $broken = Join-Path $work 'kapot.xml'
        [IO.File]::WriteAllText($broken, '<Event><System>', [Text.UTF8Encoding]::new($false))
        Assert-True ((Read-CiBlockEvent -EventsFile $broken).Problem -match 'niet te lezen') 'een bestand dat geen XML is'
    }

    Invoke-ImageTest -Name 'De samenvatting: het totaal en per ID, de verschillende bestanden, de rijen per map en bestand met ondertekenaar en UserWriteable (het meeste eerst), en de verwachting van de eigenaar van de payload naast de meting' -Action {
        $summary = Get-CiBlockSummary -EventsFile $file -PathPatterns $defaultPatterns
        Assert-True ($summary.Ok -and $summary.Total -eq 8 -and $summary.Counts['3076'] -eq 7 -and $summary.Counts['3077'] -eq 1) 'de aantallen per ID en het totaal'
        Assert-Equal 7 $summary.Files 'zeven verschillende bestanden (de gastagent twee keer)'
        $first = $summary.Rows[0]
        Assert-True ($first.Id -eq 3076 -and $first.Folder -eq 'WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341' -and $first.File -eq 'WaAppAgent.exe' -and $first.Signer -eq 'Microsoft Corporation' -and $first.UserWriteable -eq 'false' -and $first.Count -eq 2) 'de eerste rij heeft het hoogste aantal'
        $users = @($summary.Rows | Where-Object { $_.Id -eq 3077 })[0]
        Assert-True ($users.Folder -eq 'Users' -and $users.File -eq 'x.exe' -and $users.Signer -eq 'onbekend (geen 3089)' -and $users.UserWriteable -eq 'true') 'een gehandhaafde blokkade onder Users: de profielmap blijft weg en zonder 3089 is de ondertekenaar onbekend'
        $unsigned = @($summary.Rows | Where-Object { $_.File -eq 'foo.exe' })[0]
        Assert-Equal 'ongetekend' $unsigned.Signer 'Unknown is ongetekend'
        Assert-True (@($summary.Policies | Where-Object { $_.Name -eq 'RISE-AppControl-Allow-Audit' -and $_.Count -eq 7 }).Count -eq 1 -and @($summary.Policies | Where-Object { $_.Name -eq 'RISE-AppControl-Deny-Base' -and $_.Count -eq 1 }).Count -eq 1) 'het beleid dat de gebeurtenissen schreef'
        $byText = @{}
        foreach ($row in $summary.Expectations) { $byText[$row.Text] = $row }
        $guestRow = @($summary.Expectations | Where-Object { $_.Text -like '*GuestAgent_**' })[0]
        Assert-True ($guestRow.Count -eq 2 -and $guestRow.Files -eq 1) 'de gastagent: twee gebeurtenissen voor een bestand (AFWIJKING)'
        Assert-Equal 0 @($summary.Expectations | Where-Object { $_.Text -like '*SecAgent*' })[0].Count 'SecAgent: geen (klopt)'
        Assert-Equal 1 @($summary.Expectations | Where-Object { $_.Text -like '*AADLoginForWindows*' })[0].Count 'de Entra-extensie: een gebeurtenis'
        Assert-Equal 1 @($summary.Expectations | Where-Object { $_.Text -like '*zeven bestanden van de Run Command-handler*' })[0].Count 'een van de zeven bestanden van de Run Command-handler'
        Assert-Equal 1 @($summary.Expectations | Where-Object { $_.Text -like '*een ander bestand in de map van de Run Command-handler*' })[0].Count 'een extra bestand in de map van de handler'
        Assert-True ($summary.PathRuleEvents -eq 3 -and $summary.PathRuleWriteable -eq 1 -and $summary.PathRuleWriteableKnown -eq 3) "de gebeurtenissen die een pad-regel dekt: de gastagent (2) en de Entra-handler (1, UserWriteable true) ($($summary.PathRuleEvents), $($summary.PathRuleWriteable))"
        $noPatterns = Get-CiBlockSummary -EventsFile $file
        Assert-Equal 0 $noPatterns.PathRuleEvents 'zonder patronen dekt geen pad-regel iets'
    }

    Invoke-ImageTest -Name 'De sectie: de aantallen, de verwachting naast de meting (klopt en AFWIJKING), de tabel met map, bestand, ondertekenaar en UserWriteable, gemaskeerd en alleen ASCII; zonder gebeurtenissen, zonder bewijs en met een bestand dat niet te lezen was' -Action {
        $summary = Get-CiBlockSummary -EventsFile $file -PathPatterns $defaultPatterns
        $lines = @(Get-CiBlockSectionLine -Summary $summary)
        $text = $lines -join "`n"
        Assert-True ($text.Contains('3076 (auditmodus): 7, 3077 (gehandhaafd): 1, samen 8 voor 7 verschillende bestanden; 3089 (handtekeningen, voor de ondertekenaar): 6')) "de aantallen`n$text"
        Assert-True ($text.Contains('Beleid dat de gebeurtenissen schreef (PolicyName): RISE-AppControl-Allow-Audit (7), RISE-AppControl-Deny-Base (1)')) 'het beleid'
        Assert-True ($text.Contains('| Verwachting | Gemeten | Uitkomst |') -and $text -match '\| geen 3076 voor WindowsAzure\\GuestAgent_\* \(de gastagent, pad-regel\) \| 2 gebeurtenissen, 1 bestanden \| AFWIJKING \|' -and $text -match '\| geen 3076 voor WindowsAzure\\SecAgent \(pad-regel\) \| 0 gebeurtenissen, 0 bestanden \| klopt \|') "de verwachting naast de meting`n$text"
        Assert-True ($text -match 'UserWriteable false \| 3 gebeurtenissen voor bestanden die een pad-regel dekt, daarvan 1 met UserWriteable true \(3 met een bekende waarde\) \| AFWIJKING: een pad-regel geldt gehandhaafd niet') "de regel over UserWriteable bij pad-regels`n$text"
        Assert-True ($text.Contains('| ID | Map (eerste twee delen; onder Packages\Plugins de pluginmap) | Bestand | Ondertekenaar | UserWriteable | Aantal |') -and $text.Contains('| 3076 | WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341 | WaAppAgent.exe | Microsoft Corporation | false | 2 |') -and $text.Contains('| 3077 | Users | x.exe | onbekend (geen 3089) | true | 1 |')) "de tabel`n$text"
        Assert-True ($text.Contains('| 3076 | Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows | RunCommandHandler.exe | Microsoft Corporation | false | 1 |') -and $text.Contains('| 3076 | Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows | AADLoginForWindowsHandler.exe | ongetekend | true | 1 |')) "onder Packages\Plugins staat de pluginmap in de tabel, niet alleen Packages\Plugins`n$text"
        Assert-True ($text -match '\| geen 3076 voor een bestand in een andere pluginmap onder Packages\\Plugins \(een andere plugin dan de drie die de lijst kent\) \| 0 gebeurtenissen, 0 bestanden \| klopt \|') "zonder een andere plugin klopt die rij`n$text"
        Assert-True (-not $text.Contains('jan.jansen') -and -not $text.Contains($usersRoot) -and $text -cnotmatch '[^\x20-\x7e\n]') 'gemaskeerd: geen profielmap en alleen ASCII'
        Assert-True ($text.Contains('Ze geldt alleen voor een image met die lijst')) 'de verwachting geldt alleen voor een image met de lijst v2'

        $empty = @(Get-CiBlockSectionLine -Summary (Get-CiBlockSummary -EventsFile '' -PathPatterns $defaultPatterns)) -join "`n"
        Assert-True ($empty.Contains('3076 (auditmodus): 0, 3077 (gehandhaafd): 0, samen 0 voor 0 verschillende bestanden') -and $empty.Contains('Geen gebeurtenis 3076 of 3077 in het bewijs') -and -not $empty.Contains('AFWIJKING') -and -not $empty.Contains('| ID |')) "zonder gebeurtenissen klopt alles en er is geen tabel`n$empty"
        Assert-True ((@(Get-CiBlockSectionLine -Summary $null) -join ' ').Contains('NIET gelezen')) 'zonder bewijs: NIET gelezen'
        $problem = Get-CiBlockSummary -EventsFile (Join-Path $work 'bestaat-niet.xml')
        Assert-True (-not $problem.Ok -and (@(Get-CiBlockSectionLine -Summary $problem) -join ' ') -match 'NIET gelezen: het bestand met de gebeurtenissen bestaat niet') 'een bestand dat er niet is: NIET gelezen met de reden'
    }

    Invoke-ImageTest -Name 'De tabel toont hoogstens 40 rijen en zegt hoeveel er ontbreken' -Action {
        $many = Join-Path $work 'veel.xml'
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($i in 1..60) {
            $activity = '00000000-0000-0000-0000-' + ('{0:D12}' -f $i)
            $parts.Add((New-BlockEvent -Activity $activity -Path ($volume + "Windows\System32\bestand$i.dll")))
        }
        [IO.File]::WriteAllText($many, ($parts -join "`n"), [Text.UTF8Encoding]::new($false))
        $summary = Get-CiBlockSummary -EventsFile $many
        Assert-True ($summary.Total -eq 60 -and @($summary.Rows).Count -eq 40 -and $summary.RowsOmitted -eq 20) 'veertig rijen, twintig weggelaten'
        $text = @(Get-CiBlockSectionLine -Summary $summary) -join "`n"
        Assert-True ($text.Contains('Nog 20 rijen niet getoond') -and @($text -split "`n" | Where-Object { $_ -match '^\| 3076 \|' }).Count -eq 40) 'de zin en veertig rijen'
    }

    Invoke-ImageTest -Name 'De echte fixtures van de auditronde (image/tests/fixtures/appcontrol-audit) zijn te lezen: platform.xml geeft een blokkade voor een bibliotheek van de gastagent met Microsoft Corporation als ondertekenaar' -Action {
        $platform = Join-Path $root 'image\tests\fixtures\appcontrol-audit\platform.xml'
        $summary = Get-CiBlockSummary -EventsFile $platform -PathPatterns $defaultPatterns
        Assert-True ($summary.Ok -and $summary.Total -ge 1) "platform.xml is te lezen ($($summary.Problem))"
        $row = @($summary.Rows)[0]
        Assert-True ($row.Folder -like 'WindowsAzure\GuestAgent_*' -and $row.Signer -eq 'Microsoft Corporation' -and $row.UserWriteable -eq 'false') "de rij uit de fixture: $($row.Folder) $($row.File) $($row.Signer) $($row.UserWriteable)"
        Assert-True ($summary.PathRuleEvents -ge 1) 'de gastagent valt onder de pad-regel'
    }

    Invoke-ImageTest -Name 'Windows\Installer\MSI*.tmp: de aangepaste acties van de MSI''s van de AVD-agent (pad-regels van de lijst) hebben een eigen rij in de verwachting; zonder zulke gebeurtenissen klopt de rij' -Action {
        $installer = Join-Path $work 'installer.xml'
        $parts = New-Object System.Collections.Generic.List[string]
        $n = 0
        foreach ($path in 'Windows\Installer\MSI8CA8.tmp', 'Windows\Installer\MSI8CA8.tmp-0\RDMonitoringAgentInstallActions.dll', 'Windows\Installer\MSI8CA8.tmp-0\Microsoft.Deployment.WindowsInstaller.dll') {
            $n++
            $activity = '00000000-0000-0000-0000-' + ('{0:D12}' -f (300 + $n))
            $parts.Add((New-BlockEvent -Activity $activity -Path ($volume + $path)))
        }
        # Een bestand onder Windows\Installer dat geen MSI*.tmp is, valt buiten de pad-regels en telt niet mee in deze rij.
        $parts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000310' -Path ($volume + 'Windows\Installer\{00000000-0000-0000-0000-000000000001}\icon.exe')))
        [IO.File]::WriteAllText($installer, ($parts -join "`n"), [Text.UTF8Encoding]::new($false))
        $summary = Get-CiBlockSummary -EventsFile $installer -PathPatterns $defaultPatterns
        $row = @($summary.Expectations | Where-Object { $_.Text -like 'geen 3076 voor Windows\Installer\MSI*.tmp*' })
        Assert-Equal 1 $row.Count 'een rij voor Windows\Installer\MSI*.tmp'
        Assert-True ($row[0].Count -eq 3 -and $row[0].Files -eq 3) 'drie gebeurtenissen voor drie bestanden; het bestand dat geen MSI*.tmp is, telt niet mee'
        $text = @(Get-CiBlockSectionLine -Summary $summary) -join "`n"
        Assert-True ($text -match '\| geen 3076 voor Windows\\Installer\\MSI\*\.tmp \(de aangepaste acties van de MSI''s van de AVD-agent, pad-regels\) \| 3 gebeurtenissen, 3 bestanden \| AFWIJKING \|') "de rij staat in de sectie`n$text"
        $clean = Get-CiBlockSummary -EventsFile $file -PathPatterns $defaultPatterns
        $cleanRow = @($clean.Expectations | Where-Object { $_.Text -like 'geen 3076 voor Windows\Installer\MSI*.tmp*' })
        Assert-True ($cleanRow.Count -eq 1 -and $cleanRow[0].Count -eq 0) 'zonder zulke gebeurtenissen klopt de rij'
    }

    Invoke-ImageTest -Name 'Packages\Plugins: de pluginmap in de rijen, een eigen rij voor de originele Run Command-extensie van de test-VM (de drie ongetekende bestanden van run 51945388371) en elk bestand in een andere pluginmap als AFWIJKING (de eerste tien, de rest als een regel)' -Action {
        $plugins = Join-Path $work 'plugins.xml'
        $parts = New-Object System.Collections.Generic.List[string]
        $n = 0
        foreach ($name in 'RunCommandExtension.exe', 'ExtensionEventLogger.dll', 'Newtonsoft.Json.dll') {
            $n++
            $activity = '00000000-0000-0000-0000-' + ('{0:D12}' -f (200 + $n))
            $parts.Add((New-BlockEvent -Activity $activity -Path ($volume + 'Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.19\bin\' + $name)))
            $parts.Add((New-SignatureEvent -Activity $activity -Publisher 'Unknown' -Type '0'))
        }
        $other = '00000000-0000-0000-0000-000000000210'
        $parts.Add((New-BlockEvent -Activity $other -Path ($volume + 'Packages\Plugins\Contoso.Other.Plugin\2.0.1\bin\Other.dll')))
        $parts.Add((New-SignatureEvent -Activity $other -Publisher 'Contoso Ltd.'))
        foreach ($i in 1..12) {
            $activity = '00000000-0000-0000-0000-' + ('{0:D12}' -f (300 + $i))
            $parts.Add((New-BlockEvent -Activity $activity -Path ($volume + "Packages\Plugins\Fabrikam.Many.Plugin\1.0\bestand$i.dll")))
        }
        [IO.File]::WriteAllText($plugins, ($parts -join "`n"), [Text.UTF8Encoding]::new($false))
        $summary = Get-CiBlockSummary -EventsFile $plugins -PathPatterns $defaultPatterns
        $row = @($summary.Expectations | Where-Object { $_.Text -like '*Microsoft.CPlat.Core.RunCommandWindows*' })
        Assert-True ($row.Count -eq 1 -and $row[0].Count -eq 3 -and $row[0].Files -eq 3 -and $row[0].Text -eq 'geen 3076 voor Microsoft.CPlat.Core.RunCommandWindows (de originele Run Command-extensie van onze test-VM, pad-regel)') 'de rij voor de originele Run Command-extensie: drie gebeurtenissen voor drie bestanden'
        Assert-Equal 0 @($summary.Expectations | Where-Object { $_.Text -like '*zeven bestanden van de Run Command-handler*' })[0].Count 'de handler (RunCommandHandlerWindows) is een andere plugin en heeft hier niets'
        $otherRows = @($summary.Expectations | Where-Object { $_.Text -like 'geen 3076 voor * in Packages\Plugins\*' })
        Assert-Equal 10 $otherRows.Count 'tien rijen voor bestanden in andere pluginmappen (en daarnaast een regel voor de rest)'
        $contoso = @($otherRows | Where-Object { $_.Text -eq 'geen 3076 voor Other.dll in Packages\Plugins\Contoso.Other.Plugin (een andere plugin dan die de lijst kent)' })
        Assert-True ($contoso.Count -eq 1 -and $contoso[0].Count -eq 1 -and $contoso[0].Files -eq 1) 'het bestand in een andere pluginmap, met zijn pluginmap'
        $rest = @($summary.Expectations | Where-Object { $_.Text -eq 'geen 3076 voor nog 3 andere bestanden in een andere pluginmap onder Packages\Plugins' })
        Assert-True ($rest.Count -eq 1 -and $rest[0].Count -eq 3 -and $rest[0].Files -eq 3) 'de rest: 13 bestanden in andere pluginmappen, tien getoond en drie samen'
        Assert-Equal 0 @($summary.Expectations | Where-Object { $_.Text -like 'geen 3076 voor een bestand in een andere pluginmap*' }).Count 'met andere pluginmappen staat de rij zonder afwijking er niet'
        $text = @(Get-CiBlockSectionLine -Summary $summary) -join "`n"
        Assert-True ($text.Contains('| geen 3076 voor Microsoft.CPlat.Core.RunCommandWindows (de originele Run Command-extensie van onze test-VM, pad-regel) | 3 gebeurtenissen, 3 bestanden | AFWIJKING |') -and $text.Contains('| geen 3076 voor Other.dll in Packages\Plugins\Contoso.Other.Plugin (een andere plugin dan die de lijst kent) | 1 gebeurtenissen, 1 bestanden | AFWIJKING |')) "de rijen staan als AFWIJKING in de sectie`n$text"
        Assert-True ($text.Contains('| 3076 | Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows | RunCommandExtension.exe | ongetekend | false | 1 |') -and $text.Contains('| 3076 | Packages\Plugins\Contoso.Other.Plugin | Other.dll | Contoso Ltd. | false | 1 |')) "de tabel noemt de pluginmap per bestand`n$text"
        Assert-True ($text -cnotmatch '[^\x20-\x7e\n]') 'alleen ASCII'
    }

    # De tweede lezing na de aanvalstest: alleen nieuwe gebeurtenissen (een hoger recordnummer dan de eerste lezing) onder Program Files, Program Files (x86), ProgramData of Windows\Installer.
    $afterBound = 100
    $afterFile = Join-Path $work 'na-aanvalstest.xml'
    $afterParts = New-Object System.Collections.Generic.List[string]
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000401' -Path ($volume + 'Program Files\Old\old.exe') -Record 90))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000402' -Path ($volume + 'Program Files (x86)\Microsoft\Edge\Application\msedge.exe') -Record 101))
    $afterParts.Add((New-SignatureEvent -Activity '00000000-0000-0000-0000-000000000402' -Record 102))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000403' -Path ($volume + 'Program Files (x86)\Microsoft\Edge\Application\120.0.1\msedge.dll') -Record 103))
    $afterParts.Add((New-SignatureEvent -Activity '00000000-0000-0000-0000-000000000403' -Record 104))
    $afterParts.Add((New-BlockEvent -Id 3077 -Activity '00000000-0000-0000-0000-000000000404' -Path ($volume + 'ProgramData\Tool\x.exe') -Writeable 'true' -Record 105))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000405' -Path ($volume + 'Windows\Installer\{00000000-0000-0000-0000-000000000001}\setup.exe') -Record 106))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000406' -Path ($volume + 'Users\jan.jansen\AppData\Local\Temp\evil.exe') -Writeable 'true' -Record 107))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000407' -Path ($volume + 'Windows\Temp\x.exe') -Record 108))
    $afterParts.Add((New-BlockEvent -Activity '00000000-0000-0000-0000-000000000408' -Path ($volume + 'Windows\System32\foo.dll') -Record 109))
    foreach ($copy in 1..2) {
        $afterParts.Add((New-BlockEvent -Activity ('00000000-0000-0000-0000-00000000041' + $copy) -Path ($volume + 'Program Files\Contoso\app.exe') -Record (110 + $copy)))
    }
    [IO.File]::WriteAllText($afterFile, ($afterParts -join "`n"), [Text.UTF8Encoding]::new($false))

    Invoke-ImageTest -Name 'Het hoogste recordnummer van de eerste lezing is de grens voor nieuw (ook met gebeurtenissen 3089 en zonder nummers)' -Action {
        Assert-Equal 112 ([int] (Read-CiBlockEvent -EventsFile $afterFile).MaxRecordId) 'het hoogste recordnummer in het bestand'
        Assert-Equal 112 ([int] (Get-CiBlockSummary -EventsFile $afterFile).MaxRecordId) 'ook in de samenvatting van de eerste lezing'
        Assert-Equal 0 ([int] (Get-CiBlockSummary -EventsFile $file).MaxRecordId) 'zonder EventRecordID in de gebeurtenissen: 0'
        Assert-Equal 0 ([int] (Get-CiBlockSummary -EventsFile '').MaxRecordId) 'zonder bestand: 0'
        Assert-Equal 101 ([int] @((Read-CiBlockEvent -EventsFile $afterFile).Blocks | Where-Object { $_.Relative -like '*msedge.exe' })[0].RecordId) 'een blokkade heeft haar recordnummer'
    }

    Invoke-ImageTest -Name 'De tweede lezing: alleen nieuwe gebeurtenissen onder Program Files, Program Files (x86), ProgramData en Windows\Installer; profielmappen, Windows\Temp en System32 vallen weg, de map heeft drie delen en een GUID wordt niet getoond' -Action {
        $summary = Get-CiAfterSummary -EventsFile $afterFile -AfterRecordId $afterBound
        Assert-True ($summary.Ok -and $summary.Total -eq 6 -and $summary.Counts['3076'] -eq 5 -and $summary.Counts['3077'] -eq 1 -and $summary.Files -eq 5) "het totaal: 6 gebeurtenissen voor 5 bestanden ($($summary.Total), $($summary.Files))"
        Assert-Equal 4 $summary.Dropped 'vier gebeurtenissen vielen weg: een oude, een profielmap, Windows\Temp en System32'
        $first = $summary.Rows[0]
        Assert-True ($first.Folder -eq 'Program Files\Contoso' -and $first.File -eq 'app.exe' -and $first.Count -eq 2 -and $first.Signer -eq 'onbekend (geen 3089)') 'de eerste rij heeft het hoogste aantal'
        $edge = @($summary.Rows | Where-Object { $_.File -eq 'msedge.exe' })[0]
        Assert-True ($edge.Id -eq 3076 -and $edge.Folder -eq 'Program Files (x86)\Microsoft\Edge' -and $edge.Signer -eq 'Microsoft Corporation' -and $edge.UserWriteable -eq 'false' -and $edge.Count -eq 1) 'Edge: de eerste drie delen van de map, de ondertekenaar uit 3089 en UserWriteable'
        $data = @($summary.Rows | Where-Object { $_.File -eq 'x.exe' })[0]
        Assert-True ($data.Id -eq 3077 -and $data.Folder -eq 'ProgramData\Tool' -and $data.UserWriteable -eq 'true') 'een gehandhaafde blokkade onder ProgramData met UserWriteable true'
        $installer = @($summary.Rows | Where-Object { $_.File -eq 'setup.exe' })[0]
        Assert-Equal 'Windows\Installer\(niet getoond)' $installer.Folder 'een GUID in het pad wordt niet getoond'
        Assert-True ($summary.EdgeEvents -eq 2 -and $summary.EdgeFiles -eq 2 -and $summary.MsedgeEvents -eq 1) 'Edge: twee gebeurtenissen voor twee bestanden, een voor msedge.exe zelf'
        $everything = Get-CiAfterSummary -EventsFile $afterFile -AfterRecordId 0
        Assert-True ($everything.Total -eq 7 -and $everything.Dropped -eq 3) 'met grens 0 telt ook de oude gebeurtenis mee'
        $none = Get-CiAfterSummary -EventsFile '' -AfterRecordId $afterBound
        Assert-True ($none.Ok -and $none.Total -eq 0 -and @($none.Rows).Count -eq 0) 'zonder nieuwe gebeurtenissen: een lege samenvatting'
        Assert-True (-not (Get-CiAfterSummary -EventsFile (Join-Path $work 'bestaat-niet.xml')).Ok) 'een bestand dat er niet is'
    }

    Invoke-ImageTest -Name 'De tweede lezing, de sectie: de tabel met drie delen van de map, het totaal, het antwoord over Edge (NEE, JA voor msedge.exe, niet te zeggen), wat niet gemeten is, en hoogstens 40 rijen' -Action {
        $summary = Get-CiAfterSummary -EventsFile $afterFile -AfterRecordId $afterBound
        $state = [pscustomobject]@{ Attempted = $true; Ok = $true; Skipped = $false; Detail = ''; AfterRecordId = [long] $afterBound; Read = 12; Kept = 8; Chunks = 1; Truncated = $false; Seconds = 75; Summary = $summary }
        $text = @(Get-CiAfterSectionLine -State $state -EdgeOutcome 'allowed') -join "`n"
        Assert-True ($text.Contains('een recordnummer boven 100') -and $text.Contains('De VM vond 12 nieuwe gebeurtenissen (3076, 3077 en 3089) en bewaarde er 8 na het filter op het pad, in 1 stukken') -and $text.Contains('de lezing duurde 75 seconden (klok van de runner)')) "wat de lezing deed`n$text"
        Assert-True ($text.Contains('- Totaal: 3076 (auditmodus): 5, 3077 (gehandhaafd): 1, samen 6 voor 5 verschillende bestanden.')) 'het totaal'
        Assert-True ($text.Contains('| ID | Map (eerste drie delen) | Bestand | Ondertekenaar | UserWriteable | Aantal |') -and $text.Contains('| 3076 | Program Files (x86)\Microsoft\Edge | msedge.exe | Microsoft Corporation | false | 1 |') -and $text.Contains('| 3077 | ProgramData\Tool | x.exe | onbekend (geen 3089) | true | 1 |')) "de tabel`n$text"
        Assert-True ($text.Contains('- Dekt de basis van Windows (DefaultWindows) Edge? NEE, niet helemaal: de lezing heeft 2 gebeurtenissen voor 2 bestanden onder Program Files (x86)\Microsoft\Edge\Application (msedge.exe zelf: 1 gebeurtenissen;') -and $text.Contains('[AFGELEID: een 3076 zegt dat het bestand volgens de lijst niet is toegestaan')) "Edge in de tabel: de lijst dekt Edge niet helemaal`n$text"
        Assert-True ($text.Contains('dubbele groepen') -and $text.Contains('NIET gemeten: de duur van deze lezing')) 'wat niet gemeten is'
        Assert-True (-not $text.Contains('jan.jansen') -and -not $text.Contains($usersRoot) -and $text -cnotmatch '[^\x20-\x7e\n]') 'gemaskeerd en alleen ASCII'

        $noEdge = [pscustomobject]@{ Total = 1; Counts = @{ '3076' = 1; '3077' = 0 }; Files = 1; Rows = @([pscustomobject]@{ Id = 3076; Folder = 'Program Files\Contoso'; File = 'app.exe'; Signer = 'ongetekend'; UserWriteable = 'false'; Count = 1 }); RowsOmitted = 0; Dropped = 0; EdgeEvents = 0; EdgeFiles = 0; MsedgeEvents = 0; Ok = $true }
        $withNoEdge = { param($Outcome) $s = $state.PSObject.Copy(); $s.Summary = $noEdge; (@(Get-CiAfterSectionLine -State $s -EdgeOutcome $Outcome) -join "`n") }
        $allowed = & $withNoEdge 'allowed'
        Assert-True ($allowed.Contains('Dekt de basis van Windows (DefaultWindows) Edge? geen gebeurtenis voor msedge.exe of een ander bestand onder Program Files (x86)\Microsoft\Edge\Application, en Edge startte (ctl-edge, msedge.exe --version: allowed): de basis van Windows dekt msedge.exe [AFGELEID') -and $allowed.Contains('de hulpprocessen en een echte browsersessie niet (NIET gemeten)')) "geen gebeurtenis en Edge startte: JA voor msedge.exe, niet voor de rest`n$allowed"
        Assert-True ((& $withNoEdge 'absent').Contains('NIET te zeggen: Edge startte in deze ronde niet (ctl-edge: absent') -and (& $withNoEdge 'absent').Contains('Zet postBuild.platformApps op edge.')) 'Edge startte niet (absent): niet te zeggen, met de sleutel'
        Assert-True ((& $withNoEdge '').Contains('NIET te zeggen: de aanvalstest gaf geen uitkomst voor ctl-edge')) 'zonder uitkomst van ctl-edge: niet te zeggen'
        Assert-True ((& $withNoEdge 'error').Contains("NIET te zeggen: ctl-edge gaf error (Edge startte niet zoals verwacht)")) 'een andere uitkomst: niet te zeggen'

        $emptyState = $state.PSObject.Copy()
        $emptyState.Summary = Get-CiAfterSummary -EventsFile '' -AfterRecordId $afterBound
        $emptyText = @(Get-CiAfterSectionLine -State $emptyState -EdgeOutcome 'allowed') -join "`n"
        Assert-True ($emptyText.Contains("Geen nieuwe gebeurtenis 3076 of 3077 voor programma's buiten Windows na de aanvalstest.") -and -not $emptyText.Contains('| ID |') -and $emptyText.Contains('Edge startte (ctl-edge')) 'zonder nieuwe gebeurtenissen: geen tabel, wel het antwoord over Edge'

        $manyFile = Join-Path $work 'na-veel.xml'
        $many = New-Object System.Collections.Generic.List[string]
        foreach ($i in 1..50) { $many.Add((New-BlockEvent -Activity ('00000000-0000-0000-0000-' + ('{0:D12}' -f (500 + $i))) -Path ($volume + "Program Files\Tool$i\app$i.exe") -Record (200 + $i))) }
        [IO.File]::WriteAllText($manyFile, ($many -join "`n"), [Text.UTF8Encoding]::new($false))
        $big = Get-CiAfterSummary -EventsFile $manyFile -AfterRecordId $afterBound
        Assert-True ($big.Total -eq 50 -and @($big.Rows).Count -eq 40 -and $big.RowsOmitted -eq 10) 'veertig rijen, tien weggelaten'
        $bigState = $state.PSObject.Copy()
        $bigState.Summary = $big
        Assert-True ((@(Get-CiAfterSectionLine -State $bigState) -join "`n").Contains('Nog 10 rijen niet getoond')) 'de zin over de weggelaten rijen'

        Assert-True ((@(Get-CiAfterSectionLine -State $null) -join ' ').Contains('NIET gelezen: de tweede lezing van het bewijs')) 'zonder lezing: NIET gelezen'
        $skipped = [pscustomobject]@{ Attempted = $false; Ok = $false; Skipped = $true; Detail = 'de eerste lezing van het bewijs is er niet'; Summary = $null }
        Assert-True ((@(Get-CiAfterSectionLine -State $skipped) -join ' ').Contains('NIET gelezen: de eerste lezing van het bewijs is er niet.')) 'een overgeslagen lezing zegt waarom'
        Assert-True ((Get-CiAfterOutcomeText -State $state).StartsWith('6 nieuwe gebeurtenissen (3076: 5, 3077: 1) voor 5 bestanden buiten Windows; msedge.exe: 1 gebeurtenissen, andere bestanden onder Edge\Application: 1.') -and (Get-CiAfterOutcomeText -State $skipped).StartsWith('NIET gelezen:')) 'de korte zin voor de regels van de test-VM'
    }

    Invoke-ImageTest -Name 'De uitkomst van ctl-edge uit de aanvalstest van de test-VM (allowed, absent, error) en leeg als de aanvalstest er niets over zei' -Action {
        $edge = { param($Value) [pscustomobject]@{ Acceptance = [pscustomobject]@{ results = [pscustomobject]@{ 'ctl-run' = 'allowed'; 'ctl-edge' = $Value } } } }
        Assert-Equal 'allowed' (Get-CiEdgeOutcome -Result (& $edge 'allowed')) 'Edge startte'
        Assert-Equal 'absent' (Get-CiEdgeOutcome -Result (& $edge 'absent')) 'Edge staat niet in het profiel'
        Assert-Equal '' (Get-CiEdgeOutcome -Result ([pscustomobject]@{ Acceptance = [pscustomobject]@{ results = [pscustomobject]@{ 'ctl-run' = 'allowed' } } })) 'zonder ctl-edge in de resultaten'
        Assert-Equal '' (Get-CiEdgeOutcome -Result ([pscustomobject]@{ Acceptance = $null })) 'zonder aanvalstest'
        Assert-Equal '' (Get-CiEdgeOutcome -Result $null) 'zonder resultaat'
        $platform = @(Get-PlatformSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Evidence = $null; PlatformAcl = $null; PlatformAfter = $null }))
        Assert-Equal 0 $platform.Count 'zonder bewijs, ACL-meting en tweede lezing geen sectie'
    }

    # Een nep-Receive-VmEvidence voor Invoke-CiAfterRead: het schrijft een vooraf gemaakt bestand en onthoudt het voorvoegsel. De echte functie is getest in Test-BuildPostBuild.ps1 met een nep-VM.
    $script:MockReceive = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Xml = $null; Throws = ''; Truncated = $false }
    function Receive-VmEvidence {
        param($Session, [string] $OutputFile, [string] $ScriptPrefix = '', [string] $Purpose = '', [switch] $Clm)
        $script:MockReceive.Calls.Add([pscustomobject]@{ Prefix = $ScriptPrefix; Purpose = $Purpose; OutputFile = $OutputFile; Clm = [bool] $Clm })
        if ($script:MockReceive.Throws) { throw $script:MockReceive.Throws }
        if ($null -eq $script:MockReceive.Xml) { return [pscustomobject]@{ Header = [pscustomobject]@{ Read = 0; Truncated = $false }; Chunks = 0; File = $null; Events = 0; Facts = $null; Format = 'gzip-base64' } }
        [IO.File]::WriteAllText($OutputFile, $script:MockReceive.Xml, [Text.UTF8Encoding]::new($false))
        return [pscustomobject]@{ Header = [pscustomobject]@{ Read = 12; Truncated = $script:MockReceive.Truncated }; Chunks = 1; File = $OutputFile; Events = 8; Facts = $null; Format = $(if ($script:MockReceive.Xml.StartsWith('RISE-CI-COMPACT/')) { 'compact' } else { 'gzip-base64' }) }
    }

    Invoke-ImageTest -Name 'Invoke-CiAfterRead: de VM krijgt de grens (het hoogste recordnummer van de eerste lezing), de voorvoegsels van het pad en een korte telling van het logboek; het resultaat is de samenvatting; zonder nieuwe gebeurtenissen een lege samenvatting' -Action {
        $session = [pscustomobject]@{ ResourceGroup = 'rg'; VmName = 'vm'; WorkDirectory = $work; Clock = { [datetime]::UtcNow }; Sleep = { param($Seconds) } }
        $evidence = [pscustomobject]@{ Blocks = (Get-CiBlockSummary -EventsFile $afterFile); Truncated = $false }
        $script:MockReceive.Xml = [IO.File]::ReadAllText($afterFile)
        $script:MockReceive.Calls.Clear()
        $out = Join-Path $work 'out-na.xml'
        $state = Invoke-CiAfterRead -Session $session -Evidence $evidence -OutputFile $out
        Assert-True ($state.Attempted -and $state.Ok -and -not $state.Skipped -and $state.Detail -eq '') "de lezing lukte (reden: $($state.Detail))"
        Assert-Equal 1 $script:MockReceive.Calls.Count 'een export'
        $call = $script:MockReceive.Calls[0]
        Assert-Equal "`$RiseEvidenceAfterRecordId = 112`n`$RiseEvidencePathPrefixes = @('program files\','program files (x86)\','programdata\','windows\installer\')`n`$RiseEvidenceCountSeconds = 0`n" $call.Prefix 'het voorvoegsel: de grens, de voorvoegsels van het pad en geen tijd voor het tellen van het hele logboek'
        Assert-True ($call.Purpose -eq 'na de aanvalstest' -and $call.OutputFile -eq $out) 'de omschrijving en het bestand in de werkmap'
        Assert-True ($state.AfterRecordId -eq 112 -and $state.Read -eq 12 -and $state.Kept -eq 8 -and $state.Chunks -eq 1 -and $null -ne $state.Summary -and $state.Summary.Total -eq 0) 'de grens is 112 (alles in dit bestand is ouder: de samenvatting is leeg), de telling van de VM en de samenvatting'
        $state2 = Invoke-CiAfterRead -Session $session -Evidence ([pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $true; MaxRecordId = [long] $afterBound }; Truncated = $false }) -OutputFile $out
        Assert-True ($state2.Ok -and $state2.Summary.Total -eq 6 -and $state2.AfterRecordId -eq 100) 'met grens 100 telt het bestand zes nieuwe gebeurtenissen'
        $script:MockReceive.Xml = $null
        $state3 = Invoke-CiAfterRead -Session $session -Evidence $evidence -OutputFile $out
        Assert-True ($state3.Ok -and $state3.Summary.Total -eq 0 -and $state3.Kept -eq 0) 'de VM vond niets nieuws: een geldige, lege samenvatting'
        Assert-Equal 0 @(Get-CiAfterWarning -State $state3).Count 'geen waarschuwing'
    }

    Invoke-ImageTest -Name 'Invoke-CiAfterRead, wat niet gaat: een eerste lezing die er niet is, onleesbaar of ingekort is, te weinig tijd en een export die mislukt: Skipped met de reden (niets naar de VM) of een waarschuwing' -Action {
        $session = [pscustomobject]@{ ResourceGroup = 'rg'; VmName = 'vm'; WorkDirectory = $work; Clock = { [datetime]::UtcNow }; Sleep = { param($Seconds) } }
        $script:MockReceive.Calls.Clear()
        $script:MockReceive.Xml = $null
        $out = Join-Path $work 'out-na2.xml'
        $good = [pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $true; MaxRecordId = [long] 50 }; Truncated = $false }
        foreach ($case in @(
                @{ Name = 'geen eerste lezing'; Evidence = $null; Reason = 'de eerste lezing van het bewijs is er niet' }
                @{ Name = 'onleesbare eerste lezing'; Evidence = [pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $false; MaxRecordId = [long] 0 }; Truncated = $false }; Reason = 'de eerste lezing van het bewijs is er niet' }
                @{ Name = 'ingekorte eerste lezing'; Evidence = [pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $true; MaxRecordId = [long] 50 }; Truncated = $true }; Reason = 'de eerste lezing van het bewijs was ingekort' })) {
            $state = Invoke-CiAfterRead -Session $session -Evidence $case.Evidence -OutputFile $out
            Assert-True ($state.Skipped -and -not $state.Ok -and -not $state.Attempted -and $state.Detail.StartsWith($case.Reason)) "$($case.Name): overgeslagen met de reden ($($state.Detail))"
            Assert-Equal 0 @(Get-CiAfterWarning -State $state).Count "$($case.Name): geen waarschuwing"
            Assert-True ((@(Get-CiAfterSectionLine -State $state) -join ' ').Contains("NIET gelezen: $($state.Detail).")) "$($case.Name): de sectie zegt waarom"
        }
        Assert-Equal 0 $script:MockReceive.Calls.Count 'er ging niets naar de VM'
        Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes(3))
        try { $short = Invoke-CiAfterRead -Session $session -Evidence $good -OutputFile $out }
        finally { Set-RunDeadline -Utc $null }
        Assert-True ($short.Skipped -and $short.Detail -match 'er zijn nog maar [23] minuten over in deze stap en de tweede lezing begint pas bij minstens 8' -and $script:MockReceive.Calls.Count -eq 0) "te weinig tijd: overgeslagen ($($short.Detail))"
        $script:MockReceive.Throws = 'Het exporteren van de gebeurtenissen op de VM is mislukt: de agent antwoordt niet'
        $failed = Invoke-CiAfterRead -Session $session -Evidence $good -OutputFile $out
        $script:MockReceive.Throws = ''
        Assert-True ($failed.Attempted -and -not $failed.Ok -and -not $failed.Skipped -and $failed.Detail.StartsWith('de tweede lezing van het bewijs is mislukt: Het exporteren van de gebeurtenissen op de VM is mislukt')) "een export die mislukt gooit niet: de reden staat in Detail ($($failed.Detail))"
        $warning = @(Get-CiAfterWarning -State $failed)
        Assert-True ($warning.Count -eq 1 -and $warning[0].Contains('niet gelukt') -and $warning[0].Contains('NIET gemeten')) 'een mislukte lezing is een waarschuwing'
        Assert-Equal 0 @(Get-CiAfterWarning -State $null).Count 'zonder lezing geen waarschuwing'
    }

    # Het compacte bewijs van de lezing in Constrained Language Mode (Read-CodeIntegrityBlocks.ps1): records met < ertussen, velden met | en een spatie als >.
    $compactGuid = '00000000-0000-0000-0000-000000000201'
    $compactEdgeGuid = '00000000-0000-0000-0000-000000000202'
    $compactText = @(
        'RISE-CI-COMPACT/1', 'M|42|3'
        "E|3077|40|$compactGuid|true|RISE-AppControl-Allow|2|\Device\HarddiskVolume3\WindowsAzure\GuestAgent_2.7.0_1\WaAppAgent.exe"
        "S|$compactGuid|Microsoft>Corporation"
        "E|3077|41|$compactEdgeGuid|true|RISE-AppControl-Allow|1|\Device\HarddiskVolume3\Program>Files>(x86)\Microsoft\Edge\Application\msedge.exe"
        "S|$compactEdgeGuid|"
        'E|3076|39||||1|\Device\HarddiskVolume3\Users\jan\x.dll') -join '<'
    $compactFile = Join-Path $work 'compact.txt'
    [IO.File]::WriteAllText($compactFile, $compactText, [Text.UTF8Encoding]::new($false))
    $compactBroken = Join-Path $work 'compact-kapot.txt'
    [IO.File]::WriteAllText($compactBroken, 'RISE-CI-COMPACT/2<M|1|1', [Text.UTF8Encoding]::new($false))

    Invoke-ImageTest -Name 'Het compacte bewijs (Constrained Language Mode): Read-CiBlockEvent leest het zoals de XML (aantallen met herhaling, ondertekenaar per ActivityID met de spaties terug, hoogste recordnummer) en een kapot bestand geeft een reden' -Action {
        Assert-True ((Test-CiCompactFile -Path $compactFile) -and -not (Test-CiCompactFile -Path $file) -and -not (Test-CiCompactFile -Path (Join-Path $work 'bestaat-niet.txt'))) 'het formaat wordt aan het begin van het bestand herkend (XML niet, een bestand dat er niet is niet)'
        $read = Read-CiBlockEvent -EventsFile $compactFile
        Assert-Equal '' $read.Problem "het bestand is te lezen ($($read.Problem))"
        Assert-True ($read.Counts['3077'] -eq 3 -and $read.Counts['3076'] -eq 1 -and $read.Counts['3089'] -eq 3 -and $read.MaxRecordId -eq 42) "een bestand telt zoveel keer als zijn aantal; het hoogste recordnummer komt uit het record M ($($read.Counts['3077']), $($read.MaxRecordId))"
        Assert-Equal 4 @($read.Blocks).Count 'vier blokkades: twee keer de gastagent, een keer Edge en een keer een bibliotheek onder Users'
        $edge = @($read.Blocks | Where-Object { $_.Relative -like 'Program Files (x86)\Microsoft\Edge*' })[0]
        Assert-True ($edge.Id -eq 3077 -and $edge.UserWriteable -eq 'true' -and $edge.Policy -eq 'RISE-AppControl-Allow' -and $edge.RecordId -eq 41) 'de velden van een record E: de spaties zijn terug (Program Files (x86)), UserWriteable true'
        Assert-Equal 'Microsoft Corporation' ([string] $read.Signatures[$compactGuid][0]) 'de uitgever uit het record S, met de spatie terug'
        Assert-Equal '' ([string] $read.Signatures[$compactEdgeGuid][0]) 'een leeg veld bij S is ongetekend'
        Assert-True ((Read-CiBlockEvent -EventsFile $compactBroken).Problem -match 'compacte formaat') 'een versie die de pipeline niet kent: een reden'
    }

    Invoke-ImageTest -Name 'Een gehandhaafde bouw: de verwachtingen noemen 3077, Get-CiBlockProblem noemt elk platformonderdeel waar de lijst op blokkeert (3077) en een pad-regel die gehandhaafd niet geldt, en zegt dat het bewijs niet gelezen is als het ontbreekt; de sectie zegt dat het een voorwaarde is' -Action {
        $summary = Get-CiBlockSummary -EventsFile $compactFile -PathPatterns $defaultPatterns -EventLabel '3077'
        Assert-True ($summary.Ok -and $summary.EventLabel -eq '3077' -and $summary.Total -eq 4 -and $summary.Files -eq 3) 'de samenvatting van het compacte bewijs'
        Assert-True (@($summary.Expectations | Where-Object { $_.Text -like 'geen 3077 voor WindowsAzure\GuestAgent_*' })[0].Count -eq 2 -and @($summary.Expectations | Where-Object { $_.Text -like 'geen 3076 voor *' }).Count -eq 0) 'de verwachting zegt 3077 en telt de gastagent twee keer'
        $problems = @(Get-CiBlockProblem -Summary $summary)
        Assert-True ($problems.Count -eq 2 -and $problems[0].Contains('WindowsAzure\GuestAgent_* (de gastagent, pad-regel) (2 gebeurtenissen, 1 bestanden)') -and $problems[0].Contains('gebeurtenis 3077') -and $problems[0].Contains('platform-signers.json')) "een 3077 voor de gastagent is een fout met de naam van het onderdeel`n$($problems -join "`n")"
        Assert-True ($problems[1].Contains('UserWriteable true') -and $problems[1].Contains('pad-regel')) 'een pad-regel die gehandhaafd niet geldt (de gastagent valt onder een pad-regel)'
        $clean = Join-Path $work 'compact-schoon.txt'
        [IO.File]::WriteAllText($clean, ('RISE-CI-COMPACT/1<M|5|0<E|3077|5|||RISE-AppControl-Allow|1|\Device\HarddiskVolume3\Program>Files\Contoso\app.exe'), [Text.UTF8Encoding]::new($false))
        Assert-Equal 0 @(Get-CiBlockProblem -Summary (Get-CiBlockSummary -EventsFile $clean -PathPatterns $defaultPatterns -EventLabel '3077')).Count 'een 3077 voor een programma buiten het platform is geen fout van het platform'
        Assert-Equal 0 @(Get-CiBlockProblem -Summary (Get-CiBlockSummary -EventsFile '' -PathPatterns $defaultPatterns -EventLabel '3077')).Count 'een bewijs zonder gebeurtenissen: niets geblokkeerd'
        Assert-True ((@(Get-CiBlockProblem -Summary $null) -join ' ').Contains('is niet gelezen')) 'zonder bewijs: niet vastgesteld, dus een fout'
        $unreadable = Get-CiBlockSummary -EventsFile $compactBroken -EventLabel '3077'
        Assert-True ((@(Get-CiBlockProblem -Summary $unreadable) -join ' ').Contains('niet te lezen')) 'een bewijs dat niet te lezen is: een fout'
        $text = @(Get-CiBlockSectionLine -Summary $summary) -join "`n"
        Assert-True ($text.Contains('GEHANDHAAFDE BOUW') -and $text.Contains('een VOORWAARDE van het oordeel') -and $text -match '\| geen 3077 voor WindowsAzure\\GuestAgent_\* \(de gastagent, pad-regel\) \| 2 gebeurtenissen, 1 bestanden \| AFWIJKING \|' -and $text.Contains('| bij de 3077 voor bestanden die een pad-regel') -and -not $text.Contains('De verwachting van de eigenaar van de payload voor de toegestane lijst v2 (#131, image/policy/appcontrol/README.md, De auditronde')) "de sectie van een gehandhaafde bouw`n$text"
        Assert-True ((@(Get-CiBlockSectionLine -Summary (Get-CiBlockSummary -EventsFile '' -EventLabel '3077')) -join ' ').Contains('de gehandhaafde lijst blokkeerde tot nu toe niets')) 'zonder gebeurtenissen: de zin voor een gehandhaafde bouw'
    }

    Invoke-ImageTest -Name 'De tweede lezing in Constrained Language Mode: Invoke-CiAfterRead geeft Clm en Enforced door en leest het compacte bewijs; de sectie zegt dat er niets als dubbel vervalt en noemt 3077 bij Edge' -Action {
        $session = [pscustomobject]@{ ResourceGroup = 'rg'; VmName = 'vm'; WorkDirectory = $work; Clock = { [datetime]::UtcNow }; Sleep = { param($Seconds) } }
        $script:MockReceive.Calls.Clear()
        $script:MockReceive.Xml = $compactText
        $out = Join-Path $work 'out-clm.xml'
        $state = Invoke-CiAfterRead -Session $session -Evidence ([pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $true; MaxRecordId = [long] 40 }; Truncated = $false }) -OutputFile $out -Clm -Enforced
        $script:MockReceive.Xml = $null
        Assert-True ($script:MockReceive.Calls.Count -eq 1 -and $script:MockReceive.Calls[0].Clm -eq $true) 'de lezing vraagt het script voor Constrained Language Mode'
        Assert-True ($state.Ok -and $state.Format -eq 'compact' -and $state.Enforced -eq $true -and $state.Summary.Total -eq 1 -and $state.Summary.EdgeEvents -eq 1 -and $state.Summary.MsedgeEvents -eq 1) "alleen Edge is nieuw (record 41) en valt onder Program Files ($($state.Summary.Total))"
        $text = @(Get-CiAfterSectionLine -State $state -EdgeOutcome 'allowed') -join "`n"
        Assert-True ($text.Contains('het compacte formaat van Read-CodeIntegrityBlocks.ps1') -and $text.Contains('er vervalt niets als dubbel') -and -not $text.Contains('laat de export weg (dubbele groepen)') -and $text.Contains('een 3077 zegt dat de gehandhaafde lijst het bestand blokkeerde')) "de sectie van de tweede lezing in Constrained Language Mode`n$text"
        $script:MockReceive.Calls.Clear()
        [void] (Invoke-CiAfterRead -Session $session -Evidence ([pscustomobject]@{ Blocks = [pscustomobject]@{ Ok = $true; MaxRecordId = [long] 40 }; Truncated = $false }) -OutputFile $out)
        Assert-True ($script:MockReceive.Calls.Count -eq 1 -and $script:MockReceive.Calls[0].Clm -eq $false) 'zonder Clm het gewone script'
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
