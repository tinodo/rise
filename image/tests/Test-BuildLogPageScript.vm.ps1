Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Read-LogPage.ps1: een stuk (een pagina) van een logboek van RISE in C:\RISE\logs op VOLLE breedte (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseLogProviders), de vraag uit het
# voorvoegsel van de pipeline ($RiseLogFile, $RiseLogIndex, $RiseLogFilter, $RiseLogTo, $RiseLogFloor en $RiseLogTail) en, voor de echte bronnen en Constrained Language Mode, echte bestanden in een tijdelijke map ($RiseLogRoot).
# Er verandert niets aan deze machine: het script leest alleen. De gegevens zijn gemaakt: de GUID's en de SID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de
# repository zoiets bevat. De pipeline-kant (de pagina's na elkaar lezen en in een codeblok zetten) staat in Test-BuildLogPages.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$pageScript = Join-Path $runcommand 'Read-LogPage.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000812'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'
$studentSid = 'S-1-5-21-111-222-333-1007'
$tenant = 'contoso' + '.onmicrosoft.com'

# De nepbronnen als tekst. $Record is een hashtable van de test: de namen van de logboeken in de map, de regels per logboek en wat faalt.
$providerText = @'
$RiseLogProviders = @{
    LogList = {
        param($Path)
        $Record.Calls = $Record.Calls + 'LogList'
        if ($Record.Failing -contains 'LogList') { throw 'de map bestaat niet' }
        @($Record.Names)
    }
    LogLines = {
        param($Path)
        $leaf = ($Path -split '\\')[-1]
        $Record.Calls = $Record.Calls + ('LogLines ' + $leaf)
        if ($Record.Failing -contains ('LogLines:' + $leaf)) { throw 'het bestand bestaat niet' }
        @($Record.Logs[$leaf])
    }
}
'@

# Draait Read-LogPage.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel, de regels van het logboek ('L nummer ...'), het aantal tekens en het Record van de bronnen.
function Invoke-LogPage {
    param([string] $File = 'first-boot.log', [int] $Index = 0, [string] $Filter = 'all', [int] $To = -1, [int] $Floor = -1, [int] $Tail = 200, [hashtable] $Logs = @{}, [string[]] $Names = @(), [string[]] $Failing = @())
    $Record = @{ Calls = @(); Failing = $Failing; Names = $Names; Logs = $Logs }
    $RiseLogFile = $File
    $RiseLogIndex = $Index
    $RiseLogFilter = $Filter
    $RiseLogTo = $To
    $RiseLogFloor = $Floor
    $RiseLogTail = $Tail
    $RiseLogProviders = & ([scriptblock]::Create($providerText + "`n`$RiseLogProviders"))
    $output = @(& $pageScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-LOGPAGE (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $rows = @($output | Where-Object { ([string] $_) -match '^L [0-9]+ ' })
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Rows = $rows; Record = $Record; Chars = $chars }
}

# Het nummer van elke regel van een pagina ('L 12 ...').
function Get-RowNumber {
    param($Run)
    return @($Run.Rows | ForEach-Object { [int] (([string] $_) -split ' ')[1] })
}

# Een logboek met vaste breedte: regel i is '<tijd> [INFO] regel i xxxx'.
function New-LogLines {
    param([int] $Count, [int] $Width = 90)
    return @(0..($Count - 1) | ForEach-Object { '2026-12-26T01:{0:D2}:{1:D2}Z [INFO] regel {2} {3}' -f [int] ([math]::Floor($_ / 60) % 60), ($_ % 60), $_, ('x' * $Width) })
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, niets dat de VM verandert en een scripttekst die ruim onder de grens van Run Command blijft' -Action {
    $name = Split-Path -Leaf $pageScript
    $bytes = [IO.File]::ReadAllBytes($pageScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $pageScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($pageScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    $allowedTypes = @('regex', 'string', 'string[]', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'object[]', 'hashtable')
    $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
    foreach ($type in @($types | Select-Object -Unique)) {
        Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$name gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
    }
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
    foreach ($call in @($calls | Select-Object -Unique)) {
        Assert-True ($call -match '^(regex|string)::') "$name roept alleen statische methoden van [regex] en [string] aan: $call"
    }
    $source = (@(Get-Content -LiteralPath $pageScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(|ToXml\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject], [array] of ToXml()"
    Assert-True ((@(Get-Content -LiteralPath $pageScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -cnotmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|Remove-|Unregister-|Register-|Stop-|Restart-|Start-|Out-File|Add-Content|Set-Content|New-Item|Clear-|Invoke-Expression|Invoke-WebRequest|Invoke-RestMethod|CiTool|\.exe') "$name verandert niets op de VM en start niets: geen Set-, Remove-, Register-, Unregister-, Stop-, Restart-, Start-, New-Item of schrijfcmdlet en geen native opdracht (.exe)"
    Assert-True ($source -match 'Get-Content -LiteralPath') 'de regels van het logboek worden met Get-Content gelezen'
    Assert-True ($source.Length -lt 36000) "de scripttekst zonder commentaar blijft ruim onder de ongeveer 40 KB van een Run Command ($($source.Length) tekens)"
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: de eerste pagina geeft de nieuwste regels op volgorde van het logboek (nummer, tijd, tekst), zonder het niveau INFO en zonder fracties van seconden, een regel zonder tijd krijgt een streepje en lege regels tellen niet' -Action {
    $lines = @(
        '2026-12-26T00:15:47Z [INFO] eerste regel zonder niveau'
        '2026-12-26T00:16:10Z [WARN] een waarschuwing'
        '2026-12-26T00:16:20Z [ATT] poging 1'
        'een regel zonder tijd'
        ''
        '2026-12-26T00:22:09.1234567Z [INFO] met fracties')
    $run = Invoke-LogPage -Logs @{ 'first-boot.log' = $lines }
    Assert-Equal 'RISE-LOGPAGE {"ok":true,"file":"first-boot.log","filter":"all","read":true,"total":5,"selected":5,"floor":0,"from":0,"to":5,"count":5,"more":false,"cut":0}' $run.Last 'de resultaatregel'
    Assert-Equal 'LOGPAGE begin first-boot.log' ([string] $run.Output[0]) 'de eerste regel'
    $expected = @(
        'L 0 2026-12-26T00:15:47Z eerste regel zonder niveau'
        'L 1 2026-12-26T00:16:10Z [WARN] een waarschuwing'
        'L 2 2026-12-26T00:16:20Z [ATT] poging 1'
        'L 3 - een regel zonder tijd'
        'L 4 2026-12-26T00:22:09Z met fracties')
    Assert-Equal ($expected -join "`n") (($run.Rows | ForEach-Object { [string] $_ }) -join "`n") 'de regels'
    Assert-True ($run.Record.Calls -contains 'LogLines first-boot.log' -and $run.Record.Calls -notcontains 'LogList') 'met een naam is er geen lijst van logboeken nodig'
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: de pagina''s lopen van het eind naar het begin, sluiten op elkaar aan en samen geven ze elke regel van het venster precies een keer; elke pagina past in een Run Command' -Action {
    $many = New-LogLines -Count 150
    $to = -1
    $floor = -1
    $seen = @()
    $pages = 0
    $first = $null
    do {
        $page = Invoke-LogPage -Logs @{ 'first-boot.log' = $many } -To $to -Floor $floor -Tail 150
        if ($pages -eq 0) { $first = $page }
        $pages++
        Assert-True ($page.Json.ok -and $page.Json.count -gt 0 -and $page.Chars -lt 3900) "pagina ${pages}: een geldig antwoord dat past ($($page.Chars) tekens)"
        Assert-Equal ([int] $page.Json.count) @($page.Rows).Count "pagina ${pages}: het aantal regels klopt met de resultaatregel"
        $numbers = Get-RowNumber -Run $page
        Assert-Equal (($page.Json.from)..($page.Json.to - 1) -join ',') ($numbers -join ',') "pagina ${pages}: de regels van from tot to"
        $seen = $numbers + $seen
        $to = [int] $page.Json.from
        $floor = [int] $page.Json.floor
    } while ($page.Json.more -and $pages -lt 20)
    Assert-True ($pages -ge 4 -and $pages -le 10) "het logboek past in een paar pagina's ($pages)"
    Assert-Equal ((0..149) -join ',') ($seen -join ',') 'de pagina''s samen: elke regel een keer, op volgorde'
    Assert-True ($first.Text.Contains('regel 149 ') -and -not $first.Text.Contains(' regel 0 ')) 'de eerste pagina heeft de nieuwste regels'
    Assert-Equal 0 ([int] $page.Json.floor) 'het venster begint bij de eerste regel (de laatste 150 van 150)'
    Assert-True ($page.Json.more -eq $false) 'de laatste pagina zegt dat er niets meer is'

    # Het venster van de eerste pagina: alleen de laatste 30 regels.
    $window = @()
    $to = -1
    $floor = -1
    do {
        $page = Invoke-LogPage -Logs @{ 'first-boot.log' = $many } -To $to -Floor $floor -Tail 30
        $window = (Get-RowNumber -Run $page) + $window
        $to = [int] $page.Json.from
        $floor = [int] $page.Json.floor
    } while ($page.Json.more)
    Assert-Equal ((120..149) -join ',') ($window -join ',') 'Tail 30: de laatste 30 regels'
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: een logboek dat tijdens het lezen groeit, verschuift niets: de pagina''s na de eerste geven dezelfde regels als zonder de nieuwe regels' -Action {
    $original = New-LogLines -Count 60
    $first = Invoke-LogPage -Logs @{ 'first-boot.log' = $original } -Tail 60
    Assert-True ($first.Json.more -eq $true -and $first.Json.floor -eq 0) 'een eerste pagina met meer erachter'
    $grown = @($original) + @(1..10 | ForEach-Object { '2026-12-26T02:00:{0:D2}Z [INFO] nieuw {0} {1}' -f $_, ('z' * 90) })
    $second = Invoke-LogPage -Logs @{ 'first-boot.log' = $grown } -To ([int] $first.Json.from) -Floor ([int] $first.Json.floor) -Tail 60
    Assert-True ($second.Json.selected -eq 70 -and $second.Json.to -eq $first.Json.from) 'de tweede pagina eindigt waar de eerste begon, ook al is het logboek langer geworden'
    Assert-True (-not $second.Text.Contains(' nieuw ')) 'de nieuwe regels staan er niet tussen'
    Assert-Equal ([int] $first.Json.from - 1) (@(Get-RowNumber -Run $second)[-1]) 'de laatste regel van de tweede pagina is de regel vlak voor de eerste pagina'
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: het filter applocker houdt de regels over AppLocker, Application Identity, het bewijs, de herstelladder en de beleidslaag (Srp\Gp, SrpV2, Registry.pol, gpt.ini); de nummers tellen na het filter' -Action {
    $lines = @(
        '2026-12-26T00:01:00Z [INFO] eerste start, poging 1'
        '2026-12-26T00:01:10Z [INFO] profiel vastgelegd'
        '2026-12-26T00:02:00Z [INFO] applocker: momentopname begin (+1 s na het begin van de stap)'
        '2026-12-26T00:02:01Z [INFO] applocker:   Srp\Gp: geen waarden; RuleCount 0'
        '2026-12-26T00:02:02Z [INFO] Registry.pol (machine): 2048 B, gewijzigd +1 s, 12 regels'
        '2026-12-26T00:02:03Z [INFO] gpt.ini (machine): versie 5, 2 extensies'
        '2026-12-26T00:02:04Z [INFO] SrpV2: Exe 1 5 12 ; Dll 1 4 9'
        '2026-12-26T00:02:05Z [INFO] omgezette bestanden: Exe.AppLocker 123 B +12 s ; Dll.AppLocker 99 B +12 s'
        '2026-12-26T00:03:00Z [INFO] netwerk: adapter gevonden'
        '2026-12-26T00:03:10Z [WARN] herstelladder: converter-task, service-restart, gpupdate'
        '2026-12-26T00:03:20Z [INFO] schijf: 3 volumes'
        '2026-12-26T00:03:30Z [INFO] snapshot 2 van de beleidslaag')
    $run = Invoke-LogPage -Logs @{ 'first-boot.log' = $lines } -Filter 'applocker'
    Assert-True ($run.Json.ok -and $run.Json.filter -eq 'applocker' -and $run.Json.total -eq 12 -and $run.Json.selected -eq 9 -and $run.Json.count -eq 9 -and -not $run.Json.more) "de resultaatregel`n$($run.Last)"
    Assert-Equal ((0..8) -join ',') ((Get-RowNumber -Run $run) -join ',') 'de nummers tellen na het filter'
    foreach ($needle in @('eerste start, poging 1', 'applocker: momentopname begin', 'Srp\Gp: geen waarden', 'Registry.pol (machine)', 'gpt.ini (machine)', 'SrpV2: Exe 1 5 12', 'omgezette bestanden: Exe.AppLocker', '[WARN] herstelladder: converter-task', 'snapshot 2 van de beleidslaag')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    foreach ($other in @('profiel vastgelegd', 'netwerk: adapter', 'schijf: 3 volumes')) {
        Assert-True (-not $run.Text.Contains($other)) "een regel die er niet over gaat, staat er niet: $other"
    }
    $all = Invoke-LogPage -Logs @{ 'first-boot.log' = $lines } -Filter 'all'
    Assert-True ($all.Json.selected -eq 12 -and $all.Text.Contains('profiel vastgelegd')) 'zonder filter staat elke regel erin'
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: een lange regel blijft heel tot 1200 tekens (daarna ...), een pagina met lange regels past nog steeds in een Run Command en bevat er minstens een' -Action {
    $long = @(('2026-12-26T00:01:00Z [INFO] ' + ('y' * 3000)), '2026-12-26T00:01:01Z [INFO] kort')
    $run = Invoke-LogPage -Logs @{ 'first-boot.log' = $long }
    $row = [string] $run.Rows[0]
    Assert-True ($run.Json.cut -eq 1 -and $row.Length -gt 1200 -and $row.EndsWith('...') -and $run.Rows[1].EndsWith('kort')) "de lange regel wordt op 1200 tekens afgekapt en telt als cut ($($row.Length) tekens)"
    $wide = @(1..12 | ForEach-Object { '2026-12-26T00:01:{0:D2}Z [INFO] breed {0} {1}' -f $_, ('w' * 1000) })
    $to = -1
    $floor = -1
    $seen = @()
    $pages = 0
    do {
        $page = Invoke-LogPage -Logs @{ 'first-boot.log' = $wide } -To $to -Floor $floor -Tail 12
        $pages++
        Assert-True ($page.Chars -lt 4000 -and $page.Json.count -ge 1) "pagina ${pages}: past in een Run Command ($($page.Chars) tekens) en heeft minstens een regel"
        Assert-True ($page.Rows.Count -le 3) "pagina ${pages}: met regels van ruim 1000 tekens hoogstens drie regels ($($page.Rows.Count))"
        $seen = (Get-RowNumber -Run $page) + $seen
        $to = [int] $page.Json.from
        $floor = [int] $page.Json.floor
    } while ($page.Json.more -and $pages -lt 20)
    Assert-Equal ((0..11) -join ',') ($seen -join ',') 'elke lange regel komt voor'
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: een logboek dat er niet is, een lijst die faalt, een nummer buiten de lijst en een vraag die niet klopt geven een regel met de reden en een geldige resultaatregel' -Action {
    $missing = Invoke-LogPage -Failing @('LogLines:first-boot.log')
    Assert-True ($missing.Json.ok -and $missing.Json.read -eq $false -and $missing.Json.total -eq 0 -and $missing.Json.count -eq 0 -and $missing.Text.Contains('LOGPAGE niet gelezen (het bestand bestaat niet)')) "een logboek dat er niet is`n$($missing.Text)"
    $empty = Invoke-LogPage -Logs @{ 'first-boot.log' = @() }
    Assert-True ($empty.Json.ok -and $empty.Json.read -and $empty.Json.selected -eq 0 -and -not $empty.Json.more -and $empty.Text.Contains('LOGPAGE geen regel')) "een leeg logboek`n$($empty.Text)"
    $nothing = Invoke-LogPage -Logs @{ 'first-boot.log' = @('2026-12-26T00:01:00Z [INFO] niets over het onderwerp') } -Filter 'applocker'
    Assert-True ($nothing.Json.ok -and $nothing.Json.total -eq 1 -and $nothing.Json.selected -eq 0 -and $nothing.Text.Contains('LOGPAGE geen regel')) 'een filter dat niets vindt'

    $byIndex = Invoke-LogPage -File '' -Index 2 -Names @('first-boot.log', 'boot-canary.log') -Logs @{ 'boot-canary.log' = @('2026-12-26T00:01:00Z [INFO] kanarie') }
    Assert-True ($byIndex.Json.ok -and $byIndex.Json.file -eq 'boot-canary.log' -and $byIndex.Text.Contains('L 0 2026-12-26T00:01:00Z kanarie') -and $byIndex.Record.Calls -contains 'LogList') 'het tweede logboek van de lijst, het nieuwste eerst'
    $beyond = Invoke-LogPage -File '' -Index 3 -Names @('first-boot.log', 'boot-canary.log')
    Assert-True ($beyond.Json.ok -and $beyond.Json.read -eq $false -and $beyond.Json.file -eq '-' -and $beyond.Text.Contains('LOGPAGE geen logboek 3 (er zijn 2 bestand(en) in de map)')) "een nummer buiten de lijst`n$($beyond.Text)"
    $noList = Invoke-LogPage -File '' -Index 1 -Failing @('LogList')
    Assert-True ($noList.Json.ok -and $noList.Json.read -eq $false -and $noList.Text.Contains('LOGPAGE niet gelezen (de map bestaat niet)')) 'een lijst die faalt'

    foreach ($case in @(
            @{ Args = @{ Filter = 'bogus' }; Reason = 'filter' }
            @{ Args = @{ File = 'a b' }; Reason = 'file' }
            @{ Args = @{ File = '..\geheim.log' }; Reason = 'file' }
            @{ Args = @{ File = ''; Index = 0 }; Reason = 'file' }
            @{ Args = @{ Tail = 0 }; Reason = 'tail' }
            @{ Args = @{ To = -5 }; Reason = 'range' })) {
        $args1 = $case.Args
        $bad = Invoke-LogPage @args1
        Assert-Equal ('RISE-LOGPAGE {"ok":false,"reason":"' + $case.Reason + '"}') $bad.Last "een vraag die niet klopt: $($case.Reason)"
        Assert-True ($bad.Record.Calls.Count -eq 0) 'bij een vraag die niet klopt wordt niets gelezen'
    }
}

Invoke-ImageTest -Name 'Read-LogPage.ps1: wat een GUID, een SID, een profielmap, een e-mailadres, een tenantdomein of een computernaam lijkt, wordt gemaskeerd, ook als het door het inkorten zou blijven staan' -Action {
    $dirty = $usersRoot + 'jan.jansen\x ' + $mail + ' {' + $guid + '} ' + $studentSid + ' ' + $tenant + ' ' + $env:COMPUTERNAME + '\student'
    $run = Invoke-LogPage -Logs @{ 'first-boot.log' = @(('2026-12-26T00:22:09Z [INFO] applocker: ' + $dirty)) }
    Assert-True ($run.Text -notmatch [regex]::Escape($guid) -and $run.Text -notmatch 'S-1-5-21-111' -and $run.Text -notmatch 'jan\.jansen' -and $run.Text -notmatch 'example\.com' -and $run.Text -notmatch 'contoso') "niets lekt`n$($run.Text)"
    Assert-True ($run.Text -match ('applocker: ' + [regex]::Escape($usersRoot) + '<user>\\x <upn> <id> S-1-<sid> <tenant>\.onmicrosoft\.com ')) "de maskers staan erin`n$($run.Text)"
    if ($env:COMPUTERNAME.Length -ge 3) { Assert-True ($run.Text.Contains('<computer>\<user>')) 'de computernaam met een gebruiker erachter is gemaskeerd' }
    Assert-True (@($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    $nonAscii = Invoke-LogPage -Logs @{ 'first-boot.log' = @(('2026-12-26T00:22:09Z [INFO] ' + [string] [char] 233 + 'en ' + [string] [char] 8211 + ' streep')) }
    Assert-True (@($nonAscii.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0 -and $nonAscii.Text.Contains('?en ? streep')) 'wat geen ASCII is, wordt een vraagteken'
}

if ($null -ne $windowsPowerShell) {
    # Draait Read-LogPage.ps1 in een kindproces (Windows PowerShell 5.1) met de echte bronnen op een tijdelijke map, in FullLanguage of in Constrained Language Mode.
    function Invoke-LogPageChild {
        param([string] $Work, [string] $Name, [string] $Filter, [int] $To, [int] $Floor, [int] $Tail, [bool] $Clm, [int] $Index = 0)
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseLogRoot = ''' + (Join-Path $Work 'logs') + '''')
        $driver.Add('$RiseLogFile = ''' + $Name + '''')
        $driver.Add('$RiseLogIndex = ' + $Index)
        $driver.Add('$RiseLogFilter = ''' + $Filter + '''')
        $driver.Add('$RiseLogTo = ' + $To)
        $driver.Add('$RiseLogFloor = ' + $Floor)
        $driver.Add('$RiseLogTail = ' + $Tail)
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $pageScript + '''')
        $file = Join-Path $Work ('driver-' + [int] $Clm + '-' + $Filter + '-' + $To + '-' + $Index + '.ps1')
        [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }

    Invoke-ImageTest -Name 'Read-LogPage.ps1 met de echte bronnen op een tijdelijke map (Windows PowerShell 5.1): in FullLanguage en in Constrained Language Mode dezelfde uitvoer, zonder blokkade, met een geldige resultaatregel, de pagina''s sluiten op elkaar aan en het nieuwste logboek wordt gevonden' -Action {
        $work = New-TestWorkspace
        try {
            $folder = Join-Path $work 'logs'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $body = @((New-LogLines -Count 90 -Width 100) | ForEach-Object { if ($_ -match 'regel (17|44|71) ') { $_ + ' applocker: bewijs' } else { $_ } })
            [IO.File]::WriteAllLines((Join-Path $folder 'first-boot.log'), $body, (New-Object System.Text.UTF8Encoding($false)))
            [IO.File]::WriteAllLines((Join-Path $folder 'boot-canary.log'), @('2026-12-26T00:01:00Z [INFO] kanarie begonnen'), (New-Object System.Text.UTF8Encoding($false)))
            (Get-Item -LiteralPath (Join-Path $folder 'first-boot.log')).LastWriteTimeUtc = [datetime] '2026-12-26T00:00:00Z'
            (Get-Item -LiteralPath (Join-Path $folder 'boot-canary.log')).LastWriteTimeUtc = [datetime] '2026-12-26T00:10:00Z'

            foreach ($filter in 'all', 'applocker') {
                $total = $(if ($filter -eq 'all') { 90 } else { 3 })
                $to = -1
                $floor = -1
                $seen = @()
                $pages = 0
                do {
                    $full = Invoke-LogPageChild -Work $work -Name 'first-boot.log' -Filter $filter -To $to -Floor $floor -Tail 200 -Clm $false
                    $clm = Invoke-LogPageChild -Work $work -Name 'first-boot.log' -Filter $filter -To $to -Floor $floor -Tail 200 -Clm $true
                    $pages++
                    Assert-Equal 0 $full.ExitCode "$filter pagina ${pages}: het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                    Assert-Equal 0 $clm.ExitCode "$filter pagina ${pages}: het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                    Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "$filter pagina ${pages}: geen blokkade van Constrained Language Mode"
                    Assert-Equal $full.Stdout $clm.Stdout "$filter pagina ${pages}: dezelfde uitvoer als in FullLanguage"
                    Assert-True ($clm.Stdout -match '(?m)^LOGPAGE begin first-boot\.log\r?$' -and $clm.Stdout -match '(?m)^RISE-LOGPAGE \{"ok":true,"file":"first-boot\.log","filter":"' + $filter + '","read":true,') "$filter pagina ${pages}: de eerste regel en een geldige resultaatregel`n$($clm.Stdout)"
                    Assert-True ($clm.Stdout.Length -lt 4000) "$filter pagina ${pages}: past in een Run Command ($($clm.Stdout.Length) tekens)"
                    Assert-True (@($clm.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$filter pagina ${pages}: alleen ASCII"
                    $json = ((@($clm.Stdout -split "`r?`n" | Where-Object { $_ -like 'RISE-LOGPAGE *' })[0]) -replace '^RISE-LOGPAGE ', '') | ConvertFrom-Json
                    $numbers = @($clm.Stdout -split "`r?`n" | Where-Object { $_ -match '^L [0-9]+ ' } | ForEach-Object { [int] ($_ -split ' ')[1] })
                    $seen = $numbers + $seen
                    $to = [int] $json.from
                    $floor = [int] $json.floor
                } while ($json.more -and $pages -lt 20)
                Assert-Equal ((0..($total - 1)) -join ',') ($seen -join ',') "$filter : de pagina's samen geven elke regel een keer"
            }

            $newest = Invoke-LogPageChild -Work $work -Name '' -Filter 'all' -To -1 -Floor -1 -Tail 200 -Clm $true -Index 1
            Assert-True ($newest.ExitCode -eq 0 -and $newest.Stdout -match '(?m)^LOGPAGE begin boot-canary\.log\r?$' -and $newest.Stdout -match 'L 0 2026-12-26T00:01:00Z kanarie begonnen') "het nieuwste logboek op LastWriteTime`n$($newest.Stdout)"
            $absent = Invoke-LogPageChild -Work $work -Name 'bestaat-niet.log' -Filter 'all' -To -1 -Floor -1 -Tail 200 -Clm $true
            Assert-True ($absent.ExitCode -eq 0 -and $absent.Stdout -match 'LOGPAGE niet gelezen \(' -and $absent.Stdout -match '(?m)^RISE-LOGPAGE \{"ok":true,"file":"bestaat-niet\.log","filter":"all","read":false,') "een logboek dat er niet is`n$($absent.Stdout)"
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    "SKIP: powershell.exe (Windows PowerShell 5.1) ontbreekt; de tests in een kindproces en in Constrained Language Mode zijn niet gedraaid." | Out-Host
}

Write-TestSummary
