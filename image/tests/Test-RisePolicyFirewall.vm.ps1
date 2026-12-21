Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1 en (via Test-SettingsHosts.ps1) in PowerShell 7.
# Het past nooit een firewall toe: alleen plannen, en de stappen via een nepbackend.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
$module = Get-Module -Name RisePolicy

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
                '{ "name": "rise-a1", "action": "Allow", "direction": "Outbound", "protocol": "Any", "service": "Dhcp" }'))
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
        Write-RuleFile $packs 'word.json' (New-RuleDocument @('{ "name": "rise-word-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remotePorts": [443], "program": "C:\\Program Files\\Office\\WINWORD.EXE" }'))
        Write-RuleFile $packs 'excel.json' (New-RuleDocument @('{ "name": "rise-excel-1", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "remotePorts": [443], "program": "C:\\Program Files\\Office\\EXCEL.EXE" }'))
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
        $rule = '{ "name": "rise-dubbel", "action": "Allow", "direction": "Outbound", "protocol": "TCP", "service": "Dnscache" }'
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

# ---------------------------------------------------------------------------
# Het plan
# ---------------------------------------------------------------------------

Invoke-ImageTest -Name 'Plan: eerst de profielen op Block, dan de vreemde en eigen regels weg, dan de regels' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
    Assert-Equal 7 $plan.Count 'drie profielen, twee verwijderstappen en twee regels'
    Assert-Equal 'SetProfile,SetProfile,SetProfile,RemoveForeignRules,RemoveRiseRules,CreateRule,CreateRule' (($plan | ForEach-Object { $_.Operation }) -join ',') 'volgorde van de stappen'
    Assert-Equal 'Domain,Private,Public' (($plan[0..2] | ForEach-Object { $_.Name }) -join ',') 'alle drie de profielen'
    foreach ($step in $plan[0..2]) {
        Assert-Equal 'Block' $step.DefaultOutboundAction "uitgaand Block ($($step.Name))"
        Assert-Equal 'Block' $step.DefaultInboundAction "inkomend Block ($($step.Name))"
        Assert-Equal 'True' $step.Enabled "profiel aan ($($step.Name))"
    }
    Assert-Equal 'rise-*' $plan[3].Except 'alleen regels met rise- blijven'
    Assert-Equal '*' $plan[3].Name 'alle regels'
    Assert-Equal 'rise-*' $plan[4].Name 'eigen regels worden opnieuw gemaakt'
    Assert-Equal 'rise-a-service,rise-b-hosts' (($plan[5..6] | ForEach-Object { $_.Name }) -join ',') 'regels op naam, ongeacht de volgorde van de invoer'
}

Invoke-ImageTest -Name 'Plan: hosts worden omgezet met de resolver, adressen gesorteerd en uniek, poorten op getal' -Action {
    $calls = New-Object System.Collections.Generic.List[string]
    $plan = @(Get-RiseFirewallPlan -Rules $testRules -Resolver (New-Resolver -Map $testMap -Calls $calls))
    $byName = @{}
    foreach ($step in (Get-StepsOf $plan 'CreateRule')) { $byName[$step.Name] = $step }
    $hosts = $byName['rise-b-hosts']
    Assert-Equal '192.0.2.10,192.0.2.2,2001:db8::1,203.0.113.0/24' (Join-Values $hosts.RemoteAddress) 'adressen van de hosts en de vaste adressen, gesorteerd'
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
    Assert-Equal 'a.example.nl,b.example.nl' (($calls | Sort-Object) -join ',') 'elke host wordt een keer opgevraagd'
    Assert-Equal 2 $calls.Count 'de resolver wordt niet vaker aangeroepen'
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
    Assert-Equal 'SetProfile,SetProfile,SetProfile,RemoveForeignRules,RemoveRiseRules' (($plan | ForEach-Object { $_.Operation }) -join ',') 'alleen de vaste stappen'
    $dup = @($testRules[1], $testRules[1])
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules $dup } -Pattern 'twee keer' -Message 'dubbele naam'
    $bad = [pscustomobject]@{ name = 'allow-all'; action = 'Allow'; direction = 'Outbound'; protocol = 'Any'; service = 'Dnscache' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($bad) } -Pattern 'rise-' -Message 'naam zonder rise-'
    $open = [pscustomobject]@{ name = 'rise-open'; action = 'Allow'; direction = 'Outbound'; protocol = 'Any' }
    Assert-Throws -Action { Get-RiseFirewallPlan -Rules @($open) } -Pattern 'service of een programma' -Message 'toestemming zonder binding'
    $hashRule = @{ name = 'rise-hash'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; remotePorts = @(443); service = 'Dnscache' }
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
    Assert-Equal 'Warning,CreateRule,Warning,Warning,SkipRule' (($plan[5..9] | ForEach-Object { $_.Operation }) -join ',') 'waarschuwingen en overgeslagen regel'
    Assert-Equal 10 $plan.Count 'geen CreateRule voor de regel zonder adressen'
    Assert-Equal 'rise-half' $plan[6].Name 'de regel met een bekend adres blijft'
    Assert-Equal '192.0.2.1' (Join-Values $plan[6].RemoteAddress) 'alleen het bekende adres'
    Assert-True ($plan[5].Message -match 'weg\.example\.nl') 'waarschuwing noemt de host'
    Assert-True ($plan[7].Message -match 'DNS-fout voor de test') 'waarschuwing noemt de reden van de resolver'
    Assert-True ($plan[8].Message -match 'nul\.example\.nl') '0.0.0.0 telt als geen adres'
    Assert-Equal 'rise-none' $plan[9].Name 'de overgeslagen regel'
    $text = @(Invoke-RiseFirewallPlan -Plan $plan)
    Assert-True ($text[5].StartsWith('plan: Waarschuwing bij regel rise-half')) 'tekst van de waarschuwing'
    Assert-True ($text[9].StartsWith('plan: Sla regel rise-none over')) 'tekst van de overgeslagen regel'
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
        [pscustomobject]@{ name = 'rise-base'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; service = 'Dnscache' },
        [pscustomobject]@{ name = 'rise-word'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; program = 'C:\Office\WINWORD.EXE'; pack = 'word' },
        [pscustomobject]@{ name = 'rise-excel'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; program = 'C:\Office\EXCEL.EXE'; pack = 'excel' }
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
    Assert-Equal 'plan: Profiel Domain: Enabled=True, DefaultInboundAction=Block, DefaultOutboundAction=Block' $text[0] 'profiel'
    Assert-True ($text[3] -match "'rise-'") 'verwijder de vreemde regels'
    Assert-True ($text[4] -match "'rise-'") 'verwijder de eigen regels'
    Assert-Equal 'plan: Maak regel rise-a-service: Allow Outbound UDP naar 10.0.0.1 op poort 53 voor service Dnscache' $text[5] 'regel met service'
    Assert-True ($text[6].EndsWith('voor programma C:\Program Files\App\app.exe')) 'regel met programma'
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
    $backend = @{
        SetProfile = { param($Parameters) $captured.Add(@('Set-NetFirewallProfile', $Parameters)) }.GetNewClosure()
        GetRules = { @() }
        RemoveRule = { param($Rule) }
        DisableRule = { param($Rule) }
        NewRule = { param($Parameters) $captured.Add(@('New-NetFirewallRule', $Parameters)) }.GetNewClosure()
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
    foreach ($step in $steps) { & $run $step $backend }
    Assert-Equal 3 $captured.Count 'drie aanroepen vastgelegd'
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
