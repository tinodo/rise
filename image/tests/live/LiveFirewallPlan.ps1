Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Hulp voor de live tests van de firewall (geen live test zelf: de naam begint niet met Live-). Het plan van RisePolicy maakt voor elke host van een
# regel een trefwoord van Windows Firewall (dynamic keyword); een runner is Windows Server en niet elke versie heeft ze.

# Heeft deze machine de cmdlets voor trefwoorden en kent New-NetFirewallRule -RemoteDynamicKeywordAddresses?
function Test-LiveKeywordSupport {
    foreach ($name in 'New-NetFirewallDynamicKeywordAddress', 'Get-NetFirewallDynamicKeywordAddress', 'Remove-NetFirewallDynamicKeywordAddress') {
        if ($null -eq (Get-Command -Name $name -ErrorAction SilentlyContinue)) { return $false }
    }
    $newRule = Get-Command -Name 'New-NetFirewallRule' -ErrorAction SilentlyContinue
    return ($null -ne $newRule -and $newRule.Parameters.ContainsKey('RemoteDynamicKeywordAddresses'))
}

# Een plan zonder trefwoorden: de stappen CreateKeyword vallen weg en een regel met trefwoorden krijgt de adressen van de nepresolver
# (Addresses: hostnaam naar lijst adressen) als vaste adressen, zoals de plannen van voor de trefwoorden. De regels van het plan
# blijven dezelfde namen en aantallen houden.
function ConvertTo-LiveLiteralPlan {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Plan,
        [Parameter(Mandatory)] [hashtable] $Addresses
    )
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($step in $Plan) {
        if ([string] $step.Operation -ceq 'CreateKeyword') { continue }
        if ([string] $step.Operation -ceq 'CreateRule' -and $null -ne $step.PSObject.Properties['RemoteKeywordId'] -and @($step.RemoteKeywordId).Count -gt 0) {
            $list = New-Object System.Collections.Generic.List[string]
            foreach ($address in @($step.RemoteAddress)) { [void] $list.Add([string] $address) }
            foreach ($hostName in @($step.Hosts)) {
                foreach ($address in @($Addresses[[string] $hostName])) { [void] $list.Add([string] $address) }
            }
            $step.RemoteAddress = [string[]] $list.ToArray()
            $step.RemoteKeywordId = [string[]] @()
        }
        [void] $result.Add($step)
    }
    return , @($result.ToArray())
}
