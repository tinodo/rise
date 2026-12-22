Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')

# De controle zonder iets te maken (mode check van de workflow). De run leest en valideert alleen: de controles van de run, de
# resource providers, de resource groups, de sloten en de uitrollen (deployment group validate). Er wordt niets gemaakt en er zijn
# geen kosten. Elke controle krijgt een uitkomst: gelukt, mislukt of niet beantwoord (de controle kon niet draaien, bijvoorbeeld omdat de
# dienst niet kon valideren, of is bewust overgeslagen). De run slaagt als er geen controle is mislukt.

function New-CheckResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [ValidateSet('gelukt', 'mislukt', 'niet beantwoord')]
        [string] $State,

        [string] $Detail = ''
    )

    return [pscustomobject]@{ Name = $Name; State = $State; Detail = (Get-ShortText -Text $Detail -MaxLength 700) }
}

# Voert een controle uit en legt de uitkomst vast. De actie krijgt -Argument als enige parameter en geeft niets terug (gelukt) of een
# object met State en Detail. Gooit de actie een fout, dan is de controle mislukt en staat de melding (zonder ID's) in de toelichting.
# Een volgende controle draait toch. Met -SkipReason draait de actie niet en is de uitkomst niet beantwoord.
# De actie krijgt alles wat ze nodig heeft via -Argument: een scriptblock ziet de variabelen van deze functie (dynamisch bereik).
function Invoke-CheckStep {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]] $Checks,

        [Parameter(Mandatory)]
        [string] $Name,

        [Parameter(Mandatory)]
        [scriptblock] $Action,

        [AllowNull()]
        [object] $Argument = $null,

        [AllowEmptyString()]
        [string] $SkipReason = ''
    )

    $outcomeState = 'gelukt'
    $outcomeDetail = ''
    if (-not [string]::IsNullOrWhiteSpace($SkipReason)) {
        $outcomeState = 'niet beantwoord'
        $outcomeDetail = $SkipReason
    }
    else {
        try {
            $returned = @(& $Action $Argument | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['State'] })
            if ($returned.Count -gt 0) {
                $last = $returned[$returned.Count - 1]
                $outcomeState = [string] $last.State
                $outcomeDetail = [string] (Get-OptionalProperty -InputObject $last -Name 'Detail' -Default '')
            }
        }
        catch {
            $outcomeState = 'mislukt'
            $outcomeDetail = $_.Exception.Message
        }
        if ($outcomeState -notin 'gelukt', 'mislukt', 'niet beantwoord') {
            $outcomeDetail = "De controle gaf een onbekende uitkomst: $outcomeState"
            $outcomeState = 'mislukt'
        }
    }
    $result = New-CheckResult -Name $Name -State $outcomeState -Detail $outcomeDetail
    $Checks.Add($result)
    Write-SafeLine "Controle [$($result.State)]: $Name$(if ($result.Detail) { ' - ' + $result.Detail } else { '' })"
    return $result
}

function Get-CheckVerdict {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Check = @()
    )

    $items = @($Check | Where-Object { $null -ne $_ })
    return [pscustomobject]@{
        Total = $items.Count
        Passed = @($items | Where-Object { $_.State -eq 'gelukt' }).Count
        Failed = @($items | Where-Object { $_.State -eq 'mislukt' }).Count
        Open = @($items | Where-Object { $_.State -eq 'niet beantwoord' }).Count
    }
}

# Is een resource group er en is hij zoals de eenmalige installatie hem maakt (naam, tags en doel)? Known is false als Azure geen antwoord
# gaf (bijvoorbeeld door ontbrekende rechten); Error is dan de melding zonder ID's. Problems noemt wat er aan de groep niet klopt.
function Get-CheckResourceGroupState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Name,

        [AllowEmptyString()]
        [string] $Purpose = ''
    )

    $detail = Get-AzGroupDetail -Name $Name
    if (-not $detail.Found) {
        if ($detail.NotFound) {
            return [pscustomobject]@{ Known = $true; Exists = $false; Problems = @(); Error = '' }
        }
        return [pscustomobject]@{ Known = $false; Exists = $false; Problems = @(); Error = $detail.Error }
    }
    return [pscustomobject]@{
        Known = $true
        Exists = $true
        Problems = @(Get-AzGroupProvenanceProblem -Name $Name -Tags $detail.Tags -Purpose $Purpose)
        Error = ''
    }
}

# Valideert een uitrol in een bestaande resource group voor de controle. Is de groep er niet, dan wordt er niets gevalideerd en maakt de
# controle ook geen groep: de uitkomst is dan niet beantwoord. Test-AzDeploymentTemplate gooit een fout als het sjabloon of de parameters
# niet kloppen (de controle is dan mislukt). Kan de dienst niet valideren, dan is de uitkomst niet beantwoord.
function Invoke-CheckValidation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ResourceGroup,

        [AllowNull()]
        [object] $GroupExists,

        [Parameter(Mandatory)]
        [string] $Deployment,

        [Parameter(Mandatory)]
        [string] $TemplateFile,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary] $Parameters,

        [Parameter(Mandatory)]
        [string] $WorkDirectory,

        [switch] $RemoveParameterFile
    )

    if ($GroupExists -ne $true) {
        return [pscustomobject]@{ State = 'niet beantwoord'; Detail = "Overgeslagen: de groep $ResourceGroup bestaat niet of is niet te controleren (zie hierboven). Deze controle maakt geen groep." }
    }
    $outcome = Test-AzDeploymentTemplate -ResourceGroup $ResourceGroup -Name $Deployment -TemplateFile $TemplateFile -Parameters $Parameters -WorkDirectory $WorkDirectory -RemoveParameterFile:$RemoveParameterFile
    if ($outcome.State -eq 'geslaagd') {
        return [pscustomobject]@{ State = 'gelukt'; Detail = 'Azure valideert het sjabloon met deze parameters in de groep. Er is niets gemaakt.' }
    }
    return [pscustomobject]@{ State = 'niet beantwoord'; Detail = "De dienst kon deze uitrol niet valideren, dus het sjabloon is hier niet getoetst: $($outcome.Detail)" }
}

# Het antwoord op de vraag of de identiteit van de workflow in de groepen mag schrijven, zonder te schrijven. Het komt uit de validatie
# van de uitrollen in die groepen. Learn (Preflight: Server-side validation before deployment) zegt dat validate toetst of de aanroeper
# de resources in het sjabloon mag maken of wijzigen. Dat is een toets vooraf en een poging (best effort), geen bewijs dat schrijven lukt.
# Elk item heeft Group, State (geslaagd, niet uitgevoerd of mislukt) en Authorization (Azure weigerde wegens ontbrekende rechten).
# ExpectedGroup zijn de groepen waarin gevalideerd hoort te zijn. Een groep zonder validatie maakt het antwoord niet beantwoord.
function Get-WriteAccessAnswer {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Validation = @(),

        [string[]] $ExpectedGroup = @(),

        [string[]] $RoleAction = @()
    )

    $items = @($Validation | Where-Object { $null -ne $_ })
    $denied = @($items | Where-Object { $_.Authorization -eq $true })
    if ($denied.Count -gt 0) {
        $groups = (@($denied | ForEach-Object { $_.Group }) | Select-Object -Unique) -join ', '
        $actions = if (@($RoleAction).Count -gt 0) { " Rolactie die Azure weigerde: $(@($RoleAction) -join ', ')." } else { '' }
        return [pscustomobject]@{ State = 'mislukt'; Detail = "Azure weigert de identiteit van de workflow de uitrol in: $groups. Er ontbreken rechten.$actions" }
    }
    $validated = @($items | ForEach-Object { $_.Group } | Select-Object -Unique)
    $notValidated = @($ExpectedGroup | Where-Object { $_ -and $validated -notcontains $_ } | Select-Object -Unique)
    $others = @($items | Where-Object { $_.State -ne 'geslaagd' })
    if ($items.Count -eq 0 -or $notValidated.Count -gt 0 -or $others.Count -gt 0) {
        $reasons = [System.Collections.Generic.List[string]]::new()
        if ($notValidated.Count -gt 0) {
            $reasons.Add("er is niet gevalideerd in: $($notValidated -join ', ')")
        }
        if ($others.Count -gt 0) {
            $reasons.Add("de validatie in $((@($others | ForEach-Object { $_.Group }) | Select-Object -Unique) -join ', ') mislukte of kon niet draaien om een andere reden dan ontbrekende rechten")
        }
        return [pscustomobject]@{ State = 'niet beantwoord'; Detail = "Daaruit is niet af te leiden of schrijven mag: $($reasons -join '; ')." }
    }
    $groups = ($validated -join ', ')
    return [pscustomobject]@{ State = 'gelukt'; Detail = "Azure weigert de uitrol niet in: $groups. Er is niets geschreven. Dit is een toets vooraf (validate) en geen bewijs dat schrijven lukt." }
}

# De toelichting bij de controle van de sloten: naam en niveau per groep (proef P-12). Een opmerking (let op) verandert de uitkomst niet.
function Format-LockCheckDetail {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Summary = @(),

        [string[]] $GalleryGroup = @(),

        [string] $NetworkGroup = ''
    )

    $parts = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Summary | Where-Object { $null -ne $_ })) {
        if (-not $item.Readable) {
            $reason = Get-OptionalProperty -InputObject $item -Name 'Error' -Default ''
            $parts.Add("$($item.ResourceGroup): niet te lezen$(if ($reason) { ' (' + $reason + ')' } else { '' })")
            continue
        }
        $locks = @($item.Locks)
        if ($locks.Count -eq 0) {
            $parts.Add("$($item.ResourceGroup): geen slot")
        }
        else {
            $parts.Add("$($item.ResourceGroup): $(@($locks | ForEach-Object { "$($_.Name) ($($_.Level))" }) -join ', ')")
        }
        if ($GalleryGroup -contains $item.ResourceGroup -and @($locks | Where-Object { $_.Level -eq 'CanNotDelete' }).Count -eq 0) {
            $notes.Add("let op: op $($item.ResourceGroup) staat geen slot CanNotDelete; de installatie hoort er een te plaatsen")
        }
        if ($NetworkGroup -and $item.ResourceGroup -eq $NetworkGroup -and $locks.Count -gt 0) {
            $notes.Add("let op: op $($item.ResourceGroup) staat een slot; dat kan het opruimen van de Container Instance blokkeren (niet gedocumenteerd, een meetpunt)")
        }
    }
    return (@($parts) + @($notes)) -join '; '
}

# Een tabelcel in Markdown: een regel, zonder ID's en zonder het teken dat een kolom afsluit.
function Format-CheckCell {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    return (Get-ShortText -Text $Text -MaxLength 700).Replace('|', '/')
}

# De samenvatting van een controle, in gewoon Nederlands en zonder ID's.
function New-CheckSummaryLine {
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]] $Check = @(),

        [string] $Config = '',

        [AllowNull()]
        [object[]] $Lock = @(),

        [AllowNull()]
        [string[]] $RoleAction = @(),

        # De bouwmethode van de configuratie bepaalt wat de controle niet kan laten zien.
        [ValidateSet('vm', 'aib')]
        [string] $BuildMethod = 'aib'
    )

    $verdict = Get-CheckVerdict -Check $Check
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('## Controle van de installatie en de sjablonen (mode check)')
    $lines.Add('')
    $lines.Add('Deze run leest en valideert alleen. Er is niets gemaakt, er zijn geen VM''s en er zijn geen kosten.')
    $lines.Add('')
    $counts = "Gelukt: $($verdict.Passed), mislukt: $($verdict.Failed), niet beantwoord: $($verdict.Open) (van $($verdict.Total) controles)."
    if ($verdict.Failed -gt 0) {
        $lines.Add("**Uitkomst: mislukt.** $counts")
    }
    elseif ($verdict.Open -gt 0) {
        $lines.Add("**Uitkomst: gelukt, met open vragen.** $counts")
    }
    else {
        $lines.Add("**Uitkomst: gelukt.** $counts")
    }
    $lines.Add('')
    if ($Config) {
        $lines.Add("Configuratie: $Config")
        $lines.Add('')
    }
    $lines.Add('| Controle | Uitkomst | Toelichting |')
    $lines.Add('|---|---|---|')
    foreach ($item in @($Check | Where-Object { $null -ne $_ })) {
        $lines.Add("| $(Format-CheckCell -Text $item.Name) | $($item.State) | $(Format-CheckCell -Text $item.Detail) |")
    }
    $locks = @($Lock | Where-Object { $null -ne $_ })
    if ($locks.Count -gt 0) {
        $lines.Add('')
        $lines.Add('### Sloten (proef P-12, alleen gelezen)')
        $lines.Add('')
        foreach ($line in @(Format-AzLockLine -Summary $locks)) { $lines.Add($line) }
        $lines.Add('- De pipeline maakt, wijzigt of verwijdert nooit een slot.')
    }
    $actions = @($RoleAction | Where-Object { $_ })
    $lines.Add('')
    $lines.Add('### Rolrechten')
    $lines.Add('')
    $lines.Add("- Rolrechten die Azure weigerde tijdens deze controle: $(if ($actions.Count -gt 0) { $actions -join ', ' } else { 'geen gemeld' })")
    $lines.Add('')
    $lines.Add('### Wat deze controle niet laat zien')
    $lines.Add('')
    if ($BuildMethod -eq 'vm') {
        $lines.Add('- Of de bouw-VM echt start, of Run Command werkt, of sysprep slaagt en of de capture naar de galleries lukt. Dat laat alleen een echte build zien. De bouw-VM is gevalideerd, maar niet op quotum of beschikbaarheid van de maat.')
    }
    else {
        $lines.Add('- Of de identiteit van Image Builder (`id-rise-aib`) echt werkt. Haar rechten zijn alleen in een echte build te zien.')
    }
    $lines.Add('- Of schrijven echt lukt. Validate toetst vooraf en is een poging (best effort). Of het de roltoewijzingen van de pipeline herkent, is niet vastgesteld.')
    $lines.Add('- De test-VM en de tests na de build. Het sjabloon test-vm.bicep is niet gevalideerd: het hoort in de resource group van een run, en deze controle maakt geen groep.')
    $lines.Add('- Quotum en beschikbaarheid van VM-maten in de regio.')
    $lines.Add('')
    $lines.Add('### Volgende stap')
    $lines.Add('')
    if ($verdict.Failed -gt 0) {
        $lines.Add('- Los de mislukte controles op en start de controle opnieuw. Start de build pas als alle controles gelukt zijn.')
    }
    elseif ($verdict.Open -gt 0) {
        $lines.Add('- Bekijk de controles die niet beantwoord zijn. Ze zijn geen fout. Daarna kan de build starten (mode build).')
    }
    else {
        $lines.Add('- De build kan starten (mode build).')
    }
    $lines.Add('')
    $lines.Add('### Telling voor het gedeelde budget')
    $lines.Add('')
    $lines.Add('- VM''s aangemaakt door deze run: 0')
    $lines.Add('- Geschatte kosten: EUR 0.00 (er is niets gemaakt)')
    $lines.Add('- RISE-BUDGET vms=0 eur=0.00')
    return @($lines)
}
