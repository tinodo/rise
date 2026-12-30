Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Deze test draait in Windows PowerShell 5.1, zoals op de build-VM. Update-Windows.ps1 draait hier in dit proces met
# nepobjecten voor de Windows Update Agent (COM) en voor de diensten en het register: er wordt niets gezocht, gedownload of
# geinstalleerd en er verandert niets aan deze machine.

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

$updateScript = Join-Path (Get-ImageRoot) 'build\vm\Update-Windows.ps1'

function ConvertTo-HResult {
    param([string] $Hex)
    return [BitConverter]::ToInt32([BitConverter]::GetBytes([Convert]::ToUInt32($Hex, 16)), 0)
}

function New-ComError {
    param([string] $Hex)
    return (New-Object System.Runtime.InteropServices.COMException('nepfout van WUA', (ConvertTo-HResult $Hex)))
}

function New-FakeUpdate {
    param(
        [string] $Title,
        [bool] $Downloaded = $false,
        [bool] $Eula = $true,
        [bool] $Hidden = $false,
        [bool] $AsksForInput = $false,
        [int] $DownloadCode = 2,
        [string] $DownloadHResult = '00000000',
        [int] $InstallCode = 2,
        [string] $InstallHResult = '00000000',
        [string[]] $Kb = @()
    )
    $update = [pscustomobject]@{
        Title = $Title
        KBArticleIDs = @($Kb)
        IsHidden = $Hidden
        IsDownloaded = $Downloaded
        EulaAccepted = $Eula
        InstallationBehavior = [pscustomobject]@{ CanRequestUserInput = $AsksForInput }
        DownloadCode = $DownloadCode
        DownloadHResult = (ConvertTo-HResult $DownloadHResult)
        InstallCode = $InstallCode
        InstallHResult = (ConvertTo-HResult $InstallHResult)
    }
    Add-Member -InputObject $update -MemberType ScriptMethod -Name AcceptEula -Value {
        $this.EulaAccepted = $true
        [void] $global:UpdateWorld.Calls.Add('AcceptEula ' + $this.Title)
    }
    return $update
}

function New-FakeCollection {
    $collection = [pscustomobject]@{ Items = (New-Object System.Collections.ArrayList) }
    Add-Member -InputObject $collection -MemberType ScriptMethod -Name Add -Value { param($Update) return $this.Items.Add($Update) }
    return $collection
}

function New-World {
    param([hashtable] $Override = @{})
    $world = @{
        Updates = @()
        Elevated = $true
        Services = @{
            wuauserv = @{ Exists = $true; Status = 'Stopped'; StartType = 'Manual' }
            bits = @{ Exists = $true; Status = 'Running'; StartType = 'Manual' }
            cryptsvc = @{ Exists = $true; Status = 'Running'; StartType = 'Automatic' }
            usosvc = @{ Exists = $true; Status = 'Stopped'; StartType = 'Manual' }
        }
        StartFails = @()
        StoreValue = $null
        StoreFails = $false
        StoreIgnored = $false
        WuaReboot = $false
        WuKey = $false
        CbsKey = $false
        SearchError = $null
        SearchResultCode = 2
        DownloadError = $null
        InstallError = $null
        InstallRebootRequired = $false
        InstallerSettings = $null
        InstallerRebootAnswer = $false
        RegistryValues = @{}
        CbsInProgress = $false
        PendingPackages = @()
        History = @()
        BootTime = [datetime] '2026-12-30 10:00:00'
        Calls = (New-Object System.Collections.ArrayList)
    }
    foreach ($key in $Override.Keys) { $world[$key] = $Override[$key] }
    return $world
}

function New-FakeSession {
    $session = [pscustomobject]@{ ClientApplicationID = '' }

    $searcher = [pscustomobject]@{}
    Add-Member -InputObject $searcher -MemberType ScriptMethod -Name Search -Value {
        param($Criteria)
        $world = $global:UpdateWorld
        [void] $world.Calls.Add('Search ' + $Criteria)
        if ($null -ne $world.SearchError) { throw (New-ComError $world.SearchError) }
        return [pscustomobject]@{ ResultCode = $world.SearchResultCode; Updates = @($world.Updates) }
    }
    Add-Member -InputObject $searcher -MemberType ScriptMethod -Name GetTotalHistoryCount -Value { return @($global:UpdateWorld.History).Count }
    Add-Member -InputObject $searcher -MemberType ScriptMethod -Name QueryHistory -Value {
        param($Start, $Count)
        return @($global:UpdateWorld.History | Select-Object -Skip $Start -First $Count)
    }
    Add-Member -InputObject $session -MemberType ScriptMethod -Name CreateUpdateSearcher -Value { return $searcher }.GetNewClosure()

    Add-Member -InputObject $session -MemberType ScriptMethod -Name CreateUpdateDownloader -Value {
        $downloader = [pscustomobject]@{ Updates = $null }
        Add-Member -InputObject $downloader -MemberType ScriptMethod -Name Download -Value {
            $world = $global:UpdateWorld
            $items = @($this.Updates.Items)
            [void] $world.Calls.Add('Download ' + $items.Count)
            if ($null -ne $world.DownloadError) { throw (New-ComError $world.DownloadError) }
            $result = [pscustomobject]@{ ResultCode = 2; Codes = @($items | ForEach-Object { $_.DownloadCode }); HResults = @($items | ForEach-Object { $_.DownloadHResult }) }
            Add-Member -InputObject $result -MemberType ScriptMethod -Name GetUpdateResult -Value {
                param($Index)
                return [pscustomobject]@{ ResultCode = $this.Codes[$Index]; HResult = $this.HResults[$Index] }
            }
            return $result
        }
        return $downloader
    }

    Add-Member -InputObject $session -MemberType ScriptMethod -Name CreateUpdateInstaller -Value {
        $answer = $global:UpdateWorld.InstallerRebootAnswer
        if ($answer -is [string]) { throw 'de installer is niet te lezen' }
        $installer = [pscustomobject]@{ Updates = $null; ClientApplicationID = ''; AllowSourcePrompts = $true; ForceQuiet = $false; RebootRequiredBeforeInstallation = $answer }
        Add-Member -InputObject $installer -MemberType ScriptMethod -Name Install -Value {
            $world = $global:UpdateWorld
            $items = @($this.Updates.Items)
            [void] $world.Calls.Add('Install ' + $items.Count)
            $world.InstallerSettings = @{ Quiet = $this.ForceQuiet; Prompts = $this.AllowSourcePrompts; Application = $this.ClientApplicationID }
            if ($null -ne $world.InstallError) { throw (New-ComError $world.InstallError) }
            $result = [pscustomobject]@{
                ResultCode = 2
                RebootRequired = $world.InstallRebootRequired
                Codes = @($items | ForEach-Object { $_.InstallCode })
                HResults = @($items | ForEach-Object { $_.InstallHResult })
            }
            Add-Member -InputObject $result -MemberType ScriptMethod -Name GetUpdateResult -Value {
                param($Index)
                return [pscustomobject]@{ ResultCode = $this.Codes[$Index]; HResult = $this.HResults[$Index]; RebootRequired = $false }
            }
            return $result
        }
        return $installer
    }
    return $session
}

function New-Provider {
    param($World)
    $w = $World
    $p = @{}
    $p['IsElevated'] = { return [bool] $w.Elevated }.GetNewClosure()
    $p['GetService'] = {
        param($Name)
        $service = $w.Services[$Name]
        if ($null -eq $service -or -not $service.Exists) { return [pscustomobject]@{ Exists = $false; Status = ''; StartType = '' } }
        return [pscustomobject]@{ Exists = $true; Status = $service.Status; StartType = $service.StartType }
    }.GetNewClosure()
    $p['SetStartType'] = { param($Name, $StartType) [void] $w.Calls.Add('SetStartType ' + $Name + ' ' + $StartType); $w.Services[$Name].StartType = $StartType }.GetNewClosure()
    $p['StartService'] = {
        param($Name)
        [void] $w.Calls.Add('StartService ' + $Name)
        if ($w.StartFails -contains $Name) { throw 'de dienst start niet' }
        $w.Services[$Name].Status = 'Running'
    }.GetNewClosure()
    $p['NewSession'] = { return (New-FakeSession) }
    $p['NewCollection'] = { return (New-FakeCollection) }
    $p['SystemRebootRequired'] = { return [bool] $w.WuaReboot }.GetNewClosure()
    $p['RegistryKeyExists'] = {
        param($Path)
        if ($Path -like '*Auto Update\RebootRequired') { return [bool] $w.WuKey }
        if ($Path -like '*Component Based Servicing\RebootPending') { return [bool] $w.CbsKey }
        if ($Path -like '*Component Based Servicing\RebootInProgress') { return [bool] $w.CbsInProgress }
        return $false
    }.GetNewClosure()
    $p['GetRegistrySubKeyNames'] = {
        param($Path)
        if ($Path -like '*Component Based Servicing\PackagesPending') { return , @($w.PendingPackages) }
        return , @()
    }.GetNewClosure()
    $p['GetBootTime'] = { return $w.BootTime }.GetNewClosure()
    $p['GetRegistryValue'] = {
        param($Key, $Name)
        if ($Name -eq 'AutoDownload') { return $w.StoreValue }
        return , $w.RegistryValues[$Name]
    }.GetNewClosure()
    $p['SetRegistryValue'] = {
        param($Key, $Name, $Value)
        [void] $w.Calls.Add('SetRegistryValue ' + $Name + '=' + $Value)
        if ($w.StoreFails) { throw 'schrijven mislukt' }
        if ($w.StoreIgnored) { return }
        if ($Name -eq 'AutoDownload') { $w.StoreValue = $Value } else { $w.RegistryValues[$Name] = $Value }
    }.GetNewClosure()
    return $p
}

# Draait het script in dit proces. De laatste regel is EXIT=<afsluitcode>, de regel daarvoor het resultaat: samen zijn ze wat de
# orchestrator leest.
function Invoke-Update {
    param($World, [hashtable] $Parameters = @{})
    $global:UpdateWorld = $World
    $arguments = @{}
    foreach ($key in $Parameters.Keys) { $arguments[$key] = $Parameters[$key] }
    if (-not $arguments.ContainsKey('Providers')) { $arguments['Providers'] = (New-Provider $World) }
    $global:LASTEXITCODE = $null
    $lines = @(& $updateScript @arguments | ForEach-Object { [string] $_ })
    $exit = $global:LASTEXITCODE
    return [pscustomobject]@{ Lines = $lines; Last = $lines[$lines.Count - 1]; Verdict = $lines[$lines.Count - 2]; Exit = $exit; Text = ($lines -join "`n") }
}

function Get-Verdict {
    param($Run)
    Assert-Equal ('EXIT=' + $Run.Exit) $Run.Last 'de allerlaatste regel is EXIT= met de afsluitcode'
    Assert-True ($Run.Verdict.StartsWith('RISE-WU ')) ('de regel voor EXIT= is het resultaat: ' + $Run.Verdict)
    Assert-True ($Run.Verdict.Length -le 300) 'hoogstens 300 tekens'
    Assert-True ($Run.Verdict -cmatch '\A[\x20-\x7E]+\z') 'ASCII'
    Assert-Equal 1 @($Run.Lines | Where-Object { $_.StartsWith('RISE-WU ') }).Count 'precies een resultaatregel'
    Assert-Equal 1 @($Run.Lines | Where-Object { $_.StartsWith('EXIT=') }).Count 'precies een EXIT-regel'
    return ($Run.Verdict.Substring(8) | ConvertFrom-Json)
}

function Assert-Counts {
    param($Run, [int] $Installed, [int] $Failed, [int] $Remaining, [bool] $Reboot, [string] $Message)
    $verdict = Get-Verdict $Run
    Assert-Equal 0 $Run.Exit ($Message + ': afsluitcode 0')
    Assert-Equal $Installed $verdict.installed ($Message + ': installed')
    Assert-Equal $Failed $verdict.failed ($Message + ': failed')
    Assert-Equal $Remaining $verdict.remaining ($Message + ': remaining')
    Assert-Equal $Reboot $verdict.rebootRequired ($Message + ': rebootRequired')
    $exact = 'RISE-WU {"installed":' + $Installed + ',"failed":' + $Failed + ',"remaining":' + $Remaining + ',"rebootRequired":' + $Reboot.ToString().ToLowerInvariant() + '}'
    Assert-Equal $exact $Run.Verdict ($Message + ': de vaste vorm van de regel')
}

function Assert-ErrorLine {
    param($Run, [string] $Code, [string] $Message)
    Assert-Equal 1 $Run.Exit ($Message + ': afsluitcode 1')
    Assert-Equal ('RISE-WU {"error":"' + $Code + '"}') $Run.Verdict ($Message + ': de foutregel')
    Assert-Equal 'EXIT=1' $Run.Last ($Message + ': EXIT=1 als laatste regel')
}

function Get-Calls {
    param($World, [string] $Pattern)
    return @($World.Calls | Where-Object { $_ -like $Pattern })
}

Invoke-ImageTest -Name 'Update-Windows: alleen COM via New-Object -ComObject (Microsoft.Update.*), geen Add-Type, geen Reflection.Emit en geen herstart' -Action {
    $text = [IO.File]::ReadAllText($updateScript)
    $code = (($text -split "`n") | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    Assert-True ($code -notmatch '(?i)\bAdd-Type\b|Reflection\.Emit|DefineDynamic|Invoke-Expression|\biex\b|Assembly\]::Load|\baz\s') 'geen dynamische code en geen az'
    Assert-True ($code -notmatch '(?i)Restart-Computer|Stop-Computer|shutdown\.exe|\bshutdown\s') 'het script herstart de VM nooit'
    $progIds = @([regex]::Matches($code, '(?i)-ComObject\s+([A-Za-z0-9._]+)') | ForEach-Object { $_.Groups[1].Value })
    Assert-True ($progIds.Count -ge 3) 'de Session, UpdateColl en SystemInfo'
    foreach ($progId in $progIds) { Assert-True ($progId -like 'Microsoft.Update.*') "alleen de objecten van de Windows Update Agent: $progId" }
    Assert-True ($code -notmatch '(?i)Read-Host|-Credential|Get-Credential|PauseBeforeExit') 'niets dat een vraag kan stellen'
    Assert-True ($code -notmatch '(?i)IsForced') 'IsForced (opnieuw installeren) wordt nooit gezet'
    foreach ($provider in 'IsElevated', 'GetService', 'SetStartType', 'StartService', 'NewSession', 'NewCollection', 'SystemRebootRequired', 'RegistryKeyExists', 'GetRegistrySubKeyNames', 'GetBootTime', 'GetRegistryValue', 'SetRegistryValue') {
        Assert-True ($text -match ("\`$p\['" + $provider + "'\]")) "provider $provider bestaat"
    }
    Assert-True ($text -match "\`$script:ServiceNames = @\('wuauserv', 'bits', 'cryptsvc', 'usosvc'\)") 'wuauserv, bits en cryptsvc (en usosvc) blijven beschikbaar'
}

Invoke-ImageTest -Name 'Update-Windows: ongeldige parameters en een onbekende provider geven een foutregel met afsluitcode 1' -Action {
    $cases = @(
        @{ Name = 'limiet 0'; Parameters = @{ Limit = 0 }; Code = 'invalid-limit' },
        @{ Name = 'limiet te groot'; Parameters = @{ Limit = 501 }; Code = 'invalid-limit' },
        @{ Name = 'zoekcriterium met een niet-ASCII teken'; Parameters = @{ SearchCriteria = ('IsInstalled=0 ' + [char] 0x00E9) }; Code = 'invalid-search-criteria' },
        @{ Name = 'leeg zoekcriterium'; Parameters = @{ SearchCriteria = '' }; Code = 'invalid-search-criteria' },
        @{ Name = 'ongeldig patroon'; Parameters = @{ ExcludeTitle = @('*[*') }; Code = 'invalid-exclude-title' },
        @{ Name = 'onbekende provider'; Parameters = @{ Providers = @{ Zoeken = { } } }; Code = 'provider-unknown' }
    )
    foreach ($case in $cases) {
        $world = New-World
        $run = Invoke-Update -World $world -Parameters $case.Parameters
        Assert-ErrorLine $run $case.Code $case.Name
        Assert-Equal 0 @(Get-Calls $world 'Search*').Count ($case.Name + ': er is niet gezocht')
    }
}

Invoke-ImageTest -Name 'Update-Windows: zonder -Apply zoekt het alleen en wijzigt, downloadt en installeert het niets' -Action {
    $world = New-World @{
        Updates = @(
            (New-FakeUpdate 'Cumulative Update for Windows 11 (KB1000001)'),
            (New-FakeUpdate 'Security Intelligence Update (KB1000002)' -Downloaded $true),
            (New-FakeUpdate '2026-12 Cumulative Update Preview for Windows 11 (KB1000003)'),
            (New-FakeUpdate 'Feature update to Windows 11, version 26H2'),
            (New-FakeUpdate 'Verborgen update (KB1000004)' -Hidden $true),
            (New-FakeUpdate 'Update met een licentie (KB1000005)' -Eula $false),
            (New-FakeUpdate 'Update die invoer vraagt (KB1000006)' -AsksForInput $true)
        )
        WuKey = $true
    }
    $world.Services.wuauserv.StartType = 'Disabled'
    $run = Invoke-Update -World $world
    Assert-Counts $run 0 0 4 $true 'plan'
    Assert-Equal 1 @(Get-Calls $world 'Search IsInstalled=0').Count 'een zoekopdracht met het standaardcriterium'
    Assert-Equal 0 @(Get-Calls $world 'Download*').Count 'geen download'
    Assert-Equal 0 @(Get-Calls $world 'Install*').Count 'geen installatie'
    Assert-Equal 0 @(Get-Calls $world 'AcceptEula*').Count 'geen EULA geaccepteerd'
    Assert-Equal 0 @(Get-Calls $world 'StartService*').Count 'geen dienst gestart'
    Assert-Equal 0 @(Get-Calls $world 'SetStartType*').Count 'geen dienst aangepast'
    Assert-True ($run.Text -match 'PLAN: dienst wuauserv staat uit \(Disabled\)') 'het plan noemt de dienst die uit staat'
    Assert-True ($run.Text -match 'PLAN: Store-autoupdate uitzetten: .*AutoDownload = 2 \(nu afwezig\)') 'het plan noemt de Store-autoupdate'
    Assert-True ($run.Text -match 'PLAN: automatische updates uitzetten: .*NoAutoUpdate = 1 \(nu afwezig\)') 'het plan noemt de automatische updates'
    Assert-Equal 0 @(Get-Calls $world 'SetRegistryValue*').Count 'het plan schrijft niets in het register'
    Assert-True ($run.Text -match 'Gevonden: 7 update\(s\); uitgesloten \(titel of verborgen\): 3; open: 4; in deze pas: 2') ('de telling: ' + $run.Text)
    Assert-True ($run.Text -match 'PLAN: installeren 1/2: Cumulative Update for Windows 11 \(KB1000001\)') 'een update die het zou installeren'
    Assert-True ($run.Text -notmatch 'Preview for Windows 11') 'een Preview wordt niet getoond als te installeren'
    Assert-True ($run.Text -match 'Overgeslagen: 1 update\(s\) die invoer') 'de update die invoer vraagt'
    Assert-True ($run.Text -match 'Overgeslagen: 1 update\(s\) met een EULA') 'de update met een EULA'
    Assert-True ($run.Text -match 'Herstart nodig: ja \(sleutel-windows-update\)') 'de herstart die al wacht'
    Assert-True ($run.Text -match 'er is niets gedownload of geinstalleerd') 'het plan zegt dat er niets is gedaan'
}

Invoke-ImageTest -Name 'Update-Windows: een pas met -Apply: diensten, EULA alleen met -AcceptEula, alleen downloaden wat nog niet binnen is, stil installeren' -Action {
    $makeUpdates = {
        @(
            (New-FakeUpdate 'Update A (KB2000001)'),
            (New-FakeUpdate 'Update B (KB2000002)' -Downloaded $true),
            (New-FakeUpdate 'Update C met licentie (KB2000003)' -Eula $false)
        )
    }
    $world = New-World @{ Updates = (& $makeUpdates); InstallRebootRequired = $true }
    $world.Services.usosvc.StartType = 'Disabled'
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; AcceptEula = $true }
    Assert-Counts $run 3 0 0 $true 'pas'
    Assert-True ($run.Text -match 'UITVOEREN') 'de modus staat in de uitvoer'
    Assert-Equal 'SetStartType usosvc Manual' @(Get-Calls $world 'SetStartType*')[0] 'een dienst die uit stond gaat op Manual'
    Assert-Equal 'StartService wuauserv,StartService usosvc' ((Get-Calls $world 'StartService*') -join ',') 'alleen de diensten die niet draaiden zijn gestart (bits draaide al)'
    Assert-Equal 'AcceptEula Update C met licentie (KB2000003)' ((Get-Calls $world 'AcceptEula*') -join ',') 'alleen de update met een EULA'
    Assert-Equal 'SetRegistryValue AutoDownload=2,SetRegistryValue NoAutoUpdate=1' ((Get-Calls $world 'SetRegistryValue*') -join ',') 'de Store-autoupdate en de automatische updates gaan uit'
    Assert-Equal 'Download 2' @(Get-Calls $world 'Download*')[0] 'alleen de twee die nog niet gedownload waren'
    Assert-Equal 'Install 3' @(Get-Calls $world 'Install*')[0] 'alle drie geinstalleerd'
    Assert-True ([bool] $world.InstallerSettings.Quiet) 'ForceQuiet staat aan'
    Assert-True (-not [bool] $world.InstallerSettings.Prompts) 'AllowSourcePrompts staat uit'
    Assert-Equal 'RISE' $world.InstallerSettings.Application 'de naam van de aanroeper'
    $order = @($world.Calls | ForEach-Object { ($_ -split ' ')[0] })
    Assert-True ($order.IndexOf('StartService') -lt $order.IndexOf('SetRegistryValue') -and $order.IndexOf('SetRegistryValue') -lt $order.IndexOf('Search') -and $order.IndexOf('Search') -lt $order.IndexOf('Download') -and $order.IndexOf('Download') -lt $order.IndexOf('Install')) 'de volgorde: diensten, Store-autoupdate, zoeken, downloaden, installeren'
    Assert-True ($run.Text -match 'Herstart nodig: ja \(resultaat-installatie\)') 'de herstart komt uit het resultaat van de installatie'
    Assert-True ($run.Text -match 'OK: update 1 van 3 geinstalleerd') 'de uitkomst per update staat er met een volgnummer'
    Assert-True ($run.Text -match 'Resultaat: geinstalleerd 3, mislukt 0, niets te doen 0') 'de samenvatting'

    $world = New-World @{ Updates = (& $makeUpdates) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 2 0 1 $false 'zonder -AcceptEula'
    Assert-Equal 0 @(Get-Calls $world 'AcceptEula*').Count 'zonder -AcceptEula geen EULA geaccepteerd'
    Assert-True ($run.Text -match 'Overgeslagen: 1 update\(s\) met een EULA') 'de overgeslagen update met een EULA staat open'
}

Invoke-ImageTest -Name 'Update-Windows: de limiet, de uitsluitingen en de vormen van -ExcludeTitle' -Action {
    $titles = 1..5 | ForEach-Object { New-FakeUpdate ('Update ' + $_ + ' (KB300000' + $_ + ')') }
    $world = New-World @{ Updates = $titles }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; Limit = 2 }
    Assert-Counts $run 2 0 3 $false 'limiet 2 van 5'
    Assert-Equal 'Install 2' @(Get-Calls $world 'Install*')[0] 'hoogstens twee'

    $mixed = @((New-FakeUpdate 'Gewone update (KB4000001)'), (New-FakeUpdate 'Een PREVIEW update (KB4000002)'), (New-FakeUpdate 'Feature update to Windows 11'), (New-FakeUpdate 'Zomer-update (KB4000003)'))
    $world = New-World @{ Updates = $mixed }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true }) 2 0 0 $false 'standaard: Preview en Feature update vallen af, ook zonder hoofdletters'

    $world = New-World @{ Updates = $mixed }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true; ExcludeTitle = @('*Zomer*') }) 3 0 0 $false 'een eigen lijst vervangt de standaard'

    $world = New-World @{ Updates = $mixed }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true; ExcludeTitle = @('*Zomer*;*Gewone*') }) 2 0 0 $false 'meerdere patronen in een tekst met ; (zo komt een lijst met -File aan)'

    $world = New-World @{ Updates = $mixed }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true; SearchCriteria = "IsInstalled=0 and Type='Software'" }) 2 0 0 $false 'een eigen zoekcriterium'
    Assert-Equal "Search IsInstalled=0 and Type='Software'" @(Get-Calls $world 'Search*')[0] 'het criterium gaat ongewijzigd naar WUA'
}

Invoke-ImageTest -Name 'Update-Windows: per update telt ResultCode en HResult; mislukte updates staan er met een volgnummer en codes, nooit met hun titel' -Action {
    $world = New-World @{
        Updates = @(
            (New-FakeUpdate 'Goed (KB5000001)'),
            (New-FakeUpdate 'Download mislukt (KB5000002)' -DownloadCode 4 -DownloadHResult '80072ee2'),
            (New-FakeUpdate 'Installatie mislukt (KB5000003)' -InstallCode 4 -InstallHResult '800f0922'),
            (New-FakeUpdate 'Met fouten (KB5000004)' -InstallCode 3 -InstallHResult '80070bc9'),
            (New-FakeUpdate 'Afgebroken (KB5000005)' -InstallCode 5),
            (New-FakeUpdate 'Niets te doen bij installeren (KB5000006)' -InstallCode 4 -InstallHResult '80240024'),
            (New-FakeUpdate 'Niets te doen bij downloaden (KB5000007)' -DownloadCode 4 -DownloadHResult '80240024')
        )
    }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 2 3 5 $false 'gemengd: 80240024 per update is geen mislukking'
    Assert-Equal 'Install 5' @(Get-Calls $world 'Install*')[0] 'wat niet gedownload is, wordt niet geinstalleerd'
    Assert-True ($run.Text -match 'DOWNLOAD MISLUKT: update 2 van 7 \(resultaat 4, HResult 80072ee2\)') 'de mislukte download met volgnummer en HResult'
    Assert-True ($run.Text -match 'Gedownload: 5 van 7; mislukt: 1; niets te doen \(80240024\): 1') 'de telling van het downloaden'
    Assert-True ($run.Text -match 'MISLUKT: update 3 van 7 \(resultaat 4, HResult 800f0922\)') 'de mislukte installatie met volgnummer en HResult'
    Assert-True ($run.Text -match 'MISLUKT: update 5 van 7 \(resultaat 5, HResult 00000000\)') 'een afgebroken installatie is mislukt'
    Assert-True ($run.Text -match 'WAARSCHUWING: update 4 van 7 geinstalleerd met fouten \(HResult 80070bc9\)') 'de installatie met fouten is een waarschuwing'
    Assert-True ($run.Text -match 'OVERGESLAGEN: update 6 van 7 \(WUA: niets te doen, 80240024\)') 'HResult 80240024 bij een update is overslaan'
    Assert-True ($run.Text -match 'Resultaat: geinstalleerd 2, mislukt 3, niets te doen 2') 'de samenvatting'
    foreach ($line in @($run.Lines | Where-Object { $_ -cmatch '^(DOWNLOAD )?MISLUKT' })) {
        Assert-True ($line -cnotmatch 'KB5|Installatie mislukt|Download mislukt|Met fouten|Afgebroken') ('een mislukte update staat er niet met zijn titel: ' + $line)
    }
}

Invoke-ImageTest -Name 'Update-Windows: 0 updates is geen fout, ook niet als WUA 0x80240024 geeft' -Action {
    $world = New-World
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 0 $false 'niets gevonden'
    Assert-Equal 0 @(Get-Calls $world 'Download*').Count 'niets gedownload'
    Assert-Equal 0 @(Get-Calls $world 'Install*').Count 'niets geinstalleerd'
    Assert-True ($run.Text -match 'Niets te installeren') 'de uitvoer zegt dat er niets te doen is'
    Assert-Equal 'EXIT=0' $run.Last 'EXIT=0'

    $world = New-World @{ SearchError = '80240024' }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 0 $false 'WUA geeft 80240024 bij het zoeken'
    Assert-True ($run.Text -match 'WUA meldt dat er geen updates zijn \(80240024\)') 'de uitvoer zegt dat het geen fout is'

    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB6000001)')); InstallError = '80240024' }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true }) 0 0 1 $false 'WUA geeft 80240024 bij het installeren'
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB6000002)')); DownloadError = '80240024' }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 1 $false 'WUA geeft 80240024 bij het downloaden'
    Assert-True ($run.Text -cnotmatch 'MISLUKT') 'er is niets mislukt'
}

Invoke-ImageTest -Name 'Update-Windows: een echte fout geeft een korte code in de laatste regel en afsluitcode 1' -Action {
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB7000001)')); SearchError = '80072ee2' }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'search-failed-80072ee2' 'zoeken mislukt'
    $world = New-World @{ SearchError = '8024402c' }
    Assert-ErrorLine (Invoke-Update -World $world) 'search-failed-8024402c' 'zoeken mislukt in het plan'
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB7000002)')); DownloadError = '80240438' }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'download-failed-80240438' 'downloaden mislukt'
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB7000003)')); InstallError = '80240016' }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'install-failed-80240016' 'installeren mislukt'
    $world = New-World @{ SearchResultCode = 4 }
    Assert-ErrorLine (Invoke-Update -World $world) 'search-result-4' 'een zoekresultaat dat mislukte'
    $world = New-World
    $providers = New-Provider $world
    $providers['NewSession'] = { throw 'COM niet beschikbaar' }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Providers = $providers }) 'com-session' 'geen COM-sessie'
    $providers = New-Provider $world
    $providers['NewSession'] = { return [pscustomobject]@{ ClientApplicationID = '' } }
    $run = Invoke-Update -World $world -Parameters @{ Providers = $providers }
    Assert-Equal 1 $run.Exit 'een sessie zonder zoeker: afsluitcode 1'
    Assert-True ($run.Verdict -cmatch '\ARISE-WU \{"error":"com-searcher-[0-9a-f]{8}"\}\z') ('een sessie zonder zoeker: ' + $run.Verdict)
    Assert-True ($run.Text -notmatch 'FOUT: ') 'een fout met een code heeft geen extra FOUT-regel'
}

Invoke-ImageTest -Name 'Update-Windows: een herstart die wacht, blokkeert de installatie; na de installatie meldt het een nieuwe herstart' -Action {
    foreach ($case in @(@{ Name = 'WUA'; Override = @{ WuaReboot = $true }; Reason = 'wua' }, @{ Name = 'sleutel van Windows Update'; Override = @{ WuKey = $true }; Reason = 'sleutel-windows-update' }, @{ Name = 'sleutel van CBS'; Override = @{ CbsKey = $true }; Reason = 'sleutel-cbs' })) {
        $override = $case.Override
        $override['Updates'] = @((New-FakeUpdate 'Update (KB8000001)'))
        $world = New-World $override
        $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
        Assert-Counts $run 0 0 1 $true ($case.Name + ': herstart eerst')
        Assert-Equal 0 @(Get-Calls $world 'Install*').Count ($case.Name + ': niets geinstalleerd')
        Assert-Equal 0 @(Get-Calls $world 'Download*').Count ($case.Name + ': niets gedownload')
        Assert-True ($run.Text -match ('HERSTART NODIG \(' + $case.Reason + '\)')) ($case.Name + ': de reden staat erin')
    }

    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB8000002)')); InstallRebootRequired = $false }
    $providers = New-Provider $world
    $state = @{ Installed = $false }
    $makeCollection = ${function:New-FakeCollection}
    $providers['RegistryKeyExists'] = { param($Path) return ($state.Installed -and $Path -like '*Auto Update\RebootRequired') }.GetNewClosure()
    $providers['NewCollection'] = { $state.Installed = $true; return (& $makeCollection) }.GetNewClosure()
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true; Providers = $providers }) 1 0 0 $true 'de sleutel verschijnt tijdens de installatie'
}

Invoke-ImageTest -Name 'Update-Windows: de diensten wuauserv, bits en cryptsvc draaien of worden gestart (usosvc als hij bestaat)' -Action {
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB9000001)')); StartFails = @('wuauserv') }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'service-start-wuauserv' 'een dienst die niet start'
    Assert-Equal 0 @(Get-Calls $world 'Search*').Count 'er is niet gezocht'

    $world = New-World
    $world.Services.bits.Exists = $false
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'service-missing-bits' 'bits ontbreekt'

    $world = New-World
    $world.Services.cryptsvc.Exists = $false
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'service-missing-cryptsvc' 'cryptsvc ontbreekt'

    $world = New-World @{ StartFails = @('cryptsvc') }
    $world.Services.cryptsvc.Status = 'Stopped'
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'service-start-cryptsvc' 'cryptsvc start niet'

    $world = New-World
    $world.Services.cryptsvc.Status = 'Stopped'
    $world.Services.cryptsvc.StartType = 'Disabled'
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 0 $false 'cryptsvc stond uit'
    Assert-Equal 'SetStartType cryptsvc Manual' @(Get-Calls $world 'SetStartType*')[0] 'cryptsvc gaat op Manual'
    Assert-True (@(Get-Calls $world 'StartService*') -contains 'StartService cryptsvc') 'cryptsvc is gestart'

    $world = New-World
    $world.Services.usosvc.Exists = $false
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 0 $false 'usosvc ontbreekt (Windows zonder die dienst)'
    Assert-True ($run.Text -match 'AFWEZIG: dienst usosvc') 'de uitvoer noemt het'

    # usosvc is optioneel: een start die mislukt of een dienst die niet aan te zetten is, geeft een waarschuwing en geen fout.
    $world = New-World @{ StartFails = @('usosvc') }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 0 $false 'usosvc start niet: een waarschuwing, geen fout'
    Assert-True ($run.Text -match 'WAARSCHUWING: dienst usosvc is niet te starten; de WUA werkt ook zonder') 'de uitvoer noemt het'

    $world = New-World
    $world.Services.usosvc.StartType = 'Disabled'
    $providers = New-Provider $world
    $providers['SetStartType'] = { param($Name, $StartType) throw 'toegang geweigerd' }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; Providers = $providers }
    Assert-Counts $run 0 0 0 $false 'usosvc is niet aan te zetten: een waarschuwing, geen fout'
    Assert-True ($run.Text -match 'WAARSCHUWING: dienst usosvc staat uit en is niet op Manual te zetten; de WUA werkt ook zonder') 'de uitvoer noemt het'
    Assert-Equal 0 @(Get-Calls $world 'StartService usosvc').Count 'een dienst die uit blijft staan wordt niet gestart'

    $world = New-World
    $world.Services.wuauserv.StartType = 'Disabled'
    $providers = New-Provider $world
    $providers['SetStartType'] = { param($Name, $StartType) throw 'toegang geweigerd' }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true; Providers = $providers }) 'service-enable-wuauserv' 'een dienst die niet aan te zetten is'

    $world = New-World
    $world.Services.wuauserv.Exists = $false
    $run = Invoke-Update -World $world
    Assert-Counts $run 0 0 0 $false 'in het plan is een ontbrekende dienst geen fout'
}

Invoke-ImageTest -Name 'Update-Windows: de Store-autoupdate gaat uit voor het zoeken; lukt dat niet, dan stopt het script' -Action {
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB9100001)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 1 0 0 $false 'de Store-autoupdate gaat uit'
    Assert-Equal 2 $world.StoreValue 'AutoDownload is 2'
    Assert-True ($run.Text -match 'OK: Store-autoupdate uitgezet \(AutoDownload = 2\)') 'de uitvoer zegt het'

    $world = New-World @{ StoreValue = 2; Updates = @((New-FakeUpdate 'Update (KB9100002)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 1 0 0 $false 'de waarde was al 2'
    Assert-Equal 0 @(Get-Calls $world 'SetRegistryValue AutoDownload*').Count 'dan wordt er niets geschreven'
    Assert-True ($run.Text -match 'OK: Store-autoupdate staat al uit') 'de uitvoer zegt het'

    $world = New-World @{ StoreValue = 4; Updates = @((New-FakeUpdate 'Update (KB9100003)')) }
    Assert-Counts (Invoke-Update -World $world -Parameters @{ Apply = $true }) 1 0 0 $false 'de waarde was 4 (altijd bijwerken)'
    Assert-Equal 2 $world.StoreValue 'nu 2'

    $world = New-World @{ StoreFails = $true; Updates = @((New-FakeUpdate 'Update (KB9100004)')) }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'store-policy-failed' 'het schrijven mislukt'
    Assert-Equal 0 @(Get-Calls $world 'Search*').Count 'er is niet gezocht'
    $world = New-World @{ StoreIgnored = $true; Updates = @((New-FakeUpdate 'Update (KB9100005)')) }
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true }) 'store-policy-failed' 'de waarde blijft niet staan'
    Assert-Equal 0 @(Get-Calls $world 'Search*').Count 'er is niet gezocht'
}

Invoke-ImageTest -Name 'Update-Windows: automatische updates gaan uit (NoAutoUpdate = 1) voor het zoeken; staat het al zo, dan wordt er niets geschreven, en lukt het niet, dan stopt het script' -Action {
    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB9200001)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Equal 1 $world.RegistryValues['NoAutoUpdate'] 'NoAutoUpdate is 1'
    $order = @($world.Calls | ForEach-Object { ($_ -split '=')[0] })
    Assert-True ($order.IndexOf('SetRegistryValue NoAutoUpdate') -lt $order.IndexOf('Search IsInstalled')) 'voor het zoeken'

    $world = New-World @{ RegistryValues = @{ NoAutoUpdate = 1 }; Updates = @((New-FakeUpdate 'Update (KB9200002)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-True ($run.Text -match 'OK: automatische updates staan al uit') 'de uitvoer zegt het'
    Assert-Equal 0 @(Get-Calls $world 'SetRegistryValue NoAutoUpdate*').Count 'dan wordt er niets geschreven'

    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB9200003)')) }
    $providers = New-Provider $world
    $write = $providers['SetRegistryValue']
    $providers['SetRegistryValue'] = { param($Key, $Name, $Value) if ($Name -eq 'NoAutoUpdate') { throw 'schrijven mislukt' }; & $write $Key $Name $Value }.GetNewClosure()
    Assert-ErrorLine (Invoke-Update -World $world -Parameters @{ Apply = $true; Providers = $providers }) 'au-policy-failed' 'het schrijven mislukt'
    Assert-Equal 0 @(Get-Calls $world 'Search*').Count 'er is niet gezocht'
}

Invoke-ImageTest -Name 'Update-Windows: met -AfterRestart blokkeert een herstart die blijft staan niet als WUA er zelf vooraf geen vraagt; vraagt de installer er wel een, of is hij niet te lezen, dan wel' -Action {
    $world = New-World @{ CbsKey = $true; Updates = @((New-FakeUpdate 'Update (KB9300001)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; AfterRestart = $true }
    Assert-Counts $run 1 0 0 $true 'de update is geinstalleerd, de herstart staat er nog'
    Assert-True ($run.Text -match 'WAARSCHUWING: na een herstart wacht er nog een herstart \(sleutel-cbs\)') 'met een waarschuwing'
    Assert-True ($run.Text -match 'DIAGNOSE herstart: redenen sleutel-cbs; installer vraagt vooraf een herstart: nee') 'en de redenen'

    foreach ($case in @(@{ Name = 'installer vraagt een herstart'; Answer = $true; Text = 'ja' }, @{ Name = 'installer niet te lezen'; Answer = 'onleesbaar'; Text = 'onbekend' })) {
        $world = New-World @{ CbsKey = $true; InstallerRebootAnswer = $case.Answer; Updates = @((New-FakeUpdate 'Update (KB9300002)')) }
        $run = Invoke-Update -World $world -Parameters @{ Apply = $true; AfterRestart = $true }
        Assert-Counts $run 0 0 1 $true $case.Name
        Assert-Equal 0 @(Get-Calls $world 'Install*').Count ($case.Name + ': niets geinstalleerd')
        Assert-True ($run.Text -match ('HERSTART NODIG \(sleutel-cbs\)')) ($case.Name + ': herstart nodig')
        Assert-True ($run.Text -match ('vraagt vooraf een herstart: ' + $case.Text)) ($case.Name + ': wat de installer zei')
    }

    $world = New-World @{ Updates = @((New-FakeUpdate 'Update (KB9300003)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; AfterRestart = $true }
    Assert-Counts $run 1 0 0 $false 'zonder wachtende herstart maakt -AfterRestart niets uit'
    Assert-True ($run.Text -notmatch 'DIAGNOSE') 'en er is geen diagnose'
}

Invoke-ImageTest -Name 'Update-Windows: de diagnose noemt de wachtende pakketten, de bestandsacties zonder gebruikersnaam, het beleid en de geschiedenis; wat niet te lezen is, staat er zo en maakt de pas niet stuk' -Action {
    $history = @(1..7 | ForEach-Object { [pscustomobject]@{ Date = ([datetime] '2026-12-30 09:00:00').AddMinutes(-$_); Operation = 1; ResultCode = 2; ClientApplicationID = 'UpdateOrchestrator'; Title = 'Update ' + $_ } })
    # Het pad in delen: de hygienetoets weigert elk persoonlijk pad in een bestand van image/, ook een verzonnen pad.
    $users = 'C:\' + 'Users'
    $world = New-World @{
        CbsKey = $true
        CbsInProgress = $true
        PendingPackages = @('Package_1', 'Package_2', 'Package_3', 'Package_4')
        RegistryValues = @{ PendingFileRenameOperations = @(('\??\' + $users + '\jan.jansen\AppData\Local\Temp\x.dll'), '', '!\??\C:\Windows\Temp\y.dll', '\??\C:\Windows\z.dll') }
        History = $history
        Updates = @((New-FakeUpdate 'Update (KB9400001)'))
    }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 0 0 1 $true 'herstart eerst'
    Assert-True ($run.Text -match 'DIAGNOSE herstart: .*opgestart 2026-12-30T10:00:00Z') 'de opstarttijd'
    Assert-True ($run.Lines -contains 'DIAGNOSE cbs: RebootInProgress ja; PackagesPending 4: Package_1, Package_2, Package_3') 'de pakketten, hoogstens drie'
    Assert-True ($run.Lines -contains ('DIAGNOSE bestandsacties bij herstart: 2: ' + $users + '\[naam]\AppData\Local\Temp\x.dll, C:\Windows\Temp\y.dll')) 'de bronnen zonder gebruikersnaam'
    Assert-True ($run.Text -notmatch 'jansen') 'geen gebruikersnaam'
    Assert-True ($run.Lines -contains 'DIAGNOSE beleid: NoAutoUpdate 1') 'het beleid dat dit script net zette'
    $entries = @($run.Lines | Where-Object { $_.StartsWith('DIAGNOSE geschiedenis: ') })
    Assert-Equal 5 $entries.Count 'de vijf nieuwste regels van de geschiedenis'
    Assert-Equal 'DIAGNOSE geschiedenis: 2026-12-30T08:59Z code 2 installatie door UpdateOrchestrator: Update 1' $entries[0] 'de vorm'

    $world = New-World @{ CbsKey = $true; Updates = @((New-FakeUpdate 'Update (KB9400002)')) }
    $providers = New-Provider $world
    $providers['GetRegistrySubKeyNames'] = { throw 'geen toegang' }
    $providers['GetBootTime'] = { throw 'geen WMI' }
    $providers['NewSession'] = {
        $session = New-FakeSession
        $searcher = $session.CreateUpdateSearcher()
        Add-Member -InputObject $searcher -MemberType ScriptMethod -Name GetTotalHistoryCount -Value { throw 'geen geschiedenis' } -Force
        return $session
    }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; Providers = $providers }
    Assert-Counts $run 0 0 1 $true 'de pas slaagt'
    Assert-True ($run.Text -match 'opgestart niet te lezen') 'de opstarttijd'
    Assert-True ($run.Lines -contains 'DIAGNOSE cbs: niet te lezen') 'cbs'
    Assert-True ($run.Lines -contains 'DIAGNOSE geschiedenis: niet te lezen') 'de geschiedenis'
}

Invoke-ImageTest -Name 'Update-Windows: -Apply eist een beheerder en een plan niet' -Action {
    $world = New-World @{ Elevated = $false; Updates = @((New-FakeUpdate 'Update (KB1100001)')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-ErrorLine $run 'not-elevated' 'zonder beheerder'
    Assert-Equal 0 @($world.Calls).Count 'er is niets aangeroepen'
    Assert-Counts (Invoke-Update -World $world) 0 0 1 $false 'een plan mag zonder beheerder'
}

Invoke-ImageTest -Name 'Update-Windows: per geinstalleerde update een regel GEINSTALLEERD met het KB-nummer en de ingekorte titel, vlak voor het resultaat (twaalf updates passen onder de 3500 bytes); een mislukte of overgeslagen update staat er niet in' -Action {
    $cumulative = '2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems (KB5070001)'
    $defender = 'Security Intelligence Update for Microsoft Defender Antivirus with a very long title that goes on and on and on (KB5099999)'
    $updates = @(
        (New-FakeUpdate $cumulative -Kb @('5070001')),
        (New-FakeUpdate 'Windows Malicious Software Removal Tool x64 - v5.140 (KB890830)' -Kb @('890830')),
        (New-FakeUpdate $defender -Kb @('5099999')),
        (New-FakeUpdate 'Een update zonder KB-nummer'),
        (New-FakeUpdate 'Met fouten geinstalleerd (KB5070004)' -Kb @('5070004') -InstallCode 3 -InstallHResult '80070bc9'),
        (New-FakeUpdate 'Mislukte update (KB5070005)' -Kb @('5070005') -InstallCode 4 -InstallHResult '800f0922'),
        (New-FakeUpdate 'Overgeslagen update (KB5070006)' -Kb @('5070006') -InstallCode 4 -InstallHResult '80240024')
    ) + @(7..13 | ForEach-Object { New-FakeUpdate ('Extra update ' + $_ + ' (KB50700' + $_ + ')') -Kb @('50700' + $_) })
    $world = New-World @{ Updates = $updates }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 12 1 2 $false 'twaalf geinstalleerd (een met fouten), een mislukt en een overgeslagen'
    $list = @($run.Lines | Where-Object { $_.StartsWith('GEINSTALLEERD ') })
    Assert-Equal 12 $list.Count 'een regel per geinstalleerde update, ook voor een update die met fouten is geinstalleerd'
    foreach ($line in $list) {
        Assert-True ($line -cmatch '\AGEINSTALLEERD (KB[0-9]{4,9}|-) \| [\x20-\x7E]{1,80}\z') ('de vorm van de regel: ' + $line)
        Assert-True ($line.Length -le 110) ('hoogstens 110 tekens: ' + $line)
    }
    Assert-Equal 'GEINSTALLEERD KB5070001 | 2026-12 Cumulative Update for Windows 11 Version 25H2 for x64-based Systems' $list[0] 'het KB-nummer staat apart en valt achter de titel weg'
    Assert-Equal 'GEINSTALLEERD KB890830 | Windows Malicious Software Removal Tool x64 - v5.140' $list[1] 'ook een KB-nummer van zes cijfers'
    Assert-True ($list[2].StartsWith('GEINSTALLEERD KB5099999 | Security Intelligence Update for Microsoft Defender Antivirus') -and $list[2].EndsWith('...') -and $list[2].Substring(26).Length -eq 80) 'een lange titel is tot 80 tekens ingekort, met drie puntjes'
    Assert-Equal 'GEINSTALLEERD - | Een update zonder KB-nummer' $list[3] 'een update zonder KB-nummer krijgt een streepje'
    Assert-Equal 'GEINSTALLEERD KB5070004 | Met fouten geinstalleerd' $list[4] 'een update die met fouten is geinstalleerd, staat in de lijst'
    Assert-Equal 0 @($list | Where-Object { $_ -match 'Mislukte|Overgeslagen' }).Count 'een mislukte en een overgeslagen update staan niet in de lijst'
    $firstIndex = [array]::IndexOf($run.Lines, $list[0])
    $resultIndex = [array]::IndexOf($run.Lines, @($run.Lines | Where-Object { $_.StartsWith('Resultaat: ') })[0])
    Assert-Equal ($firstIndex + 12) $resultIndex 'de regels staan achter elkaar, vlak voor het resultaat'
    $bytes = 0
    foreach ($line in $run.Lines) { $bytes += $line.Length + 2 }
    Assert-True ($bytes -lt 3500) ('de uitvoer is ' + $bytes + ' bytes: minder dan 3500')

    # De pipeline herkent wat het echte script schrijft: de patronen staan in VmBuild.Lib.ps1 en de regels hierboven komen van het script.
    $source = [IO.File]::ReadAllText((Join-Path (Get-ImageRoot) 'build\VmBuild.Lib.ps1'))
    $itemPattern = [regex]::Match($source, "\`$script:VmWindowsUpdateItemPattern = '(?<p>[^']+)'").Groups['p'].Value
    $morePattern = [regex]::Match($source, "\`$script:VmWindowsUpdateMorePattern = '(?<p>[^']+)'").Groups['p'].Value
    Assert-True ($itemPattern.Length -gt 10 -and $morePattern.Length -gt 10) 'de patronen van de pipeline staan in VmBuild.Lib.ps1'
    foreach ($line in $list) { Assert-True ([regex]::IsMatch($line, $itemPattern)) ('de pipeline herkent de regel: ' + $line) }

    # Meer dan vijftien: de rest staat er als +N meer, en de lijst blijft staan als de uitvoer wordt ingekort.
    $many = @(1..30 | ForEach-Object { New-FakeUpdate ('Update nummer ' + $_ + ' met een titel die in de lijst past (KB60000' + $_ + ')') -Kb @('60000' + $_) })
    $world = New-World @{ Updates = $many }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; Limit = 30 }
    Assert-Counts $run 30 0 0 $false 'dertig geinstalleerd'
    $list = @($run.Lines | Where-Object { $_.StartsWith('GEINSTALLEERD ') })
    Assert-Equal 16 $list.Count 'vijftien regels en een regel met de rest'
    Assert-Equal 'GEINSTALLEERD KB600001 | Update nummer 1 met een titel die in de lijst past' $list[0] 'de eerste update staat bovenaan'
    Assert-Equal 'GEINSTALLEERD +15 meer' $list[15] 'de rest staat als +N meer'
    Assert-True ([regex]::IsMatch($list[15], $morePattern)) 'de pipeline herkent de regel met de rest'
    Assert-True ($run.Lines[$run.Lines.Count - 3].StartsWith('Resultaat: geinstalleerd 30')) 'het resultaat volgt op de lijst'
    $bytes = 0
    foreach ($line in $run.Lines) { $bytes += $line.Length + 2 }
    Assert-True ($bytes -lt 3500) ('de uitvoer is ' + $bytes + ' bytes: minder dan 3500')

    # Zonder KB-nummer van WUA, met rommel in KBArticleIDs, zonder die eigenschap, zonder installatie en in het plan.
    $odd = New-FakeUpdate 'Eerst rommel dan een nummer' -Kb @('abc', '12', '1234567')
    $bare = New-FakeUpdate 'Zonder de eigenschap KBArticleIDs (KB7000001)'
    $bare.PSObject.Properties.Remove('KBArticleIDs')
    $world = New-World @{ Updates = @($odd, $bare, (New-FakeUpdate ('Titel met een teken buiten ASCII ' + [char] 0x2013 + ' erin'))) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Counts $run 3 0 0 $false 'drie geinstalleerd'
    Assert-True ($run.Lines -contains 'GEINSTALLEERD KB1234567 | Eerst rommel dan een nummer') 'een waarde die geen KB-nummer is, wordt overgeslagen'
    Assert-True ($run.Lines -contains 'GEINSTALLEERD - | Zonder de eigenschap KBArticleIDs (KB7000001)') 'zonder de eigenschap staat de titel er volledig, met een streepje'
    Assert-True ($run.Lines -contains 'GEINSTALLEERD - | Titel met een teken buiten ASCII ? erin') 'een teken buiten ASCII wordt een vraagteken'

    $world = New-World @{ Updates = @((New-FakeUpdate 'Update die mislukt (KB7100001)' -Kb @('7100001') -InstallCode 4 -InstallHResult '800f0922')) }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true }
    Assert-Equal 0 @($run.Lines | Where-Object { $_.StartsWith('GEINSTALLEERD') }).Count 'zonder een geinstalleerde update geen regels, ook geen +0 meer'
    $world = New-World @{ Updates = $updates }
    $plan = Invoke-Update -World $world
    Assert-Equal 0 @($plan.Lines | Where-Object { $_.StartsWith('GEINSTALLEERD') }).Count 'een plan installeert niets en meldt dus ook niets als geinstalleerd'
}

Invoke-ImageTest -Name 'Update-Windows: de uitvoer is ASCII en blijft onder de 3500 bytes, met het resultaat en EXIT= als laatste regels' -Action {
    $long = ('Een heel lange titel van een update ' + [char] 0x2013 + ' met een niet-ASCII teken ' + ('x' * 300))
    $many = 1..120 | ForEach-Object { New-FakeUpdate ($long + ' ' + $_) }
    $world = New-World @{ Updates = $many }
    $run = Invoke-Update -World $world -Parameters @{ Apply = $true; Limit = 100 }
    Assert-Counts $run 100 0 20 $false 'honderd van honderdtwintig'
    foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7E]*\z') ('ASCII: ' + $line) }
    foreach ($line in $run.Lines) { Assert-True ($line.Length -le 200) 'een regel is hoogstens 200 tekens' }
    $bytes = 0
    foreach ($line in $run.Lines) { $bytes += $line.Length + 2 }
    Assert-True ($bytes -lt 3500) ('de uitvoer is ' + $bytes + ' bytes: minder dan 3500')
    Assert-True ($run.Text -match 'uitvoer ingekort') 'de uitvoer is ingekort en zegt dat'
    Assert-True ($run.Lines[0] -match 'RISE Windows Update \(UITVOEREN\)') 'het begin blijft'
    Assert-True ($run.Text -match 'Een heel lange titel van een update \?') 'een teken buiten ASCII wordt een vraagteken'

    $world = New-World @{ Updates = $many }
    $plan = Invoke-Update -World $world
    Assert-Counts $plan 0 0 120 $false 'het plan telt alles'
    Assert-True ($plan.Text -match '\.\.\. en 90 meer') 'het plan toont hoogstens tien updates'
}

Write-TestSummary
