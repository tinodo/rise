Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

$registerScript = Join-Path $script:RuntimePayload 'scripts\register-host.ps1'
$agentName = 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.0.0.msi'
$bootLoaderName = 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64-1.0.0.0.msi'

# Een nep-token in de vorm van een JWT, pas tijdens de test samengesteld.
$header = 'ey' + 'JhbGciOiJSUzI1NiJ9'
$payload = 'ey' + 'JmYWtlIjoidG9rZW4tdm9vci1kZS10ZXN0In0'
$signature = 'c2lnbmF0dXJlLXZhbi1kZS10ZXN0LXRva2Vu'
$fakeToken = $header + '.' + $payload + '.' + $signature
$tokenParts = @($fakeToken, $payload, $signature)

function New-RegisterEnvironment {
    param([string] $FirstBootResult = 'success')
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    [void] (New-RuntimeRoot -Path $root)
    $lib = Join-Path $workspace 'lib'
    New-RuntimeLib -Path $lib
    [IO.File]::WriteAllText((Join-Path $root ('vendor\' + $agentName)), 'nep-agent')
    [IO.File]::WriteAllText((Join-Path $root ('vendor\' + $bootLoaderName)), 'nep-bootloader')
    if ($FirstBootResult) {
        [IO.File]::WriteAllText((Join-Path $root 'state\first-boot.json'), ('{"schemaVersion":1,"result":"' + $FirstBootResult + '"}'))
    }
    return @{ Workspace = $workspace; Root = $root; Lib = $lib; Runs = (New-Object System.Collections.Generic.List[string]) }
}

function Remove-RegisterEnvironment {
    param($Environment)
    Set-RiseRoot -Path 'C:\RISE'
    Clear-RiseRedaction
    Remove-RuntimeWorkspace -Path $Environment.Workspace
}

function New-RegisterProviders {
    param($Environment, [int[]] $ExitCodes = @(0, 0), [string[]] $Installed = @(), $PolicyValues = @{})
    $runs = $Environment.Runs
    $queue = New-Object System.Collections.Generic.Queue[int]
    foreach ($code in $ExitCodes) { $queue.Enqueue($code) }
    return @{
        Runner            = { param($File, $Arguments, $Seconds)
            [void] $runs.Add($File + '|' + $Arguments)
            return $queue.Dequeue()
        }.GetNewClosure()
        InstalledProducts = { , $Installed }.GetNewClosure()
        PolicyReader      = { param($Name) if ($PolicyValues.ContainsKey($Name)) { $PolicyValues[$Name] } else { $null } }.GetNewClosure()
    }
}

function Invoke-Register {
    param($Environment, [hashtable] $Providers, [string] $Token, [switch] $Apply, [string] $AgentMsi, [string] $BootLoaderMsi)
    $arguments = @{ RegistrationToken = $Token; Root = $Environment.Root; LibPath = $Environment.Lib; Providers = $Providers }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($AgentMsi) { $arguments['AgentMsi'] = $AgentMsi }
    if ($BootLoaderMsi) { $arguments['BootLoaderMsi'] = $BootLoaderMsi }
    $global:Error.Clear()
    $output = & $registerScript @arguments
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Lines = @($output); Text = (@($output) -join "`n") }
}

function Assert-NoToken {
    param([string] $Text, [string] $Where)
    foreach ($part in $tokenParts) {
        Assert-True (-not $Text.Contains($part)) "het token staat niet in $Where"
    }
}

function Get-EverythingWritten {
    param($Environment)
    $text = ''
    foreach ($file in @(Get-ChildItem -LiteralPath $Environment.Root -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.msi' -and $_.Name -ne 'RiseShell.exe' -and $_.Name -notlike '*.cip' })) {
        $text += [IO.File]::ReadAllText($file.FullName) + "`n"
    }
    return $text
}

Invoke-ImageTest -Name 'register-host: het plan toont de opdrachten met <token> en voert niets uit' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-NoToken -Text $result.Text -Where 'de uitvoer van het plan'
        Assert-True ($result.Text -match 'REGISTRATIONTOKEN=<token>') 'het plan toont de plaats van het token'
        Assert-True ($result.Text -match ('msiexec\.exe /i ".*' + [regex]::Escape($agentName) + '" /quiet /norestart REGISTRATIONTOKEN=<token>')) 'opdracht voor de agent'
        Assert-True ($result.Text -match ('msiexec\.exe /i ".*' + [regex]::Escape($bootLoaderName) + '" /quiet /norestart')) 'opdracht voor de boot loader'
        Assert-True ($result.Text -match 'Geen herstart') 'het plan zegt dat er niet wordt herstart'
        Assert-Equal 0 $environment.Runs.Count 'msiexec is niet gestart'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Root 'logs'))) 'geen logboek in een plan'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden onder de root'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ })) -join "`n") '$Error'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: weigert zonder geslaagde eerste start of met een onbruikbaar token' -Action {
    foreach ($state in $null, 'failed', 'running') {
        $environment = New-RegisterEnvironment -FirstBootResult $state
        try {
            $label = 'zonder bestand'
            if ($state) { $label = $state }
            $providers = New-RegisterProviders -Environment $environment
            foreach ($apply in $false, $true) {
                $result = if ($apply) { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply } else { Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken }
                Assert-Equal 1 $result.Exit "eerste start $label (apply=$apply): afsluitcode 1"
                Assert-True ($result.Text -match 'FOUT: de eerste start is niet geslaagd') "melding ($label)"
                Assert-NoToken -Text $result.Text -Where "de uitvoer ($label)"
            }
            Assert-Equal 0 $environment.Runs.Count "msiexec niet gestart ($label)"
            Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) "bestanden ($label)"
        }
        finally {
            Remove-RegisterEnvironment -Environment $environment
        }
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $badToken = $fakeToken + ' --extra-argument'
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $badToken -Apply
        Assert-Equal 1 $result.Exit 'een token met een spatie wordt geweigerd'
        Assert-True ($result.Text -match 'token-characters') 'alleen de reden'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij een onbruikbaar token'
        Assert-True (-not $result.Text.Contains('extra-argument')) 'ook niet een deel van het token'
        Assert-Equal 0 $environment.Runs.Count 'msiexec niet gestart'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden bij een onbruikbaar token'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: -Apply installeert eerst de agent met het token, dan de boot loader, en het token staat nergens' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit ('afsluitcode: ' + $result.Text)
        Assert-Equal 2 $environment.Runs.Count 'twee installaties'
        Assert-True ($environment.Runs[0] -like ('*\msiexec.exe|/i "*' + $agentName + '" /quiet /norestart REGISTRATIONTOKEN=*')) 'eerst de agent'
        Assert-True ($environment.Runs[0].EndsWith('REGISTRATIONTOKEN=' + $fakeToken)) 'de agent krijgt het token'
        Assert-True ($environment.Runs[1] -like ('*\msiexec.exe|/i "*' + $bootLoaderName + '" /quiet /norestart')) 'daarna de boot loader, zonder token'
        Assert-True ($environment.Runs[1] -notmatch '(?i)/l|MSIHIDDENPROPERTIES|REGISTRATIONTOKEN') 'geen log, geen token bij de boot loader'
        Assert-True ($environment.Runs[0] -notmatch '(?i)\s/l[\s*!ivwecpmoadx+]|/log') 'geen verbose log van msiexec'

        Assert-NoToken -Text $result.Text -Where 'de uitvoer'
        $log = [IO.File]::ReadAllText((Join-Path $environment.Root 'logs\register-host.log'))
        Assert-NoToken -Text $log -Where 'het logboek'
        Assert-True ($log -cmatch '\A[\x20-\x7e\r\n]+\z') 'logboek in ASCII'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden onder de root'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ })) -join "`n") '$Error'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -ExitCodes @(3010, 3010)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit 'exitcode 3010 telt als geslaagd (de engine herstart)'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $both = @('Remote Desktop Services Infrastructure Agent', 'Remote Desktop Agent Boot Loader')
        $providers = New-RegisterProviders -Environment $environment -Installed $both
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 0 $result.Exit 'al geinstalleerd: afsluitcode 0'
        Assert-Equal 0 $environment.Runs.Count 'niets opnieuw geinstalleerd'
        Assert-True ($result.Text -match 'overgeslagen') 'melding'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $explicitAgent = Join-Path $environment.Workspace 'eigen-agent.msi'
        $explicitBoot = Join-Path $environment.Workspace 'eigen-boot.msi'
        [IO.File]::WriteAllText($explicitAgent, 'x')
        [IO.File]::WriteAllText($explicitBoot, 'x')
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply -AgentMsi $explicitAgent -BootLoaderMsi $explicitBoot
        Assert-Equal 0 $result.Exit 'eigen paden'
        Assert-True ($environment.Runs[0].Contains($explicitAgent) -and $environment.Runs[1].Contains($explicitBoot)) 'de opgegeven bestanden worden gebruikt'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: een fout van msiexec of een provider lekt het token niet naar uitvoer, logboek of $Error' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -ExitCodes @(1603)
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'agent mislukt'
        Assert-True ($result.Text -match 'code 1603') 'de exitcode staat in de melding'
        Assert-Equal 1 $environment.Runs.Count 'de boot loader wordt niet meer geinstalleerd'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer na een fout'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden na een fout'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $runs = $environment.Runs
        $providers['Runner'] = { param($File, $Arguments, $Seconds) [void] $runs.Add('gestart'); throw ('msiexec stopte met ' + $Arguments + ' en tekst ' + $Arguments.Substring($Arguments.IndexOf('REGISTRATIONTOKEN=') + 18)) }.GetNewClosure()
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'msiexec gooit een fout'
        Assert-True ($result.Text -match 'msiexec-error') 'foutcode'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer als msiexec het token noemt'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden als msiexec het token noemt'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ + ' ' + $_.Exception.Message })) -join "`n") '$Error als msiexec het token noemt'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment
        $leak = $fakeToken
        $providers['InstalledProducts'] = { throw ('register kapot: ' + $leak) }.GetNewClosure()
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'een onverwachte fout'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij een onverwachte fout'
        Assert-NoToken -Text (Get-EverythingWritten -Environment $environment) 'bestanden bij een onverwachte fout'
        Assert-NoToken -Text ((@($global:Error | ForEach-Object { [string] $_ + ' ' + $_.Exception.Message })) -join "`n") '$Error bij een onverwachte fout'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: weigert te installeren als Windows Installer logt, of als een installatiebestand ontbreekt' -Action {
    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -PolicyValues @{ Logging = 'voicewarmup' }
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'logbeleid aan'
        Assert-True ($result.Text -match 'msi-logging-policy') 'reden'
        Assert-Equal 0 $environment.Runs.Count 'msiexec niet gestart'
        Assert-NoToken -Text $result.Text -Where 'de uitvoer bij logbeleid'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        $providers = New-RegisterProviders -Environment $environment -PolicyValues @{ Debug = 7 }
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'debugbeleid met bit 4'
        Assert-True ($result.Text -match 'msi-debug-policy') 'reden'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }

    $environment = New-RegisterEnvironment
    try {
        Remove-Item -LiteralPath (Join-Path $environment.Root ('vendor\' + $bootLoaderName))
        $providers = New-RegisterProviders -Environment $environment
        $result = Invoke-Register -Environment $environment -Providers $providers -Token $fakeToken -Apply
        Assert-Equal 1 $result.Exit 'boot loader ontbreekt'
        Assert-True ($result.Text -match 'msi-not-found') 'reden'
        Assert-Equal 0 $environment.Runs.Count 'niets geinstalleerd zonder compleet stel bestanden'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: in een eigen proces komt het token niet op de uitvoer of foutuitvoer' -Action {
    $environment = New-RegisterEnvironment
    try {
        $realProblems = Get-RiseMsiLoggingProblems
        $expectedExit = 0
        if (@($realProblems).Count -gt 0) { $expectedExit = 1 }
        $result = Invoke-RuntimeChildScript -Script $registerScript -Arguments @('-RegistrationToken', $fakeToken, '-Root', $environment.Root, '-LibPath', $environment.Lib)
        Assert-Equal $expectedExit $result.ExitCode ('plan in een eigen proces: ' + $result.Stdout + $result.Stderr)
        Assert-NoToken -Text $result.Stdout -Where 'stdout'
        Assert-NoToken -Text $result.Stderr -Where 'stderr'
        if ($expectedExit -eq 0) { Assert-True ($result.Stdout -match 'REGISTRATIONTOKEN=<token>') 'het plan toont <token>' }
        $bad = Invoke-RuntimeChildScript -Script $registerScript -Arguments @('-RegistrationToken', ($fakeToken + 'a b'), '-Root', $environment.Root, '-LibPath', $environment.Lib)
        Assert-NoToken -Text ($bad.Stdout + $bad.Stderr) 'uitvoer bij een onbruikbaar token'
    }
    finally {
        Remove-RegisterEnvironment -Environment $environment
    }
}

Invoke-ImageTest -Name 'register-host: de code herstart de machine niet, gebruikt geen transcript en laat het token niet in een logbestand van msiexec komen' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($registerScript, [ref] $tokens, [ref] $errors)
    Assert-Equal 0 $errors.Count 'syntaxis'
    $forbidden = '(?i)restart-computer|stop-computer|shutdown|start-transcript|write-host|write-verbose|write-debug|write-information'
    foreach ($command in @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $name = $command.GetCommandName()
        if ($name) { Assert-True ($name -notmatch $forbidden) "register-host.ps1 roept $name niet aan" }
    }
    $moduleText = [IO.File]::ReadAllText((Join-Path $script:RuntimeLib 'RiseVm.psm1'))
    $moduleAst = [System.Management.Automation.Language.Parser]::ParseInput($moduleText, [ref] $tokens, [ref] $errors)
    $install = @($moduleAst.FindAll({ param($node) ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq 'Invoke-RiseMsiInstall') }, $true))
    Assert-Equal 1 $install.Count 'Invoke-RiseMsiInstall bestaat'
    $installText = $install[0].Extent.Text
    Assert-True ($installText -notmatch '(?i)/l\*|/log|MSIHIDDENPROPERTIES|Start-Transcript') 'geen logbestand van msiexec en geen MsiHiddenProperties'
}

Write-TestSummary
