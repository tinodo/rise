Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageManifest.Lib.ps1')

# De overlay van de payload (experiment D, PayloadOverlay.Lib.ps1): de scripts uit de gecheckte commit over het image heen zetten op de test-VM van
# een run van mode test. Hier staan het pakket op de runner (PowerShell 7) en de twee scripts voor de VM (Write-OverlayChunk.ps1 en
# Apply-PayloadOverlay.ps1), die echt in Windows PowerShell 5.1 draaien met een tijdelijke map in plaats van C:\RISE. De stroom van de pipeline met een
# nep-az staat in Test-BuildDiagnose.ps1. Niets hiervan raakt Azure of C:\RISE.

$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue
$writeScript = Join-Path (Get-ImageRoot) 'build\runcommand\Write-OverlayChunk.ps1'
$applyScript = Join-Path (Get-ImageRoot) 'build\runcommand\Apply-PayloadOverlay.ps1'
$baseTime = [datetime]::Parse('2026-12-24T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

function Invoke-WindowsPowerShell {
    param([Parameter(Mandatory)] [string] $ScriptText, [Parameter(Mandatory)] [string] $Folder)

    $file = Join-Path $Folder ('run-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($file, $ScriptText, [Text.UTF8Encoding]::new($false))
    $info = [Diagnostics.ProcessStartInfo]::new($windowsPowerShell.Source, "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$file`"")
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; StdOut = $stdout.Trim(); StdErr = $stderr.Trim() }
}

# Een kleine nep-repository met de bestanden van de payload, met CRLF zoals een checkout op Windows ze kan hebben, en de records van het manifest.
function New-FakePayload {
    param([Parameter(Mandatory)] [string] $Root)

    $definitions = @(
        @{ Source = 'image/payload/probe.ps1'; Target = 'C:\RISE\probe.ps1'; Class = 'runtime'; Text = "Write-Output 'probe'`r`n" },
        @{ Source = 'image/payload/scripts/first-boot.ps1'; Target = 'C:\RISE\bin\first-boot.ps1'; Class = 'runtime'; Text = "param()`r`nWrite-Output 'eerste start'`r`n" },
        @{ Source = 'image/payload/scripts/lib/RiseVm.psm1'; Target = 'C:\RISE\bin\lib\RiseVm.psm1'; Class = 'runtime'; Text = ((1..300 | ForEach-Object { "function Test-Functie$_ { 'waarde $_' }" }) -join "`r`n") + "`r`n" },
        @{ Source = 'image/payload/shell/Window.xaml'; Target = 'C:\RISE-build\shell\Window.xaml'; Class = 'build'; Text = "<Window />`r`n" },
        @{ Source = 'image/packs/demo/pack.json'; Target = 'C:\RISE\packs\demo\pack.json'; Class = 'runtime'; Text = "{}`r`n" },
        @{ Source = 'image/payload/scripts/extra.ps1'; Target = 'C:\RISE\binx\extra.ps1'; Class = 'runtime'; Text = "Write-Output 'extra'`r`n" })
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($definition in $definitions) {
        $path = Join-Path $Root ($definition.Source -replace '/', '\')
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        [IO.File]::WriteAllText($path, $definition.Text, [Text.UTF8Encoding]::new($false))
        $records.Add([pscustomobject]@{ source = $definition.Source; target = $definition.Target; sha256 = (Get-FileSha256Lf -Path $path); class = $definition.Class })
    }
    return @($records)
}

# Pakt de tekst van een pakket uit: per bestand de SHA-256, de lengte en de inhoud.
function Expand-OverlayText {
    param([Parameter(Mandatory)] [string] $Text)

    $result = [ordered]@{}
    foreach ($entry in $Text.Split('~')) {
        if (-not $entry) { continue }
        $fields = $entry.Split('|')
        $compressed = [IO.MemoryStream]::new([Convert]::FromBase64String($fields[3]))
        $gzip = [IO.Compression.GZipStream]::new($compressed, [IO.Compression.CompressionMode]::Decompress)
        $output = [IO.MemoryStream]::new()
        try { $gzip.CopyTo($output) } finally { $gzip.Dispose() }
        $result[$fields[0]] = [pscustomobject]@{ Sha = $fields[1]; Bytes = [int] $fields[2]; Content = $output.ToArray() }
    }
    return $result
}

# Een pakket dat de pipeline nooit zou maken, voor de weigeringen van de VM: de regels zijn per bestand 'pad|sha256|bytes|base64 van gzip'.
function New-RawPackage {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string[]] $Entry, [int] $ChunkChars = 20000)

    $text = $Entry -join '~'
    $chunks = [System.Collections.Generic.List[string]]::new()
    for ($offset = 0; $offset -lt $text.Length; $offset += $ChunkChars) {
        $chunks.Add($text.Substring($offset, [math]::Min($ChunkChars, $text.Length - $offset)))
    }
    return [pscustomobject]@{ Text = $text; Length = $text.Length; Sha256 = (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($text))); Chunks = @($chunks) }
}

function New-RawEntry {
    param([Parameter(Mandatory)] [string] $Relative, [Parameter(Mandatory)] [string] $Content, [string] $Sha256 = '')

    $bytes = [Text.Encoding]::UTF8.GetBytes($Content)
    if (-not $Sha256) { $Sha256 = Get-BytesSha256Hex -Bytes $bytes }
    $memory = [IO.MemoryStream]::new()
    $gzip = [IO.Compression.GZipStream]::new($memory, [IO.Compression.CompressionLevel]::Optimal)
    try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
    return $Relative + '|' + $Sha256 + '|' + $bytes.Length + '|' + [Convert]::ToBase64String($memory.ToArray())
}

# Het driverscript voor een proces van Windows PowerShell 5.1: per geval de stukken naar een eigen map met Write-OverlayChunk.ps1 en daarna
# Apply-PayloadOverlay.ps1, met de uitvoer als regels CASE <naam> CHUNK <regel> en CASE <naam> APPLY <regel>.
function New-OverlayDriver {
    param([Parameter(Mandatory)] [object[]] $Case, [switch] $Constrained)

    $lines = [System.Collections.Generic.List[string]]::new()
    if ($Constrained) { $lines.Add("`$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'") }
    $lines.Add("`$ErrorActionPreference = 'Stop'")
    foreach ($item in $Case) {
        $lines.Add("`$RiseOverlayStaging = '$($item.Staging)'")
        $lines.Add("`$RiseOverlayRoot = '$($item.Root)'")
        $skip = @(if ($item.ContainsKey('Skip')) { $item['Skip'] })
        for ($index = 0; $index -lt @($item['Chunks']).Count; $index++) {
            if ($skip -contains $index) { continue }
            $data = [string] $item['Chunks'][$index]
            $lines.Add("`$RiseOverlayIndex = $index")
            $lines.Add("`$RiseOverlayData = '$data'")
            $lines.Add("& '$writeScript' | ForEach-Object { Write-Output ('CASE $($item.Name) CHUNK ' + `$_) }")
        }
        $count = if ($item.ContainsKey('Count')) { $item['Count'] } else { @($item['Chunks']).Count }
        $length = if ($item.ContainsKey('Length')) { $item['Length'] } else { $item['Length0'] }
        $lines.Add("`$RiseOverlayChunks = $count")
        $lines.Add("`$RiseOverlayLength = $length")
        $lines.Add("`$RiseOverlaySha256 = '$($item['Sha256'])'")
        $lines.Add("& '$applyScript' | ForEach-Object { Write-Output ('CASE $($item.Name) APPLY ' + `$_) }")
    }
    return ($lines -join "`n")
}

function ConvertFrom-OverlayOutput {
    param([Parameter(Mandatory)] [string] $Text)

    $cases = @{}
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^CASE (\S+) (CHUNK|APPLY) (.*)$') {
            if (-not $cases.ContainsKey($Matches[1])) { $cases[$Matches[1]] = [pscustomobject]@{ Chunks = [System.Collections.Generic.List[object]]::new(); Apply = [System.Collections.Generic.List[string]]::new(); Result = $null } }
            $case = $cases[$Matches[1]]
            if ($Matches[2] -eq 'CHUNK') {
                $json = [regex]::Match($Matches[3], '^RISE-OVERLAY-CHUNK (\{.*\})$')
                $case.Chunks.Add($(if ($json.Success) { $json.Groups[1].Value | ConvertFrom-Json } else { $null }))
            }
            else {
                $json = [regex]::Match($Matches[3], '^RISE-OVERLAY (\{.*\})$')
                if ($json.Success) { $case.Result = $json.Groups[1].Value | ConvertFrom-Json } else { $case.Apply.Add($Matches[3]) }
            }
        }
    }
    return $cases
}

$work = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Pakket van de overlay: alleen runtime-bestanden onder C:\RISE\probe.ps1 en C:\RISE\bin, met LF, de SHA-256 van het manifest en stukken die samen het geheel zijn' -Action {
        $repo = Join-Path $work 'repo1'
        $records = New-FakePayload -Root $repo
        $package = New-PayloadOverlayPackage -RepositoryRoot $repo -File $records -ChunkChars 500
        $relatives = @($package.Files | ForEach-Object { $_.Relative } | Sort-Object)
        Assert-Equal 'bin\first-boot.ps1|bin\lib\RiseVm.psm1|probe.ps1' ($relatives -join '|') 'alleen probe.ps1 en bin (ook bin\lib); niet de build-bestanden, niet packs en niet binx'
        $expanded = Expand-OverlayText -Text $package.Text
        Assert-Equal 3 $expanded.Count 'drie bestanden in het pakket'
        foreach ($record in @($records | Where-Object { $_.target -like 'C:\RISE\bin\*' -or $_.target -eq 'C:\RISE\probe.ps1' })) {
            $relative = $record.target.Substring('C:\RISE\'.Length)
            $item = $expanded[$relative]
            Assert-True ($null -ne $item) "$relative staat in het pakket"
            Assert-Equal $record.sha256 $item.Sha "de SHA-256 van $relative is die van het manifest"
            Assert-Equal $record.sha256 (Get-BytesSha256Hex -Bytes $item.Content) "de inhoud van $relative heeft die SHA-256 (LF, geen CRLF)"
            Assert-Equal 0 @($item.Content | Where-Object { $_ -eq 13 }).Count "$relative heeft geen CR meer"
            Assert-Equal $item.Bytes $item.Content.Length "de lengte van $relative"
        }
        Assert-True (@($package.Chunks).Count -gt 3) 'met stukken van 500 tekens zijn het er meer dan drie'
        foreach ($chunk in $package.Chunks) { Assert-True ($chunk.Length -le 500) 'elk stuk is hoogstens 500 tekens' }
        Assert-Equal $package.Text (@($package.Chunks) -join '') 'de stukken samen zijn het geheel'
        Assert-Equal $package.Length $package.Text.Length 'de lengte'
        Assert-Equal (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($package.Text))) $package.Sha256 'de SHA-256 van het geheel'
        Assert-True ($package.Text -cmatch '^[A-Za-z0-9+/=|~._\\-]+$') 'alleen tekens die het stukscript toelaat'
        Assert-Equal ([int] (@($package.Files | Measure-Object -Property Bytes -Sum).Sum)) $package.TotalBytes 'het totaal in bytes'
    }

    Invoke-ImageTest -Name 'Pakket van de overlay: een bestand dat afwijkt van het manifest, een ontbrekend bestand, een pad buiten de repository en een lege selectie worden geweigerd' -Action {
        $repo = Join-Path $work 'repo2'
        $records = New-FakePayload -Root $repo
        $changed = @($records | ForEach-Object { [pscustomobject]@{ source = $_.source; target = $_.target; sha256 = $(if ($_.target -eq 'C:\RISE\bin\first-boot.ps1') { '0' * 64 } else { $_.sha256 }); class = $_.class } })
        Assert-Throws { New-PayloadOverlayPackage -RepositoryRoot $repo -File $changed } 'SHA-256 van first-boot\.ps1 in de checkout komt niet overeen met het manifest' 'een bestand dat anders is dan het manifest'
        $missing = @($records | Where-Object { $_.class -eq 'runtime' }) + [pscustomobject]@{ source = 'image/payload/scripts/ontbreekt.ps1'; target = 'C:\RISE\bin\ontbreekt.ps1'; sha256 = ('1' * 64); class = 'runtime' }
        Assert-Throws { New-PayloadOverlayPackage -RepositoryRoot $repo -File $missing } 'ontbreekt\.ps1 van de overlay bestaat niet in de checkout' 'een bronbestand dat ontbreekt'
        $outside = @([pscustomobject]@{ source = '../buiten.ps1'; target = 'C:\RISE\bin\buiten.ps1'; sha256 = ('1' * 64); class = 'runtime' })
        Assert-Throws { New-PayloadOverlayPackage -RepositoryRoot $repo -File $outside } 'buiten\.ps1 valt buiten de repository' 'een bronpad buiten de repository'
        Assert-Throws { New-PayloadOverlayPackage -RepositoryRoot $repo -File @($records | Where-Object { $_.class -eq 'build' }) } 'Er is geen bestand van de payload' 'zonder runtime-bestanden is er niets over te zetten'
        Assert-Throws { New-PayloadOverlayPackage -RepositoryRoot $repo -File @() } 'Er is geen bestand van de payload' 'een lege lijst'
        Assert-True ((Get-OverlayRefusalText -Reason 'language-mode') -match 'Constrained Language Mode.*auditmodus') 'de reden language-mode in woorden'
        Assert-True ((Get-OverlayRefusalText -Reason 'sha256') -eq 'reden: sha256') 'een andere reden blijft kort'
    }

    if ($null -eq $windowsPowerShell) {
        'SKIP: powershell.exe (Windows PowerShell 5.1) ontbreekt op deze machine; de scripts voor de VM zijn niet uitgevoerd.' | Out-Host
    }
    else {
        Invoke-ImageTest -Name 'Overlay op de VM, de echte payload: de stukken en het neerzetten werken in Windows PowerShell 5.1; de rechten van een bestaand bestand blijven, een nieuw bestand krijgt een map' -Action {
            $folder = Join-Path $work 'vm1'
            $root = Join-Path $folder 'root'
            $staging = Join-Path $folder 'staging'
            New-Item -ItemType Directory -Force -Path (Join-Path $root 'bin') | Out-Null
            $manifest = New-ImageManifest -RepositoryRoot (Get-RepositoryRoot) -CommitSha ('a' * 40) -GeneratedUtc $baseTime
            $package = New-PayloadOverlayPackage -RepositoryRoot (Get-RepositoryRoot) -File @($manifest.Files)
            Assert-True (@($package.Files).Count -ge 6) 'de echte payload heeft minstens zes bestanden'
            # Een bestaand, afwijkend bestand met een eigen toegangsregel, en een bestaand bestand dat al klopt.
            $existing = Join-Path $root 'bin\first-boot.ps1'
            [IO.File]::WriteAllText($existing, "Write-Output 'oud'`n")
            $icacls = & icacls.exe $existing /grant '*S-1-1-0:(R)' 2>&1
            Assert-True ($LASTEXITCODE -eq 0) "icacls zet een eigen toegangsregel: $($icacls -join ' ')"
            $everyoneRule = { @((Get-Acl -LiteralPath $existing).Access | Where-Object { -not $_.IsInherited -and $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-1-0' }).Count }
            Assert-Equal 1 (& $everyoneRule) 'het bestand heeft een eigen toegangsregel voor Everyone'
            $probeSource = Join-Path (Get-RepositoryRoot) 'image\payload\probe.ps1'
            [IO.File]::WriteAllBytes((Join-Path $root 'probe.ps1'), (ConvertTo-LfBytes -Bytes ([IO.File]::ReadAllBytes($probeSource))))
            $case = @{ Name = 'echt'; Staging = $staging; Root = $root; Chunks = @($package.Chunks); Length0 = $package.Length; Sha256 = $package.Sha256 }
            $run = Invoke-WindowsPowerShell -ScriptText (New-OverlayDriver -Case @($case)) -Folder $folder
            Assert-Equal 0 $run.ExitCode "de scripts draaien: $($run.StdErr)"
            $parsed = (ConvertFrom-OverlayOutput -Text $run.StdOut)['echt']
            Assert-Equal @($package.Chunks).Count $parsed.Chunks.Count 'elk stuk kreeg een antwoord'
            foreach ($chunk in $parsed.Chunks) { Assert-True ($null -ne $chunk -and $chunk.ok -eq $true) 'elk stuk is gelukt' }
            Assert-True ($null -ne $parsed.Result -and $parsed.Result.ok -eq $true) "het neerzetten slaagde: $($run.StdOut -split "`n" | Select-Object -Last 3)"
            Assert-Equal @($package.Files).Count ([int] $parsed.Result.files) 'alle bestanden'
            Assert-Equal (@($package.Files).Count - 1) ([int] $parsed.Result.changed) 'alles is nieuw of gewijzigd, behalve probe.ps1'
            Assert-Equal $package.TotalBytes ([int] $parsed.Result.bytes) 'het totaal in bytes'
            foreach ($file in $package.Files) {
                $target = Join-Path $root $file.Relative
                Assert-True (Test-Path -LiteralPath $target -PathType Leaf) "$($file.Relative) staat er"
                Assert-Equal $file.Sha256 (Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($target))) "$($file.Relative) heeft de SHA-256 uit het manifest"
            }
            $statusLines = @($parsed.Apply)
            Assert-True (@($statusLines | Where-Object { $_ -match '^OVERLAY bin\\first-boot\.ps1 gewijzigd \d+ bytes sha256 [0-9a-f]{12}$' }).Count -eq 1) 'het afwijkende bestand is gewijzigd'
            Assert-True (@($statusLines | Where-Object { $_ -match '^OVERLAY probe\.ps1 ongewijzigd ' }).Count -eq 1) 'het bestand dat al klopte is ongewijzigd'
            Assert-True (@($statusLines | Where-Object { $_ -match '^OVERLAY bin\\lib\\RiseVm\.psm1 nieuw ' }).Count -eq 1) 'een bestand in een map die er niet was is nieuw'
            Assert-True (@($package.Files | Where-Object { $_.Relative -eq 'bin\lib\RiseLaunch.psm1' }).Count -eq 1) 'RiseLaunch.psm1 staat alleen in de repository en zit in het pakket'
            Assert-True (@($statusLines | Where-Object { $_ -match '^OVERLAY bin\\lib\\RiseLaunch\.psm1 nieuw ' }).Count -eq 1) 'en wordt aangemaakt'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'de tijdelijke map is opgeruimd'
            Assert-Equal 1 (& $everyoneRule) 'het bestand is ter plekke overschreven: de eigen toegangsregel is gebleven'
        }

        Invoke-ImageTest -Name 'Overlay op de VM, een bestand dat alleen in de repository staat: het wordt aangemaakt in een map die er al is, met de geërfde toegangsregels van de map, naast een bestand dat wordt overschreven' -Action {
            $folder = Join-Path $work 'vm4'
            $root = Join-Path $folder 'root'
            $staging = Join-Path $folder 'staging'
            $lib = Join-Path $root 'bin\lib'
            New-Item -ItemType Directory -Force -Path $lib | Out-Null
            $manifest = New-ImageManifest -RepositoryRoot (Get-RepositoryRoot) -CommitSha ('a' * 40) -GeneratedUtc $baseTime
            $package = New-PayloadOverlayPackage -RepositoryRoot (Get-RepositoryRoot) -File @($manifest.Files)
            $launch = @($package.Files | Where-Object { $_.Relative -eq 'bin\lib\RiseLaunch.psm1' })
            Assert-Equal 1 $launch.Count 'RiseLaunch.psm1 staat in het pakket (het manifest neemt elk .psm1 onder scripts\lib op)'
            # Het image heeft de map en een oudere module, maar nog niet RiseLaunch.psm1: dat bestand komt alleen uit de repository.
            $sibling = Join-Path $lib 'RiseVm.psm1'
            [IO.File]::WriteAllText($sibling, "Write-Output 'oud'`n")
            $target = Join-Path $lib 'RiseLaunch.psm1'
            Assert-True (-not (Test-Path -LiteralPath $target)) 'het bestand bestaat nog niet'
            $case = @{ Name = 'nieuw'; Staging = $staging; Root = $root; Chunks = @($package.Chunks); Length0 = $package.Length; Sha256 = $package.Sha256 }
            $run = Invoke-WindowsPowerShell -ScriptText (New-OverlayDriver -Case @($case)) -Folder $folder
            Assert-Equal 0 $run.ExitCode "de scripts draaien: $($run.StdErr)"
            $parsed = (ConvertFrom-OverlayOutput -Text $run.StdOut)['nieuw']
            Assert-True ($null -ne $parsed.Result -and $parsed.Result.ok -eq $true) "het neerzetten slaagde: $($run.StdOut -split "`n" | Select-Object -Last 3)"
            Assert-True (@($parsed.Apply | Where-Object { $_ -match '^OVERLAY bin\\lib\\RiseLaunch\.psm1 nieuw \d+ bytes sha256 [0-9a-f]{12}$' }).Count -eq 1) 'RiseLaunch.psm1 is nieuw'
            Assert-True (@($parsed.Apply | Where-Object { $_ -match '^OVERLAY bin\\lib\\RiseVm\.psm1 gewijzigd ' }).Count -eq 1) 'de oudere module is gewijzigd'
            Assert-True (Test-Path -LiteralPath $target -PathType Leaf) 'het nieuwe bestand is aangemaakt'
            Assert-Equal $launch[0].Sha256 (Get-BytesSha256Hex -Bytes ([IO.File]::ReadAllBytes($target))) 'met de SHA-256 uit het manifest'
            # Een nieuw bestand erft de toegangsregels van de map, zoals het bestand ernaast.
            $inherited = { param($path) (@((Get-Acl -LiteralPath $path).Access | Where-Object { $_.IsInherited } | ForEach-Object { "$($_.IdentityReference)|$($_.FileSystemRights)|$($_.AccessControlType)" }) | Sort-Object) -join ';' }
            Assert-True ((& $inherited $target).Length -gt 0) 'het nieuwe bestand heeft geërfde toegangsregels'
            Assert-Equal (& $inherited $sibling) (& $inherited $target) 'dezelfde geërfde toegangsregels als het bestand ernaast'
            Assert-True (-not (Test-Path -LiteralPath $staging)) 'de tijdelijke map is opgeruimd'
        }

        Invoke-ImageTest -Name 'Overlay op de VM, weigeringen: een stuk dat niet klopt, een stuk dat ontbreekt, een verkeerde lengte en een pakket met een gevaarlijk pad zetten niets neer' -Action {
            $folder = Join-Path $work 'vm2'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $repo = Join-Path $work 'repo3'
            $records = New-FakePayload -Root $repo
            $package = New-PayloadOverlayPackage -RepositoryRoot $repo -File $records -ChunkChars 400
            Assert-True (@($package.Chunks).Count -ge 3) 'het pakket heeft minstens drie stukken'
            $cases = [System.Collections.Generic.List[object]]::new()
            $add = {
                param([string] $Name, [hashtable] $Extra)
                $case = @{ Name = $Name; Staging = (Join-Path $folder "staging-$Name"); Root = (Join-Path $folder "root-$Name"); Chunks = @($package.Chunks); Length0 = $package.Length; Sha256 = $package.Sha256 }
                foreach ($key in $Extra.Keys) { $case[$key] = $Extra[$key] }
                New-Item -ItemType Directory -Force -Path $case['Root'] | Out-Null
                $cases.Add($case)
            }
            $tampered = @($package.Chunks)
            $tampered[1] = $tampered[1].Substring(0, 10) + $(if ($tampered[1][10] -eq 'A') { 'B' } else { 'A' }) + $tampered[1].Substring(11)
            & $add 'goed' @{}
            & $add 'gewijzigd' @{ Chunks = $tampered }
            & $add 'ontbreekt' @{ Skip = @(1) }
            & $add 'lengte' @{ Length = ($package.Length + 1) }
            & $add 'nul' @{ Count = 0 }
            # Pakketten met een geldige lengte en SHA-256 over het geheel, maar met een regel die niet mag.
            $raw = @{
                traversal = @((New-RawEntry -Relative 'bin\..\..\buiten.ps1' -Content 'x'))
                punt = @((New-RawEntry -Relative 'bin\sub\..\x.ps1' -Content 'x'))
                scripts = @((New-RawEntry -Relative 'scripts\x.ps1' -Content 'x'))
                bestandsha = @((New-RawEntry -Relative 'bin\x.ps1' -Content 'x' -Sha256 ('0' * 64)))
                dubbel = @((New-RawEntry -Relative 'bin\x.ps1' -Content 'x'), (New-RawEntry -Relative 'BIN\X.PS1' -Content 'y'))
                formaat = @('bin\x.ps1|' + ('0' * 64) + '|1')
                leeg = @('', '')
            }
            foreach ($name in $raw.Keys) {
                $pack = New-RawPackage -Entry $raw[$name]
                & $add $name @{ Chunks = @($pack.Chunks); Length0 = $pack.Length; Sha256 = $pack.Sha256 }
            }
            $run = Invoke-WindowsPowerShell -ScriptText (New-OverlayDriver -Case @($cases)) -Folder $folder
            Assert-Equal 0 $run.ExitCode "de scripts draaien: $($run.StdErr)"
            $parsed = ConvertFrom-OverlayOutput -Text $run.StdOut
            $expected = @{ goed = 'ok'; gewijzigd = 'sha256'; ontbreekt = 'chunk-missing'; lengte = 'length'; nul = 'param'; traversal = 'target'; punt = 'target'; scripts = 'target'; bestandsha = 'file-sha256'; dubbel = 'dubbel'; formaat = 'format'; leeg = 'empty' }
            foreach ($name in $expected.Keys) {
                $result = $parsed[$name].Result
                Assert-True ($null -ne $result) "$name geeft een resultaatregel"
                if ($name -eq 'goed') {
                    Assert-True ($result.ok -eq $true) 'het goede pakket slaagt'
                    continue
                }
                Assert-True ($result.ok -eq $false -and $result.reason -eq $expected[$name]) "$name wordt geweigerd met reden $($expected[$name]) (kreeg: $($result.reason))"
                Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $folder "root-$name") -Recurse -File).Count "$name zette niets neer"
            }
            Assert-Equal 3 @(Get-ChildItem -LiteralPath (Join-Path $folder 'root-goed') -Recurse -File).Count 'het goede pakket zette drie bestanden neer'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $folder 'buiten.ps1'))) 'er staat niets buiten de map (path traversal)'
        }

        Invoke-ImageTest -Name 'Overlay op de VM: het stukscript weigert tekens die niet in het pakket horen en een verkeerd nummer, en beide scripts weigeren Constrained Language Mode' -Action {
            $folder = Join-Path $work 'vm3'
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            $staging = Join-Path $folder 'staging'
            $driver = [System.Collections.Generic.List[string]]::new()
            $driver.Add("`$ErrorActionPreference = 'Stop'")
            $driver.Add("`$RiseOverlayStaging = '$staging'")
            foreach ($case in @(@{ N = 'spatie'; I = 0; D = 'abc def' }, @{ N = 'dubbelepunt'; I = 0; D = 'C:abc' }, @{ N = 'nummer'; I = 1000; D = 'abc' }, @{ N = 'leeg'; I = 7; D = '' }, @{ N = 'goed'; I = 3; D = 'abc|def~gh+/=.-_\x' })) {
                $driver.Add("`$RiseOverlayIndex = $($case.I)")
                $driver.Add("`$RiseOverlayData = '$($case.D)'")
                $driver.Add("& '$writeScript' | ForEach-Object { Write-Output ('CASE $($case.N) CHUNK ' + `$_) }")
            }
            $normal = Invoke-WindowsPowerShell -ScriptText ($driver -join "`n") -Folder $folder
            Assert-Equal 0 $normal.ExitCode "het stukscript draait: $($normal.StdErr)"
            $parsed = ConvertFrom-OverlayOutput -Text $normal.StdOut
            Assert-Equal 'tekens' $parsed['spatie'].Chunks[0].reason 'een spatie hoort niet in een stuk'
            Assert-Equal 'tekens' $parsed['dubbelepunt'].Chunks[0].reason 'een dubbele punt ook niet'
            Assert-Equal 'index' $parsed['nummer'].Chunks[0].reason 'een nummer boven 999'
            Assert-True ($parsed['leeg'].Chunks[0].ok -eq $true -and $parsed['leeg'].Chunks[0].length -eq 0) 'een leeg stuk is geldig en heeft lengte 0'
            Assert-True ($parsed['goed'].Chunks[0].ok -eq $true -and $parsed['goed'].Chunks[0].length -eq 18 -and $parsed['goed'].Chunks[0].index -eq 3) 'een goed stuk meldt nummer en lengte'
            Assert-Equal 'abc|def~gh+/=.-_\x' ([IO.File]::ReadAllText((Join-Path $staging 'chunk-0003.txt'))) 'het stuk staat in zijn eigen bestand, letterlijk'
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $staging 'chunk-0000.txt'))) 'een geweigerd stuk laat niets achter'

            $pack = New-RawPackage -Entry @((New-RawEntry -Relative 'bin\x.ps1' -Content 'x'))
            $constrainedStaging = Join-Path $folder 'staging-clm'
            $constrainedRoot = Join-Path $folder 'root-clm'
            New-Item -ItemType Directory -Force -Path $constrainedRoot | Out-Null
            $case = @{ Name = 'clm'; Staging = $constrainedStaging; Root = $constrainedRoot; Chunks = @($pack.Chunks); Length0 = $pack.Length; Sha256 = $pack.Sha256 }
            $constrained = Invoke-WindowsPowerShell -ScriptText (New-OverlayDriver -Case @($case) -Constrained) -Folder $folder
            Assert-Equal 0 $constrained.ExitCode "in Constrained Language Mode: $($constrained.StdErr)"
            $clm = (ConvertFrom-OverlayOutput -Text $constrained.StdOut)['clm']
            Assert-True ($clm.Chunks[0].ok -eq $false -and $clm.Chunks[0].reason -eq 'language-mode') 'het stukscript weigert met reden language-mode'
            Assert-True ($clm.Result.ok -eq $false -and $clm.Result.reason -eq 'language-mode') 'het neerzetten ook'
            Assert-True (-not (Test-Path -LiteralPath $constrainedStaging)) 'er is niets neergezet en geen map gemaakt'
            Assert-Equal 0 @(Get-ChildItem -LiteralPath $constrainedRoot -Recurse -File).Count 'en niets in de doelmap'
        }
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
