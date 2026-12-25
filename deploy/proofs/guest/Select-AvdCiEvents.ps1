# Runs inside a Windows 11 VM, as SYSTEM, through a managed Run Command of proof P-16 (input ci_signers), in front
# of image/build/runcommand/Export-CodeIntegrityEvents.ps1 (the pipeline puts the text of that script after this one).
#
# Why a filter: the export script of the image keeps the OLDEST groups when the result is too large, and the events about
# the AVD components come last (the agent installs and registers after the first start). So this part keeps only the
# groups that are about an AVD component: the events 3076 and 3077 about a file under \Microsoft RDInfra\ or \DeployAgent\
# (the folders that image/tools/Get-AppControlAuditSigners.ps1 calls AVD) and the events 3089 with the same Correlation
# ActivityID. It writes them to a file with a root element <Events>, and sets $RiseEvidenceSource: the export script
# reads that file instead of the log (a hook that it documents for its tests), groups, removes duplicates, compresses and
# prints one header line. Windows PowerShell 5.1, ASCII only, read-only apart from one file in C:\Windows\Temp.
$ErrorActionPreference = 'Stop'

$riseAvdLog = 'Microsoft-Windows-CodeIntegrity/Operational'
$riseAvdPattern = '\\program files\\microsoft rdinfra\\|\\deployagent\\'
$riseAvdSource = Join-Path $env:SystemRoot 'Temp\rise-ci-avd.xml'

$riseAvdAll = @(Get-WinEvent -FilterHashtable @{ LogName = $riseAvdLog; Id = 3076, 3077, 3089 } -Oldest -ErrorAction SilentlyContinue)
$riseAvdActivities = @{}
foreach ($riseAvdRecord in $riseAvdAll) {
    if ($riseAvdRecord.Id -eq 3089 -or -not $riseAvdRecord.ActivityId) {
        continue
    }
    $riseAvdDocument = New-Object System.Xml.XmlDocument
    $riseAvdDocument.XmlResolver = $null
    $riseAvdDocument.LoadXml($riseAvdRecord.ToXml())
    $riseAvdNode = $riseAvdDocument.SelectSingleNode("//*[local-name()='Data'][@Name='File Name']")
    if ($null -ne $riseAvdNode -and $riseAvdNode.InnerText -match $riseAvdPattern) {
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
# Two facts for the pipeline: how many events the log gave and how many of them are about an AVD component.
Write-Output ('rise.cisource=' + $riseAvdAll.Count)
Write-Output ('rise.cimatched=' + $riseAvdParts.Count)
$RiseEvidenceSource = $riseAvdSource
$RiseEvidenceOutput = Join-Path $env:SystemRoot 'Temp\rise-ci-evidence.b64'

