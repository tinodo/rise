# Update-Windows.ps1 - draait EEN pas van Windows Update op de build-VM: zoeken, downloaden en installeren met de Windows
# Update Agent (WUA). Het is bedoeld voor de bouwmethode zonder Image Builder: de orchestrator roept het aan met Run Command
# (als SYSTEM), herstart de VM als rebootRequired:true wordt gemeld en roept het opnieuw aan tot er niets meer te doen is.
# Het script herstart de VM zelf NOOIT. Windows PowerShell 5.1, alleen ASCII, geen modules. Alleen COM via New-Object
# -ComObject: Reflection.Emit wordt onder Dynamic Code Security geblokkeerd (Learn); Add-Type werkte onder de gehandhaafde lijst in een FullLanguage-script van het image (runs 52303837102 en 52359690287), maar dit script draait op de bouw-VM voor er een lijst is.
#
# Zonder -Apply is dit een plan: het script ZOEKT alleen (dat wijzigt niets aan de machine), toont wat het zou installeren en
# downloadt en installeert niets. Met -Apply zorgt het eerst dat de diensten wuauserv, bits en cryptsvc draaien (een dienst die
# uit staat gaat op Manual; zonder een van deze drie is er een fout). usosvc is optioneel: ontbreekt hij, staat hij uit of is hij
# niet te starten, dan is dat een waarschuwing, want de WUA-COM werkt zonder. Verder zet het de Store-autoupdate uit (HKLM\SOFTWARE\Policies\Microsoft\
# WindowsStore AutoDownload = 2, zodat een bijgewerkte inbox-app op de bouw-account sysprep later niet laat mislukken met
# 0x80073cf2) en de automatische updates van Windows zelf (...\WindowsUpdate\AU NoAutoUpdate = 1, zodat de Update Orchestrator niet tegelijk zelf
# installeert en een herstart achterlaat; dit script werkt via de WUA-COM en die valt niet onder dat beleid) en doet het daarna de pas. Er kan geen
# interactieve vraag blijven hangen: een update die invoer van een gebruiker kan vragen wordt overgeslagen, een EULA wordt alleen met -AcceptEula
# geaccepteerd, de installatie draait stil (ForceQuiet) en zonder vragen om een bron (AllowSourcePrompts uit).
#
# Een herstart die wacht (ISystemInformation.RebootRequired van WUA of de sleutel RebootRequired van Windows Update of RebootPending van CBS)
# blokkeert het installeren. Met -AfterRestart (de aanroeper heeft de VM net herstart omdat een eerdere pas erom vroeg) installeert het toch als
# IUpdateInstaller.RebootRequiredBeforeInstallation onwaar is: een herstart heeft die melding dan niet weggehaald en WUA zelf vraagt er vooraf geen.
# Bij een geblokkeerde of doorgezette pas, en bij een pas die niets installeerde en toch een herstart vraagt, staan er regels DIAGNOSE met wat er
# wacht: de sleutels, de pakketten van CBS, de bestandsacties bij de volgende herstart, de laatste vijf regels van de updategeschiedenis (met wie ze
# uitvoerde), de opstarttijd en NoAutoUpdate. Gebruikersnamen in paden staan er als [naam].
#
# Welke updates: de updates van het zoekcriterium, zonder verborgen updates en zonder titels die bij een van de -like-patronen
# van -ExcludeTitle passen (standaard '*Preview*' en '*Feature update*', zoals het sjabloon van Image Builder), hoogstens
# -Limit stuks. Meerdere patronen: een lijst, of een tekst met ; ertussen (met -File geeft PowerShell 5.1 een lijst door als een
# tekst).
#
# Per update telt het resultaat van WUA: ResultCode 2 is geslaagd, 3 geslaagd met fouten, al het andere is mislukt, behalve als
# de HResult 80240024 is (WU_E_NO_UPDATE: er was niets te doen; dat is geen mislukking en de update blijft open). Een mislukte
# update staat in de uitvoer met zijn volgnummer, ResultCode en HResult en nooit met zijn titel; alleen het aantal telt in het
# resultaat.
#
# De laatste twee regels zijn het resultaat, compact en in ASCII, en de afsluitcode:
#   RISE-WU {"installed":N,"failed":M,"remaining":R,"rebootRequired":true|false}   (afsluitcode 0: de pas heeft gedraaid)
#   RISE-WU {"error":"<code>"}                                                      (afsluitcode 1: een echte fout)
#   EXIT=<afsluitcode>
# remaining is het aantal updates dat na de uitsluitingen nog openstaat (gevonden min geinstalleerd), ook die boven de limiet
# of die zijn overgeslagen; het is een rekensom en geen tweede zoekopdracht. 0 updates is geen fout. rebootRequired is waar als
# het resultaat van de installatie, ISystemInformation.RebootRequired of een van de registersleutels (Windows Update
# RebootRequired, CBS RebootPending) een herstart vraagt. De uitvoer blijft onder de 3500 bytes: Run Command bewaart alleen het
# laatste deel.
#
# Wat een pas installeerde, staat vlak voor het resultaat: een regel per geinstalleerde update (ook een die met fouten is
# geinstalleerd) in de vorm
#   GEINSTALLEERD <KB-nummer of -> | <titel, hoogstens 80 tekens>
# en bij meer dan 15 updates na de vijftiende regel GEINSTALLEERD +N meer. Het KB-nummer komt van WUA (KBArticleIDs); een update
# zonder KB-nummer krijgt een streepje, en staat het KB-nummer ook als (KB1234567) achter de titel, dan valt dat daar weg. De
# pijplijn leest de regels voor de samenvatting van de bouw (Get-VmWindowsUpdateItem in VmBuild.Lib.ps1). Ze staan achteraan, dus de
# inkorting van Write-Report laat ze staan: hoogstens 16 regels van hoogstens 110 tekens.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string[]] $ExcludeTitle = @('*Preview*', '*Feature update*'),
    [int] $Limit = 100,
    [string] $SearchCriteria = 'IsInstalled=0',
    [switch] $AcceptEula,
    [switch] $AfterRestart,
    [hashtable] $Providers
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$ConfirmPreference = 'None'

$script:Lines = New-Object System.Collections.Generic.List[string]
$script:ListLimit = 10
$script:ResultLimit = 15
$script:InstalledListLimit = 15
$script:TitleLimit = 80
$script:ServiceNames = @('wuauserv', 'bits', 'cryptsvc', 'usosvc')
$script:OptionalServices = @('usosvc')
$script:NoUpdate = '80240024'
$script:StoreKey = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
$script:AutoUpdateKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
$script:WuRebootKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
$script:CbsKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
$script:CbsRebootKey = $script:CbsKey + '\RebootPending'
$script:SessionManagerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
$script:DiagnosisItems = 3
$script:DiagnosisHistory = 5

function ConvertTo-AsciiText {
    param([AllowNull()][string] $Text, [int] $MaxLength = 200)
    if ($null -eq $Text) { return '' }
    $clean = ($Text -replace '[\r\n\t]+', ' ') -replace '[^\x20-\x7E]', '?'
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength - 3) + '...' }
    return $clean
}

# Een regel voor de uitvoer. Een functie die een waarde teruggeeft, schrijft nooit zelf: de regels gaan eerst in een lijst.
function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-AsciiText -Text $Text))
}

# Met -Apply blijft de uitvoer onder de 3500 bytes van Run Command: de eerste zes regels en zoveel van het eind als past. De
# laatste twee regels zijn altijd het resultaat en EXIT=<afsluitcode> (de orchestrator gebruikt EXIT= als terugval).
function Write-Report {
    param([string] $Final, [int] $ExitCode)
    $lines = $script:Lines.ToArray()
    if ($Apply) {
        $budget = 3000
        $total = 0
        foreach ($line in $lines) { $total += $line.Length + 2 }
        if ($total -gt $budget) {
            $kept = New-Object System.Collections.Generic.List[string]
            $head = [Math]::Min(6, $lines.Count)
            for ($i = 0; $i -lt $head; $i++) { [void] $kept.Add($lines[$i]) }
            [void] $kept.Add('... (uitvoer ingekort)')
            $used = 0
            foreach ($line in $kept) { $used += $line.Length + 2 }
            $tail = New-Object System.Collections.Generic.List[string]
            for ($i = $lines.Count - 1; $i -ge $head; $i--) {
                if ($used + $lines[$i].Length + 2 -gt $budget) { break }
                $used += $lines[$i].Length + 2
                $tail.Insert(0, $lines[$i])
            }
            $lines = @($kept.ToArray()) + @($tail.ToArray())
        }
    }
    foreach ($line in $lines) { Write-Output $line }
    Write-Output $Final
    Write-Output ('EXIT=' + $ExitCode)
}

# De HRESULT van een COM-fout als 8 kleine hexadecimale tekens (80240024). PowerShell verpakt een COMException in een
# MethodInvocationException, dus zoek de eerste COMException in de keten.
function Get-ComHResult {
    param($ErrorRecord)
    $exception = $ErrorRecord.Exception
    while ($null -ne $exception) {
        if ($exception -is [System.Runtime.InteropServices.COMException]) { return ('{0:x8}' -f [int] $exception.ErrorCode) }
        $exception = $exception.InnerException
    }
    return ('{0:x8}' -f [int] $ErrorRecord.Exception.HResult)
}

# De machine. De tests vervangen elk onderdeel: een provider is een scriptblock; een onbekende naam is een fout.
function New-DefaultProvider {
    $p = @{}
    $p['IsElevated'] = {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return ($identity.IsSystem -or (New-Object System.Security.Principal.WindowsPrincipal($identity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator))
    }
    $p['GetService'] = {
        param($Name)
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { return [pscustomobject]@{ Exists = $false; Status = ''; StartType = '' } }
        return [pscustomobject]@{ Exists = $true; Status = [string] $service.Status; StartType = [string] $service.StartType }
    }
    $p['SetStartType'] = { param($Name, $StartType) Set-Service -Name $Name -StartupType $StartType -ErrorAction Stop }
    $p['StartService'] = { param($Name) Start-Service -Name $Name -ErrorAction Stop }
    $p['NewSession'] = { New-Object -ComObject Microsoft.Update.Session }
    $p['NewCollection'] = { New-Object -ComObject Microsoft.Update.UpdateColl }
    $p['SystemRebootRequired'] = {
        $information = New-Object -ComObject Microsoft.Update.SystemInfo
        return [bool] $information.RebootRequired
    }
    $p['RegistryKeyExists'] = { param($Path) Test-Path -LiteralPath $Path }
    $p['GetRegistrySubKeyNames'] = {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) { return , @() }
        return , @(Get-ChildItem -LiteralPath $Path -ErrorAction Stop | ForEach-Object { $_.PSChildName })
    }
    $p['GetBootTime'] = { return (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime() }
    $p['GetRegistryValue'] = {
        param($Key, $Name)
        $item = Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $item) { return $null }
        return , $item.$Name
    }
    $p['SetRegistryValue'] = {
        param($Key, $Name, $Value)
        if (-not (Test-Path -LiteralPath $Key)) { [void] (New-Item -Path $Key -Force) }
        [void] (New-ItemProperty -LiteralPath $Key -Name $Name -PropertyType DWord -Value ([int] $Value) -Force)
    }
    return $p
}

# Waarom een herstart nodig is: ISystemInformation.RebootRequired van WUA, de sleutel RebootRequired van Windows Update en de
# sleutel RebootPending van CBS. Leeg als er niets wacht. De lijst komt als een geheel terug (komma voor de array).
function Get-RebootReason {
    param([hashtable] $P)
    $reasons = New-Object System.Collections.Generic.List[string]
    try {
        if ([bool] (& $P['SystemRebootRequired'])) { [void] $reasons.Add('wua') }
    }
    catch {
        Add-Line 'WAARSCHUWING: ISystemInformation.RebootRequired is niet te lezen'
    }
    if ([bool] (& $P['RegistryKeyExists'] $script:WuRebootKey)) { [void] $reasons.Add('sleutel-windows-update') }
    if ([bool] (& $P['RegistryKeyExists'] $script:CbsRebootKey)) { [void] $reasons.Add('sleutel-cbs') }
    return , $reasons.ToArray()
}

# Wat de installer van WUA zelf zegt over een herstart vooraf: 'ja', 'nee' of 'onbekend' (niet te lezen).
function Get-InstallerRebootAnswer {
    param($Session)
    try {
        $installer = $Session.CreateUpdateInstaller()
        if ([bool] $installer.RebootRequiredBeforeInstallation) { return 'ja' }
        return 'nee'
    }
    catch {
        return 'onbekend'
    }
}

# Wat er op een herstart wacht, als regels DIAGNOSE. Alleen lezen; een onderdeel dat niet te lezen is, staat er als 'niet te lezen' en maakt
# de pas nooit stuk. De paden en titels komen van de VM: gebruikersnamen worden [naam]; de pipeline haalt ID's eruit.
function Add-RebootDiagnosis {
    param([hashtable] $P, $Searcher, [string[]] $Reasons, [string] $InstallerAnswer)

    $boot = 'niet te lezen'
    try { $boot = ([datetime] (& $P['GetBootTime'])).ToString('yyyy-MM-ddTHH:mm:ssZ') } catch { $boot = 'niet te lezen' }
    Add-Line ('DIAGNOSE herstart: redenen ' + ($Reasons -join ', ') + '; installer vraagt vooraf een herstart: ' + $InstallerAnswer + '; opgestart ' + $boot)

    try {
        $inProgress = 'nee'
        if ([bool] (& $P['RegistryKeyExists'] ($script:CbsKey + '\RebootInProgress'))) { $inProgress = 'ja' }
        $names = & $P['GetRegistrySubKeyNames'] ($script:CbsKey + '\PackagesPending')
        $text = 'DIAGNOSE cbs: RebootInProgress ' + $inProgress + '; PackagesPending ' + @($names).Count
        if (@($names).Count -gt 0) { $text += ': ' + ((@($names) | Select-Object -First $script:DiagnosisItems) -join ', ') }
        Add-Line $text
    }
    catch {
        Add-Line 'DIAGNOSE cbs: niet te lezen'
    }

    try {
        $value = & $P['GetRegistryValue'] $script:SessionManagerKey 'PendingFileRenameOperations'
        # Paren van bron en doel; een leeg doel betekent verwijderen.
        $sources = New-Object System.Collections.Generic.List[string]
        $all = @()
        if ($null -ne $value) { $all = @($value) }
        for ($i = 0; $i -lt $all.Count; $i += 2) {
            $source = [regex]::Replace([string] $all[$i], '\A!?\\\?\?\\', '')
            if ($source.Length -gt 0) { [void] $sources.Add([regex]::Replace($source, '(?i)(\\Users\\)(?!(Public|Default)(\\|\z))[^\\]+', '${1}[naam]')) }
        }
        $text = 'DIAGNOSE bestandsacties bij herstart: ' + $sources.Count
        if ($sources.Count -gt 0) { $text += ': ' + ((@($sources) | Select-Object -First $script:DiagnosisItems) -join ', ') }
        Add-Line $text
    }
    catch {
        Add-Line 'DIAGNOSE bestandsacties bij herstart: niet te lezen'
    }

    try {
        $policy = & $P['GetRegistryValue'] $script:AutoUpdateKey 'NoAutoUpdate'
        $text = 'afwezig'
        if ($null -ne $policy) { $text = [string] $policy }
        Add-Line ('DIAGNOSE beleid: NoAutoUpdate ' + $text)
    }
    catch {
        Add-Line 'DIAGNOSE beleid: niet te lezen'
    }

    try {
        $total = [int] $Searcher.GetTotalHistoryCount()
        if ($total -le 0) {
            Add-Line 'DIAGNOSE geschiedenis: leeg'
        }
        else {
            foreach ($entry in $Searcher.QueryHistory(0, [Math]::Min($script:DiagnosisHistory, $total))) {
                $operation = 'installatie'
                if ([int] $entry.Operation -eq 2) { $operation = 'verwijdering' }
                Add-Line ('DIAGNOSE geschiedenis: ' + ([datetime] $entry.Date).ToString('yyyy-MM-ddTHH:mmZ') + ' code ' + [int] $entry.ResultCode +
                    ' ' + $operation + ' door ' + [string] $entry.ClientApplicationID + ': ' + [string] $entry.Title)
            }
        }
    }
    catch {
        Add-Line 'DIAGNOSE geschiedenis: niet te lezen'
    }
}

function Initialize-UpdateService {
    param([hashtable] $P)
    foreach ($name in $script:ServiceNames) {
        $optional = ($script:OptionalServices -contains $name)
        $service = & $P['GetService'] $name
        if (-not [bool] $service.Exists) {
            Add-Line ('AFWEZIG: dienst ' + $name)
            if ($Apply -and -not $optional) { throw ('service-missing-' + $name) }
            continue
        }
        if ([string] $service.StartType -eq 'Disabled') {
            if ($Apply) {
                try {
                    [void] (& $P['SetStartType'] $name 'Manual')
                }
                catch {
                    if (-not $optional) { throw ('service-enable-' + $name) }
                    Add-Line ('WAARSCHUWING: dienst ' + $name + ' staat uit en is niet op Manual te zetten; de WUA werkt ook zonder')
                    continue
                }
                Add-Line ('OK: dienst ' + $name + ' stond uit (Disabled) en staat nu op Manual')
            }
            else {
                Add-Line ('PLAN: dienst ' + $name + ' staat uit (Disabled); met -Apply gaat hij op Manual')
            }
        }
        if ([string] $service.Status -eq 'Running') {
            Add-Line ('OK: dienst ' + $name + ' draait')
        }
        elseif ($Apply) {
            try {
                [void] (& $P['StartService'] $name)
            }
            catch {
                if (-not $optional) { throw ('service-start-' + $name) }
                Add-Line ('WAARSCHUWING: dienst ' + $name + ' is niet te starten; de WUA werkt ook zonder')
                continue
            }
            Add-Line ('OK: dienst ' + $name + ' is gestart')
        }
        else {
            Add-Line ('PLAN: dienst ' + $name + ' starten (nu ' + [string] $service.Status + ')')
        }
    }
}

function New-Result {
    param([int] $Installed, [int] $Failed, [int] $Remaining, [bool] $RebootRequired)
    return [pscustomobject]@{ Installed = $Installed; Failed = $Failed; Remaining = $Remaining; RebootRequired = $RebootRequired }
}

# Store-autoupdate uit (beleid AutoDownload = 2, in-box ADMX WindowsStore.admx). Een inbox-app die op de bouw-account is
# bijgewerkt, laat sysprep later mislukken (Learn: Sysprep fails with Microsoft Store apps, fout 0x80073cf2).
function Initialize-StorePolicy {
    param([hashtable] $P)
    $now = & $P['GetRegistryValue'] $script:StoreKey 'AutoDownload'
    $text = 'afwezig'
    if ($null -ne $now) { $text = [string] $now }
    if ($text -eq '2') {
        Add-Line 'OK: Store-autoupdate staat al uit (AutoDownload = 2)'
        return
    }
    if (-not $Apply) {
        Add-Line ('PLAN: Store-autoupdate uitzetten: HKLM\SOFTWARE\Policies\Microsoft\WindowsStore AutoDownload = 2 (nu ' + $text + ')')
        return
    }
    try { [void] (& $P['SetRegistryValue'] $script:StoreKey 'AutoDownload' 2) } catch { throw 'store-policy-failed' }
    if ([string] (& $P['GetRegistryValue'] $script:StoreKey 'AutoDownload') -ne '2') { throw 'store-policy-failed' }
    Add-Line 'OK: Store-autoupdate uitgezet (AutoDownload = 2)'
}

# Automatische updates van Windows zelf uit (NoAutoUpdate = 1, in-box ADMX WindowsUpdate.admx; het image zet hetzelfde beleid). De WUA-COM van dit
# script blijft werken.
function Initialize-AutoUpdatePolicy {
    param([hashtable] $P)
    $now = & $P['GetRegistryValue'] $script:AutoUpdateKey 'NoAutoUpdate'
    $text = 'afwezig'
    if ($null -ne $now) { $text = [string] $now }
    if ($text -eq '1') {
        Add-Line 'OK: automatische updates staan al uit (NoAutoUpdate = 1)'
        return
    }
    if (-not $Apply) {
        Add-Line ('PLAN: automatische updates uitzetten: HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU NoAutoUpdate = 1 (nu ' + $text + ')')
        return
    }
    try { [void] (& $P['SetRegistryValue'] $script:AutoUpdateKey 'NoAutoUpdate' 1) } catch { throw 'au-policy-failed' }
    if ([string] (& $P['GetRegistryValue'] $script:AutoUpdateKey 'NoAutoUpdate') -ne '1') { throw 'au-policy-failed' }
    Add-Line 'OK: automatische updates uitgezet (NoAutoUpdate = 1)'
}

# De uitkomst van WUA voor een update: ok (ResultCode 2), warning (3, geslaagd met fouten), nothing (HResult 80240024, WU_E_NO_UPDATE:
# er was niets te doen, geen mislukking) of failed (al het andere, ook afgebroken en niet gestart).
function Get-UpdateOutcome {
    param([int] $Code, [int] $HResult)
    if ($Code -eq 2) { return 'ok' }
    if ($Code -eq 3) { return 'warning' }
    if (('{0:x8}' -f $HResult) -eq $script:NoUpdate) { return 'nothing' }
    return 'failed'
}

# Het resultaat van een update uit een IUpdateDownloadResult of IUpdateInstallationResult: ResultCode en HResult. Een resultaat dat
# niet te lezen is, telt als mislukt (ResultCode 4).
function Get-UpdateResult {
    param($Result, [int] $Index)
    $code = 4
    $hresult = 0
    try {
        $one = $Result.GetUpdateResult($Index)
        $code = [int] $one.ResultCode
        $hresult = [int] $one.HResult
    }
    catch {
        $code = 4
    }
    return [pscustomobject]@{ Code = $code; HResult = $hresult; Hex = ('{0:x8}' -f $hresult) }
}

# Het KB-nummer en de ingekorte titel van een update, voor de lijst van wat een pas installeerde. WUA geeft de KB-nummers als een lijst met
# alleen cijfers (KBArticleIDs); het eerste telt. Een update zonder KB-nummer (of een object dat de eigenschap niet heeft) krijgt een streepje. Staat het
# KB-nummer ook als (KB1234567) achter de titel, dan valt dat daar weg: het staat al apart.
function Get-UpdateLabel {
    param($Update)
    $kb = '-'
    try {
        foreach ($id in @($Update.KBArticleIDs)) {
            $text = ([string] $id).Trim()
            if ($text -match '^[0-9]{4,9}$') { $kb = 'KB' + $text; break }
        }
    }
    catch {
        $kb = '-'
    }
    $title = ''
    try { $title = [string] $Update.Title } catch { $title = '' }
    if ($kb -ne '-') { $title = $title -replace ('\s*\(' + [regex]::Escape($kb) + '\)\s*$'), '' }
    $short = ConvertTo-AsciiText -Text $title.Trim() -MaxLength $script:TitleLimit
    if ($short.Length -eq 0) { $short = '(geen titel)' }
    return [pscustomobject]@{ Kb = $kb; Title = $short }
}

function Invoke-UpdatePass {
    param([hashtable] $P, [string[]] $Patterns)

    $mode = 'PLAN'
    if ($Apply) { $mode = 'UITVOEREN' }
    Add-Line ('RISE Windows Update (' + $mode + '): zoekcriterium ' + $SearchCriteria + ', hoogstens ' + $Limit + ' update(s)')
    Initialize-UpdateService -P $P
    Initialize-StorePolicy -P $P
    Initialize-AutoUpdatePolicy -P $P

    try { $session = & $P['NewSession'] } catch { throw 'com-session' }
    try { $session.ClientApplicationID = 'RISE' } catch { Add-Line 'WAARSCHUWING: ClientApplicationID is niet te zetten' }
    try { $searcher = $session.CreateUpdateSearcher() } catch { throw ('com-searcher-' + (Get-ComHResult $_)) }
    $searchResult = $null
    try {
        $searchResult = $searcher.Search($SearchCriteria)
    }
    catch {
        $hex = Get-ComHResult $_
        if ($hex -ne $script:NoUpdate) { throw ('search-failed-' + $hex) }
        Add-Line 'WUA meldt dat er geen updates zijn (80240024): dat is geen fout'
    }

    $found = New-Object System.Collections.Generic.List[object]
    if ($null -ne $searchResult) {
        $searchCode = [int] $searchResult.ResultCode
        if ($searchCode -ne 2 -and $searchCode -ne 3) { throw ('search-result-' + $searchCode) }
        foreach ($update in $searchResult.Updates) { [void] $found.Add($update) }
    }
    # Uitsluiten: titels die bij een patroon passen en verborgen updates. Wat overblijft, staat nog open (remaining).
    $candidates = New-Object System.Collections.Generic.List[object]
    foreach ($update in $found) {
        $title = [string] $update.Title
        $skip = [bool] $update.IsHidden
        foreach ($pattern in $Patterns) {
            if ($title -like $pattern) { $skip = $true }
        }
        if (-not $skip) { [void] $candidates.Add($update) }
    }
    $excluded = $found.Count - $candidates.Count

    # Overslaan zonder uit te sluiten: een update die invoer kan vragen of een EULA heeft die niet is geaccepteerd.
    $eligible = New-Object System.Collections.Generic.List[object]
    $skippedInput = 0
    $skippedEula = 0
    foreach ($update in $candidates) {
        if ([bool] $update.InstallationBehavior.CanRequestUserInput) { $skippedInput++; continue }
        if (-not [bool] $update.EulaAccepted -and -not $AcceptEula) { $skippedEula++; continue }
        [void] $eligible.Add($update)
    }
    $selected = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt [Math]::Min($Limit, $eligible.Count); $i++) { [void] $selected.Add($eligible[$i]) }

    Add-Line ('Gevonden: ' + $found.Count + ' update(s); uitgesloten (titel of verborgen): ' + $excluded + '; open: ' + $candidates.Count + '; in deze pas: ' + $selected.Count)
    if ($skippedInput -gt 0) { Add-Line ('Overgeslagen: ' + $skippedInput + ' update(s) die invoer van een gebruiker kunnen vragen') }
    if ($skippedEula -gt 0) { Add-Line ('Overgeslagen: ' + $skippedEula + ' update(s) met een EULA (gebruik -AcceptEula om ze te accepteren)') }

    $prefix = 'PLAN: installeren '
    if ($Apply) { $prefix = 'TE INSTALLEREN ' }
    $shown = 0
    foreach ($update in $selected) {
        if ($shown -ge $script:ListLimit) { Add-Line ('... en ' + ($selected.Count - $shown) + ' meer'); break }
        $shown++
        Add-Line ($prefix + $shown + '/' + $selected.Count + ': ' + [string] $update.Title)
    }

    $rebootBefore = Get-RebootReason -P $P
    if (-not $Apply) {
        if ($rebootBefore.Count -gt 0) { Add-Line ('Herstart nodig: ja (' + ($rebootBefore -join ', ') + ')') }
        Add-Line 'RISE Windows Update (PLAN): er is niets gedownload of geinstalleerd.'
        return (New-Result -Installed 0 -Failed 0 -Remaining $candidates.Count -RebootRequired ($rebootBefore.Count -gt 0))
    }
    if ($selected.Count -eq 0) {
        Add-Line 'Niets te installeren in deze pas.'
        if ($rebootBefore.Count -gt 0) {
            Add-RebootDiagnosis -P $P -Searcher $searcher -Reasons $rebootBefore -InstallerAnswer (Get-InstallerRebootAnswer -Session $session)
        }
        return (New-Result -Installed 0 -Failed 0 -Remaining $candidates.Count -RebootRequired ($rebootBefore.Count -gt 0))
    }
    if ($rebootBefore.Count -gt 0) {
        $installerAnswer = Get-InstallerRebootAnswer -Session $session
        if (-not ($AfterRestart -and $installerAnswer -eq 'nee')) {
            Add-Line ('HERSTART NODIG (' + ($rebootBefore -join ', ') + '): niets geinstalleerd. Herstart de VM en draai het script opnieuw.')
            Add-RebootDiagnosis -P $P -Searcher $searcher -Reasons $rebootBefore -InstallerAnswer $installerAnswer
            return (New-Result -Installed 0 -Failed 0 -Remaining $candidates.Count -RebootRequired $true)
        }
        Add-Line ('WAARSCHUWING: na een herstart wacht er nog een herstart (' + ($rebootBefore -join ', ') + '), maar WUA vraagt er vooraf geen: installeren gaat door.')
        Add-RebootDiagnosis -P $P -Searcher $searcher -Reasons $rebootBefore -InstallerAnswer $installerAnswer
    }

    $items = New-Object System.Collections.Generic.List[object]
    foreach ($update in $selected) {
        [void] $items.Add([pscustomobject]@{ Update = $update; Index = ($items.Count + 1); Failed = $false; Installed = $false; Skip = $false })
    }

    foreach ($item in $items) {
        if (-not [bool] $item.Update.EulaAccepted) {
            try { $item.Update.AcceptEula() } catch { throw ('eula-' + (Get-ComHResult $_)) }
            Add-Line ('EULA geaccepteerd voor update ' + $item.Index + ' van ' + $items.Count)
        }
    }

    $toDownload = New-Object System.Collections.Generic.List[object]
    foreach ($item in $items) {
        if (-not [bool] $item.Update.IsDownloaded) { [void] $toDownload.Add($item) }
    }
    if ($toDownload.Count -gt 0) {
        $collection = & $P['NewCollection']
        foreach ($item in $toDownload) { [void] $collection.Add($item.Update) }
        $downloadResult = $null
        try {
            $downloader = $session.CreateUpdateDownloader()
            $downloader.Updates = $collection
            $downloadResult = $downloader.Download()
        }
        catch {
            $hex = Get-ComHResult $_
            if ($hex -eq $script:NoUpdate) {
                # WUA zegt: geen updates. Wat niet gedownload is, wordt niet geinstalleerd en staat nog open; het is geen fout.
                Add-Line 'WAARSCHUWING: WUA meldt dat er niets te downloaden is (80240024)'
                foreach ($item in $toDownload) { $item.Skip = $true }
            }
            else {
                throw ('download-failed-' + $hex)
            }
        }
        if ($null -ne $downloadResult) {
            $downloaded = 0
            $notDownloaded = 0
            $failedDownloads = 0
            for ($i = 0; $i -lt $toDownload.Count; $i++) {
                $one = Get-UpdateResult -Result $downloadResult -Index $i
                $outcome = Get-UpdateOutcome -Code $one.Code -HResult $one.HResult
                if ($outcome -eq 'ok' -or $outcome -eq 'warning') {
                    $downloaded++
                }
                elseif ($outcome -eq 'nothing') {
                    $toDownload[$i].Skip = $true
                    $notDownloaded++
                }
                else {
                    $toDownload[$i].Failed = $true
                    $failedDownloads++
                    if ($failedDownloads -le $script:ResultLimit) { Add-Line ('DOWNLOAD MISLUKT: update ' + $toDownload[$i].Index + ' van ' + $items.Count + ' (resultaat ' + $one.Code + ', HResult ' + $one.Hex + ')') }
                }
            }
            Add-Line ('Gedownload: ' + $downloaded + ' van ' + $toDownload.Count + '; mislukt: ' + $failedDownloads + '; niets te doen (80240024): ' + $notDownloaded)
        }
    }

    $toInstall = New-Object System.Collections.Generic.List[object]
    foreach ($item in $items) {
        if (-not $item.Failed -and -not $item.Skip) { [void] $toInstall.Add($item) }
    }
    $rebootFromResult = $false
    if ($toInstall.Count -gt 0) {
        $collection = & $P['NewCollection']
        foreach ($item in $toInstall) { [void] $collection.Add($item.Update) }
        $installResult = $null
        try {
            $installer = $session.CreateUpdateInstaller()
            $installer.Updates = $collection
            try { $installer.ClientApplicationID = 'RISE' } catch { Add-Line 'WAARSCHUWING: ClientApplicationID van de installer is niet te zetten' }
            try { $installer.AllowSourcePrompts = $false } catch { Add-Line 'WAARSCHUWING: AllowSourcePrompts is niet uit te zetten' }
            try { $installer.ForceQuiet = $true } catch { Add-Line 'WAARSCHUWING: ForceQuiet is niet aan te zetten' }
            $installResult = $installer.Install()
        }
        catch {
            $hex = Get-ComHResult $_
            if ($hex -eq $script:NoUpdate) { Add-Line 'WAARSCHUWING: WUA meldt dat er niets te installeren is (80240024)' } else { throw ('install-failed-' + $hex) }
        }
        if ($null -ne $installResult) {
            $rebootFromResult = [bool] $installResult.RebootRequired
            $listed = 0
            for ($i = 0; $i -lt $toInstall.Count; $i++) {
                $one = Get-UpdateResult -Result $installResult -Index $i
                $outcome = Get-UpdateOutcome -Code $one.Code -HResult $one.HResult
                $line = ''
                $label = 'update ' + $toInstall[$i].Index + ' van ' + $items.Count
                if ($outcome -eq 'ok') {
                    $toInstall[$i].Installed = $true
                    $line = 'OK: ' + $label + ' geinstalleerd'
                }
                elseif ($outcome -eq 'warning') {
                    $toInstall[$i].Installed = $true
                    $line = 'WAARSCHUWING: ' + $label + ' geinstalleerd met fouten (HResult ' + $one.Hex + ')'
                }
                elseif ($outcome -eq 'nothing') {
                    $toInstall[$i].Skip = $true
                    $line = 'OVERGESLAGEN: ' + $label + ' (WUA: niets te doen, 80240024)'
                }
                else {
                    $toInstall[$i].Failed = $true
                    $line = 'MISLUKT: ' + $label + ' (resultaat ' + $one.Code + ', HResult ' + $one.Hex + ')'
                }
                if ($listed -lt $script:ResultLimit) { Add-Line $line } elseif ($listed -eq $script:ResultLimit) { Add-Line '... (verdere resultaten niet getoond)' }
                $listed++
            }
        }
    }

    $installed = 0
    $failed = 0
    $skipped = 0
    foreach ($item in $items) {
        if ($item.Installed) { $installed++ }
        elseif ($item.Failed) { $failed++ }
        elseif ($item.Skip) { $skipped++ }
    }
    # Wat deze pas installeerde, een regel per update (ook een die met fouten is geinstalleerd): GEINSTALLEERD <KB-nummer of -> | <titel>. Meer dan InstalledListLimit updates:
    # de rest is een regel GEINSTALLEERD +N meer. De regels staan vlak voor het resultaat, zodat de inkorting van Write-Report ze laat staan.
    $listedInstalled = 0
    foreach ($item in $items) {
        if (-not $item.Installed) { continue }
        if ($listedInstalled -ge $script:InstalledListLimit) {
            Add-Line ('GEINSTALLEERD +' + ($installed - $listedInstalled) + ' meer')
            break
        }
        $listedInstalled++
        $updateLabel = Get-UpdateLabel -Update $item.Update
        Add-Line ('GEINSTALLEERD ' + $updateLabel.Kb + ' | ' + $updateLabel.Title)
    }
    Add-Line ('Resultaat: geinstalleerd ' + $installed + ', mislukt ' + $failed + ', niets te doen ' + $skipped)
    $rebootAfter = Get-RebootReason -P $P
    $reboot = ($rebootFromResult -or ($rebootAfter.Count -gt 0))
    if ($reboot) {
        $why = New-Object System.Collections.Generic.List[string]
        if ($rebootFromResult) { [void] $why.Add('resultaat-installatie') }
        foreach ($reason in $rebootAfter) { [void] $why.Add([string] $reason) }
        Add-Line ('Herstart nodig: ja (' + ($why -join ', ') + ')')
        if ($installed -eq 0) {
            Add-RebootDiagnosis -P $P -Searcher $searcher -Reasons $why.ToArray() -InstallerAnswer (Get-InstallerRebootAnswer -Session $session)
        }
    }
    return (New-Result -Installed $installed -Failed $failed -Remaining ($candidates.Count - $installed) -RebootRequired $reboot)
}

$exitCode = 0
$final = ''
try {
    if ($Limit -lt 1 -or $Limit -gt 500) { throw 'invalid-limit' }
    if ($SearchCriteria -cnotmatch '^[\x20-\x7E]{1,300}$') { throw 'invalid-search-criteria' }
    $patterns = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($ExcludeTitle)) {
        foreach ($part in ([string] $entry).Split(';')) {
            $pattern = $part.Trim()
            if ($pattern.Length -eq 0) { continue }
            if ($pattern -cnotmatch '^[\x20-\x7E]{1,100}$') { throw 'invalid-exclude-title' }
            try { [void] ('x' -like $pattern) } catch { throw 'invalid-exclude-title' }
            [void] $patterns.Add($pattern)
        }
    }

    $provider = New-DefaultProvider
    if ($null -ne $Providers) {
        foreach ($key in @($Providers.Keys)) {
            if (-not $provider.ContainsKey($key)) { throw 'provider-unknown' }
            $provider[$key] = $Providers[$key]
        }
    }
    if ($Apply -and -not [bool] (& $provider['IsElevated'])) { throw 'not-elevated' }

    # Een functie die per ongeluk iets naar de pijplijn schrijft, mag het resultaat niet vervuilen: het laatste object telt.
    $passOutput = @(Invoke-UpdatePass -P $provider -Patterns $patterns.ToArray())
    $result = $passOutput[$passOutput.Count - 1]
    $rebootText = 'false'
    if ($result.RebootRequired) { $rebootText = 'true' }
    $final = 'RISE-WU {"installed":' + $result.Installed + ',"failed":' + $result.Failed + ',"remaining":' + $result.Remaining + ',"rebootRequired":' + $rebootText + '}'
}
catch {
    $message = [string] $_.Exception.Message
    $code = 'unexpected-error'
    if ($message -cmatch '^[a-z0-9-]{1,48}$') { $code = $message } else { Add-Line ('FOUT: ' + $message) }
    $final = 'RISE-WU {"error":"' + $code + '"}'
    $exitCode = 1
}

Write-Report -Final $final -ExitCode $exitCode
exit $exitCode
