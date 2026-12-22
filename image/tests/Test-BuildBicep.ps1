Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageBuild.Lib.ps1')

$imageRoot = Get-ImageRoot
$repositoryRoot = Get-RepositoryRoot
$bicepDirectory = Join-Path $imageRoot 'bicep'
$sha = ('a' * 40)
$now = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)

function Get-BicepParameter {
    param([Parameter(Mandatory)] [string] $Path)

    $result = @{}
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -match '^param\s+([A-Za-z0-9_]+)\s+[A-Za-z]+(\s*=\s*.*)?$') {
            $result[$Matches[1]] = [bool] $Matches[2]
        }
    }
    return $result
}

function New-TestParameterSet {
    param([object] $Config, [int] $RunAttempt = 1, [string[]] $DiskControllerTypes = @('SCSI'), [object[]] $PostPackSteps = @())

    if ($null -eq $Config) {
        $Config = Read-ImageConfig -Path 'image/config/rise-test.json'
    }
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    return New-ImageBuildParameters -Config $Config -RunId '1234567890' -RunAttempt $RunAttempt -Repository 'tinodo/rise' `
        -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) -Now $now `
        -DiskControllerTypes $DiskControllerTypes -PostPackSteps $PostPackSteps
}

Invoke-ImageTest -Name 'Bicep: elk bestand compileert met bicep build' -Action {
    $bicep = Get-Command bicep -ErrorAction SilentlyContinue
    $files = @(Get-ChildItem -LiteralPath $bicepDirectory -Filter '*.bicep' -File)
    Assert-True ($files.Count -eq 4) 'vier Bicep-bestanden: gallery, build-network, image-template en test-vm'
    if ($null -eq $bicep) {
        'SKIP: bicep ontbreekt op deze machine. De test draait wel in CI (Bicep staat op de runner).' | Out-Host
        return
    }
    foreach ($file in $files) {
        $output = @(& $bicep.Source build $file.FullName --stdout 2>&1 | ForEach-Object { $_.ToString() })
        $exit = $LASTEXITCODE
        $diagnostics = @($output | Where-Object { $_ -match '\) : (Error|Warning) ' })
        foreach ($line in $diagnostics) {
            ('bicep ' + $file.Name + ': ' + ($line -replace [regex]::Escape($bicepDirectory + '\'), '')) | Out-Host
        }
        $errors = @($diagnostics | Where-Object { $_ -match '\) : Error ' })
        Assert-True ($exit -eq 0 -and $errors.Count -eq 0) "bicep build slaagt voor $($file.Name)"
    }
    "Bicep $(@(& $bicep.Source --version) -join ' ') heeft $($files.Count) bestanden gecompileerd." | Out-Host
}

Invoke-ImageTest -Name 'Bicep: de gegenereerde parameters passen bij de parameters van de bestanden' -Action {
    $set = New-TestParameterSet
    $template = Get-BicepParameter -Path (Join-Path $bicepDirectory 'image-template.bicep')
    $gallery = Get-BicepParameter -Path (Join-Path $bicepDirectory 'gallery.bicep')
    $network = Get-BicepParameter -Path (Join-Path $bicepDirectory 'build-network.bicep')
    $testVm = Get-BicepParameter -Path (Join-Path $bicepDirectory 'test-vm.bicep')
    Assert-True ($template.Count -ge 20) 'de parameters van het sjabloon zijn gelezen'

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $settings = Get-PostBuildSettings -Config $config
    $plan = @(Get-TestVmPlan -Config $config -Settings $settings)[0]
    $sample = 'Voorbeeld' + '-wachtwoord-1'
    $vmArguments = @{
        Plan = $plan; Settings = $settings; ImageDefinitionName = $config.imageDefinition; ImageVersion = '2026.12.2'
        Tags = $set.RunResourceGroupTags; ProfileJson = '{}'; AdminPassword = $sample
    }
    $pairs = @(
        @{ Name = 'sjabloon'; Declared = $template; Supplied = @($set.Template.Keys) },
        @{ Name = 'gallery'; Declared = $gallery; Supplied = @($set.Galleries[0].Parameters.Keys) },
        @{ Name = 'netwerk'; Declared = $network; Supplied = @($set.Network.Parameters.Keys) },
        @{ Name = 'test-VM (fase VM)'; Declared = $testVm; Supplied = @((New-TestVmParameters @vmArguments -Phase Vm).Keys) },
        @{ Name = 'test-VM (fase Entra)'; Declared = $testVm; Supplied = @((New-TestVmParameters @vmArguments -Phase Entra).Keys) }
    )
    foreach ($pair in $pairs) {
        foreach ($key in $pair.Supplied) {
            Assert-True ($pair.Declared.ContainsKey($key)) "parameter $key bestaat in het Bicep-bestand van het $($pair.Name)"
        }
        foreach ($key in $pair.Declared.Keys) {
            if (-not $pair.Declared[$key]) {
                Assert-True ($pair.Supplied -contains $key) "de verplichte parameter $key van het $($pair.Name) wordt meegegeven"
            }
        }
    }
}

Invoke-ImageTest -Name 'Bicep: de test-VM volgt de eisen van paragraaf 8 en heeft geen route van buiten' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'test-vm.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    Assert-True ($text -match "securityType: 'TrustedLaunch'") 'Trusted Launch'
    Assert-True ($text -match 'secureBootEnabled: true') 'Secure Boot'
    Assert-True ($text -match 'vTpmEnabled: true') 'vTPM'
    Assert-True ($text -match "licenseType: 'Windows_Client'") 'licentietype Windows_Client'
    Assert-True ($text -match "identity: \{\s*type: 'SystemAssigned'\s*\}") 'een systeemtoegewezen identiteit'
    Assert-True ($text -notmatch 'UserAssigned') 'geen identiteit van de gebruiker'
    Assert-True ($text -notmatch 'Microsoft\.Authorization') 'de identiteit krijgt geen enkele rol'
    Assert-True ($text -match "publisher: 'Microsoft\.Azure\.ActiveDirectory'" -and $text -match "type: 'AADLoginForWindows'") 'de extensie AADLoginForWindows'
    Assert-True ($text -match 'Microsoft\.Network/natGateways') 'NAT gateway voor het uitgaande verkeer'
    Assert-True ($text -match 'defaultOutboundAccess: false') 'geen standaard uitgaande verbinding'
    Assert-True ($text -match 'Microsoft\.Network/networkSecurityGroups') 'het subnet krijgt een NSG'
    Assert-True ($text -match 'securityRules: \[\]') 'de NSG heeft geen eigen regels'
    Assert-True ($text -notmatch "access: 'Allow'") 'geen regel die verkeer van buiten toelaat'
    $publicIpUses = @([regex]::Matches($text, 'publicIPAddress\b'))
    Assert-Equal 0 $publicIpUses.Count 'de netwerkkaart van de VM verwijst niet naar een openbaar IP-adres'
    Assert-True ($text -notmatch 'Microsoft\.DesktopVirtualization') 'geen AVD-registratie: er is geen host pool in deze test'
    Assert-True ($text -match "deleteOption: 'Delete'") 'de schijf en de netwerkkaart verdwijnen met de VM'
    Assert-True ($text -match 'galleries/images/versions') 'de VM komt uit een exacte versie in de gallery'
    Assert-True ($text -notmatch '/latest|''latest''') 'nooit latest'
    Assert-True ($text -match 'userData: empty\(profileJson\)') 'het profiel gaat in de userData'
}

Invoke-ImageTest -Name 'Parameters: bevatten geen ID''s en geen subscription uit de omgeving' -Action {
    $previous = $env:AZURE_SUBSCRIPTION_ID
    try {
        $env:AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000123'
        $set = New-TestParameterSet
        $texts = @(
            (ConvertTo-DeploymentParameterFile -Parameters $set.Template),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Galleries[0].Parameters),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Galleries[1].Parameters),
            (ConvertTo-DeploymentParameterFile -Parameters $set.Network.Parameters),
            ($set.RunResourceGroupTags | ConvertTo-Json)
        )
        foreach ($text in $texts) {
            Assert-True (-not (Test-TextContainsGuid -Text $text)) 'geen GUID in de uitvoer'
            Assert-True (-not $text.Contains('subscriptions/')) 'geen resource-ID met subscriptions/ in de uitvoer'
        }
    }
    finally {
        $env:AZURE_SUBSCRIPTION_ID = $previous
    }
}

Invoke-ImageTest -Name 'Parameters: namen, tags, regio''s en uitvoer per gallery' -Action {
    $set = New-TestParameterSet
    Assert-Equal 'rg-riseproof-image-1234567890' $set.RunResourceGroup 'naam van de resource group van de run'
    Assert-True ($set.RunResourceGroup.StartsWith('rg-rise')) 'de IT_-groep begint dan met IT_rg-rise'
    Assert-Equal 'rise' $set.RunResourceGroupTags['rise-owner'] 'tag rise-owner'
    Assert-Equal 'rise' $set.RunResourceGroupTags['workload'] 'tag workload'
    Assert-Equal '2026-12-22T04:00:00Z' $set.RunResourceGroupTags['delete-after'] 'delete-after is acht uur later, voor het verwijderscript'
    Assert-Equal 'westeurope' $set.Location 'het sjabloon staat in de regio van de primaire gallery'
    Assert-Equal 2 $set.Galleries.Count 'twee galleries'
    Assert-Equal 2 @($set.Template.galleries).Count 'twee uitvoeren in het sjabloon'
    Assert-Equal 'swedencentral' $set.Galleries[1].Parameters.location 'de tweede gallery staat in de reserveregio'
    Assert-Equal 'rg-rise-gallery-standby' $set.Template.galleries[1].resourceGroup 'resource group van de tweede gallery'
    Assert-Equal 'it-rise' $set.TemplateName 'korte sjabloonnaam, zodat de naam van de IT_-groep past'
    Assert-Equal 'rg-rise-aib-we' $set.Template.aibIdentityResourceGroup 'resource group van de identiteit van Image Builder'
    Assert-Equal 'id-rise-aib' $set.Template.aibIdentityName 'identiteit van Image Builder'
    Assert-True ($set.Template.excludeFromLatest -eq $true) 'een nieuwe versie telt niet mee als latest tot de tests geslaagd zijn'
    Assert-True ($set.Template.payloadScriptUri -ceq "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Install-Payload.ps1") 'script uit raw.githubusercontent.com bij de vaste commit'
    Assert-Equal 'rg-riseproof-image-1234567890-2' (New-TestParameterSet -RunAttempt 2).RunResourceGroup 'een tweede poging krijgt een eigen groep'
}

Invoke-ImageTest -Name 'Parameters: netwerk managed laat het netwerk weg en SCSI is de standaard' -Action {
    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.network = [pscustomobject]@{ mode = 'managed' }
    $set = New-TestParameterSet -Config $config
    Assert-True ($null -eq $set.Network) 'geen netwerk bij mode managed'
    Assert-True (-not $set.Template.Contains('virtualNetworkName')) 'geen subnets in het sjabloon'
    Assert-Equal 'SCSI' ($set.Galleries[0].Parameters.diskControllerTypes -join ',') 'standaard alleen SCSI'
    $nvme = New-TestParameterSet -DiskControllerTypes @('SCSI', 'NVMe')
    Assert-Equal 'SCSI,NVMe' ($nvme.Galleries[0].Parameters.diskControllerTypes -join ',') 'NVMe alleen als de parameter het zegt'
    Assert-Throws { New-TestParameterSet -DiskControllerTypes @('NVMe') } 'SCSI hoort altijd' 'SCSI blijft verplicht'
    Assert-Throws { New-TestParameterSet -DiskControllerTypes @('SCSI', 'IDE') } 'Onbekende schijfcontroller' 'onbekende controller'
}

Invoke-ImageTest -Name 'Parameters: stappen na de pakketten komen in volgorde in het sjabloon, elk als File-stap en PowerShell-stap' -Action {
    $steps = @(
        [pscustomobject]@{ name = 'beleid'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/policy.ps1"; sha256Checksum = ('c' * 64) },
        [pscustomobject]@{ name = 'lockdown'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/lockdown.ps1"; sha256Checksum = ('d' * 64) }
    )
    $set = New-TestParameterSet -PostPackSteps $steps
    Assert-True (-not $set.Template.Contains('postPackSteps')) 'het sjabloon krijgt geen kale stappen meer: scriptUri kan geen argumenten krijgen'
    Assert-Equal 4 @($set.Template.postPackCustomizers).Count 'twee stappen zijn vier stappen in het sjabloon'
    Assert-Equal 'file-beleid,beleid,file-lockdown,lockdown' (@($set.Template.postPackCustomizers | ForEach-Object { $_['name'] }) -join ',') 'volgorde: bestand, dan aanroep'
    Assert-Equal 'lockdown' $set.Template.postPackCustomizers[3]['name'] 'de lockdown is de laatste stap'
}

Invoke-ImageTest -Name 'Bicep: het sjabloon heeft de stappen van besluit 13 in volgorde en geen herstart na de lockdown' -Action {
    $text = (Get-Content -LiteralPath (Join-Path $bicepDirectory 'image-template.bicep') | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
    $order = @('restart-before-updates', 'windows-update', 'restart-after-updates', 'file-install-payload', 'install-payload',
        'install-packs', 'file-install-payload-final', 'install-payload-final')
    $last = -1
    foreach ($name in $order) {
        $index = $text.IndexOf("name: '$name'")
        Assert-True ($index -gt $last) "stap $name staat op de goede plek"
        $last = $index
    }
    Assert-True ($text.IndexOf('concat(updateCustomizers, afterUpdateCustomizers, installCustomizers, postPackCustomizers)') -gt $last) 'het buildnummer wordt na Windows Update gecontroleerd en de stappen na de pakketten komen na de pakketten'
    Assert-True ($text -notmatch 'stagingResourceGroup:') 'Image Builder maakt de staging-groep zelf'
    Assert-True ($text -match "type: 'WindowsUpdate'") 'Windows Update'
    Assert-True ($text -notmatch 'userAssignedIdentities:\s*\[') 'de build-VM krijgt geen eigen identiteit'
    Assert-True ($text -notmatch 'vmProfile:[\s\S]{0,400}userAssignedIdentities') 'vmProfile heeft geen userAssignedIdentities'
    Assert-True ($text -notmatch '-SkipAcl') 'het sjabloon slaat de rechten nooit over'
}

Invoke-ImageTest -Name 'Bicep: de gallery is Gen2, gegeneraliseerd en TrustedLaunchSupported, zonder slot' -Action {
    $text = Get-Content -LiteralPath (Join-Path $bicepDirectory 'gallery.bicep') -Raw
    Assert-True ($text -match "hyperVGeneration: 'V2'") 'Gen2'
    Assert-True ($text -match "osState: 'Generalized'") 'gegeneraliseerd'
    Assert-True ($text -match "value: 'TrustedLaunchSupported'") 'TrustedLaunchSupported'
    Assert-True ($text -notmatch 'Microsoft.Authorization/locks') 'het slot maakt de eenmalige installatie, niet dit bestand'
    $network = Get-Content -LiteralPath (Join-Path $bicepDirectory 'build-network.bicep') -Raw
    Assert-True ($network -match 'Microsoft.Network/natGateways') 'NAT gateway voor uitgaand verkeer'
    Assert-True ($network -match 'Microsoft.ContainerInstance/containerGroups') 'het ACI-subnet is gedelegeerd'
    Assert-True ($network -notmatch "access: 'Allow'") 'de NSG-groepen hebben geen eigen regels die iets toelaten'
}

Invoke-ImageTest -Name 'Bicep: elk subnet heeft in dezelfde aanvraag een NSG (beleid van de landing zones weigert anders het netwerk)' -Action {
    $files = @(Get-ChildItem -LiteralPath $bicepDirectory -Filter '*.bicep' -File)
    $withNetwork = 0
    foreach ($file in $files) {
        $text = (Get-Content -LiteralPath $file.FullName | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
        if ($text -notmatch 'Microsoft\.Network/virtualNetworks@') { continue }
        $withNetwork++
        $subnets = @([regex]::Matches($text, 'addressPrefix: ')).Count
        $groups = @([regex]::Matches($text, 'networkSecurityGroup: \{')).Count
        Assert-True ($subnets -ge 1) "$($file.Name): het netwerk heeft subnets"
        Assert-Equal $subnets $groups "$($file.Name): elk subnet verwijst in dezelfde aanvraag naar een NSG"
        Assert-True ($text -match 'Microsoft\.Network/networkSecurityGroups@') "$($file.Name): de NSG staat in dit bestand"
    }
    Assert-Equal 2 $withNetwork 'het bouwnetwerk en het testnetwerk zijn gecontroleerd'
}

Invoke-ImageTest -Name 'Versienummer: jjjj.m.n zonder voorloopnul, over beide galleries' -Action {
    Assert-Equal '2026.12.1' (Get-NextImageVersion -ExistingVersions @() -Now $now) 'eerste versie van de maand'
    Assert-Equal '2026.12.3' (Get-NextImageVersion -ExistingVersions @('2026.12.1', '2026.12.2', '2026.11.9') -Now $now) 'volgende nummer'
    Assert-Equal '2026.12.8' (Get-NextImageVersion -ExistingVersions @('2026.12.7', '0.24105.52755', '1.0.0') -Now $now) 'andere nummers tellen niet mee'
    Assert-Equal '2027.1.1' (Get-NextImageVersion -ExistingVersions @('2026.12.9') -Now ([datetime]::Parse('2027-01-03T00:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)))  'nieuwe maand begint weer bij 1'
    Assert-Equal '2026.2.2' (Get-NextImageVersion -ExistingVersions @('2026.02.1') -Now ([datetime]::Parse('2026-02-10T00:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal))) 'een voorloopnul telt mee'
    $artifact = Get-VersionFromArtifactId -ArtifactId '/subscriptions/x/resourceGroups/r/providers/Microsoft.Compute/galleries/g1/images/def/versions/2026.12.2'
    Assert-Equal 'g1' $artifact.Gallery 'gallery uit het artifact-ID'
    Assert-Equal '2026.12.2' $artifact.Version 'versie uit het artifact-ID'
    Assert-True ($null -eq (Get-VersionFromArtifactId -ArtifactId 'niets')) 'onleesbaar ID geeft niets'
}

Invoke-ImageTest -Name 'Configuratie: het voorbeeld voor het testsubscription en de regels van de controle' -Action {
    $text = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw
    Assert-True (-not (Test-TextContainsGuid -Text $text)) 'de configuratie noemt geen ID''s'
    $config = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
    Assert-Equal 'rg-rise-gallery-primary' $config.galleries[0].resourceGroup 'primaire gallery'
    Assert-Equal 'rise_exam_standby' $config.galleries[1].name 'reservegallery'
    Assert-Equal 'rg-rise-aibnet' $config.network.resourceGroup 'netwerkgroep'
    Assert-Equal 'rise-testapp' ($config.packs -join ',') 'een pakket in de eerste ronde'
    Assert-Equal 'westeurope' $config.galleries[0].location 'primaire regio'
    Assert-Equal 'swedencentral' $config.galleries[1].location 'reserveregio'

    $mutations = @(
        @{ Pattern = 'regio van de gallery'; Change = { param($c) $c.galleries[0].targetRegions[0].name = 'northeurope' } },
        @{ Pattern = 'eigen naam'; Change = { param($c) $c.galleries[1].name = $c.galleries[0].name } },
        @{ Pattern = 'verplichte|network\.virtualNetwork'; Change = { param($c) $c.network.PSObject.Properties.Remove('virtualNetwork') } },
        @{ Pattern = 'verschillende subnets'; Change = { param($c) $c.network.containerInstanceSubnet = $c.network.buildSubnet } },
        @{ Pattern = 'GUID'; Change = { param($c) $c.network.resourceGroup = '00000000-0000-0000-0000-000000000001' } },
        @{ Pattern = 'bestaat niet'; Change = { param($c) $c.packs = @('bestaat-niet') } },
        @{ Pattern = 'office\.licensing .device. heeft geen effect'; Change = { param($c) $c.office.licensing = 'device' } },
        @{ Pattern = 'office\.licensing .volume. heeft geen effect'; Change = { param($c) $c.office.licensing = 'volume' } }
    )
    foreach ($mutation in $mutations) {
        $copy = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw | ConvertFrom-Json
        & $mutation.Change $copy
        $json = $copy | ConvertTo-Json -Depth 10
        Assert-Throws { Assert-ImageConfig -ConfigText $json -CheckPacks } $mutation.Pattern "de configuratie weigert: $($mutation.Pattern)"
    }
    $user = Get-Content -LiteralPath (Join-Path $imageRoot 'config\rise-test.json') -Raw | ConvertFrom-Json
    Assert-Equal 'user' $user.office.licensing 'rise-test.json kiest de enige variant die effect heeft'
    $user.PSObject.Properties.Remove('office')
    Assert-ImageConfig -ConfigText ($user | ConvertTo-Json -Depth 10) -CheckPacks
    Assert-True $true 'zonder de sectie office is de configuratie geldig'
    Assert-Throws { Assert-ImageConfig -ConfigText '{"schemaVersion":1}' } 'schema' 'een onvolledige configuratie volgt het schema niet'
}

Invoke-ImageTest -Name 'Configuratie: alleen een pad in image/config' -Action {
    foreach ($bad in @('..\deploy\x.json', 'C:\Windows\x.json', '/etc/x.json', 'image/config/../../AGENTS.md', 'image/config/rise-test.txt', 'image/config/bestaat-niet.json', 'image/examples/image.sample.json')) {
        Assert-Throws { Resolve-ImageConfigPath -Path $bad } 'configuratie|relatief|bestaat|\.json' "pad $bad wordt geweigerd"
    }
    $good = Resolve-ImageConfigPath -Path 'image/config/rise-test.json'
    Assert-True ($good.EndsWith('rise-test.json')) 'het goede pad wordt gevonden'
}

Invoke-ImageTest -Name 'Adressen en namen: commit-SHA, branchnaam en pad worden gecontroleerd' -Action {
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo/rise' -CommitSha 'main' -RelativePath 'image/x.ps1' } 'commit-SHA' 'een branchnaam is geen commit'
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo/rise' -CommitSha $sha -RelativePath 'image/../x.ps1' } 'Ongeldig pad' 'geen .. in het pad'
    Assert-Throws { Get-RawGitHubUrl -Repository 'tinodo' -CommitSha $sha -RelativePath 'image/x.ps1' } 'eigenaar/naam' 'repository is eigenaar/naam'
    Assert-Throws { Get-RunResourceGroupName -RunId 'abc' } 'cijfers' 'run-ID is een getal'
}

Invoke-ImageTest -Name 'Stappen na de pakketten: de lijst volgt uit een databestand met pad, URL en controlesom' -Action {
    $workspace = New-TestWorkspace
    try {
        $steps = Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha
        Assert-Equal 0 @($steps).Count 'zonder bestand zijn er geen stappen'
        New-Item -ItemType Directory -Path (Join-Path $workspace 'image\build'), (Join-Path $workspace 'image\payload\steps') | Out-Null
        [IO.File]::WriteAllText((Join-Path $workspace 'image\payload\steps\policy.ps1'), "Write-Output 'beleid'`r`n")
        [IO.File]::WriteAllText((Join-Path $workspace 'image\build\post-pack-steps.json'), '{ "schemaVersion": 1, "steps": [ { "name": "beleid", "path": "image/payload/steps/policy.ps1" } ] }')
        $steps = @(Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha)
        Assert-Equal 1 $steps.Count 'een stap'
        Assert-Equal 'beleid' $steps[0].name 'naam'
        Assert-True ($steps[0].scriptUri -ceq "https://raw.githubusercontent.com/tinodo/rise/$sha/image/payload/steps/policy.ps1") 'URL bij de vaste commit'
        $expected = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes("Write-Output 'beleid'`n"))
        Assert-Equal $expected $steps[0].sha256Checksum 'de controlesom is die van de inhoud met LF'
        [IO.File]::WriteAllText((Join-Path $workspace 'image\payload\steps\policy.ps1'), "Write-Output 'beleid' # caf$([char] 0x00e9)")
        Assert-Throws { Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha } 'ASCII' 'een script voor de VM bevat alleen ASCII'
        [IO.File]::WriteAllText((Join-Path $workspace 'image\build\post-pack-steps.json'), '{ "schemaVersion": 1, "steps": [ { "name": "x", "path": "image/../x.ps1" } ] }')
        Assert-Throws { Read-PostPackStep -RepositoryRoot $workspace -Repository 'tinodo/rise' -CommitSha $sha } 'onder image' 'alleen scripts onder image/'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Hash met LF: regeleinden maken geen verschil' -Action {
    $workspace = New-TestWorkspace
    try {
        $lf = Join-Path $workspace 'lf.txt'
        $crlf = Join-Path $workspace 'crlf.txt'
        [IO.File]::WriteAllBytes($lf, [Text.Encoding]::ASCII.GetBytes("a`nb`n"))
        [IO.File]::WriteAllBytes($crlf, [Text.Encoding]::ASCII.GetBytes("a`r`nb`r`n"))
        Assert-Equal (Get-FileSha256Lf -Path $lf) (Get-FileSha256Lf -Path $crlf) 'CRLF telt als LF'
        Assert-Equal 64 (Get-FileSha256Lf -Path $lf).Length 'sha-256 heeft 64 tekens'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Kosten: de aanname van twee uur en de gemeten duur' -Action {
    $assumed = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5'
    Assert-Equal 1 $assumed.VmCount 'een VM'
    Assert-Equal 0.83 $assumed.Eur 'twee uur D4ds_v5 is ongeveer 0,83 euro'
    Assert-True ($assumed.Basis -like 'aanname*') 'de basis is een aanname'
    $measured = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 90
    Assert-Equal 0.62 $measured.Eur 'gemeten 90 minuten'
    Assert-True ($measured.Basis -like 'gemeten*') 'de basis is gemeten'
    $withTest = Get-RunCostEstimate -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 120 -TestVms @(@{ Size = 'Standard_D4s_v5'; Minutes = 60 })
    Assert-Equal 2 $withTest.VmCount 'build-VM en test-VM'
    Assert-Equal 1.25 $withTest.Eur 'build, een uur test-VM en het testnetwerk van dat uur'
    Assert-Equal 1.21 $withTest.VmEur 'alleen de VM''s'
    Assert-Equal 0.05 $withTest.NetworkEur 'NAT gateway (0,0410 per uur) en openbaar IP (0,0046 per uur) van het testnetwerk'
    $networkOnly = Get-RunCostEstimate -BuildStarted $false -TestVms @(@{ Size = 'Standard_D4s_v5'; Minutes = 30; NetworkMinutes = 90 })
    Assert-Equal 0.19 $networkOnly.VmEur 'een half uur test-VM'
    Assert-Equal 0.07 $networkOnly.NetworkEur 'het testnetwerk telt over zijn eigen duur'
    $none = Get-RunCostEstimate -BuildStarted $false -BuildVmSize 'Standard_D4ds_v5'
    Assert-Equal 0 $none.VmCount 'geen VM als de build niet startte'
    Assert-Equal 0.0 $none.Eur 'geen kosten'
    Assert-Equal 0.0 $none.NetworkEur 'geen testnetwerk'
    $unknown = Get-RunCostEstimate -BuildVmSize 'Standard_Z99'
    Assert-True (-not $unknown.PriceComplete) 'onbekende prijs'
    Assert-True ($unknown.Notes.Count -eq 1) 'een opmerking dat de prijs niet bekend is'
}

Invoke-ImageTest -Name 'Wachtlus: stopt bij gereed en bij de tijdslimiet, zonder echte wachttijd' -Action {
    $script:ticks = 0
    $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $fakeSleep = { param($Seconds) $script:clock = $script:clock.AddSeconds($Seconds) }
    $fakeClock = { $script:clock }
    $done = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = ($script:ticks -ge 3); Value = $script:ticks } } `
        -TimeoutSeconds 600 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True (-not $done.TimedOut) 'klaar na drie keer'
    Assert-Equal 3 $done.Value 'waarde van de laatste meting'
    Assert-Equal 120 $done.WaitedSeconds 'twee keer gewacht'
    $script:ticks = 0
    $timeout = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = $false; Value = 'Running' } } `
        -TimeoutSeconds 300 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True $timeout.TimedOut 'tijdslimiet bereikt'
    Assert-True ($script:ticks -le 7) 'de lus is begrensd'
}

Invoke-ImageTest -Name 'Wachtlus: het einde van de bouwstap gaat voor, en een run zonder einde wacht tot de eigen tijdslimiet' -Action {
    $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
    $fakeSleep = { param($Seconds) $script:clock = $script:clock.AddSeconds($Seconds) }
    $fakeClock = { $script:clock }
    Assert-True ($null -eq (Get-RunRemainingMinutes -Clock $fakeClock)) 'zonder einde is er geen resterende tijd'
    Set-RunDeadline -Utc $script:clock.AddMinutes(10)
    try {
        Assert-Equal 10 ([int] (Get-RunRemainingMinutes -Clock $fakeClock)) 'de resterende tijd tot het einde'
        $script:ticks = 0
        $thrown = ''
        try {
            [void] (Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = $false; Value = 'Running' } } `
                    -TimeoutSeconds 7200 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock)
        }
        catch {
            $thrown = $_.Exception.Message
        }
        Assert-True ($thrown -match 'De tijd van de run is op') 'de lus stopt met een fout als de volgende pauze voorbij het einde gaat'
        Assert-True ($script:ticks -le 11) 'binnen de tien minuten'
        $start = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        Assert-True (($script:clock - $start).TotalMinutes -le 10) 'de klok kwam niet voorbij het einde'
        # Een lus met een eigen tijdslimiet die korter is dan wat er over is, geeft TimedOut terug en geen fout.
        $script:clock = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        $short = Invoke-WithPolling -Probe { [pscustomobject]@{ Done = $false; Value = 'Running' } } -TimeoutSeconds 180 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
        Assert-True $short.TimedOut 'de eigen limiet geeft TimedOut'
    }
    finally {
        Set-RunDeadline -Utc $null
    }
    $script:ticks = 0
    $free = Invoke-WithPolling -Probe { $script:ticks++; [pscustomobject]@{ Done = ($script:ticks -ge 3); Value = $script:ticks } } -TimeoutSeconds 600 -IntervalSeconds 60 -Sleep $fakeSleep -Clock $fakeClock
    Assert-True (-not $free.TimedOut) 'na het wissen van het einde geldt alleen de eigen limiet weer'
}

Write-TestSummary
