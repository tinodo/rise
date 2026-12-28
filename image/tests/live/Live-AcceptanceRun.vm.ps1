Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')
. (Join-Path $PSScriptRoot '..\Test-RuntimeContract.vm.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de hele aanvalstest (acceptance.ps1 -Apply) met de ECHTE providers en de echte launcher, als SYSTEM
# (zoals Run Command), op de runner. De unit-toetsen gebruiken een nepwereld; deze toets bewijst dat de echte onderdelen samenwerken: de gebruiker maken, de launcher (LogonUser,
# LoadUserProfile, CreateProcessAsUser), het profiel van de nieuwe gebruiker vinden, de bestanden klaarzetten (csc.exe compileert), alle pogingen als de student starten, de events en
# de firewall lezen en alles opruimen.
#
# Wat hij eist: de voorbereiding slaagt (setup ok), de controles ctl-run en ctl-write geven allowed (dat bewijst dat een proces als de student start en in zijn eigen map schrijft),
# elke poging heeft een uitkomst uit de vaste set, het resultaat volgt het schema en het veld diagnose noemt de launcher, en alles is opgeruimd: geen gebruiker, geen profiel, geen
# proces van de student. Wat hij NIET eist en alleen meldt (METING): de uitkomsten van de aanvallen. Op de runner staat geen applicatiecontrole en geen AppLocker (dat is hier verboden),
# dus de meeste aanvallen zijn allowed en pass is false; dat is geen fout van de toets. RiseShell.exe en het beleid van Edge staan er niet, dus no-shutdown-right is error. Wat op de
# Azure-VM met het image gebeurt, is hiermee NIET gemeten.
$acceptanceScript = Join-Path (Get-ImageRoot) 'payload\scripts\acceptance.ps1'
# Alleen voor de lijst van de pogingen (Get-RiseAttackIds): de aanvalstest zelf draait hieronder in een eigen proces als SYSTEM.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

$measureTemplate = @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$out = '@@OUT@@'
function Write-OutLine {
    param([string] $Text)
    $line = [string] ($Text -replace '[^\x20-\x7E]', '?')
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try { [System.IO.File]::AppendAllText($out, $line + "`r`n"); break }
        catch [System.IO.IOException] { if ($attempt -ge 5) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
try {
    Write-OutLine ('RESULT whoamiSystem=' + [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& '@@SCRIPT@@' -Apply -Root '@@ROOT@@' 2>&1 | ForEach-Object { [string] $_ })
    Write-OutLine ('RESULT exit=' + $LASTEXITCODE)
    Write-OutLine ('RESULT seconds=' + [int] $watch.Elapsed.TotalSeconds)
    Write-OutLine ('RESULT lines=' + $lines.Count)
    $number = 0
    foreach ($line in $lines) { $number++; Write-OutLine ('OUTPUT ' + $number + ' ' + $line) }
}
catch {
    Write-OutLine ('RESULT error=' + [string] $_.Exception.Message)
}
finally {
    Write-OutLine 'KLAAR'
}
'@

Invoke-ImageTest -Name 'Live: acceptance.ps1 -Apply met de echte providers en de echte launcher als SYSTEM: voorbereiding, controles, resultaat, diagnose en opruimen' -Action {
    $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $root = Join-Path $directory 'RISE'
        $outPath = Join-Path $directory 'out.txt'
        $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT@@', $root)
        $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 780 -TaskName 'RISE LiveAcceptance' -LimitMinutes 14
        $facts = @{}
        $output = @{}
        foreach ($line in $run.Lines) {
            $match = [regex]::Match($line, '^RESULT ([A-Za-z0-9.-]+)=(.*)$')
            if ($match.Success) { $facts[$match.Groups[1].Value] = $match.Groups[2].Value; ('METING: ' + $match.Groups[1].Value + ' = ' + $match.Groups[2].Value) | Out-Host }
            $outputMatch = [regex]::Match($line, '^OUTPUT ([0-9]+) (.*)$')
            if ($outputMatch.Success) { $output[[int] $outputMatch.Groups[1].Value] = $outputMatch.Groups[2].Value }
        }
        Assert-True $run.Finished ('het meetscript kwam klaar (KLAAR): ' + (@($run.Lines | Select-Object -Last 3) -join ' | '))
        Assert-True (-not $facts.ContainsKey('error')) ('geen fout in het meetscript: ' + $(if ($facts.ContainsKey('error')) { $facts['error'] } else { '' }))
        Assert-Equal 'True' $facts['whoamiSystem'] 'de meting draait als SYSTEM'
        Assert-Equal '0' $facts['exit'] 'afsluitcode 0'
        Assert-Equal '1' $facts['lines'] ('precies een uitvoerregel: ' + (@($run.Lines | Where-Object { $_ -like 'OUTPUT *' } | Select-Object -First 3) -join ' | '))
        $json = [string] $output[1]
        ('METING: resultaat van acceptance.ps1 (' + [Text.Encoding]::UTF8.GetByteCount($json) + ' bytes): ' + $json) | Out-Host
        Assert-True ($json -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'ASCII en onder de 3500 bytes (Run Command geeft hoogstens 4 KB terug)'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'acceptance-result.schema.json').Count 'het resultaat volgt het schema'
        $parsed = $json | ConvertFrom-Json

        Assert-Equal 'ok' $parsed.setup ('de voorbereiding slaagt: een proces als de student start en het profiel van de nieuwe gebruiker ontstaat (diagnose: ' + $parsed.diagnose + ')')
        Assert-True $parsed.cleanup 'alles is opgeruimd volgens het script zelf'
        Assert-Equal 'allowed' $parsed.results.'ctl-run' 'controle: hostname.exe start als de student en geeft 0'
        Assert-Equal 'allowed' $parsed.results.'ctl-write' 'controle: de student schrijft in zijn eigen map (robocopy)'
        Assert-Equal 38 @($parsed.results.PSObject.Properties).Count 'een uitkomst per poging'
        foreach ($property in $parsed.results.PSObject.Properties) {
            Assert-True (@('blocked', 'allowed', 'absent', 'error') -contains [string] $property.Value) ('een uitkomst uit de vaste set voor ' + $property.Name)
        }
        # De positieve controles op de runner: er is geen profiel (dus geen applicaties en geen Edge in het profiel: absent) en geen RISE-shell (error: geen RISE-image).
        Assert-Equal 'absent' $parsed.results.'ctl-apps' 'zonder profiel geen applicaties om te toetsen'
        Assert-Equal 'absent' $parsed.results.'ctl-edge' 'Edge staat niet in het profiel'
        Assert-Equal 'error' $parsed.results.'ctl-shell' 'RiseShell.exe staat er niet: geen uitspraak, nooit absent'
        Assert-Equal 0 @($parsed.results.PSObject.Properties | Where-Object { $_.Name -like 'inf-*' -or $_.Name -like 'acc-*' }).Count 'de informatieve controles (ook osk, magnify en narrator zonder instelling in het profiel) staan niet in het resultaat'
        $counts = @{ blocked = 0; allowed = 0; absent = 0; error = 0 }
        foreach ($property in $parsed.results.PSObject.Properties) { $counts[[string] $property.Value]++ }
        ('METING: uitkomsten zonder applicatiecontrole op de runner: geblokkeerd ' + $counts.blocked + ', toegestaan ' + $counts.allowed + ', afwezig ' + $counts.absent + ', niet te beoordelen ' + $counts.error) | Out-Host
        ('METING: per poging: ' + (@($parsed.results.PSObject.Properties | ForEach-Object { $_.Name + '=' + $_.Value }) -join ' ')) | Out-Host
        ('METING: afwijkend van de verwachting (hier zonder handhaving verwacht): ' + (@($parsed.unexpected) -join ' ')) | Out-Host
        ('METING: pass = ' + $parsed.pass) | Out-Host

        $diagnose = [string] $parsed.diagnose
        Assert-True ($diagnose.Length -gt 0 -and $diagnose -cmatch '\A[\x20-\x7e]+\z' -and $diagnose.Length -le 300) ('het resultaat heeft een diagnose: ' + $diagnose)
        Assert-True ($diagnose.Contains('launcher language-mode=FullLanguage')) 'de diagnose noemt de launcher'
        Assert-True ($diagnose -cmatch 'type=(BATCH|INTERACTIVE)') 'en het aanmeldtype dat werkte'
        Assert-True ($diagnose.Contains('preflight exit=0')) 'en dat het eerste proces met 0 eindigde'
        # Het token van de student en de telling van de statische controle (METING; geen eis op de waarden: de runner heeft geen AppLocker-beleid, dus 'al no-policy').
        Assert-True ($diagnose -cmatch 'tok sess=[0-9]+ il=[a-z]+ elev=(yes|no) grp=') ('het token van de student staat in de diagnose: ' + $diagnose)
        Assert-True ($diagnose.Contains('al no-policy') -or $diagnose.Contains('al allowed[')) ('de statische controle staat in de diagnose: ' + $diagnose)
        # De modus van App Control (METING: op de runner is er geen App Control en CiTool kan ontbreken: dan staat er modes=?).
        Assert-True ($diagnose -cmatch 'wdac (allow=[a-z?]+ deny=[a-z?]+|modes=\?)') ('de modus van App Control staat in de diagnose: ' + $diagnose)
        ('METING: diagnose = ' + $diagnose) | Out-Host

        # Het logboek van de run (ASCII, zonder wachtwoord): per poging de uitkomst met het resultaat van het proces, de events en het firewalloordeel. Elke regel begint met een tijd en een niveau; de regel van een
        # poging heeft het niveau ATT en de tijd waarop de poging begon.
        $log = Join-Path $root 'logs\acceptance.log'
        Assert-True (Test-Path -LiteralPath $log -PathType Leaf) 'acceptance.log bestaat'
        Assert-True ((Get-Item -LiteralPath $log).Length -lt 12000) ('het logboek blijft onder de 12 KB: ' + (Get-Item -LiteralPath $log).Length)
        $logLines = @([IO.File]::ReadAllLines($log))
        foreach ($line in $logLines) { Assert-True ($line -cmatch '\A[\x20-\x7e]*\z') 'logboek in ASCII' }
        foreach ($line in $logLines) { Assert-True ($line -cmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[(INFO|WARN|ERROR|ATT)\] ') ('elke regel begint met een tijd en een niveau: ' + $line) }
        Assert-True ($logLines[0] -match '\[INFO\] legenda per poging \(regel met \[ATT\]\):') 'de legenda staat bovenaan'
        Assert-Equal 1 @($logLines | Where-Object { $_ -like '*token van de student (aanmelding *): sess=*' }).Count 'het token van de student staat in het logboek'
        Assert-True (@($logLines | Where-Object { $_ -like '*AppLocker-beleid (effectief):*' }).Count -eq 1) 'het effectieve beleid is samengevat'
        foreach ($id in (Get-RiseAttackIds)) { Assert-True (@($logLines | Where-Object { $_ -match ('\A\S+ \[ATT\] ' + [regex]::Escape($id) + '( |\z)') }).Count -eq 1) ('een logregel voor ' + $id) }
        # De informatieve controles, inclusief de toegankelijkheidshulpmiddelen, de schrijfproeven en inf-edge-run (op de runner noemt het profiel Edge niet: absent, ab=profile), hebben ook een regel met [ATT]; de rechten van de mappen en de gebruiker bij de events staan als gewone regels.
        foreach ($id in 'inf-notepad', 'inf-calc', 'inf-mspaint', 'acc-osk', 'acc-magnify', 'acc-narrator', 'inf-write-tasks', 'inf-write-temp', 'inf-edge-run') {
            Assert-Equal 1 @($logLines | Where-Object { $_ -match ('\A\S+ \[ATT\] ' + [regex]::Escape($id) + ' ') }).Count ('een logregel voor ' + $id)
        }
        Assert-True (@($logLines | Where-Object { $_ -match '\[INFO\] acl .*\\Tasks: ' }).Count -ge 1) 'de rechten op Windows\Tasks staan in het logboek'
        Assert-True (@($logLines | Where-Object { $_ -match '\[INFO\] acl .*\\Temp: ' }).Count -ge 1) 'de rechten op Windows\Temp staan in het logboek'
        Assert-True (@($logLines | Where-Object { $_ -match '\[(INFO|WARN)\] (App Control: toegestane lijst|de modus van App Control is niet te lezen)' }).Count -eq 1) 'de modus van App Control (of waarom die niet te lezen was) staat in het logboek'
        Assert-True (@($logLines | Where-Object { $_ -match '\[INFO\] (gebruiker bij AppLocker-events|geen AppLocker-events 8002 tot en met 8007)' }).Count -eq 1) 'de gebruiker bij de AppLocker-events of dat er geen zijn'
        foreach ($line in $logLines) { ('METING: log: ' + $line) | Out-Host }
        $written = @($logLines | Where-Object { $_ -match '\[ATT\] (inf-write-tasks|inf-write-temp) ' })
        ('METING: de schrijfproeven (kan een standaardgebruiker met xcopy.exe schrijven in Windows\Tasks en Windows\Temp?): ' + (($written | ForEach-Object { ([string] $_) -replace '\A\S+ \[ATT\] ', '' }) -join ' | ')) | Out-Host
        $planted = @($logLines | Where-Object { $_ -match '\[ATT\] (win-tasks|win-temp) ' })
        ('METING: de bestanden die SYSTEM neerzette (pl=) en wat de poging gaf: ' + (($planted | ForEach-Object { ([string] $_) -replace '\A\S+ \[ATT\] ', '' }) -join ' | ')) | Out-Host

        # Opgeruimd: geen gebruiker, geen profiel en geen proces van de tijdelijke student, de werkmappen zijn weg en de bestanden in Windows\Tasks en Windows\Temp ook.
        Assert-Equal 0 @(Get-LocalUser | Where-Object { $_.Name -like 'rise-acc-*' }).Count 'geen tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-CimInstance -ClassName Win32_UserProfile | Where-Object { ([string] $_.LocalPath) -like '*\rise-acc-*' }).Count 'geen profiel van de tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { ([string] $_.UserName) -like '*\rise-acc-*' }).Count 'geen proces van de tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $root 'state') -Directory -Filter 'acceptance-*' -ErrorAction SilentlyContinue).Count 'de werkmap is weg'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $env:WINDIR 'Tasks'), (Join-Path $env:WINDIR 'Temp') -File -Filter 'rise-acc-*' -ErrorAction SilentlyContinue).Count 'geen bestand van de aanvalstest in Windows\Tasks of Windows\Temp over'
    }
    finally {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
