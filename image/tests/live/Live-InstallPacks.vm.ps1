Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. Install-Packs.ps1 -Apply draait echt
# met het testpakket rise-testapp: de echte uitvoerder start install.ps1 in een eigen proces (csc bouwt testapp.exe), de echte
# inventaris legt de machine vooraf en achteraf vast en sfc /verifyonly draait echt. De eerste echte run op Azure stopte in dit pad
# met een omzettingsfout van een array naar een getal, wat de eenheidstests met een nep-uitvoerder niet zagen.
#
# Wat de runner zelf bepaalt (de toestand van de systeembestanden voor sfc, andere activiteit op de runner tijdens de inventaris)
# staat in regels METING en laat de toets niet mislukken. Een fout in de uitvoerder, in de afsluitcode of in de uitvoer van
# install.ps1 wel.
$imageRoot = Get-ImageRoot
$packsScript = Join-Path $imageRoot 'build\vm\Install-Packs.ps1'
$installDirectory = 'C:\Program Files\RISE Testapp'

Invoke-ImageTest -Name 'Live: Install-Packs.ps1 -Apply installeert rise-testapp met de echte uitvoerder, inventaris en sfc; de uitvoer van install.ps1 blijft zichtbaar en de afsluitcodes zijn getallen' -Action {
    $workspace = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-packs-' + [guid]::NewGuid().ToString('N'))
    $root = Join-Path $workspace 'RISE'
    $staging = Join-Path $workspace 'RISE-build'
    $collected = New-Object System.Collections.Generic.List[string]
    $errorText = ''
    try {
        New-Item -ItemType Directory -Path $root, (Join-Path $staging 'packs') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path $imageRoot 'packs\rise-testapp') -Destination (Join-Path $staging 'packs\rise-testapp') -Recurse
        Assert-True (Test-Path -LiteralPath (Join-Path $staging 'packs\rise-testapp\install.ps1') -PathType Leaf) 'install.ps1 van rise-testapp staat in de scratchmap'
        Assert-True (-not (Test-Path -LiteralPath $installDirectory)) 'de runner heeft de map van het testpakket nog niet'

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            # De uitvoer wordt tijdens het draaien verzameld, zodat de regels van voor een fout niet verloren gaan.
            & $packsScript -Apply -Packs @('rise-testapp') -Root $root -StagingRoot $staging -PackTimeoutMinutes 15 -SfcRetrySeconds 30 *>&1 |
                ForEach-Object { [void] $collected.Add([string] $_) }
        }
        catch {
            $errorText = [string] $_.Exception.Message
        }
        $watch.Stop()
        foreach ($line in $collected) { ('METING: ' + $line) | Out-Host }
        ('METING: Install-Packs.ps1 -Apply duurde ' + [int] $watch.Elapsed.TotalSeconds + ' seconden; fout: ' + $(if ($errorText) { $errorText } else { 'geen' })) | Out-Host

        # De fout van de eerste echte run, en elke vorm van een uitvoerder die geen getal teruggeeft.
        Assert-True ($errorText -notmatch 'Cannot convert|waarden terug|in plaats van een afsluitcode|geen afsluitcode') "de uitvoerder geeft een getal terug (fout: '$errorText')"
        Assert-True ($errorText -notmatch 'install\.ps1 van rise-testapp eindigde met exitcode') "install.ps1 van rise-testapp slaagt (fout: '$errorText')"

        $text = ($collected -join "`n")
        Assert-True ($text -match 'Inventaris vooraf vastgelegd\.') 'de inventaris vooraf is vastgelegd'
        Assert-True ($text -match '(?m)^  \| testapp\.exe is gemaakt in ') 'de uitvoer van install.ps1 staat in de uitvoer van de stap'
        Assert-True (Test-Path -LiteralPath (Join-Path $installDirectory 'testapp.exe') -PathType Leaf) 'install.ps1 heeft testapp.exe echt gebouwd'

        if ($errorText -eq '') {
            Assert-True ($text -match 'OK: pakket rise-testapp heeft alleen genoemde wijzigingen gedaan') 'de inventaris achteraf is vergeleken'
            Assert-True ($text -match 'OK: sfc /verifyonly vond geen schendingen\.') 'sfc is gedraaid en vond niets'
            Assert-True ($text -match 'RISE pakketten klaar\.') 'het script is klaar'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $staging 'packs'))) 'de pakketbestanden onder de bouwmap zijn verwijderd'
        }
        elseif ($errorText -match '^sfc /verifyonly (meldt schendingen|kon de systeembestanden niet controleren) \(exitcode \d+') {
            'METING: sfc gaf een afsluitcode anders dan 0; dat zegt iets over de systeembestanden van de runner, niet over de uitvoerder.' | Out-Host
            Assert-True ($text -match 'OK: pakket rise-testapp heeft alleen genoemde wijzigingen gedaan') 'de inventaris achteraf is wel vergeleken'
        }
        elseif ($errorText -match '^Pakket rise-testapp heeft wijzigingen gedaan die het niet noemt') {
            $messages = @($collected | Where-Object { $_.StartsWith('FOUT: ') })
            Assert-True ($messages.Count -ge 1) 'de melding noemt wat er veranderde'
            Assert-True (@($messages | Where-Object { $_ -match 'testapp' }).Count -eq 0) 'de ongenoemde wijziging gaat niet over het testpakket zelf'
            'METING: de runner veranderde tijdens de toets iets dat het pakket niet noemt (zie de regels FOUT hierboven); dat is activiteit van de runner.' | Out-Host
        }
        else {
            throw ("Install-Packs.ps1 -Apply mislukte op een onverwachte manier: '" + $errorText + "'")
        }
    }
    finally {
        foreach ($path in $installDirectory, $workspace) {
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

Write-TestSummary
