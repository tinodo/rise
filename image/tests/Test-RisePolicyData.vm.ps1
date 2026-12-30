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
        'office.json' = 'nonadmin'; 'office-machine.json' = 'machine'; 'shell.json' = 'nonadmin'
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
        # Bron: in-box WindowsDefender.admx, beleid SignatureUpdateFallbackOrder: de bronnen (met | gescheiden). Alleen FileShares laat Defender geen echte bron.
        'FallbackOrder' = @('InternalDefinitionUpdateServer', 'MicrosoftUpdateServer', 'MMPC', 'FileShares')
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
        elseif (@('WUServer', 'WUStatusServer') -ccontains $setting.name) {
            # Bron: in-box WindowsUpdate.admx (CorpWuURL). Een .invalid-naam lost nooit op (RFC 6761): geen verkeer naar Microsoft Update.
            Assert-True ($text -cmatch '^https://[a-z0-9.-]+\.invalid$') "${where}: een dummy-adres op een .invalid-naam"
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
    foreach ($name in 'usercontentdisabled', 'downloadcontentdisabled', 'controllerconnectedservicesenabled') {
        $setting = $script:Index[(Get-SettingId 'nonadmin' $privacy $name)]
        Assert-Equal '2' ([string] $setting.value) "$name staat uit (2 = Disabled)"
        Assert-True ($setting.note -match '\[BRON\]') "$name heeft een Learn-bron ($name)"
    }
    Assert-Equal '3' ([string] (Get-RegistryValue 'nonadmin' 'Software\Policies\Microsoft\Office\common\clienttelemetry' 'sendtelemetry')) 'diagnosegegevens: Neither'
    $updateKey = 'SOFTWARE\Policies\Microsoft\Office\16.0\common\officeupdate'
    foreach ($name in 'hideupdatenotifications', 'hideenabledisableupdates') { Assert-Equal '1' ([string] (Get-RegistryValue 'machine' $updateKey $name)) "$name staat aan (machine)" }
    Assert-Equal '1' ([string] (Get-RegistryValue 'machine' 'SOFTWARE\Policies\Microsoft\Office\16.0\common' 'vbaoff')) 'VBA uit per computer'
    Assert-Equal '1' ([string] (Get-RegistryValue 'nonadmin' 'Software\Policies\Microsoft\Office\16.0\common' 'vbaoff')) 'VBA uit per gebruiker'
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

Invoke-ImageTest -Name 'Firewallgegevens: geen blokregels; elke toestemming is gebonden aan een service of, voor het platform, aan SYSTEM' -Action {
    $script:Rules = @(Get-RiseFirewallRules -Directory $firewallDirectory)
    Assert-True ($script:Rules.Count -ge 10) 'er zijn regels'
    # De services van de Azure-agent (WindowsAzureGuestAgent, RdAgent) hebben service-SID-type NONE (gemeten op de runner):
    # een regel per service past nooit op hun verkeer. Daarom staan ze hier niet, en is het platform aan SYSTEM gebonden.
    $known = @('Dnscache', 'Dhcp', 'RDAgentBootLoader', 'TermService', 'sppsvc', 'CryptSvc')
    $system = 'D:(A;;CC;;;S-1-5-18)'
    $systemRules = @('rise-wireserver-system', 'rise-imds-system', 'rise-azure-https-system', 'rise-avd-turn-optional')
    foreach ($rule in $script:Rules) {
        Assert-True ($rule.name.StartsWith('rise-')) "naam begint met rise-: $($rule.name)"
        Assert-Equal 'Allow' $rule.action "geen blokregel: $($rule.name)"
        $direction = 'Outbound'
        if ($rule.name -ceq 'rise-dhcp-client-reply') { $direction = 'Inbound' }
        Assert-Equal $direction $rule.direction "uitgaand, behalve het DHCP-antwoord: $($rule.name)"
        if ($systemRules -ccontains $rule.name) {
            Assert-Equal $system $rule.localUser "gebonden aan SYSTEM: $($rule.name)"
            Assert-True ($null -eq $rule.service -and $null -eq $rule.program) "SYSTEM en geen service of programma: $($rule.name)"
        }
        else {
            Assert-True ($null -eq $rule.localUser) "alleen de platformregels zijn aan een gebruiker gebonden: $($rule.name)"
            Assert-True ($null -ne $rule.service -and $null -eq $rule.program) "gebonden aan een service: $($rule.name)"
            Assert-True ($known -ccontains $rule.service) "bekende service: $($rule.service)"
        }
        Assert-True (-not [string]::IsNullOrWhiteSpace($rule.description)) "uitleg bij $($rule.name)"
        Assert-True ($rule.hosts.Count -eq 0 -or $rule.remoteAddresses.Count -eq 0) "hosts of adressen, niet allebei: $($rule.name)"
    }
    $withUser = @($script:Rules | Where-Object { $null -ne $_.localUser } | ForEach-Object { $_.name } | Sort-Object)
    Assert-Equal (@($systemRules | Sort-Object) -join ',') ($withUser -join ',') 'precies vier regels voor SYSTEM (drie van het platform en de optionele TURN-regel)'
    Assert-Equal 0 @($script:Rules | Where-Object { @('WindowsAzureGuestAgent', 'RdAgent') -ccontains $_.service }).Count 'geen regel is aan de services van de Azure-agent gebonden'
    foreach ($file in (Get-ChildItem -LiteralPath $firewallDirectory -Filter '*.json' -File)) {
        $raw = [System.IO.File]::ReadAllText($file.FullName)
        Assert-True ($raw -notmatch '"action"\s*:\s*"Block"') "$($file.Name) bevat geen blokregel"
        Assert-Equal 4 ([regex]::Matches($raw, '"localUser"')).Count "$($file.Name) heeft precies vier regels voor SYSTEM"
        Assert-True ($raw -notmatch '"service"\s*:\s*"(WindowsAzureGuestAgent|RdAgent)"') "$($file.Name) bindt niets aan de services van de Azure-agent"
    }
}

Invoke-ImageTest -Name 'Firewallgegevens: de regels van de beslissing zijn aanwezig' -Action {
    $byName = @{}
    foreach ($rule in $script:Rules) { $byName[$rule.name] = $rule }
    $system = 'D:(A;;CC;;;S-1-5-18)'
    $find = { param($Service, $Protocol, $Port, $Address) @($script:Rules | Where-Object {
                $_.service -ceq $Service -and $_.protocol -ceq $Protocol -and (@($_.remotePorts) -contains $Port) -and
                ([string]::IsNullOrEmpty($Address) -or (@($_.remoteAddresses) -contains $Address)) }).Count }
    $findSystem = { param($Protocol, $Port, $Address) @($script:Rules | Where-Object {
                $_.localUser -ceq $system -and $_.direction -ceq 'Outbound' -and $_.protocol -ceq $Protocol -and (@($_.remotePorts) -contains $Port) -and
                ([string]::IsNullOrEmpty($Address) -or (@($_.remoteAddresses) -contains $Address)) }).Count }
    Assert-True ((& $find 'Dnscache' 'UDP' 53 '') -ge 1) 'DNS over UDP voor de DNS Client'
    Assert-True ((& $find 'Dnscache' 'TCP' 53 '') -ge 1) 'DNS over TCP voor de DNS Client'
    Assert-True ((& $find 'Dhcp' 'UDP' 67 '') -ge 2) 'DHCP: de aanvraag (uitgaand) en het antwoord (inkomend)'
    $reply = @($script:Rules | Where-Object { $_.service -ceq 'Dhcp' -and $_.direction -ceq 'Inbound' })
    Assert-Equal 1 $reply.Count 'een inkomende regel voor de DHCP Client'
    Assert-Equal 'UDP,67' ($reply[0].protocol + ',' + (@($reply[0].remotePorts) -join ',')) 'het antwoord komt van bronpoort 67 (UDP)'
    foreach ($port in 80, 32526) { Assert-True ((& $findSystem 'TCP' $port '168.63.129.16') -ge 1) "WireServer poort $port voor SYSTEM (de agent)" }
    Assert-True ((& $findSystem 'TCP' 80 '169.254.169.254') -ge 1) 'metadata-service voor SYSTEM'
    Assert-True ((& $findSystem 'TCP' 443 '') -ge 1) 'TCP 443 voor SYSTEM: de gastagent en RdAgent (voor updates)'
    Assert-True ((& $find 'RDAgentBootLoader' 'TCP' 80 '169.254.169.254') -ge 1) 'metadata-service voor de AVD-agent'
    Assert-True ((& $find 'RDAgentBootLoader' 'TCP' 443 '') -ge 1) 'AVD-agent naar de AVD-hosts op 443'
    foreach ($name in 'rise-imds-avd-agent', 'rise-avd-agent-https', 'rise-avd-session-https', 'rise-avd-turn-optional') {
        Assert-True ($byName[$name].description -cmatch 'NIET GEMETEN en NIET bewezen') "de AVD-regel $name is als niet gemeten en niet bewezen gemarkeerd"
    }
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

Invoke-ImageTest -Name 'Firewallplan van de echte regels: eerst de regels, standaard dicht als laatste, alleen de regels van RISE, hosts via de resolver' -Action {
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
    Assert-Equal ($script:Rules.Count + 1 + 5 + 3) $plan.Count 'vijf vaste stappen, een stap per regel (ook de Edge-regel) en een trefwoord per host (drie)'
    Assert-Equal 'RemoveRiseRules' $plan[0].Operation 'de eigen regels gaan eerst weg en worden opnieuw gemaakt'
    Assert-Equal 'azkms.core.windows.net,ctldl.windowsupdate.com,exam.example.nl' ((@($plan | Where-Object { $_.Operation -ceq 'CreateKeyword' } | ForEach-Object { $_.Keyword }) | Sort-Object) -join ',') 'elke host wordt een trefwoord, voor de regels'
    $firstRule = [array]::FindIndex($plan, [Predicate[object]] { param($s) $s.Operation -ceq 'CreateRule' })
    $lastKeyword = [array]::FindLastIndex($plan, [Predicate[object]] { param($s) $s.Operation -ceq 'CreateKeyword' })
    Assert-True ($lastKeyword -lt $firstRule) 'de trefwoorden bestaan voordat een regel ernaar verwijst'
    Assert-Equal 'RemoveForeignRules,SetProfile,SetProfile,SetProfile' (($plan[($plan.Count - 4)..($plan.Count - 1)] | ForEach-Object { $_.Operation }) -join ',') 'eerst de vreemde regels weg, en dicht als laatste'
    Assert-Equal ($script:Rules.Count + 1) @($plan | Where-Object { $_.Operation -ceq 'CreateRule' }).Count 'alle regels staan voor de vreemde regels'
    $lastCreate = [array]::FindLastIndex($plan, [Predicate[object]] { param($s) $s.Operation -ceq 'CreateRule' })
    Assert-True ($lastCreate -lt ($plan.Count - 4)) 'elke regel wordt gemaakt voordat de vreemde regels weggaan en voordat het dicht gaat'
    foreach ($step in $plan[($plan.Count - 3)..($plan.Count - 1)]) { Assert-Equal 'Block,Block' ($step.DefaultInboundAction + ',' + $step.DefaultOutboundAction) "profiel $($step.Name) dicht" }
    $creates = @($plan | Where-Object { $_.Operation -ceq 'CreateRule' })
    foreach ($step in $creates) {
        $direction = 'Outbound'
        if ($step.Name -ceq 'rise-dhcp-client-reply') { $direction = 'Inbound' }
        Assert-Equal "Allow,$direction" ($step.Action + ',' + $step.Direction) "toestemming: $($step.Name)"
        Assert-True ($step.Name.StartsWith('rise-')) "naam: $($step.Name)"
        $bound = @($step.Service, $step.Program, $step.LocalUser | Where-Object { -not [string]::IsNullOrEmpty([string] $_) }).Count
        Assert-Equal 1 $bound "gebonden aan precies een service, programma of SYSTEM: $($step.Name)"
    }
    $kms = $creates | Where-Object { $_.Name -ceq 'rise-activation-kms' }
    Assert-Equal '' (@($kms.RemoteAddress) -join ',') 'de activering heeft geen vast adres: Windows vult het trefwoord'
    Assert-Equal (Get-RiseKeywordId -HostName 'azkms.core.windows.net') (@($kms.RemoteKeywordId) -join ',') 'de host van de activering is een trefwoord'
    $cert = $creates | Where-Object { $_.Name -ceq 'rise-cert-root-update' }
    Assert-Equal (Get-RiseKeywordId -HostName 'ctldl.windowsupdate.com') (@($cert.RemoteKeywordId) -join ',') 'de certificaathost is een trefwoord'
    Assert-Equal 'azkms.core.windows.net,ctldl.windowsupdate.com,exam.example.nl' (($calls | Sort-Object) -join ',') 'de resolver kreeg alleen de hosts uit de gegevens en het profiel'
    $wire = $creates | Where-Object { $_.Name -ceq 'rise-wireserver-system' }
    Assert-Equal '168.63.129.16' (@($wire.RemoteAddress) -join ',') 'WireServer-adres'
    Assert-Equal '80,32526' (@($wire.RemotePort) -join ',') 'WireServer-poorten'
    Assert-Equal 'D:(A;;CC;;;S-1-5-18)' $wire.LocalUser 'WireServer voor SYSTEM'
    Assert-True ($null -eq $wire.Service -and $null -eq $wire.Program) 'de WireServer-regel noemt geen service en geen programma'
    $text = @(Invoke-RiseFirewallPlan -Plan $plan)
    Assert-Equal $plan.Count $text.Count 'het plan is te tonen'
    Assert-True (@($text | Where-Object { $_ -like '*rise-wireserver-system*voor SYSTEM' }).Count -eq 1) 'de tekst van het plan noemt SYSTEM'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $script:Rules } -Pattern 'geen resolver' -Message 'hosts zonder resolver geven een fout'
}

Write-TestSummary
