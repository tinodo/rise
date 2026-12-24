# Read-FirstBootFirewall.ps1 - leest wat de eerste start deed met de firewall (Run Command, SYSTEM, Windows PowerShell 5.1, alleen ASCII, alleen lezen, alleen cmdlets en
# gewone operators: het draait ook in Constrained Language Mode). De pipeline (image/build/FirstBootFirewall.Lib.ps1) draait het na de eerste start van elke test-VM, ook
# na een mislukte, zodat de samenvatting apart toont wat er met de firewall gebeurde. Bronnen, zoals image/payload/README.md ze beschrijft (apply-profile.ps1, stap 8: de firewall
# als transactie met een zelfcontrole als SYSTEM en terugdraaien bij een fout):
#   - C:\RISE\state\first-boot.json: result, failure (de reden: firewall-agent-unreachable, firewall-dns-unreachable, firewall-apply-failed, firewall-rollback-failed of een andere
#     code) en de stappen, met de stap apply-profile;
#   - C:\RISE\logs\apply-profile.log: de regel 'firewall: controle als SYSTEM: ...' is de zelfcontrole van de transactie (alleen als ze liep; het niveau ERROR betekent dat ze
#     mislukte), 'firewall toegepast: N regels' de geslaagde transactie en 'stap firewall mislukt: ...' de mislukte;
#   - C:\RISE\state\firewall-expected.json: apply-profile schrijft het pas als de firewall dicht is en de zelfcontrole slaagde;
#   - C:\RISE\state\firewall-before.wfw: de momentopname; blijft alleen staan als het terugdraaien zelf mislukte.
# De uitvoer is een paar ruwe regels (afgekapt en gemaskeerd) en als laatste regel
# RISE-FIREWALLSTART {"ok":true,"firstBoot":"found|missing|unreadable","result":"...","failure":"...","applyStatus":"...","applyCode":"...","failedStep":"...","failedCode":"...",
# "applyTime":"<yyyy-MM-ddTHH:mm:ssZ of leeg>","log":true,"selfCheck":"none|info|warn|error","applied":false,"stepFailed":false,"expected":false,"expectedRules":-1,"snapshot":false}
# met alleen codes ([a-z0-9-]), getallen, true of false en de tijd van de stap apply-profile (de pipeline leest daar de eindstand van de firewall vanaf: EndState.Lib.ps1).
# De tests zetten $RiseFirewallRoot (in plaats van C:\RISE).
$ErrorActionPreference = 'Continue'

$root = 'C:\RISE'
if (Test-Path variable:RiseFirewallRoot) { $root = [string] $RiseFirewallRoot }
$stateFile = Join-Path $root 'state\first-boot.json'
$logFile = Join-Path $root 'logs\apply-profile.log'
$expectedFile = Join-Path $root 'state\firewall-expected.json'
$snapshotFile = Join-Path $root 'state\firewall-before.wfw'

# Maskeert wat niet in een samenvatting van een publieke repository hoort (GUID's, SID's, profielmappen, e-mailadressen) en kort in.
function Get-Excerpt {
    param([AllowNull()][string] $Text, [int] $Max = 220)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = [regex]::Replace($Text, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# Een code voor de resultaatregel: alleen [a-z0-9-], anders 'onbekend', zodat de regel geldige JSON blijft.
function Get-Code {
    param([AllowNull()] $Value)
    $t = [string] $Value
    if ($t -match '^[a-z0-9-]{1,48}$') { return $t }
    if ($t.Length -eq 0) { return '' }
    return 'onbekend'
}

function Get-Bool {
    param([bool] $Value)
    if ($Value) { return 'true' }
    return 'false'
}

$firstBoot = 'missing'
$result = ''
$failure = ''
$attempts = ''
$pending = ''
$applyStatus = 'absent'
$applyCode = ''
$applyTime = ''
$failedStep = ''
$failedCode = ''
if (Test-Path -LiteralPath $stateFile) {
    try {
        $state = Get-Content -LiteralPath $stateFile -Raw -ErrorAction Stop | ConvertFrom-Json
        $firstBoot = 'found'
        $result = Get-Code $state.result
        $failure = Get-Code $state.failure
        $attempts = Get-Excerpt -Text ([string] $state.attempts) -Max 8
        $pending = Get-Excerpt -Text ([string] $state.pendingReboot) -Max 8
        foreach ($step in @($state.steps)) {
            if ([string] $step.name -eq 'apply-profile') {
                $applyStatus = Get-Code $step.status
                $applyCode = Get-Code $step.code
                # Windows PowerShell 5.1 laat de tijd een tekst; PowerShell 7 maakt er een [datetime] van (de tests draaien dit script ook daar): dan weer de tekst van de payload.
                if ($step.time -is [datetime]) { $applyTime = $step.time.ToUniversalTime().ToString('yyyy-MM-dd') + 'T' + $step.time.ToUniversalTime().ToString('HH:mm:ss') + 'Z' }
                else { $applyTime = Get-Excerpt -Text ([string] $step.time) -Max 30 }
            }
            if (([string] $step.status -eq 'failed') -and ($failedStep -eq '')) {
                $failedStep = Get-Code $step.name
                $failedCode = Get-Code $step.code
            }
        }
    }
    catch { $firstBoot = 'unreadable' }
}

$logFound = $false
$selfLine = ''
$selfLevel = 'none'
$appliedLine = ''
$failedLine = ''
$snapshotLine = ''
$tail = @()
if (Test-Path -LiteralPath $logFile) {
    $logFound = $true
    $lines = @(Get-Content -LiteralPath $logFile -Tail 600 -ErrorAction SilentlyContinue)
    foreach ($line in $lines) {
        $text = [string] $line
        $m = [regex]::Match($text, '\[(INFO|WARN|ERROR)\] firewall: controle als SYSTEM: ')
        if ($m.Success) {
            $selfLine = $text
            $selfLevel = $m.Groups[1].Value.ToLower()
        }
        if ($text -like '*firewall toegepast:*') { $appliedLine = $text }
        if ($text -like '*stap firewall mislukt:*') { $failedLine = $text }
        if ($text -like '*firewall: momentopname:*') { $snapshotLine = $text }
        if ($text -like '*firewall*') { $tail += $text }
    }
}

$expected = Test-Path -LiteralPath $expectedFile
$expectedRules = -1
if ($expected) {
    try { $expectedRules = @((Get-Content -LiteralPath $expectedFile -Raw -ErrorAction Stop | ConvertFrom-Json).rules).Count } catch { $expectedRules = -1 }
}
$snapshot = Test-Path -LiteralPath $snapshotFile

if ($firstBoot -eq 'found') {
    Write-Output ('EERSTE START result=' + $result + '; failure=' + $failure + '; attempts=' + $attempts + '; pendingReboot=' + $pending)
    Write-Output ('EERSTE START stap apply-profile=' + $applyStatus + ' (' + $applyCode + ') ' + $applyTime)
    if ($failedStep -ne '') { Write-Output ('EERSTE START eerste mislukte stap: ' + $failedStep + ' (' + $failedCode + ')') }
}
elseif ($firstBoot -eq 'missing') { Write-Output 'EERSTE START first-boot.json ontbreekt' }
else { Write-Output 'EERSTE START first-boot.json is niet te lezen als JSON' }
if (-not $logFound) { Write-Output 'LOGBOEK apply-profile.log bestaat niet' }
else {
    if ($selfLine -ne '') { Write-Output ('ZELFCONTROLE ' + (Get-Excerpt -Text $selfLine -Max 300)) }
    else { Write-Output 'ZELFCONTROLE geen regel met "firewall: controle als SYSTEM" in apply-profile.log' }
    if ($snapshotLine -ne '') { Write-Output ('TRANSACTIE ' + (Get-Excerpt -Text $snapshotLine -Max 200)) }
    if ($appliedLine -ne '') { Write-Output ('TRANSACTIE ' + (Get-Excerpt -Text $appliedLine -Max 200)) }
    if ($failedLine -ne '') { Write-Output ('TRANSACTIE ' + (Get-Excerpt -Text $failedLine -Max 350)) }
    $shown = @($tail | Select-Object -Last 6)
    foreach ($line in $shown) { Write-Output ('LOGBOEK ' + (Get-Excerpt -Text ([string] $line) -Max 200)) }
}
if ($expected) { Write-Output ('BESTAND state\firewall-expected.json bestaat (' + $expectedRules + ' regels)') } else { Write-Output 'BESTAND state\firewall-expected.json ontbreekt' }
if ($snapshot) { Write-Output 'BESTAND state\firewall-before.wfw bestaat (de momentopname staat nog: het terugdraaien mislukte, of de transactie liep nog)' } else { Write-Output 'BESTAND state\firewall-before.wfw ontbreekt' }

$json = '{"ok":true,"firstBoot":"' + $firstBoot + '","result":"' + $result + '","failure":"' + $failure + '","applyStatus":"' + $applyStatus + '","applyCode":"' + $applyCode + '","failedStep":"' + $failedStep + '","failedCode":"' + $failedCode + '"'
# De tijd van de stap alleen in de vorm die de payload schrijft (Format-RiseTime), anders leeg: de pipeline gebruikt hem als begin van een venster.
$applyStamp = ''
if ($applyTime -match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') { $applyStamp = $applyTime }
$json = $json + ',"applyTime":"' + $applyStamp + '"'
$json = $json + ',"log":' + (Get-Bool $logFound) + ',"selfCheck":"' + $selfLevel + '","applied":' + (Get-Bool ($appliedLine -ne '')) + ',"stepFailed":' + (Get-Bool ($failedLine -ne '')) + ',"expected":' + (Get-Bool $expected) + ',"expectedRules":' + $expectedRules + ',"snapshot":' + (Get-Bool $snapshot) + '}'
Write-Output ('RISE-FIREWALLSTART ' + $json)
exit 0
