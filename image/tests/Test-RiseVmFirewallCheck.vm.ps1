Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RisePolicy.psm1')

# De controle na het dichtzetten van de firewall (Test-RiseAgentReachable) met vervangers voor het verkeer: de tests
# raken het netwerk niet. De echte controle (TcpClient als SYSTEM) draait in de live-test Live-Firewall-Closing.vm.ps1 en op
# de VM zelf.
function New-FakeNetwork {
    param([hashtable] $Connect = @{}, [hashtable] $Resolve = @{}, [string] $DefaultConnect = 'connected', $DefaultResolve = 2)
    $state = @{ Connects = (New-Object System.Collections.Generic.List[string]); Resolves = (New-Object System.Collections.Generic.List[string]); Sleeps = (New-Object System.Collections.Generic.List[int]); Timeouts = (New-Object System.Collections.Generic.List[int]) }
    $state['Connector'] = {
        param($Address, $Port, $Timeout)
        $key = $Address + ':' + $Port
        [void] $state.Connects.Add($key)
        [void] $state.Timeouts.Add([int] $Timeout)
        if ($Connect.ContainsKey($key)) {
            $plan = @($Connect[$key])
            $index = @($state.Connects | Where-Object { $_ -ceq $key }).Count - 1
            if ($index -ge $plan.Count) { $index = $plan.Count - 1 }
            $answer = $plan[$index]
            if ($answer -is [scriptblock]) { return (& $answer) }
            return $answer
        }
        return $DefaultConnect
    }.GetNewClosure()
    $state['Resolver'] = {
        param($Name, $Timeout)
        [void] $state.Resolves.Add($Name)
        if ($Resolve.ContainsKey($Name)) {
            $answer = $Resolve[$Name]
            if ($answer -is [scriptblock]) { return (& $answer) }
            return $answer
        }
        return $DefaultResolve
    }.GetNewClosure()
    $state['Sleep'] = { param($Seconds) [void] $state.Sleeps.Add([int] $Seconds) }.GetNewClosure()
    return $state
}

function Invoke-Reachable {
    param($Network, [hashtable] $Extra = @{})
    $arguments = @{ Connector = $Network.Connector; Resolver = $Network.Resolver; Sleep = $Network.Sleep }
    foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
    return (Test-RiseAgentReachable @arguments)
}

Invoke-ImageTest -Name 'Firewall-controle: de WireServer (TCP 80 en 32526) en DNS bereikbaar is gelukt; de metadata-service wordt maar een keer geprobeerd' -Action {
    $network = New-FakeNetwork
    $result = Invoke-Reachable -Network $network
    Assert-True $result.Ok ('gelukt: ' + $result.Detail)
    Assert-True ($null -eq $result.Code) 'geen foutcode'
    Assert-Equal 'wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok' $result.Detail 'het detail noemt elke controle'
    Assert-Equal '168.63.129.16:80,168.63.129.16:32526,169.254.169.254:80' ($network.Connects -join ',') 'elke verbinding een keer'
    Assert-Equal 'login.microsoftonline.com' ($network.Resolves -join ',') 'een naam opgelost'
    Assert-Equal 0 $network.Sleeps.Count 'niet gewacht'
    Assert-True (@($network.Timeouts | Where-Object { $_ -ne 3000 }).Count -eq 0) 'met de standaardtime-out van 3 seconden'
    Assert-Equal 4 @($result.Checks).Count 'vier controles'
    Assert-True (@($result.Checks | Where-Object { $_.Attempts -ne 1 }).Count -eq 0) 'elk in een poging'
}

Invoke-ImageTest -Name 'Firewall-controle: een geblokkeerde WireServer geeft firewall-agent-unreachable na een paar pogingen met korte wachttijd' -Action {
    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @('blocked') }
    $result = Invoke-Reachable -Network $network
    Assert-True (-not $result.Ok) 'mislukt'
    Assert-Equal 'firewall-agent-unreachable' $result.Code 'de code'
    Assert-True ($result.Detail.Contains('wireserver-80=blocked')) ('de reden staat in het detail: ' + $result.Detail)
    Assert-True ($result.Detail.Contains('wireserver-32526=ok; dns=ok')) 'wat wel werkt blijft zichtbaar'
    Assert-Equal 3 @($network.Connects | Where-Object { $_ -ceq '168.63.129.16:80' }).Count 'drie pogingen'
    Assert-Equal '2,2' ($network.Sleeps -join ',') 'twee keer twee seconden gewacht'
    Assert-Equal 3 (@($result.Checks | Where-Object { $_.Name -eq 'wireserver-80' })[0]).Attempts 'het aantal pogingen staat in het resultaat'

    $network = New-FakeNetwork -Connect @{ '168.63.129.16:32526' = @('timeout') }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-agent-unreachable' $result.Code 'poort 32526 telt ook'
    Assert-True ($result.Detail.Contains('wireserver-32526=timeout')) 'met de reden timeout'

    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @({ throw 'kapot' }) }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-agent-unreachable' $result.Code 'een uitzondering in de verbinding telt als mislukt'
    Assert-True ($result.Detail.Contains('wireserver-80=fout')) 'en wordt als fout gemeld'
}

Invoke-ImageTest -Name 'Firewall-controle: een tijdelijke storing die binnen de pogingen herstelt, telt als gelukt' -Action {
    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @('timeout', 'socket-10060', 'connected') }
    $result = Invoke-Reachable -Network $network
    Assert-True $result.Ok ('gelukt bij de derde poging: ' + $result.Detail)
    Assert-Equal 3 (@($result.Checks | Where-Object { $_.Name -eq 'wireserver-80' })[0]).Attempts 'drie pogingen'
    Assert-Equal '2,2' ($network.Sleeps -join ',') 'twee keer gewacht'

    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @('blocked') }
    $result = Invoke-Reachable -Network $network -Extra @{ Attempts = 1 }
    Assert-Equal 'firewall-agent-unreachable' $result.Code 'een poging is genoeg om te mislukken'
    Assert-Equal 0 $network.Sleeps.Count 'zonder wachttijd bij een poging'

    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @('blocked') }
    $result = Invoke-Reachable -Network $network -Extra @{ Attempts = 4; WaitSeconds = 5; TimeoutMilliseconds = 1500 }
    Assert-Equal 4 @($network.Connects | Where-Object { $_ -ceq '168.63.129.16:80' }).Count 'het aantal pogingen is instelbaar'
    Assert-Equal '5,5,5' ($network.Sleeps -join ',') 'en de wachttijd'
    Assert-True (@($network.Timeouts | Where-Object { $_ -ne 1500 }).Count -eq 0) 'en de time-out'
}

Invoke-ImageTest -Name 'Firewall-controle: DNS die niet werkt geeft firewall-dns-unreachable, behalve als de WireServer al faalt' -Action {
    $network = New-FakeNetwork -Resolve @{ 'login.microsoftonline.com' = 0 }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-dns-unreachable' $result.Code 'geen adressen'
    Assert-True ($result.Detail.Contains('dns=geen-adres-0')) ('met de reden: ' + $result.Detail)
    Assert-Equal 3 $network.Resolves.Count 'drie pogingen'

    $network = New-FakeNetwork -Resolve @{ 'login.microsoftonline.com' = 'timeout' }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-dns-unreachable' $result.Code 'een time-out'
    Assert-True ($result.Detail.Contains('dns=geen-adres-timeout')) 'met de reden'

    $network = New-FakeNetwork -Resolve @{ 'login.microsoftonline.com' = { throw 'naam onbekend' } }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-dns-unreachable' $result.Code 'een uitzondering'

    $network = New-FakeNetwork -Connect @{ '168.63.129.16:32526' = @('blocked') } -Resolve @{ 'login.microsoftonline.com' = 0 }
    $result = Invoke-Reachable -Network $network
    Assert-Equal 'firewall-agent-unreachable' $result.Code 'de agent gaat voor DNS'

    $network = New-FakeNetwork -Resolve @{ 'example.test' = 1 } -DefaultResolve 0
    $result = Invoke-Reachable -Network $network -Extra @{ DnsName = 'example.test' }
    Assert-True $result.Ok 'een andere naam is instelbaar'
}

Invoke-ImageTest -Name 'Firewall-controle: de metadata-service wordt gemeld maar houdt de firewall niet tegen; de adressen zijn instelbaar' -Action {
    $network = New-FakeNetwork -Connect @{ '169.254.169.254:80' = @('blocked') }
    $result = Invoke-Reachable -Network $network
    Assert-True $result.Ok ('de firewall mag dicht: ' + $result.Detail)
    Assert-True ($result.Detail.Contains('imds-80=blocked')) 'maar het detail meldt het wel'
    Assert-Equal 1 @($network.Connects | Where-Object { $_ -ceq '169.254.169.254:80' }).Count 'een poging, zonder wachttijd'
    Assert-Equal 1 (@($result.Checks | Where-Object { $_.Name -eq 'imds-80' })[0]).Attempts 'ook in het resultaat'

    $network = New-FakeNetwork
    $result = Invoke-Reachable -Network $network -Extra @{ WireServer = '192.0.2.1'; MetadataService = '192.0.2.2' }
    Assert-Equal '192.0.2.1:80,192.0.2.1:32526,192.0.2.2:80' ($network.Connects -join ',') 'andere adressen'
}

Invoke-ImageTest -Name 'Firewall-controle: het detail en de uitkomst blijven kort, ASCII en zonder gegevens van de VM' -Action {
    $network = New-FakeNetwork -Connect @{ '168.63.129.16:80' = @("slecht`r`nregel " + ('x' * 200)) }
    $result = Invoke-Reachable -Network $network
    Assert-True (-not $result.Ok) 'mislukt'
    foreach ($check in $result.Checks) { Assert-True (([string] $check.Detail).Length -le 40) 'elke reden is kort' }
    Assert-True ($result.Detail -cmatch '\A[\x20-\x7e]{1,400}\z') 'ASCII en niet te lang'
}

Invoke-ImageTest -Name 'Firewall-foutcodes: apply-profile, first-boot en het terugdraaien gebruiken dezelfde lijst' -Action {
    $policy = Get-Module -Name RisePolicy
    $vm = Get-Module -Name RiseVm
    Assert-True ($null -ne $policy -and $null -ne $vm) 'beide modules zijn geladen'
    $policyCodes = @(& $policy { $script:RiseFirewallFailureCodes })
    $vmCodes = @(& $vm { $script:RiseApplyProfileFailureCodes.GetEnumerator() | Sort-Object Name | ForEach-Object { $_.Value } })
    Assert-Equal 4 $policyCodes.Count 'vier codes in het beleid'
    Assert-Equal (($policyCodes | Sort-Object) -join ',') (($vmCodes | Sort-Object) -join ',') 'dezelfde codes in apply-profile en first-boot'
    foreach ($code in $policyCodes) {
        Assert-True ($code -cmatch '\A[a-z0-9-]{1,48}\z') "$code voldoet aan het patroon van de staat van de eerste start"
        $exit = Get-RiseApplyProfileExitCode -Code $code
        Assert-True ($exit -ge 21 -and $exit -le 24) "$code heeft een eigen afsluitcode"
        Assert-Equal $code (Get-RiseApplyProfileFailureCode -ExitCode $exit) "$code gaat heen en terug"
    }
    Assert-Equal 4 @($policyCodes | ForEach-Object { Get-RiseApplyProfileExitCode -Code $_ } | Sort-Object -Unique).Count 'elke code een eigen afsluitcode'
    Assert-Equal 'apply-profile-failed' (Get-RiseApplyProfileFailureCode -ExitCode 1) 'afsluitcode 1'
    Assert-Equal 'apply-profile-failed' (Get-RiseApplyProfileFailureCode -ExitCode 0) 'afsluitcode 0 is geen firewallcode'
    Assert-Equal 1 (Get-RiseApplyProfileExitCode -Code 'onbekend') 'een onbekende code geeft afsluitcode 1'
    Assert-Equal 1 (Get-RiseApplyProfileExitCode -Code 'FIREWALL-AGENT-UNREACHABLE') 'hoofdletters tellen'
}

Write-TestSummary
