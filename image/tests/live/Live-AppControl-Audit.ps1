Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub: de twee basisbeleiden en een aanvulling van App Control worden
# gecompileerd en geladen, uitsluitend in AUDITMODUS (optie 3), en daarna weer verwijderd. Gehandhaafd beleid
# wordt hier nooit geladen: de toets weigert dat voordat er iets gebeurt.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force

function Invoke-CiToolLive {
    param([Parameter(Mandatory)] [string[]] $Arguments)
    $tool = Join-Path $env:WINDIR 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "CiTool.exe ontbreekt op de runner: $tool" }
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        # De lege invoer voorkomt dat CiTool wacht op een toetsaanslag.
        $output = @('' | & $tool @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($exitCode -ne 0) {
        throw ('CiTool ' + ($Arguments -join ' ') + ' gaf exitcode ' + $exitCode + ': ' + (($output | Select-Object -First 5) -join ' | '))
    }
    return $output
}

Invoke-ImageTest -Name 'Live: basisbeleiden en aanvulling in auditmodus compileren, laden met CiTool en weer verwijderen' -Action {
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $schema = Join-Path $env:WINDIR 'schemas\CodeIntegrity\cipolicy.xsd'
    ('Aanwezig op de runner: cipolicy.xsd=' + (Test-Path -LiteralPath $schema) +
        '; DefaultWindows_Enforced=' + ($null -ne (Get-RiseCiTemplatePath -Name DefaultWindows_Enforced)) +
        '; AllowAll=' + ($null -ne (Get-RiseCiTemplatePath -Name AllowAll))) | Out-Host
    $work = New-TestWorkspace
    $deployed = New-Object System.Collections.Generic.List[string]
    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    try {
        $script = Join-Path $work 'rise-live.ps1'
        Set-Content -LiteralPath $script -Value 'Write-Output ''RISE''' -Encoding Ascii
        $installDir = Join-Path $work 'install'
        New-Item -ItemType Directory -Path $installDir | Out-Null
        Copy-Item -LiteralPath (Join-Path $env:WINDIR 'System32\whoami.exe') -Destination (Join-Path $installDir 'app.exe')

        $allow = New-RiseAppControlAllowPolicy -OutputPath (Join-Path $work 'base-allow.xml') -Audit -RiseFiles @($script)
        $deny = New-RiseAppControlDenyPolicy -OutputPath (Join-Path $work 'base-deny.xml') -Audit
        $pack = @{
            name = 'rise-live'
            version = '1.0.0'
            installDir = 'C:\Program Files\RISE Live'
            startFiles = @(@{ path = 'app.exe' })
            children = @()
        }
        $supplemental = New-RisePackSupplemental -Pack $pack -BasePolicyId $allow.PolicyId -OutputPath (Join-Path $work 'pack-rise-live.xml') -InstallDir $installDir

        # Veiligheidsgrens: alleen auditversies gaan verder.
        $modes = @(Test-RiseAppControlPolicyMode -Path @($allow.Path, $deny.Path))
        Assert-Equal 'audit,audit' (($modes | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden staan in auditmodus'
        foreach ($mode in $modes) { Assert-True ($mode.Options -contains 3) "optie 3 staat in $($mode.Name)" }

        $items = @(
            [pscustomobject]@{ Name = 'base-allow'; Xml = $allow.Path; Id = $allow.PolicyId }
            [pscustomobject]@{ Name = 'base-deny'; Xml = $deny.Path; Id = $deny.PolicyId }
            [pscustomobject]@{ Name = 'pack-rise-live'; Xml = $supplemental.Path; Id = $supplemental.PolicyId }
        )
        foreach ($item in $items) {
            $compiled = ConvertTo-RiseCip -XmlPath $item.Xml -CipPath (Join-Path $work ($item.Name + '.cip'))
            Assert-True ($compiled.Length -gt 0) "$($item.Name).cip is niet leeg"
            $item | Add-Member -NotePropertyName Cip -NotePropertyValue $compiled.CipPath
        }

        foreach ($item in $items) {
            $null = Invoke-CiToolLive -Arguments @('--update-policy', $item.Cip)
            $deployed.Add($item.Id)
            "Geladen: $($item.Name) ($($item.Id))" | Out-Host
        }

        $state = @(Get-RiseAppControlState -PackNames @('rise-live'))
        $state | Select-Object Role, PackName, Type, IsActive, Mode, ModeSource, Status | Format-Table -AutoSize | Out-String | Out-Host

        # Metingen voor het onderzoek, alleen voor het logboek: de JSON van CiTool voor onze beleidsbestanden en de
        # velden van gebeurtenis 3099.
        $deployedKeys = @($deployed | ForEach-Object { $_.Trim('{', '}').ToLowerInvariant() })
        $rawList = (Invoke-CiToolLive -Arguments @('--list-policies', '-json')) -join "`n"
        $listed = $rawList | ConvertFrom-Json
        foreach ($policy in @($listed.Policies)) {
            if ($deployedKeys -contains ([string] $policy.PolicyID).Trim('{', '}').ToLowerInvariant()) {
                ('CiTool JSON: ' + ($policy | ConvertTo-Json -Depth 5 -Compress)) | Out-Host
            }
        }
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3099 } -MaxEvents 6 -ErrorAction SilentlyContinue)
        foreach ($event in $events) {
            $xml = New-Object System.Xml.XmlDocument
            $xml.LoadXml($event.ToXml())
            $pairs = @($xml.GetElementsByTagName('Data') | ForEach-Object { $_.GetAttribute('Name') + '=' + $_.InnerText })
            ('Gebeurtenis 3099: ' + ($pairs -join '; ')) | Out-Host
        }

        foreach ($role in 'AllowBase', 'DenyBase', 'PackSupplemental') {
            $found = @($state | Where-Object { $_.Role -eq $role })
            Assert-Equal 1 $found.Count "CiTool toont het beleid met de rol $role"
            Assert-True ($found[0].Mode -ne 'enforced') "het beleid met de rol $role is niet gehandhaafd"
        }
        $baseStatus = @(Get-RiseAppControlBaseStatus -State $state)
        Assert-True (-not ($baseStatus | Where-Object { $_.Enforced })) 'geen van de basisbeleiden handhaaft'
    }
    finally {
        # Eerst de aanvulling, dan de basisbeleiden.
        for ($index = $deployed.Count - 1; $index -ge 0; $index--) {
            try {
                $null = Invoke-CiToolLive -Arguments @('--remove-policy', $deployed[$index])
                "Verwijderd: $($deployed[$index])" | Out-Host
            }
            catch {
                $cleanupErrors.Add($_.Exception.Message)
            }
        }
        Remove-TestWorkspace -Path $work
    }
    Assert-Equal 0 $cleanupErrors.Count ('opruimen van de beleidsbestanden: ' + ($cleanupErrors -join ' | '))
    $remaining = @(Get-RiseAppControlState -PackNames @('rise-live') | Where-Object { $_.Role -in 'AllowBase', 'DenyBase', 'PackSupplemental' -and $_.IsActive -eq $true })
    $remaining | Select-Object Role, IsActive, Status | Format-Table -AutoSize | Out-String | Out-Host
    Assert-Equal 0 $remaining.Count 'na het verwijderen is er geen beleid van RISE meer actief'
}

Write-TestSummary
