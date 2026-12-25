Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de statische controle van de aanvalstest (Get-RiseAppLockerDecisions in RiseVm.psm1, die Test-AppLockerPolicy
# aanroept) met de SID van een ECHT lokaal studentenaccount en een beleid van Get-RiseAppLockerXml. Er is geen aanmelding en er wordt geen beleid gezet: Test-AppLockerPolicy leest een beleidsbestand.
#
# Wat hij eist: -User neemt de SID van het account (Learn: -User neemt een SID) en geeft hetzelfde oordeel als de accountnaam; cmd.exe is voor de student geweigerd, hostname.exe is toegestaan,
# een kopie van hostname.exe in een gewone map is geweigerd, een .bat, .vbs, .js en .msi worden ook beoordeeld; een bestand dat niet bestaat en een bestandssoort die AppLocker niet kent geven
# een fout bij dat bestand en niet bij de rest; het beleidsbestand is daarna opgeruimd. Wat hij alleen meldt (METING): het oordeel voor een .dll (de DLL-verzameling staat niet aan), de
# regel per oordeel en hoe lang de controle duurt. Niet gemeten op de runner: de VM met het image en het echte effectieve beleid daar.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force -DisableNameChecking
$policyRoot = Join-Path $imageRoot 'policy'

Invoke-ImageTest -Name 'Live: Test-AppLockerPolicy met de SID van een echt lokaal studentenaccount (de statische controle van acceptance.ps1)' -Action {
    $work = New-TestWorkspace
    $userName = 'risestat' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $created = $false
    try {
        $accountSecret = 'Rs-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + 'Z9!'
        [void] (New-LocalUser -Name $userName -Password (ConvertTo-SecureString -String $accountSecret -AsPlainText -Force) -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'RISE live test (tijdelijk)')
        $created = $true
        Add-LocalGroupMember -SID 'S-1-5-32-545' -Member $userName
        $sid = (Get-LocalUser -Name $userName).SID.Value
        $accountName = $env:COMPUTERNAME + '\' + $userName

        $samples = Join-Path $work 'samples'
        New-Item -ItemType Directory -Path $samples -Force | Out-Null
        foreach ($name in 'a.bat', 'a.vbs', 'a.js', 'a.msi', 'a.dll', 'a.txt') { [IO.File]::WriteAllText((Join-Path $samples $name), 'x') }
        Copy-Item -LiteralPath (Join-Path $env:WINDIR 'System32\hostname.exe') -Destination (Join-Path $samples 'copy-hostname.exe') -Force
        $xml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @([pscustomobject]@{ Path = 'C:\Program Files\RISE Testapp\testapp.exe' }) -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -ShellHash ('a' * 64)
        Assert-True (Test-RiseAppLockerXmlHasRules -Xml $xml) 'het beleid van RISE heeft regels'
        ('METING: beleid: ' + (Get-RiseAppLockerPolicyText -Xml $xml)) | Out-Host

        $cmd = Join-Path $env:WINDIR 'System32\cmd.exe'
        $hostname = Join-Path $env:WINDIR 'System32\hostname.exe'
        $paths = @($cmd, $hostname, (Join-Path $samples 'copy-hostname.exe'), (Join-Path $samples 'a.bat'), (Join-Path $samples 'a.vbs'), (Join-Path $samples 'a.js'), (Join-Path $samples 'a.msi'),
            (Join-Path $samples 'a.dll'), (Join-Path $samples 'a.txt'), (Join-Path $samples 'bestaat-niet.exe'), $cmd)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $answers = @(Get-RiseAppLockerDecisions -Xml $xml -Paths $paths -UserSid $sid -Work (Join-Path $work 'werk'))
        ('METING: duur van de statische controle voor ' + $answers.Count + ' bestanden: ' + [int] $watch.Elapsed.TotalMilliseconds + ' ms') | Out-Host
        Assert-Equal 10 $answers.Count 'elk bestand een keer (het dubbele pad vervalt)'
        $byName = @{}
        foreach ($answer in $answers) { $byName[[IO.Path]::GetFileName($answer.Path)] = $answer }
        foreach ($answer in $answers) { ('METING: ' + [IO.Path]::GetFileName($answer.Path) + ' | ' + $answer.Decision + ' | ' + $answer.Rule + ' | ' + $answer.Error) | Out-Host }

        Assert-True (@('Denied', 'DeniedByDefault') -contains $byName['cmd.exe'].Decision) ('cmd.exe is voor de student geweigerd: ' + $byName['cmd.exe'].Decision + ' ' + $byName['cmd.exe'].Error)
        Assert-Equal 'Allowed' $byName['hostname.exe'].Decision 'hostname.exe is toegestaan (een regel voor Windows)'
        Assert-True ($byName['hostname.exe'].Rule.Length -gt 0) 'met de regel erbij'
        Assert-True (@('Denied', 'DeniedByDefault') -contains $byName['copy-hostname.exe'].Decision) 'een kopie van een Microsoft-programma in een gewone map is geweigerd'
        foreach ($name in 'a.bat', 'a.vbs', 'a.js', 'a.msi') { Assert-True (@('Denied', 'DeniedByDefault') -contains $byName[$name].Decision) ($name + ' wordt beoordeeld (script of msi) en is geweigerd voor de student: ' + $byName[$name].Decision + ' ' + $byName[$name].Error) }
        Assert-True ($byName['a.txt'].Error.Length -gt 0 -and $byName['a.txt'].Decision -eq '') 'een bestandssoort die AppLocker niet kent: een fout bij dat bestand'
        Assert-True ($byName['bestaat-niet.exe'].Error.Length -gt 0 -and $byName['bestaat-niet.exe'].Decision -eq '') 'een bestand dat er niet is: een fout bij dat bestand'
        Assert-True ($byName['a.dll'].Error -eq '') 'een .dll krijgt een oordeel zonder fout (de DLL-verzameling staat niet aan)'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $work 'werk\effective-applocker.xml'))) 'het beleidsbestand is opgeruimd'

        # De SID en de accountnaam geven hetzelfde oordeel.
        $policyFile = Join-Path $work 'policy.xml'
        [IO.File]::WriteAllText($policyFile, $xml, (New-Object System.Text.UTF8Encoding($false)))
        $bySid = @(Invoke-RiseAppLockerTest -XmlPath $policyFile -Path @($cmd, $hostname) -UserSid $sid)
        $byAccount = @(Invoke-RiseAppLockerTest -XmlPath $policyFile -Path @($cmd, $hostname) -UserSid $accountName)
        Assert-Equal (($bySid | ForEach-Object { $_.Decision }) -join ',') (($byAccount | ForEach-Object { $_.Decision }) -join ',') 'dezelfde oordelen met de SID en met de accountnaam'
        $direct = @(Test-AppLockerPolicy -XmlPolicy $policyFile -Path $cmd -User $accountName)
        Assert-Equal $bySid[0].Decision ([string] $direct[0].PolicyDecision) 'de SID en de accountnaam geven hetzelfde oordeel voor cmd.exe'
    }
    finally {
        if ($created) { Remove-LocalUser -Name $userName -ErrorAction SilentlyContinue }
        Remove-TestWorkspace -Path $work
    }
    Assert-True ($null -eq (Get-LocalUser -Name $userName -ErrorAction SilentlyContinue)) 'het tijdelijke account is verwijderd'
}

Write-TestSummary
