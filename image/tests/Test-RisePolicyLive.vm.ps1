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
    Assert-Equal 'RemoveRiseRules,CreateKeyword,CreateRule,CreateRule,RemoveForeignRules,SetProfile,SetProfile,SetProfile' (($plan | ForEach-Object { $_.Operation }) -join ',') 'het volledige plan heeft de stappen die de runner niet mag krijgen'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $plan -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule' } -Pattern 'RemoveForeignRules \(\*\).*Er is niets toegepast' -Message 'het volledige plan'
    $withoutForeign = @($plan | Where-Object { $_.Operation -cne 'RemoveForeignRules' })
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $withoutForeign -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule' } -Pattern 'SetProfile \(Domain\).*Er is niets toegepast' -Message 'zonder het weghalen van vreemde regels'
    $onlyForeign = @($plan | Where-Object { $_.Operation -ceq 'RemoveForeignRules' })
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $onlyForeign -OnlySteps 'CreateRule' } -Pattern 'RemoveForeignRules' -Message 'alleen het weghalen van vreemde regels'
}

Invoke-ImageTest -Name 'OnlySteps: een plan met alleen de toegestane stappen wordt getoond; een stap die niet genoemd is, wordt geweigerd' -Action {
    $plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
    $ruleSteps = @($plan | Where-Object { @('RemoveRiseRules', 'CreateKeyword', 'CreateRule') -ccontains $_.Operation })
    Assert-Equal 4 $ruleSteps.Count 'een verwijderstap, een trefwoord en twee regels'
    $text = @(Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
    Assert-Equal 4 $text.Count 'een regel per stap'
    foreach ($line in $text) { Assert-True ($line.StartsWith('plan: ')) "zonder de schakelaar om toe te passen wordt alleen getoond: $line" }
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'CreateKeyword', 'CreateRule' } -Pattern 'RemoveRiseRules' -Message 'RemoveRiseRules staat niet in de lijst'
    Assert-Throws -Action { Invoke-RiseFirewallPlan -Plan $ruleSteps -OnlySteps 'RemoveRiseRules', 'CreateRule' } -Pattern 'CreateKeyword' -Message 'CreateKeyword staat niet in de lijst'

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
    Assert-Equal 'CreateKeyword,CreateRule,RemoveRiseRules,SkipRule,Warning' (($sets[0].ValidValues | Sort-Object) -join ',') 'de toegestane stappen'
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
    & $check $plan @('SetProfile', 'RemoveForeignRules', 'RemoveRiseRules', 'CreateKeyword', 'CreateRule')
    Assert-Throws -Action { & $check $plan @('CreateRule') } -Pattern 'Er is niets toegepast' -Message 'een stap buiten de lijst'
    $unknown = @([pscustomobject]@{ Operation = 'Format-Disk'; Name = 'x' })
    Assert-Throws -Action { & $check $unknown $null } -Pattern 'Onbekende stap' -Message 'een onbekende stap zonder lijst'
    Assert-Throws -Action { & $check $unknown @('CreateRule') } -Pattern 'Onbekende stap' -Message 'een onbekende stap met lijst'
}

Invoke-ImageTest -Name 'OnlySteps: in de module past alleen Invoke-RiseFirewallPlan iets toe (direct of via de transactie), en pas na de controle' -Action {
    $ast = Get-ScriptAst -Path $modulePath
    $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-RiseFirewallPlan' }, $true)
    Assert-True ($null -ne $function) 'de functie staat in de module'
    $ordered = @(Find-CommandAst -Ast $function | Sort-Object { $_.Extent.StartOffset } | ForEach-Object { $_.GetCommandName() })
    $guard = [System.Array]::IndexOf($ordered, 'Assert-RiseFirewallPlanAllowed')
    $backend = [System.Array]::IndexOf($ordered, 'New-RiseFirewallBackend')
    $step = [System.Array]::IndexOf($ordered, 'Invoke-RiseFirewallStep')
    $transaction = [System.Array]::IndexOf($ordered, 'Invoke-RiseFirewallTransaction')
    Assert-True ($guard -ge 0) 'de controle wordt aangeroepen'
    Assert-True ($backend -gt $guard -and $step -gt $guard -and $transaction -gt $guard) 'de controle gaat voor de backend, voor de transactie en voor elke stap'

    $allowedOwners = @{
        'Invoke-RiseFirewallStep'        = @('Invoke-RiseFirewallPlan', 'Invoke-RiseFirewallTransaction')
        'Invoke-RiseFirewallTransaction' = @('Invoke-RiseFirewallPlan')
        'New-RiseFirewallBackend'        = @('Invoke-RiseFirewallPlan')
        'Invoke-RiseNetsh'               = @('New-RiseFirewallBackend')
    }
    foreach ($name in $allowedOwners.Keys) {
        $calls = @(Find-CommandAst -Ast $ast | Where-Object { $_.GetCommandName() -ceq $name })
        Assert-True ($calls.Count -ge 1) "$name wordt aangeroepen"
        foreach ($call in $calls) {
            $owner = $call.Parent
            while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
            Assert-True ($null -ne $owner -and $allowedOwners[$name] -ccontains $owner.Name) "$name wordt alleen aangeroepen door $($allowedOwners[$name] -join ' of ')"
        }
    }

    # De transactie zet het terug bij een fout: de momentopname gaat voor de stappen en het terugzetten staat in dezelfde functie.
    $transactionFunction = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-RiseFirewallTransaction' }, $true)
    Assert-True ($null -ne $transactionFunction) 'de transactie staat in de module'
    $inner = @(Find-CommandAst -Ast $transactionFunction | Sort-Object { $_.Extent.StartOffset } | ForEach-Object { $_.GetCommandName() })
    Assert-True ([System.Array]::IndexOf($inner, 'Invoke-RiseFirewallStep') -ge 0) 'de transactie voert de stappen uit'
    Assert-True ([System.Array]::IndexOf($inner, 'Restore-RiseFirewallSnapshot') -gt [System.Array]::IndexOf($inner, 'Invoke-RiseFirewallStep')) 'het terugzetten komt na de stappen'
    Assert-True ([System.Array]::IndexOf($inner, 'Open-RiseFirewallOutbound') -gt [System.Array]::IndexOf($inner, 'Restore-RiseFirewallSnapshot')) 'de laatste redding komt na het terugzetten'
}

Invoke-ImageTest -Name 'Live-tests: alleen Live-Firewall-Closing sluit uitgaand, met bewaker en terugdraaien; elke andere aanroep met -Apply heeft -OnlySteps' -Action {
    $files = @(Get-ChildItem -LiteralPath $liveDirectory -Filter 'Live-*.ps1' -File)
    Assert-True ($files.Count -ge 1) 'er zijn live tests'
    $closingTests = @('Live-Firewall-Closing.vm.ps1')
    $forbidden = @('Set-NetFirewallProfile', 'Disable-NetFirewallRule', 'Invoke-RiseFirewallStep', 'New-RiseFirewallBackend', 'Invoke-RiseFirewallTransaction')
    $applyCalls = 0
    $closingApplyCalls = 0
    foreach ($file in $files) {
        $mayClose = ($closingTests -ccontains $file.Name)
        $text = [System.IO.File]::ReadAllText($file.FullName)
        if ($mayClose) {
            # De test die uitgaand dichtzet, doet dat alleen met drie vangnetten: de rest van het verkeer van de runner blijft
            # toegestaan, een bewaker (los van het script) zet uitgaand na een minuut weer open, en alles gaat terug in finally.
            Assert-True ($text.Contains('Assert-LiveEnvironment')) "$($file.Name) roept Assert-LiveEnvironment aan"
            Assert-True ($text.Contains('rise-live-keep')) "$($file.Name) laat de rest van het verkeer van de runner toe"
            Assert-True ($text.Contains('rise-live-watchdog')) "$($file.Name) heeft een bewaker die uitgaand weer opent, los van het script"
            Assert-True ($text -match '(?s)\bfinally\b.*Set-NetFirewallProfile') "$($file.Name) zet uitgaand in een finally weer terug"
        }
        foreach ($command in @(Find-CommandAst -Ast (Get-ScriptAst -Path $file.FullName))) {
            $name = $command.GetCommandName()
            if ($null -eq $name) { continue }
            $parameters = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            if ($mayClose -and $name -ceq 'Set-NetFirewallProfile') {
                Assert-True ($parameters -contains 'DefaultOutboundAction') "$($file.Name): Set-NetFirewallProfile raakt alleen de standaardactie voor uitgaand aan"
                Assert-True ($parameters -notcontains 'DefaultInboundAction') "$($file.Name): inkomend blijft zoals het is"
                continue
            }
            if ($mayClose -and @('New-RiseFirewallBackend') -ccontains $name) { continue }
            Assert-True ($forbidden -cnotcontains $name) "$($file.Name) gebruikt ${name}: dat kan de firewall van de runner dichtzetten"
            if ($name -cne 'Invoke-RiseFirewallPlan') { continue }
            $splatted = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted })
            Assert-Equal 0 $splatted.Count "$($file.Name): Invoke-RiseFirewallPlan krijgt zijn parameters niet via splatting"
            $applies = @($parameters | Where-Object { 'Apply'.StartsWith($_, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($applies.Count -gt 0) {
                if ($mayClose -and $parameters -notcontains 'OnlySteps') {
                    $closingApplyCalls++
                    Assert-True ($parameters -contains 'Verify' -and $parameters -contains 'SnapshotPath') "$($file.Name): een aanroep die uitgaand dichtzet heeft -Verify en -SnapshotPath (de transactie)"
                }
                else {
                    $applyCalls++
                    Assert-True ($parameters -contains 'OnlySteps') "$($file.Name): een aanroep met -Apply heeft -OnlySteps nodig"
                }
            }
        }
    }
    Assert-True ($applyCalls -ge 1) 'de live test voor de firewallregels past regels toe via -OnlySteps'
    Assert-True ($closingApplyCalls -ge 1) 'de live test voor het dichtzetten past een plan toe als transactie (-Verify en -SnapshotPath)'
}

Write-TestSummary
