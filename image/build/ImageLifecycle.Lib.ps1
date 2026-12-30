Set-StrictMode -Version Latest

# Het leven van een imageversie na de bouw: het resultaat van de tests vastleggen op de versie (de tag rise-tests) en in de samenvatting laten zien welke versies voorbij hun einddatum
# zijn. Bibliotheek zonder param-blok (zie ImageManifest.Lib.ps1); Invoke-ImageBuild.ps1 laadt haar.
#
# De tag rise-tests: passed als de tests na de build slaagden, failed als ze mislukten en audit bij een auditversie (applicatiecontrole in audit: nooit bruikbaar voor een examen, ook niet als de
# tests slaagden). Alleen passed is een versie die de RISE-kern mag kiezen. Zonder de tag is een versie niet getest (of ouder dan de tag). excludeFromLatest blijft aan: latest wijst nooit naar
# een versie, ook niet naar een geslaagde (de test-VM en de kern gebruiken de exacte versie).
# Elke versie van de run krijgt de tag. Een versie in een tweede gallery is een kopie van de versie in de eerste (--replication-mode Full) en krijgt dus hetzelfde resultaat [AFGELEID].
. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')

$script:TestResultTagName = 'rise-tests'
$script:TestResultValues = @('passed', 'failed', 'audit')
$script:LifecycleExpiredShown = 15

# De tag op elke versie van de run (alleen die met Ok) zetten. Failures bevat een melding per versie waar het niet lukte; de aanroeper beslist wat dat betekent.
function Set-ImageVersionTestResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Versions,
        [Parameter(Mandatory)] [string] $Result
    )

    if ($Result -cnotin $script:TestResultValues) {
        throw "Het testresultaat op een versie is passed, failed of audit, niet '$Result'."
    }
    $recorded = 0
    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($version in $Versions) {
        if (-not $version.Ok) { continue }
        $answer = Invoke-AzSafe -Arguments @(
            'sig', 'image-version', 'update', '--resource-group', [string] $version.ResourceGroup, '--gallery-name', [string] $version.Gallery,
            '--gallery-image-definition', [string] $Config.imageDefinition, '--gallery-image-version', [string] $version.Version,
            '--set', "tags.$($script:TestResultTagName)=$Result", '--output', 'none') `
            -AllowFailure -Description "testresultaat $Result zetten op versie $($version.Version) van $($version.Gallery)"
        if ($answer.Success) {
            $recorded++
        }
        else {
            $failures.Add("Het testresultaat ($($script:TestResultTagName)=$Result) staat niet op versie $($version.Version) in $($version.Gallery).")
        }
    }
    return [pscustomobject]@{ Result = $Result; Recorded = $recorded; Failures = @($failures) }
}

# Een waarde voor een volgende stap van de workflow (GITHUB_OUTPUT). Alleen een naam en een waarde in een vaste, veilige vorm: er komt nooit tekst van Azure in.
function Set-WorkflowOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Value
    )

    if ($Name -cnotmatch '^[a-z][a-z0-9_]{0,40}\z' -or $Value -cnotmatch '^[A-Za-z0-9._-]{1,64}\z') {
        throw 'Een uitvoer van de workflow heeft een naam in kleine letters en een waarde van letters, cijfers, punt, streepje en onderstreping.'
    }
    if ($env:GITHUB_OUTPUT) {
        Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" -Encoding utf8
    }
}

# De versies van een gallery zoals az ze geeft (--query [].{name,eol,tags}), als lijst met Name, EndOfLife (datum of $null), Tests (de waarde van de tag, of '') en Expired. Een naam die geen versie
# is, telt niet. Een element dat een tekst is (alleen de naam), heeft geen einddatum en geen tag.
function ConvertTo-ImageVersionLifecycle {
    [CmdletBinding()]
    param(
        [AllowNull()] [object] $Items,
        [Parameter(Mandatory)] [datetime] $Now
    )

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }
        $name = if ($item -is [string]) { $item } else { [string] (Get-OptionalProperty -InputObject $item -Name 'name' -Default '') }
        if ($null -eq (ConvertTo-ImageVersionNumbers -Version $name)) { continue }
        $end = $null
        $tests = ''
        if ($item -isnot [string]) {
            $text = [string] (Get-OptionalProperty -InputObject $item -Name 'eol' -Default '')
            $parsed = [datetimeoffset]::MinValue
            if ($text -ne '' -and [datetimeoffset]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $parsed)) {
                $end = $parsed.UtcDateTime
            }
            $value = [string] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $item -Name 'tags') -Name $script:TestResultTagName -Default '')
            if ($value -cin $script:TestResultValues) { $tests = $value }
        }
        $list.Add([pscustomobject]@{ Name = $name; EndOfLife = $end; Tests = $tests; Expired = ($null -ne $end -and $end -lt $Now.ToUniversalTime()) })
    }
    return @($list | Sort-Object { (ConvertTo-ImageVersionNumbers -Version $_.Name)[0] }, { (ConvertTo-ImageVersionNumbers -Version $_.Name)[1] }, { (ConvertTo-ImageVersionNumbers -Version $_.Name)[2] })
}

# De regels voor de samenvatting: per gallery het aantal versies, hoeveel geslaagd zijn, de nieuwste geslaagde versie en de versies voorbij hun einddatum. Alleen lezen; er wordt nooit iets verwijderd
# (de galleries hebben een slot tegen verwijderen, bewust). Een gallery die niet te lezen is, geeft een regel en geen fout. Geen ID's: alleen namen van galleries en versies en datums.
function Get-ImageVersionLifecycleLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object] $Config,
        [Parameter(Mandatory)] [datetime] $Now
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($gallery in @($Config.galleries)) {
        $description = "versies van gallery $($gallery.name) lezen (einddatum en testresultaat)"
        $answer = Invoke-AzSafe -Arguments @(
            'sig', 'image-version', 'list', '--resource-group', [string] $gallery.resourceGroup, '--gallery-name', [string] $gallery.name,
            '--gallery-image-definition', [string] $Config.imageDefinition, '--query', '[].{name:name,eol:publishingProfile.endOfLifeDate,tags:tags}', '--output', 'json') `
            -AllowFailure -Quiet -Description $description
        if (-not $answer.Success) {
            $lines.Add("- Gallery $($gallery.name): de versies zijn niet gelezen ($(if ($answer.SafeError) { $answer.SafeError } else { 'zonder melding' })).")
            continue
        }
        $versions = @(ConvertTo-ImageVersionLifecycle -Items (ConvertFrom-AzJson -Raw $answer.Raw) -Now $Now)
        $passed = @($versions | Where-Object { $_.Tests -ceq 'passed' })
        $failed = @($versions | Where-Object { $_.Tests -ceq 'failed' })
        $audit = @($versions | Where-Object { $_.Tests -ceq 'audit' })
        $untested = @($versions | Where-Object { $_.Tests -ceq '' })
        $newest = $passed | Select-Object -Last 1
        $text = "- Gallery $($gallery.name): $($versions.Count) versies; geslaagd (rise-tests=passed): $($passed.Count), niet geslaagd: $($failed.Count), audit: $($audit.Count), zonder testresultaat: $($untested.Count)."
        if ($null -ne $newest) {
            $text += " Nieuwste geslaagde versie: $($newest.Name)$(if ($null -ne $newest.EndOfLife) { " (einddatum $($newest.EndOfLife.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)))" } else { ' (zonder einddatum)' })."
        }
        else {
            $text += ' Er is geen geslaagde versie.'
        }
        $lines.Add($text)
        if ($null -ne $newest -and $newest.Expired) {
            $lines.Add("- WAARSCHUWING gallery $($gallery.name): de nieuwste geslaagde versie $($newest.Name) is zelf voorbij zijn einddatum; bouw een nieuwe versie.")
        }
        $expired = @($versions | Where-Object { $_.Expired })
        if ($expired.Count -eq 0) {
            $lines.Add("- Geen versie in gallery $($gallery.name) is voorbij zijn einddatum.")
        }
        else {
            $shown = @($expired | Select-Object -First $script:LifecycleExpiredShown | ForEach-Object { "$($_.Name) (einddatum $($_.EndOfLife.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)))" })
            $more = if ($expired.Count -gt $script:LifecycleExpiredShown) { " en $($expired.Count - $script:LifecycleExpiredShown) meer" } else { '' }
            $lines.Add("- Voorbij hun einddatum in gallery $($gallery.name) ($($expired.Count); niet verwijderd: de galleries hebben een slot tegen verwijderen, bewust): $($shown -join ', ')$more.")
        }
    }
    return @($lines)
}
