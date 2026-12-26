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
    param([int] $Id, [string] $Activity, [hashtable] $Data, [string] $Time = '2026-12-26T08:00:00.0000000Z')
    $items = New-Object System.Collections.Generic.List[string]
    foreach ($name in $Data.Keys) { $items.Add('    <Data Name="' + $name + '">' + [Security.SecurityElement]::Escape([string] $Data[$name]) + '</Data>') }
    return @(
        '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event">'
        '  <System>'
        '    <Provider Name="Microsoft-Windows-CodeIntegrity" Guid="{4ee76bd8-3cf4-44a0-a0ac-3937643e37a3}" />'
        "    <EventID>$Id</EventID>"
        "    <TimeCreated SystemTime=`"$Time`" />"
        "    <Correlation ActivityID=`"{$Activity}`" />"
        '    <Channel>Microsoft-Windows-CodeIntegrity/Operational</Channel>'
        '  </System>'
        '  <EventData>'
        ($items -join "`n")
        '  </EventData>'
        '</Event>') -join "`n"
}

function New-BlockEvent {
    param([int] $Id = 3076, [string] $Activity, [string] $Path, [string] $Writeable = 'false', [string] $Policy = 'RISE-AppControl-Allow-Audit')
    return (New-EventXml -Id $Id -Activity $Activity -Data ([ordered]@{ 'File Name' = $Path; 'Process Name' = ($volume + 'Windows\System32\svchost.exe'); PolicyName = $Policy; UserWriteable = $Writeable }))
}

function New-SignatureEvent {
    param([string] $Activity, [string] $Publisher = 'Microsoft Corporation', [string] $Type = '1')
    return (New-EventXml -Id 3089 -Activity $Activity -Data ([ordered]@{ SignatureType = $Type; PublisherName = $Publisher; IssuerName = 'Microsoft Code Signing PCA 2024' }))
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
        Assert-True ($text.Contains('| ID | Map (eerste twee delen) | Bestand | Ondertekenaar | UserWriteable | Aantal |') -and $text.Contains('| 3076 | WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341 | WaAppAgent.exe | Microsoft Corporation | false | 2 |') -and $text.Contains('| 3077 | Users | x.exe | onbekend (geen 3089) | true | 1 |')) "de tabel`n$text"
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
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
