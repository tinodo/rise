[CmdletBinding()]
param(
    [ValidateSet('Run', 'Leftovers')]
    [string] $Mode,
    [string] $RunId,
    [int] $RunAttempt = 1,
    [int] $OlderThanHours = 3,
    [int] $WaitMinutes = 45
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Opruimen. Mode Run ruimt de resources van deze run op: het sjabloon eerst (dan verwijdert Image Builder de IT_-groep),
# daarna de resource group van de run. Mode Leftovers is de herstelrun: het ruimt wat eerdere runs achterlieten,
# maar alleen objecten met het voorvoegsel van het project en de tag rise-owner=rise, en alleen als ze ouder zijn dan het
# gevraagde aantal uren. Elke stap controleert achteraf of het object weg is. Blijft er iets staan, dan mislukt de stap.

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

function Remove-AzOrphanStagingGroup {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [int] $WaitMinutes = 30,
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
        [int] $WaitMinutes = 45,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $outcome = [ordered]@{ Group = $Group; Templates = @(); Remaining = @(); GroupRemoved = $false; VirtualMachines = $null }
    # De test-VM's van een run gaan expliciet weg, ook als de run mislukte of werd afgebroken. De groep gaat er daarna mee weg.
    $outcome.VirtualMachines = Remove-RunVirtualMachine -Group $Group
    $templates = [System.Collections.Generic.List[object]]::new()
    foreach ($name in @(Get-AzImageTemplateName -ResourceGroup $Group)) {
        $templates.Add((Remove-AzImageTemplateWithStaging -ResourceGroup $Group -Name $name -WaitMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock))
    }
    $outcome.Templates = @($templates)
    $remaining = [System.Collections.Generic.List[string]]::new()
    foreach ($template in $templates) {
        if (-not $template.StagingGone) { $remaining.Add("staging-groep $($template.StagingGroup)") }
    }
    foreach ($left in @(Get-AzImageTemplateName -ResourceGroup $Group)) { $remaining.Add("sjabloon $left") }
    foreach ($staging in @(Get-AzResourceGroupInfo -NamePrefix ('IT_' + $Group + '_'))) { $remaining.Add("staging-groep $($staging.name)") }
    if ($remaining.Count -eq 0) {
        $outcome.GroupRemoved = Remove-AzRunResourceGroup -Name $Group -Sleep $Sleep -Clock $Clock
        if (-not $outcome.GroupRemoved) { $remaining.Add("resource group $Group") }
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
        $lines.Add("- Resource group van de run: $($item.Group); verwijderd: $(if ($item.GroupRemoved) { 'ja' } else { 'nee' })")
        $vmOutcome = Get-OptionalProperty -InputObject $item -Name 'VirtualMachines'
        if ($null -ne $vmOutcome) {
            if (-not $vmOutcome.Readable) {
                $lines.Add("- Test-VM's in de groep: de lijst is niet te lezen; de groep wordt toch verwijderd, dus de VM's gaan er mee weg")
            }
            else {
                $lines.Add("- Test-VM's in de groep voor het opruimen: $(@($vmOutcome.Removed).Count + @($vmOutcome.Failed).Count); expliciet verwijderd: $(@($vmOutcome.Removed).Count)$(if (@($vmOutcome.Removed).Count -gt 0) { ' (' + (@($vmOutcome.Removed) -join ', ') + ')' } else { '' })")
            }
            foreach ($failedVm in @($vmOutcome.Failed)) { $lines.Add("- NIET expliciet verwijderd: VM $failedVm (de verwijdering van de groep volgt)") }
        }
        foreach ($template in @($item.Templates)) {
            $lines.Add("- Sjabloon $($template.Template) verwijderd: ja; staging-groep $($template.StagingGroup)")
            $lines.Add("  - verdwenen na het verwijderen van het sjabloon: $(if ($template.StagingGone) { 'ja, na ' + $template.WaitedMinutes + ' minuten' } else { 'nee, nog aanwezig na ' + $template.WaitedMinutes + ' minuten' })")
            $lines.Add("  - tags: $(ConvertTo-TagText -Tags $template.Tags); managedBy: $(if ($template.ManagedBy) { $template.ManagedBy } else { 'leeg' })")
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
    if ($Outcome.Count -gt 0) {
        $lines.Add("- Opruimen van sjabloon, Container Instance en IT_-groep: $(if ($failed.Count -eq 0 -and -not $blocked) { 'geslaagd' } else { 'NIET geslaagd' })")
    }
    if ($blocked -or $failed.Count -gt 0) {
        $lines.Add('- Een slot op de resource group van het bouwnetwerk kan het opruimen van de Container Instance blokkeren. Dat staat niet in de documentatie. Contributor kan geen sloten verwijderen. Zie de melding van de mislukte actie hieronder.')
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
        [int] $WaitMinutes = 45,
        [int] $ActivityDelaySeconds = 90,
        [scriptblock] $Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock] $Clock = { [DateTime]::UtcNow }
    )

    $group = Get-RunResourceGroupName -RunId $RunId -RunAttempt $RunAttempt
    $notes = @()
    if (-not (Test-AzResourceGroup -Name $group)) {
        Add-StepSummary -Line (New-CleanupSummaryLine -Title 'Opruimen van deze run' -Outcome @() -Note @("De resource group $group bestond niet. Er was niets op te ruimen."))
        return
    }
    $started = & $Clock
    $outcome = Remove-RunLeftover -Group $group -WaitMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock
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
        [int] $WaitMinutes = 45,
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

    foreach ($group in @(Get-AzResourceGroupInfo -NamePrefix $script:RunResourceGroupPrefix)) {
        if (-not (Test-GroupOwnedByProject -Group $group)) {
            $notes.Add("Overgeslagen: $($group.name) heeft de tag rise-owner=rise niet.")
            continue
        }
        $created = Get-GroupCreatedUtc -Group $group
        if ($OlderThanHours -gt 0 -and $null -eq $created) {
            $notes.Add("Overgeslagen: $($group.name) heeft geen leesbare tag rise-created-utc, dus de leeftijd is niet vast te stellen.")
            continue
        }
        if ($OlderThanHours -gt 0 -and $created -gt $cutoff) {
            $notes.Add("Overgeslagen: $($group.name) is jonger dan $OlderThanHours uur.")
            continue
        }
        $outcomes.Add((Remove-RunLeftover -Group $group.name -WaitMinutes $WaitMinutes -Sleep $Sleep -Clock $Clock))
    }

    foreach ($staging in @(Get-AzResourceGroupInfo -NamePrefix $script:StagingPrefix)) {
        if (-not (Test-GroupOwnedByProject -Group $staging)) {
            $notes.Add("Overgeslagen: $($staging.name) heeft de tag rise-owner=rise niet.")
            continue
        }
        $created = Get-GroupCreatedUtc -Group $staging
        if ($OlderThanHours -gt 0 -and ($null -eq $created -or $created -gt $cutoff)) {
            $notes.Add("Overgeslagen: $($staging.name) is jonger dan $OlderThanHours uur of heeft geen leesbare tag rise-created-utc.")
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
    'Run' { Invoke-RunCleanup -RunId $RunId -RunAttempt $RunAttempt -WaitMinutes $WaitMinutes }
    'Leftovers' { Invoke-LeftoverCleanup -OlderThanHours $OlderThanHours -WaitMinutes $WaitMinutes }
    default { throw 'Gebruik: Invoke-ImageCleanup.ps1 -Mode Run|Leftovers' }
}
