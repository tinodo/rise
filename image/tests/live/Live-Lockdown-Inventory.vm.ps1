Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de VM. Deze toets LEEST alleen:
# Lockdown.ps1 draait in plan-modus met de echte leesfuncties (apps, diensten, onderdelen, mogelijkheden, register) en met
# schrijffuncties die een fout geven. De toets meldt welke namen uit lockdown.json op de runner bestaan en bewijst met
# een momentopname voor en na dat er niets is veranderd. Er wordt niets verwijderd, uitgezet of leeggemaakt.
# De schrijffuncties van het script (Remove-AppxPackage, Disable-WindowsOptionalFeature en de rest) draaien hier nooit:
# alleen een build-VM kan bevestigen dat ze werken.
$imageRoot = Get-ImageRoot
$lockdownScript = Join-Path $imageRoot 'build\vm\Lockdown.ps1'
$dataFile = Join-Path $imageRoot 'policy\lockdown.json'
$data = Get-Content -LiteralPath $dataFile -Raw | ConvertFrom-Json

function Get-Names {
    param([object[]] $Items)
    return , @($Items | ForEach-Object { [string] $_.name })
}

# Alleen lezen: secedit /export schrijft naar een tijdelijke map die daarna weggaat. Het geeft de regels van de twee rechten
# die de lockdown zet, zoals de export ze schrijft.
function Get-RightsSnapshot {
    $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-live-rights-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory | Out-Null
    try {
        $inf = Join-Path $directory 'export.inf'
        $null = & secedit.exe /export /cfg $inf /areas user_rights /quiet
        $lines = @(([System.IO.File]::ReadAllText($inf) -split "`r?`n") | Where-Object { $_ -match '^\s*Se(Remote)?ShutdownPrivilege\s*=' } | ForEach-Object { ($_ -replace '\s+', ' ').Trim() })
        return ($lines -join ';')
    }
    finally {
        Remove-Item -LiteralPath $directory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Wat deze toets niet mag veranderen. Elke sleutel is een stuk van de machine dat de lockdown zou kunnen raken.
# De mogelijkheden (Get-WindowsCapability) staan er niet in, om de looptijd te beperken; het plan leest ze zelf een keer.
function Get-Snapshot {
    $snapshot = [ordered]@{}
    $snapshot['gebruikersrechten (afsluiten)'] = Get-RightsSnapshot
    $snapshot['apps in de provisioning'] = (@(Get-AppxProvisionedPackage -Online | ForEach-Object { [string] $_.PackageName } | Sort-Object) -join ';')
    $snapshot['apps van alle gebruikers'] = (@(Get-AppxPackage -AllUsers | ForEach-Object { [string] $_.PackageFullName } | Sort-Object) -join ';')
    $serviceNames = @((Get-Names $data.services.disable) + (Get-Names $data.services.keep) | Where-Object { $_ -notmatch '\*' })
    # Alleen het opstarttype: of een dienst op aanvraag draait, verandert vanzelf (gemeten op de runner bij WaaSMedicSvc en TrustedInstaller).
    $services = @()
    foreach ($name in $serviceNames) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($null -ne $service) { $services += ($name + '=' + $service.StartType) }
    }
    $snapshot['diensten'] = ($services -join ';')
    $snapshot['onderdelen'] = (@(Get-WindowsOptionalFeature -Online | ForEach-Object { $_.FeatureName + '=' + $_.State } | Sort-Object) -join ';')
    return $snapshot
}

# Per logboek het aantal gebeurtenissen (-1 als het logboek niet bestaat) en de nieuwste gebeurtenis. Leegmaken haalt die nieuwste weg. Het
# aantal bewijst niets: een vol, rondlopend logboek laat de oudste vallen en kan tijdens het plan dus ook dalen (gemeten op de runner).
function Get-LogState {
    $state = [ordered]@{}
    foreach ($name in (Get-Names $data.eventLogs.clear)) {
        $count = [int64] -1
        $newest = $null
        try {
            $count = [int64] (Get-WinEvent -ListLog $name -ErrorAction Stop).RecordCount
            $newest = Get-WinEvent -LogName $name -MaxEvents 1 -ErrorAction Stop
        }
        catch {
            $newest = $null
        }
        $state[$name] = @{ Count = $count; Newest = $newest }
    }
    return $state
}

function Get-ListedNames {
    param([string[]] $Lines, [string] $Pattern)
    $names = @()
    foreach ($line in $Lines) {
        $match = [regex]::Match($line, $Pattern)
        if ($match.Success) { $names += $match.Groups[1].Value }
    }
    return , $names
}

Invoke-ImageTest -Name 'Live: Lockdown.ps1 -Plan leest de runner, meldt wat van de lijst bestaat en verandert niets' -Action {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem
    "Runner: $($os.Caption), build $($os.BuildNumber), Windows PowerShell $($PSVersionTable.PSVersion)" | Out-Host

    $before = Get-Snapshot
    $logsBefore = Get-LogState
    $workspace = New-TestWorkspace
    try {
        $emptyTemp = Join-Path $workspace 'Temp'
        New-Item -ItemType Directory -Path $emptyTemp | Out-Null
        $refuse = { throw 'SCHRIJVEN OP DE RUNNER' }
        $provider = @{
            RemoveProvisionedApp = $refuse; RemoveInstalledApp = $refuse; RunProgram = $refuse
            TestDefaultUserValue = $refuse; RemoveDefaultUserValue = $refuse; DisableService = $refuse; DisableScheduledTask = $refuse
            DisableFeature = $refuse; RemoveCapability = $refuse; ClearEventLog = $refuse; ProtectDirectory = $refuse
            SetUserRights = $refuse
        }
        $lines = @(
            & $lockdownScript -Plan -DataPath $dataFile -Root (Join-Path $workspace 'RISE') `
                -StagingRoot (Join-Path $workspace 'RISE-build') -TempDirectory $emptyTemp -Provider $provider |
                ForEach-Object { [string] $_ }
        )
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }

    foreach ($line in $lines) { "plan| $line" | Out-Host }
    Assert-True (@($lines | Where-Object { $_ -like 'FOUT:*' }).Count -eq 0) 'het plan heeft geen fouten'
    Assert-True (@($lines | Where-Object { $_ -match 'niet gelezen' }).Count -eq 0) 'de echte leesfuncties werken op de runner'
    Assert-True (@($lines | Where-Object { $_ -match 'gebruikersrechten lezen' }).Count -eq 0) 'secedit /export werkt op de runner'
    $rightLines = @($lines | Where-Object { $_ -match '^GELEZEN: Se(Remote)?ShutdownPrivilege = ' })
    Assert-Equal 2 $rightLines.Count 'beide rechten van de lijst zijn gelezen met secedit /export'
    foreach ($line in $rightLines) { Assert-True ($line -match '= \*?[A-Za-z0-9-]') "het recht heeft een waarde in de export, niet niemand: $line" }
    Assert-True ($lines[-1] -eq 'RISE lockdown (PLAN): er is niets gewijzigd.') 'de slotregel zegt dat er niets is gewijzigd'
    Assert-True (@($lines | Where-Object { $_ -match '^OK: .*(verwijderd|uitgezet|leeggemaakt|staat uit)' }).Count -eq 0) 'in plan-modus staat geen enkele regel dat iets is gedaan'

    $presentProvisioned = Get-ListedNames $lines '^PLAN: provisioning: (.+) verwijderen$'
    $presentInstalled = Get-ListedNames $lines '^PLAN: alle gebruikers: (.+) verwijderen$'
    $skipped = @($lines | Where-Object { $_ -like 'OVERGESLAGEN:*' } | Select-Object -Unique)
    $services = @($lines | Where-Object { $_ -match 'dienst|\(dienst\)' -and $_ -match 'WebClient' })
    $features = @($lines | Where-Object { $_ -match '^(PLAN: onderdeel|AL KLAAR: |AFWEZIG: .*onderdeel bestaat niet)' })
    $capabilities = @($lines | Where-Object { $_ -match '^(PLAN: mogelijkheid|AL KLAAR: .*(niet geinstalleerd)|AFWEZIG: .*mogelijkheid bestaat niet)' })
    $oneDrive = @($lines | Where-Object { $_ -match 'OneDriveSetup' })
    $audit = @($lines | Where-Object { $_ -match 'ProcessCreationIncludeCmdLine_Enabled' })

    "Runner, wat van de lijst bestaat: provisioning=$(@($presentProvisioned).Count) van $(@($data.appx.remove).Count): $(@($presentProvisioned) -join ', ')" | Out-Host
    "Runner, wat van de lijst bestaat: alle gebruikers=$(@($presentInstalled).Count): $(@($presentInstalled) -join ', ')" | Out-Host
    "Runner, apps op de machine: provisioning=$(@(Get-AppxProvisionedPackage -Online).Count), alle gebruikers=$(@(Get-AppxPackage -AllUsers).Count)" | Out-Host
    foreach ($line in @($skipped) + @($services) + @($features) + @($capabilities) + @($oneDrive) + @($audit)) { "Runner: $line" | Out-Host }
    foreach ($line in @($lines | Where-Object { $_ -match '^(GELEZEN|PLAN: recht|AL KLAAR: Se)' })) { "Runner, gebruikersrechten: $line" | Out-Host }

    $existing = @()
    $missing = @()
    foreach ($name in (Get-Names $data.eventLogs.clear)) {
        try { $null = Get-WinEvent -ListLog $name -ErrorAction Stop; $existing += $name } catch { $missing += $name }
    }
    "Runner, logboeken uit de lijst: bestaan=$($existing.Count) ($($existing -join ', ')); afwezig=$($missing.Count) ($($missing -join ', '))" | Out-Host

    $after = Get-Snapshot
    foreach ($key in $before.Keys) {
        Assert-Equal $before[$key] $after[$key] "het plan heeft niets veranderd aan: $key"
    }
    $logsAfter = Get-LogState
    foreach ($name in $logsBefore.Keys) {
        $marker = $logsBefore[$name].Newest
        Assert-True ($logsBefore[$name].Count -le 0 -or $null -ne $marker) "de nieuwste gebeurtenis van $name is voor het plan gelezen"
        if ($null -eq $marker) { continue }
        $still = @(Get-WinEvent -LogName $name -FilterXPath "*[System[EventRecordID=$($marker.RecordId)]]" -ErrorAction SilentlyContinue |
                Where-Object { $_.TimeCreated -eq $marker.TimeCreated })
        Assert-True ($still.Count -ge 1) "het logboek $name is niet leeggemaakt (gebeurtenis $($marker.RecordId) van voor het plan is weg)"
    }
    "Runner, logboeken: voor en na het plan: $(@($logsBefore.Keys | ForEach-Object { $_ + '=' + $logsBefore[$_].Count + '>' + $logsAfter[$_].Count }) -join '; ')" | Out-Host
}

Invoke-ImageTest -Name 'Live: deze toets roept geen enkele opdracht aan die de runner verandert' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref] $tokens, [ref] $errors)
    Assert-True ($errors.Count -eq 0) 'de toets is te lezen'
    $forbidden = @(
        'Remove-AppxPackage', 'Remove-AppxProvisionedPackage', 'Add-AppxPackage', 'Add-AppxProvisionedPackage',
        'Disable-WindowsOptionalFeature', 'Enable-WindowsOptionalFeature', 'Remove-WindowsCapability', 'Add-WindowsCapability',
        'Set-Service', 'Stop-Service', 'Start-Service', 'Restart-Service', 'Clear-EventLog', 'Limit-EventLog',
        'Set-ItemProperty', 'New-ItemProperty', 'Remove-ItemProperty', 'Set-NetFirewallProfile', 'Set-AppLockerPolicy',
        'Restart-Computer', 'Stop-Computer', 'wevtutil', 'wevtutil.exe', 'reg', 'reg.exe', 'sc', 'sc.exe', 'dism', 'dism.exe', 'Start-Process'
    )
    $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    foreach ($command in $commands) {
        $name = $command.GetCommandName()
        if ($null -ne $name) {
            Assert-True ($forbidden -notcontains $name) "de toets roept $name aan"
        }
    }
    Assert-True ($commands.Count -gt 20) 'de opdrachten van de toets zijn gevonden'

    # secedit mag hier alleen lezen: een aanroep, met /export en nooit met /configure.
    $secedit = @($commands | Where-Object { $_.GetCommandName() -ceq 'secedit.exe' })
    Assert-Equal 1 $secedit.Count 'secedit.exe wordt een keer aangeroepen'
    Assert-True ($secedit[0].Extent.Text -match '/export') 'en dan om te exporteren'
    Assert-True ($secedit[0].Extent.Text -notmatch '/configure|/import|/overwrite|/analyze') 'de aanroep schrijft niets'
}

Write-TestSummary
