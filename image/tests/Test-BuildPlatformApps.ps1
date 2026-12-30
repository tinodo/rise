Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De platformapplicaties van het testprofiel (postBuild.platformApps) en de configuratie voor de auditronde met de toegestane lijst v2 (rise-smoke-deny-audit-edge.json): het schema, de instellingen, het
# testprofiel (apps), de preflight (edge vraagt websites) en de configuratie zelf (gelijk aan rise-smoke-deny.json op platformApps na).

$root = Get-RepositoryRoot
$auditFile = Join-Path $root 'image\config\rise-smoke-deny-audit-edge.json'
$auditText = Get-Content -LiteralPath $auditFile -Raw
$platformAppsText = '"platformApps": ["edge"]'

Invoke-ImageTest -Name 'Schema: postBuild.platformApps accepteert [edge] en een lege lijst, en weigert een andere naam, hoofdletters, een dubbele naam, twee namen en een tekst in plaats van een lijst' -Action {
    Assert-True $auditText.Contains($platformAppsText) 'de configuratie vraagt edge'
    Assert-ImageConfig -ConfigText $auditText -CheckPacks
    Assert-ImageConfig -ConfigText $auditText.Replace($platformAppsText, '"platformApps": []') -CheckPacks
    foreach ($invalid in '["chrome"]', '["EDGE"]', '["edge", "edge"]', '["edge", "chrome"]', '"edge"', '[1]') {
        Assert-Throws { Assert-ImageConfig -ConfigText $auditText.Replace($platformAppsText, "`"platformApps`": $invalid") -CheckPacks } 'schema' "het schema weigert platformApps $invalid"
    }
    $schema = Get-Content -LiteralPath (Join-Path $root 'image\schemas\image-config.schema.json') -Raw | ConvertFrom-Json
    Assert-Equal 'edge' (@($schema.properties.postBuild.properties.platformApps.items.enum) -join ',') 'de enum van het schema'
}

Invoke-ImageTest -Name 'Instellingen en testprofiel: edge komt na de apps van de pakketten in apps, zonder de sleutel is apps alleen wat de pakketten noemen, en een app die al in een pakket staat komt niet dubbel' -Action {
    $audit = Read-ImageConfig -Path 'image/config/rise-smoke-deny-audit-edge.json' -CheckPacks
    $plain = Read-ImageConfig -Path 'image/config/rise-smoke-deny.json' -CheckPacks
    Assert-Equal 'edge' (@((Get-PostBuildSettings -Config $audit).PlatformApps) -join ',') 'de instelling'
    Assert-Equal 0 @((Get-PostBuildSettings -Config $plain).PlatformApps).Count 'zonder de sleutel geen platformapplicaties'
    Assert-Equal 0 @((Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = @([pscustomobject]@{ name = 'g1' }) })).PlatformApps).Count 'zonder sectie postBuild ook niet'
    $plainApps = @((New-PostBuildProfile -Config $plain).Profile.apps)
    $auditProfile = New-PostBuildProfile -Config $audit
    Assert-Equal (($plainApps + 'edge') -join ',') (@($auditProfile.Profile.apps) -join ',') 'edge staat achter de apps van de pakketten'
    Assert-True ($auditProfile.Json -match '"apps":\[[^\]]*"edge"\]') "het profiel in JSON noemt edge ($($auditProfile.Json))"
    Assert-True ($null -eq $audit.postBuild.PSObject.Properties['sites']) 'de configuratie heeft zelf geen postBuild.sites'
    Assert-Equal 'example.com' (@($auditProfile.Profile.sites) -join ',') 'de sites van het profiel zijn het plafond van het image'

    # Een pakket dat zelf een startbestand edge heeft: edge komt maar een keer in apps.
    $fake = Join-Path ([IO.Path]::GetTempPath()) ('rise-platformapps-' + [guid]::NewGuid().ToString('N'))
    try {
        $packFolder = Join-Path $fake 'image\packs\rise-testapp'
        New-Item -ItemType Directory -Force -Path $packFolder | Out-Null
        [IO.File]::WriteAllText((Join-Path $packFolder 'pack.json'), '{"schemaVersion":1,"name":"rise-testapp","startFiles":[{"id":"rise-testapp"},{"id":"edge"}]}', [Text.UTF8Encoding]::new($false))
        $once = New-PostBuildProfile -Config $audit -RepositoryRoot $fake
        Assert-Equal 'rise-testapp,edge' (@($once.Profile.apps) -join ',') 'edge staat maar een keer in apps'
    }
    finally {
        Remove-Item -LiteralPath $fake -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-ImageTest -Name 'Preflight: edge in postBuild.platformApps vraagt websites: een lege postBuild.sites of een plafond zonder websites wordt geweigerd, en sites binnen het plafond zijn goed' -Action {
    Assert-ImageConfig -ConfigText $auditText -CheckPacks
    $emptySites = $auditText.Replace($platformAppsText, $platformAppsText + ",`n    `"sites`": []")
    Assert-Throws { Assert-ImageConfig -ConfigText $emptySites -CheckPacks } 'postBuild\.platformApps noemt edge, maar postBuild\.sites is leeg' 'een lege lijst sites in het testprofiel'
    $noCeiling = $auditText.Replace('"allowedSites": ["example.com"]', '"allowedSites": []')
    Assert-Throws { Assert-ImageConfig -ConfigText $noCeiling -CheckPacks } 'edge\.allowedSites \(het plafond van het image\) heeft geen websites' 'een plafond zonder websites'
    $narrow = $auditText.Replace($platformAppsText, $platformAppsText + ",`n    `"sites`": [`"example.com`"]")
    Assert-ImageConfig -ConfigText $narrow -CheckPacks
    # Zonder edge in platformApps gelden die eisen niet: een leeg testprofiel blijft toegestaan.
    $withoutEdge = $emptySites.Replace($platformAppsText, '"platformApps": []')
    Assert-ImageConfig -ConfigText $withoutEdge -CheckPacks
}

Invoke-ImageTest -Name 'Configuratie rise-smoke-deny-audit-edge.json: gelijk aan rise-smoke-deny.json op platformApps na, geen experiment en geen variant, de applicatiecontrole in audit met de verbodsbasis gehandhaafd, en het testprofiel noemt edge' -Action {
    $base = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-deny.json') -Raw | ConvertFrom-Json
    $audit = $auditText | ConvertFrom-Json
    $audit.postBuild.PSObject.Properties.Remove('platformApps')
    Assert-Equal ($base | ConvertTo-Json -Depth 20) ($audit | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-deny.json'
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-deny-audit-edge.json' -CheckPacks
    $settings = Get-PostBuildSettings -Config $config
    Assert-True ($settings.Enabled -and $settings.SafetyNetMinutes -eq 12) 'met de tests aan en het veiligheidsnet van 12 minuten'
    Assert-Equal '' $settings.Experiment 'geen foutinjectie: dit is een gewone auditronde'
    Assert-True (-not $settings.AppControlVariant.Active) 'geen gehandhaafde variant: de toegestane lijst staat in audit'
    Assert-Equal 'audit' $config.appControl.mode 'de applicatiecontrole staat in audit'
    Assert-Equal 'enforced' $config.appControl.denyBase 'de verbodsbasis is gehandhaafd'
    Assert-True ($config.edge.allowedSites.Count -gt 0) 'het plafond heeft websites (edge vraagt dat)'

    # De variant met de overlay van de payload (rise-smoke-deny-audit-edge-overlay.json): dezelfde configuratie met postBuild.payloadOverlay, voor een versie van voor #122 (zonder Test-RisePlatformPaths in het image).
    $overlayText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-deny-audit-edge-overlay.json') -Raw
    $overlay = $overlayText | ConvertFrom-Json
    Assert-True ($overlay.postBuild.payloadOverlay -eq $true) 'de overlay staat aan'
    $overlay.postBuild.PSObject.Properties.Remove('payloadOverlay')
    Assert-Equal ($auditText | ConvertFrom-Json | ConvertTo-Json -Depth 20) ($overlay | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-deny-audit-edge.json'
    Assert-ImageConfig -ConfigText $overlayText -CheckPacks
    Assert-True ((Get-PostBuildSettings -Config (Read-ImageConfig -Path 'image/config/rise-smoke-deny-audit-edge-overlay.json' -CheckPacks)).PayloadOverlay) 'de instellingen: de overlay staat aan'
    Assert-True (-not $settings.PayloadOverlay) 'de gewone auditconfiguratie heeft de overlay niet: haar test telt als een echte test'
}

Invoke-ImageTest -Name 'Configuratie rise-smoke-enforced.json (de gehandhaafde bouw): gelijk aan rise-smoke-deny-audit-edge.json op appControl.mode na, de applicatiecontrole gehandhaafd (geen auditversie), geen experiment, geen variant, geen overlay en Edge in het testprofiel' -Action {
    $enforcedText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced.json') -Raw
    $enforced = $enforcedText | ConvertFrom-Json
    Assert-Equal 'enforced' $enforced.appControl.mode 'appControl.mode is enforced'
    $enforced.appControl.mode = 'audit'
    Assert-Equal ($auditText | ConvertFrom-Json | ConvertTo-Json -Depth 20) ($enforced | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-deny-audit-edge.json (firstBootTimeoutMinutes 30, platformApps edge)'
    Assert-ImageConfig -ConfigText $enforcedText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-enforced.json' -CheckPacks
    $mode = Get-AppControlMode -Config $config
    Assert-True ($mode.Mode -eq 'enforced' -and $mode.DenyBase -eq 'enforced' -and $mode.AllowList -eq 'enforced' -and -not $mode.Mixed) 'beide beleidsregels gehandhaafd: een gewone gehandhaafde ronde, geen gemengde'
    Assert-True (-not (Test-AuditVersion -Config $config)) 'geen auditversie: de samenvatting heeft de tekst AUDITVERSIE niet'
    $settings = Get-PostBuildSettings -Config $config
    Assert-True ($settings.Enabled -and $settings.SafetyNetMinutes -eq 12 -and $settings.FirstBootTimeoutMinutes -eq 30) 'de tests aan, het veiligheidsnet van 12 minuten en een eerste start tot 30 minuten'
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay: het image zelf is gehandhaafd, en de overlay zet na de eerste start scripts over het image waarvan de hashes niet op de gehandhaafde lijst staan (alleen de eigen auditconfiguraties vragen hem: zie Test-BuildTestMode.ps1)'
    Assert-Equal 'edge' (@($settings.PlatformApps) -join ',') 'Edge staat in het testprofiel, dus ctl-edge wordt ook onder de gehandhaafde lijst gemeten'
}

# De twee Office-configuraties (image/packs/rise-office): kopieen van de auditconfiguratie en van de gehandhaafde configuratie met het testpakket en Office, en een bouwtijd die bij de installatie van Office past.
Invoke-ImageTest -Name 'Configuratie rise-smoke-office-audit.json (de auditronde met Office): gelijk aan rise-smoke-deny-audit-edge.json op de pakketten en de bouwtijd na, de applicatiecontrole in audit, geen experiment, variant of overlay, en het testprofiel noemt de drie Office-apps voor edge' -Action {
    $officeText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-office-audit.json') -Raw
    $office = $officeText | ConvertFrom-Json
    Assert-Equal 'rise-testapp,rise-office' (@($office.packs) -join ',') 'het testpakket en Office'
    Assert-Equal 180 ([int] $office.buildVm.buildTimeoutMinutes) 'de bouwtijd past bij de installatie van Office (zie image/packs/rise-office/README.md)'
    $office.packs = @('rise-testapp')
    $office.buildVm.buildTimeoutMinutes = 120
    Assert-Equal ($auditText | ConvertFrom-Json | ConvertTo-Json -Depth 20) ($office | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-deny-audit-edge.json'
    Assert-ImageConfig -ConfigText $officeText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-office-audit.json' -CheckPacks
    Assert-Equal 'audit' $config.appControl.mode 'de applicatiecontrole staat in audit'
    Assert-Equal 'enforced' $config.appControl.denyBase 'de verbodsbasis is gehandhaafd'
    $settings = Get-PostBuildSettings -Config $config
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay'
    Assert-Equal 'rise-testapp,office-word,office-excel,office-powerpoint,edge' (@((New-PostBuildProfile -Config $config).Profile.apps) -join ',') 'het testprofiel: de apps van beide pakketten en daarna edge'
}

Invoke-ImageTest -Name 'Configuratie rise-smoke-enforced-office.json (de gehandhaafde bouw met Office): gelijk aan rise-smoke-enforced.json op de pakketten en de bouwtijd na, de applicatiecontrole gehandhaafd, geen experiment, variant of overlay, en het testprofiel noemt de drie Office-apps voor edge' -Action {
    $officeText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced-office.json') -Raw
    $office = $officeText | ConvertFrom-Json
    Assert-Equal 'rise-testapp,rise-office' (@($office.packs) -join ',') 'het testpakket en Office'
    Assert-Equal 180 ([int] $office.buildVm.buildTimeoutMinutes) 'de bouwtijd past bij de installatie van Office (zie image/packs/rise-office/README.md)'
    $office.packs = @('rise-testapp')
    $office.buildVm.buildTimeoutMinutes = 120
    $enforced = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced.json') -Raw | ConvertFrom-Json
    Assert-Equal ($enforced | ConvertTo-Json -Depth 20) ($office | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-enforced.json'
    Assert-ImageConfig -ConfigText $officeText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-enforced-office.json' -CheckPacks
    $mode = Get-AppControlMode -Config $config
    Assert-True ($mode.Mode -eq 'enforced' -and $mode.DenyBase -eq 'enforced' -and $mode.AllowList -eq 'enforced' -and -not $mode.Mixed) 'beide beleidsregels gehandhaafd'
    Assert-True (-not (Test-AuditVersion -Config $config)) 'geen auditversie'
    $settings = Get-PostBuildSettings -Config $config
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay: een gehandhaafd image test je er niet mee'
    Assert-Equal 'rise-testapp,office-word,office-excel,office-powerpoint,edge' (@((New-PostBuildProfile -Config $config).Profile.apps) -join ',') 'het testprofiel: de apps van beide pakketten en daarna edge'
}

# De configuratie die de lus Windows Update in een echte bouw meet (de andere rooktests draaien met windowsUpdate.enabled false): een kopie van de gehandhaafde configuratie met Windows Update aan en een bouwtijd die erbij past.
Invoke-ImageTest -Name 'Configuratie rise-smoke-enforced-wu.json (de gehandhaafde bouw met een echte Windows Update-lus): gelijk aan rise-smoke-enforced.json op windowsUpdate en de bouwtijd na, de applicatiecontrole gehandhaafd, geen experiment, variant of overlay, het testpakket alleen, en de bouwtijd past in de bouwstap' -Action {
    $wuText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced-wu.json') -Raw
    $wu = $wuText | ConvertFrom-Json
    Assert-True ($wu.windowsUpdate.enabled -eq $true -and [int] $wu.windowsUpdate.maxPasses -eq 6) 'Windows Update aan, hoogstens 6 passes'
    Assert-Equal 180 ([int] $wu.buildVm.buildTimeoutMinutes) 'de bouwtijd van 180 minuten: een echte lus met cumulatieve updates past niet in de 120 minuten van de andere rooktests'
    Assert-Equal 'rise-testapp' (@($wu.packs) -join ',') 'alleen het testpakket (Office heeft zijn eigen configuratie)'
    $wu.windowsUpdate = [pscustomobject]@{ enabled = $false }
    $wu.buildVm.buildTimeoutMinutes = 120
    $enforced = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced.json') -Raw | ConvertFrom-Json
    Assert-Equal ($enforced | ConvertTo-Json -Depth 20) ($wu | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-enforced.json'
    Assert-ImageConfig -ConfigText $wuText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-enforced-wu.json' -CheckPacks
    $mode = Get-AppControlMode -Config $config
    Assert-True ($mode.Mode -eq 'enforced' -and $mode.DenyBase -eq 'enforced' -and $mode.AllowList -eq 'enforced' -and -not $mode.Mixed) 'beide beleidsregels gehandhaafd'
    Assert-True (-not (Test-AuditVersion -Config $config)) 'geen auditversie'
    $update = Get-WindowsUpdateSettings -Config $config
    Assert-True ($update.Enabled -and $update.MaxPasses -eq 6) 'de instellingen van de bouwstap: Windows Update aan, 6 passes'
    Assert-True ([int] $config.buildVm.buildTimeoutMinutes -le $script:MaxBuildTimeoutMinutes) "de bouwtijd past in de bouwstap (hoogstens $($script:MaxBuildTimeoutMinutes) minuten)"
    $settings = Get-PostBuildSettings -Config $config
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay: een gehandhaafd image test je er niet mee'
}

# De configuratie die NVMe voor het image meet (de andere rooktests draaien op SCSI): een kopie van de gehandhaafde configuratie met NVMe in de definitie en een test-VM op een v6-maat met NVMe.
Invoke-ImageTest -Name 'Configuratie rise-smoke-enforced-nvme.json (de gehandhaafde bouw met NVMe): gelijk aan rise-smoke-enforced.json op diskControllers, de maat en de schijfcontroller van de test-VM na, Windows Update uit, de bouwtijd als de basis, geen experiment, variant of overlay' -Action {
    $nvmeText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced-nvme.json') -Raw
    $nvme = $nvmeText | ConvertFrom-Json
    Assert-Equal 'SCSI,NVMe' (@($nvme.diskControllers.types) -join ',') 'de definitie noemt SCSI en NVMe'
    Assert-True (Test-ImageVersionName -Version ([string] $nvme.diskControllers.startsAtVersion)) 'met de eerste versie die NVMe ondersteunt: Azure weigert NVMe op een bestaande definitie zonder (gemeten op 30 december 2026)'
    Assert-Equal 'NVMe' $nvme.postBuild.diskController 'de test-VM start op NVMe'
    Assert-Equal 'Standard_D4s_v6' $nvme.postBuild.vmSize 'op de v6-maat die de v5-maat van de basis (4 vCPU, 16 GiB, geen tijdelijke schijf) het best vervangt'
    Assert-True ($nvme.postBuild.acceleratedNetworking -eq $true) 'met versnelde netwerkverbinding: de Dsv6-maten vereisen het (Learn)'
    Assert-True ($nvme.windowsUpdate.enabled -eq $false) 'Windows Update uit, zodat de uitkomst niet van de Windows Update-meting afhangt'
    $nvme.PSObject.Properties.Remove('diskControllers')
    $nvme.postBuild.PSObject.Properties.Remove('diskController')
    $nvme.postBuild.PSObject.Properties.Remove('acceleratedNetworking')
    $nvme.postBuild.vmSize = 'Standard_D4s_v5'
    $enforced = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced.json') -Raw | ConvertFrom-Json
    Assert-Equal ($enforced | ConvertTo-Json -Depth 20) ($nvme | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-enforced.json (ook de bouwtijd)'
    Assert-ImageConfig -ConfigText $nvmeText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-smoke-enforced-nvme.json' -CheckPacks
    $mode = Get-AppControlMode -Config $config
    Assert-True ($mode.Mode -eq 'enforced' -and $mode.DenyBase -eq 'enforced' -and $mode.AllowList -eq 'enforced' -and -not $mode.Mixed) 'beide beleidsregels gehandhaafd'
    Assert-True (-not (Test-AuditVersion -Config $config)) 'geen auditversie'
    Assert-Equal 'SCSI,NVMe' (@(Get-DiskControllerSetting -Config $config) -join ',') 'de instelling van de definitie'
    Assert-True (Test-ImageVersionName -Version (Get-DiskControllerStartVersion -Config $config)) 'en de startversie, die Resolve-DiskControllerFeature gebruikt'
    $settings = Get-PostBuildSettings -Config $config
    Assert-True ($settings.DiskController -ceq 'NVMe' -and $settings.AcceleratedNetworking -and $settings.VmSize -ceq 'Standard_D4s_v6') 'de instellingen van de test-VM'
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay: een gehandhaafd image test je er niet mee'
    Assert-True ($script:VmHourlyPriceEur.ContainsKey('Standard_D4s_v6')) 'de prijs van de maat staat in de kostenraming'
}

# De referentiebouw (rise-exam-reference.json): alles wat los is gemeten in een bouw. Een kopie van de gehandhaafde Office-configuratie met NVMe in de definitie en in de test-VM, Windows Update aan,
# een bouw die bij de eerste mislukte stap stopt (zonder sysprep-lab: dat werkt alleen met de diagnosemodus), een tweede doelregio voor de weerbaarheid en een einddatum die het maandelijkse
# onderhoud overleeft (45 dagen: een maand tot de volgende bouw en speling voor de goedkeuring).
Invoke-ImageTest -Name 'Configuratie rise-exam-reference.json (de referentiebouw: alles samen): gelijk aan rise-smoke-enforced-office.json op NVMe in de definitie en in de test-VM, Windows Update, de bouw die bij de eerste mislukte stap stopt (zonder sysprep-lab), de tweede doelregio en de einddatum na; gehandhaafd, geen experiment, variant of overlay' -Action {
    $referenceText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-exam-reference.json') -Raw
    $reference = $referenceText | ConvertFrom-Json
    $office = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced-office.json') -Raw | ConvertFrom-Json
    Assert-Equal 'SCSI,NVMe' (@($reference.diskControllers.types) -join ',') 'de definitie noemt SCSI en NVMe'
    Assert-True (Test-ImageVersionName -Version ([string] $reference.diskControllers.startsAtVersion)) 'met de eerste versie die NVMe ondersteunt (Azure weigert NVMe op een bestaande definitie zonder, gemeten op 30 december 2026)'
    Assert-True ($reference.windowsUpdate.enabled -eq $true -and [int] $reference.windowsUpdate.maxPasses -eq 6) 'Windows Update aan, hoogstens 6 passes'
    Assert-Equal 180 ([int] $reference.buildVm.buildTimeoutMinutes) 'de bouwtijd van 180 minuten: Windows Update en Office samen'
    Assert-True ($null -ne $reference.buildVm.PSObject.Properties['continueAfterStepFailure'] -and $reference.buildVm.continueAfterStepFailure -eq $false) 'de diagnosemodus staat er uitdrukkelijk uit: een referentiebouw stopt bij de eerste mislukte stap'
    Assert-True ($null -eq $reference.buildVm.PSObject.Properties['sysprepLab']) 'zonder sysprep-lab: het lab werkt alleen met de diagnosemodus'
    Assert-Equal 1 @($reference.galleries).Count 'een gallery'
    Assert-Equal 'rise_exam_primary' $reference.galleries[0].name 'de primaire gallery'
    Assert-Equal 'westeurope=3,swedencentral=1' (@($reference.galleries[0].targetRegions | ForEach-Object { "$($_.name)=$($_.replicaCount)" }) -join ',') 'twee doelregio''s: westeurope eerst (de regio van de bouw-VM en van de test-VM) met 3 replica''s, swedencentral met 1'
    Assert-Equal 'rise-testapp,rise-office' (@($reference.packs) -join ',') 'het testpakket en Office'
    Assert-True ($reference.postBuild.vmSize -ceq 'Standard_D4s_v6' -and $reference.postBuild.diskController -ceq 'NVMe' -and $reference.postBuild.acceleratedNetworking -eq $true) 'de test-VM start op NVMe, op een v6-maat met versnelde netwerkverbinding'
    Assert-True ([int] $reference.versioning.endOfLifeDays -ge 45) 'een versie verloopt niet voordat het maandelijkse onderhoud de volgende heeft kunnen bouwen en laten goedkeuren'
    $reference.versioning.endOfLifeDays = $office.versioning.endOfLifeDays
    $reference.PSObject.Properties.Remove('diskControllers')
    $reference.windowsUpdate = $office.windowsUpdate
    $reference.buildVm.continueAfterStepFailure = $true
    $reference.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue $office.buildVm.sysprepLab
    $reference.galleries[0].targetRegions = @($reference.galleries[0].targetRegions[0])
    $reference.postBuild.PSObject.Properties.Remove('diskController')
    $reference.postBuild.PSObject.Properties.Remove('acceleratedNetworking')
    $reference.postBuild.vmSize = $office.postBuild.vmSize
    Assert-Equal ($office | ConvertTo-Json -Depth 20) ($reference | ConvertTo-Json -Depth 20) 'verder gelijk aan rise-smoke-enforced-office.json'
    Assert-ImageConfig -ConfigText $referenceText -CheckPacks
    $config = Read-ImageConfig -Path 'image/config/rise-exam-reference.json' -CheckPacks
    $mode = Get-AppControlMode -Config $config
    Assert-True ($mode.Mode -eq 'enforced' -and $mode.DenyBase -eq 'enforced' -and $mode.AllowList -eq 'enforced' -and -not $mode.Mixed) 'beide beleidsregels gehandhaafd'
    Assert-True (-not (Test-AuditVersion -Config $config)) 'geen auditversie'
    $update = Get-WindowsUpdateSettings -Config $config
    Assert-True ($update.Enabled -and $update.MaxPasses -eq 6) 'de instellingen van de bouwstap: Windows Update aan, 6 passes'
    Assert-True ([int] $config.buildVm.buildTimeoutMinutes -le $script:MaxBuildTimeoutMinutes) "de bouwtijd past in de bouwstap (hoogstens $($script:MaxBuildTimeoutMinutes) minuten)"
    Assert-Equal 'SCSI,NVMe' (@(Get-DiskControllerSetting -Config $config) -join ',') 'de instelling van de definitie'
    $settings = Get-PostBuildSettings -Config $config
    Assert-True ($settings.DiskController -ceq 'NVMe' -and $settings.AcceleratedNetworking -and $settings.VmSize -ceq 'Standard_D4s_v6') 'de instellingen van de test-VM'
    Assert-Equal '' $settings.Experiment 'geen foutinjectie'
    Assert-True (-not $settings.AppControlVariant.Active -and -not $settings.PayloadOverlay) 'geen variant en geen overlay: een gehandhaafd image test je er niet mee'
    Assert-Equal 'rise-testapp,office-word,office-excel,office-powerpoint,edge' (@((New-PostBuildProfile -Config $config).Profile.apps) -join ',') 'het testprofiel: de apps van beide pakketten en daarna edge'
    Assert-Equal 'westeurope' (@(Get-TestVmPlan -Config $config -Settings $settings)[0].Region) 'de test-VM staat in de eerste doelregio, niet in de reserveregio'
    Assert-True ($script:VmHourlyPriceEur.ContainsKey('Standard_D4s_v6') -and $script:VmHourlyPriceEur.ContainsKey('Standard_D4ds_v5')) 'de prijzen van beide maten staan in de kostenraming'
    $withLab = $referenceText | ConvertFrom-Json
    $withLab.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue $office.buildVm.sysprepLab
    Assert-Throws { Assert-ImageConfig -ConfigText ($withLab | ConvertTo-Json -Depth 20) -CheckPacks } 'sysprepLab werkt alleen met buildVm\.continueAfterStepFailure true' 'een sysprep-lab zonder de diagnosemodus wordt geweigerd: daarom heeft de referentiebouw er geen'
}

# De regels van de preflight voor de schijfcontrollers: SCSI hoort er altijd bij, NVMe vraagt een startversie (en een startversie hoort alleen bij NVMe), en een test-VM op NVMe vraagt een definitie met NVMe.
Invoke-ImageTest -Name 'Preflight en schema: diskControllers (types en startsAtVersion) noemt SCSI altijd, kent alleen SCSI en NVMe en vraagt bij NVMe een startversie; postBuild.diskController NVMe vraagt NVMe in diskControllers; de waarden van postBuild kloppen met het schema' -Action {
    $nvmeText = Get-Content -LiteralPath (Join-Path $root 'image\config\rise-smoke-enforced-nvme.json') -Raw
    # Een variant van de configuratie: lees ze als object, pas het aan en schrijf ze terug als tekst, zodat de test niet van de opmaak van het bestand afhangt.
    function Get-Variant {
        param([Parameter(Mandatory)] [scriptblock] $Edit)
        $object = $nvmeText | ConvertFrom-Json
        & $Edit $object
        return ($object | ConvertTo-Json -Depth 20)
    }
    Assert-ImageConfig -ConfigText $nvmeText -CheckPacks
    Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers.types = @('NVMe', 'SCSI') }) -CheckPacks
    Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers = [pscustomobject]@{ types = @('SCSI') }; $c.postBuild.diskController = 'SCSI' }) -CheckPacks
    Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers.types = @('NVMe') }) -CheckPacks } 'diskControllers\.types noemt SCSI niet' 'SCSI hoort er altijd bij'
    Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers.PSObject.Properties.Remove('startsAtVersion') }) -CheckPacks } 'diskControllers\.startsAtVersion ontbreekt' 'NVMe zonder startversie: Azure weigert het op een bestaande definitie'
    Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers.types = @('SCSI'); $c.postBuild.diskController = 'SCSI' }) -CheckPacks } 'diskControllers\.startsAtVersion hoort bij NVMe' 'een startversie zonder NVMe'
    Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers = [pscustomobject]@{ types = @('SCSI') } }) -CheckPacks } 'postBuild\.diskController is NVMe, maar diskControllers noemt NVMe niet' 'een test-VM op NVMe zonder NVMe in de definitie'
    Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.PSObject.Properties.Remove('diskControllers') }) -CheckPacks } 'postBuild\.diskController is NVMe, maar diskControllers noemt NVMe niet' 'zonder diskControllers is het alleen SCSI'
    foreach ($invalid in '"latest"', '"2026.13.1"', '"2026.12.0"', '"2026.12"', '"26.12.1"', '"2026.12.15\n"', '15', '""') {
        Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers.startsAtVersion = ($invalid | ConvertFrom-Json) }) -CheckPacks } 'schema|startsAtVersion' "de startversie $invalid is geen versienaam jjjj.m.n"
    }
    foreach ($invalid in '["SCSI", "NVMe"]', '"SCSI"', '{}', '{"types": []}', '{"types": ["SCSI", "SCSI"]}', '{"types": ["SCSI", "IDE"]}', '{"types": ["scsi"]}', '{"types": ["SCSI"], "extra": 1}') {
        Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.diskControllers = ($invalid | ConvertFrom-Json) }) -CheckPacks } 'schema' "het schema weigert diskControllers $invalid (ook de oude vorm met alleen een lijst)"
    }
    foreach ($invalid in '"IDE"', '"nvme"', '1') {
        Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.postBuild.diskController = ($invalid | ConvertFrom-Json) }) -CheckPacks } 'schema' "het schema weigert postBuild.diskController $invalid"
    }
    foreach ($invalid in '"ja"', '1') {
        Assert-Throws { Assert-ImageConfig -ConfigText (Get-Variant { param($c) $c.postBuild.acceleratedNetworking = ($invalid | ConvertFrom-Json) }) -CheckPacks } 'schema' "het schema weigert postBuild.acceleratedNetworking $invalid"
    }
    $plain = Read-ImageConfig -Path 'image/config/rise-smoke-enforced.json' -CheckPacks
    Assert-Equal 'SCSI' (@(Get-DiskControllerSetting -Config $plain) -join ',') 'zonder de sleutel alleen SCSI'
    Assert-Equal '' (Get-DiskControllerStartVersion -Config $plain) 'en zonder startversie'
    $plainSettings = Get-PostBuildSettings -Config $plain
    Assert-True ($plainSettings.DiskController -ceq 'SCSI' -and -not $plainSettings.AcceleratedNetworking) 'de test-VM heeft zonder de sleutels SCSI en geen versnelde netwerkverbinding'
}

Write-TestSummary
