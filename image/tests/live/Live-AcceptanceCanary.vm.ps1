Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')
. (Join-Path $PSScriptRoot '..\Test-RuntimeContract.vm.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de kanarie van de aanvalstest (acceptance.ps1 -Apply -Canary) met de ECHTE providers en de echte launcher, als SYSTEM
# (zoals Run Command), op de runner. De kanarie start elke IntervalSeconds seconden cmd.exe /c exit 42 als een tijdelijke standaardgebruiker, tot de eerste blokkade of tot MaxMinutes minuten voorbij zijn.
# Hier met -MaxMinutes 1 en -IntervalSeconds 10, zodat de toets kort blijft.
#
# Wat hij eist: de voorbereiding slaagt (setup ok), er zijn minstens vier pogingen en geen enkele zonder uitkomst, de uitkomst is never (op de runner staat geen AppLocker en dus geen blokkade),
# het resultaat volgt canary-result.schema.json en wordt door Test-RiseCanaryResult geaccepteerd, de opstarttijd van Windows is bekend (bootTime en de seconden sinds de opstart), het moment van apply-profile
# is null (op de runner is er geen first-boot.json), de tijdlijn heeft een ingang per poging en alles is opgeruimd: geen gebruiker, geen profiel, geen proces van de student. Wat hij NIET eist en alleen meldt (METING):
# de staat van AppIDSvc per poging. Hij bewijst dat de kanarie werkt; of hij op de Azure-VM met het image de tijd van de eerste blokkade vindt, is hiermee NIET gemeten.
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
try {
    Write-OutLine ('RESULT whoamiSystem=' + [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $lines = @(& '@@SCRIPT@@' -Apply -Canary -MaxMinutes 1 -IntervalSeconds 10 -Root '@@ROOT@@' 2>&1 | ForEach-Object { [string] $_ })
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

Invoke-ImageTest -Name 'Live: acceptance.ps1 -Apply -Canary met de echte providers en de echte launcher als SYSTEM: pogingen, geen blokkade zonder AppLocker, tijdlijn en opruimen' -Action {
    $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $root = Join-Path $directory 'RISE'
        $outPath = Join-Path $directory 'out.txt'
        $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@SCRIPT@@', $acceptanceScript).Replace('@@ROOT@@', $root)
        $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 480 -TaskName 'RISE LiveCanary' -LimitMinutes 10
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
        ('METING: resultaat van de kanarie (' + [Text.Encoding]::UTF8.GetByteCount($json) + ' bytes): ' + $json) | Out-Host
        Assert-True ($json -cmatch '\A[\x20-\x7e]+\z' -and [Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'ASCII en onder de 3500 bytes (Run Command geeft hoogstens 4 KB terug)'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'canary-result.schema.json').Count 'het resultaat volgt het schema'
        Assert-True (Test-RiseCanaryResult -Json $json) 'de lezer accepteert het resultaat'
        $parsed = $json | ConvertFrom-Json

        Assert-Equal 'ok' $parsed.setup ('de voorbereiding slaagt (diagnose: ' + $(if ($null -ne $parsed.PSObject.Properties['diagnose']) { $parsed.diagnose } else { '' }) + ')')
        Assert-Equal 'never' $parsed.outcome 'op de runner staat geen AppLocker: cmd.exe draait elke keer, er is geen blokkade'
        Assert-True ($null -eq $parsed.blocked) 'dus geen eerste blokkade'
        Assert-True ($parsed.attempts -ge 4) ('minstens vier pogingen in een minuut met een interval van 10 seconden: ' + $parsed.attempts)
        Assert-Equal 0 $parsed.errors 'geen poging zonder uitkomst'
        Assert-Equal 10 $parsed.interval 'het interval'
        Assert-Equal 1 $parsed.maxMinutes 'de tijdslimiet'
        Assert-True ($null -ne $parsed.bootTime -and $null -ne $parsed.firstAttempt -and $null -ne $parsed.firstAttempt.sinceBoot -and $parsed.firstAttempt.sinceBoot -gt 0) 'de opstarttijd van Windows is bekend: de seconden sinds de opstart staan erin'
        Assert-True ($parsed.lastAttempt.sinceBoot -gt $parsed.firstAttempt.sinceBoot) 'de tijd loopt door'
        Assert-True ($null -eq $parsed.applyTime -and $null -eq $parsed.lastAttempt.sinceApply) 'zonder first-boot.json is er geen moment van apply-profile'
        $entries = @(([string] $parsed.timeline) -split ' ')
        Assert-Equal $parsed.attempts $entries.Count 'een ingang in de tijdlijn per poging'
        foreach ($entry in $entries) { Assert-True ($entry -cmatch '\A[0-9]+/a/[RSTP?]\z') ('een ingang van de tijdlijn: ' + $entry) }
        Assert-True $parsed.cleanup 'alles is opgeruimd volgens het script zelf'
        ('METING: de tijdlijn (seconden sinds de opstart van Windows / uitkomst / staat van AppIDSvc: R draait, S gestopt): ' + $parsed.timeline) | Out-Host
        ('METING: de eerste poging ' + $parsed.firstAttempt.sinceBoot + ' seconden na de opstart van Windows, de laatste ' + $parsed.lastAttempt.sinceBoot + ' seconden') | Out-Host

        # Het logboek van de kanarie (ASCII, zonder wachtwoord): een regel per poging met [ATT]; er is geen logboek van de aanvalstest.
        $log = Join-Path $root 'logs\canary.log'
        Assert-True (Test-Path -LiteralPath $log -PathType Leaf) 'canary.log bestaat'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'logs\acceptance.log'))) 'er is geen logboek van de aanvalstest: de kanarie draait geen aanvallen'
        $logLines = @([IO.File]::ReadAllLines($log))
        foreach ($line in $logLines) { Assert-True ($line -cmatch '\A[\x20-\x7e]*\z') 'logboek in ASCII' }
        foreach ($line in $logLines) { Assert-True ($line -cmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[(INFO|WARN|ERROR|ATT)\] ') ('elke regel begint met een tijd en een niveau: ' + $line) }
        Assert-Equal $parsed.attempts @($logLines | Where-Object { $_ -match '\[ATT\] canary n=[0-9]+ allowed ' }).Count 'een ATT-regel per poging'
        foreach ($line in $logLines) { ('METING: log: ' + $line) | Out-Host }

        # Opgeruimd: geen gebruiker, geen profiel en geen proces van de tijdelijke student, en de werkmap is weg.
        Assert-Equal 0 @(Get-LocalUser | Where-Object { $_.Name -like 'rise-acc-*' }).Count 'geen tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-CimInstance -ClassName Win32_UserProfile | Where-Object { ([string] $_.LocalPath) -like '*\rise-acc-*' }).Count 'geen profiel van de tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue | Where-Object { ([string] $_.UserName) -like '*\rise-acc-*' }).Count 'geen proces van de tijdelijke gebruiker over'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $root 'state') -Directory -Filter 'acceptance-*' -ErrorAction SilentlyContinue).Count 'de werkmap is weg'
    }
    finally {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
