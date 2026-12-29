Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. Hij laat Update-Windows.ps1 ZOEKEN
# met de echte Windows Update Agent, zonder -Apply en met een sessie die het downloaden en installeren weigert: er wordt niets
# gedownload en niets geinstalleerd. Hij toetst dat het script een geldige resultaatregel geeft in de vorm die de orchestrator
# leest (een telling of een foutcode; Windows Update kan op een runner uit staan, dus een foutcode is ook een geldige uitkomst) en
# dat de instellingen van de diensten en de Store-autoupdate ongewijzigd zijn. Heeft de runner geen internet, dan slaat de toets
# zichzelf over en zegt dat. Wat hij meet, staat in de uitvoer (regels METING).
$updateScript = Join-Path (Get-ImageRoot) 'build\vm\Update-Windows.ps1'

function Test-InternetAccess {
    param([string] $HostName = 'www.microsoft.com', [int] $Port = 443, [int] $TimeoutMilliseconds = 5000)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $connect = $client.ConnectAsync($HostName, $Port)
        return ($connect.Wait($TimeoutMilliseconds) -and $client.Connected)
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

# De instellingen die het script in een plan niet mag veranderen: de starttypes van de diensten en de Store-autoupdate. De status
# (Running of Stopped) telt niet mee: Windows Update zelf start wuauserv als de zoekopdracht begint.
function Get-UpdateSettings {
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($name in 'wuauserv', 'bits', 'cryptsvc', 'usosvc') {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($null -eq $service) { [void] $parts.Add($name + '=afwezig') } else { [void] $parts.Add($name + '=' + [string] $service.StartType) }
    }
    $store = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' -Name 'AutoDownload' -ErrorAction SilentlyContinue
    if ($null -eq $store) { [void] $parts.Add('store=afwezig') } else { [void] $parts.Add('store=' + [string] $store.AutoDownload) }
    return ($parts -join ';')
}

Invoke-ImageTest -Name 'Live: Update-Windows zoekt zonder -Apply met de echte Windows Update Agent en geeft een geldige RISE-WU-regel, zonder te downloaden of te installeren' -Action {
    if (-not (Test-InternetAccess)) {
        'SKIP: de runner heeft geen internet (www.microsoft.com:443 is niet bereikbaar); de zoekopdracht van Windows Update is niet te meten.' | Out-Host
        return
    }
    $before = Get-UpdateSettings
    ('METING: instellingen voor de toets: ' + $before) | Out-Host

    # Een sessie die alleen mag zoeken: downloaden en installeren geven een fout, ook als het script ze per ongeluk zou aanroepen.
    $searchOnly = {
        $real = New-Object -ComObject Microsoft.Update.Session
        $guard = [pscustomobject]@{ ClientApplicationID = '' }
        Add-Member -InputObject $guard -MemberType ScriptMethod -Name CreateUpdateSearcher -Value { return $real.CreateUpdateSearcher() }.GetNewClosure()
        Add-Member -InputObject $guard -MemberType ScriptMethod -Name CreateUpdateDownloader -Value { throw 'live toets: downloaden is niet toegestaan' }
        Add-Member -InputObject $guard -MemberType ScriptMethod -Name CreateUpdateInstaller -Value { throw 'live toets: installeren is niet toegestaan' }
        return $guard
    }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $global:LASTEXITCODE = $null
    $lines = @(& $updateScript -Providers @{ NewSession = $searchOnly } | ForEach-Object { [string] $_ })
    $exit = $global:LASTEXITCODE
    $watch.Stop()
    foreach ($line in $lines) { ('METING: ' + $line) | Out-Host }
    ('METING: afsluitcode ' + $exit + ', ' + [int] $watch.Elapsed.TotalSeconds + ' seconden') | Out-Host

    Assert-True ($lines.Count -ge 3) 'het script geeft uitvoer'
    $verdict = $lines[$lines.Count - 2]
    Assert-Equal ('EXIT=' + $exit) $lines[$lines.Count - 1] 'de laatste regel is EXIT= met de afsluitcode'
    Assert-True ($verdict.Length -le 300) 'het resultaat is hoogstens 300 tekens'
    Assert-True ($verdict -cmatch '\A[\x20-\x7E]+\z') 'het resultaat is ASCII'
    Assert-Equal 1 @($lines | Where-Object { $_.StartsWith('RISE-WU ') }).Count 'precies een resultaatregel'
    if ($exit -eq 0) {
        Assert-True ($verdict -cmatch '\ARISE-WU \{"installed":0,"failed":0,"remaining":[0-9]+,"rebootRequired":(true|false)\}\z') ('een plan installeert niets: ' + $verdict)
    }
    else {
        Assert-Equal 1 $exit 'een fout geeft afsluitcode 1'
        Assert-True ($verdict -cmatch '\ARISE-WU \{"error":"[a-z0-9-]{1,48}"\}\z') ('een foutregel met een korte code: ' + $verdict)
        ('METING: de zoekopdracht gaf een fout; op een runner kan Windows Update uit staan: ' + $verdict) | Out-Host
    }
    Assert-True (@($lines | Where-Object { $_ -match '^(TE INSTALLEREN|OK: update|MISLUKT|Gedownload|GEINSTALLEERD)' }).Count -eq 0) 'er is niets gedownload of geinstalleerd'
    Assert-Equal $before (Get-UpdateSettings) 'de starttypes van de diensten en de Store-autoupdate zijn ongewijzigd'
}

Write-TestSummary
