Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De toets van de module voor de VM (payload\scripts\lib\RiseAppControl.psm1) in Windows PowerShell 5.1, in plan-modus
# en met vervangende runners. Er wordt niets gezet: CiTool, AppLocker en de map CiPolicies\Active worden niet geraakt.
$imageRoot = Get-ImageRoot
$policyRoot = Join-Path $imageRoot 'policy'
$workspace = New-TestWorkspace

# De ID's van de generator worden eerst gelezen; beide modules hebben functies met dezelfde naam.
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force
$generatorIds = @{
    Allow = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D')
    Deny = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D')
    Pack = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'demo-pack').ToString('D')
}
$generatorOptions = @{}
$generatorFolder = Join-Path $workspace 'generator'
$allowAudit = New-RiseAppControlAllowPolicy -OutputPath (Join-Path $generatorFolder 'allow.xml') -Audit -AllowSkeleton
$denyAudit = New-RiseAppControlDenyPolicy -OutputPath (Join-Path $generatorFolder 'deny.xml') -Audit -AllowSkeleton
$generatorOptions['Allow'] = ($allowAudit.Options -join ',')
$generatorOptions['Deny'] = ($denyAudit.Options -join ',')
$generatorModes = @(Test-RiseAppControlPolicyMode -Path @($allowAudit.Path, $denyAudit.Path) | ForEach-Object { $_.Mode })
Remove-Module RiseAppControlPolicy

Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force

$systemId = '{00000000-0000-0000-0000-000000000301}'
$otherId = '{00000000-0000-0000-0000-000000000302}'
$allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
$denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B')
$packId = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'demo-pack').ToString('B')

function New-CiToolJson {
    param([string] $AllowOptionText = '')
    $allowPolicy = @{ PolicyID = $allowId; BasePolicyID = $allowId; FriendlyName = 'RISE-AppControl-Allow'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $true; IsAuthorized = $true }
    if ($AllowOptionText -ne '') { $allowPolicy['PolicyOptions'] = @($AllowOptionText -split ',') }
    $policies = @(
        @{ PolicyID = $systemId; BasePolicyID = $systemId; FriendlyName = 'Windows'; VersionString = '10.0.0.0'; IsSystemPolicy = $true; IsSignedPolicy = $true; IsOnDisk = $false; IsEnforced = $true; IsAuthorized = $true }
        $allowPolicy
        @{ PolicyID = $denyId; BasePolicyID = $denyId; FriendlyName = 'RISE-AppControl-Deny'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $true; IsAuthorized = $true }
        @{ PolicyID = $packId; BasePolicyID = $allowId; FriendlyName = 'RISE-AppControl-Pack-demo-pack'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $true; IsAuthorized = $true }
        @{ PolicyID = $otherId; BasePolicyID = $otherId; FriendlyName = 'Onbekend'; VersionString = '1.0.0.0'; IsSystemPolicy = $false; IsSignedPolicy = $false; IsOnDisk = $true; IsEnforced = $false; IsAuthorized = $true }
    )
    return (@{ Policies = $policies } | ConvertTo-Json -Depth 6)
}

try {
    Invoke-ImageTest -Name 'De vaste beleids-ID''s van de VM zijn gelijk aan die van de generator' -Action {
        Assert-Equal $generatorIds['Allow'] (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D') 'toegestane lijst'
        Assert-Equal $generatorIds['Deny'] (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D') 'verbodsbasis'
        Assert-Equal $generatorIds['Pack'] (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'Demo-Pack').ToString('D') 'aanvulling van een pakket'
        Assert-Throws -Action { Get-RiseAppControlPolicyId -Role PackSupplemental } -Pattern 'naam' -Message 'een pakket zonder naam'
    }

    Invoke-ImageTest -Name 'De generator draait ook in Windows PowerShell 5.1 en geeft de opties van bijlage C' -Action {
        Assert-Equal '0,3,4,6,10,12,16,17,19,20' $generatorOptions['Allow'] 'auditversie van de toegestane lijst'
        Assert-Equal '0,3,4,6,19,20' $generatorOptions['Deny'] 'auditversie van de verbodsbasis'
        Assert-Equal 'audit,audit' ($generatorModes -join ',') 'beide basisbeleiden in auditmodus'
    }

    Invoke-ImageTest -Name 'Enable-RiseAppControlPack: een plan zonder -Apply, kopieert met -Apply, en herkent een ongewijzigd bestand' -Action {
        $root = Join-Path $workspace 'policy-staged'
        $packs = Join-Path $root 'appcontrol\packs'
        New-Item -ItemType Directory -Path $packs -Force | Out-Null
        $source = Join-Path $packs 'demo-pack.cip'
        [System.IO.File]::WriteAllBytes($source, [byte[]] (1..64))
        $active = Join-Path $workspace 'Active'
        $expected = Join-Path $active ('{' + $generatorIds['Pack'].ToUpperInvariant() + '}.cip')

        $plan = Enable-RiseAppControlPack -Name 'demo-pack' -PolicyRoot $root -ActivePolicyDirectory $active
        Assert-Equal 'plan' $plan.Mode 'standaard een plan'
        Assert-Equal 'copy' $plan.Action 'het bestand zou worden gekopieerd'
        Assert-Equal $expected $plan.Destination 'de naam van het doelbestand is het ID van het pakket'
        Assert-Equal $generatorIds['Pack'] $plan.PolicyId 'beleids-ID'
        Assert-True $plan.RebootRequired 'een herstart is nodig'
        Assert-True (-not (Test-Path -LiteralPath $active)) 'een plan raakt de map niet'

        $applied = Enable-RiseAppControlPack -Name 'demo-pack' -PolicyRoot $root -ActivePolicyDirectory $active -Apply
        Assert-Equal 'applied' $applied.Mode 'met -Apply'
        Assert-True (Test-Path -LiteralPath $expected) 'het bestand is gekopieerd'
        Assert-Equal (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash (Get-FileHash -LiteralPath $expected -Algorithm SHA256).Hash 'de kopie is gelijk'

        $again = Enable-RiseAppControlPack -Name 'demo-pack' -PolicyRoot $root -ActivePolicyDirectory $active -Apply
        Assert-Equal 'none' $again.Action 'een tweede keer is er niets te doen'
        Assert-True (-not $again.RebootRequired) 'dan is een herstart niet nodig'

        [System.IO.File]::WriteAllBytes($source, [byte[]] (65..130))
        $replace = Enable-RiseAppControlPack -Name 'demo-pack' -PolicyRoot $root -ActivePolicyDirectory $active
        Assert-Equal 'replace' $replace.Action 'een gewijzigd bestand wordt vervangen'
        Assert-True ($replace.SourceSha256 -ne $replace.DestinationSha256) 'de controlesommen verschillen'

        $default = Enable-RiseAppControlPack -Name 'demo-pack' -PolicyRoot $root
        Assert-True ($default.Destination -like '*\CodeIntegrity\CiPolicies\Active\{*}.cip') 'standaard de map van Windows'
        Assert-Equal 'plan' $default.Mode 'en dan nog steeds een plan'

        Assert-Throws -Action { Enable-RiseAppControlPack -Name 'ontbreekt' -PolicyRoot $root -ActivePolicyDirectory $active } -Pattern 'staat niet klaar' -Message 'een pakket zonder beleid'
        foreach ($name in 'Bad Name', '..\x', 'ab', '-abc') {
            Assert-Throws -Action { Enable-RiseAppControlPack -Name $name -PolicyRoot $root -ActivePolicyDirectory $active } -Pattern 'Ongeldige pakketnaam' -Message "naam '$name' weigeren"
        }
        [System.IO.File]::WriteAllBytes((Join-Path $packs 'leeg-pack.cip'), [byte[]] @())
        Assert-Throws -Action { Enable-RiseAppControlPack -Name 'leeg-pack' -PolicyRoot $root -ActivePolicyDirectory $active } -Pattern 'leeg' -Message 'een leeg beleidsbestand'
    }

    Invoke-ImageTest -Name 'Enable-RiseAppControlBase: beide basisbeleiden, of een van de twee, in plan-modus' -Action {
        $root = Join-Path $workspace 'policy-bases'
        New-Item -ItemType Directory -Path (Join-Path $root 'appcontrol') -Force | Out-Null
        [System.IO.File]::WriteAllBytes((Join-Path $root 'appcontrol\base-allow.cip'), [byte[]] (1..32))
        [System.IO.File]::WriteAllBytes((Join-Path $root 'appcontrol\base-deny.cip'), [byte[]] (33..64))
        $active = Join-Path $workspace 'ActiveBases'
        $both = @(Enable-RiseAppControlBase -PolicyRoot $root -ActivePolicyDirectory $active)
        Assert-Equal 'AllowBase,DenyBase' (($both | ForEach-Object { $_.Kind }) -join ',') 'beide basisbeleiden'
        Assert-Equal ($generatorIds['Allow'] + ',' + $generatorIds['Deny']) (($both | ForEach-Object { $_.PolicyId }) -join ',') 'de vaste ID''s'
        Assert-True (-not (Test-Path -LiteralPath $active)) 'een plan raakt de map niet'
        $allowOnly = @(Enable-RiseAppControlBase -PolicyRoot $root -Which Allow -ActivePolicyDirectory $active -Apply)
        Assert-Equal 1 $allowOnly.Count 'een beleid'
        Assert-True (Test-Path -LiteralPath (Join-Path $active ('{' + $generatorIds['Allow'].ToUpperInvariant() + '}.cip'))) 'de toegestane lijst is gekopieerd'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $active ('{' + $generatorIds['Deny'].ToUpperInvariant() + '}.cip')))) 'de verbodsbasis niet'
        Assert-Throws -Action { Enable-RiseAppControlBase -PolicyRoot (Join-Path $workspace 'leeg') -ActivePolicyDirectory $active } -Pattern 'staat niet klaar' -Message 'zonder gecompileerde beleidsbestanden'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlState: leest de JSON van CiTool via een Runner en herkent de rollen' -Action {
        $calls = New-Object System.Collections.Generic.List[string]
        $json = New-CiToolJson
        $runner = { param($Arguments) $calls.Add(($Arguments -join ' ')); return $json }.GetNewClosure()
        $state = @(Get-RiseAppControlState -Runner $runner -EventReader { @{} } -PackNames @('demo-pack'))
        Assert-Equal '--list-policies -json' ($calls -join '|') 'CiTool krijgt --list-policies -json'
        Assert-Equal 5 $state.Count 'vijf beleidsregels'
        $roles = @{}
        foreach ($item in $state) { $roles[$item.PolicyId] = $item }
        Assert-Equal 'System' $roles[$systemId.Trim('{', '}')].Role 'het beleid van Windows'
        Assert-Equal 'AllowBase' $roles[$allowId.Trim('{', '}')].Role 'toegestane lijst'
        Assert-Equal 'DenyBase' $roles[$denyId.Trim('{', '}')].Role 'verbodsbasis'
        Assert-Equal 'PackSupplemental' $roles[$packId.Trim('{', '}')].Role 'aanvulling van een pakket'
        Assert-Equal 'demo-pack' $roles[$packId.Trim('{', '}')].PackName 'naam van het pakket'
        Assert-Equal 'Supplemental' $roles[$packId.Trim('{', '}')].Type 'een aanvulling'
        Assert-Equal 'Base' $roles[$allowId.Trim('{', '}')].Type 'een basisbeleid'
        Assert-Equal 'Other' $roles[$otherId.Trim('{', '}')].Role 'een onbekend beleid'
        Assert-True ($roles[$allowId.Trim('{', '}')].IsActive -eq $true) 'geladen'
        Assert-True ($roles[$otherId.Trim('{', '}')].IsActive -eq $false) 'niet geladen'
        Assert-Equal 'unknown' $roles[$allowId.Trim('{', '}')].Mode 'zonder opties is de modus onbekend'
        Assert-Equal 'none' $roles[$allowId.Trim('{', '}')].ModeSource 'en de bron ook'
        Assert-Equal 'inherited' $roles[$packId.Trim('{', '}')].Mode 'een aanvulling volgt haar basis'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlState: de modus komt uit PolicyOptions of uit gebeurtenis 3099' -Action {
        $auditJson = New-CiToolJson -AllowOptionText 'Enabled:UMCI,Enabled:Audit Mode'
        $auditState = @(Get-RiseAppControlState -Runner { param($Arguments) $auditJson }.GetNewClosure() -EventReader { @{} })
        $allow = @($auditState | Where-Object { $_.Role -eq 'AllowBase' })[0]
        Assert-Equal 'audit' $allow.Mode 'optie Audit Mode in PolicyOptions'
        Assert-Equal 'citool-options' $allow.ModeSource 'bron'

        $enforcedJson = New-CiToolJson -AllowOptionText 'Enabled:UMCI,Enabled:Dynamic Code Security'
        $enforcedState = @(Get-RiseAppControlState -Runner { param($Arguments) $enforcedJson }.GetNewClosure() -EventReader { @{} })
        Assert-Equal 'enforced' (@($enforcedState | Where-Object { $_.Role -eq 'AllowBase' })[0]).Mode 'zonder Audit Mode'

        $plainJson = New-CiToolJson
        $key = $generatorIds['Deny']
        $fromEvents = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -EventReader { @{ $key = @('Enabled:UMCI', 'Enabled:Audit Mode') } }.GetNewClosure())
        $deny = @($fromEvents | Where-Object { $_.Role -eq 'DenyBase' })[0]
        Assert-Equal 'audit' $deny.Mode 'optie uit gebeurtenis 3099'
        Assert-Equal 'event-3099' $deny.ModeSource 'bron is de gebeurtenis'
        Assert-Equal 'unknown' (@($fromEvents | Where-Object { $_.Role -eq 'AllowBase' })[0]).Mode 'zonder gebeurtenis blijft de modus onbekend'

        $broken = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -EventReader { throw 'logboek ontbreekt' })
        Assert-Equal 5 $broken.Count 'een fout bij het lezen van het logboek breekt de staat niet'
        Assert-Throws -Action { Get-RiseAppControlState -Runner { param($Arguments) throw 'CiTool ontbreekt' } } -Pattern 'CiTool ontbreekt' -Message 'een fout van CiTool zelf is een fout'
        Assert-Equal 0 @(Get-RiseAppControlState -Runner { param($Arguments) @() }).Count 'geen uitvoer geeft een lege lijst'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlState: de tekstuitvoer van CiTool --list-policies zoals Learn die toont' -Action {
        $text = @(
            'Policy ID: ' + $systemId
            'Base Policy ID: ' + $systemId
            'Friendly Name: Windows'
            'Version: 10.0.0.0'
            'Platform Policy: true'
            'Policy is Signed: true'
            'Has File on Disk: false'
            'Is Currently Enforced: true'
            'Is Authorized: true'
            'Status: OK'
            ''
            'Policy ID: ' + $packId
            'Base Policy ID: ' + $allowId
            'Friendly Name: RISE-AppControl-Pack-demo-pack'
            'Version: 1.0.0.0'
            'Platform Policy: false'
            'Policy is Signed: false'
            'Has File on Disk: true'
            'Is Currently Enforced: false'
            'Is Authorized: true'
            'Status: OK'
        )
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $text }.GetNewClosure() -EventReader { @{} } -PackNames @('demo-pack'))
        Assert-Equal 2 $state.Count 'twee beleidsregels'
        Assert-Equal 'System' $state[0].Role 'beleid van Windows'
        Assert-True ($state[0].IsSystemPolicy -eq $true -and $state[0].IsSigned -eq $true -and $state[0].IsOnDisk -eq $false) 'de velden worden gelezen'
        Assert-Equal 'PackSupplemental' $state[1].Role 'aanvulling'
        Assert-True ($state[1].IsActive -eq $false) 'Is Currently Enforced: false'
        Assert-Equal 'OK' $state[1].Status 'status'
    }

    Invoke-ImageTest -Name 'ConvertFrom-RiseCiOptionsHex: het veld Options van gebeurtenis 3099 volgens de bittabel van Learn' -Action {
        Assert-Equal 'Enabled:Audit Mode' (@(ConvertFrom-RiseCiOptionsHex -Hex '0x10000') -join ',') 'bit 16'
        Assert-Equal 'Enabled:UMCI,Enabled:Audit Mode' (@(ConvertFrom-RiseCiOptionsHex -Hex '10004') -join ',') 'bits 2 en 16'
        Assert-Equal 0 @(ConvertFrom-RiseCiOptionsHex -Hex '0').Count 'geen bits, geen opties'
        Assert-Throws -Action { ConvertFrom-RiseCiOptionsHex -Hex 'xyz' } -Pattern 'Geen geldige hex-waarde' -Message 'geen hex'
        Assert-Throws -Action { ConvertFrom-RiseCiOptionsHex -Hex '123456789' } -Pattern 'Geen geldige hex-waarde' -Message 'te lang'
    }

    Invoke-ImageTest -Name 'Gebeurtenis 3099: de velden die op de runner zijn gemeten (PolicyGUID en Options) worden gelezen' -Action {
        $module = Get-Module RiseAppControl
        $template = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3099</EventID></System><EventData>
<Data Name="PolicyNameLength">13</Data><Data Name="PolicyNameBuffer">Beleid voor de toets</Data>
<Data Name="PolicyIdLength">12</Data><Data Name="PolicyIdBuffer">1.0.0.0</Data>
<Data Name="PolicyGUID">@GUID@</Data><Data Name="Status">0x0</Data>
<Data Name="Options">@OPTIONS@</Data><Data Name="OptionsV2">0x0</Data>
</EventData></Event>
'@
        $xml = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', '0x10004')
        $parsed = & $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $xml
        Assert-Equal '00000000-0000-0000-0000-000000000303' $parsed.PolicyId 'het beleids-ID'
        Assert-Equal 'Enabled:UMCI,Enabled:Audit Mode' ($parsed.Options -join ',') 'de opties uit het veld Options en niet uit OptionsV2'
        $noGuid = $template.Replace('@GUID@', 'geen guid').Replace('@OPTIONS@', '0x10004')
        Assert-True ($null -eq (& $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $noGuid)) 'zonder GUID geen resultaat'
        $noOptions = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', 'onbekend')
        Assert-True ($null -eq (& $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $noOptions)) 'zonder opties geen resultaat'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlBaseStatus: aanwezig, actief, modus en handhaving per basisbeleid' -Action {
        $enforcedJson = New-CiToolJson -AllowOptionText 'Enabled:UMCI'
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $enforcedJson }.GetNewClosure() -EventReader { @{ $generatorIds['Deny'] = @('Enabled:UMCI', 'Enabled:Audit Mode') } }.GetNewClosure())
        $status = @(Get-RiseAppControlBaseStatus -State $state)
        Assert-Equal 'AllowBase,DenyBase' (($status | ForEach-Object { $_.Role }) -join ',') 'beide basisbeleiden'
        Assert-True ($status[0].Enforced) 'de toegestane lijst handhaaft'
        Assert-True (-not $status[1].Enforced) 'de verbodsbasis in auditmodus handhaaft niet'
        Assert-Equal 'het beleid staat in auditmodus' $status[1].Reason 'reden'
        $missing = @(Get-RiseAppControlBaseStatus -State @())
        Assert-Equal 'missing,missing' (($missing | ForEach-Object { $_.Mode }) -join ',') 'zonder beleid'
        Assert-True (-not $missing[0].Present -and -not $missing[0].Enforced) 'afwezig is niet gehandhaafd'
        $plainJson = New-CiToolJson
        $unknown = @(Get-RiseAppControlBaseStatus -State @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -EventReader { @{} }))
        Assert-True (-not $unknown[0].Enforced) 'een onbekende modus telt niet als gehandhaafd'
        Assert-Equal 'de modus van het beleid is niet te lezen' $unknown[0].Reason 'reden bij een onbekende modus'
        $inactive = @(Get-RiseAppControlBaseStatus -State @([pscustomobject]@{ Role = 'AllowBase'; IsActive = $false; Mode = 'enforced' }))
        Assert-Equal 'het beleid is niet actief' $inactive[0].Reason 'een niet actief beleid'
        Assert-True (-not $inactive[0].Enforced) 'is niet gehandhaafd'
    }

    $demoApps = @(
        [pscustomobject]@{ Path = 'C:\Program Files\Demo\path-app.exe' }
        [pscustomobject]@{ PackageName = 'Vendor.Packaged'; Publisher = 'CN=VENDOR, O=VENDOR, C=NL' }
    )
    $applockerXml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $demoApps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32)

    Invoke-ImageTest -Name 'Get-RiseAppLockerXml in Windows PowerShell 5.1: dezelfde XML bij dezelfde invoer, goed gevormd' -Action {
        $again = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $demoApps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32)
        Assert-Equal $applockerXml $again 'deterministisch'
        $summary = Get-RiseAppLockerSummary -Xml $applockerXml
        Assert-Equal 'Appx,Dll,Exe,Msi,Script' (($summary.Collections | ForEach-Object { $_.Type }) -join ',') 'collecties'
        Assert-Equal 'Enabled,NotConfigured,Enabled,Enabled,Enabled' (($summary.Collections | ForEach-Object { $_.EnforcementMode }) -join ',') 'modi'
        Assert-Equal 64 $summary.Fingerprint.Length 'vingerafdruk'
    }

    Invoke-ImageTest -Name 'Set-RiseAppLockerPolicy: een plan zonder -Apply, vier stappen met -Apply en een controle van het teruggelezen beleid' -Action {
        $neverCalled = { param($Action, $Arguments) throw 'een plan mag niets aanroepen' }
        $plan = Set-RiseAppLockerPolicy -Xml $applockerXml -Runner $neverCalled
        Assert-Equal 'plan' $plan.Mode 'standaard een plan'
        Assert-Equal 'validate-policy,appid-auto,set-policy,local-policy' (($plan.Items | ForEach-Object { $_.Id }) -join ',') 'de stappen'
        Assert-Equal 'sc.exe config appidsvc start= auto' (@($plan.Items | Where-Object { $_.Id -eq 'appid-auto' })[0]).Command 'de service via sc.exe'
        Assert-Equal 'NotConfigured' $plan.ServicesEnforcement 'services worden niet gehandhaafd'
        Assert-Equal 64 $plan.Fingerprint.Length 'vingerafdruk'

        $log = New-Object System.Collections.Generic.List[string]
        $good = { param($Action, $Arguments) $log.Add($Action); if ($Action -eq 'local-policy') { return $applockerXml }; return 'ok' }.GetNewClosure()
        $applied = Set-RiseAppLockerPolicy -Xml $applockerXml -Apply -Runner $good
        Assert-Equal 'applied' $applied.Mode 'toegepast'
        Assert-Equal 'validate-policy,appid-auto,set-policy,local-policy' ($log -join ',') 'volgorde: eerst controleren en de service, dan het beleid, dan teruglezen'

        $reformatDoc = New-Object System.Xml.XmlDocument
        $reformatDoc.LoadXml($applockerXml)
        foreach ($node in $reformatDoc.SelectNodes('//*[@Id]')) {
            $node.SetAttribute('Name', 'andere naam')
            $node.SetAttribute('Description', 'andere beschrijving')
        }
        $reformatted = $reformatDoc.OuterXml
        $loose = { param($Action, $Arguments) if ($Action -eq 'local-policy') { return $reformatted }; return 'ok' }.GetNewClosure()
        Assert-Equal 'applied' (Set-RiseAppLockerPolicy -Xml $applockerXml -Apply -Runner $loose).Mode 'AppLocker mag de opmaak en de namen veranderen'

        $other = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()
        $wrong = { param($Action, $Arguments) if ($Action -eq 'local-policy') { return $other }; return 'ok' }.GetNewClosure()
        Assert-Throws -Action { Set-RiseAppLockerPolicy -Xml $applockerXml -Apply -Runner $wrong } -Pattern 'wijkt af' -Message 'een teruggelezen beleid dat afwijkt'

        $stop = { param($Action, $Arguments) if ($Action -eq 'validate-policy') { throw 'XML geweigerd' }; return 'ok' }
        Assert-Throws -Action { Set-RiseAppLockerPolicy -Xml $applockerXml -Apply -Runner $stop } -Pattern 'XML geweigerd' -Message 'AppLocker keurt de XML af'
        Assert-Throws -Action { Set-RiseAppLockerPolicy -Xml '<AppLockerPolicy Version="1"><RuleCollection Type="Spel" EnforcementMode="Enabled" /></AppLockerPolicy>' } -Pattern 'Onbekende regelcollectie' -Message 'onbekende collectie'
        Assert-Throws -Action { Set-RiseAppLockerPolicy -Xml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Streng" /></AppLockerPolicy>' } -Pattern 'Onbekende handhavingsmodus' -Message 'onbekende modus'
        Assert-Throws -Action { Set-RiseAppLockerPolicy -Xml '<Iets />' } -Pattern 'geen AppLockerPolicy' -Message 'verkeerd hoofdelement'
    }

    Invoke-ImageTest -Name 'Get-RiseAppLockerState: service en effectief beleid via een Runner, en een veilig antwoord bij fouten' -Action {
        $fingerprint = (Get-RiseAppLockerSummary -Xml $applockerXml).Fingerprint
        $runner = {
            param($Action, $Arguments)
            if ($Action -eq 'service-state') { return [pscustomobject]@{ StartType = 'Automatic'; Status = 'Running' } }
            if ($Action -eq 'effective-policy') { return $applockerXml }
            throw "onverwachte actie $Action"
        }.GetNewClosure()
        $state = Get-RiseAppLockerState -Runner $runner
        Assert-True ($state.ServiceAutomatic -and $state.ServiceRunning) 'service automatisch en gestart'
        Assert-True $state.PolicyPresent 'beleid aanwezig'
        Assert-Equal 'Appx,Exe,Msi,Script' (($state.EnforcedCollections | Sort-Object) -join ',') 'gehandhaafde collecties'
        Assert-Equal $fingerprint $state.Fingerprint 'vingerafdruk van het effectieve beleid'
        Assert-Equal 'NotConfigured' $state.ServicesEnforcement 'services'

        $failing = { param($Action, $Arguments) throw 'niet beschikbaar' }
        $empty = Get-RiseAppLockerState -Runner $failing
        Assert-True (-not $empty.PolicyPresent) 'geen beleid bij een fout'
        Assert-True (-not $empty.ServiceAutomatic) 'service onbekend bij een fout'
        Assert-Equal '' $empty.Fingerprint 'geen vingerafdruk'
        Assert-Equal 0 @($empty.EnforcedCollections).Count 'geen collecties'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
