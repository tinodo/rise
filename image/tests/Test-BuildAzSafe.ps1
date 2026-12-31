Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\Invoke-AzSafe.ps1')

$subscription = '00000000-0000-0000-0000-000000000101'
# De ID's die de test wil afschermen, worden opgebouwd. Zo staat er geen echt lijkend ID in de repository.
$requestId = ('11111111', '2222', '3333', '4444', '555555555555') -join '-'
$objectId = ('AAAAAAAA', 'BBBB', 'CCCC', 'DDDD', 'EEEEEEEEEEEE') -join '-'
$bareId = '0123456789abcdef' + '0123456789ABCDEF'
# Een e-mailadres wordt opgebouwd: de publicatiecontrole weigert elk adres dat in een bestand staat.
$mail = 'jan.jansen' + '@' + 'example.com'
$oddName = 'geheim' + '@' + 'example.nl'

# De test gebruikt een nepuitvoerder. Geen enkele test roept az aan.
function Set-FakeRunner {
    param([Parameter(Mandatory)] [scriptblock] $Handler)

    $script:Calls = [System.Collections.Generic.List[object]]::new()
    $script:Handler = $Handler
    Set-AzSafeRunner -Runner {
        param($Arguments)
        $script:Calls.Add(@($Arguments))
        & $script:Handler $Arguments
    }
}

function New-FakeAnswer {
    param([int] $ExitCode = 0, [string[]] $StdOut = @(), [string[]] $StdErr = @())
    return [pscustomobject]@{ ExitCode = $ExitCode; StdOut = $StdOut; StdErr = $StdErr }
}

function Invoke-Captured {
    param([scriptblock] $Action)

    $result = [ordered]@{ Output = ''; Error = ''; Value = $null }
    $lines = [System.Collections.Generic.List[string]]::new()
    try {
        & $Action *>&1 | ForEach-Object { $lines.Add($_.ToString()) }
    }
    catch {
        $result.Error = $_.Exception.Message
    }
    $result.Output = ($lines -join "`n")
    return [pscustomobject]$result
}

Invoke-ImageTest -Name 'Afscherming: elke GUID wordt <id>, ook in een pad, in hoofdletters en zonder streepjes' -Action {
    $text = "Request $requestId failed. Correlation: $objectId. Scope /subscriptions/$subscription/resourceGroups/rg-x. Raw $bareId end. Zero 00000000-0000-0000-0000-000000000000."
    $safe = ConvertTo-SafeText -Text $text
    Assert-True ($safe -notmatch '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}') 'geen GUID meer'
    Assert-True ($safe -notmatch '0123456789abcdef') 'ook een ID zonder streepjes is weg'
    Assert-True ($safe.Contains('/subscriptions/<id>/resourceGroups/rg-x')) 'het subscription-ID in een pad wordt <id>'
    Assert-Equal 5 ([regex]::Matches($safe, '<id>').Count) 'vijf vervangingen'
    Assert-Equal '' (ConvertTo-SafeText -Text $null) 'null geeft een lege tekst'
    Assert-Equal 'rg-rise-aibnet en vnet-rise-aib' (ConvertTo-SafeText -Text 'rg-rise-aibnet en vnet-rise-aib') 'namen blijven staan'
}

Invoke-ImageTest -Name 'Aanroep: --subscription en --only-show-errors staan er altijd bij' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('true') }
    $answer = Invoke-AzSafe -Arguments @('group', 'exists', '--name', 'rg-rise-test') -SubscriptionId $subscription -Quiet
    Assert-True $answer.Success 'gelukt'
    Assert-Equal 1 $script:Calls.Count 'een aanroep'
    $call = @($script:Calls[0])
    Assert-Equal 1 @($call | Where-Object { $_ -eq '--subscription' }).Count 'precies een --subscription'
    Assert-Equal $subscription $call[([array]::IndexOf($call, '--subscription')) + 1] 'het subscription-ID volgt'
    Assert-True ($call -contains '--only-show-errors') 'alleen fouten tonen'
    Assert-Equal 'group' $call[0] 'de opdracht blijft vooraan'
}

Invoke-ImageTest -Name 'Aanroep: het subscription komt uit AZURE_SUBSCRIPTION_ID en moet een GUID zijn' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer }
    $previous = $env:AZURE_SUBSCRIPTION_ID
    try {
        $env:AZURE_SUBSCRIPTION_ID = $subscription.ToUpperInvariant()
        [void] (Invoke-AzSafe -Arguments @('group', 'list') -Quiet)
        Assert-True ($script:Calls[0] -contains $subscription.ToUpperInvariant()) 'omgevingsvariabele gebruikt'
        $env:AZURE_SUBSCRIPTION_ID = ''
        Assert-Throws { Invoke-AzSafe -Arguments @('group', 'list') -Quiet } 'AZURE_SUBSCRIPTION_ID' 'zonder subscription geen aanroep'
        $env:AZURE_SUBSCRIPTION_ID = 'mijn-abonnement'
        Assert-Throws { Invoke-AzSafe -Arguments @('group', 'list') -Quiet } 'AZURE_SUBSCRIPTION_ID' 'een naam is geen GUID'
    }
    finally {
        $env:AZURE_SUBSCRIPTION_ID = $previous
    }
}

Invoke-ImageTest -Name 'Aanroep: aanmelden, het standaard-subscription en andere opdrachten worden geweigerd' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer }
    foreach ($words in @(
            @('login'), @('logout'), @('account', 'set', '--subscription', 'x'), @('account', 'show'),
            @('role', 'assignment', 'create'), @('role', 'definition', 'create'), @('group', 'lock', 'create'), @('group', 'lock', 'delete'),
            @('provider', 'register', '--namespace', 'Microsoft.Compute'), @('provider', 'unregister', '--namespace', 'Microsoft.Compute'),
            @('vm', 'create'), @('keyvault', 'secret', 'show'),
            @('group', 'list', '--subscription', 'ander'), @('--version'))) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    Assert-Equal 0 $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
    foreach ($words in @(
            @('group', 'create', '--name', 'x'), @('group', 'delete', '--name', 'x', '--yes'), @('group', 'exists', '--name', 'x'),
            @('deployment', 'group', 'create', '--name', 'x'), @('image', 'builder', 'run', '--name', 'x'),
            @('image', 'builder', 'delete', '--name', 'x'), @('sig', 'image-version', 'update', '--gallery-name', 'x'),
            @('sig', 'image-version', 'list'), @('resource', 'list'),
            @('provider', 'show', '--namespace', 'Microsoft.Compute'), @('monitor', 'activity-log', 'list', '--resource-group', 'x'))) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal 11 $script:Calls.Count 'de toegestane opdrachten gaan door; de provider wordt alleen gelezen en nooit geregistreerd'
}

Invoke-ImageTest -Name 'Sloten: alleen lezen mag; een slot maken, wijzigen of verwijderen blijft geweigerd' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('[]') }
    foreach ($words in @(
            @('lock', 'create', '--name', 'x', '--lock-type', 'CanNotDelete', '--resource-group', 'rg-x'),
            @('lock', 'delete', '--name', 'x', '--resource-group', 'rg-x'),
            @('lock', 'update', '--name', 'x', '--lock-type', 'ReadOnly'),
            @('lock', 'show', '--name', 'x'),
            @('lock', '--name', 'list', 'create'),
            @('lock', '--resource-group', 'list', 'delete'),
            @('group', 'lock', 'create', '--name', 'x'),
            @('vm', '--name', 'list', 'create'),
            @('vm', 'create', '--name', 'x'),
            @('vm', 'extension', 'set', '--name', 'x'),
            @('vm', 'stop', '--name', 'x'),
            @('role', 'assignment', 'create'))) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    Assert-Equal 0 $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
    foreach ($words in @(
            @('lock', 'list', '--resource-group', 'rg-rise-gallery-primary', '--query', '[].{name:name,level:level}', '--output', 'json'),
            @('vm', 'get-instance-view', '--resource-group', 'rg-x', '--name', 'vm-x'),
            @('vm', 'restart', '--resource-group', 'rg-x', '--name', 'vm-x'),
            @('vm', 'delete', '--resource-group', 'rg-x', '--name', 'vm-x', '--yes'),
            @('vm', 'list', '--resource-group', 'rg-x'),
            @('vm', 'run-command', 'invoke', '--resource-group', 'rg-x', '--name', 'vm-x', '--command-id', 'RunPowerShellScript', '--scripts', '@bestand.ps1'))) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal 6 $script:Calls.Count 'de leesopdracht voor sloten en de opdrachten voor de test-VM gaan door'
}

Invoke-ImageTest -Name 'Geheimen: een wachtwoord dat de pipeline zelf maakt, komt nergens in het log of in een foutmelding' -Action {
    Reset-AzSafeState
    $secret = 'Qx7-Voorbeeld_geheim.42Zz'
    $special = 'ab&c"d\e f+g'
    Assert-Throws { Register-AzSafeSecret -Value 'kort' } 'te kort' 'een kort geheim is niet veilig weg te lakken'
    Register-AzSafeSecret -Value $secret
    Register-AzSafeSecret -Value $special
    Register-AzSafeSecret -Value $secret
    $text = "wachtwoord $secret, json $(ConvertTo-Json -InputObject $special -Compress), url $([Uri]::EscapeDataString($special)) en $special, ID $requestId."
    $safe = ConvertTo-SafeText -Text $text
    Assert-True (-not $safe.Contains($secret)) 'het wachtwoord is weg'
    Assert-True (-not $safe.Contains($special)) 'ook een wachtwoord met bijzondere tekens is weg'
    Assert-True (-not $safe.Contains([Uri]::EscapeDataString($special))) 'ook de URL-vorm is weg'
    Assert-True (-not $safe.Contains('d\\e')) 'ook de JSON-vorm is weg'
    Assert-True ($safe.Contains('<geheim>') -and $safe.Contains('<id>')) 'geheim en ID krijgen een eigen vervanging'
    Assert-Equal 4 ([regex]::Matches($safe, '<geheim>')).Count 'vier vervangingen (het geheim is maar een keer geregistreerd)'

    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 1 -StdErr @("ERROR: (InvalidParameter) adminPassword $secret is niet toegestaan. RequestId: $requestId") }
    $captured = Invoke-Captured -Action { Invoke-AzSafe -Arguments @('deployment', 'group', 'create', '--name', 'x') -SubscriptionId $subscription -Description 'uitrol x' }
    Assert-True ($captured.Error -notmatch [regex]::Escape($secret)) 'de foutmelding bevat het wachtwoord niet'
    Assert-True ($captured.Output -notmatch [regex]::Escape($secret)) 'het log bevat het wachtwoord niet'
    Assert-True ($captured.Output.Contains('InvalidParameter')) 'het log toont de foutcode en niet de tekst van Azure'
    Assert-True ($captured.Output -notmatch 'adminPassword') 'ook de rest van de tekst van Azure blijft uit het log'
    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -AllowFailure -Quiet
    Assert-True ($answer.SafeError -notmatch [regex]::Escape($secret)) 'ook de afgeschermde tekst van het antwoord'

    Clear-AzSafeSecret
    Assert-True ((ConvertTo-SafeText -Text $secret).Contains($secret)) 'na wissen geldt de lijst niet meer'
    Reset-AzSafeState
}

Invoke-ImageTest -Name 'Uitrollen: alleen create, show en validate in een resource group; verwijderen, annuleren en andere niveaus blijven geweigerd' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('{}') }
    foreach ($words in @(
            @('deployment', 'group', 'delete', '--name', 'rise-template-1', '--resource-group', 'rg-x'),
            @('deployment', 'group', 'cancel', '--name', 'rise-template-1', '--resource-group', 'rg-x'),
            @('deployment', 'group', 'cancel', '--name', 'een-uitrol-van-een-ander', '--resource-group', 'rg-van-een-ander'),
            @('deployment', 'group', 'wait', '--name', 'x', '--resource-group', 'rg-x', '--deleted'),
            @('deployment', 'group', 'what-if', '--name', 'x', '--resource-group', 'rg-x'),
            @('deployment', 'group', 'export', '--name', 'x', '--resource-group', 'rg-x'),
            @('deployment', 'group', 'list', '--resource-group', 'rg-x'),
            @('deployment', 'sub', 'create', '--name', 'x', '--location', 'westeurope'),
            @('deployment', 'sub', 'validate', '--name', 'x', '--location', 'westeurope'),
            @('deployment', 'sub', 'delete', '--name', 'x'),
            @('deployment', 'mg', 'validate', '--management-group-id', 'x'),
            @('deployment', 'tenant', 'create', '--name', 'x', '--location', 'westeurope'),
            @('deployment', 'tenant', 'validate', '--name', 'x', '--location', 'westeurope'),
            @('deployment', 'operation', 'group', 'list', '--name', 'x', '--resource-group', 'rg-x'),
            @('deployment', '--name', 'validate', 'group', 'delete'),
            @('deployment', 'group', '--name', 'validate', 'delete'),
            @('group', 'deployment', 'delete', '--name', 'x', '--resource-group', 'rg-x'),
            @('group', 'deployment', 'validate', '--resource-group', 'rg-x'))) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    Assert-Equal 0 $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
    foreach ($words in @(
            @('deployment', 'group', 'create', '--name', 'x', '--resource-group', 'rg-x', '--template-file', 'x.json', '--parameters', '@x.parameters.json', '--output', 'none'),
            @('deployment', 'group', 'show', '--name', 'x', '--resource-group', 'rg-x'),
            @('deployment', 'group', 'validate', '--name', 'x', '--resource-group', 'rg-x', '--template-file', 'x.json', '--parameters', '@x.parameters.json', '--output', 'none'))) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal 3 $script:Calls.Count 'create, show en validate gaan door'
    $validate = @($script:Calls[2])
    Assert-Equal 1 @($validate | Where-Object { $_ -eq '--subscription' }).Count 'ook validate krijgt precies een --subscription'
    Assert-Equal $subscription $validate[([array]::IndexOf($validate, '--subscription')) + 1] 'het subscription-ID van de omgeving'
}

Invoke-ImageTest -Name 'Controle: zolang de controle draait, weigert de helper elke opdracht die iets maakt, wijzigt, verwijdert of uitvoert' -Action {
    Reset-AzSafeState
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('[]') }
    $reading = @(
        @('group', 'exists', '--name', 'rg-x'),
        @('group', 'list', '--query', '[].name', '--output', 'json'),
        @('group', 'show', '--name', 'rg-x'),
        @('provider', 'show', '--namespace', 'Microsoft.Compute'),
        @('lock', 'list', '--resource-group', 'rg-x'),
        @('deployment', 'group', 'validate', '--name', 'x', '--resource-group', 'rg-x', '--template-file', 'x.json', '--parameters', '@x.parameters.json', '--output', 'none'),
        @('deployment', 'group', 'show', '--name', 'x', '--resource-group', 'rg-x'),
        @('image', 'builder', 'show', '--name', 'it-rise', '--resource-group', 'rg-x'),
        @('image', 'builder', 'list', '--resource-group', 'rg-x'),
        @('sig', 'image-version', 'list', '--resource-group', 'rg-x', '--gallery-name', 'g'),
        @('resource', 'list', '--resource-group', 'rg-x'),
        @('monitor', 'activity-log', 'list', '--resource-group', 'rg-x'),
        @('vm', 'list', '--resource-group', 'rg-x'),
        @('vm', 'get-instance-view', '--resource-group', 'rg-x', '--name', 'vm-x'))
    $changing = @(
        @('group', 'create', '--name', 'rg-x', '--location', 'westeurope'),
        @('group', 'delete', '--name', 'rg-x', '--yes'),
        @('group', 'wait', '--name', 'rg-x', '--deleted'),
        @('deployment', 'group', 'create', '--name', 'x', '--resource-group', 'rg-x', '--template-file', 'x.json'),
        @('image', 'builder', 'run', '--name', 'it-rise', '--resource-group', 'rg-x'),
        @('image', 'builder', 'cancel', '--name', 'it-rise', '--resource-group', 'rg-x'),
        @('image', 'builder', 'delete', '--name', 'it-rise', '--resource-group', 'rg-x'),
        @('sig', 'image-version', 'update', '--resource-group', 'rg-x', '--gallery-name', 'g'),
        @('vm', 'restart', '--resource-group', 'rg-x', '--name', 'vm-x'),
        @('vm', 'delete', '--resource-group', 'rg-x', '--name', 'vm-x', '--yes'),
        @('vm', 'run-command', 'invoke', '--resource-group', 'rg-x', '--name', 'vm-x', '--command-id', 'RunPowerShellScript'),
        @('lock', 'create', '--name', 'x', '--lock-type', 'CanNotDelete'),
        @('--name', 'group', 'exists', 'create'))

    foreach ($words in $reading) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal $reading.Count $script:Calls.Count 'zonder de beperking gaat elke leesopdracht door'

    Enable-AzSafeCheckOnly
    try {
        $before = $script:Calls.Count
        foreach ($words in $reading) {
            [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
        }
        Assert-Equal ($before + $reading.Count) $script:Calls.Count 'tijdens de controle gaat elke leesopdracht en elke validatie door'

        $before = $script:Calls.Count
        foreach ($words in $changing) {
            $message = ''
            try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $message = $_.Exception.Message }
            Assert-True ($message -match 'leest en valideert alleen|staat niet op de lijst|begint met een opdracht') "geweigerd tijdens de controle: $($words -join ' ')"
        }
        Assert-Equal $before $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
        $message = ''
        try { [void] (Invoke-AzSafe -Arguments @('group', 'create', '--name', 'rg-x', '--location', 'westeurope') -SubscriptionId $subscription -Quiet) } catch { $message = $_.Exception.Message }
        Assert-True ($message -match 'De controle leest en valideert alleen') 'de melding legt uit waarom'
    }
    finally {
        Disable-AzSafeCheckOnly
    }

    $before = $script:Calls.Count
    foreach ($words in $changing | Where-Object { $_[0] -in 'group', 'deployment', 'image', 'sig', 'vm' }) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal ($before + 11) $script:Calls.Count 'na de controle werkt alles weer, de beperking blijft niet hangen'

    Enable-AzSafeCheckOnly
    Reset-AzSafeState
    $message = ''
    try { [void] (Invoke-AzSafe -Arguments $changing[0] -SubscriptionId $subscription -Quiet) } catch { $message = $_.Exception.Message }
    Assert-Equal '' $message 'Reset-AzSafeState zet de beperking uit'
}

Invoke-ImageTest -Name 'Vaste bouwgroep: van de netwerk- en schijfopdrachten mogen alleen de verwijderingen, en niet tijdens de controle' -Action {
    Reset-AzSafeState
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('') }
    $deletes = @(
        @('disk', 'delete', '--yes', '--resource-group', 'rg-x', '--name', 'd'),
        @('network', 'nic', 'delete', '--resource-group', 'rg-x', '--name', 'n'),
        @('network', 'vnet', 'delete', '--resource-group', 'rg-x', '--name', 'v'),
        @('network', 'nat', 'gateway', 'delete', '--resource-group', 'rg-x', '--name', 'g'),
        @('network', 'public-ip', 'delete', '--resource-group', 'rg-x', '--name', 'p'),
        @('network', 'nsg', 'delete', '--resource-group', 'rg-x', '--name', 's'))
    foreach ($words in $deletes) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
        Assert-True (-not (Test-AzSafeCommand -Arguments $words -CheckOnly)) "niet tijdens de controle: $($words -join ' ')"
    }
    Assert-Equal $deletes.Count $script:Calls.Count 'de verwijderingen gaan door'
    foreach ($words in @(
            @('disk', 'create', '--resource-group', 'rg-x'),
            @('disk', 'update', '--resource-group', 'rg-x'),
            @('network', 'vnet', 'create', '--resource-group', 'rg-x'),
            @('network', 'nsg', 'rule', 'create', '--resource-group', 'rg-x'),
            @('network', 'nat', 'gateway', 'create', '--resource-group', 'rg-x'),
            @('network', 'nat', 'gateway', 'update', '--resource-group', 'rg-x'),
            @('network', 'public-ip', 'create', '--resource-group', 'rg-x'),
            @('network', 'private-endpoint', 'delete', '--resource-group', 'rg-x'),
            @('resource', 'delete', '--ids', 'x'))) {
        Assert-Throws { Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet } 'staat niet op de lijst' "geweigerd: $($words -join ' ')"
    }
    Assert-Equal $deletes.Count $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
}

Invoke-ImageTest -Name 'Uitvoer: bij succes staat de ruwe uitvoer niet in het log en wel in het antwoord' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @("{""id"": ""/subscriptions/$subscription/x"", ""name"": ""$requestId""}") }
    $captured = Invoke-Captured -Action { Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription }
    Assert-Equal '' $captured.Error 'geen fout'
    Assert-True ($captured.Output -notmatch [regex]::Escape($subscription)) 'het subscription-ID staat niet in het log'
    Assert-True ($captured.Output -notmatch [regex]::Escape($requestId)) 'de ruwe uitvoer staat niet in het log'
    Assert-True ($captured.Output -match 'az: ') 'alleen een korte regel over de aanroep'
    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -Quiet
    Assert-True ($answer.Raw.Contains($requestId)) 'de ruwe uitvoer is wel beschikbaar voor de logica, in het geheugen'
    Assert-Throws { Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -ShowOutput } 'ShowOutput' 'de ruwe uitvoer is op geen enkele manier naar het log te sturen'
}

Invoke-ImageTest -Name 'Fouten: het log toont de foutcode en de rolactie, niet de tekst van Azure, en de aanroep mislukt zonder ID''s' -Action {
    $message = "ERROR: (AuthorizationFailed) The client '$objectId' with object id '$objectId' does not have authorization to perform action 'Microsoft.Network/virtualNetworks/subnets/join/action' over scope '/subscriptions/$subscription/resourceGroups/rg-rise-aibnet' or the scope is invalid. RequestId: $requestId"
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 1 -StdErr @($message) }
    Reset-AzSafeState
    $captured = Invoke-Captured -Action { Invoke-AzSafe -Arguments @('deployment', 'group', 'create', '--name', 'x') -SubscriptionId $subscription -Description 'uitrol x' }
    Assert-True ($captured.Error -match 'mislukt') 'de aanroep mislukt'
    Assert-True ($captured.Error -notmatch [regex]::Escape($requestId)) 'de foutmelding bevat geen ID'
    Assert-True ($captured.Output -notmatch [regex]::Escape($requestId)) 'het log bevat geen request-ID'
    Assert-True ($captured.Output -notmatch [regex]::Escape($subscription)) 'het log bevat geen subscription-ID'
    Assert-True ($captured.Output.Contains('AuthorizationFailed')) 'de foutcode staat in het log'
    Assert-True ($captured.Output.Contains('Microsoft.Network/virtualNetworks/subnets/join/action')) 'de rolactie staat in het log'
    Assert-True ($captured.Output -notmatch 'does not have authorization|the scope is invalid|rg-rise-aibnet') 'de tekst van Azure staat er niet in'
    Assert-True ($captured.Error -notmatch 'does not have authorization|rg-rise-aibnet') 'ook de foutmelding bevat de tekst van Azure niet'
    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -AllowFailure -Quiet
    Assert-True (-not $answer.Success) 'met -AllowFailure geeft de helper het mislukte antwoord terug'
    Assert-True $answer.AuthorizationFailure 'weigering herkend'
    Assert-True ($answer.SafeError -notmatch [regex]::Escape($objectId)) 'de afgeschermde tekst bevat geen ID'
    $actions = @(Get-AzSafeRoleAction)
    Assert-Equal 1 $actions.Count 'een rolactie onthouden'
    Assert-Equal 'Microsoft.Network/virtualNetworks/subnets/join/action' $actions[0] 'de actie die ontbrak'
}

Invoke-ImageTest -Name 'Fouten: niet gevonden wordt herkend en een gewone fout niet als weigering' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 3 -StdErr @("ERROR: (ResourceGroupNotFound) Resource group 'x' could not be found.") }
    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -AllowFailure -Quiet
    Assert-True $answer.NotFound 'niet gevonden'
    Assert-True (-not $answer.AuthorizationFailure) 'geen weigering'
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 1 -StdErr @('ERROR: BadRequest something else') }
    $other = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -AllowFailure -Quiet
    Assert-True (-not $other.NotFound -and -not $other.AuthorizationFailure) 'een gewone fout is geen van beide'
}

Invoke-ImageTest -Name 'Foutmelding: alleen codes van de lijst, rolacties en vaste eigenschappen; nooit de tekst van Azure' -Action {
    $policyId = '/providers/Microsoft.Management/managementGroups/mg-interne-naam/providers/Microsoft.Authorization/policyAssignments/abc'
    $text = @(
        "ERROR: (RequestDisallowedByPolicy) Resource 'vm-geheim-1' was disallowed by policy 'Contoso allowed locations'. Policy identifiers: '[{""policyAssignment"":{""name"":""Beleid van het team"",""id"":""$policyId""}}]'.",
        'Code: RequestDisallowedByPolicy',
        "Message: Mail $mail voor hulp; tenant 'Contoso Tenant Naam'; RequestId: $requestId",
        '{"code": "InvalidTemplateDeployment", "message": "Iets over een geheime-resource-naam", "details": [{"code": "VerzonnenCode123"}, {"code": "AnotherMadeUpCode"}]}'
    ) -join "`n"
    $hidden = @('vm-geheim-1', 'Contoso', 'Beleid van het team', 'mg-interne-naam', 'jan.jansen', 'example.com', 'geheime-resource-naam', 'VerzonnenCode123', 'AnotherMadeUpCode', 'Policy identifiers', $requestId)
    $info = Get-AzSafeErrorInfo -Text $text
    Assert-Equal 'RequestDisallowedByPolicy,InvalidTemplateDeployment' (@($info.Codes) -join ',') 'alleen de codes van de lijst, zonder dubbelen'
    Assert-Equal 2 $info.Unlisted 'de andere codes worden geteld'
    Assert-True ($info.Summary.Contains('foutcode(s): RequestDisallowedByPolicy, InvalidTemplateDeployment')) 'de samenvatting noemt de codes'
    Assert-True ($info.Summary.Contains('2 andere foutcode(s) niet getoond')) 'de samenvatting telt de andere codes'
    foreach ($word in $hidden) {
        Assert-True (-not $info.Summary.Contains($word)) "de samenvatting bevat '$word' niet"
    }

    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 1 -StdErr @($text) }
    $captured = Invoke-Captured -Action { Invoke-AzSafe -Arguments @('deployment', 'group', 'create', '--name', 'x') -SubscriptionId $subscription -Description 'uitrol x' }
    $answer = Invoke-AzSafe -Arguments @('group', 'show', '--name', 'x') -SubscriptionId $subscription -AllowFailure -Quiet
    foreach ($word in $hidden) {
        Assert-True ($captured.Output -notmatch [regex]::Escape($word)) "het log bevat '$word' niet"
        Assert-True ($captured.Error -notmatch [regex]::Escape($word)) "de foutmelding bevat '$word' niet"
        Assert-True ($answer.SafeError -notmatch [regex]::Escape($word)) "SafeError bevat '$word' niet"
    }
    Assert-True ($captured.Output.Contains('RequestDisallowedByPolicy')) 'het log toont de code'
    Assert-True ($captured.Error.Contains('InvalidTemplateDeployment')) 'de foutmelding toont de code'
    Assert-Equal $answer.SafeError $answer.ErrorInfo.Summary 'SafeError is de samenvatting'
}

Invoke-ImageTest -Name 'Foutmelding: zonder code van de lijst blijft alleen een vaste zin over' -Action {
    $info = Get-AzSafeErrorInfo -Text "ERROR: Er ging iets mis met de resource 'geheime-naam' in tenant Contoso. Mail $mail."
    Assert-Equal 0 @($info.Codes).Count 'geen codes'
    Assert-True (-not $info.Recognized) 'niets herkend'
    Assert-True ($info.Summary -match '^geen foutcode uit de toegestane lijst') 'een vaste zin'
    Assert-True ($info.Summary -notmatch 'geheime-naam|Contoso|jan@') 'niets uit de tekst'
    Assert-Equal '' (Get-AzSafeErrorInfo -Text '').Summary 'zonder tekst geen samenvatting'
    Assert-Equal '' (Get-AzSafeErrorInfo -Text $null).Summary 'ook niet bij null'
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('[]') -StdErr @('WARNING: iets over Contoso') }
    Assert-Equal '' (Invoke-AzSafe -Arguments @('group', 'list') -SubscriptionId $subscription -Quiet).SafeError 'bij succes is er geen foutmelding, ook niet bij tekst op de foutuitvoer'
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -ExitCode 1 }
    $captured = Invoke-Captured -Action { Invoke-AzSafe -Arguments @('group', 'list') -SubscriptionId $subscription -AllowFailure -Description 'groepen' }
    Assert-True ($captured.Output -match 'exitcode 1, zonder melding') 'een mislukking zonder tekst wordt als zodanig gemeld'
}

Invoke-ImageTest -Name 'Foutmelding: Entra-foutnummers en eigenschappen van het sjabloon in een vaste vorm, de rest niet' -Action {
    $entra = Get-AzSafeErrorInfo -Text "AADSTS700016: Application with identifier 'x' was not found in the directory 'Contoso Directory'. Trace ID: $requestId"
    Assert-Equal 'AADSTS700016' (@($entra.Codes) -join ',') 'het nummer van Entra ID'
    Assert-True ($entra.Summary -notmatch 'Contoso|Application with|Trace') 'de tekst van Entra ID niet'

    $template = Get-AzSafeErrorInfo -Text "ERROR: (InvalidTemplate) Could not find member 'foutieveEigenschap' on object of type 'ImageTemplateProperties'. Path 'properties.customize[1].foutieveEigenschap', line 1, position 52. The template resource 'x' at line '35' and column '9' is not valid."
    Assert-True ($template.Summary.Contains("onbekende eigenschap 'foutieveEigenschap' op type 'ImageTemplateProperties'")) 'de eigenschap en het type'
    Assert-True ($template.Summary.Contains("pad 'properties.customize[1].foutieveEigenschap', regel 1, positie 52")) 'het pad'
    Assert-True ($template.Summary.Contains('regel 35, kolom 9')) 'de regel en de kolom'

    $hostile = Get-AzSafeErrorInfo -Text "Could not find member '$mail' on object of type 'Een type met spaties'. Path 'a b@c', line 1, position 2. language expression property 'x y' doesn't exist"
    Assert-Equal 0 @($hostile.Facts).Count 'een naam met bijzondere tekens is geen eigenschap en wordt niet getoond'
    Assert-True ($hostile.Summary -notmatch 'jan@|spaties|a b') 'niets uit zo''n tekst'

    $http = Get-AzSafeErrorInfo -Text '403 Client Error: Forbidden for url: https://management.azure.com/subscriptions/x'
    Assert-True ($http.Summary.Contains('HTTP-status 403')) 'de HTTP-status'
    Assert-True ($http.Summary -notmatch 'management\.azure\.com|Forbidden for url') 'de URL niet'
}

Invoke-ImageTest -Name 'Foutmelding: soorten fouten die de pipeline zelf herkent' -Action {
    Assert-True (@((Get-AzSafeErrorInfo -Text 'ERROR: HTTPSConnectionPool(host=x): Max retries exceeded with url').Kinds) -contains 'ConnectionError') 'verbindingsfout'
    Assert-True (@((Get-AzSafeErrorInfo -Text 'ERROR: The read operation timed out').Kinds) -contains 'Timeout') 'tijdsoverschrijding'
    Assert-Equal 0 @((Get-AzSafeErrorInfo -Text "Could not find member 'buildTimeoutInMinutes' on object of type 'X'").Kinds).Count 'een eigenschap met Timeout in de naam is geen tijdsoverschrijding'
    Assert-True (@((Get-AzSafeErrorInfo -Text 'ERROR: This command does not support validation').Kinds) -contains 'ValidationNotSupported') 'validatie niet ondersteund'
    Assert-True (@((Get-AzSafeErrorInfo -Text 'ERROR: The command failed with an unexpected error. Here is the traceback:').Kinds) -contains 'CliInternalError') 'fout in az zelf'
}

Invoke-ImageTest -Name 'Melding van een dienst: de codes en de namen van onze eigen stappen, de rest niet' -Action {
    $message = "Failed to execute customizations: step 'install-payload' returned exit code 1. (code: ResourceDeploymentFailure) See tenant Contoso Directory, subscription Mijn Naam, mail $mail. Stap file-post-pack-policy niet verder."
    $summary = Get-AzSafeMessageSummary -Text $message -KnownName @('install-payload', 'post-pack-policy', 'file-post-pack-policy', 'windows-update', 'x')
    Assert-True ($summary.Contains('genoemde stap(pen): install-payload, file-post-pack-policy')) 'de stappen die in de melding voorkomen'
    Assert-True (-not $summary.Contains('windows-update')) 'een stap die niet in de melding staat, wordt niet genoemd'
    Assert-True ($summary -notmatch 'Contoso|Mijn Naam|jan@|Failed to execute') 'de tekst zelf niet'
    Assert-Equal 'install-payload' ((Get-AzSafeMessageSummary -Text 'stap install-payload faalde' -KnownName @('install-payload')) -replace '^genoemde stap\(pen\): ', '') 'zonder code alleen de stap'
    Assert-Equal '' (Get-AzSafeMessageSummary -Text '' -KnownName @('install-payload')) 'zonder melding niets'
    Assert-True ((Get-AzSafeMessageSummary -Text 'stap pre-install-payload faalde' -KnownName @('install-payload')) -notmatch 'genoemde stap') 'een naam in een langer woord telt niet'
    Assert-True ((Get-AzSafeMessageSummary -Text "stap $oddName faalde" -KnownName @($oddName)) -notmatch 'geheim@') 'een naam met bijzondere tekens wordt nooit getoond'
}

Invoke-ImageTest -Name 'Rolacties: alleen uit een weigering, zonder dubbelen' -Action {
    Assert-Equal 0 @(Get-RoleActionsFromText -Text "Succes: Microsoft.Compute/galleries/read").Count 'zonder weigering geen acties'
    $text = "AuthorizationFailed: 'Microsoft.Compute/galleries/images/versions/write' en 'Microsoft.Network/virtualNetworks/read' en nog eens 'Microsoft.Network/virtualNetworks/read'"
    $actions = @(Get-RoleActionsFromText -Text $text)
    Assert-Equal 2 $actions.Count 'twee verschillende acties'
    Assert-True ($actions -contains 'Microsoft.Network/virtualNetworks/read') 'actie gevonden'
}

Invoke-ImageTest -Name 'Bouwmethode vm: Run Command, extensies, vastleggen en de versie in een gallery staan op de lijst, en de teststap leest de seriele log en de leesadressen van boot diagnostics; een VM maken of wijzigen en boot diagnostics aan- of uitzetten blijft geweigerd' -Action {
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('{}') }
    $allowed = @(
        @('vm', 'run-command', 'create', '--resource-group', 'rg-x', '--vm-name', 'vm-x', '--name', 'rise-step-001', '--script', '@x.ps1', '--async-execution', 'true', '--no-wait'),
        @('vm', 'run-command', 'show', '--resource-group', 'rg-x', '--vm-name', 'vm-x', '--name', 'rise-step-001', '--instance-view'),
        @('vm', 'run-command', 'delete', '--resource-group', 'rg-x', '--vm-name', 'vm-x', '--name', 'rise-step-001', '--yes', '--no-wait'),
        @('vm', 'extension', 'list', '--resource-group', 'rg-x', '--vm-name', 'vm-x'),
        @('vm', 'extension', 'delete', '--resource-group', 'rg-x', '--vm-name', 'vm-x', '--name', 'ext'),
        @('vm', 'deallocate', '--resource-group', 'rg-x', '--name', 'vm-x'),
        @('vm', 'generalize', '--resource-group', 'rg-x', '--name', 'vm-x'),
        @('vm', 'image', 'show', '--location', 'westeurope', '--urn', 'a:b:c:latest'),
        @('vm', 'boot-diagnostics', 'get-boot-log', '--resource-group', 'rg-x', '--name', 'vm-x'),
        @('vm', 'boot-diagnostics', 'get-boot-log-uris', '--resource-group', 'rg-x', '--name', 'vm-x', '--expire', '10'),
        @('sig', 'image-version', 'create', '--resource-group', 'rg-x', '--gallery-name', 'g', '--virtual-machine', '/x'))
    foreach ($words in $allowed) {
        [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet)
    }
    Assert-Equal $allowed.Count $script:Calls.Count 'de opdrachten van de bouwmethode vm gaan door'
    $before = $script:Calls.Count
    foreach ($words in @(
            @('vm', 'create', '--name', 'x'), @('vm', 'start', '--name', 'x'), @('vm', 'stop', '--name', 'x'), @('vm', 'capture', '--name', 'x'),
            @('vm', 'update', '--name', 'x'), @('vm', 'redeploy', '--name', 'x'), @('vm', 'reapply', '--name', 'x'),
            @('vm', 'extension', 'set', '--name', 'x'), @('vm', 'extension', 'show', '--name', 'x'), @('vm', 'extension', 'wait', '--name', 'x'),
            @('vm', 'run-command', 'list', '--vm-name', 'x'), @('vm', 'run-command', 'update', '--name', 'x'), @('vm', 'run-command', 'wait', '--name', 'x'),
            @('vm', 'identity', 'assign', '--name', 'x'), @('vm', 'identity', 'remove', '--name', 'x'),
            @('vm', 'image', 'list', '--all'), @('vm', 'image', 'accept-terms', '--urn', 'x'),
            @('vm', 'boot-diagnostics', 'enable', '--name', 'x'), @('vm', 'boot-diagnostics', 'disable', '--name', 'x'), @('vm', 'boot-diagnostics', '--name', 'get-boot-log'),
            @('vm', '--name', 'run-command', 'create'), @('vm', 'run-command', '--name', 'create'),
            @('sig', 'image-version', 'delete', '--gallery-name', 'g'), @('sig', 'image-definition', 'create', '--gallery-name', 'g'), @('sig', 'create', '--gallery-name', 'g'),
            @('disk', 'create', '--name', 'x'), @('snapshot', 'create', '--name', 'x'), @('storage', 'account', 'create', '--name', 'x'),
            @('network', 'public-ip', 'create', '--name', 'x'))) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    Assert-Equal $before $script:Calls.Count 'geweigerde opdrachten bereiken az niet'

    # Mode check leest en valideert alleen: van deze opdrachten mag alleen de leesopdracht voor de Marketplace-image door.
    Enable-AzSafeCheckOnly
    try {
        [void] (Invoke-AzSafe -Arguments @('vm', 'image', 'show', '--location', 'westeurope', '--urn', 'a:b:c:latest') -SubscriptionId $subscription -Quiet)
        foreach ($words in $allowed | Where-Object { $_[1] -ne 'image' }) {
            $thrown = $false
            try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
            Assert-True $thrown "in mode check geweigerd: $($words[0..2] -join ' ')"
        }
    }
    finally {
        Disable-AzSafeCheckOnly
    }
}

Invoke-ImageTest -Name 'Definitie: de features van een image-definitie leest de keten met een az rest-GET op precies die definitie, met het abonnement ingevuld door Invoke-AzSafe; elke andere az rest-aanroep en sig image-definition show (dat startsAtVersion weglaat) is geweigerd, ook in mode check' -Action {
    Reset-AzSafeState
    Set-FakeRunner -Handler { param($a) New-FakeAnswer -StdOut @('{}') }
    $url = 'https://management.azure.com/subscriptions/{subscriptionId}/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam?api-version=2026-03-03'
    $read = @('rest', '--method', 'get', '--url', $url, '--output', 'json')
    [void] (Invoke-AzSafe -Arguments $read -SubscriptionId $subscription -Quiet)
    [void] (Invoke-AzSafe -Arguments @('rest', '--url', $url, '--method', 'get') -SubscriptionId $subscription -Quiet)
    Assert-Equal 2 $script:Calls.Count 'de leesopdracht gaat door, ook zonder --output en in een andere volgorde'
    $call = @($script:Calls[0])
    $sent = [string] $call[([array]::IndexOf($call, '--url')) + 1]
    Assert-True ($sent -ceq "https://management.azure.com/subscriptions/$subscription/resourceGroups/rg-rise-gallery-primary/providers/Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam?api-version=2026-03-03") 'Invoke-AzSafe vult het abonnement in de URL in'
    Assert-Equal 1 @($call | Where-Object { $_ -eq '--subscription' }).Count 'en --subscription staat er ook bij, precies een keer'
    Assert-True ($call -contains '--only-show-errors') 'alleen fouten tonen'
    Assert-Equal $url ([string] @($read)[4]) 'de aanroeper geeft de plaatshouder en geen ID'

    # Een gewone GET op een andere resource, een andere methode, een andere API-versie en elke extra optie zijn geweigerd.
    $refused = @(
        @('rest', '--method', 'put', '--url', $url), @('rest', '--method', 'post', '--url', $url), @('rest', '--method', 'patch', '--url', $url), @('rest', '--method', 'delete', '--url', $url),
        @('rest', '--method', 'GET', '--url', $url), @('rest', '--url', $url), @('rest', '--method', 'get'), @('rest'), @('rest', '--method', 'get', '--url'),
        @('rest', '--method', 'get', '--url', $url, '--body', '{}'), @('rest', '--method', 'get', '--url', $url, '--headers', 'a=b'), @('rest', '--method', 'get', '--url', $url, '--output-file', 'x.json'),
        @('rest', '--method', 'get', '--url', $url, '--resource', 'https://example.test'), @('rest', '--method', 'get', '--url', $url, '--skip-authorization-header'),
        @('rest', '--method', 'get', '--url', $url, '--url', $url), @('rest', '--method', 'get', '--method', 'get', '--url', $url), @('rest', '-m', 'get', '-u', $url), @('rest', '--method', 'get', '--uri', $url),
        @('rest', '--method', 'get', '--url', $url, '--output', 'table'), @('rest', '--method', 'get', '--url', $url, '--query', 'properties'),
        @('rest', '--method', 'get', '--url', ($url -replace '2026-03-03', '2025-01-01')), @('rest', '--method', 'get', '--url', ($url + '&$expand=x')),
        @('rest', '--method', 'get', '--url', ($url + "`n")), @('rest', '--method', 'get', '--url', ($url -replace '\?api', '/versions/1.0.0?api')),
        @('rest', '--method', 'get', '--url', ($url -replace '/images/rise-win11-exam', '')), @('rest', '--method', 'get', '--url', ($url -replace 'Microsoft.Compute/galleries/rise_exam_primary/images/rise-win11-exam', 'Microsoft.Compute/virtualMachines/vm-x')),
        @('rest', '--method', 'get', '--url', ($url -replace 'galleries/rise_exam_primary/images/rise-win11-exam', 'galleries/rise_exam_primary')),
        @('rest', '--method', 'get', '--url', ($url -replace '\{subscriptionId\}', $subscription)), @('rest', '--method', 'get', '--url', ($url -replace 'rg-rise-gallery-primary', '..')),
        @('rest', '--method', 'get', '--url', ($url -replace 'management\.azure\.com', 'example.test')), @('rest', '--method', 'get', '--url', ($url -replace 'https', 'http')),
        @('rest', '--method', 'get', '--url', 'https://management.azure.com/subscriptions/{subscriptionId}/providers/Microsoft.Authorization/roleAssignments?api-version=2026-03-03'),
        @('REST', '--method', 'get', '--url', $url), @('--method', 'get', 'rest', '--url', $url))
    foreach ($words in $refused) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    # De CLI-opdracht die startsAtVersion weglaat en elke andere opdracht voor een definitie: geweigerd.
    foreach ($words in @(
            @('sig', 'image-definition', 'show', '--resource-group', 'rg-x', '--gallery-name', 'g', '--gallery-image-definition', 'd', '--query', 'features', '--output', 'json'),
            @('sig', 'image-definition', 'create', '--gallery-name', 'g'), @('sig', 'image-definition', 'update', '--gallery-name', 'g', '--allow-update-image', 'true'),
            @('sig', 'image-definition', 'delete', '--gallery-name', 'g'), @('sig', 'image-definition', 'list', '--gallery-name', 'g'),
            @('sig', '--name', 'image-definition', 'show'), @('resource', 'show', '--ids', '/x'))) {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $words -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown "geweigerd: $($words -join ' ')"
    }
    Assert-Equal 2 $script:Calls.Count 'geweigerde opdrachten bereiken az niet'
    # De run leest de definitie vlak voor de uitrol, niet in mode check: die aanroep staat daar niet op de lijst.
    Enable-AzSafeCheckOnly
    try {
        $thrown = $false
        try { [void] (Invoke-AzSafe -Arguments $read -SubscriptionId $subscription -Quiet) } catch { $thrown = $true }
        Assert-True $thrown 'in mode check geweigerd'
    }
    finally {
        Disable-AzSafeCheckOnly
    }
    Assert-Equal 2 $script:Calls.Count 'en ook die bereikt az niet'

    # De API-versie van de lezing is die van de definitie in gallery.bicep: lopen ze uit elkaar, dan leest de pipeline een andere vorm dan ze uitrolt.
    $bicep = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'bicep\gallery.bicep') -Raw
    Assert-True ($bicep -match "Microsoft\.Compute/galleries/images@(?<version>\d{4}-\d{2}-\d{2})'") 'gallery.bicep noemt de API-versie van de definitie'
    $bicepVersion = $Matches['version']
    Assert-Equal '2026-03-03' $bicepVersion 'de lezing (Invoke-AzSafe.ps1 en ImageBuild.Azure.ps1) en gallery.bicep gebruiken dezelfde API-versie; pas de lezing aan als gallery.bicep verandert'
}

Invoke-ImageTest -Name 'Geen directe az-aanroep buiten Invoke-AzSafe.ps1 in de scripts van de keten' -Action {
    $buildRoot = Join-Path (Get-ImageRoot) 'build'
    $files = @(Get-ChildItem -LiteralPath $buildRoot -Filter '*.ps1' -File)
    Assert-True ($files.Count -ge 6) 'de scripts van de keten zijn gevonden'
    $pattern = '(^|[;&|(\s])(az|az\.cmd|az\.exe)(\s+(group|deployment|image|sig|login|account|resource|role|provider|monitor|bicep|vm|network|lock|tag)\b|\s+@)'
    foreach ($file in $files) {
        $code = @(Get-Content -LiteralPath $file.FullName | Where-Object { $_ -notmatch '^\s*#' })
        $hits = @($code | Where-Object { $_ -match $pattern })
        if ($file.Name -eq 'Invoke-AzSafe.ps1') {
            Assert-Equal 1 $hits.Count 'Invoke-AzSafe.ps1 roept az op op een plek'
        }
        else {
            Assert-Equal 0 $hits.Count "$($file.Name) roept az niet rechtstreeks aan"
        }
    }
}

Invoke-ImageTest -Name 'De keten maakt geen rollen en geen sloten en registreert geen providers' -Action {
    $files = @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'build') -Filter '*.ps1' -File) +
        @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'bicep') -Filter '*.bicep' -File) +
        @(Get-Item -LiteralPath (Join-Path (Get-RepositoryRoot) '.github\workflows\image-build.yml'))
    Assert-True ($files.Count -ge 11) 'de scripts, de Bicep-bestanden en de workflow zijn gevonden'
    $patterns = @(
        "'role'\s*,\s*'(assignment|definition)'",
        "'lock'\s*,\s*'(?!list')",
        "'provider'\s*,\s*'(un)?register'",
        '\baz\s+(role|lock)\b',
        '\baz\s+provider\s+(un)?register\b',
        'Microsoft\.Authorization/(roleDefinitions|roleAssignments|locks)'
    )
    foreach ($file in $files) {
        $code = @(Get-Content -LiteralPath $file.FullName | Where-Object { $_ -notmatch '^\s*(#|//)' })
        foreach ($pattern in $patterns) {
            $hits = @($code | Where-Object { $_ -match $pattern })
            Assert-Equal 0 $hits.Count "$($file.Name) bevat niets van de vorm $pattern"
        }
    }
}

Invoke-ImageTest -Name 'Tijdslimiet: een az-aanroep die blijft hangen wordt na de limiet gestopt (met zijn kindprocessen) en is mislukt met afsluitcode 124 en het soort fout Timeout; zonder limiet verandert er niets' -Action {
    $shims = Join-Path ([IO.Path]::GetTempPath()) ('rise-fake-az-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $shims | Out-Null
    $savedPath = $env:PATH
    $savedMode = $env:RISE_FAKE_AZ_MODE
    $savedSubscription = $env:AZURE_SUBSCRIPTION_ID
    try {
        $lines = @(
            '@echo off',
            'if "%RISE_FAKE_AZ_MODE%"=="args" goto args',
            'if "%RISE_FAKE_AZ_MODE%"=="sleep" goto sleep',
            'if "%RISE_FAKE_AZ_MODE%"=="fail" goto fail',
            'exit /b 9',
            ':args',
            'echo [%~1] [%~2] [%~3] [%~4]',
            'exit /b 0',
            ':sleep',
            'echo begin',
            'ping -n 60 127.0.0.1 > nul',
            'echo einde',
            'exit /b 0',
            ':fail',
            'echo gedeeltelijke uitvoer',
            'echo foutmelding van de nep-az 1>&2',
            'exit /b 3'
        )
        [IO.File]::WriteAllText((Join-Path $shims 'az.cmd'), (($lines -join "`r`n") + "`r`n"))
        $env:PATH = "$shims;$savedPath"
        $env:AZURE_SUBSCRIPTION_ID = $subscription

        $env:RISE_FAKE_AZ_MODE = 'args'
        $plain = Invoke-AzProcess -Arguments @('vm', 'run-command', 'twee woorden', 'x[0].y') -TimeoutSeconds 60
        Assert-Equal 0 $plain.ExitCode 'een aanroep die slaagt'
        Assert-Equal '[vm] [run-command] [twee woorden] [x[0].y]' (@($plain.StdOut) -join '|') 'de argumenten komen heel aan, ook met een spatie en haken'
        Assert-True ($plain.TimedOut -eq $false) 'niet afgebroken'

        $env:RISE_FAKE_AZ_MODE = 'fail'
        $failed = Invoke-AzProcess -Arguments @('x') -TimeoutSeconds 60
        Assert-Equal 3 $failed.ExitCode 'de afsluitcode van az komt door'
        Assert-Equal 'gedeeltelijke uitvoer' (@($failed.StdOut) -join '|') 'stdout'
        Assert-Equal 'foutmelding van de nep-az' (@($failed.StdErr) -join '|').Trim() 'stderr'

        $env:RISE_FAKE_AZ_MODE = 'sleep'
        $pingsBefore = @(Get-Process -Name ping -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
        $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $slow = Invoke-AzProcess -Arguments @('x') -TimeoutSeconds 3
        $stopwatch.Stop()
        Assert-True ($slow.TimedOut -eq $true -and $slow.ExitCode -eq 124) "na de limiet: afgebroken met afsluitcode 124 ($($slow.ExitCode))"
        Assert-True ($stopwatch.Elapsed.TotalSeconds -lt 30) "de aanroep keerde snel terug ($([int] $stopwatch.Elapsed.TotalSeconds) seconden, de nep-az slaapt 60)"
        Assert-True (@($slow.StdOut) -contains 'begin') 'wat er voor de limiet was uitgevoerd, blijft staan'
        Assert-True ((@($slow.StdErr) -join "`n") -match 'timed out: de pipeline brak de az-opdracht af na 3 seconden') 'met een melding'
        Start-Sleep -Seconds 1
        $leftover = @(Get-Process -Name ping -ErrorAction SilentlyContinue | Where-Object { $pingsBefore -notcontains $_.Id })
        foreach ($process in $leftover) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        Assert-Equal 0 $leftover.Count 'het kindproces van de nep-az is ook gestopt'

        # Via Invoke-AzSafe, zonder nepuitvoerder: het soort fout Timeout, zonder tekst van az, en TimedOut in het antwoord.
        Set-AzSafeRunner -Runner $null
        $answer = Invoke-AzSafe -Arguments @('vm', 'run-command', 'invoke', '--resource-group', 'rg-x', '--name', 'vm-x') -AllowFailure -Quiet -TimeoutSeconds 3
        Assert-True ($answer.Success -eq $false -and $answer.TimedOut -eq $true) 'Invoke-AzSafe meldt de tijdslimiet'
        Assert-True ($answer.SafeError -match 'soort fout: Timeout') "de melding is van het soort Timeout ($($answer.SafeError))"
        Start-Sleep -Seconds 1
        foreach ($process in @(Get-Process -Name ping -ErrorAction SilentlyContinue | Where-Object { $pingsBefore -notcontains $_.Id })) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }

        # Zonder az op het pad: een duidelijke fout in plaats van een uitzondering.
        $empty = Join-Path $shims 'leeg'
        New-Item -ItemType Directory -Force -Path $empty | Out-Null
        $env:PATH = $empty
        $missing = Invoke-AzProcess -Arguments @('x') -TimeoutSeconds 5
        Assert-Equal 127 $missing.ExitCode 'az ontbreekt'
    }
    finally {
        $env:PATH = $savedPath
        $env:RISE_FAKE_AZ_MODE = $savedMode
        $env:AZURE_SUBSCRIPTION_ID = $savedSubscription
        Set-AzSafeRunner -Runner $null
        Remove-Item -LiteralPath $shims -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-TestSummary
