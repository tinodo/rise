Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De scripts van de VM draaien in Windows PowerShell 5.1 en worden door de taak RISE First Boot (first-boot.ps1), door Run Command en door de extensies (acceptance.ps1, register-host.ps1) met de call-operator gestart
# (zie image/payload/README.md, 'Een script van de VM starten'), maar een mens of een oudere opdracht kan ze nog met -File starten, net als Install-Packs.ps1 het install.ps1 van een pakket. In een script met [CmdletBinding()]
# (alle scripts van de VM) vult Windows
# PowerShell 5.1 $PSScriptRoot onder -File pas in het scriptlichaam en nog niet tijdens het berekenen van de standaardwaarden van param() (PowerShell/PowerShell #4688). Een standaardwaarde als
# [string] $LibPath = (Join-Path $PSScriptRoot 'lib') faalt daardoor met 'Cannot bind argument to parameter Path because it is an empty string', voor het script
# een regel logboek of staat heeft geschreven. Zo bleef de eerste start van de eerste test-VM uit: first-boot.ps1 stierf bij het binden van de parameters.
# De tests van het script zelf starten het met & of via dot-sourcing, of geven -LibPath mee; daar valt dit niet op.
#
# Deze toets leest de syntaxisboom van elk script van de VM (ook de functies erin en de modules) en eist:
#   1. geen standaardwaarde van een parameter die $PSScriptRoot, $PSCommandPath of $MyInvocation gebruikt;
#   2. geen standaardwaarde die een relatief pad is (bijvoorbeeld '.\lib' of 'bin\lib': dat hangt af van de huidige map, en de taak start in System32);
#   3. in een script (niet in een functie) geen standaardwaarde die een functie van de RISE-modules aanroept: de modules laadt het scriptlichaam pas daarna.
# Een standaardwaarde die van het scriptlichaam afhangt, hoort in het lichaam: if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }.
# Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.

$script:SpecialVariables = @('PSScriptRoot', 'PSCommandPath', 'MyInvocation')

# De problemen in de standaardwaarden van de parameters van een broncode: een lijst met 'regel N: ...'. $IsModule zegt dat het een module is (daar geldt regel 3 niet).
function Get-ParamDefaultProblem {
    param([Parameter(Mandatory)][string] $Source, [bool] $IsModule = $false)

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Source, [ref] $tokens, [ref] $errors)
    if (@($errors).Count -gt 0) { return , @('parseerfout: ' + $errors[0].Message) }
    $problems = New-Object System.Collections.Generic.List[string]
    $parameters = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] -and $null -ne $node.DefaultValue }, $true)
    foreach ($parameter in $parameters) {
        $default = $parameter.DefaultValue
        $where = 'regel ' + $parameter.Extent.StartLineNumber + ' (' + $parameter.Name.Extent.Text + ')'
        $variables = $default.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
        foreach ($variable in $variables) {
            if ($script:SpecialVariables -contains $variable.VariablePath.UserPath) {
                [void] $problems.Add($where + ': de standaardwaarde gebruikt $' + $variable.VariablePath.UserPath + ', dat Windows PowerShell 5.1 onder -File nog niet heeft gevuld')
            }
        }
        $strings = $default.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)
        foreach ($string in $strings) {
            if ($string -ne $default) { continue }
            $value = [string] $string.Value
            $isUrl = $value -match '^[A-Za-z][A-Za-z0-9+.-]*://'
            if (($value.Contains('\') -or $value.Contains('/')) -and -not $isUrl -and -not [System.IO.Path]::IsPathRooted($value)) {
                [void] $problems.Add($where + ': de standaardwaarde is een relatief pad (' + $value + '): dat hangt af van de huidige map')
            }
        }
        $isScriptLevel = ($null -ne $ast.ParamBlock) -and ($parameter.Parent -eq $ast.ParamBlock)
        if ($isScriptLevel -and -not $IsModule) {
            $commands = $default.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
            foreach ($command in $commands) {
                $name = [string] $command.GetCommandName()
                if ($name -match '-Rise[A-Za-z]*$') {
                    [void] $problems.Add($where + ': de standaardwaarde roept ' + $name + ' aan, maar het scriptlichaam laadt de modules pas na het binden van de parameters')
                }
            }
        }
    }
    return , $problems.ToArray()
}

# De scripts van de VM: alles wat op de VM komt en met -File kan starten.
function Get-VmScriptFile {
    $image = Get-ImageRoot
    $found = New-Object System.Collections.Generic.List[object]
    $roots = @(
        @{ Path = 'payload'; Recurse = $true },
        @{ Path = 'build\vm'; Recurse = $false },
        @{ Path = 'build\runcommand'; Recurse = $false },
        @{ Path = 'packs'; Recurse = $true },
        @{ Path = 'policy'; Recurse = $true })
    foreach ($root in $roots) {
        $directory = Join-Path $image $root.Path
        if (-not (Test-Path -LiteralPath $directory -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -Recurse:([bool] $root.Recurse))) {
            if (@('.ps1', '.psm1') -contains $file.Extension.ToLowerInvariant()) { [void] $found.Add($file) }
        }
    }
    return , $found.ToArray()
}

Invoke-ImageTest -Name 'Een param-standaardwaarde met $PSScriptRoot of $MyInvocation, een relatief pad of een RISE-functie wordt gevonden' -Action {
    $bad = Get-ParamDefaultProblem -Source 'param([string] $LibPath = (Join-Path $PSScriptRoot ''lib''))'
    Assert-Equal 1 @($bad).Count 'de standaardwaarde met $PSScriptRoot'
    Assert-True ($bad[0] -match '\$PSScriptRoot' -and $bad[0] -match 'regel 1 \(\$LibPath\)') ('de melding noemt de variabele en de parameter: ' + $bad[0])
    $invocation = Get-ParamDefaultProblem -Source 'param([string] $Dir = (Split-Path -Parent $MyInvocation.MyCommand.Path))'
    Assert-True (@($invocation).Count -eq 1 -and $invocation[0] -match '\$MyInvocation') '$MyInvocation'
    $command = Get-ParamDefaultProblem -Source 'param([string] $Dir = $PSCommandPath)'
    Assert-True (@($command).Count -eq 1 -and $command[0] -match '\$PSCommandPath') '$PSCommandPath'
    $nested = Get-ParamDefaultProblem -Source "function Get-Thing {`n    param([string] `$Path = (Join-Path `$PSScriptRoot 'x'))`n    `$Path`n}"
    Assert-True (@($nested).Count -eq 1 -and $nested[0] -match 'regel 2') 'ook een functie in een script of module wordt gelezen'
    $inModule = Get-ParamDefaultProblem -IsModule $true -Source "function Get-Thing {`n    param([string] `$Path = `$PSScriptRoot)`n}"
    Assert-Equal 1 @($inModule).Count 'ook in een module (daar is het niet nodig en het houdt de regel eenvoudig)'
    foreach ($relative in @('.\lib', 'bin\lib', 'image/build/x.json', '..\policy')) {
        $problem = Get-ParamDefaultProblem -Source ('param([string] $Path = ''' + $relative + ''')')
        Assert-True (@($problem).Count -eq 1 -and $problem[0] -match 'relatief pad') ('een relatief pad: ' + $relative)
    }
    $module = Get-ParamDefaultProblem -Source 'param([string] $Path = (Get-RisePath -Name Bin))'
    Assert-True (@($module).Count -eq 1 -and $module[0] -match 'Get-RisePath') 'een RISE-functie in een scriptparameter'
    $inFunction = Get-ParamDefaultProblem -Source "function Get-Thing {`n    param([string] `$Path = (Get-RisePath -Name Bin))`n}"
    Assert-Equal 0 @($inFunction).Count 'in een functie is de module al geladen: dat mag'
    $broken = Get-ParamDefaultProblem -Source 'param([string] $Path = '
    Assert-True (@($broken).Count -eq 1 -and $broken[0] -match 'parseerfout') 'een script dat niet parseert, is een probleem'
}

Invoke-ImageTest -Name 'Wat wel mag: vaste paden, een URL, een andere parameter, een omgevingsvariabele en het scriptlichaam' -Action {
    $good = @(
        'param([string] $Root = ''C:\RISE'', [string] $LibPath = (Join-Path $Root ''bin\lib''))',
        'param([string] $Directory = (Join-Path $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }) ''RISE\Shell''))',
        'param([string] $Uri = ''http://169.254.169.254/metadata/instance'')',
        'param([string] $Name = ''RISE First Boot'', [int] $Seconds = 20, [switch] $Apply, [hashtable] $Providers)',
        'param([string] $LibPath)' + "`n" + 'if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot ''lib'' }',
        'param([string] $WindowsDirectory = $env:WINDIR)')
    foreach ($source in $good) {
        $problems = Get-ParamDefaultProblem -Source $source
        Assert-Equal 0 @($problems).Count ('geen probleem voor: ' + ($source -replace '\s+', ' ') + ' ' + ($problems -join '; '))
    }
}

Invoke-ImageTest -Name 'Elk script van de VM heeft geen param-standaardwaarde die van $PSScriptRoot, $MyInvocation, een relatief pad of een RISE-functie afhangt' -Action {
    $files = Get-VmScriptFile
    $names = @($files | ForEach-Object { $_.Name })
    foreach ($required in 'first-boot.ps1', 'acceptance.ps1', 'apply-profile.ps1', 'prehydrate-firewall.ps1', 'register-host.ps1', 'Install-FirstBootTask.ps1', 'Install-BootCanaryTask.ps1', 'Install-UpdateGuardTask.ps1', 'update-guard.ps1', 'build-shell.ps1', 'probe.ps1',
        'Prepare-Capture.ps1', 'Install-Payload.ps1', 'Diagnose-FirstBoot.ps1', 'Start-FirstBootTask.ps1', 'RiseVm.psm1') {
        Assert-True ($names -contains $required) ('de toets leest ' + $required)
    }
    Assert-True ($files.Count -ge 25) ('de toets leest alle scripts van de VM (' + $files.Count + ' bestanden)')
    $all = New-Object System.Collections.Generic.List[string]
    foreach ($file in $files) {
        $source = [System.IO.File]::ReadAllText($file.FullName)
        $problems = Get-ParamDefaultProblem -Source $source -IsModule ($file.Extension -eq '.psm1')
        foreach ($problem in $problems) {
            $relative = $file.FullName.Substring((Get-ImageRoot).Length + 1)
            [void] $all.Add($relative + ': ' + $problem)
        }
    }
    Assert-Equal 0 $all.Count ('standaardwaarden die onder -File in Windows PowerShell 5.1 falen: ' + ($all -join ' | '))
}

# De oplossing is niet alleen de standaardwaarde weghalen: het script moet zijn standaard houden. Het lichaam vult hem in.
Invoke-ImageTest -Name 'De scripts die vroeger $PSScriptRoot in param() hadden, vullen hun standaard in het lichaam' -Action {
    $image = Get-ImageRoot
    $entries = @(
        @{ File = 'payload\scripts\first-boot.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\acceptance.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\apply-profile.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\prehydrate-firewall.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\register-host.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\Install-FirstBootTask.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\Install-BootCanaryTask.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\Install-UpdateGuardTask.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\scripts\update-guard.ps1'; Parameter = 'LibPath'; Leaf = 'lib' },
        @{ File = 'payload\shell\build-shell.ps1'; Parameter = 'SourcePath'; Leaf = 'RiseShell.cs' })
    foreach ($entry in $entries) {
        $path = Join-Path $image $entry.File
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 @($errors).Count ($entry.File + ' parseert')
        $parameter = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $entry.Parameter })
        Assert-Equal 1 $parameter.Count ($entry.File + ' heeft de parameter ' + $entry.Parameter)
        Assert-True ($null -eq $parameter[0].DefaultValue) ($entry.File + ': de parameter ' + $entry.Parameter + ' heeft geen standaardwaarde in param()')
        $assignments = @($ast.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.IfStatementAst] -and
                $_.Clauses[0].Item2.Extent.Text -match ('\$' + $entry.Parameter + '\s*=\s*Join-Path\s+\$PSScriptRoot\s+''' + [regex]::Escape($entry.Leaf) + '''') -and
                $_.Clauses[0].Item1.Extent.Text -match ('IsNullOrEmpty\(\$' + $entry.Parameter + '\)')
            })
        Assert-Equal 1 $assignments.Count ($entry.File + ': het lichaam vult $' + $entry.Parameter + ' in met Join-Path $PSScriptRoot ''' + $entry.Leaf + '''')
        # De standaard moet er staan voor de eerste andere regel die de parameter gebruikt (bijvoorbeeld het laden van de modules).
        $statements = @($ast.EndBlock.Statements)
        $assignmentIndex = [array]::IndexOf($statements, $assignments[0])
        $firstUse = -1
        for ($i = 0; $i -lt $statements.Count; $i++) {
            if ($i -eq $assignmentIndex) { continue }
            $uses = $statements[$i].FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -eq $entry.Parameter }, $true)
            if ($uses.Count -gt 0) { $firstUse = $i; break }
        }
        Assert-True ($firstUse -gt $assignmentIndex) ($entry.File + ': de standaard staat voor de eerste regel die $' + $entry.Parameter + ' gebruikt (regel ' + $statements[$assignmentIndex].Extent.StartLineNumber + ' tegen ' + $(if ($firstUse -ge 0) { $statements[$firstUse].Extent.StartLineNumber } else { 'geen' }) + ')')
    }
}

Write-TestSummary
