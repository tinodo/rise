Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\ImageBuild.Lib.ps1')

# De stappen van het Image Builder-sjabloon. De stappen na de pakketten en de controle van het buildnummer maakt
# ImageBuild.Lib.ps1 kant-en-klaar. Deze tests lezen ze uit de parameters van het sjabloon, en voeren de regels uit in Windows
# PowerShell 5.1, zoals Image Builder dat op de VM doet.

$imageRoot = Get-ImageRoot
$repositoryRoot = Get-RepositoryRoot
$bicepFile = Join-Path $imageRoot 'bicep\image-template.bicep'
$sha = ('a' * 40)
$now = [datetime]::Parse('2026-12-21T20:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
$windowsPowerShell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'

function New-RealParameterSet {
    param([object] $Config)

    if ($null -eq $Config) {
        $Config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
    }
    $steps = @(Read-PostPackStep -RepositoryRoot $repositoryRoot -Repository 'tinodo/rise' -CommitSha $sha)
    $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
    return [pscustomobject]@{
        Steps = $steps
        Set = New-ImageBuildParameters -Config $Config -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' `
            -ManifestJson $manifest -PayloadScriptSha256 ('b' * 64) -PostPackSteps $steps -Now $now
    }
}

# Draait de regels van een inline-stap als bestand in Windows PowerShell 5.1 en geeft de afsluitcode en de uitvoer terug.
function Invoke-InlineStep {
    param([Parameter(Mandatory)] [object] $Customizer, [Parameter(Mandatory)] [string] $Directory)

    $path = Join-Path $Directory ('inline-' + $Customizer['name'] + '-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [IO.File]::WriteAllText($path, (($Customizer['inline'] -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $windowsPowerShell -NoProfile -ExecutionPolicy Bypass -File $path 2>&1 | ForEach-Object { $_.ToString() })
        $exit = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $exit; Output = ($output -join "`n") }
}

$workspace = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Stappen na de pakketten: elke stap uit post-pack-steps.json is een File-stap met een PowerShell-stap die het script met -Apply aanroept' -Action {
        $real = New-RealParameterSet
        $customizers = @($real.Set.Template.postPackCustomizers)
        Assert-True ($real.Steps.Count -ge 4) 'shell, policy, firstboot en lockdown staan in post-pack-steps.json'
        Assert-Equal (2 * $real.Steps.Count) $customizers.Count 'twee stappen in het sjabloon per stap'
        Assert-Equal 'lockdown' $customizers[$customizers.Count - 1]['name'] 'de lockdown is de laatste stap: er volgt geen herstart en geen andere stap'
        Assert-Equal 'PowerShell' $customizers[$customizers.Count - 1]['type'] 'en het is een PowerShell-stap'
        for ($i = 0; $i -lt $real.Steps.Count; $i++) {
            $step = $real.Steps[$i]
            $file = $customizers[2 * $i]
            $call = $customizers[2 * $i + 1]
            Assert-Equal 'File' $file['type'] "stap $($step.name): eerst het bestand"
            Assert-Equal "file-$($step.name)" $file['name'] "stap $($step.name): naam van de File-stap"
            Assert-Equal $step.scriptUri $file['sourceUri'] "stap $($step.name): het script komt van GitHub bij de vaste commit"
            Assert-True ($file['sourceUri'] -match "^https://raw\.githubusercontent\.com/tinodo/rise/$sha/image/build/vm/[A-Za-z-]+\.ps1$") "stap $($step.name): niet van een branch"
            Assert-True ($file['sha256Checksum'] -match '^[0-9a-f]{64}$') "stap $($step.name): met een controlesom"
            Assert-Equal "C:\Windows\Temp\rise-step-$($step.name).ps1" $file['destination'] "stap $($step.name): het script komt op een vast pad"
            Assert-Equal 'PowerShell' $call['type'] "stap $($step.name): dan de aanroep"
            Assert-Equal $step.name $call['name'] "stap $($step.name): naam van de PowerShell-stap"
            Assert-True ($call['runElevated'] -eq $true -and $call['runAsSystem'] -eq $true) "stap $($step.name): als beheerder en als SYSTEM"
            Assert-True ($null -eq $call['scriptUri']) "stap $($step.name): geen scriptUri: Image Builder geeft daaraan geen argumenten mee"
            $inline = @($call['inline'])
            $invocation = @($inline | Where-Object { $_ -match '^\s*& ' })
            Assert-Equal 1 $invocation.Count "stap $($step.name): een aanroep van het script"
            Assert-True ($invocation[0] -match ("^\s*& 'C:\\Windows\\Temp\\rise-step-" + [regex]::Escape($step.name) + "\.ps1' -Apply( |$)")) "stap $($step.name): de aanroep geeft -Apply mee: $($invocation[0].Trim())"
            Assert-Equal 'exit $code' $inline[$inline.Count - 1] "stap $($step.name): de stap geeft de afsluitcode van het script door"
            Assert-True (@($inline | Where-Object { $_ -match "Remove-Item -LiteralPath 'C:\\Windows\\Temp\\rise-step-$([regex]::Escape($step.name))\.ps1' -Force" }).Count -eq 1) "stap $($step.name): het tijdelijke script wordt opgeruimd"
            Assert-True (@($inline | Where-Object { $_ -match '^\s*\[' }).Count -eq 0) "stap $($step.name): geen regel begint met [ (Azure Resource Manager leest dat als een expressie)"
        }
        $policy = $customizers | Where-Object { $_['name'] -eq 'policy' }
        Assert-True (@($policy['inline'] | Where-Object { $_ -match "-Apply -AppControlMode 'audit'$" }).Count -eq 1) 'Build-Policy krijgt -AppControlMode uit de configuratie (rise-test-aib.json: audit)'
        $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
        $config.appControl.mode = 'enforced'
        $enforced = (New-RealParameterSet -Config $config).Set.Template.postPackCustomizers | Where-Object { $_['name'] -eq 'policy' }
        Assert-True (@($enforced['inline'] | Where-Object { $_ -match "-Apply -AppControlMode 'enforced'$" }).Count -eq 1) 'met appControl.mode enforced krijgt het script enforced'
        $others = @($customizers | Where-Object { $_['type'] -eq 'PowerShell' -and $_['name'] -ne 'policy' })
        foreach ($other in $others) {
            Assert-True (@($other['inline'] | Where-Object { $_ -match "^\s*& .*\.ps1' -Apply$" }).Count -eq 1) "stap $($other['name']) krijgt alleen -Apply"
        }
        $config.PSObject.Properties.Remove('appControl')
        $fallback = (New-RealParameterSet -Config $config).Set.Template.postPackCustomizers | Where-Object { $_['name'] -eq 'policy' }
        Assert-True (@($fallback['inline'] | Where-Object { $_ -match "-AppControlMode 'audit'$" }).Count -eq 1) 'zonder de sectie appControl geldt audit, ook op de VM'
    }

    Invoke-ImageTest -Name 'Stappen na de pakketten: de regels voeren het script uit met -Apply, geven de afsluitcode door en ruimen op (Windows PowerShell 5.1)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) {
            'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host
            return
        }
        $temp = Join-Path $workspace 'steps'
        New-Item -ItemType Directory -Path $temp | Out-Null
        $log = Join-Path $temp 'calls.log'
        $steps = @(Read-PostPackStep -RepositoryRoot $repositoryRoot -Repository 'tinodo/rise' -CommitSha $sha)
        $cases = @(
            @{ Body = 'exit 0'; Exit = 0; Label = 'een geslaagde stap'; All = $true },
            @{ Body = "Write-Output 'FOUT: iets'; exit 1"; Exit = 1; Label = 'een stap die afsluitcode 1 meldt, zoals de scripts doen'; All = $true },
            @{ Body = 'exit 7'; Exit = 7; Label = 'een andere afsluitcode'; All = $false },
            @{ Body = "Write-Output 'klaar'"; Exit = 0; Label = 'een stap zonder exit'; All = $false },
            @{ Body = "throw 'kapot'"; Exit = 1; Label = 'een stap die een fout gooit'; All = $false })
        foreach ($step in $steps) {
            foreach ($case in $cases) {
                if (-not $case.All -and $step.name -ne 'policy') { continue }
                if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
                $customizers = @(ConvertTo-PostPackCustomizer -Step $step -Value @{ appControlMode = 'enforced' } -TempDirectory $temp)
                $scriptPath = $customizers[0]['destination']
                Assert-Equal (Join-Path $temp "rise-step-$($step.name).ps1") $scriptPath 'het pad volgt de map'
                $body = "param([switch] `$Apply, [string] `$AppControlMode)`r`n" +
                    "[IO.File]::AppendAllText('$log', 'Apply=' + `$Apply.IsPresent + ' AppControlMode=' + `$AppControlMode + ""``n"")`r`n" + $case.Body + "`r`n"
                [IO.File]::WriteAllText($scriptPath, $body, [Text.Encoding]::ASCII)
                $result = Invoke-InlineStep -Customizer $customizers[1] -Directory $temp
                Assert-Equal $case.Exit $result.ExitCode "stap $($step.name), $($case.Label): afsluitcode $($case.Exit)"
                Assert-True (-not (Test-Path -LiteralPath $scriptPath)) "stap $($step.name), $($case.Label): het tijdelijke script is weg"
                $calls = @(Get-Content -LiteralPath $log)
                Assert-Equal 1 $calls.Count "stap $($step.name), $($case.Label): het script draaide een keer"
                $expectedMode = if ($step.name -eq 'policy') { 'enforced' } else { '' }
                Assert-Equal "Apply=True AppControlMode=$expectedMode" $calls[0] "stap $($step.name), $($case.Label): met -Apply en de goede argumenten"
            }
        }
    }

    Invoke-ImageTest -Name 'Stappen na de pakketten: argumenten, namen en volgorde worden gecontroleerd' -Action {
        $repo = Join-Path $workspace 'repo'
        New-Item -ItemType Directory -Path (Join-Path $repo 'image\build\vm') -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $repo 'image\build\vm\a.ps1'), "exit 0`n")
        [IO.File]::WriteAllText((Join-Path $repo 'image\build\vm\b.ps1'), "exit 0`n")
        $write = {
            param([string] $Json)
            [IO.File]::WriteAllText((Join-Path $repo 'image\build\post-pack-steps.json'), $Json)
            return @(Read-PostPackStep -RepositoryRoot $repo -Repository 'tinodo/rise' -CommitSha $sha)
        }
        $good = & $write '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode","value":"snel"},{"parameter":"AppControlMode","source":"appControlMode"}]},{"name":"twee","path":"image/build/vm/b.ps1"}]}'
        Assert-Equal 2 $good.Count 'twee stappen'
        Assert-Equal 2 @($good[0].arguments).Count 'twee argumenten'
        Assert-Equal 0 @($good[1].arguments).Count 'een stap zonder argumenten heeft een lege lijst'
        $bad = @(
            @{ Pattern = 'ongeldig'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"-Apply","value":"x"}]}]}' },
            @{ Pattern = 'geeft de build zelf mee'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Apply","value":"x"}]}]}' },
            @{ Pattern = 'precies een'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode"}]}]}' },
            @{ Pattern = 'precies een'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode","value":"x","source":"appControlMode"}]}]}' },
            @{ Pattern = 'onbekende source'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode","source":"geheim"}]}]}' },
            @{ Pattern = 'tekens die niet'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode","value":"x; Remove-Item C:\\"}]}]}' },
            @{ Pattern = 'tekens die niet'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1","arguments":[{"parameter":"Mode","value":"a'' b"}]}]}' },
            @{ Pattern = 'meer dan een keer'; Json = '{"schemaVersion":1,"steps":[{"name":"een","path":"image/build/vm/a.ps1"},{"name":"een","path":"image/build/vm/b.ps1"}]}' })
        foreach ($case in $bad) {
            Assert-Throws { & $write $case.Json } $case.Pattern "geweigerd: $($case.Pattern)"
        }

        $manifest = '{"schemaVersion":1,"commit":"' + $sha + '","generatedUtc":"2026-12-21T20:00:00Z","files":[]}'
        $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
        foreach ($reserved in 'install-packs', 'install-payload', 'windows-update', 'verify-windows-build', 'install-payload-final', 'remove-build-account', 'prepare-capture', 'file-prepare-capture', 'prepare-capture-mark', 'file-prepare-capture-mark') {
            $step = [pscustomobject]@{ name = $reserved; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/a.ps1"; sha256Checksum = ('c' * 64); arguments = @() }
            Assert-Throws {
                New-ImageBuildParameters -Config $config -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
                    -PayloadScriptSha256 ('b' * 64) -PostPackSteps @($step) -Now $now
            } 'vaste stap' "een stap mag niet heten $reserved"
        }
        # De namen die met sysprep- beginnen zijn van het sysprep-lab (File-stappen: file-sysprep-...), ook met een achtervoegsel in de tijdenlijst.
        foreach ($labName in 'sysprep-diagnose-1', 'sysprep-lab-account', 'sysprep-lab-account-xaml', 'sysprep-extra') {
            $step = [pscustomobject]@{ name = $labName; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/a.ps1"; sha256Checksum = ('c' * 64); arguments = @() }
            Assert-Throws {
                New-ImageBuildParameters -Config $config -RunId '1234567890' -Repository 'tinodo/rise' -CommitSha $sha -ImageVersion '2026.12.2' -ManifestJson $manifest `
                    -PayloadScriptSha256 ('b' * 64) -PostPackSteps @($step) -Now $now
            } 'sysprep-lab' "een stap mag niet heten $labName"
        }
        $needsValue = [pscustomobject]@{
            name = 'x'; scriptUri = "https://raw.githubusercontent.com/tinodo/rise/$sha/image/build/vm/a.ps1"; sha256Checksum = ('c' * 64)
            arguments = @([pscustomobject]@{ parameter = 'Mode'; source = 'appControlMode'; value = '' })
        }
        Assert-Throws { [void] (ConvertTo-PostPackCustomizer -Step $needsValue -Value @{}) } 'ontbreekt' 'een argument met een source zonder waarde faalt'
    }

    Invoke-ImageTest -Name 'Buildnummer: de sku bepaalt het verwachte nummer; een sku die niet te herleiden is, geeft geen nummer' -Action {
        Assert-Equal '26200' (Get-ExpectedWindowsBuild -Sku 'win11-25h2-ent') '25H2 is 26200'
        Assert-Equal '26100' (Get-ExpectedWindowsBuild -Sku 'win11-24h2-ent') '24H2 is 26100'
        Assert-Equal '26100' (Get-ExpectedWindowsBuild -Sku 'win11-24h2-avd') 'een andere editie van dezelfde release'
        Assert-Equal '22631' (Get-ExpectedWindowsBuild -Sku 'win11-23h2-pro') '23H2 is 22631'
        Assert-Equal '22621' (Get-ExpectedWindowsBuild -Sku 'win11-22h2-ent') '22H2 is 22621'
        foreach ($sku in 'win11-26h1-ent', 'win10-22h2-ent', 'windows-11', '', 'win11-xx-ent') {
            Assert-True ($null -eq (Get-ExpectedWindowsBuild -Sku $sku)) "geen nummer voor '$sku'"
        }
        Assert-Equal '26200' (Get-ExpectedWindowsBuild -Sku 'win11-25h2') 'een sku zonder editie telt ook'
        Assert-True ($null -eq (Get-ExpectedWindowsBuild -Sku $null)) 'geen sku, geen nummer'
        $real = New-RealParameterSet
        $check = @($real.Set.Template.afterUpdateCustomizers)
        Assert-Equal 1 $check.Count 'een controle na de updates'
        Assert-Equal 'verify-windows-build' $check[0]['name'] 'de naam van de controle'
        Assert-True (@($check[0]['inline'] | Where-Object { $_ -eq "`$expected = '26200'" }).Count -eq 1) 'rise-test-aib.json kiest win11-25h2-ent en dus 26200'
        Assert-True ($check[0]['runElevated'] -eq $true -and $check[0]['runAsSystem'] -eq $true) 'als beheerder en als SYSTEM'
        Assert-True (@($check[0]['inline'] | Where-Object { $_ -match '^\s*\[' }).Count -eq 0) 'geen regel begint met ['
        $config = Read-ImageConfig -Path 'image/config/rise-test-aib.json'
        $config.windows.sku = 'een-eigen-sku'
        $unknown = @((New-RealParameterSet -Config $config).Set.Template.afterUpdateCustomizers)
        Assert-True (@($unknown[0]['inline'] | Where-Object { $_ -eq "`$expected = ''" }).Count -eq 1) 'een sku die niet te herleiden is, geeft een lege verwachting'
        Assert-Throws { New-WindowsBuildCheckCustomizer -ExpectedBuild '26200; exit 0' } 'vijf cijfers' 'het verwachte nummer is vijf cijfers'
    }

    Invoke-ImageTest -Name 'Buildnummer: de regels voor de VM slagen bij het goede nummer, mislukken bij een andere hoofdversie en waarschuwen zonder verwachting (Windows PowerShell 5.1)' -Action {
        if (-not (Test-Path -LiteralPath $windowsPowerShell)) {
            'SKIP: Windows PowerShell 5.1 ontbreekt op deze machine.' | Out-Host
            return
        }
        $directory = Join-Path $workspace 'build-check'
        New-Item -ItemType Directory -Path $directory | Out-Null
        $actual = [string] (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').CurrentBuildNumber
        Assert-True ($actual -match '^[0-9]{5}$') 'deze machine heeft een buildnummer van vijf cijfers'

        $same = Invoke-InlineStep -Customizer (New-WindowsBuildCheckCustomizer -ExpectedBuild $actual) -Directory $directory
        Assert-Equal 0 $same.ExitCode 'het goede nummer slaagt'
        Assert-True ($same.Output -match "Windows-build $actual komt overeen") 'en meldt dat'

        $other = if ($actual -eq '99999') { '10000' } else { '99999' }
        $different = Invoke-InlineStep -Customizer (New-WindowsBuildCheckCustomizer -ExpectedBuild $other) -Directory $directory
        Assert-Equal 1 $different.ExitCode 'een andere hoofdversie laat de build mislukken'
        Assert-True ($different.Output -match "FOUT: het Windows-buildnummer is $actual en moet $other zijn") 'met een duidelijke melding'

        $unknown = Invoke-InlineStep -Customizer (New-WindowsBuildCheckCustomizer -ExpectedBuild '') -Directory $directory
        Assert-Equal 0 $unknown.ExitCode 'zonder verwachting gaat de build door'
        Assert-True ($unknown.Output -match 'WAARSCHUWING: het verwachte Windows-buildnummer is niet te bepalen') 'met een waarschuwing'
    }

    Invoke-ImageTest -Name 'Sjabloon: de vaste stappen staan op de lijst met gereserveerde namen en de laatste payload-stap haalt alles opnieuw op zonder de bouwmap te verwijderen' -Action {
        $text = (Get-Content -LiteralPath $bicepFile | Where-Object { $_ -notmatch '^\s*//' }) -join "`n"
        $names = @([regex]::Matches($text, "(?m)^\s+name: '([a-z-]+)'") | ForEach-Object { $_.Groups[1].Value })
        Assert-True ($names.Count -ge 8) 'de vaste stappen staan in het Bicep-bestand'
        foreach ($name in $names) {
            Assert-True ($script:ReservedCustomizerNames -contains $name) "de naam $name staat op de lijst met gereserveerde namen"
        }
        foreach ($reserved in $script:ReservedCustomizerNames) {
            Assert-True (($names -contains $reserved) -or $reserved -eq 'verify-windows-build' -or $reserved -in 'remove-build-account', 'prepare-capture', 'file-prepare-capture', 'prepare-capture-mark', 'file-prepare-capture-mark') "de gereserveerde naam $reserved komt in het sjabloon voor (remove-build-account en de stappen van Prepare-Capture.ps1 horen alleen bij de bouwmethode vm)"
        }
        $final = [regex]::Match($text, "name: 'install-payload-final'[\s\S]*?\n  \}\n\]").Value
        Assert-True ($final -ne '') 'de laatste payload-stap is te vinden'
        Assert-True ($text -match "var finalPayloadArguments = '\$\{payloadArguments\} -Class all -SkipBuildFolder \\'vm\\',\\'packs\\' -Clean'") 'de laatste payload-stap haalt alle klassen opnieuw op, behalve de mappen vm en packs, en begint schoon'
        Assert-True ($final -match '\$\{finalPayloadArguments\}') 'en gebruikt die argumenten'
        Assert-True ($text -notmatch 'RemoveBuildScripts') 'het sjabloon verwijdert de bouwmappen niet: dat doet de lockdown, de laatste stap'
        Assert-True ($text -notmatch "-Class runtime") 'geen stap die alleen de runtime-klasse opnieuw ophaalt'
        $afterPackages = $text.IndexOf("name: 'install-payload-final'")
        Assert-True ($afterPackages -gt $text.IndexOf("name: 'install-packs'")) 'de laatste payload-stap komt na de pakketten'
        Assert-True ($text -match 'param postPackCustomizers array' -and $text -match 'param afterUpdateCustomizers array') 'de stappen komen als kant-en-klare lijsten binnen'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
