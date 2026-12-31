Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$buildRoot = Join-Path (Get-ImageRoot) 'build'
. (Join-Path $buildRoot 'Invoke-ImageBuild.ps1')
. (Join-Path $buildRoot 'Invoke-ImageCleanup.ps1')

$subscription = '00000000-0000-0000-0000-000000000101'
$sha = ('a' * 40)
$script:runGroup = 'rg-riseproof-image-1234567890'
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$baseTime = [datetime]::Parse('2026-12-22T08:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)

# --- Een nep-az met een VM die onthoudt wat er met hem gebeurt. Er gaat niets naar Azure en alle wachttijden zijn nep. ---

function Get-OptionValue {
    param([object[]] $Arguments, [string] $Name)
    $index = [array]::IndexOf(@($Arguments), $Name)
    if ($index -lt 0) { return $null }
    return $Arguments[$index + 1]
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

function Get-BootText {
    param([int] $Number)
    # De boottijd in ticks, zoals het omhulsel hem schrijft: een datumtekst zou ConvertFrom-Json in een datum veranderen.
    return [string] ([datetime]::new(2026, 12, 22, 7, 0, 0, [DateTimeKind]::Utc)).AddMinutes($Number).Ticks
}

# Het antwoord van een Run Command die klaar is: de laatste regels van het omhulsel (RISE-BOOT, RISE-STEP en EXIT=) en wat het script zelf meldde.
function New-RunText {
    param([string] $Label, [int] $Code = 0, [string[]] $Extra = @(), [string] $BootStart, [string] $BootEnd, [switch] $NoExit)

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in $Extra) { $lines.Add($line) }
    $lines.Add("RISE-BOOT {""start"":""$BootStart"",""end"":""$BootEnd""}")
    $lines.Add("RISE-STEP {""name"":""$Label"",""exit"":$Code}")
    if (-not $NoExit) { $lines.Add("EXIT=$Code") }
    return ($lines -join "`n")
}

function Get-FakeRunResult {
    param([object] $Record)

    $vm = $script:Vm
    $o = $vm.Options
    $label = $Record.Label
    $now = Get-BootText -Number $vm.Boot
    $start = $Record.BootAtStart
    if ($label -eq $o.InterruptLabel) {
        return @{ State = 'Failed'; ExitCode = $null; Output = "bezig met $label"; Error = '' }
    }
    if (@($o.FailLabel) -contains $label) {
        return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra @('FOUT: de stap faalde') -BootStart $start -BootEnd $now); Error = '' }
    }
    if ($label -eq $o.MissingExit) {
        return @{ State = 'Succeeded'; ExitCode = 0; Output = (New-RunText -Label $label -BootStart $start -BootEnd $now -NoExit); Error = '' }
    }
    $extra = [System.Collections.Generic.List[string]]::new()
    if ($o.Warnings.ContainsKey($label)) {
        foreach ($line in @($o.Warnings[$label])) { $extra.Add($line) }
    }
    if ($label -match '^windows-update, pass (?<n>[0-9]+)$') {
        $pass = [int] $Matches['n']
        $report = @($o.WuPasses)[[math]::Min($pass - 1, @($o.WuPasses).Count - 1)]
        if ($o.WuNoSentinel) { $extra.Add('geen sentinel') }
        else {
            # Update-Windows.ps1 schrijft voor het resultaat een regel per geinstalleerde update (GEINSTALLEERD <KB-nummer of -> | <titel>) en, bij meer dan 15, een regel met de rest.
            if ($report.ContainsKey('items')) {
                foreach ($item in @($report.items)) { $extra.Add('GEINSTALLEERD ' + $(if ($item.kb) { $item.kb } else { '-' }) + ' | ' + $item.title) }
            }
            if ($report.ContainsKey('more')) { $extra.Add('GEINSTALLEERD +' + $report.more + ' meer') }
            if ($report.ContainsKey('lines')) { foreach ($line in @($report.lines)) { $extra.Add($line) } }
            $extra.Add(('RISE-WU {"installed":' + $report.installed + ',"failed":' + $report.failed + ',"remaining":' + $report.remaining + ',"rebootRequired":' + ([string] $report.reboot).ToLowerInvariant() + '}'))
            # Update-Windows.ps1 schrijft zelf ook EXIT=<code> achter de resultaatregel; het omhulsel zet er zijn eigen regels achter.
            $extra.Add('EXIT=0')
        }
    }
    elseif ($label -in 'remove-build-account', 'diagnose-remove-build-account') {
        # Wat de echte stap op de bouw-VM meldt: het account van Azure is het ingebouwde beheerdersaccount (RID 500, gemeten in run 3).
        switch ($o.Account) {
            'builtin' {
                $extra.Add('Het bouwaccount is het ingebouwde beheerdersaccount (RID 500) en blijft staan: het is niet te verwijderen en Azure zet bij elke nieuwe VM uit het image een beheerdersaccount met de naam en het wachtwoord van die VM.')
                $extra.Add('RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":0,"folders":0}')
            }
            'removed' { $extra.Add('RISE-ACCOUNT {"present":true,"builtin":false,"rid":1001,"removed":true,"profilesRemoved":2,"foldersRemoved":1}') }
            'absent' { $extra.Add('RISE-ACCOUNT {"present":false,"builtin":false,"rid":null,"removed":false,"profilesRemoved":0,"foldersRemoved":0}') }
            default { }
        }
    }
    elseif ($label -match '^sysprep-diagnose-(?<n>[1-6])(, na (?<after>[a-z0-9-]+))?$') {
        # Een diagnose-deel van Prepare-Capture.ps1 (-Phase Diagnose -Part N): alleen lezen, gewone regels.
        for ($i = 1; $i -le [int] $o.DiagnoseLines; $i++) { $extra.Add("diagnose deel $($Matches['n']) regel $i") }
        foreach ($line in @($o.DiagnoseExtra)) { $extra.Add([string] $line) }
    }
    elseif ($label -match '^sysprep-lab-(?<slug>[a-z0-9-]+)$') {
        # Een proef van het sysprep-lab (-Phase Capture -Lab -Strategy X -WeggegooideVm -Apply): de uitslag per strategie staat in Lab.
        $strategy = switch ($Matches['slug']) {
            'account' { 'Account' }
            'account-xaml' { 'AccountXaml' }
            'system' { 'System' }
            'task-s4u' { 'TaskS4U' }
            'start-process' { 'StartProcess' }
            'task-builtin-admin' { 'TaskBuiltinAdmin' }
            'start-process-builtin-admin' { 'StartProcessBuiltinAdmin' }
            default { 'Onbekend' }
        }
        for ($i = 1; $i -le [int] $o.LabLines; $i++) { $extra.Add("proef $strategy regel $i") }
        $labMode = 'timeout'
        if ($o.Lab.ContainsKey($strategy)) { $labMode = [string] $o.Lab[$strategy] }
        $tailFields = ',"strategy":"' + $strategy + '","lab":true}'
        switch ($labMode) {
            'ok' { $extra.Add('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"' + $tailFields) }
            'ok-zonder-strategie' { $extra.Add('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}') }
            'ok-andere-strategie' { $extra.Add('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"Anders","lab":true}') }
            'silent' { $extra.Add('proef gedaan') }
            'timeout' {
                $failed = @($extra) + @('SYSPREP: na 480 seconden is ImageState niet bereikt', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-timeout"' + $tailFields))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'failed' {
                $failed = @($extra) + @('SYSPREP: de taak is geeindigd zonder ImageState', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-failed"' + $tailFields))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'notstarted' {
                $failed = @($extra) + @('SYSPREP: sysprep is niet gestart: na 60 seconden staat de taak op Queued (resultaat 0x0) zonder sysprep-proces en zonder setupact.log of setuperr.log', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-not-started"' + $tailFields))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'nosentinel-fail' {
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra @($extra) -BootStart $start -BootEnd $now); Error = '' }
            }
        }
    }
    elseif ($label -in 'prepare-capture-mark', 'diagnose-prepare-capture-mark') {
        # Wat de echte fase Mark van Prepare-Capture.ps1 meldt: RISE-MARK {"ok":true,"marked":true}; bij een mislukking de reden en afsluitcode 1.
        for ($i = 1; $i -le [int] $o.MarkLines; $i++) { $extra.Add("markering regel $i") }
        switch ($o.Mark) {
            'fail' {
                $failed = @($extra) + @('FOUT: de controle state-not-empty faalde', 'RISE-MARK {"ok":false,"reason":"state-not-empty"}')
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'plan' { $extra.Add('RISE-MARK {"ok":true,"plan":true}') }
            'silent' { $extra.Add('markering gedaan') }
            default { $extra.Add('RISE-MARK {"ok":true,"marked":true}') }
        }
    }
    elseif ($label -in 'prepare-capture', 'diagnose-prepare-capture') {
        for ($i = 1; $i -le [int] $o.CaptureLines; $i++) { $extra.Add("sysprep regel $i") }
        foreach ($line in @($o.CaptureExtra)) { $extra.Add([string] $line) }
        # De strategie die het script in RISE-CAPTURE meldt (de gebruikte strategie): standaard die van de gewone Capture. Leeg: een script dat geen strategie meldt.
        $strategyField = ''
        if ([string] $o.ReportedStrategy -ne '') { $strategyField = ',"strategy":"' + [string] $o.ReportedStrategy + '"' }
        switch ($o.Capture) {
            'ok' { $extra.Add('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"' + $strategyField + '}') }
            'notok' { $extra.Add('RISE-CAPTURE {"ok":false,"state":"IMAGE_STATE_COMPLETE"' + $strategyField + '}') }
            'wrongstate' { $extra.Add('RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_COMPLETE"' + $strategyField + '}') }
            # Zoals het echte script bij een sysprep dat niet klaar komt: de reden in de resultaatregel en afsluitcode 1.
            'timeout' {
                $failed = @($extra) + @('SYSPREP: na 480 seconden is ImageState niet bereikt', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-timeout"' + $strategyField + '}'))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'sysprepfailed' {
                $failed = @($extra) + @('SYSPREP: de taak is geeindigd zonder ImageState', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-failed"' + $strategyField + '}'))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            # Zoals het echte script als de taak op Queued blijft: sysprep-not-started na de grens van 60 seconden.
            'notstarted' {
                $failed = @($extra) + @('SYSPREP: sysprep is niet gestart: na 60 seconden staat de taak op Queued (resultaat 0x0) zonder sysprep-proces en zonder setupact.log of setuperr.log', ('RISE-CAPTURE {"ok":false,"reason":"sysprep-not-started"' + $strategyField + '}'))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            # De strategie StartProcess: LogonUser of CreateProcessAsUser faalde (het proces is niet gestart), of de native hulpklasse is niet te compileren (een controle, er is niets gewijzigd).
            'processstartfailed' {
                $failed = @($extra) + @('FOUT: het proces als rise-sysprep starten (LogonUser en CreateProcessAsUser) mislukte, de volledige tekst:', ('RISE-CAPTURE {"ok":false,"reason":"process-start-failed"' + $strategyField + '}'))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'nativefailed' {
                $failed = @($extra) + @('CONTROLE native-hulpklasse: FOUT native-compile-failed (zie NATIVEFOUT)', ('RISE-CAPTURE {"ok":false,"reason":"native-compile-failed"' + $strategyField + '}'))
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            'markerMissing' {
                $failed = @($extra) + @('RISE-CAPTURE {"ok":false,"reason":"build-marker-missing"' + $strategyField + '}')
                return @{ State = 'Failed'; ExitCode = 1; Output = (New-RunText -Label $label -Code 1 -Extra $failed -BootStart $start -BootEnd $now); Error = '' }
            }
            default { $extra.Add('sysprep gestart') }
        }
        if ($o.AddExtensionAfterCapture) { $vm.Extensions.Add($o.AddExtensionAfterCapture) }
    }
    elseif ($label -match '^mappen van extensies') {
        $left = @($o.FoldersLeft)[[math]::Min($vm.FolderChecks, @($o.FoldersLeft).Count - 1)]
        $vm.FolderChecks++
        $extra.Add("RISE-FOLDERS {""left"":$left}")
    }
    $vm.Executed.Add($label)
    return @{ State = 'Succeeded'; ExitCode = 0; Output = (New-RunText -Label $label -Extra @($extra) -BootStart $start -BootEnd $now); Error = '' }
}

function New-VmFake {
    param([hashtable] $Options = @{})

    $defaults = @{
        WuPasses = @(@{ installed = 3; failed = 0; remaining = 0; reboot = $true }, @{ installed = 0; failed = 0; remaining = 0; reboot = $false })
        WuNoSentinel = $false
        AgentNotReadyAfterRestart = 1
        ForeignExtensions = @('AzurePolicyforWindows')
        Reappear = 0
        AddExtensionAfterCapture = ''
        Warnings = @{}
        FoldersLeft = @(0)
        Capture = 'ok'
        # De strategie die de nep-Capture in RISE-CAPTURE meldt (standaard die van de gewone Capture); leeg: een script dat geen strategie meldt.
        ReportedStrategy = 'StartProcess'
        Mark = 'ok'
        MarkLines = 0
        # Het sysprep-lab: het aantal regels per diagnose-deel en per proef, extra regels in een diagnose-deel, en de uitslag per strategie
        # (ok, timeout, failed, silent, nosentinel-fail, ok-zonder-strategie, ok-andere-strategie); een strategie die er niet staat, geeft timeout.
        DiagnoseLines = 3
        DiagnoseExtra = @()
        LabLines = 2
        Lab = @{}
        Account = 'builtin'
        CaptureLines = 0
        CaptureExtra = @()
        FailLabel = ''
        InterruptLabel = ''
        MissingExit = ''
        UnplannedRestartBefore = ''
        RestartKeepsBoot = $false
        RestartFailsAfter = ''
        RestartKeepsBootAfter = ''
        NeverTerminal = ''
        CreateFails = ''
        SecurityType = ''
        VersionFails = ''
        VersionPolls = 2
        # De versies die er al in de galleries staan (sig image-version list): het volgende nummer volgt eruit.
        ExistingVersions = @('2026.12.1', '2026.11.4')
        ReplicationNotReported = $false
        VersionCreateFails = ''
        Generation = 'V2'
        DeallocatePolls = 1
        PowerStateAfterCapture = 'PowerState/running'
        DeleteVmFails = $false
        GroupDeleteStays = $false
        ValidateFails = ''
        RegionExtraPolls = @{}
        # Resources die al in de vaste bouwgroep staan (@{ type; name }); StuckDeletes: zoveel verwijderingen van een NIC of VNet mislukken eerst.
        Leftovers = @()
        StuckDeletes = 0
    }
    foreach ($key in $Options.Keys) { $defaults[$key] = $Options[$key] }
    $script:Vm = [pscustomobject]@{
        Options = $defaults
        Leftovers = [System.Collections.Generic.List[object]]::new()
        StuckDeletesLeft = [int] $defaults.StuckDeletes
        Boot = 1
        AgentNotReady = 0
        PowerState = 'PowerState/running'
        Generalized = $false
        Exists = $false
        Extensions = [System.Collections.Generic.List[string]]::new()
        ListCallsSinceDelete = 0
        PendingReappear = [System.Collections.Generic.List[string]]::new()
        ReappearLeft = [int] $defaults.Reappear
        RunCommands = @{}
        Executed = [System.Collections.Generic.List[string]]::new()
        RunCreates = 0
        RunDeletes = 0
        Restarts = 0
        FolderChecks = 0
        DeallocateCalls = 0
        DeallocPolls = 0
        Versions = [ordered]@{}
        VersionArgs = [System.Collections.Generic.List[object]]::new()
        Passwords = [System.Collections.Generic.List[string]]::new()
        Deployments = [System.Collections.Generic.List[object]]::new()
        Groups = @{ 'rg-rise-gallery-primary' = $true; 'rg-rise-gallery-standby' = $true; 'rg-rise-aib-we' = $true; 'rg-rise-imagebuild-we' = $true }
        Order = [System.Collections.Generic.List[string]]::new()
        ScriptTexts = [System.Collections.Generic.List[string]]::new()
        ExtensionListTimes = [System.Collections.Generic.List[object]]::new()
    }
    foreach ($name in @($defaults.ForeignExtensions)) { $script:Vm.Extensions.Add($name) }
    foreach ($item in @($defaults.Leftovers)) { $script:Vm.Leftovers.Add($item) }
}

function Remove-FakeLeftover {
    param([string] $Type, [string] $Name)

    $vm = $script:Vm
    if ($Type -in 'Microsoft.Network/networkInterfaces', 'Microsoft.Network/virtualNetworks' -and $vm.StuckDeletesLeft -gt 0) {
        $vm.StuckDeletesLeft--
        return New-Answer -ExitCode 1 -Error 'ERROR: (InUseSubnetCannotBeDeleted) nog in gebruik'
    }
    foreach ($item in @($vm.Leftovers | Where-Object { $_.type -eq $Type -and $_.name -eq $Name })) { [void] $vm.Leftovers.Remove($item) }
    return $null
}

function Set-FakeAz {
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:CallArgs = [System.Collections.Generic.List[object]]::new()
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $words = @($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3)
        $command = if ($words.Count -ge 3 -and ($words[0] -in 'deployment', 'image', 'sig' -or ($words[0] -eq 'vm' -and $words[1] -in 'run-command', 'extension', 'image'))) { $words -join ' ' } else { ($words | Select-Object -First 2) -join ' ' }
        $script:Calls.Add($command)
        $script:CallArgs.Add(@($Arguments))
        $script:Vm.Order.Add($command)
        $answer = Invoke-FakeCommand -Command $command -Arguments @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function Get-ExtensionJson {
    param([switch] $InstanceView)

    $vm = $script:Vm
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $vm.Extensions) {
        if ($name -like 'Microsoft.CPlat.Core.*') {
            if ($InstanceView) { $items.Add([ordered]@{ name = $name; type = $name }) }
            else { $items.Add([ordered]@{ name = $name; publisher = 'Microsoft.CPlat.Core'; typePropertiesType = $name.Substring('Microsoft.CPlat.Core.'.Length) }) }
        }
        elseif ($InstanceView) { $items.Add([ordered]@{ name = $name; type = "Microsoft.Fake.$name" }) }
        else { $items.Add([ordered]@{ name = $name; publisher = 'Microsoft.Fake'; typePropertiesType = $name }) }
    }
    if ($InstanceView) { $items.Add([ordered]@{ name = 'RunCommandWindows'; type = 'Microsoft.CPlat.Core.RunCommandWindows' }) }
    else { $items.Add([ordered]@{ name = 'RunCommandWindows'; publisher = 'Microsoft.CPlat.Core'; typePropertiesType = 'RunCommandWindows' }) }
    return (ConvertTo-Json -InputObject @($items) -Depth 4 -Compress)
}

# De staat van een regio van een nep-versie: Completed zodra de versie klaar is, plus de extra polls die de regio nodig heeft (RegionExtraPolls).
function Get-FakeRegionState {
    param([object] $Record, [string] $Region)

    $extra = 0
    $lower = $Region.ToLowerInvariant()
    $table = $script:Vm.Options.RegionExtraPolls
    if ($table.ContainsKey($lower)) { $extra = [int] $table[$lower] }
    if ($Record.Polls -ge ($Record.Needed + $extra)) { return 'Completed' }
    return 'Replicating'
}

function Invoke-FakeCommand {
    param([string] $Command, [object[]] $Arguments)

    $vm = $script:Vm
    $o = $vm.Options
    switch ($Command) {
        'provider show' { return New-Answer -Json 'Registered' }
        'group list' { return New-Answer -Json '[]' }
        'lock list' { return New-Answer -Json '[{"name":"slot","level":"CanNotDelete"}]' }
        'monitor activity-log' { return New-Answer -Json '[]' }
        'resource list' {
            if ((Get-OptionValue -Arguments $Arguments -Name '--resource-group') -ne 'rg-rise-imagebuild-we') { return New-Answer -Json '[]' }
            return New-Answer -Json (ConvertTo-Json -InputObject @($vm.Leftovers) -Depth 3 -Compress)
        }
        'disk delete' { return Remove-FakeLeftover -Type 'Microsoft.Compute/disks' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'network nic' { return Remove-FakeLeftover -Type 'Microsoft.Network/networkInterfaces' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'network vnet' { return Remove-FakeLeftover -Type 'Microsoft.Network/virtualNetworks' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'network nat' { return Remove-FakeLeftover -Type 'Microsoft.Network/natGateways' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'network public-ip' { return Remove-FakeLeftover -Type 'Microsoft.Network/publicIPAddresses' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'network nsg' { return Remove-FakeLeftover -Type 'Microsoft.Network/networkSecurityGroups' -Name (Get-OptionValue -Arguments $Arguments -Name '--name') }
        'image builder list' { return New-Answer -Json '[]' }
        'group exists' {
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            return New-Answer -Json $(if ($vm.Groups.ContainsKey($name) -and $vm.Groups[$name]) { 'true' } else { 'false' })
        }
        'group create' { $vm.Groups[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $true; return $null }
        'group delete' {
            if ($o.GroupDeleteStays) { return $null }
            $vm.Groups[(Get-OptionValue -Arguments $Arguments -Name '--name')] = $false
            return $null
        }
        'group show' {
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            if (-not ($vm.Groups.ContainsKey($name) -and $vm.Groups[$name])) { return New-Answer -ExitCode 3 -Error "ERROR: (ResourceGroupNotFound) Resource group '$name' could not be found." }
            # Met $script:, want de build heeft zelf ook een $runGroup (in de vaste bouwgroep is dat een andere naam).
            $tags = if ($name -eq $script:runGroup) { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-run' = '1234567890'; 'rise-created-utc' = '2026-12-22T08:00:00Z'; 'delete-after' = '2026-12-22T16:00:00Z' } }
            elseif ($name -eq 'rg-rise-aib-we') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise' } }
            elseif ($name -eq 'rg-rise-imagebuild-we') { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'image-build' } }
            else { [ordered]@{ 'rise-owner' = 'rise'; workload = 'rise'; 'rise-purpose' = 'gallery' } }
            return New-Answer -Json (([ordered]@{ name = $name; managedBy = $null; tags = $tags }) | ConvertTo-Json -Depth 5 -Compress)
        }
        'deployment group validate' {
            if ($o.ValidateFails -and (Get-OptionValue -Arguments $Arguments -Name '--name') -eq $o.ValidateFails) {
                return New-Answer -ExitCode 1 -Error 'ERROR: {"code": "InvalidTemplateDeployment", "details": [{"code": "InvalidTemplate", "message": "Deployment template validation failed: Could not find member osDiskSizeGb."}]}'
            }
            return $null
        }
        'deployment group create' {
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--parameters')).TrimStart('@')
            $parameters = (Get-Content -LiteralPath $file -Raw | ConvertFrom-Json).parameters
            $vm.Deployments.Add([pscustomobject]@{ Name = (Get-OptionValue -Arguments $Arguments -Name '--name'); Parameters = $parameters; Group = (Get-OptionValue -Arguments $Arguments -Name '--resource-group') })
            if ($parameters.PSObject.Properties['adminPassword']) {
                $vm.Passwords.Add([string] $parameters.adminPassword.value)
                $vm.Exists = $true
            }
            return $null
        }
        'vm image show' { return New-Answer -Json (([ordered]@{ name = '26200.7462.251207'; generation = $o.Generation }) | ConvertTo-Json -Compress) }
        'vm get-instance-view' {
            $query = [string] (Get-OptionValue -Arguments $Arguments -Name '--query')
            if ($query -match 'vmAgent') {
                if ($vm.AgentNotReady -gt 0) { $vm.AgentNotReady--; return New-Answer -Json 'Not Ready' }
                return New-Answer -Json 'Ready'
            }
            if ($query -match 'securityProfile') {
                if ($o.SecurityType -eq 'ERROR') { return New-Answer -ExitCode 1 -Error 'ERROR: (BadRequest) niet te lezen' }
                return New-Answer -Json $o.SecurityType
            }
            if ($query -match 'instanceView\.extensions') { return New-Answer -Json (Get-ExtensionJson -InstanceView) }
            if ($query -match 'PowerState') {
                if ($vm.PowerState -eq 'PowerState/deallocating') {
                    $vm.DeallocPolls++
                    if ($vm.DeallocPolls -ge [int] $o.DeallocatePolls) { $vm.PowerState = 'PowerState/deallocated' }
                }
                return New-Answer -Json $vm.PowerState
            }
            return New-Answer -Json '{}'
        }
        'vm extension list' {
            $vm.ExtensionListTimes.Add($script:Now)
            if ($vm.PendingReappear.Count -gt 0) {
                $vm.ListCallsSinceDelete++
                if ($vm.ListCallsSinceDelete -ge 3 -and $vm.ReappearLeft -gt 0) {
                    foreach ($name in $vm.PendingReappear) { $vm.Extensions.Add($name) }
                    $vm.PendingReappear.Clear()
                    $vm.ReappearLeft--
                    $vm.ListCallsSinceDelete = 0
                }
            }
            return New-Answer -Json (Get-ExtensionJson)
        }
        'vm extension delete' {
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            [void] $vm.Extensions.Remove($name)
            if ($vm.ReappearLeft -gt 0) { $vm.PendingReappear.Add($name); $vm.ListCallsSinceDelete = 0 }
            return $null
        }
        'vm restart' {
            # RestartFailsAfter: een herstart mislukt zodra het script met dit label is uitgevoerd (de herstart na de laatste bouwstap);
            # RestartKeepsBootAfter: de herstart verandert dan de boottijd niet.
            if ($o.RestartFailsAfter -and $vm.Executed -contains $o.RestartFailsAfter) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM kon niet worden herstart' }
            $vm.Restarts++
            $keepsBoot = $o.RestartKeepsBoot -or ($o.RestartKeepsBootAfter -and $vm.Executed -contains $o.RestartKeepsBootAfter)
            if (-not $keepsBoot) { $vm.Boot++ }
            $vm.AgentNotReady = [int] $o.AgentNotReadyAfterRestart
            return $null
        }
        'vm run-command create' {
            $vm.RunCreates++
            $name = Get-OptionValue -Arguments $Arguments -Name '--name'
            $file = ([string] (Get-OptionValue -Arguments $Arguments -Name '--script')).TrimStart('@')
            $text = Get-Content -LiteralPath $file -Raw
            $vm.ScriptTexts.Add($text)
            $label = [regex]::Match($text, 'RISE-STEP \{"name":"(?<l>[^"]+)"').Groups['l'].Value
            if ($label -eq $o.CreateFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM-agent antwoordt niet' }
            if (@($vm.RunCommands.Keys).Count -ge 25) { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) hoogstens 25 Run Commands per VM' }
            if ($label -eq $o.UnplannedRestartBefore) { $vm.Boot++ }
            $vm.RunCommands[$name] = [pscustomobject]@{ Name = $name; Label = $label; Polls = 0; BootAtStart = (Get-BootText -Number $vm.Boot); Arguments = @($Arguments); Text = $text }
            if ($label -in 'prepare-capture', 'diagnose-prepare-capture') { $vm.PowerState = $o.PowerStateAfterCapture }
            return $null
        }
        'vm run-command show' {
            # Zoals de echte opdracht: --expand bestaat niet, en zonder --instance-view geeft az geen instance view terug.
            if ($Arguments -contains '--expand') { return New-Answer -ExitCode 2 -Error 'az: error: unrecognized arguments: --expand instanceView' }
            $record = $vm.RunCommands[(Get-OptionValue -Arguments $Arguments -Name '--name')]
            if ($null -eq $record) { return New-Answer -ExitCode 3 -Error 'ERROR: (ResourceNotFound) niet gevonden' }
            if (-not ($Arguments -contains '--instance-view')) { return New-Answer -Json '{"provisioningState":"Succeeded"}' }
            $record.Polls++
            if ($record.Label -eq $o.NeverTerminal -or $record.Polls -lt 2) {
                return New-Answer -Json '{"provisioningState":"Succeeded","instanceView":{"executionState":"Running"}}'
            }
            $result = Get-FakeRunResult -Record $record
            if ($record.Label -eq $o.InterruptLabel) { $vm.Boot++; $vm.AgentNotReady = 1 }
            $view = [ordered]@{ executionState = $result.State; exitCode = $result.ExitCode; output = $result.Output; error = $result.Error }
            return New-Answer -Json (([ordered]@{ provisioningState = 'Succeeded'; instanceView = $view }) | ConvertTo-Json -Depth 5 -Compress)
        }
        'vm run-command delete' {
            $vm.RunDeletes++
            [void] $vm.RunCommands.Remove((Get-OptionValue -Arguments $Arguments -Name '--name'))
            return $null
        }
        'vm deallocate' {
            $vm.DeallocateCalls++
            $vm.PowerState = 'PowerState/deallocating'
            return $null
        }
        'vm generalize' {
            if ($vm.PowerState -ne 'PowerState/deallocated') { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) de VM is niet gedeallokeerd' }
            $vm.Generalized = $true
            return $null
        }
        'vm delete' {
            if ($o.DeleteVmFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (Conflict) de VM is bezig' }
            $vm.Exists = $false
            return Remove-FakeLeftover -Type 'Microsoft.Compute/virtualMachines' -Name (Get-OptionValue -Arguments $Arguments -Name '--name')
        }
        'vm list' { return New-Answer -Json $(if ($vm.Exists) { '["vm-risebuild"]' } else { '[]' }) }
        'sig image-version list' { return New-Answer -Json (ConvertTo-Json -InputObject @($o.ExistingVersions) -Compress) }
        'rest get' {
            # De lezing van de definitie voor de uitrol (az rest, GET): een definitie met alleen SecurityType, zoals gallery.bicep haar maakt.
            $url = [string] (Get-OptionValue -Arguments $Arguments -Name '--url')
            $definitionName = ($url -split '/images/')[1] -replace '\?.*$', ''
            return New-Answer -Json ('{"name":"' + $definitionName + '","properties":{"features":[{"name":"SecurityType","value":"TrustedLaunchSupported"}]}}')
        }
        'sig image-version create' {
            $gallery = Get-OptionValue -Arguments $Arguments -Name '--gallery-name'
            $vm.VersionArgs.Add(@($Arguments))
            if ($gallery -eq $o.VersionCreateFails) { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) de versie kan niet worden gemaakt' }
            $fromVm = $Arguments -contains '--virtual-machine'
            $fromVersion = $Arguments -contains '--image-version'
            if ($fromVm -and -not $vm.Generalized) { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) de VM is niet gegeneraliseerd' }
            $regions = @()
            $at = [array]::IndexOf($Arguments, '--target-regions')
            for ($i = $at + 1; $i -lt $Arguments.Count -and $Arguments[$i] -notlike '--*'; $i++) { $regions += [string] $Arguments[$i] }
            if ($fromVersion) {
                $first = @($vm.Versions.Values)[0]
                if ($null -eq $first) { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) de bronversie bestaat niet' }
                # Learn: de regio of de replica van de bronversie en de doelregio moeten dezelfde zijn.
                $sourceRegions = @($first.Regions | ForEach-Object { ([string] $_ -split '=')[0].ToLowerInvariant() })
                $needed = @([string] (Get-OptionValue -Arguments $Arguments -Name '--location')) + @($regions | ForEach-Object { ([string] $_ -split '=')[0] })
                foreach ($region in $needed) {
                    if ($sourceRegions -notcontains $region.ToLowerInvariant()) { return New-Answer -ExitCode 1 -Error "ERROR: (InvalidParameter) de bronversie heeft geen replica in de regio $region" }
                }
                foreach ($region in $sourceRegions) {
                    if ((Get-FakeRegionState -Record $first -Region $region) -ne 'Completed') { return New-Answer -ExitCode 1 -Error 'ERROR: (OperationNotAllowed) de bronversie is nog niet klaar' }
                }
                if ((Get-OptionValue -Arguments $Arguments -Name '--replication-mode') -ne 'Full') { return New-Answer -ExitCode 1 -Error 'ERROR: (InvalidParameter) replication mode' }
            }
            $vm.Versions[$gallery] = [pscustomobject]@{ Gallery = $gallery; Polls = 0; Needed = [int] $o.VersionPolls; Regions = @($regions); Fails = ($gallery -eq $o.VersionFails) }
            return $null
        }
        'sig image-version show' {
            $gallery = Get-OptionValue -Arguments $Arguments -Name '--gallery-name'
            $record = $vm.Versions[$gallery]
            if ($null -eq $record) { return New-Answer -ExitCode 3 -Error 'ERROR: (ResourceNotFound) de versie bestaat niet' }
            $record.Polls++
            $done = $record.Polls -ge $record.Needed
            $state = if ($record.Fails -and $done) { 'Failed' } elseif ($done) { 'Succeeded' } else { 'Creating' }
            $summary = @($record.Regions | ForEach-Object {
                    $name = ([string] $_ -split '=')[0]
                    $display = switch ($name) { 'westeurope' { 'West Europe' } 'swedencentral' { 'Sweden Central' } default { $name } }
                    [ordered]@{ region = $display; state = $(if ($record.Fails -and $done) { 'Failed' } else { Get-FakeRegionState -Record $record -Region $name }); progress = 50 }
                })
            $allCompleted = @($summary | Where-Object { $_.state -ne 'Completed' }).Count -eq 0
            $document = [ordered]@{ provisioningState = $state }
            if (-not $o.ReplicationNotReported) {
                $document['replicationStatus'] = [ordered]@{ aggregatedState = $(if ($state -eq 'Failed') { 'Failed' } elseif ($state -eq 'Succeeded' -and $allCompleted) { 'Completed' } else { 'InProgress' }); summary = $summary }
            }
            return New-Answer -Json ($document | ConvertTo-Json -Depth 6 -Compress)
        }
        'sig image-version update' { return $null }
        default { return $null }
    }
}

# --- Een kopie van de bouwstenen, met de echte scripts voor de VM (image/build/vm, van de runtime-bijdrage) ---

$work = New-TestWorkspace
$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$previousSummary = $env:GITHUB_STEP_SUMMARY
$previousTemp = $env:TEMP
$previousTmp = $env:TMP
$env:AZURE_SUBSCRIPTION_ID = $subscription
$env:GITHUB_STEP_SUMMARY = ''
# Een eigen tijdelijke map voor deze run (ook voor de kindprocessen): het omhulsel schrijft elke stap naar rise-run.ps1 in de tijdelijke
# map. Op een gedeelde werkplek kunnen twee testruns tegelijk draaien; dan zou het kindproces van de ene run de stap van de andere draaien.
$privateTemp = Join-Path $work 'tmp'
New-Item -ItemType Directory -Path $privateTemp -Force | Out-Null
$env:TEMP = $privateTemp
$env:TMP = $privateTemp

# Kent het echte Prepare-Capture.ps1 van deze repository het sysprep-lab al (de fase Diagnose, -Part, -Lab, -Strategy, -WeggegooideVm en
# -SysprepTimeoutSeconds)? Zo niet, dan staan de problemen in RealLabProblems en krijgt de kopie in de proefopstelling de parameters (New-VmFixture).
$script:RealLabProblems = @(Get-PrepareCaptureContractProblem -ScriptText (Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1') -Raw) -SysprepTimeout -Lab -Strategy $script:SysprepLabStrategies)
$script:RealScriptHasLab = ($script:RealLabProblems.Count -eq 0)

function New-VmFixture {
    $repo = Join-Path $work 'repo'
    New-Item -ItemType Directory -Path (Join-Path $repo 'image') -Force | Out-Null
    foreach ($folder in 'bicep', 'build', 'config', 'packs', 'payload', 'policy', 'schemas', 'tools') {
        $source = Join-Path (Get-ImageRoot) $folder
        if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination (Join-Path $repo "image\$folder") -Recurse }
    }
    # Het echte Prepare-Capture.ps1 kent het sysprep-lab (de fase Diagnose met -Part, -Lab, -Strategy, -WeggegooideVm en -SysprepTimeoutSeconds) pas
    # als de bijdrage van de runtime-eigenaar op main staat. Zolang dat niet zo is, krijgt de kopie in deze proefopstelling die parameters
    # erbij, zodat de logica van de pipeline toch getoetst wordt (de nep-VM voert het script nooit uit); de toets op het echte script slaat dan
    # zichtbaar over (zie 'Contract met de echte VM-scripts'). Past de nepuitbreiding niet meer op de parameterregel, dan mislukt de opstelling
    # met een duidelijke melding.
    if (-not $script:RealScriptHasLab) {
        $path = Join-Path $repo 'image\build\vm\Prepare-Capture.ps1'
        $text = Get-Content -LiteralPath $path -Raw
        $old = "[ValidateSet('Capture', 'Mark')] [string] `$Phase = 'Capture',"
        if (-not $text.Contains($old)) {
            throw 'De proefopstelling kan Prepare-Capture.ps1 niet uitbreiden met de parameters van het sysprep-lab: de regel met -Phase is anders dan verwacht. Pas de nepuitbreiding in Test-BuildVm.ps1 (New-VmFixture) aan, of laat het script de parameters zelf hebben.'
        }
        $new = "[ValidateSet('Capture', 'Mark', 'Diagnose')] [string] `$Phase = 'Capture', [ValidateRange(1, 6)] [int] `$Part = 1, [switch] `$Lab, [ValidateSet('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')] [string] `$Strategy = 'Account', [switch] `$WeggegooideVm, [ValidateRange(120, 3000)] [int] `$SysprepTimeoutSeconds = 1200,"
        [IO.File]::WriteAllText($path, $text.Replace($old, $new))
    }
    return $repo
}

# Een variant van een configuratie uit image/config (standaard rise-test.json) in de kopie, met een wijziging.
function Set-FixtureConfig {
    param([string] $Name, [scriptblock] $Change, [string] $Base = 'rise-test.json')

    $path = Join-Path $script:Repo "image\config\$Name.json"
    $config = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) "config\$Base") -Raw | ConvertFrom-Json
    & $Change $config
    [IO.File]::WriteAllText($path, ($config | ConvertTo-Json -Depth 10))
    return "image/config/$Name.json"
}

function New-VmContext {
    param([string] $Config = 'image/config/rise-test.json', [string] $Directory, [string] $BuildResourceGroup = '')

    $script:Now = $baseTime
    return New-ImageBuildContext -Config $Config -Repository 'tinodo/rise' -CommitSha $sha -Ref 'refs/heads/main' -RunId '1234567890' -RunAttempt 1 `
        -WorkDirectory (Join-Path $work $Directory) -RepositoryRoot $script:Repo -BuildResourceGroup $BuildResourceGroup `
        -Bicep { param($File, $Out) [IO.File]::WriteAllText($Out, '{}') } -GitHead { param($Root) $sha } -GitClean { param($Root) $true } `
        -Sleep { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) } -Clock { $script:Now = $script:Now.AddSeconds(1); $script:Now } `
        -ResolveHost { param($Name) [pscustomobject]@{ Outcome = 'resolved'; Detail = '' } }
}

function New-Session {
    param([int] $BuildMinutes = 150, [bool] $Diagnose = $false)

    $script:Now = $baseTime
    return New-VmBuildSession -ResourceGroup $runGroup -VmName 'vm-risebuild' -Location 'westeurope' -WorkDirectory (Join-Path $work 'session') `
        -BuildDeadlineUtc $baseTime.AddMinutes($BuildMinutes) -BuildTimeoutMinutes $BuildMinutes -Diagnose $Diagnose `
        -Sleep { param($Seconds) $script:Now = $script:Now.AddSeconds($Seconds) } -Clock { $script:Now = $script:Now.AddSeconds(1); $script:Now }
}

function Invoke-Capture {
    param([scriptblock] $Action)

    $lines = [System.Collections.Generic.List[string]]::new()
    $failure = ''
    try { & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) } } catch { $failure = $_.Exception.Message }
    return [pscustomobject]@{ Output = ($lines -join "`n"); Error = $failure }
}

function Assert-Failure {
    param([scriptblock] $Action, [string] $Pattern, [string] $Message)

    $captured = Invoke-Capture -Action $Action
    Assert-True ($captured.Error -ne '') "$Message (er kwam geen fout)"
    Assert-True ($captured.Error -match $Pattern) "$Message (fout '$($captured.Error)' past niet op '$Pattern')"
}

# Een hele run via Invoke-ImageBuildMain met de nep-az en de VM-simulator. Geeft de samenvatting, het log en de fout.
function Invoke-VmRun {
    param([Parameter(Mandatory)] [string] $Name, [hashtable] $Option = @{}, [string] $Config = 'image/config/rise-test.json', [ValidateSet('build', 'check')] [string] $Mode = 'build', [string] $BuildResourceGroup = '')

    $summaryFile = Join-Path $work "summary-$Name.md"
    $env:GITHUB_STEP_SUMMARY = $summaryFile
    Reset-AzSafeState
    New-VmFake -Options $Option
    Set-FakeAz
    $context = New-VmContext -Config $Config -Directory $Name -BuildResourceGroup $BuildResourceGroup
    $captured = Invoke-Capture -Action { Invoke-ImageBuildMain -Context $context -Mode $Mode }
    $summary = if (Test-Path -LiteralPath $summaryFile) { Get-Content -LiteralPath $summaryFile -Raw } else { '' }
    return [pscustomobject]@{ Summary = $summary; Output = $captured.Output; Error = $captured.Error; Directory = (Join-Path $work $Name) }
}

# De volgorde van wat er op de nep-VM gebeurde: het label van elke Run Command (op het moment dat hij werd gemaakt), RESTART voor elke
# poging tot een herstart, EXT-LIST en EXT-DELETE voor de extensies, DEALLOCATE en GENERALIZE.
function Get-FakeTimeline {
    $labels = [System.Collections.Generic.List[string]]::new()
    foreach ($text in $script:Vm.ScriptTexts) { $labels.Add([regex]::Match($text, 'RISE-STEP \{"name":"(?<l>[^"]+)"').Groups['l'].Value) }
    $timeline = [System.Collections.Generic.List[string]]::new()
    $created = 0
    foreach ($command in @($script:Vm.Order)) {
        switch ($command) {
            'vm run-command create' { $timeline.Add($labels[$created]); $created++ }
            'vm restart' { $timeline.Add('RESTART') }
            'vm extension list' { $timeline.Add('EXT-LIST') }
            'vm extension delete' { $timeline.Add('EXT-DELETE') }
            'vm deallocate' { $timeline.Add('DEALLOCATE') }
            'vm generalize' { $timeline.Add('GENERALIZE') }
        }
    }
    return @($timeline)
}

# --- Hulpmiddelen voor de tests van het sysprep-lab (buildVm.sysprepLab) ---

# Een variant van rise-test.json zoals de rooktest: zonder Windows Update, in de diagnosemodus, met een wachttijd voor sysprep en met het
# sysprep-lab (of, met -NoLab, alleen met de wachttijd).
function Set-LabConfig {
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [bool] $Control = $false,

        [string[]] $Strategy = @('AccountXaml', 'System'),

        [int] $LabMinutes = 8,

        [int] $SysprepMinutes = 8,

        [switch] $NoLab,

        # De strategie van de gewone Capture (buildVm.sysprepStrategy); leeg: geen sleutel, dus de standaard StartProcess.
        [string] $CaptureStrategy = ''
    )

    $script:LabOptions = @{ Control = $Control; Strategy = @($Strategy); LabMinutes = $LabMinutes; SysprepMinutes = $SysprepMinutes; NoLab = [bool] $NoLab; CaptureStrategy = $CaptureStrategy }
    return Set-FixtureConfig -Name $Name -Change {
        param($c)
        $o = $script:LabOptions
        $c.windowsUpdate = [pscustomobject]@{ enabled = $false }
        $c.buildVm | Add-Member -NotePropertyName 'continueAfterStepFailure' -NotePropertyValue $true
        $c.buildVm | Add-Member -NotePropertyName 'sysprepTimeoutMinutes' -NotePropertyValue ([int] $o.SysprepMinutes)
        if ($o.CaptureStrategy -ne '') {
            $c.buildVm | Add-Member -NotePropertyName 'sysprepStrategy' -NotePropertyValue ([string] $o.CaptureStrategy)
        }
        if (-not $o.NoLab) {
            $lab = [pscustomobject]@{ control = [bool] $o.Control; strategies = @($o.Strategy); timeoutMinutes = [int] $o.LabMinutes }
            $c.buildVm | Add-Member -NotePropertyName 'sysprepLab' -NotePropertyValue $lab
        }
    }
}

# De labels van het sysprep-lab in de volgorde van de run (de tijdlijn van de nep-VM), zonder wat de gewone keten deed.
function Get-LabTimeline {
    return @(Get-FakeTimeline | Where-Object { $_ -like '*sysprep-*' })
}

# De labels van de diagnose-delen Part: voor elk deel een File-stap en een PowerShell-stap, na een proef met het achtervoegsel ', na <naam>'.
function Get-DiagnoseLabel {
    param(
        [Parameter(Mandatory)]
        [int[]] $Part,

        [string] $After = ''
    )

    $suffix = ''
    if ($After -ne '') { $suffix = ", na $After" }
    $labels = [System.Collections.Generic.List[string]]::new()
    foreach ($number in $Part) {
        $labels.Add("file-sysprep-diagnose-$number$suffix")
        $labels.Add("sysprep-diagnose-$number$suffix")
    }
    return @($labels)
}

# De eigen tijdslimiet (--timeout-in-seconds) van de Run Command met dit label, de eerste die er was.
function Get-FakeRunTimeout {
    param([Parameter(Mandatory)] [string] $Label)

    $labels = @($script:Vm.ScriptTexts | ForEach-Object { [regex]::Match($_, 'RISE-STEP \{"name":"(?<l>[^"]+)"').Groups['l'].Value })
    $created = 0
    for ($i = 0; $i -lt $script:Calls.Count; $i++) {
        if ($script:Calls[$i] -ne 'vm run-command create') { continue }
        if ($labels[$created] -eq $Label) { return [int] (Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--timeout-in-seconds') }
        $created++
    }
    throw "Er was geen Run Command met het label $Label."
}

# Een blok van de sectie Sysprep-diagnose in de samenvatting: de kop die met Title begint en de regels eronder zonder hun 4 spaties.
function Get-LabSection {
    param(
        [Parameter(Mandatory)]
        [string] $Summary,

        [Parameter(Mandatory)]
        [string] $Title
    )

    $lines = @($Summary -split "\r?\n")
    $heading = "#### $Title"
    $at = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].StartsWith($heading, [StringComparison]::Ordinal)) { $at = $i; break }
    }
    if ($at -lt 0) {
        return [pscustomobject]@{ Found = $false; Heading = ''; Lines = @() }
    }
    $found = [System.Collections.Generic.List[string]]::new()
    for ($i = $at + 2; $i -lt $lines.Count; $i++) {
        if (-not $lines[$i].StartsWith('    ')) { break }
        $found.Add($lines[$i].Substring(4))
    }
    return [pscustomobject]@{ Found = $true; Heading = [string] $lines[$at]; Lines = @($found) }
}

# De rijen van de tabel bovenaan de sectie Sysprep-diagnose: strategie, uitslag, seconden en reden.
function Get-LabRow {
    param([Parameter(Mandatory)] [string] $Summary)

    $rows = [System.Collections.Generic.List[object]]::new()
    $inTable = $false
    foreach ($line in @($Summary -split "\r?\n")) {
        if ($line -eq '| Strategie | Uitslag | Seconden | Reden |') { $inTable = $true; continue }
        if (-not $inTable -or $line -eq '|---|---|---|---|') { continue }
        if (-not $line.StartsWith('|')) { break }
        $cells = @($line.Trim('|').Split('|') | ForEach-Object { $_.Trim() })
        $rows.Add([pscustomobject]@{ Strategy = $cells[0]; Outcome = $cells[1]; Seconds = $cells[2]; Reason = $cells[3] })
    }
    return @($rows)
}

try {
    $script:Repo = New-VmFixture

    # --- De referentiebouw (rise-exam-reference.json) door de hele keten ---

    # Vooraan, zodat een fout snel zichtbaar is. De tests na de build staan uit: de nep-az kent geen test-VM's.
    Invoke-ImageTest -Name 'Referentiebouw (rise-exam-reference.json zonder tests na de build): de hele run met Windows Update, Office en NVMe slaagt met een versie in twee doelregio''s en zonder diagnosemodus; een mislukte stap stopt de build direct, zonder Prepare-Capture en zonder versie' -Action {
        $referencePath = Set-FixtureConfig -Name 'rise-reference-run' -Base 'rise-exam-reference.json' -Change { param($c) $c.postBuild.enabled = $false }
        $options = @{ ExistingVersions = @('2026.12.1', '2026.12.14'); RegionExtraPolls = @{ swedencentral = 3 } }
        $run = Invoke-VmRun -Name 'ref1' -Config $referencePath -Option $options
        Assert-Equal '' $run.Error "de run slaagt (fout: '$($run.Error)')"
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'
        $names = @($script:Vm.Deployments | ForEach-Object { $_.Name })
        Assert-Equal 2 $names.Count 'twee uitrollen: een gallery en de bouw-VM'
        $galleryDeployment = @($script:Vm.Deployments | Where-Object { $_.Name -eq 'rise-gallery-1-1234567890' })[0]
        $feature = @($galleryDeployment.Parameters.diskControllerFeatures.value)
        Assert-True ($feature.Count -eq 1 -and $feature[0].name -ceq 'DiskControllerTypes' -and $feature[0].value -ceq 'SCSI,NVMe' -and $feature[0].startsAtVersion -ceq '2026.12.15') 'de definitie krijgt NVMe met de startversie van de configuratie'
        Assert-True ($script:Vm.Executed -contains 'windows-update, pass 1') 'Windows Update draait'
        Assert-True (@($script:Vm.ScriptTexts | Where-Object { $_ -match 'Install-Packs\.ps1.* -Packs @\(.*rise-office' }).Count -ge 1) 'Office staat bij de pakketten die op de VM worden geinstalleerd'
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -like 'diagnose-*' }).Count -eq 0 -and $run.Summary -notmatch 'Diagnosemodus \(buildVm') 'zonder diagnosemodus'
        Assert-Equal 1 $script:Vm.DeallocateCalls 'de VM is een keer gedeallokeerd, voor de versie'
        Assert-Equal 1 @($script:Vm.VersionArgs).Count 'een aanroep om een versie te maken: er is geen tweede gallery om naar te kopieren'
        $creates = @($script:Vm.VersionArgs)[0]
        $regions = @()
        $at = [array]::IndexOf($creates, '--target-regions')
        for ($i = $at + 1; $i -lt $creates.Count -and $creates[$i] -notlike '--*'; $i++) { $regions += [string] $creates[$i] }
        Assert-Equal 'westeurope=3,swedencentral=1' ($regions -join ',') 'beide doelregio''s met hun aantal replica''s'
        Assert-True ($run.Summary -match 'Versie in rise_exam_primary \| 2026\.12\.15 \(Succeeded\)') 'de versie staat in de samenvatting, het nummer volgt uit de bestaande versies'
        Assert-True ($run.Summary -match '\| Schijfcontrollers van de definitie in rise_exam_primary \| SCSI en NVMe vanaf 2026\.12\.15 \(uit de configuratie\) \|') 'de samenvatting noemt de schijfcontrollers van de definitie'
        Assert-True ($run.Summary -match 'Windows Update: ' -and $run.Summary -match '\| Resultaat \| gelukt \|') 'de samenvatting noemt Windows Update en het resultaat'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output))) 'geen ID''s in de samenvatting en het log'

        $failed = Invoke-VmRun -Name 'ref2' -Config $referencePath -Option ($options + @{ FailLabel = @('install-packs') })
        Assert-True ($failed.Error -match 'Stap install-packs is mislukt: staat Failed, afsluitcode 1') "de fout is die van de stap (fout: '$($failed.Error)')"
        Assert-True ($script:Vm.Executed -notcontains 'file-install-payload-final') 'er draait geen stap meer na de fout'
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -like 'diagnose-*' -or $_ -like '*prepare-capture*' }).Count -eq 0) 'ook Prepare-Capture draait niet'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'sig image-version create' }).Count 'er is geen versie gemaakt'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'
        Assert-True ($failed.Summary -match '### Mislukte stappen' -and $failed.Summary -match '\| install-packs \| mislukt \| 1 \| +\|' -and $failed.Summary -notmatch 'Diagnosemodus \(buildVm') 'de samenvatting noemt de stap, zonder de notitie over de diagnosemodus'
    }

    # --- Het omhulsel van een script op de VM ---

    Invoke-ImageTest -Name 'Omhulsel: een script op de VM eindigt met RISE-BOOT, RISE-STEP en EXIT=<code>; exit, throw en gewoon einde geven de goede code (Windows PowerShell 5.1)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) { 'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host; return }
        $directory = Join-Path $work 'omhulsel'
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        $run = {
            param([string[]] $Line, [string] $Name)
            $file = Join-Path $directory "$Name.ps1"
            [IO.File]::WriteAllText($file, (ConvertTo-VmRunScript -Label 'proef, stap 1' -Line $Line), [Text.UTF8Encoding]::new($false))
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $out = @(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { $_.ToString() }) } finally { $ErrorActionPreference = $previous }
            [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
        }
        $ok = & $run @('Write-Output ''hallo''') 'ok'
        Assert-Equal 0 $ok.Code 'een gewoon einde geeft 0'
        Assert-Equal 'EXIT=0' $ok.Output[-1] 'de laatste regel is EXIT=0'
        Assert-True ($ok.Output -contains 'hallo') 'de uitvoer van de stap staat erin'
        Assert-True (@($ok.Output | Where-Object { $_ -match '^RISE-BOOT \{"start":"[^"]+","end":"[^"]+"\}$' }).Count -eq 1) 'de boottijd bij begin en einde'
        Assert-True ($ok.Output -contains 'RISE-STEP {"name":"proef, stap 1","exit":0}') 'het resultaat van de stap'
        $boot = @($ok.Output | Where-Object { $_ -like 'RISE-BOOT *' })[0] | ForEach-Object { ($_ -replace '^RISE-BOOT ', '') | ConvertFrom-Json }
        Assert-Equal $boot.start $boot.end 'de boottijd is gelijk: de VM is niet herstart'

        $exit = & $run @('Write-Output ''voor'' ', 'exit 7', 'Write-Output ''na''') 'exit'
        Assert-Equal 7 $exit.Code 'exit 7 in de stap geeft 7'
        Assert-Equal 'EXIT=7' $exit.Output[-1] 'en EXIT=7 als laatste regel'
        Assert-True (-not ($exit.Output -contains 'na')) 'na exit gebeurt niets meer in de stap, maar het omhulsel schrijft zijn regels wel'

        $thrown = & $run @('throw ''stap kapot''') 'throw'
        Assert-Equal 1 $thrown.Code 'een fout in de stap geeft 1'
        Assert-Equal 'EXIT=1' $thrown.Output[-1] 'en EXIT=1 als laatste regel'
        Assert-True (@($thrown.Output | Where-Object { $_ -like 'FOUT: *stap kapot*' }).Count -eq 1) 'de melding van de fout staat in de uitvoer'
        Assert-True (@($thrown.Output | Where-Object { $_ -match '^PLEK: rise-run\.ps1:1 throw ' }).Count -eq 1) 'de plek van de fout: bestand zonder map, regelnummer en de regel zelf'

        # Een fout diep in een aangeroepen script: de plek wijst naar de regel in dat script en de stapel noemt de functie, zonder mappen.
        $deepFile = Join-Path $directory 'callee-throw.ps1'
        $deepText = "function Fail-Here {`n    param(`$x)`n    throw ('kapot ' + `$x + ' " + [char] 233 + "')`n}`nFail-Here 1`n"
        [IO.File]::WriteAllText($deepFile, $deepText, [Text.UTF8Encoding]::new($true))
        $deep = & $run @("& '$deepFile'") 'deep'
        Assert-Equal 1 $deep.Code 'ook een fout in een aangeroepen script geeft 1'
        $place = @($deep.Output | Where-Object { $_ -like 'PLEK: *' })
        Assert-Equal 1 $place.Count 'precies een regel PLEK'
        Assert-True ($place[0] -match '^PLEK: callee-throw\.ps1:3 throw \(''kapot '' \+ \$x \+ '' \?''\)$') "de regel en het bestand van de fout, ASCII ('$($place[0])')"
        $stack = @($deep.Output | Where-Object { $_ -like 'STAPEL: *' })
        Assert-Equal 1 $stack.Count 'precies een regel STAPEL'
        Assert-True ($stack[0] -match 'at Fail-Here, callee-throw\.ps1: line 3 < at <ScriptBlock>, callee-throw\.ps1: line 5 < at <ScriptBlock>, rise-run\.ps1: line 1$') "de aanroepstapel, zonder mappen ('$($stack[0])')"
        foreach ($line in $place + $stack) {
            Assert-True ($line.Length -le 200 -and $line -cmatch '\A[\x20-\x7E]+\z' -and $line -notmatch '[A-Za-z]:\\') "de regel is ASCII, hoogstens 200 tekens en zonder pad: $line"
        }
        $long = & $run @("throw ('x' * 600)") 'long'
        Assert-True (@($long.Output | Where-Object { $_ -like 'PLEK: *' }).Count -eq 1 -and @($long.Output | Where-Object { $_.Length -gt 400 }).Count -eq 0) 'een lange fout geeft regels van hoogstens 400 tekens'

        $callee = Join-Path $directory 'callee.ps1'
        [IO.File]::WriteAllText($callee, "exit 5`r`n")
        $nested = & $run @("& '$callee'") 'nested'
        Assert-Equal 5 $nested.Code 'de afsluitcode van een script dat de stap aanroept, wordt de code van de stap'
        $silent = & $run @('Write-Output ''stil''') 'silent'
        Assert-Equal 0 $silent.Code 'een stap zonder exit geeft 0, ook als een eerdere stap 5 gaf (een eigen proces)'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path ([IO.Path]::GetTempPath()) 'rise-run.ps1'))) 'het tijdelijke script is opgeruimd'
    }

    Invoke-ImageTest -Name 'Omhulsel: een label of een regel die het omhulsel breekt wordt geweigerd; het script is ASCII' -Action {
        Assert-Throws { ConvertTo-VmRunScript -Label 'a"b' -Line @() } 'label' 'een aanhalingsteken in het label'
        Assert-Throws { ConvertTo-VmRunScript -Label '' -Line @() } 'label|Cannot|leeg' 'een leeg label'
        Assert-Throws { ConvertTo-VmRunScript -Label 'x' -Line @('Write-Output 1', '''@') } 'here-string' 'een regel die de here-string sluit'
        $text = ConvertTo-VmRunScript -Label 'install-payload' -Line @('$m = ''abc''', 'Write-Output $m')
        Assert-True ($text -notmatch '[^\x00-\x7F]') 'alleen ASCII'
        Assert-True ($text.EndsWith("EXIT=' + `$code)`nexit `$code`n")) 'het script eindigt met EXIT en exit'
        Assert-True ($text -notmatch "`r") 'regeleinden zijn LF'
        $lines = $text -split "`n"
        Assert-Equal 1 @($lines | Where-Object { $_ -eq '$body = @''' }).Count 'een here-string voor de stap'
        Assert-Equal 1 @($lines | Where-Object { $_ -eq '''@' }).Count 'die op een eigen regel sluit'
        $syntax = $null
        $tokens = $null
        [void] [System.Management.Automation.Language.Parser]::ParseInput($text, [ref] $tokens, [ref] $syntax)
        Assert-Equal 0 @($syntax).Count 'het omhulsel is geldige PowerShell'
    }

    Invoke-ImageTest -Name 'Omhulsel: een object, veel uitvoer, Write-Host door tekst en een exit laten niets verdwijnen; RISE-BOOT, RISE-STEP en EXIT=<code> staan er altijd als laatste regels, zonder lege regels (echt omhulsel in een kindproces van Windows PowerShell 5.1 met de uitvoer naar een bestand)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) { 'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host; return }
        $directory = Join-Path $work 'verlies'
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        # Windows PowerShell 5.1 houdt de uitvoer van een object vast voor de opmaak van een tabel, tot er ongeveer 300 milliseconden zijn
        # verstreken of de pijplijn eindigt. Stopt het script eerder met exit, dan verdwijnen de tabel en alle regels erna. Get-CimInstance
        # en Remove-Item van het omhulsel duren op een trage machine langer dan die 300 milliseconden (en spoelen de uitvoer dan toevallig
        # leeg), op een snelle VM niet. Deze nep-opdrachten zijn direct klaar, zodat het geval hier elke keer optreedt.
        $fast = @'
function Get-CimInstance { param([string] $ClassName) [pscustomobject]@{ LastBootUpTime = [datetime]::UtcNow } }
function Remove-Item { param([string] $LiteralPath, [switch] $Force, $ErrorAction) try { [IO.File]::Delete($LiteralPath) } catch { $null = $_ } }

'@
        # Het reproductiegeval van run 2 (stap shell): een script dat Write-Host schrijft, een object teruggeeft en met exit 0 eindigt.
        $inner = Join-Path $directory 'inner.ps1'
        [IO.File]::WriteAllText($inner, "Write-Host 'host line'`n[pscustomobject]@{ Path = 'C:\Program Files\RISE\Shell\RiseShell.exe'; Sha256 = ('a' * 64) }`nexit 0`n")
        $run = {
            param([string] $Name, [string[]] $Line, [switch] $WithoutConversion)
            $text = ConvertTo-VmRunScript -Label 'proef' -Line $Line
            if ($WithoutConversion) { $text = $text.Replace('    & $file | Write-RiseText', '    & $file') }
            $file = Join-Path $directory "$Name.ps1"
            [IO.File]::WriteAllText($file, ($fast + $text), [Text.UTF8Encoding]::new($false))
            $out = Join-Path $directory "$Name.out"
            $global:LASTEXITCODE = 0
            & $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $file *> $out
            [pscustomobject]@{ Code = [int] $global:LASTEXITCODE; Lines = @(Get-Content -LiteralPath $out) }
        }
        $check = {
            param($Result, [int] $Code, [string] $What)
            $lines = @($Result.Lines)
            Assert-Equal $Code $Result.Code "${What}: de afsluitcode van het proces"
            Assert-True ($lines.Count -ge 3) "${What}: er is uitvoer"
            Assert-Equal "EXIT=$Code" $lines[$lines.Count - 1] "${What}: EXIT= is de laatste regel"
            Assert-True ($lines[$lines.Count - 2] -like 'RISE-STEP *') "${What}: RISE-STEP staat ervoor"
            Assert-True ($lines[$lines.Count - 3] -like 'RISE-BOOT *') "${What}: RISE-BOOT staat daarvoor"
            Assert-Equal 0 @($lines | Where-Object { $_.Trim() -eq '' }).Count "${What}: geen lege regels"
            Assert-Equal 0 @($lines | Where-Object { $_ -cmatch '[^\x20-\x7E]' -or $_ -cmatch '\s$' }).Count "${What}: alleen ASCII en geen staartspaties"
        }

        $literal = & $run 'letterlijk' @("& '$inner'")
        & $check $literal 0 'het reproductiegeval (Write-Host, object, exit 0)'
        Assert-True ($literal.Lines -contains 'host line') 'de regel van Write-Host staat erin'
        Assert-Equal 1 @($literal.Lines | Where-Object { $_ -match '^Path\s+Sha256$' }).Count 'en de kop van de tabel van het object'
        Assert-Equal 1 @($literal.Lines | Where-Object { $_ -match '^C:\\Program Files\\RISE\\Shell\\RiseShell\.exe\s+a{64}$' }).Count 'en de rij'

        $object = & $run 'object' @("[pscustomobject]@{ Path = 'p'; Sha256 = ('a' * 64) }")
        & $check $object 0 'een stap die een object teruggeeft'
        Assert-Equal 1 @($object.Lines | Where-Object { $_ -match '^p\s+a{64}$' }).Count 'het object staat als tabel in de uitvoer'

        $shapes = & $run 'vormen' @('[pscustomobject]@{ a = 1 }', "'tekst'", '[pscustomobject]@{ b = 2 }')
        & $check $shapes 0 'objecten van verschillende vorm met tekst ertussen'
        $order = @($shapes.Lines | Where-Object { $_ -in 'a', 'tekst', 'b' })
        Assert-Equal 'a,tekst,b' ($order -join ',') 'elk object staat erin, in de volgorde van het schrijven'

        $many = & $run 'veel' @('1..400 | ForEach-Object { ''regel '' + $_ + '' '' + (''x'' * 60) }')
        & $check $many 0 'veel uitvoer'
        Assert-True ((($many.Lines -join "`n").Length) -gt 4096) 'meer dan 4 KB uitvoer'
        Assert-True ($many.Lines[0].StartsWith('regel 1 ')) 'de eerste regel staat erin'

        $mixed = & $run 'door-elkaar' @("Write-Host 'h1'", "'t1'", "Write-Host 'h2'", "'t2'")
        & $check $mixed 0 'Write-Host en tekst door elkaar'
        Assert-Equal 'h1,t1,h2,t2' (@($mixed.Lines | Where-Object { $_ -in 'h1', 't1', 'h2', 't2' }) -join ',') 'in de volgorde van het schrijven'

        $exit = & $run 'exit3' @("'voor'", '[pscustomobject]@{ a = 1 }', 'exit 3')
        & $check $exit 3 'exit 3 na een object'

        $clean = & $run 'schoon' @("''", "'   '", "'tekst met spaties   '", "('x' + [char] 0xE9)", "'laatste'")
        & $check $clean 0 'lege regels, staartspaties en een teken buiten ASCII'
        Assert-True ($clean.Lines -contains 'tekst met spaties') 'de staartspaties zijn weg'
        Assert-True ($clean.Lines -contains 'x?') 'een teken buiten ASCII is een vraagteken'

        # Alleen ter informatie: hoe het omhulsel van run 2 (zonder de omzetting naar tekst) hier uitpakt.
        $before = & $run 'zonder-omzetting' @("& '$inner'") -WithoutConversion
        $complete = ($before.Lines.Count -ge 3 -and $before.Lines[$before.Lines.Count - 1] -eq 'EXIT=0')
        ('METING: zonder Write-RiseText (het omhulsel van run 2), met snelle opdrachten: ' + $before.Lines.Count + ' regel(s) in het uitvoerbestand; EXIT= als laatste regel: ' + $complete) | Out-Host
    }

    Invoke-ImageTest -Name 'Download: de controlesom van een bestand voor de VM wordt gecontroleerd, een mismatch stopt de stap en een mislukte download wordt opnieuw geprobeerd (Windows PowerShell 5.1)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) { 'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host; return }
        $directory = Join-Path $work 'download'
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        $content = "Write-Output 'payload'`n"
        $good = Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($content))
        $uri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Install-Payload.ps1"
        $run = {
            param([string] $Sha, [string] $Mode, [string] $Name)
            $destination = Join-Path $directory "$Name.ps1"
            $shadow = @(
                '$script:Attempts = 0',
                'function Start-Sleep { param($Seconds) }',
                'function Invoke-WebRequest {',
                '    param([switch] $UseBasicParsing, $Uri, $OutFile)',
                '    $script:Attempts++',
                "    if ('$Mode' -eq 'fail') { throw 'netwerk weg' }",
                "    if ('$Mode' -eq 'flaky' -and `$script:Attempts -lt 3) { throw 'netwerk weg' }",
                "    [IO.File]::WriteAllText(`$OutFile, `"Write-Output 'payload'``n`")",
                '}') -join "`n"
            $script = $shadow + "`n" + (ConvertTo-VmRunScript -Label 'file-install-payload' -Line @(ConvertTo-VmDownloadLine -SourceUri $uri -Sha256 $Sha -Destination $destination)) + "`n"
            $file = Join-Path $directory "$Name.run.ps1"
            [IO.File]::WriteAllText($file, $script, [Text.UTF8Encoding]::new($false))
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $out = @(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { $_.ToString() }) } finally { $ErrorActionPreference = $previous }
            [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out; Destination = $destination }
        }
        $match = & $run $good 'ok' 'match'
        Assert-Equal 0 $match.Code "een bestand met de goede controlesom slaagt: $($match.Output -join ' | ')"
        Assert-True (Test-Path -LiteralPath $match.Destination) 'het bestand staat op de bestemming'
        $mismatch = & $run ('0' * 64) 'ok' 'mismatch'
        Assert-Equal 1 $mismatch.Code 'een andere controlesom stopt de stap'
        Assert-True (@($mismatch.Output | Where-Object { $_ -like 'FOUT: de SHA-256*' }).Count -eq 1) 'met de melding dat de controlesom niet klopt'
        Assert-True (-not (Test-Path -LiteralPath $mismatch.Destination)) 'en het bestand wordt weggehaald, zodat het niet wordt uitgevoerd'
        Assert-Equal 'EXIT=1' $mismatch.Output[-1] 'de laatste regel meldt de mislukking'
        $flaky = & $run $good 'flaky' 'flaky'
        Assert-Equal 0 $flaky.Code 'een download die twee keer mislukt en de derde keer lukt, slaagt'
        Assert-Equal 2 @($flaky.Output | Where-Object { $_ -like 'WAARSCHUWING: de download is mislukt*' }).Count 'met twee waarschuwingen'
        $down = & $run $good 'fail' 'down'
        Assert-Equal 1 $down.Code 'drie mislukte downloads stoppen de stap'
        Assert-True (@($down.Output | Where-Object { $_ -like 'FOUT: het bestand is niet gedownload*' }).Count -eq 1) 'met de melding dat het niet is gedownload'
        Assert-Throws { ConvertTo-VmDownloadLine -SourceUri 'https://example.com/x.ps1' -Sha256 $good -Destination 'C:\x.ps1' } 'raw\.githubusercontent' 'alleen raw.githubusercontent.com'
        Assert-Throws { ConvertTo-VmDownloadLine -SourceUri "https://raw.githubusercontent.com/tinodo/rise/main/x.ps1" -Sha256 $good -Destination 'C:\x.ps1' } 'commit-SHA' 'alleen op een volledige commit'
        Assert-Throws { ConvertTo-VmDownloadLine -SourceUri $uri -Sha256 'abc' -Destination 'C:\x.ps1' } 'controlesom' 'een controlesom van 64 tekens'
    }

    Invoke-ImageTest -Name 'Bouwaccount: de stap werkt op de SID: het ingebouwde account (RID 500) blijft staan en de stap slaagt, een ander account met een RID onder 1000 wordt geweigerd, een gewoon lokaal account (RID 1000 of hoger) gaat weg met zijn profielen en mappen, en blijft er iets staan, dan mislukt de stap (Windows PowerShell 5.1, met nep-cmdlets)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) { 'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host; return }
        $directory = Join-Path $work 'bouwaccount'
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        $step = New-BuildAccountRemovalStep
        Assert-Equal 'remove-build-account' $step['name'] 'de naam van de stap'
        Assert-True ($step['runAsSystem'] -eq $true) 'als SYSTEM'
        Assert-True (($step['inline'] -join "`n") -match "name = 'risebuilder'") 'de naam is de vaste naam van het beheerdersaccount van de bouw'
        $ownSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
        $template = @'
$global:Mode = '@@MODE@@'
$global:Sid = '@@SID@@'
$global:Gone = $false
$global:UsersDir = '@@USERS@@'
$env:SystemDrive = '@@ROOT@@'
$global:Profiles = @(@@PROFILES@@
    [pscustomobject]@{ SID = 'S-1-5-21-1111111111-2222222222-3333333333-1002'; LocalPath = '@@USERS@@\riseadmin' },
    [pscustomobject]@{ SID = 'S-1-5-21-1111111111-2222222222-3333333333-1003'; LocalPath = '@@USERS@@\risebuilder2' },
    [pscustomobject]@{ SID = 'S-1-5-18'; LocalPath = 'C:\Windows\system32\config\systemprofile' }
)
function Get-LocalUser {
    param($Name, $ErrorAction)
    if ($global:Mode -eq 'absent' -or $global:Gone) { return $null }
    return [pscustomobject]@{ Name = $Name; SID = [pscustomobject]@{ Value = $global:Sid } }
}
function Remove-LocalUser {
    param($SID)
    if ($global:Mode -eq 'removefails') { throw 'toegang geweigerd' }
    if ($global:Mode -ne 'stuck') { $global:Gone = $true }
    Write-Output ('NEP Remove-LocalUser ' + $SID.Value)
}
function Get-CimInstance {
    param($ClassName)
    if ($global:Mode -eq 'cimfails') { throw 'WMI is stuk' }
    if ($ClassName -eq 'Win32_UserProfile') { return @($global:Profiles) }
    return CimCmdlets\Get-CimInstance -ClassName $ClassName
}
function Remove-CimInstance {
    param($InputObject)
    Write-Output ('NEP Remove-CimInstance ' + $InputObject.LocalPath)
    if ($global:Mode -ne 'profilestuck') { $global:Profiles = @($global:Profiles | Where-Object { $_.LocalPath -ne $InputObject.LocalPath }) }
}
function Remove-Item {
    [CmdletBinding()]
    param([string] $LiteralPath, [switch] $Recurse, [switch] $Force)
    if ($global:Mode -eq 'folderstuck' -and $LiteralPath -like ($global:UsersDir + '*')) { return }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Recurse:$Recurse -Force:$Force
}
'@
        $run = {
            param([string] $Mode, [string] $Name, [string] $Sid = $ownSid, [string[]] $Folders = @(), [bool] $Leftovers = $true)
            $root = Join-Path $directory $Name
            $users = Join-Path $root 'Users'
            New-Item -ItemType Directory -Force -Path $users | Out-Null
            foreach ($folder in $Folders) {
                $path = Join-Path $users $folder
                New-Item -ItemType Directory -Force -Path $path | Out-Null
                [IO.File]::WriteAllText((Join-Path $path 'NTUSER.DAT'), 'x')
            }
            $profiles = ''
            if ($Leftovers) {
                $profiles = "`n    [pscustomobject]@{ SID = '$Sid'; LocalPath = '$users\risebuilder' },`n    [pscustomobject]@{ SID = 'S-1-5-21-1111111111-2222222222-3333333333-1099'; LocalPath = '$users\risebuilder.OLD' },"
            }
            $shadow = $template.Replace('@@MODE@@', $Mode).Replace('@@SID@@', $Sid).Replace('@@USERS@@', $users).Replace('@@ROOT@@', $root).Replace('@@PROFILES@@', $profiles)
            $script = $shadow + "`n" + (ConvertTo-VmRunScript -Label 'remove-build-account' -Line @($step['inline'])) + "`n"
            $file = Join-Path $directory "$Name.run.ps1"
            [IO.File]::WriteAllText($file, $script, [Text.UTF8Encoding]::new($false))
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $out = @(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $file 2>&1 | ForEach-Object { $_.ToString() }) } finally { $ErrorActionPreference = $previous }
            [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out; Users = $users }
        }
        $names = @('risebuilder', 'risebuilder.RISEBUILD', 'riseadmin', 'risebuilder2', 'rise-sysprep', 'Public')

        $present = & $run -Mode 'present' -Name 'present' -Folders $names
        Assert-Equal 0 $present.Code "het account is weg: $($present.Output -join ' | ')"
        Assert-Equal 1 @($present.Output | Where-Object { $_ -like 'NEP Remove-LocalUser *' }).Count 'een account verwijderd'
        Assert-True ($present.Output -contains "NEP Remove-LocalUser $ownSid") 'op de SID die de stap las, niet op de naam'
        $removedProfiles = @($present.Output | Where-Object { $_ -like 'NEP Remove-CimInstance *' })
        Assert-Equal 2 $removedProfiles.Count 'twee profielen: dat van de SID en dat met het achtervoegsel (een ander SID, dezelfde naam)'
        Assert-True (($removedProfiles -join ' ') -notmatch 'riseadmin|risebuilder2|systemprofile') 'niet riseadmin, niet risebuilder2 en niet dat van SYSTEM'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $present.Users 'risebuilder'))) 'de map van het account is weg'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $present.Users 'risebuilder.RISEBUILD'))) 'ook de map met een achtervoegsel'
        foreach ($kept in 'riseadmin', 'risebuilder2', 'rise-sysprep', 'Public') {
            Assert-True (Test-Path -LiteralPath (Join-Path $present.Users $kept)) "de map $kept blijft staan (ook rise-sysprep: de stap raakt het tijdelijke account van sysprep niet en struikelt er niet over)"
        }
        Assert-True ($present.Output -contains 'RISE-ACCOUNT {"present":true,"builtin":false,"rid":1001,"removed":true,"profilesRemoved":2,"foldersRemoved":2}') 'de resultaatregel, met het RID en zonder het ingebouwde account'
        Assert-Equal 'EXIT=0' $present.Output[-1] 'EXIT=0 als laatste regel'

        # Het ingebouwde beheerdersaccount (RID 500) onder de naam van de bouw: niet verwijderen en geen fout, geen waarschuwing. Ook geen
        # profiel en geen map: alleen lezen. Dit is wat Azure op de bouw-VM maakt (gemeten in run 3: de SID van risebuilder eindigde op -500).
        $builtinSid = 'S-1-5-21-1111111111-2222222222-3333333333-500'
        $builtin = & $run -Mode 'present' -Name 'builtin' -Sid $builtinSid -Folders $names
        Assert-Equal 0 $builtin.Code "het ingebouwde account (RID 500) laat de stap slagen: $($builtin.Output -join ' | ')"
        Assert-Equal 'EXIT=0' $builtin.Output[-1] 'met EXIT=0 als laatste regel'
        Assert-Equal 0 @($builtin.Output | Where-Object { $_ -like 'NEP *' }).Count 'er wordt niets verwijderd: geen account, geen profiel'
        foreach ($kept in $names) {
            Assert-True (Test-Path -LiteralPath (Join-Path $builtin.Users $kept)) "de map $kept blijft staan, ook die van het account zelf"
        }
        Assert-True ($builtin.Output -contains 'RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":2,"folders":2}') 'de resultaatregel zegt builtin, het RID en wat er stond (alleen gelezen)'
        $sentence = @($builtin.Output | Where-Object { $_ -like 'Het bouwaccount is het ingebouwde beheerdersaccount (RID 500) en blijft staan:*' })
        Assert-Equal 1 $sentence.Count 'een duidelijke regel in gewone taal'
        Assert-Equal 0 @($builtin.Output | Where-Object { $_ -match '^(WAARSCHUWING|FOUT)' }).Count 'geen waarschuwing en geen fout'
        $builtinAbsentFolders = & $run -Mode 'present' -Name 'builtin2' -Sid 'S-1-5-21-9-8-7-500' -Folders @('Public') -Leftovers $false
        Assert-Equal 0 $builtinAbsentFolders.Code 'RID 500 zonder profiel en zonder map slaagt ook'
        Assert-True ($builtinAbsentFolders.Output -contains 'RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":0,"folders":0}') 'met nul profielen en nul mappen'
        # De aantallen bij het ingebouwde account zijn alleen informatie: kunnen de profielen niet gelezen worden, dan slaagt de stap toch (-1).
        $builtinCim = & $run -Mode 'cimfails' -Name 'builtin3' -Sid $builtinSid -Folders @('risebuilder')
        Assert-Equal 0 $builtinCim.Code "WMI dat de profielen niet geeft, laat de stap bij RID 500 niet mislukken: $($builtinCim.Output -join ' | ')"
        Assert-True ($builtinCim.Output -contains 'RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":-1,"folders":1}') 'het aantal profielen is dan -1 (niet gelezen)'

        $absent = & $run -Mode 'absent' -Name 'absent' -Folders @('riseadmin', 'Public') -Leftovers $false
        Assert-Equal 0 $absent.Code "een account dat er niet is en geen profiel of map heeft, is geen fout: $($absent.Output -join ' | ')"
        Assert-Equal 0 @($absent.Output | Where-Object { $_ -like 'NEP *' }).Count 'er wordt niets verwijderd'
        Assert-True ($absent.Output -contains 'RISE-ACCOUNT {"present":false,"builtin":false,"rid":null,"removed":false,"profilesRemoved":0,"foldersRemoved":0}') 'de resultaatregel zegt dat er niets stond'

        $left = & $run -Mode 'absent' -Name 'left' -Folders @('risebuilder', 'Public')
        Assert-Equal 0 $left.Code "een account dat weg is maar zijn profiel en map nog heeft: de stap ruimt ze op ($($left.Output -join ' | '))"
        Assert-Equal 0 @($left.Output | Where-Object { $_ -like 'NEP Remove-LocalUser *' }).Count 'zonder account geen Remove-LocalUser'
        Assert-True ($left.Output -contains 'RISE-ACCOUNT {"present":false,"builtin":false,"rid":null,"removed":false,"profilesRemoved":2,"foldersRemoved":1}') "wel de profielen en de map ($($left.Output -join ' | '))"

        # Elk ander RID onder 1000 (en een SID die geen lokale SID is) wordt geweigerd, met het RID in de melding.
        $guard = 0
        $refusals = @(
            @{ Sid = 'S-1-5-21-1111111111-2222222222-3333333333-501'; Says = 'RID 501' },
            @{ Sid = 'S-1-5-21-1111111111-2222222222-3333333333-503'; Says = 'RID 503' },
            @{ Sid = 'S-1-5-21-1111111111-2222222222-3333333333-504'; Says = 'RID 504' },
            @{ Sid = 'S-1-5-21-1111111111-2222222222-3333333333-999'; Says = 'RID 999' },
            @{ Sid = 'S-1-5-32-544'; Says = 'een onbekend RID' },
            @{ Sid = 'S-1-12-1-1111111111-2222222222-3333333333-1001'; Says = 'een onbekend RID' },
            @{ Sid = ''; Says = 'een onbekend RID' })
        foreach ($case in $refusals) {
            $guard++
            $badSid = $case.Sid
            $refused = & $run -Mode 'present' -Name "sid$guard" -Sid $badSid -Folders @('risebuilder')
            Assert-Equal 1 $refused.Code "een account dat niet het ingebouwde account is en geen gewoon lokaal account ('$badSid') stopt de stap"
            $message = @($refused.Output | Where-Object { $_ -like 'FOUT: het bouwaccount is niet de ingebouwde beheerder (RID 500) en heeft *' })
            Assert-Equal 1 $message.Count "met de melding ('$badSid')"
            Assert-True ($message[0].Contains("en heeft $($case.Says)") -and $message[0].Contains('De stap verwijdert niets.')) "de melding noemt het RID en dat het niet de ingebouwde beheerder is ('$($message[0])')"
            Assert-Equal 0 @($refused.Output | Where-Object { $_ -like 'NEP *' }).Count "er wordt niets verwijderd ('$badSid')"
            Assert-True (Test-Path -LiteralPath (Join-Path $refused.Users 'risebuilder')) "ook geen map ('$badSid')"
            Assert-Equal 'EXIT=1' $refused.Output[-1] "en EXIT=1 ('$badSid')"
        }

        $stuck = & $run -Mode 'stuck' -Name 'stuck' -Folders @('risebuilder')
        Assert-Equal 1 $stuck.Code 'een account dat blijft staan laat de stap mislukken'
        Assert-True (@($stuck.Output | Where-Object { $_ -like 'FOUT: na het verwijderen staat er nog van het bouwaccount (RID 1001; niet de ingebouwde beheerder): account 1,*' }).Count -eq 1) 'met de melding: het RID en account 1'
        Assert-Equal 'EXIT=1' $stuck.Output[-1] 'en EXIT=1'

        $profileStuck = & $run -Mode 'profilestuck' -Name 'profilestuck' -Folders @('risebuilder')
        Assert-Equal 1 $profileStuck.Code 'een profiel dat blijft staan laat de stap mislukken: geen waarschuwing waarmee de build doorgaat'
        Assert-True (@($profileStuck.Output | Where-Object { $_ -like 'FOUT: na het verwijderen staat er nog van het bouwaccount (RID 1001; niet de ingebouwde beheerder): account 0, profielen 2,*' }).Count -eq 1) 'met de melding: profielen 2'

        $folderStuck = & $run -Mode 'folderstuck' -Name 'folderstuck' -Folders @('risebuilder', 'risebuilder.RISEBUILD')
        Assert-Equal 1 $folderStuck.Code 'een map die blijft staan laat de stap mislukken'
        Assert-True (@($folderStuck.Output | Where-Object { $_ -like 'FOUT: na het verwijderen staat er nog van het bouwaccount (RID 1001; niet de ingebouwde beheerder): account 0, profielen 0, mappen 2.' }).Count -eq 1) 'met de melding: mappen 2'

        $denied = & $run -Mode 'removefails' -Name 'denied' -Folders @('risebuilder')
        Assert-Equal 1 $denied.Code 'een weigering bij het verwijderen laat de stap mislukken'
        Assert-True (@($denied.Output | Where-Object { $_ -like 'FOUT: toegang geweigerd*' }).Count -eq 1) 'met de melding van de weigering'

        $cim = & $run -Mode 'cimfails' -Name 'cim' -Folders @('risebuilder')
        Assert-Equal 1 $cim.Code 'profielen die niet te lezen zijn laten de stap mislukken: zonder die controle zou er een profiel in het image kunnen blijven'
        Assert-True (@($cim.Output | Where-Object { $_ -like 'FOUT: WMI is stuk*' }).Count -eq 1) 'met de melding'
    }

    Invoke-ImageTest -Name 'Uitvoer: de laatste regels, de sentinelregels en de twee vormen van het antwoord van az' -Action {
        Assert-Equal 'a' (Get-VmSentinel -Output "x`nRISE-WU {""a"":""x""}`ny`nRISE-WU {""a"":""a""}" -Name 'WU').a 'de laatste regel met het voorvoegsel telt'
        Assert-True ($null -eq (Get-VmSentinel -Output 'RISE-WU {kapot' -Name 'WU')) 'ongeldige JSON is geen resultaat'
        Assert-True ($null -eq (Get-VmSentinel -Output $null -Name 'WU')) 'zonder uitvoer geen resultaat'
        $tail = @(Get-VmOutputTail -Text ((1..30 | ForEach-Object { "regel $_" }) -join "`n") -MaxLines 5)
        Assert-Equal 5 $tail.Count 'hoogstens vijf regels'
        Assert-Equal 'regel 30' $tail[-1] 'de laatste regel staat er altijd bij'
        $odd = @(Get-VmOutputTail -Text "caf$([char] 0x00e9) $subscription $('x' * 400)")
        Assert-True ($odd[0] -notmatch '[^\x20-\x7E]' -and $odd[0] -notmatch [regex]::Escape($subscription) -and $odd[0].Length -lt 260) 'ASCII, zonder ID en ingekort'

        $flat = '{"provisioningState":"Succeeded","instanceView":{"executionState":"Succeeded","exitCode":0,"output":"EXIT=0","error":""}}'
        $nested = '{"properties":{"provisioningState":"Succeeded","instanceView":{"executionState":"Failed","exitCode":3,"output":"EXIT=3","error":"x"}}}'
        $a = ConvertFrom-VmRunCommandAnswer -Raw $flat
        Assert-True ($a.State -eq 'Succeeded' -and $a.ExitCode -eq 0 -and $a.Output -eq 'EXIT=0') 'de platte vorm'
        $b = ConvertFrom-VmRunCommandAnswer -Raw $nested
        Assert-True ($b.State -eq 'Failed' -and $b.ExitCode -eq 3 -and $b.Error -eq 'x') 'de vorm met properties'
        Assert-Equal 'Pending' (ConvertFrom-VmRunCommandAnswer -Raw '{"provisioningState":"Creating"}').State 'zonder instance view is de staat Pending'
        Assert-Equal 'ProvisioningFailed' (ConvertFrom-VmRunCommandAnswer -Raw '{"provisioningState":"Failed"}').State 'een mislukte provisioning is een eindstaat'
        Assert-Equal 'Pending' (ConvertFrom-VmRunCommandAnswer -Raw 'geen json').State 'onleesbaar is Pending'
    }

    # --- Run Command ---

    Invoke-ImageTest -Name 'Run Command: inline via een bestand, asynchroon en met een eigen tijdslimiet; elke Run Command wordt na het lezen verwijderd; nooit een URL of een blob' -Action {
        New-VmFake
        Set-FakeAz
        $session = New-Session
        $result = Invoke-VmScript -Session $session -Label 'proef' -Line @('Write-Output 1') -MaxMinutes 10
        Assert-True ($result.ExitLine -eq 0 -and $result.ExitCode -eq 0 -and $result.State -eq 'Succeeded') 'de stap slaagt'
        $create = @($script:CallArgs[[array]::IndexOf(@($script:Calls), 'vm run-command create')])
        Assert-True (@($create | Where-Object { $_ -like '@*' }).Count -eq 1) 'het script gaat via een bestand (--script @bestand)'
        Assert-Equal 'true' (Get-OptionValue -Arguments $create -Name '--async-execution') 'asynchroon: de aanroep wacht niet op het script'
        Assert-True ($create -contains '--no-wait') 'en wacht ook niet op de uitrol'
        Assert-Equal '600' (Get-OptionValue -Arguments $create -Name '--timeout-in-seconds') 'een eigen tijdslimiet van tien minuten'
        Assert-Equal 'rise-step-001' (Get-OptionValue -Arguments $create -Name '--name') 'een eigen naam per Run Command'
        foreach ($forbidden in '--script-uri', '--output-blob-uri', '--error-blob-uri', '--command-id') {
            Assert-True (-not ($create -contains $forbidden)) "geen $forbidden"
        }
        $order = @($script:Calls | Where-Object { $_ -like 'vm run-command*' })
        Assert-Equal 'vm run-command create' $order[0] 'eerst maken'
        Assert-Equal 'vm run-command delete' $order[-1] 'dan verwijderen'
        Assert-True (@($order | Where-Object { $_ -eq 'vm run-command show' }).Count -ge 2) 'de staat wordt gelezen tot er een eindstaat is'
        $show = @($script:CallArgs[[array]::IndexOf(@($script:Calls), 'vm run-command show')])
        Assert-True ($show -contains '--instance-view') 'de staat wordt gelezen met --instance-view (de vlag van az vm run-command show)'
        Assert-True (-not ($show -contains '--expand')) 'az vm run-command show kent geen --expand'
        Assert-Equal 1 $script:Vm.RunDeletes 'de Run Command is verwijderd'
        Assert-Equal 0 @($script:Vm.RunCommands.Keys).Count 'er staat er geen meer op de VM'
        $delete = @($script:CallArgs[[array]::LastIndexOf(@($script:Calls), 'vm run-command delete')])
        Assert-True ($delete -contains '--yes') 'zonder vraag'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath (Join-Path $session.WorkDirectory 'vmbuild') -File).Count 'het scriptbestand is weg'
        Assert-True ($script:Vm.ScriptTexts[0] -match 'RISE-STEP \{"name":"proef"') 'het script bevat het omhulsel'

        # Er bestaan hoogstens 25 per VM: veertig stappen na elkaar slagen, omdat elke Run Command wordt verwijderd.
        for ($i = 0; $i -lt 40; $i++) { [void] (Invoke-VmScript -Session $session -Label "stap $i" -Line @('Write-Output 1') -MaxMinutes 5) }
        Assert-Equal 41 $script:Vm.RunCreates 'eenenveertig Run Commands in totaal'
        Assert-Equal 41 $script:Vm.RunDeletes 'allemaal verwijderd'
    }

    Invoke-ImageTest -Name 'Run Command: een stap slaagt alleen met staat Succeeded, afsluitcode 0 en EXIT=0; elke andere uitkomst stopt de build, met de laatste regels van de VM, en de Run Command wordt toch verwijderd' -Action {
        $cases = @(
            @{ Options = @{ FailLabel = 'proef' }; Pattern = 'staat Failed, afsluitcode 1, EXIT=1'; Tail = 'FOUT: de stap faalde' },
            @{ Options = @{ MissingExit = 'proef' }; Pattern = 'onderbroken: de uitvoer eindigt niet met EXIT'; Tail = 'RISE-STEP' },
            @{ Options = @{ InterruptLabel = 'proef' }; Pattern = 'onderbroken.*mogelijk herstart'; Tail = 'bezig met proef' },
            @{ Options = @{ NeverTerminal = 'proef' }; Pattern = 'zonder eindstaat na 2 minuten'; Tail = $null },
            @{ Options = @{ CreateFails = 'proef' }; Pattern = 'kon niet starten'; Tail = $null })
        foreach ($case in $cases) {
            New-VmFake -Options $case.Options
            Set-FakeAz
            $session = New-Session
            $maximum = if ($case.Options.ContainsKey('NeverTerminal')) { 2 } else { 10 }
            $captured = Invoke-Capture -Action { Invoke-VmScript -Session $session -Label 'proef' -Line @('Write-Output 1') -MaxMinutes $maximum }
            Assert-True ($captured.Error -match $case.Pattern) "$($case.Pattern): $($captured.Error)"
            if ($case.Tail) { Assert-True ($captured.Output -match [regex]::Escape($case.Tail)) "het log toont de laatste regels van de VM: $($case.Tail)" }
            if (-not $case.Options.ContainsKey('CreateFails')) {
                Assert-Equal 1 $script:Vm.RunDeletes "de Run Command is toch verwijderd: $($case.Pattern)"
            }
        }
        New-VmFake
        Set-FakeAz
        $session = New-Session
        Assert-Failure -Action { Invoke-VmRunCommand -Session $session -ScriptText "Write-Output '$([char] 0x00e9)'" -TimeoutMinutes 5 -Label 'x' } 'ASCII' 'een script met tekens buiten ASCII'
        Assert-Failure -Action { Invoke-VmRunCommand -Session $session -ScriptText ('x' * 200001) -TimeoutMinutes 5 -Label 'x' } 'eigen grens' 'een script dat te groot is'
        Assert-Equal 0 $script:Vm.RunCreates 'geen van beide bereikte Azure'
    }

    Invoke-ImageTest -Name 'Herstart: gepland tussen twee Run Commands (az vm restart), daarna een agent die Ready is en een veranderde boottijd; een restart die de boottijd niet verandert, is een fout' -Action {
        New-VmFake -Options @{ AgentNotReadyAfterRestart = 2 }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $before = $session.BootTime
        Assert-Equal (Get-BootText -Number 1) $before 'de boottijd voor de herstart'
        Invoke-VmRestart -Session $session
        Assert-Equal 1 $script:Vm.Restarts 'een herstart'
        Assert-Equal (Get-BootText -Number 2) $session.BootTime 'de nieuwe boottijd is bekend'
        $restart = [array]::IndexOf(@($script:Calls), 'vm restart')
        $agentAfter = @(0..($script:Calls.Count - 1) | Where-Object { $_ -gt $restart -and $script:Calls[$_] -eq 'vm get-instance-view' })
        Assert-True ($agentAfter.Count -ge 3) 'de pipeline wacht na de herstart op een agent die Ready is'
        $probeAfter = @(0..($script:Calls.Count - 1) | Where-Object { $_ -gt $agentAfter[-1] -and $script:Calls[$_] -eq 'vm run-command create' })
        Assert-True ($probeAfter.Count -ge 1) 'en pas daarna volgt de boottijd-opdracht'
        $next = Invoke-VmScript -Session $session -Label 'daarna' -Line @('Write-Output 1') -MaxMinutes 5
        Assert-Equal (Get-BootText -Number 2) $next.BootStart 'het volgende script draait in de nieuwe boot'
        Assert-Equal 0 @($script:Vm.Executed | Where-Object { $_ -match 'restart' }).Count 'er draait geen herstart binnen een Run Command'
        foreach ($text in $script:Vm.ScriptTexts) { Assert-True ($text -notmatch 'Restart-Computer|shutdown|-Restart') 'geen script herstart de VM zelf' }

        New-VmFake -Options @{ RestartKeepsBoot = $true }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmRestart -Session $session } 'na de herstart en [0-9]+ minuten niet klaar met een veranderde boottijd.*niet veranderd' 'zonder veranderde boottijd wacht de pipeline tot de tijd op is'

        New-VmFake -Options @{ RestartKeepsBoot = $false }
        Set-FakeAz
        $session = New-Session
        Assert-True ($session.BootTime -eq '') 'zonder bekende boottijd leest de herstart er eerst een'
        Invoke-VmRestart -Session $session
        Assert-Equal (Get-BootText -Number 2) $session.BootTime 'en daarna herstart hij'
    }

    Invoke-ImageTest -Name 'Onderbreking: een herstart tijdens een Run Command, of tussen twee Run Commands zonder dat de pipeline het deed, laat de stap mislukken' -Action {
        New-VmFake -Options @{ InterruptLabel = 'stap-a' }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmScript -Session $session -Label 'stap-a' -Line @('Write-Output 1') -MaxMinutes 5 } 'onderbroken.*herstart' 'een herstart tijdens het script: geen EXIT-regel'
        Assert-Equal 2 $script:Vm.Boot 'de VM is in het echt herstart'
        Assert-Failure -Action { Invoke-VmScript -Session $session -Label 'stap-b' -Line @('Write-Output 1') -MaxMinutes 5 } 'herstart zonder dat de pipeline dat deed' 'het volgende script ziet een andere boottijd'

        New-VmFake -Options @{ UnplannedRestartBefore = 'stap-c' }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        [void] (Invoke-VmScript -Session $session -Label 'stap-b' -Line @('Write-Output 1') -MaxMinutes 5)
        Assert-Failure -Action { Invoke-VmScript -Session $session -Label 'stap-c' -Line @('Write-Output 1') -MaxMinutes 5 } 'herstart zonder dat de pipeline dat deed' 'een herstart tussen twee stappen'

        # Het begin- en eindtijdstip van een script moeten gelijk zijn.
        $session = New-Session
        New-VmFake
        Set-FakeAz
        $text = 'RISE-BOOT {"start":"A","end":"B"}' + "`nEXIT=0"
        $answer = [pscustomobject]@{ ExitLine = 0; BootStart = 'A'; BootEnd = 'B' }
        Assert-True ($answer.BootStart -ne $answer.BootEnd) 'de fixture heeft twee verschillende tijden'
        Assert-Equal 'A' (Get-VmSentinel -Output $text -Name 'BOOT').start 'de sentinel wordt gelezen'
    }

    # --- Windows Update ---

    $updateStep = [ordered]@{
        type = 'WindowsUpdate'; name = 'windows-update'; excludeTitles = @('*Preview*', '*Feature update*'); updateLimit = 100; maxPasses = 3
        sourceUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Update-Windows.ps1"; sha256Checksum = ('e' * 64); destination = 'C:\Windows\Temp\rise-step-update-windows.ps1'
    }

    Invoke-ImageTest -Name 'Windows Update: passes met een herstart ertussen tot er niets meer te doen is; het script krijgt de uitsluitingen en de limiet' -Action {
        New-VmFake
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $reports = @(Invoke-VmWindowsUpdate -Session $session -Step $updateStep)
        Assert-Equal 2 $reports.Count 'twee passes'
        Assert-Equal 3 $reports[0].Installed 'pass 1 installeerde drie updates'
        Assert-True ($reports[0].RebootRequired -and -not $reports[1].RebootRequired) 'pass 1 vroeg een herstart, pass 2 niet'
        Assert-Equal 1 $script:Vm.Restarts 'de pipeline herstartte een keer, tussen de passes'
        Assert-Equal 'windows-update, pass 1,windows-update, pass 2' (@($script:Vm.Executed | Where-Object { $_ -like 'windows-update*' }) -join ',') 'de passes lopen op volgorde'
        $script1 = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'windows-update, pass 1' })[0]
        Assert-True ($script1 -match "-Apply -ExcludeTitle '\*Preview\*','\*Feature update\*' -Limit 100 -AcceptEula") 'de uitsluitingen en de limiet van het sjabloon van Image Builder, en -AcceptEula: zonder slaat Update-Windows.ps1 een update met een gebruiksrechtovereenkomst over en telt die als nog te doen'
        Assert-True ($script1 -match 'Get-FileHash' -and $script1 -match [regex]::Escape(('e' * 64))) 'het script wordt met een controlesom opgehaald'
        $script2 = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'windows-update, pass 2' })[0]
        Assert-True ($script1 -notmatch '-AfterRestart' -and $script2 -match '-AcceptEula -AfterRestart') 'de pass na een herstart krijgt -AfterRestart, de eerste niet'
        Assert-True ($session.Notes -match 'Windows Update: 2 pass' -and $session.Warnings.Count -eq 0) 'de samenvatting krijgt een regel en er is geen waarschuwing'

        # Een pass die iets installeerde sluit de lus niet, ook niet als remaining 0 is: remaining is dan een aftrekking en geen nieuwe zoekactie.
        New-VmFake -Options @{ WuPasses = @(@{ installed = 5; failed = 1; remaining = 2; reboot = $false }, @{ installed = 2; failed = 0; remaining = 0; reboot = $false }, @{ installed = 0; failed = 0; remaining = 0; reboot = $false }) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $reports = @(Invoke-VmWindowsUpdate -Session $session -Step $updateStep)
        Assert-Equal 3 $reports.Count 'een pass die iets installeerde, laat een verse pass volgen, tot een pass niets installeerde, geen werk overlaat en geen herstart vraagt'
        Assert-Equal 0 $reports[2].Installed 'de laatste pass is de verse zoekactie die niets vond'
        Assert-Equal 0 $script:Vm.Restarts 'zonder herstart'
        Assert-True (($session.Warnings -join ' ') -match 'pass 1: 1 update') 'een update die niet installeerde, is een waarschuwing'

        New-VmFake -Options @{ WuPasses = @(@{ installed = 2; failed = 0; remaining = 0; reboot = $false }) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmWindowsUpdate -Session $session -Step $updateStep } 'na 3 passes niet klaar.*een pass zonder werk is niet gezien' 'blijft elke pass iets installeren, dan eindigt de lus niet voor maxPasses'
        Assert-Equal 3 @($script:Vm.Executed | Where-Object { $_ -like 'windows-update*' }).Count 'drie passes, niet meer'

        New-VmFake -Options @{ WuPasses = @(@{ installed = 0; failed = 2; remaining = 2; reboot = $false }) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmWindowsUpdate -Session $session -Step $updateStep } 'maakt geen voortgang' 'een pass die niets installeert terwijl er nog iets is'

        New-VmFake -Options @{ WuPasses = @(@{ installed = 1; failed = 0; remaining = 0; reboot = $true }) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmWindowsUpdate -Session $session -Step $updateStep } 'na 3 passes niet klaar' 'hoogstens maxPasses passes'
        Assert-Equal 3 $script:Vm.Restarts 'elke pass met een herstart kreeg die'

        New-VmFake -Options @{ WuNoSentinel = $true }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmWindowsUpdate -Session $session -Step $updateStep } 'geen regel RISE-WU' 'zonder resultaatregel van Update-Windows.ps1'
    }

    Invoke-ImageTest -Name 'Windows Update: een pass die niets installeert meldt waarom (in het log en bij een mislukking in de stapfout); blijft na een herstart alleen nog een herstart open, dan stopt de lus met een waarschuwing' -Action {
        $refused = @{ installed = 0; failed = 0; remaining = 3; reboot = $true; lines = @(
                'HERSTART NODIG (sleutel-cbs): niets geinstalleerd. Herstart de VM en draai het script opnieuw.',
                'DIAGNOSE cbs: RebootInProgress nee; PackagesPending 1: Package_00000000-0000-0000-0000-000000000123') }
        New-VmFake -Options @{ WuPasses = @($refused) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $script:WuRecord = $null
        $captured = Invoke-Capture -Action { try { Invoke-VmWindowsUpdate -Session $session -Step $updateStep } catch { $script:WuRecord = $_; throw } }
        Assert-True ($captured.Error -match 'na 3 passes niet klaar') ('blijft de herstart wachten, dan mislukt de stap: ' + $captured.Error)
        Assert-True ($captured.Output -match '(?m)^  vm: HERSTART NODIG \(sleutel-cbs\)' -and $captured.Output -match '(?m)^  vm: DIAGNOSE cbs: RebootInProgress nee') 'de redenen staan in het log'
        $tail = @((Get-VmStepFailure -ErrorRecord $script:WuRecord).Tail)
        Assert-True ($tail -contains 'DIAGNOSE cbs: RebootInProgress nee; PackagesPending 1: Package_<id>') ('en in de stapfout, zonder ID: ' + ($tail -join ' / '))
        $passTexts = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'RISE-STEP \{"name":"windows-update' })
        Assert-True ($passTexts.Count -eq 3 -and $passTexts[1] -match '-AfterRestart' -and $passTexts[2] -match '-AfterRestart') 'na elke herstart met -AfterRestart'

        New-VmFake -Options @{ WuPasses = @(@{ installed = 1; failed = 0; remaining = 0; reboot = $true }, @{ installed = 0; failed = 0; remaining = 0; reboot = $true }) }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $reports = @(Invoke-VmWindowsUpdate -Session $session -Step $updateStep)
        Assert-Equal 2 $reports.Count 'na de herstart is er niets meer te doen: geen derde pass'
        Assert-Equal 1 $script:Vm.Restarts 'en geen tweede herstart in de lus'
        Assert-True (($session.Warnings -join ' ') -match 'na een herstart staat er nog een herstart open') 'met een waarschuwing'
    }

    Invoke-ImageTest -Name 'Windows Update: de samenvatting krijgt onder de regel van de passes per pass de lijst van geinstalleerde updates (KB-nummer en titel), zonder ID''s en zonder opmaaktekens' -Action {
        $passes = @(
            @{ installed = 3; failed = 0; remaining = 0; reboot = $true; items = @(
                    @{ kb = 'KB5070001'; title = '2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems' },
                    @{ kb = 'KB890830'; title = 'Windows Malicious Software Removal Tool x64 - v5.140' },
                    @{ kb = ''; title = 'Een update zonder KB-nummer' }) },
            @{ installed = 2; failed = 0; remaining = 0; reboot = $false; items = @(
                    @{ kb = 'KB5070002'; title = 'Update <b>vet</b> met `code` en een id 00000000-0000-0000-0000-000000000123' },
                    @{ kb = 'KB5070003'; title = ('Tweede update ' + ('x' * 200)) }) },
            @{ installed = 0; failed = 0; remaining = 0; reboot = $false })
        New-VmFake -Options @{ WuPasses = $passes }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $reports = @(Invoke-VmWindowsUpdate -Session $session -Step $updateStep)
        Assert-Equal 3 $reports.Count 'drie passes'
        Assert-Equal 3 @($reports[0].Items).Count 'pass 1 meldt drie updates'
        Assert-Equal 0 @($reports[2].Items).Count 'pass 3 installeerde niets en meldt niets'
        $notes = @($session.Notes | Where-Object { $_ -like 'Windows Update:*' })
        Assert-Equal 1 $notes.Count 'een punt in de samenvatting, met de lijst eronder'
        $lines = @($notes[0] -split "`n")
        Assert-Equal 'Windows Update: 3 pass(es); pass 1: 3 geinstalleerd, 0 mislukt; pass 2: 2 geinstalleerd, 0 mislukt; pass 3: 0 geinstalleerd, 0 mislukt.' $lines[0] 'de eerste regel is die van de passes, ongewijzigd'
        Assert-Equal '  - pass 1: 3 geinstalleerd' $lines[1] 'pass 1 als geneste kop'
        Assert-Equal '    - KB5070001: 2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems' $lines[2] 'KB-nummer en titel'
        Assert-Equal '    - KB890830: Windows Malicious Software Removal Tool x64 - v5.140' $lines[3] 'ook een KB-nummer van zes cijfers'
        Assert-Equal '    - zonder KB: Een update zonder KB-nummer' $lines[4] 'een update zonder KB-nummer'
        Assert-Equal '  - pass 2: 2 geinstalleerd' $lines[5] 'pass 2'
        Assert-True ($lines[6] -eq '    - KB5070002: Update ?b?vet?/b? met ?code? en een id <id>') ('opmaaktekens worden een vraagteken en een id wordt weggelaakt: ' + $lines[6])
        Assert-True ($lines[7].StartsWith('    - KB5070003: Tweede update x') -and $lines[7].EndsWith('...') -and $lines[7].Length -le 120) ('een lange titel is ingekort: ' + $lines[7])
        Assert-Equal 8 $lines.Count 'pass 3 staat er niet in: er is niets geinstalleerd'
        Assert-True (-not (Test-TextContainsGuid -Text ($lines -join "`n"))) 'geen GUID in de samenvatting'
        Assert-True ($session.Warnings.Count -eq 0) 'geen waarschuwing'

        # Een lijst die niet klopt met het aantal: onvolledig (de uitvoer van een Run Command is begrensd) of afwezig (een script van voor deze regels). Meer dan vijftien: de rest.
        $passes = @(
            @{ installed = 3; failed = 0; remaining = 0; reboot = $true; items = @(@{ kb = 'KB5080001'; title = 'Eerste' }, @{ kb = 'KB5080002'; title = 'Tweede' }) },
            @{ installed = 20; failed = 0; remaining = 0; reboot = $false; items = @(1..15 | ForEach-Object { @{ kb = 'KB60000' + $_; title = 'Update ' + $_ } }); more = 5 },
            @{ installed = 1; failed = 0; remaining = 0; reboot = $false },
            @{ installed = 0; failed = 0; remaining = 0; reboot = $false })
        New-VmFake -Options @{ WuPasses = $passes }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $step = [ordered]@{}
        foreach ($key in $updateStep.Keys) { $step[$key] = $updateStep[$key] }
        $step['maxPasses'] = 4
        $reports = @(Invoke-VmWindowsUpdate -Session $session -Step $step)
        Assert-Equal 4 $reports.Count 'vier passes'
        $lines = @(@($session.Notes | Where-Object { $_ -like 'Windows Update:*' })[0] -split "`n")
        Assert-Equal '  - pass 1: 3 geinstalleerd, in de lijst 2 (de uitvoer van een Run Command is begrensd, dus een regel kan ontbreken)' $lines[1] 'een onvolledige lijst zegt dat'
        Assert-Equal '  - pass 2: 20 geinstalleerd' $lines[4] 'twintig geinstalleerd, vijftien in de lijst en vijf als rest: de lijst is volledig'
        Assert-Equal '    - en 5 meer (niet in de lijst van het script)' $lines[20] 'de rest staat onderaan'
        Assert-Equal '  - pass 3: 1 geinstalleerd, zonder lijst: de uitvoer van de pass had geen regels GEINSTALLEERD' $lines[21] 'een pass zonder regels GEINSTALLEERD zegt dat'
        Assert-Equal 22 $lines.Count 'pass 4 staat er niet in'
    }

    # --- Extensies van het beleid ---

    $fixtureCaptureScript = [pscustomobject]@{ scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/Prepare-Capture.ps1"; sha256Checksum = ('f' * 64) }
    $captureSteps = @(New-PrepareCaptureStep -Phase Capture -Script $fixtureCaptureScript -Value @{ appControlMode = 'audit' })
    $markSteps = @(New-PrepareCaptureStep -Phase Mark -Script $fixtureCaptureScript -Value @{ appControlMode = 'audit' })

    Invoke-ImageTest -Name 'Extensies: alles wat niet van ons is gaat via ARM weg, de Run Command-extensie blijft, en er wordt gewacht tot de instance view ze niet meer toont en de agent Ready is' -Action {
        New-VmFake -Options @{ ForeignExtensions = @('AzurePolicyforWindows', 'MDE.Windows') }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $outcome = Remove-VmForeignExtension -Session $session -Stage 'voor de pakketten' -FolderCheck warn
        Assert-Equal 2 @($outcome.Removed).Count 'twee extensies verwijderd'
        $deletes = @(0..($script:Calls.Count - 1) | Where-Object { $script:Calls[$_] -eq 'vm extension delete' } | ForEach-Object { Get-OptionValue -Arguments $script:CallArgs[$_] -Name '--name' })
        Assert-Equal 'AzurePolicyforWindows,MDE.Windows' ($deletes -join ',') 'elke extensie van het beleid is verwijderd'
        Assert-True ($deletes -notcontains 'RunCommandWindows') 'de Run Command-extensie blijft staan'
        Assert-Equal 0 @($script:Vm.Extensions).Count 'er staat niets van het beleid meer op de VM'
        $lastDelete = [array]::LastIndexOf(@($script:Calls), 'vm extension delete')
        $afterwards = @($script:Calls[($lastDelete + 1)..($script:Calls.Count - 1)])
        Assert-True ($afterwards -contains 'vm get-instance-view') 'daarna leest de pipeline de instance view en de agent'
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -match 'extensie' }).Count -le 1) 'hoogstens een lezende controle op de VM, nooit een Run Command die verwijdert'
        Assert-True (($session.Notes -join ' ') -match 'blijft staan \(Run Command\): RunCommandWindows') 'de samenvatting meldt dat onze extensie blijft'
        foreach ($text in $script:Vm.ScriptTexts) { Assert-True ($text -notmatch 'Remove-AzVMExtension|Remove-VMExtension|Uninstall-|extension delete|Disable-|\.exe.*(uninstall|remove)') 'geen Run Command verwijdert een extensie' }

        New-VmFake -Options @{ ForeignExtensions = @() }
        Set-FakeAz
        $session = New-Session
        $none = Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck fail
        Assert-Equal 0 @($none.Removed).Count 'zonder extensie van het beleid gebeurt er niets'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm extension delete' }).Count 'geen verwijderopdracht'
        Assert-Equal 1 $script:Vm.RunCreates 'wel kijkt de pipeline in de gast of er geen map van een extensie is'
    }

    Invoke-ImageTest -Name 'Extensies: een beleid dat de extensie terugzet wordt opnieuw opgeruimd; blijft hij terugkomen, dan stopt de build; mappen die blijven staan stoppen alleen vlak voor sysprep' -Action {
        New-VmFake -Options @{ Reappear = 1 }
        Set-FakeAz
        $session = New-Session
        $outcome = Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck none
        Assert-Equal 2 $outcome.Attempts 'twee keer verwijderd: het beleid zette hem een keer terug'
        Assert-Equal 0 @($script:Vm.Extensions).Count 'daarna blijft hij weg'
        Assert-Equal 0 $script:Vm.RunCreates 'zonder mappencontrole gebruikt de pipeline geen Run Command'

        New-VmFake -Options @{ Reappear = 9 }
        Set-FakeAz
        $session = New-Session
        Assert-Failure -Action { Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck none } 'steeds terug.*De pipeline legt de VM niet vast en publiceert niets' 'een extensie die terugblijft komen'
        Assert-Equal 3 @($script:Calls | Where-Object { $_ -eq 'vm extension delete' }).Count 'na drie keer verwijderen geeft de pipeline het op'

        New-VmFake -Options @{ FoldersLeft = @(2) }
        Set-FakeAz
        $session = New-Session
        Assert-Failure -Action { Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck fail } 'nog 2 map\(pen\).*in het image' 'vlak voor sysprep stoppen mappen die niet weg te krijgen zijn de build'
        New-VmFake -Options @{ FoldersLeft = @(2) }
        Set-FakeAz
        $session = New-Session
        $warned = Remove-VmForeignExtension -Session $session -Stage 'voor de pakketten' -FolderCheck warn
        Assert-Equal 2 $warned.FoldersLeft 'voor de pakketten is het alleen een waarschuwing'
        Assert-True (($session.Warnings -join ' ') -match '2 map\(pen\)') 'met een waarschuwing'
        New-VmFake -Options @{ FoldersLeft = @(2, 1, 0) }
        Set-FakeAz
        $session = New-Session
        $late = Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck fail
        Assert-Equal 0 $late.FoldersLeft 'mappen die na een poos verdwijnen, zijn geen fout'
    }

    Invoke-ImageTest -Name 'Extensies: vlak voor sysprep wordt in de gast elke map van een extensie opgeruimd, ook die van een eerdere ronde; die van het platform blijven staan' -Action {
        # Wat in run 53022839022 misging: de ronde voor de pakketten verwijderde de extensie, de map bleef staan en de ronde voor sysprep keek niet meer.
        New-VmFake
        Set-FakeAz
        $session = New-Session
        [void] (Remove-VmForeignExtension -Session $session -Stage 'voor de pakketten' -FolderCheck none)
        $second = Remove-VmForeignExtension -Session $session -Stage 'voor sysprep' -FolderCheck fail
        Assert-Equal 0 @($second.Removed).Count 'in de ronde voor sysprep valt er via ARM niets te verwijderen'
        Assert-Equal 'mappen van extensies, voor sysprep' ($script:Vm.Executed -join ',') 'en toch kijkt ze in de gast'

        $root = Join-Path ([IO.Path]::GetTempPath()) ('rise-plugins-' + [guid]::NewGuid().ToString('n'))
        $scriptFile = "$root.ps1"
        try {
            foreach ($name in 'Microsoft.GuestConfiguration.ConfigurationforWindows\1.0', 'Microsoft.Leeg.Extensie', 'Microsoft.CPlat.Core.RunCommandWindows\1.1') {
                [void] (New-Item -ItemType Directory -Force -Path (Join-Path $root $name))
            }
            Set-Content -LiteralPath (Join-Path $root 'Microsoft.GuestConfiguration.ConfigurationforWindows\1.0\gc.log') -Value 'rest'
            Set-Content -LiteralPath $scriptFile -Encoding Ascii -Value (ConvertTo-VmRunScript -Label 'mappen van extensies, voor sysprep' -Line @(ConvertTo-VmExtensionLeftoverLine -Root $root))
            $output = (@(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $scriptFile) -join "`n")
            $report = Get-VmSentinel -Output $output -Name 'FOLDERS'
            Assert-True ($output -match 'EXIT=0\s*$') "het script slaagt: $output"
            Assert-Equal 0 ([int] $report.left) 'er staat geen map van een extensie meer'
            Assert-Equal 2 ([int] $report.removed) 'ook een lege map telt, want Prepare-Capture telt die ook'
            Assert-Equal 'Microsoft.CPlat.Core.RunCommandWindows' ((Get-ChildItem -LiteralPath $root).Name -join ',') 'de map van het platform blijft staan'
        }
        finally {
            Remove-Item -LiteralPath $root, $scriptFile -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Invoke-ImageTest -Name 'Extensies: na Prepare-Capture alleen lezen via ARM: een extensie van een beleid stopt de build zonder iets te verwijderen; onze Run Command-extensie mag blijven staan' -Action {
        New-VmFake -Options @{ ForeignExtensions = @() }
        Set-FakeAz
        $session = New-Session
        Assert-VmNoForeignExtension -Session $session -Stage 'na Prepare-Capture'
        Assert-True (($session.Notes -join ' ') -match 'alleen gelezen\): geen extensie van een beleid; blijft staan \(Run Command of platform\): RunCommandWindows') 'zonder extensie van het beleid slaagt de controle en meldt wat blijft staan'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm extension delete', 'vm run-command create', 'vm restart' }).Count 'er wordt niets verwijderd, niets gestart en niets herstart'

        # Platformsoftware (uitgever Microsoft.CPlat.Core) is geen extensie van een beleid, een extensie met een andere uitgever wel.
        New-VmFake -Options @{ ForeignExtensions = @('Microsoft.CPlat.Core.WindowsPatchExtension') }
        Set-FakeAz
        $session = New-Session
        Assert-VmNoForeignExtension -Session $session -Stage 'na Prepare-Capture'
        Assert-True (($session.Notes -join ' ') -match 'blijft staan \(Run Command of platform\): Microsoft\.CPlat\.Core\.WindowsPatchExtension, RunCommandWindows') 'een extensie van het platform blijft staan en staat in de notities'
        New-VmFake -Options @{ ForeignExtensions = @('Microsoft.CPlat.Core.WindowsPatchExtension', 'AzurePolicyforWindows') }
        Set-FakeAz
        $session = New-Session
        $mixed = Invoke-Capture -Action { Assert-VmNoForeignExtension -Session $session -Stage 'na Prepare-Capture' }
        Assert-True ($mixed.Error -match 'AzurePolicyforWindows' -and $mixed.Error -notmatch 'WindowsPatchExtension') 'naast platformsoftware stopt een extensie van een beleid de build, zonder de platformsoftware te noemen'

        New-VmFake -Options @{ ForeignExtensions = @('AzurePolicyforWindows', 'MDE.Windows') }
        Set-FakeAz
        $session = New-Session
        Assert-Failure -Action { Assert-VmNoForeignExtension -Session $session -Stage 'na Prepare-Capture' } 'AzurePolicyforWindows, MDE\.Windows.*nadat sysprep klaar is.*niets meer in de gast.*niets vastgelegd en niets gepubliceerd' 'een extensie van een beleid na sysprep stopt de build'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm extension delete', 'vm run-command create', 'vm restart', 'vm deallocate' }).Count 'ook dan schrijft de pipeline niets in de gast: geen verwijderopdracht, geen Run Command en geen herstart'
        Assert-Equal 2 @($script:Vm.Extensions).Count 'de extensies staan er nog'
    }

    Invoke-ImageTest -Name 'Extensies: de laatste verwijderronde voor sysprep begint pas als de bouw-VM minstens 25 minuten bestaat; is er te weinig bouwtijd over, dan stopt de build' -Action {
        New-VmFake -Options @{ ForeignExtensions = @('AzurePolicyforWindows') }
        Set-FakeAz
        $session = New-Session
        $session.VmCreatedUtc = $script:Now
        $begin = $script:Now
        Wait-VmMinimumAge -Session $session
        $waited = ($script:Now - $begin).TotalMinutes
        Assert-True ($waited -ge 24 -and $waited -le 27) "de pipeline wacht het restant van 25 minuten ($([math]::Round($waited, 1)) minuten)"
        Assert-True (@($session.Timings | Where-Object { $_.Name -eq 'wachten-op-minimumleeftijd' }).Count -eq 1) 'het wachten staat in de tijdenlijst'
        Assert-Equal 1 @($session.Notes | Where-Object { $_ -match '^Wachttijd op de minimumleeftijd van de bouw-VM: 2[4-7] minuten \(de VM was 0 minuten oud toen de laatste verwijderronde moest beginnen; het minimum is 25 minuten, want een beleid zet Guest Configuration' }).Count 'en de wachttijd staat in de notities van de samenvatting, met de leeftijd van de VM'

        $session = New-Session
        $session.VmCreatedUtc = $script:Now.AddMinutes(-30)
        $begin = $script:Now
        Wait-VmMinimumAge -Session $session
        Assert-True (($script:Now - $begin).TotalMinutes -lt 1) 'een VM die al 30 minuten bestaat, wacht niet'
        Assert-Equal 0 @($session.Timings).Count 'en er komt geen tijd voor het wachten in de lijst'
        Assert-Equal 1 @($session.Notes | Where-Object { $_ -match '^Wachttijd op de minimumleeftijd van de bouw-VM: 0 minuten \(de VM was 30 minuten oud toen de laatste verwijderronde moest beginnen; het minimum is 25 minuten\)\.$' }).Count 'de notitie zegt dat de wachttijd 0 minuten was, met de leeftijd'
        $session = New-Session
        $session.VmCreatedUtc = $null
        Wait-VmMinimumAge -Session $session
        Assert-Equal 0 @($session.Timings).Count 'zonder bekende starttijd gebeurt er niets'

        $session = New-Session -BuildMinutes 10
        $session.VmCreatedUtc = $script:Now
        Assert-Failure -Action { Wait-VmMinimumAge -Session $session } 'niet genoeg bouwtijd' 'te weinig bouwtijd om af te wachten'

        # In Invoke-VmCapture komt het wachten voor de eerste leesopdracht van de verwijderronde.
        New-VmFake -Options @{ ForeignExtensions = @('AzurePolicyforWindows') }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $session.VmCreatedUtc = $script:Now
        $created = $script:Now
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps
        $firstList = $script:Vm.ExtensionListTimes[0]
        Assert-True ((($firstList - $created).TotalMinutes) -ge 24) "de eerste verwijderronde begint pas nadat de VM 25 minuten bestaat ($([math]::Round(($firstList - $created).TotalMinutes, 1)) minuten)"
        Assert-True ($script:Vm.Extensions.Count -eq 0) 'en verwijdert de extensie van het beleid'
    }

    # --- Vastleggen ---

    Invoke-ImageTest -Name 'Vastleggen: Prepare-Capture is het laatste Run Command, de VM sluit niet zelf af, en daarna volgen alleen ARM-opdrachten (een leesopdracht naar extensies, deallocate, wachten op deallocated en generalize)' -Action {
        New-VmFake -Options @{ ForeignExtensions = @() }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps
        Assert-Equal 'boottijd,boottijd,mappen van extensies, voor sysprep,file-prepare-capture,prepare-capture' (@($script:Vm.Executed) -join ',') 'alleen de boottijd na de herstart (de eerste is die van de opzet van deze test), de mappen van extensies (ook zonder extensie), het ophalen en het uitvoeren van Prepare-Capture draaien op de VM'
        $calls = @($script:Calls)
        Assert-Equal 1 $script:Vm.Restarts 'de VM is precies een keer herstart: voor het vastleggen'
        $restartAt = [array]::IndexOf($calls, 'vm restart')
        $firstExtensionRead = [array]::IndexOf($calls, 'vm extension list')
        $firstFileStep = @(0..($calls.Count - 1) | Where-Object { $calls[$_] -eq 'vm run-command create' })[3]
        Assert-True ($restartAt -ge 0 -and $restartAt -lt $firstExtensionRead -and $restartAt -lt $firstFileStep) 'de herstart komt voor de verwijderronde van de extensies en voor het ophalen van Prepare-Capture'
        $lastCreate = [array]::LastIndexOf($calls, 'vm run-command create')
        $after = @($calls[($lastCreate + 1)..($calls.Count - 1)])
        Assert-True (@($after | Where-Object { $_ -in 'vm run-command create', 'vm restart', 'vm extension delete' }).Count -eq 0) 'na Prepare-Capture draait er geen Run Command, geen herstart en geen verwijderopdracht meer: de pipeline schrijft niets meer in de gast'
        $readOnly = [array]::LastIndexOf($calls, 'vm extension list')
        $deallocate = [array]::IndexOf($calls, 'vm deallocate')
        $generalize = [array]::IndexOf($calls, 'vm generalize')
        Assert-True ($lastCreate -lt $readOnly -and $readOnly -lt $deallocate -and $deallocate -lt $generalize) 'volgorde: Prepare-Capture, de controle van de extensies (alleen lezen), deallocate, generalize'
        Assert-Equal 'PowerState/deallocated' $script:Vm.PowerState 'de VM staat op deallocated voordat hij wordt gegeneraliseerd'
        Assert-True ($script:Vm.Generalized) 'gegeneraliseerd'
        Assert-True ($script:Vm.DeallocPolls -ge 1) 'de pipeline wacht op deallocated'
        $names = @($session.Timings | ForEach-Object { $_.Name })
        foreach ($expected in 'herstart-voor-vastleggen', 'extensies-voor-sysprep', 'file-prepare-capture', 'prepare-capture', 'extensies-na-prepare-capture', 'vm-deallocate', 'vm-generalize') {
            Assert-True ($names -contains $expected) "de duur van $expected staat in de tijdenlijst"
        }
        Assert-True ([array]::IndexOf($names, 'herstart-voor-vastleggen') -lt [array]::IndexOf($names, 'extensies-voor-sysprep') -and [array]::IndexOf($names, 'extensies-voor-sysprep') -lt [array]::IndexOf($names, 'file-prepare-capture')) 'in de volgorde: eerst de herstart, dan de extensies, dan Prepare-Capture'
        Assert-Equal 1 @($session.Notes | Where-Object { $_ -match '^Herstart van de bouw-VM voor het vastleggen: \d+(\.\d+)? minuten \(herstart-voor-vastleggen, na de laatste bouwstap en de fase Mark, en voor de verwijderrondes van de extensies\)\. Prepare-Capture\.ps1 weigert bij een openstaande herstart' }).Count 'de samenvatting krijgt een notitie met de duur en de reden'
        Assert-True ($names -notcontains 'wachten-op-sysprep') 'er wordt niet gewacht op een uitgezette VM: de VM sluit zelf niet af'

        # Een beleid dat na sysprep alsnog een extensie zet, stopt de build: er wordt niets verwijderd, vastgelegd of gepubliceerd.
        New-VmFake -Options @{ ForeignExtensions = @(); AddExtensionAfterCapture = 'AzurePolicyforWindows' }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmCapture -Session $session -CaptureStep $captureSteps } 'AzurePolicyforWindows.*nadat sysprep klaar is.*niets vastgelegd en niets gepubliceerd' 'een extensie die na Prepare-Capture binnenkomt'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'vm extension delete' }).Count 'de pipeline verwijdert hem niet: na sysprep gaat er niets meer de gast in'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'en geeft de VM niet vrij'
        Assert-True (-not $script:Vm.Generalized) 'en generaliseert niet'

        foreach ($case in @(@{ Mode = 'notok' }, @{ Mode = 'wrongstate' }, @{ Mode = 'missing' })) {
            New-VmFake -Options @{ ForeignExtensions = @(); Capture = $case.Mode; PowerStateAfterCapture = 'PowerState/stopped' }
            Set-FakeAz
            $session = New-Session
            $session.BootTime = Get-VmBootTime -Session $session
            Assert-Failure -Action { Invoke-VmCapture -Session $session -CaptureStep $captureSteps } 'RISE-CAPTURE.*IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE.*geen bewijs' "capture $($case.Mode): alleen de resultaatregel telt, ook als de VM stilstaat"
            Assert-Equal 0 $script:Vm.DeallocateCalls "capture $($case.Mode): geen deallocate zonder bewijs"
            Assert-True (-not $script:Vm.Generalized) "capture $($case.Mode): niet gegeneraliseerd"
        }
    }

    Invoke-ImageTest -Name 'Vastleggen met de fase Mark: Prepare-Capture.ps1 -Phase Mark draait na de laatste bouwstap en voor de herstart, de fase Capture erna met een eigen File-stap, en de herstart komt precies een keer' -Action {
        New-VmFake -Options @{ ForeignExtensions = @(); MarkLines = 30 }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps
        Assert-Equal 'boottijd,file-prepare-capture-mark,prepare-capture-mark,boottijd,mappen van extensies, voor sysprep,file-prepare-capture,prepare-capture' (@($script:Vm.Executed) -join ',') 'de fase Mark (met een eigen ophaalstap) draait voor de herstart, de fase Capture (met een tweede ophaalstap) erna; de eerste boottijd is die van de opzet van deze test'
        $timeline = @(Get-FakeTimeline)
        $restartAt = [array]::IndexOf($timeline, 'RESTART')
        Assert-Equal 1 @($timeline | Where-Object { $_ -eq 'RESTART' }).Count 'de VM is precies een keer herstart'
        $at = @{}
        foreach ($label in 'file-prepare-capture-mark', 'prepare-capture-mark', 'EXT-LIST', 'file-prepare-capture', 'prepare-capture') { $at[$label] = [array]::IndexOf($timeline, $label) }
        Assert-True ($at['file-prepare-capture-mark'] -lt $at['prepare-capture-mark'] -and $at['prepare-capture-mark'] -lt $restartAt) 'eerst het ophalen, dan de fase Mark, dan de herstart'
        Assert-True ($restartAt -lt $at['EXT-LIST'] -and $at['EXT-LIST'] -lt $at['file-prepare-capture'] -and $at['file-prepare-capture'] -lt $at['prepare-capture']) 'na de herstart: de extensies, het opnieuw ophalen en de fase Capture'
        $markText = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'RISE-STEP \{"name":"prepare-capture-mark"' })[0]
        $captureText = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'RISE-STEP \{"name":"prepare-capture"' })[0]
        Assert-True ($markText.Contains("rise-step-prepare-capture-mark.ps1' -Apply -Phase 'Mark'")) 'de fase Mark krijgt -Apply en -Phase Mark'
        Assert-True ($captureText.Contains("rise-step-prepare-capture.ps1' -Apply -Phase 'Capture'")) 'de fase Capture krijgt -Apply en -Phase Capture'
        Assert-True ($markText.Contains('Remove-Item') -and $captureText.Contains('Remove-Item')) 'elke aanroep ruimt het tijdelijke script op, daarom haalt elke fase het script opnieuw op'
        $fileTexts = @($script:Vm.ScriptTexts | Where-Object { $_ -match 'RISE-STEP \{"name":"file-prepare-capture(-mark)?"' })
        Assert-Equal 2 $fileTexts.Count 'twee File-stappen: een voor elke fase'
        Assert-True ($fileTexts[0].Contains('rise-step-prepare-capture-mark.ps1') -and $fileTexts[1].Contains('rise-step-prepare-capture.ps1') -and -not $fileTexts[1].Contains('rise-step-prepare-capture-mark.ps1')) 'elk naar een eigen bestand'
        Assert-Equal 25 $session.MarkOutput.Count 'de laatste 25 regels van de fase Mark staan in de sessie'
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $session.MarkOutput[-1] 'de laatste regel is die van het script'
        Assert-True ($session.CaptureOutput.Count -gt 0 -and $session.CaptureOutput[-1] -match '^RISE-CAPTURE ' -and $session.MarkOutput -notcontains $session.CaptureOutput[-1]) 'de uitvoer van de fase Capture staat er los van'
        Assert-Equal 0 @($session.StepResults | Where-Object { $_.Outcome -eq 'mislukt' }).Count 'er mislukte niets'
        Assert-True $script:Vm.Generalized 'de VM is gegeneraliseerd'
        $names = @($session.Timings | ForEach-Object { $_.Name })
        Assert-True ([array]::IndexOf($names, 'prepare-capture-mark') -lt [array]::IndexOf($names, 'herstart-voor-vastleggen')) 'in de tijdenlijst staat de fase Mark voor de herstart'

        # De maximale stapduur: de fase Mark doet alleen controles (10 minuten is ruim), de fase Capture wacht tot 200 + 300 seconden en sysprep tot 20
        # minuten (ongeveer 34 minuten in het ergste geval volgens de constanten van het script): 50 minuten is daar ruim boven.
        $timeouts = @{}
        $createIndex = 0
        for ($i = 0; $i -lt $script:Calls.Count; $i++) {
            if ($script:Calls[$i] -ne 'vm run-command create') { continue }
            $label = [regex]::Match($script:Vm.ScriptTexts[$createIndex], 'RISE-STEP \{"name":"(?<l>[^"]+)"').Groups['l'].Value
            $timeouts[$label] = [int] (Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--timeout-in-seconds')
            $createIndex++
        }
        Assert-Equal 600 $timeouts['prepare-capture-mark'] 'de fase Mark krijgt hoogstens 10 minuten'
        Assert-Equal 3000 $timeouts['prepare-capture'] 'de fase Capture krijgt hoogstens 50 minuten'
        Assert-True ($timeouts['prepare-capture'] -ge 34 * 60 + 600) 'dat is ruim meer dan het ergste geval van het script (ongeveer 34 minuten)'

        # Het resultaat van de fase Mark is een enkele waarde: wat de functie naar de pijplijn schrijft, mag niet in de returnwaarde komen.
        New-VmFake -Options @{ ForeignExtensions = @() }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        $marked = Invoke-VmMarkStep -Session $session -MarkStep $markSteps
        Assert-True ($marked -is [bool] -and $marked) 'Invoke-VmMarkStep geeft een enkele bool terug: $true als elke stap slaagde'
        Assert-Equal 0 $script:Vm.Restarts 'de fase Mark herstart de VM zelf niet'
        $none = Invoke-VmMarkStep -Session $session -MarkStep @()
        Assert-True ($none -is [bool] -and $none) 'zonder stappen is er niets mislukt'
    }

    Invoke-ImageTest -Name 'Fase Mark: een mislukte stap, of een stap zonder RISE-MARK ok true en marked true, stopt de build voor de herstart, met de reden van het script in de melding' -Action {
        foreach ($case in @(
                @{ Why = 'het script meldt ok:false met afsluitcode 1'; Option = @{ Mark = 'fail' }; Pattern = 'Stap prepare-capture-mark is mislukt: staat Failed, afsluitcode 1, EXIT=1; Prepare-Capture\.ps1 \(fase Mark\) meldt de reden state-not-empty'; Reason = 'RISE-MARK: state-not-empty'; Exit = '1' },
                @{ Why = 'afsluitcode 0 zonder RISE-MARK'; Option = @{ Mark = 'silent' }; Pattern = 'Stap prepare-capture-mark is mislukt: Prepare-Capture\.ps1 \(fase Mark\) meldde niet RISE-MARK met ok true en marked true'; Reason = 'RISE-MARK niet ok'; Exit = '0' },
                @{ Why = 'een plan in plaats van een markering'; Option = @{ Mark = 'plan' }; Pattern = 'Stap prepare-capture-mark is mislukt: Prepare-Capture\.ps1 \(fase Mark\) meldde niet RISE-MARK met ok true en marked true'; Reason = 'RISE-MARK niet ok'; Exit = '0' })) {
            New-VmFake -Options (@{ ForeignExtensions = @(); MarkLines = 3 } + $case.Option)
            Set-FakeAz
            $session = New-Session
            $session.BootTime = Get-VmBootTime -Session $session
            Assert-Failure -Action { Invoke-VmCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps } $case.Pattern "$($case.Why): de build stopt met de melding van de stap"
            Assert-Equal 0 $script:Vm.Restarts "$($case.Why): de VM wordt niet herstart"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm extension list', 'vm deallocate', 'vm generalize' }).Count "$($case.Why): geen extensieronde, geen deallocate en geen generalize"
            Assert-Equal 0 @($script:Vm.Executed | Where-Object { $_ -in 'file-prepare-capture', 'prepare-capture' -or $_ -like 'diagnose-*' }).Count "$($case.Why): de fase Capture draait niet"
            $failed = @($session.StepResults | Where-Object { $_.Outcome -eq 'mislukt' })
            Assert-Equal 1 $failed.Count "$($case.Why): een mislukte stap in de sessie"
            Assert-Equal 'prepare-capture-mark' $failed[0].Name "$($case.Why): de stap"
            Assert-Equal $case.Reason $failed[0].Reason "$($case.Why): de reden"
            Assert-Equal $case.Exit $failed[0].ExitCode "$($case.Why): de afsluitcode"
            Assert-True ($session.MarkOutput.Count -ge 3) "$($case.Why): de uitvoer van de fase Mark staat in de sessie, ook bij een mislukking"
        }
    }

    Invoke-ImageTest -Name 'Fase Mark in de diagnosemodus: een mislukte Mark-stap laat de herstart weg en de overige stappen van de vastlegfase als diagnose draaien, zonder deallocate, generalize of versie' -Action {
        # Mark mislukt (RISE-MARK ok false, afsluitcode 1): geen herstart, daarna de fase Capture als diagnose.
        New-VmFake -Options @{ ForeignExtensions = @(); Mark = 'fail' }
        Set-FakeAz
        $session = New-Session -Diagnose $true
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps
        Assert-Equal 'boottijd,file-prepare-capture-mark,mappen van extensies, voor sysprep,diagnose-file-prepare-capture,diagnose-prepare-capture' (@($script:Vm.Executed) -join ',') 'de fase Mark faalde in de laatste stap; de fase Capture draait als diagnose'
        Assert-Equal 0 $script:Vm.Restarts 'er komt geen herstart meer: zonder markering zou de eerste start van de bouw-VM het vastleggen verstoren'
        Assert-True (@($script:Calls | Where-Object { $_ -eq 'vm extension list' }).Count -ge 1) 'de wachttijd en de verwijderronde van de extensies lopen wel (daarna de controle alleen lezen)'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-True (-not $script:Vm.Generalized) 'niet gegeneraliseerd'
        $results = @($session.StepResults)
        Assert-Equal 'file-prepare-capture-mark:gelukt:False,prepare-capture-mark:mislukt:False,diagnose-file-prepare-capture:gelukt:True,diagnose-prepare-capture:gelukt:True' (($results | ForEach-Object { "$($_.Name):$($_.Outcome):$($_.AfterFailure)" }) -join ',') 'de stappen na de fout zijn gemarkeerd als na een eerdere fout uitgevoerd'
        Assert-Equal 'RISE-MARK: state-not-empty' $results[1].Reason 'de reden van de fase Mark staat bij de stap'

        # De File-stap van de fase Mark mislukt: de overige Mark-stap draait als diagnose, daarna geen herstart.
        New-VmFake -Options @{ ForeignExtensions = @(); FailLabel = @('file-prepare-capture-mark') }
        Set-FakeAz
        $session = New-Session -Diagnose $true
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps
        Assert-Equal 'boottijd,diagnose-prepare-capture-mark,mappen van extensies, voor sysprep,diagnose-file-prepare-capture,diagnose-prepare-capture' (@($script:Vm.Executed) -join ',') 'de overige stappen van de vastlegfase draaien als diagnose'
        Assert-Equal 0 $script:Vm.Restarts 'ook dan geen herstart'

        # Zonder diagnosemodus verandert er niets: de eerste mislukte stap stopt de build (zie hierboven), ook als de sessie het niet vraagt.
        New-VmFake -Options @{ ForeignExtensions = @(); FailLabel = @('file-prepare-capture-mark') }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps } 'Stap file-prepare-capture-mark is mislukt' 'zonder diagnosemodus stopt de eerste mislukte stap de build'
        Assert-Equal 'boottijd' (@($script:Vm.Executed) -join ',') 'er draait daarna niets meer'

        # De diagnose na een eerdere fout (Invoke-VmDiagnoseCapture): de fase Mark draait als diagnose, de herstart alleen als die slaagde.
        New-VmFake -Options @{ ForeignExtensions = @() }
        Set-FakeAz
        $session = New-Session -Diagnose $true
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmDiagnoseCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps
        Assert-Equal 'boottijd,diagnose-file-prepare-capture-mark,diagnose-prepare-capture-mark,boottijd,mappen van extensies, voor sysprep,diagnose-file-prepare-capture,diagnose-prepare-capture' (@($script:Vm.Executed) -join ',') 'de fase Mark als diagnose, de herstart, dan de fase Capture als diagnose'
        Assert-Equal 1 $script:Vm.Restarts 'precies een herstart'
        Assert-True ($session.MarkOutput.Count -gt 0 -and $session.MarkOutput[-1] -eq 'RISE-MARK {"ok":true,"marked":true}') 'de uitvoer van de fase Mark staat in de sessie'

        New-VmFake -Options @{ ForeignExtensions = @(); Mark = 'fail' }
        Set-FakeAz
        $session = New-Session -Diagnose $true
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmDiagnoseCapture -Session $session -CaptureStep $captureSteps -MarkStep $markSteps
        Assert-Equal 0 $script:Vm.Restarts 'een mislukte fase Mark in de diagnose na een eerdere fout: geen herstart'
        Assert-True ($script:Vm.Executed -contains 'diagnose-prepare-capture') 'de fase Capture draait toch als diagnose'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
    }

    # --- Waarschuwingen van de VM-scripts en het contract met de echte scripts ---

    $profileWarning = 'WAARSCHUWING: het profiel van rise-sysprep blijft als losse map in het image staan; de eerste start van de examen-VM verwijdert het en de probe controleert dat (captureLeftoverProfile)'

    Invoke-ImageTest -Name 'Waarschuwing van een VM-script: een regel WAARSCHUWING gaat naar het log en de samenvatting en is geen fout; het oordeel blijft de resultaatregel en de afsluitcode' -Action {
        $sample = @('OK: taak RISE Sysprep verwijderd', $profileWarning, $profileWarning, 'waarschuwing: kleine letters is geen regel van het script', "WAARSCHUWING: $subscription staat in de tekst", ('WAARSCHUWING: ' + ('x' * 400)),
            'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}') -join "`n"
        $found = @(Get-VmWarningLine -Text $sample)
        Assert-Equal 3 $found.Count 'een dubbele regel telt een keer en kleine letters tellen niet'
        Assert-True ($found[0].StartsWith('het profiel van rise-sysprep blijft als losse map')) 'zonder het voorvoegsel'
        Assert-True (($found -join ' ') -notmatch [regex]::Escape($subscription)) 'zonder ID''s'
        Assert-True ($found[2].Length -lt 260 -and $found[2].EndsWith('...')) 'een lange regel is ingekort'
        Assert-Equal 5 @(Get-VmWarningLine -Text ((1..20 | ForEach-Object { "WAARSCHUWING: regel $_" }) -join "`n")).Count 'hoogstens vijf per stap'
        Assert-Equal 0 @(Get-VmWarningLine -Text $null).Count 'zonder uitvoer geen waarschuwing'

        # Prepare-Capture met een waarschuwing en ok:true slaagt; de waarschuwing komt in de samenvatting.
        New-VmFake -Options @{ ForeignExtensions = @(); Warnings = @{ 'prepare-capture' = @('OK: account rise-sysprep verwijderd', $profileWarning) } }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Invoke-VmCapture -Session $session -CaptureStep $captureSteps
        Assert-True $script:Vm.Generalized 'een waarschuwing is geen fout: de VM wordt vrijgegeven en gegeneraliseerd'
        Assert-Equal 1 @($session.Warnings | Where-Object { $_ -match '^Stap prepare-capture: het profiel van rise-sysprep blijft als losse map' }).Count 'de waarschuwing staat in de samenvatting'
        Assert-Equal 0 @($session.Warnings | Where-Object { $_ -match '^Stap prepare-capture: OK:' }).Count 'een gewone regel niet'

        # Dezelfde waarschuwing bij een mislukte capture maakt die niet goed.
        New-VmFake -Options @{ ForeignExtensions = @(); Capture = 'notok'; Warnings = @{ 'prepare-capture' = @($profileWarning) } }
        Set-FakeAz
        $session = New-Session
        $session.BootTime = Get-VmBootTime -Session $session
        Assert-Failure -Action { Invoke-VmCapture -Session $session -CaptureStep $captureSteps } 'RISE-CAPTURE' 'ok:false blijft een mislukking, met of zonder waarschuwing'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'zonder deallocate'

        # Een hele run: de waarschuwingen staan in de samenvatting en het resultaat is gelukt.
        $run = Invoke-VmRun -Name 'w1' -Option @{ Warnings = @{ 'prepare-capture' = @($profileWarning); 'windows-update, pass 1' = @('WAARSCHUWING: dienst usosvc staat uit en is niet op Manual te zetten; de WUA werkt ook zonder') } }
        Assert-Equal '' $run.Error "de run slaagt met waarschuwingen (fout: '$($run.Error)')"
        Assert-True ($run.Summary -match '\| Resultaat \| gelukt \|') 'het resultaat is gelukt'
        Assert-True ($run.Summary -match '- Waarschuwing: Stap prepare-capture: het profiel van rise-sysprep blijft als losse map in het image staan') 'de samenvatting noemt de waarschuwing van Prepare-Capture'
        Assert-True ($run.Summary -match '- Waarschuwing: Stap windows-update, pass 1: dienst usosvc staat uit') 'en die van Windows Update'
        Assert-True ($run.Output -match 'vm: WAARSCHUWING: het profiel van rise-sysprep') 'het log noemt haar ook'
    }

    Invoke-ImageTest -Name 'Contract met de echte VM-scripts (image/build/vm): ze parsen in Windows PowerShell 5.1, de parameters die de pipeline meegeeft bestaan (Prepare-Capture.ps1 -Apply -Phase Mark|Capture; voor het sysprep-lab ook -Phase Diagnose -Part, -Lab -Strategy -WeggegooideVm en -SysprepTimeoutSeconds, zodra het script ze kent), en de ImageState en de resultaatregels (RISE-MARK, RISE-CAPTURE, RISE-WU) komen overeen' -Action {
        $vmDirectory = Join-Path (Get-ImageRoot) 'build\vm'
        $names = @('Update-Windows.ps1', 'Prepare-Capture.ps1')
        $parsed = @{}
        # De parameters van elk script en de waarden van hun ValidateSet, uit de AST (Windows PowerShell 5.1 als die er is).
        $helperText = @'
$result = @{}
foreach ($path in $args) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $errors)
    $sets = @{}
    foreach ($parameter in @($ast.ParamBlock.Parameters)) {
        foreach ($attribute in @($parameter.Attributes)) {
            if ($attribute.TypeName.Name -eq 'ValidateSet') { $sets[$parameter.Name.VariablePath.UserPath] = @($attribute.PositionalArguments | ForEach-Object { $_.Value }) }
        }
    }
    $result[[IO.Path]::GetFileName($path)] = @{ errors = @($errors).Count; parameters = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }); sets = $sets }
}
Write-Output (ConvertTo-Json -InputObject $result -Depth 5 -Compress)
'@
        $scriptPaths = @($names | ForEach-Object { Join-Path $vmDirectory $_ })
        if (Test-Path -LiteralPath $windowsPowerShell) {
            $helper = Join-Path $work 'parse-vm-scripts.ps1'
            [IO.File]::WriteAllText($helper, $helperText, [Text.UTF8Encoding]::new($false))
            $answer = @(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $helper @scriptPaths 2>&1 | ForEach-Object { $_.ToString() })
            $json = ($answer | Select-Object -Last 1) | ConvertFrom-Json
        }
        else {
            'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine; de scripts worden met de parser van PowerShell 7 gelezen.' | Out-Host
            $json = (& ([scriptblock]::Create($helperText)) @scriptPaths) | ConvertFrom-Json
        }
        foreach ($name in $names) {
            $sets = $json.$name.sets
            $phase = @()
            $strategy = @()
            if ($null -ne $sets -and $sets.PSObject.Properties['Phase']) { $phase = @($sets.Phase) }
            if ($null -ne $sets -and $sets.PSObject.Properties['Strategy']) { $strategy = @($sets.Strategy) }
            $parsed[$name] = [pscustomobject]@{ Errors = [int] $json.$name.errors; Parameters = @($json.$name.parameters); Phase = $phase; Strategy = $strategy }
        }
        foreach ($name in $names) { Assert-Equal 0 $parsed[$name].Errors "$name heeft geen parsefouten" }

        # De parameters in de aanroepen die de pipeline maakt.
        $nameOf = {
            param([string[]] $Line)
            $call = @($Line | Where-Object { $_ -match "^\s*& '[^']+' -" })[0]
            @([regex]::Matches($call, '(?:^|\s)-(?<name>[A-Za-z]+)(?=\s|$)') | ForEach-Object { $_.Groups['name'].Value })
        }
        $usedUpdate = & $nameOf @(ConvertTo-VmWindowsUpdateLine -Step $updateStep)
        Assert-True ($usedUpdate.Count -ge 4) "de aanroep van Update-Windows.ps1 is herkend: $($usedUpdate -join ', ')"
        foreach ($parameter in $usedUpdate) { Assert-True ($parsed['Update-Windows.ps1'].Parameters -contains $parameter) "Update-Windows.ps1 kent -$parameter" }
        $captureCall = @($captureSteps | Where-Object { [string] $_['type'] -eq 'PowerShell' })[0]
        $markCall = @($markSteps | Where-Object { [string] $_['type'] -eq 'PowerShell' })[0]
        $usedCapture = @(& $nameOf @($captureCall['inline']))
        $usedMark = @(& $nameOf @($markCall['inline']))
        Assert-Equal 'Apply,Phase' ($usedCapture -join ',') 'de fase Capture van Prepare-Capture.ps1 krijgt -Apply en -Phase: de overige standaardwaarden (taak met een wachtwoord, een waarschuwing bij een blijvend profiel) gelden'
        Assert-Equal 'Apply,Phase' ($usedMark -join ',') 'de fase Mark krijgt -Apply en -Phase'
        foreach ($parameter in @($usedCapture) + @($usedMark)) { Assert-True ($parsed['Prepare-Capture.ps1'].Parameters -contains $parameter) "Prepare-Capture.ps1 kent -$parameter" }
        Assert-True ((@($captureCall['inline']) -join "`n").Contains(" -Apply -Phase 'Capture'") -and (@($markCall['inline']) -join "`n").Contains(" -Apply -Phase 'Mark'")) 'de fase staat altijd in de aanroep: Mark voor de herstart, Capture erna'
        Assert-True ($parsed['Prepare-Capture.ps1'].Phase -contains 'Mark' -and $parsed['Prepare-Capture.ps1'].Phase -contains 'Capture') "-Phase kent Mark en Capture (ValidateSet: $($parsed['Prepare-Capture.ps1'].Phase -join ', '))"
        Assert-True ($parsed['Prepare-Capture.ps1'].Parameters -contains 'RequireProfileRemoval') 'de schakelaar -RequireProfileRemoval bestaat, en de pipeline gebruikt die niet'

        # Het sysprep-lab: de parameters in de aanroepen van de diagnose-delen, de proeven en de wachttijd. Ze zijn getoetst tegen het echte script
        # zodra dat het lab kent; tot dan slaat die toets zichtbaar over (de logica van de pipeline is dan getoetst tegen de nepuitbreiding van de
        # proefopstelling, zie New-VmFixture).
        $labScriptInfo = [pscustomobject]@{ scriptUri = $fixtureCaptureScript.scriptUri; sha256Checksum = $fixtureCaptureScript.sha256Checksum }
        $powerShellStep = { param([object[]] $Steps) @($Steps | Where-Object { [string] $_['type'] -eq 'PowerShell' })[0] }
        $usedDiagnose = @(& $nameOf @((& $powerShellStep @(New-SysprepDiagnoseStep -Part 3 -Script $labScriptInfo))['inline']))
        $usedAttempt = @(& $nameOf @((& $powerShellStep @(New-SysprepLabStep -Strategy 'AccountXaml' -TimeoutSeconds 480 -Script $labScriptInfo))['inline']))
        $usedTimeout = @(& $nameOf @((& $powerShellStep @(New-PrepareCaptureStep -Phase Capture -Script $labScriptInfo -SysprepTimeoutSeconds 480))['inline']))
        Assert-Equal 'Phase,Part' ($usedDiagnose -join ',') 'een diagnose-deel krijgt -Phase en -Part, alleen lezen: zonder -Apply'
        Assert-Equal 'Apply,Phase,Lab,Strategy,WeggegooideVm,SysprepTimeoutSeconds' ($usedAttempt -join ',') 'een proef krijgt -Apply, -Phase, -Lab, -Strategy, -WeggegooideVm en -SysprepTimeoutSeconds'
        Assert-Equal 'Apply,Phase,SysprepTimeoutSeconds' ($usedTimeout -join ',') 'de gewone Capture krijgt met een wachttijd ook -SysprepTimeoutSeconds'
        # De strategie van de gewone Capture (buildVm.sysprepStrategy): -Strategy staat na -Phase, en het echte script kent de hele productieset zonder -Lab.
        $usedStrategy = @(& $nameOf @((& $powerShellStep @(New-PrepareCaptureStep -Phase Capture -Script $labScriptInfo -Strategy 'StartProcess' -SysprepTimeoutSeconds 480))['inline']))
        Assert-Equal 'Apply,Phase,Strategy,SysprepTimeoutSeconds' ($usedStrategy -join ',') 'de gewone Capture krijgt -Strategy (de productieset) na -Phase'
        Assert-True ($parsed['Prepare-Capture.ps1'].Parameters -contains 'Strategy') 'Prepare-Capture.ps1 kent -Strategy'
        foreach ($production in $script:SysprepProductionStrategies) {
            Assert-True ($parsed['Prepare-Capture.ps1'].Strategy -ccontains $production) "-Strategy kent de productiestrategie $production (ValidateSet: $($parsed['Prepare-Capture.ps1'].Strategy -join ', '))"
        }
        if ($script:RealScriptHasLab) {
            foreach ($parameter in @($usedDiagnose) + @($usedAttempt) + @($usedTimeout)) {
                Assert-True ($parsed['Prepare-Capture.ps1'].Parameters -contains $parameter) "Prepare-Capture.ps1 kent -$parameter"
            }
            Assert-True ($parsed['Prepare-Capture.ps1'].Phase -contains 'Diagnose') "-Phase kent Diagnose (ValidateSet: $($parsed['Prepare-Capture.ps1'].Phase -join ', '))"
            if (@($parsed['Prepare-Capture.ps1'].Strategy).Count -gt 0) {
                foreach ($labStrategy in $script:SysprepLabStrategies) {
                    Assert-True ($parsed['Prepare-Capture.ps1'].Strategy -ccontains $labStrategy) "-Strategy kent $labStrategy (ValidateSet: $($parsed['Prepare-Capture.ps1'].Strategy -join ', '))"
                }
            }
        }
        else {
            ('SKIP: het echte Prepare-Capture.ps1 kent het sysprep-lab nog niet (' + ($script:RealLabProblems -join '; ') + '); de aanroepen van het lab zijn alleen getoetst tegen de nepuitbreiding van de proefopstelling.') | Out-Host
        }

        # De resultaatregels en de ImageState in de bron van de scripts.
        $updateSource = Get-Content -LiteralPath (Join-Path $vmDirectory 'Update-Windows.ps1') -Raw
        $captureSource = Get-Content -LiteralPath (Join-Path $vmDirectory 'Prepare-Capture.ps1') -Raw
        Assert-True ($updateSource.Contains('RISE-WU {"installed":') -and $updateSource.Contains('"failed":') -and $updateSource.Contains('"remaining":') -and $updateSource.Contains('"rebootRequired":')) 'RISE-WU met installed, failed, remaining en rebootRequired'
        Assert-True ($updateSource -match "'EXIT=' \+ \`$ExitCode") 'Update-Windows.ps1 schrijft zelf ook EXIT=: het omhulsel van de pipeline zet er zijn eigen regels achter'
        Assert-True ($updateSource.Contains("Add-Line ('GEINSTALLEERD ' + ") -and $updateSource.Contains("Add-Line ('GEINSTALLEERD +' + ")) 'Update-Windows.ps1 meldt per geinstalleerde update een regel GEINSTALLEERD (KB-nummer en titel) en bij een lange lijst GEINSTALLEERD +N meer: de pipeline leest ze voor de samenvatting'
        Assert-True ($captureSource.Contains('RISE-CAPTURE {"ok":true,"state":"')) 'RISE-CAPTURE met ok en state'
        Assert-True ($captureSource.Contains('RISE-MARK {"ok":true,"marked":true}') -and $captureSource.Contains('RISE-MARK {"ok":false,"reason":"')) 'RISE-MARK met ok en marked, en bij een mislukking met ok false en de reden'
        $markLine = 'RISE-MARK {"ok":true,"marked":true}'
        Assert-True (Test-VmMarkReport -Output "ruis`n$markLine`nRISE-BOOT {""start"":""1"",""end"":""1""}`nEXIT=0") 'de pipeline herkent de resultaatregel van de fase Mark zoals het script hem schrijft'
        Assert-True (-not (Test-VmMarkReport -Output 'RISE-MARK {"ok":true,"plan":true}')) 'een plan (zonder -Apply) is geen markering'
        Assert-True (-not (Test-VmMarkReport -Output 'RISE-MARK {"ok":false,"reason":"state-not-empty"}')) 'ok:false is geen markering'
        Assert-Equal 'state-not-empty' (Get-VmMarkReason -Output 'RISE-MARK {"ok":false,"reason":"state-not-empty"}') 'de reden komt uit de regel'
        Assert-Equal '' (Get-VmMarkReason -Output 'RISE-MARK {"ok":false,"reason":"Geen code; rm -rf"}') 'een reden die geen code is, wordt niet overgenomen'
        $markerLeaf = [regex]::Match($captureSource, "\`$script:MarkerLeaf = '(?<leaf>[^']+)'").Groups['leaf'].Value
        Assert-Equal 'build-vm.marker' $markerLeaf 'de markering heet build-vm.marker: de controle van de test-VM zoekt dat bestand'

        # Wat de preflight van het script eist (Get-PrepareCaptureContractProblem): het echte script voldoet, en elke afwijking wordt genoemd.
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $captureSource).Count 'het echte Prepare-Capture.ps1 voldoet aan wat de preflight eist'
        $sample = "param([switch] `$Apply, [ValidateSet('Capture', 'Mark')] [string] `$Phase = 'Capture')`n'RISE-MARK {""ok"":true,""marked"":true}'`n'RISE-CAPTURE {""ok"":true,""state"":""x""}'`n"
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample).Count 'een script met de fasen voldoet'
        foreach ($case in @(
                @{ Text = $sample.Replace('$Phase', '$Stage'); Pattern = 'de parameter -Phase ontbreekt' },
                @{ Text = $sample.Replace('$Apply', '$Go'); Pattern = 'de parameter -Apply ontbreekt' },
                @{ Text = $sample.Replace("'Capture', 'Mark'", "'Capture'"); Pattern = '-Phase kent de waarde Mark niet' },
                @{ Text = $sample.Replace("'Capture', 'Mark'", "'Mark'"); Pattern = '-Phase kent de waarde Capture niet' },
                @{ Text = $sample.Replace('RISE-MARK', 'RISE-WAS'); Pattern = 'de resultaatregel RISE-MARK .* ontbreekt' },
                @{ Text = $sample.Replace('RISE-CAPTURE', 'RISE-KLAAR'); Pattern = 'de resultaatregel RISE-CAPTURE .* ontbreekt' },
                @{ Text = 'param(['; Pattern = 'parsefouten' },
                @{ Text = ''; Pattern = 'de parameter -Apply ontbreekt' })) {
            $found = @(Get-PrepareCaptureContractProblem -ScriptText $case.Text)
            Assert-True (($found -join ' | ') -match $case.Pattern) "de afwijking wordt genoemd: $($case.Pattern) (gevonden: $($found -join ' | '))"
        }
        $state = [regex]::Match($captureSource, "TargetImageState = '(?<state>[A-Z_]+)'").Groups['state'].Value
        Assert-Equal $script:VmCaptureImageState $state 'de ImageState die Prepare-Capture.ps1 afwacht is die waar de pipeline op beslist'
        Assert-True ($captureSource -match "\[string\] \`$TaskLogonType = 'Password'") 'het logontype van de taak is standaard Password'
        Assert-True ($captureSource.Contains("'WAARSCHUWING: het profiel van '")) 'de regel over het blijvende profiel begint met WAARSCHUWING'
        Assert-Equal 1 @(Get-VmWarningLine -Text "OK: account verwijderd`nWAARSCHUWING: het profiel van rise-sysprep blijft als losse map`nRISE-CAPTURE {""ok"":true,""state"":""$state""}").Count 'de pipeline herkent een regel van die vorm'

        # De preflight vindt beide scripts in de echte repository.
        $info = Get-VmBuildScriptInfo -RepositoryRoot (Split-Path -Parent (Get-ImageRoot)) -Repository 'tinodo/rise' -CommitSha $sha
        Assert-True ($info.PrepareCapture.sha256Checksum -match '^[0-9a-f]{64}$' -and $info.UpdateWindows.sha256Checksum -match '^[0-9a-f]{64}$') 'de preflight rekent de controlesommen van beide scripts'
    }

    # --- De versies in de galleries ---

    $versionConfig = Read-ImageConfig -Path 'image/config/rise-test.json' -CheckPacks
    $versionScripts = Get-VmBuildScriptInfo -RepositoryRoot $script:Repo -Repository 'tinodo/rise' -CommitSha $sha
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    $newParameters = {
        New-ImageBuildParameters -Config $versionConfig -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
            -PayloadScriptSha256 ('b' * 64) -PostPackSteps @() -VmScripts $versionScripts -Now $baseTime
    }

    Invoke-ImageTest -Name 'Versies: de eerste gallery uit de VM met ook de regio van de tweede gallery, de tweede pas daarna uit de eerste versie (Full) als elke doelregio van de eerste Completed meldt, en excludeFromLatest staat aan' -Action {
        New-VmFake -Options @{ RegionExtraPolls = @{ swedencentral = 3 } }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session
        $parameters = & $newParameters
        $parameters.ArtifactTags['rise-source-version'] = '26200.7462.251207'
        $sink = [System.Collections.Generic.List[object]]::new()
        New-VmImageVersion -Session $session -Parameters $parameters -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink
        Assert-Equal 2 $sink.Count 'twee versies'
        Assert-True ((@($sink | Where-Object { $_.Ok -and $_.State -eq 'Succeeded' -and $_.Version -eq '2026.12.2' }).Count) -eq 2) 'beide zijn gelukt'
        $creates = @($script:Vm.VersionArgs)
        Assert-Equal 2 $creates.Count 'twee aanroepen om een versie te maken'
        $first = $creates[0]
        $second = $creates[1]
        $targetRegions = {
            param([object[]] $Arguments)
            $at = [array]::IndexOf($Arguments, '--target-regions')
            $found = @()
            for ($i = $at + 1; $i -lt $Arguments.Count -and $Arguments[$i] -notlike '--*'; $i++) { $found += [string] $Arguments[$i] }
            return $found
        }
        Assert-True ($first -contains '--virtual-machine' -and -not ($first -contains '--image-version')) 'de eerste komt uit de VM'
        Assert-True ((Get-OptionValue -Arguments $first -Name '--virtual-machine') -match '/resourceGroups/rg-riseproof-image-1234567890/providers/Microsoft\.Compute/virtualMachines/vm-risebuild$') 'het ID van de bouw-VM'
        Assert-Equal 'westeurope' (Get-OptionValue -Arguments $first -Name '--location') 'in de regio van de gallery'
        Assert-Equal 'westeurope=1,swedencentral=1' ((& $targetRegions $first) -join ',') 'de bronregio staat in --target-regions (regio=aantal), en ook de regio van de tweede gallery met een replica: Learn eist dat de regio of de replica van de bron en de doelregio dezelfde zijn'
        Assert-Equal 'true' (Get-OptionValue -Arguments $first -Name '--exclude-from-latest') 'excludeFromLatest tot de tests slagen'
        Assert-True ($first -contains '--no-wait') 'de aanroep wacht niet; de pipeline leest de staat zelf'
        foreach ($tag in @('rise-owner=rise', "rise-commit=$sha", 'rise-image-version=2026.12.2', 'rise-windows=MicrosoftWindowsDesktop/windows-11/win11-25h2-ent', 'rise-source-version=26200.7462.251207')) {
            Assert-True ($first -contains $tag) "de tag $tag staat op de versie"
        }
        Assert-True ($second -contains '--image-version' -and -not ($second -contains '--virtual-machine')) 'de tweede komt uit de eerste versie'
        Assert-True ((Get-OptionValue -Arguments $second -Name '--image-version') -match '/resourceGroups/rg-rise-gallery-primary/providers/Microsoft\.Compute/galleries/rise_exam_primary/images/rise-win11-exam/versions/2026\.12\.2$') 'het ID van de eerste versie'
        Assert-Equal 'Full' (Get-OptionValue -Arguments $second -Name '--replication-mode') 'replicatiemodus Full'
        Assert-Equal 'swedencentral' (Get-OptionValue -Arguments $second -Name '--location') 'in de regio van de tweede gallery'
        Assert-Equal 'swedencentral=1' ((& $targetRegions $second) -join ',') 'de regio van de tweede gallery'
        Assert-Equal 'true' (Get-OptionValue -Arguments $second -Name '--exclude-from-latest') 'ook de tweede krijgt excludeFromLatest'
        $createIndexes = @(0..($script:Calls.Count - 1) | Where-Object { $script:Calls[$_] -eq 'sig image-version create' })
        $shows = @(($createIndexes[0] + 1)..($createIndexes[1] - 1) | Where-Object { $script:Calls[$_] -eq 'sig image-version show' })
        Assert-True ($shows.Count -ge 5) "de tweede wordt pas gemaakt als elke doelregio van de eerste Completed meldt, ook de regio die later klaar is ($($shows.Count) keer gelezen)"
        Assert-True (($session.Notes -join ' ') -match 'extra replica \(1\) in swedencentral') 'de samenvatting noemt de extra replica van de eerste versie'
        Assert-True ($session.Warnings.Count -eq 0) 'zonder waarschuwing'
    }

    # De referentiebouw (rise-exam-reference.json) heeft een gallery met twee doelregio's: de versie komt uit de VM en repliceert zelf naar beide regio's, er is geen tweede gallery om naar te kopieren.
    Invoke-ImageTest -Name 'Versies: de referentiebouw (een gallery met twee doelregio''s): een versie uit de VM met westeurope=3 en swedencentral=1 in --target-regions, klaar als beide regio''s Completed melden, zonder tweede versie en zonder extra replica; een regio die niet klaar komt, laat de build mislukken' -Action {
        $reference = Read-ImageConfig -Path 'image/config/rise-exam-reference.json' -CheckPacks
        $referenceParameters = {
            New-ImageBuildParameters -Config $reference -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.16' -ManifestJson $manifest `
                -PayloadScriptSha256 ('b' * 64) -PostPackSteps @() -VmScripts $versionScripts -Now $baseTime
        }
        New-VmFake -Options @{ RegionExtraPolls = @{ swedencentral = 3 } }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session
        $parameters = & $referenceParameters
        Assert-Equal 1 @($parameters.Galleries).Count 'een gallery om uit te rollen: de regio''s zijn doelregio''s van de versie, geen eigen galleries'
        Assert-Equal 'westeurope' ([string] @($parameters.Galleries[0].Parameters.location)[0]) 'de gallery staat in westeurope'
        Assert-Equal 'westeurope=3,swedencentral=1' (@($parameters.TargetGalleries[0].targetRegions | ForEach-Object { "$($_.name)=$($_.replicaCount)" }) -join ',') 'de doelregio''s uit de configuratie, in die volgorde'
        Assert-Equal 'SCSI,NVMe' (@($parameters.Galleries[0].Parameters.diskControllerFeatures)[0]['value']) 'de definitie krijgt de feature voor NVMe'
        $sink = [System.Collections.Generic.List[object]]::new()
        New-VmImageVersion -Session $session -Parameters $parameters -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink
        Assert-True ($sink.Count -eq 1 -and $sink[0].Ok -and $sink[0].State -eq 'Succeeded' -and $sink[0].Version -eq '2026.12.16') 'een versie, gelukt'
        $creates = @($script:Vm.VersionArgs)
        Assert-Equal 1 $creates.Count 'een aanroep om een versie te maken'
        $regions = @()
        $at = [array]::IndexOf($creates[0], '--target-regions')
        for ($i = $at + 1; $i -lt $creates[0].Count -and $creates[0][$i] -notlike '--*'; $i++) { $regions += [string] $creates[0][$i] }
        Assert-Equal 'westeurope=3,swedencentral=1' ($regions -join ',') 'beide doelregio''s met hun aantal replica''s, de regio van de bouw-VM erbij'
        Assert-True ($creates[0] -contains '--virtual-machine' -and -not ($creates[0] -contains '--image-version')) 'de versie komt uit de VM'
        Assert-Equal 'westeurope' (Get-OptionValue -Arguments $creates[0] -Name '--location') 'in de regio van de gallery'
        Assert-Equal 'true' (Get-OptionValue -Arguments $creates[0] -Name '--exclude-from-latest') 'excludeFromLatest tot de tests slagen'
        $createIndex = @(0..($script:Calls.Count - 1) | Where-Object { $script:Calls[$_] -eq 'sig image-version create' })[0]
        $shows = @(($createIndex + 1)..($script:Calls.Count - 1) | Where-Object { $script:Calls[$_] -eq 'sig image-version show' })
        Assert-True ($shows.Count -ge 5) "de build wacht tot ook swedencentral Completed meldt, niet alleen de versie Succeeded ($($shows.Count) keer gelezen)"
        Assert-True (($session.Notes -join ' ') -notmatch 'extra replica') 'geen extra replica: beide regio''s staan in de configuratie'
        Assert-Equal 0 $session.Warnings.Count 'zonder waarschuwing'

        # Een regio die nooit Completed meldt, laat de build mislukken, ook als de versie zelf Succeeded is.
        New-VmFake -Options @{ RegionExtraPolls = @{ swedencentral = 100000 } }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session -BuildMinutes 30
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session $session -Parameters (& $referenceParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'niet klaar binnen de wachttijd' 'swedencentral die niet klaar komt'
        Assert-Equal 1 @($script:Vm.VersionArgs).Count 'er is geen tweede versie gemaakt'
        Assert-True ($sink.Count -eq 1 -and -not $sink[0].Ok) 'de versie staat als niet gelukt in de lijst voor de samenvatting'
    }

    Invoke-ImageTest -Name 'Versies: een versie die Failed raakt, niet gemaakt kan worden of niet op tijd klaar is stopt de build zonder tweede capture; zonder replicatiestatus is een bronversie niet klaar en een versie zonder kopie een waarschuwing' -Action {
        New-VmFake -Options @{ VersionFails = 'rise_exam_primary' }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session $session -Parameters (& $newParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'niet gelukt: staat Failed' 'een mislukte versie'
        Assert-Equal 1 @($script:Vm.VersionArgs).Count 'er komt geen tweede versie'
        Assert-True ($sink.Count -eq 1 -and -not $sink[0].Ok -and $sink[0].State -eq 'Failed') 'de mislukte versie staat in de lijst voor de samenvatting'

        New-VmFake -Options @{ VersionCreateFails = 'rise_exam_primary' }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session (New-Session) -Parameters (& $newParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'kon niet worden gemaakt' 'de aanroep zelf mislukt'
        Assert-Equal 'niet gestart' $sink[0].State 'de staat in de samenvatting'

        New-VmFake -Options @{ VersionPolls = 100000 }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session -BuildMinutes 60
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session $session -Parameters (& $newParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'niet klaar binnen de wachttijd.*niet annuleren' 'een versie die te lang duurt'

        # Een regio die nooit Completed meldt, houdt de kopie tegen, ook als de versie zelf Succeeded is.
        New-VmFake -Options @{ RegionExtraPolls = @{ swedencentral = 100000 } }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session -BuildMinutes 30
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session $session -Parameters (& $newParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'niet klaar binnen de wachttijd.*swedencentral Replicating' 'een regio die niet klaar komt'
        Assert-Equal 1 @($script:Vm.VersionArgs).Count 'er is geen tweede versie gemaakt'

        # Geen replicatiestatus voor een bronversie is niet klaar: geen waarschuwing waarmee de pipeline toch kopieert.
        New-VmFake -Options @{ ReplicationNotReported = $true }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session -BuildMinutes 30
        $sink = [System.Collections.Generic.List[object]]::new()
        Assert-Failure -Action { New-VmImageVersion -Session $session -Parameters (& $newParameters) -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink } 'Azure meldde geen replicatiestatus.*kopieert de pipeline niet' 'een bronversie zonder replicatiestatus'
        Assert-Equal 1 @($script:Vm.VersionArgs).Count 'er is geen tweede versie gemaakt'
        Assert-Equal 0 $session.Warnings.Count 'en het is geen waarschuwing met doorgaan'
        Assert-True ($sink.Count -eq 1 -and -not $sink[0].Ok) 'de eerste versie staat als niet gelukt in de lijst voor de samenvatting'

        # Een versie waar geen kopie van komt (een gallery), meldt Azure geen status, dan blijft het een waarschuwing.
        New-VmFake -Options @{ ReplicationNotReported = $true }
        Set-FakeAz
        $script:Vm.Generalized = $true
        $session = New-Session
        $single = & $newParameters
        $single.TargetGalleries = @($single.TargetGalleries[0])
        $single.Galleries = @($single.Galleries[0])
        $sink = [System.Collections.Generic.List[object]]::new()
        New-VmImageVersion -Session $session -Parameters $single -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $sink
        Assert-Equal 1 @($sink | Where-Object { $_.Ok }).Count 'zonder replicatiestatus telt Succeeded voor een versie zonder kopie'
        Assert-True (($session.Warnings -join ' ') -match 'geen replicatiestatus') 'met een waarschuwing'
        $singleRegions = @($script:Vm.VersionArgs[0] | Where-Object { $_ -like '*=*' -and $_ -match '^[a-z]+=[0-9]+$' })
        Assert-Equal 'westeurope=1' ($singleRegions -join ',') 'zonder tweede gallery geen extra regio'

        New-VmFake
        Set-FakeAz
        $script:Vm.Generalized = $true
        $wrong = & $newParameters
        $wrong.TargetGalleries[0].targetRegions = @([ordered]@{ name = 'northeurope'; replicaCount = 1 })
        Assert-Failure -Action { New-VmImageVersion -Session (New-Session) -Parameters $wrong -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink ([System.Collections.Generic.List[object]]::new()) } 'thuisregio van de bron' 'de regio van de bouw-VM moet in de doelregio''s staan'
        Assert-Equal 0 @($script:Vm.VersionArgs).Count 'er is niets gemaakt'

        # Een latere gallery met meer doelregio's: elke daarvan komt als replica in de eerste versie, zonder dubbelen.
        New-VmFake
        Set-FakeAz
        $script:Vm.Generalized = $true
        $wide = & $newParameters
        $wide.TargetGalleries[1].targetRegions = @([ordered]@{ name = 'swedencentral'; replicaCount = 2 }, [ordered]@{ name = 'westeurope'; replicaCount = 1 }, [ordered]@{ name = 'northeurope'; replicaCount = 1 })
        $wideSink = [System.Collections.Generic.List[object]]::new()
        New-VmImageVersion -Session (New-Session) -Parameters $wide -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $wideSink
        $wideRegions = @(); $wideAt = [array]::IndexOf($script:Vm.VersionArgs[0], '--target-regions')
        for ($i = $wideAt + 1; $i -lt $script:Vm.VersionArgs[0].Count -and $script:Vm.VersionArgs[0][$i] -notlike '--*'; $i++) { $wideRegions += [string] $script:Vm.VersionArgs[0][$i] }
        Assert-Equal 'westeurope=1,swedencentral=1,northeurope=1' ($wideRegions -join ',') 'de eerste versie heeft een replica in elke doelregio van de tweede gallery, zonder dubbelen en met de eigen aantallen van de eerste gallery'

        # Drie galleries: alleen de eerste versie is een bron, de tweede en de derde komen allebei uit die eerste versie.
        New-VmFake
        Set-FakeAz
        $script:Vm.Generalized = $true
        $three = & $newParameters
        $three.Galleries = @($three.Galleries) + @([pscustomobject]@{ Name = 'rise_exam_third'; ResourceGroup = 'rg-rise-gallery-third'; Parameters = [ordered]@{ location = 'northeurope' } })
        $three.TargetGalleries = @($three.TargetGalleries) + @([ordered]@{ name = 'rise_exam_third'; resourceGroup = 'rg-rise-gallery-third'; targetRegions = @([ordered]@{ name = 'northeurope'; replicaCount = 1 }) })
        $threeSink = [System.Collections.Generic.List[object]]::new()
        New-VmImageVersion -Session (New-Session) -Parameters $three -ImageDefinition 'rise-win11-exam' -ExcludeFromLatest $true -WaitMinutes 30 -Sink $threeSink
        Assert-Equal 3 $threeSink.Count 'drie versies'
        $threeCreates = @($script:Vm.VersionArgs)
        Assert-True ($threeCreates[0] -contains '--virtual-machine') 'de eerste komt uit de VM'
        foreach ($copy in @($threeCreates[1], $threeCreates[2])) {
            Assert-True (($copy -contains '--image-version') -and ((Get-OptionValue -Arguments $copy -Name '--image-version') -match 'rise_exam_primary')) 'de tweede en de derde komen uit de eerste versie'
        }
        $threeRegions = @(); $threeAt = [array]::IndexOf($threeCreates[0], '--target-regions')
        for ($i = $threeAt + 1; $i -lt $threeCreates[0].Count -and $threeCreates[0][$i] -notlike '--*'; $i++) { $threeRegions += [string] $threeCreates[0][$i] }
        Assert-Equal 'westeurope=1,swedencentral=1,northeurope=1' ($threeRegions -join ',') 'de eerste versie heeft een replica in de regio van elke latere gallery'

        $ok = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = 'Completed'; Regions = @{ westeurope = 'Completed'; swedencentral = 'Completed' } }
        Assert-True (Get-AzImageVersionVerdict -State $ok -TargetRegion @('westeurope', 'swedencentral')).Ok 'alle regio''s Completed'
        $half = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = 'InProgress'; Regions = @{ westeurope = 'Completed'; swedencentral = 'Replicating' } }
        Assert-True (-not (Get-AzImageVersionVerdict -State $half -TargetRegion @('westeurope', 'swedencentral')).Done) 'een regio die nog repliceert is niet klaar'
        $creating = [pscustomobject]@{ Provisioning = 'Creating'; Replication = ''; Regions = @{} }
        Assert-True (-not (Get-AzImageVersionVerdict -State $creating -TargetRegion @('westeurope')).Done) 'Creating is niet klaar'
        $regionFailed = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = 'InProgress'; Regions = @{ westeurope = 'Completed'; swedencentral = 'Failed' } }
        $verdict = Get-AzImageVersionVerdict -State $regionFailed -TargetRegion @('westeurope', 'swedencentral')
        Assert-True ($verdict.Done -and $verdict.Failed -and -not $verdict.Ok) 'een mislukte regio is een eindstaat en geen succes'

        # De strenge variant voor een bronversie (RequireReport): elke doelregio uitdrukkelijk Completed, geen status is niet klaar.
        $noStatus = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = ''; Regions = @{} }
        Assert-True ((Get-AzImageVersionVerdict -State $noStatus -TargetRegion @('westeurope')).Ok) 'zonder strengheid telt Succeeded zonder status (een versie zonder kopie)'
        Assert-True (-not (Get-AzImageVersionVerdict -State $noStatus -TargetRegion @('westeurope') -RequireReport).Done) 'een bronversie zonder status is niet klaar'
        $onlyTotal = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = 'Completed'; Regions = @{} }
        Assert-True (-not (Get-AzImageVersionVerdict -State $onlyTotal -TargetRegion @('westeurope') -RequireReport).Done) 'de samengevatte staat zonder de regio''s is voor een bronversie niet genoeg'
        $oneMissing = [pscustomobject]@{ Provisioning = 'Succeeded'; Replication = 'Completed'; Regions = @{ westeurope = 'Completed' } }
        Assert-True (-not (Get-AzImageVersionVerdict -State $oneMissing -TargetRegion @('westeurope', 'swedencentral') -RequireReport).Done) 'een doelregio die niet in de lijst staat, is niet klaar'
        Assert-True ((Get-AzImageVersionVerdict -State $ok -TargetRegion @('westeurope', 'swedencentral') -RequireReport).Ok) 'alle doelregio''s Completed is wel klaar'
    }

    Invoke-ImageTest -Name 'Bouw-VM: het beveiligingstype is standaard (geen Trusted Launch) en de Marketplace-versie is exact en Gen2' -Action {
        New-VmFake
        Set-FakeAz
        $session = New-Session
        Assert-Equal 'standaard' (Assert-VmStandardSecurity -Session $session) 'zonder securityProfile'
        New-VmFake -Options @{ SecurityType = 'Standard' }
        Set-FakeAz
        Assert-Equal 'standaard' (Assert-VmStandardSecurity -Session (New-Session)) 'expliciet Standard'
        New-VmFake -Options @{ SecurityType = 'TrustedLaunch' }
        Set-FakeAz
        Assert-Failure -Action { Assert-VmStandardSecurity -Session (New-Session) } 'TrustedLaunch.*TrustedLaunchByDefaultPreview' 'een Trusted Launch-VM past niet bij de imagedefinitie en stopt de build'
        New-VmFake -Options @{ SecurityType = 'ERROR' }
        Set-FakeAz
        Assert-Failure -Action { Assert-VmStandardSecurity -Session (New-Session) } 'niet te lezen.*bouwt niet verder' 'een beveiligingstype dat niet te lezen is stopt de build (fail closed), het is geen waarschuwing'

        New-VmFake
        Set-FakeAz
        Assert-Equal '26200.7462.251207' (Get-MarketplaceImageVersion -Windows $versionConfig.windows -Location 'westeurope') 'de exacte versie voor latest'
        $call = @($script:CallArgs[[array]::IndexOf(@($script:Calls), 'vm image show')])
        Assert-Equal 'MicrosoftWindowsDesktop:windows-11:win11-25h2-ent:latest' (Get-OptionValue -Arguments $call -Name '--urn') 'de urn uit de configuratie'
        New-VmFake -Options @{ Generation = 'V1' }
        Set-FakeAz
        Assert-Failure -Action { Get-MarketplaceImageVersion -Windows $versionConfig.windows -Location 'westeurope' } 'niet uitdrukkelijk Gen2.*V1' 'een Gen1-image'
        New-VmFake -Options @{ Generation = '' }
        Set-FakeAz
        Assert-Failure -Action { Get-MarketplaceImageVersion -Windows $versionConfig.windows -Location 'westeurope' } 'niet uitdrukkelijk Gen2.*niet gemeld' 'een lege hyperVGeneration is een fout, geen Gen2 bij gebrek aan beter'
    }

    # --- De hele run via de orchestrator ---

    $postPack = @(Read-PostPackStep -RepositoryRoot $script:Repo -Repository 'tinodo/rise' -CommitSha $sha)
    $expectedSteps = New-ImageBuildParameters -Config $versionConfig -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
        -PayloadScriptSha256 ('b' * 64) -PostPackSteps $postPack -VmScripts $versionScripts -Now $baseTime

    Invoke-ImageTest -Name 'Run (vm): de hele build zonder Image Builder en zonder opslag, stappen in de volgorde van besluit 13, de VM weg voor de metadata, geen ID''s of wachtwoord' -Action {
        $run = Invoke-VmRun -Name 'ok'
        Assert-Equal '' $run.Error 'de build slaagt'
        $calls = @($script:Calls)
        Assert-Equal 0 @($calls | Where-Object { $_ -like 'image builder*' }).Count 'geen opdracht voor Image Builder'
        Assert-Equal 0 @($script:CallArgs | Where-Object { (@($_) -join ' ') -match '(?i)storage|blob|--script-uri|--output-blob-uri|--error-blob-uri|file share' }).Count 'geen opdracht met een opslagonderdeel of een URL voor een Run Command'

        $names = @($script:Vm.Deployments | ForEach-Object { $_.Name })
        Assert-Equal 3 $names.Count 'drie uitrollen: twee galleries en de bouw-VM'
        Assert-True ($names -contains 'rise-buildvm-1234567890') 'de bouw-VM'
        Assert-True (@($names | Where-Object { $_ -match 'aibnet|template' }).Count -eq 0) 'geen bouwnetwerk en geen sjabloon'
        $buildDeployment = @($script:Vm.Deployments | Where-Object { $_.Name -eq 'rise-buildvm-1234567890' })[0]
        Assert-Equal $runGroup $buildDeployment.Group 'de bouw-VM staat in de groep van de run'
        Assert-Equal '26200.7462.251207' $buildDeployment.Parameters.imageVersion.value 'met de exacte versie van de Marketplace'
        Assert-Equal 3 @($calls | Where-Object { $_ -eq 'deployment group validate' }).Count 'elke uitrol is eerst gevalideerd'

        $firstGroupCreate = [array]::IndexOf($calls, 'group create')
        $shown = @(for ($i = 0; $i -lt $firstGroupCreate; $i++) { if ($calls[$i] -eq 'group show') { Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--name' } })
        Assert-True (($shown | Sort-Object) -join ',' -eq 'rg-rise-gallery-primary,rg-rise-gallery-standby') 'alleen de groepen van de galleries worden gecontroleerd; er is geen bouwnetwerk'
        Assert-Equal 2 @($calls | Where-Object { $_ -eq 'provider show' }).Count 'twee providers: Compute en Network'
        $order = @('group create', 'vm image show', 'deployment group create', 'vm get-instance-view', 'vm run-command create', 'vm deallocate', 'vm generalize', 'sig image-version create', 'vm delete', 'sig image-version update')
        $at = -1
        foreach ($command in $order) {
            $next = [array]::IndexOf($calls, $command, $at + 1)
            Assert-True ($next -gt $at) "$command komt na de vorige stap van de volgorde"
            $at = $next
        }
        $lastCreate = [array]::LastIndexOf($calls, 'sig image-version create')
        Assert-True ([array]::IndexOf($calls, 'vm delete', $lastCreate) -gt $lastCreate) 'de bouw-VM gaat weg nadat de laatste versie is gemaakt en voor de metadata'

        $expectedLabels = [System.Collections.Generic.List[string]]::new()
        foreach ($step in @($expectedSteps.Steps) + @($expectedSteps.MarkSteps) + @($expectedSteps.CaptureSteps)) {
            switch ([string] $step['type']) {
                'WindowsUpdate' { $expectedLabels.Add('windows-update, pass 1'); $expectedLabels.Add('windows-update, pass 2') }
                'WindowsRestart' { }
                default { $expectedLabels.Add([string] $step['name']) }
            }
        }
        $executed = @($script:Vm.Executed | Where-Object { $_ -ne 'boottijd' -and $_ -notlike 'mappen van extensies*' })
        Assert-Equal ($expectedLabels -join ' > ') ($executed -join ' > ') 'de Run Commands volgen de stappen van het Bicep-sjabloon, daarna de fase Mark, het bouwaccount en de fase Capture van Prepare-Capture (met een eigen File-stap voor elke fase)'
        Assert-Equal 2 @($expectedSteps.MarkSteps).Count 'de fase Mark is een File-stap en een PowerShell-stap'
        Assert-Equal 'file-prepare-capture-mark,prepare-capture-mark,remove-build-account,file-prepare-capture,prepare-capture' ((@($expectedSteps.MarkSteps) + @($expectedSteps.CaptureSteps) | ForEach-Object { [string] $_['name'] }) -join ',') 'de volgorde van de vastlegfase: Mark (twee stappen), dan na de herstart het bouwaccount en Capture (twee stappen)'
        foreach ($tail in 'install-shell', 'build-policy', 'install-first-boot', 'lockdown') {
            Assert-True (($executed -join ' ') -match $tail.Substring(0, 5)) "de stap na de pakketten $tail draait"
        }
        $restartSteps = @(@($expectedSteps.Steps) | Where-Object { [string] $_['type'] -eq 'WindowsRestart' }).Count
        Assert-Equal ($restartSteps + 2) $script:Vm.Restarts 'de herstarten van de stappen, een herstart na de eerste Windows Update-pas en een herstart voor het vastleggen'
        Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes 'elke Run Command is na het lezen verwijderd'
        Assert-Equal 0 @($script:Vm.RunCommands.Keys).Count 'er staat er geen meer op de VM'
        Assert-True ($script:Vm.ScriptTexts.Count -eq $script:Vm.RunCreates -and (@($script:Vm.ScriptTexts | Where-Object { $_ -match '(?i)core\.windows\.net|[?&]s[i]g=|blob' }).Count -eq 0)) 'geen script wijst naar opslag'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'

        $summary = $run.Summary
        Assert-True ($summary -match 'RISE-BUDGET vms=1 eur=\d+\.\d\d') 'de telling voor het gedeelde budget'
        Assert-True ($summary.Contains('2026.12.2') -and $summary.Contains('26200.7462.251207')) 'de versie en de exacte versie van de bron'
        Assert-True ($summary -match 'Bouwmethode \| vm') 'de bouwmethode'
        Assert-True ($summary -notmatch 'Naam van de staging|IT_rg|Resources in de staging') 'geen gegevens van een staging-groep'
        Assert-True ($summary -match 'Run Commands: \d+, elk na het lezen verwijderd') 'de notitie over de Run Commands'
        $rowHerstart = $summary.IndexOf('| herstart-voor-vastleggen |')
        Assert-True ($rowHerstart -ge 0 -and $summary -match '\| herstart-voor-vastleggen \| \d+(\.\d+)? minuten \|') 'de herstart voor het vastleggen staat als aparte regel in de tijdenlijst van de samenvatting'
        Assert-True ($rowHerstart -lt $summary.IndexOf('| extensies-voor-sysprep |') -and $summary.IndexOf('| extensies-voor-sysprep |') -lt $summary.IndexOf('| file-prepare-capture |')) 'in de volgorde van de run: de herstart, de extensies, Prepare-Capture'
        $rowMark = $summary.IndexOf('| prepare-capture-mark |')
        Assert-True ($summary.IndexOf('| file-prepare-capture-mark |') -gt $summary.IndexOf('| lockdown |') -and $rowMark -gt $summary.IndexOf('| file-prepare-capture-mark |') -and $rowMark -lt $rowHerstart) 'de fase Mark staat in de tijdenlijst na de lockdown en voor de herstart'
        Assert-True ($summary -match '### Uitvoer van Prepare-Capture\.ps1, fase Mark \(laatste 25 regels' -and $summary -match '(?m)^    RISE-MARK \{"ok":true,"marked":true\}$') 'de samenvatting toont de uitvoer van de fase Mark, ook nu de run slaagde'
        Assert-True ($summary.IndexOf('fase Mark (laatste 25 regels') -lt $summary.IndexOf('fase Capture (laatste 25 regels')) 'eerst de uitvoer van de fase Mark, dan die van de fase Capture'
        Assert-True ($summary -match '- Herstart van de bouw-VM voor het vastleggen: \d+(\.\d+)? minuten') 'en de notitie met de duur'
        Assert-True ($summary -match 'Versie in rise_exam_primary \| 2026\.12\.2 \(Succeeded\)' -and $summary -match 'Versie in rise_exam_standby \| 2026\.12\.2 \(Succeeded\)') 'beide versies'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'
        $generated = $script:Vm.Passwords[0]
        Assert-True ($generated.Length -ge 24) 'er was een willekeurig wachtwoord'
        Assert-True (-not ($summary + $run.Output).Contains($generated)) 'het wachtwoord staat niet in de samenvatting en het log'
        $leftover = @(Get-ChildItem -LiteralPath $run.Directory -Recurse -File -ErrorAction SilentlyContinue | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw).Contains($generated) })
        Assert-Equal 0 $leftover.Count 'het wachtwoord staat in geen bestand in de werkmap'
        $metadata = @($script:CallArgs | Where-Object { $_ -contains 'update' -and ($_ -join ' ') -match 'endOfLifeDate' })
        Assert-Equal 2 $metadata.Count 'een einddatum per gallery'
    }

    Invoke-ImageTest -Name 'Run (vm): bij elke fout gaat de bouw-VM weg, wordt er niets onbedoeld vastgelegd, en staat de fout zonder ID''s of wachtwoord in de samenvatting' -Action {
        $cases = @(
            @{ Name = 'f1'; Why = 'een stap faalt'; Option = @{ FailLabel = 'install-packs' }; Pattern = 'install-packs'; VmMade = $true; Deallocate = 0; Creates = 0 },
            @{ Name = 'f2'; Why = 'een stap hangt'; Option = @{ NeverTerminal = 'install-packs' }; Pattern = 'install-packs'; VmMade = $true; Deallocate = 0; Creates = 0 },
            @{ Name = 'f3'; Why = 'een beleid zet extensies steeds terug'; Option = @{ Reappear = 99 }; Pattern = 'steeds terug'; VmMade = $true; Deallocate = 0; Creates = 0 },
            @{ Name = 'f4'; Why = 'sysprep meldt niet ok'; Option = @{ Capture = 'notok' }; Pattern = 'RISE-CAPTURE'; VmMade = $true; Deallocate = 0; Creates = 0 },
            @{ Name = 'f5'; Why = 'de eerste versie wordt Failed'; Option = @{ VersionFails = 'rise_exam_primary' }; Pattern = 'niet gelukt'; VmMade = $true; Deallocate = 1; Creates = 1 },
            @{ Name = 'f6'; Why = 'de tweede gallery kan niet worden gemaakt'; Option = @{ VersionCreateFails = 'rise_exam_standby' }; Pattern = 'kon niet worden gemaakt'; VmMade = $true; Deallocate = 1; Creates = 2 },
            @{ Name = 'f7'; Why = 'de bouw-VM heeft Trusted Launch gekregen'; Option = @{ SecurityType = 'TrustedLaunch' }; Pattern = 'beveiligingstype TrustedLaunch'; VmMade = $true; Deallocate = 0; Creates = 0 },
            @{ Name = 'f8'; Why = 'de Marketplace-image is Gen1'; Option = @{ Generation = 'V1' }; Pattern = 'niet uitdrukkelijk Gen2'; VmMade = $false; Deallocate = 0; Creates = 0 },
            @{ Name = 'f9'; Why = 'de validatie van de bouw-VM faalt'; Option = @{ ValidateFails = 'rise-buildvm-1234567890' }; Pattern = 'rise-buildvm-1234567890|InvalidTemplate'; VmMade = $false; Deallocate = 0; Creates = 0 }
        )
        foreach ($case in $cases) {
            $run = Invoke-VmRun -Name $case.Name -Option $case.Option
            $text = $run.Summary + $run.Output
            Assert-True ($run.Error -match $case.Pattern) "$($case.Why): de run faalt met de reden (fout: '$($run.Error)')"
            Assert-True (-not $script:Vm.Exists) "$($case.Why): de bouw-VM is weg"
            Assert-Equal $(if ($case.VmMade) { 1 } else { 0 }) @($script:Vm.Passwords).Count "$($case.Why): de bouw-VM is wel of niet gemaakt"
            Assert-Equal $case.Deallocate $script:Vm.DeallocateCalls "$($case.Why): aantal keer deallocate"
            Assert-Equal $case.Creates @($script:Calls | Where-Object { $_ -eq 'sig image-version create' }).Count "$($case.Why): aantal versies dat is aangemaakt of geprobeerd"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -eq 'sig image-version update' }).Count "$($case.Why): geen metadata op versies van een mislukte run"
            Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes "$($case.Why): elke Run Command is verwijderd, ook de hangende"
            Assert-True ($run.Summary -match '\| Resultaat \| mislukt \|') "$($case.Why): de samenvatting zegt mislukt"
            Assert-True ($run.Summary -match "RISE-BUDGET vms=$(if ($case.VmMade) { 1 } else { 0 }) ") "$($case.Why): de VM telt mee voor het budget als hij is gemaakt"
            Assert-True (-not (Test-TextContainsGuid -Text $text)) "$($case.Why): geen ID's"
            if ($case.VmMade) { Assert-True (-not $text.Contains($script:Vm.Passwords[0])) "$($case.Why): geen wachtwoord" }
            Assert-Equal 0 @(Get-ChildItem -LiteralPath $run.Directory -Filter 'rise-buildvm-*.parameters.json' -ErrorAction SilentlyContinue).Count "$($case.Why): het parameterbestand met het wachtwoord is verwijderd"
        }
        $run = Invoke-VmRun -Name 'f6b' -Option @{ VersionCreateFails = 'rise_exam_standby' }
        Assert-True ($run.Summary -match 'Versie in rise_exam_primary \| 2026\.12\.2 \(Succeeded\)') 'de eerste versie staat in de samenvatting, ook als de tweede mislukt'
        Assert-True ($run.Summary -match 'Versie in rise_exam_standby \| 2026\.12\.2 \(niet gestart\)') 'de tweede staat als niet gestart'
    }

    Invoke-ImageTest -Name 'Stapfout: alleen een stap die klaar is en een afsluitcode gaf, is een stapfout; een onderbreking, een tijdslimiet, een Run Command die niet start en het lezen van de boottijd zijn fouten van de omgeving' -Action {
        $cases = @(
            @{ Options = @{ FailLabel = 'proef' }; Typed = $true },
            @{ Options = @{ MissingExit = 'proef' }; Typed = $false },
            @{ Options = @{ InterruptLabel = 'proef' }; Typed = $false },
            @{ Options = @{ NeverTerminal = 'proef' }; Typed = $false },
            @{ Options = @{ CreateFails = 'proef' }; Typed = $false })
        foreach ($case in $cases) {
            New-VmFake -Options $case.Options
            Set-FakeAz
            $session = New-Session
            $record = $null
            try { [void] (Invoke-VmScript -Session $session -Label 'proef' -Line @('Write-Output 1') -MaxMinutes 2) } catch { $record = $_ }
            Assert-True ($null -ne $record) "er is een fout bij $(($case.Options.Keys) -join ',')"
            $failure = Get-VmStepFailure -ErrorRecord $record
            Assert-Equal $case.Typed ($null -ne $failure) "een stapfout of een fout van de omgeving bij $(($case.Options.Keys) -join ',')"
            if ($case.Typed) {
                Assert-Equal 'proef' $failure.Label 'de stapfout draagt het label'
                Assert-Equal '1' $failure.ExitCode 'en de afsluitcode'
                Assert-True ($failure.Tail -contains 'FOUT: de stap faalde') 'en de laatste regels van de VM'
                Assert-True ($record.Exception.Message -match 'Stap proef is mislukt: staat Failed, afsluitcode 1, EXIT=1') 'de melding is dezelfde als voorheen'
            }
        }
        # Diagnosemodus: een Run Command die klaar is maar waarvan de uitvoer niet met EXIT= eindigt, is een stapfout (uitvoer onvolledig),
        # tenzij de boottijd veranderd is: dan is de VM herstart en is het een fout van de omgeving.
        foreach ($case in @(@{ Options = @{ MissingExit = 'proef' }; Typed = $true }, @{ Options = @{ MissingExit = 'proef'; UnplannedRestartBefore = 'proef' }; Typed = $false }, @{ Options = @{ InterruptLabel = 'proef' }; Typed = $false })) {
            New-VmFake -Options $case.Options
            Set-FakeAz
            $session = New-Session
            $session.Diagnose = $true
            $session.BootTime = Get-VmBootTime -Session $session
            $record = $null
            try { [void] (Invoke-VmScript -Session $session -Label 'proef' -Line @('Write-Output 1') -MaxMinutes 2) } catch { $record = $_ }
            Assert-True ($null -ne $record) "er is een fout in de diagnosemodus bij $(($case.Options.Keys | Sort-Object) -join ',')"
            $failure = Get-VmStepFailure -ErrorRecord $record
            Assert-Equal $case.Typed ($null -ne $failure) "diagnosemodus: stapfout of fout van de omgeving bij $(($case.Options.Keys | Sort-Object) -join ',')"
            if ($case.Typed) {
                Assert-Equal 'uitvoer onvolledig' $failure.Reason 'de reden'
                Assert-Equal '0' $failure.ExitCode 'met de exitCode van de Run Command'
                Assert-True ($record.Exception.Message -match 'uitvoer onvolledig: de uitvoer eindigt niet met EXIT=<code> \(staat Succeeded, exitCode 0 van de Run Command\); de VM is niet herstart') 'de melding noemt de staat en de exitCode van de Run Command'
            }
            else {
                Assert-True ($record.Exception.Message -match 'onderbroken: de uitvoer eindigt niet met EXIT=<code> \(staat \w+, exitCode \S+ van de Run Command\)') 'een fout van de omgeving noemt ook de exitCode'
            }
        }
        New-VmFake -Options @{ FailLabel = 'boottijd' }
        Set-FakeAz
        $session = New-Session
        $record = $null
        try { [void] (Get-VmBootTime -Session $session) } catch { $record = $_ }
        Assert-True ($null -ne $record -and $null -eq (Get-VmStepFailure -ErrorRecord $record)) 'het lezen van de boottijd mislukt als fout van de omgeving'
        $plain = $null
        try { throw 'gewoon' } catch { $plain = $_ }
        Assert-True ($null -eq (Get-VmStepFailure -ErrorRecord $plain)) 'een gewone fout is geen stapfout'
    }

    $diagnoseConfig = Set-FixtureConfig -Name 'rise-diagnose' -Change { param($c) $c.buildVm | Add-Member -NotePropertyName 'continueAfterStepFailure' -NotePropertyValue $true }

    Invoke-ImageTest -Name 'Diagnose: een mislukte stap laat de volgende stappen, het opruimen van het bouwaccount en Prepare-Capture draaien, maar legt niets vast en maakt geen test-VM; de samenvatting noemt alle mislukte stappen' -Action {
        $run = Invoke-VmRun -Name 'dg1' -Config $diagnoseConfig -Option @{ FailLabel = @('install-packs', 'lockdown') }
        Assert-True ($run.Error -match 'De build mislukte in 2 stap\(pen\): install-packs, lockdown\. Er is geen imageversie gemaakt en er komt geen test-VM') "de run eindigt als mislukt en noemt alle mislukte stappen (fout: '$($run.Error)')"
        $expected = [System.Collections.Generic.List[string]]::new()
        foreach ($step in @($expectedSteps.Steps)) {
            switch ([string] $step['type']) {
                'WindowsUpdate' { $expected.Add('windows-update, pass 1'); $expected.Add('windows-update, pass 2') }
                'WindowsRestart' { }
                default { if ([string] $step['name'] -notin 'install-packs', 'lockdown') { $expected.Add([string] $step['name']) } }
            }
        }
        foreach ($step in @($expectedSteps.MarkSteps) + @($expectedSteps.CaptureSteps)) { $expected.Add('diagnose-' + [string] $step['name']) }
        $executed = @($script:Vm.Executed | Where-Object { $_ -ne 'boottijd' -and $_ -notlike 'mappen van extensies*' })
        Assert-Equal ($expected -join ' > ') ($executed -join ' > ') 'de stappen na de fout draaien toch, daarna de fase Mark, het opruimen van het bouwaccount en de fase Capture van Prepare-Capture met het label diagnose'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create', 'sig image-version update' }).Count 'geen generalize en geen imageversie'
        Assert-Equal 0 @($script:Vm.Versions.Keys).Count 'er bestaat geen versie'
        Assert-Equal 3 @($script:Vm.Deployments).Count 'alleen de twee galleries en de bouw-VM: er is geen test-VM'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'
        Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes 'elke Run Command is verwijderd'

        $summary = $run.Summary
        Assert-True ($summary -match '\| Resultaat \| mislukt \|') 'de samenvatting zegt mislukt'
        Assert-True ($summary -match '### Mislukte stappen') 'met een blok over de mislukte stappen'
        Assert-True ($summary -match '\| install-packs \| mislukt \| 1 \| +\|') 'de eerste fout, met afsluitcode en zonder opmerking'
        Assert-True ($summary -match '\| lockdown \| mislukt \| 1 \| na eerdere fout uitgevoerd \(alleen diagnose\) \|') 'de tweede fout draaide na een eerdere fout'
        Assert-True ($summary -match '\| file-install-payload-final \| gelukt \| 0 \| na eerdere fout uitgevoerd \(alleen diagnose\) \|') 'een stap die na de fout draaide, staat erbij'
        Assert-True ($summary -match '\| diagnose-prepare-capture \| gelukt \| 0 \| na eerdere fout uitgevoerd \(alleen diagnose\) \|') 'ook Prepare-Capture in de diagnose'
        Assert-True ($summary -notmatch '\| install-payload \| (gelukt|mislukt)') 'een stap voor de eerste fout staat niet in de tabel van de mislukte stappen'
        Assert-True ($summary -match 'Laatste regels van de VM bij stap install-packs:' -and $summary -match '(?m)^    FOUT: de stap faalde$') 'de laatste regels van de VM bij de mislukte stap'
        Assert-True ($summary -match 'Diagnosemodus \(buildVm\.continueAfterStepFailure\)') 'de samenvatting noemt de diagnosemodus'
        Assert-True ($run.Output -match 'Stap install-packs is mislukt \(afsluitcode 1\)\. Diagnosemodus') 'het log noemt de fout en dat de build doorgaat'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s'
        Assert-True (-not ($summary + $run.Output).Contains($script:Vm.Passwords[0])) 'geen wachtwoord'

        # Prepare-Capture zelf mislukt of meldt niet ok: ook dat wordt vastgelegd, zonder iets te publiceren.
        $run = Invoke-VmRun -Name 'dg1b' -Config $diagnoseConfig -Option @{ FailLabel = @('install-packs', 'diagnose-prepare-capture') }
        Assert-True ($run.Error -match 'De build mislukte in 2 stap\(pen\): install-packs, diagnose-prepare-capture\.') "ook een mislukte Prepare-Capture wordt genoemd (fout: '$($run.Error)')"
        $run = Invoke-VmRun -Name 'dg1c' -Config $diagnoseConfig -Option @{ FailLabel = @('install-packs'); Capture = 'notok' }
        Assert-True ($run.Error -match 'De build mislukte in 2 stap\(pen\): install-packs, diagnose-prepare-capture-resultaat\.') "en een Prepare-Capture die geen ok meldt (fout: '$($run.Error)')"
        Assert-Equal 0 $script:Vm.DeallocateCalls 'ook dan geen deallocate'

        # Een fout in de logica van Windows Update (geen resultaatregel) is ook een stapfout.
        $run = Invoke-VmRun -Name 'dg1d' -Config $diagnoseConfig -Option @{ WuNoSentinel = $true }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): windows-update\.') "Windows Update zonder resultaatregel is een stapfout (fout: '$($run.Error)')"
        Assert-True ($script:Vm.Executed -contains 'install-packs' -and $script:Vm.Executed -contains 'diagnose-prepare-capture') 'de stappen na Windows Update draaien toch'
        Assert-True ($run.Summary -match '\| windows-update \| mislukt \| - \| +\|') 'zonder afsluitcode in de tabel'
    }

    Invoke-ImageTest -Name 'Diagnose: een fout van de omgeving (onderbroken stap, hangende Run Command, Trusted Launch) breekt nog steeds af, ook na een eerdere stapfout, zonder de volgende stappen en zonder Prepare-Capture' -Action {
        $cases = @(
            @{ Name = 'dg2'; Why = 'een onderbroken stap'; Option = @{ InterruptLabel = 'install-packs' }; Pattern = 'onderbroken'; Later = 'install-payload-final' },
            @{ Name = 'dg3'; Why = 'een hangende Run Command'; Option = @{ NeverTerminal = 'install-packs' }; Pattern = 'zonder eindstaat'; Later = 'install-payload-final' },
            @{ Name = 'dg4'; Why = 'Trusted Launch'; Option = @{ SecurityType = 'TrustedLaunch' }; Pattern = 'beveiligingstype TrustedLaunch'; Later = 'file-install-payload' },
            @{ Name = 'dg5'; Why = 'een stapfout gevolgd door een onderbroken stap'; Option = @{ FailLabel = @('install-packs'); InterruptLabel = 'lockdown' }; Pattern = 'onderbroken'; Later = 'diagnose-prepare-capture' })
        foreach ($case in $cases) {
            $run = Invoke-VmRun -Name $case.Name -Config $diagnoseConfig -Option $case.Option
            Assert-True ($run.Error -match $case.Pattern) "$($case.Why): de run faalt met de reden (fout: '$($run.Error)')"
            Assert-True ($run.Error -notmatch 'De build mislukte in') "$($case.Why): de diagnose breekt niet af met een samenvatting van stapfouten"
            Assert-True ($script:Vm.Executed -notcontains $case.Later) "$($case.Why): $($case.Later) draait niet meer"
            Assert-Equal 0 $script:Vm.DeallocateCalls "$($case.Why): geen deallocate"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create' }).Count "$($case.Why): geen versie"
            Assert-True (-not $script:Vm.Exists) "$($case.Why): de bouw-VM is weg"
            Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes "$($case.Why): elke Run Command is verwijderd"
        }
        Assert-True ($run.Summary -match '\| install-packs \| mislukt \| 1 \| +\|') 'de samenvatting noemt de stapfout van voor de onderbreking nog'
    }

    Invoke-ImageTest -Name 'Diagnose: een stap waarvan de Run Command klaar is maar de uitvoer niet met EXIT= eindigt, is een stapfout (uitvoer onvolledig) en de build gaat door; een veranderde boottijd blijft een fout van de omgeving; zonder diagnosemodus verandert er niets' -Action {
        $run = Invoke-VmRun -Name 'dg7' -Config $diagnoseConfig -Option @{ MissingExit = 'install-packs' }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): install-packs\.') "de run eindigt als mislukt met de stap (fout: '$($run.Error)')"
        Assert-True ($script:Vm.Executed -contains 'file-install-payload-final' -and $script:Vm.Executed -contains 'diagnose-prepare-capture') 'de volgende stappen en Prepare-Capture draaien toch'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create' }).Count 'geen versie'
        Assert-True ($run.Summary -match '\| install-packs \| mislukt \| 0 \| uitvoer onvolledig \|') 'de samenvatting noemt de reden en de exitCode van de Run Command'
        Assert-True ($run.Output -match 'Stap install-packs is mislukt \(uitvoer onvolledig, exitCode 0 van de Run Command\)\. Diagnosemodus') 'het log noemt de reden'

        $run = Invoke-VmRun -Name 'dg8' -Config $diagnoseConfig -Option @{ MissingExit = 'install-packs'; UnplannedRestartBefore = 'install-packs' }
        Assert-True ($run.Error -match 'Stap install-packs is mislukt: onderbroken: de uitvoer eindigt niet met EXIT=<code> \(staat Succeeded, exitCode 0 van de Run Command\)') "een veranderde boottijd breekt af (fout: '$($run.Error)')"
        Assert-True ($run.Error -notmatch 'De build mislukte in') 'zonder de afronding van de diagnose'
        Assert-True ($script:Vm.Executed -notcontains 'file-install-payload-final' -and @($script:Vm.Executed | Where-Object { $_ -like 'diagnose-*' }).Count -eq 0) 'de volgende stappen draaien niet'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is weg'

        $run = Invoke-VmRun -Name 'dg9' -Option @{ MissingExit = 'install-packs' }
        Assert-True ($run.Error -match 'Stap install-packs is mislukt: onderbroken: de uitvoer eindigt niet met EXIT=<code> \(staat Succeeded, exitCode 0 van de Run Command\); de VM is mogelijk herstart') "zonder diagnosemodus is het nog steeds een fout van de omgeving, nu met de exitCode (fout: '$($run.Error)')"
        Assert-True ($script:Vm.Executed -notcontains 'file-install-payload-final') 'de build stopt bij de eerste fout'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
    }

    Invoke-ImageTest -Name 'Diagnose in de vastlegfase: een stap van de vastlegfase die met een afsluitcode faalt laat de overige stappen van die fase als diagnose draaien (Prepare-Capture met het label diagnose) en legt niets vast; zonder diagnosemodus stopt de eerste mislukte stap de build' -Action {
        $beforeCapture = [System.Collections.Generic.List[string]]::new()
        foreach ($step in @($expectedSteps.Steps)) {
            switch ([string] $step['type']) {
                'WindowsUpdate' { $beforeCapture.Add('windows-update, pass 1'); $beforeCapture.Add('windows-update, pass 2') }
                'WindowsRestart' { }
                default { $beforeCapture.Add([string] $step['name']) }
            }
        }
        # De fase Mark slaagt in deze gevallen en draait voor de herstart, dus voor de stappen die hier falen.
        foreach ($step in @($expectedSteps.MarkSteps)) { $beforeCapture.Add([string] $step['name']) }
        $cases = @(
            @{ Name = 'cp1'; Why = 'remove-build-account faalt'; Fail = @('remove-build-account'); Failed = 'remove-build-account'; Ran = @('diagnose-file-prepare-capture', 'diagnose-prepare-capture'); Later = @('diagnose-file-prepare-capture', 'diagnose-prepare-capture') },
            @{ Name = 'cp2'; Why = 'file-prepare-capture faalt'; Fail = @('file-prepare-capture'); Failed = 'file-prepare-capture'; Ran = @('remove-build-account', 'diagnose-prepare-capture'); Later = @('diagnose-prepare-capture') },
            @{ Name = 'cp3'; Why = 'prepare-capture zelf faalt'; Fail = @('prepare-capture'); Failed = 'prepare-capture'; Ran = @('remove-build-account', 'file-prepare-capture'); Later = @() },
            @{ Name = 'cp4'; Why = 'de eerste en de laatste stap van de fase falen'; Fail = @('remove-build-account', 'diagnose-prepare-capture'); Failed = 'remove-build-account, diagnose-prepare-capture'; Ran = @('diagnose-file-prepare-capture'); Later = @('diagnose-file-prepare-capture') })
        foreach ($case in $cases) {
            $run = Invoke-VmRun -Name $case.Name -Config $diagnoseConfig -Option @{ FailLabel = $case.Fail }
            $count = @($case.Failed -split ', ').Count
            Assert-True ($run.Error -match "De build mislukte in $count stap\(pen\): $([regex]::Escape($case.Failed))\. Er is geen imageversie gemaakt en er komt geen test-VM \(diagnosemodus") "$($case.Why): de run eindigt als mislukt en noemt de mislukte stappen (fout: '$($run.Error)')"
            $executed = @($script:Vm.Executed | Where-Object { $_ -ne 'boottijd' -and $_ -notlike 'mappen van extensies*' })
            Assert-Equal ((@($beforeCapture) + @($case.Ran)) -join ' > ') ($executed -join ' > ') "$($case.Why): alle stappen voor de vastlegfase, dan de overige stappen van de fase (een stap die faalt, staat er niet bij); wat na de fout komt, draait als diagnose"
            Assert-Equal 0 $script:Vm.DeallocateCalls "$($case.Why): geen deallocate"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create', 'sig image-version update' }).Count "$($case.Why): geen generalize en geen imageversie"
            Assert-Equal 0 @($script:Vm.Versions.Keys).Count "$($case.Why): er bestaat geen versie"
            Assert-Equal 3 @($script:Vm.Deployments).Count "$($case.Why): alleen de twee galleries en de bouw-VM, geen test-VM"
            Assert-True (-not $script:Vm.Exists) "$($case.Why): de bouw-VM is verwijderd"
            Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes "$($case.Why): elke Run Command is verwijderd"
            Assert-True (@($script:Calls | Where-Object { $_ -eq 'vm extension list' }).Count -ge 1) "$($case.Why): de laatste verwijderronde van de extensies draaide voor de stappen van de fase"
            $summary = $run.Summary
            Assert-True ($summary -match '\| Resultaat \| mislukt \|') "$($case.Why): de samenvatting zegt mislukt"
            foreach ($failed in @($case.Failed -split ', ')) {
                Assert-True ($summary -match "\| $([regex]::Escape($failed)) \| mislukt \| 1 \|") "$($case.Why): $failed staat als mislukt in de samenvatting"
                Assert-True ($summary -match "Laatste regels van de VM bij stap $([regex]::Escape($failed)):") "$($case.Why): met de laatste regels van de VM bij $failed"
            }
            foreach ($later in $case.Later) {
                if ($later -in $case.Fail) { continue }
                Assert-True ($summary -match "\| $([regex]::Escape($later)) \| gelukt \| 0 \| na eerdere fout uitgevoerd \(alleen diagnose\) \|") "$($case.Why): $later draaide na de fout en staat zo in de samenvatting"
            }
            Assert-True ($run.Output -match "Diagnose: de stap $([regex]::Escape(@($case.Failed -split ', ')[0])) van de vastlegfase is mislukt\. De pipeline draait de overige stappen van deze fase als diagnose") "$($case.Why): het log noemt de diagnose van de vastlegfase"
            Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) "$($case.Why): geen ID's"
            Assert-True (-not ($summary + $run.Output).Contains($script:Vm.Passwords[0])) "$($case.Why): geen wachtwoord"
        }

        # Zonder diagnosemodus stopt de eerste mislukte stap van de vastlegfase de build, zoals voorheen.
        $run = Invoke-VmRun -Name 'cp5' -Option @{ FailLabel = @('remove-build-account') }
        Assert-True ($run.Error -match 'Stap remove-build-account is mislukt: staat Failed, afsluitcode 1') "zonder diagnosemodus: de fout is die van de stap (fout: '$($run.Error)')"
        Assert-True ($run.Error -notmatch 'De build mislukte in') 'zonder de afronding van de diagnose'
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -like '*prepare-capture' -or $_ -like 'diagnose-*' }).Count -eq 0) 'geen Prepare-Capture na de fout'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-True ($run.Summary -notmatch 'na eerdere fout uitgevoerd') 'en niets draait na een fout'

        # Een fout van de omgeving in de vastlegfase breekt ook in de diagnosemodus af.
        $run = Invoke-VmRun -Name 'cp6' -Config $diagnoseConfig -Option @{ InterruptLabel = 'remove-build-account' }
        Assert-True ($run.Error -match 'Stap remove-build-account is mislukt: onderbroken') "een onderbroken stap breekt af (fout: '$($run.Error)')"
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -like '*prepare-capture' -or $_ -like 'diagnose-*' }).Count -eq 0) 'zonder de volgende stappen van de fase'
    }

    Invoke-ImageTest -Name 'Samenvatting: wat het bouwaccount bleek te zijn staat onder Gemeten, de wachttijd op de minimumleeftijd staat onder de tijden en de laatste 25 regels van Prepare-Capture staan er ook bij succes in, zonder ID''s' -Action {
        $guid = '00000000-0000-0000-0000-000000000202'
        $run = Invoke-VmRun -Name 'sm1' -Option @{ CaptureLines = 40; CaptureExtra = @("sysprep bij $guid klaar", "accent $([char] 233) en spaties   "); MarkLines = 30 }
        Assert-Equal '' $run.Error "de run slaagt (fout: '$($run.Error)')"
        $summary = $run.Summary
        Assert-True ($summary -match '### Gemeten op de bouw-VM') 'een blok Gemeten'
        Assert-True ($summary -match '- Het bouwaccount risebuilder is het ingebouwde beheerdersaccount \(RID 500; gemeten op de bouw-VM\)\. Het is niet te verwijderen en blijft staan, net als zijn 0 profiel\(en\) en 0 map\(pen\) met die naam \(alleen gelezen\)\. Azure hernoemt het en zet een nieuw wachtwoord bij elke nieuwe VM uit het image \(afgeleid, niet gemeten\); de test-VM bewijst dat er geen risebuilder achterblijft\.') 'het bouwaccount is het ingebouwde beheerdersaccount, met wat gemeten en wat afgeleid is'
        Assert-True ($run.Output -match 'Stap remove-build-account: Het bouwaccount risebuilder is het ingebouwde beheerdersaccount \(RID 500') 'het log noemt het ook'
        Assert-True ($summary -notmatch '(?m)^- Waarschuwing: .*(bouwaccount|RID 500)') 'het is geen waarschuwing'
        Assert-True ($summary -match '- Wachttijd op de minimumleeftijd van de bouw-VM: \d+ minuten \(de VM was \d+ minuten oud') 'de wachttijd op de minimumleeftijd staat onder de tijden'
        $timesAt = $summary.IndexOf('### Bouw op een eigen VM (duur per stap)')
        $waitAt = $summary.IndexOf('- Wachttijd op de minimumleeftijd van de bouw-VM')
        $measuredAt = $summary.IndexOf('### Gemeten op de bouw-VM')
        Assert-True ($timesAt -ge 0 -and $waitAt -gt $timesAt -and $measuredAt -gt $waitAt) 'volgorde: de tijden, de wachttijd, dan het blok Gemeten'

        $heading = '### Uitvoer van Prepare-Capture.ps1, fase Capture (laatste 25 regels, ook bij succes; diagnose)'
        Assert-True ($summary.Contains($heading)) 'een blok met de uitvoer van de fase Capture van Prepare-Capture, ook nu de run slaagde'
        $block = @(($summary.Substring($summary.IndexOf($heading) + $heading.Length) -split "\r?\n") | Select-Object -Skip 2)
        $outputLines = @()
        foreach ($line in $block) { if ($line.StartsWith('    ')) { $outputLines += $line.Substring(4) } else { break } }
        Assert-Equal 25 $outputLines.Count 'precies 25 regels'
        Assert-Equal 'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"StartProcess"}' $outputLines[-1] 'de laatste regel is die van het script zelf, met de strategie'
        Assert-True ($outputLines -contains 'sysprep regel 40' -and $outputLines -notcontains 'sysprep regel 16') 'de laatste regels, niet de eerste'
        Assert-Equal 0 @($outputLines | Where-Object { $_ -match '^(RISE-BOOT |RISE-STEP |EXIT=)' }).Count 'zonder de resultaatregels van het omhulsel'
        Assert-Equal 0 @($outputLines | Where-Object { $_ -cmatch '[^\x20-\x7E]' }).Count 'alleen ASCII'
        Assert-True ($outputLines -contains 'accent ? en spaties') 'een teken buiten ASCII is een vraagteken en de staart is weg'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'
        Assert-True (-not $summary.Contains($guid)) 'ook dat ID uit de uitvoer van het script niet'

        # De uitvoer van de fase Mark (voor de herstart): ook bij succes de laatste 25 regels, voor het blok van de fase Capture.
        $markHeading = '### Uitvoer van Prepare-Capture.ps1, fase Mark (laatste 25 regels, ook bij succes; diagnose)'
        Assert-True ($summary.Contains($markHeading) -and $summary.IndexOf($markHeading) -lt $summary.IndexOf($heading)) 'een blok met de uitvoer van de fase Mark, voor dat van de fase Capture'
        $markBlock = @(($summary.Substring($summary.IndexOf($markHeading) + $markHeading.Length) -split "\r?\n") | Select-Object -Skip 2)
        $markLines = @()
        foreach ($line in $markBlock) { if ($line.StartsWith('    ')) { $markLines += $line.Substring(4) } else { break } }
        Assert-Equal 25 $markLines.Count 'de fase Mark: precies 25 regels'
        Assert-Equal 'RISE-MARK {"ok":true,"marked":true}' $markLines[-1] 'de laatste regel is die van het script zelf'
        Assert-True ($markLines -contains 'markering regel 30' -and $markLines -contains 'markering regel 7' -and $markLines -notcontains 'markering regel 6') 'de laatste regels, niet de eerste'
        Assert-Equal 0 @($markLines | Where-Object { $_ -match '^(RISE-BOOT |RISE-STEP |EXIT=)' }).Count 'zonder de resultaatregels van het omhulsel'

        # Ook een mislukte Prepare-Capture laat zijn uitvoer zien; zonder uitvoer is er geen blok.
        $run = Invoke-VmRun -Name 'sm2' -Option @{ Capture = 'notok'; CaptureLines = 3 }
        Assert-True ($run.Error -match 'RISE-CAPTURE') 'de run mislukt op het resultaat van sysprep'
        Assert-True ($run.Summary.Contains($heading) -and $run.Summary -match '(?m)^    sysprep regel 3$' -and $run.Summary -match '(?m)^    RISE-CAPTURE \{"ok":false,') 'de uitvoer staat er ook bij een mislukking'
        $run = Invoke-VmRun -Name 'sm3' -Option @{ FailLabel = @('install-packs') }
        Assert-True (-not $run.Summary.Contains($heading) -and -not $run.Summary.Contains($markHeading)) 'een run die Prepare-Capture niet haalde, heeft geen blok'

        # Wat het bouwaccount bleek te zijn: de andere uitkomsten, en een stap zonder resultaatregel.
        $unreadable = New-Session
        Add-VmAccountMeasurement -Session $unreadable -Output 'RISE-ACCOUNT {"present":true,"builtin":true,"rid":500,"removed":false,"profiles":-1,"folders":1}'
        Assert-True ($unreadable.Measured[0] -match 'net als zijn profielen die niet te lezen waren en 1 map\(pen\) met die naam') 'profielen die niet te lezen waren (-1) staan niet als aantal in de samenvatting'
        foreach ($case in @(
                @{ Account = 'removed'; Pattern = 'Het bouwaccount risebuilder was een gewoon lokaal account \(RID 1001\) en is verwijderd, met 2 profiel\(en\) en 1 map\(pen\)\.' },
                @{ Account = 'absent'; Pattern = 'Het bouwaccount risebuilder bestond niet meer op de bouw-VM\.' },
                @{ Account = 'none'; Pattern = 'De stap remove-build-account meldde geen resultaatregel \(RISE-ACCOUNT\)' })) {
            $run = Invoke-VmRun -Name "sm-$($case.Account)" -Option @{ Account = $case.Account }
            Assert-Equal '' $run.Error "de run slaagt ook als het account $($case.Account) is (fout: '$($run.Error)')"
            Assert-True ($run.Summary -match "(?m)^- $($case.Pattern)") "het blok Gemeten zegt het bij $($case.Account)"
        }
    }

    Invoke-ImageTest -Name 'Herstart voor het vastleggen: de VM wordt precies een keer herstart, direct na de laatste bouwstap en de fase Mark en voor de verwijderrondes van de extensies, het bouwaccount en Prepare-Capture, ook in de diagnosemodus; een herstart die mislukt of de boottijd niet verandert breekt altijd af' -Action {
        $lastStep = [string] @($expectedSteps.Steps)[-1]['name']
        $check = {
            param([string] $Why, [string[]] $Mark, [string[]] $Later)
            $timeline = @(Get-FakeTimeline)
            $lastAt = [array]::LastIndexOf($timeline, $lastStep)
            Assert-True ($lastAt -ge 0) "${Why}: de laatste bouwstap ($lastStep) draaide"
            for ($i = 0; $i -lt $Mark.Count; $i++) {
                Assert-Equal $Mark[$i] $timeline[$lastAt + 1 + $i] "${Why}: direct na de laatste bouwstap volgt de fase Mark ($($Mark[$i]))"
            }
            $restartAt = $lastAt + 1 + $Mark.Count
            Assert-Equal 'RESTART' $timeline[$restartAt] "${Why}: direct na de fase Mark volgt de herstart"
            Assert-Equal 1 @(0..($timeline.Count - 1) | Where-Object { $_ -gt $lastAt -and $timeline[$_] -eq 'RESTART' }).Count "${Why}: na de laatste bouwstap is de VM precies een keer herstart"
            Assert-Equal 'boottijd' $timeline[$restartAt + 1] "${Why}: daarna leest de pipeline de boottijd om de herstart te zien"
            $position = [array]::IndexOf($timeline, 'EXT-LIST', $lastAt)
            Assert-True ($position -gt $restartAt + 1) "${Why}: de verwijderronde van de extensies komt na de herstart"
            foreach ($label in $Later) {
                $next = [array]::IndexOf($timeline, $label, $position + 1)
                Assert-True ($next -gt $position) "${Why}: $label komt daarna, in de volgorde van de vastlegfase"
                $position = $next
            }
        }

        $run = Invoke-VmRun -Name 'rs1'
        Assert-Equal '' $run.Error "de build slaagt (fout: '$($run.Error)')"
        & $check 'een hele run' @('file-prepare-capture-mark', 'prepare-capture-mark') @('remove-build-account', 'file-prepare-capture', 'prepare-capture', 'EXT-LIST', 'DEALLOCATE', 'GENERALIZE')

        $run = Invoke-VmRun -Name 'rs2' -Config $diagnoseConfig -Option @{ FailLabel = @('install-packs') }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): install-packs\.') "de diagnose na een stapfout eindigt als mislukt (fout: '$($run.Error)')"
        & $check 'diagnose na een stapfout' @('diagnose-file-prepare-capture-mark', 'diagnose-prepare-capture-mark') @('diagnose-remove-build-account', 'diagnose-file-prepare-capture', 'diagnose-prepare-capture', 'EXT-LIST')
        Assert-True ($run.Summary -match '\| herstart-voor-vastleggen \| \d+(\.\d+)? minuten \|') 'ook dan staat de herstart in de tijdenlijst van de samenvatting'

        $run = Invoke-VmRun -Name 'rs3' -Config $diagnoseConfig -Option @{ FailLabel = @('remove-build-account') }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): remove-build-account\.') "de diagnose in de vastlegfase eindigt als mislukt (fout: '$($run.Error)')"
        & $check 'diagnose in de vastlegfase' @('file-prepare-capture-mark', 'prepare-capture-mark') @('remove-build-account', 'diagnose-file-prepare-capture', 'diagnose-prepare-capture', 'EXT-LIST')
        Assert-True ($script:Vm.Executed -contains 'diagnose-prepare-capture') 'de diagnosestappen van de vastlegfase draaien na de herstart'

        # Een herstart die mislukt: een fout van de omgeving, ook in de diagnosemodus. Er draait niets meer van de vastlegfase.
        foreach ($case in @(
                @{ Name = 'rs4'; Why = 'zonder diagnosemodus'; Config = 'image/config/rise-test.json'; Option = @{ RestartFailsAfter = $lastStep } },
                @{ Name = 'rs5'; Why = 'in de diagnosemodus'; Config = $diagnoseConfig; Option = @{ RestartFailsAfter = $lastStep } },
                @{ Name = 'rs6'; Why = 'in de diagnosemodus na een stapfout'; Config = $diagnoseConfig; Option = @{ RestartFailsAfter = $lastStep; FailLabel = @('install-packs') } },
                @{ Name = 'rs7'; Why = 'met een boottijd die niet verandert'; Config = 'image/config/rise-test.json'; Option = @{ RestartKeepsBootAfter = $lastStep }; Pattern = 'na de herstart en [0-9]+ minuten niet klaar met een veranderde boottijd' },
                @{ Name = 'rs8'; Why = 'met een boottijd die niet verandert, in de diagnosemodus'; Config = $diagnoseConfig; Option = @{ RestartKeepsBootAfter = $lastStep }; Pattern = 'na de herstart en [0-9]+ minuten niet klaar met een veranderde boottijd' })) {
            $pattern = if ($case.ContainsKey('Pattern')) { $case.Pattern } else { 'De bouw-VM herstarten is mislukt' }
            $run = Invoke-VmRun -Name $case.Name -Config $case.Config -Option $case.Option
            Assert-True ($run.Error -match $pattern) "$($case.Why): de run breekt af met de reden (fout: '$($run.Error)')"
            Assert-True ($run.Error -notmatch 'De build mislukte in') "$($case.Why): het is geen stapfout, dus de diagnose gaat niet door"
            $timeline = @(Get-FakeTimeline)
            $restartAt = [array]::LastIndexOf($timeline, 'RESTART')
            Assert-True ($restartAt -gt [array]::LastIndexOf($timeline, $lastStep)) "$($case.Why): de herstart is geprobeerd na de laatste bouwstap"
            $afterRestart = if ($restartAt -lt $timeline.Count - 1) { @($timeline[($restartAt + 1)..($timeline.Count - 1)]) } else { @() }
            Assert-Equal 0 @($afterRestart | Where-Object { $_ -ne 'boottijd' }).Count "$($case.Why): daarna gebeurt er niets meer van de vastlegfase (geen extensies, geen bouwaccount, geen Prepare-Capture), alleen het lezen van de boottijd"
            Assert-True (@($script:Vm.Executed | Where-Object { ($_ -in 'remove-build-account', 'file-prepare-capture', 'prepare-capture' -or $_ -like 'diagnose-*') -and $_ -notlike '*-mark' }).Count -eq 0) "$($case.Why): geen stap van de fase Capture draaide (de fase Mark draaide wel, voor de herstart)"
            Assert-True ($script:Vm.Executed -contains $(if ($case.Name -eq 'rs6') { 'diagnose-prepare-capture-mark' } else { 'prepare-capture-mark' })) "$($case.Why): de fase Mark draaide voor de herstart die mislukte"
            Assert-Equal 0 $script:Vm.DeallocateCalls "$($case.Why): geen deallocate"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create' }).Count "$($case.Why): geen generalize en geen versie"
            Assert-True (-not $script:Vm.Exists) "$($case.Why): de bouw-VM is verwijderd"
            Assert-True ($run.Summary -match '\| Resultaat \| mislukt \|' -and $run.Summary -match '\| herstart-voor-vastleggen \| \d+(\.\d+)? minuten \|') "$($case.Why): de samenvatting zegt mislukt en toont de duur van de herstart"
        }
    }

    Invoke-ImageTest -Name 'Mislukte stap zonder diagnosemodus: de build stopt bij de eerste fout; de samenvatting noemt de stap met zijn laatste regels en geen stap draait daarna nog' -Action {
        $run = Invoke-VmRun -Name 'dg6' -Option @{ FailLabel = @('install-packs') }
        Assert-True ($run.Error -match 'Stap install-packs is mislukt: staat Failed, afsluitcode 1') "de fout is die van de stap (fout: '$($run.Error)')"
        Assert-True ($script:Vm.Executed -notcontains 'file-install-payload-final') 'er draait geen stap meer na de fout'
        Assert-True (@($script:Vm.Executed | Where-Object { $_ -like 'diagnose-*' -or $_ -like '*prepare-capture' }).Count -eq 0) 'ook Prepare-Capture draait niet'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-True ($run.Summary -match '### Mislukte stappen' -and $run.Summary -match '\| install-packs \| mislukt \| 1 \| +\|') 'de samenvatting noemt de stap'
        Assert-True ($run.Summary -notmatch 'na eerdere fout uitgevoerd') 'zonder diagnosemodus draait er niets na een fout'
        Assert-True ($run.Summary -match '(?m)^    FOUT: de stap faalde$') 'met de laatste regels van de VM'
        Assert-True ($run.Summary -notmatch 'Diagnosemodus \(buildVm') 'en zonder de notitie over de diagnosemodus'
    }

    # --- Het sysprep-lab (buildVm.sysprepLab): diagnose-delen en proeven na een gewone Capture die met sysprep-timeout faalt, en de controlerun ---

    $labPath = Set-LabConfig -Name 'rise-lab'
    $labControlPath = Set-LabConfig -Name 'rise-lab-control' -Control $true

    Invoke-ImageTest -Name 'Sysprep-lab: de stappen (diagnose-delen alleen lezen, proeven met -Lab -Strategy -WeggegooideVm en de wachttijd in seconden), unieke namen, Account vooraan in de controlerun; zonder sysprepLab en sysprepTimeoutMinutes geen lab en geen wachttijd' -Action {
        $labConfigObject = Read-ImageConfig -Path (Set-LabConfig -Name 'rise-lab-steps') -RepositoryRoot $script:Repo -CheckPacks
        $labScripts = Get-VmBuildScriptInfo -RepositoryRoot $script:Repo -Repository 'tinodo/rise' -CommitSha $sha -WindowsUpdate $false -SysprepTimeout -Lab -LabStrategy @('AccountXaml', 'System')
        $built = New-ImageBuildParameters -Config $labConfigObject -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
            -PayloadScriptSha256 ('b' * 64) -PostPackSteps $postPack -VmScripts $labScripts -Now $baseTime
        $callOf = { param($Step) (@($Step['inline'] | Where-Object { $_ -match "^\s*& '" })[0]).Trim() }

        Assert-Equal 8 $built.SysprepTimeoutMinutes 'de wachttijd van sysprep uit de configuratie'
        $prepare = @($built.CaptureSteps | Where-Object { [string] $_['name'] -eq 'prepare-capture' })[0]
        Assert-Equal "& 'C:\Windows\Temp\rise-step-prepare-capture.ps1' -Apply -Phase 'Capture' -Strategy 'StartProcess' -SysprepTimeoutSeconds '480'" (& $callOf $prepare) 'de gewone Capture krijgt de strategie (standaard StartProcess) en de wachttijd in seconden'
        $mark = @($built.MarkSteps | Where-Object { [string] $_['name'] -eq 'prepare-capture-mark' })[0]
        Assert-Equal "& 'C:\Windows\Temp\rise-step-prepare-capture-mark.ps1' -Apply -Phase 'Mark'" (& $callOf $mark) 'de fase Mark krijgt de wachttijd niet'

        $lab = $built.LabSteps
        Assert-True ($null -ne $lab) 'het lab heeft stappen'
        Assert-Equal 8 $lab.TimeoutMinutes 'de duur van een proef in minuten'
        Assert-Equal 'AccountXaml,System' (@($lab.Strategies) -join ',') 'de strategieen in de volgorde van de configuratie'
        Assert-Equal $false $lab.Control 'geen controlerun'
        Assert-Equal '1,2,4,5,6' (@($lab.DiagnoseSteps | ForEach-Object { [string] $_.Part }) -join ',') 'vijf diagnose-delen: 1, 2, 4, 5 en 6 (deel 3 kan het script ook, maar de pipeline draait het niet)'
        foreach ($pair in @($lab.DiagnoseSteps)) {
            $n = [int] $pair.Part
            $fileStep = $pair.Steps[0]
            $scriptStep = $pair.Steps[1]
            Assert-Equal "file-sysprep-diagnose-$n" ([string] $fileStep['name']) "deel ${n}: de File-stap"
            Assert-Equal 'File' ([string] $fileStep['type']) "deel ${n}: een File-stap"
            Assert-Equal "C:\Windows\Temp\rise-step-sysprep-diagnose-$n.ps1" ([string] $fileStep['destination']) "deel ${n}: een eigen tijdelijk bestand"
            Assert-Equal $labScripts.PrepareCapture.scriptUri ([string] $fileStep['sourceUri']) "deel ${n}: hetzelfde script op dezelfde commit"
            Assert-Equal $labScripts.PrepareCapture.sha256Checksum ([string] $fileStep['sha256Checksum']) "deel ${n}: met dezelfde controlesom"
            Assert-Equal "sysprep-diagnose-$n" ([string] $scriptStep['name']) "deel ${n}: de PowerShell-stap"
            Assert-Equal "& 'C:\Windows\Temp\rise-step-sysprep-diagnose-$n.ps1' -Phase 'Diagnose' -Part '$n'" (& $callOf $scriptStep) "deel ${n}: alleen lezen, dus zonder -Apply"
        }
        Assert-Equal 'AccountXaml,System' (@($lab.AttemptSteps | ForEach-Object { [string] $_.Strategy }) -join ',') 'een proef per strategie, in de volgorde van de configuratie'
        foreach ($attempt in @($lab.AttemptSteps)) {
            $strategy = [string] $attempt.Strategy
            $slug = @{ AccountXaml = 'account-xaml'; System = 'system' }[$strategy]
            Assert-Equal "file-sysprep-lab-$slug" ([string] $attempt.Steps[0]['name']) "proef ${strategy}: de File-stap"
            Assert-Equal "C:\Windows\Temp\rise-step-sysprep-lab-$slug.ps1" ([string] $attempt.Steps[0]['destination']) "proef ${strategy}: een eigen tijdelijk bestand"
            Assert-Equal "sysprep-lab-$slug" ([string] $attempt.Steps[1]['name']) "proef ${strategy}: de PowerShell-stap"
            Assert-Equal "& 'C:\Windows\Temp\rise-step-sysprep-lab-$slug.ps1' -Apply -Phase 'Capture' -Lab -Strategy '$strategy' -WeggegooideVm -SysprepTimeoutSeconds '480'" (& $callOf $attempt.Steps[1]) "proef ${strategy}: -Lab, -Strategy, -WeggegooideVm en de duur van de proef in seconden"
        }
        $names = @(@($built.Steps) + @($built.MarkSteps) + @($built.CaptureSteps) + @($lab.DiagnoseSteps | ForEach-Object { $_.Steps }) + @($lab.AttemptSteps | ForEach-Object { $_.Steps }) | ForEach-Object { [string] $_['name'] })
        Assert-Equal 0 @($names | Group-Object | Where-Object { $_.Count -gt 1 }).Count 'alle stapnamen zijn uniek, ook die van het lab'

        $controlBuilt = New-ImageBuildParameters -Config (Read-ImageConfig -Path (Set-LabConfig -Name 'rise-lab-steps-control' -Control $true) -RepositoryRoot $script:Repo -CheckPacks) `
            -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) -PostPackSteps $postPack -VmScripts $labScripts -Now $baseTime
        Assert-True ($controlBuilt.LabSteps.Control -eq $true) 'de controlerun is herkend'
        Assert-Equal 'Account,AccountXaml,System' (@($controlBuilt.LabSteps.Strategies) -join ',') 'in de controlerun staat Account vooraan, ook als de configuratie hem niet noemt'
        Assert-Equal 'sysprep-lab-account,sysprep-lab-account-xaml,sysprep-lab-system' (@($controlBuilt.LabSteps.AttemptSteps | ForEach-Object { [string] $_.Steps[1]['name'] }) -join ',') 'en de proeven staan in die volgorde'

        Assert-True ($null -eq $expectedSteps.LabSteps -and $null -eq $expectedSteps.SysprepTimeoutMinutes) 'zonder sysprepLab en sysprepTimeoutMinutes: geen lab en geen wachttijd'
        $plainCapture = @($expectedSteps.CaptureSteps | Where-Object { [string] $_['name'] -eq 'prepare-capture' })[0]
        Assert-Equal "& 'C:\Windows\Temp\rise-step-prepare-capture.ps1' -Apply -Phase 'Capture' -Strategy 'StartProcess'" (& $callOf $plainCapture) 'en de gewone Capture krijgt dan geen -SysprepTimeoutSeconds: het script gebruikt zijn eigen standaard; de strategie krijgt hij altijd'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: faalt de gewone Capture met sysprep-timeout, dan eerst de diagnose-delen 1, 2, 4, 5 en 6, dan per strategie een proef met na een mislukte proef dezelfde delen; een geslaagde proef stopt de reeks; de samenvatting heeft de tabel en de volledige uitvoer (hoogstens 60 regels, ASCII, zonder ID''s); niets wordt vastgelegd' -Action {
        $guid = '00000000-0000-0000-0000-000000000303'
        $run = Invoke-VmRun -Name 'lab1' -Config $labPath -Option @{ Capture = 'timeout'; Lab = @{ AccountXaml = 'timeout'; System = 'ok' }; LabLines = 70; DiagnoseExtra = @("diagnose bij $guid", "accent $([char] 233)", ('y' * 400)) }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. Er is geen imageversie gemaakt en er komt geen test-VM \(diagnosemodus, buildVm\.continueAfterStepFailure\)\. Sysprep lukte met strategie System \(sysprep-lab\)\.$') "de run mislukt altijd en noemt wat lukte (fout: '$($run.Error)')"

        $expectedLab = [System.Collections.Generic.List[string]]::new()
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6)) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-account-xaml')
        $expectedLab.Add('sysprep-lab-account-xaml')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'account-xaml')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-system')
        $expectedLab.Add('sysprep-lab-system')
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'eerst de delen 1, 2, 4, 5 en 6, dan AccountXaml, dan dezelfde delen en dan System; na de geslaagde proef niets meer'
        $timeline = @(Get-FakeTimeline)
        Assert-True ([array]::IndexOf($timeline, 'prepare-capture') -ge 0 -and [array]::IndexOf($timeline, 'file-sysprep-diagnose-1') -gt [array]::LastIndexOf($timeline, 'prepare-capture')) 'het lab begint na de gewone Capture'
        Assert-Equal 1 $script:Vm.Restarts 'alleen de herstart voor het vastleggen: het lab herstart de VM niet'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create', 'sig image-version update' }).Count 'geen generalize en geen imageversie'
        Assert-Equal 0 @($script:Vm.Versions.Keys).Count 'er bestaat geen versie'
        Assert-Equal 3 @($script:Vm.Deployments).Count 'alleen de twee galleries en de bouw-VM: er is geen test-VM'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'
        Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes 'elke Run Command is verwijderd'

        $captureText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"prepare-capture"') })[0]
        Assert-True ($captureText.Contains("rise-step-prepare-capture.ps1' -Apply -Phase 'Capture' -Strategy 'StartProcess' -SysprepTimeoutSeconds '480'")) 'de gewone Capture draait op de VM met de strategie en de wachttijd van de configuratie'
        $diagnoseText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-diagnose-4"') })[0]
        Assert-True ($diagnoseText.Contains("rise-step-sysprep-diagnose-4.ps1' -Phase 'Diagnose' -Part '4'") -and -not $diagnoseText.Contains("rise-step-sysprep-diagnose-4.ps1' -Apply")) 'een diagnose-deel draait alleen lezen: zonder -Apply'
        $sixText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-diagnose-6"') })[0]
        Assert-True ($sixText.Contains("rise-step-sysprep-diagnose-6.ps1' -Phase 'Diagnose' -Part '6'")) 'het nieuwe deel 6 (de aanmelding) draait ook, alleen lezen'
        Assert-True (@($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-diagnose-3"') }).Count -eq 0) 'deel 3 draait niet meer'
        $attemptText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-lab-account-xaml"') })[0]
        Assert-True ($attemptText.Contains("rise-step-sysprep-lab-account-xaml.ps1' -Apply -Phase 'Capture' -Lab -Strategy 'AccountXaml' -WeggegooideVm -SysprepTimeoutSeconds '480'")) 'een proef draait met -Lab -Strategy -WeggegooideVm en zijn eigen duur'

        # De maximale stapduur: de gewone Capture 50 minuten (boven de wachttijd van 8), een proef de duur van de proef plus 30 minuten, een diagnose-deel en een File-stap 10 minuten.
        Assert-Equal 3000 (Get-FakeRunTimeout -Label 'prepare-capture') 'prepare-capture: 50 minuten, boven de wachttijd van sysprep'
        Assert-Equal 2280 (Get-FakeRunTimeout -Label 'sysprep-lab-account-xaml') 'een proef: 8 + 30 minuten'
        Assert-Equal 600 (Get-FakeRunTimeout -Label 'sysprep-diagnose-1') 'een diagnose-deel: 10 minuten'
        Assert-Equal 600 (Get-FakeRunTimeout -Label 'file-sysprep-lab-system') 'een File-stap: 10 minuten'

        $summary = $run.Summary
        Assert-True ($summary -match '\| Resultaat \| mislukt \|') 'de samenvatting zegt mislukt'
        Assert-True ($summary -match '\| prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: sysprep-timeout \|') 'de gewone Capture staat als mislukte stap, met de reden van het script'
        Assert-True ($summary -match '- Sysprep wacht hoogstens 8 minuten \(buildVm\.sysprepTimeoutMinutes\); de stap prepare-capture krijgt hoogstens 50 minuten\.') 'de samenvatting noemt de wachttijd en de stapduur'
        $labAt = $summary.IndexOf('### Sysprep-diagnose')
        Assert-True ($labAt -gt $summary.IndexOf('fase Capture (laatste 25 regels')) 'de sectie Sysprep-diagnose staat na de uitvoer van Prepare-Capture'
        Assert-True ($summary -match '(?m)^Aanleiding: de gewone Capture \(strategie StartProcess\) faalde met sysprep-timeout \(stap prepare-capture, [0-9]+ seconden\)\. De pipeline draait eerst de diagnose-delen 1, 2, 4, 5 en 6 en daarna de strategieen AccountXaml, System van 8 minuten, met na elke mislukte proef dezelfde delen') 'de aanleiding, met de strategie van de gewone Capture'
        Assert-True ($summary.Contains('**Sysprep lukte met strategie System.**')) 'de samenvatting zegt dat sysprep lukte met strategie System'
        $rows = @(Get-LabRow -Summary $summary)
        Assert-Equal 3 $rows.Count 'drie rijen: de gewone Capture en twee proeven'
        Assert-Equal 'gewoon (volle keten)|timeout|sysprep-timeout' ($rows[0].Strategy + '|' + $rows[0].Outcome + '|' + $rows[0].Reason) 'rij 1: de gewone Capture'
        Assert-Equal 'AccountXaml|timeout|sysprep-timeout' ($rows[1].Strategy + '|' + $rows[1].Outcome + '|' + $rows[1].Reason) 'rij 2: de eerste proef'
        Assert-Equal 'System|gelukt|-' ($rows[2].Strategy + '|' + $rows[2].Outcome + '|' + $rows[2].Reason) 'rij 3: de tweede proef lukte'
        foreach ($row in $rows) { Assert-True ($row.Seconds -match '^[0-9]+$' -and [int] $row.Seconds -gt 0) "de seconden van $($row.Strategy) zijn een getal groter dan 0 ($($row.Seconds))" }

        $titles = @($summary -split "\r?\n" | Where-Object { $_.StartsWith('#### ') } | ForEach-Object { $_.Substring(5) })
        $expectedTitles = [System.Collections.Generic.List[string]]::new()
        foreach ($n in 1, 2, 4, 5, 6) { $expectedTitles.Add("^Diagnose deel $n, na de gewone Capture`$") }
        $expectedTitles.Add('^Proef AccountXaml \(timeout, [0-9]+ seconden\): stap mislukt \(afsluitcode 1\)$')
        foreach ($n in 1, 2, 4, 5, 6) { $expectedTitles.Add("^Diagnose deel $n, na de proef account-xaml`$") }
        $expectedTitles.Add('^Proef System \(gelukt, [0-9]+ seconden\)$')
        Assert-Equal $expectedTitles.Count $titles.Count "de blokken met uitvoer in de volgorde van de run (gevonden: $($titles -join ' | '))"
        for ($i = 0; $i -lt $titles.Count; $i++) { Assert-True ($titles[$i] -match $expectedTitles[$i]) "blok $($i + 1): '$($titles[$i])' past op '$($expectedTitles[$i])'" }

        $part = Get-LabSection -Summary $summary -Title 'Diagnose deel 4, na de gewone Capture'
        Assert-True ($part.Found -and $part.Lines -contains 'diagnose deel 4 regel 1' -and $part.Lines -contains 'diagnose bij <id>') 'de uitvoer van een diagnose-deel staat erin, met het ID als <id>'
        Assert-True ($part.Lines -contains 'accent ?') 'een teken buiten ASCII is een vraagteken'
        Assert-True (@($part.Lines | Where-Object { $_.StartsWith('yyy') -and $_.Length -eq 304 -and $_.EndsWith(' ...') }).Count -eq 1) 'een regel van meer dan 300 tekens is ingekort tot 300 tekens met ...'
        $attempt = Get-LabSection -Summary $summary -Title 'Proef AccountXaml'
        Assert-Equal 60 $attempt.Lines.Count 'een proef met meer dan 60 regels toont de laatste 60'
        Assert-Equal 'proef AccountXaml regel 13' $attempt.Lines[0] 'de eerste van die 60 regels'
        Assert-Equal 'RISE-CAPTURE {"ok":false,"reason":"sysprep-timeout","strategy":"AccountXaml","lab":true}' $attempt.Lines[59] 'de laatste is de resultaatregel van het script'
        foreach ($sectionTitle in @($titles)) {
            $section = Get-LabSection -Summary $summary -Title $sectionTitle
            Assert-True ($section.Lines.Count -le 60 -and @($section.Lines | Where-Object { $_ -cmatch '[^\x20-\x7E]' -or $_ -match '^(RISE-BOOT |RISE-STEP |EXIT=)' }).Count -eq 0) "blok '$sectionTitle': hoogstens 60 regels, alleen ASCII en zonder de regels van het omhulsel"
        }
        Assert-True ($summary.Substring($labAt) -cnotmatch '[^\x20-\x7E\r\n]') 'de hele sectie is ASCII'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'
        Assert-True (-not ($summary + $run.Output).Contains($script:Vm.Passwords[0])) 'geen wachtwoord'
        Assert-True ($run.Output -match 'Sysprep-lab: sysprep lukte met strategie System\. De pipeline legt de VM niet vast') 'het log noemt het'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: lukt geen enkele proef, dan staat elke strategie met uitslag en reden in de tabel en zegt de samenvatting dat geen enkele strategie lukte; een proef zonder resultaatregel is mislukt' -Action {
        $run = Invoke-VmRun -Name 'lab2' -Config $labPath -Option @{ Capture = 'sysprepfailed'; Lab = @{ AccountXaml = 'failed'; System = 'nosentinel-fail' } }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. .* Sysprep lukte met geen enkele strategie van het sysprep-lab\.$') "de run mislukt en noemt dat niets lukte (fout: '$($run.Error)')"
        $expectedLab = [System.Collections.Generic.List[string]]::new()
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6)) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-account-xaml')
        $expectedLab.Add('sysprep-lab-account-xaml')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'account-xaml')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-system')
        $expectedLab.Add('sysprep-lab-system')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'system')) { $expectedLab.Add($label) }
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'na elke mislukte proef de delen 1, 2, 4, 5 en 6, ook na de laatste'
        $rows = @(Get-LabRow -Summary $run.Summary)
        Assert-Equal 3 $rows.Count 'drie rijen'
        Assert-Equal 'gewoon (volle keten)|mislukt|sysprep-failed' ($rows[0].Strategy + '|' + $rows[0].Outcome + '|' + $rows[0].Reason) 'de gewone Capture: sysprep-failed is geen timeout'
        Assert-Equal 'AccountXaml|mislukt|sysprep-failed' ($rows[1].Strategy + '|' + $rows[1].Outcome + '|' + $rows[1].Reason) 'AccountXaml'
        Assert-Equal 'System|mislukt|geen resultaatregel RISE-CAPTURE' ($rows[2].Strategy + '|' + $rows[2].Outcome + '|' + $rows[2].Reason) 'System zonder resultaatregel'
        Assert-True ($run.Summary.Contains('**Sysprep lukte met geen enkele strategie van het lab.**')) 'de samenvatting zegt het'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Proef System (mislukt,').Heading -match '^#### Proef System \(mislukt, [0-9]+ seconden\): stap mislukt \(afsluitcode 1\)$') 'een proef waarvan de stap een afsluitcode gaf, staat zo in de kop'
        Assert-True ($run.Summary -notmatch 'Sysprep lukte met strategie') 'en er is geen geslaagde strategie'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Vm.Versions.Keys).Count 'geen versie'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: faalt de gewone Capture met sysprep-not-started (de taak blijft Queued), dan draait het lab ook; de tabel noemt de reden en de uitslag is mislukt, geen timeout' -Action {
        $run = Invoke-VmRun -Name 'lab2b' -Config $labPath -Option @{ Capture = 'notstarted'; Lab = @{ AccountXaml = 'notstarted'; System = 'ok' } }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. .* Sysprep lukte met strategie System \(sysprep-lab\)\.$') "het lab draait na sysprep-not-started en System lukt (fout: '$($run.Error)')"
        Assert-True ($run.Summary -match '\| prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: sysprep-not-started \|') 'de reden van de gewone Capture staat bij de mislukte stap'
        $rows = @(Get-LabRow -Summary $run.Summary)
        Assert-Equal 'gewoon (volle keten)|mislukt|sysprep-not-started' ($rows[0].Strategy + '|' + $rows[0].Outcome + '|' + $rows[0].Reason) 'de gewone Capture: sysprep-not-started is geen timeout'
        Assert-Equal 'AccountXaml|mislukt|sysprep-not-started' ($rows[1].Strategy + '|' + $rows[1].Outcome + '|' + $rows[1].Reason) 'een proef die niet start, is mislukt met de reden'
        Assert-Equal 'System|gelukt|-' ($rows[2].Strategy + '|' + $rows[2].Outcome + '|' + $rows[2].Reason) 'en System lukt'
        Assert-True ($run.Summary -match '(?m)^Aanleiding: de gewone Capture \(strategie StartProcess\) faalde met sysprep-not-started \(stap prepare-capture, ') 'de aanleiding noemt de reden'
        $expectedLab = [System.Collections.Generic.List[string]]::new()
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6)) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-account-xaml')
        $expectedLab.Add('sysprep-lab-account-xaml')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'account-xaml')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-system')
        $expectedLab.Add('sysprep-lab-system')
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'dezelfde volgorde als na een timeout'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: de nieuwe strategieen TaskS4U, StartProcess, TaskBuiltinAdmin en StartProcessBuiltinAdmin hebben stappen met de juiste namen en aanroepen, lopen in de volgorde van de configuratie, na een geslaagde proef is het afgelopen' -Action {
        $path = Set-LabConfig -Name 'rise-lab-nieuw' -Strategy @('TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') -LabMinutes 5
        $run = Invoke-VmRun -Name 'lab14' -Config $path -Option @{ Capture = 'notstarted'; Lab = @{ TaskS4U = 'notstarted'; StartProcess = 'failed'; TaskBuiltinAdmin = 'ok' } }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. .* Sysprep lukte met strategie TaskBuiltinAdmin \(sysprep-lab\)\.$') "de derde strategie slaagt (fout: '$($run.Error)')"
        $expectedLab = [System.Collections.Generic.List[string]]::new()
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6)) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-task-s4u')
        $expectedLab.Add('sysprep-lab-task-s4u')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'task-s4u')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-start-process')
        $expectedLab.Add('sysprep-lab-start-process')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'start-process')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-task-builtin-admin')
        $expectedLab.Add('sysprep-lab-task-builtin-admin')
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'de strategieen in de volgorde van de configuratie; na de geslaagde proef niets meer (StartProcessBuiltinAdmin draait niet)'
        foreach ($case in @(@('task-s4u', 'TaskS4U'), @('start-process', 'StartProcess'), @('task-builtin-admin', 'TaskBuiltinAdmin'))) {
            $text = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-lab-' + $case[0] + '"') })[0]
            Assert-True ($text.Contains("rise-step-sysprep-lab-$($case[0]).ps1' -Apply -Phase 'Capture' -Lab -Strategy '$($case[1])' -WeggegooideVm -SysprepTimeoutSeconds '300'")) "de proef $($case[1]): -Lab -Strategy -WeggegooideVm en 300 seconden"
        }
        Assert-Equal 2100 (Get-FakeRunTimeout -Label 'sysprep-lab-task-s4u') 'een proef: 5 + 30 minuten'
        $rows = @(Get-LabRow -Summary $run.Summary)
        Assert-Equal 'gewoon (volle keten)|mislukt|sysprep-not-started,TaskS4U|mislukt|sysprep-not-started,StartProcess|mislukt|sysprep-failed,TaskBuiltinAdmin|gelukt|-' (($rows | ForEach-Object { $_.Strategy + '|' + $_.Outcome + '|' + $_.Reason }) -join ',') 'de tabel'
        Assert-True ($run.Summary.Contains('**Sysprep lukte met strategie TaskBuiltinAdmin.**')) 'de samenvatting zegt welke lukte'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Diagnose deel 6, na de proef start-process').Found) 'deel 6 (de aanmelding) draait na elke mislukte proef'

        # Alle vier de namen in een stapnaam blijven binnen de grens van 64 tekens.
        foreach ($strategy in 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') {
            $name = 'file-sysprep-lab-' + (Get-SysprepLabSlug -Strategy $strategy)
            Assert-True ($name.Length -le 64 -and $name -match '^[A-Za-z0-9._-]{1,64}$') "de stapnaam $name is geldig"
        }
    }

    Invoke-ImageTest -Name 'Sysprep-lab: na een eerdere mislukte stap draait de gewone Capture als diagnose-prepare-capture; faalt die met sysprep-timeout, dan draait het lab ook daar' -Action {
        $run = Invoke-VmRun -Name 'lab3' -Config $labPath -Option @{ FailLabel = @('install-packs'); Capture = 'timeout'; Lab = @{ AccountXaml = 'ok' } }
        Assert-True ($run.Error -match 'De build mislukte in 2 stap\(pen\): install-packs, diagnose-prepare-capture\. .* Sysprep lukte met strategie AccountXaml \(sysprep-lab\)\.$') "de run noemt beide mislukte stappen en wat lukte (fout: '$($run.Error)')"
        $expectedLab = [System.Collections.Generic.List[string]]::new()
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6)) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-account-xaml')
        $expectedLab.Add('sysprep-lab-account-xaml')
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'de delen 1, 2, 4, 5 en 6 en een proef; na de geslaagde proef niets meer'
        Assert-True ($run.Summary -match '\| diagnose-prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: sysprep-timeout; na eerdere fout uitgevoerd \(alleen diagnose\) \|') 'de gewone Capture als diagnose staat als mislukte stap'
        Assert-True ($run.Summary -match '(?m)^Aanleiding: de gewone Capture \(strategie StartProcess\) faalde met sysprep-timeout \(stap diagnose-prepare-capture, ') 'de aanleiding noemt de stap'
        $rows = @(Get-LabRow -Summary $run.Summary)
        Assert-Equal 'gewoon (volle keten),AccountXaml' (($rows | ForEach-Object { $_.Strategy }) -join ',') 'de rijen'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create' }).Count 'geen generalize en geen versie'
    }

    Invoke-ImageTest -Name 'Sysprep-lab, controlerun: alleen verify-windows-build, de herstart, de extensierondes en remove-build-account, geen fase Mark en geen gewone Capture, dan direct de strategieen met Account vooraan; een geslaagde proef stopt de reeks' -Action {
        $run = Invoke-VmRun -Name 'lab4' -Config $labControlPath -Option @{ Lab = @{ Account = 'timeout'; AccountXaml = 'ok' } }
        Assert-True ($run.Error -match '^De build is een diagnoserun van het sysprep-lab \(buildVm\.sysprepLab\) en mislukt altijd\. Sysprep lukte met strategie AccountXaml \(sysprep-lab\)\. Er is geen imageversie gemaakt en er komt geen test-VM') "de run mislukt altijd, ook zonder mislukte stap (fout: '$($run.Error)')"
        $timeline = @(Get-FakeTimeline | Where-Object { $_ -ne 'boottijd' -and $_ -notlike 'mappen van extensies*' })
        $buildSide = @($timeline | Where-Object { $_ -notlike '*sysprep-*' -and $_ -notin 'EXT-LIST', 'EXT-DELETE' })
        Assert-Equal 'verify-windows-build,RESTART,remove-build-account' ($buildSide -join ',') 'van de bouwstappen alleen verify-windows-build, dan de herstart en remove-build-account'
        Assert-True ([array]::IndexOf($timeline, 'EXT-LIST') -gt [array]::IndexOf($timeline, 'RESTART') -and [array]::IndexOf($timeline, 'EXT-LIST') -lt [array]::IndexOf($timeline, 'remove-build-account')) 'de extensieronde komt na de herstart en voor remove-build-account'
        $expectedLab = [System.Collections.Generic.List[string]]::new()
        $expectedLab.Add('file-sysprep-lab-account')
        $expectedLab.Add('sysprep-lab-account')
        foreach ($label in (Get-DiagnoseLabel -Part 1, 2, 4, 5, 6 -After 'account')) { $expectedLab.Add($label) }
        $expectedLab.Add('file-sysprep-lab-account-xaml')
        $expectedLab.Add('sysprep-lab-account-xaml')
        Assert-Equal ($expectedLab -join ' > ') ((Get-LabTimeline) -join ' > ') 'Account eerst, na zijn mislukking de delen 1, 2, 4, 5 en 6, dan AccountXaml; niet de eerste diagnose-delen en niet System'
        foreach ($skipped in 'file-install-payload', 'install-payload', 'install-packs', 'install-shell', 'build-policy', 'install-first-boot', 'lockdown', 'file-prepare-capture-mark', 'prepare-capture-mark', 'file-prepare-capture', 'prepare-capture') {
            Assert-True ($script:Vm.Executed -notcontains $skipped) "$skipped draait niet in de controlerun"
        }
        Assert-Equal 1 $script:Vm.Restarts 'precies een herstart'
        Assert-Equal 0 $script:Vm.DeallocateCalls 'geen deallocate'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create', 'sig image-version update' }).Count 'geen generalize en geen versie'
        Assert-Equal 3 @($script:Vm.Deployments).Count 'geen test-VM'
        Assert-True (-not $script:Vm.Exists) 'de bouw-VM is verwijderd'
        Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes 'elke Run Command is verwijderd'
        $summary = $run.Summary
        $rows = @(Get-LabRow -Summary $summary)
        Assert-Equal 'Account|timeout,AccountXaml|gelukt' (($rows | ForEach-Object { $_.Strategy + '|' + $_.Outcome }) -join ',') 'de tabel heeft geen rij voor een gewone Capture en toont de twee proeven'
        Assert-True ($summary -match '(?m)^Aanleiding: controlerun op een kale VM \(alleen verify-windows-build; geen fase Mark en geen gewone Capture\): de strategieen Account, AccountXaml, System van 8 minuten') 'de aanleiding noemt de controlerun en de strategieen met Account vooraan'
        Assert-True ($summary.Contains('**Sysprep lukte met strategie AccountXaml.**')) 'de samenvatting zegt dat sysprep lukte'
        Assert-True ($summary -match '- Controlerun \(buildVm\.sysprepLab\.control\): alle bouwstappen zijn overgeslagen behalve verify-windows-build') 'de samenvatting noemt de controlerun'
        Assert-True ($summary -notmatch '### Mislukte stappen' -and $summary -notmatch 'fase Capture \(laatste 25 regels' -and $summary -notmatch 'fase Mark \(laatste 25 regels') 'geen mislukte stappen en geen uitvoer van een gewone Capture of Mark'
        foreach ($row in @('verify-windows-build', 'herstart-voor-vastleggen', 'extensies-voor-sysprep', 'remove-build-account', 'sysprep-lab-account', 'sysprep-lab-account-xaml')) {
            Assert-True ($summary.Contains("| $row |")) "de tijdenlijst noemt $row"
        }
        Assert-True ($summary -notmatch '\| (install-packs|lockdown|prepare-capture-mark|prepare-capture) \|') 'maar geen stap die is overgeslagen'
        Assert-True ($run.Output -match 'Controlerun \(buildVm\.sysprepLab\.control\): de bouwstappen zijn overgeslagen; alleen verify-windows-build draait') 'het log noemt de controlerun'

        $run = Invoke-VmRun -Name 'lab4b' -Config $labControlPath -Option @{ Lab = @{ Account = 'ok' } }
        Assert-True ($run.Error -match 'Sysprep lukte met strategie Account \(sysprep-lab\)') "lukt Account direct, dan is dat het resultaat (fout: '$($run.Error)')"
        Assert-Equal 'file-sysprep-lab-account > sysprep-lab-account' ((Get-LabTimeline) -join ' > ') 'en er volgen geen diagnose-delen en geen andere proeven'
        Assert-Equal 1 @(Get-LabRow -Summary $run.Summary).Count 'een rij in de tabel'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: een diagnose- of labstap met een afsluitcode anders dan 0 wordt genoteerd en de reeks gaat door; een File-stap die faalt laat de PowerShell-stap erna weg' -Action {
        $run = Invoke-VmRun -Name 'lab5' -Config $labPath -Option @{ Capture = 'timeout'; FailLabel = @('sysprep-diagnose-2', 'file-sysprep-diagnose-4', 'file-sysprep-lab-account-xaml'); Lab = @{ System = 'ok' } }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. .* Sysprep lukte met strategie System \(sysprep-lab\)\.$') "alleen de gewone Capture telt als mislukte stap; het lab gaat door (fout: '$($run.Error)')"
        $labTimeline = @(Get-LabTimeline)
        Assert-True ($labTimeline -contains 'file-sysprep-diagnose-4' -and $labTimeline -notcontains 'sysprep-diagnose-4') 'een File-stap die faalt: de PowerShell-stap van dat deel draait niet'
        Assert-True ($labTimeline -contains 'file-sysprep-lab-account-xaml' -and $labTimeline -notcontains 'sysprep-lab-account-xaml') 'dat geldt ook voor een proef'
        Assert-True ($labTimeline -contains 'sysprep-diagnose-5' -and $labTimeline -contains 'sysprep-diagnose-6' -and $labTimeline -contains 'sysprep-lab-system') 'de rest van de reeks draait toch'
        Assert-Equal 'file-sysprep-diagnose-1,sysprep-diagnose-1,file-sysprep-diagnose-2,sysprep-diagnose-2,file-sysprep-diagnose-4' (($labTimeline | Select-Object -First 5) -join ',') 'de volgorde van de eerste stappen'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Diagnose deel 2, na de gewone Capture: stap mislukt (afsluitcode 1)').Found) 'een mislukte diagnosestap heeft een kop met zijn afsluitcode'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Diagnose deel 2, na de gewone Capture: stap mislukt (afsluitcode 1)').Lines -contains 'FOUT: de stap faalde') 'en zijn uitvoer'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Diagnose deel 4, na de gewone Capture (het script kon niet worden opgehaald): stap mislukt (afsluitcode 1)').Found) 'een File-stap die faalt, staat zo in de kop'
        Assert-True ((Get-LabSection -Summary $run.Summary -Title 'Proef AccountXaml (het script kon niet worden opgehaald): stap mislukt (afsluitcode 1)').Found) 'ook bij een proef'
        $rows = @(Get-LabRow -Summary $run.Summary)
        Assert-Equal 'AccountXaml|mislukt|0|het script kon niet worden opgehaald' ($rows[1].Strategy + '|' + $rows[1].Outcome + '|' + $rows[1].Seconds + '|' + $rows[1].Reason) 'de rij van de proef die niet kon starten'
        Assert-Equal 'System|gelukt' ($rows[2].Strategy + '|' + $rows[2].Outcome) 'en de volgende proef lukte'
        Assert-True ($run.Summary -notmatch '\| sysprep-diagnose-2 \| mislukt' -and $run.Summary -notmatch '\| file-sysprep-lab-account-xaml \| mislukt') 'de labstappen staan niet in de tabel van de mislukte stappen'
        Assert-True ($run.Output -match 'Stap sysprep-diagnose-2 is mislukt \(afsluitcode 1\)\. Sysprep-lab: de pipeline noteert het en gaat door\.') 'het log noemt het'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: een fout van de omgeving (onderbroken stap, hangende Run Command) breekt het lab altijd af, met het deel van het lab dat er al was in de samenvatting' -Action {
        $cases = @(
            @{ Name = 'lab6'; Why = 'een onderbroken diagnose-deel'; Option = @{ Capture = 'timeout'; InterruptLabel = 'sysprep-diagnose-2' }; Pattern = 'Stap sysprep-diagnose-2 is mislukt: onderbroken'; Rows = 'gewoon (volle keten)'; Sections = 1; Later = 'sysprep-diagnose-4' },
            @{ Name = 'lab7'; Why = 'een hangende proef'; Option = @{ Capture = 'timeout'; NeverTerminal = 'sysprep-lab-account-xaml' }; Pattern = 'Stap sysprep-lab-account-xaml is mislukt: zonder eindstaat'; Rows = 'gewoon (volle keten)'; Sections = 5; Later = 'sysprep-lab-system' },
            @{ Name = 'lab8'; Why = 'een onderbroken tweede proef'; Option = @{ Capture = 'timeout'; Lab = @{ AccountXaml = 'timeout' }; InterruptLabel = 'sysprep-lab-system' }; Pattern = 'Stap sysprep-lab-system is mislukt: onderbroken'; Rows = 'gewoon (volle keten),AccountXaml'; Sections = 11; Later = 'sysprep-diagnose-1, na system' })
        foreach ($case in $cases) {
            $run = Invoke-VmRun -Name $case.Name -Config $labPath -Option $case.Option
            Assert-True ($run.Error -match $case.Pattern) "$($case.Why): de run faalt met de reden (fout: '$($run.Error)')"
            Assert-True ($run.Error -notmatch 'De build mislukte in') "$($case.Why): het is geen stapfout, dus geen afronding van de diagnose"
            Assert-True ((Get-LabTimeline) -notcontains $case.Later) "$($case.Why): $($case.Later) draait niet meer"
            Assert-Equal 0 $script:Vm.DeallocateCalls "$($case.Why): geen deallocate"
            Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'vm generalize', 'sig image-version create' }).Count "$($case.Why): geen versie"
            Assert-True (-not $script:Vm.Exists) "$($case.Why): de bouw-VM is weg"
            Assert-Equal $script:Vm.RunCreates $script:Vm.RunDeletes "$($case.Why): elke Run Command is verwijderd"
            Assert-True ($run.Summary.Contains('**Het lab is onderbroken door een fout van de omgeving: niet alle strategieen zijn geprobeerd.**')) "$($case.Why): de samenvatting zegt dat het lab is onderbroken"
            Assert-Equal $case.Rows ((@(Get-LabRow -Summary $run.Summary) | ForEach-Object { $_.Strategy }) -join ',') "$($case.Why): de tabel toont de rijen van wat al klaar was"
            Assert-Equal $case.Sections @($run.Summary -split "\r?\n" | Where-Object { $_.StartsWith('#### ') }).Count "$($case.Why): en de blokken met uitvoer van wat al klaar was"
        }
    }

    Invoke-ImageTest -Name 'Sysprep-lab: zonder sysprepLab, bij een andere reden of als sysprep lukt draait het lab niet; een gewone run met sysprepLab legt de VM vast zoals altijd' -Action {
        $run = Invoke-VmRun -Name 'lab9' -Config $diagnoseConfig -Option @{ Capture = 'timeout' }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\. Er is geen imageversie gemaakt en er komt geen test-VM \(diagnosemodus, buildVm\.continueAfterStepFailure\)\.$') "zonder sysprepLab: de diagnose eindigt zoals voorheen (fout: '$($run.Error)')"
        Assert-Equal 0 @(Get-LabTimeline).Count 'zonder sysprepLab draait geen enkele stap van het lab'
        Assert-True ($run.Summary -notmatch 'Sysprep-diagnose' -and $run.Summary -match '\| prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: sysprep-timeout \|') 'en de samenvatting heeft de sectie niet, wel de reden van de stap'

        $run = Invoke-VmRun -Name 'lab10' -Config $labPath -Option @{ Capture = 'markerMissing' }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): prepare-capture\.' -and $run.Error -notmatch 'sysprep-lab') "een andere reden dan sysprep-timeout of sysprep-failed: geen lab (fout: '$($run.Error)')"
        Assert-Equal 0 @(Get-LabTimeline).Count 'geen enkele stap van het lab'
        Assert-True ($run.Summary -notmatch 'Sysprep-diagnose' -and $run.Summary -match '\| prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: build-marker-missing \|') 'de samenvatting noemt de reden van de stap'

        $run = Invoke-VmRun -Name 'lab11' -Config $labPath -Option @{ FailLabel = @('install-packs') }
        Assert-True ($run.Error -match 'De build mislukte in 1 stap\(pen\): install-packs\.' -and $run.Error -notmatch 'sysprep-lab') "een mislukte bouwstap en een gewone Capture die slaagt: geen lab (fout: '$($run.Error)')"
        Assert-Equal 0 @(Get-LabTimeline).Count 'geen enkele stap van het lab'
        Assert-True ($run.Summary -notmatch 'Sysprep-diagnose') 'en geen sectie'

        $run = Invoke-VmRun -Name 'lab12' -Config $labPath
        Assert-Equal '' $run.Error "een gewone run met sysprepLab slaagt als er niets mislukt (fout: '$($run.Error)')"
        Assert-Equal 0 @(Get-LabTimeline).Count 'het lab draait dan niet'
        Assert-Equal 2 @($script:Vm.Versions.Keys).Count 'er zijn twee versies gemaakt'
        Assert-Equal 1 $script:Vm.DeallocateCalls 'en de VM is vrijgegeven en gegeneraliseerd'
        Assert-True ($run.Summary -notmatch 'Sysprep-diagnose') 'zonder sectie in de samenvatting'
        Assert-Equal 3000 (Get-FakeRunTimeout -Label 'prepare-capture') 'de gewone Capture krijgt hoogstens 50 minuten'
    }

    Invoke-ImageTest -Name 'Sysprep-strategie: de gewone Capture krijgt -Strategy (standaard StartProcess), de strategie staat in de preflight, de stap en de samenvatting; slaagt ze, dan komt er een imageversie, ook met sysprepLab; er is geen keten van strategieen' -Action {
        # De stap en de plannen: de productieset, elk met zijn eigen -Strategy en de wachttijd.
        foreach ($name in 'Account', 'TaskS4U', 'StartProcess') {
            $configObject = Read-ImageConfig -Path (Set-LabConfig -Name ('rise-strategie-' + $name) -NoLab -CaptureStrategy $name) -RepositoryRoot $script:Repo -CheckPacks
            $scripts = Get-VmBuildScriptInfo -RepositoryRoot $script:Repo -Repository 'tinodo/rise' -CommitSha $sha -WindowsUpdate $false -SysprepTimeout -CaptureStrategy $name
            $planned = New-ImageBuildParameters -Config $configObject -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
                -PayloadScriptSha256 ('b' * 64) -PostPackSteps $postPack -VmScripts $scripts -Now $baseTime
            Assert-Equal $name $planned.CaptureStrategy "de plannen noemen de strategie $name"
            $capturePlan = @($planned.CaptureSteps | Where-Object { [string] $_['name'] -eq 'prepare-capture' })[0]
            $callOf = { param($Step) (@($Step['inline'] | Where-Object { $_ -match "^\s*& '" })[0]).Trim() }
            Assert-Equal "& 'C:\Windows\Temp\rise-step-prepare-capture.ps1' -Apply -Phase 'Capture' -Strategy '$name' -SysprepTimeoutSeconds '480'" (& $callOf $capturePlan) "de gewone Capture krijgt -Strategy $name"
            $markPlan = @($planned.MarkSteps | Where-Object { [string] $_['name'] -eq 'prepare-capture-mark' })[0]
            Assert-Equal "& 'C:\Windows\Temp\rise-step-prepare-capture-mark.ps1' -Apply -Phase 'Mark'" (& $callOf $markPlan) 'de fase Mark krijgt geen strategie'
        }
        Assert-Equal 'StartProcess' $expectedSteps.CaptureStrategy 'zonder sleutel in de configuratie is de strategie StartProcess'
        Assert-Throws { New-PrepareCaptureStep -Phase Capture -Script $fixtureCaptureScript -Strategy 'AccountXaml' } 'niet voor de gewone Capture' 'een strategie die alleen voor het lab is, bestaat niet voor de gewone Capture'
        $none = @(New-PrepareCaptureStep -Phase Capture -Script $fixtureCaptureScript)
        Assert-True (((@($none[1]['inline'])) -join "`n") -notmatch "-Strategy") 'zonder strategie krijgt de aanroep er geen (het script gebruikt zijn eigen standaard)'

        # De preflight toont de strategie, behalve in de controlerun (daar is geen gewone Capture).
        $pre = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-VmContext -Config 'image/config/rise-test.json' -Directory 'strat-pre') }
        Assert-Equal '' $pre.Error "de preflight slaagt (fout: '$($pre.Error)')"
        Assert-True ($pre.Output -match 'Sysprep draait in de gewone Capture met de strategie StartProcess \(buildVm\.sysprepStrategy; de productieset is Account, TaskS4U, StartProcess, standaard StartProcess\)\. Er is geen keten') 'de preflight noemt de strategie en dat er geen keten is'
        $controlPre = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-VmContext -Config $labControlPath -Directory 'strat-pre-control') }
        Assert-True ($controlPre.Output -notmatch 'Sysprep draait in de gewone Capture') 'de controlerun heeft geen gewone Capture en dus geen regel over de strategie'
        Assert-True ($pre.Output -notmatch 'Let op: op een kale Azure-VM') 'StartProcess (de standaard) krijgt geen waarschuwing'
        # Account en TaskS4U blijven kiesbaar, maar de control-run liet op een kale Azure-VM zien dat ze er geen proces starten: de preflight zegt het.
        foreach ($weakName in 'Account', 'TaskS4U') {
            $weakPath = Set-LabConfig -Name ('rise-strategie-pre-' + $weakName) -NoLab -CaptureStrategy $weakName
            $weakPre = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-VmContext -Config $weakPath -Directory ('strat-pre-' + $weakName)) }
            Assert-Equal '' $weakPre.Error "de preflight met $weakName slaagt (fout: '$($weakPre.Error)')"
            Assert-True ($weakPre.Output -match ('Let op: op een kale Azure-VM \(control-run, zonder de lockdown van de volle keten\) startte de taak van de strategie ' + $weakName + ' nooit een proces \(sysprep-not-started\); StartProcess slaagde daar\. Account en TaskS4U blijven kiesbaar, maar starten op die VM niet\.')) "de preflight zegt wat de control-run liet zien: $weakName"
        }

        # Een hele run met de standaard (StartProcess): de stap op de VM, de samenvatting en de versies.
        $run = Invoke-VmRun -Name 'strat1'
        Assert-Equal '' $run.Error "een run met de standaardstrategie slaagt (fout: '$($run.Error)')"
        $captureText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"prepare-capture"') })[0]
        Assert-True ($captureText.Contains("rise-step-prepare-capture.ps1' -Apply -Phase 'Capture' -Strategy 'StartProcess'")) 'de gewone Capture draait op de VM met -Strategy StartProcess'
        Assert-Equal 2 @($script:Vm.Versions.Keys).Count 'er zijn twee versies gemaakt'
        Assert-True ($run.Summary -match '- Sysprep draait in de gewone Capture met de strategie StartProcess \(buildVm\.sysprepStrategy; de productieset is Account, TaskS4U, StartProcess\)\. Er is geen keten') 'de samenvatting noemt de strategie'
        Assert-True ($run.Summary -match '- Sysprep is gelukt met de strategie StartProcess \(RISE-CAPTURE meldt dezelfde strategie als buildVm\.sysprepStrategy\)\.') 'en dat het script dezelfde strategie meldt'
        Assert-True ($run.Summary -notmatch 'Waarschuwing: Prepare-Capture\.ps1 meldde') 'zonder waarschuwing over de strategie'
        Assert-True ($run.Output -match 'Sysprep draait in de gewone Capture met de strategie StartProcess \(buildVm\.sysprepStrategy\)\.') 'en het log noemt haar'
        Assert-True ($run.Summary -notmatch 'Let op: op een kale Azure-VM' -and $run.Output -notmatch 'Let op: op een kale Azure-VM') 'StartProcess: geen opmerking over wat de control-run liet zien'

        # Een andere strategie uit de productieset gaat zoals ze is.
        $s4uPath = Set-LabConfig -Name 'rise-strategie-s4u-run' -NoLab -CaptureStrategy 'TaskS4U'
        $run = Invoke-VmRun -Name 'strat2' -Config $s4uPath -Option @{ ReportedStrategy = 'TaskS4U' }
        Assert-Equal '' $run.Error "TaskS4U: de run slaagt (fout: '$($run.Error)')"
        $captureText = @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"prepare-capture"') })[0]
        Assert-True ($captureText.Contains("-Apply -Phase 'Capture' -Strategy 'TaskS4U' -SysprepTimeoutSeconds '480'")) 'TaskS4U staat in de aanroep'
        Assert-True ($run.Summary -match '- Sysprep is gelukt met de strategie TaskS4U ') 'en in de samenvatting'
        Assert-True ($run.Summary -match '- Let op: op een kale Azure-VM \(control-run, zonder de lockdown van de volle keten\) startte de taak van de strategie TaskS4U nooit een proces') 'TaskS4U: de samenvatting zegt wat de control-run op een kale Azure-VM liet zien'

        # Meldt het script geen of een andere strategie, dan is dat een waarschuwing (geen fout: het bewijs blijft de ImageState).
        $run = Invoke-VmRun -Name 'strat3' -Option @{ ReportedStrategy = '' }
        Assert-Equal '' $run.Error "een script dat geen strategie meldt, laat de run slagen (fout: '$($run.Error)')"
        Assert-True ($run.Summary -match '- Waarschuwing: Prepare-Capture\.ps1 meldde geen strategie in RISE-CAPTURE; gevraagd was StartProcess \(buildVm\.sysprepStrategy\)\.') 'met een waarschuwing'
        $run = Invoke-VmRun -Name 'strat3b' -Option @{ ReportedStrategy = 'Account' }
        Assert-Equal '' $run.Error "ook een andere strategie laat de run slagen (fout: '$($run.Error)')"
        Assert-True ($run.Summary -match '- Waarschuwing: Prepare-Capture\.ps1 meldde de strategie Account in RISE-CAPTURE; gevraagd was StartProcess') 'met een waarschuwing die beide noemt'

        # Met sysprepLab en een gewone Capture die slaagt: een imageversie en geen lab (de strategie van de gewone Capture is niet die van het lab).
        $withLab = Set-LabConfig -Name 'rise-strategie-lab' -Strategy @('TaskS4U', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin') -LabMinutes 5 -CaptureStrategy 'StartProcess'
        $run = Invoke-VmRun -Name 'strat4' -Config $withLab
        Assert-Equal '' $run.Error "sysprepLab met een gewone Capture die slaagt: de run slaagt (fout: '$($run.Error)')"
        Assert-Equal 0 @(Get-LabTimeline).Count 'het lab draait niet'
        Assert-Equal 2 @($script:Vm.Versions.Keys).Count 'er zijn twee versies gemaakt'
        Assert-True ($run.Summary -notmatch 'Sysprep-diagnose') 'zonder sectie in de samenvatting'
        Assert-Equal 1 $script:Vm.DeallocateCalls 'en de VM is vrijgegeven en gegeneraliseerd'

        # Faalt de gewone Capture, dan blijft het lab diagnose: de strategie van de gewone Capture staat in de aanleiding, er komt geen versie en er is geen tweede gewone Capture.
        $run = Invoke-VmRun -Name 'strat5' -Config $withLab -Option @{ Capture = 'notstarted'; Lab = @{ TaskS4U = 'notstarted'; TaskBuiltinAdmin = 'ok' } }
        Assert-True ($run.Error -match 'Sysprep lukte met strategie TaskBuiltinAdmin \(sysprep-lab\)') "het lab draait na een mislukte gewone Capture (fout: '$($run.Error)')"
        Assert-Equal 0 @($script:Vm.Versions.Keys).Count 'er is geen imageversie'
        Assert-Equal 1 @($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"prepare-capture"') }).Count 'de gewone Capture draait een keer: er is geen keten van strategieen'
        Assert-Equal 0 @($script:Vm.ScriptTexts | Where-Object { $_.Contains("-Phase 'Capture' -Strategy 'TaskS4U'") -and -not $_.Contains(' -Lab ') }).Count 'en geen tweede gewone Capture met een andere strategie'
        Assert-True ($run.Summary -match '(?m)^Aanleiding: de gewone Capture \(strategie StartProcess\) faalde met sysprep-not-started ') 'de aanleiding noemt de strategie van de gewone Capture'
        Assert-Equal 'TaskS4U,TaskBuiltinAdmin' ((@(Get-LabRow -Summary $run.Summary) | Where-Object { $_.Strategy -ne 'gewoon (volle keten)' } | ForEach-Object { $_.Strategy }) -join ',') 'de proeven van het lab zijn de strategieen van sysprepLab, tot er een slaagt'

        # De StartProcess-vorm van sysprep-not-started: het proces start niet (LogonUser of CreateProcessAsUser faalt) of de native hulpklasse is niet te compileren. Ook dan draait het lab.
        foreach ($case in @(@{ Name = 'strat6'; Mode = 'processstartfailed'; Reason = 'process-start-failed' }, @{ Name = 'strat7'; Mode = 'nativefailed'; Reason = 'native-compile-failed' })) {
            $run = Invoke-VmRun -Name $case.Name -Config $withLab -Option @{ Capture = $case.Mode; Lab = @{ TaskS4U = 'ok' } }
            Assert-True ($run.Error -match 'Sysprep lukte met strategie TaskS4U \(sysprep-lab\)') "$($case.Reason): het lab draait (fout: '$($run.Error)')"
            Assert-True ($run.Summary -match ('(?m)^Aanleiding: de gewone Capture \(strategie StartProcess\) faalde met ' + $case.Reason + ' ')) "$($case.Reason): de aanleiding noemt de reden"
            Assert-True ($run.Summary -match ('\| prepare-capture \| mislukt \| 1 \| RISE-CAPTURE: ' + $case.Reason + ' \|')) "$($case.Reason): de stap noemt de reden van het script"
            Assert-Equal 0 @($script:Vm.Versions.Keys).Count "$($case.Reason): er is geen imageversie"
        }

        # De controlerun heeft geen gewone Capture: geen strategie in de notities.
        $control = Invoke-VmRun -Name 'strat8' -Config $labControlPath -Option @{ Lab = @{ AccountXaml = 'ok' } }
        Assert-True ($control.Summary -notmatch 'Sysprep draait in de gewone Capture') 'de controlerun noemt geen strategie van de gewone Capture'
    }

    Invoke-ImageTest -Name 'Sysprep-strategie: de preflight eist -Strategy met de strategie van de configuratie in zijn ValidateSet (of als tekst zonder ValidateSet) en stopt een run voor er iets in Azure is gemaakt' -Action {
        $captureSource = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'build\vm\Prepare-Capture.ps1') -Raw
        foreach ($name in $script:SysprepProductionStrategies) {
            Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $captureSource -CaptureStrategy $name).Count "het echte Prepare-Capture.ps1 kent -Strategy $name"
        }
        $set = "[ValidateSet('Account', 'TaskS4U', 'StartProcess')] "
        $sample = "param([switch] `$Apply, [ValidateSet('Capture', 'Mark')] [string] `$Phase = 'Capture', $set[string] `$Strategy = 'Account')`n'RISE-MARK {""ok"":true,""marked"":true}'`n'RISE-CAPTURE {""ok"":true,""state"":""x""}'`n"
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample -CaptureStrategy 'StartProcess').Count 'een script met -Strategy voldoet'
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample.Replace('$Strategy', '$Aanpak')).Count 'zonder strategie in de aanvraag is een script zonder -Strategy geen bezwaar'
        foreach ($case in @(
                @{ Text = $sample.Replace('$Strategy', '$Aanpak'); Pattern = 'de parameter -Strategy ontbreekt' },
                @{ Text = $sample.Replace("'TaskS4U', ", ''); Pattern = '-Strategy kent de strategie TaskS4U niet'; Name = 'TaskS4U' },
                @{ Text = $sample.Replace(", 'StartProcess'", ''); Pattern = '-Strategy kent de strategie StartProcess niet' },
                @{ Text = $sample.Replace($set, ''); Pattern = '-Strategy kent de strategie StartProcess niet' })) {
            $name = 'StartProcess'
            if ($case.ContainsKey('Name')) { $name = [string] $case.Name }
            $found = @(Get-PrepareCaptureContractProblem -ScriptText $case.Text -CaptureStrategy $name)
            Assert-True (($found -join ' | ') -match $case.Pattern) "de afwijking wordt genoemd: $($case.Pattern) (gevonden: $($found -join ' | '))"
        }
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText ($sample.Replace($set, '') + "'StartProcess'`n") -CaptureStrategy 'StartProcess').Count 'zonder ValidateSet volstaat de naam als tekst in het script'
        # Het lab en de gewone Capture samen: elke strategie van beide moet erin staan, en een strategie die in beide staat telt een keer.
        $both = @(Get-PrepareCaptureContractProblem -ScriptText $sample.Replace("'TaskS4U', ", '') -SysprepTimeout -Lab -Strategy @('TaskS4U', 'StartProcess') -CaptureStrategy 'StartProcess')
        Assert-Equal 1 @($both | Where-Object { $_ -match 'TaskS4U' }).Count 'de strategie van het lab die ontbreekt, wordt een keer genoemd'

        $capture = Join-Path $script:Repo 'image\build\vm\Prepare-Capture.ps1'
        $original = Get-Content -LiteralPath $capture -Raw
        try {
            [IO.File]::WriteAllText($capture, [regex]::Replace($original, '\$Strategy\b', '$Aanpak'))
            $run = Invoke-VmRun -Name 'strat-p1'
            Assert-True ($run.Error -match "Prepare-Capture\.ps1 past niet bij de pipeline: de parameter -Strategy ontbreekt\. De pipeline roept het script aan met -Apply -Phase 'Mark' en -Apply -Phase 'Capture' -Strategy 'StartProcess'") "een script zonder -Strategy stopt de run, ook zonder sysprepLab (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls).Count 'en er is niets naar Azure gegaan'
        }
        finally {
            [IO.File]::WriteAllText($capture, $original)
        }
    }

    Invoke-ImageTest -Name 'Sysprep-lab: de maximale stapduur van de Capture-stap ligt boven de wachttijd van sysprep (wachttijd + 30 minuten, minstens 50), en een proef krijgt zijn duur + 30 minuten' -Action {
        foreach ($case in @(@{ Minutes = 0; Expected = 50 }, @{ Minutes = 2; Expected = 50 }, @{ Minutes = 20; Expected = 50 }, @{ Minutes = 21; Expected = 51 }, @{ Minutes = 30; Expected = 60 }, @{ Minutes = 50; Expected = 80 })) {
            Assert-Equal $case.Expected (Get-VmCaptureStepMinutes -Session ([pscustomobject]@{ SysprepTimeoutMinutes = $case.Minutes })) "wachttijd $($case.Minutes) minuten"
        }
        foreach ($minutes in 2..50) {
            Assert-True ((Get-VmCaptureStepMinutes -Session ([pscustomobject]@{ SysprepTimeoutMinutes = $minutes })) -gt $minutes) "de stapduur ligt boven de wachttijd van $minutes minuten"
        }
        $run = Invoke-VmRun -Name 'lab13' -Config (Set-LabConfig -Name 'rise-lab-long' -SysprepMinutes 50 -LabMinutes 30) -Option @{ Capture = 'timeout'; Lab = @{ AccountXaml = 'ok' } }
        Assert-True ($run.Error -match 'Sysprep lukte met strategie AccountXaml') "de run eindigt zoals bedoeld (fout: '$($run.Error)')"
        Assert-Equal 4800 (Get-FakeRunTimeout -Label 'prepare-capture') 'prepare-capture: 50 + 30 = 80 minuten'
        Assert-Equal 3600 (Get-FakeRunTimeout -Label 'sysprep-lab-account-xaml') 'een proef: 30 + 30 = 60 minuten'
        Assert-Equal 600 (Get-FakeRunTimeout -Label 'sysprep-diagnose-4') 'een diagnose-deel: 10 minuten'
        Assert-True ((@($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"prepare-capture"') })[0]).Contains("-SysprepTimeoutSeconds '3000'")) 'de gewone Capture krijgt 50 minuten in seconden'
        Assert-True ((@($script:Vm.ScriptTexts | Where-Object { $_.Contains('RISE-STEP {"name":"sysprep-lab-account-xaml"') })[0]).Contains("-SysprepTimeoutSeconds '1800'")) 'en een proef 30 minuten in seconden'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: het oordeel over een proef (gelukt, timeout, mislukt), het herkennen van een sysprep-fout van de gewone Capture, en de samenvatting zonder lab' -Action {
        $okLine = 'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"System","lab":true}'
        $cases = @(
            @{ Why = 'ok, goede strategie'; Output = "ruis`n$okLine`nEXIT=0"; StepOk = $true; StepReason = ''; Outcome = 'gelukt'; Reason = ''; Note = '' },
            @{ Why = 'ok zonder strategie'; Output = 'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}'; StepOk = $true; StepReason = ''; Outcome = 'gelukt'; Reason = ''; Note = 'de resultaatregel noemt de strategie niet' },
            @{ Why = 'ok met een andere strategie'; Output = 'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"Anders"}'; StepOk = $true; StepReason = ''; Outcome = 'gelukt'; Reason = ''; Note = 'de resultaatregel noemt de strategie Anders' },
            @{ Why = 'sysprep-timeout'; Output = 'RISE-CAPTURE {"ok":false,"reason":"sysprep-timeout","strategy":"System","lab":true}'; StepOk = $false; StepReason = 'RISE-CAPTURE: sysprep-timeout'; Outcome = 'timeout'; Reason = 'sysprep-timeout'; Note = '' },
            @{ Why = 'sysprep-failed'; Output = 'RISE-CAPTURE {"ok":false,"reason":"sysprep-failed","strategy":"System","lab":true}'; StepOk = $false; StepReason = 'RISE-CAPTURE: sysprep-failed'; Outcome = 'mislukt'; Reason = 'sysprep-failed'; Note = '' },
            @{ Why = 'sysprep-not-started'; Output = 'RISE-CAPTURE {"ok":false,"reason":"sysprep-not-started","strategy":"TaskS4U","lab":true}'; StepOk = $false; StepReason = 'RISE-CAPTURE: sysprep-not-started'; Outcome = 'mislukt'; Reason = 'sysprep-not-started'; Note = '' },
            @{ Why = 'process-start-failed'; Output = 'RISE-CAPTURE {"ok":false,"reason":"process-start-failed","strategy":"StartProcess","lab":true}'; StepOk = $false; StepReason = 'RISE-CAPTURE: process-start-failed'; Outcome = 'mislukt'; Reason = 'process-start-failed'; Note = '' },
            @{ Why = 'geen resultaatregel en een afsluitcode'; Output = 'iets gebeurd'; StepOk = $false; StepReason = ''; Outcome = 'mislukt'; Reason = 'geen resultaatregel RISE-CAPTURE'; Note = '' },
            @{ Why = 'geen resultaatregel en afsluitcode 0'; Output = 'iets gebeurd'; StepOk = $true; StepReason = ''; Outcome = 'mislukt'; Reason = 'geen resultaatregel RISE-CAPTURE'; Note = '' },
            @{ Why = 'ok met een andere ImageState'; Output = 'RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_COMPLETE","strategy":"System"}'; StepOk = $true; StepReason = ''; Outcome = 'mislukt'; Reason = 'RISE-CAPTURE zonder ok true en de ImageState van sysprep'; Note = '' },
            @{ Why = 'ok, maar de stap gaf een afsluitcode'; Output = $okLine; StepOk = $false; StepReason = ''; Outcome = 'mislukt'; Reason = 'de stap eindigde met een afsluitcode anders dan 0'; Note = '' })
        foreach ($case in $cases) {
            $verdict = Get-VmLabVerdict -Output $case.Output -StepOk $case.StepOk -StepReason $case.StepReason -Strategy 'System'
            Assert-Equal "$($case.Outcome)|$($case.Reason)|$($case.Note)" "$($verdict.Outcome)|$($verdict.Reason)|$($verdict.Note)" "oordeel bij $($case.Why)"
        }

        $session = [pscustomobject]@{ StepResults = [System.Collections.Generic.List[object]]::new(); LastRun = [pscustomobject]@{ Label = 'prepare-capture'; Seconds = 321 } }
        Assert-True ($null -eq (Get-VmSysprepFailure -Session $session)) 'zonder stappen is er geen sysprep-fout'
        $addResult = { param($Name, $Outcome, $Reason) $session.StepResults.Add([pscustomobject]@{ Name = $Name; Outcome = $Outcome; ExitCode = '1'; Reason = $Reason; AfterFailure = $false; Tail = @() }) }
        & $addResult 'prepare-capture' 'mislukt' 'RISE-CAPTURE: sysprep-timeout'
        $failure = Get-VmSysprepFailure -Session $session
        Assert-Equal 'prepare-capture|sysprep-timeout|321' "$($failure.Step)|$($failure.Reason)|$($failure.Seconds)" 'sysprep-timeout van prepare-capture, met de duur van de Run Command'
        $session.LastRun = [pscustomobject]@{ Label = 'iets-anders'; Seconds = 9 }
        Assert-Equal 0 (Get-VmSysprepFailure -Session $session).Seconds 'zonder Run Command van die stap is de duur 0'
        $session.StepResults.Clear()
        $session.LastRun = [pscustomobject]@{ Label = 'diagnose-prepare-capture'; Seconds = 400 }
        & $addResult 'diagnose-prepare-capture' 'mislukt' 'RISE-CAPTURE: sysprep-failed'
        Assert-Equal 'diagnose-prepare-capture|sysprep-failed|400' "$((Get-VmSysprepFailure -Session $session).Step)|$((Get-VmSysprepFailure -Session $session).Reason)|$((Get-VmSysprepFailure -Session $session).Seconds)" 'ook de gewone Capture als diagnose en sysprep-failed'
        $session.StepResults.Clear()
        $session.LastRun = [pscustomobject]@{ Label = 'prepare-capture'; Seconds = 77 }
        & $addResult 'prepare-capture' 'mislukt' 'RISE-CAPTURE: sysprep-not-started'
        Assert-Equal 'prepare-capture|sysprep-not-started|77' "$((Get-VmSysprepFailure -Session $session).Step)|$((Get-VmSysprepFailure -Session $session).Reason)|$((Get-VmSysprepFailure -Session $session).Seconds)" 'sysprep-not-started start het lab ook'
        # De StartProcess-vorm van sysprep-not-started (het proces startte niet, of de native hulpklasse is niet te compileren) start het lab ook.
        foreach ($startReason in 'process-start-failed', 'native-compile-failed') {
            $session.StepResults.Clear()
            & $addResult 'prepare-capture' 'mislukt' "RISE-CAPTURE: $startReason"
            Assert-Equal "prepare-capture|$startReason|77" "$((Get-VmSysprepFailure -Session $session).Step)|$((Get-VmSysprepFailure -Session $session).Reason)|$((Get-VmSysprepFailure -Session $session).Seconds)" "$startReason start het lab ook"
        }
        foreach ($other in @(
                @{ Name = 'prepare-capture'; Outcome = 'mislukt'; Reason = 'RISE-CAPTURE: build-marker-missing'; Why = 'een andere reden' },
                @{ Name = 'prepare-capture'; Outcome = 'mislukt'; Reason = ''; Why = 'geen reden' },
                @{ Name = 'prepare-capture'; Outcome = 'gelukt'; Reason = ''; Why = 'een stap die slaagde' },
                @{ Name = 'file-prepare-capture'; Outcome = 'mislukt'; Reason = 'RISE-CAPTURE: sysprep-timeout'; Why = 'een andere stap' },
                @{ Name = 'sysprep-lab-system'; Outcome = 'mislukt'; Reason = 'RISE-CAPTURE: sysprep-timeout'; Why = 'een proef van het lab zelf' })) {
            $session.StepResults.Clear()
            & $addResult $other.Name $other.Outcome $other.Reason
            Assert-True ($null -eq (Get-VmSysprepFailure -Session $session)) "geen sysprep-fout bij $($other.Why)"
        }
        $session.StepResults.Clear()
        & $addResult 'prepare-capture' 'mislukt' 'RISE-CAPTURE: sysprep-timeout'
        & $addResult 'remove-build-account' 'gelukt' ''
        Assert-True ($null -eq (Get-VmSysprepFailure -Session $session)) 'alleen de laatste stap telt'
        Assert-Equal 0 @(Get-VmSysprepLabSummaryLine -Lab $null).Count 'zonder record van het lab geeft de samenvatting niets'
    }

    Invoke-ImageTest -Name 'Sysprep-lab: de preflight eist -SysprepTimeoutSeconds, -Part (met deel 6), -Lab, -Strategy (met alle zeven de strategieen), -WeggegooideVm, -Phase Diagnose en elke strategie van de configuratie alleen als de configuratie ze vraagt, en stopt een run voor er iets in Azure is gemaakt' -Action {
        $strategySet = "[ValidateSet('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')] "
        $sample = "param([switch] `$Apply, [ValidateSet('Capture', 'Mark', 'Diagnose')] [string] `$Phase = 'Capture', [ValidateRange(1, 6)] [int] `$Part = 1, [switch] `$Lab, $strategySet[string] `$Strategy = 'Account', [switch] `$WeggegooideVm, [int] `$SysprepTimeoutSeconds = 1200)`n'RISE-MARK {""ok"":true,""marked"":true}'`n'RISE-CAPTURE {""ok"":true,""state"":""x""}'`n"
        $strategies = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample -SysprepTimeout -Lab -Strategy $strategies).Count 'een script met het sysprep-lab voldoet'
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample.Replace('$Lab,', '$Proef,')).Count 'zonder sysprepLab in de configuratie is een script zonder -Lab geen bezwaar'
        foreach ($case in @(
                @{ Text = $sample.Replace('$SysprepTimeoutSeconds', '$Wacht'); Pattern = 'de parameter -SysprepTimeoutSeconds ontbreekt' },
                @{ Text = $sample.Replace('$Part', '$Deel'); Pattern = 'de parameter -Part ontbreekt' },
                @{ Text = $sample.Replace('$Lab,', '$Proef,'); Pattern = 'de parameter -Lab ontbreekt' },
                @{ Text = $sample.Replace('$WeggegooideVm', '$Weg'); Pattern = 'de parameter -WeggegooideVm ontbreekt' },
                @{ Text = $sample.Replace('$Strategy', '$Aanpak'); Pattern = 'de parameter -Strategy ontbreekt' },
                @{ Text = $sample.Replace("'Capture', 'Mark', 'Diagnose'", "'Capture', 'Mark'"); Pattern = '-Phase kent de waarde Diagnose niet' },
                @{ Text = $sample.Replace("'AccountXaml', ", ''); Pattern = '-Strategy kent de strategie AccountXaml niet' },
                @{ Text = $sample.Replace("'TaskS4U', ", ''); Pattern = '-Strategy kent de strategie TaskS4U niet' },
                @{ Text = $sample.Replace(", 'StartProcessBuiltinAdmin'", ''); Pattern = '-Strategy kent de strategie StartProcessBuiltinAdmin niet' },
                @{ Text = $sample.Replace('ValidateRange(1, 6)', 'ValidateRange(1, 5)'); Pattern = '-Part laat het deel 6 niet toe' },
                @{ Text = $sample.Replace($strategySet, ''); Pattern = '-Strategy kent de strategie System niet' })) {
            $found = @(Get-PrepareCaptureContractProblem -ScriptText $case.Text -SysprepTimeout -Lab -Strategy $strategies)
            Assert-True (($found -join ' | ') -match $case.Pattern) "de afwijking wordt genoemd: $($case.Pattern) (gevonden: $($found -join ' | '))"
        }
        $withoutSet = $sample.Replace($strategySet, '') + "'AccountXaml'`n'System'`n"
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $withoutSet -SysprepTimeout -Lab -Strategy @('AccountXaml', 'System')).Count 'zonder ValidateSet bij -Strategy volstaat de naam als tekst in het script'
        Assert-Equal 0 @(Get-PrepareCaptureContractProblem -ScriptText $sample.Replace('[ValidateRange(1, 6)] ', '') -SysprepTimeout -Lab -Strategy $strategies).Count 'zonder ValidateRange bij -Part is er geen bezwaar'
        $onlyTimeout = @(Get-PrepareCaptureContractProblem -ScriptText $sample.Replace('$SysprepTimeoutSeconds', '$Wacht').Replace('$Lab,', '$Proef,') -SysprepTimeout)
        Assert-Equal 'de parameter -SysprepTimeoutSeconds ontbreekt' ($onlyTimeout -join ' | ') 'met alleen een wachttijd in de configuratie eist de preflight alleen -SysprepTimeoutSeconds'

        $capture = Join-Path $script:Repo 'image\build\vm\Prepare-Capture.ps1'
        $original = Get-Content -LiteralPath $capture -Raw
        try {
            [IO.File]::WriteAllText($capture, [regex]::Replace($original, '\$Lab\b', '$Proef'))
            $run = Invoke-VmRun -Name 'lab-p1' -Config $labPath
            Assert-True ($run.Error -match 'Prepare-Capture\.ps1 past niet bij de pipeline: .*de parameter -Lab ontbreekt') "een script zonder -Lab stopt een run met sysprepLab (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls).Count 'en er is niets naar Azure gegaan'
            $plain = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-VmContext -Config 'image/config/rise-test.json' -Directory 'lab-p2') }
            Assert-Equal '' $plain.Error "dezelfde script is voldoende voor een configuratie zonder sysprepLab (fout: '$($plain.Error)')"
            [IO.File]::WriteAllText($capture, [regex]::Replace($original, '\$SysprepTimeoutSeconds\b', '$Wacht'))
            $run = Invoke-VmRun -Name 'lab-p3' -Config (Set-LabConfig -Name 'rise-timeout-only' -NoLab)
            Assert-True ($run.Error -match 'Prepare-Capture\.ps1 past niet bij de pipeline: de parameter -SysprepTimeoutSeconds ontbreekt') "een script zonder -SysprepTimeoutSeconds stopt een run met sysprepTimeoutMinutes (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls).Count 'ook dan is er niets naar Azure gegaan'
        }
        finally {
            [IO.File]::WriteAllText($capture, $original)
        }
    }

    Invoke-ImageTest -Name 'Run (vm): de preflight weigert een build zonder de VM-scripts van het contract, en Update-Windows.ps1 is alleen nodig als Windows Update aan staat' -Action {
        $update = Join-Path $script:Repo 'image\build\vm\Update-Windows.ps1'
        $capture = Join-Path $script:Repo 'image\build\vm\Prepare-Capture.ps1'
        $updateText = Get-Content -LiteralPath $update -Raw
        $captureText = Get-Content -LiteralPath $capture -Raw
        try {
            Remove-Item -LiteralPath $capture
            $run = Invoke-VmRun -Name 'p1' -Mode build
            Assert-True ($run.Error -match 'Prepare-Capture\.ps1') "zonder Prepare-Capture.ps1 stopt de preflight (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls).Count 'en er is niets naar Azure gegaan'
            [IO.File]::WriteAllText($capture, $captureText)
            Remove-Item -LiteralPath $update
            $run = Invoke-VmRun -Name 'p2'
            Assert-True ($run.Error -match 'Update-Windows\.ps1') 'zonder Update-Windows.ps1 stopt de preflight als Windows Update aan staat'
            Assert-Equal 0 @($script:Calls).Count 'en er is niets naar Azure gegaan'
            $smokePreflight = Invoke-Capture -Action { Invoke-ImageBuildPreflight -Context (New-VmContext -Config 'image/config/rise-smoke.json' -Directory 'p3') }
            Assert-Equal '' $smokePreflight.Error "een rooktest zonder Windows Update heeft Update-Windows.ps1 niet nodig (fout: '$($smokePreflight.Error)')"
            Assert-True ($smokePreflight.Output -match 'Windows Update staat uit') 'en de preflight zegt dat Windows Update uit staat'
            # Een Prepare-Capture.ps1 die de fasen niet kent (hier zonder de parameter -Phase) stopt de preflight, voor er iets in Azure is gemaakt.
            [IO.File]::WriteAllText($capture, $captureText.Replace('$Phase', '$Stage'))
            $run = Invoke-VmRun -Name 'p4'
            Assert-True ($run.Error -match 'Prepare-Capture\.ps1 past niet bij de pipeline: de parameter -Phase ontbreekt') "een Prepare-Capture.ps1 zonder -Phase stopt de preflight (fout: '$($run.Error)')"
            Assert-Equal 0 @($script:Calls).Count 'en er is niets naar Azure gegaan'
        }
        finally {
            [IO.File]::WriteAllText($update, $updateText)
            [IO.File]::WriteAllText($capture, $captureText)
        }
    }

    # --- Mode check, opruimen en kosten bij de bouwmethode vm ---

    Invoke-ImageTest -Name 'Check (vm): alleen lezen en valideren, de bouw-VM wordt in de groep van de identiteit gevalideerd, er is geen bouwnetwerk en er staan geen ID''s of wachtwoorden in de samenvatting' -Action {
        $allowed = @('group list', 'provider show', 'group show', 'lock list', 'deployment group validate', 'vm image show')
        $run = Invoke-VmRun -Name 'c1' -Mode check
        Assert-Equal '' $run.Error "de controle slaagt (fout: '$($run.Error)')"
        foreach ($command in @($script:Calls | Select-Object -Unique)) {
            Assert-True ($allowed -contains $command) "alleen lezen en valideren: $command"
        }
        Assert-Equal 2 @($script:Calls | Where-Object { $_ -eq 'provider show' }).Count 'twee providers: Compute en Network'
        $groupsShown = @(for ($i = 0; $i -lt $script:Calls.Count; $i++) { if ($script:Calls[$i] -eq 'group show') { Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--name' } })
        Assert-True ((($groupsShown | Sort-Object) -join ',') -eq 'rg-rise-aib-we,rg-rise-gallery-primary,rg-rise-gallery-standby') 'de galleries en de groep van de identiteit, geen bouwnetwerk'
        $byName = @{}
        for ($i = 0; $i -lt $script:Calls.Count; $i++) {
            if ($script:Calls[$i] -ne 'deployment group validate') { continue }
            $byName[(Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--name')] = Get-OptionValue -Arguments $script:CallArgs[$i] -Name '--resource-group'
        }
        Assert-Equal 3 $byName.Count 'drie validaties: twee galleries en de bouw-VM'
        Assert-Equal 'rg-rise-aib-we' $byName['rise-check-buildvm-1234567890'] 'build-vm.bicep wordt in de groep van de identiteit gevalideerd, die al bestaat'
        Assert-True (@($byName.Keys | Where-Object { $_ -match 'aibnet|template' }).Count -eq 0) 'geen validatie van een bouwnetwerk of een Image Builder-sjabloon'
        Assert-Equal 0 @($script:Vm.Deployments).Count 'er is niets uitgerold'
        Assert-Equal 0 @(Get-ChildItem -LiteralPath $run.Directory -Filter '*buildvm*.parameters.json' -ErrorAction SilentlyContinue).Count 'het parameterbestand met het wachtwoord is verwijderd'
        $summary = $run.Summary
        Assert-True ($summary -match '\*\*Uitkomst: gelukt\.\*\* Gelukt: \d+, mislukt: 0, niet beantwoord: 0 ') 'alle controles zijn gelukt'
        Assert-True ($summary -match 'Validatie van de bouw-VM \(build-vm\.bicep\) in rg-rise-aib-we') 'de samenvatting noemt de validatie van de bouw-VM'
        Assert-True ($summary -match 'Exacte versie van de Marketplace-image gelezen') 'de exacte Marketplace-versie is gelezen'
        Assert-True ($summary -notmatch 'id-rise-aib|Image Builder-sjabloon|bouwnetwerk') 'geen controle van de rechten voor Image Builder en geen bouwnetwerk'
        Assert-True ($summary -match 'RISE-BUDGET vms=0 eur=0\.00') 'er is niets gemaakt en er zijn geen kosten'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $run.Output))) 'geen ID''s in de samenvatting en het log'

        $fail = Invoke-VmRun -Name 'c2' -Mode check -Option @{ ValidateFails = 'rise-check-buildvm-1234567890' }
        Assert-True ($fail.Error -match 'De controle is mislukt') 'een fout in build-vm.bicep valt in de controle op'
        Assert-True ($fail.Summary -match 'InvalidTemplate') 'met de reden uit Azure'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -notin $allowed }).Count 'ook bij een mislukte controle alleen lezen en valideren'
        $gen1 = Invoke-VmRun -Name 'c3' -Mode check -Option @{ Generation = 'V1' }
        Assert-True ($gen1.Error -match 'De controle is mislukt') 'een Gen1-image valt in de controle op'
        Assert-True ($gen1.Summary -match 'niet uitdrukkelijk Gen2') 'met de reden'
        Assert-Equal 2 @($script:Calls | Where-Object { $_ -eq 'deployment group validate' }).Count 'zonder exacte versie wordt de bouw-VM niet gevalideerd'
    }

    Invoke-ImageTest -Name 'Opruimen (vm): de bouw-VM gaat expliciet weg, dan de groep van de run; er is geen sjabloon en geen IT_-groep, en blijft de groep staan, dan mislukt de stap met de kosten erbij' -Action {
        $clock = { $script:Now = $script:Now.AddSeconds(5); $script:Now }
        $sleep = { param($s) $script:Now = $script:Now.AddSeconds($s) }
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean-vm.md'
        New-VmFake
        Set-FakeAz
        $script:Now = $baseTime
        $script:Vm.Groups[$runGroup] = $true
        $script:Vm.Exists = $true
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 45 -Sleep $sleep -Clock $clock }
        Assert-Equal '' $captured.Error "het opruimen slaagt (fout: '$($captured.Error)')"
        $calls = @($script:Calls)
        $vmDelete = [array]::IndexOf($calls, 'vm delete')
        $groupDelete = [array]::IndexOf($calls, 'group delete')
        Assert-True ($vmDelete -ge 0 -and $groupDelete -gt $vmDelete) 'eerst de bouw-VM, dan de groep'
        Assert-Equal 0 @($calls | Where-Object { $_ -like 'image builder*' -and $_ -ne 'image builder list' }).Count 'geen sjabloon om te annuleren of te verwijderen'
        Assert-Equal $runGroup (Get-OptionValue -Arguments $script:CallArgs[$groupDelete] -Name '--name') 'alleen de groep van deze run'
        Assert-True (-not $script:Vm.Exists -and -not $script:Vm.Groups[$runGroup]) 'de VM en de groep zijn weg'
        $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        Assert-True ($summary -match 'Opruimen van de VM''s en de resource group van de run: geslaagd') 'de samenvatting zegt dat het opruimen slaagde'
        Assert-True ($summary -match 'expliciet verwijderd: 1 \(vm-risebuild\)') 'de bouw-VM is expliciet verwijderd'
        Assert-True ($summary -match 'Er stond geen Image Builder-sjabloon in de groep') 'en de samenvatting legt uit waarom er geen sjabloon is'
        Assert-True ($summary -notmatch 'slot op de resource group') 'zonder sjabloon geen verwijzing naar het slot van het bouwnetwerk'
        Assert-True (-not (Test-TextContainsGuid -Text ($summary + $captured.Output))) 'geen ID''s'

        New-VmFake -Options @{ DeleteVmFails = $true }
        Set-FakeAz
        $script:Now = $baseTime
        $script:Vm.Groups[$runGroup] = $true
        $script:Vm.Exists = $true
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean-vm2.md'
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 45 -Sleep $sleep -Clock $clock }
        Assert-Equal '' $captured.Error 'een VM die niet expliciet weggaat, houdt het opruimen niet tegen: de groep gaat er mee weg'
        $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        Assert-True ($summary -match 'NIET expliciet verwijderd: VM vm-risebuild') 'de VM wordt genoemd'

        New-VmFake -Options @{ GroupDeleteStays = $true }
        Set-FakeAz
        $script:Now = $baseTime
        $script:Vm.Groups[$runGroup] = $true
        $script:Vm.Exists = $true
        $env:GITHUB_STEP_SUMMARY = Join-Path $work 'summary-clean-vm3.md'
        $captured = Invoke-Capture -Action { Invoke-RunCleanup -RunId '1234567890' -WaitMinutes 2 -Sleep $sleep -Clock $clock }
        Assert-True ($captured.Error -match 'achtergebleven') 'een groep die blijft staan laat de stap mislukken'
        $summary = Get-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Raw
        Assert-True ($summary -match 'Opruimen van de VM''s en de resource group van de run: NIET geslaagd') 'de samenvatting zegt dat het niet slaagde'
        Assert-True ($summary -match 'met de bouw-VM en zijn schijf, staat nog\. Dat kost geld') 'en dat het geld kost'
        Assert-True ($summary -notmatch 'Container Instance blokkeren') 'zonder sjabloon geen tekst over de Container Instance'
    }

    Invoke-ImageTest -Name 'Kosten (vm): de bouw-VM met zijn netwerk telt mee in de schatting en in de telling voor het budget; een run maakt hoogstens 20 VM''s' -Action {
        $none = Get-RunCostEstimate -BuildStarted $true -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 120
        $network = Get-RunCostEstimate -BuildStarted $true -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 120 -BuildNetworkMinutes 120
        Assert-Equal 1 $network.VmCount 'de bouw-VM telt als een VM'
        Assert-True ($network.VmEur -gt 0 -and $network.VmEur -eq $none.VmEur) 'de prijs van de D4ds_v5 uit de configuratie'
        Assert-True ($none.NetworkEur -eq 0 -and $network.NetworkEur -gt 0) 'de NAT gateway en het openbare IP-adres tellen alleen mee als de pipeline ze maakte'
        Assert-True ($network.Eur -gt $none.Eur) 'het totaal is hoger met het netwerk'
        $withTest = Get-RunCostEstimate -BuildStarted $true -BuildVmSize 'Standard_D4ds_v5' -BuildMinutes 120 -BuildNetworkMinutes 120 -TestVms @(@{ Size = 'Standard_D4s_v5'; Minutes = 30 }, @{ Size = 'Standard_D4s_v5'; Minutes = 30 })
        Assert-Equal 3 $withTest.VmCount 'de bouw-VM en twee test-VM''s'
        Assert-True ($withTest.Eur -gt $network.Eur) 'de test-VM''s tellen mee'
        $notStarted = Get-RunCostEstimate -BuildStarted $false -BuildVmSize 'Standard_D4ds_v5'
        Assert-Equal 0 $notStarted.VmCount 'zonder start geen VM en geen kosten'
        Assert-Equal 0.0 $notStarted.Eur 'geen kosten'
        Assert-Equal 20 (Assert-VmBudget -TestVmCount 19) 'de bouw-VM en 19 test-VM''s zijn precies 20'
        Assert-Throws { Assert-VmBudget -TestVmCount 20 } '21 VM''s' 'meer dan 20 VM''s per run wordt geweigerd'
    }

    $leftovers = @(
        @{ type = 'Microsoft.Network/networkSecurityGroups'; name = 'nsg-risebuild' }
        @{ type = 'Microsoft.Network/publicIPAddresses'; name = 'pip-risebuild' }
        @{ type = 'Microsoft.Network/natGateways'; name = 'ng-risebuild' }
        @{ type = 'Microsoft.Network/virtualNetworks'; name = 'vnet-risebuild' }
        @{ type = 'Microsoft.Network/networkInterfaces'; name = 'vm-risebuild-nic' }
        @{ type = 'Microsoft.Compute/disks'; name = 'vm-risebuild-osdisk' }
        @{ type = 'Microsoft.Compute/virtualMachines'; name = 'vm-risebuild' }
        @{ type = 'Microsoft.Compute/virtualMachines/extensions'; name = 'vm-risebuild/AADLogin' }
    )

    Invoke-ImageTest -Name 'Vaste bouwgroep (vm): de hele build maakt en verwijdert geen resource group, leegt de groep eerst in de goede volgorde en rolt de bouw-VM daarin uit' -Action {
        $run = Invoke-VmRun -Name 'fg1' -Option @{ Leftovers = $leftovers; StuckDeletes = 1 } -BuildResourceGroup 'rg-rise-imagebuild-we'
        Assert-Equal '' $run.Error "de build slaagt (fout: '$($run.Error)')"
        $calls = @($script:Calls)
        Assert-Equal 0 @($calls | Where-Object { $_ -in 'group create', 'group delete' }).Count 'geen resource group gemaakt of verwijderd'
        $groups = @($script:CallArgs | ForEach-Object { Get-OptionValue -Arguments $_ -Name '--resource-group' } | Where-Object { $_ } | Sort-Object -Unique)
        Assert-Equal 'rg-rise-gallery-primary,rg-rise-gallery-standby,rg-rise-imagebuild-we' ($groups -join ',') 'alleen de vaste bouwgroep en de gallerygroepen'
        $buildDeployment = @($script:Vm.Deployments | Where-Object { $_.Name -eq 'rise-buildvm-1234567890' })[0]
        Assert-Equal 'rg-rise-imagebuild-we' $buildDeployment.Group 'de bouw-VM staat in de vaste bouwgroep'

        $deletes = @($calls | Where-Object { $_ -in 'vm delete', 'disk delete', 'network nic', 'network vnet', 'network nat', 'network public-ip', 'network nsg' })
        Assert-Equal 'vm delete,disk delete,network nic,network vnet,network nat,network public-ip,network nsg,network nic,vm delete' ($deletes -join ',') `
            'eerst de VM, dan de schijf en de NIC, dan het netwerk; wat vastzit (de NIC) in een tweede ronde; aan het eind de bouw-VM van deze run'
        $secondNic = [array]::LastIndexOf($calls, 'network nic')
        Assert-True ([array]::IndexOf($calls, 'deployment group create', $secondNic) -gt $secondNic -and [array]::IndexOf($calls, 'vm run-command create') -gt $secondNic) 'de groep is leeg voor de bouw-VM wordt uitgerold'
        Assert-Equal 'vm-risebuild/AADLogin' (@($script:Vm.Leftovers | ForEach-Object { $_.name }) -join ',') 'een onderliggende resource verdwijnt met zijn ouder en wordt niet apart verwijderd'
        Assert-True ($run.Summary -match 'de vaste bouwgroep') 'de samenvatting noemt de vaste bouwgroep'
        Assert-True (-not (Test-TextContainsGuid -Text ($run.Summary + $run.Output))) 'geen ID''s'
    }

    Invoke-ImageTest -Name 'Vaste bouwgroep: alleen bij mode build; een groep die niet leeg te maken is, houdt de build tegen' -Action {
        $check = Invoke-VmRun -Name 'fg2' -Mode check -BuildResourceGroup 'rg-rise-imagebuild-we'
        Assert-True ($check.Error -match 'hoort alleen bij mode build') 'mode check weigert de vaste bouwgroep'
        $stuck = Invoke-VmRun -Name 'fg3' -Option @{ Leftovers = @(@{ type = 'Microsoft.Network/virtualNetworks'; name = 'vnet-risebuild' }); StuckDeletes = 99 } -BuildResourceGroup 'rg-rise-imagebuild-we'
        Assert-True ($stuck.Error -match 'niet leeg te maken') 'een rest die blijft staan, houdt de build tegen'
        Assert-Equal 0 @($script:Vm.Deployments | Where-Object { $_.Name -eq 'rise-buildvm-1234567890' }).Count 'er wordt geen bouw-VM uitgerold'
        Assert-Equal 5 @($script:Calls | Where-Object { $_ -eq 'network vnet' }).Count 'vijf rondes, dan stoppen'
    }

    Invoke-ImageTest -Name 'Legen van de vaste bouwgroep: alleen de groep met de naam en de tags van de inrichting; een onbekend type blijft staan; de groep zelf blijft altijd' -Action {
        Reset-AzSafeState
        New-VmFake -Options @{ Leftovers = @(@{ type = 'Microsoft.Storage/storageAccounts'; name = 'stonbekend' }, @{ type = 'Microsoft.Compute/disks'; name = 'vm-risebuild-osdisk' }) }
        Set-FakeAz
        $script:Vm.Groups['rg-rise-imagebuild-other'] = $true
        Assert-Throws { Clear-AzBuildResourceGroup -Name 'rg-rise-gallery-primary' -Sleep { } } 'rg-rise-imagebuild-' 'een andere naam wordt geweigerd'
        Assert-Throws { Clear-AzBuildResourceGroup -Name 'rg-rise-imagebuild-other' -Sleep { } } 'rise-purpose' 'een groep met een andere bestemming wordt geweigerd'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'resource list', 'disk delete' }).Count 'een geweigerde groep wordt niet gelezen of geleegd'
        $result = Clear-AzBuildResourceGroup -Name 'rg-rise-imagebuild-we' -Sleep { }
        Assert-True $result.Cleared 'alles wat de pipeline maakt is weg'
        Assert-Equal 1 @($result.Deleted).Count 'de schijf'
        Assert-True (($result.Unknown -join ' ') -match 'stonbekend') 'het onbekende type wordt gemeld'
        Assert-Equal 'stonbekend' (@($script:Vm.Leftovers | ForEach-Object { $_.name }) -join ',') 'en blijft staan'
        Assert-Equal 0 @($script:Calls | Where-Object { $_ -in 'group delete', 'group create' }).Count 'de groep zelf blijft'
    }

    Invoke-ImageTest -Name 'Experimenten op de test-VM in de vaste bouwgroep alleen als de sessie die groep als vaste groep heeft' -Action {
        $session = [pscustomobject]@{ ResourceGroup = 'rg-rise-imagebuild-we'; VmName = 'vm-risetest-1' }
        Assert-Throws { Assert-ExperimentTarget -Session $session } 'resource group van de run' 'een sessie zonder vaste groep weigert die groep'
        $session | Add-Member -NotePropertyName BuildResourceGroup -NotePropertyValue 'rg-rise-imagebuild-we'
        Assert-ExperimentTarget -Session $session
        $session.ResourceGroup = 'rg-rise-gallery-primary'
        Assert-Throws { Assert-ExperimentTarget -Session $session } 'resource group van de run' 'en nooit een andere groep'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
    $env:GITHUB_STEP_SUMMARY = $previousSummary
    $env:TEMP = $previousTemp
    $env:TMP = $previousTmp
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
