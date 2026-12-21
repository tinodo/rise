# probe.ps1 - het controlescript van RISE (op de VM: C:\RISE\probe.ps1).
# Schrijft precies een compact JSON-document naar de uitvoer en niets anders (schema:
# image/schemas/probe.schema.json, kleiner dan 3500 bytes). Het script gooit nooit een fout:
# bij een interne fout is het resultaat ready false met de reden probe-error. De afsluitcode is altijd 0;
# het oordeel staat in ready.
[CmdletBinding()]
param(
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [string] $ShellPath,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

$json = $null
try {
    Set-StrictMode -Version Latest
    if (-not $LibPath) {
        $candidates = @((Join-Path $PSScriptRoot 'bin\lib'), (Join-Path $PSScriptRoot 'scripts\lib'), (Join-Path $PSScriptRoot 'lib'))
        foreach ($candidate in $candidates) {
            if (Test-Path -LiteralPath (Join-Path $candidate 'RiseVm.psm1')) {
                $LibPath = $candidate
                break
            }
        }
        if (-not $LibPath) { $LibPath = $candidates[0] }
    }
    Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
    # De andere twee modules zijn nodig voor een deel van de controles. Ontbreken ze, dan melden die
    # controles dat zelf (provider-fout) en blijft de rest werken.
    foreach ($name in 'RisePolicy', 'RiseAppControl') {
        try {
            Import-Module -Name (Join-Path $LibPath ($name + '.psm1')) -Force -Global -DisableNameChecking -ErrorAction Stop
        }
        catch {
            Write-Verbose ($name + ' niet geladen')
        }
    }
    Set-RiseRoot -Path $Root
    if ($null -eq $Providers) { $Providers = New-RiseDefaultProviders -ShellPath $ShellPath }
    $readiness = Get-RiseReadiness -Providers $Providers
    $time = [datetime]::UtcNow
    if ($Providers.ContainsKey('Now') -and $null -ne $Providers['Now']) { $time = [datetime] (& $Providers['Now']) }
    $json = New-RiseProbeResult -Readiness $readiness -ImageInfo (Get-RiseImageInfo) -ProfileId $readiness.ProfileId -Time $time
}
catch {
    $json = $null
}

if ([string]::IsNullOrEmpty($json)) {
    $stamp = '1970-01-01T00:00:00Z'
    try { $stamp = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } catch { $stamp = '1970-01-01T00:00:00Z' }
    $json = '{"schema":1,"ready":false,"imageVersion":null,"windowsBuild":null,"profile":null,"reasons":["probe-error"],"checks":{},"time":"' + $stamp + '"}'
}
Write-Output $json
exit 0
