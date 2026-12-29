Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1: de controle van de schrijfrechten op de platformpaden van de toegestane lijst (Test-RisePlatformPaths van RiseVm.psm1, Build-Policy.ps1 stap 4b
# en Run-PlatformAclMeasurement.ps1) met ECHTE NTFS-rechten.
# Deel 1 (eist): een tijdelijke boom die lijkt op WindowsAzure\GuestAgent_* krijgt met icacls echte rechten: alleen SYSTEM en Administrators is schoon; Users met Modify op de agentmap (overgenomen door het bestand erin),
# een recht alleen voor wat eronder komt (InheritOnly) op de map erboven en een recht voor Everyone op een ander bestand dat de regel dekt worden gevonden, en na het weghalen is de boom weer schoon. Dat bewijst dat
# de lezer van de rechten (Get-RisePathSecurity), de overerving en het oordeel samen kloppen met wat Windows doet. De boom staat onder C:\ en wordt aan het eind verwijderd.
# Deel 2 (METING, geen eis): de echte mappen C:\WindowsAzure en C:\Packages\Plugins van de runner met de echte patronen uit platform-signers.json, en het Run Command-script dat B5 op een VM draait (met de echte
# bronnen, op de runner): wat staat er, wie mag er schrijven, hoeveel agentmappen zijn er en hebben ze dezelfde rechten. De runner is Windows Server 2025 zonder het image: dit zegt niets over het image zelf.
# Niet gemeten: een Azure-VM met het image (Windows 11), wat een agent-update met de rechten van een nieuwe map doet, en of App Control de controle op schrijfbaarheid ook op de mappen boven het bestand toepast.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force -DisableNameChecking

$icacls = Join-Path $env:WINDIR 'System32\icacls.exe'

function Invoke-Icacls {
    param([string[]] $Arguments)
    $output = @(& $icacls @Arguments 2>&1 | ForEach-Object { [string] $_ })
    if ($LASTEXITCODE -ne 0) { throw ('icacls ' + ($Arguments -join ' ') + ' gaf ' + $LASTEXITCODE + ': ' + ($output -join ' | ')) }
}

# Alleen SYSTEM en Administrators, zonder overerving van boven (C:\ geeft Authenticated Users standaard rechten op nieuwe mappen).
function Set-AdminOnly {
    param([string] $Path)
    Invoke-Icacls -Arguments @($Path, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F')
}

function Get-Problems {
    param([string] $Pattern)
    $result = Test-RisePlatformPaths -Paths @([pscustomobject]@{ Id = 'live'; Pattern = $Pattern }) -OsDrive 'C:'
    $entry = @($result.Entries)[0]
    return [pscustomobject]@{ Result = $result; Entry = $entry; Violations = @($entry.Violations); Warnings = @($entry.Warnings) }
}

Invoke-ImageTest -Name 'Live: echte rechten op een tijdelijke boom: schoon met alleen SYSTEM en Administrators; Users met Modify, een recht alleen voor wat eronder komt en Everyone op een bestand worden gevonden; na het weghalen weer schoon' -Action {
    $base = 'C:\rise-acl-test-' + [guid]::NewGuid().ToString('N').Substring(0, 12)
    try {
        $azure = Join-Path $base 'WindowsAzure'
        $agent = Join-Path $azure 'GuestAgent_1'
        $nested = Join-Path $agent 'FindVolume'
        $sec = Join-Path $azure 'SecAgent'
        $logs = Join-Path $azure 'Logs'
        # Eerst de rechten op de bovenste map, dan de mappen en bestanden: ze erven alleen SYSTEM en Administrators. De eigenaar is Administrators (een beheerder die een map maakt, is anders zelf de eigenaar).
        New-Item -ItemType Directory -Path $base -Force | Out-Null
        Set-AdminOnly -Path $base
        foreach ($directory in $nested, $sec, $logs) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
        foreach ($file in (Join-Path $agent 'WaAppAgent.exe'), (Join-Path $nested 'FindVolume.exe'), (Join-Path $sec 'WaSecAgentProv.exe'), (Join-Path $sec 'notes.txt'), (Join-Path $logs 'agent.log')) { Set-Content -LiteralPath $file -Value 'x' -Encoding Ascii }
        Invoke-Icacls -Arguments @($base, '/setowner', '*S-1-5-32-544', '/T', '/C')
        $guestPattern = $azure + '\GuestAgent_*\*'
        $secPattern = $sec + '\WaSecAgentProv.exe'

        $clean = Get-Problems -Pattern $guestPattern
        ('METING: schone boom, GuestAgent_*: ' + $clean.Entry.Folders + ' mappen, ' + $clean.Entry.Files + ' bestanden, problemen: ' + ($clean.Violations -join '; ') + ', waarschuwingen: ' + ($clean.Warnings -join '; ')) | Out-Host
        Assert-Equal 0 $clean.Violations.Count ('een boom met alleen SYSTEM en Administrators is schoon: ' + ($clean.Violations -join '; '))
        Assert-True $clean.Result.Complete 'de controle is volledig'
        Assert-Equal 2 $clean.Entry.Files 'WaAppAgent.exe en FindVolume.exe'
        Assert-True ($clean.Entry.Folders -ge 4) 'de map van de test, WindowsAzure, de agentmap en de submap'
        $cleanSec = Get-Problems -Pattern $secPattern
        Assert-Equal 0 $cleanSec.Violations.Count ('ook voor SecAgent schoon: ' + ($cleanSec.Violations -join '; '))
        Assert-Equal 1 $cleanSec.Entry.Files 'alleen WaSecAgentProv.exe, niet notes.txt'

        # Users met Modify op de agentmap: de map en wat erin staat (overgenomen), niet de rest.
        Invoke-Icacls -Arguments @($agent, '/grant', '*S-1-5-32-545:(OI)(CI)M')
        $loose = Get-Problems -Pattern $guestPattern
        ('METING: Users met Modify op de agentmap: ' + ($loose.Violations -join '; ')) | Out-Host
        Assert-True ($loose.Violations -contains ('writable:Users:' + $agent)) 'Users kan schrijven in de agentmap'
        Assert-True ($loose.Violations -contains ('writable:Users:' + (Join-Path $agent 'WaAppAgent.exe'))) 'het bestand in de map heeft het recht overgenomen'
        Assert-True ($loose.Violations -contains ('writable:Users:' + $nested)) 'de submap ook'
        Assert-Equal 0 @((Get-Problems -Pattern $secPattern).Violations).Count 'SecAgent is niet geraakt'
        Invoke-Icacls -Arguments @($agent, '/remove:g', '*S-1-5-32-545', '/T')
        Assert-Equal 0 @((Get-Problems -Pattern $guestPattern).Violations).Count 'na het weghalen weer schoon'

        # Een recht alleen voor wat eronder komt, op WindowsAzure: een nieuwe agentmap erft het. De bestaande mappen krijgen het ook (icacls zet het door).
        Invoke-Icacls -Arguments @($azure, '/grant', '*S-1-5-32-545:(OI)(CI)(IO)M')
        $inherit = Get-Problems -Pattern $guestPattern
        ('METING: een recht voor Users alleen voor wat eronder komt, op WindowsAzure: ' + ($inherit.Violations -join '; ')) | Out-Host
        Assert-True ($inherit.Violations -contains ('inherit-writable:Users:' + $azure)) 'de InheritOnly-regel op WindowsAzure wordt gevonden'
        Assert-True ($inherit.Violations -contains ('writable:Users:' + $agent)) 'de bestaande agentmap heeft het overgenomen'
        Invoke-Icacls -Arguments @($azure, '/remove:g', '*S-1-5-32-545', '/T')
        Assert-Equal 0 @((Get-Problems -Pattern $guestPattern).Violations).Count 'na het weghalen weer schoon (alles eronder is meegegaan)'

        # Everyone op een ander bestand dat de regel dekt.
        Invoke-Icacls -Arguments @((Join-Path $nested 'FindVolume.exe'), '/grant', '*S-1-1-0:(M)')
        $file = Get-Problems -Pattern $guestPattern
        Assert-True ($file.Violations -contains ('writable:Everyone:' + (Join-Path $nested 'FindVolume.exe'))) ('Everyone kan het bestand schrijven: ' + ($file.Violations -join '; '))
        Assert-Equal 1 @($file.Violations).Count 'alleen dat bestand'
        # Een bestand waar de regel niet over gaat (Logs), met Users-rechten, telt niet.
        Invoke-Icacls -Arguments @($logs, '/grant', '*S-1-5-32-545:(OI)(CI)M')
        Assert-Equal 1 @((Get-Problems -Pattern $guestPattern).Violations).Count 'Logs raakt de regel niet'
        Assert-True (@((Get-Problems -Pattern $secPattern).Violations).Count -eq 0) 'ook SecAgent niet'

        # Een koppeling in de keten: niet gevolgd, een waarschuwing.
        $target = Join-Path $base 'doel'
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $target 'x.exe') -Value 'x' -Encoding Ascii
        $link = Join-Path $azure 'GuestAgent_2'
        & cmd.exe /c mklink /J $link $target 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $junction = Get-Problems -Pattern $guestPattern
            Assert-True ($junction.Warnings -contains ('reparse:' + $link)) ('een junction is een waarschuwing: ' + ($junction.Warnings -join '; '))
            Assert-True ($junction.Entry.Reparse -ge 1) 'de koppeling is geteld'
            Assert-Equal 2 $junction.Entry.Files 'de bestanden achter de koppeling worden niet gelezen'
        }
        else { 'METING: mklink /J mislukte op de runner; de koppeling is niet getest' | Out-Host }
    }
    finally {
        if (Test-Path -LiteralPath $base) {
            & cmd.exe /c rmdir (Join-Path (Join-Path $base 'WindowsAzure') 'GuestAgent_2') 2>&1 | Out-Null
            Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Invoke-ImageTest -Name 'Live (METING): de echte mappen WindowsAzure en Packages\Plugins van de runner met de patronen uit platform-signers.json, en het Run Command-script van de pipeline met de echte bronnen' -Action {
    $paths = @(Get-RiseAppControlPlatformPaths -Path (Join-Path $imageRoot 'policy\appcontrol\platform-signers.json'))
    Assert-Equal 8 $paths.Count 'de acht pad-regels'
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Test-RisePlatformPaths -Paths $paths
    $watch.Stop()
    ('METING: Test-RisePlatformPaths op de runner duurde ' + [int] $watch.Elapsed.TotalMilliseconds + ' ms; Ok=' + $result.Ok + ' volledig=' + $result.Complete) | Out-Host
    Assert-Equal $paths.Count @($result.Entries).Count 'een uitkomst per patroon'
    foreach ($entry in $result.Entries) {
        ('METING: ' + $entry.Pattern + ': ' + $entry.Folders + ' mappen, ' + $entry.Files + ' bestanden, ' + $entry.Reparse + ' koppelingen, volledig ' + $entry.Complete + ', problemen ' + @($entry.Violations).Count + ', waarschuwingen ' + @($entry.Warnings).Count) | Out-Host
        foreach ($problem in @($entry.Violations | Select-Object -First 10)) { ('METING:   ' + $problem) | Out-Host }
        foreach ($warning in @($entry.Warnings | Select-Object -First 5)) { ('METING:   waarschuwing ' + $warning) | Out-Host }
    }

    $resultFile = Join-Path ([IO.Path]::GetTempPath()) ('rise-platformacl-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $RisePlatformPatterns = @($paths | ForEach-Object { $_.Pattern })
        $RisePlatformAclModule = Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1'
        $RisePlatformAclResult = $resultFile
        $output = @(& (Join-Path $imageRoot 'build\runcommand\Run-PlatformAclMeasurement.ps1'))
        $output | Out-Host
        $last = [string] $output[$output.Count - 1]
        Assert-True ($last -match '^RISE-PLATFORMACL \{"ok":true,"action":"platform-acl"') "de kopregel: $last"
        $header = ($last -replace '^RISE-PLATFORMACL ', '') | ConvertFrom-Json
        Assert-Equal $paths.Count $header.patterns 'een patroon per pad-regel in de kopregel'
        Assert-True (Test-Path -LiteralPath $resultFile) 'het resultaatbestand'
        $text = [IO.File]::ReadAllText($resultFile)
        Assert-Equal $header.length $text.Length 'de lengte in de kopregel'
        Assert-Equal $header.sha256 ((Get-FileHash -LiteralPath $resultFile -Algorithm SHA256).Hash.ToLowerInvariant()) 'de SHA-256 in de kopregel'
        foreach ($line in @($text -split '~NL~')) { ('METING: ' + $line) | Out-Host }
    }
    finally { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }
}

Write-TestSummary
