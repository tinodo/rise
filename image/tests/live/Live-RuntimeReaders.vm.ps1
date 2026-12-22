Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub, in Windows PowerShell 5.1 zoals op de VM. Alleen lezen: er verandert niets.
# Hij laat de lezers van de VM-code draaien die anders alleen met nepproviders getest zijn: de registratiestatus van de
# agent, de registerwaarde van de opdrachtregelauditing, het beleid van Edge, TenantId uit dsregcmd en de filters van de
# actieve firewallregels. Wat hij meet, staat in de uitvoer; de README noemt het onder 'Open punten'.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseVm.psm1') -Force -DisableNameChecking

Invoke-ImageTest -Name 'Live: de lezers van de registratiestatus, de opdrachtregelauditing en het beleid van Edge geven de verwachte vorm' -Action {
    $registration = Get-RiseHostRegistrationState
    $verdict = Test-RiseHostRegistered -State $registration
    ('registratiestatus: sleutel ' + $registration.KeyExists + ', IsRegistered ' + $registration.IsRegistered + ' (' + $registration.IsRegisteredKind + '), token leeg ' + $registration.TokenBlank + ' => ' + $verdict.Reason) | Out-Host
    Assert-Equal 'KeyExists,IsRegisteredKind,IsRegistered,TokenBlank' (@($registration.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van de status'
    Assert-True ($registration.TokenBlank -is [bool]) 'TokenBlank is een boolean'
    Assert-True (-not $verdict.Registered) 'een wegwerp-runner is geen geregistreerde session host'

    $audit = Get-RiseCommandLineAuditValue
    $problems = Get-RiseCommandLineAuditingProblems
    ('opdrachtregelauditing: bestaat ' + $audit.Exists + ', type ' + $audit.Kind + ', waarde ' + $audit.Value + ' => problemen: ' + (@($problems) -join ',')) | Out-Host
    Assert-Equal 'Exists,Kind,Value' (@($audit.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van de registerwaarde'

    $edge = Get-RiseEdgeUrlPolicy
    ('beleid van Edge: ' + @($edge.Blocklist).Count + ' regels in URLBlocklist, ' + @($edge.Allowlist).Count + ' in URLAllowlist') | Out-Host
    Assert-Equal 'Blocklist,Allowlist' (@($edge.PSObject.Properties | ForEach-Object { $_.Name }) -join ',') 'de eigenschappen van het beleid'
}

Invoke-ImageTest -Name 'Live: dsregcmd /status geeft een TenantId alleen als het apparaat gejoind is, in de vorm die de code verwacht' -Action {
    $exe = Get-RiseNativePath -Relative 'dsregcmd.exe'
    $output = (& $exe /status 2>&1 | Out-String)
    $joined = Test-RiseDsregcmdJoined -Output $output
    $tenantLines = @($output -split "`r?`n" | Where-Object { $_ -match '^\s*TenantId\s*:' })
    $tenant = Get-RiseDsregcmdTenantId -Output $output
    ('dsregcmd: AzureAdJoined ' + $joined + ', regels met TenantId ' + $tenantLines.Count + ', TenantId herkend ' + ($null -ne $tenant)) | Out-Host
    if (-not $joined) { Assert-True ($null -eq $tenant) 'zonder join herkent de code geen TenantId' }
    $reader = Get-RiseEntraTenantId
    Assert-True (($null -eq $reader) -or ($reader -cmatch '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z')) 'de lezer geeft niets of een GUID in kleine letters'
}

Invoke-ImageTest -Name 'Live: de filters van de actieve uitgaande toestaanregels en het oordeel over een verbinding' -Action {
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore | ForEach-Object {
            [pscustomobject]@{ Name = [string] $_.Name; Enabled = [string] $_.Enabled; DefaultOutboundAction = [string] $_.DefaultOutboundAction }
        })
    foreach ($item in $profiles) { ('profiel ' + $item.Name + ': aan ' + $item.Enabled + ', uitgaand standaard ' + $item.DefaultOutboundAction) | Out-Host }
    Assert-Equal 3 $profiles.Count 'drie profielen'

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Outbound -Action Allow | Where-Object { ([string] $_.Enabled) -eq 'True' } | Select-Object -First 40)
    $details = Get-RiseFirewallRuleDetails -Rules $rules
    $clock.Stop()
    ('filters van ' + $rules.Count + ' regels gelezen in ' + [int] $clock.Elapsed.TotalMilliseconds + ' ms; details ' + @($details).Count) | Out-Host
    Assert-Equal $rules.Count @($details).Count 'een detail per regel'
    foreach ($detail in @($details)) {
        Assert-Equal 'Outbound' $detail.Direction ('richting van ' + $detail.Name)
        Assert-Equal 'Allow' $detail.Action ('actie van ' + $detail.Name)
    }
    $samples = @($details | Where-Object { @($_.RemoteAddress).Count -gt 0 -and (@($_.RemoteAddress) -join ',') -ne 'Any' } | Select-Object -First 8)
    foreach ($sample in $samples) {
        ('voorbeeld: ' + $sample.Name + ' | adres ' + (@($sample.RemoteAddress) -join ',') + ' => ' + (ConvertTo-RiseFirewallSetKey $sample.RemoteAddress -Kind address) +
            ' | poort ' + (@($sample.RemotePort) -join ',') + ' => ' + (ConvertTo-RiseFirewallSetKey $sample.RemotePort -Kind port) +
            ' | programma ' + $sample.Program + ' | service ' + $sample.Service) | Out-Host
    }

    $verdict = Get-RiseFirewallVerdict -Profiles $profiles -Rules $details -Program (Join-Path $env:SystemRoot 'System32\nslookup.exe') -Address '1.1.1.1' -Port 443
    ('oordeel over nslookup naar 1.1.1.1:443: ' + $verdict.Verdict + ' (' + $verdict.Reason + ')') | Out-Host
    Assert-True (@('blocked', 'unknown') -contains $verdict.Verdict) 'het oordeel is blocked of unknown'
    # De runner staat uitgaand open: het oordeel mag hier nooit blocked zijn.
    if (@($profiles | Where-Object { $_.DefaultOutboundAction -ne 'Block' }).Count -gt 0) { Assert-Equal 'unknown' $verdict.Verdict 'een open firewall sluit niets uit' }
}

Write-TestSummary
