Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de VM. Bijna alleen lezen: er verandert niets, op de
# laatste toets na (die maakt een nagemaakt verweesd profiel en laat het door de code verwijderen).
# Hij laat de lezers van de VM-code draaien die anders alleen met nepproviders getest zijn: de registratiestatus van de
# agent, de registerwaarde van de opdrachtregelauditing, het beleid van Edge, TenantId uit dsregcmd, de filters van de
# actieve firewallregels, de verweesde profielen van het vastleggen, de markering van de bouw-VM (met first-boot.ps1 zelf, op een
# tijdelijke map) en de build en de revisie van Windows voor de check xamlFixPresent. Wat hij meet, staat in de uitvoer; de README noemt het onder 'Open punten'.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

Invoke-ImageTest -Name 'Live: de lezers van de registratiestatus, de opdrachtregelauditing en het beleid van Edge geven de verwachte vorm' -Action {
    $registration = Get-RiseHostRegistrationState
    $verdict = Test-RiseHostRegistered -State $registration
    ('registratiestatus: sleutel ' + $registration.KeyExists + ', IsRegistered ' + $registration.IsRegistered + ' (' + $registration.IsRegisteredKind + '), token leeg ' + $registration.TokenBlank + ' => ' + $verdict.Reason) | Out-Host
    Assert-Equal 'KeyExists,IsRegisteredKind,IsRegistered,TokenBlank' (@($registration.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van de status'
    Assert-True ($registration.TokenBlank -is [bool]) 'TokenBlank is een boolean'
    Assert-True (-not $verdict.Registered) 'een wegwerp-runner is geen geregistreerde session host'

    $audit = Get-RiseCommandLineAuditValue
    $problems = Get-RiseCommandLineAuditingProblems
    ('opdrachtregelauditing: bestaat ' + $audit.Exists + ', type ' + $audit.Kind + ', waarde ' + $audit.Value + ' => problemen: ' + (@($problems) -join ',')) | Out-Host
    Assert-Equal 'Exists,Kind,Value' (@($audit.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van de registerwaarde'

    $edge = Get-RiseEdgeUrlPolicy
    ('beleid van Edge: ' + @($edge.Blocklist).Count + ' regels in URLBlocklist, ' + @($edge.Allowlist).Count + ' in URLAllowlist') | Out-Host
    Assert-Equal 'Blocklist,Allowlist' (@($edge.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van het beleid'
}

Invoke-ImageTest -Name 'Live: dsregcmd /status geeft een TenantId alleen als het apparaat gejoind is, in de vorm die de code verwacht' -Action {
    $exe = Get-RiseNativePath -Relative 'dsregcmd.exe'
    $output = (& $exe /status 2>&1 | Out-String)
    $joined = Test-RiseDsregcmdJoined -Output $output
    $tenantLines = @($output -split "`r?`n" | Where-Object { $_ -match '^\s*TenantId\s*:' })
    $tenant = Get-RiseDsregcmdTenantId -Output $output
    ('dsregcmd: AzureAdJoined ' + $joined + ', regels met TenantId ' + $tenantLines.Count + ', TenantId herkend ' + ($null -ne $tenant)) | Out-Host
    if (-not $joined) { Assert-True ($null -eq $tenant) 'zonder join herkent de code geen TenantId' }
    $reader = Get-RiseEntraTenantId
    Assert-True (($null -eq $reader) -or ($reader -cmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z')) 'de lezer geeft niets of een GUID in kleine letters'
}

Invoke-ImageTest -Name 'Live: de filters van de actieve uitgaande toestaanregels en het oordeel over een verbinding' -Action {
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore | ForEach-Object {
            [pscustomobject]@{ Name = [string] $_.Name; Enabled = [string] $_.Enabled; DefaultOutboundAction = [string] $_.DefaultOutboundAction }
        })
    foreach ($item in $profiles) { ('profiel ' + $item.Name + ': aan ' + $item.Enabled + ', uitgaand standaard ' + $item.DefaultOutboundAction) | Out-Host }
    Assert-Equal 3 $profiles.Count 'drie profielen'

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Outbound -Action Allow | Where-Object { ([string] $_.Enabled) -eq 'True' } | Select-Object -First 40)
    $details = Get-RiseFirewallRuleDetails -Rules $rules
    $clock.Stop()
    ('filters van ' + $rules.Count + ' regels gelezen in ' + [int] $clock.Elapsed.TotalMilliseconds + ' ms; details ' + @($details).Count) | Out-Host
    Assert-Equal $rules.Count @($details).Count 'een detail per regel'
    foreach ($detail in @($details)) {
        Assert-Equal 'Outbound' $detail.Direction ('richting van ' + $detail.Name)
        Assert-Equal 'Allow' $detail.Action ('actie van ' + $detail.Name)
    }
    $samples = @($details | Where-Object { @($_.RemoteAddress).Count -gt 0 -and (@($_.RemoteAddress) -join ',') -ne 'Any' } | Select-Object -First 8)
    foreach ($sample in $samples) {
        ('voorbeeld: ' + $sample.Name + ' | adres ' + (@($sample.RemoteAddress) -join ',') + ' => ' + (ConvertTo-RiseFirewallSetKey $sample.RemoteAddress -Kind address) +
            ' | poort ' + (@($sample.RemotePort) -join ',') + ' => ' + (ConvertTo-RiseFirewallSetKey $sample.RemotePort -Kind port) +
            ' | programma ' + $sample.Program + ' | service ' + $sample.Service) | Out-Host
    }

    $verdict = Get-RiseFirewallVerdict -Profiles $profiles -Rules $details -Program (Join-Path $env:SystemRoot 'System32\nslookup.exe') -Address '1.1.1.1' -Port 443
    ('oordeel over nslookup naar 1.1.1.1:443: ' + $verdict.Verdict + ' (' + $verdict.Reason + ')') | Out-Host
    Assert-True (@('blocked', 'unknown') -contains $verdict.Verdict) 'het oordeel is blocked of unknown'
    # De runner staat uitgaand open: het oordeel mag hier nooit blocked zijn.
    if (@($profiles | Where-Object { $_.DefaultOutboundAction -ne 'Block' }).Count -gt 0) { Assert-Equal 'unknown' $verdict.Verdict 'een open firewall sluit niets uit' }
}

# De verweesde profielen van het vastleggen. Op de runner staan er na Live-PrepareCapture profielen van tijdelijke accounts die geladen
# blijven: die moeten gemeld worden en blijven staan. Een profiel dat niet geladen is, wordt echt verwijderd: daarvoor maakt de toets
# een nagemaakt profiel (een invoer in ProfileList en een map van een account dat niet bestaat). Telt Windows de invoer niet als profiel,
# dan slaat de toets dat deel over.
Invoke-ImageTest -Name 'Live: verweesde profielen van het vastleggen: de echte lezers, een geladen profiel blijft staan en een profiel dat niet geladen is, wordt echt verwijderd' -Action {
    $found = Get-RiseCaptureLeftoverProfile
    ('verweesde profielen van het vastleggen: ' + @($found).Count + ' (' + (@($found | ForEach-Object { $_.Name + ' geladen ' + $_.Loaded + ' ' + $_.Source }) -join ', ') + ')') | Out-Host
    Assert-True ($found -is [array]) 'een lijst'
    foreach ($item in $found) {
        Assert-True (([string] $item.Name) -cmatch '\Arise-[A-Za-z0-9-]{1,30}(\.[A-Za-z0-9_-]{1,64})?\z') ('een naam van een rise-map: ' + $item.Name)
        Assert-True (([string] $item.Sid) -cmatch '\AS-1-5-21-') ('een lokale SID: ' + $item.Sid)
        Assert-True (@('profile', 'folder') -contains [string] $item.Source) 'de bron is profile of folder'
    }

    $loaded = @($found | Where-Object { $_.Loaded })
    if ($loaded.Count -gt 0) {
        $plan = Remove-RiseCaptureLeftoverProfile
        Assert-Equal @($found).Count @($plan).Count 'het plan noemt elk gevonden profiel'
        foreach ($path in @($loaded | ForEach-Object { $_.Path })) { Assert-True (Test-Path -LiteralPath $path) ('een plan verandert niets: ' + $path) }
    }

    $users = Join-Path $env:SystemDrive 'Users'
    $folder = Join-Path $users 'rise-lt-orphan'
    $sid = 'S-1-5-21-1000000001-1000000002-1000000003-1999'
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\' + $sid
    try {
        [void] [System.IO.Directory]::CreateDirectory((Join-Path $folder 'AppData'))
        [System.IO.File]::WriteAllText((Join-Path $folder 'AppData\x.txt'), 'x')
        [void] (New-Item -Path $key -Force)
        [void] (New-ItemProperty -LiteralPath $key -Name 'ProfileImagePath' -PropertyType ExpandString -Value $folder -Force)
        [void] (New-ItemProperty -LiteralPath $key -Name 'Flags' -PropertyType DWord -Value 0 -Force)
        [void] (New-ItemProperty -LiteralPath $key -Name 'State' -PropertyType DWord -Value 0 -Force)
        $listed = @(Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $sid + "'"))
        ('nagemaakt profiel: Win32_UserProfile telt het mee ' + ($listed.Count -gt 0) + ' (geladen ' + $(if ($listed.Count -gt 0) { [string] $listed[0].Loaded } else { '-' }) + ')') | Out-Host
        if ($listed.Count -eq 0) {
            'SKIP: Windows telt een nagemaakte invoer in ProfileList niet als profiel; het echte verwijderen is hier niet te toetsen' | Out-Host
        }
        else {
            $all = Get-RiseCaptureLeftoverProfile
            $mine = @($all | Where-Object { $_.Sid -eq $sid })
            Assert-Equal 1 $mine.Count 'het nagemaakte profiel wordt gevonden'
            Assert-Equal 'profile' $mine[0].Source 'als profiel'
            Assert-True (-not $mine[0].Loaded) 'niet geladen'
            $results = Remove-RiseCaptureLeftoverProfile -Apply
            $own = @($results | Where-Object { $_.Sid -eq $sid })
            Assert-Equal 1 $own.Count 'een resultaat voor het nagemaakte profiel'
            ('nagemaakt profiel: ' + $own[0].Result + ' ' + $own[0].Detail) | Out-Host
            Assert-Equal 'removed' $own[0].Result ('het profiel is verwijderd: ' + $own[0].Detail)
            Assert-True (-not (Test-Path -LiteralPath $folder)) 'de map is weg'
            Assert-True (-not (Test-Path -LiteralPath $key)) 'de invoer in ProfileList is weg'
            foreach ($result in $results) {
                if ($result.Sid -ne $sid) { Assert-True (@('loaded', 'removed', 'failed') -contains $result.Result) ('een bekend resultaat voor ' + $result.Name) }
            }
        }
    }
    finally {
        Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# De markering van de bouw-VM (state\build-vm.marker). first-boot.ps1 draait hier echt, met de echte modules, op een tijdelijke map en met de
# markering: dan doet het niets en schrijft het niets. De echte lezer van de markering en de echte provider van de probe zien haar. Er is
# geen herstart en geen taak RISE First Boot: dat is op de runner niet te toetsen.
Invoke-ImageTest -Name 'Live: met de markering van de bouw-VM slaapt first-boot.ps1 en schrijft niets; de echte lezer van de markering en de provider van de probe zien haar' -Action {
    $workspace = New-TestWorkspace
    try {
        $root = Join-Path $workspace 'RISE'
        $state = Join-Path $root 'state'
        [void] [System.IO.Directory]::CreateDirectory($state)
        [System.IO.File]::WriteAllText((Join-Path $state 'lockdown.json'), '{}')
        $marker = Join-Path $state 'build-vm.marker'
        Set-RiseRoot -Path $root
        $providers = New-RiseDefaultProviders
        Assert-True (-not (Test-RiseBuildMarker)) 'zonder het bestand is er geen markering'
        Assert-True (-not [bool] (& $providers['BuildMarker'])) 'de echte provider van de probe: geen markering'
        [System.IO.File]::WriteAllText($marker, 'RISE-BUILD-VM 1')
        Assert-True (Test-RiseBuildMarker) 'de echte lezer ziet de markering'
        Assert-True ([bool] (& $providers['BuildMarker']) ) 'de echte provider van de probe ziet haar ook'

        $tree = {
            param($Path)
            $base = $Path.TrimEnd('\') + '\'
            $entries = @(Get-ChildItem -LiteralPath $Path -Recurse -Force | ForEach-Object {
                    $length = 0
                    $ticks = 0
                    if (-not $_.PSIsContainer) { $length = $_.Length; $ticks = $_.LastWriteTimeUtc.Ticks }
                    $_.FullName.Substring($base.Length) + '|' + $length + '|' + $ticks
                })
            return (($entries | Sort-Object) -join "`n")
        }
        $before = & $tree $root
        $global:LASTEXITCODE = $null
        $output = @(& (Join-Path $imageRoot 'payload\scripts\first-boot.ps1') -Root $root -LibPath (Join-Path $imageRoot 'payload\scripts\lib') -Apply | ForEach-Object { [string] $_ })
        $exit = $global:LASTEXITCODE
        ('first-boot.ps1 met de markering: afsluitcode ' + $exit + ', uitvoer: ' + ($output -join ' | ')) | Out-Host
        Assert-Equal 0 $exit 'afsluitcode 0'
        Assert-Equal 1 $output.Count 'een regel uitvoer'
        Assert-True ($output[0] -match '^Slaapstand: de markering .*build-vm\.marker bestaat\.') 'het script slaapt'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'logs'))) 'geen logboek'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $state 'first-boot.json'))) 'geen first-boot.json'
        Assert-Equal $before (& $tree $root) 'er is niets geschreven of gewijzigd'
        Assert-True (Test-Path -LiteralPath $marker) 'de markering blijft: first-boot.ps1 haalt haar nooit zelf weg'
    }
    finally {
        Set-RiseRoot -Path 'C:\RISE'
        Remove-TestWorkspace -Path $workspace
    }
}

# De build en de revisie van Windows uit het register (CurrentBuildNumber en UBR) met de echte lezer van de probe, en de check xamlFixPresent die ze beoordeelt. De runner is
# Windows Server 2025 (build 26100): of zijn revisie boven de drempel ligt, is een meting en geen eis. Vast staat dat de lezer een geldig antwoord geeft en dat het oordeel bij
# de drempel van de build past.
Invoke-ImageTest -Name 'Live: de lezer van de build en de revisie van Windows en de check xamlFixPresent geven een bruikbaar antwoord op de echte machine' -Action {
    $windows = Get-RiseWindowsRevision
    ('Windows op de runner: build ' + $windows.Build + ', revisie ' + $windows.Revision) | Out-Host
    Assert-True ($windows.Build -cmatch '\A[0-9]{5}\z') ('de build is een getal van vijf cijfers: ' + $windows.Build)
    Assert-True ($windows.Revision -is [int] -and $windows.Revision -ge 0) 'de revisie is een geheel getal'
    $verdict = Test-RiseXamlFix -Windows $windows
    $threshold = 'geen drempel voor deze build'
    $expected = $true
    if (@('26100', '26200') -contains $windows.Build) { $threshold = 'drempel 8973'; $expected = ($windows.Revision -ge 8973) }
    ('xamlFixPresent op de runner: ' + $verdict + ' (' + $threshold + ')') | Out-Host
    Assert-Equal $expected $verdict 'het oordeel volgt de drempel van de build'
    $providers = New-RiseDefaultProviders
    $viaProvider = & $providers['WindowsRevision']
    Assert-Equal $windows.Build $viaProvider.Build 'de standaardprovider van de probe geeft dezelfde build'
    Assert-Equal $windows.Revision $viaProvider.Revision 'en dezelfde revisie'
}

Write-TestSummary
