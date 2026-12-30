Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'LiveFirewallPlan.ps1')

# Meet of de firewallregels van RISE echt zo worden aangemaakt als het plan zegt. Alleen de
# regelstappen (RemoveRiseRules, CreateKeyword en CreateRule) worden toegepast, via -OnlySteps. Het dichtzetten
# van de profielen en het weghalen van vreemde regels draait hier nooit: dat breekt de runner.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

$firewallDirectory = Join-Path (Get-ImageRoot) 'policy\firewall'

function Write-Measurement {
    param([string] $Text)
    ('METING: ' + $Text) | Out-Host
}

function Get-LiveProfileSnapshot {
    return @(Get-NetFirewallProfile -All | Sort-Object -Property Name | ForEach-Object {
            '{0}: enabled={1} in={2} out={3}' -f $_.Name, $_.Enabled, $_.DefaultInboundAction, $_.DefaultOutboundAction
        })
}

function Get-LiveForeignRuleName {
    return @(Get-NetFirewallRule | Where-Object { $_.Name -notlike 'rise-*' } | ForEach-Object { [string] $_.Name })
}

function Get-LiveRiseRuleName {
    return @(Get-NetFirewallRule -Name 'rise-*' -ErrorAction SilentlyContinue | ForEach-Object { [string] $_.Name } | Sort-Object)
}

function ConvertTo-LiveAddress {
    param($Values)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($value in @($Values)) {
        $text = ([string] $value).Trim().ToLowerInvariant()
        if ($text -eq '' -or $text -eq 'any') { continue }
        if ($text -match '^(\d+\.\d+\.\d+\.\d+)/(\d+\.\d+\.\d+\.\d+)$') {
            $prefix = 0
            foreach ($octet in $Matches[2].Split('.')) {
                $number = [int] $octet
                while ($number -gt 0) { $prefix += ($number -band 1); $number = $number -shr 1 }
            }
            $text = $Matches[1] + '/' + $prefix
        }
        if ($text -match '^(\d+\.\d+\.\d+\.\d+)/32$') { $text = $Matches[1] }
        $result.Add($text)
    }
    return @($result | Sort-Object)
}

function ConvertTo-LivePort {
    param($Values)
    $result = New-Object System.Collections.Generic.List[string]
    foreach ($value in @($Values)) {
        $text = ([string] $value).Trim()
        if ($text -eq '' -or $text -eq 'Any') { continue }
        $result.Add($text)
    }
    return @($result | Sort-Object { [int] $_ })
}

function Test-LiveRule {
    param($Step)

    $problems = New-Object System.Collections.Generic.List[string]
    $name = [string] $Step.Name
    $rules = @(Get-NetFirewallRule -Name $name -ErrorAction SilentlyContinue)
    if ($rules.Count -ne 1) { return @("${name}: er zijn $($rules.Count) regels met deze naam") }
    $rule = $rules[0]
    $service = $rule | Get-NetFirewallServiceFilter
    $application = $rule | Get-NetFirewallApplicationFilter
    $port = $rule | Get-NetFirewallPortFilter
    $address = $rule | Get-NetFirewallAddressFilter
    $security = $rule | Get-NetFirewallSecurityFilter
    $keywordProperty = $Step.PSObject.Properties['RemoteKeywordId']
    $stepKeywords = @()
    if ($null -ne $keywordProperty) { $stepKeywords = @($keywordProperty.Value) }

    $same = {
        param([string] $What, $Expected, $Actual)
        if (([string] $Expected) -ine ([string] $Actual)) { $problems.Add("${name}: $What is '$Actual', verwacht '$Expected'") }
    }
    $expectedService = 'Any'
    if (-not [string]::IsNullOrEmpty([string] $Step.Service)) { $expectedService = [string] $Step.Service }
    $expectedProgram = 'Any'
    if (-not [string]::IsNullOrEmpty([string] $Step.Program)) { $expectedProgram = [string] $Step.Program }

    & $same 'DisplayName' $Step.DisplayName $rule.DisplayName
    & $same 'Description' $Step.Description $rule.Description
    & $same 'Direction' $Step.Direction $rule.Direction
    & $same 'Action' $Step.Action $rule.Action
    & $same 'Enabled' $Step.Enabled $rule.Enabled
    & $same 'Profile' $Step.Profile $rule.Profile
    # Een regel met trefwoorden zonder adressen wordt niet afgedwongen: wat Windows daarover meldt (PrimaryStatus, EnforcementStatus) is gemeten, geen eis.
    if ($stepKeywords.Count -gt 0) {
        Write-Measurement ("regel {0}: PrimaryStatus='{1}' EnforcementStatus='{2}'" -f $name, $rule.PrimaryStatus, (@($rule.PSObject.Properties['EnforcementStatus'] | ForEach-Object { $_.Value }) -join ','))
    }
    else {
        & $same 'PrimaryStatus' 'OK' $rule.PrimaryStatus
    }
    & $same 'Service' $expectedService $service.Service
    & $same 'Program' $expectedProgram $application.Program
    & $same 'Protocol' $Step.Protocol $port.Protocol
    & $same 'LocalPort' 'Any' (@($port.LocalPort) -join ',')
    & $same 'LocalAddress' 'Any' (@($address.LocalAddress) -join ',')
    # De lokale gebruiker (SYSTEM bij de platformregels) wordt als SID-lijst vergeleken: Windows schrijft de SDDL anders dan RISE.
    $expectedUser = 'Any'
    if (-not [string]::IsNullOrEmpty([string] $Step.LocalUser)) { $expectedUser = (@(Get-RiseFirewallUserSid -Value ([string] $Step.LocalUser)) -join ',') }
    $actualUser = 'Any'
    if (-not [string]::IsNullOrEmpty([string] $security.LocalUser) -and ([string] $security.LocalUser) -ine 'Any') { $actualUser = (@(Get-RiseFirewallUserSid -Value ([string] $security.LocalUser)) -join ',') }
    & $same 'LocalUser' $expectedUser $actualUser
    if (-not [string]::IsNullOrEmpty([string] $Step.LocalUser)) {
        Write-Measurement ("regel {0}: LocalUser staat in het plan als '{1}' en wordt door Windows teruggegeven als '{2}'" -f $name, $Step.LocalUser, $security.LocalUser)
    }
    & $same 'RemoteUser' 'Any' $security.RemoteUser

    $expectedPorts = (@(ConvertTo-LivePort $Step.RemotePort) -join ',')
    $actualPorts = (@(ConvertTo-LivePort $port.RemotePort) -join ',')
    & $same 'RemotePort' $expectedPorts $actualPorts
    $expectedAddresses = (@(ConvertTo-LiveAddress $Step.RemoteAddress) -join ',')
    $actualAddresses = (@(ConvertTo-LiveAddress $address.RemoteAddress) -join ',')
    # Een regel met trefwoorden heeft in het plan alleen de vaste adressen (de adressen van de trefwoorden vult Windows zelf): wat de
    # adresfilter van zo'n regel laat zien is gemeten, geen eis (Live-FirewallKeywords meet de rest).
    if ($stepKeywords.Count -gt 0) {
        Write-Measurement ("regel {0}: trefwoorden in het plan {1}; de adresfilter geeft RemoteAddress='{2}'" -f $name, ($stepKeywords -join ','), $actualAddresses)
    }
    else {
        & $same 'RemoteAddress' $expectedAddresses $actualAddresses
    }

    $active = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name $name -ErrorAction SilentlyContinue)
    if ($active.Count -ne 1) { $problems.Add("${name}: de actieve opslag heeft $($active.Count) regels met deze naam") }
    return $problems.ToArray()
}

$rules = @(Get-RiseFirewallRules -Directory $firewallDirectory)
$rules += @(Get-RiseEdgeFirewallRules -Sites @('exam.example.nl', 'docs.example.nl'))

# Een nepresolver met adressen uit 10.200.0.0/16: de regels worden alleen aangemaakt, niet gebruikt.
$fakeAddresses = @{}
$number = 0
foreach ($hostName in @($rules | ForEach-Object { $_.hosts } | Sort-Object -Unique)) {
    $number++
    $fakeAddresses[[string] $hostName] = @(('10.200.{0}.1' -f $number), ('10.200.{0}.2' -f $number))
}
$resolver = { param($HostName) return $fakeAddresses[$HostName] }.GetNewClosure()

$plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
# De trefwoorden van de firewall (dynamic keywords) zijn op een runner (Windows Server) niet vanzelfsprekend: zijn ze er niet, dan krijgen de regels met een host
# hier de nepadressen als vaste adressen en zijn de regels met trefwoorden NIET GEMETEN (Live-FirewallKeywords meet ze apart).
$keywordSupport = Test-LiveKeywordSupport
Write-Measurement ('trefwoorden van de firewall beschikbaar op deze runner: ' + $keywordSupport)
$ruleSteps = @($plan | Where-Object { @('RemoveRiseRules', 'CreateKeyword', 'CreateRule') -ccontains $_.Operation })
if (-not $keywordSupport) { $ruleSteps = ConvertTo-LiveLiteralPlan -Plan $ruleSteps -Addresses $fakeAddresses }
$createSteps = @($ruleSteps | Where-Object { $_.Operation -ceq 'CreateRule' })
$keywordSteps = @($ruleSteps | Where-Object { $_.Operation -ceq 'CreateKeyword' })
$removeStep = @($ruleSteps | Where-Object { $_.Operation -ceq 'RemoveRiseRules' })

$profilesBefore = @(Get-LiveProfileSnapshot)
$foreignBefore = @(Get-LiveForeignRuleName)
$riseBefore = @(Get-LiveRiseRuleName)
Write-Measurement ("start: profielen {0}; {1} vreemde regels; {2} regels van RISE" -f ($profilesBefore -join ' | '), $foreignBefore.Count, $riseBefore.Count)
Write-Measurement ("het plan heeft {0} stappen; {1} regelstappen worden toegepast ({2} regels)" -f $plan.Count, $ruleSteps.Count, $createSteps.Count)
foreach ($serviceName in @($createSteps | ForEach-Object { $_.Service } | Where-Object { $_ } | Sort-Object -Unique)) {
    $found = @(Get-Service -Name $serviceName -ErrorAction SilentlyContinue).Count -gt 0
    Write-Measurement ("service {0} bestaat op de runner: {1}" -f $serviceName, $found)
}

try {
    Invoke-ImageTest -Name 'Live: het plan voor de firewall bevat ook de stappen die hier nooit draaien, en die zijn eruit gehaald' -Action {
        $closing = @($plan | Where-Object { @('SetProfile', 'RemoveForeignRules') -ccontains $_.Operation })
        Assert-Equal 4 $closing.Count 'drie profielen en het weghalen van vreemde regels staan in het plan'
        Assert-Equal 0 @($ruleSteps | Where-Object { @('SetProfile', 'RemoveForeignRules') -ccontains $_.Operation }).Count 'de regelstappen bevatten ze niet'
        Assert-True ($createSteps.Count -ge 13) 'de regels van base.json en de Edge-regel'
        Assert-Equal 1 $removeStep.Count 'een stap die de regels van RISE weghaalt'
        Assert-Equal 0 $riseBefore.Count 'er zijn nog geen regels van RISE'
        $text = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
        Assert-Equal $ruleSteps.Count $text.Count 'het plan wordt eerst alleen getoond'
        foreach ($line in $text) { ('plan: ' + $line) | Out-Host }
    }

    Invoke-ImageTest -Name 'Live: -OnlySteps past de regelstappen toe en weigert het dichtzetten, ook op de runner' -Action {
        Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $plan -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule' } -Pattern 'Er is niets toegepast' -Message 'het volledige plan wordt geweigerd'
        Assert-Equal 0 @(Get-LiveRiseRuleName).Count 'na de weigering is er niets aangemaakt'

        $lines = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -Apply -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
        Assert-Equal $ruleSteps.Count $lines.Count 'een regel per stap'
        foreach ($line in $lines) { Assert-True ($line.StartsWith('gedaan: ')) "stap is gedaan: $line" }
        Assert-Equal $createSteps.Count @(Get-LiveRiseRuleName).Count 'er zijn precies zoveel regels als regelstappen'
    }

    Invoke-ImageTest -Name 'Live: elke regel is precies zo aangemaakt als het plan zegt' -Action {
        $problems = New-Object System.Collections.Generic.List[string]
        foreach ($step in $createSteps) {
            foreach ($problem in @(Test-LiveRule -Step $step)) { $problems.Add($problem) }
        }
        foreach ($step in $createSteps) {
            Write-Measurement ("regel {0}: service={1} programma={2} gebruiker={3} {4} {5} poort={6} adressen={7}" -f $step.Name, $step.Service, $step.Program, $step.LocalUser, $step.Direction, $step.Protocol, (@($step.RemotePort) -join ','), @($step.RemoteAddress).Count)
        }
        if ($problems.Count -gt 0) {
            foreach ($problem in $problems) { ('MISMATCH: ' + $problem) | Out-Host }
            throw "$($problems.Count) verschillen tussen het plan en de aangemaakte regels."
        }
        $names = @(Get-LiveRiseRuleName)
        $expected = @($createSteps | ForEach-Object { [string] $_.Name } | Sort-Object)
        Assert-Equal ($expected -join ',') ($names -join ',') 'precies de regels van het plan, niet meer en niet minder'
    }

    Invoke-ImageTest -Name 'Live: de profielen en de vreemde regels zijn niet veranderd' -Action {
        Assert-Equal ($profilesBefore -join ' | ') (@(Get-LiveProfileSnapshot) -join ' | ') 'de profielen (aan, standaardacties) zijn gelijk gebleven'
        $after = @(Get-LiveForeignRuleName)
        $missing = @($foreignBefore | Where-Object { $after -notcontains $_ })
        if ($missing.Count -gt 0) { $missing | Select-Object -First 10 | ForEach-Object { ('MISMATCH: vreemde regel weg: ' + $_) | Out-Host } }
        Assert-Equal 0 $missing.Count 'geen vreemde regel is verwijderd'
        $added = @($after | Where-Object { $foreignBefore -notcontains $_ })
        Write-Measurement ("vreemde regels: {0} voor, {1} na, {2} erbij van andere processen" -f $foreignBefore.Count, $after.Count, $added.Count)
    }

    Invoke-ImageTest -Name 'Live: een tweede toepassing geeft dezelfde regels, zonder dubbelen' -Action {
        $before = @(Get-LiveRiseRuleName)
        $lines = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -Apply -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
        Assert-Equal $ruleSteps.Count $lines.Count 'een regel per stap'
        $after = @(Get-LiveRiseRuleName)
        Assert-Equal ($before -join ',') ($after -join ',') 'dezelfde regels na een tweede toepassing'
        $problems = @($createSteps | ForEach-Object { Test-LiveRule -Step $_ })
        if ($problems.Count -gt 0) { $problems | ForEach-Object { ('MISMATCH: ' + $_) | Out-Host } }
        Assert-Equal 0 $problems.Count 'de regels kloppen nog steeds'
    }

    Invoke-ImageTest -Name 'Live: alleen de stap RemoveRiseRules haalt alle regels van RISE weg en niets anders' -Action {
        $lines = @(Invoke-RiseFirewallPlan -Plan $removeStep -Apply -OnlySteps 'RemoveRiseRules')
        Assert-Equal 1 $lines.Count 'een stap'
        Assert-Equal 0 @(Get-LiveRiseRuleName).Count 'geen regels van RISE meer'
        $after = @(Get-LiveForeignRuleName)
        Assert-Equal 0 @($foreignBefore | Where-Object { $after -notcontains $_ }).Count 'de vreemde regels zijn er nog'
    }

    Invoke-ImageTest -Name 'Live: met -WhatIf wordt niets aangemaakt' -Action {
        $lines = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -Apply -WhatIf -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
        Assert-Equal $ruleSteps.Count $lines.Count 'een regel per stap'
        foreach ($line in $lines) { Assert-True ($line.StartsWith('overgeslagen: ')) "stap is overgeslagen: $line" }
        Assert-Equal 0 @(Get-LiveRiseRuleName).Count 'er is niets aangemaakt'
    }
}
finally {
    Get-NetFirewallRule -Name 'rise-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    foreach ($keywordStep in @($keywordSteps)) {
        try { Remove-NetFirewallDynamicKeywordAddress -Id ([string] $keywordStep.Id) -ErrorAction Stop } catch { Write-Verbose 'trefwoord was er niet meer' }
    }
}

Invoke-ImageTest -Name 'Live: na het opruimen is er geen regel van RISE meer en zijn de profielen gelijk' -Action {
    Assert-Equal 0 @(Get-LiveRiseRuleName).Count 'geen regels van RISE'
    Assert-Equal ($profilesBefore -join ' | ') (@(Get-LiveProfileSnapshot) -join ' | ') 'de profielen'
    if ($keywordSupport) {
        $table = Get-RiseKeywordTable
        $ids = @($keywordSteps | ForEach-Object { ([string] $_.Id).ToUpperInvariant() })
        $left = New-Object System.Collections.Generic.List[string]
        foreach ($row in $table) { if ($ids -ccontains ([string] $row.Id)) { [void] $left.Add([string] $row.Keyword) } }
        Assert-Equal 0 $left.Count ('geen trefwoorden van RISE meer: ' + ($left -join ','))
    }
}

Write-TestSummary
