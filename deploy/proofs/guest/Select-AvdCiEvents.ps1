# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16 (input ci_signers), in front
# of image/build/runcommand/Export-CodeIntegrityEvents.ps1 (the pipeline puts the text of that script after this one).
#
# Why a filter: the export script of the image keeps the OLDEST groups when the result is too large, and the events about
# the AVD components come last (the agent installs and registers after the first start). So this part keeps only the
# groups that are about an AVD component: the events 3076 and 3077 whose text holds a path under \Microsoft RDInfra\ or
# \DeployAgent\ (the folders that image/tools/Get-AppControlAuditSigners.ps1 calls AVD; the file itself or the process that
# loads it, whatever the field is called) and the events 3089 with the same Correlation ActivityID. It writes them to a
# file with a root element <Events>, and sets $RiseEvidenceSource: the export script reads that file instead of the log
# (a hook that it documents for its tests), groups, removes duplicates, compresses and prints one header line.
# Facts for the pipeline, so that a result of zero can be understood: how many events the log gave, how many of them are
# about a file, how many matched, and the first two folders of the files that the log is about (most often first).
# Windows PowerShell 5.1, ASCII only, read-only apart from one file in C:\Windows\Temp.
$ErrorActionPreference = 'Stop'

$riseAvdLog = 'Microsoft-Windows-CodeIntegrity/Operational'
$riseAvdPattern = '\\program files\\microsoft rdinfra\\|\\deployagent\\'
$riseAvdSource = Join-Path $env:SystemRoot 'Temp\rise-ci-avd.xml'

$riseAvdAll = @(Get-WinEvent -FilterHashtable @{ LogName = $riseAvdLog; Id = 3076, 3077, 3089 } -Oldest -ErrorAction SilentlyContinue)
$riseAvdActivities = @{}
$riseAvdDirs = @{}
$riseAvdFileEvents = 0
$riseAvdHits = 0
foreach ($riseAvdRecord in $riseAvdAll) {
    if ($riseAvdRecord.Id -eq 3089) {
        continue
    }
    $riseAvdFileEvents++
    $riseAvdText = $riseAvdRecord.ToXml()
    $riseAvdName = [regex]::Match($riseAvdText, '<Data Name="(?:File ?Name|FileNameBuffer)">([^<]*)</Data>')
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
    if ($riseAvdRecord.ActivityId -and $riseAvdText -match $riseAvdPattern) {
        $riseAvdActivities[[string] $riseAvdRecord.ActivityId] = $true
        $riseAvdHits++
    }
}
$riseAvdParts = New-Object System.Collections.Generic.List[string]
foreach ($riseAvdRecord in $riseAvdAll) {
    if ($riseAvdRecord.ActivityId -and $riseAvdActivities.ContainsKey([string] $riseAvdRecord.ActivityId)) {
        $riseAvdParts.Add($riseAvdRecord.ToXml())
    }
}
[System.IO.File]::WriteAllText($riseAvdSource, ('<Events>' + ($riseAvdParts -join '') + '</Events>'), (New-Object System.Text.UTF8Encoding($false)))

Write-Output ('rise.cisource=' + $riseAvdAll.Count)
Write-Output ('rise.cifiles=' + $riseAvdFileEvents)
Write-Output ('rise.cihits=' + $riseAvdHits)
Write-Output ('rise.cimatched=' + $riseAvdParts.Count)
$riseAvdTop = @($riseAvdDirs.GetEnumerator() | Sort-Object -Property @{ Expression = 'Value'; Descending = $true }, @{ Expression = 'Key' } | Select-Object -First 6)
$riseAvdFactNames = @('cidira', 'cidirb', 'cidirc', 'cidird', 'cidire', 'cidirf')
for ($riseAvdIndex = 0; $riseAvdIndex -lt $riseAvdTop.Count; $riseAvdIndex++) {
    if ($riseAvdTop[$riseAvdIndex].Key) {
        Write-Output ('rise.' + $riseAvdFactNames[$riseAvdIndex] + '=' + $riseAvdTop[$riseAvdIndex].Value + 'x-' + $riseAvdTop[$riseAvdIndex].Key)
    }
}
$RiseEvidenceSource = $riseAvdSource
$RiseEvidenceOutput = Join-Path $env:SystemRoot 'Temp\rise-ci-evidence.b64'

