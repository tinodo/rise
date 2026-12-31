Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'Invoke-AzSafe.ps1')

$script:ImageBuildImageRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$script:ImageBuildRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:ConfigSchemaPath = Join-Path $script:ImageBuildImageRoot 'schemas\image-config.schema.json'

$script:TemplateName = 'it-rise'
$script:RunResourceGroupPrefix = 'rg-riseproof-image-'
# De vaste bouwgroep van het onbewaakte onderhoud (buildResourceGroup in rise-maintenance.json): de pipeline maakt of verwijdert hem niet, ze leegt hem alleen.
$script:BuildResourceGroupPattern = '^rg-rise-imagebuild-[a-z0-9-]{1,40}$'
$script:AibIdentityResourceGroup = 'rg-rise-aib-we'
$script:AibIdentityName = 'id-rise-aib'
$script:PayloadScriptRelativePath = 'image/build/vm/Install-Payload.ps1'
$script:AssumedBuildMinutes = 120

# Resource providers die een run nodig heeft (Learn). De eenmalige installatie registreert ze. De workflow leest
# alleen de staat (az provider show) en stopt als er een niet op Registered staat.
$script:RequiredResourceProviders = @(
    'Microsoft.VirtualMachineImages',
    'Microsoft.Compute',
    'Microsoft.KeyVault',
    'Microsoft.Storage',
    'Microsoft.Network',
    'Microsoft.ContainerInstance',
    'Microsoft.ManagedIdentity'
)

# De bouwmethode vm maakt alleen een VM en een netwerk (en de galleries van de installatie): meer providers hoeven niet op Registered.
$script:VmMethodResourceProviders = @('Microsoft.Compute', 'Microsoft.Network')

function Get-RequiredResourceProvider {
    [CmdletBinding()]
    param(
        [ValidateSet('vm', 'aib')]
        [string] $Method = 'aib'
    )

    if ($Method -eq 'vm') {
        return @($script:VmMethodResourceProviders)
    }
    return @($script:RequiredResourceProviders)
}

# Retailprijzen van 21 december 2026 voor West Europe, in euro per uur, met de Windows-meter (nota i5, ontwerp 7). Standard_D4s_v6: Retail
# Prices API, 29 december 2026, meter 'Virtual Machines Dsv6 Series Windows'.
$script:VmHourlyPriceEur = @{
    'Standard_D4ds_v5' = 0.4157
    'Standard_D4s_v5' = 0.3774
    'Standard_D4s_v6' = 0.3883
}

# Het testnetwerk van een test-VM (NAT gateway en het openbare IP-adres van die gateway), in euro per uur. Bron: Retail Prices
# API, geraadpleegd op 22 december 2026. NAT Gateway, meter Standard Gateway, is Global en kost 0,0410 per uur. Standard IPv4
# Static Public IP in West Europe kost 0,0046 per uur. Dezelfde prijs geldt hier voor elke regio. De gegevensverwerking van de
# NAT gateway (0,0410 per GB) is niet meegerekend.
$script:NatGatewayHourlyEur = 0.0410
$script:PublicIpHourlyEur = 0.0046

# Een proef maakt hoogstens 20 VM's aan (AGENTS.md): de build-VM en de test-VM's van een run tellen mee.
$script:MaxVmsPerRun = 20

# De tijden van de Azure-job in .github/workflows/image-build.yml. Een door GitHub gehoste runner draait een job hoogstens 360 minuten,
# dus de job krijgt er 360. De bouwstap krijgt 270 en de opruimstap 80; de rest is voor het uitchecken en aanmelden. De run eindigt zelf
# 15 minuten voor het einde van de bouwstap (BuildStepReserveMinutes), zodat de samenvatting er is en de laatste test-VM weg kan.
# Voor de build zelf blijven dan 255 minuten over, min 15 voor de controles en de uitrollen en min 30 marge boven de tijdslimiet van Image
# Builder: de configuratie mag hoogstens 210 minuten voor de build vragen (het schema noemt hetzelfde maximum). Een test controleert dat
# deze getallen, het YAML-bestand en het schema bij elkaar passen.
$script:JobTimeoutMinutes = 360
$script:BuildStepTimeoutMinutes = 270
$script:CleanupStepTimeoutMinutes = 80
$script:BuildStepReserveMinutes = 15
$script:BuildPreparationMinutes = 15
$script:BuildWaitMarginMinutes = 30
$script:MaxBuildTimeoutMinutes = $script:BuildStepTimeoutMinutes - $script:BuildStepReserveMinutes - $script:BuildPreparationMinutes - $script:BuildWaitMarginMinutes
# De tijdslimiet als de configuratie er geen noemt.
$script:DefaultBuildTimeoutMinutes = 180
# Een test-VM begint alleen als er nog minstens zoveel minuten over zijn in de bouwstap.
$script:MinimumTestVmMinutes = 45
# Mode test (een bestaande imageversie testen) heeft een eigen stap in de workflow, zonder build: alleen de test-VM's, het opruimen erna en de
# kosten tellen. De stap krijgt 150 minuten en eindigt zelf ook BuildStepReserveMinutes eerder; een test-VM begint alleen als er nog minstens
# MinimumTestVmMinutes over zijn. De opruimstap (CleanupStepTimeoutMinutes) is dezelfde als bij mode build. Een test controleert dat dit getal
# en het YAML-bestand bij elkaar passen.
$script:TestStepTimeoutMinutes = 150

# Het opruimen in de workflow (mode build, stap 'Ruim het sjabloon en de resource groups van deze run op') heeft CleanupStepTimeoutMinutes. De
# wachttijden in het opruimen zijn samen kleiner dan dat: een lopende build annuleren en op de eindstatus wachten, wachten tot de
# staging-groep weg is na het verwijderen van het sjabloon, de resource group van de run verwijderen en de test-VM's een voor een
# verwijderen (de toelage), plus de pauze voor het activiteitenlogboek. De standaardwaarden van Invoke-ImageCleanup.ps1 zijn deze getallen.
$script:CleanupCancelWaitMinutes = 15
$script:CleanupTemplateWaitMinutes = 20
$script:CleanupGroupWaitMinutes = 20
$script:CleanupVmAllowanceMinutes = 15
$script:CleanupActivityDelayMinutes = 2

# Het einde van de bouwstap, voor een wachtlus. Staat het niet, dan geldt alleen de eigen tijdslimiet van de lus.
$script:RunDeadlineUtc = $null

function Get-ImageRepositoryRoot {
    [CmdletBinding()]
    param()

    return $script:ImageBuildRepositoryRoot
}

function Get-OptionalProperty {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Default = $null
    )

    if ($null -eq $InputObject) {
        return $Default
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) {
            return $InputObject[$Name]
        }
        return $Default
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $Default
    }
    return $property.Value
}

# De bouwmethode van een build. vm (standaard) bouwt op een eigen bouw-VM die de pipeline met Run Command aanstuurt, zonder
# opslagonderdeel van ons. aib gebruikt Azure VM Image Builder (sjabloon, Container Instance, staging-groep en opslagaccount).
function Get-BuildMethod {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $method = [string] (Get-OptionalProperty -InputObject $Config -Name 'buildMethod' -Default '')
    if ($method -eq '') {
        return 'vm'
    }
    if ($method -cnotin 'vm', 'aib') {
        throw "buildMethod is vm of aib, niet '$method'."
    }
    return $method
}

# Windows Update bij de bouwmethode vm. De uitsluitingen en de limiet zijn die van het Image Builder-sjabloon (image-template.bicep).
$script:DefaultWindowsUpdatePasses = 6
$script:WindowsUpdateExcludeTitles = @('*Preview*', '*Feature update*')
$script:WindowsUpdateLimit = 100
$script:BuildRestartTimeout = '10m'

function Get-WindowsUpdateSettings {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'windowsUpdate'
    return [pscustomobject]@{
        Enabled = (Get-OptionalProperty -InputObject $section -Name 'enabled' -Default $true) -ne $false
        MaxPasses = [int] (Get-OptionalProperty -InputObject $section -Name 'maxPasses' -Default $script:DefaultWindowsUpdatePasses)
        ExcludeTitles = @($script:WindowsUpdateExcludeTitles)
        Limit = [int] $script:WindowsUpdateLimit
    }
}

# De schijfcontrollers die de image-definitie noemt (diskControllers.types): standaard alleen SCSI. De configuratie is de bron, maar de definitie wint als ze al NVMe heeft:
# Azure weigert een uitrol die een bestaande feature DiskControllerTypes weglaat (gemeten op 30 december 2026), zie Resolve-DiskControllerFeature. SCSI hoort er altijd bij en de
# volgorde is vast (SCSI, dan NVMe), zodat de waarde van de eigenschap niet van de volgorde in de configuratie afhangt.
function Get-DiskControllerSetting {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'diskControllers'
    $types = @(@(Get-OptionalProperty -InputObject $section -Name 'types' -Default @('SCSI')) | ForEach-Object { [string] $_ })
    foreach ($type in $types) {
        if ($type -cnotin 'SCSI', 'NVMe') {
            throw "Onbekende schijfcontroller: $type. Toegestaan zijn SCSI en NVMe."
        }
    }
    if ($types -cnotcontains 'SCSI') {
        throw 'SCSI hoort altijd bij de schijfcontrollers.'
    }
    return @(@('SCSI', 'NVMe') | Where-Object { $types -ccontains $_ })
}

# De eerste versie die NVMe ondersteunt (diskControllers.startsAtVersion): leeg als de configuratie hem niet noemt.
function Get-DiskControllerStartVersion {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'diskControllers'
    return [string] (Get-OptionalProperty -InputObject $section -Name 'startsAtVersion' -Default '')
}

$script:DiskControllerFeatureName = 'DiskControllerTypes'

# Wat de definitie nu aan schijfcontrollers heeft, uit de lijst features van de definitie (properties.features van de REST-lezing, zie Get-LiveDiskControllerFeature): $null zonder de feature
# DiskControllerTypes, anders de typen (SCSI, NVMe) en de eerste versie die ze ondersteunt ('' als de lijst er geen noemt). Een waarde die de pipeline niet kent, is een fout:
# wat ze niet begrijpt, kan ze niet behouden, en een uitrol die de feature weglaat, weigert Azure.
function ConvertTo-DiskControllerFeatureState {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Features
    )

    $feature = $null
    foreach ($item in @($Features)) {
        if ($null -ne $item -and [string] (Get-OptionalProperty -InputObject $item -Name 'name' -Default '') -ieq $script:DiskControllerFeatureName) {
            $feature = $item
            break
        }
    }
    if ($null -eq $feature) {
        return $null
    }
    $types = [System.Collections.Generic.List[string]]::new()
    foreach ($token in @(([string] (Get-OptionalProperty -InputObject $feature -Name 'value' -Default '')) -split '[,\s]+' | Where-Object { $_ })) {
        $known = @('SCSI', 'NVMe') | Where-Object { $_ -ieq $token } | Select-Object -First 1
        if ($null -eq $known) {
            throw 'De feature DiskControllerTypes van de definitie noemt een schijfcontroller die de pipeline niet kent (alleen SCSI en NVMe). De pipeline kan de feature dan niet behouden en Azure weigert een uitrol die haar weglaat: pas de configuratie of de pipeline aan.'
        }
        if (-not $types.Contains($known)) { $types.Add($known) }
    }
    if ($types.Count -eq 0) {
        throw 'De feature DiskControllerTypes van de definitie heeft geen waarde die de pipeline kan lezen.'
    }
    $start = [string] (Get-OptionalProperty -InputObject $feature -Name 'startsAtVersion' -Default '')
    if ($start -ne '' -and $null -eq (ConvertTo-ImageVersionNumbers -Version $start)) {
        throw 'De feature DiskControllerTypes van de definitie noemt een startversie die de pipeline niet kan lezen (jjjj.m.n).'
    }
    return [pscustomobject]@{
        Types = @(@('SCSI', 'NVMe') | Where-Object { $types -ccontains $_ })
        StartsAtVersion = $start
    }
}

# De feature DiskControllerTypes voor de uitrol van de definitie in een gallery: wat de configuratie vraagt (diskControllers) samengevoegd met wat de definitie al heeft
# ($Live, zie ConvertTo-DiskControllerFeatureState; $null als de definitie of de feature er niet is). Gemeten op 30 december 2026 (az rest, API 2026-03-03, op een weggooidefinitie):
# NVMe toevoegen aan een bestaande definitie lukt alleen met startsAtVersion; dezelfde uitrol nog eens, en startsAtVersion verhogen of verlagen, lukken; een uitrol die de feature
# WEGLAAT wordt geweigerd, ook met allowUpdateImage. En gemeten na run 52612572441 (az rest GET voor en na): een uitrol die de feature met haar waarde stuurt maar ZONDER startsAtVersion,
# wordt geaccepteerd en WIST de startversie van de definitie. Daarom verliest de uitrol nooit iets van wat de definitie heeft, ook de startversie niet:
# - de definitie heeft de feature niet: de configuratie bepaalt (alleen SCSI geeft geen feature, NVMe geeft SCSI,NVMe vanaf de startversie van de configuratie);
# - de definitie heeft de feature en de configuratie noemt geen NVMe of een latere start: de definitie wint, met haar waarde en haar startversie zoals ze zijn, en een waarschuwing; de pipeline verhoogt de start nooit;
# - de configuratie noemt een eerdere start: de start wordt verlaagd;
# - de definitie noemt NVMe zonder startversie: de run stopt, want de pipeline weet dan niet wat ze moet behouden en een uitrol zonder startversie kan iets wissen.
# FromConfig is waar als de start uit de configuratie komt: de versie van de run moet hem halen (Assert-DiskControllerStartReached). Features is de lijst voor gallery.bicep. Gallery is alleen voor de melding.
function Resolve-DiskControllerFeature {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [AllowNull()]
        [object] $Live = $null,

        [string] $Gallery = ''
    )

    $wanted = @(Get-DiskControllerSetting -Config $Config)
    $wantedStart = Get-DiskControllerStartVersion -Config $Config
    $wantsNvme = $wanted -ccontains 'NVMe'
    if ($wantsNvme -and $wantedStart -eq '') {
        throw 'diskControllers.types noemt NVMe, maar diskControllers.startsAtVersion ontbreekt: Azure weigert NVMe op een bestaande definitie zonder de eerste versie die NVMe ondersteunt.'
    }
    $types = $wanted
    $start = $(if ($wantsNvme) { $wantedStart } else { '' })
    $include = $wantsNvme
    $fromConfig = $wantsNvme
    $source = $(if ($wantsNvme) { 'uit de configuratie' } else { '' })
    $warning = ''
    if ($null -ne $Live) {
        $include = $true
        $liveStart = [string] $Live.StartsAtVersion
        $liveHasNvme = @($Live.Types) -ccontains 'NVMe'
        if ($liveHasNvme -and $liveStart -eq '') {
            throw "$(if ($Gallery -ne '') { "Gallery ${Gallery}: " })de definitie noemt NVMe zonder startversie (het antwoord van Azure heeft geen startsAtVersion bij DiskControllerTypes). De pipeline weet dan niet wat ze moet behouden, en een uitrol zonder startversie wist die van de definitie (gemeten op 30 december 2026, na run 52612572441). Herstel de startversie van NVMe op de definitie (een PUT met startsAtVersion, zie image/build/README.md, sectie NVMe) en start de bouw opnieuw. Er is niets gemaakt."
        }
        if (-not $wantsNvme) {
            $types = @($Live.Types)
            $start = $liveStart
            $fromConfig = $false
            $source = 'zo staat het in de definitie'
            $warning = $(if ($liveHasNvme) { "de definitie houdt NVMe vanaf ${liveStart}: een feature is niet te verwijderen (de configuratie noemt geen NVMe)." } else { 'de definitie heeft de feature DiskControllerTypes al (alleen SCSI): een feature is niet te verwijderen, dus de pipeline laat haar staan.' })
        }
        elseif ($liveHasNvme) {
            $order = Compare-ImageVersion -Left $wantedStart -Right $liveStart
            if ($order -lt 0) {
                $source = "uit de configuratie, de start is verlaagd van $liveStart"
            }
            elseif ($order -gt 0) {
                $start = $liveStart
                $fromConfig = $false
                $source = 'zo staat het in de definitie'
                $warning = "de definitie houdt NVMe vanaf $liveStart; de configuratie noemt een latere start ($wantedStart) en de pipeline verhoogt de start nooit."
            }
        }
    }
    $features = @()
    if ($include) {
        $entry = [ordered]@{ name = $script:DiskControllerFeatureName; value = ($types -join ',') }
        if ($start -ne '') { $entry['startsAtVersion'] = $start }
        $features = @($entry)
    }
    $text = ''
    if ($include) {
        $text = "$($types -join ' en ')$(if ($start -ne '') { " vanaf $start" })$(if ($source -ne '') { " ($source)" })"
    }
    return [pscustomobject]@{
        Types = @($types)
        StartsAtVersion = $start
        Include = $include
        FromConfig = $fromConfig
        Features = @($features)
        Text = $text
        Warning = $warning
    }
}

# Een run die NVMe vraagt vanaf versie X maakt een versie die X haalt: een lagere versie krijgt geen NVMe en een test-VM op NVMe zou weigeren te starten. De fout komt voordat er iets is
# gemaakt. Komt de start niet uit de configuratie (de definitie hield wat ze had), dan is er niets te halen.
function Assert-DiskControllerStartReached {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Resolution,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [string] $Gallery
    )

    if ($Resolution.FromConfig -and $Resolution.StartsAtVersion -ne '' -and (Compare-ImageVersion -Left $ImageVersion -Right $Resolution.StartsAtVersion) -lt 0) {
        throw "Gallery ${Gallery}: de configuratie laat NVMe beginnen bij versie $($Resolution.StartsAtVersion) (diskControllers.startsAtVersion), maar deze run maakt versie ${ImageVersion}. Die is lager en krijgt dus geen NVMe: een test-VM op NVMe weigert te starten. Zet startsAtVersion op ${ImageVersion} of lager; ${ImageVersion} is de volgende versie. Er is niets gemaakt."
    }
}

# Sysprep bij de bouwmethode vm (buildVm.sysprepStrategy, buildVm.sysprepTimeoutMinutes en buildVm.sysprepLab). TimeoutMinutes is $null als de configuratie geen
# wachttijd noemt: de pipeline geeft Prepare-Capture.ps1 dan niet de parameter -SysprepTimeoutSeconds mee en het script gebruikt zijn eigen
# standaard (20 minuten). Strategy is de strategie van de gewone Capture (-Strategy): de productieset Account, TaskS4U en StartProcess, standaard StartProcess
# (geen Taakplanner). Gemeten op een kale Azure-VM (control-run, zonder de lockdown van de volle keten): StartProcess slaagde, Account en TaskS4U startten nooit een
# proces (sysprep-not-started). De pipeline geeft de strategie altijd mee en probeert er nooit een tweede na een mislukking: na een gestarte
# sysprep die mislukt of verloopt is de VM onbruikbaar. Lab is $null zonder sysprepLab. De namen van de strategieen zijn die van de parameter -Strategy van
# Prepare-Capture.ps1. Met control true staat de strategie Account altijd vooraan: staat ze niet in de lijst, dan komt ze erbij. De strategieen na Account,
# AccountXaml en System (TaskS4U, StartProcess, TaskBuiltinAdmin en StartProcessBuiltinAdmin) zijn er om te meten waarom de taak als het tijdelijke account op
# Queued blijft staan; wat elke doet, staat in image/build/vm/README.md. AccountXaml, System, TaskBuiltinAdmin en StartProcessBuiltinAdmin zijn alleen voor het lab.
$script:SysprepLabStrategies = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')
$script:SysprepProductionStrategies = @('Account', 'TaskS4U', 'StartProcess')
$script:DefaultSysprepStrategy = 'StartProcess'
$script:DefaultSysprepLabMinutes = 8

# Wat de control-run op een kale Azure-VM over een strategie van de gewone Capture liet zien, voor de preflight en de samenvatting. Leeg voor StartProcess.
function Get-SysprepStrategyMeasurement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Strategy
    )

    if ($Strategy -ceq 'Account' -or $Strategy -ceq 'TaskS4U') {
        return "Let op: op een kale Azure-VM (control-run, zonder de lockdown van de volle keten) startte de taak van de strategie $Strategy nooit een proces (sysprep-not-started); StartProcess slaagde daar. Account en TaskS4U blijven kiesbaar, maar starten op die VM niet."
    }
    return ''
}

function Get-SysprepSettings {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'buildVm'
    $timeout = Get-OptionalProperty -InputObject $section -Name 'sysprepTimeoutMinutes'
    $strategy = Get-OptionalProperty -InputObject $section -Name 'sysprepStrategy'
    if ($null -eq $strategy) {
        $strategy = $script:DefaultSysprepStrategy
    }
    if ($script:SysprepProductionStrategies -cnotcontains [string] $strategy) {
        throw "buildVm.sysprepStrategy kent de strategie '$strategy' niet. Productie: $($script:SysprepProductionStrategies -join ', '). AccountXaml, System, TaskBuiltinAdmin en StartProcessBuiltinAdmin zijn alleen voor het sysprep-lab."
    }
    $lab = Get-OptionalProperty -InputObject $section -Name 'sysprepLab'
    $labSettings = $null
    if ($null -ne $lab) {
        $control = ((Get-OptionalProperty -InputObject $lab -Name 'control' -Default $false) -eq $true)
        $strategies = [System.Collections.Generic.List[string]]::new()
        foreach ($labStrategy in @(Get-OptionalProperty -InputObject $lab -Name 'strategies' -Default @())) {
            if ($script:SysprepLabStrategies -cnotcontains [string] $labStrategy) {
                throw "buildVm.sysprepLab.strategies kent de strategie '$labStrategy' niet. Bekend: $($script:SysprepLabStrategies -join ', ')."
            }
            if (-not $strategies.Contains([string] $labStrategy)) {
                $strategies.Add([string] $labStrategy)
            }
        }
        if ($control -and -not $strategies.Contains('Account')) {
            $strategies.Insert(0, 'Account')
        }
        $labSettings = [pscustomobject]@{
            Control = $control
            Strategies = @($strategies)
            TimeoutMinutes = [int] (Get-OptionalProperty -InputObject $lab -Name 'timeoutMinutes' -Default $script:DefaultSysprepLabMinutes)
        }
    }
    return [pscustomobject]@{
        TimeoutMinutes = $(if ($null -ne $timeout) { [int] $timeout } else { $null })
        Strategy = [string] $strategy
        Lab = $labSettings
    }
}

function Test-TextContainsGuid {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return $false
    }
    return [regex]::IsMatch($Text, $script:GuidPattern) -or
        [regex]::IsMatch($Text, $script:BareGuidPattern)
}

function Test-JsonAgainstSchema {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $SchemaFile
    )

    $errors = @()
    $valid = [bool] (Test-Json -Json $Json -SchemaFile $SchemaFile `
            -ErrorAction SilentlyContinue -ErrorVariable errors)
    return [pscustomobject]@{
        Valid = $valid
        Errors = @($errors | ForEach-Object { $_.Exception.Message })
    }
}

function Resolve-ImageConfigPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or [IO.Path]::IsPathRooted($Path) -or $Path -match '[\x00-\x1f]') {
        throw 'Het pad van de configuratie moet relatief zijn aan de repository, bijvoorbeeld image/config/rise-test.json.'
    }
    $configRoot = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot 'image\config'))
    $full = [IO.Path]::GetFullPath((Join-Path $RepositoryRoot $Path))
    $prefix = $configRoot + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'De configuratie moet in image/config staan.'
    }
    if ([IO.Path]::GetExtension($full) -ne '.json') {
        throw 'De configuratie is een .json-bestand.'
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw "De configuratie bestaat niet: $Path"
    }
    return $full
}

function Assert-ImageConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ConfigText,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot,

        [switch] $CheckPacks
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $schema = Test-JsonAgainstSchema -Json $ConfigText -SchemaFile $script:ConfigSchemaPath
    if (-not $schema.Valid) {
        $detail = if ($schema.Errors.Count -gt 0) { ' ' + $schema.Errors[0] } else { '' }
        throw "De configuratie volgt het schema niet.$detail"
    }
    if (Test-TextContainsGuid -Text $ConfigText) {
        $problems.Add('De configuratie bevat een GUID. Een configuratie noemt alleen namen, geen ID''s.')
    }
    $config = $ConfigText | ConvertFrom-Json

    if ($config.windows.version -notmatch '^(latest|[0-9]+\.[0-9]+\.[0-9]+)$') {
        $problems.Add('windows.version is latest of een versie in de vorm 26200.1234.5678.')
    }
    if ($config.buildVm.size -notmatch '^Standard_[A-Za-z0-9_]+$') {
        $problems.Add('buildVm.size is een VM-maat zoals Standard_D4ds_v5.')
    }

    $names = @($config.galleries | ForEach-Object { $_.name.ToLowerInvariant() })
    if (@($names | Select-Object -Unique).Count -ne $names.Count) {
        $problems.Add('Elke gallery heeft een eigen naam.')
    }
    foreach ($gallery in $config.galleries) {
        $regions = @($gallery.targetRegions | ForEach-Object { $_.name })
        if ($regions -notcontains $gallery.location) {
            $problems.Add("Gallery $($gallery.name): de regio van de gallery ($($gallery.location)) moet in targetRegions staan.")
        }
        if (@($regions | Select-Object -Unique).Count -ne $regions.Count) {
            $problems.Add("Gallery $($gallery.name): een regio staat dubbel in targetRegions.")
        }
    }

    $postBuild = Get-OptionalProperty -InputObject $config -Name 'postBuild'
    # De schijfcontrollers van de image-definitie (diskControllers): het schema bewaakt de vorm en de waarden. Deze regels bewaken dat SCSI er altijd bij hoort en dat startsAtVersion er is
    # als en alleen als NVMe erbij staat (Azure weigert NVMe op een bestaande definitie zonder die waarde, gemeten op 30 december 2026).
    $diskSection = Get-OptionalProperty -InputObject $config -Name 'diskControllers'
    $diskControllers = @(Get-OptionalProperty -InputObject $diskSection -Name 'types' -Default @('SCSI'))
    $diskStart = [string] (Get-OptionalProperty -InputObject $diskSection -Name 'startsAtVersion' -Default '')
    if ($diskControllers -cnotcontains 'SCSI') {
        $problems.Add('diskControllers.types noemt SCSI niet. SCSI hoort er altijd bij: een definitie met alleen NVMe kan geen VM van een SCSI-maat starten.')
    }
    if ($diskControllers -ccontains 'NVMe' -and $diskStart -eq '') {
        $problems.Add('diskControllers.types noemt NVMe, maar diskControllers.startsAtVersion ontbreekt. Azure weigert NVMe op een bestaande definitie zonder de eerste versie die NVMe ondersteunt (gemeten op 30 december 2026). Zet startsAtVersion op de volgende versie, bijvoorbeeld 2026.12.15.')
    }
    if ($diskControllers -cnotcontains 'NVMe' -and $diskStart -ne '') {
        $problems.Add('diskControllers.startsAtVersion hoort bij NVMe, maar diskControllers.types noemt NVMe niet. Haal startsAtVersion weg of voeg NVMe toe.')
    }
    if ($diskStart -ne '' -and -not (Test-ImageVersionName -Version $diskStart)) {
        $problems.Add('diskControllers.startsAtVersion is de naam van een imageversie in de vorm jjjj.m.n, bijvoorbeeld 2026.12.15.')
    }
    if ($null -ne $postBuild) {
        foreach ($galleryName in @(Get-OptionalProperty -InputObject $postBuild -Name 'galleries' -Default @())) {
            if ($names -notcontains ([string] $galleryName).ToLowerInvariant()) {
                $problems.Add("postBuild.galleries noemt gallery '$galleryName', maar die staat niet in galleries.")
            }
        }
        # De sites van het testprofiel (postBuild.sites, standaard edge.allowedSites): een profiel kan alleen versmallen, dus elke site staat ook in het plafond
        # van het image. Een lege lijst is toegestaan. De startpagina moet een host uit de sites van het testprofiel hebben (de eerste start weigert anders het profiel).
        $allowedSites = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $config -Name 'edge') -Name 'allowedSites' -Default @())
        $sitesProperty = $postBuild.PSObject.Properties['sites']
        if ($null -ne $sitesProperty) {
            foreach ($site in @($sitesProperty.Value)) {
                if ($allowedSites -cnotcontains [string] $site) {
                    $problems.Add("postBuild.sites: de host '$site' staat niet in edge.allowedSites. Het testprofiel kan alleen versmallen: elke site moet in het plafond van het image staan.")
                }
            }
        }
        # De ingebouwde platformapplicaties van het testprofiel (postBuild.platformApps, nu alleen edge): de VM staat edge alleen toe als de sites van het testprofiel niet leeg zijn en het plafond van het image
        # (edge.allowedSites) websites heeft. Een profiel zonder die voorwaarden zou de eerste start laten weigeren, dus de preflight weigert het.
        $platformApps = @(Get-OptionalProperty -InputObject $postBuild -Name 'platformApps' -Default @())
        if ($platformApps -ccontains 'edge') {
            $profileSites = $allowedSites
            if ($null -ne $sitesProperty) { $profileSites = @($sitesProperty.Value) }
            if ($allowedSites.Count -eq 0) {
                $problems.Add('postBuild.platformApps noemt edge, maar edge.allowedSites (het plafond van het image) heeft geen websites: de VM staat edge dan niet toe. Zet websites in edge.allowedSites of haal edge uit postBuild.platformApps.')
            }
            elseif (@($profileSites).Count -eq 0) {
                $problems.Add('postBuild.platformApps noemt edge, maar postBuild.sites is leeg: de VM staat edge alleen toe als het testprofiel websites heeft. Zet websites in postBuild.sites (binnen edge.allowedSites) of haal edge uit postBuild.platformApps.')
            }
        }
        # De hulpmiddelen voor toegankelijkheid van het testprofiel (postBuild.accessibility): een profiel kan alleen versmallen, dus elk hulpmiddel staat ook in het plafond (accessibility.allowed).
        $allowedAccessibility = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $config -Name 'accessibility') -Name 'allowed' -Default @())
        foreach ($tool in @(Get-OptionalProperty -InputObject $postBuild -Name 'accessibility' -Default @())) {
            if ($allowedAccessibility -cnotcontains [string] $tool) {
                $problems.Add("postBuild.accessibility: '$tool' staat niet in accessibility.allowed. Het testprofiel kan alleen versmallen: elk hulpmiddel moet in het plafond van het image staan.")
            }
        }
        # Het veiligheidsnet van de test-VM: 0 is uit, anders 5 tot en met 30 minuten (korter geeft de eerste start geen kans, langer is een uur verloren aan een VM zonder agent).
        $safetyNetMinutes = Get-OptionalProperty -InputObject $postBuild -Name 'safetyNetMinutes'
        if ($null -ne $safetyNetMinutes -and [int] $safetyNetMinutes -ne 0 -and ([int] $safetyNetMinutes -lt 5 -or [int] $safetyNetMinutes -gt 30)) {
            $problems.Add("postBuild.safetyNetMinutes is $safetyNetMinutes. Toegestaan is 0 (uit) of 5 tot en met 30 minuten.")
        }
        # De schijfcontroller van de test-VM: NVMe vraagt een versie uit een definitie die NVMe noemt, anders weigert Azure de VM ("Disk controller type not supported").
        $testController = [string] (Get-OptionalProperty -InputObject $postBuild -Name 'diskController' -Default 'SCSI')
        if ($testController -ceq 'NVMe' -and $diskControllers -cnotcontains 'NVMe') {
            $problems.Add('postBuild.diskController is NVMe, maar diskControllers noemt NVMe niet: de test-VM start dan uit een versie van een definitie zonder NVMe en Azure weigert de VM. Zet NVMe in diskControllers of zet postBuild.diskController op SCSI.')
        }
        # De gehandhaafde variant (AppControlVariant.Lib.ps1, alleen mode test): de verbodsbasis (denyBase), de toegestane lijst (allowList) of beide gehandhaafd, met een herstelknop.
        $variantSetting = Get-AppControlVariantSetting -Section $postBuild
        if ($variantSetting.FromConfig -and -not $variantSetting.Active) {
            $problems.Add('postBuild.appControlVariant staat in de configuratie maar geen van beide beleidsregels (denyBase, allowList) staat op enforced: er is dan niets te testen. Zet er een of beide op enforced, of haal de sleutel weg.')
        }
        if ($variantSetting.RecoveryMinutes -lt 20 -or $variantSetting.RecoveryMinutes -gt 90) {
            $problems.Add("postBuild.appControlVariant.recoveryMinutes is $($variantSetting.RecoveryMinutes). Toegestaan is 20 tot en met 90 minuten: het venster moet de herstart, de probe, de aanvalstest, de lagen en de eindstand dekken.")
        }
        $startPage = [string] (Get-OptionalProperty -InputObject $postBuild -Name 'startPage' -Default '')
        if ($startPage) {
            $startHost = ([uri] $startPage).Host
            if ($null -ne $sitesProperty) {
                if (@($sitesProperty.Value) -cnotcontains $startHost) {
                    $problems.Add("postBuild.startPage: de host '$startHost' staat niet in postBuild.sites. Het profiel van de test-VM zou ongeldig zijn: de eerste start weigert een startpagina buiten de sites van het profiel.")
                }
            }
            elseif ($allowedSites -notcontains $startHost) {
                $problems.Add("postBuild.startPage: de host '$startHost' staat niet in edge.allowedSites. Het profiel van de test-VM zou ongeldig zijn.")
            }
        }
    }

    $office = Get-OptionalProperty -InputObject $config -Name 'office'
    $licensing = Get-OptionalProperty -InputObject $office -Name 'licensing'
    if ($null -ne $licensing -and [string] $licensing -cne 'user') {
        $problems.Add("office.licensing '$licensing' heeft geen effect: de beleidsbouwer leest de instelling niet. Alleen 'user' is toegestaan zolang er geen andere variant is.")
    }

    $network = Get-OptionalProperty -InputObject $config -Name 'network'
    $method = Get-BuildMethod -Config $config
    $updateEnabled = (Get-WindowsUpdateSettings -Config $config).Enabled
    if ($method -eq 'aib' -and -not $updateEnabled) {
        $problems.Add('windowsUpdate.enabled false werkt alleen bij buildMethod vm: het Image Builder-sjabloon voert Windows Update altijd uit.')
    }
    if ($method -eq 'aib' -and (Get-OptionalProperty -InputObject $config.buildVm -Name 'continueAfterStepFailure' -Default $false) -eq $true) {
        $problems.Add('buildVm.continueAfterStepFailure werkt alleen bij buildMethod vm: Image Builder stopt bij de eerste mislukte stap.')
    }
    # Sysprep bij de bouwmethode vm: de strategie, de wachttijd en het lab. Image Builder voert sysprep zelf uit; de lab-proeven leggen niets vast en laten
    # de run altijd mislukken, dus ze horen bij de diagnosemodus.
    if ($method -eq 'aib' -and $null -ne (Get-OptionalProperty -InputObject $config.buildVm -Name 'sysprepTimeoutMinutes')) {
        $problems.Add('buildVm.sysprepTimeoutMinutes werkt alleen bij buildMethod vm: Image Builder voert sysprep zelf uit.')
    }
    $sysprepStrategy = Get-OptionalProperty -InputObject $config.buildVm -Name 'sysprepStrategy'
    if ($null -ne $sysprepStrategy) {
        if ($method -eq 'aib') {
            $problems.Add('buildVm.sysprepStrategy werkt alleen bij buildMethod vm: Image Builder voert sysprep zelf uit.')
        }
        if ($script:SysprepProductionStrategies -cnotcontains [string] $sysprepStrategy) {
            $problems.Add("buildVm.sysprepStrategy '$sysprepStrategy' is geen strategie voor de gewone Capture. Toegestaan: $($script:SysprepProductionStrategies -join ', '). AccountXaml, System, TaskBuiltinAdmin en StartProcessBuiltinAdmin zijn alleen voor het sysprep-lab (buildVm.sysprepLab).")
        }
    }
    if ($null -ne (Get-OptionalProperty -InputObject $config.buildVm -Name 'sysprepLab')) {
        if ($method -eq 'aib') {
            $problems.Add('buildVm.sysprepLab werkt alleen bij buildMethod vm: Image Builder voert sysprep zelf uit.')
        }
        if ((Get-OptionalProperty -InputObject $config.buildVm -Name 'continueAfterStepFailure' -Default $false) -ne $true) {
            $problems.Add('buildVm.sysprepLab werkt alleen met buildVm.continueAfterStepFailure true: de proeven van het lab leggen niets vast en laten de run altijd mislukken.')
        }
    }
    if ($method -eq 'aib' -and $null -eq $network) {
        $problems.Add('De sectie network is verplicht bij buildMethod aib.')
    }
    if ($method -eq 'aib' -and $null -ne $network -and $network.mode -eq 'own') {
        foreach ($field in 'resourceGroup', 'virtualNetwork', 'buildSubnet', 'containerInstanceSubnet') {
            $value = Get-OptionalProperty -InputObject $network -Name $field
            if ([string]::IsNullOrWhiteSpace([string] $value)) {
                $problems.Add("network.$field is verplicht bij mode own.")
            }
            elseif ($value -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$') {
                $problems.Add("network.$field bevat tekens die Azure niet toestaat in een naam.")
            }
        }
        $build = Get-OptionalProperty -InputObject $network -Name 'buildSubnet'
        $aci = Get-OptionalProperty -InputObject $network -Name 'containerInstanceSubnet'
        if ($build -and $build -ieq $aci) {
            $problems.Add('De subnets voor de build-VM en de Container Instance zijn verschillende subnets.')
        }
    }

    if ($CheckPacks) {
        foreach ($pack in $config.packs) {
            $packJson = Join-Path $RepositoryRoot "image\packs\$pack\pack.json"
            if (-not (Test-Path -LiteralPath $packJson -PathType Leaf)) {
                $problems.Add("Pakket $pack staat in de configuratie maar image/packs/$pack/pack.json bestaat niet.")
            }
        }
    }

    if ($problems.Count -gt 0) {
        throw ("De configuratie is niet geldig:`n" + (($problems | ForEach-Object { "- $_" }) -join "`n"))
    }
}

function Read-ImageConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot,

        [switch] $CheckPacks
    )

    $full = Resolve-ImageConfigPath -Path $Path -RepositoryRoot $RepositoryRoot
    $text = Get-Content -LiteralPath $full -Raw
    Assert-ImageConfig -ConfigText $text -RepositoryRoot $RepositoryRoot -CheckPacks:$CheckPacks
    return ($text | ConvertFrom-Json)
}

function Get-BytesSha256Hex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]] $Bytes
    )

    $hash = [Security.Cryptography.SHA256]::HashData($Bytes)
    return [Convert]::ToHexString($hash).ToLowerInvariant()
}

function ConvertTo-LfBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [byte[]] $Bytes
    )

    $latin1 = [Text.Encoding]::Latin1
    return $latin1.GetBytes($latin1.GetString($Bytes).Replace("`r`n", "`n"))
}

function Get-FileSha256Lf {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $bytes = [IO.File]::ReadAllBytes($Path)
    return Get-BytesSha256Hex -Bytes (ConvertTo-LfBytes -Bytes $bytes)
}

function Get-RawGitHubUrl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [Parameter(Mandatory)]
        [string] $RelativePath
    )

    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'De repository heeft de vorm eigenaar/naam.'
    }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Een build gebruikt een volledige commit-SHA van 40 tekens, nooit een branchnaam.'
    }
    if ($RelativePath -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or $RelativePath -match '(^|/)\.\.?(/|$)') {
        throw "Ongeldig pad in de repository: $RelativePath"
    }
    return "https://raw.githubusercontent.com/$Repository/$CommitSha/$RelativePath"
}

function Get-RunResourceGroupName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunId,

        [int] $RunAttempt = 1
    )

    if ($RunId -notmatch '^[0-9]{1,20}$') {
        throw 'Het run-ID bestaat alleen uit cijfers.'
    }
    $name = $script:RunResourceGroupPrefix + $RunId
    if ($RunAttempt -gt 1) {
        $name += "-$RunAttempt"
    }
    return $name
}

function Get-NextImageVersion {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $ExistingVersions = @(),

        [Parameter(Mandatory)]
        [datetime] $Now
    )

    $utc = $Now.ToUniversalTime()
    $highest = [int64] 0
    foreach ($version in $ExistingVersions) {
        if ($version -match '^([0-9]+)\.([0-9]+)\.([0-9]+)$' -and
            [int64] $Matches[1] -eq $utc.Year -and
            [int64] $Matches[2] -eq $utc.Month -and
            [int64] $Matches[3] -gt $highest) {
            $highest = [int64] $Matches[3]
        }
    }
    return ('{0}.{1}.{2}' -f $utc.Year, $utc.Month, ($highest + 1))
}

# De exacte naam van een imageversie zoals Get-NextImageVersion ze maakt: jaar.maand.nummer, zonder voorloopnullen, zonder spaties of een
# nieuwe regel (\z, niet $) en nooit het woord latest. De naam gaat in de naam van een resource en in het log, dus alleen deze vorm is toegestaan.
$script:ImageVersionNamePattern = '^[0-9]{4}\.(?:[1-9]|1[0-2])\.[1-9][0-9]{0,5}\z'

function Test-ImageVersionName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Version
    )

    return (-not [string]::IsNullOrEmpty($Version)) -and ($Version -cmatch $script:ImageVersionNamePattern)
}

# Een imageversie jjjj.m.n als drie getallen, of $null als de tekst die vorm niet heeft. Elk deel telt als getal: 2026.12.9 is lager dan 2026.12.10.
function ConvertTo-ImageVersionNumbers {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Version
    )

    if ([string]::IsNullOrEmpty($Version) -or $Version -cnotmatch '^([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})\z') {
        return $null
    }
    return , @([int64] $Matches[1], [int64] $Matches[2], [int64] $Matches[3])
}

# -1, 0 of 1: de eerste versie is lager dan, gelijk aan of hoger dan de tweede. Een tekst die geen versie jjjj.m.n is, is een fout.
function Compare-ImageVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Left,

        [Parameter(Mandatory)]
        [string] $Right
    )

    $a = ConvertTo-ImageVersionNumbers -Version $Left
    $b = ConvertTo-ImageVersionNumbers -Version $Right
    if ($null -eq $a -or $null -eq $b) {
        throw 'Een imageversie heeft de vorm jjjj.m.n; alleen die zijn te vergelijken.'
    }
    for ($index = 0; $index -lt 3; $index++) {
        if ($a[$index] -lt $b[$index]) { return -1 }
        if ($a[$index] -gt $b[$index]) { return 1 }
    }
    return 0
}

# De invoer van de run: bij mode test hoort een exacte versie, bij elke andere mode is die leeg. De ongeldige invoer zelf komt nooit in de
# melding (alleen de lengte), want hij is vrije tekst van degene die de workflow start.
function Assert-ImageBuildInput {
    [CmdletBinding()]
    param(
        [string] $Mode = 'build',

        [AllowNull()]
        [string] $Version = ''
    )

    if ($Mode -eq 'test') {
        if ([string]::IsNullOrEmpty($Version)) {
            throw "Mode test heeft de invoer 'version' nodig: de exacte naam van een bestaande imageversie, bijvoorbeeld 2026.12.1. 'latest' bestaat niet."
        }
        if (-not (Test-ImageVersionName -Version $Version)) {
            throw "De invoer 'version' ($($Version.Length) tekens) is geen exacte imageversie. Gebruik de vorm jaar.maand.nummer zonder voorloopnullen, bijvoorbeeld 2026.12.1; 'latest' en spaties zijn niet toegestaan."
        }
        return
    }
    if (-not [string]::IsNullOrEmpty($Version)) {
        throw "De invoer 'version' hoort alleen bij mode test. Bij mode $Mode is hij leeg."
    }
}

function Get-VersionFromArtifactId {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $ArtifactId
    )

    if ($ArtifactId -match '/galleries/([^/]+)/images/([^/]+)/versions/([0-9]+\.[0-9]+\.[0-9]+)$') {
        return [pscustomobject]@{
            Gallery = $Matches[1]
            ImageDefinition = $Matches[2]
            Version = $Matches[3]
        }
    }
    return $null
}

function Read-PostPackStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [string] $Path = 'image/build/post-pack-steps.json'
    )

    $file = Join-Path $RepositoryRoot $Path
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
        return @()
    }
    $data = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
    if ((Get-OptionalProperty -InputObject $data -Name 'schemaVersion') -ne 1) {
        throw "$Path heeft een onbekende schemaVersion."
    }
    $steps = @(Get-OptionalProperty -InputObject $data -Name 'steps' -Default @())
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $steps) {
        $name = [string] (Get-OptionalProperty -InputObject $step -Name 'name' -Default '')
        $scriptPath = [string] (Get-OptionalProperty -InputObject $step -Name 'path' -Default '')
        if ($name -notmatch '^[a-z0-9][a-z0-9-]{0,62}$') {
            throw "Een stap in $Path heeft een ongeldige naam: $name"
        }
        if ($scriptPath -notmatch '^image/[A-Za-z0-9._/-]+\.ps1$' -or $scriptPath -match '(^|/)\.\.?(/|$)') {
            throw "Stap ${name}: het script staat onder image/ en heet *.ps1."
        }
        $full = Join-Path $RepositoryRoot $scriptPath
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "Stap ${name}: het script bestaat niet: $scriptPath"
        }
        foreach ($byte in [IO.File]::ReadAllBytes($full)) {
            if ($byte -gt 127) {
                throw "Stap ${name}: een script voor de VM bevat alleen ASCII."
            }
        }
        $result.Add([pscustomobject]@{
                name = $name
                scriptUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $scriptPath
                sha256Checksum = Get-FileSha256Lf -Path $full
                arguments = @(Read-PostPackArgument -StepName $name -Argument @(Get-OptionalProperty -InputObject $step -Name 'arguments' -Default @()))
            })
    }
    $names = @($result | ForEach-Object { $_.name })
    if (@($names | Select-Object -Unique).Count -ne $names.Count) {
        throw "Een stapnaam in $Path komt meer dan een keer voor."
    }
    return @($result)
}

# Een extra argument van een stap na de pakketten. De stap geeft altijd -Apply mee; wat hier staat komt erbij. Elk argument heeft
# een parameter en een waarde: letterlijk (value) of uit de configuratie van de build (source). De waarde is kort en bevat alleen
# tekens die zonder bijzondere aandacht tussen enkele aanhalingstekens kunnen staan.
$script:PostPackArgumentSources = @('appControlMode')

function Read-PostPackArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $StepName,

        [AllowEmptyCollection()]
        [object[]] $Argument = @()
    )

    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Argument | Where-Object { $null -ne $_ })) {
        $parameter = [string] (Get-OptionalProperty -InputObject $item -Name 'parameter' -Default '')
        $source = [string] (Get-OptionalProperty -InputObject $item -Name 'source' -Default '')
        $value = [string] (Get-OptionalProperty -InputObject $item -Name 'value' -Default '')
        if ($parameter -notmatch '^[A-Za-z][A-Za-z0-9]{0,40}$') {
            throw "Stap ${StepName}: de naam van een parameter is ongeldig: $parameter"
        }
        if ($parameter -ieq 'Apply') {
            throw "Stap ${StepName}: -Apply geeft de build zelf mee; zet het niet bij de argumenten."
        }
        if (($source -ne '') -eq ($value -ne '')) {
            throw "Stap ${StepName}: argument $parameter heeft precies een van source en value."
        }
        if ($source -ne '' -and $script:PostPackArgumentSources -cnotcontains $source) {
            throw "Stap ${StepName}: argument $parameter heeft een onbekende source: $source. Bekend: $($script:PostPackArgumentSources -join ', ')."
        }
        if ($value -ne '' -and $value -notmatch '^[A-Za-z0-9._-]{1,64}$') {
            throw "Stap ${StepName}: de waarde van argument $parameter bevat tekens die niet zijn toegestaan."
        }
        $result.Add([pscustomobject]@{ parameter = $parameter; source = $source; value = $value })
    }
    return @($result)
}

# Image Builder kent voor een PowerShell-stap met scriptUri geen argumenten: zo'n stap draait zonder -Apply en doet dan niets
# (de scripts zijn dan een plan). Daarom volgt elke stap het patroon van de payload: een File-stap zet het script, met de
# controlesom, op een vast pad, en een PowerShell-stap met inline roept het met -Apply aan. De inline-stap geeft de afsluitcode van het
# script door (de scripts melden een fout met afsluitcode 1 en gooien geen fout) en ruimt het tijdelijke script altijd op.
# Een regel van een inline-stap begint nooit met een [: Azure Resource Manager leest zo'n regel als een expressie.
$script:PostPackTempDirectory = 'C:\Windows\Temp'

function ConvertTo-PowerShellLiteral {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text
    )

    return "'" + $Text.Replace("'", "''") + "'"
}

function ConvertTo-PostPackCustomizer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step,

        # De waarden voor argumenten met een source, bijvoorbeeld @{ appControlMode = 'audit' }.
        [System.Collections.IDictionary] $Value = @{},

        [string] $TempDirectory = $script:PostPackTempDirectory,

        # Alleen voor de stappen die de pipeline zelf maakt en die alleen lezen (de diagnose van Prepare-Capture.ps1): zonder -Apply.
        [switch] $NoApply
    )

    $name = [string] $Step.name
    $scriptPath = "$($TempDirectory.TrimEnd('\'))\rise-step-$name.ps1"
    $arguments = [System.Collections.Generic.List[string]]::new()
    if (-not $NoApply) {
        $arguments.Add('-Apply')
    }
    foreach ($argument in @(Get-OptionalProperty -InputObject $Step -Name 'arguments' -Default @())) {
        # Een schakelaar (zoals -Lab) heeft geen waarde. Alleen stappen die de pipeline zelf maakt hebben er een: Read-PostPackArgument geeft
        # een argument uit post-pack-steps.json nooit het veld switch.
        if ((Get-OptionalProperty -InputObject $argument -Name 'switch' -Default $false) -eq $true) {
            $arguments.Add("-$($argument.parameter)")
            continue
        }
        $text = [string] (Get-OptionalProperty -InputObject $argument -Name 'value' -Default '')
        $source = [string] (Get-OptionalProperty -InputObject $argument -Name 'source' -Default '')
        if ($source -ne '') {
            if (-not $Value.Contains($source)) {
                throw "Stap ${name}: de waarde voor source $source ontbreekt."
            }
            $text = [string] $Value[$source]
        }
        if ($text -notmatch '^[A-Za-z0-9._-]{1,64}$') {
            throw "Stap ${name}: de waarde van argument $($argument.parameter) bevat tekens die niet zijn toegestaan."
        }
        $arguments.Add("-$($argument.parameter) $(ConvertTo-PowerShellLiteral -Text $text)")
    }
    $literalPath = ConvertTo-PowerShellLiteral -Text $scriptPath
    $inline = @(
        '$ErrorActionPreference = ''Stop''',
        '$global:LASTEXITCODE = 0',
        '$code = 0',
        'try {',
        "    & $literalPath $($arguments -join ' ')",
        '    $code = $LASTEXITCODE',
        '}',
        'finally {',
        "    Remove-Item -LiteralPath $literalPath -Force -ErrorAction SilentlyContinue",
        '}',
        'exit $code')
    return @(
        [ordered]@{
            type = 'File'
            name = "file-$name"
            sourceUri = [string] $Step.scriptUri
            sha256Checksum = [string] $Step.sha256Checksum
            destination = $scriptPath
        },
        [ordered]@{
            type = 'PowerShell'
            name = $name
            runElevated = $true
            runAsSystem = $true
            inline = $inline
        })
}

# De hoofdversie van Windows 11 per release, zoals die in het buildnummer staat (CurrentBuildNumber). 25H2 is een
# enablement-pakket op 24H2 en heeft het eigen nummer 26200. Een release die hier niet staat, is niet te controleren.
$script:WindowsReleaseBuild = @{
    '21h2' = '22000'
    '22h2' = '22621'
    '23h2' = '22631'
    '24h2' = '26100'
    '25h2' = '26200'
}

# Geeft het buildnummer dat bij de sku van de Marketplace-image hoort (win11-25h2-ent geeft 26200), of $null als dat niet te bepalen is.
function Get-ExpectedWindowsBuild {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Sku
    )

    if ($Sku -match '^win11-(?<release>[0-9]{2}h[12])(-|$)') {
        $release = $Matches['release'].ToLowerInvariant()
        if ($script:WindowsReleaseBuild.ContainsKey($release)) {
            return [string] $script:WindowsReleaseBuild[$release]
        }
    }
    return $null
}

# De controle na Windows Update: het OS-buildnummer van de VM is dat van de gekozen sku. Het filter van Windows Update sluit
# previews en feature updates uit, maar pint de release niet. Een andere hoofdversie laat de build mislukken. Is er geen verwacht
# nummer (de sku is niet te herleiden), dan meldt de stap dat en gaat de build door. Kan de VM het nummer niet lezen, dan is dat een
# waarschuwing. De revisie (UBR) telt niet mee: Windows Update mag het nummer na de punt laten stijgen.
function New-WindowsBuildCheckCustomizer {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $ExpectedBuild
    )

    $expected = if ([string]::IsNullOrEmpty($ExpectedBuild)) { '' } else { $ExpectedBuild }
    if ($expected -ne '' -and $expected -notmatch '^[0-9]{5}$') {
        throw "Het verwachte buildnummer is vijf cijfers, niet '$expected'."
    }
    $inline = @(
        '$ErrorActionPreference = ''Stop''',
        "`$expected = $(ConvertTo-PowerShellLiteral -Text $expected)",
        '$actual = $null',
        'try {',
        '    $actual = [string] (Get-ItemProperty -LiteralPath ''HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'').CurrentBuildNumber',
        '}',
        'catch {',
        '    $actual = $null',
        '}',
        'if ($expected -eq '''') {',
        '    Write-Output ''WAARSCHUWING: het verwachte Windows-buildnummer is niet te bepalen uit de sku; de controle is overgeslagen.''',
        '    exit 0',
        '}',
        'if ([string]::IsNullOrEmpty($actual)) {',
        '    Write-Output ''WAARSCHUWING: het Windows-buildnummer van de VM is niet te lezen; de controle is overgeslagen.''',
        '    exit 0',
        '}',
        'if ($actual -ne $expected) {',
        '    Write-Output (''FOUT: het Windows-buildnummer is '' + $actual + '' en moet '' + $expected + '' zijn. Windows Update heeft de release veranderd.'')',
        '    exit 1',
        '}',
        'Write-Output (''Windows-build '' + $actual + '' komt overeen met de sku.'')',
        'exit 0')
    return [ordered]@{
        type = 'PowerShell'
        name = 'verify-windows-build'
        runElevated = $true
        runAsSystem = $true
        inline = $inline
    }
}

# Deze namen horen bij de vaste stappen in image-template.bicep en de stap hierboven, en bij de stappen van de bouwmethode vm. Een
# stap na de pakketten mag ze niet hebben. Hetzelfde geldt voor elke naam die begint met sysprep- of file-sysprep-: dat zijn de stappen
# van het sysprep-lab (New-SysprepDiagnoseStep en New-SysprepLabStep), die ook met een achtervoegsel in de tijdenlijst komen.
$script:ReservedCustomizerNames = @(
    'restart-before-updates', 'windows-update', 'restart-after-updates', 'verify-windows-build',
    'file-install-payload', 'install-payload', 'install-packs', 'file-install-payload-final', 'install-payload-final',
    'file-prepare-capture-mark', 'prepare-capture-mark', 'remove-build-account', 'file-prepare-capture', 'prepare-capture')
$script:ReservedCustomizerPrefixes = @('sysprep-', 'file-sysprep-')

function Assert-UniqueCustomizerName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Customizer
    )

    $names = @($Customizer | ForEach-Object { [string] $_['name'] })
    foreach ($name in $names) {
        if ($script:ReservedCustomizerNames -contains $name) {
            throw "De naam $name is van een vaste stap van het sjabloon. Kies een andere naam voor een stap na de pakketten."
        }
        foreach ($prefix in $script:ReservedCustomizerPrefixes) {
            if ($name.StartsWith($prefix, [StringComparison]::Ordinal)) {
                throw "De naam $name begint met $prefix en is van het sysprep-lab van de bouwmethode vm. Kies een andere naam voor een stap na de pakketten."
            }
        }
    }
    if (@($names | Select-Object -Unique).Count -ne $names.Count) {
        throw 'Twee stappen in het sjabloon hebben dezelfde naam.'
    }
}

# --- De stappen van de bouwmethode vm ---

$script:BuildTempDirectory = 'C:\Windows\Temp'
$script:BuildManifestChunkSize = 1000
$script:BuildPacksScriptPath = 'C:\RISE-build\vm\Install-Packs.ps1'
# De namen van de bouw-VM. Het beheerdersaccount van de bouw heet anders dan dat van een test-VM (riseadmin), zodat de controle op de
# test-VM kan zien of het bouwaccount in het image is blijven staan.
$script:BuildVmName = 'vm-risebuild'
$script:BuildComputerName = 'risebuild'
$script:BuildAdminUsername = 'risebuilder'
# Het beheerdersaccount van een test-VM (de standaardwaarde van adminUsername in test-vm.bicep; New-TestVmParameters geeft hem ook
# uitdrukkelijk mee). Het verschilt van dat van de bouw: anders bewijst de controle op de test-VM niets.
$script:TestVmAdminUsername = 'riseadmin'

# De test-VM moet een ander beheerdersaccount hebben dan de bouw-VM: heten ze hetzelfde, dan zegt het ontbreken van dat account op de
# test-VM niets over het image. Beide namen zijn vaste waarden van de pipeline (geen invoer); een test houdt ze ook uit elkaar en vergelijkt
# de standaardwaarde in test-vm.bicep met de naam hier.
function Assert-TestVmAdminDiffersFromBuildAdmin {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $BuildAdminName,

        [Parameter(Mandatory)]
        [string] $TestAdminName
    )

    if ($BuildAdminName -ieq $TestAdminName) {
        throw "Het beheerdersaccount van de test-VM heet hetzelfde als dat van de bouw-VM ($BuildAdminName). Dan bewijst de controle op de test-VM niets over het image: geef de test-VM een ander adminUsername."
    }
}

# De stap rond het beheerdersaccount van de bouw-VM, vlak voor Prepare-Capture.ps1. Het account waarmee Azure de bouw-VM inricht (de
# adminUsername, bij ons risebuilder) is het INGEBOUWDE beheerdersaccount (RID 500) onder een andere naam: gemeten in run 3, de SID
# eindigt op -500. Dat account is niet te verwijderen en hoeft ook niet weg: bij elke nieuwe VM uit een gegeneraliseerd image zet de
# provisioning van Azure een beheerdersaccount met de naam en het wachtwoord van die VM (afgeleid uit Learn, niet gemeten; de test-VM
# bewijst dat er geen risebuilder achterblijft, zie New-TestVmHygieneLine). De regels zijn Windows PowerShell 5.1 en gebruiken alleen
# cmdlets. De naam is de vaste naam van de bouw, nooit een invoer. De stap werkt op de SID, niet op de naam, en kent drie uitkomsten:
#   - RID 500 (het ingebouwde account): er wordt niets verwijderd (ook geen profiel of map) en de stap slaagt, zonder waarschuwing. De
#     resultaatregel RISE-ACCOUNT zegt builtin true, het RID en hoeveel profielen en mappen er stonden (alleen gelezen).
#   - een ander RID kleiner dan 1000 (501 Guest, 503 DefaultAccount, 504 WDAGUtilityAccount enz.) of een SID die niet van een lokaal
#     account is: de stap weigert en verwijdert niets (afsluitcode 1, het RID staat in de melding).
#   - een gewoon lokaal account (RID 1000 of hoger) met de naam van de bouw: de stap verwijdert het account op die SID, de profielen via
#     Win32_UserProfile op die SID (en op een pad dat op de naam eindigt) en elke map met de naam van het account, of de naam met een punt
#     en een achtervoegsel, in de map Users op de systeemschijf. Blijft er daarna een account, een profiel of een map staan, dan MISLUKT
#     de stap (afsluitcode 1): geen waarschuwing waarmee de build doorgaat.
function New-BuildAccountRemovalStep {
    [CmdletBinding()]
    param()

    $name = $script:BuildAdminUsername
    $escaped = [regex]::Escape($name)
    $folderPattern = '^' + $escaped + '(\.[A-Za-z0-9_-]+)?$'
    $profilePattern = '\\' + $escaped + '(\.[A-Za-z0-9_-]+)?$'
    return [ordered]@{
        type = 'PowerShell'
        name = 'remove-build-account'
        runElevated = $true
        runAsSystem = $true
        inline = @(
            '$ErrorActionPreference = ''Stop''',
            "`$name = $(ConvertTo-PowerShellLiteral -Text $name)",
            "`$folderPattern = $(ConvertTo-PowerShellLiteral -Text $folderPattern)",
            "`$profilePattern = $(ConvertTo-PowerShellLiteral -Text $profilePattern)",
            '$usersRoot = Join-Path $env:SystemDrive ''Users''',
            '$sid = ''''',
            '$rid = -1',
            '$user = Get-LocalUser -Name $name -ErrorAction SilentlyContinue',
            'if ($null -ne $user) {',
            '    $sid = [string] $user.SID.Value',
            '    if ($sid -match ''^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-([0-9]+)$'') { $rid = [int] $Matches[1] }',
            '}',
            '$ridText = if ($null -eq $user) { ''geen account'' } elseif ($rid -ge 0) { ''RID '' + $rid } else { ''een onbekend RID (de SID is geen lokale SID)'' }',
            '$ridJson = if ($rid -ge 0) { [string] $rid } else { ''null'' }',
            'function Get-BuildProfile {',
            '    @(Get-CimInstance -ClassName Win32_UserProfile | Where-Object { ($sid -ne '''' -and $_.SID -eq $sid) -or $_.LocalPath -match $profilePattern })',
            '}',
            'function Get-BuildFolder {',
            '    @(Get-ChildItem -LiteralPath $usersRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $folderPattern })',
            '}',
            'if ($null -ne $user -and $rid -eq 500) {',
            '    $profileCount = -1',
            '    try { $profileCount = @(Get-BuildProfile).Count } catch { $profileCount = -1 }',
            '    Write-Output ''Het bouwaccount is het ingebouwde beheerdersaccount (RID 500) en blijft staan: het is niet te verwijderen en Azure zet bij elke nieuwe VM uit het image een beheerdersaccount met de naam en het wachtwoord van die VM.''',
            '    Write-Output (''RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":'' + $profileCount + '',"folders":'' + @(Get-BuildFolder).Count + ''}'')',
            '    exit 0',
            '}',
            'if ($null -ne $user -and $rid -lt 1000) {',
            '    Write-Output (''FOUT: het bouwaccount is niet de ingebouwde beheerder (RID 500) en heeft '' + $ridText + ''. De stap laat alleen RID 500 (de ingebouwde beheerder) staan en verwijdert alleen een gewoon lokaal account (RID 1000 of hoger); 501 is Guest, 503 DefaultAccount, 504 WDAGUtilityAccount. De stap verwijdert niets.'')',
            '    exit 1',
            '}',
            'if ($null -ne $user) {',
            '    Remove-LocalUser -SID $user.SID',
            '}',
            '$profilesRemoved = 0',
            'foreach ($item in @(Get-BuildProfile)) {',
            '    Remove-CimInstance -InputObject $item',
            '    $profilesRemoved++',
            '}',
            '$foldersRemoved = 0',
            'foreach ($item in @(Get-BuildFolder)) {',
            '    Remove-Item -LiteralPath $item.FullName -Recurse -Force',
            '    $foldersRemoved++',
            '}',
            '$stillUser = Get-LocalUser -Name $name -ErrorAction SilentlyContinue',
            '$stillProfiles = @(Get-BuildProfile).Count',
            '$stillFolders = @(Get-BuildFolder).Count',
            'if ($null -ne $stillUser -or $stillProfiles -gt 0 -or $stillFolders -gt 0) {',
            '    Write-Output (''FOUT: na het verwijderen staat er nog van het bouwaccount ('' + $ridText + ''; niet de ingebouwde beheerder): account '' + [int] ($null -ne $stillUser) + '', profielen '' + $stillProfiles + '', mappen '' + $stillFolders + ''.'')',
            '    exit 1',
            '}',
            '$presentText = if ($null -ne $user) { ''true'' } else { ''false'' }',
            'Write-Output (''RISE-ACCOUNT {"present":'' + $presentText + '',"builtin":false,"rid":'' + $ridJson + '',"removed":'' + $presentText + '',"profilesRemoved":'' + $profilesRemoved + '',"foldersRemoved":'' + $foldersRemoved + ''}'')')
    }
}

# De twee aanroepen van Prepare-Capture.ps1 in de vastlegfase van de bouwmethode vm, elk als een paar stappen (File en PowerShell, zie
# ConvertTo-PostPackCustomizer): de fase Mark (stap prepare-capture-mark, na de lockdown en VOOR de herstart: het script schrijft de
# markering waardoor de taak RISE First Boot bij die herstart niets doet) en de fase Capture (stap prepare-capture, NA de herstart: sysprep).
# Elke aanroep haalt het script zelf op (file-prepare-capture-mark en file-prepare-capture): de PowerShell-stap ruimt het tijdelijke script
# na afloop op, dus de tweede aanroep kan niet op het script van de eerste rekenen. De fase staat altijd als argument in de aanroep. De fase Capture
# krijgt ook -Strategy (buildVm.sysprepStrategy: Account, TaskS4U of StartProcess) en, als de configuratie een wachttijd noemt, -SysprepTimeoutSeconds.
function New-PrepareCaptureStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Mark', 'Capture')]
        [string] $Phase,

        # De gegevens van het script (Get-VmBuildScriptInfo: PrepareCapture).
        [Parameter(Mandatory)]
        [object] $Script,

        [System.Collections.IDictionary] $Value = @{},

        # Alleen voor de fase Capture: hoe lang het script op sysprep wacht (-SysprepTimeoutSeconds). Bij 0 geeft de pipeline de parameter niet
        # mee en geldt de standaard van het script (20 minuten).
        [int] $SysprepTimeoutSeconds = 0,

        # Alleen voor de fase Capture: de strategie van de gewone Capture (-Strategy; de productieset, zie $script:SysprepProductionStrategies). Leeg: de pipeline
        # geeft de parameter niet mee en het script gebruikt zijn eigen standaard (Account). De pipeline zelf geeft altijd een strategie mee.
        [AllowEmptyString()]
        [string] $Strategy = ''
    )

    if ($Strategy -ne '' -and $script:SysprepProductionStrategies -cnotcontains $Strategy) {
        throw "De strategie '$Strategy' is niet voor de gewone Capture. Toegestaan: $($script:SysprepProductionStrategies -join ', ')."
    }
    $arguments = [System.Collections.Generic.List[object]]::new()
    $arguments.Add([pscustomobject]@{ parameter = 'Phase'; value = $Phase })
    if ($Phase -eq 'Capture' -and $Strategy -ne '') {
        $arguments.Add([pscustomobject]@{ parameter = 'Strategy'; value = $Strategy })
    }
    if ($Phase -eq 'Capture' -and $SysprepTimeoutSeconds -gt 0) {
        $arguments.Add([pscustomobject]@{ parameter = 'SysprepTimeoutSeconds'; value = [string] $SysprepTimeoutSeconds })
    }
    $step = [pscustomobject]@{
        name = if ($Phase -eq 'Mark') { 'prepare-capture-mark' } else { 'prepare-capture' }
        scriptUri = [string] $Script.scriptUri
        sha256Checksum = [string] $Script.sha256Checksum
        arguments = @($arguments)
    }
    return @(ConvertTo-PostPackCustomizer -Step $step -Value $Value)
}

# Het sysprep-lab (buildVm.sysprepLab, zie VmBuild.Lib.ps1): de stappen die de pipeline draait als de gewone Capture met sysprep-timeout,
# sysprep-failed of sysprep-not-started faalt, of in de controlerun. Elke stap is, zoals de fasen hierboven, een File-stap en een PowerShell-stap met een eigen
# aanroep van Prepare-Capture.ps1 (de PowerShell-stap ruimt het tijdelijke script op). De namen beginnen met sysprep- (de stap) en
# file-sysprep- (het ophalen): die voorvoegsels zijn gereserveerd (Assert-UniqueCustomizerName).
$script:SysprepDiagnoseParts = @(1, 2, 4, 5, 6)

# De naam van een strategie in een stapnaam, in kleine letters met koppeltekens voor elke hoofdletter na een kleine letter: Account wordt account,
# AccountXaml account-xaml, System system, TaskS4U task-s4u, StartProcess start-process, TaskBuiltinAdmin task-builtin-admin en StartProcessBuiltinAdmin
# start-process-builtin-admin.
function Get-SysprepLabSlug {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')]
        [string] $Strategy
    )

    return ([regex]::Replace($Strategy, '(?<=[a-z])(?=[A-Z])', '-')).ToLowerInvariant()
}

# Diagnose deel N van Prepare-Capture.ps1: -Phase Diagnose -Part N, alleen lezen, dus zonder -Apply. Het script schrijft hoogstens 3300 bytes
# ASCII per deel (1 statuslog, 2 setupact.log, 3 setuperr.log en CBS.log, 4 processen, threads, taken en diensten, 5 gebeurtenissen, 6 de aanmelding en de
# taak). De pipeline draait de delen 1, 2, 4, 5 en 6 ($script:SysprepDiagnoseParts); deel 3 kan het script ook, maar de pipeline roept het niet aan.
function New-SysprepDiagnoseStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 6)]
        [int] $Part,

        [Parameter(Mandatory)]
        [object] $Script
    )

    $step = [pscustomobject]@{
        name = "sysprep-diagnose-$Part"
        scriptUri = [string] $Script.scriptUri
        sha256Checksum = [string] $Script.sha256Checksum
        arguments = @(
            [pscustomobject]@{ parameter = 'Phase'; value = 'Diagnose' },
            [pscustomobject]@{ parameter = 'Part'; value = [string] $Part })
    }
    return @(ConvertTo-PostPackCustomizer -Step $step -NoApply)
}

# Een proef van het lab: -Phase Capture -Lab -Strategy X -WeggegooideVm -Apply -SysprepTimeoutSeconds N. Het script slaat de controles van RISE
# over, ruimt resten van een eerdere poging op en meldt RISE-CAPTURE met de strategie. -WeggegooideVm zegt dat de VM na de run wordt weggegooid:
# de pipeline legt in de diagnosemodus nooit een VM vast (geen deallocate, geen generalize, geen versie).
function New-SysprepLabStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')]
        [string] $Strategy,

        [Parameter(Mandatory)]
        [ValidateRange(120, 3000)]
        [int] $TimeoutSeconds,

        [Parameter(Mandatory)]
        [object] $Script
    )

    $step = [pscustomobject]@{
        name = "sysprep-lab-$(Get-SysprepLabSlug -Strategy $Strategy)"
        scriptUri = [string] $Script.scriptUri
        sha256Checksum = [string] $Script.sha256Checksum
        arguments = @(
            [pscustomobject]@{ parameter = 'Phase'; value = 'Capture' },
            [pscustomobject]@{ parameter = 'Lab'; switch = $true },
            [pscustomobject]@{ parameter = 'Strategy'; value = $Strategy },
            [pscustomobject]@{ parameter = 'WeggegooideVm'; switch = $true },
            [pscustomobject]@{ parameter = 'SysprepTimeoutSeconds'; value = [string] $TimeoutSeconds })
    }
    return @(ConvertTo-PostPackCustomizer -Step $step)
}

# Wat de pipeline van Prepare-Capture.ps1 verwacht: de parameters -Apply en -Phase, met Mark en Capture in de ValidateSet van -Phase, en de
# resultaatregels RISE-MARK {"ok":true,"marked":true} en RISE-CAPTURE {"ok":true,"state":"..."} in de tekst. Noemt de configuratie een wachttijd
# voor sysprep (buildVm.sysprepTimeoutMinutes), dan ook de parameter -SysprepTimeoutSeconds. De gewone Capture krijgt altijd een strategie
# (buildVm.sysprepStrategy, -CaptureStrategy): dan moet -Strategy bestaan en die strategie in zijn ValidateSet staan (zonder ValidateSet in de tekst van het script).
# Heeft ze het sysprep-lab (buildVm.sysprepLab), dan
# ook de fase Diagnose met -Part (een ValidateRange van -Part moet het hoogste deel van $script:SysprepDiagnoseParts toelaten), en voor de proeven de
# parameters -Lab, -Strategy (met elke strategie van de configuratie) en
# -WeggegooideVm. De preflight controleert dit op de commit van de build, zodat een script dat de fasen niet kent de run stopt voor er iets in
# Azure is gemaakt, in plaats van na een half uur op de bouw-VM. Geeft de lijst met afwijkingen, leeg als alles klopt. Het script is Windows
# PowerShell 5.1; de syntaxis die de controle leest (de parameters, hun ValidateSet) is voor de parser van PowerShell 7 gelijk.
function Get-PrepareCaptureContractProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $ScriptText,

        [switch] $SysprepTimeout,

        [switch] $Lab,

        [AllowEmptyCollection()]
        [string[]] $Strategy = @(),

        # De strategie van de gewone Capture (buildVm.sysprepStrategy); leeg als de aanroeper er geen vraagt.
        [AllowEmptyString()]
        [string] $CaptureStrategy = ''
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($ScriptText, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) {
        $problems.Add('het script heeft parsefouten')
        return @($problems)
    }
    $sets = @{}
    $ranges = @{}
    $block = $ast.ParamBlock
    if ($null -ne $block) {
        foreach ($parameter in @($block.Parameters)) {
            $values = @()
            foreach ($attribute in @($parameter.Attributes)) {
                if ($attribute -is [System.Management.Automation.Language.AttributeAst] -and $attribute.TypeName.Name -eq 'ValidateSet') {
                    $values = @($attribute.PositionalArguments | ForEach-Object { [string] $_.Value })
                }
                if ($attribute -is [System.Management.Automation.Language.AttributeAst] -and $attribute.TypeName.Name -eq 'ValidateRange') {
                    $ranges[[string] $parameter.Name.VariablePath.UserPath] = @($attribute.PositionalArguments | ForEach-Object { $_.Value })
                }
            }
            $sets[[string] $parameter.Name.VariablePath.UserPath] = $values
        }
    }
    $needed = [System.Collections.Generic.List[string]]::new()
    $needed.Add('Apply')
    $needed.Add('Phase')
    if ($SysprepTimeout -or $Lab) {
        $needed.Add('SysprepTimeoutSeconds')
    }
    if ($Lab) {
        foreach ($name in 'Part', 'Lab', 'Strategy', 'WeggegooideVm') {
            $needed.Add($name)
        }
    }
    if ($CaptureStrategy -ne '' -and -not $needed.Contains('Strategy')) {
        $needed.Add('Strategy')
    }
    foreach ($name in $needed) {
        if (-not $sets.ContainsKey($name)) {
            $problems.Add("de parameter -$name ontbreekt")
        }
    }
    $phases = [System.Collections.Generic.List[string]]::new()
    $phases.Add('Mark')
    $phases.Add('Capture')
    if ($Lab) {
        $phases.Add('Diagnose')
    }
    if ($sets.ContainsKey('Phase')) {
        foreach ($value in $phases) {
            if ($sets['Phase'] -notcontains $value) {
                $problems.Add("-Phase kent de waarde $value niet")
            }
        }
    }
    # De strategieen: staat er een ValidateSet bij -Strategy, dan moet elke strategie van de configuratie erin staan (die van het lab en die van de gewone Capture);
    # zonder ValidateSet moet de naam als tekst in het script staan.
    $strategyNames = [System.Collections.Generic.List[string]]::new()
    if ($Lab) {
        foreach ($name in $Strategy) {
            $strategyNames.Add([string] $name)
        }
    }
    if ($CaptureStrategy -ne '' -and -not $strategyNames.Contains($CaptureStrategy)) {
        $strategyNames.Add($CaptureStrategy)
    }
    if ($sets.ContainsKey('Strategy')) {
        foreach ($name in $strategyNames) {
            $known = $false
            if (@($sets['Strategy']).Count -gt 0) {
                $known = ($sets['Strategy'] -ccontains $name)
            }
            else {
                $known = $ScriptText.Contains("'$name'")
            }
            if (-not $known) {
                $problems.Add("-Strategy kent de strategie $name niet")
            }
        }
    }
    # De delen van de diagnose: heeft -Part een ValidateRange, dan moet het hoogste deel dat de pipeline draait erin passen.
    if ($Lab -and $ranges.ContainsKey('Part') -and @($ranges['Part']).Count -ge 2) {
        $highest = [int] ($script:SysprepDiagnoseParts | Measure-Object -Maximum).Maximum
        if ([int] @($ranges['Part'])[1] -lt $highest) {
            $problems.Add("-Part laat het deel $highest niet toe")
        }
    }
    foreach ($sentinel in 'RISE-MARK {"ok":true,"marked":true}', 'RISE-CAPTURE {"ok":true,"state":"') {
        if (-not $ScriptText.Contains($sentinel)) {
            $problems.Add("de resultaatregel $sentinel ontbreekt")
        }
    }
    return @($problems)
}

# De scripts voor de VM die de bouwmethode vm naast het payload-script nodig heeft: Update-Windows.ps1 (alleen als Windows Update aan
# staat) en Prepare-Capture.ps1. Ze komen op de VM via een File-stap: de URL op de commit en de SHA-256 (LF) rekent deze functie uit.
# Prepare-Capture.ps1 moet bovendien de fasen kennen die de pipeline aanroept (Get-PrepareCaptureContractProblem), anders stopt de preflight.
function Get-VmBuildScriptInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RepositoryRoot,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [bool] $WindowsUpdate = $true,

        # Wat de configuratie van Prepare-Capture.ps1 vraagt: een wachttijd voor sysprep, het sysprep-lab met zijn strategieen en de strategie van de gewone Capture.
        [switch] $SysprepTimeout,

        [switch] $Lab,

        [AllowEmptyCollection()]
        [string[]] $LabStrategy = @(),

        [AllowEmptyString()]
        [string] $CaptureStrategy = ''
    )

    $info = @{}
    $wanted = [System.Collections.Generic.List[string]]::new()
    $wanted.Add('Prepare-Capture.ps1')
    if ($WindowsUpdate) {
        $wanted.Add('Update-Windows.ps1')
    }
    foreach ($name in $wanted) {
        $relative = "image/build/vm/$name"
        $full = Join-Path $RepositoryRoot ($relative -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
            throw "$relative ontbreekt. De bouwmethode vm heeft dit script voor de VM nodig."
        }
        foreach ($byte in [IO.File]::ReadAllBytes($full)) {
            if ($byte -gt 127) {
                throw "$relative bevat tekens buiten ASCII. Een script voor de VM bevat alleen ASCII."
            }
        }
        if ($name -eq 'Prepare-Capture.ps1') {
            $problems = @(Get-PrepareCaptureContractProblem -ScriptText ([IO.File]::ReadAllText($full)) -SysprepTimeout:$SysprepTimeout -Lab:$Lab -Strategy $LabStrategy -CaptureStrategy $CaptureStrategy)
            if ($problems.Count -gt 0) {
                $asked = "-Apply -Phase 'Mark' en -Apply -Phase 'Capture'"
                if ($CaptureStrategy -ne '') { $asked = "-Apply -Phase 'Mark' en -Apply -Phase 'Capture' -Strategy '$CaptureStrategy'" }
                if ($SysprepTimeout -or $Lab) { $asked += ' (met -SysprepTimeoutSeconds)' }
                if ($Lab) { $asked += ", -Phase 'Diagnose' -Part N en -Phase 'Capture' -Lab -Strategy X -WeggegooideVm voor het sysprep-lab" }
                throw "$relative past niet bij de pipeline: $($problems -join '; '). De pipeline roept het script aan met $asked en leest RISE-MARK en RISE-CAPTURE."
            }
        }
        $info[$name] = [pscustomobject]@{
            name = $name
            scriptUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $relative
            sha256Checksum = Get-FileSha256Lf -Path $full
        }
    }
    return [pscustomobject]@{
        UpdateWindows = if ($info.ContainsKey('Update-Windows.ps1')) { $info['Update-Windows.ps1'] } else { $null }
        PrepareCapture = $info['Prepare-Capture.ps1']
    }
}

# De geordende stappen van de build op de bouw-VM, als gegevens. Het zijn dezelfde stappen, met dezelfde namen en in dezelfde
# volgorde (besluit 13) als de customizers van image-template.bicep; een test vergelijkt ze. De types zijn die van Image Builder:
#   File           download naar de VM (sourceUri) en controleer de SHA-256 (sha256Checksum), naar destination
#   PowerShell     de regels van inline als script, als SYSTEM
#   WindowsRestart herstart de VM
#   WindowsUpdate  Update-Windows.ps1 in passes met een herstart ertussen (zie VmBuild.Lib.ps1)
# De hulpstappen van de bouwmethode zijn geen onderdeel van deze lijst: de vastlegfase (de fase Mark van Prepare-Capture.ps1, de herstart,
# de extensies verwijderen, het bouwaccount en de fase Capture) staat in MarkSteps en CaptureSteps van New-ImageBuildParameters.
function Get-ImageBuildStepList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [string] $ManifestJson,

        [Parameter(Mandatory)]
        [string] $PayloadScriptSha256,

        [AllowEmptyCollection()]
        [object[]] $PostPackSteps = @(),

        [AllowNull()]
        [object] $UpdateWindowsScript = $null,

        [string] $TempDirectory = $script:BuildTempDirectory
    )

    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'De repository heeft de vorm eigenaar/naam.'
    }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Een build gebruikt een volledige commit-SHA van 40 tekens.'
    }
    if ($ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
        throw 'De imageversie heeft de vorm jjjj.m.n.'
    }
    if ($PayloadScriptSha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'De SHA-256 van het script voor de VM bestaat uit 64 kleine hexadecimale tekens.'
    }
    $update = Get-WindowsUpdateSettings -Config $Config
    if ($update.Enabled -and $null -eq $UpdateWindowsScript) {
        throw 'Windows Update staat aan, dus de bouwmethode vm heeft het script Update-Windows.ps1 nodig (image/build/vm).'
    }

    $temp = $TempDirectory.TrimEnd('\')
    $payloadPath = "$temp\rise-install-payload.ps1"
    $payloadFinalPath = "$temp\rise-install-payload-final.ps1"
    $manifestPath = "$temp\rise-manifest.json"
    $manifestBytes = [Text.Encoding]::UTF8.GetBytes($ManifestJson)
    $manifestBase64 = [Convert]::ToBase64String($manifestBytes)
    $manifestSha256 = Get-BytesSha256Hex -Bytes $manifestBytes
    $payloadUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $script:PayloadScriptRelativePath
    $payloadArguments = "-Apply -Repository '$Repository' -CommitSha '$CommitSha' -ManifestPath '$manifestPath' -ManifestSha256 '$manifestSha256' -ImageVersion '$ImageVersion'"
    $finalArguments = "$payloadArguments -Class all -SkipBuildFolder 'vm','packs' -Clean"
    $packList = (@($Config.packs | ForEach-Object { "'$_'" }) -join ',')

    $manifestLines = [System.Collections.Generic.List[string]]::new()
    $manifestLines.Add('$ErrorActionPreference = ''Stop''')
    $manifestLines.Add('$m = ''''')
    for ($offset = 0; $offset -lt $manifestBase64.Length; $offset += $script:BuildManifestChunkSize) {
        $length = [math]::Min($script:BuildManifestChunkSize, $manifestBase64.Length - $offset)
        $manifestLines.Add('$m += ''' + $manifestBase64.Substring($offset, $length) + '''')
    }
    $manifestLines.Add("[IO.File]::WriteAllBytes('$manifestPath', [Convert]::FromBase64String(`$m))")

    $steps = [System.Collections.Generic.List[object]]::new()
    if ($update.Enabled) {
        $steps.Add([ordered]@{ type = 'WindowsRestart'; name = 'restart-before-updates'; restartTimeout = $script:BuildRestartTimeout })
        $steps.Add([ordered]@{
                type = 'WindowsUpdate'
                name = 'windows-update'
                excludeTitles = @($update.ExcludeTitles)
                updateLimit = $update.Limit
                maxPasses = $update.MaxPasses
                sourceUri = [string] $UpdateWindowsScript.scriptUri
                sha256Checksum = [string] $UpdateWindowsScript.sha256Checksum
                destination = "$temp\rise-step-update-windows.ps1"
            })
        $steps.Add([ordered]@{ type = 'WindowsRestart'; name = 'restart-after-updates'; restartTimeout = $script:BuildRestartTimeout })
    }
    $steps.Add((New-WindowsBuildCheckCustomizer -ExpectedBuild (Get-ExpectedWindowsBuild -Sku $Config.windows.sku)))
    $steps.Add([ordered]@{ type = 'File'; name = 'file-install-payload'; sourceUri = $payloadUri; sha256Checksum = $PayloadScriptSha256; destination = $payloadPath })
    $steps.Add([ordered]@{
            type = 'PowerShell'
            name = 'install-payload'
            runElevated = $true
            runAsSystem = $true
            inline = @($manifestLines) + @("& '$payloadPath' $payloadArguments -Class all")
        })
    $steps.Add([ordered]@{
            type = 'PowerShell'
            name = 'install-packs'
            runElevated = $true
            runAsSystem = $true
            inline = @('$ErrorActionPreference = ''Stop''', "& '$script:BuildPacksScriptPath' -Apply -Packs @($packList)")
        })
    $steps.Add([ordered]@{ type = 'File'; name = 'file-install-payload-final'; sourceUri = $payloadUri; sha256Checksum = $PayloadScriptSha256; destination = $payloadFinalPath })
    $steps.Add([ordered]@{
            type = 'PowerShell'
            name = 'install-payload-final'
            runElevated = $true
            runAsSystem = $true
            inline = @($manifestLines) + @(
                "& '$payloadFinalPath' $finalArguments",
                "Remove-Item -LiteralPath '$manifestPath', '$payloadPath', '$payloadFinalPath' -Force -ErrorAction SilentlyContinue")
        })

    $stepValues = @{ appControlMode = (Get-AppControlMode -Config $Config).Mode }
    $postPack = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $PostPackSteps) {
        foreach ($customizer in @(ConvertTo-PostPackCustomizer -Step $step -Value $stepValues -TempDirectory $temp)) {
            $postPack.Add($customizer)
        }
    }
    Assert-UniqueCustomizerName -Customizer @($postPack)
    foreach ($customizer in $postPack) {
        $steps.Add($customizer)
    }
    return @($steps)
}

# De parameters voor build-vm.bicep. De exacte versie van de Marketplace-image komt van de pipeline (zie VmBuild.Lib.ps1); het
# beheerderswachtwoord is voor deze VM gemaakt en gaat vooraf naar Register-AzSafeSecret. Er staan geen ID's in.
function New-BuildVmParameters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $SourceVersion,

        [AllowEmptyString()]
        [string] $AdminPassword = ''
    )

    if ($SourceVersion -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'De build-VM gebruikt een exacte versie van de Marketplace-image in de vorm 26200.1234.5678, nooit latest.'
    }
    if ([string]::IsNullOrEmpty($AdminPassword)) {
        throw 'Zonder beheerderswachtwoord maakt de pipeline geen build-VM.'
    }
    return [ordered]@{
        location = [string] $Config.galleries[0].location
        tags = $Tags
        vmName = $script:BuildVmName
        computerName = $script:BuildComputerName
        vmSize = [string] $Config.buildVm.size
        osDiskSizeGB = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'osDiskSizeGB' -Default 0)
        imagePublisher = [string] $Config.windows.publisher
        imageOffer = [string] $Config.windows.offer
        imageSku = [string] $Config.windows.sku
        imageVersion = $SourceVersion
        adminUsername = $script:BuildAdminUsername
        adminPassword = $AdminPassword
    }
}

function ConvertTo-DeploymentParameterFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters
    )

    $wrapped = [ordered]@{}
    foreach ($key in $Parameters.Keys) {
        $wrapped[$key] = [ordered]@{ value = $Parameters[$key] }
    }
    $document = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = $wrapped
    }
    return ($document | ConvertTo-Json -Depth 20)
}

function New-ImageBuildParameters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [string] $RunId,

        [int] $RunAttempt = 1,

        [Parameter(Mandatory)]
        [string] $Repository,

        [Parameter(Mandatory)]
        [string] $CommitSha,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [string] $ManifestJson,

        [Parameter(Mandatory)]
        [string] $PayloadScriptSha256,

        [AllowEmptyCollection()]
        [object[]] $PostPackSteps = @(),

        # Alleen voor de bouwmethode vm: de scripts Update-Windows.ps1 en Prepare-Capture.ps1 (Get-VmBuildScriptInfo).
        [AllowNull()]
        [object] $VmScripts = $null,

        [Parameter(Mandatory)]
        [datetime] $Now,

        [bool] $ExcludeFromLatest = $true,

        [int] $DeleteAfterHours = 8,

        # Per gallery (op de naam van de gallery) de feature DiskControllerTypes uit Resolve-DiskControllerFeature, samengevoegd met wat de definitie al heeft.
        # Een gallery zonder invoer krijgt wat de configuratie vraagt, zonder iets over de definitie te weten.
        [System.Collections.IDictionary] $DiskControllerFeature = @{},

        # Alleen voor de bouwmethode vm: de vaste bouwgroep in plaats van een groep per run.
        [string] $BuildResourceGroup = ''
    )

    if ($BuildResourceGroup) {
        if ($BuildResourceGroup -cnotmatch $script:BuildResourceGroupPattern) {
            throw 'De vaste bouwgroep heet rg-rise-imagebuild-<naam> met kleine letters, cijfers en streepjes; de opgegeven naam heeft die vorm niet.'
        }
        if ((Get-BuildMethod -Config $Config) -ne 'vm') {
            throw 'Een vaste bouwgroep kan alleen met de bouwmethode vm: Image Builder maakt zijn eigen resources.'
        }
    }
    if ($Repository -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$') {
        throw 'De repository heeft de vorm eigenaar/naam.'
    }
    if ($CommitSha -notmatch '^[0-9a-f]{40}$') {
        throw 'Een build gebruikt een volledige commit-SHA van 40 tekens.'
    }
    if ($ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
        throw 'De imageversie heeft de vorm jjjj.m.n.'
    }
    if ($PayloadScriptSha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'De SHA-256 van het script voor de VM bestaat uit 64 kleine hexadecimale tekens.'
    }
    # De schijfcontrollers van de definitie komen uit de configuratie (diskControllers), samengevoegd met wat de definitie al heeft (Resolve-DiskControllerFeature).
    $configFeature = Resolve-DiskControllerFeature -Config $Config
    foreach ($pack in $Config.packs) {
        if ($pack -notmatch '^[a-z][a-z0-9-]{1,38}[a-z0-9]$') {
            throw "Ongeldige pakketnaam: $pack"
        }
    }

    $utc = $Now.ToUniversalTime()
    $created = $utc.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $deleteAfter = $utc.AddHours($DeleteAfterHours).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    # Met een vaste bouwgroep is dat de groep waarin de bouw-VM en de test-VM's staan.
    $runResourceGroup = if ($BuildResourceGroup) { $BuildResourceGroup } else { Get-RunResourceGroupName -RunId $RunId -RunAttempt $RunAttempt }

    $projectTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' }
    $runGroupTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-run' = $RunId
        'rise-created-utc' = $created
        'delete-after' = $deleteAfter
    }
    $managedTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-run' = $RunId
        'rise-created-utc' = $created
    }
    $artifactTags = [ordered]@{
        'rise-owner' = 'rise'
        workload = 'rise'
        'rise-commit' = $CommitSha
        'rise-image-version' = $ImageVersion
        'rise-windows' = ('{0}/{1}/{2}' -f $Config.windows.publisher, $Config.windows.offer, $Config.windows.sku)
    }

    $primary = $Config.galleries[0]
    $galleryParameters = [System.Collections.Generic.List[object]]::new()
    $templateGalleries = [System.Collections.Generic.List[object]]::new()
    foreach ($gallery in $Config.galleries) {
        $resolved = $configFeature
        if ($DiskControllerFeature.Contains($gallery.name)) { $resolved = $DiskControllerFeature[$gallery.name] }
        $parameters = [ordered]@{
            location = $gallery.location
            galleryName = $gallery.name
            imageDefinitionName = $Config.imageDefinition
            imageSku = $Config.windows.sku
            diskControllerFeatures = @($resolved.Features)
            allowUpdateImage = $true
            tags = $projectTags
        }
        $galleryParameters.Add([pscustomobject]@{
                Name = $gallery.name
                ResourceGroup = $gallery.resourceGroup
                Parameters = $parameters
            })
        $templateGalleries.Add([ordered]@{
                name = $gallery.name
                resourceGroup = $gallery.resourceGroup
                targetRegions = @($gallery.targetRegions | ForEach-Object {
                        [ordered]@{ name = $_.name; replicaCount = [int] $_.replicaCount }
                    })
            })
    }

    $network = $null
    $networkConfig = Get-OptionalProperty -InputObject $Config -Name 'network'
    $method = Get-BuildMethod -Config $Config
    if ($method -eq 'aib' -and $networkConfig.mode -eq 'own') {
        $network = [pscustomobject]@{
            ResourceGroup = $networkConfig.resourceGroup
            Parameters = [ordered]@{
                location = $primary.location
                virtualNetworkName = $networkConfig.virtualNetwork
                buildSubnetName = $networkConfig.buildSubnet
                containerInstanceSubnetName = $networkConfig.containerInstanceSubnet
                tags = $projectTags
            }
        }
    }

    $manifestBytes = [Text.Encoding]::UTF8.GetBytes($ManifestJson)
    $stepValues = @{ appControlMode = (Get-AppControlMode -Config $Config).Mode }
    $postPackCustomizers = [System.Collections.Generic.List[object]]::new()
    foreach ($step in $PostPackSteps) {
        foreach ($customizer in @(ConvertTo-PostPackCustomizer -Step $step -Value $stepValues)) {
            $postPackCustomizers.Add($customizer)
        }
    }
    $windowsBuildCheck = New-WindowsBuildCheckCustomizer -ExpectedBuild (Get-ExpectedWindowsBuild -Sku $Config.windows.sku)
    Assert-UniqueCustomizerName -Customizer @($postPackCustomizers)

    if ($method -eq 'vm') {
        $vmStepList = @(Get-ImageBuildStepList -Config $Config -Repository $Repository -CommitSha $CommitSha -ImageVersion $ImageVersion `
                -ManifestJson $ManifestJson -PayloadScriptSha256 $PayloadScriptSha256 -PostPackSteps $PostPackSteps `
                -UpdateWindowsScript (Get-OptionalProperty -InputObject $VmScripts -Name 'UpdateWindows'))
        $capture = Get-OptionalProperty -InputObject $VmScripts -Name 'PrepareCapture'
        if ($null -eq $capture) {
            throw 'De bouwmethode vm heeft het script Prepare-Capture.ps1 nodig (image/build/vm).'
        }
        $sysprep = Get-SysprepSettings -Config $Config
        $captureTimeoutSeconds = 0
        if ($null -ne $sysprep.TimeoutMinutes) {
            $captureTimeoutSeconds = [int] $sysprep.TimeoutMinutes * 60
        }
        # Het sysprep-lab (buildVm.sysprepLab): de diagnose-delen en de proeven, als paren van een File-stap en een PowerShell-stap.
        $labSteps = $null
        if ($null -ne $sysprep.Lab) {
            $diagnoseSteps = [System.Collections.Generic.List[object]]::new()
            foreach ($part in $script:SysprepDiagnoseParts) {
                $diagnoseSteps.Add([pscustomobject]@{ Part = [int] $part; Steps = @(New-SysprepDiagnoseStep -Part $part -Script $capture) })
            }
            $attemptSteps = [System.Collections.Generic.List[object]]::new()
            foreach ($strategy in $sysprep.Lab.Strategies) {
                $attemptSteps.Add([pscustomobject]@{
                        Strategy = [string] $strategy
                        Steps = @(New-SysprepLabStep -Strategy $strategy -TimeoutSeconds ([int] $sysprep.Lab.TimeoutMinutes * 60) -Script $capture)
                    })
            }
            $labSteps = [pscustomobject]@{
                Control = [bool] $sysprep.Lab.Control
                TimeoutMinutes = [int] $sysprep.Lab.TimeoutMinutes
                Strategies = @($sysprep.Lab.Strategies)
                DiagnoseSteps = @($diagnoseSteps)
                AttemptSteps = @($attemptSteps)
            }
        }
        return [pscustomobject]@{
            BuildMethod = 'vm'
            RunResourceGroup = $runResourceGroup
            RunResourceGroupTags = $runGroupTags
            TemplateName = $null
            Location = $primary.location
            ImageVersion = $ImageVersion
            Network = $null
            Galleries = @($galleryParameters)
            Template = $null
            Steps = $vmStepList
            # De vastlegfase heeft twee delen: MarkSteps (de fase Mark van Prepare-Capture.ps1, na de lockdown en voor de herstart) en
            # CaptureSteps (na de herstart: het bouwaccount en de fase Capture, sysprep). Zie VmBuild.Lib.ps1 (Invoke-VmCapture).
            MarkSteps = @(New-PrepareCaptureStep -Phase Mark -Script $capture -Value $stepValues)
            CaptureSteps = @(New-BuildAccountRemovalStep) + @(New-PrepareCaptureStep -Phase Capture -Script $capture -Value $stepValues -SysprepTimeoutSeconds $captureTimeoutSeconds -Strategy $sysprep.Strategy)
            # De strategie van de gewone Capture (buildVm.sysprepStrategy, standaard StartProcess) en de wachttijd op sysprep in minuten ($null: niet gevraagd, het script
            # gebruikt zijn standaard) en het sysprep-lab ($null zonder lab).
            CaptureStrategy = [string] $sysprep.Strategy
            SysprepTimeoutMinutes = $sysprep.TimeoutMinutes
            LabSteps = $labSteps
            ArtifactTags = $artifactTags
            TargetGalleries = @($templateGalleries)
            BuildTimeoutMinutes = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'buildTimeoutMinutes' -Default $script:DefaultBuildTimeoutMinutes)
        }
    }

    $template = [ordered]@{
        location = $primary.location
        templateName = $script:TemplateName
        tags = $projectTags
        managedResourceTags = $managedTags
        aibIdentityResourceGroup = $script:AibIdentityResourceGroup
        aibIdentityName = $script:AibIdentityName
        sourcePublisher = $Config.windows.publisher
        sourceOffer = $Config.windows.offer
        sourceSku = $Config.windows.sku
        sourceVersion = $Config.windows.version
        vmSize = $Config.buildVm.size
        osDiskSizeGB = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'osDiskSizeGB' -Default 0)
        buildTimeoutInMinutes = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'buildTimeoutMinutes' -Default $script:DefaultBuildTimeoutMinutes)
        networkMode = $networkConfig.mode
        imageDefinitionName = $Config.imageDefinition
        imageVersion = $ImageVersion
        galleries = @($templateGalleries)
        excludeFromLatest = $ExcludeFromLatest
        artifactTags = $artifactTags
        repository = $Repository
        commitSha = $CommitSha
        payloadScriptUri = Get-RawGitHubUrl -Repository $Repository -CommitSha $CommitSha -RelativePath $script:PayloadScriptRelativePath
        payloadScriptSha256 = $PayloadScriptSha256
        manifestBase64 = [Convert]::ToBase64String($manifestBytes)
        manifestSha256 = Get-BytesSha256Hex -Bytes $manifestBytes
        packs = @($Config.packs)
        afterUpdateCustomizers = @($windowsBuildCheck)
        postPackCustomizers = @($postPackCustomizers)
    }
    if ($networkConfig.mode -eq 'own') {
        $template['networkResourceGroup'] = $networkConfig.resourceGroup
        $template['virtualNetworkName'] = $networkConfig.virtualNetwork
        $template['buildSubnetName'] = $networkConfig.buildSubnet
        $template['containerInstanceSubnetName'] = $networkConfig.containerInstanceSubnet
    }

    return [pscustomobject]@{
        BuildMethod = 'aib'
        RunResourceGroup = $runResourceGroup
        RunResourceGroupTags = $runGroupTags
        TemplateName = $script:TemplateName
        Location = $primary.location
        ImageVersion = $ImageVersion
        Network = $network
        Galleries = @($galleryParameters)
        Template = $template
        Steps = @()
        MarkSteps = @()
        CaptureSteps = @()
        CaptureStrategy = ''
        SysprepTimeoutMinutes = $null
        LabSteps = $null
        ArtifactTags = $artifactTags
        TargetGalleries = @($templateGalleries)
        BuildTimeoutMinutes = [int] (Get-OptionalProperty -InputObject $Config.buildVm -Name 'buildTimeoutMinutes' -Default $script:DefaultBuildTimeoutMinutes)
    }
}

# --- De teststap na de build (sectie postBuild van de configuratie) ---

# De sectie appControl komt van een andere bijdrage. Staat ze er niet, dan geldt audit.
# Een build of test met appControl.mode audit levert nooit een bruikbaar examenimage: de applicatiecontrole (App Control) staat dan in audit. De samenvatting zegt dat vlak onder 'Resultaat' en de uitkomst van de
# tests heet dan 'geslaagd (auditversie)', zodat niemand een geslaagde auditversie voor een geaccepteerde versie aanziet.
$script:AuditVersionBanner = 'AUDITVERSIE: applicatiecontrole staat in audit; deze versie is nooit bruikbaar voor een examen'

function Get-AppControlMode {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'appControl'
    $mode = Get-OptionalProperty -InputObject $section -Name 'mode'
    # Per beleid een eigen modus (appControl.denyBase: de verbodsbasis, appControl.allowList: de toegestane lijst). Zonder sleutel geldt mode. De eerste gehandhaafde bouw kan zo
    # alleen de verbodsbasis handhaven. Mode is alleen enforced als beide beleidsregels gehandhaafd zijn: een bouw waarin een van beide audit is, is een auditversie (Test-AuditVersion).
    $overrides = [ordered]@{ denyBase = (Get-OptionalProperty -InputObject $section -Name 'denyBase'); allowList = (Get-OptionalProperty -InputObject $section -Name 'allowList') }
    foreach ($name in @($overrides.Keys)) {
        $value = $overrides[$name]
        if ($null -ne $value -and -not [string]::IsNullOrWhiteSpace([string] $value) -and $value -cnotin 'audit', 'enforced') {
            throw "appControl.$name is audit of enforced, niet '$value'."
        }
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string] $value)) { $overrides[$name] = $null }
    }
    $fromConfig = $true
    if ($null -eq $mode -or [string]::IsNullOrWhiteSpace([string] $mode)) {
        $base = 'audit'
        $fromConfig = $false
    }
    else {
        if ($mode -cnotin 'audit', 'enforced') {
            throw "appControl.mode is audit of enforced, niet '$mode'."
        }
        $base = [string] $mode
    }
    $deny = $(if ($null -ne $overrides['denyBase']) { [string] $overrides['denyBase'] } else { $base })
    $allow = $(if ($null -ne $overrides['allowList']) { [string] $overrides['allowList'] } else { $base })
    # De productiecontrole: een bouw met mode enforced heeft geen van beide beleidsregels in audit (Build-Policy.ps1 weigert dat ook, mode-override-audit).
    if ($base -ceq 'enforced' -and ($deny -ceq 'audit' -or $allow -ceq 'audit')) {
        throw "appControl.mode is enforced, maar $(if ($deny -ceq 'audit') { 'appControl.denyBase' } else { 'appControl.allowList' }) is audit. Een gehandhaafde bouw heeft geen van beide beleidsregels in auditmodus; kies mode audit met een override enforced voor een testbouw, of haal de override weg."
    }
    $overall = $(if ($deny -ceq 'enforced' -and $allow -ceq 'enforced') { 'enforced' } else { 'audit' })
    return [pscustomobject]@{
        Mode = $overall
        FromConfig = $fromConfig
        DenyBase = $deny
        AllowList = $allow
        Mixed = ($deny -cne $allow)
        HasOverride = ($null -ne $overrides['denyBase'] -or $null -ne $overrides['allowList'])
    }
}

# Is de applicatiecontrole van deze configuratie een audit? Dan is elke versie die ermee gebouwd of getest wordt een auditversie: nooit bruikbaar voor een examen (AuditVersionBanner). Gooit niet.
function Test-AuditVersion {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Config
    )

    try {
        return ((Get-AppControlMode -Config $Config).Mode -eq 'audit')
    }
    catch {
        return $false
    }
}

# De gehandhaafde variant van mode test (postBuild.appControlVariant, zie AppControlVariant.Lib.ps1): welke beleidsregel gehandhaafd wordt (denyBase en allowList, standaard audit) en hoeveel minuten
# de herstelknop wacht (standaard 60). Active is true zodra een van beide enforced is; Policies is dan deny, allow of both. Zonder de sleutel verandert er niets.
function Get-AppControlVariantSetting {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Section
    )

    $variant = Get-OptionalProperty -InputObject $Section -Name 'appControlVariant' -Default $null
    $deny = [string] (Get-OptionalProperty -InputObject $variant -Name 'denyBase' -Default 'audit')
    $allow = [string] (Get-OptionalProperty -InputObject $variant -Name 'allowList' -Default 'audit')
    $policies = ''
    if ($deny -ceq 'enforced' -and $allow -ceq 'enforced') { $policies = 'both' }
    elseif ($deny -ceq 'enforced') { $policies = 'deny' }
    elseif ($allow -ceq 'enforced') { $policies = 'allow' }
    return [pscustomobject]@{
        DenyBase = $deny
        AllowList = $allow
        RecoveryMinutes = [int] (Get-OptionalProperty -InputObject $variant -Name 'recoveryMinutes' -Default 60)
        Active = ($deny -ceq 'enforced' -or $allow -ceq 'enforced')
        Policies = $policies
        FromConfig = ($null -ne $variant)
    }
}

function Get-PostBuildSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config
    )

    $section = Get-OptionalProperty -InputObject $Config -Name 'postBuild'
    $galleries = @(Get-OptionalProperty -InputObject $section -Name 'galleries' -Default @())
    if ($galleries.Count -eq 0) {
        $galleries = @($Config.galleries[0].name)
    }
    # De sites van het testprofiel: postBuild.sites als die er is (ook een lege lijst telt), anders het plafond van het image (edge.allowedSites).
    $sitesProperty = $null
    if ($null -ne $section) {
        $sitesProperty = $section.PSObject.Properties['sites']
    }
    $sites = @()
    if ($null -ne $sitesProperty) {
        $sites = @($sitesProperty.Value)
    }
    else {
        $sites = @(Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $Config -Name 'edge') -Name 'allowedSites' -Default @())
    }
    return [pscustomobject]@{
        Enabled = (Get-OptionalProperty -InputObject $section -Name 'enabled' -Default $false) -eq $true
        Galleries = @($galleries | ForEach-Object { [string] $_ })
        VmSize = [string] (Get-OptionalProperty -InputObject $section -Name 'vmSize' -Default 'Standard_D4s_v5')
        # De schijfcontroller van de test-VM (SCSI of NVMe) en de versnelde netwerkverbinding van haar netwerkkaart (de Dsv6-maten vereisen die): zie test-vm.bicep.
        DiskController = [string] (Get-OptionalProperty -InputObject $section -Name 'diskController' -Default 'SCSI')
        AcceleratedNetworking = (Get-OptionalProperty -InputObject $section -Name 'acceleratedNetworking' -Default $false) -eq $true
        FirstBootTimeoutMinutes = [int] (Get-OptionalProperty -InputObject $section -Name 'firstBootTimeoutMinutes' -Default 30)
        EntraJoin = (Get-OptionalProperty -InputObject $section -Name 'entraJoin' -Default $true) -ne $false
        PayloadOverlay = (Get-OptionalProperty -InputObject $section -Name 'payloadOverlay' -Default $false) -eq $true
        # Het veiligheidsnet van de test-VM (SafetyNet.Lib.ps1): 0 is uit, anders het aantal minuten (5 tot en met 30) tot het net afgaat.
        SafetyNetMinutes = [int] (Get-OptionalProperty -InputObject $section -Name 'safetyNetMinutes' -Default 0)
        # De gehandhaafde variant (AppControlVariant.Lib.ps1; alleen mode test): welke beleidsregel gehandhaafd wordt, hoe lang de herstelknop wacht. Active zodra een van beide enforced is.
        AppControlVariant = Get-AppControlVariantSetting -Section $section
        # De foutinjectie of de meting van mode test (Experiment.Lib.ps1): een naam uit de tabel (appid-prestart, appid-disabled of appid-meting); leeg zonder de sleutel.
        Experiment = [string] (Get-OptionalProperty -InputObject $section -Name 'experiment' -Default '')
        Sites = @($sites | ForEach-Object { [string] $_ })
        SitesFromConfig = ($null -ne $sitesProperty)
        # De ingebouwde platformapplicaties (nu alleen edge) die het testprofiel aan apps toevoegt, naast de startbestanden van de pakketten (postBuild.platformApps).
        PlatformApps = @(@(Get-OptionalProperty -InputObject $section -Name 'platformApps' -Default @()) | Where-Object { $_ } | ForEach-Object { [string] $_ })
        StartPage = [string] (Get-OptionalProperty -InputObject $section -Name 'startPage' -Default '')
        # De hulpmiddelen voor toegankelijkheid die het testprofiel aanzet (profielveld accessibility, true); de andere twee staan uit (false) zodra deze sleutel er is.
        Accessibility = @(@(Get-OptionalProperty -InputObject $section -Name 'accessibility' -Default @()) | Where-Object { $_ } | ForEach-Object { [string] $_ })
        AccessibilityFromConfig = ($null -ne $section -and $null -ne $section.PSObject.Properties['accessibility'])
        AllowedLocalUsers = @(@(Get-OptionalProperty -InputObject $section -Name 'allowedLocalUsers' -Default @()) | Where-Object { $_ } | ForEach-Object { [string] $_ })
    }
}

# Een harde grens: de build-VM en de test-VM's van een run samen blijven binnen het maximum van een proef.
function Assert-VmBudget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [int] $TestVmCount,

        [int] $BuildVmCount = 1,

        [int] $Limit = $script:MaxVmsPerRun
    )

    $planned = $BuildVmCount + $TestVmCount
    if ($planned -gt $Limit) {
        throw "Deze run zou $planned VM's aanmaken ($BuildVmCount build-VM en $TestVmCount test-VM's). Een proef maakt hoogstens $Limit VM's aan."
    }
    return $planned
}

# Het testprofiel komt uit de configuratie: de pakketten, de id's van hun startbestanden en de sites (postBuild.sites, standaard de sites van Edge uit edge.allowedSites).
function New-PostBuildProfile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [string] $RepositoryRoot = $script:ImageBuildRepositoryRoot
    )

    $settings = Get-PostBuildSettings -Config $Config
    $apps = [System.Collections.Generic.List[string]]::new()
    foreach ($pack in $Config.packs) {
        $packFile = Join-Path $RepositoryRoot "image\packs\$pack\pack.json"
        if (-not (Test-Path -LiteralPath $packFile -PathType Leaf)) {
            throw "Pakket $pack heeft geen pack.json, dus er is geen testprofiel te maken."
        }
        $description = Get-Content -LiteralPath $packFile -Raw | ConvertFrom-Json
        foreach ($start in @(Get-OptionalProperty -InputObject $description -Name 'startFiles' -Default @())) {
            $id = [string] (Get-OptionalProperty -InputObject $start -Name 'id' -Default '')
            if ($id -and -not $apps.Contains($id)) {
                $apps.Add($id)
            }
        }
    }
    # De ingebouwde platformapplicaties (postBuild.platformApps, nu alleen edge) staan na de apps van de pakketten.
    foreach ($platformApp in @($settings.PlatformApps)) {
        if ($platformApp -and -not $apps.Contains($platformApp)) {
            $apps.Add($platformApp)
        }
    }
    $profile = [ordered]@{
        schemaVersion = 1
        profileId = 'posttest'
        packs = @($Config.packs)
        apps = @($apps)
        sites = @($settings.Sites)
    }
    if ($settings.StartPage) {
        $profile['startPage'] = $settings.StartPage
    }
    # Met postBuild.accessibility (ook een lege lijst) zegt het testprofiel iets over alle drie de hulpmiddelen: aan (true) voor de genoemde, uit (false) voor de rest.
    if ($settings.AccessibilityFromConfig) {
        $accessibility = [ordered]@{}
        foreach ($tool in 'magnifier', 'narrator', 'osk') {
            $accessibility[$tool] = (@($settings.Accessibility) -ccontains $tool)
        }
        $profile['accessibility'] = $accessibility
    }
    $json = ConvertTo-Json -InputObject $profile -Depth 5 -Compress
    $check = Test-JsonAgainstSchema -Json $json -SchemaFile (Join-Path $script:ImageBuildImageRoot 'schemas\profile.schema.json')
    if (-not $check.Valid) {
        throw "Het testprofiel volgt profile.schema.json niet. $(@($check.Errors)[0])"
    }
    return [pscustomobject]@{ Profile = $profile; Json = $json }
}

# --- De sites van het testprofiel op de runner ---

# Wat een fout van de naamomzetting betekent. 'no-such-host': de naam bestaat niet of heeft geen adres (SocketError HostNotFound en NoData, of een naam die geen
# geldige hostnaam is). 'temporary': een time-out of een tijdelijke fout van de resolver (bijvoorbeeld TryAgain); daar zegt een enkele meting niets over.
function ConvertTo-HostResolutionError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Exception] $Exception
    )

    $inner = $Exception
    while ($null -ne $inner.InnerException) {
        $inner = $inner.InnerException
    }
    if ($inner -is [System.Net.Sockets.SocketException]) {
        $code = [string] $inner.SocketErrorCode
        if ($code -in 'HostNotFound', 'NoData') {
            return [pscustomobject]@{ Outcome = 'no-such-host'; Detail = $code }
        }
        return [pscustomobject]@{ Outcome = 'temporary'; Detail = $code }
    }
    if ($inner -is [System.ArgumentException]) {
        return [pscustomobject]@{ Outcome = 'no-such-host'; Detail = 'ongeldige hostnaam' }
    }
    return [pscustomobject]@{ Outcome = 'temporary'; Detail = $inner.GetType().Name }
}

# Lost een hostnaam op zoals de eerste start van de test-VM dat doet ([System.Net.Dns], zoals Resolve-RiseHostAddress in de runtime), met een tijdslimiet.
# Geeft Outcome 'resolved', 'no-such-host' of 'temporary' (zie ConvertTo-HostResolutionError) en een korte Detail. Lookup is de aanroep van de resolver (een
# Task met de adressen); de tests geven een eigen Lookup, zodat er geen DNS-aanroep in een eenheidstest zit.
function Resolve-ImageHostName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [ValidateRange(0, 120)]
        [int] $TimeoutSeconds = 10,

        [scriptblock] $Lookup = { param($HostName) [System.Net.Dns]::GetHostAddressesAsync($HostName) }
    )

    try {
        $task = & $Lookup $Name
        if (-not $task.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) {
            return [pscustomobject]@{ Outcome = 'temporary'; Detail = "geen antwoord binnen $TimeoutSeconds seconden" }
        }
        if (@($task.Result).Count -eq 0) {
            return [pscustomobject]@{ Outcome = 'no-such-host'; Detail = 'geen adres' }
        }
        return [pscustomobject]@{ Outcome = 'resolved'; Detail = '' }
    }
    catch {
        return (ConvertTo-HostResolutionError -Exception $_.Exception)
    }
}

# Controleert of elke site van het testprofiel op de runner oplosbaar is. De eerste start van de test-VM maakt het firewallplan met dezelfde naamomzetting
# (een regel rise-edge-sites-N per site) en een host zonder adres is daar een fout: apply-profile faalt dan en de eerste start komt niet klaar (zie
# image/payload/README.md). Resolver is een scriptblock dat een hostnaam krijgt en { Outcome; Detail } teruggeeft. 'no-such-host' is een probleem; een
# tijdelijke fout is een waarschuwing, want een enkele meting van de runner bewijst niet dat de naam niet bestaat.
function Test-TestProfileSiteResolution {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $Site = @(),

        [Parameter(Mandatory)]
        [scriptblock] $Resolver
    )

    $hosts = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Site | Select-Object -Unique)) {
        $answer = & $Resolver $name
        $outcome = [string] (Get-OptionalProperty -InputObject $answer -Name 'Outcome' -Default 'temporary')
        $detail = ConvertTo-SafeText -Text ([string] (Get-OptionalProperty -InputObject $answer -Name 'Detail' -Default ''))
        if ($detail.Length -gt 80) {
            $detail = $detail.Substring(0, 77) + '...'
        }
        if ($outcome -notin 'resolved', 'no-such-host', 'temporary') {
            $outcome = 'temporary'
            $detail = 'geen antwoord van de resolver'
        }
        $hosts.Add([pscustomobject]@{ Name = $name; Outcome = $outcome; Detail = $detail })
        $shown = if ($name -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,251}$') { $name } else { '(naam niet getoond)' }
        $extra = if ($detail) { " ($detail)" } else { '' }
        if ($outcome -eq 'no-such-host') {
            $problems.Add("de host '$shown' heeft geen adres$extra")
        }
        elseif ($outcome -eq 'temporary') {
            $warnings.Add("de host '$shown' van het testprofiel is op de runner niet te controleren: tijdelijke fout van de naamomzetting$extra. De controle gaat door; heeft de host echt geen adres, dan faalt de eerste start van de test-VM in apply-profile.")
        }
    }
    return [pscustomobject]@{ Sites = @($hosts | ForEach-Object { $_.Name }); Hosts = @($hosts); Problems = @($problems); Warnings = @($warnings) }
}

# Een willekeurig wachtwoord met kleine letters, hoofdletters, cijfers en een van - _ . (drie van de vier soorten is de eis van Azure).
function New-TestVmPassword {
    [CmdletBinding()]
    param(
        [ValidateRange(16, 120)]
        [int] $Length = 32
    )

    $classes = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '-_.')
    $all = -join $classes
    $random = [System.Security.Cryptography.RandomNumberGenerator]
    $chars = [System.Collections.Generic.List[char]]::new()
    foreach ($class in $classes) {
        $chars.Add($class[$random::GetInt32($class.Length)])
    }
    while ($chars.Count -lt $Length) {
        $chars.Add($all[$random::GetInt32($all.Length)])
    }
    for ($i = $chars.Count - 1; $i -gt 0; $i--) {
        $j = $random::GetInt32($i + 1)
        $swap = $chars[$i]
        $chars[$i] = $chars[$j]
        $chars[$j] = $swap
    }
    return -join $chars
}

# De Windows-computernaam van een test-VM: uniek per run, poging en index. Een test-VM die verdwijnt, laat zijn apparaat in Entra achter (Azure
# ruimt het niet op); een volgende VM met dezelfde naam kan dan niet joinen (0x801c0083: de hostnaam is al in gebruik in de tenant). Vorm: rt, de
# laatste 8 cijfers van het run-id (met nullen aangevuld), a en de poging (1 tot 9), i en de index (1 tot 99), bijvoorbeeld rt74783276a1i1. Hoogstens
# 15 tekens (Windows), alleen letters en cijfers (dus nooit alleen cijfers) en uit het run-id te herleiden, zodat een apparaat in Entra bij een
# run te vinden is. De naam van de resource blijft vm-risetest-N: die staat in de eigen resource group van de run.
function New-TestVmComputerName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $RunId,

        [int] $RunAttempt = 1,

        [Parameter(Mandatory)]
        [int] $Index
    )

    if ($RunId -notmatch '^[0-9]{1,20}$') {
        throw 'Het run-id van de computernaam van een test-VM bestaat uit 1 tot 20 cijfers.'
    }
    if ($RunAttempt -lt 1 -or $RunAttempt -gt 9) {
        throw "De poging van de run ($RunAttempt) past niet in de computernaam van een test-VM (1 tot 9)."
    }
    if ($Index -lt 1 -or $Index -gt 99) {
        throw "De index van de test-VM ($Index) past niet in de computernaam van een test-VM (1 tot 99)."
    }
    $padded = $RunId.PadLeft(8, '0')
    return ('rt' + $padded.Substring($padded.Length - 8) + 'a' + $RunAttempt + 'i' + $Index)
}

# Een geldige Windows-computernaam voor een test-VM: 1 tot 15 tekens, letters, cijfers en koppeltekens, niet alleen cijfers en niet met een
# koppelteken aan het begin of het eind.
function Test-TestVmComputerName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string] $Name
    )

    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -gt 15) {
        return $false
    }
    return ($Name -cmatch '^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$') -and ($Name -notmatch '^[0-9]+$')
}

# Eén test-VM per gallery uit postBuild.galleries, in de eerste doelregio van die gallery. Met een RunId krijgt elke VM een eigen
# computernaam (New-TestVmComputerName); zonder RunId is het plan alleen bruikbaar om de galleries en regio's te lezen, en New-TestVmParameters
# weigert dan een VM te maken.
function Get-TestVmPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Config,

        [Parameter(Mandatory)]
        [object] $Settings,

        [string] $RunId = '',

        [int] $RunAttempt = 1
    )

    $plans = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($name in $Settings.Galleries) {
        $index++
        $gallery = @($Config.galleries | Where-Object { $_.name -ieq $name }) | Select-Object -First 1
        if ($null -eq $gallery) {
            throw "postBuild.galleries noemt gallery '$name', maar die staat niet in galleries."
        }
        $computerName = ''
        if (-not [string]::IsNullOrEmpty($RunId)) {
            $computerName = New-TestVmComputerName -RunId $RunId -RunAttempt $RunAttempt -Index $index
        }
        $plans.Add([pscustomobject]@{
                Index = $index
                Gallery = [string] $gallery.name
                GalleryResourceGroup = [string] $gallery.resourceGroup
                Region = [string] @($gallery.targetRegions)[0].name
                VmName = "vm-risetest-$index"
                ComputerName = $computerName
                NetworkName = "vnet-risetest-$index"
            })
    }
    return @($plans)
}

# De parameters voor test-vm.bicep. Fase Vm maakt het netwerk en de VM, fase Entra zet de extensie voor de join.
# Er staan geen ID's in: de resource-ID van de imageversie bouwt het Bicep-bestand zelf.
function New-TestVmParameters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Plan,

        [Parameter(Mandatory)]
        [object] $Settings,

        [Parameter(Mandatory)]
        [string] $ImageDefinitionName,

        [Parameter(Mandatory)]
        [string] $ImageVersion,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Tags,

        [Parameter(Mandatory)]
        [string] $ProfileJson,

        [AllowEmptyString()]
        [string] $AdminPassword = '',

        [ValidateSet('Vm', 'Entra')]
        [string] $Phase = 'Vm'
    )

    if ($ImageVersion -notmatch '^[0-9]{4}\.[0-9]{1,2}\.[0-9]+$') {
        throw 'De test-VM gebruikt een exacte imageversie in de vorm jjjj.m.n, nooit latest.'
    }
    if (-not (Test-TestVmComputerName -Name ([string] $Plan.ComputerName))) {
        throw 'De test-VM heeft geen geldige computernaam. Maak het plan met Get-TestVmPlan -RunId: elke test-VM krijgt een eigen naam per run, poging en index.'
    }
    $parameters = [ordered]@{
        location = $Plan.Region
        tags = $Tags
        vmName = $Plan.VmName
        computerName = $Plan.ComputerName
        vmSize = $Settings.VmSize
        diskControllerType = [string] (Get-OptionalProperty -InputObject $Settings -Name 'DiskController' -Default 'SCSI')
        enableAcceleratedNetworking = ((Get-OptionalProperty -InputObject $Settings -Name 'AcceleratedNetworking' -Default $false) -eq $true)
        networkName = $Plan.NetworkName
        galleryResourceGroup = $Plan.GalleryResourceGroup
        galleryName = $Plan.Gallery
        imageDefinitionName = $ImageDefinitionName
        imageVersion = $ImageVersion
        deployVm = ($Phase -eq 'Vm')
        joinEntra = ($Phase -eq 'Entra')
    }
    if ($Phase -eq 'Vm') {
        if ([string]::IsNullOrEmpty($AdminPassword)) {
            throw 'Zonder beheerderswachtwoord maakt de pipeline geen test-VM.'
        }
        # Het beheerdersaccount van de test-VM staat hier vast, anders dan dat van de bouw-VM: de controle op de test-VM bewijst alleen iets
        # als Azure het account van de bouw niet onder dezelfde naam kan hergebruiken.
        Assert-TestVmAdminDiffersFromBuildAdmin -BuildAdminName $script:BuildAdminUsername -TestAdminName $script:TestVmAdminUsername
        $parameters['adminUsername'] = $script:TestVmAdminUsername
        $parameters['adminPassword'] = $AdminPassword
        $parameters['profileJson'] = $ProfileJson
    }
    return $parameters
}

function Get-RunCostEstimate {
    [CmdletBinding()]
    param(
        [bool] $BuildStarted = $true,

        [string] $BuildVmSize,

        [double] $BuildMinutes = 0,

        # De NAT gateway en het openbare IP-adres van het netwerk van de build-VM (alleen bouwmethode vm). Image Builder gebruikt het
        # bouwnetwerk van de installatie; dat staat niet in de schatting.
        [double] $BuildNetworkMinutes = 0,

        [object[]] $TestVms = @()
    )

    $notes = [System.Collections.Generic.List[string]]::new()
    $vmCount = 0
    $total = [double] 0
    $networkTotal = [double] 0
    $known = $true
    $measured = $BuildMinutes -gt 0
    $items = [System.Collections.Generic.List[object]]::new()
    if ($BuildStarted) {
        $minutes = if ($measured) { $BuildMinutes } else { [double] $script:AssumedBuildMinutes }
        $items.Add(@{ Role = 'build-VM'; Size = $BuildVmSize; Minutes = $minutes; NetworkMinutes = $BuildNetworkMinutes })
    }
    foreach ($vm in $TestVms) {
        $vmMinutes = [double] (Get-OptionalProperty -InputObject $vm -Name 'Minutes' -Default 0)
        $networkMinutes = [double] (Get-OptionalProperty -InputObject $vm -Name 'NetworkMinutes' -Default $vmMinutes)
        $items.Add(@{ Role = 'test-VM'; Size = [string] (Get-OptionalProperty -InputObject $vm -Name 'Size' -Default ''); Minutes = $vmMinutes; NetworkMinutes = $networkMinutes })
    }
    foreach ($item in $items) {
        $vmCount++
        if ($script:VmHourlyPriceEur.ContainsKey([string] $item.Size)) {
            $total += $script:VmHourlyPriceEur[[string] $item.Size] * ($item.Minutes / 60.0)
        }
        else {
            $known = $false
            $notes.Add("De prijs van $($item.Size) is niet bekend; de kosten van de $($item.Role) staan niet in het totaal.")
        }
        $networkTotal += ($script:NatGatewayHourlyEur + $script:PublicIpHourlyEur) * ($item.NetworkMinutes / 60.0)
    }
    $basis = if ($vmCount -eq 0) { 'geen VM aangemaakt' } elseif ($BuildStarted -and -not $measured) { 'aanname: 2 uur voor de build-VM' } else { 'gemeten duur' }
    return [pscustomobject]@{
        VmCount = $vmCount
        Eur = [math]::Round($total + $networkTotal, 2)
        VmEur = [math]::Round($total, 2)
        NetworkEur = [math]::Round($networkTotal, 2)
        PriceComplete = $known
        Basis = $basis
        Notes = @($notes)
    }
}

function Add-StepSummary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [string[]] $Line
    )

    $text = ConvertTo-SafeText -Text ($Line -join "`n")
    Write-Host $text
    if ($env:GITHUB_STEP_SUMMARY) {
        Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $text -Encoding utf8
    }
}

function Set-RunDeadline {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Utc
    )

    $script:RunDeadlineUtc = if ($null -eq $Utc) { $null } else { [datetime] $Utc }
}

# Het aantal minuten tot het einde van de bouwstap, of $null als er geen einde is ingesteld.
function Get-RunRemainingMinutes {
    [CmdletBinding()]
    param(
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    if ($null -eq $script:RunDeadlineUtc) {
        return $null
    }
    return ($script:RunDeadlineUtc - (& $Clock)).TotalMinutes
}

# Wacht tot de test Done zegt of de tijdslimiet bereikt is. Een einde van de bouwstap (Set-RunDeadline) telt ook: dan gooit de lus een
# fout, want wachten voorbij het einde van de stap geeft een stap die GitHub afbreekt zonder samenvatting.
function Invoke-WithPolling {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Probe,

        [object[]] $ProbeArgument = @(),

        [Parameter(Mandatory)]
        [int] $TimeoutSeconds,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow },

        # Seconden die niet meetellen voor de tijdslimiet: tijd die de aanroeper om een reden die niet de schuld van de test is, kwijt was (bijvoorbeeld het wachten van de
        # pipeline op het veiligheidsnet van een test-VM). De standaard is 0. Het einde van de bouwstap (Set-RunDeadline) blijft altijd gelden.
        [scriptblock] $ExtraSeconds = { 0 }
    )

    $start = & $Clock
    while ($true) {
        $answer = & $Probe @ProbeArgument
        if ($answer.Done) {
            return [pscustomobject]@{
                TimedOut = $false
                Value = $answer.Value
                WaitedSeconds = [int] ((& $Clock) - $start).TotalSeconds
            }
        }
        $elapsed = ((& $Clock) - $start).TotalSeconds
        if ($elapsed + $IntervalSeconds -gt $TimeoutSeconds + [double] (& $ExtraSeconds)) {
            return [pscustomobject]@{
                TimedOut = $true
                Value = $answer.Value
                WaitedSeconds = [int] $elapsed
            }
        }
        if ($null -ne $script:RunDeadlineUtc -and (& $Clock).AddSeconds($IntervalSeconds) -gt $script:RunDeadlineUtc) {
            throw "De tijd van de run is op: de bouwstap duurt hoogstens $($script:BuildStepTimeoutMinutes) minuten en de run eindigt $($script:BuildStepReserveMinutes) minuten eerder. Wat nog draait, ruimt de opruimstap op."
        }
        & $Sleep $IntervalSeconds
    }
}
