# Read-EntraJoinLog.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII), alleen lezen, nadat de Entra-join
# niet lukte: de nieuwste gebeurtenissen van de bron AADLoginForWindowsHandler (de extensie AADLoginForWindows) in het logboek Application.
# Dezelfde melding komt vaak vele keren terug; het script toont elke melding een keer, met het aantal. Elke regel is afgekapt en gemaskeerd
# (GUID's, SID's, profielmappen, e-mailadressen en tenantdomeinen); de pipeline maskeert daarna nog een keer. Het script gebruikt alleen cmdlets,
# gewone operators en [regex] (Constrained Language Mode). De laatste regel is
# RISE-ENTRA-LOG {"ok":true,"events":19,"distinct":2}
# De tests zetten $RiseEntraEvents (een lijst hashtables met Time, Id en Message) in plaats van het logboek te lezen.
$ErrorActionPreference = 'Continue'
$source = 'AADLoginForWindowsHandler'
$maxLines = 12
$maxLength = 230
$events = @()
$ok = 'true'

function Protect-Text {
    param([AllowNull()][string] $Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $t = [regex]::Replace($Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '(?i)\{?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\}?', '<id>')
    $t = [regex]::Replace($t, '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])', '<id>')
    $t = [regex]::Replace($t, '(?i)S-1-(?:5-21|12-1|5-5)(?:-[0-9]+)+', 'S-1-<sid>')
    $t = [regex]::Replace($t, '(?i)(\\Users\\)(?!(?:Public|Default|Default User|All Users)(?:\\|$|[\s"''<>|]))([^\\\s"''<>|]+)', '$1<user>')
    $t = [regex]::Replace($t, '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+', '<upn>')
    $t = [regex]::Replace($t, '(?i)[A-Za-z0-9-]+\.onmicrosoft\.com', '<tenant>.onmicrosoft.com')
    $t = [regex]::Replace($t, '[^\x20-\x7E]', '?')
    $t = [regex]::Replace($t, ' {2,}', ' ').Trim()
    if ($t.Length -gt $maxLength) { $t = $t.Substring(0, $maxLength - 3) + '...' }
    return $t
}

if (Test-Path variable:RiseEntraEvents) {
    $events = @($RiseEntraEvents)
}
else {
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = $source } -MaxEvents 100 -ErrorAction Stop | ForEach-Object {
                @{ Time = $_.TimeCreated; Id = $_.Id; Message = "$($_.Message)" }
            })
    }
    catch {
        # Geen gebeurtenis van deze bron is geen fout van het lezen.
        $events = @()
        if ("$($_.Exception.Message)" -notmatch 'No events were found') { $ok = 'false' }
    }
}

$order = @()
$count = @{}
$newest = @{}
$ids = @{}
foreach ($e in $events) {
    $text = Protect-Text -Text ([string] $e.Message)
    if (-not $count.ContainsKey($text)) {
        $count[$text] = 0
        $order += $text
        $newest[$text] = $e.Time
        $ids[$text] = [string] $e.Id
    }
    $count[$text] = $count[$text] + 1
}

$shown = 0
foreach ($text in $order) {
    if ($shown -ge $maxLines) { break }
    $when = 'onbekend'
    try { $when = ([datetime] $newest[$text]).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z' } catch { $when = 'onbekend' }
    Write-Output ('ENTRA-LOG ' + $when + ' id ' + $ids[$text] + ' x' + $count[$text] + ': ' + $text)
    $shown++
}
if ($order.Count -eq 0) {
    Write-Output ('ENTRA-LOG geen gebeurtenissen van ' + $source + ' in het logboek Application')
}
elseif ($order.Count -gt $shown) {
    Write-Output ('ENTRA-LOG nog ' + ($order.Count - $shown) + ' andere melding(en) niet getoond')
}
Write-Output ('RISE-ENTRA-LOG {"ok":' + $ok + ',"events":' + $events.Count + ',"distinct":' + $order.Count + '}')
