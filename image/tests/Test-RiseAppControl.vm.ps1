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

# De naam, de Id en de versie die de generator in de beleidsinformatie zet. Gebeurtenis 3099 noemt de naam en de Id; de
# module voor de VM verwacht daarvan een vaste vorm.
function Get-GeneratedIdentity {
    param([Parameter(Mandatory)] [string] $Path)
    $identityDoc = New-Object System.Xml.XmlDocument
    $identityDoc.Load($Path)
    $identityNs = New-Object System.Xml.XmlNamespaceManager($identityDoc.NameTable)
    $identityNs.AddNamespace('ci', 'urn:schemas-microsoft-com:sipolicy')
    $infoName = $identityDoc.SelectSingleNode("/ci:SiPolicy/ci:Settings/ci:Setting[@Provider='PolicyInfo'][@ValueName='Name']", $identityNs).InnerText.Trim()
    $infoId = $identityDoc.SelectSingleNode("/ci:SiPolicy/ci:Settings/ci:Setting[@Provider='PolicyInfo'][@ValueName='Id']", $identityNs).InnerText.Trim()
    $version = $identityDoc.SelectSingleNode('/ci:SiPolicy/ci:VersionEx', $identityNs).InnerText.Trim()
    return @{ Name = $infoName; InfoId = $infoId; Version = $version }
}
$generatorIdentity = @{ Allow = (Get-GeneratedIdentity -Path $allowAudit.Path); Deny = (Get-GeneratedIdentity -Path $denyAudit.Path) }
Remove-Module RiseAppControlPolicy

Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
$module = Get-Module RiseAppControl

$systemId = '{00000000-0000-0000-0000-000000000301}'
$otherId = '{00000000-0000-0000-0000-000000000302}'
$allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B')
$denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B')
$packId = (Get-RiseAppControlPolicyId -Role PackSupplemental -Name 'demo-pack').ToString('B')

# Een vaste starttijd van Windows (UTC) en het bewijs uit een gebeurtenis 3099 zoals Get-RiseAppControlState het wil.
$bootTime = [datetime]::SpecifyKind([datetime] '2026-12-20T08:00:00', [System.DateTimeKind]::Utc)
function New-Evidence {
    param(
        [string] $Name = 'RISE-AppControl-Deny',
        [string] $InfoId = $generatorIdentity['Deny'].InfoId,
        [string] $Options = 'Enabled:UMCI,Enabled:Audit Mode',
        [AllowNull()] [object] $Time = $bootTime.AddMinutes(1),
        [AllowNull()] [object] $Status = 0
    )
    return @{ Options = @($Options -split ','); Time = $Time; Name = $Name; InfoId = $InfoId; Status = $Status }
}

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

    Invoke-ImageTest -Name 'Get-RiseAppControlState: de modus komt uit PolicyOptions of uit gebeurtenis 3099 van de huidige start' -Action {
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
        $evidence = New-Evidence
        $fromEvents = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -BootTime $bootTime -EventReader { param($Since) @{ $key = $evidence } }.GetNewClosure())
        $deny = @($fromEvents | Where-Object { $_.Role -eq 'DenyBase' })[0]
        Assert-Equal 'audit' $deny.Mode 'optie uit gebeurtenis 3099'
        Assert-Equal 'event-3099' $deny.ModeSource 'bron is de gebeurtenis'
        Assert-Equal '' $deny.ModeNote 'er is niets geweigerd'
        Assert-Equal 'unknown' (@($fromEvents | Where-Object { $_.Role -eq 'AllowBase' })[0]).Mode 'zonder gebeurtenis blijft de modus onbekend'

        $broken = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -BootTime $bootTime -EventReader { throw 'logboek ontbreekt' })
        Assert-Equal 5 $broken.Count 'een fout bij het lezen van het logboek breekt de staat niet'
        Assert-Throws -Action { Get-RiseAppControlState -Runner { param($Arguments) throw 'CiTool ontbreekt' } } -Pattern 'CiTool ontbreekt' -Message 'een fout van CiTool zelf is een fout'
        Assert-Equal 0 @(Get-RiseAppControlState -Runner { param($Arguments) @() }).Count 'geen uitvoer geeft een lege lijst'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlState: een gebeurtenis 3099 van een eerdere start, met een andere naam of versie of zonder Status 0 telt niet' -Action {
        $plainJson = New-CiToolJson
        $key = $generatorIds['Deny']
        $readerFor = { param($Item, $PolicyKey) $capturedItem = $Item; $capturedKey = $PolicyKey; return { param($Since) @{ $capturedKey = $capturedItem } }.GetNewClosure() }
        $cases = @(
            @{ Name = 'voor de start van Windows'; Evidence = (New-Evidence -Time $bootTime.AddSeconds(-1)); Pattern = 'eerdere start' }
            @{ Name = 'van gisteren, een andere start'; Evidence = (New-Evidence -Time $bootTime.AddDays(-1) -Options 'Enabled:UMCI'); Pattern = 'eerdere start' }
            @{ Name = 'met de naam van de auditversie terwijl de gehandhaafde versie is geladen'; Evidence = (New-Evidence -Name 'RISE-AppControl-Deny-Audit'); Pattern = 'naam' }
            @{ Name = 'met een andere versie'; Evidence = (New-Evidence -InfoId 'RISE-0.9.0.0'); Pattern = 'versie' }
            @{ Name = 'met een Id die geen versie van RISE is'; Evidence = (New-Evidence -InfoId 'TE-Remote-Management'); Pattern = 'versie' }
            @{ Name = 'met Status 0xC0000005'; Evidence = (New-Evidence -Status ([int64] 3221225477)); Pattern = 'Status' }
            @{ Name = 'zonder Status'; Evidence = (New-Evidence -Status $null); Pattern = 'Status' }
            @{ Name = 'zonder tijd'; Evidence = (New-Evidence -Time $null); Pattern = 'geen tijd' }
            @{ Name = 'in de oude vorm, alleen een lijst met opties'; Evidence = @('Enabled:UMCI', 'Enabled:Audit Mode'); Pattern = 'geen tijd' }
        )
        foreach ($case in $cases) {
            $reader = & $readerFor $case.Evidence $key
            $state = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -BootTime $bootTime -EventReader $reader)
            $deny = @($state | Where-Object { $_.Role -eq 'DenyBase' })[0]
            Assert-Equal 'unknown' $deny.Mode ('een gebeurtenis ' + $case.Name + ' geeft een onbekende modus')
            Assert-Equal 'none' $deny.ModeSource ('en geen bron: ' + $case.Name)
            Assert-True ($deny.ModeNote -like ('*' + $case.Pattern + '*')) ('de reden staat in ModeNote (' + $case.Name + '): ' + $deny.ModeNote)
            $status = @(Get-RiseAppControlBaseStatus -State $state | Where-Object { $_.Role -eq 'DenyBase' })[0]
            Assert-True (-not $status.Enforced) ('en het telt niet als gehandhaafd: ' + $case.Name)
        }

        # Het gevaarlijke geval: de auditversie is geladen, maar een gebeurtenis van deze start zegt 'gehandhaafd'
        # (de gehandhaafde versie had hetzelfde ID en stond eerder in dezelfde start geladen).
        $auditRecordJson = New-CiToolJson -AllowOptionText ''
        $staleEnforced = New-Evidence -Name 'RISE-AppControl-Allow' -Options 'Enabled:UMCI,Enabled:Dynamic Code Security'
        $allowKey = $generatorIds['Allow']
        $reader = { param($Since) @{ $allowKey = $staleEnforced } }.GetNewClosure()
        $renamedJson = $auditRecordJson.Replace('"RISE-AppControl-Allow"', '"RISE-AppControl-Allow-Audit"')
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $renamedJson }.GetNewClosure() -BootTime $bootTime -EventReader $reader)
        $allowState = @($state | Where-Object { $_.Role -eq 'AllowBase' })[0]
        Assert-Equal 'RISE-AppControl-Allow-Audit' $allowState.FriendlyName 'CiTool noemt de auditversie'
        Assert-Equal 'unknown' $allowState.Mode 'het oude bewijs van de gehandhaafde versie telt niet'
        Assert-True (-not (@(Get-RiseAppControlBaseStatus -State $state | Where-Object { $_.Role -eq 'AllowBase' })[0]).Enforced) 'de toegestane lijst geldt niet als gehandhaafd'

        # Het bewijs van een beleid buiten RISE is niet aan een versie te koppelen.
        $otherKey = $otherId.Trim('{', '}')
        $otherEvidence = New-Evidence -Name 'Onbekend' -InfoId '1.0.0.0'
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -BootTime $bootTime -EventReader { param($Since) @{ $otherKey = $otherEvidence } }.GetNewClosure())
        $other = @($state | Where-Object { $_.Role -eq 'Other' })[0]
        Assert-Equal 'unknown' $other.Mode 'een beleid buiten RISE blijft onbekend'
        Assert-True ($other.ModeNote -like '*niet aan een gebeurtenis te koppelen*') 'met de reden'

        # De lezer krijgt de starttijd mee, en zonder -BootTime leest de module die van Windows.
        $received = New-Object System.Collections.Generic.List[object]
        $spy = { param($Since) $received.Add($Since); return @{} }.GetNewClosure()
        $null = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -BootTime $bootTime -EventReader $spy)
        Assert-Equal 1 $received.Count 'de lezer wordt een keer aangeroepen'
        Assert-Equal $bootTime.ToString('o') ([datetime] $received[0]).ToUniversalTime().ToString('o') 'met de starttijd van Windows'
        $received.Clear()
        $null = @(Get-RiseAppControlState -Runner { param($Arguments) $plainJson }.GetNewClosure() -EventReader $spy)
        $boot = & $module { Get-RiseBootTime }
        if ($null -ne $boot) {
            Assert-Equal 1 $received.Count 'zonder -BootTime leest de module de starttijd van Windows'
            Assert-True ([datetime] $received[0] -le [datetime]::UtcNow) 'de starttijd van Windows ligt niet in de toekomst'
            Assert-Equal ([System.DateTimeKind]::Utc) ([datetime] $boot).Kind 'Get-RiseBootTime geeft UTC'
        }
        else {
            Assert-Equal 0 $received.Count 'zonder starttijd van Windows wordt het logboek niet gelezen'
        }
    }

    Invoke-ImageTest -Name 'Test-RiseCiPolicyEvidence en de keuze van het nieuwste bewijs per beleid' -Action {
        $record = [pscustomobject]@{ FriendlyName = 'RISE-AppControl-Allow'; Version = '1.0.0.0' }
        $good = New-Evidence -Name 'RISE-AppControl-Allow'
        $accepted = & $module { param($r, $e, $b) Test-RiseCiPolicyEvidence -Record $r -Role 'AllowBase' -Evidence $e -BootTimeUtc $b } $record $good $bootTime
        Assert-True $accepted.Accepted 'goed bewijs wordt geaccepteerd'
        $noBoot = & $module { param($r, $e) Test-RiseCiPolicyEvidence -Record $r -Role 'AllowBase' -Evidence $e -BootTimeUtc $null } $record $good
        Assert-True (-not $noBoot.Accepted) 'zonder starttijd is er geen bewijs'
        Assert-True ($noBoot.Reason -like '*starttijd*') 'met de reden'
        $atBoot = & $module { param($r, $e, $b) Test-RiseCiPolicyEvidence -Record $r -Role 'AllowBase' -Evidence $e -BootTimeUtc $b } $record (New-Evidence -Name 'RISE-AppControl-Allow' -Time $bootTime) $bootTime
        Assert-True $atBoot.Accepted 'een gebeurtenis op het moment van de start telt'
        $nameCase = & $module { param($r, $e, $b) Test-RiseCiPolicyEvidence -Record $r -Role 'AllowBase' -Evidence $e -BootTimeUtc $b } $record (New-Evidence -Name 'rise-appcontrol-allow') $bootTime
        Assert-True $nameCase.Accepted 'hoofdletters tellen niet bij de naam'

        $template = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3099</EventID><TimeCreated SystemTime="@TIME@" /></System><EventData>
<Data Name="PolicyNameLength">13</Data><Data Name="PolicyNameBuffer">@NAME@</Data>
<Data Name="PolicyIdLength">12</Data><Data Name="PolicyIdBuffer">@INFOID@</Data>
<Data Name="PolicyGUID">{00000000-0000-0000-0000-000000000303}</Data><Data Name="Status">0x0</Data>
<Data Name="Options">@OPTIONS@</Data><Data Name="OptionsV2">0x0</Data>
</EventData></Event>
'@
        $older = $template.Replace('@TIME@', '2026-12-20T07:00:00.1234567Z').Replace('@NAME@', 'RISE-AppControl-Allow-Audit').Replace('@INFOID@', 'RISE-1.0.0.0').Replace('@OPTIONS@', '0x10004')
        $newer = $template.Replace('@TIME@', '2026-12-20T09:30:00.0000000Z').Replace('@NAME@', 'RISE-AppControl-Allow').Replace('@INFOID@', 'RISE-1.0.0.0').Replace('@OPTIONS@', '0x4')
        $noTime = $template.Replace('<TimeCreated SystemTime="@TIME@" />', '').Replace('@NAME@', 'x').Replace('@INFOID@', 'y').Replace('@OPTIONS@', '0x4')
        $map = & $module { param($texts) ConvertTo-RiseCiEvidenceMap -EventXml $texts } @($older, $noTime, $newer)
        Assert-Equal 1 $map.Count 'een beleids-ID'
        $item = $map['00000000-0000-0000-0000-000000000303']
        Assert-Equal 'RISE-AppControl-Allow' $item.Name 'het nieuwste bewijs wint, ook als het oudere eerder in de lijst staat'
        Assert-Equal 'Enabled:UMCI' ($item.Options -join ',') 'met de opties van die gebeurtenis'
        Assert-Equal '2026-12-20T09:30:00.0000000Z' $item.Time.ToString('o') 'het tijdstip is UTC'
        $reversed = & $module { param($texts) ConvertTo-RiseCiEvidenceMap -EventXml $texts } @($newer, $older)
        Assert-Equal 'RISE-AppControl-Allow' $reversed['00000000-0000-0000-0000-000000000303'].Name 'de volgorde van de lijst doet er niet toe'
    }

    Invoke-ImageTest -Name 'De module voor de VM verwacht de naam en de Id die de generator in de beleidsinformatie zet' -Action {
        foreach ($role in 'Allow', 'Deny') {
            $identity = $generatorIdentity[$role]
            Assert-Equal ('RISE-' + $identity.Version) $identity.InfoId "de Id van het beleid $role is RISE- en de versie"
            Assert-Equal $identity.InfoId (& $module { param($r, $v) Get-RiseExpectedPolicyInfoId -Role $r -Version $v } ($role + 'Base') $identity.Version) "de verwachte Id van de module is die van de generator ($role)"
            Assert-True ($identity.Name -like '*-Audit') "de auditversie van $role heeft de naam met -Audit; de gehandhaafde versie niet"
        }
        Assert-Equal $null (& $module { Get-RiseExpectedPolicyInfoId -Role 'PackSupplemental' -Version '1.0.0.0' }) 'een aanvulling heeft geen verwachte Id; haar modus is inherited'
        Assert-Equal $null (& $module { Get-RiseExpectedPolicyInfoId -Role 'Other' -Version '1.0.0.0' }) 'een ander beleid ook niet'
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

    Invoke-ImageTest -Name 'Gebeurtenis 3099: de velden die op de runner zijn gemeten (PolicyGUID, Options, naam, Id, Status en tijd) worden gelezen' -Action {
        $module = Get-Module RiseAppControl
        $template = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3099</EventID><TimeCreated SystemTime="2026-12-20T08:15:30.4029179Z" /></System><EventData>
<Data Name="PolicyNameLength">13</Data><Data Name="PolicyNameBuffer">Beleid voor de toets</Data>
<Data Name="PolicyIdLength">12</Data><Data Name="PolicyIdBuffer">@INFOID@</Data>
<Data Name="PolicyGUID">@GUID@</Data><Data Name="Status">0x0</Data>
<Data Name="Options">@OPTIONS@</Data><Data Name="OptionsV2">0x0</Data>
</EventData></Event>
'@
        $xml = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', '0x10004').Replace('@INFOID@', 'RISE-1.0.0.0')
        $parsed = & $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $xml
        Assert-Equal '00000000-0000-0000-0000-000000000303' $parsed.PolicyId 'het beleids-ID'
        Assert-Equal 'Enabled:UMCI,Enabled:Audit Mode' ($parsed.Options -join ',') 'de opties uit het veld Options en niet uit OptionsV2'
        Assert-Equal 'Beleid voor de toets' $parsed.Name 'de naam uit PolicyNameBuffer'
        Assert-Equal 'RISE-1.0.0.0' $parsed.InfoId 'de Id uit PolicyIdBuffer'
        Assert-Equal ([int64] 0) $parsed.Status 'Status 0x0'
        Assert-Equal '2026-12-20T08:15:30.4029179Z' $parsed.Time.ToString('o') 'het tijdstip uit TimeCreated, in UTC'
        Assert-Equal ([System.DateTimeKind]::Utc) $parsed.Time.Kind 'als UTC'
        $guidLikeId = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', '0x10004').Replace('@INFOID@', '{00000000-0000-0000-0000-000000000999}')
        $guidParsed = & $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $guidLikeId
        Assert-Equal '00000000-0000-0000-0000-000000000303' $guidParsed.PolicyId 'een Id die op een GUID lijkt, is het beleids-ID niet'
        $failed = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', '0x10004').Replace('@INFOID@', 'x').Replace('<Data Name="Status">0x0</Data>', '<Data Name="Status">0xC0000005</Data>')
        Assert-Equal ([int64] 3221225477) (& $module { param($text) (ConvertFrom-RiseCiPolicyEventXml -EventXml $text).Status } $failed) 'Status 0xC0000005'
        $noGuid = $template.Replace('@GUID@', 'geen guid').Replace('@OPTIONS@', '0x10004').Replace('@INFOID@', 'RISE-1.0.0.0')
        Assert-True ($null -eq (& $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $noGuid)) 'zonder GUID geen resultaat'
        $noOptions = $template.Replace('@GUID@', '{00000000-0000-0000-0000-000000000303}').Replace('@OPTIONS@', 'onbekend').Replace('@INFOID@', 'RISE-1.0.0.0')
        Assert-True ($null -eq (& $module { param($text) ConvertFrom-RiseCiPolicyEventXml -EventXml $text } $noOptions)) 'zonder opties geen resultaat'
    }

    Invoke-ImageTest -Name 'Get-RiseAppControlBaseStatus: aanwezig, actief, modus en handhaving per basisbeleid' -Action {
        $enforcedJson = New-CiToolJson -AllowOptionText 'Enabled:UMCI'
        $denyKey = $generatorIds['Deny']
        $denyEvidence = New-Evidence
        $state = @(Get-RiseAppControlState -Runner { param($Arguments) $enforcedJson }.GetNewClosure() -BootTime $bootTime -EventReader { param($Since) @{ $denyKey = $denyEvidence } }.GetNewClosure())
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

    Invoke-ImageTest -Name 'Windows PowerShell 5.1: de uitzonderingen op pad staan in de XML en Get-RiseWritableWindowsFolders vindt een beschrijfbare map' -Action {
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($applockerXml)
        $windowsRule = @($doc.SelectNodes("/AppLockerPolicy/RuleCollection[@Type='Exe']/FilePathRule[@UserOrGroupSid='S-1-1-0']") | Where-Object { $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*' })[0]
        $paths = @($windowsRule.SelectNodes('Exceptions/FilePathCondition') | ForEach-Object { $_.GetAttribute('Path') })
        foreach ($expected in '%WINDIR%\Temp\*', '%WINDIR%\Tasks\*', '%WINDIR%\tracing\*', '%WINDIR%\System32\spool\drivers\color\*') {
            Assert-True ($paths -contains $expected) "$expected is een uitzondering op de regel voor Windows"
        }
        Assert-True (@($windowsRule.SelectNodes('Exceptions/FilePublisherCondition')).Count -ge 30) 'en de hulpprogramma''s blijven uitzonderingen op uitgever en originele bestandsnaam'

        $tree = Join-Path $workspace 'acl-scan'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        foreach ($name in 'open', 'closed') {
            $path = Join-Path $tree $name
            New-Item -ItemType Directory -Path $path -Force | Out-Null
            $acl = Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($explicit in @($acl.Access | Where-Object { -not $_.IsInherited })) { [void] $acl.RemoveAccessRule($explicit) }
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
            if ($name -eq 'open') {
                $users = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($users, 'Modify', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
            }
            Set-Acl -LiteralPath $path -AclObject $acl
        }
        $result = Get-RiseWritableWindowsFolders -Root $tree
        Assert-Equal 1 @($result.Folders).Count 'een beschrijfbare map'
        Assert-Equal (Join-Path $tree 'open') $result.Folders[0].Path 'de map met Modify voor Users'
        Assert-Equal 'Users: Modify' $result.Folders[0].Rights 'de rechten'
        Assert-Equal 3 $result.Scanned 'de werkmap en twee mappen zijn gelezen'
        $skipped = Get-RiseWritableWindowsFolders -Root $tree -Skip 'open'
        Assert-Equal 0 @($skipped.Folders).Count 'een overgeslagen map wordt niet gelezen'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
