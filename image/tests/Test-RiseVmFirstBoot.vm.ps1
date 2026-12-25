Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

function New-FakeClock {
    $clock = @{ Now = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc'); Sleeps = 0; Polls = 0 }
    $clock['SleepBlock'] = { param($Seconds) $clock.Now = $clock.Now.AddSeconds($Seconds); $clock.Sleeps++ }.GetNewClosure()
    $clock['NowBlock'] = { $clock.Now }.GetNewClosure()
    return $clock
}

function New-FakeService {
    param([string] $Status, [string] $StartType, [bool] $Exists = $true, [bool] $StopFails = $false, [bool] $StopWorks = $true)
    $state = @{ Status = $Status; StartType = $StartType; Exists = $Exists; Calls = (New-Object System.Collections.Generic.List[string]) }
    $provider = @{
        Get     = { param($ServiceName) [pscustomobject]@{ Name = $ServiceName; Exists = $state.Exists; Status = $state.Status; StartType = $state.StartType } }.GetNewClosure()
        Stop    = { param($ServiceName)
            [void] $state.Calls.Add('stop')
            if ($StopFails) { throw 'stop mislukt' }
            if ($StopWorks) { $state.Status = 'Stopped' }
        }.GetNewClosure()
        Disable = { param($ServiceName) [void] $state.Calls.Add('disable'); $state.StartType = 'Disabled' }.GetNewClosure()
    }
    return @{ State = $state; Provider = $provider }
}

Invoke-ImageTest -Name 'Entra-join: dsregcmd-uitvoer wordt goed gelezen' -Action {
    $joined = "+-----+`r`n| Device State |`r`n+-----+`r`n`r`n             AzureAdJoined : YES`r`n          EnterpriseJoined : NO`r`n              DomainJoined : NO`r`n"
    Assert-True (Test-RiseDsregcmdJoined -Output $joined) 'AzureAdJoined YES'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output ($joined.Replace(': YES', ': NO')))) 'AzureAdJoined NO'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output "              DomainJoined : YES`r`n             AzureAdJoined : NO")) 'alleen DomainJoined YES telt niet'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output 'NotAzureAdJoined : YES')) 'andere naam'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output 'AzureAdJoined : YES maar niet echt')) 'extra tekst na YES'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output '')) 'leeg'
    Assert-True (-not (Test-RiseDsregcmdJoined -Output $null)) 'null'
}

Invoke-ImageTest -Name 'Entra-join: Wait-RiseEntraJoin wacht begrensd en vangt fouten op' -Action {
    $clock = New-FakeClock
    Assert-True (Wait-RiseEntraJoin -TimeoutSeconds 60 -PollSeconds 15 -Test { $true } -Sleep $clock.SleepBlock -Now $clock.NowBlock) 'meteen gejoind'
    Assert-Equal 0 $clock.Sleeps 'geen wachttijd als het al gelukt is'

    $clock = New-FakeClock
    $test = { $clock.Polls++; ($clock.Polls -ge 3) }.GetNewClosure()
    Assert-True (Wait-RiseEntraJoin -TimeoutSeconds 600 -PollSeconds 15 -Test $test -Sleep $clock.SleepBlock -Now $clock.NowBlock) 'gejoind bij de derde poging'
    Assert-Equal 2 $clock.Sleeps 'twee keer gewacht'

    $clock = New-FakeClock
    $test = { $clock.Polls++; $false }.GetNewClosure()
    Assert-True (-not (Wait-RiseEntraJoin -TimeoutSeconds 60 -PollSeconds 15 -Test $test -Sleep $clock.SleepBlock -Now $clock.NowBlock)) 'time-out geeft onwaar'
    Assert-True ($clock.Sleeps -le 4) 'hoogstens timeout gedeeld door interval keer wachten'
    Assert-True ($clock.Now -ge [datetime]::SpecifyKind([datetime] '2026-12-21T12:01:00', 'Utc')) 'wacht tot aan de grens'

    $clock = New-FakeClock
    $test = { $clock.Polls++; throw 'dsregcmd kapot' }.GetNewClosure()
    Assert-True (-not (Wait-RiseEntraJoin -TimeoutSeconds 30 -PollSeconds 15 -Test $test -Sleep $clock.SleepBlock -Now $clock.NowBlock)) 'een fout in de test telt als nog niet gejoind'
    Assert-True ($clock.Polls -ge 2) 'blijft proberen na een fout'
}

Invoke-ImageTest -Name 'Diensten: Set-RiseServiceDisabled zet WinRM en seclogon uit, en alleen met -Apply' -Action {
    $fake = New-FakeService -Status 'Running' -StartType 'Automatic'
    $plan = Set-RiseServiceDisabled -Name 'WinRM' -Provider $fake.Provider
    Assert-True (-not $plan.Applied) 'plan'
    Assert-Equal 'stop,disable' ($plan.Actions -join ',') 'plan noemt stoppen en uitzetten'
    Assert-Equal 0 $fake.State.Calls.Count 'plan wijzigt niets'
    Assert-Equal 'Running/Automatic' $plan.After 'plan: de stand blijft'

    $result = Set-RiseServiceDisabled -Name 'WinRM' -Apply -Provider $fake.Provider
    Assert-True ($result.Applied -and $result.Ok) 'toegepast'
    Assert-Equal 'stop,disable' ($fake.State.Calls -join ',') 'eerst stoppen, dan uitzetten'
    Assert-Equal 'Stopped/Disabled' $result.After 'eindstand'

    $fake = New-FakeService -Status 'Stopped' -StartType 'Manual'
    $result = Set-RiseServiceDisabled -Name 'seclogon' -Apply -Provider $fake.Provider
    Assert-Equal 'disable' ($fake.State.Calls -join ',') 'een gestopte dienst wordt niet nog eens gestopt'
    Assert-True $result.Ok 'ok'

    $fake = New-FakeService -Status 'Stopped' -StartType 'Disabled'
    $result = Set-RiseServiceDisabled -Name 'seclogon' -Apply -Provider $fake.Provider
    Assert-Equal 0 $fake.State.Calls.Count 'al uit: geen actie'
    Assert-Equal 0 @($result.Actions).Count 'al uit: geen acties in het resultaat'
    Assert-True $result.Ok 'al uit is ok'

    $fake = New-FakeService -Status 'Missing' -StartType 'Missing' -Exists $false
    $result = Set-RiseServiceDisabled -Name 'WinRM' -Apply -Provider $fake.Provider
    Assert-True ($result.Ok -and -not $result.Exists) 'een dienst die er niet is, hoeft niet uit'
    Assert-Equal 0 $fake.State.Calls.Count 'niets aangeroepen voor een ontbrekende dienst'

    $fake = New-FakeService -Status 'Running' -StartType 'Automatic' -StopFails $true -StopWorks $false
    $result = Set-RiseServiceDisabled -Name 'WinRM' -Apply -Provider $fake.Provider
    Assert-True (-not $result.Ok) 'een dienst die niet stopt is niet ok'
    Assert-Equal 'stop-failed' $result.Failure 'korte code'
    Assert-Equal 'stop,disable' ($fake.State.Calls -join ',') 'zet haar toch uit, zodat zij niet meer start'
}

Invoke-ImageTest -Name 'Kopie van de beleidsbestanden: Test-RiseCipStaged vergelijkt hashes van de basisbeleiden en de aanvullingen' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $appControl = Join-Path $workspace 'policy\appcontrol'
        $packs = Join-Path $appControl 'packs'
        $active = Join-Path $workspace 'active'
        New-Item -ItemType Directory -Path $packs -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $appControl 'base-allow.cip'), [byte[]] (100..140))
        [IO.File]::WriteAllBytes((Join-Path $appControl 'base-deny.cip'), [byte[]] (150..200))
        [IO.File]::WriteAllBytes((Join-Path $packs 'rise-a.cip'), [byte[]] (1..40))
        [IO.File]::WriteAllBytes((Join-Path $packs 'rise-b.cip'), [byte[]] (41..90))
        $policyRoot = Join-Path $workspace 'policy'

        $none = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @('rise-a') -ActivePath $active
        Assert-True (-not $none.Ok) 'geen Active-map: niet klaar'
        Assert-Equal 'base-allow,base-deny,rise-a' ($none.Missing -join ',') 'ontbrekend: de twee basisbeleiden en het pakket'

        New-Item -ItemType Directory -Path $active | Out-Null
        $allowCip = Join-Path $active '{00000000-0000-0000-0000-000000000011}.cip'
        $denyCip = Join-Path $active '{00000000-0000-0000-0000-000000000012}.cip'
        $firstCip = Join-Path $active '{00000000-0000-0000-0000-000000000001}.cip'
        $secondCip = Join-Path $active '{00000000-0000-0000-0000-000000000002}.cip'
        [IO.File]::WriteAllBytes($allowCip, [byte[]] (100..140))
        [IO.File]::WriteAllBytes($firstCip, [byte[]] (1..40))
        $one = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @('rise-a', 'rise-b') -ActivePath $active
        Assert-True (-not $one.Ok) 'niet alles gekopieerd'
        Assert-Equal 'base-deny,rise-b' ($one.Missing -join ',') 'de verbodslijst en rise-b ontbreken'

        [IO.File]::WriteAllBytes($denyCip, [byte[]] (150..200))
        [IO.File]::WriteAllBytes($secondCip, [byte[]] (41..90))
        $both = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @('rise-a', 'rise-b') -ActivePath $active
        Assert-True $both.Ok 'alles gekopieerd'

        [IO.File]::WriteAllBytes($firstCip, [byte[]] (1..41))
        $changed = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @('rise-a') -ActivePath $active
        Assert-True (-not $changed.Ok) 'een afwijkende kopie telt niet'
        [IO.File]::WriteAllBytes($firstCip, [byte[]] (1..40))
        [IO.File]::WriteAllBytes($denyCip, [byte[]] (150..201))
        Assert-Equal 'base-deny' ((Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @() -ActivePath $active).Missing -join ',') 'een afwijkend basisbeleid telt ook niet'
        [IO.File]::WriteAllBytes($denyCip, [byte[]] (150..200))

        $unknown = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @('rise-onbekend') -ActivePath $active
        Assert-True (-not $unknown.Ok) 'een pakket zonder bronbestand telt niet'
        $empty = Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @() -ActivePath $active
        Assert-True $empty.Ok 'geen pakketten: alleen de basisbeleiden'
        Remove-Item -LiteralPath (Join-Path $appControl 'base-allow.cip')
        Assert-True (-not (Test-RiseCipStaged -PolicyRoot $policyRoot -Packs @() -ActivePath $active).Ok) 'een basisbeleid zonder bronbestand telt niet'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Tweede profiel: Get-RiseForeignPackPolicies vindt de aanvulling van een pakket dat niet in het profiel zit' -Action {
    Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseAppControl.psm1')
    $workspace = New-RuntimeWorkspace
    try {
        $policyRoot = Join-Path $workspace 'policy'
        $packs = Join-Path $policyRoot 'appcontrol\packs'
        $active = Join-Path $workspace 'active'
        New-Item -ItemType Directory -Path $packs -Force | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $packs 'rise-a1.cip'), [byte[]] (1..40))
        [IO.File]::WriteAllBytes((Join-Path $packs 'rise-b1.cip'), [byte[]] (41..90))
        $ceiling = '{"schemaVersion":1,"packs":[{"name":"rise-a1","apps":["a-app"]},{"name":"rise-b1","apps":["b-app"]},{"name":"rise-c1","apps":["c-app"]}],"sites":[]}' | ConvertFrom-Json
        $profileA = '{"schemaVersion":1,"profileId":"p","packs":["rise-a1"],"apps":["a-app"],"sites":[]}' | ConvertFrom-Json
        $fileFor = { param([string] $Name) Join-Path $active ('{' + (Get-RiseAppControlPolicyId -Role PackSupplemental -Name $Name).ToString('D').ToUpperInvariant() + '}.cip') }

        $missing = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 0 @($missing).Count 'zonder map Active is er niets vreemds'
        New-Item -ItemType Directory -Path $active | Out-Null
        [IO.File]::WriteAllBytes((Join-Path $active '{00000000-0000-0000-0000-000000000009}.cip'), [byte[]] (1..5))
        $system = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 0 @($system).Count 'een beleid dat niet van RISE is, telt niet'
        [IO.File]::WriteAllBytes((& $fileFor 'rise-a1'), [byte[]] (1..40))
        $own = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 0 @($own).Count 'de aanvulling van het eigen pakket is goed'

        [IO.File]::WriteAllBytes((& $fileFor 'rise-b1'), [byte[]] (41..90))
        $foreign = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 'rise-b1' (@($foreign) -join ',') 'de aanvulling van een ander pakket uit de map met pakketten'
        [IO.File]::WriteAllBytes((& $fileFor 'rise-c1'), [byte[]] (1..9))
        $foreign = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 'rise-b1,rise-c1' (@($foreign) -join ',') 'ook een pakket dat alleen in het plafond staat'
        $lower = Join-Path $active ((Split-Path -Leaf (& $fileFor 'rise-c1')).ToLowerInvariant())
        Move-Item -LiteralPath (& $fileFor 'rise-c1') -Destination $lower
        $lowerCase = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 'rise-b1,rise-c1' (@($lowerCase) -join ',') 'hoofdletters in de bestandsnaam maken niets uit'

        $profileNone = '{"schemaVersion":1,"profileId":"leeg","packs":[],"apps":[],"sites":[]}' | ConvertFrom-Json
        $withoutPacks = Get-RiseForeignPackPolicies -Profile $profileNone -Ceiling $ceiling -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 'rise-a1,rise-b1,rise-c1' (@($withoutPacks) -join ',') 'zonder pakketten in het profiel is elke aanvulling vreemd'
        $withoutCeiling = Get-RiseForeignPackPolicies -Profile $profileA -Ceiling $null -PolicyRoot $policyRoot -ActivePath $active
        Assert-Equal 'rise-b1' (@($withoutCeiling) -join ',') 'zonder plafond blijven de pakketten uit de map over (c1 is dan onbekend)'
    }
    finally {
        Remove-Module -Name RiseAppControl -Force -ErrorAction SilentlyContinue
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Staat van de eerste start: stappen, fout en schema' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Set-RiseRoot -Path $workspace
        New-Item -ItemType Directory -Path (Join-Path $workspace 'state') | Out-Null
        $time = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc')
        $state = New-RiseFirstBootState -Attempts 2 -StartedTime '2026-12-21T11:55:00Z' -Time $time
        Assert-Equal 'running' $state['result'] 'begint als running'
        Set-RiseFirstBootStep -State $state -Name 'entra-join' -Status success -Code 'joined' -Time $time
        Set-RiseFirstBootStep -State $state -Name 'profile' -Status failed -Code 'profile-missing' -Time $time
        Set-RiseFirstBootStep -State $state -Name 'profile' -Status success -Code 'Verkeerde Code' -Time $time
        Assert-Equal 2 @($state['steps']).Count 'een stap wordt vervangen, niet dubbel'
        Assert-Equal 'unknown' (@($state['steps']) | Where-Object { $_['name'] -eq 'profile' } | ForEach-Object { $_['code'] }) 'een ongeldige code wordt unknown'
        Complete-RiseFirstBootState -State $state -Result failed -Failure 'profile-invalid' -Time $time
        Save-RiseFirstBootState -State $state
        $json = [IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'first-boot-state.schema.json').Count 'mislukte staat volgens het schema'
        $read = $json | ConvertFrom-Json
        Assert-Equal 'failed' $read.result 'result'
        Assert-Equal 'profile-invalid' $read.failure 'failure'
        Assert-Equal 2 $read.attempts 'attempts'

        $state = New-RiseFirstBootState -Attempts 3 -StartedTime '2026-12-21T11:55:00Z' -Time $time
        $state['profileId'] = 'exam-sample'
        $state['profileSha256'] = ('ab' * 32)
        $state['checks'] = [ordered]@{ firewallDefaultBlock = $true; cipStaged = $true }
        Set-RiseFirstBootPending -State $state -Pending @('appcontrol-deny', 'applocker-service') -BootTime $time
        Complete-RiseFirstBootState -State $state -Result success -Failure 'wordt-genegeerd' -Time $time
        Save-RiseFirstBootState -State $state
        $json = [IO.File]::ReadAllText((Get-RisePath -Name FirstBootFile))
        Assert-Equal 0 @(Test-JsonAgainstSchema -Json $json -SchemaFile 'first-boot-state.schema.json').Count 'geslaagde staat volgens het schema'
        $read = $json | ConvertFrom-Json
        Assert-True ($null -eq $read.failure) 'bij succes is failure null'
        Assert-True ($read.pendingReboot -eq $true) 'pendingReboot staat in het bestand'
        Assert-Equal 'appcontrol-deny,applocker-service' (@($read.pending) -join ',') 'pending staat in het bestand'
        Assert-Equal '2026-12-21T12:00:00Z' $read.bootTime 'bootTime staat in het bestand'
        Assert-True ($json -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'
        $bytes = [IO.File]::ReadAllBytes((Get-RisePath -Name FirstBootFile))
        Assert-True ($bytes[0] -eq 0x7B) 'het bestand begint met een accolade, dus zonder BOM'
        Assert-True ($json -cnotmatch '(?i)token|password|secret') 'geen geheimen'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Taak: de XML van RISE First Boot' -Action {
    $xmlText = New-RiseFirstBootTaskXml
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($xmlText.Substring($xmlText.IndexOf('<Task')))
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('t', 'http://schemas.microsoft.com/windows/2004/02/mit/task')
    Assert-True ($null -ne $xml.SelectSingleNode('//t:Triggers/t:BootTrigger', $namespace)) 'start bij het opstarten'
    Assert-Equal 'S-1-5-18' $xml.SelectSingleNode('//t:Principal/t:UserId', $namespace).InnerText 'SYSTEM'
    Assert-Equal 'HighestAvailable' $xml.SelectSingleNode('//t:Principal/t:RunLevel', $namespace).InnerText 'hoogste rechten'
    Assert-Equal '3' $xml.SelectSingleNode('//t:RestartOnFailure/t:Count', $namespace).InnerText 'beperkt aantal herhalingen'
    Assert-Equal 'PT1H' $xml.SelectSingleNode('//t:ExecutionTimeLimit', $namespace).InnerText 'tijdslimiet'
    $arguments = $xml.SelectSingleNode('//t:Exec/t:Arguments', $namespace).InnerText
    # De taak start first-boot.ps1 met de call-operator en niet met -File: onder een gehandhaafde beleidslaag weigert -File een script dat het beleid vertrouwt (zie New-RiseScriptCommandText).
    Assert-True ($arguments -ceq (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\first-boot.ps1' -ScriptArguments '-Apply')) 'opdrachtregel: de call-operator met de afsluitcode van het script (New-RiseScriptCommandLine)'
    Assert-True ($arguments.StartsWith('-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply; exit $LASTEXITCODE } catch {')) 'opdrachtregel: de vaste vorm'
    Assert-True ($arguments -cnotmatch '(?i)(^|\s)-File\b') 'geen -File'
    Assert-True ($xml.SelectSingleNode('//t:Exec/t:Command', $namespace).InnerText -like '*\WindowsPowerShell\v1.0\powershell.exe') 'Windows PowerShell 5.1'
    Assert-True ($xmlText -cmatch '\A[\x20-\x7e\r\n]+\z') 'ASCII'

    $odd = New-RiseFirstBootTaskXml -ScriptPath 'C:\RISE & co\<bin>\first-boot.ps1' -PowerShellPath 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
    $check = New-Object System.Xml.XmlDocument
    $check.LoadXml($odd.Substring($odd.IndexOf('<Task')))
    Assert-True ($odd -match 'C:\\RISE &amp; co') 'tekens in het pad worden ge-escaped'

    $registered = New-Object System.Collections.Generic.List[string]
    $registrar = { param($Name, $TaskXml) [void] $registered.Add($Name) }.GetNewClosure()
    Assert-True (-not (Register-RiseFirstBootTask -Xml $xmlText -Registrar $registrar)) 'zonder -Apply geen registratie'
    Assert-Equal 0 $registered.Count 'registrar niet aangeroepen in het plan'
    Assert-True (Register-RiseFirstBootTask -Xml $xmlText -Apply -Registrar $registrar) 'met -Apply wel'
    Assert-Equal 'RISE First Boot' ($registered -join ',') 'taaknaam'

    $disabled = New-Object System.Collections.Generic.List[string]
    $disabler = { param($Name) [void] $disabled.Add($Name) }.GetNewClosure()
    Assert-True (-not (Disable-RiseFirstBootTask -Disabler $disabler)) 'zonder -Apply niet uitzetten'
    Assert-Equal 0 $disabled.Count 'disabler niet aangeroepen in het plan'
    Assert-True (Disable-RiseFirstBootTask -Apply -Disabler $disabler) 'uitzetten'
    Assert-Equal 'RISE First Boot' ($disabled -join ',') 'taaknaam bij uitzetten'
    $broken = { param($Name) throw 'taak bestaat niet' }
    Assert-True (-not (Disable-RiseFirstBootTask -Apply -Disabler $broken)) 'een fout bij het uitzetten stopt de eerste start niet'
}

Invoke-ImageTest -Name 'Beleid samenvoegen: Merge-RisePolicyBytes laat wat er staat staan, vervangt lijsten en wist wat niet meer geldt' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
        $edge = 'SOFTWARE\Policies\Microsoft\Edge'
        $list = $edge + '\URLAllowlist'
        # Wat Windows en AppLocker zelf in het lokale beleid zetten, plus oude regels van RISE.
        $none = New-PolEntryBytes 'Software\Policies\Microsoft\Windows\SrpV2' '' 0
        $delete = New-PolEntryBytes $edge '**del.OudeWaarde' 1 (New-PolText ' ')
        $binary = New-PolEntryBytes 'SOFTWARE\Policies\Anders' 'Blob' 3 ([byte[]] @(1, 2, 3))
        $other = New-PolEntryBytes 'SOFTWARE\Policies\Anders' 'Instelling' 4 (New-PolDword 1)
        $multi = New-PolEntryBytes 'SOFTWARE\Policies\Anders' 'Lijst' 7 ([Text.Encoding]::Unicode.GetBytes("een`0twee`0`0"))
        $oldOne = New-PolEntryBytes $list '1' 1 (New-PolText 'oud.example.nl')
        $oldTwo = New-PolEntryBytes $list '2' 1 (New-PolText 'oud2.example.nl')
        $oldHome = New-PolEntryBytes $edge 'HomepageLocation' 1 (New-PolText 'https://oud.example.nl/')
        $oldRestore = New-PolEntryBytes $edge 'RestoreOnStartup' 4 (New-PolDword 4)
        $oldUrls = New-PolEntryBytes ($edge + '\RestoreOnStartupURLs') '1' 1 (New-PolText 'https://oud.example.nl/')
        $existing = New-PolBytes @($none, $delete, $binary, $other, $multi, $oldOne, $oldTwo, $oldHome, $oldRestore, $oldUrls)

        $new = @(
            [pscustomobject]@{ scope = 'machine'; key = $list; name = '1'; type = 'String'; value = 'https://.exam.example.nl' },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Nieuw'; name = 'Aan'; type = 'DWord'; value = 1 }
        )
        $purge = @(
            [pscustomobject]@{ key = $edge; name = 'HomepageLocation' },
            [pscustomobject]@{ key = $edge; name = 'RestoreOnStartup' },
            [pscustomobject]@{ key = ($edge + '\RestoreOnStartupURLs'); name = '1' }
        )
        $blockFile = Join-Path $workspace 'block.pol'
        $null = ConvertTo-RiseRegistryPol -Settings $new -Scope machine -Path $blockFile
        $block = [IO.File]::ReadAllBytes($blockFile)

        $merge = Merge-RisePolicyBytes -Existing $existing -Block $block -New $new -Purge $purge
        $entries = Read-RisePolEntries -Bytes $merge.Bytes
        Assert-Equal 7 $entries.Count 'vijf regels van anderen en twee nieuwe regels'
        Assert-Equal 5 $merge.Kept 'vijf bestaande regels blijven staan'
        Assert-Equal 5 $merge.Dropped 'de oude lijstregels en de gewiste instellingen vervallen'
        Assert-Equal 2 $merge.Added 'twee nieuwe regels'
        $keptRaw = @($entries | Select-Object -First 5 | ForEach-Object { [BitConverter]::ToString($_.Raw) })
        $wantRaw = @($none, $delete, $binary, $other, $multi | ForEach-Object { [BitConverter]::ToString($_) })
        Assert-Equal ($wantRaw -join '|') ($keptRaw -join '|') 'wat er stond blijft byte voor byte staan, in dezelfde volgorde, ook REG_NONE, een wisregel en Binary'
        $tail = @($entries | Select-Object -Last 2 | ForEach-Object { $_.Key + '|' + $_.Name })
        Assert-True ($tail -contains ($list + '|1')) 'de nieuwe lijstregel staat achteraan'
        Assert-True ($tail -contains 'SOFTWARE\Policies\Nieuw|Aan') 'de nieuwe instelling staat achteraan'
        $text = ($entries | ForEach-Object { $_.Key + '|' + $_.Name }) -join ';'
        Assert-True ($text -notmatch 'URLAllowlist\|2') 'een lijst wordt helemaal vervangen: de oude tweede regel is weg'
        Assert-True ($text -notmatch 'HomepageLocation|RestoreOnStartup') 'wat het profiel niet meer zet, wordt gewist (Purge)'

        $again = Merge-RisePolicyBytes -Existing $merge.Bytes -Block $block -New $new -Purge $purge
        Assert-True (Test-RiseBytesEqual -Left $merge.Bytes -Right $again.Bytes) 'twee keer samenvoegen geeft dezelfde bytes'
        Assert-Equal 2 $again.Dropped 'de eigen regels van de vorige keer worden vervangen'

        $fromNothing = Merge-RisePolicyBytes -Existing $null -Block $block -New $new -Purge $null
        Assert-True (Test-RiseBytesEqual -Left $block -Right $fromNothing.Bytes) 'zonder bestaand bestand wordt het blok het bestand'
        $fromEmpty = Merge-RisePolicyBytes -Existing ([byte[]] @()) -Block $block -New $new -Purge $null
        Assert-True (Test-RiseBytesEqual -Left $block -Right $fromEmpty.Bytes) 'een leeg bestand telt als geen bestand'
        $headerOnly = Merge-RisePolicyBytes -Existing (New-PolBytes @()) -Block $block -New $new -Purge $null
        Assert-True (Test-RiseBytesEqual -Left $block -Right $headerOnly.Bytes) 'een bestand met alleen een kop'

        $map = ConvertTo-RiseRegistryMap -Settings (ConvertFrom-RisePolBytes -Bytes $merge.Bytes -Scope machine) -Scope machine
        Assert-Equal 'https://.exam.example.nl' $map[$list.ToLowerInvariant()]['1']['Value'] 'registerlijst voor de vergelijking'
        Assert-Equal 'String' $map[$list.ToLowerInvariant()]['1']['Kind'] 'met het type uit Registry.pol'
        Assert-Equal 2 @($map['software\policies\anders'].Keys).Count 'alleen regels van een bekend type tellen mee; Binary, REG_NONE en wisregels niet'

        # Bij een conflict wint het laatste blok (gemeten met de Group Policy-engine op de runner).
        $conflict = New-PolBytes @((New-PolEntryBytes 'SOFTWARE\Policies\Dubbel' 'Waarde' 4 (New-PolDword 1111)), (New-PolEntryBytes 'SOFTWARE\Policies\Dubbel' 'Waarde' 4 (New-PolDword 2222)))
        $conflictMap = ConvertTo-RiseRegistryMap -Settings (ConvertFrom-RisePolBytes -Bytes $conflict -Scope machine) -Scope machine
        Assert-Equal ([int64] 2222) ([int64] $conflictMap['software\policies\dubbel']['waarde']['Value']) 'het laatste blok wint'

        foreach ($bad in @(
                [byte[]] @(0x50, 0x52, 0x65),
                [byte[]] @(0x50, 0x52, 0x65, 0x67, 2, 0, 0, 0),
                [byte[]] @(0x41, 0x42, 0x43, 0x44, 1, 0, 0, 0),
                ([byte[]] ((New-PolBytes @($none))[0..40]))
            )) {
            Assert-Throws { Merge-RisePolicyBytes -Existing $bad -Block $block -New $new -Purge $null } 'pol-invalid' 'een bestaand bestand dat geen geldig Registry.pol is, wordt niet overschreven'
        }
        Assert-Throws { Merge-RisePolicyBytes -Existing $existing -Block ([byte[]] @(1, 2, 3)) -New $new -Purge $null } 'pol-invalid' 'een ongeldig blok'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Firewall: verwachte regelnamen uit het plan en de regels van base, de pakketten en de websites van het profiel' -Action {
    $plan = @(
        [pscustomobject]@{ Operation = 'SetProfile'; Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
        [pscustomobject]@{ Operation = 'RemoveForeignRules'; Name = '*'; Except = 'rise-*' },
        [pscustomobject]@{ Operation = 'RemoveRiseRules'; Name = 'rise-*' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-base-b' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-base-a' },
        [pscustomobject]@{ Operation = 'Warning'; Name = 'rise-waarschuwing'; Message = 'Geen adres.' },
        [pscustomobject]@{ Operation = 'SkipRule'; Name = 'rise-overgeslagen'; Reason = 'geen adres' },
        [pscustomobject]@{ Operation = 'createrule'; Name = 'rise-hoofdletters' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'Ongeldige Naam' },
        [pscustomobject]@{ Operation = 'CreateRule'; Name = 'rise-base-a' }
    )
    $names = Get-RiseExpectedFirewallNames -Plan $plan
    Assert-Equal 'rise-base-a,rise-base-b' ($names -join ',') 'alleen CreateRule, gesorteerd, uniek en met een geldige naam'
    Assert-Equal 0 (Get-RiseExpectedFirewallNames -Plan $null).Count 'zonder plan geen namen'
    Assert-Equal 0 (Get-RiseExpectedFirewallNames -Plan @()).Count 'een leeg plan ook niet'

    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        Set-RiseRoot -Path $root
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
        $profile = Get-Content -LiteralPath (Join-Path $root 'state\profile.json') -Raw | ConvertFrom-Json
        $ceiling = Get-Content -LiteralPath (Join-Path $root 'policy\ceiling.json') -Raw | ConvertFrom-Json
        $resolved = Resolve-RiseProfileApps -Profile $profile -Ceiling $ceiling
        $policy = Join-Path $root 'policy'

        $rules = Get-RiseFirewallRulesForProfile -PolicyRoot $policy -Resolved $resolved -Packs @('rise-testapp') -Sites @('exam.example.nl')
        Assert-Equal 'rise-azure-wireserver,rise-testapp-license,rise-edge-sites-1' (@($rules | ForEach-Object { $_.name }) -join ',') 'base, pakket en Edge'
        $resolver = { param($HostName) return '192.0.2.10' }
        $realPlan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
        Assert-Equal 'rise-azure-wireserver,rise-edge-sites-1,rise-testapp-license' ((Get-RiseExpectedFirewallNames -Plan $realPlan) -join ',') 'de namen uit een echt plan'
        $failing = { param($HostName) throw 'dns-down' }
        $partial = @(Get-RiseFirewallPlan -Rules $rules -Resolver $failing -SkipUnresolved)
        Assert-Equal 'rise-azure-wireserver' ((Get-RiseExpectedFirewallNames -Plan $partial) -join ',') 'overgeslagen regels staan niet in de verwachte lijst'
        Assert-True (@($partial | Where-Object { $_.Operation -ceq 'Warning' }).Count -ge 1 -and @($partial | Where-Object { $_.Operation -ceq 'SkipRule' }).Count -ge 1) 'het plan heeft wel een waarschuwing en een overgeslagen regel'

        $noSites = Get-RiseFirewallRulesForProfile -PolicyRoot $policy -Resolved $resolved -Packs @('rise-testapp') -Sites @()
        Assert-Equal 'rise-azure-wireserver,rise-testapp-license' (@($noSites | ForEach-Object { $_.name }) -join ',') 'zonder websites geen Edge-regel'
        $noPacks = Get-RiseFirewallRulesForProfile -PolicyRoot $policy -Resolved $resolved -Packs @() -Sites @()
        Assert-Equal 'rise-azure-wireserver' (@($noPacks | ForEach-Object { $_.name }) -join ',') 'zonder pakketten alleen base'

        Remove-Item -LiteralPath (Join-Path $policy 'firewall\packs\rise-testapp.json')
        Assert-Throws { Get-RiseFirewallRulesForProfile -PolicyRoot $policy -Resolved $resolved -Packs @('rise-testapp') -Sites @() } 'pack-firewall-missing' 'eindpunten in pack.json maar geen firewallbestand'
        $withoutEndpoints = $resolved.Packs['rise-testapp'].PSObject.Copy()
        $withoutEndpoints.endpoints = @()
        $resolvedNoEndpoints = [pscustomobject]@{ Packs = @{ 'rise-testapp' = $withoutEndpoints } }
        $silent = Get-RiseFirewallRulesForProfile -PolicyRoot $policy -Resolved $resolvedNoEndpoints -Packs @('rise-testapp') -Sites @()
        Assert-Equal 'rise-azure-wireserver' (@($silent | ForEach-Object { $_.name }) -join ',') 'een pakket zonder eindpunten heeft geen regelbestand nodig'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Taak: Taakplanner zelf leest de XML zonder fout (alleen inlezen, niets wordt geregistreerd)' -Action {
    $service = $null
    try {
        $service = New-Object -ComObject 'Schedule.Service'
        $service.Connect()
    }
    catch {
        'overgeslagen: Taakplanner is hier niet te bereiken' | Out-Host
        return
    }
    $definition = $service.NewTask(0)
    $definition.XmlText = (New-RiseFirstBootTaskXml)
    Assert-True (@('SYSTEM', 'S-1-5-18', 'NT AUTHORITY\SYSTEM') -contains [string] $definition.Principal.UserId) 'SYSTEM'
    Assert-Equal 1 ([int] $definition.Principal.RunLevel) 'hoogste rechten (TASK_RUNLEVEL_HIGHEST)'
    Assert-Equal 1 ([int] $definition.Triggers.Count) 'een trigger'
    Assert-Equal 8 ([int] $definition.Triggers.Item(1).Type) 'bij het opstarten (TASK_TRIGGER_BOOT)'
    Assert-Equal 3 ([int] $definition.Settings.RestartCount) 'drie nieuwe pogingen'
    Assert-Equal 'PT1M' $definition.Settings.RestartInterval 'een minuut tussen de pogingen'
    Assert-Equal 'PT1H' $definition.Settings.ExecutionTimeLimit 'een uur'
    Assert-Equal 1 ([int] $definition.Actions.Count) 'een actie'
    $action = $definition.Actions.Item(1)
    Assert-True ($action.Path -like '*\WindowsPowerShell\v1.0\powershell.exe') 'Windows PowerShell 5.1'
    Assert-True ($action.Arguments -ceq (New-RiseScriptCommandLine -ScriptPath 'C:\RISE\bin\first-boot.ps1' -ScriptArguments '-Apply')) 'opdrachtregel zoals de Taakplanner haar teruggeeft'
}

Invoke-ImageTest -Name 'Echte lezers: dsregcmd en een dienst in plan-modus veranderen niets' -Action {
    Assert-True ((Get-RiseEntraJoined) -is [bool]) 'dsregcmd geeft waar of onwaar'
    $plan = Set-RiseServiceDisabled -Name 'seclogon'
    Assert-True (-not $plan.Applied) 'zonder -Apply is het een plan'
    Assert-Equal $plan.Before $plan.After 'het plan wijzigt de dienst niet'
}

Invoke-ImageTest -Name 'Beleid verversen en de paden van de twee lagen van het lokale beleid' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $runner = { [void] $calls.Add('gpupdate'); return 0 }.GetNewClosure()
    Assert-True ($null -eq (Invoke-RiseGroupPolicyRefresh -Runner $runner)) 'plan geeft niets terug'
    Assert-Equal 0 $calls.Count 'plan voert niets uit'
    Assert-Equal 0 (Invoke-RiseGroupPolicyRefresh -Apply -Runner $runner) 'uitvoeren geeft de exitcode'
    Assert-Equal 1 $calls.Count 'eenmaal uitgevoerd'
    Assert-Equal (Join-Path (Join-Path $env:SystemRoot 'System32\GroupPolicy') 'Machine\Registry.pol') (Get-RiseMachinePolPath -GroupPolicyRoot (Join-Path $env:SystemRoot 'System32\GroupPolicy')) 'pad van Registry.pol van de computer'
    Assert-Equal 'D:\GPO\Machine\Registry.pol' (Get-RiseMachinePolPath -GroupPolicyRoot 'D:\GPO') 'pad met een opgegeven hoofdmap'
    Assert-Equal 'D:\GPU\S-1-5-32-545\User\Registry.pol' (Get-RiseNonAdminPolPath -GroupPolicyUsersRoot 'D:\GPU') 'pad van de laag voor niet-beheerders (de groep Users)'
    Assert-True ((Get-RiseNonAdminPolPath) -match '\\(System32|Sysnative)\\GroupPolicyUsers\\S-1-5-32-545\\User\\Registry\.pol\z') 'standaardpad (Sysnative in een 32-bits proces)'
    Assert-Equal 'D:\GPO\Machine\Registry.pol' (Get-RiseLayerPolPath -Scope machine -GroupPolicyRoot 'D:\GPO' -GroupPolicyUsersRoot 'D:\GPU') 'laag machine'
    Assert-Equal 'D:\GPU\S-1-5-32-545\User\Registry.pol' (Get-RiseLayerPolPath -Scope nonadmin -GroupPolicyRoot 'D:\GPO' -GroupPolicyUsersRoot 'D:\GPU') 'laag nonadmin'
}

Invoke-ImageTest -Name 'Lagen van het beleid: de vaste instellingen van de build, wat een laag moet bevatten en het schrijven met teruglezen' -Action {
    $workspace = New-RuntimeWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        Set-RiseRoot -Path $root
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
        $profile = Get-Content -LiteralPath (Join-Path $root 'state\profile.json') -Raw | ConvertFrom-Json
        $policy = Join-Path $root 'policy'

        $machine = Get-RiseStagedPolicySettings -Scope machine
        Assert-Equal 2 @($machine).Count 'twee vaste instellingen voor de computer'
        Assert-True (@($machine | Where-Object { $_.scope -ne 'machine' }).Count -eq 0) 'Registry.pol wordt met de scope van de laag gelezen'
        $nonAdmin = Get-RiseStagedPolicySettings -Scope nonadmin -PolicyRoot $policy
        Assert-Equal 2 @($nonAdmin).Count 'twee vaste instellingen voor niet-beheerders'

        $expectedMachine = Get-RiseExpectedPolicySettings -Scope machine -Profile $profile
        $fixedNames = @($expectedMachine | Where-Object { $_.name -in 'DownloadRestrictions', 'TurnOffWindowsCopilot' } | ForEach-Object { $_.name } | Sort-Object)
        Assert-Equal 'DownloadRestrictions,TurnOffWindowsCopilot' ($fixedNames -join ',') 'de vaste instellingen staan erin'
        Assert-True (@($expectedMachine | Where-Object { $_.name -eq 'HomepageLocation' -and $_.value -eq 'https://exam.example.nl/start' }).Count -eq 1) 'en de Edge-instellingen van het profiel, met de startpagina'
        Assert-Equal 2 (Get-RiseExpectedPolicySettings -Scope nonadmin -Profile $profile).Count 'de laag voor niet-beheerders heeft geen Edge-instellingen'
        Assert-Equal 2 (Get-RiseExpectedPolicySettings -Scope machine -Profile $null).Count 'zonder profiel alleen de vaste instellingen'

        # Zonder gecompileerde Registry.pol gelden de bronnen in policy\registry.
        Remove-Item -LiteralPath (Join-Path $policy 'gpo') -Recurse
        Assert-Throws { Get-RiseStagedPolicySettings -Scope machine } 'policy-source-missing-machine' 'geen gecompileerd bestand en geen bronnen'
        $sources = Join-Path $policy 'registry'
        New-Item -ItemType Directory -Path $sources | Out-Null
        [IO.File]::WriteAllText((Join-Path $sources 'basis.json'), '{"schemaVersion":1,"settings":[{"scope":"machine","key":"SOFTWARE\\Policies\\Basis","name":"Uit","type":"DWord","value":0,"note":"x"},{"scope":"nonadmin","key":"Software\\Policies\\Gebruiker","name":"Aan","type":"DWord","value":1,"note":"y"}]}')
        Assert-Equal 'Uit' (Get-RiseStagedPolicySettings -Scope machine)[0].name 'bron voor de computer'
        Assert-Equal 'Aan' (Get-RiseStagedPolicySettings -Scope nonadmin)[0].name 'bron voor niet-beheerders'
        [IO.File]::WriteAllText((Join-Path $sources 'basis.json'), '{"schemaVersion":1,"settings":[{"scope":"machine","key":"SOFTWARE\\Policies\\Basis","name":"Uit","type":"DWord","value":0,"note":"x"}]}')
        Assert-Throws { Get-RiseStagedPolicySettings -Scope nonadmin } 'policy-source-empty-nonadmin' 'een laag zonder vaste instellingen is een fout'
        [IO.File]::WriteAllText((Join-Path $sources 'basis.json'), '{"schemaVersion":1,"settings":[{"scope":"machine","key":"SOFTWARE\\Policies\\Basis","name":"Uit","type":"DWord","value":0,"note":"x"},{"scope":"nonadmin","key":"Software\\Policies\\Gebruiker","name":"Aan","type":"DWord","value":1,"note":"y"}]}')

        # Een laag schrijven, teruglezen en vervangen.
        $layer = Join-Path $workspace 'GroupPolicy\Machine\Registry.pol'
        Assert-True ($null -eq (Read-RisePolicyLayer -Path $layer -Scope machine)) 'een laag die er niet is, geeft $null'
        $settings = @(
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Een'; name = 'Naam'; type = 'String'; value = 'waarde' },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Een'; name = 'Getal'; type = 'DWord'; value = [int64] 4294967295 }
        )
        $info = Write-RisePolicyLayer -Path $layer -Settings $settings -Purge $null -Scope machine
        Assert-Equal 2 $info.Added 'twee regels geschreven'
        Assert-True $info.Changed 'een nieuw bestand is veranderd'
        Assert-True (-not (Test-Path -LiteralPath ($layer + '.new'))) 'geen tijdelijk bestand'
        Assert-Equal 2 (Read-RisePolicyLayer -Path $layer -Scope machine).Count 'teruggelezen'
        $first = [IO.File]::ReadAllBytes($layer)
        $second = Write-RisePolicyLayer -Path $layer -Settings $settings -Purge $null -Scope machine
        Assert-True (-not $second.Changed) 'opnieuw schrijven verandert niets'
        Assert-Equal ([BitConverter]::ToString($first)) ([BitConverter]::ToString([IO.File]::ReadAllBytes($layer))) 'opnieuw schrijven geeft dezelfde bytes'
        $third = Write-RisePolicyLayer -Path $layer -Settings @([pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Een'; name = 'Naam'; type = 'String'; value = 'andere waarde' }) -Purge $null -Scope machine
        Assert-True $third.Changed 'een andere waarde is wel een wijziging'
        Assert-Equal 2 (Read-RisePolicyLayer -Path $layer -Scope machine).Count 'de regel die RISE niet meer zet, blijft staan: RISE wist alleen wat het zelf opnieuw zet of in Purge noemt'
        $layerSettings = Read-RisePolicyLayer -Path $layer -Scope machine
        Assert-Equal 'andere waarde' (@($layerSettings | Where-Object { $_.name -eq 'Naam' })[0].value) 'de nieuwe waarde wint'
        Assert-Throws { Write-RisePolicyLayer -Path $layer -Settings @() -Purge $null -Scope machine } 'pol-empty-machine' 'een lege laag geldt als mislukt'
        Assert-Equal 2 (Read-RisePolicyLayer -Path $layer -Scope machine).Count 'het oude bestand blijft staan na een mislukte poging'
        Assert-True (-not (Test-Path -LiteralPath ($layer + '.new'))) 'ook dan geen tijdelijk bestand'

        # Een bestaande laag met regels van anderen (AppLocker zet REG_NONE) blijft staan, ook als het bestand Hidden is.
        $foreign = Join-Path $workspace 'GroupPolicy2\Machine\Registry.pol'
        New-Item -ItemType Directory -Path (Split-Path -Parent $foreign) -Force | Out-Null
        $none = New-PolEntryBytes 'Software\Policies\Microsoft\Windows\SrpV2' '' 0
        [IO.File]::WriteAllBytes($foreign, (New-PolBytes @($none)))
        [IO.File]::SetAttributes($foreign, ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::Archive))
        $written = Write-RisePolicyLayer -Path $foreign -Settings $settings -Purge $null -Scope machine
        Assert-Equal 1 $written.Kept 'de regel van AppLocker blijft staan'
        Assert-True ([IO.File]::GetAttributes($foreign).HasFlag([IO.FileAttributes]::Hidden)) 'de kenmerken van het bestand komen terug'
        Assert-Equal 3 (Read-RisePolEntries -Bytes ([IO.File]::ReadAllBytes($foreign))).Count 'een bestaande regel en twee van RISE'
        Assert-Equal 2 (Read-RisePolicyLayer -Path $foreign -Scope machine).Count 'de lezer slaat regels van een ander type over'

        # Een bestand dat geen Registry.pol is, blijft ongemoeid.
        $broken = Join-Path $workspace 'GroupPolicy3\Machine\Registry.pol'
        New-Item -ItemType Directory -Path (Split-Path -Parent $broken) -Force | Out-Null
        [IO.File]::WriteAllText($broken, 'dit is geen Registry.pol', [Text.Encoding]::ASCII)
        Assert-Throws { Write-RisePolicyLayer -Path $broken -Settings $settings -Purge $null -Scope machine } 'pol-invalid' 'een bestand dat niet klopt, wordt niet overschreven'
        Assert-Equal 'dit is geen Registry.pol' ([IO.File]::ReadAllText($broken)) 'het bestand is ongewijzigd'

        # De verwachte en de huidige inhoud samen, voor de probe.
        New-Item -ItemType Directory -Path (Join-Path $workspace 'GroupPolicyUsers') | Out-Null
        $files = Get-RisePolicyFiles -Profile $profile -PolicyRoot $policy -GroupPolicyRoot (Join-Path $workspace 'GroupPolicy') -GroupPolicyUsersRoot (Join-Path $workspace 'GroupPolicyUsers')
        Assert-True ($null -ne $files.MachineActual -and $null -eq $files.NonAdminActual) 'de laag van de computer is er, die voor niet-beheerders niet'
        Assert-True ($files.MachineActual.ContainsKey('software\policies\een')) 'de huidige inhoud is een tabel met sleutels in kleine letters'
        Assert-True (@($files.MachineExpected).Count -ge 1 -and @($files.NonAdminExpected).Count -ge 1) 'de verwachte inhoud'
        Assert-True ($files.MachineGpt -eq $false -and $files.NonAdminGpt -eq $false) 'zonder gpt.ini klopt geen van beide lagen'
        $null = Update-RiseGptIni -Path (Get-RiseGptPath -Scope machine -GroupPolicyRoot (Join-Path $workspace 'GroupPolicy')) -Scope machine
        $files = Get-RisePolicyFiles -Profile $profile -PolicyRoot $policy -GroupPolicyRoot (Join-Path $workspace 'GroupPolicy') -GroupPolicyUsersRoot (Join-Path $workspace 'GroupPolicyUsers')
        Assert-True ($files.MachineGpt -eq $true -and $files.NonAdminGpt -eq $false) 'de gpt.ini van de computer klopt, die van niet-beheerders niet'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'gpt.ini: Test-RiseGptIni leest alleen; Update-RiseGptIni (RisePolicy) bewaart wat er staat en verhoogt de helft van Version die bij de laag hoort' -Action {
    $registry = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
    $machineTool = '{D02B1F72-3407-48AE-BA88-E8213C6761F1}'
    $userTool = '{D02B1F73-3407-48AE-BA88-E8213C6761F1}'
    $otherTool = '{00000000-0000-0000-0000-000000000062}'
    $crlf = "`r`n"
    $workspace = New-RuntimeWorkspace
    try {
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
        $path = Join-Path $workspace 'GroupPolicy\gpt.ini'
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) | Out-Null
        $check = {
            param([string] $Text, [string] $Scope)
            [IO.File]::WriteAllText($path, $Text, [Text.Encoding]::ASCII)
            return [bool] (Test-RiseGptIni -Path $path -Scope $Scope)
        }.GetNewClosure()
        $machineList = 'gPCMachineExtensionNames=[' + $registry + $machineTool + ']'
        $userList = 'gPCUserExtensionNames=[' + $registry + $userTool + ']'

        # Test-RiseGptIni: de lijst met de Registry-extensie en een versienummer voor deze laag. Alleen lezen.
        Assert-True (-not (Test-RiseGptIni -Path (Join-Path $workspace 'weg.ini') -Scope machine)) 'een bestand dat er niet is, klopt niet'
        Assert-True (& $check ('[General]' + $crlf + $machineList + $crlf + 'Version=1' + $crlf) 'machine') 'de gemeten tekst voor de computer klopt'
        Assert-True (& $check ('[General]' + $crlf + $userList + $crlf + 'Version=65536' + $crlf) 'nonadmin') 'de gemeten tekst voor niet-beheerders klopt'
        Assert-True (-not (& $check ('[General]' + $crlf + $machineList + $crlf + 'Version=1' + $crlf) 'nonadmin')) 'de lijst en de versie voor de computer gelden niet voor de gebruikerslaag'
        Assert-True (-not (& $check ('[General]' + $crlf + $userList + $crlf + 'Version=65536' + $crlf) 'machine')) 'en andersom'
        Assert-True (& $check ('[General]' + $crlf + 'gPCMachineExtensionNames=[' + $registry + $otherTool + ']' + $crlf + 'Version=2' + $crlf) 'machine') 'een andere tweede extensie (zoals op de runner) telt'
        Assert-True (& $check ('[General]' + "`n" + $machineList + "`n" + 'Version=4' + "`n") 'machine') 'regeleinden met alleen LF'
        Assert-True (& $check ('[general]' + $crlf + 'gpcmachineextensionnames=[' + $registry.ToLowerInvariant() + $machineTool + ']' + $crlf + 'version=3' + $crlf) 'machine') 'namen en GUID zijn niet hoofdlettergevoelig'
        Assert-True (-not (& $check ('[General]' + $crlf + 'gPCMachineExtensionNames=[' + $otherTool + $machineTool + ']' + $crlf + 'Version=1' + $crlf) 'machine')) 'zonder de Registry-extensie klopt het niet'
        Assert-True (-not (& $check ('[General]' + $crlf + $machineList + $crlf) 'machine')) 'zonder Version klopt het niet'
        Assert-True (-not (& $check ('[General]' + $crlf + $machineList + $crlf + 'Version=abc' + $crlf) 'machine')) 'met een onleesbare Version klopt het niet'
        Assert-True (-not (& $check ('[General]' + $crlf + $machineList + $crlf + 'Version=65536' + $crlf) 'machine')) 'een versie waarvan de computerhelft 0 is, klopt niet voor de computer'
        Assert-True (-not (& $check ('[Ander]' + $crlf + $machineList + $crlf + 'Version=1' + $crlf) 'machine')) 'regels buiten [General] tellen niet'

        # Update-RiseGptIni schrijft wat Test-RiseGptIni verwacht, bewaart wat er staat en verhoogt de goede helft.
        Remove-Item -LiteralPath $path -Force
        $new = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal ('[General]' + $crlf + $machineList + $crlf + 'Version=1' + $crlf) ([IO.File]::ReadAllText($path)) 'een nieuw bestand voor de computer'
        Assert-True (Test-RiseGptIni -Path $path -Scope machine) 'dat klopt voor Test-RiseGptIni'
        $next = Update-RiseGptIni -Path $path -Scope machine
        Assert-True ($next.OldVersion -eq 1 -and $next.NewVersion -eq 2 -and -not $next.ListChanged) 'een tweede aanroep verhoogt alleen de versie'
        $userPath = Get-RiseGptPath -Scope nonadmin -GroupPolicyUsersRoot (Join-Path $workspace 'GroupPolicyUsers')
        Assert-Equal (Join-Path $workspace 'GroupPolicyUsers\S-1-5-32-545\gpt.ini') $userPath 'pad van de gpt.ini van niet-beheerders'
        $null = Update-RiseGptIni -Path $userPath -Scope nonadmin
        Assert-Equal ('[General]' + $crlf + $userList + $crlf + 'Version=65536' + $crlf) ([IO.File]::ReadAllText($userPath)) 'een nieuw bestand voor niet-beheerders'
        Assert-True (Test-RiseGptIni -Path $userPath -Scope nonadmin) 'dat klopt voor Test-RiseGptIni'
        $userNext = Update-RiseGptIni -Path $userPath -Scope nonadmin
        Assert-True ($userNext.OldVersion -eq 65536 -and $userNext.NewVersion -eq 131072) 'voor niet-beheerders gaat de bovenste helft omhoog'

        $runner = '[General]' + $crlf + 'gPCMachineExtensionNames=[' + $registry + $otherTool + ']' + $crlf + 'Version=2' + $crlf
        [IO.File]::WriteAllText($path, $runner, [Text.Encoding]::ASCII)
        [IO.File]::SetAttributes($path, ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System))
        $kept = Update-RiseGptIni -Path $path -Scope machine
        Assert-Equal ('[General]' + $crlf + 'gPCMachineExtensionNames=[' + $registry + $otherTool + ']' + $crlf + 'Version=3' + $crlf) ([IO.File]::ReadAllText($path)) 'een bestaande lijst met de Registry-extensie blijft zoals ze is; alleen de versie gaat omhoog'
        Assert-True ([IO.File]::GetAttributes($path).HasFlag([IO.FileAttributes]::Hidden)) 'de kenmerken van het bestand komen terug'
        [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal)

        $others = '[General]' + $crlf + 'displayName=Lokaal beleid' + $crlf + 'gPCMachineExtensionNames=[' + $otherTool + ']' + $crlf + 'Version=7' + $crlf + '[Ander]' + $crlf + 'x=1' + $crlf
        [IO.File]::WriteAllText($path, $others, [Text.Encoding]::ASCII)
        $added = Update-RiseGptIni -Path $path -Scope machine
        $text = [IO.File]::ReadAllText($path)
        Assert-True ($added.ListChanged -and $added.NewVersion -eq 8) 'ontbreekt de Registry-extensie, dan komt ze erbij en gaat de versie omhoog'
        Assert-True ($text.Contains('displayName=Lokaal beleid' + $crlf) -and $text.Contains('[Ander]' + $crlf + 'x=1' + $crlf) -and $text.Contains('[' + $otherTool + ']')) 'andere regels, kopjes en extensies blijven staan'
        Assert-True (Test-RiseGptIni -Path $path -Scope machine) 'daarna klopt het voor Test-RiseGptIni'

        # Een lijst of versie die de functie niet begrijpt, is een fout en laat het bestand ongewijzigd.
        $garbage = '[General]' + $crlf + 'gPCMachineExtensionNames=iets onverwachts' + $crlf + 'Version=1' + $crlf
        [IO.File]::WriteAllText($path, $garbage, [Text.Encoding]::ASCII)
        Assert-Throws { Update-RiseGptIni -Path $path -Scope machine } 'gpt.ini' 'een lijst die niet te lezen is'
        Assert-Equal $garbage ([IO.File]::ReadAllText($path)) 'het bestand is ongewijzigd'

        Assert-True ((Get-RiseGptPath -Scope machine) -match '\\(System32|Sysnative)\\GroupPolicy\\gpt\.ini\z') 'standaardpad van de computer'
        Assert-True ((Get-RiseGptPath -Scope nonadmin) -match '\\(System32|Sysnative)\\GroupPolicyUsers\\S-1-5-32-545\\gpt\.ini\z') 'standaardpad van niet-beheerders'
        Assert-Equal (Join-Path $workspace 'GroupPolicy\gpt.ini') (Get-RiseGptPath -Scope machine -GroupPolicyRoot (Join-Path $workspace 'GroupPolicy')) 'pad van de gpt.ini van de computer'
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Lijsten van andere modules: ConvertTo-RiseFlatList maakt van elke vorm een platte lijst' -Action {
    $flat = ConvertTo-RiseFlatList @(@(1, 2), @($null, @(3)), 4)
    Assert-Equal '1,2,3,4' ($flat -join ',') 'geneste lijsten worden plat, lege waarden vallen weg'
    $single = ConvertTo-RiseFlatList ([pscustomobject]@{ key = 'a' })
    Assert-Equal 1 @($single).Count 'een los object wordt een lijst van een'
    $none = ConvertTo-RiseFlatList $null
    Assert-Equal 0 @($none).Count 'null wordt een lege lijst'
    $text = ConvertTo-RiseFlatList @('ab', 'cd')
    Assert-Equal 'ab,cd' ($text -join ',') 'tekst wordt niet in tekens gesplitst'
    $table = ConvertTo-RiseFlatList @(@{ key = 'a' }, @{ key = 'b' })
    Assert-Equal 2 @($table).Count 'een hashtable blijft een item'

    $nested = , @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = '1'; type = 'String'; value = 'x' })
    $map = ConvertTo-RiseRegistryMap -Settings $nested
    Assert-Equal 'x' $map['k']['1']['Value'] 'ConvertTo-RiseRegistryMap leest ook een lijst in een lijst'
    $mixed = @([pscustomobject]@{ scope = 'machine'; key = 'K'; name = '1'; type = 'String'; value = 'm' }, [pscustomobject]@{ scope = 'nonadmin'; key = 'K'; name = '1'; type = 'String'; value = 'n' }, [pscustomobject]@{ scope = $null; key = 'Z'; name = 'a'; type = 'String'; value = 'z' })
    Assert-Equal 'm' (ConvertTo-RiseRegistryMap -Settings $mixed)['k']['1']['Value'] 'standaard de laag van de computer'
    Assert-Equal 'n' (ConvertTo-RiseRegistryMap -Settings $mixed -Scope nonadmin)['k']['1']['Value'] 'de laag voor niet-beheerders'
    Assert-True ((ConvertTo-RiseRegistryMap -Settings $mixed -Scope nonadmin).ContainsKey('z')) 'een instelling zonder scope telt voor elke laag'
}

Invoke-ImageTest -Name 'Bestandsrechten: Protect-RiseStateFile geeft SYSTEM en beheerders alles en gebruikers alleen lezen' -Action {
    $workspace = New-RuntimeWorkspace
    $file = Join-Path $workspace 'profile.json'
    try {
        [IO.File]::WriteAllText($file, '{}')
        Protect-RiseStateFile -Path $file
        $acl = Get-Acl -LiteralPath $file
        Assert-True $acl.AreAccessRulesProtected 'overerving staat uit'
        $rules = @($acl.Access | ForEach-Object { $_ })
        Assert-Equal 3 $rules.Count 'drie regels'
        $byIdentity = @{}
        foreach ($rule in $rules) {
            $sid = $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
            $byIdentity[$sid] = [string] $rule.FileSystemRights
        }
        Assert-True ($byIdentity['S-1-5-18'] -match 'FullControl') 'SYSTEM: alles'
        Assert-True ($byIdentity['S-1-5-32-544'] -match 'FullControl') 'beheerders: alles'
        Assert-True ($byIdentity['S-1-5-32-545'] -match 'ReadAndExecute' -and $byIdentity['S-1-5-32-545'] -notmatch 'Write|Modify|FullControl|Delete') 'gebruikers: alleen lezen'
    }
    finally {
        # Zonder beheerdersrechten kan dit proces het beschermde testbestand anders niet meer verwijderen.
        if (Test-Path -LiteralPath $file) { & icacls.exe $file /reset | Out-Null }
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Write-TestSummary
