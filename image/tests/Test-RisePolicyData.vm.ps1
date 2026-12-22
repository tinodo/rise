Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1 en (via Test-SettingsHosts.ps1) in PowerShell 7.
# Het controleert de echte gegevens in image/policy/registry en image/policy/firewall.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force

$registryDirectory = Join-Path (Get-ImageRoot) 'policy\registry'
$firewallDirectory = Join-Path (Get-ImageRoot) 'policy\firewall'

# Windows PowerShell 5.1 is traag met veel instellingen: de gegevens worden een keer geladen.
$script:Settings = @()
$script:Index = @{}
$script:Rules = @()
$script:Machine = $null
$script:Nonadmin = $null

$tsKey = 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$asrKey = 'SOFTWARE\Policies\Microsoft\Windows Defender\Windows Defender Exploit Guard\ASR'
$edgeKey = 'SOFTWARE\Policies\Microsoft\Edge'

function Get-SettingId {
    param([string] $Scope, [string] $Key, [string] $Name)
    return ($Scope + '|' + $Key + '|' + $Name).ToLowerInvariant()
}

function Get-RegistryValue {
    param([string] $Scope, [string] $Key, [string] $Name)
    $id = Get-SettingId $Scope $Key $Name
    if (-not $script:Index.ContainsKey($id)) { throw "Instelling ontbreekt: $Scope $Key $Name" }
    return $script:Index[$id].value
}

function Test-RegistryValueExists {
    param([string] $Scope, [string] $Key, [string] $Name)
    return $script:Index.ContainsKey((Get-SettingId $Scope $Key $Name))
}

function Get-Canonical {
    param($Setting)
    $value = $Setting.value
    if ($value -is [System.Array]) { $value = ($value -join '~') }
    return ($Setting.key + '|' + $Setting.name + '|' + $Setting.type + '|' + [string] $value).ToLowerInvariant()
}

Invoke-ImageTest -Name 'Registergegevens: alle bestanden laden zonder conflict, met een note en de juiste scope' -Action {
    $script:Settings = @(Get-RiseRegistrySettings -Directory $registryDirectory)
    Assert-True ($script:Settings.Count -gt 100) 'er zijn instellingen'
    $expectedScope = @{
        'rds.json' = 'machine'; 'windows.json' = 'machine'; 'defender.json' = 'machine'; 'edge.json' = 'machine'
        'office.json' = 'nonadmin'; 'shell.json' = 'nonadmin'
    }
    $perFile = @{}
    foreach ($setting in $script:Settings) {
        $id = Get-SettingId $setting.scope $setting.key $setting.name
        Assert-True (-not $script:Index.ContainsKey($id)) "geen dubbele instelling: $id"
        $script:Index[$id] = $setting
        Assert-True ($expectedScope.ContainsKey($setting.source)) "onverwacht bestand: $($setting.source)"
        Assert-Equal $expectedScope[$setting.source] $setting.scope "scope van $($setting.source): $($setting.name)"
        Assert-True (-not [string]::IsNullOrWhiteSpace($setting.note)) "note bij $($setting.source): $($setting.name)"
        Assert-True ($setting.note.Length -le 300) "note niet te lang bij $($setting.name)"
        $perFile[$setting.source] = 1 + $(if ($perFile.ContainsKey($setting.source)) { $perFile[$setting.source] } else { 0 })
    }
    foreach ($file in $expectedScope.Keys) { Assert-True ($perFile.ContainsKey($file) -and $perFile[$file] -gt 0) "$file heeft instellingen" }
    $script:Machine = @($script:Settings | Where-Object { $_.scope -ceq 'machine' })
    $script:Nonadmin = @($script:Settings | Where-Object { $_.scope -ceq 'nonadmin' })
    Assert-Equal $script:Settings.Count ($script:Machine.Count + $script:Nonadmin.Count) 'elke instelling heeft een scope'
}

Invoke-ImageTest -Name 'Remote Desktop: omleidingen uit, audio van de VM blijft aan, sessielimieten zijn aannames' -Action {
    $off = @('fDisableClip', 'fDisableCdm', 'fDisableCpm', 'fDisableCcm', 'fDisableLPT', 'fDisablePNPRedir', 'fDisableAudioCapture',
        'fDisableWebAuthn', 'fDisableCameraRedir', 'fDisableLocationRedir')
    foreach ($name in $off) { Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $tsKey $name)) "$name staat aan (omleiding uit)" }
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $tsKey 'fEnableSmartCard')) 'smartcard-omleiding uit'
    Assert-Equal '2' ([string] (Get-RegistryValue 'machine' $tsKey 'fEnableScreenCaptureProtect')) 'schermopname-beveiliging'
    Assert-True (-not (Test-RegistryValueExists 'machine' $tsKey 'fDisableCam')) 'fDisableCam is niet gezet: audio-afspelen blijft toegestaan'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $tsKey 'fResetBroken')) 'verbroken sessies worden gestopt'
    foreach ($name in @('MaxConnectionTime', 'MaxIdleTime', 'MaxDisconnectionTime')) {
        $setting = $script:Index[(Get-SettingId 'machine' $tsKey $name)]
        Assert-True ($setting.value -gt 0) "$name is een positief aantal milliseconden"
        Assert-True ($setting.note -match 'aanname') "de note van $name noemt dat de waarde een aanname is"
    }
    foreach ($name in @('fEnableWatermarking', 'WatermarkingQrScale', 'WatermarkingOpacity', 'WatermarkingWidthFactor', 'WatermarkingHeightFactor', 'WatermarkingContent')) {
        $setting = $script:Index[(Get-SettingId 'machine' $tsKey $name)]
        Assert-True ($setting.note -match 'ADMX|offici') "de note van $name vraagt om controle tegen het officiele beleidsbestand"
    }
}

Invoke-ImageTest -Name 'Defender: ASR in blokmodus, de drie cloudregels uit, VBS en HVCI expliciet' -Action {
    $cloud = @('01443614-cd74-433a-b99e-2ecdc07bfc25', '5beb7efe-fd9a-4556-801d-275e5ffc04cc', 'c1db55ab-c21a-4637-bb3f-a12568109d35')
    $rules = @($script:Machine | Where-Object { $_.key -ceq ($asrKey + '\Rules') })
    Assert-True ($rules.Count -ge 15) 'er zijn ASR-regels'
    foreach ($rule in $rules) {
        Assert-Equal 'String' $rule.type "ASR-waarde is een String ($($rule.name))"
        $expected = '1'
        if ($cloud -contains $rule.name) { $expected = '0' }
        Assert-Equal $expected ([string] $rule.value) "ASR-regel $($rule.name)"
    }
    foreach ($guid in $cloud) { Assert-True (Test-RegistryValueExists 'machine' ($asrKey + '\Rules') $guid) "cloudregel $guid staat er, expliciet uit" }
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($asrKey + '\Rules') 'c0033c00-d16d-4114-a5a0-dc9b3a7d2ceb')) 'misbruik van gekopieerde systeemprogramma''s staat aan'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $asrKey 'ExploitGuard_ASR_Rules')) 'hoofdschakelaar voor ASR'

    foreach ($setting in @($script:Machine | Where-Object { $_.name -ceq 'RequirePlatformSecurityFeatures' })) {
        Assert-Equal '1' ([string] $setting.value) "RequirePlatformSecurityFeatures is 1, nooit 3 ($($setting.key))"
    }
    $deviceGuard = 'SYSTEM\CurrentControlSet\Control\DeviceGuard'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $deviceGuard 'EnableVirtualizationBasedSecurity')) 'VBS aan'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($deviceGuard + '\Scenarios\HypervisorEnforcedCodeIntegrity') 'Enabled')) 'HVCI expliciet aan'
    Assert-Equal '2' ([string] (Get-RegistryValue 'machine' 'SYSTEM\CurrentControlSet\Control\Lsa' 'LsaCfgFlags')) 'Credential Guard expliciet aan'
    Assert-Equal '2' ([string] (Get-RegistryValue 'machine' 'SOFTWARE\Policies\Microsoft\Windows\DeviceGuard' 'HypervisorEnforcedCodeIntegrity')) 'HVCI via beleid'
}

Invoke-ImageTest -Name 'Windows: updates en AI uit, met de omgekeerde waarden van het register' -Action {
    $policies = 'SOFTWARE\Policies\Microsoft'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\WindowsUpdate\AU') 'NoAutoUpdate')) 'Windows Update uit'
    Assert-Equal '2' ([string] (Get-RegistryValue 'machine' ($policies + '\WindowsStore') 'AutoDownload')) 'Store-updates uit: in het register 2, niet 0 zoals bij het CSP'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\EdgeUpdate') 'UpdateDefault')) 'Edge Update uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\WindowsAI') 'AllowRecallEnablement')) 'Recall uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\OneDrive') 'DisableFileSyncNGSC')) 'OneDrive uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\System') 'AllowClipboardHistory')) 'klembordgeschiedenis uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\System') 'AllowCrossDeviceClipboard')) 'cloudklembord uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\Windows Search') 'ConnectedSearchUseWeb')) 'zoeken zonder web'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($policies + '\Windows\CloudContent') 'DisableWindowsConsumerFeatures')) 'consumentenfuncties uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' ($policies + '\Dsh') 'AllowNewsAndInterests')) 'widgets uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' 'SOFTWARE\Policies\WindowsNotepad' 'DisableAIFeatures')) 'Kladblok-AI uit'
    $appx = $policies + '\Windows\Appx\RemoveDefaultMicrosoftStorePackages'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $appx 'Enabled')) 'beleid tegen terugkeer van apps aan'
    foreach ($package in @('Microsoft.Copilot_8wekyb3d8bbwe', 'Microsoft.MicrosoftOfficeHub_8wekyb3d8bbwe', 'MSTeams_8wekyb3d8bbwe')) {
        Assert-Equal '1' ([string] (Get-RegistryValue 'machine' ($appx + '\' + $package) 'RemovePackage')) "app niet terug laten komen: $package"
    }
}

Invoke-ImageTest -Name 'Edge: de vaste beleidsregels staan op machineniveau; de lijsten komen uit de functie' -Action {
    $edge = @($script:Settings | Where-Object { $_.source -ceq 'edge.json' })
    Assert-True ($edge.Count -gt 50) 'er zijn Edge-instellingen'
    foreach ($setting in $edge) {
        Assert-Equal 'machine' $setting.scope "Edge staat op machineniveau ($($setting.name))"
        Assert-True ($setting.key -ceq $edgeKey -or $setting.key.StartsWith($edgeKey + '\')) "sleutel onder het Edge-beleid ($($setting.key))"
        Assert-True ($setting.key -cnotmatch 'URLBlocklist|URLAllowlist|RestoreOnStartupURLs') 'de dynamische lijsten staan niet in het bestand'
        Assert-True (@('HomepageLocation', 'NewTabPageLocation', 'RestoreOnStartup') -cnotcontains $setting.name) 'de startpagina staat niet in het bestand'
    }
    Assert-Equal '3' ([string] (Get-RegistryValue 'machine' $edgeKey 'DownloadRestrictions')) 'downloads geblokkeerd'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'AllowFileSelectionDialogs')) 'geen bestandsdialogen'
    Assert-Equal '2' ([string] (Get-RegistryValue 'machine' $edgeKey 'DeveloperToolsAvailability')) 'ontwikkelaarstools uit'
    Assert-Equal '*' ([string] (Get-RegistryValue 'machine' ($edgeKey + '\ExtensionInstallBlocklist') '1')) 'extensies geblokkeerd'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'BrowserSignin')) 'aanmelden uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $edgeKey 'SyncDisabled')) 'synchronisatie uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'PasswordManagerEnabled')) 'wachtwoordbeheer uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'PrintingEnabled')) 'afdrukken uit'
    Assert-Equal 'off' ([string] (Get-RegistryValue 'machine' $edgeKey 'DnsOverHttpsMode')) 'DNS-over-HTTPS uit'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'QuicAllowed')) 'QUIC uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $edgeKey 'InPrivateModeAvailability')) 'InPrivate uit'
    Assert-Equal '[]' ([string] (Get-RegistryValue 'machine' $edgeKey 'AutoLaunchProtocolsFromOrigins')) 'lege lijst met externe protocollen'
    Assert-Equal '0' ([string] (Get-RegistryValue 'machine' $edgeKey 'CopilotPageContext')) 'Copilot-paginacontext uit'
    Assert-Equal 'disable_non_proxied_udp' ([string] (Get-RegistryValue 'machine' $edgeKey 'WebRtcLocalhostIpHandling')) 'WebRTC: de registerwaarde, niet de naam van de keuze (DisableNonProxiedUdp)'
}

Invoke-ImageTest -Name 'Tekstwaarden: een keuzebeleid met tekst gebruikt de tekenreeks uit de ADMX en niet de naam van de keuze' -Action {
    # Bron: Learn, de pagina van het beleid, 'Policy options mapping'. De tekenreeks tussen haakjes is de registerwaarde;
    # de naam voor de keuze (bijvoorbeeld DisableNonProxiedUdp) is dat niet.
    $enumerations = @{
        'DnsOverHttpsMode' = @('off', 'automatic', 'secure')
        'WebRtcLocalhostIpHandling' = @('default', 'default_public_and_private_interfaces', 'default_public_interface_only', 'disable_non_proxied_udp')
    }
    $checked = 0
    foreach ($setting in @($script:Settings | Where-Object { @('String', 'ExpandString', 'MultiString') -ccontains $_.type })) {
        $where = $setting.source + ': ' + $setting.key + '\' + $setting.name
        $text = [string] $setting.value
        if ($enumerations.ContainsKey($setting.name)) {
            Assert-True ($enumerations[$setting.name] -ccontains $text) "$where heeft '$text', en dat is geen registerwaarde van dit beleid (toegestaan: $($enumerations[$setting.name] -join ', '))"
        }
        elseif ($setting.name -cmatch '^[1-9][0-9]*$') {
            Assert-True ($text.Length -gt 0) "${where}: een lijstwaarde is niet leeg"
        }
        elseif ($setting.key -cmatch '\\ASR\\Rules$') {
            Assert-True (@('0', '1', '2', '6') -ccontains $text) "${where}: een ASR-waarde is 0, 1, 2 of 6"
        }
        elseif ($setting.name -ceq 'AutoLaunchProtocolsFromOrigins') {
            Assert-True ($text -cmatch '^\[.*\]$') "${where}: een JSON-lijst"
        }
        elseif (@('InitialProgram', 'WorkDirectory') -ccontains $setting.name) {
            Assert-True ($text -cmatch '^[A-Za-z]:\\') "${where}: een volledig pad"
        }
        elseif ($setting.name -ceq 'blockedextensions') {
            Assert-True ($text -cmatch '^[a-z0-9]+(;[a-z0-9]+)*$') "${where}: extensies gescheiden door ;"
        }
        else {
            Assert-True $false "$where is een nieuwe tekstwaarde: zet de toegestane waarden uit de ADMX of van Learn, met de bron, in deze test"
        }
        $checked++
    }
    Assert-True ($checked -ge 25) 'er zijn tekstwaarden gecontroleerd'
}

Invoke-ImageTest -Name 'Office en shell: per gebruiker voor niet-beheerders; het startprogramma niet op machineniveau' -Action {
    $privacy = 'Software\Policies\Microsoft\Office\16.0\common\privacy'
    Assert-Equal '2' ([string] (Get-RegistryValue 'nonadmin' $privacy 'disconnectedstate')) 'verbonden ervaringen uit (omgekeerde waarde: 2 is uit)'
    $packager = $script:Settings | Where-Object { $_.name -ceq 'PackagerPrompt' }
    foreach ($setting in @($packager)) { Assert-True ($setting.note -match 'betwist|open|onzeker|discussie') "PackagerPrompt is als betwist gemarkeerd ($($setting.key))" }

    $shellKey = 'Software\Policies\Microsoft\Windows NT\Terminal Services'
    Assert-Equal 'C:\Program Files\RISE\Shell\RiseShell.exe' ([string] (Get-RegistryValue 'nonadmin' $shellKey 'InitialProgram')) 'startprogramma'
    Assert-Equal 'C:\Program Files\RISE\Shell' ([string] (Get-RegistryValue 'nonadmin' $shellKey 'WorkDirectory')) 'werkmap'
    Assert-Equal '1' ([string] (Get-RegistryValue 'nonadmin' $shellKey 'fInheritInitialProgram')) 'gebruikt het ingestelde programma'
    foreach ($setting in $script:Machine) {
        Assert-True (@('InitialProgram', 'WorkDirectory', 'fInheritInitialProgram') -cnotcontains $setting.name) "het startprogramma staat niet op machineniveau ($($setting.name))"
    }
    $explorer = 'Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'
    $system = 'Software\Microsoft\Windows\CurrentVersion\Policies\System'
    Assert-Equal '1' ([string] (Get-RegistryValue 'nonadmin' $system 'DisableTaskMgr')) 'Taakbeheer uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'nonadmin' $explorer 'NoRun')) 'Uitvoeren uit'
    Assert-Equal '2' ([string] (Get-RegistryValue 'nonadmin' $system 'DisableRegistryTools')) 'registertools uit'
    Assert-Equal '1' ([string] (Get-RegistryValue 'nonadmin' 'Software\Policies\Microsoft\Windows\System' 'DisableCMD')) 'opdrachtprompt uit'
}

Invoke-ImageTest -Name 'Registry.pol: de echte gegevens geven per scope een bestand dat terug leesbaar en reproduceerbaar is' -Action {
    foreach ($scope in @('machine', 'nonadmin')) {
        $expected = @($script:Settings | Where-Object { $_.scope -ceq $scope })
        $bytes = ConvertTo-RiseRegistryPolBytes -Settings $script:Settings -Scope $scope
        $again = ConvertTo-RiseRegistryPolBytes -Settings @($script:Settings | Sort-Object -Property name -Descending) -Scope $scope
        Assert-Equal ([System.BitConverter]::ToString($bytes)) ([System.BitConverter]::ToString($again)) "andere volgorde, dezelfde bytes ($scope)"
        $read = @(ConvertFrom-RiseRegistryPolBytes -Bytes $bytes -Scope $scope)
        Assert-Equal $expected.Count $read.Count "aantal instellingen na terug lezen ($scope)"
        $left = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($setting in $expected) { [void] $left.Add((Get-Canonical $setting)) }
        $right = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($setting in $read) { [void] $right.Add((Get-Canonical $setting)) }
        Assert-True $left.SetEquals($right) "dezelfde instellingen na terug lezen ($scope)"
    }

    $sites = @(Get-RiseEdgeRegistrySettings -Sites @('exam.example.nl') -StartPage 'https://exam.example.nl/start')
    $withEdge = ConvertTo-RiseRegistryPolBytes -Settings (@($script:Settings) + $sites) -Scope machine
    $readEdge = @(ConvertFrom-RiseRegistryPolBytes -Bytes $withEdge -Scope machine)
    Assert-Equal ($script:Machine.Count + $sites.Count) $readEdge.Count 'de dynamische Edge-regels botsen niet met de vaste'
}

Invoke-ImageTest -Name 'Firewallgegevens: geen blokregels, geen regels per gebruiker, elke toestemming is gebonden aan een service' -Action {
    $script:Rules = @(Get-RiseFirewallRules -Directory $firewallDirectory)
    Assert-True ($script:Rules.Count -ge 10) 'er zijn regels'
    $known = @('Dnscache', 'Dhcp', 'WindowsAzureGuestAgent', 'RdAgent', 'RDAgentBootLoader', 'TermService', 'sppsvc', 'CryptSvc')
    foreach ($rule in $script:Rules) {
        Assert-True ($rule.name.StartsWith('rise-')) "naam begint met rise-: $($rule.name)"
        Assert-Equal 'Allow' $rule.action "geen blokregel: $($rule.name)"
        Assert-Equal 'Outbound' $rule.direction "alleen uitgaand: $($rule.name)"
        Assert-True ($null -eq $rule.localUser) "geen regel per gebruiker: $($rule.name)"
        Assert-True ($null -ne $rule.service -and $null -eq $rule.program) "gebonden aan een service: $($rule.name)"
        Assert-True ($known -ccontains $rule.service) "bekende service: $($rule.service)"
        Assert-True (-not [string]::IsNullOrWhiteSpace($rule.description)) "uitleg bij $($rule.name)"
        Assert-True ($rule.hosts.Count -eq 0 -or $rule.remoteAddresses.Count -eq 0) "hosts of adressen, niet allebei: $($rule.name)"
    }
    foreach ($file in (Get-ChildItem -LiteralPath $firewallDirectory -Filter '*.json' -File)) {
        $raw = [System.IO.File]::ReadAllText($file.FullName)
        Assert-True ($raw -notmatch '"action"\s*:\s*"Block"') "$($file.Name) bevat geen blokregel"
        Assert-True ($raw -notmatch '"localUser"') "$($file.Name) bevat geen regel per gebruiker"
    }
}

Invoke-ImageTest -Name 'Firewallgegevens: de regels van de beslissing zijn aanwezig' -Action {
    $byName = @{}
    foreach ($rule in $script:Rules) { $byName[$rule.name] = $rule }
    $find = { param($Service, $Protocol, $Port, $Address) @($script:Rules | Where-Object {
                $_.service -ceq $Service -and $_.protocol -ceq $Protocol -and (@($_.remotePorts) -contains $Port) -and
                ([string]::IsNullOrEmpty($Address) -or (@($_.remoteAddresses) -contains $Address)) }).Count }
    Assert-True ((& $find 'Dnscache' 'UDP' 53 '') -ge 1) 'DNS over UDP voor de DNS Client'
    Assert-True ((& $find 'Dnscache' 'TCP' 53 '') -ge 1) 'DNS over TCP voor de DNS Client'
    Assert-True ((& $find 'Dhcp' 'UDP' 67 '') -ge 1) 'DHCP'
    foreach ($port in 80, 32526) { Assert-True ((& $find 'WindowsAzureGuestAgent' 'TCP' $port '168.63.129.16') -ge 1) "WireServer poort $port voor de gastagent" }
    Assert-True ((& $find 'WindowsAzureGuestAgent' 'TCP' 80 '169.254.169.254') -ge 1) 'metadata-service voor de gastagent'
    Assert-True ((& $find 'RDAgentBootLoader' 'TCP' 80 '169.254.169.254') -ge 1) 'metadata-service voor de AVD-agent'
    Assert-True ((& $find 'RDAgentBootLoader' 'TCP' 443 '') -ge 1) 'AVD-agent naar de AVD-hosts op 443'
    Assert-True ((& $find 'sppsvc' 'TCP' 1688 '') -ge 1) 'activering (KMS) op 1688'
    Assert-True ((& $find 'CryptSvc' 'TCP' 80 '') -ge 1) 'certificaathosts op 80'
    Assert-Equal 'azkms.core.windows.net' (@($script:Rules | Where-Object { $_.name -ceq 'rise-activation-kms' })[0].hosts -join ',') 'host van de activering'

    $turn = @($script:Rules | Where-Object { @($_.remoteAddresses) -contains '51.5.0.0/16' })
    Assert-Equal 1 $turn.Count 'een regel voor het TURN-bereik'
    Assert-Equal 'UDP' $turn[0].protocol 'TURN gebruikt UDP'
    Assert-Equal '3478' (@($turn[0].remotePorts) -join ',') 'TURN-poort'
    Assert-True ($turn[0].name -match 'optional' -and $turn[0].description -match 'OPTIONEEL') 'de TURN-regel is als optioneel gemarkeerd'
    Assert-True (@($script:Rules | Where-Object { $_.hosts.Count -gt 0 -and $_.hosts -match '[*]' }).Count -eq 0) 'geen jokertekens in hosts'
}

Invoke-ImageTest -Name 'Firewallplan van de echte regels: alles dicht, alleen de regels van RISE, hosts via de resolver' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $resolver = {
        param($HostName)
        $calls.Add($HostName)
        if ($HostName -ceq 'azkms.core.windows.net') { return @('192.0.2.50') }
        if ($HostName -ceq 'ctldl.windowsupdate.com') { return @('192.0.2.60', '192.0.2.61') }
        if ($HostName -ceq 'exam.example.nl') { return @('192.0.2.70') }
    }.GetNewClosure()
    $edge = @(Get-RiseEdgeFirewallRules -Sites @('exam.example.nl'))
    $plan = @(Get-RiseFirewallPlan -Rules (@($script:Rules) + $edge) -Resolver $resolver)
    Assert-Equal ($script:Rules.Count + 1 + 5) $plan.Count 'vijf vaste stappen en een stap per regel, ook de Edge-regel'
    Assert-Equal 'SetProfile,SetProfile,SetProfile,RemoveForeignRules,RemoveRiseRules' (($plan[0..4] | ForEach-Object { $_.Operation }) -join ',') 'eerst dicht, dan opruimen'
    foreach ($step in $plan[0..2]) { Assert-Equal 'Block,Block' ($step.DefaultInboundAction + ',' + $step.DefaultOutboundAction) "profiel $($step.Name) dicht" }
    $creates = @($plan | Where-Object { $_.Operation -ceq 'CreateRule' })
    foreach ($step in $creates) {
        Assert-Equal 'Allow,Outbound' ($step.Action + ',' + $step.Direction) "toestemming uitgaand: $($step.Name)"
        Assert-True ($step.Name.StartsWith('rise-')) "naam: $($step.Name)"
        Assert-True (($null -ne $step.Service) -xor ($null -ne $step.Program)) "gebonden: $($step.Name)"
    }
    $kms = $creates | Where-Object { $_.Name -ceq 'rise-activation-kms' }
    Assert-Equal '192.0.2.50' (@($kms.RemoteAddress) -join ',') 'de host van de activering is omgezet'
    $cert = $creates | Where-Object { $_.Name -ceq 'rise-cert-root-update' }
    Assert-Equal '192.0.2.60,192.0.2.61' (@($cert.RemoteAddress) -join ',') 'de certificaathost is omgezet'
    Assert-Equal 'azkms.core.windows.net,ctldl.windowsupdate.com,exam.example.nl' (($calls | Sort-Object) -join ',') 'de resolver kreeg alleen de hosts uit de gegevens en het profiel'
    $wire = $creates | Where-Object { $_.Name -ceq 'rise-wireserver-guest-agent' }
    Assert-Equal '168.63.129.16' (@($wire.RemoteAddress) -join ',') 'WireServer-adres'
    Assert-Equal 'WindowsAzureGuestAgent' $wire.Service 'WireServer voor de service van de gastagent'
    $text = @(Invoke-RiseFirewallPlan -Plan $plan)
    Assert-Equal $plan.Count $text.Count 'het plan is te tonen'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $script:Rules } -Pattern 'geen resolver' -Message 'hosts zonder resolver geven een fout'
}

Write-TestSummary
