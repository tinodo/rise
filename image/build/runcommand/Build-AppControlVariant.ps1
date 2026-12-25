# Build-AppControlVariant.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1 in FullLanguage, alleen ASCII), alleen voor de gehandhaafde variant van mode test
# (postBuild.appControlVariant), alleen op de wegwerp test-VM van de run. De test-VM heeft de beleidsbestanden van het image (auditversies) maar niet de bronnen en de generatoren: de pipeline
# stuurt ze in stukken (runcommand\Write-OverlayChunk.ps1, met de map chunks hieronder als $RiseOverlayStaging) en dit script
#   a. voegt de stukken samen, controleert de lengte en de SHA-256 van het geheel en van elk bestand (alleen RiseAppControlPolicy.psm1 en block-list.json) en pakt ze uit;
#   b. leest met CiTool welke versie de verbodsbasis nu heeft (de auditversie van het image) en maakt met de generator van de repository twee varianten met DEZELFDE beleids-ID: de gehandhaafde
#      variant (versie +1, zonder optie 3) en de herstelvariant (versie +2, mee met optie 3, dus een auditkopie), en compileert ze met ConvertFrom-CIPolicy (de modules van de repository);
#   c. registreert de HERSTELKNOP: een eenmalige taak RISE-Variant-Recovery als SYSTEM over $RiseVariantMinutes minuten (op de klok van de VM) met twee native acties, CiTool.exe --update-policy
#      <herstelvariant> en shutdown.exe /r. Geen script, dus geen probleem met Constrained Language Mode, en beide programma's zijn door Windows ondertekend. De herstelvariant heeft een hogere
#      versie dan de gehandhaafde: CiTool werkt dus een beleid bij en de herstart laadt de auditkopie.
# Het script activeert niets: dat doet Control-AppControlVariant.ps1 (deel activate), nadat de pipeline de herstelknop heeft gezien. De pipeline zet voor dit script $RiseVariantChunks,
# $RiseVariantLength en $RiseVariantSha256 (het pakket) en $RiseVariantMinutes (10 tot en met 90). De tests zetten ook $RiseVariantRoot, $RiseVariantAllowSkeleton, $RiseVariantTaskName en
# $RiseVariantProviders (nepbronnen). De uitvoer is een regel VARIANT <tekst> per stap en de laatste regel
# RISE-VARIANT {"ok":true,"action":"build","activeVersion":"1.0.0.0","enforcedVersion":"1.0.0.1","recoveryVersion":"1.0.0.2","cip":"{ID}.cip",...} of RISE-VARIANT {"ok":false,"reason":"..."}.
# Het script gebruikt .NET-typen (SHA-256, gzip) en weigert daarom in Constrained Language Mode (reason language-mode).
$ErrorActionPreference = 'Stop'
$out = @()
$final = ''
$script:Detail = ''
$known = @('param', 'chunk-missing', 'length', 'sha256', 'format', 'target', 'dubbel', 'file-sha256', 'empty', 'language-mode', 'module', 'deny-not-active', 'version', 'generate', 'mode', 'compile', 'task', 'task-missing')
$allowedNames = @('RiseAppControlPolicy.psm1', 'block-list.json')

function Get-Sha256Text {
    param([byte[]] $Bytes)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($Bytes) } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '')
}

function ConvertTo-Safe {
    param([AllowNull()][string] $Text, [int] $Max = 120)
    $t = [regex]::Replace([string] $Text, '[\r\n\t]+', ' ')
    $t = [regex]::Replace($t, '[^A-Za-z0-9 .,:;()/_=+-]', '?')
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t.Trim()
}

function Format-Utc {
    param([datetime] $Time)
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
}

# De standaardbronnen; de tests vervangen ze met $RiseVariantProviders.
$override = @{}
if (Test-Path variable:RiseVariantProviders) { $override = $RiseVariantProviders }
$script:Default = @{}
$script:Default['Now'] = { Get-Date }
$script:Default['BootTime'] = { (Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction Stop | Select-Object -First 1).LastBootUpTime }
# De actieve beleidsbestanden van CiTool: per beleid de ID (kleine letters, zonder accolades), de naam, de versie, of het geladen is en de opties.
$script:Default['CiToolList'] = {
    $exe = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'CiTool.exe bestaat niet' }
    $lines = @('' | & $exe --list-policies -json 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ('CiTool gaf afsluitcode ' + $LASTEXITCODE) }
    $text = ($lines -join "`n").Trim()
    $brace = $text.IndexOf('{')
    if ($brace -lt 0) { throw 'de uitvoer van CiTool bevat geen JSON' }
    $data = $text.Substring($brace) | ConvertFrom-Json
    $list = @($data | Select-Object -ExpandProperty Policies -ErrorAction SilentlyContinue)
    if ($list.Count -eq 0) { $list = @($data) }
    @($list | ForEach-Object {
            @{ Id = ([regex]::Replace([string] $_.PolicyID, '[{}]', '')).ToLowerInvariant(); Name = [string] $_.FriendlyName; Version = [string] $_.VersionString; Enforced = [string] $_.IsEnforced; Options = @($_.PolicyOptions | ForEach-Object { [string] $_ }) }
        })
}
$script:Default['Compile'] = {
    param($XmlPath, $CipPath)
    $null = ConvertTo-RiseCip -XmlPath $XmlPath -CipPath $CipPath
}
# De herstelknop: een eenmalige taak als SYSTEM met twee native acties (CiTool en shutdown), op het gegeven tijdstip (de klok van de VM).
$script:Default['RegisterTask'] = {
    param($Name, $When, $Executable1, $Arguments1, $Executable2, $Arguments2, $LimitMinutes)
    $first = New-ScheduledTaskAction -Execute $Executable1 -Argument $Arguments1
    $second = New-ScheduledTaskAction -Execute $Executable2 -Argument $Arguments2
    $trigger = New-ScheduledTaskTrigger -Once -At $When
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes $LimitMinutes) -MultipleInstances IgnoreNew
    $null = Register-ScheduledTask -TaskName $Name -Action @($first, $second) -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop
}
$script:Default['TaskInfo'] = {
    param($Name)
    $task = $null
    try { $task = Get-ScheduledTask -TaskName $Name -ErrorAction Stop } catch { $task = $null }
    if ($null -eq $task) { return @{ Found = $false } }
    $next = $null
    try { $next = (Get-ScheduledTaskInfo -TaskName $Name -ErrorAction Stop).NextRunTime } catch { $next = $null }
    @{ Found = $true; State = "$($task.State)"; Next = $next; Actions = @($task.Actions).Count }
}

function Get-Data {
    param([string] $Name, [object[]] $Arguments = @())
    $block = $null
    if ($override.ContainsKey($Name)) { $block = $override[$Name] } else { $block = $script:Default[$Name] }
    if ($null -eq $block) { throw ('bron ' + $Name + ' is onbekend') }
    return (& $block @Arguments)
}

function Stop-Step {
    param([string] $Reason, [string] $Detail = '')
    $script:Detail = $Detail
    throw $Reason
}

try {
    # .NET-typen en de generator mogen niet in Constrained Language Mode (gehandhaafde applicatiecontrole); dan zou dit script halverwege stranden.
    if ("$($ExecutionContext.SessionState.LanguageMode)" -ne 'FullLanguage') { throw 'language-mode' }
    $root = Join-Path $env:SystemRoot 'Temp\rise-variant'
    if (Test-Path variable:RiseVariantRoot) { $root = [string] $RiseVariantRoot }
    $staging = Join-Path $root 'chunks'
    $taskName = 'RISE-Variant-Recovery'
    if (Test-Path variable:RiseVariantTaskName) { $taskName = [string] $RiseVariantTaskName }
    $count = [int] $RiseVariantChunks
    $expectedLength = [int] $RiseVariantLength
    $expectedSha = [string] $RiseVariantSha256
    $minutes = [int] $RiseVariantMinutes
    if ($count -lt 1 -or $count -gt 99 -or $expectedSha -notmatch '^[0-9a-f]{64}$' -or $minutes -lt 10 -or $minutes -gt 90 -or $taskName -notmatch '^[A-Za-z0-9-]{3,40}$') { throw 'param' }

    # a. De stukken samenvoegen en alles controleren, dan pas uitpakken.
    $builder = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $count; $i++) {
        $chunkFile = Join-Path $staging ('chunk-{0:D4}.txt' -f $i)
        if (-not (Test-Path -LiteralPath $chunkFile)) { throw 'chunk-missing' }
        [void] $builder.Append([System.IO.File]::ReadAllText($chunkFile, [System.Text.Encoding]::ASCII))
    }
    $text = $builder.ToString()
    if ($text.Length -ne $expectedLength) { throw 'length' }
    if ((Get-Sha256Text -Bytes ([System.Text.Encoding]::ASCII.GetBytes($text))) -ne $expectedSha) { throw 'sha256' }
    $items = New-Object System.Collections.Generic.List[object]
    $seen = @{}
    foreach ($entry in $text.Split('~')) {
        if ($entry.Length -eq 0) { continue }
        $fields = $entry.Split('|')
        if ($fields.Count -ne 4) { throw 'format' }
        if ($allowedNames -notcontains $fields[0]) { throw 'target' }
        if ($seen.ContainsKey($fields[0])) { throw 'dubbel' }
        $seen[$fields[0]] = $true
        if ($fields[1] -notmatch '^[0-9a-f]{64}$' -or $fields[2] -notmatch '^[0-9]{1,8}$') { throw 'format' }
        $compressed = [System.Convert]::FromBase64String($fields[3])
        $memory = New-Object System.IO.MemoryStream(, $compressed)
        $gzip = New-Object System.IO.Compression.GZipStream($memory, [System.IO.Compression.CompressionMode]::Decompress)
        $decoded = New-Object System.IO.MemoryStream
        try { $gzip.CopyTo($decoded) } finally { $gzip.Dispose(); $memory.Dispose() }
        $bytes = $decoded.ToArray()
        if ($bytes.Length -ne [int] $fields[2] -or (Get-Sha256Text -Bytes $bytes) -ne $fields[1]) { throw 'file-sha256' }
        $items.Add(@{ Name = $fields[0]; Bytes = $bytes })
    }
    if ($items.Count -ne $allowedNames.Count) { throw 'empty' }
    foreach ($folder in 'src', 'enforced', 'recovery') {
        $path = Join-Path $root $folder
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
        [void] [System.IO.Directory]::CreateDirectory($path)
    }
    foreach ($item in $items) { [System.IO.File]::WriteAllBytes((Join-Path (Join-Path $root 'src') $item.Name), $item.Bytes) }
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    $out += ('VARIANT bronnen: ' + $items.Count + ' bestanden, lengte en SHA-256 van het geheel en van elk bestand kloppen')

    # b. De modules van de repository, de actieve verbodsbasis en de twee varianten.
    $module = Join-Path (Join-Path $root 'src') 'RiseAppControlPolicy.psm1'
    $blockList = Join-Path (Join-Path $root 'src') 'block-list.json'
    try { Import-Module -Name $module -Force -DisableNameChecking -ErrorAction Stop } catch { Stop-Step 'module' (ConvertTo-Safe $_.Exception.Message) }
    $denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D').ToLowerInvariant()
    $denyIdText = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B').ToUpperInvariant()
    $allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D').ToLowerInvariant()
    $active = @(Get-Data -Name 'CiToolList')
    $deny = @($active | Where-Object { [string] $_.Id -eq $denyId }) | Select-Object -First 1
    $allow = @($active | Where-Object { [string] $_.Id -eq $allowId }) | Select-Object -First 1
    if ($null -eq $deny) { Stop-Step 'deny-not-active' 'de verbodsbasis van het image is niet actief' }
    $activeVersion = $null
    if (-not [version]::TryParse([string] $deny.Version, [ref] $activeVersion)) { Stop-Step 'version' ('onleesbare versie ' + (ConvertTo-Safe ([string] $deny.Version) 20)) }
    $revision = [Math]::Max(0, [int] $activeVersion.Revision)
    $baseBuild = [Math]::Max(0, [int] $activeVersion.Build)
    $enforcedVersion = [version]::new($activeVersion.Major, $activeVersion.Minor, $baseBuild, ($revision + 1))
    $recoveryVersion = [version]::new($activeVersion.Major, $activeVersion.Minor, $baseBuild, ($revision + 2))
    $activeAudit = (@($deny.Options | Where-Object { ([string] $_).Trim() -ieq 'Enabled:Audit Mode' }).Count -gt 0)
    $allowVersion = 'onbekend'
    if ($null -ne $allow) { $allowVersion = [string] $allow.Version }
    $out += ('VARIANT actief: verbodsbasis versie ' + $activeVersion.ToString() + ' (' + $(if ($activeAudit) { 'audit' } else { 'gehandhaafd' }) + ', geladen ' + (ConvertTo-Safe ([string] $deny.Enforced) 8) + '), toegestane lijst versie ' + (ConvertTo-Safe $allowVersion 20))

    $skeleton = @{}
    if (Test-Path variable:RiseVariantAllowSkeleton) { if ([bool] $RiseVariantAllowSkeleton) { $skeleton = @{ AllowSkeleton = $true } } }
    $enforcedXml = Join-Path (Join-Path $root 'enforced') 'deny.xml'
    $recoveryXml = Join-Path (Join-Path $root 'recovery') 'deny.xml'
    $denyRules = 0
    try {
        $made = New-RiseAppControlDenyPolicy -OutputPath $enforcedXml -BlockListPath $blockList -Version $enforcedVersion.ToString() @skeleton
        $denyRules = [int] $made.DenyRules
        $null = New-RiseAppControlDenyPolicy -OutputPath $recoveryXml -BlockListPath $blockList -Audit -Version $recoveryVersion.ToString() @skeleton
    }
    catch { Stop-Step 'generate' (ConvertTo-Safe $_.Exception.Message) }
    $enforcedMode = @(Test-RiseAppControlPolicyMode -Path $enforcedXml)[0]
    $recoveryMode = @(Test-RiseAppControlPolicyMode -Path $recoveryXml)[0]
    if ($enforcedMode.Mode -cne 'enforced' -or $recoveryMode.Mode -cne 'audit') { Stop-Step 'mode' ('gehandhaafd: ' + $enforcedMode.Mode + ', herstel: ' + $recoveryMode.Mode) }
    $out += ('VARIANT beleid: gehandhaafd versie ' + $enforcedVersion.ToString() + ' (opties ' + (@($enforcedMode.Options) -join ',') + '), herstel versie ' + $recoveryVersion.ToString() + ' (opties ' + (@($recoveryMode.Options) -join ',') + '), ' + $denyRules + ' verbodsregels')
    $cipName = $denyIdText + '.cip'
    $enforcedCip = Join-Path (Join-Path $root 'enforced') $cipName
    $recoveryCip = Join-Path (Join-Path $root 'recovery') $cipName
    try {
        Get-Data -Name 'Compile' -Arguments @($enforcedXml, $enforcedCip)
        Get-Data -Name 'Compile' -Arguments @($recoveryXml, $recoveryCip)
    }
    catch { Stop-Step 'compile' (ConvertTo-Safe $_.Exception.Message) }
    $enforcedSha = Get-Sha256Text -Bytes ([System.IO.File]::ReadAllBytes($enforcedCip))
    $recoverySha = Get-Sha256Text -Bytes ([System.IO.File]::ReadAllBytes($recoveryCip))
    $out += ('VARIANT gecompileerd: gehandhaafd ' + (Get-Item -LiteralPath $enforcedCip).Length + ' bytes sha256 ' + $enforcedSha.Substring(0, 12) + ', herstel ' + (Get-Item -LiteralPath $recoveryCip).Length + ' bytes sha256 ' + $recoverySha.Substring(0, 12))

    # c. De herstelknop: de taak met twee native acties.
    $now = Get-Date
    $read = Get-Data -Name 'Now'
    if ($read -is [datetime]) { $now = $read }
    $when = $now.AddMinutes($minutes)
    $ciTool = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    $shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
    try {
        Get-Data -Name 'RegisterTask' -Arguments @($taskName, $when, $ciTool, ('--update-policy "' + $recoveryCip + '"'), $shutdown, '/r /f /t 10 /c "RISE herstelknop"', 10)
    }
    catch { Stop-Step 'task' (ConvertTo-Safe $_.Exception.Message) }
    $info = Get-Data -Name 'TaskInfo' -Arguments @($taskName)
    if (-not $info.Found) { Stop-Step 'task-missing' 'de taak is er na het registreren niet' }
    $boot = $null
    try { $boot = Get-Data -Name 'BootTime' } catch { $boot = $null }
    $out += ('VARIANT herstelknop ' + $taskName + ': ' + $minutes + ' minuten na ' + $now.ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) + ' op de klok van de VM (UTC ' + (Format-Utc $when) + '), acties CiTool --update-policy (herstelvariant) en shutdown /r')
    $final = 'RISE-VARIANT {"ok":true,"action":"build","activeVersion":"' + $activeVersion.ToString() + '","activeAudit":' + $activeAudit.ToString().ToLowerInvariant() + ',"allowVersion":"' + (ConvertTo-Safe $allowVersion 20) + '","enforcedVersion":"' + $enforcedVersion.ToString() + '","recoveryVersion":"' + $recoveryVersion.ToString() + '","cip":"' + $cipName + '","enforcedSha":"' + $enforcedSha + '","recoverySha":"' + $recoverySha + '","denyRules":' + $denyRules + ',"minutes":' + $minutes + ',"nowUtc":"' + (Format-Utc $now) + '","fireUtc":"' + (Format-Utc $when) + '","bootUtc":"' + $(if ($boot -is [datetime]) { Format-Utc $boot } else { '' }) + '","task":"' + $taskName + '"}'
}
catch {
    $reason = 'error'
    if ($known -contains "$($_.Exception.Message)") { $reason = "$($_.Exception.Message)" }
    $detail = [string] $script:Detail
    if ($reason -eq 'error') { $detail = ConvertTo-Safe $_.Exception.Message }
    $final = 'RISE-VARIANT {"ok":false,"action":"build","reason":"' + $reason + '","detail":"' + $detail + '"}'
}
foreach ($line in $out) { Write-Output $line }
Write-Output $final
