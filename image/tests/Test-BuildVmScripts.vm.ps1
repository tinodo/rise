Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Alles gebeurt in een tijdelijke map met nepbestanden,
# een nep-downloader, een nep-uitvoerder voor pakketten en nepproviders. Er komt niets op deze machine te staan.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$vmDirectory = Join-Path (Get-ImageRoot) 'build\vm'
$payloadScript = Join-Path $vmDirectory 'Install-Payload.ps1'
$packsScript = Join-Path $vmDirectory 'Install-Packs.ps1'
$commit = 'c' * 40
$repository = 'tinodo/rise'

function Get-HashHex {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function ConvertTo-AsciiBytes {
    param([string] $Text)
    return [System.Text.Encoding]::ASCII.GetBytes($Text)
}

function Get-RawUrl {
    param([string] $Source)
    return "https://raw.githubusercontent.com/$repository/$commit/$Source"
}

# Een manifest met een paar bestanden. Het resultaat heeft het pad en de SHA-256 van het manifest zelf.
function New-TestManifest {
    param(
        [string] $Directory,
        [object[]] $Files,
        [string] $Commit = $commit,
        [string] $Name = 'manifest.json'
    )

    $entries = @()
    foreach ($file in $Files) {
        $bytes = ConvertTo-AsciiBytes $file.Content
        $entries += [pscustomobject]@{ source = $file.Source; target = $file.Target; sha256 = (Get-HashHex $bytes); class = $file.Class }
        $global:TestServed[(Get-RawUrl $file.Source)] = $bytes
    }
    $manifest = [pscustomobject]@{ schemaVersion = 1; commit = $Commit; generatedUtc = '2026-12-21T20:00:00Z'; files = $entries }
    $json = ($manifest | ConvertTo-Json -Depth 6) + "`n"
    $path = Join-Path $Directory $Name
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
    [System.IO.File]::WriteAllBytes($path, $bytes)
    return [pscustomobject]@{ Path = $path; Sha256 = (Get-HashHex $bytes) }
}

function Invoke-Script {
    param([string] $Script, [hashtable] $Parameters)

    $lines = New-Object System.Collections.Generic.List[string]
    $failure = ''
    try { & $Script @Parameters | ForEach-Object { $lines.Add([string] $_) } } catch { $failure = $_.Exception.Message }
    return [pscustomobject]@{ Output = ($lines.ToArray() -join "`n"); Error = $failure }
}

function Reset-TestAcl {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $acl = Get-Acl -LiteralPath $Path
    $acl.SetAccessRuleProtection($false, $false)
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')
    $acl.AddAccessRule($rule)
    (New-Object System.IO.DirectoryInfo($Path)).SetAccessControl($acl)
}

$global:TestServed = @{}
$global:TestDownloadCalls = 0
$script:Downloader = {
    param($Uri, $OutFile)
    $global:TestDownloadCalls++
    if (-not $global:TestServed.ContainsKey($Uri)) { throw "404: $Uri" }
    [System.IO.File]::WriteAllBytes($OutFile, $global:TestServed[$Uri])
}

$sources = @(
    @{ Source = 'image/payload/probe.ps1'; Target = 'C:\RISE\probe.ps1'; Class = 'runtime'; Content = "Write-Output 'probe'`n" },
    @{ Source = 'image/payload/scripts/first-boot.ps1'; Target = 'C:\RISE\bin\first-boot.ps1'; Class = 'runtime'; Content = "Write-Output 'first'`n" },
    @{ Source = 'image/payload/scripts/lib/RiseVm.psm1'; Target = 'C:\RISE\bin\lib\RiseVm.psm1'; Class = 'runtime'; Content = "function Get-X { 1 }`n" },
    @{ Source = 'image/payload/shell/Program.cs'; Target = 'C:\RISE-build\shell\Program.cs'; Class = 'build'; Content = "class P {}`n" },
    @{ Source = 'image/build/vm/Install-Packs.ps1'; Target = 'C:\RISE-build\vm\Install-Packs.ps1'; Class = 'build'; Content = "# pakketten`n" },
    @{ Source = 'image/packs/demo/pack.json'; Target = 'C:\RISE-build\packs\demo\pack.json'; Class = 'build'; Content = "{}`n" },
    @{ Source = 'image/packs/demo/pack.json'; Target = 'C:\RISE\packs\demo\pack.json'; Class = 'runtime'; Content = "{}`n" },
    @{ Source = 'image/policy/appcontrol/block-list.json'; Target = 'C:\RISE-build\policy\appcontrol\block-list.json'; Class = 'build'; Content = "{`"blocked`":[]}`n" },
    @{ Source = 'image/config/rise-test.json'; Target = 'C:\RISE-build\config.json'; Class = 'build'; Content = "{`"appControl`":{`"mode`":`"audit`"}}`n" }
)

$workspace = New-TestWorkspace
try {
    function New-Case {
        param([string] $Name)
        $directory = Join-Path $workspace $Name
        New-Item -ItemType Directory -Path $directory | Out-Null
        $global:TestServed = @{}
        $global:TestDownloadCalls = 0
        return [pscustomobject]@{ Directory = $directory; Root = (Join-Path $directory 'RISE'); Staging = (Join-Path $directory 'RISE-build') }
    }

    function Get-Parameters {
        param([object] $Case, [object] $Manifest, [hashtable] $Extra = @{})
        $parameters = @{
            Repository = $repository; CommitSha = $commit; ManifestPath = $Manifest.Path; ManifestSha256 = $Manifest.Sha256
            Root = $Case.Root; StagingRoot = $Case.Staging; ImageVersion = '2026.12.2'; Downloader = $script:Downloader
        }
        foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
        return $parameters
    }

    Invoke-ImageTest -Name 'Payload: zonder -Apply schrijft het script niets en haalt het niets op' -Action {
        $case = New-Case 'plan'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest)
        Assert-Equal '' $result.Error 'plan-modus slaagt'
        Assert-True ($result.Output -match 'PLAN: image/payload/probe\.ps1 -> ') 'het plan noemt het bestand'
        Assert-True ($result.Output -match 'RISE payload \(PLAN\)') 'de modus staat in de uitvoer'
        Assert-Equal 0 $global:TestDownloadCalls 'niets opgehaald'
        Assert-True (-not (Test-Path -LiteralPath $case.Root)) 'de map van RISE is niet gemaakt'
        Assert-True (-not (Test-Path -LiteralPath $case.Staging)) 'de bouwmap is niet gemaakt'
    }

    Invoke-ImageTest -Name 'Payload: met -Apply komen de bestanden op de doelpaden met de goede inhoud en SHA-256' -Action {
        $case = New-Case 'apply'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
        Assert-Equal '' $result.Error 'apply slaagt'
        foreach ($file in $sources) {
            $relative = $file.Target.Substring($(if ($file.Class -eq 'build') { 'C:\RISE-build\'.Length } else { 'C:\RISE\'.Length }))
            $base = if ($file.Class -eq 'build') { $case.Staging } else { $case.Root }
            $path = Join-Path $base $relative
            Assert-True (Test-Path -LiteralPath $path) "bestand staat er: $relative"
            Assert-Equal (Get-HashHex (ConvertTo-AsciiBytes $file.Content)) (Get-HashHex ([System.IO.File]::ReadAllBytes($path))) "inhoud van $relative"
        }
        Assert-True (-not (@(Get-ChildItem -LiteralPath $case.Root -Recurse -Filter '*.rise-tmp').Count)) 'geen tijdelijke bestanden'
        $info = Get-Content -LiteralPath (Join-Path $case.Root 'build-info.json') -Raw | ConvertFrom-Json
        Assert-Equal '2026.12.2' $info.imageVersion 'build-info.json noemt de imageversie'
        Assert-Equal $commit $info.commit 'en de commit'
        Assert-True ($info.windowsBuild -match '^[0-9]+(\.[0-9]+)?$') 'en het buildnummer van Windows'
        $again = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
        Assert-Equal '' $again.Error 'een tweede keer overschrijft zonder fout'
    }

    Invoke-ImageTest -Name 'Payload: -Class runtime zet alleen wat in het image blijft; -RemoveBuildScripts ruimt de bouwmap op' -Action {
        $case = New-Case 'class'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        [void] (Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; Class = 'build' }))
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'vm\Install-Packs.ps1')) 'class build zet de bouwbestanden neer'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'probe.ps1'))) 'en niets van het image'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'build-info.json'))) 'class build schrijft geen build-info.json'
        $global:TestDownloadCalls = 0
        [void] (Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; Class = 'runtime'; RemoveBuildScripts = $true }))
        Assert-Equal 4 $global:TestDownloadCalls 'class runtime haalt alleen de runtime-bestanden op'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'bin\first-boot.ps1')) 'de scripts van RISE'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Staging 'vm'))) 'de map vm onder de bouwmap is weg'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Staging 'packs'))) 'de map packs onder de bouwmap is weg'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'shell\Program.cs')) 'de bron van de shell blijft voor de volgende stappen'
    }

    Invoke-ImageTest -Name 'Payload: -Class all -SkipBuildFolder vm,packs -Clean haalt shell, beleid, config en runtime opnieuw op en laat niets staan wat een pakket toevoegde' -Action {
        $case = New-Case 'clean'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        [void] (Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; Class = 'all' }))

        # Wat een pakket (dat als beheerder draait) kan doen: een bestand aanpassen, een bestand toevoegen, een map vervangen.
        $tampered = @(
            'bin\first-boot.ps1', 'bin\lib\RiseVm.psm1', 'probe.ps1', 'packs\demo\pack.json')
        foreach ($relative in $tampered) { [System.IO.File]::WriteAllText((Join-Path $case.Root $relative), "Write-Output 'aangepast door een pakket'`n") }
        foreach ($relative in 'shell\Program.cs', 'policy\appcontrol\block-list.json', 'config.json') { [System.IO.File]::WriteAllText((Join-Path $case.Staging $relative), "aangepast door een pakket`n") }
        [System.IO.File]::WriteAllText((Join-Path $case.Root 'bin\extra.ps1'), "Write-Output 'toegevoegd'`n")
        [System.IO.File]::WriteAllText((Join-Path $case.Root 'bin\lib\extra.psm1'), "function Get-Extra { 1 }`n")
        [System.IO.File]::WriteAllText((Join-Path $case.Staging 'shell\extra.cs'), "class Extra {}`n")
        [System.IO.File]::WriteAllText((Join-Path $case.Staging 'policy\extra.xml'), "<x/>`n")
        [System.IO.File]::WriteAllText((Join-Path $case.Staging 'vm\Install-Packs.ps1'), "# door een pakket aangepast`n")
        New-Item -ItemType Directory -Path (Join-Path $case.Root 'state') | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $case.Root 'state\bewaren.txt'), "niet van de payload`n")

        $global:TestDownloadCalls = 0
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{
                Apply = $true; SkipAcl = $true; Class = 'all'; SkipBuildFolder = @('vm', 'packs'); Clean = $true })
        Assert-Equal '' $result.Error "de stap slaagt: $($result.Error)"
        Assert-Equal 7 $global:TestDownloadCalls 'alles behalve de mappen vm en packs onder de bouwmap wordt opnieuw opgehaald (4 runtime, shell, beleid en config)'
        foreach ($file in $sources) {
            if ($file.Target -match '^C:\\RISE-build\\(vm|packs)\\') { continue }
            $relative = $file.Target.Substring($(if ($file.Class -eq 'build') { 'C:\RISE-build\'.Length } else { 'C:\RISE\'.Length }))
            $path = Join-Path $(if ($file.Class -eq 'build') { $case.Staging } else { $case.Root }) $relative
            Assert-Equal (Get-HashHex (ConvertTo-AsciiBytes $file.Content)) (Get-HashHex ([System.IO.File]::ReadAllBytes($path))) "hersteld: $relative"
        }
        foreach ($extra in @((Join-Path $case.Root 'bin\extra.ps1'), (Join-Path $case.Root 'bin\lib\extra.psm1'), (Join-Path $case.Staging 'shell\extra.cs'), (Join-Path $case.Staging 'policy\extra.xml'))) {
            Assert-True (-not (Test-Path -LiteralPath $extra)) "een toegevoegd bestand is weg: $(Split-Path -Leaf $extra)"
        }
        Assert-Equal "# door een pakket aangepast`n" ([System.IO.File]::ReadAllText((Join-Path $case.Staging 'vm\Install-Packs.ps1'))) 'de map vm blijft buiten beeld: niet opnieuw opgehaald en niet verwijderd'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs\demo\pack.json')) 'de map packs onder de bouwmap blijft staan'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'state\bewaren.txt')) 'wat niet van de payload is (state), blijft staan'
        Assert-True ($result.Output -match 'OK: .*bin verwijderd \(-Clean\)') 'de uitvoer noemt wat is verwijderd'
        $info = Get-Content -LiteralPath (Join-Path $case.Root 'build-info.json') -Raw | ConvertFrom-Json
        Assert-Equal '2026.12.2' $info.imageVersion 'build-info.json is opnieuw geschreven'
    }

    Invoke-ImageTest -Name 'Payload: zonder -Apply toont -Clean wat er zou verdwijnen en doet het niets; een ongeldige mapnaam wordt geweigerd' -Action {
        $case = New-Case 'cleanplan'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        [void] (Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; Class = 'all' }))
        [System.IO.File]::WriteAllText((Join-Path $case.Root 'bin\extra.ps1'), "x`n")
        $global:TestDownloadCalls = 0
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Class = 'all'; SkipBuildFolder = @('vm', 'packs'); Clean = $true })
        Assert-Equal '' $result.Error 'het plan slaagt'
        Assert-True ($result.Output -match 'PLAN: .*\\bin verwijderen en opnieuw ophalen \(-Clean\)') 'het plan noemt de map bin'
        Assert-True ($result.Output -match 'PLAN: .*\\config\.json verwijderen') 'en het bestand config.json'
        Assert-True ($result.Output -match 'zonder de mappen vm, packs onder de bouwmap') 'en de overgeslagen mappen'
        Assert-True ($result.Output -notmatch 'PLAN: image/build/vm/Install-Packs\.ps1') 'een overgeslagen bestand staat niet in het plan'
        Assert-Equal 0 $global:TestDownloadCalls 'niets opgehaald'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'bin\extra.ps1')) 'niets verwijderd'
        $bad = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; SkipBuildFolder = @('..\RISE') })
        Assert-True ($bad.Error -match 'Ongeldige mapnaam') 'een pad als mapnaam wordt geweigerd'
    }

    Invoke-ImageTest -Name 'Payload: een afwijkende SHA-256 stopt het script; er komt niets meer op de VM' -Action {
        $case = New-Case 'hash'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $global:TestServed[(Get-RawUrl 'image/payload/scripts/first-boot.ps1')] = ConvertTo-AsciiBytes "Write-Output 'veranderd'`n"
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
        Assert-True ($result.Error -match 'SHA-256 klopt niet.*first-boot') 'het script stopt met een duidelijke melding'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'bin\first-boot.ps1'))) 'het afwijkende bestand is niet geplaatst'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'bin\first-boot.ps1.rise-tmp'))) 'ook geen tijdelijk bestand'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'bin\lib\RiseVm.psm1'))) 'de bestanden daarna worden niet meer geplaatst'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Root 'build-info.json'))) 'en er is geen build-info.json'
    }

    Invoke-ImageTest -Name 'Payload: een verkeerde SHA-256 van het manifest, een andere commit of een ontbrekend bestand wordt geweigerd' -Action {
        $case = New-Case 'manifest'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $wrong = [pscustomobject]@{ Path = $manifest.Path; Sha256 = ('0' * 64) }
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $wrong @{ Apply = $true; SkipAcl = $true })
        Assert-True ($result.Error -match 'SHA-256 van het manifest') 'de SHA-256 van het manifest moet kloppen'
        Assert-True (-not (Test-Path -LiteralPath $case.Root)) 'niets geplaatst'
        $other = New-TestManifest -Directory $case.Directory -Files $sources -Commit ('d' * 40) -Name 'other.json'
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $other @{ Apply = $true; SkipAcl = $true })
        Assert-True ($result.Error -match 'andere commit') 'het manifest hoort bij dezelfde commit'
        $global:TestServed.Clear()
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
        Assert-True ($result.Error -match '404') 'een bestand dat niet te halen is, stopt de build'
    }

    Invoke-ImageTest -Name 'Payload: doelpaden buiten C:\RISE en C:\RISE-build, met .., ADS of apparaatnaam worden geweigerd' -Action {
        $bad = @(
            'C:\Windows\System32\evil.ps1', 'C:\RISE\..\evil.ps1', 'C:\RISE-build\bin\..\..\evil.ps1', 'C:\RISE\bin\CON.ps1',
            'C:\RISE\bin\a:stream', 'D:\RISE\x.ps1', 'C:\RISEX\x.ps1', 'C:\RISE\bin\x.ps1.', 'C:\RISE\bin\.hidden', 'C:\RISE\bin\\x.ps1', 'RISE\x.ps1'
        )
        foreach ($target in $bad) {
            $case = New-Case ('bad' + [Math]::Abs($target.GetHashCode()))
            $manifest = New-TestManifest -Directory $case.Directory -Files @(@{ Source = 'image/x.ps1'; Target = $target; Class = 'runtime'; Content = "x`n" })
            $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
            Assert-True ($result.Error -match 'doelpad|Ongeldig|manifest|niet toegestane') "geweigerd: $target"
            Assert-True (-not (Test-Path -LiteralPath $case.Root)) "niets geschreven voor $target"
        }
    }

    Invoke-ImageTest -Name 'Payload: een ongeldig bronpad of een dubbel doelpad in het manifest wordt geweigerd' -Action {
        foreach ($source in @('../x.ps1', '/etc/x', 'image\x.ps1', 'image/a b.ps1')) {
            $case = New-Case ('src' + [Math]::Abs($source.GetHashCode()))
            $manifest = New-TestManifest -Directory $case.Directory -Files @(@{ Source = $source; Target = 'C:\RISE\x.ps1'; Class = 'runtime'; Content = "x`n" })
            $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
            Assert-True ($result.Error -match 'bronpad') "geweigerd: $source"
        }
        $case = New-Case 'double'
        $manifest = New-TestManifest -Directory $case.Directory -Files @(
            @{ Source = 'image/a.ps1'; Target = 'C:\RISE\x.ps1'; Class = 'runtime'; Content = "a`n" },
            @{ Source = 'image/b.ps1'; Target = 'c:\rise\X.ps1'; Class = 'runtime'; Content = "b`n" })
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true })
        Assert-True ($result.Error -match 'hetzelfde doelpad') 'twee regels met hetzelfde doelpad'
    }

    Invoke-ImageTest -Name 'Payload: parameters worden gecontroleerd, een branchnaam is geen commit' -Action {
        $case = New-Case 'params'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $base = Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true }
        $cases = @(
            @{ Key = 'CommitSha'; Value = 'main'; Pattern = 'CommitSha' },
            @{ Key = 'Repository'; Value = 'tinodo'; Pattern = 'Repository' },
            @{ Key = 'ManifestSha256'; Value = 'abc'; Pattern = 'ManifestSha256' },
            @{ Key = 'ImageVersion'; Value = 'x'; Pattern = 'imageversie' }
        )
        foreach ($item in $cases) {
            $parameters = @{}
            foreach ($key in $base.Keys) { $parameters[$key] = $base[$key] }
            $parameters[$item.Key] = $item.Value
            $result = Invoke-Script -Script $payloadScript -Parameters $parameters
            Assert-True ($result.Error -match $item.Pattern) "geweigerd: $($item.Key)"
        }
        $both = @{}
        foreach ($key in $base.Keys) { $both[$key] = $base[$key] }
        $both['ManifestUri'] = 'https://raw.githubusercontent.com/x/y/z/manifest.json'
        Assert-True ((Invoke-Script -Script $payloadScript -Parameters $both).Error -match 'precies een') 'precies een van ManifestPath en ManifestUri'
        $plain = @{}
        foreach ($key in $base.Keys) { if ($key -ne 'ManifestPath') { $plain[$key] = $base[$key] } }
        $plain['ManifestUri'] = 'http://example.com/manifest.json'
        $plain['Apply'] = $true
        Assert-True ((Invoke-Script -Script $payloadScript -Parameters $plain).Error -match 'https') 'het manifest komt alleen via https'
    }

    Invoke-ImageTest -Name 'Payload: het manifest kan ook van een URL komen, met dezelfde controle op de SHA-256' -Action {
        $case = New-Case 'uri'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $manifestUrl = 'https://raw.githubusercontent.com/tinodo/rise/' + $commit + '/manifest.json'
        $global:TestServed[$manifestUrl] = [System.IO.File]::ReadAllBytes($manifest.Path)
        $parameters = Get-Parameters $case $manifest @{ Apply = $true; SkipAcl = $true; ManifestUri = $manifestUrl }
        $parameters.Remove('ManifestPath')
        $result = Invoke-Script -Script $payloadScript -Parameters $parameters
        Assert-Equal '' $result.Error 'download van het manifest slaagt'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Root 'probe.ps1')) 'de bestanden staan er'
        $case2 = New-Case 'uri2'
        $global:TestServed[$manifestUrl] = ConvertTo-AsciiBytes '{ "schemaVersion": 1 }'
        $parameters2 = Get-Parameters $case2 $manifest @{ Apply = $true; SkipAcl = $true; ManifestUri = $manifestUrl }
        $parameters2.Remove('ManifestPath')
        Assert-True ((Invoke-Script -Script $payloadScript -Parameters $parameters2).Error -match 'SHA-256 van het manifest') 'een andere inhoud wordt geweigerd'
    }

    Invoke-ImageTest -Name 'Payload: de rechten zijn SYSTEM en beheerders volledig, gebruikers alleen lezen en uitvoeren' -Action {
        $case = New-Case 'acl'
        $manifest = New-TestManifest -Directory $case.Directory -Files $sources
        $result = Invoke-Script -Script $payloadScript -Parameters (Get-Parameters $case $manifest @{ Apply = $true })
        try {
            Assert-Equal '' $result.Error 'apply met rechten slaagt'
            $acl = Get-Acl -LiteralPath $case.Root
            Assert-True $acl.AreAccessRulesProtected 'overerving staat uit'
            $bySid = @{}
            foreach ($rule in $acl.Access) { $bySid[$rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value] = $rule }
            Assert-Equal 3 $bySid.Count 'drie regels: SYSTEM, beheerders en gebruikers'
            $full = [System.Security.AccessControl.FileSystemRights]::FullControl
            Assert-True (($bySid['S-1-5-18'].FileSystemRights -band $full) -eq $full) 'SYSTEM heeft volledige controle'
            Assert-True (($bySid['S-1-5-32-544'].FileSystemRights -band $full) -eq $full) 'beheerders hebben volledige controle'
            $users = $bySid['S-1-5-32-545'].FileSystemRights
            $readExecute = [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
            Assert-True (($users -band $readExecute) -eq $readExecute) 'gebruikers lezen en voeren uit'
            foreach ($right in 'WriteData', 'AppendData', 'WriteAttributes', 'WriteExtendedAttributes', 'Delete', 'DeleteSubdirectoriesAndFiles', 'ChangePermissions', 'TakeOwnership') {
                Assert-True (($users -band [System.Security.AccessControl.FileSystemRights]::$right) -eq 0) "gebruikers hebben geen recht $right"
            }
            $stagingAcl = Get-Acl -LiteralPath $case.Staging
            $stagingSids = @($stagingAcl.Access | ForEach-Object { $_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value })
            Assert-True ($stagingSids -notcontains 'S-1-5-32-545') 'gebruikers komen niet in de bouwmap'
        }
        finally {
            Reset-TestAcl -Path $case.Root
            Reset-TestAcl -Path $case.Staging
        }
    }

    function New-PackCase {
        param(
            [string] $Name,
            [hashtable] $Pack = @{},
            [hashtable] $LocalFiles = @{},
            [string] $InstallScript = "# installatie`n"
        )

        $case = New-Case $Name
        $packDirectory = Join-Path $case.Staging 'packs\demo'
        New-Item -ItemType Directory -Path (Join-Path $packDirectory 'files') -Force | Out-Null
        $definition = @{
            schemaVersion = 1; name = 'demo'; displayName = 'Demo'; publisher = 'Test'; version = '1.0.0'
            installDir = 'C:\Program Files\Demo'; files = @(); startFiles = @(@{ id = 'demo'; path = 'demo.exe'; displayName = 'Demo' })
            canExecuteCode = $false; updatesDisabled = $true; declares = @{}
        }
        foreach ($key in $Pack.Keys) { $definition[$key] = $Pack[$key] }
        [System.IO.File]::WriteAllText((Join-Path $packDirectory 'pack.json'), ($definition | ConvertTo-Json -Depth 8))
        [System.IO.File]::WriteAllText((Join-Path $packDirectory 'install.ps1'), $InstallScript)
        foreach ($name in $LocalFiles.Keys) {
            [System.IO.File]::WriteAllBytes((Join-Path (Join-Path $packDirectory 'files') $name), (ConvertTo-AsciiBytes $LocalFiles[$name]))
        }
        return $case
    }

    $categories = @('Services', 'ScheduledTasks', 'StartupKeys', 'LocalUsers', 'FirewallRules', 'PolicyFiles', 'Drivers', 'WmiSubscriptions', 'Executables', 'RiseAcls')
    function Reset-FakeMachine {
        $global:TestMachine = @{}
        foreach ($category in $categories) { $global:TestMachine[$category] = @() }
        $global:TestRunnerCalls = 0
        $global:TestSfcCalls = 0
        $global:TestRunnerExit = 0
        $global:TestSfcExit = 0
        $global:TestSfcLog = @()
        $global:TestInstallEffect = { }
    }
    function Get-FakeProvider {
        $provider = @{}
        foreach ($category in $categories) {
            $provider[$category] = [scriptblock]::Create("`$global:TestMachine['$category']")
        }
        return $provider
    }
    $runner = { param($PackDirectory, $TimeoutMinutes) $global:TestRunnerCalls++; & $global:TestInstallEffect; return $global:TestRunnerExit }
    $sfc = { $global:TestSfcCalls++; return $global:TestSfcExit }
    $sfcEvidence = { param($Since) return [pscustomobject]@{ Log = $global:TestSfcLog; State = 'RebootPending nee' } }
    $sfcViolation = '2026-12-31 03:20:11, Info                  CSI    000000f2 [SR] Cannot repair member file [l:24{12}]"utc.app.json" of Microsoft-Windows-Unified-Telemetry-Client, version 10.0.26100.1'
    function Get-PackParameters {
        param([object] $Case, [hashtable] $Extra = @{}, [switch] $RealRunner)
        $parameters = @{
            Packs = @('demo'); Root = $Case.Root; StagingRoot = $Case.Staging; Provider = (Get-FakeProvider)
            PackRunner = $runner; SfcRunner = $sfc; SfcEvidence = $sfcEvidence; SfcRetrySeconds = 0; Downloader = $script:Downloader
        }
        # Zonder PackRunner draait het script zijn echte uitvoerder: install.ps1 in een eigen Windows PowerShell-proces.
        if ($RealRunner) { $parameters.Remove('PackRunner') }
        foreach ($key in $Extra.Keys) { $parameters[$key] = $Extra[$key] }
        return $parameters
    }

    Invoke-ImageTest -Name 'Pakketten: zonder -Apply voert het script niets uit en leest het geen inventaris' -Action {
        Reset-FakeMachine
        $case = New-PackCase 'pplan'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case)
        Assert-Equal '' $result.Error 'plan-modus slaagt'
        Assert-True ($result.Output -match 'PLAN: inventaris vooraf') 'het plan noemt de inventaris'
        Assert-True ($result.Output -match 'PLAN: sfc /verifyonly') 'en sfc'
        Assert-Equal 0 $global:TestRunnerCalls 'install.ps1 is niet uitgevoerd'
        Assert-Equal 0 $global:TestSfcCalls 'sfc is niet uitgevoerd'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs\demo\pack.json')) 'de pakketbestanden zijn niet verwijderd'
        $missing = New-Case 'pplan2'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $missing)
        Assert-Equal '' $result.Error 'ook zonder pakketmap toont plan-modus het plan'
        Assert-True ($result.Output -match 'staat nog niet in') 'met de opmerking dat Install-Payload.ps1 het pakket neerzet'
    }

    Invoke-ImageTest -Name 'Pakketten: een pakket dat alleen noemt wat het doet, slaagt; daarna is de pakketmap weg' -Action {
        Reset-FakeMachine
        $case = New-PackCase 'pgood' -Pack @{ declares = @{ services = @('DemoSvc'); firewallRules = @('Demo licentie') } }
        $global:TestInstallEffect = {
            $global:TestMachine['Services'] = @('DemoSvc|Auto|c:\program files\demo\svc.exe')
            $global:TestMachine['FirewallRules'] = @('Demo licentie|Outbound|Allow|True|{g}')
        }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'het pakket slaagt'
        Assert-Equal 1 $global:TestRunnerCalls 'install.ps1 een keer uitgevoerd'
        Assert-Equal 1 $global:TestSfcCalls 'sfc een keer uitgevoerd'
        Assert-True ($result.Output -match 'alleen genoemde wijzigingen') 'de uitvoer zegt het'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Staging 'packs'))) 'de pakketbestanden zijn verwijderd'
    }

    Invoke-ImageTest -Name 'Pakketten: een programma onder C:\ProgramData dat het pakket met zijn exacte pad noemt (declares.executables) slaagt; een tweede programma in die map laat de build mislukken' -Action {
        $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
        Reset-FakeMachine
        $case = New-PackCase 'pexe' -Pack @{ declares = @{ executables = @($integrator) } }
        $global:TestInstallEffect = { $global:TestMachine['Executables'] = @('exe:C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe|6844752') }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'het pakket slaagt'
        Assert-True ($result.Output -match 'alleen genoemde wijzigingen gedaan \(1 genoemd\)') 'het programma telt als genoemde wijziging'
        Assert-Equal 1 $global:TestSfcCalls 'sfc draait daarna'

        Reset-FakeMachine
        $case = New-PackCase 'pexe2' -Pack @{ declares = @{ executables = @($integrator) } }
        $global:TestInstallEffect = {
            $global:TestMachine['Executables'] = @(
                'exe:C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe|6844752',
                'exe:C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\andere.exe|5')
        }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'wijzigingen gedaan die het niet noemt: 1 stuks') 'het tweede programma is een fout'
        Assert-True ($result.Output -match 'FOUT: Ongenoemde wijziging in programma''s buiten Program Files: toegevoegd exe:C:\\ProgramData\\Microsoft\\ClickToRun\\.*andere\.exe') 'de melding noemt het'
        Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een mislukte inventaris'
    }

    Invoke-ImageTest -Name 'Pakketten: bestanden in de Package Cache (declares.packageCache) slagen als alleen beheerders ze kunnen wijzigen; anders mislukt de build met alle regels en daarna een overzicht van alles in een keer' -Action {
        $names = @('VC_redist.x86.exe', 'VC_redist.x64.exe', 'vc_runtimeMinimum_x86.msi', 'vc_runtimeMinimum_x64.msi', 'vc_runtimeAdditional_x86.msi', 'vc_runtimeAdditional_x64.msi')
        $global:TestCacheItems = @(
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000101}\VC_redist.x86.exe|629528',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000102}\VC_redist.x64.exe|630176',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000201}v14.50.35719\packages\vcRuntimeMinimum_x86\vc_runtimeMinimum_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000202}v14.50.35719\packages\vcRuntimeMinimum_amd64\vc_runtimeMinimum_x64.msi|212992',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000203}v14.50.35719\packages\vcRuntimeAdditional_x86\vc_runtimeAdditional_x86.msi|204800',
            'exe:C:\ProgramData\Package Cache\{00000000-0000-0000-0000-000000000204}v14.50.35719\packages\vcRuntimeAdditional_amd64\vc_runtimeAdditional_x64.msi|212992')

        # Alleen beheerders kunnen de bestanden wijzigen: het pakket slaagt, ook met de bestandsnamen in andere hoofdletters.
        Reset-FakeMachine
        $case = New-PackCase 'pcache' -Pack @{ declares = @{ packageCache = @($names | ForEach-Object { $_.ToUpperInvariant() }) } }
        $global:TestInstallEffect = { $global:TestMachine['Executables'] = $global:TestCacheItems }
        $provider = Get-FakeProvider
        $provider['PackageCacheAcl'] = { param($Path, $Root) return @() }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true; Provider = $provider })
        Assert-Equal '' $result.Error ('het pakket slaagt: ' + $result.Output)
        Assert-True ($result.Output -match 'alleen genoemde wijzigingen gedaan \(6 genoemd\)') 'zes genoemde wijzigingen'
        Assert-Equal 1 $global:TestSfcCalls 'sfc draait daarna'

        # Zonder verklaring: elke melding per stuk, daarna het overzicht (als laatste, vlak voor de fout).
        Reset-FakeMachine
        $case = New-PackCase 'pcache2'
        $global:TestInstallEffect = { $global:TestMachine['Executables'] = $global:TestCacheItems }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'wijzigingen gedaan die het niet noemt: 6 stuks') 'zes ongenoemde wijzigingen'
        Assert-Equal 6 ([regex]::Matches($result.Output, 'FOUT: Ongenoemde wijziging in programma''s buiten Program Files: toegevoegd exe:C:\\ProgramData\\Package Cache\\')).Count 'een regel per stuk'
        Assert-True ($result.Output -match 'declares\.packageCache van pack\.json') 'de melding zegt hoe je het noemt'
        $lastItem = $result.Output.LastIndexOf('FOUT: Ongenoemde wijziging')
        $summary = $result.Output.IndexOf('OVERZICHT ongenoemd (alles in een keer): 6 stuks in 1 groep')
        Assert-True ($summary -gt $lastItem) 'het overzicht staat na de laatste regel per stuk'
        Assert-True ($result.Output -match "(?m)^  programma's buiten Program Files toegevoegd, C:\\ProgramData\\Package Cache \(6\): [^;\r\n]+; [^;\r\n]+; [^;\r\n]+; en 3 meer\r?$") "de groep met het aantal en een paar namen`n$($result.Output)"
        Assert-True ($result.Output.Substring($summary) -notmatch '0000-0000') 'geen GUID in het overzicht'
        Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een mislukte inventaris'

        # Een schrijfrecht voor Users op de map: de bestandsnaam is genoemd, maar het bestand telt niet als genoemd, en de melding zegt waarom.
        Reset-FakeMachine
        $case = New-PackCase 'pcache3' -Pack @{ declares = @{ packageCache = $names } }
        $global:TestInstallEffect = { $global:TestMachine['Executables'] = $global:TestCacheItems }
        $provider = Get-FakeProvider
        $provider['PackageCacheAcl'] = { param($Path, $Root) return @(($Root + ': Users kan schrijven (Modify)')) }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true; Provider = $provider })
        Assert-True ($result.Error -match 'wijzigingen gedaan die het niet noemt: 6 stuks') 'zes ongenoemde wijzigingen door de rechten'
        Assert-True ($result.Output -match 'declares\.packageCache, maar niet alleen beheerders kunnen dit bestand of een map erboven wijzigen: C:\\ProgramData\\Package Cache: Users kan schrijven \(Modify\)') 'de melding noemt het probleem met de rechten'
        Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een mislukte inventaris'
    }

    Invoke-ImageTest -Name 'Pakketten: werk van Windows zelf (BITS wisselt van starttype) laat de build niet mislukken en staat als INFO in de uitvoer, met voor en na, en als WAARSCHUWING met de naam en de overgang' -Action {
        Reset-FakeMachine
        $bits = 'BITS|{0}|C:\Windows\System32\svchost.exe -k netsvcs -p|LocalSystem'
        $global:TestMachine['Services'] = @(($bits -f 'Auto'))
        $case = New-PackCase 'pdrift'
        $global:TestInstallEffect = { $global:TestMachine['Services'] = @('BITS|Manual|C:\Windows\System32\svchost.exe -k netsvcs -p|LocalSystem') }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'het pakket slaagt: het pakket deed niets'
        Assert-True ($result.Output -match 'INFO: Windows zelf wijzigde services: voor: BITS\|Auto\|') 'de uitvoer zegt wat is genegeerd, met de ruwe tekst van voor'
        Assert-True ($result.Output -match 'na: BITS\|Manual\|C:\\Windows\\System32\\svchost\.exe -k netsvcs -p\|LocalSystem') 'en van na'
        Assert-True ($result.Output -match 'alleen genoemde wijzigingen gedaan \(0 genoemd\)') 'het pakket noemt niets en deed niets'
        $warnings = @($result.Output -split "\r?\n" | Where-Object { $_ -cmatch '^WAARSCHUWING: Windows zelf wijzigde' })
        Assert-Equal 2 $warnings.Count 'als WAARSCHUWING bij de vergelijking en nog een keer aan het eind, zodat de samenvatting haar houdt'
        Assert-Equal 'WAARSCHUWING: Windows zelf wijzigde services BITS: starttype Auto -> Manual tijdens pakket demo; toegestaan door een exacte regel van Inventory.ps1, geen werk van het pakket' $warnings[0] 'met de naam, de overgang en het pakket'
        Assert-True ($warnings[0].Length -lt 240 -and $warnings[0] -notmatch '[^\x20-\x7E]') 'ASCII en korter dan de 240 tekens die de samenvatting toont'
        Assert-True ($result.Output.IndexOf('RISE pakketten klaar.') -gt $result.Output.LastIndexOf('WAARSCHUWING: Windows zelf wijzigde')) 'de afsluitende regel blijft de laatste'
        Assert-Equal 1 $global:TestSfcCalls 'sfc draait daarna'

        # Hetzelfde met een pakket dat het pad van BITS verandert: dat blijft een fout en de melding toont voor en na.
        Reset-FakeMachine
        $global:TestMachine['Services'] = @(($bits -f 'Auto'))
        $case = New-PackCase 'pdrift2'
        $global:TestInstallEffect = { $global:TestMachine['Services'] = @('BITS|Manual|C:\Tools\evil.exe|LocalSystem') }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'wijzigingen gedaan die het niet noemt: 2 stuks') 'een ander pad is een fout'
        Assert-True ($result.Output -match 'FOUT: Ongenoemde wijziging in services: toegevoegd BITS\|Manual\|C:\\Tools\\evil\.exe\|LocalSystem \(voor: BITS\|Auto\|C:\\Windows\\System32\\svchost\.exe -k netsvcs -p\|LocalSystem\)') 'de melding toont de nieuwe tekst en wat er voor stond'
        Assert-True ($result.Output -match 'FOUT: Ongenoemde wijziging in services: verwijderd BITS\|Auto\|.*\(na: BITS\|Manual\|C:\\Tools\\evil\.exe\|LocalSystem\)') 'en de oude tekst en wat er nu staat'
        Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een mislukte inventaris'
    }

    Invoke-ImageTest -Name 'Pakketten: elke ongenoemde wijziging laat de build mislukken, in elke categorie' -Action {
        $effects = @(
            @{ Category = 'Services'; Item = 'Evil|Auto|x'; Label = 'services' },
            @{ Category = 'ScheduledTasks'; Item = '\Evil|x'; Label = 'geplande taken' },
            @{ Category = 'StartupKeys'; Item = 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run\Evil|x'; Label = 'opstartsleutels' },
            @{ Category = 'LocalUsers'; Item = 'user:evil|True'; Label = 'lokale gebruikers' },
            @{ Category = 'FirewallRules'; Item = 'Evil|Outbound|Allow|True|{g}'; Label = 'firewallregels' },
            @{ Category = 'PolicyFiles'; Item = 'c:\windows\system32\grouppolicy\machine\registry.pol|aa'; Label = 'beleidsbestanden' },
            @{ Category = 'Drivers'; Item = 'evildrv|x.sys'; Label = 'drivers' },
            @{ Category = 'WmiSubscriptions'; Item = '__EventFilter:Evil'; Label = 'WMI-abonnementen' },
            @{ Category = 'Executables'; Item = 'exe:C:\Tools\evil.exe|1'; Label = 'programma' },
            @{ Category = 'RiseAcls'; Item = 'c:\rise|D:P(A;;FA;;;BU)'; Label = 'RISE-mappen' }
        )
        foreach ($effect in $effects) {
            Reset-FakeMachine
            $case = New-PackCase ('pbad' + $effect.Category)
            $global:TestEffect = $effect
            $global:TestInstallEffect = { $global:TestMachine[$global:TestEffect.Category] = @($global:TestEffect.Item) }
            $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
            Assert-True ($result.Error -match 'wijzigingen gedaan die het niet noemt') "de build mislukt voor $($effect.Category)"
            Assert-True ($result.Output -match [regex]::Escape($effect.Label)) "de melding noemt $($effect.Label)"
            Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een mislukte inventaris'
            Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs')) 'de pakketbestanden blijven staan voor onderzoek'
        }
    }

    Invoke-ImageTest -Name 'Pakketten: een fout van install.ps1, een tijdslimiet of sfc laat de build mislukken' -Action {
        Reset-FakeMachine
        $case = New-PackCase 'pexit'
        $global:TestRunnerExit = 3
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'exitcode 3') 'een fout van install.ps1'
        Reset-FakeMachine
        $case = New-PackCase 'psfc'
        $global:TestSfcExit = 1
        $global:TestSfcLog = @($sfcViolation)
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match '^sfc /verifyonly meldt schendingen \(exitcode 1\)') "sfc meldt schendingen (fout: '$($result.Error)')"
        Assert-Equal 1 $global:TestSfcCalls 'bij een genoemd bestand volgt geen tweede poging'
        Assert-True ($result.Output -match '(?m)^SFC: \[SR\] Cannot repair member file "utc\.app\.json" of Microsoft-Windows-Unified-Telemetry-Client') "het bestand staat in de uitvoer`n$($result.Output)"
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs')) 'de pakketbestanden blijven staan'
        Reset-FakeMachine
        $missing = New-Case 'pmissing'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $missing @{ Apply = $true })
        Assert-True ($result.Error -match 'ontbreekt') 'een ontbrekend pakket stopt de build'
        $case = New-PackCase 'pname' -Pack @{ name = 'ander' }
        Assert-True ((Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })).Error -match 'andere naam') 'de naam in pack.json moet kloppen'
        $case = New-PackCase 'pdir' -Pack @{ installDir = 'C:\Tools\Demo' }
        Assert-True ((Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })).Error -match 'buiten Program Files') 'installatie buiten Program Files'
        Assert-True ((Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true; Packs = @('Demo App') })).Error -match 'Ongeldige pakketnaam') 'een ongeldige pakketnaam'
    }

    Invoke-ImageTest -Name 'Pakketten: eindigt sfc /verifyonly zonder een bestand te noemen, dan volgt een nieuwe poging; alleen een schone controle telt als geslaagd' -Action {
        Reset-FakeMachine
        $case = New-PackCase 'psfcretry'
        $once = { $global:TestSfcCalls++; if ($global:TestSfcCalls -eq 1) { return 1 }; return 0 }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true; SfcRunner = $once })
        Assert-Equal '' $result.Error ('de tweede poging slaagt: ' + $result.Output)
        Assert-Equal 2 $global:TestSfcCalls 'twee pogingen'
        Assert-True ($result.Output -match 'poging 1 van 3\); over 0 seconden opnieuw') 'de uitvoer zegt dat er opnieuw wordt geprobeerd'
        $warnings = @($result.Output -split "\r?\n" | Where-Object { $_ -cmatch '^WAARSCHUWING: sfc /verifyonly slaagde pas bij poging 2;' })
        Assert-Equal 2 $warnings.Count 'als WAARSCHUWING bij de controle en nog een keer aan het eind, zodat de samenvatting haar houdt'
        Assert-True ($result.Output -match 'OK: sfc /verifyonly vond geen schendingen\.') 'de schone controle'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Staging 'packs'))) 'de pakketbestanden zijn verwijderd'

        Reset-FakeMachine
        $case = New-PackCase 'psfcnever'
        $global:TestSfcExit = 1
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match '^sfc /verifyonly kon de systeembestanden niet controleren \(exitcode 1, 3 keer geprobeerd\)') "de build stopt (fout: '$($result.Error)')"
        Assert-Equal 3 $global:TestSfcCalls 'drie pogingen'
        Assert-True ($result.Output -match '(?m)^SFC: CBS\.log: 0 keer \[SR\] Verify complete, 0 regel\(s\) over een bestand; onderhoud: RebootPending nee\r?$') "wat CBS.log en het onderhoud zeiden`n$($result.Output)"
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs')) 'de pakketbestanden blijven staan'

        # CBS.log zegt dat de controle wel is afgemaakt: dan is het geen "kon niet controleren", ook zonder genoemd bestand.
        Reset-FakeMachine
        $case = New-PackCase 'psfccomplete'
        $global:TestSfcExit = 1
        $global:TestSfcLog = @('2026-12-31 03:20:11, Info                  CSI    000000f3 [SR] Verify complete')
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match '^sfc /verifyonly meldt schendingen \(exitcode 1\)') "(fout: '$($result.Error)')"
        Assert-Equal 3 $global:TestSfcCalls 'ook dan drie pogingen: CBS.log noemt geen bestand'

        # sfc zegt zelf dat er schendingen zijn: meteen stoppen, ook als CBS.log niets noemt.
        Reset-FakeMachine
        $case = New-PackCase 'psfcsays'
        $says = { $global:TestSfcCalls++; $script:SfcLines.Add('Windows Resource Protection found integrity violations.'); return 1 }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true; SfcRunner = $says })
        Assert-True ($result.Error -match '^sfc /verifyonly meldt schendingen \(exitcode 1\)') "(fout: '$($result.Error)')"
        Assert-Equal 1 $global:TestSfcCalls 'geen tweede poging'
        Assert-True ($result.Output -match '(?m)^SFC: sfc zei: Windows Resource Protection found integrity violations\.\r?$') 'de tekst van sfc staat in de uitvoer'
    }

    Invoke-ImageTest -Name 'Pakketten: de uitvoer van sfc (UTF-16LE) en de regels van CBS.log sinds de start van de controle worden gelezen, ook terwijl Windows het logboek openhoudt' -Action {
        . $packsScript | Out-Null

        $text = "`r`nBeginning system scan.  This process will take some time.`r`n`r`nVerification 40% complete.`r`nWindows Resource Protection could not perform the requested operation.`r`n"
        $unicode = [System.Text.Encoding]::Unicode.GetBytes($text)
        foreach ($bytes in $unicode, ([byte[]] (@(0xFF, 0xFE) + $unicode)), [System.Text.Encoding]::ASCII.GetBytes($text)) {
            $lines = @(ConvertFrom-RiseSfcOutput -Bytes $bytes)
            Assert-Equal 3 $lines.Count 'drie regels zonder lege regels'
            Assert-Equal 'Windows Resource Protection could not perform the requested operation.' $lines[2] 'de tekst is leesbaar'
        }
        Assert-Equal 0 @(ConvertFrom-RiseSfcOutput -Bytes ([byte[]] @())).Count 'geen uitvoer'

        $case = New-Case 'cbs'
        New-Item -ItemType Directory -Path (Join-Path $case.Directory 'Logs\CBS') | Out-Null
        $log = Join-Path $case.Directory 'Logs\CBS\CBS.log'
        $old = '2026-12-31 02:59:59, Info                  CSI    00000001 [SR] Cannot repair member file [l:14{7}]"oud.dll" of X'
        $hashes = '2026-12-31 03:00:00, Info                  CSI    00000002 Hashes for file member \SystemRoot\WinSxS\x\a.dll do not match.'
        [System.IO.File]::WriteAllText($log, (@($old, 'korte regel [SR]', $hashes, '2026-12-31 03:00:05, Info                  CBS    Iets anders', $sfcViolation) -join "`r`n") + "`r`n")
        $writer = [System.IO.File]::Open($log, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        try {
            $evidence = Get-RiseSfcEvidence -Since ([datetime] '2026-12-31 03:00:00') -Windows $case.Directory
        }
        finally {
            $writer.Dispose()
        }
        Assert-Equal 2 @($evidence.Log).Count "alleen [SR]- en hashregels sinds de start: $($evidence.Log -join ' / ')"
        Assert-True ($evidence.State -match '^RebootPending (ja|nee), RebootInProgress (ja|nee), PackagesPending (ja|nee), pending\.xml nee, TiWorker (ja|nee)$') "de toestand: $($evidence.State)"
        Assert-Equal 2 @($evidence.Log | Where-Object { $_ -match $script:RiseSfcViolation }).Count 'beide regels tellen als genoemd bestand'
        $missing = Get-RiseSfcEvidence -Since (Get-Date) -Windows (Join-Path $case.Directory 'bestaat-niet')
        Assert-True (@($missing.Log).Count -eq 1 -and $missing.Log[0] -like 'CBS.log niet gelezen:*') 'een ontbrekend logboek is een regel, geen fout'

        $many = @($sfcViolation + ('x' * 400)) + @(1..10 | ForEach-Object { $sfcViolation -replace 'utc\.app', "bestand$_" })
        $report = @(Get-RiseSfcReport -Output @('a', 'b', 'c', 'Verification 100% complete.', 'd') -Evidence $evidence -Violations $many)
        Assert-Equal 'SFC: sfc zei: c,SFC: sfc zei: d' (@($report | Where-Object { $_ -like 'SFC: sfc zei:*' }) -join ',') 'de laatste twee regels zonder voortgang'
        $named = @($report | Where-Object { $_ -match '^SFC: \[SR\] ' })
        Assert-Equal 3 $named.Count 'hoogstens drie bestanden'
        Assert-Equal 6 $report.Count 'zes regels: samen met de zes van het omhulsel past dat in de laatste 12'
        Assert-True ($report[-1] -match '^SFC: CBS\.log: 0 keer .*, 11 regel\(s\) over een bestand; onderhoud: RebootPending ') "de samenvatting staat onderaan: $($report[-1])"
        Assert-True (@($report | Where-Object { $_.Length -gt 220 }).Count -eq 0) 'korte regels: de pijplijn kort langere regels in'
        Assert-True ($named[0] -notmatch '2026-12-31|\[l:') "zonder tijdstip en lengtes: $($named[0])"
    }

    Invoke-ImageTest -Name 'Pakketten: zonder PackRunner draait de echte uitvoerder install.ps1 in een eigen proces; de regels komen in de uitvoer, de afsluitcode is een getal en een andere code dan 0 laat de build mislukken' -Action {
        # Het echte standaardpad van Invoke-RisePackInstall (Start-Process met Windows PowerShell). Alleen de inventaris en sfc zijn nep.
        Reset-FakeMachine
        $good = "Write-Output 'regel van stdout'`nWrite-Host 'regel van host'`n[Console]::Error.WriteLine('regel van stderr')`nexit 0`n"
        $case = New-PackCase 'preal' -InstallScript $good
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case -RealRunner @{ Apply = $true })
        Assert-Equal '' $result.Error "de echte uitvoerder slaagt met afsluitcode 0 ($($result.Output))"
        foreach ($line in 'regel van stdout', 'regel van host', 'regel van stderr') {
            Assert-True ($result.Output -match "(?m)^  \| $line`$") "de regel '$line' van install.ps1 staat in de uitvoer van de stap"
        }
        Assert-True ($result.Output -match 'alleen genoemde wijzigingen') 'daarna volgt de vergelijking van de inventaris'
        Assert-Equal 0 $global:TestRunnerCalls 'de nep-uitvoerder is niet gebruikt'
        Assert-Equal 1 $global:TestSfcCalls 'sfc draait na het pakket'
        Assert-True ($result.Output -match 'RISE pakketten klaar') 'het script komt aan het einde'

        Reset-FakeMachine
        $case = New-PackCase 'preal3' -InstallScript "Write-Output 'iets ging mis'`nexit 3`n"
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case -RealRunner @{ Apply = $true })
        Assert-True ($result.Error -match 'install\.ps1 van demo eindigde met exitcode 3') "de afsluitcode staat in de melding (fout: '$($result.Error)')"
        Assert-True ($result.Output -match '(?m)^  \| iets ging mis$') 'de uitvoer van install.ps1 is ook bij een fout zichtbaar'
        Assert-Equal 0 $global:TestSfcCalls 'sfc draait niet na een fout'
        Assert-True (Test-Path -LiteralPath (Join-Path $case.Staging 'packs')) 'de pakketbestanden blijven staan voor onderzoek'

        Reset-FakeMachine
        $case = New-PackCase 'preal1' -InstallScript "throw 'installatie kapot'`n"
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case -RealRunner @{ Apply = $true })
        Assert-True ($result.Error -match 'exitcode 1') "een fout in install.ps1 geeft afsluitcode 1 (fout: '$($result.Error)')"
        Assert-True ($result.Output -match 'installatie kapot') 'met de melding van install.ps1 in de uitvoer'
    }

    Invoke-ImageTest -Name 'Pakketten: een uitvoerder geeft precies een afsluitcode terug; tekst erbij, niets, een tekst of een array laat de build stoppen, ook voor sfc' -Action {
        $bad = @(
            @{ Name = 'pc1'; Runner = { param($PackDirectory, $TimeoutMinutes) 'een regel'; 0 }; Pattern = 'install\.ps1 van demo gaf 2 waarden terug' },
            @{ Name = 'pc2'; Runner = { param($PackDirectory, $TimeoutMinutes) }; Pattern = 'install\.ps1 van demo gaf 0 waarden terug' },
            @{ Name = 'pc3'; Runner = { param($PackDirectory, $TimeoutMinutes) '0' }; Pattern = 'gaf String terug' },
            @{ Name = 'pc4'; Runner = { param($PackDirectory, $TimeoutMinutes) $null }; Pattern = 'gaf niets terug' },
            @{ Name = 'pc5'; Runner = { param($PackDirectory, $TimeoutMinutes) 0; 0 }; Pattern = 'gaf 2 waarden terug' })
        foreach ($case in $bad) {
            Reset-FakeMachine
            $pack = New-PackCase $case.Name
            $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $pack @{ Apply = $true; PackRunner = $case.Runner })
            Assert-True ($result.Error -match $case.Pattern) "$($case.Name): de uitvoerder is een fout (fout: '$($result.Error)')"
            Assert-Equal 0 $global:TestSfcCalls "$($case.Name): sfc draait niet"
        }
        Reset-FakeMachine
        $pack = New-PackCase 'pcsfc'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $pack @{ Apply = $true; SfcRunner = { 'tekst'; 0 } })
        Assert-True ($result.Error -match 'sfc /verifyonly gaf 2 waarden terug') "ook de uitvoerder van sfc (fout: '$($result.Error)')"
        Reset-FakeMachine
        $pack = New-PackCase 'pcsfc2'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $pack @{ Apply = $true; SfcRunner = { $null } })
        Assert-True ($result.Error -match 'sfc /verifyonly gaf niets terug') 'een lege afsluitcode van sfc is geen slagen'
    }

    Invoke-ImageTest -Name 'Pakketten: installatiebestanden en downloads hebben een SHA-256 die klopt, en een download gaat alleen over https' -Action {
        Reset-FakeMachine
        $good = Get-HashHex (ConvertTo-AsciiBytes 'installer')
        $case = New-PackCase 'pfile' -Pack @{ files = @(@{ name = 'setup.msi'; sha256 = $good }) } -LocalFiles @{ 'setup.msi' = 'installer' }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'een lokaal bestand met de goede SHA-256'
        Assert-True ($result.Output -match 'setup\.msi heeft de goede SHA-256') 'de uitvoer zegt het'

        Reset-FakeMachine
        $case = New-PackCase 'pfile2' -Pack @{ files = @(@{ name = 'setup.msi'; sha256 = ('0' * 64) }) } -LocalFiles @{ 'setup.msi' = 'installer' }
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'SHA-256 klopt niet') 'een verkeerde SHA-256 stopt de build'
        Assert-Equal 0 $global:TestRunnerCalls 'en install.ps1 start niet'

        Reset-FakeMachine
        $url = 'https://download.example.nl/setup.exe'
        $global:TestServed[$url] = ConvertTo-AsciiBytes 'groot'
        $case = New-PackCase 'pdownload' -Pack @{ files = @(@{ name = 'setup.exe'; sha256 = (Get-HashHex (ConvertTo-AsciiBytes 'groot')); url = $url }) }
        $global:TestServed[$url] = ConvertTo-AsciiBytes 'groot'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-Equal '' $result.Error 'een download met de goede SHA-256'
        Assert-Equal 1 $global:TestDownloadCalls 'een keer opgehaald'

        Reset-FakeMachine
        $case = New-PackCase 'pdownload2' -Pack @{ files = @(@{ name = 'setup.exe'; sha256 = ('1' * 64); url = $url }) }
        $global:TestServed[$url] = ConvertTo-AsciiBytes 'groot'
        $result = Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })
        Assert-True ($result.Error -match 'SHA-256 klopt niet') 'een afwijkende download wordt geweigerd'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $case.Staging 'packs\demo\files\setup.exe'))) 'en weggegooid'

        Reset-FakeMachine
        $case = New-PackCase 'pdownload3' -Pack @{ files = @(@{ name = 'setup.exe'; sha256 = ('1' * 64); url = 'http://download.example.nl/setup.exe' }) }
        Assert-True ((Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })).Error -match 'https') 'http wordt geweigerd'
        $case = New-PackCase 'pdownload4' -Pack @{ files = @(@{ name = '..\x.exe'; sha256 = ('1' * 64) }) }
        Assert-True ((Invoke-Script -Script $packsScript -Parameters (Get-PackParameters $case @{ Apply = $true })).Error -match 'bestandsnaam') 'een pad in de bestandsnaam wordt geweigerd'
    }

    Invoke-ImageTest -Name 'Inventaris: de eigen telling van bestanden slaat koppelingen over en geeft de grootte mee' -Action {
        . (Join-Path $vmDirectory 'Inventory.ps1')
        $case = New-Case 'files'
        $tree = Join-Path $case.Directory 'tree'
        New-Item -ItemType Directory -Path (Join-Path $tree 'sub') | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $tree 'a.exe'), 'aaaa')
        [System.IO.File]::WriteAllText((Join-Path $tree 'sub\b.exe'), 'bb')
        $link = Join-Path $tree 'link'
        cmd.exe /c mklink /J "$link" "$(Join-Path $tree 'sub')" | Out-Null
        try {
            $names = @(Get-RiseFileInfo -Path $tree -Recurse | ForEach-Object { $_.FullName.Substring($tree.Length + 1) } | Sort-Object)
            Assert-Equal 'a.exe,sub\b.exe' ($names -join ',') 'elk bestand een keer, ook met een koppeling'
            $flat = @(Get-RiseFileInfo -Path $tree | ForEach-Object { $_.Name })
            Assert-Equal 'a.exe' ($flat -join ',') 'zonder -Recurse alleen de map zelf'
            $a = @(Get-RiseFileInfo -Path $tree | Where-Object { $_.Name -eq 'a.exe' })[0]
            Assert-Equal 4 ([int] $a.Length) 'de grootte komt mee'
        }
        finally {
            cmd.exe /c rmdir "$link" | Out-Null
        }
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
