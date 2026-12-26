Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveSystem.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1, als SYSTEM (zoals Run Command): het bewijs van de omzetting van AppLocker bij de eerste start (Invoke-RiseAppLockerProof, de herstelladder
# en de momentopname van RiseVm.psm1) met de ECHTE haken: CIM voor de service en de stuurprogramma's, Get-WinEvent voor 7036, 8000 en 8001, de map System32\AppLocker, de taak PolicyConverter, Srp\Gp en SrpV2,
# Registry.pol en gpt.ini, sc.exe en gpupdate. Het beleid van RISE gaat in AUDITMODUS (AuditOnly; er wordt niets geweigerd) via dezelfde keten als apply-profile.ps1 (Set-RiseAppLockerPolicy -Apply) en wordt
# aan het eind weer leeggemaakt. Handhaving (Enabled) komt hier nooit voor: de toets weigert dat voordat er iets gebeurt.
#
# Wat hij eist: elke lezer van de momentopname antwoordt op de runner (geen 'niet te lezen'), het beleid wordt gezet, het bewijs (de omgezette bestanden, geen melding 8001) slaagt (applied of repaired-<stap>) binnen de begrensde tijd, het logboek heeft de
# regels van het bewijs in ASCII, een controle zonder -Apply voor een toekomstig begin zegt applocker-not-applied, en na een herstart van de service zijn de bestanden van de eerste omzetting nog steeds bewijs en ziet de kanarie ze
# als nieuw tegen het moment van zetten. Wat hij alleen meldt (METING): welke code het bewijs gaf, hoe lang het duurde en wat elke stap deed, of sc stop voor deze beschermde service werkte, en of er na de herstart van de service
# met de taak PolicyConverter een nieuwe omzetting kwam (GEMETEN, run 51873055290: bij een ongewijzigd beleid niet; de taak liep en AppLocker logde 8001, maar de bestanden bleven zoals ze waren).
# Niet gemeten: een Azure-VM met het image (Windows 11), de duur van de stap op een koude schijf, en of de herstelladder daar dezelfde stap kiest.
$imageRoot = Get-ImageRoot
$libDirectory = Join-Path $imageRoot 'payload\scripts\lib'
$policyRoot = Join-Path $imageRoot 'policy'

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
$policyApplied = $false
try {
    Import-Module '@@LIB@@\RiseVm.psm1' -Force -DisableNameChecking
    Import-Module '@@LIB@@\RiseAppControl.psm1' -Force -DisableNameChecking
    Write-OutLine ('RESULT whoamiSystem=' + [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem)
    Set-RiseRoot -Path '@@ROOT@@'
    $providers = Get-RiseAppLockerProviders

    # 1. De echte lezers, voor er een beleid is.
    $first = [datetime]::UtcNow
    $before = @(Get-RiseAppLockerSnapshot -Label 'voor het beleid' -Since $first -Providers $providers)
    foreach ($line in $before) { Write-OutLine ('SNAP voor: ' + $line) }
    Write-OutLine ('RESULT snapshotLines=' + $before.Count)
    Write-OutLine ('RESULT snapshotUnreadable=' + @($before | Where-Object { $_ -match 'niet te lezen' }).Count)

    # 2. Het beleid van RISE in auditmodus, met de keten van apply-profile.ps1.
    $xml = Get-RiseAppLockerXml -PolicyRoot '@@POLICY@@' -Apps @([pscustomobject]@{ Path = 'C:\Program Files\RISE Testapp\testapp.exe' }) -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -ShellHash ('a' * 64) -AuditOnly
    if ($xml -match 'EnforcementMode="Enabled"') { throw 'het beleid bevat een gehandhaafde collectie' }
    $since = [datetime]::UtcNow
    $policyApplied = $true
    $set = Set-RiseAppLockerPolicy -Xml $xml -Apply
    Write-OutLine ('RESULT setMode=' + [string] $set.Mode)
    # Zoals apply-profile.ps1: de vingerafdruk direct na het zetten; de wijzigingstijd van dit bestand is het moment van zetten (Get-RiseAppLockerSetSince).
    $hashPath = Get-RisePath -Name AppLockerHashFile
    New-Item -ItemType Directory -Path (Split-Path -Parent $hashPath) -Force | Out-Null
    [System.IO.File]::WriteAllText($hashPath, (('a' * 64) + "`r`n"), [System.Text.Encoding]::ASCII)

    # 3. Het bewijs, met het logboek van de eerste start.
    Start-RiseLog -Name 'first-boot' -Fresh
    $proof = Invoke-RiseAppLockerProof -Since $since -Apply
    Stop-RiseLog
    Write-OutLine ('RESULT proofOk=' + $proof.Ok)
    Write-OutLine ('RESULT proofCode=' + $proof.Code)
    Write-OutLine ('RESULT proofVia=' + $proof.Via)
    Write-OutLine ('RESULT proofSeconds=' + $proof.Seconds)
    $number = 0
    foreach ($step in @($proof.Steps)) { $number++; Write-OutLine ('STEP ' + $number + ' ' + $step.Step + ' ok=' + $step.Ok + ' na ' + [int] $step.After + ' s: ' + $step.Detail) }
    $logPath = Join-Path '@@ROOT@@' 'logs\first-boot.log'
    foreach ($line in @([System.IO.File]::ReadAllLines($logPath))) { Write-OutLine ('LOG ' + $line) }

    # 4. Een controle zonder -Apply voor een begin in de toekomst: er zijn geen NIEUWE omgezette bestanden.
    $plain = Invoke-RiseAppLockerProof -Since ([datetime]::UtcNow.AddMinutes(10))
    Write-OutLine ('RESULT plainCode=' + $plain.Code)

    # 5. De service herstarten (met de taak PolicyConverter erachter) en meten hoe lang de omzetting duurt.
    $restartAt = [datetime]::UtcNow
    $restart = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Apply
    Write-OutLine ('RESULT restartOk=' + $restart.Ok)
    Write-OutLine ('RESULT restartDetail=' + $restart.Detail)
    $conversion = Wait-RiseAppLockerConversion -Since $restartAt -Seconds 30 -PollSeconds 2 -Providers (Get-RiseAppLockerProviders)
    Write-OutLine ('RESULT restartConverted=' + $conversion.Converted)
    Write-OutLine ('RESULT restartVia=' + $conversion.Via)
    Write-OutLine ('RESULT restartEvents8001=' + $conversion.Applied)
    if ($conversion.Converted) { Write-OutLine ('RESULT restartAfter=' + [Math]::Round(([datetime] $conversion.Time - $restartAt).TotalSeconds, 1).ToString([cultureinfo]::InvariantCulture)) }
    # De bestanden van de eerste omzetting blijven bewijs, en de kanarie ziet ze als nieuw tegen het moment van zetten.
    $still = Test-RiseAppLockerConverted -Since $since -Providers (Get-RiseAppLockerProviders)
    Write-OutLine ('RESULT stillConverted=' + $still.Converted)
    $artifacts = Test-RiseAppLockerArtifactsFresh
    Write-OutLine ('RESULT artifactsState=' + $artifacts.State)
    Write-OutLine ('RESULT artifactsDetail=' + $artifacts.Detail)
    foreach ($line in @(Get-RiseAppLockerSnapshot -Label 'na de herstart' -Since $restartAt -Providers $providers)) { Write-OutLine ('SNAP herstart: ' + $line) }
}
catch {
    Write-OutLine ('RESULT error=' + [string] $_.Exception.Message)
}
finally {
    if ($policyApplied) {
        try {
            Import-Module AppLocker
            $empty = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-' + [guid]::NewGuid().ToString('N') + '.xml')
            Set-Content -LiteralPath $empty -Value '<AppLockerPolicy Version="1" />' -Encoding UTF8
            Set-AppLockerPolicy -XmlPolicy $empty
            Remove-Item -LiteralPath $empty -Force
            Write-OutLine 'RESULT policyCleared=True'
        }
        catch { Write-OutLine ('RESULT policyCleared=False ' + [string] $_.Exception.Message) }
    }
    Write-OutLine 'KLAAR'
}
'@

Invoke-ImageTest -Name 'Live: het bewijs van de omzetting van AppLocker met de echte haken (momentopname, herstelladder, logboek) op de runner, in auditmodus' -Action {
    $directory = Join-Path $env:WINDIR ('Temp\rise-live-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $root = Join-Path $directory 'RISE'
        $outPath = Join-Path $directory 'out.txt'
        $text = $measureTemplate.Replace('@@OUT@@', $outPath).Replace('@@LIB@@', $libDirectory).Replace('@@POLICY@@', $policyRoot).Replace('@@ROOT@@', $root)
        $run = Invoke-AsSystem -ScriptText $text -Directory $directory -TimeoutSeconds 780 -TaskName 'RISE LiveAppLockerProof' -LimitMinutes 15
        $facts = @{}
        $snap = New-Object System.Collections.Generic.List[string]
        $steps = New-Object System.Collections.Generic.List[string]
        $logLines = New-Object System.Collections.Generic.List[string]
        foreach ($line in $run.Lines) {
            $match = [regex]::Match($line, '^RESULT ([A-Za-z0-9.-]+)=(.*)$')
            if ($match.Success) { $facts[$match.Groups[1].Value] = $match.Groups[2].Value; ('METING: ' + $match.Groups[1].Value + ' = ' + $match.Groups[2].Value) | Out-Host; continue }
            if ($line -like 'SNAP *') { [void] $snap.Add($line); ('METING: ' + $line) | Out-Host; continue }
            if ($line -like 'STEP *') { [void] $steps.Add($line); ('METING: ' + $line) | Out-Host; continue }
            if ($line -like 'LOG *') { [void] $logLines.Add($line.Substring(4)); ('METING: log: ' + $line.Substring(4)) | Out-Host }
        }
        Assert-True $run.Finished ('het meetscript kwam klaar (KLAAR): ' + (@($run.Lines | Select-Object -Last 3) -join ' | '))
        Assert-True (-not $facts.ContainsKey('error')) ('geen fout in het meetscript: ' + $(if ($facts.ContainsKey('error')) { $facts['error'] } else { '' }))
        Assert-Equal 'True' $facts['whoamiSystem'] 'de meting draait als SYSTEM'

        # De echte lezers antwoorden allemaal.
        Assert-True ([int] $facts['snapshotLines'] -ge 9) ('de momentopname heeft een regel per onderdeel: ' + $facts['snapshotLines'])
        Assert-Equal '0' $facts['snapshotUnreadable'] ('elke echte lezer van de momentopname antwoordt op de runner: ' + (@($snap | Where-Object { $_ -match 'niet te lezen' }) -join ' | '))
        Assert-True (@($snap | Where-Object { $_ -match 'dienst: AppIDSvc ' }).Count -ge 1) 'de momentopname noemt de service'
        Assert-True (@($snap | Where-Object { $_ -match 'taak PolicyConverter: ' }).Count -ge 1) 'de momentopname noemt de taak PolicyConverter'
        Assert-Equal 0 @($snap | Where-Object { ([string] $_) -notmatch '\A[\x20-\x7e]+\z' }).Count 'de momentopname is ASCII'

        # Het beleid en het bewijs.
        Assert-Equal 'applied' $facts['setMode'] 'het beleid is gezet en teruggelezen (auditmodus)'
        Assert-Equal 'True' $facts['proofOk'] ('het bewijs slaagt: ' + $facts['proofCode'])
        Assert-True ($facts['proofCode'] -cmatch '\A(applied|repaired-(start-service|converter-task|service-restart|gpupdate))\z') ('de code van het bewijs: ' + $facts['proofCode'])
        Assert-Equal 'bestanden' $facts['proofVia'] ('de omzetting is gezien aan de omgezette bestanden (Appx, Exe, Msi en Script nieuwer dan het begin), niet aan een melding: ' + $facts['proofVia'])
        Assert-True ([int] $facts['proofSeconds'] -lt 200) ('het bewijs is begrensd in tijd (het gewone pad: 25 seconden wachten en de eerste stap van de ladder; de hele ladder duurt hoogstens ongeveer 5 minuten): ' + $facts['proofSeconds'])
        foreach ($step in $steps) { Assert-True ($step -match ' ok=(True|False) na [0-9]+ s: ') ('een stap heeft een uitkomst en een tijd: ' + $step) }
        Assert-True ($logLines.Count -ge 10) ('het logboek van de eerste start heeft de regels van het bewijs: ' + $logLines.Count)
        Assert-Equal 0 @($logLines | Where-Object { ([string] $_) -notmatch '\A[\x20-\x7e]+\z' }).Count 'het logboek is ASCII'
        Assert-Equal 0 @($logLines | Where-Object { ([string] $_) -notmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \[(INFO|WARN|ERROR)\] ' }).Count 'elke regel begint met een tijd en een niveau'
        Assert-True (@($logLines | Where-Object { $_ -match 'applocker: bewijs van de omzetting sinds ' }).Count -eq 1) 'het logboek begint het bewijs'
        Assert-True (@($logLines | Where-Object { $_ -match ('applocker: bewijs geleverd: ' + [regex]::Escape($facts['proofCode'])) }).Count -eq 1) 'en meldt de uitkomst met dezelfde code'
        Assert-True (@($logLines | Where-Object { $_ -match 'applocker: momentopname ' }).Count -ge 2) 'het logboek heeft momentopnamen'
        Assert-Equal 'applocker-not-applied' $facts['plainCode'] 'een controle zonder -Apply voor een begin in de toekomst: geen nieuwe omzetting'

        # De herstart van de service, met de taak PolicyConverter erachter.
        # Een omzetting van een gelijk gebleven beleid schrijft de bestanden niet opnieuw: de herstart van de service met de taak PolicyConverter erachter liet de bestanden staan [GEMETEN op de runner, run 51873055290],
        # dus een nieuwe omzetting na de herstart is hier geen eis en alleen een METING. Wel eisen we dat de bestanden van de eerste omzetting bewijs blijven (stillConverted) en dat de kanarie ze na de herstart als nieuw ziet
        # tegen het moment van zetten (artifactsState).
        Assert-Equal 'True' $facts['restartOk'] ('de herstelstap service-restart: ' + $facts['restartDetail'])
        # Het detail is niet vast: op de runner startte AppIDSvc na sc stop soms binnen 1,4 seconden zelf opnieuw (7036: stopped +0,3 s, running +1,4 s; run 51914535666), dan volgen Stop-Service -Force en sc start 1056.
        # Wat altijd klopt: een ander proces-id voor en na, en daarna de taak en gpupdate.
        Assert-True ($facts['restartDetail'] -match '\Aherstart uitgevoerd: pid ([0-9]+) -> ([0-9]+); ' -and $Matches[1] -ne $Matches[2] -and $facts['restartDetail'].Contains('; taak ok; gpupdate 0')) ('de herstart gaf een ander proces (proces-id voor en na) en de stap deed daarna de taak en gpupdate: ' + $facts['restartDetail'])
        Assert-Equal 'True' $facts['stillConverted'] 'na de herstart van de service zijn de bestanden van de eerste omzetting nog steeds bewijs (nieuwer dan het begin van stap 4)'
        Assert-Equal 'fresh' $facts['artifactsState'] ('de kanarie ziet de bestanden als nieuw tegen het moment van zetten (state\applocker.sha256): ' + $facts['artifactsDetail'])
        Assert-Equal 'True' $facts['policyCleared'] 'het beleid is leeggemaakt'
    }
    finally {
        if (Test-Path -LiteralPath $directory) { Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Write-TestSummary
