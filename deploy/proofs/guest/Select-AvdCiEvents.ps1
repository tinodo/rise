# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16 (input ci_signers), in front
# of image/build/runcommand/Export-CodeIntegrityEvents.ps1 (the pipeline puts the text of that script after this one).
#
# Why a filter: the export script of the image keeps the OLDEST groups when the result is too large, and the events about
# the platform components come last (the agent installs and registers after the first start). So this part keeps only the
# groups that are about a platform component: the events 3076 and 3077 whose text holds a path under \Microsoft RDInfra\ or
# \DeployAgent\ (AVD), or under \WindowsAzure\ or \Packages\Plugins\ (the VM agent and the extension handlers): the folders
# that image/tools/Get-AppControlAuditSigners.ps1 calls platform (the file itself or the process that loads it, whatever
# the field is called) and the events 3089 with the same Correlation ActivityID. It writes them to a
# file with a root element <Events>, and sets $RiseEvidenceSource: the export script reads that file instead of the log
# (a hook that it documents for its tests), groups, removes duplicates, compresses and prints one header line.
# Facts for the pipeline, so that a result of zero can be understood: how many events the log gave, how many of them are
# about a file, how many are about an AVD folder and how many about an Azure folder, how many matched, the first two
# folders of the files that the log is about (most often first), how many are about the installers that the proof
# downloads, and who signed the files under the AVD folders on disk (issuer and subject names): the owner of the allow
# list can compare those names with his signers without waiting for an event.
# A caller can set $RiseAvdSignatureRoots (the tests do) to look at other folders for those signatures.
# Windows PowerShell 5.1, ASCII only, read-only apart from one file in C:\Windows\Temp.
$ErrorActionPreference = 'Stop'

$riseAvdLog = 'Microsoft-Windows-CodeIntegrity/Operational'
$riseAvdPattern = '\\program files\\microsoft rdinfra\\|\\deployagent\\'
$riseAzurePattern = '\\windowsazure\\|\\packages\\plugins\\'
$riseAvdMsiPattern = '\\temp\\rise-avd\\'
$riseAvdSource = Join-Path $env:SystemRoot 'Temp\rise-ci-avd.xml'
$riseAvdRoots = @($RiseAvdSignatureRoots)
if ($riseAvdRoots.Count -eq 0 -or $null -eq $riseAvdRoots[0]) {
    $riseAvdRoots = @(($env:SystemDrive + '\Program Files\Microsoft RDInfra'), ($env:SystemDrive + '\DeployAgent'))
}

$riseAvdAll = @(Get-WinEvent -FilterHashtable @{ LogName = $riseAvdLog; Id = 3076, 3077, 3089 } -Oldest -ErrorAction SilentlyContinue)
$riseAvdActivities = @{}
$riseAvdDirs = @{}
$riseAvdFileEvents = 0
$riseAvdHits = 0
$riseAzureHits = 0
$riseAvdMsi = 0
foreach ($riseAvdRecord in $riseAvdAll) {
    if ($riseAvdRecord.Id -eq 3089) {
        continue
    }
    $riseAvdFileEvents++
    $riseAvdText = $riseAvdRecord.ToXml()
    $riseAvdName = [regex]::Match($riseAvdText, '<Data Name=[''"](?:File ?Name|FileNameBuffer)[''"]>([^<]*)</Data>')
    if ($riseAvdName.Success) {
        $riseAvdPath = $riseAvdName.Groups[1].Value -replace '^\\Device\\HarddiskVolume\d+\\', ''
        $riseAvdFolders = @($riseAvdPath -split '\\')
        $riseAvdDir = $riseAvdFolders[0]
        if ($riseAvdFolders.Count -gt 1 -and $riseAvdFolders[0] -ine 'Users') {
            $riseAvdDir = $riseAvdFolders[0] + '-' + $riseAvdFolders[1]
        }
        $riseAvdDir = $riseAvdDir -replace '[^A-Za-z0-9._-]', '-'
        if ($riseAvdDir.Length -gt 45) {
            $riseAvdDir = $riseAvdDir.Substring(0, 45)
        }
        $riseAvdDirs[$riseAvdDir] = 1 + [int] $riseAvdDirs[$riseAvdDir]
    }
    if ($riseAvdText -match $riseAvdMsiPattern) {
        $riseAvdMsi++
    }
    $riseAvdIsAvd = $riseAvdText -match $riseAvdPattern
    $riseAvdIsAzure = $riseAvdText -match $riseAzurePattern
    if ($riseAvdIsAvd) {
        $riseAvdHits++
    }
    if ($riseAvdIsAzure) {
        $riseAzureHits++
    }
    if ($riseAvdRecord.ActivityId -and ($riseAvdIsAvd -or $riseAvdIsAzure)) {
        $riseAvdActivities[[string] $riseAvdRecord.ActivityId] = $true
    }
}
$riseAvdParts = New-Object System.Collections.Generic.List[string]
foreach ($riseAvdRecord in $riseAvdAll) {
    if ($riseAvdRecord.ActivityId -and $riseAvdActivities.ContainsKey([string] $riseAvdRecord.ActivityId)) {
        $riseAvdParts.Add($riseAvdRecord.ToXml())
    }
}
[System.IO.File]::WriteAllText($riseAvdSource, ('<Events>' + ($riseAvdParts -join '') + '</Events>'), (New-Object System.Text.UTF8Encoding($false)))

# Who signed the files that are on disk under the AVD folders: status, issuer name and subject name, per kind, with the
# folder of the first file of that kind. All programs (.exe) first, then at most 40 libraries (.dll, .sys) per folder, so
# that a signer with few files is seen too. It stops after 90 seconds (the guest may be unable to reach a certificate
# server), and says so.
$riseAvdSigs = @{}
$riseAvdSigFolder = @{}
$riseAvdSigFound = 0
$riseAvdSigFiles = 0
$riseAvdSigCut = $false
$riseAvdSigClock = [System.Diagnostics.Stopwatch]::StartNew()
$riseAvdPicked = New-Object System.Collections.Generic.List[object]
foreach ($riseAvdRoot in $riseAvdRoots) {
    if (-not (Test-Path -LiteralPath $riseAvdRoot)) {
        continue
    }
    $riseAvdItems = @(Get-ChildItem -LiteralPath $riseAvdRoot -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.exe', '.dll', '.sys' })
    $riseAvdSigFound += $riseAvdItems.Count
    $riseAvdChosen = @($riseAvdItems | Where-Object { $_.Extension -eq '.exe' } | Select-Object -First 200)
    foreach ($riseAvdGroup in @($riseAvdItems | Where-Object { $_.Extension -ne '.exe' } | Group-Object -Property DirectoryName)) {
        $riseAvdChosen += @($riseAvdGroup.Group | Select-Object -First 40)
    }
    foreach ($riseAvdItem in $riseAvdChosen) {
        $riseAvdRelative = @($riseAvdItem.FullName.Substring($riseAvdRoot.Length).TrimStart('\') -split '\\')
        $riseAvdFolder = '.'
        if ($riseAvdRelative.Count -gt 1) {
            $riseAvdFolder = ($riseAvdRelative[0] -replace '_[0-9][0-9.]*$', '') -replace '[^A-Za-z0-9._-]', '-'
            if ($riseAvdFolder.Length -gt 40) {
                $riseAvdFolder = $riseAvdFolder.Substring(0, 40)
            }
        }
        $riseAvdPicked.Add([pscustomobject]@{ Path = $riseAvdItem.FullName; Folder = $riseAvdFolder })
    }
}
foreach ($riseAvdPick in @($riseAvdPicked | Select-Object -First 800)) {
    if ($riseAvdSigClock.Elapsed.TotalSeconds -gt 90) {
        $riseAvdSigCut = $true
        break
    }
    $riseAvdSig = Get-AuthenticodeSignature -LiteralPath $riseAvdPick.Path -ErrorAction SilentlyContinue
    if ($null -eq $riseAvdSig) {
        continue
    }
    $riseAvdSigFiles++
    $riseAvdIssuer = ''
    $riseAvdSubject = ''
    if ($riseAvdSig.SignerCertificate) {
        $riseAvdSubject = [regex]::Match($riseAvdSig.SignerCertificate.Subject, 'CN=([^,]+)').Groups[1].Value
        $riseAvdIssuer = [regex]::Match($riseAvdSig.SignerCertificate.Issuer, 'CN=([^,]+)').Groups[1].Value
    }
    $riseAvdKey = (([string] $riseAvdSig.Status) + '|' + $riseAvdIssuer + '|' + $riseAvdSubject)
    $riseAvdSigs[$riseAvdKey] = 1 + [int] $riseAvdSigs[$riseAvdKey]
    if (-not $riseAvdSigFolder.ContainsKey($riseAvdKey)) {
        $riseAvdSigFolder[$riseAvdKey] = $riseAvdPick.Folder
    }
}

Write-Output ('rise.cisource=' + $riseAvdAll.Count)
Write-Output ('rise.cifiles=' + $riseAvdFileEvents)
Write-Output ('rise.cihits=' + $riseAvdHits)
Write-Output ('rise.ciazure=' + $riseAzureHits)
Write-Output ('rise.cimatched=' + $riseAvdParts.Count)
Write-Output ('rise.cimsi=' + $riseAvdMsi)
$riseAvdTop = @($riseAvdDirs.GetEnumerator() | Sort-Object -Property @{ Expression = 'Value'; Descending = $true }, @{ Expression = 'Key' } | Select-Object -First 6)
$riseAvdFactNames = @('cidira', 'cidirb', 'cidirc', 'cidird', 'cidire', 'cidirf')
for ($riseAvdIndex = 0; $riseAvdIndex -lt $riseAvdTop.Count; $riseAvdIndex++) {
    if ($riseAvdTop[$riseAvdIndex].Key) {
        Write-Output ('rise.' + $riseAvdFactNames[$riseAvdIndex] + '=' + $riseAvdTop[$riseAvdIndex].Value + 'x-' + $riseAvdTop[$riseAvdIndex].Key)
    }
}
Write-Output ('rise.cisigfound=' + $riseAvdSigFound)
Write-Output ('rise.cisigfiles=' + $riseAvdSigFiles)
if ($riseAvdSigCut) {
    Write-Output 'rise.cisigcut=yes'
}
$riseAvdSigTop = @($riseAvdSigs.GetEnumerator() | Sort-Object -Property @{ Expression = 'Value'; Descending = $true }, @{ Expression = 'Key' } | Select-Object -First 6)
$riseAvdSigLetters = @('a', 'b', 'c', 'd', 'e', 'f')
for ($riseAvdIndex = 0; $riseAvdIndex -lt $riseAvdSigTop.Count; $riseAvdIndex++) {
    $riseAvdPieces = @($riseAvdSigTop[$riseAvdIndex].Key -split '\|')
    $riseAvdLetter = $riseAvdSigLetters[$riseAvdIndex]
    Write-Output ('rise.cisig' + $riseAvdLetter + '=' + $riseAvdSigTop[$riseAvdIndex].Value + 'x-' + $riseAvdPieces[0])
    foreach ($riseAvdPair in @(@('i', $riseAvdPieces[1]), @('s', $riseAvdPieces[2]), @('f', $riseAvdSigFolder[$riseAvdSigTop[$riseAvdIndex].Key]))) {
        $riseAvdValue = ([string] $riseAvdPair[1]) -replace '[^A-Za-z0-9._-]', '-'
        if ($riseAvdValue.Length -gt 55) {
            $riseAvdValue = $riseAvdValue.Substring(0, 55)
        }
        if ($riseAvdValue) {
            Write-Output ('rise.cisig' + $riseAvdPair[0] + $riseAvdLetter + '=' + $riseAvdValue)
        }
    }
}
$RiseEvidenceSource = $riseAvdSource
$RiseEvidenceOutput = Join-Path $env:SystemRoot 'Temp\rise-ci-evidence.b64'

