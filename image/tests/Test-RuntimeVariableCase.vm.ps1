Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

# PowerShell kent geen hoofdletters in variabelennamen: een lokale $launcher en de parameter $Launcher zijn dezelfde variabele (in de functie een nieuwe, die de parameter verbergt voor wie hem daarna leest,
# ook voor een scriptblok dat later in die functie draait). Dat gaf twee echte fouten: acceptance.ps1 gaf de provider LauncherCheck een lege route ($launcher = $null verborg -Launcher; de live toets van
# 25 december 2026 mislukte met 'Cannot validate argument on parameter Mode') en Build-LaunchHelper.ps1 draaide zijn zelftest altijd ($selftest = 'skipped' verborg de schakelaar -SelfTest).
# Deze toets leest de scripts met de parser en zoekt elke toewijzing (en elke foreach-variabele) waarvan de naam alleen in hoofdletters verschilt van een parameter van het script of van de functie
# eromheen. Een toewijzing die de parameter alleen kopieert ($shellPath = $ShellPath) is onschuldig en telt niet.
function Find-ShadowedParameter {
    param([Parameter(Mandatory)][string] $Text)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref] $tokens, [ref] $errors)
    if ($errors.Count -gt 0) { throw ('syntaxfout: ' + $errors[0].Message) }
    $names = {
        param($ParamBlock, $Parameters)
        $list = @()
        if ($null -ne $ParamBlock) { $list += @($ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) }
        if ($null -ne $Parameters) { $list += @($Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) }
        return $list
    }
    $scriptParameters = @(& $names $ast.ParamBlock $null)
    $targets = New-Object System.Collections.Generic.List[object]
    $copied = New-Object System.Collections.Generic.HashSet[string]
    foreach ($node in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))) {
        $left = $node.Left
        while ($left -is [System.Management.Automation.Language.ConvertExpressionAst]) { $left = $left.Child }
        if ($left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        $right = $node.Right
        if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) { $right = $right.Expression }
        while ($right -is [System.Management.Automation.Language.ConvertExpressionAst]) { $right = $right.Child }
        $copy = ($right -is [System.Management.Automation.Language.VariableExpressionAst]) -and ($right.VariablePath.UserPath -ieq $left.VariablePath.UserPath)
        if ($copy) { [void] $copied.Add($left.VariablePath.UserPath.ToLowerInvariant()) }
        else { [void] $targets.Add(@{ Node = $node; Variable = $left }) }
    }
    foreach ($node in @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ForEachStatementAst] }, $true))) {
        [void] $targets.Add(@{ Node = $node; Variable = $node.Variable })
    }
    $found = New-Object System.Collections.Generic.List[string]
    foreach ($target in $targets) {
        $name = $target.Variable.VariablePath.UserPath
        if ($name.Contains(':')) { continue }
        # Een script dat de parameter eerst kopieert ($resolver = $Resolver) en daarna een standaard invult ($resolver = { ... }) normaliseert die parameter met opzet.
        if ($copied.Contains($name.ToLowerInvariant())) { continue }
        $functionParameters = @()
        for ($parent = $target.Node.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $functionParameters += @(& $names $parent.Body.ParamBlock $parent.Parameters)
            }
        }
        foreach ($parameter in @($scriptParameters + $functionParameters | Select-Object -Unique)) {
            if ($parameter -ieq $name -and $parameter -cne $name) {
                [void] $found.Add('$' + $name + ' (regel ' + $target.Variable.Extent.StartLineNumber + ') verbergt de parameter $' + $parameter)
            }
        }
    }
    return @($found.ToArray() | Select-Object -Unique)
}

Invoke-ImageTest -Name 'Variabelen: de controle vindt een lokale variabele die een parameter verbergt en laat een kopie van de parameter toe' -Action {
    $bad = @'
param([string] $Launcher = 'auto', [switch] $SelfTest)
function Start-Thing {
    param([string] $Path)
    $launcher = $null
    $selftest = 'skipped'
    foreach ($path in @('a')) { }
    $Path = 'x'
}
'@
    $found = @(Find-ShadowedParameter -Text $bad)
    Assert-Equal 3 $found.Count ('drie verborgen parameters: ' + ($found -join '; '))
    Assert-True (@($found -match 'launcher.*verbergt de parameter \$Launcher').Count -eq 1) '$launcher verbergt -Launcher'
    Assert-True (@($found -match 'selftest.*verbergt de parameter \$SelfTest').Count -eq 1) '$selftest verbergt -SelfTest'
    Assert-True (@($found -match 'path.*verbergt de parameter \$Path').Count -eq 1) 'de foreach-variabele $path verbergt $Path'
    $good = @'
param([string] $ShellPath, [scriptblock] $Resolver)
function Get-Thing {
    param([string] $Path)
    $shellPath = $ShellPath
    $resolver = $Resolver
    $Path = Join-Path $Path 'x'
    $other = 1
}
'@
    Assert-Equal 0 @(Find-ShadowedParameter -Text $good).Count 'een kopie van de parameter en een toewijzing in dezelfde hoofdletters zijn goed'
}

Invoke-ImageTest -Name 'Variabelen: geen script van de VM of de build-VM heeft een lokale variabele die een parameter verbergt' -Action {
    $imageRoot = Split-Path -Parent $PSScriptRoot
    $files = @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload\scripts') -Filter '*.ps1' -File) +
        @(Get-Item -LiteralPath (Join-Path $imageRoot 'payload\probe.ps1')) +
        @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'build\vm') -Filter '*.ps1' -File)
    Assert-True ($files.Count -ge 10) ('de scripts zijn gevonden: ' + $files.Count)
    # Bekend en onschuldig: de functie New-LockdownProvider bouwt een lokale hashtable $provider; de parameter -Provider wordt pas daarna (op scriptniveau) gelezen.
    $allowed = @('Lockdown.ps1|$provider')
    $violations = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        foreach ($line in @(Find-ShadowedParameter -Text ([IO.File]::ReadAllText($file.FullName)))) {
            $key = $file.Name + '|' + ($line -replace ' .*$', '')
            if ($allowed -contains $key) { continue }
            [void] $violations.Add($file.Name + ': ' + $line)
        }
    }
    Assert-Equal 0 $violations.Count ('lokale variabelen die een parameter verbergen: ' + ($violations -join '; '))
}

Write-TestSummary
