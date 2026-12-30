Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Meet op de wegwerp-runner of de trefwoorden van de firewall (Windows Firewall dynamic keywords met AutoResolve) echt doen wat RISE van ze
# verwacht: het plan maakt een trefwoord en een regel die ernaar verwijst, de probe-vergelijking leest die regel goed terug, en
# Windows vult de adressen van het trefwoord zodra een DNS-antwoord voorbijkomt (hydration). Daarna wordt gemeten of dat ook werkt als
# de Defender-processen geen verbinding met de cloud kunnen maken (een tijdelijke uitgaande blokkeerregel voor MsMpEng.exe, NisSrv.exe
# en MpCmdRun.exe): de centrale Azure Firewall laat die cloud straks niet toe (besluit 14) en of het vullen dan nog werkt, is NIET GEMETEN
# tot deze test het meet. De uitkomst staat in de regels METING; wat de runner niet kan (cmdlets of Defender ontbreken, netwerkbescherming
# is niet aan te zetten), is NIET GEMETEN en laat de test niet mislukken. Alleen wat er altijd moet kloppen (de regel die het plan
# maakt, het opruimen) is een controle. De runner is Windows Server, geen Windows 11: een uitkomst hier is geen uitkomst voor de VM.
# Er gaat nooit iets dicht op de runner: de stappen zijn alleen CreateKeyword en CreateRule (-OnlySteps) en de blokkeerregels gelden
# alleen voor drie programma's van Defender.
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RisePolicy.psm1') -Force
Import-Module (Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

$script:Supported = $false
$script:NetworkProtectionReady = $false
$script:Hydrated = $false
$script:CreatedKeywordIds = New-Object System.Collections.Generic.List[string]
$script:OriginalPreference = $null
$script:ChangedPreferences = New-Object System.Collections.Generic.List[string]
$hostA = 'example.com'
$hostB = 'example.org'
$program = Join-Path $env:SystemRoot 'System32\curl.exe'
$publicResolver = { param($HostName) return '93.184.216.34' }

function Write-Measurement {
    param([string] $Text)
    ('METING: ' + $Text) | Out-Host
}

function Get-LiveProperty {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-LiveRiseRuleName {
    return @(Get-NetFirewallRule -Name 'rise-live-*' -ErrorAction SilentlyContinue | ForEach-Object { [string] $_.Name } | Sort-Object)
}

# De rij van een trefwoord in de tabel van Windows, of $null. Get-RiseKeywordTable geeft een lijst met een komma terug: eerst toewijzen, dan doorlopen.
function Get-LiveKeywordRow {
    param([string] $Id)
    $table = Get-RiseKeywordTable
    foreach ($row in $table) {
        if (([string] $row.Id) -ceq $Id.ToUpperInvariant()) { return $row }
    }
    return $null
}

# Het plan voor een regel met een host: alleen de stappen die hier mogen draaien (CreateKeyword en CreateRule).
function New-LivePlan {
    param([string] $Name, [string] $HostName)
    $rule = [pscustomobject]@{ name = $Name; action = 'Allow'; direction = 'Outbound'; protocol = 'TCP'; hosts = @($HostName); remotePorts = @(443); program = $program; strict = $true }
    $plan = @(Get-RiseFirewallPlan -Rules @($rule) -Resolver $publicResolver)
    return , @($plan | Where-Object { @('CreateKeyword', 'CreateRule') -ccontains $_.Operation })
}

# Zet netwerkbescherming in de audit-modus en de bijbehorende voorwaarden aan (Learn, 'Turn on network protection': ook real-time
# bescherming, gedragsbewaking en cloudbescherming); onthoudt wat er veranderd is zodat het terug kan. Elke instelling apart, want een
# instelling die deze Defender niet kent of die tamper protection weigert, mag de rest niet tegenhouden.
function Set-LiveNetworkProtection {
    $settings = @(
        @{ Name = 'AllowNetworkProtectionOnWinServer'; Value = $true },
        @{ Name = 'AllowNetworkProtectionDownLevel'; Value = $true },
        @{ Name = 'EnableNetworkProtection'; Value = 'AuditMode' },
        @{ Name = 'DisableRealtimeMonitoring'; Value = $false },
        @{ Name = 'DisableBehaviorMonitoring'; Value = $false },
        @{ Name = 'MAPSReporting'; Value = 'Advanced' })
    foreach ($setting in $settings) {
        $arguments = @{ $setting.Name = $setting.Value }
        try {
            Set-MpPreference @arguments -ErrorAction Stop
            [void] $script:ChangedPreferences.Add([string] $setting.Name)
            Write-Measurement ('Set-MpPreference ' + $setting.Name + ' ' + $setting.Value + ': gelukt')
        }
        catch {
            Write-Measurement ('Set-MpPreference ' + $setting.Name + ' ' + $setting.Value + ': mislukt (' + (([string] $_.Exception.Message) -split "`r?`n")[0] + ')')
        }
    }
}

# Zet terug wat Set-LiveNetworkProtection veranderde, voor zover de oorspronkelijke waarde bekend is.
function Restore-LiveNetworkProtection {
    $original = $script:OriginalPreference
    if ($null -eq $original) { return }
    foreach ($name in @($script:ChangedPreferences)) {
        $value = Get-LiveProperty -Object $original -Name $name
        if ($null -eq $value) { continue }
        $arguments = @{ $name = $value }
        try { Set-MpPreference @arguments -ErrorAction Stop }
        catch { Write-Measurement ('terugzetten van ' + $name + ' mislukt (' + (([string] $_.Exception.Message) -split "`r?`n")[0] + ')') }
    }
}

function Write-LiveKeywordMeasurement {
    param([string] $Label, $Result)
    Write-Measurement ($Label + ': Ok=' + $Result.Ok + ' Code=' + $Result.Code + ' seconden=' + $Result.Seconds + ' detail=' + $Result.Detail)
    foreach ($state in @($Result.States)) {
        $row = Get-LiveKeywordRow -Id ([string] $state.Id)
        $addresses = ''
        if ($null -ne $row) { $addresses = (@($row.Addresses) -join ',') }
        Write-Measurement ($Label + ': trefwoord ' + $state.Host + ' ' + $state.Id + ' toestand=' + $state.State + ' adressen=' + $addresses)
    }
}

try {
    Invoke-ImageTest -Name 'Live: de cmdlets voor trefwoorden en de instellingen van Defender zijn te lezen' -Action {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem
        Write-Measurement ('besturingssysteem: ' + $os.Caption + ' ' + $os.Version + ' (een runner, geen Windows 11)')
        $missing = New-Object System.Collections.Generic.List[string]
        foreach ($name in 'New-NetFirewallDynamicKeywordAddress', 'Get-NetFirewallDynamicKeywordAddress', 'Remove-NetFirewallDynamicKeywordAddress') {
            $found = ($null -ne (Get-Command -Name $name -ErrorAction SilentlyContinue))
            Write-Measurement ('cmdlet ' + $name + ': ' + $found)
            if (-not $found) { [void] $missing.Add($name) }
        }
        $newRule = Get-Command -Name 'New-NetFirewallRule'
        $hasParameter = $newRule.Parameters.ContainsKey('RemoteDynamicKeywordAddresses')
        Write-Measurement ('New-NetFirewallRule heeft -RemoteDynamicKeywordAddresses: ' + $hasParameter)
        if (-not $hasParameter) { [void] $missing.Add('RemoteDynamicKeywordAddresses') }
        $script:OriginalPreference = $null
        try { $script:OriginalPreference = Get-MpPreference -ErrorAction Stop } catch { Write-Measurement ('Get-MpPreference: ' + (([string] $_.Exception.Message) -split "`r?`n")[0]) }
        $status = $null
        try { $status = Get-MpComputerStatus -ErrorAction Stop } catch { Write-Measurement ('Get-MpComputerStatus: ' + (([string] $_.Exception.Message) -split "`r?`n")[0]) }
        foreach ($name in 'AMRunningMode', 'AMProductVersion', 'AntivirusEnabled', 'AMServiceEnabled', 'RealTimeProtectionEnabled', 'BehaviorMonitorEnabled', 'IsTamperProtected') {
            Write-Measurement ('Defender ' + $name + ': ' + (Get-LiveProperty -Object $status -Name $name))
        }
        foreach ($name in 'EnableNetworkProtection', 'MAPSReporting', 'DisableRealtimeMonitoring', 'DisableBehaviorMonitoring', 'AllowNetworkProtectionOnWinServer') {
            Write-Measurement ('voorkeur ' + $name + ': ' + (Get-LiveProperty -Object $script:OriginalPreference -Name $name))
        }
        Write-Measurement ('voor de test: ' + (Get-RiseNetworkProtectionFacts))
        $table = $null
        try { $table = Get-RiseKeywordTable }
        catch {
            Write-Measurement ('Get-NetFirewallDynamicKeywordAddress -All: mislukt (' + (([string] $_.Exception.Message) -split "`r?`n")[0] + ')')
            [void] $missing.Add('de tabel is niet te lezen')
        }
        if ($null -ne $table) { Write-Measurement ('trefwoorden die er al staan: ' + @($table).Count) }
        if ($missing.Count -gt 0) {
            Write-Measurement ('NIET GEMETEN: de trefwoorden van de firewall ontbreken op deze runner (' + ($missing -join ', ') + '); de rest van deze test slaat de metingen over')
            return
        }
        $script:Supported = $true
        Assert-True $script:Supported 'de cmdlets zijn er'
    }

    Invoke-ImageTest -Name 'Live: netwerkbescherming in de audit-modus (de voorwaarde voor het vullen van de adressen) is aan te zetten' -Action {
        if (-not $script:Supported) { Write-Measurement 'NIET GEMETEN: overgeslagen, de cmdlets voor trefwoorden ontbreken'; return }
        Set-LiveNetworkProtection
        $facts = Get-RiseNetworkProtectionFacts
        Write-Measurement ('na het aanzetten: ' + $facts)
        $script:NetworkProtectionReady = ($facts -match 'netwerkbescherming=(audit|blokkeren)' -and $facts -match 'realtime=aan')
        Write-Measurement ('voorwaarden voor het vullen vervuld (netwerkbescherming audit of blokkeren, real-time aan): ' + $script:NetworkProtectionReady)
        if (-not $script:NetworkProtectionReady) { Write-Measurement 'NIET GEMETEN: de voorwaarden zijn op deze runner niet te vervullen, dus een leeg trefwoord zegt hier niets over de VM' }
    }

    Invoke-ImageTest -Name 'Live: het plan maakt het trefwoord en de regel die ernaar verwijst, en de vergelijking van de probe leest die regel goed terug' -Action {
        if (-not $script:Supported) { Write-Measurement 'NIET GEMETEN: overgeslagen, de cmdlets voor trefwoorden ontbreken'; return }
        $steps = New-LivePlan -Name 'rise-live-kw-a' -HostName $hostA
        Assert-Equal 'CreateKeyword,CreateRule' (($steps | ForEach-Object { $_.Operation }) -join ',') 'het plan: een trefwoord en een regel'
        $keywordStep = @($steps | Where-Object { $_.Operation -ceq 'CreateKeyword' })[0]
        [void] $script:CreatedKeywordIds.Add([string] $keywordStep.Id)
        Assert-Equal (Get-RiseKeywordId -HostName $hostA) $keywordStep.Id 'het ID volgt uit de hostnaam'
        $lines = @(Invoke-RiseFirewallPlan -Plan $steps -Apply -OnlySteps 'CreateKeyword', 'CreateRule')
        Assert-Equal 2 $lines.Count 'een regel per stap'
        foreach ($line in $lines) { Assert-True ($line.StartsWith('gedaan: ')) "stap is gedaan: $line"; ('plan: ' + $line) | Out-Host }

        $row = Get-LiveKeywordRow -Id ([string] $keywordStep.Id)
        Assert-True ($null -ne $row) 'het trefwoord staat in de tabel van Windows'
        Assert-True ($row.AutoResolve -eq $true) 'met AutoResolve'
        Assert-Equal $hostA $row.Keyword 'en de hostnaam als trefwoord'
        Write-Measurement ('trefwoord direct na het aanmaken: AutoResolve=' + $row.AutoResolve + ' adressen=' + (@($row.Addresses) -join ','))

        $rule = @(Get-NetFirewallRule -Name 'rise-live-kw-a' -ErrorAction Stop)
        Assert-Equal 1 $rule.Count 'een regel'
        Write-Measurement ('regel: RemoteDynamicKeywordAddresses=' + (@(Get-LiveProperty -Object $rule[0] -Name 'RemoteDynamicKeywordAddresses') -join ',') + ' (verwacht ' + $keywordStep.Id + ')')
        $address = $rule[0] | Get-NetFirewallAddressFilter
        Write-Measurement ('adresfilter van de regel: RemoteAddress=' + (@($address.RemoteAddress) -join ',') + ' en eigenschappen ' + (($address.PSObject.Properties | ForEach-Object { $_.Name }) -join ','))
        $active = @(Get-NetFirewallRule -PolicyStore ActiveStore -Name 'rise-live-kw-a' -ErrorAction SilentlyContinue)
        Write-Measurement ('de ActiveStore heeft ' + $active.Count + ' regel(s) met deze naam; RemoteDynamicKeywordAddresses=' + (@(Get-LiveProperty -Object ($active | Select-Object -First 1) -Name 'RemoteDynamicKeywordAddresses') -join ','))

        # Wat de probe doet: de actieve regels met hun trefwoorden naast wat het plan wilde (state\firewall-expected.json).
        $providers = New-RiseDefaultProviders
        $actual = & $providers.FirewallDetails @('rise-live-kw-a')
        foreach ($detail in @($actual)) {
            Write-Measurement ('probe leest: naam=' + $detail.Name + ' protocol=' + $detail.Protocol + ' poort=' + (@($detail.RemotePort) -join ',') + ' adres=' + (@($detail.RemoteAddress) -join ',') + ' trefwoord=' + (@($detail.RemoteKeyword) -join ',') + ' programma=' + $detail.Program)
        }
        $expected = Get-RiseExpectedFirewallRules -Plan $steps
        $same = Test-RiseFirewallDetails -ExpectedDetails $expected -ActualDetails $actual -Names @('rise-live-kw-a')
        Write-Measurement ('vergelijking van de probe: Ok=' + $same.Ok + ' verschillen=' + ($same.Differences -join ','))
        Assert-True $same.Ok ('de regel met een trefwoord komt overeen met het plan: ' + ($same.Differences -join ','))
    }

    Invoke-ImageTest -Name 'Live: Windows vult de adressen van het trefwoord zodra een DNS-antwoord voorbijkomt (gemeten, geen eis aan de runner)' -Action {
        if (-not $script:Supported) { Write-Measurement 'NIET GEMETEN: overgeslagen, de cmdlets voor trefwoorden ontbreken'; return }
        $keywords = @([pscustomobject]@{ host = $hostA; id = (Get-RiseKeywordId -HostName $hostA); strict = $true })
        $result = Invoke-RiseKeywordHydration -Keywords $keywords -TimeoutSeconds 60
        Write-LiveKeywordMeasurement -Label 'zonder blokkade' -Result $result
        Write-Measurement ('instellingen tijdens het vullen: ' + (Get-RiseNetworkProtectionFacts))
        Assert-True ($result.Ok -or $result.Code -ceq 'firewall-keyword-empty') 'een mislukking heeft de code firewall-keyword-empty'
        Assert-Equal 1 @($result.States).Count 'een toestand per trefwoord'
        $script:Hydrated = [bool] $result.Ok
        if ($script:Hydrated) { Write-Measurement ('GEMETEN op de runner: het trefwoord ' + $hostA + ' kreeg adressen binnen ' + $result.Seconds + ' seconden') }
        elseif ($script:NetworkProtectionReady) { Write-Measurement ('GEMETEN op de runner: het trefwoord ' + $hostA + ' bleef LEEG, ook met netwerkbescherming in audit en real-time aan') }
        else { Write-Measurement 'NIET GEMETEN: het trefwoord bleef leeg, maar de voorwaarden waren niet vervuld' }
    }

    Invoke-ImageTest -Name 'Live: een tijdelijke uitgaande blokkade voor de processen van Defender (de cloud is dicht) en het vullen van een tweede trefwoord (gemeten)' -Action {
        if (-not $script:Supported) { Write-Measurement 'NIET GEMETEN: overgeslagen, de cmdlets voor trefwoorden ontbreken'; return }
        if (-not $script:Hydrated) { Write-Measurement 'NIET GEMETEN: zonder blokkade werd het trefwoord al niet gevuld, dus de vergelijking met een geblokkeerde cloud zegt niets'; return }
        $engine = Get-CimInstance -ClassName Win32_Process -Filter "Name='MsMpEng.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -eq $engine -or [string]::IsNullOrEmpty([string] $engine.ExecutablePath)) { Write-Measurement 'NIET GEMETEN: het proces MsMpEng.exe is niet te vinden'; return }
        $directory = Split-Path -Parent ([string] $engine.ExecutablePath)
        Write-Measurement ('Defender-map: ' + $directory)
        $maps = Join-Path $directory 'MpCmdRun.exe'
        $control = {
            param([string] $Label)
            if (-not (Test-Path -LiteralPath $maps -PathType Leaf)) { Write-Measurement ($Label + ': MpCmdRun.exe ontbreekt'); return }
            $output = @(& $maps -ValidateMapsConnection 2>&1 | ForEach-Object { [string] $_ })
            $text = (($output | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 3) -join ' | ')
            Write-Measurement ($Label + ': MpCmdRun -ValidateMapsConnection afsluitcode ' + $LASTEXITCODE + ': ' + $text)
        }
        & $control 'verbinding met de cloud van Defender voor de blokkade'
        $blocked = 0
        foreach ($name in 'MsMpEng.exe', 'NisSrv.exe', 'MpCmdRun.exe') {
            $path = Join-Path $directory $name
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { Write-Measurement ($name + ': ontbreekt in de Defender-map'); continue }
            [void] (New-NetFirewallRule -Name ('rise-live-cloudblock-' + $name.Replace('.exe', '').ToLowerInvariant()) -DisplayName ('RISE live: blokkeer ' + $name) -Direction Outbound -Action Block -Program $path -Profile Any -Enabled True)
            $blocked++
        }
        Write-Measurement ('blokkeerregels voor Defender: ' + $blocked)
        Assert-True ($blocked -ge 1) 'minstens een blokkeerregel'
        Start-Sleep -Seconds 3
        & $control 'verbinding met de cloud van Defender met de blokkade'

        $steps = New-LivePlan -Name 'rise-live-kw-b' -HostName $hostB
        $keywordStep = @($steps | Where-Object { $_.Operation -ceq 'CreateKeyword' })[0]
        [void] $script:CreatedKeywordIds.Add([string] $keywordStep.Id)
        [void] @(Invoke-RiseFirewallPlan -Plan $steps -Apply -OnlySteps 'CreateKeyword', 'CreateRule')
        $keywords = @([pscustomobject]@{ host = $hostB; id = [string] $keywordStep.Id; strict = $true })
        $result = Invoke-RiseKeywordHydration -Keywords $keywords -TimeoutSeconds 60
        Write-LiveKeywordMeasurement -Label 'met de cloud geblokkeerd' -Result $result
        if ($result.Ok) { Write-Measurement ('GEMETEN op de runner: ook met een geblokkeerde cloud kreeg het trefwoord ' + $hostB + ' adressen binnen ' + $result.Seconds + ' seconden') }
        else { Write-Measurement ('GEMETEN op de runner: met een geblokkeerde cloud bleef het trefwoord ' + $hostB + ' LEEG, terwijl het zonder blokkade wel gevuld werd') }
        Assert-True ($result.Ok -or $result.Code -ceq 'firewall-keyword-empty') 'een mislukking heeft de code firewall-keyword-empty'
    }
}
finally {
    Get-NetFirewallRule -Name 'rise-live-*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    foreach ($id in @($script:CreatedKeywordIds)) {
        try { Remove-NetFirewallDynamicKeywordAddress -Id $id -ErrorAction Stop } catch { Write-Verbose 'trefwoord was er niet meer' }
    }
    Restore-LiveNetworkProtection
}

Invoke-ImageTest -Name 'Live: na het opruimen staan er geen regels, trefwoorden en blokkades van deze test meer' -Action {
    Assert-Equal 0 @(Get-LiveRiseRuleName).Count 'geen regels rise-live-*'
    if ($script:Supported) {
        $leftover = New-Object System.Collections.Generic.List[string]
        foreach ($id in @($script:CreatedKeywordIds)) {
            if ($null -ne (Get-LiveKeywordRow -Id $id)) { [void] $leftover.Add($id) }
        }
        Assert-Equal 0 $leftover.Count 'geen trefwoorden van deze test'
    }
}

Write-TestSummary
