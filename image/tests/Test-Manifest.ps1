Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$scriptPath = Join-Path (Get-ImageRoot) 'build\New-ImageManifest.ps1'
. (Join-Path (Get-ImageRoot) 'build\ImageManifest.Lib.ps1')

$sha = ('e' * 40)
$time = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

# Een kindproces met stderr-uitvoer mag de test niet stoppen: PowerShell maakt van stderr een fout zodra de
# foutvoorkeur Stop is.
function Invoke-ChildPwsh {
    param([Parameter(Mandatory)] [string[]] $Arguments)

    $pwshPath = (Get-Process -Id $PID).Path
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $pwshPath -NoProfile @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Write-RepoFile {
    param([string] $Root, [string] $Relative, [string] $Content)
    $path = Join-Path $Root ($Relative -replace '/', '\')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllBytes($path, [Text.Encoding]::UTF8.GetBytes($Content))
}

# Een kleine nagemaakte repository met alles wat het manifest kent en een paar dingen die het moet negeren.
function New-FakeRepository {
    param([string] $Root)

    Write-RepoFile $Root 'image/payload/probe.ps1' "probe`n"
    Write-RepoFile $Root 'image/payload/scripts/first-boot.ps1' "first`n"
    Write-RepoFile $Root 'image/payload/scripts/register-host.ps1' "register`n"
    Write-RepoFile $Root 'image/payload/scripts/notitie.txt' "geen script`n"
    Write-RepoFile $Root 'image/payload/scripts/lib/RiseVm.psm1' "vm`n"
    Write-RepoFile $Root 'image/payload/scripts/lib/RisePolicy.psm1' "policy`n"
    Write-RepoFile $Root 'image/payload/src/RiseLaunchHelper.cs' "class H {}`n"
    Write-RepoFile $Root 'image/payload/src/notitie.txt' "geen bron`n"
    Write-RepoFile $Root 'image/payload/shell/Program.cs' "class P {}`n"
    Write-RepoFile $Root 'image/payload/shell/Ui/Bar.cs' "class Bar {}`n"
    Write-RepoFile $Root 'image/policy/applocker/base.xml' "<a/>`n"
    Write-RepoFile $Root 'image/policy/appcontrol/RiseAppControlPolicy.psm1' "generator`n"
    Write-RepoFile $Root 'image/policy/appcontrol/README.md' "uitleg`n"
    Write-RepoFile $Root 'image/policy/firewall/base.json' "{}`n"
    Write-RepoFile $Root 'image/policy/public-guids.txt' "# lijst`n"
    Write-RepoFile $Root 'image/build/vm/Install-Payload.ps1' "payload`n"
    Write-RepoFile $Root 'image/build/vm/Install-Packs.ps1' "packs`n"
    Write-RepoFile $Root 'image/build/vm/Inventory.ps1' "inventory`n"
    Write-RepoFile $Root 'image/packs/rise-one/pack.json' "{}`n"
    Write-RepoFile $Root 'image/packs/rise-one/install.ps1' "install`n"
    Write-RepoFile $Root 'image/packs/rise-one/files/Tool.cs' "tool`n"
    Write-RepoFile $Root 'image/packs/rise-two/pack.json' "{}`n"
    Write-RepoFile $Root 'image/tools/Test-Pack.ps1' "tool`n"
}

Invoke-ImageTest -Name 'Manifest: de bestanden komen op de doelpaden van image/README.md en de rest blijft erbuiten' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        $manifest = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time
        $map = @{}
        foreach ($file in $manifest.Files) { $map["$($file.source) $($file.class)"] = $file.target }
        $expected = [ordered]@{
            'image/payload/probe.ps1 runtime' = 'C:\RISE\probe.ps1'
            'image/payload/scripts/first-boot.ps1 runtime' = 'C:\RISE\bin\first-boot.ps1'
            'image/payload/scripts/register-host.ps1 runtime' = 'C:\RISE\bin\register-host.ps1'
            'image/payload/scripts/lib/RiseVm.psm1 runtime' = 'C:\RISE\bin\lib\RiseVm.psm1'
            'image/payload/scripts/lib/RisePolicy.psm1 runtime' = 'C:\RISE\bin\lib\RisePolicy.psm1'
            'image/payload/src/RiseLaunchHelper.cs runtime' = 'C:\RISE\bin\src\RiseLaunchHelper.cs'
            'image/payload/shell/Program.cs build' = 'C:\RISE-build\shell\Program.cs'
            'image/payload/shell/Ui/Bar.cs build' = 'C:\RISE-build\shell\Ui\Bar.cs'
            'image/policy/applocker/base.xml build' = 'C:\RISE-build\policy\applocker\base.xml'
            'image/policy/appcontrol/RiseAppControlPolicy.psm1 build' = 'C:\RISE-build\policy\appcontrol\RiseAppControlPolicy.psm1'
            'image/policy/firewall/base.json build' = 'C:\RISE-build\policy\firewall\base.json'
            'image/build/vm/Install-Packs.ps1 build' = 'C:\RISE-build\vm\Install-Packs.ps1'
            'image/build/vm/Inventory.ps1 build' = 'C:\RISE-build\vm\Inventory.ps1'
            'image/packs/rise-one/pack.json build' = 'C:\RISE-build\packs\rise-one\pack.json'
            'image/packs/rise-one/pack.json runtime' = 'C:\RISE\packs\rise-one\pack.json'
            'image/packs/rise-one/install.ps1 build' = 'C:\RISE-build\packs\rise-one\install.ps1'
            'image/packs/rise-one/files/Tool.cs build' = 'C:\RISE-build\packs\rise-one\files\Tool.cs'
        }
        Assert-Equal $expected.Count $manifest.Files.Count 'het aantal bestanden'
        foreach ($key in $expected.Keys) {
            Assert-True ($map.ContainsKey($key)) "$key staat in het manifest"
            Assert-Equal $expected[$key] $map[$key] "doelpad van $key"
        }
        $sources = @($manifest.Files | ForEach-Object { $_.source })
        Assert-True ($sources -notcontains 'image/payload/scripts/notitie.txt') 'alleen scripts uit scripts\'
        Assert-True ($sources -notcontains 'image/payload/src/notitie.txt') 'van src alleen de bronbestanden (.cs) van de hulp-exe'
        Assert-True ($sources -notcontains 'image/policy/public-guids.txt') 'van het beleid alleen .json, .xml en de modules'
        Assert-True ($sources -notcontains 'image/policy/appcontrol/README.md') 'uitleg blijft erbuiten'
        Assert-True ($sources -notcontains 'image/build/vm/Install-Payload.ps1') 'Install-Payload.ps1 komt via een eigen stap'
        Assert-True (@($sources | Where-Object { $_ -like 'image/packs/rise-two/*' }).Count -eq 0) 'alleen de pakketten uit de configuratie'
        Assert-True (@($sources | Where-Object { $_ -like 'image/tools/*' }).Count -eq 0) 'hulpmiddelen van de repository blijven erbuiten'
        foreach ($file in $manifest.Files) {
            Assert-True ($file.target -match '^C:\\RISE(-build)?\\') "doel onder C:\RISE of C:\RISE-build: $($file.target)"
            Assert-Equal ($(if ($file.target -like 'C:\RISE-build\*') { 'build' } else { 'runtime' })) $file.class "class bij $($file.target)"
        }
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: de SHA-256 is die van de inhoud met LF, ook als de werkmap CRLF heeft' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        Write-RepoFile $root 'image/payload/scripts/crlf.ps1' "regel een`r`nregel twee`r`n"
        Write-RepoFile $root 'image/payload/scripts/lf.ps1' "regel een`nregel twee`n"
        $manifest = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time
        $crlf = @($manifest.Files | Where-Object { $_.source -like '*crlf.ps1' })[0].sha256
        $lf = @($manifest.Files | Where-Object { $_.source -like '*/lf.ps1' })[0].sha256
        Assert-Equal $lf $crlf 'CRLF en LF geven dezelfde SHA-256'
        $expected = (Get-FileHash -InputStream ([IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes("regel een`nregel twee`n"))) -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal $expected $lf 'en dat is de SHA-256 van de tekst met LF'
        foreach ($file in $manifest.Files) {
            $path = Join-Path $root ($file.source -replace '/', '\')
            $bytes = [IO.File]::ReadAllBytes($path)
            $normalized = [Text.Encoding]::Latin1.GetBytes([Text.Encoding]::Latin1.GetString($bytes).Replace("`r`n", "`n"))
            $hash = (Get-FileHash -InputStream ([IO.MemoryStream]::new($normalized)) -Algorithm SHA256).Hash.ToLowerInvariant()
            Assert-Equal $hash $file.sha256 "SHA-256 van $($file.source)"
        }
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: dezelfde invoer geeft dezelfde uitvoer, gesorteerd, met LF en zonder BOM' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        $first = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time
        $second = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time
        Assert-True ($first.Json -ceq $second.Json) 'twee keer dezelfde tekst'
        $later = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time.AddMinutes(5)
        Assert-True ($later.Json -cne $first.Json) 'de tijd van aanmaken staat in het manifest'
        Assert-True ($later.Json.Replace('2026-12-21T20:05:00Z', '2026-12-21T20:00:00Z') -ceq $first.Json) 'en is het enige verschil'
        Assert-True ($first.Json -notmatch "`r") 'alleen LF als regeleinde'
        Assert-True ($first.Json.EndsWith("}`n")) 'een regeleinde aan het eind'
        $sorted = @($first.Files | ForEach-Object { $_.source + "`n" + $_.target })
        $copy = @($sorted)
        [array]::Sort($copy, [StringComparer]::Ordinal)
        Assert-Equal ($copy -join '|') ($sorted -join '|') 'gesorteerd op source en dan target, ordinaal'
        $otherOrder = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time
        Assert-True ($otherOrder.Json -ceq $first.Json) 'de volgorde van aanmaken maakt geen verschil'
        $check = Test-ImageManifest -Json $first.Json -RepositoryRoot $root
        Assert-True $check.Valid "het manifest volgt het schema en de hashes kloppen: $($check.Problems -join '; ')"
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: de controle weigert een slecht manifest' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        $good = (New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time).Json
        $object = $good | ConvertFrom-Json
        $swapped = @($object.files)
        $first = $swapped[0]
        $swapped[0] = $swapped[1]
        $swapped[1] = $first
        $object.files = $swapped
        $unsorted = $object | ConvertTo-Json -Depth 6
        Assert-True (-not (Test-ImageManifest -Json $unsorted).Valid) 'een ongesorteerd manifest'
        $badTarget = $good.Replace('C:\\RISE\\probe.ps1', 'C:\\Windows\\probe.ps1')
        Assert-True (-not (Test-ImageManifest -Json $badTarget).Valid) 'een doelpad buiten C:\RISE'
        $traversal = $good.Replace('C:\\RISE\\probe.ps1', 'C:\\RISE\\..\\probe.ps1')
        Assert-True (-not (Test-ImageManifest -Json $traversal).Valid) 'een doelpad met ..'
        $badSource = $good.Replace('image/payload/probe.ps1', '../probe.ps1')
        Assert-True (-not (Test-ImageManifest -Json $badSource).Valid) 'een bronpad met ..'
        $badHash = $good -replace '"sha256": "[0-9a-f]{64}"', ('"sha256": "' + ('0' * 64) + '"')
        Assert-True (Test-ImageManifest -Json $badHash).Valid 'zonder repository is de hash niet te controleren'
        Assert-True (-not (Test-ImageManifest -Json $badHash -RepositoryRoot $root).Valid) 'met repository klopt de SHA-256 niet'
        Assert-True (-not (Test-ImageManifest -Json ($good -replace '"commit": "[0-9a-f]{40}"', '"commit": "main"')).Valid) 'een branchnaam is geen commit'
        Assert-True (-not (Test-ImageManifest -Json ($good -replace '"class": "build"', '"class": "andere"')).Valid) 'een onbekende class'
        Assert-True (-not (Test-ImageManifest -Json '{ "schemaVersion": 1 }').Valid) 'een onvolledig manifest'
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: namen die niet in een URL passen, te grote bestanden, ontbrekende pakketten en slechte invoer worden geweigerd' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        Write-RepoFile $root 'image/payload/scripts/met spatie.ps1' "x`n"
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time } 'past niet in een URL' 'een naam met een spatie'
        Remove-Item -LiteralPath (Join-Path $root 'image\payload\scripts\met spatie.ps1')
        Write-RepoFile $root 'image/payload/scripts/groot.ps1' ('x' * (1MB + 10))
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time } 'te groot' 'een bestand van meer dan 1 MB'
        Remove-Item -LiteralPath (Join-Path $root 'image\payload\scripts\groot.ps1')
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-niet') -GeneratedUtc $time } 'geen bestanden' 'een pakket zonder map'
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('Rise Een') -GeneratedUtc $time } 'Ongeldige pakketnaam' 'een ongeldige pakketnaam'
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha 'main' -GeneratedUtc $time } 'commit-SHA' 'een branchnaam in plaats van een commit'
        $empty = New-TestWorkspace
        try {
            $manifest = New-ImageManifest -RepositoryRoot $empty -CommitSha $sha -GeneratedUtc $time
            Assert-Equal 0 @($manifest.Files).Count 'een lege repository geeft een leeg manifest'
            Assert-True (Test-ImageManifest -Json $manifest.Json).Valid 'en dat is een geldig manifest'
        }
        finally {
            Remove-TestWorkspace -Path $empty
        }
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: alleen tekst; een binair bestand laat het manifest falen' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        $manifest = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time
        Assert-True (Test-ImageManifest -Json $manifest.Json -RepositoryRoot $root).Valid 'tekst is geen probleem'
        Assert-True (Test-ManifestTextBytes -Bytes ([Text.Encoding]::UTF8.GetBytes("regel een`r`nregel twee`n"))) 'CRLF en LF zijn tekst'
        Assert-True (Test-ManifestTextBytes -Bytes ([byte[]] @(0xEF, 0xBB, 0xBF, 0x61))) 'UTF-8 met BOM is tekst'
        Assert-True (Test-ManifestTextBytes -Bytes ([byte[]] @())) 'een leeg bestand is tekst'
        $path = Join-Path $root 'image\payload\shell\Logo.dat'
        foreach ($case in @(
                @{ Label = 'een NUL-byte'; Bytes = [byte[]] @(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00) },
                @{ Label = 'UTF-16'; Bytes = [Text.Encoding]::Unicode.GetBytes("tekst`r`n") },
                @{ Label = 'bytes die geen UTF-8 zijn'; Bytes = [byte[]] @(0x61, 0xFF, 0xFE, 0x62, 0x0D, 0x0A) })) {
            [IO.File]::WriteAllBytes($path, $case.Bytes)
            Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time } 'geen tekst.*Logo\.dat.*alleen tekst' "het manifest weigert $($case.Label)"
            Assert-True (-not (Test-ManifestTextBytes -Bytes $case.Bytes)) "de controle herkent $($case.Label)"
        }
        # Ook een manifest dat al bestaat, controleert dat de bron nog tekst is.
        Remove-Item -LiteralPath $path
        $before = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time
        Write-RepoFile $root 'image/payload/scripts/first-boot.ps1' "first`n"
        [IO.File]::WriteAllBytes((Join-Path $root 'image\payload\scripts\first-boot.ps1'), [byte[]] @(0x00, 0x01, 0x02))
        $check = Test-ImageManifest -Json $before.Json -RepositoryRoot $root
        Assert-True (-not $check.Valid -and ($check.Problems -join ' ') -match 'geen tekst: image/payload/scripts/first-boot\.ps1') 'Test-ImageManifest meldt een bronbestand dat geen tekst meer is'
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: het script schrijft het bestand en meldt aantal en SHA-256' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        $output = Join-Path $root 'manifest.json'
        $run = Invoke-ChildPwsh -Arguments @('-File', $scriptPath, '-RepositoryRoot', $root, '-CommitSha', $sha, '-OutputPath', $output, '-Packs', 'rise-one', '-GeneratedUtc', '2026-12-21T20:00:00Z')
        Assert-Equal 0 $run.ExitCode 'het script slaagt'
        $line = $run.Output
        $bytes = [IO.File]::ReadAllBytes($output)
        Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB)) 'geen BOM'
        $hash = (Get-FileHash -LiteralPath $output -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ((@($line) -join ' ') -match "sha256 $hash") 'de gemelde SHA-256 is die van het bestand'
        Assert-True ((@($line) -join ' ') -match 'Manifest: 17 bestanden') 'het aantal bestanden'
        $expected = (New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time).Json
        Assert-True ([Text.Encoding]::UTF8.GetString($bytes) -ceq $expected) 'dezelfde inhoud als de functie'
        $none = Invoke-ChildPwsh -Arguments @('-File', $scriptPath, '-RepositoryRoot', $root)
        Assert-True ($none.ExitCode -ne 0) 'zonder commit en uitvoerpad een fout'
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Invoke-ImageTest -Name 'Manifest: de repository zelf geeft een geldig manifest met bestanden die bestaan' -Action {
    $root = Get-RepositoryRoot
    $manifest = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-testapp') -GeneratedUtc $time
    $check = Test-ImageManifest -Json $manifest.Json -RepositoryRoot $root
    Assert-True $check.Valid "geldig: $($check.Problems -join '; ')"
    $targets = @($manifest.Files | ForEach-Object { $_.target })
    Assert-True ($targets -contains 'C:\RISE-build\vm\Install-Packs.ps1') 'de bouwscripts voor de VM zitten erin'
    Assert-True ($targets -contains 'C:\RISE-build\vm\Inventory.ps1') 'ook de inventaris'
    Assert-True ($targets -contains 'C:\RISE\packs\rise-testapp\pack.json') 'de beschrijving van het pakket als kopie voor het image'
    Assert-True ($targets -contains 'C:\RISE-build\packs\rise-testapp\install.ps1') 'de installatie van het pakket'
    Assert-True ($targets -notcontains 'C:\RISE-build\vm\Install-Payload.ps1') 'Install-Payload.ps1 niet'
}

Invoke-ImageTest -Name 'Manifest: de gekozen configuratie komt als C:\RISE-build\config.json (klasse build) in het manifest; slechte paden worden geweigerd' -Action {
    $root = New-TestWorkspace
    try {
        New-FakeRepository -Root $root
        Write-RepoFile $root 'image/config/rise-test.json' "{ `"schemaVersion`": 1 }`n"
        $without = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time
        Assert-Equal 0 @($without.Files | Where-Object { $_.target -eq 'C:\RISE-build\config.json' }).Count 'zonder -ConfigSource geen configuratie in het manifest'
        $with = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time -ConfigSource 'image/config/rise-test.json'
        $entry = @($with.Files | Where-Object { $_.target -eq 'C:\RISE-build\config.json' })
        Assert-Equal 1 $entry.Count 'een regel voor de configuratie'
        Assert-Equal 'image/config/rise-test.json' $entry[0].source 'de bron is het pad in de repository'
        Assert-Equal 'build' $entry[0].class 'klasse build: de configuratie blijft niet in het image'
        Assert-Equal (@($without.Files).Count + 1) @($with.Files).Count 'precies een bestand erbij'
        Assert-True (Test-ImageManifest -Json $with.Json -RepositoryRoot $root).Valid 'het manifest is geldig'
        $backslashes = New-ImageManifest -RepositoryRoot $root -CommitSha $sha -Packs @('rise-one') -GeneratedUtc $time -ConfigSource 'image\config\rise-test.json'
        Assert-Equal $with.Json $backslashes.Json 'een pad met backslashes geeft hetzelfde manifest'

        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time -ConfigSource 'image/config/bestaat-niet.json' } 'bestaat niet' 'een configuratie die ontbreekt'
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time -ConfigSource 'image/payload/probe.ps1' } 'image/config' 'een bestand buiten image/config'
        Assert-Throws { New-ImageManifest -RepositoryRoot $root -CommitSha $sha -GeneratedUtc $time -ConfigSource 'C:\config.json' } 'relatief' 'een absoluut pad'

        $output = Join-Path $root 'manifest.json'
        $run = Invoke-ChildPwsh -Arguments @('-File', $scriptPath, '-RepositoryRoot', $root, '-CommitSha', $sha, '-OutputPath', $output, '-Packs', 'rise-one', '-GeneratedUtc', '2026-12-21T20:00:00Z', '-ConfigSource', 'image/config/rise-test.json')
        Assert-Equal 0 $run.ExitCode ('het script slaagt: ' + (@($run.Output) -join ' '))
        Assert-True ([IO.File]::ReadAllText($output) -ceq $with.Json) 'het script geeft dezelfde inhoud als de functie'

        $real = New-ImageManifest -RepositoryRoot (Get-RepositoryRoot) -CommitSha $sha -Packs @('rise-testapp') -GeneratedUtc $time -ConfigSource 'image/config/rise-test.json'
        $check = Test-ImageManifest -Json $real.Json -RepositoryRoot (Get-RepositoryRoot)
        Assert-True $check.Valid "de repository zelf met de configuratie: $($check.Problems -join '; ')"
    }
    finally {
        Remove-TestWorkspace -Path $root
    }
}

Write-TestSummary
