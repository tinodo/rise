Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-ImageBuild.ps1')

# De sites van het testprofiel (postBuild.sites): de instelling, de validatie, het profiel, de configuraties en de controle in de preflight dat elke host op de
# runner een adres heeft. In de rooktest van 24 december 2026 (run 51499173783) mislukte de eerste start van de test-VM in apply-profile, omdat de testconfiguraties
# de niet-bestaande host exam.example.nl in edge.allowedSites hadden en het testprofiel die lijst overnam: de firewallregel rise-edge-sites-1 had geen adres.
# Alles draait zonder netwerk: de naamomzetting is een eigen scriptblock (Lookup of Resolver) en elke context krijgt een nepresolver.

$subscription = '00000000-0000-0000-0000-000000000101'
$sha = ('a' * 40)
$baseTime = [datetime]::Parse('2026-12-24T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

function Read-ConfigObject {
    param([Parameter(Mandatory)] [string] $Name)
    return (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$Name") -Raw | ConvertFrom-Json)
}

function Assert-ConfigValid {
    param([Parameter(Mandatory)] [object] $Config)
    Assert-ImageConfig -ConfigText ($Config | ConvertTo-Json -Depth 10) -CheckPacks
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    try { & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) } } catch { $failure = $_.Exception.Message }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure }
}

function Copy-Object {
    param([Parameter(Mandatory)] [object] $InputObject)
    return ($InputObject | ConvertTo-Json -Depth 20 | ConvertFrom-Json)
}

# Een taak met de uitkomst van een naamomzetting, zoals [System.Net.Dns]::GetHostAddressesAsync ze geeft.
function New-LookupTask {
    param([ValidateSet('address', 'empty', 'fault', 'pending')] [string] $Kind, [System.Exception] $Exception)

    $source = [System.Threading.Tasks.TaskCompletionSource[System.Net.IPAddress[]]]::new()
    switch ($Kind) {
        'address' { $source.SetResult([System.Net.IPAddress[]] @([System.Net.IPAddress]::Parse('192.0.2.10'))) }
        'empty' { $source.SetResult([System.Net.IPAddress[]] @()) }
        'fault' { $source.SetException($Exception) }
    }
    return $source.Task
}

function New-SocketFault {
    param([System.Net.Sockets.SocketError] $Code)
    return [System.Net.Sockets.SocketException]::new([int] $Code)
}

# Een nepresolver voor de preflight: onthoudt welke hosts gevraagd zijn en geeft per host de uitkomst uit de tabel (standaard resolved).
function New-FakeResolver {
    param([hashtable] $Outcome = @{})

    $state = [pscustomobject]@{ Asked = [System.Collections.Generic.List[string]]::new(); Outcome = $Outcome }
    $resolver = {
        param($Name)
        $state.Asked.Add([string] $Name)
        $answer = if ($state.Outcome.ContainsKey($Name)) { $state.Outcome[$Name] } else { 'resolved' }
        $detail = switch ($answer) { 'no-such-host' { 'HostNotFound' } 'temporary' { 'TryAgain' } default { '' } }
        [pscustomobject]@{ Outcome = $answer; Detail = $detail }
    }.GetNewClosure()
    return [pscustomobject]@{ Resolver = $resolver; State = $state }
}

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Instellingen: postBuild.sites is de lijst van het testprofiel, zonder die sleutel de lijst van edge.allowedSites, en een lege lijst telt' -Action {
        $edge = [pscustomobject]@{ allowedSites = @('a.example.com', 'b.example.com') }
        $galleries = @([pscustomobject]@{ name = 'g1' })
        $default = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries; edge = $edge })
        Assert-Equal 'a.example.com,b.example.com' ($default.Sites -join ',') 'zonder postBuild.sites: de sites van het plafond'
        Assert-True (-not $default.SitesFromConfig) 'en dat is de standaard, niet de configuratie'
        $noPostBuildKey = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries; edge = $edge; postBuild = [pscustomobject]@{ enabled = $true } })
        Assert-Equal 'a.example.com,b.example.com' ($noPostBuildKey.Sites -join ',') 'een sectie postBuild zonder sites: ook het plafond'
        $subset = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries; edge = $edge; postBuild = [pscustomobject]@{ sites = @('b.example.com') } })
        Assert-Equal 'b.example.com' ($subset.Sites -join ',') 'met postBuild.sites: die lijst'
        Assert-True $subset.SitesFromConfig 'uit de configuratie'
        $empty = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries; edge = $edge; postBuild = [pscustomobject]@{ sites = @() } })
        Assert-Equal 0 @($empty.Sites).Count 'een lege lijst blijft leeg: ze valt niet terug op het plafond'
        Assert-True $empty.SitesFromConfig 'en is een keuze van de configuratie'
        $noEdge = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries })
        Assert-Equal 0 @($noEdge.Sites).Count 'zonder edge geen sites'
        Assert-True (-not $noEdge.SitesFromConfig) 'standaard'
        $single = Get-PostBuildSettings -Config ([pscustomobject]@{ galleries = $galleries; edge = [pscustomobject]@{ allowedSites = @('alleen.example.com') } })
        Assert-Equal 1 @($single.Sites).Count 'een site blijft een lijst'
    }

    Invoke-ImageTest -Name 'Testprofiel: de sites komen uit postBuild.sites (standaard edge.allowedSites), een lege lijst geeft een geldig profiel zonder sites' -Action {
        $config = Read-ImageConfig -Path 'image/config/rise-test.json'
        $profile = (New-PostBuildProfile -Config $config).Json | ConvertFrom-Json
        Assert-Equal 'example.com' (@($profile.sites) -join ',') 'zonder postBuild.sites: de sites van het plafond'

        $config.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @() -Force
        $generated = New-PostBuildProfile -Config $config
        Assert-True ($generated.Json -match '"sites":\[\]') "een lege lijst staat als [] in het profiel ($($generated.Json))"
        $check = Test-JsonAgainstSchema -Json $generated.Json -SchemaFile (Join-Path (Get-ImageRoot) 'schemas\profile.schema.json')
        Assert-True $check.Valid "het profiel zonder sites volgt profile.schema.json ($(@($check.Errors) -join '; '))"
        Assert-Equal 'rise-testapp' ((($generated.Json | ConvertFrom-Json).packs) -join ',') 'de pakketten blijven'

        $config.edge.allowedSites = @('example.com', 'example.org')
        $config.postBuild.sites = @('example.org')
        $subsetProfile = (New-PostBuildProfile -Config $config).Json | ConvertFrom-Json
        Assert-Equal 'example.org' (@($subsetProfile.sites) -join ',') 'een deelverzameling: alleen die'
        $config.postBuild.PSObject.Properties.Remove('sites')
        $restored = (New-PostBuildProfile -Config $config).Json | ConvertFrom-Json
        Assert-Equal 'example.com,example.org' (@($restored.sites) -join ',') 'zonder sleutel weer het plafond'
    }

    Invoke-ImageTest -Name 'Configuraties: de volle builds, de configuratie voor de gehandhaafde lijst (versie 2026.12.9) en de twee Office-configuraties testen hun eigen plafond met een host die bestaat; de testconfiguraties van de bestaande versie 2026.12.2 testen geen sites' -Action {
        foreach ($name in 'rise-smoke.json', 'rise-smoke-deny.json', 'rise-smoke-deny-appid-prestart.json', 'rise-smoke-deny-appid-disabled.json', 'rise-smoke-deny-appid-meting.json', 'rise-smoke-deny-knop-proef.json', 'rise-smoke-enforced.json', 'rise-smoke-office-audit.json', 'rise-smoke-enforced-office.json', 'rise-smoke-enforced-wu.json', 'rise-smoke-enforced-nvme.json', 'rise-exam-reference.json', 'rise-test.json', 'rise-test-aib.json', 'rise-smoke-control.json', 'rise-smoke-test-variant-lijst.json') {
            $config = Read-ConfigObject -Name $name
            Assert-Equal 'example.com' (@($config.edge.allowedSites) -join ',') "$name : het plafond is example.com (IANA: lost op en luistert op 443)"
            Assert-True ($null -eq $config.postBuild.PSObject.Properties['sites']) "$name : geen postBuild.sites, dus het testprofiel krijgt het plafond"
            $settings = Get-PostBuildSettings -Config $config
            Assert-Equal 'example.com' ($settings.Sites -join ',') "$name : het testprofiel heeft example.com, zodat rise-edge-sites-N echt wordt getest"
        }
        foreach ($name in 'rise-smoke-test.json', 'rise-smoke-test-overlay.json', 'rise-smoke-test-variant.json', 'rise-smoke-test-variant-beide.json') {
            $config = Read-ConfigObject -Name $name
            Assert-Equal 'exam.example.nl' (@($config.edge.allowedSites) -join ',') "$name : het plafond van de bestaande versie 2026.12.2"
            Assert-True ($null -ne $config.postBuild.PSObject.Properties['sites'] -and @($config.postBuild.sites).Count -eq 0) "$name : postBuild.sites is leeg"
            $settings = Get-PostBuildSettings -Config $config
            Assert-True ($settings.SitesFromConfig -and @($settings.Sites).Count -eq 0) "$name : het testprofiel heeft geen sites"
            Assert-True $settings.Enabled "$name : de tests staan aan"
        }
        # De voorbeelden voor de instellingen blijven op exam.example.nl staan.
        $sample = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'examples\image.sample.json') -Raw | ConvertFrom-Json
        Assert-Equal 'exam.example.nl' (@($sample.edge.allowedSites) -join ',') 'image.sample.json is een voorbeeld en blijft op exam.example.nl'
        $profileSample = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'examples\profile.sample.json') -Raw | ConvertFrom-Json
        Assert-Equal 'exam.example.nl' (@($profileSample.sites) -join ',') 'profile.sample.json ook'
        # Geen enkele configuratie noemt exam.example.nl in een lijst die in een testprofiel komt, tenzij postBuild.sites leeg is. rise-maintenance.json is geen bouwconfiguratie.
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'config') -Filter 'rise-*.json' -File | Where-Object { $_.Name -ne 'rise-maintenance.json' })) {
            $config = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
            $sites = @((Get-PostBuildSettings -Config $config).Sites)
            Assert-True ($sites -notcontains 'exam.example.nl') "$($file.Name) heeft exam.example.nl niet in het testprofiel (die host bestaat niet)"
        }
    }

    Invoke-ImageTest -Name 'Configuratie: postBuild.sites volgt het schema en is een deelverzameling van edge.allowedSites; de startpagina moet een van die sites zijn' -Action {
        $good = Read-ConfigObject -Name 'rise-test.json'
        $good.edge.allowedSites = @('example.com', 'example.org')
        foreach ($valid in @(@(), @('example.com'), @('example.org', 'example.com'))) {
            $copy = Copy-Object -InputObject $good
            $copy.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @($valid) -Force
            Assert-ConfigValid -Config $copy
        }
        $mutations = @(
            @{ Pattern = 'schema'; Name = 'een tekst in plaats van een lijst'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue 'example.com' -Force } },
            @{ Pattern = 'schema'; Name = 'een hoofdletter'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('Example.com') -Force } },
            @{ Pattern = 'schema'; Name = 'een jokerteken'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('*.example.com') -Force } },
            @{ Pattern = 'schema'; Name = 'een schema in de naam'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('https://example.com') -Force } },
            @{ Pattern = 'schema'; Name = 'dezelfde site twee keer'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.com', 'example.com') -Force } },
            @{ Pattern = 'schema'; Name = 'meer dan 20 sites'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @(1..21 | ForEach-Object { "site$_.example.com" }) -Force } },
            @{ Pattern = "postBuild\.sites: de host 'andere\.example\.com' staat niet in edge\.allowedSites"; Name = 'een site buiten het plafond'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.com', 'andere.example.com') -Force } },
            @{ Pattern = "postBuild\.sites: de host 'exam\.example\.nl' staat niet in edge\.allowedSites"; Name = 'de oude host is geen deelverzameling van example.com'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('exam.example.nl') -Force } },
            @{ Pattern = "postBuild\.startPage: de host 'example\.org' staat niet in postBuild\.sites"; Name = 'een startpagina buiten postBuild.sites'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.com') -Force; $c.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.org/start' -Force } },
            @{ Pattern = "postBuild\.startPage: de host 'example\.com' staat niet in postBuild\.sites"; Name = 'een startpagina bij een lege lijst'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @() -Force; $c.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.com/start' -Force } },
            @{ Pattern = "postBuild\.startPage: de host 'andere\.example\.com' staat niet in edge\.allowedSites"; Name = 'zonder postBuild.sites geldt het plafond'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://andere.example.com/start' -Force } }
        )
        foreach ($mutation in $mutations) {
            $copy = Copy-Object -InputObject $good
            & $mutation.Change $copy
            Assert-Throws { Assert-ConfigValid -Config $copy } $mutation.Pattern "de configuratie weigert: $($mutation.Name)"
        }
        $withPage = Copy-Object -InputObject $good
        $withPage.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.org') -Force
        $withPage.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.org/start' -Force
        Assert-ConfigValid -Config $withPage
        $defaultPage = Copy-Object -InputObject $good
        $defaultPage.postBuild | Add-Member -NotePropertyName startPage -NotePropertyValue 'https://example.org/start' -Force
        Assert-ConfigValid -Config $defaultPage
    }

    Invoke-ImageTest -Name 'Toegankelijkheid: accessibility.allowed is het plafond, postBuild.accessibility zet hulpmiddelen aan in het testprofiel (de rest uit) en is een deelverzameling van het plafond' -Action {
        $good = Read-ConfigObject -Name 'rise-test.json'
        # Zonder de sleutels verandert er niets: geen veld accessibility in het testprofiel.
        $plain = (New-PostBuildProfile -Config $good).Json | ConvertFrom-Json
        Assert-True ($null -eq $plain.PSObject.Properties['accessibility']) 'zonder postBuild.accessibility geen veld accessibility in het testprofiel'
        $settings = Get-PostBuildSettings -Config $good
        Assert-Equal 0 @($settings.Accessibility).Count 'standaard geen hulpmiddelen'
        Assert-True (-not $settings.AccessibilityFromConfig) 'en dat is de standaard'

        $copy = Copy-Object -InputObject $good
        $copy | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('osk', 'magnifier', 'narrator') }) -Force
        $copy.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @('osk', 'magnifier') -Force
        Assert-ConfigValid -Config $copy
        $generated = New-PostBuildProfile -Config $copy
        $profile = $generated.Json | ConvertFrom-Json
        Assert-Equal 'magnifier,narrator,osk' (@($profile.accessibility.PSObject.Properties.Name | Sort-Object) -join ',') 'alle drie de hulpmiddelen staan in het testprofiel'
        Assert-True ($profile.accessibility.osk -eq $true -and $profile.accessibility.magnifier -eq $true -and $profile.accessibility.narrator -eq $false) 'osk en magnifier aan, narrator uit'
        $check = Test-JsonAgainstSchema -Json $generated.Json -SchemaFile (Join-Path (Get-ImageRoot) 'schemas\profile.schema.json')
        Assert-True $check.Valid "het testprofiel volgt profile.schema.json ($(@($check.Errors) -join '; '))"
        Assert-True ($generated.Json -notmatch '\s') 'compact'

        # Een lege lijst zegt ook iets: alles uit (false), zodat acc-osk, acc-magnify en acc-narrator een oordeel hebben (moet geblokkeerd zijn).
        $none = Copy-Object -InputObject $good
        $none.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @() -Force
        $noneProfile = (New-PostBuildProfile -Config $none).Json | ConvertFrom-Json
        Assert-True ($noneProfile.accessibility.osk -eq $false -and $noneProfile.accessibility.magnifier -eq $false -and $noneProfile.accessibility.narrator -eq $false) 'een lege lijst: alles uit'
        Assert-True (Get-PostBuildSettings -Config $none).AccessibilityFromConfig 'en dat is een keuze van de configuratie'

        $mutations = @(
            @{ Pattern = 'schema'; Name = 'utilman in het plafond'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('utilman') }) -Force } },
            @{ Pattern = 'schema'; Name = 'sethc in het plafond'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('sethc') }) -Force } },
            @{ Pattern = 'schema'; Name = 'hetzelfde hulpmiddel twee keer in het plafond'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('osk', 'osk') }) -Force } },
            @{ Pattern = 'schema'; Name = 'een tekst in plaats van een lijst'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = 'osk' }) -Force } },
            @{ Pattern = 'schema'; Name = 'het plafond zonder allowed'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{}) -Force } },
            @{ Pattern = 'schema'; Name = 'een onbekende eigenschap in het plafond'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @(); extra = 1 }) -Force } },
            @{ Pattern = 'schema'; Name = 'utilman in het testprofiel'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @('utilman') -Force } },
            @{ Pattern = 'schema'; Name = 'hoofdletters in het testprofiel'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @('Osk') -Force } },
            @{ Pattern = "postBuild\.accessibility: 'osk' staat niet in accessibility\.allowed"; Name = 'een hulpmiddel zonder plafond'; Change = { param($c) $c.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @('osk') -Force } },
            @{ Pattern = "postBuild\.accessibility: 'narrator' staat niet in accessibility\.allowed"; Name = 'een hulpmiddel buiten het plafond'; Change = { param($c) $c | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('osk') }) -Force; $c.postBuild | Add-Member -NotePropertyName accessibility -NotePropertyValue @('osk', 'narrator') -Force } }
        )
        foreach ($mutation in $mutations) {
            $variant = Copy-Object -InputObject $good
            & $mutation.Change $variant
            Assert-Throws { Assert-ConfigValid -Config $variant } $mutation.Pattern "de configuratie weigert: $($mutation.Name)"
        }
        # Een plafond zonder testprofiel, en een leeg plafond, zijn geldig.
        $onlyCeiling = Copy-Object -InputObject $good
        $onlyCeiling | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @('narrator') }) -Force
        Assert-ConfigValid -Config $onlyCeiling
        $emptyCeiling = Copy-Object -InputObject $good
        $emptyCeiling | Add-Member -NotePropertyName accessibility -NotePropertyValue ([pscustomobject]@{ allowed = @() }) -Force
        Assert-ConfigValid -Config $emptyCeiling
    }

    Invoke-ImageTest -Name 'Naamomzetting: wat een fout betekent (geen adres of tijdelijk) en dat een time-out of een lege uitkomst zonder netwerk wordt herkend' -Action {
        $notFound = ConvertTo-HostResolutionError -Exception (New-SocketFault -Code HostNotFound)
        Assert-True ($notFound.Outcome -eq 'no-such-host' -and $notFound.Detail -eq 'HostNotFound') 'HostNotFound is geen adres'
        $noData = ConvertTo-HostResolutionError -Exception (New-SocketFault -Code NoData)
        Assert-True ($noData.Outcome -eq 'no-such-host' -and $noData.Detail -eq 'NoData') 'NoData: de naam bestaat maar heeft geen adres'
        $tryAgain = ConvertTo-HostResolutionError -Exception (New-SocketFault -Code TryAgain)
        Assert-True ($tryAgain.Outcome -eq 'temporary' -and $tryAgain.Detail -eq 'TryAgain') 'TryAgain is een tijdelijke fout'
        Assert-Equal 'temporary' (ConvertTo-HostResolutionError -Exception (New-SocketFault -Code ConnectionRefused)).Outcome 'een andere socketfout is tijdelijk'
        Assert-Equal 'temporary' (ConvertTo-HostResolutionError -Exception ([System.InvalidOperationException]::new('iets'))).Outcome 'een onbekende fout is tijdelijk'
        $invalid = ConvertTo-HostResolutionError -Exception ([System.ArgumentException]::new('geen geldige hostnaam'))
        Assert-True ($invalid.Outcome -eq 'no-such-host' -and $invalid.Detail -eq 'ongeldige hostnaam') 'een naam die geen hostnaam is, heeft geen adres'
        $wrapped = [System.AggregateException]::new([System.Exception[]] @((New-SocketFault -Code HostNotFound)))
        Assert-Equal 'no-such-host' (ConvertTo-HostResolutionError -Exception $wrapped).Outcome 'de fout in een AggregateException wordt gelezen'
        $deep = [System.Management.Automation.MethodInvocationException]::new('buiten', $wrapped)
        Assert-Equal 'no-such-host' (ConvertTo-HostResolutionError -Exception $deep).Outcome 'ook als de aanroep ze nog eens inpakt'

        $resolved = Resolve-ImageHostName -Name 'bestaat.example.com' -Lookup { param($n) New-LookupTask -Kind address }
        Assert-True ($resolved.Outcome -eq 'resolved' -and $resolved.Detail -eq '') 'een adres: opgelost'
        $empty = Resolve-ImageHostName -Name 'leeg.example.com' -Lookup { param($n) New-LookupTask -Kind empty }
        Assert-True ($empty.Outcome -eq 'no-such-host' -and $empty.Detail -eq 'geen adres') 'een antwoord zonder adressen: geen adres'
        $fault = Resolve-ImageHostName -Name 'weg.example.com' -Lookup { param($n) New-LookupTask -Kind fault -Exception (New-SocketFault -Code HostNotFound) }
        Assert-True ($fault.Outcome -eq 'no-such-host' -and $fault.Detail -eq 'HostNotFound') 'No such host is known'
        $transient = Resolve-ImageHostName -Name 'traag.example.com' -Lookup { param($n) New-LookupTask -Kind fault -Exception (New-SocketFault -Code TryAgain) }
        Assert-Equal 'temporary' $transient.Outcome 'een tijdelijke fout'
        $pending = Resolve-ImageHostName -Name 'hangt.example.com' -TimeoutSeconds 0 -Lookup { param($n) New-LookupTask -Kind pending }
        Assert-True ($pending.Outcome -eq 'temporary' -and $pending.Detail -match 'geen antwoord binnen 0 seconden') 'een antwoord dat niet komt: tijdelijk, met de tijdslimiet'
        $thrown = Resolve-ImageHostName -Name 'x' -Lookup { param($n) throw [System.ArgumentException]::new('ongeldig') }
        Assert-Equal 'no-such-host' $thrown.Outcome 'een lookup die zelf een ArgumentException gooit'
        Assert-Throws { Resolve-ImageHostName -Name 'x' -TimeoutSeconds 121 -Lookup { param($n) New-LookupTask -Kind address } } 'TimeoutSeconds' 'de tijdslimiet heeft een bovengrens'
    }

    Invoke-ImageTest -Name 'Controle van de sites: een host zonder adres is een probleem, een tijdelijke fout een waarschuwing, dubbele hosts worden een keer gevraagd' -Action {
        $none = New-FakeResolver
        $empty = Test-TestProfileSiteResolution -Site @() -Resolver $none.Resolver
        Assert-True (@($empty.Sites).Count -eq 0 -and @($empty.Problems).Count -eq 0 -and @($empty.Warnings).Count -eq 0 -and $none.State.Asked.Count -eq 0) 'geen sites: niets gevraagd, niets te melden'

        $fake = New-FakeResolver -Outcome @{ 'weg.example.com' = 'no-such-host'; 'traag.example.com' = 'temporary' }
        $result = Test-TestProfileSiteResolution -Site @('ok.example.com', 'weg.example.com', 'traag.example.com', 'ok.example.com') -Resolver $fake.Resolver
        Assert-Equal 'ok.example.com,weg.example.com,traag.example.com' ($fake.State.Asked -join ',') 'elke host een keer, in de volgorde van de lijst'
        Assert-Equal 3 @($result.Hosts).Count 'drie hosts'
        Assert-Equal 1 @($result.Problems).Count 'een probleem'
        Assert-True ($result.Problems[0] -eq "de host 'weg.example.com' heeft geen adres (HostNotFound)") "het probleem noemt de host en de reden ($($result.Problems[0]))"
        Assert-Equal 1 @($result.Warnings).Count 'een waarschuwing'
        Assert-True ($result.Warnings[0] -match "^de host 'traag\.example\.com' van het testprofiel is op de runner niet te controleren: tijdelijke fout van de naamomzetting \(TryAgain\)\. De controle gaat door; heeft de host echt geen adres, dan faalt de eerste start van de test-VM in apply-profile\.$") 'de waarschuwing legt uit wat het betekent'
        Assert-Equal 'resolved,no-such-host,temporary' (($result.Hosts | ForEach-Object { $_.Outcome }) -join ',') 'de uitkomst per host'

        # Een resolver die niets of onzin teruggeeft, is geen bewijs: dat is een waarschuwing en geen fout.
        $garbage = Test-TestProfileSiteResolution -Site @('a.example.com', 'b.example.com') -Resolver { param($n) if ($n -eq 'a.example.com') { $null } else { [pscustomobject]@{ Outcome = 'misschien'; Detail = 'x' } } }
        Assert-True (@($garbage.Problems).Count -eq 0 -and @($garbage.Warnings).Count -eq 2) 'geen antwoord of een onbekende uitkomst is tijdelijk'
        Assert-True ($garbage.Warnings[1] -match 'geen antwoord van de resolver') 'met de reden'
        # Een detail is kort, in ASCII-veilige tekst en zonder ID.
        $long = Test-TestProfileSiteResolution -Site @('lang.example.com') -Resolver { param($n) [pscustomobject]@{ Outcome = 'no-such-host'; Detail = ('x' * 200) + ' 00000000-0000-0000-0000-000000000901' } }
        Assert-True ($long.Problems[0].Length -lt 140 -and -not (Test-TextContainsGuid -Text $long.Problems[0])) 'een lang detail wordt ingekort'
        $odd = Test-TestProfileSiteResolution -Site @('een naam met spaties') -Resolver { param($n) [pscustomobject]@{ Outcome = 'no-such-host'; Detail = '' } }
        Assert-True ($odd.Problems[0] -eq "de host '(naam niet getoond)' heeft geen adres") 'een naam die niet in een melding past, wordt niet getoond'
    }

    # De preflight met een kopie van de repository, zodat een test een eigen configuratie kan neerzetten zonder de echte map te raken.
    $repo = Join-Path $work 'repo'
    New-Item -ItemType Directory -Path (Join-Path $repo 'image') -Force | Out-Null
    foreach ($folder in 'bicep', 'build', 'config', 'packs', 'payload', 'policy', 'schemas', 'tools') {
        $source = Join-Path (Get-ImageRoot) $folder
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $repo "image\$folder") -Recurse }
    }
    $script:BicepCalls = 0

    function New-PreflightContext {
        param([Parameter(Mandatory)] [string] $Config, [Parameter(Mandatory)] [string] $Directory, [scriptblock] $Resolver = $null, [string] $Mode = 'build')

        $script:Now = $baseTime
        $arguments = @{
            Config = $Config; Repository = 'tinodo/rise'; CommitSha = $sha; Ref = 'refs/heads/main'; RunId = '1234567890'; RunAttempt = 1
            WorkDirectory = (Join-Path $work $Directory); RepositoryRoot = $repo; Mode = $Mode
            Bicep = { param($File, $Out) $script:BicepCalls++; [IO.File]::WriteAllText($Out, '{}') }
            GitHead = { param($Root) $sha }; GitClean = { param($Root) $true }
            Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }; Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
        }
        if ($null -ne $Resolver) { $arguments['ResolveHost'] = $Resolver }
        return New-ImageBuildContext @arguments
    }

    function Set-PreflightConfig {
        param([Parameter(Mandatory)] [string] $Name, [Parameter(Mandatory)] [scriptblock] $Change, [string] $From = 'rise-smoke.json')

        $config = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$From") -Raw | ConvertFrom-Json
        & $Change $config
        [IO.File]::WriteAllText((Join-Path $repo "image\config\$Name.json"), ($config | ConvertTo-Json -Depth 10))
        return "image/config/$Name.json"
    }

    Invoke-ImageTest -Name 'Preflight: met postBuild.enabled moet elke site van het testprofiel op de runner oplosbaar zijn; de uitkomst staat in het log' -Action {
        $fake = New-FakeResolver
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke.json' -Directory 'pf1' -Resolver $fake.Resolver) }
        Assert-Equal '' $captured.Error "de preflight van rise-smoke.json slaagt (fout: '$($captured.Error)')"
        Assert-Equal 'example.com' ($fake.State.Asked -join ',') 'alleen example.com is gevraagd: de site van het testprofiel'
        Assert-True ($captured.Output -match 'Sites van het testprofiel \(de sites uit edge\.allowedSites; postBuild\.sites ontbreekt\): example\.com; op de runner oplosbaar: 1 van 1\.') "het log noemt de sites ($($captured.Output))"
        Assert-True ($captured.Output -notmatch 'Waarschuwing: de host') 'zonder waarschuwing'
        $result = Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke.json' -Directory 'pf1b' -Resolver $fake.Resolver) 6>$null
        Assert-True ($null -ne $result.TestSites -and @($result.TestSites.Sites).Count -eq 1 -and @($result.TestSites.Problems).Count -eq 0) 'het resultaat van de preflight heeft de controle van de sites'

        # De testconfiguraties van de bestaande versie hebben een lege lijst: niets te controleren.
        $none = New-FakeResolver
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke-test.json' -Directory 'pf2' -Resolver $none.Resolver -Mode test) }
        Assert-Equal '' $captured.Error "de preflight van rise-smoke-test.json slaagt (fout: '$($captured.Error)')"
        Assert-Equal 0 $none.State.Asked.Count 'er is geen host gevraagd'
        Assert-True ($captured.Output -match 'Sites van het testprofiel: geen \(postBuild\.sites is leeg\)\. De firewallregels rise-edge-sites-N worden in deze test niet beproefd\.') 'het log zegt dat er niets wordt beproefd'

        # Staan de tests uit, dan is er geen test-VM en dus ook niets te controleren.
        $off = New-FakeResolver -Outcome @{ 'example.com' = 'no-such-host' }
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-test.json' -Directory 'pf3' -Resolver $off.Resolver) }
        Assert-Equal '' $captured.Error "rise-test.json heeft postBuild.enabled false: geen controle (fout: '$($captured.Error)')"
        Assert-Equal 0 $off.State.Asked.Count 'er is geen host gevraagd'
        Assert-True ($captured.Output -match 'Tests na de build: uit' -and $captured.Output -notmatch 'Sites van het testprofiel') 'en het log zwijgt over de sites'

        # Een deelverzameling van het plafond: alleen die sites worden gevraagd.
        $subsetPath = Set-PreflightConfig -Name 'rise-sites-subset' -Change { param($c) $c.edge.allowedSites = @('example.com', 'example.org', 'example.net'); $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.org', 'example.net') }
        $subset = New-FakeResolver
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $subsetPath -Directory 'pf4' -Resolver $subset.Resolver) }
        Assert-Equal '' $captured.Error "een deelverzameling slaagt (fout: '$($captured.Error)')"
        Assert-Equal 'example.org,example.net' ($subset.State.Asked -join ',') 'alleen de sites van het testprofiel, niet de rest van het plafond'
        Assert-True ($captured.Output -match 'Sites van het testprofiel \(postBuild\.sites\): example\.org, example\.net; op de runner oplosbaar: 2 van 2\.') 'het log noemt postBuild.sites als bron'
    }

    Invoke-ImageTest -Name 'Preflight: No such host is een fout met een duidelijke tekst voor er iets is gebouwd, een tijdelijke fout een waarschuwing' -Action {
        # Een plafond met de niet-bestaande host van de rooktest van 24 december 2026.
        $missingPath = Set-PreflightConfig -Name 'rise-sites-missing' -Change { param($c) $c.edge.allowedSites = @('exam.example.nl', 'example.com') }
        $fake = New-FakeResolver -Outcome @{ 'exam.example.nl' = 'no-such-host' }
        $script:BicepCalls = 0
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $missingPath -Directory 'pf5' -Resolver $fake.Resolver) }
        Assert-True ($captured.Error -ne '') 'de preflight weigert'
        Assert-True ($captured.Error -match "^De sites van het testprofiel zijn niet allemaal oplosbaar op de runner \(de sites uit edge\.allowedSites; postBuild\.sites ontbreekt\): de host 'exam\.example\.nl' heeft geen adres \(HostNotFound\)\.") "de fout noemt de bron en de host ($($captured.Error))"
        Assert-True ($captured.Error -match 'De eerste start van de test-VM faalt dan in apply-profile') 'en wat het gevolg is'
        Assert-True ($captured.Error -match 'zie image/payload/README\.md') 'met een verwijzing'
        Assert-True ($captured.Error -match 'postBuild\.sites op een kleinere lijst \(ook een lege lijst mag; elke site moet in edge\.allowedSites staan\)') 'en wat te doen'
        Assert-True ($captured.Error -notmatch 'example\.com') 'example.com is niet het probleem en staat er niet in'
        Assert-Equal 'exam.example.nl,example.com' ($fake.State.Asked -join ',') 'alle sites zijn gecontroleerd'
        Assert-Equal 0 $script:BicepCalls 'de preflight stopte voor de Bicep-compilatie: er is niets gebouwd'
        Assert-True (-not (Test-TextContainsGuid -Text ($captured.Error + $captured.Output))) 'geen ID''s'

        # postBuild.sites kiest een bestaande host: het plafond mag de oude host houden (zoals de bestaande versie 2026.12.2).
        $okPath = Set-PreflightConfig -Name 'rise-sites-ok' -Change { param($c) $c.edge.allowedSites = @('exam.example.nl', 'example.com'); $c.postBuild | Add-Member -NotePropertyName sites -NotePropertyValue @('example.com') }
        $ok = New-FakeResolver -Outcome @{ 'exam.example.nl' = 'no-such-host' }
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $okPath -Directory 'pf6' -Resolver $ok.Resolver) }
        Assert-Equal '' $captured.Error "met postBuild.sites op een host die bestaat, slaagt de preflight (fout: '$($captured.Error)')"
        Assert-Equal 'example.com' ($ok.State.Asked -join ',') 'alleen die host is gevraagd'

        # Een tijdelijke fout van de naamomzetting stopt niets.
        $slow = New-FakeResolver -Outcome @{ 'example.com' = 'temporary' }
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke.json' -Directory 'pf7' -Resolver $slow.Resolver) }
        Assert-Equal '' $captured.Error "een tijdelijke fout is geen fout van de preflight (fout: '$($captured.Error)')"
        Assert-True ($captured.Output -match "Waarschuwing: de host 'example\.com' van het testprofiel is op de runner niet te controleren: tijdelijke fout van de naamomzetting \(TryAgain\)") 'maar wel een waarschuwing'
        Assert-True ($captured.Output -match 'op de runner oplosbaar: 0 van 1\.') 'en het log telt hem niet als opgelost'

        # Mode check roept dezelfde preflight aan en meldt de sites in de tabel; mode test (bestaande versie met een lege lijst) vraagt niets.
        $refused = New-FakeResolver -Outcome @{ 'example.com' = 'no-such-host' }
        $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context (New-PreflightContext -Config 'image/config/rise-smoke.json' -Directory 'pf8' -Resolver $refused.Resolver) -Mode build -PreflightOnly }
        Assert-True ($captured.Error -match 'faalt dan in apply-profile') 'ook de offline controle van de workflow (-PreflightOnly) weigert'
    }

    Invoke-ImageTest -Name 'Preflight: het veiligheidsnet van de test-VM staat in het log, en zonder tests na de build is het een waarschuwing' -Action {
        $fake = New-FakeResolver
        $captured = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke-test.json' -Directory 'pf-net1' -Resolver $fake.Resolver -Mode test) }
        Assert-Equal '' $captured.Error "de preflight slaagt (fout: '$($captured.Error)')"
        Assert-True ($captured.Output -match 'Veiligheidsnet \(alleen test-VM\): aan \(postBuild\.safetyNetMinutes = 12\)') "het log noemt het net ($($captured.Output))"
        Assert-True ($captured.Output -match 'na 12 minuten de toestand van firewall en agent in C:\\RISE\\state\\safetynet\.txt schrijft en dan vaststelt of de VM-agent gezond is') 'en wat het doet'
        Assert-True ($captured.Output -match 'is hij gezond, dan doet het net niets aan de firewall en telt de test gewoon mee; is hij ongezond, dan zet het de standaard voor uitgaand verkeer op Allow en is de VM NIET representatief en telt de test niet als geslaagd') 'met de gevolgen van beide uitkomsten'
        Assert-True ($captured.Output -match 'tot 22 minuten na het plaatsen van het net') 'en hoe lang de pipeline een onbereikbare VM verdraagt'

        $plainPath = Set-PreflightConfig -Name 'rise-net-plain' -Change { param($c) $c.postBuild.PSObject.Properties.Remove('safetyNetMinutes') }
        $plain = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $plainPath -Directory 'pf-net2' -Resolver $fake.Resolver) }
        Assert-Equal '' $plain.Error "de preflight slaagt (fout: '$($plain.Error)')"
        Assert-True ($plain.Output -notmatch 'Veiligheidsnet') 'een configuratie zonder postBuild.safetyNetMinutes zwijgt over het net'
        $smoke = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config 'image/config/rise-smoke.json' -Directory 'pf-net2b' -Resolver $fake.Resolver) }
        Assert-True ($smoke.Output -match 'Veiligheidsnet \(alleen test-VM\): aan \(postBuild\.safetyNetMinutes = 12\)') 'rise-smoke.json (de volgende volle build) zet het net aan en het log noemt dat'

        $offPath = Set-PreflightConfig -Name 'rise-net-off' -Change { param($c) $c.postBuild.enabled = $false; $c.postBuild.safetyNetMinutes = 12 }
        $off = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $offPath -Directory 'pf-net3' -Resolver $fake.Resolver) }
        Assert-Equal '' $off.Error "zonder tests is dat geen fout (fout: '$($off.Error)')"
        Assert-True ($off.Output -match 'Waarschuwing: postBuild\.safetyNetMinutes is 12, maar de tests na de build staan uit \(postBuild\.enabled\): er komt geen test-VM en dus ook geen veiligheidsnet') 'maar wel een waarschuwing'

        $tooShort = Set-PreflightConfig -Name 'rise-net-short' -Change { param($c) $c.postBuild.safetyNetMinutes = 3 }
        $short = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-PreflightContext -Config $tooShort -Directory 'pf-net4' -Resolver $fake.Resolver) }
        Assert-True ($short.Error -match 'Toegestaan is 0 \(uit\) of 5 tot en met 30 minuten') "3 minuten wordt in de preflight geweigerd (fout: '$($short.Error)')"
    }

    Invoke-ImageTest -Name 'Context: zonder eigen resolver gebruikt de preflight Resolve-ImageHostName, en de context draagt de resolver' -Action {
        $default = New-ImageBuildContext -Config 'image/config/rise-test.json' -Repository 'tinodo/rise' -CommitSha $sha -Ref 'refs/heads/main' -RunId '1' -WorkDirectory $work
        Assert-True ($default.ResolveHost -is [scriptblock]) 'de context heeft een resolver'
        Assert-True ($default.ResolveHost.ToString() -match 'Resolve-ImageHostName') 'standaard is dat Resolve-ImageHostName'
        $custom = { param($Name) [pscustomobject]@{ Outcome = 'resolved'; Detail = '' } }
        Assert-True ([object]::ReferenceEquals($custom, (New-PreflightContext -Config 'image/config/rise-test.json' -Directory 'ctx' -Resolver $custom).ResolveHost)) 'een eigen resolver komt in de context'
        $source = Get-Content -LiteralPath (Join-Path $buildRoot 'ImageBuild.Lib.ps1') -Raw
        Assert-True ($source -match '\[System\.Net\.Dns\]::GetHostAddressesAsync\(\$HostName\)') 'de enige echte naamomzetting staat in Resolve-ImageHostName'
        $runnerScripts = @(Get-ChildItem -LiteralPath $buildRoot -Filter '*.ps1' -File) + @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'tools') -Filter '*.ps1' -File)
        foreach ($file in $runnerScripts) {
            if ($file.Name -eq 'ImageBuild.Lib.ps1') { continue }
            Assert-True ((Get-Content -LiteralPath $file.FullName -Raw) -notmatch 'GetHostAddresses|Resolve-DnsName') "$($file.Name) doet geen eigen naamomzetting"
        }
    }
}
finally {
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
