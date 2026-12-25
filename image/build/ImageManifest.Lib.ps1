Set-StrictMode -Version Latest

# Bibliotheek zonder param-blok: een script met een param-blok wist bij dot-sourcing de variabelen van de aanroeper
# met dezelfde naam. New-ImageManifest.ps1 is het script erboven.
. (Join-Path $PSScriptRoot 'ImageBuild.Lib.ps1')

# Wat de build op de VM zet. De kolom Class zegt of een bestand in het image blijft (runtime) of alleen tijdens
# de build nodig is (build). De doelpaden volgen de tabel in image/README.md. Bestanden die niet in git staan,
# zoals uitvoer van generatoren in binaire vorm, kan de VM niet ophalen: die maken de stappen op de VM zelf.
$script:ManifestMaxFileBytes = 1MB
$script:ManifestNamePattern = '^[A-Za-z0-9._-]+$'

function ConvertTo-ManifestTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Prefix,

        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    return $Prefix + ($RelativePath -replace '/', '\')
}

function Get-ManifestRepositoryFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $RelativeDirectory,

        [string[]] $Extension = @(),

        [switch] $Recurse
    )

    $directory = Join-Path $RepositoryRoot ($RelativeDirectory -replace '/', '\')
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        return @()
    }
    $base = [IO.Path]::GetFullPath($directory).TrimEnd('\') + '\'
    $files = @(Get-ChildItem -LiteralPath $directory -File -Recurse:$Recurse -Force)
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($file in $files) {
        if ($Extension.Count -gt 0 -and $Extension -notcontains $file.Extension.ToLowerInvariant()) {
            continue
        }
        $inner = $file.FullName.Substring($base.Length) -replace '\\', '/'
        $result.Add([pscustomobject]@{
                Path = $file.FullName
                Inner = $inner
                Source = "$RelativeDirectory/$inner"
            })
    }
    return @($result)
}

function Get-ImageManifestEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [string[]] $Packs = @(),

        # Het pad (in de repository, onder image/config) van de gekozen configuratie. Hij komt als
        # C:\RISE-build\config.json op de VM; de stap policy leest daaruit de pakketten, de websites en de modus.
        [string] $ConfigSource = ''
    )

    $entries = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($File, $Target, $Class)
        $entries.Add([pscustomobject]@{ File = $File; Target = $Target; Class = $Class })
    }

    if ($ConfigSource -ne '') {
        $configFull = Resolve-ImageConfigPath -Path $ConfigSource -RepositoryRoot $RepositoryRoot
        & $add ([pscustomobject]@{ Path = $configFull; Source = ($ConfigSource -replace '\\', '/') }) 'C:\RISE-build\config.json' 'build'
    }

    $probe = Join-Path $RepositoryRoot 'image\payload\probe.ps1'
    if (Test-Path -LiteralPath $probe -PathType Leaf) {
        & $add ([pscustomobject]@{ Path = $probe; Source = 'image/payload/probe.ps1' }) 'C:\RISE\probe.ps1' 'runtime'
    }
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/payload/scripts' -Extension '.ps1') {
        & $add $file (ConvertTo-ManifestTarget 'C:\RISE\bin\' $file.Inner) 'runtime'
    }
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/payload/scripts/lib' -Extension '.psm1', '.psd1', '.ps1') {
        & $add $file (ConvertTo-ManifestTarget 'C:\RISE\bin\lib\' $file.Inner) 'runtime'
    }
    # De bron van de hulp-exe van de launcher (RiseLaunchHelper.cs): Build-LaunchHelper.ps1 compileert hem op de build-VM en op een test-VM.
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/payload/src' -Extension '.cs') {
        & $add $file (ConvertTo-ManifestTarget 'C:\RISE\bin\src\' $file.Inner) 'runtime'
    }
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/payload/shell' -Recurse) {
        & $add $file (ConvertTo-ManifestTarget 'C:\RISE-build\shell\' $file.Inner) 'build'
    }
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/policy' -Extension '.json', '.xml', '.psm1', '.psd1', '.ps1' -Recurse) {
        & $add $file (ConvertTo-ManifestTarget 'C:\RISE-build\policy\' $file.Inner) 'build'
    }
    foreach ($file in Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory 'image/build/vm' -Extension '.ps1') {
        if ($file.Inner -ne 'Install-Payload.ps1') {
            & $add $file (ConvertTo-ManifestTarget 'C:\RISE-build\vm\' $file.Inner) 'build'
        }
    }
    foreach ($pack in $Packs) {
        if ($pack -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') {
            throw "Ongeldige pakketnaam: $pack"
        }
        $found = @(Get-ManifestRepositoryFile -RepositoryRoot $RepositoryRoot -RelativeDirectory "image/packs/$pack" -Recurse)
        if ($found.Count -eq 0) {
            throw "Pakket $pack heeft geen bestanden onder image/packs/$pack."
        }
        foreach ($file in $found) {
            & $add $file (ConvertTo-ManifestTarget "C:\RISE-build\packs\$pack\" $file.Inner) 'build'
            if ($file.Inner -eq 'pack.json') {
                & $add $file "C:\RISE\packs\$pack\pack.json" 'runtime'
            }
        }
    }
    return @($entries)
}

function ConvertTo-ManifestJsonString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    return '"' + ($Value.Replace('\', '\\').Replace('"', '\"')) + '"'
}

# Het manifest kent alleen tekst. De SHA-256 wordt berekend over de inhoud met LF in plaats van CRLF (de bestanden in git hebben LF),
# en die omzetting maakt van een binair bestand een ander bestand. Een binair bestand (met een NUL-byte, zoals UTF-16, of met bytes die
# geen geldige UTF-8 zijn) hoort dus niet in het manifest. De hygienetest verbiedt binaire bestanden in image/ toch al.
function Test-ManifestTextBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]] $Bytes
    )

    if ($Bytes -contains 0) {
        return $false
    }
    try {
        [void] ([Text.UTF8Encoding]::new($false, $true).GetString($Bytes))
    }
    catch {
        return $false
    }
    return $true
}

function New-ImageManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [string[]] $Packs = @(),

        [Parameter(Mandatory)]
        [datetime] $GeneratedUtc,

        [string] $ConfigSource = ''
    )

    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Het manifest hoort bij een volledige commit-SHA van 40 tekens.'
    }
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in Get-ImageManifestEntry -RepositoryRoot $RepositoryRoot -Packs $Packs -ConfigSource $ConfigSource) {
        $source = $entry.File.Source
        if ($source -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or $source -match '(^|/)\.\.?(/|$)') {
            throw "Het pad past niet in een URL of in het manifest: $source. Gebruik alleen letters, cijfers, punt, streepje en underscore."
        }
        $length = (Get-Item -LiteralPath $entry.File.Path).Length
        if ($length -gt $script:ManifestMaxFileBytes) {
            throw "Het bestand is te groot voor het manifest (meer dan 1 MB): $source"
        }
        if (-not (Test-ManifestTextBytes -Bytes ([IO.File]::ReadAllBytes($entry.File.Path)))) {
            throw "Het bestand is geen tekst: $source. Het manifest kent alleen tekst (UTF-8 met LF of CRLF): de SHA-256 wordt over de inhoud met LF berekend en dat verandert een binair bestand."
        }
        $records.Add([pscustomobject]@{
                source = $source
                target = $entry.Target
                sha256 = Get-FileSha256Lf -Path $entry.File.Path
                class = $entry.Class
            })
    }
    $comparer = [StringComparer]::Ordinal
    $list = [System.Collections.Generic.List[object]]::new($records)
    $list.Sort([Comparison[object]] {
            param($a, $b)
            $first = $comparer.Compare($a.source, $b.source)
            if ($first -ne 0) { return $first }
            return $comparer.Compare($a.target, $b.target)
        })

    $targets = @($list | ForEach-Object { $_.target.ToLowerInvariant() })
    if (@($targets | Select-Object -Unique).Count -ne $targets.Count) {
        throw 'Twee bestanden in het manifest hebben hetzelfde doelpad.'
    }

    $generated = $GeneratedUtc.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('{')
    $lines.Add('  "schemaVersion": 1,')
    $lines.Add('  "commit": ' + (ConvertTo-ManifestJsonString $CommitSha) + ',')
    $lines.Add('  "generatedUtc": ' + (ConvertTo-ManifestJsonString $generated) + ',')
    if ($list.Count -eq 0) {
        $lines.Add('  "files": []')
    }
    else {
        $lines.Add('  "files": [')
        for ($index = 0; $index -lt $list.Count; $index++) {
            $record = $list[$index]
            $comma = if ($index -lt ($list.Count - 1)) { ',' } else { '' }
            $lines.Add('    { "source": ' + (ConvertTo-ManifestJsonString $record.source) +
                ', "target": ' + (ConvertTo-ManifestJsonString $record.target) +
                ', "sha256": ' + (ConvertTo-ManifestJsonString $record.sha256) +
                ', "class": ' + (ConvertTo-ManifestJsonString $record.class) + ' }' + $comma)
        }
        $lines.Add('  ]')
    }
    $lines.Add('}')

    return [pscustomobject]@{
        Json = (($lines -join "`n") + "`n")
        Files = @($list)
    }
}

function Test-ImageManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [string] $RepositoryRoot
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $schema = Test-JsonAgainstSchema -Json $Json -SchemaFile (Join-Path $script:ImageBuildImageRoot 'schemas\manifest.schema.json')
    if (-not $schema.Valid) {
        $problems.Add('Het manifest volgt het schema niet.')
        return [pscustomobject]@{ Valid = $false; Problems = @($problems) }
    }
    $manifest = $Json | ConvertFrom-Json
    $previous = $null
    foreach ($file in $manifest.files) {
        $key = $file.source + "`n" + $file.target
        if ($null -ne $previous -and [StringComparer]::Ordinal.Compare($previous, $key) -ge 0) {
            $problems.Add("De lijst is niet gesorteerd of heeft een dubbele regel bij $($file.source).")
        }
        $previous = $key
        if ($file.target -match '(^|\\)\.\.(\\|$)') {
            $problems.Add("Het doelpad bevat '..': $($file.target)")
        }
        if ($RepositoryRoot) {
            $path = Join-Path $RepositoryRoot ($file.source -replace '/', '\')
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                $problems.Add("Het bronbestand bestaat niet: $($file.source)")
            }
            elseif (-not (Test-ManifestTextBytes -Bytes ([IO.File]::ReadAllBytes($path)))) {
                $problems.Add("Het bronbestand is geen tekst: $($file.source)")
            }
            elseif ((Get-FileSha256Lf -Path $path) -ne $file.sha256) {
                $problems.Add("De SHA-256 klopt niet voor $($file.source)")
            }
        }
    }
    return [pscustomobject]@{ Valid = ($problems.Count -eq 0); Problems = @($problems) }
}
