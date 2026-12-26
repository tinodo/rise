Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# Het bewijs dat AppLocker het beleid omzet (Invoke-RiseAppLockerProof en wat erbij hoort) en de herstelladder, met nephaken: geen test raakt de service, de taak, gpupdate, het register of de logboeken van de machine aan.
# De nepwereld heeft een klok die alleen vooruitgaat als de code slaapt, een service, een lijst meldingen 8001 en een lijst omgezette bestanden. Scenario's:
#   service           de staat van AppIDSvc bij het begin (Running of Stopped)
#   convertOn         de haak waarvan de aanroep de omzetting veroorzaakt (StartService, StartConverter, StopService, GroupPolicyRefresh), of niets
#   convertAtSeconds  de omzetting komt vanzelf na zo veel seconden sinds het begin van de test (zoals de vertraagde omzetting na een verse service: gemeten 110 tot 130 seconden)
#   convertVia        both (standaard: twee meldingen 8001 en de vier omgezette bestanden), files (alleen de bestanden) of 8001 (alleen de meldingen: wat een trage VM deed, en geen bewijs)
#   policyTime        de wijzigingstijd van state\applocker.sha256 (het moment waarop het beleid is gezet); zonder dit scenario is het bestand er niet
#   eventsThrow, filesThrow, serviceThrows, srpThrows, taskThrows, policyFilesThrows, policyTimeThrows   de haak gooit een fout
#   startFails, stopFails, converterFails, gpupdateFails  de actie mislukt (of gooit een fout)
#   forceStopFails, netStopFails, startServicesFails  Stop-Service -Force, net stop en het starten van de afhankelijke services mislukken (of gooien een fout; zonder deze sleutels lukt een stop die de eerdere pogingen niet deden)
#   dependents        de namen van de services die van AppIDSvc afhangen en draaien (sc stop geeft dan 1051 tenzij stopFails 0 is)
#   keepPid           een nieuwe start geeft hetzelfde proces-id (en een nieuwe starttijd: een hergebruikt id)
#   serviceAge        de leeftijd van het proces van de service bij het begin, in seconden (standaard 30)
function New-ProofWorld {
    param([hashtable] $Scenario = @{})
    $start = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', 'Utc')
    $world = @{
        Scenario  = $Scenario
        Start     = $start
        Clock     = $start
        Service   = 'Running'
        ProcId    = 4321
        ProcStart = $start.AddSeconds(-30)
        Calls     = (New-Object System.Collections.Generic.List[string])
        Events    = (New-Object System.Collections.Generic.List[object])
        Files     = (New-Object System.Collections.Generic.List[object])
        Converted = $false
        Sleeps    = 0
    }
    if ($Scenario.ContainsKey('service')) { $world.Service = [string] $Scenario['service'] }
    if ($Scenario.ContainsKey('serviceAge')) { $world.ProcStart = $start.AddSeconds(-1 * [double] $Scenario['serviceAge']) }
    return $world
}

# Een scenariowaarde 'throw' laat de haak een fout gooien; een getal is de afsluitcode die de haak teruggeeft.
# De nephaken zijn closures en zien alleen globale functies: daarom global:.
function global:Get-ProofExit {
    param($Value, [string] $Message)
    if (([string] $Value) -ceq 'throw') { throw $Message }
    return [int] $Value
}

# Een omgezet bestand neerzetten of vervangen (de omzetting schrijft elk bestand opnieuw): naam, lengte en wijzigingstijd.
function global:Set-ProofFile {
    param($World, [string] $Name, [datetime] $Time, [int64] $Length = 700)
    foreach ($old in @($World.Files.ToArray() | Where-Object { $_.Name -ceq $Name })) { [void] $World.Files.Remove($old) }
    [void] $World.Files.Add([pscustomobject]@{ Name = $Name; Length = $Length; Time = $Time })
}

# De omzetting laten gebeuren op het huidige moment: twee meldingen 8001 en/of de vijf omgezette bestanden (de bestanden die het team op een VM zag: Appx, Dll, Exe, Msi en Script).
function global:Add-ProofConversion {
    param($World)
    if ($World.Converted) { return }
    $World.Converted = $true
    $via = 'both'
    if ($World.Scenario.ContainsKey('convertVia')) { $via = [string] $World.Scenario['convertVia'] }
    if ($via -ceq 'both' -or $via -ceq '8001') {
        [void] $World.Events.Add([pscustomobject]@{ Time = $World.Clock.AddSeconds(0.5); Id = 8001 })
        [void] $World.Events.Add([pscustomobject]@{ Time = $World.Clock.AddSeconds(0.6); Id = 8001 })
    }
    if ($via -ceq 'both' -or $via -ceq 'files') {
        $offset = 0.5
        foreach ($name in 'Appx.AppLocker', 'Dll.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') {
            Set-ProofFile -World $World -Name $name -Time $World.Clock.AddSeconds($offset) -Length 24222
            $offset += 0.1
        }
    }
}

function New-ProofProviders {
    param($World)
    $w = $World
    $p = @{}
    $p['Now'] = { $w.Clock }.GetNewClosure()
    $p['Sleep'] = { param($Seconds)
        $w.Sleeps++
        $w.Clock = $w.Clock.AddSeconds([double] $Seconds)
        if ($w.Scenario.ContainsKey('convertAtSeconds') -and ($w.Clock - $w.Start).TotalSeconds -ge [double] $w.Scenario['convertAtSeconds']) { Add-ProofConversion -World $w }
    }.GetNewClosure()
    $p['AppIdService'] = {
        if ($w.Scenario.ContainsKey('serviceThrows')) { throw 'Win32_Service niet te lezen' }
        [pscustomobject]@{ Exists = $true; Status = $w.Service; StartType = 'Auto'; ProcessId = $(if ($w.Service -ceq 'Running') { [int] $w.ProcId } else { 0 }); ProcessStart = $w.ProcStart; Driver = 'Running'; Filter = 'Stopped' }
    }.GetNewClosure()
    $p['ServiceEvents'] = { param($Since)
        if ($w.Scenario.ContainsKey('scmThrows')) { throw 'Service Control Manager niet te lezen' }
        , @([pscustomobject]@{ Time = $w.Start.AddSeconds(-20); State = 'running' })
    }.GetNewClosure()
    $p['AppliedEvents'] = { param($Since)
        if ($w.Scenario.ContainsKey('eventsThrow')) { throw 'Get-WinEvent: toegang geweigerd' }
        , @($w.Events.ToArray() | Where-Object { $_.Time -ge $Since })
    }.GetNewClosure()
    $p['CompiledFiles'] = {
        if ($w.Scenario.ContainsKey('filesThrow')) { throw 'map niet te lezen' }
        , @($w.Files.ToArray())
    }.GetNewClosure()
    $p['PolicyTime'] = {
        if ($w.Scenario.ContainsKey('policyTimeThrows')) { throw 'state niet te lezen' }
        if ($w.Scenario.ContainsKey('policyTime')) { return $w.Scenario['policyTime'] }
        return $null
    }.GetNewClosure()
    $p['ConverterTask'] = {
        if ($w.Scenario.ContainsKey('taskThrows')) { throw 'taak niet gevonden' }
        [pscustomobject]@{ State = 'Disabled'; LastRun = $null; LastResult = [int64] 267011 }
    }.GetNewClosure()
    $p['Srp'] = {
        if ($w.Scenario.ContainsKey('srpThrows')) { throw 'register niet te lezen' }
        [pscustomobject]@{ GpValues = [string[]] @('RuleCount:DWord:4', 'LastGpNotifyTime:QWord:8'); RuleCount = 13; Collections = [string[]] @('Exe modus=0 regels=2 grootste=21145', 'Dll afwezig') }
    }.GetNewClosure()
    $p['PolicyFiles'] = {
        if ($w.Scenario.ContainsKey('policyFilesThrows')) { throw 'Registry.pol niet te lezen' }
        [pscustomobject]@{ PolExists = $true; PolLength = [int64] 52000; PolTime = $w.Start.AddSeconds(-5); Entries = 40; NoneEntries = 12; SrpEntries = 12; GptExists = $true; GptVersion = '131074'; GptExtensions = 3 }
    }.GetNewClosure()
    $p['StartService'] = { param($Name)
        [void] $w.Calls.Add('StartService ' + $Name)
        if ($w.Scenario.ContainsKey('startFails')) { return (Get-ProofExit -Value $w.Scenario['startFails'] -Message 'sc.exe weigert') }
        if ($w.Service -cne 'Running') {
            # Een nieuw proces: een nieuw proces-id en een nieuwe starttijd (met keepPid een hergebruikt id).
            if (-not $w.Scenario.ContainsKey('keepPid')) { $w.ProcId++ }
            $w.ProcStart = $w.Clock
        }
        $w.Service = 'Running'
        if ($w.Scenario.ContainsKey('convertOn') -and $w.Scenario['convertOn'] -ceq 'StartService') { Add-ProofConversion -World $w }
        return 0
    }.GetNewClosure()
    $p['StopService'] = { param($Name)
        [void] $w.Calls.Add('StopService ' + $Name)
        if ($w.Scenario.ContainsKey('stopFails')) { return (Get-ProofExit -Value $w.Scenario['stopFails'] -Message 'sc.exe weigert') }
        if ($w.Scenario.ContainsKey('dependents') -and @($w.Scenario['dependents']).Count -gt 0 -and -not $w.ContainsKey('DependentsStopped')) { return 1051 }
        $w.Service = 'Stopped'
        if ($w.Scenario.ContainsKey('convertOn') -and $w.Scenario['convertOn'] -ceq 'StopService') { Add-ProofConversion -World $w }
        return 0
    }.GetNewClosure()
    $p['ForceStopService'] = { param($Name)
        [void] $w.Calls.Add('ForceStopService ' + $Name)
        if ($w.Scenario.ContainsKey('forceStopFails')) { throw 'Stop-Service: toegang geweigerd' }
        $w.DependentsStopped = $true
        $w.Service = 'Stopped'
    }.GetNewClosure()
    $p['NetStopService'] = { param($Name)
        [void] $w.Calls.Add('NetStopService ' + $Name)
        if ($w.Scenario.ContainsKey('netStopFails')) { return (Get-ProofExit -Value $w.Scenario['netStopFails'] -Message 'net.exe niet te starten') }
        $w.DependentsStopped = $true
        $w.Service = 'Stopped'
        return 0
    }.GetNewClosure()
    $p['ServiceDependents'] = {
        if ($w.Scenario.ContainsKey('dependentsThrow')) { throw 'Get-Service: toegang geweigerd' }
        if ($w.Scenario.ContainsKey('dependents')) { return , [string[]] @($w.Scenario['dependents']) }
        return , [string[]] @()
    }.GetNewClosure()
    $p['StartServices'] = { param($Names)
        [void] $w.Calls.Add('StartServices ' + (@($Names) -join ','))
        if ($w.Scenario.ContainsKey('startServicesFails')) { return (@($Names) -join ',') }
        return ''
    }.GetNewClosure()
    $p['EnableConverter'] = {
        [void] $w.Calls.Add('EnableConverter')
        if ($w.Scenario.ContainsKey('converterFails') -and $w.Scenario['converterFails'] -ceq 'enable') { throw 'toegang geweigerd' }
    }.GetNewClosure()
    $p['StartConverter'] = {
        [void] $w.Calls.Add('StartConverter')
        if ($w.Scenario.ContainsKey('converterFails')) { throw 'toegang geweigerd' }
        if ($w.Scenario.ContainsKey('convertOn') -and $w.Scenario['convertOn'] -ceq 'StartConverter') { Add-ProofConversion -World $w }
    }.GetNewClosure()
    $p['GroupPolicyRefresh'] = {
        [void] $w.Calls.Add('GroupPolicyRefresh')
        if ($w.Scenario.ContainsKey('gpupdateFails')) { return (Get-ProofExit -Value $w.Scenario['gpupdateFails'] -Message 'gpupdate niet te starten') }
        if ($w.Scenario.ContainsKey('convertOn') -and $w.Scenario['convertOn'] -ceq 'GroupPolicyRefresh') { Add-ProofConversion -World $w }
        return 0
    }.GetNewClosure()
    return $p
}

function Invoke-Proof {
    param($World, [hashtable] $Providers, [switch] $Apply, [string[]] $Ladder, [int] $Initial = 25, [int] $StepWait = 40, [int] $Poll = 2)
    $arguments = @{ Since = $World.Start; Providers = $Providers; InitialWaitSeconds = $Initial; StepWaitSeconds = $StepWait; PollSeconds = $Poll }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($null -ne $Ladder) { $arguments['Ladder'] = $Ladder }
    return (Invoke-RiseAppLockerProof @arguments)
}

Invoke-ImageTest -Name 'AppLocker-bewijs: de nephaken dekken alle haken van Get-RiseAppLockerProviders, en de standaardhaken zijn scriptblocks' -Action {
    $defaults = Get-RiseAppLockerProviders
    $world = New-ProofWorld
    $fake = New-ProofProviders -World $world
    Assert-Equal (@($defaults.Keys | Sort-Object) -join ',') (@($fake.Keys | Sort-Object) -join ',') 'dezelfde haken: wat hier ontbreekt, zou de echte machine raken'
    foreach ($key in $defaults.Keys) { Assert-True ($defaults[$key] -is [scriptblock]) ('de haak ' + $key + ' is een scriptblock') }
    $overridden = Get-RiseAppLockerProviders -Overrides @{ Now = { 'nep' }; Onbekend = { 1 } }
    Assert-Equal 'nep' (& $overridden['Now']) 'een haak is te vervangen'
    Assert-True ($overridden.ContainsKey('Onbekend')) 'een eigen haak wordt bewaard'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: het bewijs zijn de omgezette bestanden (Appx, Exe, Msi en Script) die er allemaal zijn en niet ouder dan het begin, met twee seconden speling; een 8001 is geen bewijs' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    $none = Test-RiseAppLockerConverted -Since $world.Start -Providers $p
    Assert-True (-not $none.Converted -and $none.Via -eq '' -and $none.Applied -eq 0) 'zonder meldingen en bestanden is er geen bewijs'
    Assert-Equal 'missing' $none.Compiled.State 'de bestanden ontbreken'
    Assert-Equal 'Appx.AppLocker,Exe.AppLocker,Msi.AppLocker,Script.AppLocker' ($none.Compiled.Missing -join ',') 'de vier bestanden die het beleid hoort te maken'

    # Een 8001 is een melding, geen bewijs: de bouw van 2026.12.6 logde er twee zonder dat een bestand veranderde.
    [void] $world.Events.Add([pscustomobject]@{ Time = $world.Start.AddSeconds(6); Id = 8001 })
    [void] $world.Events.Add([pscustomobject]@{ Time = $world.Start.AddSeconds(7); Id = 8001 })
    [void] $world.Events.Add([pscustomobject]@{ Time = $world.Start.AddSeconds(8); Id = 8000 })
    $eventsOnly = Test-RiseAppLockerConverted -Since $world.Start -Providers $p
    Assert-True (-not $eventsOnly.Converted -and $eventsOnly.Via -eq '' -and $null -eq $eventsOnly.Time) 'twee meldingen 8001 zonder bestanden zijn geen bewijs'
    Assert-True ($eventsOnly.Applied -eq 2 -and $eventsOnly.Failed -eq 1) 'ze worden wel geteld, voor het logboek'
    $world.Events.Clear()

    # De bestanden van voor het begin (een eerdere omzetting) tellen niet, ook niet als ze er allemaal zijn.
    foreach ($name in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $world -Name $name -Time $world.Start.AddSeconds(-60) }
    $old = Test-RiseAppLockerConverted -Since $world.Start -Providers $p
    Assert-True (-not $old.Converted -and $old.Compiled.State -ceq 'stale') 'bestanden van een minuut voor het begin zijn geen bewijs'
    Assert-Equal 'Appx.AppLocker,Exe.AppLocker,Msi.AppLocker,Script.AppLocker' ($old.Compiled.Stale -join ',') 'ze staan als te oud genoemd'

    # Een deel van de bestanden is niet genoeg: de omzetting schrijft ze na elkaar, en een poging halverwege moet blijven wachten.
    Set-ProofFile -World $world -Name 'Exe.AppLocker' -Time $world.Start.AddSeconds(3)
    $partial = Test-RiseAppLockerConverted -Since $world.Start -Providers $p
    Assert-True (-not $partial.Converted -and $partial.Compiled.Stale.Count -eq 3) 'alleen Exe.AppLocker is nieuw: nog geen bewijs'
    Set-ProofFile -World $world -Name 'Appx.AppLocker' -Time $world.Start.AddSeconds(3.1)
    Set-ProofFile -World $world -Name 'Msi.AppLocker' -Time $world.Start.AddSeconds(3.2)
    Assert-True (-not (Test-RiseAppLockerConverted -Since $world.Start -Providers $p).Converted) 'drie van de vier is nog geen bewijs'
    Set-ProofFile -World $world -Name 'Script.AppLocker' -Time $world.Start.AddSeconds(3.4)
    $done = Test-RiseAppLockerConverted -Since $world.Start -Providers $p
    Assert-True ($done.Converted -and $done.Via -ceq 'bestanden' -and $done.Compiled.State -ceq 'fresh') 'alle vier nieuw: bewijs'
    Assert-Equal $world.Start.AddSeconds(3.4) $done.Time 'de tijd is die van het laatste bestand'
    Assert-Equal 0 $done.Applied 'er was geen enkele 8001: de bestanden zijn genoeg'

    # Dll.AppLocker (de collectie staat op NotConfigured) en andere bestanden doen niet mee; de naam telt zonder op hoofdletters te letten.
    $world2 = New-ProofWorld
    $p2 = New-ProofProviders -World $world2
    foreach ($name in 'appx.applocker', 'EXE.APPLOCKER', 'Msi.AppLocker', 'script.AppLocker') { Set-ProofFile -World $world2 -Name $name -Time $world2.Start.AddSeconds(1) }
    Set-ProofFile -World $world2 -Name 'Dll.AppLocker' -Time $world2.Start.AddSeconds(-3600)
    Set-ProofFile -World $world2 -Name 'Iets.anders' -Time $world2.Start.AddSeconds(-3600)
    Assert-True ((Test-RiseAppLockerConverted -Since $world2.Start -Providers $p2).Converted) 'Dll.AppLocker en andere bestanden doen niet mee, de hoofdletters ook niet'

    # Twee seconden speling voor de klok, niet meer.
    $world3 = New-ProofWorld
    $p3 = New-ProofProviders -World $world3
    foreach ($name in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $world3 -Name $name -Time $world3.Start.AddSeconds(-1.5) }
    Assert-True ((Test-RiseAppLockerConverted -Since $world3.Start -Providers $p3).Converted) 'anderhalve seconde voor het begin telt nog (speling voor de klok)'
    Set-ProofFile -World $world3 -Name 'Script.AppLocker' -Time $world3.Start.AddSeconds(-2.5)
    Assert-True (-not (Test-RiseAppLockerConverted -Since $world3.Start -Providers $p3).Converted) 'tweeenhalve seconde ervoor niet meer'

    # Een haak die niet antwoordt, is geen bewijs; zonder bestanden helpt ook een melding niet.
    $world4 = New-ProofWorld -Scenario @{ eventsThrow = $true; filesThrow = $true }
    $p4 = New-ProofProviders -World $world4
    $broken = Test-RiseAppLockerConverted -Since $world4.Start -Providers $p4
    Assert-True (-not $broken.Converted -and $broken.Compiled.State -ceq 'unreadable') 'zonder antwoord geen bewijs'
    Assert-True ($broken.Notes -match 'events: Get-WinEvent: toegang geweigerd' -and $broken.Notes -match 'bestanden: map niet te lezen') ('de notities zeggen waarom: ' + $broken.Notes)
    $world5 = New-ProofWorld -Scenario @{ eventsThrow = $true }
    $p5 = New-ProofProviders -World $world5
    foreach ($name in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $world5 -Name $name -Time $world5.Start.AddSeconds(1) }
    Assert-True ((Test-RiseAppLockerConverted -Since $world5.Start -Providers $p5).Converted) 'de meldingen niet te lezen maar de bestanden zijn er: bewijs'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: Get-RiseAppLockerSetSince is het moment van zetten min 60 seconden, en $null als dat niet bekend is; Test-RiseAppLockerArtifactsFresh vergelijkt de bestanden daarmee' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    Assert-True ($null -eq (Get-RiseAppLockerSetSince -Providers $p)) 'zonder state\applocker.sha256 is het moment onbekend'
    $unknown = Test-RiseAppLockerArtifactsFresh -Providers $p
    Assert-True ($unknown.State -ceq 'unknown' -and $null -eq $unknown.Since -and $unknown.Detail -match 'applocker\.sha256') 'onbekend: de kanarie doet dan wat ze deed'
    $thrown = New-ProofWorld -Scenario @{ policyTimeThrows = $true }
    Assert-True ($null -eq (Get-RiseAppLockerSetSince -Providers (New-ProofProviders -World $thrown))) 'een haak die niet antwoordt: onbekend'

    $set = $world.Start.AddSeconds(500)
    $known = New-ProofWorld -Scenario @{ policyTime = $set }
    $pk = New-ProofProviders -World $known
    Assert-Equal $set.AddSeconds(-60) (Get-RiseAppLockerSetSince -Providers $pk) 'de wijzigingstijd min de speling van 60 seconden'

    # Geen bestanden: missing.
    $missing = Test-RiseAppLockerArtifactsFresh -Providers $pk
    Assert-True ($missing.State -ceq 'missing' -and $missing.Missing.Count -eq 4 -and $missing.Since -eq $set.AddSeconds(-60)) 'zonder bestanden: missing'
    Assert-True ($missing.Detail -match 'ontbreekt: Appx\.AppLocker, Exe\.AppLocker, Msi\.AppLocker, Script\.AppLocker') ('met de namen: ' + $missing.Detail)

    # Bestanden van ruim voor het zetten (een eerdere omzetting): stale.
    foreach ($name in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $known -Name $name -Time $set.AddSeconds(-600) }
    $stale = Test-RiseAppLockerArtifactsFresh -Providers $pk
    Assert-True ($stale.State -ceq 'stale' -and $stale.Stale.Count -eq 4) 'bestanden van 10 minuten voor het zetten: stale'
    Assert-True ($stale.Detail -match 'ouder dan het begin: Appx\.AppLocker') ('met de namen: ' + $stale.Detail)

    # Een snelle VM zet binnen een seconde om en de vingerafdruk wordt iets later geschreven: bestanden van tot 60 seconden voor dat bestand zijn goed. Daarbuiten niet.
    foreach ($name in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $known -Name $name -Time $set.AddSeconds(-4) }
    $fast = Test-RiseAppLockerArtifactsFresh -Providers $pk
    Assert-True ($fast.State -ceq 'fresh' -and $fast.Time -eq $set.AddSeconds(-4)) 'bestanden 4 seconden voor de vingerafdruk (een snelle VM): fresh'
    Set-ProofFile -World $known -Name 'Exe.AppLocker' -Time $set.AddSeconds(-90)
    Assert-Equal 'stale' (Test-RiseAppLockerArtifactsFresh -Providers $pk).State 'een bestand van 90 seconden ervoor: stale'
    Set-ProofFile -World $known -Name 'Exe.AppLocker' -Time $set.AddSeconds(45)
    Assert-Equal 'fresh' (Test-RiseAppLockerArtifactsFresh -Providers $pk).State 'en na het zetten is fresh'

    # Een map die niet te lezen is, is onbekend (geen oordeel), geen stale.
    $unreadable = New-ProofWorld -Scenario @{ policyTime = $set; filesThrow = $true }
    $result = Test-RiseAppLockerArtifactsFresh -Providers (New-ProofProviders -World $unreadable)
    Assert-True ($result.State -ceq 'unknown' -and $result.Detail -match 'niet te lezen') 'de map niet te lezen: unknown'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: de vier bestanden van het bewijs zijn de collecties die het beleid van RISE aanzet (Dll staat uit); een wijziging van het beleid breekt deze toets' -Action {
    Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseAppControl.psm1')
    try {
        $xml = Get-RiseAppLockerXml -PolicyRoot (Join-Path $script:RuntimeRepositoryRoot 'image\policy') -Apps @([pscustomobject]@{ Path = 'C:\Program Files\RISE Testapp\testapp.exe' }) -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -ShellHash ('a' * 64)
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($xml)
        $enabled = @($document.SelectNodes('/AppLockerPolicy/RuleCollection') | Where-Object { $_.GetAttribute('EnforcementMode') -cne 'NotConfigured' } | ForEach-Object { $_.GetAttribute('Type') + '.AppLocker' } | Sort-Object)
        $named = & (Get-Module RiseVm) { @($script:RiseAppLockerCompiledFiles | Sort-Object) }
        Assert-Equal ($enabled -join ',') ($named -join ',') 'de bestanden die het bewijs eist zijn de collecties die het beleid aanzet'
        Assert-True ($enabled.Count -eq 4 -and $enabled -notcontains 'Dll.AppLocker') 'Appx, Exe, Msi en Script; niet Dll'
    }
    finally {
        Remove-Module -Name RiseAppControl -Force -ErrorAction SilentlyContinue
    }
}

Invoke-ImageTest -Name 'AppLocker-bewijs: de momentopname is alleen lezen, ASCII, kort per regel en zonder de inhoud van een regel, en een haak die faalt geeft niet te lezen' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    [void] $world.Events.Add([pscustomobject]@{ Time = $world.Start.AddSeconds(4); Id = 8001 })
    [void] $world.Files.Add([pscustomobject]@{ Name = 'Exe.AppLocker'; Length = [int64] 24222; Time = $world.Start.AddSeconds(4.5) })
    $lines = @(Get-RiseAppLockerSnapshot -Label 'begin' -Since $world.Start -Providers $p)
    Assert-True ($lines.Count -ge 9) ('een regel per onderdeel: ' + $lines.Count)
    foreach ($line in $lines) { Assert-True (([string] $line) -cmatch '\A[\x20-\x7e]{1,380}\z') ('ASCII en niet te lang: ' + $line) }
    $text = $lines -join "`n"
    Assert-True ($text -match 'momentopname begin' -and $text -match 'AppIDSvc Running/Auto, proces 4321 gestart -30\.0s') 'de dienst en de starttijd van haar proces ten opzichte van het begin'
    Assert-True ($text -match 'stuurprogramma appid Running, applockerfltr Stopped') 'de stuurprogramma''s'
    Assert-True ($text -match '7036 van Application Identity .*running -20\.0s') 'de melding 7036'
    Assert-True ($text -match '8001 \(melding, telt niet als bewijs\): \+4\.0s' -and $text -match '8000 \(niet omgezet\): geen') 'de 8001 en 8000'
    Assert-True ($text -match 'Exe\.AppLocker 24222 B \+4\.5s') 'de omgezette bestanden'
    Assert-True ($text -match 'bewijs \(de bestanden Appx, Exe, Msi en Script nieuwer dan het begin\): ontbreekt: Appx\.AppLocker, Msi\.AppLocker, Script\.AppLocker') 'het bewijs: welke bestanden nog ontbreken'
    Assert-True ($text -match 'taak PolicyConverter: Disabled, laatste run geen, resultaat 267011') 'de taak'
    Assert-True ($text -match 'Srp\\Gp: RuleCount:DWord:4 LastGpNotifyTime:QWord:8; RuleCount 13' -and $text -match 'SrpV2: Exe modus=0 regels=2 grootste=21145 ; Dll afwezig') 'Srp\Gp en SrpV2: namen, soorten en lengtes'
    Assert-True ($text -match 'Registry\.pol \(machine\): 52000 B, gewijzigd -5\.0s, 40 regels \(REG_NONE 12, SrpV2 12\)' -and $text -match 'gpt\.ini \(machine\): versie 131074, 3 extensies') 'Registry.pol en gpt.ini'
    Assert-True ($text -notmatch '<|FilePathRule|Condition') 'nooit de inhoud van een regel van het beleid'
    Assert-Equal 0 $world.Calls.Count 'alleen lezen: geen enkele actie'

    $broken = New-ProofWorld -Scenario @{ serviceThrows = $true; scmThrows = $true; eventsThrow = $true; filesThrow = $true; taskThrows = $true; srpThrows = $true; policyFilesThrows = $true }
    $pb = New-ProofProviders -World $broken
    $brokenLines = @(Get-RiseAppLockerSnapshot -Label 'stuk' -Since $broken.Start -Providers $pb)
    $brokenText = $brokenLines -join "`n"
    foreach ($part in 'dienst: niet te lezen \(Win32_Service', '7036: niet te lezen', '8000 en 8001: niet te lezen', 'omgezette bestanden: niet te lezen', 'taak PolicyConverter: niet te lezen', 'Srp\\Gp en SrpV2: niet te lezen', 'Registry\.pol en gpt\.ini: niet te lezen') {
        Assert-True ($brokenText -match $part) ('een haak die faalt geeft niet te lezen: ' + $part)
    }
}

Invoke-ImageTest -Name 'AppLocker-bewijs: elke herstelstap doet wat hij zegt, in de volgorde van de haken, en zonder -Apply is het een plan' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    $plan = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p
    Assert-True ($plan.Ok -and $plan.Detail -ceq 'plan' -and $world.Calls.Count -eq 0) 'zonder -Apply verandert niets'

    $task = Invoke-RiseAppLockerRepairStep -Step 'converter-task' -Providers $p -Apply
    Assert-True ($task.Ok -and $task.Detail -ceq 'aanzetten ok; starten ok') ('converter-task: ' + $task.Detail)
    Assert-Equal 'EnableConverter,StartConverter' ($world.Calls -join ',') 'eerst aanzetten, dan starten'

    $world.Calls.Clear()
    $restart = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p -Apply
    Assert-True ($restart.Ok -and $restart.Detail -match '\Aherstart uitgevoerd: pid 4321 -> 4322; sc stop 0; sc start 0; taak ok; gpupdate 0\z') ('service-restart: ' + $restart.Detail)
    Assert-Equal 'StopService AppIDSvc,StartService AppIDSvc,EnableConverter,StartConverter,GroupPolicyRefresh' ($world.Calls -join ',') 'stop, start, dan de taak en gpupdate (een verse service zet pas na ongeveer twee minuten om, en een ongewijzigd beleid alleen na een melding van het groepsbeleid)'
    Assert-True ($world.Sleeps -ge 1) 'tussen de start en de taak wacht het even'
    Assert-Equal 4322 $world.ProcId 'de service draait nu in een ander proces'

    $world.Calls.Clear()
    $gp = Invoke-RiseAppLockerRepairStep -Step 'gpupdate' -Providers $p -Apply
    Assert-True ($gp.Ok -and $gp.Detail -ceq 'afsluitcode 0') ('gpupdate: ' + $gp.Detail)
    Assert-Equal 'GroupPolicyRefresh' ($world.Calls -join ',') 'alleen gpupdate'

    # start-service: een draaiende service blijft draaien; een gestopte wordt gestart.
    $world.Calls.Clear()
    $stopped = New-ProofWorld -Scenario @{ service = 'Stopped' }
    $ps = New-ProofProviders -World $stopped
    $start = Invoke-RiseAppLockerRepairStep -Step 'start-service' -Providers $ps -Apply
    Assert-True ($start.Ok -and $start.Detail -match 'sc start 0; dienst Running') ('start-service: ' + $start.Detail)
    Assert-Equal 'Running' $stopped.Service 'de dienst draait'

    # Mislukkingen: sc.exe geeft een foutcode, gooit een fout, de dienst komt niet terug, gpupdate faalt, de taak is er niet.
    $cases = @(
        @{ Name = 'start-service: sc start geeft 5 en de dienst blijft gestopt'; Step = 'start-service'; Scenario = @{ service = 'Stopped'; startFails = 5 }; Ok = $false; Detail = 'sc start 5; dienst Stopped' },
        @{ Name = 'start-service: sc start gooit een fout'; Step = 'start-service'; Scenario = @{ service = 'Stopped'; startFails = 'throw' }; Ok = $false; Detail = 'sc start fout: sc.exe weigert; dienst Stopped' },
        @{ Name = 'service-restart: elke manier om te stoppen mislukt, de dienst draait door in hetzelfde proces'; Step = 'service-restart'; Scenario = @{ stopFails = 5; forceStopFails = $true; netStopFails = 2; startFails = 5 }; Ok = $false; Detail = 'NIET uitgevoerd: pid 4321 gelijk; sc stop 5; force fout: Stop-Service: toegang geweigerd; net stop 2' },
        @{ Name = 'service-restart: stop gooit een fout en de dienst start niet meer'; Step = 'service-restart'; Scenario = @{ stopFails = 'throw'; forceStopFails = $true; netStopFails = 'throw'; service = 'Stopped'; startFails = 5 }; Ok = $false; Detail = 'NIET uitgevoerd: dienst draait niet; sc stop fout: sc.exe weigert' },
        @{ Name = 'converter-task: de taak start niet'; Step = 'converter-task'; Scenario = @{ converterFails = 'start' }; Ok = $false; Detail = 'aanzetten ok; starten fout: toegang geweigerd' },
        @{ Name = 'converter-task: aanzetten en starten mislukken'; Step = 'converter-task'; Scenario = @{ converterFails = 'enable' }; Ok = $false; Detail = 'aanzetten fout: toegang geweigerd; starten fout: toegang geweigerd' },
        @{ Name = 'gpupdate: afsluitcode 1'; Step = 'gpupdate'; Scenario = @{ gpupdateFails = 1 }; Ok = $false; Detail = 'afsluitcode 1' },
        @{ Name = 'gpupdate: gooit een fout'; Step = 'gpupdate'; Scenario = @{ gpupdateFails = 'throw' }; Ok = $false; Detail = 'fout: gpupdate niet te starten' }
    )
    foreach ($case in $cases) {
        $fw = New-ProofWorld -Scenario $case.Scenario
        $pf = New-ProofProviders -World $fw
        $result = Invoke-RiseAppLockerRepairStep -Step $case.Step -Providers $pf -Apply
        Assert-True ($result.Ok -eq $case.Ok) ($case.Name + ': Ok ' + $case.Ok + ' (' + $result.Detail + ')')
        Assert-True ($result.Detail.Contains($case.Detail)) ($case.Name + ': detail "' + $result.Detail + '" bevat "' + $case.Detail + '"')
        Assert-True ($result.Detail -cmatch '\A[\x20-\x7e]{0,160}\z') ($case.Name + ': ASCII en hoogstens 160 tekens')
    }
    $unknown = $false
    try { [void] (Invoke-RiseAppLockerRepairStep -Step 'herstart-de-vm' -Providers $p -Apply) } catch { $unknown = $true }
    Assert-True $unknown 'een andere stap (zoals de herstart van de VM) kent het script niet: die doet de engine of de pipeline'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: service-restart is alleen ok als het proces een ander proces is geworden; sc stop 1051 gaat naar Stop-Service -Force en net stop /y, met de afhankelijke services daarna weer gestart' -Action {
    # sc stop weigert met 1051 zolang een afhankelijke service draait (de Azure-VM van 2026.12.7): Stop-Service -Force stopt eerst die service.
    $world = New-ProofWorld -Scenario @{ dependents = @('SvcA', 'SvcB') }
    $p = New-ProofProviders -World $world
    $restart = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p -Apply
    Assert-True $restart.Ok ('de herstart lukte via Stop-Service -Force: ' + $restart.Detail)
    Assert-True ($restart.Detail -match '\Aherstart uitgevoerd: pid 4321 -> 4322; sc stop 1051; force ok; sc start 0; afhankelijk SvcA,SvcB weer gestart; taak ok; gpupdate 0\z') ('detail: ' + $restart.Detail)
    Assert-Equal 'StopService AppIDSvc,ForceStopService AppIDSvc,StartService AppIDSvc,StartServices SvcA,SvcB,EnableConverter,StartConverter,GroupPolicyRefresh' ($world.Calls -join ',') 'eerst sc stop, dan Stop-Service -Force, de service starten, de afhankelijke services starten, dan de taak en gpupdate'

    # Faalt Stop-Service -Force ook, dan net stop /y.
    $world2 = New-ProofWorld -Scenario @{ dependents = @('SvcA'); forceStopFails = $true }
    $p2 = New-ProofProviders -World $world2
    $restart2 = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p2 -Apply
    Assert-True ($restart2.Ok -and $restart2.Detail -match 'sc stop 1051; force fout: Stop-Service: toegang geweigerd; net stop 0; sc start 0; afhankelijk SvcA weer gestart') ('net stop /y: ' + $restart2.Detail)
    Assert-Equal 'StopService AppIDSvc,ForceStopService AppIDSvc,NetStopService AppIDSvc,StartService AppIDSvc,StartServices SvcA,EnableConverter,StartConverter,GroupPolicyRefresh' ($world2.Calls -join ',') 'sc stop, Stop-Service -Force, net stop, start, afhankelijke services, taak, gpupdate'

    # Een afhankelijke service die niet terugkomt, staat in het detail.
    $world3 = New-ProofWorld -Scenario @{ dependents = @('SvcA'); startServicesFails = $true }
    $p3 = New-ProofProviders -World $world3
    $restart3 = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p3 -Apply
    Assert-True ($restart3.Ok -and $restart3.Detail.Contains('afhankelijk SvcA NIET allemaal gestart')) ('een afhankelijke service die niet start: ' + $restart3.Detail)

    # Dezelfde proces-id na een stop die niet lukte: NIET uitgevoerd, de service wordt niet gestart en de taak niet aangeraakt.
    $world4 = New-ProofWorld -Scenario @{ stopFails = 1051; forceStopFails = $true; netStopFails = 2 }
    $p4 = New-ProofProviders -World $world4
    $restart4 = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p4 -Apply
    Assert-True (-not $restart4.Ok -and $restart4.Detail.StartsWith('NIET uitgevoerd: pid 4321 gelijk')) ('geen herstart: ' + $restart4.Detail)
    Assert-Equal 'StopService AppIDSvc,ForceStopService AppIDSvc,NetStopService AppIDSvc' ($world4.Calls -join ',') 'alleen de pogingen om te stoppen; geen start en geen taak'

    # Een hergebruikt proces-id met een nieuwe starttijd is wel een herstart.
    $world5 = New-ProofWorld -Scenario @{ keepPid = $true }
    $p5 = New-ProofProviders -World $world5
    $restart5 = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p5 -Apply
    Assert-True ($restart5.Ok -and $restart5.Detail.StartsWith('herstart uitgevoerd: pid 4321 -> 4321')) ('hetzelfde id maar een nieuwe starttijd: ' + $restart5.Detail)

    # De namen van de afhankelijke services zijn niet te lezen: de herstart gaat door zonder ze.
    $world6 = New-ProofWorld -Scenario @{ dependentsThrow = $true }
    $p6 = New-ProofProviders -World $world6
    $restart6 = Invoke-RiseAppLockerRepairStep -Step 'service-restart' -Providers $p6 -Apply
    Assert-True ($restart6.Ok -and $restart6.Detail -notmatch 'afhankelijk') 'zonder lijst gaat de herstart gewoon door'

    # De wachttijd na een stap: 150 seconden na een herstart die echt gebeurde, kort na een stap die niets deed, anders 40.
    Assert-Equal 150 (Get-RiseAppLockerStepWait -Step 'service-restart' -Ok $true) 'na een echte herstart minstens 150 seconden (een verse service zet pas na 110 tot 130 seconden om)'
    Assert-Equal 10 (Get-RiseAppLockerStepWait -Step 'service-restart' -Ok $false) 'na een herstart die niet gebeurde maar 10 seconden'
    Assert-Equal 40 (Get-RiseAppLockerStepWait -Step 'converter-task' -Ok $true) 'een gewone stap 40 seconden'
    Assert-Equal 40 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $true -ServiceAgeSeconds 600) 'gpupdate op een oude service 40 seconden'
    Assert-Equal 130 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $true -ServiceAgeSeconds 10) 'gpupdate op een verse service: wachten tot ze 140 seconden draait'
    Assert-Equal 140 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $true -ServiceAgeSeconds 0) 'een service die net start: wachten tot ze 140 seconden draait'
    Assert-Equal 10 (Get-RiseAppLockerStepWait -Step 'converter-task' -Ok $false) 'een stap die niets deed 10 seconden'
    Assert-Equal 60 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $true -ServiceAgeSeconds 600 -StepWaitSeconds 60) 'de kanarie wacht 60 seconden na een gewone stap'
    Assert-Equal 5 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $false -StepWaitSeconds 5) 'nooit langer dan de gewone wachttijd'
    Assert-Equal 'converter-task,gpupdate,service-restart' ((Get-RiseAppLockerLadder) -join ',') 'de volgorde van de ladder (een plaats): de taak, gpupdate, de herstart van de service'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: is het beleid al omgezet, dan is het bewijs applied en doet de ladder niets' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    foreach ($name in 'Appx.AppLocker', 'Dll.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $world -Name $name -Time $world.Start.AddSeconds(3) }
    $result = Invoke-Proof -World $world -Providers $p -Apply
    Assert-True ($result.Ok -and $result.Code -ceq 'applied' -and $result.Via -ceq 'bestanden') ('applied: ' + $result.Code)
    Assert-Equal 0 @($result.Steps).Count 'geen herstelstap'
    Assert-Equal 0 $world.Calls.Count 'geen actie op de machine'
    Assert-Equal 0 $world.Sleeps 'geen seconde gewacht'

    # Zonder -Apply is het een controle: alleen lezen.
    $world2 = New-ProofWorld
    $p2 = New-ProofProviders -World $world2
    $plain = Invoke-Proof -World $world2 -Providers $p2
    Assert-True (-not $plain.Ok -and $plain.Code -ceq 'applocker-not-applied') 'zonder omzetting en zonder -Apply: applocker-not-applied'
    Assert-Equal 0 $world2.Calls.Count 'zonder -Apply geen enkele actie'
    Assert-Equal 0 $world2.Sleeps 'en geen wachttijd'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: de omzetting komt binnen de wachttijd (een verse service), zonder herstelstap' -Action {
    $world = New-ProofWorld -Scenario @{ convertAtSeconds = 14 }
    $p = New-ProofProviders -World $world
    $result = Invoke-Proof -World $world -Providers $p -Apply
    Assert-True ($result.Ok -and $result.Code -ceq 'applied') ('applied: ' + $result.Code)
    Assert-Equal 0 @($result.Steps).Count 'geen herstelstap'
    Assert-Equal 0 $world.Calls.Count 'geen actie op de machine'
    Assert-True ($result.Seconds -ge 14 -and $result.Seconds -le 18) ('na ongeveer 14 seconden: ' + $result.Seconds)

    # De bestanden zijn genoeg, ook zonder een melding 8001.
    $world2 = New-ProofWorld -Scenario @{ convertAtSeconds = 6; convertVia = 'files' }
    $p2 = New-ProofProviders -World $world2
    $result2 = Invoke-Proof -World $world2 -Providers $p2 -Apply
    Assert-True ($result2.Ok -and $result2.Code -ceq 'applied' -and $result2.Via -ceq 'bestanden') 'de bestanden zijn bewijs, een melding is niet nodig'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: een omzetting die alleen als 8001 in het logboek staat (zoals op de trage VM van 2026.12.6) is geen bewijs: de ladder, en daarna applocker-conversion-failed' -Action {
    $world = New-ProofWorld -Scenario @{ convertAtSeconds = 5; convertVia = '8001' }
    $p = New-ProofProviders -World $world
    $result = Invoke-Proof -World $world -Providers $p -Apply
    Assert-Equal 2 $world.Events.Count 'de nepwereld logde twee meldingen 8001'
    Assert-True (-not $result.Ok -and $result.Code -ceq 'applocker-conversion-failed') ('geen bewijs zonder bestanden: ' + $result.Code)
    Assert-Equal 'converter-task,gpupdate,service-restart' (@($result.Steps | ForEach-Object { $_.Step }) -join ',') 'de hele ladder is gedaan'
    Assert-Equal 0 $world.Files.Count 'er is geen bestand geschreven'

    # Schrijft een stap van de ladder daarna wel de bestanden, dan is dat bewijs, ook als er al eerder een 8001 was.
    $healing = New-ProofWorld -Scenario @{ convertAtSeconds = 5; convertVia = '8001' }
    $ph = New-ProofProviders -World $healing
    $ph['StopService'] = { param($Name) [void] $healing.Calls.Add('StopService ' + $Name); $healing.Service = 'Stopped'; foreach ($file in 'Appx.AppLocker', 'Exe.AppLocker', 'Msi.AppLocker', 'Script.AppLocker') { Set-ProofFile -World $healing -Name $file -Time $healing.Clock.AddSeconds(0.5) }; return 0 }.GetNewClosure()
    $repaired = Invoke-Proof -World $healing -Providers $ph -Apply
    Assert-True ($repaired.Ok -and $repaired.Code -ceq 'repaired-service-restart' -and $repaired.Via -ceq 'bestanden') ('de stap die de bestanden schrijft herstelt: ' + $repaired.Code)
    Assert-Equal 'converter-task,gpupdate,service-restart' (@($repaired.Steps | ForEach-Object { $_.Step }) -join ',') 'tot en met die stap'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: een gestopte service wordt eerst gestart, en komt de omzetting daarna, dan is de code repaired-start-service' -Action {
    $world = New-ProofWorld -Scenario @{ service = 'Stopped'; convertOn = 'StartService' }
    $p = New-ProofProviders -World $world
    $result = Invoke-Proof -World $world -Providers $p -Apply
    Assert-True ($result.Ok -and $result.Code -ceq 'repaired-start-service') ('repaired-start-service: ' + $result.Code)
    Assert-Equal 'start-service' (@($result.Steps | ForEach-Object { $_.Step }) -join ',') 'een stap'
    Assert-Equal 'StartService AppIDSvc' ($world.Calls -join ',') 'alleen de service is gestart'

    # Een gestopte service die niet start en nooit omzet: de ladder loopt volledig en de uitkomst is applocker-service-failed. De herstart die mislukte (de service staat nog stil) wordt gevolgd door een nieuwe poging om te starten.
    $world2 = New-ProofWorld -Scenario @{ service = 'Stopped'; startFails = 5; stopFails = 5 }
    $p2 = New-ProofProviders -World $world2
    $result2 = Invoke-Proof -World $world2 -Providers $p2 -Apply
    Assert-True (-not $result2.Ok -and $result2.Code -ceq 'applocker-service-failed') ('de service draait niet: ' + $result2.Code)
    Assert-Equal 'start-service,converter-task,gpupdate,service-restart,start-service' (@($result2.Steps | ForEach-Object { $_.Step }) -join ',') 'start-service, de hele ladder en na de herstart die de service stil liet nog een keer starten'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: de ladder loopt in volgorde en stopt bij de eerste stap waarna de omzetting er is' -Action {
    $restartCalls = 'StopService AppIDSvc,StartService AppIDSvc,EnableConverter,StartConverter,GroupPolicyRefresh'
    foreach ($case in @(
            @{ On = 'StartConverter'; Code = 'repaired-converter-task'; Steps = 'converter-task'; Calls = 'EnableConverter,StartConverter' },
            @{ On = 'GroupPolicyRefresh'; Code = 'repaired-gpupdate'; Steps = 'converter-task,gpupdate'; Calls = 'EnableConverter,StartConverter,GroupPolicyRefresh' },
            @{ On = 'StopService'; Code = 'repaired-service-restart'; Steps = 'converter-task,gpupdate,service-restart'; Calls = ('EnableConverter,StartConverter,GroupPolicyRefresh,' + $restartCalls) })) {
        # De taak start in de eerste stap altijd, maar de omzetting laat zich alleen door de gekozen haak veroorzaken: StartConverter doet in de andere gevallen niets meer dan de aanroep onthouden.
        $world = New-ProofWorld -Scenario @{ convertOn = $case.On }
        $p = New-ProofProviders -World $world
        if ($case.On -ne 'StartConverter') {
            $p['StartConverter'] = { [void] $world.Calls.Add('StartConverter') }.GetNewClosure()
        }
        $result = Invoke-Proof -World $world -Providers $p -Apply
        Assert-True ($result.Ok -and $result.Code -ceq $case.Code) ($case.On + ': ' + $result.Code)
        Assert-Equal $case.Steps (@($result.Steps | ForEach-Object { $_.Step }) -join ',') ($case.On + ': de stappen tot en met de stap die hielp')
        Assert-Equal $case.Calls ($world.Calls -join ',') ($case.On + ': de aanroepen, daarna niets meer')
        $afters = @($result.Steps | ForEach-Object { [double] $_.After })
        for ($i = 1; $i -lt $afters.Count; $i++) { Assert-True ($afters[$i] -gt $afters[$i - 1]) ($case.On + ': de stappen volgen elkaar op in de tijd') }
    }
}

Invoke-ImageTest -Name 'AppLocker-bewijs: blijft de omzetting uit, dan mislukt het bewijs na de hele ladder, begrensd in tijd, zonder fout' -Action {
    $world = New-ProofWorld
    $p = New-ProofProviders -World $world
    $result = Invoke-Proof -World $world -Providers $p -Apply
    Assert-True (-not $result.Ok -and $result.Code -ceq 'applocker-conversion-failed') ('applocker-conversion-failed: ' + $result.Code)
    Assert-Equal 'converter-task,gpupdate,service-restart' (@($result.Steps | ForEach-Object { $_.Step }) -join ',') 'de hele ladder, in volgorde'
    Assert-True (@($result.Steps | Where-Object { -not $_.Ok }).Count -eq 0) 'elke stap zelf lukte'
    # 25 seconden wachten, converter-task met 40 seconden, gpupdate met wachten tot de service 140 seconden draait (zij draaide al 97) en een echte herstart met 150 seconden, plus wat de stappen zelf kosten.
    Assert-True ($result.Seconds -ge 255 -and $result.Seconds -le 285) ('begrensd in tijd: ' + $result.Seconds + ' seconden')
    Assert-True ($world.Sleeps -lt 400) 'het aantal pogingen is begrensd'

    # Een eigen ladder en eigen wachttijden worden gevolgd.
    $world2 = New-ProofWorld
    $p2 = New-ProofProviders -World $world2
    $custom = Invoke-Proof -World $world2 -Providers $p2 -Apply -Ladder @('converter-task') -Initial 6 -StepWait 10 -Poll 2
    Assert-Equal 'converter-task' (@($custom.Steps | ForEach-Object { $_.Step }) -join ',') 'alleen de gekozen stap'
    Assert-True ($custom.Seconds -ge 16 -and $custom.Seconds -le 20) ('6 seconden wachten, de stap, 10 seconden wachten: ' + $custom.Seconds)

    # Na gpupdate wacht het bewijs tot de service 140 seconden draait: een melding van het groepsbeleid wacht op een verse service tot haar eerste omzetting (gemeten: 117 seconden na de start). Een oude service: 40 seconden.
    foreach ($case in @(@{ Age = 600; Min = 40; Max = 46 }, @{ Age = 11; Min = 124; Max = 132 }, @{ Age = 100; Min = 40; Max = 46 })) {
        $ageWorld = New-ProofWorld -Scenario @{ serviceAge = $case.Age }
        $pa = New-ProofProviders -World $ageWorld
        $aged = Invoke-Proof -World $ageWorld -Providers $pa -Apply -Ladder @('gpupdate') -Initial 2 -StepWait 40 -Poll 2
        $gpWait = $aged.Seconds - 2
        Assert-True ($gpWait -ge $case.Min -and $gpWait -le $case.Max) ('een service van ' + $case.Age + ' seconden oud: na gpupdate ' + $gpWait + ' seconden wachten (' + $case.Min + ' tot ' + $case.Max + ')')
    }
    # De leeftijd van de service is niet te lezen: voorzichtig, 150 seconden.
    $unknownWorld = New-ProofWorld -Scenario @{ serviceThrows = $true }
    $unknownWorld.Service = 'Running'
    $pu = New-ProofProviders -World $unknownWorld
    Assert-True ($null -eq (Get-RiseAppLockerServiceAge -Providers $pu)) 'zonder leesbare service is de leeftijd onbekend'
    Assert-Equal 150 (Get-RiseAppLockerStepWait -Step 'gpupdate' -Ok $true -ServiceAgeSeconds $null) 'een onbekende leeftijd: 150 seconden na gpupdate'

    # Haken die falen veranderen niets aan het besluit en geven geen uitzondering.
    $world3 = New-ProofWorld -Scenario @{ serviceThrows = $true; scmThrows = $true; eventsThrow = $true; filesThrow = $true; taskThrows = $true; srpThrows = $true; policyFilesThrows = $true; converterFails = 'enable'; stopFails = 'throw'; startFails = 'throw'; gpupdateFails = 'throw' }
    $p3 = New-ProofProviders -World $world3
    $threw = $false
    $broken = $null
    try { $broken = Invoke-Proof -World $world3 -Providers $p3 -Apply -Initial 4 -StepWait 4 } catch { $threw = $true }
    Assert-True (-not $threw) 'geen uitzondering, ook niet als elke haak faalt'
    Assert-True (-not $broken.Ok -and $broken.Code -cmatch '\A[a-z0-9-]{1,48}\z') ('een mislukt bewijs met een geldige code: ' + $broken.Code)
    Assert-True ($broken.Code -ceq 'applocker-service-failed') 'de dienst is niet te lezen, dus niet aan het draaien'
}

Invoke-ImageTest -Name 'AppLocker-bewijs: alles wat gebeurt staat in het logboek van de eerste start, in ASCII, met tijden ten opzichte van het begin' -Action {
    $workspace = New-RuntimeWorkspace
    $previousRoot = Get-RiseRoot
    try {
        Set-RiseRoot -Path (Join-Path $workspace 'RISE')
        Start-RiseLog -Name 'first-boot'
        $world = New-ProofWorld -Scenario @{ convertOn = 'StopService' }
        $p = New-ProofProviders -World $world
        $result = Invoke-Proof -World $world -Providers $p -Apply
        Stop-RiseLog
        Assert-True ($result.Ok -and $result.Code -ceq 'repaired-service-restart') ('repaired-service-restart: ' + $result.Code)
        $log = [IO.File]::ReadAllText((Join-Path $workspace 'RISE\logs\first-boot.log'))
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'het logboek is ASCII'
        foreach ($part in 'applocker: bewijs van de omzetting sinds 2026-12-25T12:00:00Z', 'applocker: momentopname begin', 'applocker: geen omzetting na 25 seconden; de herstelladder: converter-task, gpupdate, service-restart',
            'applocker: geen omgezette bestanden die nieuw genoeg zijn \(ontbreekt: Appx\.AppLocker, Exe\.AppLocker, Msi\.AppLocker, Script\.AppLocker\); 8001 gezien sinds het begin: 0 \(een melding bewijst de omzetting niet\)',
            'applocker: stap converter-task: ok \(aanzetten ok; starten ok\)', 'applocker: stap gpupdate: ok \(afsluitcode 0\)', 'applocker: wachttijd na herstelstap gpupdate: [0-9]+ seconden \(de service draait [0-9]+ seconden\)',
            'applocker: stap service-restart: ok \(herstart uitgevoerd: pid 4321 -> 4322; sc stop 0; sc start 0; taak ok; gpupdate 0\)', 'applocker: wachttijd na herstelstap service-restart: 150 seconden',
            'applocker: momentopname na service-restart', 'applocker: bewijs geleverd: repaired-service-restart na [0-9]+ seconden \(omgezet via bestanden \+[0-9.]+s\)') {
            Assert-True ($log -match $part) ('het logboek noemt: ' + $part)
        }
        $failedWorld = New-ProofWorld -Scenario @{ convertAtSeconds = 3; convertVia = '8001' }
        $pf = New-ProofProviders -World $failedWorld
        Start-RiseLog -Name 'first-boot-2'
        $failed = Invoke-Proof -World $failedWorld -Providers $pf -Apply
        Stop-RiseLog
        $log2 = [IO.File]::ReadAllText((Join-Path $workspace 'RISE\logs\first-boot-2.log'))
        Assert-True ($log2 -match '\[ERROR\] .*applocker: bewijs NIET geleverd: applocker-conversion-failed') 'een mislukt bewijs staat als ERROR'
        Assert-True ($log2 -match '\[WARN\] .*applocker: geen omzetting na 25 seconden') 'het begin van de ladder staat als WARN'
        Assert-True ($log2 -match '\[WARN\] .*applocker: geen omgezette bestanden die nieuw genoeg zijn .*8001 gezien sinds het begin: 2 ') 'twee meldingen 8001 zonder bestanden staan in het logboek, met de opmerking dat ze niets bewijzen'
    }
    finally {
        Stop-RiseLog
        Set-RiseRoot -Path $previousRoot
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'AppLocker-bewijs: New-RiseAppLockerProofRecord maakt het record voor first-boot.json (proven of pending-after-restart) met tijden, begrensde ASCII-tekst en alleen bekende stappen' -Action {
    $since = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', 'Utc')
    $proof = [pscustomobject]@{ Ok = $true; Code = 'repaired-gpupdate'; Via = 'bestanden'; Seconds = 104; Time = $since.AddSeconds(100); Steps = @(
            [pscustomobject]@{ Step = 'converter-task'; Ok = $true; Detail = 'aanzetten ok; starten ok'; After = 25.6 },
            [pscustomobject]@{ Step = 'gpupdate'; Ok = $true; Detail = ('x' * 400); After = 100.2 },
            [pscustomobject]@{ Step = 'herstart-de-vm'; Ok = $true; Detail = 'x'; After = 1 }) }
    $record = New-RiseAppLockerProofRecord -Proof $proof -Since $since -Finished $since.AddSeconds(104)
    Assert-Equal 'proven' $record.result 'een bewijs is proven'
    Assert-Equal 'repaired-gpupdate|bestanden' ($record.code + '|' + $record.via) 'code en via'
    Assert-Equal '2026-12-25T12:00:00Z|2026-12-25T12:01:44Z|2026-12-25T12:01:40Z' ($record.since + '|' + $record.finished + '|' + $record.convertedTime) 'de tijden: begin, einde en het moment van het laatste bestand'
    Assert-Equal 104 $record.seconds 'de duur'
    Assert-Equal 'converter-task,gpupdate' (@($record.steps | ForEach-Object { $_.step }) -join ',') 'een stap die het script niet kent (de herstart van de VM) valt weg'
    Assert-Equal 26 $record.steps[0].after 'de tijd van een stap in hele seconden'
    Assert-True ($record.steps[1].detail.Length -le 160 -and $record.steps[1].detail -cmatch '\A[\x20-\x7e]*\z') 'het detail is ASCII en hoogstens 160 tekens'

    $pending = New-RiseAppLockerProofRecord -Proof ([pscustomobject]@{ Ok = $false; Code = 'Geen Code'; Via = ''; Seconds = 5000 }) -Since $since -Finished $since.AddSeconds(5000)
    Assert-Equal 'pending-after-restart|applocker-proof-error' ($pending.result + '|' + $pending.code) 'zonder bewijs en met een ongeldige code: pending-after-restart en applocker-proof-error'
    Assert-True ($null -eq $pending.convertedTime -and $pending.seconds -eq 3600 -and @($pending.steps).Count -eq 0) 'geen tijd van omzetting, de duur begrensd op 3600 en geen stappen'
}

Invoke-ImageTest -Name 'Kanarie bij het opstarten: de staat (New-RiseEnforcementState en Write-RiseEnforcementState) volgt het schema, bevat geen geheim en wordt beschermd' -Action {
    $workspace = New-RuntimeWorkspace
    $previousRoot = Get-RiseRoot
    try {
        Set-RiseRoot -Path (Join-Path $workspace 'RISE')
        New-Item -ItemType Directory -Path (Join-Path $workspace 'RISE\state') -Force | Out-Null
        $boot = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', 'Utc')
        $started = $boot.AddSeconds(50)
        $ladder = @(
            [pscustomobject]@{ step = 'converter-task'; ok = $true; after = 63.4; detail = 'aanzetten ok; starten ok' },
            [pscustomobject]@{ step = 'service-restart'; ok = $false; after = 130; detail = ('x' * 400) + [char] 233 })
        $record = New-RiseEnforcementState -Phase boot -State blocked -BootTime $boot -StartedTime $started -Time $boot.AddSeconds(200) -Attempts 9 -BlockedAfterSeconds 187.6 -RepairedBy 'service-restart' -Ladder $ladder -Diagnose ('launcher ok' + [char] 233)
        $json = $record | ConvertTo-Json -Depth 6 -Compress
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'enforcement-state.schema.json').Count 'geldig volgens enforcement-state.schema.json'
        Assert-Equal 188 $record['blockedAfterSeconds'] 'afgerond op hele seconden'
        Assert-Equal 'service-restart' $record['repairedBy'] 'welke stap herstelde'
        Assert-Equal 63 $record['ladder'][0]['after'] 'de tijd van een stap is een geheel getal'
        Assert-True ($record['ladder'][1]['detail'].Length -le 160 -and $record['ladder'][1]['detail'] -cmatch '\A[\x20-\x7e]*\z') 'het detail is ASCII en hoogstens 160 tekens'
        Assert-Equal 'launcher ok?' $record['diagnose'] 'een teken buiten ASCII wordt een vraagteken'

        $running = New-RiseEnforcementState -State running -BootTime $boot -StartedTime $started -Time $started
        Assert-True ($null -eq $running['blockedAfterSeconds'] -and $null -eq $running['repairedBy'] -and @($running['ladder']).Count -eq 0) 'running: geen blokkade, geen herstel, geen stappen'
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json ($running | ConvertTo-Json -Depth 6 -Compress) -SchemaFile 'enforcement-state.schema.json').Count 'running is ook geldig'

        $protected = New-Object System.Collections.Generic.List[string]
        $protector = { param($Path) [void] $protected.Add([IO.Path]::GetFileName($Path)) }.GetNewClosure()
        Write-RiseEnforcementState -Record $record -Protector $protector
        $path = Join-Path $workspace 'RISE\state\enforcement.json'
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) 'state\enforcement.json is geschreven'
        Assert-Equal 'enforcement.json' ($protected -join ',') 'en beschermd (alleen SYSTEM en beheerders schrijven)'
        $read = Read-RiseJsonSafe -Path $path
        Assert-Equal 'blocked' $read.state 'terug te lezen'
        Assert-True (([IO.File]::ReadAllText($path)) -cmatch '\A[\x20-\x7e\r\n]+\z') 'het bestand is ASCII'
        Assert-True ((Test-RiseEnforcementProven -State $read -BootTime $boot).Proven) 'de probe-check: bewezen voor deze opstart'
        Assert-True ((Test-RiseEnforcementProven -State $read -BootTime $boot.AddSeconds(4)).Proven) 'met vijf seconden speling'
        Assert-True (-not (Test-RiseEnforcementProven -State $read -BootTime $boot.AddMinutes(10)).Proven) 'niet bewezen voor een latere opstart'
        Assert-Equal 'applocker-proof-pending' (Test-RiseEnforcementProven -State $read -BootTime $boot.AddMinutes(10)).Code 'met de reden wachten'

        $badState = $false
        try { [void] (New-RiseEnforcementState -State 'bijna' -BootTime $boot -StartedTime $started -Time $started) } catch { $badState = $true }
        Assert-True $badState 'een onbekende staat wordt geweigerd'
        $badPhase = $false
        try { [void] (New-RiseEnforcementState -Phase 'ergens' -State 'blocked' -BootTime $boot -StartedTime $started -Time $started) } catch { $badPhase = $true }
        Assert-True $badPhase 'een onbekende fase wordt geweigerd'
    }
    finally {
        Set-RiseRoot -Path $previousRoot
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Taak RISE Boot Canary: XML bij elke opstart, als SYSTEM, met de call-operator en zonder -File, een tijdslimiet en zonder herstart bij een fout' -Action {
    $xmlText = New-RiseBootCanaryTaskXml
    Assert-True ($xmlText -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($xmlText.Substring($xmlText.IndexOf('<Task')))
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    Assert-True ($null -ne $xml.SelectSingleNode('//t:Triggers/t:BootTrigger', $namespace)) 'start bij het opstarten'
    Assert-Equal 'PT45S' $xml.SelectSingleNode('//t:BootTrigger/t:Delay', $namespace).InnerText 'vertraagd, na de eerste start (30 seconden)'
    Assert-Equal 'S-1-5-18' $xml.SelectSingleNode('//t:Principal/t:UserId', $namespace).InnerText 'SYSTEM'
    Assert-Equal 'HighestAvailable' $xml.SelectSingleNode('//t:Principal/t:RunLevel', $namespace).InnerText 'hoogste rechten'
    Assert-Equal 'PT30M' $xml.SelectSingleNode('//t:ExecutionTimeLimit', $namespace).InnerText 'tijdslimiet'
    Assert-Equal 'IgnoreNew' $xml.SelectSingleNode('//t:MultipleInstancesPolicy', $namespace).InnerText 'nooit twee tegelijk'
    Assert-True ($null -eq $xml.SelectSingleNode('//t:RestartOnFailure', $namespace)) 'geen nieuwe pogingen bij een fout: de probe meldt het'
    Assert-Equal 'false' $xml.SelectSingleNode('//t:StartWhenAvailable', $namespace).InnerText 'geen inhaalrun na een gemiste start'
    Assert-Equal 'true' $xml.SelectSingleNode('//t:Settings/t:Enabled', $namespace).InnerText 'aan; de taak zet zichzelf nooit uit'
    $arguments = [string] $xml.SelectSingleNode('//t:Exec/t:Arguments', $namespace).InnerText
    Assert-True ($arguments.StartsWith('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\acceptance.ps1'' -Apply -Canary -RecordState -Ladder -Phase boot -MaxMinutes 4 -IntervalSeconds 20; exit $LASTEXITCODE } catch {')) ('de opdrachtregel: ' + $arguments)
    Assert-Equal (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\acceptance.ps1' -ScriptArguments '-Apply -Canary -RecordState -Ladder -Phase boot -MaxMinutes 4 -IntervalSeconds 20') $arguments 'dezelfde opdrachtregel als New-RiseScriptCommandLine'
    Assert-True ($arguments -cnotmatch '(?i)(^|\s)-File\b') 'geen -File (core, 25 december 2026)'
    Assert-True ($xml.SelectSingleNode('//t:Exec/t:Command', $namespace).InnerText -like '*\WindowsPowerShell\v1.0\powershell.exe') 'Windows PowerShell 5.1'
    $custom = New-RiseBootCanaryTaskXml -ScriptPath 'C:\RISE & co\<bin>\acceptance.ps1' -MaxMinutes 2 -IntervalSeconds 15 -PowerShellPath 'C:\x\powershell.exe'
    $check = New-Object System.Xml.XmlDocument
    $check.LoadXml($custom.Substring($custom.IndexOf('<Task')))
    Assert-True ($custom -match 'C:\\RISE &amp; co') 'tekens in het pad worden ge-escaped'
    Assert-True ($custom -match '-MaxMinutes 2 -IntervalSeconds 15') 'de parameters zijn aan te passen'
}

Invoke-ImageTest -Name 'Install-BootCanaryTask.ps1: plan toont de taak, -Apply registreert hem alleen via de haak van de test, een fout geeft afsluitcode 1' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $script = Join-Path $script:RuntimePayload 'scripts\Install-BootCanaryTask.ps1'
        $global:LASTEXITCODE = 0
        $plan = @(& $script -LibPath $lib)
        Assert-Equal 0 $global:LASTEXITCODE ('plan: afsluitcode 0: ' + ($plan -join ' '))
        Assert-True (($plan -join "`n") -match 'Plan \(er wordt niets gewijzigd\)' -and ($plan -join "`n") -match 'RISE Boot Canary' -and ($plan -join "`n") -match '<Task ') 'het plan toont de taak'
        $registered = New-Object System.Collections.Generic.List[string]
        $providers = @{ Register = { param($Name, $Xml) [void] $registered.Add($Name + '|' + ($Xml -match 'RecordState')) }.GetNewClosure() }
        $global:LASTEXITCODE = 0
        $apply = @(& $script -LibPath $lib -Apply -Providers $providers)
        Assert-Equal 0 $global:LASTEXITCODE ('apply: afsluitcode 0: ' + ($apply -join ' '))
        Assert-Equal 'RISE Boot Canary|True' ($registered -join ',') 'een keer geregistreerd, met de XML van de kanarie'
        $failing = @{ Register = { param($Name, $Xml) throw 'Task Scheduler weigert (nep)' } }
        $global:LASTEXITCODE = 0
        $fail = @(& $script -LibPath $lib -Apply -Providers $failing)
        Assert-Equal 1 $global:LASTEXITCODE 'een mislukte registratie geeft afsluitcode 1'
        Assert-True (($fail -join ' ') -match 'Taak niet geregistreerd: Task Scheduler weigert') 'met de reden'
        Assert-Equal 0 @(($plan + $apply + $fail) | Where-Object { ([string] $_) -cmatch '[^\x20-\x7e\r\n]' }).Count 'alles ASCII'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'RiseShell.exe --validate: Invoke-RiseShellValidation geeft afsluitcode, de eerste regel en time-out, en een fout van de runner is een time-out' -Action {
    $seen = New-Object System.Collections.Generic.List[string]
    $ok = { param($FilePath, $Arguments, $Seconds) [void] $seen.Add($FilePath + '|' + $Arguments + '|' + $Seconds); [pscustomobject]@{ ExitCode = 0; Output = "OK profile=exam-sample apps=2`r`nmeer`r`n"; TimedOut = $false } }.GetNewClosure()
    $result = Invoke-RiseShellValidation -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -RootPath 'C:\RISE' -Runner $ok
    Assert-True ($result.ExitCode -eq 0 -and $result.Output -ceq 'OK profile=exam-sample apps=2' -and -not $result.TimedOut) 'afsluitcode 0 en de eerste regel'
    Assert-Equal 'C:\Program Files\RISE\Shell\RiseShell.exe|--validate --root "C:\RISE" --check-files|30' ($seen -join ',') 'het pad, de argumenten (met --check-files) en de tijdslimiet van 30 seconden'

    $bad = Invoke-RiseShellValidation -ShellPath 'x' -RootPath 'C:\RISE' -Runner { param($FilePath, $Arguments, $Seconds) [pscustomobject]@{ ExitCode = 1; Output = ('FOUT: ' + ('onbekend veld ' * 40) + [char] 233); TimedOut = $false } }
    Assert-True ($bad.ExitCode -eq 1 -and $bad.Output.Length -le 120 -and $bad.Output -cmatch '\A[\x20-\x7e]+\z') 'een afsluitcode anders dan 0; de uitvoer is ASCII en kort'
    $slow = Invoke-RiseShellValidation -ShellPath 'x' -RootPath 'C:\RISE' -Runner { param($FilePath, $Arguments, $Seconds) [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true } }
    Assert-True ($slow.TimedOut -and $slow.ExitCode -eq -1) 'een time-out'
    $throws = Invoke-RiseShellValidation -ShellPath 'x' -RootPath 'C:\RISE' -Runner { param($FilePath, $Arguments, $Seconds) throw 'RiseShell.exe ontbreekt' }
    Assert-True ($throws.TimedOut -and $throws.ExitCode -eq -1 -and $throws.Output -ceq '') 'een fout van de runner is een time-out zonder uitvoer: de check is dan onwaar'
    $strange = Invoke-RiseShellValidation -ShellPath 'x' -RootPath 'C:\RISE' -Runner { param($FilePath, $Arguments, $Seconds) [pscustomobject]@{ ExitCode = 'nul'; Output = $null; TimedOut = $false } }
    Assert-True ($strange.ExitCode -eq -1) 'een afsluitcode die geen getal is, is -1'

    # De echte runner: een bestand dat geen programma is, geeft een fout van de runner (time-out zonder uitvoer), nooit een uitzondering.
    $workspace = New-RuntimeWorkspace
    try {
        $missing = Invoke-RiseShellValidation -ShellPath (Join-Path $workspace 'bestaat-niet.exe') -RootPath $workspace -TimeoutSeconds 5
        Assert-True ($missing.TimedOut -and $missing.ExitCode -eq -1) 'een shell die niet bestaat'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Invoke-RiseBoundedProcess en Invoke-RiseGuardedCall: afsluitcode, time-out met stoppen van het proces, en een aanroep die nooit gooit' -Action {
    $cmd = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $three = Invoke-RiseBoundedProcess -FilePath $cmd -ArgumentList @('/c', 'exit', '3') -TimeoutSeconds 20
    Assert-True ($three.ExitCode -eq 3 -and -not $three.TimedOut) 'de afsluitcode van het proces'
    $zero = Invoke-RiseBoundedProcess -FilePath $cmd -ArgumentList @('/c', 'exit', '0') -TimeoutSeconds 20
    Assert-True ($zero.ExitCode -eq 0 -and -not $zero.TimedOut) 'afsluitcode 0'
    $ping = Join-Path $env:SystemRoot 'System32\PING.EXE'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $slow = Invoke-RiseBoundedProcess -FilePath $ping -ArgumentList @('-n', '37', '127.0.0.1') -TimeoutSeconds 2
    $watch.Stop()
    Assert-True ($slow.TimedOut -and $slow.ExitCode -eq -1) 'een time-out'
    Assert-True ($watch.Elapsed.TotalSeconds -lt 20) 'de aanroep wacht niet op het einde van het proces'
    Start-Sleep -Milliseconds 500
    $leftover = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='PING.EXE'" | Where-Object { ([string] $_.CommandLine) -like '*-n 37 127.0.0.1*' })
    Assert-Equal 0 $leftover.Count 'het proces is gestopt'
    $threw = $false
    try { [void] (Invoke-RiseBoundedProcess -FilePath (Join-Path $env:SystemRoot 'System32\bestaat-niet.exe') -TimeoutSeconds 5) } catch { $threw = $true }
    Assert-True $threw 'een programma dat niet bestaat is een fout van de aanroeper (Invoke-RiseGuardedCall vangt die af)'

    $good = Invoke-RiseGuardedCall -Action { param($a, $b) $a + $b } -Arguments @(2, 3)
    Assert-True ($good.Ok -and $good.Value -eq 5 -and $good.Error -ceq '') 'een geslaagde aanroep'
    $bad = Invoke-RiseGuardedCall -Action { throw ('kapot' + [char] 233) }
    Assert-True (-not $bad.Ok -and $bad.Error -ceq 'kapot?') 'een mislukte aanroep: Ok onwaar en een korte ASCII-fout'
}

Invoke-ImageTest -Name 'Format-RiseRelativeTime: seconden ten opzichte van een moment, met teken en een decimaal, ook onder een andere cultuur' -Action {
    $base = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', 'Utc')
    Assert-Equal '+12.3s' (Format-RiseRelativeTime -Time $base.AddSeconds(12.34) -Base $base) 'later'
    Assert-Equal '-5.0s' (Format-RiseRelativeTime -Time $base.AddSeconds(-5) -Base $base) 'eerder'
    Assert-Equal '+0.0s' (Format-RiseRelativeTime -Time $base -Base $base) 'gelijk'
    Assert-Equal 'geen' (Format-RiseRelativeTime -Time $null -Base $base) 'zonder tijd'
    $previous = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('nl-NL')
        Assert-Equal '+12.3s' (Format-RiseRelativeTime -Time $base.AddSeconds(12.34) -Base $base) 'in nl-NL geen komma'
    }
    finally {
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $previous
    }
}

Invoke-ImageTest -Name 'Registratiepoort: Wait-RiseEnforcementProven wacht alleen op een kanarie die nog loopt, nooit op een definitieve uitkomst, en een oude staat running is een fout' -Action {
    $boot = [datetime]::SpecifyKind([datetime] '2026-12-25T12:00:00', 'Utc')
    $clock = @{ Now = $boot.AddMinutes(3); Sleeps = 0; Reads = 0 }
    $nowReader = { $clock.Now }.GetNewClosure()
    $sleeper = { param($Seconds) $clock.Sleeps++; $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure()
    $bootReader = { $boot }.GetNewClosure()
    $newState = {
        param([string] $Name, $Written, [string] $Phase = 'boot', $Recorded = $null)
        if ($null -eq $Recorded) { $Recorded = $boot }
        return [pscustomobject]@{ schemaVersion = 1; phase = $Phase; state = $Name; bootTime = (Format-RiseTime -Time $Recorded); startedTime = (Format-RiseTime -Time $Recorded.AddSeconds(50)); time = (Format-RiseTime -Time $Written); attempts = 3 }
    }
    $reset = { $clock.Now = $boot.AddMinutes(3); $clock.Sleeps = 0; $clock.Reads = 0 }
    $wait = {
        param([scriptblock] $StateReader, [int] $Timeout = 0, [int] $Poll = 10, [scriptblock] $BootReaderOverride = $null)
        $arguments = @{ TimeoutSeconds = $Timeout; PollSeconds = $Poll; StateReader = $StateReader; BootTimeReader = $bootReader; Sleep = $sleeper; Now = $nowReader }
        if ($null -ne $BootReaderOverride) { $arguments['BootTimeReader'] = $BootReaderOverride }
        return (Wait-RiseEnforcementProven @arguments)
    }

    # Bewezen: meteen, zonder te slapen.
    & $reset
    $blockedReader = { & $newState 'blocked' $clock.Now }.GetNewClosure()
    $proven = & $wait $blockedReader 60
    Assert-True ($proven.Proven -and $proven.Code -ceq '' -and $proven.Polls -eq 1 -and $proven.State -ceq 'blocked' -and $proven.BootKnown) 'blocked voor deze opstart: bewezen na een controle'
    Assert-Equal 0 $clock.Sleeps 'zonder te wachten'

    # Een kanarie die nog loopt: wachten tot het bewijs er is.
    & $reset
    $running = { $clock.Reads++; if ($clock.Reads -ge 3) { return (& $newState 'blocked' $clock.Now) }; return (& $newState 'running' $clock.Now) }.GetNewClosure()
    $later = & $wait $running 60 10
    Assert-True ($later.Proven -and $later.Polls -eq 3) ('het bewijs komt bij de derde controle: ' + $later.Polls)
    Assert-Equal 2 $clock.Sleeps 'twee keer gewacht'

    # Het bewijs komt niet: pending na de wachttijd.
    & $reset
    $runningReader = { & $newState 'running' $clock.Now }.GetNewClosure()
    $never = & $wait $runningReader 30 10
    Assert-True (-not $never.Proven -and $never.Code -ceq 'applocker-proof-pending' -and $never.State -ceq 'running') 'running tot de tijd om is: pending'
    Assert-Equal 4 $never.Polls 'gelezen op 0, 10, 20 en 30 seconden'
    Assert-Equal 3 $clock.Sleeps 'drie keer gewacht'
    & $reset
    $once = & $wait $runningReader 0
    Assert-True ($once.Polls -eq 1 -and $clock.Sleeps -eq 0 -and $once.Code -ceq 'applocker-proof-pending') 'zonder wachttijd een enkele controle'

    # Definitieve uitkomsten wachten niet, ook niet met een lange wachttijd.
    foreach ($case in @(@{ State = 'never'; Code = 'applocker-not-enforcing' }, @{ State = 'error'; Code = 'applocker-proof-error' })) {
        & $reset
        $finalReader = { & $newState $case.State $clock.Now }.GetNewClosure()
        $final = & $wait $finalReader 600
        Assert-True (-not $final.Proven -and $final.Code -ceq $case.Code -and $final.Polls -eq 1) ($case.State + ': ' + $case.Code + ' na een controle')
        Assert-Equal 0 $clock.Sleeps ($case.State + ': niet gewacht')
    }

    # Een staat running die al langer dan 15 minuten niets meer schreef: de kanarie is zonder uitkomst gestopt.
    & $reset
    $staleReader = { & $newState 'running' $clock.Now.AddMinutes(-16) }.GetNewClosure()
    $stale = & $wait $staleReader 600
    Assert-True ($stale.Code -ceq 'applocker-proof-error' -and $clock.Sleeps -eq 0) 'running van 16 minuten geleden: applocker-proof-error, zonder te wachten'
    & $reset
    $freshReader = { & $newState 'running' $clock.Now.AddMinutes(-14) }.GetNewClosure()
    $fresh = & $wait $freshReader 20 10
    Assert-True ($fresh.Code -ceq 'applocker-proof-pending' -and $clock.Sleeps -eq 2) 'running van 14 minuten geleden: nog gewoon pending'
    Assert-True ((Test-RiseEnforcementProven -State (& $newState 'running' $boot) -BootTime $boot).Code -ceq 'applocker-proof-pending') 'zonder -Now geen controle op de leeftijd (de probe wacht gewoon)'
    Assert-True ((Test-RiseEnforcementProven -State (& $newState 'running' $boot) -BootTime $boot -Now $boot.AddMinutes(16)).Code -ceq 'applocker-proof-error') 'met -Now is een oude running een fout'

    # Geen bewijs voor deze opstart: een andere opstart, een andere fase, geen staat, een lezer die faalt, een onbekende opstarttijd.
    $otherBootReader = { & $newState 'blocked' $clock.Now 'boot' $boot.AddHours(-3) }.GetNewClosure()
    $otherPhaseReader = { & $newState 'blocked' $clock.Now 'first-start' }.GetNewClosure()
    foreach ($case in @(
            @{ Name = 'blocked van een eerdere opstart'; Reader = $otherBootReader },
            @{ Name = 'blocked in een andere fase'; Reader = $otherPhaseReader },
            @{ Name = 'geen staat'; Reader = { $null } },
            @{ Name = 'een lezer die faalt'; Reader = { throw 'bestand niet te lezen' } })) {
        & $reset
        $result = & $wait $case.Reader 20 10
        Assert-True (-not $result.Proven -and $result.Code -ceq 'applocker-proof-pending') ($case.Name + ': pending, geen bewijs')
        Assert-Equal 2 $clock.Sleeps ($case.Name + ': er is gewacht (het kan nog komen)')
    }
    & $reset
    $noBootReader = { throw 'opstarttijd niet te lezen' }
    $noBoot = & $wait $blockedReader 0 10 $noBootReader
    Assert-True (-not $noBoot.Proven -and $noBoot.Code -ceq 'applocker-proof-pending' -and -not $noBoot.BootKnown) 'een opstarttijd die niet te lezen is: nooit bewezen, en BootKnown zegt het'
}

Write-TestSummary
