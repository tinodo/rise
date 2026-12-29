# Helpers of the proof that runs the live engine host (rise-engine) against real Azure. None of them
# does anything in Azure, so that Test-Proofs checks them without Azure. The output of the host and its
# events hold text of Azure; what these functions return is made for the public log.

Set-StrictMode -Version Latest

$script:CodePattern = '^[A-Za-z0-9._\-]{1,80}$'

function Get-ProofField {
    param(
        [AllowNull()]
        [object] $InputObject,

        [Parameter(Mandatory)]
        [string] $Name
    )

    if ($null -eq $InputObject) {
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}

function Get-ProofTokenExpiry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $AccessToken
    )

    # The claim exp in the payload of an Azure access token. No error repeats the token.
    try {
        $parts = $AccessToken.Split('.')
        if ($parts.Count -ne 3) {
            throw 'form'
        }
        $payload = $parts[1].Replace('-', '+').Replace('_', '/')
        $payload = $payload.PadRight($payload.Length + ((4 - ($payload.Length % 4)) % 4), '=')
        $json = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($payload))
        $seconds = [long] (Get-ProofField -InputObject (ConvertFrom-Json -InputObject $json) -Name 'exp')
        if ($seconds -le 0) {
            throw 'claim'
        }
        return [System.DateTimeOffset]::FromUnixTimeSeconds($seconds).UtcDateTime
    }
    catch {
        throw 'Het einde van de geldigheid van het ARM-token is niet te lezen.'
    }
}

function New-ProofEngineConfigJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $ExamId,

        [Parameter(Mandatory)]
        [string] $TenantId,

        [Parameter(Mandatory)]
        [ValidatePattern('^\d{4}-\d{2}-\d{2}$')]
        [string] $DeleteAfter,

        [Parameter(Mandatory)]
        [ValidateRange(1, 100)]
        [int] $MaxVms,

        [Parameter(Mandatory)]
        [ValidateRange(1, 1440)]
        [int] $DeadlineMinutes,

        [ValidateRange(1, 5)]
        [decimal] $RolloutAttemptFactor = 1.25,

        [Parameter(Mandatory)]
        [object] $AvdNames,

        [Parameter(Mandatory)]
        [string] $AvdRegion
    )

    # The configuration of rise-engine. The file names are relative to the folder of the configuration.
    return ConvertTo-Json -Depth 5 -InputObject ([ordered]@{
        examId = $ExamId
        requirements = 'requirements.json'
        subnets = 'subnets.json'
        catalog = 'catalog'
        profileFile = 'profile.json'
        tenantId = $TenantId
        owner = 'rise-proof'
        deleteAfter = "${DeleteAfter}T23:59:59Z"
        maxVms = $MaxVms
        deadlineMinutes = $DeadlineMinutes
        rolloutAttemptFactor = $RolloutAttemptFactor
        avd = [ordered]@{
            resourceGroup = $AvdNames.ResourceGroup
            location = $AvdRegion
            hostPool = $AvdNames.HostPool
            applicationGroup = $AvdNames.ApplicationGroup
            workspace = $AvdNames.Workspace
        }
    })
}

function Get-ProofProblemLabel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Text
    )

    # A problem of the host is 'where: code: text'. The text can be Azure's, so only the first part and
    # the codes that follow it remain. 'where: engine: text' is RISE's own sentence and stays whole.
    $own = [regex]::Match($Text, '^(?<where>[^:]+): engine: (?<sentence>.*)$')
    if ($own.Success) {
        return "$($own.Groups['where'].Value): $($own.Groups['sentence'].Value)"
    }
    $parts = @($Text -split ':\s+')
    $label = [System.Collections.Generic.List[string]]::new()
    $label.Add($parts[0])
    for ($index = 1; $index -lt $parts.Count; $index++) {
        if ($parts[$index] -notmatch $script:CodePattern) {
            break
        }
        $label.Add($parts[$index])
    }
    return $label -join ': '
}

function ConvertTo-ProofHostLogLine {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string] $Line
    )

    # Which line of rise-engine may reach the public log, and in what form; $null means: not shown.
    # The report that the host prints at the end is not shown: the summary is made from its file.
    if ($Line -cmatch '^(Plan: |t=\d+s ready |Capacity could not be read |A person is needed: |Configuration error: )') {
        return $Line
    }
    # The AVD state of a VM: only names that RISE and the AVD enumerations use.
    if ($Line -cmatch '^t=\d+s avd [A-Za-z0-9-]+ status=[A-Za-z]+ ready=(yes|no) heartbeat=(-?\d+s|none)( failed=[A-Za-z]+(,[A-Za-z]+)*)?$') {
        return $Line
    }
    if ($Line -cmatch '^Tick failed: ') {
        return 'Tick failed (de melding van Azure staat niet in dit log).'
    }
    if ($Line -cmatch '^Failed: (?<type>[A-Za-z0-9_.]+): (?<text>.*)$') {
        # The messages of these types come from RISE itself, not from Azure.
        if ($Matches['type'] -in @('ArgumentException', 'InvalidOperationException', 'FormatException')) {
            return $Line
        }
        return "Failed: $($Matches['type'])"
    }
    if ($Line -cmatch '^Unhandled exception\. (?<type>[A-Za-z0-9_.]+)') {
        return "Unhandled exception: $($Matches['type'])"
    }
    return $null
}

function Get-ProofEventTimeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [datetime] $StartUtc,

        [ValidateRange(10, 5000)]
        [int] $MaxLines = 400
    )

    # One line per decision of the engine, without the observations. Never the message of a failure:
    # that can be text of Azure.
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        if ([string]::IsNullOrWhiteSpace($raw)) {
            continue
        }
        try {
            $entry = Get-ProofField -InputObject (ConvertFrom-Json -InputObject $raw) -Name 'event'
        }
        catch {
            continue
        }
        $action = [string] (Get-ProofField -InputObject $entry -Name 'action')
        if (-not $action -or $action -eq 'Observe') {
            continue
        }
        $atUtc = Get-ProofField -InputObject $entry -Name 'atUtc'
        $seconds = if ($atUtc) {
            [long] [math]::Round((([datetime] $atUtc).ToUniversalTime() - $StartUtc.ToUniversalTime()).TotalSeconds)
        }
        else {
            0
        }
        $text = [System.Collections.Generic.List[string]]::new()
        $text.Add(('+{0}s' -f $seconds).PadLeft(7))
        $seat = Get-ProofField -InputObject $entry -Name 'seatNumber'
        if ($null -ne $seat) {
            $text.Add("stoel $seat v$(Get-ProofField -InputObject $entry -Name 'seatVersion')")
        }
        $text.Add($action)
        $state = [string] (Get-ProofField -InputObject $entry -Name 'state')
        if ($state) {
            $text.Add($state)
        }
        $rule = [string] (Get-ProofField -InputObject $entry -Name 'ruleOrParameter')
        if ($rule -match '^[A-Za-z0-9._:\- ]{1,80}$') {
            $text.Add($rule)
        }
        $failure = Get-ProofField -InputObject $entry -Name 'failure'
        if ($null -ne $failure) {
            $parts = @(
                [string] (Get-ProofField -InputObject $failure -Name 'reason')
                [string] (Get-ProofField -InputObject $failure -Name 'kind')
            )
            $signal = Get-ProofField -InputObject $failure -Name 'signal'
            $code = [string] (Get-ProofField -InputObject $signal -Name 'code')
            if ($code -match $script:CodePattern) {
                $parts += $code
            }
            $status = Get-ProofField -InputObject $signal -Name 'httpStatus'
            if ($null -ne $status) {
                $parts += "HTTP $status"
            }
            $text.Add('fout: ' + (@($parts | Where-Object { $_ }) -join ', '))
        }
        $lines.Add($text -join '  ')
    }
    if ($lines.Count -le $MaxLines) {
        return @($lines)
    }
    $head = [int] [math]::Floor($MaxLines / 2)
    $tail = $MaxLines - $head
    return @(
        @($lines.GetRange(0, $head))
        "... $($lines.Count - $MaxLines) regels weggelaten ..."
        @($lines.GetRange($lines.Count - $tail, $tail))
    )
}

function Format-ProofEngineSummary {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Report,

        [Parameter(Mandatory)]
        [int] $ExitCode,

        [Parameter(Mandatory)]
        [int] $Reserve
    )

    $text = [System.Collections.Generic.List[string]]::new()
    $text.Add('## Motor op echte Azure')
    $text.Add('')
    if ($null -eq $Report) {
        $text.Add("De motor schreef geen rapport (exitcode $ExitCode).")
        return $text -join "`n"
    }
    $value = { param($Name) Get-ProofField -InputObject $Report -Name $Name }
    $pairs = {
        param($Name)
        $source = Get-ProofField -InputObject $Report -Name $Name
        if ($null -eq $source) {
            return '-'
        }
        $list = @($source.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" })
        if ($list.Count -eq 0) {
            return '-'
        }
        return $list -join ', '
    }
    $seconds = & $value 'secondsToReady'
    $ready = if ($null -eq $seconds) {
        'niet bereikt'
    }
    else {
        ([int] [math]::Round([double] $seconds)).ToString([System.Globalization.CultureInfo]::InvariantCulture) + ' s'
    }
    $text.Add('| Onderwerp | Gemeten |')
    $text.Add('|---|---|')
    $text.Add("| Uitkomst | $(& $value 'outcome') (exitcode $ExitCode) |")
    $text.Add("| Plaatsen klaar | $(& $value 'readyPlaces') van $(& $value 'requiredPlaces') |")
    $text.Add("| VM's klaar | $(& $value 'readyVms'); nodig voor de plaatsen: $(& $value 'requiredVms'); gevraagde reserve: $Reserve |")
    $text.Add("| Tijd tot alle plaatsen klaar waren | $ready |")
    $text.Add("| Rondes van de motor; aanroepen naar Azure | $(& $value 'ticks'); $(& $value 'externalCalls') |")
    $text.Add("| Stoelen | $(& $pairs 'seats') |")
    $text.Add("| Mislukte pogingen per reden | $(& $pairs 'failedAttempts') |")
    foreach ($section in @(
        @{ Name = 'notifications'; Title = 'Een mens is nodig' },
        @{ Name = 'planRisks'; Title = 'Risico''s in het plan' }
    )) {
        $items = @(& $value $section.Name | Where-Object { $_ })
        if ($items.Count -gt 0) {
            $text.Add('')
            $text.Add("### $($section.Title)")
            foreach ($item in $items) {
                $text.Add("- $item")
            }
        }
    }
    $problems = & $value 'problems'
    $counts = [ordered]@{}
    if ($null -ne $problems) {
        foreach ($property in $problems.PSObject.Properties) {
            $label = Get-ProofProblemLabel -Text $property.Name
            $counts[$label] = [int] $property.Value + [int] $counts[$label]
        }
    }
    if ($counts.Count -gt 0) {
        $text.Add('')
        $text.Add('### Problemen (alleen de codes)')
        foreach ($entry in $counts.GetEnumerator()) {
            $text.Add("- $($entry.Value)x $($entry.Key)")
        }
    }
    return $text -join "`n"
}

Export-ModuleMember -Function @(
    'Get-ProofTokenExpiry',
    'New-ProofEngineConfigJson',
    'Get-ProofProblemLabel',
    'ConvertTo-ProofHostLogLine',
    'Get-ProofEventTimeline',
    'Format-ProofEngineSummary'
)
