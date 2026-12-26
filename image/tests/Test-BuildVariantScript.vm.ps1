Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# Build-AppControlVariant.ps1 en Control-AppControlVariant.ps1 (de gehandhaafde variant van mode test), zoals de VM ze draait: Windows PowerShell 5.1, met nepbronnen ($RiseVariantProviders) en de
# variabelen uit het voorvoegsel van de pipeline. Het bouwscript draait in FullLanguage (het heeft .NET-typen en de generator nodig) en weigert in Constrained Language Mode; het controlescript draait in elke
# taalmodus en krijgt daarom ook een kindproces in Constrained Language Mode. Er verandert niets aan deze machine: de nepbronnen registreren geen taak en activeren geen beleid, en de echte bronnen worden alleen
# gelezen. De gegevens zijn gemaakt: de GUID's zijn synthetisch en wat een profielmap of een e-mailadres lijkt, wordt hier opgebouwd, zodat geen bestand in de repository zoiets bevat. De kant van de pipeline
# (het pakket, de stappen, de bewaker en de sectie) staat in Test-BuildVariant.ps1.

$runcommand = Join-Path (Get-ImageRoot) 'build\runcommand'
$buildScript = Join-Path $runcommand 'Build-AppControlVariant.ps1'
$controlScript = Join-Path $runcommand 'Control-AppControlVariant.ps1'
$policyFolder = Join-Path (Get-ImageRoot) 'policy\appcontrol'
$windowsPowerShell = Get-Command powershell.exe -ErrorAction SilentlyContinue

$activity1 = '00000000-0000-0000-0000-000000000811'
$activity2 = '00000000-0000-0000-0000-000000000812'
$activity3 = '00000000-0000-0000-0000-000000000813'
$activity4 = '00000000-0000-0000-0000-000000000814'
$providerGuid = '00000000-0000-0000-0000-000000000820'
$stateGuid = '00000000-0000-0000-0000-000000000830'
$volume = '\Device\' + 'HarddiskVolume3'
$mail = 'student' + '@' + 'example.com'
$cipName = '{' + '00000000-0000-0000-0000-000000000801' + '}.cip'
$variantRoot = 'C:\RISE-test\rise-variant'
$cipSha = ('ab' * 32)

function Get-Sha256Hex {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

# ConvertFrom-Json (PowerShell 7) maakt van een tijd als tekst een datum; de toetsen vergelijken de tekst die het script schreef, in UTC en dus ook in een andere tijdzone dan UTC.
function ConvertTo-IsoText {
    param($Value, [string] $Format = 'yyyy-MM-ddTHH:mm:ssZ')
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString($Format, [Globalization.CultureInfo]::InvariantCulture) }
    return [string] $Value
}

# Het pakket zoals New-AppControlVariantPackage het maakt: 'naam|sha256|bytes|base64 van de gzip', gescheiden door ~. Een vermelding mag een eigen Sha of Length hebben (voor de weigeringen).
function New-PackageText {
    param([object[]] $Entries)
    $lines = @()
    foreach ($entry in $Entries) {
        $bytes = [byte[]] $entry.Bytes
        $sha = $(if ($entry.ContainsKey('Sha')) { [string] $entry.Sha } else { Get-Sha256Hex $bytes })
        $length = $(if ($entry.ContainsKey('Length')) { [string] $entry.Length } else { [string] $bytes.Length })
        $memory = New-Object System.IO.MemoryStream
        $gzip = New-Object System.IO.Compression.GZipStream($memory, [System.IO.Compression.CompressionMode]::Compress)
        $gzip.Write($bytes, 0, $bytes.Length)
        $gzip.Dispose()
        $lines += ($entry.Name + '|' + $sha + '|' + $length + '|' + [Convert]::ToBase64String($memory.ToArray()))
    }
    return ($lines -join '~')
}

$moduleBytes = [IO.File]::ReadAllBytes((Join-Path $policyFolder 'RiseAppControlPolicy.psm1'))
$blockBytes = [IO.File]::ReadAllBytes((Join-Path $policyFolder 'block-list.json'))
# Het echte platform-signers.json met elk onderdeel op 'niet vastgesteld': de toestand waarvoor de variant -AllowUnresolvedPlatformSigners heeft (het echte bestand heeft sinds de auditronde alles vastgesteld of gedekt).
$signersDocument = ([Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $policyFolder 'platform-signers.json'))) | ConvertFrom-Json)
foreach ($signersEntry in $signersDocument.entries) { $signersEntry.status = 'niet vastgesteld; test' }
$signersBytes = [Text.Encoding]::UTF8.GetBytes(($signersDocument | ConvertTo-Json -Depth 10))
$blockCount = @(([Text.Encoding]::UTF8.GetString($blockBytes) | ConvertFrom-Json).entries).Count
$signerCount = @(([Text.Encoding]::UTF8.GetString($signersBytes) | ConvertFrom-Json).entries).Count
$defaultEntries = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes }, @{ Name = 'block-list.json'; Bytes = $blockBytes })
$allowEntries = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes }, @{ Name = 'platform-signers.json'; Bytes = $signersBytes })
$bothEntries = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes }, @{ Name = 'block-list.json'; Bytes = $blockBytes }, @{ Name = 'platform-signers.json'; Bytes = $signersBytes })

Import-Module -Name (Join-Path $policyFolder 'RiseAppControlPolicy.psm1') -Force -DisableNameChecking
$denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D').ToLowerInvariant()
$allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D').ToLowerInvariant()
$denyIdText = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B').ToUpperInvariant()
$allowIdText = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B').ToUpperInvariant()

# --- Statische toetsen ---

foreach ($path in $buildScript, $controlScript) {
    $name = Split-Path -Leaf $path
    Invoke-ImageTest -Name "${name}: alleen ASCII, LF, geen regel die met @ of - begint, parst zonder fouten en begint met een toelichting" -Action {
        $bytes = [IO.File]::ReadAllBytes($path)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $path | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
        $tokens = $null
        $errors = $null
        [void] [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        Assert-True ((@(Get-Content -LiteralPath $path | Select-Object -First 2) -join ' ') -match '^# ') "$name begint met een toelichting"
        Assert-True ([IO.File]::ReadAllText($path).Length -lt 36000) "$name blijft ruim onder de 40 KB voor Run Command ($([IO.File]::ReadAllText($path).Length) tekens met commentaar; de tekst die naar de VM gaat, is korter: zie Test-BuildVariant.ps1)"
    }
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1: geen constructie die Constrained Language Mode blokkeert, en alleen de twee wijzigingen die het nodig heeft (CiTool --update-policy en de herstelknop weghalen)' -Action {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($controlScript, [ref] $tokens, [ref] $errors)
    $allowedTypes = @('regex', 'string', 'int', 'int64', 'bool', 'datetime', 'scriptblock', 'switch', 'object[]', 'hashtable')
    $types = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.TypeExpressionAst] -or $node -is [System.Management.Automation.Language.TypeConstraintAst] }, $true) | ForEach-Object { $_.TypeName.Name })
    foreach ($type in @($types | Select-Object -Unique)) {
        Assert-True ($allowedTypes -contains $type.ToLowerInvariant()) "het controlescript gebruikt het type [$type], dat niet in Constrained Language Mode hoort"
    }
    $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Static }, $true) | ForEach-Object { $_.Expression.TypeName.Name.ToLowerInvariant() + '::' + $_.Member.Value })
    foreach ($call in @($calls | Select-Object -Unique)) {
        Assert-True ($call -match '^(regex|string)::') "het controlescript roept alleen statische methoden van [regex] en [string] aan: $call"
    }
    $source = (@(Get-Content -LiteralPath $controlScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    Assert-True ($source -notmatch 'New-Object|Add-Type|\.PSObject|Generic\.List|\[math\]|\[pscustomobject\]|\[array\]|Reverse\(') 'geen New-Object, Add-Type, PSObject, generieke lijsten, [math], [pscustomobject] of [array]'
    Assert-True ($source -notmatch 'Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|New-ItemProperty|Stop-|Restart-|(?<!Un)Register-ScheduledTask|Out-File|Add-Content|Set-Content|New-Item|Copy-Item|(?<!Re)Move-Item|Remove-Item|--remove-policy|wevtutil.{0,40}\ssl\s|shutdown|Start-Process') 'geen schrijfcmdlet, geen herstart en geen CiTool --remove-policy'
    Assert-Equal 1 ([regex]::Matches($source, '& \$exe --update-policy').Count) 'CiTool --update-policy wordt op een plek aangeroepen (de bron CiToolUpdate); elders staat de tekst alleen in een melding'
    Assert-Equal 1 ([regex]::Matches($source, 'Unregister-ScheduledTask').Count) 'Unregister-ScheduledTask komt op een plek voor (de bron RemoveTask)'
    Assert-True ($source -match "(?s)Default\['CiToolUpdate'\] = \{.*?--update-policy \`$Path") 'CiTool krijgt alleen het pad dat het deel activate controleerde'
    Assert-True ($source -match "ConvertTo-Token \(.{0,80}ToString\('yyyy-MM-ddTHH:mm:ss'\)") 'de tijden in de resultaatregel hebben de vorm van ConvertTo-LayersUtc'
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: verandert alleen de map van de variant, de taken van de herstelknop en niets anders; CiTool --update-policy staat alleen in een argument van de taak Recovery, shutdown alleen in de taak Restart en de waarnemer schrijft alleen knob.log' -Action {
    $fullSource = (@(Get-Content -LiteralPath $buildScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
    # De tekst van de waarnemer (een functie die tekst teruggeeft) staat apart: ze draait later op de VM en heeft eigen regels, hieronder.
    $observerFunction = [regex]::Match($fullSource, '(?s)function Get-ObserverScript \{.*?\n\}\n')
    Assert-True $observerFunction.Success 'de functie Get-ObserverScript staat in het script'
    $source = $fullSource.Replace($observerFunction.Value, '')
    Assert-True ($source -notmatch 'Invoke-Expression|\biex\b|Start-Process|Restart-Computer|Stop-Computer|Set-AppLocker|Set-Service|Set-NetFirewall|Set-ItemProperty|New-ItemProperty|Out-File|Add-Content|Set-Content|Copy-Item|(?<!Re)Move-Item|--remove-policy|Unregister-ScheduledTask') 'geen herstart, geen uitvoer van tekst, geen schrijfcmdlet buiten de map van de variant'
    Assert-Equal 1 ([regex]::Matches($source, "'--update-policy `"'").Count) '--update-policy staat op een plek als argument van een actie van de taak (elders alleen in een melding)'
    Assert-True ($source -notmatch '&\s*\$(ciTool|shutdown)\b') 'het script roept CiTool en shutdown nergens zelf aan (alleen --list-policies leest, in de bron CiToolList)'
    Assert-Equal 1 ([regex]::Matches($source, '&\s*\$exe').Count) 'de enige aanroep van CiTool is de bron CiToolList (--list-policies)'
    Assert-True ($source -match "--list-policies -json") 'dat is --list-policies'
    Assert-Equal 2 ([regex]::Matches($source, '&\s*\$wevtutil').Count) 'wevtutil wordt twee keer aangeroepen, alleen in de bron EnableHistory: sl (aanzetten) en gl (teruglezen)'
    Assert-Equal 1 ([regex]::Matches($source, "\`$wevtutil sl '").Count) 'sl staat op een plek'
    Assert-True ($source -match "\`$wevtutil sl 'Microsoft-Windows-TaskScheduler/Operational' /e:true" -and $source -match "\`$wevtutil gl 'Microsoft-Windows-TaskScheduler/Operational'") 'sl en gl gaan alleen over het logboek van Taakplanner'
    Assert-True ($source.Contains("('--update-policy `"' + `$role.RecoveryCip + '`"')")) '--update-policy staat in het argument van een actie van de taak, per beleid met de herstelvariant'
    Assert-Equal 1 ([regex]::Matches($source, "System32\\shutdown\.exe").Count) 'shutdown.exe staat alleen als pad van de actie van de taak voor de herstart'
    Assert-Equal 1 ([regex]::Matches($source, "\`$restartActions = @\(@\{ Exe = \`$shutdown; Args = \('/r /f /t ' \+ \`$restartSeconds \+ ' /c ""RISE herstelknop""'\) \}\)").Count) 'shutdown staat alleen in de actielijst van de taak voor de herstart, met /r /f /t <seconden>: de herstart wacht niet op CiTool'
    Assert-True ($source -notmatch '\$actions \+= @\{ Exe = \$shutdown') 'de taak met CiTool heeft de actie shutdown niet meer: een actie die niet terugkeert, houdt de herstart niet meer tegen'
    Assert-Equal 2 ([regex]::Matches($source, 'Remove-Item').Count) 'Remove-Item komt op twee plekken voor: de submappen en de stukken, allebei onder de map van de variant'
    Assert-True ($source -match 'New-ScheduledTaskAction -Execute \(\[string\] \$item\.Exe\) -Argument \(\[string\] \$item\.Args\)') 'de taken hebben acties met een programma (CiTool per beleid, shutdown, PowerShell voor de waarnemer)'
    Assert-Equal 3 ([regex]::Matches($source, "Get-Data -Name 'RegisterTask'").Count) 'er worden drie taken geregistreerd: Recovery, Restart en de waarnemer'
    Assert-True ($source -match "-UserId 'SYSTEM'" -and $source -match '-StartWhenAvailable') 'de taken draaien als SYSTEM en starten alsnog als de VM op het tijdstip uit stond'

    $observer = $observerFunction.Value
    Assert-Equal 1 ([regex]::Matches($observer, 'Add-Content').Count) 'de waarnemer schrijft op een plek (Write-Knob) en alleen naar $log'
    Assert-True ($observer -match 'Add-Content -LiteralPath \$log ') 'het schrijven gaat alleen naar het logboek van de waarnemer'
    Assert-True ($observer -notmatch '--update-policy|--remove-policy|--refresh|shutdown|Restart-|Stop-|Remove-|Set-|New-Item|Register-|Out-File|Set-Content|Start-Process|Invoke-Expression|\biex\b|New-Object|Add-Type') 'de waarnemer verandert niets: geen CiTool die iets zet, geen herstart, geen schrijfcmdlet behalve het logboek'
    Assert-True ($observer -match '--list-policies -json' -and $observer -match 'Get-Process -Name "CiTool"') 'de waarnemer leest alleen: CiTool --list-policies en of CiTool.exe draait'
}

# --- Het bouwscript ---

# Het register van de nepbronnen van het bouwscript. Active is wat CiTool meldt: de verbodsbasis en de toegestane lijst van het image (auditversies).
function New-BuildRecord {
    param([hashtable] $Init = @{})
    $record = @{
        Calls = @()
        List = ''
        Compile = ''
        Task = ''
        Files = ''
        Inventory = ''
        History = ''
        Registered = $null
        RestartRegistered = $null
        ObserverRegistered = $null
        Tasks = @{}
        RestartTask = ''
        ObserverTask = ''
        Active = @(
            @{ Id = $denyId; Name = 'RISE-AppControl-Deny-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', 'Enabled:Audit Mode') }
            @{ Id = $allowId; Name = 'RISE-AppControl-Allow-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', 'Enabled:Audit Mode') }
        )
    }
    foreach ($key in $Init.Keys) { $record[$key] = $Init[$key] }
    return $record
}

$buildProviderText = @'
$RiseVariantProviders = @{
    Now = { [datetime]::SpecifyKind([datetime] '2026-12-25T11:00:00', [DateTimeKind]::Utc) }
    BootTime = { [datetime]::SpecifyKind([datetime] '2026-12-25T10:05:00', [DateTimeKind]::Utc) }
    CiToolList = {
        if ($Record.List -eq 'fail') { throw 'CiTool kapot' }
        $Record.Active
    }
    Compile = {
        param($XmlPath, $CipPath)
        $Record.Calls = $Record.Calls + ('Compile ' + $XmlPath)
        if ($Record.Compile -eq 'fail') { throw 'compileren mislukte' }
        [IO.File]::WriteAllBytes($CipPath, [IO.File]::ReadAllBytes($XmlPath))
    }
    RegisterTask = {
        param($Name, $When, $Actions, $LimitMinutes)
        $Record.Calls = $Record.Calls + 'RegisterTask'
        if ($Record.Task -eq 'fail' -and $Name -eq 'RISE-Variant-Test') { throw 'registreren mislukte' }
        if ($Record.RestartTask -eq 'fail' -and $Name -eq 'RISE-Variant-Test-Restart') { throw 'registreren van de herstart mislukte' }
        if ($Record.ObserverTask -eq 'fail' -and $Name -eq 'RISE-Variant-Test-Observer') { throw 'registreren van de waarnemer mislukte' }
        $entry = @{ Name = $Name; When = $When; Actions = @($Actions); Limit = $LimitMinutes }
        $Record.Tasks[$Name] = $entry
        if ($Name -eq 'RISE-Variant-Test') { $Record.Registered = $entry }
        if ($Name -eq 'RISE-Variant-Test-Restart') { $Record.RestartRegistered = $entry }
        if ($Name -eq 'RISE-Variant-Test-Observer') { $Record.ObserverRegistered = $entry }
    }
    TaskInfo = {
        param($Name)
        if ($Record.Task -eq 'missing' -and $Name -eq 'RISE-Variant-Test') { return @{ Found = $false } }
        if ($Record.RestartTask -eq 'missing' -and $Name -eq 'RISE-Variant-Test-Restart') { return @{ Found = $false } }
        if ($Record.Tasks.ContainsKey($Name)) { $one = $Record.Tasks[$Name]; return @{ Found = $true; State = 'Ready'; Next = $one.When; Actions = @($one.Actions).Count } }
        @{ Found = $false }
    }
    EnableHistory = {
        $Record.Calls = $Record.Calls + 'EnableHistory'
        if ($Record.History -eq 'fail') { throw 'wevtutil kapot' }
        @{ Enabled = ($Record.History -ne 'off'); Detail = 'wevtutil sl gaf afsluitcode 0' }
    }
    RiseFiles = {
        param($RiseRoot, $ShellExe)
        $Record.Calls = $Record.Calls + ('RiseFiles ' + $RiseRoot)
        if ($Record.Files -eq 'none') { return @() }
        @('C:\RISE-test\bin\one.ps1', 'C:\RISE-test\bin\lib\two.psm1', 'C:\RISE-test\probe.ps1')
    }
    RiseInventory = {
        param($Files)
        $Record.Calls = $Record.Calls + ('RiseInventory ' + @($Files).Count)
        if ($Record.Inventory -eq 'fail') { throw 'ConfigCI ontbreekt' }
        $index = 0
        New-RiseCiInventory -Hashes @(foreach ($file in @($Files)) { $index++; [pscustomobject]@{ Name = [IO.Path]::GetFileName($file); Hash = (([string] $index) * 64).Substring(0, 64); Source = 'rise' } })
    }
}
'@

# Draait het bouwscript met een pakket in stukken in de map van de variant. ChunkCount verdeelt het pakket over dat aantal stukken; SkipChunk laat een stuk weg; ShaOverride en LengthDelta
# verknoeien de gegevens van het geheel. Geeft de uitvoer, de JSON van de resultaatregel, het register van de nepbronnen en de map.
function Invoke-Build {
    param(
        [string] $Work,
        [string] $Name,
        [hashtable] $RecordInit = @{},
        [int] $Minutes = 60,
        [object[]] $Entries = $null,
        [int] $ChunkCount = 2,
        [int] $SkipChunk = -1,
        [string] $ShaOverride = '',
        [int] $LengthDelta = 0,
        [string] $Policies = 'deny',
        [int] $RestartSeconds = 120,
        [int] $Observe = 1
    )
    $defaultForPolicies = $(if ($Policies -eq 'allow') { $allowEntries } elseif ($Policies -eq 'both') { $bothEntries } else { $defaultEntries })
    $text = New-PackageText -Entries $(if ($null -ne $Entries) { $Entries } else { $defaultForPolicies })
    $root = Join-Path $Work $Name
    $staging = Join-Path $root 'chunks'
    [void] (New-Item -ItemType Directory -Force -Path $staging)
    $size = [int] [math]::Ceiling($text.Length / [double] $ChunkCount)
    for ($i = 0; $i -lt $ChunkCount; $i++) {
        if ($i -eq $SkipChunk) { continue }
        $part = $text.Substring($i * $size, [math]::Min($size, $text.Length - $i * $size))
        [IO.File]::WriteAllText((Join-Path $staging ('chunk-{0:D4}.txt' -f $i)), $part, (New-Object System.Text.ASCIIEncoding))
    }
    $Record = New-BuildRecord -Init $RecordInit
    $RiseVariantRoot = $root
    $RiseVariantChunks = $ChunkCount
    $RiseVariantLength = $text.Length + $LengthDelta
    $RiseVariantSha256 = $(if ($ShaOverride) { $ShaOverride } else { Get-Sha256Hex ([Text.Encoding]::ASCII.GetBytes($text)) })
    $RiseVariantMinutes = $Minutes
    $RiseVariantPolicies = $Policies
    $RiseVariantRiseRoot = 'C:\RISE-test'
    $RiseVariantAllowSkeleton = $true
    $RiseVariantTaskName = 'RISE-Variant-Test'
    $RiseVariantRestartTaskName = 'RISE-Variant-Test-Restart'
    $RiseVariantObserverTaskName = 'RISE-Variant-Test-Observer'
    $RiseVariantRestartSeconds = $RestartSeconds
    $RiseVariantObserve = $Observe
    $RiseVariantProviders = & ([scriptblock]::Create($buildProviderText + "`n`$RiseVariantProviders"))
    $output = @(& $buildScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-VARIANT (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Root = $root; Text2 = $text }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: pakt de stukken uit, maakt twee varianten met dezelfde beleids-ID (versie +1 gehandhaafd, +2 auditkopie), compileert ze en registreert de herstelknop met twee native acties' -Action {
    $work = New-TestWorkspace
    try {
        $run = Invoke-Build -Work $work -Name 'ok'
        Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true) "de resultaatregel zegt ok`n$($run.Text)"
        $json = $run.Json
        Assert-True ($json.action -eq 'build' -and $json.policies -eq 'deny' -and $json.skipped -eq '' -and $null -eq $json.PSObject.Properties['allow']) 'alleen de verbodsbasis is gebouwd (de rol allow ontbreekt in het resultaat)'
        $deny = $json.deny
        Assert-True ($deny.activeVersion -eq '1.0.0.0') 'de actieve versie van het image'
        Assert-True ($deny.enforcedVersion -eq '1.0.0.1' -and $deny.recoveryVersion -eq '1.0.0.2') 'de gehandhaafde variant is versie +1 en de herstelvariant versie +2'
        Assert-Equal ($denyIdText + '.cip') $deny.cip 'de naam van het beleidsbestand is de beleids-ID (hoofdletters, accolades)'
        Assert-True ($deny.rules -eq $blockCount -and $blockCount -gt 20) "alle $blockCount verbodsregels van block-list.json staan in het beleid"
        Assert-True ($json.minutes -eq 60 -and (ConvertTo-IsoText $json.nowUtc) -eq '2026-12-25T11:00:00Z' -and (ConvertTo-IsoText $json.fireUtc) -eq '2026-12-25T12:00:00Z' -and (ConvertTo-IsoText $json.bootUtc) -eq '2026-12-25T10:05:00Z') "de tijden: nu, het tijdstip van de herstelknop (60 minuten later) en de opstarttijd: $($run.Last)"
        Assert-True ($json.history -eq 'true' -and $run.Text.Contains('VARIANT taakgeschiedenis van Taakplanner: aan (wevtutil sl gaf afsluitcode 0)')) "de geschiedenis van Taakplanner staat aan en de pipeline krijgt het in de resultaatregel`n$($run.Text)"
        $order = @($run.Record.Calls | Where-Object { $_ -in 'EnableHistory', 'RegisterTask' })
        Assert-Equal 'EnableHistory,RegisterTask,RegisterTask,RegisterTask' ($order -join ',') 'de geschiedenis gaat aan voor de taken worden geregistreerd (zo staan het registreren en de eerste uitvoering erin); daarna drie taken'

        $enforcedXml = Join-Path $run.Root 'enforced\deny.xml'
        $recoveryXml = Join-Path $run.Root 'recovery\deny.xml'
        $enforced = [xml] ([IO.File]::ReadAllText($enforcedXml))
        $recovery = [xml] ([IO.File]::ReadAllText($recoveryXml))
        Assert-True ($enforced.SiPolicy.PolicyID -eq $denyIdText -and $recovery.SiPolicy.PolicyID -eq $denyIdText -and $enforced.SiPolicy.BasePolicyID -eq $denyIdText) 'beide varianten hebben de beleids-ID van de verbodsbasis van het image'
        Assert-True ($enforced.SiPolicy.VersionEx -eq '1.0.0.1' -and $recovery.SiPolicy.VersionEx -eq '1.0.0.2') 'de versies in het XML'
        $enforcedOptions = @($enforced.SiPolicy.Rules.Rule | ForEach-Object { [string] $_.Option })
        $recoveryOptions = @($recovery.SiPolicy.Rules.Rule | ForEach-Object { [string] $_.Option })
        Assert-True ($enforcedOptions -notcontains 'Enabled:Audit Mode' -and $recoveryOptions -contains 'Enabled:Audit Mode') 'de gehandhaafde variant heeft optie 3 niet, de herstelvariant wel'
        Assert-True ($enforcedOptions -notcontains 'Enabled:Update Policy No Reboot') 'de verbodsbasis heeft geen optie 16: een update vraagt een herstart (zoals in het image)'
        Assert-Equal ($enforcedOptions -join ',') (@($recoveryOptions | Where-Object { $_ -ne 'Enabled:Audit Mode' }) -join ',') 'verder zijn de opties gelijk'

        $enforcedCip = Join-Path $run.Root ('enforced\' + $deny.cip)
        $recoveryCip = Join-Path $run.Root ('recovery\' + $deny.cip)
        Assert-Equal (Get-Sha256Hex ([IO.File]::ReadAllBytes($enforcedCip))) $deny.enforcedSha 'de SHA-256 van de gehandhaafde variant'
        Assert-Equal (Get-Sha256Hex ([IO.File]::ReadAllBytes($recoveryCip))) $deny.recoverySha 'de SHA-256 van de herstelvariant'
        Assert-True ($deny.enforcedSha -ne $deny.recoverySha) 'de twee varianten verschillen'
        Assert-True (@($run.Record.Calls | Where-Object { $_ -like 'Compile *' }).Count -eq 2) 'twee keer compileren'
        Assert-True (@($run.Record.Calls | Where-Object { $_ -like 'RiseFiles*' -or $_ -like 'RiseInventory*' }).Count -eq 0) 'de RISE-bestanden worden alleen voor de toegestane lijst gelezen'

        $task = $run.Record.Registered
        Assert-True ($null -ne $task -and $task.Name -eq 'RISE-Variant-Test' -and $task.Limit -eq 10) 'de taak Recovery is geregistreerd met een limiet van 10 minuten'
        Assert-Equal '2026-12-25T12:00:00.0000000Z' $task.When.ToUniversalTime().ToString('o') 'de taak gaat af 60 minuten na nu'
        Assert-Equal 1 @($task.Actions).Count 'een actie: alleen CiTool met de herstelvariant van de verbodsbasis (de herstart is een eigen taak en wacht niet op CiTool)'
        Assert-True ($task.Actions[0].Exe.EndsWith('System32\CiTool.exe') -and $task.Actions[0].Args -eq ('--update-policy "' + $recoveryCip + '"')) "de actie is CiTool --update-policy met de herstelvariant: $($task.Actions[0].Args)"
        $restartTask = $run.Record.RestartRegistered
        Assert-True ($null -ne $restartTask -and $restartTask.Name -eq 'RISE-Variant-Test-Restart' -and $restartTask.Limit -eq 10) 'de taak Restart is geregistreerd'
        Assert-Equal $task.When.ToUniversalTime().ToString('o') $restartTask.When.ToUniversalTime().ToString('o') 'de taak Restart gaat op hetzelfde tijdstip af als de taak Recovery'
        Assert-Equal 1 @($restartTask.Actions).Count 'de taak Restart heeft een actie: shutdown'
        Assert-True ($restartTask.Actions[0].Exe.EndsWith('System32\shutdown.exe') -and $restartTask.Actions[0].Args -eq '/r /f /t 120 /c "RISE herstelknop"') "de actie is shutdown /r /f /t 120: $($restartTask.Actions[0].Args)"
        $observerTask = $run.Record.ObserverRegistered
        Assert-True ($null -ne $observerTask -and $observerTask.Name -eq 'RISE-Variant-Test-Observer' -and $observerTask.Limit -eq 5) "de waarnemer is geregistreerd met een limiet van 5 minuten (30 + 120 + 90 seconden en een marge): $($observerTask.Limit)"
        Assert-Equal '2026-12-25T11:59:30.0000000Z' $observerTask.When.ToUniversalTime().ToString('o') 'de waarnemer begint 30 seconden voor het tijdstip van de knop'
        Assert-True ($observerTask.Actions.Count -eq 1 -and $observerTask.Actions[0].Exe.EndsWith('v1.0\powershell.exe') -and $observerTask.Actions[0].Args.StartsWith('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ')) "de waarnemer is een PowerShell-opdracht met -EncodedCommand"
        $observerText = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($observerTask.Actions[0].Args.Substring('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand '.Length)))
        Assert-True ($observerText.Contains('$log = "' + (Join-Path $run.Root 'knob.log') + '"') -and $observerText.Contains('.AddSeconds(240)') -and $observerText.Contains('--list-policies -json') -and -not $observerText.Contains('--update-policy')) 'de waarnemer schrijft knob.log onder de map van de variant, duurt 240 seconden en leest alleen'
        Assert-True ($json.task -eq 'RISE-Variant-Test' -and $json.restartTask -eq 'RISE-Variant-Test-Restart' -and $json.restartSeconds -eq 120 -and $json.observer -eq 'true') "de resultaatregel noemt de taken, de vertraging van de herstart en de waarnemer: $($run.Last)"
        Assert-True ($run.Text.Contains('VARIANT herstart RISE-Variant-Test-Restart: op hetzelfde tijdstip, los van CiTool: shutdown /r /f /t 120') -and $run.Text.Contains('VARIANT waarnemer RISE-Variant-Test-Observer: 30 seconden voor het tijdstip van de knop')) "de regels over de herstart en de waarnemer`n$($run.Text)"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $run.Root 'chunks'))) 'de stukken zijn opgeruimd'
        Assert-True ((Test-Path -LiteralPath (Join-Path $run.Root 'src\RiseAppControlPolicy.psm1')) -and (Test-Path -LiteralPath (Join-Path $run.Root 'src\block-list.json')) -and -not (Test-Path -LiteralPath (Join-Path $run.Root 'src\platform-signers.json'))) 'de bronnen staan in src, alleen wat de verbodsbasis nodig heeft'
        Assert-True ($run.Text.Contains('VARIANT bronnen: 2 bestanden') -and $run.Text.Contains('VARIANT actief: verbodsbasis versie 1.0.0.0 (audit') -and $run.Text.Contains('VARIANT herstelknop RISE-Variant-Test: 60 minuten na 11:00:00')) "de regels per stap`n$($run.Text)"
        $guidPattern = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
        Assert-True (($run.Text.Replace($run.Last, '') -notmatch $guidPattern) -and ([regex]::Matches($run.Last, $guidPattern, 'IgnoreCase').Count -eq 1)) 'geen ID in de regels per stap; in de resultaatregel alleen de naam van het beleidsbestand (de pipeline heeft die nodig)'
        Assert-True ($run.Text.Length -lt 3900) "past in een Run Command ($($run.Text.Length) tekens)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1, de toegestane lijst: een gehandhaafde variant (versie +1, zonder optie 3, met optie 16) en een herstelvariant met dezelfde beleids-ID, de RISE-bestanden van de VM op hash, de platformonderdelen zonder ondertekenaar gemeld, en een herstelknop met CiTool voor de lijst en shutdown' -Action {
    $work = New-TestWorkspace
    try {
        $run = Invoke-Build -Work $work -Name 'allow' -Policies 'allow'
        Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true) "de resultaatregel zegt ok`n$($run.Text)"
        $json = $run.Json
        Assert-True ($json.policies -eq 'allow' -and $null -eq $json.PSObject.Properties['deny']) 'alleen de toegestane lijst is gebouwd'
        $allow = $json.allow
        Assert-True ($allow.activeVersion -eq '1.0.0.0' -and $allow.enforcedVersion -eq '1.0.0.1' -and $allow.recoveryVersion -eq '1.0.0.2') 'de versies: de actieve van de lijst, +1 en +2'
        Assert-Equal ($allowIdText + '.cip') $allow.cip 'de naam van het beleidsbestand is de beleids-ID van de toegestane lijst'
        Assert-True ($allow.rules -eq 3) 'drie hash-regels voor de drie RISE-bestanden (de platformonderdelen hebben geen ondertekenaar, dus geen ondertekenaarsregel)'
        $unresolved = @(([string] $allow.unresolved).Split(','))
        Assert-True ($unresolved.Count -eq $signerCount -and $unresolved -contains 'azure-guest-agent') "alle $signerCount platformonderdelen zijn gemeld als niet vastgesteld: $($allow.unresolved)"

        $enforced = [xml] ([IO.File]::ReadAllText((Join-Path $run.Root 'enforced\allow.xml')))
        $recovery = [xml] ([IO.File]::ReadAllText((Join-Path $run.Root 'recovery\allow.xml')))
        Assert-True ($enforced.SiPolicy.PolicyID -eq $allowIdText -and $recovery.SiPolicy.PolicyID -eq $allowIdText) 'beide varianten hebben de beleids-ID van de toegestane lijst van het image'
        Assert-True ($enforced.SiPolicy.VersionEx -eq '1.0.0.1' -and $recovery.SiPolicy.VersionEx -eq '1.0.0.2') 'de versies in het XML'
        $enforcedOptions = @($enforced.SiPolicy.Rules.Rule | ForEach-Object { [string] $_.Option })
        $recoveryOptions = @($recovery.SiPolicy.Rules.Rule | ForEach-Object { [string] $_.Option })
        Assert-True ($enforcedOptions -notcontains 'Enabled:Audit Mode' -and $recoveryOptions -contains 'Enabled:Audit Mode') 'de gehandhaafde variant heeft optie 3 niet, de herstelvariant wel'
        Assert-True ($enforcedOptions -contains 'Enabled:Update Policy No Reboot') 'de lijst heeft optie 16: een update werkt direct (zoals in het image)'
        $ruleNames = @($enforced.SiPolicy.FileRules.Allow | ForEach-Object { [string] $_.FriendlyName })
        Assert-True ($ruleNames -contains 'one.ps1' -and $ruleNames -contains 'two.psm1' -and $ruleNames -contains 'probe.ps1') "de hash-regels van de RISE-bestanden staan in het beleid: $($ruleNames -join ', ')"
        $hashes = @($enforced.SiPolicy.FileRules.Allow | Where-Object { $_.FriendlyName -in 'one.ps1', 'two.psm1', 'probe.ps1' } | ForEach-Object { [string] $_.Hash })
        Assert-True ($hashes -contains ('1' * 64) -and $hashes -contains ('2' * 64) -and $hashes -contains ('3' * 64)) 'de hashes komen uit de inventaris van de nepbron'

        Assert-True (@($run.Record.Calls | Where-Object { $_ -eq 'RiseFiles C:\RISE-test' }).Count -eq 1 -and @($run.Record.Calls | Where-Object { $_ -eq 'RiseInventory 3' }).Count -eq 1) 'de RISE-bestanden zijn gezocht onder de map van RISE en op hash gelezen'
        Assert-True (@($run.Record.Calls | Where-Object { $_ -like 'Compile *' }).Count -eq 2) 'twee keer compileren'
        $recoveryCip = Join-Path $run.Root ('recovery\' + $allow.cip)
        Assert-Equal (Get-Sha256Hex ([IO.File]::ReadAllBytes((Join-Path $run.Root ('enforced\' + $allow.cip))))) $allow.enforcedSha 'de SHA-256 van de gehandhaafde variant'
        $task = $run.Record.Registered
        Assert-Equal 1 @($task.Actions).Count 'een actie: CiTool met de herstelvariant van de lijst'
        Assert-True ($task.Actions[0].Args -eq ('--update-policy "' + $recoveryCip + '"') -and $run.Record.RestartRegistered.Actions[0].Exe.EndsWith('System32\shutdown.exe')) 'CiTool in de taak Recovery, shutdown in de taak Restart'
        Assert-True ((Test-Path -LiteralPath (Join-Path $run.Root 'src\platform-signers.json')) -and -not (Test-Path -LiteralPath (Join-Path $run.Root 'src\block-list.json'))) 'de bronnen: de ondertekenaars, niet de verbodslijst'
        Assert-True ($run.Text.Contains('VARIANT RISE-bestanden op hash voor de toegestane lijst: 3') -and $run.Text.Contains('platformonderdelen met status niet vastgesteld: azure-guest-agent')) "de regels per stap`n$($run.Text)"
        Assert-True ($null -ne $allow.PSObject.Properties['pathRules'] -and $run.Text.Contains("3 regels (waarvan $($allow.pathRules) pad-regels)")) "de pad-regels staan apart in het resultaat en in de regel van het beleid`n$($run.Text)"
        Assert-True ($run.Text.Length -lt 3900) "past in een Run Command ($($run.Text.Length) tekens)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1, de toegestane lijst met het echte platform-signers.json van de commit (alles vastgesteld of gedekt, sinds #131): rules is hash plus ondertekenaar plus pad-regels, pathRules staat apart, en er zijn geen platformonderdelen met status niet vastgesteld' -Action {
    $work = New-TestWorkspace
    try {
        $realSigners = [IO.File]::ReadAllBytes((Join-Path $policyFolder 'platform-signers.json'))
        $realEntries = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes }, @{ Name = 'platform-signers.json'; Bytes = $realSigners })
        $run = Invoke-Build -Work $work -Name 'allow-echt' -Policies 'allow' -Entries $realEntries
        Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true) "de resultaatregel zegt ok`n$($run.Text)"
        $allow = $run.Json.allow
        $enforced = [xml] ([IO.File]::ReadAllText((Join-Path $run.Root 'enforced\allow.xml')))
        $pathRulesInPolicy = @($enforced.SiPolicy.FileRules.Allow | Where-Object { $null -ne $_.Attributes['FilePath'] }).Count
        Assert-True ($allow.pathRules -gt 0 -and $allow.pathRules -eq $pathRulesInPolicy) "pathRules is het aantal pad-regels in het beleid ($($allow.pathRules) tegen $pathRulesInPolicy)"
        Assert-True ($allow.rules -ge (3 + $allow.pathRules)) "rules telt de drie hash-regels en de pad-regels mee ($($allow.rules) regels, $($allow.pathRules) pad-regels)"
        Assert-Equal '' ([string] $allow.unresolved) 'geen platformonderdelen met status niet vastgesteld'
        Assert-True ($run.Text.Contains("$($allow.rules) regels (waarvan $($allow.pathRules) pad-regels)") -and -not $run.Text.Contains('met status niet vastgesteld')) "de regel van het beleid noemt de pad-regels en geen onderdelen zonder status`n$($run.Text)"
        Assert-True ($run.Text.Length -lt 3900) "past in een Run Command ($($run.Text.Length) tekens)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1, beide beleidsregels: een gehandhaafde en een herstelvariant per beleid met elk de eigen beleids-ID, de herstelknop heeft een CiTool-actie per beleid (de verbodsbasis eerst) en shutdown als laatste; een beleid dat al gehandhaafd is wordt overgeslagen' -Action {
    $work = New-TestWorkspace
    try {
        $run = Invoke-Build -Work $work -Name 'beide' -Policies 'both'
        Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true -and $run.Json.policies -eq 'both') "de resultaatregel zegt ok voor beide`n$($run.Text)"
        $json = $run.Json
        Assert-True ($json.deny.cip -eq ($denyIdText + '.cip') -and $json.allow.cip -eq ($allowIdText + '.cip') -and $json.deny.cip -ne $json.allow.cip) 'elk beleid heeft zijn eigen beleidsbestand'
        Assert-True ($json.deny.enforcedSha -ne $json.allow.enforcedSha) 'de gehandhaafde varianten verschillen'
        Assert-True (@($run.Record.Calls | Where-Object { $_ -like 'Compile *' }).Count -eq 4) 'vier keer compileren: twee beleidsregels, elk gehandhaafd en herstel'
        $task = $run.Record.Registered
        Assert-Equal 2 @($task.Actions).Count 'twee acties in de taak Recovery: CiTool voor de verbodsbasis en CiTool voor de lijst'
        Assert-True ($task.Actions[0].Args.Contains($json.deny.cip) -and $task.Actions[1].Args.Contains($json.allow.cip) -and @($task.Actions | Where-Object { $_.Exe.EndsWith('shutdown.exe') }).Count -eq 0 -and @($run.Record.RestartRegistered.Actions).Count -eq 1 -and $run.Record.RestartRegistered.Actions[0].Exe.EndsWith('System32\shutdown.exe')) 'CiTool voor de verbodsbasis, CiTool voor de lijst; shutdown staat in de taak Restart'
        Assert-True ($task.Actions[0].Args.Contains('\recovery\') -and $task.Actions[1].Args.Contains('\recovery\')) 'beide CiTool-acties gebruiken de herstelvariant'
        Assert-True ((Test-Path -LiteralPath (Join-Path $run.Root 'src\block-list.json')) -and (Test-Path -LiteralPath (Join-Path $run.Root 'src\platform-signers.json'))) 'alle drie de bronnen staan in src'
        Assert-True ($run.Last.Length -lt 1500 -and $run.Text.Length -lt 3900) "past in een Run Command ($($run.Text.Length) tekens)"

        # De verbodsbasis staat op de VM al gehandhaafd (zonder auditoptie): alleen de lijst wordt gebouwd en het resultaat meldt wat werd overgeslagen.
        $enforcedDeny = @(
            @{ Id = $denyId; Name = 'RISE-AppControl-Deny'; Version = '1.0.0.5'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy') }
            @{ Id = $allowId; Name = 'RISE-AppControl-Allow-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', 'Enabled:Audit Mode') }
        )
        $mixed = Invoke-Build -Work $work -Name 'gemengd' -Policies 'both' -RecordInit @{ Active = $enforcedDeny }
        Assert-True ($mixed.Json.ok -eq $true -and $mixed.Json.policies -eq 'allow' -and $mixed.Json.skipped -eq 'deny:al-gehandhaafd' -and $null -eq $mixed.Json.PSObject.Properties['deny']) "de verbodsbasis is overgeslagen en alleen de lijst gebouwd: $($mixed.Last)"
        Assert-Equal 1 @($mixed.Record.Registered.Actions).Count 'de taak Recovery heeft alleen een actie voor de lijst (de herstart is een eigen taak)'

        $enforcedBoth = @(
            @{ Id = $denyId; Name = 'RISE-AppControl-Deny'; Version = '1.0.0.5'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy') }
            @{ Id = $allowId; Name = 'RISE-AppControl-Allow'; Version = '1.0.0.5'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy') }
        )
        $none = Invoke-Build -Work $work -Name 'niets' -Policies 'both' -RecordInit @{ Active = $enforcedBoth }
        Assert-True ($none.Json.ok -eq $false -and $none.Json.reason -eq 'nothing-to-do' -and $null -eq $none.Record.Registered) "beide al gehandhaafd: niets te doen en geen herstelknop: $($none.Last)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1, de lijst: een foutmelding als de RISE-bestanden ontbreken of de inventaris niet te maken is, en als het beleid van het image niet actief is, zonder iets te registreren' -Action {
    $work = New-TestWorkspace
    try {
        $run = Invoke-Build -Work $work -Name 'geen-bestanden' -Policies 'allow' -RecordInit @{ Files = 'none' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'inventory' -and $null -eq $run.Record.Registered) "geen RISE-bestanden op de VM: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'geen-inventaris' -Policies 'allow' -RecordInit @{ Inventory = 'fail' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'generate' -and $run.Json.detail -match 'allow: ConfigCI ontbreekt' -and $null -eq $run.Record.Registered) "de inventaris kon niet worden gemaakt: $($run.Last)"
        $onlyDeny = @(@{ Id = $denyId; Name = 'RISE-AppControl-Deny-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Options = @('Enabled:Audit Mode') })
        $run = Invoke-Build -Work $work -Name 'geen-allow' -Policies 'allow' -RecordInit @{ Active = $onlyDeny }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'allow-not-active' -and $run.Json.detail -match 'toegestane lijst') "geen toegestane lijst in CiTool: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'verkeerd-pakket' -Policies 'deny' -Entries $bothEntries
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'target') "een pakket met meer dan de verbodsbasis nodig heeft wordt geweigerd: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'te-weinig' -Policies 'allow' -Entries $defaultEntries
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'empty') "een pakket zonder platform-signers.json voor de lijst wordt geweigerd: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'onbekend' -Policies 'x'
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'param') "een onbekende waarde voor de beleidsregels wordt geweigerd: $($run.Last)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: de herstelvariant krijgt ook een hogere versie als de actieve versie al hoger is, en een versie met drie delen wordt vier delen' -Action {
    $work = New-TestWorkspace
    try {
        $active = @(@{ Id = $denyId; Name = 'RISE-AppControl-Deny-Audit'; Version = '1.2.3.7'; Enforced = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', 'Enabled:Audit Mode') })
        $run = Invoke-Build -Work $work -Name 'versie' -RecordInit @{ Active = $active }
        Assert-True ($run.Json.ok -eq $true -and $run.Json.deny.activeVersion -eq '1.2.3.7' -and $run.Json.deny.enforcedVersion -eq '1.2.3.8' -and $run.Json.deny.recoveryVersion -eq '1.2.3.9') "versie 1.2.3.7 geeft 1.2.3.8 en 1.2.3.9`n$($run.Text)"
        Assert-True ($run.Text.Contains('VARIANT actief: verbodsbasis versie 1.2.3.7 (audit') -and -not $run.Text.Contains('toegestane lijst versie')) 'zonder toegestane lijst in CiTool meldt het script er niets over'
        $three = @(@{ Id = $denyId; Name = 'RISE-AppControl-Deny-Audit'; Version = '1.2.3'; Enforced = 'True'; Options = @('Enabled:Audit Mode') })
        $run = Invoke-Build -Work $work -Name 'drie' -RecordInit @{ Active = $three }
        Assert-True ($run.Json.ok -eq $true -and $run.Json.deny.enforcedVersion -eq '1.2.3.1' -and $run.Json.deny.recoveryVersion -eq '1.2.3.2') "een versie met drie delen: $($run.Last)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: de geschiedenis van Taakplanner gaat voor de taak aan; lukt dat niet of staat ze daarna niet aan, dan gaat de bouw door met een melding; een knop van 4 minuten (de proef van de knop) is toegestaan en de taak heeft dan nog steeds alleen CiTool en shutdown als acties' -Action {
    $work = New-TestWorkspace
    try {
        $off = Invoke-Build -Work $work -Name 'geschiedenis-uit' -RecordInit @{ History = 'off' }
        Assert-True ($off.Json.ok -eq $true -and $off.Json.history -eq 'false' -and $null -ne $off.Record.Registered -and $off.Text.Contains('VARIANT taakgeschiedenis van Taakplanner: NIET aan (wevtutil sl gaf afsluitcode 0)')) "de geschiedenis staat na het aanzetten niet aan: de bouw gaat door, de resultaatregel zegt het`n$($off.Text)"
        $failed = Invoke-Build -Work $work -Name 'geschiedenis-kapot' -RecordInit @{ History = 'fail' }
        Assert-True ($failed.Json.ok -eq $true -and $failed.Json.history -eq 'false' -and $null -ne $failed.Record.Registered -and $failed.Text.Contains('VARIANT taakgeschiedenis van Taakplanner: NIET aan (wevtutil kapot)')) "een bron die faalt: de bouw gaat door met een melding`n$($failed.Text)"
        $short = Invoke-Build -Work $work -Name 'knop-4' -Minutes 4
        Assert-True ($short.Json.ok -eq $true -and $short.Json.minutes -eq 4 -and (ConvertTo-IsoText $short.Json.fireUtc) -eq '2026-12-25T11:04:00Z') "een knop van 4 minuten: $($short.Last)"
        Assert-Equal '2026-12-25T11:04:00.0000000Z' $short.Record.Registered.When.ToUniversalTime().ToString('o') 'de taak gaat af 4 minuten na nu'
        Assert-Equal 1 @($short.Record.Registered.Actions).Count 'de taak Recovery heeft alleen een actie: CiTool met de herstelvariant (de geschiedenis van Taakplanner vervangt elke markering door een extra actie)'
        Assert-True ($short.Record.Registered.Actions[0].Exe.EndsWith('System32\CiTool.exe') -and $short.Record.RestartRegistered.Actions[0].Exe.EndsWith('System32\shutdown.exe')) 'CiTool en shutdown, elk in een eigen taak'
        Assert-True ($short.Text.Length -lt 3900) "past in een Run Command ($($short.Text.Length) tekens)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: de vertraging van de herstart (30 tot en met 600 seconden) komt in shutdown /t, de waarnemer is optioneel en een instrument (mislukt het plaatsen, dan gaat de bouw door), maar een taak voor de herstart die niet komt, stopt de bouw' -Action {
    $work = New-TestWorkspace
    try {
        $low = Invoke-Build -Work $work -Name 'herstart-30' -RestartSeconds 30
        Assert-True ($low.Json.ok -eq $true -and $low.Json.restartSeconds -eq 30 -and $low.Record.RestartRegistered.Actions[0].Args -eq '/r /f /t 30 /c "RISE herstelknop"' -and $low.Record.ObserverRegistered.Limit -eq 4) "30 seconden: de herstart en de levensduur van de waarnemer (30 + 30 + 90 seconden) volgen: $($low.Last)"
        $high = Invoke-Build -Work $work -Name 'herstart-600' -RestartSeconds 600
        Assert-True ($high.Json.ok -eq $true -and $high.Record.RestartRegistered.Actions[0].Args -eq '/r /f /t 600 /c "RISE herstelknop"') "600 seconden: $($high.Last)"
        foreach ($bad in 29, 601, 0) {
            $refused = Invoke-Build -Work $work -Name "herstart-$bad" -RestartSeconds $bad
            Assert-True ($refused.Json.ok -eq $false -and $refused.Json.reason -eq 'param' -and $null -eq $refused.Record.Registered -and $null -eq $refused.Record.RestartRegistered) "een vertraging van $bad seconden wordt geweigerd zonder iets te registreren: $($refused.Last)"
        }

        $without = Invoke-Build -Work $work -Name 'zonder-waarnemer' -Observe 0
        Assert-True ($without.Json.ok -eq $true -and $without.Json.observer -eq 'false' -and $null -eq $without.Record.ObserverRegistered -and $null -ne $without.Record.RestartRegistered -and $without.Text.Contains('VARIANT waarnemer RISE-Variant-Test-Observer: niet gevraagd')) "zonder waarnemer: de knop en de herstart staan er wel: $($without.Last)"
        $failedObserver = Invoke-Build -Work $work -Name 'waarnemer-kapot' -RecordInit @{ ObserverTask = 'fail' }
        Assert-True ($failedObserver.Json.ok -eq $true -and $failedObserver.Json.observer -eq 'false' -and $null -ne $failedObserver.Record.Registered -and $null -ne $failedObserver.Record.RestartRegistered -and $failedObserver.Text.Contains('VARIANT waarnemer RISE-Variant-Test-Observer: NIET geplaatst (registreren van de waarnemer mislukte)')) "een waarnemer die niet te plaatsen is: de bouw gaat door met een melding`n$($failedObserver.Text)"

        $noRestart = Invoke-Build -Work $work -Name 'herstart-kapot' -RecordInit @{ RestartTask = 'fail' }
        Assert-True ($noRestart.Json.ok -eq $false -and $noRestart.Json.reason -eq 'task' -and $noRestart.Json.detail -match 'de taak voor de herstart: registreren van de herstart mislukte') "een taak voor de herstart die niet te registreren is: de bouw stopt, want de knop zonder herstart is geen knop: $($noRestart.Last)"
        $missing = Invoke-Build -Work $work -Name 'herstart-weg' -RecordInit @{ RestartTask = 'missing' }
        Assert-True ($missing.Json.ok -eq $false -and $missing.Json.reason -eq 'task-missing' -and $missing.Json.detail -match 'de taak voor de herstart is er na het registreren niet') "een taak voor de herstart die na het registreren niet bestaat: $($missing.Last)"
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: weigert een pakket dat niet klopt (SHA-256, lengte, stuk ontbreekt, bestand, naam, dubbel, vorm, ontbrekend bestand, kapotte module) en een knop buiten 3 tot en met 90 minuten, zonder iets te registreren' -Action {
    $work = New-TestWorkspace
    try {
        $wrongName = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes }, @{ Name = 'evil.ps1'; Bytes = [Text.Encoding]::ASCII.GetBytes('x') })
        $double = @(@{ Name = 'block-list.json'; Bytes = $blockBytes }, @{ Name = 'block-list.json'; Bytes = $blockBytes })
        $wrongFileSha = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes; Sha = ('cd' * 32) }, @{ Name = 'block-list.json'; Bytes = $blockBytes })
        $wrongFileLength = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = $moduleBytes; Length = 5 }, @{ Name = 'block-list.json'; Bytes = $blockBytes })
        $missingFile = @(@{ Name = 'block-list.json'; Bytes = $blockBytes })
        $brokenModule = @(@{ Name = 'RiseAppControlPolicy.psm1'; Bytes = [Text.Encoding]::ASCII.GetBytes('function Broken { if ( {') }, @{ Name = 'block-list.json'; Bytes = $blockBytes })
        $cases = @(
            @{ Name = 'sha'; Reason = 'sha256'; Args = @{ ShaOverride = ('cd' * 32) } }
            @{ Name = 'lengte'; Reason = 'length'; Args = @{ LengthDelta = 1 } }
            @{ Name = 'stuk'; Reason = 'chunk-missing'; Args = @{ SkipChunk = 1 } }
            @{ Name = 'naam'; Reason = 'target'; Args = @{ Entries = $wrongName } }
            @{ Name = 'dubbel'; Reason = 'dubbel'; Args = @{ Entries = $double } }
            @{ Name = 'bestandssha'; Reason = 'file-sha256'; Args = @{ Entries = $wrongFileSha } }
            @{ Name = 'bestandslengte'; Reason = 'file-sha256'; Args = @{ Entries = $wrongFileLength } }
            @{ Name = 'ontbreekt'; Reason = 'empty'; Args = @{ Entries = $missingFile } }
            @{ Name = 'module'; Reason = 'module'; Args = @{ Entries = $brokenModule } }
            @{ Name = 'kort'; Reason = 'param'; Args = @{ Minutes = 2 } }
            @{ Name = 'lang'; Reason = 'param'; Args = @{ Minutes = 91 } }
        )
        foreach ($case in $cases) {
            $args1 = $case.Args
            $run = Invoke-Build -Work $work -Name ('weiger-' + $case.Name) @args1
            Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $false -and $run.Json.reason -eq $case.Reason) "$($case.Name): reden $($case.Reason) (kreeg: $($run.Last))"
            Assert-True ($null -eq $run.Record.Registered) "$($case.Name): er is geen herstelknop geregistreerd"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $run.Root 'enforced\deny.xml'))) "$($case.Name): er is geen beleid gemaakt"
            Assert-True (@($run.Record.Calls).Count -eq 0) "$($case.Name): er is niet gecompileerd"
        }
        $badSize = Invoke-Build -Work $work -Name 'weiger-size' -ChunkCount 2 -SkipChunk 0
        Assert-True ($badSize.Json.reason -eq 'chunk-missing' -and -not (Test-Path -LiteralPath (Join-Path $badSize.Root 'src'))) 'zonder het eerste stuk wordt er niets uitgepakt'
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

Invoke-ImageTest -Name 'Build-AppControlVariant.ps1: weigert als de verbodsbasis niet actief is of een versie heeft die niet te lezen is, en meldt een fout bij het compileren en bij de herstelknop' -Action {
    $work = New-TestWorkspace
    try {
        $onlyAllow = @(@{ Id = $allowId; Name = 'RISE-AppControl-Allow-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Options = @() })
        $run = Invoke-Build -Work $work -Name 'geen-deny' -RecordInit @{ Active = $onlyAllow }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'deny-not-active' -and $run.Json.detail -match 'verbodsbasis') "geen verbodsbasis in CiTool: $($run.Last)"
        $badVersion = @(@{ Id = $denyId; Name = 'RISE-AppControl-Deny-Audit'; Version = 'x.y'; Enforced = 'True'; Options = @() })
        $run = Invoke-Build -Work $work -Name 'versie-kapot' -RecordInit @{ Active = $badVersion }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'version') "een versie die niet te lezen is: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'citool-kapot' -RecordInit @{ List = 'fail' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'error' -and $run.Json.detail -match 'CiTool kapot') "CiTool gaf een fout: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'compile-kapot' -RecordInit @{ Compile = 'fail' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'compile' -and $run.Json.detail -match 'compileren mislukte' -and $null -eq $run.Record.Registered) "compileren mislukte: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'taak-kapot' -RecordInit @{ Task = 'fail' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'task' -and $run.Json.detail -match 'registreren mislukte') "de herstelknop kon niet worden geregistreerd: $($run.Last)"
        $run = Invoke-Build -Work $work -Name 'taak-weg' -RecordInit @{ Task = 'missing' }
        Assert-True ($run.Json.ok -eq $false -and $run.Json.reason -eq 'task-missing') "de taak is er na het registreren niet: $($run.Last)"
        Assert-True ($run.Last -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}') 'geen ID in de resultaatregel'
    }
    finally {
        Remove-TestWorkspace -Path $work
    }
}

# --- Het controlescript ---

# De XML van de gebeurtenissen zoals wevtutil qe /f:xml ze geeft, de nieuwste eerst.
function New-EventXml {
    param([int] $Id, [string] $Time, [string] $Activity, [string] $Data)
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-CodeIntegrity" Guid="{' + $providerGuid + '}"/><EventID>' + $Id + '</EventID><Version>0</Version><Level>3</Level><TimeCreated SystemTime="' + $Time + '"/><EventRecordID>1</EventRecordID><Correlation ActivityID="{' + $Activity + '}"/><Channel>Microsoft-Windows-CodeIntegrity/Operational</Channel><Computer>vm-risetest-1</Computer></System><EventData>' + $Data + '</EventData></Event>')
}

function New-Block3077 {
    param([string] $Time, [string] $Activity, [string] $File, [string] $Process = ($volume + '\Windows\System32\cmd.exe'), [string] $Level = '8', [string] $Policy = 'RISE-AppControl-Deny')
    return (New-EventXml -Id 3077 -Time $Time -Activity $Activity -Data ('<Data Name="File Name">' + $File + '</Data><Data Name="Process Name">' + $Process + '</Data><Data Name="Requested Signing Level">8</Data><Data Name="Validated Signing Level">' + $Level + '</Data><Data Name="Status">0xc0e90002</Data><Data Name="PolicyName">' + $Policy + '</Data><Data Name="PolicyID">{' + $stateGuid + '}</Data>'))
}

function New-Publisher3089 {
    param([string] $Time, [string] $Activity, [string] $Publisher)
    return (New-EventXml -Id 3089 -Time $Time -Activity $Activity -Data ('<Data Name="TotalSignatureCount">1</Data><Data Name="Signature">0</Data><Data Name="PublisherName">' + $Publisher + '</Data><Data Name="IssuerName">Microsoft Code Signing PCA</Data>'))
}

$userFile = $volume + '\Users\' + 'student1' + '\AppData\Local\Temp\tool-' + $stateGuid + '.exe'
$mailFile = $volume + '\Temp\' + $mail + '\run.exe'
$events = @(
    (New-Block3077 -Time '2026-12-25T10:40:03.1234567Z' -Activity $activity1 -File ($volume + '\Windows\Microsoft.NET\Framework64\v4.0.30319\MSBuild.exe'))
    (New-Publisher3089 -Time '2026-12-25T10:40:03.1200000Z' -Activity $activity1 -Publisher 'Microsoft Windows')
    (New-Block3077 -Time '2026-12-25T10:39:00.5000000Z' -Activity $activity2 -File ($volume + '\Windows\Microsoft.NET\Framework\v4.0.30319\msbuild.exe'))
    (New-Block3077 -Time '2026-12-25T10:38:00.5000000Z' -Activity $activity3 -File ($volume + '\Windows\System32\wsl.exe') -Level '0')
    (New-EventXml -Id 3076 -Time '2026-12-25T10:37:00.0000000Z' -Activity $activity4 -Data ('<Data Name="File Name">' + $volume + '\Windows\System32\audit-only.exe</Data>'))
    (New-Block3077 -Time '2026-12-25T10:36:00.5000000Z' -Activity $activity4 -File $userFile -Process ($volume + '\Windows\explorer.exe'))
    (New-Block3077 -Time '2026-12-25T10:35:00.5000000Z' -Activity $activity4 -File $mailFile)
    (New-Block3077 -Time '2026-12-25T10:34:00.5000000Z' -Activity $activity4 -File ($volume + '\Windows\System32\wsl.exe') -Level '0')
    (New-EventXml -Id 3099 -Time '2026-12-25T10:33:00.0000000Z' -Activity $activity4 -Data '<Data Name="Opt in">1</Data>')
)
$eventsXml = ($events -join "`n")
$manyEvents = @($events)
for ($i = 1; $i -le 25; $i++) {
    $manyEvents += (New-Block3077 -Time ('2026-12-25T10:20:{0:D2}.0000000Z' -f $i) -Activity $activity4 -File ($volume + '\Windows\System32\tool' + $i.ToString('D2') + '.exe'))
}
$manyEventsXml = ($manyEvents -join "`n")

# De gebeurtenissen van Taakplanner (Microsoft-Windows-TaskScheduler/Operational) zoals wevtutil qe /f:xml ze geeft, de oudste eerst: 106 de taak is geregistreerd, 100 de taak begon, 200 een actie begon, 201 een actie was
# klaar met haar afsluitcode (ResultCode), 203 een actie kon niet starten (ErrorCode). De velden zijn die van de documentatie van derden (TaskName, TaskInstanceId, ActionName, ResultCode); op een echte VM zijn ze niet gemeten.
function New-TaskEventXml {
    param([int] $Id, [string] $Time, [string] $Action = '', [string] $Result = '', [string] $ErrorCode = '', [string] $Name = '\RISE-Variant-Test')
    $data = ('<Data Name="TaskName">' + $Name + '</Data><Data Name="TaskInstanceId">{' + $activity1 + '}</Data>')
    if ($Action) { $data += ('<Data Name="ActionName">' + $Action + '</Data>') }
    if ($Result) { $data += ('<Data Name="ResultCode">' + $Result + '</Data>') }
    if ($ErrorCode) { $data += ('<Data Name="ErrorCode">' + $ErrorCode + '</Data>') }
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-TaskScheduler" Guid="{' + $providerGuid + '}"/><EventID>' + $Id + '</EventID><Version>1</Version><Level>4</Level><TimeCreated SystemTime="' + $Time + '"/><EventRecordID>1</EventRecordID><Channel>Microsoft-Windows-TaskScheduler/Operational</Channel><Computer>vm-risetest-1</Computer></System><EventData Name="Taak">' + $data + '</EventData></Event>')
}
$ciToolPath = 'C:\Windows\System32\CiTool.exe'
$shutdownPath = 'C:\Windows\System32\shutdown.exe'
$restartTaskPath = '\RISE-Variant-Test-Restart'
$historyXml = (@(
        (New-TaskEventXml -Id 106 -Time '2026-12-25T11:00:05.1000000Z')
        (New-TaskEventXml -Id 100 -Time '2026-12-25T11:04:00.3456789Z')
        (New-TaskEventXml -Id 200 -Time '2026-12-25T11:04:01.0000000Z' -Action $ciToolPath)
        (New-TaskEventXml -Id 201 -Time '2026-12-25T11:04:02.0000000Z' -Action $ciToolPath -Result '0')
        (New-TaskEventXml -Id 200 -Time '2026-12-25T11:04:02.5000000Z' -Action $shutdownPath -Name $restartTaskPath)
        (New-TaskEventXml -Id 201 -Time '2026-12-25T11:04:02.9000000Z' -Action $shutdownPath -Result '0' -Name $restartTaskPath)
    ) -join "`n")

function New-ControlRecord {
    param([hashtable] $Init = @{})
    $record = @{
        Calls = @()
        List = ''
        Boot = ''
        Update = ''
        UpdateExit = 0
        Sha = ''
        ShaValue = $cipSha
        TaskFound = $true
        TaskState = 'Ready'
        TaskLast = [datetime] '1999-11-30T00:00:00Z'
        TaskResult = 267011
        TaskNext = [datetime] '2026-12-25T11:30:00Z'
        RestartLast = [datetime] '1999-11-30T00:00:00Z'
        RestartResult = 267011
        Gone = @()
        TaskInfo = ''
        Remove = ''
        Events = ''
        EventsXml = $eventsXml
        History = ''
        HistoryEnabled = $true
        HistoryXml = $historyXml
        Knob = ''
        KnobExists = $true
        KnobLines = @()
        Policies = @(
            @{ Name = 'RISE-AppControl-Deny'; Version = '1.0.0.1'; Enforced = 'True'; Authorized = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', 'Enabled:Advanced Boot Options Menu', 'Enabled:Boot Audit On Failure', 'Enabled:Script Enforcement', 'Enabled:Dynamic Code Security') }
            @{ Name = 'RISE-AppControl-Allow-Audit'; Version = '1.0.0.0'; Enforced = 'True'; Authorized = 'True'; Options = @('Enabled:Unsigned System Integrity Policy', ' enabled:audit mode ') }
            @{ Name = 'DefaultWindows'; Version = '10.0.0.0'; Enforced = 'True'; Authorized = 'True'; Options = @() }
        )
    }
    foreach ($key in $Init.Keys) { $record[$key] = $Init[$key] }
    return $record
}

$controlProviderText = @'
$RiseVariantProviders = @{
    Now = { [datetime] '2026-12-25T10:30:00Z' }
    BootTime = {
        if ($Record.Boot -eq 'fail') { throw 'geen opstarttijd' }
        [datetime] '2026-12-25T10:05:00Z'
    }
    CiTool = {
        if ($Record.List -eq 'fail') { throw 'CiTool kapot' }
        $Record.Policies
    }
    CiToolUpdate = {
        param($Path)
        $Record.Calls = $Record.Calls + ('CiToolUpdate ' + $Path)
        if ($Record.Update -eq 'fail') { throw 'CiTool draait niet' }
        @{ Exit = $Record.UpdateExit; Lines = @('CiTool klaar', 'tweede regel') }
    }
    Sha256 = {
        param($Path)
        $Record.Calls = $Record.Calls + ('Sha256 ' + $Path)
        if ($Record.Sha -eq 'fail') { throw 'geen controlesom' }
        $Record.ShaValue
    }
    TaskInfo = {
        param($Name)
        if ($Record.TaskInfo -eq 'fail') { throw 'taken niet te lezen' }
        if (-not $Record.TaskFound -or @($Record.Gone) -contains $Name) { return @{ Found = $false } }
        if ($Name -eq 'RISE-Variant-Test-Restart') { return @{ Found = $true; State = $Record.TaskState; Last = $Record.RestartLast; Result = $Record.RestartResult; Next = $Record.TaskNext } }
        @{ Found = $true; State = $Record.TaskState; Last = $Record.TaskLast; Result = $Record.TaskResult; Next = $Record.TaskNext }
    }
    RemoveTask = {
        param($Name)
        $Record.Calls = $Record.Calls + ('RemoveTask ' + $Name)
        if ($Record.Remove -eq 'fail') { throw 'weghalen mislukte' }
        $Record.Gone = @($Record.Gone) + $Name
    }
    Events = {
        param($Log, $Since, $Max)
        $Record.Calls = $Record.Calls + ('Events ' + $Log + ' ' + $Since.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') + ' ' + $Max)
        if ($Record.Events -eq 'fail') { throw 'wevtutil qe mislukte' }
        @([regex]::Matches($Record.EventsXml, '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value })
    }
    History = {
        param($Names, $Max)
        $Record.Calls = $Record.Calls + ('History ' + (@($Names) -join ' ') + ' ' + $Max)
        if ($Record.History -eq 'fail') { throw 'wevtutil qe mislukte' }
        @{ Enabled = $Record.HistoryEnabled; Events = @([regex]::Matches($Record.HistoryXml, '(?s)<Event[ >].*?</Event>') | ForEach-Object { $_.Value }) }
    }
    KnobLog = {
        param($Path, $Tail)
        $Record.Calls = $Record.Calls + ('KnobLog ' + $Path + ' ' + $Tail)
        if ($Record.Knob -eq 'fail') { throw 'knob.log niet te lezen' }
        @{ Exists = $Record.KnobExists; Lines = @($Record.KnobLines) }
    }
}
'@

# Draait het controlescript met nepbronnen. Geeft de uitvoerregels, de tekst, de JSON van de resultaatregel en het register.
function Invoke-Control {
    param([string] $Part, [hashtable] $RecordInit = @{}, [string] $Since = '2026-12-25T10:00:00Z', [string] $Cip = ($variantRoot + '\enforced\' + $cipName), [string] $CipSha = $cipSha)
    $Record = New-ControlRecord -Init $RecordInit
    $RiseVariantPart = $Part
    $RiseVariantRoot = $variantRoot
    $RiseVariantTaskName = 'RISE-Variant-Test'
    $RiseVariantRestartTaskName = 'RISE-Variant-Test-Restart'
    $RiseVariantObserverTaskName = 'RISE-Variant-Test-Observer'
    $RiseVariantSince = $Since
    $RiseVariantCip = $Cip
    $RiseVariantCipSha = $CipSha
    $RiseVariantProviders = & ([scriptblock]::Create($controlProviderText + "`n`$RiseVariantProviders"))
    $output = @(& $controlScript)
    $last = [string] $output[$output.Count - 1]
    $json = $null
    if ($last -match '^RISE-VCONTROL (\{.*\})$') { $json = $Matches[1] | ConvertFrom-Json }
    $chars = 0
    foreach ($line in $output) { $chars += ([string] $line).Length + 1 }
    return [pscustomobject]@{ Output = $output; Text = ($output -join "`n"); Last = $last; Json = $json; Record = $Record; Chars = $chars }
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel state: de beleidsbestanden van RISE volgens CiTool (versie, geladen, auditoptie), de opstarttijd, de tijd en de taalmodus, zonder ID''s en zonder beleid van Windows' -Action {
    $run = Invoke-Control -Part 'state'
    $json = $run.Json
    Assert-True ($null -ne $json -and $json.ok -eq $true -and $json.part -eq 'state') "een geldige resultaatregel`n$($run.Text)"
    Assert-True ((ConvertTo-IsoText $json.now) -eq '2026-12-25T10:30:00Z' -and (ConvertTo-IsoText $json.boot) -eq '2026-12-25T10:05:00Z' -and $json.lang -eq 'FullLanguage') 'de tijd, de opstarttijd en de taalmodus staan in het formaat dat de pipeline leest (yyyy-MM-ddTHH:mm:ssZ)'
    Assert-True ($json.denyVersion -eq '1.0.0.1' -and $json.denyActive -eq 'True' -and $json.denyAudit -eq 'false') 'de verbodsbasis: versie, geladen, geen audit'
    Assert-True ($json.allowVersion -eq '1.0.0.0' -and $json.allowActive -eq 'True' -and $json.allowAudit -eq 'true') 'de toegestane lijst: audit, ook met spaties en kleine letters in de optie'
    Assert-Equal 2 $json.policies 'twee beleidsbestanden van RISE; DefaultWindows telt niet mee'
    Assert-True ($run.Text.Contains('BELEID deny RISE-AppControl-Deny versie 1.0.0.1 geladen True toegestaan True audit false opties 5') -and $run.Text.Contains('BELEID allow RISE-AppControl-Allow-Audit versie 1.0.0.0') -and -not $run.Text.Contains('DefaultWindows')) "de regels per beleid`n$($run.Text)"
    Assert-True ($run.Text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' -and $run.Text.StartsWith('VARIANT-CONTROL begin state')) 'geen ID in de uitvoer'
    $failed = Invoke-Control -Part 'state' -RecordInit @{ List = 'fail'; Boot = 'fail' }
    Assert-True ($failed.Json.ok -eq $true -and $failed.Json.policies -eq -1 -and $failed.Json.boot -eq '' -and $failed.Text.Contains('BELEID niet gelezen (CiTool kapot)') -and $failed.Text.Contains('opgestart onbekend')) "een bron die faalt breekt niets af`n$($failed.Text)"
    $none = Invoke-Control -Part 'state' -RecordInit @{ Policies = @(@{ Name = 'DefaultWindows'; Version = '10.0.0.0'; Enforced = 'True'; Authorized = 'True'; Options = @() }) }
    Assert-True ($none.Json.policies -eq 0 -and $none.Text.Contains('geen beleid van RISE')) 'zonder beleid van RISE: een regel met de reden'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel activate: CiTool --update-policy alleen met een beleidsbestand onder de map van de variant en de SHA-256 van de bouwstap; elke andere vraag wordt geweigerd zonder CiTool' -Action {
    $run = Invoke-Control -Part 'activate'
    Assert-True ($run.Json.ok -eq $true -and $run.Json.exit -eq 0) "CiTool draaide met afsluitcode 0`n$($run.Text)"
    Assert-Equal 'Sha256 ' (@($run.Record.Calls)[0]).Substring(0, 7) 'eerst de controlesom'
    Assert-Equal ('CiToolUpdate ' + $variantRoot + '\enforced\' + $cipName) (@($run.Record.Calls)[1]) 'dan CiTool met het pad uit de pipeline'
    Assert-True ($run.Text.Contains('ACTIVEER CiTool --update-policy gaf afsluitcode 0') -and $run.Text.Contains('ACTIVEER uitvoer: CiTool klaar')) 'de uitvoer'
    $recovery = Invoke-Control -Part 'activate' -Cip ($variantRoot + '\recovery\' + $cipName)
    Assert-True ($recovery.Json.ok -eq $true) 'ook de herstelvariant mag'

    foreach ($bad in @(
            @{ Name = 'een pad buiten de map'; Cip = ('C:\Windows\Temp\other\enforced\' + $cipName); Sha = $cipSha },
            @{ Name = 'een pad met ..'; Cip = ($variantRoot + '\enforced\..\evil\' + $cipName); Sha = $cipSha },
            @{ Name = 'een andere extensie'; Cip = ($variantRoot + '\enforced\' + '{00000000-0000-0000-0000-000000000801}.exe'); Sha = $cipSha },
            @{ Name = 'een andere submap'; Cip = ($variantRoot + '\src\' + $cipName); Sha = $cipSha },
            @{ Name = 'een naam zonder GUID'; Cip = ($variantRoot + '\enforced\policy.cip'); Sha = $cipSha },
            @{ Name = 'een controlesom in hoofdletters'; Cip = ($variantRoot + '\enforced\' + $cipName); Sha = ('AB' * 32) },
            @{ Name = 'een te korte controlesom'; Cip = ($variantRoot + '\enforced\' + $cipName); Sha = 'abcd' },
            @{ Name = 'geen pad'; Cip = ''; Sha = $cipSha }
        )) {
        $refused = Invoke-Control -Part 'activate' -Cip $bad.Cip -CipSha $bad.Sha
        Assert-True ($refused.Json.ok -eq $false -and $refused.Json.reason -eq 'param' -and @($refused.Record.Calls).Count -eq 0) "$($bad.Name): geweigerd zonder een bron aan te roepen`n$($refused.Text)"
    }
    $mismatch = Invoke-Control -Part 'activate' -RecordInit @{ ShaValue = ('cd' * 32) }
    Assert-True ($mismatch.Json.ok -eq $false -and $mismatch.Json.reason -eq 'sha256' -and -not (@($mismatch.Record.Calls) -join ' ').Contains('CiToolUpdate')) 'een andere SHA-256: geweigerd en CiTool is niet aangeroepen'
    $unreadable = Invoke-Control -Part 'activate' -RecordInit @{ Sha = 'fail' }
    Assert-True ($unreadable.Json.ok -eq $false -and $unreadable.Json.reason -eq 'sha256-unreadable' -and -not (@($unreadable.Record.Calls) -join ' ').Contains('CiToolUpdate')) 'een controlesom die niet te berekenen is: geweigerd'
    $crash = Invoke-Control -Part 'activate' -RecordInit @{ Update = 'fail' }
    Assert-True ($crash.Json.ok -eq $false -and $crash.Json.reason -eq 'citool' -and $crash.Text.Contains('CiTool draaide niet')) 'CiTool dat niet draait: ok false'
    $exit = Invoke-Control -Part 'activate' -RecordInit @{ UpdateExit = 5 }
    Assert-True ($exit.Json.ok -eq $false -and $exit.Json.exit -eq 5) 'een afsluitcode die niet 0 is: ok false met de code'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel task: bestaan de herstelknop (CiTool) en de taak voor de herstart, zijn ze afgegaan (laatste uitvoering en uitkomst) en wanneer gaan ze af' -Action {
    $never = Invoke-Control -Part 'task'
    Assert-True ($never.Json.ok -eq $true -and $never.Json.found -eq 'true' -and $never.Json.ran -eq 'false' -and $never.Json.state -eq 'Ready' -and $never.Json.lastResult -eq '267011' -and $never.Json.last -eq '') "een taak die nooit liep (laatste uitvoering in 1999)`n$($never.Text)"
    Assert-True ($never.Text.Contains('laatste uitvoering nooit met uitkomst 267011') -and $never.Text.Contains('volgende 2026-12-25 11:30:00Z')) 'de regel'
    Assert-True ($never.Json.restartFound -eq 'true' -and $never.Json.restartRan -eq 'false' -and $never.Json.restartResult -eq '267011' -and $never.Json.restartLast -eq '' -and $never.Text.Contains('TAAK RISE-Variant-Test-Restart bestaat; staat Ready')) "ook de taak voor de herstart staat erin`n$($never.Text)"
    $ran = Invoke-Control -Part 'task' -RecordInit @{ TaskLast = [datetime] '2026-12-25T11:00:05Z'; TaskResult = 0; TaskState = 'Ready'; RestartLast = [datetime] '2026-12-25T11:00:06Z'; RestartResult = 0 }
    Assert-True ($ran.Json.ran -eq 'true' -and (ConvertTo-IsoText $ran.Json.last) -eq '2026-12-25T11:00:05Z' -and $ran.Json.lastResult -eq '0' -and $ran.Json.restartRan -eq 'true' -and (ConvertTo-IsoText $ran.Json.restartLast) -eq '2026-12-25T11:00:06Z') "een taak die afging, en de taak voor de herstart die afging`n$($ran.Text)"
    $absent = Invoke-Control -Part 'task' -RecordInit @{ TaskFound = $false }
    Assert-True ($absent.Json.ok -eq $true -and $absent.Json.found -eq 'false' -and $absent.Json.ran -eq 'false' -and $absent.Json.restartFound -eq 'false' -and $absent.Text.Contains('bestaat niet')) 'een taak die er niet is'
    $broken = Invoke-Control -Part 'task' -RecordInit @{ TaskInfo = 'fail' }
    Assert-True ($broken.Json.ok -eq $false -and $broken.Json.found -eq 'unknown' -and $broken.Json.restartFound -eq 'unknown' -and $broken.Text.Contains('TAAK niet gelezen (taken niet te lezen)')) 'een bron die faalt: ok false, onbekend'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel history: de geschiedenis van de herstelknop volgens Taakplanner: of het logboek aan staat, per gebeurtenis van de taken Recovery en Restart de tijd, het nummer, het programma, de code en de taak, en wat de pipeline nodig heeft (wanneer de taak begon, de acties, de afsluitcode van CiTool en van de herstart); gemaskeerd en begrensd' -Action {
    $run = Invoke-Control -Part 'history'
    $json = $run.Json
    Assert-True ($null -ne $json -and $json.ok -eq $true -and $json.part -eq 'history') "een geldige resultaatregel`n$($run.Text)"
    Assert-True ($json.enabled -eq 'true' -and $json.events -eq 6 -and (ConvertTo-IsoText $json.started) -eq '2026-12-25T11:04:00Z' -and $json.actions -eq 2 -and $json.done -eq 2 -and $json.failed -eq 0 -and $json.ciExits -eq '0' -and $json.rebootExit -eq '0') "aan, 6 gebeurtenissen, de taak begon om 11:04:00, twee acties klaar met afsluitcode 0: $($run.Last)"
    Assert-True ($run.Text.Contains('GESCHIEDENIS van Taakplanner aan; 6 gebeurtenissen van de taken RISE-Variant-Test en RISE-Variant-Test-Restart; acties gestart 2, klaar 2, mislukt 0')) "de kop`n$($run.Text)"
    Assert-True ($run.Text.Contains('GEBEURTENIS 2026-12-25T11:04:00Z id=100 actie=- code=- fout=- taak=herstel') -and $run.Text.Contains('GEBEURTENIS 2026-12-25T11:04:01Z id=200 actie=CiTool.exe code=- fout=- taak=herstel') -and $run.Text.Contains('GEBEURTENIS 2026-12-25T11:04:02Z id=201 actie=CiTool.exe code=0 fout=- taak=herstel') -and $run.Text.Contains('id=201 actie=shutdown.exe code=0 fout=- taak=herstart')) 'de gebeurtenissen: tijd (zonder fracties), nummer, alleen de bestandsnaam van het programma, de code en van welke taak'
    $order = @($run.Output | Where-Object { $_ -like 'GEBEURTENIS *' } | ForEach-Object { [regex]::Match($_, 'id=([0-9]+)').Groups[1].Value })
    Assert-Equal '106,100,200,201,200,201' ($order -join ',') 'de oudste eerst, zoals wevtutil qe /rd:false ze geeft'
    Assert-Equal 'History RISE-Variant-Test RISE-Variant-Test-Restart 60' (@($run.Record.Calls)[0]) 'de bron kreeg de namen van de twee taken en de grens'
    Assert-True ($run.Text -notmatch '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' -and $run.Text -notmatch 'C:\\Windows' -and $run.Text.StartsWith('VARIANT-CONTROL begin history')) 'geen TaskInstanceId en geen pad in de uitvoer'
    Assert-True ($run.Chars -lt 3900 -and @($run.Output | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "ASCII en korter dan 4096 tekens ($($run.Chars))"

    # De taak werd door Taakplanner gestopt (gebeurtenis 329, de tijdslimiet) en de herstart begon nooit: precies wat de proef van 26 december 2026 zag.
    $stoppedXml = (@(
            (New-TaskEventXml -Id 107 -Time '2026-12-25T11:03:48.0000000Z')
            (New-TaskEventXml -Id 100 -Time '2026-12-25T11:07:35.0000000Z')
            (New-TaskEventXml -Id 200 -Time '2026-12-25T11:07:35.5000000Z' -Action $ciToolPath)
            (New-TaskEventXml -Id 201 -Time '2026-12-25T11:17:35.0000000Z' -Action $ciToolPath -Result '2147943691')
            (New-TaskEventXml -Id 329 -Time '2026-12-25T11:17:35.2000000Z')
        ) -join "`n")
    $stopped = Invoke-Control -Part 'history' -RecordInit @{ HistoryXml = $stoppedXml }
    Assert-True ($stopped.Json.ok -eq $true -and $stopped.Json.actions -eq 1 -and $stopped.Json.done -eq 1 -and $stopped.Json.ciExits -eq '2147943691' -and $stopped.Json.rebootExit -eq '' -and $stopped.Text.Contains('id=329 actie=- code=- fout=- taak=herstel')) "een taak die Taakplanner stopte: een CiTool-actie met de code van het stoppen en geen herstart: $($stopped.Last)"

    # Het logboek staat niet aan: niets vastgelegd, en de pipeline hoort dat te lezen.
    $off = Invoke-Control -Part 'history' -RecordInit @{ HistoryEnabled = $false; HistoryXml = '' }
    Assert-True ($off.Json.ok -eq $true -and $off.Json.enabled -eq 'false' -and $off.Json.events -eq 0 -and $off.Json.started -eq '' -and $off.Text.Contains('GESCHIEDENIS van Taakplanner UIT (er is niets vastgelegd); 0 gebeurtenissen')) "een logboek dat uit staat`n$($off.Text)"
    # CiTool faalt (een HRESULT als getal) en de VM herstart toch: de codes komen er zoals ze zijn in, en een actie die niet start telt als mislukt.
    $failedXml = (@(
            (New-TaskEventXml -Id 100 -Time '2026-12-25T11:04:00.0000000Z')
            (New-TaskEventXml -Id 200 -Time '2026-12-25T11:04:01.0000000Z' -Action $ciToolPath)
            (New-TaskEventXml -Id 201 -Time '2026-12-25T11:04:02.0000000Z' -Action $ciToolPath -Result '2147942405')
            (New-TaskEventXml -Id 203 -Time '2026-12-25T11:04:02.5000000Z' -Action $shutdownPath -ErrorCode '2147943660' -Name $restartTaskPath)
        ) -join "`n")
    $failed = Invoke-Control -Part 'history' -RecordInit @{ HistoryXml = $failedXml }
    Assert-True ($failed.Json.ok -eq $true -and $failed.Json.ciExits -eq '2147942405' -and $failed.Json.rebootExit -eq '' -and $failed.Json.failed -eq 1 -and $failed.Json.actions -eq 1 -and $failed.Json.done -eq 1) "de afsluitcode van CiTool en een actie die niet startte: $($failed.Last)"
    Assert-True ($failed.Text.Contains('id=203 actie=shutdown.exe code=- fout=2147943660 taak=herstart')) 'de foutcode van een actie die niet startte'
    # Twee acties met CiTool (de verbodsbasis en de toegestane lijst): de codes staan in volgorde.
    $bothXml = (@(
            (New-TaskEventXml -Id 100 -Time '2026-12-25T11:04:00.0000000Z')
            (New-TaskEventXml -Id 201 -Time '2026-12-25T11:04:02.0000000Z' -Action $ciToolPath -Result '0')
            (New-TaskEventXml -Id 201 -Time '2026-12-25T11:04:03.0000000Z' -Action $ciToolPath -Result '5')
        ) -join "`n")
    $both = Invoke-Control -Part 'history' -RecordInit @{ HistoryXml = $bothXml }
    Assert-True ($both.Json.ciExits -eq '0:5') "de codes van twee CiTool-acties in volgorde, gescheiden door een dubbele punt (een komma haalt de masker uit een waarde): $($both.Last)"
    # Veel gebeurtenissen: de eerste 24, de rest geteld.
    $manyHistory = (@(1..30 | ForEach-Object { New-TaskEventXml -Id 200 -Time ('2026-12-25T11:05:{0:D2}.0000000Z' -f $_) -Action $ciToolPath }) -join "`n")
    $many = Invoke-Control -Part 'history' -RecordInit @{ HistoryXml = $manyHistory }
    Assert-True ($many.Json.events -eq 30 -and $many.Json.actions -eq 30 -and @($many.Output | Where-Object { $_ -like 'GEBEURTENIS *' }).Count -eq 24 -and $many.Text.Contains('GESCHIEDENIS nog 6 gebeurtenissen niet getoond') -and $many.Chars -lt 3900) "30 gebeurtenissen: 24 getoond, 6 geteld`n$($many.Last)"
    # Een bron die faalt: ok false en onbekend.
    $broken = Invoke-Control -Part 'history' -RecordInit @{ History = 'fail' }
    Assert-True ($broken.Json.ok -eq $false -and $broken.Json.enabled -eq 'unknown' -and $broken.Json.events -eq 0 -and $broken.Text.Contains('GESCHIEDENIS niet gelezen (wevtutil qe mislukte)')) 'een bron die faalt: ok false, onbekend'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel remove: haalt de drie taken van de herstelknop weg (Recovery, Restart en de waarnemer) en controleert dat ze weg zijn; ok false als er een blijft staan' -Action {
    $run = Invoke-Control -Part 'remove'
    Assert-True ($run.Json.ok -eq $true -and $run.Json.existed -eq 'true' -and $run.Json.removed -eq 'true' -and $run.Text.Contains('HERSTELKNOP RISE-Variant-Test: weggehaald')) "weggehaald`n$($run.Text)"
    Assert-True (@($run.Record.Calls) -contains 'RemoveTask RISE-Variant-Test' -and @($run.Record.Calls) -contains 'RemoveTask RISE-Variant-Test-Restart' -and @($run.Record.Calls) -contains 'RemoveTask RISE-Variant-Test-Observer') 'de bron RemoveTask is voor elke taak aangeroepen'
    Assert-True ($run.Text.Contains('HERSTELKNOP RISE-Variant-Test-Restart: weggehaald') -and $run.Text.Contains('HERSTELKNOP RISE-Variant-Test-Observer: weggehaald')) "elke taak heeft een regel`n$($run.Text)"
    $absent = Invoke-Control -Part 'remove' -RecordInit @{ TaskFound = $false }
    Assert-True ($absent.Json.ok -eq $true -and $absent.Json.existed -eq 'false' -and $absent.Json.removed -eq 'true' -and $absent.Text.Contains('was er niet') -and @($absent.Record.Calls).Count -eq 0) 'taken die er niet zijn: niets aangeroepen, ok'
    $onlyRestart = Invoke-Control -Part 'remove' -RecordInit @{ Gone = @('RISE-Variant-Test', 'RISE-Variant-Test-Observer') }
    Assert-True ($onlyRestart.Json.ok -eq $true -and $onlyRestart.Json.existed -eq 'true' -and $onlyRestart.Json.removed -eq 'true' -and @($onlyRestart.Record.Calls).Count -eq 1 -and @($onlyRestart.Record.Calls)[0] -eq 'RemoveTask RISE-Variant-Test-Restart') 'alleen de taak voor de herstart staat er nog: alleen die wordt weggehaald'
    $stays = Invoke-Control -Part 'remove' -RecordInit @{ Remove = 'fail' }
    Assert-True ($stays.Json.ok -eq $false -and $stays.Json.removed -eq 'false' -and $stays.Text.Contains('NIET weggehaald') -and $stays.Text.Contains('weghalen mislukte')) 'een taak die blijft staan: ok false'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel knob: de regels van knob.log die de waarnemer schreef (alleen lezen), gemaskeerd en begrensd; een bestand dat er niet is of niet te lezen is, geeft een eigen melding' -Action {
    $lines = @(
        '2026-12-25T11:59:30Z WAARNEMER begin'
        '2026-12-25T11:59:31Z POLL citool=0 deny=1.0.0.1/g/True allow=2.0.0.0/a/True lijst-duur=0s'
        '2026-12-25T12:00:01Z POLL citool=1 deny=1.0.0.1/g/True allow=2.0.0.0/a/True lijst-duur=1s'
        '2026-12-25T12:00:11Z POLL citool=0 deny=1.0.0.2/a/True allow=2.0.0.0/a/True lijst-duur=0s'
        '2026-12-25T12:02:15Z WAARNEMER einde'
    )
    $run = Invoke-Control -Part 'knob' -RecordInit @{ KnobLines = $lines }
    Assert-True ($null -ne $run.Json -and $run.Json.ok -eq $true -and $run.Json.part -eq 'knob' -and $run.Json.exists -eq 'true' -and $run.Json.lines -eq 5) "een geldige resultaatregel met 5 regels`n$($run.Text)"
    Assert-True ($run.Text.Contains('KNOB 2026-12-25T11:59:30Z WAARNEMER begin') -and $run.Text.Contains('KNOB 2026-12-25T12:00:01Z POLL citool=1 deny=1.0.0.1/g/True allow=2.0.0.0/a/True lijst-duur=1s')) "de regels staan er met het voorvoegsel KNOB`n$($run.Text)"
    Assert-Equal ('KnobLog ' + $variantRoot + '\knob.log 45') (@($run.Record.Calls)[0]) 'de bron kreeg het pad onder de map van de variant en het aantal regels'
    Assert-True ($run.Chars -lt 3900 -and @($run.Output | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0 -and $run.Text.StartsWith('VARIANT-CONTROL begin knob')) "ASCII en korter dan 4096 tekens ($($run.Chars))"
    $many = Invoke-Control -Part 'knob' -RecordInit @{ KnobLines = @(1..45 | ForEach-Object { ('2026-12-25T12:00:{0:D2}Z POLL citool=0 deny=1.0.0.1/g/True allow=2.0.0.0/a/True lijst-duur=0s' -f $_) }) }
    Assert-True ($many.Json.ok -eq $true -and $many.Json.lines -eq 45 -and $many.Chars -lt 3900) "45 regels passen in een Run Command ($($many.Chars) tekens), de rest wordt geteld: $($many.Last)"
    $masked = Invoke-Control -Part 'knob' -RecordInit @{ KnobLines = @('2026-12-25T12:00:00Z POLL citool=0 {00000000-0000-0000-0000-000000000840} ' + $mail) }
    Assert-True ($masked.Text.Contains('<id>') -and $masked.Text.Contains('<upn>') -and -not $masked.Text.Contains($mail)) 'een ID en een e-mailadres zijn gemaskeerd'
    $absent = Invoke-Control -Part 'knob' -RecordInit @{ KnobExists = $false }
    Assert-True ($absent.Json.ok -eq $true -and $absent.Json.exists -eq 'false' -and $absent.Json.lines -eq 0 -and $absent.Text.Contains('KNOB knob.log bestaat niet: de waarnemer heeft niets geschreven')) "een bestand dat er niet is`n$($absent.Text)"
    $broken = Invoke-Control -Part 'knob' -RecordInit @{ Knob = 'fail' }
    Assert-True ($broken.Json.ok -eq $false -and $broken.Json.exists -eq 'unknown' -and $broken.Text.Contains('KNOB knob.log niet gelezen (knob.log niet te lezen)')) 'een bron die faalt: ok false, onbekend'
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel window: de blokkades 3077 per bestand (nieuwste eerst), met de uitgever uit 3089, het proces, het niveau en het beleid; gemaskeerd, begrensd en zonder 3076' -Action {
    $run = Invoke-Control -Part 'window'
    $json = $run.Json
    Assert-True ($null -ne $json -and $json.ok -eq $true -and $json.part -eq 'window') "een geldige resultaatregel`n$($run.Text)"
    Assert-True ($json.blocks -eq 6 -and $json.distinct -eq 4 -and $json.read -eq 9 -and $json.capped -eq 'false') "6 blokkades van 4 bestanden uit 9 gebeurtenissen (3076, 3089 en 3099 tellen niet als blokkade): $($run.Last)"
    Assert-True ((ConvertTo-IsoText $json.first 'o') -eq '2026-12-25T10:34:00.5000000Z' -and (ConvertTo-IsoText $json.last 'o') -eq '2026-12-25T10:40:03.1234567Z') 'de eerste en de laatste tijd'
    Assert-True ($run.Text.Contains('VENSTER 3077 vanaf 2026-12-25 10:00:00Z: 6 blokkades van 4 bestanden (9 gebeurtenissen gelezen')) 'de kop'
    Assert-True ($run.Text.Contains('BLOK 2x msbuild.exe | pad <vol>\Windows\Microsoft.NET\Framework64\v4.0.30319\MSBuild.exe | proces cmd.exe | uitgever Microsoft Windows | niveau 8 | beleid RISE-AppControl-Deny')) "msbuild.exe: twee keer (twee hoofdletters), de uitgever uit 3089 van dezelfde activiteit, gemaskeerd volume`n$($run.Text)"
    Assert-True ($run.Text.Contains('BLOK 2x wsl.exe | pad <vol>\Windows\System32\wsl.exe | proces cmd.exe | uitgever - | niveau 0 | beleid RISE-AppControl-Deny')) 'wsl.exe: zonder 3089 een streepje als uitgever'
    Assert-True ($run.Text.Contains('<vol>\Users\<user>\AppData\Local\Temp\tool-<id>.exe') -and -not $run.Text.Contains('student1') -and $run.Text.Contains('| proces explorer.exe |')) 'een profielmap en een GUID zijn gemaskeerd'
    Assert-True ($run.Text.Contains('<upn>') -and -not $run.Text.Contains($mail)) 'een e-mailadres is gemaskeerd'
    Assert-True ($run.Text -notmatch 'audit-only\.exe') '3076 telt niet mee'
    $order = @($run.Output | Where-Object { $_ -like 'BLOK *x *' } | ForEach-Object { ($_ -split ' ')[1] })
    Assert-Equal '2x,2x,1x,1x' ($order -join ',') 'de bestanden staan op aantal (aflopend)'
    Assert-Equal 'Events Microsoft-Windows-CodeIntegrity/Operational 2026-12-25T10:00:00Z 1500' (@($run.Record.Calls)[0]) 'de bron kreeg het logboek, het begin van het venster en de grens'
    Assert-True ($run.Chars -lt 3900 -and @($run.Output | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "ASCII en korter dan 4096 tekens ($($run.Chars))"

    $many = Invoke-Control -Part 'window' -RecordInit @{ EventsXml = $manyEventsXml }
    Assert-True ($many.Json.ok -eq $true -and $many.Json.blocks -eq 31 -and $many.Json.distinct -eq 29) "29 bestanden: $($many.Last)"
    Assert-True ($many.Chars -lt 3900) "de uitvoer past in een Run Command ($($many.Chars) tekens)"
    Assert-True ($many.Text -match '(?m)^BLOK nog 7 bestanden niet getoond$|(?m)^\(nog \d+ regels niet getoond: de uitvoer is begrensd\)$') 'wat niet getoond is, staat erbij (22 bestanden getoond, 7 niet)'

    $empty = Invoke-Control -Part 'window' -RecordInit @{ EventsXml = '' }
    Assert-True ($empty.Json.ok -eq $true -and $empty.Json.blocks -eq 0 -and $empty.Json.distinct -eq 0 -and $empty.Json.read -eq 0 -and $empty.Json.first -eq '') 'zonder gebeurtenissen: nul blokkades'
    $broken = Invoke-Control -Part 'window' -RecordInit @{ Events = 'fail' }
    Assert-True ($broken.Json.ok -eq $false -and $broken.Json.reason -eq 'read' -and $broken.Text.Contains('wevtutil qe mislukte')) 'een logboek dat niet te lezen is: ok false'
    foreach ($badSince in '', 'gisteren', '2026-12-25 10:00:00', '2026-12-25T10:00:00') {
        $refused = Invoke-Control -Part 'window' -Since $badSince
        Assert-True ($refused.Json.ok -eq $false -and $refused.Json.reason -eq 'since' -and @($refused.Record.Calls).Count -eq 0) "een begintijd die niet klopt ('$badSince'): niets gelezen"
    }
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 deel window, de toegestane lijst: bij meer dan 8 bestanden eerst per uitgever en per map, de blokkades per beleid (deny en allow) apart geteld en de uitvoer begrensd' -Action {
    $allowEvents = @()
    for ($i = 1; $i -le 12; $i++) {
        $activity = ('00000000-0000-0000-0000-0000000009{0:D2}' -f $i)
        $folder = $(if ($i % 2 -eq 0) { '\WindowsAzure\GuestAgent_2.7.1' } else { '\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows\1.1.19\bin' })
        $allowEvents += (New-Block3077 -Time ('2026-12-25T10:20:{0:D2}.0000000Z' -f $i) -Activity $activity -File ($volume + $folder + '\tool' + $i.ToString('D2') + '.exe') -Policy 'RISE-AppControl-Allow')
        $allowEvents += (New-Publisher3089 -Time ('2026-12-25T10:20:{0:D2}.0000000Z' -f $i) -Activity $activity -Publisher $(if ($i -le 9) { 'Microsoft Corporation' } else { 'Contoso Ltd' }))
    }
    $allowEvents += (New-Block3077 -Time '2026-12-25T10:21:00.0000000Z' -Activity $activity1 -File ($volume + '\Windows\System32\wsl.exe') -Policy 'RISE-AppControl-Deny')
    $run = Invoke-Control -Part 'window' -RecordInit @{ EventsXml = ($allowEvents -join "`n") }
    $json = $run.Json
    Assert-True ($json.ok -eq $true -and $json.blocks -eq 13 -and $json.allowBlocks -eq 12 -and $json.denyBlocks -eq 1 -and $json.distinct -eq 13) "13 blokkades: 12 van de lijst en 1 van de verbodsbasis: $($run.Last)"
    Assert-True ($json.publishers -eq 3 -and $json.folders -eq 3) "drie uitgevers (Microsoft Corporation, Contoso Ltd en onbekend) en drie mappen: $($run.Last)"
    Assert-True ($run.Text.Contains('; deny 1, allow 12)')) 'de kop telt de blokkades per beleid'
    Assert-True ($run.Text.Contains('UITGEVER Microsoft Corporation | 9 bestanden, 9x | bijv. ') -and $run.Text.Contains('UITGEVER Contoso Ltd | 3 bestanden, 3x | bijv. ') -and $run.Text.Contains('UITGEVER - | 1 bestanden, 1x | bijv. wsl.exe')) "de regels per uitgever`n$($run.Text)"
    Assert-True ($run.Text.Contains('MAP \Packages\Plugins | 6 bestanden, 6x | bijv. ') -and $run.Text.Contains('MAP \WindowsAzure\GuestAgent_2.7.1 | 6 bestanden, 6x | bijv. ') -and $run.Text.Contains('MAP \Windows\System32 | 1 bestanden, 1x | bijv. wsl.exe')) "de regels per map`n$($run.Text)"
    Assert-True ($run.Text.Contains('| beleid RISE-AppControl-Allow') -and $run.Text.Contains('| beleid RISE-AppControl-Deny')) 'elke blokkade noemt het beleid dat blokkeerde'
    $publisherLines = @($run.Output | Where-Object { $_ -like 'UITGEVER *' })
    $folderLines = @($run.Output | Where-Object { $_ -like 'MAP *' })
    $index = [array]::IndexOf(@($run.Output), $publisherLines[0])
    Assert-True ($publisherLines.Count -eq 3 -and $folderLines.Count -eq 3 -and $index -lt [array]::IndexOf(@($run.Output), @($run.Output | Where-Object { $_ -like 'BLOK *' })[0])) 'de samenvattingen staan voor de bestanden'
    Assert-True ($run.Chars -lt 3900 -and @($run.Output | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "ASCII en korter dan 4096 tekens ($($run.Chars))"

    # Weinig bestanden (acht of minder): geen samenvattingen, alleen de bestanden zelf, en het veld publishers is 0.
    $few = Invoke-Control -Part 'window'
    Assert-True (@($few.Output | Where-Object { $_ -like 'UITGEVER *' -or $_ -like 'MAP *' }).Count -eq 0 -and $few.Json.publishers -eq 0 -and $few.Json.folders -eq 0 -and $few.Json.denyBlocks -eq 6 -and $few.Json.allowBlocks -eq 0) "weinig bestanden: geen samenvattingen: $($few.Last)"
}

Invoke-ImageTest -Name 'Control-AppControlVariant.ps1: een onbekend deel geeft een regel en een resultaatregel zonder het deel te gebruiken' -Action {
    $run = Invoke-Control -Part 'iets-anders; Remove-Item'
    Assert-True ($run.Last -eq 'RISE-VCONTROL {"ok":false,"part":"iets-anders;Remove-Item","reason":"unknown-part"}' -or $run.Last -match '^RISE-VCONTROL \{"ok":false,"part":"[A-Za-z0-9._-]*","reason":"unknown-part"\}$') "een onbekend deel`n$($run.Last)"
    Assert-Equal 0 @($run.Record.Calls).Count 'er is geen bron aangeroepen'
}

if ($null -ne $windowsPowerShell) {
    # Een waarde als tekst in een script: hashtables, lijsten, getallen, tijden en teksten, zodat de gegevens als letterlijke tekst in een kindproces in Constrained Language Mode komen.
    function ConvertTo-LiteralText {
        param($Value)
        if ($null -eq $Value) { return '$null' }
        if ($Value -is [bool]) { return $(if ($Value) { '$true' } else { '$false' }) }
        if ($Value -is [int]) { return [string] $Value }
        if ($Value -is [datetime]) { return ('[datetime] ''' + $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') + '''') }
        if ($Value -is [hashtable]) {
            $pairs = @()
            foreach ($key in $Value.Keys) { $pairs += ($key + ' = ' + (ConvertTo-LiteralText $Value[$key])) }
            return ('@{ ' + ($pairs -join '; ') + ' }')
        }
        if ($Value -is [array]) { return ('@(' + ((@($Value | ForEach-Object { ConvertTo-LiteralText $_ })) -join ', ') + ')') }
        return ('''' + ([string] $Value).Replace('''', '''''') + '''')
    }

    function Start-Child {
        param([string] $File)
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $File + '"'
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr }
    }

    # Het kindproces voor het controlescript: de variabelen van de pipeline, het register als letterlijke tekst, de nepbronnen als tekst, en met Clm de taalmodus Constrained Language Mode.
    function Invoke-ControlChild {
        param([string] $Work, [string] $Part, [bool] $Clm, [bool] $Real, [hashtable] $RecordInit = @{}, [string] $Since = '2026-12-25T10:00:00Z', [string] $Cip = ($variantRoot + '\enforced\' + $cipName))
        $driver = New-Object System.Collections.Generic.List[string]
        $driver.Add('$ErrorActionPreference = ''Stop''')
        $driver.Add('$RiseVariantPart = ''' + $Part + '''')
        $driver.Add('$RiseVariantSince = ''' + $Since + '''')
        $driver.Add('$RiseVariantCip = ''' + $Cip + '''')
        $driver.Add('$RiseVariantCipSha = ''' + $cipSha + '''')
        if ($Real) {
            $driver.Add('$RiseVariantRoot = ''' + (Join-Path $Work 'rise-variant') + '''')
            $driver.Add('$RiseVariantTaskName = ''RISE-Variant-Test-Absent''')
            $driver.Add('$RiseVariantRestartTaskName = ''RISE-Variant-Test-Absent-Restart''')
            $driver.Add('$RiseVariantObserverTaskName = ''RISE-Variant-Test-Absent-Observer''')
        }
        else {
            $driver.Add('$RiseVariantRoot = ''' + $variantRoot + '''')
            $driver.Add('$RiseVariantTaskName = ''RISE-Variant-Test''')
            $driver.Add('$RiseVariantRestartTaskName = ''RISE-Variant-Test-Restart''')
            $driver.Add('$RiseVariantObserverTaskName = ''RISE-Variant-Test-Observer''')
            $driver.Add('$Record = ' + (ConvertTo-LiteralText (New-ControlRecord -Init $RecordInit)))
            $driver.Add($controlProviderText)
        }
        if ($Clm) { $driver.Add('$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''') }
        $driver.Add('& ''' + $controlScript + '''')
        $file = Join-Path $Work ('driver-control-' + $Part + '-' + [int] $Clm + '-' + [int] $Real + '.ps1')
        [IO.File]::WriteAllText($file, ($driver -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
        return (Start-Child -File $file)
    }

    Invoke-ImageTest -Name 'Constrained Language Mode: elk deel van het controlescript draait met de nepbronnen in een kindproces (Windows PowerShell 5.1) zonder blokkade en geeft dezelfde uitvoer als in FullLanguage' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($part in 'state', 'activate', 'task', 'remove', 'window', 'history', 'knob') {
                $full = Invoke-ControlChild -Work $work -Part $part -Clm $false -Real $false
                $clm = Invoke-ControlChild -Work $work -Part $part -Clm $true -Real $false
                Assert-Equal 0 $full.ExitCode "deel $part : het kindproces slaagt in FullLanguage ($($full.Stderr) $($full.Stdout))"
                Assert-Equal 0 $clm.ExitCode "deel $part : het kindproces slaagt in Constrained Language Mode ($($clm.Stderr) $($clm.Stdout))"
                Assert-True ($clm.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert|is not recognized') "deel $part : geen blokkade van Constrained Language Mode in de uitvoer`n$($clm.Stdout)"
                Assert-True ($clm.Stdout -match "(?m)^VARIANT-CONTROL begin $part" -and $clm.Stdout -match "(?m)^RISE-VCONTROL \{""ok"":true,""part"":""$part""") "deel $part : de uitvoer gaat door tot de resultaatregel`n$($clm.Stdout)"
                if ($part -eq 'state') {
                    Assert-Equal ($full.Stdout -replace 'FullLanguage', 'LANG') ($clm.Stdout -replace 'ConstrainedLanguage', 'LANG') 'deel state: dezelfde uitvoer, behalve de taalmodus'
                    Assert-True ($clm.Stdout.Contains('"lang":"ConstrainedLanguage"')) 'deel state: de taalmodus van de sessie staat in de resultaatregel'
                }
                else {
                    Assert-Equal $full.Stdout $clm.Stdout "deel $part : dezelfde uitvoer als in FullLanguage"
                }
            }
            $window = Invoke-ControlChild -Work $work -Part 'window' -Clm $true -Real $false
            Assert-True ($window.Stdout.Contains('BLOK 2x msbuild.exe | pad <vol>\Windows\Microsoft.NET\Framework64\v4.0.30319\MSBuild.exe | proces cmd.exe | uitgever Microsoft Windows')) 'in Constrained Language Mode groeperen en maskeren de blokkades'
            $state = Invoke-ControlChild -Work $work -Part 'state' -Clm $true -Real $false
            Assert-True ($state.Stdout.Contains('"denyVersion":"1.0.0.1"') -and $state.Stdout.Contains('"boot":"2026-12-25T10:05:00Z"')) 'in Constrained Language Mode zijn de versie en de opstarttijd er'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Control-AppControlVariant.ps1 met de echte standaardbronnen (alleen lezen; activate weigert een pad buiten de map), in FullLanguage en in Constrained Language Mode: elk deel eindigt met een geldige resultaatregel' -Action {
        $work = New-TestWorkspace
        try {
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                foreach ($part in 'state', 'activate', 'task', 'remove', 'window', 'history', 'knob', 'onbekend') {
                    $run = Invoke-ControlChild -Work $work -Part $part -Clm $clmMode -Real $true -Cip 'C:\Windows\Temp\ergens-anders\enforced\x.cip'
                    Assert-Equal 0 $run.ExitCode "$mode, deel ${part}: het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                    Assert-True ($run.Stdout -match "(?m)^VARIANT-CONTROL begin $part\r?$") "$mode, deel ${part}: de eerste regel"
                    Assert-True ($run.Stdout -match "(?m)^RISE-VCONTROL \{""ok"":(true|false),""part"":""$part""") "$mode, deel ${part}: een geldige resultaatregel`n$($run.Stdout)"
                    Assert-True ($run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode') "$mode, deel ${part}: geen blokkade van de taalmode"
                    Assert-True (@($run.Stdout -split "`r?`n" | Where-Object { $_ -cnotmatch '^[\x20-\x7e]*$' }).Count -eq 0) "$mode, deel ${part}: alleen ASCII"
                    Assert-True ($run.Stdout.Length -lt 3900) "$mode, deel ${part}: past in een Run Command ($($run.Stdout.Length) tekens)"
                    if ($part -eq 'state') { Assert-True ($run.Stdout -match '(?m)^TIJD nu ') "$mode : de tijd en de taalmodus geven een regel" }
                    if ($part -eq 'activate') { Assert-True ($run.Stdout.Contains('"reason":"param"')) "$mode : een pad buiten de map wordt geweigerd" }
                    if ($part -eq 'task') { Assert-True ($run.Stdout.Contains('"found":"false"')) "$mode : de taak die er niet is" }
                    if ($part -eq 'remove') { Assert-True ($run.Stdout.Contains('"existed":"false"')) "$mode : een taak die er niet is, wordt niet aangeraakt" }
                    if ($part -eq 'history' -and $run.Stdout.Contains('"ok":true')) { Assert-True ($run.Stdout -match '"enabled":"(true|false)","events":0,') "$mode : het echte logboek van Taakplanner wordt gelezen met de vraag naar een taak die er niet is: geen gebeurtenissen (de vraag en de opdracht van wevtutil kloppen; een machine die het logboek niet mag lezen, geeft ok false)`n$($run.Stdout)" }
                }
            }
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    # De waarnemer (Get-ObserverScript uit het bouwscript) als -EncodedCommand in een kindproces, zoals de taak haar start. De functie komt uit de AST van het bouwscript, zodat de test de echte tekst draait, met een
    # nep-CiTool (een .cmd die JSON afdrukt) en korte tijden; Clm zet de taalmodus van het kindproces op Constrained Language Mode voor de rest van de opdracht.
    function Invoke-ObserverChild {
        param([string] $Work, [string] $Name, [bool] $Clm, [string] $CiTool)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($buildScript, [ref] $tokens, [ref] $errors)
        $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-ObserverScript' }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $log = Join-Path $Work ($Name + '.log')
        $text = Get-ObserverScript -Log $log -Seconds 3 -CiTool $CiTool -PollSeconds 1
        $command = $(if ($Clm) { '$ExecutionContext.SessionState.LanguageMode = "ConstrainedLanguage"' + "`n" + $text } else { $text })
        $info = New-Object System.Diagnostics.ProcessStartInfo
        $info.FileName = $windowsPowerShell.Source
        $info.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEnd()
        $stderr = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        $rows = $(if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log) } else { @() })
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Stdout = $stdout; Stderr = $stderr; Rows = $rows; Text = $text }
    }

    Invoke-ImageTest -Name 'De waarnemer van de herstelknop als -EncodedCommand in een kindproces (Windows PowerShell 5.1), in FullLanguage en in Constrained Language Mode: begin, per peiling een regel met het aantal CiTool-processen en de versies van de beleidsregels van RISE (zonder het beleid van Windows), en einde; een CiTool die niet te lezen is, breekt haar niet af' -Action {
        $work = New-TestWorkspace
        try {
            $fake = Join-Path $work 'CiTool.cmd'
            $json = '{"Policies":[{"FriendlyName":"RISE-AppControl-Deny-Audit","VersionString":"1.0.0.0","IsEnforced":true,"PolicyOptions":["Enabled:Unsigned System Integrity Policy","Enabled:Audit Mode"]},{"FriendlyName":"RISE-AppControl-Allow","VersionString":"2.0.0.1","IsEnforced":true,"PolicyOptions":["Enabled:Unsigned System Integrity Policy"]},{"FriendlyName":"DefaultWindows","VersionString":"10.0.0.0","IsEnforced":true,"PolicyOptions":[]}]}'
            [IO.File]::WriteAllText($fake, ('@echo off' + "`r`n" + 'echo ' + $json + "`r`n"), [Text.Encoding]::ASCII)
            foreach ($clmMode in $false, $true) {
                $mode = $(if ($clmMode) { 'Constrained Language Mode' } else { 'FullLanguage' })
                $run = Invoke-ObserverChild -Work $work -Name ('waarnemer-' + [int] $clmMode) -Clm $clmMode -CiTool $fake
                Assert-Equal 0 $run.ExitCode "$mode : het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
                $stderrText = ([regex]::Replace($run.Stderr, '(?s)#< CLIXML.*', '')).Trim()
                Assert-True ($stderrText -eq '' -and $run.Stdout -notmatch 'Cannot invoke method|supported only on core types|not allowed in this language mode|Cannot convert') "$mode : geen fout en geen blokkade van de taalmodus (de voortgangsmelding van -EncodedCommand op stderr telt niet)`n$($run.Stderr)$($run.Stdout)"
                Assert-True ($run.Rows.Count -ge 4 -and $run.Rows[0] -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z WAARNEMER begin$' -and $run.Rows[$run.Rows.Count - 1] -match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z WAARNEMER einde$') "$mode : begin, peilingen en einde (rijen: $($run.Rows -join ' | '))"
                $polls = @($run.Rows | Where-Object { $_ -like '*POLL*' })
                Assert-True ($polls.Count -ge 2 -and @($polls | Where-Object { $_ -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z POLL citool=0 deny=1\.0\.0\.0/a/True allow=2\.0\.0\.1/g/True lijst-duur=[0-9]+s$' }).Count -eq 0) "$mode : elke peiling noemt CiTool (0 processen), de verbodsbasis (versie, audit, geladen) en de lijst (gehandhaafd): $($polls -join ' | ')"
                Assert-True (-not ($run.Rows -join "`n").Contains('DefaultWindows')) "$mode : het beleid van Windows staat er niet in"
                Assert-True (-not $run.Text.Contains("'") -and @([Text.Encoding]::UTF8.GetBytes($run.Text) | Where-Object { $_ -gt 127 }).Count -eq 0) "$mode : de tekst van de waarnemer heeft geen enkel aanhalingsteken en is ASCII"
                Assert-True ($run.Text.Length -lt 3000) "$mode : de tekst is kort ($($run.Text.Length) tekens)"
            }
            $absentCiTool = Invoke-ObserverChild -Work $work -Name 'waarnemer-zonder-citool' -Clm $false -CiTool (Join-Path $work 'bestaat-niet\CiTool.exe')
            $absentPolls = @($absentCiTool.Rows | Where-Object { $_ -like '*POLL*' })
            Assert-True ($absentCiTool.ExitCode -eq 0 -and $absentPolls.Count -ge 2 -and @($absentPolls | Where-Object { $_ -notmatch ' POLL citool=0 lijst=(NIET-gelezen|fout) lijst-duur=[0-9]+s$' }).Count -eq 0 -and $absentCiTool.Rows[$absentCiTool.Rows.Count - 1] -match 'WAARNEMER einde$') "een CiTool die er niet is: de waarnemer schrijft lijst=NIET-gelezen en gaat door tot het einde ($($absentCiTool.Rows -join ' | '))"
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }

    Invoke-ImageTest -Name 'Build-AppControlVariant.ps1 in Constrained Language Mode: weigert direct met reden language-mode, zonder iets te doen' -Action {
        $work = New-TestWorkspace
        try {
            $driver = @(
                '$ErrorActionPreference = ''Stop'''
                '$RiseVariantChunks = 1'
                '$RiseVariantLength = 10'
                ('$RiseVariantSha256 = ''' + $cipSha + '''')
                '$RiseVariantMinutes = 60'
                ('$RiseVariantRoot = ''' + (Join-Path $work 'rise-variant') + '''')
                '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage'''
                ('& ''' + $buildScript + '''')) -join "`n"
            $file = Join-Path $work 'driver-build-clm.ps1'
            [IO.File]::WriteAllText($file, $driver, (New-Object System.Text.UTF8Encoding($false)))
            $run = Start-Child -File $file
            Assert-Equal 0 $run.ExitCode "het kindproces slaagt ($($run.Stderr) $($run.Stdout))"
            Assert-True ($run.Stdout -match '(?m)^RISE-VARIANT \{"ok":false,"action":"build","reason":"language-mode","detail":""\}\r?$') "de reden is language-mode`n$($run.Stdout)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $work 'rise-variant'))) 'er is niets aangemaakt'
        }
        finally {
            Remove-TestWorkspace -Path $work
        }
    }
}
else {
    'SKIP: powershell.exe ontbreekt; de proeven in Windows PowerShell 5.1 en Constrained Language Mode zijn niet gedraaid.' | Out-Host
}

Write-TestSummary
