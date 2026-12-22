[CmdletBinding()]
param(
    [ValidateSet('Run', 'Leftovers')]
    [string] $Mode,
    [string] $RunId,
    [int] $RunAttempt = 1,
    [int] $OlderThanHours = 3,
    [int] $WaitMinutes = 20,
    [int] $CancelWaitMinutes = 15
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Opruimen. Mode Run ruimt de resources van deze run op: een build die nog draait wordt eerst geannuleerd, daarna gaat het sjabloon weg
# (dan verwijdert Image Builder de IT_-groep) en tot slot de resource group van de run. Mode Leftovers is de herstelrun: het ruimt wat
# eerdere runs achterlieten, maar alleen groepen met het voorvoegsel van het project, de tag rise-owner=rise en een leesbare tag
# rise-created-utc die ouder is dan het gevraagde aantal uren. Een tag is te wijzigen: daarom verwijdert Mode Run alleen een groep met
# de tags rise-owner=rise en rise-run=<dit run-ID>, en Mode Leftovers alleen een groep waarvan de tag rise-run bij de naam past.
# Elke stap controleert achteraf of het object weg is. Blijft er iets staan, dan mislukt de stap.

. (Join-Path $PSScriptRoot 'ImageBuild.Azure.ps1')

$script:StagingPrefix = 'IT_' + $script:RunResourceGroupPrefix

function Get-GroupCreatedUtc {
    param([AllowNull()] [object] $Group)

    $text = Get-TagValue -Tags (Get-AzObjectValue -InputObject $Group -Name 'tags') -Name 'rise-created-utc'
    if (-not $text) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

function Test-GroupOwnedByProject {
    param([AllowNull()] [object] $Group)

    return (Get-TagValue -Tags (Get-AzObjectValue -InputObject $Group -Name 'tags') -Name 'rise-owner') -eq 'rise'
}

# Het run-ID in de naam van een groep van een run (rg-riseproof-image-<run-id> of -<run-id>-<poging>) of van een staging-groep
# (IT_rg-riseproof-image-<run-id>[-<poging>]_<sjabloon>_<guid>). $null als de naam niet die vorm heeft.
function Get-RunIdFromGroupName {
    param([Parameter(Mandatory)] [string] $Name)

    $match = [regex]::Match($Name, '^(?:IT_)?' + [regex]::Escape($script:RunResourceGroupPrefix) + '(?<id>[0-9]{1,20})(?:-[0-9]{1,3})?(?:_|$)')
    if ($match.Success) {
        return $match.Groups['id'].Value
    }
    return $null
}

function Remove-AzOrphanStagingGroup {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [int] $WaitMinutes = $script:CleanupTemplateWaitMinutes,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    if (-not $Name.StartsWith($script:StagingPrefix, [StringComparison]::Ordinal)) {
        throw 'De pipeline verwijdert alleen staging-groepen die met IT_rg-riseproof-image- beginnen.'
    }
    [void] (Invoke-AzSafe -Arguments @('group', 'delete', '--name', $Name, '--yes', '--no-wait') -Description 'achtergebleven staging-groep verwijderen')
    $wait = Wait-AzResourceGroupGone -Name $Name -TimeoutMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock
    return (-not $wait.TimedOut)
}

function Remove-RunVirtualMachine {
    param([Parameter(Mandatory)] [string] $Group)

    $list = Get-AzVmName -ResourceGroup $Group
    $removed = [System.Collections.Generic.List[string]]::new()
    $failed = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($list.Names)) {
        if (Remove-AzVirtualMachine -ResourceGroup $Group -Name $name) { $removed.Add($name) } else { $failed.Add($name) }
    }
    return [pscustomobject]@{ Readable = $list.Readable; Removed = @($removed); Failed = @($failed) }
}

function Remove-RunLeftover {
    param(
        [Parameter(Mandatory)] [string] $Group,
        [int] $WaitMinutes = $script:CleanupTemplateWaitMinutes,
        [int] $CancelWaitMinutes = $script:CleanupCancelWaitMinutes,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $outcome = [ordered]@{ Group = $Group; Templates = @(); Remaining = @(); GroupRemoved = $false; VirtualMachines = $null }
    # De test-VM's van een run gaan expliciet weg, ook als de run mislukte of werd afgebroken. De groep gaat er daarna mee weg.
    $outcome.VirtualMachines = Remove-RunVirtualMachine -Group $Group
    $templates = [System.Collections.Generic.List[object]]::new()
    foreach ($name in @(Get-AzImageTemplateName -ResourceGroup $Group)) {
        $templates.Add((Remove-AzImageTemplateWithStaging -ResourceGroup $Group -Name $name -WaitMinutes $WaitMinutes -CancelWaitMinutes $CancelWaitMinutes -Sleep $Sleep -Clock $Clock))
    }
    $outcome.Templates = @($templates)
    $remaining = [System.Collections.Generic.List[string]]::new()
    $handled = [System.Collections.Generic.List[string]]::new()
    foreach ($template in $templates) {
        if ($template.StillRunning) {
            $remaining.Add("sjabloon $(Get-SafeName -Value $template.Template): de build draait nog na het annuleren, dus het sjabloon is niet verwijderd")
            $handled.Add($template.Template)
        }
        elseif (-not $template.StagingGone) {
            $remaining.Add("staging-groep $(Get-SafeName -Value $template.StagingGroup)")
        }
    }
    foreach ($left in @(Get-AzImageTemplateName -ResourceGroup $Group)) {
        if ($handled -notcontains $left) { $remaining.Add("sjabloon $(Get-SafeName -Value ([string] $left))") }
    }
    foreach ($staging in @(Get-AzResourceGroupInfo -NamePrefix ('IT_' + $Group + '_'))) { $remaining.Add("staging-groep $(Get-SafeName -Value ([string] $staging.name))") }
    if ($remaining.Count -eq 0) {
        $outcome.GroupRemoved = Remove-AzRunResourceGroup -Name $Group -Sleep $Sleep -Clock $Clock
        if (-not $outcome.GroupRemoved) { $remaining.Add("resource group $(Get-SafeName -Value $Group)") }
    }
    $outcome.Remaining = @($remaining)
    return [pscustomobject]$outcome
}

function New-CleanupSummaryLine {
    param(
        [Parameter(Mandatory)] [string] $Title,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Outcome,
        [string[]] $Note = @(),
        [AllowNull()] [object] $Activity
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("## $Title")
    $lines.Add('')
    $blocked = $false
    foreach ($item in $Outcome) {
        $lines.Add("- Resource group van de run: $(Get-SafeName -Value $item.Group); verwijderd: $(if ($item.GroupRemoved) { 'ja' } else { 'nee' })")
        $vmOutcome = Get-OptionalProperty -InputObject $item -Name 'VirtualMachines'
        if ($null -ne $vmOutcome) {
            if (-not $vmOutcome.Readable) {
                $lines.Add("- Test-VM's in de groep: de lijst is niet te lezen; de groep wordt toch verwijderd, dus de VM's gaan er mee weg")
            }
            else {
                $lines.Add("- Test-VM's in de groep voor het opruimen: $(@($vmOutcome.Removed).Count + @($vmOutcome.Failed).Count); expliciet verwijderd: $(@($vmOutcome.Removed).Count)$(if (@($vmOutcome.Removed).Count -gt 0) { ' (' + (@($vmOutcome.Removed | ForEach-Object { Get-SafeName -Value ([string] $_) }) -join ', ') + ')' } else { '' })")
            }
            foreach ($failedVm in @($vmOutcome.Failed)) { $lines.Add("- NIET expliciet verwijderd: VM $(Get-SafeName -Value ([string] $failedVm)) (de verwijdering van de groep volgt)") }
        }
        foreach ($template in @($item.Templates)) {
            $cancel = Get-OptionalProperty -InputObject $template -Name 'Cancel'
            if ($null -ne $cancel) {
                $lines.Add("- Sjabloon $(Get-SafeName -Value $template.Template): de build draaide nog (staat $(Get-SafeName -Value ([string] $template.RunState) -MaxLength 40)). Annuleren aangevraagd: $(if ($cancel.Requested) { if ($cancel.Accepted) { 'ja' } else { 'ja, maar Azure weigerde de aanvraag' } } else { 'nee, de build werd al geannuleerd' }); eindstatus: $(if ($cancel.Ended) { Get-SafeName -Value $cancel.FinalState -MaxLength 40 } else { 'nog geen na ' + $cancel.WaitedMinutes + ' minuten' }); gewacht: $($cancel.WaitedMinutes) minuten")
            }
            if ($template.StillRunning) {
                $lines.Add("- Sjabloon $(Get-SafeName -Value $template.Template) is NIET verwijderd: de build had na het annuleren geen eindstatus. Het sjabloon verwijderen terwijl de build draait, laat de build-VM en de staging-groep achter.")
                $blocked = $true
                continue
            }
            $lines.Add("- Sjabloon $(Get-SafeName -Value $template.Template) verwijderd: ja; staging-groep $(Get-SafeName -Value $template.StagingGroup)")
            $lines.Add("  - verdwenen na het verwijderen van het sjabloon: $(if ($template.StagingGone) { 'ja, na ' + $template.WaitedMinutes + ' minuten' } else { 'nee, nog aanwezig na ' + $template.WaitedMinutes + ' minuten' })")
            $lines.Add("  - tags: $(ConvertTo-TagText -Tags $template.Tags); managedBy: $(Get-SafeManagedByText -Value $template.ManagedBy)")
            $lines.Add("  - resources in de staging-groep voor het verwijderen: $($template.ResourcesBefore)")
            $lines.Add("  - resources in de staging-groep daarna: $($template.ResourcesAfter)")
            $aciText = if ($null -eq $template.AciAfter) { 'onbekend' } elseif ($template.AciAfter -eq 0) { 'weg' } else { "nog aanwezig ($($template.AciAfter))" }
            $aciBefore = if ($null -eq $template.AciBefore) { 'onbekend' } elseif ($template.AciBefore -eq 0) { 'nee' } else { 'ja' }
            $lines.Add("  - Container Instance: aanwezig voor het verwijderen: $aciBefore; daarna: $aciText")
            if (-not $template.StagingGone -or ($null -ne $template.AciAfter -and $template.AciAfter -gt 0)) { $blocked = $true }
        }
        foreach ($left in @($item.Remaining)) { $lines.Add("- NIET opgeruimd: $left") }
    }
    $failed = @($Outcome | ForEach-Object { @($_.Remaining) } | Where-Object { $_ })
    $anyTemplate = @($Outcome | ForEach-Object { @($_.Templates) } | Where-Object { $_ }).Count -gt 0
    if ($Outcome.Count -gt 0) {
        $what = if ($anyTemplate) { 'sjabloon, Container Instance en IT_-groep' } else { 'de VM''s en de resource group van de run' }
        $lines.Add("- Opruimen van ${what}: $(if ($failed.Count -eq 0 -and -not $blocked) { 'geslaagd' } else { 'NIET geslaagd' })")
        if (-not $anyTemplate) {
            $lines.Add('- Er stond geen Image Builder-sjabloon in de groep (zo hoort het bij de bouwmethode vm, zonder sjabloon, Container Instance en IT_-groep): opruimen betekent hier de VM''s en de resource group van de run.')
        }
    }
    if (($blocked -or $failed.Count -gt 0) -and $anyTemplate) {
        $lines.Add('- Een slot op de resource group van het bouwnetwerk kan het opruimen van de Container Instance blokkeren. Dat staat niet in de documentatie. De rol van de pipeline kan geen sloten verwijderen. Zie de melding van de mislukte actie hieronder.')
    }
    elseif ($failed.Count -gt 0) {
        $lines.Add('- De groep van de run, met de bouw-VM en zijn schijf, staat nog. Dat kost geld. De workflow heeft een mode cleanup die groepen met de tags van dit project verwijdert zodra ze ouder zijn dan het ingestelde aantal uren; verwijder de groep anders in de Azure-portal. Zie de melding van de mislukte actie hieronder.')
    }
    foreach ($text in $Note) { $lines.Add("- $text") }
    $actions = @(Get-AzSafeRoleAction)
    $lines.Add("- Rolrechten die Azure weigerde tijdens het opruimen: $(if ($actions.Count -gt 0) { $actions -join ', ' } else { 'geen gemeld' })")
    foreach ($line in @(Format-AzUsedOperationLine -Used $Activity)) { $lines.Add($line) }
    return @($lines)
}

function Invoke-RunCleanup {
    param(
        [Parameter(Mandatory)] [string] $RunId,
        [int] $RunAttempt = 1,
        [int] $WaitMinutes = $script:CleanupTemplateWaitMinutes,
        [int] $CancelWaitMinutes = $script:CleanupCancelWaitMinutes,
        [int] $ActivityDelaySeconds = 90,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $group = Get-RunResourceGroupName -RunId $RunId -RunAttempt $RunAttempt
    $notes = @()
    $detail = Get-AzGroupDetail -Name $group
    if (-not $detail.Found) {
        if (-not $detail.NotFound) {
            Add-StepSummary -Line (New-CleanupSummaryLine -Title 'Opruimen van deze run' -Outcome @() -Note @("De resource group $group is niet te lezen: $($detail.Error). Er is niets verwijderd."))
            throw "De resource group $group is niet te lezen, dus het opruimen weet niet of hij van deze run is. Er is niets verwijderd."
        }
        Add-StepSummary -Line (New-CleanupSummaryLine -Title 'Opruimen van deze run' -Outcome @() -Note @("De resource group $group bestond niet. Er was niets op te ruimen."))
        return
    }
    # Een tag is te wijzigen en een naam kan ook iemand anders gelden. Alleen een groep met de tags van deze run wordt opgeruimd.
    $problems = @(Get-AzRunGroupTagProblem -Tags $detail.Tags -RunId $RunId)
    if ($problems.Count -gt 0) {
        Add-StepSummary -Line (New-CleanupSummaryLine -Title 'Opruimen van deze run' -Outcome @() -Note @("GEWEIGERD: de resource group $group is niet van deze run ($($problems -join '; ')). De pipeline verwijdert er niets uit en verwijdert de groep niet."))
        throw "De resource group $group heeft niet de tags van deze run ($($problems -join '; ')). Er is niets verwijderd."
    }
    $started = & $Clock
    $outcome = Remove-RunLeftover -Group $group -WaitMinutes $WaitMinutes -CancelWaitMinutes $CancelWaitMinutes -Sleep $Sleep -Clock $Clock
    $activity = $null
    try {
        $names = @($group) + @(@($outcome.Templates) | ForEach-Object { $_.StagingGroup } | Where-Object { $_ })
        & $Sleep $ActivityDelaySeconds
        $activity = Get-AzUsedOperation -ResourceGroup $names -StartUtc $started -EndUtc (& $Clock)
    }
    catch {
        $notes += "Het activiteitenlogboek is niet gelezen: $(ConvertTo-SafeText -Text $_.Exception.Message)"
    }
    Add-StepSummary -Line (New-CleanupSummaryLine -Title 'Opruimen van deze run' -Outcome @($outcome) -Note $notes -Activity $activity)
    if (@($outcome.Remaining).Count -gt 0) {
        throw "Er is iets achtergebleven na het opruimen: $(@($outcome.Remaining) -join '; ')."
    }
}

function Invoke-LeftoverCleanup {
    param(
        [int] $OlderThanHours = 3,
        [int] $WaitMinutes = $script:CleanupTemplateWaitMinutes,
        [int] $CancelWaitMinutes = $script:CleanupCancelWaitMinutes,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    if ($OlderThanHours -lt 0 -or $OlderThanHours -gt 720) {
        throw 'Het aantal uren ligt tussen 0 en 720.'
    }
    $now = & $Clock
    $cutoff = $now.AddHours(-$OlderThanHours)
    $notes = [System.Collections.Generic.List[string]]::new()
    $outcomes = [System.Collections.Generic.List[object]]::new()

    # De herstelrun verwijdert alleen een groep die alles heeft: de naam in de vorm van een groep van een run (met het voorvoegsel van het
    # project), de tag rise-owner=rise, een leesbare tag rise-created-utc en een tag rise-run die bij de naam past. Een tag is te
    # wijzigen, dus geen enkele tag is genoeg. Een groep die iets mist, blijft staan en krijgt een opmerking zonder zijn naam.
    foreach ($group in @(Get-AzResourceGroupInfo -NamePrefix $script:RunResourceGroupPrefix)) {
        $runId = if ($group.name -match '^rg-riseproof-image-[0-9]{1,20}(-[0-9]{1,3})?$') { Get-RunIdFromGroupName -Name $group.name } else { $null }
        if ($null -eq $runId) {
            $notes.Add('Overgeslagen: een groep met het voorvoegsel van het project heeft niet de naam van een groep van een run.')
            continue
        }
        if (-not (Test-GroupOwnedByProject -Group $group)) {
            $notes.Add("Overgeslagen: $($group.name) heeft de tag rise-owner=rise niet.")
            continue
        }
        $created = Get-GroupCreatedUtc -Group $group
        if ($null -eq $created) {
            $notes.Add("Overgeslagen: $($group.name) heeft geen leesbare tag rise-created-utc, dus de leeftijd is niet vast te stellen.")
            continue
        }
        if ((Get-TagValue -Tags (Get-AzObjectValue -InputObject $group -Name 'tags') -Name 'rise-run') -cne $runId) {
            $notes.Add("Overgeslagen: de tag rise-run van $($group.name) past niet bij de naam.")
            continue
        }
        if ($OlderThanHours -gt 0 -and $created -gt $cutoff) {
            $notes.Add("Overgeslagen: $($group.name) is jonger dan $OlderThanHours uur.")
            continue
        }
        $outcomes.Add((Remove-RunLeftover -Group $group.name -WaitMinutes $WaitMinutes -CancelWaitMinutes $CancelWaitMinutes -Sleep $Sleep -Clock $Clock))
    }

    foreach ($staging in @(Get-AzResourceGroupInfo -NamePrefix $script:StagingPrefix)) {
        $runId = if ($staging.name -match '^IT_rg-riseproof-image-[0-9]{1,20}(-[0-9]{1,3})?_[A-Za-z0-9-]{1,64}_[0-9A-Fa-f-]{36}$') { Get-RunIdFromGroupName -Name $staging.name } else { $null }
        if ($null -eq $runId) {
            $notes.Add('Overgeslagen: een groep met het voorvoegsel van een staging-groep van het project heeft niet de vorm van zo''n groep.')
            continue
        }
        if (-not (Test-GroupOwnedByProject -Group $staging)) {
            $notes.Add("Overgeslagen: $($staging.name) heeft de tag rise-owner=rise niet.")
            continue
        }
        $created = Get-GroupCreatedUtc -Group $staging
        if ($null -eq $created) {
            $notes.Add("Overgeslagen: $($staging.name) heeft geen leesbare tag rise-created-utc, dus de leeftijd is niet vast te stellen.")
            continue
        }
        if ((Get-TagValue -Tags (Get-AzObjectValue -InputObject $staging -Name 'tags') -Name 'rise-run') -cne $runId) {
            $notes.Add("Overgeslagen: de tag rise-run van $($staging.name) past niet bij de naam.")
            continue
        }
        if ($OlderThanHours -gt 0 -and $created -gt $cutoff) {
            $notes.Add("Overgeslagen: $($staging.name) is jonger dan $OlderThanHours uur.")
            continue
        }
        if (-not (Test-AzResourceGroup -Name $staging.name)) { continue }
        $gone = Remove-AzOrphanStagingGroup -Name $staging.name -Sleep $Sleep -Clock $Clock
        $outcomes.Add([pscustomobject]@{
                Group = '(achtergebleven staging-groep)'
                Templates = @()
                Remaining = $(if ($gone) { @() } else { @("staging-groep $($staging.name)") })
                GroupRemoved = $gone
            })
    }

    Add-StepSummary -Line (New-CleanupSummaryLine -Title "Herstelrun: opruimen van wat ouder is dan $OlderThanHours uur" -Outcome @($outcomes) -Note @($notes))
    $left = @($outcomes | ForEach-Object { @($_.Remaining) } | Where-Object { $_ })
    if ($left.Count -gt 0) {
        throw "Er is iets achtergebleven na het opruimen: $($left -join '; ')."
    }
}

if ($MyInvocation.InvocationName -eq '.') {
    return
}

switch ($Mode) {
    'Run' { Invoke-RunCleanup -RunId $RunId -RunAttempt $RunAttempt -WaitMinutes $WaitMinutes -CancelWaitMinutes $CancelWaitMinutes }
    'Leftovers' { Invoke-LeftoverCleanup -OlderThanHours $OlderThanHours -WaitMinutes $WaitMinutes -CancelWaitMinutes $CancelWaitMinutes }
    default { throw 'Gebruik: Invoke-ImageCleanup.ps1 -Mode Run|Leftovers' }
}
