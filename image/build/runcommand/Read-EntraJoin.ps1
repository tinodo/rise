# Read-EntraJoin.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1, alleen ASCII): leest alleen of de VM bij Entra
# is aangemeld, met dsregcmd /status. Het script meldt alleen AzureAdJoined en DomainJoined (YES, NO of onbekend), geen andere regel en geen
# ID's. De extensie AADLoginForWindows meldt provisioningState Succeeded ook als de join mislukte; dit is de echte staat. Het script gebruikt
# alleen cmdlets, gewone operators en [regex] (Constrained Language Mode: een script dat Run Command meegeeft valt daarin zodra
# applicatiecontrole gehandhaafd wordt). De laatste regel is
# RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}
# De tests zetten $RiseEntraDsreg (de regels van dsregcmd) in plaats van het programma uit te voeren.
$ErrorActionPreference = 'Continue'
$azure = 'onbekend'
$domain = 'onbekend'
$lines = @()
if (Test-Path variable:RiseEntraDsreg) {
    $lines = @($RiseEntraDsreg | ForEach-Object { "$_" })
}
else {
    try { $lines = @(& dsregcmd.exe /status 2>&1 | ForEach-Object { "$_" }) } catch { $lines = @() }
}
foreach ($line in $lines) {
    $m = [regex]::Match($line, '^\s*AzureAdJoined\s*:\s*(\S+)')
    if ($m.Success) {
        if ($m.Groups[1].Value -ieq 'YES') { $azure = 'YES' } elseif ($m.Groups[1].Value -ieq 'NO') { $azure = 'NO' }
    }
    $m = [regex]::Match($line, '^\s*DomainJoined\s*:\s*(\S+)')
    if ($m.Success) {
        if ($m.Groups[1].Value -ieq 'YES') { $domain = 'YES' } elseif ($m.Groups[1].Value -ieq 'NO') { $domain = 'NO' }
    }
}
Write-Output ('RISE-ENTRA {"azureAdJoined":"' + $azure + '","domainJoined":"' + $domain + '"}')
