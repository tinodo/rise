Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de VM: het AppLocker-beleid voor
# de studenten wordt in AUDITMODUS (AuditOnly) gezet, teruggelezen en weer leeggemaakt. Handhaving (Enabled) komt
# hier nooit voor: de toets weigert dat voordat er iets gebeurt. Het meet ook of AppLocker het beleid teruggeeft
# zoals Set-RiseAppLockerPolicy verwacht (de vingerafdruk), en of de service Application Identity via sc.exe op
# automatisch gaat.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force

Invoke-ImageTest -Name 'Live: het AppLocker-beleid in auditmodus zetten, teruglezen en weer leegmaken' -Action {
    $policyRoot = Join-Path $imageRoot 'policy'
    $apps = @([pscustomobject]@{ Path = (Join-Path $env:WINDIR 'System32\whoami.exe') })
    $xml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps -AuditOnly
    Assert-True ($xml -notmatch 'EnforcementMode="Enabled"') 'het beleid bevat geen gehandhaafde collectie'
    $expected = Get-RiseAppLockerFingerprint -Xml $xml
    Import-Module AppLocker
    $module = Get-Module AppLocker
    "AppLocker-module $($module.Version) in Windows PowerShell $($PSVersionTable.PSVersion)" | Out-Host
    function Get-RuleLines {
        param([Parameter(Mandatory)] [string] $Xml)
        $summary = Get-RiseAppLockerSummary -Xml $Xml
        foreach ($collection in $summary.Collections) {
            foreach ($rule in $collection.Rules) {
                $collection.Type + '|' + $collection.EnforcementMode + '|' + $rule.Kind + '|' + $rule.Action + '|' + $rule.Sid + '|' + $rule.Condition + '|' + ($rule.Exceptions -join ';')
            }
        }
    }

    # Elke poging telt: ook een mislukte poging kan het beleid hebben gezet.
    $applied = $true
    try {
        try {
            $result = Set-RiseAppLockerPolicy -Xml $xml -Apply
        }
        catch {
            "Set-RiseAppLockerPolicy: $($_.Exception.Message)" | Out-Host
            $local = ''
            try { $local = [string] (Get-AppLockerPolicy -Local -Xml) } catch { $local = '' }
            if ($local -ne '') {
                'Verschil tussen het gezette beleid (<=) en het teruggelezen beleid (=>):' | Out-Host
                Compare-Object @(Get-RuleLines -Xml $xml) @(Get-RuleLines -Xml $local) | Format-Table -AutoSize | Out-String -Width 300 | Out-Host
            }
            throw
        }
        Assert-Equal 'applied' $result.Mode 'het beleid is gezet en teruggelezen'

        $state = Get-RiseAppLockerState
        "AppLocker: service $($state.ServiceStartType)/$($state.ServiceStatus); collecties: " + (($state.Collections | ForEach-Object { $_.Type + '=' + $_.EnforcementMode }) -join ', ') | Out-Host
        Assert-True $state.ServiceAutomatic 'de service Application Identity staat op automatisch (sc.exe config)'
        Assert-True $state.PolicyPresent 'het effectieve beleid is er'
        Assert-Equal 0 @($state.EnforcedCollections).Count 'er is geen gehandhaafde collectie'
        Assert-Equal $expected $state.Fingerprint 'het effectieve beleid heeft de vingerafdruk van het gezette beleid'
        Import-Module AppLocker
        $local = [string] (Get-AppLockerPolicy -Local -Xml)
        Assert-Equal $expected (Get-RiseAppLockerFingerprint -Xml $local) 'het lokale beleid heeft dezelfde vingerafdruk'
    }
    finally {
        if ($applied) {
            try {
                $empty = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-image-test-' + [guid]::NewGuid().ToString('N') + '.xml')
                Set-Content -LiteralPath $empty -Value '<AppLockerPolicy Version="1" />' -Encoding UTF8
                Set-AppLockerPolicy -XmlPolicy $empty
                Remove-Item -LiteralPath $empty -Force
                'AppLocker: het beleid is leeggemaakt.' | Out-Host
            }
            catch {
                "Waarschuwing: het beleid kon niet worden leeggemaakt ($($_.Exception.Message)); het staat in auditmodus op een wegwerp-runner." | Out-Host
            }
        }
    }
}

Write-TestSummary
