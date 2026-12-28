Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-PostBuildTests.ps1')

# De gehandhaafde variant van mode test (AppControlVariant.Lib.ps1), kant van de pipeline: de configuratie, het pakket met de bronnen, de scripttekst, de bewaker met de herstelknop, de start en het einde van de variant
# met een nep-VM (de echte scripts voor de VM staan in Test-BuildVariantScript.vm.ps1) en de cyclus van een test-VM met de echte teststap. Alles draait met een nep-az en een nepklok; er gaat niets naar Azure.
# De gegevens zijn gemaakt: de GUID's zijn synthetisch.

$runGroup = 'rg-riseproof-image-1234567890'
$vmName = 'vm-risetest-1'
$baseTime = [datetime]::Parse('2026-12-25T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
$policyFile = '{00000000-0000-0000-0000-000000000801}.cip'
$allowPolicyFile = '{00000000-0000-0000-0000-000000000802}.cip'
$enforcedSha = ('ab' * 32)
$allowEnforcedSha = ('ef' * 32)
$work = New-TestWorkspace
$subscription = '00000000-0000-0000-0000-000000000101'
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{ ExitCode = $ExitCode; StdOut = $(if ($Json) { @($Json) } else { @() }); StdErr = $(if ($Error) { @($Error) } else { @() }) }
}

function New-RunCommandAnswer {
    param([string] $StdOut = '', [string] $StdErr = '')
    $document = [ordered]@{
        value = @(
            [ordered]@{ code = 'ComponentStatus/StdOut/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdOut; time = $null },
            [ordered]@{ code = 'ComponentStatus/StdErr/succeeded'; level = 'Info'; displayStatus = 'Provisioning succeeded'; message = $StdErr; time = $null })
    }
    return New-Answer -Json ($document | ConvertTo-Json -Depth 5 -Compress)
}

function New-ProbeText {
    param([string[]] $Reasons)
    $document = [ordered]@{
        schema = 1; ready = (@($Reasons).Count -eq 0); imageVersion = '2026.12.4'; windowsBuild = '26200.1234'; profile = 'posttest'; reasons = @($Reasons)
        checks = [ordered]@{ firstBootCompleted = $true; rebootDone = $true; captureLeftoverProfile = $true; buildMarkerAbsent = $true; xamlFixPresent = $true }
        time = '2026-12-25T10:30:00Z'
    }
    return ($document | ConvertTo-Json -Depth 5 -Compress)
}

function Format-SimTime {
    param([datetime] $Time)
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
}

# --- De nep-VM voor de variant ---

# Scenario's: enforced (de beleidsregels worden gehandhaafd en de agent blijft antwoorden), fired (de gehandhaafde variant breekt de agent: de herstelknop gaat af, zet de auditkopie terug en herstart), dead (de agent komt
# nooit terug en de herstelknop gaat niet af), fired-late (de variant werkt voor de probe, de herstelknop gaat af tijdens de tests), build-fails, activate-fails, not-enforced (geladen maar niet gehandhaafd),
# unchanged (de herstart laadt de variant niet), state-unreadable (de staat voor de activering is niet te lezen) en allow-lost (de toegestane lijst werkt direct en breekt de agent voor het antwoord van de activering
# terug is; de herstart brengt de agent niet terug, de herstelknop wel).
function Reset-Sim {
    param([string] $Scenario = 'enforced', [hashtable] $Option = @{})
    $defaults = @{ FireAfterMinutes = 0; CanarySeconds = 30; Blocks = 'default'; LanguageMode = 'ConstrainedLanguage'; TaskRemoveFails = $false; WindowFails = $false; ActivateFailsFor = ''; HistoryOff = $false; HistoryFails = $false; CiExit = '0'; KnobMissing = $false; KnobFails = $false; ObserverOff = $false; HelperMissing = $false; HelperFails = $false }
    foreach ($key in $Option.Keys) { $defaults[$key] = $Option[$key] }
    $script:Now = $baseTime
    Clear-AzDeploymentValidation
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:Sim = [pscustomobject]@{
        Scenario = $Scenario
        Option = $defaults
        Parts = [System.Collections.Generic.List[string]]::new()
        HelperReads = 0
        Chunks = @{}
        Restarts = 0
        Loaded = 'audit'
        Staged = $false
        AllowLoaded = 'audit'
        AllowStaged = $false
        Activations = [System.Collections.Generic.List[string]]::new()
        BuildPolicies = ''
        BootUtc = $baseTime.AddMinutes(-20)
        TaskRegistered = $false
        TaskFireUtc = $null
        TaskRan = $false
        TaskLastRunUtc = $null
        DownUntil = $null
        Dead = $false
        MinutesAsked = 0
        ActivatedPath = ''
        ProbeCalls = 0
        Deleted = 0
    }
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and $words[0] -in 'deployment', 'image', 'sig') { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $answer = Invoke-SimCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

# De herstelknop gaat af als het tijdstip voorbij is (alleen in de scenario's waarin ze afgaat): de auditkopie van elk geactiveerd beleid komt terug, de VM herstart en de agent antwoordt na 2 minuten weer. De scenario's
# van de proef van de herstelknop (knop-proef, ButtonProof.Lib.ps1) activeren niets: proof (de auditkopie van de verbodsbasis wordt geladen), proof-allow (de verbodsbasis staat al gehandhaafd en de proef gebruikt de lijst),
# proof-ci-fails (CiTool geeft een fout, de VM herstart toch), proof-dead (de VM komt niet meer terug), proof-no-fire (de knop gaat nooit af en de VM draait door), proof-no-restart (CiTool zet de herstelversie maar de
# VM herstart niet en blijft antwoorden) en proof-ci-hangs (CiTool keert niet terug, het herstelbeleid is wel actief en de herstart van de eigen taak komt toch; met een afsluitcode in de opties legt Taakplanner die
# code vast op het moment van de herstart, zoals op 2026.12.8).
function Update-Sim {
    $sim = $script:Sim
    if ($sim.TaskRegistered -and -not $sim.TaskRan -and $sim.Scenario -in 'fired', 'fired-late', 'allow-lost', 'proof', 'proof-allow', 'proof-ci-fails', 'proof-dead', 'proof-no-restart', 'proof-ci-hangs' -and $script:Now -ge $sim.TaskFireUtc) {
        $sim.TaskRan = $true
        $sim.TaskLastRunUtc = $sim.TaskFireUtc
        if ($sim.Scenario -like 'proof*') {
            if ($sim.Scenario -notin 'proof-ci-fails', 'proof-dead') {
                if ($sim.BuildPolicies -eq 'allow') { $sim.AllowLoaded = 'recovery' } else { $sim.Loaded = 'recovery' }
            }
            $sim.Dead = ($sim.Scenario -eq 'proof-dead')
        }
        else {
            if ($sim.Staged -or $sim.Scenario -ne 'allow-lost') { $sim.Loaded = 'recovery' }
            if ($sim.AllowStaged) { $sim.AllowLoaded = 'recovery' }
            $sim.Dead = $false
        }
        # De VM herstart niet: de opstarttijd verandert niet en de agent blijft antwoorden.
        if ($sim.Scenario -eq 'proof-no-restart') { return }
        $sim.BootUtc = $sim.TaskFireUtc.AddSeconds(15)
        $sim.DownUntil = $sim.TaskFireUtc.AddSeconds(135)
    }
}

function Get-SimAgentUp {
    $sim = $script:Sim
    Update-Sim
    if ($sim.Dead) { return $false }
    if ($null -ne $sim.DownUntil -and $script:Now -lt $sim.DownUntil) { return $false }
    return $true
}

function New-SimDenyLine {
    $sim = $script:Sim
    # In proof-allow staat de verbodsbasis van het image al gehandhaafd (een image dat met denyBase enforced is gebouwd): de proef moet dan de lijst gebruiken; in proof-none staan beide al gehandhaafd.
    if ($sim.Scenario -in 'proof-allow', 'proof-none') { return [pscustomobject]@{ Version = '1.0.0.5'; Audit = $false; Active = 'True' } }
    $version = switch ($sim.Loaded) { 'enforced' { '1.0.0.1' } 'recovery' { '1.0.0.2' } default { '1.0.0.0' } }
    $audit = ($sim.Loaded -ne 'enforced')
    return [pscustomobject]@{ Version = $version; Audit = $audit; Active = $(if ($sim.Scenario -eq 'not-enforced' -and $sim.Loaded -eq 'enforced') { 'False' } else { 'True' }) }
}

function New-SimAllowLine {
    $sim = $script:Sim
    if ($sim.Scenario -eq 'proof-none') { return [pscustomobject]@{ Version = '2.0.0.5'; Audit = $false; Active = 'True' } }
    $version = switch ($sim.AllowLoaded) { 'enforced' { '2.0.0.1' } 'recovery' { '2.0.0.2' } default { '2.0.0.0' } }
    $audit = ($sim.AllowLoaded -ne 'enforced')
    return [pscustomobject]@{ Version = $version; Audit = $audit; Active = 'True' }
}

# Een Run Command van het controlescript waarvan het antwoord zoek raakt: de VM-agent is weg voor het antwoord terug was. Geeft $null; de nep-VM maakt er een fout van de VM-agent van.
function Get-SimControlAnswer {
    param([string] $Text)
    $sim = $script:Sim
    $part = [regex]::Match($Text, "(?m)^\`$RiseVariantPart = '([a-z]+)'").Groups[1].Value
    # De lezing van de launcher-helper (deel helper) staat buiten de lijst Parts: die lijst is de volgorde van het beleid zelf (staat, activeren, venster, ...). Optie HelperMissing: de exe ontbreekt in het image; HelperFails: de lezing mislukt.
    if ($part -eq 'helper') {
        $sim.HelperReads++
        $helperSha = ('9f' * 32)
        if ($sim.Option.HelperFails) { return 'RISE-VCONTROL {"ok":false,"part":"helper","exists":"unknown","size":0,"sha256":""}' }
        if ($sim.Option.HelperMissing) { return ('HELPER RiseLaunchHelper.exe bestaat niet op deze VM (de stap launchhelper van de bouw van het image heeft hem niet gemaakt)' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"helper","exists":"false","size":0,"sha256":""}') }
        return ('HELPER RiseLaunchHelper.exe aanwezig, 20480 bytes, sha256 ' + $helperSha + "`n" + 'RISE-VCONTROL {"ok":true,"part":"helper","exists":"true","size":20480,"sha256":"' + $helperSha + '"}')
    }
    $sim.Parts.Add($part)
    $lang = $sim.Option.LanguageMode
    switch ($part) {
        'state' {
            if ($sim.Scenario -eq 'state-unreadable' -and $sim.Loaded -eq 'audit' -and -not $sim.Staged) { return 'RISE-VCONTROL {"ok":false,"part":"state","now":"","boot":"","lang":"FullLanguage","policies":-1}' }
            $deny = New-SimDenyLine
            $allow = New-SimAllowLine
            $lang = $(if ($sim.Loaded -eq 'audit' -and $sim.AllowLoaded -eq 'audit') { 'FullLanguage' } else { $sim.Option.LanguageMode })
            return ("TIJD nu $(Format-SimTime $script:Now); taalmodus van deze sessie $lang`nBELEID deny RISE-AppControl-Deny version $($deny.Version)`n" + 'RISE-VCONTROL {"ok":true,"part":"state","now":"' + (Format-SimTime $script:Now) + '","boot":"' + (Format-SimTime $sim.BootUtc) + '","lang":"' + $lang + '","denyVersion":"' + $deny.Version + '","denyActive":"' + $deny.Active + '","denyAudit":"' + $deny.Audit.ToString().ToLowerInvariant() + '","allowVersion":"' + $allow.Version + '","allowActive":"' + $allow.Active + '","allowAudit":"' + $allow.Audit.ToString().ToLowerInvariant() + '","policies":2}')
        }
        'activate' {
            $sha = [regex]::Match($Text, "(?m)^\`$RiseVariantCipSha = '([0-9a-f]{64})'").Groups[1].Value
            $sim.ActivatedPath = [regex]::Match($Text, "(?m)^\`$RiseVariantCip = '([^']*)'").Groups[1].Value
            $role = $(if ($sim.ActivatedPath.EndsWith($allowPolicyFile)) { 'allow' } else { 'deny' })
            $sim.Activations.Add($role)
            if ($sim.Scenario -eq 'activate-fails' -and ($sim.Option.ActivateFailsFor -eq '' -or $sim.Option.ActivateFailsFor -eq $role)) { return "ACTIVEER CiTool --update-policy gaf afsluitcode 5`nRISE-VCONTROL {`"ok`":false,`"part`":`"activate`",`"exit`":5}" }
            if ($sha -ne $(if ($role -eq 'allow') { $allowEnforcedSha } else { $enforcedSha })) { return 'RISE-VCONTROL {"ok":false,"part":"activate","reason":"sha256"}' }
            if ($role -eq 'deny') { $sim.Staged = $true }
            else {
                # De toegestane lijst heeft optie 16: hij werkt direct.
                $sim.AllowStaged = $true
                $sim.AllowLoaded = 'enforced'
                if ($sim.Scenario -eq 'allow-lost') { $sim.Dead = $true; return $null }
            }
            return "ACTIVEER CiTool --update-policy gaf afsluitcode 0`nRISE-VCONTROL {`"ok`":true,`"part`":`"activate`",`"exit`":0}"
        }
        'task' {
            if (-not $sim.TaskRegistered) { return 'RISE-VCONTROL {"ok":true,"part":"task","found":"false","ran":"false","restartFound":"false","restartRan":"false"}' }
            $ran = $(if ($sim.TaskRan) { 'true' } else { 'false' })
            $restartRan = $(if ($sim.TaskRan -and $sim.Scenario -ne 'proof-no-restart') { 'true' } else { 'false' })
            return ('TAAK RISE-Variant-Recovery bestaat' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"task","found":"true","ran":"' + $ran + '","state":"Ready","lastResult":"0","last":"' + $(if ($sim.TaskRan) { Format-SimTime $sim.TaskLastRunUtc } else { '' }) + '","restartFound":"true","restartRan":"' + $restartRan + '","restartState":"Ready","restartResult":"0","restartLast":"' + $(if ($restartRan -eq 'true') { Format-SimTime $sim.TaskLastRunUtc } else { '' }) + '"}')
        }
        'remove' {
            if ($sim.Option.TaskRemoveFails) { return 'HERSTELKNOP RISE-Variant-Recovery: NIET weggehaald' + "`n" + 'RISE-VCONTROL {"ok":false,"part":"remove","existed":"true","removed":"false"}' }
            $existed = $sim.TaskRegistered
            $sim.TaskRegistered = $false
            return ('HERSTELKNOP RISE-Variant-Recovery: weggehaald' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"remove","existed":"' + $existed.ToString().ToLowerInvariant() + '","removed":"true"}')
        }
        'history' {
            if ($sim.Option.HistoryFails) { return 'RISE-VCONTROL {"ok":false,"part":"history","enabled":"unknown","events":0}' }
            $enabled = $(if ($sim.Option.HistoryOff) { 'false' } else { 'true' })
            if ($enabled -eq 'false' -or -not $sim.TaskRan) {
                return ('GESCHIEDENIS van Taakplanner ' + $(if ($enabled -eq 'true') { 'aan' } else { 'UIT (er is niets vastgelegd)' }) + '; 0 gebeurtenissen van de taken RISE-Variant-Recovery en RISE-Variant-Restart; acties gestart 0, klaar 0, mislukt 0' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"history","enabled":"' + $enabled + '","events":0,"started":"","actions":0,"done":0,"failed":0,"ciExits":"","rebootExit":""}')
            }
            $start = $sim.TaskLastRunUtc
            $ci = [string] $sim.Option.CiExit
            $hangs = ($sim.Scenario -eq 'proof-ci-hangs')
            $noRestart = ($sim.Scenario -eq 'proof-no-restart')
            $rows = @(
                ('GEBEURTENIS ' + (Format-SimTime $start) + ' id=100 actie=- code=- fout=- taak=herstel')
                ('GEBEURTENIS ' + (Format-SimTime $start.AddSeconds(1)) + ' id=200 actie=CiTool.exe code=- fout=- taak=herstel')
            )
            if (-not $hangs) { $rows += ('GEBEURTENIS ' + (Format-SimTime $start.AddSeconds(2)) + ' id=201 actie=CiTool.exe code=' + $ci + ' fout=- taak=herstel') }
            if (-not $noRestart) {
                $rows += ('GEBEURTENIS ' + (Format-SimTime $start.AddSeconds(3)) + ' id=200 actie=shutdown.exe code=- fout=- taak=herstart')
                $rows += ('GEBEURTENIS ' + (Format-SimTime $start.AddSeconds(3)) + ' id=201 actie=shutdown.exe code=0 fout=- taak=herstart')
            }
            # proof-ci-hangs met een afsluitcode in de opties: de herstart brak CiTool af en Taakplanner legde de code vast op het moment van de herstart (zoals op 2026.12.8: 0x8007050B, 120 seconden na het begin van de actie).
            $killed = ($hangs -and $ci -ne '0')
            if ($killed) { $rows += ('GEBEURTENIS ' + (Format-SimTime $start.AddSeconds(120)) + ' id=201 actie=CiTool.exe code=' + $ci + ' fout=- taak=herstel') }
            $started = 1 + $(if ($noRestart) { 0 } else { 1 })
            $done = $(if ($hangs -and -not $killed) { 0 } else { 1 }) + $(if ($noRestart) { 0 } else { 1 })
            $exits = $(if ($hangs -and -not $killed) { '' } else { $ci })
            return ((@('GESCHIEDENIS van Taakplanner aan; ' + $rows.Count + ' gebeurtenissen van de taken RISE-Variant-Recovery en RISE-Variant-Restart; acties gestart ' + $started + ', klaar ' + $done + ', mislukt 0') + $rows + ('RISE-VCONTROL {"ok":true,"part":"history","enabled":"true","events":' + $rows.Count + ',"started":"' + (Format-SimTime $start) + '","actions":' + $started + ',"done":' + $done + ',"failed":0,"ciExits":"' + $exits + '","rebootExit":"' + $(if ($noRestart) { '' } else { '0' }) + '"}')) -join "`n")
        }
        'knob' {
            if ($sim.Option.KnobMissing) { return 'KNOB knob.log bestaat niet: de waarnemer heeft niets geschreven' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"knob","exists":"false","lines":0}' }
            if ($sim.Option.KnobFails) { return 'RISE-VCONTROL {"ok":false,"part":"knob","exists":"unknown","lines":0}' }
            if (-not $sim.TaskRegistered) { return 'KNOB knob.log bestaat niet: de waarnemer heeft niets geschreven' + "`n" + 'RISE-VCONTROL {"ok":true,"part":"knob","exists":"false","lines":0}' }
            $fire = $sim.TaskFireUtc
            $allow = ($sim.BuildPolicies -eq 'allow')
            $before = $(if ($allow) { 'allow=2.0.0.0/a/True' } else { 'deny=1.0.0.0/a/True' })
            $afterVersion = $(if ($sim.Scenario -eq 'proof-ci-fails' -or -not $sim.TaskRan) { $before } elseif ($allow) { 'allow=2.0.0.2/a/True' } else { 'deny=1.0.0.2/a/True' })
            $hangs = ($sim.Scenario -eq 'proof-ci-hangs')
            $rows = @(
                ('KNOB ' + (Format-SimTime $fire.AddSeconds(-30)) + ' WAARNEMER begin')
                ('KNOB ' + (Format-SimTime $fire.AddSeconds(-29)) + ' POLL citool=0 ' + $before + ' lijst-duur=0s')
                ('KNOB ' + (Format-SimTime $fire.AddSeconds(1)) + ' POLL citool=1 ' + $before + ' lijst-duur=1s')
                ('KNOB ' + (Format-SimTime $fire.AddSeconds(11)) + ' POLL citool=' + $(if ($hangs) { '1' } else { '0' }) + ' ' + $afterVersion + ' lijst-duur=0s')
            )
            if ($hangs) { $rows += ('KNOB ' + (Format-SimTime $fire.AddSeconds(21)) + ' POLL citool=1 ' + $afterVersion + ' lijst-duur=2s') }
            if ($sim.Scenario -eq 'proof-no-restart') { $rows += ('KNOB ' + (Format-SimTime $fire.AddSeconds(31)) + ' POLL citool=0 ' + $afterVersion + ' lijst-duur=0s'); $rows += ('KNOB ' + (Format-SimTime $fire.AddSeconds(210)) + ' WAARNEMER einde') }
            return ((@($rows) + ('RISE-VCONTROL {"ok":true,"part":"knob","exists":"true","lines":' + $rows.Count + '}')) -join "`n")
        }
        'window' {
            if ($sim.Option.WindowFails) { return 'RISE-VCONTROL {"ok":false,"part":"window","reason":"read"}' }
            $rows = @(
                'BLOK 4x msbuild.exe | pad <vol>\Windows\Microsoft.NET\Framework64\v4.0.30319\msbuild.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
                'BLOK 2x wsl.exe | pad <vol>\Windows\System32\wsl.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
            )
            if ($sim.Option.Blocks -eq 'agent') { $rows = @('BLOK 9x waappagent.exe | pad <vol>\WindowsAzure\GuestAgent_2.7.41491.1175\WaAppAgent.exe | proces services.exe | uitgever - | niveau 0 | beleid RISE-AppControl-Deny') + $rows }
            if ($sim.Option.Blocks -eq 'none') { $rows = @() }
            $aggregate = @()
            if ($sim.Option.Blocks -in 'allow', 'both', 'allow-deny') {
                # Een gehandhaafde toegestane lijst blokkeert veel: de uitvoer heeft dan eerst de lijnen per uitgever en per map, dan de eerste bestanden.
                $aggregate = @(
                    'UITGEVER Microsoft Corporation | 21 bestanden, 88x | bijv. waappagent.exe, windowsazureguestagent.exe, collectguestlogs.exe, rdagent.exe'
                    'UITGEVER - | 3 bestanden, 3x | bijv. unsigned-tool.exe, helper.dll'
                    'UITGEVER nog 2 uitgevers niet getoond'
                    'MAP \WindowsAzure\GuestAgent_2.7.41491.1175 | 12 bestanden, 40x | bijv. waappagent.exe, windowsazureguestagent.exe'
                    'MAP \Packages\Plugins | 9 bestanden, 51x | bijv. runcommandextension.exe'
                )
                $rows = @(
                    'BLOK 30x waappagent.exe | pad <vol>\WindowsAzure\GuestAgent_2.7.41491.1175\WaAppAgent.exe | proces services.exe | uitgever Microsoft Corporation | niveau 12 | beleid RISE-AppControl-Allow'
                    'BLOK 9x runcommandextension.exe | pad <vol>\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.19\bin\runcommandextension.exe | proces waappagent.exe | uitgever Microsoft Corporation | niveau 12 | beleid RISE-AppControl-Allow'
                )
                if ($sim.Option.Blocks -eq 'both') { $rows += 'BLOK 4x msbuild.exe | pad <vol>\Windows\Microsoft.NET\Framework64\v4.0.30319\msbuild.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny' }
                # De toegestane lijst vervangt de lijst van het image, dat zijn verbodsbasis zelf gehandhaafd heeft (run 52303837102): de blokkades van de verbodsbasis staan dan ook in het venster.
                if ($sim.Option.Blocks -eq 'allow-deny') {
                    $rows += 'BLOK 3x wscript.exe | pad <vol>\Windows\System32\wscript.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
                    $rows += 'BLOK 2x nieuwetool.exe | pad <vol>\Windows\System32\nieuwetool.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny'
                }
            }
            $total = 0
            $allowTotal = 0
            $denyTotal = 0
            foreach ($row in $rows) {
                $count = [int] ([regex]::Match($row, '^BLOK ([0-9]+)x').Groups[1].Value)
                $total += $count
                if ($row.EndsWith('Allow')) { $allowTotal += $count } else { $denyTotal += $count }
            }
            $manyBlocks = ($sim.Option.Blocks -in 'allow', 'both', 'allow-deny')
            $distinct = @($rows).Count + $(if ($manyBlocks) { 21 } else { 0 })
            return ((@($aggregate) + @($rows) + ('RISE-VCONTROL {"ok":true,"part":"window","blocks":' + $total + ',"denyBlocks":' + $denyTotal + ',"allowBlocks":' + $allowTotal + ',"distinct":' + $distinct + ',"read":' + ($total * 2) + ',"publishers":' + $(if ($manyBlocks) { 4 } else { 0 }) + ',"folders":' + $(if ($manyBlocks) { 5 } else { 0 }) + ',"capped":"false","first":"2026-12-25T10:20:00Z","last":"2026-12-25T10:45:00Z"}')) -join "`n")
        }
    }
    return 'RISE-VCONTROL {"ok":false,"part":"x","reason":"unknown-part"}'
}

function Get-SimBuildAnswer {
    param([string] $Text)
    $sim = $script:Sim
    $minutes = [int] ([regex]::Match($Text, '(?m)^\$RiseVariantMinutes = ([0-9]+)').Groups[1].Value)
    $policies = [regex]::Match($Text, "(?m)^\`$RiseVariantPolicies = '([a-z]+)'").Groups[1].Value
    $sim.MinutesAsked = $minutes
    $sim.BuildPolicies = $policies
    if ($sim.Scenario -eq 'build-fails') { return 'RISE-VARIANT {"ok":false,"action":"build","reason":"deny-not-active","detail":"de verbodsbasis van het image is niet actief"}' }
    $fireMinutes = $(if ([int] $sim.Option.FireAfterMinutes -gt 0) { [int] $sim.Option.FireAfterMinutes } else { $minutes })
    $sim.TaskRegistered = $true
    $sim.TaskFireUtc = $script:Now.AddMinutes($fireMinutes)
    $shownFire = $script:Now.AddMinutes($minutes)
    $entries = @()
    if ($policies -in 'deny', 'both') {
        $entries += ('"deny":{"activeVersion":"1.0.0.0","enforcedVersion":"1.0.0.1","recoveryVersion":"1.0.0.2","cip":"' + $policyFile + '","enforcedSha":"' + $enforcedSha + '","recoverySha":"' + ('cd' * 32) + '","rules":46}')
    }
    if ($policies -in 'allow', 'both') {
        $entries += ('"allow":{"activeVersion":"2.0.0.0","enforcedVersion":"2.0.0.1","recoveryVersion":"2.0.0.2","cip":"' + $allowPolicyFile + '","enforcedSha":"' + $allowEnforcedSha + '","recoverySha":"' + ('12' * 32) + '","rules":97,"unresolved":"vm-agent,run-command"}')
    }
    return ("VARIANT bronnen: 2 bestanden`nVARIANT actief: verbodsbasis versie 1.0.0.0 (audit)`n" + 'RISE-VARIANT {"ok":true,"action":"build","policies":"' + $policies + '","skipped":"","minutes":' + $minutes + ',"nowUtc":"' + (Format-SimTime $script:Now) + '","fireUtc":"' + (Format-SimTime $(if ($sim.Option.FireAfterMinutes -gt 0) { $sim.TaskFireUtc } else { $shownFire })) + '","bootUtc":"' + (Format-SimTime $sim.BootUtc) + '","task":"RISE-Variant-Recovery","restartTask":"RISE-Variant-Restart","restartSeconds":120,"observer":"' + $(if ($sim.Option.ObserverOff) { 'false' } else { 'true' }) + '","history":"true",' + ($entries -join ',') + '}')
}

function Invoke-SimCommand {
    param([string] $Command, [object[]] $Arguments)
    $sim = $script:Sim
    switch ($Command) {
        'sig image-version show' {
            $summary = @([ordered]@{ region = 'West Europe'; state = 'Completed'; details = ''; progress = 100 })
            return New-Answer -Json ([ordered]@{ provisioningState = 'Succeeded'; replicationStatus = [ordered]@{ aggregatedState = 'Completed'; summary = $summary } } | ConvertTo-Json -Depth 5 -Compress)
        }
        'deployment group validate' { return $null }
        'deployment group create' { return $null }
        'vm get-instance-view' {
            return New-Answer -Json $(if (Get-SimAgentUp) { 'Ready' } else { 'Not Ready' })
        }
        'vm restart' {
            $sim.Restarts++
            if ($sim.Staged -and $sim.Loaded -eq 'audit') {
                if ($sim.Scenario -in 'enforced', 'not-enforced', 'fired', 'dead', 'fired-late', 'allow-lost') { $sim.Loaded = 'enforced' }
                if ($sim.Scenario -eq 'dead' -or $sim.Scenario -eq 'fired') { $sim.Dead = $true }
            }
            $sim.BootUtc = $script:Now
            $sim.DownUntil = $script:Now.AddSeconds(60)
            return $null
        }
        'vm delete' { $sim.Deleted++; return $null }
        'vm run-command' {
            $scriptFile = ([string] (Get-OptionValue -Arguments $Arguments -Name '--scripts')).TrimStart('@')
            $text = Get-Content -LiteralPath $scriptFile -Raw
            if (-not (Get-SimAgentUp)) { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet' }
            if ($text -match 'RISE-ENTRA \{') { return New-RunCommandAnswer -StdOut 'RISE-ENTRA {"azureAdJoined":"YES","domainJoined":"NO"}' }
            if ($text.Trim() -eq 'C:\RISE\probe.ps1') {
                $sim.ProbeCalls++
                $reasons = @()
                if ($sim.AllowLoaded -ne 'enforced') { $reasons += 'appcontrol-allow-not-enforced' }
                if ($sim.Loaded -ne 'enforced') { $reasons += 'appcontrol-deny-not-enforced' }
                return New-RunCommandAnswer -StdOut (New-ProbeText -Reasons $reasons)
            }
            $chunk = [regex]::Match($text, "(?s)\A\`$RiseOverlayIndex = (\d+)\r?\n\`$RiseOverlayData = '([^']*)'\r?\n(\`$RiseOverlayStaging = '([^']*)'\r?\n)?")
            if ($chunk.Success) {
                $index = [int] $chunk.Groups[1].Value
                $sim.Chunks[$index] = [pscustomobject]@{ Data = $chunk.Groups[2].Value; Staging = $chunk.Groups[4].Value }
                return New-RunCommandAnswer -StdOut ('RISE-OVERLAY-CHUNK {"ok":true,"index":' + $index + ',"length":' + $chunk.Groups[2].Value.Length + '}')
            }
            if ($text -match '(?m)^# Build-AppControlVariant\.ps1 - ') { return New-RunCommandAnswer -StdOut (Get-SimBuildAnswer -Text $text) }
            if ($text -match '(?m)^# Control-AppControlVariant\.ps1 - ') {
                $controlAnswer = Get-SimControlAnswer -Text $text
                # Een antwoord dat zoek raakt: de VM-agent was weg voor het antwoord terug was.
                if ($null -eq $controlAnswer) { return New-Answer -ExitCode 1 -Error 'ERROR: (VMAgentStatusCommunicationError) de VM-agent antwoordt niet meer' }
                return New-RunCommandAnswer -StdOut $controlAnswer
            }
            return New-RunCommandAnswer -StdOut ''
        }
        default { return $null }
    }
}

# De kanarie heeft haar eigen toetsen (Test-BuildCanary.vm.ps1 en Test-BuildRounds.ps1): hier kost ze alleen tijd en meldt ze dat ze niet draaide.
function Invoke-EarlyCanaryStep {
    param([object] $Session, [string] $When = '')
    & $Session.Sleep ([int] $script:Sim.Option.CanarySeconds)
    return [pscustomobject]@{ Attempted = $true; When = $When; Detail = ''; Timeline = $null; SnapshotUtc = (& $Session.Clock); Canary = (New-CanarySkipped -Reason 'nepkanarie in de test') }
}

function New-Session {
    $directory = Join-Path $work ('s-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    return [pscustomobject]@{
        ResourceGroup = $runGroup
        VmName = $vmName
        WorkDirectory = $directory
        Mode = 'audit'
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

function New-VariantSettings {
    param([string] $Deny = 'enforced', [string] $Allow = 'audit')
    $policies = $(if ($Deny -eq 'enforced' -and $Allow -eq 'enforced') { 'both' } elseif ($Deny -eq 'enforced') { 'deny' } elseif ($Allow -eq 'enforced') { 'allow' } else { '' })
    return [pscustomobject]@{
        FirstBootTimeoutMinutes = 10
        AppControlVariant = [pscustomobject]@{ DenyBase = $Deny; AllowList = $Allow; RecoveryMinutes = 60; Active = ($policies -ne ''); Policies = $policies; FromConfig = $true }
    }
}

$script:VariantSettings = New-VariantSettings
$script:VariantContext = [pscustomobject]@{ RepositoryRoot = (Get-RepositoryRoot) }

# De aanvalstest en het lezen van de firewall van de eerste start hebben eigen tests; in de cyclus hieronder geven ze een vast antwoord.
function New-AcceptanceText {
    $results = [ordered]@{ 'ctl-run' = 'allowed'; cmd = 'blocked'; powershell = 'blocked'; msbuild = 'blocked'; 'exe-temp' = 'blocked'; wsl = 'absent' }
    return ([ordered]@{ schema = 1; pass = $true; setup = 'ok'; cleanup = $true; time = '2026-12-25T10:40:00Z'; results = $results; unexpected = @() } | ConvertTo-Json -Depth 5 -Compress)
}

function Invoke-AcceptanceRun {
    param([object] $Session)
    return [pscustomobject]@{ Valid = $true; Result = (ConvertFrom-AcceptanceOutput -Text (New-AcceptanceText)).Result; Problem = '' }
}

function Get-FirstBootFirewallReport {
    param([object] $Session)
    $parsed = ConvertFrom-FirstBootFirewallOutput -Text 'RISE-FIREWALLSTART {"ok":true,"firstBoot":"found","result":"success","failure":"","applyStatus":"success","applyCode":"applied","failedStep":"","failedCode":"","log":true,"selfCheck":"info","applied":true,"stepFailed":false,"expected":true,"expectedRules":31,"snapshot":false}'
    $outcome = Get-FirstBootFirewallOutcome -Data $parsed.Data
    return [pscustomobject]@{ Ok = $true; Detail = ''; Data = $parsed.Data; Lines = @(); Outcome = $outcome; SelfCheck = (Get-FirstBootFirewallSelfCheck -Data $parsed.Data -Outcome $outcome) }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    $value = $null
    try {
        $value = & $Action *>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.InformationRecord] -or $_ -is [string]) { $lines.Add($_.ToString()) } else { $_ }
        }
    }
    catch {
        $failure = $_.Exception.Message
    }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure; Value = $value }
}

# De context van de teststap, zoals de pipeline hem maakt, met of zonder Experiments (mode test) en met of zonder postBuild.appControlVariant (VariantDeny en VariantAllow zijn de modi daarin; AllowList is de
# modus van de toegestane lijst van het image zelf).
function New-CycleContext {
    param([string] $Name, [string] $AppControlMode = 'audit', [bool] $Experiments = $true, [bool] $WithVariant = $true, [string] $DenyBase = '', [string] $AllowList = '', [string] $VariantDeny = 'enforced', [string] $VariantAllow = 'audit', [string] $Experiment = '')

    $config = Read-ImageConfig -Path 'image/config/rise-test.json'
    $config.postBuild.enabled = $true
    $config.appControl.mode = $AppControlMode
    if ($DenyBase) { $config.appControl | Add-Member -NotePropertyName denyBase -NotePropertyValue $DenyBase -Force }
    if ($AllowList) { $config.appControl | Add-Member -NotePropertyName allowList -NotePropertyValue $AllowList -Force }
    $config.postBuild | Add-Member -NotePropertyName firstBootTimeoutMinutes -NotePropertyValue 10 -Force
    if ($Experiment) { $config.postBuild | Add-Member -NotePropertyName experiment -NotePropertyValue $Experiment -Force }
    if ($WithVariant) {
        $config.postBuild | Add-Member -NotePropertyName appControlVariant -NotePropertyValue ([pscustomobject]@{ denyBase = $VariantDeny; allowList = $VariantAllow; recoveryMinutes = 60 }) -Force
    }
    $directory = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $template = Join-Path $directory 'test-vm.json'
    [IO.File]::WriteAllText($template, '{}')
    return [pscustomobject]@{
        Config = $config
        ImageVersion = '2026.12.4'
        Versions = @([pscustomobject]@{ Gallery = 'rise_exam_primary'; ResourceGroup = 'rg-rise-gallery-primary'; Version = '2026.12.4'; State = 'Succeeded'; Ok = $true })
        WorkDirectory = $directory
        RepositoryRoot = (Get-RepositoryRoot)
        RunId = '1234567890'
        RunResourceGroup = $runGroup
        RunTags = [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-25T10:00:00Z' }
        TestVmTemplate = $template
        TestVmSink = [System.Collections.Generic.List[object]]::new()
        Experiments = $Experiments
        Sleep = { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) }
        Clock = { $script:Now = $script:Now.AddSeconds(1); $script:Now }
    }
}

# Een hele cyclus van een test-VM met de echte teststap en de nep-VM van de variant.
function Invoke-VariantCycle {
    param([string] $Name, [string] $Scenario = 'enforced', [hashtable] $Option = @{}, [string] $AppControlMode = 'audit', [bool] $Experiments = $true, [bool] $WithVariant = $true, [string] $DenyBase = '', [string] $AllowList = '', [string] $VariantDeny = 'enforced', [string] $VariantAllow = 'audit', [string] $Experiment = '')

    Reset-Sim -Scenario $Scenario -Option $Option
    $context = New-CycleContext -Name $Name -AppControlMode $AppControlMode -Experiments $Experiments -WithVariant $WithVariant -DenyBase $DenyBase -AllowList $AllowList -VariantDeny $VariantDeny -VariantAllow $VariantAllow -Experiment $Experiment
    $captured = Invoke-Capture -Action { Invoke-PostBuildTests -Context $context }
    $hook = $captured.Value
    return [pscustomobject]@{
        Hook = $hook
        Cycle = $hook.Results[0]
        Output = $captured.Output
        Error = $captured.Error
        Sim = $script:Sim
        Lines = ($hook.Lines -join "`n")
        Section = ($hook.VariantLines -join "`n")
    }
}

# Draait de start van de variant met een bewaker, zoals de cyclus dat doet. Geeft de staat, de bewaker en een eventuele fout. Policies is deny (de standaard), allow of both.
function Invoke-Start {
    param([string] $Scenario, [hashtable] $Option = @{}, [switch] $Complete, [int] $DeadlineMinutes = 0, [string] $Policies = 'deny')
    Reset-Sim -Scenario $Scenario -Option $Option
    if ($DeadlineMinutes -gt 0) { Set-RunDeadline -Utc $baseTime.AddMinutes($DeadlineMinutes) }
    $settings = New-VariantSettings -Deny $(if ($Policies -in 'deny', 'both') { 'enforced' } else { 'audit' }) -Allow $(if ($Policies -in 'allow', 'both') { 'enforced' } else { 'audit' })
    $session = New-Session
    $guard = Enter-VmGuard -Session $session
    $state = New-AppControlVariantState -Settings $settings -Policies $Policies
    $failure = ''
    try { Invoke-AppControlVariantStart -Session $session -Guard $guard -State $state -Context $script:VariantContext -Settings $settings }
    catch { $failure = $_.Exception.Message }
    finally { Set-RunDeadline -Utc $null }
    if ($Complete -and -not $failure) { Complete-AppControlVariant -Session $session -Guard $guard -State $state }
    $result = [pscustomobject]@{ State = $state; Guard = $guard; Failure = $failure; Session = $session }
    Exit-VmGuard
    return $result
}

# Draait de proef van de herstelknop (knop-proef, ButtonProof.Lib.ps1) met een bewaker, zoals de cyclus dat doet. Geeft het resultaat van de proef, de bewaker en de sessie.
function Invoke-Proof {
    param([string] $Scenario, [hashtable] $Option = @{}, [int] $DeadlineMinutes = 0)
    Reset-Sim -Scenario $Scenario -Option $Option
    if ($DeadlineMinutes -gt 0) { Set-RunDeadline -Utc $baseTime.AddMinutes($DeadlineMinutes) }
    $session = New-Session
    $guard = Enter-VmGuard -Session $session
    $experiment = $null
    try { $experiment = Invoke-ButtonProof -Session $session -Name 'knop-proef' -Context $script:VariantContext }
    finally { Set-RunDeadline -Utc $null }
    $result = [pscustomobject]@{ Experiment = $experiment; Guard = $guard; Session = $session }
    Exit-VmGuard
    return $result
}

# --- De toetsen ---

try {
    Invoke-ImageTest -Name 'Configuratie: postBuild.appControlVariant staat alleen in de drie eigen configuraties (kopieen van rise-smoke-test.json: verbodsbasis, toegestane lijst, beide; die voor de lijst heeft vier eigen waarden voor versie 2026.12.9), het schema weigert onbekende sleutels en een te korte of te lange knop, en een sleutel zonder enige beleidsregel op enforced wordt geweigerd' -Action {
        $withVariant = @(Get-ChildItem -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config') -Filter '*.json' -File | Where-Object {
                $json = Get-Content -LiteralPath $_.FullName -Raw | ConvertFrom-Json
                $postBuild = Get-OptionalProperty -InputObject $json -Name 'postBuild'
                $null -ne (Get-OptionalProperty -InputObject $postBuild -Name 'appControlVariant' -Default $null)
            } | ForEach-Object { $_.Name } | Sort-Object)
        Assert-Equal 'rise-smoke-test-variant-beide.json,rise-smoke-test-variant-lijst.json,rise-smoke-test-variant.json' ($withVariant -join ',') 'alleen de eigen configuraties vragen de variant, nooit een gewone'
        $base = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test.json') -Raw | ConvertFrom-Json
        $expected = @{ 'rise-smoke-test-variant.json' = @('enforced', 'audit', 'deny'); 'rise-smoke-test-variant-lijst.json' = @('audit', 'enforced', 'allow'); 'rise-smoke-test-variant-beide.json' = @('enforced', 'enforced', 'both') }
        foreach ($name in $expected.Keys) {
            $copy = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) "image\config\$name") -Raw | ConvertFrom-Json
            $copy.postBuild.PSObject.Properties.Remove('appControlVariant')
            # Een verse kopie van de basis per configuratie. De configuratie voor de gehandhaafde lijst test versie 2026.12.9 en wijkt op vier plekken af (een eerste start tot 30 minuten, Edge in het testprofiel, het plafond example.com van
            # die versie en daarom geen postBuild.sites: de basis heeft het plafond van 2026.12.2 en een lege lijst); verder is ook zij gelijk aan de basis.
            $reference = $base | ConvertTo-Json -Depth 20 | ConvertFrom-Json
            if ($name -eq 'rise-smoke-test-variant-lijst.json') {
                Assert-True ($copy.postBuild.firstBootTimeoutMinutes -eq 30 -and (@($copy.postBuild.platformApps) -join ',') -eq 'edge' -and (@($copy.edge.allowedSites) -join ',') -eq 'example.com' -and $null -eq $copy.postBuild.PSObject.Properties['sites']) "$name : een eerste start tot 30 minuten, Edge in het testprofiel, het plafond example.com en geen postBuild.sites"
                foreach ($document in $reference, $copy) {
                    foreach ($key in 'firstBootTimeoutMinutes', 'platformApps', 'sites') { $document.postBuild.PSObject.Properties.Remove($key) }
                    $document.edge.PSObject.Properties.Remove('allowedSites')
                }
            }
            Assert-Equal ($reference | ConvertTo-Json -Depth 20) ($copy | ConvertTo-Json -Depth 20) "$name : verder is het rise-smoke-test.json"
            $config = Read-ImageConfig -Path "image/config/$name" -CheckPacks
            $settings = Get-PostBuildSettings -Config $config
            $variant = $settings.AppControlVariant
            Assert-True ($variant.Active -and $variant.DenyBase -eq $expected[$name][0] -and $variant.AllowList -eq $expected[$name][1] -and $variant.Policies -eq $expected[$name][2] -and $variant.RecoveryMinutes -eq 60) "$name : de instellingen ($($variant.DenyBase), $($variant.AllowList), $($variant.Policies), $($variant.RecoveryMinutes) minuten)"
            Assert-ImageConfig -ConfigText (Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) "image\config\$name") -Raw)
        }
        $plain = Get-PostBuildSettings -Config (Read-ImageConfig -Path 'image/config/rise-smoke-test.json' -CheckPacks)
        Assert-True (-not $plain.AppControlVariant.Active -and -not $plain.AppControlVariant.FromConfig -and $plain.AppControlVariant.DenyBase -eq 'audit' -and $plain.AppControlVariant.AllowList -eq 'audit' -and $plain.AppControlVariant.Policies -eq '') 'zonder de sleutel verandert er niets: audit en audit'
        $settings = Get-PostBuildSettings -Config (Read-ImageConfig -Path 'image/config/rise-smoke-test-variant.json' -CheckPacks)
        Assert-True (-not (Test-AppControlVariantRequested -Settings $plain) -and (Test-AppControlVariantRequested -Settings $settings) -and -not (Test-AppControlVariantRequested -Settings $null)) 'Test-AppControlVariantRequested'

        $text = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test-variant.json') -Raw
        Assert-ImageConfig -ConfigText $text
        $mutations = @(
            @{ Pattern = 'schema'; Name = 'een onbekende sleutel'; Change = { param($c) $c.postBuild.appControlVariant | Add-Member -NotePropertyName extra -NotePropertyValue 'x' -Force } },
            @{ Pattern = 'schema'; Name = 'een onbekende modus'; Change = { param($c) $c.postBuild.appControlVariant.denyBase = 'maybe' } },
            @{ Pattern = 'schema'; Name = 'een knop van 5 minuten'; Change = { param($c) $c.postBuild.appControlVariant.recoveryMinutes = 5 } },
            @{ Pattern = 'schema'; Name = 'een knop van 120 minuten'; Change = { param($c) $c.postBuild.appControlVariant.recoveryMinutes = 120 } },
            @{ Pattern = 'geen van beide beleidsregels'; Name = 'beide beleidsregels op audit'; Change = { param($c) $c.postBuild.appControlVariant.denyBase = 'audit' } }
        )
        foreach ($mutation in $mutations) {
            $changed = Get-Content -LiteralPath (Join-Path (Get-RepositoryRoot) 'image\config\rise-smoke-test-variant.json') -Raw | ConvertFrom-Json
            & $mutation.Change $changed
            $threw = ''
            try { Assert-ImageConfig -ConfigText ($changed | ConvertTo-Json -Depth 10) } catch { $threw = $_.Exception.Message }
            Assert-True ($threw -match $mutation.Pattern) "$($mutation.Name) wordt geweigerd (fout: '$threw')"
        }
    }

    Invoke-ImageTest -Name 'Welke beleidsregels de variant echt vervangt: wat de configuratie vraagt en wat het image nog in audit heeft; een beleid dat het image al gehandhaafd heeft wordt overgeslagen met een waarschuwing' -Action {
        $both = New-VariantSettings -Deny 'enforced' -Allow 'enforced'
        $denyOnly = New-VariantSettings -Deny 'enforced' -Allow 'audit'
        $allowOnly = New-VariantSettings -Deny 'audit' -Allow 'enforced'
        $cases = @(
            @{ Name = 'beide in audit in het image'; Settings = $both; Image = @{ Mode = 'audit'; DenyBase = 'audit'; AllowList = 'audit' }; Policies = 'both'; Warnings = 0 }
            @{ Name = 'alleen de verbodsbasis gevraagd'; Settings = $denyOnly; Image = @{ Mode = 'audit'; DenyBase = 'audit'; AllowList = 'audit' }; Policies = 'deny'; Warnings = 0 }
            @{ Name = 'alleen de lijst gevraagd'; Settings = $allowOnly; Image = @{ Mode = 'audit'; DenyBase = 'audit'; AllowList = 'audit' }; Policies = 'allow'; Warnings = 0 }
            @{ Name = 'beide gevraagd, het image heeft de verbodsbasis al gehandhaafd (een gemengde bouw)'; Settings = $both; Image = @{ Mode = 'audit'; DenyBase = 'enforced'; AllowList = 'audit' }; Policies = 'allow'; Warnings = 1 }
            @{ Name = 'de verbodsbasis gevraagd, het image heeft hem al gehandhaafd'; Settings = $denyOnly; Image = @{ Mode = 'audit'; DenyBase = 'enforced'; AllowList = 'audit' }; Policies = ''; Warnings = 2 }
            @{ Name = 'het hele image is gehandhaafd'; Settings = $both; Image = @{ Mode = 'enforced'; DenyBase = 'enforced'; AllowList = 'enforced' }; Policies = ''; Warnings = 1 }
        )
        foreach ($case in $cases) {
            $plan = Get-AppControlVariantPlan -Settings $case.Settings -AppControl ([pscustomobject] $case.Image)
            Assert-Equal $case.Policies $plan.Policies "$($case.Name): de beleidsregels"
            Assert-Equal $case.Warnings @($plan.Warnings).Count "$($case.Name): het aantal waarschuwingen ($(@($plan.Warnings) -join ' | '))"
        }
        Assert-Equal 'deny' (@(Get-VariantRole -Policies 'deny') -join ',') 'rollen: deny'
        Assert-Equal 'allow' (@(Get-VariantRole -Policies 'allow') -join ',') 'rollen: allow'
        Assert-Equal 'deny,allow' (@(Get-VariantRole -Policies 'both') -join ',') 'rollen: de verbodsbasis eerst, de toegestane lijst (die direct werkt) als laatste'
        Assert-True ((Get-VariantBanner -Policies 'deny') -eq 'experiment: de verbodsbasis is op de test-VM gehandhaafd met een variant van het beleid uit de repository; dit bewijst dat beleid, NIET het image; de test telt nooit als geslaagd') 'de banner van de verbodsbasis'
        Assert-True ((Get-VariantBanner -Policies 'allow').Contains('de toegestane lijst is op de test-VM gehandhaafd') -and (Get-VariantBanner -Policies 'both').Contains('de verbodsbasis en de toegestane lijst is op de test-VM gehandhaafd')) 'de banner van de lijst en van beide'
    }

    Invoke-ImageTest -Name 'Het pakket met de bronnen: twee bestanden (de generator en block-list.json), SHA-256 per bestand en van het geheel, stukken van hoogstens 20000 tekens die samen het pakket zijn, en de namen uit de verbodslijst' -Action {
        $package = New-AppControlVariantPackage -RepositoryRoot (Get-RepositoryRoot)
        Assert-Equal 'RiseAppControlPolicy.psm1,block-list.json' (@($package.Files | ForEach-Object { $_.Name }) -join ',') 'precies de twee bestanden'
        $folder = Join-Path (Get-RepositoryRoot) 'image\policy\appcontrol'
        foreach ($file in @($package.Files)) {
            $bytes = ConvertTo-LfBytes -Bytes ([IO.File]::ReadAllBytes((Join-Path $folder $file.Name)))
            Assert-Equal (Get-BytesSha256Hex -Bytes $bytes) $file.Sha256 "de SHA-256 van $($file.Name) is die van de bron (met LF)"
            Assert-True ($file.CompressedBytes -lt $file.Bytes) "$($file.Name) is gecomprimeerd"
        }
        Assert-Equal $package.Text (@($package.Chunks) -join '') 'de stukken zijn samen het pakket'
        Assert-True (@($package.Chunks | Where-Object { $_.Length -gt 20000 }).Count -eq 0 -and @($package.Chunks).Count -ge 2) 'stukken van hoogstens 20000 tekens'
        Assert-Equal (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($package.Text))) $package.Sha256 'de SHA-256 van het geheel'
        Assert-True ($package.Text -match '^[A-Za-z0-9+/=|~._-]+$') 'het pakket heeft alleen tekens die Write-OverlayChunk.ps1 accepteert'
        Assert-True (@($package.BlockNames) -contains 'msbuild.exe' -and @($package.BlockNames) -contains 'wsl.exe' -and -not (@($package.BlockNames) -contains 'cmd.exe')) 'de namen uit de verbodslijst (msbuild en wsl wel, cmd niet)'
        $entries = @($package.Text.Split('~'))
        Assert-Equal 2 $entries.Count 'twee vermeldingen'
        foreach ($entry in $entries) {
            $fields = $entry.Split('|')
            $stream = [IO.Compression.GZipStream]::new([IO.MemoryStream]::new([Convert]::FromBase64String($fields[3])), [IO.Compression.CompressionMode]::Decompress)
            $output = [IO.MemoryStream]::new()
            $stream.CopyTo($output)
            Assert-Equal $fields[1] (Get-BytesSha256Hex -Bytes $output.ToArray()) "de vermelding $($fields[0]) pakt uit tot het bestand met de SHA-256 erbij"
        }

        $script = New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantPart = 'state'; RiseVariantRoot = 'C:\Windows\Temp\rise-variant'; RiseVariantCipSha = ('ab' * 32) })
        Assert-True ($script.StartsWith("`$RiseVariantPart = 'state'`n`$RiseVariantRoot = 'C:\Windows\Temp\rise-variant'`n`$RiseVariantCipSha = '$('ab' * 32)'`n# Control-AppControlVariant.ps1 - ")) 'het voorvoegsel met de variabelen en dan het script'
        $count = New-VariantScriptText -Name 'Build-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantChunks = 2; RiseVariantMinutes = 60 })
        Assert-True ($count.StartsWith("`$RiseVariantChunks = 2`n`$RiseVariantMinutes = 60`n")) 'een getal staat zonder aanhalingstekens'
        foreach ($name in 'Control-AppControlVariant.ps1', 'Build-AppControlVariant.ps1') {
            $body = Get-RunCommandScriptText -Name $name
            Assert-True ($body.Length -lt 40000) "$name blijft onder de 40 KB voor Run Command ($($body.Length) tekens)"
        }
        foreach ($hostile in @("x'; Remove-Item C:\ -Recurse; '", 'a"b', "line`nbreak", 'dollar$x')) {
            Assert-Throws { New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantPart = $hostile }) } 'Ongeldige waarde' "een waarde met een aanhalingsteken, regeleinde of dollarteken wordt geweigerd: $($hostile.Substring(0, [math]::Min(10, $hostile.Length)))"
        }
        Assert-Throws { New-VariantScriptText -Name 'Control-AppControlVariant.ps1' -Variable ([ordered]@{ Other = 'x' }) } 'Ongeldige naam' 'een variabele zonder het voorvoegsel RiseVariant wordt geweigerd'
        $marker = ConvertFrom-VariantMarker -Text "VARIANT regel`nRISE-VARIANT {`"ok`":true,`"n`":1}`nRISE-VARIANT {`"ok`":false,`"n`":2}" -Marker 'RISE-VARIANT'
        Assert-True ($marker.n -eq 2 -and $marker.ok -eq $false) 'de laatste resultaatregel telt'
        Assert-True ($null -eq (ConvertFrom-VariantMarker -Text 'RISE-VARIANT {kapot' -Marker 'RISE-VARIANT') -and $null -eq (ConvertFrom-VariantMarker -Text '' -Marker 'RISE-VARIANT')) 'een kapotte of lege uitvoer geeft niets'

        # Per beleid zijn de bestanden anders: de lijst heeft platform-signers.json nodig, niet block-list.json; beide heeft ze alle drie.
        $allow = New-AppControlVariantPackage -RepositoryRoot (Get-RepositoryRoot) -Policies 'allow'
        Assert-Equal 'RiseAppControlPolicy.psm1,platform-signers.json' (@($allow.Files | ForEach-Object { $_.Name }) -join ',') 'allow: de generator en platform-signers.json'
        Assert-True (@($allow.BlockNames) -contains 'msbuild.exe' -and @($allow.BlockNames) -contains 'wsl.exe' -and @($allow.BlockNames) -contains 'wscript.exe' -and -not (@($allow.BlockNames) -contains 'cmd.exe')) 'allow: de namen uit de verbodslijst komen toch uit block-list.json van de checkout (de verbodsbasis van het image is dan gehandhaafd en blokkeert; run 52303837102: wscript, cscript, mshta en wsl stonden onterecht als onverwacht)'
        Assert-Equal (@($package.BlockNames) -join ',') (@($allow.BlockNames) -join ',') 'allow: dezelfde namen als wanneer het pakket de verbodsbasis wel meestuurt'
        $both = New-AppControlVariantPackage -RepositoryRoot (Get-RepositoryRoot) -Policies 'both'
        Assert-Equal 'RiseAppControlPolicy.psm1,block-list.json,platform-signers.json' (@($both.Files | ForEach-Object { $_.Name }) -join ',') 'both: de generator, de verbodslijst en de ondertekenaars'
        Assert-True (@($both.BlockNames) -contains 'msbuild.exe') 'both: de namen uit de verbodslijst'
        Assert-True (@($both.Chunks | Where-Object { $_.Length -gt 20000 }).Count -eq 0 -and $both.Text -match '^[A-Za-z0-9+/=|~._-]+$') 'both: stukken van hoogstens 20000 tekens met alleen toegestane tekens'
        $withPolicies = New-VariantScriptText -Name 'Build-AppControlVariant.ps1' -Variable ([ordered]@{ RiseVariantPolicies = 'both'; RiseVariantMinutes = 60 })
        Assert-True ($withPolicies.StartsWith("`$RiseVariantPolicies = 'both'`n`$RiseVariantMinutes = 60`n")) 'de variabele met de beleidsregels staat in het voorvoegsel'
    }

    Invoke-ImageTest -Name 'De variant, scenario gehandhaafd: bouwen, de herstelknop, activeren, herstarten, de agent terug, de probe en de kanarie in het gehandhaafde venster; aan het einde de 3077-lijst en de herstelknop weg' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'gehandhaafd' $state.Outcome 'de uitkomst'
        Assert-True ($state.Enforced -and $state.Fired -eq $false) 'gehandhaafd en de herstelknop is niet afgegaan'
        Assert-Equal 'state,activate,state,state,task,state,window,remove' ($sim.Parts -join ',') 'de volgorde: staat voor, activeren, staat na de herstart, staat na de probe, taak, staat, venster en weghalen'
        Assert-Equal 1 $sim.Restarts 'een herstart door de pipeline'
        Assert-Equal 2 @($sim.Chunks.Keys).Count 'de bronnen gingen in twee stukken naar de VM'
        Assert-True (@($sim.Chunks.Values | Where-Object { $_.Staging -ne 'C:\Windows\Temp\rise-variant\chunks' }).Count -eq 0) 'in de eigen map van de variant, niet die van de overlay'
        Assert-Equal 60 $sim.MinutesAsked 'de herstelknop kreeg 60 minuten'
        Assert-Equal ('C:\Windows\Temp\rise-variant\enforced\' + $policyFile) $sim.ActivatedPath 'CiTool kreeg het gehandhaafde beleidsbestand'
        Assert-Equal 'enforced' $sim.Loaded 'de VM heeft de gehandhaafde versie geladen'
        Assert-True (-not $sim.TaskRegistered -and $state.Removal.Removed) 'de herstelknop is weggehaald'
        Assert-True ($run.Guard.Variant.Cleared) 'de bewaker wacht niet meer'
        Assert-True ($state.After.DenyVersion -eq '1.0.0.1' -and $state.After.DenyAudit -eq $false -and $state.After.Language -eq 'ConstrainedLanguage') 'de staat na de herstart: versie 1.0.0.1, geen audit, taalmodus Constrained'
        Assert-True ($state.Probe.Kind -eq 'not-ready' -and (@($state.Probe.Probe.reasons) -join ',') -eq 'appcontrol-allow-not-enforced') 'de probe: alleen de toegestane lijst is niet gehandhaafd (de verbodsbasis wel)'
        Assert-True ($null -ne $state.Canary -and $state.Canary.Attempted) 'de kanarie is gedraaid (hier de nepkanarie)'
        Assert-Equal 2 @($state.Window.Items).Count 'twee geblokkeerde bestanden'
        Assert-True ($state.Window.Items[0].Leaf -eq 'msbuild.exe' -and $state.Window.Items[0].Count -eq 4 -and $state.Window.Items[0].InBlockList -and $state.Window.Items[0].Publisher -eq 'Microsoft Windows') 'msbuild.exe: 4x, in de verbodslijst, met de uitgever'
        Assert-Equal 'gebouwd, herstelknop geplaatst|geactiveerd (CiTool --update-policy)|herstart van de VM|VM-agent weer bereikbaar|probe in het gehandhaafde venster|kanarie in het gehandhaafde venster' (@($state.Times | ForEach-Object { $_.Name }) -join '|') 'de tijden'
        Assert-True ($state.RecoveryUtc -gt $state.ActivatedUtc.AddMinutes(55) -and $state.GraceUntilUtc -eq $state.RecoveryUtc.AddMinutes(12)) 'het tijdstip van de herstelknop (60 minuten) en het venster van de bewaker (12 minuten erna)'
        Assert-True ((Get-AppControlVariantProblem -State $state).StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee: experiment:')) 'de test telt nooit als geslaagd'
        Assert-Equal 0 @(Get-AppControlVariantWarning -State $state).Count 'gehandhaafd: geen waarschuwing'

        $result = [pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null }
        $text = (@(Get-AppControlVariantSectionLine -Result $result) -join "`n")
        Assert-True ($text.Contains('- Uitkomst: de verbodsbasis was na de herstart gehandhaafd en de agent bleef bereikbaar; de herstelknop is niet afgegaan.')) "de uitkomst`n$text"
        Assert-True ($text.Contains('| verbodsbasis | 1.0.0.0 (audit) | 1.0.0.1 | 1.0.0.2 | 46 verbodsregels uit block-list.json | n.v.t. |')) "de versies in de tabel`n$text"
        Assert-True ($text.Contains('afgegaan: nee (de verbodsbasis heeft nog de versie van de variant (1.0.0.1); de taak is niet afgegaan); weggehaald na de tests')) 'de herstelknop: niet afgegaan en weggehaald'
        Assert-True ($text.Contains('Taalmodus van de Run Command op de VM: ConstrainedLanguage (de kanarie en de aanvalstest hebben FullLanguage nodig en kunnen dan niet draaien)')) 'de taalmodus'
        Assert-True ($text.Contains('| msbuild.exe | 4 | ja (verwacht) | Microsoft Windows | 8 | cmd.exe |') -and $text.Contains('alle door de verbodsbasis geblokkeerde bestanden staan in block-list.json (verwacht)')) 'de lijst met blokkades, alle in de verbodslijst'
        Assert-True ($text.Contains('NIET gemeten: of Run Command in het gehandhaafde venster FullLanguage of Constrained Language Mode draait')) 'wat niet gemeten is'
        Assert-True ($text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen ID in de sectie'
        Assert-True ((Get-AppControlVariantStatusText -State $state).StartsWith('de verbodsbasis was na de herstart gehandhaafd')) 'de zin voor de regel van de VM'
    }

    Invoke-ImageTest -Name 'De variant, scenario herstelknop tijdens de herstart: de gehandhaafde ronde breekt de VM-agent, de knop zet de auditkopie terug en herstart, en de post-mortem meldt wat er geblokkeerd werd' -Action {
        $run = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'herstelknop-afgegaan' $state.Outcome 'de uitkomst'
        Assert-True ($state.Fired -eq $true -and $state.AgentLost -and $state.PostMortem -and -not $state.Enforced) 'afgegaan, agent verloren, post-mortem gedaan, niet gehandhaafd'
        Assert-Equal 'state,activate,state,window,task,history,knob' ($sim.Parts -join ',') 'staat voor, activeren, staat na de knop, dan het venster, de taak, de geschiedenis van Taakplanner en knob.log (post-mortem); het einde doet niets meer'
        Assert-Equal 1 $sim.Restarts 'een herstart door de pipeline (die van de knop telt de nep-VM zelf)'
        Assert-True ($sim.TaskRan -and $sim.Loaded -eq 'recovery') 'de nep-herstelknop ging af en laadde de auditkopie'
        Assert-True $run.Guard.Variant.Cleared 'de bewaker wacht niet meer'
        $notes = (@($state.Notes) -join ' | ')
        Assert-True ($notes.Contains('de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe (9x, uitgever niet gemeld)')) "de melding noemt wat er geblokkeerd werd: $notes"
        $agentItem = @($state.Window.Items | Where-Object { $_.Leaf -eq 'waappagent.exe' })[0]
        Assert-True ($agentItem.Count -eq 9 -and -not $agentItem.InBlockList) 'waappagent.exe staat niet in de verbodslijst: onverwacht'
        Assert-Equal 1 @(Get-AppControlVariantWarning -State $state).Count 'een waarschuwing: de aanvalstest draaide niet in een gehandhaafde ronde'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('afgegaan: JA (de verbodsbasis heeft weer de herstelversie 1.0.0.2 (auditkopie)')) "de herstelknop ging af`n$text"
        Assert-True ($text.Contains('POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe')) 'de POST-MORTEM-regel'
        Assert-True ($text.Contains('| waappagent.exe | 9 | **nee (onverwacht)** |') -and $text.Contains('(waappagent.exe')) 'de tabel markeert de onverwachte blokkade'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de gehandhaafde ronde brak de VM-agent, de herstelknop ging af')) 'de uitkomst in woorden'
    }

    Invoke-ImageTest -Name 'De variant, scenario agent dood: de herstelknop gaat niet af; de pipeline wacht het venster van de knop plus de herstart af (alleen met de instance view) en gooit dan een fout' -Action {
        $run = Invoke-Start -Scenario 'dead'
        $state = $run.State
        $sim = $script:Sim
        Assert-True ($run.Failure.Contains('De gehandhaafde ronde brak de VM-agent en de VM was na het venster van de herstelknop')) "de fout: $($run.Failure)"
        Assert-Equal 'agent-dood-niet-hersteld' $state.Outcome 'de uitkomst'
        Assert-True ($state.AgentLost -and -not $state.Enforced -and $null -eq $state.Fired) 'agent verloren, niet gehandhaafd, de knop is niet als afgegaan vastgesteld'
        $waited = ($script:Now - $state.RestartedUtc).TotalMinutes
        Assert-True ($waited -ge 70.5 -and $waited -le 73.5) "de pipeline wachtte tot het einde van het venster (60 + 12 minuten na het bouwen): $([math]::Round($waited, 1)) minuten na de herstart"
        Assert-Equal 'state,activate' ($sim.Parts -join ',') 'er waren geen Run Commands in het venster (alleen leesaanroepen van de instance view)'
        Assert-Equal 0 $run.Guard.Reach.TotalFailures 'geen enkele Run Command mislukte'
        Assert-True ((@($state.Notes) -join ' ').Contains('niet terug binnen het venster van de herstelknop')) 'de notitie'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet')) 'de uitkomst in woorden'
    }

    Invoke-ImageTest -Name 'De variant, scenario herstelknop tijdens de tests: de variant werkt voor de probe en de kanarie, de knop gaat daarna af, en het einde meldt de post-mortem' -Action {
        $run = Invoke-Start -Scenario 'fired-late' -Option @{ FireAfterMinutes = 3; CanarySeconds = 600 } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'herstelknop-afgegaan' $state.Outcome 'de uitkomst'
        Assert-True ($state.Enforced -and $state.Fired -eq $true -and $state.AgentLost -and $state.PostMortem) 'eerst gehandhaafd, daarna afgegaan, post-mortem gedaan'
        Assert-Equal 'state,activate,state,state,task,state,window,task,history,knob' ($sim.Parts -join ',') 'de start, dan het einde: taak, staat, venster, taak, de geschiedenis van Taakplanner en knob.log'
        Assert-True ($null -eq $state.Removal -and $null -ne $state.Canary -and $state.Probe.Kind -eq 'not-ready') 'de taak is niet weggehaald (ze ging af); de probe en de kanarie draaiden in het gehandhaafde venster'
        Assert-True ((@($state.Notes) -join ' | ').Contains('de herstelknop ging af tijdens de tests (de verbodsbasis staat weer in audit): dit werd geblokkeerd: msbuild.exe (4x, uitgever Microsoft Windows)')) 'de melding'
        Assert-True $run.Guard.Variant.Cleared 'de bewaker wacht niet meer'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('afgegaan: JA') -and $text.Contains('een eenmalige taak die is afgegaan') -and $text.Contains('POST-MORTEM:')) 'de sectie: afgegaan, de taak is niet weggehaald, de post-mortem'
    }

    Invoke-ImageTest -Name 'De variant, alleen de toegestane lijst (allow): het pakket heeft platform-signers.json, alleen de lijst wordt geactiveerd (en werkt direct), de verbodsbasis blijft in audit, en de sectie toont de tabellen per uitgever en per map' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Policies 'allow' -Option @{ Blocks = 'allow' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'gehandhaafd' $state.Outcome "de uitkomst (notities: $(@($state.Notes) -join ' | '))"
        Assert-Equal 'allow' $sim.BuildPolicies 'de bouwstap kreeg RiseVariantPolicies = allow'
        Assert-Equal 'allow' ($sim.Activations -join ',') 'alleen de toegestane lijst is geactiveerd'
        Assert-Equal ('C:\Windows\Temp\rise-variant\enforced\' + $allowPolicyFile) $sim.ActivatedPath 'CiTool kreeg het beleidsbestand van de lijst'
        Assert-True ($sim.AllowLoaded -eq 'enforced' -and $sim.Loaded -eq 'audit') 'de lijst is gehandhaafd, de verbodsbasis bleef audit'
        Assert-Equal 'state,activate,state,state,task,state,window,remove' ($sim.Parts -join ',') 'dezelfde volgorde als bij de verbodsbasis, met een activering'
        Assert-True ($state.After.AllowVersion -eq '2.0.0.1' -and $state.After.AllowAudit -eq $false -and $state.After.DenyVersion -eq '1.0.0.0' -and $state.After.DenyAudit -eq $true) 'de staat na de herstart: de lijst 2.0.0.1 zonder audit, de verbodsbasis nog 1.0.0.0 in audit'
        Assert-Equal 'appcontrol-deny-not-enforced' (@($state.Probe.Probe.reasons) -join ',') 'de probe: alleen de verbodsbasis is niet gehandhaafd'
        Assert-True ((Get-VariantBuiltRole -Build $state.Build) -join ',' -eq 'allow') 'de bouwstap maakte alleen het beleid allow'
        $package = $state.Package.Files | ForEach-Object { $_.Name }
        Assert-Equal 'RiseAppControlPolicy.psm1,platform-signers.json' ($package -join ',') 'het pakket: de generator en de ondertekenaars'
        Assert-True (@($state.BlockNames) -contains 'msbuild.exe' -and @($state.BlockNames) -contains 'wscript.exe') 'de namen uit de verbodslijst zijn ook zonder block-list.json in het pakket bekend (de lijst van de checkout)'

        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('experiment: de toegestane lijst is op de test-VM gehandhaafd')) 'de banner noemt de lijst'
        Assert-True ($text.Contains('| toegestane lijst | 2.0.0.0 (audit) | 2.0.0.1 | 2.0.0.2 |') -and $text.Contains('vm-agent,run-command')) "de tabel met het beleid en de onopgeloste platformonderdelen`n$text"
        Assert-True ($text.Contains('| Microsoft Corporation | 21 | 88 |') -and $text.Contains('Per uitgever') -and $text.Contains('Per map') -and $text.Contains('| \Packages\Plugins | 9 | 51 |')) "de tabellen per uitgever en per map`n$text"
        Assert-True ($text.Contains('(nog 2 uitgevers niet getoond: de uitvoer van Run Command is begrensd)')) 'het aantal niet getoonde uitgevers'
        Assert-True ($text.Contains('| waappagent.exe | 30 | n.v.t. (toegestane lijst) | Microsoft Corporation | 12 | services.exe |') -and -not $text.Contains('**nee (onverwacht)**')) 'een blokkade van de lijst staat niet in de verbodslijst en is daarom niet onverwacht'
        Assert-True ($text.Contains('Nog 21 geblokkeerde bestanden staan niet in deze tabel')) "de rest van de bestanden wordt geteld`n$text"
        Assert-True ($text.Contains('door de verbodsbasis 0 en door de toegestane lijst 39')) 'de blokkades per beleid'
        Assert-True ($text.Contains('in een gehandhaafde toegestane lijst hoort appcontrol-allow-not-enforced weg te zijn')) 'de verwachting van de probe voor de lijst'
        Assert-True ($text.Contains('NIET gemeten: of Run Command in het gehandhaafde venster FullLanguage of Constrained Language Mode draait')) 'wat niet gemeten is'
        Assert-True ((Get-AppControlVariantProblem -State $state).Contains('experiment: de toegestane lijst is op de test-VM gehandhaafd')) 'de test telt nooit als geslaagd, met de banner van de lijst'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de toegestane lijst was na de herstart gehandhaafd en de agent bleef bereikbaar')) 'de uitkomst in woorden'
    }

    Invoke-ImageTest -Name 'De variant, beide beleidsregels (both), scenario gehandhaafd: de verbodsbasis eerst, de lijst als laatste, elk met de eigen beleids-ID en controlesom; na de herstart zijn beide gehandhaafd' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Policies 'both' -Option @{ Blocks = 'both' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'gehandhaafd' $state.Outcome "de uitkomst (notities: $(@($state.Notes) -join ' | '))"
        Assert-Equal 'both' $sim.BuildPolicies 'de bouwstap kreeg RiseVariantPolicies = both'
        Assert-Equal 'deny,allow' ($sim.Activations -join ',') 'de verbodsbasis eerst, de lijst (die direct werkt) als laatste'
        Assert-Equal 'state,activate,activate,state,state,task,state,window,remove' ($sim.Parts -join ',') 'staat, twee activeringen, staat na de herstart, staat na de probe, taak, staat, venster en weghalen'
        Assert-True ($sim.Loaded -eq 'enforced' -and $sim.AllowLoaded -eq 'enforced') 'beide zijn gehandhaafd geladen'
        Assert-Equal 2 @($state.Activations).Count 'twee activeringen bewaard'
        Assert-True ($state.Enforced -and $state.Fired -eq $false -and $state.Removal.Removed) 'gehandhaafd, de knop niet afgegaan en weggehaald'
        Assert-Equal 0 @($state.Probe.Probe.reasons).Count 'de probe heeft geen enkele reden meer: beide beleidsregels zijn gehandhaafd'
        Assert-Equal 3 @($state.Package.Files).Count 'het pakket heeft de generator, de verbodslijst en de ondertekenaars'
        Assert-True (@($state.BlockNames) -contains 'msbuild.exe') 'de namen uit de verbodslijst zijn bekend'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('experiment: de verbodsbasis en de toegestane lijst is op de test-VM gehandhaafd')) 'de banner noemt beide'
        Assert-True ($text.Contains('| verbodsbasis | 1.0.0.0 (audit) | 1.0.0.1 | 1.0.0.2 |') -and $text.Contains('| toegestane lijst | 2.0.0.0 (audit) | 2.0.0.1 | 2.0.0.2 |')) 'een rij per beleid'
        Assert-True ($text.Contains('Activering met CiTool --update-policy (in deze volgorde): verbodsbasis: gelukt; toegestane lijst: gelukt')) "de activeringen in de sectie`n$text"
        Assert-True ($text.Contains('| msbuild.exe | 4 | ja (verwacht) |') -and $text.Contains('| waappagent.exe | 30 | n.v.t. (toegestane lijst) |')) 'een blokkade van de verbodsbasis wordt tegen de verbodslijst gelegd, die van de lijst niet'
        Assert-True ($text.Contains('door de verbodsbasis 4 en door de toegestane lijst 39')) 'de blokkades per beleid'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).StartsWith('de verbodsbasis en de toegestane lijst waren na de herstart gehandhaafd')) 'de uitkomst in woorden, meervoud'
    }

    Invoke-ImageTest -Name 'De variant, de toegestane lijst breekt de VM-agent voor het antwoord van de activering terug is: het antwoord is onzeker, de pipeline herstart toch, wacht op de herstelknop en leest de post-mortem met de uitgevers' -Action {
        $run = Invoke-Start -Scenario 'allow-lost' -Policies 'both' -Option @{ Blocks = 'both' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure "geen fout (fout: '$($run.Failure)')"
        Assert-Equal 'herstelknop-afgegaan' $state.Outcome "de uitkomst (notities: $(@($state.Notes) -join ' | '))"
        Assert-Equal 'deny,allow' ($sim.Activations -join ',') 'beide activeringen zijn gevraagd; het antwoord van de tweede kwam niet terug'
        Assert-Equal 'state,activate,activate,state,window,task,history,knob' ($sim.Parts -join ',') 'na de herstelknop: staat, venster, taak, de geschiedenis van Taakplanner en knob.log (post-mortem)'
        Assert-Equal 1 $sim.Restarts 'de pipeline herstartte toch'
        $notes = (@($state.Notes) -join ' | ')
        Assert-True ($notes.Contains('het antwoord van de activering van de toegestane lijst is niet binnengekomen')) "de notitie noemt het zoekgeraakte antwoord: $notes"
        Assert-True ($notes.Contains('met de herstelknop als vangnet')) 'de notitie noemt het vangnet'
        Assert-True ($state.Fired -eq $true -and $state.AgentLost -and $state.PostMortem -and -not $state.Enforced) 'afgegaan, agent verloren, post-mortem gedaan'
        Assert-Equal 'recovery,recovery' "$($sim.Loaded),$($sim.AllowLoaded)" 'beide beleidsregels hebben weer de herstelversie'
        Assert-True ($state.FiredEvidence.Contains('de verbodsbasis heeft weer de herstelversie 1.0.0.2 (auditkopie) en de toegestane lijst heeft weer de herstelversie 2.0.0.2 (auditkopie)')) "het bewijs noemt beide: $($state.FiredEvidence)"
        Assert-True ($notes.Contains('dit werd geblokkeerd: waappagent.exe (30x, uitgever Microsoft Corporation)') -and $notes.Contains('per uitgever: Microsoft Corporation (21 bestanden)')) "de melding noemt de bestanden en de uitgevers: $notes"
        Assert-True ($run.Guard.Variant.Cleared) 'de bewaker wacht niet meer'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('Activering met CiTool --update-policy (in deze volgorde): verbodsbasis: gelukt; toegestane lijst: het antwoord kwam niet binnen (onzeker)')) "de sectie: de tweede activering was onzeker`n$text"
        Assert-True ($text.Contains('POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe')) 'de POST-MORTEM-regel'
        Assert-True ((Get-AppControlVariantOutcomeText -State $state).Contains('zette de verbodsbasis en de toegestane lijst terug in audit')) 'de uitkomst in woorden: beide terug in audit'
    }

    Invoke-ImageTest -Name 'De variant, CiTool weigert de tweede activering (de lijst): een echte mislukking, geen herstart, de herstelknop wordt weggehaald en de notitie noemt welk beleid' -Action {
        $run = Invoke-Start -Scenario 'activate-fails' -Policies 'both' -Option @{ ActivateFailsFor = 'allow' } -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal 'activeren-mislukt' $state.Outcome 'de uitkomst'
        Assert-Equal 'deny,allow' ($sim.Activations -join ',') 'de verbodsbasis lukte, de lijst niet'
        Assert-Equal 'state,activate,activate,remove' ($sim.Parts -join ',') 'staat, twee activeringen, de knop weghalen'
        Assert-True ($sim.Restarts -eq 0 -and -not $sim.TaskRegistered -and $run.Guard.Variant.Cleared) 'geen herstart, de knop is weg en de bewaker wacht niet meer'
        Assert-True ((@($state.Notes) -join ' ').Contains('CiTool activeerde de gehandhaafde variant niet (toegestane lijst)')) 'de notitie noemt de toegestane lijst'
    }

    Invoke-ImageTest -Name 'De variant, bouwen mislukt omdat het beleid van het image niet actief is, of een rol zonder auditversie: de bouwstap meldt de reden en er wordt niets geactiveerd' -Action {
        $run = Invoke-Start -Scenario 'build-fails' -Policies 'allow' -Complete
        Assert-Equal 'bouwen-mislukt' $run.State.Outcome 'de uitkomst'
        Assert-Equal '' ($script:Sim.Parts -join ',') 'geen enkel controledeel draaide'
        Assert-Equal 'allow' $script:Sim.BuildPolicies 'ook hier vroeg de pipeline om de lijst'
    }

    Invoke-ImageTest -Name 'De variant, bouwen mislukt: er wordt niets geactiveerd, niet herstart en geen herstelknop gezet' -Action {
        $run = Invoke-Start -Scenario 'build-fails' -Complete
        $state = $run.State
        $sim = $script:Sim
        Assert-Equal '' $run.Failure 'geen fout'
        Assert-Equal 'bouwen-mislukt' $state.Outcome 'de uitkomst'
        Assert-Equal '' ($sim.Parts -join ',') 'geen enkel controledeel draaide'
        Assert-True ($sim.Restarts -eq 0 -and -not $sim.TaskRegistered -and $null -eq $run.Guard.Variant) 'geen herstart, geen taak, de bewaker kreeg geen herstelknop'
        Assert-True ($state.Build.Reason -eq 'deny-not-active' -and (@($state.Notes) -join ' ').Contains('de varianten zijn niet gebouwd en er is niets geactiveerd')) 'de reden en de notitie'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('Bouwstap op de VM: mislukt (deny-not-active)')) 'de sectie noemt de bouwstap'
        Assert-True ((Get-AppControlVariantProblem -State $state).Contains('telt niet mee')) 'de test telt ook dan niet als geslaagd'
    }

    Invoke-ImageTest -Name 'De variant, activeren mislukt of de staat is onleesbaar: de herstelknop wordt weggehaald en de VM wordt niet herstart' -Action {
        $run = Invoke-Start -Scenario 'activate-fails' -Complete
        Assert-Equal 'activeren-mislukt' $run.State.Outcome 'activeren mislukt'
        Assert-Equal 'state,activate,remove' ($script:Sim.Parts -join ',') 'staat, activeren, de knop weghalen'
        Assert-True ($script:Sim.Restarts -eq 0 -and -not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) 'geen herstart, de knop is weg en de bewaker wacht niet meer'
        Assert-True ((@($run.State.Notes) -join ' ').Contains('CiTool activeerde de gehandhaafde variant niet')) 'de notitie'

        $run = Invoke-Start -Scenario 'state-unreadable' -Complete
        Assert-Equal 'staat-onleesbaar' $run.State.Outcome 'de staat is onleesbaar'
        Assert-Equal 'state,remove' ($script:Sim.Parts -join ',') 'staat, de knop weghalen: er is niets geactiveerd'
        Assert-True ($script:Sim.Restarts -eq 0 -and -not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) 'geen herstart, de knop is weg'
    }

    Invoke-ImageTest -Name 'De variant, geladen maar niet gehandhaafd, of niet geladen: de uitkomst zegt het, de knop wordt weggehaald en er komt een waarschuwing' -Action {
        foreach ($case in @(@{ Scenario = 'not-enforced'; Outcome = 'niet-gehandhaafd'; Text = 'geladen maar de verbodsbasis is niet gehandhaafd' }, @{ Scenario = 'unchanged'; Outcome = 'niet-geladen'; Text = 'niet geladen na de herstart' })) {
            $run = Invoke-Start -Scenario $case.Scenario -Complete
            $state = $run.State
            Assert-Equal '' $run.Failure "$($case.Scenario): geen fout"
            Assert-Equal $case.Outcome $state.Outcome "$($case.Scenario): de uitkomst"
            Assert-True (-not $state.Enforced -and $state.PostMortem) "$($case.Scenario): niet gehandhaafd en de post-mortem is gelezen"
            Assert-Equal 'state,activate,state,window,task,history,knob,remove' ($script:Sim.Parts -join ',') "$($case.Scenario): de volgorde"
            Assert-True (-not $script:Sim.TaskRegistered -and $run.Guard.Variant.Cleared) "$($case.Scenario): de knop is weg en de bewaker wacht niet meer"
            Assert-True ((Get-AppControlVariantOutcomeText -State $state).Contains($case.Text)) "$($case.Scenario): de uitkomst in woorden"
            Assert-Equal 1 @(Get-AppControlVariantWarning -State $state).Count "$($case.Scenario): een waarschuwing"
        }
    }

    Invoke-ImageTest -Name 'De variant, te weinig tijd: de run heeft minder dan de knop plus 22 minuten, dus er gaat niets naar de VM; met genoeg tijd draait ze gewoon' -Action {
        $run = Invoke-Start -Scenario 'enforced' -DeadlineMinutes 80
        Assert-Equal 'overgeslagen-tijd' $run.State.Outcome 'overgeslagen'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm run-command' }).Count 'er ging geen Run Command naar de VM'
        Assert-True ((@($run.State.Notes) -join ' ').Contains('de run heeft nog 79 minuten en de variant heeft er minstens 82 nodig')) "de notitie: $(@($run.State.Notes) -join ' ')"
        Assert-True ($null -eq $run.Guard.Variant) 'de bewaker kreeg geen herstelknop'
        $enough = Invoke-Start -Scenario 'enforced' -DeadlineMinutes 200
        Assert-Equal 'gehandhaafd' $enough.State.Outcome 'met genoeg tijd draait de variant'
    }

    Invoke-ImageTest -Name 'De bewaker: met de herstelknop van de variant geeft hij na 10 minuten niet op maar wacht hij met de instance view tot het venster voorbij is; zonder de knop, of na het venster, geeft hij op' -Action {
        $probeText = 'C:\RISE\probe.ps1'
        $callProbe = { param($Session) Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory -ScriptText $probeText -Description 'probe' }

        # a) zonder knop: de agent is weg; na 11 minuten geeft de bewaker op.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        $first = & $callProbe $session
        Assert-True (-not $first.Success -and -not $first.Skipped) 'de eerste aanroep mislukt zonder dat de bewaker opgeeft'
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Skipped -and (Test-VmGuardGaveUp)) 'na 11 minuten zonder knop geeft de bewaker op'
        Assert-True ((Get-VmGuardGiveUpText).Contains('er liep geen veiligheidsnet') -and -not (Get-VmGuardGiveUpText).Contains('herstelknop')) 'de tekst noemt geen herstelknop'
        Exit-VmGuard

        # b) met de knop op 25 minuten: de agent komt terug na de herstart van de knop; de bewaker wacht en de aanroep slaagt.
        Reset-Sim -Scenario 'fired'
        $script:Sim.Dead = $true
        $script:Sim.TaskRegistered = $true
        $script:Sim.TaskFireUtc = $baseTime.AddMinutes(25)
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        $first = & $callProbe $session
        Assert-True (-not $first.Success -and -not $first.Skipped) 'de eerste aanroep mislukt'
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Success -and -not $guard.Reach.GaveUp) 'na 11 minuten wacht de bewaker door en de aanroep slaagt nadat de knop de agent herstelde'
        Assert-True ($guard.Reach.ExcusedSeconds -gt 600 -and $script:Sim.TaskRan) 'de wachttijd telt als verontschuldigd en de knop ging af'
        Exit-VmGuard

        # c) met de knop op 5 minuten (venster tot 17 minuten) en een knop die niets doet: na het venster geeft de bewaker op, en de tekst noemt de knop.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(5) -MarginMinutes 12
        $first = & $callProbe $session
        & $session.Sleep 660
        $second = & $callProbe $session
        Assert-True ($second.Skipped -and $guard.Reach.GaveUp) 'na het venster geeft de bewaker op'
        Assert-True ((Get-VmGuardGiveUpText).Contains('de herstelknop van de gehandhaafde variant') -and (Get-VmGuardGiveUpText).Contains('herstelde de agent niet')) 'de tekst noemt de herstelknop'
        Exit-VmGuard

        # d) een knop die is weggehaald of afgegaan (Cleared) houdt de bewaker niet meer tegen.
        Reset-Sim -Scenario 'dead'
        $script:Sim.Dead = $true
        $session = New-Session
        $guard = Enter-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        Clear-VmGuardVariant -Guard $guard
        [void] (& $callProbe $session)
        & $session.Sleep 660
        $again = & $callProbe $session
        Assert-True ($again.Skipped -and $guard.Reach.GaveUp) 'een weggehaalde knop wordt niet meer afgewacht'
        Exit-VmGuard
        Assert-True ($null -eq (Get-VmGuardPending -Guard $guard -Now $baseTime)) 'zonder knop en zonder net wacht de bewaker op niets'
        $guard2 = New-VmGuard -Session $session
        Set-VmGuardVariant -Guard $guard2 -RecoveryUtc $baseTime.AddMinutes(25) -MarginMinutes 12
        $pending = Get-VmGuardPending -Guard $guard2 -Now $baseTime
        Assert-True ($pending.What -eq 'de herstelknop van de gehandhaafde variant loopt' -and $pending.Until -eq $baseTime.AddMinutes(37)) 'de bewaker wacht op de herstelknop tot het einde van het venster'
    }

    Invoke-ImageTest -Name 'De launcher-helper (RiseLaunchHelper.exe in het image): de pipeline LEEST of hij er is en meldt grootte en SHA-256 (geen plaatshouder meer); een ontbrekende of onleesbare helper is een melding en geen reden om te stoppen (Add-Type werkte in run 52303837102 onder de lijst); alleen een haak kan de variant hier laten stoppen' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Complete
        $helper = $run.State.LaunchHelper
        Assert-True ($null -ne $helper -and $helper.Ran -and $helper.Ok -and $helper.Present -eq $true -and $helper.Detail.StartsWith('RiseLaunchHelper.exe staat in het image: C:\RISE\bin\RiseLaunchHelper.exe, 20480 bytes, SHA-256 ' + ('9f' * 32))) "de helper staat in het image: gelezen met de grootte en de SHA-256 ($($helper.Detail))"
        Assert-Equal 1 $script:Sim.HelperReads 'een Run Command voor de helper, voor het pakket en de bouw'
        Assert-Equal 'gehandhaafd' $run.State.Outcome 'de keten loopt gewoon door'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $run.State; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('- Launcher-helper (RiseLaunchHelper.exe: de stap launchhelper van de bouw van het image compileert hem met csc.exe') -and $text.Contains('LEEST voor de variant of hij er is): aanwezig in het image (RiseLaunchHelper.exe staat in het image') -and -not $text.Contains('plaatshouder') -and -not $text.Contains('niet gebouwd')) "de sectie noemt de helper van het image, geen plaatshouder`n$text"
        Assert-True ($text.Contains('Add-Type werkte in run 52303837102 onder de gehandhaafde lijst in een FullLanguage-script van het image') -and -not $text.Contains('nodig omdat Add-Type') -and $text.Contains('NIET gemeten: of de exe zelf onder een gehandhaafde lijst draait')) 'de sectie beweert niet dat Add-Type onder de lijst niet werkt (run 52303837102 liet het tegendeel zien) en zegt wat niet gemeten is'
        Assert-Equal 0 @($run.State.Notes | Where-Object { $_ -match 'launcher-helper' }).Count 'een aanwezige helper geeft geen notitie'

        $missing = Invoke-Start -Scenario 'enforced' -Policies 'allow' -Option @{ HelperMissing = $true } -Complete
        Assert-Equal 'gehandhaafd' $missing.State.Outcome 'een helper die ontbreekt terwijl de variant de toegestane lijst vraagt: de keten loopt door (de launcher gebruikt Add-Type)'
        Assert-True ($missing.State.LaunchHelper.Ran -and $missing.State.LaunchHelper.Ok -and $missing.State.LaunchHelper.Present -eq $false -and $missing.State.LaunchHelper.Detail.Contains('staat niet in dit image') -and $missing.State.LaunchHelper.Detail.Contains('gebruikt dan Add-Type')) 'de uitkomst van de lezing: niet aanwezig, met de reden'
        Assert-True (@($missing.State.Notes | Where-Object { $_.StartsWith('de launcher-helper: RiseLaunchHelper.exe staat niet in dit image') }).Count -eq 1) 'een notitie'
        $missingText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $missing.State; Acceptance = $null })) -join "`n")
        Assert-True ($missingText.Contains('ONTBREEKT in het image') -and $missingText.Contains('een versie van voor die stap') -and $missingText.Contains('geen reden om te stoppen')) 'de sectie: ontbreekt, en dat is geen reden om te stoppen'
        $unread = Invoke-Start -Scenario 'enforced' -Policies 'both' -Option @{ HelperFails = $true } -Complete
        Assert-True ($unread.State.Outcome -eq 'gehandhaafd' -and -not $unread.State.LaunchHelper.Ran -and $unread.State.LaunchHelper.Ok -and $null -eq $unread.State.LaunchHelper.Present -and $unread.State.LaunchHelper.Detail.StartsWith('niet gelezen:')) 'een lezing die mislukt: een melding met de reden, de keten loopt door'
        $unreadText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $unread.State; Acceptance = $null })) -join "`n")
        Assert-True ($unreadText.Contains('LEEST voor de variant of hij er is): niet gelezen (niet gelezen:')) 'de sectie: niet gelezen'
        try {
            $script:VariantLaunchHelperHook = { param($Session, $State, $Settings) [pscustomobject]@{ Ran = $true; Ok = $false; Detail = 'csc.exe gaf afsluitcode 1' } }
            $failed = Invoke-Start -Scenario 'enforced' -Complete
            Assert-Equal 'launcher-helper-mislukt' $failed.State.Outcome 'een haak die mislukt'
            Assert-Equal '' ($script:Sim.Parts -join ',') 'er is geen enkel controledeel gedraaid'
            Assert-Equal 0 $script:Sim.HelperReads 'een haak vervangt de lezing van de helper'
            Assert-True ($script:Sim.Restarts -eq 0 -and $script:Sim.Chunks.Count -eq 0 -and -not $script:Sim.TaskRegistered -and $null -eq $failed.Guard.Variant) 'niets gebouwd, geen stuk gestuurd, geen herstelknop, niet herstart'
            Assert-True ((@($failed.State.Notes) -join ' ').Contains('de launcher-helper kon niet worden gebouwd: csc.exe gaf afsluitcode 1; er is niets geactiveerd')) 'de notitie'
            Assert-True ((Get-AppControlVariantOutcomeText -State $failed.State).StartsWith('niet geactiveerd: de launcher-helper kon niet worden gebouwd')) 'de uitkomst in woorden'
            $failedText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $failed.State; Acceptance = $null })) -join "`n")
            Assert-True ($failedText.Contains('Launcher-helper (RiseLaunchHelper.exe') -and $failedText.Contains('ONTBREEKT in het image (csc.exe gaf afsluitcode 1)')) 'de sectie: ONTBREEKT met de reden'

            $script:VariantLaunchHelperHook = { param($Session, $State, $Settings) [pscustomobject]@{ Ran = $true; Ok = $true; Detail = '' } }
            $built = Invoke-Start -Scenario 'enforced' -Complete
            Assert-Equal 'gehandhaafd' $built.State.Outcome 'een haak die slaagt: de keten gaat door'
            $builtText = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $built.State; Acceptance = $null })) -join "`n")
            Assert-True ($builtText.Contains('aanwezig in het image')) 'de sectie: aanwezig'
        }
        finally {
            $script:VariantLaunchHelperHook = $null
        }
    }

    Invoke-ImageTest -Name 'De variant met alleen de toegestane lijst terwijl de verbodsbasis van het image gehandhaafd is (run 52303837102): een blokkade van de verbodsbasis staat tegen block-list.json van de checkout (ja, verwacht) en alleen een naam die er niet in staat is onverwacht' -Action {
        $run = Invoke-Start -Scenario 'enforced' -Policies 'allow' -Option @{ Blocks = 'allow-deny' } -Complete
        $state = $run.State
        Assert-Equal 'gehandhaafd' $state.Outcome "de uitkomst (notities: $(@($state.Notes) -join ' | '))"
        Assert-True (@($state.BlockNames) -contains 'wscript.exe' -and -not (@($state.BlockNames) -contains 'nieuwetool.exe')) 'de namen komen uit de verbodslijst van de checkout, ook al stuurde het pakket alleen de toegestane lijst mee'
        $text = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $state; Acceptance = $null })) -join "`n")
        Assert-True ($text.Contains('| wscript.exe | 3 | ja (verwacht) |') -and $text.Contains('| nieuwetool.exe | 2 | **nee (onverwacht)** |')) "wscript staat in block-list.json (verwacht), nieuwetool niet (onverwacht)`n$text"
    }

    Invoke-ImageTest -Name 'De cyclus: met Experiments (mode test) en postBuild.appControlVariant draait de stap variant tussen het bewijs en de aanvalstest en variant-einde na de eindstand; de test telt nooit als geslaagd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-1'
        $cycle = $run.Cycle
        Assert-Equal '' $run.Error "geen fout van de teststap: $($run.Error)"
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-True ($null -ne $cycle.Variant -and $cycle.Variant.Outcome -eq 'gehandhaafd') "de variant draaide en was gehandhaafd (uitkomst: $($cycle.Variant.Outcome); notities: $(@($cycle.Variant.Notes) -join ' | '))"
        $steps = @($cycle.Steps | ForEach-Object { $_.Name })
        $iEvidence = [array]::IndexOf($steps, 'bewijs')
        $iVariant = [array]::IndexOf($steps, 'variant')
        $iAcceptance = [array]::IndexOf($steps, 'aanvalstest')
        $iEnd = [array]::IndexOf($steps, 'eindstand')
        $iFinish = [array]::IndexOf($steps, 'variant-einde')
        Assert-True ($iEvidence -ge 0 -and $iVariant -gt $iEvidence -and $iAcceptance -gt $iVariant -and $iEnd -gt $iAcceptance -and $iFinish -gt $iEnd) "de volgorde van de stappen: $($steps -join ', ')"
        Assert-True (-not $cycle.Passed -and -not $run.Hook.Passed) 'de test telt nooit als geslaagd'
        Assert-Equal 1 @($cycle.Problems | Where-Object { $_.StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee') }).Count 'het bezwaar staat in de problemen'
        Assert-True ($cycle.Deleted -and $run.Sim.Deleted -ge 1) 'de VM is verwijderd'
        Assert-Equal 'state,activate,state,state,task,state,window,remove' ($run.Sim.Parts -join ',') 'de delen van de variant op de VM'
        Assert-True ($run.Section.Contains('#### Test-VM 1') -and $run.Section.Contains('- Uitkomst: de verbodsbasis was na de herstart gehandhaafd')) "de sectie: $($run.Section)"
        Assert-True ($run.Section.Contains('voorbereiding ok; geblokkeerd 4, toegestaan 1, afwezig 1, niet te beoordelen 0')) 'de aanvalstest van deze VM staat in de sectie'
        Assert-True ($run.Lines.Contains("Gehandhaafde variant (experiment, de verbodsbasis op de test-VM): de verbodsbasis was na de herstart gehandhaafd")) "de regel van de VM: $($run.Lines)"
        Assert-True ($run.Output.Contains('De gehandhaafde variant (verbodsbasis) is op de test-VM geactiveerd')) 'de uitvoer meldt de activering'
    }

    Invoke-ImageTest -Name 'De cyclus: zonder Experiments (mode build of check) of zonder de sleutel draait de variant niet en raakt ze de VM niet' -Action {
        foreach ($case in @(@{ Name = 'cycle-2a'; Experiments = $false; WithVariant = $true }, @{ Name = 'cycle-2b'; Experiments = $true; WithVariant = $false })) {
            $run = Invoke-VariantCycle -Name $case.Name -Experiments $case.Experiments -WithVariant $case.WithVariant
            Assert-True ($null -eq $run.Cycle.Variant) "$($case.Name): geen variant"
            Assert-Equal 0 @($run.Sim.Parts).Count "$($case.Name): geen controledeel op de VM"
            Assert-Equal 0 @($run.Hook.VariantLines).Count "$($case.Name): geen sectie"
            Assert-True (-not (@($run.Cycle.Steps | ForEach-Object { $_.Name }) -contains 'variant')) "$($case.Name): geen stap variant"
            Assert-Equal 0 @($run.Cycle.Problems | Where-Object { $_ -match 'appControlVariant' }).Count "$($case.Name): geen bezwaar van de variant"
            Assert-Equal 0 $run.Sim.Chunks.Count "$($case.Name): geen stuk naar de VM"
        }
    }

    Invoke-ImageTest -Name 'De cyclus: in de modus enforced van het image wordt de variant overgeslagen met een waarschuwing' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-3' -AppControlMode 'enforced'
        Assert-True ($null -eq $run.Cycle.Variant) 'geen variant'
        Assert-Equal 0 @($run.Sim.Parts).Count 'geen controledeel op de VM'
        Assert-Equal 1 @($run.Cycle.Warnings | Where-Object { $_.Contains('werkt alleen als appControl.mode audit is') }).Count 'de waarschuwing'
    }

    Invoke-ImageTest -Name 'De cyclus: is de verbodsbasis van het image al gehandhaafd (appControl.denyBase enforced, een gemengde ronde), dan is er geen auditversie om te vervangen en wordt de variant overgeslagen met een waarschuwing' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-3b' -DenyBase 'enforced'
        Assert-True ($null -eq $run.Cycle.Variant) 'geen variant'
        Assert-Equal 0 @($run.Sim.Parts).Count 'geen controledeel op de VM'
        Assert-Equal 1 @($run.Cycle.Warnings | Where-Object { $_.Contains('de verbodsbasis van het image is al gehandhaafd') }).Count 'de waarschuwing'
    }

    Invoke-ImageTest -Name 'De cyclus: beide beleidsregels gevraagd op een image waarvan de verbodsbasis al gehandhaafd is (een gemengde bouw): alleen de lijst wordt vervangen, met een waarschuwing voor de verbodsbasis' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-3c' -DenyBase 'enforced' -VariantDeny 'enforced' -VariantAllow 'enforced' -Option @{ Blocks = 'allow' }
        $cycle = $run.Cycle
        Assert-Equal '' $run.Error "geen fout van de teststap: $($run.Error)"
        Assert-True ($null -ne $cycle.Variant -and $cycle.Variant.Policies -eq 'allow') "alleen de lijst blijft over (beleidsregels: $($cycle.Variant.Policies))"
        Assert-Equal 'allow' $run.Sim.BuildPolicies 'de bouwstap kreeg alleen de lijst'
        Assert-Equal 'allow' ($run.Sim.Activations -join ',') 'alleen de lijst is geactiveerd'
        Assert-Equal 1 @($cycle.Warnings | Where-Object { $_.Contains('de verbodsbasis van het image is al gehandhaafd') }).Count 'de waarschuwing voor de verbodsbasis'
        Assert-True (-not $cycle.Passed) 'de test telt nooit als geslaagd'
        Assert-Equal 1 @($cycle.Problems | Where-Object { $_.StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee: experiment: de toegestane lijst is op de test-VM gehandhaafd') }).Count 'het bezwaar noemt de lijst'
    }

    Invoke-ImageTest -Name 'De cyclus: met beide beleidsregels op enforced in de configuratie draait de variant met beide, de regel van de VM en het bezwaar noemen beide, en de sectie staat in de samenvatting' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-6' -VariantDeny 'enforced' -VariantAllow 'enforced' -Option @{ Blocks = 'both' }
        $cycle = $run.Cycle
        Assert-Equal '' $run.Error "geen fout van de teststap: $($run.Error)"
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-True ($null -ne $cycle.Variant -and $cycle.Variant.Policies -eq 'both' -and $cycle.Variant.Outcome -eq 'gehandhaafd') "beide gehandhaafd (uitkomst: $($cycle.Variant.Outcome); notities: $(@($cycle.Variant.Notes) -join ' | '))"
        Assert-Equal 'both' $run.Sim.BuildPolicies 'de bouwstap kreeg beide'
        Assert-Equal 'deny,allow' ($run.Sim.Activations -join ',') 'de verbodsbasis eerst, de lijst als laatste'
        Assert-True (-not $cycle.Passed) 'de test telt nooit als geslaagd'
        Assert-Equal 1 @($cycle.Problems | Where-Object { $_.StartsWith('postBuild.appControlVariant staat aan, dus de test telt niet mee: experiment: de verbodsbasis en de toegestane lijst is op de test-VM gehandhaafd') }).Count 'het bezwaar noemt beide'
        Assert-True ($run.Lines.Contains('Gehandhaafde variant (experiment, de verbodsbasis en de toegestane lijst op de test-VM): de verbodsbasis en de toegestane lijst waren na de herstart gehandhaafd')) "de regel van de VM: $($run.Lines)"
        Assert-True ($run.Section.Contains('| toegestane lijst | 2.0.0.0 (audit) | 2.0.0.1 | 2.0.0.2 |') -and $run.Section.Contains('| Microsoft Corporation | 21 | 88 |')) 'de sectie heeft de tabellen van de lijst'
    }

    Invoke-ImageTest -Name 'De cyclus: een gehandhaafde ronde die de VM-agent breekt zonder herstel geeft een fout van de VM, de sectie meldt het en de VM wordt toch verwijderd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-4' -Scenario 'dead'
        $cycle = $run.Cycle
        Assert-True ($cycle.Failure.Contains('De gehandhaafde ronde brak de VM-agent')) "de fout: $($cycle.Failure)"
        Assert-True (-not $cycle.Passed -and $cycle.Stage -eq 'variant') "niet geslaagd, in de stap variant (stap: $($cycle.Stage))"
        Assert-Equal 'agent-dood-niet-hersteld' $cycle.Variant.Outcome 'de uitkomst van de variant'
        Assert-True ($cycle.Deleted -and $run.Sim.Deleted -ge 1) 'de VM is toch verwijderd'
        Assert-True ($run.Section.Contains('- Uitkomst: de gehandhaafde ronde brak de VM-agent en de herstelknop herstelde hem niet')) "de sectie noemt de uitkomst: $($run.Section)"
        Assert-Equal 0 $cycle.Reach.TotalFailures 'geen enkele Run Command mislukte: de pipeline wachtte met de instance view'
        Assert-True ($cycle.Reach.GaveUp -eq $false) 'de bewaker gaf niet op in het venster van de herstelknop'
    }

    Invoke-ImageTest -Name 'De cyclus: een herstelknop die tijdens de herstart afgaat, geeft een VM die weer in audit staat: de post-mortem staat in de sectie, de aanvalstest draait en de test telt niet als geslaagd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-5' -Scenario 'fired' -Option @{ Blocks = 'agent' }
        $cycle = $run.Cycle
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-Equal 'herstelknop-afgegaan' $cycle.Variant.Outcome 'de uitkomst van de variant'
        Assert-True (-not $cycle.Passed -and $null -ne $cycle.Acceptance) 'de aanvalstest draaide daarna toch (in de auditstand na het herstel) en de test telt niet mee'
        Assert-Equal 1 @($cycle.Warnings | Where-Object { $_.Contains('niet (blijvend) gehandhaafd') }).Count 'de waarschuwing: de aanvalstest draaide niet in een gehandhaafde ronde'
        Assert-True ($run.Section.Contains('POST-MORTEM: de gehandhaafde ronde brak de VM-agent: dit werd geblokkeerd: waappagent.exe')) "de post-mortem staat in de sectie: $($run.Section)"
        Assert-True ($run.Section.Contains('De variant was niet (meer) gehandhaafd: dit is niet de gehandhaafde ronde.')) 'de aanvalstest in de sectie zegt dat dit niet de gehandhaafde ronde is'
    }

    Invoke-ImageTest -Name 'De geschiedenis van Taakplanner: de afsluitcodes, de tijden en de acties uit het deel history; in de post-mortem van een herstelknop die afging staat ze in de sectie, en een logboek dat uit staat of niet te lezen is, staat als NIET gemeten' -Action {
        Assert-Equal '0' (Format-VariantResultCode -Code '0') 'afsluitcode 0'
        Assert-Equal '2147942405 (0x80070005)' (Format-VariantResultCode -Code '2147942405') 'een HRESULT zonder teken ook als hexadecimaal'
        Assert-True ((Format-VariantResultCode -Code '-') -eq 'niet gemeld' -and (Format-VariantResultCode -Code '') -eq 'niet gemeld' -and (Format-VariantResultCode -Code 'abc') -eq 'niet gemeld') 'een streepje, niets of tekst is niet gemeld'
        Assert-Equal '2026-12-25T11:00:14Z' (ConvertTo-VariantFieldText -Value ('{"t":"2026-12-25T11:00:14Z"}' | ConvertFrom-Json).t) 'een tijd uit JSON (PowerShell 7 maakt er een DateTime van) staat weer in de vorm van het VM-script, ook als hij als DateTime binnenkomt'
        Assert-True ((ConvertTo-VariantFieldText -Value '2026-12-25T11:00:14Z') -eq '2026-12-25T11:00:14Z' -and (ConvertTo-VariantFieldText -Value $null) -eq '' -and (ConvertTo-VariantFieldText -Value 7) -eq '7') 'een tekst blijft zoals hij is, niets is een lege tekst en een getal wordt tekst'
        Assert-True ((Get-VariantHistoryText -History $null).Contains('NIET gelezen')) 'zonder geschiedenis: NIET gelezen'

        $run = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent' } -Complete
        $history = $run.State.History
        Assert-True ($null -ne $history -and $history.Ok -and $history.Enabled -eq $true -and $history.Count -eq 5 -and $history.ActionsStarted -eq 2 -and $history.ActionsDone -eq 2 -and $history.ActionFailures -eq 0) 'de geschiedenis is gelezen: aan, 5 gebeurtenissen, 2 acties klaar'
        Assert-True (($history.CiExits -join ',') -eq '0' -and $history.RebootExit -eq '0' -and $history.Started -is [datetime]) 'de afsluitcodes van CiTool en van de herstart, en wanneer de taak begon'
        Assert-Equal '100,200,201,200,201' (@($history.Events | ForEach-Object { $_.Id }) -join ',') 'de gebeurtenissen op volgorde'
        Assert-True ($history.Events[2].Action -eq 'CiTool.exe' -and $history.Events[2].Code -eq '0' -and $history.Events[2].Time -is [datetime]) 'een gebeurtenis: programma, code en tijd'
        $text = Get-VariantHistoryText -History $history
        Assert-True ($text.Contains('de taak begon om ') -and $text.Contains('actie CiTool.exe om ') -and $text.Contains('klaar met afsluitcode 0') -and $text.Contains('actie shutdown.exe')) "de zin: $text"
        $section = (@(Get-AppControlVariantSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'rise_exam_primary'; Variant = $run.State; Acceptance = $null })) -join "`n")
        Assert-True ($section.Contains('- Geschiedenis van de herstelknop volgens Taakplanner (Microsoft-Windows-TaskScheduler/Operational, door de bouwstap aangezet): de taak begon om ')) "de sectie noemt de geschiedenis`n$section"

        $off = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent'; HistoryOff = $true } -Complete
        Assert-True ($off.State.History.Enabled -eq $false -and (Get-VariantHistoryText -History $off.State.History).Contains('stond NIET aan')) 'een logboek dat uit staat: de zin zegt dat Windows niets vastlegde'
        $broken = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent'; HistoryFails = $true } -Complete
        Assert-True (-not $broken.State.History.Ok -and $null -eq $broken.State.History.Enabled -and (Get-VariantHistoryText -History $broken.State.History).Contains('NIET gelezen')) 'een deel dat niet antwoordt: NIET gelezen'
        $failing = Invoke-Start -Scenario 'fired' -Option @{ Blocks = 'agent'; CiExit = '2147942405' } -Complete
        Assert-True ((Get-VariantHistoryText -History $failing.State.History).Contains('klaar met afsluitcode 2147942405 (0x80070005)')) 'een afsluitcode van CiTool die een fout is, staat er zoals Windows hem gaf'
        $plain = Invoke-Start -Scenario 'enforced' -Complete
        Assert-True ($null -eq $plain.State.History) 'een gewone, goede ronde leest de geschiedenis niet (de knop ging niet af): er verandert niets'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop: de knop (4 minuten, dezelfde taak) gaat af zonder gehandhaafd beleid, de VM herstart en komt terug en de herstelversie is actief: afgegaan, afsluitcodes, terug en versie staan in de feiten, de zin, de vergelijking en de sectie' -Action {
        $run = Invoke-Proof -Scenario 'proof'
        $e = $run.Experiment
        $sim = $script:Sim
        Assert-True ($e.Ok -and -not $e.Skipped -and $e.Detail -eq '') "de proef liep (reden: $($e.Detail))"
        Assert-Equal 'deny' $e.Role 'de verbodsbasis staat in audit: die wordt gebruikt'
        Assert-Equal 'deny' $sim.BuildPolicies 'de bouwstap kreeg alleen de verbodsbasis'
        Assert-Equal 4 $sim.MinutesAsked 'de herstelknop kreeg 4 minuten'
        Assert-Equal 0 $sim.Activations.Count 'er is niets geactiveerd: de gehandhaafde variant die het script ook maakt, wordt nooit geladen'
        Assert-Equal 0 $sim.Restarts 'de pipeline herstartte de VM niet: dat deed de knop'
        Assert-True ($sim.TaskRan -and $sim.Loaded -eq 'recovery') 'de nep-knop ging af en laadde de auditkopie'
        Assert-Equal 'task,history,knob' (@($sim.Parts)[-3..-1] -join ',') 'als laatste: de taak, de geschiedenis van Taakplanner en knob.log van de waarnemer'
        Assert-True ($sim.Parts[0] -eq 'state' -and $sim.Parts -notcontains 'activate' -and $sim.Parts -notcontains 'window' -and $sim.Parts -notcontains 'remove') 'eerst de staat; nooit activeren, het venster lezen of de knop weghalen'
        Assert-True ($run.Guard.Variant.Cleared) 'de bewaker wacht niet meer'
        Assert-Equal 4 ([int] ($e.FireUtc - $e.PlacedUtc).TotalMinutes) 'de knop gaat 4 minuten na het plaatsen af'
        Assert-True ($e.HistoryOnAtBuild -eq $true) 'het bouwscript meldde dat de geschiedenis van Taakplanner aan stond'
        $d = $e.Data
        Assert-True ($d.Fired -eq $true -and $d.Back -and $d.Reachable -and $d.BootAdvanced) 'afgegaan, de VM kwam terug en de opstarttijd is veranderd'
        Assert-True (($d.CiExits -join ',') -eq '0' -and $d.RebootExit -eq '0' -and $d.ActionsStarted -eq 2) 'de afsluitcodes van CiTool en van de herstart uit de geschiedenis'
        Assert-True ($d.VersionBefore -eq '1.0.0.0' -and $d.VersionRecovery -eq '1.0.0.2' -and $d.VersionAfter -eq '1.0.0.2' -and $d.AuditAfter -eq $true) 'de versie voor, die van de herstelkopie en die na het herstel (audit)'
        Assert-True ($d.FiredEvidence.Contains('Taakplanner legde vast dat de taak begon om ') -and $d.FiredEvidence.Contains('de taak heeft een laatste uitvoering om ') -and $d.FiredEvidence.Contains('de herstelversie van het beleid is actief')) "het bewijs van afgegaan, met de tijden (die als DateTime uit de JSON komen): $($d.FiredEvidence)"
        Assert-Equal 'applied' (Get-ButtonProofEffect -Data $d -Experiment $e) 'het effect: applied'
        $outcome = Get-ButtonProofOutcome -Effect 'applied' -Data $d -Experiment $e
        Assert-True ($outcome.StartsWith('uitgevoerd in ') -and $outcome.Contains('de knop ging af (Taakplanner legde vast') -and $outcome.Contains('CiTool gaf afsluitcode 0') -and $outcome.Contains('de VM kwam terug') -and $outcome.Contains('na het herstel is versie 1.0.0.2 van de verbodsbasis actief (de herstelkopie heeft versie 1.0.0.2: gelijk)')) "de uitkomst: $outcome"
        $compare = Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $e })
        Assert-Equal 'match,match,match,match' (@($compare.Checks) -join ',') 'alle vier de controles komen overeen'
        Assert-True ($compare.Verdict.StartsWith('de herstelknop werkte in deze proef: ze ging af, CiTool gaf afsluitcode 0') -and $compare.Verdict.Contains('is NIET gemeten')) "het oordeel: $($compare.Verdict)"
        $lines = @(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $e }) -Experiment $e)
        $section = $lines -join "`n"
        Assert-True ($section.Contains('| Stap | Wat de proef deed of las |') -and $section.Contains('| Plaatsing | de bouwstap maakte op de VM een herstelkopie van de verbodsbasis (versie 1.0.0.0, auditkopie met versie 1.0.0.2) en plaatste twee eenmalige taken (SYSTEM) om ')) "de plaatsing`n$section"
        Assert-True ($section.Contains('RISE-Variant-Restart (shutdown /r /f /t 120: de herstart is gepland 120 seconden later en wacht niet op CiTool); dezelfde taken als in een gehandhaafde ronde, zonder gehandhaafd beleid |') -and $section.Contains('| Instrumenten | de waarnemer RISE-Variant-Observer (30 seconden voor het tijdstip van de knop, schrijft elke 10 seconden in knob.log) stond bij het plaatsen aan; de geschiedenis van Taakplanner stond bij het plaatsen aan |')) 'de taken zijn die van de variant: de herstart is een eigen taak, de waarnemer en de geschiedenis stonden aan'
        Assert-True ($section.Contains('| Herstart | JA: Windows is opnieuw opgestart (opgestart om ') -and $section.Contains('de taak RISE-Variant-Restart ging af |')) "de herstart`n$section"
        Assert-True ($section.Contains('| De waarnemer (knob.log) | de waarnemer schreef 3 peilingen') -and $section.Contains('CiTool.exe was weg bij de peiling van ') -and $section.Contains('ze keerde zelf terug') -and $section.Contains('de herstelversie werd voor het eerst gezien om ') -and $section.Contains('POLL citool=1 deny=1.0.0.0/a/True lijst-duur=1s')) "de waarnemer: de peilingen, CiTool en de herstelversie, met de ruwe regels in een blok`n$section"
        Assert-True ($d.Restart -eq 'restarted' -and $d.CiToolReturned -eq $true -and $d.Knob.Read -and $d.Knob.Polls -eq 3 -and $null -ne $d.Knob.RecoveryUtc -and $d.Knob.RecoveryOffset -eq 11 -and $d.Knob.CiToolOffset -eq 1 -and $d.Knob.CiToolReturned -eq $true) "de feiten: herstart, CiTool terug, en de peilingen van de waarnemer ten opzichte van het tijdstip van de knop (CiTool +1 s, de herstelversie +11 s)"
        Assert-True ($section.Contains('| Afgegaan | JA: Taakplanner legde vast dat de taak begon om ') -and $section.Contains('| De VM terug | ja: de agent antwoordde weer ') -and $section.Contains('| Staat na | de verbodsbasis: versie 1.0.0.2, audit, geladen True; verwacht de herstelversie 1.0.0.2: ja |')) "afgegaan, de VM terug en de staat na`n$section"
        Assert-True ($section.Contains('afsluitcode van CiTool: 0') -and $section.Contains('actie shutdown.exe om ') -and $section.Contains('GEBEURTENIS ') -and $section.Contains('- NIET gemeten: of de knop onder een gehandhaafd beleid werkt')) 'de acties, de ruwe regels en wat niet gemeten is'
        Assert-True ($section -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' -and $section -notmatch '\|\s*\|\s*\|') 'geen ID in de sectie en geen lege cel'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop: staat de verbodsbasis al gehandhaafd, dan gebruikt de proef de toegestane lijst; staat geen enkel beleid in audit, dan is er niets te bouwen en staat dat als reden' -Action {
        $run = Invoke-Proof -Scenario 'proof-allow'
        $e = $run.Experiment
        Assert-True ($e.Ok -and $e.Role -eq 'allow' -and $script:Sim.BuildPolicies -eq 'allow') "de lijst is gebruikt (reden: $($e.Detail))"
        Assert-True ($e.Data.VersionBefore -eq '2.0.0.0' -and $e.Data.VersionRecovery -eq '2.0.0.2' -and $e.Data.VersionAfter -eq '2.0.0.2' -and $e.Data.RoleName -eq 'de toegestane lijst') 'de versies van de lijst'
        Assert-Equal 'applied' (Get-ButtonProofEffect -Data $e.Data -Experiment $e) 'ook met de lijst: applied'
        $none = Invoke-Proof -Scenario 'proof-none'
        Assert-True (-not $none.Experiment.Ok -and $none.Experiment.Detail.StartsWith('geen van de beleidsregels van het image staat in audit volgens CiTool') -and $script:Sim.MinutesAsked -eq 0 -and $null -eq $none.Guard.Variant) "geen auditbeleid: niets gebouwd, de bewaker kreeg geen knop (reden: $($none.Experiment.Detail))"
        Assert-Equal 'deny' (Get-ButtonProofRole -State ([pscustomobject]@{ DenyAudit = $true; AllowAudit = $true })) 'beide in audit: de verbodsbasis'
        Assert-Equal 'allow' (Get-ButtonProofRole -State ([pscustomobject]@{ DenyAudit = $false; AllowAudit = $true })) 'alleen de lijst in audit'
        Assert-Equal '' (Get-ButtonProofRole -State ([pscustomobject]@{ DenyAudit = $false; AllowAudit = $null })) 'een lijst die niet te lezen is, telt niet als audit'
        Assert-Equal '' (Get-ButtonProofRole -State $null) 'geen staat, geen beleid'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop, wat misgaat: CiTool dat een fout geeft (DEELS), een VM die niet terugkomt (afgegaan: niet te zeggen), een knop die nooit afgaat, een logboek van Taakplanner dat uit staat en een bouwstap die mislukt' -Action {
        $fails = Invoke-Proof -Scenario 'proof-ci-fails' -Option @{ CiExit = '5' }
        $d = $fails.Experiment.Data
        Assert-True ($fails.Experiment.Ok -and $d.Fired -eq $true -and $d.Back -and ($d.CiExits -join ',') -eq '5' -and $d.VersionAfter -eq '1.0.0.0') 'CiTool gaf afsluitcode 5: de VM herstartte maar het beleid is niet bijgewerkt'
        Assert-Equal 'partial' (Get-ButtonProofEffect -Data $d -Experiment $fails.Experiment) 'DEELS'
        $compare = Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $fails.Experiment })
        Assert-Equal 'match,contradict,match,contradict' (@($compare.Checks) -join ',') 'afgegaan en terug kloppen, CiTool en de versie niet'
        Assert-True ($compare.Verdict.Contains('werkte in deze proef maar DEELS')) 'het oordeel: DEELS'
        Assert-True ((Get-ButtonProofOutcome -Effect 'partial' -Data $d -Experiment $fails.Experiment).StartsWith('DEELS: ')) 'de uitkomst begint met DEELS'

        $dead = Invoke-Proof -Scenario 'proof-dead'
        $e = $dead.Experiment
        Assert-True ($e.Ok -and -not $e.Data.Back -and $null -eq $e.Data.Fired -and -not $e.Data.Reachable -and $null -eq $e.History -and $null -eq $e.Task -and $e.Data.WaitReason -eq 'grace') "de VM komt niet terug: afgegaan is niet te zeggen en er is niets gelezen (reden van het wachten: $($e.Data.WaitReason))"
        Assert-Equal 'failed' (Get-ButtonProofEffect -Data $e.Data -Experiment $e) 'MISLUKT'
        $outcome = Get-ButtonProofOutcome -Effect 'failed' -Data $e.Data -Experiment $e
        Assert-True ($outcome.StartsWith('MISLUKT: of de knop afging is niet te zeggen (de VM was niet te lezen)') -and $outcome.Contains('de VM kwam NIET terug binnen het venster (grace)') -and $outcome.Contains('de afsluitcode van CiTool is NIET gemeten')) "de uitkomst: $outcome"
        $deadSection = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $e }) -Experiment $e) -join "`n")
        Assert-True ($deadSection.Contains('| Afgegaan | niet te zeggen |') -and $deadSection.Contains('| De VM terug | NEE: de agent antwoordde niet meer binnen het venster (tot ') -and $deadSection.Contains('| Staat na | NIET gemeten: de staat van de beleidsregels na het herstel is niet gelezen |')) "de sectie zegt wat niet te lezen was`n$deadSection"
        Assert-True ($dead.Guard.Variant.Cleared) 'de bewaker wacht niet meer'
        Assert-Equal 'unknown,unknown,contradict,unknown' (@((Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $e })).Checks) -join ',') 'alleen dat de VM niet terugkwam is vast te stellen'

        $never = Invoke-Proof -Scenario 'proof-no-fire'
        $n = $never.Experiment.Data
        Assert-True ($never.Experiment.Ok -and $n.Fired -eq $false -and -not $n.Back -and $n.Reachable -and $n.FiredEvidence -eq 'de taak bestaat en heeft nooit gelopen') "de knop ging nooit af en de VM draaide door (bewijs: $($n.FiredEvidence))"
        Assert-True ((Get-ButtonProofOutcome -Effect 'failed' -Data $n -Experiment $never.Experiment).StartsWith('MISLUKT: de knop ging NIET af (de taak bestaat en heeft nooit gelopen)')) 'de uitkomst noemt dat de knop niet afging'
        Assert-Equal 'failed' (Get-ButtonProofEffect -Data $n -Experiment $never.Experiment) 'MISLUKT'

        $off = Invoke-Proof -Scenario 'proof' -Option @{ HistoryOff = $true }
        $o = $off.Experiment.Data
        Assert-True ($off.Experiment.Ok -and $o.Fired -eq $true -and $o.HistoryEnabled -eq $false -and $o.CiExits.Count -eq 0 -and $o.VersionAfter -eq '1.0.0.2') 'zonder de geschiedenis: afgegaan volgt uit de taak en de versie, de afsluitcode van CiTool is NIET gemeten'
        Assert-True ((Get-ButtonProofOutcome -Effect 'applied' -Data $o -Experiment $off.Experiment).Contains('de afsluitcode van CiTool is NIET gemeten (de geschiedenis van Taakplanner gaf er geen)')) 'de uitkomst zegt dat de afsluitcode niet gemeten is'
        Assert-True ((Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $off.Experiment })).Checks[1] -eq 'unknown') 'de controle van CiTool is dan niet vast te stellen'
        Assert-True ((Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $off.Experiment }) -Experiment $off.Experiment | Where-Object { $_.StartsWith('| Acties volgens Taakplanner |') }) -match 'stond NIET aan') 'de sectie zegt dat de geschiedenis niet aan stond'

        $buildFails = Invoke-Proof -Scenario 'build-fails'
        Assert-True (-not $buildFails.Experiment.Ok -and $buildFails.Experiment.Detail.StartsWith('de herstelknop is niet geplaatst: ') -and $null -eq $buildFails.Guard.Variant -and $null -eq $buildFails.Experiment.Data) 'een bouwstap die mislukt: geen knop, de bewaker kreeg niets'
        $unreadable = Invoke-Proof -Scenario 'state-unreadable'
        Assert-True (-not $unreadable.Experiment.Ok -and $unreadable.Experiment.Detail.StartsWith('de staat van de beleidsregels voor de proef is niet te lezen') -and $script:Sim.MinutesAsked -eq 0) 'een staat die niet te lezen is: er is niets gebouwd'
        Assert-Equal 'MISLUKT' ((Get-ButtonProofOutcome -Effect 'failed' -Data $null -Experiment $null) -split ':')[0] 'zonder feiten staat er MISLUKT'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop, de herstart: een VM die antwoordt maar niet herstart (er kwam GEEN herstart, een eigen uitkomst naast een agent die niet antwoordt), CiTool dat niet terugkeert terwijl de herstart toch komt, en een knob.log die er niet is of niet te lezen is' -Action {
        $none = Invoke-Proof -Scenario 'proof-no-restart'
        $e = $none.Experiment
        $d = $e.Data
        Assert-True ($e.Ok -and $d.Fired -eq $true -and -not $d.Back -and $d.Reachable -and $d.Restart -eq 'no-restart' -and -not $d.BootAdvanced -and $d.WaitReason -eq 'no-restart' -and $d.BootAfter -eq $d.BootBefore) "de VM antwoordt maar Windows is niet opnieuw opgestart: de reden van het wachten is no-restart, niet grace ($($d.WaitReason))"
        Assert-True ($d.VersionAfter -eq '1.0.0.2' -and $d.RestartTaskRan -eq $false) 'de herstelversie is wel actief (CiTool werkte) en de taak voor de herstart is niet afgegaan'
        Assert-Equal 'failed' (Get-ButtonProofEffect -Data $d -Experiment $e) 'MISLUKT: er kwam geen herstart'
        $outcome = Get-ButtonProofOutcome -Effect 'failed' -Data $d -Experiment $e
        Assert-True ($outcome.StartsWith('MISLUKT: de knop ging af (') -and $outcome.Contains('er kwam GEEN herstart: de VM antwoordde wel (de agent was Ready) maar Windows is niet opnieuw opgestart (opgestart om ') -and -not $outcome.Contains('kwam NIET terug')) "de uitkomst noemt dat er geen herstart kwam, niet dat de VM niet terugkwam`n$outcome"
        $compare = Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $e })
        Assert-Equal 'match,match,contradict,match' (@($compare.Checks) -join ',') 'afgegaan, CiTool en de herstelversie kloppen; alleen de herstart niet'
        Assert-True ($compare.Verdict.StartsWith('de herstelknop werkte in deze proef NIET (er kwam GEEN herstart: de VM antwoordde wel maar Windows is niet opnieuw opgestart)') -and $compare.Measured.Contains('er kwam GEEN herstart (de VM antwoordde wel)')) "het oordeel`n$($compare.Verdict)"
        $section = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $e }) -Experiment $e) -join "`n")
        Assert-True ($section.Contains('| Herstart | NEE: er kwam GEEN herstart: de VM antwoordt wel (de agent is Ready) maar Windows is niet opnieuw opgestart (opgestart om ') -and $section.Contains('de taak RISE-Variant-Restart is niet afgegaan; dit is iets anders dan een agent die niet antwoordt |') -and $section.Contains('| De VM terug | NEE: er kwam GEEN herstart, dus de VM hoefde niet terug te komen: de agent antwoordde wel') -and -not $section.Contains('antwoordde niet meer binnen het venster')) "de sectie zegt 'er kwam geen herstart' als eigen uitkomst`n$section"
        Assert-True ($none.Guard.Variant.Cleared) 'de bewaker wacht niet meer'

        $dead = Invoke-Proof -Scenario 'proof-dead'
        $deadSection = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $dead.Experiment }) -Experiment $dead.Experiment) -join "`n")
        Assert-True ($dead.Experiment.Data.Restart -eq 'unreachable' -and $deadSection.Contains('| Herstart | niet te zeggen: de agent antwoordde niet meer binnen het venster') -and $deadSection.Contains('| De waarnemer (knob.log) | knob.log is NIET gelezen')) "een agent die niet antwoordt is iets anders dan geen herstart: de herstart is niet te zeggen`n$deadSection"

        $hangs = Invoke-Proof -Scenario 'proof-ci-hangs'
        $h = $hangs.Experiment.Data
        Assert-True ($h.Restart -eq 'restarted' -and $h.Back -and $h.CiExits.Count -eq 0 -and $h.CiToolReturned -eq $false -and $h.Knob.CiToolReturned -eq $false -and $h.VersionAfter -eq '1.0.0.2' -and $h.RestartTaskRan -eq $true) 'CiTool keerde niet terug (geen afsluitcode, de waarnemer zag haar tot de laatste peiling) maar de herstart kwam en de herstelversie is actief'
        Assert-Equal 'applied' (Get-ButtonProofEffect -Data $h -Experiment $hangs.Experiment) 'de knop werkte: de herstart wacht niet op CiTool'
        $hangOutcome = Get-ButtonProofOutcome -Effect 'applied' -Data $h -Experiment $hangs.Experiment
        Assert-True ($hangOutcome.Contains('de afsluitcode van CiTool is NIET gemeten (de geschiedenis van Taakplanner gaf er geen); volgens de waarnemer keerde CiTool NIET terug voor de herstart') -and $hangOutcome.Contains('de VM kwam terug')) "de uitkomst`n$hangOutcome"
        $hangCompare = Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $hangs.Experiment })
        Assert-Equal 'match,match,match,match' (@($hangCompare.Checks) -join ',') 'CiTool keerde niet terug maar de knop werkte (de herstelversie is actief, de herstart kwam en de VM kwam terug): de herstart wacht niet op CiTool, dus alle vier de controles komen overeen'
        Assert-True ($hangCompare.Verdict.StartsWith('de herstelknop werkte in deze proef: ze ging af') -and $hangCompare.Verdict.Contains('CiTool keerde in deze proef NIET terug: de herstart wacht daar niet meer op (een eigen taak)')) "het oordeel noemt dat CiTool niet terugkeerde`n$($hangCompare.Verdict)"

        $missing = Invoke-Proof -Scenario 'proof' -Option @{ KnobMissing = $true }
        $m = $missing.Experiment
        Assert-True ($m.Ok -and $m.Data.Fired -eq $true -and -not $m.Data.Knob.Read -and $m.Knob.Exists -eq $false -and (Get-ButtonProofEffect -Data $m.Data -Experiment $m) -eq 'applied') 'zonder knob.log is de proef nog steeds te beoordelen (de knop werkte), maar de waarnemer is niet gemeten'
        $missingSection = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $m }) -Experiment $m) -join "`n")
        Assert-True ($missingSection.Contains('| De waarnemer (knob.log) | knob.log bestaat niet: de waarnemer RISE-Variant-Observer heeft niets geschreven') -and $missingSection -notmatch 'De regels van knob.log') 'de sectie zegt dat knob.log er niet is en toont geen blok'
        $unreadable = Invoke-Proof -Scenario 'proof' -Option @{ KnobFails = $true }
        $unreadableSection = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $unreadable.Experiment }) -Experiment $unreadable.Experiment) -join "`n")
        Assert-True ($unreadable.Experiment.Ok -and $unreadableSection.Contains('| De waarnemer (knob.log) | knob.log is NIET gelezen')) 'een deel dat niet antwoordt: NIET gelezen'
        Assert-True ($section -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' -and $section -notmatch '\|\s*\|\s*\|') 'geen ID in de sectie en geen lege cel'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop, het oordeel: GESLAAGD als de herstelversie actief werd, Windows opnieuw is opgestart en de VM terugkwam (de afsluitcode van CiTool is informatie, ook 0x8007050B van de herstart die CiTool afbrak, zoals op 2026.12.8); DEELS als de herstelversie niet actief werd' -Action {
        # Zoals gemeten op 2026.12.8 (run 51931185896): het herstelbeleid stond na 1 seconde actief, CiTool bleef draaien tot de herstart haar afbrak (Taakplanner legde 201 met 0x8007050B vast) en de VM kwam terug.
        $killed = Invoke-Proof -Scenario 'proof-ci-hangs' -Option @{ CiExit = '2147943691' }
        $k = $killed.Experiment.Data
        Assert-True ($killed.Experiment.Ok -and ($k.CiExits -join ',') -eq '2147943691' -and $k.CiToolReturned -eq $false -and $k.Knob.CiToolReturned -eq $false -and $k.Restart -eq 'restarted' -and $k.Back -and $k.VersionAfter -eq '1.0.0.2' -and $null -ne $k.Knob.RecoveryUtc) 'de gemeten toestand: een code die geen 0 is, CiTool nog aan het werk bij de laatste peiling (de 201 met die code telt dan niet als terugkeren), de herstart kwam en het herstelbeleid is actief'
        Assert-Equal 'applied' (Get-ButtonProofEffect -Data $k -Experiment $killed.Experiment) 'GESLAAGD ondanks de afsluitcode van CiTool'
        $outcome = Get-ButtonProofOutcome -Effect 'applied' -Data $k -Experiment $killed.Experiment
        Assert-True ($outcome.StartsWith('uitgevoerd in ') -and $outcome.Contains('CiTool gaf afsluitcode 2147943691 (0x8007050B)') -and $outcome.Contains('volgens de waarnemer keerde CiTool NIET terug voor de herstart') -and $outcome.Contains('alleen informatie, de knop werkte') -and $outcome.Contains('deze code is het gevolg van de herstart') -and $outcome.Contains('[AFGELEID uit de tijden]')) "de uitkomst noemt de code als informatie`n$outcome"
        $compare = Get-ButtonProofCompare -Result ([pscustomobject]@{ Experiment = $killed.Experiment })
        Assert-Equal 'match,match,match,match' (@($compare.Checks) -join ',') 'alle vier de controles komen overeen: de code is geen tegenspraak'
        Assert-True ($compare.Verdict.StartsWith('de herstelknop werkte in deze proef: ze ging af, CiTool gaf afsluitcode 2147943691 (0x8007050B) (alleen informatie, zie de meting hierboven), de VM herstartte en kwam terug en de herstelversie is actief.')) "het oordeel: de knop werkte, de code is informatie`n$($compare.Verdict)"
        $section = (@(Get-ButtonProofSection -Result ([pscustomobject]@{ Experiment = $killed.Experiment }) -Experiment $killed.Experiment) -join "`n")
        Assert-True ($section.Contains('afsluitcode van CiTool: 2147943691 (0x8007050B)') -and $section.Contains('- Gemeten op 26 december 2026 (run 51931185896, versie 2026.12.8') -and $section.Contains('de afsluitcode van CiTool is informatie en geen reden voor DEELS') -and $section.Contains('- NIET gemeten: of de knop onder een gehandhaafd beleid werkt')) "de sectie noemt de code, wat op 2026.12.8 gemeten is en wat niet`n$section"

        # De drie voorwaarden los (de herstelversie actief volgens knob.log of CiTool --list-policies, opnieuw opgestart, de VM terug); de afsluitcode van CiTool komt er niet in voor.
        $seen = [pscustomobject]@{ RecoveryUtc = [datetime]::UtcNow }
        $unseen = [pscustomobject]@{ RecoveryUtc = $null }
        $make = { param([hashtable] $Change) $h = @{ VersionRecovery = '1.0.0.2'; VersionAfter = '1.0.0.0'; Restart = 'restarted'; Back = $true; Knob = $unseen; Fired = $true; CiExits = @('5') }; foreach ($key in $Change.Keys) { $h[$key] = $Change[$key] }; [pscustomobject] $h }
        Assert-True (-not (Test-ButtonProofWorked -Data (& $make @{}))) 'de herstelversie is nergens actief gezien: niet gewerkt'
        Assert-True (Test-ButtonProofWorked -Data (& $make @{ VersionAfter = '1.0.0.2' })) 'actief volgens CiTool --list-policies na de herstart'
        Assert-True (Test-ButtonProofWorked -Data (& $make @{ Knob = $seen })) 'actief volgens knob.log (de waarnemer zag haar)'
        Assert-True (-not (Test-ButtonProofWorked -Data (& $make @{ VersionAfter = '1.0.0.2'; Restart = 'no-restart'; Back = $false }))) 'geen herstart: niet gewerkt'
        Assert-True (-not (Test-ButtonProofWorked -Data (& $make @{ Knob = $seen; Restart = 'unreachable'; Back = $false }))) 'de VM kwam niet terug: niet gewerkt'
        Assert-True (-not (Test-ButtonProofWorked -Data (& $make @{ VersionRecovery = ''; VersionAfter = '' }))) 'zonder herstelversie valt er niets te vergelijken'
        Assert-True (-not (Test-ButtonProofWorked -Data $null)) 'zonder feiten: niet gewerkt'
        Assert-Equal 'partial' (Get-ButtonProofEffect -Data (& $make @{}) -Experiment $null) 'DEELS: afgegaan en de VM kwam terug, maar de herstelversie werd niet actief (CiTool gaf ook een fout)'
        Assert-Equal 'applied' (Get-ButtonProofEffect -Data (& $make @{ Knob = $seen }) -Experiment $null) 'GESLAAGD met dezelfde fout van CiTool als de herstelversie actief werd'
        Assert-Equal 'failed' (Get-ButtonProofEffect -Data (& $make @{ Knob = $seen; Back = $false; Restart = 'unreachable' }) -Experiment $null) 'MISLUKT: de VM kwam niet terug'
        Assert-True ((Get-ButtonProofCiToolInfo -Data (& $make @{ VersionAfter = '1.0.0.2'; CiExits = @('0') })) -eq '' -and (Get-ButtonProofCiToolInfo -Data (& $make @{})) -eq '') 'de aantekening staat er alleen bij een code anders dan 0 van een knop die werkte'
    }

    Invoke-ImageTest -Name 'knob.log lezen: een regel van de waarnemer als gegevens, de feiten (CiTool terug of niet, wanneer de herstelversie actief werd, ten opzichte van het tijdstip van de knop) en een regel die geen regel van de waarnemer is' -Action {
        $poll = ConvertFrom-VariantKnobLine -Line '2026-12-25T10:04:19Z POLL citool=1 deny=1.0.0.0/a/True allow=2.0.0.1/g/False lijst-duur=2s'
        Assert-True ($poll.Kind -eq 'POLL' -and $poll.CiTool -eq 1 -and $poll.Deny.Version -eq '1.0.0.0' -and $poll.Deny.Audit -and $poll.Deny.Loaded -and $poll.Allow.Version -eq '2.0.0.1' -and -not $poll.Allow.Audit -and -not $poll.Allow.Loaded -and $poll.Seconds -eq 2 -and $poll.Listed -and $poll.Time -is [datetime]) 'een peiling: CiTool, de twee beleidsregels, de duur en de tijd'
        $unreadablePoll = ConvertFrom-VariantKnobLine -Line '2026-12-25T10:04:19Z POLL citool=0 lijst=NIET-gelezen lijst-duur=0s'
        Assert-True (-not $unreadablePoll.Listed -and $null -eq $unreadablePoll.Deny -and $unreadablePoll.CiTool -eq 0) 'een peiling zonder lijst: niet gelezen'
        $begin = ConvertFrom-VariantKnobLine -Line '2026-12-25T10:03:49Z WAARNEMER begin'
        Assert-True ($begin.Kind -eq 'WAARNEMER' -and $begin.Text -eq 'begin' -and $begin.CiTool -eq -1) 'het begin'
        Assert-True ($null -eq (ConvertFrom-VariantKnobLine -Line 'knob.log bestaat niet') -and $null -eq (ConvertFrom-VariantKnobLine -Line $null) -and $null -eq (ConvertFrom-VariantKnobLine -Line '2026-12-25 10:04:19 POLL citool=1')) 'een regel die geen regel van de waarnemer is, geeft niets'

        $fire = [datetime]::Parse('2026-12-25T10:04:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        $make = {
            param([string[]] $Lines)
            [pscustomobject]@{ Ok = $true; Exists = $true; Lines = $Lines; Entries = @($Lines | ForEach-Object { ConvertFrom-VariantKnobLine -Line $_ } | Where-Object { $null -ne $_ }) }
        }
        $returned = & $make @(
            '2026-12-25T10:03:30Z WAARNEMER begin'
            '2026-12-25T10:03:31Z POLL citool=0 deny=1.0.0.0/a/True lijst-duur=0s'
            '2026-12-25T10:04:01Z POLL citool=1 deny=1.0.0.0/a/True lijst-duur=1s'
            '2026-12-25T10:04:11Z POLL citool=0 deny=1.0.0.2/a/True lijst-duur=0s'
            '2026-12-25T10:06:00Z WAARNEMER einde')
        $facts = Get-VariantKnobFacts -Knob $returned -Role 'deny' -RecoveryVersion '1.0.0.2' -FireVm $fire
        Assert-True ($facts.Read -and $facts.Polls -eq 3 -and $facts.CiToolReturned -eq $true -and $facts.CiToolOffset -eq 1 -and $facts.RecoveryOffset -eq 11 -and $facts.BaselineVersion -eq '1.0.0.0' -and $facts.End -is [datetime] -and $facts.Begin -is [datetime] -and $facts.LongestListSeconds -eq 1 -and $facts.ListFailures -eq 0) "CiTool terug, de herstelversie op +11 s, begin en einde: $($facts | ConvertTo-Json -Compress)"
        $text = (Get-VariantKnobText -Knob $returned -Facts $facts -FireVm $fire) -join ' | '
        Assert-True ($text.Contains('de waarnemer schreef 3 peilingen') -and $text.Contains('(+1 s ten opzichte van het tijdstip van de knop)') -and $text.Contains('ze keerde zelf terug') -and $text.Contains('(+11 s ten opzichte van het tijdstip van de knop)') -and $text.Contains('einde 2026-12-25 10:06:00Z')) "de zinnen`n$text"

        $stuck = & $make @(
            '2026-12-25T10:03:30Z WAARNEMER begin'
            '2026-12-25T10:04:01Z POLL citool=1 deny=1.0.0.0/a/True lijst-duur=1s'
            '2026-12-25T10:04:11Z POLL citool=1 deny=1.0.0.2/a/True lijst-duur=7s')
        $stuckFacts = Get-VariantKnobFacts -Knob $stuck -Role 'deny' -RecoveryVersion '1.0.0.2' -FireVm $fire
        Assert-True ($stuckFacts.CiToolReturned -eq $false -and $null -eq $stuckFacts.End -and $stuckFacts.LongestListSeconds -eq 7) 'CiTool draaide nog bij de laatste peiling: ze keerde niet terug; geen einde'
        $stuckText = (Get-VariantKnobText -Knob $stuck -Facts $stuckFacts -FireVm $fire) -join ' | '
        Assert-True ($stuckText.Contains('ze keerde NIET terug voor de waarnemer ophield') -and $stuckText.Contains('ze schreef geen einde') -and $stuckText.Contains('de langste aanroep van CiTool --list-policies duurde 7 s')) "de zinnen bij een CiTool die niet terugkeert`n$stuckText"

        $never = & $make @('2026-12-25T10:03:30Z WAARNEMER begin', '2026-12-25T10:04:01Z POLL citool=0 allow=2.0.0.0/a/True lijst-duur=0s')
        $neverFacts = Get-VariantKnobFacts -Knob $never -Role 'allow' -RecoveryVersion '2.0.0.2' -FireVm $fire
        Assert-True ($null -eq $neverFacts.CiToolReturned -and $null -eq $neverFacts.RecoveryUtc -and $neverFacts.BaselineVersion -eq '2.0.0.0') 'CiTool was niet te zien en de herstelversie ook niet: niet gemeten (de rol allow)'
        $neverText = (Get-VariantKnobText -Knob $never -Facts $neverFacts -FireVm $fire) -join ' | '
        Assert-True ($neverText.Contains('CiTool.exe was bij geen enkele peiling te zien') -and $neverText.Contains('de herstelversie is bij geen enkele peiling gezien: wanneer ze actief werd, is NIET gemeten')) "wat niet gemeten is, staat er`n$neverText"

        $none = Get-VariantKnobFacts -Knob ([pscustomobject]@{ Ok = $false; Exists = $null }) -Role 'deny' -RecoveryVersion '1.0.0.2' -FireVm $fire
        Assert-True (-not $none.Read -and $null -eq $none.CiToolReturned) 'een knob.log die niet te lezen was, geeft geen feiten'
        Assert-True (((Get-VariantKnobText -Knob $null -Facts $none -FireVm $fire) -join ' ').Contains('knob.log is NIET gelezen') -and ((Get-VariantKnobText -Knob ([pscustomobject]@{ Ok = $true; Exists = $false }) -Facts $none -FireVm $fire) -join ' ').Contains('knob.log bestaat niet')) 'de zinnen zonder knob.log'
        Assert-True (@(Get-VariantKnobBlockLine -Knob $returned).Count -eq 10 -and (@(Get-VariantKnobBlockLine -Knob $returned))[2] -eq '```text' -and @(Get-VariantKnobBlockLine -Knob $null).Count -eq 0) 'het blok met de ruwe regels (een kopregel, een lege regel, het codeblok met de 5 regels en een lege regel) en niets zonder knob.log'
    }

    Invoke-ImageTest -Name 'De proef van de herstelknop, te weinig tijd of een VM die niet antwoordt: de proef is overgeslagen met de reden en raakt de VM niet aan' -Action {
        $short = Invoke-Proof -Scenario 'proof' -DeadlineMinutes 20
        Assert-True ($short.Experiment.Skipped -and -not $short.Experiment.Ok -and $short.Experiment.Detail.Contains('er zijn nog maar 20 minuten over in deze stap en de proef begint pas bij minstens 30')) "te weinig tijd (reden: $($short.Experiment.Detail))"
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm run-command' }).Count 'er ging geen Run Command naar de VM'
        $enough = Invoke-Proof -Scenario 'proof' -DeadlineMinutes 200
        Assert-True ($enough.Experiment.Ok -and $enough.Experiment.Data.Fired -eq $true) 'met genoeg tijd draait de proef'
        Reset-Sim -Scenario 'proof'
        $session = New-Session
        $badSession = [pscustomobject]@{ ResourceGroup = 'rg-ergens-anders'; VmName = $session.VmName; WorkDirectory = $session.WorkDirectory; Sleep = $session.Sleep; Clock = $session.Clock }
        $refused = Invoke-ButtonProof -Session $badSession -Name 'knop-proef' -Context $script:VariantContext
        Assert-True (-not $refused.Ok -and $refused.Detail.Contains('Een experiment mag alleen in de resource group van de run draaien') -and @($script:Calls | Where-Object { $_ -eq 'vm run-command' }).Count -eq 0) 'een experiment raakt alleen de test-VM van de run: een andere groep wordt geweigerd voor er iets gebeurt'
    }

    Invoke-ImageTest -Name 'De cyclus met de proef van de herstelknop: als laatste stap voor het verwijderen, de test telt nooit als geslaagd, het kader en de sectie staan er en de VM is verwijderd' -Action {
        $run = Invoke-VariantCycle -Name 'cycle-proof-1' -Scenario 'proof' -WithVariant $false -Experiment 'knop-proef'
        $cycle = $run.Cycle
        Assert-Equal '' $run.Error "geen fout van de teststap: $($run.Error)"
        Assert-Equal '' $cycle.Failure "geen fout van de cyclus: $($cycle.Failure)"
        Assert-True ($null -eq $cycle.Variant -and $cycle.ExperimentName -eq 'knop-proef' -and $null -ne $cycle.Experiment -and $cycle.Experiment.Ok) 'de proef draaide, de variant niet'
        $steps = @($cycle.Steps | ForEach-Object { $_.Name })
        Assert-True ($steps[$steps.Count - 2] -eq 'experiment-knop' -and $steps[$steps.Count - 1] -eq 'verwijderen' -and [array]::IndexOf($steps, 'eindstand') -ge 0 -and [array]::IndexOf($steps, 'experiment-knop') -gt [array]::IndexOf($steps, 'eindstand')) "de proef is de laatste stap van de test, na de eindstand ($($steps -join ', '))"
        Assert-True (-not $cycle.Passed -and -not $run.Hook.Passed) 'de test telt nooit als geslaagd'
        $banner = 'EXPERIMENT: foutinjectie knop-proef; de test telt nooit als geslaagd'
        Assert-Equal 1 @($cycle.Problems | Where-Object { $_.StartsWith("postBuild.experiment staat aan (knop-proef), dus de test telt niet mee: $banner. Uitkomst van de injectie: uitgevoerd in ") }).Count 'het bezwaar noemt het kader en de uitkomst'
        Assert-Equal 0 @($cycle.Warnings | Where-Object { $_ -match 'deed niet wat ze moest' }).Count 'geen waarschuwing: de proef deed wat ze moest'
        Assert-True ($cycle.Deleted -and $run.Sim.Deleted -ge 1) 'de VM is verwijderd'
        Assert-True ($run.Sim.TaskRan -and $run.Sim.Restarts -eq 0 -and $run.Sim.Activations.Count -eq 0 -and $run.Sim.MinutesAsked -eq 4) 'de knop gaf af na 4 minuten, de pipeline herstartte niets en activeerde niets'
        $experimentLines = $run.Hook.ExperimentLines -join "`n"
        Assert-True ($experimentLines.Contains("**$banner.**") -and $experimentLines.Contains('| Afgegaan | JA: ') -and $experimentLines.Contains('- Verwacht: ') -and $experimentLines.Contains('Het oordeel: de herstelknop werkte in deze proef: ze ging af, CiTool gaf afsluitcode 0')) "de sectie van het experiment`n$experimentLines"
        Assert-True ($run.Lines.Contains("Foutinjectie (experiment): $banner; uitgevoerd in ")) "de regel van de VM: $($run.Lines)"
        Assert-Equal 0 @($run.Hook.VariantLines).Count 'geen sectie van de variant'

        # De uitkomst als de VM niet terugkomt: de test faalt niet op een uitzondering maar toont de sectie, met een waarschuwing dat de knop niet werkte.
        $dead = Invoke-VariantCycle -Name 'cycle-proof-2' -Scenario 'proof-dead' -WithVariant $false -Experiment 'knop-proef'
        Assert-True ($null -ne $dead.Cycle.Experiment -and $dead.Cycle.Experiment.Ok -and -not $dead.Cycle.Experiment.Data.Back -and -not $dead.Cycle.Passed) 'een VM die niet terugkomt: de proef meldt het'
        Assert-Equal 1 @($dead.Cycle.Warnings | Where-Object { $_.StartsWith('De proef knop-proef deed niet wat ze moest (MISLUKT: ') -and $_.EndsWith('of de herstelknop werkt, is NIET (volledig) gemeten.') }).Count 'de waarschuwing noemt een proef en niet een foutinjectie'
        Assert-True ($dead.Cycle.Deleted -and $dead.Sim.Deleted -ge 1) 'de VM is toch verwijderd'

        # Zonder Experiments (mode build of check) of zonder de sleutel gebeurt er niets met de knop.
        $plain = Invoke-VariantCycle -Name 'cycle-proof-3' -Scenario 'proof' -WithVariant $false -Experiments $false -Experiment 'knop-proef'
        Assert-True ($null -eq $plain.Cycle.Experiment -and $plain.Sim.MinutesAsked -eq 0 -and -not $plain.Sim.TaskRegistered) 'zonder Experiments geen proef en geen knop'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    Remove-TestWorkspace -Path $work
}

Write-TestSummary

