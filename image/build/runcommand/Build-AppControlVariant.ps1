# Build-AppControlVariant.ps1 - draait met Run Command op de test-VM (SYSTEM, Windows PowerShell 5.1 in FullLanguage, alleen ASCII), alleen voor de gehandhaafde variant van mode test
# (postBuild.appControlVariant), alleen op de wegwerp test-VM van de run. De test-VM heeft de beleidsbestanden van het image (auditversies) maar niet de bronnen en de generatoren: de pipeline
# stuurt ze in stukken (runcommand\Write-OverlayChunk.ps1, met de map chunks hieronder als $RiseOverlayStaging) en dit script
#   a. voegt de stukken samen, controleert de lengte en de SHA-256 van het geheel en van elk bestand (alleen RiseAppControlPolicy.psm1, block-list.json voor de verbodsbasis en
#      platform-signers.json voor de toegestane lijst) en pakt ze uit;
#   b. leest met CiTool welke versie het beleid nu heeft (de auditversie van het image) en maakt met de generator van de repository per gevraagd beleid twee varianten met DEZELFDE beleids-ID: de
#      gehandhaafde variant (versie +1, zonder optie 3) en de herstelvariant (versie +2, mee met optie 3, dus een auditkopie), en compileert ze met ConvertFrom-CIPolicy (de modules van de repository).
#      $RiseVariantPolicies zegt welke: deny (de verbodsbasis), allow (de toegestane lijst) of both. De toegestane lijst wordt gebouwd met de RISE-bestanden die op deze VM staan (C:\RISE\bin, probe.ps1
#      en de shell, op hash) en met -AllowUnresolvedPlatformSigners: de platformonderdelen met status 'niet vastgesteld' in platform-signers.json blijven er bewust buiten (sinds #131 zijn de gastagent, de handlers en de AVD-onderdelen vastgesteld:
#      pad-regels, ondertekenaars of 'gedekt') en de proef is juist om te zien wat een gehandhaafde lijst blokkeert. Een beleid dat al gehandhaafd is, wordt overgeslagen (skipped);
#   c. registreert de HERSTELKNOP: DRIE eenmalige taken als SYSTEM, alle op hetzelfde tijdstip over $RiseVariantMinutes minuten (op de klok van de VM). De herstart wacht niet op CiTool, want in de proef van
#      26 december 2026 keerde CiTool.exe --update-policy in een taak met meerdere acties niet terug (Taakplanner brak de taak na de tijdslimiet van 10 minuten af en actie 2, de herstart, begon nooit;
#      Taakplanner voert de acties van een taak na elkaar uit: Microsoft Learn, Task Actions, 2025-04-15):
#        RISE-Variant-Recovery  alleen de native acties CiTool.exe --update-policy <herstelvariant>, een per beleid;
#        RISE-Variant-Restart   shutdown.exe /r /f /t $RiseVariantRestartSeconds (30 tot en met 600, standaard 120): de herstart is gepland op het tijdstip van de knop plus die vertraging, los van CiTool;
#        RISE-Variant-Observer  alleen als $RiseVariantObserve niet 0 is: 30 seconden voor het tijdstip van de knop een PowerShell-opdracht (-EncodedCommand, alleen cmdlets: ze werkt ook in Constrained
#                               Language Mode) die elke 10 seconden in knob.log (onder de map van de variant) schrijft of CiTool.exe nog draait en welke versie van de beleidsregels van RISE CiTool --list-policies meldt,
#                               zodat te zien is wanneer de herstelversie actief werd. Een meetinstrument: de knop werkt zonder, en mislukt het plaatsen ervan, dan gaat de bouw door.
#      De herstelvariant heeft een hogere versie dan de gehandhaafde: CiTool werkt dus een beleid bij en de herstart laadt de auditkopie. Een herstart zonder dat CiTool het beleid terugzette is beter dan geen
#      herstart: de pipeline meldt dat dan als 'herstart zonder herstelbeleid'. Voor het registreren zet het script de geschiedenis van Taakplanner aan (het logboek Microsoft-Windows-TaskScheduler/Operational):
#      Windows legt dan zelf van elke actie vast wanneer ze begon en met welke afsluitcode ze eindigde (Control-AppControlVariant.ps1, deel history). Lukt dat aanzetten niet, dan staat het in de uitvoer
#      ('history' false) en gaat de bouw gewoon door.
# Het script activeert niets: dat doet Control-AppControlVariant.ps1 (deel activate), nadat de pipeline de herstelknop heeft gezien. De pipeline zet voor dit script $RiseVariantChunks,
# $RiseVariantLength en $RiseVariantSha256 (het pakket), $RiseVariantPolicies en $RiseVariantMinutes (3 tot en met 90; de variant gebruikt er minstens 20, de proef van de herstelknop 4), en
# $RiseVariantRestartSeconds en $RiseVariantObserve. De tests zetten ook $RiseVariantRoot, $RiseVariantAllowSkeleton, $RiseVariantTaskName, $RiseVariantRestartTaskName, $RiseVariantObserverTaskName
# en $RiseVariantProviders (nepbronnen). De uitvoer is een regel VARIANT <tekst> per stap en de laatste regel
# RISE-VARIANT {"ok":true,"action":"build","policies":"deny,allow","minutes":60,...,"deny":{"activeVersion":"1.0.0.0","enforcedVersion":"1.0.0.1","recoveryVersion":"1.0.0.2","cip":"{ID}.cip",...},
# "allow":{...}} of RISE-VARIANT {"ok":false,"reason":"..."}.
# Het script gebruikt .NET-typen (SHA-256, gzip) en weigert daarom in Constrained Language Mode (reason language-mode).
$ErrorActionPreference = 'Stop'
$out = @()
$final = ''
$script:Detail = ''
$known = @('param', 'chunk-missing', 'length', 'sha256', 'format', 'target', 'dubbel', 'file-sha256', 'empty', 'language-mode', 'module', 'deny-not-active', 'allow-not-active', 'nothing-to-do', 'inventory', 'version', 'generate', 'mode', 'compile', 'task', 'task-missing')
$allowedNames = @('RiseAppControlPolicy.psm1', 'block-list.json', 'platform-signers.json')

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

# De tekst van de waarnemer van de herstelknop: een PowerShell-opdracht met alleen cmdlets (dus ook in Constrained Language Mode) en zonder enkel aanhalingsteken, zodat ze hieronder in tekst met enkele
# aanhalingstekens past. Ze schrijft elke 10 seconden een regel in het logboek: of CiTool.exe nog draait en wat CiTool --list-policies meldt voor de beleidsregels van RISE (versie, a = audit of g = gehandhaafd,
# en of het geladen is), met de duur van die aanroep. Een aanroep die niet terugkeert, laat het logboek stilvallen: ook dat is dan te zien. Ze verandert niets aan de VM.
function Get-ObserverScript {
    param([string] $Log, [int] $Seconds, [string] $CiTool, [int] $PollSeconds = 10)
    $lines = @(
        '$ErrorActionPreference = "SilentlyContinue"'
        ('$log = "' + $Log + '"')
        ('$end = (Get-Date).AddSeconds(' + $Seconds + ')')
        ('$exe = "' + $CiTool + '"')
        'function Write-Knob { param([string] $Text) Add-Content -LiteralPath $log -Value ((Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ss") + "Z " + $Text) }'
        'Write-Knob "WAARNEMER begin"'
        'while ((Get-Date) -lt $end) {'
        '$started = Get-Date'
        '$n = @(Get-Process -Name "CiTool").Count'
        '$text = " lijst=NIET-gelezen"'
        'try {'
        '$raw = @("" | & $exe --list-policies -json 2>&1 | ForEach-Object { [string] $_ })'
        '$joined = $raw -join "`n"'
        '$brace = $joined.IndexOf("{")'
        'if ($brace -ge 0) {'
        '$data = $joined.Substring($brace) | ConvertFrom-Json'
        '$list = @($data | Select-Object -ExpandProperty Policies -ErrorAction SilentlyContinue)'
        'if ($list.Count -eq 0) { $list = @($data) }'
        '$text = ""'
        'foreach ($p in $list) {'
        '$name = [string] $p.FriendlyName'
        '$role = ""'
        'if ($name -like "RISE-AppControl-Deny*") { $role = "deny" }'
        'if ($name -like "RISE-AppControl-Allow*") { $role = "allow" }'
        'if ($role -eq "") { continue }'
        '$audit = "g"'
        'foreach ($o in @($p.PolicyOptions)) { if (([string] $o).Trim() -ieq "Enabled:Audit Mode") { $audit = "a" } }'
        '$text = $text + " " + $role + "=" + [string] $p.VersionString + "/" + $audit + "/" + [string] $p.IsEnforced'
        '}'
        'if ($text -eq "") { $text = " geen-beleid-van-RISE" }'
        '}'
        '} catch { $text = " lijst=fout" }'
        '$seconds = [int] ((Get-Date) - $started).TotalSeconds'
        'Write-Knob ("POLL citool=" + $n + $text + " lijst-duur=" + $seconds + "s")'
        ('Start-Sleep -Seconds ' + $PollSeconds)
        '}'
        'Write-Knob "WAARNEMER einde"'
    )
    return ($lines -join "`n")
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
# De herstelknop: een eenmalige taak als SYSTEM met native acties (CiTool per beleid, daarna shutdown), op het gegeven tijdstip (de klok van de VM). $Actions is een lijst van @{ Exe; Args }.
$script:Default['RegisterTask'] = {
    param($Name, $When, $Actions, $LimitMinutes)
    $actionList = @()
    foreach ($item in @($Actions)) { $actionList += (New-ScheduledTaskAction -Execute ([string] $item.Exe) -Argument ([string] $item.Args)) }
    $trigger = New-ScheduledTaskTrigger -Once -At $When
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes $LimitMinutes) -MultipleInstances IgnoreNew
    $null = Register-ScheduledTask -TaskName $Name -Action $actionList -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop
}
# De geschiedenis van Taakplanner aanzetten (het logboek Microsoft-Windows-TaskScheduler/Operational staat standaard uit): Windows legt dan van elke actie van de herstelknop vast wanneer ze begon en met welke afsluitcode ze
# eindigde. Het programma is wevtutil.exe (native); Enabled is wat wevtutil gl daarna meldt, niet wat sl zei.
$script:Default['EnableHistory'] = {
    $wevtutil = Join-Path $env:SystemRoot 'System32\wevtutil.exe'
    if (-not (Test-Path -LiteralPath $wevtutil -PathType Leaf)) { throw 'wevtutil.exe bestaat niet' }
    $null = @(& $wevtutil sl 'Microsoft-Windows-TaskScheduler/Operational' /e:true 2>&1)
    $code = [int] $LASTEXITCODE
    $text = (@(& $wevtutil gl 'Microsoft-Windows-TaskScheduler/Operational' 2>&1 | ForEach-Object { "$_" }) -join "`n")
    @{ Enabled = [regex]::IsMatch($text, '(?im)^\s*enabled:\s*true\s*$'); Detail = ('wevtutil sl gaf afsluitcode ' + $code) }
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
# De RISE-bestanden die de toegestane lijst op hash toestaat, zoals Build-Policy.ps1 ze neemt: de scripts en modules onder bin, probe.ps1 en de shell. $RiseRoot en $ShellExe zijn de plekken op deze VM.
$script:Default['RiseFiles'] = {
    param($RiseRoot, $ShellExe)
    $files = @()
    $binFolder = Join-Path $RiseRoot 'bin'
    if (Test-Path -LiteralPath $binFolder -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $binFolder -Recurse -File)) {
            if (@('.ps1', '.psm1', '.psd1') -contains $file.Extension.ToLowerInvariant()) { $files += $file.FullName }
        }
    }
    $probe = Join-Path $RiseRoot 'probe.ps1'
    if (Test-Path -LiteralPath $probe -PathType Leaf) { $files += $probe }
    if (Test-Path -LiteralPath $ShellExe -PathType Leaf) { $files += $ShellExe }
    @($files)
}
$script:Default['RiseInventory'] = {
    param($Files)
    Get-RiseCiFileInventory -Files @($Files) -Level Hash -IncludeScripts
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
    $restartName = 'RISE-Variant-Restart'
    if (Test-Path variable:RiseVariantRestartTaskName) { $restartName = [string] $RiseVariantRestartTaskName }
    $observerName = 'RISE-Variant-Observer'
    if (Test-Path variable:RiseVariantObserverTaskName) { $observerName = [string] $RiseVariantObserverTaskName }
    $restartSeconds = 120
    if (Test-Path variable:RiseVariantRestartSeconds) { $restartSeconds = [int] $RiseVariantRestartSeconds }
    $observe = $true
    if (Test-Path variable:RiseVariantObserve) { $observe = ([int] $RiseVariantObserve -ne 0) }
    $count = [int] $RiseVariantChunks
    $expectedLength = [int] $RiseVariantLength
    $expectedSha = [string] $RiseVariantSha256
    $minutes = [int] $RiseVariantMinutes
    $policies = 'deny'
    if (Test-Path variable:RiseVariantPolicies) { $policies = [string] $RiseVariantPolicies }
    if ($count -lt 1 -or $count -gt 99 -or $expectedSha -notmatch '^[0-9a-f]{64}$' -or $minutes -lt 3 -or $minutes -gt 90 -or $taskName -notmatch '^[A-Za-z0-9-]{3,40}$') { throw 'param' }
    if ($restartSeconds -lt 30 -or $restartSeconds -gt 600 -or $restartName -notmatch '^[A-Za-z0-9-]{3,40}$' -or $observerName -notmatch '^[A-Za-z0-9-]{3,40}$') { throw 'param' }
    if (@($taskName, $restartName, $observerName | Select-Object -Unique).Count -ne 3) { throw 'param' }
    if (@('deny', 'allow', 'both') -cnotcontains $policies) { throw 'param' }
    $wantDeny = ($policies -ceq 'deny' -or $policies -ceq 'both')
    $wantAllow = ($policies -ceq 'allow' -or $policies -ceq 'both')
    $required = @('RiseAppControlPolicy.psm1')
    if ($wantDeny) { $required += 'block-list.json' }
    if ($wantAllow) { $required += 'platform-signers.json' }
    $riseRoot = 'C:\RISE'
    if (Test-Path variable:RiseVariantRiseRoot) { $riseRoot = [string] $RiseVariantRiseRoot }
    $shellExe = Join-Path (Join-Path $(if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }) 'RISE\Shell') 'RiseShell.exe'
    if (Test-Path variable:RiseVariantShellExe) { $shellExe = [string] $RiseVariantShellExe }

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
    # Precies de bestanden die de gevraagde beleidsregels nodig hebben: een ontbrekend bestand is empty, een bestand dat erbij hoort maar niet gevraagd is target.
    foreach ($name in $required) { if (-not $seen.ContainsKey($name)) { throw 'empty' } }
    foreach ($name in @($seen.Keys)) { if ($required -notcontains $name) { throw 'target' } }
    foreach ($folder in 'src', 'enforced', 'recovery') {
        $path = Join-Path $root $folder
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Recurse -Force }
        [void] [System.IO.Directory]::CreateDirectory($path)
    }
    foreach ($item in $items) { [System.IO.File]::WriteAllBytes((Join-Path (Join-Path $root 'src') $item.Name), $item.Bytes) }
    Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue
    $out += ('VARIANT bronnen: ' + $items.Count + ' bestanden, lengte en SHA-256 van het geheel en van elk bestand kloppen; gevraagd: ' + $policies)

    # b. De modules van de repository, de actieve beleidsbestanden en per gevraagd beleid twee varianten.
    $module = Join-Path (Join-Path $root 'src') 'RiseAppControlPolicy.psm1'
    $blockList = Join-Path (Join-Path $root 'src') 'block-list.json'
    $platformSigners = Join-Path (Join-Path $root 'src') 'platform-signers.json'
    try { Import-Module -Name $module -Force -DisableNameChecking -ErrorAction Stop } catch { Stop-Step 'module' (ConvertTo-Safe $_.Exception.Message) }
    $denyId = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('D').ToLowerInvariant()
    $denyIdText = (Get-RiseAppControlPolicyId -Role DenyBase).ToString('B').ToUpperInvariant()
    $allowId = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('D').ToLowerInvariant()
    $allowIdText = (Get-RiseAppControlPolicyId -Role AllowBase).ToString('B').ToUpperInvariant()
    $active = @(Get-Data -Name 'CiToolList')
    $denyActive = @($active | Where-Object { [string] $_.Id -eq $denyId }) | Select-Object -First 1
    $allowActive = @($active | Where-Object { [string] $_.Id -eq $allowId }) | Select-Object -First 1
    if ($null -ne $denyActive) { $out += ('VARIANT actief: verbodsbasis versie ' + (ConvertTo-Safe ([string] $denyActive.Version) 20) + ' (' + $(if (@($denyActive.Options | Where-Object { ([string] $_).Trim() -ieq 'Enabled:Audit Mode' }).Count -gt 0) { 'audit' } else { 'gehandhaafd' }) + ', geladen ' + (ConvertTo-Safe ([string] $denyActive.Enforced) 8) + ')') }
    if ($null -ne $allowActive) { $out += ('VARIANT actief: toegestane lijst versie ' + (ConvertTo-Safe ([string] $allowActive.Version) 20) + ' (' + $(if (@($allowActive.Options | Where-Object { ([string] $_).Trim() -ieq 'Enabled:Audit Mode' }).Count -gt 0) { 'audit' } else { 'gehandhaafd' }) + ', geladen ' + (ConvertTo-Safe ([string] $allowActive.Enforced) 8) + ')') }

    # Per beleid: de actieve versie (+1 gehandhaafd, +2 herstel). Een beleid dat al gehandhaafd is, hoeft niet vervangen te worden. Staat geen van de gevraagde beleidsregels in audit, dan is er niets te doen.
    $roles = New-Object System.Collections.Generic.List[object]
    $skipped = @()
    foreach ($roleName in 'deny', 'allow') {
        if (($roleName -ceq 'deny' -and -not $wantDeny) -or ($roleName -ceq 'allow' -and -not $wantAllow)) { continue }
        $current = $(if ($roleName -ceq 'deny') { $denyActive } else { $allowActive })
        if ($null -eq $current) { Stop-Step ($roleName + '-not-active') ('de ' + $(if ($roleName -ceq 'deny') { 'verbodsbasis' } else { 'toegestane lijst' }) + ' van het image is niet actief') }
        $activeVersion = $null
        if (-not [version]::TryParse([string] $current.Version, [ref] $activeVersion)) { Stop-Step 'version' ('onleesbare versie van ' + $roleName + ': ' + (ConvertTo-Safe ([string] $current.Version) 20)) }
        $isAudit = (@($current.Options | Where-Object { ([string] $_).Trim() -ieq 'Enabled:Audit Mode' }).Count -gt 0)
        if (-not $isAudit) { $skipped += ($roleName + ':al-gehandhaafd'); continue }
        $revision = [Math]::Max(0, [int] $activeVersion.Revision)
        $baseBuild = [Math]::Max(0, [int] $activeVersion.Build)
        [void] $roles.Add(@{
                Role = $roleName
                ActiveVersion = $activeVersion
                EnforcedVersion = [version]::new($activeVersion.Major, $activeVersion.Minor, $baseBuild, ($revision + 1))
                RecoveryVersion = [version]::new($activeVersion.Major, $activeVersion.Minor, $baseBuild, ($revision + 2))
                IdText = $(if ($roleName -ceq 'deny') { $denyIdText } else { $allowIdText })
                Rules = 0
                PathRules = 0
                Unresolved = ''
            })
    }
    if ($roles.Count -eq 0) { Stop-Step 'nothing-to-do' ('geen van de gevraagde beleidsregels staat in audit: ' + ($skipped -join ', ')) }

    $skeleton = @{}
    if (Test-Path variable:RiseVariantAllowSkeleton) { if ([bool] $RiseVariantAllowSkeleton) { $skeleton = @{ AllowSkeleton = $true } } }
    $inventory = $null
    foreach ($role in $roles) {
        $enforcedXml = Join-Path (Join-Path $root 'enforced') ($role.Role + '.xml')
        $recoveryXml = Join-Path (Join-Path $root 'recovery') ($role.Role + '.xml')
        try {
            if ($role.Role -ceq 'deny') {
                $made = New-RiseAppControlDenyPolicy -OutputPath $enforcedXml -BlockListPath $blockList -Version $role.EnforcedVersion.ToString() @skeleton
                $role.Rules = [int] $made.DenyRules
                $null = New-RiseAppControlDenyPolicy -OutputPath $recoveryXml -BlockListPath $blockList -Audit -Version $role.RecoveryVersion.ToString() @skeleton
            }
            else {
                if ($null -eq $inventory) {
                    $riseFiles = @(Get-Data -Name 'RiseFiles' -Arguments @($riseRoot, $shellExe))
                    if ($riseFiles.Count -eq 0) { Stop-Step 'inventory' ('geen RISE-bestanden gevonden onder ' + (ConvertTo-Safe $riseRoot 60)) }
                    $inventory = Get-Data -Name 'RiseInventory' -Arguments @(, $riseFiles)
                    $out += ('VARIANT RISE-bestanden op hash voor de toegestane lijst: ' + $riseFiles.Count)
                }
                $made = New-RiseAppControlAllowPolicy -OutputPath $enforcedXml -RiseFileInventory $inventory -PlatformSignersPath $platformSigners -AllowUnresolvedPlatformSigners -Version $role.EnforcedVersion.ToString() @skeleton
                # Het aantal pad-regels (platform-signers.json, veld paths; sinds #131) telt mee in de regels; een generator van een oudere commit kent PathRules niet en geeft dan 0.
                $pathValue = @($made | Select-Object -ExpandProperty 'PathRules' -ErrorAction SilentlyContinue)
                if ($pathValue.Count -gt 0) { $role.PathRules = [int] $pathValue[0] }
                $role.Rules = [int] $made.HashRules + [int] $made.SignerRules + [int] $role.PathRules
                $role.Unresolved = (@($made.PlatformSignersUnresolved | ForEach-Object { ConvertTo-Safe ([string] $_) 40 }) -join ',')
                $null = New-RiseAppControlAllowPolicy -OutputPath $recoveryXml -Audit -RiseFileInventory $inventory -PlatformSignersPath $platformSigners -AllowUnresolvedPlatformSigners -Version $role.RecoveryVersion.ToString() @skeleton
            }
        }
        catch {
            if ("$($_.Exception.Message)" -in $known) { throw }
            Stop-Step 'generate' ($role.Role + ': ' + (ConvertTo-Safe $_.Exception.Message))
        }
        $enforcedMode = @(Test-RiseAppControlPolicyMode -Path $enforcedXml)[0]
        $recoveryMode = @(Test-RiseAppControlPolicyMode -Path $recoveryXml)[0]
        if ($enforcedMode.Mode -cne 'enforced' -or $recoveryMode.Mode -cne 'audit') { Stop-Step 'mode' ($role.Role + ' gehandhaafd: ' + $enforcedMode.Mode + ', herstel: ' + $recoveryMode.Mode) }
        $out += ('VARIANT beleid ' + $role.Role + ': gehandhaafd versie ' + $role.EnforcedVersion.ToString() + ' (opties ' + (@($enforcedMode.Options) -join ',') + '), herstel versie ' + $role.RecoveryVersion.ToString() + ' (opties ' + (@($recoveryMode.Options) -join ',') + '), ' + $role.Rules + ' regels' + $(if ($role.Role -ceq 'allow') { ' (waarvan ' + $role.PathRules + ' pad-regels)' } else { '' }) + $(if ($role.Unresolved) { ', platformonderdelen met status niet vastgesteld: ' + $role.Unresolved } else { '' }))
        $cipName = $role.IdText + '.cip'
        $role.Cip = $cipName
        $role.EnforcedCip = Join-Path (Join-Path $root 'enforced') $cipName
        $role.RecoveryCip = Join-Path (Join-Path $root 'recovery') $cipName
        try {
            Get-Data -Name 'Compile' -Arguments @($enforcedXml, $role.EnforcedCip)
            Get-Data -Name 'Compile' -Arguments @($recoveryXml, $role.RecoveryCip)
        }
        catch { Stop-Step 'compile' ($role.Role + ': ' + (ConvertTo-Safe $_.Exception.Message)) }
        $role.EnforcedSha = Get-Sha256Text -Bytes ([System.IO.File]::ReadAllBytes($role.EnforcedCip))
        $role.RecoverySha = Get-Sha256Text -Bytes ([System.IO.File]::ReadAllBytes($role.RecoveryCip))
        $out += ('VARIANT gecompileerd ' + $role.Role + ': gehandhaafd ' + (Get-Item -LiteralPath $role.EnforcedCip).Length + ' bytes sha256 ' + $role.EnforcedSha.Substring(0, 12) + ', herstel ' + (Get-Item -LiteralPath $role.RecoveryCip).Length + ' bytes sha256 ' + $role.RecoverySha.Substring(0, 12))
    }

    # c. De herstelknop: de taak met een native actie per beleid (CiTool met de herstelvariant), een eigen taak voor de herstart (los van CiTool) en de waarnemer die knob.log schrijft.
    $now = Get-Date
    $read = Get-Data -Name 'Now'
    if ($read -is [datetime]) { $now = $read }
    $when = $now.AddMinutes($minutes)
    $ciTool = Join-Path $env:SystemRoot 'System32\CiTool.exe'
    $shutdown = Join-Path $env:SystemRoot 'System32\shutdown.exe'
    $actions = @()
    foreach ($role in $roles) { $actions += @{ Exe = $ciTool; Args = ('--update-policy "' + $role.RecoveryCip + '"') } }
    $restartActions = @(@{ Exe = $shutdown; Args = ('/r /f /t ' + $restartSeconds + ' /c "RISE herstelknop"') })
    # De geschiedenis van Taakplanner aan voor de taken er zijn, zodat ook het registreren en de eerste uitvoering erin staan. Mislukt het aanzetten, dan gaat de bouw door: de knop werkt ook zonder, de pipeline meldt dan dat de geschiedenis NIET aan stond.
    $historyOn = $false
    $historyDetail = ''
    try {
        $history = Get-Data -Name 'EnableHistory'
        $historyOn = [bool] $history.Enabled
        $historyDetail = ConvertTo-Safe ([string] $history.Detail) 60
    }
    catch { $historyDetail = ConvertTo-Safe $_.Exception.Message 80 }
    $out += ('VARIANT taakgeschiedenis van Taakplanner: ' + $(if ($historyOn) { 'aan' } else { 'NIET aan' }) + $(if ($historyDetail) { ' (' + $historyDetail + ')' } else { '' }))
    try {
        Get-Data -Name 'RegisterTask' -Arguments @($taskName, $when, @($actions), 10)
    }
    catch { Stop-Step 'task' (ConvertTo-Safe $_.Exception.Message) }
    try {
        Get-Data -Name 'RegisterTask' -Arguments @($restartName, $when, @($restartActions), 10)
    }
    catch { Stop-Step 'task' ('de taak voor de herstart: ' + (ConvertTo-Safe $_.Exception.Message)) }
    $info = Get-Data -Name 'TaskInfo' -Arguments @($taskName)
    if (-not $info.Found) { Stop-Step 'task-missing' 'de taak is er na het registreren niet' }
    $restartInfo = Get-Data -Name 'TaskInfo' -Arguments @($restartName)
    if (-not $restartInfo.Found) { Stop-Step 'task-missing' 'de taak voor de herstart is er na het registreren niet' }
    # De waarnemer is een instrument: mislukt het plaatsen, dan gaat de bouw door en zegt de resultaatregel observer false.
    $observerOn = $false
    $observerDetail = ''
    $knobLog = Join-Path $root 'knob.log'
    $observeSeconds = 30 + $restartSeconds + 90
    if ($observe) {
        try {
            if ($knobLog -match '["`$]' -or $ciTool -match '["`$]') { throw 'het pad van knob.log of CiTool heeft tekens die de waarnemer niet aankan' }
            $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes((Get-ObserverScript -Log $knobLog -Seconds $observeSeconds -CiTool $ciTool)))
            $powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $observerActions = @(@{ Exe = $powerShell; Args = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded) })
            Get-Data -Name 'RegisterTask' -Arguments @($observerName, $when.AddSeconds(-30), @($observerActions), [int] [Math]::Ceiling(($observeSeconds + 60) / 60.0))
            $observerInfo = Get-Data -Name 'TaskInfo' -Arguments @($observerName)
            if (-not $observerInfo.Found) { throw 'de taak is er na het registreren niet' }
            $observerOn = $true
        }
        catch { $observerDetail = ConvertTo-Safe $_.Exception.Message 80 }
    }
    $boot = $null
    try { $boot = Get-Data -Name 'BootTime' } catch { $boot = $null }
    $out += ('VARIANT herstelknop ' + $taskName + ': ' + $minutes + ' minuten na ' + $now.ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) + ' op de klok van de VM (UTC ' + (Format-Utc $when) + '), acties: CiTool --update-policy met de herstelvariant van ' + (@($roles | ForEach-Object { $_.Role }) -join ' en '))
    $out += ('VARIANT herstart ' + $restartName + ': op hetzelfde tijdstip, los van CiTool: shutdown /r /f /t ' + $restartSeconds + ' (de herstart is dus gepland ' + $restartSeconds + ' seconden na het tijdstip van de knop)')
    $out += ('VARIANT waarnemer ' + $observerName + ': ' + $(if ($observerOn) { '30 seconden voor het tijdstip van de knop, schrijft elke 10 seconden in knob.log: of CiTool draait en welke versie CiTool --list-policies meldt' } elseif ($observe) { 'NIET geplaatst (' + $observerDetail + ')' } else { 'niet gevraagd' }))
    $json = New-Object System.Collections.Generic.List[string]
    foreach ($role in $roles) {
        $one = '"' + $role.Role + '":{"activeVersion":"' + $role.ActiveVersion.ToString() + '","enforcedVersion":"' + $role.EnforcedVersion.ToString() + '","recoveryVersion":"' + $role.RecoveryVersion.ToString() + '","cip":"' + $role.Cip + '","enforcedSha":"' + $role.EnforcedSha + '","recoverySha":"' + $role.RecoverySha + '","rules":' + $role.Rules
        if ($role.Role -ceq 'allow') { $one += ',"pathRules":' + $role.PathRules + ',"unresolved":"' + $role.Unresolved + '"' }
        [void] $json.Add($one + '}')
    }
    $builtNames = @($roles | ForEach-Object { $_.Role })
    $builtPolicies = $(if ($builtNames.Count -eq 2) { 'both' } else { [string] $builtNames[0] })
    $final = 'RISE-VARIANT {"ok":true,"action":"build","policies":"' + $builtPolicies + '","skipped":"' + ($skipped -join ',') + '","minutes":' + $minutes + ',"nowUtc":"' + (Format-Utc $now) + '","fireUtc":"' + (Format-Utc $when) + '","bootUtc":"' + $(if ($boot -is [datetime]) { Format-Utc $boot } else { '' }) + '","task":"' + $taskName + '","restartTask":"' + $restartName + '","restartSeconds":' + $restartSeconds + ',"observer":"' + $(if ($observerOn) { 'true' } else { 'false' }) + '","history":"' + $(if ($historyOn) { 'true' } else { 'false' }) + '",' + ($json -join ',') + '}'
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
