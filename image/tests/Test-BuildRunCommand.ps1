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
    # PowerShell 7 zet in PSModulePath zijn eigen modulemappen voorop; Windows PowerShell 5.1 vindt dan cmdlets zoals Get-FileHash niet meer. Zonder de variabele bouwt 5.1 zijn eigen pad op,
    # zoals het op de VM is.
    [void] $info.EnvironmentVariables.Remove('PSModulePath')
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

        Invoke-ImageTest -Name 'Aanvalstest op de VM: Run-Acceptance.ps1 start acceptance.ps1 met -Apply, schrijft een regel met lengte en controlesom, en Read-AcceptanceChunk.ps1 leest stukken; ook in Constrained Language Mode' -Action {
            $folder = Join-Path $work 'acceptance'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $runScript = Join-Path (Get-ImageRoot) 'build\runcommand\Run-Acceptance.ps1'
            $chunkScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-AcceptanceChunk.ps1'
            $utf8Bom = [Text.UTF8Encoding]::new($true)
            $lines = @('{"schema":1,"pass":true,"results":{"a":"blocked",', ("`t" + '"b":"' + ('x' * 4500) + '","c":"' + [char] 233 + '"}}'))
            $textFile = Join-Path $folder 'uitvoer.txt'
            [IO.File]::WriteAllText($textFile, ($lines -join "`n"), $utf8Bom)
            $okScript = Join-Path $folder 'acceptance-ok.ps1'
            [IO.File]::WriteAllText($okScript, ((@(
                        'param([switch] $Apply)',
                        'if (-not $Apply) { Write-Output ''Plan voor acceptance.ps1 (er wordt niets gewijzigd; met -Apply voert het script dit uit).''; exit 0 }',
                        "Get-Content -LiteralPath '$textFile' | ForEach-Object { Write-Output `$_ }",
                        'exit 3')) -join "`n"), [Text.UTF8Encoding]::new($false))
            $throwScript = Join-Path $folder 'acceptance-throw.ps1'
            [IO.File]::WriteAllText($throwScript, ((@('param([switch] $Apply)', 'throw ''boem "met" aanhalingstekens en een backslash \ en nog iets''')) -join "`n"), [Text.UTF8Encoding]::new($false))
            $expected = ((($lines -join ' ') -replace "[`r`n`t]+", ' ') -replace '[^\x20-\x7E]', '?').Trim()
            $driverText = @'
$RiseAcceptanceScript = '@@OK@@'
$RiseAcceptanceResult = '@@RES@@'
Write-Output '=== RUN'
& '@@RUN@@'
Write-Output '=== CHUNK0'
$RiseAcceptanceOffset = 0
$RiseAcceptanceSize = 3000
& '@@CHUNK@@'
Write-Output '=== CHUNK1'
$RiseAcceptanceOffset = 3000
& '@@CHUNK@@'
Write-Output '=== RANGE'
$RiseAcceptanceOffset = 99999
& '@@CHUNK@@'
Write-Output '=== MISSING'
$RiseAcceptanceResult = '@@NORES@@'
$RiseAcceptanceOffset = 0
& '@@CHUNK@@'
Write-Output '=== NOSCRIPT'
$RiseAcceptanceScript = '@@NOSCRIPT@@'
$RiseAcceptanceResult = '@@RES2@@'
& '@@RUN@@'
Write-Output '=== THROW'
$RiseAcceptanceScript = '@@THROW@@'
& '@@RUN@@'
Write-Output '=== CLIP'
$RiseAcceptanceScript = '@@OK@@'
$RiseAcceptanceMaxChars = 100
& '@@RUN@@'
'@
            $driverText = $driverText.Replace('@@OK@@', $okScript).Replace('@@RES@@', (Join-Path $folder 'state\resultaat.txt')).Replace('@@RUN@@', $runScript).Replace('@@CHUNK@@', $chunkScript).Replace('@@NORES@@', (Join-Path $folder 'state\bestaat-niet.txt')).Replace('@@NOSCRIPT@@', (Join-Path $folder 'bestaat-niet.ps1')).Replace('@@RES2@@', (Join-Path $folder 'state\resultaat2.txt')).Replace('@@THROW@@', $throwScript)
            $driver = @($driverText -split "`r?`n")
            $normal = Invoke-WindowsPowerShell -ScriptText ($driver -join "`n") -Folder $folder
            Assert-Equal 0 $normal.ExitCode "de scripts draaien: $($normal.StdErr)"
            $constrained = Invoke-WindowsPowerShell -ScriptText ((@("`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'") + $driver) -join "`n") -Folder $folder
            Assert-Equal 0 $constrained.ExitCode "in Constrained Language Mode: $($constrained.StdErr)"
            Assert-Equal $normal.StdOut $constrained.StdOut 'dezelfde uitvoer in Constrained Language Mode (ook de controlesom: Get-FileHash laadt daar niet, certutil.exe is de terugval)'

            $sections = @{}
            foreach ($part in @($normal.StdOut -split '(?m)^=== ' | Where-Object { $_.Trim() })) {
                $name, $body = $part -split "\r?\n", 2
                $sections[$name.Trim()] = [string] $body
            }
            $header = ConvertFrom-AcceptanceRunOutput -Text $sections['RUN']
            Assert-True ($header.Valid -and $header.Ok) "de kopregel: $($sections['RUN'])"
            Assert-Equal $expected.Length $header.Length 'de lengte van de uitvoer als een regel'
            Assert-Equal 2 $header.Lines 'het aantal regels van acceptance.ps1'
            Assert-Equal 3 $header.ExitCode 'de afsluitcode van acceptance.ps1'
            Assert-Equal '' $header.Error 'geen fout'
            Assert-True (-not $header.Clipped) 'niet afgekapt'
            Assert-Equal (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($expected))) $header.Sha256 'de controlesom (SHA-256 over de ASCII-bytes) klopt met die van de runner'
            Assert-True ($sections['RUN'] -notmatch 'Plan voor acceptance') 'het script draaide met -Apply: geen plan'
            Assert-True ($expected.Length -gt 4500) 'het resultaat is langer dan een stuk'

            $chunk0 = ConvertFrom-AcceptanceChunkOutput -Text $sections['CHUNK0']
            $chunk1 = ConvertFrom-AcceptanceChunkOutput -Text $sections['CHUNK1']
            Assert-True ($chunk0.Kind -eq 'chunk' -and $chunk0.Offset -eq 0 -and $chunk0.Length -eq 3000 -and $chunk0.Total -eq $expected.Length) 'het eerste stuk'
            Assert-True ($chunk1.Kind -eq 'chunk' -and $chunk1.Offset -eq 3000 -and $chunk1.Length -eq $expected.Length - 3000 -and $chunk1.Total -eq $expected.Length) 'het tweede stuk'
            Assert-Equal $expected ($chunk0.Data + $chunk1.Data) 'de stukken samen zijn de uitvoer: een tab is een spatie en een teken buiten ASCII een vraagteken'
            Assert-True ($sections['CHUNK0'].Length -lt 4096 -and $sections['CHUNK1'].Length -lt 4096) 'een stuk past in de 4096 tekens van Run Command'
            $range = ConvertFrom-AcceptanceChunkOutput -Text $sections['RANGE']
            Assert-True ($range.Kind -eq 'range' -and $range.Total -eq $expected.Length) 'een offset buiten het bestand'
            Assert-Equal 'missing' (ConvertFrom-AcceptanceChunkOutput -Text $sections['MISSING']).Kind 'een bestand dat er niet is'

            $noScript = ConvertFrom-AcceptanceRunOutput -Text $sections['NOSCRIPT']
            Assert-True ($noScript.Valid -and -not $noScript.Ok -and $noScript.Reason -eq 'script-missing') 'acceptance.ps1 ontbreekt'
            Assert-True ($sections['NOSCRIPT'] -match 'acceptance\.ps1 ontbreekt op de VM\.') 'met een zin ervoor'
            $thrown = ConvertFrom-AcceptanceRunOutput -Text $sections['THROW']
            Assert-True ($thrown.Valid -and $thrown.Ok) "een fout van het script is geen reden voor een ontbrekende kopregel: $($sections['THROW'])"
            Assert-Equal 'boem "met" aanhalingstekens en een backslash \ en nog iets' $thrown.Error 'de fout komt mee, met aanhalingstekens en backslash heel'
            Assert-Equal 0 $thrown.Length 'zonder uitvoer'
            Assert-Equal (Get-BytesSha256Hex -Bytes ([byte[]] @())) $thrown.Sha256 'een lege uitvoer heeft de SHA-256 van een lege tekst, ook in Constrained Language Mode (certutil.exe kan een leeg bestand niet hashen)'
            $clipped = ConvertFrom-AcceptanceRunOutput -Text $sections['CLIP']
            Assert-True ($clipped.Valid -and $clipped.Ok -and $clipped.Clipped -and $clipped.Length -eq 100) 'te lange uitvoer wordt op het maximum afgekapt en dat staat in de kopregel'
            Assert-True ($normal.StdOut -cmatch '\A[\x20-\x7e\r\n]+\z') 'alle uitvoer van de VM is ASCII'
        }

        Invoke-ImageTest -Name 'Firewall van de eerste start lezen: Read-FirstBootFirewall.ps1 geeft de staat, de zelfcontrole en de bestanden als gemaskeerde regels en een resultaatregel; ook in Constrained Language Mode' -Action {
            $folder = Join-Path $work 'firewall'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $readScript = Join-Path (Get-ImageRoot) 'build\runcommand\Read-FirstBootFirewall.ps1'
            $guid = '00000000-0000-0000-0000-000000000902'
            $mail = 'jan.jansen' + '@' + 'example.com'
            $profileFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData\Local'
            $step = { param($Name, $Status, $Code) [ordered]@{ name = $Name; status = $Status; time = '2026-12-21T20:08:00Z'; code = $Code } }
            $state = { param($Result, $Failure, $Steps) ([ordered]@{ schemaVersion = 1; result = $Result; attempts = 1; failure = $Failure; pendingReboot = $false; steps = @($Steps) } | ConvertTo-Json -Depth 5) }
            $fixtures = [ordered]@{
                ok = @{
                    FirstBoot = (& $state 'success' '' @((& $step 'entra-join' 'success' 'joined'), (& $step 'apply-profile' 'success' 'applied')))
                    Log = @('2026-12-21T20:07:30Z [INFO] firewall: momentopname: 20 regels en 3 profielen vastgelegd', '2026-12-21T20:07:50Z [INFO] firewall: controle als SYSTEM: wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok', '2026-12-21T20:07:51Z [INFO] firewall toegepast: 31 regels')
                    Expected = $true; Snapshot = $false
                }
                agent = @{
                    FirstBoot = (& $state 'failed' 'firewall-agent-unreachable' @((& $step 'entra-join' 'success' 'joined'), (& $step 'apply-profile' 'failed' 'firewall-agent-unreachable')))
                    Log = @('2026-12-21T20:07:50Z [ERROR] firewall: controle als SYSTEM: wireserver-80=blocked; wireserver-32526=timeout', '2026-12-21T20:07:55Z [ERROR] stap firewall mislukt: firewall-agent-unreachable: wireserver-80=blocked (de firewall is teruggedraaid)')
                    Expected = $false; Snapshot = $false
                }
                rollback = @{
                    FirstBoot = (& $state 'failed' 'firewall-rollback-failed' @((& $step 'apply-profile' 'failed' 'firewall-rollback-failed')))
                    Log = @('2026-12-21T20:07:55Z [ERROR] stap firewall mislukt: firewall-rollback-failed: terugdraaien gaf problemen')
                    Expected = $false; Snapshot = $true
                }
                entra = @{
                    FirstBoot = (& $state 'failed' 'entra-join-timeout' @((& $step 'entra-join' 'failed' 'entra-join-timeout')))
                    Log = $null
                    Expected = $false; Snapshot = $false
                }
                none = @{ FirstBoot = $null; Log = $null; Expected = $false; Snapshot = $false }
                broken = @{ FirstBoot = '{dit is geen json'; Log = @('2026-12-21T20:07:51Z [INFO] firewall toegepast: 31 regels'); Expected = $false; Snapshot = $false }
                evil = @{
                    FirstBoot = (& $state 'success' 'x" , "ok":false' @((& $step 'apply-profile' 'success' 'applied')))
                    Log = @("2026-12-21T20:07:51Z [WARN] firewall: gebruiker $mail in $profileFolder id $guid teken $([char] 233) " + ('x' * 300))
                    Expected = $false; Snapshot = $false
                }
            }
            $driver = [System.Collections.Generic.List[string]]::new()
            foreach ($name in $fixtures.Keys) {
                $fixture = $fixtures[$name]
                $root = Join-Path $folder $name
                New-Item -ItemType Directory -Force -Path (Join-Path $root 'state'), (Join-Path $root 'logs') | Out-Null
                if ($null -ne $fixture.FirstBoot) { [IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), $fixture.FirstBoot, [Text.UTF8Encoding]::new($true)) }
                if ($null -ne $fixture.Log) { [IO.File]::WriteAllText((Join-Path $root 'logs\apply-profile.log'), (($fixture.Log -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($true)) }
                if ($fixture.Expected) { [IO.File]::WriteAllText((Join-Path $root 'state\firewall-expected.json'), '{"schemaVersion":1,"rules":["rise-a","rise-b","rise-c"]}') }
                if ($fixture.Snapshot) { [IO.File]::WriteAllText((Join-Path $root 'state\firewall-before.wfw'), 'x') }
                $driver.Add("`$RiseFirewallRoot = '$root'")
                $driver.Add("Write-Output '=== $name'")
                $driver.Add("& '$readScript'")
            }
            $normal = Invoke-WindowsPowerShell -ScriptText ($driver -join "`n") -Folder $folder
            Assert-Equal 0 $normal.ExitCode "het script draait: $($normal.StdErr)"
            $constrained = Invoke-WindowsPowerShell -ScriptText ((@("`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'") + $driver) -join "`n") -Folder $folder
            Assert-Equal 0 $constrained.ExitCode "in Constrained Language Mode: $($constrained.StdErr)"
            Assert-Equal $normal.StdOut $constrained.StdOut 'dezelfde uitvoer in Constrained Language Mode'

            $sections = @{}
            foreach ($part in @($normal.StdOut -split '(?m)^=== ' | Where-Object { $_.Trim() })) {
                $name, $body = $part -split "\r?\n", 2
                $sections[$name.Trim()] = [string] $body
            }
            $parsed = @{}
            foreach ($name in $fixtures.Keys) {
                $parsed[$name] = ConvertFrom-FirstBootFirewallOutput -Text $sections[$name]
                Assert-True $parsed[$name].Valid "${name}: de resultaatregel is geldig"
            }
            $ok = $parsed['ok'].Data
            Assert-True ($ok.firstBoot -eq 'found' -and $ok.result -eq 'success' -and $ok.failure -eq '' -and $ok.applyStatus -eq 'success' -and $ok.applyCode -eq 'applied') 'ok: first-boot.json'
            Assert-True ($ok.log -and $ok.selfCheck -eq 'info' -and $ok.applied -and -not $ok.stepFailed -and $ok.expected -and $ok.expectedRules -eq 3 -and -not $ok.snapshot) 'ok: logboek en bestanden van de transactie'
            Assert-True ($sections['ok'] -match 'EERSTE START result=success; failure=; attempts=1; pendingReboot=False') 'ok: de eerste regel'
            Assert-True ($sections['ok'] -match 'ZELFCONTROLE 2026-12-21T20:07:50Z \[INFO\] firewall: controle als SYSTEM: wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok') 'ok: de zelfcontrole als ruwe regel'
            Assert-True ($sections['ok'] -match 'BESTAND state\\firewall-expected\.json bestaat \(3 regels\)' -and $sections['ok'] -match 'BESTAND state\\firewall-before\.wfw ontbreekt') 'ok: de bestanden'

            $agent = $parsed['agent'].Data
            Assert-True ($agent.result -eq 'failed' -and $agent.failure -eq 'firewall-agent-unreachable' -and $agent.applyStatus -eq 'failed' -and $agent.applyCode -eq 'firewall-agent-unreachable') 'agent: de reden'
            Assert-True ($agent.selfCheck -eq 'error' -and $agent.stepFailed -and -not $agent.applied -and -not $agent.expected -and $agent.failedStep -eq 'apply-profile') 'agent: de zelfcontrole mislukte (ERROR) en de stap ook'
            $rollback = $parsed['rollback'].Data
            Assert-True ($rollback.failure -eq 'firewall-rollback-failed' -and $rollback.snapshot -and $rollback.selfCheck -eq 'none') 'rollback: de momentopname staat nog en de zelfcontrole liep niet'
            Assert-True ($sections['rollback'] -match 'BESTAND state\\firewall-before\.wfw bestaat \(de momentopname staat nog') 'rollback: de regel erover'
            $entra = $parsed['entra'].Data
            Assert-True ($entra.failure -eq 'entra-join-timeout' -and $entra.applyStatus -eq 'absent' -and $entra.failedStep -eq 'entra-join' -and $entra.failedCode -eq 'entra-join-timeout' -and -not $entra.log) 'entra: de eerste start stopte voor de firewall en er is geen logboek'
            Assert-True ($sections['entra'] -match 'LOGBOEK apply-profile\.log bestaat niet') 'entra: de regel over het logboek'
            Assert-Equal 'missing' $parsed['none'].Data.firstBoot 'none: first-boot.json ontbreekt'
            Assert-True ($sections['none'] -match 'EERSTE START first-boot\.json ontbreekt') 'none: de regel'
            Assert-Equal 'unreadable' $parsed['broken'].Data.firstBoot 'broken: first-boot.json is geen JSON'
            Assert-True ($parsed['broken'].Data.applied) 'broken: het logboek wordt toch gelezen'

            $evil = $parsed['evil'].Data
            Assert-Equal 'onbekend' $evil.failure 'evil: een code met tekens buiten [a-z0-9-] wordt onbekend, zodat de resultaatregel geldige JSON blijft'
            $evilBody = $sections['evil']
            Assert-True (-not $evilBody.Contains($guid) -and -not $evilBody.Contains($mail) -and -not $evilBody.Contains('jan.jansen')) 'evil: geen GUID, e-mailadres of gebruikersnaam'
            Assert-True ($evilBody.Contains('<id>') -and $evilBody.Contains('<upn>') -and $evilBody.Contains('<user>')) 'evil: wel de plaatsvervangers'
            $logLine = @($evilBody -split "`r?`n" | Where-Object { $_ -match '^LOGBOEK ' })[0]
            Assert-True ($logLine.Length -le 208 -and $logLine.EndsWith('...')) 'evil: een regel van het logboek is ingekort'
            Assert-True ($evilBody.Contains('teken ?')) 'evil: een teken buiten ASCII is een vraagteken'
            Assert-True ($normal.StdOut -cmatch '\A[\x20-\x7e\r\n]+\z') 'alle uitvoer van de VM is ASCII'
        }
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
