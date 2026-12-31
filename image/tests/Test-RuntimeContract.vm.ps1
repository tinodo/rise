Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Hulp voor de tests van de VM-runtime, en de test van het contract met de twee modules die iemand anders
# schrijft (RisePolicy.psm1 en RiseAppControl.psm1). Andere testbestanden laden dit bestand met een punt
# ervoor: dan worden alleen de functies hieronder gedefinieerd. Gewoon uitgevoerd draait het de eigen tests.
$script:RuntimeTestsRoot = $PSScriptRoot
$script:RuntimeRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:RuntimePayload = Join-Path $script:RuntimeRepositoryRoot 'image\payload'
$script:RuntimeLib = Join-Path $script:RuntimePayload 'scripts\lib'
$script:RuntimeSchemas = Join-Path $script:RuntimeRepositoryRoot 'image\schemas'
$script:RuntimeExamples = Join-Path $script:RuntimeRepositoryRoot 'image\examples'

$script:RuntimeGuards = @{
    RisePolicy     = @'

# Testbewaking: de testlib raakt de firewall van de machine nooit aan.
function New-RiseFirewallBackend { throw 'test-guard: New-RiseFirewallBackend' }
function Invoke-RiseNetsh { param([string[]] $Arguments) throw 'test-guard: Invoke-RiseNetsh' }
'@
    RiseAppControl = @'

# Testbewaking: de testlib raakt AppLocker, CiTool en de map CiPolicies van de machine nooit aan.
function Invoke-RiseAppLocker { param([string] $Action, [hashtable] $Arguments = @{}) throw 'test-guard: Invoke-RiseAppLocker' }
function Invoke-RiseCiTool { param([string[]] $Arguments) throw 'test-guard: Invoke-RiseCiTool' }
function Get-RiseActivePolicyDirectory {
    param([string] $ActivePolicyDirectory)
    if (-not [string]::IsNullOrEmpty($ActivePolicyDirectory)) { return $ActivePolicyDirectory }
    throw 'test-guard: Get-RiseActivePolicyDirectory'
}
'@
}

# De namen van de interne functies die de testbewaking vervangt. Bestaat er een niet meer in de echte module,
# dan bewaakt de testlib niet meer wat hij bewaken moet; de contracttest meldt dat.
$script:RuntimeGuardedFunctions = [ordered]@{
    RisePolicy     = @('New-RiseFirewallBackend', 'Invoke-RiseNetsh')
    RiseAppControl = @('Invoke-RiseAppLocker', 'Invoke-RiseCiTool', 'Get-RiseActivePolicyDirectory')
}

# De namen en parameters die de twee modules van de VM-runtime nodig heeft (de modules zijn van andere schrijvers).
$script:ModuleContract = [ordered]@{
    RisePolicy     = [ordered]@{
        'ConvertTo-RiseRegistryPol'    = @('Settings', 'Scope', 'Path')
        'Read-RiseRegistryPol'         = @('Path', 'Scope')
        'Update-RiseGptIni'            = @('Path', 'Scope')
        'Get-RiseRegistrySettings'     = @('Directory')
        'Get-RiseEdgeRegistrySettings' = @('Sites', 'StartPage')
        'Get-RiseFirewallRules'        = @('Directory', 'Name')
        'Get-RiseEdgeFirewallRules'    = @('Sites')
        'Get-RiseFirewallPlan'         = @('Rules', 'Resolver', 'SkipUnresolved')
        'Invoke-RiseFirewallPlan'      = @('Plan', 'Apply', 'Verify', 'SnapshotPath')
        'Resolve-RiseHostAddress'      = @('HostName')
        'Get-RiseKeywordId'            = @('HostName')
        'Get-RiseAddressConflict'      = @('Address', 'Strict')
    }
    RiseAppControl = [ordered]@{
        'Get-RiseAppLockerXml'         = @('PolicyRoot', 'Apps', 'ShellPath', 'ShellHash')
        'Set-RiseAppLockerPolicy'      = @('Xml', 'Apply', 'Runner')
        'Get-RiseAppLockerState'       = @('Runner')
        'Enable-RiseAppControlBase'    = @('PolicyRoot', 'Apply', 'ActivePolicyDirectory')
        'Enable-RiseAppControlPack'    = @('Name', 'PolicyRoot', 'Apply', 'ActivePolicyDirectory')
        'Get-RiseAppControlState'      = @('Runner', 'PackNames')
        'Get-RiseAppControlPolicyId'   = @('Role', 'Name')
    }
}

function New-RuntimeWorkspace {
    $path = Join-Path ([IO.Path]::GetTempPath()) ('rise-image-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $path | Out-Null
    return $path
}

function Remove-RuntimeWorkspace {
    param([Parameter(Mandatory)][string] $Path)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $full = [IO.Path]::GetFullPath($Path)
    if (-not $full.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or
        -not ([IO.Path]::GetFileName($full)).StartsWith('rise-image-test-')) {
        throw "Weigert een map te verwijderen die geen testmap is: $Path"
    }
    if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force }
}

# Zet een lib-map klaar: de echte modules van de repository, elk met een testbewaking achteraan. De bewaking
# vervangt de functies die de machine aanraken (firewall, AppLocker, CiTool, CiPolicies) door een fout, zodat een test
# nooit per ongeluk iets op de machine verandert. De echte code rondom die functies draait wel.
function New-RuntimeLib {
    param([Parameter(Mandatory)][string] $Path)
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    foreach ($moduleName in 'RiseVm', 'RisePolicy', 'RiseAppControl') {
        $text = [IO.File]::ReadAllText((Join-Path $script:RuntimeLib ($moduleName + '.psm1')))
        if ($script:RuntimeGuards.ContainsKey($moduleName)) { $text += $script:RuntimeGuards[$moduleName] }
        [IO.File]::WriteAllText((Join-Path $Path ($moduleName + '.psm1')), $text, [Text.Encoding]::ASCII)
    }
}

# Een voorbeeldmap zoals C:\RISE na de build, met een profiel naar keuze in state\.
function New-RuntimeRoot {
    param([Parameter(Mandatory)][string] $Path, [switch] $WithProfile)
    foreach ($directory in 'state', 'policy\firewall\packs', 'policy\appcontrol\packs', 'policy\applocker', 'policy\gpo\machine', 'policy\gpo\nonadmin', 'packs\rise-testapp', 'shell', 'vendor', 'bin') {
        New-Item -ItemType Directory -Path (Join-Path $Path $directory) -Force | Out-Null
    }
    [IO.File]::WriteAllText((Join-Path $Path 'shell\RiseShell.exe'), 'nep-shell', [Text.Encoding]::ASCII)
    $shellHash = (Get-FileHash -LiteralPath (Join-Path $Path 'shell\RiseShell.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    $files = @{
        'build-info.json'                               = ('{"schemaVersion":1,"imageVersion":"2026.12.1","windowsBuild":"26200.1000","commit":"' + ('0' * 40) + '","builtUtc":"2026-12-21T12:00:00Z"}')
        'policy\ceiling.json'                           = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl","docs.example.nl"]}'
        'policy\manifest.json'                          = ('{"schemaVersion":1,"files":[{"path":"shell\\RiseShell.exe","sha256":"' + $shellHash + '"}]}')
        'policy\firewall\base.json'                     = '{"schemaVersion":1,"rules":[{"name":"rise-azure-wireserver","action":"Allow","direction":"Outbound","protocol":"TCP","remoteAddresses":["168.63.129.16"],"remotePorts":[80,32526],"service":"WindowsAzureGuestAgent"}]}'
        'policy\firewall\packs\rise-testapp.json'       = '{"schemaVersion":1,"rules":[{"name":"rise-testapp-license","action":"Allow","direction":"Outbound","protocol":"TCP","hosts":["license.example.nl"],"remotePorts":[27000],"program":"C:\\Program Files\\RISE Testapp\\testapp.exe"}]}'
        'policy\appcontrol\base-allow.cip'              = 'nep-cip-allow'
        'policy\appcontrol\base-deny.cip'               = 'nep-cip-deny'
        'policy\appcontrol\packs\rise-testapp.cip'      = 'nep-cip'
        'packs\rise-testapp\pack.json'                  = '{"schemaVersion":1,"name":"rise-testapp","displayName":"RISE testapplicatie","publisher":"RISE","version":"1.0.0","installDir":"C:\\Program Files\\RISE Testapp","startFiles":[{"id":"rise-testapp","path":"testapp.exe","displayName":"Testapplicatie","arguments":[]}],"children":[{"path":"helper\\testhelper.exe","reason":"De testapplicatie start dit hulpprogramma zelf."}],"endpoints":[{"host":"license.example.nl","ports":[27000],"protocol":"tcp","purpose":"Licentieserver van de test"}],"canExecuteCode":false,"updatesDisabled":true}'
    }
    foreach ($name in $files.Keys) {
        [IO.File]::WriteAllText((Join-Path $Path $name), $files[$name], [Text.Encoding]::ASCII)
    }
    Copy-Item -LiteralPath (Join-Path $script:RuntimeRepositoryRoot 'image\policy\applocker\applocker.json') -Destination (Join-Path $Path 'policy\applocker\applocker.json')
    New-RuntimeGpoFiles -Path (Join-Path $Path 'policy\gpo')
    if ($WithProfile) {
        Copy-Item -LiteralPath (Join-Path $script:RuntimeExamples 'profile.sample.json') -Destination (Join-Path $Path 'state\profile.json')
    }
    return $shellHash
}

# De vaste instellingen van de build voor beide lagen van het lokale beleid, als Registry.pol (met de echte module).
function New-RuntimeGpoFiles {
    param([Parameter(Mandatory)][string] $Path)
    Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')
    $settings = @(
        [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot'; name = 'TurnOffWindowsCopilot'; type = 'DWord'; value = 1 },
        [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge'; name = 'DownloadRestrictions'; type = 'DWord'; value = 3 },
        [pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Microsoft\Windows NT\Terminal Services'; name = 'fInheritInitialProgram'; type = 'DWord'; value = 0 },
        [pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Microsoft\Windows NT\Terminal Services'; name = 'WorkDirectory'; type = 'String'; value = 'C:\RISE' }
    )
    $null = ConvertTo-RiseRegistryPol -Settings $settings -Scope machine -Path (Join-Path $Path 'machine\Registry.pol')
    $null = ConvertTo-RiseRegistryPol -Settings $settings -Scope nonadmin -Path (Join-Path $Path 'nonadmin\Registry.pol')
}

# Een regel van een Registry.pol op byteniveau, ook voor typen die RisePolicy niet schrijft (REG_NONE, Binary).
function New-PolEntryBytes {
    param([Parameter(Mandatory)][string] $Key, [Parameter(Mandatory)][AllowEmptyString()][string] $Name, [Parameter(Mandatory)][uint32] $Type, [byte[]] $Data = @())
    $unicode = [Text.Encoding]::Unicode
    $bytes = New-Object System.Collections.Generic.List[byte]
    $bytes.AddRange($unicode.GetBytes('['))
    $bytes.AddRange($unicode.GetBytes($Key)); $bytes.AddRange([byte[]] @(0, 0))
    $bytes.AddRange($unicode.GetBytes(';'))
    $bytes.AddRange($unicode.GetBytes($Name)); $bytes.AddRange([byte[]] @(0, 0))
    $bytes.AddRange($unicode.GetBytes(';'))
    $bytes.AddRange([BitConverter]::GetBytes($Type))
    $bytes.AddRange($unicode.GetBytes(';'))
    $bytes.AddRange([BitConverter]::GetBytes([uint32] $Data.Length))
    $bytes.AddRange($unicode.GetBytes(';'))
    $bytes.AddRange($Data)
    $bytes.AddRange($unicode.GetBytes(']'))
    return , $bytes.ToArray()
}

# Een Registry.pol uit losse regels (elke regel is de uitvoer van New-PolEntryBytes).
function New-PolBytes {
    param([object[]] $Entries = @())
    $bytes = New-Object System.Collections.Generic.List[byte]
    $bytes.AddRange([byte[]] @(0x50, 0x52, 0x65, 0x67, 1, 0, 0, 0))
    foreach ($entry in $Entries) { $bytes.AddRange([byte[]] $entry) }
    return , $bytes.ToArray()
}

function New-PolText {
    param([string] $Text)
    return , [Text.Encoding]::Unicode.GetBytes($Text + [char] 0)
}

function New-PolDword {
    param([uint32] $Value)
    return , [BitConverter]::GetBytes($Value)
}

# Een kleine controle van JSON tegen een schema van de repository: type, enum, pattern, lengtes, aantallen,
# required, properties en additionalProperties. Genoeg voor de schema's van image/schemas.
function Test-JsonType {
    param($Value, [string] $Type)
    switch ($Type) {
        'string' { return ($Value -is [string]) }
        'boolean' { return ($Value -is [bool]) }
        'null' { return ($null -eq $Value) }
        'integer' { return (($Value -is [int]) -or ($Value -is [long])) }
        'number' { return (($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or ($Value -is [decimal])) }
        'array' { return ($Value -is [System.Array]) }
        'object' { return ($Value -is [System.Management.Automation.PSCustomObject]) }
    }
    return $false
}

function Get-SchemaViolations {
    param($Value, $Schema, [string] $Path = '$')
    $violations = New-Object System.Collections.Generic.List[string]
    $has = { param($Name) $null -ne $Schema.PSObject.Properties[$Name] }
    if (& $has 'type') {
        $ok = $false
        foreach ($type in @($Schema.type)) { if (Test-JsonType $Value $type) { $ok = $true } }
        if (-not $ok) { [void] $violations.Add($Path + ': type'); return $violations.ToArray() }
    }
    if (& $has 'enum') {
        $match = $false
        foreach ($candidate in @($Schema.enum)) { if ($Value -ceq $candidate -or ($Value -is [ValueType] -and $Value -eq $candidate)) { $match = $true } }
        if (-not $match) { [void] $violations.Add($Path + ': enum') }
    }
    if ($Value -is [string]) {
        if ((& $has 'pattern') -and -not [regex]::IsMatch($Value, $Schema.pattern)) { [void] $violations.Add($Path + ': pattern') }
        if ((& $has 'maxLength') -and $Value.Length -gt $Schema.maxLength) { [void] $violations.Add($Path + ': maxLength') }
        if ((& $has 'minLength') -and $Value.Length -lt $Schema.minLength) { [void] $violations.Add($Path + ': minLength') }
    }
    if (($Value -is [int]) -or ($Value -is [long])) {
        if ((& $has 'minimum') -and $Value -lt $Schema.minimum) { [void] $violations.Add($Path + ': minimum') }
        if ((& $has 'maximum') -and $Value -gt $Schema.maximum) { [void] $violations.Add($Path + ': maximum') }
    }
    if ($Value -is [System.Array]) {
        if ((& $has 'maxItems') -and $Value.Count -gt $Schema.maxItems) { [void] $violations.Add($Path + ': maxItems') }
        if ((& $has 'minItems') -and $Value.Count -lt $Schema.minItems) { [void] $violations.Add($Path + ': minItems') }
        if ((& $has 'uniqueItems') -and $Schema.uniqueItems) {
            $texts = @($Value | ForEach-Object { [string] $_ })
            if (@($texts | Select-Object -Unique).Count -ne $texts.Count) { [void] $violations.Add($Path + ': uniqueItems') }
        }
        if (& $has 'items') {
            $index = 0
            foreach ($item in $Value) {
                foreach ($violation in (Get-SchemaViolations -Value $item -Schema $Schema.items -Path ($Path + '[' + $index + ']'))) { [void] $violations.Add($violation) }
                $index++
            }
        }
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $names = @($Value.PSObject.Properties | ForEach-Object { $_.Name })
        if (& $has 'required') {
            foreach ($required in @($Schema.required)) { if ($names -cnotcontains $required) { [void] $violations.Add($Path + ': required ' + $required) } }
        }
        if ((& $has 'maxProperties') -and $names.Count -gt $Schema.maxProperties) { [void] $violations.Add($Path + ': maxProperties') }
        $known = @()
        if (& $has 'properties') { $known = @($Schema.properties.PSObject.Properties | ForEach-Object { $_.Name }) }
        foreach ($name in $names) {
            $child = $Value.PSObject.Properties[$name].Value
            if ($known -ccontains $name) {
                foreach ($violation in (Get-SchemaViolations -Value $child -Schema $Schema.properties.PSObject.Properties[$name].Value -Path ($Path + '.' + $name))) { [void] $violations.Add($violation) }
            }
            elseif (& $has 'additionalProperties') {
                if ($Schema.additionalProperties -is [bool]) {
                    if (-not $Schema.additionalProperties) { [void] $violations.Add($Path + ': onbekende eigenschap ' + $name) }
                }
                else {
                    foreach ($violation in (Get-SchemaViolations -Value $child -Schema $Schema.additionalProperties -Path ($Path + '.' + $name))) { [void] $violations.Add($violation) }
                }
            }
        }
    }
    return $violations.ToArray()
}

function Test-JsonAgainstSchema {
    param([Parameter(Mandatory)][string] $Json, [Parameter(Mandatory)][string] $SchemaFile)
    $schema = [IO.File]::ReadAllText((Join-Path $script:RuntimeSchemas $SchemaFile)) | ConvertFrom-Json
    $value = $Json | ConvertFrom-Json
    $violations = Get-SchemaViolations -Value $value -Schema $schema
    return @($violations)
}

function Import-RuntimeModule {
    param([Parameter(Mandatory)][string] $Path)
    $name = [IO.Path]::GetFileNameWithoutExtension($Path)
    if (Get-Module -Name $name) { Remove-Module -Name $name -Force }
    Import-Module -Name $Path -Force -DisableNameChecking
}

# Een lijst met beleidsregels zoals Get-RiseAppControlState ze geeft (de echte vorm, zie RiseAppControl.psm1).
function New-RuntimeAppControlState {
    param(
        [string[]] $Packs = @('rise-testapp'),
        [bool] $AllowActive = $true,
        [bool] $DenyActive = $true,
        [string] $AllowMode = 'enforced',
        [string] $DenyMode = 'enforced',
        [bool] $PacksActive = $true,
        [bool] $WithAllow = $true,
        [bool] $WithDeny = $true
    )
    $records = New-Object System.Collections.Generic.List[object]
    $records.Add([pscustomobject]@{ PolicyId = '00000000-0000-0000-0000-000000000009'; BasePolicyId = '00000000-0000-0000-0000-000000000009'; Type = 'Base'; Role = 'System'; PackName = $null; FriendlyName = 'Windows'; IsSystemPolicy = $true; IsOnDisk = $false; IsActive = $true; IsAuthorized = $true; Options = $null; Mode = 'unknown'; ModeSource = 'none' })
    if ($WithAllow) {
        $records.Add([pscustomobject]@{ PolicyId = '00000000-0000-0000-0000-000000000001'; BasePolicyId = '00000000-0000-0000-0000-000000000001'; Type = 'Base'; Role = 'AllowBase'; PackName = $null; FriendlyName = 'RISE-AppControl-Allow'; IsSystemPolicy = $false; IsOnDisk = $true; IsActive = $AllowActive; IsAuthorized = $AllowActive; Options = @('Enabled:UMCI'); Mode = $AllowMode; ModeSource = 'citool-options' })
    }
    if ($WithDeny) {
        $records.Add([pscustomobject]@{ PolicyId = '00000000-0000-0000-0000-000000000002'; BasePolicyId = '00000000-0000-0000-0000-000000000002'; Type = 'Base'; Role = 'DenyBase'; PackName = $null; FriendlyName = 'RISE-AppControl-Deny'; IsSystemPolicy = $false; IsOnDisk = $true; IsActive = $DenyActive; IsAuthorized = $DenyActive; Options = @('Enabled:UMCI'); Mode = $DenyMode; ModeSource = 'citool-options' })
    }
    $index = 10
    foreach ($pack in $Packs) {
        $index++
        $records.Add([pscustomobject]@{ PolicyId = ('00000000-0000-0000-0000-0000000000' + $index); BasePolicyId = '00000000-0000-0000-0000-000000000001'; Type = 'Supplemental'; Role = 'PackSupplemental'; PackName = $pack; FriendlyName = ('RISE-AppControl-Pack-' + $pack); IsSystemPolicy = $false; IsOnDisk = $true; IsActive = $PacksActive; IsAuthorized = $PacksActive; Options = $null; Mode = 'inherited'; ModeSource = 'none' })
    }
    return , @($records.ToArray())
}

# De verwachte firewallregels zoals apply-profile ze vastlegt (state\firewall-expected.json, details) en de actieve regels
# zoals de ActiveStore ze geeft. Windows schrijft een blok als 168.0.0.0/255.255.0.0 en een lijst poorten als tekst.
# rise-edge-sites-1 verwijst naar een trefwoord (de host exam.example.nl): zijn adressen vult Windows zelf in, dus het plan legt er geen vast. De
# andere regels hebben vaste adressen.
$script:RuntimeKeywordIds = @{
    'exam.example.nl' = '{00000000-0000-0000-0000-000000000011}'
}

function New-RuntimeFirewallExpectedDetails {
    return , @(
        [pscustomobject]@{ name = 'rise-azure-wireserver'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = @('168.63.129.16'); remoteKeyword = @(); remotePort = @('80', '32526'); program = $null; service = 'WindowsAzureGuestAgent' },
        [pscustomobject]@{ name = 'rise-edge-sites-1'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = @(); remoteKeyword = @('exam.example.nl'); remotePort = @('443'); program = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; service = $null },
        [pscustomobject]@{ name = 'rise-testapp-license'; direction = 'Outbound'; action = 'Allow'; protocol = 'TCP'; remoteAddress = @('192.0.2.10'); remoteKeyword = @(); remotePort = @('27000'); program = 'C:\Program Files\RISE Testapp\testapp.exe'; service = $null }
    )
}

# De trefwoorden die het plan maakt (state\firewall-expected.json, keywords) en de tabel van Windows (Get-RiseKeywordTable) met hun adressen.
function New-RuntimeExpectedKeywords {
    return , @([pscustomobject]@{ host = 'exam.example.nl'; id = $script:RuntimeKeywordIds['exam.example.nl']; strict = $false })
}

function New-RuntimeKeywordRows {
    return , @([pscustomobject]@{ Id = $script:RuntimeKeywordIds['exam.example.nl']; Keyword = 'exam.example.nl'; AutoResolve = $true; Addresses = [string[]] @('192.0.2.10'); PlatformConflict = $null; StrictConflict = $null })
}

# Wat Windows na het toepassen van een plan laat zien: de regels die het plan maakt, in de vorm van de ActiveStore. Een regel met trefwoorden
# krijgt de hosts erbij en de adressen die Windows zelf zou invullen (hier 192.0.2.10).
function ConvertTo-RuntimeActualFirewallDetails {
    param([Parameter(Mandatory)][object[]] $Plan)
    $hostById = @{}
    foreach ($step in $Plan) {
        if ($step.Operation -ceq 'CreateKeyword') { $hostById[[string] $step.Id] = [string] $step.Keyword }
    }
    $details = New-Object System.Collections.Generic.List[object]
    foreach ($step in $Plan) {
        if ($step.Operation -cne 'CreateRule') { continue }
        $program = 'Any'
        if ($step.Program) { $program = [string] $step.Program }
        $service = 'Any'
        if ($step.Service) { $service = [string] $step.Service }
        $localUser = 'Any'
        if ($step.LocalUser) { $localUser = [string] $step.LocalUser }
        $keywordHosts = New-Object System.Collections.Generic.List[string]
        $addresses = New-Object System.Collections.Generic.List[string]
        foreach ($address in @($step.RemoteAddress)) { [void] $addresses.Add([string] $address) }
        if ($null -ne $step.PSObject.Properties['RemoteKeywordId']) {
            foreach ($keywordId in @($step.RemoteKeywordId)) { [void] $keywordHosts.Add($hostById[[string] $keywordId]) }
            if ($keywordHosts.Count -gt 0) { [void] $addresses.Add('192.0.2.10') }
        }
        [void] $details.Add([pscustomobject]@{ Name = $step.Name; Direction = $step.Direction; Action = $step.Action; Enabled = 'True'; Protocol = $step.Protocol; RemotePort = [string[]] @($step.RemotePort); RemoteAddress = [string[]] $addresses.ToArray(); RemoteKeyword = [string[]] $keywordHosts.ToArray(); Program = $program; Service = $service; LocalUser = $localUser })
    }
    return $details.ToArray()
}

function New-RuntimeFirewallActualDetails {
    return , @(
        [pscustomobject]@{ Name = 'rise-testapp-license'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('27000'); RemoteAddress = @('192.0.2.10'); RemoteKeyword = @(); Program = 'C:\Program Files\RISE Testapp\testapp.exe'; Service = 'Any' },
        [pscustomobject]@{ Name = 'rise-azure-wireserver'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('32526', '80'); RemoteAddress = @('168.63.129.16'); RemoteKeyword = @(); Program = 'Any'; Service = 'WindowsAzureGuestAgent' },
        [pscustomobject]@{ Name = 'rise-edge-sites-1'; Direction = 'Outbound'; Action = 'Allow'; Enabled = 'True'; Protocol = 'TCP'; RemotePort = @('443'); RemoteAddress = @('192.0.2.10', '192.0.2.0/255.255.255.0'); RemoteKeyword = @('exam.example.nl'); Program = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Service = 'Any' }
    )
}

# De staat van de lockdown van de build (state\lockdown.json) en wat de probe op de VM vindt voor hostUpdatesOff.
function New-RuntimeHostUpdates {
    $lockdown = [pscustomobject]@{
        schemaVersion = 1
        mode          = 'apply'
        dataSha256    = ('a' * 64)
        steps         = @(
            [pscustomobject]@{ name = 'services'; changed = @('wuauserv', 'UsoSvc', 'edgeupdate'); unchanged = @('edgeupdatem'); absent = @('WaaSMedicSvc'); skipped = @(); notes = @() },
            [pscustomobject]@{ name = 'tasks'; changed = @('\MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld'); unchanged = @(); absent = @(); skipped = @(); notes = @() }
        )
    }
    return [pscustomobject]@{
        Lockdown = $lockdown
        Services = @([pscustomobject]@{ Name = 'wuauserv'; StartType = 'Disabled' }, [pscustomobject]@{ Name = 'UsoSvc'; StartType = 'Disabled' }, [pscustomobject]@{ Name = 'edgeupdate'; StartType = 'Disabled' }, [pscustomobject]@{ Name = 'edgeupdatem'; StartType = 'Disabled' })
        Tasks    = @([pscustomobject]@{ Name = '\MicrosoftEdgeUpdateTaskMachineCoreVoorbeeld'; State = 'Disabled' })
    }
}

# Providers waarbij alles klopt (de sleutels van Get-RiseReadiness). Een test verandert een provider
# om een fout na te bootsen. Het profiel en het plafond zijn tekst met JSON.
function New-RuntimeGoodProviders {
    param([string] $ProfileJson, [string] $CeilingJson)
    if (-not $ProfileJson) { $ProfileJson = [IO.File]::ReadAllText((Join-Path $script:RuntimeExamples 'profile.sample.json')) }
    if (-not $CeilingJson) { $CeilingJson = '{"schemaVersion":1,"packs":[{"name":"rise-testapp","apps":["rise-testapp"]}],"sites":["exam.example.nl"]}' }
    $hash = 'a' * 64
    $profileObject = $ProfileJson | ConvertFrom-Json
    $ceilingObject = $CeilingJson | ConvertFrom-Json
    $applied = [pscustomobject]@{ schemaVersion = 1; profileId = 'exam-sample'; profileSha256 = $hash }
    $appControl = New-RuntimeAppControlState
    $machineExpected = @([pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge'; name = 'DownloadRestrictions'; type = 'DWord'; value = 3 })
    $machineActual = @{ 'software\policies\microsoft\edge' = @{ 'downloadrestrictions' = 3 } }
    $nonAdminExpected = @([pscustomobject]@{ scope = 'nonadmin'; key = 'Software\Policies\Microsoft\Windows NT\Terminal Services'; name = 'fInheritInitialProgram'; type = 'DWord'; value = 0 })
    $nonAdminActual = @{ 'software\policies\microsoft\windows nt\terminal services' = @{ 'finheritinitialprogram' = 0 } }
    $p = @{}
    $p.FirstBoot = { [pscustomobject]@{ schemaVersion = 1; result = 'success'; pendingReboot = $false; pending = @(); bootTime = '2026-12-21T12:00:00Z' } }
    $p.BootTime = { [datetime]::SpecifyKind([datetime]::new(2026, 12, 21, 12, 30, 0), [System.DateTimeKind]::Utc) }
    $p.Profile = { $profileObject }.GetNewClosure()
    $p.Ceiling = { $ceilingObject }.GetNewClosure()
    $p.ProfileHash = { $hash }.GetNewClosure()
    $p.Applied = { $applied }.GetNewClosure()
    $p.AppControl = { param($Profile) , $appControl }.GetNewClosure()
    $p.DeviceGuard = { [pscustomobject]@{ VirtualizationBasedSecurityStatus = 2; SecurityServicesRunning = @(1, 2) } }
    $p.Listeners = { , @(135, 445, 3389) }
    $p.FirewallProfiles = {
        , @([pscustomobject]@{ Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
            [pscustomobject]@{ Name = 'Private'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
            [pscustomobject]@{ Name = 'Public'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' })
    }
    $p.FirewallRules = { , @('rise-azure-wireserver', 'rise-testapp-license', 'rise-edge-sites-1') }
    $firewallExpected = New-RuntimeFirewallExpectedDetails
    $firewallActual = New-RuntimeFirewallActualDetails
    $expectedKeywords = New-RuntimeExpectedKeywords
    $keywordRows = New-RuntimeKeywordRows
    $hostUpdates = New-RuntimeHostUpdates
    $p.FirewallExpected = { [pscustomobject]@{ schemaVersion = 1; time = '2026-12-21T12:00:00Z'; rules = @('rise-testapp-license', 'rise-azure-wireserver', 'rise-edge-sites-1'); details = $firewallExpected; keywords = $expectedKeywords } }.GetNewClosure()
    $p.FirewallDetails = { param($Names) , $firewallActual }.GetNewClosure()
    $p.FirewallKeywords = { , $keywordRows }.GetNewClosure()
    $p.HostUpdates = { $hostUpdates }.GetNewClosure()
    $p.AppLockerService = { 'Running' }
    $p.AppLockerStartType = { 'Automatic' }
    $p.AppLockerHash = { $hash }.GetNewClosure()
    $p.AppLockerExpected = { $hash }.GetNewClosure()
    $p.AppLockerAccessibility = { [pscustomobject]@{ PolicyPresent = $true; Open = [string[]] @(); FixedOpen = [string[]] @() } }
    $p.Packs = { param($Profile, $Ceiling) , @([pscustomobject]@{ Name = 'rise-testapp'; Ok = $true }) }
    $p.PlatformApps = { param($Profile) , @() }
    $p.ForeignPacks = { param($Profile, $Ceiling) , [string[]] @() }
    $p.CommandLineAudit = { , [string[]] @() }
    $p.CaptureLeftovers = { , @() }
    $p.BuildMarker = { $false }
    $p.WindowsRevision = { [pscustomobject]@{ Build = '26200'; Revision = 10253 } }
    $p.EdgeExpected = {
        param($Profile)
        , @([pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge\URLBlocklist'; name = '1'; type = 'String'; value = '*' },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge\URLAllowlist'; name = '1'; type = 'String'; value = 'https://.exam.example.nl' },
            [pscustomobject]@{ scope = 'machine'; key = 'SOFTWARE\Policies\Microsoft\Edge'; name = 'HomepageLocation'; type = 'String'; value = 'https://exam.example.nl/start' })
    }
    $p.EdgeActual = {
        param($Keys)
        @{
            'software\policies\microsoft\edge\urlblocklist' = @{ '1' = '*' }
            'software\policies\microsoft\edge\urlallowlist' = @{ '1' = 'https://.exam.example.nl' }
            'software\policies\microsoft\edge'              = @{ 'homepagelocation' = 'https://exam.example.nl/start'; 'overig' = 'x' }
        }
    }
    $p.PolicyFiles = {
        param($Profile)
        [pscustomobject]@{ MachineExpected = $machineExpected; MachineActual = $machineActual; MachineGpt = $true; NonAdminExpected = $nonAdminExpected; NonAdminActual = $nonAdminActual; NonAdminGpt = $true }
    }.GetNewClosure()
    $p.MachineRegistry = { param($Keys) $machineActual }.GetNewClosure()
    $p.Shell = { [pscustomobject]@{ Expected = ('b' * 64); Actual = ('b' * 64) } }
    # RiseShell.exe --validate --check-files neemt het profiel aan (afsluitcode 0 en 'OK profile=<id> apps=<n>'), en de kanarie van deze opstart (de BootTime hierboven) heeft AppLocker zien weigeren.
    $p.ShellValidation = { [pscustomobject]@{ ExitCode = 0; Output = ('OK profile=' + [string] $profileObject.profileId + ' apps=' + @($profileObject.apps).Count); TimedOut = $false } }.GetNewClosure()
    $p.EnforcementState = {
        [pscustomobject]@{ schemaVersion = 1; phase = 'boot'; state = 'blocked'; bootTime = '2026-12-21T12:30:00Z'; startedTime = '2026-12-21T12:31:00Z'; time = '2026-12-21T12:32:00Z'; attempts = 2; blockedAfterSeconds = 95; repairedBy = $null; ladder = @(); diagnose = '' }
    }
    return $p
}

# Start een script in een eigen Windows PowerShell 5.1 en geeft exitcode, uitvoer en foutuitvoer terug.
function Invoke-RuntimeChildScript {
    param([Parameter(Mandatory)][string] $Script, [string[]] $Arguments = @(), [int] $TimeoutSeconds = 240)
    $workspace = New-RuntimeWorkspace
    try {
        $out = Join-Path $workspace 'out.txt'
        $err = Join-Path $workspace 'err.txt'
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $text = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $Script + '"'
        foreach ($argument in $Arguments) {
            if ($argument -match '\s') { $text += ' "' + $argument + '"' } else { $text += ' ' + $argument }
        }
        $process = Start-Process -FilePath $powershell -ArgumentList $text -RedirectStandardOutput $out -RedirectStandardError $err -NoNewWindow -PassThru
        $null = $process.Handle
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { Write-Verbose 'proces niet te stoppen' }
            throw 'kindproces-timeout'
        }
        $process.WaitForExit()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Stdout   = [IO.File]::ReadAllText($out)
            Stderr   = [IO.File]::ReadAllText($err)
        }
    }
    finally {
        Remove-RuntimeWorkspace -Path $workspace
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

Invoke-ImageTest -Name 'Contract: de echte modules hebben de namen en parameters die de runtime nodig heeft' -Action {
    foreach ($moduleName in $script:ModuleContract.Keys) {
        Import-RuntimeModule -Path (Join-Path $script:RuntimeLib ($moduleName + '.psm1'))
        try {
            foreach ($function in $script:ModuleContract[$moduleName].Keys) {
                $command = Get-Command -Name $function -Module $moduleName -ErrorAction SilentlyContinue
                Assert-True ($null -ne $command) "$moduleName exporteert $function"
                foreach ($parameter in $script:ModuleContract[$moduleName][$function]) {
                    Assert-True ($command.Parameters.ContainsKey($parameter)) "$function heeft de parameter $parameter"
                }
            }
        }
        finally {
            Remove-Module -Name $moduleName -Force
        }
    }
}

Invoke-ImageTest -Name 'Contract: de testbewaking vervangt interne functies van de echte modules en houdt de machine ongemoeid' -Action {
    foreach ($moduleName in $script:RuntimeGuardedFunctions.Keys) {
        $text = [IO.File]::ReadAllText((Join-Path $script:RuntimeLib ($moduleName + '.psm1')))
        foreach ($function in $script:RuntimeGuardedFunctions[$moduleName]) {
            Assert-True ($text -match ('(?m)^function ' + [regex]::Escape($function) + ' \{')) "$moduleName heeft nog de interne functie $function; werk de testbewaking bij"
        }
    }
    $workspace = New-RuntimeWorkspace
    try {
        $lib = Join-Path $workspace 'lib'
        New-RuntimeLib -Path $lib
        $root = Join-Path $workspace 'RISE'
        [void] (New-RuntimeRoot -Path $root -WithProfile)
        foreach ($moduleName in 'RisePolicy', 'RiseAppControl') { Import-RuntimeModule -Path (Join-Path $lib ($moduleName + '.psm1')) }
        $plan = @(Get-RiseFirewallPlan -Rules @())
        Assert-Throws { Invoke-RiseFirewallPlan -Plan $plan -Apply } 'test-guard' 'firewall toepassen wordt geweigerd'
        Assert-Equal 5 @(Invoke-RiseFirewallPlan -Plan $plan).Count 'een plan tonen mag wel'
        Assert-Throws { Enable-RiseAppControlBase -PolicyRoot (Join-Path $root 'policy') -Apply } 'test-guard' 'basisbeleid kopieren zonder testmap wordt geweigerd'
        Assert-Throws { Get-RiseAppControlState } 'test-guard' 'CiTool wordt niet aangeroepen'
        $xml = Get-RiseAppLockerXml -PolicyRoot (Join-Path $root 'policy') -Apps @([pscustomobject]@{ Path = 'C:\Program Files\RISE Testapp\testapp.exe' }) -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -ShellHash ('a' * 64)
        Assert-Throws { Set-RiseAppLockerPolicy -Xml $xml -Apply } 'test-guard' 'AppLocker zetten zonder testrunner wordt geweigerd'
        Assert-True (-not (Get-RiseAppLockerState).PolicyPresent) 'AppLocker lezen zonder testrunner geeft een lege staat'
    }
    finally {
        foreach ($moduleName in 'RisePolicy', 'RiseAppControl') { if (Get-Module -Name $moduleName) { Remove-Module -Name $moduleName -Force } }
        Remove-RuntimeWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Contract: de staat van applicatiecontrole en AppLocker past op de controles van de runtime' -Action {
    foreach ($moduleName in 'RiseVm', 'RiseAppControl') { Import-RuntimeModule -Path (Join-Path $script:RuntimeLib ($moduleName + '.psm1')) }
    try {
        $allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
        $denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B')
        $packId = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'rise-testapp').ToString('B')
        $json = {
            param([string] $AllowOptions, [bool] $DenyEnforced)
            $allow = @{ PolicyID = $allowId; BasePolicyID = $allowId; FriendlyName = 'RISE-AppControl-Allow'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $true; IsAuthorized = $true; PolicyOptions = @($AllowOptions -split ',') }
            $deny = @{ PolicyID = $denyId; BasePolicyID = $denyId; FriendlyName = 'RISE-AppControl-Deny'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $DenyEnforced; IsAuthorized = $DenyEnforced; PolicyOptions = @('Enabled:UMCI') }
            $pack = @{ PolicyID = $packId; BasePolicyID = $allowId; FriendlyName = 'RISE-AppControl-Pack-rise-testapp'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $true; IsAuthorized = $true }
            return (@{ Policies = @($allow, $deny, $pack) } | ConvertTo-Json -Depth 6)
        }
        $good = & $json 'Enabled:UMCI,Enabled:Update Policy No Reboot' $true
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $good }.GetNewClosure() -EventReader { @{} } -PackNames @('rise-testapp'))
        $status = Get-RiseAppControlStatus -Policies $state -Packs @('rise-testapp')
        Assert-True ($status.Allow.Enforced -and $status.Deny.Enforced -and $status.PacksEnforced -and $status.AllEnforced) 'alles geladen en in afdwingmodus'

        $audit = & $json 'Enabled:UMCI,Enabled:Audit Mode' $true
        $auditState = @(Get-RiseAppControlState -Runner { param($Arguments) $audit }.GetNewClosure() -EventReader { @{} } -PackNames @('rise-testapp'))
        Assert-True (-not (Get-RiseAppControlStatus -Policies $auditState -Packs @('rise-testapp')).Allow.Enforced) 'auditmodus telt niet als afgedwongen'

        $pending = & $json 'Enabled:UMCI' $false
        $pendingState = @(Get-RiseAppControlState -Runner { param($Arguments) $pending }.GetNewClosure() -EventReader { @{} } -PackNames @('rise-testapp'))
        $pendingStatus = Get-RiseAppControlStatus -Policies $pendingState -Packs @('rise-testapp')
        Assert-True ($pendingStatus.Allow.Enforced -and -not $pendingStatus.Deny.Enforced) 'een beleid dat nog niet actief is, telt niet'

        $withoutPackNames = @(Get-RiseAppControlState -Runner { param($Arguments) $good }.GetNewClosure() -EventReader { @{} })
        Assert-True (-not (Get-RiseAppControlStatus -Policies $withoutPackNames -Packs @('rise-testapp')).PacksEnforced) 'zonder PackNames wordt de aanvulling niet herkend'

        $applockerXml = Get-RiseAppLockerXml -PolicyRoot (Join-Path $script:RuntimeRepositoryRoot 'image\policy') -Apps @([pscustomobject]@{ Path = 'C:\Program Files\RISE Testapp\testapp.exe' }) -ShellPath 'C:\Program Files\RISE\Shell\RiseShell.exe' -ShellHash ('a' * 64)
        $runner = { param($Action, $Arguments) if ($Action -eq 'effective-policy') { return $applockerXml }; if ($Action -eq 'service-state') { return [pscustomobject]@{ StartType = 'Automatic'; Status = 'Stopped' } }; throw 'onverwacht' }.GetNewClosure()
        $applocker = Get-RiseAppLockerState -Runner $runner
        $expected = (Get-RiseAppLockerSummary -Xml $applockerXml).Fingerprint
        Assert-Equal $expected (ConvertTo-RiseAppLockerHash -State $applocker) 'de vingerafdruk van de staat is de hash voor de probe'
        $set = Set-RiseAppLockerPolicy -Xml $applockerXml
        Assert-Equal $expected (ConvertTo-RiseAppLockerHash -State $set) 'Set-RiseAppLockerPolicy geeft dezelfde vingerafdruk'
    }
    finally {
        foreach ($moduleName in 'RiseVm', 'RiseAppControl') { if (Get-Module -Name $moduleName) { Remove-Module -Name $moduleName -Force } }
    }
}

Invoke-ImageTest -Name 'Contract: de scripts van de VM gebruiken geen COM-objecten (COM-verbod van het basisbeleid)' -Action {
    $pattern = '(?i)-ComObject|New-Object\s+-Com\b|Scripting\.(FileSystemObject|Dictionary)|\bCreateObject\b|\bGetObject\s*\(|Shell\.Application|WScript\.Shell|GetTypeFromProgID|GetActiveObject|ComImport|ActiveXObject'
    foreach ($sample in 'New-Object -ComObject Scripting.Dictionary', '$fso = New-Object -Com Scripting.FileSystemObject', 'CreateObject("WScript.Shell")', '[Type]::GetTypeFromProgID(''x'')') {
        Assert-True ($sample -match $pattern) "het patroon herkent: $sample"
    }
    Assert-True (-not ('WScript.Quit(0)' -match $pattern)) 'WScript.Quit in een aanvalsbestand is geen COM-gebruik van de scripts zelf'

    $payload = Join-Path $script:RuntimeRepositoryRoot 'image\payload'
    $relative = @('probe.ps1', 'scripts\first-boot.ps1', 'scripts\apply-profile.ps1', 'scripts\prehydrate-firewall.ps1', 'scripts\register-host.ps1', 'scripts\acceptance.ps1', 'scripts\Install-FirstBootTask.ps1', 'scripts\Install-BootCanaryTask.ps1', 'scripts\Install-UpdateGuardTask.ps1', 'scripts\update-guard.ps1', 'scripts\lib\RiseVm.psm1', 'shell\build-shell.ps1', 'shell\RiseShell.cs')
    foreach ($file in $relative) {
        $path = Join-Path $payload $file
        Assert-True (Test-Path -LiteralPath $path) "$file bestaat"
        $hits = @([IO.File]::ReadAllLines($path) | Where-Object { $_ -match $pattern })
        Assert-Equal 0 $hits.Count "$file gebruikt geen COM-object: $($hits -join ' | ')"
    }
}

Invoke-ImageTest -Name 'Contract: de scripts van de VM bouwen geen dynamische code (Dynamic Code Security blokkeert Reflection.Emit); alleen RiseLaunch.psm1 gebruikt Add-Type en alleen acceptance.ps1 en Build-LaunchHelper.ps1 laden hem' -Action {
    # Optie 19 (Enabled:Dynamic Code Security) staat in de toegestane lijst: ongetekende assemblies die met Reflection.Emit zijn
    # gebouwd, worden dan altijd geblokkeerd en kunnen het bovenliggende proces laten vallen (Learn: App Control for Business and .NET).
    # De enige uitzondering is RiseLaunch.psm1, de launcher van de aanvalstest (LogonUser, LoadUserProfile en CreateProcessAsUser): die compileert C# met Add-Type
    # (CodeDom en csc.exe, niet Reflection.Emit). Dat werkt in de auditronde en niet onder gehandhaafde applicatiecontrole; acceptance.ps1 gebruikt dan de hulp-exe
    # (RiseLaunchHelper.exe, dezelfde C# als programma) en meldt launcher-unavailable als ook die niet kan.
    # Geen enkel ander script of andere module mag Add-Type gebruiken of de launcher laden, behalve Build-LaunchHelper.ps1: dat leest er alleen de bron van de klassen uit
    # (Get-RiseLauncherSource) en compileert die met csc.exe, zonder Add-Type.
    $pattern = '(?i)\bAdd-Type\b|Reflection\.Emit|DefineDynamicAssembly|DefineDynamicModule|DefinePInvokeMethod|Assembly\]::Load'
    $strictPattern = '(?i)Reflection\.Emit|DefineDynamicAssembly|DefineDynamicModule|DefinePInvokeMethod|Assembly\]::Load'
    foreach ($sample in 'Add-Type -TypeDefinition $source', '[System.Reflection.Emit.AssemblyBuilder]::Foo()', '$domain.DefineDynamicAssembly($name, $access)', '[System.Reflection.Assembly]::Load($bytes)') {
        Assert-True ($sample -match $pattern) "het patroon herkent: $sample"
    }
    $payload = Join-Path $script:RuntimeRepositoryRoot 'image\payload'
    $files = @(Get-ChildItem -LiteralPath $payload -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' })
    Assert-True ($files.Count -ge 8) 'de scripts en modules van de payload'
    $launcherModule = 'RiseLaunch.psm1'
    Assert-True (@($files | Where-Object { $_.Name -eq $launcherModule }).Count -eq 1) 'de launcher staat in de payload'
    foreach ($file in $files) {
        $code = @([IO.File]::ReadAllLines($file.FullName) | Where-Object { $_.TrimStart() -notlike '#*' })
        if ($file.Name -eq $launcherModule) {
            Assert-Equal 0 @($code | Where-Object { $_ -match $strictPattern }).Count "$($file.Name) bouwt geen Reflection.Emit en laadt geen assembly uit bytes"
            Assert-True (@($code | Where-Object { $_ -match '\bAdd-Type\b' }).Count -ge 1) "$($file.Name) is de module met Add-Type"
            continue
        }
        $hits = @($code | Where-Object { $_ -match $pattern })
        Assert-Equal 0 $hits.Count "$($file.Name) bouwt geen dynamische code: $($hits -join ' | ')"
        $loads = @($code | Where-Object { $_ -match 'RiseLaunch\.psm1' })
        if ($file.Name -eq 'acceptance.ps1') { Assert-True ($loads.Count -ge 1) 'acceptance.ps1 laadt de launcher' }
        elseif ($file.Name -eq 'Build-LaunchHelper.ps1') { Assert-True ($loads.Count -ge 1) 'Build-LaunchHelper.ps1 laadt de launcher voor de bron van de klassen' }
        else { Assert-Equal 0 $loads.Count "$($file.Name) laadt de launcher niet: $($loads -join ' | ')" }
    }
}

Invoke-ImageTest -Name 'Hulp: de kleine schemacontrole herkent geldige en ongeldige probe-uitvoer' -Action {
    $good = '{"schema":1,"ready":false,"imageVersion":"2026.12.1","windowsBuild":null,"profile":"exam-sample","reasons":["winrm-listening"],"checks":{"winrmClosed":false},"time":"2026-12-21T12:00:00Z"}'
    Assert-Equal 0 @(Test-JsonAgainstSchema -Json $good -SchemaFile 'probe.schema.json').Count 'geldige probe'
    $badReason = $good.Replace('winrm-listening', 'WinRM Listening')
    Assert-True (@(Test-JsonAgainstSchema -Json $badReason -SchemaFile 'probe.schema.json').Count -gt 0) 'reden met hoofdletters en spatie'
    $extra = $good.Replace('"schema":1,', '"schema":1,"extra":true,')
    Assert-True (@(Test-JsonAgainstSchema -Json $extra -SchemaFile 'probe.schema.json').Count -gt 0) 'onbekende eigenschap'
    $badCheck = $good.Replace('"winrmClosed":false', '"winrmClosed":"nee"')
    Assert-True (@(Test-JsonAgainstSchema -Json $badCheck -SchemaFile 'probe.schema.json').Count -gt 0) 'check is geen boolean'
}

Write-TestSummary
