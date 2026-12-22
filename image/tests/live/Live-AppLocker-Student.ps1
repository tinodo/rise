Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
. (Join-Path $PSScriptRoot '..\AppLockerEvalHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub: wat een echt lokaal studentenaccount wel en niet kan starten onder het AppLocker-beleid
# van RISE. De toets maakt een tijdelijk standaardaccount, vraagt Test-AppLockerPolicy -User wat er met programma's gebeurt en
# verwijdert het account weer. Er is geen aanmelding en er wordt geen beleid gezet: Test-AppLockerPolicy leest een beleidsbestand
# en kijkt naar de groepen van het account. Wat zo niet te zien is (de service Application Identity, het echte token van een
# sessie, handhaving) staat in de README van policy\appcontrol.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
$policyRoot = Join-Path $imageRoot 'policy'
$microsoft = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'

function Invoke-Net {
    param([Parameter(Mandatory)] [string[]] $Arguments)
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& (Join-Path $env:WINDIR 'System32\net.exe') @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

Invoke-ImageTest -Name 'Live: een echt studentenaccount (alleen offline geevalueerd): wat start wel en niet onder het AppLocker-beleid van RISE' -Action {
    $work = New-TestWorkspace
    $userName = 'risestu' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $created = $false
    try {
        $password = 'Rs-' + [guid]::NewGuid().ToString('N') + '-Aa1!'
        $add = Invoke-Net -Arguments @('user', $userName, $password, '/add', '/comment:RISE test (tijdelijk)')
        Assert-Equal 0 $add.ExitCode ('net user /add: ' + ($add.Output -join ' | '))
        $created = $true
        $details = Invoke-Net -Arguments @('user', $userName)
        $groups = @($details.Output | Where-Object { $_ -match '^(Local Group Memberships|Global Group memberships)' })
        ('STUDENT: lokale groepen van het tijdelijke account: ' + (($groups -join ' ') -replace '\s+', ' ')) | Out-Host

        $sandbox = New-AppLockerSandbox -Root (Join-Path $work 'sandbox')
        $toolPaths = Get-AppLockerToolPaths -PolicyRoot $policyRoot
        $apps = @(
            [pscustomobject]@{ Path = $sandbox['app'] }
            [pscustomobject]@{ Path = $sandbox['vendor-whoami']; Publisher = $microsoft; ProductName = '*'; BinaryName = 'WHOAMI.EXE' }
        )
        $edge = ${env:ProgramFiles(x86)} + '\Microsoft\Edge\Application\msedge.exe'
        if (Test-Path -LiteralPath $edge) { $apps += [pscustomobject]@{ Path = $edge } }
        $policyPath = Join-Path $work 'student-policy.xml'
        Set-Content -LiteralPath $policyPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps) -Encoding UTF8

        $studentAccount = $env:COMPUTERNAME + '\' + $userName
        $queries = New-Object System.Collections.Generic.List[object]
        $expected = @{}
        $add = {
            param($Label, $Path, $User, $Want)
            $id = $Label + '|' + $User.Split('\')[-1]
            $queries.Add([pscustomobject]@{ Id = $id; Xml = $policyPath; User = $User; Path = $Path })
            $expected[$id] = $Want
        }
        foreach ($label in 'app', 'vendor-whoami') { if ($sandbox.ContainsKey($label)) { & $add $label $sandbox[$label] $studentAccount 'Allowed' } }
        foreach ($label in 'app-sibling-cmd', 'app-sibling-other', 'vendor-cmd', 'student-cmd', 'student-powershell', 'student-reg') {
            if ($sandbox.ContainsKey($label)) { & $add $label $sandbox[$label] $studentAccount 'Denied' }
        }
        foreach ($file in $toolPaths.Keys) { & $add ('tool ' + $file) $toolPaths[$file] $studentAccount 'Denied' }
        $system32 = Join-Path $env:WINDIR 'System32'
        foreach ($file in 'whoami.exe', 'hostname.exe', 'ipconfig.exe') {
            if (Test-Path -LiteralPath (Join-Path $system32 $file)) { & $add ('windows ' + $file) (Join-Path $system32 $file) $studentAccount 'Allowed' }
        }
        if (Test-Path -LiteralPath $edge) { & $add 'edge msedge.exe' $edge $studentAccount 'Allowed' }
        # De beheerder (de groep) tegenover de student.
        $adminAccount = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value
        foreach ($file in $toolPaths.Keys) { & $add ('tool ' + $file) $toolPaths[$file] $adminAccount 'Allowed' }

        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $work
        Assert-True ($null -ne $answers) 'de module AppLocker staat op de runner'
        foreach ($query in $queries) {
            $answer = $answers[$query.Id]
            Assert-True ($null -ne $answer) ('antwoord voor ' + $query.Id)
            Assert-True ($answer.Decision -ne 'FOUT') ('Test-AppLockerPolicy gaf een fout voor ' + $query.Id + ': ' + $answer.Rule)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            ('STUDENT: ' + $query.Id + ' | ' + $answer.Decision + $(if ($answer.Rule) { ' | ' + $answer.Rule } else { '' })) | Out-Host
            if ($expected[$query.Id] -eq 'Allowed') { Assert-Equal 'Allowed' $answer.Decision ($query.Id + ' mag starten') }
            else { Assert-True ($answer.Decision -in 'Denied', 'DeniedByDefault') ($query.Id + ' mag niet starten, kreeg ' + $answer.Decision) }
        }

        # Edge heeft meer programma's dan msedge.exe. Welke zou een student niet kunnen starten als alleen msedge.exe een regel heeft?
        $edgeFolder = Split-Path -Parent $edge
        if (Test-Path -LiteralPath $edgeFolder) {
            $edgeExes = @(Get-ChildItem -LiteralPath $edgeFolder -Filter '*.exe' -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $edge } | Select-Object -First 25)
            $edgeQueries = @($edgeExes | ForEach-Object { [pscustomobject]@{ Id = ('edge ' + $_.Name); Xml = $policyPath; User = $studentAccount; Path = $_.FullName } })
            if ($edgeQueries.Count -gt 0) {
                $edgeAnswers = Invoke-AppLockerQueries -Queries $edgeQueries -Workspace $work
                $denied = @($edgeQueries | Where-Object { $edgeAnswers[$_.Id].Decision -in 'Denied', 'DeniedByDefault' } | ForEach-Object { $_.Id -replace '^edge ', '' })
                $allowedNames = @($edgeQueries | Where-Object { $edgeAnswers[$_.Id].Decision -eq 'Allowed' } | ForEach-Object { $_.Id -replace '^edge ', '' })
                ('STUDENT: andere programma''s in de map van Edge (' + $edgeQueries.Count + '): geweigerd voor de student: ' + ($denied -join ', ')) | Out-Host
                if ($allowedNames.Count -gt 0) { ('STUDENT: andere programma''s in de map van Edge die wel mogen: ' + ($allowedNames -join ', ')) | Out-Host }
            }
        }
    }
    finally {
        if ($created) {
            $remove = Invoke-Net -Arguments @('user', $userName, '/delete')
            ('STUDENT: het tijdelijke account is verwijderd (exitcode ' + $remove.ExitCode + ')') | Out-Host
        }
        Remove-TestWorkspace -Path $work
    }
    $check = Invoke-Net -Arguments @('user', $userName)
    Assert-True ($check.ExitCode -ne 0) 'het tijdelijke account bestaat niet meer'
}

Write-TestSummary
