Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Een live test past echt iets toe op Windows. Dat mag alleen op de
# wegwerp-runner van GitHub (workflow image-live-tests.yml), nooit op een
# werkplek. Elke live test roept Assert-LiveEnvironment aan als eerste stap.
function Assert-LiveEnvironment {
    [CmdletBinding()]
    param()

    $problems = @()
    if ($env:GITHUB_ACTIONS -ne 'true') {
        $problems += 'GITHUB_ACTIONS is niet true'
    }
    if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
        $problems += 'RUNNER_ENVIRONMENT is niet github-hosted'
    }
    if ($env:RISE_LIVE_TESTS -ne '1') {
        $problems += 'RISE_LIVE_TESTS is niet 1'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        $problems += 'het proces draait niet als beheerder'
    }
    if ($problems.Count -gt 0) {
        throw ('Weigert een live test te draaien buiten de wegwerp-runner van GitHub: ' +
            ($problems -join '; ') + '. Start live tests alleen via de workflow image-live-tests.yml.')
    }
}
