Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')
. (Join-Path $PSScriptRoot '..\Test-RuntimeContract.vm.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1, als SYSTEM (zoals de taak 'RISE Boot Canary'): de kanarie bij het opstarten (acceptance.ps1 -Apply -Canary -RecordState -Phase boot)
# met de ECHTE providers en de echte launcher, in drie rondes met elk een eigen map RISE:
#   1. zonder first-boot.json (een eerste start die niet is geslaagd): het script doet niets en schrijft niets (setup first-boot-incomplete);
#   2. met de markering van de bouw-VM en een geslaagde eerste start: het script doet niets en schrijft niets (setup build-vm). Prepare-Capture.ps1 eist dat state en logs op de bouw-VM leeg zijn;
#   3. met een geslaagde eerste start en zonder markering: de kanarie draait (hier -MaxMinutes 1 en -IntervalSeconds 10, zonder -Ladder) en schrijft state\enforcement.json en logs\boot-canary.log.
#
# Wat hij eist: in ronde 1 en 2 een geldig document van de kanarie en geen enkel bestand erbij in state en logs, in ronde 3 de uitkomst never (op de runner staat geen AppLocker en dus geen blokkade),
# minstens vier pogingen, een staat die volgt enforcement-state.schema.json met de opstarttijd van Windows en zonder herstelstappen, dat Test-RiseEnforcementProven daarop applocker-not-enforcing geeft, een
# logboek boot-canary.log in ASCII en geen canary.log, en alles opgeruimd: geen gebruiker rise-boot-*, geen profiel, geen proces. Niet gemeten: het gedrag onder gehandhaafde applicatiecontrole, een blokkade
# en de herstelladder met echte stappen op een VM met het image (dat meet de pijplijn).
$acceptanceScript = Join-Path (Get-ImageRoot) 'payload\scripts\acceptance.ps1'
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
function Invoke-Round {
    param([string] $Label, [string] $Root, [bool] $FirstBootSuccess, [bool] $Marker)
    $state = Join-Path $Root 'state'
    New-Item -ItemType Directory -Path $state -Force | Out-Null
    if ($FirstBootSuccess) { [System.IO.File]::WriteAllText((Join-Path $state 'first-boot.json'), '{"schemaVersion":1,"result":"success"}') }
    if ($Marker) { [System.IO.File]::WriteAllText((Join-Path $state 'build-vm.marker'), 'build-vm') }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& '@@SCRIPT@@' -Apply -Canary -RecordState -Phase boot -MaxMinutes 1 -IntervalSeconds 10 -Root $Root 2>&1 | ForEach-Object { [string] $_ })
    Write-OutLine ('RESULT ' + $Label + '.exit=' + $LASTEXITCODE)
    Write-OutLine ('RESULT ' + $Label + '.seconds=' + [int] $watch.Elapsed.TotalSeconds)
    Write-OutLine ('RESULT ' + $Label + '.lines=' + $lines.Count)
    $number = 0
    foreach ($line in $lines) { $number++; Write-OutLine ('OUTPUT ' + $Label + ' ' + $number + ' ' + $line) }
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($Root.Length + 1) } | Sort-Object)
    Write-OutLine ('RESULT ' + $Label + '.files=' + ($files -join ','))
}
try {
    Write-OutLine ('RESULT whoamiSystem=' + [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
    Invoke-Round -Label 'r1' -Root '@@ROOT1@@' -FirstBootSuccess $false -Marker $false
    Invoke-Round -Label 'r2' -Root '@@ROOT2@@' -FirstBootSuccess $true -Marker $true
    Invoke-Round -Label 'r3' -Root '@@ROOT3@@' -FirstBootSuccess $true -Marker $false
    $stateText = ''
    $statePath = '@@ROOT3@@\state\enforcement.json'
    if ([System.IO.File]::Exists($statePath)) { $stateText = [System.IO.File]::ReadAllText($statePath) }
    Write-OutLine ('STATE ' + ($stateText -replace '\s+', ' '))
    $logPath = '@@ROOT3@@\logs\boot-canary.log'
    if ([System.IO.File]::Exists($logPath)) { foreach ($line in @([System.IO.File]::ReadAllLines($logPath))) { Write-OutLine ('LOG ' + $line) } }
}
catch {
    Write-OutLine ('RESULT error=' + [string] $_.Exception.Message)
}
finally {
    Write-OutLine 'KLAAR'
}
'@

Invoke-ImageTest -Name 'Live: de kanarie bij het opstarten (-RecordState) met de echte providers en de echte launcher: overslaan op de bouw-VM en voor een geslaagde eerste start, anders state\enforcement.json' -Action {
    $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $outPath = Join-Path $directory 'out.txt'
        $roots = @{ 1 = (Join-Path $directory 'RISE1'); 2 = (Join-Path $directory 'RISE2'); 3 = (Join-Path $directory 'RISE3') }
        $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT1@@', $roots[1]).Replace('@@ROOT2@@', $roots[2]).Replace('@@ROOT3@@', $roots[3])
        $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 360 -TaskName 'RISE LiveBootCanary' -LimitMinutes 8
        $facts = @{}
        $output = @{}
        $stateText = ''
        $logLines = New-Object System.Collections.Generic.List[string]
        foreach ($line in $run.Lines) {
            $match = [regex]::Match($line, '^RESULT ([A-Za-z0-9.-]+)=(.*)$')
            if ($match.Success) { $facts[$match.Groups[1].Value] = $match.Groups[2].Value; ('METING: ' + $match.Groups[1].Value + ' = ' + $match.Groups[2].Value) | Out-Host; continue }
            $outputMatch = [regex]::Match($line, '^OUTPUT (r[0-9]) ([0-9]+) (.*)$')
            if ($outputMatch.Success) { $output[$outputMatch.Groups[1].Value + '.' + $outputMatch.Groups[2].Value] = $outputMatch.Groups[3].Value; continue }
            if ($line -like 'STATE *') { $stateText = $line.Substring(6); continue }
            if ($line -like 'LOG *') { [void] $logLines.Add($line.Substring(4)); ('METING: log: ' + $line.Substring(4)) | Out-Host }
        }
        Assert-True $run.Finished ('het meetscript kwam klaar (KLAAR): ' + (@($run.Lines | Select-Object -Last 3) -join ' | '))
        Assert-True (-not $facts.ContainsKey('error')) ('geen fout in het meetscript: ' + $(if ($facts.ContainsKey('error')) { $facts['error'] } else { '' }))
        Assert-Equal 'True' $facts['whoamiSystem'] 'de meting draait als SYSTEM'

        # Ronde 1 en 2: overslaan, een geldig document en niets geschreven.
        foreach ($round in @(@{ Label = 'r1'; Setup = 'first-boot-incomplete'; Files = '' }, @{ Label = 'r2'; Setup = 'build-vm'; Files = 'state\build-vm.marker,state\first-boot.json' })) {
            $label = $round.Label
            Assert-Equal '0' $facts[$label + '.exit'] ($label + ': afsluitcode 0')
            Assert-Equal '1' $facts[$label + '.lines'] ($label + ': precies een uitvoerregel')
            $json = [string] $output[$label + '.1']
            Assert-True ($json -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) ($label + ': ASCII en onder de 3500 bytes')
            Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count ($label + ': het resultaat volgt het schema')
            $parsed = $json | ConvertFrom-Json
            Assert-Equal $round.Setup $parsed.setup ($label + ': de voorbereiding is overgeslagen met de juiste reden: ' + $json)
            Assert-Equal 0 $parsed.attempts ($label + ': geen enkele poging')
            Assert-Equal $round.Files $facts[$label + '.files'] ($label + ': niets geschreven buiten wat de toets zelf neerzette (geen staat, geen logboek)')
        }

        # Ronde 3: de kanarie draait.
        Assert-Equal '0' $facts['r3.exit'] 'r3: afsluitcode 0'
        Assert-Equal '1' $facts['r3.lines'] 'r3: precies een uitvoerregel'
        $json3 = [string] $output['r3.1']
        ('METING: resultaat van de kanarie (' + [Text.Encoding]::UTF8.GetByteCount($json3) + ' bytes): ' + $json3) | Out-Host
        Assert-True ($json3 -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json3) -lt 3500) 'r3: ASCII en onder de 3500 bytes'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json3 -SchemaFile 'canary-result.schema.json').Count 'r3: het resultaat volgt het schema'
        $parsed3 = $json3 | ConvertFrom-Json
        Assert-Equal 'ok' $parsed3.setup ('r3: de voorbereiding slaagt (diagnose: ' + $(if ($null -ne $parsed3.PSObject.Properties['diagnose']) { $parsed3.diagnose } else { '' }) + ')')
        Assert-Equal 'never' $parsed3.outcome 'r3: op de runner staat geen AppLocker: geen blokkade'
        Assert-True ($parsed3.attempts -ge 4) ('r3: minstens vier pogingen: ' + $parsed3.attempts)
        Assert-Equal 0 $parsed3.errors 'r3: geen poging zonder uitkomst'
        Assert-True $parsed3.cleanup 'r3: opgeruimd volgens het script zelf'

        # De staat.
        Assert-True ($stateText.Length -gt 0) 'r3: state\enforcement.json bestaat'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $stateText -SchemaFile 'enforcement-state.schema.json').Count ('r3: de staat volgt enforcement-state.schema.json: ' + $stateText)
        $state = $stateText | ConvertFrom-Json
        Assert-Equal 'never' $state.state 'r3: de uitkomst is never'
        Assert-Equal 'boot' $state.phase 'r3: de fase is boot'
        Assert-True ($state.attempts -ge 4) 'r3: het aantal pogingen staat erin'
        Assert-True ($null -eq $state.blockedAfterSeconds -and $null -eq $state.repairedBy -and @($state.ladder).Count -eq 0) 'r3: geen blokkade, geen herstel en geen herstelstappen (zonder -Ladder)'
        $bootTime = Get-RiseBootTime
        Assert-True ($null -ne $bootTime) 'de opstarttijd van Windows is te lezen'
        $recordedBoot = [datetime]::Parse($state.bootTime, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
        Assert-True ([Math]::Abs(($recordedBoot - ([datetime] $bootTime).ToUniversalTime()).TotalSeconds) -le 5) ('r3: de opstarttijd in de staat is die van Windows: ' + $state.bootTime)
        $proven = Test-RiseEnforcementProven -State $state -BootTime $recordedBoot
        Assert-True (-not $proven.Proven) 'r3: zonder blokkade is er geen bewijs'
        Assert-Equal 'applocker-not-enforcing' $proven.Code 'r3: de probe meldt applocker-not-enforcing'

        # Het logboek.
        Assert-True ($logLines.Count -ge 6) ('r3: boot-canary.log heeft regels: ' + $logLines.Count)
        Assert-Equal 0 @($logLines | Where-Object { ([string] $_) -notmatch '\A[\x20-\x7e]+\z' }).Count 'r3: het logboek is ASCII'
        Assert-Equal 0 @($logLines | Where-Object { ([string] $_) -notmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[(INFO|WARN|ERROR|ATT)\] ' }).Count 'r3: elke regel begint met een tijd en een niveau'
        Assert-Equal $parsed3.attempts @($logLines | Where-Object { $_ -match '\[ATT\] canary n=[0-9]+ allowed ' }).Count 'r3: een ATT-regel per poging'
        Assert-True (@($logLines | Where-Object { $_ -match 'uitkomst: never' }).Count -eq 1) 'r3: het logboek meldt de uitkomst'
        $files3 = [string] $facts['r3.files']
        Assert-True ($files3.Contains('logs\boot-canary.log') -and $files3.Contains('state\enforcement.json')) ('r3: de staat en het logboek staan erin: ' + $files3)
        Assert-True (-not $files3.Contains('logs\canary.log') -and -not $files3.Contains('logs\acceptance.log')) 'r3: er is geen logboek van de gewone kanarie of de aanvalstest'

        # Opgeruimd: geen gebruiker, geen profiel en geen proces van de tijdelijke student.
        Assert-Equal 0 @(Get-LocalUser | Where-Object { $_.Name -like 'rise-boot-*' -or $_.Name -like 'rise-acc-*' }).Count 'geen tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-CimInstance -ClassName Win32_UserProfile | Where-Object { ([string] $_.LocalPath) -like '*\rise-boot-*' -or ([string] $_.LocalPath) -like '*\rise-acc-*' }).Count 'geen profiel van de tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { ([string] $_.UserName) -like '*\rise-boot-*' }).Count 'geen proces van de tijdelijke gebruiker over'
    }
    finally {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
