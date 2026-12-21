Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in Windows PowerShell 5.1 en (via Test-SettingsHosts.ps1) in PowerShell 7.
# Het past nooit een firewall toe. Het controleert de veilige route voor machines die open moeten
# blijven (-OnlySteps) en de live tests zelf, zonder ze te draaien.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
$module = Get-Module -Name RisePolicy
$modulePath = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1'
$liveDirectory = Join-Path (Get-ImageRoot) 'tests\live'

$rules = @(
    [pscustomobject]@{ name = 'rise-a-service'; action = 'Allow'; direction = 'Outbound'; protocol = 'UDP'; remoteAddresses = @('10.0.0.1'); remotePorts = @(53); service = 'Dnscache' },
    [pscustomobject]@{ name = 'rise-b-hosts'; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @('a.example.nl'); remotePorts = @(443); program = 'C:\Program Files\App\app.exe' }
)
$resolver = { param($HostName) return @('10.1.2.3') }
$nothingResolver = { param($HostName) return @() }

function Get-ScriptAst {
    param([string] $Path)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) { throw "Syntaxfout in ${Path}: $($errors[0].Message)" }
    return $ast
}

function Find-CommandAst {
    param($Ast)
    return @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
}

Invoke-ImageTest -Name 'OnlySteps: een plan met het dichtzetten van de profielen of het weghalen van vreemde regels wordt geweigerd' -Action {
    $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
    Assert-Equal 'SetProfile,SetProfile,SetProfile,RemoveForeignRules,RemoveRiseRules,CreateRule,CreateRule' (($plan | ForEach-Object { $_.Operation }) -join ',') 'het volledige plan heeft de stappen die de runner niet mag krijgen'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $plan -OnlySteps 'RemoveRiseRules', 'CreateRule' } -Pattern 'SetProfile \(Domain\).*Er is niets toegepast' -Message 'het volledige plan'
    $withoutProfiles = @($plan | Where-Object { $_.Operation -cne 'SetProfile' })
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $withoutProfiles -OnlySteps 'RemoveRiseRules', 'CreateRule' } -Pattern 'RemoveForeignRules \(\*\)' -Message 'zonder de profielen'
    $onlyForeign = @($plan | Where-Object { $_.Operation -ceq 'RemoveForeignRules' })
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $onlyForeign -OnlySteps 'CreateRule' } -Pattern 'RemoveForeignRules' -Message 'alleen het weghalen van vreemde regels'
}

Invoke-ImageTest -Name 'OnlySteps: een plan met alleen de toegestane stappen wordt getoond; een stap die niet genoemd is, wordt geweigerd' -Action {
    $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
    $ruleSteps = @($plan | Where-Object { @('RemoveRiseRules', 'CreateRule') -ccontains $_.Operation })
    Assert-Equal 3 $ruleSteps.Count 'een verwijderstap en twee regels'
    $text = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'RemoveRiseRules', 'CreateRule')
    Assert-Equal 3 $text.Count 'een regel per stap'
    foreach ($line in $text) { Assert-True ($line.StartsWith('plan: ')) "zonder de schakelaar om toe te passen wordt alleen getoond: $line" }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'CreateRule' } -Pattern 'RemoveRiseRules' -Message 'RemoveRiseRules staat niet in de lijst'

    $skipped = @(Get-RiseFirewallPlan -Rules @($rules[1]) -Resolver $nothingResolver -SkipUnresolved | Where-Object { $_.Operation -cin @('RemoveRiseRules', 'Warning', 'SkipRule') })
    Assert-Equal 'RemoveRiseRules,Warning,SkipRule' (($skipped | ForEach-Object { $_.Operation }) -join ',') 'waarschuwing en overgeslagen regel'
    Assert-Equal 3 @(Invoke-RiseFirewallPlan -Plan $skipped -OnlySteps 'RemoveRiseRules', 'SkipRule', 'Warning').Count 'SkipRule en Warning mogen als ze genoemd zijn'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $skipped -OnlySteps 'RemoveRiseRules' } -Pattern 'Warning' -Message 'Warning staat niet in de lijst'
    Assert-Equal 0 @(Invoke-RiseFirewallPlan -Plan @() -OnlySteps 'CreateRule').Count 'een leeg plan geeft niets'
}

Invoke-ImageTest -Name 'OnlySteps: SetProfile en RemoveForeignRules zijn geen geldige waarden, en een lege lijst ook niet' -Action {
    $command = Get-Command -Name 'Invoke-RiseFirewallPlan'
    $sets = @($command.Parameters['OnlySteps'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
    Assert-Equal 1 $sets.Count 'een ValidateSet'
    Assert-Equal 'CreateRule,RemoveRiseRules,SkipRule,Warning' (($sets[0].ValidValues | Sort-Object) -join ',') 'de toegestane stappen'
    Assert-True $command.Parameters['Apply'].SwitchParameter 'Apply is een schakelaar'
    foreach ($closing in @('SetProfile', 'RemoveForeignRules')) {
        Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @() -OnlySteps $closing } -Pattern 'OnlySteps' -Message "$closing mag niet in -OnlySteps"
    }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan @() -OnlySteps @() } -Pattern 'OnlySteps' -Message 'een lege lijst'
}

Invoke-ImageTest -Name 'OnlySteps: de controle zelf weigert ook een ongeldige stap en laat zonder lijst elke geldige stap door' -Action {
    $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
    $check = $module.NewBoundScriptBlock({ param($Plan, $OnlySteps) Assert-RiseFirewallPlanAllowed -Plan $Plan -OnlySteps $OnlySteps })
    & $check $plan $null
    & $check $plan @('SetProfile', 'RemoveForeignRules', 'RemoveRiseRules', 'CreateRule')
    Assert-Throws -Action { & $check $plan @('CreateRule') } -Pattern 'Er is niets toegepast' -Message 'een stap buiten de lijst'
    $unknown = @([pscustomobject]@{ Operation = 'Format-Disk'; Name = 'x' })
    Assert-Throws -Action { & $check $unknown $null } -Pattern 'Onbekende stap' -Message 'een onbekende stap zonder lijst'
    Assert-Throws -Action { & $check $unknown @('CreateRule') } -Pattern 'Onbekende stap' -Message 'een onbekende stap met lijst'
}

Invoke-ImageTest -Name 'OnlySteps: in de module past alleen Invoke-RiseFirewallPlan iets toe, en pas na de controle' -Action {
    $ast = Get-ScriptAst -Path $modulePath
    $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-RiseFirewallPlan' }, $true)
    Assert-True ($null -ne $function) 'de functie staat in de module'
    $ordered = @(Find-CommandAst -Ast $function | Sort-Object { $_.Extent.StartOffset } | ForEach-Object { $_.GetCommandName() })
    $guard = [System.Array]::IndexOf($ordered, 'Assert-RiseFirewallPlanAllowed')
    $backend = [System.Array]::IndexOf($ordered, 'New-RiseFirewallBackend')
    $step = [System.Array]::IndexOf($ordered, 'Invoke-RiseFirewallStep')
    Assert-True ($guard -ge 0) 'de controle wordt aangeroepen'
    Assert-True ($backend -gt $guard -and $step -gt $guard) 'de controle gaat voor de backend en voor elke stap'

    foreach ($name in @('Invoke-RiseFirewallStep', 'New-RiseFirewallBackend')) {
        foreach ($call in @(Find-CommandAst -Ast $ast | Where-Object { $_.GetCommandName() -ceq $name })) {
            $owner = $call.Parent
            while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
            Assert-True ($null -ne $owner -and $owner.Name -ceq 'Invoke-RiseFirewallPlan') "$name wordt alleen door Invoke-RiseFirewallPlan aangeroepen"
        }
    }
}

Invoke-ImageTest -Name 'Live-tests: elke aanroep van Invoke-RiseFirewallPlan met -Apply heeft -OnlySteps, en geen live test sluit de firewall' -Action {
    $files = @(Get-ChildItem -LiteralPath $liveDirectory -Filter 'Live-*.ps1' -File)
    Assert-True ($files.Count -ge 1) 'er zijn live tests'
    $forbidden = @('Set-NetFirewallProfile', 'Disable-NetFirewallRule', 'Invoke-RiseFirewallStep', 'New-RiseFirewallBackend')
    $applyCalls = 0
    foreach ($file in $files) {
        foreach ($command in @(Find-CommandAst -Ast (Get-ScriptAst -Path $file.FullName))) {
            $name = $command.GetCommandName()
            if ($null -eq $name) { continue }
            Assert-True ($forbidden -cnotcontains $name) "$($file.Name) gebruikt ${name}: dat kan de firewall van de runner dichtzetten"
            if ($name -cne 'Invoke-RiseFirewallPlan') { continue }
            $parameters = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $splatted = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted })
            Assert-Equal 0 $splatted.Count "$($file.Name): Invoke-RiseFirewallPlan krijgt zijn parameters niet via splatting"
            $applies = @($parameters | Where-Object { 'Apply'.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($applies.Count -gt 0) {
                $applyCalls++
                Assert-True ($parameters -contains 'OnlySteps') "$($file.Name): een aanroep met -Apply heeft -OnlySteps nodig"
            }
        }
    }
    Assert-True ($applyCalls -ge 1) 'de live test voor de firewallregels past regels toe via -OnlySteps'
}

Write-TestSummary
