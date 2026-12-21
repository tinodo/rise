Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Dit bestand draait in PowerShell 7: daar bestaat Test-Json met -SchemaFile (in 5.1 niet).
$policyDirectory = Join-Path (Get-ImageRoot) 'policy'
$schemaDirectory = Join-Path (Get-ImageRoot) 'schemas'
$modulePath = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1'

function Test-JsonFile {
    param([string] $Path, [string] $Schema)
    $raw = [System.IO.File]::ReadAllText($Path)
    $errors = $null
    $valid = [bool] (Test-Json -Json $raw -SchemaFile (Join-Path $schemaDirectory $Schema) -ErrorAction SilentlyContinue -ErrorVariable errors)
    return [pscustomobject]@{ Valid = $valid; Error = (@($errors) -join ' ') }
}

Invoke-ImageTest -Name 'Schema: elk bestand onder policy/registry en policy/firewall volgt zijn schema' -Action {
    $registryFiles = @(Get-ChildItem -LiteralPath (Join-Path $policyDirectory 'registry') -Filter '*.json' -File)
    $firewallFiles = @(Get-ChildItem -LiteralPath (Join-Path $policyDirectory 'firewall') -Filter '*.json' -File)
    Assert-True ($registryFiles.Count -ge 6) 'zes registerbestanden: rds, windows, defender, edge, office, shell'
    Assert-True ($firewallFiles.Count -ge 1) 'een firewallbestand'
    foreach ($file in $registryFiles) {
        $result = Test-JsonFile $file.FullName 'registry.schema.json'
        Assert-True $result.Valid "$($file.Name) volgt registry.schema.json: $($result.Error)"
    }
    foreach ($file in $firewallFiles) {
        $result = Test-JsonFile $file.FullName 'firewall.schema.json'
        Assert-True $result.Valid "$($file.Name) volgt firewall.schema.json: $($result.Error)"
    }
}

Invoke-ImageTest -Name 'Schema: de controle is niet leeg (een fout in een kopie wordt gevonden)' -Action {
    $workspace = New-TestWorkspace
    try {
        $registry = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'registry\rds.json'))
        $bad = $registry.Replace('"scope": "machine"', '"scope": "user"')
        Assert-True ($bad -ne $registry) 'de kopie is aangepast'
        $badPath = Join-Path $workspace 'rds.json'
        [System.IO.File]::WriteAllText($badPath, $bad, (New-Object System.Text.UTF8Encoding($false)))
        Assert-True (-not (Test-JsonFile $badPath 'registry.schema.json').Valid) 'een onbekende scope wordt geweigerd'

        $firewall = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'firewall\base.json'))
        $bad = $firewall.Replace('"name": "rise-dns-client-udp"', '"name": "dns-client-udp"')
        Assert-True ($bad -ne $firewall) 'de kopie is aangepast'
        [System.IO.File]::WriteAllText($badPath, $bad, (New-Object System.Text.UTF8Encoding($false)))
        Assert-True (-not (Test-JsonFile $badPath 'firewall.schema.json').Valid) 'een naam zonder rise- wordt geweigerd'
    }
    finally { Remove-TestWorkspace -Path $workspace }
}

Invoke-ImageTest -Name 'Bestanden: alleen JSON en README, UTF-8 zonder BOM, met LF' -Action {
    foreach ($directory in @('registry', 'firewall')) {
        foreach ($file in (Get-ChildItem -LiteralPath (Join-Path $policyDirectory $directory) -File)) {
            Assert-True (@('.json', '.md') -contains $file.Extension.ToLowerInvariant()) "onverwacht bestand: $directory\$($file.Name)"
            $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
            Assert-True ($bytes.Length -gt 0) "$($file.Name) is niet leeg"
            $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
            Assert-True (-not $hasBom) "$($file.Name) heeft geen BOM"
            Assert-True ($bytes -notcontains 13) "$($file.Name) heeft alleen LF als regeleinde"
        }
    }
}

Invoke-ImageTest -Name 'README: de open punten staan erin, ook dat regels per gebruiker op uitgaand verkeer niet gemeten zijn' -Action {
    $registryReadme = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'registry\README.md'))
    $firewallReadme = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'firewall\README.md'))
    Assert-True ($registryReadme -match '(?m)^#+ Open punten') 'registry: kopje Open punten'
    Assert-True ($firewallReadme -match '(?m)^#+ Open punten') 'firewall: kopje Open punten'
    Assert-True ($firewallReadme -match 'proef 5') 'firewall: verwijst naar proef 5'
    Assert-True ($firewallReadme -match 'localUser|per gebruiker') 'firewall: legt uit waarom er geen regel per gebruiker is'
    Assert-True ($registryReadme -match 'fDisableCam') 'registry: legt uit waarom fDisableCam niet is gezet'
    Assert-True ($registryReadme -match 'TS_START_PROGRAM_2') 'registry: legt uit waarom de machinevariant van het startprogramma niet is gebruikt'
}

Invoke-ImageTest -Name 'README: de live-metingen, de samenvoeg-route en de veilige route voor de firewall staan erin' -Action {
    $registryReadme = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'registry\README.md'))
    $firewallReadme = [System.IO.File]::ReadAllText((Join-Path $policyDirectory 'firewall\README.md'))
    Assert-True ($registryReadme -match '(?m)^## Live gemeten') 'registry: kopje Live gemeten'
    Assert-True ($registryReadme -match '(?m)^### Nog niet gemeten') 'registry: kopje Nog niet gemeten'
    Assert-True ($registryReadme -match 'Merge-RiseRegistryPol') 'registry: noemt Merge-RiseRegistryPol'
    Assert-True ($registryReadme -match 'gpt\.ini') 'registry: noemt gpt.ini'
    Assert-True ($firewallReadme -match '(?m)^## Live gemeten') 'firewall: kopje Live gemeten'
    Assert-True ($firewallReadme -match '(?m)^### Nog niet gemeten') 'firewall: kopje Nog niet gemeten'
    Assert-True ($firewallReadme -match '-OnlySteps') 'firewall: noemt -OnlySteps'
}

Invoke-ImageTest -Name 'Module: de vaste functienamen en parameters, en alles wat de machine verandert is standaard een plan' -Action {
    Import-Module $modulePath -Force
    try {
        $commands = @{}
        foreach ($command in (Get-Command -Module RisePolicy)) { $commands[$command.Name] = $command }
        $required = @{
            'ConvertTo-RiseRegistryPol' = @('Settings', 'Scope', 'Path')
            'Read-RiseRegistryPol' = @('Path')
            'Merge-RiseRegistryPol' = @('Path', 'Source')
            'Update-RiseGptIni' = @('Path', 'Scope')
            'Get-RiseRegistrySettings' = @('Directory')
            'Get-RiseEdgeRegistrySettings' = @('Sites', 'StartPage')
            'Get-RiseFirewallRules' = @('Directory')
            'Get-RiseFirewallPlan' = @('Rules', 'Resolver', 'ProfileApps')
            'Invoke-RiseFirewallPlan' = @('Plan', 'Apply')
        }
        foreach ($name in $required.Keys) {
            Assert-True $commands.ContainsKey($name) "$name wordt geexporteerd"
            foreach ($parameter in $required[$name]) {
                Assert-True $commands[$name].Parameters.ContainsKey($parameter) "$name heeft de parameter $parameter"
            }
        }
        $apply = $commands['Invoke-RiseFirewallPlan'].Parameters['Apply']
        Assert-True ($apply.SwitchParameter) 'Apply is een schakelaar'
        Assert-True (-not $apply.Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory })) 'Apply is niet verplicht: zonder is het een plan'
        Assert-True ($commands['Invoke-RiseFirewallPlan'].Parameters.ContainsKey('WhatIf')) 'Invoke-RiseFirewallPlan kent -WhatIf'
        Assert-True ($commands['ConvertTo-RiseRegistryPol'].Parameters.ContainsKey('WhatIf')) 'ConvertTo-RiseRegistryPol kent -WhatIf'
        Assert-True ($commands['Merge-RiseRegistryPol'].Parameters.ContainsKey('WhatIf')) 'Merge-RiseRegistryPol kent -WhatIf'
        Assert-True ($commands['Update-RiseGptIni'].Parameters.ContainsKey('WhatIf')) 'Update-RiseGptIni kent -WhatIf'
        Assert-True ($commands['Get-RiseFirewallPlan'].Parameters['Resolver'].ParameterType -eq [scriptblock]) 'de resolver is een scriptblock'
    }
    finally { Remove-Module RisePolicy -Force -ErrorAction SilentlyContinue }
}

Write-TestSummary
