Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de VM. Alleen lezen: er verandert niets.
# Het meet of msedge.exe staat op het vaste pad van de platformapplicatie edge (RiseShell.cs, RiseVm.psm1 en
# RisePolicy.psm1 gebruiken hetzelfde pad), wie de eigenaar is en wie er schrijfrechten heeft, en of AppLocker-regels
# voor dat pad te bouwen zijn.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force -DisableNameChecking

Invoke-ImageTest -Name 'Live: msedge.exe staat op het vaste pad van de platformapplicatie edge' -Action {
    $platform = Get-RisePlatformApp -Id 'edge'
    Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' $platform.Path 'het vaste pad'
    $found = Test-Path -LiteralPath $platform.Path -PathType Leaf
    if (-not $found) {
        $registered = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe' -ErrorAction SilentlyContinue
        $where = '(geen App Paths-regel)'
        if ($null -ne $registered) { $where = [string] $registered.'(default)' }
        ('msedge.exe ontbreekt op het vaste pad; App Paths noemt: ' + $where) | Out-Host
    }
    Assert-True $found 'msedge.exe staat op het vaste pad'
    $item = Get-Item -LiteralPath $platform.Path
    ('msedge.exe: versie ' + $item.VersionInfo.ProductVersion + ', kenmerken ' + $item.Attributes) | Out-Host
    Assert-True (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) 'msedge.exe is geen symbolische koppeling'
    $resolved = Resolve-RiseProfileApps -Profile ('{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"]}' | ConvertFrom-Json) -Ceiling ('{"schemaVersion":1,"packs":[],"sites":["exam.example.nl"]}' | ConvertFrom-Json)
    Assert-True $resolved.Ok 'een profiel met alleen Edge is op te lossen zonder pakket'
    $status = Get-RisePlatformAppStatus -Profile ('{"schemaVersion":1,"profileId":"web","packs":[],"apps":["edge"],"sites":["exam.example.nl"]}' | ConvertFrom-Json)
    Assert-True (@($status)[0].Ok) 'de probe vindt Edge op het pad'
}

Invoke-ImageTest -Name 'Live: msedge.exe en de mappen erboven voldoen aan de eis voor beschermde paden (eigenaar, koppelingen en schrijfrechten voor gebruikers)' -Action {
    $path = (Get-RisePlatformApp -Id 'edge').Path
    $current = $path
    $root = Get-RiseProtectedRoot -Path $path
    $broad = 'S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-4', 'S-1-5-14', 'S-1-5-32-555'
    while ($true) {
        $info = Get-RisePathSecurity -Path $current
        $shown = @($info.Rules | Where-Object { $broad -contains $_.Sid } | ForEach-Object { $_.Sid + ':0x' + ('{0:X}' -f $_.Rights) + $(if ($_.InheritOnly) { '(IO)' } else { '' }) })
        ($current + ' | eigenaar ' + $info.Owner + ' | koppeling ' + $info.ReparsePoint + ' | ' + @($info.Rules).Count + ' regels, voor gebruikers: ' + ($shown -join ' ')) | Out-Host
        if ($current -ieq $root) { break }
        $current = [System.IO.Path]::GetDirectoryName($current)
    }
    $result = Test-RiseProtectedPath -Path $path
    if (-not $result.Ok) { ('problemen: ' + ($result.Problems -join '; ')) | Out-Host }
    Assert-True $result.Ok 'msedge.exe en elke map erboven tot Program Files (x86): geen koppeling, geen schrijfrechten voor gebruikers, een eigenaar die geen student kan zijn'
}

Invoke-ImageTest -Name 'Live: AppLocker-regels voor het pad van Edge zijn te bouwen (zonder toe te passen)' -Action {
    $policyRoot = Join-Path $imageRoot 'policy'
    $apps = @([pscustomobject]@{ Path = (Get-RisePlatformApp -Id 'edge').Path })
    $xml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps -AuditOnly
    Assert-True ($xml.Contains('msedge.exe')) 'het pad staat in de regels'
    Assert-True ($xml -notmatch 'EnforcementMode="Enabled"') 'de regels zijn alleen voor de toets in auditmodus gebouwd'
}

Write-TestSummary
