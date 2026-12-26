Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# Het opstartbewijs van een test-VM die niet antwoordt (BootEvidence.Lib.ps1): de instance view, de seriele log van de beheerde boot diagnostics en of er een screenshot is, alleen lezen en zonder VM-agent. Alles draait
# met een nep-az en een nepaanvraag voor de HEAD; er gaat niets naar Azure. De gegevens zijn gemaakt: de GUID's zijn synthetisch en wat een e-mailadres, een IP-adres of een handtekening lijkt, wordt hier opgebouwd.

$subscription = '00000000-0000-0000-0000-000000000851'
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
$mail = 'jan.jansen' + '@' + 'example.com'
$usersRoot = 'C:\' + 'Users\'
$guid = '00000000-0000-0000-0000-000000000852'
$address = '10.' + '0.0.4'
$signature = 'NOTAREAL' + 'SIGNATURE01'
$blobHost = 'https://' + 'risebootdiag000' + '.blob.core' + '.windows.net/'
$screenshotUri = $blobHost + 'bootdiagnostics-vm/vm.screenshot.bmp?sv=2023-11-03&se=2026-12-26T10%3A00%3A00Z&sr=b&sp=r&s' + 'ig=' + $signature
$serialUri = $blobHost + 'bootdiagnostics-vm/vm.serialconsole.log?sv=2023-11-03&se=2026-12-26T10%3A00%3A00Z&sr=b&sp=r&s' + 'ig=' + $signature
$esc = [string] [char] 27

# De status van de VM-agent uit de instance view voor het wachten na een herstart (Wait-VariantAgentBack): hier een vaste status.
function Get-AzVmAgentStatusText {
    param([string] $ResourceGroup, [string] $VmName)
    return $script:AgentStatus
}

function Get-CommandWords {
    param([object[]] $Arguments)
    $words = @()
    foreach ($argument in $Arguments) {
        if ([string] $argument -like '-*') { break }
        $words += [string] $argument
    }
    return ($words -join ' ')
}

function Get-Flag {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return [string] $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Out = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{ ExitCode = $ExitCode; StdOut = $(if ($Out) { @($Out) } else { @() }); StdErr = $(if ($Error) { @($Error) } else { @() }) }
}

function New-ViewJson {
    param([string] $Agent = 'Not Ready', [string] $Message = 'VM Agent is unresponsive.', [int] $Extensions = 3, [switch] $BootDiagnosticsError, [string] $Power = 'VM running')
    $view = [ordered]@{
        computerName = 'vmtest1'
        vmAgent = [ordered]@{ vmAgentVersion = '2.7.41491.1175'; statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = $Agent; message = $Message; time = '2026-12-26T09:50:00+00:00' }) }
        extensions = @(1..$Extensions | ForEach-Object { [ordered]@{ name = "Extensie$_"; type = 'Test.Type'; statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded' }) } })
        statuses = @([ordered]@{ code = 'ProvisioningState/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded' }, [ordered]@{ code = 'PowerState/running'; level = 'Info'; displayStatus = $Power })
    }
    if ($BootDiagnosticsError) {
        $view.bootDiagnostics = [ordered]@{ status = [ordered]@{ code = 'ProvisioningState/failed'; level = 'Error'; displayStatus = 'Provisioning failed'; message = 'Boot diagnostics could not be enabled for the VM.' } }
    }
    return ($view | ConvertTo-Json -Depth 8 -Compress)
}

# De seriele log van een Windows-VM: SAC, de machine-info met de naam en een GUID, een adres en een regel met een gebruiker en een e-mailadres.
function New-SerialLogText {
    param([int] $Boots = 2)
    $lines = [System.Collections.Generic.List[string]]::new()
    for ($boot = 1; $boot -le $Boots; $boot++) {
        $lines.Add('Computer is booting, SAC started and initialized.')
        $lines.Add('Use the "ch -?" command for information about using channels.')
        $lines.Add('Use the "?" command for general help.')
        $lines.Add('<?xml version="1.0"?><machine-info><name>VMTEST1</name><guid>' + $guid + '</guid><processor-architecture>AMD64</processor-architecture></machine-info>')
        $lines.Add('SAC>')
    }
    $lines.Add("adres $address en mac 00:0D:3A:11:22:33; map $($usersRoot)jan\bestand van $mail; see $blobHost" + 'x ' + $esc + '[2J')
    return ($lines -join "`r`n")
}

# Het antwoord van az vm boot-diagnostics get-boot-log-uris (JSON met twee leesadressen).
function New-UrisJson {
    return ([ordered]@{ consoleScreenshotBlobUri = $screenshotUri; serialConsoleLogBlobUri = $serialUri } | ConvertTo-Json -Compress)
}

# De nep-az: elk antwoord komt uit $script:Fake (View, Log, Uris: een antwoord van New-Answer of een tekst), met een lijst van de aanroepen. Elk antwoord dat niet is gezet, is een lege uitvoer.
function Set-FakeAz {
    param([hashtable] $Answer = @{})
    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:Fake = $Answer
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $command = Get-CommandWords -Arguments @($Arguments)
        $script:Calls.Add([pscustomobject]@{ Command = $command; Arguments = @($Arguments) })
        $key = switch ($command) { 'vm get-instance-view' { 'View' } 'vm boot-diagnostics get-boot-log' { 'Log' } 'vm boot-diagnostics get-boot-log-uris' { 'Uris' } default { '' } }
        if (-not $key -or -not $script:Fake.ContainsKey($key)) { return (New-Answer) }
        $value = $script:Fake[$key]
        if ($value -is [string]) { return (New-Answer -Out $value) }
        return $value
    }
}

# Een nepaanvraag voor de HEAD: per adres (screenshot of seriele log) het antwoord; zonder instelling is de blob er (200, 4096 bytes, 3 minuten oud).
function Set-FakeHead {
    param([hashtable] $Answer = @{})
    $script:HeadCalls = [System.Collections.Generic.List[string]]::new()
    $script:HeadAnswer = $Answer
    Set-BootEvidenceHead -Handler {
        param($Uri)
        $script:HeadCalls.Add([string] $Uri)
        $key = $(if ($Uri -like '*screenshot*') { 'Screenshot' } else { 'Serial' })
        if ($script:HeadAnswer.ContainsKey($key)) {
            $value = $script:HeadAnswer[$key]
            if ($value -is [scriptblock]) { return (& $value) }
            return $value
        }
        return [pscustomobject]@{ Ok = $true; Status = 200; Length = [int64] 4096; Modified = $script:Now.AddMinutes(-3); Error = '' }
    }
}

$script:Now = [datetime]::Parse('2026-12-26T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$clock = { $script:Now }

try {
    Invoke-ImageTest -Name 'De seriele log: een JSON-tekenreeks, tekst met ontsnapte regeleinden, b''...'' en een lege uitvoer worden dezelfde tekst; de XML van een blob die er niet is, is een fout en geen log' -Action {
        $text = New-SerialLogText
        $json = $text | ConvertTo-Json -Compress
        Assert-Equal $text (ConvertFrom-BootLogOutput -Raw $json) 'een JSON-tekenreeks met \r\n wordt de log zelf'
        $escaped = '"regel een\r\nregel twee\nregel drie"'
        $viaJson = ConvertFrom-BootLogOutput -Raw $escaped
        Assert-True ($viaJson.Contains("regel een`r`nregel twee`nregel drie")) 'ook een korte tekenreeks'
        $bare = 'regel een\r\nregel twee\nregel drie'
        Assert-Equal 3 @(([regex]::Split((ConvertFrom-BootLogOutput -Raw $bare), "\r?\n"))).Count 'zonder aanhalingstekens ruimt de functie de ontsnapte regeleinden op'
        Assert-True ((ConvertFrom-BootLogOutput -Raw "b'regel een\nregel twee'").Contains("regel een`nregel twee")) 'b''...'' van Python'
        Assert-Equal '' (ConvertFrom-BootLogOutput -Raw '') 'een lege uitvoer'
        Assert-Equal '' (ConvertFrom-BootLogOutput -Raw $null) 'geen uitvoer'

        $missing = '<?xml version="1.0" encoding="utf-8"?><Error><Code>BlobNotFound</Code><Message>The specified blob does not exist.' + "`n" + 'RequestId:abc' + "`n" + 'Time:2026-12-26T10:00:00Z</Message></Error>'
        $facts = Get-BootLogFacts -Text $missing
        Assert-True ($facts.State -eq 'error' -and $facts.Code -eq 'BlobNotFound' -and @($facts.Tail).Count -eq 0) 'az controleert de statuscode niet: de XML van de fout is geen log'
        $empty = Get-BootLogFacts -Text ''
        Assert-True ($empty.State -eq 'empty' -and $empty.Bytes -eq 0 -and $empty.LineCount -eq 0) 'een lege log'
        $blank = Get-BootLogFacts -Text "`r`n   `r`n"
        Assert-Equal 'empty' $blank.State 'alleen witruimte is leeg'
    }

    Invoke-ImageTest -Name 'De seriele log: de staart, de tellingen en het masker (naam van de machine, GUID, adressen, MAC, profielmap, e-mailadres, URL en besturingstekens), en opeenvolgende gelijke regels als een met een teller' -Action {
        $facts = Get-BootLogFacts -Text (New-SerialLogText -Boots 2)
        Assert-Equal 'present' $facts.State 'een log'
        Assert-Equal 2 $facts.SacStarts 'twee keer SAC'
        Assert-Equal 11 $facts.LineCount 'tien regels van SAC en een regel met gegevens'
        $tail = @($facts.Tail) -join "`n"
        Assert-True ($tail -notmatch 'VMTEST1|jan\.jansen|\\jan\\|00:0D:3A|10\.0\.0\.4|risebootdiag|NOTAREAL|\x1b') "niets van de machine, de gebruiker of de adressen staat in de staart: $tail"
        Assert-True ($tail -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen GUID'
        Assert-True ($tail.Contains('<name><naam></name>') -and $tail.Contains('<id>') -and $tail.Contains('<ip>') -and $tail.Contains('<mac>') -and $tail.Contains('<upn>') -and $tail.Contains('<url>') -and $tail.Contains('\Users\<user>')) "de maskers staan er: $tail"
        $short = Get-BootLogFacts -Text (New-SerialLogText -Boots 10) -TailLines 5
        Assert-Equal 5 @($short.Tail).Count 'de staart heeft hoogstens het gevraagde aantal regels'
        Assert-Equal 'present' $short.State 'ook met een kleine staart'

        $repeated = Get-BootLogFacts -Text ((@('A', 'A', 'A', 'B', 'B', 'C')) -join "`n")
        Assert-Equal 'A (x3)|B (x2)|C' (@($repeated.Tail) -join '|') 'gelijke regels achter elkaar als een regel met een teller'
        $long = ConvertTo-BootLogLine -Line ('x' * 400)
        Assert-True ($long.Length -le $script:BootEvidenceLineLength -and $long.EndsWith('...')) 'een regel is ingekort'
        Assert-Equal '' (ConvertTo-BootLogLine -Line $null) 'geen regel'
        Assert-Equal 'SAC> ok' (ConvertTo-BootLogLine -Line ("SAC>$esc[31m ok$esc[0m")) 'besturingstekens van de terminal zijn weg'
        Assert-True ((ConvertTo-BootLogLine -Line ('sas ' + 's' + 'ig=' + $signature + '&sp=r')) -notmatch 'NOTAREAL') 'een handtekening van een leesadres is gemaskeerd'
    }

    Invoke-ImageTest -Name 'De instance view: de status van de VM en de agent, de extensies (hoogstens 8, met het aantal), een fout van boot diagnostics en een antwoord dat geen instance view is' -Action {
        $facts = Get-BootInstanceFacts -Raw (New-ViewJson -Extensions 10)
        Assert-True ($facts.Read -and $facts.Provisioning -eq 'Provisioning succeeded' -and $facts.Power -eq 'VM running') 'de inrichting en het power'
        Assert-True ($facts.Agent -eq 'Not Ready' -and $facts.AgentVersion -eq '2.7.41491.1175' -and $facts.AgentMessage -eq 'VM Agent is unresponsive.') 'de agent'
        Assert-Equal '2026-12-26T09:50:00Z' $facts.AgentTime 'PowerShell 7 maakt van de tijd een DateTime: hij komt terug in de vorm van de scripts'
        Assert-Equal 10 $facts.ExtensionCount 'het aantal extensies'
        Assert-Equal 8 @($facts.Extensions).Count 'hoogstens 8 getoond'
        Assert-Equal 'Extensie1 = Provisioning succeeded' $facts.Extensions[0] 'naam en status'
        Assert-Equal '' $facts.BootDiagnostics 'geen fout van boot diagnostics'
        $failing = Get-BootInstanceFacts -Raw (New-ViewJson -BootDiagnosticsError)
        Assert-True ($failing.BootDiagnostics.StartsWith('Provisioning failed Boot diagnostics could not be enabled')) 'Azure meldt de fout alleen als er een is'
        $stopped = Get-BootInstanceFacts -Raw (New-ViewJson -Power 'VM deallocated' -Agent '')
        Assert-True ($stopped.Power -eq 'VM deallocated' -and $stopped.Agent -eq '') 'een VM die niet draait'
        foreach ($notView in 'Ready', 'Not Ready', '', '[1,2]', '{"vmAgent": ', $null) {
            Assert-True (-not (Get-BootInstanceFacts -Raw $notView).Read) "geen instance view: '$notView'"
        }
        $hostile = Get-BootInstanceFacts -Raw (New-ViewJson -Message "melding van $mail met $guid en $address in $($usersRoot)jan")
        Assert-True ($hostile.AgentMessage -notmatch 'jan\.jansen|\\jan|10\.0\.0\.4' -and $hostile.AgentMessage -notmatch '[0-9a-f]{8}-[0-9a-f]{4}') 'het bericht van de agent is gemaskeerd'
    }

    Invoke-ImageTest -Name 'Een blob van boot diagnostics: aanwezig (met grootte en leeftijd), leeg, niet aanwezig, een andere status, een aanvraag die faalt, geen adres en een adres buiten opslag van Azure (dat wordt niet aangeroepen)' -Action {
        Set-FakeHead
        $present = Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now
        Assert-True ($present.State -eq 'present' -and $present.Bytes -eq 4096 -and $present.AgeMinutes -eq 3 -and $present.Status -eq 200) 'aanwezig, 4096 bytes, 3 minuten oud'
        Assert-Equal 1 $script:HeadCalls.Count 'een aanvraag'
        Assert-Equal 'aanwezig (4.0 KB, laatst gewijzigd 3 minuten geleden)' (Get-BootBlobStateText -Facts $present) 'de tekst'

        Set-FakeHead -Answer @{ Screenshot = [pscustomobject]@{ Ok = $true; Status = 200; Length = [int64] 0; Modified = $null; Error = '' } }
        Assert-Equal 'empty' (Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now).State 'leeg'
        Set-FakeHead -Answer @{ Screenshot = [pscustomobject]@{ Ok = $true; Status = 404; Length = [int64] -1; Modified = $null; Error = '' } }
        $missing = Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now
        Assert-True ($missing.State -eq 'missing' -and (Get-BootBlobStateText -Facts $missing) -eq 'niet aanwezig (404)') 'niet aanwezig'
        Set-FakeHead -Answer @{ Screenshot = [pscustomobject]@{ Ok = $true; Status = 403; Length = [int64] -1; Modified = $null; Error = '' } }
        $denied = Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now
        Assert-True ($denied.State -eq 'unknown' -and (Get-BootBlobStateText -Facts $denied).Contains('status 403')) 'een andere status is niet te zeggen'
        Set-FakeHead -Answer @{ Screenshot = [pscustomobject]@{ Ok = $false; Status = 0; Length = [int64] -1; Modified = $null; Error = 'HttpRequestException' } }
        $failed = Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now
        Assert-True ($failed.State -eq 'unknown' -and $failed.Error -eq 'HttpRequestException') 'een aanvraag die faalt: alleen de soort fout'
        Set-FakeHead -Answer @{ Screenshot = { throw "kapot bij $screenshotUri" } }
        $thrown = Get-BootBlobFacts -Uri $screenshotUri -Now $script:Now
        Assert-True ($thrown.State -eq 'unknown' -and $thrown.Error -eq 'RuntimeException' -and (($thrown | Out-String) -notmatch 'NOTAREAL')) 'een uitzondering van de aanvraag: alleen de soort, nooit het adres'

        Set-FakeHead
        Assert-Equal 'no-uri' (Get-BootBlobFacts -Uri '' -Now $script:Now).State 'geen adres'
        $before = $script:HeadCalls.Count
        Assert-Equal 'refused' (Get-BootBlobFacts -Uri ('https://' + 'example.org/vm.screenshot.bmp?x=1') -Now $script:Now).State 'een adres buiten opslag van Azure'
        Assert-Equal 'refused' (Get-BootBlobFacts -Uri ('http://' + 'risebootdiag000.blob.core' + '.windows.net/x') -Now $script:Now).State 'zonder https'
        Assert-Equal $before $script:HeadCalls.Count 'zo''n adres wordt niet aangeroepen'

        # De echte aanvraag: een poort waar niets luistert geeft alleen de soort van de uitzondering, nooit het adres.
        Set-BootEvidenceHead -Handler $null
        $real = Invoke-BootBlobHead -Uri ('http://127.0.0.1:1/x?s' + 'ig=' + $signature) -TimeoutSeconds 5
        Assert-True (-not $real.Ok -and $real.Status -eq 0 -and $real.Error -match '^[A-Za-z]+$' -and (($real | Out-String) -notmatch 'NOTAREAL')) 'de echte aanvraag geeft bij een fout geen adres terug'
    }

    Invoke-ImageTest -Name 'Een lezing: de instance view, de seriele log en de leesadressen met de juiste vlaggen en niets anders; de handtekening gaat in het masker en komt nergens in de lezing of de regels' -Action {
        Set-FakeAz -Answer @{ View = (New-ViewJson); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = (New-UrisJson) }
        Set-FakeHead
        Clear-AzSafeSecret
        $evidence = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Clock $clock
        Assert-Equal 'vm get-instance-view|vm boot-diagnostics get-boot-log|vm boot-diagnostics get-boot-log-uris' (@($script:Calls | ForEach-Object { $_.Command }) -join '|') 'drie opdrachten, in deze volgorde, en geen enable of disable'
        $viewCall = @($script:Calls[0].Arguments)
        Assert-True ((Get-Flag $viewCall '--query') -eq 'instanceView' -and (Get-Flag $viewCall '--resource-group') -eq 'rg-run' -and (Get-Flag $viewCall '--name') -eq 'vm-risetest-1' -and (Get-Flag $viewCall '--subscription') -eq $subscription) 'de instance view van deze VM'
        Assert-Equal '10' (Get-Flag @($script:Calls[2].Arguments) '--expire') 'de leesadressen zijn 10 minuten geldig'
        Assert-True ($evidence.Instance.Read -and $evidence.Instance.Agent -eq 'Not Ready') 'de instance view is gelezen'
        Assert-True ($evidence.Log.State -eq 'present' -and $evidence.Log.SacStarts -eq 2) 'de log is gelezen'
        Assert-True ($evidence.Screenshot.State -eq 'present' -and $evidence.Serial.State -eq 'present' -and $script:HeadCalls.Count -eq 2) 'beide blobs zijn gecontroleerd met een HEAD'
        Assert-Equal '' $evidence.InstanceNote 'geen notitie'
        $summary = Get-BootEvidenceSummary -Evidence $evidence
        Assert-Equal 'VM: VM running; VM-agent: Not Ready; seriele log: 11 regels, SAC-start 2x; screenshot: aanwezig (4.0 KB, laatst gewijzigd 3 minuten geleden)' $summary 'de regel voor het log'
        $everything = ($evidence | ConvertTo-Json -Depth 8) + $summary
        Assert-True ($everything -notmatch 'NOTAREAL|risebootdiag|sv=2023') 'geen adres en geen handtekening in wat de pipeline bewaart of toont'
        Assert-True ((ConvertTo-SafeText -Text ('fout bij ' + 's' + 'ig=' + $signature)) -notmatch 'NOTAREAL') 'de handtekening staat in het masker: ze komt ook niet via een foutmelding in het log'

        # Een agent die Ready is: zonder Force leest ze niets verder.
        Set-FakeAz -Answer @{ View = (New-ViewJson -Agent 'Ready'); Log = 'x'; Uris = (New-UrisJson) }
        $skipped = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -SkipWhenAgentReady -Clock $clock
        Assert-True ($skipped.Skipped -and $script:Calls.Count -eq 1) 'een agent die Ready meldt: alleen de instance view, geen log en geen adressen'
        $forced = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Clock $clock
        Assert-True (-not $forced.Skipped -and $script:Calls.Count -eq 4) 'zonder SkipWhenAgentReady leest ze alles'
    }

    Invoke-ImageTest -Name 'Een lezing die niet alles kan: elke bron die faalt staat als NIET gelezen met de reden, de andere bronnen worden toch gelezen en er wordt nooit een uitzondering gegooid' -Action {
        Set-FakeHead
        Set-FakeAz -Answer @{ View = (New-Answer -ExitCode 1 -Error 'ERROR: (ResourceNotFound) niet gevonden'); Log = (New-Answer -ExitCode 1 -Error 'ERROR: Please enable boot diagnostics.'); Uris = (New-Answer -ExitCode 1 -Error 'ERROR: (AuthorizationFailed) geen recht voor Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action') }
        $none = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Clock $clock
        Assert-Equal 3 $script:Calls.Count 'alle drie de bronnen zijn geprobeerd'
        Assert-True ($null -eq $none.Instance -and $none.InstanceNote.Contains('de instance view is niet gelezen (afsluitcode 1') -and $none.InstanceNote.Contains('ResourceNotFound')) 'de instance view: de reden met de foutcode'
        Assert-True ($null -eq $none.Log -and $none.LogNote.Contains('de seriele log is niet gelezen (afsluitcode 1')) 'de log: de reden'
        Assert-True ($null -eq $none.Screenshot -and $none.UriNote.Contains('de leesadressen zijn niet opgehaald') -and $none.UriNote.Contains('AuthorizationFailed')) 'de adressen: de reden met de foutcode'
        Assert-True (($none | ConvertTo-Json -Depth 6) -notmatch 'Please enable|geen recht voor') 'de tekst van Azure zelf staat er niet in'

        Set-FakeAz -Answer @{ View = 'Ready'; Log = '"<?xml version=\"1.0\"?><Error><Code>BlobNotFound</Code><Message>x</Message></Error>"'; Uris = '{"consoleScreenshotBlobUri":null,"serialConsoleLogBlobUri":null}' }
        $odd = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Clock $clock
        Assert-True (-not $odd.Instance.Read -and $odd.InstanceNote -eq 'het antwoord van Azure was geen instance view') 'een antwoord dat geen instance view is'
        Assert-True ($odd.Log.State -eq 'error' -and $odd.Log.Code -eq 'BlobNotFound') 'een blob die er niet is'
        Assert-True ($odd.Screenshot.State -eq 'no-uri' -and $odd.Serial.State -eq 'no-uri') 'geen leesadressen'

        Set-FakeAz -Answer @{ View = (New-ViewJson); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = '{niet json' }
        $badUris = Get-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Clock $clock
        Assert-True ($badUris.UriNote -eq 'het antwoord van Azure had geen leesadressen' -and $badUris.Screenshot.State -eq 'no-uri') 'leesadressen die geen JSON zijn'
    }

    Invoke-ImageTest -Name 'Wanneer de pipeline leest: nooit voor de stappen waarin de VM er nog niet is, altijd als de bewaker opgaf of de mislukking over de agent gaat, anders alleen bij een agent die niet Ready is; hoogstens 4 lezingen per VM' -Action {
        foreach ($stage in 'voorbereiding', 'replicatie', 'vm-maken') {
            Assert-True ($null -eq (Get-BootEvidenceForce -Stage $stage -Failure 'De VM-agent was niet Ready' -GuardGaveUp $true)) "geen lezing in stap $stage"
        }
        Assert-True ((Get-BootEvidenceForce -Stage 'eerste-start' -Failure 'De VM-agent antwoordt niet' -GuardGaveUp $false) -eq $true) 'een mislukking over de agent'
        Assert-True ((Get-BootEvidenceForce -Stage 'eerste-start' -Failure 'De eerste start was niet klaar' -GuardGaveUp $true) -eq $true) 'de bewaker gaf op'
        Assert-True ((Get-BootEvidenceForce -Stage 'aanvalstest' -Failure 'De aanvalstest mislukte' -GuardGaveUp $false) -eq $false) 'een andere mislukking: alleen bij een agent die niet Ready is'
        Assert-True ((Get-BootEvidenceForce -Stage 'vm-agent' -Failure '' -GuardGaveUp $false) -eq $false) 'zonder tekst'

        Reset-BootEvidence
        Set-FakeHead
        Set-FakeAz -Answer @{ View = (New-ViewJson -Agent 'Ready'); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = (New-UrisJson) }
        Assert-True ($null -eq (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'test' -Clock $clock) -and @(Get-BootEvidenceReading).Count -eq 0) 'een agent die Ready meldt: niets bewaard'
        $forced = Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'geforceerd' -Force -Clock $clock
        Assert-True ($null -ne $forced -and $forced.Number -eq 1 -and $forced.Reason -eq 'geforceerd') 'met Force wel'
        Set-FakeAz -Answer @{ View = (New-ViewJson -Agent 'Not Ready'); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = (New-UrisJson) }
        Assert-True ($null -ne (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'agent niet Ready' -Clock $clock)) 'een agent die niet Ready meldt: gelezen zonder Force'
        [void] (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'derde' -Force -Clock $clock)
        [void] (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'vierde' -Force -Clock $clock)
        $calls = $script:Calls.Count
        Assert-True ($null -eq (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'vijfde' -Force -Clock $clock) -and $script:Calls.Count -eq $calls) 'hoogstens 4 lezingen: de vijfde raakt Azure niet'
        Assert-Equal '1,2,3,4' ((@(Get-BootEvidenceReading) | ForEach-Object { $_.Number }) -join ',') 'de nummers'
        Reset-BootEvidence
        Assert-Equal 0 @(Get-BootEvidenceReading).Count 'Reset-BootEvidence wist de lezingen'
    }

    Invoke-ImageTest -Name 'De sectie: de kop van de VM, per lezing een tabel zonder | en zonder ID, de staart van de log in een blok en wat dit wel en niet zegt; een bron die niet is gelezen staat als NIET gelezen; zonder lezing geen sectie' -Action {
        Reset-BootEvidence
        Set-FakeHead
        Set-FakeAz -Answer @{ View = (New-ViewJson -Message ('bericht met een | en ' + $mail) -Extensions 10); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = (New-UrisJson) }
        [void] (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'de VM-agent antwoordt 10 minuten na de herstart nog niet' -Force -Clock $clock)
        $result = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Region = 'westeurope'; BootEvidence = @(Get-BootEvidenceReading) }
        $lines = @(Get-BootEvidenceSectionLine -Result $result)
        $text = $lines -join "`n"
        Assert-True ($lines[0] -eq '#### Test-VM 1 (gallery rise_exam_primary, regio westeurope)') 'de kop'
        Assert-True ($text.Contains('**Lezing 1** (2026-12-26T10:00:00Z; reden: de VM-agent antwoordt 10 minuten na de herstart nog niet)') -and $text.Contains('1 lezing.')) 'de lezing met de tijd en de reden'
        Assert-True ($text.Contains('| VM | inrichting: Provisioning succeeded; power: VM running |') -and $text.Contains('| VM-agent | Not Ready; gemeld om 2026-12-26T09:50:00Z; versie 2.7.41491.1175; bericht: ')) 'de rijen voor de VM en de agent'
        Assert-True ($text.Contains('| Extensies | 10: Extensie1 = Provisioning succeeded;') -and $text.Contains('; ... |')) 'de extensies met het aantal en de afkorting'
        Assert-True ($text.Contains('| Boot diagnostics zelf | geen fout gemeld') -and $text.Contains('| Seriele log | aanwezig: ') -and $text.Contains("SAC started and initialized' 2 keer")) 'boot diagnostics en de log'
        Assert-True ($text.Contains('| Screenshot | aanwezig (4.0 KB, laatst gewijzigd 3 minuten geleden); de inhoud is niet gelezen |') -and $text.Contains('| Seriele log, laatst gewijzigd | 3 minuten voor deze lezing')) 'het screenshot en de leeftijd van de log'
        Assert-True ($text.Contains('Staart van de seriele log (gemaskeerd, de laatste 11 van 11 regels') -and $text.Contains('```text') -and $text.Contains('SAC>')) 'de staart in een blok'
        Assert-True ($text.Contains('- Wat dit zegt:') -and $text.Contains('NIET zeker uit') -and $text.Contains('- NIET gemeten:')) 'wat het wel en niet zegt'
        Assert-True ($text -notmatch 'jan\.jansen|VMTEST1|NOTAREAL|risebootdiag|10\.0\.0\.4|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen e-mailadres, naam, adres, handtekening of ID in de sectie'
        $cells = @($lines | Where-Object { $_ -match '^\| ' })
        Assert-True ($cells.Count -ge 6 -and @($cells | Where-Object { ([regex]::Matches($_, '\|')).Count -ne 3 }).Count -eq 0) 'elke rij van de tabel heeft twee cellen: een | in een bericht breekt de tabel niet'

        # Een lezing waarvan niets te lezen was.
        Reset-BootEvidence
        Set-FakeAz -Answer @{ View = (New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) x'); Log = (New-Answer -ExitCode 1 -Error 'ERROR: x'); Uris = (New-Answer -ExitCode 1 -Error 'ERROR: x') }
        [void] (Read-VmBootEvidence -ResourceGroup 'rg-run' -VmName 'vm-risetest-1' -Reason 'niets te lezen' -Force -Clock $clock)
        $emptyText = (@(Get-BootEvidenceSectionLine -Result ([pscustomobject]@{ Index = 2; Gallery = 'rise_exam_standby'; Region = 'northeurope'; BootEvidence = @(Get-BootEvidenceReading) })) -join "`n")
        Assert-True ($emptyText.Contains('| Instance view | NIET gelezen: de instance view is niet gelezen (afsluitcode 1') -and $emptyText.Contains('| Seriele log | NIET gelezen: ') -and $emptyText.Contains('| Screenshot | NIET gelezen: de leesadressen zijn niet opgehaald')) 'elke bron die niet te lezen was staat als NIET gelezen met de reden'
        Assert-True (-not $emptyText.Contains('Staart van de seriele log')) 'zonder log geen staart'

        Assert-Equal 0 @(Get-BootEvidenceSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; BootEvidence = @() })).Count 'zonder lezing geen sectie'
        Assert-Equal 0 @(Get-BootEvidenceSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r' })).Count 'een resultaat zonder het veld'
        Reset-BootEvidence
    }

    Invoke-ImageTest -Name 'Wachten op de agent na een herstart: na 10 minuten zonder agent leest de pipeline een keer wat Azure zegt; een agent die eerder terugkomt of een venster dat eerder voorbij is, leest niets' -Action {
        Reset-BootEvidence
        Set-FakeHead
        Set-FakeAz -Answer @{ View = (New-ViewJson); Log = ((New-SerialLogText) | ConvertTo-Json -Compress); Uris = (New-UrisJson) }
        $script:AgentStatus = 'Not Ready'
        $script:Now = [datetime]::Parse('2026-12-26T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        $session = [pscustomobject]@{
            ResourceGroup = 'rg-run'; VmName = 'vm-risetest-1'
            Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
            Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
        }
        $state = [pscustomobject]@{ GraceUntilUtc = $script:Now.AddMinutes(25); BootBeforeUtc = $null }
        $wait = Wait-VariantAgentBack -Session $session -State $state
        Assert-True (-not $wait.Back -and $wait.Reason -eq 'grace') 'de agent komt niet terug: het venster is voorbij'
        $readings = @(Get-BootEvidenceReading)
        Assert-Equal 1 $readings.Count 'een lezing, niet bij elke meting'
        Assert-True ($readings[0].Reason.StartsWith('de VM-agent antwoordt 10 minuten nadat de pipeline begon te wachten nog niet (status: Not Ready)') -and $readings[0].Evidence.Instance.Read) 'de reden en de instance view'
        Assert-Equal 1 @($script:Calls | Where-Object { $_.Command -eq 'vm boot-diagnostics get-boot-log' }).Count 'de log is een keer gelezen'

        Reset-BootEvidence
        $script:Now = [datetime]::Parse('2026-12-26T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        $short = Wait-VariantAgentBack -Session $session -State ([pscustomobject]@{ GraceUntilUtc = $script:Now.AddMinutes(8); BootBeforeUtc = $null })
        Assert-True (-not $short.Back -and @(Get-BootEvidenceReading).Count -eq 0) 'een venster van 8 minuten: er is niets gelezen'
        Reset-BootEvidence
    }
}
finally {
    Set-BootEvidenceHead -Handler $null
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    Reset-BootEvidence
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
}

Write-TestSummary
