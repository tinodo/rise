Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De scripts die Run Command op de test-VM draait voor de diagnose van een eerste start die niet klaar kwam. Deze test draait ze in Windows
# PowerShell 5.1 (zoals op de VM), met nepbronnen ($RiseDiagnoseProviders) en een nepmap in plaats van C:\RISE. Alleen de proeven van het plan
# van first-boot.ps1 starten een echt kindproces, met een stub-script in een tijdelijke map; de proef met de taak zelf staat in de live-test.
# De gegevens van de nepbronnen zijn gemaakt: de GUID's zijn synthetisch en wat een adres, een profielmap of een SID lijkt, wordt hier opgebouwd,
# zodat geen bestand in de repository zoiets bevat.

$diagnoseScript = Join-Path (Get-ImageRoot) 'build\runcommand\Diagnose-FirstBoot.ps1'
$startScript = Join-Path (Get-ImageRoot) 'build\runcommand\Start-FirstBootTask.ps1'
$windowsPowerShell = (Get-Command powershell.exe -ErrorAction SilentlyContinue)

$guid = '00000000-0000-0000-0000-000000000301'
$mail = 'jan.jansen' + '@' + 'example.com'
$userFolder = 'C:\' + 'Users\' + 'jan.jansen' + '\AppData\Local'
$publicFolder = 'C:\' + 'Users\Public'
$defaultFolder = 'C:\' + 'Users\Default'
$sid = 'S-1-5-' + '21-1111111111-2222222222-3333333333-1001'
$azureName = 'Azure' + 'AD\' + 'Jan Jansen'
$tenantDomain = 'contoso' + '.onmicrosoft.com'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. Ze gebruiken alleen wat dat toestaat.
$providerText = @'
$RiseDiagnoseProviders = @{
    ComputerName = { 'vm-risetest-1' }
    Now = { [datetime] '2026-12-24T02:00:00Z' }
    BootTime = { [datetime] '2026-12-24T01:10:00Z' }
    MarkerExists = { param($Path) $false }
    LanguageMode = { 'FullLanguage' }
    ExecutionPolicy = { @('MachinePolicy=Undefined', 'Process=Bypass', 'LocalMachine=RemoteSigned') }
    Service = { param($Name) @{ Name = $Name; Found = $true; Status = 'Running'; StartType = 'Automatic' } }
    DsRegCmd = { @('             AzureAdJoined : YES', '          EnterpriseJoined : NO', '              DomainJoined : NO', '                  TenantId : 00000000-0000-0000-0000-000000000301', '                TenantName : x') }
    AppLocker = { @(@{ Name = 'Exe'; Mode = 1; Rules = 12 }, @{ Name = 'Script'; Mode = 0; Rules = 4 }) }
    CiPolicies = { @{ Count = 3; Kernel = 2; User = 2 } }
    LocalUsers = { @('riseadmin', 'Administrator', 'Guest') }
    RiseItems = {
        param($Path)
        if ($Path -like '*lib') { return @{ Exists = $true; Items = @(@{ Name = 'RiseVm.psm1'; Dir = $false; Items = 0; Bytes = 120000; Time = [datetime] '2026-12-24T01:00:00Z' }) } }
        if ($Path -like '*bin') { return @{ Exists = $true; Items = @(@{ Name = 'first-boot.ps1'; Dir = $false; Items = 0; Bytes = 31000; Time = [datetime] '2026-12-24T01:00:00Z' }, @{ Name = 'lib'; Dir = $true; Items = 1; Bytes = 120000; Time = [datetime] '2026-12-24T01:00:00Z' }) } }
        @{ Exists = $true; Items = @(@{ Name = 'bin'; Dir = $true; Items = 2; Bytes = 151000; Time = [datetime] '2026-12-24T01:00:00Z' }, @{ Name = 'logs'; Dir = $true; Items = 1; Bytes = 900; Time = [datetime] '2026-12-24T01:12:00Z' }, @{ Name = 'policy'; Dir = $true; Items = 4; Bytes = 5000; Time = [datetime] '2026-12-24T01:00:00Z' }, @{ Name = 'state'; Dir = $true; Items = 1; Bytes = 40; Time = [datetime] '2026-12-24T01:00:00Z' }, @{ Name = 'probe.ps1'; Dir = $false; Items = 0; Bytes = 2000; Time = [datetime] '2026-12-24T01:00:00Z' }) }
    }
    RiseFiles = {
        param($Path)
        if ($Path -like '*state') { return @{ Exists = $true; Items = @(@{ Name = 'lockdown.json'; Bytes = 40; Time = [datetime] '2026-12-24T01:00:00Z'; Path = 'x' }) } }
        if ($Path -like '*logs') { return @{ Exists = $true; Items = @(@{ Name = 'first-boot.log'; Bytes = 900; Time = [datetime] '2026-12-24T01:12:00Z'; Path = 'x1' }) } }
        if ($Path -like '*bin') { return @{ Exists = $true; Items = @(@{ Name = 'first-boot.ps1'; Bytes = 31000; Time = [datetime] '2026-12-24T01:00:00Z'; Path = 'x2' }) } }
        @{ Exists = $false; Items = @() }
    }
    LogTail = { param($Path, $Count) $r = @(); for ($i = 1; $i -le $Count; $i++) { $r += ('2026-12-24T01:12:' + ('{0:D2}' -f $i) + 'Z [INFO] regel ' + $i) }; $r }
    Task = {
        param($Name)
        @{ Found = $true; Source = 'Get-ScheduledTask'; Note = ''; State = 'Ready'; LastRun = [datetime] '1999-11-30T00:00:00Z'; NextRun = $null; LastResult = 267011; Missed = 0
            Xml = '<Task><Triggers><BootTrigger><Enabled>true</Enabled><Delay>PT30S</Delay></BootTrigger></Triggers><Principals><Principal id="Author"><UserId>S-1-5-18</UserId><RunLevel>HighestAvailable</RunLevel></Principal></Principals><Settings><Enabled>true</Enabled></Settings><Actions><Exec><Command>C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe</Command><Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { &amp; &apos;C:\RISE\bin\first-boot.ps1&apos; -Apply; exit $LASTEXITCODE } catch { $e = ($_.Exception.Message -replace &apos;\s+&apos;, &apos; &apos;) -replace &apos;[^\x20-\x7E]&apos;, &apos;?&apos;; Write-Output (&apos;FOUT: &apos; + ($e -replace &apos;^(.{0,500}).*$&apos;, &apos;$1&apos;)); exit 1 }"</Arguments></Exec></Actions></Task>' }
    }
    TaskEvents = { param($Name, $Since) @{ Enabled = $false; Events = @() } }
    Events = { param($LogName, $Since) @() }
    PowerShellLog = { param($Since) @{ Enabled = $false; Events = @(); Skipped = 0 } }
    BootEvents = { param($Since) @{ Items = @(@{ Time = [datetime] '2026-12-24T01:10:00Z'; Id = 12 }, @{ Time = [datetime] '2026-12-24T01:10:05Z'; Id = 6005 }) } }
    ClassicLog = { param($Since) @{ Enabled = $true; Events = @() } }
    StateFile = { param($Path) @{ Exists = $false } }
    PlanRun = { param($Root, $TaskArguments) @{ Command = 'powershell.exe -File x'; FromTask = $true; Code = 0; Lines = @('Plan voor first-boot.ps1', '1. Entra-join: wacht'); TimedOut = $false; Note = '' } }
}
'@

# Zet $RiseDiagnoseProviders in de aanroeper, met de nepbronnen van $providerText.
function New-FakeProvider {
    param([hashtable] $Override = @{})
    $block = [scriptblock]::Create($providerText + "`n`$RiseDiagnoseProviders")
    $providers = & $block
    foreach ($key in $Override.Keys) { $providers[$key] = $Override[$key] }
    return $providers
}

function Invoke-DiagnosePart {
    param([int] $Part, [hashtable] $Provider = $null, [string] $Root = 'C:\RISE-test', [int] $PlanSeconds = 0, [string] $TaskName = '')
    if ($null -eq $Provider) { $Provider = New-FakeProvider }
    $RiseDiagnosePart = $Part
    $RiseDiagnoseRoot = $Root
    $RiseDiagnoseProviders = $Provider
    $RiseDiagnoseSinceUtc = '2026-12-24T01:00:00Z'
    if ($PlanSeconds -gt 0) { $RiseDiagnosePlanSeconds = $PlanSeconds }
    if ($TaskName) { $RiseDiagnoseTaskName = $TaskName }
    $lines = @(& $diagnoseScript)
    $text = $lines -join "`r`n"
    $resultLine = [string] $lines[$lines.Count - 1]
    $json = $null
    if ($resultLine -match '^RISE-DIAGNOSE (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    return [pscustomobject]@{ Lines = $lines; Text = $text; Bytes = ($text.Length + 2); ResultLine = $resultLine; Json = $json }
}

function Assert-Report {
    param([Parameter(Mandatory)] $Run, [Parameter(Mandatory)] [int] $Part, [string] $Where)
    Assert-True ($null -ne $Run.Json) "$Where : de laatste regel is een geldige resultaatregel ($($Run.ResultLine))"
    Assert-Equal $Part ([int] $Run.Json.part) "$Where : het deel"
    Assert-True ($Run.Bytes -le 3300) "$Where : hoogstens 3300 bytes ($($Run.Bytes))"
    Assert-True ($Run.Text -cmatch '\A[\x20-\x7e\r\n]+\z') "$Where : alleen ASCII"
    Assert-True (-not (@($Run.Lines | Where-Object { $_ -match '^[@-]' }).Count -gt 0)) "$Where : geen regel die met @ of - begint (az --scripts @bestand)"
}

Invoke-ImageTest -Name 'Diagnose-FirstBoot.ps1: alleen ASCII, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, en parst in 5.1' -Action {
    foreach ($file in $diagnoseScript, $startScript) {
        $bytes = [IO.File]::ReadAllBytes($file)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$(Split-Path -Leaf $file) bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$(Split-Path -Leaf $file) heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $file | Where-Object { $_ -match '^[@-]' }).Count "$(Split-Path -Leaf $file) heeft geen regel die met @ of - begint"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$(Split-Path -Leaf $file) parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        # In Constrained Language Mode mogen alleen kerntypen en hun methoden: alleen [regex], [string] en de vertaaltypen komen voor, geen [math],
        # [pscustomobject], New-Object, Add-Type of generieke lijsten, en geen eigenschap PSObject.
        $allowedTypes = @('regex', 'string', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'switch', 'object[]')
        $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
        foreach ($type in @($types | Select-Object -Unique)) {
            Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$(Split-Path -Leaf $file) gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
        }
        $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
        foreach ($call in @($calls | Select-Object -Unique)) {
            Assert-True ($call -match '^(regex|string)::') "$(Split-Path -Leaf $file) roept alleen statische methoden van [regex] en [string] aan: $call"
        }
        $source = (@(Get-Content -LiteralPath $file | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
        Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]') "$(Split-Path -Leaf $file) gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math] of [pscustomobject]"
    }
}

Invoke-ImageTest -Name 'Deel 1: opstarttijd, uptime, markering, taalmodus, diensten, Entra (zonder ID''s) en applicatiecontrole' -Action {
    $run = Invoke-DiagnosePart -Part 1
    Assert-Report -Run $run -Part 1 -Where 'deel 1'
    Assert-True ($run.Text.Contains('BASIS computer vm-risetest-1; nu 2026-12-24 02:00:00Z; opgestart 2026-12-24 01:10:00Z; uptime 0 d 00:50:00')) 'de opstarttijd en de uptime'
    Assert-True ($run.Text.Contains('BASIS markering state\build-vm.marker: nee')) 'de markering ontbreekt'
    Assert-True ($run.Text.Contains('BASIS taalmodus van dit script (Run Command): FullLanguage')) 'de taalmodus'
    Assert-True ($run.Text.Contains('BASIS uitvoerbeleid: MachinePolicy=Undefined; Process=Bypass; LocalMachine=RemoteSigned')) 'Get-ExecutionPolicy -List'
    foreach ($name in 'Schedule', 'WinRM', 'seclogon', 'AppIDSvc', 'WindowsAzureGuestAgent', 'RdAgent') {
        Assert-True ($run.Text.Contains("DIENST ${name}: Running / starttype Automatic")) "de dienst $name met status en starttype"
    }
    Assert-True ($run.Text.Contains('ENTRA AzureAdJoined=YES; DomainJoined=NO; TenantId aanwezig: ja')) 'dsregcmd: alleen de drie gevraagde regels'
    Assert-True ($run.Text -notmatch '0000-0000|TenantName') 'geen ID en geen tenantnaam'
    Assert-True ($run.Text.Contains('APPLOCKER Exe Enabled (gehandhaafd), 12 regel(s); Script AuditOnly, 4 regel(s)')) 'AppLocker per regelverzameling'
    Assert-True ($run.Text.Contains('APPCONTROL 3 bestand(en) .cip in CiPolicies\Active; handhaving kernel 2, gebruikersmodus 2')) 'App Control'
    $withMarker = Invoke-DiagnosePart -Part 1 -Provider (New-FakeProvider -Override @{ MarkerExists = { param($Path) $true } })
    Assert-True ($withMarker.Text.Contains('markering state\build-vm.marker: JA')) 'een markering wordt gemeld'
    $broken = Invoke-DiagnosePart -Part 1 -Provider (New-FakeProvider -Override @{ BootTime = { throw 'kapot' }; DsRegCmd = { throw 'dsregcmd.exe ontbreekt' }; AppLocker = { throw 'geen toegang' } })
    Assert-Report -Run $broken -Part 1 -Where 'deel 1 met bronnen die falen'
    Assert-True ($broken.Text -match 'BASIS opstarttijd: niet te lezen \(kapot\)') 'een bron die faalt geeft een regel met de reden'
    Assert-True ($broken.Text -match 'ENTRA dsregcmd: niet te lezen \(dsregcmd\.exe ontbreekt\)') 'ook dsregcmd'
    Assert-True ($broken.Json.ok -eq $true) 'het deel breekt niet af'
}

Invoke-ImageTest -Name 'Deel 2: de taak (staat, laatste uitvoering als hex, principal, triggers, actie) en het logboek van de Taakplanner' -Action {
    $run = Invoke-DiagnosePart -Part 2
    Assert-Report -Run $run -Part 2 -Where 'deel 2'
    Assert-True ($run.Text.Contains('TAAK RISE First Boot: gevonden via Get-ScheduledTask; staat Ready')) 'de taak bestaat en staat Ready'
    Assert-True ($run.Text.Contains('resultaat 0x00041303 (de taak is nog nooit gestart)')) 'LastTaskResult als hex met uitleg'
    Assert-True ($run.Text.Contains('gemiste uitvoeringen 0')) 'NumberOfMissedRuns'
    Assert-True ($run.Text.Contains('TAAK triggers: BootTrigger (Enabled true; Delay PT30S)')) 'de trigger uit de XML: alleen een BootTrigger'
    Assert-True ($run.Text.Contains('TAAK principal: UserId S-1-5-18; RunLevel HighestAvailable')) 'de principal'
    Assert-True ($run.Text.Contains('-Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply; exit $LASTEXITCODE } catch { ... }"')) "de actie: de call-operator in -Command, met een korte catch ($($run.Text))"
    Assert-True ($run.Text -notmatch 'TAAK actie: .*-File') 'de actie van de taak heeft geen -File meer'
    Assert-True ($run.Text.Contains('TAAK instelling: Enabled true')) 'de instelling Enabled staat op een eigen regel, buiten het bereik van een lange actie'
    Assert-True ($run.Text.Contains('TAAKLOG Microsoft-Windows-TaskScheduler/Operational: UIT')) 'het logboek van de Taakplanner staat uit'
    Assert-True ($run.Json.task -eq 'found') 'de resultaatregel zegt dat de taak er is'

    $events = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ TaskEvents = { param($Name, $Since) @{ Enabled = $true; Events = @(@{ Time = [datetime] '2026-12-24T01:11:00Z'; Id = 100; Message = 'Task Scheduler started task \RISE First Boot' }, @{ Time = [datetime] '2026-12-24T01:11:02Z'; Id = 201; Message = 'Action completed, return code 0' }) } } })
    Assert-True ($events.Text.Contains('TAAKLOG Microsoft-Windows-TaskScheduler/Operational: aan; 2 gebeurtenis(sen)')) 'het logboek staat aan'
    Assert-True ($events.Text -match 'TAAKLOG 2026-12-24 01:11:00Z id 100: Task Scheduler started') 'een gebeurtenis met id'

    $missing = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ Task = { param($Name) @{ Found = $false; Source = ''; Note = 'No MSFT_ScheduledTask objects found'; State = ''; LastRun = $null; NextRun = $null; LastResult = $null; Missed = $null; Xml = '' } } })
    Assert-True ($missing.Text -match 'TAAK RISE First Boot: NIET GEVONDEN') 'een ontbrekende taak'
    Assert-True ($missing.Json.task -eq 'missing') 'de resultaatregel zegt dat de taak ontbreekt'
    $unreadable = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ Task = { param($Name) throw 'geen toegang' } })
    Assert-True ($unreadable.Text -match 'TAAK RISE First Boot: niet te lezen \(geen toegang\)') 'een taak die niet te lezen is'
    Assert-True ($unreadable.Json.task -eq 'unknown') 'is onbekend, niet ontbrekend'
    $disabled = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ Task = { param($Name) @{ Found = $true; Source = 'schtasks.exe'; Note = ''; State = 'Disabled'; LastRun = 'N/A'; NextRun = 'N/A'; LastResult = '-2147216602'; Missed = $null; Xml = '<Task><Triggers></Triggers><Settings><Enabled>false</Enabled></Settings></Task>' } } })
    Assert-True ($disabled.Text -match 'gevonden via schtasks\.exe; staat Disabled') 'een uitgezette taak, via schtasks.exe'
    Assert-True ($disabled.Text -match 'resultaat 0x80041326 \(de taak is uitgezet\)') 'het resultaat van schtasks (een negatief getal) als hex zonder teken'
    $unsigned = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ Task = { param($Name) @{ Found = $true; Source = 'Get-ScheduledTask'; Note = ''; State = 'Ready'; LastRun = $null; NextRun = $null; LastResult = 2147750694; Missed = 2; Xml = '' } } })
    Assert-True ($unsigned.Text -match 'resultaat 0x80041326 \(de taak is uitgezet\); volgende ; gemiste uitvoeringen 2') 'hetzelfde resultaat als getal zonder teken, met gemiste uitvoeringen'
    Assert-True ($unsigned.Text.Contains('TAAK XML: niet te lezen')) 'zonder XML wordt dat gemeld'
    Assert-True ($disabled.Text.Contains('TAAK triggers: GEEN in de XML')) 'zonder triggers'

    # De XML van schtasks.exe (Constrained Language Mode) laat standaardwaarden weg: een BootTrigger zonder eigenschappen is <BootTrigger />.
    $bare = Invoke-DiagnosePart -Part 2 -Provider (New-FakeProvider -Override @{ Task = { param($Name) @{ Found = $true; Source = 'schtasks.exe'; Note = ''; State = 'Ready'; LastRun = 'N/A'; NextRun = 'N/A'; LastResult = '267011'; Missed = $null; Xml = '<Task><Triggers><BootTrigger /><TimeTrigger><Enabled>false</Enabled><Delay>PT1M</Delay></TimeTrigger></Triggers><Principals><Principal id="Author"><UserId>S-1-5-18</UserId></Principal></Principals><Settings></Settings><Actions><Exec><Command>powershell.exe</Command></Exec></Actions></Task>' } } })
    Assert-True ($bare.Text.Contains('TAAK triggers: BootTrigger (Enabled niet in de XML (standaard aan); Delay geen); TimeTrigger (Enabled false; Delay PT1M)')) "een trigger zonder eigenschappen wordt gevonden en een lege Enabled is de standaard ($($bare.Text))"
    Assert-True ($bare.Text.Contains('RunLevel niet in de XML (standaard LeastPrivilege); LogonType niet in de XML')) 'een ontbrekende RunLevel en LogonType'
    Assert-True ($bare.Text.Contains('TAAK instelling: Enabled niet in de XML (standaard aan)')) 'een ontbrekende instelling Enabled is de standaard'
}

Invoke-ImageTest -Name 'Deel 3: het plan van first-boot.ps1 zonder -Apply, met de opdracht van de taak, de afsluitcode, een tijdslimiet en fouten' -Action {
    $run = Invoke-DiagnosePart -Part 3
    Assert-Report -Run $run -Part 3 -Where 'deel 3 met nepbron'
    Assert-True ($run.Text.Contains('PLAN afsluitcode: 0; uitvoer en fouten, de eerste 40 regels van 2')) 'de afsluitcode en het aantal regels'
    Assert-True ($run.Text.Contains('| Plan voor first-boot.ps1')) 'de uitvoer van het plan'
    $timed = Invoke-DiagnosePart -Part 3 -Provider (New-FakeProvider -Override @{ PlanRun = { param($Root, $TaskArguments) @{ Command = 'powershell.exe -File x'; FromTask = $false; Code = 'geen'; Lines = @('Het plan was niet klaar na 4 seconden; afgebroken.'); TimedOut = $true; Note = 'x' } } })
    Assert-True ($timed.Text -match 'PLAN TIJDSLIMIET: Het plan was niet klaar na 4 seconden') 'een plan dat blijft hangen'
    $failed = Invoke-DiagnosePart -Part 3 -Provider (New-FakeProvider -Override @{ PlanRun = { param($Root, $TaskArguments) throw 'kon powershell.exe niet starten' } })
    Assert-True ($failed.Text -match 'PLAN first-boot.ps1: niet uitgevoerd \(kon powershell\.exe niet starten\)') 'een plan dat niet start'
    Assert-True ($failed.Json.ok -eq $true) 'het deel breekt niet af'

    # Het echte kindproces, met een stub-script: zonder -Apply (ook al staat het in de argumenten van de taak), met de foutmelding en de positie
    # van een script dat stuk is, en met een tijdslimiet voor een script dat blijft hangen.
    $work = New-TestWorkspace
    try {
        $bin = Join-Path $work 'bin'
        New-Item -ItemType Directory -Force -Path $bin | Out-Null
        $stub = Join-Path $bin 'first-boot.ps1'
        $stubPath = $stub
        $taskWith = {
            param($Name)
            @{ Found = $true; Source = 'Get-ScheduledTask'; Note = ''; State = 'Ready'; LastRun = $null; NextRun = $null; LastResult = 0; Missed = 0
                Xml = ('<Task><Actions><Exec><Command>powershell.exe</Command><Arguments>-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $stubPath + '" -Apply</Arguments></Exec></Actions></Task>') }
        }.GetNewClosure()
        $provider = New-FakeProvider
        $provider.Remove('PlanRun')
        $provider['Task'] = $taskWith

        [IO.File]::WriteAllText($stub, "param([switch] `$Apply)`nWrite-Output ('APPLY=' + `$Apply.IsPresent)`nWrite-Output 'Plan voor first-boot.ps1'`nexit 3`n")
        $ok = Invoke-DiagnosePart -Part 3 -Provider $provider -Root $work
        Assert-Report -Run $ok -Part 3 -Where 'deel 3 met een echt kindproces'
        Assert-True ($ok.Text.Contains('PLAN opdracht (argumenten van de taak, zonder -Apply)')) 'de opdracht komt uit de taak'
        Assert-True ($ok.Text.Contains('| APPLY=False')) 'het script kreeg -Apply niet'
        Assert-True ($ok.Text.Contains('PLAN afsluitcode: 3')) 'de afsluitcode van het script'
        Assert-True ($ok.Text -notmatch 'powershell\.exe .*-Apply') 'de opdracht in de uitvoer heeft geen -Apply'

        [IO.File]::WriteAllText($stub, "Import-Module -Name (Join-Path `$PSScriptRoot 'bestaat-niet.psm1') -ErrorAction Stop`nexit 0`n")
        $broken = Invoke-DiagnosePart -Part 3 -Provider $provider -Root $work
        Assert-Report -Run $broken -Part 3 -Where 'deel 3 met een kapot script'
        Assert-True ($broken.Text -match 'PLAN afsluitcode: 1') 'een script dat stuk is, geeft afsluitcode 1'
        Assert-True ($broken.Text -match 'bestaat-niet\.psm1') 'de foutmelding staat erbij'
        Assert-True ($broken.Text -match 'first-boot\.ps1:1') 'en de positie in het script'

        # De taak van het image (New-RiseFirstBootTaskXml in de payload) start het script met de call-operator in -Command, niet met -File: onder een gehandhaafde beleidslaag geeft -File
        # 'Cannot dot-source this command ...' (gemeten door core op 2026.12.5). Het plan draait dezelfde tekst zonder -Apply, ook als de taak niet te lezen of niet te herkennen is.
        $handlerText = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
        $newProvider = {
            param([string] $TaskText)
            $arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + $TaskText + '"'
            $xml = '<Task><Actions><Exec><Command>powershell.exe</Command><Arguments>' + $arguments.Replace('&', '&amp;').Replace('''', '&apos;') + '</Arguments></Exec></Actions></Task>'
            $p = New-FakeProvider
            $p.Remove('PlanRun')
            $p['Task'] = { param($Name) @{ Found = $true; Source = 'Get-ScheduledTask'; Note = ''; State = 'Ready'; LastRun = $null; NextRun = $null; LastResult = 0; Missed = 0; Xml = $xml } }.GetNewClosure()
            $p
        }
        $callText = 'try { & ''' + $stub.Replace('''', '''''') + ''' -Apply; exit $LASTEXITCODE } ' + $handlerText
        [IO.File]::WriteAllText($stub, "param([switch] `$Apply)`nWrite-Output ('APPLY=' + `$Apply.IsPresent)`nWrite-Output 'Plan voor first-boot.ps1'`nexit 3`n")
        $call = Invoke-DiagnosePart -Part 3 -Provider (& $newProvider $callText) -Root $work
        Assert-Report -Run $call -Part 3 -Where 'deel 3 met de call-operator van de taak'
        Assert-True ($call.Text.Contains('PLAN opdracht (argumenten van de taak, zonder -Apply): powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''')) "de opdracht komt uit de taak en gebruikt de call-operator ($($call.Text))"
        Assert-True ($call.Text.Contains('| APPLY=False')) 'het script kreeg -Apply niet'
        Assert-True ($call.Text.Contains('PLAN afsluitcode: 3')) 'de afsluitcode van het script komt terug (niet 1)'
        Assert-True ($call.Text -notmatch 'PLAN opdracht .*-File|powershell\.exe .*-Apply') 'de opdracht heeft geen -File en geen -Apply'

        [IO.File]::WriteAllText($stub, "Import-Module -Name (Join-Path `$PSScriptRoot 'bestaat-niet.psm1') -ErrorAction Stop`nexit 0`n")
        $callBroken = Invoke-DiagnosePart -Part 3 -Provider (& $newProvider $callText) -Root $work
        Assert-True ($callBroken.Text -match 'PLAN afsluitcode: 1') 'een script dat stuk is, geeft afsluitcode 1'
        Assert-True ($callBroken.Text -match '\| FOUT: .*bestaat-niet\.psm1') 'met een regel FOUT en de foutmelding van de catch'

        [IO.File]::WriteAllText($stub, "param([switch] `$Apply)`nWrite-Output ('APPLY=' + `$Apply.IsPresent)`nexit 3`n")
        $notFound = New-FakeProvider
        $notFound.Remove('PlanRun')
        $notFound['Task'] = { param($Name) @{ Found = $false; Source = ''; Note = 'No MSFT_ScheduledTask objects found'; State = ''; LastRun = $null; NextRun = $null; LastResult = $null; Missed = $null; Xml = '' } }
        $standard = Invoke-DiagnosePart -Part 3 -Provider $notFound -Root $work
        Assert-True ($standard.Text.Contains('PLAN opdracht (standaardopdracht met de call-operator; de taak is niet gelezen of de opdracht niet herkend): powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''')) "zonder taak maakt het plan zelf een opdracht met de call-operator ($($standard.Text))"
        Assert-True ($standard.Text.Contains('| APPLY=False') -and $standard.Text.Contains('PLAN afsluitcode: 3')) 'die het script zonder -Apply draait'
        $other = Invoke-DiagnosePart -Part 3 -Provider (& $newProvider 'Start-Process x -ArgumentList -Apply') -Root $work
        Assert-True ($other.Text.Contains('PLAN opdracht (standaardopdracht met de call-operator;') -and $other.Text.Contains('| APPLY=False')) 'een tekst waarin -Apply blijft staan, wordt niet gedraaid: het plan maakt zelf de opdracht'

        [IO.File]::WriteAllText($stub, "Start-Sleep -Seconds 120`nexit 0`n")
        $watch = [Diagnostics.Stopwatch]::StartNew()
        $hang = Invoke-DiagnosePart -Part 3 -Provider $provider -Root $work -PlanSeconds 3
        $watch.Stop()
        Assert-Report -Run $hang -Part 3 -Where 'deel 3 met een script dat blijft hangen'
        Assert-True ($hang.Text -match 'PLAN TIJDSLIMIET: Het plan was niet klaar na 3 seconden; afgebroken') 'een tijdslimiet in plaats van een deel dat blijft hangen'
        Assert-True ($watch.Elapsed.TotalSeconds -lt 80) "het deel was na $([int] $watch.Elapsed.TotalSeconds) seconden klaar, ver voor de 120 seconden van het script"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Deel 4: C:\RISE met grootte en tijd per onderdeel, state en logs, en het woord state in de resultaatregel' -Action {
    $run = Invoke-DiagnosePart -Part 4
    Assert-Report -Run $run -Part 4 -Where 'deel 4'
    Assert-True ($run.Text.Contains('RISE bin: map, 2 bestand(en), 151000 bytes, gewijzigd 2026-12-24 01:00:00Z')) 'een map met grootte en tijd'
    Assert-True ($run.Text.Contains('RISE probe.ps1: bestand, 2000 bytes')) 'een bestand'
    Assert-True ($run.Text.Contains('RISE state\lockdown.json: 40 bytes, 2026-12-24 01:00:00Z')) 'de map state'
    Assert-True ($run.Text.Contains('RISE logs\first-boot.log: 900 bytes')) 'de map logs'
    Assert-True ($run.Text.Contains('RISE bin\first-boot.ps1: 31000 bytes')) 'first-boot.ps1 bestaat'
    Assert-True ($run.Text.Contains('RISE state\first-boot.json: ONTBREEKT')) 'first-boot.json ontbreekt'
    Assert-True ($run.Json.state -eq 'missing') 'de resultaatregel zegt state missing'
    $withState = Invoke-DiagnosePart -Part 4 -Provider (New-FakeProvider -Override @{ RiseFiles = { param($Path) if ($Path -like '*state') { @{ Exists = $true; Items = @(@{ Name = 'first-boot.json'; Bytes = 200; Time = [datetime] '2026-12-24T01:12:00Z'; Path = 'x' }) } } else { @{ Exists = $false; Items = @() } } } })
    Assert-True ($withState.Json.state -eq 'present') 'met first-boot.json: state present'
    Assert-True ($withState.Text.Contains('RISE bin: de map bestaat niet')) 'een map die ontbreekt wordt gemeld'
    $noScript = Invoke-DiagnosePart -Part 4 -Provider (New-FakeProvider -Override @{ RiseFiles = { param($Path) if ($Path -like '*bin') { @{ Exists = $true; Items = @(@{ Name = 'apply-profile.ps1'; Bytes = 10; Time = [datetime] '2026-12-24T01:00:00Z'; Path = 'y' }) } } else { @{ Exists = $false; Items = @() } } } })
    Assert-True ($noScript.Text.Contains('RISE bin\first-boot.ps1: ONTBREEKT')) 'een ontbrekend first-boot.ps1 wordt gemeld'
    $noRoot = Invoke-DiagnosePart -Part 4 -Provider (New-FakeProvider -Override @{ RiseItems = { param($Path) @{ Exists = $false; Items = @() } } })
    Assert-True ($noRoot.Text -match 'RISE .*: BESTAAT NIET') 'een map die ontbreekt'
}

Invoke-ImageTest -Name 'Delen 5 tot en met 7: de laatste 40 regels van de logboeken, de datum een keer per dag, en empty als er geen logboek is' -Action {
    $logs = @{ RiseFiles = {
            param($Path)
            if ($Path -like '*logs') { return @{ Exists = $true; Items = @(@{ Name = 'first-boot.log'; Bytes = 2000; Time = [datetime] '2026-12-24T01:12:00Z'; Path = 'a' }, @{ Name = 'apply-profile.log'; Bytes = 500; Time = [datetime] '2026-12-24T01:11:00Z'; Path = 'b' }) } }
            @{ Exists = $false; Items = @() }
        } }
    $one = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override $logs)
    Assert-Report -Run $one -Part 5 -Where 'deel 5'
    Assert-True ($one.Text.Contains('LOG 1: first-boot.log, 2000 bytes, gewijzigd 2026-12-24 01:12:00Z; de laatste 40 regels')) 'het nieuwste logboek met grootte en tijd'
    Assert-True ($one.Text.Contains('| 2026-12-24T01:12:01Z [INFO] regel 1')) 'de eerste regel heeft de datum'
    Assert-True ($one.Text.Contains('| 01:12:02 [INFO] regel 2')) 'de volgende regels van dezelfde dag zonder datum'
    Assert-True ($one.Text.Contains('regel 40')) 'de nieuwste regel staat erbij'
    Assert-True ($one.Json.empty -eq $false) 'niet leeg'
    $two = Invoke-DiagnosePart -Part 6 -Provider (New-FakeProvider -Override $logs)
    Assert-True ($two.Text.Contains('LOG 2: apply-profile.log')) 'het tweede logboek'
    $three = Invoke-DiagnosePart -Part 7 -Provider (New-FakeProvider -Override $logs)
    Assert-True ($three.Json.empty -eq $true) 'er is geen derde logboek: empty'
    Assert-True ($three.Text.Contains('LOG 3: geen logboek (er zijn 2 bestand(en) in logs)')) 'met de reden'
    $none = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override @{ RiseFiles = { param($Path) @{ Exists = $false; Items = @() } } })
    Assert-True ($none.Json.empty -eq $true) 'zonder map logs is er geen logboek'
    $empty = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override (@{ LogTail = { param($Path, $Count) @() } } + $logs))
    Assert-True ($empty.Text.Contains('LOG: het bestand is leeg')) 'een leeg logboek'
    $broken = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override (@{ LogTail = { param($Path, $Count) throw 'het bestand is in gebruik' } } + $logs))
    Assert-True ($broken.Text -match 'LOG 1: niet te lezen \(het bestand is in gebruik\)') 'een logboek dat niet te lezen is'
}

Invoke-ImageTest -Name 'Deel 8 en 9: fouten van het laatste uur per id en bron, en het PowerShell-logboek zonder scriptblokken' -Action {
    $events = {
        param($LogName, $Since)
        $list = @()
        for ($i = 1; $i -le 9; $i++) { $list += @{ Time = [datetime] ('2026-12-24T01:' + ('{0:D2}' -f (10 + $i)) + ':00Z'); Id = (1000 + $i); Source = ('Bron' + $i); Message = ('Fout nummer ' + $i + ' met een lange tekst ' + ('x' * 300)) } }
        $list += @{ Time = [datetime] '2026-12-24T01:30:00Z'; Id = 1001; Source = 'Bron1'; Message = 'Dezelfde fout nog een keer' }
        $list
    }
    $run = Invoke-DiagnosePart -Part 8 -Provider (New-FakeProvider -Override @{ Events = $events })
    Assert-Report -Run $run -Part 8 -Where 'deel 8'
    Assert-True ($run.Text -match 'FOUTEN System: 10 fout\(en\) in het laatste uur, 9 soort\(en\)') 'het aantal en de soorten'
    Assert-Equal 6 @($run.Lines | Where-Object { $_ -match '^FOUT System ' }).Count 'hoogstens zes groepen per logboek'
    Assert-True ($run.Text -match 'FOUT System id 1001 bron Bron1 x2 2026-12-24 01:30:00Z') 'de nieuwste eerst, met het aantal'
    $quiet = Invoke-DiagnosePart -Part 8
    Assert-True ($quiet.Text.Contains('FOUTEN System: geen fouten in het laatste uur')) 'zonder fouten'

    $off = Invoke-DiagnosePart -Part 9
    Assert-True ($off.Text -match 'POWERSHELL Microsoft-Windows-PowerShell/Operational: UIT') 'het logboek staat uit'
    $on = Invoke-DiagnosePart -Part 9 -Provider (New-FakeProvider -Override @{ PowerShellLog = { param($Since) @{ Enabled = $true; Skipped = 12; Events = @(@{ Time = [datetime] '2026-12-24T01:40:00Z'; Id = 4100; Level = 'Error'; Message = 'Error Message = het script faalde' }) } } })
    Assert-True ($on.Text -match '1 gebeurtenis\(sen\) in het laatste uur .*; 12 scriptblok-gebeurtenis\(sen\) \(id 4104\) overgeslagen') 'de scriptblokken worden geteld en niet getoond'
    Assert-True ($on.Text -match 'PS 2026-12-24 01:40:00Z id 4100 Error: Error Message = het script faalde') 'een fout'
}

Invoke-ImageTest -Name 'Deel 10: het aantal opstarten sinds de uitrol en de klassieke gebeurtenissen 400 en 403 van first-boot.ps1, met -Apply (de taak) of zonder (het plan)' -Action {
    $handlerFull = 'catch { $e = ($_.Exception.Message -replace ''\s+'', '' '') -replace ''[^\x20-\x7E]'', ''?''; Write-Output (''FOUT: '' + ($e -replace ''^(.{0,500}).*$'', ''$1'')); exit 1 }'
    $callApply = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply; exit $LASTEXITCODE } ' + $handlerFull + '"'
    $callPlan = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "try { & ''C:\RISE\bin\first-boot.ps1''; exit $LASTEXITCODE } ' + $handlerFull + '"'
    $classic = {
        param($Since)
        @{ Enabled = $true; Events = @(
                @{ Time = [datetime] '2026-12-24T01:11:00Z'; Id = 400; HostApplication = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\RISE\bin\first-boot.ps1 -Apply' },
                @{ Time = [datetime] '2026-12-24T01:11:30Z'; Id = 403; HostApplication = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\RISE\bin\first-boot.ps1 -Apply' },
                @{ Time = [datetime] '2026-12-24T01:50:00Z'; Id = 400; HostApplication = 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\RISE\bin\first-boot.ps1' },
                @{ Time = [datetime] '2026-12-24T01:12:00Z'; Id = 400; HostApplication = $callApply },
                @{ Time = [datetime] '2026-12-24T01:51:00Z'; Id = 400; HostApplication = $callPlan }) }
    }.GetNewClosure()
    $boots = { param($Since) @{ Items = @(@{ Time = [datetime] '2026-12-24T01:05:00Z'; Id = 12 }, @{ Time = [datetime] '2026-12-24T01:10:00Z'; Id = 12 }, @{ Time = [datetime] '2026-12-24T01:10:05Z'; Id = 6005 }, @{ Time = [datetime] '2026-12-24T01:04:50Z'; Id = 6006 }, @{ Time = [datetime] '2026-12-24T01:04:00Z'; Id = 6008 }) } }
    $run = Invoke-DiagnosePart -Part 10 -Provider (New-FakeProvider -Override @{ ClassicLog = $classic; BootEvents = $boots })
    Assert-Report -Run $run -Part 10 -Where 'deel 10'
    Assert-True ($run.Text.Contains('OPSTARTEN sinds de uitrol van de VM (2026-12-24 01:00:00Z): Event 12 (Kernel-General, het besturingssysteem startte) x2; 6005 (logboekdienst gestart) x1; 6006 (netjes gestopt) x1; 6008 (onverwacht gestopt) x1')) 'het aantal opstarten per gebeurtenis'
    Assert-True ($run.Text.Contains('OPSTARTEN de laatste Event 12, nieuwste eerst: 2026-12-24 01:10:00Z; 2026-12-24 01:05:00Z')) 'de tijden van de opstarten'
    Assert-True ($run.Text.Contains('met -Apply (de taak) 3; zonder -Apply (het plan van deze diagnose) 2')) 'het onderscheid tussen de taak en het plan, ook als -Apply voor een puntkomma staat (de call-operator)'
    Assert-True ($run.Text -match 'PSKLASSIEK taak 2026-12-24 01:11:30Z id 403: .*first-boot\.ps1 -Apply') 'de gebeurtenissen van de taak, nieuwste eerst'
    Assert-True ($run.Text.Contains('PSKLASSIEK taak 2026-12-24 01:12:00Z id 400: ') -and $run.Text.Contains('-Command "try { & ''C:\RISE\bin\first-boot.ps1'' -Apply;')) 'de start van de taak met de call-operator'
    $none = Invoke-DiagnosePart -Part 10
    Assert-True ($none.Text.Contains('PSKLASSIEK geen gebeurtenis 400 of 403 met first-boot.ps1 en -Apply: in dit logboek staat geen start van de taak')) 'zonder start van de taak zegt het deel dat'
    $off = Invoke-DiagnosePart -Part 10 -Provider (New-FakeProvider -Override @{ ClassicLog = { param($Since) @{ Enabled = $false; Events = @() } } })
    Assert-True ($off.Text -match 'PSKLASSIEK logboek Windows PowerShell: UIT, dus geen bewijs') 'een uitgezet logboek bewijst niets'
}

Invoke-ImageTest -Name 'Deel 11 en 12: de mappen bin en bin\lib, en de compacte staat voor en na een experiment (met state en task in de resultaatregel)' -Action {
    $bin = Invoke-DiagnosePart -Part 11
    Assert-Report -Run $bin -Part 11 -Where 'deel 11'
    Assert-True ($bin.Text.Contains('LIJST bin\first-boot.ps1: 31000 bytes, 2026-12-24 01:00:00Z')) 'een bestand in bin'
    Assert-True ($bin.Text.Contains('LIJST bin\lib\RiseVm.psm1: 120000 bytes')) 'een bestand in bin\lib'

    $state = @{ StateFile = { param($Path) @{ Exists = $true; Bytes = 251; Time = [datetime] '2026-12-24T01:20:00Z'; Problem = ''
                Fields = @{ Result = 'running'; Failure = ''; Attempts = '1'; Pending = 'False' }
                Steps = @(@{ Name = 'entra-join'; Status = 'running'; Code = ''; Time = '2026-12-24T01:20:00Z' }) } } }
    $present = Invoke-DiagnosePart -Part 12 -Provider (New-FakeProvider -Override $state)
    Assert-Report -Run $present -Part 12 -Where 'deel 12'
    Assert-True ($present.Text.Contains('STAAT first-boot.json: AANWEZIG, 251 bytes, gewijzigd 2026-12-24 01:20:00Z')) 'de staat bestaat'
    Assert-True ($present.Text.Contains('STAAT result=running failure= attempts=1 pendingReboot=False')) 'de velden van de staat'
    Assert-True ($present.Text.Contains('STAAT stap entra-join=running () 2026-12-24T01:20:00Z')) 'de stappen'
    Assert-True ($present.Json.state -eq 'present' -and $present.Json.task -eq 'found') 'de resultaatregel: state present, task found'
    Assert-True ($present.Text.Contains('STAAT state: lockdown.json 40 bytes')) 'de map state'
    Assert-True ($present.Text.Contains('STAAT logs: first-boot.log 900 bytes')) 'de map logs'
    Assert-True ($present.Text.Contains('LOG 1: first-boot.log')) 'het nieuwste logboek'
    Assert-Equal 12 @($present.Lines | Where-Object { $_ -match '^\| ' }).Count 'de laatste 12 regels'
    $missing = Invoke-DiagnosePart -Part 12
    Assert-True ($missing.Text.Contains('STAAT first-boot.json: ONTBREEKT')) 'zonder staat'
    Assert-True ($missing.Json.state -eq 'missing') 'state missing'
    $unknown = Invoke-DiagnosePart -Part 12 -Provider (New-FakeProvider -Override @{ StateFile = { param($Path) throw 'geen toegang' }; Task = { param($Name) throw 'geen toegang' } })
    Assert-True ($unknown.Json.state -eq 'unknown' -and $unknown.Json.task -eq 'unknown') 'een bron die faalt geeft unknown, geen missing'
    Assert-True ($present.Text.Contains('STAAT appLockerProof: ONTBREEKT in first-boot.json')) 'een bron zonder bewijs van stap 4b zegt dat het ontbreekt'
}

Invoke-ImageTest -Name 'Deel 12: het bewijs van stap 4b (appLockerProof) uit een echt first-boot.json, met de stappen van de ladder, of de regel dat het veld ontbreekt' -Action {
    $work = New-TestWorkspace
    try {
        $stateFolder = Join-Path $work 'state'
        New-Item -ItemType Directory -Path $stateFolder | Out-Null
        $file = Join-Path $stateFolder 'first-boot.json'
        $head = '{"result":"running","failure":"","attempts":1,"pendingReboot":false,"steps":[{"name":"applocker-proof","status":"ok","code":"","time":"2026-12-24T01:19:00Z"}]'
        # De standaardbron voor first-boot.json, niet de nepbron: het echte bestand wordt gelezen.
        $provider = New-FakeProvider
        $provider.Remove('StateFile')

        $proof = ',"appLockerProof":{"result":"pending-after-restart","code":"applocker-proof-pending","via":"service-restart","since":"2026-12-24T01:12:00Z","finished":"2026-12-24T01:18:11Z","convertedTime":null,"seconds":371,"steps":[{"step":"start-service","ok":true,"after":3,"detail":"AppIDSvc draait"},{"step":"converter-task","ok":false,"after":40,"detail":"geen omgezet bestand"},{"step":"gpupdate","ok":false,"after":190,"detail":"AppIDSvc draait, geen .AppLocker-bestand"}]}}'
        [IO.File]::WriteAllText($file, ($head + $proof), (New-Object System.Text.UTF8Encoding($false)))
        $with = Invoke-DiagnosePart -Part 12 -Provider $provider -Root $work
        Assert-Report -Run $with -Part 12 -Where 'met bewijs'
        Assert-True ($with.Text.Contains('STAAT appLockerProof result=pending-after-restart code=applocker-proof-pending via=service-restart seconds=371 since=2026-12-24T01:12:00Z finished=2026-12-24T01:18:11Z convertedTime=null stappen=3')) 'de kop van het bewijs: uitkomst, code, weg, seconden, tijden en geen omgezet bestand'
        Assert-True ($with.Text.Contains('STAAT appLockerProof stap start-service ok=True after=3 detail=AppIDSvc draait')) 'de eerste stap'
        Assert-True ($with.Text.Contains('STAAT appLockerProof stap converter-task ok=False after=40 detail=geen omgezet bestand')) 'een stap die niet hielp'
        Assert-True ($with.Text.Contains('STAAT appLockerProof stap gpupdate ok=False after=190')) 'de volgende stap van de ladder'
        Assert-True ($with.Json.state -eq 'present') 'de resultaatregel: state present'

        $converted = $proof.Replace('"convertedTime":null', '"convertedTime":"2026-12-24T01:12:41Z"').Replace('pending-after-restart', 'proven')
        [IO.File]::WriteAllText($file, ($head + $converted), (New-Object System.Text.UTF8Encoding($false)))
        $proven = Invoke-DiagnosePart -Part 12 -Provider $provider -Root $work
        Assert-True ($proven.Text.Contains('STAAT appLockerProof result=proven code=applocker-proof-pending')) 'proven met de code van het bestand'
        Assert-True ($proven.Text.Contains('convertedTime=2026-12-24T01:12:41Z')) 'het tijdstip van het omgezette bestand'

        # Meer stappen dan er getoond worden: de rest wordt geteld, niet stil weggelaten.
        $many = @()
        foreach ($i in 1..10) { $many += ('{"step":"gpupdate","ok":false,"after":' + $i + ',"detail":"stap ' + $i + '"}') }
        $manyProof = ',"appLockerProof":{"result":"pending-after-restart","code":"applocker-proof-pending","via":"gpupdate","since":"2026-12-24T01:12:00Z","finished":"2026-12-24T01:18:11Z","convertedTime":null,"seconds":371,"steps":[' + ($many -join ',') + ']}}'
        [IO.File]::WriteAllText($file, ($head + $manyProof), (New-Object System.Text.UTF8Encoding($false)))
        $cut = Invoke-DiagnosePart -Part 12 -Provider $provider -Root $work
        Assert-Report -Run $cut -Part 12 -Where 'met tien stappen'
        Assert-True ($cut.Text.Contains('stappen=10')) 'het aantal stappen in de kop'
        Assert-True ($cut.Text.Contains('STAAT appLockerProof nog 2 stappen niet getoond')) 'de rest wordt geteld'

        # Een first-boot.json van voor deze eigenschap, of met de waarde null: de regel zegt dat het veld ontbreekt.
        foreach ($tail in '}', ',"appLockerProof":null}') {
            [IO.File]::WriteAllText($file, ($head + $tail), (New-Object System.Text.UTF8Encoding($false)))
            $without = Invoke-DiagnosePart -Part 12 -Provider $provider -Root $work
            Assert-True ($without.Text.Contains('STAAT appLockerProof: ONTBREEKT in first-boot.json')) "zonder bewijs ($tail)"
            Assert-True (-not $without.Text.Contains('STAAT appLockerProof result=')) "geen kop zonder bewijs ($tail)"
        }
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Uitvoer: hoogstens 3300 bytes, de resultaatregel onderaan, het oudste van een logboek valt weg en niets valt buiten de grens' -Action {
    # 100 bestanden in bin: veel te veel voor een deel. De regels worden korter en daarna weggelaten; het resultaat blijft onder de grens.
    $many = @{ RiseItems = { param($Path) @{ Exists = $true; Items = @(1..100 | ForEach-Object { @{ Name = ('script-met-een-lange-naam-' + $_ + '.ps1'); Dir = $false; Items = 0; Bytes = (1000 + $_); Time = [datetime] '2026-12-24T01:00:00Z' } }) } } }
    $run = Invoke-DiagnosePart -Part 11 -Provider (New-FakeProvider -Override $many)
    Assert-Report -Run $run -Part 11 -Where 'deel 11 met 200 regels'
    Assert-True ($run.Text -match '\.\.\. \d+ regel\(s\) weggelaten \(uitvoergrens\)') 'wat niet past, staat als weggelaten'
    Assert-True ($run.Lines[$run.Lines.Count - 1].StartsWith('RISE-DIAGNOSE ')) 'de resultaatregel staat onderaan'
    Assert-True ($run.Json.ok -eq $true) 'het deel is ok'

    # Een logboek met lange regels: de regels worden korter, de kop blijft heel en de nieuwste regel blijft.
    $long = @{ LogTail = { param($Path, $Count) 1..$Count | ForEach-Object { '2026-12-24T01:12:00Z [ERROR] regel ' + $_ + ' ' + ('x' * 400) } } }
    $log = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override $long)
    Assert-Report -Run $log -Part 5 -Where 'deel 5 met lange regels'
    Assert-True ($log.Text.Contains('LOG 1: first-boot.log, 900 bytes, gewijzigd 2026-12-24 01:12:00Z; de laatste 40 regels (de datum staat alleen bij de eerste regel van een dag)')) 'de kop blijft heel'
    Assert-True ($log.Text -match 'regel 40 ') 'de nieuwste regel blijft'
    Assert-True ($log.Text.Contains('...')) 'een regel is ingekort'
}

Invoke-ImageTest -Name 'Maskeren: ID''s, SID''s, profielmappen, e-mailadressen, tenantdomeinen, AzureAD en computer\naam en de namen van lokale gebruikers komen er niet in' -Action {
    $hostile = @(
        ('regel met GUID ' + $guid + ' en zonder streepjes ' + ($guid -replace '-', '')),
        ('account ' + $sid + ' in ' + $userFolder),
        ('mail ' + $mail + ' en tenant ' + $tenantDomain),
        ($azureName + ' en vm-risetest-1\riseadmin'),
        'het lokale account riseadmin is aangemeld; Administrator is ingebouwd',
        ('Eerste start voor ' + [string][char] 233 + ' en ' + [string][char] 8364 + ' klaar'),
        ('pad ' + $publicFolder + '\x en ' + $defaultFolder + '\y blijven staan'))
    $source = $hostile
    $run = Invoke-DiagnosePart -Part 5 -Provider (New-FakeProvider -Override @{ LogTail = { param($Path, $Count) $source }.GetNewClosure() })
    Assert-Report -Run $run -Part 5 -Where 'deel 5 met gevoelige regels'
    foreach ($secret in $guid, ($guid -replace '-', ''), $sid, 'jan.jansen', $mail, $tenantDomain, 'Jan Jansen', 'riseadmin') {
        Assert-True (-not $run.Text.Contains($secret)) "niet in de uitvoer: $($secret.Substring(0, [math]::Min(8, $secret.Length)))..."
    }
    Assert-True ($run.Text.Contains('<id>')) 'een GUID wordt <id>'
    Assert-True ($run.Text.Contains('S-1-<sid>')) 'een SID wordt S-1-<sid>'
    Assert-True ($run.Text.Contains('<upn>')) 'een adres wordt <upn>'
    Assert-True ($run.Text.Contains('<tenant>.onmicrosoft.com') -or $run.Text.Contains('<upn>')) 'een tenantdomein wordt gemaskeerd'
    Assert-True ($run.Text.Contains('AzureAD\<user>')) 'AzureAD\naam wordt AzureAD\<user>'
    Assert-True ($run.Text.Contains('<user>')) 'een naam van een gebruiker wordt <user>'
    Assert-True ($run.Text.Contains('Administrator')) 'een ingebouwd account blijft zichtbaar'
    Assert-True ($run.Text.Contains($publicFolder) -and $run.Text.Contains($defaultFolder)) 'Public en Default blijven staan'
    Assert-True ($run.Text -notmatch '[^\x20-\x7e\r\n]') 'alleen ASCII: een teken buiten ASCII wordt een vraagteken'
    Assert-True ($run.Text -match 'Eerste start voor \? en \? klaar') 'de tekens buiten ASCII zijn vraagtekens'
}

Invoke-ImageTest -Name 'Resultaatregel: een onbekend deel is een fout zonder uitvoer, en een script dat zelf faalt geeft toch een resultaatregel' -Action {
    foreach ($number in 0, 13, 99) {
        $run = Invoke-DiagnosePart -Part $number
        Assert-Equal 1 $run.Lines.Count "deel $number : alleen de resultaatregel"
        Assert-True ($run.ResultLine -match '^RISE-DIAGNOSE \{"ok":false,"reason":"part-unknown","part":\d+\}$') "deel $number : part-unknown"
    }
    $boom = Invoke-DiagnosePart -Part 1 -Provider (New-FakeProvider -Override @{ ComputerName = { throw 'onverwacht' } })
    Assert-True ($boom.Json.ok -eq $true) 'een bron die faalt breekt het deel niet af'
}

if ($null -ne $windowsPowerShell) {
    Invoke-ImageTest -Name 'Constrained Language Mode: elk deel draait met de nepbronnen in een kindproces zonder blokkade en geeft dezelfde uitvoer' -Action {
        $work = New-TestWorkspace
        try {
            $driver = New-Object System.Collections.Generic.List[string]
            $driver.Add('$ErrorActionPreference = ''Stop''')
            $driver.Add($providerText)
            $driver.Add('$RiseDiagnoseRoot = ''C:\RISE-test''')
            $driver.Add('$RiseDiagnoseSinceUtc = ''2026-12-24T01:00:00Z''')
            $driver.Add('if ($env:RISE_TEST_CLM -eq ''1'') { $ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'' }')
            $driver.Add('foreach ($n in 1, 2, 4, 5, 8, 9, 10, 11, 12) { $RiseDiagnosePart = $n; & ''' + $diagnoseScript + ''' }')
            $file = Join-Path $work 'driver.ps1'
            [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $outputs = @{}
            foreach ($clm in '0', '1') {
                $info = New-Object System.Diagnostics.ProcessStartInfo
                $info.FileName = $windowsPowerShell.Source
                $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.UseShellExecute = $false
                $info.EnvironmentVariables['RISE_TEST_CLM'] = $clm
                $process = [System.Diagnostics.Process]::Start($info)
                $stdout = $process.StandardOutput.ReadToEnd()
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                Assert-Equal 0 $process.ExitCode "het kindproces slaagt (CLM $clm): $stderr"
                $outputs[$clm] = $stdout
            }
            Assert-True ($outputs['1'] -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') 'geen blokkade van Constrained Language Mode in de uitvoer'
            Assert-Equal 9 ([regex]::Matches($outputs['1'], '(?m)^RISE-DIAGNOSE \{"ok":true').Count) 'elk deel geeft ok'
            Assert-Equal $outputs['0'] $outputs['1'] 'dezelfde uitvoer als in FullLanguage'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proef in Constrained Language Mode is niet gedraaid.' | Out-Host
}

Invoke-ImageTest -Name 'Start-FirstBootTask.ps1: een taak die niet bestaat wordt niet gestart en geeft task-missing' -Action {
    $RiseTaskName = 'RISE-test-bestaat-niet-' + [guid]::NewGuid().ToString('N')
    $lines = @(& $startScript)
    Assert-True ($lines[$lines.Count - 1] -eq 'RISE-EXPERIMENT {"ok":false,"reason":"task-missing"}') "de resultaatregel ($($lines[$lines.Count - 1]))"
    Assert-True (($lines -join "`n") -match 'NIET GEVONDEN, dus niet te starten') 'de melding'
    Assert-True (($lines -join "`n") -cmatch '\A[\x20-\x7e\r\n]+\z') 'alleen ASCII'
}

Write-TestSummary
