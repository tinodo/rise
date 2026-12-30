Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1 en (via Test-SettingsHosts.ps1) in PowerShell 7.
# Het past nooit een firewall toe: alleen plannen, en de stappen via een nepbackend.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
$module = Get-Module -Name RisePolicy
$firewallDirectory = Join-Path (Get-ImageRoot) 'policy\firewall'

function Write-RuleFile {
    param([string] $Directory, [string] $Name, [string] $Json)
    [System.IO.File]::WriteAllText((Join-Path $Directory $Name), $Json, (New-Object System.Text.UTF8Encoding($false)))
}

function New-RuleDocument {
    param([string[]] $Rules)
    return '{ "schemaVersion": 1, "rules": [ ' + ($Rules -join ', ') + ' ] }'
}

function New-Resolver {
    param([hashtable] $Map, $Calls)
    return {
        param($HostName)
        $Calls.Add($HostName)
        if (-not $Map.ContainsKey($HostName)) { return }
        if ($Map[$HostName] -ceq 'THROW') { throw 'DNS-fout voor de test' }
        return $Map[$HostName]
    }.GetNewClosure()
}

function Get-StepsOf {
    param($Plan, [string] $Operation)
    return @($Plan | Where-Object { $_.Operation -ceq $Operation })
}

function Join-Values {
    param($Values)
    return (@($Values) -join ',')
}

# Laadt een regel met dit adres uit een bestand in de map en geeft 'ok', of de foutmelding.
function Get-AddressOutcome {
    param([string] $Directory, [string] $Address, [string] $File = 'app.json')
    Get-ChildItem -LiteralPath $Directory -Filter '*.json' | Remove-Item -Force
    $json = '{ "name": "rise-app-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remoteAddresses": ["' + $Address + '"], "remotePorts": [80], "program": "C:\\Program Files\\App\\app.exe" }'
    Write-RuleFile $Directory $File (New-RuleDocument @($json))
    try {
        $null = @(Get-RiseFirewallRules -Directory $Directory)
        return 'ok'
    }
    catch { return $_.Exception.Message }
}

$testRules = @(
    [pscustomobject]@{
        name = 'rise-b-hosts'; description = 'host en programma'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'
        hosts = @('b.example.nl', 'a.example.nl'); remoteAddresses = @('203.0.113.0/24'); remotePorts = @(443, 80)
        program = 'C:\Program Files\App\app.exe'
    },
    [pscustomobject]@{
        name = 'rise-a-service'; action = 'Allow'; direction = 'Outbound'; protocol = 'UDP'
        remoteAddresses = @('10.0.0.1'); remotePorts = @(53); service = 'Dnscache'
    }
)
$testMap = @{
    'a.example.nl' = @('192.0.2.10', '192.0.2.2', '192.0.2.10')
    'b.example.nl' = @('192.0.2.2', '2001:db8::1')
}

# ---------------------------------------------------------------------------
# Regels laden
# ---------------------------------------------------------------------------

Invoke-ImageTest -Name 'Firewallregels: laden, normaliseren en sorteren op bestandsnaam' -Action {
    $workspace = New-TestWorkspace
    try {
        Write-RuleFile $workspace 'b.json' (New-RuleDocument @(
                '{ "name": "rise-b", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "hosts": ["Exam.Example.NL"], "remotePorts": [443], "program": "C:\\Program Files\\App\\app.exe" }'))
        Write-RuleFile $workspace 'a.json' (New-RuleDocument @(
                '{ "name": "rise-a2", "description": "tweede", "action": "Allow", "direction": "Outbound", "protocol": "UDP", "remoteAddresses": ["2001:DB8:0:0::1", "10.0.0.0/8"], "remotePorts": [53, 67], "service": "Dnscache" }',
                '{ "name": "rise-a1", "action": "Allow", "direction": "Outbound", "protocol": "Any", "remoteAddresses": ["10.0.0.9"], "service": "Dhcp" }'))
        [System.IO.File]::WriteAllText((Join-Path $workspace 'README.md'), 'geen json', (New-Object System.Text.UTF8Encoding($false)))
        $rules = @(Get-RiseFirewallRules -Directory $workspace)
        Assert-Equal 'rise-a2,rise-a1,rise-b' (($rules | ForEach-Object { $_.name }) -join ',') 'bestanden op naam, regels in bestandsvolgorde'
        Assert-Equal 'a.json,a.json,b.json' (($rules | ForEach-Object { $_.source }) -join ',') 'bron'
        Assert-True ($null -eq $rules[0].pack) 'buiten een packs-map is er geen pack'
        Assert-Equal '2001:db8::1,10.0.0.0/8' (Join-Values $rules[0].remoteAddresses) 'adressen genormaliseerd'
        Assert-Equal '53,67' (Join-Values $rules[0].remotePorts) 'poorten'
        Assert-True ($rules[0].remotePorts[0] -is [int]) 'poorten zijn getallen'
        Assert-Equal 'tweede' $rules[0].description 'description'
        Assert-Equal '' $rules[1].description 'zonder description is de tekst leeg'
        Assert-Equal 'exam.example.nl' (Join-Values $rules[2].hosts) 'hosts in kleine letters'
        Assert-True ($null -eq $rules[1].program -and $null -eq $rules[1].localUser -and $rules[1].service -ceq 'Dhcp') 'binding'
        Assert-Equal 0 @($rules[1].remotePorts).Count 'zonder poorten is de lijst leeg'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Firewallregels: een map packs geeft de naam van het bestand als pack; -Name kiest bestanden' -Action {
    $workspace = New-TestWorkspace
    try {
        $packs = Join-Path $workspace 'packs'
        New-Item -ItemType Directory -Path $packs | Out-Null
        Write-RuleFile $packs 'word.json' (New-RuleDocument @('{ "name": "rise-word-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "hosts": ["word.example.nl"], "remotePorts": [443], "program": "C:\\Program Files\\Office\\WINWORD.EXE" }'))
        Write-RuleFile $packs 'excel.json' (New-RuleDocument @('{ "name": "rise-excel-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "hosts": ["excel.example.nl"], "remotePorts": [443], "program": "C:\\Program Files\\Office\\EXCEL.EXE" }'))
        $all = @(Get-RiseFirewallRules -Directory $packs)
        Assert-Equal 'excel,word' (($all | ForEach-Object { $_.pack }) -join ',') 'pack = bestandsnaam'
        $one = @(Get-RiseFirewallRules -Directory $packs -Name 'WORD')
        Assert-Equal 'rise-word-1' (Join-Values ($one | ForEach-Object { $_.name })) '-Name kiest een bestand, zonder letterkast'
        $two = @(Get-RiseFirewallRules -Directory $packs -Name @('word', 'excel'))
        Assert-Equal 2 $two.Count '-Name met twee bestanden'
        Assert-Equal 0 @(Get-RiseFirewallRules -Directory $packs -Name @()).Count '-Name met een lege lijst kiest niets'
        Assert-Throws -Action { Get-RiseFirewallRules -Directory $packs -Name 'powerpoint' } -Pattern 'Geen regelbestand.*powerpoint' -Message 'onbekend bestand'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Firewallregels: dezelfde naam in twee bestanden is een fout met beide bestanden' -Action {
    $workspace = New-TestWorkspace
    try {
        $rule = '{ "name": "rise-dubbel", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remoteAddresses": ["10.0.0.1"], "service": "Dnscache" }'
        Write-RuleFile $workspace 'a.json' (New-RuleDocument @($rule))
        Write-RuleFile $workspace 'b.json' (New-RuleDocument @($rule))
        Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern 'rise-dubbel.*a\.json.*b\.json' -Message 'dubbele naam'
        Write-RuleFile $workspace 'b.json' (New-RuleDocument @($rule, $rule))
        Remove-Item -LiteralPath (Join-Path $workspace 'a.json')
        Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern 'rise-dubbel.*b\.json.*b\.json' -Message 'dubbele naam in een bestand'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Firewallregels: ongeldige regels en bestanden worden geweigerd' -Action {
    $workspace = New-TestWorkspace
    try {
        $head = '"name": "rise-x", "action": "Allow", "direction": "Outbound", "protocol": "TCP"'
        $cases = @(
            @{ n = 'naam zonder rise-'; r = '{ "name": "dns", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "service": "Dnscache" }'; p = 'begint met rise-' },
            @{ n = 'naam met hoofdletter'; r = '{ "name": "rise-A", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "service": "Dnscache" }'; p = 'begint met rise-' },
            @{ n = 'toestemming zonder binding'; r = "{ $head }"; p = 'service of een programma' },
            @{ n = 'service en programma'; r = "{ $head, `"service`": `"Dnscache`", `"program`": `"C:\\App\\a.exe`" }"; p = 'niet allebei' },
            @{ n = 'poorten bij Any'; r = '{ "name": "rise-x", "action": "Allow", "direction": "Outbound", "protocol": "Any", "remotePorts": [80], "service": "Dnscache" }'; p = 'TCP of UDP' },
            @{ n = 'poort 0'; r = "{ $head, `"remotePorts`": [0], `"service`": `"Dnscache`" }"; p = 'tussen 1 en 65535' },
            @{ n = 'poort 70000'; r = "{ $head, `"remotePorts`": [70000], `"service`": `"Dnscache`" }"; p = 'bereik' },
            @{ n = 'poort als tekst'; r = "{ $head, `"remotePorts`": [`"80`"], `"service`": `"Dnscache`" }"; p = 'geheel getal' },
            @{ n = 'poorten geen lijst'; r = "{ $head, `"remotePorts`": 80, `"service`": `"Dnscache`" }"; p = 'lijst' },
            @{ n = 'host met jokerteken'; r = "{ $head, `"hosts`": [`"*.example.nl`"], `"service`": `"Dnscache`" }"; p = 'hosts' },
            @{ n = 'host met schema'; r = "{ $head, `"hosts`": [`"https://example.nl`"], `"service`": `"Dnscache`" }"; p = 'hosts' },
            @{ n = 'adres 10.0.0.256'; r = "{ $head, `"remoteAddresses`": [`"10.0.0.256`"], `"service`": `"Dnscache`" }"; p = 'geen IP-adres' },
            @{ n = 'adres is een naam'; r = "{ $head, `"remoteAddresses`": [`"example.nl`"], `"service`": `"Dnscache`" }"; p = 'geen IP-adres' },
            @{ n = 'prefix te groot'; r = "{ $head, `"remoteAddresses`": [`"1.2.3.4/33`"], `"service`": `"Dnscache`" }"; p = 'geen IP-adres' },
            @{ n = 'adres als getal'; r = "{ $head, `"remoteAddresses`": [5], `"service`": `"Dnscache`" }"; p = 'geen IP-adres' },
            @{ n = 'programma zonder pad'; r = "{ $head, `"program`": `"app.exe`" }"; p = 'volledig pad' },
            @{ n = 'programma met jokerteken'; r = "{ $head, `"program`": `"C:\\Program Files\\*\\a.exe`" }"; p = 'jokertekens' },
            @{ n = 'programma met ..'; r = "{ $head, `"program`": `"C:\\App\\..\\a.exe`" }"; p = '\.\.' },
            @{ n = 'cmd.exe'; r = "{ $head, `"program`": `"C:\\Windows\\System32\\cmd.exe`" }"; p = 'niet toegestaan' },
            @{ n = 'svchost.exe in letterkast'; r = "{ $head, `"program`": `"C:\\Windows\\System32\\SvcHost.EXE`" }"; p = 'niet toegestaan' },
            @{ n = 'service met spatie'; r = "{ $head, `"service`": `"Mijn Service`" }"; p = 'korte naam' },
            @{ n = 'localUser bij toestemming'; r = "{ $head, `"service`": `"Dnscache`", `"localUser`": `"student`" }"; p = 'blokregel' },
            @{ n = 'onbekende eigenschap'; r = "{ $head, `"service`": `"Dnscache`", `"extra`": 1 }"; p = 'onbekende eigenschap' },
            @{ n = 'eigenschap ontbreekt'; r = '{ "name": "rise-x", "action": "Allow", "protocol": "TCP", "service": "Dnscache" }'; p = "'direction' ontbreekt" },
            @{ n = 'description te lang'; r = "{ $head, `"service`": `"Dnscache`", `"description`": `"$('x' * 201)`" }"; p = '200' },
            @{ n = 'action onbekend'; r = '{ "name": "rise-x", "action": "Permit", "direction": "Outbound", "protocol": "TCP", "service": "Dnscache" }'; p = 'Allow of Block' },
            @{ n = 'direction onbekend'; r = '{ "name": "rise-x", "action": "Allow", "direction": "Both", "protocol": "TCP", "service": "Dnscache" }'; p = 'Outbound of Inbound' },
            @{ n = 'protocol onbekend'; r = '{ "name": "rise-x", "action": "Allow", "direction": "Outbound", "protocol": "ICMP", "service": "Dnscache" }'; p = 'TCP, UDP of Any' },
            @{ n = 'meer dan 50 hosts'; r = ("{ $head, `"service`": `"Dnscache`", `"hosts`": [" + ((1..51 | ForEach-Object { "`"h$_.example.nl`"" }) -join ',') + '] }'); p = 'meer dan 50' },
            @{ n = 'regel is geen object'; r = '5'; p = 'onbekende eigenschap|regel|rise-|ontbreekt' }
        )
        foreach ($case in $cases) {
            Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
            Write-RuleFile $workspace 'x.json' (New-RuleDocument @($case.r))
            Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern $case.p -Message $case.n
        }

        $fileCases = @(
            @{ n = 'ongeldige JSON'; j = '{ "schemaVersion": 1, '; p = 'Ongeldige JSON' },
            @{ n = 'schemaVersion 2'; j = '{ "schemaVersion": 2, "rules": [] }'; p = 'schemaVersion' },
            @{ n = 'rules ontbreekt'; j = '{ "schemaVersion": 1 }'; p = "'rules' ontbreekt" },
            @{ n = 'rules is geen lijst'; j = '{ "schemaVersion": 1, "rules": {} }'; p = 'lijst' },
            @{ n = 'onbekende eigenschap bovenin'; j = '{ "schemaVersion": 1, "rules": [], "extra": 1 }'; p = 'onbekende eigenschap' },
            @{ n = 'meer dan 500 regels'; j = ('{ "schemaVersion": 1, "rules": [' + ((1..501 | ForEach-Object { '{}' }) -join ',') + '] }'); p = '500' }
        )
        foreach ($case in $fileCases) {
            Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
            Write-RuleFile $workspace 'x.json' $case.j
            Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern $case.p -Message $case.n
        }
        Assert-Throws -Action { Get-RiseFirewallRules -Directory (Join-Path $workspace 'bestaat-niet') } -Pattern 'niet gevonden' -Message 'map bestaat niet'
        Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
        Assert-Equal 0 @(Get-RiseFirewallRules -Directory $workspace).Count 'lege map'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Firewallregels: een toestemming voor SYSTEM (localUser) is alleen voor base.json, met alleen die SDDL en zonder service of programma' -Action {
    $workspace = New-TestWorkspace
    try {
        $system = 'D:(A;;CC;;;S-1-5-18)'
        $head = '"name": "rise-sys", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remoteAddresses": ["168.63.129.16"], "remotePorts": [80]'
        $other = '"name": "rise-sys", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remoteAddresses": ["203.0.113.9"], "remotePorts": [80]'
        Write-RuleFile $workspace 'base.json' (New-RuleDocument @("{ $head, `"localUser`": `"$system`" }"))
        $rules = @(Get-RiseFirewallRules -Directory $workspace)
        Assert-Equal 1 $rules.Count 'een toestemming voor SYSTEM in base.json'
        Assert-Equal $system $rules[0].localUser 'de SDDL van SYSTEM'
        Assert-True ($null -eq $rules[0].service -and $null -eq $rules[0].program) 'geen service en geen programma'

        $plan = @(Get-RiseFirewallPlan -Rules $rules)
        $create = (Get-StepsOf $plan 'CreateRule')[0]
        Assert-Equal $system $create.LocalUser 'het plan geeft de SDDL door'
        Assert-True ($null -eq $create.Service -and $null -eq $create.Program) 'het plan heeft geen service en geen programma'
        $text = @(Invoke-RiseFirewallPlan -Plan $plan)
        Assert-True ($text[1].EndsWith('voor SYSTEM')) 'de tekst van het plan noemt SYSTEM'

        $cases = @(
            @{ n = 'een ander bestand dan base.json'; f = 'app.json'; r = "{ $other, `"localUser`": `"$system`" }"; p = 'alleen voor base\.json' },
            @{ n = 'base.json in een map packs telt niet'; f = 'packs\base.json'; r = "{ $other, `"localUser`": `"$system`" }"; p = 'alleen voor base\.json' },
            @{ n = 'een andere SDDL bij een toestemming'; f = 'base.json'; r = "{ $other, `"localUser`": `"D:(A;;CC;;;WD)`" }"; p = 'alleen de SDDL van SYSTEM.*blokregel' },
            @{ n = 'dezelfde SDDL in kleine letters'; f = 'base.json'; r = "{ $other, `"localUser`": `"d:(a;;cc;;;s-1-5-18)`" }"; p = 'alleen de SDDL van SYSTEM' },
            @{ n = 'SYSTEM en een service'; f = 'base.json'; r = "{ $other, `"service`": `"Dnscache`", `"localUser`": `"$system`" }"; p = 'noemt geen service en geen programma' },
            @{ n = 'SYSTEM en een programma'; f = 'base.json'; r = "{ $other, `"program`": `"C:\\App\\a.exe`", `"localUser`": `"$system`" }"; p = 'noemt geen service en geen programma' }
        )
        foreach ($case in $cases) {
            Get-ChildItem -LiteralPath $workspace -Recurse -Filter '*.json' | Remove-Item -Force
            $directory = $workspace
            $file = $case.f
            if ($file -like 'packs\*') {
                $directory = Join-Path $workspace 'packs'
                New-Item -ItemType Directory -Path $directory -Force | Out-Null
                $file = $file.Substring(6)
            }
            Write-RuleFile $directory $file (New-RuleDocument @($case.r))
            Assert-Throws -Action { Get-RiseFirewallRules -Directory $directory } -Pattern $case.p -Message $case.n
        }

        # Een blokregel mag een vrije SDDL houden, ook buiten base.json (voor een blokregel voor studenten).
        Get-ChildItem -LiteralPath $workspace -Recurse -Filter '*.json' | Remove-Item -Force
        $block = '{ "name": "rise-blok", "action": "Block", "direction": "Outbound", "protocol": "TCP", "program": "C:\\App\\a.exe", "localUser": "D:(A;;CC;;;S-1-5-32-545)" }'
        Write-RuleFile $workspace 'app.json' (New-RuleDocument @($block))
        Assert-Equal 'D:(A;;CC;;;S-1-5-32-545)' (@(Get-RiseFirewallRules -Directory $workspace))[0].localUser 'een blokregel met een gebruiker'
    }
    finally { Remove-TestWorkspace -Path $workspace }

    # Het plan controleert dezelfde regels nog een keer, ook als ze niet via het bestand kwamen.
    $make = {
        param($Source, $Pack, $LocalUser)
        [pscustomobject]@{ name = 'rise-sys'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('203.0.113.9'); remotePorts = @(80); localUser = $LocalUser; source = $Source; pack = $Pack }
    }
    Assert-Equal 1 @(Get-StepsOf @(Get-RiseFirewallPlan -Rules @(& $make 'base.json' $null 'D:(A;;CC;;;S-1-5-18)')) 'CreateRule').Count 'base.json mag het'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make $null $null 'D:(A;;CC;;;S-1-5-18)') } -Pattern 'regel 1 \(rise-sys\).*alleen voor base\.json' -Message 'zonder bron (Edge)'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make 'word.json' 'word' 'D:(A;;CC;;;S-1-5-18)') } -Pattern 'alleen voor base\.json' -Message 'een pakket'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make 'base.json' 'base' 'D:(A;;CC;;;S-1-5-18)') } -Pattern 'alleen voor base\.json' -Message 'base.json in een map packs'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make 'base.json' $null 'D:(A;;CC;;;WD)') } -Pattern 'alleen de SDDL van SYSTEM' -Message 'een andere SDDL in het plan'

    # De stap zelf wordt ook gecontroleerd: een toestemming voor iemand anders dan SYSTEM komt de backend niet in.
    $step = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-sys'; DisplayName = 'rise-sys'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'TCP'; RemoteAddress = @('203.0.113.9'); RemotePort = @('80'); Service = $null; Program = $null; LocalUser = 'D:(A;;CC;;;WD)'; Profile = 'Any'; Enabled = 'True'
    }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($step) } -Pattern 'alleen de SDDL van SYSTEM' -Message 'een toestemming voor iedereen als stap'
    $step.LocalUser = 'D:(A;;CC;;;S-1-5-18)'
    $step.Service = 'Dnscache'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($step) } -Pattern 'noemt geen service en geen programma' -Message 'SYSTEM en een service als stap'
    $step.Service = $null
    Assert-Equal 1 @(Invoke-RiseFirewallPlan -Plan @($step)).Count 'de stap voor SYSTEM is geldig'
}

# ---------------------------------------------------------------------------
# Het plan
# ---------------------------------------------------------------------------

Invoke-ImageTest -Name 'Plan: eerst de eigen regels, dan de trefwoorden en de regels, de vreemde regels weg, en als laatste de profielen op Block' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
    Assert-Equal 9 $plan.Count 'een verwijderstap, twee trefwoorden, twee regels, een verwijderstap en drie profielen'
    Assert-Equal 'RemoveRiseRules,CreateKeyword,CreateKeyword,CreateRule,CreateRule,RemoveForeignRules,SetProfile,SetProfile,SetProfile' (($plan | ForEach-Object { $_.Operation }) -join ',') 'volgorde van de stappen: standaard dicht komt als laatste'
    Assert-Equal 'rise-*' $plan[0].Name 'eigen regels worden opnieuw gemaakt'
    Assert-Equal 'a.example.nl,b.example.nl' (($plan[1..2] | ForEach-Object { $_.Keyword }) -join ',') 'trefwoorden op hostnaam'
    Assert-Equal 'rise-a-service,rise-b-hosts' (($plan[3..4] | ForEach-Object { $_.Name }) -join ',') 'regels op naam, ongeacht de volgorde van de invoer'
    Assert-Equal 'rise-*' $plan[5].Except 'alleen regels met rise- blijven'
    Assert-Equal '*' $plan[5].Name 'alle regels'
    Assert-Equal 'Domain,Private,Public' (($plan[6..8] | ForEach-Object { $_.Name }) -join ',') 'alle drie de profielen'
    foreach ($step in $plan[6..8]) {
        Assert-Equal 'Block' $step.DefaultOutboundAction "uitgaand Block ($($step.Name))"
        Assert-Equal 'Block' $step.DefaultInboundAction "inkomend Block ($($step.Name))"
        Assert-Equal 'True' $step.Enabled "profiel aan ($($step.Name))"
    }
}

Invoke-ImageTest -Name 'Plan: een host wordt een trefwoord met AutoResolve; de regel krijgt alleen de vaste adressen en de ID''s van de trefwoorden' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
    $byName = @{}
    foreach ($step in (Get-StepsOf $plan 'CreateRule')) { $byName[$step.Name] = $step }
    $hosts = $byName['rise-b-hosts']
    Assert-Equal '203.0.113.0/24' (Join-Values $hosts.RemoteAddress) 'alleen het vaste adres: de adressen van de hosts zet Windows zelf in via het trefwoord'
    Assert-Equal '80,443' (Join-Values $hosts.RemotePort) 'poorten op getal'
    Assert-Equal 'a.example.nl,b.example.nl' (Join-Values $hosts.Hosts) 'hosts gesorteerd'
    Assert-Equal 'C:\Program Files\App\app.exe' $hosts.Program 'programma'
    Assert-True ($null -eq $hosts.Service) 'een regel met een programma heeft geen service'
    Assert-Equal 'host en programma' $hosts.Description 'description'
    Assert-Equal 'Outbound,Allow,TCP,Any,True' ((@($hosts.Direction, $hosts.Action, $hosts.Protocol, $hosts.Profile, $hosts.Enabled)) -join ',') 'richting, actie, protocol, profiel'
    $service = $byName['rise-a-service']
    Assert-Equal 'Dnscache' $service.Service 'service'
    Assert-True ($null -eq $service.Program) 'een regel met een service heeft geen programma'
    Assert-Equal '10.0.0.1' (Join-Values $service.RemoteAddress) 'letterlijk adres'
    Assert-Equal 0 @($service.RemoteKeywordId).Count 'een regel zonder hosts heeft geen trefwoorden'
    Assert-Equal 'a.example.nl,b.example.nl' (($calls | Sort-Object) -join ',') 'elke host wordt een keer opgevraagd (controle vooraf)'
    Assert-Equal 2 $calls.Count 'de resolver wordt niet vaker aangeroepen'

    $keywords = @(Get-StepsOf $plan 'CreateKeyword')
    Assert-Equal 2 $keywords.Count 'een trefwoord per host'
    foreach ($keyword in $keywords) {
        Assert-Equal $keyword.Keyword $keyword.Name 'Name is de hostnaam'
        Assert-Equal 'True' $keyword.AutoResolve 'AutoResolve aan'
        Assert-Equal $false $keyword.Strict 'een regel van een pakket of Edge is niet strikt'
        Assert-True ($keyword.Id -cmatch '^\{[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}\}$') "het ID is een GUID tussen accolades in hoofdletters ($($keyword.Keyword))"
        Assert-Equal (Get-RiseKeywordId -HostName $keyword.Keyword) $keyword.Id 'het ID volgt uit de hostnaam'
    }
    Assert-Equal ((@($keywords | ForEach-Object { $_.Id }) | Sort-Object) -join ',') (Join-Values $hosts.RemoteKeywordId) 'de regel noemt de trefwoorden van haar hosts, op ID gesorteerd'
    Assert-True ((Get-RiseKeywordId -HostName 'A.Example.NL') -ceq (Get-RiseKeywordId -HostName 'a.example.nl')) 'hoofdletters maken niet uit'
    Assert-True ((Get-RiseKeywordId -HostName 'a.example.nl') -cne (Get-RiseKeywordId -HostName 'b.example.nl')) 'een andere host geeft een ander ID'
}

Invoke-ImageTest -Name 'Plan: dezelfde uitkomst bij een andere volgorde van de invoer en bij een andere cultuur' -Action {
    $reference = $null
    $variants = @(
        @{ rules = @($testRules[0], $testRules[1]); culture = 'en-US' },
        @{ rules = @($testRules[1], $testRules[0]); culture = 'tr-TR' },
        @{ rules = @($testRules[1], $testRules[0]); culture = 'nl-NL' }
    )
    $original = [System.Threading.Thread]::CurrentThread.CurrentCulture
    try {
        foreach ($variant in $variants) {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($variant.culture)
            $calls = New-Object System.Collections.Generic.List[string]
            $plan = @(Get-RiseFirewallPlan -Rules $variant.rules -Resolver (New-Resolver -Map $testMap -Calls $calls))
            $json = $plan | ConvertTo-Json -Depth 5 -Compress
            if ($null -eq $reference) { $reference = $json }
            Assert-Equal $reference $json "plan bij cultuur $($variant.culture)"
        }
    }
    finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $original }
}

Invoke-ImageTest -Name 'Plan: zonder regels blijven de profielen en de verwijderstappen; ongeldige regels geven een fout' -Action {
    $plan = @(Get-RiseFirewallPlan -Rules @())
    Assert-Equal 'RemoveRiseRules,RemoveForeignRules,SetProfile,SetProfile,SetProfile' (($plan | ForEach-Object { $_.Operation }) -join ',') 'alleen de vaste stappen'
    $dup = @($testRules[1], $testRules[1])
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $dup } -Pattern 'twee keer' -Message 'dubbele naam'
    $bad = [pscustomobject]@{ name = 'allow-all'; action = 'Allow'; direction = 'Outbound'; protocol = 'Any'; service = 'Dnscache' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($bad) } -Pattern 'rise-' -Message 'naam zonder rise-'
    $open = [pscustomobject]@{ name = 'rise-open'; action = 'Allow'; direction = 'Outbound'; protocol = 'Any' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($open) } -Pattern 'service of een programma' -Message 'toestemming zonder binding'
    $hashRule = @{ name = 'rise-hash'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('192.0.2.5'); remotePorts = @(443); service = 'Dnscache' }
    $hashPlan = @(Get-RiseFirewallPlan -Rules @($hashRule))
    Assert-Equal 'rise-hash' (Get-StepsOf $hashPlan 'CreateRule')[0].Name 'een hashtable werkt als regel'
}

Invoke-ImageTest -Name 'Plan: een host zonder adres geeft een fout, of met -SkipUnresolved een waarschuwing en een overgeslagen regel' -Action {
    $rules = @(
        [pscustomobject]@{ name = 'rise-half'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('ok.example.nl', 'weg.example.nl'); service = 'CryptSvc' },
        [pscustomobject]@{ name = 'rise-none'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('fout.example.nl', 'nul.example.nl'); service = 'sppsvc' }
    )
    $map = @{ 'ok.example.nl' = @('192.0.2.1'); 'fout.example.nl' = 'THROW'; 'nul.example.nl' = @('0.0.0.0') }
    $calls = New-Object System.Collections.Generic.List[string]
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $rules -Resolver (New-Resolver -Map $map -Calls $calls) } -Pattern 'rise-half.*weg\.example\.nl' -Message 'zonder -SkipUnresolved'
    $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver (New-Resolver -Map $map -Calls $calls) -SkipUnresolved)
    Assert-Equal 'CreateKeyword,Warning,CreateRule,Warning,Warning,SkipRule' (($plan[1..6] | ForEach-Object { $_.Operation }) -join ',') 'een trefwoord voor de host die wel een adres heeft, dan waarschuwingen en overgeslagen regel'
    Assert-Equal 11 $plan.Count 'geen CreateRule voor de regel zonder adressen'
    Assert-Equal 'ok.example.nl' $plan[1].Keyword 'alleen de host met een adres krijgt een trefwoord'
    Assert-Equal 'rise-half' $plan[3].Name 'de regel met een bekende host blijft'
    Assert-Equal 0 @($plan[3].RemoteAddress).Count 'zonder vaste adressen'
    Assert-Equal $plan[1].Id (Join-Values $plan[3].RemoteKeywordId) 'alleen het trefwoord van de bekende host'
    Assert-True ($plan[2].Message -match 'weg\.example\.nl') 'waarschuwing noemt de host'
    Assert-True ($plan[4].Message -match 'DNS-fout voor de test') 'waarschuwing noemt de reden van de resolver'
    Assert-True ($plan[5].Message -match 'nul\.example\.nl') '0.0.0.0 telt als geen adres'
    Assert-Equal 'rise-none' $plan[6].Name 'de overgeslagen regel'
    $text = @(Invoke-RiseFirewallPlan -Plan $plan)
    Assert-True ($text[2].StartsWith('plan: Waarschuwing bij regel rise-half')) 'tekst van de waarschuwing'
    Assert-True ($text[6].StartsWith('plan: Sla regel rise-none over')) 'tekst van de overgeslagen regel'
}

Invoke-ImageTest -Name 'Plan: een resolver zonder resultaat of met onzin wordt niet stil genegeerd' -Action {
    $rule = [pscustomobject]@{ name = 'rise-h'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('x.example.nl'); service = 'Dnscache' }
    $calls = New-Object System.Collections.Generic.List[string]
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($rule) } -Pattern 'geen resolver' -Message 'hosts zonder resolver'
    $garbage = New-Resolver -Map @{ 'x.example.nl' = @('geen-adres') } -Calls $calls
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($rule) -Resolver $garbage } -Pattern 'geen geldig adres' -Message 'resolver met onzin'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($rule) -Resolver $garbage -SkipUnresolved } -Pattern 'geen geldig adres' -Message 'onzin blijft een fout met -SkipUnresolved'
    $empty = New-Resolver -Map @{} -Calls $calls
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($rule) -Resolver $empty } -Pattern 'geen adres' -Message 'resolver zonder adres'
    $noHosts = [pscustomobject]@{ name = 'rise-n'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('192.0.2.7'); service = 'Dnscache' }
    Assert-Equal 1 @(Get-StepsOf @(Get-RiseFirewallPlan -Rules @($noHosts)) 'CreateRule').Count 'zonder hosts is geen resolver nodig'
}

Invoke-ImageTest -Name 'Plan: -ProfileApps neemt alleen de regels van die packs mee, regels zonder pack altijd' -Action {
    $rules = @(
        [pscustomobject]@{ name = 'rise-base'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('192.0.2.1'); service = 'Dnscache' },
        [pscustomobject]@{ name = 'rise-word'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('192.0.2.2'); program = 'C:\Office\WINWORD.EXE'; pack = 'word' },
        [pscustomobject]@{ name = 'rise-excel'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('192.0.2.3'); program = 'C:\Office\EXCEL.EXE'; pack = 'excel' }
    )
    $names = { param($p) (Join-Values ((Get-StepsOf $p 'CreateRule') | ForEach-Object { $_.Name })) }
    Assert-Equal 'rise-base,rise-excel,rise-word' (& $names @(Get-RiseFirewallPlan -Rules $rules)) 'zonder -ProfileApps alles'
    Assert-Equal 'rise-base,rise-word' (& $names @(Get-RiseFirewallPlan -Rules $rules -ProfileApps @('word'))) 'alleen word'
    Assert-Equal 'rise-base,rise-excel,rise-word' (& $names @(Get-RiseFirewallPlan -Rules $rules -Packs @('word', 'excel'))) 'alias -Packs'
    Assert-Equal 'rise-base' (& $names @(Get-RiseFirewallPlan -Rules $rules -ProfileApps @())) 'een lege lijst laat alleen de basis over'
}

Invoke-ImageTest -Name 'Edge-firewallregels: exacte hosts, poort 443, het programma van Edge, in blokken van 50' -Action {
    $rules = @(Get-RiseEdgeFirewallRules -Sites @('B.example.nl', 'a.example.nl', 'a.example.nl'))
    Assert-Equal 1 $rules.Count 'een regel'
    Assert-Equal 'rise-edge-sites-1' $rules[0].name 'naam'
    Assert-Equal 'Allow,Outbound,TCP' ($rules[0].action + ',' + $rules[0].direction + ',' + $rules[0].protocol) 'toestemming uitgaand TCP'
    Assert-Equal 'a.example.nl,b.example.nl' (Join-Values $rules[0].hosts) 'hosts gesorteerd en zonder dubbelen'
    Assert-Equal '443' (Join-Values $rules[0].remotePorts) 'alleen 443'
    Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' $rules[0].program 'standaardpad van Edge'
    Assert-True ($null -eq $rules[0].service) 'gebonden aan het programma, niet aan een service'

    $many = 1..120 | ForEach-Object { 'h{0:D3}.example.nl' -f $_ }
    $chunks = @(Get-RiseEdgeFirewallRules -Sites $many)
    Assert-Equal 'rise-edge-sites-1,rise-edge-sites-2,rise-edge-sites-3' (($chunks | ForEach-Object { $_.name }) -join ',') 'drie blokken'
    Assert-Equal '50,50,20' (($chunks | ForEach-Object { @($_.hosts).Count }) -join ',') 'grootte van de blokken'
    Assert-Equal 0 @(Get-RiseEdgeFirewallRules -Sites @()).Count 'zonder sites geen regel'
    Assert-Equal 0 @(Get-RiseEdgeFirewallRules -Sites $null).Count 'null telt als geen sites'
    $custom = @(Get-RiseEdgeFirewallRules -Sites @('a.example.nl') -Program 'D:\Edge\msedge.exe')
    Assert-Equal 'D:\Edge\msedge.exe' $custom[0].program 'eigen programmapad'
    Assert-Throws -Action { Get-RiseEdgeFirewallRules -Sites @('*.example.nl') } -Pattern 'Site' -Message 'jokerteken'
    Assert-Throws -Action { Get-RiseEdgeFirewallRules -Sites @('a.example.nl') -Program 'C:\Windows\System32\cmd.exe' } -Pattern 'niet toegestaan' -Message 'verboden programma'

    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules (@($testRules) + @($rules)) -Resolver (New-Resolver -Map $testMap -Calls $calls))
    Assert-Equal 3 @(Get-StepsOf $plan 'CreateRule').Count 'de Edge-regel past in het plan naast andere regels'
    $edge = (Get-StepsOf $plan 'CreateRule' | Where-Object { $_.Name -ceq 'rise-edge-sites-1' })
    Assert-Equal 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' $edge.Program 'programma in het plan'
    Assert-Equal '443' (Join-Values $edge.RemotePort) 'poort in het plan'
}

# ---------------------------------------------------------------------------
# Het platform: alleen base.json mag het noemen
# ---------------------------------------------------------------------------

Invoke-ImageTest -Name 'Platform: een regel buiten base.json mag het platform niet noemen, ook niet als bereik, in IPv6 of als IPv4 in IPv6' -Action {
    $workspace = New-TestWorkspace
    try {
        $refused = @(
            @('169.254.169.254', 'metadata-service'), @('169.254.169.254/32', 'metadata-service'), @('169.254.0.0/16', 'metadata-service'),
            @('0.0.0.0/0', 'metadata-service'), @('128.0.0.0/1', 'metadata-service'),
            @('168.63.129.16', 'WireServer'), @('168.63.129.0/24', 'WireServer'), @('168.63.0.0/16', 'WireServer'),
            @('169.254.1.1', 'link-local'), @('169.254.0.0/17', 'link-local'),
            @('127.0.0.1', 'loopback'), @('127.255.255.255', 'loopback'), @('127.0.0.0/8', 'loopback'), @('0.0.0.0/1', 'loopback'),
            @('::1', 'loopback'), @('::/0', 'loopback'),
            @('fe80::1', 'link-local'), @('febf:ffff::1', 'link-local'),
            @('::ffff:169.254.169.254', 'IPv6-schrijfwijze'), @('::ffff:a9fe:a9fe', 'IPv6-schrijfwijze'), @('::ffff:127.0.0.1', 'IPv6-schrijfwijze')
        )
        foreach ($case in $refused) {
            $outcome = Get-AddressOutcome -Directory $workspace -Address $case[0]
            Assert-True ($outcome -match 'raakt') "$($case[0]) wordt geweigerd (kreeg: $outcome)"
            Assert-True ($outcome -match [regex]::Escape($case[1])) "$($case[0]) noemt de reden $($case[1]) (kreeg: $outcome)"
            Assert-True ($outcome -match 'app\.json' -and $outcome -match 'rise-app-1') "de melding bij $($case[0]) noemt het bestand en de regel"
        }
        # Direct naast het platform, en bereiken die er net niet in vallen, blijven mogelijk.
        $allowed = @('168.63.129.15', '168.63.129.17', '168.63.129.0/28', '168.63.129.32/27', '169.253.255.255', '169.255.0.0',
            '126.255.255.255', '128.0.0.1', '10.0.0.0/8', '10.0.0.0/7', '192.0.2.1', '203.0.113.0/24', '2001:db8::/32', 'fd00::1')
        foreach ($address in $allowed) {
            Assert-Equal 'ok' (Get-AddressOutcome -Directory $workspace -Address $address) "$address raakt het platform niet"
        }
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Platform: alleen base.json mag het platform noemen; een bestand met die naam in een map packs telt niet' -Action {
    $workspace = New-TestWorkspace
    try {
        $packs = Join-Path $workspace 'packs'
        New-Item -ItemType Directory -Path $packs | Out-Null
        foreach ($address in @('169.254.169.254', '168.63.129.16', '169.254.0.0/16', '127.0.0.1')) {
            Assert-Equal 'ok' (Get-AddressOutcome -Directory $workspace -Address $address -File 'base.json') "base.json mag $address"
            Assert-True ((Get-AddressOutcome -Directory $workspace -Address $address -File 'pakket.json') -match 'raakt') "pakket.json mag $address niet"
            Assert-True ((Get-AddressOutcome -Directory $packs -Address $address -File 'base.json') -match 'raakt') "base.json in een map packs mag $address niet"
        }
        $real = @(Get-RiseFirewallRules -Directory $firewallDirectory | Where-Object { @($_.remoteAddresses) -contains '169.254.169.254' })
        Assert-True ($real.Count -ge 1) 'de echte base.json noemt de metadata-service'
        foreach ($rule in $real) { Assert-Equal 'base.json' $rule.source "de regel komt uit base.json: $($rule.name)" }
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Platform: het plan weigert letterlijke adressen in regels die niet uit base.json komen, ook als ze niet via het bestand kwamen' -Action {
    $make = {
        param($Address, $Source, $Pack)
        [pscustomobject]@{ name = 'rise-x'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @($Address); remotePorts = @(80); program = 'C:\Program Files\App\app.exe'; source = $Source; pack = $Pack }
    }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make '169.254.169.254' $null $null) } -Pattern 'regel 1 \(rise-x\).*169\.254\.169\.254.*metadata-service' -Message 'zonder bron'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make '168.63.129.16' 'word.json' 'word') } -Pattern 'rise-x.*168\.63\.129\.16.*WireServer' -Message 'een pakket'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make '168.63.0.0/16' 'pakket.json' $null) } -Pattern 'WireServer' -Message 'een bereik'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make '127.0.0.1' 'base.json' 'base') } -Pattern 'loopback' -Message 'base.json in een map packs'
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $make '168.63.129.16' $null $null) -SkipUnresolved } -Pattern 'WireServer' -Message 'ook met -SkipUnresolved'
    $plan = @(Get-RiseFirewallPlan -Rules @(& $make '168.63.129.16' 'base.json' $null))
    Assert-Equal '168.63.129.16' (Join-Values (Get-StepsOf $plan 'CreateRule')[0].RemoteAddress) 'een regel uit base.json mag het platform noemen'
    $fine = @(Get-RiseFirewallPlan -Rules @(& $make '203.0.113.9' $null $null))
    Assert-Equal 1 @(Get-StepsOf $fine 'CreateRule').Count 'een gewoon adres blijft mogelijk'
}

Invoke-ImageTest -Name 'Platform: een host die naar het platform wordt omgezet, wordt geweigerd (Edge-regel en pakketregel, ook met -SkipUnresolved)' -Action {
    $edge = @(Get-RiseEdgeFirewallRules -Sites @('exam.example.nl'))
    $calls = New-Object System.Collections.Generic.List[string]
    $cases = @(
        @('169.254.169.254', 'metadata-service'), @('168.63.129.16', 'WireServer'), @('127.0.0.1', 'loopback'),
        @('169.254.10.10', 'link-local'), @('::1', 'loopback'), @('::ffff:127.0.0.1', 'IPv6-schrijfwijze')
    )
    foreach ($case in $cases) {
        $resolver = New-Resolver -Map @{ 'exam.example.nl' = @($case[0]) } -Calls $calls
        $pattern = 'rise-edge-sites-1.*exam\.example\.nl.*omgezet naar ' + [regex]::Escape($case[0]) + '.*' + [regex]::Escape($case[1])
        Assert-Throws -Action { Get-RiseFirewallPlan -Rules $edge -Resolver $resolver } -Pattern $pattern -Message "Edge: $($case[0])"
        Assert-Throws -Action { Get-RiseFirewallPlan -Rules $edge -Resolver $resolver -SkipUnresolved } -Pattern $pattern -Message "Edge met -SkipUnresolved: $($case[0])"
    }
    $mixed = New-Resolver -Map @{ 'exam.example.nl' = @('203.0.113.7', '169.254.169.254') } -Calls $calls
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $edge -Resolver $mixed } -Pattern 'omgezet naar 169\.254\.169\.254' -Message 'een platformadres tussen gewone adressen'

    $workspace = New-TestWorkspace
    try {
        $packs = Join-Path $workspace 'packs'
        New-Item -ItemType Directory -Path $packs | Out-Null
        Write-RuleFile $packs 'word.json' (New-RuleDocument @('{ "name": "rise-word-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "hosts": ["licentie.example.nl"], "remotePorts": [443], "program": "C:\\Program Files\\Office\\WINWORD.EXE" }'))
        $packRules = @(Get-RiseFirewallRules -Directory $packs)
        $toPlatform = New-Resolver -Map @{ 'licentie.example.nl' = @('168.63.129.16') } -Calls $calls
        Assert-Throws -Action { Get-RiseFirewallPlan -Rules $packRules -Resolver $toPlatform } -Pattern 'rise-word-1.*licentie\.example\.nl.*omgezet naar 168\.63\.129\.16.*WireServer' -Message 'pakketregel'
        $fine = New-Resolver -Map @{ 'licentie.example.nl' = @('203.0.113.8'); 'exam.example.nl' = @('203.0.113.9') } -Calls $calls
        $plan = @(Get-RiseFirewallPlan -Rules (@($packRules) + @($edge)) -Resolver $fine)
        Assert-Equal 'rise-edge-sites-1,rise-word-1' (Join-Values ((Get-StepsOf $plan 'CreateRule') | ForEach-Object { $_.Name })) 'gewone adressen blijven mogelijk'
    }
    finally { Remove-TestWorkspace -Path $workspace }

    $baseRule = [pscustomobject]@{ name = 'rise-base-x'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('licentie.example.nl'); service = 'sppsvc'; source = 'base.json'; pack = $null }
    $basePlan = @(Get-RiseFirewallPlan -Rules @($baseRule) -Resolver (New-Resolver -Map @{ 'licentie.example.nl' = @('168.63.129.16') } -Calls $calls))
    Assert-Equal 1 @(Get-StepsOf $basePlan 'CreateKeyword').Count 'een regel uit base.json wordt hier niet gecontroleerd: het plan maakt gewoon het trefwoord'
    Assert-Equal 1 @((Get-StepsOf $basePlan 'CreateRule')[0].RemoteKeywordId).Count 'en de regel verwijst ernaar'
}

Invoke-ImageTest -Name 'Platform: een toestemming buiten base.json zonder hosts of adressen geldt voor elk adres en wordt geweigerd' -Action {
    $workspace = New-TestWorkspace
    try {
        $allow = '{ "name": "rise-ruim", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remotePorts": [443], "program": "C:\\Program Files\\App\\app.exe" }'
        Write-RuleFile $workspace 'app.json' (New-RuleDocument @($allow))
        Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern 'app\.json, regel 1 \(rise-ruim\).*hosts of adressen.*WireServer' -Message 'een pakketregel zonder hosts of adressen'
        Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
        Write-RuleFile $workspace 'base.json' (New-RuleDocument @('{ "name": "rise-dns", "action": "Allow", "direction": "Outbound", "protocol": "UDP", "remotePorts": [53], "service": "Dnscache" }'))
        Assert-Equal 1 @(Get-RiseFirewallRules -Directory $workspace).Count 'base.json mag een toestemming zonder adressen hebben (DNS, DHCP)'
        Get-ChildItem -LiteralPath $workspace -Filter '*.json' | Remove-Item -Force
        $block = '{ "name": "rise-blok", "action": "Block", "direction": "Outbound", "protocol": "TCP", "program": "C:\\Program Files\\App\\app.exe" }'
        Write-RuleFile $workspace 'app.json' (New-RuleDocument @($block))
        Assert-Equal 1 @(Get-RiseFirewallRules -Directory $workspace).Count 'een blokregel zonder adressen kan geen kwaad'
    }
    finally { Remove-TestWorkspace -Path $workspace }
    $wide = [pscustomobject]@{ name = 'rise-ruim'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remotePorts = @(443); program = 'C:\Program Files\App\app.exe' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($wide) } -Pattern 'rise-ruim.*hosts of adressen' -Message 'ook in het plan'
}

Invoke-ImageTest -Name 'Resolve-RiseHostAddress: een letterlijk adres blijft gelijk en vraagt geen DNS' -Action {
    Assert-Equal '127.0.0.1' (Join-Values (Resolve-RiseHostAddress -HostName '127.0.0.1')) 'IPv4'
}

# ---------------------------------------------------------------------------
# Plan tonen en toepassen
# ---------------------------------------------------------------------------

Invoke-ImageTest -Name 'Tonen: het plan geeft leesbare regels, per stap een regel' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
    $text = @(Invoke-RiseFirewallPlan -Plan $plan)
    Assert-Equal $plan.Count $text.Count 'een regel per stap'
    foreach ($line in $text) { Assert-True ($line.StartsWith('plan: ')) "regel begint met plan: ($line)" }
    Assert-Equal 'plan: Profiel Domain: Enabled=True, DefaultInboundAction=Block, DefaultOutboundAction=Block' $text[6] 'profiel'
    Assert-True ($text[5] -match "'rise-'") 'verwijder de vreemde regels'
    Assert-True ($text[0] -match "'rise-'") 'verwijder de eigen regels'
    Assert-True ($text[1] -match '^plan: Maak trefwoord a\.example\.nl \(\{[0-9A-F-]{36}\}\): Windows zet de naam zelf om naar adressen \(AutoResolve\)$') 'trefwoord'
    Assert-Equal 'plan: Maak regel rise-a-service: Allow Outbound UDP naar 10.0.0.1 op poort 53 voor service Dnscache' $text[3] 'regel met service'
    Assert-Equal 'plan: Maak regel rise-b-hosts: Allow Outbound TCP naar 203.0.113.0/24 en trefwoord a.example.nl,b.example.nl op poort 80,443 voor programma C:\Program Files\App\app.exe' $text[4] 'regel met programma en trefwoorden'
    Assert-Equal 0 @(Invoke-RiseFirewallPlan -Plan @()).Count 'een leeg plan geeft niets'
}

Invoke-ImageTest -Name 'Tonen: een ongeldig plan wordt geweigerd, ook zonder dat iets wordt toegepast' -Action {
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @([pscustomobject]@{ Operation = 'Format-Disk' }) } -Pattern 'Onbekende stap' -Message 'onbekende stap'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @([pscustomobject]@{ Naam = 'x' }) } -Pattern 'geen Operation' -Message 'zonder Operation'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @([pscustomobject]@{ Operation = 'RemoveRiseRules' }) } -Pattern 'mist de eigenschap Name' -Message 'ontbrekende eigenschap'
    $step = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'allow-all'; DisplayName = 'x'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'Any'; RemoteAddress = @(); RemotePort = @(); Service = $null; Program = $null; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($step) } -Pattern 'rise-' -Message 'regelnaam zonder rise-'
    $profile = [pscustomobject]@{ Operation = 'SetProfile'; Name = 'Guest'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($profile) } -Pattern 'Domain, Private of Public' -Message 'onbekend profiel'
}

function Install-NetSecurityStub {
    $global:RiseFirewallStubCalls = New-Object System.Collections.Generic.List[string]
    foreach ($command in @('Set-NetFirewallProfile', 'Get-NetFirewallRule', 'Remove-NetFirewallRule', 'Disable-NetFirewallRule', 'New-NetFirewallRule')) {
        Invoke-Expression "function global:$command { `$global:RiseFirewallStubCalls.Add('$command'); throw 'stub: $command mag in een test niet echt worden aangeroepen' }"
    }
}

function Remove-NetSecurityStub {
    foreach ($command in @('Set-NetFirewallProfile', 'Get-NetFirewallRule', 'Remove-NetFirewallRule', 'Disable-NetFirewallRule', 'New-NetFirewallRule')) {
        if (Test-Path -Path "Function:\$command") {
            $definition = (Get-Command -Name $command).Definition
            if ($definition -match 'RiseFirewallStubCalls') { Remove-Item -Path "Function:\$command" -Force }
        }
    }
    Remove-Variable -Name RiseFirewallStubCalls -Scope Global -ErrorAction SilentlyContinue
}

Invoke-ImageTest -Name 'Plan-only: zonder -Apply wordt geen enkele NetSecurity-cmdlet aangeroepen (bewezen met stubs)' -Action {
    Install-NetSecurityStub
    try {
        # De stubs moeten de echte cmdlets afschermen, ook vanuit de module. Zo niet: stop voordat er iets wordt aangeroepen.
        $probe = $module.NewBoundScriptBlock({ param($Name) [string] (Get-Command -Name $Name).Definition })
        foreach ($command in @('Set-NetFirewallProfile', 'Get-NetFirewallRule', 'Remove-NetFirewallRule', 'Disable-NetFirewallRule', 'New-NetFirewallRule')) {
            Assert-True ((& $probe $command) -match 'RiseFirewallStubCalls') "stub schermt $command af in de module"
        }

        $calls = New-Object System.Collections.Generic.List[string]
        $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
        $text = @(Invoke-RiseFirewallPlan -Plan $plan)
        $textWhatIf = @(Invoke-RiseFirewallPlan -Plan $plan -WhatIf)
        Assert-Equal $plan.Count $text.Count 'het plan wordt getoond'
        Assert-Equal $plan.Count $textWhatIf.Count 'ook met -WhatIf'
        Assert-Equal 0 $global:RiseFirewallStubCalls.Count 'geen cmdlet aangeroepen bij tonen'

        # De stubs werken: de echte backend roept precies deze cmdlets aan, en alleen die.
        $backendProbe = $module.NewBoundScriptBlock({
                $backend = New-RiseFirewallBackend
                $seen = New-Object System.Collections.Generic.List[string]
                $fake = [pscustomobject]@{ Name = 'rise-stub' }
                $actions = @(
                    { & $backend.SetProfile @{ Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' } },
                    { & $backend.GetRules },
                    { & $backend.RemoveRule $fake },
                    { & $backend.DisableRule $fake },
                    { & $backend.NewRule @{ Name = 'rise-stub'; DisplayName = 'rise-stub' } }
                )
                foreach ($action in $actions) {
                    try { & $action }
                    catch { $seen.Add($_.Exception.Message) }
                }
                return , $seen.ToArray()
            })
        $errors = & $backendProbe
        Assert-Equal 5 @($errors).Count 'vijf stubs aangeroepen'
        Assert-Equal 'Set-NetFirewallProfile,Get-NetFirewallRule,Remove-NetFirewallRule,Disable-NetFirewallRule,New-NetFirewallRule' ($global:RiseFirewallStubCalls -join ',') 'de backend gebruikt de NetSecurity-cmdlets'
    }
    finally { Remove-NetSecurityStub }
    Assert-True (-not (Test-Path -Path variable:global:RiseFirewallStubCalls)) 'de stubs zijn opgeruimd'
    Assert-True ((Get-Command -Name 'New-NetFirewallRule').Definition -notmatch 'RiseFirewallStubCalls') 'de echte cmdlet is terug'
}

Invoke-ImageTest -Name 'Stappen: elke stap wordt vertaald naar de juiste aanroep van de backend (nepbackend)' -Action {
    $log = New-Object System.Collections.Generic.List[string]
    $existingKeywordId = Get-RiseKeywordId -HostName 'nieuw.example.nl'
    $rules = @(
        [pscustomobject]@{ Name = 'rise-keep' },
        [pscustomobject]@{ Name = 'Core Networking - DNS' },
        [pscustomobject]@{ Name = '{GUID-van-een-regel}' },
        [pscustomobject]@{ Name = 'RISE-hoofdletters' }
    )
    $backend = @{
        SetProfile = { param($Parameters) $log.Add('SetProfile ' + (($Parameters.Keys | Sort-Object | ForEach-Object { $_ + '=' + $Parameters[$_] }) -join ';')) }.GetNewClosure()
        GetRules = { $rules }.GetNewClosure()
        RemoveRule = {
            param($Rule)
            if ($Rule.Name -ceq '{GUID-van-een-regel}') { throw 'verwijderen kan niet' }
            $log.Add('Remove ' + $Rule.Name)
        }.GetNewClosure()
        DisableRule = { param($Rule) $log.Add('Disable ' + $Rule.Name) }.GetNewClosure()
        NewRule = {
            param($Parameters)
            $log.Add('New ' + (($Parameters.Keys | Sort-Object | ForEach-Object {
                            $value = $Parameters[$_]
                            if ($value -is [array]) { $value = ($value -join '+') }
                            $_ + '=' + $value
                        }) -join ';'))
        }.GetNewClosure()
        GetKeywords = { @([pscustomobject]@{ Id = $existingKeywordId; Keyword = 'nieuw.example.nl'; AutoResolve = $true }) }.GetNewClosure()
        NewKeyword = { param($Id, $Keyword) $log.Add('NewKeyword ' + $Id + ' ' + $Keyword) }.GetNewClosure()
        RemoveKeyword = { param($Id) $log.Add('RemoveKeyword ' + $Id) }.GetNewClosure()
    }
    $run = $module.NewBoundScriptBlock({ param($Step, $Backend) Invoke-RiseFirewallStep -Step $Step -Backend $Backend })

    $profileStep = [pscustomobject]@{ Operation = 'SetProfile'; Name = 'Public'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' }
    & $run $profileStep $backend
    Assert-Equal 'SetProfile DefaultInboundAction=Block;DefaultOutboundAction=Block;Enabled=True;Name=Public' $log[0] 'profiel'

    $log.Clear()
    & $run ([pscustomobject]@{ Operation = 'RemoveForeignRules'; Name = '*'; Except = 'rise-*' }) $backend
    Assert-Equal 'Remove Core Networking - DNS|Disable {GUID-van-een-regel}' ($log -join '|') 'vreemde regels weg of, als dat niet lukt, uitgezet; rise- blijft, ook in hoofdletters'

    $log.Clear()
    & $run ([pscustomobject]@{ Operation = 'RemoveRiseRules'; Name = 'rise-*' }) $backend
    Assert-Equal 'Remove rise-keep|Remove RISE-hoofdletters' ($log -join '|') 'alleen regels met rise- (de letterkast telt niet, zoals bij Windows)'

    $log.Clear()
    $service = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-s'; DisplayName = 'rise-s'; Description = 'tekst'; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'TCP'; RemoteAddress = @('192.0.2.1', '192.0.2.2'); RemotePort = @('80', '443'); Service = 'Dnscache'; Program = $null
        LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    & $run $service $backend
    Assert-Equal 'New Action=Allow;Description=tekst;Direction=Outbound;DisplayName=rise-s;Enabled=True;Name=rise-s;Profile=Any;Protocol=TCP;RemoteAddress=192.0.2.1+192.0.2.2;RemotePort=80+443;Service=Dnscache' $log[0] 'regel met service'

    $log.Clear()
    $program = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-p'; DisplayName = 'rise-p'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'Any'; RemoteAddress = @(); RemotePort = @(); Service = $null; Program = 'C:\App\a.exe'; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    & $run $program $backend
    Assert-Equal 'New Action=Allow;Direction=Outbound;DisplayName=rise-p;Enabled=True;Name=rise-p;Profile=Any;Program=C:\App\a.exe;Protocol=Any' $log[0] 'regel met programma; lege velden worden weggelaten'

    $log.Clear()
    & $run ([pscustomobject]@{ Operation = 'SkipRule'; Name = 'rise-s'; Reason = 'x' }) $backend
    & $run ([pscustomobject]@{ Operation = 'Warning'; Name = 'rise-s'; Message = 'x' }) $backend
    Assert-Equal 0 $log.Count 'SkipRule en Warning raken de backend niet aan'

    # Een trefwoord: een bestaand trefwoord met hetzelfde ID gaat eerst weg (een tweede keer toepassen), dan komt het nieuwe.
    $log.Clear()
    & $run ([pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'nieuw.example.nl'; Keyword = 'nieuw.example.nl'; Id = $existingKeywordId; AutoResolve = 'True'; Strict = $false }) $backend
    Assert-Equal ('RemoveKeyword ' + $existingKeywordId + '|NewKeyword ' + $existingKeywordId + ' nieuw.example.nl') ($log -join '|') 'trefwoord: eerst het oude met hetzelfde ID weg, dan het nieuwe (met AutoResolve in de backend)'
    $otherId = Get-RiseKeywordId -HostName 'ander.example.nl'
    $log.Clear()
    & $run ([pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'ander.example.nl'; Keyword = 'ander.example.nl'; Id = $otherId; AutoResolve = 'True'; Strict = $true }) $backend
    Assert-Equal ('NewKeyword ' + $otherId + ' ander.example.nl') ($log -join '|') 'een nieuw trefwoord wordt alleen gemaakt'

    # Een regel met trefwoorden geeft hun ID''s door als RemoteDynamicKeywordAddresses, naast de vaste adressen.
    $log.Clear()
    $withKeywords = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-k'; DisplayName = 'rise-k'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'TCP'; RemoteAddress = @('203.0.113.0/24'); RemoteKeywordId = @($existingKeywordId, $otherId); RemotePort = @('443'); Service = $null; Program = 'C:\App\a.exe'
        LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    & $run $withKeywords $backend
    Assert-Equal ('New Action=Allow;Direction=Outbound;DisplayName=rise-k;Enabled=True;Name=rise-k;Profile=Any;Program=C:\App\a.exe;Protocol=TCP;RemoteAddress=203.0.113.0/24;RemoteDynamicKeywordAddresses=' + $existingKeywordId + '+' + $otherId + ';RemotePort=443') $log[0] 'regel met trefwoorden en een vast adres'
}

Invoke-ImageTest -Name 'Stappen: een ongeldig trefwoord of ID wordt geweigerd voordat iets wordt toegepast' -Action {
    $id = Get-RiseKeywordId -HostName 'a.example.nl'
    $good = [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'a.example.nl'; Keyword = 'a.example.nl'; Id = $id; AutoResolve = 'True'; Strict = $false }
    Assert-Equal 1 @(Invoke-RiseFirewallPlan -Plan @($good)).Count 'een geldig trefwoord wordt getoond'
    $cases = @(
        @{ n = 'een jokerteken'; s = @{ Keyword = '*.example.nl'; Name = '*.example.nl' }; p = 'geen hostnaam zonder jokerteken' },
        @{ n = 'hoofdletters'; s = @{ Keyword = 'A.example.nl'; Name = 'A.example.nl' }; p = 'geen hostnaam' },
        @{ n = 'een ID zonder accolades'; s = @{ Id = $id.Trim('{', '}') }; p = 'geen GUID tussen accolades' },
        @{ n = 'een ID in kleine letters'; s = @{ Id = $id.ToLowerInvariant() }; p = 'geen GUID tussen accolades' },
        @{ n = 'Name wijkt af van het trefwoord'; s = @{ Name = 'b.example.nl' }; p = 'Name is het trefwoord zelf' },
        @{ n = 'AutoResolve uit'; s = @{ AutoResolve = 'False' }; p = 'AutoResolve is True' },
        @{ n = 'Strict is geen boolean'; s = @{ Strict = 'ja' }; p = 'Strict is true of false' }
    )
    foreach ($case in $cases) {
        $step = [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'a.example.nl'; Keyword = 'a.example.nl'; Id = $id; AutoResolve = 'True'; Strict = $false }
        foreach ($key in $case.s.Keys) { $step.$key = $case.s[$key] }
        Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($step) } -Pattern $case.p -Message $case.n
    }
    $missing = [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'a.example.nl'; Keyword = 'a.example.nl'; Id = $id }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($missing) } -Pattern 'mist de eigenschap AutoResolve' -Message 'ontbrekende eigenschap'
    $rule = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-k'; DisplayName = 'rise-k'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'TCP'; RemoteAddress = @(); RemoteKeywordId = @('geen-guid'); RemotePort = @(); Service = 'Dnscache'; Program = $null; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($rule) } -Pattern 'trefwoord-ID .geen-guid. is geen GUID' -Message 'een regel met een ongeldig trefwoord-ID'
    $rule.RemoteKeywordId = @(1..51 | ForEach-Object { Get-RiseKeywordId -HostName ('h' + $_ + '.example.nl') })
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @($rule) } -Pattern 'hoogstens 50 trefwoorden' -Message 'te veel trefwoorden in een regel'
    $oldStyle = [pscustomobject]@{
        Operation = 'CreateRule'; Name = 'rise-o'; DisplayName = 'rise-o'; Description = ''; Direction = 'Outbound'; Action = 'Allow'
        Protocol = 'TCP'; RemoteAddress = @('192.0.2.1'); RemotePort = @(); Service = 'Dnscache'; Program = $null; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
    }
    Assert-Equal 1 @(Invoke-RiseFirewallPlan -Plan @($oldStyle)).Count 'een regel zonder RemoteKeywordId (een plan van een oudere aanroeper) blijft geldig'
}

Invoke-ImageTest -Name 'Strikt: een eindpunt van het profiel mag nooit een prive-, multicast-, platform- of gereserveerd adres bereiken, ook niet via een host' -Action {
    $strict = {
        param($Name, $Hosts, $Addresses)
        $rule = @{ name = $Name; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remotePorts = @(27000); program = 'C:\Program Files\App\app.exe'; strict = $true }
        if ($Hosts) { $rule.hosts = $Hosts }
        if ($Addresses) { $rule.remoteAddresses = $Addresses }
        return $rule
    }
    $calls = New-Object System.Collections.Generic.List[string]
    $refused = @(
        @('10.1.2.3', 'privenetwerk 10.0.0.0/8'), @('172.16.0.1', 'privenetwerk 172.16.0.0/12'), @('172.31.255.255', 'privenetwerk 172.16.0.0/12'),
        @('192.168.1.1', 'privenetwerk 192.168.0.0/16'), @('100.64.0.1', 'gedeelde bereik'), @('224.0.0.1', 'multicast'), @('239.255.255.250', 'multicast'),
        @('240.0.0.1', 'gereserveerde bereik'), @('0.1.2.3', '0.0.0.0/8'), @('127.0.0.1', 'loopback'), @('169.254.1.1', 'link-local'),
        @('169.254.169.254', 'metadata-service'), @('168.63.129.16', 'WireServer'), @('fc00::1', 'IPv6-privebereik'), @('ff02::1', 'IPv6-multicast'), @('::1', 'loopback'),
        @('198.18.0.1', 'testbereik'), @('203.0.113.5', 'documentatiebereik'), @('192.0.2.5', 'documentatiebereik'), @('2001:db8::5', 'documentatiebereik')
    )
    foreach ($case in $refused) {
        $address = $case[0]
        Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $strict 'rise-net-x-1' $null @($address)) } -Pattern ('rise-net-x-1.*' + [regex]::Escape($address) + '.*' + $case[1]) -Message "het adres $address in het profiel"
        $resolver = New-Resolver -Map @{ 'licentie.example.nl' = @($address) } -Calls $calls
        Assert-Throws -Action { Get-RiseFirewallPlan -Rules @(& $strict 'rise-net-x-1' @('licentie.example.nl') $null) -Resolver $resolver } -Pattern ('rise-net-x-1.*licentie\.example\.nl.*omgezet naar ' + [regex]::Escape($address) + '.*' + $case[1]) -Message "een host die naar $address wijst"
    }
    $public = @('93.184.216.34', '8.8.8.8', '172.15.255.255', '172.32.0.1', '100.63.255.255', '100.128.0.1', '2606:4700::1')
    foreach ($address in $public) {
        $plan = @(Get-RiseFirewallPlan -Rules @(& $strict 'rise-net-x-1' $null @($address)))
        Assert-Equal 1 @(Get-StepsOf $plan 'CreateRule').Count "het publieke adres $address blijft mogelijk"
    }
    $okResolver = New-Resolver -Map @{ 'licentie.example.nl' = @('93.184.216.34') } -Calls $calls
    $hostPlan = @(Get-RiseFirewallPlan -Rules @(& $strict 'rise-net-x-1' @('licentie.example.nl') $null) -Resolver $okResolver)
    $keyword = @(Get-StepsOf $hostPlan 'CreateKeyword')
    Assert-Equal 1 $keyword.Count 'een trefwoord voor de host van het eindpunt'
    Assert-Equal $true $keyword[0].Strict 'het trefwoord van een eindpunt van het profiel is strikt'

    # Een regel van een pakket (zonder strict) mag wel een prive-adres noemen: een examenserver op een privenetwerk blijft mogelijk.
    $loose = @{ name = 'rise-pack-x'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('10.1.2.3'); remotePorts = @(443); program = 'C:\Program Files\App\app.exe' }
    Assert-Equal 1 @(Get-StepsOf @(Get-RiseFirewallPlan -Rules @($loose)) 'CreateRule').Count 'een regel zonder strict mag een privenetwerk noemen'
    $mixed = @(
        (& $strict 'rise-net-a' @('gedeeld.example.nl') $null),
        @{ name = 'rise-pack-b'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('gedeeld.example.nl'); remotePorts = @(443); program = 'C:\Program Files\App\b.exe' }
    )
    $mixedPlan = @(Get-RiseFirewallPlan -Rules $mixed -Resolver (New-Resolver -Map @{ 'gedeeld.example.nl' = @('93.184.216.34') } -Calls $calls))
    $shared = @(Get-StepsOf $mixedPlan 'CreateKeyword')
    Assert-Equal 1 $shared.Count 'een host in twee regels geeft een trefwoord'
    Assert-Equal $true $shared[0].Strict 'strikt als een van de regels strikt is'
    Assert-Equal 2 @(Get-StepsOf $mixedPlan 'CreateRule' | Where-Object { @($_.RemoteKeywordId).Count -eq 1 -and $_.RemoteKeywordId[0] -ceq $shared[0].Id }).Count 'beide regels verwijzen naar hetzelfde trefwoord'

    $notBoolean = @{ name = 'rise-net-y-1'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('93.184.216.34'); program = 'C:\Program Files\App\app.exe'; strict = 'ja' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($notBoolean) } -Pattern 'strict is true of false' -Message 'strict is een boolean'

    # Een regelbestand mag strict niet zetten: alleen RISE zelf maakt strikte regels uit het profiel.
    $workspace = New-TestWorkspace
    try {
        $json = '{ "name": "rise-app-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remoteAddresses": ["93.184.216.34"], "remotePorts": [80], "program": "C:\\Program Files\\App\\app.exe", "strict": true }'
        Write-RuleFile $workspace 'app.json' (New-RuleDocument @($json))
        Assert-Throws -Action { Get-RiseFirewallRules -Directory $workspace } -Pattern "onbekende eigenschap 'strict'" -Message 'een bestand kent strict niet'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Adressen: Get-RiseAddressConflict noemt de reden, met en zonder -Strict, en weigert een adres dat niet te lezen is' -Action {
    Assert-True ($null -eq (Get-RiseAddressConflict -Address '93.184.216.34')) 'een publiek adres'
    Assert-True ($null -eq (Get-RiseAddressConflict -Address '10.0.0.1')) 'een privenetwerk is zonder -Strict geen conflict'
    Assert-True ((Get-RiseAddressConflict -Address '10.0.0.1' -Strict) -match '10\.0\.0\.0/8') 'met -Strict wel'
    Assert-True ((Get-RiseAddressConflict -Address '168.63.129.16') -match 'WireServer') 'het platform is altijd een conflict'
    Assert-True ((Get-RiseAddressConflict -Address '10.0.0.0/7' -Strict) -match 'privenetwerk') 'een blok dat een privenetwerk raakt'
    Assert-True ((Get-RiseAddressConflict -Address 'geen-adres') -match 'niet te lezen') 'een adres dat niet te lezen is'
    Assert-True ((Get-RiseAddressConflict -Address '::ffff:10.0.0.1' -Strict) -match 'IPv4-adres in IPv6') 'IPv4 in IPv6'
    Assert-True ($null -eq (Get-RiseAddressConflict -Address '2606:4700::1111' -Strict)) 'een publiek IPv6-adres'
}

Invoke-ImageTest -Name 'Stappen: als een vreemde regel niet te verwijderen en niet uit te zetten is, stopt het met een fout' -Action {
    $rules = @([pscustomobject]@{ Name = 'vast-1' }, [pscustomobject]@{ Name = 'rise-ok' }, [pscustomobject]@{ Name = 'vast-2' })
    $backend = @{
        SetProfile = { param($Parameters) }
        GetRules = { $rules }.GetNewClosure()
        RemoveRule = { param($Rule) throw 'kan niet' }
        DisableRule = { param($Rule) throw 'kan ook niet' }
        NewRule = { param($Parameters) }
    }
    $run = $module.NewBoundScriptBlock({ param($Step, $Backend) Invoke-RiseFirewallStep -Step $Step -Backend $Backend })
    Assert-Throws -Action { & $run ([pscustomobject]@{ Operation = 'RemoveForeignRules'; Name = '*'; Except = 'rise-*' }) $backend } -Pattern '2 regels.*vast-1, vast-2' -Message 'twee regels blijven staan'
}

Invoke-ImageTest -Name 'Stappen: de namen en waarden die het plan aan de NetSecurity-cmdlets geeft, bestaan echt (alleen metadata, geen aanroep)' -Action {
    $newRule = Get-Command -Name 'New-NetFirewallRule' -ErrorAction SilentlyContinue
    $setProfile = Get-Command -Name 'Set-NetFirewallProfile' -ErrorAction SilentlyContinue
    if ($null -eq $newRule -or $null -eq $setProfile) {
        'SKIP de NetSecurity-cmdlets ontbreken op deze machine' | Out-Host
        return
    }
    $captured = New-Object System.Collections.Generic.List[object]
    $keywordCommands = @('New-NetFirewallDynamicKeywordAddress', 'Remove-NetFirewallDynamicKeywordAddress', 'Get-NetFirewallDynamicKeywordAddress')
    $hasKeywords = (@($keywordCommands | Where-Object { $null -ne (Get-Command -Name $_ -ErrorAction SilentlyContinue) }).Count -eq 3)
    if (-not $hasKeywords) { 'SKIP de cmdlets voor dynamic keywords ontbreken op deze machine: die stappen worden niet getoetst' | Out-Host }
    $keywordId = Get-RiseKeywordId -HostName 'k.example.nl'
    $backend = @{
        SetProfile = { param($Parameters) $captured.Add(@('Set-NetFirewallProfile', $Parameters)) }.GetNewClosure()
        GetRules = { @() }
        RemoveRule = { param($Rule) }
        DisableRule = { param($Rule) }
        NewRule = { param($Parameters) $captured.Add(@('New-NetFirewallRule', $Parameters)) }.GetNewClosure()
        GetKeywords = { @([pscustomobject]@{ Id = $keywordId; Keyword = 'k.example.nl'; AutoResolve = $true }) }.GetNewClosure()
        NewKeyword = { param($Id, $Keyword) $captured.Add(@('New-NetFirewallDynamicKeywordAddress', @{ Id = $Id; Keyword = $Keyword; AutoResolve = $true })) }.GetNewClosure()
        RemoveKeyword = { param($Id) $captured.Add(@('Remove-NetFirewallDynamicKeywordAddress', @{ Id = $Id })) }.GetNewClosure()
    }
    $run = $module.NewBoundScriptBlock({ param($Step, $Backend) Invoke-RiseFirewallStep -Step $Step -Backend $Backend })
    $steps = @(
        [pscustomobject]@{ Operation = 'SetProfile'; Name = 'Domain'; Enabled = 'True'; DefaultInboundAction = 'Block'; DefaultOutboundAction = 'Block' },
        [pscustomobject]@{
            Operation = 'CreateRule'; Name = 'rise-s'; DisplayName = 'rise-s'; Description = 'tekst'; Direction = 'Outbound'; Action = 'Allow'
            Protocol = 'TCP'; RemoteAddress = @('192.0.2.1'); RemotePort = @('443'); Service = 'Dnscache'; Program = $null; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
        },
        [pscustomobject]@{
            Operation = 'CreateRule'; Name = 'rise-p'; DisplayName = 'rise-p'; Description = 'tekst'; Direction = 'Inbound'; Action = 'Block'
            Protocol = 'UDP'; RemoteAddress = @(); RemotePort = @(); Service = $null; Program = 'C:\App\a.exe'; LocalUser = 'D:(A;;CC;;;WD)'; Profile = 'Any'; Enabled = 'True'
        }
    )
    $expectedCalls = 3
    if ($hasKeywords) {
        $steps += [pscustomobject]@{ Operation = 'CreateKeyword'; Name = 'k.example.nl'; Keyword = 'k.example.nl'; Id = $keywordId; AutoResolve = 'True'; Strict = $false }
        $steps += [pscustomobject]@{
            Operation = 'CreateRule'; Name = 'rise-k'; DisplayName = 'rise-k'; Description = 'tekst'; Direction = 'Outbound'; Action = 'Allow'
            Protocol = 'TCP'; RemoteAddress = @(); RemoteKeywordId = @($keywordId); RemotePort = @('443'); Service = $null; Program = 'C:\App\a.exe'; LocalUser = $null; Profile = 'Any'; Enabled = 'True'
        }
        $expectedCalls = 6
    }
    foreach ($step in $steps) { & $run $step $backend }
    Assert-Equal $expectedCalls $captured.Count 'alle aanroepen vastgelegd'
    $keysSeen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($call in $captured) {
        $command = Get-Command -Name $call[0]
        foreach ($key in $call[1].Keys) {
            [void] $keysSeen.Add($call[0] + ' ' + $key)
            Assert-True $command.Parameters.ContainsKey($key) "$($call[0]) kent de parameter $key"
            $type = $command.Parameters[$key].ParameterType
            if ($type.IsArray) { $type = $type.GetElementType() }
            if ($type.IsEnum) {
                Assert-True ([System.Enum]::GetNames($type) -contains [string] $call[1][$key]) "$($call[0]) -$key accepteert de waarde $($call[1][$key])"
            }
        }
    }
    foreach ($expected in @('New-NetFirewallRule Service', 'New-NetFirewallRule Program', 'New-NetFirewallRule LocalUser', 'New-NetFirewallRule RemotePort', 'Set-NetFirewallProfile DefaultOutboundAction')) {
        Assert-True $keysSeen.Contains($expected) "de test dekt $expected"
    }
    if ($hasKeywords) {
        foreach ($expected in @('New-NetFirewallRule RemoteDynamicKeywordAddresses', 'New-NetFirewallDynamicKeywordAddress Id', 'New-NetFirewallDynamicKeywordAddress Keyword', 'New-NetFirewallDynamicKeywordAddress AutoResolve', 'Remove-NetFirewallDynamicKeywordAddress Id')) {
            Assert-True $keysSeen.Contains($expected) "de test dekt $expected"
        }
        $get = Get-Command -Name 'Get-NetFirewallDynamicKeywordAddress'
        Assert-True $get.Parameters.ContainsKey('All') 'Get-NetFirewallDynamicKeywordAddress kent -All'
    }
}

# ---------------------------------------------------------------------------
# De transactie: momentopname, stappen, controle en terugdraaien (nepbackend, geen enkele cmdlet)
# ---------------------------------------------------------------------------

# Een nepfirewall: drie profielen, regels (alleen namen) en een logboek van wat de backend doet. FailOn bepaalt waar het misgaat
# ('NewRule:<naam>', 'RemoveRule:<naam>', 'DisableRule:<naam>', 'SetProfile:<profiel>'); ExportFails en ImportFails laten netsh
# falen; ImportMerges laat de import regels toevoegen zonder de nieuwe weg te halen (de import kan samenvoegen).
function New-FakeFirewall {
    param([string[]] $Rules = @('Core Networking - DNS', 'Remote Desktop (TCP-In)', 'vast-1'), [string] $Outbound = 'NotConfigured', [string] $Inbound = 'Block')
    $profiles = [ordered]@{}
    foreach ($name in 'Domain', 'Private', 'Public') {
        $profiles[$name] = [pscustomobject]@{ Name = $name; Enabled = 'True'; DefaultInboundAction = $Inbound; DefaultOutboundAction = $Outbound }
    }
    $state = [pscustomobject]@{
        Profiles = $profiles
        Rules = (New-Object System.Collections.Generic.List[string])
        Keywords = (New-Object System.Collections.Generic.List[string])
        Log = (New-Object System.Collections.Generic.List[string])
        Saved = $null
        FailOn = @{}
        ExportFails = $false
        ImportFails = $false
        ImportMerges = $false
    }
    foreach ($rule in $Rules) { $state.Rules.Add($rule) }
    return $state
}

function New-FakeBackend {
    param($State)
    $s = $State
    $copyProfiles = {
        @($s.Profiles.Values | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Enabled = $_.Enabled; DefaultInboundAction = $_.DefaultInboundAction; DefaultOutboundAction = $_.DefaultOutboundAction } })
    }.GetNewClosure()
    return @{
        SetProfile = {
            param($Parameters)
            $out = '-'
            if ($Parameters.ContainsKey('DefaultOutboundAction')) { $out = [string] $Parameters.DefaultOutboundAction }
            $s.Log.Add('SetProfile ' + $Parameters.Name + ' uitgaand=' + $out)
            if ($s.FailOn.ContainsKey('SetProfile:' + $Parameters.Name)) { throw 'profiel kan niet' }
            $profile = $s.Profiles[[string] $Parameters.Name]
            foreach ($key in 'Enabled', 'DefaultInboundAction', 'DefaultOutboundAction') {
                if ($Parameters.ContainsKey($key)) { $profile.$key = [string] $Parameters[$key] }
            }
        }.GetNewClosure()
        GetProfiles = { & $copyProfiles }.GetNewClosure()
        GetRules = { @($s.Rules | ForEach-Object { [pscustomobject]@{ Name = $_ } }) }.GetNewClosure()
        RemoveRule = {
            param($Rule)
            $s.Log.Add('Remove ' + $Rule.Name)
            if ($s.FailOn.ContainsKey('RemoveRule:' + $Rule.Name)) { throw 'verwijderen kan niet' }
            [void] $s.Rules.Remove([string] $Rule.Name)
        }.GetNewClosure()
        DisableRule = {
            param($Rule)
            $s.Log.Add('Disable ' + $Rule.Name)
            if ($s.FailOn.ContainsKey('DisableRule:' + $Rule.Name)) { throw 'uitzetten kan niet' }
        }.GetNewClosure()
        NewRule = {
            param($Parameters)
            $s.Log.Add('New ' + $Parameters.Name)
            if ($s.FailOn.ContainsKey('NewRule:' + $Parameters.Name)) { throw 'regel maken kan niet' }
            $s.Rules.Add([string] $Parameters.Name)
        }.GetNewClosure()
        GetKeywords = { @($s.Keywords | ForEach-Object { [pscustomobject]@{ Id = $_; Keyword = 'nep'; AutoResolve = $true } }) }.GetNewClosure()
        NewKeyword = {
            param($Id, $Keyword)
            $s.Log.Add('NewKeyword ' + $Keyword)
            if ($s.FailOn.ContainsKey('NewKeyword:' + $Keyword)) { throw 'trefwoord maken kan niet' }
            $s.Keywords.Add([string] $Id)
        }.GetNewClosure()
        RemoveKeyword = {
            param($Id)
            $s.Log.Add('RemoveKeyword ' + $Id)
            [void] $s.Keywords.Remove([string] $Id)
        }.GetNewClosure()
        Export = {
            param($Path)
            $s.Log.Add('Export')
            if ($s.ExportFails) { throw 'netsh export kapot' }
            $s.Saved = [pscustomobject]@{ Rules = @($s.Rules); Profiles = (& $copyProfiles) }
            [System.IO.File]::WriteAllText($Path, 'momentopname', [System.Text.Encoding]::ASCII)
        }.GetNewClosure()
        Import = {
            param($Path)
            $s.Log.Add('Import')
            if ($s.ImportFails) { throw 'netsh import kapot' }
            if ($null -eq $s.Saved) { throw 'geen momentopname' }
            if (-not $s.ImportMerges) { $s.Rules.Clear() }
            foreach ($name in @($s.Saved.Rules)) { if (-not $s.Rules.Contains($name)) { $s.Rules.Add($name) } }
            foreach ($saved in @($s.Saved.Profiles)) {
                $profile = $s.Profiles[[string] $saved.Name]
                $profile.Enabled = $saved.Enabled
                $profile.DefaultInboundAction = $saved.DefaultInboundAction
                $profile.DefaultOutboundAction = $saved.DefaultOutboundAction
            }
        }.GetNewClosure()
        Discard = {
            param($Path)
            $s.Log.Add('Discard')
            if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
        }.GetNewClosure()
    }
}

function Invoke-FakeTransaction {
    param($State, [object[]] $Plan, [scriptblock] $Verify, [string] $Path)
    $backend = New-FakeBackend -State $State
    $run = $module.NewBoundScriptBlock({ param($Plan, $Backend, $Verify, $Path) Invoke-RiseFirewallTransaction -Plan $Plan -Backend $Backend -Verify $Verify -SnapshotPath $Path })
    return @(& $run $Plan $backend $Verify $Path)
}

function Get-FakeState {
    param($State)
    $profiles = (@($State.Profiles.Values | ForEach-Object { $_.Name + '=' + $_.Enabled + '/' + $_.DefaultInboundAction + '/' + $_.DefaultOutboundAction }) -join ' ')
    return ($profiles + ' | ' + (@($State.Rules | Sort-Object) -join ','))
}

$verifyOk = { [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'wireserver-80=ok; dns=ok' } }
$transactionRules = @(
    [pscustomobject]@{ name = 'rise-a-service'; action = 'Allow'; direction = 'Outbound'; protocol = 'UDP'; remoteAddresses = @('10.0.0.1'); remotePorts = @(53); service = 'Dnscache' },
    [pscustomobject]@{ name = 'rise-b-sys'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remoteAddresses = @('203.0.113.9'); remotePorts = @(80); localUser = 'D:(A;;CC;;;S-1-5-18)'; source = 'base.json' }
)

Invoke-ImageTest -Name 'Transactie: de regels komen eerst, de vreemde regels gaan weg en standaard dicht komt als laatste; daarna de controle' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $state = New-FakeFirewall
        $plan = @(Get-RiseFirewallPlan -Rules $transactionRules)
        $verify = { $state.Log.Add('Verify'); [pscustomobject]@{ Ok = $true; Code = $null; Detail = 'alles ok' } }.GetNewClosure()
        $lines = Invoke-FakeTransaction -State $state -Plan $plan -Verify $verify -Path $path
        Assert-Equal 'Export|New rise-a-service|New rise-b-sys|Remove Core Networking - DNS|Remove Remote Desktop (TCP-In)|Remove vast-1|SetProfile Domain uitgaand=Block|SetProfile Private uitgaand=Block|SetProfile Public uitgaand=Block|Verify|Discard' ($state.Log -join '|') 'volgorde: momentopname, regels, vreemde regels weg, profielen dicht, controle, opruimen'
        Assert-Equal 'Domain=True/Block/Block Private=True/Block/Block Public=True/Block/Block | rise-a-service,rise-b-sys' (Get-FakeState $state) 'alleen de regels van RISE, alles dicht'
        Assert-True (-not (Test-Path -LiteralPath $path)) 'na een geslaagde transactie is de momentopname weg'
        Assert-True ($lines[0] -match '^momentopname: 3 regels en 3 profielen') 'de momentopname staat in de uitvoer'
        Assert-True ($lines -contains 'controle: alles ok') 'de uitkomst van de controle staat in de uitvoer'
        Assert-True (@($lines | Where-Object { $_ -like 'gedaan: *' }).Count -eq $plan.Count) 'elke stap staat als gedaan in de uitvoer'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: een mislukte controle zet alles terug en meldt de code; de momentopname is dan weg' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $plan = @(Get-RiseFirewallPlan -Rules $transactionRules)
        $cases = @(
            @{ n = 'de WireServer is niet te bereiken'; v = { [pscustomobject]@{ Ok = $false; Code = 'firewall-agent-unreachable'; Detail = 'wireserver-80=blocked' } }; c = 'firewall-agent-unreachable'; d = 'wireserver-80=blocked' },
            @{ n = 'DNS werkt niet'; v = { [pscustomobject]@{ Ok = $false; Code = 'firewall-dns-unreachable'; Detail = 'dns=timeout' } }; c = 'firewall-dns-unreachable'; d = 'dns=timeout' },
            @{ n = 'een onbekende code wordt de code van de agent'; v = { [pscustomobject]@{ Ok = $false; Code = 'iets-anders'; Detail = 'x' } }; c = 'firewall-agent-unreachable'; d = 'x' },
            @{ n = 'een kale false'; v = { $false }; c = 'firewall-agent-unreachable'; d = 'onwaar' },
            @{ n = 'geen uitkomst'; v = { $null }; c = 'firewall-apply-failed'; d = 'geen uitkomst' },
            @{ n = 'Ok is geen boolean'; v = { [pscustomobject]@{ Ok = 'yes'; Code = $null; Detail = '' } }; c = 'firewall-agent-unreachable'; d = 'mislukte' },
            @{ n = 'de controle zelf geeft een fout'; v = { throw 'verifier kapot' }; c = 'firewall-apply-failed'; d = 'verifier kapot' }
        )
        foreach ($case in $cases) {
            $state = New-FakeFirewall
            $before = Get-FakeState $state
            $thrown = $null
            try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $case.v -Path $path) }
            catch { $thrown = $_.Exception.Message }
            Assert-True ($null -ne $thrown) "$($case.n): een fout"
            Assert-True ($thrown.StartsWith($case.c + ': ')) "$($case.n): de foutmelding begint met de code (kreeg: $thrown)"
            Assert-True ($thrown.Contains($case.d)) "$($case.n): de foutmelding noemt de reden (kreeg: $thrown)"
            Assert-True ($thrown.EndsWith('(de firewall is teruggedraaid)')) "$($case.n): de foutmelding zegt dat het is teruggedraaid"
            Assert-Equal $before (Get-FakeState $state) "$($case.n): de firewall is precies zoals voor de transactie"
            Assert-True (-not (Test-Path -LiteralPath $path)) "$($case.n): de momentopname is opgeruimd"
        }
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: een fout halverwege (regel maken, vreemde regel, profiel) zet alles terug' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $plan = @(Get-RiseFirewallPlan -Rules $transactionRules)
        $cases = @(
            @{ n = 'de tweede regel maken lukt niet'; f = @{ 'NewRule:rise-b-sys' = $true }; p = 'regel maken kan niet' },
            @{ n = 'een vreemde regel is niet weg te halen en niet uit te zetten'; f = @{ 'RemoveRule:vast-1' = $true; 'DisableRule:vast-1' = $true }; p = 'Er blijven 1 regels staan.*vast-1' },
            @{ n = 'het profiel Private kan niet dicht (Domain is al dicht)'; f = @{ 'SetProfile:Private' = $true }; p = 'profiel kan niet' }
        )
        foreach ($case in $cases) {
            $state = New-FakeFirewall
            $state.FailOn = $case.f
            $before = Get-FakeState $state
            $thrown = $null
            try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $verifyOk -Path $path) }
            catch { $thrown = $_.Exception.Message }
            Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-apply-failed: ')) "$($case.n): firewall-apply-failed (kreeg: $thrown)"
            Assert-True ($thrown -match $case.p) "$($case.n): de oorspronkelijke fout staat erin (kreeg: $thrown)"
            Assert-True ($thrown.EndsWith('(de firewall is teruggedraaid)')) "$($case.n): teruggedraaid"
            Assert-Equal $before (Get-FakeState $state) "$($case.n): de firewall is precies zoals voor de transactie"
            Assert-True (-not (Test-Path -LiteralPath $path)) "$($case.n): de momentopname is opgeruimd"
        }
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: een import die regels samenvoegt laat niets van RISE achter; de eerdere staat (ook met regels van RISE en dicht) komt terug' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $plan = @(Get-RiseFirewallPlan -Rules $transactionRules)
        $failing = { [pscustomobject]@{ Ok = $false; Code = 'firewall-agent-unreachable'; Detail = 'wireserver-80=blocked' } }

        $merge = New-FakeFirewall
        $merge.ImportMerges = $true
        $before = Get-FakeState $merge
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $merge -Plan $plan -Verify $failing -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($thrown -match 'teruggedraaid') 'teruggedraaid'
        Assert-Equal $before (Get-FakeState $merge) 'ook als de import samenvoegt: de regels van RISE van deze transactie zijn weg, de vreemde regels terug'

        # Een tweede toepassing op een VM die al dicht is, met regels van een vorige geslaagde keer: die staat komt terug.
        $again = New-FakeFirewall -Rules @('rise-a-service', 'rise-b-sys', 'rise-oud') -Outbound 'Block'
        $again.ImportMerges = $true
        $beforeAgain = Get-FakeState $again
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $again -Plan $plan -Verify $failing -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($thrown -match 'teruggedraaid') 'teruggedraaid bij een tweede toepassing'
        Assert-Equal $beforeAgain (Get-FakeState $again) 'de eerdere regels van RISE (ook rise-oud) en de standaardactie blijven'
        Assert-True ($again.Rules.Contains('rise-oud')) 'een regel van RISE die er voor de momentopname al was, wordt niet weggehaald'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: de momentopname mislukt voordat er iets verandert; mislukt het terugzetten, dan gaat uitgaand toch open' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $plan = @(Get-RiseFirewallPlan -Rules $transactionRules)

        $state = New-FakeFirewall
        $state.ExportFails = $true
        $before = Get-FakeState $state
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $verifyOk -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-apply-failed: de momentopname van de firewall mislukte')) "de momentopname mislukt (kreeg: $thrown)"
        Assert-Equal 'Export,Discard' ($state.Log -join ',') 'er is niets aangeraakt voordat de momentopname lukte'
        Assert-Equal $before (Get-FakeState $state) 'de firewall is niet veranderd'

        $failing = { [pscustomobject]@{ Ok = $false; Code = 'firewall-agent-unreachable'; Detail = 'wireserver-80=blocked' } }
        $state = New-FakeFirewall
        $state.ImportFails = $true
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $failing -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-rollback-failed: firewall-agent-unreachable (wireserver-80=blocked)')) "het terugzetten mislukt (kreeg: $thrown)"
        Assert-True ($thrown -match 'terugzetten: netsh import kapot') 'de reden van het terugzetten staat erin'
        Assert-True ($thrown.EndsWith('uitgaand weer open')) 'uitgaand is toch open gezet'
        foreach ($name in 'Domain', 'Private', 'Public') { Assert-Equal 'Allow' $state.Profiles[$name].DefaultOutboundAction "uitgaand is open op $name" }
        Assert-True (Test-Path -LiteralPath $path) 'de momentopname blijft staan voor onderzoek als het terugzetten mislukte'

        # Lukt ook het openzetten niet, dan staat dat in de melding.
        $state = New-FakeFirewall
        $state.ImportFails = $true
        $state.FailOn = @{ 'SetProfile:Public' = $true }
        Remove-Item -LiteralPath $path -Force
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $failing -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($thrown -match 'firewall-rollback-failed' -and $thrown.EndsWith('uitgaand openzetten mislukte voor 1 profielen')) "ook het openzetten mislukt (kreeg: $thrown)"
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: de trefwoorden komen voor de regels; bij een fout gaan alleen de trefwoorden weg die dit plan maakte' -Action {
    $workspace = New-TestWorkspace
    try {
        $path = Join-Path $workspace 'before.wfw'
        $rules = @(
            [pscustomobject]@{ name = 'rise-h-sites'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('a.example.nl', 'b.example.nl'); remotePorts = @(443); program = 'C:\Program Files\App\app.exe' }
        )
        $resolver = New-Resolver -Map @{ 'a.example.nl' = @('93.184.216.34'); 'b.example.nl' = @('93.184.216.35') } -Calls (New-Object System.Collections.Generic.List[string])
        $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
        $idA = Get-RiseKeywordId -HostName 'a.example.nl'
        $idB = Get-RiseKeywordId -HostName 'b.example.nl'

        $state = New-FakeFirewall
        $lines = Invoke-FakeTransaction -State $state -Plan $plan -Verify $verifyOk -Path $path
        Assert-Equal 'Export|NewKeyword a.example.nl|NewKeyword b.example.nl|New rise-h-sites|Remove Core Networking - DNS|Remove Remote Desktop (TCP-In)|Remove vast-1|SetProfile Domain uitgaand=Block|SetProfile Private uitgaand=Block|SetProfile Public uitgaand=Block|Discard' ($state.Log -join '|') 'volgorde: momentopname, trefwoorden, regels, vreemde regels weg, profielen dicht'
        Assert-Equal (($idA, $idB | Sort-Object) -join ',') (($state.Keywords | Sort-Object) -join ',') 'de trefwoorden staan er na een geslaagde transactie'
        Assert-True (@($lines | Where-Object { $_ -like 'gedaan: Maak trefwoord *' }).Count -eq 2) 'twee trefwoorden staan als gedaan in de uitvoer'

        # Een fout bij het dichtzetten: de twee nieuwe trefwoorden gaan weg; een trefwoord dat er voor de transactie al was, blijft.
        $state = New-FakeFirewall
        $state.Keywords.Add($idA)
        $state.FailOn = @{ 'SetProfile:Private' = $true }
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $verifyOk -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-apply-failed: ') -and $thrown.EndsWith('(de firewall is teruggedraaid)')) "teruggedraaid (kreeg: $thrown)"
        Assert-Equal $idA (($state.Keywords | Sort-Object) -join ',') 'alleen het trefwoord dat er al was blijft; het nieuwe trefwoord van dit plan is weg'
        Assert-Equal 2 @($state.Log | Where-Object { $_ -like 'RemoveKeyword *' }).Count 'het trefwoord dat er al was is vervangen (zelfde ID) en het nieuwe trefwoord van dit plan is opgeruimd'

        # Een trefwoord dat niet te maken is, stopt het plan met de code van de firewall en zet alles terug.
        $state = New-FakeFirewall
        $state.FailOn = @{ 'NewKeyword:b.example.nl' = $true }
        $before = Get-FakeState $state
        $thrown = $null
        try { [void] (Invoke-FakeTransaction -State $state -Plan $plan -Verify $verifyOk -Path $path) } catch { $thrown = $_.Exception.Message }
        Assert-True ($null -ne $thrown -and $thrown.StartsWith('firewall-apply-failed: ') -and $thrown -match 'trefwoord maken kan niet') "de fout van het trefwoord (kreeg: $thrown)"
        Assert-Equal $before (Get-FakeState $state) 'de regels en de profielen zijn zoals voor de transactie'
        Assert-Equal 0 $state.Keywords.Count 'het trefwoord dat wel lukte is opgeruimd'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Transactie: de codes van een mislukte firewall zijn een vaste lijst die RiseVm en apply-profile delen' -Action {
    $codes = $module.NewBoundScriptBlock({ $script:RiseFirewallFailureCodes })
    $known = @(& $codes)
    Assert-Equal 'firewall-agent-unreachable,firewall-apply-failed,firewall-dns-unreachable,firewall-keyword-empty,firewall-rollback-failed' (($known | Sort-Object) -join ',') 'de vijf codes'
    foreach ($code in $known) { Assert-True ($code -cmatch '^[a-z0-9-]{1,48}$') "de code $code past in de staat van de eerste start" }
    $codeOf = $module.NewBoundScriptBlock({ param($Message) Get-RiseFirewallFailureCode -Message $Message })
    Assert-Equal 'firewall-agent-unreachable' (& $codeOf 'firewall-agent-unreachable: wireserver-80=blocked') 'een code met uitleg'
    Assert-Equal 'firewall-dns-unreachable' (& $codeOf 'firewall-dns-unreachable') 'een kale code'
    Assert-Equal 'firewall-apply-failed' (& $codeOf 'iets anders') 'een andere fout is apply-failed'
    Assert-Equal 'firewall-apply-failed' (& $codeOf 'firewall-agent-unreachable-nogiets') 'een code die er alleen op lijkt'
    Assert-Equal 'firewall-apply-failed' (& $codeOf $null) 'geen melding'
}

Invoke-ImageTest -Name 'Geen gewone test van dit onderdeel past een firewall toe: -Apply staat alleen in de live-tests' -Action {
    $own = @(Get-ChildItem -LiteralPath $PSScriptRoot -File | Where-Object { $_.Name -like 'Test-RisePolicy*.vm.ps1' -or $_.Name -like 'Test-Settings*.ps1' })
    Assert-True ($own.Count -ge 3) 'de eigen testbestanden worden gevonden'
    foreach ($file in $own) {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "geen syntaxfouten in $($file.Name)"
        foreach ($command in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            if ($command.GetCommandName() -cne 'Invoke-RiseFirewallPlan') { continue }
            $parameters = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $splatted = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted })
            Assert-Equal 0 $splatted.Count "$($file.Name): Invoke-RiseFirewallPlan krijgt zijn parameters niet via splatting"
            $applies = @($parameters | Where-Object { 'Apply'.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) })
            Assert-Equal 0 $applies.Count "$($file.Name) past een firewallplan toe"
        }
    }
}

Write-TestSummary
