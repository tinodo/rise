Set-StrictMode -Version Latest

# Dit is de enige plek in de repository waar `az` wordt aangeroepen. Elke andere stap gebruikt Invoke-AzSafe.
# De helper geeft altijd --subscription mee, drukt nooit ruwe uitvoer af en vervangt elke GUID door <id>.

$script:GuidBody = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$script:GuidPattern = '(?i)' + $script:GuidBody
$script:BareGuidPattern = '(?i)(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])'
$script:AzRunner = $null
$script:AzSafeRoleActions = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$script:AzSafeSecrets = [System.Collections.Generic.List[string]]::new()

# Alleen deze opdrachten zijn nodig voor de image-keten. Alles anders weigert de helper. Sloten (lock) mag de keten alleen
# lezen. Een slot maken of verwijderen, een rol maken of toewijzen en een provider registreren staat er bewust niet op.
# Bij uitrollen mogen alleen create, show en validate in een resource group. validate maakt niets: het controleert het sjabloon
# vooraf. Een uitrol verwijderen of annuleren, what-if en uitrollen op een ander niveau (subscription, tenant) staan er niet op.
$script:AllowedAzCommands = @(
    '^group (create|delete|exists|list|show|wait)$',
    '^deployment group (create|show|validate)$',
    '^image builder (run|show|show-runs|cancel|delete|list)$',
    '^sig image-version (list|show|update)$',
    '^resource list$',
    '^provider show$',
    '^monitor activity-log list$',
    '^lock list$',
    '^vm (get-instance-view|restart|delete|list)$',
    '^vm run-command invoke$'
)

# De controle (mode check) leest en valideert alleen. Zolang Enable-AzSafeCheckOnly aan staat, weigert de helper elke opdracht die niet
# op deze lijst staat, ook als hij op de lijst hierboven staat: een opdracht die iets maakt, wijzigt, verwijdert of uitvoert kan dan niet.
$script:CheckOnlyAzCommands = @(
    '^group (exists|list|show)$',
    '^deployment group (show|validate)$',
    '^image builder (show|show-runs|list)$',
    '^sig image-version (list|show)$',
    '^resource list$',
    '^provider show$',
    '^monitor activity-log list$',
    '^lock list$',
    '^vm (get-instance-view|list)$'
)
$script:AzSafeCheckOnly = $false

function ConvertTo-SafeText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }
    $safe = $Text
    foreach ($secret in $script:AzSafeSecrets) {
        $safe = $safe.Replace($secret, '<geheim>')
        $escaped = [Uri]::EscapeDataString($secret)
        if ($escaped -cne $secret) {
            $safe = $safe.Replace($escaped, '<geheim>')
        }
        $json = (ConvertTo-Json -InputObject $secret -Compress).Trim('"')
        if ($json -cne $secret) {
            $safe = $safe.Replace($json, '<geheim>')
        }
    }
    $safe = [regex]::Replace($safe, $script:GuidPattern, '<id>')
    return [regex]::Replace($safe, $script:BareGuidPattern, '<id>')
}

# Een geheim dat de pipeline zelf maakt (zoals het beheerderswachtwoord van een test-VM) moet vóór het gebruik hier staan.
# Daarna vervangt ConvertTo-SafeText het in elke tekst door <geheim>, ook in de vorm met JSON- of URL-tekens.
function Register-AzSafeSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    if ($Value.Length -lt 8) {
        throw 'Een geheim van minder dan 8 tekens is te kort om veilig weg te lakken.'
    }
    if (-not $script:AzSafeSecrets.Contains($Value)) {
        $script:AzSafeSecrets.Add($Value)
    }
}

function Clear-AzSafeSecret {
    [CmdletBinding()]
    param()

    $script:AzSafeSecrets.Clear()
}

function Get-RoleActionsFromText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    if ([string]::IsNullOrEmpty($Text) -or
        $Text -notmatch '(?i)AuthorizationFailed|does not have authorization|not authorized|LinkedAuthorizationFailed') {
        return @()
    }
    $found = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($match in [regex]::Matches($Text, 'Microsoft\.[A-Za-z0-9]+(?:/[A-Za-z0-9*]+)+')) {
        [void] $found.Add($match.Value)
    }
    return @($found)
}

function Get-AzSafeRoleAction {
    [CmdletBinding()]
    param()

    return @($script:AzSafeRoleActions)
}

function Add-AzSafeRoleActionFromText {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Text
    )

    foreach ($action in @(Get-RoleActionsFromText -Text $Text)) {
        [void] $script:AzSafeRoleActions.Add($action)
    }
}

function Reset-AzSafeState {
    [CmdletBinding()]
    param()

    $script:AzSafeRoleActions.Clear()
    $script:AzSafeSecrets.Clear()
    $script:AzSafeCheckOnly = $false
}

function Enable-AzSafeCheckOnly {
    [CmdletBinding()]
    param()

    $script:AzSafeCheckOnly = $true
}

function Disable-AzSafeCheckOnly {
    [CmdletBinding()]
    param()

    $script:AzSafeCheckOnly = $false
}

function Set-AzSafeRunner {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [scriptblock] $Runner
    )

    $script:AzRunner = $Runner
}

function Invoke-AzProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments
    )

    $previous = $ErrorActionPreference
    $output = @()
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& az @Arguments 2>&1)
    }
    finally {
        $ErrorActionPreference = $previous
    }
    $exitVariable = Get-Variable -Scope Global -Name LASTEXITCODE -ErrorAction SilentlyContinue
    $exitCode = if ($null -eq $exitVariable) { 0 } else { [int] $exitVariable.Value }

    $stdout = [System.Collections.Generic.List[string]]::new()
    $stderr = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $output) {
        if ($item -is [System.Management.Automation.ErrorRecord]) {
            $stderr.Add([string] $item)
        }
        else {
            $stdout.Add([string] $item)
        }
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        StdOut = @($stdout)
        StdErr = @($stderr)
    }
}

function Test-AzSafeCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [switch] $CheckOnly
    )

    # Alleen de woorden vóór de eerste optie vormen de opdracht. Zo kan een waarde achter een optie (--name list)
    # nooit voor een deel van de opdracht doorgaan.
    $words = [System.Collections.Generic.List[string]]::new()
    foreach ($argument in $Arguments) {
        if ($argument -like '-*') {
            break
        }
        $words.Add($argument)
        if ($words.Count -ge 3) {
            break
        }
    }
    $patterns = if ($CheckOnly) { $script:CheckOnlyAzCommands } else { $script:AllowedAzCommands }
    foreach ($length in 2, 3) {
        if ($words.Count -ge $length) {
            $command = ($words | Select-Object -First $length) -join ' '
            foreach ($pattern in $patterns) {
                if ($command -match $pattern) {
                    return $true
                }
            }
        }
    }
    return $false
}

function Invoke-AzSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]] $Arguments,

        [string] $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID,

        [string] $Description,

        [switch] $AllowFailure,

        [switch] $Quiet,

        [switch] $ShowOutput
    )

    if ($SubscriptionId -notmatch ('(?i)^' + $script:GuidBody + '$')) {
        throw 'AZURE_SUBSCRIPTION_ID ontbreekt of is geen GUID. Een az-aanroep zonder --subscription is niet toegestaan.'
    }
    if ($Arguments.Count -eq 0 -or $Arguments[0] -like '-*') {
        throw 'Een az-aanroep begint met een opdracht.'
    }
    if ($Arguments -contains '--subscription' -or $Arguments -contains '-s') {
        throw 'Geef --subscription niet mee: Invoke-AzSafe voegt het zelf toe.'
    }
    if ($Arguments[0] -in @('login', 'logout', 'account')) {
        throw 'Aanmelden en het standaard-subscription wijzigen horen niet bij de pipeline: de aanmelding doet azure/login.'
    }
    if (-not (Test-AzSafeCommand -Arguments $Arguments)) {
        throw "Deze az-opdracht staat niet op de lijst van Invoke-AzSafe: $(@($Arguments | Select-Object -First 3) -join ' ')"
    }
    if ($script:AzSafeCheckOnly -and -not (Test-AzSafeCommand -Arguments $Arguments -CheckOnly)) {
        throw "De controle leest en valideert alleen. Deze az-opdracht maakt of wijzigt mogelijk iets en is daarom geweigerd: $(@($Arguments | Select-Object -First 3) -join ' ')"
    }

    $label = if ([string]::IsNullOrWhiteSpace($Description)) {
        'az ' + (@($Arguments | Where-Object { $_ -notlike '-*' } | Select-Object -First 3) -join ' ')
    }
    else {
        $Description
    }
    $finalArguments = @($Arguments) + @('--subscription', $SubscriptionId, '--only-show-errors')

    $result = if ($null -ne $script:AzRunner) {
        & $script:AzRunner $finalArguments
    }
    else {
        Invoke-AzProcess -Arguments $finalArguments
    }

    $raw = (@($result.StdOut) -join [Environment]::NewLine).Trim()
    $errorText = (@($result.StdErr) -join [Environment]::NewLine).Trim()
    $success = [int] $result.ExitCode -eq 0
    $combined = if ($errorText) { $raw + [Environment]::NewLine + $errorText } else { $raw }

    Add-AzSafeRoleActionFromText -Text $combined

    $safeError = ConvertTo-SafeText -Text $errorText
    if ($safeError.Length -gt 3000) {
        $safeError = $safeError.Substring(0, 3000) + ' ...(ingekort)'
    }
    $notFound = -not $success -and $combined -match '(?i)ResourceNotFound|ResourceGroupNotFound|ParentResourceNotFound|could not be found|\(NotFound\)'
    $authorizationFailure = -not $success -and $combined -match '(?i)AuthorizationFailed|does not have authorization|not authorized'

    if (-not $Quiet) {
        Write-Host "az: $label"
        if (-not $success -and $safeError) {
            Write-Host $safeError
        }
        if ($success -and $ShowOutput -and $raw) {
            Write-Host (ConvertTo-SafeText -Text $raw)
        }
    }
    if (-not $success -and -not $AllowFailure) {
        throw "De az-opdracht is mislukt: $label (exitcode $($result.ExitCode))."
    }

    return [pscustomobject]@{
        Success = $success
        ExitCode = [int] $result.ExitCode
        Raw = $raw
        SafeError = $safeError
        NotFound = $notFound
        AuthorizationFailure = $authorizationFailure
    }
}

function ConvertFrom-AzJson {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string] $Raw
    )

    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return $null
    }
    try {
        return ($Raw | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        throw 'Het antwoord van az is geen geldige JSON.'
    }
}
