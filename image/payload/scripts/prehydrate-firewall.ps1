# prehydrate-firewall.ps1 - vult de adressen van de trefwoorden van de firewall (op de VM: C:\RISE\bin\prehydrate-firewall.ps1).
# De taak 'RISE Firewall Prehydrate' draait dit bij elke opstart als SYSTEM, 30 seconden na het opstarten. De hosts in de regels van de
# firewall (Edge-websites, KMS, ctldl, de eindpunten van pakketten en van het profiel) zijn trefwoorden met AutoResolve (Windows Firewall dynamic
# keywords): Windows zet de adressen er zelf bij zodra het filterstuurprogramma van netwerkbescherming een DNS-antwoord voor die naam ziet, en
# wist ze bij een herstart (Learn, 'Windows Firewall Dynamic Keywords'). Een regel zonder enig adres geldt niet: dan blijft de VM dicht voor die host.
# Het script leest de trefwoorden uit state\firewall-expected.json (apply-profile.ps1 schreef ze), zet een trefwoord terug dat er niet (meer) is of
# AutoResolve mist, leegt de DNS-cache van Windows (zonder dat ziet het filterstuurprogramma geen antwoord), vraagt elke host op en leest de tabel tot
# alle trefwoorden een adres hebben (hoogstens -TimeoutSeconds). Een adres dat niet mag (het platform van Azure; bij een eindpunt van het profiel ook
# een prive-adres) is een fout. Afsluitcode 0, of 25 (firewall-keyword-empty) als een trefwoord geen adres kreeg; 1 bij een andere fout.
# Zonder -Apply is dit een plan: het script leest alleen state\firewall-expected.json en wijzigt niets.
# -Providers geeft een test de lezers en schrijvers (Reader, Creator, Remover, Resolver, Flusher, Sleeper, Clock, ConflictTester).
[CmdletBinding()]
param(
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [switch] $Apply,
    [ValidateRange(1, 600)][int] $TimeoutSeconds = 90,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De standaardwaarde van -LibPath staat in het lichaam en niet in param() (README, 'Geen $PSScriptRoot in param()').
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

foreach ($moduleName in 'RiseVm', 'RisePolicy') {
    try {
        Import-Module -Name (Join-Path $LibPath ($moduleName + '.psm1')) -Force -Global -DisableNameChecking -ErrorAction Stop
    }
    catch {
        Write-Output ('FOUT: de module ' + $moduleName + ' is niet te laden uit ' + $LibPath + '.')
        exit 1
    }
}
Set-RiseRoot -Path $Root

$exitCode = 0
$lines = New-Object System.Collections.Generic.List[string]
try {
    $mode = 'plan'
    if ($Apply) {
        $mode = 'apply'
        Start-RiseLog -Name 'prehydrate'
    }
    [void] $lines.Add('prehydrate-firewall.ps1 (' + $mode + ')')
    $expected = Read-RiseJsonSafe -Path (Get-RisePath -Name FirewallExpectedFile)
    if (-not (Test-RiseObject $expected)) {
        [void] $lines.Add('FOUT: state\firewall-expected.json ontbreekt of is niet te lezen: apply-profile.ps1 heeft de firewall nog niet toegepast.')
        Write-RiseLog -Message 'prehydrate: state\firewall-expected.json ontbreekt' -Level ERROR
        $exitCode = 1
    }
    else {
        $arguments = @{ Expected = $expected; TimeoutSeconds = $TimeoutSeconds }
        if ($Apply) { $arguments['Apply'] = $true }
        if ($null -ne $Providers) { $arguments['Providers'] = $Providers }
        $outcome = Invoke-RiseFirewallPrehydrate @arguments
        if ($Apply) {
            foreach ($restored in @($outcome.Restored)) {
                Write-RiseLog -Message ('prehydrate: trefwoord ' + $restored.Host + ' ' + $restored.Action) -Level WARN
                [void] $lines.Add('trefwoord ' + $restored.Host + ': ' + $restored.Action)
            }
            if ($null -ne $outcome.Result) {
                foreach ($state in @($outcome.Result.States)) {
                    $level = 'INFO'
                    if ($state.State -cne 'ok') { $level = 'WARN' }
                    Write-RiseLog -Message ('prehydrate: ' + $state.Host + ': ' + $state.State) -Level $level
                }
            }
            try { Write-RiseLog -Message ('prehydrate: netwerkbescherming: ' + (Get-RiseNetworkProtectionFacts)) }
            catch { Write-RiseLog -Message 'prehydrate: de instellingen van netwerkbescherming zijn niet te lezen' -Level WARN }
        }
        if ($outcome.Ok) {
            [void] $lines.Add('OK: ' + $outcome.Detail)
            Write-RiseLog -Message ('prehydrate: ' + $outcome.Detail)
        }
        else {
            [void] $lines.Add('FOUT: ' + $outcome.Detail)
            Write-RiseLog -Message ('prehydrate mislukt: ' + $outcome.Detail) -Level ERROR
            $exitCode = Get-RiseApplyProfileExitCode -Code ([string] $outcome.Code)
        }
    }
}
catch {
    $exitCode = 1
    $text = ConvertTo-RiseAscii -Text ('' + $_.Exception.Message) -MaxLength 250
    [void] $lines.Add('FOUT: ' + $text)
    Write-RiseLog -Message ('prehydrate mislukt: ' + $text) -Level ERROR
}
finally {
    Stop-RiseLog
}
foreach ($line in $lines) { Write-Output (ConvertTo-RiseAscii -Text $line -MaxLength 400) }
exit $exitCode
