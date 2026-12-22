Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')

# De toets van image\tools\Get-AppControlAuditSigners.ps1. De gebeurtenissen komen hier uit twee bronnen:
# zelfgemaakte XML met de veldnamen van de gebeurtenissen 3076, 3077 en 3089 (providermetadata van Windows),
# en voorbeeldgebeurtenissen die op de runner van GitHub zijn gemeten (image\tests\fixtures\appcontrol-audit).
$toolPath = Join-Path (Get-ImageRoot) 'tools\Get-AppControlAuditSigners.ps1'
$fixtureRoot = Join-Path $PSScriptRoot 'fixtures\appcontrol-audit'
$workspace = New-TestWorkspace
$computerName = 'machine-naam-test'

function Assert-Number {
    # JSON geeft gehele getallen als Int64; Assert-Equal vergelijkt ook het type.
    param([Parameter(Mandatory)] [int] $Expected, [Parameter(Mandatory)] [object] $Actual, [Parameter(Mandatory)] [string] $Message)
    Assert-Equal $Expected ([int] $Actual) $Message
}

function Get-ActivityId {
    param([Parameter(Mandatory)] [int] $Number)
    return ('{{00000000-0000-0000-0000-{0:D12}}}' -f $Number)
}

function New-DataXml {
    param([Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary] $Fields)
    $builder = New-Object System.Text.StringBuilder
    foreach ($name in $Fields.Keys) {
        [void] $builder.Append('<Data Name="' + $name + '">' + [System.Security.SecurityElement]::Escape([string] $Fields[$name]) + '</Data>')
    }
    return $builder.ToString()
}

function New-EventXml {
    param(
        [Parameter(Mandatory)] [int] $Id,
        [Parameter(Mandatory)] [int] $Version,
        [Parameter(Mandatory)] [int] $Record,
        [Parameter(Mandatory)] [int] $Activity,
        [Parameter(Mandatory)] [System.Collections.Specialized.OrderedDictionary] $Fields
    )
    $time = '2026-01-01T00:00:{0:D2}.0000000Z' -f ($Record % 60)
    $correlation = ''
    if ($Activity -gt 0) { $correlation = '<Correlation ActivityID="' + (Get-ActivityId -Number $Activity) + '" />' }
    return ('<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><Provider Name="Microsoft-Windows-CodeIntegrity" />' +
        '<EventID>' + $Id + '</EventID><Version>' + $Version + '</Version><TimeCreated SystemTime="' + $time + '" />' +
        '<EventRecordID>' + $Record + '</EventRecordID>' + $correlation + '<Execution ProcessID="4" ThreadID="8" />' +
        '<Channel>Microsoft-Windows-CodeIntegrity/Operational</Channel><Computer>' + $computerName + '</Computer><Security UserID="S-1-5-18" /></System>' +
        '<EventData>' + (New-DataXml -Fields $Fields) + '</EventData></Event>')
}

function New-FileEvent {
    # Een gebeurtenis 3076 (of 3077) met de veldnamen van versie 5.
    param(
        [Parameter(Mandatory)] [int] $Record,
        [Parameter(Mandatory)] [int] $Activity,
        [Parameter(Mandatory)] [string] $Path,
        [int] $Id = 3076,
        [string] $Original = '',
        [string] $Version = '',
        [string] $Product = '',
        [string] $Policy = 'RISE-AppControl-Allow-Audit',
        [string] $Hash = ('AB' * 32)
    )
    $fields = [ordered]@{
        'FileNameLength' = $Path.Length
        'File Name' = $Path
        'ProcessNameLength' = 20
        'Process Name' = '\Device\HarddiskVolume3\Windows\System32\svchost.exe'
        'Requested Signing Level' = '8'
        'Validated Signing Level' = '1'
        'Status' = '0xC0E90002'
        'SHA256 Hash Size' = '32'
        'SHA256 Hash' = $Hash
        'SHA256 Flat Hash Size' = '32'
        'SHA256 Flat Hash' = ('CD' * 32)
        'USN' = '0'
        'SI Signing Scenario' = '1'
        'PolicyName' = $Policy
        'PolicyID' = 'RISE-1.0.0.0'
        'OriginalFileName' = $Original
        'ProductName' = $Product
        'FileVersion' = $Version
        'PolicyGUID' = '{00000000-0000-0000-0000-000000000901}'
        'UserWriteable' = 'false'
    }
    return (New-EventXml -Id $Id -Version 5 -Record $Record -Activity $Activity -Fields $fields)
}

function New-SignatureEvent {
    # Een gebeurtenis 3089 met de veldnamen van versie 3. Total 0 is een ongetekend bestand.
    param(
        [Parameter(Mandatory)] [int] $Record,
        [Parameter(Mandatory)] [int] $Activity,
        [int] $Total = 1,
        [int] $Index = 0,
        [string] $Publisher = 'Test Uitgever',
        [string] $Issuer = 'Test CA',
        [string] $PublisherTbs = ('11' * 32),
        [string] $IssuerTbs = ('22' * 32),
        [string] $Ekus = '01082B06010505070303',
        [string] $VerificationError = '0',
        [switch] $Unsigned,
        [switch] $SelfSigned
    )
    $fields = [ordered]@{
        'TotalSignatureCount' = $Total
        'Signature' = $Index
        'CacheState' = '25'
        'Hash Size' = '32'
        'Hash' = ('AB' * 32)
        'PageHash' = 'false'
        'SignatureType' = '1'
        'ValidatedSigningLevel' = '1'
        'VerificationError' = $VerificationError
        'Flags' = '0'
        'PolicyBits' = '16'
        'NotValidBefore' = '2024-01-01T00:00:00.0000000Z'
        'NotValidAfter' = '2027-01-01T23:59:59.0000000Z'
        'PublisherNameLength' = $Publisher.Length
        'PublisherName' = $Publisher
        'IssuerNameLength' = $Issuer.Length
        'IssuerName' = $Issuer
        'PublisherTBSHashSize' = '32'
        'PublisherTBSHash' = $PublisherTbs
        'IssuerTBSHashSize' = '32'
        'IssuerTBSHash' = $IssuerTbs
        'OPUSInfoLength' = '4'
        'OPUSInfo' = 'None'
        'EKUsSize' = '10'
        'EKUs' = $Ekus
        'KnownRoot' = '1'
    }
    if ($Total -eq 0) {
        # De vorm die Learn beschrijft: een ongetekend bestand heeft een gebeurtenis met TotalSignatureCount 0.
        $fields = [ordered]@{ 'TotalSignatureCount' = 0; 'Signature' = 0; 'CacheState' = '25'; 'Hash Size' = '32'; 'Hash' = ('AB' * 32); 'PageHash' = 'false'; 'SignatureType' = '0'; 'ValidatedSigningLevel' = '1'; 'VerificationError' = '3' }
    }
    if ($Unsigned) {
        # De vorm die op de runner is gemeten: TotalSignatureCount 1, SignatureType 0, uitgever 'Unknown' en lege TBS-hashes.
        $fields['TotalSignatureCount'] = 1
        $fields['SignatureType'] = '0'
        $fields['PublisherName'] = 'Unknown'
        $fields['IssuerName'] = 'Unknown'
        $fields['PublisherTBSHashSize'] = '0'
        $fields['PublisherTBSHash'] = ''
        $fields['IssuerTBSHashSize'] = '0'
        $fields['IssuerTBSHash'] = ''
        $fields['EKUsSize'] = '0'
        $fields['EKUs'] = ''
        $fields['KnownRoot'] = '0'
        $fields['VerificationError'] = '21'
    }
    if ($SelfSigned) {
        # Een zelf ondertekend bestand heeft de TBS-hash van het eigen certificaat maar geen die van een CA.
        $fields['IssuerTBSHashSize'] = '0'
        $fields['IssuerTBSHash'] = ''
        $fields['KnownRoot'] = '2'
        $fields['VerificationError'] = '21'
    }
    return (New-EventXml -Id 3089 -Version 3 -Record $Record -Activity $Activity -Fields $fields)
}

function New-OtherEvent {
    return (New-EventXml -Id 3099 -Version 0 -Record 900 -Activity 0 -Fields ([ordered]@{ 'PolicyNameBuffer' = 'Beleid'; 'PolicyGUID' = '{00000000-0000-0000-0000-000000000902}'; 'Options' = '0x10004' }))
}

function Write-EventFile {
    param([Parameter(Mandatory)] [string] $Path, [Parameter(Mandatory)] [string[]] $Events, [ValidateSet('Fragment', 'Wrapper', 'Declaration')] [string] $Shape = 'Fragment')
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { New-Item -ItemType Directory -Path $directory -Force | Out-Null }
    $text = $Events -join "`n"
    if ($Shape -eq 'Wrapper') { $text = '<Events>' + $text + '</Events>' }
    if ($Shape -eq 'Declaration') { $text = '<?xml version="1.0" encoding="utf-8"?><Events>' + $text + '</Events>' }
    [System.IO.File]::WriteAllText($Path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Tool {
    param([Parameter(Mandatory)] [string] $Path, [string] $ExistingSigners, [switch] $Compress)
    $arguments = @{ Path = $Path }
    if ($ExistingSigners) { $arguments['ExistingSigners'] = $ExistingSigners }
    if ($Compress) { $arguments['Compress'] = $true }
    return [string] (& $toolPath @arguments)
}

function Get-Result {
    param([Parameter(Mandatory)] [string] $Path, [string] $ExistingSigners)
    return (Invoke-Tool -Path $Path -ExistingSigners $ExistingSigners | ConvertFrom-Json)
}

# Een vaste verzameling gebeurtenissen met platformbestanden, een bestand van RISE, een onbekend bestand en een
# bestand zonder handtekening. Volume 3 is het systeemvolume.
$vol = '\Device\HarddiskVolume3'
$agentPath = $vol + '\WindowsAzure\GuestAgent_2.7.41491.1071_2026-01-01_000000\WindowsAzureGuestAgent.exe'
$agentDll = $vol + '\WindowsAzure\GuestAgent_2.7.41491.1071_2026-01-01_000000\Microsoft.WindowsAzure.GuestAgent.dll'
$pluginPath = $vol + '\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\1.0.0.1\AADLoginForWindowsHandler.exe'
$rdPath = $vol + '\Program Files\Microsoft RDInfra\RDAgent_1.0.9\RDAgent.exe'
$risePath = $vol + '\Program Files\RISE\Shell\RiseShell.exe'
$tempPath = $vol + '\Users\student\AppData\Local\Temp\hulp.exe'
$unsignedPath = $vol + '\Users\student\AppData\Local\Temp\zonder-handtekening.exe'
$mixedPath = $vol + '\Program Files\Elders\gemengd.exe'

$baseEvents = @(
    (New-FileEvent -Record 1 -Activity 1 -Path $agentPath -Original 'WindowsAzureGuestAgent.exe' -Version '2.7.41491.1071' -Product 'Windows Azure Guest Agent')
    (New-SignatureEvent -Record 2 -Activity 1 -Publisher 'Platform Uitgever' -Issuer 'Platform CA' -IssuerTbs ('33' * 32))
    (New-FileEvent -Record 3 -Activity 2 -Path $agentDll -Original 'Microsoft.WindowsAzure.GuestAgent.dll' -Version '2.7.41491.1071' -Product 'Windows Azure Guest Agent')
    (New-SignatureEvent -Record 4 -Activity 2 -Publisher 'Platform Uitgever' -Issuer 'Platform CA' -IssuerTbs ('33' * 32))
    (New-FileEvent -Record 5 -Activity 3 -Path $unsignedPath -Original 'zonder-handtekening.exe')
    (New-SignatureEvent -Record 6 -Activity 3 -Unsigned)
    (New-FileEvent -Record 7 -Activity 4 -Path $risePath -Original 'RiseShell.exe')
    (New-SignatureEvent -Record 8 -Activity 4 -Total 0)
    (New-FileEvent -Record 9 -Activity 5 -Path $tempPath -Original 'hulp.exe' -Version '1.0.0.0' -Product 'Hulp')
    (New-SignatureEvent -Record 10 -Activity 5 -Publisher 'Onbekende Uitgever' -Issuer 'Onbekende CA' -IssuerTbs ('44' * 32))
)

try {
    Invoke-ImageTest -Name 'Invoer: een bestand, een wortelelement, een XML-verklaring en een map met submappen geven dezelfde uitvoer' -Action {
        $fragment = Join-Path $workspace 'vorm1\events.xml'
        $wrapper = Join-Path $workspace 'vorm2\events.xml'
        $declaration = Join-Path $workspace 'vorm3\events.xml'
        Write-EventFile -Path $fragment -Events $baseEvents -Shape Fragment
        Write-EventFile -Path $wrapper -Events $baseEvents -Shape Wrapper
        Write-EventFile -Path $declaration -Events $baseEvents -Shape Declaration
        for ($i = 0; $i -lt $baseEvents.Count; $i++) {
            $sub = if ($i % 2 -eq 0) { 'a' } else { 'b\diep' }
            Write-EventFile -Path (Join-Path $workspace ('vorm4\' + $sub + '\gebeurtenis' + $i + '.xml')) -Events @($baseEvents[$i])
        }
        $expected = Invoke-Tool -Path $fragment
        Assert-Equal $expected (Invoke-Tool -Path $wrapper) 'met een wortelelement'
        Assert-Equal $expected (Invoke-Tool -Path $declaration) 'met een XML-verklaring'
        Assert-Equal $expected (Invoke-Tool -Path (Join-Path $workspace 'vorm4')) 'een bestand per gebeurtenis in een map'
        $result = $expected | ConvertFrom-Json
        Assert-Number 10 $result.events.read 'tien gebeurtenissen gelezen'
        Assert-Number 5 $result.events.audit3076 'vijf gebeurtenissen 3076'
        Assert-Number 5 $result.events.signature3089 'vijf gebeurtenissen 3089'
    }

    Invoke-ImageTest -Name 'Invoer: een pad dat niet bestaat, ongeldige XML en een DTD worden geweigerd, een lege map geeft een leeg resultaat' -Action {
        Assert-Throws -Action { Invoke-Tool -Path (Join-Path $workspace 'bestaat-niet') } -Pattern 'bestaat niet' -Message 'een pad dat niet bestaat'
        $bad = Join-Path $workspace 'kapot\events.xml'
        Write-EventFile -Path $bad -Events @('<Event><System><EventID>3076</EventID>') -Shape Fragment
        Assert-Throws -Action { Invoke-Tool -Path $bad } -Pattern 'Geen geldige XML in events.xml' -Message 'ongeldige XML'
        $dtd = Join-Path $workspace 'dtd\events.xml'
        New-Item -ItemType Directory -Path (Split-Path -Parent $dtd) -Force | Out-Null
        [System.IO.File]::WriteAllText($dtd, '<!DOCTYPE Events [<!ENTITY a "b">]><Events>' + $baseEvents[0] + '</Events>')
        Assert-Throws -Action { Invoke-Tool -Path $dtd } -Pattern 'Geen geldige XML' -Message 'een DTD'
        $empty = Join-Path $workspace 'leeg'
        New-Item -ItemType Directory -Path $empty | Out-Null
        $result = Get-Result -Path $empty
        Assert-Number 0 $result.events.read 'geen gebeurtenissen'
        Assert-Equal 0 @($result.candidates).Count 'geen kandidaten'
        Assert-True (@($result.notes | Where-Object { $_ -like '*geen gebeurtenissen*' }).Count -eq 1) 'een opmerking over het ontbreken'
    }

    Invoke-ImageTest -Name 'Classificatie: platform, RISE of onbekend op grond van het pad, ook als de map op RISE begint' -Action {
        $paths = @(
            @{ Path = $agentPath; Class = 'platform'; Component = 'azure-guest-agent' }
            @{ Path = $pluginPath; Class = 'platform'; Component = 'azure-extension-handlers' }
            @{ Path = $rdPath; Class = 'platform'; Component = 'avd' }
            @{ Path = $vol + '\DeployAgent\Script-SetupSessionHost.exe'; Class = 'platform'; Component = 'avd' }
            @{ Path = $vol + '\WindowsAzure\Config\iets.exe'; Class = 'platform'; Component = $null }
            @{ Path = $risePath; Class = 'RISE'; Component = $null }
            @{ Path = $vol + '\RISE\bin\controle.exe'; Class = 'RISE'; Component = $null }
            @{ Path = $vol + '\Program Files\RISE Testapp\testapp.exe'; Class = 'onbekend'; Component = $null }
            @{ Path = $vol + '\ProgramData\RISE\x.exe'; Class = 'onbekend'; Component = $null }
            @{ Path = $tempPath; Class = 'onbekend'; Component = $null }
            @{ Path = 'D:\Data\WindowsAzure\x.exe'; Class = 'onbekend'; Component = $null }
        )
        $events = @()
        for ($i = 0; $i -lt $paths.Count; $i++) { $events += (New-FileEvent -Record ($i + 1) -Activity ($i + 1) -Path $paths[$i].Path) }
        $file = Join-Path $workspace 'klassen\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        Assert-Equal $paths.Count @($result.unsigned).Count 'elk bestand zonder 3089 staat in de lijst'
        foreach ($item in $paths) {
            $leaf = $item.Path.Substring($item.Path.LastIndexOf('\') + 1)
            $found = @($result.unsigned | Where-Object { $_.fileName -eq $leaf -and $_.path -like ('*' + $item.Path.Substring($item.Path.IndexOf('\', 8))) })
            if ($found.Count -eq 0) { $found = @($result.unsigned | Where-Object { $_.fileName -eq $leaf }) }
            Assert-True ($found.Count -ge 1) "gevonden: $($item.Path)"
            Assert-Equal $item.Class $found[0].classification "klasse van $($item.Path)"
            Assert-Equal $item.Component $found[0].component "component van $($item.Path)"
            Assert-Equal 'no-signature-event' $found[0].reason 'zonder 3089 is de reden: geen gebeurtenis voor de handtekening'
        }
    }

    Invoke-ImageTest -Name 'Volume: de schijf met de mappen van Windows wordt C:, een andere schijf blijft een apparaatpad' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path ($vol + '\Windows\Temp\a.exe'))
            (New-FileEvent -Record 2 -Activity 2 -Path ($vol + '\Program Files\Elders\b.exe'))
            (New-FileEvent -Record 3 -Activity 3 -Path '\Device\HarddiskVolume5\Werk\c.exe')
        )
        $file = Join-Path $workspace 'volume\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        $paths = @($result.unsigned | ForEach-Object { $_.path })
        Assert-True ($paths -contains 'C:\Windows\Temp\a.exe') 'volume 3 is C:'
        Assert-True ($paths -contains 'C:\Program Files\Elders\b.exe') 'ook de tweede map'
        Assert-True ($paths -contains '\Device\HarddiskVolume5\Werk\c.exe') 'volume 5 blijft staan'
        Assert-True (@($result.notes | Where-Object { $_ -like '*HarddiskVolume3*als C:*' }).Count -eq 1) 'de opmerking noemt de keuze'
        $none = Join-Path $workspace 'volume2\events.xml'
        Write-EventFile -Path $none -Events @((New-FileEvent -Record 1 -Activity 1 -Path '\Device\HarddiskVolume5\Werk\c.exe'))
        $noneResult = Get-Result -Path $none
        Assert-Equal '\Device\HarddiskVolume5\Werk\c.exe' $noneResult.unsigned[0].path 'zonder bekende mappen blijft het apparaatpad staan'
    }

    Invoke-ImageTest -Name 'Ondertekenaar: de velden die platform-signers.json nodig heeft, met bestanden en waarnemingen' -Action {
        $file = Join-Path $workspace 'basis\events.xml'
        Write-EventFile -Path $file -Events $baseEvents
        $result = Get-Result -Path $file
        Assert-Equal 2 @($result.candidates).Count 'twee kandidaten'
        $platform = $result.candidates[0]
        Assert-Equal 'platform' $platform.classification 'de platformondertekenaar staat vooraan'
        Assert-Equal 'azure-guest-agent' $platform.component 'component'
        Assert-Equal 'Platform CA' $platform.signer.name 'name is de CA onder het bladcertificaat'
        Assert-Equal 'Platform Uitgever' $platform.signer.publisher 'publisher is het bladcertificaat'
        Assert-Equal 'TBS' $platform.signer.certRoot.type 'type'
        Assert-Equal ('33' * 32) $platform.signer.certRoot.value 'TBS-hash van de CA'
        Assert-Equal 'Platform CA' $platform.signer.issuer 'issuer'
        Assert-Equal 1 @($platform.signer.ekus).Count 'een EKU'
        Assert-Equal '1.3.6.1.5.5.7.3.3' $platform.signer.ekus[0].oid 'OID van codeondertekening'
        Assert-Equal '01082B06010505070303' $platform.signer.ekus[0].value 'waarde voor het beleid'
        $names = @($platform.signer.files | ForEach-Object { $_.fileName })
        Assert-Equal 'Microsoft.WindowsAzure.GuestAgent.dll,WindowsAzureGuestAgent.exe' ($names -join ',') 'bestandsnamen uit de originele bestandsnaam'
        Assert-Equal '2.7.41491.1071' $platform.signer.files[0].minimumFileVersion 'minimale versie'
        Assert-Equal 'Windows Azure Guest Agent' $platform.signer.files[0].productName 'productnaam'
        Assert-Equal 'none' $platform.coverage 'nog niet vastgesteld'
        Assert-Equal 0 @($platform.knownBy).Count 'niet bekend'
        Assert-Number 2 $platform.observed.events 'twee gebeurtenissen'
        Assert-Equal 'RISE-AppControl-Allow-Audit' $platform.observed.policies[0] 'beleid'
        Assert-Equal '0' $platform.observed.verificationErrors[0] 'verificatiefout 0'
        $first = $platform.observed.files[0]
        Assert-Equal 'C:\WindowsAzure\GuestAgent_2.7.41491.1071_2026-01-01_000000\Microsoft.WindowsAzure.GuestAgent.dll' $first.path 'pad met C:'
        Assert-Number 1 $first.count 'aantal'
        Assert-Equal 'platform' $first.classification 'klasse van het bestand'
        Assert-Equal 'original' $first.fileNameSource 'de naam komt uit de versie-informatie'
        $other = $result.candidates[1]
        Assert-Equal 'onbekend' $other.classification 'de andere ondertekenaar is onbekend'
        Assert-Equal 'Onbekende Uitgever' $other.signer.publisher 'uitgever'
        $unsigned = @($result.unsigned | ForEach-Object { $_.fileName })
        Assert-Equal 'RiseShell.exe,zonder-handtekening.exe' ($unsigned -join ',') 'zonder handtekening: RISE eerst, dan onbekend'
        Assert-Equal 'RISE' $result.unsigned[0].classification 'RiseShell is van RISE'
        Assert-Equal 'unsigned' $result.unsigned[0].reason 'TotalSignatureCount 0 (de vorm die Learn beschrijft) is ongetekend'
        Assert-Equal 'unsigned' $result.unsigned[1].reason 'de gemeten vorm (TotalSignatureCount 1, uitgever Unknown, lege TBS-hashes) is ongetekend'
        Assert-True ($null -eq $result.unsigned[1].signature) 'een ongetekend bestand heeft geen gegevens over een handtekening'
        Assert-Equal ('AB' * 32) $result.unsigned[1].sha256[0] 'hash voor een hash-regel'
    }

    Invoke-ImageTest -Name 'EKU''s: meerdere waarden, en een afgebroken waarde geeft geen EKU' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path ($vol + '\Windows\x\a.exe') -Original 'a.exe')
            (New-SignatureEvent -Record 2 -Activity 1 -Ekus '02082B060105050703030A2B0601040182370A0306')
            (New-FileEvent -Record 3 -Activity 2 -Path ($vol + '\Windows\x\b.exe') -Original 'b.exe')
            (New-SignatureEvent -Record 4 -Activity 2 -Publisher 'Andere Uitgever' -Ekus '01FF2B06')
        )
        $file = Join-Path $workspace 'eku\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        $withTwo = @($result.candidates | Where-Object { $_.signer.publisher -eq 'Test Uitgever' })[0]
        Assert-Equal '1.3.6.1.5.5.7.3.3,1.3.6.1.4.1.311.10.3.6' (@($withTwo.signer.ekus | ForEach-Object { $_.oid }) -join ',') 'twee OID''s, gesorteerd op waarde'
        Assert-Equal '010A2B0601040182370A0306' (@($withTwo.signer.ekus | Where-Object { $_.oid -eq '1.3.6.1.4.1.311.10.3.6' })[0].value) 'waarde zoals in een beleidsbestand'
        $broken = @($result.candidates | Where-Object { $_.signer.publisher -eq 'Andere Uitgever' })[0]
        Assert-Equal 0 @($broken.signer.ekus).Count 'een afgebroken waarde geeft geen EKU'
        Assert-True (@($result.notes | Where-Object { $_ -like '*EKU*' }).Count -eq 1) 'een opmerking over ontbrekende EKU''s'
    }

    Invoke-ImageTest -Name 'Handtekeningen: dubbel ondertekend telt onder beide ondertekenaars, een foutieve handtekening wordt gemeld' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path ($vol + '\Windows\x\dubbel.exe') -Original 'dubbel.exe')
            (New-SignatureEvent -Record 2 -Activity 1 -Total 2 -Index 0 -Publisher 'Uitgever Een' -Issuer 'CA Een' -IssuerTbs ('55' * 32))
            (New-SignatureEvent -Record 3 -Activity 1 -Total 2 -Index 1 -Publisher 'Uitgever Twee' -Issuer 'CA Twee' -IssuerTbs ('66' * 32) -VerificationError '7')
        )
        $file = Join-Path $workspace 'dubbel\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        Assert-Equal 2 @($result.candidates).Count 'twee kandidaten voor een bestand'
        foreach ($candidate in $result.candidates) { Assert-Equal 'dubbel.exe' $candidate.signer.files[0].fileName 'hetzelfde bestand' }
        $second = @($result.candidates | Where-Object { $_.signer.publisher -eq 'Uitgever Twee' })[0]
        Assert-Equal '7' $second.observed.verificationErrors[0] 'verificatiefout 7 (ongeldige hoofdcertificaat)'
        Assert-Equal '7' (@($second.observed.signatureProblems) -join ',') 'een andere fout dan 0, 21 of 26 is een echt probleem met de handtekening'
        $firstSigner = @($result.candidates | Where-Object { $_.signer.publisher -eq 'Uitgever Een' })[0]
        Assert-Equal 0 @($firstSigner.observed.signatureProblems).Count 'de eerste handtekening is in orde'
        Assert-Equal 0 @($result.unsigned).Count 'het bestand is niet ongetekend'
    }

    Invoke-ImageTest -Name 'Zelf ondertekend en ongetekend: geen kandidaat-ondertekenaar, wel de reden en de hashes voor een hash-regel' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path ($vol + '\Users\student\AppData\Local\Temp\eigen.exe') -Original 'eigen.exe')
            (New-SignatureEvent -Record 2 -Activity 1 -Publisher 'Eigen Uitgever' -Issuer 'Eigen Uitgever' -SelfSigned)
            (New-FileEvent -Record 3 -Activity 2 -Path ($vol + '\Users\student\AppData\Local\Temp\kaal.exe') -Original 'kaal.exe')
            (New-SignatureEvent -Record 4 -Activity 2 -Unsigned)
        )
        $file = Join-Path $workspace 'zelf\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        Assert-Equal 0 @($result.candidates).Count 'geen kandidaat-ondertekenaar'
        Assert-Equal 2 @($result.unsigned).Count 'twee bestanden zonder bruikbare handtekening'
        $self = @($result.unsigned | Where-Object { $_.fileName -eq 'eigen.exe' })[0]
        Assert-Equal 'self-signed' $self.reason 'reden: zelf ondertekend (geen TBS-hash van een CA)'
        Assert-Equal 'Eigen Uitgever' $self.signature.publisher 'uitgever uit het eigen certificaat'
        Assert-Equal ('11' * 32) $self.signature.publisherTbs 'TBS-hash van het eigen certificaat'
        Assert-Equal '2' $self.signature.knownRoot 'KnownRoot 2'
        Assert-Equal ('AB' * 32) $self.sha256[0] 'hash voor een hash-regel'
        $plain = @($result.unsigned | Where-Object { $_.fileName -eq 'kaal.exe' })[0]
        Assert-Equal 'unsigned' $plain.reason 'reden: ongetekend'
        Assert-True ($null -eq $plain.signature) 'geen gegevens over een handtekening'
    }

    Invoke-ImageTest -Name 'Gemeten gebeurtenissen van de runner: bestand van het platform, ondertekenaar van een derde, zelf ondertekend en ongetekend' -Action {
        $text = Invoke-Tool -Path $fixtureRoot
        Assert-True ($text -cmatch '^[\x00-\x7F]*$') 'de uitvoer is zuiver ASCII, ook met tekens als het registered-teken in de productnaam'
        $result = $text | ConvertFrom-Json
        Assert-Number 8 $result.events.read 'acht gebeurtenissen gelezen'
        Assert-Number 4 $result.events.audit3076 'vier gebeurtenissen 3076'
        Assert-Number 4 $result.events.signature3089 'vier gebeurtenissen 3089'
        Assert-Number 0 $result.events.unlinked3089 'elke 3089 hoort bij een 3076 (zelfde ActivityID)'
        Assert-Equal '5' (@($result.events.versions.'3076') -join ',') 'versie van 3076'
        Assert-Equal '3' (@($result.events.versions.'3089') -join ',') 'versie van 3089'
        Assert-Equal 'RISE-AppControl-Allow-Audit' ($result.policies -join ',') 'het auditbeleid'

        Assert-Equal 2 @($result.candidates).Count 'twee kandidaat-ondertekenaars: het platformbestand en het bestand van de derde partij'
        $platform = $result.candidates[0]
        Assert-Equal 'platform' $platform.classification 'een bestand onder WindowsAzure\GuestAgent_ is platform'
        Assert-Equal 'azure-guest-agent' $platform.component 'component'
        Assert-Equal 'Microsoft Corporation' $platform.signer.publisher 'uitgever'
        Assert-Equal 'Microsoft Code Signing PCA 2024' $platform.signer.name 'de CA onder het bladcertificaat'
        Assert-Equal 96 $platform.signer.certRoot.value.Length 'een TBS-hash van 48 bytes (SHA-384)'
        Assert-Equal '1.3.6.1.5.5.7.3.3,1.3.6.1.4.1.311.76.8.1' (@($platform.signer.ekus | ForEach-Object { $_.oid }) -join ',') 'twee EKU''s uit een blob met twee waarden'
        Assert-Equal 'apisetstub' $platform.signer.files[0].fileName 'de originele bestandsnaam heeft geen extensie'
        Assert-Equal '10.0.18362.1' $platform.signer.files[0].minimumFileVersion 'versie'
        $registered = [string] [char] 0xAE
        Assert-Equal ('Microsoft' + $registered + ' Windows' + $registered + ' Operating System') $platform.signer.files[0].productName 'de productnaam met niet-ASCII-tekens komt ongeschonden terug'
        Assert-Equal 'C:\WindowsAzure\GuestAgent_2.7.41491.1243_2026-12-13_210341\api-ms-win-core-file-l2-1-0.dll' $platform.observed.files[0].path 'het pad met C:'
        Assert-Equal '7' (@($platform.observed.knownRoot) -join ',') 'KnownRoot 7'

        $candidate = $result.candidates[1]
        Assert-Equal 'OpenJS Foundation' $candidate.signer.publisher 'uitgever'
        Assert-Equal 'Microsoft ID Verified CS EOC CA 03' $candidate.signer.name 'de CA onder het bladcertificaat'
        Assert-Equal 'TBS' $candidate.signer.certRoot.type 'type'
        Assert-Equal 96 $candidate.signer.certRoot.value.Length 'een TBS-hash van 48 bytes (SHA-384)'
        Assert-Equal 3 @($candidate.signer.ekus).Count 'drie EKU''s'
        Assert-True (@($candidate.signer.ekus | Where-Object { $_.oid -eq '1.3.6.1.5.5.7.3.3' -and $_.value -eq '01082B06010505070303' }).Count -eq 1) 'codeondertekening'
        Assert-Equal 'node.exe' $candidate.signer.files[0].fileName 'de bestandsnaam komt uit OriginalFileName, niet uit het pad (thirdparty.exe)'
        Assert-Equal '22.24.0.0' $candidate.signer.files[0].minimumFileVersion 'versie'
        Assert-Equal 'Node.js' $candidate.signer.files[0].productName 'productnaam'
        Assert-Equal 'onbekend' $candidate.classification 'een tijdelijke map is geen platform'
        Assert-Equal '21' (@($candidate.observed.verificationErrors) -join ',') 'VerificationError 21 is het gewone gevolg van de auditmodus'
        Assert-Equal 0 @($candidate.observed.signatureProblems).Count 'geen echt probleem met de handtekening'
        $expectedPath = 'C:' + '\Users\student\AppData\Local\Temp\rise-audit-test\rise-audit-programs\thirdparty.exe'
        Assert-Equal $expectedPath $candidate.observed.files[0].path 'het pad met C:'

        Assert-Equal 2 @($result.unsigned).Count 'twee bestanden zonder bruikbare handtekening'
        $self = @($result.unsigned | Where-Object { $_.fileName -eq 'selfsigned.exe' })[0]
        Assert-Equal 'self-signed' $self.reason 'zelf ondertekend: PublisherTBSHash maar geen IssuerTBSHash'
        Assert-Equal 'RISE Audit Test' $self.signature.publisher 'uitgever van het eigen certificaat'
        Assert-Equal 64 $self.sha256[0].Length 'SHA-256 voor een hash-regel'
        $plain = @($result.unsigned | Where-Object { $_.fileName -eq 'unsigned.exe' })[0]
        Assert-Equal 'unsigned' $plain.reason 'ongetekend: 3089 met uitgever Unknown en lege TBS-hashes'
        Assert-True ($null -eq $plain.signature) 'geen gegevens over een handtekening'
    }

    Invoke-ImageTest -Name 'Voorbeeldgebeurtenissen: klein, alleen XML en zonder echte machinegegevens' -Action {
        $fixtureFiles = @(Get-ChildItem -LiteralPath $fixtureRoot -Recurse -File)
        Assert-True ($fixtureFiles.Count -ge 3) 'er zijn voorbeeldgebeurtenissen'
        $allowedGuids = @('4ee76bd8-3cf4-44a0-a0ac-3937643e37a3')
        foreach ($item in $fixtureFiles) {
            Assert-Equal '.xml' $item.Extension.ToLowerInvariant() "alleen XML: $($item.Name)"
            Assert-True ($item.Length -lt 30000) "klein: $($item.Name)"
            $text = Get-Content -LiteralPath $item.FullName -Raw
            foreach ($match in [regex]::Matches($text, '<Computer>([^<]*)</Computer>')) { Assert-Equal 'vm-test' $match.Groups[1].Value "computernaam in $($item.Name)" }
            foreach ($match in [regex]::Matches($text, 'UserID="([^"]*)"')) { Assert-Equal 'S-1-5-18' $match.Groups[1].Value "SID in $($item.Name)" }
            foreach ($match in [regex]::Matches($text, '(?i)\\Users\\([^\\<]+)')) { Assert-Equal 'student' $match.Groups[1].Value.ToLowerInvariant() "gebruikersmap in $($item.Name)" }
            Assert-True ($text -notmatch '(?i)[A-Z]:\\Users\\') "geen pad met stationsletter naar een gebruikersmap in $($item.Name)"
            Assert-True ($text -notmatch '(?i)rise-image-test-[0-9a-f]{32}') "geen werkmap van de runner in $($item.Name)"
            foreach ($match in [regex]::Matches($text, '(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')) {
                $guid = $match.Value.ToLowerInvariant()
                Assert-True (($guid -match '^00000000-0000-0000-0000-') -or ($allowedGuids -contains $guid)) "alleen nul-GUID's en de ID van de provider in $($item.Name): $guid"
            }
        }
    }

    Invoke-ImageTest -Name 'Aantallen: een bestand telt per gebeurtenis, 3077 telt als gehandhaafd, de laagste versie en de gangbare productnaam' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path $agentPath -Original 'WindowsAzureGuestAgent.exe' -Version '2.7.41491.1071' -Product 'Agent')
            (New-FileEvent -Record 2 -Activity 2 -Path $agentPath -Original 'WindowsAzureGuestAgent.exe' -Version '2.7.41491.0900 (build)' -Product 'Agent' -Id 3077 -Policy 'Ander beleid')
            (New-FileEvent -Record 3 -Activity 3 -Path $agentPath -Original 'WindowsAzureGuestAgent.exe' -Version '2.7.41491.1100' -Product 'Anders')
            (New-SignatureEvent -Record 4 -Activity 1 -Publisher 'Platform Uitgever' -Issuer 'Platform CA' -IssuerTbs ('33' * 32))
            (New-SignatureEvent -Record 5 -Activity 2 -Publisher 'Platform Uitgever' -Issuer 'Platform CA' -IssuerTbs ('33' * 32))
            (New-SignatureEvent -Record 6 -Activity 3 -Publisher 'Platform Uitgever' -Issuer 'Platform CA' -IssuerTbs ('33' * 32))
        )
        $file = Join-Path $workspace 'aantallen\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        $observed = $result.candidates[0].observed.files[0]
        Assert-Number 3 $observed.count 'drie gebeurtenissen'
        Assert-Number 1 $observed.enforced 'een gehandhaafd'
        Assert-Equal '2.7.41491.900' $observed.minimumFileVersion 'laagste versie, ontbrekende delen en tekst achter de versie genegeerd'
        Assert-Equal 'Agent' $observed.productName 'meest voorkomende productnaam'
        Assert-Equal 'Ander beleid,RISE-AppControl-Allow-Audit' ($observed.policies -join ',') 'beide beleidsnamen'
        Assert-True (@($result.notes | Where-Object { $_ -like '*3077*' }).Count -eq 1) 'een opmerking over gehandhaafde gebeurtenissen'
        Assert-Number 1 $result.events.block3077 'aantal 3077'
    }

    Invoke-ImageTest -Name 'Dubbele gebeurtenissen tellen een keer; andere gebeurtenissen en een 3089 zonder bestand worden geteld en genegeerd' -Action {
        $events = @($baseEvents) + @($baseEvents) + @(
            (New-OtherEvent)
            (New-SignatureEvent -Record 20 -Activity 99)
        )
        $file = Join-Path $workspace 'dubbel2\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        Assert-Number 22 $result.events.read 'alles gelezen'
        Assert-Number 10 $result.events.duplicates 'tien dubbelen'
        Assert-Number 1 $result.events.skipped 'een gebeurtenis met een ander nummer'
        Assert-Number 1 $result.events.unlinked3089 'een 3089 zonder bestandsgebeurtenis'
        Assert-Number 2 $result.candidates[0].observed.events 'de aantallen zijn die van een keer'
        Assert-True (@($result.notes | Where-Object { $_ -like '*zonder bijbehorende*' }).Count -eq 1) 'een opmerking over de losse 3089'
    }

    Invoke-ImageTest -Name 'Een uitgever met platformbestanden en andere bestanden is gemengd; het deel voor platform-signers.json heeft alleen de platformbestanden' -Action {
        $events = @(
            (New-FileEvent -Record 1 -Activity 1 -Path $agentPath -Original 'WindowsAzureGuestAgent.exe' -Version '1.0.0.0')
            (New-FileEvent -Record 2 -Activity 2 -Path $mixedPath -Original 'gemengd.exe' -Version '1.0.0.0')
            (New-SignatureEvent -Record 3 -Activity 1 -Publisher 'Brede Uitgever' -Issuer 'Brede CA' -IssuerTbs ('77' * 32))
            (New-SignatureEvent -Record 4 -Activity 2 -Publisher 'Brede Uitgever' -Issuer 'Brede CA' -IssuerTbs ('77' * 32))
        )
        $file = Join-Path $workspace 'gemengd\events.xml'
        Write-EventFile -Path $file -Events $events
        $result = Get-Result -Path $file
        $candidate = $result.candidates[0]
        Assert-Equal 'gemengd' $candidate.classification 'gemengd'
        Assert-Equal 'azure-guest-agent' $candidate.component 'de component van het platformbestand'
        Assert-Equal 'WindowsAzureGuestAgent.exe' (@($candidate.signer.files | ForEach-Object { $_.fileName }) -join ',') 'alleen het platformbestand'
        Assert-Equal 2 @($candidate.observed.files).Count 'in de waarnemingen staan beide'
    }

    Invoke-ImageTest -Name 'Bekende ondertekenaars: alleen status vastgesteld met een ondertekenaar telt; het bestand wordt niet gewijzigd' -Action {
        $file = Join-Path $workspace 'bekend\events.xml'
        Write-EventFile -Path $file -Events $baseEvents
        $json = @{
            schemaVersion = 1
            entries = @(
                @{ id = 'azure-guest-agent'; status = 'vastgesteld: test'; signer = @{ name = 'Platform CA'; publisher = 'Platform Uitgever'; certRoot = @{ type = 'TBS'; value = ('33' * 32) }; files = @(@{ fileName = 'windowsazureguestagent.exe' }) } }
                @{ id = 'avd-agent'; status = 'niet vastgesteld; proef 2'; signer = @{ name = 'Onbekende CA'; publisher = 'Onbekende Uitgever'; certRoot = @{ type = 'TBS'; value = ('44' * 32) }; files = @() } }
                @{ id = 'avd-boot-loader'; status = 'niet vastgesteld; proef 2'; signer = $null }
            )
        } | ConvertTo-Json -Depth 8
        $signers = Join-Path $workspace 'bekend\platform-signers.json'
        Set-Content -LiteralPath $signers -Value $json -Encoding UTF8
        $hashBefore = (Get-FileHash -LiteralPath $signers -Algorithm SHA256).Hash
        $result = Get-Result -Path $file -ExistingSigners $signers
        Assert-Equal $hashBefore (Get-FileHash -LiteralPath $signers -Algorithm SHA256).Hash 'platform-signers.json is niet gewijzigd'
        $platform = $result.candidates[0]
        Assert-Equal 'partial' $platform.coverage 'een van de twee bestanden is bekend'
        Assert-Equal 'azure-guest-agent' ($platform.knownBy -join ',') 'bekend onder deze regel'
        $byName = @{}
        foreach ($item in $platform.observed.files) { $byName[$item.fileName] = $item.known }
        Assert-True $byName['WindowsAzureGuestAgent.exe'] 'het genoemde bestand is bekend (hoofdletters tellen niet)'
        Assert-True (-not $byName['Microsoft.WindowsAzure.GuestAgent.dll']) 'het andere bestand niet'
        $unknown = $result.candidates[1]
        Assert-Equal 'none' $unknown.coverage 'een regel met een ondertekenaar maar zonder status vastgesteld telt niet'
        Assert-Equal 0 @($unknown.knownBy).Count 'niet bekend'
        Assert-Throws -Action { Invoke-Tool -Path $file -ExistingSigners (Join-Path $workspace 'bekend\bestaat-niet.json') } -Pattern 'bestaat niet' -Message 'een bestand met bekende ondertekenaars dat ontbreekt'
        $wholePublisher = @{ schemaVersion = 1; entries = @(@{ id = 'azure-guest-agent'; status = 'vastgesteld: test'; signer = @{ name = 'Platform CA'; publisher = 'Platform Uitgever'; certRoot = @{ type = 'TBS'; value = ('33' * 32) }; files = @() } }) } | ConvertTo-Json -Depth 8
        $wholePath = Join-Path $workspace 'bekend\hele-uitgever.json'
        Set-Content -LiteralPath $wholePath -Value $wholePublisher -Encoding UTF8
        Assert-Equal 'full' (Get-Result -Path $file -ExistingSigners $wholePath).candidates[0].coverage 'zonder bestandenlijst is alles van de uitgever bekend'
    }

    Invoke-ImageTest -Name 'Deterministisch: een andere volgorde en een andere map geven dezelfde uitvoer, zonder pad of computernaam' -Action {
        $first = Join-Path $workspace 'det1\x\events.xml'
        $second = Join-Path $workspace 'det2\ander-pad\diep\gebeurtenissen.xml'
        Write-EventFile -Path $first -Events $baseEvents
        $reversed = @($baseEvents.Clone())
        [array]::Reverse($reversed)
        Write-EventFile -Path $second -Events $reversed -Shape Wrapper
        $jsonFirst = Invoke-Tool -Path $first
        $jsonSecond = Invoke-Tool -Path $second
        Assert-Equal $jsonFirst $jsonSecond 'de volgorde van de gebeurtenissen en de plaats van het bestand tellen niet'
        foreach ($text in $jsonFirst, $jsonSecond) {
            Assert-True (-not $text.Contains($workspace)) 'geen pad van deze machine'
            Assert-True (-not $text.Contains('det1')) 'geen mapnaam uit de invoer'
            Assert-True (-not $text.Contains($computerName)) 'geen computernaam'
            Assert-True ($text -notmatch 'S-1-5-18') 'geen SID'
            Assert-True ($text -notmatch '\r') 'regeleinden zijn LF'
        }
        Assert-Equal $jsonFirst (Invoke-Tool -Path $first) 'twee keer dezelfde uitvoer'
        # Hashtabellen en HashSets hebben in .NET per proces een andere volgorde: vergelijk ook losse processen.
        $pwshPath = (Get-Process -Id $PID).Path
        $hashes = @()
        for ($run = 1; $run -le 4; $run++) {
            $lines = @(& $pwshPath -NoProfile -File $toolPath -Path $first 2>&1 | ForEach-Object { $_.ToString() })
            $hashes += [string] (Get-FileHash -InputStream ([System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))) -Algorithm SHA256).Hash
        }
        Assert-Equal 1 @($hashes | Select-Object -Unique).Count 'vier losse processen geven dezelfde uitvoer'
        $compressed = Invoke-Tool -Path $first -Compress
        Assert-True (-not $compressed.Contains("`n")) '-Compress geeft een regel'
        Assert-Equal ($jsonFirst | ConvertFrom-Json | ConvertTo-Json -Depth 10 -Compress) ($compressed | ConvertFrom-Json | ConvertTo-Json -Depth 10 -Compress) 'dezelfde gegevens'
    }

    Invoke-ImageTest -Name 'De tool beslist niets: geen status in de uitvoer en geen wijziging van platform-signers.json in de repository' -Action {
        $file = Join-Path $workspace 'status\events.xml'
        Write-EventFile -Path $file -Events $baseEvents
        $text = Invoke-Tool -Path $file
        Assert-True ($text -notmatch '"status"') 'de uitvoer heeft geen veld status'
        Assert-True ($text -notmatch 'vastgesteld') 'de uitvoer noemt nergens vastgesteld'
        $repoSigners = Join-Path (Get-ImageRoot) 'policy\appcontrol\platform-signers.json'
        $before = (Get-FileHash -LiteralPath $repoSigners -Algorithm SHA256).Hash
        $null = Invoke-Tool -Path $file -ExistingSigners $repoSigners
        Assert-Equal $before (Get-FileHash -LiteralPath $repoSigners -Algorithm SHA256).Hash 'platform-signers.json in de repository is niet gewijzigd'
        $source = Get-Content -LiteralPath $toolPath -Raw
        Assert-True ($source -notmatch '(?i)Set-Content|Out-File|Add-Content|WriteAllText|Remove-Item|New-Item') 'de tool schrijft en verwijdert niets'
    }

    Invoke-ImageTest -Name 'Het resultaat van de tool, met de hand ingevuld in platform-signers.json, maakt een regel in de toegestane lijst' -Action {
        $file = Join-Path $workspace 'eind\events.xml'
        Write-EventFile -Path $file -Events $baseEvents
        $result = Get-Result -Path $file
        $candidate = $result.candidates[0]
        $entries = @()
        foreach ($id in 'azure-guest-agent', 'azure-extension-handlers', 'avd-agent', 'avd-boot-loader', 'avd-sxs-network-stack', 'avd-geneva-agent') {
            $entry = @{ id = $id; onderdeel = $id; status = 'niet vastgesteld; proef 2'; signer = $null }
            if ($id -eq 'azure-guest-agent') {
                # De stap van de mens: de ondertekenaar van de kandidaat overnemen en de status zetten.
                $entry['status'] = 'vastgesteld: test'
                $entry['signer'] = $candidate.signer
            }
            $entries += $entry
        }
        $signers = Join-Path $workspace 'eind\platform-signers.json'
        Set-Content -LiteralPath $signers -Encoding UTF8 -Value (@{ schemaVersion = 1; entries = $entries } | ConvertTo-Json -Depth 12)

        Import-Module (Join-Path (Get-ImageRoot) 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force
        $resolved = @(Get-RiseAppControlPlatformSigners -Path $signers)
        Assert-Equal 'azure-guest-agent' (@($resolved | Where-Object { $_.IsResolved } | ForEach-Object { $_.Id }) -join ',') 'alleen de vastgestelde regel telt'
        $template = Join-Path $workspace 'eind\sjabloon.xml'
        Set-Content -LiteralPath $template -Encoding UTF8 -Value '<?xml version="1.0" encoding="utf-8"?><SiPolicy xmlns="urn:schemas-microsoft-com:sipolicy" PolicyType="Base Policy"><VersionEx>10.0.0.0</VersionEx><PlatformID>{2E07F7E4-194C-4D20-B7C9-6F44A6C5A234}</PlatformID><Rules /><EKUs /><FileRules /><Signers /><SigningScenarios><SigningScenario Value="131" ID="ID_SIGNINGSCENARIO_DRIVERS_1"><ProductSigners /></SigningScenario><SigningScenario Value="12" ID="ID_SIGNINGSCENARIO_WINDOWS"><ProductSigners /></SigningScenario></SigningScenarios><UpdatePolicySigners /><CiSigners /><HvciOptions>0</HvciOptions><Settings /></SiPolicy>'
        $policyPath = Join-Path $workspace 'eind\allow.xml'
        $inventory = New-RiseCiInventory -Hashes @([pscustomobject]@{ Name = 'rise.ps1 Hash Sha256'; Hash = ('AB' * 32); Source = 'rise.ps1' })
        $policy = New-RiseAppControlAllowPolicy -OutputPath $policyPath -TemplatePath $template -PlatformSignersPath $signers -Audit -RiseFileInventory $inventory
        Assert-Equal 'azure-guest-agent' ($policy.PlatformSignersApplied -join ',') 'de ondertekenaar staat in het beleid'
        Assert-Equal 5 @($policy.PlatformSignersUnresolved).Count 'de andere vijf onderdelen blijven open'
        $doc = New-Object System.Xml.XmlDocument
        $doc.Load($policyPath)
        $manager = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
        $manager.AddNamespace('ci', 'urn:schemas-microsoft-com:sipolicy')
        $signerNode = $doc.SelectSingleNode("//ci:Signer[@Name='Platform CA']", $manager)
        Assert-True ($null -ne $signerNode) 'de ondertekenaar staat in het beleid'
        Assert-Equal ('33' * 32) $signerNode.SelectSingleNode('ci:CertRoot', $manager).GetAttribute('Value') 'CertRoot is de TBS-hash uit de gebeurtenis'
        Assert-Equal 'Platform Uitgever' $signerNode.SelectSingleNode('ci:CertPublisher', $manager).GetAttribute('Value') 'CertPublisher is de uitgever uit de gebeurtenis'
        $attributes = @($doc.SelectNodes('//ci:FileRules/ci:FileAttrib', $manager) | ForEach-Object { $_.GetAttribute('FileName') } | Sort-Object)
        Assert-Equal 'Microsoft.WindowsAzure.GuestAgent.dll,WindowsAzureGuestAgent.exe' ($attributes -join ',') 'de bestandsregels volgen de lijst'
    }

    Invoke-ImageTest -Name 'Als script: geldige JSON op de uitvoer en exitcode 1 bij een fout' -Action {
        $file = Join-Path $workspace 'cli\events.xml'
        Write-EventFile -Path $file -Events $baseEvents
        $pwshPath = (Get-Process -Id $PID).Path
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $lines = @(& $pwshPath -NoProfile -File $toolPath -Path $file 2>&1 | ForEach-Object { $_.ToString() })
        $okCode = $LASTEXITCODE
        $null = & $pwshPath -NoProfile -File $toolPath -Path (Join-Path $workspace 'cli\bestaat-niet.xml') 2>&1
        $failCode = $LASTEXITCODE
        $ErrorActionPreference = $previous
        Assert-Equal 0 $okCode 'exitcode 0'
        $result = ($lines -join "`n") | ConvertFrom-Json
        Assert-Equal 'Get-AppControlAuditSigners' $result.tool 'de uitvoer is het JSON-resultaat'
        Assert-Equal 1 $failCode 'exitcode 1 bij een pad dat niet bestaat'
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
