Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

$registerScript = Join-Path $script:RuntimePayload 'scripts\register-host.ps1'
$agentName = 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.0.0.msi'
$bootLoaderName = 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64-1.0.0.0.msi'

# Een nep-token in de vorm van een JWT, pas tijdens de test samengesteld.
$header = 'ey' + 'JhbGciOiJSUzI1NiJ9'
$payload = 'ey' + 'JmYWtlIjoidG9rZW4tdm9vci1kZS10ZXN0In0'
$signature = 'c2lnbmF0dXJlLXZhbi1kZS10ZXN0LXRva2Vu'
$fakeToken = $header + '.' + $payload + '.' + $signature
$tokenParts = @($fakeToken, $payload, $signature)

function New-RegisterEnvironment {
    param([string] $FirstBootResult = 'success')
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    [void] (New-RuntimeRoot -Path $root)
    $lib = Join-Path $workspace 'lib'
    New-RuntimeLib -Path $lib
    [IO.File]::WriteAllText((Join-Path $root ('vendor\' + $agentName)), 'nep-agent')
    [IO.File]::WriteAllText((Join-Path $root ('vendor\' + $bootLoaderName)), 'nep-bootloader')
    # De build legt de SHA-256 van de installatiebestanden vast in policy\manifest.json; register-host.ps1 controleert ze daartegen.
    $entries = @()
    foreach ($name in $agentName, $bootLoaderName) {
        $sha = (Get-FileHash -LiteralPath (Join-Path $root ('vendor\' + $name)) -Algorithm SHA256).Hash.ToLowerInvariant()
        $entries += ('{"path":"C:\\RISE\\vendor\\' + $name + '","sha256":"' + $sha + '","version":"1.0.0.0"}')
    }
    [IO.File]::WriteAllText((Join-Path $root 'policy\manifest.json'), ('{"schemaVersion":1,"files":[' + ($entries -join ',') + ']}'))
    if ($FirstBootResult) {
        [IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), ('{"schemaVersion":1,"result":"' + $FirstBootResult + '"}'))
    }
    $clock = @{ Now = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc'); Sleeps = 0; Reads = 0 }
    return @{ Workspace = $workspace; Root = $root; Lib = $lib; Runs = (New-Object System.Collections.Generic.List[string]); Clock = $clock }
}

function Remove-RegisterEnvironment {
    param($Environment)
    Set-RiseRoot -Path 'C:\RISE'
    Clear-RiseRedaction
    Remove-RuntimeWorkspace -Path $Environment.Workspace
}

# RegisteredAfter: bij de hoeveelste keer lezen de agent geregistreerd is (1 = meteen, 0 = nooit).
# TokenLeft: het token staat nog in het register (IsRegistered is dan 1, maar de registratie is niet af).
# Enforcement: wat state\enforcement.json zegt voor de registratiepoort: blocked (bewezen), never, error, running, running-stale (de kanarie schreef al 30 minuten niets), other-boot (een staat van een eerdere opstart)
# of none (geen bestand). BlockedAfterReads: de staat is running tot de poort hem zoveel keer las en wordt dan blocked (een kanarie die nog loopt).
function New-RegisterProviders {
    param($Environment, [int[]] $ExitCodes = @(0, 0), [string[]] $Installed = @(), $PolicyValues = @{}, [int] $RegisteredAfter = 1, $AuditValue = $null, [bool] $TokenLeft = $false,
        [string] $Enforcement = 'blocked', [int] $BlockedAfterReads = 0,
        [string] $SignatureStatus = 'Valid', [string] $SignatureSubject = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US')
    $runs = $Environment.Runs
    $clock = $Environment.Clock
    $queue = New-Object System.Collections.Generic.Queue[int]
    foreach ($code in $ExitCodes) { $queue.Enqueue($code) }
    $audit = $AuditValue
    if ($null -eq $audit) { $audit = [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null } }
    $bootTime = [datetime]::SpecifyKind([datetime] '2026-12-21T11:00:00', 'Utc')
    return @{
        Runner             = { param($File, $Arguments, $Seconds)
            [void] $runs.Add($File + '|' + $Arguments)
            return $queue.Dequeue()
        }.GetNewClosure()
        # De handtekening van een installatiebestand (de nepbestanden zijn niet ondertekend): standaard Valid door Microsoft Corporation.
        SignatureReader    = { param($Path) [pscustomobject]@{ Status = $SignatureStatus; Subject = $SignatureSubject; Message = 'nep' } }.GetNewClosure()
        InstalledProducts  = { , $Installed }.GetNewClosure()
        PolicyReader       = { param($Name) if ($PolicyValues.ContainsKey($Name)) { $PolicyValues[$Name] } else { $null } }.GetNewClosure()
        AuditReader        = { $audit }.GetNewClosure()
        RegistrationReader = {
            $clock.Reads++
            $registered = ($RegisteredAfter -gt 0) -and ($clock.Reads -ge $RegisteredAfter)
            $value = 0
            if ($registered -or $TokenLeft) { $value = 1 }
            return [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = $value; TokenBlank = ($registered -and -not $TokenLeft) }
        }.GetNewClosure()
        EnforcementState   = {
            if (-not $clock.ContainsKey('StateReads')) { $clock['StateReads'] = 0 }
            $clock['StateReads']++
            if ($Enforcement -ceq 'none') { return $null }
            $state = $Enforcement
            $recordedBoot = $bootTime
            $written = $clock.Now
            if ($Enforcement -ceq 'other-boot') { $state = 'blocked'; $recordedBoot = $bootTime.AddHours(-3) }
            if ($Enforcement -ceq 'running-stale') { $state = 'running'; $written = $clock.Now.AddMinutes(-30) }
            if ($BlockedAfterReads -gt 0) { $state = 'running'; if ($clock['StateReads'] -ge $BlockedAfterReads) { $state = 'blocked' } }
            return [pscustomobject]@{ schemaVersion = 1; phase = 'boot'; state = $state; bootTime = (Format-RiseTime -Time $recordedBoot); startedTime = (Format-RiseTime -Time $recordedBoot.AddSeconds(50)); time = (Format-RiseTime -Time $written); attempts = 3 }
        }.GetNewClosure()
        BootTime           = { $bootTime }.GetNewClosure()
        Sleep              = { param($Seconds) $clock.Sleeps++; $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure()
        Now                = { $clock.Now }.GetNewClosure()
    }
}

function Invoke-Register {
    param($Environment, [hashtable] $Providers, [string] $Token, [switch] $Apply, [string] $AgentMsi, [string] $BootLoaderMsi, [int] $TimeoutSeconds = 0, [int] $PollSeconds = 0, [int] $EnforcementWait = 0, [int] $EnforcementPoll = 0)
    $arguments = @{ RegistrationToken = $Token; Root = $Environment.Root; LibPath = $Environment.Lib; Providers = $Providers }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($AgentMsi) { $arguments['AgentMsi'] = $AgentMsi }
    if ($BootLoaderMsi) { $arguments['BootLoaderMsi'] = $BootLoaderMsi }
    if ($TimeoutSeconds -gt 0) { $arguments['RegistrationTimeoutSeconds'] = $TimeoutSeconds }
    if ($PollSeconds -gt 0) { $arguments['RegistrationPollSeconds'] = $PollSeconds }
    if ($EnforcementWait -gt 0) { $arguments['EnforcementWaitSeconds'] = $EnforcementWait }
    if ($EnforcementPoll -gt 0) { $arguments['EnforcementPollSeconds'] = $EnforcementPoll }
    $global:Error.Clear()
    $output = & $registerScript @arguments
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Lines = @($output); Text = (@($output) -join "`n") }
}

function Assert-NoToken {
    param([string] $Text, [string] $Where)
    foreach ($part in $tokenParts) {
        Assert-True (-not $Text.Contains($part)) "het token staat niet in $Where"
    }
}

function Get-EverythingWritten {
    param($Environment)
    $text = ''
    foreach ($file in @(Get-ChildItem -LiteralPath $Environment.Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.msi' -and $_.Name -ne 'RiseShell.exe' -and $_.Name -notlike '*.cip' })) {
        $text += [IO.File]::ReadAllText($file.FullName) + "`n"
    }
    return $text
}

Invoke-ImageTest -Name 'register-host: het plan toont de opdrachten met <token> en voert niets uit' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-NoToken -Text $result.Text -Where 'de uitvoer van het plan'
        Assert-True ($result.Text -match 'REGISTRATIONTOKEN=<token>') 'het plan toont de plaats van het token'
        Assert-True ($result.Text -match ('msiexec\.exe /i ".*' + [regex]::Escape($agentName) + '" /quiet /norestart REGISTRATIONTOKEN=<token>')) 'opdracht voor de agent'
        Assert-True ($result.Text -match ('msiexec\.exe /i ".*' + [regex]::Escape($bootLoaderName) + '" /quiet /norestart')) 'opdracht voor de boot loader'
        Assert-True ($result.Text -match 'Geen herstart') 'het plan zegt dat er niet wordt herstart'
        Assert-True ($result.Text -match 'Registratiestatus nu: registered\.') 'het plan meldt de huidige registratiestatus'
        Assert-Equal 0 $environment.Clock.Sleeps 'het plan wacht niet op de registratie'
        Assert-Equal 1 $environment.Clock.Reads 'het plan leest de registratiestatus een keer'
        Assert-Equal 0 $environment.Runs.Count 'msiexec is niet gestart'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'logs'))) 'geen logboek in een plan'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden onder de root'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ })) -join "`n") '$Error'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: weigert zonder geslaagde eerste start of met een onbruikbaar token' -Action {
    foreach ($state in $null, 'failed', 'running') {
        $environment = New-RegisterEnvironment -FirstBootResult $state
        try {
            $label = 'zonder bestand'
            if ($state) { $label = $state }
            $providers = New-RegisterProviders -Environment $environment
            foreach ($apply in $false, $true) {
                $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
                Assert-Equal 1 $result.Exit "eerste start $label (apply=$apply): afsluitcode 1"
                Assert-True ($result.Text -match 'FOUT: de eerste start is niet geslaagd') "melding ($label)"
                Assert-NoToken -Text $result.Text -Where "de uitvoer ($label)"
            }
            Assert-Equal 0 $environment.Runs.Count "msiexec niet gestart ($label)"
            Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) "bestanden ($label)"
        }
        finally {
            Remove-RegisterEnvironment -Environment $environment
        }
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $badToken = $fakeToken + ' --extra-argument'
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $badToken -Apply
        Assert-Equal 1 $result.Exit 'een token met een spatie wordt geweigerd'
        Assert-True ($result.Text -match 'token-characters') 'alleen de reden'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij een onbruikbaar token'
        Assert-True (-not $result.Text.Contains('extra-argument')) 'ook niet een deel van het token'
        Assert-Equal 0 $environment.Runs.Count 'msiexec niet gestart'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden bij een onbruikbaar token'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: de registratiepoort weigert zonder bewijs dat AppLocker in deze opstart een student weigerde (afsluitcode 3, de reden, niets geinstalleerd)' -Action {
    $cases = @(
        @{ Enforcement = 'none'; Code = 'applocker-proof-pending'; Name = 'geen bestand' },
        @{ Enforcement = 'running'; Code = 'applocker-proof-pending'; Name = 'de kanarie loopt' },
        @{ Enforcement = 'other-boot'; Code = 'applocker-proof-pending'; Name = 'een staat van een eerdere opstart' },
        @{ Enforcement = 'never'; Code = 'applocker-not-enforcing'; Name = 'geen blokkade na de ladder' },
        @{ Enforcement = 'error'; Code = 'applocker-proof-error'; Name = 'de kanarie kon niet starten' },
        @{ Enforcement = 'running-stale'; Code = 'applocker-proof-error'; Name = 'de kanarie schreef al 30 minuten niets' })
    foreach ($case in $cases) {
        $environment = New-RegisterEnvironment
        try {
            $providers = New-RegisterProviders -Environment $environment -Enforcement $case.Enforcement
            foreach ($apply in $false, $true) {
                $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
                $label = $case.Name + ' (apply=' + $apply + ')'
                Assert-Equal 3 $result.Exit ($label + ': afsluitcode 3: ' + $result.Text)
                Assert-True ($result.Text -cmatch ('FOUT: ' + $case.Code + ': ')) ($label + ': de reden ' + $case.Code + ' staat in de uitvoer')
                Assert-True ($result.Text -match 'De host wordt niet geregistreerd') ($label + ': de uitvoer zegt dat de host niet wordt geregistreerd')
                Assert-NoToken -Text $result.Text -Where ('de uitvoer (' + $label + ')')
            }
            Assert-Equal 0 $environment.Runs.Count ($case.Name + ': msiexec is niet gestart')
            Assert-Equal 0 $environment.Clock.Sleeps ($case.Name + ': zonder -EnforcementWaitSeconds wacht het script niet')
            $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\register-host.log'))
            Assert-True ($log -match ('registratie geweigerd: ' + $case.Code)) ($case.Name + ': het logboek noemt de reden')
            Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) ('bestanden (' + $case.Name + ')')
        }
        finally {
            Remove-RegisterEnvironment -Environment $environment
        }
    }
}

Invoke-ImageTest -Name 'register-host: -EnforcementWaitSeconds wacht op een kanarie die nog loopt, maar nooit op een definitieve uitkomst, en een plan wacht nooit' -Action {
    # Het bewijs komt tijdens het wachten: daarna volgt de installatie.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Enforcement 'blocked' -BlockedAfterReads 3
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -EnforcementWait 120 -EnforcementPoll 10
        Assert-Equal 0 $result.Exit ('het bewijs komt na twee keer wachten: geregistreerd: ' + $result.Text)
        Assert-Equal 2 $environment.Clock.Sleeps 'twee keer gewacht (de derde keer lezen is bewezen)'
        Assert-Equal 2 $environment.Runs.Count 'daarna zijn agent en boot loader geinstalleerd'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer na het wachten'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Het bewijs komt niet binnen de tijd: afsluitcode 3 na ongeveer de wachttijd, niets geinstalleerd.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Enforcement 'running'
        $started = $environment.Clock.Now
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -EnforcementWait 60 -EnforcementPoll 10
        Assert-Equal 3 $result.Exit ('zonder bewijs binnen de tijd: afsluitcode 3: ' + $result.Text)
        Assert-True ($result.Text -cmatch 'FOUT: applocker-proof-pending: ') 'de reden is pending: later opnieuw proberen'
        Assert-Equal 6 $environment.Clock.Sleeps 'elke 10 seconden gelezen, 60 seconden lang'
        Assert-Equal 60 ([int] ($environment.Clock.Now - $started).TotalSeconds) 'de wachttijd is de opgegeven tijd'
        Assert-Equal 0 $environment.Runs.Count 'niets geinstalleerd'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Een definitieve uitkomst (never, error) wacht niet, ook niet met een lange wachttijd.
    foreach ($final in 'never', 'error') {
        $environment = New-RegisterEnvironment
        try {
            $providers = New-RegisterProviders -Environment $environment -Enforcement $final
            $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -EnforcementWait 600 -EnforcementPoll 10
            Assert-Equal 3 $result.Exit ($final + ': afsluitcode 3')
            Assert-Equal 0 $environment.Clock.Sleeps ($final + ': er is niet gewacht: de uitkomst is definitief voor deze opstart')
        }
        finally {
            Remove-RegisterEnvironment -Environment $environment
        }
    }

    # Een plan wacht nooit, ook niet met -EnforcementWaitSeconds.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Enforcement 'running'
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -EnforcementWait 600 -EnforcementPoll 10
        Assert-Equal 3 $result.Exit 'een plan zonder bewijs weigert ook (afsluitcode 3)'
        Assert-Equal 0 $environment.Clock.Sleeps 'maar wacht niet'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Met bewijs toont het plan de poort als regel 0.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Enforcement 'blocked'
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken
        Assert-Equal 0 $result.Exit ('met bewijs slaagt het plan: ' + $result.Text)
        Assert-True ($result.Text -match '0\. Eist dat de kanarie bij het opstarten voor deze opstart heeft bewezen dat AppLocker een student weigert') 'het plan noemt de registratiepoort'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: -Apply installeert eerst de agent met het token, dan de boot loader, en het token staat nergens' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-Equal 2 $environment.Runs.Count 'twee installaties'
        Assert-True ($environment.Runs[0] -like ('*\msiexec.exe|/i "*' + $agentName + '" /quiet /norestart REGISTRATIONTOKEN=*')) 'eerst de agent'
        Assert-True ($environment.Runs[0].EndsWith('REGISTRATIONTOKEN=' + $fakeToken)) 'de agent krijgt het token'
        Assert-True ($environment.Runs[1] -like ('*\msiexec.exe|/i "*' + $bootLoaderName + '" /quiet /norestart')) 'daarna de boot loader, zonder token'
        Assert-True ($environment.Runs[1] -notmatch '(?i)/l|MSIHIDDENPROPERTIES|REGISTRATIONTOKEN') 'geen log, geen token bij de boot loader'
        Assert-True ($environment.Runs[0] -notmatch '(?i)\s/l[\s*!ivwecpmoadx+]|/log') 'geen verbose log van msiexec'

        Assert-NoToken -Text $result.Text -Where 'de uitvoer'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\register-host.log'))
        Assert-NoToken -Text $log -Where 'het logboek'
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden onder de root'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ })) -join "`n") '$Error'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -ExitCodes @(3010, 3010)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit 'exitcode 3010 telt als geslaagd (de engine herstart)'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $both = @('Remote Desktop Services Infrastructure Agent', 'Remote Desktop Agent Boot Loader')
        $providers = New-RegisterProviders -Environment $environment -Installed $both
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit 'al geinstalleerd en geregistreerd: afsluitcode 0'
        Assert-Equal 0 $environment.Runs.Count 'niets opnieuw geinstalleerd'
        Assert-True ($result.Text -match 'overgeslagen') 'melding in het plan'
        Assert-True ($result.Text -match 'Niets te doen') 'melding dat er niets te doen was'
        Assert-Equal 1 $environment.Clock.Reads 'de registratiestatus is wel gecontroleerd'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $explicitAgent = Join-Path $environment.Workspace 'eigen-agent.msi'
        $explicitBoot = Join-Path $environment.Workspace 'eigen-boot.msi'
        [IO.File]::WriteAllText($explicitAgent, 'x')
        [IO.File]::WriteAllText($explicitBoot, 'x')
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -AgentMsi $explicitAgent -BootLoaderMsi $explicitBoot
        Assert-Equal 0 $result.Exit 'eigen paden'
        Assert-True ($environment.Runs[0].Contains($explicitAgent) -and $environment.Runs[1].Contains($explicitBoot)) 'de opgegeven bestanden worden gebruikt'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: de installatiebestanden worden voor elke msiexec gecontroleerd; een mislukking is afsluitcode 2 met een eigen code, zonder installatie en zonder token in de uitvoer' -Action {
    # Wat klopt: het plan en -Apply tonen de controle van beide bestanden (SHA-256 gelijk aan het manifest, handtekening Valid van Microsoft Corporation).
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        foreach ($apply in $false, $true) {
            $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
            Assert-Equal 0 $result.Exit ('de controle slaagt (apply=' + $apply + '): ' + $result.Text)
            Assert-True ($result.Text -match ('0\. agent: ' + [regex]::Escape($agentName) + ' \(sha256 [0-9a-f]{12}\): handtekening Valid, Microsoft Corporation, SHA-256 gelijk aan policy\\manifest\.json')) ('de regel van de agent: ' + $result.Text)
            Assert-True ($result.Text -match ('0\. boot loader: ' + [regex]::Escape($bootLoaderName))) 'de regel van de boot loader'
            Assert-NoToken -Text $result.Text -Where 'de uitvoer'
        }
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\register-host.log'))
        Assert-True ($log -match 'installatiebestand van de agent gecontroleerd: sha256 [0-9a-f]{12}, manifest gelijk') 'het logboek noemt de controle'
        Assert-NoToken -Text $log -Where 'het logboek'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Wat niet klopt: elke mislukking stopt voor msiexec met afsluitcode 2 en een eigen code (plan en -Apply).
    $cases = @(
        @{ Name = 'het bestand in de vendor-map is veranderd na de build'; Code = 'msi-hash-mismatch'; Prepare = { param($e) [IO.File]::WriteAllText((Join-Path $e.Root ('vendor\' + $agentName)), 'ander bestand') } },
        @{ Name = 'het manifest ontbreekt'; Code = 'msi-not-in-manifest'; Prepare = { param($e) Remove-Item -LiteralPath (Join-Path $e.Root 'policy\manifest.json') } },
        @{ Name = 'het manifest kent de boot loader niet'; Code = 'msi-not-in-manifest'; Prepare = { param($e) $sha = (Get-FileHash -LiteralPath (Join-Path $e.Root ('vendor\' + $agentName)) -Algorithm SHA256).Hash.ToLowerInvariant(); [IO.File]::WriteAllText((Join-Path $e.Root 'policy\manifest.json'), ('{"schemaVersion":1,"files":[{"path":"C:\\RISE\\vendor\\' + $agentName + '","sha256":"' + $sha + '"}]}')) } },
        @{ Name = 'de handtekening is niet Valid'; Code = 'msi-signature-invalid'; Providers = @{ SignatureStatus = 'NotSigned' } },
        @{ Name = 'de handtekening is niet Valid (HashMismatch)'; Code = 'msi-signature-invalid'; Providers = @{ SignatureStatus = 'HashMismatch' } },
        @{ Name = 'een andere uitgever'; Code = 'msi-publisher-mismatch'; Providers = @{ SignatureSubject = 'CN=Contoso Ltd, O=Contoso Ltd, C=NL' } },
        @{ Name = 'de handtekening is niet te lezen'; Code = 'msi-unreadable'; Reader = { param($Path) throw 'Get-AuthenticodeSignature faalde' } }
    )
    foreach ($case in $cases) {
        foreach ($apply in $false, $true) {
            $environment = New-RegisterEnvironment
            try {
                if ($case.ContainsKey('Prepare')) { & $case.Prepare $environment }
                $arguments = @{ Environment = $environment }
                if ($case.ContainsKey('Providers')) { foreach ($key in $case.Providers.Keys) { $arguments[$key] = $case.Providers[$key] } }
                $providers = New-RegisterProviders @arguments
                if ($case.ContainsKey('Reader')) { $providers['SignatureReader'] = $case.Reader }
                $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
                $label = $case.Name + $(if ($apply) { ' (apply)' } else { ' (plan)' })
                Assert-Equal 2 $result.Exit "$label geeft afsluitcode 2"
                Assert-True ($result.Text -match ('FOUT: ' + $case.Code + ': het installatiebestand van de ')) "$label noemt de code $($case.Code): $($result.Text)"
                Assert-True ($result.Text -notmatch 'Registratiestatus nu|REGISTRATIONTOKEN=<token>') "$label gaat niet door met het plan"
                Assert-Equal 0 $environment.Runs.Count "${label}: msiexec is niet gestart"
                Assert-Equal 0 $environment.Clock.Reads "${label}: de registratiestatus is niet gelezen"
                Assert-NoToken -Text $result.Text -Where "de uitvoer ($label)"
                Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) "bestanden ($label)"
                Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ })) -join "`n") "`$Error ($label)"
            }
            finally {
                Remove-RegisterEnvironment -Environment $environment
            }
        }
    }

    # Een expliciet pad buiten de vendor-map: geen manifest nodig, de handtekening blijft verplicht; in de vendor-map geldt ook het manifest.
    $environment = New-RegisterEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root 'policy\manifest.json')
        $explicitAgent = Join-Path $environment.Workspace 'eigen-agent.msi'
        $explicitBoot = Join-Path $environment.Workspace 'eigen-boot.msi'
        [IO.File]::WriteAllText($explicitAgent, 'x')
        [IO.File]::WriteAllText($explicitBoot, 'x')
        $ok = Invoke-Register -Environment $environment -Providers (New-RegisterProviders -Environment $environment) -Token $fakeToken -Apply -AgentMsi $explicitAgent -BootLoaderMsi $explicitBoot
        Assert-Equal 0 $ok.Exit ('een expliciet pad buiten de map, zonder manifest: ' + $ok.Text)
        Assert-True ($ok.Text -match 'buiten C:\\RISE\\vendor: alleen de handtekening is gecontroleerd') 'de uitvoer zegt dat alleen de handtekening is gecontroleerd'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
    $environment = New-RegisterEnvironment
    try {
        $explicitAgent = Join-Path $environment.Workspace 'eigen-agent.msi'
        [IO.File]::WriteAllText($explicitAgent, 'x')
        $bad = Invoke-Register -Environment $environment -Providers (New-RegisterProviders -Environment $environment -SignatureStatus 'NotSigned') -Token $fakeToken -Apply -AgentMsi $explicitAgent
        Assert-True ($bad.Exit -eq 2 -and $bad.Text -match 'FOUT: msi-signature-invalid') ('ook een expliciet pad moet ondertekend zijn: ' + $bad.Text)
        Assert-Equal 0 $environment.Runs.Count 'msiexec is niet gestart'
        [IO.File]::WriteAllText((Join-Path $environment.Root ('vendor\' + $agentName)), 'ander bestand')
        $inside = Invoke-Register -Environment $environment -Providers (New-RegisterProviders -Environment $environment) -Token $fakeToken -Apply -AgentMsi (Join-Path $environment.Root ('vendor\' + $agentName))
        Assert-True ($inside.Exit -eq 2 -and $inside.Text -match 'FOUT: msi-hash-mismatch') ('een expliciet pad in de vendor-map heeft de hashcontrole wel: ' + $inside.Text)
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Een product dat er al staat krijgt geen msiexec en dus geen controle; het andere wel, en dat gaat voor de eerste installatie.
    $environment = New-RegisterEnvironment
    try {
        [IO.File]::WriteAllText((Join-Path $environment.Root ('vendor\' + $agentName)), 'ander bestand')
        $providers = New-RegisterProviders -Environment $environment -Installed @('Remote Desktop Services Infrastructure Agent') -ExitCodes @(0)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit ('de agent staat er al, dus zijn bestand wordt niet gecontroleerd: ' + $result.Text)
        Assert-True ($result.Text -match '0\. agent: staat er al; het installatiebestand wordt niet gestart en niet gecontroleerd') 'de uitvoer zegt het'
        Assert-Equal 1 $environment.Runs.Count 'alleen de boot loader is geinstalleerd'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
    $environment = New-RegisterEnvironment
    try {
        [IO.File]::WriteAllText((Join-Path $environment.Root ('vendor\' + $bootLoaderName)), 'ander bestand')
        $result = Invoke-Register -Environment $environment -Providers (New-RegisterProviders -Environment $environment) -Token $fakeToken -Apply
        Assert-Equal 2 $result.Exit 'de boot loader klopt niet'
        Assert-Equal 0 $environment.Runs.Count 'ook de agent is dan niet geinstalleerd: de controle gaat voor de eerste msiexec'
        Assert-True ($result.Text -match 'FOUT: msi-hash-mismatch: het installatiebestand van de boot loader') 'de melding noemt de boot loader'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: geinstalleerd is niet geregistreerd: na de installatie wordt de echte registratiestatus gecontroleerd' -Action {
    # Registreert na de derde controle: het script wacht begrensd en slaagt.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -RegisteredAfter 3
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -TimeoutSeconds 60 -PollSeconds 5
        Assert-Equal 0 $result.Exit ('registratie na drie controles: ' + $result.Text)
        Assert-Equal 3 $environment.Clock.Reads 'drie keer gelezen'
        Assert-Equal 2 $environment.Clock.Sleeps 'twee keer gewacht'
        Assert-True ($result.Text -match 'de host is geregistreerd') 'melding'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\register-host.log'))
        Assert-True ($log -match 'registratiestatus: registered na 3 controle') 'het logboek noemt de uitkomst'
        Assert-NoToken -Text $log -Where 'het logboek'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Nooit geregistreerd: mislukt na de wachttijd, met afsluitcode 1 en een duidelijke code. Het aantal controles is begrensd.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -RegisteredAfter 0
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -TimeoutSeconds 60 -PollSeconds 5
        Assert-Equal 1 $result.Exit 'nooit geregistreerd: afsluitcode 1'
        Assert-Equal 2 $environment.Runs.Count 'beide MSI''s zijn wel geinstalleerd'
        Assert-True ($result.Text -match 'FOUT: registration-not-confirmed') 'de foutcode'
        Assert-True ($result.Text -match 'not-registered') 'de reden'
        Assert-True ($environment.Clock.Reads -le 13) 'hoogstens 13 controles in 60 seconden met een interval van 5'
        Assert-True ($environment.Clock.Reads -ge 2) 'meer dan een keer gelezen'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer van een mislukte registratie'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden na een mislukte registratie'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Het token staat nog in het register: dat is niet geregistreerd, ook niet met IsRegistered 1.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -TokenLeft $true
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -TimeoutSeconds 10 -PollSeconds 5
        Assert-Equal 1 $result.Exit 'een token dat nog in het register staat'
        Assert-True ($result.Text -match 'token-present') 'de reden'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Een tweede poging waarin beide MSI's er al staan, mag niet slagen zonder dat de host geregistreerd is.
    $both = @('Remote Desktop Services Infrastructure Agent', 'Remote Desktop Agent Boot Loader')
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Installed $both -RegisteredAfter 0
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -TimeoutSeconds 10 -PollSeconds 5
        Assert-Equal 1 $result.Exit 'beide MSI''s staan er, maar niet geregistreerd: afsluitcode 1'
        Assert-Equal 0 $environment.Runs.Count 'er wordt niets opnieuw geinstalleerd'
        Assert-True ($result.Text -match 'registration-not-confirmed') 'de foutcode'
        Assert-True ($result.Text -match 'herregistreert niet') 'de melding legt uit dat het script niet opnieuw registreert'
        Assert-True ($environment.Clock.Reads -ge 1) 'de status is wel gecontroleerd'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer van een tweede poging'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Alleen de agent staat er: de boot loader wordt geinstalleerd (zonder token) en dan telt de status.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -Installed @('Remote Desktop Services Infrastructure Agent') -ExitCodes @(0)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit ('alleen de boot loader ontbreekt: ' + $result.Text)
        Assert-Equal 1 $environment.Runs.Count 'een installatie'
        Assert-True ($environment.Runs[0] -like ('*' + $bootLoaderName + '" /quiet /norestart')) 'de boot loader, zonder token'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Een lezer die faalt is geen registratie; de fouttekst komt niet in de uitvoer.
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $leak = $fakeToken
        $providers['RegistrationReader'] = { throw ('register onleesbaar: ' + $leak) }.GetNewClosure()
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -TimeoutSeconds 10 -PollSeconds 5
        Assert-Equal 1 $result.Exit 'een lezer die faalt'
        Assert-True ($result.Text -match 'unreadable') 'de reden'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer als de lezer faalt'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden als de lezer faalt'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: de registratiestatus volgt Learn (IsRegistered als DWORD 1 en een leeg token) en bevat het token nooit' -Action {
    $good = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = 1; TokenBlank = $true }
    Assert-True (Test-RiseHostRegistered -State $good).Registered 'geregistreerd'
    $cases = @(
        @{ Name = 'geen sleutel'; State = [pscustomobject]@{ KeyExists = $false; IsRegisteredKind = $null; IsRegistered = $null; TokenBlank = $true }; Reason = 'key-missing' },
        @{ Name = 'IsRegistered ontbreekt'; State = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = $null; IsRegistered = $null; TokenBlank = $true }; Reason = 'is-registered-missing' },
        @{ Name = 'IsRegistered als tekst'; State = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'String'; IsRegistered = '1'; TokenBlank = $true }; Reason = 'is-registered-missing' },
        @{ Name = 'IsRegistered 0'; State = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = 0; TokenBlank = $false }; Reason = 'not-registered' },
        @{ Name = 'IsRegistered 2'; State = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = 2; TokenBlank = $true }; Reason = 'not-registered' },
        @{ Name = 'token niet leeg'; State = [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = 1; TokenBlank = $false }; Reason = 'token-present' },
        @{ Name = 'geen object'; State = $null; Reason = 'unreadable' },
        @{ Name = 'een tekst'; State = 'geregistreerd'; Reason = 'unreadable' }
    )
    foreach ($case in $cases) {
        $verdict = Test-RiseHostRegistered -State $case.State
        Assert-True (-not $verdict.Registered) ($case.Name + ': niet geregistreerd')
        Assert-Equal $case.Reason $verdict.Reason ($case.Name + ': reden')
    }

    # De echte lezer (alleen lezen): de vorm van het resultaat, en geen enkele eigenschap met een tekst van het token.
    $real = Get-RiseHostRegistrationState
    $names = @($real.PSObject.Properties | ForEach-Object { $_.Name }) -join ','
    Assert-Equal 'KeyExists,IsRegisteredKind,IsRegistered,TokenBlank' $names 'de eigenschappen van de status: geen waarde van het token'
    Assert-True ($real.TokenBlank -is [bool]) 'TokenBlank is een boolean'

    # De wachtlus: begrensd, ook als de lezer nooit slaagt.
    $clock = @{ Now = [datetime]::SpecifyKind([datetime] '2026-12-21T12:00:00', 'Utc'); Sleeps = 0 }
    $reader = { [pscustomobject]@{ KeyExists = $true; IsRegisteredKind = 'DWord'; IsRegistered = 0; TokenBlank = $false } }
    $sleep = { param($Seconds) $clock.Sleeps++; $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure()
    $now = { $clock.Now }.GetNewClosure()
    $wait = Wait-RiseHostRegistration -TimeoutSeconds 30 -PollSeconds 10 -Reader $reader -Sleep $sleep -Now $now
    Assert-True (-not $wait.Registered) 'nooit geregistreerd'
    Assert-Equal 4 $wait.Polls 'vier controles in 30 seconden met een interval van 10'
    Assert-Equal 3 $clock.Sleeps 'drie keer gewacht'
    $zero = Wait-RiseHostRegistration -TimeoutSeconds 0 -PollSeconds 10 -Reader $reader -Sleep $sleep -Now $now
    Assert-Equal 1 $zero.Polls 'zonder wachttijd een keer gecontroleerd'
}

Invoke-ImageTest -Name 'register-host: weigert als de opdrachtregel van nieuwe processen in het beveiligingslogboek komt (token op de opdrachtregel van msiexec)' -Action {
    $enabled = [pscustomobject]@{ Exists = $true; Kind = 'DWord'; Value = 1 }
    $disabled = [pscustomobject]@{ Exists = $true; Kind = 'DWord'; Value = 0 }
    $absent = [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null }
    $cases = @(
        @{ Name = 'aan (1)'; Value = $enabled; Code = 'cmdline-auditing-enabled' },
        @{ Name = 'aan (waarde 5)'; Value = [pscustomobject]@{ Exists = $true; Kind = 'DWord'; Value = 5 }; Code = 'cmdline-auditing-enabled' },
        @{ Name = 'aan (alle bits)'; Value = [pscustomobject]@{ Exists = $true; Kind = 'DWord'; Value = -1 }; Code = 'cmdline-auditing-enabled' },
        @{ Name = 'als tekst'; Value = [pscustomobject]@{ Exists = $true; Kind = 'String'; Value = '1' }; Code = 'cmdline-auditing-unknown' },
        @{ Name = 'als QWORD'; Value = [pscustomobject]@{ Exists = $true; Kind = 'QWord'; Value = [long] 1 }; Code = 'cmdline-auditing-unknown' },
        @{ Name = 'als binair'; Value = [pscustomobject]@{ Exists = $true; Kind = 'Binary'; Value = [byte[]] @(1) }; Code = 'cmdline-auditing-unknown' },
        @{ Name = 'geen antwoord van de lezer'; Value = $null; Code = 'cmdline-auditing-unreadable' }
    )
    foreach ($case in $cases) {
        foreach ($apply in $false, $true) {
            $environment = New-RegisterEnvironment
            try {
                $providers = New-RegisterProviders -Environment $environment -AuditValue $case.Value
                if ($null -eq $case.Value) { $providers['AuditReader'] = { $null } }
                $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
                Assert-Equal 1 $result.Exit ($case.Name + ' (apply=' + $apply + '): afsluitcode 1')
                Assert-True ($result.Text -match ('FOUT: ' + $case.Code)) ($case.Name + ': de reden')
                Assert-True ($result.Text -match 'De host wordt niet geregistreerd') ($case.Name + ': de melding')
                Assert-Equal 0 $environment.Runs.Count ($case.Name + ': msiexec niet gestart')
                Assert-NoToken -Text $result.Text -Where ($case.Name + ': de uitvoer')
                Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) ($case.Name + ': bestanden')
            }
            finally {
                Remove-RegisterEnvironment -Environment $environment
            }
        }
    }

    # Uit of niet geconfigureerd: de installatie gaat door.
    foreach ($value in $disabled, $absent) {
        $environment = New-RegisterEnvironment
        try {
            $providers = New-RegisterProviders -Environment $environment -AuditValue $value
            $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
            Assert-Equal 0 $result.Exit ('uit of niet geconfigureerd: ' + $result.Text)
            Assert-Equal 2 $environment.Runs.Count 'beide MSI''s zijn geinstalleerd'
        }
        finally {
            Remove-RegisterEnvironment -Environment $environment
        }
    }

    # Een lezer die een fout geeft, telt als niet te lezen (de veilige kant).
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $providers['AuditReader'] = { throw 'register geweigerd' }
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'een lezer die faalt'
        Assert-True ($result.Text -match 'cmdline-auditing-unreadable') 'de reden'
        Assert-Equal 0 $environment.Runs.Count 'msiexec niet gestart'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # De echte lezer (alleen lezen) geeft de vorm die de functie verwacht.
    $real = Get-RiseCommandLineAuditValue
    Assert-Equal 'Exists,Kind,Value' (@($real.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van de echte lezer'
}

Invoke-ImageTest -Name 'register-host: een fout van msiexec of een provider lekt het token niet naar uitvoer, logboek of $Error' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -ExitCodes @(1603)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'agent mislukt'
        Assert-True ($result.Text -match 'code 1603') 'de exitcode staat in de melding'
        Assert-Equal 1 $environment.Runs.Count 'de boot loader wordt niet meer geinstalleerd'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer na een fout'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden na een fout'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $runs = $environment.Runs
        $providers['Runner'] = { param($File, $Arguments, $Seconds) [void] $runs.Add('gestart'); throw ('msiexec stopte met ' + $Arguments + ' en tekst ' + $Arguments.Substring($Arguments.IndexOf('REGISTRATIONTOKEN=') + 18)) }.GetNewClosure()
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'msiexec gooit een fout'
        Assert-True ($result.Text -match 'msiexec-error') 'foutcode'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer als msiexec het token noemt'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden als msiexec het token noemt'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ + ' ' + $_.Exception.Message })) -join "`n") '$Error als msiexec het token noemt'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $leak = $fakeToken
        $providers['InstalledProducts'] = { throw ('register kapot: ' + $leak) }.GetNewClosure()
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'een onverwachte fout'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij een onverwachte fout'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden bij een onverwachte fout'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ + ' ' + $_.Exception.Message })) -join "`n") '$Error bij een onverwachte fout'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: weigert te installeren als Windows Installer logt, of als een installatiebestand ontbreekt' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -PolicyValues @{ Logging = 'voicewarmup' }
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'logbeleid aan'
        Assert-True ($result.Text -match 'msi-logging-policy') 'reden'
        Assert-Equal 0 $environment.Runs.Count 'msiexec niet gestart'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij logbeleid'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -PolicyValues @{ Debug = 7 }
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'debugbeleid met bit 4'
        Assert-True ($result.Text -match 'msi-debug-policy') 'reden'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root ('vendor\' + $bootLoaderName))
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'boot loader ontbreekt'
        Assert-True ($result.Text -match 'msi-not-found') 'reden'
        Assert-True ($result.Text -match 'FOUT: msi-not-found: installatiebestand van de boot loader \(Microsoft\.RDInfra\.RDAgentBootLoader\.Installer-x64\*\.msi\)\. Er staat geen \(eenduidig\) installatiebestand in .+vendor\.') ('de melding noemt het bestand en de map: ' + $result.Text)
        Assert-True ($result.Text -match 'De bouwstap vendor zet ze daar neer; een image zonder die stap heeft -AgentMsi en -BootLoaderMsi nodig\. De host wordt niet geregistreerd\.') ('en wat eraan te doen is, ook met een lang pad: ' + $result.Text)
        Assert-Equal 0 $environment.Runs.Count 'niets geinstalleerd zonder compleet stel bestanden'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    # Een image zonder de bouwstap vendor heeft de map niet: geen stille uitkomst, afsluitcode 1, niets geinstalleerd, en het token staat nergens.
    $environment = New-RegisterEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root 'vendor') -Recurse -Force
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'zonder vendor-map'
        Assert-True ($result.Text -match 'FOUT: msi-not-found: installatiebestand van de agent \(Microsoft\.RDInfra\.RDAgent\.Installer-x64\*\.msi\)\. Er staat geen \(eenduidig\) installatiebestand in .+vendor\.') ('de melding noemt de agent en de map: ' + $result.Text)
        Assert-True ($result.Text -match 'De bouwstap vendor zet ze daar neer; een image zonder die stap heeft -AgentMsi en -BootLoaderMsi nodig\. De host wordt niet geregistreerd\.') ('en de bouwstap: ' + $result.Text)
        Assert-Equal 0 $environment.Runs.Count 'niets geinstalleerd zonder vendor-map'
        Assert-True (-not $result.Text.Contains($fakeToken)) 'het token staat niet in de uitvoer'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: in een eigen proces komt het token niet op de uitvoer of foutuitvoer, en een installatiebestand zonder echte handtekening wordt niet geinstalleerd' -Action {
    $environment = New-RegisterEnvironment
    try {
        # De registratiepoort leest in een eigen proces het echte bestand en de echte opstarttijd: een staat blocked voor de huidige opstart laat het plan door.
        $record = New-RiseEnforcementState -Phase boot -State blocked -BootTime (Get-RiseBootTime) -StartedTime ([datetime]::UtcNow) -Time ([datetime]::UtcNow) -Attempts 2 -BlockedAfterSeconds 50
        Write-RiseJson -Path (Join-Path $environment.Root 'state\enforcement.json') -InputObject $record -Depth 6
        $loggingProblems = Get-RiseMsiLoggingProblems
        $auditProblems = Get-RiseCommandLineAuditingProblems
        # Het beleid van Windows Installer en de controle van de opdrachtregel gaan voor (afsluitcode 1). Daarna leest het eigen proces de echte Get-AuthenticodeSignature: de nepbestanden zijn
        # niet ondertekend, dus de controle van de installatiebestanden weigert ze (afsluitcode 2) en msiexec wordt niet gestart.
        $expectedExit = 2
        if (($loggingProblems.Count + $auditProblems.Count) -gt 0) { $expectedExit = 1 }
        $result = Invoke-RuntimeChildScript -Script $registerScript -Arguments @('-RegistrationToken', $fakeToken, '-Root', $environment.Root, '-LibPath', $environment.Lib)
        Assert-Equal $expectedExit $result.ExitCode ('plan in een eigen proces: ' + $result.Stdout + $result.Stderr)
        Assert-NoToken -Text $result.Stdout -Where 'stdout'
        Assert-NoToken -Text $result.Stderr -Where 'stderr'
        if ($expectedExit -eq 2) { Assert-True ($result.Stdout -match 'FOUT: msi-signature-invalid: het installatiebestand van de agent wordt niet geinstalleerd') 'de echte handtekeningcontrole weigert een bestand dat niet is ondertekend' }
        $bad = Invoke-RuntimeChildScript -Script $registerScript -Arguments @('-RegistrationToken', ($fakeToken + 'a b'), '-Root', $environment.Root, '-LibPath', $environment.Lib)
        Assert-NoToken -Text ($bad.Stdout + $bad.Stderr) 'uitvoer bij een onbruikbaar token'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: de code herstart de machine niet, gebruikt geen transcript en laat het token niet in een logbestand van msiexec komen' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($registerScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count 'syntaxis'
    $forbidden = '(?i)restart-computer|stop-computer|shutdown|start-transcript|write-host|write-verbose|write-debug|write-information'
    foreach ($command in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $name = $command.GetCommandName()
        if ($name) { Assert-True ($name -notmatch $forbidden) "register-host.ps1 roept $name niet aan" }
    }
    $moduleText = [IO.File]::ReadAllText((Join-Path $script:RuntimeLib 'RiseVm.psm1'))
    $moduleAst = [System.Management.Automation.Language.Parser]::ParseInput($moduleText, [ref] $tokens, [ref] $errors)
    $install = @($moduleAst.FindAll({ param($node) ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq 'Invoke-RiseMsiInstall') }, $true))
    Assert-Equal 1 $install.Count 'Invoke-RiseMsiInstall bestaat'
    $installText = $install[0].Extent.Text
    Assert-True ($installText -notmatch '(?i)/l\*|/log|MSIHIDDENPROPERTIES|Start-Transcript') 'geen logbestand van msiexec en geen MsiHiddenProperties'
}

Write-TestSummary
