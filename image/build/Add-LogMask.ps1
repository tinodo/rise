[CmdletBinding()]
param(
    # De namen van omgevingsvariabelen met een waarde die niet in het log mag komen (de ID's uit de geheimen van de environment).
    [Parameter(Mandatory)]
    [string[]] $EnvironmentVariable
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Zet maskers voor de ID's van de aanmelding, vóór de actie azure/login draait. De actie loopt niet door Invoke-AzSafe en drukt zelf
# af wat Azure meldt, bij een mislukte aanmelding ook de tekst van Entra ID. GitHub maskeert de waarde van een geheim zelf al; deze stap
# voegt de vormen toe die een melding ook kan hebben: kleine letters, hoofdletters en een GUID zonder streepjes. Elke regel hieronder
# is een opdracht voor de runner (::add-mask::). De runner toont zo'n regel niet in het log (zie Runner.Worker/ActionCommandManager.cs:
# AddMaskCommandExtension heeft OmitEcho = true) en maskeert de waarde daarna in alle uitvoer van de job. Het script drukt verder niets af.

function Get-MaskVariant {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Value
    )

    $variants = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in @($Value, $Value.ToLowerInvariant(), $Value.ToUpperInvariant())) {
        if (-not $variants.Contains($candidate)) { $variants.Add($candidate) }
        if ($candidate -match '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$') {
            $compact = $candidate.Replace('-', '')
            if (-not $variants.Contains($compact)) { $variants.Add($compact) }
        }
    }
    return @($variants)
}

$empty = [System.Collections.Generic.List[string]]::new()
$count = 0
foreach ($name in $EnvironmentVariable) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($value) -or $value -match '[\r\n]') {
        $empty.Add($name)
        continue
    }
    foreach ($variant in @(Get-MaskVariant -Value $value.Trim())) {
        Write-Output "::add-mask::$variant"
        $count++
    }
}
if ($empty.Count -gt 0) {
    throw "De omgevingsvariabelen $($empty -join ', ') zijn leeg of bestaan niet uit een regel. Controleer de drie geheimen AZURE_CLIENT_ID, AZURE_TENANT_ID en AZURE_SUBSCRIPTION_ID van de environment azure-proof."
}
Write-Output "Maskers gezet voor $($EnvironmentVariable.Count) waarden ($count vormen)."
