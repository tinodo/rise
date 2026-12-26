Set-StrictMode -Version Latest

# De foutinjectie van mode test (postBuild.experiment): een UITWENDIGE injectie om de toestand van een trage test-VM na te bootsen, met een Run Command op de test-VM. Aanleiding: AppLocker handhaafde op sommige test-VM's niet
# (vm-maken 2,1 tot 2,7 minuten) en op andere wel (1,1 tot 1,2 minuten), en 12 van 12 volgden dat patroon; een trage VM laat zich niet op commando vangen. Met de injectie kunnen de zelfcontrole van de eerste start van
# het image en de herstel- en diagnoseladder van de kanarie (CanaryLadder.Lib.ps1) op elke gewenste run getest worden. Er zit niets in het image: een bestand dat handhaving uitzet hoort niet in een beveiligd image.
#   appid-prestart   direct nadat de VM-agent antwoordt, voor het veiligheidsnet en voor de extensie van de Entra-join (dus ruim voor apply-profile): sc.exe start appidsvc, wachten tot de dienst RUNNING is en de tijd en de uitvoer
#                    vastleggen. Hypothese (NIET gemeten): in trage VM's start de dienst rond de start van de eerste-start-taak en pakt dan het beleid in apply-profile niet op. Verwacht bij een bevestiging: de kanarie blokkeert
#                    nooit en er is GEEN 8001 tijdens apply-profile.
#   appid-disabled   na de geslaagde eerste start en voor de herstart: sc.exe config appidsvc start= disabled en sc.exe stop appidsvc. Verwacht: na de herstart handhaaft AppLocker niet; de zelfcontrole van de eerste start moet
#                    dat melden en (zodra ze bestaat) herstellen of ready=false geven.
#   appid-meting     als LAATSTE stap van de test (na de herstart, de probe, de aanvalstest en de eindstand): de meting van de eigenaar van de payload (runcommand\Run-AppIdMeasurement.ps1) van AppIDSvc midden in een examen:
#                    stoppen, herstarten, sc failure en crash. Geen foutinjectie om iets na te bootsen maar een meting met vier vragen (AppLocker open bij een gestopte dienst, doorlopende handhaving na een herstart, de rechten
#                    van een gewone gebruiker, de herstelacties); zie AppIdMeasurement.Lib.ps1.
#   knop-proef       als LAATSTE stap van de test: de PROEF van de herstelknop van de gehandhaafde variant zelf, zonder gehandhaafd beleid: de knop (dezelfde taken: RISE-Variant-Recovery met CiTool --update-policy naar een auditkopie
#                    met een hogere versie van een al aanwezig auditbeleid, en RISE-Variant-Restart met shutdown /r /f /t 120 los van CiTool, plus de waarnemer die knob.log schrijft) gaat na 4 minuten af en de pipeline leest
#                    daarna of ze afging, de afsluitcodes van CiTool (uit de geschiedenis van Taakplanner), of er een herstart kwam, of de VM terugkwam, wat de waarnemer zag en welke versie van het beleid na het herstel actief is;
#                    zie ButtonProof.Lib.ps1.
# Alleen mode test, alleen in een eigen configuratie, nooit bij een bouw of een controle (de preflight weigert de sleutel). De samenvatting zegt bovenaan 'EXPERIMENT: foutinjectie <naam>; de test telt nooit als
# geslaagd' en de test van de VM slaagt nooit (Get-ExperimentProblem). De pipeline beoordeelt de uitkomst niet als bewijs: de sectie zegt wat de VM deed en wat de test daarna mat, naast de verwachting; wat niet gemeten is,
# staat als NIET gemeten. Het script (runcommand\Run-AppIdExperiment.ps1) verandert alleen de dienst Application Identity en nooit het beleid.

$script:ExperimentAttempts = 2
$script:ExperimentRetrySeconds = 10
$script:ExperimentTimeoutSeconds = 180
$script:ExperimentLineLength = 300

# De definities: het uitbreidingspunt. Een experiment is een regel in deze tabel, een naam in de enum postBuild.experiment van image-config.schema.json, een eigen configuratie
# image/config/rise-smoke-deny-<naam>.json en een script in runcommand; de rest van de pipeline (de preflight, de teststap, de samenvatting) leest alleen deze tabel, en Test-BuildExperiment.ps1 bewaakt dat de vier
# bij elkaar passen. Een regel heeft:
#   Script    het script in runcommand dat Run Command draait, met het voorvoegsel $RiseExperimentName; het schrijft 'EXPERIMENT begin <naam>' en als laatste regel RISE-EXPERIMENT {"ok":true,"name":"<naam>",...}
#   Phase     prestart (direct nadat de VM-agent antwoordt, voor het veiligheidsnet en de extensie van de Entra-join), after-first-start (na de geslaagde eerste start en de overlay, voor de herstart) of after-restart (als
#             LAATSTE stap van de test: na de herstart, de probe, de aanvalstest, de lagen, de eindstand en de herstelladder, voor het oordeel; voor een experiment dat de VM verandert of lang duurt)
#   Step      de naam van de stap in het resultaat en in de duur per stap
#   Fields    de velden van de resultaatregel naast ok en name: Type int (met Min), bool, word (een woord van sc.exe in hoofdletters) of token (een korte naam in kleine letters)
#   Announce  de tweede helft van de regel in het log van de preflight ('De pipeline ...')
#   What      wat de injectie deed, voor de regel 'Wat' van de sectie
#   Expected  de verwachting naast de meting
#   Effect    { param($Data, $Experiment) } geeft applied, already, partial of failed (zonder Effect: applied)
#   Outcome   { param($Effect, $Data, $Experiment) } geeft de uitkomst in een zin (zonder Outcome: de velden van de resultaatregel)
#   Compare   { param($Result, $Pattern) } geeft @{ Measured = <tekst>; Checks = @(match, contradict of unknown, ...) } en eventueel Verdict (een eigen oordeel): wat de test mat, naast de verwachting (zonder Compare: NIET vast te stellen)
# Optioneel, voor een experiment dat zijn eigen uitvoering en sectie heeft (appid-meting):
#   Run       { param($Session, $Name, $Context) } draait het experiment en geeft een object in de vorm van Invoke-AppIdExperiment (zonder Run: de Run Command met RISE-EXPERIMENT, twee pogingen); Context is de context van de teststap
#   Section   { param($Result, $Experiment) } geeft de regels van de sectie na de uitkomst (zonder Section: de regels van de VM in een blok)
#   Noun      het woord in de waarschuwing (standaard 'foutinjectie'); het kader bovenaan blijft 'EXPERIMENT: foutinjectie <naam>'
#   Consequence  de zin achter de waarschuwing (standaard: wat de rest van de test meet, is NIET de beoogde toestand van een trage VM)
#   Closing   de slotregel van de sectie (standaard: de verwijzing naar de secties over AppLocker)
$script:ExperimentDefinitions = [ordered]@{
    'appid-prestart' = @{
        Script = 'Run-AppIdExperiment.ps1'
        Phase = 'prestart'
        Step = 'experiment-prestart'
        Fields = @(
            @{ Name = 'startExit'; Type = 'int'; Min = -1 }
            @{ Name = 'seconds'; Type = 'int'; Min = 0 }
            @{ Name = 'reached'; Type = 'bool' }
            @{ Name = 'before'; Type = 'word' }
            @{ Name = 'state'; Type = 'word' }
        )
        Announce = 'start op de test-VM direct nadat de VM-agent antwoordt de dienst Application Identity (voor het veiligheidsnet en de Entra-join, dus ruim voor apply-profile)'
        What = 'direct nadat de VM-agent antwoordde, in dezelfde stap en voor het veiligheidsnet en de extensie van de Entra-join (dus ruim voor apply-profile), startte de pipeline met Run Command de dienst Application Identity (`sc.exe start appidsvc`) en wachtte tot hij RUNNING was. Het bootst na wat de eigenaar vermoedt dat er in een trage VM gebeurt: de dienst start rond de start van de eerste-start-taak en pakt het beleid in apply-profile dan niet op (volgens de metingen van de eigenaar in eerdere runs: 8001 in trage VM''s -19 s en +15 s, in snelle +57 tot +76 s na het begin van de eerste-start-taak). De hypothese is NIET gemeten.'
        Expected = 'Verwacht bij een bevestiging van de hypothese: de kanarie blokkeert nooit en er is GEEN 8001 tijdens apply-profile.'
        Effect = {
            param($Data)
            if ([string] $Data.before -ceq 'RUNNING') { return 'already' }
            if ($Data.reached -eq $true -and [string] $Data.state -ceq 'RUNNING') { return 'applied' }
            return 'failed'
        }
        Outcome = {
            param($Effect, $Data)
            switch ($Effect) {
                'applied' { return "uitgevoerd: sc start appidsvc gaf afsluitcode $($Data.startExit); de dienst was voor het starten $($Data.before) en was na $($Data.seconds) s $($Data.state)" }
                'already' { return "GEEN EFFECT: de dienst draaide al voor het starten (toestand $($Data.before); sc start gaf afsluitcode $($Data.startExit)), dus de injectie veranderde niets" }
                default { return "MISLUKT: na $($Data.seconds) s was de dienst $($Data.state) (voor het starten $($Data.before); sc start gaf afsluitcode $($Data.startExit))" }
            }
        }
        Compare = {
            param($Result, $Pattern)
            $canary = Get-ExperimentCanaryCheck -Pattern $Pattern
            $fact = $Pattern.Fact
            $applyText = "8001 tijdens apply-profile NIET vast te stellen ($($fact.ApplyReason))"
            $applyCheck = 'unknown'
            if ($fact.ApplyState -eq 'read') { $applyText = "$($fact.ApplyCount) keer 8001 tijdens apply-profile"; $applyCheck = 'contradict' }
            elseif ($fact.ApplyState -eq 'none') { $applyText = '0 keer 8001 tijdens apply-profile'; $applyCheck = 'match' }
            return @{ Measured = "$($canary.Text); $applyText."; Checks = @($canary.Check, $applyCheck) }
        }
    }
    'appid-disabled' = @{
        Script = 'Run-AppIdExperiment.ps1'
        Phase = 'after-first-start'
        Step = 'experiment-uitzetten'
        Fields = @(
            @{ Name = 'configExit'; Type = 'int'; Min = -1 }
            @{ Name = 'stopExit'; Type = 'int'; Min = -1 }
            @{ Name = 'seconds'; Type = 'int'; Min = 0 }
            @{ Name = 'stopped'; Type = 'bool' }
            @{ Name = 'before'; Type = 'word' }
            @{ Name = 'state'; Type = 'word' }
            @{ Name = 'startType'; Type = 'word' }
        )
        Announce = 'zet op de test-VM na de geslaagde eerste start en voor de herstart de dienst Application Identity op disabled en stopt hem'
        What = 'na de geslaagde eerste start en voor de herstart zette de pipeline met Run Command het starttype van de dienst Application Identity op disabled (`sc.exe config appidsvc start= disabled`) en stopte de dienst (`sc.exe stop appidsvc`). Het test de detectie en fail-closed: na de herstart handhaaft AppLocker dan niet, en de zelfcontrole van de eerste start moet dat melden en (zodra ze bestaat) herstellen of ready=false geven.'
        Expected = 'Verwacht: na de herstart handhaaft AppLocker niet (de kanarie blokkeert nooit); de zelfcontrole van de eerste start moet dat melden en (zodra ze bestaat) herstellen of ready=false geven.'
        Effect = {
            param($Data)
            $disabled = ([string] $Data.startType -ceq 'DISABLED')
            if ($disabled -and $Data.stopped -eq $true) { return 'applied' }
            if ($disabled) { return 'partial' }
            return 'failed'
        }
        Outcome = {
            param($Effect, $Data)
            switch ($Effect) {
                'applied' { return "uitgevoerd: sc config gaf afsluitcode $($Data.configExit) en sc stop afsluitcode $($Data.stopExit); het starttype is $($Data.startType) en de dienst is na $($Data.seconds) s $($Data.state)" }
                'partial' { return "DEELS: het starttype is $($Data.startType) (sc config gaf afsluitcode $($Data.configExit)), maar de dienst is na $($Data.seconds) s nog $($Data.state) (sc stop gaf afsluitcode $($Data.stopExit)); na een herstart start hij niet" }
                default { return "MISLUKT: het starttype is $($Data.startType) (sc config gaf afsluitcode $($Data.configExit)) en de dienst is $($Data.state) (sc stop gaf afsluitcode $($Data.stopExit))" }
            }
        }
        Compare = {
            param($Result, $Pattern)
            $canary = Get-ExperimentCanaryCheck -Pattern $Pattern
            $probe = Get-OptionalProperty -InputObject $Result -Name 'Probe'
            $probeText = 'de probe van na de herstart is NIET gemeten'
            if ($null -ne $probe) { $probeText = "de probe van na de herstart zegt ready=$(([string] (Get-OptionalProperty -InputObject $probe -Name 'ready' -Default '')).ToLowerInvariant()), redenen: $(@(Get-OptionalProperty -InputObject $probe -Name 'reasons' -Default @()) -join ', ')" }
            return @{ Measured = "$($canary.Text); $probeText."; Checks = @($canary.Check) }
        }
    }
    'appid-meting' = @{
        Script = 'Run-AppIdMeasurement.ps1'
        Phase = 'after-restart'
        Step = 'experiment-meting'
        Announce = 'draait als laatste stap op de test-VM (na de aanvalstest en de eindstand) de meting van de dienst Application Identity midden in een examen: stoppen, herstarten, sc failure en crash, ongeveer 12 tot 15 minuten (Run-AppIdMeasurement.ps1 van de eigenaar van de payload)'
        What = 'als laatste stap van de test (na de herstart, de probe, de aanvalstest, de lagen, de eindstand en de herstelladder) draaide de pipeline met Run Command `runcommand\Run-AppIdMeasurement.ps1` van de eigenaar van de payload (zie image/payload/README.md, "AppLocker midden in een examen"): ze stopt de dienst Application Identity en start hem weer, stopt het proces (een crash), stelt de herstelacties in (`sc failure`) en stopt het proces nog een keer, en laat telkens een tijdelijke student elke 5 seconden een proces starten om te zien of AppLocker blokkeert. Het script raakt alleen de dienst appidsvc en nooit het beleid; de test-VM is daarna niet meer representatief en gaat weg. Wat het script meldt, is een meting op deze ene VM; wat het niet meldt, staat als NIET gemeten.'
        Expected = 'Er is geen verwachting: dit is een meting. Het ontwerp van de bewaking hangt af van vier antwoorden: (1) staat AppLocker open zolang de dienst gestopt is, (2) loopt de handhaving door na een herstart of is er een venster zonder blokkade, (3) mag een gewone gebruiker de dienst stoppen of starten, (4) werken de herstelacties en herstelt de dienst zich na een crash.'
        Noun = 'meting'
        Consequence = 'de antwoorden op de vragen over AppIDSvc zijn NIET (volledig) gemeten'
        Closing = 'De antwoorden hierboven zijn voor het ontwerp van de bewaking (image/payload/README.md). De test van deze VM slaagt nooit: de dienst is gestopt, herstart en gecrasht en de herstelacties zijn veranderd; de pipeline trekt hier geen conclusie over het image. De meting draaide als laatste: ze heeft de rest van de test niet beinvloed.'
        Run = { param($Session, $Name) Invoke-AppIdMeasurement -Session $Session -Name $Name }
        Effect = { param($Data, $Experiment) Get-AppIdMeasurementEffect -Data $Data -Experiment $Experiment }
        Outcome = { param($Effect, $Data, $Experiment) Get-AppIdMeasurementOutcome -Effect $Effect -Data $Data -Experiment $Experiment }
        Compare = { param($Result, $Pattern) Get-AppIdMeasurementCompare -Result $Result -Pattern $Pattern }
        Section = { param($Result, $Experiment) Get-AppIdMeasurementSection -Result $Result -Experiment $Experiment }
    }
    'knop-proef' = @{
        Script = 'Build-AppControlVariant.ps1'
        Phase = 'after-restart'
        Step = 'experiment-knop'
        Announce = 'plaatst als laatste stap op de test-VM de herstelknop van de gehandhaafde variant (dezelfde taken en acties, zonder gehandhaafd beleid: de herstelkopie is een auditkopie met een hogere versie van een auditbeleid dat er al staat; de herstart is een eigen taak, los van CiTool) met een korte tijd van 4 minuten en leest daarna of ze afging, de afsluitcodes van CiTool, of er een herstart kwam, of de VM terugkwam, wat de waarnemer (knob.log) zag en welke versie van het beleid actief is (ongeveer 15 minuten; de VM wordt door de knop herstart)'
        What = 'als laatste stap van de test (na de herstart, de probe, de aanvalstest, de lagen, de eindstand en de herstelladder) plaatste de pipeline de herstelknop van de gehandhaafde variant (`runcommand\Build-AppControlVariant.ps1`: de taak RISE-Variant-Recovery als SYSTEM met `CiTool.exe --update-policy` naar een auditkopie met een hogere versie van een al aanwezig, onschuldig auditbeleid, en op hetzelfde tijdstip de taak RISE-Variant-Restart met `shutdown /r /f /t 120`, los van CiTool; dezelfde taken als in een gehandhaafde ronde) met een korte tijd van 4 minuten, ZONDER gehandhaafd beleid: de gehandhaafde variant die het bouwscript ook maakt, is nooit geactiveerd. Het bouwscript zette ook de geschiedenis van Taakplanner aan (het logboek Microsoft-Windows-TaskScheduler/Operational), waarin Windows zelf van elke actie vastlegt wanneer ze begon en met welke afsluitcode ze eindigde, en plaatste de waarnemer RISE-Variant-Observer die vanaf 30 seconden voor het tijdstip van de knop elke 10 seconden in knob.log schrijft of CiTool.exe nog draait en welke versie CiTool --list-policies meldt. Daarna wachtte de pipeline tot de knop afging en de VM terugkwam en las de taken, de geschiedenis van Taakplanner, knob.log en de staat van de beleidsregels (CiTool --list-policies).'
        Expected = 'Verwacht: de knop gaat af (de geschiedenis van Taakplanner toont de acties), het herstelbeleid (de auditkopie met de hogere versie) wordt actief, Windows herstart (de herstart wacht niet op CiTool) en de VM komt terug. De afsluitcode van CiTool is informatie en geen voorwaarde: op 2026.12.8 (run 51931185896) bleef CiTool draaien tot de herstart haar afbrak (code 0x8007050B).'
        Noun = 'proef'
        Consequence = 'of de herstelknop werkt, is NIET (volledig) gemeten'
        Closing = 'Deze proef zegt of de herstelknop zelf werkt, zonder gehandhaafd beleid dat haar acties kan blokkeren; dat de test van deze VM nooit slaagt, komt door het kader van het experiment. De knop herstartte de VM als laatste stap: alles wat de test eerder mat, is niet beinvloed.'
        Run = { param($Session, $Name, $Context) Invoke-ButtonProof -Session $Session -Name $Name -Context $Context }
        Effect = { param($Data, $Experiment) Get-ButtonProofEffect -Data $Data -Experiment $Experiment }
        Outcome = { param($Effect, $Data, $Experiment) Get-ButtonProofOutcome -Effect $Effect -Data $Data -Experiment $Experiment }
        Compare = { param($Result, $Pattern) Get-ButtonProofCompare -Result $Result -Pattern $Pattern }
        Section = { param($Result, $Experiment) Get-ButtonProofSection -Result $Result -Experiment $Experiment }
    }
}

# Het kader dat bovenaan de samenvatting en bij de test-VM staat.
function Get-ExperimentBanner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    return "EXPERIMENT: foutinjectie $Name; de test telt nooit als geslaagd"
}

function Test-ExperimentName {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Name
    )

    return ($Name -cin @($script:ExperimentDefinitions.Keys))
}

# De regel van een experiment in de tabel, of $null voor een onbekende naam.
function Get-ExperimentDefinition {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Name
    )

    if (-not (Test-ExperimentName -Name $Name)) { return $null }
    return $script:ExperimentDefinitions[$Name]
}

# Een onderdeel van een regel in de tabel, of $null als de regel het niet heeft: Fields, Effect, Outcome en Compare zijn optioneel (onder Set-StrictMode geeft de naam van een ontbrekende sleutel een fout).
function Get-ExperimentHook {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Definition,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Definition -or -not $Definition.ContainsKey($Name)) { return $null }
    return $Definition[$Name]
}

# Is de regel in de tabel volledig? Geeft de problemen als lijst (leeg: in orde): de verplichte onderdelen, een bekende fase, de velden met een bekend type en haken die scriptblokken zijn. Test-BuildExperiment.ps1 toetst elke regel.
function Test-ExperimentDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $definition = Get-ExperimentDefinition -Name $Name
    if ($null -eq $definition) { return @("$Name staat niet in de tabel") }
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($key in 'Script', 'Phase', 'Step', 'Announce', 'What', 'Expected') {
        if (-not $definition.ContainsKey($key) -or [string]::IsNullOrWhiteSpace([string] $definition[$key])) { $problems.Add("$Name mist $key") }
    }
    if ($definition.ContainsKey('Phase') -and @('prestart', 'after-first-start', 'after-restart') -cnotcontains [string] $definition.Phase) { $problems.Add("$Name heeft een onbekende fase ($($definition.Phase))") }
    foreach ($field in @((Get-ExperimentHook -Definition $definition -Name 'Fields') | Where-Object { $null -ne $_ })) {
        if ($field -isnot [hashtable] -or -not $field.ContainsKey('Name') -or -not $field.ContainsKey('Type') -or @('int', 'bool', 'word', 'token') -cnotcontains [string] $field.Type -or ([string] $field.Type -ceq 'int' -and -not $field.ContainsKey('Min'))) {
            $problems.Add("$Name heeft een veld dat niet klopt")
        }
    }
    foreach ($hook in 'Effect', 'Outcome', 'Compare', 'Run', 'Section') {
        $value = Get-ExperimentHook -Definition $definition -Name $hook
        if ($null -ne $value -and $value -isnot [scriptblock]) { $problems.Add("$Name heeft een $hook die geen scriptblok is") }
    }
    foreach ($text in 'Noun', 'Consequence', 'Closing') {
        $value = Get-ExperimentHook -Definition $definition -Name $text
        if ($null -ne $value -and ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value))) { $problems.Add("$Name heeft een $text die geen tekst is") }
    }
    return @($problems)
}

# De kanarie als uitgangspunt van elke vergelijking: de tekst van wat de kanarie deed en of dat past bij een injectie die AppLocker niet laat handhaven (match: nooit geblokkeerd; contradict: geblokkeerd; unknown).
function Get-ExperimentCanaryCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Pattern
    )

    $canaryWord = Get-StartCanaryWord -Pattern $Pattern
    $text = $(if ($canaryWord -eq 'NIET gemeten') { 'de kanarie is NIET gemeten' } else { "de kanarie is NIET gemeten ($canaryWord)" })
    $check = 'unknown'
    if ($Pattern.CanaryKind -eq 'never') {
        $text = 'de kanarie werd in het hele venster nooit geblokkeerd (AppLocker handhaafde niet)'
        $check = 'match'
    }
    elseif ($Pattern.CanaryKind -eq 'blocked') {
        $text = 'de kanarie werd geblokkeerd (AppLocker handhaafde)'
        $check = 'contradict'
    }
    return @{ Text = $text; Check = $check }
}

# De naam van het experiment dat deze run vraagt: leeg zonder de sleutel of buiten mode test (Context.Experiments is alleen daar waar). Een onbekende naam geeft de preflight al een fout; hier telt hij niet.
function Get-ExperimentRequested {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Settings,

        [AllowNull()]
        [object] $Context
    )

    if ((Get-OptionalProperty -InputObject $Context -Name 'Experiments' -Default $false) -ne $true) { return '' }
    $name = [string] (Get-OptionalProperty -InputObject $Settings -Name 'Experiment' -Default '')
    if (-not (Test-ExperimentName -Name $name)) { return '' }
    return $name
}

# De scripttekst voor Run Command: het script van het experiment zonder de commentaarregels (zie Get-LayersScriptText) met het voorvoegsel $RiseExperimentName.
function Get-ExperimentScriptText {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name
    )

    $definition = Get-ExperimentDefinition -Name $Name
    if ($null -eq $definition) { throw "Het experiment $Name staat niet in de tabel (Experiment.Lib.ps1)." }
    return ("`$RiseExperimentName = '$Name'`n" + (Get-LayersScriptText -Name ([string] $definition.Script)))
}

# De velden van de resultaatregel RISE-EXPERIMENT. ok moet true zijn en name de gevraagde naam; de rest volgt de velden van de tabel: int (met een ondergrens; bij sc.exe zijn afsluitcodes getallen vanaf -1: -1 is een
# uitzondering bij het aanroepen), bool, word (de woorden van sc.exe: toestanden en starttypes, in hoofdletters) en token (een korte naam in kleine letters). Een onbekend experiment is nooit geldig.
function Test-ExperimentData {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Data,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $Data) { return $false }
    if ((Get-OptionalProperty -InputObject $Data -Name 'ok' -Default $null) -isnot [bool] -or -not [bool] $Data.ok) { return $false }
    if ([string] (Get-OptionalProperty -InputObject $Data -Name 'name' -Default '') -cne $Name) { return $false }
    $definition = Get-ExperimentDefinition -Name $Name
    if ($null -eq $definition) { return $false }
    foreach ($field in @((Get-ExperimentHook -Definition $definition -Name 'Fields') | Where-Object { $null -ne $_ })) {
        $value = Get-OptionalProperty -InputObject $Data -Name ([string] $field.Name) -Default $null
        switch ([string] $field.Type) {
            'int' { if (-not (Test-LayersInteger -Value $value -Minimum ([int] $field.Min))) { return $false } }
            'bool' { if ($value -isnot [bool]) { return $false } }
            'word' { if (($value -isnot [string]) -or ($value -cnotmatch '^[A-Z][A-Z0-9_]{0,29}$')) { return $false } }
            'token' { if (($value -isnot [string]) -or ($value -cnotmatch '^[a-z][a-z0-9_-]{0,39}$')) { return $false } }
            default { return $false }
        }
    }
    return $true
}

# De uitvoer van het script: de regels (gemaskeerd, ASCII, ingekort) en de resultaatregel RISE-EXPERIMENT {...}. Geldig is alleen een resultaatregel met de verwachte velden. Truncated is waar als de regel
# 'EXPERIMENT begin <naam>' ontbreekt: Run Command geeft hoogstens 4096 tekens terug en houdt dan het EINDE over.
function ConvertFrom-ExperimentOutput {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text,

        [Parameter(Mandatory)]
        [string] $Name
    )

    $data = $null
    $begin = $false
    $body = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @([string] $Text -split "`r?`n")) {
        $match = [regex]::Match($line, '^RISE-EXPERIMENT (\{.*\})\s*$')
        if ($match.Success) {
            try { $data = $match.Groups[1].Value | ConvertFrom-Json -ErrorAction Stop } catch { $data = $null }
        }
        elseif ($line.Trim() -ceq "EXPERIMENT begin $Name") {
            $begin = $true
        }
        elseif ($line.Trim()) {
            $body.Add((ConvertTo-DiagnoseLine -Text $line -MaxLength $script:ExperimentLineLength))
        }
    }
    $valid = Test-ExperimentData -Data $data -Name $Name
    return [pscustomobject]@{ Valid = $valid; Data = $(if ($valid) { $data } else { $null }); Lines = @($body); Truncated = (-not $begin) }
}

# De injectie uitvoeren met Run Command (twee pogingen: het script is idempotent, een tweede keer starten of uitzetten verandert niets meer). Geeft altijd een object; Ok zegt of de VM antwoordde met een geldige
# resultaatregel (dat zegt NIET dat de injectie het beoogde deed: zie Get-ExperimentEffect) en Detail waarom niet. Skipped is waar als de bewaker van de VM opgaf (de agent antwoordt niet). Gooit niet.
function Invoke-AppIdExperiment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Session,

        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Context = $null
    )

    # Een experiment met een eigen uitvoering (de haak Run in de tabel, bijvoorbeeld appid-meting of knop-proef) draait zelf, met de context van de teststap (de checkout voor de bronnen van een variant); de rest draait
    # hieronder met de Run Command met RISE-EXPERIMENT.
    $runHook = Get-ExperimentHook -Definition (Get-ExperimentDefinition -Name $Name) -Name 'Run'
    if ($null -ne $runHook) { return (& $runHook $Session $Name $Context) }

    $state = [pscustomobject]@{
        Name = $Name; Attempted = $true; Ok = $false; Skipped = $false; Detail = ''; Data = $null; Lines = @(); Truncated = $false
        StartedUtc = $null; FinishedUtc = $null; Seconds = 0
    }
    try {
        $state.StartedUtc = & $Session.Clock
        $text = Get-ExperimentScriptText -Name $Name
        for ($attempt = 1; $attempt -le $script:ExperimentAttempts; $attempt++) {
            if ($attempt -gt 1) { & $Session.Sleep $script:ExperimentRetrySeconds }
            $run = Invoke-AzVmRunCommand -ResourceGroup $Session.ResourceGroup -VmName $Session.VmName -WorkDirectory $Session.WorkDirectory `
                -ScriptText $text -Description "foutinjectie uitvoeren ($Name)" -TimeoutSeconds $script:ExperimentTimeoutSeconds
            if (-not $run.Success) {
                $state.Detail = "de Run Command mislukte: $($run.Detail)"
                if ($run.Skipped) { $state.Skipped = $true; break }
                continue
            }
            $parsed = ConvertFrom-ExperimentOutput -Text $run.StdOut -Name $Name
            $state.Lines = @($parsed.Lines)
            if (-not $parsed.Valid) {
                $state.Detail = "geen geldige resultaatregel RISE-EXPERIMENT voor $Name (uitvoer: $(Get-OutputShape -Text $run.StdOut); de tekst zelf wordt niet getoond)$(if ($parsed.Truncated -and $run.StdOut.Length -ge 4000) { '; Run Command geeft hoogstens 4096 tekens terug en de uitvoer was afgekapt' } else { '' })"
                continue
            }
            $state.Ok = $true
            $state.Detail = ''
            $state.Data = $parsed.Data
            $state.Truncated = $parsed.Truncated
            break
        }
        $state.FinishedUtc = & $Session.Clock
        if ($state.StartedUtc -is [datetime] -and $state.FinishedUtc -is [datetime]) { $state.Seconds = [int] ($state.FinishedUtc - $state.StartedUtc).TotalSeconds }
    }
    catch {
        $state.Ok = $false
        $state.Detail = "het uitvoeren brak af: $(Get-ShortText -Text (ConvertTo-SafeText -Text $_.Exception.Message) -MaxLength 300)"
    }
    return $state
}

# Deed de injectie wat ze moest doen? applied (ja), already (de toestand die de injectie moest maken, was er al: ze veranderde niets), partial (een deel van wat ze moest doen is gelukt), failed (de opdracht mislukte of het
# effect is er niet) en unknown (de VM antwoordde niet met een geldige uitvoer). Het oordeel komt uit de tabel (Effect) en volgt uit de toestand die het script daarna las: een afsluitcode die niet 0 is, hoeft geen mislukking
# te zijn (sc.exe geeft 1056 als de dienst al draait en 1062 als hij niet draait). Een regel zonder Effect telt als applied.
function Get-ExperimentEffect {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment -or (Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return 'unknown' }
    $definition = Get-ExperimentDefinition -Name ([string] $Experiment.Name)
    if ($null -eq $definition) { return 'unknown' }
    $hook = Get-ExperimentHook -Definition $definition -Name 'Effect'
    if ($null -eq $hook) { return 'applied' }
    return [string] (& $hook $Experiment.Data $Experiment)
}

# De uitkomst van de injectie in een zin, met de afsluitcodes en de toestanden die het script las. Zegt niets over het gevolg voor AppLocker: dat staat in de secties van de kanarie en van de start.
# De zin komt uit de tabel (Outcome); een regel zonder Outcome toont de velden van de resultaatregel.
function Get-ExperimentOutcomeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment) { return 'niet uitgevoerd: de VM bereikte de stap niet' }
    if ((Get-OptionalProperty -InputObject $Experiment -Name 'Skipped' -Default $false) -eq $true) { return "overgeslagen: $($Experiment.Detail)" }
    if ((Get-OptionalProperty -InputObject $Experiment -Name 'Ok' -Default $false) -ne $true) { return "niet gelukt: $($Experiment.Detail)" }
    $definition = Get-ExperimentDefinition -Name ([string] $Experiment.Name)
    if ($null -eq $definition) { return "onbekend experiment: $($Experiment.Name)" }
    $data = $Experiment.Data
    $effect = Get-ExperimentEffect -Experiment $Experiment
    $hook = Get-ExperimentHook -Definition $definition -Name 'Outcome'
    if ($null -ne $hook) { return [string] (& $hook $effect $data $Experiment) }
    $pairs = @(foreach ($field in @((Get-ExperimentHook -Definition $definition -Name 'Fields') | Where-Object { $null -ne $_ })) { "$($field.Name)=$(Get-OptionalProperty -InputObject $data -Name ([string] $field.Name) -Default '')" })
    return "uitgevoerd: $($pairs -join '; ')"
}

# De waarschuwing als de injectie niet deed wat ze moest: wat de test dan meet, is NIET de beoogde toestand.
function Get-ExperimentWarning {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Experiment
    )

    if ($null -eq $Experiment) { return @() }
    $effect = Get-ExperimentEffect -Experiment $Experiment
    if ($effect -eq 'applied') { return @() }
    $definition = Get-ExperimentDefinition -Name ([string] $Experiment.Name)
    $noun = [string] (Get-ExperimentHook -Definition $definition -Name 'Noun')
    if (-not $noun) { $noun = 'foutinjectie' }
    $consequence = [string] (Get-ExperimentHook -Definition $definition -Name 'Consequence')
    if (-not $consequence) { $consequence = 'wat de rest van de test meet, is NIET de beoogde toestand van een trage VM' }
    return @("De $noun $($Experiment.Name) deed niet wat ze moest ($(Get-ExperimentOutcomeText -Experiment $Experiment)): $consequence.")
}

# Het probleem dat de test van de VM nooit laat slagen: de sleutel staat aan, ook als de VM de stap niet bereikte (Experiment is dan $null).
function Get-ExperimentProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowNull()]
        [object] $Experiment
    )

    return "postBuild.experiment staat aan ($Name), dus de test telt niet mee: $(Get-ExperimentBanner -Name $Name). Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $Experiment)."
}

# Wat de hypothese van de eigenaar voorspelt en wat de test mat, naast elkaar, per verwachting (match, contradict of unknown). Een voorspelling is geen bewijs: een VM bewijst niets, en wat niet gemeten is, staat als NIET gemeten.
# De verwachting (Expected) en de meting (Compare) komen uit de tabel; het oordeel volgt uit de verwachtingen die klopten (match), niet klopten (contradict) of niet te beoordelen waren (unknown). Een regel zonder
# Compare meet alleen de kanarie en oordeelt niet. Geeft twee regels: de verwachting en de meting met het oordeel.
function Get-ExperimentComparison {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment'
    $name = [string] (Get-OptionalProperty -InputObject $experiment -Name 'Name' -Default (Get-OptionalProperty -InputObject $Result -Name 'ExperimentName' -Default ''))
    $definition = Get-ExperimentDefinition -Name $name
    if ($null -eq $definition) { return @() }
    $pattern = Get-StartPattern -Result $Result
    $hook = Get-ExperimentHook -Definition $definition -Name 'Compare'
    if ($null -ne $hook) {
        $compared = & $hook $Result $pattern
    }
    else {
        $compared = @{ Measured = "$((Get-ExperimentCanaryCheck -Pattern $pattern).Text)."; Checks = @() }
    }
    $checks = @($compared.Checks)
    $matchCount = @($checks | Where-Object { $_ -eq 'match' }).Count
    $contradictions = @($checks | Where-Object { $_ -eq 'contradict' }).Count
    $unknowns = @($checks | Where-Object { $_ -eq 'unknown' }).Count
    $verdict = 'NIET vast te stellen'
    if ($contradictions -gt 0 -and $matchCount -gt 0) { $verdict = 'komt DEELS overeen met de verwachting' }
    elseif ($contradictions -gt 0) { $verdict = 'komt NIET overeen met de verwachting' }
    elseif ($matchCount -gt 0 -and $unknowns -eq 0) { $verdict = 'komt overeen met de verwachting (op deze ene VM: dat bewijst niets over de oorzaak in een echte trage VM)' }
    elseif ($matchCount -gt 0) { $verdict = 'komt overeen voor wat gemeten is; de rest is NIET vast te stellen' }
    if ($compared -is [hashtable] -and $compared.ContainsKey('Verdict') -and [string] $compared['Verdict']) { $verdict = [string] $compared['Verdict'] }
    return @([string] $definition.Expected, "Gemeten: $($compared.Measured) Het oordeel: $verdict.")
}

# De sectie voor een test-VM. Staat de sleutel aan maar bereikte de VM de stap niet, dan staat er een korte sectie die dat zegt. Leeg zonder foutinjectie.
function Get-ExperimentSectionLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Result
    )

    $experiment = Get-OptionalProperty -InputObject $Result -Name 'Experiment'
    $name = [string] (Get-OptionalProperty -InputObject $experiment -Name 'Name' -Default (Get-OptionalProperty -InputObject $Result -Name 'ExperimentName' -Default ''))
    if (-not $name) { return @() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("#### Test-VM $($Result.Index) (gallery $($Result.Gallery), regio $($Result.Region))")
    $lines.Add('')
    $lines.Add("**$(Get-ExperimentBanner -Name $name).**")
    $lines.Add('')
    if ($null -eq $experiment) {
        $lines.Add("- Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $null) (de test stopte in stap $([string] (Get-OptionalProperty -InputObject $Result -Name 'Stage' -Default '?'))).")
        $lines.Add('')
        return @($lines)
    }
    $definition = Get-ExperimentDefinition -Name $name
    if ($null -ne $definition) { $lines.Add('- Wat: ' + [string] $definition.What) }
    $lines.Add("- Wanneer: de Run Command begon om $(Format-LayersTime -Time $experiment.StartedUtc) en was klaar om $(Format-LayersTime -Time $experiment.FinishedUtc) (klok van de runner, UTC; $($experiment.Seconds) s); de tijden op de VM staan hieronder.")
    $lines.Add("- Uitkomst van de injectie: $(Get-ExperimentOutcomeText -Experiment $experiment).")
    $sectionHook = Get-ExperimentHook -Definition $definition -Name 'Section'
    if ($null -ne $sectionHook) {
        foreach ($line in @(& $sectionHook $Result $experiment | Where-Object { $null -ne $_ })) { $lines.Add([string] $line) }
    }
    elseif ($experiment.Ok -and @($experiment.Lines).Count -gt 0) {
        $lines.Add('')
        foreach ($line in @(ConvertTo-DiagnoseBlockLine -Line @($experiment.Lines))) { $lines.Add($line) }
        $lines.Add('')
    }
    foreach ($line in @(Get-ExperimentComparison -Result $Result)) { $lines.Add("- $line") }
    $closing = [string] (Get-ExperimentHook -Definition $definition -Name 'Closing')
    if (-not $closing) { $closing = 'De gevolgen voor AppLocker staan in de secties "Welke laag deed wat", "Opstart en AppLocker" en, als de kanarie nooit blokkeerde, "Herstelladder van de kanarie". De test van deze VM slaagt nooit; de pipeline trekt hier geen conclusie over het image.' }
    $lines.Add("- $closing")
    $lines.Add('')
    return @($lines)
}
