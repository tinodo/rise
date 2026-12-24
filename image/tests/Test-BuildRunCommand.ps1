Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De scripts die Run Command op de test-VM uitvoert, staan in image/build/runcommand. Ze draaien in Windows PowerShell 5.1.
# Deze test draait ze echt in Windows PowerShell 5.1 (een eigen proces), met variabelen waarmee de test de bronnen en de uitvoer omleidt.
# Er is een proces per groep gevallen, want een proces van Windows PowerShell 5.1 starten kost enkele seconden.
# Alleen het live leespad leest een gebeurtenislogboek van de machine (System en Application, alleen lezen).

$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue
$vmScriptFolders = @((Join-Path (Get-ImageRoot) 'build\runcommand'), (Join-Path (Get-ImageRoot) 'build\vm'))
$exportScript = Join-Path (Get-ImageRoot) 'build\runcommand\Export-CodeIntegrityEvents.ps1'
$chunkScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-EvidenceChunk.ps1'
$stateScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-FirstBootState.ps1'

function Invoke-WindowsPowerShell {
    param([Parameter(Mandatory)] [string] $ScriptText, [Parameter(Mandatory)] [string] $Folder)

    $file = Join-Path $Folder ('run-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($file, $ScriptText, [Text.UTF8Encoding]::new($false))
    $info = [Diagnostics.ProcessStartInfo]::new($windowsPowerShell.Source, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`"")
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdout.Trim(); StdErr = $stderr.Trim() }
}

function New-EventText {
    param([int] $Id, [string] $Activity, [int] $Record, [string] $Data)
    $activityText = if ($Activity) { "<Correlation ActivityID=`"{00000000-0000-0000-0000-$Activity}`"/>" } else { '' }
    return "<Event xmlns=`"http://schemas.microsoft.com/win/2004/08/events/event`"><System><EventID>$Id</EventID><EventRecordID>$Record</EventRecordID>$activityText</System><EventData>$Data</EventData></Event>"
}

function New-BigEventsXml {
    param([int] $Groups = 150)
    $events = for ($i = 1; $i -le $Groups; $i++) {
        $hash = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes("a-$i"))) + (Get-BytesSha256Hex -Bytes ([Text.Encoding]::UTF8.GetBytes("b-$i")))
        (New-EventText -Id 3076 -Activity ('{0:D12}' -f (1000 + $i)) -Record ($i * 2) -Data "<Data Name=`"File Name`">\Device\HarddiskVolume3\Rise\bestand$i.dll</Data><Data Name=`"SHA256 Hash`">$hash</Data>") +
        (New-EventText -Id 3089 -Activity ('{0:D12}' -f (1000 + $i)) -Record ($i * 2 + 1) -Data "<Data Name=`"PublisherName`">Uitgever $i</Data><Data Name=`"IssuerTBSHash`">$hash</Data>")
    }
    return '<Events>' + ($events -join '') + '</Events>'
}

# Een stuk driverscript: zet de variabelen voor een geval en roept het echte script aan (de variabelen zijn zichtbaar in het script).
function Add-ExportCase {
    param([System.Collections.Generic.List[string]] $Lines, [string] $Name, [string] $Source, [string] $Output, [int] $MaxChars = 0, [string] $Log = '', [string] $Ids = '')
    $Lines.Add('Remove-Variable RiseEvidenceSource, RiseEvidenceMaxChars, RiseEvidenceLog, RiseEvidenceIds -ErrorAction SilentlyContinue')
    if ($Source) { $Lines.Add("`$RiseEvidenceSource = '$Source'") }
    if ($MaxChars -gt 0) { $Lines.Add("`$RiseEvidenceMaxChars = $MaxChars") }
    if ($Log) { $Lines.Add("`$RiseEvidenceLog = '$Log'") }
    if ($Ids) { $Lines.Add("`$RiseEvidenceIds = @($Ids)") }
    $Lines.Add("`$RiseEvidenceOutput = '$Output'")
    $Lines.Add("Write-Output ('CASE $Name ' + (& '$exportScript'))")
}

$work = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Scripts voor de VM: alleen ASCII, geen syntaxis van PowerShell 7 en ze lezen in Windows PowerShell 5.1' -Action {
        $files = @($vmScriptFolders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.ps1' -File })
        Assert-True ($files.Count -ge 6) 'de scripts voor de VM zijn gevonden'
        foreach ($file in $files) {
            $bytes = [IO.File]::ReadAllBytes($file.FullName)
            Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$($file.Name) bevat alleen ASCII"
            Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$($file.Name) heeft LF als regeleinde"
            # Een controle op de syntaxis en niet op de tekst: de C# in een here-string (Add-Type in Prepare-Capture.ps1) heeft wel && en ?: en dat is geen PowerShell.
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
            $sevenOnly = @($ast.FindAll({ param($node) $node.GetType().Name -in 'TernaryExpressionAst', 'PipelineChainAst' }, $true))
            Assert-Equal 0 $sevenOnly.Count "$($file.Name) gebruikt geen ternary of && en || (alleen PowerShell 7)"
            $sevenTokens = @($tokens | Where-Object { $_.Text -in '??', '??=', '?.', '?[' })
            Assert-Equal 0 $sevenTokens.Count "$($file.Name) gebruikt geen ??, ??=, ?. of ?[ (alleen PowerShell 7)"
        }
        # Azure CLI leest --scripts @bestand regel voor regel. Een regel die met @ of - begint, kan dan voor een verwijzing of een optie doorgaan.
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'build\runcommand') -Filter '*.ps1' -File)) {
            $bad = @(Get-Content -LiteralPath $file.FullName | Where-Object { $_ -match '^[@-]' })
            Assert-Equal 0 $bad.Count "$($file.Name) heeft geen regel die met @ of - begint"
        }
        if ($null -eq $windowsPowerShell) {
            'SKIP: powershell.exe (Windows PowerShell 5.1) ontbreekt op deze machine; de syntaxis is niet met de parser van 5.1 gelezen.' | Out-Host
            return
        }
        $list = ($files | ForEach-Object { "'" + $_.FullName + "'" }) -join ','
        $script = "foreach (`$path in @($list)) { `$errors = `$null; `$tokens = `$null; [void] [System.Management.Automation.Language.Parser]::ParseFile(`$path, [ref] `$tokens, [ref] `$errors); Write-Output (`$errors.Count.ToString() + ' ' + (Split-Path -Leaf `$path)) }"
        $run = Invoke-WindowsPowerShell -ScriptText ($script + "`nWrite-Output ('versie ' + `$PSVersionTable.PSVersion.ToString())") -Folder $work
        Assert-Equal 0 $run.ExitCode 'de parser draait'
        $lines = @($run.StdOut -split "`r?`n" | Where-Object { $_ })
        $counts = @($lines | Where-Object { $_ -notmatch '^versie ' })
        Assert-Equal $files.Count $counts.Count 'elk script is gelezen'
        foreach ($line in $counts) { Assert-True ($line -match '^0 ') "geen syntaxfouten voor Windows PowerShell 5.1: $line" }
        "Windows PowerShell $((@($lines | Where-Object { $_ -match '^versie ' })[0]) -replace '^versie ', '') heeft $($files.Count) scripts gelezen." | Out-Host
    }

    if ($null -eq $windowsPowerShell) {
        'SKIP: powershell.exe ontbreekt; de scripts voor de VM zijn niet uitgevoerd.' | Out-Host
    }
    else {
        Invoke-ImageTest -Name 'Bewijs op de VM: groepen blijven heel, dubbele vervallen, te groot wordt ingekort en de stukken voegen op de runner weer samen' -Action {
            $folder = Join-Path $work 'export'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $chunkSize = 3000

            $groupA = (New-EventText -Id 3076 -Activity '000000000301' -Record 1 -Data '<Data Name="File Name">\Device\HarddiskVolume3\WindowsAzure\a.dll</Data>') +
                (New-EventText -Id 3089 -Activity '000000000301' -Record 2 -Data '<Data Name="PublisherName">Uitgever P</Data>')
            $groupADuplicate = (New-EventText -Id 3076 -Activity '000000000302' -Record 3 -Data '<Data Name="File Name">\Device\HarddiskVolume3\WindowsAzure\a.dll</Data>') +
                (New-EventText -Id 3089 -Activity '000000000302' -Record 4 -Data '<Data Name="PublisherName">Uitgever P</Data>')
            $groupB = (New-EventText -Id 3076 -Activity '000000000303' -Record 5 -Data '<Data Name="File Name">\Device\HarddiskVolume3\WindowsAzure\b.dll</Data>') +
                (New-EventText -Id 3089 -Activity '000000000303' -Record 6 -Data '<Data Name="PublisherName">Uitgever Q</Data>')
            $groupC = New-EventText -Id 3077 -Activity '' -Record 7 -Data '<Data Name="File Name">\Device\HarddiskVolume3\Rise\c.dll</Data>'
            $small = Join-Path $folder 'klein.xml'
            [IO.File]::WriteAllText($small, "<Events>$groupA$groupADuplicate$groupB$groupC</Events>")
            $big = Join-Path $folder 'groot.xml'
            $bigText = New-BigEventsXml -Groups 150
            [IO.File]::WriteAllText($big, $bigText)
            $empty = Join-Path $folder 'leeg.xml'
            [IO.File]::WriteAllText($empty, '<Events/>')
            $outputs = @{ klein = (Join-Path $folder 'klein.b64'); groot = (Join-Path $folder 'groot.b64'); kort = (Join-Path $folder 'kort.b64'); leeg = (Join-Path $folder 'leeg.b64'); niets = (Join-Path $folder 'niets.b64'); live = (Join-Path $folder 'live.b64') }

            $lines = [System.Collections.Generic.List[string]]::new()
            $lines.Add("`$ErrorActionPreference = 'Stop'")
            Add-ExportCase -Lines $lines -Name 'klein' -Source $small -Output $outputs.klein
            Add-ExportCase -Lines $lines -Name 'groot' -Source $big -Output $outputs.groot
            Add-ExportCase -Lines $lines -Name 'kort' -Source $big -Output $outputs.kort -MaxChars 6000
            Add-ExportCase -Lines $lines -Name 'leeg' -Source $empty -Output $outputs.leeg
            Add-ExportCase -Lines $lines -Name 'niets' -Output $outputs.niets -Log 'Application' -Ids '64998, 64999'
            Add-ExportCase -Lines $lines -Name 'live' -Output $outputs.live -Log 'System' -Ids '6005, 6006, 7040, 7036'
            # De stukken van het grote bewijs, een regel per stuk, en een stuk voorbij het einde.
            $lines.Add("`$RiseChunkFile = '$($outputs.groot)'")
            $lines.Add('$RiseChunkSize = 3000')
            $lines.Add('foreach ($RiseChunkIndex in 0..40) { Write-Output (''CHUNK '' + $RiseChunkIndex + '' '' + (& ''' + $chunkScript + ''')) }')
            $run = Invoke-WindowsPowerShell -ScriptText ($lines -join "`n") -Folder $folder
            Assert-Equal 0 $run.ExitCode "de scripts voor de VM draaien: $($run.StdErr)"
            $cases = @{}
            $chunks = @{}
            foreach ($line in ($run.StdOut -split "`r?`n")) {
                if ($line -match '^CASE (\w+) (.*)$') { $cases[$Matches[1]] = ConvertFrom-EvidenceHeader -Text $Matches[2] }
                elseif ($line -match '^CHUNK (\d+) ?(.*)$') { $chunks[[int] $Matches[1]] = $Matches[2] }
            }

            $header = $cases['klein']
            Assert-True ($null -ne $header) 'de kopregel van het kleine bewijs is te lezen'
            Assert-Equal 7 $header.Read 'zeven gebeurtenissen gelezen'
            Assert-Equal 4 $header.Groups 'vier groepen'
            Assert-Equal 3 $header.Unique 'drie verschillende groepen: de herhaling vervalt'
            Assert-Equal 5 $header.Kept 'vijf gebeurtenissen bewaard'
            Assert-True (-not $header.Truncated) 'niet ingekort'
            Assert-Equal $header.Length ([IO.File]::ReadAllText($outputs.klein)).Length 'de lengte in de kopregel is die van het bestand'
            $xml = ConvertFrom-EvidencePayload -Base64 ([IO.File]::ReadAllText($outputs.klein)) -ExpectedSha256 $header.Sha256 -ExpectedLength $header.Length
            Assert-True (Test-XmlWellFormed -Xml $xml) 'het resultaat is geldige XML'
            Assert-Equal 1 ([regex]::Matches($xml, 'a\.dll')).Count 'a.dll staat een keer in het bewijs'
            Assert-Equal 1 ([regex]::Matches($xml, 'b\.dll')).Count 'b.dll ook'
            Assert-Equal 1 ([regex]::Matches($xml, 'c\.dll')).Count 'en c.dll, de gebeurtenis zonder ActivityID'
            Assert-Equal 2 ([regex]::Matches($xml, '<EventID>3089</EventID>')).Count 'de twee gebeurtenissen 3089 zijn bij hun bestand gebleven'
            Assert-True ($xml.IndexOf('a.dll') -lt $xml.IndexOf('Uitgever P') -and $xml.IndexOf('Uitgever P') -lt $xml.IndexOf('b.dll')) 'de volgorde en de groepen blijven heel'

            $bigHeader = $cases['groot']
            Assert-Equal 300 $bigHeader.Kept 'alle 300 gebeurtenissen passen binnen de grens'
            Assert-True ($bigHeader.Length -gt 3 * $chunkSize) 'het bewijs is groter dan drie stukken'
            $expectedChunks = [int] [math]::Ceiling($bigHeader.Length / [double] $chunkSize)
            $parts = foreach ($index in 0..($expectedChunks - 1)) {
                Assert-True ($chunks.ContainsKey($index)) "stuk $index is gelezen"
                Assert-True ($chunks[$index].Length -le $chunkSize) "stuk $index is hoogstens 3000 tekens"
                if ($index -lt $expectedChunks - 1) { Assert-Equal $chunkSize $chunks[$index].Length "stuk $index heeft de volle lengte" }
                $chunks[$index]
            }
            Assert-Equal '' $chunks[$expectedChunks] 'een stuk voorbij het einde is leeg'
            Assert-Equal $bigHeader.Length (@($parts) -join '').Length 'de stukken samen zijn zo lang als het bewijs'
            $bigXml = ConvertFrom-EvidencePayload -Base64 (@($parts) -join '') -ExpectedSha256 $bigHeader.Sha256 -ExpectedLength $bigHeader.Length
            Assert-Equal 150 ([regex]::Matches($bigXml, '<EventID>3076</EventID>')).Count 'alle 3076-gebeurtenissen zijn teruggekomen'
            $normalize = {
                param($text)
                $document = [Xml.XmlDocument]::new()
                $document.LoadXml($text)
                return (@($document.DocumentElement.ChildNodes | ForEach-Object { $_.OuterXml }) -join '')
            }
            Assert-True ((& $normalize $bigText) -ceq (& $normalize $bigXml)) 'het samengevoegde bewijs is gelijk aan de bron (als XML, in dezelfde volgorde)'

            $short = $cases['kort']
            Assert-True $short.Truncated 'met een lage grens is het bewijs ingekort'
            Assert-True ($short.Length -le 6000) 'en past in de grens'
            Assert-True ($short.Kept -lt 300 -and $short.Kept -gt 0) 'met een deel van de gebeurtenissen'
            $shortXml = ConvertFrom-EvidencePayload -Base64 ([IO.File]::ReadAllText($outputs.kort)) -ExpectedSha256 $short.Sha256 -ExpectedLength $short.Length
            Assert-Equal ([regex]::Matches($shortXml, '<EventID>3076</EventID>')).Count ([regex]::Matches($shortXml, '<EventID>3089</EventID>')).Count 'elke 3089 is bij zijn 3076 gebleven: alleen hele groepen vallen weg'
            Assert-True ($shortXml.Contains('bestand1.dll')) 'het begin blijft, de gebeurtenissen vanaf het opstarten'

            $emptyHeader = $cases['leeg']
            Assert-True ($emptyHeader.Read -eq 0 -and $emptyHeader.Length -eq 0 -and $emptyHeader.Kept -eq 0) 'geen gebeurtenissen, een lege lengte'
            Assert-Equal 0 ([IO.File]::ReadAllText($outputs.leeg)).Length 'het bestand is leeg'

            $none = $cases['niets']
            Assert-True ($null -ne $none) 'een logboek zonder deze gebeurtenissen is geen fout'
            if ($none.Read -ne 0) { 'Het logboek Application bevat gebeurtenissen met id 64998 of 64999; de controle op een leeg logboek is hier niet bruikbaar.' | Out-Host }
            else { Assert-Equal 0 $none.Length 'geen gebeurtenissen, een lege lengte' }

            $live = $cases['live']
            Assert-True ($null -ne $live) 'het live leespad geeft een kopregel'
            if ($live.Read -eq 0) {
                'SKIP: het logboek System van deze machine heeft geen van de gebeurtenissen 6005, 6006, 7040 of 7036; het live leespad met ToXml is niet met echte gebeurtenissen geprobeerd.' | Out-Host
            }
            else {
                $liveXml = ConvertFrom-EvidencePayload -Base64 ([IO.File]::ReadAllText($outputs.live)) -ExpectedSha256 $live.Sha256 -ExpectedLength $live.Length
                Assert-True (Test-XmlWellFormed -Xml $liveXml) 'echte gebeurtenissen leveren geldige XML op'
                Assert-True ($liveXml -match '<Events><Event xmlns=') 'met het element Event per gebeurtenis'
                "Het live leespad las $($live.Read) gebeurtenissen van het logboek System en bewaarde er $($live.Kept)." | Out-Host
            }
        }

        Invoke-ImageTest -Name 'Eerste start lezen: het hulpscript werkt ook in Constrained Language Mode en toont de stappen' -Action {
            $folder = Join-Path $work 'state'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $stateFile = Join-Path $folder 'first-boot.json'
            $missingFile = Join-Path $folder 'bestaat-niet.json'
            $state = [ordered]@{
                schemaVersion = 1; result = 'failed'; attempts = 2; failure = 'entra-join-timeout'; pendingReboot = $false
                steps = @([ordered]@{ name = 'entra-join'; status = 'failed'; time = '2026-12-21T20:20:00Z'; code = 'entra-join-timeout' }, [ordered]@{ name = 'profile'; status = 'skipped'; time = '2026-12-21T20:20:01Z'; code = 'skipped' })
            }
            [IO.File]::WriteAllText($stateFile, ($state | ConvertTo-Json -Depth 5))
            $driver = @(
                "`$RiseStateFile = '$stateFile'",
                "& '$stateScript'",
                "Write-Output '---'",
                "`$RiseStateFile = '$missingFile'",
                "& '$stateScript'")
            $normal = Invoke-WindowsPowerShell -ScriptText ($driver -join "`n") -Folder $folder
            Assert-Equal 0 $normal.ExitCode "het script draait: $($normal.StdErr)"
            Assert-True ($normal.StdOut -match 'result=failed failure=entra-join-timeout attempts=2 pendingReboot=False') 'de uitkomst en de foutcode'
            Assert-True ($normal.StdOut -match 'stap entra-join=failed \(entra-join-timeout\) 2026-12-21T20:20:00Z') 'de mislukte stap'
            Assert-True ($normal.StdOut -match 'stap profile=skipped') 'de overgeslagen stap'
            Assert-True ($normal.StdOut -match '---\s+first-boot\.json ontbreekt') 'een ontbrekend bestand'
            $constrained = Invoke-WindowsPowerShell -ScriptText ((@("`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'") + $driver) -join "`n") -Folder $folder
            Assert-Equal 0 $constrained.ExitCode "in Constrained Language Mode: $($constrained.StdErr)"
            Assert-Equal $normal.StdOut $constrained.StdOut 'dezelfde uitvoer in Constrained Language Mode'
        }

        Invoke-ImageTest -Name 'Entra-join lezen: dsregcmd levert alleen YES of NO, het logboek van de extensie is gemaskeerd, gegroepeerd en begrensd, ook in Constrained Language Mode' -Action {
            $folder = Join-Path $work 'entra'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $joinScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-EntraJoin.ps1'
            $logScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-EntraJoinLog.ps1'
            $guid = '00000000-0000-0000-0000-000000000902'
            $mail = 'jan.jansen' + '@' + 'example.com'
            $profileFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData\Local'
            $driverText = @'
$RiseEntraDsreg = @('             AzureAdJoined : NO', '          EnterpriseJoined : NO', '              DomainJoined : NO', '                  TenantId : @@GUID@@')
Write-Output ('CASE1 ' + (& '@@JOIN@@'))
$RiseEntraDsreg = @('             AzureAdJoined : YES', '              DomainJoined : NO')
Write-Output ('CASE2 ' + (& '@@JOIN@@'))
$RiseEntraDsreg = @('             AzureAdJoined : MISSCHIEN @@MAIL@@', '              DomainJoined : ja')
Write-Output ('CASE3 ' + (& '@@JOIN@@'))
$RiseEntraDsreg = @()
Write-Output ('CASE4 ' + (& '@@JOIN@@'))
Write-Output '=== LOG1'
$RiseEntraEvents = @(
    @{ Time = [datetime] '2026-12-21T20:10:00Z'; Id = 1; Message = 'AAD Join failed with status code: -2145648509. DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083. The hostname is already used by another device in this tenant for @@MAIL@@ in @@PROFILE@@ id @@GUID@@' },
    @{ Time = [datetime] '2026-12-21T20:09:00Z'; Id = 1; Message = 'AAD Join failed with status code: -2145648509. DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083. The hostname is already used by another device in this tenant for @@MAIL@@ in @@PROFILE@@ id @@GUID@@' },
    @{ Time = [datetime] '2026-12-21T20:08:00Z'; Id = 7; Message = ('een tweede melding met een teken ' + [char] 233 + ' en een nieuwe regel' + [char] 10 + 'op regel twee') }
)
& '@@LOG@@'
Write-Output '=== LOG2'
$RiseEntraEvents = @(1..20 | ForEach-Object { @{ Time = [datetime] '2026-12-21T20:00:00Z'; Id = 5; Message = ('melding ' + $_) } })
& '@@LOG@@'
Write-Output '=== LOG3'
$RiseEntraEvents = @()
& '@@LOG@@'
'@
            $driverText = $driverText.Replace('@@JOIN@@', $joinScript).Replace('@@LOG@@', $logScript).Replace('@@GUID@@', $guid).Replace('@@MAIL@@', $mail).Replace('@@PROFILE@@', $profileFolder)
            $driver = @($driverText -split "`r?`n")
            $normal = Invoke-WindowsPowerShell -ScriptText ($driver -join "`n") -Folder $folder
            Assert-Equal 0 $normal.ExitCode "de scripts draaien: $($normal.StdErr)"
            $constrained = Invoke-WindowsPowerShell -ScriptText ((@("`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'") + $driver) -join "`n") -Folder $folder
            Assert-Equal 0 $constrained.ExitCode "in Constrained Language Mode: $($constrained.StdErr)"
            Assert-Equal $normal.StdOut $constrained.StdOut 'dezelfde uitvoer in Constrained Language Mode'

            $out = $normal.StdOut
            Assert-True ($out -match 'CASE1 RISE-ENTRA \{"azureAdJoined":"NO","domainJoined":"NO"\}') 'NO en NO'
            Assert-True ($out -match 'CASE2 RISE-ENTRA \{"azureAdJoined":"YES","domainJoined":"NO"\}') 'YES'
            Assert-True ($out -match 'CASE3 RISE-ENTRA \{"azureAdJoined":"onbekend","domainJoined":"onbekend"\}') 'een andere waarde is onbekend en komt niet in de uitvoer'
            Assert-True ($out -match 'CASE4 RISE-ENTRA \{"azureAdJoined":"onbekend","domainJoined":"onbekend"\}') 'zonder regels is alles onbekend'
            Assert-True (-not $out.Contains($guid) -and -not $out.Contains($mail) -and -not $out.Contains('MISSCHIEN')) 'de uitvoer van de meting bevat geen ID, geen e-mailadres en geen vrije tekst van dsregcmd'
            $log1 = [regex]::Match($out, '(?s)=== LOG1\s*(.*?)\s*=== LOG2').Groups[1].Value
            $log1Lines = @($log1 -split "`r?`n" | Where-Object { $_ })
            Assert-Equal 3 $log1Lines.Count 'twee verschillende meldingen en de resultaatregel'
            Assert-True ($log1Lines[0] -match '^ENTRA-LOG 2026-12-21 20:10:00Z id 1 x2: AAD Join failed with status code: -2145648509\. DeviceEnroller:AzureSecureVMEnroll failed 0x801c0083\.') 'dezelfde melding komt een keer, met het aantal en de tijd van de nieuwste'
            Assert-True ($log1Lines[0].Contains('for <upn> in ') -and $log1Lines[0].Contains('\<user>\AppData\Local id <id>')) 'het e-mailadres, de profielmap en de GUID zijn gemaskeerd'
            Assert-True ($log1Lines[1] -cmatch '^ENTRA-LOG 2026-12-21 20:08:00Z id 7 x1: een tweede melding met een teken \? en een nieuwe regel op regel twee$') 'tekens buiten ASCII zijn vraagtekens en een nieuwe regel is een spatie'
            Assert-Equal 'RISE-ENTRA-LOG {"ok":true,"events":3,"distinct":2}' $log1Lines[2] 'de resultaatregel telt de gebeurtenissen en de verschillende meldingen'
            Assert-True ($log1 -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
            Assert-True (-not $log1.Contains($guid) -and -not $log1.Contains($mail) -and -not $log1.Contains('jan.jansen')) 'geen ID, e-mailadres of gebruikersnaam'
            $log2 = [regex]::Match($out, '(?s)=== LOG2\s*(.*?)\s*=== LOG3').Groups[1].Value
            $log2Lines = @($log2 -split "`r?`n" | Where-Object { $_ })
            Assert-Equal 14 $log2Lines.Count 'hoogstens 12 meldingen, een regel voor wat niet getoond is en de resultaatregel'
            Assert-Equal 12 @($log2Lines | Where-Object { $_ -match '^ENTRA-LOG 2026-12-21 20:00:00Z id 5 x1: melding \d+$' }).Count 'twaalf meldingen'
            Assert-Equal 'ENTRA-LOG nog 8 andere melding(en) niet getoond' $log2Lines[12] 'de rest wordt geteld'
            Assert-Equal 'RISE-ENTRA-LOG {"ok":true,"events":20,"distinct":20}' $log2Lines[13] 'de resultaatregel'
            $log3 = ($out -split '=== LOG3')[1].Trim()
            Assert-True ($log3 -match 'ENTRA-LOG geen gebeurtenissen van AADLoginForWindowsHandler in het logboek Application') 'zonder gebeurtenissen staat dat er'
            Assert-True ($log3 -match 'RISE-ENTRA-LOG \{"ok":true,"events":0,"distinct":0\}') 'en is dat geen fout'
        }
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
