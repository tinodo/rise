using namespace System.Management.Automation.Language

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Elke vlag die de keten aan az meegeeft, moet bestaan. Een verkeerde vlag (zoals --expand bij az vm run-command show, dat --instance-view
# heeft) valt anders pas in de eerste echte run op, op de eerste stap die hem gebruikt. Deze test leest met de AST van PowerShell alle
# aanroepen van Invoke-AzSafe onder image/build (zonder vm en runcommand: die scripts draaien op een VM en roepen az niet aan), haalt
# daaruit de opdrachtwoorden en de vlaggen, draait az <opdracht> --help (offline, er gaat niets naar Azure) en eist dat elke vlag in
# de helptekst staat. Alleen de vlaggen zijn gecontroleerd, niet hun waarden en niet de vorm van de antwoorden.
# Ontbreekt az, dan slaat de test de controle tegen de helptekst over en zegt dat. De runner van de workflows heeft az.

$buildDirectory = Join-Path (Get-ImageRoot) 'build'
$azCommand = Get-Command az -ErrorAction SilentlyContinue | Select-Object -First 1
$script:AzPath = if ($null -ne $azCommand) { [string] $azCommand.Source } else { '' }

# Vlaggen die elke opdracht van az heeft (de algemene argumenten). Ze zijn vrijgesteld.
$script:ExemptFlag = @('--output', '--query', '--only-show-errors', '--subscription', '--debug', '--verbose', '--help')

# Opdrachten van az die uit een woord bestaan (az rest: de GET op de definitie van een image, zie Get-LiveDiskControllerFeature).
$script:SingleWordCommand = @('rest')

# --- De lezer ---

# Het bereik waarin een variabele een waarde krijgt: de functie om de aanroep heen, of anders het hele bestand.
function Get-AzScope {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Ast] $Node
    )

    $scope = $Node
    while ($null -ne $scope -and $scope -isnot [FunctionDefinitionAst]) { $scope = $scope.Parent }
    if ($null -ne $scope) { return $scope }
    $scope = $Node
    while ($null -ne $scope.Parent) { $scope = $scope.Parent }
    return $scope
}

# Alle toewijzingen aan een variabele in het bereik, in de volgorde van de tekst.
function Get-AzAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Ast] $Scope,

        [Parameter(Mandatory)]
        [string] $Variable
    )

    return @($Scope.FindAll({ param($item) $item -is [AssignmentStatementAst] }, $true) | Where-Object {
            $left = $_.Left
            if ($left -is [ConvertExpressionAst]) { $left = $left.Child }
            $left -is [VariableExpressionAst] -and $left.VariablePath.UserPath -eq $Variable
        } | Sort-Object { $_.Extent.StartOffset })
}

# De letterlijke teksten van een uitdrukking, in de volgorde van de tekst. De naam van een lid ($x.Naam) telt niet. Een variabele die in een
# som van lijsten staat (@(...) + $lijst + @(...) of ($basis + @(...))) en in hetzelfde bereik een waarde krijgt, telt mee met de teksten
# van die toewijzingen, op de plaats van de variabele: zo komen ook de vlaggen mee die in zo'n lijst staan. Een variabele in een
# andere vorm (een lid, een tekst met $ erin) telt niet.
function Get-AzStringLiteral {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Ast] $Node,

        [Ast] $Scope,

        [int] $Depth = 0
    )

    $result = [System.Collections.Generic.List[string]]::new()
    $leaves = @($Node.FindAll({ param($item) $item -is [StringConstantExpressionAst] -or $item -is [VariableExpressionAst] }, $true) |
            Sort-Object { $_.Extent.StartOffset })
    foreach ($leaf in $leaves) {
        if ($leaf -is [StringConstantExpressionAst]) {
            if ($leaf.Parent -is [MemberExpressionAst] -and [object]::ReferenceEquals($leaf.Parent.Member, $leaf)) { continue }
            $result.Add([string] $leaf.Value)
        }
        elseif ($null -ne $Scope -and $Depth -lt 3 -and $leaf.Parent -is [BinaryExpressionAst]) {
            foreach ($assignment in @(Get-AzAssignment -Scope $Scope -Variable $leaf.VariablePath.UserPath)) {
                foreach ($text in @(Get-AzStringLiteral -Node $assignment.Right -Scope $Scope -Depth ($Depth + 1))) { $result.Add($text) }
            }
        }
    }
    return @($result)
}

# De woorden van de opdracht: de letterlijke woorden voor de eerste vlag. Is een van die woorden geen woord in kleine letters en streepjes
# (een variabele of een uitdrukking), dan zijn ze niet te bepalen.
function Get-AzCommandWord {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $Literal = @()
    )

    $words = [System.Collections.Generic.List[string]]::new()
    foreach ($text in $Literal) {
        if ($text.StartsWith('--', [StringComparison]::Ordinal)) { break }
        if ($text -cmatch '^[a-z][a-z0-9-]*$') { $words.Add($text) } else { return @() }
    }
    return @($words)
}

function Get-AzFlag {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]] $Literal = @()
    )

    return @($Literal | Where-Object { $_ -cmatch '^--[a-z][a-z0-9-]*$' } | Select-Object -Unique)
}

function New-AzUsage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Where,

        [AllowEmptyCollection()]
        [string[]] $Literal = @(),

        [string] $Problem = ''
    )

    $words = @(Get-AzCommandWord -Literal $Literal)
    # Een opdracht van een woord is alleen toegestaan als az hem zo kent (az rest): voor elke andere zijn de woorden niet te bepalen.
    if ($Problem -eq '' -and $words.Count -lt 2 -and -not ($words.Count -eq 1 -and $script:SingleWordCommand -contains $words[0])) {
        $Problem = 'de woorden van de opdracht zijn niet te bepalen: de test wil minstens twee letterlijke woorden voor de eerste vlag'
    }
    return [pscustomobject]@{ Where = $Where; Words = $words; Flags = @(Get-AzFlag -Literal $Literal); Problem = $Problem }
}

# Het argument -Arguments van een aanroep van Invoke-AzSafe, of $null als het er niet is.
function Get-AzArgumentNode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [CommandAst] $Call
    )

    $elements = @($Call.CommandElements)
    for ($index = 1; $index -lt $elements.Count; $index++) {
        $element = $elements[$index]
        if ($element -is [CommandParameterAst] -and $element.ParameterName -eq 'Arguments') {
            if ($null -ne $element.Argument) { return $element.Argument }
            if ($index + 1 -lt $elements.Count) { return $elements[$index + 1] }
        }
    }
    return $null
}

# Staan de argumenten in een variabele ($arguments = @(...) + ...), dan telt elke toewijzing aan die variabele in dezelfde functie. Een
# toewijzing met += voegt vlaggen toe aan de vorige.
function Get-AzUsageFromVariable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [CommandAst] $Call,

        [Parameter(Mandatory)]
        [string] $Variable,

        [Parameter(Mandatory)]
        [string] $Where
    )

    $scope = Get-AzScope -Node $Call
    $assignments = @(Get-AzAssignment -Scope $scope -Variable $Variable)
    if ($assignments.Count -eq 0) {
        return @(New-AzUsage -Where $Where -Problem "de variabele `$$Variable krijgt in dezelfde functie geen waarde die de test kan lezen")
    }
    $usages = [System.Collections.Generic.List[object]]::new()
    foreach ($assignment in $assignments) {
        $literal = Get-AzStringLiteral -Node $assignment.Right -Scope $scope
        if ($assignment.Operator -eq [TokenKind]::PlusEquals -and $usages.Count -gt 0) {
            $last = $usages[$usages.Count - 1]
            $last.Flags = @(@($last.Flags) + @(Get-AzFlag -Literal $literal) | Select-Object -Unique)
            continue
        }
        $usages.Add((New-AzUsage -Where ('{0} (toewijzing op regel {1})' -f $Where, $assignment.Extent.StartLineNumber) -Literal $literal))
    }
    return @($usages)
}

# Alle gebruik van az in een stuk code: per aanroep van Invoke-AzSafe de woorden van de opdracht en de vlaggen. Alleen wat in het
# argument -Arguments staat telt, dus de naam van de functie zelf, commentaar en gewone tekst niet.
function Get-AzUsage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [Ast] $Ast,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $usages = [System.Collections.Generic.List[object]]::new()
    $calls = @($Ast.FindAll({ param($item) $item -is [CommandAst] -and $item.GetCommandName() -eq 'Invoke-AzSafe' }, $true))
    foreach ($call in $calls) {
        $where = '{0}:{1}' -f $Name, $call.Extent.StartLineNumber
        $argument = Get-AzArgumentNode -Call $call
        if ($null -eq $argument) {
            $usages.Add((New-AzUsage -Where $where -Problem 'Invoke-AzSafe heeft geen -Arguments die de test kan lezen'))
        }
        elseif ($argument -is [VariableExpressionAst]) {
            foreach ($usage in @(Get-AzUsageFromVariable -Call $call -Variable $argument.VariablePath.UserPath -Where $where)) { $usages.Add($usage) }
        }
        else {
            $usages.Add((New-AzUsage -Where $where -Literal (Get-AzStringLiteral -Node $argument -Scope (Get-AzScope -Node $call))))
        }
    }
    return @($usages)
}

function Get-AzUsageFromText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $tokens = $null
    $errors = $null
    $ast = [Parser]::ParseInput($Text, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { throw "$Name is geen geldige PowerShell: $($errors[0].Message)" }
    return @(Get-AzUsage -Ast $ast -Name $Name)
}

function Get-AzUsageFromBuildDirectory {
    [CmdletBinding()]
    param()

    $usages = [System.Collections.Generic.List[object]]::new()
    $files = @(Get-ChildItem -LiteralPath $buildDirectory -Filter '*.ps1' -File -Recurse |
            Where-Object { $_.FullName -notmatch '\\(vm|runcommand)\\' } | Sort-Object FullName)
    foreach ($file in $files) {
        $tokens = $null
        $errors = $null
        $ast = [Parser]::ParseFile($file.FullName, [ref] $tokens, [ref] $errors)
        if (@($errors).Count -gt 0) { throw "$($file.Name) is geen geldige PowerShell: $($errors[0].Message)" }
        foreach ($usage in @(Get-AzUsage -Ast $ast -Name $file.Name)) { $usages.Add($usage) }
    }
    return [pscustomobject]@{ Files = $files.Count; Usages = @($usages) }
}

# --- De controle tegen de helptekst ---

# Vergelijkt het gebruik met de helptekst die Help (een scriptblock met de woorden van de opdracht als argument) geeft. De opdracht moet
# bestaan: de helptekst van een opdracht begint met Command en de naam. Elke vlag moet daarna aan het begin van een regel staan van de lijst
# met argumenten, ook als een andere naam of afkorting ervoor staat (--name -n of --name --run-command-name), en niet alleen in de
# lopende tekst van een beschrijving.
function Get-AzUsageProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Usage,

        [Parameter(Mandatory)]
        [scriptblock] $Help
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $commands = [ordered]@{}
    foreach ($item in $Usage) {
        if ($item.Problem) {
            $problems.Add("$($item.Where): $($item.Problem)")
            continue
        }
        $key = @($item.Words) -join ' '
        if (-not $commands.Contains($key)) {
            $commands[$key] = [pscustomobject]@{ Words = @($item.Words); Flags = [ordered]@{}; Where = $item.Where }
        }
        foreach ($flag in @($item.Flags)) {
            if (-not $commands[$key].Flags.Contains($flag)) { $commands[$key].Flags[$flag] = $item.Where }
        }
    }
    foreach ($key in $commands.Keys) {
        $entry = $commands[$key]
        $text = [string] (& $Help $entry.Words)
        if ($text -notmatch ('(?m)^Command\s+az ' + [regex]::Escape($key) + '(?=\s)')) {
            $problems.Add("az ${key}: de opdracht bestaat niet (az --help kent hem niet), gebruikt op $($entry.Where)")
            continue
        }
        foreach ($flag in @($entry.Flags.Keys | Sort-Object)) {
            if ($script:ExemptFlag -contains $flag) { continue }
            if ($text -notmatch ('(?m)^\s+(?:-{1,2}[A-Za-z0-9][A-Za-z0-9-]*\s+)*' + [regex]::Escape($flag) + '(?=\s|$)')) {
                $problems.Add("az ${key}: de vlag $flag staat niet in de helptekst, gebruikt op $($entry.Flags[$flag])")
            }
        }
    }
    $flagCount = 0
    foreach ($key in $commands.Keys) { $flagCount += @($commands[$key].Flags.Keys | Where-Object { $script:ExemptFlag -notcontains $_ }).Count }
    return [pscustomobject]@{ Problems = @($problems); Commands = @($commands.Keys); FlagCount = $flagCount }
}

# De helptekst van az zelf. Offline: az --help leest alleen de eigen tabellen. De configuratiemap van az is tijdelijk, zodat de test de
# gedeelde inlogstand en de instellingen van de machine niet raakt en er ook niets in schrijft.
function Invoke-WithAzHelp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [scriptblock] $Action
    )

    $workspace = New-TestWorkspace
    $previousConfig = $env:AZURE_CONFIG_DIR
    $previousTelemetry = $env:AZURE_CORE_COLLECT_TELEMETRY
    try {
        $env:AZURE_CONFIG_DIR = Join-Path $workspace 'azure'
        $env:AZURE_CORE_COLLECT_TELEMETRY = 'false'
        $help = {
            param($Word)
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { return [string] (& $script:AzPath @Word --help 2>&1 | Out-String) }
            finally { $ErrorActionPreference = $previous }
        }
        & $Action $help
    }
    finally {
        if ($null -eq $previousConfig) { Remove-Item -Path Env:\AZURE_CONFIG_DIR -ErrorAction SilentlyContinue } else { $env:AZURE_CONFIG_DIR = $previousConfig }
        if ($null -eq $previousTelemetry) { Remove-Item -Path Env:\AZURE_CORE_COLLECT_TELEMETRY -ErrorAction SilentlyContinue } else { $env:AZURE_CORE_COLLECT_TELEMETRY = $previousTelemetry }
        Remove-TestWorkspace -Path $workspace
    }
}

# --- De tests ---

Invoke-ImageTest -Name 'Az-vlaggen: de lezer vindt de woorden en de vlaggen in elke vorm van Invoke-AzSafe en telt de naam van de functie, commentaar en gewone tekst niet mee' -Action {
    $sample = @'
function Test-Voorbeeld {
    # az vm bestaat-niet --alleen-commentaar
    Write-Output 'az vm tekst --geen-vlag'
    Invoke-AzSafe -Arguments @('group', 'exists', '--name', $name, '--output', 'tsv') -Quiet
    Invoke-AzSafe -Arguments (@('group', 'create', '--name', $name) + (ConvertTo-AzTagArgument -Tags $tags) + @('--output', 'none'))
    $source = if ($eerste) { @('--virtual-machine', $id) } else { @('--image-version', $versie, '--replication-mode', 'Full') }
    $arguments = @('sig', 'image-version', 'create', '--gallery-name', $gallery) + $source + @('--target-regions') + $regions
    $arguments += @('--no-wait')
    Invoke-AzSafe -Arguments $arguments -AllowFailure
}
function Test-Samengesteld {
    $common = @('sig', 'image-version', 'update', '--resource-group', $item.Group, '--gallery-name', $item.Gallery)
    Invoke-AzSafe -Arguments ($common + @('--set', "a=$b", '--output', 'none')) -AllowFailure
}
function Test-Onleesbaar {
    Invoke-AzSafe -Arguments @('vm', $verb, '--name', $name)
    Invoke-AzSafe -Arguments $nergens
    Invoke-AzSafe @('group', 'list')
}
function Test-Rest {
    Invoke-AzSafe -Arguments @('rest', '--method', 'get', '--url', $url, '--output', 'json') -AllowFailure -Quiet
}
'@
    $usages = @(Get-AzUsageFromText -Text $sample -Name 'voorbeeld.ps1')
    Assert-Equal 8 $usages.Count 'acht aanroepen van Invoke-AzSafe'
    $readable = @($usages | Where-Object { -not $_.Problem })
    Assert-Equal 5 $readable.Count 'vijf aanroepen zijn te lezen'
    Assert-Equal 'group exists' (@($readable[0].Words) -join ' ') 'de woorden van een gewone array'
    Assert-Equal '--name,--output' (@($readable[0].Flags) -join ',') 'en zijn vlaggen, niet de waarden'
    Assert-Equal 'group create' (@($readable[1].Words) -join ' ') 'de woorden van een uitdrukking met haakjes en een plus'
    Assert-Equal '--name,--output' (@($readable[1].Flags) -join ',') 'en zijn vlaggen, ook die na een aanroep in het midden'
    Assert-Equal 'sig image-version create' (@($readable[2].Words) -join ' ') 'de woorden van een variabele met drie woorden'
    Assert-Equal '--gallery-name,--virtual-machine,--image-version,--replication-mode,--target-regions,--no-wait' (@($readable[2].Flags) -join ',') 'en zijn vlaggen, ook die van een lijst in een som ($source) en van een toewijzing met +='
    Assert-True ($readable[2].Where -match 'voorbeeld\.ps1:\d+ \(toewijzing op regel \d+\)') 'met de plek van de aanroep en van de toewijzing'
    Assert-Equal 'sig image-version update' (@($readable[3].Words) -join ' ') 'de woorden van een som met een variabele vooraan ($common + @(...))'
    Assert-Equal '--resource-group,--gallery-name,--set,--output' (@($readable[3].Flags) -join ',') 'en zijn vlaggen, zonder de namen van leden ($item.Group)'
    Assert-Equal 'rest' (@($readable[4].Words) -join ',') 'az rest is een opdracht van een woord en telt als opdracht'
    Assert-Equal '--method,--url,--output' (@($readable[4].Flags) -join ',') 'met zijn vlaggen'
    $unreadable = @($usages | Where-Object { $_.Problem })
    Assert-Equal 3 $unreadable.Count 'drie aanroepen zijn niet te lezen'
    Assert-True (@($unreadable | Where-Object { $_.Problem -match 'woorden van de opdracht' }).Count -eq 1) 'een woord dat een variabele is: de woorden zijn niet te bepalen'
    Assert-True (@($unreadable | Where-Object { $_.Problem -match 'variabele \$nergens' }).Count -eq 1) 'een variabele zonder toewijzing in de functie'
    Assert-True (@($unreadable | Where-Object { $_.Problem -match 'geen -Arguments' }).Count -eq 1) 'een aanroep zonder -Arguments'
    $all = ($usages | ForEach-Object { @($_.Words) + @($_.Flags) }) -join ' '
    Assert-True ($all -notmatch 'bestaat-niet|alleen-commentaar|geen-vlag|Invoke-AzSafe') 'commentaar, gewone tekst en de naam van de functie tellen niet mee'
}

Invoke-ImageTest -Name 'Az-vlaggen: de controle tegen de helptekst vindt een vlag die niet bestaat, een vlag die alleen in een beschrijving staat en een opdracht die niet bestaat, en slaat de algemene vlaggen over' -Action {
    # Een verkorte kopie van wat az vm run-command show --help geeft, met een zin erbij die een vlag alleen in de lopende tekst noemt.
    $helpText = @'

Command
    az vm run-command show : Get specific run command.
        You can specify "--resource-group", "--run-command-name" and "--vm-name" to get run command
        in a virtual machine. Gebruik --alleen-in-tekst niet.

Arguments
    --command-id              : The command id.
    --instance-view           : The instance view of a run command.
    --location -l             : Location. Values from: `az account list-locations`.
    --name --run-command-name : The name of the virtual machine run command.

Resource Id Arguments
    --ids                     : One or more resource IDs (space-delimited).
    --resource-group -g       : Name of resource group.
    --subscription            : Name or ID of subscription.
    --vm-name                 : The name of the virtual machine.

Global Arguments
    --debug                   : Increase logging verbosity to show all debug logs.
    --help -h                 : Show this help message and exit.
    --only-show-errors        : Only show errors, suppressing warnings.
    --output -o               : Output format.
    --query                   : JMESPath query string.
    --verbose                 : Increase logging verbosity.
'@
    $groupText = "`nGroup`n    az deployment group : Manage Azure Resource Manager template deployment at resource group.`n`nCommands:`n    validate : Validate whether a template is valid.`n"
    $errorText = "ERROR: 'bestaat-niet' is misspelled or not recognized by the system.`n`nhttps://aka.ms/cli_ref`n"
    $help = {
        param($Word)
        switch (@($Word) -join ' ') {
            'vm run-command show' { $helpText }
            'deployment group' { $groupText }
            default { $errorText }
        }
    }
    $good = @([pscustomobject]@{
            Where = 'a.ps1:1'; Words = @('vm', 'run-command', 'show'); Problem = ''
            Flags = @('--resource-group', '--vm-name', '--name', '--run-command-name', '--instance-view', '--location', '--ids', '--output', '--query', '--subscription', '--only-show-errors', '--debug', '--verbose', '--help')
        })
    $result = Get-AzUsageProblem -Usage $good -Help $help
    Assert-Equal 0 @($result.Problems).Count "bestaande vlaggen, ook een tweede naam en een afkorting-regel, geven geen probleem: $(@($result.Problems) -join '; ')"
    Assert-Equal 'vm run-command show' (@($result.Commands) -join ',') 'de opdracht is gevonden'
    Assert-Equal 7 $result.FlagCount 'de algemene vlaggen tellen niet mee in het aantal gecontroleerde vlaggen'

    $bad = @([pscustomobject]@{
            Where = 'b.ps1:7'; Words = @('vm', 'run-command', 'show'); Problem = ''
            Flags = @('--name', '--expand', '--bestaat-niet', '--alleen-in-tekst', '--instance-view')
        })
    $result = Get-AzUsageProblem -Usage $bad -Help $help
    Assert-Equal 3 @($result.Problems).Count 'drie vlaggen die niet bestaan'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az vm run-command show: de vlag --expand staat niet in de helptekst, gebruikt op b\.ps1:7' }).Count -eq 1) 'de oude vlag --expand valt op, met de plek'
    Assert-True (@($result.Problems | Where-Object { $_ -match '--bestaat-niet' }).Count -eq 1) 'een verzonnen vlag valt op'
    Assert-True (@($result.Problems | Where-Object { $_ -match '--alleen-in-tekst' }).Count -eq 1) 'een vlag die alleen in een beschrijving staat, valt ook op'
    Assert-True (@($result.Problems | Where-Object { $_ -match '--instance-view|--name' }).Count -eq 0) 'de bestaande vlaggen vallen niet op'

    $unknown = @(
        [pscustomobject]@{ Where = 'c.ps1:1'; Words = @('vm', 'bestaat-niet'); Problem = ''; Flags = @('--name') },
        [pscustomobject]@{ Where = 'c.ps1:2'; Words = @('deployment', 'group'); Problem = ''; Flags = @('--name') },
        [pscustomobject]@{ Where = 'c.ps1:3'; Words = @(); Problem = 'de woorden van de opdracht zijn niet te bepalen'; Flags = @() })
    $result = Get-AzUsageProblem -Usage $unknown -Help $help
    Assert-Equal 3 @($result.Problems).Count 'een onbekende opdracht, een groep in plaats van een opdracht en een aanroep die de lezer niet kon lezen'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az vm bestaat-niet: de opdracht bestaat niet' }).Count -eq 1) 'een onbekende opdracht valt op'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az deployment group: de opdracht bestaat niet' }).Count -eq 1) 'een groep is geen opdracht'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'c\.ps1:3: de woorden van de opdracht zijn niet te bepalen' }).Count -eq 1) 'wat de lezer niet kan lezen, is een probleem en geen stilte'
}

Invoke-ImageTest -Name 'Az-vlaggen: elke vlag die de keten aan az meegeeft, staat in de helptekst van de opdracht (az --help, offline)' -Action {
    if ($script:AzPath -eq '') {
        'SKIP: az ontbreekt op deze machine. De test draait wel in CI (Azure CLI staat op de runner).' | Out-Host
        return
    }
    $found = Get-AzUsageFromBuildDirectory
    Assert-True ($found.Files -ge 10) "de scripts onder image/build zijn gevonden ($($found.Files))"
    Assert-True (@($found.Usages).Count -ge 30) "de aanroepen van Invoke-AzSafe zijn gevonden ($(@($found.Usages).Count))"
    $result = Invoke-WithAzHelp -Action { param($help) Get-AzUsageProblem -Usage @($found.Usages) -Help $help }
    foreach ($required in 'vm run-command show', 'vm run-command create', 'sig image-version create', 'deployment group validate', 'group create', 'rest') {
        Assert-True (@($result.Commands) -contains $required) "de opdracht $required is gevonden in de code"
    }
    Assert-True (@($result.Commands).Count -ge 25) "minstens 25 verschillende opdrachten gevonden ($(@($result.Commands).Count))"
    "az-help: $(@($result.Commands).Count) opdrachten en $($result.FlagCount) vlaggen gecontroleerd in $(@($found.Usages).Count) aanroepen." | Out-Host
    Assert-Equal 0 @($result.Problems).Count ("problemen met az: " + (@($result.Problems) -join '; '))
}

Invoke-ImageTest -Name 'Az-vlaggen: een verzonnen vlag, de oude vlag --expand en een verzonnen opdracht laten de controle falen (az --help)' -Action {
    if ($script:AzPath -eq '') {
        'SKIP: az ontbreekt op deze machine. De test draait wel in CI (Azure CLI staat op de runner).' | Out-Host
        return
    }
    $bad = @'
function Test-Fout {
    Invoke-AzSafe -Arguments @('vm', 'run-command', 'show', '--resource-group', $group, '--vm-name', $vm, '--name', $name, '--expand', 'instanceView', '--output', 'json')
    Invoke-AzSafe -Arguments @('vm', 'run-command', 'show', '--resource-group', $group, '--vm-name', $vm, '--name', $name, '--instance-view', '--bestaat-niet', '--output', 'json')
    Invoke-AzSafe -Arguments @('vm', 'bestaat-niet', '--name', $name)
}
'@
    $usages = @(Get-AzUsageFromText -Text $bad -Name 'fout.ps1')
    Assert-Equal 3 $usages.Count 'drie aanroepen met een fout'
    $result = Invoke-WithAzHelp -Action { param($help) Get-AzUsageProblem -Usage $usages -Help $help }
    Assert-Equal 3 @($result.Problems).Count "de controle vindt drie problemen: $(@($result.Problems) -join '; ')"
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az vm run-command show: de vlag --bestaat-niet staat niet' }).Count -eq 1) 'een verzonnen vlag valt op'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az vm run-command show: de vlag --expand staat niet' }).Count -eq 1) 'de oude vlag --expand bij az vm run-command show valt op'
    Assert-True (@($result.Problems | Where-Object { $_ -match 'az vm bestaat-niet: de opdracht bestaat niet' }).Count -eq 1) 'een verzonnen opdracht valt op'
    Assert-True (@($result.Problems | Where-Object { $_ -match '--instance-view' }).Count -eq 0) 'de echte vlag --instance-view valt niet op'
}

Write-TestSummary
