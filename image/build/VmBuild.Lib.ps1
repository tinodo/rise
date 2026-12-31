Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'PostBuild.Lib.ps1')

# De bouwmethode vm (buildMethod vm): de pipeline maakt een eigen bouw-VM, voert de stappen van de build erop uit met Run Command en
# legt de VM daarna vast in de galleries. Er is geen opslagonderdeel van ons: geen account, geen container, geen deelbare toegang,
# geen bestandsshare en geen private endpoint, en geen Run Command met scriptUri of outputBlobUri. (Beheerde boot diagnostics en de
# gast-status van Trusted Launch beheert Azure zelf; ze vallen daar buiten.) Het script staat inline in de aanroep; de bestanden van RISE
# haalt de VM zelf op van GitHub, op de commit van de run, met een controlesom (File-stappen, zie ImageBuild.Lib.ps1).
# Alles in Azure loopt via Invoke-AzSafe. Er komen geen ID's in het log en het wachtwoord van de VM wordt afgeschermd.
#
# Waarom managed Run Command en niet de oude actie invoke: Learn (Run scripts in a Windows VM using managed Run Commands) noemt voor
# managed Run Command een eigen tijdslimiet per script (timeoutInSeconds), lange scripts, asynchroon uitvoeren, en een instance view met
# staat, afsluitcode, uitvoer en foutuitvoer; verwijderen van de resource stopt een lopend script. De oude actie geeft alleen de laatste
# 4096 bytes uitvoer, heeft geen afsluitcode, is niet te annuleren en stopt na 90 minuten. Per VM kunnen hoogstens 25 managed Run
# Commands bestaan: elk wordt na het lezen verwijderd. Van de uitvoer bewaart Run Command alleen de laatste 4 KB, dus elk script
# eindigt met een resultaatregel en met EXIT=<code>. Provisioning Succeeded zegt niet dat het script slaagde: een stap telt alleen
# als executionState Succeeded is, de afsluitcode 0 is en de laatste regel EXIT=0 is.
# De pipeline herstart nooit binnen een Run Command en laat er nooit twee tegelijk lopen. Een herstart doet de orchestrator tussen twee
# Run Commands (az vm restart); daarna wacht ze op een agent die Ready is EN op een veranderde boottijd, en pas dan volgt de volgende.
# Elk script legt de boottijd bij het begin en het einde vast, zodat een herstart die de pipeline niet deed ook opvalt.
# Wat Learn niet zegt, staat in image/build/README.md onder 'Niet gemeten'.

$script:VmRunCommandNamePrefix = 'rise-step-'
$script:VmRunCommandPollSeconds = 20
$script:VmRunCommandGraceMinutes = 3
$script:VmRunCommandMaxReadFailures = 12
# Een eigen, voorzichtige grens: Learn noemt geen maximum voor de grootte van een script. Het manifest (base64) is het grootste stuk.
$script:VmScriptMaxChars = 200000

$script:VmFileStepMinutes = 10
$script:VmScriptStepMinutes = 60
# De stappen van de vastlegfase. De fase Mark van Prepare-Capture.ps1 doet alleen controles en schrijft een bestand: seconden, hoogstens een paar
# minuten. De fase Capture wacht eerst tot de VM 120 seconden draait (hoogstens 200 seconden) en tot TiWorker.exe stilstaat (hoogstens 300
# seconden), wacht dan hoogstens 20 minuten op sysprep en hoogstens 2 minuten op het einde van de taak en het proces, en ruimt op: samen hoogstens
# ongeveer 34 minuten volgens de constanten van het script (niet gemeten). De maximale stapduur van de fase Capture (en van de stappen die er
# vlak voor komen) ligt daar ruim boven, die van de fase Mark ruim boven wat ze nodig heeft; wat er over is van de bouwtijd en van de bouwstap
# van de workflow geldt ook (Get-VmStepTimeoutMinutes).
$script:VmMarkStepMinutes = 10
$script:VmCaptureStepMinutes = 50
# Noemt de configuratie een wachttijd voor sysprep (buildVm.sysprepTimeoutMinutes, -SysprepTimeoutSeconds), dan is de maximale stapduur van de
# fase Capture die wachttijd plus deze minuten (de wachttijden die er niet bij horen staan hierboven: samen ruim onder de 30 minuten), en
# minstens VmCaptureStepMinutes. Hetzelfde geldt voor een proef van het sysprep-lab. Een diagnose-deel (alleen lezen) krijgt hoogstens
# VmDiagnoseStepMinutes.
$script:VmCaptureOverheadMinutes = 30
$script:VmDiagnoseStepMinutes = 10
$script:VmWindowsUpdatePassMinutes = 75
$script:VmBootProbeMinutes = 5
$script:VmRestartWaitMinutes = 30
$script:VmExtensionWaitMinutes = 15
$script:VmExtensionSettleSeconds = 60
$script:VmExtensionMaxAttempts = 3
$script:VmExtensionFolderWaitMinutes = 5
$script:VmDeallocateWaitMinutes = 15
# Een beleid installeert Guest Configuration pas ongeveer 10 tot 15 minuten nadat de VM is gemaakt. De laatste ronde waarin de pipeline
# extensies verwijdert, begint daarom pas als de bouw-VM minstens zo lang bestaat; wat daarna nog binnenkomt, valt op bij de controle
# na Prepare-Capture (alleen lezen) en laat de build stoppen.
$script:VmMinimumAgeMinutes = 25

# De extensie van het Run Command-mechanisme blijft staan: zonder zou de pipeline de VM niet meer kunnen aansturen, en de engine van
# RISE gebruikt dezelfde extensie op elke examen-VM.
$script:VmOwnExtensionPattern = 'RunCommand'
# Platformsoftware van Azure (uitgever Microsoft.CPlat.Core): de controle na Prepare-Capture laat die toe, de verwijderrondes voor sysprep
# verwijderen alles behalve de Run Command-extensie.
$script:VmPlatformPublisherPattern = '^Microsoft\.CPlat\.Core$'
$script:VmPlatformTypePattern = '^Microsoft\.CPlat\.Core\.'
$script:VmExtensionRoot = 'C:\Packages\Plugins'

# De staat die Prepare-Capture.ps1 meldt als sysprep klaar is (ImageState in het register). De VM sluit dan zelf niet af.
$script:VmCaptureImageState = 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE'

# De labels van de stap die Prepare-Capture.ps1 -Phase Mark -Apply draait (gewoon en als diagnose). Alleen voor die stappen controleert
# Invoke-VmScript de resultaatregel RISE-MARK en bewaart het de laatste regels van de uitvoer voor de samenvatting.
$script:VmMarkLabels = @('prepare-capture-mark', 'diagnose-prepare-capture-mark')

$script:VmTerminalRunCommandStates = @('Succeeded', 'Failed', 'TimedOut', 'Canceled')

function New-VmBuildSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [Parameter(Mandatory)]
        [string] $Location,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [Parameter(Mandatory)]
        [datetime] $BuildDeadlineUtc,

        [Parameter(Mandatory)]
        [int] $BuildTimeoutMinutes,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow },

        # De diagnosemodus (buildVm.continueAfterStepFailure): na een mislukte stap gaat de build door met de volgende stappen.
        [bool] $Diagnose = $false,

        # De wachttijd op sysprep in minuten (buildVm.sysprepTimeoutMinutes); 0 als de configuratie er geen noemt.
        [int] $SysprepTimeoutMinutes = 0,

        # De strategie van de gewone Capture (buildVm.sysprepStrategy: Account, TaskS4U of StartProcess); leeg als de aanroeper er geen kent.
        [AllowEmptyString()]
        [string] $CaptureStrategy = ''
    )

    return [pscustomobject]@{
        ResourceGroup = $ResourceGroup
        VmName = $VmName
        Location = $Location
        WorkDirectory = $WorkDirectory
        BuildDeadlineUtc = $BuildDeadlineUtc
        BuildTimeoutMinutes = $BuildTimeoutMinutes
        Sleep = $Sleep
        Clock = $Clock
        Diagnose = $Diagnose
        SysprepTimeoutMinutes = $SysprepTimeoutMinutes
        CaptureStrategy = $CaptureStrategy
        Counter = 0
        BootTime = ''
        VmCreatedUtc = $null
        LargestScript = 0
        # Het resultaat van de laatste Run Command (Invoke-VmRunCommand): de stappen van het sysprep-lab lezen er de volledige uitvoer uit,
        # ook als de stap mislukte.
        LastRun = $null
        # Het record van het sysprep-lab (Get-VmLabRecord); $null zolang het lab niet draaide.
        Lab = $null
        Timings = [System.Collections.Generic.List[object]]::new()
        StepResults = [System.Collections.Generic.List[object]]::new()
        Notes = [System.Collections.Generic.List[string]]::new()
        # Wat de pipeline op de bouw-VM heeft gemeten (de samenvatting toont het onder 'Gemeten'), en de laatste regels van de uitvoer
        # van Prepare-Capture.ps1, fase Mark en fase Capture (de samenvatting toont ze ook bij succes).
        Measured = [System.Collections.Generic.List[string]]::new()
        MarkOutput = [System.Collections.Generic.List[string]]::new()
        CaptureOutput = [System.Collections.Generic.List[string]]::new()
        Warnings = [System.Collections.Generic.List[string]]::new()
        SeenVmWarnings = [System.Collections.Generic.HashSet[string]]::new()
    }
}

# Het aantal minuten dat een stap hoogstens krijgt: de eigen grens van de stap, wat er over is van de bouwtijd en wat er over is van
# de bouwstap van de workflow. Is er minder dan een minuut over, dan begint de stap niet.
function Get-VmStepTimeoutMinutes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [int] $MaxMinutes,

        [Parameter(Mandatory)]
        [string] $What
    )

    $limit = [math]::Min([double] $MaxMinutes, ($Session.BuildDeadlineUtc - (& $Session.Clock)).TotalMinutes)
    $run = Get-RunRemainingMinutes -Clock $Session.Clock
    if ($null -ne $run) {
        $limit = [math]::Min($limit, $run)
    }
    if ($limit -lt 1) {
        throw "Er is geen tijd meer voor $What. De bouwtijd is $($Session.BuildTimeoutMinutes) minuten, gerekend vanaf het maken van de bouw-VM, en de run eindigt vóór het einde van de bouwstap van de workflow."
    }
    return [int] [math]::Floor($limit)
}

# De laatste regels van wat een script op de VM schreef, voor het log bij een mislukte stap. De scripts zijn van ons en schrijven geen
# geheimen; ConvertTo-SafeText haalt ID's en het wachtwoord van de VM er toch uit. Tekens buiten gewone ASCII worden een vraagteken.
function Get-VmOutputTail {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $MaxLines = 12,

        [int] $MaxLineLength = 220
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in ($Text -split "\r?\n")) {
        $line = [regex]::Replace($raw, '[^\x20-\x7E]', '?').Trim()
        if ($line.Length -gt 0) {
            if ($line.Length -gt $MaxLineLength) {
                $line = $line.Substring(0, $MaxLineLength) + ' ...'
            }
            $lines.Add((ConvertTo-SafeText -Text $line))
        }
    }
    return @($lines | Select-Object -Last $MaxLines)
}

# De laatste regels van de uitvoer van Prepare-Capture.ps1 voor de samenvatting (de fase Mark en de fase Capture), ook als de stap slaagt: de
# eerste echte sysprep willen we lezen. Zonder de resultaatregels van het omhulsel (RISE-BOOT, RISE-STEP en EXIT=), want die staan er niet voor
# het script zelf; met de foutuitvoer erachter. Alleen ASCII, ingekort en zonder ID's (Get-VmOutputTail).
function Get-VmCaptureOutputLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [AllowNull()]
        [string] $ErrorText,

        [int] $MaxLines = 25,

        [int] $MaxLineLength = 220
    )

    $kept = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in ([string] $Output -split "\r?\n")) {
        if ($raw.Trim() -cmatch '^(RISE-BOOT |RISE-STEP |EXIT=-?[0-9]+$)') {
            continue
        }
        $kept.Add($raw)
    }
    foreach ($raw in ([string] $ErrorText -split "\r?\n")) {
        $kept.Add($raw)
    }
    return @(Get-VmOutputTail -Text ($kept -join "`n") -MaxLines $MaxLines -MaxLineLength $MaxLineLength)
}

# De reden die Prepare-Capture.ps1 (fase Capture, ook als proef van het sysprep-lab) bij een mislukking meldt:
# RISE-CAPTURE {"ok":false,"reason":"<code>"}, bijvoorbeeld sysprep-timeout of sysprep-failed. Alleen een code van kleine letters, cijfers en
# streepjes telt; anders is het resultaat leeg.
function Get-VmCaptureReason {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    $report = Get-VmSentinel -Output $Output -Name 'CAPTURE'
    if ($null -eq $report) {
        return ''
    }
    $reason = [string] (Get-OptionalProperty -InputObject $report -Name 'reason' -Default '')
    if ($reason -cmatch '^[a-z0-9][a-z0-9-]{0,59}$') {
        return $reason
    }
    return ''
}

# De maximale stapduur van de fase Capture van Prepare-Capture.ps1 (en van de stappen van die fase): VmCaptureStepMinutes, of bij een
# wachttijd voor sysprep in de configuratie die wachttijd plus VmCaptureOverheadMinutes als dat meer is. Zo ligt de stapduur altijd boven wat
# het script zelf aan wachten en opruimen nodig heeft.
function Get-VmCaptureStepMinutes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $timeout = [int] $Session.SysprepTimeoutMinutes
    if ($timeout -le 0) {
        return [int] $script:VmCaptureStepMinutes
    }
    return [int] [math]::Max([double] $script:VmCaptureStepMinutes, [double] ($timeout + $script:VmCaptureOverheadMinutes))
}

# De regels die een script van ons als WAARSCHUWING meldt (de regel begint met WAARSCHUWING, zoals Update-Windows.ps1 en
# Prepare-Capture.ps1 dat doen). Zo'n regel is geen fout: het oordeel over een stap blijft de afsluitcode, EXIT= en de resultaatregel
# (RISE-WU, RISE-CAPTURE). De regel gaat alleen naar het log en de samenvatting, zonder ID's, alleen ASCII en ingekort. Een Run Command
# geeft hoogstens de laatste 4 KB uitvoer terug; een waarschuwing die daarvoor stond, ontbreekt.
function Get-VmWarningLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [int] $MaxLines = 5,

        [int] $MaxLineLength = 240
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @()
    }
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in ($Text -split "\r?\n")) {
        $line = [regex]::Replace($raw, '[^\x20-\x7E]', '?').Trim()
        if ($line -cnotmatch '^WAARSCHUWING:? ?(?<rest>.*)$') {
            continue
        }
        $rest = $Matches['rest'].Trim()
        if ($rest.Length -gt $MaxLineLength) {
            $rest = $rest.Substring(0, $MaxLineLength) + ' ...'
        }
        $rest = (ConvertTo-SafeText -Text $rest)
        if ($rest -ne '' -and -not $found.Contains($rest)) {
            $found.Add($rest)
        }
    }
    return @($found | Select-Object -First $MaxLines)
}

# --- Mislukte stappen en de diagnosemodus ---

# Een stap die klaar is en een afsluitcode anders dan 0 gaf, is een stapfout. Ook een stap die klaar is maar waarvan de uitvoer niet met
# EXIT= eindigt (Reason 'uitvoer onvolledig', alleen in de diagnosemodus) is er een. Alleen daarmee gaat de diagnosemodus
# (buildVm.continueAfterStepFailure) door met de volgende stap: een fout van de omgeving (een tijdslimiet, een onderbroken of herstarte
# VM, een Run Command die niet start, een verkeerd beveiligingstype) breekt altijd af. De uitzondering draagt de gegevens van de stap in
# Data, als tekst (alleen eenvoudige typen).
function New-VmStepFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Message,

        [Parameter(Mandatory)]
        [string] $Label,

        [AllowNull()]
        [object] $ExitCode,

        [AllowEmptyCollection()]
        [string[]] $Tail = @(),

        [string] $Reason = ''
    )

    $exception = [System.Exception]::new($Message)
    $exception.Data['RiseStepFailure.Label'] = $Label
    $exception.Data['RiseStepFailure.ExitCode'] = $(if ($null -eq $ExitCode) { '' } else { [string] $ExitCode })
    $exception.Data['RiseStepFailure.Tail'] = (@($Tail) -join "`n")
    $exception.Data['RiseStepFailure.Reason'] = $Reason
    return $exception
}

# De gegevens van een stapfout uit een fout die is opgevangen, of $null als het geen stapfout is (dan is het een fout van de omgeving).
function Get-VmStepFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $ErrorRecord
    )

    $exception = $ErrorRecord.Exception
    if ($null -eq $exception -or -not $exception.Data.Contains('RiseStepFailure.Label')) {
        return $null
    }
    return [pscustomobject]@{
        Label = [string] $exception.Data['RiseStepFailure.Label']
        ExitCode = [string] $exception.Data['RiseStepFailure.ExitCode']
        Tail = @(([string] $exception.Data['RiseStepFailure.Tail']) -split "`n" | Where-Object { $_ })
        Reason = [string] $exception.Data['RiseStepFailure.Reason']
    }
}

# --- Het script van een Run Command ---

# Elk script op de bouw-VM is een omhulsel rond de regels van een stap. De regels gaan naar een tijdelijk bestand en draaien daar met &,
# zodat een exit in de stap alleen de stap beëindigt. Het omhulsel legt de boottijd bij het begin en het einde vast en schrijft aan het
# eind de resultaatregels: RISE-BOOT, RISE-STEP en als laatste regel EXIT=<code>. Een fout (throw) in de stap telt als afsluitcode 1. Het
# script gebruikt alleen ASCII. Een regel van de stap mag niet met '@ beginnen: dat sluit de here-string.
#
# Alle uitvoer van de stap gaat als gewone tekstregels door Write-RiseText. Reden: in de eerste echte run verdwenen bij de stap shell de
# tabel en de regels RISE-BOOT, RISE-STEP en EXIT=; die stap gaf een object terug (Build-Shell.ps1: een pscustomobject). Lokaal gemeten in
# Windows PowerShell 5.1: een object op de pijplijn laat de uitvoer vasthouden voor de opmaak van een tabel. Wat vastzit, wordt pas
# weggeschreven als er meer dan ongeveer 300 milliseconden zijn verstreken of de pijplijn eindigt; stopt het script eerder met exit, dan
# verdwijnen de tabel en alle regels erna. De opdrachten van het omhulsel na de stap (Remove-Item, Get-CimInstance) halen die 300
# milliseconden lokaal meestal, zodat het daar niet misgaat; dat ze op de VM sneller waren, is afgeleid en niet op de VM gemeten.
# Daarom wordt elk object apart naar tekst gemaakt (Out-String met een vaste breedte, dus zonder de host te vragen) voordat het de
# pijplijn van het hele script bereikt; een tekst blijft zoals ze is. Er komen geen lege regels, geen tekens buiten ASCII en geen
# staartspaties in de uitvoer (een lege regel is ook de eerste regel van elke tabel).
function ConvertTo-VmRunScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Label,

        [AllowEmptyCollection()]
        [string[]] $Line = @()
    )

    if ($Label -notmatch '^[A-Za-z0-9][A-Za-z0-9 ,._-]{0,79}$') {
        throw "Het label van een stap bevat tekens die het omhulsel niet doorgeeft: $Label"
    }
    foreach ($text in $Line) {
        if ($text -match '^''@') {
            throw 'Een regel van een stap mag niet met ''@ beginnen: dat sluit de here-string van het omhulsel.'
        }
    }
    $boot = '[string] (Get-CimInstance -ClassName Win32_OperatingSystem).LastBootUpTime.ToUniversalTime().Ticks'
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('try { Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction Stop } catch { }')
    $lines.Add('$global:LASTEXITCODE = 0')
    $lines.Add('function Write-RiseText {')
    $lines.Add('    process {')
    $lines.Add('        if ($null -eq $_) { return }')
    $lines.Add('        $text = if ($_ -is [string]) { $_ } else { Out-String -InputObject $_ -Width 200 }')
    $lines.Add('        foreach ($line in ($text -split ''\r?\n'')) {')
    $lines.Add('            $clean = ($line -replace ''[^\x20-\x7E]'', ''?'').TrimEnd()')
    $lines.Add('            if ($clean.Length -gt 0) { Write-Output $clean }')
    $lines.Add('        }')
    $lines.Add('    }')
    $lines.Add('}')
    $lines.Add('$bootStart = ''''')
    $lines.Add("try { `$bootStart = $boot } catch { `$bootStart = '' }")
    $lines.Add('$file = Join-Path ([IO.Path]::GetTempPath()) ''rise-run.ps1''')
    $lines.Add('$body = @''')
    foreach ($text in $Line) { $lines.Add($text) }
    $lines.Add('''@')
    $lines.Add('[IO.File]::WriteAllText($file, $body, (New-Object System.Text.UTF8Encoding($false)))')
    $lines.Add('$code = 0')
    $lines.Add('try {')
    $lines.Add('    & $file | Write-RiseText')
    $lines.Add('    $code = [int] $LASTEXITCODE')
    $lines.Add('}')
    $lines.Add('catch {')
    $lines.Add('    $text = ([string] $_.Exception.Message) -replace ''\s+'', '' ''')
    $lines.Add('    if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }')
    $lines.Add('    Write-Output (''FOUT: '' + $text)')
    # De plek van de fout: bestand (zonder map), regelnummer en de regel zelf, en de eerste drie regels van de aanroepstapel. Elke
    # regel is ASCII en hoogstens 190 tekens, zodat Get-VmOutputTail ze heel laat zien.
    $lines.Add('    try {')
    $lines.Add('        $info = $_.InvocationInfo')
    $lines.Add('        $place = ''''')
    $lines.Add('        if ($null -ne $info) {')
    $lines.Add('            $leaf = [IO.Path]::GetFileName([string] $info.ScriptName)')
    $lines.Add('            if (-not $leaf) { $leaf = ''inline'' }')
    $lines.Add('            $place = $leaf + '':'' + [string] $info.ScriptLineNumber + '' '' + [string] $info.Line')
    $lines.Add('        }')
    $lines.Add('        $stack = (([string] $_.ScriptStackTrace) -split ''\r?\n'' | Select-Object -First 3) -join '' < ''')
    $lines.Add('        $stack = $stack -replace ''[A-Za-z]:\\(?:[^\\:]+\\)*'', ''''')
    $lines.Add('        foreach ($pair in @(@(''PLEK'', $place), @(''STAPEL'', $stack))) {')
    $lines.Add('            $value = ([string] $pair[1]) -replace ''\s+'', '' '' -replace ''[^\x20-\x7E]'', ''?''')
    $lines.Add('            if ($value.Length -gt 190) { $value = $value.Substring(0, 190) }')
    $lines.Add('            Write-Output ($pair[0] + '': '' + $value.Trim())')
    $lines.Add('        }')
    $lines.Add('    }')
    $lines.Add('    catch { }')
    $lines.Add('    $code = 1')
    $lines.Add('}')
    $lines.Add('finally {')
    $lines.Add('    Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue')
    $lines.Add('}')
    $lines.Add('$bootEnd = ''''')
    $lines.Add("try { `$bootEnd = $boot } catch { `$bootEnd = '' }")
    $lines.Add('Write-Output (''RISE-BOOT {"start":"'' + $bootStart + ''","end":"'' + $bootEnd + ''"}'')')
    $lines.Add("Write-Output ('RISE-STEP {""name"":""$Label"",""exit"":' + `$code + '}')")
    $lines.Add('Write-Output (''EXIT='' + $code)')
    $lines.Add('exit $code')
    return ($lines -join "`n") + "`n"
}

# Leest een regel RISE-<naam> {json} uit de uitvoer van een script: de laatste regel met dat voorvoegsel.
function Get-VmSentinel {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Z]+$')]
        [string] $Name
    )

    $found = $null
    foreach ($line in ([string] $Output -split "\r?\n")) {
        $match = [regex]::Match($line.Trim(), "^RISE-$Name (?<json>\{.*\})$")
        if ($match.Success) {
            $found = $match.Groups['json'].Value
        }
    }
    if ($null -eq $found) {
        return $null
    }
    try {
        return ($found | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

# Of de uitvoer van Prepare-Capture.ps1 -Phase Mark de resultaatregel RISE-MARK {"ok":true,"marked":true} heeft: het enige bewijs dat de
# markering van de bouw-VM is geschreven. Een plan (zonder -Apply) meldt RISE-MARK met "plan":true en zonder marked: dat telt niet.
function Test-VmMarkReport {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    $report = Get-VmSentinel -Output $Output -Name 'MARK'
    if ($null -eq $report) {
        return $false
    }
    return ((Get-OptionalProperty -InputObject $report -Name 'ok') -eq $true -and (Get-OptionalProperty -InputObject $report -Name 'marked') -eq $true)
}

# De reden die Prepare-Capture.ps1 -Phase Mark bij een mislukking meldt: RISE-MARK {"ok":false,"reason":"<code>"}. Alleen een code van kleine
# letters, cijfers en streepjes telt (de reden komt in de melding en de samenvatting); anders is het resultaat leeg.
function Get-VmMarkReason {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    $report = Get-VmSentinel -Output $Output -Name 'MARK'
    if ($null -eq $report) {
        return ''
    }
    $reason = [string] (Get-OptionalProperty -InputObject $report -Name 'reason' -Default '')
    if ($reason -cmatch '^[a-z0-9][a-z0-9-]{0,59}$') {
        return $reason
    }
    return ''
}

function ConvertFrom-VmRunCommandAnswer {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    $document = $null
    try {
        $document = ConvertFrom-AzJson -Raw $Raw
    }
    catch {
        $document = $null
    }
    $view = Get-AzObjectValue -InputObject $document -Name 'instanceView'
    $state = [string] (Get-AzObjectValue -InputObject $view -Name 'executionState')
    $provisioning = [string] (Get-AzObjectValue -InputObject $document -Name 'provisioningState')
    $exit = Get-AzObjectValue -InputObject $view -Name 'exitCode'
    $exitCode = $null
    if ($null -ne $exit -and "$exit" -match '^-?[0-9]+$') {
        $exitCode = [int64] "$exit"
    }
    if ($state -eq '') {
        $state = if ($provisioning -eq 'Failed') { 'ProvisioningFailed' } else { 'Pending' }
    }
    return [pscustomobject]@{
        State = $state
        Provisioning = $provisioning
        ExitCode = $exitCode
        Output = [string] (Get-AzObjectValue -InputObject $view -Name 'output')
        Error = [string] (Get-AzObjectValue -InputObject $view -Name 'error')
    }
}

# Eén script uitvoeren op de bouw-VM met een managed Run Command: maken (asynchroon, zonder te wachten), de instance view lezen tot er een
# eindstaat is, en de Run Command weer verwijderen (dat stopt ook een script dat nog loopt). De scripttekst gaat via een bestand in de
# werkmap (--script @bestand), zodat er geen aanhalingstekens van de shell in de weg zitten. Het script staat nooit in een URL of een blob.
# Het resultaat heeft de staat, de afsluitcode, de laatste 4 KB uitvoer en foutuitvoer, en wat uit die uitvoer te lezen is: de EXIT-regel
# en de boottijd bij het begin en het einde van het script.
function Invoke-VmRunCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $ScriptText,

        [Parameter(Mandatory)]
        [int] $TimeoutMinutes,

        [Parameter(Mandatory)]
        [string] $Label,

        [int] $PollSeconds = $script:VmRunCommandPollSeconds
    )

    if ($ScriptText -match '[^\x00-\x7F]') {
        throw "Het script voor $Label bevat tekens buiten ASCII. Een script voor de VM bevat alleen ASCII."
    }
    if ($ScriptText.Length -gt $script:VmScriptMaxChars) {
        throw "Het script voor $Label is $($ScriptText.Length) tekens, meer dan de eigen grens van $($script:VmScriptMaxChars) tekens voor een Run Command."
    }
    if ($ScriptText.Length -gt $Session.LargestScript) {
        $Session.LargestScript = $ScriptText.Length
    }
    $Session.Counter++
    $name = '{0}{1:D3}' -f $script:VmRunCommandNamePrefix, $Session.Counter
    $folder = Join-Path $Session.WorkDirectory 'vmbuild'
    New-Item -ItemType Directory -Force -Path $folder | Out-Null
    $file = Join-Path $folder "$name.ps1"
    [IO.File]::WriteAllText($file, $ScriptText, [Text.UTF8Encoding]::new($false))

    $started = & $Session.Clock
    $created = $false
    $result = [ordered]@{
        Label = $Label; Name = $name; State = 'Unknown'; ExitCode = $null; Output = ''; Error = ''; PollTimedOut = $false
        ExitLine = $null; BootStart = ''; BootEnd = ''; Seconds = 0
    }
    try {
        $create = Invoke-AzSafe -Arguments @(
            'vm', 'run-command', 'create', '--resource-group', $Session.ResourceGroup, '--vm-name', $Session.VmName,
            '--name', $name, '--location', $Session.Location, '--script', "@$file",
            '--timeout-in-seconds', ([string] ($TimeoutMinutes * 60)), '--async-execution', 'true', '--no-wait', '--output', 'none') `
            -AllowFailure -Quiet -Description "Run Command $name starten"
        if (-not $create.Success) {
            throw "Run Command voor $Label kon niet starten: $($create.SafeError)"
        }
        $created = $true

        $failures = @{ Misses = 0 }
        $probe = {
            param($Where, $CommandName, $Failures)
            $answer = Invoke-AzSafe -Arguments @(
                'vm', 'run-command', 'show', '--resource-group', $Where.ResourceGroup, '--vm-name', $Where.VmName,
                '--name', $CommandName, '--instance-view', '--output', 'json') `
                -AllowFailure -Quiet -Description 'Run Command lezen'
            if (-not $answer.Success) {
                $Failures.Misses++
                if ($Failures.Misses -ge $script:VmRunCommandMaxReadFailures) {
                    throw "De staat van Run Command $CommandName was $($Failures.Misses) keer achter elkaar niet te lezen: $($answer.SafeError)"
                }
                return [pscustomobject]@{ Done = $false; Value = $null }
            }
            $Failures.Misses = 0
            $view = ConvertFrom-VmRunCommandAnswer -Raw $answer.Raw
            [pscustomobject]@{ Done = ($script:VmTerminalRunCommandStates -contains $view.State -or $view.State -eq 'ProvisioningFailed'); Value = $view }
        }
        $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($Session, $name, $failures) `
            -TimeoutSeconds (($TimeoutMinutes + $script:VmRunCommandGraceMinutes) * 60) -IntervalSeconds $PollSeconds `
            -Sleep $Session.Sleep -Clock $Session.Clock
        $view = $wait.Value
        if ($wait.TimedOut) {
            $result.PollTimedOut = $true
        }
        if ($null -ne $view) {
            $result.State = $view.State
            $result.ExitCode = $view.ExitCode
            $result.Output = $view.Output
            $result.Error = $view.Error
        }
        $last = @(([string] $result.Output -split "\r?\n") | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -Last 1
        if ($last -match '^EXIT=(?<code>-?[0-9]+)$') {
            $result.ExitLine = [int64] $Matches['code']
        }
        $boot = Get-VmSentinel -Output $result.Output -Name 'BOOT'
        if ($null -ne $boot) {
            $result.BootStart = [string] (Get-OptionalProperty -InputObject $boot -Name 'start' -Default '')
            $result.BootEnd = [string] (Get-OptionalProperty -InputObject $boot -Name 'end' -Default '')
        }
    }
    finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
        if ($created) {
            $removal = Invoke-AzSafe -Arguments @(
                'vm', 'run-command', 'delete', '--resource-group', $Session.ResourceGroup, '--vm-name', $Session.VmName,
                '--name', $name, '--yes', '--no-wait', '--output', 'none') `
                -AllowFailure -Quiet -Description "Run Command $name verwijderen"
            if (-not $removal.Success) {
                $Session.Warnings.Add("Run Command $name is niet verwijderd; er bestaan hoogstens 25 per VM.")
            }
        }
        $result.Seconds = [int] ((& $Session.Clock) - $started).TotalSeconds
    }
    return [pscustomobject]$result
}

# Een script uitvoeren en bij een fout stoppen, met de laatste regels van de VM in het log. Een stap slaagt alleen als de Run Command de
# staat Succeeded en afsluitcode 0 heeft EN de uitvoer eindigt met EXIT=0. Ontbreekt die laatste regel, dan is het script onderbroken
# (bijvoorbeeld door een herstart van de VM). De boottijd van het script moet bij het begin en het einde gelijk zijn en gelijk aan de
# boottijd die de pipeline kent: anders is de VM herstart zonder dat de pipeline dat deed.
function Invoke-VmScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Label,

        [AllowEmptyCollection()]
        [string[]] $Line = @(),

        [Parameter(Mandatory)]
        [int] $MaxMinutes,

        # none: de boottijd wordt alleen gelezen (de boottijd-opdracht zelf en de controle na een herstart).
        [ValidateSet('strict', 'none')]
        [string] $BootCheck = 'strict'
    )

    $timeout = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $MaxMinutes -What $Label
    $result = Invoke-VmRunCommand -Session $Session -ScriptText (ConvertTo-VmRunScript -Label $Label -Line $Line) -TimeoutMinutes $timeout -Label $Label
    # De volledige uitvoer van deze Run Command, voor de stappen van het sysprep-lab (ook als de stap hieronder mislukt).
    $Session.LastRun = $result
    # De laatste regels van Prepare-Capture.ps1 (de fase Mark en de fase Capture) gaan in de samenvatting, ook bij succes en ook als de stap
    # mislukt.
    $markLabel = ($Label -in $script:VmMarkLabels)
    if ($markLabel -or $Label -in 'prepare-capture', 'diagnose-prepare-capture') {
        # Geen toewijzing van een if-expressie: die zou de lijst uitpakken (een lege lijst wordt dan $null).
        if ($markLabel) { $outputList = $Session.MarkOutput } else { $outputList = $Session.CaptureOutput }
        $outputList.Clear()
        foreach ($captureLine in @(Get-VmCaptureOutputLine -Output $result.Output -ErrorText $result.Error)) {
            $outputList.Add($captureLine)
        }
    }
    $problem = ''
    $stepFailure = $false
    $failureCode = $result.ExitLine
    $failureReason = ''
    # De exitCode van de Run Command zelf (de afsluitcode van het hele script), naast de regel EXIT= uit de uitvoer.
    $runExit = if ($null -eq $result.ExitCode) { 'onbekend' } else { [string] $result.ExitCode }
    if ($result.PollTimedOut) {
        $problem = "zonder eindstaat na $timeout minuten (de Run Command is verwijderd)"
    }
    elseif ($null -eq $result.ExitLine) {
        $problem = "onderbroken: de uitvoer eindigt niet met EXIT=<code> (staat $($result.State), exitCode $runExit van de Run Command); de VM is mogelijk herstart tijdens de stap"
        # Alleen in de diagnosemodus: een Run Command die klaar is (Succeeded of Failed) maar waarvan de uitvoer niet met EXIT= eindigt, telt
        # als stapfout met de reden 'uitvoer onvolledig', tenzij de boottijd veranderd is. Dan is de VM herstart en blijft het een fout
        # van de omgeving, net als een Run Command die geen eindstaat bereikte of werd geannuleerd.
        if ($Session.Diagnose -and $BootCheck -eq 'strict' -and $result.State -in 'Succeeded', 'Failed' -and (Test-VmBootUnchanged -Session $Session)) {
            $problem = "uitvoer onvolledig: de uitvoer eindigt niet met EXIT=<code> (staat $($result.State), exitCode $runExit van de Run Command); de VM is niet herstart (de boottijd is gelijk)"
            $stepFailure = $true
            $failureCode = $result.ExitCode
            $failureReason = 'uitvoer onvolledig'
        }
    }
    elseif ($BootCheck -eq 'strict' -and $result.BootStart -ne '' -and $result.BootEnd -ne '' -and $result.BootStart -ne $result.BootEnd) {
        $problem = 'de VM is tijdens de stap herstart (de boottijd bij het begin en het einde van het script verschilt)'
    }
    elseif ($BootCheck -eq 'strict' -and $Session.BootTime -ne '' -and $result.BootStart -ne '' -and $result.BootStart -ne $Session.BootTime) {
        $problem = 'de VM is herstart zonder dat de pipeline dat deed (de boottijd is veranderd sinds de vorige stap)'
    }
    elseif ($result.State -ne 'Succeeded' -or $null -eq $result.ExitCode -or $result.ExitCode -ne 0 -or $result.ExitLine -ne 0) {
        $problem = "staat $($result.State), afsluitcode $(if ($null -eq $result.ExitCode) { 'onbekend' } else { $result.ExitCode }), EXIT=$($result.ExitLine)"
        # Alleen een stap die klaar is en een afsluitcode gaf, is een stapfout (zie New-VmStepFailure). Een Run Command die op zijn
        # eigen tijdslimiet stuitte of werd geannuleerd, en het lezen van de boottijd, zijn fouten van de omgeving.
        $stepFailure = ($BootCheck -eq 'strict' -and $result.State -in 'Succeeded', 'Failed')
    }
    # De fase Mark van Prepare-Capture.ps1 meldt zelf of de markering is geschreven: RISE-MARK {"ok":true,"marked":true}. Een stap met
    # afsluitcode 0 zonder die regel is een stapfout (Reason 'RISE-MARK niet ok'): zonder markering doet de taak RISE First Boot bij de herstart
    # een eerste start op de bouw-VM. Bij een afsluitcode anders dan 0 komt de reden uit RISE-MARK {"ok":false,"reason":"<code>"} in de melding.
    if ($markLabel) {
        $markReason = Get-VmMarkReason -Output $result.Output
        if ($problem -eq '') {
            if (-not (Test-VmMarkReport -Output $result.Output)) {
                $problem = 'Prepare-Capture.ps1 (fase Mark) meldde niet RISE-MARK met ok true en marked true: de markering van de bouw-VM is niet geschreven'
                $stepFailure = $true
                $failureReason = 'RISE-MARK niet ok'
            }
        }
        elseif ($stepFailure -and $markReason -ne '') {
            $problem += "; Prepare-Capture.ps1 (fase Mark) meldt de reden $markReason"
            $failureReason = "RISE-MARK: $markReason"
        }
    }
    # De fase Capture van Prepare-Capture.ps1 (de gewone stap, als diagnose en als proef van het sysprep-lab) meldt bij een mislukking de reden:
    # RISE-CAPTURE {"ok":false,"reason":"<code>"}, bijvoorbeeld sysprep-timeout of sysprep-failed. Die reden komt in de melding en als Reason bij
    # de stap (Invoke-VmGuardedStep), zodat de pipeline weet waarom sysprep mislukte (Get-VmSysprepFailure).
    if ($stepFailure -and $failureReason -eq '' -and ($Label -in 'prepare-capture', 'diagnose-prepare-capture' -or $Label.StartsWith('sysprep-lab-', [StringComparison]::Ordinal))) {
        $captureReason = Get-VmCaptureReason -Output $result.Output
        if ($captureReason -ne '') {
            $problem += "; Prepare-Capture.ps1 (fase Capture) meldt de reden $captureReason"
            $failureReason = "RISE-CAPTURE: $captureReason"
        }
    }
    if ($problem -ne '') {
        $tail = @(Get-VmOutputTail -Text ($result.Output + "`n" + $result.Error))
        foreach ($line in $tail) {
            Write-Host "  vm: $line"
        }
        $message = "Stap $Label is mislukt: $problem. De laatste regels van de VM staan in het log."
        if ($stepFailure) {
            throw (New-VmStepFailure -Message $message -Label $Label -ExitCode $failureCode -Tail $tail -Reason $failureReason)
        }
        throw $message
    }
    if ($Session.BootTime -eq '' -and $result.BootStart -ne '') {
        $Session.BootTime = $result.BootStart
    }
    # Een WAARSCHUWING van het script is geen fout (zie Get-VmWarningLine): ze komt in het log en in de samenvatting.
    foreach ($warning in @(Get-VmWarningLine -Text $result.Output)) {
        if ($Session.SeenVmWarnings.Add($warning)) {
            Write-SafeLine "  vm: WAARSCHUWING: $warning"
            $Session.Warnings.Add("Stap ${Label}: $warning")
        }
    }
    return $result
}

# De boottijd van de VM, gelezen met een Run Command zonder eigen werk.
function Get-VmBootTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $answer = Invoke-VmScript -Session $Session -Label 'boottijd' -Line @('# boottijd lezen') -MaxMinutes $script:VmBootProbeMinutes -BootCheck none
    if ([string]::IsNullOrEmpty($answer.BootStart)) {
        throw 'De boottijd van de bouw-VM is niet te lezen: het script meldde geen RISE-BOOT.'
    }
    return $answer.BootStart
}

# Of de boottijd van de VM nog die is die de pipeline kent. Alleen voor de diagnosemodus, na een Run Command waarvan de uitvoer niet met
# EXIT= eindigde: is de VM niet herstart, dan is de stap zelf klaar en de uitvoer onvolledig. Is hij herstart, of is de boottijd niet te
# lezen (de agent is er na een herstart nog niet), dan is het een fout van de omgeving.
function Test-VmBootUnchanged {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if ($Session.BootTime -eq '') {
        return $false
    }
    try {
        return ((Get-VmBootTime -Session $Session) -eq $Session.BootTime)
    }
    catch {
        return $false
    }
}

# Herstart de VM tussen twee Run Commands en wacht op een agent die Ready is EN op een veranderde boottijd. Valt het lezen van de
# boottijd uit (de agent of de Run Command-extensie komt nog op), dan probeert de pipeline het opnieuw tot de tijd op is.
function Invoke-VmRestart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if ($Session.BootTime -eq '') {
        $Session.BootTime = Get-VmBootTime -Session $Session
    }
    $before = $Session.BootTime
    [void] (Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes 1 -What 'de herstart van de bouw-VM')
    $restart = Restart-AzTestVm -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName
    if (-not $restart.Success) {
        throw "De bouw-VM herstarten is mislukt: $($restart.SafeError)"
    }
    $limit = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:VmRestartWaitMinutes -What 'wachten op de herstart van de bouw-VM'
    $deadline = (& $Session.Clock).AddMinutes($limit)
    $last = 'nog niet gelezen'
    while ($true) {
        $remaining = ($deadline - (& $Session.Clock)).TotalMinutes
        if ($remaining -lt 1) {
            throw "De bouw-VM was na de herstart en $limit minuten niet klaar met een veranderde boottijd en een agent die Ready is ($last)."
        }
        $agent = Wait-AzVmAgentReady -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -TimeoutMinutes ([int] [math]::Floor($remaining)) `
            -Sleep $Session.Sleep -Clock $Session.Clock
        if (-not $agent.Ready) {
            throw "De VM-agent van de bouw-VM was na de herstart niet Ready (laatste status: $($agent.Status))."
        }
        try {
            $after = Get-VmBootTime -Session $Session
            if ($after -ne $before) {
                $Session.BootTime = $after
                return
            }
            $last = 'de boottijd is niet veranderd'
        }
        catch {
            $last = Get-ShortText -Text $_.Exception.Message -MaxLength 200
        }
        & $Session.Sleep 30
    }
}

# --- De regels van de stappen ---

function ConvertTo-VmDownloadLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $SourceUri,

        [Parameter(Mandatory)]
        [string] $Sha256,

        [Parameter(Mandatory)]
        [string] $Destination
    )

    if ($Sha256 -notmatch '^[0-9a-f]{64}$') {
        throw 'De controlesom van een bestand voor de VM bestaat uit 64 kleine hexadecimale tekens.'
    }
    if ($SourceUri -notmatch '^https://raw\.githubusercontent\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/[0-9a-f]{40}/[A-Za-z0-9._/-]+$') {
        throw 'Een bestand voor de VM komt alleen van raw.githubusercontent.com, op een volledige commit-SHA.'
    }
    return @(
        '$ErrorActionPreference = ''Stop''',
        '[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12',
        "`$uri = $(ConvertTo-PowerShellLiteral -Text $SourceUri)",
        "`$dest = $(ConvertTo-PowerShellLiteral -Text $Destination)",
        "`$expected = $(ConvertTo-PowerShellLiteral -Text $Sha256)",
        '$ok = $false',
        'for ($attempt = 1; $attempt -le 3 -and -not $ok; $attempt++) {',
        '    try {',
        '        Invoke-WebRequest -UseBasicParsing -Uri $uri -OutFile $dest',
        '        $actual = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash.ToLowerInvariant()',
        '        if ($actual -eq $expected) {',
        '            $ok = $true',
        '        }',
        '        else {',
        '            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue',
        '            Write-Output ''FOUT: de SHA-256 van het gedownloade bestand klopt niet.''',
        '            break',
        '        }',
        '    }',
        '    catch {',
        '        Write-Output (''WAARSCHUWING: de download is mislukt, poging '' + $attempt + ''.'')',
        '        Start-Sleep -Seconds 10',
        '    }',
        '}',
        'if (-not $ok) {',
        '    Write-Output ''FOUT: het bestand is niet gedownload.''',
        '    exit 1',
        '}')
}

# Eén pass van Windows Update: het script ophalen (met controlesom), draaien en weer verwijderen. Elke pass staat op zichzelf, zodat
# een herstart ertussen niets kapot maakt. -AcceptEula hoort erbij: zonder slaat het script een update met een gebruiksrechtovereenkomst
# over en telt die als nog te doen, en dan komt de lus niet tot een pass zonder werk. -AfterRestart: de vorige pass vroeg een herstart en
# die is gedaan (zie Update-Windows.ps1: een herstart die dan blijft staan, blokkeert niet als WUA er zelf vooraf geen vraagt).
function ConvertTo-VmWindowsUpdateLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step,

        [switch] $AfterRestart
    )

    $destination = ConvertTo-PowerShellLiteral -Text ([string] $Step['destination'])
    $patterns = (@($Step['excludeTitles'] | ForEach-Object { ConvertTo-PowerShellLiteral -Text ([string] $_) }) -join ',')
    $limit = [int] $Step['updateLimit']
    $resume = ''
    if ($AfterRestart) { $resume = ' -AfterRestart' }
    return @(ConvertTo-VmDownloadLine -SourceUri ([string] $Step['sourceUri']) -Sha256 ([string] $Step['sha256Checksum']) -Destination ([string] $Step['destination'])) + @(
        '$global:LASTEXITCODE = 0',
        '$code = 0',
        'try {',
        "    & $destination -Apply -ExcludeTitle $patterns -Limit $limit -AcceptEula$resume",
        '    $code = $LASTEXITCODE',
        '}',
        'finally {',
        "    Remove-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue",
        '}',
        'exit $code')
}

# De regels van een pass die niets installeerde: wat hij vond, wat hij wilde installeren en waarom niet (DIAGNOSE, zie Update-Windows.ps1).
# Alleen ASCII en zonder ID's: ze komen in het log en, bij een mislukte stap, in de openbare samenvatting.
$script:VmWindowsUpdateDiagnosisPattern = '^(Gevonden:|Overgeslagen:|TE INSTALLEREN|HERSTART NODIG|Herstart nodig|DIAGNOSE)'

function Get-VmWindowsUpdateDiagnosisLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [int] $MaxLines = 20
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in ([string] $Output -split "\r?\n")) {
        $line = [regex]::Replace($raw, '[^\x20-\x7E]', '?').Trim()
        if ($line -cmatch $script:VmWindowsUpdateDiagnosisPattern) {
            $lines.Add((ConvertTo-SafeText -Text $line))
        }
    }
    return @($lines | Select-Object -Last $MaxLines)
}

# De regels van Update-Windows.ps1 over wat een pas installeerde: GEINSTALLEERD <KB-nummer of -> | <titel> (een regel per update) en GEINSTALLEERD +N meer
# (het script heeft de lijst afgekapt). Een test (Test-BuildVmUpdateWindows.vm.ps1) houdt deze patronen en de uitvoer van het echte script bij elkaar.
$script:VmWindowsUpdateItemPattern = '^GEINSTALLEERD (?<kb>KB[0-9]{4,9}|-) \| (?<title>.+)$'
$script:VmWindowsUpdateMorePattern = '^GEINSTALLEERD \+(?<n>[0-9]{1,4}) meer$'

# De lijst van wat een pas van Windows Update installeerde, uit de uitvoer van de pas: per update het KB-nummer (leeg als WUA er geen kent) en de titel, en More:
# hoeveel updates het script niet in de lijst zette. De titels komen van de VM en gaan naar een openbare samenvatting: alleen ASCII, zonder ID's, zonder de tekens
# < > en ` die de opmaak verstoren, en ingekort. Een Run Command geeft hoogstens de laatste 4 KB uitvoer terug (Learn): een regel die daarvoor stond, ontbreekt;
# de aanroeper vergelijkt het aantal regels met installed uit RISE-WU.
function Get-VmWindowsUpdateItem {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [int] $MaxItems = 30,

        [int] $MaxTitleLength = 90
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $more = 0
    foreach ($raw in ([string] $Output -split "\r?\n")) {
        $line = [regex]::Replace($raw, '[^\x20-\x7E]', '?').Trim()
        $match = [regex]::Match($line, $script:VmWindowsUpdateItemPattern)
        if ($match.Success) {
            if ($items.Count -lt $MaxItems) {
                $title = ConvertTo-SafeText -Text ([regex]::Replace($match.Groups['title'].Value.Trim(), '[<>`]', '?'))
                if ($title.Length -gt $MaxTitleLength) {
                    $title = $title.Substring(0, $MaxTitleLength - 3) + '...'
                }
                $kb = $match.Groups['kb'].Value
                $items.Add([pscustomobject]@{ Kb = $(if ($kb -ceq '-') { '' } else { $kb }); Title = $title })
            }
            continue
        }
        $overflow = [regex]::Match($line, $script:VmWindowsUpdateMorePattern)
        if ($overflow.Success) {
            $more = [int] $overflow.Groups['n'].Value
        }
    }
    return [pscustomobject]@{ Items = @($items); More = $more }
}

# Een update uit de lijst als tekst voor het log en de samenvatting: "KB5043080: titel", of "zonder KB: titel" als WUA geen KB-nummer kent.
function Format-VmWindowsUpdateItem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Item
    )

    if ($Item.Kb) {
        return "$($Item.Kb): $($Item.Title)"
    }
    return "zonder KB: $($Item.Title)"
}

# De lijst van wat de passes installeerden, als geneste punten onder de regel 'Windows Update: ...' van de samenvatting: per pass de updates met KB-nummer en
# titel. Een pass die niets installeerde, staat er niet in. De lijst kan onvolledig zijn (zie Get-VmWindowsUpdateItem); dan zegt de kop hoeveel regels er zijn.
function Get-VmWindowsUpdateListLine {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Report = @()
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Report) {
        if ($entry.Installed -le 0) {
            continue
        }
        $count = @($entry.Items).Count
        $listed = $count + [int] $entry.More
        $heading = "  - pass $($entry.Pass): $($entry.Installed) geinstalleerd"
        if ($count -eq 0) {
            $heading += ', zonder lijst: de uitvoer van de pass had geen regels GEINSTALLEERD'
        }
        elseif ($listed -ne $entry.Installed) {
            $heading += ", in de lijst $listed (de uitvoer van een Run Command is begrensd, dus een regel kan ontbreken)"
        }
        $lines.Add($heading)
        foreach ($item in @($entry.Items)) {
            $lines.Add("    - $(Format-VmWindowsUpdateItem -Item $item)")
        }
        if ([int] $entry.More -gt 0) {
            $lines.Add("    - en $($entry.More) meer (niet in de lijst van het script)")
        }
    }
    return @($lines)
}

# Windows Update in passes: een pass zoekt, downloadt en installeert (Update-Windows.ps1) en meldt als laatste regel
# RISE-WU {"installed":N,"failed":M,"remaining":R,"rebootRequired":true|false}. Na een pass die een herstart vraagt, herstart de
# pipeline en volgt een nieuwe pass met -AfterRestart. De stap is pas klaar na een pass die niets installeerde, geen werk overlaat
# (remaining 0) en geen herstart vraagt: een verse zoekactie die niets vond. remaining van een pass die wel iets installeerde is gevonden
# min geinstalleerd, een aftrekking en geen nieuwe zoekactie, dus zo'n pass sluit de lus niet. Vraagt een pass na een herstart nog een
# herstart terwijl er niets te doen is en niets is geinstalleerd, dan stopt de lus met een waarschuwing: nog een keer herstarten haalt dat
# niet weg, en de stap restart-after-updates en Prepare-Capture controleren opnieuw. Van een pass die niets installeerde terwijl er werk of
# een herstart wacht, komen de regels met de redenen in het log en bij een mislukking in de samenvatting. Is de stap na maxPasses passes niet
# klaar, of installeert een pass niets terwijl er nog iets te doen is (en geen herstart), dan mislukt de build.
function Invoke-VmWindowsUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Step
    )

    $maxPasses = [int] $Step['maxPasses']
    $reports = [System.Collections.Generic.List[object]]::new()
    $diagnosis = @()
    $afterRestart = $false
    $pass = 0
    while ($true) {
        $pass++
        if ($pass -gt $maxPasses) {
            $last = $reports[$reports.Count - 1]
            $message = "Windows Update is na $maxPasses passes niet klaar: de laatste pass installeerde nog $($last.Installed) update(s) (nog te doen: $($last.Remaining), herstart nodig: $($last.RebootRequired)) en een pass zonder werk is niet gezien. Verhoog windowsUpdate.maxPasses of onderzoek de update."
            throw (New-VmStepFailure -Message $message -Label 'windows-update' -ExitCode $null -Tail (@(Get-ShortText -Text $message -MaxLength 220) + $diagnosis))
        }
        $answer = Invoke-VmScript -Session $Session -Label "windows-update, pass $pass" -Line @(ConvertTo-VmWindowsUpdateLine -Step $Step -AfterRestart:$afterRestart) -MaxMinutes $script:VmWindowsUpdatePassMinutes
        $report = Get-VmSentinel -Output $answer.Output -Name 'WU'
        if ($null -eq $report -or $null -eq (Get-OptionalProperty -InputObject $report -Name 'remaining') -or
            $null -eq (Get-OptionalProperty -InputObject $report -Name 'installed') -or $null -eq (Get-OptionalProperty -InputObject $report -Name 'rebootRequired')) {
            $tail = @(Get-VmOutputTail -Text $answer.Output)
            foreach ($line in $tail) { Write-Host "  vm: $line" }
            $message = "Windows Update, pass ${pass}: het script meldde geen regel RISE-WU met installed, failed, remaining en rebootRequired."
            throw (New-VmStepFailure -Message $message -Label 'windows-update' -ExitCode $null -Tail $tail)
        }
        $list = Get-VmWindowsUpdateItem -Output $answer.Output
        $entry = [pscustomobject]@{
            Pass = $pass
            Installed = [int] $report.installed
            Failed = [int] (Get-OptionalProperty -InputObject $report -Name 'failed' -Default 0)
            Remaining = [int] $report.remaining
            RebootRequired = ($report.rebootRequired -eq $true)
            Seconds = $answer.Seconds
            Items = @($list.Items)
            More = [int] $list.More
        }
        $reports.Add($entry)
        Write-SafeLine "Windows Update, pass ${pass}: geinstalleerd $($entry.Installed), mislukt $($entry.Failed), nog te doen $($entry.Remaining), herstart nodig $($entry.RebootRequired)."
        foreach ($item in @($entry.Items)) {
            Write-SafeLine "  geinstalleerd: $(Format-VmWindowsUpdateItem -Item $item)"
        }
        if ($entry.More -gt 0) {
            Write-SafeLine "  geinstalleerd: en $($entry.More) meer (niet in de lijst van het script)"
        }
        if ($entry.Failed -gt 0) {
            $Session.Warnings.Add("Windows Update, pass ${pass}: $($entry.Failed) update(s) konden niet worden geinstalleerd.")
        }
        $diagnosis = @()
        if ($entry.Installed -eq 0 -and ($entry.Remaining -gt 0 -or $entry.RebootRequired)) {
            $diagnosis = @(Get-VmWindowsUpdateDiagnosisLine -Output $answer.Output)
            foreach ($line in $diagnosis) {
                Write-SafeLine "  vm: $line"
            }
        }
        if ($entry.RebootRequired) {
            if ($afterRestart -and $entry.Installed -eq 0 -and $entry.Remaining -eq 0) {
                $warning = "Windows Update, pass ${pass}: niets meer te doen, maar na een herstart staat er nog een herstart open; de lus stopt (voor sysprep volgt nog een herstart en een controle)."
                Write-SafeLine "  WAARSCHUWING: $warning"
                $Session.Warnings.Add($warning)
                break
            }
            Invoke-VmRestart -Session $Session
            $afterRestart = $true
            continue
        }
        $afterRestart = $false
        if ($entry.Installed -eq 0 -and $entry.Remaining -eq 0) {
            break
        }
        if ($entry.Installed -eq 0) {
            $message = "Windows Update maakt geen voortgang: pass $pass installeerde niets en er zijn er nog $($entry.Remaining) te doen (mislukt: $($entry.Failed))."
            throw (New-VmStepFailure -Message $message -Label 'windows-update' -ExitCode $null -Tail (@(Get-ShortText -Text $message -MaxLength 220) + $diagnosis))
        }
    }
    # De regel van de samenvatting, met daaronder per pass de lijst van wat er is geinstalleerd (KB-nummer en titel) als geneste punten: de regel is een punt van de lijst
    # in Invoke-ImageBuild.ps1 en de tekst na een regeleinde is er een kind van.
    $note = "Windows Update: $($reports.Count) pass(es); " + ((@($reports | ForEach-Object { "pass $($_.Pass): $($_.Installed) geinstalleerd, $($_.Failed) mislukt" })) -join '; ') + '.'
    $listLines = @(Get-VmWindowsUpdateListLine -Report @($reports))
    if ($listLines.Count -gt 0) {
        $note += "`n" + ($listLines -join "`n")
    }
    $Session.Notes.Add($note)
    return @($reports)
}

# Voert één stap van de lijst van Get-ImageBuildStepList uit. Elke stap komt met zijn duur in de tijdenlijst van de sessie.
function Invoke-VmBuildStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Step,

        [int] $MaxMinutes = 0
    )

    $name = [string] $Step['name']
    $type = [string] $Step['type']
    Write-SafeLine "Stap ${name}: $type."
    return (Invoke-TimedStep -Steps $Session.Timings -Name $name -Clock $Session.Clock -Action {
            switch ($type) {
                'WindowsRestart' {
                    Invoke-VmRestart -Session $Session
                }
                'WindowsUpdate' {
                    [void] (Invoke-VmWindowsUpdate -Session $Session -Step $Step)
                }
                'File' {
                    $max = if ($MaxMinutes -gt 0) { $MaxMinutes } else { $script:VmFileStepMinutes }
                    Invoke-VmScript -Session $Session -Label $name -MaxMinutes $max -Line @(
                        ConvertTo-VmDownloadLine -SourceUri ([string] $Step['sourceUri']) -Sha256 ([string] $Step['sha256Checksum']) -Destination ([string] $Step['destination']))
                }
                'PowerShell' {
                    $max = if ($MaxMinutes -gt 0) { $MaxMinutes } else { $script:VmScriptStepMinutes }
                    Invoke-VmScript -Session $Session -Label $name -MaxMinutes $max -Line @($Step['inline'])
                }
                default {
                    throw "Onbekend soort stap: $type."
                }
            }
        })
}

# Voert een stap uit en legt de uitkomst vast in de sessie (StepResults, voor de samenvatting). Een stap die klaar is en een afsluitcode
# gaf (een stapfout, zie New-VmStepFailure) stopt de build, behalve in de diagnosemodus: dan gaat de build door met de volgende stap en
# geeft deze functie $null terug. -NoContinue stopt altijd. Een stap die na een eerdere fout draaide, is daarvoor gemarkeerd
# (AfterFailure). Elke andere fout is een fout van de omgeving en breekt altijd af. Geeft het resultaat van de stap terug.
function Invoke-VmGuardedStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Step,

        [int] $MaxMinutes = 0,

        [switch] $NoContinue
    )

    $name = [string] $Step['name']
    $afterFailure = (@($Session.StepResults | Where-Object { $_.Outcome -eq 'mislukt' }).Count -gt 0)
    try {
        $answer = Invoke-VmBuildStep -Session $Session -Step $Step -MaxMinutes $MaxMinutes
    }
    catch {
        $failure = Get-VmStepFailure -ErrorRecord $_
        if ($null -eq $failure) {
            throw
        }
        $Session.StepResults.Add([pscustomobject]@{ Name = $name; Outcome = 'mislukt'; ExitCode = $failure.ExitCode; Reason = $failure.Reason; AfterFailure = $afterFailure; Tail = @($failure.Tail) })
        if (-not $Session.Diagnose -or $NoContinue) {
            throw
        }
        $code = if ($failure.ExitCode -ne '') { "afsluitcode $($failure.ExitCode)" } else { 'geen afsluitcode' }
        if ($failure.Reason -ne '') { $code = "$($failure.Reason), exitCode $($failure.ExitCode) van de Run Command" }
        Write-SafeLine "Stap $name is mislukt ($code). Diagnosemodus (buildVm.continueAfterStepFailure): de build gaat door met de volgende stap; er komt geen imageversie en geen test-VM."
        return $null
    }
    $Session.StepResults.Add([pscustomobject]@{ Name = $name; Outcome = 'gelukt'; ExitCode = '0'; Reason = ''; AfterFailure = $afterFailure; Tail = @() })
    if ($name -in 'remove-build-account', 'diagnose-remove-build-account') {
        Add-VmAccountMeasurement -Session $Session -Output $answer.Output
    }
    return $answer
}

# Wat de stap remove-build-account op de bouw-VM vond en deed, uit haar resultaatregel RISE-ACCOUNT, voor het log en voor de samenvatting
# (onder 'Gemeten'). Het ingebouwde beheerdersaccount (RID 500) blijft staan; dat Azure het bij elke nieuwe VM hernoemt en er een nieuw
# wachtwoord op zet, is afgeleid, niet gemeten: de test-VM toont het (controle 'Bouwaccount staat niet in het image').
function Add-VmAccountMeasurement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [string] $Output
    )

    $name = $script:BuildAdminUsername
    $report = Get-VmSentinel -Output $Output -Name 'ACCOUNT'
    if ($null -eq $report) {
        $text = "De stap remove-build-account meldde geen resultaatregel (RISE-ACCOUNT): niet vastgesteld wat er met het bouwaccount $name is gebeurd."
    }
    else {
        $ridValue = Get-OptionalProperty -InputObject $report -Name 'rid'
        $ridText = if ($null -ne $ridValue -and "$ridValue" -match '^[0-9]+$') { "RID $ridValue" } else { 'RID onbekend' }
        if ((Get-OptionalProperty -InputObject $report -Name 'builtin') -eq $true) {
            # -1 is een aantal dat niet te lezen was (de profielen komen uit WMI; alleen informatie bij het ingebouwde account).
            $profiles = [string] (Get-OptionalProperty -InputObject $report -Name 'profiles' -Default '-1')
            $folders = [string] (Get-OptionalProperty -InputObject $report -Name 'folders' -Default '-1')
            $profileText = if ($profiles -match '^[0-9]+$') { "$profiles profiel(en)" } else { 'profielen die niet te lezen waren' }
            $folderText = if ($folders -match '^[0-9]+$') { "$folders map(pen)" } else { 'mappen die niet te lezen waren' }
            $text = "Het bouwaccount $name is het ingebouwde beheerdersaccount ($ridText; gemeten op de bouw-VM). Het is niet te verwijderen en blijft staan, net als zijn $profileText en $folderText met die naam (alleen gelezen). " +
            "Azure hernoemt het en zet een nieuw wachtwoord bij elke nieuwe VM uit het image (afgeleid, niet gemeten); de test-VM bewijst dat er geen $name achterblijft."
        }
        elseif ((Get-OptionalProperty -InputObject $report -Name 'present') -eq $true) {
            $profiles = [string] (Get-OptionalProperty -InputObject $report -Name 'profilesRemoved' -Default '?')
            $folders = [string] (Get-OptionalProperty -InputObject $report -Name 'foldersRemoved' -Default '?')
            $text = "Het bouwaccount $name was een gewoon lokaal account ($ridText) en is verwijderd, met $profiles profiel(en) en $folders map(pen)."
        }
        else {
            $text = "Het bouwaccount $name bestond niet meer op de bouw-VM."
        }
    }
    $Session.Measured.Add($text)
    Write-SafeLine "Stap remove-build-account: $text"
}

# --- Extensies die een beleid op de bouw-VM zette ---

# De extensies op de bouw-VM, uit de lijst van de resource (az vm extension list) en uit de instance view van de VM. Een extensie van het
# Run Command-mechanisme is van ons (Own). Wat anders op de VM staat, komt van een beleid van het subscription.
function Get-VmExtensionEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $entries = [ordered]@{}
    $answer = Invoke-AzSafe -Arguments @('vm', 'extension', 'list', '--resource-group', $Session.ResourceGroup, '--vm-name', $Session.VmName, '--output', 'json') `
        -AllowFailure -Quiet -Description 'extensies van de bouw-VM lezen'
    if (-not $answer.Success) {
        throw "De extensies van de bouw-VM zijn niet te lezen: $($answer.SafeError)"
    }
    foreach ($item in @(ConvertFrom-AzJson -Raw $answer.Raw)) {
        if ($null -eq $item) { continue }
        $name = [string] (Get-AzObjectValue -InputObject $item -Name 'name')
        $publisher = [string] (Get-AzObjectValue -InputObject $item -Name 'publisher')
        $type = [string] (Get-OptionalProperty -InputObject $item -Name 'typePropertiesType' -Default '')
        if ($type -eq '') {
            $type = [string] (Get-OptionalProperty -InputObject (Get-OptionalProperty -InputObject $item -Name 'properties') -Name 'type' -Default '')
        }
        if ($type -eq '' -or $type.Contains('/')) {
            $type = $name
        }
        $entries[$name] = [pscustomobject]@{ Name = $name; Publisher = $publisher; Type = $type }
    }
    $view = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $Session.ResourceGroup, '--name', $Session.VmName,
        '--query', 'instanceView.extensions', '--output', 'json') -AllowFailure -Quiet -Description 'extensies in de instance view van de bouw-VM lezen'
    if ($view.Success) {
        foreach ($item in @(ConvertFrom-AzJson -Raw $view.Raw)) {
            if ($null -eq $item) { continue }
            $name = [string] (Get-AzObjectValue -InputObject $item -Name 'name')
            if ($name -ne '' -and -not $entries.Contains($name)) {
                $entries[$name] = [pscustomobject]@{ Name = $name; Publisher = ''; Type = [string] (Get-AzObjectValue -InputObject $item -Name 'type') }
            }
        }
    }
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $entries.Values) {
        if ($entry.Name -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,89}$') {
            throw 'Een extensie op de bouw-VM heeft een naam met tekens die de pipeline niet doorgeeft.'
        }
        $own = "$($entry.Name) $($entry.Type) $($entry.Publisher)" -match $script:VmOwnExtensionPattern
        $platform = ($entry.Publisher -match $script:VmPlatformPublisherPattern) -or ($entry.Type -match $script:VmPlatformTypePattern)
        $result.Add([pscustomobject]@{ Name = $entry.Name; Publisher = $entry.Publisher; Type = $entry.Type; Own = $own; Platform = $platform })
    }
    return @($result)
}

# De map van een extensie op de VM: publisher.type, of het type als dat al de volledige naam is.
function Get-VmExtensionFolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Entry
    )

    if ($Entry.Publisher -and -not $Entry.Type.StartsWith($Entry.Publisher, [StringComparison]::OrdinalIgnoreCase)) {
        return "$($Entry.Publisher).$($Entry.Type)"
    }
    return [string] $Entry.Type
}

function ConvertTo-VmExtensionFolderLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Folder
    )

    $names = (@($Folder | ForEach-Object { ConvertTo-PowerShellLiteral -Text $_ }) -join ',')
    return @(
        '$ErrorActionPreference = ''Stop''',
        "`$names = @($names)",
        '$left = @()',
        'foreach ($name in $names) {',
        "    `$path = Join-Path '$($script:VmExtensionRoot)' `$name",
        '    if (Test-Path -LiteralPath $path) {',
        '        $files = @(Get-ChildItem -LiteralPath $path -Recurse -File -Force -ErrorAction SilentlyContinue)',
        '        if ($files.Count -gt 0) { $left += $name }',
        '    }',
        '}',
        'Write-Output (''RISE-FOLDERS {"left":'' + $left.Count + ''}'')',
        'if ($left.Count -gt 0) { Write-Output (''left: '' + ($left -join '', '')) }')
}

# De opruiming in de gast vlak voor sysprep: elke map in C:\Packages\Plugins die niet van Microsoft.CPlat.Core is, dezelfde maatstaf als de
# controle geen-extensies van Prepare-Capture.ps1. Op dat moment kent ARM er geen meer (de verwijderrondes zijn klaar), dus zo'n map is een
# rest van een verwijderde extensie die de agent niet opruimde (gemeten met Guest Configuration). Eerst de services en de processen die uit de
# map draaien, dan de map zelf. sc.exe zet $LASTEXITCODE; dat gaat weer op 0, want het omhulsel leest het als de uitslag van de stap.
function ConvertTo-VmExtensionLeftoverLine {
    [CmdletBinding()]
    param(
        [string] $Root = $script:VmExtensionRoot
    )

    return @(
        '$ErrorActionPreference = ''Stop''',
        "`$root = $(ConvertTo-PowerShellLiteral -Text $Root)",
        'function Get-Leftover {',
        '    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return }',
        '    Get-ChildItem -LiteralPath $root -Directory -Force | Where-Object { $_.Name -notlike ''Microsoft.CPlat.Core.*'' }',
        '}',
        '$found = @(Get-Leftover)',
        'foreach ($folder in $found) {',
        '    $inside = $folder.FullName + ''\*''',
        '    $services = @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue | Where-Object { ([string] $_.PathName).Trim(''"'') -like $inside })',
        '    foreach ($service in $services) {',
        '        & "$env:SystemRoot\System32\sc.exe" stop $service.Name | Out-Null',
        '        & "$env:SystemRoot\System32\sc.exe" delete $service.Name | Out-Null',
        '    }',
        '    if ($services.Count -gt 0) { Start-Sleep -Seconds 5 }',
        '    Get-Process | Where-Object { ([string] $_.Path) -like $inside } | Stop-Process -Force -ErrorAction SilentlyContinue',
        '    Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue',
        '}',
        '$left = @(Get-Leftover)',
        '$global:LASTEXITCODE = 0',
        'Write-Output (''RISE-FOLDERS {"left":'' + $left.Count + '',"removed":'' + ($found.Count - $left.Count) + ''}'')',
        'foreach ($folder in $found) { Write-Output (''found: '' + $folder.Name) }')
}

# Verwijdert alles op de bouw-VM wat niet van ons is (extensies die een beleid van het subscription zette), via ARM (az vm extension
# delete), nooit met een Run Command. Daarna wacht ze tot de instance view de extensies niet meer toont en de agent Ready is. Een beleid
# kan een extensie terugzetten: na het verwijderen wacht de pipeline kort en kijkt nog eens. Komt de extensie steeds terug (meer dan
# VmExtensionMaxAttempts keer), dan stopt de build: er wordt niets vastgelegd en niets gepubliceerd.
# FolderCheck: warn laat een Run Command na het verwijderen kijken of de mappen van deze ronde in C:\Packages\Plugins leeg zijn en meldt het
# alleen; fail (vlak voor sysprep) ruimt in de gast elke map van een extensie op, ook die van een eerdere ronde
# (ConvertTo-VmExtensionLeftoverLine), en laat de build stoppen als er na de wachttijd nog een staat (hij zou in het image komen); none slaat
# het over.
# Na sysprep verwijdert de pipeline niets meer: een extensie verwijderen laat de agent in de gast schrijven. Daar is
# Assert-VmNoForeignExtension voor, dat alleen leest.
function Remove-VmForeignExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Stage,

        [ValidateSet('none', 'warn', 'fail')]
        [string] $FolderCheck = 'none'
    )

    $removed = [System.Collections.Generic.List[object]]::new()
    $kept = @()
    $attempts = 0
    $settled = $false
    while ($true) {
        $present = @(Get-VmExtensionEntry -Session $Session)
        $kept = @($present | Where-Object { $_.Own } | ForEach-Object { Get-SafeName -Value $_.Name })
        $foreign = @($present | Where-Object { -not $_.Own })
        if ($foreign.Count -eq 0) {
            if ($removed.Count -eq 0 -or $settled) {
                break
            }
            Write-SafeLine "Extensies op de bouw-VM ($Stage): alles is weg; de pipeline wacht $($script:VmExtensionSettleSeconds) seconden en kijkt of het beleid een extensie terugzet."
            & $Session.Sleep $script:VmExtensionSettleSeconds
            $settled = $true
            continue
        }
        $attempts++
        if ($attempts -gt $script:VmExtensionMaxAttempts) {
            throw "Een beleid zet extensie(s) steeds terug op de bouw-VM ($(@($foreign | ForEach-Object { Get-SafeName -Value $_.Name }) -join ', ')), ook na $($script:VmExtensionMaxAttempts) keer verwijderen ($Stage). De pipeline legt de VM niet vast en publiceert niets."
        }
        foreach ($extension in $foreign) {
            $answer = Invoke-AzSafe -Arguments @('vm', 'extension', 'delete', '--resource-group', $Session.ResourceGroup, '--vm-name', $Session.VmName,
                '--name', $extension.Name, '--output', 'none') -AllowFailure -Quiet -Description "extensie $($extension.Name) verwijderen"
            if (-not $answer.Success) {
                throw "De extensie $(Get-SafeName -Value $extension.Name) op de bouw-VM is niet te verwijderen ($Stage): $($answer.SafeError)"
            }
            $removed.Add($extension)
        }
        $names = @($foreign | ForEach-Object { $_.Name })
        $limit = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:VmExtensionWaitMinutes -What "wachten tot de extensies van het beleid weg zijn ($Stage)"
        $probe = {
            param($Where, $Gone)
            $now = @(Get-VmExtensionEntry -Session $Where | Where-Object { $Gone -contains $_.Name })
            [pscustomobject]@{ Done = ($now.Count -eq 0); Value = $now.Count }
        }
        $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($Session, $names) -TimeoutSeconds ($limit * 60) -IntervalSeconds 20 -Sleep $Session.Sleep -Clock $Session.Clock
        if ($wait.TimedOut) {
            throw "De instance view van de bouw-VM toont na $limit minuten nog $($wait.Value) extensie(s) die de pipeline verwijderde ($Stage)."
        }
        $agentMinutes = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:AgentTimeoutMinutes -What 'wachten op de VM-agent na het verwijderen van extensies'
        $agent = Wait-AzVmAgentReady -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -TimeoutMinutes $agentMinutes -Sleep $Session.Sleep -Clock $Session.Clock
        if (-not $agent.Ready) {
            throw "De VM-agent van de bouw-VM was na het verwijderen van extensies ($Stage) niet Ready (laatste status: $($agent.Status))."
        }
        $settled = $false
    }

    $foldersLeft = 0
    $foldersCleaned = 0
    $folders = @($removed | ForEach-Object { Get-VmExtensionFolder -Entry $_ } | Where-Object { $_ -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,150}$' } | Select-Object -Unique)
    if ($FolderCheck -eq 'fail' -or ($FolderCheck -eq 'warn' -and $folders.Count -gt 0)) {
        $line = if ($FolderCheck -eq 'fail') { @(ConvertTo-VmExtensionLeftoverLine) } else { @(ConvertTo-VmExtensionFolderLine -Folder $folders) }
        $deadline = (& $Session.Clock).AddMinutes($script:VmExtensionFolderWaitMinutes)
        while ($true) {
            $answer = Invoke-VmScript -Session $Session -Label "mappen van extensies, $Stage" -MaxMinutes $script:VmFileStepMinutes -Line $line
            $report = Get-VmSentinel -Output $answer.Output -Name 'FOLDERS'
            $count = if ($null -ne $report) { Get-OptionalProperty -InputObject $report -Name 'left' } else { $null }
            if ($null -eq $count) { throw 'De controle van de mappen van extensies meldde geen regel RISE-FOLDERS.' }
            $foldersLeft = [int] $count
            $foldersCleaned += [int] (Get-OptionalProperty -InputObject $report -Name 'removed' -Default 0)
            if ($foldersLeft -eq 0 -or (& $Session.Clock) -ge $deadline) { break }
            & $Session.Sleep 30
        }
        if ($foldersLeft -gt 0 -and $FolderCheck -eq 'fail') {
            throw "Vlak voor sysprep ($Stage) staan er na $($script:VmExtensionFolderWaitMinutes) minuten opruimen nog $foldersLeft map(pen) van extensies in $($script:VmExtensionRoot). Ze zouden in het image komen."
        }
        if ($foldersLeft -gt 0) {
            $Session.Warnings.Add("Na het verwijderen van de extensies ($Stage) staan er nog $foldersLeft map(pen) van extensies op de VM; de opruiming vlak voor sysprep haalt ze weg.")
        }
    }

    $removedNames = @($removed | ForEach-Object { Get-SafeName -Value $_.Name } | Select-Object -Unique)
    $text = if ($removedNames.Count -eq 0) { 'geen extensie van een beleid gevonden' } else { "$($removedNames.Count) verwijderd ($($removedNames -join ', ')), $attempts keer geprobeerd" }
    $folderText = ''
    if ($FolderCheck -eq 'warn' -and $folders.Count -gt 0) { $folderText = "; mappen met bestanden daarna: $foldersLeft" }
    elseif ($FolderCheck -eq 'fail') { $folderText = "; mappen van extensies in de gast opgeruimd: $foldersCleaned, daarna: $foldersLeft" }
    $keptText = if ($kept.Count -gt 0) { "; blijft staan (Run Command): $(@($kept | Select-Object -Unique) -join ', ')" } else { '' }
    $Session.Notes.Add("Extensies op de bouw-VM ($Stage): $text$folderText$keptText.")
    Write-SafeLine "Extensies op de bouw-VM ($Stage): $text."
    return [pscustomobject]@{ Stage = $Stage; Removed = @($removedNames); Attempts = $attempts; FoldersLeft = $foldersLeft }
}

# Alleen lezen, via ARM: staat er op de bouw-VM een extensie van een beleid, dan stopt de build. Dit draait na Prepare-Capture. Vanaf dan
# schrijft de pipeline niets meer in de gast: een extensie verwijderen laat de VM-agent in de gast werken (de handler wordt verwijderd, er
# komen bestanden en logs bij), en dat zou na sysprep in het image komen. Een extensie die dan nog binnenkomt (een beleid dat later zijn
# werk doet), laat de build stoppen: er wordt niets vastgelegd en niets gepubliceerd. Van een beleid is alles behalve de Run Command-
# extensie en wat van het platform komt (uitgever Microsoft.CPlat.Core).
function Assert-VmNoForeignExtension {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Stage
    )

    $present = @(Get-VmExtensionEntry -Session $Session)
    $foreign = @($present | Where-Object { -not $_.Own -and -not $_.Platform })
    $kept = @($present | Where-Object { $_.Own -or $_.Platform } | ForEach-Object { Get-SafeName -Value $_.Name } | Select-Object -Unique)
    if ($foreign.Count -gt 0) {
        $names = @($foreign | ForEach-Object { Get-SafeName -Value $_.Name } | Select-Object -Unique)
        throw "Op de bouw-VM staat $($names.Count) extensie(s) van een beleid ($($names -join ', ')) nadat sysprep klaar is ($Stage). De pipeline schrijft na sysprep niets meer in de gast, dus ze verwijdert de extensie niet. Er wordt niets vastgelegd en niets gepubliceerd; kies een subscription zonder die regel of laat de build opnieuw lopen."
    }
    $keptText = if ($kept.Count -gt 0) { "; blijft staan (Run Command of platform): $($kept -join ', ')" } else { '' }
    $Session.Notes.Add("Extensies op de bouw-VM ($Stage, alleen gelezen): geen extensie van een beleid$keptText.")
    Write-SafeLine "Extensies op de bouw-VM ($Stage, alleen gelezen): geen extensie van een beleid."
}

# Wacht tot de bouw-VM minstens VmMinimumAgeMinutes bestaat, gerekend vanaf het einde van de uitrol (VmCreatedUtc). Een beleid zet
# Guest Configuration pas na ongeveer 10 tot 15 minuten op de VM; de laatste verwijderronde voor sysprep moet daarna komen. Is er te weinig
# tijd over in de bouw om het restant af te wachten, dan stopt de build hier, voordat er iets is vastgelegd.
function Wait-VmMinimumAge {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if ($null -eq $Session.VmCreatedUtc) {
        return
    }
    $age = ((& $Session.Clock) - [datetime] $Session.VmCreatedUtc).TotalMinutes
    $ageText = [int] [math]::Floor($age)
    if ($age -ge $script:VmMinimumAgeMinutes) {
        $Session.Notes.Add("Wachttijd op de minimumleeftijd van de bouw-VM: 0 minuten (de VM was $ageText minuten oud toen de laatste verwijderronde moest beginnen; het minimum is $($script:VmMinimumAgeMinutes) minuten).")
        return
    }
    $rest = [int] [math]::Ceiling($script:VmMinimumAgeMinutes - $age)
    $allowed = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $rest -What 'wachten tot de bouw-VM oud genoeg is voor sysprep'
    if ($allowed -lt $rest) {
        throw "De bouw-VM bestaat $ageText minuten en moet er minstens $($script:VmMinimumAgeMinutes) zijn voor de laatste ronde waarin extensies van het beleid verwijderd worden. Er is niet genoeg bouwtijd over om de resterende $rest minuten af te wachten."
    }
    Write-SafeLine "De bouw-VM bestaat $ageText minuten; de pipeline wacht nog $rest minuten, want een beleid zet zijn extensies pas na ongeveer 10 tot 15 minuten op de VM."
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'wachten-op-minimumleeftijd' -Clock $Session.Clock -Action {
            & $Session.Sleep ($rest * 60)
        })
    $Session.Notes.Add("Wachttijd op de minimumleeftijd van de bouw-VM: $rest minuten (de VM was $ageText minuten oud toen de laatste verwijderronde moest beginnen; het minimum is $($script:VmMinimumAgeMinutes) minuten, want een beleid zet Guest Configuration pas na ongeveer 10 tot 15 minuten op de VM).")
}

# --- Vastleggen ---

function Get-AzVmPowerState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $answer = Invoke-AzSafe -Arguments @(
        'vm', 'get-instance-view', '--resource-group', $Session.ResourceGroup, '--name', $Session.VmName,
        '--query', "instanceView.statuses[?starts_with(code, 'PowerState/')].code | [0]", '--output', 'tsv') `
        -AllowFailure -Quiet -Description 'power state van de bouw-VM lezen'
    if (-not $answer.Success -or [string]::IsNullOrWhiteSpace($answer.Raw)) {
        return 'onbekend'
    }
    return $answer.Raw.Trim()
}

# De bouw-VM is een Gen2-VM met het standaard beveiligingstype. Maakte een beleid of een instelling van het subscription er toch een
# Trusted Launch-VM van, dan past een capture niet bij de imagedefinitie en stopt de build voordat er uren in gaan zitten.
function Assert-VmStandardSecurity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $answer = Invoke-AzSafe -Arguments @('vm', 'get-instance-view', '--resource-group', $Session.ResourceGroup, '--name', $Session.VmName,
        '--query', 'securityProfile.securityType', '--output', 'tsv') -AllowFailure -Quiet -Description 'beveiligingstype van de bouw-VM lezen'
    if (-not $answer.Success) {
        # Fail closed: een capture van een Trusted Launch-VM past niet bij de imagedefinitie. Is het type niet te lezen, dan is het niet te weten.
        throw "Het beveiligingstype van de bouw-VM is niet te lezen ($($answer.SafeError)). De pipeline kan dan niet controleren dat het geen Trusted Launch is, en bouwt niet verder."
    }
    $type = $answer.Raw.Trim()
    if ($type -in '', 'None', 'null', 'Standard') {
        $Session.Notes.Add('Beveiligingstype van de bouw-VM: standaard (geen Trusted Launch), zoals de imagedefinitie met TrustedLaunchSupported het wil.')
        return 'standaard'
    }
    throw "De bouw-VM heeft het beveiligingstype $(Get-SafeName -Value $type -MaxLength 40), geen standaard. Een capture van een Trusted Launch-VM bevat guest state en past niet bij een imagedefinitie met TrustedLaunchSupported. Controleer of het subscription Trusted launch als standaard instelt (TrustedLaunchByDefaultPreview)."
}

# Of de uitvoer van Prepare-Capture.ps1 de resultaatregel RISE-CAPTURE heeft met ok true en de ImageState van sysprep: het enige bewijs dat
# sysprep klaar is.
function Test-VmCaptureReport {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output
    )

    $report = Get-VmSentinel -Output $Output -Name 'CAPTURE'
    if ($null -eq $report) {
        return $false
    }
    $state = [string] (Get-OptionalProperty -InputObject $report -Name 'state' -Default '')
    return ((Get-OptionalProperty -InputObject $report -Name 'ok') -eq $true -and $state -ceq $script:VmCaptureImageState)
}

# De strategie die Prepare-Capture.ps1 in RISE-CAPTURE meldt (de gebruikte strategie), naast die van de configuratie (buildVm.sysprepStrategy): de samenvatting toont wat de VM echt
# gebruikte. Een script dat een andere strategie meldt of er geen meldt, is een waarschuwing en geen fout: het bewijs dat sysprep klaar is, blijft ok en de ImageState.
function Add-VmCaptureStrategyNote {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowNull()]
        [string] $Output
    )

    $requested = [string] $Session.CaptureStrategy
    if ($requested -eq '') {
        return
    }
    $report = Get-VmSentinel -Output $Output -Name 'CAPTURE'
    $reported = [string] (Get-OptionalProperty -InputObject $report -Name 'strategy' -Default '')
    if ($reported -ceq $requested) {
        $Session.Notes.Add("Sysprep is gelukt met de strategie $requested (RISE-CAPTURE meldt dezelfde strategie als buildVm.sysprepStrategy).")
        return
    }
    $shown = 'geen strategie'
    if ($reported -ne '') {
        $shown = "de strategie $(Get-SafeName -Value $reported -MaxLength 24)"
    }
    $Session.Warnings.Add("Prepare-Capture.ps1 meldde $shown in RISE-CAPTURE; gevraagd was $requested (buildVm.sysprepStrategy). Het bewijs dat sysprep klaar is, blijft de ImageState.")
}

# De herstart van de bouw-VM voor het vastleggen. Prepare-Capture.ps1 weigert als er een herstart openstaat (CBS RebootPending,
# PendingFileRenameOperations; run 4 stopte daar), en de pakketten en de lockdown laten er een achter, ook als Windows Update uit staat. De
# pipeline herstart de VM daarom altijd, na de laatste bouwstap en de fase Mark (Invoke-VmMarkStep) en vóór al het andere van de vastlegfase:
# de minimumleeftijd, de verwijderrondes van de extensies (het beleid kan Guest Configuration na de herstart opnieuw zetten, dus die rondes
# blijven nodig en lopen erna), het bouwaccount en de fase Capture van Prepare-Capture.ps1. Het is Invoke-VmRestart: az vm restart, dan wachten
# op een agent die Ready is én een veranderde boottijd. Een herstart die mislukt, of een boottijd die niet verandert, is een fout van de
# omgeving en breekt altijd af, ook in de diagnosemodus. De taak RISE First Boot draait bij dat opstarten op de bouw-VM, zonder profiel, en
# doet niets zolang de markering er is (die schreef de fase Mark); de pipeline wacht daar niet op en elke volgende stap controleert de
# boottijd zelf.
function Invoke-VmRestartBeforeCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    Write-SafeLine 'De bouw-VM wordt herstart voor het vastleggen: Prepare-Capture.ps1 weigert bij een openstaande herstart en de pakketten en de lockdown laten er een achter.'
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'herstart-voor-vastleggen' -Clock $Session.Clock -Action {
            Invoke-VmRestart -Session $Session
        })
    $seconds = [int] $Session.Timings[$Session.Timings.Count - 1].Seconds
    $Session.Notes.Add("Herstart van de bouw-VM voor het vastleggen: $(Format-Minute -Seconds $seconds) minuten (herstart-voor-vastleggen, na de laatste bouwstap en de fase Mark, en voor de verwijderrondes van de extensies). Prepare-Capture.ps1 weigert bij een openstaande herstart en de pakketten en de lockdown laten er een achter.")
}

# Dezelfde stap met het label diagnose-<naam>: zo is in het log en in de samenvatting te zien dat de stap na een fout of in de diagnosefase draaide.
function ConvertTo-VmDiagnoseStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step
    )

    $diagnose = [ordered]@{}
    foreach ($key in $Step.Keys) { $diagnose[$key] = $Step[$key] }
    $diagnose['name'] = 'diagnose-' + [string] $Step['name']
    return $diagnose
}

# De fase Mark van de vastlegfase: de stappen file-prepare-capture-mark en prepare-capture-mark (Prepare-Capture.ps1 -Phase Mark -Apply), na de
# laatste bouwstap en VOOR de herstart. Het script schrijft de markering C:\RISE\state\build-vm.marker; bestaat die, dan doet de taak RISE First
# Boot bij de herstart op de bouw-VM niets en schrijft niets (zie image/build/vm/README.md). Zonder markering zou de eerste start op de bouw-VM
# tegelijk met het vastleggen draaien en state en logs vullen. Een stap die mislukt, stopt de build (buiten de diagnosemodus). In de
# diagnosemodus gaat de fase door met de overige stappen van de fase (als diagnose, labels diagnose-...) en de functie geeft $false: de
# herstart komt dan niet meer, en de aanroeper draait de stappen van de fase Capture als diagnose (die faalt dan op build-marker-missing;
# dat is zichtbaar). -AsDiagnose geeft alle stappen het voorvoegsel diagnose- (de fase na een eerdere mislukte stap). Geeft $true als elke
# stap slaagde: de stap prepare-capture-mark slaagt alleen met RISE-MARK {"ok":true,"marked":true} (zie Invoke-VmScript).
function Invoke-VmMarkStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowEmptyCollection()]
        [object[]] $MarkStep = @(),

        [switch] $AsDiagnose
    )

    $failed = $false
    foreach ($step in @($MarkStep)) {
        $current = $step
        if ($AsDiagnose -or $failed) {
            $current = ConvertTo-VmDiagnoseStep -Step $step
        }
        $answer = Invoke-VmGuardedStep -Session $Session -Step $current -MaxMinutes $script:VmMarkStepMinutes -NoContinue:(-not $Session.Diagnose)
        if ($null -eq $answer -and -not $failed) {
            $failed = $true
            Write-SafeLine "Diagnose: de stap $($step['name']) (fase Mark van Prepare-Capture.ps1) is mislukt. De VM wordt niet herstart voor het vastleggen; de pipeline draait de overige stappen van de vastlegfase als diagnose (labels diagnose-...) en legt niets vast: geen deallocate, geen generalize, geen imageversie en geen test-VM."
        }
    }
    return (-not $failed)
}

# --- Het sysprep-lab (buildVm.sysprepLab) ---

# Het lab zoekt uit waarom sysprep op de bouw-VM niet klaar komt. In run 5 draaide sysprep (de taak als tijdelijk account) 1200 seconden zonder
# de ImageState te halen (sysprep-timeout) en zonder dat er een logregel van te zien was. Het lab draait alleen in de diagnosemodus: de VM wordt
# nooit vastgelegd (geen deallocate, geen generalize, geen imageversie, geen test-VM) en de run eindigt altijd als mislukt.
#   - Faalt de gewone Capture met sysprep-timeout, sysprep-failed of sysprep-not-started (of, bij de strategie StartProcess, met process-start-failed of native-compile-failed:
#     het proces is dan niet gestart), dan eerst de diagnose-delen 1, 2, 4, 5 en 6 van Prepare-Capture.ps1
#     (-Phase Diagnose -Part N, alleen lezen), dan per strategie van buildVm.sysprepLab.strategies een proef (-Phase Capture -Lab -Strategy X
#     -WeggegooideVm -Apply), met na elke mislukte proef dezelfde delen opnieuw. Een geslaagde proef stopt de reeks.
#   - Met buildVm.sysprepLab.control (de controlerun) draaien alleen verify-windows-build, de herstart, de extensierondes en
#     remove-build-account; de fase Mark en de gewone Capture vervallen en de pipeline loopt direct de strategieen af. Zo meten we of sysprep
#     ook op een kale Windows 11-VM in deze omgeving hangt.
# Een stap van het lab die met een afsluitcode anders dan 0 eindigt, is geen fout van de build: de pipeline noteert het en gaat door. Een fout van
# de omgeving (de VM is weg of herstart, een Run Command die blijft hangen, de tijd van de run) breekt altijd af. De samenvatting toont alles in
# de sectie Sysprep-diagnose (Get-VmSysprepLabSummaryLine).

$script:VmLabOutputLines = 60
$script:VmLabOutputLineLength = 300

# Dezelfde stap onder een andere naam (het label van de Run Command en de naam in de tijdenlijst); de aanroep zelf blijft gelijk.
function Copy-VmStepWithName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Step,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $copy = [ordered]@{}
    foreach ($key in $Step.Keys) { $copy[$key] = $Step[$key] }
    $copy['name'] = $Name
    return $copy
}

# Het record van het lab in de sessie (Session.Lab), dat de samenvatting toont: Rows is de tabel bovenaan (strategie, uitslag, seconden,
# reden), Sections de volledige uitvoer per diagnose-deel en per proef, in de volgorde van de run. Success is de strategie die slaagde.
function Get-VmLabRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    if ($null -eq $Session.Lab) {
        $Session.Lab = [pscustomobject]@{
            Control = $false
            Trigger = ''
            Success = ''
            # Onwaar zolang het lab loopt; waar als het klaar is. Breekt een fout van de omgeving het lab af, dan blijft het onwaar en zegt de
            # samenvatting dat niet alle strategieen zijn geprobeerd.
            Done = $false
            Rows = [System.Collections.Generic.List[object]]::new()
            Sections = [System.Collections.Generic.List[object]]::new()
        }
    }
    return $Session.Lab
}

# Is de laatste stap van de sessie een Capture die faalde met sysprep-timeout, sysprep-failed of sysprep-not-started, of (de strategie StartProcess) met process-start-failed of
# native-compile-failed? Dan geeft deze functie de reden, de stap en de duur van de Run Command; anders $null. Alleen dan start het lab (zie hierboven). De reden komt uit
# Invoke-VmScript (Reason RISE-CAPTURE: <code>). De twee laatste codes zijn de StartProcess-vorm van 'sysprep is niet gestart': LogonUser of CreateProcessAsUser faalde, of
# de native hulpklasse is niet te compileren. Er is dan niets gegeneraliseerd, en het lab kan een strategie proberen die ze niet nodig heeft.
$script:VmSysprepLabTriggerReasons = @('sysprep-timeout', 'sysprep-failed', 'sysprep-not-started', 'process-start-failed', 'native-compile-failed')

function Get-VmSysprepFailure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session
    )

    $results = @($Session.StepResults)
    if ($results.Count -eq 0) {
        return $null
    }
    $last = $results[$results.Count - 1]
    if ($last.Outcome -ne 'mislukt' -or $last.Name -cnotin 'prepare-capture', 'diagnose-prepare-capture') {
        return $null
    }
    $prefix = 'RISE-CAPTURE: '
    $reason = [string] $last.Reason
    if (-not $reason.StartsWith($prefix, [StringComparison]::Ordinal) -or $script:VmSysprepLabTriggerReasons -cnotcontains $reason.Substring($prefix.Length)) {
        return $null
    }
    $seconds = 0
    $run = $Session.LastRun
    if ($null -ne $run -and $run.Label -eq $last.Name) {
        $seconds = [int] $run.Seconds
    }
    return [pscustomobject]@{ Step = [string] $last.Name; Reason = $reason.Substring($prefix.Length); Seconds = $seconds }
}

# Voert een stap van het lab uit (een File-stap of een PowerShell-stap) en geeft het resultaat, ook als de stap met een afsluitcode anders dan 0
# eindigde: dan is Ok onwaar en noteert de pipeline het in plaats van de build te stoppen. Een fout van de omgeving breekt af. Het resultaat
# heeft de volledige uitvoer die Run Command teruggaf (hoogstens de laatste 4 KB) en de duur van de Run Command in seconden.
function Invoke-VmLabStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Step,

        [Parameter(Mandatory)]
        [int] $MaxMinutes
    )

    $name = [string] $Step['name']
    $ok = $true
    $exitCode = '0'
    $reason = ''
    try {
        [void] (Invoke-VmBuildStep -Session $Session -Step $Step -MaxMinutes $MaxMinutes)
    }
    catch {
        $failure = Get-VmStepFailure -ErrorRecord $_
        if ($null -eq $failure) {
            throw
        }
        $ok = $false
        $exitCode = $failure.ExitCode
        $reason = $failure.Reason
        $shown = 'geen afsluitcode'
        if ($exitCode -ne '') { $shown = "afsluitcode $exitCode" }
        if ($reason -ne '') { $shown = "$reason, $shown" }
        Write-SafeLine "Stap $name is mislukt ($shown). Sysprep-lab: de pipeline noteert het en gaat door."
    }
    $output = ''
    $errorText = ''
    $seconds = 0
    $run = $Session.LastRun
    if ($null -ne $run -and $run.Label -eq $name) {
        $output = [string] $run.Output
        $errorText = [string] $run.Error
        $seconds = [int] $run.Seconds
    }
    return [pscustomobject]@{ Name = $name; Ok = $ok; ExitCode = $exitCode; Reason = $reason; Seconds = $seconds; Output = $output; Error = $errorText }
}

# Het oordeel over een proef van het lab, uit de resultaatregel RISE-CAPTURE van het script: gelukt (ok waar met de ImageState van sysprep en de
# stap zelf met afsluitcode 0), timeout (de reden sysprep-timeout) of mislukt (al het andere, ook geen resultaatregel). Reason is de reden van het
# script, of van de stap als het script er geen meldt. Note is een opmerking als de resultaatregel de strategie niet of anders noemt dan gevraagd:
# het oordeel blijft dan staan, want sysprep lukte of niet.
function Get-VmLabVerdict {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Output,

        [Parameter(Mandatory)]
        [bool] $StepOk,

        [AllowEmptyString()]
        [string] $StepReason = '',

        [Parameter(Mandatory)]
        [string] $Strategy
    )

    $report = Get-VmSentinel -Output $Output -Name 'CAPTURE'
    $reason = Get-VmCaptureReason -Output $Output
    $state = ''
    if ($null -ne $report) {
        $state = [string] (Get-OptionalProperty -InputObject $report -Name 'state' -Default '')
    }
    if ($StepOk -and $null -ne $report -and (Get-OptionalProperty -InputObject $report -Name 'ok') -eq $true -and $state -ceq $script:VmCaptureImageState) {
        $note = ''
        $reported = [string] (Get-OptionalProperty -InputObject $report -Name 'strategy' -Default '')
        if ($reported -eq '') {
            $note = 'de resultaatregel noemt de strategie niet'
        }
        elseif ($reported -cne $Strategy) {
            $note = "de resultaatregel noemt de strategie $(Get-SafeName -Value $reported -MaxLength 20)"
        }
        return [pscustomobject]@{ Outcome = 'gelukt'; Reason = ''; Note = $note }
    }
    if ($reason -eq '') {
        $reason = $StepReason
    }
    if ($reason -eq '') {
        if ($null -eq $report) { $reason = 'geen resultaatregel RISE-CAPTURE' }
        elseif (-not $StepOk) { $reason = 'de stap eindigde met een afsluitcode anders dan 0' }
        else { $reason = 'RISE-CAPTURE zonder ok true en de ImageState van sysprep' }
    }
    $outcome = 'mislukt'
    if ($reason -ceq 'sysprep-timeout' -or $reason -ceq 'RISE-CAPTURE: sysprep-timeout') {
        $outcome = 'timeout'
    }
    return [pscustomobject]@{ Outcome = $outcome; Reason = $reason; Note = '' }
}

# Een rij van de tabel bovenaan de sectie Sysprep-diagnose.
function Add-VmLabRow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Strategy,

        [Parameter(Mandatory)]
        [string] $Outcome,

        [Parameter(Mandatory)]
        [int] $Seconds,

        [AllowEmptyString()]
        [string] $Reason = ''
    )

    $record = Get-VmLabRecord -Session $Session
    $record.Rows.Add([pscustomobject]@{ Strategy = $Strategy; Outcome = $Outcome; Seconds = $Seconds; Reason = $Reason })
}

# Een blok met de volledige uitvoer (hoogstens 60 regels, alleen ASCII, zonder ID's) van een diagnose-deel of een proef.
function Add-VmLabSection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Title,

        [Parameter(Mandatory)]
        [object] $Result
    )

    $record = Get-VmLabRecord -Session $Session
    $lines = @(Get-VmCaptureOutputLine -Output $Result.Output -ErrorText $Result.Error -MaxLines $script:VmLabOutputLines -MaxLineLength $script:VmLabOutputLineLength)
    $heading = $Title
    if (-not $Result.Ok) {
        $code = 'zonder afsluitcode'
        if ($Result.ExitCode -ne '') { $code = "afsluitcode $($Result.ExitCode)" }
        $heading = "${Title}: stap mislukt ($code)"
    }
    $record.Sections.Add([pscustomobject]@{ Title = $heading; Lines = @($lines) })
}

# De diagnose-delen van Prepare-Capture.ps1 (-Phase Diagnose -Part N, alleen lezen), elk met een eigen File-stap en PowerShell-stap. After is
# leeg voor de eerste ronde (na de gewone Capture) en anders de naam van de proef waarna de delen draaien: de stappen krijgen dan een
# achtervoegsel, zodat de namen in de tijdenlijst uniek blijven.
function Invoke-VmSysprepDiagnose {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Lab,

        [Parameter(Mandatory)]
        [int[]] $Part,

        [AllowEmptyString()]
        [string] $After = ''
    )

    foreach ($number in $Part) {
        $pair = @($Lab.DiagnoseSteps | Where-Object { $_.Part -eq $number }) | Select-Object -First 1
        if ($null -eq $pair) {
            throw "Het sysprep-lab heeft geen diagnose-deel $number."
        }
        $fileStep = $pair.Steps[0]
        $scriptStep = $pair.Steps[1]
        $title = "Diagnose deel $number, na de gewone Capture"
        if ($After -ne '') {
            $fileStep = Copy-VmStepWithName -Step $fileStep -Name "$($fileStep['name']), na $After"
            $scriptStep = Copy-VmStepWithName -Step $scriptStep -Name "$($scriptStep['name']), na $After"
            $title = "Diagnose deel $number, na de proef $After"
        }
        $file = Invoke-VmLabStep -Session $Session -Step $fileStep -MaxMinutes $script:VmFileStepMinutes
        if (-not $file.Ok) {
            Add-VmLabSection -Session $Session -Title "$title (het script kon niet worden opgehaald)" -Result $file
            continue
        }
        $result = Invoke-VmLabStep -Session $Session -Step $scriptStep -MaxMinutes $script:VmDiagnoseStepMinutes
        Add-VmLabSection -Session $Session -Title $title -Result $result
    }
}

# Een proef van het lab: de strategie draait met -Lab en -WeggegooideVm. Geeft het oordeel (Get-VmLabVerdict). De proef staat als rij in de tabel
# en met haar volledige uitvoer in de sectie.
function Invoke-VmSysprepLabAttempt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Lab,

        [Parameter(Mandatory)]
        [object] $Attempt
    )

    $strategy = [string] $Attempt.Strategy
    Write-SafeLine "Sysprep-lab: proef met strategie $strategy (hoogstens $($Lab.TimeoutMinutes) minuten)."
    $file = Invoke-VmLabStep -Session $Session -Step $Attempt.Steps[0] -MaxMinutes $script:VmFileStepMinutes
    if (-not $file.Ok) {
        Add-VmLabRow -Session $Session -Strategy $strategy -Outcome 'mislukt' -Seconds 0 -Reason 'het script kon niet worden opgehaald'
        Add-VmLabSection -Session $Session -Title "Proef $strategy (het script kon niet worden opgehaald)" -Result $file
        Write-SafeLine "Sysprep-lab: strategie ${strategy}: het script kon niet worden opgehaald."
        return [pscustomobject]@{ Outcome = 'mislukt'; Reason = 'het script kon niet worden opgehaald'; Note = '' }
    }
    $run = Invoke-VmLabStep -Session $Session -Step $Attempt.Steps[1] -MaxMinutes ($Lab.TimeoutMinutes + $script:VmCaptureOverheadMinutes)
    $verdict = Get-VmLabVerdict -Output $run.Output -StepOk $run.Ok -StepReason $run.Reason -Strategy $strategy
    $remark = $verdict.Reason
    if ($verdict.Note -ne '') {
        if ($remark -ne '') { $remark += '; ' }
        $remark += $verdict.Note
    }
    Add-VmLabRow -Session $Session -Strategy $strategy -Outcome $verdict.Outcome -Seconds $run.Seconds -Reason $remark
    Add-VmLabSection -Session $Session -Title "Proef $strategy ($($verdict.Outcome), $($run.Seconds) seconden)" -Result $run
    $because = ''
    if ($verdict.Reason -ne '') { $because = " ($($verdict.Reason))" }
    Write-SafeLine "Sysprep-lab: strategie ${strategy}: $($verdict.Outcome) na $($run.Seconds) seconden$because."
    return $verdict
}

# De nummers van de diagnose-delen die het lab draait (de delen van Lab.DiagnoseSteps, zie $script:SysprepDiagnoseParts), als tekst voor de uitvoer: 1, 2, 4, 5 en 6.
function Get-VmLabDiagnosePartText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Lab
    )

    $numbers = @($Lab.DiagnoseSteps | ForEach-Object { [string] $_.Part })
    if ($numbers.Count -le 1) {
        return ($numbers -join '')
    }
    return ((@($numbers[0..($numbers.Count - 2)]) -join ', ') + ' en ' + $numbers[$numbers.Count - 1])
}

# Het lab zelf: de diagnose-delen (behalve in de controlerun, die geen gewone Capture heeft), dan de strategieen in de volgorde van de
# configuratie tot er een slaagt. Na elke mislukte proef dezelfde delen (1, 2, 4, 5 en 6). CaptureFailure is wat Get-VmSysprepFailure van de gewone Capture
# gaf; het komt als eerste rij in de tabel.
function Invoke-VmSysprepLab {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Lab,

        [Parameter(Mandatory)]
        [string] $Trigger,

        [AllowNull()]
        [object] $CaptureFailure = $null,

        [switch] $SkipFirstDiagnose
    )

    $record = Get-VmLabRecord -Session $Session
    $record.Control = [bool] $Lab.Control
    $record.Trigger = $Trigger
    $Session.Notes.Add("Sysprep-lab (buildVm.sysprepLab): $Trigger")
    Write-SafeLine "Sysprep-lab: $Trigger"
    if ($null -ne $CaptureFailure) {
        $outcome = 'mislukt'
        if ($CaptureFailure.Reason -ceq 'sysprep-timeout') { $outcome = 'timeout' }
        Add-VmLabRow -Session $Session -Strategy 'gewoon (volle keten)' -Outcome $outcome -Seconds $CaptureFailure.Seconds -Reason $CaptureFailure.Reason
    }
    $parts = @($Lab.DiagnoseSteps | ForEach-Object { [int] $_.Part })
    if (-not $SkipFirstDiagnose) {
        Invoke-VmSysprepDiagnose -Session $Session -Lab $Lab -Part $parts
    }
    foreach ($attempt in @($Lab.AttemptSteps)) {
        $verdict = Invoke-VmSysprepLabAttempt -Session $Session -Lab $Lab -Attempt $attempt
        if ($verdict.Outcome -eq 'gelukt') {
            $record.Success = [string] $attempt.Strategy
            Write-SafeLine "Sysprep-lab: sysprep lukte met strategie $($attempt.Strategy). De pipeline legt de VM niet vast (diagnose) en de run eindigt als mislukt."
            break
        }
        Invoke-VmSysprepDiagnose -Session $Session -Lab $Lab -Part $parts -After (Get-SysprepLabSlug -Strategy ([string] $attempt.Strategy))
    }
    $text = 'sysprep lukte met geen enkele strategie van het lab.'
    if ($record.Success -ne '') { $text = "sysprep lukte met strategie $($record.Success)." }
    $record.Done = $true
    $Session.Notes.Add("Sysprep-lab: $(@($record.Rows | Where-Object { $_.Strategy -ne 'gewoon (volle keten)' }).Count) proef/proeven; $text (zie de sectie Sysprep-diagnose).")
}

# De controlerun (buildVm.sysprepLab.control): na de bouwstap verify-windows-build alleen de herstart, de extensierondes en remove-build-account,
# dan direct de strategieen van het lab. Zonder fase Mark en zonder gewone Capture: de VM is kaal, er staat niets van RISE op.
function Invoke-VmLabControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object[]] $CaptureStep,

        [Parameter(Mandatory)]
        [object] $Lab
    )

    Write-SafeLine 'Controlerun (buildVm.sysprepLab.control): de bouwstappen zijn overgeslagen (alleen verify-windows-build draaide), er is geen fase Mark en geen gewone Capture. De pipeline herstart de VM, ruimt de extensies en het bouwaccount op en loopt dan de strategieen van het lab af.'
    Invoke-VmRestartBeforeCapture -Session $Session
    Wait-VmMinimumAge -Session $Session
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'extensies-voor-sysprep' -Clock $Session.Clock -Action {
            Remove-VmForeignExtension -Session $Session -Stage 'voor sysprep' -FolderCheck fail
        })
    foreach ($step in @($CaptureStep | Where-Object { [string] $_['name'] -eq 'remove-build-account' })) {
        [void] (Invoke-VmGuardedStep -Session $Session -Step $step -MaxMinutes (Get-VmCaptureStepMinutes -Session $Session) -NoContinue:(-not $Session.Diagnose))
    }
    $trigger = "controlerun op een kale VM (alleen verify-windows-build; geen fase Mark en geen gewone Capture): de strategieen $($Lab.Strategies -join ', ') van $($Lab.TimeoutMinutes) minuten, met na elke mislukte proef de diagnose-delen $(Get-VmLabDiagnosePartText -Lab $Lab). Doel: meten of sysprep ook op een kale Windows 11-VM in deze omgeving hangt."
    Invoke-VmSysprepLab -Session $Session -Lab $Lab -Trigger $trigger -SkipFirstDiagnose
}

# De sectie Sysprep-diagnose van de samenvatting, uit het record van het lab (Facts.SysprepLab): bovenaan de tabel (strategie, uitslag,
# seconden, reden), dan wat slaagde, en per diagnose-deel en per proef de volledige uitvoer (hoogstens 60 regels, alleen ASCII, zonder ID's;
# Add-VmLabSection). Zonder record (het lab draaide niet) geeft ze niets.
function Get-VmSysprepLabSummaryLine {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Lab
    )

    if ($null -eq $Lab) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add('### Sysprep-diagnose')
    $lines.Add('')
    if ($Lab.Trigger -ne '') {
        $lines.Add("Aanleiding: $($Lab.Trigger)")
        $lines.Add('')
    }
    $lines.Add('| Strategie | Uitslag | Seconden | Reden |')
    $lines.Add('|---|---|---|---|')
    $rows = @($Lab.Rows)
    if ($rows.Count -eq 0) {
        $lines.Add('| (nog geen proef uitgevoerd) | - | - | - |')
    }
    foreach ($row in $rows) {
        $reason = [string] $row.Reason
        if ($reason -eq '') { $reason = '-' }
        $lines.Add("| $($row.Strategy) | $($row.Outcome) | $($row.Seconds) | $reason |")
    }
    $lines.Add('')
    if ($Lab.Success -ne '') {
        $lines.Add("**Sysprep lukte met strategie $($Lab.Success).** De pipeline legt de VM in de diagnosemodus niet vast: er is geen imageversie gemaakt.")
    }
    elseif (-not $Lab.Done) {
        $lines.Add('**Het lab is onderbroken door een fout van de omgeving: niet alle strategieen zijn geprobeerd.** De fout staat bovenaan deze samenvatting.')
    }
    else {
        $lines.Add('**Sysprep lukte met geen enkele strategie van het lab.**')
    }
    foreach ($section in @($Lab.Sections)) {
        $lines.Add('')
        $lines.Add("#### $($section.Title)")
        $lines.Add('')
        $output = @($section.Lines)
        if ($output.Count -eq 0) {
            $lines.Add('    (geen uitvoer)')
        }
        foreach ($line in $output) {
            $lines.Add("    $line")
        }
    }
    return @($lines)
}

# --- Einde van het sysprep-lab ---

# De diagnosemodus na een mislukte stap (buildVm.continueAfterStepFailure): de pipeline draait de fase Mark, herstart de VM zoals bij het
# vastleggen (alleen als de fase Mark slaagde) en draait nog de stap rond het bouwaccount en de fase Capture van Prepare-Capture (met de
# labels diagnose-...), om te zien of sysprep als tijdelijk account werkt, en legt daarna niets vast: geen deallocate, geen generalize, geen
# imageversie en geen test-VM. De galleries hebben sloten; een versie is niet door de pipeline te verwijderen. Een mislukking van deze
# stappen wordt vastgelegd in plaats van dat ze de build stopt; een fout van de omgeving (ook een herstart die mislukt) breekt af.
function Invoke-VmDiagnoseCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object[]] $CaptureStep,

        [AllowEmptyCollection()]
        [object[]] $MarkStep = @(),

        # Het sysprep-lab (Parameters.LabSteps); $null zonder lab.
        [AllowNull()]
        [object] $Lab = $null
    )

    Write-SafeLine 'Diagnose: er is een stap mislukt. De pipeline draait de fase Mark, herstart de VM en draait nog de stap rond het bouwaccount en Prepare-Capture om te zien of sysprep werkt, maar legt niets vast: geen deallocate, geen generalize, geen imageversie en geen test-VM.'
    $marked = Invoke-VmMarkStep -Session $Session -MarkStep $MarkStep -AsDiagnose
    if ($marked) {
        Invoke-VmRestartBeforeCapture -Session $Session
    }
    Wait-VmMinimumAge -Session $Session
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'extensies-voor-sysprep' -Clock $Session.Clock -Action {
            Remove-VmForeignExtension -Session $Session -Stage 'voor sysprep' -FolderCheck fail
        })
    Invoke-VmDiagnoseCaptureStep -Session $Session -CaptureStep $CaptureStep -Lab $Lab
}

# De stappen van de fase Capture als diagnose (labels diagnose-...), gevolgd door de controle van het resultaat van Prepare-Capture en de
# controle van de extensies (alleen lezen). Ze legt niets vast. Een stap die met een afsluitcode faalt, komt als mislukt in de sessie
# (Invoke-VmGuardedStep) en stopt de diagnose niet. Dit is het tweede deel van Invoke-VmDiagnoseCapture, en wat Invoke-VmCapture draait
# voor de stappen die na een mislukte stap van de vastlegfase nog komen. Faalt de laatste stap met sysprep-timeout of sysprep-failed en heeft de
# configuratie een sysprep-lab (Lab), dan draait daarna het lab (Invoke-VmSysprepLab).
function Invoke-VmDiagnoseCaptureStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [AllowEmptyCollection()]
        [object[]] $CaptureStep = @(),

        [AllowNull()]
        [object] $Lab = $null
    )

    $answer = $null
    foreach ($step in $CaptureStep) {
        $answer = Invoke-VmGuardedStep -Session $Session -Step (ConvertTo-VmDiagnoseStep -Step $step) -MaxMinutes (Get-VmCaptureStepMinutes -Session $Session)
    }
    # Voor de controles hieronder: die voegen zelf stappen toe aan de sessie.
    $sysprepFailure = Get-VmSysprepFailure -Session $Session
    if ($null -ne $answer) {
        if (Test-VmCaptureReport -Output $answer.Output) {
            Write-SafeLine "Diagnose: sysprep klaar, de VM meldt $($script:VmCaptureImageState)."
        }
        else {
            $tail = @(Get-VmOutputTail -Text $answer.Output)
            foreach ($line in $tail) { Write-Host "  vm: $line" }
            $Session.StepResults.Add([pscustomobject]@{ Name = 'diagnose-prepare-capture-resultaat'; Outcome = 'mislukt'; ExitCode = '0'; Reason = ''; AfterFailure = $true; Tail = $tail })
            Write-SafeLine "Diagnose: Prepare-Capture.ps1 meldde niet RISE-CAPTURE met ok true en state $($script:VmCaptureImageState)."
        }
    }
    try {
        Assert-VmNoForeignExtension -Session $Session -Stage 'na Prepare-Capture, diagnose'
    }
    catch {
        $Session.StepResults.Add([pscustomobject]@{ Name = 'extensies-na-prepare-capture'; Outcome = 'mislukt'; ExitCode = ''; Reason = ''; AfterFailure = $true; Tail = @(Get-ShortText -Text $_.Exception.Message -MaxLength 220) })
        Write-SafeLine "Diagnose: $(Get-ShortText -Text $_.Exception.Message -MaxLength 300)"
    }
    if ($null -ne $Lab -and $null -ne $sysprepFailure) {
        $captureText = 'de gewone Capture'
        if ([string] $Session.CaptureStrategy -ne '') { $captureText = "de gewone Capture (strategie $([string] $Session.CaptureStrategy))" }
        $trigger = "$captureText faalde met $($sysprepFailure.Reason) (stap $($sysprepFailure.Step), $($sysprepFailure.Seconds) seconden). De pipeline draait eerst de diagnose-delen $(Get-VmLabDiagnosePartText -Lab $Lab) en daarna de strategieen $($Lab.Strategies -join ', ') van $($Lab.TimeoutMinutes) minuten, met na elke mislukte proef dezelfde delen. Er komt geen imageversie en geen test-VM."
        Invoke-VmSysprepLab -Session $Session -Lab $Lab -Trigger $trigger -CaptureFailure $sysprepFailure
    }
}

# Legt de bouw-VM vast, in deze volgorde: de fase Mark van Prepare-Capture.ps1 (Invoke-VmMarkStep: de markering waardoor de taak RISE First
# Boot bij de herstart niets doet), de VM herstarten (Invoke-VmRestartBeforeCapture: Prepare-Capture.ps1 weigert bij een openstaande
# herstart), wachten tot de VM minstens VmMinimumAgeMinutes bestaat, de extensies van het beleid weg (en de mappen ervan; de laatste
# verwijderronde), de stap rond het bouwaccount (het ingebouwde beheerdersaccount, RID 500, blijft staan; een gewoon lokaal account gaat
# weg) en de fase Capture van Prepare-Capture.ps1 (sysprep met een tijdelijk beheerdersaccount; de VM sluit zelf niet af), de extensies nog
# eens controleren (alleen lezen, via ARM: na sysprep schrijft de pipeline niets meer in de gast),
# de VM vrijgeven (deallocate), wachten op deallocated en generaliseren. Het bewijs dat sysprep klaar is, is de resultaatregel
# RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}. Dat de VM stilstaat, bewijst niets. Een regel WAARSCHUWING in
# de uitvoer van Prepare-Capture.ps1 (het profiel van het tijdelijke account blijft als losse map in het image staan; de eerste start
# van de examen-VM ruimt het op) is geen fout: het oordeel is de laatste RISE-CAPTURE-regel met de afsluitcode, en de waarschuwing komt
# in het log en de samenvatting (zie Invoke-VmScript).
# In de diagnosemodus (buildVm.continueAfterStepFailure) stopt een stap van deze fase die met een afsluitcode faalt de build niet: de
# overige stappen van de fase draaien als diagnose (Invoke-VmDiagnoseCaptureStep, labels diagnose-...), zodat dezelfde run ook laat zien of
# sysprep na de lockdown werkt, en daarna keert deze functie terug zonder deallocate, generalize en imageversie. Mislukt de fase Mark, dan
# komt de herstart niet meer (de markering ontbreekt) en volgen de wachttijd, de extensies en de stappen van de fase Capture als diagnose; de
# fase Capture faalt dan op build-marker-missing, en dat is zichtbaar. De aanroeper ziet in de sessie dat er een stap mislukte en laat de
# run mislukken. Buiten de diagnosemodus stopt de eerste mislukte stap de build.
function Invoke-VmCapture {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object[]] $CaptureStep,

        [AllowEmptyCollection()]
        [object[]] $MarkStep = @(),

        # Het sysprep-lab (Parameters.LabSteps); $null zonder lab. Alleen in de diagnosemodus, want de proeven leggen niets vast.
        [AllowNull()]
        [object] $Lab = $null
    )

    $marked = Invoke-VmMarkStep -Session $Session -MarkStep $MarkStep
    if ($marked) {
        Invoke-VmRestartBeforeCapture -Session $Session
    }
    Wait-VmMinimumAge -Session $Session
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'extensies-voor-sysprep' -Clock $Session.Clock -Action {
            Remove-VmForeignExtension -Session $Session -Stage 'voor sysprep' -FolderCheck fail
        })
    if (-not $marked) {
        Invoke-VmDiagnoseCaptureStep -Session $Session -CaptureStep $CaptureStep -Lab $Lab
        return
    }
    $answer = $null
    $steps = @($CaptureStep)
    for ($index = 0; $index -lt $steps.Count; $index++) {
        $answer = Invoke-VmGuardedStep -Session $Session -Step $steps[$index] -MaxMinutes (Get-VmCaptureStepMinutes -Session $Session) -NoContinue:(-not $Session.Diagnose)
        if ($null -eq $answer) {
            Write-SafeLine "Diagnose: de stap $($steps[$index]['name']) van de vastlegfase is mislukt. De pipeline draait de overige stappen van deze fase als diagnose (labels diagnose-...), maar legt niets vast: geen deallocate, geen generalize, geen imageversie en geen test-VM."
            Invoke-VmDiagnoseCaptureStep -Session $Session -CaptureStep @($steps | Select-Object -Skip ($index + 1)) -Lab $Lab
            return
        }
    }
    if (-not (Test-VmCaptureReport -Output $answer.Output)) {
        foreach ($line in @(Get-VmOutputTail -Text $answer.Output)) { Write-Host "  vm: $line" }
        throw "Prepare-Capture.ps1 meldde niet RISE-CAPTURE met ok true en state $($script:VmCaptureImageState): sysprep is niet klaar. Dat de VM stilstaat, is geen bewijs."
    }
    Write-SafeLine "Sysprep klaar: de VM meldt $($script:VmCaptureImageState)."
    Add-VmCaptureStrategyNote -Session $Session -Output $answer.Output

    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'extensies-na-prepare-capture' -Clock $Session.Clock -Action {
            Assert-VmNoForeignExtension -Session $Session -Stage 'na Prepare-Capture'
        })

    [void] (Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:VmDeallocateWaitMinutes -What 'vm deallocate')
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'vm-deallocate' -Clock $Session.Clock -Action {
            [void] (Invoke-AzSafe -Arguments @('vm', 'deallocate', '--resource-group', $Session.ResourceGroup, '--name', $Session.VmName, '--output', 'none') `
                    -Description 'bouw-VM vrijgeven (deallocate)')
            $minutes = Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:VmDeallocateWaitMinutes -What 'wachten op deallocated'
            $probe = {
                param($Where)
                $power = Get-AzVmPowerState -Session $Where
                [pscustomobject]@{ Done = ($power -eq 'PowerState/deallocated'); Value = $power }
            }
            $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($Session) -TimeoutSeconds ($minutes * 60) -IntervalSeconds 15 -Sleep $Session.Sleep -Clock $Session.Clock
            if ($wait.TimedOut) {
                throw "De bouw-VM stond na $minutes minuten niet op deallocated (power state: $(Get-SafeName -Value ([string] $wait.Value) -MaxLength 40))."
            }
        })
    [void] (Get-VmStepTimeoutMinutes -Session $Session -MaxMinutes $script:VmDeallocateWaitMinutes -What 'vm generalize')
    [void] (Invoke-TimedStep -Steps $Session.Timings -Name 'vm-generalize' -Clock $Session.Clock -Action {
            [void] (Invoke-AzSafe -Arguments @('vm', 'generalize', '--resource-group', $Session.ResourceGroup, '--name', $Session.VmName, '--output', 'none') `
                    -Description 'bouw-VM generaliseren')
        })
}

# --- De versies in de galleries ---

function Get-AzVmResourceId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $VmName,

        [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
    )

    return "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Compute/virtualMachines/$VmName"
}

function Get-AzImageVersionResourceId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Gallery,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [string] $Version,

        [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
    )

    return "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Compute/galleries/$Gallery/images/$ImageDefinition/versions/$Version"
}

# De staat van een versie in een gallery: provisioningState, de samengevatte replicatiestatus en de staat per regio.
function Get-AzImageVersionState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [Parameter(Mandatory)]
        [string] $Gallery,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [string] $Version
    )

    $answer = Invoke-AzSafe -Arguments @(
        'sig', 'image-version', 'show', '--resource-group', $ResourceGroup, '--gallery-name', $Gallery,
        '--gallery-image-definition', $ImageDefinition, '--gallery-image-version', $Version, '--expand', 'ReplicationStatus', '--output', 'json') `
        -AllowFailure -Quiet -Description 'staat van de imageversie lezen'
    if (-not $answer.Success) {
        return [pscustomobject]@{ Found = (-not [bool] $answer.NotFound); Provisioning = ''; Replication = ''; Regions = @{}; Readable = $false }
    }
    $document = ConvertFrom-AzJson -Raw $answer.Raw
    $replication = Get-AzObjectValue -InputObject $document -Name 'replicationStatus'
    $regions = @{}
    foreach ($entry in @(Get-AzObjectValue -InputObject $replication -Name 'summary')) {
        if ($null -eq $entry) { continue }
        $region = (([string] (Get-AzObjectValue -InputObject $entry -Name 'region')) -replace '\s', '').ToLowerInvariant()
        if ($region) {
            $regions[$region] = [string] (Get-AzObjectValue -InputObject $entry -Name 'state')
        }
    }
    return [pscustomobject]@{
        Found = $true
        Provisioning = [string] (Get-AzObjectValue -InputObject $document -Name 'provisioningState')
        Replication = [string] (Get-AzObjectValue -InputObject $replication -Name 'aggregatedState')
        Regions = $regions
        Readable = $true
    }
}

# Is de nieuwe versie klaar? Failed in de versie of in een regio is een eindstaat. Anders moet provisioningState Succeeded zijn en moet de
# replicatie van elke doelregio Completed zijn (of de samengevatte staat Completed, of meldt Azure helemaal geen replicatiestatus).
# Een bronversie (RequireReport: er wordt een kopie uit gemaakt) is strenger: elke doelregio moet uitdrukkelijk Completed melden. Geen
# replicatiestatus, of alleen een samenvatting zonder de regio's, is dan niet klaar en geen waarschuwing om mee door te gaan.
function Get-AzImageVersionVerdict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $State,

        [Parameter(Mandatory)]
        [string[]] $TargetRegion,

        [switch] $RequireReport
    )

    $regions = $State.Regions
    $anyFailed = ($State.Provisioning -eq 'Failed') -or ($State.Replication -eq 'Failed') -or (@($regions.Values | Where-Object { $_ -eq 'Failed' }).Count -gt 0)
    $targetsDone = $true
    foreach ($target in $TargetRegion) {
        $key = ($target -replace '\s', '').ToLowerInvariant()
        if (-not $regions.ContainsKey($key) -or $regions[$key] -ne 'Completed') { $targetsDone = $false }
    }
    $noReport = ($regions.Count -eq 0) -and ($State.Replication -eq '')
    $replicated = if ($RequireReport) {
        $regions.Count -gt 0 -and $targetsDone
    }
    else {
        ($regions.Count -gt 0 -and $targetsDone) -or ($State.Replication -eq 'Completed') -or $noReport
    }
    return [pscustomobject]@{
        Failed = $anyFailed
        Done = $anyFailed -or ($State.Provisioning -eq 'Succeeded' -and $replicated)
        Ok = (-not $anyFailed) -and $State.Provisioning -eq 'Succeeded' -and $replicated
        NotReported = $noReport
    }
}

# Wacht tot een nieuwe versie in een gallery Succeeded is en naar elke doelregio gerepliceerd (zie Get-AzImageVersionVerdict).
function Wait-AzImageVersionCreated {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Gallery,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [string] $Version,

        [Parameter(Mandatory)]
        [string[]] $TargetRegion,

        [Parameter(Mandatory)]
        [int] $TimeoutMinutes,

        [switch] $RequireReport,

        [int] $IntervalSeconds = 30,

        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },

        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $probe = {
        param($Where, $Definition, $Number, $Targets, $Strict)
        $read = Get-AzImageVersionState -ResourceGroup $Where.resourceGroup -Gallery $Where.name -ImageDefinition $Definition -Version $Number
        $verdict = Get-AzImageVersionVerdict -State $read -TargetRegion $Targets -RequireReport:([bool] $Strict)
        [pscustomobject]@{ Done = $verdict.Done; Value = [pscustomobject]@{ State = $read; Verdict = $verdict } }
    }
    $wait = Invoke-WithPolling -Probe $probe -ProbeArgument @($Gallery, $ImageDefinition, $Version, $TargetRegion, $RequireReport.IsPresent) `
        -TimeoutSeconds ($TimeoutMinutes * 60) -IntervalSeconds $IntervalSeconds -Sleep $Sleep -Clock $Clock
    $state = $wait.Value.State
    $verdict = $wait.Value.Verdict
    $regionText = (@($state.Regions.GetEnumerator() | Sort-Object Name | ForEach-Object { "$(Get-SafeName -Value ([string] $_.Name) -MaxLength 30) $(Get-SafeName -Value ([string] $_.Value) -MaxLength 20)" }) -join ', ')
    return [pscustomobject]@{
        Ok = (-not $wait.TimedOut) -and $verdict.Ok
        TimedOut = $wait.TimedOut
        Provisioning = if ($state.Provisioning) { $state.Provisioning } else { 'onbekend' }
        Replication = $state.Replication
        RegionText = $regionText
        NotReported = $verdict.NotReported
        WaitedSeconds = $wait.WaitedSeconds
    }
}

# Maakt de versie in elke gallery en wacht op elke versie. De eerste gallery komt uit de bouw-VM (--virtual-machine); de regio van die VM
# staat in --target-regions (Learn: de thuisregio van de bron moet erin). De tweede gallery wordt pas gekopieerd als de eerste versie klaar
# is en naar elke doelregio gerepliceerd, uit die eerste versie (--image-version, met --replication-mode Full); er lopen nooit twee captures
# van de VM tegelijk. Learn (Create an image definition and image version): de regio of de replica van de bronversie en de doelregio moeten
# dezelfde zijn. Daarom krijgt de eerste versie in --target-regions ook de location en de doelregio's van elke latere gallery, elk met een
# replica, en kopieert de pipeline pas als elke doelregio van de eerste versie uitdrukkelijk Completed meldt. Geen replicatiestatus voor die
# bronversie is niet klaar. Elke versie krijgt excludeFromLatest tot de tests hem goedkeuren: de test-VM gebruikt de resource-ID van de
# versie, nooit latest. Het resultaat heeft per gallery dezelfde velden als Get-ImageBuildResult van de bouwmethode aib.
function New-VmImageVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [object] $Parameters,

        [Parameter(Mandatory)]
        [string] $ImageDefinition,

        [Parameter(Mandatory)]
        [bool] $ExcludeFromLatest,

        [Parameter(Mandatory)]
        [int] $WaitMinutes,

        # Hier komt elke versie in zodra hij is begonnen, zodat de aanroeper ook na een fout ziet wat er al in een gallery staat.
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Sink
    )

    $version = [string] $Parameters.ImageVersion
    $firstId = $null
    $index = 0
    $galleries = @($Parameters.TargetGalleries)
    foreach ($gallery in $galleries) {
        $index++
        $galleryConfig = @($Parameters.Galleries)[$index - 1]
        $regionNames = [System.Collections.Generic.List[string]]::new()
        $regions = [System.Collections.Generic.List[string]]::new()
        foreach ($target in @($gallery.targetRegions)) {
            $regionNames.Add([string] $target.name)
            $regions.Add("$($target.name)=$($target.replicaCount)")
        }
        $location = [string] @($galleryConfig.Parameters.location)[0]
        if ($index -eq 1 -and $regionNames -notcontains $Session.Location) {
            throw "De doelregio's van gallery $($gallery.name) bevatten de regio van de bouw-VM ($($Session.Location)) niet. Learn: de thuisregio van de bron moet in --target-regions staan."
        }
        $extraRegions = [System.Collections.Generic.List[string]]::new()
        $isSource = ($index -eq 1) -and ($galleries.Count -gt 1)
        if ($index -eq 1) {
            for ($next = 1; $next -lt $galleries.Count; $next++) {
                $laterLocation = [string] @(@($Parameters.Galleries)[$next].Parameters.location)[0]
                $wanted = @($laterLocation) + @(@($galleries[$next].targetRegions) | ForEach-Object { [string] $_.name })
                foreach ($name in $wanted) {
                    $known = @($regionNames | Where-Object { ($_ -replace '\s', '') -ieq ($name -replace '\s', '') })
                    if ($name -ne '' -and $known.Count -eq 0) {
                        $regionNames.Add($name)
                        $regions.Add("$name=1")
                        $extraRegions.Add($name)
                    }
                }
            }
        }
        $source = if ($index -eq 1) {
            @('--virtual-machine', (Get-AzVmResourceId -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName))
        }
        else {
            @('--image-version', $firstId, '--replication-mode', 'Full')
        }
        $arguments = @(
            'sig', 'image-version', 'create', '--resource-group', [string] $gallery.resourceGroup, '--gallery-name', [string] $gallery.name,
            '--gallery-image-definition', $ImageDefinition, '--gallery-image-version', $version, '--location', $location) + $source + @(
            '--target-regions') + @($regions) + @(
            '--exclude-from-latest', $(if ($ExcludeFromLatest) { 'true' } else { 'false' })) + (ConvertTo-AzTagArgument -Tags $Parameters.ArtifactTags) + @(
            '--no-wait', '--output', 'none')
        $entry = [ordered]@{ Gallery = [string] $gallery.name; ResourceGroup = [string] $gallery.resourceGroup; Version = $version; State = 'niet gemaakt'; Ok = $false }
        $targetNames = @($regionNames)
        $create = Invoke-TimedStep -Steps $Session.Timings -Name "versie-$($gallery.name)" -Clock $Session.Clock -Action {
            $started = Invoke-AzSafe -Arguments $arguments -AllowFailure -Quiet -Description "versie $version maken in gallery $($gallery.name)"
            if (-not $started.Success) {
                return [pscustomobject]@{ Started = $false; Message = $started.SafeError; Wait = $null }
            }
            $remainingBuild = [math]::Max(0.0, ($Session.BuildDeadlineUtc - (& $Session.Clock)).TotalMinutes)
            $limit = [int] [math]::Floor([math]::Max(1.0, [math]::Max([double] $WaitMinutes, $remainingBuild + $script:BuildWaitMarginMinutes)))
            $run = Get-RunRemainingMinutes -Clock $Session.Clock
            if ($null -ne $run) { $limit = [math]::Max(1, [math]::Min($limit, [int] [math]::Floor($run))) }
            $waited = Wait-AzImageVersionCreated -Gallery $gallery -ImageDefinition $ImageDefinition -Version $version -TargetRegion $targetNames `
                -TimeoutMinutes $limit -RequireReport:$isSource -Sleep $Session.Sleep -Clock $Session.Clock
            return [pscustomobject]@{ Started = $true; Message = ''; Wait = $waited }
        }
        if (-not $create.Started) {
            $entry.State = 'niet gestart'
            $Sink.Add([pscustomobject]$entry)
            throw "De versie $version in gallery $($gallery.name) kon niet worden gemaakt: $($create.Message)"
        }
        $entry.Version = $version
        $entry.State = $create.Wait.Provisioning
        $entry.Ok = $create.Wait.Ok
        $Sink.Add([pscustomobject]$entry)
        if (-not $create.Wait.Ok) {
            $why = if ($create.Wait.TimedOut) {
                $report = if ($isSource -and $create.Wait.NotReported) { ' Azure meldde geen replicatiestatus; zonder die status kopieert de pipeline niet, want elke doelregio van de bronversie moet uitdrukkelijk Completed zijn.' } elseif ($isSource) { " Staat per regio: $($create.Wait.RegionText)." } else { '' }
                "niet klaar binnen de wachttijd (de pipeline kan een versie niet annuleren; kijk in de Azure-portal).$report"
            }
            else {
                "staat $($create.Wait.Provisioning), replicatie $(Get-SafeName -Value $create.Wait.Replication -MaxLength 40)"
            }
            throw "De versie $version in gallery $($gallery.name) is niet gelukt: $($why.TrimEnd('.'))."
        }
        if ($create.Wait.NotReported) {
            $Session.Warnings.Add("Azure meldde geen replicatiestatus voor versie $version in gallery $($gallery.name); de staat Succeeded is hier het enige bewijs.")
        }
        Write-SafeLine "Versie $version in gallery $($gallery.name): $($create.Wait.Provisioning) en gerepliceerd naar $($targetNames -join ', ') (na $($create.Wait.WaitedSeconds) seconden wachten)."
        if ($extraRegions.Count -gt 0) {
            $Session.Notes.Add("Versie $version in gallery $($gallery.name) heeft een extra replica (1) in $($extraRegions -join ', '): de regio of replica van de bronversie moet dezelfde zijn als de doelregio van de kopie (Learn). De kopie naar de volgende gallery begon pas toen elke doelregio van deze versie Completed meldde.")
        }
        if ($index -eq 1) {
            $firstId = Get-AzImageVersionResourceId -ResourceGroup ([string] $gallery.resourceGroup) -Gallery ([string] $gallery.name) -ImageDefinition $ImageDefinition -Version $version
        }
    }
}

# De exacte versie van de Marketplace-image, zoals de dienst die voor de gevraagde versie (latest of een vaste) geeft. De image moet
# uitdrukkelijk Gen2 zijn: een lege waarde van hyperVGeneration is een fout (fail closed), geen reden om door te gaan.
function Get-MarketplaceImageVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Windows,

        [Parameter(Mandatory)]
        [string] $Location
    )

    $urn = "$($Windows.publisher):$($Windows.offer):$($Windows.sku):$($Windows.version)"
    $answer = Invoke-AzSafe -Arguments @('vm', 'image', 'show', '--location', $Location, '--urn', $urn, '--query', '{name:name,generation:hyperVGeneration}', '--output', 'json') `
        -AllowFailure -Quiet -Description 'exacte versie van de Marketplace-image lezen'
    if (-not $answer.Success) {
        throw "De exacte versie van de Marketplace-image is niet te lezen: $($answer.SafeError)"
    }
    $document = ConvertFrom-AzJson -Raw $answer.Raw
    $version = [string] (Get-AzObjectValue -InputObject $document -Name 'name')
    if ($version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'De Marketplace gaf geen exacte versie in de vorm 26200.1234.5678.'
    }
    $generation = [string] (Get-AzObjectValue -InputObject $document -Name 'generation')
    if ($generation -cne 'V2') {
        $shown = if ($generation -eq '') { 'niet gemeld' } else { Get-SafeName -Value $generation -MaxLength 10 }
        throw "De Marketplace-image is niet uitdrukkelijk Gen2 (hyperVGeneration: $shown). De bouw-VM en de imagedefinitie zijn Gen2, en een lege waarde telt niet als Gen2."
    }
    return $version
}

# --- De hele build op de bouw-VM ---

# Maakt de bouw-VM, voert de stappen uit, legt de VM vast in de galleries en verwijdert de VM weer (ook na een fout). Facts is de
# lijst met feiten voor de samenvatting van de orchestrator; deze functie vult SourceExactVersion, BuildStarted, RunState, RunSubState,
# DurationMinutes, BuildNetworkMinutes, BuildSteps, BuildNotes, StepResults, Measured, MarkOutput, CaptureOutput, SysprepLab (het record van het
# sysprep-lab, $null als het niet draaide), Warnings en Versions. Het resultaat is de lijst met versies, per gallery.
function Invoke-VmImageBuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context,

        [Parameter(Mandatory)]
        [object] $Preflight,

        [Parameter(Mandatory)]
        [object] $Parameters,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Facts
    )

    $config = $Preflight.Config
    $group = [string] $Parameters.RunResourceGroup
    $vmName = $script:BuildVmName
    $clock = $Context.Clock
    $Facts.RunState = 'bouwen'
    $Facts.RunSubState = 'voorbereiding'

    $sourceVersion = Get-MarketplaceImageVersion -Windows $config.windows -Location $Parameters.Location
    $Facts.SourceExactVersion = $sourceVersion
    Write-SafeLine "Windows-bron: $($config.windows.publisher):$($config.windows.offer):$($config.windows.sku), exacte versie $sourceVersion (gevraagd: $($config.windows.version))."

    $secret = New-TestVmPassword
    Register-AzSafeSecret -Value $secret
    $tags = [ordered]@{}
    foreach ($key in $Parameters.RunResourceGroupTags.Keys) { $tags[$key] = $Parameters.RunResourceGroupTags[$key] }
    $tags['rise-source-version'] = $sourceVersion
    $artifactTags = [ordered]@{}
    foreach ($key in $Parameters.ArtifactTags.Keys) { $artifactTags[$key] = $Parameters.ArtifactTags[$key] }
    $artifactTags['rise-source-version'] = $sourceVersion
    $Parameters.ArtifactTags = $artifactTags
    $vmParameters = New-BuildVmParameters -Config $config -Tags $tags -SourceVersion $sourceVersion -AdminPassword $secret
    $deployment = "rise-buildvm-$($Context.RunId)"
    # Eerst valideren: validate maakt niets, dus een sjabloonfout stopt hier en er is nog geen VM.
    [void] (Test-AzDeploymentTemplate -ResourceGroup $group -Name $deployment -TemplateFile $Preflight.Compiled['build-vm'] `
            -Parameters $vmParameters -WorkDirectory $Context.WorkDirectory -RemoveParameterFile)

    $started = & $clock
    $diagnose = ((Get-OptionalProperty -InputObject $config.buildVm -Name 'continueAfterStepFailure' -Default $false) -eq $true)
    # De wachttijd op sysprep en het sysprep-lab (buildVm.sysprepTimeoutMinutes en buildVm.sysprepLab, zie New-ImageBuildParameters).
    $sysprepMinutes = 0
    $configuredMinutes = Get-OptionalProperty -InputObject $Parameters -Name 'SysprepTimeoutMinutes'
    if ($null -ne $configuredMinutes) { $sysprepMinutes = [int] $configuredMinutes }
    $lab = Get-OptionalProperty -InputObject $Parameters -Name 'LabSteps'
    $control = ($null -ne $lab -and $lab.Control -eq $true)
    # De strategie van de gewone Capture (buildVm.sysprepStrategy). In de controlerun is er geen gewone Capture.
    $captureStrategy = [string] (Get-OptionalProperty -InputObject $Parameters -Name 'CaptureStrategy' -Default '')
    $session = New-VmBuildSession -ResourceGroup $group -VmName $vmName -Location $Parameters.Location -WorkDirectory $Context.WorkDirectory `
        -BuildDeadlineUtc $started.AddMinutes($Parameters.BuildTimeoutMinutes) -BuildTimeoutMinutes $Parameters.BuildTimeoutMinutes `
        -Sleep $Context.Sleep -Clock $clock -Diagnose $diagnose -SysprepTimeoutMinutes $sysprepMinutes -CaptureStrategy $captureStrategy
    $Facts.BuildStarted = $true
    if ($diagnose) {
        $session.Notes.Add('Diagnosemodus (buildVm.continueAfterStepFailure): een stap die mislukt, stopt de build niet. Er komt dan nooit een imageversie en nooit een test-VM.')
        Write-SafeLine 'Diagnosemodus aan (buildVm.continueAfterStepFailure): een mislukte stap stopt de build niet; er komt dan geen imageversie en geen test-VM.'
    }
    if ($captureStrategy -ne '' -and -not $control) {
        $session.Notes.Add("Sysprep draait in de gewone Capture met de strategie $captureStrategy (buildVm.sysprepStrategy; de productieset is $($script:SysprepProductionStrategies -join ', ')). Er is geen keten: na een gestarte sysprep die mislukt of verloopt is de VM onbruikbaar, dus de pipeline probeert nooit een tweede strategie; het sysprep-lab (buildVm.sysprepLab) is alleen diagnose.")
        Write-SafeLine "Sysprep draait in de gewone Capture met de strategie $captureStrategy (buildVm.sysprepStrategy)."
        $strategyMeasurement = Get-SysprepStrategyMeasurement -Strategy $captureStrategy
        if ($strategyMeasurement -ne '') {
            $session.Notes.Add($strategyMeasurement)
            Write-SafeLine $strategyMeasurement
        }
    }
    if ($sysprepMinutes -gt 0) {
        $session.Notes.Add("Sysprep wacht hoogstens $sysprepMinutes minuten (buildVm.sysprepTimeoutMinutes); de stap prepare-capture krijgt hoogstens $(Get-VmCaptureStepMinutes -Session $session) minuten.")
    }
    $versionSink = [System.Collections.Generic.List[object]]::new()
    try {
        $Facts.RunSubState = 'bouw-VM maken'
        [void] (Invoke-TimedStep -Steps $session.Timings -Name 'bouw-vm-maken' -Clock $clock -Action {
                Invoke-AzDeployment -ResourceGroup $group -Name $deployment -TemplateFile $Preflight.Compiled['build-vm'] `
                    -Parameters $vmParameters -WorkDirectory $Context.WorkDirectory -RemoveParameterFile
            })
        # Vanaf hier bestaat de bouw-VM. De laatste verwijderronde voor sysprep wacht tot hij minstens VmMinimumAgeMinutes oud is.
        $session.VmCreatedUtc = & $clock
        [void] (Assert-VmStandardSecurity -Session $session)
        $Facts.RunSubState = 'vm-agent'
        $agentMinutes = Get-VmStepTimeoutMinutes -Session $session -MaxMinutes $script:AgentTimeoutMinutes -What 'wachten op de VM-agent'
        $agent = Invoke-TimedStep -Steps $session.Timings -Name 'vm-agent' -Clock $clock -Action {
            Wait-AzVmAgentReady -ResourceGroup $group -VmName $vmName -TimeoutMinutes $agentMinutes -Sleep $Context.Sleep -Clock $clock
        }
        if (-not $agent.Ready) {
            throw "De VM-agent van de bouw-VM was na $agentMinutes minuten niet Ready (laatste status: $($agent.Status))."
        }
        $Facts.RunSubState = 'boottijd'
        $session.BootTime = Invoke-TimedStep -Steps $session.Timings -Name 'boottijd-vastleggen' -Clock $clock -Action {
            Get-VmBootTime -Session $session
        }

        # De controlerun van het sysprep-lab slaat alle bouwstappen over behalve verify-windows-build: de VM blijft kaal.
        $buildSteps = @($Parameters.Steps)
        if ($control) {
            $buildSteps = @($buildSteps | Where-Object { [string] $_['name'] -eq 'verify-windows-build' })
            $session.Notes.Add('Controlerun (buildVm.sysprepLab.control): alle bouwstappen zijn overgeslagen behalve verify-windows-build; ook de fase Mark en de gewone Capture vervallen.')
            Write-SafeLine "Controlerun (buildVm.sysprepLab.control): de bouwstappen zijn overgeslagen; alleen $((@($buildSteps | ForEach-Object { [string] $_['name'] }) -join ', ')) draait."
        }
        foreach ($step in $buildSteps) {
            $Facts.RunSubState = [string] $step['name']
            if ([string] $step['name'] -eq 'file-install-payload') {
                [void] (Invoke-TimedStep -Steps $session.Timings -Name 'extensies-voor-de-pakketten' -Clock $clock -Action {
                        Remove-VmForeignExtension -Session $session -Stage 'voor de pakketten' -FolderCheck warn
                    })
            }
            [void] (Invoke-VmGuardedStep -Session $session -Step $step)
        }

        $failedSteps = @($session.StepResults | Where-Object { $_.Outcome -eq 'mislukt' })
        if ($control) {
            $Facts.RunSubState = 'sysprep-lab (controle)'
            Invoke-VmLabControl -Session $session -CaptureStep @($Parameters.CaptureSteps) -Lab $lab
        }
        elseif ($failedSteps.Count -gt 0) {
            # Alleen in de diagnosemodus: anders had de eerste mislukte stap de build al gestopt.
            $Facts.RunSubState = 'diagnose'
            Invoke-VmDiagnoseCapture -Session $session -CaptureStep @($Parameters.CaptureSteps) -MarkStep @($Parameters.MarkSteps) -Lab $lab
        }
        else {
            $Facts.RunSubState = 'vastleggen'
            Invoke-VmCapture -Session $session -CaptureStep @($Parameters.CaptureSteps) -MarkStep @($Parameters.MarkSteps) -Lab $lab
        }
        # In de diagnosemodus legt Invoke-VmCapture niets vast als een stap van de vastlegfase mislukte; de run mislukt dan met alle
        # mislukte stappen, net als na een mislukte stap eerder in de build. Heeft het sysprep-lab gedraaid, dan mislukt de run altijd, ook als
        # er geen stap mislukte (een geslaagde proef van het lab of de controlerun): de VM is dan wel door sysprep gehaald maar nooit vastgelegd.
        $failedSteps = @($session.StepResults | Where-Object { $_.Outcome -eq 'mislukt' })
        if ($failedSteps.Count -gt 0 -or $null -ne $session.Lab) {
            $Facts.RunSubState = 'diagnose'
            $labText = ''
            if ($null -ne $session.Lab) {
                if ($session.Lab.Success -ne '') { $labText = " Sysprep lukte met strategie $($session.Lab.Success) (sysprep-lab)." }
                else { $labText = ' Sysprep lukte met geen enkele strategie van het sysprep-lab.' }
            }
            if ($failedSteps.Count -gt 0) {
                throw "De build mislukte in $($failedSteps.Count) stap(pen): $((@($failedSteps | ForEach-Object { $_.Name }) -join ', ')). Er is geen imageversie gemaakt en er komt geen test-VM (diagnosemodus, buildVm.continueAfterStepFailure).$labText"
            }
            throw "De build is een diagnoserun van het sysprep-lab (buildVm.sysprepLab) en mislukt altijd.$labText Er is geen imageversie gemaakt en er komt geen test-VM (diagnosemodus, buildVm.continueAfterStepFailure)."
        }
        $Facts.RunSubState = 'versies in de galleries'
        [void] (New-VmImageVersion -Session $session -Parameters $Parameters -ImageDefinition $config.imageDefinition `
                -ExcludeFromLatest $true -WaitMinutes $script:ReplicationTimeoutMinutes -Sink $versionSink)
        $Facts.RunState = 'Succeeded'
        $Facts.RunSubState = ''
    }
    catch {
        if ($Facts.RunState -eq 'bouwen') { $Facts.RunState = 'Failed' }
        throw
    }
    finally {
        $Facts.Versions = @($versionSink)
        $Facts.BuildSteps = @($session.Timings)
        $Facts.StepResults = @($session.StepResults)
        $Facts.Measured = @($session.Measured)
        $Facts.MarkOutput = @($session.MarkOutput)
        $Facts.CaptureOutput = @($session.CaptureOutput)
        $Facts.SysprepLab = $session.Lab
        $session.Notes.Add("Run Commands: $($session.Counter), elk na het lezen verwijderd; het grootste script was $($session.LargestScript) tekens.")
        $Facts.BuildNotes = @($session.Notes)
        $Facts.Warnings = @($Facts.Warnings) + @($session.Warnings)
        # De bouw-VM gaat weg, ook na een fout: de VM en zijn schijf kosten geld en de opruimstap volgt pas daarna.
        $removed = Remove-AzVirtualMachine -ResourceGroup $group -Name $vmName
        if (-not $removed) {
            $later = if ([string] (Get-OptionalProperty -InputObject $Context -Name 'BuildResourceGroup' -Default '') -ne '') { 'maakt de vaste bouwgroep leeg' } else { 'verwijdert de groep van de run' }
            $Facts.Warnings = @($Facts.Warnings) + "De bouw-VM is niet expliciet verwijderd; de opruimstap $later."
        }
        $minutes = [math]::Round(((& $clock) - $started).TotalMinutes, 1)
        $Facts.DurationMinutes = $minutes
        $Facts.BuildNetworkMinutes = $minutes
    }
    return @($versionSink)
}
