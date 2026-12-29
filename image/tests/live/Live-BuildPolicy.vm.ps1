Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot '..\BuildPolicyHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de build-VM. De stappen shell en policy
# draaien echt, met scratchmappen voor C:\RISE, C:\RISE-build, de shell en het testpakket rise-testapp: csc bouwt de
# shell en het testpakket, ConfigCI scant de bestanden en compileert de .cip-bestanden. De uitkomst wordt in
# AUDITMODUS geladen (CiTool) en weer verwijderd; gehandhaafd beleid komt hier nooit voor. Daarna leest
# apply-profile.ps1 in plan-modus dezelfde boom, zodat het contract met de eerste start echt klopt.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force

function Invoke-CiToolLive {
    param([Parameter(Mandatory)] [string[]] $Arguments)
    $tool = Join-Path $env:WINDIR 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "CiTool.exe ontbreekt op de runner: $tool" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # De lege invoer voorkomt dat CiTool wacht op een toetsaanslag.
        $output = @('' | & $tool @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($exitCode -ne 0) {
        throw ('CiTool ' + ($Arguments -join ' ') + ' gaf exitcode ' + $exitCode + ': ' + (($output | Select-Object -First 5) -join ' | '))
    }
    return $output
}

Invoke-ImageTest -Name 'Live: Build-Shell.ps1 en Build-Policy.ps1 bouwen de boom met de echte compiler; hij laadt in auditmodus en apply-profile.ps1 leest hem' -Action {
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $environment = New-BuildPolicyEnvironment -ConfigMode 'audit' -RealSigners
    $deployed = New-Object System.Collections.Generic.List[string]
    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    try {
        # 1. De shell: csc bouwt RiseShell.exe in de scratchmap.
        $shellSource = Join-Path $environment.BuildRoot 'shell'
        New-Item -ItemType Directory -Path $shellSource -Force | Out-Null
        foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $imageRoot 'payload\shell') -File)) { Copy-Item -LiteralPath $file.FullName -Destination $shellSource }
        Remove-Item -LiteralPath $environment.ShellExe -Force
        $global:LASTEXITCODE = 0
        # Zoals de pipeline de stap draait, zonder -PassThru: alleen tekst op de pijplijn, geen object.
        $shellOutput = @(& (Join-Path $imageRoot 'build\vm\Build-Shell.ps1') -Apply -BuildRoot $environment.BuildRoot -OutputDirectory $environment.Shell)
        Assert-Equal 0 ([int] $global:LASTEXITCODE) ('Build-Shell.ps1 -Apply: ' + (@($shellOutput | ForEach-Object { [string] $_ }) -join ' | '))
        Assert-Equal 0 @($shellOutput | Where-Object { $_ -isnot [string] }).Count 'Build-Shell.ps1 schrijft alleen tekst naar de uitvoer, geen object'
        $shellLine = @($shellOutput | Where-Object { [string] $_ -match '^RiseShell\.exe: .+ sha256 [0-9a-f]{64}$' })
        Assert-Equal 1 $shellLine.Count 'Build-Shell.ps1 schrijft een regel met het pad en de SHA-256'
        $shellSha = ([string] $shellLine[0]).Substring(([string] $shellLine[0]).Length - 64)
        Assert-Equal (Get-FileHash -LiteralPath $environment.ShellExe -Algorithm SHA256).Hash.ToLowerInvariant() $shellSha 'de SHA-256 is die van RiseShell.exe'
        Assert-True ((Get-Item -LiteralPath $environment.ShellExe).Length -gt 4096) 'RiseShell.exe is een echt programma'
        ('RiseShell.exe gebouwd: ' + $shellSha.Substring(0, 12)) | Out-Host

        # 2. Het testpakket: csc bouwt testapp.exe in een scratchmap (install.ps1 heeft daarvoor -InstallDir).
        $packDirectory = Join-Path $environment.Workspace 'RiseTestapp'
        $null = & (Join-Path $imageRoot 'packs\rise-testapp\install.ps1') -InstallDir $packDirectory
        Assert-True (Test-Path -LiteralPath (Join-Path $packDirectory 'testapp.exe') -PathType Leaf) 'testapp.exe is gebouwd'

        # 3. Het beleid: echte scan en echte compiler. De scan van het pakket kijkt in de scratchmap in plaats van in
        # C:\Program Files\RISE Testapp.
        $scanner = {
            param($Kind, $Files, $Directory)
            if ($Kind -eq 'pack') { return (Get-RiseCiFileInventory -Directory $packDirectory -Level FilePublisher) }
            return (Get-RiseCiFileInventory -Files $Files -Level Hash -IncludeScripts)
        }.GetNewClosure()
        $result = Invoke-BuildPolicyScript -Environment $environment -Apply -RealTools -Hooks ([pscustomobject]@{ Scanner = $scanner })
        $result.Lines | Out-Host
        Assert-Equal 0 $result.Exit ('Build-Policy.ps1 -Apply: ' + $result.Text)
        # De bouw scant de map Windows met de echte functie (verhoogd, volledig) en voegt wat nieuw is toe aan applocker.json.
        Assert-True ($result.Text -match 'de scan van de map Windows vond (\d+) beschrijfbare map\(pen\), (\d+) nog geen uitzondering') 'de bouw heeft de map Windows gescand'
        ('SCAN-BOUW: ' + $matches[1] + ' beschrijfbare mappen onder Windows gevonden, ' + $matches[2] + ' daarvan nog geen uitzondering in applocker.json') | Out-Host
        # De laatste stap zet het logboek van Code Integrity op 64 MB met het echte wevtutil en leest het terug (verhoogd op de runner).
        Assert-True ($result.Text -match '- logboek Microsoft-Windows-CodeIntegrity/Operational: maximale grootte 67108864 bytes') 'de bouw zette het logboek van Code Integrity op 64 MB en las het terug'
        $wevtutil = Join-Path $env:SystemRoot 'Sysnative\wevtutil.exe'
        if (-not (Test-Path -LiteralPath $wevtutil)) { $wevtutil = Join-Path $env:SystemRoot 'System32\wevtutil.exe' }
        $logInfo = @(& $wevtutil gl 'Microsoft-Windows-CodeIntegrity/Operational' | ForEach-Object { [string] $_ })
        Assert-True (@($logInfo | Where-Object { $_ -match '^\s*maxSize:\s*67108864\s*$' }).Count -eq 1) ('wevtutil gl meldt maxSize 67108864: ' + (($logInfo | Where-Object { $_ -match 'maxSize' }) -join ' '))
        ('METING: het logboek van Code Integrity is na de stap ' + (($logInfo | Where-Object { $_ -match 'maxSize' }) -join ' ').Trim()) | Out-Host

        $policy = $environment.Policy
        $expected = @('appcontrol\base-allow.cip', 'appcontrol\base-deny.cip', 'appcontrol\packs\rise-testapp.cip', 'applocker\applocker.json',
            'firewall\base.json', 'gpo\machine\Registry.pol', 'gpo\nonadmin\Registry.pol', 'ceiling.json', 'manifest.json')
        foreach ($relative in $expected) {
            $path = Join-Path $policy $relative
            Assert-True (Test-Path -LiteralPath $path -PathType Leaf) "bestaat: $relative"
            Assert-True ((Get-Item -LiteralPath $path).Length -gt 0) "niet leeg: $relative"
            ($relative + ': ' + (Get-Item -LiteralPath $path).Length + ' bytes') | Out-Host
        }
        foreach ($relative in 'appcontrol\base-allow.cip', 'appcontrol\base-deny.cip', 'appcontrol\packs\rise-testapp.cip') {
            $head = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes((Join-Path $policy $relative)), 0, 7)
            Assert-True ($head -cne 'nep-cip') "$relative is een echte binaire compilatie"
        }

        # De auditversies, en de regels van de scan in de aanvulling.
        $work = Join-Path $environment.BuildRoot 'work\appcontrol'
        $modes = @(Test-RiseAppControlPolicyMode -Path @((Join-Path $work 'base-allow.xml'), (Join-Path $work 'base-deny.xml')))
        Assert-Equal 'audit,audit' (($modes | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden in auditmodus'
        $supplementalText = [System.IO.File]::ReadAllText((Join-Path $work 'packs\rise-testapp.xml'))
        Assert-True ($supplementalText -match '<Allow ID="[^"]+"[^>]*Hash=') 'de aanvulling heeft een hashregel voor testapp.exe (het is niet ondertekend)'
        $allowText = [System.IO.File]::ReadAllText((Join-Path $work 'base-allow.xml'))
        Assert-True ((@([regex]::Matches($allowText, '<Allow ID="[^"]+"[^>]*Hash=')).Count) -ge 10) 'de toegestane lijst heeft hashregels voor de RISE-scripts, de modules, probe.ps1 en de shell'
        # De echte platformgegevens: acht pad-regels (FilePath, alleen gebruikersmodus: de agent, de Entra-extensie, drie bestanden van de oorspronkelijke Run Command-extensie en twee voor de aangepaste acties van Windows Installer) en de FilePublisher-regels van de Run Command-handler; de echte compiler en CiTool nemen ze hieronder aan.
        Assert-Equal 8 @([regex]::Matches($allowText, '<Allow ID="ID_ALLOW_RISE_PATH_\d+"[^>]*FilePath="%OSDRIVE%\\(WindowsAzure|Packages\\Plugins|Windows\\Installer)\\[^"]+"')).Count 'de toegestane lijst heeft acht pad-regels voor de platformonderdelen'
        Assert-Equal 7 @([regex]::Matches($allowText, '<FileAttrib ID="ID_FILEATTRIB_RISE_\d+"[^>]*MinimumFileVersion=')).Count 'en zeven regels op bestandsnaam en minimumversie voor de Run Command-handler en zijn bibliotheken'
        Assert-True ($result.Text -notmatch 'WAARSCHUWING: platformonderdelen zonder vastgestelde ondertekenaar') 'met de echte gegevens is geen platformonderdeel onopgelost'

        # Het manifest: de runtime leest de hash van de echte shell.
        $shellSha = (Get-FileHash -LiteralPath $environment.ShellExe -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-Equal $shellSha (Get-RiseManifestHash -FileName 'RiseShell.exe' -Path (Join-Path $policy 'manifest.json')) 'de runtime leest de hash van RiseShell.exe uit manifest.json'

        # Het contract: apply-profile.ps1 in plan-modus met dezelfde boom.
        $plan = Invoke-ApplyProfilePlan -Environment $environment
        $plan.Lines | Out-Host
        Assert-Equal 0 $plan.Exit ('apply-profile.ps1 (plan): ' + $plan.Text)
        Assert-True (-not ($plan.Text -match 'FOUT')) 'apply-profile.ps1 meldt geen fout'
        foreach ($name in 'base-allow', 'base-deny', 'rise-testapp') {
            Assert-True ($plan.Text -match ('applicatiecontrole: \w+ ' + $name + ': copy \(plan\)')) "apply-profile.ps1 vindt het beleidsbestand $name"
        }

        # Apply-profile laadt de modules met de testbewaking in de sessie; zet de echte module terug voor CiTool.
        Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force -Global -DisableNameChecking

        # 4. Laden in auditmodus. Alleen de auditversies gaan verder; de basisbeleiden zijn hierboven gecontroleerd.
        $items = @(
            [pscustomobject]@{ Name = 'base-allow'; Cip = (Join-Path $policy 'appcontrol\base-allow.cip'); Id = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B').ToUpperInvariant() }
            [pscustomobject]@{ Name = 'base-deny'; Cip = (Join-Path $policy 'appcontrol\base-deny.cip'); Id = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B').ToUpperInvariant() }
            [pscustomobject]@{ Name = 'rise-testapp'; Cip = (Join-Path $policy 'appcontrol\packs\rise-testapp.cip'); Id = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'rise-testapp').ToString('B').ToUpperInvariant() }
        )
        foreach ($item in $items) {
            $null = Invoke-CiToolLive -Arguments @('--update-policy', $item.Cip)
            $deployed.Add($item.Id)
            "Geladen: $($item.Name) ($($item.Id))" | Out-Host
        }
        $state = @(Get-RiseAppControlState -PackNames @('rise-testapp'))
        $state | Select-Object Role, PackName, Type, IsActive, Mode, ModeSource | Format-Table -AutoSize | Out-String | Out-Host
        foreach ($role in 'AllowBase', 'DenyBase', 'PackSupplemental') {
            $found = @($state | Where-Object { $_.Role -eq $role })
            Assert-Equal 1 $found.Count "CiTool toont het beleid met de rol $role"
            Assert-True ($found[0].Mode -ne 'enforced') "het beleid met de rol $role is niet gehandhaafd"
        }
        Assert-Equal 'rise-testapp' (@($state | Where-Object { $_.Role -eq 'PackSupplemental' })[0].PackName) 'de aanvulling is herkend aan de naam van het pakket'
    }
    finally {
        # Eerst de aanvulling, dan de basisbeleiden.
        for ($index = $deployed.Count - 1; $index -ge 0; $index--) {
            try {
                $null = Invoke-CiToolLive -Arguments @('--remove-policy', $deployed[$index])
                "Verwijderd: $($deployed[$index])" | Out-Host
            }
            catch {
                $cleanupErrors.Add($_.Exception.Message)
            }
        }
        Remove-Environment $environment
    }
    Assert-Equal 0 $cleanupErrors.Count ('opruimen van de beleidsbestanden: ' + ($cleanupErrors -join ' | '))
    $remaining = @(Get-RiseAppControlState -PackNames @('rise-testapp') | Where-Object { $_.Role -in 'AllowBase', 'DenyBase', 'PackSupplemental' -and $_.IsActive -eq $true })
    Assert-Equal 0 $remaining.Count 'na het verwijderen is er geen beleid van RISE meer actief'
}

Write-TestSummary
