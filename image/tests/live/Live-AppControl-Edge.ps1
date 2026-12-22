Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub: laat Microsoft Edge draaien onder de toegestane lijst van RISE (de basis
# DefaultWindows_Enforced plus de regels van RISE) in AUDITMODUS en leest welke bestanden van Edge de lijst zou weigeren
# (gebeurtenis 3076). Er wordt niets gehandhaafd en er wordt niets aan de toegestane lijst toegevoegd: de toets meet alleen.
# De runtime-agent voegt Edge toe als platformapplicatie; deze meting zegt of de toegestane lijst daar een regel voor nodig heeft.
# Een ongetekend programma dat de toets zelf bouwt, is de controle: dat hoort wel een gebeurtenis te geven. De beleidsbestanden en
# de grootte van het logboek worden na afloop teruggezet.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force

$edgeNames = 'msedge.exe', 'msedgewebview2.exe', 'msedge_proxy.exe'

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

function Get-EventFields {
    param([Parameter(Mandatory)] [string] $EventXml)
    $xml = New-Object System.Xml.XmlDocument
    $xml.LoadXml($EventXml)
    $namespace = New-Object System.Xml.XmlNamespaceManager($xml.NameTable)
    $namespace.AddNamespace('e', 'http://schemas.microsoft.com/win/2004/08/events/event')
    $fields = @{}
    foreach ($data in $xml.SelectNodes('//e:EventData/e:Data', $namespace)) { $fields[$data.GetAttribute('Name')] = $data.InnerText.Trim() }
    return $fields
}

function Find-EdgeFile {
    param([Parameter(Mandatory)] [string] $Name)
    $roots = @(${env:ProgramFiles(x86)}, $env:ProgramW6432, $env:ProgramFiles) | Where-Object { $_ } | Select-Object -Unique
    foreach ($root in $roots) {
        foreach ($folder in 'Microsoft\Edge\Application', 'Microsoft\EdgeWebView\Application') {
            $base = Join-Path $root $folder
            if (-not (Test-Path -LiteralPath $base)) { continue }
            $direct = Join-Path $base $Name
            if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
            $nested = @(Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object { Join-Path $_.FullName $Name } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
            if ($nested.Count -gt 0) { return $nested[0] }
        }
    }
    return $null
}

# Start een programma, wacht ten hoogste $TimeoutSeconds en stopt het dan. Alleen het proces dat deze toets zelf startte.
function Start-Measured {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [Parameter(Mandatory)] [string] $OutputFile,
        [int] $TimeoutSeconds = 60
    )
    $startArguments = @{ FilePath = $FilePath; PassThru = $true; RedirectStandardOutput = $OutputFile; RedirectStandardError = ($OutputFile + '.err'); NoNewWindow = $true }
    if ($Arguments.Count -gt 0) { $startArguments['ArgumentList'] = $Arguments }
    $process = Start-Process @startArguments
    $exited = $process.WaitForExit($TimeoutSeconds * 1000)
    if (-not $exited) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch { }
    }
    $exitCode = $null
    try { $exitCode = $process.ExitCode } catch { }
    return [pscustomobject]@{ Id = $process.Id; Exited = $exited; ExitCode = $exitCode }
}

Invoke-ImageTest -Name 'Live: Edge onder de toegestane lijst in auditmodus (meting: welke bestanden van Edge zou de lijst weigeren)' -Action {
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $msedge = Find-EdgeFile -Name 'msedge.exe'
    if ($null -eq $msedge) {
        'SKIP: msedge.exe staat niet op de runner' | Out-Host
        return
    }
    $work = New-TestWorkspace
    $deployed = New-Object System.Collections.Generic.List[string]
    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    $wevtutil = Join-Path $env:WINDIR 'System32\wevtutil.exe'
    $logName = 'Microsoft-Windows-CodeIntegrity/Operational'
    $originalLogSize = [int64] (Get-WinEvent -ListLog $logName).MaximumSizeInBytes
    $profileDirectory = Join-Path $work 'edge-profile'
    try {
        $edgeVersion = (Get-Item -LiteralPath $msedge).VersionInfo.ProductVersion
        ('EDGE: msedge.exe staat op de runner, versie ' + $edgeVersion + ', in ' + (Split-Path -Parent $msedge).Replace($env:ProgramFiles, '%ProgramFiles%').Replace(${env:ProgramFiles(x86)}, '%ProgramFiles(x86)%')) | Out-Host
        foreach ($name in $edgeNames) {
            $found = Find-EdgeFile -Name $name
            ('EDGE: ' + $name + ' aanwezig: ' + ($null -ne $found)) | Out-Host
            if ($null -ne $found) {
                $signature = Get-AuthenticodeSignature -LiteralPath $found
                $signer = $(if ($null -ne $signature.SignerCertificate) { 'onderwerp ' + $signature.SignerCertificate.Subject + ' | uitgever van het certificaat ' + $signature.SignerCertificate.Issuer } else { 'geen ondertekenaar' })
                $osBinary = $(if ($null -ne $signature.PSObject.Properties['IsOSBinary']) { [string] $signature.IsOSBinary } else { 'onbekend' })
                ('EDGE: handtekening van ' + $name + ': ' + $signature.Status + ' | ' + $signer + ' | IsOSBinary ' + $osBinary) | Out-Host
            }
        }

        # De toegestane lijst, zoals de bouw hem maakt, in auditmodus. Er zijn nog geen platformonderdelen vastgesteld.
        $script = Join-Path $work 'rise-edge.ps1'
        Set-Content -LiteralPath $script -Value 'Write-Output ''RISE''' -Encoding Ascii
        $allow = New-RiseAppControlAllowPolicy -OutputPath (Join-Path $work 'base-allow.xml') -Audit -RiseFiles @($script)
        Assert-Equal 'audit' (@(Test-RiseAppControlPolicyMode -Path @($allow.Path))[0]).Mode 'de toegestane lijst staat in auditmodus'
        $compiled = ConvertTo-RiseCip -XmlPath $allow.Path -CipPath (Join-Path $work 'base-allow.cip')
        Assert-True ($compiled.Length -gt 0) 'base-allow.cip is niet leeg'

        # Het logboek is standaard 1 MB en Edge laadt veel bestanden: groter maken en daarna terugzetten.
        $null = & $wevtutil sl $logName '/ms:134217728'
        Assert-Equal 0 $LASTEXITCODE 'wevtutil sl /ms geeft exitcode 0'

        $null = Invoke-CiToolLive -Arguments @('--update-policy', $compiled.CipPath)
        $deployed.Add($allow.PolicyId)
        'Geladen: base-allow (auditmodus)' | Out-Host
        $loadedAt = Get-Date

        # De controle: een ongetekend programma geeft wel een gebeurtenis.
        $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
        Assert-True (Test-Path -LiteralPath $csc) 'csc.exe staat op de runner'
        $controlDirectory = Join-Path $work 'rise-edge-control'
        New-Item -ItemType Directory -Path $controlDirectory | Out-Null
        Set-Content -LiteralPath (Join-Path $controlDirectory 'control.cs') -Encoding Ascii -Value 'public static class Program { public static int Main() { System.Console.WriteLine("rise-edge-control"); return 0; } }'
        $null = & $csc /nologo /target:exe ('/out:' + (Join-Path $controlDirectory 'control.exe')) (Join-Path $controlDirectory 'control.cs')
        $null = & (Join-Path $controlDirectory 'control.exe')

        # Edge: een korte aanroep en een kale browser zonder scherm. Beide met een eigen profielmap in de tijdelijke map.
        $runs = @(
            @{ Label = 'msedge.exe --version'; File = $msedge; Arguments = @('--version'); Timeout = 60 }
            @{ Label = 'msedge.exe --headless=new --dump-dom about:blank'; File = $msedge; Timeout = 120
                Arguments = @('--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--disable-component-update', ('--user-data-dir=' + $profileDirectory), '--dump-dom', 'about:blank') }
        )
        foreach ($name in 'msedge_proxy.exe', 'msedgewebview2.exe') {
            $found = Find-EdgeFile -Name $name
            if ($null -ne $found) { $runs += @{ Label = ($name + ' --version'); File = $found; Arguments = @('--version'); Timeout = 30 } }
        }
        $index = 0
        foreach ($run in $runs) {
            $index++
            $result = Start-Measured -FilePath $run.File -Arguments $run.Arguments -OutputFile (Join-Path $work ('edge-run-' + $index + '.txt')) -TimeoutSeconds $run.Timeout
            $outputText = ''
            $outputPath = Join-Path $work ('edge-run-' + $index + '.txt')
            if (Test-Path -LiteralPath $outputPath) {
                $raw = Get-Content -LiteralPath $outputPath -Raw -ErrorAction SilentlyContinue
                if ($null -ne $raw) { $outputText = (([string] $raw) -replace '\s+', ' ').Trim() }
            }
            if ($outputText.Length -gt 80) { $outputText = $outputText.Substring(0, 80) }
            ('EDGE: gestart: ' + $run.Label + ' | klaar=' + $result.Exited + ' | exitcode ' + $result.ExitCode + ' | uitvoer: ' + $outputText) | Out-Host
        }

        # Edge laat hulpprocessen achter; stop alleen wat deze toets met zijn eigen profielmap startte.
        Start-Sleep -Seconds 3
        $leftover = @(Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -in $edgeNames -and $_.CommandLine -and $_.CommandLine.Contains($profileDirectory) })
        foreach ($process in $leftover) { try { Stop-Process -Id $process.ProcessId -Force -ErrorAction Stop } catch { } }
        ('EDGE: hulpprocessen van de eigen profielmap die bleven staan en zijn gestopt: ' + $leftover.Count) | Out-Host

        # De gebeurtenissen komen met enige vertraging in het logboek. Wacht tot het aantal niet meer verandert.
        $filter = @{ LogName = $logName; Id = 3076, 3077, 3089; StartTime = $loadedAt.AddSeconds(-2) }
        $previousCount = -1
        $stable = 0
        $deadline = (Get-Date).AddSeconds(90)
        do {
            Start-Sleep -Seconds 5
            $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue)
            if ($events.Count -eq $previousCount) { $stable++ } else { $stable = 0 }
            $previousCount = $events.Count
        } while ($stable -lt 2 -and (Get-Date) -lt $deadline)
        $texts = @($events | ForEach-Object { $_.ToXml() })
        $audit = @($events | Where-Object { $_.Id -eq 3076 })
        $enforcedEvents = @($events | Where-Object { $_.Id -eq 3077 })
        ('EDGE: gebeurtenissen sinds het laden: 3076=' + $audit.Count + ' 3077=' + $enforcedEvents.Count + ' 3089=' + @($events | Where-Object { $_.Id -eq 3089 }).Count) | Out-Host
        Assert-Equal 0 $enforcedEvents.Count 'er is niets gehandhaafd (geen gebeurtenis 3077)'

        # De controle: het ongetekende programma staat in de gebeurtenissen.
        $controlHits = @($audit | Where-Object { (Get-EventFields -EventXml $_.ToXml())['File Name'] -like '*\rise-edge-control\control.exe' })
        Assert-True ($controlHits.Count -ge 1) 'de controle: het ongetekende programma geeft een gebeurtenis 3076 (de meting werkt)'

        # Per bestand van Edge: gemeld door de auditlijst, of niet.
        $flagged = @{}
        foreach ($event in $audit) {
            $fields = Get-EventFields -EventXml $event.ToXml()
            $path = [string] $fields['File Name']
            if ($path -notmatch '(?i)\\Microsoft\\Edge(WebView)?\\Application\\') { continue }
            $leaf = ($path -replace '^.*\\', '').ToLowerInvariant()
            if (-not $flagged.ContainsKey($leaf)) {
                $flagged[$leaf] = [pscustomobject]@{ Name = $leaf; Count = 0; Original = [string] $fields['OriginalFileName']; Product = ([string] $fields['ProductName'] -replace '[^\x20-\x7E]', '?'); Version = [string] $fields['FileVersion'] }
            }
            $flagged[$leaf].Count++
        }
        foreach ($name in $edgeNames) {
            if ($flagged.ContainsKey($name)) {
                ('EDGE: ' + $name + ': GEMELD door de auditlijst (' + $flagged[$name].Count + ' gebeurtenissen; originele naam ' + $flagged[$name].Original + '; product ' + $flagged[$name].Product + '; versie ' + $flagged[$name].Version + ')') | Out-Host
            }
            else {
                ('EDGE: ' + $name + ': niet gemeld (toegestaan door de auditlijst, of niet geladen tijdens de meting)') | Out-Host
            }
        }
        ('EDGE: bestanden van Edge die de auditlijst zou weigeren: ' + $flagged.Count) | Out-Host
        $names = @($flagged.Keys | Sort-Object | Select-Object -First 40)
        if ($names.Count -gt 0) { ('EDGE: bestanden (eerste ' + $names.Count + '): ' + ($names -join ', ')) | Out-Host }

        # Alles wat verder is gemeld: bestanden buiten de mappen van Edge. Zo is te zien wat de lijst nog meer zou weigeren
        # (de controle, de compiler van de controle en wat de runner zelf laadt).
        $others = New-Object System.Collections.Generic.List[string]
        foreach ($event in $audit) {
            $fields = Get-EventFields -EventXml $event.ToXml()
            $path = [string] $fields['File Name']
            if ($path -match '(?i)\\Microsoft\\Edge(WebView)?\\Application\\') { continue }
            $others.Add(('EDGE: ander bestand gemeld | ' + ($path -replace '^.*\\', '') + ' | in ' + (Split-Path -Parent $path).Replace($env:USERPROFILE, '%USERPROFILE%') + ' | geladen door ' + (([string] $fields['Process Name']) -replace '^.*\\', '') +
                    ' | origineel ' + $fields['OriginalFileName'] + ' | product ' + ([string] $fields['ProductName'] -replace '[^\x20-\x7E]', '?') + ' | niveau gevraagd ' + $fields['Requested Signing Level'] + ' / gevalideerd ' + $fields['Validated Signing Level']))
        }
        ('EDGE: andere gemelde bestanden (geen Edge): ' + $others.Count) | Out-Host
        foreach ($line in @($others | Select-Object -First 30)) { $line | Out-Host }

        # De ondertekenaar van wat gemeld is, zoals de tool voor platform-signers.json hem geeft. De ruwe gebeurtenissen blijven in de
        # tijdelijke map en worden niet afgedrukt.
        if ($flagged.Count -gt 0) {
            $eventsDirectory = Join-Path $work 'events'
            New-Item -ItemType Directory -Path $eventsDirectory | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $eventsDirectory 'events.xml'), ('<Events>' + ($texts -join "`n") + '</Events>'), (New-Object System.Text.UTF8Encoding($false)))
            $json = & (Join-Path $imageRoot 'tools\Get-AppControlAuditSigners.ps1') -Path $eventsDirectory
            $result = $json | ConvertFrom-Json
            foreach ($candidate in @($result.candidates)) {
                $edgeFiles = @($candidate.observed.files | Where-Object { $_.path -match '(?i)\\Microsoft\\Edge(WebView)?\\Application\\' })
                if ($edgeFiles.Count -eq 0) { continue }
                $edgeNamesSeen = @($edgeFiles | ForEach-Object { ($_.path -replace '^.*\\', '') } | Sort-Object -Unique | Select-Object -First 8)
                ('EDGE: ondertekenaar | uitgever ' + $candidate.signer.publisher + ' | CA ' + $candidate.signer.name + ' | CertRoot ' + $candidate.signer.certRoot.type + ' ' + $candidate.signer.certRoot.value +
                    ' | ' + $edgeFiles.Count + ' bestand(en), onder meer ' + ($edgeNamesSeen -join ', ')) | Out-Host
                ('EDGE:   EKU''s ' + (@($candidate.signer.ekus | ForEach-Object { $_.value }) -join ', ') + ' | KnownRoot ' + (@($candidate.observed.knownRoot) -join ',') + ' | verificatiefouten ' + (@($candidate.observed.verificationErrors) -join ',')) | Out-Host
            }
            foreach ($item in @($result.unsigned | Where-Object { $_.path -match '(?i)\\Microsoft\\Edge(WebView)?\\Application\\' } | Select-Object -First 10)) {
                ('EDGE: zonder bruikbare handtekening: ' + $item.fileName + ' | ' + $item.reason) | Out-Host
            }
        }
    }
    finally {
        for ($position = $deployed.Count - 1; $position -ge 0; $position--) {
            try {
                $null = Invoke-CiToolLive -Arguments @('--remove-policy', $deployed[$position])
                "Verwijderd: $($deployed[$position])" | Out-Host
            }
            catch {
                $cleanupErrors.Add($_.Exception.Message)
            }
        }
        try {
            $null = & $wevtutil sl $logName ('/ms:' + $originalLogSize)
            "Logboek teruggezet: MaximumSizeInBytes=$((Get-WinEvent -ListLog $logName).MaximumSizeInBytes)" | Out-Host
        }
        catch {
            $cleanupErrors.Add($_.Exception.Message)
        }
        Start-Sleep -Seconds 2
        try { Remove-TestWorkspace -Path $work } catch { "Waarschuwing: de tijdelijke map kon niet worden verwijderd: $($_.Exception.Message)" | Out-Host }
    }
    Assert-Equal 0 $cleanupErrors.Count ('opruimen: ' + ($cleanupErrors -join ' | '))
}

Write-TestSummary
