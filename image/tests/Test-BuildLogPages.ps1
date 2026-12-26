Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De logboeken van de test-VM op volle breedte, kant van de pipeline (LogPages.Lib.ps1): de scripttekst van een pagina, de uitvoer van een pagina (regels, meldingen en de resultaatregel), de pagina's na elkaar lezen van het eind
# naar het begin met een nepfunctie voor Run Command die het ECHTE script (runcommand\Read-LogPage.ps1) op echte bestanden in een tijdelijke map draait, wat er gebeurt bij een grens aan het aantal pagina's, te weinig tijd, een
# bewaker die opgaf, een uitvoer zonder resultaatregel en een logboek dat er niet is, en de regels in een codeblok met de seconden ten opzichte van de opstart en de eerste start. Het script zelf staat in
# Test-BuildLogPageScript.vm.ps1 (Windows PowerShell 5.1, ook in Constrained Language Mode). De gegevens zijn gemaakt: de tijden zijn verzonnen en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd.

$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$work = New-TestWorkspace
$script:LogRoot = Join-Path $work 'logs'
New-Item -ItemType Directory -Force -Path $script:LogRoot | Out-Null
$script:Scratch = Join-Path $work 'scratch'
New-Item -ItemType Directory -Force -Path $script:Scratch | Out-Null

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

# Een nepvervanger voor Invoke-AzVmRunCommand: een aanroep waarvoor $script:Replies een antwoord heeft (op het nummer van de aanroep) krijgt dat; elke andere draait het ECHTE script uit het voorvoegsel en de scripttekst op de
# bestanden in $script:LogRoot, zoals de VM het zou doen.
function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $number = $script:FakeCalls.Count
    if ($script:Replies.ContainsKey($number)) {
        $reply = $script:Replies[$number]
        if ($reply -is [scriptblock]) { return (& $reply) }
        return $reply
    }
    $RiseLogRoot = $script:LogRoot
    $file = Join-Path $script:Scratch ('page-{0:D3}.ps1' -f $number)
    [IO.File]::WriteAllText($file, $ScriptText, [Text.UTF8Encoding]::new($false))
    $output = @(& $file)
    return (New-Reply -StdOut ($output -join "`n"))
}

function Reset-Fake {
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    $script:Replies = @{}
    $script:Slept = [System.Collections.Generic.List[int]]::new()
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = $script:Scratch; Sleep = { param($s) $script:Slept.Add([int] $s) }; Clock = { [datetime]::UtcNow } }
}

function Set-LogFile {
    param([string] $Name, [string[]] $Lines)
    [IO.File]::WriteAllLines((Join-Path $script:LogRoot $Name), $Lines, [Text.UTF8Encoding]::new($false))
}

# Een logboek met vaste breedte: regel i is '<tijd> [INFO] regel i xxxx'.
function New-LogLines {
    param([int] $Count, [int] $Width = 90)
    return @(0..($Count - 1) | ForEach-Object { '2026-12-26T01:{0:D2}:{1:D2}Z [INFO] regel {2} {3}' -f [int] ([math]::Floor($_ / 60) % 60), ($_ % 60), $_, ('x' * $Width) })
}

function New-PageText {
    param([string[]] $Rows = @(), [string] $Json = '', [bool] $Begin = $true)
    $parts = @()
    if ($Begin) { $parts += 'LOGPAGE begin first-boot.log' }
    return ((@($parts) + @($Rows) + ('RISE-LOGPAGE ' + $Json)) -join "`n")
}

try {
    Invoke-ImageTest -Name 'De scripttekst van een pagina: het voorvoegsel met de vraag, daarna het script zonder commentaarregels (op de eerste na), met dezelfde tokens, alleen ASCII, geen regel met @ of - en ruim onder de ongeveer 40 KB; een naam die geen bestandsnaam is wordt geweigerd' -Action {
        $text = Get-LogPageScriptText -File 'first-boot.log' -Filter 'applocker' -To 120 -Floor 30 -Tail 300
        Assert-True ($text -match "(?s)\A\`$RiseLogFile = 'first-boot\.log'\n\`$RiseLogIndex = 0\n\`$RiseLogFilter = 'applocker'\n\`$RiseLogTo = 120\n\`$RiseLogFloor = 30\n\`$RiseLogTail = 300\n# Read-LogPage\.ps1 - ") 'het voorvoegsel met de vraag en daarna het script'
        $default = Get-LogPageScriptText -Index 2
        Assert-True ($default -match "(?s)\A\`$RiseLogFile = ''\n\`$RiseLogIndex = 2\n\`$RiseLogFilter = 'all'\n\`$RiseLogTo = -1\n\`$RiseLogFloor = -1\n\`$RiseLogTail = 200\n") 'zonder naam: het nummer van het logboek, het hele logboek en de laatste 200 regels'
        Assert-True ($text.Length -lt 36000) "de scripttekst blijft ruim onder de ongeveer 40 KB ($($text.Length) tekens)"
        Assert-True (@($text.ToCharArray() | Where-Object { [int] $_ -gt 127 }).Count -eq 0) 'alleen ASCII'
        Assert-True (@($text -split "`n" | Where-Object { $_ -match '^[@-]' }).Count -eq 0) 'geen regel die met @ of - begint (az --scripts @bestand)'
        $raw = Get-RunCommandScriptText -Name 'Read-LogPage.ps1'
        Assert-True ($text.Length -lt $raw.Length + 200 -and $text.Length -gt 3000) 'de commentaarregels zijn weg'
        $stripped = ($text -split "`n" | Select-Object -Skip 6) -join "`n"
        Assert-Equal (@($raw -split "`n").Count) (@($stripped -split "`n").Count) 'dezelfde regels (een commentaarregel wordt een lege regel)'
        $tokenize = {
            param([string] $Source)
            $errors = $null
            $tokens = [System.Management.Automation.PSParser]::Tokenize($Source, [ref] $errors)
            Assert-Equal 0 @($errors).Count 'de tekst is geldig PowerShell'
            return @($tokens | Where-Object { $_.Type -ne 'Comment' -and $_.Type -ne 'NewLine' } | ForEach-Object { "$($_.Type)|$($_.Content)" })
        }
        Assert-Equal ((& $tokenize $raw) -join "`n") ((& $tokenize $stripped) -join "`n") 'dezelfde tokens als het bestand'
        foreach ($bad in 'a b', '..\geheim.log', 'x;y', "x'y", '-rf', ('a' * 61)) {
            Assert-Throws -Action { Get-LogPageScriptText -File $bad } -Pattern 'bestandsnaam' -Message "een naam die geen bestandsnaam is: $bad"
        }
        Assert-Throws -Action { Get-LogPageScriptText -File 'first-boot.log' -Filter 'bogus' } -Pattern 'bogus|ValidateSet|Filter' -Message 'een onbekend filter'
    }

    Invoke-ImageTest -Name 'De uitvoer van een pagina: de regels (nummer, tijd, tekst, gemaskeerd en ingekort tot 1200 tekens), de meldingen en de resultaatregel; een ongeldige of ontbrekende resultaatregel telt niet, een geweigerde vraag wel als weigering' -Action {
        $dirty = 'L 6 - regel zonder tijd met ' + $usersRoot + 'jan.jansen\x ' + $mail
        $text = @(
            'LOGPAGE begin first-boot.log'
            'LOGPAGE geen regel (het logboek is leeg of geen regel past bij het filter)'
            'L 5 2026-12-26T00:15:47Z eerste regel'
            $dirty
            'L 7 2026-12-26T00:16:00Z ' + ('z' * 1500)
            'L 8 2026-12-26T00:16:01Z'
            'RISE-LOGPAGE {"ok":true,"file":"first-boot.log","filter":"all","read":true,"total":9,"selected":8,"floor":5,"from":5,"to":8,"count":4,"more":false,"cut":0}') -join "`n"
        $parsed = ConvertFrom-LogPageOutput -Text $text
        Assert-True ($parsed.Valid -and -not $parsed.Refused -and -not $parsed.Truncated -and @($parsed.Rows).Count -eq 4 -and @($parsed.Notes).Count -eq 1) 'een geldige pagina'
        Assert-True ($parsed.Rows[3].Index -eq 8 -and $parsed.Rows[3].Text -eq '') 'een regel met alleen een tijd heeft een lege tekst'
        Assert-True ($parsed.Rows[0].Index -eq 5 -and $parsed.Rows[0].Time -is [datetime] -and $parsed.Rows[0].Time.ToString('HH:mm:ss') -eq '00:15:47' -and $parsed.Rows[0].Text -eq 'eerste regel') 'nummer, tijd en tekst'
        Assert-True ($null -eq $parsed.Rows[1].Time -and $parsed.Rows[1].Text -eq ('regel zonder tijd met ' + $usersRoot + '<user>\x <upn>')) "een regel zonder tijd, gemaskeerd: de map van een gebruiker en een e-mailadres ($($parsed.Rows[1].Text))"
        Assert-True ($parsed.Rows[2].Text.Length -eq 1200 -and $parsed.Rows[2].Text.EndsWith('...')) 'een regel van de pipeline is hoogstens 1200 tekens'
        Assert-True ($parsed.Data.total -eq 9 -and $parsed.Data.to -eq 8) 'de velden van de resultaatregel'

        $cut = ConvertFrom-LogPageOutput -Text ("L 1 - x`nRISE-LOGPAGE " + '{"ok":true,"file":"a.log","filter":"all","read":true,"total":1,"selected":1,"floor":0,"from":0,"to":1,"count":1,"more":false,"cut":0}')
        Assert-True ($cut.Valid -and $cut.Truncated) 'zonder de markering is het begin afgekapt, maar de resultaatregel is heel'
        $refused = ConvertFrom-LogPageOutput -Text "LOGPAGE begin -`nRISE-LOGPAGE {""ok"":false,""reason"":""filter""}"
        Assert-True ($refused.Refused -and -not $refused.Valid -and $refused.Reason -eq 'filter') 'een geweigerde vraag'
        foreach ($case in @(
                @{ Name = 'kapotte JSON'; Json = '{kapot' }
                @{ Name = 'floor ontbreekt'; Json = '{"ok":true,"file":"a.log","filter":"all","read":true,"total":1,"selected":1,"from":0,"to":1,"count":1,"more":false,"cut":0}' }
                @{ Name = 'read als tekst'; Json = '{"ok":true,"file":"a.log","filter":"all","read":"ja","total":1,"selected":1,"floor":0,"from":0,"to":1,"count":1,"more":false,"cut":0}' }
                @{ Name = 'negatief aantal'; Json = '{"ok":true,"file":"a.log","filter":"all","read":true,"total":-1,"selected":1,"floor":0,"from":0,"to":1,"count":1,"more":false,"cut":0}' }
                @{ Name = 'een naam met een pad'; Json = '{"ok":true,"file":"..\\a.log","filter":"all","read":true,"total":1,"selected":1,"floor":0,"from":0,"to":1,"count":1,"more":false,"cut":0}' }
                @{ Name = 'ok als tekst'; Json = '{"ok":"true","file":"a.log"}' })) {
            $bad = ConvertFrom-LogPageOutput -Text (New-PageText -Json $case.Json)
            Assert-True (-not $bad.Valid -and -not $bad.Refused) "ongeldig: $($case.Name)"
        }
        Assert-True (-not (ConvertFrom-LogPageOutput -Text '').Valid -and -not (ConvertFrom-LogPageOutput -Text $null).Valid) 'een lege uitvoer'
    }

    Invoke-ImageTest -Name 'Pagina''s lezen van het eind naar het begin met het echte script: alle regels van het venster op volgorde, elke regel een keer, een Run Command per pagina met een omschrijving en een eigen tijdslimiet' -Action {
        Reset-Fake
        Set-LogFile -Name 'first-boot.log' -Lines (New-LogLines -Count 150)
        $read = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Tail 150 -MaxPages 10
        Assert-True ($read.Ok -and $read.Read -and $read.Complete -and -not $read.Skipped -and $read.Detail -eq '') "alles gelezen ($($read.Detail))"
        Assert-Equal 'first-boot.log' $read.Name 'de naam'
        Assert-True ($read.Total -eq 150 -and $read.Selected -eq 150 -and $read.Floor -eq 0 -and $read.Lowest -eq 0) 'de aantallen'
        Assert-Equal ((0..149) -join ',') (@($read.Rows | ForEach-Object { [string] $_.Index }) -join ',') 'elke regel een keer, op volgorde van het logboek'
        Assert-True ($read.Rows[149].Text.StartsWith('regel 149 ') -and $read.Rows[0].Time -is [datetime]) 'de tekst zonder tijd en niveau, de tijd als datum'
        Assert-True ($read.Pages -ge 4 -and $read.Pages -le 10 -and $script:FakeCalls.Count -eq $read.Pages) "een Run Command per pagina ($($read.Pages))"
        Assert-Equal 'logboek lezen (first-boot.log, pagina 1)' $script:FakeCalls[0].Description 'met een omschrijving'
        Assert-Equal 300 $script:FakeCalls[0].Timeout 'en een eigen tijdslimiet van 5 minuten'
        Assert-True ($script:FakeCalls[0].Text -match "(?m)^\`$RiseLogTo = -1\r?$" -and $script:FakeCalls[1].Text -match "(?m)^\`$RiseLogTo = \d+\r?$" -and $script:FakeCalls[1].Text -match "(?m)^\`$RiseLogFloor = 0\r?$") 'de eerste pagina vraagt het eind, de volgende het stuk daarvoor met de bodem van het venster'
        Assert-True ($script:Slept.Count -eq 0) 'zonder fout geen pauze'
    }

    Invoke-ImageTest -Name 'Een grens aan het aantal pagina''s: de nieuwste regels zijn gelezen, de oudste ontbreken en staan als NIET alles gelezen met welke regels en waarom' -Action {
        Reset-Fake
        Set-LogFile -Name 'first-boot.log' -Lines (New-LogLines -Count 150)
        $read = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Tail 150 -MaxPages 2
        Assert-True ($read.Ok -and $read.Read -and -not $read.Complete -and $read.Pages -eq 2) 'twee pagina''s en niet klaar'
        Assert-True (@($read.Rows)[-1].Index -eq 149 -and $read.Lowest -gt 0 -and @($read.Rows)[0].Index -eq $read.Lowest) 'de nieuwste regels staan er'
        Assert-Equal (($read.Lowest)..149 -join ',') (@($read.Rows | ForEach-Object { [string] $_.Index }) -join ',') 'aaneengesloten tot het eind'
        Assert-True ($read.Detail -match "de oudste $($read.Lowest) regels van het venster \(regel 0 tot en met $($read.Lowest - 1) van 150\) zijn niet gelezen; reden: de grens van 2 pagina's") "de reden en de ontbrekende regels ($($read.Detail))"
    }

    Invoke-ImageTest -Name 'Het filter applocker en het nummer van een logboek: de nummers tellen na het filter, een logboek dat er niet is staat als niet gelezen met de reden en een leeg logboek is helemaal gelezen' -Action {
        Reset-Fake
        $mixed = @(0..99 | ForEach-Object { if ($_ % 10 -eq 3) { '2026-12-26T01:00:{0:D2}Z [INFO] applocker: stap {0} {1}' -f ($_ % 60), ('a' * 80) } else { '2026-12-26T01:00:{0:D2}Z [INFO] iets anders {0}' -f ($_ % 60) } })
        Set-LogFile -Name 'first-boot.log' -Lines $mixed
        $read = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Filter 'applocker' -Tail 300
        Assert-True ($read.Ok -and $read.Read -and $read.Complete -and $read.Total -eq 100 -and $read.Selected -eq 10 -and @($read.Rows).Count -eq 10 -and $read.Pages -eq 1) "tien regels over AppLocker ($($read.Detail))"
        Assert-Equal ((0..9) -join ',') (@($read.Rows | ForEach-Object { [string] $_.Index }) -join ',') 'de nummers tellen na het filter'
        Assert-True (@($read.Rows | Where-Object { $_.Text -notmatch '^applocker: stap [0-9]+ a+$' }).Count -eq 0) 'alleen de regels over AppLocker'

        Reset-Fake
        $missing = Read-VmLogPages -Session (New-Session) -File 'bestaat-niet.log'
        Assert-True ($missing.Ok -and -not $missing.Read -and -not $missing.Complete -and @($missing.Notes).Count -eq 1 -and $missing.Notes[0] -match 'niet gelezen \(') 'een logboek dat er niet is: het antwoord is geldig en zegt dat'
        Reset-Fake
        Set-LogFile -Name 'leeg.log' -Lines @()
        $empty = Read-VmLogPages -Session (New-Session) -File 'leeg.log'
        Assert-True ($empty.Ok -and $empty.Read -and $empty.Complete -and @($empty.Rows).Count -eq 0 -and $empty.Selected -eq 0) 'een leeg logboek is helemaal gelezen'

        Reset-Fake
        Set-LogFile -Name 'boot-canary.log' -Lines @('2026-12-26T00:01:00Z [INFO] kanarie')
        (Get-Item -LiteralPath (Join-Path $script:LogRoot 'boot-canary.log')).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(1)
        $byIndex = Read-VmLogPages -Session (New-Session) -Index 1 -Label 'het nieuwste logboek'
        Assert-True ($byIndex.Ok -and $byIndex.Name -eq 'boot-canary.log' -and $byIndex.Rows[0].Text -eq 'kanarie' -and $byIndex.Label -eq 'het nieuwste logboek') 'het nieuwste logboek op LastWriteTime'
    }

    Invoke-ImageTest -Name 'Wat misgaat is een reden en geen fout: een mislukte aanroep wordt herhaald, een uitvoer zonder resultaatregel noemt alleen de omvang, een geweigerde vraag, een pagina zonder voortgang en een uitzondering' -Action {
        Reset-Fake
        Set-LogFile -Name 'first-boot.log' -Lines (New-LogLines -Count 20)
        $script:Replies[1] = New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet'
        $retry = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True ($retry.Ok -and $retry.Complete -and $script:FakeCalls.Count -eq 2 -and (($script:Slept | ForEach-Object { [string] $_ }) -join ',') -eq '10') 'een mislukte aanroep wordt na 10 seconden herhaald'

        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet'
        $script:Replies[2] = New-Reply -StdOut '' -Success $false -Detail 'de VM antwoordt niet'
        $failing = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True (-not $failing.Ok -and $failing.Detail -eq 'de Run Command mislukte: de VM antwoordt niet' -and $script:FakeCalls.Count -eq 2) 'twee pogingen en de reden'

        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-26T00:50:00Z'
        $skipped = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True ($skipped.Skipped -and -not $skipped.Ok -and $script:FakeCalls.Count -eq 1 -and $skipped.Detail -match 'agent onbereikbaar') 'een VM die de pipeline opgaf, wordt niet nog eens geprobeerd'

        Reset-Fake
        $invalidText = "LOGPAGE begin first-boot.log`nL 0 - geheim"
        $script:Replies[1] = New-Reply -StdOut $invalidText
        $script:Replies[2] = New-Reply -StdOut $invalidText
        $invalid = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True (-not $invalid.Ok -and $script:FakeCalls.Count -eq 2) 'twee pogingen'
        Assert-True ($invalid.Detail -eq "geen geldige resultaatregel RISE-LOGPAGE (uitvoer: $($invalidText.Length) tekens in 2 regel(s); de tekst zelf wordt niet getoond)") "alleen de omvang van de uitvoer ($($invalid.Detail))"
        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut ('x' * 4090)
        $script:Replies[2] = New-Reply -StdOut ('x' * 4090)
        Assert-True ((Read-VmLogPages -Session (New-Session) -File 'first-boot.log').Detail -match 'Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt') 'een uitvoer van bijna 4096 tekens zonder resultaatregel: de reden noemt de grens'

        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut 'RISE-LOGPAGE {"ok":false,"reason":"filter"}'
        $refused = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True (-not $refused.Ok -and $refused.Detail -eq 'het script weigerde de vraag (reden: filter)' -and $script:FakeCalls.Count -eq 1) 'een geweigerde vraag wordt niet herhaald'

        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut (New-PageText -Rows @('L 3 2026-12-26T00:01:03Z drie', 'L 4 2026-12-26T00:01:04Z vier') -Json '{"ok":true,"file":"first-boot.log","filter":"all","read":true,"total":10,"selected":10,"floor":0,"from":3,"to":5,"count":2,"more":true,"cut":0}')
        $script:Replies[2] = New-Reply -StdOut (New-PageText -Rows @() -Json '{"ok":true,"file":"first-boot.log","filter":"all","read":true,"total":10,"selected":10,"floor":0,"from":3,"to":3,"count":0,"more":true,"cut":0}')
        $stuck = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True ($stuck.Ok -and -not $stuck.Complete -and @($stuck.Rows).Count -eq 2 -and $stuck.Detail -match 'een pagina bracht geen oudere regels' -and $script:FakeCalls.Count -eq 2) "een pagina zonder voortgang stopt de lus ($($stuck.Detail))"

        Reset-Fake
        $script:Replies[1] = { throw 'onverwacht' }
        $thrown = Read-VmLogPages -Session (New-Session) -File 'first-boot.log'
        Assert-True (-not $thrown.Ok -and $thrown.Detail -match 'het lezen brak af: onverwacht') 'een uitzondering is een reden en geen fout'
    }

    Invoke-ImageTest -Name 'Te weinig tijd of een bewaker die opgeeft tussen twee pagina''s: de gelezen pagina''s blijven, de rest staat als niet gelezen met de reden' -Action {
        Reset-Fake
        Set-LogFile -Name 'first-boot.log' -Lines (New-LogLines -Count 150)
        Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes(5))
        try {
            $short = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Tail 150
        }
        finally {
            Set-RunDeadline -Utc $null
        }
        Assert-True ($short.Ok -and -not $short.Complete -and $short.Pages -eq 1 -and $script:FakeCalls.Count -eq 1) 'de eerste pagina begint altijd; een volgende alleen met genoeg tijd'
        Assert-True ($short.Detail -match 'reden: er zijn nog maar 4 minuten over in deze stap' -and @($short.Rows)[-1].Index -eq 149) "de reden en de nieuwste regels ($($short.Detail))"

        Reset-Fake
        $script:Replies[2] = New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-26T00:50:00Z'
        $gaveUp = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Tail 150
        Assert-True ($gaveUp.Ok -and $gaveUp.Skipped -and -not $gaveUp.Complete -and $gaveUp.Pages -eq 1 -and $gaveUp.Detail -match 'reden: de Run Command mislukte: agent onbereikbaar') "een bewaker die opgeeft na de eerste pagina ($($gaveUp.Detail))"
    }

    Invoke-ImageTest -Name 'De regels in een codeblok: nummer, tijd en de seconden ten opzichte van de opstart en de eerste start, de tekst zoals het logboek hem heeft (ook met een | erin), een kop met wat er gelezen is en wat niet' -Action {
        Reset-Fake
        $lines = @(
            '2026-12-26T00:15:47Z [INFO] eerste regel'
            '2026-12-26T00:16:20Z [WARN] regel met een pijp | erin en een lange tekst ' + ('x' * 400)
            'regel zonder tijd')
        Set-LogFile -Name 'first-boot.log' -Lines $lines
        $read = Read-VmLogPages -Session (New-Session) -File 'first-boot.log' -Label 'first-boot.log, de laatste regels'
        $boot = ConvertTo-LayersUtc -Text '2026-12-26T00:15:00Z'
        $started = ConvertTo-LayersUtc -Text '2026-12-26T00:16:00Z'
        $reference = @(@{ Name = 'opstart'; Time = $boot }, @{ Name = 'eerste-start-taak'; Time = $started }, @{ Name = 'onbekend'; Time = $null })
        $rows = @(Get-LogPageRowText -Result $read -Reference $reference)
        Assert-Equal '0 2026-12-26 00:15:47Z [opstart +47 s; eerste-start-taak -13 s] eerste regel' $rows[0] 'nummer, tijd, de seconden ten opzichte van elke referentie (+ is erna) en de tekst'
        Assert-True ($rows[1].StartsWith('1 2026-12-26 00:16:20Z [opstart +80 s; eerste-start-taak +20 s] [WARN] regel met een pijp | erin') -and $rows[1].Length -gt 400) 'een lange regel blijft heel en een | blijft staan (het is een codeblok, geen tabel)'
        Assert-Equal '2 - regel zonder tijd' $rows[2] 'een regel zonder tijd heeft een streepje en geen seconden'
        Assert-Equal '0 2026-12-26 00:15:47Z eerste regel' (@(Get-LogPageRowText -Result $read -Reference @())[0]) 'zonder referentie alleen de tijd'

        $section = @(Get-LogPageSectionLine -Result $read -Title 'Logboek van de eerste start' -Reference $reference)
        Assert-Equal '##### Logboek van de eerste start' $section[0] 'de kop'
        $text = $section -join "`n"
        Assert-True ($text -match '- first-boot\.log, de laatste regels: 3 regels in het logboek; hieronder 3 regels op volle breedte \(regel 0 tot en met 2 van 3\), gelezen in 1 aanroep\(en\)') "wat er gelezen is ($text)"
        Assert-True ($text -notmatch 'NIET alles gelezen' -and $text.Contains('```text') -and $text.Contains($rows[0])) 'een volledig gelezen logboek staat in een codeblok'
        Assert-True ($section[-1] -eq '' -and $section[-2] -eq '```') 'het codeblok is dicht'

        $unreadNull = @(Get-LogPageSectionLine -Result $null -Title 'Titel') -join "`n"
        Assert-True ($unreadNull -match 'NIET gelezen: de pipeline las dit logboek niet') 'zonder lezing'
        $failedRead = New-LogPageResult -File 'first-boot.log' -Label 'first-boot.log' -Detail 'de Run Command mislukte: de VM antwoordt niet'
        Assert-True ((@(Get-LogPageSectionLine -Result $failedRead -Title 'Titel') -join "`n") -match 'NIET gelezen \(first-boot\.log\): de Run Command mislukte: de VM antwoordt niet\.') 'een lezing die mislukte'
        $notThere = Read-VmLogPages -Session (New-Session) -File 'bestaat-niet.log'
        Assert-True ((@(Get-LogPageSectionLine -Result $notThere -Title 'Titel') -join "`n") -match 'NIET gelezen \(bestaat-niet\.log\): het bestand bestaat niet\. Een image zonder dit logboek') 'een logboek dat er niet is'

        Set-LogFile -Name 'groot.log' -Lines (New-LogLines -Count 150)
        $partial = Read-VmLogPages -Session (New-Session) -File 'groot.log' -Tail 150 -MaxPages 1
        $partialText = @(Get-LogPageSectionLine -Result $partial -Title 'Titel') -join "`n"
        Assert-True ($partialText -match '- NIET alles gelezen: de oudste \d+ regels van het venster' -and $partialText -match 'regel 149 ') 'een logboek dat niet helemaal gelezen is, noemt dat en toont de nieuwste regels'
        $wide = @('2026-12-26T00:01:00Z [INFO] ' + ('y' * 3000))
        Set-LogFile -Name 'breed.log' -Lines $wide
        $cutText = @(Get-LogPageSectionLine -Result (Read-VmLogPages -Session (New-Session) -File 'breed.log') -Title 'Titel') -join "`n"
        Assert-True ($cutText -match '- 1 regel\(s\) waren langer dan 1200 tekens en eindigen op ''\.\.\.''\.') 'een regel van meer dan 1200 tekens wordt gemeld'
    }

    Invoke-ImageTest -Name 'De sectie Opstart en AppLocker leest de twee logboeken op volle breedte: het deel canary-log en het deel first-boot-log gaan via Read-VmLogPages, een deel dat niet bestaat is een reden en de bewaker die opgaf telt als overgeslagen' -Action {
        Reset-Fake
        Set-LogFile -Name 'boot-canary.log' -Lines (New-LogLines -Count 80 -Width 60)
        $mixed = @(0..199 | ForEach-Object { if ($_ % 20 -eq 5) { '2026-12-26T01:00:{0:D2}Z [INFO] applocker: stap {0} Srp\Gp en Registry.pol' -f ($_ % 60) } else { '2026-12-26T01:00:{0:D2}Z [INFO] iets anders {0}' -f ($_ % 60) } })
        Set-LogFile -Name 'first-boot.log' -Lines $mixed
        $canary = Read-StartEvidencePart -Session (New-Session) -Part 'canary-log'
        Assert-True ($canary.Ok -and -not $canary.Skipped -and $canary.Part -eq 'canary-log' -and $canary.Log.Name -eq 'boot-canary.log' -and $canary.Log.Complete -and @($canary.Log.Rows).Count -eq 60) "canary-log: de laatste 60 regels ($($canary.Detail))"
        Assert-True ($canary.Log.Rows[59].Text.StartsWith('regel 79 ') -and $canary.Log.Rows[0].Index -eq 20) 'canary-log: de nieuwste regels'
        $first = Read-StartEvidencePart -Session (New-Session) -Part 'first-boot-log'
        Assert-True ($first.Ok -and $first.Log.Name -eq 'first-boot.log' -and $first.Log.Filter -eq 'applocker' -and $first.Log.Selected -eq 10 -and @($first.Log.Rows).Count -eq 10) "first-boot-log: de regels over AppLocker ($($first.Detail))"
        Assert-True (@($script:FakeCalls | Where-Object { $_.Text -match '(?m)^# Read-LogPage\.ps1 - ' }).Count -eq $script:FakeCalls.Count -and @($script:FakeCalls | Where-Object { $_.Text -match 'RiseStartPart' }).Count -eq 0) 'alleen het script van de pagina, niet dat van de kanarie'

        $sectionCanary = @(Get-StartEvidenceLogSection -Part $canary -Reference (ConvertFrom-StartEvidenceScm -Part $null) -Kind 'canary') -join "`n"
        Assert-True ($sectionCanary -match '##### Logboek van de kanarie bij het opstarten \(logs\\boot-canary\.log, de laatste regels, op volle breedte\)' -and $sectionCanary.Contains('```text') -and $sectionCanary -notmatch '\| Tijd') 'de sectie van de kanarie: een codeblok en geen tabel'
        $sectionFirst = @(Get-StartEvidenceLogSection -Part $first -Reference $null -Kind 'first-boot') -join "`n"
        Assert-True ($sectionFirst -match '##### Eerste start: het AppLocker-bewijs \(stap 4b\) in logs\\first-boot\.log, op volle breedte' -and $sectionFirst -match 'Srp\\Gp en Registry\.pol' -and $sectionFirst -notmatch '\| Tijd') 'de sectie van de eerste start: de volle regels in een codeblok'
        $unread = @(Get-StartEvidenceLogSection -Part $null -Reference $null -Kind 'canary') -join "`n"
        Assert-True ($unread -match 'NIET gelezen: het deel is niet gelezen') 'zonder deel'
        Assert-Equal 'Read-EnforcementEvidence.ps1' (Get-StartEvidenceScriptName -Part 'enforcement') 'het deel enforcement heeft nog zijn eigen script'

        Reset-Fake
        $script:Replies[1] = New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'agent onbereikbaar sinds 2026-12-26T00:50:00Z'
        $gaveUp = Read-StartEvidencePart -Session (New-Session) -Part 'canary-log'
        Assert-True ($gaveUp.Skipped -and -not $gaveUp.Ok -and $gaveUp.Detail -match 'agent onbereikbaar' -and $script:FakeCalls.Count -eq 1) 'een bewaker die opgaf: overgeslagen'
        $gaveUpText = @(Get-StartEvidenceLogSection -Part $gaveUp -Reference $null -Kind 'canary') -join "`n"
        Assert-True ($gaveUpText -match 'NIET gelezen: de Run Command mislukte: agent onbereikbaar') 'de sectie zegt waarom'
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
