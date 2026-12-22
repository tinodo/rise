Set-StrictMode -Version Latest

# Gedeeld door Test-AppLockerPolicy.ps1 en Live-AppLocker-Student.ps1: vragen aan Test-AppLockerPolicy over wat een student
# (of een beheerder) wel en niet kan starten. Test-AppLockerPolicy leest een beleidsbestand en zet niets. Het draait in een
# kindproces met 64-bits Windows PowerShell, want de module AppLocker hoort daar. Alleen functies; dit bestand voert niets uit.

function Get-AppLockerEvalHost {
    $host64 = Join-Path $env:WINDIR 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $host64) { return $host64 }
    return (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe')
}

# Elke vraag heeft Id, Xml (pad van het beleidsbestand), User (een SID, of een accountnaam) en Path.
# Het antwoord is een hashtable van Id naar @{ Decision; Rule }; bij een fout is Decision 'FOUT' en staat de melding in Rule.
# Is de module AppLocker er niet, dan is het antwoord $null.
function Invoke-AppLockerQueries {
    param(
        [Parameter(Mandatory)] [object[]] $Queries,
        [Parameter(Mandatory)] [string] $Workspace
    )
    $queryFile = Join-Path $Workspace ('applocker-queries-' + [guid]::NewGuid().ToString('N') + '.json')
    $scriptFile = Join-Path $Workspace ('applocker-queries-' + [guid]::NewGuid().ToString('N') + '.ps1')
    [System.IO.File]::WriteAllText($queryFile, (ConvertTo-Json -InputObject @($Queries) -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    $child = @'
$ErrorActionPreference = 'Stop'
if (-not (Get-Module -ListAvailable -Name AppLocker)) { 'GEEN-APPLOCKER'; exit 0 }
Import-Module AppLocker
$queries = Get-Content -LiteralPath $args[0] -Raw -Encoding UTF8 | ConvertFrom-Json
foreach ($query in $queries) {
    try {
        if (-not (Test-Path -LiteralPath $query.Path)) { ($query.Id + "`tBESTAAT-NIET`t"); continue }
        $user = [string] $query.User
        if ($user -match '^S-1-') { $user = (New-Object System.Security.Principal.SecurityIdentifier($user)).Translate([System.Security.Principal.NTAccount]).Value }
        $result = Test-AppLockerPolicy -XmlPolicy $query.Xml -Path $query.Path -User $user -ErrorAction Stop
        ($query.Id + "`t" + $result.PolicyDecision + "`t" + $result.MatchingRule)
    }
    catch {
        ($query.Id + "`tFOUT`t" + ($_.Exception.Message -replace '\s+', ' '))
    }
}
'@
    [System.IO.File]::WriteAllText($scriptFile, $child, (New-Object System.Text.UTF8Encoding($false)))
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& (Get-AppLockerEvalHost) -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scriptFile $queryFile 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
        Remove-Item -LiteralPath $queryFile, $scriptFile -Force -ErrorAction SilentlyContinue
    }
    if ($exitCode -ne 0) { throw ('het kindproces voor Test-AppLockerPolicy gaf exitcode ' + $exitCode + ': ' + ($output -join ' | ')) }
    if ($output -contains 'GEEN-APPLOCKER') { return $null }
    $answers = @{}
    foreach ($line in $output) {
        $parts = $line -split "`t", 3
        if ($parts.Count -eq 3) { $answers[$parts[0]] = @{ Decision = $parts[1]; Rule = $parts[2] } }
    }
    return $answers
}

# Kopieert programma's van Windows naar een proefmap, zodat een kopie van een verboden programma naast een applicatie of in
# een map van de student kan staan. Geeft een hashtable van Id naar het pad van de kopie. Een bron die er niet is, wordt overgeslagen.
function New-AppLockerSandbox {
    param([Parameter(Mandatory)] [string] $Root)
    $system32 = Join-Path $env:WINDIR 'System32'
    $layout = @(
        @{ Id = 'app'; Path = 'apps\demo\app.exe'; Source = 'whoami.exe' }
        @{ Id = 'app-sibling-cmd'; Path = 'apps\demo\cmd.exe'; Source = 'cmd.exe' }
        @{ Id = 'app-sibling-other'; Path = 'apps\demo\other.exe'; Source = 'hostname.exe' }
        @{ Id = 'vendor-whoami'; Path = 'apps\vendor\whoami.exe'; Source = 'whoami.exe' }
        @{ Id = 'vendor-cmd'; Path = 'apps\vendor\cmd.exe'; Source = 'cmd.exe' }
        @{ Id = 'student-cmd'; Path = 'student\cmd.exe'; Source = 'cmd.exe' }
        @{ Id = 'student-powershell'; Path = 'student\powershell.exe'; Source = 'WindowsPowerShell\v1.0\powershell.exe' }
        @{ Id = 'student-reg'; Path = 'student\reg.exe'; Source = 'reg.exe' }
    )
    $paths = @{}
    foreach ($item in $layout) {
        $source = Join-Path $system32 $item.Source
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
        $target = Join-Path $Root $item.Path
        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
        Copy-Item -LiteralPath $source -Destination $target
        $paths[$item.Id] = $target
    }
    return $paths
}

# De verboden hulpprogramma's uit applocker.json die op deze machine staan: Id (de bestandsnaam) naar het pad.
function Get-AppLockerToolPaths {
    param([Parameter(Mandatory)] [string] $PolicyRoot)
    $data = Get-Content -LiteralPath (Join-Path $PolicyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
    $folders = @(
        (Join-Path $env:WINDIR 'System32'), $env:WINDIR, (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0'),
        (Join-Path $env:WINDIR 'System32\OpenSSH')
    )
    $found = @{}
    foreach ($tool in @($data.toolRules.tools)) {
        $file = [string] $tool.file
        if ($found.ContainsKey($file)) { continue }
        foreach ($folder in $folders) {
            $candidate = Join-Path $folder $file
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { $found[$file] = $candidate; break }
        }
    }
    return $found
}
