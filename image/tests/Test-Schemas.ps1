Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$schemaDirectory = Join-Path (Get-ImageRoot) 'schemas'
$exampleDirectory = Join-Path (Get-ImageRoot) 'examples'

function Test-AgainstSchema {
    param(
        [Parameter(Mandatory)]
        [string] $Json,

        [Parameter(Mandatory)]
        [string] $Schema
    )

    return [bool] (Test-Json -Json $Json `
            -SchemaFile (Join-Path $schemaDirectory $Schema) `
            -ErrorAction SilentlyContinue)
}

function Copy-Deep {
    param(
        [Parameter(Mandatory)]
        [object] $InputObject
    )

    return ($InputObject | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
}

function New-BasePack {
    return Copy-Deep @{
        schemaVersion = 1
        name = 'rise-testapp'
        displayName = 'RISE testapplicatie'
        publisher = 'RISE'
        version = '1.0.0'
        installDir = 'C:\Program Files\RISE Testapp'
        files = @(
            @{ name = 'setup.msi'; sha256 = ('a' * 64) }
        )
        startFiles = @(
            @{
                id = 'rise-testapp'
                path = 'testapp.exe'
                displayName = 'Testapplicatie'
                arguments = @()
            }
        )
        endpoints = @(
            @{
                host = 'license.example.nl'
                ports = @(27000)
                protocol = 'tcp'
                purpose = 'Licentieserver'
            }
        )
        license = @{ kind = 'server' }
        canExecuteCode = $false
        updatesDisabled = $true
    }
}

function Test-Pack {
    param(
        [Parameter(Mandatory)]
        [object] $Pack
    )

    return Test-AgainstSchema -Json ($Pack | ConvertTo-Json -Depth 20) `
        -Schema 'pack.schema.json'
}

Invoke-ImageTest -Name 'Schema''s zijn geldige JSON met titel' -Action {
    $files = @(Get-ChildItem -LiteralPath $schemaDirectory -Filter '*.json')
    Assert-True ($files.Count -ge 6) 'zes schema''s aanwezig'
    foreach ($file in $files) {
        $schema = Get-Content -LiteralPath $file.FullName -Raw |
            ConvertFrom-Json
        Assert-True ($null -ne $schema.PSObject.Properties['$schema']) `
            "$($file.Name) heeft een `$schema"
        Assert-True (-not [string]::IsNullOrWhiteSpace($schema.title)) `
            "$($file.Name) heeft een titel"
    }
}

Invoke-ImageTest -Name 'Voorbeeldconfiguratie en voorbeeldprofiel volgen hun schema' -Action {
    $config = Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw
    $profile = Get-Content -LiteralPath (Join-Path $exampleDirectory 'profile.sample.json') -Raw
    Assert-True (Test-AgainstSchema $config 'image-config.schema.json') 'configuratie'
    Assert-True (Test-AgainstSchema $profile 'profile.schema.json') 'profiel'
}

Invoke-ImageTest -Name 'Configuratie: onbekende sleutel en lege gallerylijst worden geweigerd; een ontbrekend netwerk alleen bij buildMethod aib' -Action {
    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json)
    $config | Add-Member -NotePropertyName subscriptionId -NotePropertyValue 'x'
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'subscriptionId hoort niet in de configuratie'

    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json)
    $config.galleries = @()
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'minstens een gallery'

    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json)
    $config.buildMethod = 'docker'
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'een onbekende bouwmethode'

    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json)
    $config.windowsUpdate.maxPasses = 13
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'hoogstens 12 passes van Windows Update'
}

Invoke-ImageTest -Name 'Configuratie: bij buildMethod vm is network niet nodig, bij aib is het verplicht' -Action {
    $sample = Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw
    Assert-True (Test-AgainstSchema $sample 'image-config.schema.json') 'het voorbeeld (vm) is geldig zonder network'
    $aib = Copy-Deep (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\rise-test-aib.json') -Raw | ConvertFrom-Json)
    Assert-Equal 'aib' $aib.buildMethod 'rise-test-aib.json is de aib-configuratie'
    Assert-True (Test-AgainstSchema ($aib | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'aib met network is geldig'

    $withoutNetwork = Copy-Deep $aib
    $withoutNetwork.PSObject.Properties.Remove('network')
    Assert-True (-not (Test-AgainstSchema ($withoutNetwork | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'netwerk is verplicht bij aib'

    $vm = Copy-Deep $aib
    $vm.buildMethod = 'vm'
    $vm.PSObject.Properties.Remove('network')
    Assert-True (Test-AgainstSchema ($vm | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'netwerk is niet nodig bij vm'

    $default = Copy-Deep $vm
    $default.PSObject.Properties.Remove('buildMethod')
    Assert-True (Test-AgainstSchema ($default | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'zonder buildMethod geldt vm en is network niet nodig'

    foreach ($name in 'rise-test.json', 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke-test-overlay.json', 'rise-smoke-control.json', 'rise-test-aib.json') {
        $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$name") -Raw
        Assert-True (Test-AgainstSchema $json 'image-config.schema.json') "de configuratie $name voldoet aan het schema"
    }
}

Invoke-ImageTest -Name 'Configuratie: buildVm.continueAfterStepFailure is een boolean en alleen de rooktest zet hem aan' -Action {
    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json)
    $config.buildVm | Add-Member -NotePropertyName continueAfterStepFailure -NotePropertyValue $true
    Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'true is geldig'
    $config.buildVm.continueAfterStepFailure = $false
    Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'false is geldig'
    $config.buildVm.continueAfterStepFailure = 'ja'
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'een tekst is geen boolean'
    $config.buildVm.continueAfterStepFailure = 1
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'een getal ook niet'
    foreach ($name in 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke-test-overlay.json', 'rise-smoke-control.json', 'rise-test.json', 'rise-test-aib.json') {
        $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$name") -Raw | ConvertFrom-Json
        $value = $null
        if ($null -ne $json.buildVm.PSObject.Properties['continueAfterStepFailure']) { $value = $json.buildVm.continueAfterStepFailure }
        Assert-Equal ($name -in 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke-test-overlay.json', 'rise-smoke-control.json') ($value -eq $true) "continueAfterStepFailure in $name"
    }
}

Invoke-ImageTest -Name 'Configuratie: postBuild.payloadOverlay is een boolean en de gewone configuraties hebben hem niet' -Action {
    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\rise-smoke-test-overlay.json') -Raw | ConvertFrom-Json)
    Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'true is geldig'
    $config.postBuild.payloadOverlay = $false
    Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') 'false is geldig'
    $config.postBuild.payloadOverlay = 'ja'
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'een tekst is geen boolean'
    $config.postBuild.payloadOverlay = 1
    Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) 'een getal ook niet'
    foreach ($name in 'rise-test.json', 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke-control.json', 'rise-test-aib.json') {
        $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$name") -Raw | ConvertFrom-Json
        Assert-True ($null -eq $json.postBuild.PSObject.Properties['payloadOverlay'] -or $json.postBuild.payloadOverlay -ne $true) "payloadOverlay staat niet aan in $name"
    }
}

Invoke-ImageTest -Name 'Configuratie: postBuild.safetyNetMinutes is een geheel getal van 0 tot en met 30; de configuraties voor mode test en de smoke-bouw zetten het net aan' -Action {
    $config = Copy-Deep (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\rise-smoke-test.json') -Raw | ConvertFrom-Json)
    Assert-Equal 12 ([int] $config.postBuild.safetyNetMinutes) 'rise-smoke-test.json heeft 12 minuten'
    Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') '12 is geldig'
    foreach ($ok in 0, 5, 30) {
        $config.postBuild.safetyNetMinutes = $ok
        Assert-True (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json') "$ok is geldig"
    }
    foreach ($bad in -1, 31, 100) {
        $config.postBuild.safetyNetMinutes = $bad
        Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) "$bad is ongeldig"
    }
    foreach ($bad in 'twaalf', 12.5, $true, @(12)) {
        $config.postBuild.safetyNetMinutes = $bad
        Assert-True (-not (Test-AgainstSchema ($config | ConvertTo-Json -Depth 20) 'image-config.schema.json')) "geen geheel getal: $(ConvertTo-Json -InputObject $bad -Compress)"
    }
    foreach ($name in 'rise-test.json', 'rise-smoke-control.json', 'rise-test-aib.json') {
        $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$name") -Raw | ConvertFrom-Json
        Assert-True ($null -eq $json.postBuild.PSObject.Properties['safetyNetMinutes']) "het veiligheidsnet staat niet aan in $name"
    }
    foreach ($name in 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-test.json', 'rise-smoke-test-overlay.json') {
        $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$name") -Raw | ConvertFrom-Json
        Assert-Equal 12 ([int] $json.postBuild.safetyNetMinutes) "het veiligheidsnet staat op 12 minuten in $name"
    }
}

Invoke-ImageTest -Name 'Configuratie: rise-smoke-deny.json bouwt een auditversie met alleen de verbodsbasis gehandhaafd en zet in het testprofiel alleen het vergrootglas aan' -Action {
    $json = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'config\rise-smoke-deny.json') -Raw | ConvertFrom-Json
    Assert-Equal 'audit' $json.appControl.mode 'mode is audit: de toegestane lijst staat in audit'
    Assert-Equal 'enforced' $json.appControl.denyBase 'de verbodsbasis wordt gehandhaafd'
    Assert-True ($null -eq $json.appControl.PSObject.Properties['allowList']) 'de toegestane lijst volgt mode'
    Assert-Equal 'magnifier,narrator,osk' (@($json.accessibility.allowed) -join ',') 'het plafond laat de drie hulpmiddelen toe'
    Assert-Equal 'magnifier' (@($json.postBuild.accessibility) -join ',') 'het testprofiel zet alleen het vergrootglas aan, zodat osk en narrator geblokkeerd blijven'
}

Invoke-ImageTest -Name 'Configuratie: buildVm.sysprepTimeoutMinutes (2 tot 50) en buildVm.sysprepLab (strategieen, control, timeoutMinutes) volgen het schema' -Action {
    $schemaFile = 'image-config.schema.json'
    $base = { Copy-Deep (Get-Content -LiteralPath (Join-Path $exampleDirectory 'image.sample.json') -Raw | ConvertFrom-Json) }
    $valid = { param($c) Test-AgainstSchema ($c | ConvertTo-Json -Depth 20) $schemaFile }
    $withTimeout = {
        param($minutes)
        $c = & $base
        $c.buildVm | Add-Member -NotePropertyName sysprepTimeoutMinutes -NotePropertyValue $minutes
        $c
    }
    foreach ($ok in 2, 20, 50) { Assert-True (& $valid (& $withTimeout $ok)) "sysprepTimeoutMinutes $ok is geldig" }
    foreach ($bad in 1, 51, 0, -5) { Assert-True (-not (& $valid (& $withTimeout $bad))) "sysprepTimeoutMinutes $bad is ongeldig" }
    Assert-True (-not (& $valid (& $withTimeout 'twintig'))) 'een tekst is geen aantal minuten'
    Assert-True (-not (& $valid (& $withTimeout 8.5))) 'ook geen breuk'

    $withLab = {
        param($lab)
        $c = & $base
        $c.buildVm | Add-Member -NotePropertyName sysprepLab -NotePropertyValue ([pscustomobject] $lab)
        $c
    }
    Assert-True (& $valid (& $withLab @{ strategies = @('AccountXaml', 'System') })) 'alleen strategies is geldig (control en timeoutMinutes zijn optioneel)'
    Assert-True (& $valid (& $withLab @{ control = $true; strategies = @('Account', 'AccountXaml', 'System'); timeoutMinutes = 8 })) 'de eerste drie strategieen, control en timeoutMinutes'
    Assert-True (& $valid (& $withLab @{ control = $true; strategies = @('Account', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin', 'System'); timeoutMinutes = 5 })) 'de strategieen van de controlerun (de vier nieuwe: TaskS4U, StartProcess, TaskBuiltinAdmin en StartProcessBuiltinAdmin)'
    Assert-True (& $valid (& $withLab @{ strategies = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') })) 'alle zeven strategieen tegelijk'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('taskS4U') }))) 'ook de nieuwe namen zijn hoofdlettergevoelig'
    Assert-True (& $valid (& $withLab @{ strategies = @('System', 'Account'); timeoutMinutes = 30 })) 'de volgorde is vrij, 30 minuten is het hoogste'
    Assert-True (-not (& $valid (& $withLab @{ control = $true }))) 'zonder strategies is het lab ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @() }))) 'een lege lijst strategieen is ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Account', 'Account') }))) 'een strategie twee keer is ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Onbekend') }))) 'een onbekende strategie is ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('account') }))) 'de naam van een strategie is hoofdlettergevoelig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Account'); timeoutMinutes = 1 }))) 'timeoutMinutes 1 is ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Account'); timeoutMinutes = 31 }))) 'timeoutMinutes 31 is ongeldig'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Account'); control = 'ja' }))) 'control is een boolean'
    Assert-True (-not (& $valid (& $withLab @{ strategies = @('Account'); extra = 1 }))) 'een onbekende sleutel in het lab is ongeldig'
}

Invoke-ImageTest -Name 'Profiel: jokertekens, schema en onbekende sleutels worden geweigerd' -Action {
    $base = Get-Content -LiteralPath (Join-Path $exampleDirectory 'profile.sample.json') -Raw | ConvertFrom-Json

    $profile = Copy-Deep $base
    $profile.sites = @('*.example.nl')
    Assert-True (-not (Test-AgainstSchema ($profile | ConvertTo-Json -Depth 20) 'profile.schema.json')) 'jokerteken in site'

    $profile = Copy-Deep $base
    $profile.sites = @('https://exam.example.nl')
    Assert-True (-not (Test-AgainstSchema ($profile | ConvertTo-Json -Depth 20) 'profile.schema.json')) 'schema in site'

    $profile = Copy-Deep $base
    $profile | Add-Member -NotePropertyName arguments -NotePropertyValue @('-x')
    Assert-True (-not (Test-AgainstSchema ($profile | ConvertTo-Json -Depth 20) 'profile.schema.json')) 'een profiel geeft geen argumenten door'

    $withUser = 'https://user' + [char] 64 + 'exam.example.nl/start'
    foreach ($bad in @('http://exam.example.nl/start', $withUser, 'https://*.example.nl/', 'exam.example.nl', 'https://exam.example.nl/a b')) {
        $profile = Copy-Deep $base
        $profile.startPage = $bad
        Assert-True (-not (Test-AgainstSchema ($profile | ConvertTo-Json -Depth 20) 'profile.schema.json')) "ongeldige startpagina: $bad"
    }

    $profile = Copy-Deep $base
    $profile.PSObject.Properties.Remove('startPage')
    Assert-True (Test-AgainstSchema ($profile | ConvertTo-Json -Depth 20) 'profile.schema.json') 'de startpagina is optioneel'
}

Invoke-ImageTest -Name 'Pakket: een geldig pakket slaagt' -Action {
    Assert-True (Test-Pack (New-BasePack)) 'basispakket'
}

Invoke-ImageTest -Name 'Pakket: onveilige beschrijvingen worden geweigerd' -Action {
    $pack = New-BasePack
    $pack.endpoints[0].host = '*.example.nl'
    Assert-True (-not (Test-Pack $pack)) 'jokerteken in een eindpunt'

    $pack = New-BasePack
    $pack.endpoints[0].host = 'license.example.nl/pad'
    Assert-True (-not (Test-Pack $pack)) 'pad in een eindpunt'

    $pack = New-BasePack
    $pack.endpoints[0].ports = @()
    Assert-True (-not (Test-Pack $pack)) 'poorten zonder inhoud'

    $pack = New-BasePack
    $pack.installDir = 'C:\ProgramData\app'
    Assert-True (-not (Test-Pack $pack)) 'installatie buiten Program Files'

    $pack = New-BasePack
    $pack.files[0].PSObject.Properties.Remove('sha256')
    Assert-True (-not (Test-Pack $pack)) 'installatiebestand zonder controlesom'

    $pack = New-BasePack
    $pack.files[0].sha256 = 'abc'
    Assert-True (-not (Test-Pack $pack)) 'controlesom met de verkeerde vorm'

    $pack = New-BasePack
    $pack.updatesDisabled = $false
    Assert-True (-not (Test-Pack $pack)) 'updater die aanstaat'

    $pack = New-BasePack
    $pack.startFiles = @()
    Assert-True (-not (Test-Pack $pack)) 'pakket zonder startbestand'

    $pack = New-BasePack
    $pack.startFiles[0].path = 'C:\Windows\System32\cmd.exe'
    Assert-True (-not (Test-Pack $pack)) 'absoluut pad als startbestand'

    $pack = New-BasePack
    $pack.schemaVersion = 2
    Assert-True (-not (Test-Pack $pack)) 'onbekende schemaversie'

    $pack = New-BasePack
    $pack | Add-Member -NotePropertyName autoStart -NotePropertyValue $true
    Assert-True (-not (Test-Pack $pack)) 'onbekende sleutel'

    $pack = New-BasePack
    $pack.startFiles[0].id = 'edge'
    Assert-True (-not (Test-Pack $pack)) 'het id edge is voor de platformapplicatie en geen pakket'

    $pack = New-BasePack
    $pack.startFiles[0].id = 'edge-viewer'
    Assert-True (Test-Pack $pack) 'een id dat met edge begint is geen reservering'
}

Invoke-ImageTest -Name 'Probe: schema en grootte' -Action {
    $probe = Copy-Deep @{
        schema = 1
        ready = $false
        imageVersion = '2026.12.1'
        windowsBuild = '26200.1000'
        profile = 'exam-sample'
        reasons = @('winrm-listening')
        checks = @{ appControlAllowEnforced = $true; winrmClosed = $false }
        time = '2026-12-21T12:00:00Z'
    }
    $json = $probe | ConvertTo-Json -Depth 5 -Compress
    Assert-True (Test-AgainstSchema $json 'probe.schema.json') 'geldige probe'
    Assert-True ([Text.Encoding]::UTF8.GetByteCount($json) -lt 3500) 'probe is kleiner dan 3500 bytes'

    $bad = Copy-Deep $probe
    $bad.checks.winrmClosed = 'nee'
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 5) 'probe.schema.json')) 'check moet een boolean zijn'

    $bad = Copy-Deep $probe
    $bad.reasons = @('WinRM Listening')
    Assert-True (-not (Test-AgainstSchema ($bad | ConvertTo-Json -Depth 5) 'probe.schema.json')) 'reden is een korte code'
}

Invoke-ImageTest -Name 'Firewall en register: schema' -Action {
    $firewall = Copy-Deep @{
        schemaVersion = 1
        rules = @(
            @{
                name = 'rise-azure-guest-agent'
                action = 'Allow'
                direction = 'Outbound'
                protocol = 'TCP'
                remoteAddresses = @('10.0.0.10')
                remotePorts = @(80, 32526)
                service = 'WindowsAzureGuestAgent'
            }
        )
    }
    Assert-True (Test-AgainstSchema ($firewall | ConvertTo-Json -Depth 8) 'firewall.schema.json') 'geldige firewallregel'
    $firewall.rules[0].name = 'azure-guest-agent'
    Assert-True (-not (Test-AgainstSchema ($firewall | ConvertTo-Json -Depth 8) 'firewall.schema.json')) 'regelnaam begint met rise-'

    $registry = Copy-Deep @{
        schemaVersion = 1
        settings = @(
            @{
                scope = 'machine'
                key = 'SOFTWARE\Policies\Microsoft\Edge'
                name = 'DownloadRestrictions'
                type = 'DWord'
                value = 3
            },
            @{
                scope = 'machine'
                key = 'SOFTWARE\Policies\Microsoft\Edge\URLBlocklist'
                name = '1'
                type = 'String'
                value = '*'
            }
        )
    }
    Assert-True (Test-AgainstSchema ($registry | ConvertTo-Json -Depth 8) 'registry.schema.json') 'geldige registerinstellingen'
    $registry.settings[0].scope = 'user'
    Assert-True (-not (Test-AgainstSchema ($registry | ConvertTo-Json -Depth 8) 'registry.schema.json')) 'scope is machine of nonadmin'
}

Write-TestSummary
