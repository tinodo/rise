[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseProof.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '..\lib\RiseAvdProof.psm1') -Force
Initialize-TestRuntime

# Tests of the AVD part of the VM-creation proof (P-16) without Azure. A fake `az` plays Azure:
# deployments, the REST calls for the host pool, the extension, the run command, the session hosts,
# the restart and the teardown. The fake also plays the failures that the proof must survive.

$script:Repository = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$script:ProofDirectory = Join-Path $script:Repository 'deploy\proofs'
$script:Subscription = '00000000-0000-0000-0000-000000000123'
$script:RunTag = 'r51655616492a1'
$script:Token = 'eyJhbGciOiJSUzI1NiJ9.eyJmYWtlIjoidG9rZW4ifQ.ZmFrZXNpZ25hdHVyZQ'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

function Reset-AvdFake {
    $global:AVD_FAKE = @{
        Calls = [System.Collections.Generic.List[string]]::new()
        Events = [System.Collections.Generic.List[string]]::new()
        Deleted = [System.Collections.Generic.List[string]]::new()
        Bodies = [System.Collections.Generic.List[object]]::new()
        BodyPaths = [System.Collections.Generic.List[string]]::new()
        Vms = @{}
        Groups = @{}
        Deployments = @{}
        Resources = [System.Collections.Generic.List[object]]::new()
        TokenRevoked = 0
        Scenario = @{
            ProviderState = 'Registered'
            ExtensionFails = @()
            NotJoined = @()
            AgentFails = @()
            NeverAvailable = @()
            NoNewHeartbeat = @()
            NoRebootHosts = @()
            GuestUnreachable = @()
            ServicesDown = @()
            ChecksFailAfterRestart = @()
            AgentHangs = @()
            RebootHosts = @()
            RestartFails = @()
            AuditFails = @()
            FirewallDrops = @()
            NoLockdown = @()
            ProbeSilent = @()
            ExtraSessionHost = $false
            TokenUpdateFails = $false
            EgressFails = $false
            HostPoolDeleteFails = $false
            RestFailures = @()
            CiLogFails = @()
            ConstrainedHosts = @()
            RecoverAfterService = @()
            StaleCheck = @()
            UrlsCheckLate = @()
            UrlsCheckUnlisted = @()
            GateBlocked = @()
            FirstStartFails = @()
            FirstStartHangs = @()
            GateRefuses = @()
            NoGate = @()
            SettleFailsFirst = @()
            SettleNever = @()
            RegisterFailsFirst = @()
            RegisterFailsAlways = @()
            RegisterRefusals = @{}
            RefuseControls = @()
            RefuseProtected = @()
            HandlerLogOutput = $null
            RecoverAfterVm = @()
            EventsFail = @()
            AppLockerFail = @()
            AppLockerOutput = $null
            EventsOutput = $null
            CiMode = 'ok'
            CiEvidence = $null
        }
    }
}

function Get-AvdFakeVm {
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $fake = $global:AVD_FAKE
    if (-not $fake.Vms.ContainsKey($Name)) {
        $fake.Vms[$Name] = @{
            ExtPolls = 0
            RcPolls = 0
            RcDone = $false
            VmId = ''
            Listings = 0
            Restarted = $null
            ListsAfterRestart = 0
            AllowNewSession = $true
            AgentScript = ''
            AgentBody = $null
            CiScript = ''
            CiPolls = 0
            CiBadDone = $false
            RestartCount = 0
            ListingsAtRestart = [System.Collections.Generic.List[int]]::new()
            FirstPolls = 0
            FirstScript = ''
            ControlPolls = @{}
            ControlBodies = @{}
            SettlePuts = 0
            SettlePolls = 0
            SettleParameters = $null
            AgentPuts = 0
            HandlerPolls = 0
            ServiceFixed = $false
            EventsPolls = 0
            LockerPolls = 0
            FixPolls = 0
        }
    }
    return $fake.Vms[$Name]
}

function Get-AvdFakeTags {
    param(
        [Parameter(Mandatory)]
        [string[]] $Words
    )

    $tags = @{}
    $index = [Array]::IndexOf($Words, '--tags')
    if ($index -lt 0) {
        return $tags
    }
    for ($position = $index + 1; $position -lt $Words.Count; $position++) {
        if ($Words[$position].StartsWith('--')) {
            break
        }
        $pair = $Words[$position].Split('=', 2)
        $tags[$pair[0]] = $pair[1]
    }
    return $tags
}

function global:az {
    $words = @($args | ForEach-Object { [string] $_ })
    $fake = $global:AVD_FAKE
    $fake.Calls.Add(($words -join ' '))
    $global:LASTEXITCODE = 0
    if (@($words | Where-Object { $_.Contains('"') }).Count -gt 0) {
        throw 'Fake az: een argument bevat een dubbel aanhalingsteken.'
    }
    $send = { param($Object) ConvertTo-Json -InputObject $Object -Depth 12 -Compress }
    $prefix = ($words | Select-Object -First 3) -join ' '
    switch -Wildcard ($prefix) {
        'provider show *' {
            & $send @{
                registrationState = $fake.Scenario.ProviderState
                resourceTypes = @(
                    @{ resourceType = 'hostPools'; locations = @('North Europe', 'UK South', 'West Europe') }
                )
            }
            return
        }
        'provider register *' {
            $fake.Events.Add('provider-register')
            $fake.Scenario.ProviderState = 'Registered'
            return
        }
        'group exists*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            if (-not $fake.Groups.ContainsKey($name) -or $fake.Groups[$name].Gone) {
                'false'
                return
            }
            if ($fake.Groups[$name].Deleting -gt 0) {
                $fake.Groups[$name].Deleting--
                if ($fake.Groups[$name].Deleting -eq 0) {
                    $fake.Groups[$name].Gone = $true
                    'false'
                    return
                }
            }
            'true'
            return
        }
        'group create*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            $fake.Groups[$name] = @{ Tags = (Get-AvdFakeTags -Words $words); Deleting = 0; Gone = $false }
            $fake.Events.Add("group-create:$name")
            return
        }
        'group show*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            if ($fake.Groups.ContainsKey($name) -and -not $fake.Groups[$name].Gone) {
                & $send @{ name = $name; tags = $fake.Groups[$name].Tags }
                return
            }
            $global:LASTEXITCODE = 1
            'ResourceGroupNotFound'
            return
        }
        'group delete*' {
            $name = Get-FakeOption -Words $words -Name '--name'
            $fake.Groups[$name].Deleting = 2
            $fake.Events.Add("group-delete:$name")
            return
        }
        'deployment group create' {
            $group = Get-FakeOption -Words $words -Name '--resource-group'
            $name = Get-FakeOption -Words $words -Name '--name'
            $fake.Events.Add("deployment:$name")
            $fake.Deployments["$group|$name"] = @{
                Polls = 0
                Fail = ($fake.Scenario.EgressFails -and $name -like 'egress-*')
            }
            if ($name -eq 'avd-objects') {
                foreach ($type in @('workspaces', 'applicationGroups', 'hostPools')) {
                    $fake.Resources.Add([pscustomobject]@{
                        id = "/subscriptions/$script:Subscription/resourceGroups/$group/providers/Microsoft.DesktopVirtualization/$type/rise-x-$type"
                        type = "Microsoft.DesktopVirtualization/$type"
                        name = "rise-x-$type"
                    })
                }
            }
            return
        }
        'deployment group show' {
            $group = Get-FakeOption -Words $words -Name '--resource-group'
            $name = Get-FakeOption -Words $words -Name '--name'
            $deployment = $fake.Deployments["$group|$name"]
            $deployment.Polls++
            $properties = @{ provisioningState = 'Running' }
            if ($deployment.Polls -ge 2) {
                $properties.provisioningState = 'Succeeded'
                if ($deployment.Fail) {
                    $properties.provisioningState = 'Failed'
                    $properties.error = @{ code = 'SubnetIsInUseByAnotherThing'; message = 'details die niet in het log horen' }
                }
            }
            & $send @{ properties = $properties }
            return
        }
        'resource list *' {
            $fake.Events.Add('resource-list')
            & $send @($fake.Resources | ForEach-Object { @{ id = $_.id; type = $_.type; name = $_.name } })
            return
        }
        'vm restart *' {
            $vm = Get-FakeOption -Words $words -Name '--name'
            if ($vm -in @($fake.Scenario.RestartFails)) {
                $global:LASTEXITCODE = 1
                'InternalServerError'
                return
            }
            $fake.Events.Add("restart:$vm")
            $item = Get-AvdFakeVm -Name $vm
            $item.Restarted = [datetime]::UtcNow
            $item.RestartCount++
            $item.ListingsAtRestart.Add($item.Listings)
            $item.ListsAfterRestart = 0
            return
        }
        'rest --method *' {
            $method = Get-FakeOption -Words $words -Name '--method'
            $url = Get-FakeOption -Words $words -Name '--url'
            if (-not $url.StartsWith('https://management.azure.com/subscriptions/')) {
                throw 'Fake az: de URL begint niet met het ARM-adres.'
            }
            if ($words -notcontains '--uri-parameters' -or $url.Contains('?') -or $url.Contains('&')) {
                throw 'Fake az: query-parameters horen in --uri-parameters en niet in de URL.'
            }
            $path = $url.Substring('https://management.azure.com'.Length)
            $bodyIndex = [Array]::IndexOf($words, '--body')
            $body = $null
            if ($bodyIndex -ge 0) {
                $fake.BodyPaths.Add($words[$bodyIndex + 1])
                $bodyText = Get-FakeOption -Words $words -Name '--body'
                $body = $bodyText | ConvertFrom-Json
                $fake.Bodies.Add([pscustomobject]@{ Method = $method; Path = $path; Json = $bodyText })
            }
            if (@($fake.Scenario.RestFailures).Count -gt 0) {
                $text = @($fake.Scenario.RestFailures)[0]
                $fake.Scenario.RestFailures = @(@($fake.Scenario.RestFailures) | Select-Object -Skip 1)
                $global:LASTEXITCODE = 1
                $text
                return
            }

            if ($path -match '/hostPools/(?<pool>[^/]+)/retrieveRegistrationToken$' -and $method -eq 'post') {
                $fake.Events.Add('token-retrieve')
                Write-Host 'FAKE token-retrieve'
                & $send @{ expirationTime = '2027-01-01T00:00:00Z'; token = $script:Token }
                return
            }
            if ($path -match '/hostPools/(?<pool>[^/]+)$' -and $method -eq 'patch') {
                $operation = $body.properties.registrationInfo.registrationTokenOperation
                if ($operation -eq 'Update') {
                    $fake.Events.Add('token-update')
                    if ($fake.Scenario.TokenUpdateFails) {
                        $global:LASTEXITCODE = 1
                        'AuthorizationFailed'
                        return
                    }
                    & $send @{ properties = @{ registrationInfo = @{ token = $script:Token; registrationTokenOperation = 'Update' } } }
                    return
                }
                $fake.Events.Add('token-delete')
                $fake.TokenRevoked++
                & $send @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } }
                return
            }
            if ($method -eq 'delete' -and
                $path -match '/providers/Microsoft\.DesktopVirtualization/(?<type>workspaces|applicationGroups|hostPools)/(?<name>[^/]+)$') {
                $type = $Matches['type']
                $stillThere = {
                    param($Kind)
                    @($fake.Resources | Where-Object { $_.type -like "*/$Kind" }).Count -gt 0
                }
                $refusal = $null
                if ($type -eq 'applicationGroups' -and (& $stillThere 'workspaces')) {
                    $refusal = 'CannotDeleteResource (ApplicationGroupIsReferencedByAWorkspace)'
                }
                if ($type -eq 'hostPools' -and (& $stillThere 'applicationGroups')) {
                    $refusal = 'CannotDeleteResource (HostPoolHasApplicationGroups)'
                }
                if ($type -eq 'hostPools' -and $words -notcontains 'force=true') {
                    $refusal = 'CannotDeleteResource (HostPoolHasSessionHosts)'
                }
                if ($type -eq 'hostPools' -and $fake.Scenario.HostPoolDeleteFails) {
                    $refusal = 'InternalServerError'
                }
                if ($null -ne $refusal) {
                    $global:LASTEXITCODE = 1
                    $refusal
                    return
                }
                $fake.Resources.RemoveAll([Predicate[object]] { param($r) $r.type -like "*/$type" }) | Out-Null
                $fake.Deleted.Add($type)
                $fake.Events.Add("avd-delete:$type")
                return
            }

            if ($path -match '/virtualMachines/(?<vm>[^/]+)/extensions/AADLoginForWindows$') {
                $vm = $Matches['vm']
                $item = Get-AvdFakeVm -Name $vm
                if ($method -eq 'put') {
                    $fake.Events.Add("ext-put:$vm")
                    $item.ExtPolls = 0
                    & $send @{ properties = @{ provisioningState = 'Creating' } }
                    return
                }
                $item.ExtPolls++
                $state = 'Creating'
                if ($vm -in @($fake.Scenario.ExtensionFails)) {
                    $state = 'Failed'
                }
                elseif ($item.ExtPolls -ge 2) {
                    $state = 'Succeeded'
                }
                & $send @{ properties = @{ provisioningState = $state } }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/rise-avd-ci(-[a-z0-9-]+)?$') {
                $vm = $Matches['vm']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                if ($method -eq 'put') {
                    $fake.Events.Add("ci-put:$vm")
                    $item.CiScript = [string] $body.properties.source.script
                    $item.CiPolls = 0
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("ci-delete:$vm")
                    return
                }
                $item.CiPolls++
                if ($item.CiPolls -lt 2) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                $text = $item.CiScript
                $evidence = $fake.Scenario.CiEvidence
                $output = ''
                if ($text -like '*wevtutil*') {
                    $output = if ($vm -in @($fake.Scenario.CiLogFails)) { "rise.cilog=failed`n" } else { "rise.cilog=on`n" }
                }
                elseif ($text -like '*rise-ci-avd.xml*') {
                    $fake.Events.Add("ci-export:$vm")
                    switch ($fake.Scenario.CiMode) {
                        'no-header' { $output = "rise.cisource=10`nrise.cifiles=6`nrise.cihits=0`nrise.cimatched=0`nrise.cidira=6x-Windows-System32`n" }
                        'empty' { $output = "rise.cisource=10`nrise.cifiles=6`nrise.cihits=0`nrise.ciazure=0`nrise.cimatched=0`nrise.cimsi=0`nrise.cidira=4x-Windows-System32`nrise.cidirb=2x-Users`nRISE-EVIDENCE read=0 groups=0 unique=0 kept=0 truncated=0 length=0 sha256=$('0' * 64)`n" }
                        'too-big' { $output = "rise.cisource=900`nrise.cifiles=800`nrise.cihits=300`nrise.cimatched=700`nrise.cidira=300x-Program-Files-Microsoft-RDInfra`nrise.cisigfiles=7`nrise.cisiga=7x-Valid`nrise.cisigcut=yes`nRISE-EVIDENCE read=700 groups=300 unique=250 kept=700 truncated=0 length=90000 sha256=$('a' * 64)`n" }
                        default { $output = "rise.cisource=120`nrise.cifiles=90`nrise.cihits=3`nrise.ciazure=56`nrise.cimatched=$($evidence.Kept)`nrise.cimsi=2`nrise.cidira=60x-Windows-System32`nrise.cidirb=3x-Program-Files-Microsoft-RDInfra`nrise.cisigfound=250`nrise.cisigfiles=40`nrise.cisiga=38x-Valid`nrise.cisigia=Microsoft-Code-Signing-PCA-2011`nrise.cisigsa=Microsoft-Corporation`nrise.cisigfa=RDAgent`nrise.cisigb=2x-NotSigned`nrise.cisigfb=RDAgentBootLoader`nRISE-EVIDENCE read=$($evidence.Kept) groups=1 unique=1 kept=$($evidence.Kept) truncated=0 length=$($evidence.Length) sha256=$($evidence.Sha256)`n" }
                    }
                }
                elseif ($text -match '(?m)^\$RiseEvidenceMaxChars = \d+') {
                    # The export of scope all: the whole log, with the fact lines of the script; the lines that the report
                    # must not take over are one with a workflow command and one with other signs.
                    $fake.Events.Add("ci-export-all:$vm")
                    $output = "RISE-EVIDENCE-LOG records=131 oldest=1 size=1052672 max=67108864`nRISE-EVIDENCE-DIR id=3076 d1=1x-::add-mask::x`nRISE-EVIDENCE-DIR id=3076 d1=1x-Q:\rise-geheimpad`nRISE-EVIDENCE-READ source=log 3076=80 3077=20 3089=31`nRISE-EVIDENCE read=131 groups=3 unique=3 kept=131 truncated=0 length=$($evidence.Length) sha256=$($evidence.Sha256)`n"
                }
                elseif ($text -match '\$RiseChunkIndex = (?<k>\d+)') {
                    $k = [int] $Matches['k']
                    $fake.Events.Add("ci-chunk:${vm}:$k")
                    $chunk = [string] $evidence.Chunks[$k]
                    if ($fake.Scenario.CiMode -eq 'bad-chunk-once' -and $k -eq 1 -and -not $item.CiBadDone) {
                        $item.CiBadDone = $true
                        $chunk = $chunk.Substring(0, $chunk.Length - 5)
                    }
                    if ($fake.Scenario.CiMode -eq 'bad-chunk-always' -and $k -eq 1) {
                        $chunk = $chunk.Substring(0, $chunk.Length - 5)
                    }
                    $output = "Enable succeeded:`n$chunk`n"
                }
                & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $output } } }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/rise-avd-(?<kind>events|fix|applocker|handler)$') {
                $vm = $Matches['vm']
                $kind = $Matches['kind']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                if ($method -eq 'put') {
                    $fake.Events.Add("${kind}-put:$vm")
                    switch ($kind) { 'events' { $item.EventsPolls = 0 } 'applocker' { $item.LockerPolls = 0 } 'handler' { $item.HandlerPolls = 0 } default { $item.FixPolls = 0 } }
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("${kind}-delete:$vm")
                    return
                }
                switch ($kind) {
                    'events' { $item.EventsPolls++; $polls = $item.EventsPolls }
                    'applocker' { $item.LockerPolls++; $polls = $item.LockerPolls }
                    'handler' { $item.HandlerPolls++; $polls = $item.HandlerPolls }
                    default { $item.FixPolls++; $polls = $item.FixPolls }
                }
                if ($polls -lt 2) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                if ($kind -eq 'handler') {
                    $handlerOutput = $fake.Scenario.HandlerLogOutput
                    if ($null -eq $handlerOutput) {
                        $handlerOutput = @(
                            'RISE-HANDLER-LOG dirs=2',
                            'f 2048 RunCommandHandlerWindows\2.0.23\RunCommandExtension.log',
                            'f 0 RunCommandHandlerWindows\2.0.23\Downloads\rise-avd-agent\stderr',
                            'o stderr Cannot process command because of one or more missing mandatory parameters: RegistrationToken.',
                            'p +212 s Script_rise-avd-agent_0.ps1 -ExecutionPolicy Unrestricted -File',
                            "l 2026-12-25T23:53:54 rise-avd-agent: failed for 00000000-0000-0000-0000-000000000778 by $('ops' + '@' + 'example.test')",
                            "l 2026-12-25T23:53:55 rise-avd-agent: decrypt failed for value $script:Token",
                            ('l a line that holds a character outside the allowed range: ' + [string] [char] 233),
                            'this is not a line of the allowed shape',
                            "rise.registrationtoken=$script:Token"
                        ) -join "`n"
                    }
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = "Enable succeeded:`n$handlerOutput`n" } } }
                    return
                }
                if ($kind -eq 'fix') {
                    $item.ServiceFixed = $true
                    $output = "Enable succeeded:`nrise.fixservice=restarted`n"
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $output } } }
                    return
                }
                if ($kind -eq 'events' -and $vm -in @($fake.Scenario.EventsFail)) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Failed'; exitCode = 1; output = '' } } }
                    return
                }
                if ($kind -eq 'applocker' -and $vm -in @($fake.Scenario.AppLockerFail)) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Failed'; exitCode = 1; output = '' } } }
                    return
                }
                if ($kind -eq 'applocker') {
                    $locker = $fake.Scenario.AppLockerOutput
                    if ($null -eq $locker) {
                        $locker = @(
                            'RISE-APPLOCKER boot=20261225161000 mode=FullLanguage svc=Running-Manual',
                            'r Exe 1', 'r Dll 0', 'r Msi none', 'r Script 1', 'r Appx none',
                            's appid-start 14',
                            'f start 0', 'f entra-join 12', 'f profile 14', 'f services 20', 'f apply-profile 40', 'f self-check 55', 'f bogus 5',
                            'q applocker-service', 'q appcontrol-allow', 'q Not A Code',
                            'w 2', 't o 41', 't o 44',
                            'c e 8001 1 14 14', 'c e 8002 230 16 700', 'c e 8003 0 0 0', 'c e 8004 3 40 300', 'c e 8005 0 0 0', 'c e 8006 0 0 0', 'c e 8007 0 0 0',
                            'c m 8001 0 0 0', 'c m 8002 0 0 0', 'c m 8003 0 0 0', 'c m 8004 0 0 0', 'c m 8005 4 20 90', 'c m 8006 0 0 0', 'c m 8007 -1 0 0',
                            'p 8004 3 M C:\PROGRAM FILES\MICROSOFT RDINFRA\RDAGENT_1.0.1\RDMONITORINGAGENT\X.DLL',
                            'p 8007 2 S %OSDRIVE%\WINDOWS\TEMP\AGENT-UPDATE.MSI',
                            'p 8004 3 X a user that is not one of the four letters',
                            'p 8004 3 S a path with a question mark?',
                            "rise.registrationtoken=$script:Token"
                        ) -join "`n"
                    }
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = "Enable succeeded:`n$locker`n" } } }
                    return
                }
                $events = $fake.Scenario.EventsOutput
                if ($null -eq $events) {
                    $events = @(
                        'RISE-AGENT-EVENTS boot=20261225161000 events=9 groups=4',
                        'g 12 80 2 W w 3019 Transport received an exception while connecting to <id>',
                        'g 30 30 1 I b 1 Service started',
                        'g -20 -20 1 E m 11708 Product Microsoft RDInfra RDAgent installation failed',
                        'g 5 5 1 I w 3701 A question mark ? is not an allowed character',
                        'g 1 2 3 W x 5 an unknown source letter',
                        'p RDAgent.exe 1 14',
                        'p RDAgentBootLoader.exe 1 12',
                        'p msiexec.exe 0 0',
                        'n applocker-exe 0',
                        'n applocker-msi -1',
                        'n ci-block 0',
                        'u 2', 'v -50', 'v 68',
                        "rise.registrationtoken=$script:Token"
                    ) -join "`n"
                }
                & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = "Enable succeeded:`n$events`n" } } }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/rise-avd-(check|lang)$') {
                $vm = $Matches['vm']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                if ($method -eq 'put') {
                    $fake.Events.Add("check-put:$vm")
                    $item.CheckScript = [string] $body.properties.source.script
                    $item.CheckPolls = 0
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("check-delete:$vm")
                    return
                }
                $item.CheckPolls++
                if ($item.CheckPolls -lt 2) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                if ($vm -in @($fake.Scenario.GuestUnreachable)) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Failed'; exitCode = 1; output = '' } } }
                    return
                }
                if ($item.CheckScript -like '*clmthis*') {
                    $constrained = $vm -in @($fake.Scenario.ConstrainedHosts)
                    $mode = if ($constrained) { 'ConstrainedLanguage' } else { 'FullLanguage' }
                    $facts = "rise.clmthis=$mode`nrise.clmstrmethod=ok`nrise.clmdatemethod=ok`nrise.clmregexstatic=ok`nrise.clmenvstatic=ok`n"
                    $facts += if ($constrained) {
                        "rise.clmfilestatic=refused-Cannot-invoke-method.-Method-invocation-is-support`nrise.clmprocstatic=refused-Cannot-invoke-method.-Method-invocation-is-support`n" +
                        "rise.clmnewobject=refused-Cannot-create-type.-Only-core-types-are-supported-`nrise.clmaddtype=refused-Cannot-add-type.-Definition-of-new-types-is-not-su`n"
                    }
                    else {
                        "rise.clmfilestatic=ok`nrise.clmprocstatic=ok`nrise.clmnewobject=ok`nrise.clmaddtype=ok`n"
                    }
                    $facts += "rise.clmfresh=$mode`nrise.clmfileown=exit0-out22-err0`n"
                    $facts += if ($constrained) {
                        "rise.clmfileprobe=exit1-out0-err334`nrise.clmfileprobeerr=C--RISE-probe.ps1---Cannot-dot-source-this-command-beca`nrise.clmcallprobe=exit0-out480-err0`n"
                    }
                    else {
                        "rise.clmfileprobe=exit0-out480-err0`nrise.clmcallprobe=exit0-out480-err0`n"
                    }
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $facts } } }
                    return
                }
                $restarted = $item.Restarted
                $boot = if ($null -eq $restarted) { [datetime]::UtcNow.AddHours(-1) } elseif ($vm -in @($fake.Scenario.NoRebootHosts)) { $restarted.AddHours(-1) } else { $restarted }
                $epoch = [DateTimeOffset]::new($boot).ToUnixTimeSeconds()
                $bootloader = if ($vm -in @($fake.Scenario.ServicesDown)) { 'Stopped' } else { 'Running' }
                $facts = "rise.boottime=$epoch`nrise.uptime=60`nrise.bootloader=$bootloader`nrise.rdagent=Running`n" +
                    "rise.termservice=Running`nrise.guestagent=Running`nrise.registered=1`nrise.aadjoined=YES`n" +
                    "rise.fbresult=success`nrise.fbfailure=none`nrise.fbreboot=true`nrise.fbfirewall=true`n" +
                    "rise.fwout=Block-Block-Block`nrise.fwon=True-True-True`n" +
                    "rise.probestate=ran`nrise.probeready=false`nrise.probeversion=2026.12.4`nrise.probecount=2`n" +
                    "rise.probeexit=0`nrise.probeoutlen=300`nrise.probeerrlen=0`nrise.probeerrtext=none`nrise.probekeys=schema.ready.imageVersion`n" +
                    "rise.probereasona=appcontrol-allow-not-enforced`nrise.probereasonb=appcontrol-deny-not-enforced`n" +
                    "rise.agenterrors=0`nrise.lasterrorid=0`nrise.egresslogin=True`nrise.egresscatalog=True`n" +
                    "rise.tcpocsp=True`nrise.tcpmscom=True`nrise.tcpctldl=True`nrise.tcpaikblob=True`nrise.tcpkms=False`nrise.tcpimds=True`n" +
                    "rise.tcpwire=True`nrise.tcpbroker=True`nrise.tcpmonitor=True`nrise.tcpagentstore=True`nrise.tcpportal=True`n" +
                    "rise.fwdrops=0`nrise.fwnoise=0`nrise.fwaudit=failure`nrise.bootstart=delayed`nrise.evgateway=0`nrise.evsocket=0`nrise.evbroker=2`n" +
                    "rise.svctimeouts=0`nrise.urltool=ran`nrise.urllines=6`nrise.urlgood=4`nrise.urlbad=2`nrise.urlunknown=0`n" +
                    "rise.urlbada=gcs.prod.monitoring.core.windows.net`nrise.urlbadb=azkms.core.windows.net`n"
                if ($vm -in @($fake.Scenario.FirewallDrops)) {
                    $facts = $facts.Replace('rise.fwdrops=0', 'rise.fwdrops=14').Replace('rise.fwnoise=0', 'rise.fwnoise=9') +
                        "rise.fwdropa=svchost.exe-tcp-80-23.55.1.2-3`nrise.fwdropb=RDAgent.exe-tcp-443-20.50.80.209-2`nrise.partial=true`n"
                }
                if ($vm -in @($fake.Scenario.ProbeSilent)) {
                    $facts = $facts.Replace('rise.probeready=false', 'rise.probeready=unknown').Replace('rise.probeversion=2026.12.4', 'rise.probeversion=unknown').
                        Replace('rise.probecount=2', 'rise.probecount=0').Replace("rise.probereasona=appcontrol-allow-not-enforced`nrise.probereasonb=appcontrol-deny-not-enforced`n", '').
                        Replace('rise.probeexit=0', 'rise.probeexit=1').Replace('rise.probeoutlen=300', 'rise.probeoutlen=0').Replace('rise.probeerrlen=0', 'rise.probeerrlen=64').
                        Replace('rise.probeerrtext=none', 'rise.probeerrtext=File-C--RISE-probe.ps1-cannot-be-loaded').Replace('rise.probekeys=schema.ready.imageVersion', 'rise.probekeys=none')
                }
                if ($vm -in @($fake.Scenario.NoLockdown)) {
                    $facts = $facts.Replace('rise.fbresult=success', 'rise.fbresult=failed').Replace('rise.fbfailure=none', 'rise.fbfailure=profile-missing').
                        Replace('rise.fbfirewall=true', 'rise.fbfirewall=unknown').Replace('rise.fbreboot=true', 'rise.fbreboot=false').
                        Replace('rise.fwout=Block-Block-Block', 'rise.fwout=Allow-Allow-Allow')
                }
                & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $facts } } }
                return
            }
            if ($path -match '/virtualMachines/(?<vm>[^/]+)$' -and $method -eq 'get') {
                & $send @{
                    properties = @{
                        instanceView = @{
                            statuses = @(
                                @{ code = 'ProvisioningState/succeeded'; displayStatus = 'Provisioning succeeded' },
                                @{ code = 'PowerState/running'; displayStatus = 'VM running' }
                            )
                            vmAgent = @{ vmAgentVersion = '2.7.41491.1124'; statuses = @(@{ displayStatus = 'Ready' }) }
                        }
                    }
                }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/rise-avd-(?<which>first|settle)(?<attempt>[0-9]*)$') {
                $vm = $Matches['vm']
                $which = $Matches['which']
                $attemptText = $Matches['attempt']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                if ($method -eq 'put') {
                    $fake.Events.Add("${which}-put:$vm")
                    if ($which -eq 'first') {
                        $item.FirstScript = [string] $body.properties.source.script
                        $item.FirstPolls = 0
                    }
                    else {
                        $item.SettlePuts++
                        $item.SettlePolls = 0
                        $item.SettleParameters = $body.properties.parameters
                    }
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("${which}-delete:$vm")
                    return
                }
                if ($which -eq 'settle') {
                    $item.SettlePolls++
                    if ($item.SettlePolls -lt 2) {
                        & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                        return
                    }
                    $failing = ($vm -in @($fake.Scenario.SettleFailsFirst) -and $item.SettlePuts -le 1) -or ($vm -in @($fake.Scenario.SettleNever))
                    if ($failing) {
                        # The handler starts the script with -File and PowerShell refuses: no output at all, an error on the error stream.
                        $errorText = "Script_rise-avd-settle${attemptText}_0.ps1 : Cannot dot-source this command because it was defined in a different language mode " +
                            "(id 00000000-0000-0000-0000-000000000777, " + ('ops' + '@' + 'example.test') + ", $script:Token) at " + ('C:\Us' + 'ers\someone\script0.ps1')
                        & $send @{ properties = @{ instanceView = @{
                            executionState = 'Failed'; exitCode = 1; output = ''; error = $errorText
                            executionMessage = 'RunCommand script execution completed'; startTime = '2026-12-25T23:53:40Z'; endTime = '2026-12-25T23:53:41Z'
                        } } }
                        return
                    }
                    $proofFacts = if ($vm -in @($fake.Scenario.NoGate)) {
                        "rise.gate=no`nrise.proof=skipped`nrise.proofwait=1`nrise.proofat=75`n"
                    }
                    elseif ($vm -in @($fake.Scenario.GateRefuses)) {
                        "rise.gate=yes`nrise.proof=pending`nrise.proofwait=600`nrise.proofat=672`nrise.proofstate=running`nrise.tlsamples=30`nrise.tlchanges=1`nrise.tla=72-F-ok---R`n"
                    }
                    else {
                        "rise.gate=yes`nrise.proof=proven`nrise.proofwait=214`nrise.proofat=285`nrise.proofstate=blocked`nrise.proofafter=49`nrise.proofrepair=service-restart`n" +
                        "rise.tlsamples=22`nrise.tlchanges=3`nrise.tla=71-F-ok---R`nrise.tlb=128-C-dot-ok-R`nrise.tlc=236-F-ok---R`n"
                    }
                    & $send @{ properties = @{ instanceView = @{
                        executionState = 'Succeeded'; exitCode = 0
                        output = "rise.langmode=FullLanguage`nrise.uptime=71`n$proofFacts" + "rise.result=ok`n"
                    } } }
                    return
                }
                $item.FirstPolls++
                if ($item.FirstPolls -lt 2 -or $vm -in @($fake.Scenario.FirstStartHangs)) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                if ($vm -in @($fake.Scenario.FirstStartFails)) {
                    & $send @{ properties = @{ instanceView = @{
                        executionState = 'Failed'; exitCode = 1
                        output = "rise.langmode=FullLanguage`nrise.firstboot=failed`nrise.firstseconds=95`nrise.firstpending=2`nrise.error=FirstStartNotDone`n"
                    } } }
                    return
                }
                & $send @{ properties = @{ instanceView = @{
                    executionState = 'Succeeded'; exitCode = 0
                    output = "rise.langmode=FullLanguage`nrise.firstboot=success`nrise.uptime=240`nrise.firstseconds=74`nrise.firstpending=2`nrise.result=ok`n"
                } } }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/(?<control>rise-avd-bodyp|rise-avd-bodys|rise-avd-tinym|rise-avd-policy)$') {
                $vm = $Matches['vm']
                $control = $Matches['control']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                if ($method -eq 'put') {
                    $fake.Events.Add("control-put:${control}:$vm")
                    $item.ControlPolls[$control] = 0
                    $item.ControlBodies[$control] = $body.properties
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("control-delete:${control}:$vm")
                    return
                }
                $item.ControlPolls[$control]++
                if ($item.ControlPolls[$control] -lt 2) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                $stored = $item.ControlBodies[$control]
                $protectedList = @()
                if ($null -ne $stored -and $null -ne $stored.PSObject.Properties['protectedParameters']) {
                    $protectedList = @($stored.protectedParameters)
                }
                $plainList = @()
                if ($null -ne $stored -and $null -ne $stored.PSObject.Properties['parameters']) {
                    $plainList = @($stored.parameters)
                }
                if ($control -in @($fake.Scenario.RefuseControls) -or ($vm -in @($fake.Scenario.RefuseProtected) -and $protectedList.Count -gt 0)) {
                    & $send @{ properties = @{ instanceView = @{
                        executionState = 'Failed'; exitCode = 1; output = ''
                        error = "Script_${control}_0.ps1 : Cannot dot-source this command because it was defined in a different language mode."
                        executionMessage = 'RunCommand script execution completed'; startTime = '2026-12-25T23:53:40Z'; endTime = '2026-12-25T23:53:41Z'
                    } } }
                    return
                }
                $given = @(@($protectedList) + @($plainList) | Where-Object { $null -ne $_ -and $_.name -in @('Secret', 'RegistrationToken') })
                $lengthFact = $(if ($given.Count -gt 0) { "rise.secretlen=$(([string] $given[0].value).Length)`n" } else { '' })
                $output = switch ($control) {
                    'rise-avd-policy' {
                        "rise.langmode=FullLanguage`nrise.syspol=None`nrise.selfpol=None`nrise.tinypol=None`nrise.files=3`nrise.spa=policy-9120-None`nrise.spb=join-8123-Enforce`nrise.spc=settle1-6104-None`n" +
                        "rise.cia=0`nrise.cib=0`nrise.cic=2`nrise.ala=0`nrise.alb=0`nrise.alc=0`nrise.ald=0`nrise.evnames=join.2`n"
                    }
                    { $_ -in @('rise-avd-bodyp', 'rise-avd-bodys') } { "rise.ctlbody=started`n$lengthFact" }
                    default { "rise.ctl=started`nrise.langmode=FullLanguage`n$lengthFact" }
                }
                & $send @{ properties = @{ instanceView = @{ executionState = 'Succeeded'; exitCode = 0; output = $output } } }
                return
            }
            if ($path -match '^(?<vmid>.+/virtualMachines/(?<vm>[^/]+))/runCommands/rise-avd-join(?<retry>-[b-f])?$') {
                $vm = $Matches['vm']
                $item = Get-AvdFakeVm -Name $vm
                $item.VmId = $Matches['vmid']
                $attemptIndex = $(if ($Matches['retry']) { [int] [char] $Matches['retry'].Substring(1, 1) - 96 } else { 1 })
                if ($method -eq 'put') {
                    $fake.Events.Add("rc-put:$vm")
                    Write-Host 'FAKE runcommand-put'
                    $item.AgentScript = [string] $body.properties.source.script
                    $item.AgentBody = $body.properties
                    $item.AgentPuts++
                    $item.RcPolls = 0
                    & $send @{ properties = @{ provisioningState = 'Succeeded' } }
                    return
                }
                if ($method -eq 'delete') {
                    $fake.Events.Add("rc-delete:$vm")
                    $fake.Deleted.Add("runCommand/$vm")
                    return
                }
                $item.RcPolls++
                if ($item.RcPolls -lt 2 -or $vm -in @($fake.Scenario.AgentHangs)) {
                    & $send @{ properties = @{ instanceView = @{ executionState = 'Running' } } }
                    return
                }
                if ($vm -in @($fake.Scenario.RegisterFailsAlways) -or ($vm -in @($fake.Scenario.RegisterFailsFirst) -and $attemptIndex -le 1) -or
                    ($fake.Scenario.RegisterRefusals.ContainsKey($vm) -and $attemptIndex -le $fake.Scenario.RegisterRefusals[$vm]) -or
                    ($vm -in @($fake.Scenario.RefuseProtected) -and $null -ne $item.AgentBody -and $null -ne $item.AgentBody.PSObject.Properties['protectedParameters'])) {
                    # The handler starts the script with -File and PowerShell refuses it: no fact at all, and a message on the error
                    # stream that holds the token and a mail address (the proof must mask both).
                    $errorText = "Script_rise-avd-join_0.ps1 : Cannot dot-source this command because it was defined in a different language mode. Value $script:Token for " + ('ops' + '@' + 'example.test')
                    & $send @{ properties = @{ instanceView = @{
                        executionState = 'Failed'; exitCode = 1; output = ''; error = $errorText
                        executionMessage = 'Script execution failed'; startTime = '2026-12-25T23:53:40Z'; endTime = '2026-12-25T23:54:02Z'
                    } } }
                    return
                }
                # The VM echoes the token on purpose: the proof must never print the raw output.
                $installerExit = if ($vm -in @($fake.Scenario.RebootHosts)) { '3010' } else { '0' }
                $facts = "Enable succeeded:`n$script:Token`n" +
                    "rise.auditset=on`nrise.aadjoined=YES`nrise.firstboot=success`nrise.signatureagent=valid`nrise.signaturebootloader=valid`n" +
                    "rise.agentexit=0`nrise.bootloaderexit=$installerExit`nrise.result=ok`n"
                $viaImage = $item.AgentScript -like '*register-host.ps1*'
                if ($viaImage) {
                    $languageMode = if ($vm -in @($fake.Scenario.ConstrainedHosts)) { 'ConstrainedLanguage' } else { 'FullLanguage' }
                    $facts = "Enable succeeded:`n$script:Token`n" +
                        "rise.langmode=$languageMode`nrise.auditset=on`nrise.firstboot=success`nrise.aadjoined=YES`nrise.signatureagent=valid`nrise.signaturebootloader=valid`n" +
                        "rise.regexit=0`nrise.result=ok`n"
                    $facts = $facts + $(if ($vm -in @($fake.Scenario.NoGate)) {
                        "rise.vendor=no`nrise.regate=no`nrise.regseconds=61`n"
                    }
                    else {
                        "rise.vendor=yes`nrise.regate=yes`nrise.regseconds=118`nrise.enfstate=blocked`nrise.enfafter=52`n"
                    })
                }
                if ($vm -in @($fake.Scenario.AuditFails)) {
                    $facts = $facts.Replace('rise.auditset=on', 'rise.auditset=failed')
                }
                $execution = 'Succeeded'
                $exit = 0
                if ($vm -in @($fake.Scenario.AgentFails)) {
                    $execution = 'Failed'
                    $exit = 1
                    $facts = if ($viaImage) {
                        "rise.aadjoined=YES`nrise.regexit=1`nrise.reason=FOUT-registration-not-confirmed`nrise.error=RegisterHostFailed`n"
                    }
                    else {
                        "rise.aadjoined=YES`nrise.agentexit=1603`nrise.error=AgentInstallFailed`n"
                    }
                }
                if ($viaImage -and $vm -in @($fake.Scenario.GateRefuses)) {
                    $execution = 'Failed'
                    $exit = 1
                    $facts = "rise.aadjoined=YES`nrise.regate=yes`nrise.regseconds=602`nrise.regexit=3`nrise.enfstate=running`n" +
                        "rise.reason=FOUT-applocker-proof-pending-de-kanarie-bij-het-opstarten-h`nrise.error=RegisterHostFailed`n"
                }
                if ($vm -in @($fake.Scenario.NotJoined)) {
                    $execution = 'Failed'
                    $exit = 1
                    $facts = "rise.aadjoined=NO`nrise.error=NotJoined`n"
                }
                $item.RcDone = ($execution -eq 'Succeeded')
                & $send @{ properties = @{ instanceView = @{ executionState = $execution; exitCode = $exit; output = $facts } } }
                return
            }
            if ($path -match '/hostPools/(?<pool>[^/]+)/sessionHosts$' -and $method -eq 'get') {
                $fake.Events.Add('session-list')
                $value = @()
                foreach ($entry in @($fake.Vms.GetEnumerator())) {
                    $item = $entry.Value
                    if (-not $item.RcDone) {
                        continue
                    }
                    $item.Listings++
                    $vm = [string] $entry.Key
                    $computer = Get-ProofComputerName -RunTag $script:RunTag -VmName $vm
                    $status = if ($item.Listings -ge 2) { 'Available' } else { 'Unavailable' }
                    $checks = @(
                        @{ healthCheckName = 'DomainJoinedCheck'; healthCheckResult = 'HealthCheckSucceeded' },
                        @{ healthCheckName = 'UrlsAccessibleCheck'; healthCheckResult = 'HealthCheckSucceeded' }
                    )
                    if ($vm -in @($fake.Scenario.NeverAvailable)) {
                        $status = 'Unavailable'
                        $checks = @(@{ healthCheckName = 'UrlsAccessibleCheck'; healthCheckResult = 'HealthCheckFailed' })
                    }
                    # The AVD service lists the check of the URLs late, or never, for a host that has not been restarted yet.
                    if ($null -eq $item.Restarted -and
                        ($vm -in @($fake.Scenario.UrlsCheckUnlisted) -or ($vm -in @($fake.Scenario.UrlsCheckLate) -and $item.Listings -lt 5))) {
                        $checks = @(@{ healthCheckName = 'DomainJoinedCheck'; healthCheckResult = 'HealthCheckSucceeded' })
                    }
                    # A host that is registered and then gets a failed check before the restart: the gate can never settle.
                    if ($null -eq $item.Restarted -and $item.Listings -ge 3 -and $vm -in @($fake.Scenario.GateBlocked)) {
                        $status = 'NeedsAssistance'
                        $checks = @(@{ healthCheckName = 'UrlsAccessibleCheck'; healthCheckResult = 'HealthCheckFailed' })
                    }
                    $heartbeat = [datetime]::UtcNow
                    if ($null -ne $item.Restarted) {
                        $item.ListsAfterRestart++
                        $healed = ($vm -in @($fake.Scenario.RecoverAfterService) -and $item.ServiceFixed) -or
                            ($vm -in @($fake.Scenario.RecoverAfterVm) -and $item.RestartCount -ge 2)
                        if ($vm -in @($fake.Scenario.StaleCheck) -and -not $healed) {
                            # A heartbeat from after the boot, but a failed check that dates from just before it and is not refreshed.
                            $heartbeat = $item.Restarted.AddSeconds(29)
                            $status = 'NeedsAssistance'
                            $checks = @(@{
                                healthCheckName = 'UrlsAccessibleCheck'
                                healthCheckResult = 'HealthCheckFailed'
                                additionalFailureDetails = @{
                                    errorCode = 1223
                                    message = 'The operation was canceled.'
                                    lastHealthCheckDateTime = $item.Restarted.AddSeconds(-9).ToString('o')
                                }
                            })
                        }
                        elseif (-not $healed -and ($vm -in @($fake.Scenario.NoNewHeartbeat) -or $item.ListsAfterRestart -lt 2)) {
                            $heartbeat = $item.Restarted.AddSeconds(-30)
                            $status = 'Available'
                        }
                        elseif ($healed) {
                            # The fake rounds a heartbeat down to whole seconds: a heartbeat of "now" would look older than a moment a few milliseconds ago.
                            $heartbeat = [datetime]::UtcNow.AddSeconds(2)
                        }
                        if ($vm -in @($fake.Scenario.ChecksFailAfterRestart)) {
                            $checks = @(@{
                                healthCheckName = 'UrlsAccessibleCheck'
                                healthCheckResult = 'HealthCheckFailed'
                                additionalFailureDetails = @{
                                    errorCode = 12007
                                    message = 'Cannot reach https://RDGateway-g-eu-r0.wvd.microsoft.com and gcs.prod.monitoring.core.windows.net:443 for contoso.onmicrosoft.com on C:\secret\x or rise-vm-01.'
                                    lastHealthCheckDateTime = $item.Restarted.AddSeconds(40).ToString('o')
                                }
                            })
                        }
                    }
                    $value += @{
                        id = "$path/$computer"
                        name = "$($Matches['pool'])/$computer"
                        properties = @{
                            resourceId = $item.VmId
                            status = $status
                            lastHeartBeat = $heartbeat.ToString('o')
                            statusTimestamp = $heartbeat.AddSeconds(2).ToString('o')
                            allowNewSession = $item.AllowNewSession
                            agentVersion = '1.0.9999.1200'
                            updateState = 'Succeeded'
                            sessionHostHealthCheckResults = $checks
                        }
                    }
                }
                if ($fake.Scenario.ExtraSessionHost) {
                    $value += @{
                        id = "$path/rp999999-99"
                        name = "$($Matches['pool'])/rp999999-99"
                        properties = @{
                            resourceId = "/subscriptions/$script:Subscription/resourceGroups/rg-x/providers/Microsoft.Compute/virtualMachines/een-andere-vm"
                            status = 'Available'
                            lastHeartBeat = [datetime]::UtcNow.ToString('o')
                            allowNewSession = $true
                            sessionHostHealthCheckResults = @()
                        }
                    }
                }
                & $send @{ value = $value }
                return
            }
            if ($path -match '/sessionHosts/(?<computer>[^/]+)$') {
                $computer = $Matches['computer']
                $owner = @($fake.Vms.Keys | Where-Object {
                    (Get-ProofComputerName -RunTag $script:RunTag -VmName ([string] $_)) -eq $computer
                })[0]
                $item = Get-AvdFakeVm -Name ([string] $owner)
                if ($method -eq 'patch') {
                    $fake.Events.Add("drain:$owner")
                    $item.AllowNewSession = [bool] $body.properties.allowNewSession
                    & $send @{ properties = @{ allowNewSession = $item.AllowNewSession } }
                    return
                }
                & $send @{ properties = @{ allowNewSession = $item.AllowNewSession } }
                return
            }
        }
    }
    $global:LASTEXITCODE = 1
    "Fake az: onbekende opdracht '$prefix'."
}

function New-AvdTestVm {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [string] $Region,

        [Parameter(Mandatory)]
        [string] $Size,

        [string] $Controller = 'SCSI'
    )

    return [pscustomobject]@{
        Name = $Name
        Region = $Region
        Zone = '1'
        VmSize = $Size
        ResourceGroup = "rg-riseproof-$script:RunTag-$Region"
        DiskController = $Controller
        Status = 'geslaagd'
    }
}

function Invoke-AvdFakeRun {
    param(
        [int] $Hosts = 3,

        [hashtable] $Scenario = @{},

        [string] $AvdRegion = 'northeurope',

        [double] $DeadlineMinutes = 30,

        [string] $RiseProfileId = '',

        [string] $AgentInstall = 'script',

        [ValidateSet('healthy', 'none')]
        [string] $RestartGate = 'healthy',

        [double] $BudgetScale = 0.002,

        [switch] $CollectCiSigners,

        [string] $CiScope = 'platform',

        [int] $CiSoakMinutes = 0,

        [string] $CiExportDirectory = '',

        [string] $CiExportKey = ''
    )

    Reset-AvdFake
    foreach ($key in $Scenario.Keys) {
        $global:AVD_FAKE.Scenario[$key] = $Scenario[$key]
    }
    $vms = @(
        (New-AvdTestVm -Name 'riseproof-01' -Region 'northeurope' -Size 'Standard_D4s_v5'),
        (New-AvdTestVm -Name 'riseproof-02' -Region 'uksouth' -Size 'Standard_D4as_v6' -Controller 'NVMe'),
        (New-AvdTestVm -Name 'riseproof-03' -Region 'northeurope' -Size 'Standard_D4as_v5'),
        (New-AvdTestVm -Name 'riseproof-04' -Region 'germanywestcentral' -Size 'Standard_D4s_v5')
    )
    $networks = @(Get-ProofLayout `
        -Regions @('northeurope', 'uksouth', 'germanywestcentral') `
        -SubscriptionId $script:Subscription `
        -RunTag $script:RunTag)
    $groups = [System.Collections.Generic.List[string]]::new()
    $everything = @(Invoke-ProofAvd `
        -ReadyVms $vms `
        -Networks $networks `
        -SubscriptionId $script:Subscription `
        -RunTag $script:RunTag `
        -AvdRegion $AvdRegion `
        -AllowedLocations @('northeurope', 'uksouth', 'germanywestcentral') `
        -HostCount $Hosts `
        -Tags (Get-ProofTags -RunTag $script:RunTag -DeleteAfter '2027-01-01') `
        -ProofDirectory $script:ProofDirectory `
        -DeadlineUtc ([datetime]::UtcNow.AddMinutes($DeadlineMinutes)) `
        -GroupsToDelete $groups `
        -PollSeconds 0 `
        -BudgetScale $BudgetScale `
        -RiseProfileId $RiseProfileId `
        -AgentInstall $AgentInstall `
        -RestartGate $RestartGate `
        -CollectCiSigners:$CollectCiSigners `
        -CiScope $CiScope `
        -CiSoakMinutes $CiSoakMinutes `
        -CiExportDirectory $CiExportDirectory `
        -CiExportKey $CiExportKey *>&1)
    $isState = { $null -ne $_.PSObject.Properties['Verdict'] -and $null -ne $_.PSObject.Properties['Hosts'] }
    $state = @($everything | Where-Object $isState)[0]
    $log = @(
        $everything | Where-Object { -not (& $isState) } | ForEach-Object { [string] $_ }
    )
    Remove-RiseJsonArgumentFiles
    return [pscustomobject]@{ State = $state; Log = $log; Groups = @($groups) }
}

try {
Invoke-RiseTest -Name 'AVD: de maskeeropdracht escapet %, regeleinden en laat de rest staan' -Action {
    Assert-Equal '::add-mask::abc' (Get-ProofMaskCommand -Value 'abc') 'gewone tekst blijft gelijk'
    Assert-Equal '::add-mask::a%25b%250Dc' (Get-ProofMaskCommand -Value 'a%b%0Dc') `
        'een % wordt %25, ook als er tekst volgt die op een code lijkt: de runner decodeert anders een ander geheim'
    Assert-Equal '::add-mask::a%0Db%0Ac' (Get-ProofMaskCommand -Value "a`rb`nc") 'CR en LF worden geescaped'
    foreach ($index in 1..200) {
        $generated = New-ProofPassword
        $command = Get-ProofMaskCommand -Value $generated
        $decoded = $command.Substring('::add-mask::'.Length).Replace('%0D', "`r").Replace('%0A', "`n").Replace('%25', '%')
        Assert-Equal $generated $decoded 'wat de runner decodeert is precies het wachtwoord'
    }
}

Invoke-RiseTest -Name 'AVD: een computernaam draagt de run, past in 15 tekens en komt alleen in de parameters als erom gevraagd wordt' -Action {
    Assert-Equal 'rp616492-03' (Get-ProofComputerName -RunTag $script:RunTag -VmName 'riseproof-03') 'zes cijfers van de run en het nummer'
    Assert-Equal 'rp12-01' (Get-ProofComputerName -RunTag 'r12a1' -VmName 'riseproof-01') 'een korte run-id wordt niet aangevuld'
    foreach ($bad in @(@('x1a1', 'riseproof-01'), @('r1a1', 'andere-naam'), @('r1a1', 'riseproof-1'))) {
        $refused = $false
        try { [void] (Get-ProofComputerName -RunTag $bad[0] -VmName $bad[1]) } catch { $refused = $true }
        Assert-True -Condition $refused -Message 'een naam of run-tag met een andere vorm wordt geweigerd'
    }
    $vm = [pscustomobject]@{
        Name = 'riseproof-01'; Region = 'northeurope'; Zone = '1'; VmSize = 'Standard_D4s_v5'
        SubnetId = '/x'; Image = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'; DiskController = 'SCSI'
    }
    $tags = Get-ProofTags -RunTag $script:RunTag -DeleteAfter '2027-01-01'
    $plain = New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags | ConvertFrom-Json
    Assert-True -Condition ($null -eq $plain.parameters.PSObject.Properties['computerName'] -and
        $null -eq $plain.parameters.PSObject.Properties['systemAssignedIdentity']) `
        -Message 'zonder AVD verandert de aanvraag niet'
    $avd = New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags -ComputerName 'rp616492-01' -SystemAssignedIdentity | ConvertFrom-Json
    Assert-Equal 'rp616492-01' $avd.parameters.computerName.value 'de computernaam gaat mee'
    Assert-Equal $true $avd.parameters.systemAssignedIdentity.value 'de identiteit gaat mee'
    $refused = $false
    try { [void] (New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags -ComputerName ('a' * 16)) } catch { $refused = $true }
    Assert-True -Condition $refused -Message 'een computernaam van 16 tekens wordt geweigerd'
}

Invoke-RiseTest -Name 'AVD: de hostkeuze dekt eerst regio''s, dan maten, en is deterministisch' -Action {
    $vms = @(
        (New-AvdTestVm -Name 'riseproof-01' -Region 'northeurope' -Size 'Standard_D4s_v5'),
        (New-AvdTestVm -Name 'riseproof-02' -Region 'uksouth' -Size 'Standard_D4as_v6'),
        (New-AvdTestVm -Name 'riseproof-03' -Region 'northeurope' -Size 'Standard_D4as_v5'),
        (New-AvdTestVm -Name 'riseproof-04' -Region 'germanywestcentral' -Size 'Standard_D4s_v5'),
        (New-AvdTestVm -Name 'riseproof-05' -Region 'northeurope' -Size 'Standard_D4s_v5')
    )
    $three = @(Select-ProofAvdHosts -Vms $vms -Count 3)
    Assert-Equal 'riseproof-02,riseproof-03,riseproof-04' (($three | ForEach-Object { $_.Name }) -join ',') `
        'drie hosts in drie regio''s'
    $four = @(Select-ProofAvdHosts -Vms $vms -Count 4)
    Assert-Equal 'riseproof-01,riseproof-02,riseproof-03,riseproof-04' (($four | ForEach-Object { $_.Name }) -join ',') `
        'de vierde host brengt een nieuwe maat in een regio die er al is'
    $all = @(Select-ProofAvdHosts -Vms $vms -Count 6)
    Assert-Equal 5 $all.Count 'er zijn er maar vijf'
    Assert-Equal (($three | ForEach-Object { $_.Name }) -join ',') (
        (Select-ProofAvdHosts -Vms @($vms[4], $vms[2], $vms[0], $vms[3], $vms[1]) -Count 3 | ForEach-Object { $_.Name }) -join ','
    ) 'de volgorde van de invoer doet er niet toe'
    Assert-Equal 0 @(Select-ProofAvdHosts -Vms @() -Count 3).Count 'zonder VM''s geen hosts'
}

Invoke-RiseTest -Name 'AVD: de AVD-regio komt van een mens en wordt gecontroleerd tegen de provider en het beleid; de provider wordt zo nodig geregistreerd' -Action {
    $locations = @('northeurope', 'uksouth')
    $allowed = @('northeurope', 'uksouth', 'germanywestcentral')
    Assert-Equal 'northeurope' (Assert-ProofAvdRegion -Region ' NorthEurope ' -ProviderLocations $locations -AllowedLocations $allowed) 'netjes genormaliseerd'
    foreach ($case in @(
        @{ Region = ''; Why = 'leeg' },
        @{ Region = 'north europe'; Why = 'spatie' },
        @{ Region = 'germanywestcentral'; Why = 'geen AVD-objecten in die regio' },
        @{ Region = 'uksouth'; Why = 'beleid'; Allowed = @('northeurope') }
    )) {
        $thrown = $null
        $useAllowed = if ($case.ContainsKey('Allowed')) { $case.Allowed } else { $allowed }
        try { [void] (Assert-ProofAvdRegion -Region $case.Region -ProviderLocations $locations -AllowedLocations $useAllowed) }
        catch { $thrown = $_.Exception.Message }
        Assert-True -Condition ($null -ne $thrown) -Message "geweigerd: $($case.Why)"
        Assert-True -Condition ($case.Region -eq '' -or $thrown -notlike "*$($case.Region)*") `
            -Message 'de melding herhaalt de invoer niet'
    }
    Reset-AvdFake
    $found = @(Get-ProofAvdProviderLocations -SubscriptionId $script:Subscription)
    Assert-Equal 'northeurope,uksouth,westeurope' ($found -join ',') 'regionamen zonder spaties en in kleine letters'
    Assert-Equal 0 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'provider-register' }).Count 'een geregistreerde provider wordt niet opnieuw geregistreerd'
    Reset-AvdFake
    $global:AVD_FAKE.Scenario.ProviderState = 'NotRegistered'
    [void] (Get-ProofAvdProviderLocations -SubscriptionId $script:Subscription)
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'provider-register' }).Count 'een niet geregistreerde provider wordt geregistreerd'
}

Invoke-RiseTest -Name 'AVD: de sjablonen maken een host pool zonder token, een NAT-gateway zonder inkomend verkeer en een VM met identiteit op verzoek' -Action {
    $avdText = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'avd.template.json'))
    $avd = $avdText | ConvertFrom-Json
    $types = @($avd.resources | ForEach-Object { $_.type })
    Assert-Equal 'Microsoft.DesktopVirtualization/hostPools,Microsoft.DesktopVirtualization/applicationGroups,Microsoft.DesktopVirtualization/workspaces' ($types -join ',') `
        'host pool, application group, workspace'
    Assert-True -Condition ($avdText -notmatch '(?i)registrationInfo|registrationToken|"token"') `
        -Message 'het sjabloon bevat geen registratietoken: dat komt uit een aanvraag en blijft in het geheugen'
    $pool = $avd.resources[0]
    Assert-Equal (Get-ProofAvdApiVersion) $pool.apiVersion 'de API-versie van het sjabloon is die van de proef'
    Assert-Equal 'Pooled' $pool.properties.hostPoolType 'gedeelde pool'
    Assert-Equal 1 ([int] $pool.properties.maxSessionLimit) 'een sessie per host'
    Assert-True -Condition ($pool.properties.customRdpProperty -like '*enablerdsaadauth:i:1*' -and
        $pool.properties.customRdpProperty -like '*targetisaadjoined:i:1*') -Message 'RDP-eigenschappen voor Entra-hosts'
    Assert-Equal 'Desktop' $avd.resources[1].properties.applicationGroupType 'een desktop application group'
    Assert-Equal 1 @($avd.resources[2].properties.applicationGroupReferences).Count 'de workspace verwijst naar de application group'

    $egressText = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'egress.template.json'))
    $egress = $egressText | ConvertFrom-Json
    Assert-Equal 'Microsoft.Network/publicIPAddresses,Microsoft.Network/natGateways,Microsoft.Network/virtualNetworks/subnets' (
        @($egress.resources | ForEach-Object { $_.type }) -join ',') 'adres, gateway, subnet'
    Assert-Equal 'Standard' $egress.resources[0].sku.name 'een Standard-adres'
    $subnet = $egress.resources[2]
    Assert-True -Condition ($null -ne $subnet.properties.natGateway -and $null -ne $subnet.properties.networkSecurityGroup) `
        -Message 'het subnet houdt zijn NSG en krijgt de NAT-gateway'
    Assert-True -Condition ($egressText -notmatch '(?i)loadBalancer|inboundNat|securityRules') `
        -Message 'geen inkomend pad in het sjabloon'

    $vm = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'vm.template.json')) | ConvertFrom-Json
    Assert-Equal $false $vm.parameters.systemAssignedIdentity.defaultValue 'zonder verzoek geen identiteit'
    Assert-Equal "[if(parameters('systemAssignedIdentity'), createObject('type', 'SystemAssigned'), json('null'))]" `
        ($vm.resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' }).identity 'de identiteit volgt de parameter'
}

Invoke-RiseTest -Name 'AVD: alleen de feiten van het gastscript tellen; de rest van de uitvoer wordt nooit gebruikt' -Action {
    $text = "Enable succeeded:`n$script:Token`nrise.aadjoined=YES`nrise.agentexit=0`n  rise.result=ok  `nrise.error=with space`nrise.bad=" + ('x' * 100) + "`nrise.UPPER=1`nzzz rise.fake=1"
    $facts = ConvertFrom-ProofAvdFacts -Output $text
    Assert-Equal 'YES' $facts['aadjoined'] 'een geldige regel'
    Assert-Equal 'ok' $facts['result'] 'spaties om de regel zijn toegestaan'
    Assert-Equal 3 @($facts.Keys).Count 'alleen de drie geldige regels'
    Assert-True -Condition (-not $facts.ContainsKey('error') -and -not $facts.ContainsKey('bad') -and -not $facts.ContainsKey('fake')) `
        -Message 'een waarde met spaties, een te lange waarde of tekst voor de regel telt niet'
    Assert-Equal 0 (ConvertFrom-ProofAvdFacts -Output $null).Count 'geen uitvoer geeft geen feiten'
}

Invoke-RiseTest -Name 'AVD: session hosts worden gekoppeld op resource-ID of computernaam en geven status, mislukte controles en hartslag' -Action {
    $vmId = "/subscriptions/$script:Subscription/resourceGroups/rg-x/providers/Microsoft.Compute/virtualMachines/riseproof-01"
    $hosts = @(
        [pscustomobject]@{ ComputerName = 'rp616492-01'; VmId = $vmId },
        [pscustomobject]@{ ComputerName = 'rp616492-02'; VmId = "$vmId-niet-aanwezig" },
        [pscustomobject]@{ ComputerName = 'rp616492-03'; VmId = "$vmId-ook-niet" }
    )
    $sessionHosts = @(
        [pscustomobject]@{
            id = '/x/1'; name = 'pool/andere-naam.contoso.com'
            properties = [pscustomobject]@{
                resourceId = $vmId.ToUpperInvariant(); status = 'NeedsAssistance'; allowNewSession = $true
                lastHeartBeat = '2026-12-24T20:00:00.0000000Z'
                agentVersion = '1.0.9999.1200'; updateState = 'Succeeded'
                sessionHostHealthCheckResults = @(
                    [pscustomobject]@{ healthCheckName = 'DomainJoinedCheck'; healthCheckResult = 'HealthCheckSucceeded' },
                    [pscustomobject]@{
                        healthCheckName = 'UrlsAccessibleCheck'; healthCheckResult = 'HealthCheckFailed'
                        additionalFailureDetails = [pscustomobject]@{
                            errorCode = -2147012889
                            message = 'Not reachable: https://RDGateway-g-eu-r0.wvd.microsoft.com:443, gcs.prod.monitoring.core.windows.net, a.b.contoso.onmicrosoft.com, rise-vm-01, 10.1.2.3, 1.0.9999.1200 and a.microsoft.com.evil.example'
                            lastHealthCheckDateTime = '2026-12-24T20:01:30.0000000Z'
                        }
                    },
                    [pscustomobject]@{ healthCheckName = 'Naam met spaties/en tekens'; healthCheckResult = 'HealthCheckFailed' }
                )
            }
        },
        [pscustomobject]@{
            id = '/x/2'; name = 'pool/rp616492-02.contoso.com'
            properties = [pscustomobject]@{ status = 'Ongeldig/ding'; lastHeartBeat = 'geen datum'; agentVersion = 'x;rm -rf'; updateState = 'Een ding' }
        }
    )
    $states = @(Get-ProofAvdHostStates -SessionHosts $sessionHosts -Hosts $hosts)
    Assert-Equal 3 $states.Count 'een uitkomst per host'
    Assert-True -Condition ($states[0].Found -and $states[0].Status -eq 'NeedsAssistance') -Message 'gekoppeld op resource-ID, hoofdletters tellen niet'
    Assert-Equal 'UrlsAccessibleCheck' ($states[0].FailedChecks -join ',') 'alleen een veilige naam van een mislukte controle'
    Assert-Equal 'UrlsAccessibleCheck (code -2147012889): rdgateway-g-eu-r0.wvd.microsoft.com, gcs.prod.monitoring.core.windows.net' ($states[0].FailedDetails -join ';') `
        'van een mislukte controle gaan de code en alleen de adressen van Microsoft-diensten mee, geen tenant, geen VM-naam, geen IP-adres'
    Assert-Equal ([datetime]::SpecifyKind([datetime] '2026-12-24T20:01:30', 'Utc')) $states[0].FailedCheckedUtc 'het tijdstip van de laatste controle'
    Assert-True -Condition ($states[0].AgentVersion -eq '1.0.9999.1200' -and $states[0].UpdateState -eq 'Succeeded') -Message 'agentversie en updatestatus'
    Assert-True -Condition ($states[1].AgentVersion -eq '' -and $states[1].UpdateState -eq '' -and $null -eq $states[1].FailedCheckedUtc -and $states[1].FailedDetails.Count -eq 0) `
        -Message 'een vreemde versie of updatestatus wordt onschadelijk'
    Assert-Equal ([datetime]::SpecifyKind([datetime] '2026-12-24T20:00:00', 'Utc')) $states[0].Heartbeat 'de hartslag in UTC'
    Assert-Equal '/x/1' $states[0].Id 'het ID van de session host'
    Assert-True -Condition ($states[1].Found -and $states[1].Status -eq 'onbekend' -and $null -eq $states[1].Heartbeat) `
        -Message 'gekoppeld op computernaam; een vreemde status en een vreemde datum worden onschadelijk'
    Assert-Equal 'DomainJoinedCheck=ok,UrlsAccessibleCheck=fail' $states[0].Checks `
        'alle controles die de dienst opsomt, met hun uitkomst; een naam met vreemde tekens telt niet'
    Assert-True -Condition (-not $states[0].UrlsCheckOk -and -not $states[1].UrlsCheckOk -and -not $states[2].UrlsCheckOk -and $states[1].Checks -eq '') `
        -Message 'de controle van de URL''s is nergens geslaagd en een host zonder lijst heeft een lege lijst'
    Assert-True -Condition (-not $states[2].Found) -Message 'een host zonder session host is niet gevonden'
    Assert-Equal 0 @(Get-ProofAvdHostStates -SessionHosts @() -Hosts @()).Count 'niets in, niets uit'
}

Invoke-RiseTest -Name 'AVD: een host is klaar voor de herstart als hij Available is zonder mislukte controle en de controle van de URL''s geslaagd is, of als de minimumtijd voorbij is' -Action {
    $listed = [pscustomobject]@{ Found = $true; Status = 'Available'; FailedChecks = @(); UrlsCheckOk = $true }
    $unlisted = [pscustomobject]@{ Found = $true; Status = 'Available'; FailedChecks = @(); UrlsCheckOk = $false }
    $cases = @(
        @{ Why = 'Available, controle van de URL''s geslaagd'; State = $listed; Waited = 0; Expected = $true },
        @{ Why = 'Available, controle niet in de lijst, minimumtijd nog niet voorbij'; State = $unlisted; Waited = 149; Expected = $false },
        @{ Why = 'Available, controle niet in de lijst, minimumtijd voorbij'; State = $unlisted; Waited = 150; Expected = $true },
        @{ Why = 'NeedsAssistance wacht ook als de controle geslaagd is'; State = [pscustomobject]@{ Found = $true; Status = 'NeedsAssistance'; FailedChecks = @(); UrlsCheckOk = $true }; Waited = 999; Expected = $false },
        @{ Why = 'Available met een mislukte controle wacht ook na de minimumtijd'; State = [pscustomobject]@{ Found = $true; Status = 'Available'; FailedChecks = @('UrlsAccessibleCheck'); UrlsCheckOk = $false }; Waited = 999; Expected = $false },
        @{ Why = 'een host die niet in de lijst staat wacht'; State = [pscustomobject]@{ Found = $false; Status = '-'; FailedChecks = @(); UrlsCheckOk = $false }; Waited = 999; Expected = $false }
    )
    foreach ($case in $cases) {
        Assert-Equal $case.Expected (Test-ProofAvdRestartGateSettled -HostState $case.State -WaitedSeconds $case.Waited -MinimumSeconds 150) $case.Why
    }
    $sessionHosts = @(
        [pscustomobject]@{
            id = '/x/1'; name = 'pool/rp616492-01.contoso.com'
            properties = [pscustomobject]@{
                status = 'Available'
                sessionHostHealthCheckResults = @(
                    [pscustomobject]@{ healthCheckName = 'DomainJoinedCheck'; healthCheckResult = 'HealthCheckSucceeded' },
                    [pscustomobject]@{ healthCheckName = 'UrlsAccessibleCheck'; healthCheckResult = 'HealthCheckSucceeded' },
                    [pscustomobject]@{ healthCheckName = 'SxSStackListenerCheck'; healthCheckResult = 'Unknown' }
                )
            }
        }
    )
    $found = @(Get-ProofAvdHostStates -SessionHosts $sessionHosts -Hosts @([pscustomobject]@{ ComputerName = 'rp616492-01'; VmId = '/x/vm' }))[0]
    Assert-True -Condition ($found.UrlsCheckOk -and $found.Checks -eq 'DomainJoinedCheck=ok,UrlsAccessibleCheck=ok,SxSStackListenerCheck=unk') `
        -Message "een geslaagde controle van de URL's wordt herkend en elke controle staat met haar uitkomst in de lijst ($($found.Checks))"
}

Invoke-RiseTest -Name 'AVD: de herstartpoort wacht voor de herstart op de controle van de URL''s, laat een host die niet rustig wordt toch herstarten en kan uit' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RestartGate none
    $off = $run.State
    $without = [int] $global:AVD_FAKE.Vms['riseproof-03'].ListingsAtRestart[0]
    $offText = (Format-ProofAvdLines -Avd $off) -join "`n"
    Assert-True -Condition ($off.Passed -and $off.RestartGate -eq 'none' -and -not $off.Phases.Contains('wachten') -and
        @($off.Hosts | Where-Object { $null -ne $_.GateSeconds -or $_.Checks }).Count -eq 0) `
        -Message 'zonder poort: geen fase wachten en geen gegevens van de poort bij de hosts'
    Assert-True -Condition ($offText -match 'Herstartpoort uit' -and $offText -notmatch 'Wachten voor de herstart') -Message 'de samenvatting zegt dat de poort uit stond'

    $run = Invoke-AvdFakeRun -Hosts 3
    $with = [int] $global:AVD_FAKE.Vms['riseproof-03'].ListingsAtRestart[0]
    $onText = (Format-ProofAvdLines -Avd $run.State) -join "`n"
    Assert-True -Condition ($run.State.Passed -and $run.State.RestartGate -eq 'healthy') -Message 'met poort (de standaard) slaagt de keten'
    Assert-Equal ($without + 1) $with 'de poort kijkt een keer extra in de lijst van de AVD-dienst, en herstart dan, als de controle van de URL''s er al staat'
    Assert-True -Condition ($onText -match 'Herstartpoort aan' -and $onText -match 'Wachten voor de herstart' -and
        $onText -match "rp616492-03: [0-9.,]+ s, de controle van de URL's stond als geslaagd in de lijst; controles: DomainJoinedCheck=ok,UrlsAccessibleCheck=ok\.") `
        -Message "de samenvatting toont per host hoe lang de poort wachtte en welke controles de dienst opsomde ($onText)"

    # The check of the URLs shows up only at the fifth list: the restart must wait for it. A tenfold budget keeps the minimum wait out of reach.
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ UrlsCheckLate = @('riseproof-03') } -BudgetScale 0.02
    $late = [int] $global:AVD_FAKE.Vms['riseproof-03'].ListingsAtRestart[0]
    $lateHost = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($run.State.Passed -and $late -ge 5 -and $late -gt $with -and $lateHost.GateCheck -and $lateHost.Checks -eq 'DomainJoinedCheck=ok,UrlsAccessibleCheck=ok') `
        -Message "de herstart wacht tot de controle van de URL's in de lijst staat (lijsten: $late, zonder wachten $with)"

    # The service never lists the check: the minimum wait decides, and the restart goes ahead.
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ UrlsCheckUnlisted = @('riseproof-03') }
    $unlistedHost = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($run.State.Passed -and -not $unlistedHost.GateCheck -and $unlistedHost.Checks -eq 'DomainJoinedCheck=ok') `
        -Message 'een controle die de dienst nooit noemt, houdt de herstart niet tegen'
    Assert-True -Condition ($null -ne $unlistedHost.GateSeconds -or @($run.State.Notes | Where-Object { $_ -like '*geen rustige, gezonde staat*' }).Count -eq 1) `
        -Message 'de poort gaf een wachttijd (de minimumtijd) of een melding'

    # A host that gets a failed check before the restart never becomes calm: a note, and the restart goes ahead.
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ GateBlocked = @('riseproof-03') }
    $blocked = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    $blockedText = (Format-ProofAvdLines -Avd $run.State) -join "`n"
    Assert-True -Condition ($run.State.Passed -and $null -eq $blocked.GateSeconds -and $blocked.Checks -eq 'UrlsAccessibleCheck=fail' -and $blocked.Drained) `
        -Message 'een host zonder rustige staat wordt toch herstarten en kan daarna door de keten'
    Assert-Equal 1 @($run.State.Notes | Where-Object { $_ -like 'Bij rp616492-03 was er na het wachten voor de herstart geen rustige, gezonde staat*' }).Count 'en er is een melding'
    Assert-True -Condition ($blockedText -match 'rp616492-03: - s, geen rustige, gezonde staat bereikt: de herstart ging toch door; controles: UrlsAccessibleCheck=fail\.' -and
        $blockedText -match 'rp616492-02: [0-9.,]+ s, de controle van de URL''s stond als geslaagd in de lijst') `
        -Message 'de samenvatting zegt het per host'
}

Invoke-RiseTest -Name 'AVD: de hele keten slaagt, het token komt nooit in de uitvoer en de volgorde klopt' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ RebootHosts = @('riseproof-03') }
    $state = $run.State
    $fake = $global:AVD_FAKE
    Assert-True -Condition $state.Passed -Message "de keten slaagt ($($state.Verdict))"
    Assert-Equal 'riseproof-02,riseproof-03,riseproof-04' (($state.Hosts | ForEach-Object { $_.VmName }) -join ',') 'drie hosts in drie regio''s'
    foreach ($item in $state.Hosts) {
        $expectedLoader = if ($item.VmName -eq 'riseproof-03') { '3010' } else { '0' }
        Assert-True -Condition ($item.Drained -and $item.StatusAfterRestart -eq 'Available' -and $item.AadJoined -eq 'YES' -and
            $item.Registered -and $item.Extension -eq 'geslaagd' -and $item.AgentExit -eq '0' -and $item.BootLoaderExit -eq $expectedLoader -and
            $item.RunCommand -eq 'deleted') `
            -Message "$($item.VmName) doorliep de hele keten"
        Assert-True -Condition ($null -ne $item.RegisteredSeconds -and $null -ne $item.RestartSeconds) -Message 'de duren zijn gemeten'
        Assert-True -Condition ($null -ne $item.GateSeconds -and $item.GateCheck -and $item.Checks -eq 'DomainJoinedCheck=ok,UrlsAccessibleCheck=ok') `
            -Message "$($item.VmName): de herstartpoort zag de controle van de URL's als geslaagd en bewaarde de lijst van controles"
        Assert-Equal ($item.VmName -eq 'riseproof-03') $item.BootstrapRestart 'alleen de VM waarvan een installer om een herstart vroeg, kreeg er een vóór de registratie'
    }
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'restart:*' }).Count 'drie herstarts voor de proef en een na de installatie'
    Assert-True -Condition ($state.RestartGate -eq 'healthy' -and $state.Phases.Contains('wachten')) -Message 'de herstartpoort stond aan en heeft een eigen fase'
    Assert-Equal 'rp616492-02,rp616492-03,rp616492-04' ($state.LeftBehindDevices -join ',') 'de Entra-apparaten die achterblijven staan met naam in de uitkomst'
    Assert-Equal 0 @($state.PossibleDevices).Count 'geen apparaten waarvan de koppeling onzeker is'
    Assert-True -Condition ($state.Inventory.Checked -and $state.Inventory.SessionHosts -eq 3 -and $state.Inventory.NotOurs -eq 0 -and $state.Inventory.Unhealthy -eq 0) `
        -Message 'de eindcontrole van de pool: drie session hosts, allemaal van ons en gezond'
    Assert-True -Condition $state.TokenRevoked -Message 'het token is ingetrokken'
    Assert-Equal 'germanywestcentral,northeurope,uksouth' ($state.EgressRegions -join ',') 'een NAT-gateway per regio van een host'
    Assert-Equal 'rg-riseproof-r51655616492a1-avd' ($run.Groups -join ',') 'de AVD-groep staat in de lijst om op te ruimen'
    Assert-True -Condition ($fake.Groups.ContainsKey('rg-riseproof-r51655616492a1-avd') -and
        $fake.Groups['rg-riseproof-r51655616492a1-avd'].Tags['rise-purpose'] -eq 'proof-vm' -and
        $fake.Groups['rg-riseproof-r51655616492a1-avd'].Tags['rise-run'] -eq $script:RunTag) `
        -Message 'de AVD-groep draagt de tags waarmee de opruiming hem vindt'

    # No secret anywhere: not in the log, not in the result, not in any command line, not in the script.
    # The runner swallows the add-mask command itself; everything else is what a reader of the log sees.
    $logText = (@($run.Log | Where-Object { $_ -notlike '::add-mask::*' })) -join "`n"
    Assert-True -Condition ($logText -notlike "*$script:Token*") -Message 'het token staat niet in het log'
    Assert-True -Condition ((ConvertTo-Json -InputObject $state -Depth 8) -notlike "*$script:Token*") -Message 'het token staat niet in de uitkomst'
    Assert-True -Condition (($fake.Calls -join "`n") -notlike "*$script:Token*") -Message 'het token staat in geen enkele opdrachtregel'
    Assert-True -Condition ($logText -notmatch '(?i)registrationInfo|eyJ[A-Za-z0-9]|Enable succeeded|subscriptions/') `
        -Message 'geen ruwe uitvoer van Azure of van de VM en geen ID in het log'
    $runCommandBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-join' -and $_.Method -eq 'put' })
    Assert-Equal 3 $runCommandBodies.Count 'een run command voor de agent per host'
    $checkBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-check' -and $_.Method -eq 'put' })
    Assert-Equal 3 $checkBodies.Count 'een run command voor de meting per host'
    Assert-Equal 3 @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-lang' -and $_.Method -eq 'put' -and $_.Json -match 'clmthis' }).Count 'en een voor de meting van de taalmodus per host, onder een eigen naam (een run command dat net is verwijderd, wordt op de achtergrond verwijderd)'
    foreach ($bodyItem in $checkBodies) {
        Assert-True -Condition ($bodyItem.Json -notlike "*$script:Token*" -and $bodyItem.Json -notmatch 'protectedParameters|RegistrationToken') `
            -Message 'het run command van de meting heeft geen token en geen beschermde parameter'
    }
    foreach ($bodyItem in $runCommandBodies) {
        $json = $bodyItem.Json | ConvertFrom-Json
        Assert-Equal 'RegistrationToken' $json.properties.protectedParameters[0].name 'het token gaat als beschermde parameter'
        Assert-Equal $script:Token $json.properties.protectedParameters[0].value 'met de waarde van het token'
        Assert-True -Condition ($null -eq $json.properties.PSObject.Properties['parameters'] -and
            $json.properties.source.script -notlike "*$script:Token*") -Message 'niet als gewone parameter en niet in het script'
        Assert-True -Condition $json.properties.asyncExecution -Message 'asynchroon, zodat de hosts naast elkaar lopen'
    }
    foreach ($path in $fake.BodyPaths) {
        Assert-True -Condition (-not (Test-Path -LiteralPath $path.TrimStart('@'))) -Message 'een bestand met een body is na de aanroep weg'
    }

    # The mask is registered between the moment the token exists and the first use of it.
    $lines = @($run.Log)
    $retrieve = [Array]::IndexOf($lines, 'FAKE token-retrieve')
    $mask = [Array]::IndexOf($lines, "::add-mask::$script:Token")
    $first = [Array]::IndexOf($lines, 'FAKE runcommand-put')
    Assert-True -Condition ($retrieve -ge 0 -and $mask -gt $retrieve -and $first -gt $mask) `
        -Message 'het masker staat vóór het eerste gebruik van het token'

    Assert-Sequence -Commands @($fake.Events) -ExpectedInOrder @(
        'group-create:rg-riseproof-r51655616492a1-avd',
        'deployment:egress-',
        'deployment:avd-objects',
        'token-update',
        'token-retrieve',
        'ext-put:',
        'rc-put:',
        'rc-delete:',
        'restart:riseproof-03',
        'session-list',
        'token-delete',
        'session-list',
        'restart:',
        'check-put:',
        'check-delete:',
        'session-list',
        'drain:',
        'session-list'
    ) -Message 'groep, uitrol, token, extensie, agent, herstart na de installatie, registratie, intrekken, wachten op de gezonde staat, herstart, meting in de VM, hartslag, drain, eindcontrole'
    Assert-Equal 6 @($fake.Events | Where-Object { $_ -like 'check-put:*' }).Count 'een meting in de VM per host na de herstart, en een meting van de taalmodus per host na de eindcontrole'
    foreach ($item in $state.Hosts) {
        Assert-True -Condition ($item.Guest -is [hashtable] -and $item.Guest['bootloader'] -eq 'Running' -and $null -ne $item.BootUtc -and
            $null -ne $item.BootAfterRequestSeconds -and $item.BootUtc -ge $item.RestartStartedUtc.AddSeconds(-1)) `
            -Message "$($item.VmName): de VM meldt een starttijd van na het verzoek en draaiende services"
    }
    Assert-Equal 3 @($fake.Deleted | Where-Object { $_ -like 'runCommand/*' }).Count 'elk run command is verwijderd'
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'deployment:*' }).Count 'drie NAT-uitrollen en de AVD-objecten'
    Assert-True -Condition (@($fake.Calls | Where-Object { $_ -like 'rest --method post*restart*' }).Count -eq 0 -and
        @($fake.Calls | Where-Object { $_ -like 'vm restart --resource-group*' }).Count -eq 4) `
        -Message 'een herstart gaat met az vm restart, dat op de bewerking wacht, en niet met een POST die direct 202 antwoordt'
}

Invoke-RiseTest -Name 'AVD: een host die faalt, houdt de andere niet tegen en laat de reden zien zonder ruwe tekst' -Action {
    $cases = @(
        @{ Scenario = @{ ExtensionFails = @('riseproof-03') }; Vm = 'riseproof-03'; Failure = 'extensie: provisioningState Failed'; Joined = '-' },
        @{ Scenario = @{ NotJoined = @('riseproof-02') }; Vm = 'riseproof-02'; Failure = 'agent: NotJoined'; Joined = 'NO' },
        @{ Scenario = @{ AgentFails = @('riseproof-04') }; Vm = 'riseproof-04'; Failure = 'agent: AgentInstallFailed'; Joined = 'YES' },
        @{ Scenario = @{ NeverAvailable = @('riseproof-02') }; Vm = 'riseproof-02'; Failure = 'registratie: niet Available binnen de tijd'; Joined = 'YES' },
        @{ Scenario = @{ NoNewHeartbeat = @('riseproof-03') }; Vm = 'riseproof-03'; Failure = 'herstart: geen hartslag na het opstarten (de laatste was * s vóór het opstarten)'; Joined = 'YES' },
        @{ Scenario = @{ ChecksFailAfterRestart = @('riseproof-04') }; Vm = 'riseproof-04'; Failure = 'herstart: gezondheidscontrole mislukt: UrlsAccessibleCheck (code 12007): rdgateway-g-eu-r0.wvd.microsoft.com, gcs.prod.monitoring.core.windows.net (laatst gecontroleerd 4[01] s na het opstarten)'; Joined = 'YES' },
        @{ Scenario = @{ NoRebootHosts = @('riseproof-02') }; Vm = 'riseproof-02'; Failure = 'herstart: de VM is niet opnieuw opgestart na het verzoek'; Joined = 'YES' },
        @{ Scenario = @{ GuestUnreachable = @('riseproof-03') }; Vm = 'riseproof-03'; Failure = 'herstart: de VM antwoordt niet na de herstart'; Joined = 'YES' }
    )
    foreach ($case in $cases) {
        $run = Invoke-AvdFakeRun -Hosts 3 -Scenario $case.Scenario
        $state = $run.State
        Assert-True -Condition (-not $state.Passed) -Message "niet geslaagd: $($case.Failure)"
        $bad = @($state.Hosts | Where-Object { $_.VmName -eq $case.Vm })[0]
        Assert-True -Condition ($bad.Failure -like $case.Failure) -Message "de reden van de mislukking: '$($bad.Failure)' hoort bij '$($case.Failure)'"
        Assert-Equal $case.Joined $bad.AadJoined 'de Entra-join zoals het gastscript hem meldt'
        Assert-True -Condition (-not $bad.Drained) -Message 'die host is niet gedraind'
        Assert-Equal 2 @($state.Hosts | Where-Object { $_.Drained }).Count "de andere twee hosts liepen door ($($case.Failure))"
        Assert-True -Condition $state.TokenRevoked -Message 'het token is toch ingetrokken'
        Assert-True -Condition ($state.Verdict -like '2 van de 3 session hosts*') -Message 'de uitkomst telt de hosts die slaagden'
        Assert-True -Condition ((@($run.Log | Where-Object { $_ -notlike '::add-mask::*' }) -join "`n") -notlike "*$script:Token*") -Message 'ook bij een mislukking staat het token niet in het log'
    }
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NeverAvailable = @('riseproof-02') }
    $stuck = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-02' })[0]
    Assert-Equal 'UrlsAccessibleCheck' ($stuck.FailedChecks -join ',') 'de naam van de mislukte controle staat in de uitkomst'
    Assert-Equal 3 @($global:AVD_FAKE.Events | Where-Object { $_ -like 'rc-delete:*' }).Count 'ook van een mislukte host is het run command verwijderd'
    Assert-True -Condition ($stuck.Diagnosis -like 'VM: ProvisioningState/succeeded, PowerState/running; VM-agent: Ready 2.7.41491.1124' -and
        $stuck.Guest -is [hashtable] -and $stuck.Guest['rdagent'] -eq 'Running') `
        -Message 'een host die niet registreert krijgt een diagnose: wat Azure van de VM zegt en wat de VM van zichzelf zegt'
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'check-put:riseproof-02' }).Count 'de meting in de VM gebeurt eenmaal, bij de diagnose'
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'check-delete:riseproof-02' }).Count 'en het run command van de meting is weer weg'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NoNewHeartbeat = @('riseproof-03'); ServicesDown = @('riseproof-03') }
    $silent = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($silent.Guest['bootloader'] -eq 'Stopped' -and $silent.Diagnosis -like 'VM: *') `
        -Message 'bij een host zonder hartslag staat bij de diagnose dat de boot loader niet draait'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ AgentFails = @('riseproof-04') }
    $installFailed = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0]
    Assert-True -Condition ($installFailed.Diagnosis -like 'VM: *' -and $installFailed.Guest -is [hashtable]) `
        -Message 'ook een host waarvan de installatie mislukte, krijgt een diagnose: de VM antwoordt dan vaak nog'
}

Invoke-RiseTest -Name 'AVD: een host zonder hartslag of met een oude mislukte controle na de herstart krijgt de gebeurtenissen van de agent en een herstelproef, die niets aan het oordeel veranderen' -Action {
    $silentLike = 'herstart: geen hartslag na het opstarten*'
    $staleLike = 'herstart: gezondheidscontrole mislukt: UrlsAccessibleCheck (code 1223) (laatst gecontroleerd * s vóór het opstarten)'
    $notBack = 'niet weer Available zonder mislukte controle na * s wachten'
    $cases = @(
        @{ Scenario = @{ NoNewHeartbeat = @('riseproof-03') }; FailureLike = $silentLike; Service = $notBack; Vm = $notBack; Restarts = 2 },
        @{ Scenario = @{ NoNewHeartbeat = @('riseproof-03'); RecoverAfterService = @('riseproof-03') }; FailureLike = $silentLike; Service = 'weer Available zonder mislukte controle, * s na het herstarten van de dienst'; Vm = ''; Restarts = 1 },
        @{ Scenario = @{ NoNewHeartbeat = @('riseproof-03'); RecoverAfterVm = @('riseproof-03') }; FailureLike = $silentLike; Service = $notBack; Vm = 'weer Available zonder mislukte controle, * s na de tweede herstart'; Restarts = 2 },
        @{ Scenario = @{ StaleCheck = @('riseproof-03'); RecoverAfterService = @('riseproof-03') }; FailureLike = $staleLike; Service = 'weer Available zonder mislukte controle, * s na het herstarten van de dienst'; Vm = ''; Restarts = 1 },
        @{ Scenario = @{ StaleCheck = @('riseproof-03') }; FailureLike = $staleLike; Service = $notBack; Vm = $notBack; Restarts = 2 }
    )
    foreach ($case in $cases) {
        $run = Invoke-AvdFakeRun -Hosts 3 -Scenario $case.Scenario
        $fake = $global:AVD_FAKE
        $state = $run.State
        $silent = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
        Assert-True -Condition (-not $state.Passed -and $silent.Stage -eq 'failed' -and $silent.Failure -like $case.FailureLike) `
            -Message "de host blijft mislukt, ook als hij na de herstelproef weer gezond is ($($silent.Failure))"
        Assert-True -Condition ($state.Verdict -like '2 van de 3 session hosts*') -Message 'het oordeel telt alleen de hosts die zonder hulp door de keten kwamen'
        Assert-True -Condition ($null -ne $silent.AgentEvents -and @($silent.AgentEvents.Rows).Count -eq 10 -and $silent.AgentEvents.Header -like '9 gebeurtenis*in 4 groep*') `
            -Message "van de lijst van de agent blijven alleen de regels met de vaste vorm (tien), niet de rest ($(@($silent.AgentEvents.Rows).Count))"
        Assert-True -Condition ($silent.Recovery.Service -like $case.Service) -Message "de dienst herstarten: '$($silent.Recovery.Service)' hoort bij '$($case.Service)'"
        if ($case.Vm) {
            Assert-True -Condition ($silent.Recovery.Vm -like $case.Vm) -Message "de tweede herstart: '$($silent.Recovery.Vm)' hoort bij '$($case.Vm)'"
        }
        else {
            Assert-Equal '' $silent.Recovery.Vm 'een host die van de dienstherstart terugkomt, wordt niet nog een keer herstart'
        }
        Assert-Equal $case.Restarts @($fake.Events | Where-Object { $_ -eq 'restart:riseproof-03' }).Count 'het aantal herstarts van de VM'
        Assert-Sequence -Commands @($fake.Events) -ExpectedInOrder @('check-put:riseproof-03', 'events-put:riseproof-03', 'fix-put:riseproof-03') `
            -Message 'eerst de diagnose, dan de gebeurtenissen, dan de herstelproef'
        Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'events-delete:riseproof-03' }).Count 'het run command met de gebeurtenissen is weer weg'
        Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'fix-delete:riseproof-03' }).Count 'en dat van de herstelproef ook'
        Assert-Equal 0 @($fake.Events | Where-Object { $_ -like 'fix-put:riseproof-0[24]' }).Count 'een host die door de keten kwam, krijgt geen herstelproef'
        Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'events-put:riseproof-02' }).Count 'maar wel de lijst van de agent, als vergelijking'
        Assert-True -Condition ($null -ne @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-02' })[0].AgentEvents) -Message 'en die lijst staat bij de host'
        Assert-True -Condition ($state.Phases.Contains('herstelproef') -and $state.Phases.Contains('diagnose') -and $state.Phases.Contains('agent-gebeurtenissen')) -Message 'de herstelproef en de lijsten hebben een eigen fase'
        $text = (Format-ProofAvdLines -Avd $state) -join "`n"
        Assert-True -Condition ($text -match 'Verloop na het verzoek om te herstarten' -and $text -match 'Wat de agent, de installatie en de beveiliging in de VM sinds het opstarten opschreven, per host' -and $text -match 'Herstelproef voor een host die na de herstart geen hartslag geeft' -and $text -match '\(door de keten gekomen\)' -and $text -match '\(niet door de keten gekomen\)') `
            -Message 'de samenvatting toont het verloop, de gebeurtenissen van elke host en de herstelproef'
        Assert-True -Condition ($text -match 'tot \+80 s, 2x waarschuwing, WVD-Agent 3019: Transport received an exception while connecting to <id>' -and $text -match 'programma RDAgent\.exe: 1 actief, het oudste gestart \+14 s' -and $text -match 'programma msiexec\.exe: niet actief' -and $text -match 'AppLocker, MSI en script \(gebeurtenissen 8006 en 8007\): het logboek was niet te lezen' -and $text -match 'gebeurtenis 3701 van de agent \(de bereikbare adressen\) in de hele geschiedenis van het logboek: 2x, op -50 s, \+68 s ten opzichte van het opstarten') `
            -Message 'een gebeurtenis, een programma, een logboek dat niet te lezen was en de tijden van 3701 staan er leesbaar in'
        Assert-True -Condition ($text -notmatch 'registrationtoken|question mark|unknown source' -and $text -notlike "*$script:Token*") `
            -Message 'een regel van een andere vorm, met een niet-toegestaan teken of met een token, haalt de samenvatting niet'
    }

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NoNewHeartbeat = @('riseproof-03'); EventsFail = @('riseproof-03') }
    $silent = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($null -eq $silent.AgentEvents -and @($run.State.Notes | Where-Object { $_ -like '*gebeurtenissen van de agent zijn van rp*niet opgehaald*' }).Count -eq 1 -and $null -ne $silent.Recovery) `
        -Message 'een lijst die niet komt, is een melding en houdt de herstelproef niet tegen'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NeverAvailable = @('riseproof-02') }
    Assert-Equal 0 @($global:AVD_FAKE.Events | Where-Object { $_ -like 'fix-put:*' }).Count 'zonder een host zonder hartslag geen herstelproef'
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'events-put:riseproof-02' }).Count 'een host die niet registreert, krijgt wel de lijst van de agent'
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'events-put:riseproof-03' }).Count 'en een host die door de keten kwam, krijgt hem als vergelijking'
}

Invoke-RiseTest -Name 'AVD: het verloop na de herstart noteert elke verandering van wat de AVD-dienst meldt, ook bij een host die slaagt' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3
    $state = $run.State
    foreach ($item in $state.Hosts) {
        $timeline = @($item.Timeline)
        Assert-True -Condition ($timeline.Count -ge 1 -and $timeline.Count -le 12 -and $timeline[-1] -match '^\+\d+ s: Available, hartslag \+\d+ s, statusmelding \+\d+ s, bijwerken Succeeded$') `
            -Message "$($item.VmName): de laatste regel is de hartslag van na het opstarten ($($timeline -join ' / '))"
        Assert-True -Condition (@($timeline | Select-Object -Unique).Count -eq $timeline.Count) -Message 'een regel komt alleen bij een verandering'
    }
    Assert-True -Condition (((Format-ProofAvdLines -Avd $state) -join "`n") -match 'Verloop na het verzoek om te herstarten') -Message 'de samenvatting toont het verloop'

    $item = [pscustomobject]@{
        RestartStartedUtc = [datetime]::UtcNow.AddSeconds(-100)
        BootUtc = [datetime]::UtcNow.AddSeconds(-80)
        Timeline = [System.Collections.Generic.List[string]]::new()
        TimelineKey = ''
    }
    $stale = [pscustomobject]@{
        Status = 'Available'
        UpdateState = 'Pending'
        Heartbeat = $item.BootUtc.AddSeconds(-31)
        StatusTimestamp = $null
    }
    Add-ProofAvdTimeline -Item $item -Current $stale
    Add-ProofAvdTimeline -Item $item -Current $stale
    Assert-Equal 1 $item.Timeline.Count 'dezelfde melding twee keer geeft een regel'
    Assert-True -Condition ($item.Timeline[0] -match '^\+100 s: Available, hartslag -31 s, bijwerken Pending$') -Message "een hartslag van vóór het opstarten krijgt een minteken, en een statusmelding die de dienst niet geeft, wordt niet genoemd ($($item.Timeline[0]))"
    foreach ($more in 1..20) {
        Add-ProofAvdTimeline -Item $item -Current ([pscustomobject]@{ Status = 'Unavailable'; UpdateState = ''; Heartbeat = $item.BootUtc.AddSeconds($more); StatusTimestamp = $null })
    }
    Assert-Equal 12 $item.Timeline.Count 'hoogstens twaalf regels per host'
}

Invoke-RiseTest -Name 'AVD: de lijst van de agent behoudt alleen regels met de vaste vorm en het gastscript maskeert, kort af en leest alleen' -Action {
    $parsed = ConvertFrom-ProofAvdAgentEvents -Output (@(
            'Enable succeeded:',
            'RISE-AGENT-EVENTS boot=20261225161000 events=3 groups=2',
            'g -5 -5 1 E m 11708 Installation failed',
            'g 7 99 12 I w 3701',
            'g 1 2 3 W w 3019 text with a semicolon; and (parentheses) and a-b_c <id>',
            'g 1 2 3 W w 3019 a question?',
            ('g 1 2 3 W w 3019 ' + ('x' * 81)),
            'g 1 2 3 Z w 3019 bad level',
            'p RDAgent.exe 2 11',
            'p notepad.exe 1 11',
            'n ci-block 4',
            'n something-else 1',
            'u 2', 'v -50', 'v 68', 'v bad',
            'rise.x=1') -join "`n")
    Assert-Equal '3 gebeurtenis(sen) in 2 groep(en)' $parsed.Header 'de kopregel'
    Assert-Equal 6 @($parsed.Rows).Count 'zes regels hebben de vorm; de rest valt weg'
    Assert-Equal '-5 s, 1x fout, Windows Installer 11708: Installation failed' $parsed.Rows[0] 'een gebeurtenis met een tijd van vóór het opstarten'
    Assert-Equal '+7 tot +99 s, 12x informatie, WVD-Agent 3701' $parsed.Rows[1] 'een gebeurtenis zonder tekst'
    Assert-True -Condition ($parsed.Rows[2] -like '+1 tot +2 s, 3x waarschuwing, WVD-Agent 3019: text with a semicolon; and (parentheses) and a-b_c <id>') -Message 'de toegestane tekens blijven staan'
    Assert-Equal 'programma RDAgent.exe: 2 actief, het oudste gestart +11 s' $parsed.Rows[3] 'een programma'
    Assert-Equal 'Code Integrity, geblokkeerd (gebeurtenis 3077): 4' $parsed.Rows[4] 'een teller'
    Assert-Equal 'gebeurtenis 3701 van de agent (de bereikbare adressen) in de hele geschiedenis van het logboek: 2x, op -50 s, +68 s ten opzichte van het opstarten' $parsed.Rows[5] 'de 3701 van de hele geschiedenis'
    Assert-Equal 'gebeurtenis 3701 van de agent (de bereikbare adressen) in de hele geschiedenis van het logboek: het logboek was niet te lezen' @((ConvertFrom-ProofAvdAgentEvents -Output "u -1").Rows)[0] 'een logboek dat niet te lezen is'
    Assert-Equal 0 @((ConvertFrom-ProofAvdAgentEvents -Output $null).Rows).Count 'geen uitvoer geeft geen regels'

    $path = Join-Path $script:ProofDirectory 'guest\Get-AvdAgentEvents.ps1'
    $text = [System.IO.File]::ReadAllText($path)
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ($text -notmatch '[^\x00-\x7F]' -and $text -notmatch 'RegistrationToken') -Message 'alleen ASCII en het token komt er niet in voor'
    $methodCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))
    $staticMembers = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true))
    $typeLiterals = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true))
    $forbidden = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command', 'Start-Process', 'Out-File', 'Set-Content', 'Add-Content', 'Remove-Item', 'Set-ItemProperty', 'Get-Content')
    }, $true))
    Assert-Equal 0 $methodCalls.Count 'geen methodeaanroepen, zodat het ook in Constrained Language Mode draait'
    Assert-Equal 0 $staticMembers.Count 'geen statische leden van een type'
    Assert-Equal 0 $typeLiterals.Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 $forbidden.Count 'geen bestanden lezen of schrijven en niets starten'

    # The script runs against a fake Get-WinEvent and Get-CimInstance, in a normal session and in one that is switched to
    # Constrained Language Mode: the texts are masked and cut, the groups counted and the programs listed.
    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-agent-events-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    try {
        $fakes = @'
$global:RiseFakeNow = Get-Date
function Get-CimInstance {
    param($ClassName, $Filter, $ErrorAction)
    if ($ClassName -eq 'Win32_OperatingSystem') {
        return [pscustomobject]@{ LastBootUpTime = ($global:RiseFakeNow - (New-TimeSpan -Minutes 10)) }
    }
    if ($Filter -like '*RDAgent.exe*') {
        return [pscustomobject]@{ CreationDate = ($global:RiseFakeNow - (New-TimeSpan -Minutes 9)) }
    }
    return @()
}
function Get-WinEvent {
    param($FilterHashtable, $MaxEvents, $ErrorAction)
    $log = [string] $FilterHashtable['LogName']
    $provider = [string] $FilterHashtable['ProviderName']
    $make = {
        param($Id, $Level, $Minutes, $Message)
        [pscustomobject]@{ Id = $Id; Level = $Level; TimeCreated = ($global:RiseFakeNow - (New-TimeSpan -Minutes $Minutes)); Message = $Message }
    }
    $records = @()
    if ($provider -eq 'WVD-Agent') {
        $records = @(
            (& $make 3019 3 8 ('Websocket error for 00000000-0000-0000-0000-000000000042 user a.b' + '@' + 'contoso.invalid on 10.1.2.3 token abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH and some more text that goes on and on')),
            (& $make 3019 3 7 'Websocket error again'),
            (& $make 3701 4 9 'Heartbeat started')
        )
    }
    elseif ($provider -eq 'MsiInstaller') {
        $records = @((& $make 11708 2 6 'Product: Remote Desktop Services Infrastructure Agent -- Installation failed.'))
    }
    elseif ($log -like '*CodeIntegrity*') {
        throw 'The specified channel could not be found.'
    }
    else {
        throw 'No events were found that match the specified selection criteria.'
    }
    # Like the real cmdlet: only the numbers that were asked for, and an error when nothing is left.
    $ids = @($FilterHashtable['Id'] | Where-Object { $null -ne $_ })
    $found = @($records | Where-Object { $ids.Count -eq 0 -or $ids -contains $_.Id })
    if ($found.Count -eq 0) {
        throw 'No events were found that match the specified selection criteria.'
    }
    return $found
}
'@
        $run = {
            param($Mode)
            $harness = Join-Path $root "harness-$Mode.ps1"
            $lines = @(
                $fakes,
                $(if ($Mode -eq 'clm') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 0' }),
                "& '$path'",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        foreach ($mode in @('full', 'clm')) {
            $output = & $run $mode
            Assert-True -Condition ($output -match '(?m)^RISE-AGENT-EVENTS boot=\d{14} events=4 groups=3$' -and $output -match '(?m)^exit=0$') -Message "($mode) de kopregel telt vier gebeurtenissen in drie groepen ($output)"
            Assert-True -Condition ($output -match '(?m)^g 120 180 2 W w 3019 Websocket error for <id> user <mail> on <ip> token <long> and some more' -and $output -notmatch 'contoso|10\.1\.2\.3|abcdefghijklmnopqrstuvwxyz0123456789') `
                -Message "($mode) de tekst is gemaskeerd (identificatie, mailadres, privéadres, lange reeks) en gekort ($output)"
            Assert-True -Condition ($output -match '(?m)^g 240 240 1 E m 11708 Product: Remote Desktop Services Infrastructure Agent' -and $output -match '(?m)^g 60 60 1 I w 3701 Heartbeat started$') `
                -Message "($mode) een fout van de installer en een melding zonder niveau-probleem ($output)"
            Assert-True -Condition ($output -match '(?m)^p RDAgent\.exe 1 60$' -and $output -match '(?m)^p RDAgentBootLoader\.exe 0 0$' -and $output -match '(?m)^p msiexec\.exe 0 0$' -and $output -match '(?m)^n applocker-exe 0$' -and $output -match '(?m)^n ci-block -1$') `
                -Message "($mode) programma's, een leeg logboek (0) en een logboek dat niet te lezen is (-1) ($output)"
            Assert-True -Condition ($output -match '(?m)^u 1$' -and $output -match '(?m)^v 60$') -Message "($mode) elke 3701 van de hele geschiedenis, in seconden na het opstarten ($output)"
            Assert-True -Condition ($output -notmatch 'Cannot invoke method|Cannot create type|Cannot access|not supported in this language mode') -Message "($mode) geen klacht van Constrained Language Mode"
            $lengths = @(($output -split "`n") | Where-Object { $_ -match '^g ' } | ForEach-Object { $_.Length })
            Assert-True -Condition (($lengths | Measure-Object -Maximum).Maximum -lt 130) -Message "($mode) een regel is kort ($($lengths -join ','))"
        }
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: AppLocker wordt na de herstart op elke host gemeten, ook op een host die faalt, en de samenvatting zegt hoe snel de VM werd aangemaakt' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3
    $state = $run.State
    $fake = $global:AVD_FAKE
    Assert-True -Condition $state.Passed -Message "de keten slaagt ($($state.Verdict))"
    Assert-Equal 3 @($fake.Events | Where-Object { $_ -like 'applocker-put:*' }).Count 'een run command voor AppLocker per gedraineerde host'
    Assert-Equal 3 @($fake.Events | Where-Object { $_ -like 'applocker-delete:*' }).Count 'en elk is weer weg'
    Assert-Equal 3 @($fake.Events | Where-Object { $_ -like 'events-put:*' }).Count 'en een voor de lijst van de agent, ook van een host die slaagt (de vergelijking)'
    Assert-True -Condition (@($state.Hosts | Where-Object { $null -ne $_.AgentEvents -and @($_.AgentEvents.Rows).Count -eq 10 }).Count -eq 3) -Message 'elke host heeft die lijst'
    Assert-True -Condition ($state.Phases.Contains('applocker') -and $state.Phases.Contains('agent-gebeurtenissen')) -Message 'de metingen hebben een eigen fase'
    foreach ($item in $state.Hosts) {
        Assert-True -Condition ($null -ne $item.AppLocker -and @($item.AppLocker.Rows).Count -eq 8 -and $item.AppLocker.Header -eq 'Application Identity (AppIDSvc): Running, starttype Manual; taalmodus van het script: FullLanguage') `
            -Message "$($item.VmName): de kop en de acht regels met de vaste vorm (de rest valt weg, $(@($item.AppLocker.Rows).Count))"
    }
    $rows = @($state.Hosts[0].AppLocker.Rows)
    Assert-Equal 'beleid in het register (EnforcementMode): Exe gehandhaafd, Dll alleen audit, Msi niet ingesteld, Script gehandhaafd, Appx niet ingesteld' $rows[0] 'het beleid in het register'
    Assert-Equal 'eerste start van het image (first-boot.json), seconden na het begin: entra-join +12; profile +14; services +20; apply-profile +40; self-check +55' $rows[1] 'de stappen van de eerste start'
    Assert-Equal 'pas na een herstart actief volgens first-boot.json: applocker-service, appcontrol-allow' $rows[2] 'wat pas na de herstart actief wordt'
    Assert-Equal '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: 2x, op +41 s, +44 s na het begin van de eerste start' $rows[3] 'de gebeurtenissen 8001 van de hele geschiedenis'
    Assert-True -Condition ($rows[4] -like 'logboek EXE en DLL: 8001 (beleid toegepast): 1x (+14 s); 8002 (toegestaan): 230x (+16 tot +700 s); 8003 (audit: zou zijn geblokkeerd): 0x; 8004 (geblokkeerd): 3x (+40 tot +300 s); *') `
        -Message "de aantallen per nummer van het EXE-logboek ($($rows[4]))"
    Assert-True -Condition ($rows[5] -like 'logboek MSI en script: *8005 (toegestaan): 4x (+20 tot +90 s); 8006 (audit: zou zijn geblokkeerd): 0x; 8007 (geblokkeerd): logboek niet te lezen') `
        -Message "een logboek dat niet te lezen is, wordt zo gemeld ($($rows[5]))"
    Assert-Equal 'EXE of DLL, geblokkeerd: 3x door SYSTEM en anderen: C:\PROGRAM FILES\MICROSOFT RDINFRA\RDAGENT_1.0.1\RDMONITORINGAGENT\X.DLL' $rows[6] 'een geblokkeerd pad met wie het was'
    Assert-Equal 'MSI of script, geblokkeerd: 2x door SYSTEM: %OSDRIVE%\WINDOWS\TEMP\AGENT-UPDATE.MSI' $rows[7] 'ook een MSI'
    $text = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($text -match 'AppLocker in de VM na de herstart' -and $text -match 'VM aanmaken \(s\)' -and $text -match 'Een nul bij 8002 of 8004 zegt niets over handhaving' -and $text -notmatch 'registrationtoken|question mark|not one of the four|appid-start|Not A Code' -and $text -notlike "*$script:Token*") `
        -Message 'de samenvatting toont de meting, de duur van het aanmaken en dat een nul bij 8002 of 8004 niets zegt, en niets van een regel met een andere vorm'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ AppLockerFail = @('riseproof-03') }
    $state = $run.State
    Assert-True -Condition ($state.Passed -and @($state.Hosts | Where-Object { $null -ne $_.AppLocker }).Count -eq 2 -and @($state.Notes | Where-Object { $_ -like 'De meting van AppLocker gaf van rp*geen bruikbaar antwoord: Failed.' }).Count -eq 1) `
        -Message 'een host die niet antwoordt, is een melding en geen reden om te falen'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NoNewHeartbeat = @('riseproof-03') }
    $silent = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($null -ne $silent.AppLocker -and -not $run.State.Passed) -Message 'ook een host zonder hartslag krijgt de meting van AppLocker'
    Assert-Sequence -Commands @($global:AVD_FAKE.Events) -ExpectedInOrder @('events-put:riseproof-03', 'applocker-put:riseproof-03', 'fix-put:riseproof-03') -Message 'bij een mislukte host: eerst de agent, dan AppLocker, dan de herstelproef'

    $parsed = ConvertFrom-ProofAvdAppLockerEvents -Output (@(
            'RISE-APPLOCKER boot=unknown mode=ConstrainedLanguage svc=Stopped-Disabled',
            'r Exe 7', 'r Dll', 'r Other 1',
            's appid-start none',
            'f start 0', 'f apply-profile 40', 'f bogus 5',
            'q applocker-service', 'q Bad Code',
            'w 0',
            'c e 8004 12 5 99',
            'c x 8004 1 1 1',
            'c e 9999 1 1 1',
            'p 8004 12 ? %OSDRIVE%\TEMP\A.EXE',
            ('p 8004 1 S ' + ('x' * 82)),
            'p 8005 1 S %OSDRIVE%\TEMP\B.EXE') -join "`n")
    Assert-Equal 'Application Identity (AppIDSvc): Stopped, starttype Disabled; taalmodus van het script: ConstrainedLanguage' $parsed.Header 'de kop'
    Assert-Equal 6 @($parsed.Rows).Count 'alleen de regels met de vaste vorm blijven over'
    Assert-Equal 'beleid in het register (EnforcementMode): Exe waarde 7' $parsed.Rows[0] 'een onbekende waarde wordt als waarde gemeld'
    Assert-Equal 'eerste start van het image (first-boot.json), seconden na het begin: apply-profile +40' $parsed.Rows[1] 'een stap van de eerste start (het begin zelf en een onbekende stap niet)'
    Assert-Equal 'pas na een herstart actief volgens first-boot.json: applocker-service' $parsed.Rows[2] 'een code met een andere vorm valt weg'
    Assert-Equal '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: 0x' $parsed.Rows[3] 'geen enkele 8001'
    Assert-Equal 'logboek EXE en DLL: 8004 (geblokkeerd): 12x (+5 tot +99 s)' $parsed.Rows[4] 'een telling'
    Assert-Equal 'EXE of DLL, geblokkeerd: 12x door gebruiker onbekend: %OSDRIVE%\TEMP\A.EXE' $parsed.Rows[5] 'een pad zonder bekende gebruiker'
    $history = ConvertFrom-ProofAvdAppLockerEvents -Output ("RISE-APPLOCKER boot=20261225161000 mode=FullLanguage svc=Running-Automatic`nw 1`nt b -17")
    Assert-Equal '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: 1x, op -17 s na deze opstart (first-boot.json was niet te lezen)' $history.Rows[0] 'zonder first-boot.json staat de tijd ten opzichte van deze opstart'
    $unreadable = ConvertFrom-ProofAvdAppLockerEvents -Output ("RISE-APPLOCKER boot=20261225161000 mode=FullLanguage svc=Running-Automatic`nw -1")
    Assert-Equal '8001 (beleid toegepast) in de hele geschiedenis van het EXE-logboek: logboek niet te lezen' $unreadable.Rows[0] 'een logboek dat niet te lezen is'
    Assert-Equal 0 @((ConvertFrom-ProofAvdAppLockerEvents -Output $null).Rows).Count 'geen uitvoer geeft geen regels'
}

Invoke-RiseTest -Name 'AVD: het gastscript voor AppLocker leest alleen, maskeert paden, en geeft in een beperkte taalmodus de aantallen zonder gebruiker' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Get-AvdAppLockerEvents.ps1'
    $text = [System.IO.File]::ReadAllText($path)
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ($text -notmatch '[^\x00-\x7F]' -and $text -notmatch 'RegistrationToken') -Message 'alleen ASCII en het token komt er niet in voor'
    $forbidden = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command', 'Start-Process', 'Out-File', 'Set-Content', 'Add-Content', 'Remove-Item', 'Set-ItemProperty', 'New-ItemProperty', 'Set-Service', 'Stop-Service', 'Start-Service', 'Restart-Service', 'Set-AppLockerPolicy')
    }, $true))
    Assert-Equal 0 $forbidden.Count 'het script leest alleen: geen bestanden schrijven, geen diensten, geen beleid'
    $methodNames = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object { $_.Member.Value } | Sort-Object -Unique)
    Assert-Equal 'ToXml' ($methodNames -join ',') 'de enige methodeaanroep is ToXml, en die staat achter de controle op FullLanguage'

    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-applocker-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    try {
        $fakes = @'
$global:RiseFakeNow = [datetime] (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss')
$global:RiseFirstStart = $global:RiseFakeNow - (New-TimeSpan -Minutes 30)
function Get-CimInstance {
    param($ClassName, $Filter, $ErrorAction)
    return [pscustomobject]@{ LastBootUpTime = ($global:RiseFakeNow - (New-TimeSpan -Minutes 10)) }
}
function Get-Service {
    param($Name, $ErrorAction)
    return [pscustomobject]@{ Status = 'Running'; StartType = 'Manual' }
}
function Get-ItemProperty {
    param($Path, $Name, $ErrorAction)
    if ($Path -like '*\Exe') { return [pscustomobject]@{ EnforcementMode = 1 } }
    if ($Path -like '*\Dll') { return [pscustomobject]@{ EnforcementMode = 0 } }
    throw 'Property EnforcementMode does not exist at the path.'
}
function Get-Content {
    param($LiteralPath, [switch] $Raw, $ErrorAction)
    if ($LiteralPath -notlike '*first-boot.json') {
        throw 'Cannot find path.'
    }
    $at = { param($Seconds) ($global:RiseFirstStart + (New-TimeSpan -Seconds $Seconds)).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    $steps = @(
        ('{"name":"entra-join","status":"success","time":"' + (& $at 12) + '","code":"ok"}'),
        ('{"name":"profile","status":"success","time":"' + (& $at 14) + '","code":"ok"}'),
        ('{"name":"services","status":"failed","time":"' + (& $at 20) + '","code":"x"}'),
        ('{"name":"apply-profile","status":"success","time":"' + (& $at 40) + '","code":"ok"}'),
        ('{"name":"self-check","status":"success","time":"' + (& $at 55) + '","code":"ok"}')
    )
    return ('{"result":"success","startedTime":"' + (& $at 0) + '","steps":[' + ($steps -join ',') + '],"pending":["applocker-service","Not A Code"]}')
}
function New-FakeRecord {
    param($Id, $Minutes, $Path, $Text, $User, $Time)
    $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><UserData><RuleAndFileData xmlns="http://schemas.microsoft.com/schemas/event/Microsoft.Windows.AppLocker/2009"><TargetUser>' + $User + '</TargetUser><FilePath>' + $Path + '</FilePath></RuleAndFileData></UserData></Event>'
    if ($null -eq $Time) { $Time = $global:RiseFakeNow - (New-TimeSpan -Minutes $Minutes) }
    $record = [pscustomobject]@{ Id = $Id; Level = 3; TimeCreated = $Time; Message = ($Path + ' ' + $Text); Xml = $xml }
    $record | Add-Member -MemberType ScriptMethod -Name ToXml -Value { return $this.Xml }
    return $record
}
function Get-WinEvent {
    param($FilterHashtable, $MaxEvents, $ErrorAction)
    $log = [string] $FilterHashtable['LogName']
    $blocked = 'was prevented from running.'
    $audit = 'was allowed to run but would have been prevented from running if the AppLocker policy were enforced.'
    $applied = 'The AppLocker policy was applied successfully to this computer.'
    $records = @()
    if ($log -like '*EXE and DLL') {
        $records = @(
            (New-FakeRecord -Id 8001 -Time ($global:RiseFirstStart + (New-TimeSpan -Seconds 41)) -Path '' -Text $applied -User ''),
            (New-FakeRecord -Id 8001 -Time ($global:RiseFirstStart + (New-TimeSpan -Seconds 44)) -Path '' -Text $applied -User ''),
            (New-FakeRecord -Id 8001 -Minutes 9 -Path '' -Text $applied -User ''),
            (New-FakeRecord -Id 8002 -Minutes 8 -Path '%WINDIR%\A.EXE' -Text 'was allowed to run.' -User 'S-1-5-18'),
            (New-FakeRecord -Id 8002 -Minutes 7 -Path '%WINDIR%\B.EXE' -Text 'was allowed to run.' -User 'S-1-5-18'),
            (New-FakeRecord -Id 8002 -Minutes 6 -Path '%WINDIR%\C.EXE' -Text 'was allowed to run.' -User 'S-1-5-18'),
            (New-FakeRecord -Id 8003 -Minutes 5 -Path '%PROGRAMFILES%\FOO\A.EXE' -Text $audit -User 'S-1-5-18'),
            (New-FakeRecord -Id 8003 -Minutes 4 -Path '%PROGRAMFILES%\FOO\A.EXE' -Text $audit -User 'S-1-5-18'),
            (New-FakeRecord -Id 8003 -Minutes 4 -Path '%OSDRIVE%\USERS\ALICE\APPDATA\LOCAL\TEMP\abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJ.TMP' -Text $audit -User 'S-1-5-21-1-2-3-1001'),
            (New-FakeRecord -Id 8004 -Minutes 3 -Path '%OSDRIVE%\WINDOWS\TEMP\X.DLL' -Text $blocked -User 'S-1-5-18'),
            (New-FakeRecord -Id 8004 -Minutes 2 -Path '%OSDRIVE%\WINDOWS\TEMP\X.DLL' -Text $blocked -User 'S-1-5-18'),
            (New-FakeRecord -Id 8004 -Minutes 1 -Path '%OSDRIVE%\WINDOWS\TEMP\X.DLL' -Text $blocked -User 'S-1-5-21-1-2-3-1001')
        )
    }
    elseif ($log -like '*MSI and Script') {
        $records = @((New-FakeRecord -Id 8007 -Minutes 2 -Path '%OSDRIVE%\WINDOWS\TEMP\AGENTUPDATE.MSI' -Text $blocked -User 'S-1-5-18'))
    }
    else {
        throw 'No events were found that match the specified selection criteria.'
    }
    # Like the real cmdlet: only the numbers and the period that were asked for, and an error when nothing is left.
    $ids = @($FilterHashtable['Id'] | Where-Object { $null -ne $_ })
    $since = $FilterHashtable['StartTime']
    $found = @($records | Where-Object { ($ids.Count -eq 0 -or $ids -contains $_.Id) -and ($null -eq $since -or $_.TimeCreated -ge $since) })
    if ($found.Count -eq 0) {
        throw 'No events were found that match the specified selection criteria.'
    }
    return $found
}
'@
        $run = {
            param($Mode, $Engine)
            $harness = Join-Path $root ("harness-$Mode-" + [System.IO.Path]::GetFileNameWithoutExtension($Engine) + '.ps1')
            $lines = @(
                $fakes,
                $(if ($Mode -eq 'clm') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 0' }),
                "& '$path'",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $Engine -NoProfile -ExecutionPolicy Bypass -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        # The script runs in the PowerShell of the VM (Windows PowerShell 5.1) and in the one of the test, each in both language modes.
        $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $engines = @($pwsh)
        if (Test-Path -LiteralPath $windowsPowerShell) {
            $engines += $windowsPowerShell
        }
        foreach ($engine in $engines) {
        foreach ($base in @('full', 'clm')) {
            $mode = [System.IO.Path]::GetFileNameWithoutExtension($engine) + '/' + $base
            $output = & $run $base $engine
            $language = $(if ($base -eq 'clm') { 'ConstrainedLanguage' } else { 'FullLanguage' })
            $unknown = $(if ($base -eq 'clm') { '\?' } else { 'S' })
            $mixed = $(if ($base -eq 'clm') { '\?' } else { 'M' })
            Assert-True -Condition ($output -match "(?m)^RISE-APPLOCKER boot=\d{14} mode=$language svc=Running-Manual$" -and $output -match '(?m)^exit=0$') -Message "($mode) de kopregel met de taalmodus en de dienst ($output)"
            Assert-True -Condition ($output -match '(?m)^r Exe 1$' -and $output -match '(?m)^r Dll 0$' -and $output -match '(?m)^r Msi none$' -and $output -match '(?m)^r Script none$' -and $output -match '(?m)^r Appx none$') -Message "($mode) het beleid in het register ($output)"
            Assert-True -Condition ($output -match '(?m)^f start 0$' -and $output -match '(?m)^f entra-join 12$' -and $output -match '(?m)^f profile 14$' -and $output -match '(?m)^f apply-profile 40$' -and $output -match '(?m)^f self-check 55$' -and $output -notmatch '(?m)^f services' -and $output -match '(?m)^q applocker-service$' -and $output -notmatch 'Not A Code') `
                -Message "($mode) de stappen van de eerste start (een mislukte stap niet) en de codes die pas na de herstart actief worden ($output)"
            Assert-True -Condition ($output -match '(?m)^w 3$' -and $output -match '(?m)^t o 41$' -and $output -match '(?m)^t o 44$' -and $output -match '(?m)^t o 1260$') `
                -Message "($mode) elke 8001 van de hele geschiedenis, ten opzichte van het begin van de eerste start ($output)"
            Assert-True -Condition ($output -match '(?m)^c e 8001 1 60 60$' -and $output -match '(?m)^c e 8002 3 120 240$' -and $output -match '(?m)^c e 8003 3 300 360$' -and $output -match '(?m)^c e 8004 3 420 540$' -and $output -match '(?m)^c e 8005 0 0 0$' -and $output -match '(?m)^c m 8007 1 480 480$' -and $output -match '(?m)^c m 8004 0 0 0$') `
                -Message "($mode) aantal, eerste en laatste tijd per nummer, met nul waar niets was ($output)"
            Assert-True -Condition ($output -match "(?m)^p 8004 3 $mixed %OSDRIVE%\\WINDOWS\\TEMP\\X\.DLL$" -and $output -match "(?m)^p 8007 1 $unknown %OSDRIVE%\\WINDOWS\\TEMP\\AGENTUPDATE\.MSI$" -and $output -match "(?m)^p 8003 2 $unknown %PROGRAMFILES%\\FOO\\A\.EXE$") `
                -Message "($mode) de paden met hun aantal en gebruiker ($output)"
            Assert-True -Condition ($output -match '(?m)^p 8003 1 \S %OSDRIVE%\\USERS\\<user>\\APPDATA\\LOCAL\\TEMP\\<long>\.TMP$' -and $output -notmatch 'ALICE|abcdefghijklmnopqrstuvwxyz0123456789') -Message "($mode) een gebruikersmap en een lange reeks zijn gemaskeerd ($output)"
            Assert-True -Condition ($output -notmatch 'Cannot invoke method|Cannot create type|Cannot access|not supported in this language mode') -Message "($mode) geen klacht van Constrained Language Mode"
            $widest = ((($output -split "`n") | ForEach-Object { $_.Length }) | Measure-Object -Maximum).Maximum
            Assert-True -Condition ($widest -lt 110 -and $output.Length -lt 3000) -Message "($mode) korte regels en ruim binnen de 4096 tekens van een Run Command ($widest, $($output.Length))"
        }
        }
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: zonder token, zonder regio of zonder genoeg VM''s stopt de fase netjes, en een tijdelijke fout wordt opnieuw geprobeerd' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ TokenUpdateFails = $true }
    Assert-True -Condition (-not $run.State.Passed -and $run.State.Verdict -like 'De AVD-fase stopte: Een registratietoken voor de host pool is niet te maken*') `
        -Message 'zonder token stopt de fase met een duidelijke reden'
    Assert-Equal 0 @($global:AVD_FAKE.Events | Where-Object { $_ -like 'rc-put:*' }).Count 'zonder token gaat er niets naar een VM'
    Assert-True -Condition ($run.State.Verdict -like '*authorization (AuthorizationFailed).') -Message 'alleen de klasse en de code van Azure staan in de uitkomst, verder niets'

    $run = Invoke-AvdFakeRun -Hosts 3 -AvdRegion 'switzerlandnorth'
    Assert-True -Condition (-not $run.State.Passed -and $run.State.Verdict -like '*kan Microsoft.DesktopVirtualization geen host pools maken*') `
        -Message 'een regio zonder AVD-objecten stopt de fase'
    Assert-Equal 0 @($global:AVD_FAKE.Events | Where-Object { $_ -like 'group-create:*' }).Count 'en er is niets aangemaakt'

    $run = Invoke-AvdFakeRun -Hosts 6
    Assert-True -Condition (-not $run.State.Passed -and $run.State.Verdict -like '*4 VM''s klaar en 6 nodig*') -Message 'te weinig VM''s stoppen de fase'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ EgressFails = $true }
    Assert-True -Condition (-not $run.State.Passed -and $run.State.Verdict -like '*NAT*' -or $run.State.Verdict -like '*uitgaande verkeer*') `
        -Message 'een mislukte NAT-uitrol stopt de fase'
    Assert-True -Condition ($run.State.Verdict -like '*code SubnetIsInUseByAnotherThing*' -and $run.State.Verdict -notlike '*details die niet in het log horen*') `
        -Message 'alleen de foutcode staat in de uitkomst, niet de tekst van Azure'
    Assert-Equal 0 @($global:AVD_FAKE.Events | Where-Object { $_ -like 'token-*' }).Count 'zonder uitgaand verkeer wordt er geen token gemaakt'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ RestFailures = @('TooManyRequests (429)', 'ServiceUnavailable (503)') }
    Assert-True -Condition $run.State.Passed -Message 'een 429 en een 503 worden opnieuw geprobeerd en de keten slaagt toch'
}

Invoke-RiseTest -Name 'AVD: een session host van een andere VM telt niet, ook niet met dezelfde naam, en een vreemde host in de pool laat de eindcontrole falen' -Action {
    $vmId = "/subscriptions/$script:Subscription/resourceGroups/rg-x/providers/Microsoft.Compute/virtualMachines/riseproof-01"
    $ours = [pscustomobject]@{ ComputerName = 'rp616492-01'; VmId = $vmId }
    $sameName = [pscustomobject]@{ name = 'pool/rp616492-01.contoso.com'; properties = [pscustomobject]@{ resourceId = "$vmId-een-andere-vm" } }
    $noId = [pscustomobject]@{ name = 'pool/rp616492-01'; properties = [pscustomobject]@{ status = 'Available' } }
    $right = [pscustomobject]@{ name = 'pool/andere-naam'; properties = [pscustomobject]@{ resourceId = $vmId.ToUpperInvariant() } }
    Assert-True -Condition (-not (Test-ProofAvdSessionHostMatch -SessionHost $sameName -HostItem $ours)) `
        -Message 'dezelfde naam maar een andere VM is geen match: Azure noemt een resource-ID en dat beslist'
    Assert-True -Condition (Test-ProofAvdSessionHostMatch -SessionHost $noId -HostItem $ours) -Message 'zonder resource-ID beslist de naam'
    Assert-True -Condition (Test-ProofAvdSessionHostMatch -SessionHost $right -HostItem $ours) -Message 'hetzelfde resource-ID is een match, ook met een andere naam en hoofdletters'
    Assert-Equal 1 (Get-ProofAvdUnmatchedCount -SessionHosts @($sameName, $right) -Hosts @($ours)) 'een vreemde session host wordt geteld'
    Assert-Equal 0 (Get-ProofAvdUnmatchedCount -SessionHosts @() -Hosts @($ours)) 'een lege pool heeft geen vreemde hosts'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ ExtraSessionHost = $true }
    Assert-True -Condition (-not $run.State.Passed) -Message 'een vreemde session host in de pool laat de proef falen'
    Assert-True -Condition ($run.State.Inventory.Checked -and $run.State.Inventory.NotOurs -eq 1 -and $run.State.Inventory.SessionHosts -eq 4) `
        -Message 'de eindcontrole telt vier session hosts, waarvan een niet van ons'
    Assert-True -Condition ($run.State.Verdict -like '3 van de 3 session hosts*eindcontrole van de pool klopt niet*') `
        -Message 'de uitkomst noemt de eindcontrole, ook al doorliepen alle drie onze hosts de keten'
}

Invoke-RiseTest -Name 'AVD: na de tijdlimiet van de hele proef begint er niets nieuws en wordt er niet meer gewacht' -Action {
    $items = @(
        [pscustomobject]@{ Stage = 'new'; Failure = '' },
        [pscustomobject]@{ Stage = 'registered'; Failure = '' }
    )
    Assert-Equal 0 (Stop-ProofAvdHostsAtDeadline -Hosts $items -Stages @('new') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -What 'extensie') `
        'vóór de limiet gebeurt er niets'
    Assert-Equal 'new' $items[0].Stage 'de host blijft staan'
    Assert-Equal 1 (Stop-ProofAvdHostsAtDeadline -Hosts $items -Stages @('new') -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-1)) -What 'extensie') `
        'na de limiet stopt de host die op deze stap wacht'
    Assert-True -Condition ($items[0].Stage -eq 'failed' -and $items[0].Failure -eq 'extensie: tijdslimiet van de hele proef bereikt') -Message 'met de reden'
    Assert-Equal 'registered' $items[1].Stage 'een host in een andere fase blijft staan'

    $script:waitCalls = 0
    $late = Wait-ProofAvdCondition -TimeoutMinutes 5 -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-1)) -PollSeconds 0 -Condition { $script:waitCalls++; $true }
    Assert-True -Condition (-not $late -and $script:waitCalls -eq 0) -Message 'na de limiet wordt de voorwaarde niet eens meer gecontroleerd'
    $ontime = Wait-ProofAvdCondition -TimeoutMinutes 5 -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5)) -PollSeconds 0 -Condition { $script:waitCalls++; $true }
    Assert-True -Condition ($ontime -and $script:waitCalls -eq 1) -Message 'vóór de limiet wel'

    $run = Invoke-AvdFakeRun -Hosts 3 -DeadlineMinutes -1
    Assert-True -Condition (-not $run.State.Passed -and $run.State.Verdict -like '*De tijd van de hele proef was al op*') `
        -Message 'een AVD-fase die na de limiet zou beginnen, begint niet'
    Assert-Equal 0 @($global:AVD_FAKE.Events).Count 'en maakt niets aan'
}

Invoke-RiseTest -Name 'AVD: een installatie die blijft hangen, een herstart die mislukt en een onzekere koppeling worden gezien en opgeruimd' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ AgentHangs = @('riseproof-02') }
    $hung = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-02' })[0]
    Assert-Equal 'agent: niet klaar binnen de tijd' $hung.Failure 'de reden'
    Assert-Equal 'deleted' $hung.RunCommand 'het Run Command van een host die blijft hangen, gaat weg, met zijn token'
    Assert-True -Condition (@($global:AVD_FAKE.Events | Where-Object { $_ -eq 'rc-delete:riseproof-02' }).Count -ge 1) -Message 'en de verwijdering is gevraagd'
    Assert-Equal 'rp616492-03,rp616492-04' ($run.State.LeftBehindDevices -join ',') 'bevestigde apparaten: alleen waar de koppeling is gemeld'
    Assert-Equal 'rp616492-02' ($run.State.PossibleDevices -join ',') 'de host die hing: de extensie was klaar, de koppeling is niet bevestigd, dus mogelijk'
    Assert-Equal 2 @($run.State.Hosts | Where-Object { $_.Drained }).Count 'de andere twee hosts liepen door'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ RestartFails = @('riseproof-03') }
    $bad = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-Equal 'herstart: de herstart van de VM is niet gelukt' $bad.Failure 'een herstart die mislukt, telt niet als bewezen'
    Assert-Equal 2 @($run.State.Hosts | Where-Object { $_.Drained }).Count 'de andere twee hosts liepen door'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ RebootHosts = @('riseproof-03'); RestartFails = @('riseproof-03') }
    $bad = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-Equal 'herstart na installatie: niet gelukt' $bad.Failure 'een herstart na de installatie die mislukt, stopt die host'
    Assert-Equal 1 @($global:AVD_FAKE.Calls | Where-Object { $_ -like 'vm restart*--name riseproof-03*' }).Count `
        'voor die host is het bij die ene poging gebleven'
    Assert-True -Condition (-not $run.State.Passed) -Message 'de proef slaagt dan niet'

    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ ExtensionFails = @('riseproof-03') }
    Assert-Equal 'rp616492-03' ($run.State.PossibleDevices -join ',') 'een extensie die mislukte na te zijn gestart, kan een apparaat hebben achtergelaten'
    Assert-Equal 'rp616492-02,rp616492-04' ($run.State.LeftBehindDevices -join ',') 'de bevestigde apparaten staan apart'
}

Invoke-RiseTest -Name 'AVD: de starttijd uit het gastscript wordt alleen geloofd als hij een redelijk tijdstip is, en het gastscript voor de meting leest alleen' -Action {
    $good = ConvertFrom-ProofAvdFacts -Output "rise.boottime=1767225600`nrise.uptime=45"
    Assert-Equal ([datetime]::SpecifyKind([datetime] '2026-01-01T00:00:00', 'Utc')) (ConvertFrom-ProofAvdBootTime -Facts $good) 'seconden sinds 1970, in UTC'
    foreach ($bad in @('unknown', '12', '9999999999', '-5', '17672256001234', 'abc')) {
        Assert-True -Condition ($null -eq (ConvertFrom-ProofAvdBootTime -Facts @{ boottime = $bad })) -Message "geen geldige starttijd: $bad"
    }
    Assert-True -Condition ($null -eq (ConvertFrom-ProofAvdBootTime -Facts @{}) -and $null -eq (ConvertFrom-ProofAvdBootTime -Facts $null)) `
        -Message 'zonder feit geen starttijd'

    $text = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'guest\Get-AvdGuestCheck.ps1'))
    $errors = $null
    $tokens = $null
    [void] [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 @($errors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ($text -notmatch '(?i)Set-(?!StrictMode)|Remove-|Restart-|Stop-|Start-Service|New-Item|Out-File|Add-Content|Write-Host|Write-Output|Invoke-WebRequest|RegistrationToken') `
        -Message 'het meetscript verandert niets, schrijft niets weg en raakt het token niet aan'
    Assert-True -Condition ($text -match "Name 'IsRegistered'" -and $text -notmatch "(?i)Get-ItemProperty[^\r\n]*RDInfraAgent'\s*\)?\s*$") `
        -Message 'uit het register wordt alleen IsRegistered gelezen'
    $facts = @([regex]::Matches($text, "Write-Fact -Name '(?<name>[a-z]+)'") | ForEach-Object { $_.Groups['name'].Value } | Sort-Object -Unique)
    Assert-Equal 'aadjoined,agenterrors,bootloader,bootstart,boottime,egresscatalog,egresslogin,evbroker,evgateway,evsocket,fbfailure,fbfirewall,fbreboot,fbresult,fwaudit,fwdrops,fwnoise,fwon,fwout,guestagent,lasterrorid,partial,probecount,probeerrlen,probeerrtext,probeexit,probekeys,probeoutlen,probeready,probestate,probeversion,rdagent,registered,svctimeouts,termservice,uptime,urlbad,urlgood,urllines,urltool,urlunknown' ($facts -join ',') `
        'de feiten die het meetscript meldt'
    $dynamic = @('fwdropa', 'fwdropb', 'fwdropc', 'fwdropd', 'fwdrope', 'fwdropf', 'fwdropg', 'fwdroph', 'fwdropi', 'fwdropj', 'fwdropk', 'fwdropl',
        'urlbada', 'urlbadb', 'urlbadc', 'urlbadd', 'probereasona', 'probereasonb', 'probereasonc', 'probereasond') + @((Get-ProofAvdTcpTargets).Keys)
    foreach ($fact in @($facts) + $dynamic) {
        Assert-True -Condition (ConvertFrom-ProofAvdFacts -Output "rise.$fact=True").ContainsKey($fact) -Message "de proef leest het feit $fact"
    }
    Assert-True -Condition ($text -match 'fwdropa' -and $text -notmatch "(?i)SourceAddress|LocalAddress|\['IpAddress'\]" -and $text -match 'Get-DropAddress') `
        -Message 'van geblokkeerde verbindingen gaan programmanaam, protocol, poort en een openbaar doeladres of de soort adres mee, nooit een bronadres'
    Assert-True -Condition ($text -match 'WaitForExit\(45000\)' -and $text -match 'WVDAgentUrlTool\.exe') `
        -Message 'de adrestool van de agent draait hoogstens 45 seconden en alleen zijn uitkomst gaat mee'
    Assert-True -Condition ($text -match 'ExecutionPolicy Bypass -Command "& ' -and $text -notmatch '-File "') `
        -Message 'de probe van het image start met de call-operator en niet met -File: -File laat het script dot-sourcen, en PowerShell weigert dat als het script en de sessie in een andere taalmodus staan (gemeten op 2026.12.5)'

    # The table of addresses in the script and the one of the pipeline are the same.
    $body = [regex]::Match($text, '(?s)\$targets = \[ordered\]@\{(?<body>.*?)\r?\n\}').Groups['body'].Value
    $inScript = [ordered]@{}
    foreach ($pair in [regex]::Matches($body, "(?m)^\s*(?<name>tcp[a-z]+) = '(?<target>[^']+)'")) {
        $inScript[$pair.Groups['name'].Value] = $pair.Groups['target'].Value
    }
    $inPipeline = Get-ProofAvdTcpTargets
    Assert-Equal (($inPipeline.Keys | ForEach-Object { "$_=$($inPipeline[$_])" }) -join ';') (($inScript.Keys | ForEach-Object { "$_=$($inScript[$_])" }) -join ';') `
        'de adressen die het meetscript test, zijn dezelfde als die de samenvatting kent'
    Assert-True -Condition ($inPipeline.Count -ge 10) -Message 'de tabel is niet leeg gelezen'
    $domainInScript = [regex]::Match($text, "\`$knownDomain = '(?<pattern>[^']+)'").Groups['pattern'].Value
    $domainInPipeline = & (Get-Module -Name RiseAvdProof) { $script:ServiceDomainPattern }
    Assert-True -Condition ($domainInScript.Length -gt 40) -Message 'het patroon met domeinen van Microsoft staat in het meetscript'
    Assert-Equal $domainInPipeline $domainInScript 'de lijst met bekende domeinen is in het script en in de proef dezelfde'
}

Invoke-RiseTest -Name 'AVD: het meetscript noemt van een geblokkeerde verbinding alleen een openbaar doeladres, of de soort adres' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'guest\Get-AvdGuestCheck.ps1'))
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $errors)
    foreach ($functionName in @('Get-DropAddress', 'ConvertFrom-DropEvent')) {
        $function = @($ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
        }, $true))
        Assert-Equal 1 $function.Count "de functie $functionName staat in het script"
        . ([scriptblock]::Create($function[0].Extent.Text))
    }
    $cases = [ordered]@{
        '20.50.80.209' = '20.50.80.209'
        '93.184.216.34' = '93.184.216.34'
        '168.63.129.16' = 'wireserver'
        '169.254.169.254' = 'imds'
        '169.254.1.1' = 'linklocal'
        '10.1.2.3' = 'private'
        '172.16.0.1' = 'private'
        '172.31.255.255' = 'private'
        '172.32.0.1' = '172.32.0.1'
        '192.168.1.1' = 'private'
        '192.169.0.1' = '192.169.0.1'
        '100.64.0.1' = 'shared'
        '100.127.255.255' = 'shared'
        '100.128.0.1' = '100.128.0.1'
        '127.0.0.1' = 'loopback'
        '0.0.0.0' = 'any'
        '224.0.0.251' = 'multicast'
        '239.255.255.250' = 'multicast'
        '255.255.255.255' = 'broadcast'
        'fe80::1%12' = 'ipv6'
        '2001:db8::1' = 'ipv6'
        '::ffff:20.50.80.209' = '20.50.80.209'
        '::ffff:10.0.0.5' = 'private'
        '' = 'other'
        'geen-adres' = 'other'
    }
    foreach ($address in $cases.Keys) {
        Assert-Equal $cases[$address] (Get-DropAddress -Text $address) "doeladres '$address'"
    }
    Assert-Equal 'other' (Get-DropAddress -Text $null) 'zonder adres de soort other'

    function New-DropRecord {
        param([string] $Direction = '%%14593', [string] $Application = '\device\harddiskvolume3\windows\system32\svchost.exe',
            [string] $Source = '203.0.113.7', [string] $Destination = '23.55.1.2', [string] $Port = '80', [string] $Protocol = '6')
        $xml = '<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>5157</EventID></System><EventData>' +
            "<Data Name=""ProcessID"">1234</Data><Data Name=""Application"">$Application</Data><Data Name=""Direction"">$Direction</Data>" +
            "<Data Name=""SourceAddress"">$Source</Data><Data Name=""SourcePort"">49822</Data><Data Name=""DestAddress"">$Destination</Data>" +
            "<Data Name=""DestPort"">$Port</Data><Data Name=""Protocol"">$Protocol</Data></EventData></Event>"
        return [pscustomobject]@{ Xml = $xml } | Add-Member -MemberType ScriptMethod -Name ToXml -Value { $this.Xml } -PassThru
    }
    $drop = ConvertFrom-DropEvent -Record (New-DropRecord)
    Assert-True -Condition ($drop.Kind -eq 'drop' -and $drop.Key -eq 'svchost.exe-tcp-80-23.55.1.2') -Message "een uitgaande verbinding naar een openbaar adres: $($drop.Key)"
    Assert-True -Condition ($drop.Key -notmatch '203\.0\.113\.7') -Message 'het bronadres komt nergens in de sleutel'
    Assert-Equal 'skip' (ConvertFrom-DropEvent -Record (New-DropRecord -Direction '%%14592')).Kind 'een inkomende verbinding telt niet mee'
    Assert-Equal 'noise' (ConvertFrom-DropEvent -Record (New-DropRecord -Destination '10.1.0.4')).Kind 'een uitgaande verbinding naar het eigen netwerk is ruis'
    Assert-Equal 'noise' (ConvertFrom-DropEvent -Record (New-DropRecord -Destination '224.0.0.251' -Port '5353' -Protocol '17')).Kind 'multicast is ruis'
    Assert-Equal 'RDAgent.exe-udp-53-wireserver' (ConvertFrom-DropEvent -Record (New-DropRecord -Application '\device\x\RDAgent.exe' -Destination '168.63.129.16' -Port '53' -Protocol '17')).Key `
        'de WireServer heet zo, met protocol en poort'
    Assert-Equal 'abcd.exe-icmp-0-20.1.2.3' (ConvertFrom-DropEvent -Record (New-DropRecord -Application '\device\x\a b$c;d.exe' -Destination '20.1.2.3' -Port '' -Protocol '1')).Key `
        'een programmanaam met vreemde tekens wordt schoongemaakt, een ontbrekende poort is 0'
    Assert-Equal 'ABCDEFGHIJKLMNOPQRSTUVWX-ip-123-20.1.2.3' (ConvertFrom-DropEvent -Record (New-DropRecord -Application '\device\x\ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.exe' -Destination '20.1.2.3' -Port '123' -Protocol '47')).Key `
        'een lange programmanaam wordt afgekapt op 24 tekens'
}

Invoke-RiseTest -Name 'AVD: een REST-aanroep probeert alleen opnieuw bij een tijdelijke fout en ruimt zijn bodybestand op' -Action {
    Reset-AvdFake
    $global:AVD_FAKE.Scenario.RestFailures = @('TooManyRequests (429)')
    $poolId = "/subscriptions/$script:Subscription/resourceGroups/rg-x/providers/Microsoft.DesktopVirtualization/hostPools/p"
    $result = Invoke-ProofAvdRest -Method patch -ResourceId $poolId -ApiVersion '2026-04-16' -SubscriptionId $script:Subscription `
        -Body @{ properties = @{ registrationInfo = @{ registrationTokenOperation = 'Delete' } } } -RetrySeconds 0
    Assert-True -Condition $result.Success -Message 'na een 429 lukt de tweede poging'
    Assert-Equal 2 @($global:AVD_FAKE.Calls | Where-Object { $_ -like 'rest --method patch*' }).Count 'twee pogingen'

    Reset-AvdFake
    $global:AVD_FAKE.Scenario.RestFailures = @('AuthorizationFailed')
    $result = Invoke-ProofAvdRest -Method get -ResourceId $poolId -ApiVersion '2026-04-16' -SubscriptionId $script:Subscription -RetrySeconds 0
    Assert-True -Condition (-not $result.Success) -Message 'een autorisatiefout is definitief'
    Assert-Equal 1 @($global:AVD_FAKE.Calls | Where-Object { $_ -like 'rest --method get*' }).Count 'een autorisatiefout wordt niet opnieuw geprobeerd'
    foreach ($bad in @('/andere/weg', '/subscriptions/x?api-version=1', '/subscriptions/x&y')) {
        $refused = $false
        try { [void] (Invoke-ProofAvdRest -Method get -ResourceId $bad -ApiVersion '2026-04-16' -SubscriptionId $script:Subscription) } catch { $refused = $true }
        Assert-True -Condition $refused -Message 'een resource-ID met een andere vorm of met een query in de URL wordt geweigerd'
    }
}

Invoke-RiseTest -Name 'AVD: het opruimen haalt de AVD-objecten in de goede volgorde weg, ook als iets mislukt, en alleen in een -avd-groep' -Action {
    Reset-AvdFake
    $group = 'rg-riseproof-r1a1-avd'
    foreach ($type in @('hostPools', 'applicationGroups', 'workspaces')) {
        $global:AVD_FAKE.Resources.Add([pscustomobject]@{
            id = "/subscriptions/$script:Subscription/resourceGroups/$group/providers/Microsoft.DesktopVirtualization/$type/x-$type"
            type = "Microsoft.DesktopVirtualization/$type"
            name = "x-$type"
        })
    }
    $outcome = Remove-ProofAvdObjects -ResourceGroup $group -SubscriptionId $script:Subscription -PollSeconds 0
    Assert-True -Condition $outcome.Success -Message 'de volgorde werkt: de fake weigert elke andere volgorde'
    Assert-Equal 'token-delete,avd-delete:workspaces,avd-delete:applicationGroups,avd-delete:hostPools' (
        @($global:AVD_FAKE.Events | Where-Object { $_ -like 'token-*' -or $_ -like 'avd-delete:*' }) -join ',') `
        'token intrekken, workspace, application group, host pool'
    Assert-True -Condition ($outcome.TokenRevoked -and $outcome.Found -eq 3 -and $outcome.Remaining -eq 0) -Message 'drie objecten gevonden, geen over'
    Assert-Equal 1 @($global:AVD_FAKE.Calls | Where-Object { $_ -like 'rest --method delete*force=true*' }).Count 'de host pool gaat met force weg'

    Reset-AvdFake
    $global:AVD_FAKE.Scenario.HostPoolDeleteFails = $true
    foreach ($type in @('hostPools', 'applicationGroups', 'workspaces')) {
        $global:AVD_FAKE.Resources.Add([pscustomobject]@{
            id = "/subscriptions/$script:Subscription/resourceGroups/$group/providers/Microsoft.DesktopVirtualization/$type/x-$type"
            type = "Microsoft.DesktopVirtualization/$type"
            name = "x-$type"
        })
    }
    $outcome = Remove-ProofAvdObjects -ResourceGroup $group -SubscriptionId $script:Subscription -PollSeconds 0 -VerifyAttempts 2
    Assert-True -Condition (-not $outcome.Success -and $outcome.Remaining -eq 1 -and ($outcome.Failed -join ',') -eq 'hostPools') `
        -Message 'een host pool die blijft staan, geeft Success false zonder dat er een fout wordt gegooid'

    Reset-AvdFake
    $fake = $global:AVD_FAKE
    foreach ($name in @($group, 'rg-riseproof-r1a1-northeurope')) {
        $fake.Groups[$name] = @{
            Tags = @{ 'rise-owner' = 'rise'; 'rise-purpose' = 'proof-vm'; 'rise-run' = 'r1a1' }
            Deleting = 0
            Gone = $false
        }
    }
    foreach ($type in @('hostPools', 'applicationGroups', 'workspaces')) {
        $fake.Resources.Add([pscustomobject]@{
            id = "/subscriptions/$script:Subscription/resourceGroups/$group/providers/Microsoft.DesktopVirtualization/$type/x-$type"
            type = "Microsoft.DesktopVirtualization/$type"
            name = "x-$type"
        })
    }
    $result = Remove-ProofGroups `
        -Names @('rg-riseproof-r1a1-northeurope', $group) `
        -SubscriptionId $script:Subscription `
        -RunTag 'r1a1' `
        -TimeoutMinutes 0.5 `
        -PollSeconds 0
    Assert-Equal 2 @($result.Requested).Count 'beide groepen worden verwijderd'
    Assert-Equal 0 @($result.AvdIncomplete).Count 'de AVD-objecten gingen netjes'
    Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'resource-list' } | Select-Object -First 1).Count 'de AVD-groep wordt gelezen'
    Assert-Equal 0 @($fake.Calls | Where-Object { $_ -like 'resource list*rg-riseproof-r1a1-northeurope*' }).Count 'een gewone groep wordt niet op AVD-objecten gelezen'
    $order = @($fake.Events | Where-Object { $_ -like 'avd-delete:*' -or $_ -like 'group-delete:*' })
    Assert-Equal "group-delete:rg-riseproof-r1a1-northeurope,avd-delete:workspaces,avd-delete:applicationGroups,avd-delete:hostPools,group-delete:$group" ($order -join ',') `
        'eerst de verwijdering van de gewone groep aanvragen, dan de AVD-objecten in volgorde, dan de AVD-groep'
}

Invoke-RiseTest -Name 'AVD: het gastscript installeert met een beschermd token en zegt alleen wat het doet' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Install-AvdAgent.ps1'
    $text = [System.IO.File]::ReadAllText($path)
    $errors = $null
    $tokens = $null
    [void] [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 @($errors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ($text -match 'linkid=\$LinkId' -and $text -match "'2310011'" -and $text -match "'2311028'") `
        -Message 'agent en boot loader komen van de Microsoft-links'
    Assert-True -Condition ($text -match 'Get-AuthenticodeSignature' -and $text -match 'O=Microsoft Corporation' -and $text -match 'InvalidSignature') `
        -Message 'de handtekening van Microsoft wordt gecontroleerd vóór het installeren'
    Assert-True -Condition ($text -match 'REGISTRATIONTOKEN=\$RegistrationToken' -and $text -match "'/quiet', '/qn', '/norestart'") `
        -Message 'het token gaat in de installatieopdracht van de agent, stil en zonder herstart'
    Assert-True -Condition ($text -match 'AzureAdJoined' -and $text -match "NotJoined") -Message 'de Entra-join wordt gecontroleerd en een host zonder join mislukt'
    Assert-True -Condition ($text -match '1618' -and $text -match '3010') -Message 'exitcode 1618 wordt opnieuw geprobeerd en 3010 telt als gelukt'
    Assert-True -Condition ($text -notmatch '(?i)/l\*v|/log\b|-Verbose|Out-File|Set-Content|Add-Content|Tee-Object|Start-Transcript|Write-Host|Write-Output|Write-Verbose|Write-Debug') `
        -Message 'geen installatielog, geen bestand en geen andere uitvoer dan Write-Fact'
    $withToken = @($text -split "`n" | Where-Object { $_ -match '(?i)\$RegistrationToken' })
    Assert-Equal 2 $withToken.Count 'het token komt voor in de parameter en in de ene installatieopdracht'
    Assert-True -Condition (@($withToken | Where-Object { $_ -match 'Write-|\[Console\]' }).Count -eq 0) -Message 'het token gaat nergens naar de uitvoer'
    $factPattern = 'Write-Fact -Name (?:''(?<name>[a-z]+)''|\(''(?<prefix>[a-z]+)'' \+ \$Name\))'
    $facts = @([regex]::Matches($text, $factPattern) | ForEach-Object {
        if ($_.Groups['name'].Success) { $_.Groups['name'].Value } else { $_.Groups['prefix'].Value + '*' }
    } | Sort-Object -Unique)
    Assert-Equal 'aadjoined,agentexit,auditset,bootloaderexit,error,firstboot,result,signature*' ($facts -join ',') 'de feiten die het script meldt'
    foreach ($fact in @('aadjoined', 'agentexit', 'auditset', 'bootloaderexit', 'error', 'firstboot', 'result', 'signatureagent', 'signaturebootloader')) {
        Assert-True -Condition (ConvertFrom-ProofAvdFacts -Output "rise.$fact=ok").ContainsKey($fact) -Message "de proef leest het feit $fact"
    }
    Assert-True -Condition ($text -match 'auditpol\.exe" /set ''/subcategory:\{0CCE9226-69AE-11D9-BED3-505054503030\}'' /failure:enable') `
        -Message 'de registratie van tegengehouden verbindingen gaat aan, met het id van de subcategorie dat in elke taal geldt'
    Assert-True -Condition ($text -match 'Remove-Item -LiteralPath \$directory') -Message 'de gedownloade bestanden gaan weg'
}

Invoke-RiseTest -Name 'AVD: de samenvatting toont de keten en wat niet bewezen is, zonder ID''s of tokens, en Assert-ProofAccess eist de AVD-rechten' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NeverAvailable = @('riseproof-02'); FirewallDrops = @('riseproof-03'); AuditFails = @('riseproof-04'); ProbeSilent = @('riseproof-03') }
    $state = [pscustomobject]@{
        Passed = $false; RequiredVms = 4; ReadyVms = 4; Image = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'
        Rounds = @(); RegionsUsed = @('northeurope'); RegionsDropped = @(); InjectQuota = $false; InjectedVCpus = 20
        PolicyTest = 'Overgeslagen op verzoek.'; Avd = $run.State; Cleanup = 'Alles verwijderd.'
        EstimatedCost = [decimal] 1.5; Notes = [System.Collections.Generic.List[string]]::new()
    }
    $markdown = Format-ProofSummary -State $state
    Assert-True -Condition ($markdown -match '## AVD-proef \(P-16\)' -and $markdown -match '\*\*Uitkomst AVD: NIET GESLAAGD\.\*\*') `
        -Message 'het AVD-deel staat in de samenvatting'
    Assert-True -Condition ($markdown -match 'rp616492-02' -and $markdown -match 'UrlsAccessibleCheck' -and $markdown -match 'Achtergebleven in Microsoft Entra') `
        -Message 'de hosts, de mislukte controle en de achtergebleven apparaten staan erin'
    Assert-True -Condition ($markdown -match 'Gemeten in de VM na de herstart' -and $markdown -match 'rp616492-02: .*BootLoader Running; RdAgent Running; TermService Running; VM-agent Running; geregistreerd 1; Entra-join YES; eerste start van het image: success, een deel van het beleid werkt pas na een herstart; firewall standaard uitgaand \(Domain, Private, Public\): Block-Block-Block, aan: True-True-True; probe van het image: ready false, versie 2026\.12\.4, redenen: appcontrol-allow-not-enforced, appcontrol-deny-not-enforced; agentfouten in het logboek \(laatste uur\) 0; uitgaand: login True, catalogus True; ') `
        -Message 'wat de VM van zichzelf zegt, staat bij de mislukte host'
    Assert-True -Condition ($markdown -match 'uitgaand: login True, catalogus True; firewall hield niets tegen \(de registratie van tegengehouden verbindingen staat aan\); boot loader start: delayed; agentmelding sinds het opstarten: gebeurtenis 3277 van de agent \(volgens Microsoft: fout bij de broker of de registratie\), 2x; adrestool van de agent: 4 bereikbaar, 2 niet bereikbaar \(gcs\.prod\.monitoring\.core\.windows\.net, azkms\.core\.windows\.net\); TCP-test als SYSTEM vanuit PowerShell \(niet de agent zelf\): 10 van 11 bereikt; niet bereikt: azkms\.core\.windows\.net:1688; agentversie 1\.0\.9999\.1200 \(bijwerken: Succeeded\); VM: ProvisioningState/succeeded, PowerState/running; VM-agent: Ready 2\.7\.41491\.1124\.') `
        -Message 'de uitkomst van de firewall, de boot loader, de agentmeldingen, de adrestool, de TCP-test en de agentversie staan erbij, en wat Azure van de VM zegt'
    Assert-True -Condition ($markdown -match 'rp616492-03: .*firewall hield 14 uitgaande verbinding\(en\) tegen, waarvan 9 naar niet-routeerbare adressen \(programma-protocol-poort-adres-aantal\): svchost\.exe-tcp-80-23\.55\.1\.2-3, RDAgent\.exe-tcp-443-20\.50\.80\.209-2;' -and
            $markdown -match 'rp616492-03: .*de meting in de VM was niet volledig: een onderdeel gaf een fout') `
        -Message 'van tegengehouden verbindingen staan programma, protocol, poort, openbaar doeladres en aantal in de samenvatting, en een gedeeltelijke meting wordt gemeld'
    Assert-True -Condition ($markdown -match 'rp616492-04: .*de registratie van tegengehouden verbindingen aanzetten mislukte bij de installatie') `
        -Message 'een installatie die de registratie niet kon aanzetten, zegt dat'
    Assert-True -Condition ($markdown -match 'rp616492-03: .*probe van het image: ready unknown \(het antwoord had niet de verwachte velden: afsluitcode 1, 0 tekens uitvoer, 64 tekens foutuitvoer, eerste foutregel File-C--RISE-probe\.ps1-cannot-be-loaded, velden van het document: none\);') `
        -Message 'een probe zonder bruikbaar antwoord toont afsluitcode, lengtes, de eerste foutregel en de velden, zodat de oorzaak te zien is'
    Assert-True -Condition ($markdown -notmatch 'rp616492-02: .*het antwoord had niet de verwachte velden') -Message 'een probe die gewoon antwoordt, krijgt die toelichting niet'
    Assert-True -Condition ($markdown -match 'Niet getoond door deze proef: inloggen door een student') -Message 'wat niet bewezen is, staat erbij'
    Assert-True -Condition ($markdown -notlike "*$script:Token*" -and $markdown -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}' -and $markdown -notmatch 'subscriptions/') `
        -Message 'geen token en geen ID in de samenvatting'
    $without = Format-ProofSummary -State ([pscustomobject]@{
        Passed = $true; RequiredVms = 1; ReadyVms = 1; Rounds = @(); RegionsUsed = @(); RegionsDropped = @(); InjectQuota = $false
        InjectedVCpus = 20; PolicyTest = 'x'; Cleanup = 'y'; EstimatedCost = [decimal] 0; Notes = @()
    })
    Assert-True -Condition ($without -notmatch 'AVD-proef') -Message 'zonder AVD verandert de samenvatting niet'
    Assert-Equal ([decimal] 0.18) (Get-ProofAvdEgressCost -RegionCount 3 -Hours 1) 'de raming van het uitgaande verkeer: 0,06 USD per regio per uur'
    Assert-Equal ([decimal] 0) (Get-ProofAvdEgressCost -RegionCount 0 -Hours 5) 'zonder regio geen kosten'

    $reader = {
        param($Id)
        [pscustomobject]@{ Success = $true; Items = @([pscustomobject]@{
            actions = @('Microsoft.Resources/*', 'Microsoft.Compute/*', 'Microsoft.Network/*'); notActions = @()
        }) }
    }
    $contributor = {
        param($Id)
        [pscustomobject]@{ Success = $true; Items = @([pscustomobject]@{
            actions = @('*'); notActions = @('Microsoft.Authorization/*/Write', 'Microsoft.Authorization/*/Delete')
        }) }
    }
    Assert-Equal 'ok' (& { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $reader; 'ok' }) 'zonder AVD zijn de bekende rechten genoeg'
    $thrown = $null
    try { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $reader -Avd } catch { $thrown = $_.Exception.Message }
    Assert-True -Condition ($null -ne $thrown) -Message 'met AVD ontbreken de rechten voor Microsoft.DesktopVirtualization'
    Assert-Equal 'ok' (& { Assert-ProofAccess -SubscriptionId 'x' -PermissionReader $contributor -Avd; 'ok' }) 'Contributor zonder roltoewijzingen heeft genoeg voor de AVD-fase'
}

Invoke-RiseTest -Name 'AVD: de workflow en het script vragen om de AVD-regio en controleren de invoer vóór de goedkeuring' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $script:Repository '.github\workflows\proof-vm-creation.yml'))
    foreach ($input in @('avd', 'avd_hosts', 'avd_region')) {
        Assert-True -Condition ($text -match "(?m)^      ${input}:\s*$") -Message "invoer $input bestaat"
    }
    Assert-True -Condition ($text -match '(?s)\n      avd:\s*\r?\n.*?\n        default: false\s*\r?\n        type: boolean') -Message 'avd staat standaard uit'
    Assert-True -Condition ($text -match '(?s)\n      avd_region:\s*\r?\n.*?\n        default: ''''\s*\r?\n') -Message 'er is geen standaardregio voor de AVD-objecten'
    Assert-True -Condition ($text -match '(?s)\n  check:.*avd_hosts moet een geheel getal van 1 tot 6.*avd_region is verplicht bij avd.*\n  vm-creation:') `
        -Message 'avd_hosts en avd_region worden gecontroleerd in de job vóór de goedkeuring'
    Assert-True -Condition ($text -match '(?s)\n  check:.*Test-Avd\.ps1.*\n  vm-creation:') -Message 'de AVD-tests draaien vóór de goedkeuring'
    Assert-True -Condition ($text -match '-Avd:\(\[bool\]::Parse\(\$env:RISE_PROOF_AVD\)\)' -and $text -match '-AvdRegion \$env:RISE_PROOF_AVD_REGION' -and
        $text -match '-AvdHosts \(\[int\] \$env:RISE_PROOF_AVD_HOSTS\)') -Message 'de invoer gaat via omgevingsvariabelen naar het script'
    $script = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'Invoke-VmCreationProof.ps1'))
    Assert-True -Condition ($script -match 'Register-ProofSecretMask -Value \$adminSecret' -and $script -notmatch '::add-mask::\$') `
        -Message 'het wachtwoord gaat door dezelfde escapefunctie als het token'
    Assert-True -Condition ($script -match 'AvdRegion is verplicht bij -Avd') -Message 'het script weigert -Avd zonder regio'
    Assert-True -Condition ($script -match 'AddMinutes\(50\)' -and $script -match '-MaxMinutes \$\(if \(\$Avd\) \{ 25 \} else \{ 45 \}\)') `
        -Message 'een harde tijdgrens voor alles vóór het opruimen en kortere VM-rondes met AVD'
    Assert-True -Condition ($text -match "(?m)^      rise_profile:\s*$" -and $text -match '(?s)\n      rise_profile:\s*\r?\n.*?\n        default: true\s*\r?\n        type: boolean' -and
        $text -match '-RiseProfile:\(\[bool\]::Parse\(\$env:RISE_PROOF_RISE_PROFILE\)\)') `
        -Message 'de invoer rise_profile staat standaard aan en gaat naar het script'
    Assert-True -Condition ($script -match "-like 'gallery:\*'" -and $script -match 'New-ProofRiseProfileUserData' -and $script -match '-UserData \$userData' -and $script -match '-RiseProfileId \$riseProfileId') `
        -Message 'bij een gallery-image gaat het profiel als userData naar elke VM en de AVD-fase weet het'
}

Invoke-RiseTest -Name 'AVD: het profiel gaat als userData naar de VM en een run zonder lockdown slaagt niet' -Action {
    # The profile: valid for the first start of a RISE image, as small as possible.
    $userData = New-ProofRiseProfileUserData
    $profile = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($userData)) | ConvertFrom-Json
    Assert-True -Condition ($profile.schemaVersion -eq 1 -and $profile.profileId -eq 'avd-proof' -and $profile.packs -is [array] -and $profile.apps -is [array] -and $profile.sites -is [array]) `
        -Message 'het profiel heeft de vorm van het schema van het image'
    Assert-Equal 0 (@($profile.packs).Count + @($profile.apps).Count + @($profile.sites).Count) 'geen pakketten, apps of sites: het kleinste geldige profiel'
    Assert-Equal 'apps,packs,profileId,schemaVersion,sites' ((@($profile.PSObject.Properties.Name) | Sort-Object) -join ',') 'alleen de velden van het schema'
    $threw = $false
    try { [void] (New-ProofRiseProfileUserData -ProfileId 'geen spaties') } catch { $threw = $true }
    Assert-True -Condition $threw -Message 'een profileId buiten het patroon van het schema wordt geweigerd'

    # The VM parameters only carry userData when it is given.
    $vm = [pscustomobject]@{
        Name = 'riseproof-01'; Region = 'westeurope'; Zone = '3'; VmSize = 'Standard_D4s_v5'; SubnetId = '/subscriptions/x/resourceGroups/y/providers/Microsoft.Network/virtualNetworks/v/subnets/s'
        DiskController = 'SCSI'; Image = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'
    }
    $tags = [ordered]@{ a = 'b' }
    $without = New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags | ConvertFrom-Json
    Assert-True -Condition ($null -eq $without.parameters.PSObject.Properties['userData']) -Message 'zonder profiel gaat er geen userData mee'
    $with = New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags -UserData $userData | ConvertFrom-Json
    Assert-Equal $userData $with.parameters.userData.value 'met profiel gaat het als parameter userData mee'
    foreach ($bad in @("abc`n", 'a b', '<script>', 'abc!')) {
        $threw = $false
        try { [void] (New-ProofVmParametersJson -Vm $vm -Password 'x' -Tags $tags -UserData $bad) } catch { $threw = $true }
        Assert-True -Condition $threw -Message "userData is alleen base64: '$($bad.Trim())' wordt geweigerd"
    }

    # The template turns an empty value into no property at all.
    $template = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'vm.template.json')) | ConvertFrom-Json
    Assert-True -Condition ($template.parameters.userData.type -eq 'string' -and $template.parameters.userData.defaultValue -eq '') -Message 'de sjabloonparameter userData is een tekst, standaard leeg'
    $vmResource = @($template.resources | Where-Object { $_.type -eq 'Microsoft.Compute/virtualMachines' })[0]
    Assert-True -Condition ($vmResource.properties.userData -like "*empty(parameters('userData'))*json('null')*parameters('userData')*") `
        -Message 'een lege userData laat de eigenschap weg'

    # Whether the lockdown applied, from the facts of the guest check.
    $good = @{ fbresult = 'success'; fbfailure = 'none'; fwout = 'Block-Block-Block' }
    Assert-Equal '' (Get-ProofAvdLockdownProblem -Facts $good) 'eerste start geslaagd en firewall dicht: in orde'
    Assert-Equal 'eerste start van het image: failed (profile-missing); firewall standaard uitgaand: Allow-Allow-Allow' `
        (Get-ProofAvdLockdownProblem -Facts @{ fbresult = 'failed'; fbfailure = 'profile-missing'; fwout = 'Allow-Allow-Allow' }) 'zonder profiel: beide problemen'
    Assert-Equal 'firewall standaard uitgaand: Block-Allow-Block' (Get-ProofAvdLockdownProblem -Facts @{ fbresult = 'success'; fwout = 'Block-Allow-Block' }) 'één profiel dat openstaat'
    Assert-Equal 'eerste start van het image: none; firewall standaard uitgaand: Allow-Allow-Allow' `
        (Get-ProofAvdLockdownProblem -Facts @{ fbresult = 'none'; fwout = 'Allow-Allow-Allow' }) 'geen eerste start gevonden telt als niet toegepast'
    Assert-Equal 'geen meting van de eerste start en de firewall' (Get-ProofAvdLockdownProblem -Facts $null) 'zonder meting is er geen bewijs'
    Assert-Equal 'eerste start van het image: onbekend; firewall standaard uitgaand: onbekend' (Get-ProofAvdLockdownProblem -Facts @{}) 'lege feiten zijn onbekend'

    # In a run: with a profile the run passes only when the lockdown applied on every host.
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof'
    Assert-True -Condition ($run.State.Passed -and $run.State.Verdict -like '*De lockdown van het image was bij elke host toegepast*') -Message "met lockdown slaagt de run ($($run.State.Verdict))"
    Assert-Equal 0 @($run.State.Hosts | Where-Object { $_.LockdownProblem }).Count 'geen host met een probleem'
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -Scenario @{ NoLockdown = @('riseproof-03') }
    $open = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition (-not $run.State.Passed) -Message 'een host zonder lockdown laat de run niet slagen, ook al doorliep de keten'
    Assert-Equal 3 @($run.State.Hosts | Where-Object { $_.Drained }).Count 'de keten zelf liep voor alle hosts door'
    Assert-Equal 'eerste start van het image: failed (profile-missing); firewall standaard uitgaand: Allow-Allow-Allow' $open.LockdownProblem 'de host noemt wat er mis was'
    Assert-True -Condition ($run.State.Verdict -like '*de lockdown van het image was bij 1 host(s) niet toegepast*niets zegt over een dichte firewall*') -Message 'de uitkomst zegt het ook'
    $run = Invoke-AvdFakeRun -Hosts 3 -Scenario @{ NoLockdown = @('riseproof-03') }
    Assert-True -Condition $run.State.Passed -Message 'zonder profiel (Marketplace-image of een nulmeting) is de lockdown geen eis'
}

Invoke-RiseTest -Name 'AVD: de samenvatting zegt of het profiel is meegegeven en per host of de lockdown is toegepast' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -Scenario @{ NoLockdown = @('riseproof-04') }
    $state = [pscustomobject]@{
        Passed = $false; RequiredVms = 4; ReadyVms = 4; Image = 'gallery:rg-rise-gallery-primary/rise_exam_primary/rise-win11-exam/2026.12.4'; RiseProfile = 'avd-proof'
        Rounds = @(); RegionsUsed = @('westeurope'); RegionsDropped = @(); InjectQuota = $false; InjectedVCpus = 20
        PolicyTest = 'Overgeslagen op verzoek.'; Avd = $run.State; Cleanup = 'Alles verwijderd.'
        EstimatedCost = [decimal] 1.5; Notes = [System.Collections.Generic.List[string]]::new()
    }
    $markdown = Format-ProofSummary -State $state
    Assert-True -Condition ($markdown -match 'Profiel in de userData van elke VM: avd-proof \(geen pakketten, geen apps, geen sites\)') -Message 'het profiel staat in de eisen'
    Assert-True -Condition ($markdown -match 'Lockdown van het image \(profiel avd-proof\): NIET toegepast bij 1 van de 3 hosts') -Message 'de samenvatting van de AVD-fase zegt hoeveel hosts geen lockdown hadden'
    Assert-True -Condition ($markdown -match 'rp616492-04: .*eerste start van het image: failed \(profile-missing\); firewall standaard uitgaand \(Domain, Private, Public\): Allow-Allow-Allow, aan: True-True-True;') `
        -Message 'bij de host staan de eerste start en de firewall'
    Assert-True -Condition ($markdown -match 'rp616492-04: .*DE LOCKDOWN IS NIET TOEGEPAST: eerste start van het image: failed \(profile-missing\); firewall standaard uitgaand: Allow-Allow-Allow') `
        -Message 'en met hoofdletters dat de lockdown ontbrak'
    Assert-True -Condition ($markdown -notmatch 'rp616492-02: .*DE LOCKDOWN IS NIET TOEGEPAST') -Message 'een host met lockdown krijgt die melding niet'
    $noProfile = $state.PSObject.Copy()
    $noProfile.RiseProfile = ''
    Assert-True -Condition ((Format-ProofSummary -State $noProfile) -match 'Geen profiel meegegeven: een RISE-image past zijn lockdown dan niet toe') -Message 'zonder profiel zegt de samenvatting dat het een nulmeting is'
    $marketplace = $state.PSObject.Copy()
    $marketplace.Image = 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest'
    $marketplace.RiseProfile = ''
    Assert-True -Condition ((Format-ProofSummary -State $marketplace) -notmatch '(?m)^- (Geen profiel|Profiel)') -Message 'bij een Marketplace-image komt het profiel niet ter sprake bij de eisen'
}

function New-CiFakeEvidence {
    # The result of Export-CodeIntegrityEvents.ps1 as the fake VM hands it out: gzip and base64 of <Events> with the events of
    # the fixture of the tool, and a comment of random text that does not compress (the tool skips comments), so that
    # more than one chunk is needed.
    param([int] $ChunkSize = 3000)

    $fixture = [System.IO.File]::ReadAllText((Join-Path $script:Repository 'image\tests\fixtures\appcontrol-audit\platform.xml'))
    $random = [byte[]]::new(5000)
    [System.Random]::new(7).NextBytes($random)
    $text = '<Events><!-- ' + [Convert]::ToBase64String($random) + ' -->' + $fixture + '</Events>'
    $bytes = $script:Utf8.GetBytes($text)
    $stream = [System.IO.MemoryStream]::new()
    $gzip = [System.IO.Compression.GZipStream]::new($stream, [System.IO.Compression.CompressionMode]::Compress)
    $gzip.Write($bytes, 0, $bytes.Length)
    $gzip.Dispose()
    $base64 = [Convert]::ToBase64String($stream.ToArray())
    $chunks = [System.Collections.Generic.List[string]]::new()
    for ($offset = 0; $offset -lt $base64.Length; $offset += $ChunkSize) {
        $chunks.Add($base64.Substring($offset, [Math]::Min($ChunkSize, $base64.Length - $offset)))
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hash = [BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::ASCII.GetBytes($base64))).Replace('-', '').ToLowerInvariant()
    return @{ Chunks = @($chunks); Length = $base64.Length; Sha256 = $hash; Kept = 2 }
}

Invoke-RiseTest -Name 'AVD: met -AgentInstall image gaat het token naar het script van het image en niet naar een eigen installatiescript' -Action {
    $run = Invoke-AvdFakeRun -Hosts 2 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ ConstrainedHosts = @('riseproof-04') }
    $state = $run.State
    $fake = $global:AVD_FAKE
    Assert-True -Condition $state.Passed -Message "de keten slaagt met het script van het image ($($state.Verdict))"
    Assert-Equal 'image' $state.AgentInstall 'de uitkomst zegt hoe de agent is geinstalleerd'
    Assert-Equal 0 @($fake.Events | Where-Object { $_ -like 'control-put:*' }).Count 'slaagt de eerste poging, dan zijn er geen controles'
    Assert-Sequence -Commands @($fake.Events) -ExpectedInOrder @(
        'ext-put:', 'first-put:', 'first-delete:', 'restart:', 'settle-put:', 'settle-delete:', 'rc-put:', 'rc-delete:', 'token-delete', 'session-list', 'restart:', 'check-put:'
    ) -Message 'de volgorde van de engine: extensie, de eerste start afwachten, herstarten, wachten op het bewijs van de kanarie, dan pas de registratie; de herstart van de proef komt daarna'
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'restart:*' }).Count 'elke VM wordt twee keer herstart: na de eerste start en na de registratie'
    Assert-True -Condition ($state.Phases.Contains('eerste-start') -and $state.Phases.Contains('kanarie')) -Message 'de eerste start en de herstart, en het wachten op de kanarie, hebben een eigen fase'
    $settleBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-settle1' -and $_.Method -eq 'put' })
    Assert-Equal 2 $settleBodies.Count 'een Run Command voor het wachten op de kanarie per host, onder een eigen naam'
    foreach ($bodyItem in $settleBodies) {
        $json = $bodyItem.Json | ConvertFrom-Json
        Assert-True -Condition ($null -eq $json.properties.PSObject.Properties['protectedParameters'] -and $json.properties.parameters[0].name -eq 'WaitSeconds' -and $json.properties.parameters[0].value -eq '600' -and
            $json.properties.timeoutInSeconds -eq 780 -and $bodyItem.Json -notlike "*$script:Token*" -and $json.properties.source.script -match 'enforcement\.json' -and $json.properties.source.script -notmatch 'RegistrationToken|msiexec|Start-Process') `
            -Message 'dat Run Command heeft geen token en geen beschermde parameter, wacht hoogstens 600 seconden op het bewijs en mag 780 seconden lopen'
    }
    foreach ($item in $state.Hosts) {
        Assert-True -Condition ($item.SettleAttempts -eq 1 -and $item.SettleDone -and $item.SettleUptime -eq '71' -and $item.SettleLang -eq 'FullLanguage' -and $item.SettleProof -eq 'proven' -and $item.SettleSeconds -eq '214' -and
            $item.SettleProofAt -eq '285' -and $item.SettleState -eq 'blocked' -and $item.SettleAfter -eq '49' -and $item.SettleRepair -eq 'service-restart' -and $item.SettleDetails.Count -eq 0 -and
            $item.SettleTimeline.Count -eq 3 -and $item.SettleTimeline[1] -eq '128-C-dot-ok-R' -and $item.SettleSamples -eq '22' -and $item.SettleChanges -eq '3' -and $item.RegisterAttempts -eq 1) `
            -Message "$($item.VmName): de VM wachtte na de herstart in een poging op de kanarie, met een tijdlijn, en de registratie had een poging"
    }
    $firstBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-first' -and $_.Method -eq 'put' })
    Assert-Equal 2 $firstBodies.Count 'een run command voor de eerste start per host'
    foreach ($bodyItem in $firstBodies) {
        $json = $bodyItem.Json | ConvertFrom-Json
        Assert-True -Condition ($json.properties.source.script -match 'first-boot\.json' -and $json.properties.source.script -notmatch 'RegistrationToken|msiexec|Start-Process' -and
            $null -eq $json.properties.PSObject.Properties['protectedParameters'] -and $json.properties.timeoutInSeconds -eq 900) `
            -Message 'dat run command wacht alleen op de eerste start: geen token, geen installatie'
    }
    foreach ($item in $state.Hosts) {
        Assert-True -Condition ($item.FirstSeconds -eq '74' -and $item.FirstPending -eq '2' -and $null -ne $item.FirstRestartSeconds -and $item.RegisterGate -eq 'yes' -and $item.Vendor -eq 'yes' -and
            $item.RegisterSeconds -eq '118' -and $item.EnforceState -eq 'blocked' -and $item.EnforceAfter -eq '52') `
            -Message "$($item.VmName): de eerste start, de herstart, de registratie en het bewijs van de kanarie staan bij de host"
    }
    Assert-Equal 'FullLanguage' (@($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0].LanguageMode) 'de taalmodus van het gastscript staat bij de host'
    Assert-Equal 'ConstrainedLanguage' (@($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0].LanguageMode) 'ook als die ConstrainedLanguage is'
    foreach ($item in $state.Hosts) {
        Assert-True -Condition ($item.InstallVia -eq 'image' -and $item.AgentExit -eq '0' -and $item.BootLoaderExit -eq '0' -and $item.RegisterExit -eq '0' -and $item.Drained) `
            -Message "$($item.VmName): geinstalleerd door het image, exitcode 0, de hele keten doorlopen"
    }
    $bodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-join' -and $_.Method -eq 'put' })
    Assert-Equal 2 $bodies.Count 'een run command voor de agent per host'
    foreach ($bodyItem in $bodies) {
        $json = $bodyItem.Json | ConvertFrom-Json
        $scriptText = [string] $json.properties.source.script
        Assert-True -Condition ($scriptText -match 'register-host\.ps1' -and $scriptText -match '-Apply' -and $scriptText -match 'first-boot\.json' -and $scriptText -notmatch 'msiexec|Start-Process') `
            -Message 'het run command wacht op de eerste start en roept register-host.ps1 aan; het installeert zelf niets'
        Assert-Equal 'RegistrationToken' $json.properties.protectedParameters[0].name 'het token gaat als beschermde parameter'
        Assert-True -Condition ($scriptText -notlike "*$script:Token*" -and $null -eq $json.properties.PSObject.Properties['parameters']) `
            -Message 'het token staat niet in het script en niet als gewone parameter'
    }
    $logText = (@($run.Log | Where-Object { $_ -notlike '::add-mask::*' })) -join "`n"
    Assert-True -Condition ($logText -notlike "*$script:Token*" -and $logText -match 'door register-host\.ps1 van het image') -Message 'het log zegt wie installeert en toont het token niet'
    $markdown = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($markdown -match 'geinstalleerd door C:\\RISE\\bin\\register-host\.ps1 van het image') -Message 'de samenvatting zegt dat het image de agent installeerde'
    Assert-True -Condition ($markdown -match 'De volgorde van de engine op een RISE-image' -and
        $markdown -match 'rp\d{6}-03: eerste start 74 s \(2 onderdeel/onderdelen van het beleid wachten op een herstart\); herstart \d+ s; wachten op de kanarie, poging 1: het Run Command begon toen de VM 71 s draaide, taalmodus FullLanguage; bewijs van de kanarie na 214 s \(de VM draaide 285 s\); kanarie: blocked na 49 s, hersteld door service-restart; tijdlijn tijdens het wachten \(22 metingen, 3 veranderingen\): 71 F ok - R; 128 C dot ok R; 236 F ok - R; register-host\.ps1 118 s \(exitcode 0; het script van het image kent de registratiepoort; installatiebestanden uit C:\\RISE\\vendor van het image\); kanarie: blocked na 52 s\.') `
        -Message 'de samenvatting toont per host de eerste start, de herstart, het wachten op de kanarie met zijn tijdlijn, de registratie en het bewijs van de kanarie'
    Assert-True -Condition ($markdown -match 'Taalmodus van PowerShell in het Run Command van de registratie: ConstrainedLanguage \(1x\), FullLanguage \(1x\)\.') -Message 'de samenvatting toont de taalmodus per soort, met aantallen'
    $language03 = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0].Language
    $language04 = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0].Language
    Assert-True -Condition ($language03.clmthis -eq 'FullLanguage' -and $language04.clmthis -eq 'ConstrainedLanguage' -and $language04.clmfilestatic -like 'refused-Cannot-invoke-method*') `
        -Message 'de meting van de taalmodus na de herstart staat per host in de uitkomst, met de reden van een geweigerde aanroep'
    Assert-True -Condition ($markdown -match 'PowerShell in de VM na de herstart' -and $markdown -match 'rp\d{6}-04: dit script draait in ConstrainedLanguage; een nieuwe sessie van powershell\.exe krijgt ConstrainedLanguage; toegestaan: methode op een tekst, methode op een datum, statische methode van \[regex\], statisch lid van \[System\.Environment\]; geweigerd: statische methode van \[System\.IO\.File\] \(Cannot-invoke-method\.-Method-invocation-is-support\); ' `
            -and $markdown -match 'powershell\.exe -File C:\\RISE\\probe\.ps1: exit1-out0-err334 \(eerste foutregel C--RISE-probe\.ps1---Cannot-dot-source-this-command-beca\); de probe met de call-operator: exit0-out480-err0') `
        -Message 'de samenvatting toont wat PowerShell in de VM toestaat en weigert, en wat -File en de call-operator met de probe deden'
    $checkBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-check' -and $_.Method -eq 'put' })
    Assert-True -Condition (@($checkBodies | Where-Object { $_.Json -match 'clmreduced' -and $_.Json -match 'WaitForExit' }).Count -ge 2 -and @($checkBodies | Where-Object { $_.Json -match 'clmthis' }).Count -eq 0 `
            -and @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-lang' -and $_.Method -eq 'put' -and $_.Json -match 'clmthis' }).Count -eq 2) `
        -Message 'de meting na de herstart bevat het deel voor een beperkte taalmodus voor het deel met .NET, en de taalmeting is een eigen Run Command per host onder een eigen naam'
    $scriptRun = Invoke-AvdFakeRun -Hosts 2 -RiseProfileId 'avd-proof' -AgentInstall script
    Assert-True -Condition ($scriptRun.State.Passed -and ((Format-ProofAvdLines -Avd $scriptRun.State) -join "`n") -match 'geinstalleerd door het eigen script van de proef') `
        -Message 'met -AgentInstall script blijft het eigen script van de proef en de samenvatting zegt dat'
    Assert-True -Condition (((Format-ProofAvdLines -Avd $scriptRun.State) -join "`n") -notmatch 'Taalmodus van PowerShell in het Run Command van de registratie') -Message 'zonder gemeten taalmodus komt de regel er niet'
}

Invoke-RiseTest -Name 'AVD: een mislukte installatie door het image toont de reden van register-host.ps1 en houdt de andere hosts niet tegen' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ AgentFails = @('riseproof-04') }
    $state = $run.State
    Assert-True -Condition (-not $state.Passed) -Message 'de run slaagt niet'
    $failed = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0]
    Assert-Equal 'agent: RegisterHostFailed (FOUT-registration-not-confirmed)' $failed.Failure 'de reden noemt de fout van het script, kort en zonder ruwe tekst'
    Assert-Equal '1' $failed.RegisterExit 'de exitcode van het script staat bij de host'
    Assert-Equal 2 @($state.Hosts | Where-Object { $_.Drained }).Count 'de andere hosts doorliepen de keten'
}

Invoke-RiseTest -Name 'AVD: een host waarvan de eerste start mislukt of niet klaar komt, of die de registratiepoort van het image weigert, valt uit met een reden en houdt de andere niet tegen' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ FirstStartFails = @('riseproof-04') }
    $fake = $global:AVD_FAKE
    $failed = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0]
    Assert-True -Condition (-not $run.State.Passed -and $failed.Failure -eq 'eerste start: FirstStartNotDone (failed)' -and $failed.FirstSeconds -eq '95') `
        -Message "een mislukte eerste start: de reden en de duur staan bij de host ($($failed.Failure))"
    Assert-Equal 0 @($fake.Events | Where-Object { $_ -eq 'restart:riseproof-04' -or $_ -eq 'rc-put:riseproof-04' }).Count 'zo''n host wordt niet herstart en krijgt het token niet'
    Assert-Equal 2 @($run.State.Hosts | Where-Object { $_.Drained }).Count 'de andere hosts doorliepen de keten'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ FirstStartHangs = @('riseproof-02') }
    $hung = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-02' })[0]
    Assert-True -Condition (-not $run.State.Passed -and $hung.Failure -eq 'eerste start: niet klaar binnen de tijd' -and @($run.State.Hosts | Where-Object { $_.Drained }).Count -eq 2) `
        -Message "een eerste start die niet klaar komt, valt binnen de tijd uit ($($hung.Failure))"
    Assert-Equal 1 @($global:AVD_FAKE.Events | Where-Object { $_ -eq 'first-delete:riseproof-02' }).Count 'ook van die host is het run command weg'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ GateRefuses = @('riseproof-03') }
    $refused = @($run.State.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    $text = (Format-ProofAvdLines -Avd $run.State) -join "`n"
    Assert-True -Condition (-not $run.State.Passed -and $refused.Failure -eq 'agent: RegisterHostFailed (FOUT-applocker-proof-pending-de-kanarie-bij-het-opstarten-h)' -and $refused.RegisterExit -eq '3' -and
        $refused.EnforceState -eq 'running' -and @($run.State.Hosts | Where-Object { $_.Drained }).Count -eq 2) `
        -Message "de registratiepoort weigert: exitcode 3 en de reden staan bij de host, de andere hosts lopen door ($($refused.Failure))"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*register-host\.ps1 602 s \(exitcode 3; het script van het image kent de registratiepoort\); kanarie: running\.') `
        -Message 'de samenvatting zegt het per host'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ NoGate = @('riseproof-03') }
    $text = (Format-ProofAvdLines -Avd $run.State) -join "`n"
    Assert-True -Condition ($run.State.Passed -and $text -match 'rp\d{6}-03: .*register-host\.ps1 61 s \(exitcode 0; dit image kent de registratiepoort niet; installatiebestanden door de proef bij Microsoft opgehaald \(C:\\RISE\\vendor had niet precies een agent- en een boot loader-installer met de verwachte naam\)\)\.') `
        -Message 'een image zonder registratiepoort registreert zoals voorheen, en de samenvatting zegt dat de poort ontbrak en dat de installatiebestanden niet uit het image kwamen'
}

Invoke-RiseTest -Name 'AVD: zonder image blijft de volgorde zoals ze was: geen eerste start apart en geen extra herstart' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -AgentInstall script
    $fake = $global:AVD_FAKE
    Assert-True -Condition ($run.State.Passed -and @($fake.Events | Where-Object { $_ -like 'first-*' -or $_ -like 'settle-*' }).Count -eq 0 -and -not $run.State.Phases.Contains('eerste-start') -and
        @($fake.Events | Where-Object { $_ -like 'restart:*' }).Count -eq 3) `
        -Message 'met het eigen script van de proef is er geen eerste start om af te wachten, geen wachten op de VM en een herstart per host'
    Assert-True -Condition (((Format-ProofAvdLines -Avd $run.State) -join "`n") -notmatch 'De volgorde van de engine op een RISE-image') -Message 'en de samenvatting heeft dat deel niet'
}

Invoke-RiseTest -Name 'AVD: de tekst van een Run Command dat niet slaagt wordt kort, op een regel en gemaskeerd bewaard' -Action {
    $secret = $script:Token
    $mail = 'ops' + '@' + 'example.test'
    $userPath = 'C:\Us' + 'ers\someone\x.ps1'
    $long = ConvertTo-ProofAvdSafeText -Text ("Fout met $secret voor $mail in $userPath, id 00000000-0000-0000-0000-000000000779, adres 10.1.2.3 en 192.168.0.9`r`nde tweede regel :: $('A' * 50) en een teken " + [string] [char] 233) -Secret $secret -MaxLength 400
    Assert-True -Condition ($long -notlike "*$secret*" -and $long -notlike "*$mail*" -and $long -notmatch '00000000-0000' -and $long -notmatch '10\.1\.2\.3|192\.168' -and $long -notmatch 'someone' -and $long -notmatch "[`r`n]" -and $long -notmatch '::' -and $long -notmatch '[^\x20-\x7E]') `
        -Message "het token, een mailadres, een id, privéadressen, een gebruikersnaam, regeleinden, een dubbele dubbele punt en een teken buiten ASCII zijn weg ($long)"
    Assert-True -Condition ($long -match '<token>' -and $long -match '<mail>' -and $long -match '<id>' -and $long -match '<ip>' -and $long -match '<user>' -and $long -match '<lang>' -and $long -match 'de tweede regel') `
        -Message "en de rest blijft leesbaar ($long)"
    Assert-Equal 'word word ...' (ConvertTo-ProofAvdSafeText -Text (('word ' * 20).Trim()) -MaxLength 10) 'een lange tekst wordt gekort, met een afkapteken'
    Assert-Equal '<lang>' (ConvertTo-ProofAvdSafeText -Text ('x' * 50) -MaxLength 10) 'een lange reeks tekens zonder spaties is een sleutel en wordt weggelaten'
    Assert-Equal '' (ConvertTo-ProofAvdSafeText -Text $null) 'niets in, niets uit'
    Assert-Equal '' (ConvertTo-ProofAvdSafeText -Text "  `r`n ") 'alleen spaties en regeleinden: niets'

    $view = [pscustomobject]@{
        executionState = 'Failed'; exitCode = 1; output = ''; error = "Cannot process command: $secret"
        executionMessage = "Script execution failed for $mail"; startTime = '2026-12-25T23:53:40Z'; endTime = '2026-12-25T23:54:02Z'
    }
    $detail = Get-ProofAvdRunCommandDetail -View $view -Secret $secret
    Assert-Equal 'exitcode 1; liep 22 s; melding: Script execution failed for <mail>; foutstroom: Cannot process command: <token>; uitvoer leeg' $detail 'exitcode, duur, melding, foutstroom en een lege uitvoer, gemaskeerd'
    $restartDone = [datetime]::Parse('2026-12-25T23:52:00Z', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    Assert-Equal 'exitcode 1; begon 100 s na het einde van de herstart; liep 22 s; melding: Script execution failed for <mail>; foutstroom: Cannot process command: <token>; uitvoer leeg' (Get-ProofAvdRunCommandDetail -View $view -Secret $secret -RestartDoneUtc $restartDone) 'met het einde van de herstart zegt het ook hoe lang daarna het script begon'
    Assert-Equal $detail (Get-ProofAvdRunCommandDetail -View $view -Secret $secret -RestartDoneUtc ([datetime]::Parse('2024-01-01T00:00:00Z', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal))) 'een einde van de herstart dat niet bij dit Run Command kan horen, geeft geen tijd'
    Assert-Equal '2026-12-25T23:53:40' (Get-ProofAvdRunCommandStart -View $view).ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) 'de starttijd van het script komt uit het uitvoeringsbeeld'
    Assert-True -Condition ($null -eq (Get-ProofAvdRunCommandStart -View ([pscustomobject]@{ executionState = 'Running' })) -and $null -eq (Get-ProofAvdRunCommandStart -View $null)) -Message 'zonder starttijd is er geen tijd'
    $quiet = Get-ProofAvdRunCommandDetail -View ([pscustomobject]@{ executionState = 'Failed'; exitCode = -1; output = "rise.langmode=FullLanguage`n" })
    Assert-Equal 'exitcode -1; foutstroom leeg' $quiet 'een uitvoer met een feit wordt niet herhaald'
    Assert-Equal 'geen uitvoeringsgegevens van het Run Command' (Get-ProofAvdRunCommandDetail -View $null) 'zonder gegevens zegt het dat'
    $noFacts = Get-ProofAvdRunCommandDetail -View ([pscustomobject]@{ executionState = 'Failed'; output = 'Enable failed: the script could not start'; error = '' })
    Assert-Equal 'foutstroom leeg; uitvoer zonder feiten: Enable failed: the script could not start' $noFacts 'een uitvoer zonder feiten wordt (gemaskeerd) getoond'

    $handlerOutput = @(
        'Enable succeeded:',
        'RISE-HANDLER-LOG dirs=2',
        'f 2048 RunCommandHandlerWindows\2.0.23\RunCommandExtension.log',
        'o stderr Cannot process command',
        "l 2026-12-25T23:53:54 rise-avd-agent failed for $mail with $secret",
        ('l een teken buiten het bereik ' + [string] [char] 233),
        'een regel van een andere vorm',
        "rise.registrationtoken=$secret"
    ) + @(1..50 | ForEach-Object { "l regel $_" })
    $parsed = ConvertFrom-ProofAvdHandlerLog -Output ($handlerOutput -join "`n") -Secret $secret
    Assert-True -Condition ($parsed.Header -eq '2 map(pen) van de Run Command-handler gevonden' -and @($parsed.Rows).Count -eq 40 -and $parsed.Rows[0] -eq 'f 2048 RunCommandHandlerWindows\2.0.23\RunCommandExtension.log' -and
        $parsed.Rows[2] -eq 'l 2026-12-25T23:53:54 rise-avd-agent failed for <mail> with <token>') `
        -Message "van het logboek van de handler blijven alleen regels van de drie vormen, gemaskeerd, hoogstens veertig ($($parsed.Rows[2]))"
    Assert-True -Condition (-not (@($parsed.Rows) -like '*registrationtoken*') -and -not (@($parsed.Rows) -like '*andere vorm*')) -Message 'een regel van een andere vorm of met een feit telt niet'
    Assert-True -Condition ((ConvertFrom-ProofAvdHandlerLog -Output 'niets bruikbaars').Header -eq '' -and @((ConvertFrom-ProofAvdHandlerLog -Output $null).Rows).Count -eq 0) -Message 'zonder kopregel is er geen logboek'
}

Invoke-RiseTest -Name 'AVD: na de herstart wacht de proef op de kanarie met een Run Command zonder token; een start die niet lukt, wordt opnieuw geprobeerd en blijft zichtbaar en gemaskeerd' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ SettleFailsFirst = @('riseproof-03') }
    $fake = $global:AVD_FAKE
    $state = $run.State
    $slow = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($state.Passed -and $slow.Drained -and $slow.SettleDone -and $slow.SettleAttempts -eq 2 -and $slow.SettleDetails.Count -eq 1) `
        -Message "een VM waarvan de eerste poging niet start, wacht bij de tweede op de kanarie en doorloopt de keten ($($state.Verdict); pogingen $($slow.SettleAttempts))"
    $detail = [string] $slow.SettleDetails[0]
    $expectedDetail = 'poging 1: Failed: exitcode 1; liep 1 s; melding: RunCommand script execution completed; foutstroom: Script_rise-avd-settle1_0.ps1 : Cannot dot-source this command because it was defined in a different language mode (id <id>, <mail>, <token>) at ' + ('C:\Us' + 'ers\<user>\script0.ps1') + '; uitvoer leeg'
    Assert-Equal $expectedDetail $detail 'de reden van de eerste poging staat bij de host, zonder token, mailadres, id of gebruikersnaam'
    Assert-Equal 2 @($fake.Events | Where-Object { $_ -eq 'settle-put:riseproof-03' }).Count 'de tweede poging gaat onder een eigen naam (rise-avd-settle2)'
    Assert-Equal 1 @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-settle2' -and $_.Method -eq 'put' }).Count 'alleen voor de host die de eerste poging miste'
    Assert-True -Condition ($slow.HandlerLogWanted -and $null -ne $slow.HandlerLog -and @($fake.Events | Where-Object { $_ -like 'handler-put:*' }).Count -eq 1 -and $state.Phases.Contains('handlerlog')) `
        -Message 'een Run Command zonder een enkel feit zet de logboeken van de handler in de VM op de lijst, ook als de host erdoor komt'
    $text = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*wachten op de kanarie, poging 2: het Run Command begon toen de VM 71 s draaide, taalmodus FullLanguage; bewijs van de kanarie na 214 s .*; wachten op de kanarie, poging 1: Failed: exitcode 1' -and
        $text -match 'Wat de Run Command-handler in de VM zelf opschreef' -and $text -match '(?m)^f 2048 RunCommandHandlerWindows\\2\.0\.23\\RunCommandExtension\.log$' -and $text -match '(?m)^p \+212 s Script_rise-avd-agent_0\.ps1 -ExecutionPolicy Unrestricted -File$' -and
        $text -match '(?m)^l 2026-12-25T23:53:54 rise-avd-agent: failed for <id> by <mail>$' -and $text -match '(?m)^l 2026-12-25T23:53:55 rise-avd-agent: decrypt failed for value <token>$' -and $text -notmatch 'outside the allowed range') `
        -Message 'de samenvatting toont het wachten per host en het logboek van de handler, gemaskeerd; een regel met een teken buiten ASCII telt niet'
    Assert-True -Condition ($text -notlike "*$script:Token*" -and $text -notmatch 'ops@example' -and $text -notmatch '00000000-0000-0000-0000-000000000777|00000000-0000-0000-0000-000000000778' -and $text -notmatch 'this is not a line of the allowed shape') `
        -Message 'geen token, mailadres of id in de samenvatting, en geen regel van een andere vorm'
    Assert-True -Condition ((ConvertTo-Json -InputObject $state -Depth 8) -notlike "*$script:Token*") -Message 'het token staat ook niet in de uitkomst'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ SettleNever = @('riseproof-04') }
    $fake = $global:AVD_FAKE
    $state = $run.State
    $silent = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-04' })[0]
    Assert-True -Condition (-not $state.Passed -and $silent.Stage -eq 'failed' -and $silent.Failure -eq 'na de eerste herstart: de VM draait geen Run Command (8 poging(en))' -and $silent.SettleDetails.Count -eq 8) `
        -Message "een VM die geen Run Command start, valt uit na acht pogingen met een reden ($($silent.Failure))"
    Assert-Equal 0 @($fake.Events | Where-Object { $_ -eq 'rc-put:riseproof-04' }).Count 'zo''n host krijgt het registratietoken niet'
    Assert-Equal 2 @($state.Hosts | Where-Object { $_.Drained }).Count 'de andere hosts doorliepen de keten'
    Assert-True -Condition ($state.Verdict -like '2 van de 3 session hosts*' -and $state.TokenRevoked) -Message 'het oordeel telt de hosts die slaagden en het token is ingetrokken'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ GateRefuses = @('riseproof-03'); NoGate = @('riseproof-04') }
    $text = (Format-ProofAvdLines -Avd $run.State) -join "`n"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*geen bewijs van de kanarie binnen de tijd \(pending\); kanarie: running; tijdlijn tijdens het wachten \(30 metingen, 1 veranderingen\): 72 F ok - R' -and
        $text -match 'rp\d{6}-04: .*dit image kent de registratiepoort niet: geen bewijs om op te wachten') `
        -Message 'zonder bewijs of zonder registratiepoort zegt de samenvatting het per host'
}

Invoke-RiseTest -Name 'AVD: een registratie die zonder enkel feit eindigt wordt opnieuw geprobeerd, tot zes keer; slaagt het dan niet, dan valt de host uit met wat er bekend is' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -BudgetScale 0.02 -Scenario @{ RegisterRefusals = @{ 'riseproof-03' = 2 } }
    $fake = $global:AVD_FAKE
    $state = $run.State
    $retried = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($state.Passed -and $retried.Drained -and $retried.RegisterAttempts -eq 3 -and $retried.RegisterDetails.Count -eq 2) `
        -Message "twee pogingen zonder antwoord van het script en een derde die slaagt: de host doorloopt de keten ($($state.Verdict))"
    Assert-True -Condition ([string] $retried.RegisterDetails[0] -eq 'poging 1: Failed; exitcode 1; liep 22 s; melding: Script execution failed; foutstroom: Script_rise-avd-join_0.ps1 : Cannot dot-source this command because it was defined in a different language mode. Value <token> for <mail>; uitvoer leeg') `
        -Message "wat het Run Command over zichzelf zei, staat bij de host, gemaskeerd ($($retried.RegisterDetails[0]))"
    Assert-Equal 3 @($fake.Events | Where-Object { $_ -eq 'rc-put:riseproof-03' }).Count 'drie pogingen voor die host'
    Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'rc-put:riseproof-02' }).Count 'en een voor de andere hosts'
    Assert-Equal 1 @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-join-b' -and $_.Method -eq 'put' }).Count 'de tweede poging heeft een andere naam'
    Assert-Equal 1 @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-join-c' -and $_.Method -eq 'put' }).Count 'en de derde ook'
    Assert-True -Condition (@($state.Notes | Where-Object { $_ -eq "Bij $($retried.ComputerName) gaf de registratie 2 keer geen antwoord van het script; poging 3 slaagde." }).Count -eq 1) -Message 'er is een melding'
    Assert-True -Condition ($retried.HandlerLogWanted -and $null -ne $retried.HandlerLog) -Message 'en het logboek van de handler is gelezen'
    # The registration starts with the token as a protected parameter; after an attempt that gave no fact the next ones carry it in the text
    # of the script, without an argument (a measured deviation: that is what started on every host in run 51910559200).
    Assert-True -Condition ($retried.TokenVia -eq 'inline') -Message 'na een poging zonder antwoord van het script gaat het token in de tekst van het script'
    $attempt1 = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-join' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    Assert-True -Condition ($attempt1.properties.protectedParameters[0].name -eq 'RegistrationToken' -and $attempt1.properties.protectedParameters[0].value -eq $script:Token -and $null -eq $attempt1.properties.PSObject.Properties['parameters'] -and
        [string] $attempt1.properties.source.script -notmatch [regex]::Escape($script:Token)) `
        -Message 'de eerste poging draagt het token als beschermde parameter en niet in de tekst'
    foreach ($suffix in @('b', 'c')) {
        $later = @($fake.Bodies | Where-Object { $_.Path -like "*/riseproof-03/runCommands/rise-avd-join-$suffix" -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
        $laterScript = [string] $later.properties.source.script
        Assert-True -Condition ($null -eq $later.properties.PSObject.Properties['parameters'] -and $null -eq $later.properties.PSObject.Properties['protectedParameters'] -and
            $laterScript.Contains("[string] `$RegistrationToken = '$script:Token',") -and $laterScript.Contains('Remove-Item -LiteralPath $PSCommandPath') -and
            $laterScript.IndexOf('Remove-Item -LiteralPath $PSCommandPath') -lt $laterScript.IndexOf('Set-StrictMode -Version Latest')) `
            -Message "poging $suffix heeft geen argument, het token als standaardwaarde en haalt zijn eigen scriptbestand als eerste weg"
    }
    Assert-True -Condition (@($state.Hosts | Where-Object { $_.VmName -ne 'riseproof-03' -and $_.TokenVia -ne 'protected' }).Count -eq 0) -Message 'een host die geen weigering kreeg, houdt de beschermde parameter'
    # After the chain (not in front of the restart: every Run Command costs the VM agent time) the script policy of PowerShell is read on
    # the host that was refused and three harmless Run Commands say what in the combination of script text and argument is refused:
    # only on that host, once, and nothing of it holds the token.
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'control-put:*:riseproof-03' }).Count 'de leesopdracht en drie controles op de host die werd geweigerd'
    Assert-Equal 0 @($fake.Events | Where-Object { $_ -like 'control-put:*' -and $_ -notlike '*:riseproof-03' }).Count 'en geen op de andere hosts'
    Assert-Sequence -Commands @($fake.Events) -ExpectedInOrder @('rc-put:riseproof-03', 'rc-put:riseproof-03', 'rc-put:riseproof-03', 'restart:riseproof-03', 'control-put:rise-avd-policy:riseproof-03', 'control-put:rise-avd-bodyp:riseproof-03', 'control-put:rise-avd-bodys:riseproof-03', 'control-put:rise-avd-tinym:riseproof-03', 'handler-put:riseproof-03') `
        -Message 'het beleid en de controles komen na alle pogingen en na de herstart, en voor het logboek van de handler'
    Assert-Equal 3 $retried.ScriptPolicy.Count 'het beleid van PowerShell staat bij de host: drie regels'
    Assert-Equal 'systeem None; dit script None; een eigen klein script None; taalmodus van de sessie FullLanguage' ([string] $retried.ScriptPolicy[0]) 'de eerste regel: het systeem en twee scripts die wel startten'
    Assert-Equal 'scriptbestanden van de handler (3), nieuwste eerst: policy (9120 B): None; join (8123 B): Enforce; settle1 (6104 B): None' ([string] $retried.ScriptPolicy[1]) 'de tweede regel: het oordeel per scriptbestand'
    Assert-True -Condition ([string] $retried.ScriptPolicy[2] -like 'gebeurtenissen die een script van de proef noemen: Code Integrity 3076 0x, 3077 0x, 3089 2x; AppLocker MSI en Script 8028 0x, 8029 0x, 8037 0x, 8038 0x; scripts: join.2') `
        -Message "de derde regel: de gebeurtenissen ($($retried.ScriptPolicy[2]))"
    Assert-Equal 3 $retried.RegisterControls.Count 'de uitkomst van de drie controles staat bij de host'
    Assert-Equal 'de scripttekst van de registratie met een beschermde parameter van 1362 tekens (een nepwaarde), waarvan niets wordt uitgevoerd: gestart, de parameter kwam heel aan' ([string] $retried.RegisterControls[0]) 'de eerste controle: de tekst van de registratie met een lang argument'
    Assert-Equal 'dezelfde scripttekst met een beschermde parameter van 40 tekens: gestart, de parameter kwam heel aan' ([string] $retried.RegisterControls[1]) 'de tweede controle: dezelfde tekst met een kort argument'
    Assert-Equal 'een klein script met [Parameter(Mandatory)] en een beschermde parameter van 1362 tekens (een nepwaarde): gestart, taalmodus FullLanguage, de parameter kwam heel aan' ([string] $retried.RegisterControls[2]) 'de derde controle: een klein script met het verplichte attribuut'
    $longBody = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-bodyp' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    $shortBody = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-bodys' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    $bodyScript = [string] $longBody.properties.source.script
    $exitAt = $bodyScript.IndexOf("Write-Output 'rise.ctlbody=started'")
    Assert-True -Condition ($exitAt -gt 0 -and $exitAt -lt $bodyScript.IndexOf('Set-StrictMode -Version Latest') -and $bodyScript -notmatch '\[Parameter\(Mandatory\)\]' -and $bodyScript -match 'register-host\.ps1' -and $bodyScript.Length -gt 5000 -and
        $bodyScript -eq [string] $shortBody.properties.source.script) `
        -Message 'de twee controles met de scripttekst van de registratie zijn dezelfde tekst, met een exit voor al het andere'
    Assert-True -Condition ($longBody.properties.protectedParameters[0].name -eq 'RegistrationToken' -and $longBody.properties.protectedParameters[0].value.Length -eq 1362 -and $longBody.properties.protectedParameters[0].value -match '^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' -and
        $shortBody.properties.protectedParameters[0].name -eq 'RegistrationToken' -and $shortBody.properties.protectedParameters[0].value.Length -eq 40 -and
        $null -eq $longBody.properties.PSObject.Properties['parameters'] -and $longBody.properties.timeoutInSeconds -eq 120 -and (ConvertTo-Json -InputObject @($longBody, $shortBody) -Depth 8) -notlike "*$script:Token*") `
        -Message 'de nepwaarden zijn 1362 en 40 tekens, de eerste gevormd als een token, en geen van beide is het token'
    $tinyBody = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-tinym' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    Assert-True -Condition ([string] $tinyBody.properties.source.script -match '\[Parameter\(Mandatory\)\] \[string\] \$Secret' -and [string] $tinyBody.properties.source.script -notmatch 'RegistrationToken|register-host' -and
        $tinyBody.properties.protectedParameters[0].name -eq 'Secret' -and $tinyBody.properties.protectedParameters[0].value.Length -eq 1362) `
        -Message 'het kleine script krijgt het verplichte attribuut en dezelfde lange nepwaarde'
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'control-delete:*:riseproof-03' }).Count 'de leesopdracht en de controles zijn weer weg'
    Assert-Equal 5 @($fake.Events | Where-Object { $_ -like 'rc-delete:*' }).Count 'elk Run Command met het token is verwijderd, ook die van de eerste pogingen (drie hosts en twee extra pogingen)'
    $text = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*registratie, poging 1: Failed; exitcode 1; liep 22 s.*registratie, poging 2: Failed; exitcode 1; liep 22 s' -and $text -notlike "*$script:Token*" -and $text -notmatch 'ops@example') -Message 'de samenvatting toont het en maskeert het'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -BudgetScale 0.02 -Scenario @{ RegisterFailsAlways = @('riseproof-03') }
    $state = $run.State
    $fake = $global:AVD_FAKE
    $failed = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition (-not $state.Passed -and $failed.Stage -eq 'failed' -and $failed.Failure -eq 'agent: Failed (6 pogingen)' -and $failed.RegisterDetails.Count -eq 6 -and $failed.RegisterAttempts -eq 6) `
        -Message "zes pogingen zonder antwoord: de host valt uit met het aantal pogingen ($($failed.Failure))"
    Assert-Equal 6 @($fake.Events | Where-Object { $_ -eq 'rc-put:riseproof-03' }).Count 'en meer dan zes pogingen zijn er niet'
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'control-put:*:riseproof-03' }).Count 'de leesopdracht en de controles draaien een keer aan het eind, niet bij elke poging'
    Assert-Equal 2 @($state.Hosts | Where-Object { $_.Drained }).Count 'de andere hosts doorliepen de keten'
    Assert-True -Condition ($null -ne $failed.HandlerLog -and @($fake.Events | Where-Object { $_ -eq 'handler-put:riseproof-03' }).Count -eq 1) -Message 'de diagnose leest het logboek van de handler'
    Assert-True -Condition ($state.Verdict -like '2 van de 3 session hosts*' -and $state.TokenRevoked) -Message 'het oordeel telt de hosts die slaagden en het token is ingetrokken'

    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -Scenario @{ AgentFails = @('riseproof-04') }
    $fake = $global:AVD_FAKE
    Assert-Equal 1 @($fake.Events | Where-Object { $_ -eq 'rc-put:riseproof-04' }).Count 'een registratie die wel feiten gaf (de installatie faalde), wordt niet opnieuw geprobeerd'
    Assert-Equal 0 @($fake.Events | Where-Object { $_ -like 'handler-put:*' }).Count 'en leest geen logboek van de handler'
}

Invoke-RiseTest -Name 'AVD: een controle na een geweigerde registratie die zelf wordt geweigerd, staat in de samenvatting en verandert het oordeel niet' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -BudgetScale 0.02 -Scenario @{ RegisterRefusals = @{ 'riseproof-03' = 1 }; RefuseControls = @('rise-avd-tinym') }
    $state = $run.State
    $refused = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($state.Passed -and $refused.Drained -and $refused.RegisterAttempts -eq 2 -and $refused.RegisterControls.Count -eq 3 -and $refused.TokenVia -eq 'inline') `
        -Message "de keten slaagt ook als een controle wordt geweigerd ($($state.Verdict))"
    Assert-True -Condition ([string] $refused.RegisterControls[2] -like 'een klein script met [[]Parameter(Mandatory)[]] en een beschermde parameter van 1362 tekens (een nepwaarde): niet gestart (Failed: exitcode 1; liep 1 s; melding: RunCommand script execution completed; foutstroom: Script_rise-avd-tinym_0.ps1 : Cannot dot-source this command because it was defined in a different language mode.; uitvoer leeg)' -and
        [string] $refused.RegisterControls[0] -like '*: gestart, de parameter kwam heel aan' -and [string] $refused.RegisterControls[1] -like '*: gestart, de parameter kwam heel aan') `
        -Message "een geweigerde controle zegt waarom, de andere zijn gestart ($($refused.RegisterControls -join ' | '))"
    $text = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*beleid van PowerShell, aan het eind van de proef gelezen na een geweigerde registratie, systeem None; dit script None;.*controle aan het eind van de proef, na een geweigerde registratie, de scripttekst van de registratie met een beschermde parameter van 1362 tekens \(een nepwaarde\), waarvan niets wordt uitgevoerd: gestart, de parameter kwam heel aan; controle aan het eind van de proef, na een geweigerde registratie, dezelfde scripttekst met een beschermde parameter van 40 tekens: gestart') `
        -Message 'de samenvatting toont het beleid en de controles per host'
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*het token ging in een poging in de tekst van het script naar de VM, zonder parameter' -and $text -notlike "*$script:Token*") -Message 'de samenvatting meldt de afwijking en bevat het token niet'
}

Invoke-RiseTest -Name 'AVD: weigert de handler de beschermde parameter, dan gaat het token in de tekst van het script; de omzetting kent alleen het token en laat de rest van het script heel' -Action {
    $run = Invoke-AvdFakeRun -Hosts 3 -RiseProfileId 'avd-proof' -AgentInstall image -BudgetScale 0.02 -Scenario @{ RefuseProtected = @('riseproof-03') }
    $fake = $global:AVD_FAKE
    $state = $run.State
    $inline = @($state.Hosts | Where-Object { $_.VmName -eq 'riseproof-03' })[0]
    Assert-True -Condition ($state.Passed -and $inline.Drained -and $inline.RegisterAttempts -eq 2 -and $inline.TokenVia -eq 'inline' -and $inline.RegisterControls.Count -eq 3) `
        -Message "de tweede poging met het token in de tekst van het script slaagt ($($state.Verdict); pogingen $($inline.RegisterAttempts); via $($inline.TokenVia))"
    Assert-True -Condition (@($inline.RegisterControls | Where-Object { $_ -like '*: niet gestart (Failed*' }).Count -eq 3) -Message "de controles met een beschermde parameter worden geweigerd ($($inline.RegisterControls -join ' | '))"
    $first = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-join' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    $second = @($fake.Bodies | Where-Object { $_.Path -like '*/riseproof-03/runCommands/rise-avd-join-b' -and $_.Method -eq 'put' })[0].Json | ConvertFrom-Json
    $secondScript = [string] $second.properties.source.script
    Assert-True -Condition ($first.properties.protectedParameters[0].name -eq 'RegistrationToken' -and $null -eq $second.properties.PSObject.Properties['parameters'] -and $null -eq $second.properties.PSObject.Properties['protectedParameters'] -and
        $secondScript.Contains("[string] `$RegistrationToken = '$script:Token',")) `
        -Message 'de eerste poging draagt het token als beschermde parameter, de tweede in de tekst van het script'
    $others = @($state.Hosts | Where-Object { $_.VmName -ne 'riseproof-03' })
    Assert-True -Condition (@($others | Where-Object { $_.TokenVia -ne 'protected' -or $_.RegisterAttempts -ne 1 }).Count -eq 0) -Message 'de andere hosts houden de beschermde parameter en slagen in een poging'
    Assert-Equal 4 @($fake.Events | Where-Object { $_ -like 'rc-delete:*' }).Count 'ook het Run Command met het token in de tekst is na de poging gewist (drie hosts en een extra poging)'
    $original = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'guest\Register-ViaImage.ps1'))
    $converted = ConvertTo-ProofAvdInlineScript -Script $original -Token $script:Token
    $removal = "if (`$PSCommandPath) { Remove-Item -LiteralPath `$PSCommandPath -Force -ErrorAction SilentlyContinue }`n"
    $expected = ([regex] '(?:\[Parameter\(Mandatory\)\]\s*)?\[string\]\s*\$RegistrationToken\s*,').Replace($original, "[string] `$RegistrationToken = '<token>',", 1)
    Assert-True -Condition ($null -ne $converted -and $converted.Replace($script:Token, '<token>').Replace($removal, '') -eq $expected -and $converted.IndexOf($removal) -gt 0 -and $converted.IndexOf($removal) -lt $converted.IndexOf('Set-StrictMode -Version Latest')) `
        -Message 'de omzetting verandert alleen de declaratie van de parameter en zet als eerste regel het verwijderen van het eigen scriptbestand'
    $errors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseInput($converted, [ref] $null, [ref] $errors)
    Assert-Equal 0 @($errors).Count 'het omgezette script is geldig PowerShell'
    $withAttribute = $original.Replace('[string] $RegistrationToken,', "[Parameter(Mandatory)]`n    [string] `$RegistrationToken,")
    Assert-True -Condition ($withAttribute -ne $original -and $null -ne (ConvertTo-ProofAvdInlineScript -Script $withAttribute -Token $script:Token)) -Message 'ook een script met het verplichte attribuut wordt omgezet'
    Assert-True -Condition ($null -eq (ConvertTo-ProofAvdInlineScript -Script $original -Token "a'b; Write-Output 'x' $script:Token") -and $null -eq (ConvertTo-ProofAvdInlineScript -Script $original -Token 'kort') -and
        $null -eq (ConvertTo-ProofAvdInlineScript -Script 'param([string] $Other)' -Token $script:Token) -and $null -eq (ConvertTo-ProofAvdInlineScript -Script 'param([string] $RegistrationToken,[int] $X)' -Token $script:Token)) `
        -Message 'een token met een raar teken of een script van een andere vorm geeft niets terug'
    $text = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($text -match 'rp\d{6}-03: .*het token ging in een poging in de tekst van het script naar de VM, zonder parameter, omdat de beschermde parameter geen antwoord van het script gaf' -and $text -notlike "*$script:Token*") `
        -Message 'de samenvatting meldt de afwijking en bevat het token niet'
    Assert-True -Condition ((ConvertTo-Json -InputObject $state -Depth 8) -notlike "*$script:Token*") -Message 'het token staat ook niet in de uitkomst'
}

Invoke-RiseTest -Name 'AVD: het gastscript voor de controles gebruikt alleen wat Constrained Language Mode toestaat en meldt of de parameter heel aankwam' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Control-Tiny.ps1'
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)).Count 'geen methodeaanroepen'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true)).Count 'geen statische leden'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)).Count 'geen typeliteralen buiten een cast'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripts van het image'

    $pwsh = (Get-Process -Id $PID).Path
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $shells = @($pwsh)
    if (Test-Path -LiteralPath $windowsPowerShell) {
        $shells += $windowsPowerShell
    }
    $secret = 'Zx9Qm3Tp' * 175
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-ctl-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    try {
        $harness = Join-Path $root 'harness.ps1'
        [System.IO.File]::WriteAllText($harness, ('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' + "`r`n" + "& '$path'`r`n" + 'Write-Output (''exit='' + $LASTEXITCODE)'), $script:Utf8)
        $bare = ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($bare -match '(?m)^rise\.ctl=started' -and $bare -match '(?m)^rise\.langmode=ConstrainedLanguage' -and $bare -notmatch '(?m)^rise\.secretlen=' -and $bare -match '(?m)^exit=0' -and $bare -notmatch 'Cannot invoke method|Cannot create type') `
            -Message "zonder parameter in een beperkte taalmodus: gestart, zonder lengte ($bare)"
        foreach ($shell in $shells) {
            $label = Split-Path -Leaf (Split-Path -Parent $shell)
            $direct = ((& $shell -NoProfile -NonInteractive -ExecutionPolicy Unrestricted -File $path -Secret $secret 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            Assert-True -Condition ($direct -match '(?m)^rise\.ctl=started' -and $direct -match '(?m)^rise\.secretlen=1400$' -and $direct -notmatch 'Zx9Qm3Tp' -and $LASTEXITCODE -eq 0) `
                -Message "$label -File met de parameter op de opdrachtregel, zoals de handler: de lengte komt terug en de waarde niet ($direct)"
        }
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het gastscript voor het image gebruikt alleen wat Constrained Language Mode toestaat en draait in zo''n sessie' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Register-ViaImage.ps1'
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    $methodCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))
    $staticMembers = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true))
    $typeLiterals = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true))
    $forbidden = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command')
    }, $true))
    Assert-Equal 0 $methodCalls.Count 'geen methodeaanroepen: Constrained Language Mode staat ze alleen op kerntypen toe'
    Assert-Equal 0 $staticMembers.Count 'geen statische leden van een type ([Type]::Lid)'
    Assert-Equal 0 $typeLiterals.Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 $forbidden.Count 'geen Add-Type, New-Object of Invoke-Expression'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripts van het image'

    # The script runs in a session that is switched to Constrained Language Mode, for the paths that need no network.
    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-clm-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'state'))
    try {
        $harness = Join-Path $root 'harness.ps1'
        $run = {
            param($RiseRoot, $Minutes)
            $lines = @(
                '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''',
                'Write-Output (''mode='' + $ExecutionContext.SessionState.LanguageMode)',
                "& '$path' -RegistrationToken 'tokentokentoken' -RiseRoot '$RiseRoot' -WorkDirectory '$(Join-Path $root 'work')' -FirstStartMinutes $Minutes -DropAudit no",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        # No wait at all when there is no outcome of the first start to wait for; one minute is room for a file that is there.
        $noFile = & $run $root 0
        Assert-True -Condition ($noFile -match '(?m)^mode=ConstrainedLanguage' -and $noFile -match '(?m)^rise\.langmode=ConstrainedLanguage' -and $noFile -match '(?m)^rise\.firstboot=timeout' -and $noFile -match '(?m)^rise\.error=FirstStartNotDone' -and $noFile -match '(?m)^exit=1') `
            -Message "zonder uitkomst van de eerste start: timeout, FirstStartNotDone, exitcode 1, en de taalmodus staat in de uitvoer ($noFile)"
        Assert-True -Condition ($noFile -notmatch 'language mode|Cannot invoke method|Cannot create type|not supported') -Message 'geen klacht van Constrained Language Mode'
        [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"failed"}', $script:Utf8)
        $failedFirst = & $run $root 1
        Assert-True -Condition ($failedFirst -match '(?m)^rise\.firstboot=failed' -and $failedFirst -match '(?m)^rise\.error=FirstStartNotDone' -and $failedFirst -notmatch '(?m)^rise\.aadjoined') `
            -Message "een mislukte eerste start stopt het script, zonder Entra-join te melden ($failedFirst)"
        [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"success"}', $script:Utf8)
        $noScript = & $run $root 1
        Assert-True -Condition ($noScript -match '(?m)^rise\.firstboot=success' -and $noScript -match '(?m)^rise\.aadjoined=YES' -and $noScript -match '(?m)^rise\.error=RegisterHostMissing' -and $noScript -notmatch 'tokentokentoken') `
            -Message "een geslaagde eerste start zonder register-host.ps1 geeft RegisterHostMissing, en het token staat niet in de uitvoer ($noScript)"
        $noRise = & $run (Join-Path $root 'bestaat-niet') 0
        Assert-True -Condition ($noRise -match '(?m)^rise\.error=NoRiseImage') -Message 'zonder C:\RISE is dit geen RISE-image'
        # The token parameter has no [Parameter(Mandatory)] any more: an empty token is refused in the body, before anything is touched.
        [System.IO.File]::WriteAllText($harness, ((@('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''', "& '$path' -RiseRoot '$root' -DropAudit no", 'Write-Output (''exit='' + $LASTEXITCODE)')) -join "`r`n"), $script:Utf8)
        $noToken = ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($noToken -match '(?m)^rise\.error=NoRegistrationToken' -and $noToken -match '(?m)^rise\.regexit=2' -and $noToken -match '(?m)^exit=2' -and $noToken -notmatch '(?m)^rise\.(auditset|firstboot)') `
            -Message "zonder token weigert het script zelf, voordat het iets aanraakt ($noToken)"
        Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '\[Parameter\(Mandatory\)\]') -Message 'de parameter met het token heeft geen verplicht attribuut'
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het gastscript voor de eerste start gebruikt alleen wat Constrained Language Mode toestaat en meldt hoe de eerste start afliep' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Wait-FirstStart.ps1'
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)).Count 'geen methodeaanroepen'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true)).Count 'geen statische leden'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)).Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command')
    }, $true)).Count 'geen Add-Type, New-Object of Invoke-Expression'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripts van het image'

    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-first-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'state'))
    try {
        $harness = Join-Path $root 'harness.ps1'
        $run = {
            param($RiseRoot, $Minutes)
            $lines = @(
                '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''',
                "& '$path' -RiseRoot '$RiseRoot' -FirstStartMinutes $Minutes",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        $noRise = & $run (Join-Path $root 'bestaat-niet') 0
        Assert-True -Condition ($noRise -match '(?m)^rise\.langmode=ConstrainedLanguage' -and $noRise -match '(?m)^rise\.error=NoRiseImage' -and $noRise -match '(?m)^exit=1') `
            -Message "zonder C:\RISE is dit geen RISE-image ($noRise)"
        $none = & $run $root 0
        Assert-True -Condition ($none -match '(?m)^rise\.firstboot=timeout' -and $none -match '(?m)^rise\.error=FirstStartNotDone' -and $none -match '(?m)^exit=1' -and $none -notmatch 'Cannot invoke method|Cannot create type|language mode') `
            -Message "zonder uitkomst: timeout, FirstStartNotDone, afsluitcode 1, en geen klacht van Constrained Language Mode ($none)"
        [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"failed","startedTime":"2026-12-25T21:00:00.0000000Z","finishedTime":"2026-12-25T21:01:35.0000000Z","pending":[]}', $script:Utf8)
        $failedFirst = & $run $root 1
        Assert-True -Condition ($failedFirst -match '(?m)^rise\.firstboot=failed' -and $failedFirst -match '(?m)^rise\.firstseconds=95' -and $failedFirst -match '(?m)^rise\.firstpending=0' -and
            $failedFirst -match '(?m)^rise\.error=FirstStartNotDone' -and $failedFirst -notmatch '(?m)^rise\.result=' -and $failedFirst -match '(?m)^exit=1') `
            -Message "een mislukte eerste start: de duur staat erbij en het script faalt ($failedFirst)"
        [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"success","startedTime":"2026-12-25T21:00:00.0000000Z","finishedTime":"2026-12-25T21:01:14.0000000Z","pending":["appcontrol-allow","appcontrol-deny"]}', $script:Utf8)
        $good = & $run $root 1
        Assert-True -Condition ($good -match '(?m)^rise\.firstboot=success' -and $good -match '(?m)^rise\.firstseconds=74' -and $good -match '(?m)^rise\.firstpending=2' -and $good -match '(?m)^rise\.result=ok' -and $good -match '(?m)^exit=0') `
            -Message "een geslaagde eerste start: duur en aantal wachtende onderdelen ($good)"
        [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"success"}', $script:Utf8)
        $bare = & $run $root 1
        Assert-True -Condition ($bare -match '(?m)^rise\.firstboot=success' -and $bare -notmatch '(?m)^rise\.firstseconds=' -and $bare -match '(?m)^rise\.result=ok' -and $bare -match '(?m)^exit=0') `
            -Message "zonder tijden in het bestand ontbreekt alleen de duur ($bare)"
        Assert-True -Condition ($bare -match '(?m)^rise\.uptime=\d+$') -Message "de VM meldt hoe lang hij draait ($bare)"

        # Started the way that the Run Command handler does it (-File with the parameters on the command line), in Windows PowerShell 5.1
        # and in pwsh.
        $shells = @($pwsh)
        $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $windowsPowerShell) {
            $shells += $windowsPowerShell
        }
        foreach ($shell in $shells) {
            $label = Split-Path -Leaf (Split-Path -Parent $shell)
            $direct = ((& $shell -NoProfile -NonInteractive -ExecutionPolicy Unrestricted -File $path -RiseRoot $root -FirstStartMinutes 1 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            Assert-True -Condition ($direct -match '(?m)^rise\.langmode=FullLanguage' -and $direct -match '(?m)^rise\.uptime=\d+' -and $direct -match '(?m)^rise\.result=ok' -and $LASTEXITCODE -eq 0) `
                -Message "$label -File met de parameters op de opdrachtregel: het script slaagde ($direct)"
        }
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het gastscript dat op de kanarie wacht, gebruikt alleen wat Constrained Language Mode toestaat, telt alleen het bewijs voor deze opstart en meldt een tijdlijn' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Wait-AppLockerProof.ps1'
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)).Count 'geen methodeaanroepen'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true)).Count 'geen statische leden'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)).Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command')
    }, $true)).Count 'geen Add-Type, New-Object of Invoke-Expression'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripts van het image'

    $pwsh = (Get-Process -Id $PID).Path
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-proof-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'state'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'bin'))
    $registerPath = Join-Path $root 'bin\register-host.ps1'
    $proofPath = Join-Path $root 'state\enforcement.json'
    $bootedAt = (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
    $thisBoot = $bootedAt.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $otherBoot = $bootedAt.AddHours(-3).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $writeProof = {
        param($Phase, $State, $Boot)
        $record = '{"schemaVersion":1,"phase":"' + $Phase + '","state":"' + $State + '","bootTime":"' + $Boot + '","time":"' + $Boot + '","attempts":2,"blockedAfterSeconds":52,"repairedBy":"service-restart"}'
        [System.IO.File]::WriteAllText($proofPath, $record, $script:Utf8)
    }
    try {
        $harness = Join-Path $root 'harness.ps1'
        $run = {
            param($Shell, $Mode, $ExtraArguments)
            $lines = @(
                $(if ($Mode -eq 'constrained') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 1' }),
                "& '$path' -RiseRoot '$root' $ExtraArguments",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $Shell -NoProfile -ExecutionPolicy Bypass -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        $noRise = ((& $pwsh -NoProfile -File $path -RiseRoot (Join-Path $root 'bestaat-niet') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($noRise -match '(?m)^rise\.error=NoRiseImage' -and $LASTEXITCODE -eq 1) -Message "zonder C:\RISE is dit geen RISE-image ($noRise)"

        [System.IO.File]::WriteAllText($registerPath, '# an image from before the gate', $script:Utf8)
        $old = & $run $pwsh 'constrained' '-WaitSeconds 2 -IntervalSeconds 1'
        Assert-True -Condition ($old -match '(?m)^rise\.langmode=ConstrainedLanguage' -and $old -match '(?m)^rise\.gate=no' -and $old -match '(?m)^rise\.proof=skipped' -and $old -notmatch '(?m)^rise\.tl' -and
            $old -match '(?m)^rise\.result=ok' -and $old -match '(?m)^exit=0') `
            -Message "een image zonder de registratiepoort heeft niets om op te wachten ($old)"

        [System.IO.File]::WriteAllText($registerPath, 'param([int] $EnforcementWaitSeconds)', $script:Utf8)
        $absent = & $run $pwsh 'constrained' '-WaitSeconds 2 -IntervalSeconds 1 -Sample no'
        Assert-True -Condition ($absent -match '(?m)^rise\.gate=yes' -and $absent -match '(?m)^rise\.proof=absent' -and $absent -notmatch '(?m)^rise\.proofstate=' -and $absent -match '(?m)^rise\.proofwait=[2-9]$' -and
            $absent -match '(?m)^rise\.result=ok' -and $absent -match '(?m)^exit=0') `
            -Message "zonder bestand wacht het de tijd uit en meldt absent ($absent)"

        foreach ($case in @(
            @{ Name = 'een kanarie die nog loopt'; Phase = 'boot'; State = 'running'; Boot = $thisBoot; Proof = 'pending'; StateName = 'running' },
            @{ Name = 'een bewijs van een andere opstart'; Phase = 'boot'; State = 'blocked'; Boot = $otherBoot; Proof = 'pending'; StateName = 'blocked' },
            @{ Name = 'een bewijs van de eerste start'; Phase = 'first-start'; State = 'blocked'; Boot = $thisBoot; Proof = 'pending'; StateName = 'blocked' }
        )) {
            & $writeProof $case.Phase $case.State $case.Boot
            $waited = & $run $pwsh 'constrained' '-WaitSeconds 2 -IntervalSeconds 1 -Sample no'
            Assert-True -Condition ($waited -match "(?m)^rise\.proof=$($case.Proof)" -and $waited -match "(?m)^rise\.proofstate=$($case.StateName)" -and $waited -match '(?m)^rise\.proofwait=[2-9]$' -and $waited -match '(?m)^exit=0') `
                -Message "$($case.Name) is geen bewijs: het wacht de tijd uit ($waited)"
        }
        foreach ($case in @(
            @{ State = 'never'; Proof = 'never' },
            @{ State = 'error'; Proof = 'error' }
        )) {
            & $writeProof 'boot' $case.State $thisBoot
            $final = & $run $pwsh 'constrained' '-WaitSeconds 30 -IntervalSeconds 1 -Sample no'
            Assert-True -Condition ($final -match "(?m)^rise\.proof=$($case.Proof)" -and $final -match '(?m)^rise\.proofwait=[0-2]$' -and $final -match '(?m)^exit=0') `
                -Message "de staat $($case.State) voor deze opstart is definitief: het wacht niet ($final)"
        }
        & $writeProof 'boot' 'blocked' $thisBoot
        $shells = @($pwsh)
        if (Test-Path -LiteralPath $windowsPowerShell) {
            $shells += $windowsPowerShell
        }
        foreach ($shell in $shells) {
            $label = Split-Path -Leaf (Split-Path -Parent $shell)
            $proven = & $run $shell 'constrained' '-WaitSeconds 30 -IntervalSeconds 1 -Sample no'
            Assert-True -Condition ($proven -match '(?m)^rise\.proof=proven' -and $proven -match '(?m)^rise\.proofstate=blocked' -and $proven -match '(?m)^rise\.proofafter=52' -and $proven -match '(?m)^rise\.proofrepair=service-restart' -and
                $proven -match '(?m)^rise\.uptime=\d+' -and $proven -match '(?m)^rise\.proofat=\d+' -and $proven -match '(?m)^rise\.result=ok' -and $proven -notmatch 'Cannot invoke method|Cannot create type|language mode') `
                -Message "$label een bewijs voor deze opstart in een beperkte taalmodus: proven, met de staat, de tijd tot de blokkade en de herstelstap ($proven)"
            $sampled = & $run $shell 'full' '-WaitSeconds 30 -IntervalSeconds 1'
            Assert-True -Condition ($sampled -match '(?m)^rise\.proof=proven' -and $sampled -match '(?m)^rise\.tlsamples=[1-9]' -and $sampled -match '(?m)^rise\.tlchanges=1$' -and $sampled -match '(?m)^rise\.tla=\d+-F-ok---[RSOu]$') `
                -Message "$label de meting levert een tijdlijn: een nieuwe sessie is FullLanguage en -File op een eigen script slaagt ($sampled)"
            Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'Temp\rise-tiny.ps1'))) -Message "$label het eigen script van de meting is weer weg"
        }
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het registratiescript geeft register-host.ps1 de wachttijd voor de kanarie mee als het script die kent, en meldt wat de kanarie schreef' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Register-ViaImage.ps1'
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $shells = @((Get-Process -Id $PID).Path)
    if (Test-Path -LiteralPath $windowsPowerShell) {
        $shells += $windowsPowerShell
    }
    $stubNew = @'
param([string] $RegistrationToken, [string] $AgentMsi, [string] $BootLoaderMsi, [int] $EnforcementWaitSeconds = -1, [switch] $Apply)
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'called.txt') -Value ('wait=' + $EnforcementWaitSeconds + ' apply=' + $Apply.IsPresent + ' agent=' + (Split-Path -Leaf $AgentMsi) + ' loader=' + (Split-Path -Leaf $BootLoaderMsi))
if ($env:RISE_STUB_EXIT) {
    Write-Output ('FOUT: applocker-not-enforcing: de kanarie vond geen blokkade' + $(if ($env:RISE_STUB_LEAK) { ' ' + $RegistrationToken } else { '' }))
    exit ([int] $env:RISE_STUB_EXIT)
}
exit 0
'@
    $stubOld = @'
param([string] $RegistrationToken, [string] $AgentMsi, [string] $BootLoaderMsi, [switch] $Apply)
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'called.txt') -Value ('wait=none apply=' + $Apply.IsPresent)
exit 0
'@
    foreach ($shell in $shells) {
        $label = Split-Path -Leaf (Split-Path -Parent $shell)
        $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-reg-' + [guid]::NewGuid().ToString('N'))
        foreach ($directory in @('state', 'bin', 'work')) {
            [void] [System.IO.Directory]::CreateDirectory((Join-Path $root $directory))
        }
        try {
            [System.IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), '{"result":"success"}', $script:Utf8)
            $harness = Join-Path $root 'harness.ps1'
            $lines = @(
                'function Invoke-WebRequest { param([switch] $UseBasicParsing, $Uri, $OutFile, $MaximumRedirection, $TimeoutSec) Set-Content -LiteralPath $OutFile -Value (''msi '' + $Uri) }',
                'function Get-AuthenticodeSignature { param($FilePath) [pscustomobject]@{ Status = ''Valid''; SignerCertificate = [pscustomobject]@{ Subject = ''CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond'' } } }',
                "& '$path' -RegistrationToken 'tokentokentoken' -RiseRoot '$root' -WorkDirectory '$(Join-Path $root 'work')' -FirstStartMinutes 1 -DropAudit no -EnforcementWaitSeconds 77",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            $run = {
                return ((& $shell -NoProfile -ExecutionPolicy Bypass -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            }
            $called = Join-Path $root 'bin\called.txt'

            # Started the way that the Run Command handler does it: the script as a file, the parameters by name on the command line.
            $direct = ((& $shell -NoProfile -NonInteractive -ExecutionPolicy Unrestricted -File $path -RegistrationToken 'tokentokentoken' -RiseRoot (Join-Path $root 'bestaat-niet') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            Assert-True -Condition ($direct -match '(?m)^rise\.langmode=' -and $direct -match '(?m)^rise\.error=NoRiseImage' -and $LASTEXITCODE -eq 1 -and $direct -notmatch 'tokentokentoken') `
                -Message "$label -File met de parameters op de opdrachtregel, zoals de handler: het script start, meldt als eerste de taalmodus en bindt het token ($direct)"

            [System.IO.File]::WriteAllText((Join-Path $root 'bin\register-host.ps1'), $stubNew, $script:Utf8)
            [System.IO.File]::WriteAllText((Join-Path $root 'state\enforcement.json'), '{"schemaVersion":1,"phase":"boot","state":"blocked","blockedAfterSeconds":52,"repairedBy":"service-restart"}', $script:Utf8)
            $good = & $run
            Assert-True -Condition ($good -match '(?m)^rise\.regate=yes' -and $good -match '(?m)^rise\.regseconds=\d+' -and $good -match '(?m)^rise\.regexit=0' -and $good -match '(?m)^rise\.enfstate=blocked' -and
                $good -match '(?m)^rise\.enfafter=52' -and $good -match '(?m)^rise\.enfrepair=service-restart' -and $good -match '(?m)^rise\.result=ok' -and $good -match '(?m)^exit=0' -and $good -notmatch 'tokentokentoken') `
                -Message "$label met de poort: de wachttijd gaat mee, het bewijs van de kanarie wordt gemeld en het token staat niet in de uitvoer ($good)"
            Assert-Equal 'wait=77 apply=True agent=agent.msi loader=bootloader.msi' ([System.IO.File]::ReadAllText($called).Trim()) "$label register-host.ps1 kreeg -EnforcementWaitSeconds en de twee installatiebestanden"
            Assert-True -Condition ($good -match '(?m)^rise\.vendor=no' -and $good -match '(?m)^rise\.signatureagent=valid') -Message "$label zonder installatiebestanden in C:\RISE\vendor haalt het script ze zelf op ($good)"

            # An image from 2026.12.7 on has the two installers in C:\RISE\vendor: nothing is fetched and register-host.ps1 gets no paths.
            $stubVendor = @'
param([string] $RegistrationToken, [string] $AgentMsi, [string] $BootLoaderMsi, [int] $EnforcementWaitSeconds = -1, [switch] $Apply)
Set-Content -LiteralPath (Join-Path $PSScriptRoot 'called.txt') -Value ('agent=[' + $AgentMsi + '] loader=[' + $BootLoaderMsi + '] wait=' + $EnforcementWaitSeconds)
exit 0
'@
            [System.IO.File]::WriteAllText((Join-Path $root 'bin\register-host.ps1'), $stubVendor, $script:Utf8)
            [void] [System.IO.Directory]::CreateDirectory((Join-Path $root 'vendor'))
            [System.IO.File]::WriteAllText((Join-Path $root 'vendor\Microsoft.RDInfra.RDAgent.Installer-x64-1.0.9999.0.msi'), 'agent', $script:Utf8)
            [System.IO.File]::WriteAllText((Join-Path $root 'vendor\Microsoft.RDInfra.RDAgentBootLoader.Installer-x64.msi'), 'loader', $script:Utf8)
            $vendorLines = @(
                "function Invoke-WebRequest { param([switch] `$UseBasicParsing, `$Uri, `$OutFile, `$MaximumRedirection, `$TimeoutSec) Set-Content -LiteralPath '$(Join-Path $root 'download-called.txt')' -Value `$Uri; Set-Content -LiteralPath `$OutFile -Value 'msi' }",
                "& '$path' -RegistrationToken 'tokentokentoken' -RiseRoot '$root' -WorkDirectory '$(Join-Path $root 'work')' -FirstStartMinutes 1 -DropAudit no",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            $vendorHarness = Join-Path $root 'harness-vendor.ps1'
            [System.IO.File]::WriteAllText($vendorHarness, ($vendorLines -join "`r`n"), $script:Utf8)
            $fromVendor = ((& $shell -NoProfile -ExecutionPolicy Bypass -File $vendorHarness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            Assert-True -Condition ($fromVendor -match '(?m)^rise\.vendor=yes' -and $fromVendor -notmatch '(?m)^rise\.signature' -and $fromVendor -notmatch '(?m)^rise\.sha' -and $fromVendor -match '(?m)^rise\.regexit=0' -and
                $fromVendor -match '(?m)^rise\.result=ok' -and $fromVendor -match '(?m)^exit=0' -and -not (Test-Path -LiteralPath (Join-Path $root 'download-called.txt'))) `
                -Message "$label met de installatiebestanden in C:\RISE\vendor wordt er niets opgehaald ($fromVendor)"
            Assert-Equal 'agent=[] loader=[] wait=180' ([System.IO.File]::ReadAllText($called).Trim()) "$label register-host.ps1 zoekt ze zelf in de vendor-map en krijgt de standaardwachttijd van 180 seconden"
            Remove-Item -LiteralPath (Join-Path $root 'vendor') -Recurse -Force
            [System.IO.File]::WriteAllText((Join-Path $root 'bin\register-host.ps1'), $stubNew, $script:Utf8)

            $env:RISE_STUB_EXIT = '3'
            try {
                [System.IO.File]::WriteAllText((Join-Path $root 'state\enforcement.json'), '{"schemaVersion":1,"phase":"boot","state":"never","blockedAfterSeconds":null,"repairedBy":null}', $script:Utf8)
                $refused = & $run
                Assert-True -Condition ($refused -match '(?m)^rise\.regexit=3' -and $refused -match '(?m)^rise\.enfstate=never' -and $refused -notmatch '(?m)^rise\.enfafter=' -and $refused -notmatch '(?m)^rise\.enfrepair=' -and
                    $refused -match '(?m)^rise\.reason=FOUT-applocker-not-enforcing-de-kanarie-vond-geen-blokkade$' -and $refused -match '(?m)^rise\.error=RegisterHostFailed' -and $refused -match '(?m)^exit=1') `
                    -Message "$label een weigering van de poort: exitcode 3, de staat van de kanarie en de reden ($refused)"
                $env:RISE_STUB_LEAK = '1'
                $leaked = & $run
                Assert-True -Condition ($leaked -notmatch 'tokentokentoken' -and $leaked -match '(?m)^rise\.reason=FOUT-token-in-output$') -Message "$label een regel met het token wordt niet getoond ($leaked)"
            }
            finally {
                Remove-Item -LiteralPath Env:\RISE_STUB_EXIT -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath Env:\RISE_STUB_LEAK -ErrorAction SilentlyContinue
            }

            [System.IO.File]::WriteAllText((Join-Path $root 'bin\register-host.ps1'), $stubOld, $script:Utf8)
            Remove-Item -LiteralPath (Join-Path $root 'state\enforcement.json') -Force
            $old = & $run
            Assert-True -Condition ($old -match '(?m)^rise\.regate=no' -and $old -match '(?m)^rise\.regexit=0' -and $old -notmatch '(?m)^rise\.enfstate=' -and $old -match '(?m)^rise\.result=ok' -and $old -match '(?m)^exit=0') `
                -Message "$label een register-host.ps1 zonder de poort krijgt de parameter niet ($old)"
            Assert-Equal 'wait=none apply=True' ([System.IO.File]::ReadAllText($called).Trim()) "$label en wordt toch aangeroepen met -Apply"
        }
        finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Invoke-RiseTest -Name 'AVD: het gastscript dat het logboek van de Run Command-handler leest, gebruikt alleen wat Constrained Language Mode toestaat en meldt alleen korte regels van een vaste vorm' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Get-RunCommandLog.ps1'
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)).Count 'geen methodeaanroepen'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true)).Count 'geen statische leden'
    Assert-Equal 0 @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true)).Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command')
    }, $true)).Count 'geen Add-Type, New-Object of Invoke-Expression'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripts van het image'

    $pwsh = (Get-Process -Id $PID).Path
    $shells = @($pwsh)
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $windowsPowerShell) {
        $shells += $windowsPowerShell
    }
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-handler-' + [guid]::NewGuid().ToString('N'))
    $logDirectory = Join-Path $root 'logs\Microsoft.CPlat.Core.RunCommandHandlerWindows\2.0.23'
    $packageDirectory = Join-Path $root 'packages\Microsoft.CPlat.Core.RunCommandHandlerWindows\2.0.23\Downloads\rise-avd-agent'
    [void] [System.IO.Directory]::CreateDirectory($logDirectory)
    [void] [System.IO.Directory]::CreateDirectory($packageDirectory)
    try {
        $blob = 'QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVphYmNkZWZnaGlqa2xtbm9wcXJzdHV2d3h5eg0123456789'
        $logLines = @(1..30 | ForEach-Object { "2026-12-25T23:53:$('{0:00}' -f $_) noise $_ nothing to see" }) + @(
            '2026-12-25T23:53:40 rise-avd-agent started with parameters',
            "2026-12-25T23:53:41 rise-avd-agent Error: Cannot process command because a mandatory parameter is missing $blob",
            "2026-12-25T23:53:42 rise-avd-agent failed with exit code 1; value=$([string] [char] 233) and a tab`tin the text",
            '2026-12-25T23:53:43 an unrelated line'
        )
        [System.IO.File]::WriteAllLines((Join-Path $logDirectory 'RunCommandExtension.log'), $logLines)
        [System.IO.File]::WriteAllText((Join-Path $packageDirectory 'stderr'), "Cannot process command because of one or more missing mandatory parameters: RegistrationToken.`r`nsecond line", $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $packageDirectory 'stdout'), '', $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $packageDirectory 'script0.ps1'), 'Write-Output hello', $script:Utf8)
        foreach ($shell in $shells) {
            $label = Split-Path -Leaf (Split-Path -Parent $shell)
            foreach ($mode in @('full', 'constrained')) {
                $harness = Join-Path $root 'harness.ps1'
                $lines = @(
                    $(if ($mode -eq 'constrained') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 1' }),
                    "& '$path' -LogRoot '$(Join-Path $root 'logs')' -PackageRoot '$(Join-Path $root 'packages')'",
                    'Write-Output (''exit='' + $LASTEXITCODE)'
                )
                [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
                $text = ((& $shell -NoProfile -ExecutionPolicy Bypass -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
                $rows = @($text -split "`r?`n" | Where-Object { $_ })
                Assert-True -Condition ($rows[0] -eq 'RISE-HANDLER-LOG dirs=2' -and $rows[-1] -eq 'exit=0') -Message "$label/$mode de kopregel en de afsluitcode ($($rows[0]); $($rows[-1]))"
                $bad = @($rows[1..($rows.Count - 2)] | Where-Object { $_ -notmatch '^[folp] [ -~]{1,170}$' })
                Assert-Equal 0 $bad.Count "$label/$mode elke regel heeft een vaste vorm van gewone tekens ($($bad -join ' | '))"
                Assert-True -Condition (@($rows | Where-Object { $_ -match '^f [0-9]+ .*RunCommandExtension\.log$' }).Count -eq 1 -and @($rows | Where-Object { $_ -match '^f 107 .*Downloads.*stderr$' }).Count -eq 1 -and @($rows | Where-Object { $_ -match '^f 0 .*Downloads.*stdout$' }).Count -eq 1) -Message "$label/$mode de bestanden met grootte ($text)"
                Assert-True -Condition (@($rows | Where-Object { $_ -match '^o stderr Cannot process command because of one or more missing mandatory parameters: RegistrationToken\. \| second line$' }).Count -eq 1) -Message "$label/$mode het begin van stderr ($text)"
                $logRows = @($rows | Where-Object { $_ -like 'l *' })
                Assert-True -Condition ($logRows.Count -le 12 -and @($logRows | Where-Object { $_ -match 'rise-avd-agent started' }).Count -eq 1 -and @($logRows | Where-Object { $_ -match 'Error: Cannot process command because a mandatory parameter is missing <long>' }).Count -eq 1 -and
                    @($logRows | Where-Object { $_ -match 'value=_{1,2} and a tab_in the text' }).Count -eq 1 -and @($logRows | Where-Object { $_ -match 'noise|unrelated' }).Count -eq 0) `
                    -Message "$label/$mode alleen logregels met een naam van ons Run Command of een foutwoord, een lange reeks als <long>, een teken buiten ASCII als _ ($($logRows -join ' | '))"
                Assert-True -Condition ([System.Text.Encoding]::UTF8.GetByteCount($text) -lt 3500) -Message "$label/$mode de uitvoer blijft ruim onder de 4 KB van een Run Command"
            }
        }
        $missing = ((& $pwsh -NoProfile -File $path -LogRoot (Join-Path $root 'bestaat-niet') -PackageRoot (Join-Path $root 'ook-niet') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($missing -match '(?m)^RISE-HANDLER-LOG dirs=0' -and $LASTEXITCODE -eq 0) -Message "zonder mappen van de handler: dirs=0 en geen fout ($missing)"
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het gastscript dat het beleid van PowerShell per scriptbestand leest, meldt alleen feiten van een vaste vorm, telt de bestanden van de handler en laat niets achter' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Get-ScriptPolicy.ps1'
    $parseErrors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText($path), [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ([System.IO.File]::ReadAllText($path) -notmatch '[^\x00-\x7F]') -Message 'alleen ASCII, zoals de scripten van het image'

    $pwsh = (Get-Process -Id $PID).Path
    $shells = @($pwsh)
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $windowsPowerShell) {
        $shells += $windowsPowerShell
    }
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-policy-' + [guid]::NewGuid().ToString('N'))
    $downloads = Join-Path $root 'handler\2.0.23\Downloads'
    [void] [System.IO.Directory]::CreateDirectory($downloads)
    try {
        # The script runs from a copy named like a Run Command script in the Downloads folder, as the handler does.
        $copy = Join-Path $downloads 'Script_rise-avd-policy_0.ps1'
        Copy-Item -LiteralPath $path -Destination $copy
        [System.IO.File]::WriteAllText((Join-Path $downloads 'Script_rise-avd-join-b_0.ps1'), ('Write-Output ''register''' + "`r`n") * 20, $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $downloads 'Script_rise-avd-settle1_0.ps1'), 'Write-Output ''settle''', $script:Utf8)
        [System.IO.File]::WriteAllText((Join-Path $downloads 'rise-other.ps1'), 'Write-Output ''not a Run Command script''', $script:Utf8)
        [System.IO.File]::SetLastWriteTimeUtc($copy, [datetime]::UtcNow)
        [System.IO.File]::SetLastWriteTimeUtc((Join-Path $downloads 'Script_rise-avd-join-b_0.ps1'), [datetime]::UtcNow.AddMinutes(-1))
        [System.IO.File]::SetLastWriteTimeUtc((Join-Path $downloads 'Script_rise-avd-settle1_0.ps1'), [datetime]::UtcNow.AddMinutes(-5))
        foreach ($shell in $shells) {
            $label = Split-Path -Leaf (Split-Path -Parent $shell)
            $text = ((& $shell -NoProfile -ExecutionPolicy Bypass -File $copy -DownloadsPattern (Join-Path $root 'handler\*\Downloads') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
            $rows = @($text -split "`r?`n" | Where-Object { $_ })
            $bad = @($rows | Where-Object { $_ -notmatch '^rise\.[a-z]{2,20}=[A-Za-z0-9._-]{1,60}$' })
            Assert-Equal 0 $bad.Count "$label elke regel is een feit van een vaste vorm ($($bad -join ' | '))"
            $facts = @{}
            foreach ($row in $rows) {
                $facts[($row -replace '^rise\.([a-z]+)=.*$', '$1')] = ($row -replace '^rise\.[a-z]+=', '')
            }
            Assert-True -Condition ($facts['syspol'] -match '^(None|Audit|Enforce|error)$' -and $facts['selfpol'] -match '^(None|Audit|Enforce|error)$' -and $facts['tinypol'] -match '^(None|Audit|Enforce|error)$') `
                -Message "$label het oordeel voor het systeem en voor twee scripts van het script zelf ($text)"
            Assert-Equal '3' $facts['files'] "$label alleen bestanden met de naam van een Run Command-script tellen (het script zelf, twee andere; niet rise-other.ps1)"
            Assert-True -Condition ($facts['spa'] -match '^policy-[0-9]+-(None|Audit|Enforce|error)$' -and $facts['spb'] -match '^join-b-500-(None|Audit|Enforce|error)$' -and $facts['spc'] -match '^settle1-[0-9]{1,3}-(None|Audit|Enforce|error)$') `
                -Message "$label per bestand de naam, de grootte en het oordeel, het nieuwste eerst ($text)"
            foreach ($name in @('cia', 'cib', 'cic', 'ala', 'alb', 'alc', 'ald')) {
                Assert-True -Condition ($facts.ContainsKey($name) -and $facts[$name] -match '^[0-9]+$') -Message "$label het aantal gebeurtenissen $name staat erbij"
            }
            Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path $downloads 'rise-tiny.ps1'))) -Message "$label het kleine eigen script is weer gewist"
            Assert-True -Condition ([System.Text.Encoding]::UTF8.GetByteCount($text) -lt 1500) -Message "$label de uitvoer blijft ver onder de 4 KB van een Run Command"
        }
        $empty = ((& $pwsh -NoProfile -File $path -DownloadsPattern (Join-Path $root 'bestaat-niet\*\Downloads') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($empty -match '(?m)^rise\.files=0$' -and $LASTEXITCODE -eq 0) -Message "zonder map van de handler: files=0 en geen fout ($empty)"
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: elk gastscript is geldig Windows PowerShell 5.1, ook zonder pwsh' -Action {
    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell)) {
        return
    }
    $files = @(Get-ChildItem -LiteralPath (Join-Path $script:ProofDirectory 'guest') -Filter '*.ps1' | ForEach-Object { $_.FullName })
    Assert-True -Condition ($files.Count -ge 8) -Message "er zijn gastscripts om te ontleden ($($files.Count))"
    $harness = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-parse-' + [guid]::NewGuid().ToString('N') + '.ps1')
    try {
        $lines = @(
            'param([string] $Files)',
            'foreach ($file in ($Files -split ''\|'')) {',
            '    $errors = $null',
            '    $null = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref] $null, [ref] $errors)',
            '    Write-Output (([System.IO.Path]::GetFileName($file)) + ''='' + @($errors).Count + '' (version '' + $PSVersionTable.PSVersion.Major + '')'')',
            '}'
        )
        [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
        $text = ((& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $harness -Files ($files -join '|') 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        $results = @($text -split "`r?`n" | Where-Object { $_ -match '=' })
        Assert-True -Condition ($results.Count -eq $files.Count -and @($results | Where-Object { $_ -notmatch '=0 \(version 5\)$' }).Count -eq 0) `
            -Message "geen enkel gastscript heeft een ontleedfout in Windows PowerShell 5.1 ($text)"
    }
    finally {
        Remove-Item -LiteralPath $harness -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: de gebeurtenissen van Code Integrity komen in stukken van de VM, worden gecontroleerd en door de tool van het image omgezet' -Action {
    $evidence = New-CiFakeEvidence
    Assert-True -Condition ($evidence.Chunks.Count -ge 2) -Message 'de proefdata heeft meer dan een stuk'
    $run = Invoke-AvdFakeRun -Hosts 2 -RiseProfileId 'avd-proof' -AgentInstall image -CollectCiSigners -Scenario @{ CiEvidence = $evidence }
    $state = $run.State
    $fake = $global:AVD_FAKE
    Assert-True -Condition $state.Passed -Message "de keten slaagt ($($state.Verdict))"
    $ci = $state.CiSigners
    Assert-True -Condition ($null -ne $ci -and $ci.Status -eq 'ok' -and $ci.Chunks -eq $evidence.Chunks.Count -and $ci.Header.Sha256 -eq $evidence.Sha256) `
        -Message "de gebeurtenissen kwamen binnen (toestand $($ci.Status): $(@($ci.Notes) -join ' '))"
    $document = $ci.Json | ConvertFrom-Json
    Assert-True -Condition (@($document.candidates).Count -ge 1 -and $document.tool -eq 'Get-AppControlAuditSigners') -Message 'de tool van het image maakte er kandidaat-ondertekenaars van'
    Assert-True -Condition ($ci.Selected.Source -eq '120' -and $ci.Selected.Files -eq '90' -and $ci.Selected.Hits -eq '3' -and $ci.Selected.Matched -eq '2' `
            -and @($ci.Selected.Directories).Count -eq 2 -and $ci.Selected.Directories[0] -eq '60x-Windows-System32' -and $ci.Selected.Directories[1] -eq '3x-Program-Files-Microsoft-RDInfra') `
        -Message "de tellingen van het filter en de mappen staan in de uitkomst ($($ci.Selected | ConvertTo-Json -Compress))"
    Assert-True -Condition ($ci.Selected.Installers -eq '2' -and $ci.Selected.Azure -eq '56' -and $ci.Selected.SignedFound -eq '250' -and $ci.Selected.SignedFiles -eq '40' -and @($ci.Selected.Signatures).Count -eq 2 `
            -and $ci.Selected.Signatures[0] -eq '38x-Valid, CA Microsoft-Code-Signing-PCA-2011, uitgever Microsoft-Corporation, eerste bestand in map RDAgent' -and $ci.Selected.Signatures[1] -eq '2x-NotSigned, CA -, uitgever -, eerste bestand in map RDAgentBootLoader') `
        -Message "de installatiebestanden, de Azure-gebeurtenissen en de handtekeningen op schijf staan in de uitkomst ($($ci.Selected | ConvertTo-Json -Compress))"
    Assert-Sequence -Commands @($fake.Events) -ExpectedInOrder @(
        'ci-put:', 'ci-delete:', 'rc-put:', 'rc-delete:', 'token-delete', 'restart:', 'check-put:', 'drain:', 'session-list',
        'ci-put:', 'ci-export:', 'ci-delete:', 'ci-chunk:', 'ci-chunk:'
    ) -Message 'het logboek wordt eerst groter gezet, voor de registratie; de gebeurtenissen worden na de eindcontrole opgehaald'
    $ciBodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-ci-*' -and $_.Method -eq 'put' })
    Assert-Equal 0 @($ciBodies | Group-Object -Property Path | Where-Object { $_.Count -gt 1 }).Count 'elke aanroep heeft een eigen naam: een run command dat net is verwijderd, wordt op de achtergrond verwijderd en een nieuw onder dezelfde naam kan dan mislukken'
    Assert-True -Condition (@($ciBodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-ci-log' }).Count -eq 1 -and @($ciBodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-ci-export' }).Count -eq 1 -and @($ciBodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-ci-c0-a1' }).Count -eq 1) `
        -Message 'de namen zijn log, export en per stuk en poging een eigen naam'
    Assert-True -Condition ($ciBodies[0].Json -match 'wevtutil' -and $ciBodies[0].Json -match '67108864') -Message 'de eerste aanroep zet het logboek op 64 MB'
    Assert-True -Condition ($ciBodies[1].Json -match 'rise-ci-avd\.xml' -and $ciBodies[1].Json -match 'RISE-EVIDENCE' -and $ciBodies[1].Json -match 'RiseEvidenceSource') `
        -Message 'de export is het filter van de proef gevolgd door het script van het image'
    Assert-True -Condition ($ciBodies[2].Json -match 'RiseChunkIndex = 0' -and $ciBodies[3].Json -match 'RiseChunkIndex = 1') -Message 'elk stuk heeft zijn eigen nummer'
    Assert-Equal (2 + $evidence.Chunks.Count) $ciBodies.Count 'het logboek, de export en een aanroep per stuk'
    Assert-Equal 1 @($fake.Events | Where-Object { $_ -like 'ci-export:*' }).Count 'een export, van een host'
    Assert-True -Condition ($state.Phases.Contains('code-integrity')) -Message 'de duur van deze stap staat in de samenvatting'
    $markdown = (Format-ProofAvdLines -Avd $state) -join "`n"
    Assert-True -Condition ($markdown -match '### Code Integrity \(audit\): de onderdelen van AVD en Azure' -and $markdown -match '<details><summary>De JSON van de tool</summary>' -and $markdown -match 'kandidaat-ondertekenaar') `
        -Message 'de samenvatting toont de lijst van de tool in een uitklapblok'
    Assert-True -Condition ($markdown -notmatch '<Event |xmlns=|SystemTime') -Message 'geen ruwe XML in de samenvatting'
    Assert-True -Condition ($markdown -match '120 gebeurtenissen' -and $markdown -match '90 daarvan \(3076 en 3077\) gingen over een bestand' -and $markdown -match 'Bij 3 van die gebeurtenissen' -and $markdown -match '60x-Windows-System32, 3x-Program-Files-Microsoft-RDInfra') `
        -Message 'de samenvatting toont de tellingen en de mappen, zodat een uitkomst van nul te begrijpen is'
    Assert-True -Condition ($markdown -match 'gingen 2 gebeurtenissen' -and $markdown -match 'bij 56 een pad in een map van de VM-agent of de extensies van Azure' -and $markdown -match 'Op schijf staan onder de AVD-mappen 250 bestanden \(\.exe, \.dll, \.sys\), waarvan er 40 zijn gelezen' `
            -and $markdown -match '38x-Valid, CA Microsoft-Code-Signing-PCA-2011, uitgever Microsoft-Corporation, eerste bestand in map RDAgent; 2x-NotSigned, CA -, uitgever -, eerste bestand in map RDAgentBootLoader') `
        -Message 'de samenvatting toont wie de bestanden op schijf ondertekende en hoeveel gebeurtenissen de installatiebestanden gaven'
}

Invoke-RiseTest -Name 'AVD: een ontbrekende kopregel, te veel stukken, een kapot stuk of niets te melden wordt gemeld en is nooit fataal' -Action {
    $evidence = New-CiFakeEvidence
    $item = [pscustomobject]@{
        VmName = 'riseproof-01'
        Region = 'northeurope'
        VmId = "/subscriptions/$script:Subscription/resourceGroups/rg-riseproof-test/providers/Microsoft.Compute/virtualMachines/riseproof-01"
    }
    $collect = {
        param($Mode)
        Reset-AvdFake
        $global:AVD_FAKE.Scenario.CiMode = $Mode
        $global:AVD_FAKE.Scenario.CiEvidence = $evidence
        return (Invoke-ProofAvdCiEvidence `
            -Item $item -SubscriptionId $script:Subscription -ProofDirectory $script:ProofDirectory `
            -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30)) -PollSeconds 0 -BudgetScale 0.002 -MaxChunks 5)
    }
    $noHeader = & $collect 'no-header'
    Assert-True -Condition ($noHeader.Status -eq 'no-header' -and $noHeader.Notes.Count -eq 1 -and $noHeader.Selected.Source -eq '10') -Message 'zonder kopregel: een melding en de aantallen van het filter'
    $empty = & $collect 'empty'
    Assert-True -Condition ($empty.Status -eq 'empty' -and $empty.Chunks -eq 0 -and $empty.Json -eq '') -Message 'niets over AVD-onderdelen: leeg, zonder stukken'
    $emptyText = (Format-ProofAvdCiLines -Ci $empty) -join "`n"
    Assert-True -Condition ($emptyText -match 'Geen enkele gebeurtenis ging over een onderdeel van AVD of Azure' -and $emptyText -match '6 daarvan \(3076 en 3077\) gingen over een bestand' -and $emptyText -match 'Bij 0 van die gebeurtenissen' -and $emptyText -match 'bij 0 een pad in een map van de VM-agent' -and $emptyText -match '4x-Windows-System32, 2x-Users' -and $emptyText -match 'gingen 0 gebeurtenissen' -and $emptyText -notmatch 'Op schijf staan') `
        -Message 'bij een leeg resultaat zegt de samenvatting waar de gebeurtenissen wel over gingen'
    $tooBig = & $collect 'too-big'
    Assert-True -Condition ($tooBig.Status -eq 'too-large' -and $tooBig.Chunks -eq 30 -and $tooBig.Notes[0] -match '90000 tekens' -and @($global:AVD_FAKE.Events | Where-Object { $_ -like 'ci-chunk:*' }).Count -eq 0) `
        -Message 'te groot: geen enkel stuk wordt opgehaald'
    Assert-True -Condition ($tooBig.Selected.SignatureCut -and ((Format-ProofAvdCiLines -Ci $tooBig) -join "`n") -match 'na 90 seconden afgebroken') `
        -Message 'een afgebroken lezing van de handtekeningen staat in de samenvatting'
    $retry = & $collect 'bad-chunk-once'
    Assert-True -Condition ($retry.Status -eq 'ok' -and @($global:AVD_FAKE.Events | Where-Object { $_ -like 'ci-chunk:*:1' }).Count -eq 2) -Message 'een stuk van de verkeerde lengte wordt opnieuw gevraagd'
    $lost = & $collect 'bad-chunk-always'
    Assert-True -Condition ($lost.Status -eq 'chunk-lost' -and @($global:AVD_FAKE.Events | Where-Object { $_ -like 'ci-chunk:*:1' }).Count -eq 3 -and $lost.Json -eq '') `
        -Message 'na drie pogingen geeft de stap het op, met een melding'
    $tampered = $evidence.Clone()
    $tampered.Sha256 = ('f' * 64)
    Reset-AvdFake
    $global:AVD_FAKE.Scenario.CiEvidence = $tampered
    $invalid = Invoke-ProofAvdCiEvidence -Item $item -SubscriptionId $script:Subscription -ProofDirectory $script:ProofDirectory `
        -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30)) -PollSeconds 0 -BudgetScale 0.002 -MaxChunks 5
    Assert-True -Condition ($invalid.Status -eq 'invalid' -and $invalid.Notes[0] -match 'controlesom') -Message 'een verkeerde controlesom wordt niet uitgepakt'
    $missingTool = $null
    Reset-AvdFake
    $global:AVD_FAKE.Scenario.CiEvidence = $evidence
    $missingTool = Invoke-ProofAvdCiEvidence -Item $item -SubscriptionId $script:Subscription -ProofDirectory $script:ProofDirectory `
        -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30)) -PollSeconds 0 -BudgetScale 0.002 -MaxChunks 5 -ToolPath (Join-Path $script:Repository 'bestaat-niet.ps1')
    Assert-True -Condition ($missingTool.Status -eq 'missing' -and @($global:AVD_FAKE.Events).Count -eq 0) -Message 'een ontbrekende tool: een melding, en er wordt niets in de VM gedaan'

    # A problem in this step never fails the proof: the whole run still passes.
    $run = Invoke-AvdFakeRun -Hosts 2 -RiseProfileId 'avd-proof' -AgentInstall image -CollectCiSigners -Scenario @{ CiMode = 'no-header'; CiEvidence = $evidence; CiLogFails = @('riseproof-02', 'riseproof-03') }
    Assert-True -Condition ($run.State.Passed -and $run.State.CiSigners.Status -eq 'no-header') -Message 'de run slaagt, ook als de gebeurtenissen niet te halen zijn'
    Assert-True -Condition (@($run.State.Notes | Where-Object { $_ -like 'De grootte van het logboek*' }).Count -eq 1) -Message 'het niet kunnen vergroten van het logboek staat als melding in de uitkomst'
}

Invoke-RiseTest -Name 'AVD: ci_scope all haalt alle gebeurtenissen na de wachttijd op, zet ze versleuteld klaar en toont in de run alleen aantallen' -Action {
    $evidence = New-CiFakeEvidence -ChunkSize 3900
    $rsa = [System.Security.Cryptography.RSA]::Create(3072)
    $publicKey = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo())
    $privateKey = [Convert]::ToBase64String($rsa.ExportPkcs8PrivateKey())
    $rsa.Dispose()
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-ci-all-' + [guid]::NewGuid().ToString('N'))
    try {
        $export = Join-Path $work 'export'
        $run = Invoke-AvdFakeRun -Hosts 2 -RiseProfileId 'avd-proof' -AgentInstall image -CollectCiSigners -CiScope all -CiSoakMinutes 5 `
            -CiExportDirectory $export -CiExportKey $publicKey -Scenario @{ CiEvidence = $evidence }
        $state = $run.State
        $fake = $global:AVD_FAKE
        $ci = $state.CiSigners
        Assert-True -Condition ($state.Passed -and $ci.Status -eq 'ok' -and $ci.Scope -eq 'all' -and $ci.ChunkChars -eq 3900 -and $ci.Chunks -eq $evidence.Chunks.Count) `
            -Message "alle gebeurtenissen kwamen in stukken van 3900 tekens binnen (toestand $($ci.Status): $(@($ci.Notes) -join ' '))"
        Assert-True -Condition ($state.CiSoak.Requested -eq 5 -and $state.CiSoak.Registered -ge 0 -and $null -ne $state.CiSoak.SinceRestart -and $state.Phases.Contains('wachten-ci')) `
            -Message "de wachttijd staat in de uitkomst ($($state.CiSoak | ConvertTo-Json -Compress))"
        Assert-True -Condition (@($fake.Events | Where-Object { $_ -like 'ci-export-all:*' }).Count -eq 1 -and @($fake.Events | Where-Object { $_ -like 'ci-export:*' }).Count -eq 0) `
            -Message 'een export van het hele logboek, zonder het filter op AVD-mappen'
        $bodies = @($fake.Bodies | Where-Object { $_.Path -like '*/runCommands/rise-avd-ci-*' -and $_.Method -eq 'put' })
        Assert-True -Condition ($bodies[1].Json -match 'RiseEvidenceMaxChars = \d+' -and $bodies[1].Json -notmatch 'rise-ci-avd\.xml' -and $bodies[2].Json -match 'RiseChunkSize = 3900') `
            -Message 'de export en elk stuk krijgen hun grootte mee'

        $files = @(Get-ChildItem -LiteralPath $export -Recurse -File)
        Assert-True -Condition ($files.Count -eq 1 -and $files[0].Name -eq 'ci-export.sealed.json' -and $files[0].FullName -eq $ci.SealedFile) -Message 'in de map staat alleen het versleutelde bestand'
        Assert-True -Condition ([System.IO.File]::ReadAllText($files[0].FullName) -notmatch '<Events|candidates') -Message 'en daarin staat niets leesbaars'
        $opened = @(ConvertFrom-ProofAvdSealedFiles -Path $ci.SealedFile -PrivateKey $privateKey -Destination (Join-Path $work 'opened'))
        Assert-Equal 'code-integrity-events.xml,signers.json' (@($opened | ForEach-Object { Split-Path -Leaf $_ } | Sort-Object) -join ',') 'met de privesleutel komen de gebeurtenissen en de lijst van de tool eruit'
        Assert-True -Condition ([System.IO.File]::ReadAllText((Join-Path $work 'opened\code-integrity-events.xml')).StartsWith('<Events>')) -Message 'de gebeurtenissen zijn heel'
        Assert-True -Condition (@(([System.IO.File]::ReadAllText((Join-Path $work 'opened\signers.json')) | ConvertFrom-Json).candidates).Count -ge 1) -Message 'de lijst van de tool is heel'

        $markdown = (Format-ProofAvdLines -Avd $state) -join "`n"
        Assert-True -Condition ($markdown -match 'alle gebeurtenissen van de host' -and $markdown -match 'RISE-EVIDENCE-LOG records=131' -and $markdown -match 'RISE-EVIDENCE-READ source=log 3076=80' `
                -and $markdown -match 'hoogstens 3900 tekens' -and $markdown -match 'kandidaat-ondertekenaar' -and $markdown -match 'versleuteld in het artifact' `
                -and $markdown -match 'minuten geregistreerd \(gevraagd: 5\) en [\d,.]+ minuten na de herstart') `
            -Message 'de samenvatting toont de aantallen, de wachttijd en waar de gebeurtenissen staan'
        Assert-True -Condition ($markdown -notmatch '::add-mask|rise-geheimpad|De JSON van de tool|<Event |SystemTime') -Message 'geen workflowopdracht, geen pad, geen JSON van de tool en geen ruwe XML in de openbare samenvatting'
        $cut = $ci.PSObject.Copy()
        $cut.Header = [pscustomobject]@{ Kept = 100; Unique = 2; Truncated = $true }
        Assert-True -Condition (((Format-ProofAvdCiLines -Ci $cut) -join "`n") -match 'ingekort: de oudste groepen zijn bewaard') -Message 'een ingekorte export staat in de samenvatting'

        $short = [System.Security.Cryptography.RSA]::Create(2048)
        $shortKey = [Convert]::ToBase64String($short.ExportSubjectPublicKeyInfo())
        $short.Dispose()
        $item = [pscustomobject]@{
            VmName = 'riseproof-01'
            Region = 'northeurope'
            VmId = "/subscriptions/$script:Subscription/resourceGroups/rg-riseproof-test/providers/Microsoft.Compute/virtualMachines/riseproof-01"
        }
        Reset-AvdFake
        $global:AVD_FAKE.Scenario.CiEvidence = $evidence
        $refused = Invoke-ProofAvdCiEvidence -Item $item -SubscriptionId $script:Subscription -ProofDirectory $script:ProofDirectory `
            -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30)) -PollSeconds 0 -BudgetScale 0.002 -Scope all -ExportDirectory (Join-Path $work 'short') -ExportKey $shortKey
        Assert-True -Condition ($refused.Status -eq 'ok' -and -not $refused.SealedFile -and ($refused.Notes -join ' ') -match 'niet versleuteld klaargezet' -and -not (Test-Path -LiteralPath (Join-Path $work 'short\ci-export.sealed.json'))) `
            -Message 'een te korte sleutel: geen bestand, een melding, geen fout'
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: het filter van de VM kiest de gebeurtenissen over de AVD- en Azure-mappen, ook als het pad in een ander veld of in het proces staat, en telt per map' -Action {
    # The real filter and the export script of the image run in a child process (Windows PowerShell, the shell of the VM, when
    # it is there), with a made-up Get-WinEvent and SystemRoot in a temp folder: nothing is read from the real log and nothing
    # is written under C:\Windows.
    $shell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $shell)) {
        $shell = (Get-Process -Id $PID).Path
    }
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-ci-filter-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory((Join-Path $work 'Temp'))
    try {
        $harnessText = @'
param([string] $Repo, [string] $Work, [string] $Roots = '')
$ErrorActionPreference = 'Stop'
$env:SystemRoot = $Work
if ($Roots) {
    $RiseAvdSignatureRoots = @($Roots)
}
$fixture = [IO.File]::ReadAllText((Join-Path $Repo 'image\tests\fixtures\appcontrol-audit\platform.xml'))
$parts = @([regex]::Split($fixture, '(?=<Event )') | Where-Object { $_.Trim() -ne '' })
$fileXml = $parts[0]
$signatureXml = $parts[1]
$otherActivity = '00000000-0000-0000-0000-000000000004'
$avdActivity = '00000000-0000-0000-0000-000000000101'
$bufferActivity = '00000000-0000-0000-0000-000000000102'
$processActivity = '00000000-0000-0000-0000-000000000103'
$msiActivity = '00000000-0000-0000-0000-000000000104'
$avdPath = '\Device\HarddiskVolume3\Program Files\Microsoft RDInfra\RDAgent_1.0.99\RDAgent.exe'
function New-Variant {
    param([string] $Xml, [string] $From, [string] $To, [int] $Record)
    return (($Xml -replace [regex]::Escape($From), $To) -replace 'EventRecordID>\d+<', ('EventRecordID>' + $Record + '<'))
}
function New-Record {
    param([int] $Id, [string] $Activity, [string] $Xml)
    $record = [pscustomobject]@{ Id = $Id; ActivityId = [guid] $Activity; Xml = $Xml }
    Add-Member -InputObject $record -MemberType ScriptMethod -Name ToXml -Value { return $this.Xml }
    return $record
}
# The event log of Windows writes attribute values between single quotes: this one does too.
$otherFile = $fileXml -replace 'Name="([^"]*)"', "Name='`$1'"
$avdFile = (New-Variant -Xml $fileXml -From $otherActivity -To $avdActivity -Record 2007) -replace '\\Device\\HarddiskVolume3\\WindowsAzure\\[^<]*', $avdPath
$bufferFile = (New-Variant -Xml $avdFile -From $avdActivity -To $bufferActivity -Record 2009) -replace 'Name="File Name"', 'Name="FileNameBuffer"'
$processFile = ((New-Variant -Xml $avdFile -From $avdActivity -To $processActivity -Record 2011) -replace [regex]::Escape($avdPath), '\Device\HarddiskVolume3\Windows\System32\foo.dll') -replace '</EventData>', ('<Data Name="Process Name">' + $avdPath + '</Data></EventData>')
$msiFile = (New-Variant -Xml $avdFile -From $avdActivity -To $msiActivity -Record 2013) -replace [regex]::Escape($avdPath), '\Device\HarddiskVolume3\Windows\Temp\rise-avd\RDAgent.msi'
$script:Records = @(
    (New-Record -Id 3076 -Activity $otherActivity -Xml $otherFile),
    (New-Record -Id 3089 -Activity $otherActivity -Xml $signatureXml),
    (New-Record -Id 3076 -Activity $avdActivity -Xml $avdFile),
    (New-Record -Id 3089 -Activity $avdActivity -Xml (New-Variant -Xml $signatureXml -From $otherActivity -To $avdActivity -Record 2008)),
    (New-Record -Id 3076 -Activity $bufferActivity -Xml $bufferFile),
    (New-Record -Id 3089 -Activity $bufferActivity -Xml (New-Variant -Xml $signatureXml -From $otherActivity -To $bufferActivity -Record 2010)),
    (New-Record -Id 3076 -Activity $processActivity -Xml $processFile),
    (New-Record -Id 3089 -Activity $processActivity -Xml (New-Variant -Xml $signatureXml -From $otherActivity -To $processActivity -Record 2012)),
    (New-Record -Id 3076 -Activity $msiActivity -Xml $msiFile),
    (New-Record -Id 3089 -Activity $msiActivity -Xml (New-Variant -Xml $signatureXml -From $otherActivity -To $msiActivity -Record 2014))
)
function Get-WinEvent {
    [CmdletBinding()]
    param([hashtable] $FilterHashtable, [switch] $Oldest)
    $ids = @($FilterHashtable.Id)
    return @($script:Records | Where-Object { $ids -contains $_.Id })
}
$combined = [IO.File]::ReadAllText((Join-Path $Repo 'deploy\proofs\guest\Select-AvdCiEvents.ps1')) + [IO.File]::ReadAllText((Join-Path $Repo 'image\build\runcommand\Export-CodeIntegrityEvents.ps1'))
$path = Join-Path $Work 'combined.ps1'
[IO.File]::WriteAllText($path, $combined, (New-Object System.Text.UTF8Encoding($false)))
$output = @(. $path)
$output | ForEach-Object { 'OUT: ' + $_ }
$bytes = [Convert]::FromBase64String([IO.File]::ReadAllText((Join-Path $Work 'Temp\rise-ci-evidence.b64')))
$stream = New-Object System.IO.MemoryStream(, $bytes)
$reader = New-Object System.IO.StreamReader((New-Object System.IO.Compression.GZipStream($stream, [System.IO.Compression.CompressionMode]::Decompress)))
$xml = $reader.ReadToEnd()
'XML-EVENTS: ' + ([regex]::Matches($xml, '<Event ')).Count
'XML-AVD: ' + ($xml -match 'Microsoft RDInfra')
'XML-AZURE: ' + ($xml -match 'WindowsAzure')
'XML-MSI: ' + ($xml -match 'rise-avd')
'XML-ROOT: ' + $xml.StartsWith('<Events>')
'@
        $harness = Join-Path $work 'harness.ps1'
        [System.IO.File]::WriteAllText($harness, $harnessText, $script:Utf8)
        $roots = Join-Path $work 'avd-files'
        $agentFolder = Join-Path $roots 'RDAgent_1.0.5'
        [void] [System.IO.Directory]::CreateDirectory($agentFolder)
        foreach ($name in @('RDAgent.exe', 'Plugin.dll', 'notes.txt')) {
            [System.IO.File]::WriteAllText((Join-Path $agentFolder $name), 'not a program', $script:Utf8)
        }
        $text = ((& $shell -NoProfile -ExecutionPolicy Bypass -File $harness -Repo $script:Repository -Work $work -Roots $roots 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        $exitCode = $LASTEXITCODE
        Assert-True -Condition ($exitCode -eq 0 -and $text -match '(?m)^OUT: RISE-EVIDENCE read=8 groups=4 unique=4 kept=8 truncated=0 ') -Message "het filter en het script van het image slagen samen (afsluitcode $exitCode; $text)"
        Assert-True -Condition ($text -match '(?m)^OUT: rise\.cisource=10$' -and $text -match '(?m)^OUT: rise\.cifiles=5$' -and $text -match '(?m)^OUT: rise\.cihits=3$' -and $text -match '(?m)^OUT: rise\.ciazure=1$' -and $text -match '(?m)^OUT: rise\.cimatched=8$') `
            -Message "de tellingen kloppen: 10 gebeurtenissen, 5 over een bestand, 3 over de AVD-mappen (het pad in het bestand, in een ander veld en in het proces), 1 over een Azure-map, 8 gekozen ($text)"
        Assert-True -Condition ($text -match '(?m)^OUT: rise\.cimsi=1$') -Message "de gebeurtenissen over de installatiebestanden van de proef worden geteld ($text)"
        Assert-True -Condition ($text -match '(?m)^OUT: rise\.cidira=2x-Program-Files-Microsoft-RDInfra$' -and $text -match '(?m)^OUT: rise\.cidir[b-f]=1x-Windows-System32$' -and $text -match '(?m)^OUT: rise\.cidir[b-f]=1x-Windows-Temp$' -and $text -match '(?m)^OUT: rise\.cidir[b-f]=1x-WindowsAzure-GuestAgent_') `
            -Message "de mappen staan er per telling, de grootste eerst, ook als het logboek enkele aanhalingstekens gebruikt ($text)"
        Assert-True -Condition ($text -match '(?m)^OUT: rise\.cisigfound=2$' -and $text -match '(?m)^OUT: rise\.cisigfiles=2$' -and $text -match '(?m)^OUT: rise\.cisiga=\d+x-[A-Za-z]+$' -and $text -match '(?m)^OUT: rise\.cisigfa=RDAgent$' -and $text -notmatch 'rise\.cisigi') `
            -Message "de handtekeningen van de .exe en de .dll worden geteld (het tekstbestand niet), met de map zonder versie, en zonder naam als er geen certificaat is ($text)"
        Assert-True -Condition ($text -match '(?m)^XML-EVENTS: 8$' -and $text -match '(?m)^XML-AVD: True$' -and $text -match '(?m)^XML-AZURE: True$' -and $text -match '(?m)^XML-MSI: False$' -and $text -match '(?m)^XML-ROOT: True$') `
            -Message "alleen de groepen over de AVD- en Azure-mappen komen in het resultaat, onder <Events> ($text)"
        $default = ((& $shell -NoProfile -ExecutionPolicy Bypass -File $harness -Repo $script:Repository -Work $work 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        Assert-True -Condition ($LASTEXITCODE -eq 0 -and $default -match '(?m)^OUT: rise\.cisigfiles=\d+$') -Message "zonder opgegeven mappen zoekt het filter in de AVD-mappen van de VM en geeft het geen fout ($default)"
    }
    finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: de meting voor een beperkte taalmodus gebruikt alleen wat Constrained Language Mode toestaat, draait daarin, en doet in FullLanguage niets' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Get-AvdGuestCheckClm.ps1'
    $text = [System.IO.File]::ReadAllText($path)
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    $methodCalls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))
    $staticMembers = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node.Static }, $true))
    $typeLiterals = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] }, $true))
    $forbidden = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -in @('Add-Type', 'New-Object', 'Invoke-Expression', 'Invoke-Command', 'Start-Process', 'Out-File', 'Set-Content', 'Add-Content')
    }, $true))
    Assert-Equal 0 $methodCalls.Count 'geen methodeaanroepen'
    Assert-Equal 0 $staticMembers.Count 'geen statische leden van een type'
    Assert-Equal 0 $typeLiterals.Count 'geen typeliteralen buiten een cast'
    Assert-Equal 0 $forbidden.Count 'geen Add-Type, New-Object, Invoke-Expression, Start-Process en geen bestanden schrijven met een cmdlet'
    Assert-True -Condition ($text -notmatch '[^\x00-\x7F]' -and $text -notmatch 'RegistrationToken') -Message 'alleen ASCII en het token komt er niet in voor'

    # In a session that is switched to Constrained Language Mode the part answers with the facts the pipeline needs and ends the
    # script; in a normal session it does nothing, so the part that follows (with .NET) runs.
    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-clm-check-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    try {
        $both = Join-Path $root 'both.ps1'
        [System.IO.File]::WriteAllText($both, ($text + "`nWrite-Output 'after-the-guard'`n"), $script:Utf8)
        $run = {
            param($Mode)
            $harness = Join-Path $root "harness-$Mode.ps1"
            $lines = @(
                $(if ($Mode -eq 'clm') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 0' }),
                'Write-Output (''mode='' + $ExecutionContext.SessionState.LanguageMode)',
                "& '$both'",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        $constrained = & $run 'clm'
        Assert-True -Condition ($constrained -match '(?m)^mode=ConstrainedLanguage' -and $constrained -match '(?m)^rise\.langmode=ConstrainedLanguage$' -and $constrained -match '(?m)^rise\.clmreduced=yes$' -and $constrained -notmatch 'after-the-guard' -and $constrained -match '(?m)^exit=0') `
            -Message "in een beperkte sessie antwoordt het deel en eindigt het script ($constrained)"
        $names = @('boottime', 'uptime', 'bootloader', 'rdagent', 'termservice', 'guestagent', 'registered', 'aadjoined', 'fbresult', 'fbfailure', 'fbreboot', 'fbfirewall', 'fwout', 'fwon', 'fwsource', 'probestate', 'agenterrors', 'lasterrorid', 'fwdrops', 'fwaudit', 'bootstart', 'evgateway', 'evsocket', 'evbroker', 'svctimeouts')
        $missing = @($names | Where-Object { $constrained -notmatch "(?m)^rise\.$_=\S+$" })
        Assert-Equal 0 $missing.Count "elk feit dat de proef nodig heeft, staat erin (ontbreekt: $($missing -join ', '))"
        $facts = ConvertFrom-ProofAvdFacts -Output $constrained
        $os = Get-CimInstance -ClassName Win32_OperatingSystem
        $expected = [DateTimeOffset]::new($os.LastBootUpTime.ToUniversalTime()).ToUnixTimeSeconds()
        Assert-True -Condition ($facts.ContainsKey('boottime') -and [math]::Abs([long] $facts['boottime'] - $expected) -le 3) -Message "de starttijd komt overeen met die van Windows ($($facts['boottime']) tegen $expected)"
        Assert-True -Condition ($null -ne (ConvertFrom-ProofAvdBootTime -Facts $facts)) -Message 'de pipeline leest de starttijd'
        Assert-True -Condition ($constrained -notmatch 'Cannot invoke method|Cannot create type|Cannot access|not supported in this language mode') -Message 'geen klacht van Constrained Language Mode'
        $normal = & $run 'full'
        Assert-True -Condition ($normal -match '(?m)^mode=FullLanguage' -and $normal -notmatch '(?m)^rise\.' -and $normal -match '(?m)^after-the-guard$') -Message "in een gewone sessie doet het deel niets en loopt het script door ($normal)"
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: de meting van de taalmodus meldt per onderdeel ok of geweigerd met een korte reden, en wat -File en de call-operator met een script doen' -Action {
    $path = Join-Path $script:ProofDirectory 'guest\Measure-LanguageMode.ps1'
    $text = [System.IO.File]::ReadAllText($path)
    $parseErrors = $null
    [void] [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $null, [ref] $parseErrors)
    Assert-Equal 0 @($parseErrors).Count 'het script is geldig PowerShell'
    Assert-True -Condition ($text -notmatch '[^\x00-\x7F]' -and $text -notmatch 'RegistrationToken') -Message 'alleen ASCII en het token komt er niet in voor'
    $pwsh = (Get-Process -Id $PID).Path
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-clm-measure-' + [guid]::NewGuid().ToString('N'))
    [void] [System.IO.Directory]::CreateDirectory($root)
    try {
        $run = {
            param($Mode)
            $harness = Join-Path $root "harness-$Mode.ps1"
            $lines = @(
                $(if ($Mode -eq 'clm') { '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''' } else { '$null = 0' }),
                "& '$path'",
                'Write-Output (''exit='' + $LASTEXITCODE)'
            )
            [System.IO.File]::WriteAllText($harness, ($lines -join "`r`n"), $script:Utf8)
            return ((& $pwsh -NoProfile -File $harness 2>&1) | ForEach-Object { [string] $_ }) -join "`n"
        }
        $constrained = & $run 'clm'
        Assert-True -Condition ($constrained -match '(?m)^rise\.clmthis=ConstrainedLanguage$' -and $constrained -match '(?m)^rise\.clmstrmethod=ok$' -and $constrained -match '(?m)^rise\.clmdatemethod=ok$' `
                -and $constrained -match '(?m)^rise\.clmfilestatic=refused-Cannot-invoke-method\.-Method-invocation-is-support$' -and $constrained -match '(?m)^rise\.clmnewobject=refused-Cannot-create-type\.' -and $constrained -match '(?m)^rise\.clmaddtype=refused-Cannot-add-type\.' -and $constrained -match '(?m)^exit=0') `
            -Message "in een beperkte sessie zijn methoden op kerntypen toegestaan en worden andere types met een korte reden geweigerd ($constrained)"
        Assert-True -Condition ($constrained -match '(?m)^rise\.clmfresh=(FullLanguage|ConstrainedLanguage)$' -and $constrained -match '(?m)^rise\.clmfileown=exit0-out\d+-err0$' -and $constrained -match '(?m)^rise\.clmfileprobe=none$') `
            -Message "een nieuwe sessie, een eigen script met -File en het ontbreken van de probe worden gemeld ($constrained)"
        $normal = & $run 'full'
        Assert-True -Condition ($normal -match '(?m)^rise\.clmthis=FullLanguage$' -and $normal -match '(?m)^rise\.clmfilestatic=ok$' -and $normal -match '(?m)^rise\.clmnewobject=ok$' -and $normal -match '(?m)^rise\.clmaddtype=ok$') `
            -Message "in een gewone sessie is alles toegestaan ($normal)"
        Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'Temp\rise-clm-unsigned.ps1'))) -Message 'het tijdelijke script is weer weg'
        $facts = ConvertFrom-ProofAvdFacts -Output $constrained
        Assert-True -Condition ($facts.Count -ge 11) -Message 'de proef leest de feiten (korte waarden van een vaste vorm)'
    }
    finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Invoke-RiseTest -Name 'AVD: de workflow en het script hebben de invoer agent_install, ci_signers en restart_gate en keuren een onmogelijke combinatie af vóór de goedkeuring' -Action {
    $text = [System.IO.File]::ReadAllText((Join-Path $script:Repository '.github\workflows\proof-vm-creation.yml'))
    Assert-True -Condition ($text -match '(?s)\n      agent_install:\s*\r?\n.*?\n        default: auto\s*\r?\n        type: choice\s*\r?\n        options:\s*\r?\n          - auto\s*\r?\n          - image\s*\r?\n          - script') `
        -Message 'agent_install is een keuze met auto, image en script en staat standaard op auto'
    Assert-True -Condition ($text -match '(?s)\n      restart_gate:\s*\r?\n.*?\n        default: healthy\s*\r?\n        type: choice\s*\r?\n        options:\s*\r?\n          - healthy\s*\r?\n          - none') `
        -Message 'restart_gate is een keuze met healthy en none en staat standaard op healthy'
    Assert-True -Condition ($text -match '(?s)\n      ci_signers:\s*\r?\n.*?\n        default: false\s*\r?\n        type: boolean') -Message 'ci_signers staat standaard uit'
    Assert-True -Condition ($text -match '-AgentInstall \$env:RISE_PROOF_AGENT_INSTALL' -and $text -match '-CiSigners:\(\[bool\]::Parse\(\$env:RISE_PROOF_CI_SIGNERS\)\)' -and
        $text -match 'RISE_PROOF_RESTART_GATE: \$\{\{ inputs\.restart_gate \}\}' -and $text -match '-RestartGate \$env:RISE_PROOF_RESTART_GATE') `
        -Message 'de invoer gaat via omgevingsvariabelen naar het script'
    Assert-True -Condition ($text -match '(?s)\n  check:.*agent_install image vraagt een gallery-image.*ci_signers hoort bij avd.*\n  vm-creation:') -Message 'beide worden gecontroleerd in de job vóór de goedkeuring'
    $proofScript = [System.IO.File]::ReadAllText((Join-Path $script:ProofDirectory 'Invoke-VmCreationProof.ps1'))
    Assert-True -Condition ($proofScript -match "\[ValidateSet\('auto', 'image', 'script'\)\]" -and $proofScript -match 'AgentInstall image vraagt een gallery-image' -and $proofScript -match 'CiSigners hoort bij de AVD-fase') `
        -Message 'het script weigert image zonder RISE-profiel en CiSigners zonder AVD'
    Assert-True -Condition ($proofScript -match '(?s)\[ValidateSet\(''healthy'', ''none''\)\]\s*\r?\n\s*\[string\] \$RestartGate = ''healthy''' -and $proofScript -match '-RestartGate \$RestartGate') `
        -Message 'het script heeft RestartGate, standaard healthy, en geeft het door aan de AVD-fase'
    Assert-True -Condition ($text -match '(?s)\n      ci_scope:\s*\r?\n.*?\n        default: platform\s*\r?\n        type: choice\s*\r?\n        options:\s*\r?\n          - platform\s*\r?\n          - all' `
            -and $text -match '(?s)\n      ci_soak_minutes:\s*\r?\n.*?\n        default: ''0''\s*\r?\n' -and $text -match '(?s)\n      ci_export_key:\s*\r?\n') `
        -Message 'ci_scope (standaard platform), ci_soak_minutes (standaard 0) en ci_export_key zijn invoer'
    Assert-True -Condition ($text -match 'RISE_PROOF_CI_KEY: \$\{\{ inputs\.ci_export_key \}\}' -and $text -match '-CiScope \$env:RISE_PROOF_CI_SCOPE' -and $text -match '-CiSoakMinutes \(\[int\] \$env:RISE_PROOF_CI_SOAK\)' `
            -and $text -match '-CiExportKey \$env:RISE_PROOF_CI_KEY' -and $text -match '(?s)\n  check:.*ci_scope all en ci_soak_minutes horen bij ci_signers.*ci_scope all vraagt ci_export_key.*\n  vm-creation:') `
        -Message 'ze gaan via omgevingsvariabelen naar het script en onmogelijke combinaties stoppen vóór de goedkeuring'
    Assert-True -Condition ($proofScript -match "\[ValidateSet\('platform', 'all'\)\]" -and $proofScript -match 'CiScope all vraagt CiExportKey en CiExportDirectory') `
        -Message 'het script weigert all zonder sleutel en map'
}

Get-TestCounts | ConvertTo-Json -Compress
}
finally {
    Remove-TestRuntime
}
