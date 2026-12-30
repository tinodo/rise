Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$toolPath = Join-Path (Get-ImageRoot) 'tools\Test-Pack.ps1'
. (Join-Path (Get-ImageRoot) 'tools\RisePack.Lib.ps1')

$schemaFile = Join-Path (Get-ImageRoot) 'schemas\pack.schema.json'

# Een kindproces met stderr-uitvoer mag de test niet stoppen: PowerShell maakt van stderr een fout zodra de
# foutvoorkeur Stop is.
function Invoke-ChildPwsh {
    param([Parameter(Mandatory)] [string[]] $Arguments)

    $pwshPath = (Get-Process -Id $PID).Path
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $pwshPath -NoProfile @Arguments 2>&1 | ForEach-Object { $_.ToString() })
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function New-CleanPack {
    return [pscustomobject]@{
        schemaVersion = 1
        name = 'rise-demo'
        displayName = 'Demo'
        publisher = 'Test'
        version = '1.0.0'
        installDir = 'C:\Program Files\RISE Demo'
        files = @([pscustomobject]@{ name = 'setup.msi'; sha256 = ('a' * 64) })
        startFiles = @([pscustomobject]@{ id = 'demo'; path = 'bin\demo.exe'; displayName = 'Demo'; arguments = @() })
        children = @()
        endpoints = @([pscustomobject]@{ host = 'license.example.nl'; ports = @(27000); protocol = 'tcp'; purpose = 'Licentieserver' })
        license = [pscustomobject]@{ kind = 'server' }
        canExecuteCode = $false
        updatesDisabled = $true
        declares = [pscustomobject]@{}
    }
}

function Assert-Refused {
    param(
        [Parameter(Mandatory)] [object] $Pack,
        [Parameter(Mandatory)] [string] $Code,
        [string] $MessagePattern = '.',
        [string] $Reason = $Code,
        [string] $PackDirectory,
        [string[]] $AllowedComObject = @()
    )

    $parameters = @{ Pack = $Pack }
    if ($PackDirectory) { $parameters.PackDirectory = $PackDirectory }
    if ($AllowedComObject.Count -gt 0) { $parameters.AllowedComObject = $AllowedComObject }
    $result = Test-RisePack @parameters
    Assert-True (-not $result.Valid) "geweigerd: $Reason"
    $codes = @($result.Violations | ForEach-Object { $_.Code })
    Assert-True ($codes -contains $Code) "overtreding $Code voor $Reason (gevonden: $($codes -join ', '))"
    $message = @($result.Violations | Where-Object { $_.Code -eq $Code } | ForEach-Object { $_.Message }) -join ' | '
    Assert-True ($message -match $MessagePattern) "de melding is duidelijk Nederlands: $message"
}

Invoke-ImageTest -Name 'Pakkettoets: een schoon pakket slaagt' -Action {
    $result = Test-RisePack -Pack (New-CleanPack)
    Assert-True $result.Valid "schoon pakket: $(@($result.Violations | ForEach-Object { $_.Message }) -join '; ')"
    Assert-Equal 'rise-demo' $result.Name 'de naam komt terug'
    Assert-Equal 0 @($result.Violations).Count 'geen overtredingen'
}

Invoke-ImageTest -Name 'Pakkettoets: een shell of scripthost als startbestand wordt geweigerd' -Action {
    foreach ($program in @('cmd', 'powershell', 'pwsh', 'wscript', 'cscript', 'mshta', 'msiexec', 'regsvr32', 'rundll32', 'certutil', 'curl', 'ssh', 'mstsc', 'reg', 'taskmgr', 'shutdown', 'msbuild', 'bash', 'wsl')) {
        foreach ($variant in @("$program.exe", "bin\$($program.ToUpperInvariant()).EXE", "$program.exe.", "tools\$program")) {
            $pack = New-CleanPack
            $pack.startFiles[0].path = $variant
            $result = Test-RisePack -Pack $pack
            Assert-True ((@($result.Violations | ForEach-Object { $_.Code }) -contains 'start-shell')) "startbestand $variant is geweigerd"
        }
    }
    $pack = New-CleanPack
    $pack.startFiles[0].path = 'cmd.exe'
    Assert-Refused -Pack $pack -Code 'start-shell' -MessagePattern 'shell of scripthost' -Reason 'cmd.exe'
}

Invoke-ImageTest -Name 'Pakkettoets: een kindproces dat een shell is, en een pad buiten Program Files, worden geweigerd' -Action {
    $pack = New-CleanPack
    $pack.children = @([pscustomobject]@{ path = 'C:\Program Files\RISE Demo\bin\powershell.exe'; reason = 'x' })
    Assert-Refused -Pack $pack -Code 'kind-shell' -MessagePattern 'Kindproces' -Reason 'powershell als kindproces'
    $publicFolder = 'C:\' + 'Users\Public'
    foreach ($path in @("$publicFolder\helper.exe", '\\server\share\helper.exe', '%TEMP%\helper.exe', 'C:\Program Files\RISE Demo\*.exe', 'bin\..\..\helper.exe', 'D:\Program Files\helper.exe')) {
        $pack = New-CleanPack
        $pack.children = @([pscustomobject]@{ path = $path; reason = 'x' })
        Assert-Refused -Pack $pack -Code 'kind-pad' -Reason "kindpad $path"
    }
}

Invoke-ImageTest -Name 'Pakkettoets: startbestand dat geen programma is, buiten de map wijst of dubbel voorkomt' -Action {
    foreach ($path in @('run.bat', 'run.ps1', 'start.vbs', 'app.jar', 'readme.txt')) {
        $pack = New-CleanPack
        $pack.startFiles[0].path = $path
        Assert-Refused -Pack $pack -Code 'start-geen-programma' -Reason "startbestand $path"
    }
    foreach ($path in @('..\..\Windows\evil.exe', 'bin\..\..\evil.exe', '\evil.exe', 'C:\Windows\evil.exe')) {
        $pack = New-CleanPack
        $pack.startFiles[0].path = $path
        Assert-Refused -Pack $pack -Code 'start-pad' -Reason "startpad $path"
    }
    $pack = New-CleanPack
    $pack.startFiles = @($pack.startFiles[0], $pack.startFiles[0])
    Assert-Refused -Pack $pack -Code 'start-dubbel' -Reason 'dubbel id'
}

Invoke-ImageTest -Name 'Pakkettoets: installeren buiten Program Files of in de map van RISE wordt geweigerd' -Action {
    $publicFolder = 'C:\' + 'Users\Public'
    foreach ($dir in @('C:\ProgramData\app', 'D:\Program Files\app', 'C:\Program Files\..\Windows\app', "$publicFolder\app", 'C:\Program Files', 'C:\Program Files\RISE\Shell', 'C:\Program Files\RISE')) {
        $pack = New-CleanPack
        $pack.installDir = $dir
        Assert-Refused -Pack $pack -Code 'installdir' -Reason "installDir $dir"
    }
    $pack = New-CleanPack
    $pack.installDir = 'C:\Program Files (x86)\Demo'
    Assert-True (Test-RisePack -Pack $pack).Valid 'Program Files (x86) mag'
}

Invoke-ImageTest -Name 'Pakkettoets: jokertekens, hele netwerken en poorten zonder host worden geweigerd' -Action {
    foreach ($hostName in @('*.example.nl', 'license*.example.nl', 'lic?.example.nl')) {
        $pack = New-CleanPack
        $pack.endpoints[0].host = $hostName
        Assert-Refused -Pack $pack -Code 'eindpunt-jokerteken' -MessagePattern 'jokerteken' -Reason "host $hostName"
    }
    foreach ($hostName in @('10.0.0.0/8', '0.0.0.0', '255.255.255.255', 'any', 'internet', 'https://license.example.nl', 'license.example.nl:27000')) {
        $pack = New-CleanPack
        $pack.endpoints[0].host = $hostName
        Assert-Refused -Pack $pack -Code 'eindpunt-heel-netwerk' -MessagePattern 'heel netwerk' -Reason "host $hostName"
    }
    $pack = New-CleanPack
    $pack.endpoints[0].host = ''
    Assert-Refused -Pack $pack -Code 'poort-zonder-host' -MessagePattern 'zonder host' -Reason 'poort zonder host'
    $pack = New-CleanPack
    $pack.endpoints[0] = [pscustomobject]@{ ports = @(27000); protocol = 'tcp'; purpose = 'x' }
    Assert-Refused -Pack $pack -Code 'poort-zonder-host' -Reason 'eindpunt zonder hostveld'
    $pack = New-CleanPack
    $pack.endpoints[0].ports = @()
    Assert-Refused -Pack $pack -Code 'eindpunt-poorten' -Reason 'geen poorten'
    $pack = New-CleanPack
    $pack.endpoints[0].ports = @(0, 70000)
    Assert-Refused -Pack $pack -Code 'eindpunt-poorten' -Reason 'ongeldige poort'
}

Invoke-ImageTest -Name 'Pakkettoets: een eindpunt dat het platform adresseert wordt geweigerd, ook in een verborgen vorm' -Action {
    $platform = @(
        'localhost', 'LOCALHOST', 'localhost.', 'api.localhost', 'intern.local', 'printer.localdomain', 'metadata.internal', 'wireserver', 'intranet',
        '127.0.0.1', '127.1.2.3', '169.254.169.254', '169.254.0.1', '168.63.129.16', '10.0.0.4', '10.255.255.254', '172.16.0.1', '172.31.255.1',
        '192.168.1.10', '100.64.0.1', '100.127.255.254', '0.1.2.3', '224.0.0.1', '240.0.0.1', '255.255.255.254', '198.18.0.1', '192.0.0.8')
    foreach ($hostName in $platform) {
        $pack = New-CleanPack
        $pack.endpoints[0].host = $hostName
        Assert-Refused -Pack $pack -Code 'eindpunt-platform' -MessagePattern 'platform|interne|localhost|machine' -Reason "host $hostName"
    }
    $pack = New-CleanPack
    $pack.endpoints[0].host = '169.254.169.254'
    Assert-Refused -Pack $pack -Code 'eindpunt-platform' -MessagePattern 'metadata-service' -Reason 'de metadata-service noemt de melding'
    $pack.endpoints[0].host = '168.63.129.16'
    Assert-Refused -Pack $pack -Code 'eindpunt-platform' -MessagePattern 'WireServer' -Reason 'de WireServer noemt de melding'

    $hidden = @('2852039166', '0xA9FEA9FE', '0251.0376.0251.0376', '169.254.43518', '0x7f.1', '2130706433', '01.02.03.04', '1.2.3.4.5', '999.1.1.1', '0177.0.0.1')
    foreach ($hostName in $hidden) {
        $pack = New-CleanPack
        $pack.endpoints[0].host = $hostName
        Assert-Refused -Pack $pack -Code 'eindpunt-ip-vorm' -MessagePattern 'IPv4|hostnaam' -Reason "verborgen vorm $hostName"
    }

    $fine = @('license.example.nl', 'sub.license.example.nl', '123.example.com', '8.8.8.8', '203.0.113.7', '192.0.2.5', '198.51.100.9',
        '172.32.0.1', '172.15.255.255', '100.63.255.255', '100.128.0.1', '11.0.0.1', '169.255.0.1', '168.63.129.15', '168.63.129.17', '192.169.0.1')
    foreach ($hostName in $fine) {
        $pack = New-CleanPack
        $pack.endpoints[0].host = $hostName
        $result = Test-RisePack -Pack $pack
        Assert-True $result.Valid "een openbare host of een vast openbaar adres mag: $hostName ($(@($result.Violations | ForEach-Object { $_.Code }) -join ', '))"
    }
}

Invoke-ImageTest -Name 'Pakkettoets: http en https vragen een FQDN, tcp en udp een IPv4-adres; een naam bij tcp of udp is een waarschuwing (geen fout) en een IPv4-adres bij http of https is een fout' -Action {
    foreach ($protocol in @('http', 'https')) {
        $pack = New-CleanPack
        $pack.endpoints[0].protocol = $protocol
        $pack.endpoints[0].ports = @(80, 443)
        $result = Test-RisePack -Pack $pack
        Assert-True $result.Valid "$protocol met een FQDN mag: $(@($result.Violations | ForEach-Object { $_.Code }) -join ', ')"
        Assert-Equal 0 @($result.Warnings).Count "$protocol met een FQDN geeft geen waarschuwing"
        $pack.endpoints[0].host = '93.184.216.34'
        Assert-Refused -Pack $pack -Code 'eindpunt-http-fqdn' -MessagePattern 'FQDN' -Reason "$protocol met een IPv4-adres"
    }
    foreach ($protocol in @('tcp', 'udp')) {
        $pack = New-CleanPack
        $pack.endpoints[0].protocol = $protocol
        $pack.endpoints[0].host = '93.184.216.34'
        $result = Test-RisePack -Pack $pack
        Assert-True $result.Valid "$protocol met een IPv4-adres mag: $(@($result.Violations | ForEach-Object { $_.Code }) -join ', ')"
        Assert-Equal 0 @($result.Warnings).Count "$protocol met een IPv4-adres geeft geen waarschuwing"

        $pack = New-CleanPack
        $pack.endpoints[0].protocol = $protocol
        $result = Test-RisePack -Pack $pack
        Assert-True $result.Valid "$protocol met een naam blijft geldig (alleen een waarschuwing): $(@($result.Violations | ForEach-Object { $_.Code }) -join ', ')"
        Assert-Equal 'eindpunt-naam-tcp-udp' (@($result.Warnings | ForEach-Object { $_.Code }) -join ',') "$protocol met een naam geeft de waarschuwing"
        Assert-True ($result.Warnings[0].Message -match 'Azure Firewall Basic' -and $result.Warnings[0].Message -match 'Standard' -and $result.Warnings[0].Message -match 'eigenaar') 'de waarschuwing noemt Basic, Standard en de eigenaar'
    }
    # Het doel van een eindpunt (category): license of service, anders niets.
    foreach ($category in @('license', 'service')) {
        $pack = New-CleanPack
        $pack.endpoints[0] | Add-Member -NotePropertyName category -NotePropertyValue $category
        Assert-True (Test-RisePack -Pack $pack).Valid "category $category mag"
    }
    $pack = New-CleanPack
    $pack.endpoints[0] | Add-Member -NotePropertyName category -NotePropertyValue 'overig'
    Assert-Refused -Pack $pack -Code 'schema' -Reason 'een onbekende category'
    $pack = New-CleanPack
    $pack.endpoints[0].protocol = 'ftp'
    Assert-Refused -Pack $pack -Code 'schema' -Reason 'een onbekend protocol'
}

Invoke-ImageTest -Name 'Pakkettoets: een bestand of download zonder controlesom, over http of met een geheim wordt geweigerd' -Action {
    $pack = New-CleanPack
    $pack.files[0].PSObject.Properties.Remove('sha256')
    Assert-Refused -Pack $pack -Code 'geen-controlesom' -MessagePattern 'controlesom' -Reason 'bestand zonder sha256'
    $pack = New-CleanPack
    $pack.files[0].sha256 = 'abc'
    Assert-Refused -Pack $pack -Code 'geen-controlesom' -Reason 'sha256 met de verkeerde vorm'
    $pack = New-CleanPack
    $pack.files[0] | Add-Member -NotePropertyName url -NotePropertyValue 'http://download.example.nl/setup.msi'
    Assert-Refused -Pack $pack -Code 'download-niet-https' -MessagePattern 'https' -Reason 'download over http'
    $withLogin = 'https://user:pw' + '@' + 'download.example.nl/setup.msi'
    $signatureName = 's' + 'ig'
    $withSignature = "https://download.example.nl/setup.msi?$signatureName=abc"
    foreach ($url in @($withLogin, $withSignature, 'https://download.example.nl/setup.msi?token=abc')) {
        $pack = New-CleanPack
        $pack.files[0] | Add-Member -NotePropertyName url -NotePropertyValue $url
        Assert-Refused -Pack $pack -Code 'download-geheim' -MessagePattern 'geheimen' -Reason "url $url"
    }
    $pack = New-CleanPack
    $pack.files[0].name = '..\setup.msi'
    Assert-Refused -Pack $pack -Code 'bestandsnaam' -Reason 'pad in de bestandsnaam'
    $pack = New-CleanPack
    $pack.files = @($pack.files[0], $pack.files[0])
    Assert-Refused -Pack $pack -Code 'bestand-dubbel' -Reason 'bestand dubbel'
    $pack = New-CleanPack
    $pack.files[0] | Add-Member -NotePropertyName url -NotePropertyValue 'https://download.example.nl/setup.msi'
    Assert-True (Test-RisePack -Pack $pack).Valid 'een https-download met controlesom mag'
}

Invoke-ImageTest -Name 'Pakkettoets: een updater die aanstaat wordt geweigerd' -Action {
    $pack = New-CleanPack
    $pack.updatesDisabled = $false
    Assert-Refused -Pack $pack -Code 'updater-aan' -MessagePattern 'updater' -Reason 'updater aan'
    $pack = New-CleanPack
    $pack.PSObject.Properties.Remove('updatesDisabled')
    Assert-Refused -Pack $pack -Code 'updater-aan' -Reason 'updatesDisabled ontbreekt'
}

Invoke-ImageTest -Name 'Pakkettoets: een applicatie die code kan uitvoeren mag alleen de licentieserver bereiken' -Action {
    $pack = New-CleanPack
    $pack.canExecuteCode = $true
    Assert-True (Test-RisePack -Pack $pack).Valid 'een code-pakket met een licentieserver mag'
    $pack = New-CleanPack
    $pack.canExecuteCode = $true
    $pack.endpoints = @($pack.endpoints[0], [pscustomobject]@{ host = 'download.example.nl'; ports = @(443); protocol = 'tcp'; purpose = 'x' })
    Assert-Refused -Pack $pack -Code 'code-eindpunten' -MessagePattern 'licentieserver' -Reason 'meer dan een host'
    $pack = New-CleanPack
    $pack.canExecuteCode = $true
    $pack.license.kind = 'user'
    Assert-Refused -Pack $pack -Code 'code-eindpunten' -MessagePattern 'licentieserver' -Reason 'een eindpunt bij een andere licentievorm'
    $pack = New-CleanPack
    $pack.canExecuteCode = $true
    $pack.children = @([pscustomobject]@{ path = 'C:\Program Files\Ander\helper.exe'; reason = 'x' })
    Assert-Refused -Pack $pack -Code 'code-kind-buiten-eigen-map' -MessagePattern 'eigen map' -Reason 'kindproces buiten de eigen map'
    $pack.children = @([pscustomobject]@{ path = 'bin\csc.exe'; reason = 'x' })
    Assert-Refused -Pack $pack -Code 'code-kind-compiler' -MessagePattern 'compiler' -Reason 'compiler als kindproces'
    $pack.children = @([pscustomobject]@{ path = 'C:\Program Files\RISE Demo\bin\helper.exe'; reason = 'x' })
    Assert-True (Test-RisePack -Pack $pack).Valid 'een kindproces in de eigen map mag'
    $pack.children = @([pscustomobject]@{ path = 'helper.exe'; reason = 'x' })
    Assert-True (Test-RisePack -Pack $pack).Valid 'een relatief kindproces mag'
}

Invoke-ImageTest -Name 'Pakkettoets: er is geen uitzondering, ook niet met een tweede goedkeurder' -Action {
    foreach ($name in @('exception', 'waiver', 'approvedBy', 'secondApprover', 'override', 'skipLint')) {
        $pack = New-CleanPack
        $pack | Add-Member -NotePropertyName $name -NotePropertyValue $true
        Assert-Refused -Pack $pack -Code 'geen-uitzondering' -MessagePattern 'geen uitzondering' -Reason "eigenschap $name"
    }
    $pack = New-CleanPack
    $pack.canExecuteCode = $true
    $pack.endpoints = @($pack.endpoints[0], [pscustomobject]@{ host = 'download.example.nl'; ports = @(443); protocol = 'tcp'; purpose = 'x' })
    $pack | Add-Member -NotePropertyName approvedBy -NotePropertyValue 'tweede lezer'
    $result = Test-RisePack -Pack $pack
    Assert-True (-not $result.Valid) 'ook met een goedkeurder blijft het pakket geweigerd'
    Assert-True ((@($result.Violations | ForEach-Object { $_.Code }) -contains 'code-eindpunten')) 'en blijft de regel voor code-pakketten gelden'
}

Invoke-ImageTest -Name 'Pakkettoets: COM alleen uit een lijst, en declares zonder jokertekens' -Action {
    $pack = New-CleanPack
    $pack | Add-Member -NotePropertyName comObjects -NotePropertyValue @('{00000000-0000-0000-0000-000000000001}')
    Assert-Refused -Pack $pack -Code 'com-niet-toegestaan' -MessagePattern 'COM-object' -Reason 'COM zonder lijst'
    Assert-True (Test-RisePack -Pack $pack -AllowedComObject @('{00000000-0000-0000-0000-000000000001}')).Valid 'een object op de lijst mag'
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ services = @('Demo*') }
    Assert-Refused -Pack $pack -Code 'declares-jokerteken' -MessagePattern 'exacte namen' -Reason 'jokerteken in declares'
}

Invoke-ImageTest -Name 'Pakkettoets: declares.executables noemt alleen het exacte pad van een .exe in een map onder C:\ProgramData' -Action {
    $integrator = 'C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe'
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ executables = @($integrator, 'C:\ProgramData\Vendor\tool.exe') }
    Assert-True (Test-RisePack -Pack $pack).Valid 'het pad van Office en een exe in een vendormap mogen'
    foreach ($path in @(
            'C:\ProgramData\tool.exe', 'C:\ProgramData\Vendor\tool.dll', 'C:\ProgramData\Vendor\tool.cmd', 'C:\ProgramData\Vendor', 'C:\ProgramData\Vendor\',
            'C:\Tools\tool.exe', 'C:\Windows\System32\tool.exe', 'C:\Program Files\Vendor\tool.exe', 'D:\ProgramData\Vendor\tool.exe', 'c:\programdata\Vendor\tool.exe',
            'C:\ProgramData\Vendor\..\..\Windows\tool.exe', '%ProgramData%\Vendor\tool.exe', '\\server\share\tool.exe')) {
        $pack = New-CleanPack
        $pack.declares = [pscustomobject]@{ executables = @($path) }
        Assert-Refused -Pack $pack -Code 'declares-programma' -MessagePattern 'C:\\ProgramData' -Reason "executables $path"
    }
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ executables = @('C:\ProgramData\Vendor\*.exe') }
    Assert-Refused -Pack $pack -Code 'declares-jokerteken' -MessagePattern 'exacte namen' -Reason 'jokerteken in executables'
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ executables = @(1..6 | ForEach-Object { "C:\ProgramData\Vendor\tool$_.exe" }) }
    Assert-Refused -Pack $pack -Code 'schema' -MessagePattern 'schema' -Reason 'te veel programma''s'
}

Invoke-ImageTest -Name 'Pakkettoets: declares.packageCache noemt alleen de bestandsnaam van een .exe of .msi in de Package Cache, zonder pad en zonder jokerteken' -Action {
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ packageCache = @('VC_redist.x64.exe', 'vc_runtimeMinimum_x64.msi', 'dotnet-runtime-8.0.11-win-x64.exe', 'a.msi') }
    Assert-True (Test-RisePack -Pack $pack).Valid 'de bestandsnamen van de Visual C++ Redistributable en van een .NET-installer mogen'
    foreach ($name in @('C:\ProgramData\Package Cache\x\vc.msi', 'x\vc.msi', '..\vc.msi', 'vc.dll', 'vc.cab', 'vc', '.msi', 'vc msi.msi', 'vc.MSI', ('a' * 80 + '.msi'), '')) {
        $pack = New-CleanPack
        $pack.declares = [pscustomobject]@{ packageCache = @($name) }
        Assert-Refused -Pack $pack -Code 'declares-pakketcache' -MessagePattern 'bestandsnaam' -Reason "packageCache '$name'"
    }
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ packageCache = @('vc_runtime*.msi') }
    Assert-Refused -Pack $pack -Code 'declares-jokerteken' -MessagePattern 'exacte namen' -Reason 'jokerteken in packageCache'
    $pack = New-CleanPack
    $pack.declares = [pscustomobject]@{ packageCache = @(1..21 | ForEach-Object { "tool$_.msi" }) }
    Assert-Refused -Pack $pack -Code 'schema' -MessagePattern 'schema' -Reason 'te veel bestandsnamen'
}

Invoke-ImageTest -Name 'Pakkettoets: het schema wordt ook toegepast en een kapotte JSON wordt gemeld' -Action {
    $pack = New-CleanPack
    $pack.schemaVersion = 2
    Assert-Refused -Pack $pack -Code 'schema' -MessagePattern 'schema' -Reason 'onbekende schemaVersion'
    $pack = New-CleanPack
    $pack | Add-Member -NotePropertyName autoStart -NotePropertyValue $true
    Assert-Refused -Pack $pack -Code 'schema' -Reason 'onbekende sleutel'
    $result = Test-RisePack -Pack '{ dit is geen json'
    Assert-True (-not $result.Valid -and $result.Violations[0].Code -eq 'json') 'een kapotte JSON is een overtreding'
    $text = New-CleanPack | ConvertTo-Json -Depth 10
    Assert-True (Test-RisePack -Pack $text).Valid 'ook een JSON-tekst als invoer'
}

Invoke-ImageTest -Name 'Pakkettoets: de verbodslijst van de applicatiecontrole komt erbij als ze bestaat' -Action {
    $workspace = New-TestWorkspace
    try {
        $list = Join-Path $workspace 'block-list.json'
        [IO.File]::WriteAllText($list, '{ "deny": [ { "file": "C:\\Windows\\System32\\bginfo.exe" }, "InstallUtil.exe" ], "ignore": 5 }')
        $names = @(Get-AppControlBlockedName -Path $list)
        Assert-True (($names -contains 'bginfo') -and ($names -contains 'installutil')) 'bestandsnamen uit de lijst'
        Assert-Equal 0 @(Get-AppControlBlockedName -Path (Join-Path $workspace 'bestaat-niet.json')).Count 'zonder bestand geen extra namen'
        $pack = New-CleanPack
        $pack.startFiles[0].path = 'tools\bginfo.exe'
        $blocked = @($script:ShellAndScriptHosts) + $names
        $result = Test-RisePack -Pack $pack -BlockedProgram $blocked
        Assert-True ((@($result.Violations | ForEach-Object { $_.Code }) -contains 'start-shell')) 'een programma van de verbodslijst is geweigerd'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Pakkettoets: de map van het pakket, scripts in ASCII, installatiebestanden en controlesommen' -Action {
    $workspace = New-TestWorkspace
    try {
        $directory = Join-Path $workspace 'rise-demo'
        New-Item -ItemType Directory -Path (Join-Path $directory 'files') | Out-Null
        [IO.File]::WriteAllText((Join-Path $directory 'install.ps1'), "Write-Output 'ok'`n")
        [IO.File]::WriteAllText((Join-Path $directory 'smoketest.ps1'), "exit 0`n")
        [IO.File]::WriteAllBytes((Join-Path $directory 'files\setup.msi'), [Text.Encoding]::ASCII.GetBytes('installer'))
        $hash = (Get-FileHash -LiteralPath (Join-Path $directory 'files\setup.msi') -Algorithm SHA256).Hash.ToLowerInvariant()
        $pack = New-CleanPack
        $pack.files[0].sha256 = $hash
        $ok = Test-RisePack -Pack $pack -PackDirectory $directory
        Assert-True $ok.Valid "pakket met map: $(@($ok.Violations | ForEach-Object { $_.Message }) -join '; ')"

        $wrongHash = New-CleanPack
        Assert-Refused -Pack $wrongHash -Code 'controlesom-klopt-niet' -MessagePattern 'komt niet overeen' -PackDirectory $directory -Reason 'andere hash dan het bestand'

        [IO.File]::WriteAllBytes((Join-Path $directory 'files\extra.msi'), [Text.Encoding]::ASCII.GetBytes('x'))
        $pack.files = @($pack.files[0])
        Assert-Refused -Pack $pack -Code 'bestand-zonder-controlesom' -MessagePattern 'zonder controlesom' -PackDirectory $directory -Reason 'installatiebestand dat niet in pack.json staat'
        Remove-Item -LiteralPath (Join-Path $directory 'files\extra.msi')
        [IO.File]::WriteAllText((Join-Path $directory 'files\Bron.cs'), 'class A {}')
        Assert-True (Test-RisePack -Pack $pack -PackDirectory $directory).Valid 'een bronbestand zonder controlesom mag; de commit legt het vast'
        Remove-Item -LiteralPath (Join-Path $directory 'files\setup.msi')
        Assert-Refused -Pack $pack -Code 'bestand-ontbreekt' -MessagePattern 'ontbreekt' -PackDirectory $directory -Reason 'bestand uit pack.json bestaat niet'

        [IO.File]::WriteAllText((Join-Path $directory 'install.ps1'), "Write-Output 'caf$([char] 0x00e9)'")
        Assert-Refused -Pack (New-CleanPack) -Code 'script-niet-ascii' -MessagePattern 'ASCII' -PackDirectory $directory -Reason 'script met een teken buiten ASCII'
        Remove-Item -LiteralPath (Join-Path $directory 'smoketest.ps1')
        Assert-Refused -Pack (New-CleanPack) -Code 'bestand-ontbreekt' -MessagePattern 'smoketest' -PackDirectory $directory -Reason 'geen rooktest'
        $other = Join-Path $workspace 'andere-map'
        Copy-Item -LiteralPath $directory -Destination $other -Recurse
        Assert-Refused -Pack (New-CleanPack) -Code 'naam-map' -MessagePattern 'mapnaam' -PackDirectory $other -Reason 'mapnaam wijkt af'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Pakkettoets: het script geeft een exitcode van 0 bij een goed pakket en 1 met meldingen bij een slecht pakket' -Action {
    $workspace = New-TestWorkspace
    try {
        $good = Join-Path $workspace 'rise-demo'
        New-Item -ItemType Directory -Path $good | Out-Null
        [IO.File]::WriteAllText((Join-Path $good 'install.ps1'), "exit 0`n")
        [IO.File]::WriteAllText((Join-Path $good 'smoketest.ps1'), "exit 0`n")
        $pack = New-CleanPack
        $pack.files = @()
        [IO.File]::WriteAllText((Join-Path $good 'pack.json'), ($pack | ConvertTo-Json -Depth 10))
        $out = (Invoke-ChildPwsh -Arguments @('-File', $toolPath, '-Path', $good))
        Assert-Equal 0 $out.ExitCode 'exitcode 0 bij een goed pakket'
        Assert-True (($out.Output -join "`n") -match 'OK: pakket rise-demo') 'de uitvoer zegt OK'

        $bad = Join-Path $workspace 'rise-bad'
        Copy-Item -LiteralPath $good -Destination $bad -Recurse
        $pack.name = 'rise-bad'
        $pack.startFiles[0].path = 'cmd.exe'
        $pack.updatesDisabled = $false
        [IO.File]::WriteAllText((Join-Path $bad 'pack.json'), ($pack | ConvertTo-Json -Depth 10))
        $out = (Invoke-ChildPwsh -Arguments @('-File', $toolPath, '-Path', $bad))
        Assert-Equal 1 $out.ExitCode 'exitcode 1 bij een slecht pakket'
        $text = $out.Output -join "`n"
        Assert-True ($text -match 'GEWEIGERD: pakket rise-bad') 'de uitvoer zegt geweigerd'
        Assert-True ($text -match 'FOUT \[start-shell\]' -and $text -match 'FOUT \[updater-aan\]') 'elke overtreding staat erbij met een code'
        Assert-True ($text -match 'shell of scripthost') 'in het Nederlands'
        $none = (Invoke-ChildPwsh -Arguments @('-File', $toolPath))
        Assert-True ($none.ExitCode -ne 0) 'zonder opdracht een fout'
    }
    finally {
        Remove-TestWorkspace -Path $workspace
    }
}

Invoke-ImageTest -Name 'Pakkettoets: elk pakket in de repository voldoet' -Action {
    $root = Join-Path (Get-ImageRoot) 'packs'
    $directories = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'pack.json') })
    Assert-True ($directories.Count -ge 1) 'minstens een pakket'
    foreach ($directory in $directories) {
        $result = Test-RisePack -Pack (Get-Content -LiteralPath (Join-Path $directory.FullName 'pack.json') -Raw) -PackDirectory $directory.FullName
        Assert-True $result.Valid "pakket $($directory.Name) voldoet: $(@($result.Violations | ForEach-Object { "[$($_.Code)] $($_.Message)" }) -join '; ')"
    }
}

Write-TestSummary
