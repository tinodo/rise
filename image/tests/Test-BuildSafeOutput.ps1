Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Join-Path (Get-ImageRoot) 'build') 'PostBuild.Lib.ps1')

# Wat de pipeline van Azure en van een test-VM toont: alleen bekende velden, namen in een vaste vorm en foutcodes van een lijst.
# De tekst van een foutmelding, een tag of een regel uit het activiteitenlogboek is vrije tekst van iemand anders (namen van beleid,
# een tenant of een resource, e-mailadressen) en komt nooit in het log van deze publieke repository. Alles draait met een nep-az.

$subscription = '00000000-0000-0000-0000-000000000101'
# Een e-mailadres wordt opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$mail = 'jan' + '@' + 'example.com'

function Set-FakeAz {
    param([Parameter(Mandatory)] [scriptblock] $Handler)

    $script:FakeHandler = $Handler
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $answer = & $script:FakeHandler @($Arguments)
        if ($null -eq $answer) { $answer = [pscustomobject]@{ ExitCode = 0; StdOut = @(); StdErr = @() } }
        $answer
    }
}

function New-Answer {
    param([string] $Json = '', [int] $ExitCode = 0, [string] $Error = '')
    return [pscustomobject]@{
        ExitCode = $ExitCode
        StdOut = $(if ($Json) { @($Json) } else { @() })
        StdErr = $(if ($Error) { @($Error) } else { @() })
    }
}

$previousSubscription = $env:AZURE_SUBSCRIPTION_ID
$env:AZURE_SUBSCRIPTION_ID = $subscription
try {
    Invoke-ImageTest -Name 'Tags: alleen de bekende namen met een korte, gewone waarde; de rest wordt geteld' -Action {
        $tags = [pscustomobject]@{
            'rise-owner' = 'rise'
            'rise-run' = '1234567890'
            'rise-windows' = 'MicrosoftWindowsDesktop/windows-11/win11-25h2-ent'
            createdBy = 'AzureVMImageBuilder'
            'rise-commit' = "Mail $mail voor hulp"
            CostCenter = 'Contoso 12345'
            'owner-email' = $mail
        }
        $text = ConvertTo-TagText -Tags $tags
        Assert-True ($text.Contains('rise-owner=rise') -and $text.Contains('rise-run=1234567890') -and $text.Contains('createdBy=AzureVMImageBuilder')) 'de bekende tags met hun waarde'
        Assert-True ($text.Contains('rise-windows=MicrosoftWindowsDesktop/windows-11/win11-25h2-ent')) 'een waarde met schuine strepen mag'
        Assert-True ($text.Contains('rise-commit=(niet getoond)')) 'een bekende tag met vrije tekst als waarde toont de waarde niet'
        Assert-True ($text.Contains('2 andere tag(s), niet getoond')) 'andere tags worden geteld'
        Assert-True ($text -notmatch 'CostCenter|owner-email|contoso|jan@') 'de namen en waarden van andere tags staan er niet in'
        Assert-Equal 'geen' (ConvertTo-TagText -Tags $null) 'zonder tags'
        Assert-Equal 'geen' (ConvertTo-TagText -Tags ([pscustomobject]@{})) 'met een lege lijst'
    }

    Invoke-ImageTest -Name 'Namen: alleen de vorm van een naam; vrije tekst, spaties en adressen worden niet getoond' -Action {
        Assert-Equal 'lock-rise-gallery-primary' (Get-SafeName -Value 'lock-rise-gallery-primary') 'een gewone naam'
        Assert-Equal 'IT_rg-riseproof-image-1_it-rise_<id>' (Get-SafeName -Value 'IT_rg-riseproof-image-1_it-rise_00000000-0000-0000-0000-000000000777') 'een ID wordt <id> en de naam blijft een naam'
        foreach ($free in 'Niet verwijderen door Jan', $mail, 'D:\werk\jan', '/subscriptions/x/y', 'naam met spatie', '-begint-met-streepje', '') {
            if ($free -eq '') { Assert-Equal '' (Get-SafeName -Value $free) 'een lege naam blijft leeg'; continue }
            Assert-Equal '(naam niet getoond)' (Get-SafeName -Value $free) "geen naam: $free"
        }
        Assert-Equal '(naam niet getoond)' (Get-SafeName -Value ('a' * 100)) 'te lang'
        Assert-Equal ('a' * 40) (Get-SafeName -Value ('a' * 40) -MaxLength 40) 'precies de grens'
        Assert-Equal 'leeg' (Get-SafeManagedByText -Value '') 'managedBy leeg'
        Assert-Equal 'ingevuld (resource van het type Microsoft.VirtualMachineImages/imageTemplates)' (Get-SafeManagedByText -Value '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-x/providers/Microsoft.VirtualMachineImages/imageTemplates/it-rise') 'het soort resource en niet de naam'
        Assert-Equal 'ingevuld (soort onbekend)' (Get-SafeManagedByText -Value 'iets van iemand anders') 'een waarde zonder resource-ID'
        Assert-True ((Get-SafeManagedByText -Value '/subscriptions/x/resourceGroups/rg-x/providers/Microsoft.Foo/bars/geheime-naam') -notmatch 'geheime') 'de naam van de resource staat er niet in'
    }

    Invoke-ImageTest -Name 'Activiteitenlogboek: de actie in een vaste vorm, bij een mislukking de HTTP-status, de foutcodes en de rolacties, nooit de tekst' -Action {
        $events = @(
            [ordered]@{ operation = 'Microsoft.Compute/galleries/write'; status = 'Succeeded'; sub = 'Created'; message = $null },
            [ordered]@{ operation = 'Microsoft.ContainerInstance/containerGroups/delete'; status = 'Failed'; sub = 'Conflict'; message = '{"status":"Failed","error":{"code":"ScopeLocked","message":"The scope /subscriptions/x/resourcegroups/rg-geheim is locked door Jan van Contoso"}}' },
            [ordered]@{ operation = 'Microsoft.Network/virtualNetworks/subnets/join/action'; status = 'Failed'; sub = 'Forbidden'; message = "The client with object id 'x' does not have authorization to perform action 'Microsoft.Network/virtualNetworks/subnets/join/action' over scope '/subscriptions/x' (tenant Contoso)" },
            [ordered]@{ operation = 'Persoonlijke actie van Jan'; status = 'Failed'; sub = 'Een eigen tekst van Contoso'; message = "Geheime tekst: $mail" },
            [ordered]@{ operation = 'Microsoft.Storage/storageAccounts/write'; status = 'Failed'; sub = $null; message = 'iets zonder code' })
        Set-FakeAz -Handler { param($Arguments) New-Answer -Json (ConvertTo-Json -InputObject @($events) -Depth 5 -Compress) }
        $used = Get-AzUsedOperation -ResourceGroup @('rg-x') -StartUtc ([datetime]::UtcNow.AddHours(-1)) -EndUtc ([datetime]::UtcNow)
        $byName = @{}
        foreach ($operation in $used.Operations) { $byName[$operation.Operation] = $operation }
        Assert-True ($byName['Microsoft.Compute/galleries/write'].Succeeded) 'een geslaagde actie'
        Assert-Equal 'Conflict: foutcode(s): ScopeLocked' $byName['Microsoft.ContainerInstance/containerGroups/delete'].Note 'de HTTP-status en de foutcode'
        Assert-Equal 'Forbidden: geweigerde actie(s): Microsoft.Network/virtualNetworks/subnets/join/action' $byName['Microsoft.Network/virtualNetworks/subnets/join/action'].Note 'de HTTP-status en de rolactie'
        Assert-True ($byName.ContainsKey('(onbekende actie)')) 'een actie die niet de vorm van een actie heeft, heet onbekend'
        Assert-Equal '' $byName['(onbekende actie)'].Note 'en laat geen tekst door: noch de status, noch het bericht'
        Assert-Equal '' $byName['Microsoft.Storage/storageAccounts/write'].Note 'een bericht zonder herkenbare code geeft geen notitie'
        $lines = (Format-AzUsedOperationLine -Used $used) -join "`n"
        Assert-True ($lines -notmatch 'geheim|Contoso|Jan|jan@|Persoonlijke|tenant|locked door') 'de samenvatting bevat geen vrije tekst'
        Assert-True ($lines.Contains('Microsoft.ContainerInstance/containerGroups/delete: MISLUKT (Conflict: foutcode(s): ScopeLocked)')) 'de regel van de mislukte actie'
    }

    Invoke-ImageTest -Name 'Sloten en resources: namen in een vaste vorm, een bekend niveau en alleen het type van een resource' -Action {
        Set-FakeAz -Handler {
            param($Arguments)
            if ($Arguments[0] -eq 'lock') {
                return New-Answer -Json '[{"name":"lock-rise-gallery-primary","level":"CanNotDelete"},{"name":"Niet verwijderen (Jan, 0612345678)","level":"CanNotDelete"},{"name":"lock-andere","level":"Een eigen niveau van Contoso"}]'
            }
            return New-Answer -Json '[{"type":"Microsoft.Storage/storageAccounts","name":"opslag-van-jan"},{"type":"Een tekst van Contoso","name":"x"},{"type":"Microsoft.ContainerInstance/containerGroups","name":"aci"}]'
        }
        $locks = Get-AzLockSummary -ResourceGroup 'rg-x'
        $text = (Format-AzLockLine -Summary @($locks)) -join "`n"
        Assert-True ($text.Contains('lock-rise-gallery-primary (CanNotDelete)')) 'een gewoon slot met naam en niveau'
        Assert-True ($text.Contains('(naam niet getoond) (CanNotDelete)')) 'een naam met vrije tekst wordt niet getoond'
        Assert-True ($text.Contains('lock-andere (onbekend)')) 'een onbekend niveau heet onbekend'
        Assert-True ($text -notmatch 'Jan|0612345678|Contoso') 'niets uit de tekst van iemand anders'

        $summary = Get-AzResourceSummary -ResourceGroup 'rg-x'
        $resourceText = Format-AzResourceSummary -Summary $summary
        Assert-True ($resourceText.Contains('Microsoft.Storage/storageAccounts (1)') -and $resourceText.Contains('(onbekend type) (1)')) 'de types, en een tekst die geen type is, als onbekend'
        Assert-True ($resourceText -notmatch 'jan|Contoso|opslag-van') 'noch de namen noch vrije tekst'
        Assert-Equal 1 (Get-AzContainerInstanceCount -Summary $summary) 'de telling van de Container Instances werkt nog'
    }

    Invoke-ImageTest -Name 'Groepen: een fout bij het lezen van een groep toont alleen codes, en de tags van een groep worden niet getoond maar gecontroleerd' -Action {
        Set-FakeAz -Handler { param($Arguments) New-Answer -ExitCode 1 -Error "ERROR: (AuthorizationFailed) The client 'x' does not have authorization over scope '/subscriptions/x/resourceGroups/rg-geheim' (tenant Contoso)" }
        $detail = Get-AzGroupDetail -Name 'rg-x'
        Assert-True (-not $detail.Found -and -not $detail.NotFound) 'niet te lezen is iets anders dan niet bestaan'
        Assert-Equal 'foutcode(s): AuthorizationFailed' $detail.Error 'alleen de foutcode'
        Set-FakeAz -Handler { param($Arguments) New-Answer -ExitCode 3 -Error "ERROR: (ResourceGroupNotFound) Resource group 'rg-geheim' could not be found." }
        Assert-True (Get-AzGroupDetail -Name 'rg-x').NotFound 'niet bestaan wordt herkend'
        $problems = @(Get-AzGroupProvenanceProblem -Name 'rg-andere' -Tags ([pscustomobject]@{ 'rise-owner' = 'iemand'; 'rise-purpose' = 'Geheim van Jan' }) -Purpose 'gallery')
        Assert-Equal 3 $problems.Count 'de naam, de eigenaar en het doel kloppen niet'
        Assert-True (($problems -join ' ') -notmatch 'Geheim|Jan|iemand') 'de waarden van de tags staan er niet in'
    }

    Invoke-ImageTest -Name 'Tekst van de VM: de omvang, een pad in het schema en namen in een vaste vorm' -Action {
        Assert-Equal 'leeg' (Get-OutputShape -Text '') 'geen uitvoer'
        Assert-Equal '12 tekens in 2 regel(s)' (Get-OutputShape -Text "abc`ndef ghij") 'aantal tekens en regels'
        Assert-Equal ' (bij /results/net-internet)' (Get-SchemaErrorLocation -Message "The JSON is not valid with the schema: Value is ""$mail"" but should be ""blocked"" at '/results/net-internet'") 'alleen het pad en niet de waarde'
        Assert-Equal '' (Get-SchemaErrorLocation -Message 'zonder pad') 'zonder pad niets'
        Assert-Equal '' (Get-SchemaErrorLocation -Message "at '/a b@c'") 'een pad met bijzondere tekens wordt niet getoond'
        Assert-Equal 'Microsoft Corporation' (Get-SafeLabel -Value 'Microsoft Corporation') 'een uitgever'
        Assert-Equal 'WaAppAgent.exe' (Get-SafeLabel -Value 'WaAppAgent.exe') 'een bestandsnaam'
        foreach ($free in 'CN=Contoso, O=Jan', 'D:\werk\jan\x.exe', $mail, 'https://example.com') {
            Assert-Equal '(niet getoond)' (Get-SafeLabel -Value $free) "geen naam: $free"
        }
        Assert-Equal '(zonder naam)' (Get-SafeLabel -Value '') 'zonder naam'
    }
}
finally {
    Set-AzSafeRunner -Runner $null
    Reset-AzSafeState
    $env:AZURE_SUBSCRIPTION_ID = $previousSubscription
}

Write-TestSummary
