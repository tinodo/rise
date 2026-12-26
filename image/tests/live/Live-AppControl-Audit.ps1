Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'LiveGuard.ps1')
Assert-LiveEnvironment
. (Join-Path $PSScriptRoot '..\TestHelpers.ps1')

# Live toets op de wegwerp-runner van GitHub: de twee basisbeleiden en een aanvulling van App Control worden
# gecompileerd en geladen, uitsluitend in AUDITMODUS (optie 3), en daarna weer verwijderd. Gehandhaafd beleid
# wordt hier nooit geladen: de toets weigert dat voordat er iets gebeurt.
$imageRoot = Get-ImageRoot
Import-Module (Join-Path $imageRoot 'payload\scripts\lib\RiseAppControl.psm1') -Force
Import-Module (Join-Path $imageRoot 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force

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

function Invoke-WindowsPowerShellLive {
    # Voor wat in Windows PowerShell 5.1 hoort (certificaten): een kindproces, zodat er geen vertaalde objecten zijn.
    param([Parameter(Mandatory)] [string] $Script)
    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Script))
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
    if ($exitCode -ne 0) { throw ('Windows PowerShell gaf exitcode ' + $exitCode + ': ' + (($output | Select-Object -First 5) -join ' | ')) }
    return $output
}

function Get-ThirdPartySignedNode {
    # Een programma van een derde met een ingebouwde handtekening dat veilig te starten is: node.exe met --version.
    $paths = New-Object System.Collections.Generic.List[string]
    $command = Get-Command node.exe -ErrorAction SilentlyContinue
    if ($null -ne $command) { $paths.Add($command.Source) }
    foreach ($root in 'C:\hostedtoolcache\windows\node', 'C:\actions-runner\cached\externals', 'C:\Program Files\nodejs') {
        if (Test-Path -LiteralPath $root) {
            foreach ($file in @(Get-ChildItem -LiteralPath $root -Recurse -Filter node.exe -ErrorAction SilentlyContinue | Select-Object -First 3)) { $paths.Add($file.FullName) }
        }
    }
    foreach ($path in ($paths | Select-Object -Unique)) {
        $signature = Get-AuthenticodeSignature -LiteralPath $path
        if ($null -ne $signature.SignerCertificate -and $signature.SignerCertificate.Subject -notmatch 'Microsoft') {
            return [pscustomobject]@{ Path = $path; Subject = $signature.SignerCertificate.Subject; Status = [string] $signature.Status }
        }
    }
    return $null
}

function ConvertTo-SanitizedPath {
    param([AllowEmptyString()] [string] $Path)
    $result = $Path -replace '(?i)(\\Users\\)[^\\]+', '$1student'
    $result = $result -replace '(?i)rise-image-test-[0-9a-f]{32}', 'rise-audit-test'
    foreach ($pair in @(@($env:COMPUTERNAME, 'vm-test'), @($env:USERNAME, 'student'))) {
        if (-not [string]::IsNullOrEmpty($pair[0])) { $result = $result -replace ('(?i)' + [regex]::Escape($pair[0])), $pair[1] }
    }
    return $result
}

function ConvertTo-FixtureEventText {
    # Maakt van een echte gebeurtenis een tekst zonder gegevens van de machine: computernaam, gebruiker, SID,
    # proces- en recordnummers, tijden, GUID's van het beleid en van de activiteit en de gebruikersmap.
    param(
        [Parameter(Mandatory)] [string] $EventXml,
        [Parameter(Mandatory)] [hashtable] $Map,
        [Parameter(Mandatory)] [int] $Index
    )
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($EventXml)
    $manager = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
    $manager.AddNamespace('e', 'http://schemas.microsoft.com/win/2004/08/events/event')
    $system = $doc.SelectSingleNode('/e:Event/e:System', $manager)
    $node = $system.SelectSingleNode('e:Computer', $manager)
    if ($null -ne $node) { $node.InnerText = 'vm-test' }
    $node = $system.SelectSingleNode('e:Security', $manager)
    if ($null -ne $node) { $node.SetAttribute('UserID', 'S-1-5-18') }
    $node = $system.SelectSingleNode('e:Execution', $manager)
    if ($null -ne $node) { $node.SetAttribute('ProcessID', '4'); $node.SetAttribute('ThreadID', '8') }
    $node = $system.SelectSingleNode('e:EventRecordID', $manager)
    if ($null -ne $node) { $node.InnerText = [string] (1000 + $Index) }
    $node = $system.SelectSingleNode('e:TimeCreated', $manager)
    if ($null -ne $node) { $node.SetAttribute('SystemTime', ('2026-01-01T00:00:{0:D2}.0000000Z' -f $Index)) }
    $node = $system.SelectSingleNode('e:Correlation', $manager)
    if ($null -ne $node) {
        $activity = $node.GetAttribute('ActivityID').Trim('{', '}').ToLowerInvariant()
        if ($activity -ne '') {
            if (-not $Map.Activities.ContainsKey($activity)) { $Map.Activities[$activity] = $Map.Activities.Count + 1 }
            $node.SetAttribute('ActivityID', ('{{00000000-0000-0000-0000-{0:D12}}}' -f [int] $Map.Activities[$activity]))
        }
    }
    foreach ($data in $doc.SelectNodes('/e:Event/e:EventData/e:Data', $manager)) {
        $name = $data.GetAttribute('Name')
        $value = $data.InnerText
        if ($name -in 'File Name', 'Process Name') { $data.InnerText = ConvertTo-SanitizedPath -Path $value }
        elseif ($name -eq 'PolicyGUID') {
            $key = $value.Trim('{', '}').ToLowerInvariant()
            if (-not $Map.Policies.ContainsKey($key)) { $Map.Policies[$key] = $Map.Policies.Count + 1 }
            $data.InnerText = ('{{00000000-0000-0000-0000-{0:D12}}}' -f (900 + [int] $Map.Policies[$key]))
        }
        elseif ($name -eq 'USN') { $data.InnerText = '0' }
    }
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.OmitXmlDeclaration = $true
    $settings.Indent = $true
    $settings.IndentChars = '  '
    $writer = New-Object System.IO.StringWriter
    $xmlWriter = [System.Xml.XmlWriter]::Create($writer, $settings)
    $doc.Save($xmlWriter)
    $xmlWriter.Close()
    $text = $writer.ToString().Replace("`r`n", "`n")
    foreach ($secret in @($env:COMPUTERNAME, $env:USERNAME)) {
        if (-not [string]::IsNullOrEmpty($secret) -and $text -match ('(?i)' + [regex]::Escape($secret))) {
            $text = $text -replace ('(?i)' + [regex]::Escape($secret)), 'x'
        }
    }
    if ($text -match 'S-1-5-21-') { throw 'In de gebeurtenis staat nog een SID van een gebruiker.' }
    return $text
}

function Get-DataNames {
    param([Parameter(Mandatory)] [string] $EventXml)
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($EventXml)
    return @($doc.GetElementsByTagName('Data') | ForEach-Object { $_.GetAttribute('Name') })
}

function Get-CertificateTbsHash {
    # De TBS-hash zoals App Control hem gebruikt: de hash over het deel TBSCertificate van het certificaat (DER).
    # Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { ... }, signatureAlgorithm, signatureValue }
    param(
        [Parameter(Mandatory)] [byte[]] $Der,
        [Parameter(Mandatory)] [ValidateSet('SHA256', 'SHA384')] [string] $Algorithm
    )
    $readHeader = {
        param([byte[]] $Bytes, [int] $Start)
        $length = [int] $Bytes[$Start + 1]
        $headerLength = 2
        if (($length -band 0x80) -ne 0) {
            $count = $length -band 0x7F
            $length = 0
            for ($i = 0; $i -lt $count; $i++) { $length = ($length -shl 8) -bor [int] $Bytes[$Start + 2 + $i] }
            $headerLength = 2 + $count
        }
        return @($headerLength, $length)
    }
    $outer = & $readHeader $Der 0
    $tbsStart = [int] $outer[0]
    $tbs = & $readHeader $Der $tbsStart
    $tbsBytes = [byte[]] $Der[$tbsStart..($tbsStart + [int] $tbs[0] + [int] $tbs[1] - 1)]
    if ($Algorithm -eq 'SHA384') { $hasher = [System.Security.Cryptography.SHA384]::Create() } else { $hasher = [System.Security.Cryptography.SHA256]::Create() }
    try { return (($hasher.ComputeHash($tbsBytes) | ForEach-Object { $_.ToString('X2') }) -join '') } finally { $hasher.Dispose() }
}

function Invoke-AuditEventMeasurement {
    # Start een ongetekend en een door een derde ondertekend programma, leest de gebeurtenissen 3076 en 3089 en
    # laat Get-AppControlAuditSigners.ps1 ze lezen. Alles blijft in auditmodus: er wordt niets geweigerd.
    param(
        [Parameter(Mandatory)] [string] $Work,
        [Parameter(Mandatory)] [datetime] $Since,
        [Parameter(Mandatory)] [string] $ImageRoot
    )
    $programs = Join-Path $Work 'rise-audit-programs'
    New-Item -ItemType Directory -Path $programs | Out-Null
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    Assert-True (Test-Path -LiteralPath $csc) 'csc.exe staat op de runner'
    $thumbprint = $null
    $started = New-Object System.Collections.Generic.List[string]
    try {
        foreach ($name in 'unsigned', 'selfsigned') {
            $source = Join-Path $programs ($name + '.cs')
            Set-Content -LiteralPath $source -Encoding Ascii -Value ('public static class Program { public static int Main() { System.Console.WriteLine("rise-audit-' + $name + '"); return 0; } }')
            $null = & $csc /nologo /target:exe ('/out:' + (Join-Path $programs ($name + '.exe'))) $source
            Assert-True (Test-Path -LiteralPath (Join-Path $programs ($name + '.exe'))) "$name.exe is gecompileerd"
        }
        $signScript = @'
$cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=RISE Audit Test' -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(1)
$null = Set-AuthenticodeSignature -FilePath '@FILE@' -Certificate $cert
$cert.Thumbprint
'@
        $thumbprint = (Invoke-WindowsPowerShellLive -Script $signScript.Replace('@FILE@', (Join-Path $programs 'selfsigned.exe')) | Select-Object -Last 1)
        $thirdParty = Get-ThirdPartySignedNode
        if ($null -ne $thirdParty) {
            Copy-Item -LiteralPath $thirdParty.Path -Destination (Join-Path $programs 'thirdparty.exe')
            "Programma van een derde: ondertekenaar $($thirdParty.Subject), status $($thirdParty.Status)" | Out-Host
            # De keten van het bladcertificaat, om KnownRoot en IssuerTBSHash in de gebeurtenis te begrijpen.
            $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
            $chain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
            $null = $chain.Build((Get-AuthenticodeSignature -LiteralPath $thirdParty.Path).SignerCertificate)
            $chainNames = @($chain.ChainElements | ForEach-Object { $_.Certificate.GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) })
            "Keten van het programma van een derde (blad eerst): $($chainNames -join ' > ')" | Out-Host
        }
        else {
            'Programma van een derde: geen gevonden op de runner' | Out-Host
        }

        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($name in 'unsigned', 'selfsigned') {
                $null = & (Join-Path $programs ($name + '.exe')) 2>&1
                $started.Add($name + '.exe')
            }
            if ($null -ne $thirdParty) {
                $null = & (Join-Path $programs 'thirdparty.exe') --version 2>&1
                $started.Add('thirdparty.exe')
            }
        }
        finally {
            $ErrorActionPreference = $previous
        }

        # Platformonderdelen die op de runner staan. De runner is een Azure-VM met de Windows Azure Guest Agent. Een
        # beheerde assembly laden is genoeg voor een controle door applicatiecontrole en voert geen code uit.
        foreach ($root in 'C:\WindowsAzure', 'C:\Packages\Plugins', 'C:\Program Files\Microsoft RDInfra') {
            $present = Test-Path -LiteralPath $root
            $folders = @()
            if ($present) { $folders = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Select-Object -First 8 | ForEach-Object { $_.Name }) }
            "Platformmap $root : aanwezig=$present; mappen: $($folders -join ', ')" | Out-Host
        }
        $agentDirectory = @(Get-ChildItem -Path 'C:\WindowsAzure\GuestAgent_*' -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1)
        if ($agentDirectory.Count -eq 1) {
            foreach ($file in @(Get-ChildItem -LiteralPath $agentDirectory[0].FullName -Filter '*.dll' -File -ErrorAction SilentlyContinue | Select-Object -First 8)) {
                try {
                    $null = [System.Reflection.Assembly]::LoadFrom($file.FullName)
                    "Platformbestand geladen: $($file.Name)" | Out-Host
                }
                catch {
                    "Platformbestand niet geladen: $($file.Name) ($($_.Exception.GetType().Name))" | Out-Host
                }
            }
        }

        # De gebeurtenissen komen met enige vertraging in het logboek.
        $filter = @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3076, 3077, 3089; StartTime = $Since }
        $deadline = (Get-Date).AddSeconds(40)
        do {
            Start-Sleep -Seconds 3
            $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue)
            $texts = @($events | ForEach-Object { $_.ToXml() })
            $missing = @($started | Where-Object { $name = $_; -not ($texts | Where-Object { $_ -match ('rise-audit-programs\\' + [regex]::Escape($name)) }) })
        } while ($missing.Count -gt 0 -and (Get-Date) -lt $deadline)
        "Gebeurtenissen gelezen: $($events.Count); programma's zonder gebeurtenis: $($missing -join ', ')" | Out-Host
        $logInfo = Get-WinEvent -ListLog 'Microsoft-Windows-CodeIntegrity/Operational'
        ('Logboek CodeIntegrity/Operational: ' + (($logInfo | Select-Object LogMode, MaximumSizeInBytes, FileSize, RecordCount | Format-List | Out-String).Trim() -replace '\s*\r?\n\s*', '; ')) | Out-Host
        $audit3076 = @($events | Where-Object { $_.Id -eq 3076 }).Count
        $audit3089 = @($events | Where-Object { $_.Id -eq 3089 }).Count
        $averageSize = 0
        if ($events.Count -gt 0) { $averageSize = [int] ((($events | ForEach-Object { $_.ToXml().Length }) | Measure-Object -Average).Average) }
        "Gemeten sinds het laden: 3076=$audit3076 3089=$audit3089; gemiddeld $averageSize tekens XML per gebeurtenis" | Out-Host

        # Het logboek is klein. Meting voor de README: het groter maken met wevtutil en weer terugzetten.
        $wevtutil = Join-Path $env:WINDIR 'System32\wevtutil.exe'
        $originalSize = [int64] $logInfo.MaximumSizeInBytes
        try {
            $null = & $wevtutil sl 'Microsoft-Windows-CodeIntegrity/Operational' '/ms:67108864'
            Assert-Equal 0 $LASTEXITCODE 'wevtutil sl /ms geeft exitcode 0'
            $resized = [int64] (Get-WinEvent -ListLog 'Microsoft-Windows-CodeIntegrity/Operational').MaximumSizeInBytes
            "Logboek na wevtutil sl /ms:67108864: MaximumSizeInBytes=$resized" | Out-Host
            Assert-Equal ([int64] 67108864) $resized 'wevtutil sl /ms zet de grootte van het logboek'
        }
        finally {
            $null = & $wevtutil sl 'Microsoft-Windows-CodeIntegrity/Operational' ('/ms:' + $originalSize)
            "Logboek teruggezet: MaximumSizeInBytes=$((Get-WinEvent -ListLog 'Microsoft-Windows-CodeIntegrity/Operational').MaximumSizeInBytes)" | Out-Host
        }

        # Veldnamen en versies zoals ze in de echte gebeurtenissen staan.
        foreach ($id in 3076, 3077, 3089) {
            $ofId = @($events | Where-Object { $_.Id -eq $id })
            if ($ofId.Count -eq 0) { "Gemeten veldnamen $id : geen gebeurtenis gelezen" | Out-Host; continue }
            $versions = @($ofId | ForEach-Object { [string] $_.Version } | Sort-Object -Unique)
            ("Gemeten veldnamen $id (versie " + ($versions -join ',') + ', ' + $ofId.Count + ' gebeurtenissen): ' + ((Get-DataNames -EventXml $ofId[0].ToXml()) -join ' | ')) | Out-Host
        }
        $provider = Get-WinEvent -ListProvider 'Microsoft-Windows-CodeIntegrity'
        foreach ($id in 3076, 3077, 3089) {
            $latest = @($provider.Events | Where-Object { $_.Id -eq $id } | Sort-Object Version | Select-Object -Last 1)
            if ($latest.Count -eq 1 -and $latest[0].Template) {
                ("Providermetadata $id (versie $($latest[0].Version)): " + ((@([regex]::Matches($latest[0].Template, '<data name="([^"]+)"') | ForEach-Object { $_.Groups[1].Value })) -join ' | ')) | Out-Host
            }
        }

        # Naar de tool: de ruwe gebeurtenissen blijven in de tijdelijke map en worden hier nooit afgedrukt.
        $eventsDirectory = Join-Path $Work 'events'
        New-Item -ItemType Directory -Path $eventsDirectory | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $eventsDirectory 'events.xml'), ($texts -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
        $toolPath = Join-Path $ImageRoot 'tools\Get-AppControlAuditSigners.ps1'
        $signersPath = Join-Path $ImageRoot 'policy\appcontrol\platform-signers.json'
        $signersHashBefore = (Get-FileHash -LiteralPath $signersPath -Algorithm SHA256).Hash
        $json = & $toolPath -Path $eventsDirectory -ExistingSigners $signersPath
        Assert-Equal $signersHashBefore (Get-FileHash -LiteralPath $signersPath -Algorithm SHA256).Hash 'de tool wijzigt platform-signers.json niet'
        $result = $json | ConvertFrom-Json
        ("Tool: gelezen=$($result.events.read) 3076=$($result.events.audit3076) 3077=$($result.events.block3077) 3089=$($result.events.signature3089) " +
            "niet gekoppeld=$($result.events.unlinked3089) kandidaten=$(@($result.candidates).Count) zonder handtekening=$(@($result.unsigned).Count)") | Out-Host
        foreach ($note in @($result.notes)) { "Tool, opmerking: $note" | Out-Host }
        foreach ($candidate in @($result.candidates)) {
            $names = @($candidate.observed.files | Select-Object -First 3 | ForEach-Object { $_.fileName })
            ('Kandidaat: ' + $candidate.classification + ' | ' + $candidate.signer.publisher + ' | CA ' + $candidate.signer.issuer + ' | TBS ' + $candidate.signer.certRoot.value +
                ' | fouten ' + (@($candidate.observed.verificationErrors) -join ',') + ' | bestanden ' + @($candidate.observed.files).Count + ': ' + ($names -join ', ')) | Out-Host
        }
        foreach ($item in @($result.unsigned | Select-Object -First 25)) {
            ('Zonder handtekening: ' + $item.classification + ' | ' + $item.fileName + ' | ' + $item.reason + ' | ' + $item.count + 'x') | Out-Host
        }

        # Onze eigen programma's als voorbeeldgebeurtenissen, zonder machinegegevens.
        $map = @{ Activities = @{}; Policies = @{} }
        $index = 0
        foreach ($name in $started) {
            $fileEvents = @($events | Where-Object { $_.Id -in 3076, 3077 -and $_.ToXml() -match ('rise-audit-programs\\' + [regex]::Escape($name)) })
            "FIXTURE $name : $($fileEvents.Count) bestandsgebeurtenissen" | Out-Host
            if ($fileEvents.Count -eq 0) { continue }
            $activity = [string] $fileEvents[0].ActivityId
            $related = @($events | Where-Object { $_.Id -eq 3089 -and [string] $_.ActivityId -eq $activity })
            "=== FIXTURE $name BEGIN ($($related.Count) gebeurtenissen 3089 met dezelfde ActivityID)" | Out-Host
            foreach ($event in @($fileEvents[0]) + $related) {
                $index++
                (ConvertTo-FixtureEventText -EventXml $event.ToXml() -Map $map -Index $index) | Out-Host
            }
            "=== FIXTURE $name END" | Out-Host
        }

        # Een voorbeeld van een platformonderdeel van de runner, als het er is.
        $platformEvent = @($events | Where-Object { $_.Id -in 3076, 3077 -and $_.ToXml() -match 'WindowsAzure\\GuestAgent_' } | Select-Object -First 1)
        if ($platformEvent.Count -eq 1) {
            $activity = [string] $platformEvent[0].ActivityId
            $related = @($events | Where-Object { $_.Id -eq 3089 -and [string] $_.ActivityId -eq $activity })
            "=== FIXTURE platform BEGIN ($($related.Count) gebeurtenissen 3089 met dezelfde ActivityID)" | Out-Host
            foreach ($event in @($platformEvent[0]) + $related) {
                $index++
                (ConvertTo-FixtureEventText -EventXml $event.ToXml() -Map $map -Index $index) | Out-Host
            }
            '=== FIXTURE platform END' | Out-Host
        }
        else {
            'FIXTURE platform: geen gebeurtenis voor een bestand van de Azure Guest Agent' | Out-Host
        }

        $unsignedItem = @($result.unsigned | Where-Object { $_.path -like '*\rise-audit-programs\unsigned.exe' })
        Assert-Equal 1 $unsignedItem.Count 'de tool meldt unsigned.exe als bestand zonder handtekening'
        Assert-Equal 'unsigned' $unsignedItem[0].reason 'reden: ongetekend'
        $selfSignedItem = @($result.unsigned | Where-Object { $_.path -like '*\rise-audit-programs\selfsigned.exe' })
        Assert-Equal 1 $selfSignedItem.Count 'de tool meldt selfsigned.exe als bestand zonder bruikbare ondertekenaar'
        Assert-Equal 'self-signed' $selfSignedItem[0].reason 'reden: zelf ondertekend'
        Assert-Equal 'RISE Audit Test' $selfSignedItem[0].signature.publisher 'de uitgever van het eigen certificaat'
        $thirdPartyPublisher = ''
        if ($null -ne $thirdParty) {
            $match = [regex]::Match($thirdParty.Subject, '(?:^|, )CN=(?<cn>[^,]+)')
            $thirdPartyPublisher = $match.Groups['cn'].Value
            $others = @($result.candidates | Where-Object { $_.signer.publisher -eq $thirdPartyPublisher })
            Assert-True ($others.Count -ge 1) "de tool meldt de uitgever van het programma van een derde: $thirdPartyPublisher"
        }

        # Meting: is de TBS-hash van de tool gelijk aan het CertRoot dat ConfigCI voor hetzelfde bestand schrijft? En welk
        # certificaat van de keten is dat? Alleen de uitgever en de eerste 16 tekens van de hashes gaan naar het logboek.
        $compared = 0
        $thirdPartyFirst = @($result.candidates | Where-Object { $thirdPartyPublisher -ne '' -and $_.signer.publisher -eq $thirdPartyPublisher }) +
            @($result.candidates | Where-Object { $thirdPartyPublisher -eq '' -or $_.signer.publisher -ne $thirdPartyPublisher })
        foreach ($candidate in $thirdPartyFirst) {
            if ($compared -ge 5) { break }
            $existing = @($candidate.observed.files | Where-Object { Test-Path -LiteralPath $_.path -PathType Leaf } | Select-Object -First 1)
            if ($existing.Count -eq 0) { continue }
            $compared++
            $roots = @()
            $chainCertificates = @()
            try {
                $inventory = Get-RiseCiFileInventory -Files @($existing[0].path) -Level FilePublisher -NoProductName
                $roots = @($inventory.Signers | ForEach-Object { [string] $_.RootValue } | Where-Object { $_ })
                $fileSignature = Get-AuthenticodeSignature -LiteralPath $existing[0].path
                if ($null -ne $fileSignature.SignerCertificate) {
                    $fileChain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
                    $fileChain.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
                    $null = $fileChain.Build($fileSignature.SignerCertificate)
                    $chainCertificates = @($fileChain.ChainElements | ForEach-Object { $_.Certificate })
                }
            }
            catch {
                ('ConfigCI-vergelijking: ' + $candidate.signer.publisher + ' | niet gelukt: ' + $_.Exception.Message) | Out-Host
                continue
            }
            $toolValue = [string] $candidate.signer.certRoot.value
            $same = $roots -contains $toolValue
            ('ConfigCI-vergelijking: ' + $candidate.signer.publisher + ' | keten ' + $chainCertificates.Count + ' certificaten | tool ' + $toolValue.Substring(0, 16) + ' | ConfigCI ' +
                (($roots | ForEach-Object { $_.Substring(0, [Math]::Min(16, $_.Length)) }) -join ',') + ' | gelijk=' + $same) | Out-Host
            $isThirdParty = ($thirdPartyPublisher -ne '' -and $candidate.signer.publisher -eq $thirdPartyPublisher)
            if ($isThirdParty) {
                for ($index = 0; $index -lt $chainCertificates.Count; $index++) {
                    $der = $chainCertificates[$index].RawData
                    $sha256 = Get-CertificateTbsHash -Der $der -Algorithm SHA256
                    $sha384 = Get-CertificateTbsHash -Der $der -Algorithm SHA384
                    $label = @()
                    if ($sha256 -eq $toolValue -or $sha384 -eq $toolValue) { $label += 'is de waarde van de tool (IssuerTBSHash)' }
                    if ($roots -contains $sha256 -or $roots -contains $sha384) { $label += 'is het CertRoot van ConfigCI' }
                    ('  keten ' + ($index + 1) + ': ' + $chainCertificates[$index].GetNameInfo([System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) +
                        ' | TBS SHA-256 ' + $sha256.Substring(0, 16) + ' | TBS SHA-384 ' + $sha384.Substring(0, 16) + ' | ' + ($label -join '; ')) | Out-Host
                }
            }
            # Bij een keten van drie certificaten (blad, CA, root) van een Microsoft- of Azure-CA is de CA het certificaat onder de root; dan moeten de waarden gelijk zijn. De eis geldt niet voor software van de runner
            # waarvoor dat niet vaststaat: [GEMETEN op de runner, runs 51895100475 en 51907996811 van PR 123] Google LLC (een CA van een derde, drie certificaten) gaf een ander CertRoot in ConfigCI (11533EFD tegen 65B1D407
            # van de tool), en een bestand van Microsoft Corporation zonder handtekening in het bestand zelf gaf ConfigCI helemaal geen CertRoot. Welke kandidaten de tool meldt, hangt af van wat de runner draaide en van
            # platform-signers.json (bekende ondertekenaars schuiven op): zonder deze afbakening wisselde de uitkomst van de toets met de gegevens.
            $microsoftChain = ([string] $candidate.signer.issuer) -match '^(Microsoft|Azure)'
            if ($chainCertificates.Count -eq 3 -and $roots.Count -gt 0 -and $microsoftChain) {
                Assert-True $same ('bij een keten van drie certificaten is de TBS-hash van de tool gelijk aan het CertRoot van ConfigCI: ' + $candidate.signer.publisher)
            }
            elseif ($chainCertificates.Count -eq 3 -and -not $same) {
                ('  niet beoordeeld: ' + $candidate.signer.publisher + ' (CA ' + $candidate.signer.issuer + '; ConfigCI gaf ' + $roots.Count + ' CertRoot): geen Microsoft- of Azure-CA of geen waarde van ConfigCI') | Out-Host
            }
        }
    }
    finally {
        if ($null -ne $thumbprint -and $thumbprint -match '^[0-9A-F]{40}$') {
            try { $null = Invoke-WindowsPowerShellLive -Script ('Remove-Item -LiteralPath Cert:\CurrentUser\My\' + $thumbprint + ' -Force') } catch { "Waarschuwing: het testcertificaat kon niet worden verwijderd: $($_.Exception.Message)" | Out-Host }
        }
    }
}

Invoke-ImageTest -Name 'Live: basisbeleiden en aanvulling in auditmodus compileren, laden met CiTool en weer verwijderen' -Action {
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $schema = Join-Path $env:WINDIR 'schemas\CodeIntegrity\cipolicy.xsd'
    ('Aanwezig op de runner: cipolicy.xsd=' + (Test-Path -LiteralPath $schema) +
        '; DefaultWindows_Enforced=' + ($null -ne (Get-RiseCiTemplatePath -Name DefaultWindows_Enforced)) +
        '; AllowAll=' + ($null -ne (Get-RiseCiTemplatePath -Name AllowAll))) | Out-Host
    $work = New-TestWorkspace
    $deployed = New-Object System.Collections.Generic.List[string]
    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    try {
        $script = Join-Path $work 'rise-live.ps1'
        Set-Content -LiteralPath $script -Value 'Write-Output ''RISE''' -Encoding Ascii
        $installDir = Join-Path $work 'install'
        New-Item -ItemType Directory -Path $installDir | Out-Null
        Copy-Item -LiteralPath (Join-Path $env:WINDIR 'System32\whoami.exe') -Destination (Join-Path $installDir 'app.exe')

        $allow = New-RiseAppControlAllowPolicy -OutputPath (Join-Path $work 'base-allow.xml') -Audit -RiseFiles @($script)
        $deny = New-RiseAppControlDenyPolicy -OutputPath (Join-Path $work 'base-deny.xml') -Audit
        $pack = @{
            name = 'rise-live'
            version = '1.0.0'
            installDir = 'C:\Program Files\RISE Live'
            startFiles = @(@{ path = 'app.exe' })
            children = @()
        }
        $supplemental = New-RisePackSupplemental -Pack $pack -BasePolicyId $allow.PolicyId -OutputPath (Join-Path $work 'pack-rise-live.xml') -InstallDir $installDir

        # Veiligheidsgrens: alleen auditversies gaan verder.
        $modes = @(Test-RiseAppControlPolicyMode -Path @($allow.Path, $deny.Path))
        Assert-Equal 'audit,audit' (($modes | ForEach-Object { $_.Mode }) -join ',') 'beide basisbeleiden staan in auditmodus'
        foreach ($mode in $modes) { Assert-True ($mode.Options -contains 3) "optie 3 staat in $($mode.Name)" }

        $items = @(
            [pscustomobject]@{ Name = 'base-allow'; Xml = $allow.Path; Id = $allow.PolicyId }
            [pscustomobject]@{ Name = 'base-deny'; Xml = $deny.Path; Id = $deny.PolicyId }
            [pscustomobject]@{ Name = 'pack-rise-live'; Xml = $supplemental.Path; Id = $supplemental.PolicyId }
        )
        foreach ($item in $items) {
            $compiled = ConvertTo-RiseCip -XmlPath $item.Xml -CipPath (Join-Path $work ($item.Name + '.cip'))
            Assert-True ($compiled.Length -gt 0) "$($item.Name).cip is niet leeg"
            $item | Add-Member -NotePropertyName Cip -NotePropertyValue $compiled.CipPath
        }

        foreach ($item in $items) {
            $null = Invoke-CiToolLive -Arguments @('--update-policy', $item.Cip)
            $deployed.Add($item.Id)
            "Geladen: $($item.Name) ($($item.Id))" | Out-Host
        }
        $loadedAt = Get-Date

        $state = @(Get-RiseAppControlState -PackNames @('rise-live'))
        $state | Select-Object Role, PackName, Type, IsActive, Mode, ModeSource, Status | Format-Table -AutoSize | Out-String | Out-Host

        # Metingen voor het onderzoek, alleen voor het logboek: de JSON van CiTool voor onze beleidsbestanden en de
        # velden van gebeurtenis 3099.
        $deployedKeys = @($deployed | ForEach-Object { $_.Trim('{', '}').ToLowerInvariant() })
        $rawList = (Invoke-CiToolLive -Arguments @('--list-policies', '-json')) -join "`n"
        $listed = $rawList | ConvertFrom-Json
        foreach ($policy in @($listed.Policies)) {
            if ($deployedKeys -contains ([string] $policy.PolicyID).Trim('{', '}').ToLowerInvariant()) {
                ('CiTool JSON: ' + ($policy | ConvertTo-Json -Depth 5 -Compress)) | Out-Host
            }
        }
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-CodeIntegrity/Operational'; Id = 3099 } -MaxEvents 6 -ErrorAction SilentlyContinue)
        foreach ($event in $events) {
            $xml = New-Object System.Xml.XmlDocument
            $xml.LoadXml($event.ToXml())
            $pairs = @($xml.GetElementsByTagName('Data') | ForEach-Object { $_.GetAttribute('Name') + '=' + $_.InnerText })
            ('Gebeurtenis 3099: ' + ($pairs -join '; ')) | Out-Host
        }

        foreach ($role in 'AllowBase', 'DenyBase', 'PackSupplemental') {
            $found = @($state | Where-Object { $_.Role -eq $role })
            Assert-Equal 1 $found.Count "CiTool toont het beleid met de rol $role"
            Assert-True ($found[0].Mode -ne 'enforced') "het beleid met de rol $role is niet gehandhaafd"
        }
        $baseStatus = @(Get-RiseAppControlBaseStatus -State $state)
        Assert-True (-not ($baseStatus | Where-Object { $_.Enforced })) 'geen van de basisbeleiden handhaaft'

        Invoke-AuditEventMeasurement -Work $work -Since $loadedAt.AddSeconds(-2) -ImageRoot $imageRoot
    }
    finally {
        # Eerst de aanvulling, dan de basisbeleiden.
        for ($index = $deployed.Count - 1; $index -ge 0; $index--) {
            try {
                $null = Invoke-CiToolLive -Arguments @('--remove-policy', $deployed[$index])
                "Verwijderd: $($deployed[$index])" | Out-Host
            }
            catch {
                $cleanupErrors.Add($_.Exception.Message)
            }
        }
        Remove-TestWorkspace -Path $work
    }
    Assert-Equal 0 $cleanupErrors.Count ('opruimen van de beleidsbestanden: ' + ($cleanupErrors -join ' | '))
    $remaining = @(Get-RiseAppControlState -PackNames @('rise-live') | Where-Object { $_.Role -in 'AllowBase', 'DenyBase', 'PackSupplemental' -and $_.IsActive -eq $true })
    $remaining | Select-Object Role, IsActive, Status | Format-Table -AutoSize | Out-String | Out-Host
    Assert-Equal 0 $remaining.Count 'na het verwijderen is er geen beleid van RISE meer actief'
}

Invoke-ImageTest -Name 'Live: de ondertekenaars van de programma''s van de Azure Guest Agent op de runner, zonder gebeurtenissen' -Action {
    # Een meting voor proef 2, geen controle: de handtekening van de bestanden zelf en het CertRoot dat ConfigCI ervoor
    # maakt. platform-signers.json blijft ongewijzigd; een mens zet de status.
    Assert-True (Test-RiseConfigCiAvailable) 'ConfigCI hoort op de runner te staan'
    $agentDirectory = @(Get-ChildItem -Path 'C:\WindowsAzure\GuestAgent_*' -Directory -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1)
    if ($agentDirectory.Count -eq 0) {
        'Statische meting: geen map C:\WindowsAzure\GuestAgent_* op de runner' | Out-Host
        return
    }
    $files = @(Get-ChildItem -LiteralPath $agentDirectory[0].FullName -File -Filter '*.exe' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 20)
    "Statische meting: $($agentDirectory[0].Name), $($files.Count) programma's" | Out-Host
    $nameType = [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName
    foreach ($file in $files) {
        $signature = Get-AuthenticodeSignature -LiteralPath $file.FullName
        $leaf = ''
        $issuer = ''
        if ($null -ne $signature.SignerCertificate) {
            $leaf = $signature.SignerCertificate.GetNameInfo($nameType, $false)
            $issuer = $signature.SignerCertificate.GetNameInfo($nameType, $true)
        }
        $info = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($file.FullName)
        $roots = @()
        try {
            $inventory = Get-RiseCiFileInventory -Files @($file.FullName) -Level FilePublisher -NoProductName
            $roots = @($inventory.Signers | ForEach-Object { [string] $_.RootValue } | Where-Object { $_ } | Select-Object -Unique)
        }
        catch {
            "  ConfigCI-scan niet gelukt voor $($file.Name): $($_.Exception.Message)" | Out-Host
        }
        "  $($file.Name) | versie $($info.FileVersion) | origineel $($info.OriginalFilename) | status $($signature.Status) | uitgever $leaf | CA $issuer | CertRoot (ConfigCI) $($roots -join ',')" | Out-Host
    }
}

Write-TestSummary
