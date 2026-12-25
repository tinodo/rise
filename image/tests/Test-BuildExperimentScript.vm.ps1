Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Run-AppIdExperiment.ps1: de foutinjectie van postBuild.experiment (Run Command, SYSTEM), zoals de VM het script draait: Windows PowerShell 5.1, met nepbronnen ($RiseExperimentProviders: een nep van de klok, van sc.exe en van
# Start-Sleep) en de naam uit het voorvoegsel van de pipeline ($RiseExperimentName). Er verandert NIETS aan deze machine: elke aanroep van sc.exe gaat naar het nepbestand, en de test heeft geen weg naar de echte sc.exe (een proef
# zonder nepbronnen zou de dienst Application Identity van de machine starten, uitzetten of stoppen, dus die proef bestaat niet; ook niet in een kindproces). De gegevens zijn gemaakt: de GUID's en de e-mailadressen zijn synthetisch
# en wat een profielmap lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De pipeline-kant (de sectie, het probleem, de samenvatting) staat in Test-BuildExperiment.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$experimentScript = Join-Path $runcommand 'Run-AppIdExperiment.ps1'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$guid = '00000000-0000-0000-0000-000000000861'
$usersRoot = 'C:\' + 'Users\'
$mail = 'jan.jansen' + '@' + 'example.com'

# De nepbronnen als tekst, zodat dezelfde bronnen ook in een kindproces in Constrained Language Mode draaien. $Record is een hashtable van de test. De dienst heeft een toestand (State), een doeltoestand (Target) die ze na
# Pending vragen van de toestand bereikt, en een starttype; sc.exe doet wat sc.exe doet: start (1056 als de dienst al draait, 1058 bij disabled), config (5 bij Access is denied), stop (1062 als de dienst niet draait).
$experimentProviderText = @'
$RiseExperimentProviders = @{
    Now = { ([datetime] '2026-12-25T10:00:00Z').AddSeconds([int] $Record.Offset) }
    Sleep = {
        param($Seconds)
        $Record.Sleeps = $Record.Sleeps + [int] $Seconds
        $Record.Offset = [int] $Record.Offset + [int] $Seconds
    }
    Sc = {
        param($ScArguments)
        $Record.Calls = $Record.Calls + ('sc ' + ($ScArguments -join ' '))
        $verb = [string] $ScArguments[0]
        if ($Record.Failing -contains $verb) { throw ('sc.exe ' + $verb + ' kapot') }
        $out = @()
        $code = 0
        if ($verb -eq 'query') {
            if ([int] $Record.Pending -gt 0) {
                $Record.Pending = [int] $Record.Pending - 1
                if ([int] $Record.Pending -eq 0) { $Record.State = $Record.Target }
            }
            $number = 1
            if ($Record.State -eq 'RUNNING') { $number = 4 }
            if ($Record.State -eq 'START_PENDING') { $number = 2 }
            if ($Record.State -eq 'STOP_PENDING') { $number = 3 }
            $out = @('SERVICE_NAME: appidsvc', '        TYPE               : 20  WIN32_SHARE_PROCESS', ('        STATE              : ' + $number + '  ' + $Record.State), '                                (STOPPABLE, NOT_PAUSABLE, IGNORES_SHUTDOWN)', '        WIN32_EXIT_CODE    : 0  (0x0)')
        }
        elseif ($verb -eq 'qc') {
            $number = 3
            if ($Record.StartType -eq 'AUTO_START') { $number = 2 }
            if ($Record.StartType -eq 'DISABLED') { $number = 4 }
            $out = @('[SC] QueryServiceConfig SUCCESS', '', 'SERVICE_NAME: appidsvc', '        TYPE               : 20  WIN32_SHARE_PROCESS', ('        START_TYPE         : ' + $number + '   ' + $Record.StartType), '        ERROR_CONTROL      : 1   NORMAL')
        }
        elseif ($verb -eq 'start') {
            if ($Record.State -eq 'RUNNING' -or $Record.State -eq 'START_PENDING') {
                $code = 1056
                $out = @('[SC] StartService FAILED 1056:', '', 'An instance of the service is already running.')
            }
            elseif ($Record.StartType -eq 'DISABLED') {
                $code = 1058
                $out = @('[SC] StartService FAILED 1058:', '', 'The service cannot be started, either because it is disabled or because it has no enabled devices associated with it.')
            }
            elseif ($Record.DenyStart) {
                $code = 5
                $out = @('[SC] StartService FAILED 5:', '', 'Access is denied.')
            }
            else {
                $Record.State = 'START_PENDING'
                $Record.Target = 'RUNNING'
                $Record.Pending = [int] $Record.StartPolls
                $out = @('SERVICE_NAME: appidsvc', '        TYPE               : 20  WIN32_SHARE_PROCESS', '        STATE              : 2  START_PENDING')
            }
        }
        elseif ($verb -eq 'config') {
            if ($Record.DenyConfig) {
                $code = 5
                $out = @('[SC] OpenService FAILED 5:', '', 'Access is denied.')
            }
            else {
                $Record.StartType = 'DISABLED'
                $out = @('[SC] ChangeServiceConfig SUCCESS')
            }
        }
        elseif ($verb -eq 'stop') {
            if ($Record.State -eq 'STOPPED') {
                $code = 1062
                $out = @('[SC] ControlService FAILED 1062:', '', 'The service has not been started.')
            }
            elseif ($Record.DenyStop) {
                $code = 5
                $out = @('[SC] OpenService FAILED 5:', '', 'Access is denied.')
            }
            else {
                $Record.State = 'STOP_PENDING'
                $Record.Target = 'STOPPED'
                $Record.Pending = [int] $Record.StopPolls
                $out = @('SERVICE_NAME: appidsvc', '        STATE              : 3  STOP_PENDING')
            }
        }
        if ($verb -ne 'query' -and $verb -ne 'qc' -and @($Record.ScLines).Count -gt 0) { $out = @($Record.ScLines) }
        @{ Exit = $code; Lines = $out }
    }
}
'@

function New-ExperimentRecord {
    return @{
        Calls = @(); Failing = @(); Offset = 0; Sleeps = @()
        State = 'STOPPED'; Target = 'STOPPED'; Pending = 0; StartType = 'DEMAND_START'
        StartPolls = 2; StopPolls = 2; DenyStart = $false; DenyConfig = $false; DenyStop = $false
        ScLines = @()
    }
}

function New-ExperimentProvider {
    $block = [scriptblock]::Create($experimentProviderText + "`n`$RiseExperimentProviders")
    return (& $block)
}

# Alle aanroepen van sc.exe van alle proeven, voor de controle dat het script alleen de dienst Application Identity raakt.
$script:AllCalls = [System.Collections.Generic.List[string]]::new()

# Draait Run-AppIdExperiment.ps1 met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het Record van de bronnen.
function Invoke-Experiment {
    param([string] $Name, [hashtable] $RecordInit = @{}, [object] $WaitSeconds = $null)
    $Record = New-ExperimentRecord
    foreach ($key in $RecordInit.Keys) { $Record[$key] = $RecordInit[$key] }
    $RiseExperimentName = $Name
    $RiseExperimentProviders = New-ExperimentProvider
    if ($null -ne $WaitSeconds) { $RiseExperimentWaitSeconds = $WaitSeconds }
    $output = @(& $experimentScript)
    foreach ($call in @($Record.Calls)) { $script:AllCalls.Add([string] $call) }
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-EXPERIMENT (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1: alleen ASCII, LF, geen regel met @ of -, geen constructie die Constrained Language Mode blokkeert, en het raakt alleen de dienst Application Identity (starten, het starttype, stoppen) en nooit het beleid' -Action {
    $name = Split-Path -Leaf $experimentScript
    $bytes = [IO.File]::ReadAllBytes($experimentScript)
    Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
    Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
    Assert-Equal 0 @(Get-Content -LiteralPath $experimentScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($experimentScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
    $allowedTypes = @('regex', 'string', 'string[]', 'int', 'datetime', 'hashtable')
    $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
    foreach ($type in @($types | Select-Object -Unique)) {
        Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "$name gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
    }
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
    foreach ($call in @($calls | Select-Object -Unique)) {
        Assert-True ($call -match '^(regex|string)::') "$name roept alleen statische methoden van [regex] en [string] aan: $call"
    }
    $source = (@(Get-Content -LiteralPath $experimentScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(|ToXml\(') "$name gebruikt geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject], [array] of ToXml()"
    Assert-True ((@(Get-Content -LiteralPath $experimentScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
    Assert-True ($source -notmatch 'Set-AppLocker|Set-ItemProperty|New-ItemProperty|Remove-|Unregister-|Register-|Out-File|Add-Content|Set-Content|Set-Service|Stop-Service|Start-Service|Restart-Service|Set-NetFirewall|gpupdate|CiTool|auditpol|wevtutil|schtasks|reg\.exe|netsh|Invoke-Expression|Start-Process|Invoke-WebRequest|Invoke-RestMethod|DownloadString') "$name verandert niets behalve via sc.exe op de dienst: geen beleid, register, taak, firewall of logboek, en haalt niets op"
    # Elke aanroep van sc.exe noemt een werkwoord uit de lijst en de dienst appidsvc (nooit het stuurprogramma appid of een andere dienst).
    $invocations = @([regex]::Matches($source, "Invoke-Sc -Arguments @\(([^)]*)\)") | ForEach-Object { $_.Groups[1].Value })
    Assert-True ($invocations.Count -ge 5) "het script roept sc.exe aan voor query, qc, start, config en stop ($($invocations.Count) aanroepen)"
    $verbs = @()
    foreach ($arguments in $invocations) {
        $parts = @($arguments -split ',' | ForEach-Object { $_.Trim().Trim("'") })
        Assert-True ($parts[0] -in 'query', 'qc', 'start', 'config', 'stop') "het werkwoord van sc.exe: $($parts[0])"
        Assert-Equal 'appidsvc' $parts[1] "sc.exe $($parts[0]) noemt alleen de dienst appidsvc"
        $verbs += $parts[0]
    }
    Assert-Equal 'config,qc,query,start,stop' (@($verbs | Select-Object -Unique | Sort-Object) -join ',') 'precies deze vijf werkwoorden'
    $config = @($invocations | Where-Object { $_ -match "'config'" })
    Assert-True ($config.Count -eq 1 -and $config[0] -match "'start=', 'disabled'") 'sc config zet alleen het starttype op disabled (start= disabled)'
    Assert-True ($source.Length -lt 12000) "de scripttekst zonder commentaar blijft klein ($($source.Length) tekens)"
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1 appid-prestart: de dienst starten, wachten tot RUNNING, en de tijden, de afsluitcode en de uitvoer van sc.exe vastleggen' -Action {
    $run = Invoke-Experiment -Name 'appid-prestart'
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.name -eq 'appid-prestart' -and $run.Json.startExit -eq 0 -and $run.Json.reached -eq $true -and $run.Json.seconds -eq 1 -and $run.Json.before -eq 'STOPPED' -and $run.Json.state -eq 'RUNNING') "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'EXPERIMENT begin appid-prestart',
            'TIJD begin=2026-12-25T10:00:00Z',
            'VOOR toestand=STOPPED starttype=DEMAND_START',
            'SC start exit=0 uitvoer=SERVICE_NAME: appidsvc / TYPE : 20 WIN32_SHARE_PROCESS / STATE : 2 START_PENDING',
            'WACHT bereikt=true seconden=1 toestand=RUNNING',
            'TIJD einde=2026-12-25T10:00:01Z')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-Equal 'sc query appidsvc|sc qc appidsvc|sc start appidsvc|sc query appidsvc|sc query appidsvc' (@($run.Record.Calls) -join '|') 'eerst de toestand en het starttype lezen, dan starten, dan de toestand pollen (nooit config of stop)'
    Assert-Equal '1' (@($run.Record.Sleeps) -join ',') 'een seconde wachten tussen twee metingen'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"
    Assert-True (@($run.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
    Assert-Equal 'RISE-EXPERIMENT' ($run.Last -split ' ')[0] 'de resultaatregel is de laatste regel'

    # De dienst draait al (de injectie verandert niets): sc start geeft 1056, de toestand blijft RUNNING en er is geen wachttijd.
    $already = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING'; StartType = 'AUTO_START' }
    Assert-True ($already.Json.startExit -eq 1056 -and $already.Json.before -eq 'RUNNING' -and $already.Json.reached -eq $true -and $already.Json.seconds -eq 0 -and $already.Json.state -eq 'RUNNING') "al RUNNING: afsluitcode 1056, geen wachttijd`n$($already.Last)"
    Assert-True ($already.Text.Contains('VOOR toestand=RUNNING starttype=AUTO_START') -and $already.Text.Contains('SC start exit=1056 uitvoer=[SC] StartService FAILED 1056: / An instance of the service is already running.')) 'en de uitvoer van sc.exe staat erbij'
    Assert-Equal 0 @($already.Record.Sleeps).Count 'zonder te slapen'

    # Toegang geweigerd (5): de dienst start niet, de pipeline wacht de hele wachttijd (60 seconden) en meldt dat hij niet RUNNING werd.
    $denied = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ DenyStart = $true }
    Assert-True ($denied.Json.startExit -eq 5 -and $denied.Json.reached -eq $false -and $denied.Json.seconds -eq 60 -and $denied.Json.state -eq 'STOPPED') "toegang geweigerd: niet bereikt na 60 seconden`n$($denied.Last)"
    Assert-Equal 60 @($denied.Record.Sleeps).Count 'met een seconde tussen de metingen'
    # De dienst blijft in START_PENDING hangen.
    $stuck = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ StartPolls = 100000 } -WaitSeconds 5
    Assert-True ($stuck.Json.startExit -eq 0 -and $stuck.Json.reached -eq $false -and $stuck.Json.seconds -eq 5 -and $stuck.Json.state -eq 'START_PENDING') "blijft START_PENDING: niet bereikt na de ingestelde 5 seconden`n$($stuck.Last)"
    # Een dienst die disabled is: sc start geeft 1058.
    $disabled = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ StartType = 'DISABLED' } -WaitSeconds 3
    Assert-True ($disabled.Json.startExit -eq 1058 -and $disabled.Json.reached -eq $false -and $disabled.Json.before -eq 'STOPPED') 'een dienst die disabled is geeft 1058 en wordt niet gestart'
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1: elke bron die faalt breekt niets af en geeft afsluitcode -1 met de reden, de toestand ONBEKEND of een gewone melding; een onbekende naam raakt de dienst niet' -Action {
    $startFails = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ Failing = @('start') } -WaitSeconds 4
    Assert-True ($startFails.Json.ok -and $startFails.Json.startExit -eq -1 -and $startFails.Json.reached -eq $false) "sc start gooit: afsluitcode -1 en de resultaatregel blijft geldig`n$($startFails.Last)"
    Assert-True ($startFails.Text.Contains('SC start exit=-1 uitvoer=sc.exe start kapot')) 'met de reden als uitvoer'
    $queryFails = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ Failing = @('query', 'qc') } -WaitSeconds 3
    Assert-True ($queryFails.Json.ok -and $queryFails.Json.before -eq 'ONBEKEND' -and $queryFails.Json.state -eq 'ONBEKEND' -and $queryFails.Json.reached -eq $false) 'sc query gooit: de toestand is ONBEKEND, niet geraden'
    Assert-True ($queryFails.Text.Contains('VOOR toestand=ONBEKEND starttype=ONBEKEND')) 'ook het starttype'
    $configFails = Invoke-Experiment -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING'; Failing = @('config', 'stop') } -WaitSeconds 3
    Assert-True ($configFails.Json.ok -and $configFails.Json.configExit -eq -1 -and $configFails.Json.stopExit -eq -1 -and $configFails.Json.stopped -eq $false -and $configFails.Json.state -eq 'RUNNING' -and $configFails.Json.startType -eq 'DEMAND_START') "sc config en stop gooien: niets veranderd, de resultaatregel blijft geldig`n$($configFails.Last)"

    $unknown = Invoke-Experiment -Name 'appid-anders'
    Assert-True ($unknown.Text.Contains('EXPERIMENT onbekende naam: appid-anders') -and $unknown.Json.ok -and $unknown.Json.name -eq 'unknown') 'een onbekende naam geeft een regel en een resultaatregel met name unknown'
    Assert-Equal 0 @($unknown.Record.Calls).Count 'en raakt sc.exe niet'
    $missing = & {
        $Record = New-ExperimentRecord
        $RiseExperimentProviders = New-ExperimentProvider
        @(& $experimentScript) -join "`n"
    }
    Assert-True ($missing.Contains('EXPERIMENT begin appid-prestart')) 'zonder voorvoegsel is de naam appid-prestart (de pipeline zet het voorvoegsel altijd)'
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1 appid-disabled: het starttype op disabled zetten en de dienst stoppen, wachten tot STOPPED, het starttype teruglezen en alles vastleggen' -Action {
    $run = Invoke-Experiment -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING' }
    Assert-True ($null -ne $run.Json -and $run.Json.ok -and $run.Json.name -eq 'appid-disabled' -and $run.Json.configExit -eq 0 -and $run.Json.stopExit -eq 0 -and $run.Json.stopped -eq $true -and $run.Json.seconds -eq 1 -and $run.Json.before -eq 'RUNNING' -and $run.Json.state -eq 'STOPPED' -and $run.Json.startType -eq 'DISABLED') "de resultaatregel`n$($run.Last)"
    foreach ($needle in @(
            'EXPERIMENT begin appid-disabled',
            'VOOR toestand=RUNNING starttype=DEMAND_START',
            'SC config exit=0 uitvoer=[SC] ChangeServiceConfig SUCCESS',
            'SC stop exit=0 uitvoer=SERVICE_NAME: appidsvc / STATE : 3 STOP_PENDING',
            'WACHT gestopt=true seconden=1 toestand=STOPPED',
            'NA starttype=DISABLED')) {
        Assert-True ($run.Text.Contains($needle)) "in de uitvoer: $needle`n$($run.Text)"
    }
    Assert-Equal 'sc query appidsvc|sc qc appidsvc|sc config appidsvc start= disabled|sc stop appidsvc|sc query appidsvc|sc query appidsvc|sc qc appidsvc' (@($run.Record.Calls) -join '|') 'eerst lezen, dan config, dan stop, dan de toestand pollen en het starttype teruglezen (nooit start)'
    Assert-True ($run.Chars -lt 3700) "de uitvoer past in een Run Command ($($run.Chars) tekens)"

    # Toegang geweigerd voor beide: niets verandert; het starttype blijft DEMAND_START en de dienst RUNNING.
    $denied = Invoke-Experiment -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING'; DenyConfig = $true; DenyStop = $true }
    Assert-True ($denied.Json.configExit -eq 5 -and $denied.Json.stopExit -eq 5 -and $denied.Json.stopped -eq $false -and $denied.Json.seconds -eq 30 -and $denied.Json.state -eq 'RUNNING' -and $denied.Json.startType -eq 'DEMAND_START') "toegang geweigerd: niets veranderd, 30 seconden gewacht`n$($denied.Last)"
    # Alleen het stoppen mislukt: het starttype is wel disabled, de dienst draait nog (na een herstart start hij niet meer).
    $partial = Invoke-Experiment -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING'; DenyStop = $true } -WaitSeconds 4
    Assert-True ($partial.Json.configExit -eq 0 -and $partial.Json.stopExit -eq 5 -and $partial.Json.stopped -eq $false -and $partial.Json.startType -eq 'DISABLED' -and $partial.Json.state -eq 'RUNNING' -and $partial.Json.seconds -eq 4) "alleen het starttype is veranderd`n$($partial.Last)"
    # De dienst draaide niet: sc stop geeft 1062, de dienst is al STOPPED en het starttype is wel veranderd.
    $stopped = Invoke-Experiment -Name 'appid-disabled'
    Assert-True ($stopped.Json.stopExit -eq 1062 -and $stopped.Json.stopped -eq $true -and $stopped.Json.seconds -eq 0 -and $stopped.Json.startType -eq 'DISABLED' -and $stopped.Json.before -eq 'STOPPED') "de dienst draaide niet: afsluitcode 1062, al gestopt`n$($stopped.Last)"
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1: wat een GUID, een profielmap of een e-mailadres lijkt in de uitvoer van sc.exe wordt gemaskeerd, en te lange uitvoer wordt ingekort zodat alles in een Run Command past' -Action {
    $lines = @("SERVICE_NAME: appidsvc $guid", ("        DISPLAY $usersRoot" + 'student1\bestand.txt'), "        MELDING $mail", '', '        VIERDE', '        VIJFDE REGEL DIE WEGVALT')
    $run = Invoke-Experiment -Name 'appid-prestart' -RecordInit @{ ScLines = $lines }
    Assert-True ($run.Text.Contains('<id>') -and -not $run.Text.Contains($guid)) 'een GUID is gemaskeerd'
    Assert-True ($run.Text.Contains($usersRoot + '<user>') -and -not $run.Text.Contains('student1')) 'een profielmap is gemaskeerd'
    Assert-True ($run.Text.Contains('<upn>') -and -not $run.Text.Contains($mail)) 'een e-mailadres is gemaskeerd'
    Assert-True ($run.Text -notmatch 'VIJFDE') 'hoogstens vier regels van sc.exe staan op een regel'
    $long = @(1..10 | ForEach-Object { 'LANGE REGEL ' + $_ + ' ' + ('x' * 600) })
    $big = Invoke-Experiment -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING'; ScLines = $long; DenyStop = $true } -WaitSeconds 2
    Assert-True ($big.Chars -lt 3700 -and $big.Json.ok) "ook met lange uitvoer past alles in een Run Command ($($big.Chars) tekens)"
    foreach ($line in @($big.Output)) { Assert-True (([string] $line).Length -le 320) "een regel is hoogstens 300 tekens ($(([string] $line).Length))" }
    Assert-True (@($big.Output | Where-Object { ([string] $_) -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) 'alleen ASCII'
}

Invoke-ImageTest -Name 'Run-AppIdExperiment.ps1: alle aanroepen van sc.exe van alle proeven noemen alleen query, qc, start, config of stop voor de dienst appidsvc (met start= disabled voor config)' -Action {
    Assert-True ($script:AllCalls.Count -ge 20) "er zijn aanroepen opgenomen ($($script:AllCalls.Count))"
    foreach ($call in @($script:AllCalls | Select-Object -Unique)) {
        Assert-True ($call -match '^sc (query|qc|start|stop) appidsvc$' -or $call -ceq 'sc config appidsvc start= disabled') "aanroep van sc.exe: $call"
    }
}

if ($null -ne $windowsPowerShell) {
    # Een waarde als letterlijke tekst voor het kindproces (zo draait alles ook in Constrained Language Mode): hashtables, lijsten, tekst, getallen en true of false.
    function ConvertTo-Literal {
        param($Value)
        if ($null -eq $Value) { return '$null' }
        if ($Value -is [hashtable]) { return ('@{ ' + ((@($Value.Keys | ForEach-Object { "'" + ([string] $_).Replace("'", "''") + "' = " + (ConvertTo-Literal -Value $Value[$_]) })) -join '; ') + ' }') }
        if ($Value -is [array]) { return ('@(' + ((@($Value | ForEach-Object { ConvertTo-Literal -Value $_ })) -join ', ') + ')') }
        if ($Value -is [bool]) { return $(if ($Value) { '$true' } else { '$false' }) }
        if ($Value -is [int] -or $Value -is [long]) { return [string] $Value }
        return ("'" + ([string] $Value).Replace("'", "''") + "'")
    }

    # Een kindproces met ALTIJD de nepbronnen: er is geen variant zonder (zie de toelichting bovenaan).
    function Invoke-ExperimentChild {
        param([string] $Work, [string] $Name, [hashtable] $RecordInit, [bool] $Clm)
        $record = New-ExperimentRecord
        foreach ($key in $RecordInit.Keys) { $record[$key] = $RecordInit[$key] }
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseExperimentName = ''' + $Name + '''')
        $driver.Add('$Record = ' + (ConvertTo-Literal -Value $record))
        $driver.Add($experimentProviderText)
        $driver.Add('if (-not $RiseExperimentProviders.ContainsKey(''Sc'')) { throw ''geen nepbron voor sc.exe'' }')
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $experimentScript + '''')
        $file = Join-Path $Work ('driver-' + $Name + '-' + [int] $Clm + '.ps1')
        [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $file + '"'
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }

    Invoke-ImageTest -Name 'Constrained Language Mode: beide experimenten draaien met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geven dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            $cases = @(
                @{ Name = 'appid-prestart'; Init = @{ } }
                @{ Name = 'appid-prestart'; Init = @{ DenyStart = $true } }
                @{ Name = 'appid-disabled'; Init = @{ State = 'RUNNING'; Target = 'RUNNING' } }
                @{ Name = 'appid-disabled'; Init = @{ State = 'RUNNING'; Target = 'RUNNING'; DenyConfig = $true; DenyStop = $true } }
            )
            $index = 0
            foreach ($case in $cases) {
                $index++
                $full = Invoke-ExperimentChild -Work $work -Name $case.Name -RecordInit $case.Init -Clm $false
                $clm = Invoke-ExperimentChild -Work $work -Name $case.Name -RecordInit $case.Init -Clm $true
                Assert-Equal 0 $full.ExitCode "geval $index ($($case.Name)): het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "geval $index ($($case.Name)): het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|ConstrainedLanguage') "geval $index : geen blokkade van Constrained Language Mode in de uitvoer"
                Assert-True ($clm.Stdout -match "(?m)^EXPERIMENT begin $($case.Name)\r?$" -and $clm.Stdout -match "(?m)^RISE-EXPERIMENT \{""ok"":true,""name"":""$($case.Name)""") "geval $index : de uitvoer gaat door tot de resultaatregel`n$($clm.Stdout)"
                Assert-Equal $full.Stdout $clm.Stdout "geval $index : dezelfde uitvoer als in FullLanguage"
            }
            $first = Invoke-ExperimentChild -Work $work -Name 'appid-prestart' -RecordInit @{} -Clm $true
            Assert-True ($first.Stdout -match '"startExit":0,"reached":true,"seconds":1,"before":"STOPPED","state":"RUNNING"') 'in Constrained Language Mode start de nepdienst en wacht het script tot RUNNING'
            $second = Invoke-ExperimentChild -Work $work -Name 'appid-disabled' -RecordInit @{ State = 'RUNNING'; Target = 'RUNNING' } -Clm $true
            Assert-True ($second.Stdout -match '"configExit":0,"stopExit":0,"stopped":true,"seconds":1,"before":"RUNNING","state":"STOPPED","startType":"DISABLED"') 'en zet de nepdienst op disabled en stopt hem'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proeven in Windows PowerShell 5.1 en Constrained Language Mode zijn niet gedraaid.' | Out-Host
}

Write-TestSummary
