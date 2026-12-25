Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

# De toets van de bouwstap Add-AvdVendor.ps1 (image/build/vm), in Windows PowerShell 5.1: het gegevensbestand image/policy/vendor/avd-installers.json (schema, de adressen van Learn, de
# bestandsnamen van de laatste meting) en de stap zelf met nepbronnen voor het downloaden, de handtekening en de tabel Property van het MSI (een geldige en een niet-geldige handtekening, een andere
# uitgever, een ander product of een andere versie, een grootte buiten de grenzen, een bestandsnaam of een omleiding die niet past, een bestand dat geen MSI is, twee bestanden waarvan een mislukt).
# Het echte netwerk, Get-AuthenticodeSignature en msi.dll test live\Live-AvdVendor.vm.ps1 op de runner van GitHub.
$script:VendorScript = Join-Path (Get-ImageRoot) 'build\vm\Add-AvdVendor.ps1'
$script:VendorDataFile = Join-Path (Get-ImageRoot) 'policy\vendor\avd-installers.json'
$script:Microsoft = 'CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
$script:AgentName = 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.16170.300.msi'
$script:BootLoaderName = 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64-1.0.11388.1600.msi'

# Een bouw-VM in een tijdelijke map met het echte gegevensbestand, maar met kleine grenzen voor de grootte (de nepbestanden zijn een paar kilobyte).
function New-VendorEnvironment {
    param([scriptblock] $EditData)
    $workspace = New-RuntimeWorkspace
    $root = Join-Path $workspace 'RISE'
    $build = Join-Path $workspace 'RISE-build'
    New-Item -ItemType Directory -Path (Join-Path $build 'policy\vendor') -Force | Out-Null
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $text = [IO.File]::ReadAllText($script:VendorDataFile).Replace('"minBytes": 5000000', '"minBytes": 1000').Replace('"maxBytes": 200000000', '"maxBytes": 1000000')
    if ($null -ne $EditData) { $text = & $EditData $text }
    $data = Join-Path $build 'policy\vendor\avd-installers.json'
    [IO.File]::WriteAllText($data, $text, [Text.Encoding]::ASCII)
    return [pscustomobject]@{ Workspace = $workspace; Root = $root; Build = $build; Data = $data; Vendor = (Join-Path $root 'vendor'); Work = (Join-Path $build 'work\vendor') }
}

# De nepbronnen: per soort (agent, bootloader) wat het downloaden, de handtekening en de tabel Property geven. State wordt door de toets aangepast.
function New-VendorFakes {
    $state = [pscustomobject]@{
        Calls = (New-Object System.Collections.Generic.List[string])
        Download = @{
            agent      = @{ FinalUrl = 'https://res.cdn.office.net/s01-remote-desktop-agent/aaaa/' + $script:AgentName; FileName = $script:AgentName; Size = 4096; Magic = $true; Fail = ''; FailTimes = 0; FailMessage = '' }
            bootloader = @{ FinalUrl = 'https://res.cdn.office.net/s01-remote-desktop-agent/bbbb/' + $script:BootLoaderName; FileName = $script:BootLoaderName; Size = 3072; Magic = $true; Fail = ''; FailTimes = 0; FailMessage = '' }
        }
        Signature = @{
            agent      = @{ Status = 'Valid'; Subject = $script:Microsoft; Message = 'Signature verified.'; Throw = $false }
            bootloader = @{ Status = 'Valid'; Subject = $script:Microsoft; Message = 'Signature verified.'; Throw = $false }
        }
        Property = @{
            agent      = @{ ProductName = 'Remote Desktop Services Infrastructure Agent'; ProductVersion = '1.0.16170.300' }
            bootloader = @{ ProductName = 'Remote Desktop Agent Boot Loader'; ProductVersion = '1.0.11388.1600' }
        }
    }
    $kindOf = { param($Text) if ($Text -like '*agent.download*' -or $Text -like '*2310011*') { 'agent' } else { 'bootloader' } }
    $download = {
        param($Url, $OutFile, $MaxBytes, $Seconds)
        [void] $state.Calls.Add([string] $Url)
        $kind = & $kindOf $Url
        $spec = $state.Download[$kind]
        if ($spec.Fail) { throw $spec.Fail }
        # Een storing die na FailTimes pogingen over is (een netwerkfout of een 503 van het CDN).
        if ([int] $spec.FailTimes -gt 0) { $spec.FailTimes = [int] $spec.FailTimes - 1; throw $spec.FailMessage }
        $bytes = New-Object byte[] $spec.Size
        for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [byte] (65 + ($i % 26)) }
        if ($spec.Magic) { [byte[]] $magic = 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1; [Array]::Copy($magic, $bytes, 8) }
        [IO.File]::WriteAllBytes($OutFile, $bytes)
        return [pscustomobject]@{ FinalUrl = $spec.FinalUrl; FileName = $spec.FileName; Bytes = [int64] $spec.Size }
    }.GetNewClosure()
    $signature = {
        param($Path)
        $spec = $state.Signature[(& $kindOf $Path)]
        if ($spec.Throw) { throw 'Get-AuthenticodeSignature faalde' }
        return [pscustomobject]@{ Status = $spec.Status; Subject = $spec.Subject; Message = $spec.Message }
    }.GetNewClosure()
    $property = {
        param($Path, $Name)
        return [string] $state.Property[(& $kindOf $Path)][$Name]
    }.GetNewClosure()
    return [pscustomobject]@{ State = $state; Download = $download; Signature = $signature; Property = $property }
}

function Invoke-VendorScript {
    param($Environment, $Fakes, [switch] $Apply, [string] $DataPath, [int] $DownloadAttempts = 0)
    # De pauze tussen pogingen is 0: de toets wacht niet op de echte 15 seconden.
    $arguments = @{ Root = $Environment.Root; BuildRoot = $Environment.Build; RetryDelaySeconds = 0 }
    if ($DataPath) { $arguments['DataPath'] = $DataPath }
    if ($DownloadAttempts -gt 0) { $arguments['DownloadAttempts'] = $DownloadAttempts }
    if ($Apply) { $arguments['Apply'] = $true }
    if ($null -ne $Fakes) { $arguments['Downloader'] = $Fakes.Download; $arguments['SignatureReader'] = $Fakes.Signature; $arguments['PropertyReader'] = $Fakes.Property }
    $global:LASTEXITCODE = 0
    $output = & $script:VendorScript @arguments
    $code = [int] $global:LASTEXITCODE
    $lines = @($output | ForEach-Object { [string] $_ })
    return [pscustomobject]@{ Exit = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Get-VendorResult {
    param($Run)
    $line = @($Run.Lines | Where-Object { $_.StartsWith('RISE-AVDVENDOR ') } | Select-Object -Last 1)[0]
    return ($line.Substring('RISE-AVDVENDOR '.Length) | ConvertFrom-Json)
}

Invoke-ImageTest -Name 'vendor: het gegevensbestand volgt het schema en noemt de adressen van Learn, de uitgever en de bestandsnamen van de laatste meting' -Action {
    $text = [IO.File]::ReadAllText($script:VendorDataFile)
    Assert-True ($text -cmatch '\A[\x09\x0a\x0d\x20-\x7e]+\z') 'ASCII'
    $violations = @(Test-JsonAgainstSchema -Json $text -SchemaFile 'avd-installers.schema.json')
    Assert-Equal 0 $violations.Count ('het schema: ' + ($violations -join '; '))
    $data = $text | ConvertFrom-Json
    Assert-Equal 'Microsoft Corporation' $data.publisher 'de uitgever'
    Assert-True ($data.source -like 'https://learn.microsoft.com/en-us/azure/virtual-desktop/add-session-hosts-host-pool*') 'de bron is de pagina op Learn'
    Assert-Equal 'agent,bootloader' (@($data.installers | ForEach-Object { $_.id }) -join ',') 'agent en boot loader'
    Assert-Equal 'https://go.microsoft.com/fwlink/?linkid=2310011' $data.installers[0].url 'het adres van de agent op Learn'
    Assert-Equal 'https://go.microsoft.com/fwlink/?linkid=2311028' $data.installers[1].url 'het adres van de boot loader op Learn'
    Assert-Equal 'Remote Desktop Services Infrastructure Agent' $data.installers[0].product 'de weergavenaam die register-host.ps1 zoekt'
    Assert-Equal 'Remote Desktop Agent Boot Loader' $data.installers[1].product 'idem voor de boot loader'
    foreach ($item in $data.installers) {
        $regex = New-Object System.Text.RegularExpressions.Regex([string] $item.fileNamePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $match = $regex.Match([string] $item.measured.fileName)
        Assert-True $match.Success ('het patroon past op de gemeten bestandsnaam van ' + $item.id)
        Assert-Equal ([string] $item.measured.version) $match.Groups['version'].Value ('en de versie uit de naam is die van de meting (' + $item.id + ')')
        Assert-True ([int64] $item.measured.bytes -ge [int64] $item.minBytes -and [int64] $item.measured.bytes -le [int64] $item.maxBytes) ('de gemeten grootte ligt binnen de grenzen (' + $item.id + ')')
    }
    # Het patroon van register-host.ps1 (Find-RiseVendorMsi) vindt dezelfde bestanden.
    Assert-True ($data.installers[0].measured.fileName -like 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi') 'register-host.ps1 zoekt de agent op dit patroon'
    Assert-True ($data.installers[1].measured.fileName -like 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64*.msi') 'en de boot loader op dit patroon'

    $edit = { param($Mutate) $copy = $text | ConvertFrom-Json; & $Mutate $copy; return ($copy | ConvertTo-Json -Depth 8) }
    foreach ($case in @(
            @{ Name = 'een http-adres'; Mutate = { param($d) $d.installers[0].url = 'http://go.microsoft.com/fwlink/?linkid=2310011' } },
            @{ Name = 'een ander domein dan go.microsoft.com'; Mutate = { param($d) $d.installers[0].url = 'https://example.com/fwlink/?linkid=2310011' } },
            @{ Name = 'een onbekend id'; Mutate = { param($d) $d.installers[1].id = 'extra' } },
            @{ Name = 'drie installers'; Mutate = { param($d) $d.installers = @($d.installers) + @($d.installers[0]) } },
            @{ Name = 'geen uitgever'; Mutate = { param($d) $d.PSObject.Properties.Remove('publisher') } },
            @{ Name = 'een onbekende eigenschap'; Mutate = { param($d) $d | Add-Member -NotePropertyName geheim -NotePropertyValue 'x' } },
            @{ Name = 'een sha256 die geen hexadecimale tekst is'; Mutate = { param($d) $d.installers[0].measured.sha256 = 'xyz' } },
            @{ Name = 'een datum die geen datum is'; Mutate = { param($d) $d.readOn = 'gisteren' } }
        )) {
        $broken = & $edit $case.Mutate
        Assert-True (@(Test-JsonAgainstSchema -Json $broken -SchemaFile 'avd-installers.schema.json').Count -gt 0) ('het schema weigert ' + $case.Name)
    }
}

Invoke-ImageTest -Name 'vendor: zonder -Apply is het een plan: geen netwerk, niets geschreven; een gegevensbestand dat niet klopt is een fout' -Action {
    $environment = New-VendorEnvironment
    try {
        $fakes = New-VendorFakes
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes
        Assert-Equal 0 $run.Exit ('het plan slaagt: ' + $run.Text)
        Assert-True ($run.Text.Contains('Add-AvdVendor.ps1 (plan)') -and $run.Text.Contains('PLAN: agent ophalen') -and $run.Text.Contains('PLAN: bootloader ophalen')) 'het plan noemt beide installatiebestanden'
        Assert-True ($run.Text.Contains('https://go.microsoft.com/fwlink/?linkid=2310011') -and $run.Text.Contains('https://go.microsoft.com/fwlink/?linkid=2311028')) 'en de adressen'
        Assert-True ($run.Text -match 'RISE-AVDVENDOR \{"ok":true,"plan":true\}') 'en sluit af met een resultaatregel'
        Assert-Equal 0 $fakes.State.Calls.Count 'het plan haalt niets op'
        Assert-True (-not (Test-Path -LiteralPath $environment.Vendor) -and -not (Test-Path -LiteralPath $environment.Work)) 'en schrijft niets'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,700}\z') 'ASCII en niet te lang' }
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }

    foreach ($case in @(
            @{ Name = 'een http-adres'; Reason = 'data-invalid'; Edit = { param($t) $t.Replace('"url": "https://go.microsoft.com/fwlink/?linkid=2310011"', '"url": "http://go.microsoft.com/fwlink/?linkid=2310011"') } },
            @{ Name = 'een ander domein'; Reason = 'data-invalid'; Edit = { param($t) $t.Replace('https://go.microsoft.com/fwlink/?linkid=2311028', 'https://downloads.example.com/fwlink/?linkid=2311028') } },
            @{ Name = 'een patroon zonder groep version'; Reason = 'data-invalid'; Edit = { param($t) $t.Replace('(?<version>', '(') } },
            @{ Name = 'een patroon dat geen reguliere expressie is'; Reason = 'data-invalid'; Edit = { param($t) $t.Replace('^Microsoft\\.RDInfra\\.RDAgent\\.Installer', '^(Microsoft\\.RDInfra\\.RDAgent\\.Installer') } },
            @{ Name = 'geen JSON'; Reason = 'data-invalid'; Edit = { param($t) '{ dit is geen json' } },
            @{ Name = 'minBytes boven maxBytes'; Reason = 'data-invalid'; Edit = { param($t) $t.Replace('"minBytes": 1000,', '"minBytes": 5000000,') } }
        )) {
        $environment = New-VendorEnvironment -EditData $case.Edit
        try {
            foreach ($apply in $false, $true) {
                $run = if ($apply) { Invoke-VendorScript -Environment $environment -Fakes (New-VendorFakes) -Apply } else { Invoke-VendorScript -Environment $environment -Fakes (New-VendorFakes) }
                Assert-Equal 1 $run.Exit ($case.Name + ' (apply=' + $apply + '): afsluitcode 1')
                Assert-True ($run.Text.Contains('FOUT: ' + $case.Reason) -and $run.Text.Contains('"reason":"' + $case.Reason + '"')) ($case.Name + ': ' + $run.Text)
                Assert-True (-not (Test-Path -LiteralPath $environment.Vendor)) ($case.Name + ': niets geschreven')
            }
        }
        finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
    }
    $environment = New-VendorEnvironment
    try {
        Remove-Item -LiteralPath $environment.Data
        $missing = Invoke-VendorScript -Environment $environment -Fakes (New-VendorFakes) -Apply
        Assert-True ($missing.Exit -eq 1 -and $missing.Text.Contains('FOUT: data-missing')) ('zonder gegevensbestand: ' + $missing.Text)
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
}

Invoke-ImageTest -Name 'vendor: -Apply haalt beide bestanden op, controleert ze en zet ze met hun eigen naam in C:\RISE\vendor; een eerdere versie gaat weg en niets anders wordt aangeraakt' -Action {
    $environment = New-VendorEnvironment
    try {
        New-Item -ItemType Directory -Path $environment.Vendor -Force | Out-Null
        $old = Join-Path $environment.Vendor 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.1.0.msi'
        $unrelated = Join-Path $environment.Vendor 'iets-anders.msi'
        [IO.File]::WriteAllText($old, 'oud')
        [IO.File]::WriteAllText($unrelated, 'blijft')
        $fakes = New-VendorFakes
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
        Assert-Equal 0 $run.Exit ('afsluitcode: ' + $run.Text)
        Assert-Equal 'https://go.microsoft.com/fwlink/?linkid=2310011,https://go.microsoft.com/fwlink/?linkid=2311028' ($fakes.State.Calls -join ',') 'beide adressen van Learn, in die volgorde'
        $agent = Join-Path $environment.Vendor $script:AgentName
        $boot = Join-Path $environment.Vendor $script:BootLoaderName
        Assert-True ((Test-Path -LiteralPath $agent -PathType Leaf) -and (Test-Path -LiteralPath $boot -PathType Leaf)) 'beide bestanden staan met hun eigen naam in de vendor-map'
        Assert-True (-not (Test-Path -LiteralPath $old)) 'een eerdere versie van de agent is weg'
        Assert-Equal 'blijft' ([IO.File]::ReadAllText($unrelated)) 'een ander bestand blijft staan'
        Assert-True (-not (Test-Path -LiteralPath $environment.Work)) 'de werkmap is opgeruimd'
        Assert-Equal 3 @(Get-ChildItem -LiteralPath $environment.Vendor -File).Count 'precies die twee en het andere bestand'

        $result = Get-VendorResult -Run $run
        Assert-True ($result.ok -eq $true -and @($result.files).Count -eq 2) 'de resultaatregel: ok en twee bestanden'
        $agentSha = (Get-FileHash -LiteralPath $agent -Algorithm SHA256).Hash.ToLowerInvariant()
        Assert-True ($result.files[0].id -eq 'agent' -and $result.files[0].name -eq $script:AgentName -and $result.files[0].version -eq '1.0.16170.300' -and $result.files[0].sha256 -eq $agentSha -and $result.files[0].bytes -eq 4096) 'naam, versie, SHA-256 en grootte van de agent'
        Assert-True ($result.files[1].id -eq 'bootloader' -and $result.files[1].version -eq '1.0.11388.1600' -and $result.files[1].bytes -eq 3072) 'idem voor de boot loader'
        Assert-True ($run.Text.Contains($agentSha) -and $run.Text.Contains('handtekening Valid (Microsoft Corporation)') -and $run.Text.Contains('product "Remote Desktop Services Infrastructure Agent"')) 'de uitvoer toont de SHA-256, de handtekening en het product'
        Assert-True ($run.Text.Contains('verwijderd (eerdere versie): Microsoft.RDInfra.RDAgent.Installer-x64-1.0.1.0.msi')) 'en de verwijderde versie'
        Assert-True ($run.Text -match 'anders dan bij de laatste meting') 'een SHA-256 die anders is dan bij de laatste meting is een melding, geen fout'
        Assert-True ($run.Text.Length -lt 3000) 'de uitvoer is kort genoeg voor een Run Command (3500 bytes)'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,900}\z') 'ASCII' }

        # Een tweede keer: dezelfde bestanden, dezelfde uitkomst.
        $again = Invoke-VendorScript -Environment $environment -Fakes (New-VendorFakes) -Apply
        Assert-Equal 0 $again.Exit 'een tweede keer slaagt ook'
        Assert-Equal 3 @(Get-ChildItem -LiteralPath $environment.Vendor -File).Count 'en laat niets extra achter'
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
}

Invoke-ImageTest -Name 'vendor: elke fout laat de stap falen (afsluitcode 1, een korte reden) en er komt niets in C:\RISE\vendor, ook niet het bestand dat wel klopte' -Action {
    $cases = @(
        @{ Name = 'de handtekening is niet Valid'; Reason = 'signature-invalid'; Setup = { param($s) $s.Signature.agent.Status = 'NotSigned' }; Text = 'NotSigned' },
        @{ Name = 'het bestand is gewijzigd na het tekenen'; Reason = 'signature-invalid'; Setup = { param($s) $s.Signature.bootloader.Status = 'HashMismatch'; $s.Signature.bootloader.Message = 'The contents of file have been altered' }; Text = 'HashMismatch' },
        @{ Name = 'de keten is niet vertrouwd'; Reason = 'signature-invalid'; Setup = { param($s) $s.Signature.agent.Status = 'NotTrusted' }; Text = 'NotTrusted' },
        @{ Name = 'de handtekening is niet te lezen'; Reason = 'signature-unreadable'; Setup = { param($s) $s.Signature.agent.Throw = $true }; Text = 'agent' },
        @{ Name = 'een andere uitgever'; Reason = 'publisher-mismatch'; Setup = { param($s) $s.Signature.agent.Subject = 'CN=Contoso Ltd, O=Contoso Ltd, C=NL' }; Text = 'Contoso' },
        @{ Name = 'Microsoft Corporation, maar niet als enige CN'; Reason = 'publisher-mismatch'; Setup = { param($s) $s.Signature.agent.Subject = 'CN=Microsoft Corporation, CN=Contoso, O=Microsoft Corporation' }; Text = 'agent' },
        @{ Name = 'een ander product'; Reason = 'product-mismatch'; Setup = { param($s) $s.Property.agent.ProductName = 'Visual Studio Installer' }; Text = 'Visual Studio Installer' },
        @{ Name = 'een andere versie dan de bestandsnaam'; Reason = 'version-mismatch'; Setup = { param($s) $s.Property.bootloader.ProductVersion = '1.0.1.0' }; Text = '1.0.1.0' },
        @{ Name = 'te klein'; Reason = 'size-out-of-range'; Setup = { param($s) $s.Download.agent.Size = 500 }; Text = '500 bytes' },
        @{ Name = 'te groot'; Reason = 'size-out-of-range'; Setup = { param($s) $s.Download.bootloader.Size = 1100000 }; Text = '1100000 bytes' },
        @{ Name = 'een bestandsnaam die niet past'; Reason = 'file-name-unexpected'; Setup = { param($s) $s.Download.agent.FileName = 'setup.exe' }; Text = 'setup.exe' },
        @{ Name = 'een bestandsnaam met een andere versie-indeling'; Reason = 'file-name-unexpected'; Setup = { param($s) $s.Download.agent.FileName = 'Microsoft.RDInfra.RDAgent.Installer-x64-latest.msi' }; Text = 'latest' },
        @{ Name = 'het bestand is geen MSI'; Reason = 'not-an-msi'; Setup = { param($s) $s.Download.agent.Magic = $false }; Text = 'MSI' },
        @{ Name = 'de omleiding eindigt niet op https'; Reason = 'download-not-https'; Setup = { param($s) $s.Download.bootloader.FinalUrl = 'http://res.cdn.office.net/x/' + $script:BootLoaderName }; Text = 'https' },
        @{ Name = 'het downloaden mislukt'; Reason = 'download-failed'; Setup = { param($s) $s.Download.bootloader.Fail = 'De externe server heeft een fout geretourneerd: (404) Niet gevonden.' }; Text = '404' }
    )
    foreach ($case in $cases) {
        $environment = New-VendorEnvironment
        try {
            $fakes = New-VendorFakes
            & $case.Setup $fakes.State
            $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
            Assert-Equal 1 $run.Exit ($case.Name + ': afsluitcode 1')
            Assert-True ($run.Text -match ('FOUT: ' + [regex]::Escape($case.Reason) + ': ') -and $run.Text.Contains('"reason":"' + $case.Reason + '"')) ($case.Name + ': ' + $run.Text)
            Assert-True ($run.Text.Contains($case.Text)) ($case.Name + ': de melding noemt ' + $case.Text + ': ' + $run.Text)
            Assert-True (-not (Test-Path -LiteralPath $environment.Vendor) -or @(Get-ChildItem -LiteralPath $environment.Vendor -File).Count -eq 0) ($case.Name + ': er staat niets in de vendor-map')
            Assert-True (-not (Test-Path -LiteralPath $environment.Work)) ($case.Name + ': de werkmap is opgeruimd')
            foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,900}\z') ($case.Name + ': ASCII') }
        }
        finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
    }

    # Een mislukking bij het tweede bestand laat het eerste (dat klopte) ook niet achter, en een eerdere versie in de vendor-map blijft dan staan.
    $environment = New-VendorEnvironment
    try {
        New-Item -ItemType Directory -Path $environment.Vendor -Force | Out-Null
        $old = Join-Path $environment.Vendor 'Microsoft.RDInfra.RDAgent.Installer-x64-1.0.1.0.msi'
        [IO.File]::WriteAllText($old, 'oud')
        $fakes = New-VendorFakes
        $fakes.State.Signature.bootloader.Status = 'NotSigned'
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
        Assert-Equal 1 $run.Exit 'de boot loader klopt niet'
        Assert-True ($run.Text.Contains('handtekening Valid') -and $run.Text.Contains('FOUT: signature-invalid: bootloader')) 'de agent kreeg zijn regel, de boot loader de fout'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $environment.Vendor $script:AgentName))) 'de agent die wel klopte staat niet in de vendor-map'
        Assert-Equal 'oud' ([IO.File]::ReadAllText($old)) 'en de eerdere versie is niet weggehaald'
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
}

Invoke-ImageTest -Name 'vendor: een storing van het netwerk of het CDN wordt herhaald (hoogstens 3 pogingen, een pauze ertussen); een uitkomst die niet verandert en een controle die faalt worden niet herhaald' -Action {
    $outage = 'De externe server heeft een fout geretourneerd: (503) Server niet beschikbaar.'

    # Een keer mislukt, dan raak: de stap slaagt en de uitvoer noemt de mislukte poging.
    $environment = New-VendorEnvironment
    try {
        $fakes = New-VendorFakes
        $fakes.State.Download.agent.FailTimes = 1
        $fakes.State.Download.agent.FailMessage = $outage
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
        Assert-Equal 0 $run.Exit ('een storing die na een poging over is: ' + $run.Text)
        Assert-Equal 'https://go.microsoft.com/fwlink/?linkid=2310011,https://go.microsoft.com/fwlink/?linkid=2310011,https://go.microsoft.com/fwlink/?linkid=2311028' ($fakes.State.Calls -join ',') 'de agent twee keer, de boot loader een keer'
        Assert-True ($run.Text.Contains('- agent: poging 1 van 3 mislukt (' + $outage) -and $run.Text.Contains('opnieuw na 0 seconden')) ('de uitvoer noemt de mislukte poging: ' + $run.Text)
        $result = Get-VendorResult -Run $run
        Assert-True ($result.ok -eq $true -and @($result.files).Count -eq 2 -and $result.files[0].bytes -eq 4096) 'de resultaatregel is ok met beide bestanden'
        Assert-True ((Test-Path -LiteralPath (Join-Path $environment.Vendor $script:AgentName) -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $environment.Vendor $script:BootLoaderName) -PathType Leaf)) 'beide bestanden staan in de vendor-map'
        foreach ($line in $run.Lines) { Assert-True ($line -cmatch '\A[\x20-\x7e]{0,900}\z') 'ASCII' }
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }

    # Twee keer mislukt, dan raak (de derde poging is de laatste).
    $environment = New-VendorEnvironment
    try {
        $fakes = New-VendorFakes
        $fakes.State.Download.bootloader.FailTimes = 2
        $fakes.State.Download.bootloader.FailMessage = $outage
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
        Assert-Equal 0 $run.Exit ('een storing die na twee pogingen over is: ' + $run.Text)
        Assert-Equal 4 $fakes.State.Calls.Count 'een poging voor de agent en drie voor de boot loader'
        Assert-True ($run.Text.Contains('bootloader: poging 1 van 3 mislukt') -and $run.Text.Contains('bootloader: poging 2 van 3 mislukt') -and -not $run.Text.Contains('poging 3 van 3 mislukt')) 'de uitvoer noemt poging 1 en 2'
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }

    # Een storing die blijft: na de laatste poging is het een fout, en er staat niets in de vendor-map.
    $environment = New-VendorEnvironment
    try {
        $fakes = New-VendorFakes
        $fakes.State.Download.bootloader.FailTimes = 9
        $fakes.State.Download.bootloader.FailMessage = $outage
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
        Assert-Equal 1 $run.Exit 'een storing die blijft: afsluitcode 1'
        Assert-True ($run.Text -match 'FOUT: download-failed: bootloader: ' -and $run.Text.Contains('(na 3 poging(en))') -and $run.Text.Contains('"reason":"download-failed"')) ('na de derde poging is het een fout: ' + $run.Text)
        Assert-Equal 4 $fakes.State.Calls.Count 'een poging voor de agent en precies drie voor de boot loader'
        Assert-True (-not (Test-Path -LiteralPath $environment.Vendor) -or @(Get-ChildItem -LiteralPath $environment.Vendor -File).Count -eq 0) 'er staat niets in de vendor-map'
        Assert-True (-not (Test-Path -LiteralPath $environment.Work)) 'de werkmap is opgeruimd'
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }

    # -DownloadAttempts 1: geen herhaling.
    $environment = New-VendorEnvironment
    try {
        $fakes = New-VendorFakes
        $fakes.State.Download.agent.FailTimes = 1
        $fakes.State.Download.agent.FailMessage = $outage
        $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply -DownloadAttempts 1
        Assert-True ($run.Exit -eq 1 -and $run.Text.Contains('(na 1 poging(en))') -and $fakes.State.Calls.Count -eq 1) ('met een poging: geen herhaling: ' + $run.Text)
    }
    finally { Remove-RuntimeWorkspace -Path $environment.Workspace }

    # Wat niet verandert wordt niet herhaald: een omleiding zonder https, een te groot bestand, een tijdsoverschrijding.
    foreach ($case in @('download-not-https', 'download-too-large', 'download-too-many-redirects', 'download-redirect-without-location', 'download-timeout', 'download-status-204')) {
        $environment = New-VendorEnvironment
        try {
            $fakes = New-VendorFakes
            $fakes.State.Download.agent.Fail = $case
            $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
            Assert-True ($run.Exit -eq 1 -and $run.Text.Contains('FOUT: download-failed: agent: ' + $case) -and $run.Text.Contains('(na 1 poging(en))')) ($case + ': een fout na een poging: ' + $run.Text)
            Assert-Equal 1 $fakes.State.Calls.Count ($case + ': niet herhaald')
            Assert-True (-not $run.Text.Contains('poging 1 van 3 mislukt')) ($case + ': geen melding van een nieuwe poging')
        }
        finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
    }

    # Een controle die faalt (handtekening, grootte) wordt niet herhaald: het downloaden is dan al gelukt.
    foreach ($case in @(
            @{ Name = 'een handtekening die niet Valid is'; Setup = { param($s) $s.Signature.agent.Status = 'NotSigned' } },
            @{ Name = 'een grootte buiten de grenzen'; Setup = { param($s) $s.Download.agent.Size = 500 } }
        )) {
        $environment = New-VendorEnvironment
        try {
            $fakes = New-VendorFakes
            & $case.Setup $fakes.State
            $run = Invoke-VendorScript -Environment $environment -Fakes $fakes -Apply
            Assert-Equal 1 $run.Exit ($case.Name + ': afsluitcode 1')
            Assert-Equal 1 $fakes.State.Calls.Count ($case.Name + ': een keer opgehaald, niet opnieuw')
            Assert-True (-not $run.Text.Contains('poging 1 van 3 mislukt')) ($case.Name + ': geen melding van een nieuwe poging')
        }
        finally { Remove-RuntimeWorkspace -Path $environment.Workspace }
    }
}

Write-TestSummary
