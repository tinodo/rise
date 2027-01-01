Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'AppLockerEvalHelpers.ps1')

# De toets van de AppLocker-regels voor de studenten. Get-RiseAppLockerXml staat in de module voor de VM
# (payload\scripts\lib\RiseAppControl.psm1); de gegevens staan in policy\applocker\applocker.json.
# Er wordt geen beleid gezet: Set-AppLockerPolicy komt hier niet voor. Waar de module AppLocker van Windows
# aanwezig is, vraagt een kindproces aan Test-AppLockerPolicy wat er met bestanden gebeurt (de cmdlet leest en
# controleert ook de XML). Anders drukt de toets 'SKIP: AppLocker ontbreekt' af en telt hij als geslaagd.
$moduleFile = Join-Path (Get-ImageRoot) 'payload\scripts\lib\RiseAppControl.psm1'
Import-Module $moduleFile -Force
$policyRoot = Join-Path (Get-ImageRoot) 'policy'
$workspace = New-TestWorkspace

$everyone = 'S-1-1-0'
$administrators = 'S-1-5-32-544'
$microsoft = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'

function Get-AppLockerDocument {
    param([Parameter(Mandatory)] [string] $Xml)
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($Xml)
    return $doc
}

function Select-AppLockerNodes {
    param(
        [Parameter(Mandatory)] [System.Xml.XmlDocument] $Doc,
        [Parameter(Mandatory)] [string] $XPath
    )
    foreach ($node in $Doc.SelectNodes($XPath)) { $node }
}

function Get-Rules {
    param([System.Xml.XmlDocument] $Doc, [string] $Collection)
    return @(Select-AppLockerNodes -Doc $Doc -XPath ("/AppLockerPolicy/RuleCollection[@Type='" + $Collection + "']/*[self::FilePathRule or self::FilePublisherRule or self::FileHashRule]"))
}

function New-PolicyRootCopy {
    # Een kopie van de gegevens met een aanpassing, voor de toetsen van de gegevensbestanden.
    param([Parameter(Mandatory)] [string] $Name, [Parameter(Mandatory)] [scriptblock] $Edit)
    $root = Join-Path $workspace $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'applocker') -Force | Out-Null
    $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
    & $Edit $data
    Set-Content -LiteralPath (Join-Path $root 'applocker\applocker.json') -Value ($data | ConvertTo-Json -Depth 10) -Encoding UTF8
    return $root
}

$demoApps = @(
    [pscustomobject]@{ Path = 'C:\Program Files\Demo\path-app.exe' }
    [pscustomobject]@{ Path = 'C:\Program Files\Demo\hash-app.exe'; Hash = ('AB' * 32); HashLength = '1234' }
    [pscustomobject]@{ Path = 'C:\Program Files\Vendor\vendor.exe'; Publisher = 'O=VENDOR, L=PLACE, S=STATE, C=NL'; ProductName = 'VENDOR APP' }
    [pscustomobject]@{ PackageName = 'Vendor.Packaged'; Publisher = 'CN=VENDOR, O=VENDOR, C=NL' }
)

# Programma's die studenten niet mogen starten, met de originele bestandsnaam zoals AppLocker die leest.
$expectedTools = [ordered]@{
    'cmd.exe' = @('CMD.EXE')
    'powershell.exe' = @('POWERSHELL.EXE')
    'pwsh.exe' = @('PWSH.EXE', 'PWSH.DLL')
    'powershell_ise.exe' = @('POWERSHELL_ISE.EXE')
    'wscript.exe' = @('WSCRIPT.EXE')
    'cscript.exe' = @('CSCRIPT.EXE')
    'mshta.exe' = @('MSHTA.EXE')
    'msiexec.exe' = @('MSIEXEC.EXE')
    'reg.exe' = @('REG.EXE')
    'regedit.exe' = @('REGEDIT.EXE')
    'certutil.exe' = @('CERTUTIL.EXE')
    'curl.exe' = @('CURL.EXE')
    'ssh.exe' = @('*')
    'mstsc.exe' = @('MSTSC.EXE')
    'hh.exe' = @('HH.EXE')
    'schtasks.exe' = @('SCHTASKS.EXE')
    'taskmgr.exe' = @('TASKMGR.EXE')
    'shutdown.exe' = @('SHUTDOWN.EXE')
}

try {
    $xml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $demoApps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32)
    $doc = Get-AppLockerDocument -Xml $xml

    Invoke-ImageTest -Name 'AppLocker-XML: goed gevormd, vier collecties aan, DLL uit en geen handhaving voor services' -Action {
        Assert-Equal 'AppLockerPolicy' $doc.DocumentElement.LocalName 'hoofdelement'
        Assert-Equal '1' $doc.DocumentElement.GetAttribute('Version') 'versie'
        $modes = @{}
        foreach ($collection in (Select-AppLockerNodes -Doc $doc -XPath '/AppLockerPolicy/RuleCollection')) {
            $modes[$collection.GetAttribute('Type')] = $collection.GetAttribute('EnforcementMode')
        }
        Assert-Equal 'Appx,Dll,Exe,Msi,Script' (($modes.Keys | Sort-Object) -join ',') 'collecties'
        foreach ($type in 'Appx', 'Exe', 'Msi', 'Script') { Assert-Equal 'Enabled' $modes[$type] "collectie $type staat aan" }
        Assert-Equal 'NotConfigured' $modes['Dll'] 'DLL-regels staan uit'
        Assert-Equal 0 @(Select-AppLockerNodes -Doc $doc -XPath '//RuleCollectionExtensions').Count 'geen handhaving voor services (SYSTEM en extensies blijven ongemoeid)'
        Assert-True ($xml -notmatch 'Services') 'het woord Services komt niet voor'
        Assert-Equal 0 @(Select-AppLockerNodes -Doc $doc -XPath "/AppLockerPolicy/RuleCollection[@Type='Dll']/*").Count 'de collectie DLL is leeg'
    }

    Invoke-ImageTest -Name 'Exe: de map Windows voor Everyone met de verboden hulpprogramma''s als uitzondering op uitgever en originele bestandsnaam, en de beschrijfbare mappen als uitzondering op pad' -Action {
        $rules = @(Get-Rules -Doc $doc -Collection 'Exe')
        $windows = @($rules | Where-Object { $_.LocalName -eq 'FilePathRule' -and $_.GetAttribute('UserOrGroupSid') -eq $everyone -and $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*' })
        Assert-Equal 1 $windows.Count 'een standaardregel voor de map Windows'
        Assert-Equal 'Allow' $windows[0].GetAttribute('Action') 'de regel staat toe'
        $actual = @($windows[0].SelectNodes('Exceptions/FilePublisherCondition') | ForEach-Object {
                $_.GetAttribute('BinaryName') + '|' + $_.GetAttribute('ProductName') + '|' + $_.GetAttribute('PublisherName')
            } | Sort-Object)
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $expected = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['binaryName'] } | ForEach-Object { $_.binaryName + '|' + $_.productName + '|' + $microsoft })
        # Dezelfde uitzondering (scp.exe, sftp.exe en ssh-keygen.exe delen de regel van ssh.exe: het product OpenSSH voor Windows) staat een keer in de XML.
        Assert-Equal ((@($expected | Sort-Object -Unique)) -join "`n") ($actual -join "`n") 'de uitzonderingen op uitgever zijn precies de hulpprogramma''s uit applocker.json, elke uitzondering een keer'
        Assert-Equal (@($actual | Select-Object -Unique).Count) @($actual).Count 'geen dubbele uitzonderingen'
        # De hulpprogramma's uit het ontwerp staan er nog, met dezelfde namen.
        $design = @()
        foreach ($tool in $expectedTools.Keys) {
            foreach ($binary in $expectedTools[$tool]) {
                $product = if ($tool -eq 'ssh.exe') { 'OPENSSH FOR WINDOWS' } else { '*' }
                $design += ($binary + '|' + $product + '|' + $microsoft)
            }
        }
        foreach ($item in $design) { Assert-True ($actual -contains $item) "het hulpprogramma uit het ontwerp staat er nog: $item" }
        # De uitzonderingen op pad: de beschrijfbare mappen en de paden van hulpprogramma's zonder originele bestandsnaam.
        $actualPaths = @($windows[0].SelectNodes('Exceptions/FilePathCondition') | ForEach-Object { $_.GetAttribute('Path') } | Sort-Object)
        $expectedPaths = @(@($data.windowsFolder.pathExceptions | ForEach-Object { $_.path }) + @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['paths'] } | ForEach-Object { $_.paths })) | Sort-Object
        Assert-Equal ($expectedPaths -join "`n") ($actualPaths -join "`n") 'de uitzonderingen op pad zijn de mappen en de paden uit applocker.json'
        foreach ($exception in $windows[0].SelectNodes('Exceptions/FilePublisherCondition')) {
            $range = $exception.SelectSingleNode('BinaryVersionRange')
            Assert-Equal '*' $range.GetAttribute('LowSection') 'geen ondergrens voor de versie'
            Assert-Equal '*' $range.GetAttribute('HighSection') 'geen bovengrens voor de versie'
        }
        $admin = @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $administrators -and $_.LocalName -eq 'FilePathRule' -and $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '*' })
        Assert-Equal 1 $admin.Count 'beheerders mogen alles'
        foreach ($rule in $rules) {
            $text = $rule.OuterXml
            Assert-True ($text -notmatch '(?i)%PROGRAMFILES%|%OSDRIVE%') 'de standaardregel voor Program Files is vervangen'
        }
    }

    Invoke-ImageTest -Name 'Geen regel op pad voor de verboden hulpprogramma''s' -Action {
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $names = @($data.toolRules.tools | ForEach-Object { ([string] $_.file).ToLowerInvariant() } | Select-Object -Unique)
        foreach ($rule in (Get-Rules -Doc $doc -Collection 'Exe')) {
            foreach ($condition in @($rule.SelectNodes('Conditions/FilePathCondition'))) {
                $path = $condition.GetAttribute('Path').ToLowerInvariant()
                foreach ($name in $names) { Assert-True ($path -notlike ('*' + $name)) "pad-regel voor $name" }
            }
        }
        foreach ($tool in $data.toolRules.tools) {
            if ($null -ne $tool.PSObject.Properties['binaryName']) { Assert-True ($tool.binaryName -notmatch '\\|/') "$($tool.file) heeft een pad als binaryName" }
        }
        # De hulpprogramma's uit het ontwerp zijn ongewijzigd: dezelfde bestanden en dezelfde namen.
        $fromDesign = @($data.toolRules.tools | Where-Object { $_.origin -eq 'ontwerp' })
        Assert-Equal ((@($expectedTools.Keys) | Sort-Object) -join ',') ((@($fromDesign | ForEach-Object { $_.file } | Select-Object -Unique) | Sort-Object) -join ',') 'de hulpprogramma''s uit het ontwerp'
        Assert-Equal @($expectedTools.Values | ForEach-Object { $_ }).Count $fromDesign.Count 'en hun originele bestandsnamen'
        foreach ($tool in $fromDesign) { Assert-True ($expectedTools[$tool.file] -contains $tool.binaryName) "$($tool.file) heeft de originele naam uit het ontwerp" }
    }

    Invoke-ImageTest -Name 'applocker.json: elke map en elk hulpprogramma heeft een bron en een bewijsstatus, de lijsten van de reviews staan erin en wat het systeem nodig heeft niet' -Action {
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $sourceKeys = @($data.bronnen.PSObject.Properties.Name)
        $kinds = @('gemeten', 'afgeleid', 'richtlijn', 'derde')
        foreach ($tool in $data.toolRules.tools) {
            Assert-True ($sourceKeys -contains $tool.origin) "$($tool.file) heeft een bekende origin"
            Assert-True ($kinds -ccontains $tool.evidence) "$($tool.file) heeft een bewijsstatus"
        }
        foreach ($folder in $data.windowsFolder.pathExceptions) {
            Assert-True ($kinds -ccontains $folder.evidence) "$($folder.path) heeft een bewijsstatus"
            Assert-True (@($folder.source).Count -gt 0) "$($folder.path) noemt een bron"
            foreach ($source in @($folder.source)) { Assert-True ($sourceKeys -contains $source) "$($folder.path): onbekende bron $source" }
            Assert-True ($folder.path -like '%WINDIR%\*\*') "$($folder.path) is een map onder %WINDIR% die op \* eindigt"
        }
        # De hulpprogramma's die de review noemt (22 december 2026).
        $toolFiles = @($data.toolRules.tools | ForEach-Object { ([string] $_.file).ToLowerInvariant() })
        $reviewTools = @(
            'csc.exe', 'vbc.exe', 'jsc.exe', 'ilasm.exe', 'regasm.exe', 'regsvcs.exe', 'ieexec.exe', 'msxsl.exe', 'forfiles.exe', 'pcalua.exe',
            'SyncAppvPublishingServer.exe', 'bitsadmin.exe', 'sc.exe', 'explorer.exe', 'regedit.exe', 'mmc.exe', 'notepad.exe', 'wordpad.exe', 'write.exe',
            'mspaint.exe', 'msra.exe', 'psr.exe', 'osk.exe', 'narrator.exe', 'magnify.exe', 'utilman.exe', 'sethc.exe', 'dxdiag.exe', 'msinfo32.exe',
            'perfmon.exe', 'resmon.exe', 'runas.exe', 'net.exe', 'net1.exe', 'netsh.exe'
        )
        foreach ($file in $reviewTools) { Assert-True ($toolFiles -contains $file.ToLowerInvariant()) "$file staat in de lijst met hulpprogramma's" }
        # De mappen die de review noemt.
        $folderPaths = @($data.windowsFolder.pathExceptions | ForEach-Object { ([string] $_.path).ToLowerInvariant() })
        $reviewFolders = @(
            'Temp', 'Tasks', 'tracing', 'Registration\CRMLog', 'System32\Tasks', 'SysWOW64\Tasks', 'System32\spool\drivers\color',
            'System32\spool\PRINTERS', 'System32\Com\dmp', 'debug\WIA'
        )
        foreach ($folder in $reviewFolders) { Assert-True ($folderPaths -contains ('%WINDIR%\' + $folder + '\*').ToLowerInvariant()) "$folder is een uitzondering op de regel voor Windows" }
        # Wat voor de sessie van een student nodig is, hoort er niet in: de uitzonderingen gelden ook voor programma's die Windows zelf start.
        $needed = @(
            'conhost.exe', 'dllhost.exe', 'taskhostw.exe', 'RuntimeBroker.exe', 'ctfmon.exe', 'sihost.exe', 'userinit.exe', 'rdpclip.exe',
            'fontdrvhost.exe', 'WerFault.exe', 'rundll32.exe', 'svchost.exe', 'dwm.exe', 'winlogon.exe', 'LogonUI.exe', 'ApplicationFrameHost.exe',
            'backgroundTaskHost.exe', 'smartscreen.exe', 'whoami.exe'
        )
        foreach ($file in $needed) { Assert-True ($toolFiles -notcontains $file.ToLowerInvariant()) "$file is nodig voor de sessie en staat niet in de lijst" }
        $binaryNames = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['binaryName'] } | ForEach-Object { ([string] $_.binaryName).ToUpperInvariant() })
        foreach ($file in $needed) { Assert-True ($binaryNames -notcontains $file.ToUpperInvariant()) "$file staat niet als originele bestandsnaam in de lijst" }
        # De toegankelijkheidsprogramma's zijn gemarkeerd, zodat de eigenaar kan beslissen.
        foreach ($file in 'osk.exe', 'narrator.exe', 'magnify.exe', 'utilman.exe', 'sethc.exe') {
            $entry = @($data.toolRules.tools | Where-Object { ([string] $_.file) -eq $file })[0]
            Assert-True ($null -ne $entry -and $null -ne $entry.PSObject.Properties['toegankelijkheid'] -and $entry.toegankelijkheid -eq $true) "$file is gemarkeerd als toegankelijkheidsprogramma"
        }
        # Een hulpprogramma zonder originele bestandsnaam heeft een vast pad onder Windows, zonder jokerteken. Alleen een kopie in een
        # componentmap van WinSxS heeft een * voor de map.
        foreach ($tool in $data.toolRules.tools) {
            if ($null -eq $tool.PSObject.Properties['binaryName']) {
                Assert-True (@($tool.paths).Count -gt 0) "$($tool.file) heeft geen binaryName en dus een pad"
                foreach ($path in @($tool.paths)) { Assert-True ($path -match '^%WINDIR%\\[^\*\?]+$' -or $path -match '^%WINDIR%\\WinSxS\\\*\\[^\\\*\?]+$') "$($tool.file): $path is een vast pad" }
            }
        }
        $pcalua = @($data.toolRules.tools | Where-Object { ([string] $_.file) -eq 'pcalua.exe' })[0]
        Assert-True (@($pcalua.paths) -contains '%WINDIR%\WinSxS\*\pcalua.exe') 'pcalua.exe is ook geweigerd in de componentmappen van WinSxS (daar heeft het bestand geen naam om op te letten)'
    }

    Invoke-ImageTest -Name 'applocker.json: de lijst van Microsoft (elf namen) en de bruikbare LOLBAS-bestanden (veertien) staan erin, elk met bron en bewijsstatus; wat een student of een pakket nodig heeft, staat er niet in' -Action {
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $byFile = @{}
        foreach ($tool in $data.toolRules.tools) { $byFile[([string] $tool.file).ToLowerInvariant()] = $tool }
        $microsoftList = [ordered]@{
            'msbuild.exe' = 'MSBUILD.EXE'; 'wsl.exe' = 'WSL.EXE'; 'wslconfig.exe' = 'WSLCONFIG.EXE'; 'bash.exe' = 'BASH.EXE'; 'installutil.exe' = 'INSTALLUTIL.EXE'
            'addinprocess.exe' = 'ADDINPROCESS.EXE'; 'addinprocess32.exe' = 'ADDINPROCESS32.EXE'; 'addinutil.exe' = 'ADDINUTIL.EXE'; 'aspnet_compiler.exe' = 'ASPNET_COMPILER.EXE'
            'infdefaultinstall.exe' = 'INFDEFAULTINSTALL.EXE'; 'microsoft.workflow.compiler.exe' = 'MICROSOFT.WORKFLOW.COMPILER.EXE'
        }
        foreach ($file in $microsoftList.Keys) {
            Assert-True ($byFile.ContainsKey($file)) "$file (lijst van Microsoft) staat in applocker.json"
            $entry = $byFile[$file]
            Assert-Equal 'learn-bypass' $entry.origin "$file heeft de bron van de lijst van Microsoft"
            Assert-Equal $microsoftList[$file] $entry.binaryName "$file heeft de originele bestandsnaam zoals AppLocker die leest"
            Assert-True (@('gemeten', 'afgeleid') -contains $entry.evidence) "$file heeft een bewijsstatus"
        }
        $lolbas = [ordered]@{
            'diantz.exe' = 'DIANTZ.EXE'; 'makecab.exe' = 'MAKECAB.EXE'; 'fsutil.exe' = 'FSUTIL.EXE'; 'ie4uinit.exe' = 'IE4UINIT.EXE'; 'ngentask.exe' = 'NGENTASK.EXE'
            'pnputil.exe' = 'PNPUTIL.EXE'; 'setres.exe' = 'SETRES.EXE'; 'stordiag.exe' = 'STORDIAG.EXE'; 'unregmp2.exe' = 'UNREGMP2.EXE'; 'setupugc.exe' = 'SETUPUGC.EXE'
            'dnscmd.exe' = 'DNSCMD.EXE'; 'scp.exe' = '*'; 'sftp.exe' = '*'; 'ssh-keygen.exe' = '*'
        }
        foreach ($file in $lolbas.Keys) {
            Assert-True ($byFile.ContainsKey($file)) "$file (LOLBAS) staat in applocker.json"
            $entry = $byFile[$file]
            Assert-Equal 'lolbas' $entry.origin "$file heeft de bron LOLBAS"
            Assert-Equal $lolbas[$file] $entry.binaryName "$file heeft de originele bestandsnaam zoals AppLocker die leest"
            Assert-True (@('gemeten', 'afgeleid') -contains $entry.evidence) "$file heeft een bewijsstatus"
            Assert-True (([string] $entry.note) -match 'LOLBAS') "$file noemt zijn LOLBAS-categorie"
        }
        foreach ($file in 'scp.exe', 'sftp.exe', 'ssh-keygen.exe') {
            Assert-Equal 'OPENSSH FOR WINDOWS' $byFile[$file].productName "${file}: de regel op het product, zoals ssh.exe"
            Assert-Equal 'gemeten' $byFile[$file].evidence "${file}: gemeten (geen originele bestandsnaam, wel het product)"
        }
        # Wat niet op deze machine gemeten is, is afgeleid en heeft een tweede vangnet op pad.
        foreach ($file in 'diantz.exe', 'setres.exe', 'dnscmd.exe') {
            Assert-Equal 'afgeleid' $byFile[$file].evidence "$file stond niet op de werkplek: afgeleid"
            Assert-True (@($byFile[$file].paths).Count -gt 0) "$file heeft de paden als tweede vangnet"
        }
        foreach ($file in 'msbuild.exe', 'wsl.exe', 'bash.exe', 'installutil.exe', 'makecab.exe', 'fsutil.exe', 'pnputil.exe') {
            Assert-Equal 'gemeten' $byFile[$file].evidence "$file is op de werkplek gemeten"
        }
        foreach ($source in 'learn-bypass', 'lolbas', 'meting-werkplek-25dec') {
            $entry = $data.bronnen.PSObject.Properties[$source]
            Assert-True ($null -ne $entry) "de bron $source staat in bronnen"
            Assert-True (([string] $entry.Value.naam).Length -gt 0) "de bron $source heeft een naam"
        }
        Assert-True (([string] $data.bronnen.'learn-bypass'.url) -match '^https://learn\.microsoft\.com/') 'de lijst van Microsoft heeft een Learn-adres'
        Assert-Equal '2026-05-13' $data.bronnen.'learn-bypass'.bijgewerkt 'met de datum waarop Learn de pagina bijwerkte'
        # De exceptions staan in de XML en maken een student niet blind voor wat de sessie nodig heeft: niets uit de lijst staat ook als applicatie van een pakket of als hulpprogramma voor de sessie.
        $newFiles = @($microsoftList.Keys) + @($lolbas.Keys)
        $needed = @('conhost.exe', 'dllhost.exe', 'taskhostw.exe', 'RuntimeBroker.exe', 'ctfmon.exe', 'sihost.exe', 'userinit.exe', 'rdpclip.exe', 'fontdrvhost.exe', 'WerFault.exe', 'rundll32.exe',
            'svchost.exe', 'dwm.exe', 'winlogon.exe', 'LogonUI.exe', 'ApplicationFrameHost.exe', 'backgroundTaskHost.exe', 'smartscreen.exe', 'whoami.exe', 'hostname.exe', 'runonce.exe', 'explorer.exe', 'msedge.exe')
        foreach ($file in $needed) { Assert-True ($newFiles -notcontains $file.ToLowerInvariant()) "$file is nodig voor de sessie en is niet nieuw in de lijst" }
        $packFiles = @(Get-ChildItem -LiteralPath (Join-Path (Get-ImageRoot) 'packs') -Filter 'pack.json' -Recurse -File)
        Assert-True ($packFiles.Count -ge 1) 'er is minstens een pakket'
        foreach ($packFile in $packFiles) {
            $pack = Get-Content -LiteralPath $packFile.FullName -Raw | ConvertFrom-Json
            $programs = @(@($pack.startFiles | ForEach-Object { [string] $_.path }) + @(@($pack.children) | Where-Object { $null -ne $_ } | ForEach-Object { [string] $_.path }))
            foreach ($program in $programs) {
                $leaf = [System.IO.Path]::GetFileName($program.Replace('/', '\')).ToLowerInvariant()
                Assert-True ($newFiles -notcontains $leaf) ("het pakket " + $pack.name + ' start ' + $leaf + ', dat studenten niet mogen starten')
            }
        }
        # Elke uitzondering staat in de XML van een leeg profiel (de regel voor de map Windows).
        $emptyDoc = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @())
        $windowsRule = @(Get-Rules -Doc $emptyDoc -Collection 'Exe' | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $everyone -and $_.LocalName -eq 'FilePathRule' -and $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*' })[0]
        $binaryNames = @($windowsRule.SelectNodes('Exceptions/FilePublisherCondition') | ForEach-Object { $_.GetAttribute('BinaryName') })
        foreach ($file in $microsoftList.Keys) { Assert-True ($binaryNames -contains $microsoftList[$file]) ("de XML weigert " + $microsoftList[$file]) }
        foreach ($file in 'diantz.exe', 'makecab.exe', 'fsutil.exe', 'ie4uinit.exe', 'ngentask.exe', 'pnputil.exe', 'setres.exe', 'stordiag.exe', 'unregmp2.exe', 'setupugc.exe', 'dnscmd.exe') {
            Assert-True ($binaryNames -contains $lolbas[$file]) ("de XML weigert " + $lolbas[$file])
        }
        Assert-True ($binaryNames -contains '*') 'de regel op het product OpenSSH voor Windows (ssh, scp, sftp en ssh-keygen) staat erin'
        $paths = @($windowsRule.SelectNodes('Exceptions/FilePathCondition') | ForEach-Object { $_.GetAttribute('Path') })
        foreach ($path in '%WINDIR%\System32\diantz.exe', '%WINDIR%\SysWOW64\dnscmd.exe', '%WINDIR%\System32\setres.exe') { Assert-True ($paths -contains $path) "de XML weigert ook het pad $path" }
    }

    Invoke-ImageTest -Name 'Toegankelijkheid: -Accessibility haalt de uitzondering voor osk, narrator en magnifier uit de regel voor Windows; utilman en sethc blijven geweigerd; onbekende id''s zijn een fout' -Action {
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $ids = @{ osk = 'OSK.EXE'; narrator = 'SR.EXE'; magnifier = 'SCREENMAGNIFIER.EXE' }
        # De id's in applocker.json zijn dezelfde als in het profielschema en in het plafond.
        $marked = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['accessibilityId'] })
        Assert-Equal 'magnifier,narrator,osk' ((@($marked | ForEach-Object { $_.accessibilityId }) | Sort-Object) -join ',') 'drie hulpmiddelen hebben een id'
        $profileSchema = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'schemas\profile.schema.json') -Raw | ConvertFrom-Json
        Assert-Equal 'magnifier,narrator,osk' ((@($profileSchema.properties.accessibility.properties.PSObject.Properties.Name) | Sort-Object) -join ',') 'het profielschema kent dezelfde id''s'
        $ceilingSchema = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'schemas\ceiling.schema.json') -Raw | ConvertFrom-Json
        Assert-Equal 'magnifier,narrator,osk' ((@($ceilingSchema.properties.accessibility.items.enum) | Sort-Object) -join ',') 'het plafondschema kent dezelfde id''s'
        $configSchema = Get-Content -LiteralPath (Join-Path (Get-ImageRoot) 'schemas\image-config.schema.json') -Raw | ConvertFrom-Json
        Assert-Equal 'magnifier,narrator,osk' ((@($configSchema.properties.accessibility.properties.allowed.items.enum) | Sort-Object) -join ',') 'het configuratieschema kent dezelfde id''s'
        Assert-Equal 'magnifier,narrator,osk' ((@($configSchema.properties.postBuild.properties.accessibility.items.enum) | Sort-Object) -join ',') 'ook voor het testprofiel'
        # utilman en sethc zijn toegankelijkheid maar hebben geen id: buiten het plafond.
        foreach ($file in 'utilman.exe', 'sethc.exe') {
            $entry = @($data.toolRules.tools | Where-Object { $_.file -eq $file })[0]
            Assert-True ($entry.toegankelijkheid -eq $true -and $null -eq $entry.PSObject.Properties['accessibilityId']) "$file is toegankelijkheid zonder id"
        }

        $getExceptions = {
            param([string] $Xml)
            $document = Get-AppLockerDocument -Xml $Xml
            $rule = @(Get-Rules -Doc $document -Collection 'Exe' | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $everyone -and $_.LocalName -eq 'FilePathRule' -and $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*' })[0]
            return @($rule.SelectNodes('Exceptions/FilePublisherCondition') | ForEach-Object { $_.GetAttribute('BinaryName') })
        }
        $none = & $getExceptions (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @())
        foreach ($name in @($ids.Values) + @('UTILMAN2.EXE', 'SETHC.EXE')) { Assert-True ($none -contains $name) "standaard geweigerd: $name" }
        $emptyList = & $getExceptions (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @())
        Assert-Equal ($none -join ',') ($emptyList -join ',') 'een lege lijst verandert niets'
        $nullList = & $getExceptions (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility $null)
        Assert-Equal ($none -join ',') ($nullList -join ',') 'null verandert niets'
        foreach ($case in @(@('osk'), @('narrator'), @('magnifier'), @('osk', 'magnifier'), @('osk', 'narrator', 'magnifier'), @('osk', 'osk'))) {
            $names = & $getExceptions (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility $case)
            foreach ($id in $ids.Keys) {
                if ($case -contains $id) { Assert-True ($names -notcontains $ids[$id]) ("met " + ($case -join ',') + ": $id staat niet meer tussen de uitzonderingen") }
                else { Assert-True ($names -contains $ids[$id]) ("met " + ($case -join ',') + ": $id blijft geweigerd") }
            }
            Assert-True ($names -contains 'UTILMAN2.EXE' -and $names -contains 'SETHC.EXE') ("met " + ($case -join ',') + ': utilman en sethc blijven geweigerd')
            Assert-Equal ($none.Count - @($case | Select-Object -Unique).Count) $names.Count ("met " + ($case -join ',') + ': precies die uitzonderingen zijn weg')
        }
        # Het beleid verandert alleen daardoor: de vingerafdruk is anders met osk dan zonder, en gelijk bij een tweede keer.
        $withOsk = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk')
        $plain = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()
        Assert-True ((Get-RiseAppLockerFingerprint -Xml $withOsk) -ne (Get-RiseAppLockerFingerprint -Xml $plain)) 'andere vingerafdruk met osk'
        Assert-Equal (Get-RiseAppLockerFingerprint -Xml $withOsk) (Get-RiseAppLockerFingerprint -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk'))) 'dezelfde vingerafdruk bij dezelfde invoer'
        Assert-Equal (Get-RiseAppLockerFingerprint -Xml $withOsk) (Get-RiseAppLockerFingerprint -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk', 'osk'))) 'ook bij een dubbele id'
        # Onbekende id's.
        foreach ($bad in 'utilman', 'sethc', 'utilman.exe', 'Osk', 'magnify', 'x', 'osk,narrator') {
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @($bad) } -Pattern 'Onbekend hulpmiddel voor toegankelijkheid' -Message ("een onbekend id: $bad")
        }
        Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk', 'sethc') } -Pattern 'utilman\.exe en sethc\.exe staan buiten het plafond' -Message 'sethc naast een geldig id'
        # De gegevens zelf: een accessibilityId moet kloppen.
        foreach ($case in @(
                @{ Name = 'bad-id'; Pattern = 'accessibilityId'; Edit = { param($d) $t = @($d.toolRules.tools | Where-Object { $_.file -eq 'osk.exe' })[0]; $t.accessibilityId = 'utilman' } },
                @{ Name = 'id-without-flag'; Pattern = 'toegankelijkheid true'; Edit = { param($d) $t = @($d.toolRules.tools | Where-Object { $_.file -eq 'osk.exe' })[0]; $t.toegankelijkheid = $false } },
                @{ Name = 'double-id'; Pattern = 'twee hulpprogramma'; Edit = { param($d) $t = @($d.toolRules.tools | Where-Object { $_.file -eq 'narrator.exe' })[0]; $t.accessibilityId = 'osk' } }
            )) {
            $badRoot = New-PolicyRootCopy -Name ('acc-' + $case.Name) -Edit $case.Edit
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $badRoot -Apps @() } -Pattern $case.Pattern -Message ('applocker.json: ' + $case.Name)
        }
        # In de vorm deny maken de hulpmiddelen die aan staan ook geen verbodsregel.
        $denyRoot = New-PolicyRootCopy -Name 'acc-deny' -Edit { param($d) $d.toolRules.mode = 'deny'; $d.toolRules.studentGroupSid = 'S-1-5-21-1000000000-2000000000-3000000000-1001' }
        $denyDoc = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $denyRoot -Apps @() -Accessibility @('osk'))
        $denyBinaries = @(Get-Rules -Doc $denyDoc -Collection 'Exe' | Where-Object { $_.GetAttribute('Action') -eq 'Deny' } | ForEach-Object { $_.SelectSingleNode('Conditions/FilePublisherCondition') } | Where-Object { $null -ne $_ } | ForEach-Object { $_.GetAttribute('BinaryName') })
        Assert-True ($denyBinaries -notcontains 'OSK.EXE' -and $denyBinaries -contains 'SR.EXE') 'in de vorm deny: osk krijgt geen verbod, narrator wel'
    }

    Invoke-ImageTest -Name 'Get-RiseAppLockerAccessibility: leest uit het effectieve beleid welke hulpmiddelen een student kan starten' -Action {
        $stateFor = {
            param([string] $Xml)
            $runner = { param($Action, $Arguments) if ($Action -eq 'service-state') { return [pscustomobject]@{ StartType = 'Automatic'; Status = 'Running' } }; return $Xml }.GetNewClosure()
            return Get-RiseAppLockerState -Runner $runner
        }
        $result = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -State (& $stateFor (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()))
        Assert-True $result.PolicyPresent 'de regel voor de map Windows is gevonden'
        Assert-Equal 0 @($result.Open).Count 'standaard is niets open'
        Assert-Equal 0 @($result.FixedOpen).Count 'en utilman en sethc zijn geweigerd'
        $result = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -State (& $stateFor (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk', 'magnifier')))
        Assert-Equal 'magnifier,osk' (@($result.Open) -join ',') 'osk en magnifier zijn open'
        Assert-Equal 0 @($result.FixedOpen).Count 'utilman en sethc blijven geweigerd'
        # Via de Runner van de module (dezelfde weg als de probe).
        $runner = { param($Action, $Arguments) if ($Action -eq 'service-state') { return [pscustomobject]@{ StartType = 'Automatic'; Status = 'Running' } }; return (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('narrator')) }.GetNewClosure()
        $viaRunner = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -Runner $runner
        Assert-Equal 'narrator' (@($viaRunner.Open) -join ',') 'via de runner'
        # Een beleid zonder uitzonderingen laat ook utilman en sethc starten: dat meldt FixedOpen.
        $noExceptions = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility @('osk', 'narrator', 'magnifier')
        $document = Get-AppLockerDocument -Xml $noExceptions
        foreach ($node in @($document.SelectNodes("//FilePublisherCondition[ancestor::Exceptions and (@BinaryName='UTILMAN2.EXE' or @BinaryName='SETHC.EXE')]"))) { [void] $node.ParentNode.RemoveChild($node) }
        $opened = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -State (& $stateFor $document.OuterXml)
        Assert-Equal 'magnifier,narrator,osk' (@($opened.Open) -join ',') 'alles open'
        Assert-Equal 'sethc.exe,utilman.exe' (@($opened.FixedOpen) -join ',') 'utilman en sethc zijn open: dat mag nooit'
        # Geen beleid, of een beleid zonder de regel voor de map Windows: PolicyPresent is onwaar.
        $empty = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -State (& $stateFor '<AppLockerPolicy Version="1"></AppLockerPolicy>')
        Assert-True (-not $empty.PolicyPresent) 'geen collecties: geen beleid'
        $failing = { param($Action, $Arguments) throw 'geen AppLocker' }
        $none = Get-RiseAppLockerAccessibility -PolicyRoot $policyRoot -Runner $failing
        Assert-True (-not $none.PolicyPresent) 'een beleid dat niet te lezen is'
    }

    Invoke-ImageTest -Name 'Applicaties van het profiel: hash, uitgever of volledig pad, en de RISE-shell op hash' -Action {
        $rules = @(Get-Rules -Doc $doc -Collection 'Exe')
        $byName = @{}
        foreach ($rule in $rules) { $byName[$rule.GetAttribute('Name')] = $rule }
        $path = $byName['Profiel: path-app.exe']
        Assert-Equal 'FilePathRule' $path.LocalName 'zonder hash of uitgever: een pad-regel'
        Assert-Equal 'C:\Program Files\Demo\path-app.exe' $path.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') 'volledig pad, geen jokerteken'
        Assert-Equal $everyone $path.GetAttribute('UserOrGroupSid') 'voor Everyone'
        $hash = $byName['Profiel: hash-app.exe']
        Assert-Equal 'FileHashRule' $hash.LocalName 'met hash: een hash-regel'
        $fileHash = $hash.SelectSingleNode('Conditions/FileHashCondition/FileHash')
        Assert-Equal ('0x' + ('AB' * 32)) $fileHash.GetAttribute('Data') 'de hash is SHA-256 met 0x en hoofdletters'
        Assert-Equal 'SHA256' $fileHash.GetAttribute('Type') 'type'
        Assert-Equal '1234' $fileHash.GetAttribute('SourceFileLength') 'lengte van het bronbestand'
        $publisher = $byName['Profiel: vendor.exe']
        Assert-Equal 'FilePublisherRule' $publisher.LocalName 'met uitgever: een uitgeversregel'
        $condition = $publisher.SelectSingleNode('Conditions/FilePublisherCondition')
        Assert-Equal 'VENDOR.EXE' $condition.GetAttribute('BinaryName') 'originele bestandsnaam in hoofdletters'
        Assert-Equal 'VENDOR APP' $condition.GetAttribute('ProductName') 'productnaam'
        $shell = $byName['RISE-shell']
        Assert-Equal 'FileHashRule' $shell.LocalName 'de RISE-shell staat op hash'
        Assert-Equal 'RiseShell.exe' $shell.SelectSingleNode('Conditions/FileHashCondition/FileHash').GetAttribute('SourceFileName') 'bestandsnaam van de shell'
        Assert-Equal 0 @($rules | Where-Object { $_.GetAttribute('Name') -like '*Program Files*' }).Count 'geen algemene regel voor Program Files'
        $appRules = @($rules | Where-Object { $_.GetAttribute('Name') -like 'Profiel:*' })
        Assert-Equal 3 $appRules.Count 'precies de applicaties van het profiel'
    }

    Invoke-ImageTest -Name 'Packaged apps: beheerders, de platformpakketten en de apps van het profiel, de collectie is nooit leeg' -Action {
        $rules = @(Get-Rules -Doc $doc -Collection 'Appx')
        Assert-Equal 3 $rules.Count 'beheerders, een platformpakket en een app'
        $app = @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $everyone -and $_.GetAttribute('Name') -notlike 'Platform:*' })
        Assert-Equal 1 $app.Count 'een regel van het profiel voor Everyone'
        $condition = $app[0].SelectSingleNode('Conditions/FilePublisherCondition')
        Assert-Equal 'CN=VENDOR, O=VENDOR, C=NL' $condition.GetAttribute('PublisherName') 'uitgever van de packaged app'
        Assert-Equal 'Vendor.Packaged' $condition.GetAttribute('ProductName') 'naam van het pakket'
        Assert-Equal 1 @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $administrators }).Count 'beheerders mogen alle packaged apps'
        $empty = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @())
        $emptyRules = @(Get-Rules -Doc $empty -Collection 'Appx')
        Assert-Equal 'Beheerders: alle packaged apps,Platform: Microsoft.AAD.BrokerPlugin' (($emptyRules | ForEach-Object { $_.GetAttribute('Name') } | Sort-Object) -join ',') 'zonder packaged apps: beheerders en het platform'
    }

    Invoke-ImageTest -Name 'Platform: de vaste onderdelen staan er ook zonder applicaties, op uitgever en vaste naam, voor iedereen' -Action {
        $empty = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @())
        foreach ($document in $doc, $empty) {
            $platformRules = @(@(Get-Rules -Doc $document -Collection 'Exe') + @(Get-Rules -Doc $document -Collection 'Appx') | Where-Object { $_.GetAttribute('Name') -like 'Platform:*' })
            $actual = @($platformRules | ForEach-Object {
                    $condition = $_.SelectSingleNode('Conditions/FilePublisherCondition')
                    $_.GetAttribute('UserOrGroupSid') + '|' + $_.GetAttribute('Action') + '|' + $condition.GetAttribute('PublisherName') + '|' + $condition.GetAttribute('ProductName') + '|' + $condition.GetAttribute('BinaryName')
                } | Sort-Object)
            $expected = @(
                # SYSTEM start deze onder de gebruiker of LOCAL SERVICE; alleen voor SYSTEM werkte nooit.
                "$everyone|Allow|$microsoft|*|DEFENDERAIPLATFORMHOST.EXE"
                "$everyone|Allow|$microsoft|*|DEFENDERSESSIONHELPER.EXE"
                "$everyone|Allow|$microsoft|*|RDPSTARTUPLAUNCHER.EXE"
                "$everyone|Allow|CN=Microsoft Windows, O=Microsoft Corporation, L=Redmond, S=Washington, C=US|Microsoft.AAD.BrokerPlugin|*"
            ) | Sort-Object
            Assert-Equal ($expected -join "`n") ($actual -join "`n") 'precies de vaste platformregels'
        }
    }

    Invoke-ImageTest -Name 'Script en Windows Installer: alleen beheerders, voor studenten geen toestemmingsregel' -Action {
        foreach ($type in 'Script', 'Msi') {
            $rules = @(Get-Rules -Doc $doc -Collection $type)
            Assert-Equal 1 $rules.Count "een regel in $type"
            Assert-Equal $administrators $rules[0].GetAttribute('UserOrGroupSid') "alleen beheerders in $type"
            Assert-Equal 'Allow' $rules[0].GetAttribute('Action') "toestaan in $type"
        }
    }

    Invoke-ImageTest -Name 'De gegevens van de applicaties worden gecontroleerd en foute invoer wordt geweigerd' -Action {
        $refused = @(
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Program Files\Demo\*' }); Pattern = 'jokerteken' }
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Program Files\Demo\..\x.exe' }); Pattern = 'jokerteken' }
            @{ Apps = @([pscustomobject]@{ Path = 'demo\app.exe' }); Pattern = 'volledig pad' }
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Program Files\Demo\app.dll' }); Pattern = '\.exe' }
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Windows\System32\cmd.exe' }); Pattern = 'hulpprogramma' }
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Program Files\PowerShell\7\pwsh.exe' }); Pattern = 'hulpprogramma' }
            @{ Apps = @([pscustomobject]@{ Path = 'C:\Program Files\Demo\app.exe'; Hash = 'ABCD' }); Pattern = 'SHA-256' }
            @{ Apps = @([pscustomobject]@{ PackageName = 'Vendor.Packaged' }); Pattern = 'uitgever is verplicht' }
            @{ Apps = @([pscustomobject]@{ Hash = ('AB' * 32) }); Pattern = 'geen Path' }
        )
        foreach ($case in $refused) {
            $apps = $case.Apps
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps } -Pattern $case.Pattern -Message ('invoer geweigerd: ' + $case.Pattern)
        }
        $double = @(
            [pscustomobject]@{ Path = 'C:\Program Files\Demo\app.exe' }
            [pscustomobject]@{ Path = 'c:\program files\demo\APP.exe' }
        )
        $doubleDoc = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $double)
        Assert-Equal 1 @(Get-Rules -Doc $doubleDoc -Collection 'Exe' | Where-Object { $_.GetAttribute('Name') -like 'Profiel:*' }).Count 'dezelfde applicatie krijgt een regel'
        $ids = @(Select-AppLockerNodes -Doc $doc -XPath '//*[@Id]' | ForEach-Object { $_.GetAttribute('Id') })
        Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'elke regel heeft een eigen ID'
    }

    Invoke-ImageTest -Name 'De vorm deny: een verbod voor een studentengroep, en geen groep die ook beheerders bevat' -Action {
        $studentSid = 'S-1-5-21-1000000000-2000000000-3000000000-1001'
        $denyRoot = New-PolicyRootCopy -Name 'deny-mode' -Edit { param($data) $data.toolRules.mode = 'deny'; $data.toolRules.studentGroupSid = 'S-1-5-21-1000000000-2000000000-3000000000-1001' }
        $denyDoc = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $denyRoot -Apps @())
        $rules = @(Get-Rules -Doc $denyDoc -Collection 'Exe')
        $denies = @($rules | Where-Object { $_.GetAttribute('Action') -eq 'Deny' })
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $expectedBinaryDenies = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['binaryName'] }).Count
        $expectedPathDenies = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['paths'] } | ForEach-Object { $_.paths }).Count
        Assert-Equal ($expectedBinaryDenies + $expectedPathDenies) $denies.Count 'een verbod per hulpprogramma en per pad'
        foreach ($deny in $denies) {
            Assert-Equal $studentSid $deny.GetAttribute('UserOrGroupSid') 'het verbod is voor de studentengroep'
        }
        Assert-Equal $expectedBinaryDenies @($denies | Where-Object { $_.LocalName -eq 'FilePublisherRule' }).Count 'het verbod staat op uitgever en originele bestandsnaam'
        Assert-Equal $expectedPathDenies @($denies | Where-Object { $_.LocalName -eq 'FilePathRule' }).Count 'en voor een bestand zonder originele bestandsnaam op pad'
        $windows = @($rules | Where-Object { $_.LocalName -eq 'FilePathRule' -and $_.GetAttribute('UserOrGroupSid') -eq $everyone })
        Assert-Equal 0 @($windows[0].SelectNodes('Exceptions/FilePublisherCondition')).Count 'in de vorm deny zijn er geen uitzonderingen op uitgever'
        Assert-Equal @($data.windowsFolder.pathExceptions).Count @($windows[0].SelectNodes('Exceptions/FilePathCondition')).Count 'maar de beschrijfbare mappen blijven uitzonderingen op de regel voor Windows'
        $override = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $denyRoot -Apps @() -StudentGroupSid 'S-1-5-21-1000000000-2000000000-3000000000-1002')
        Assert-Equal 'S-1-5-21-1000000000-2000000000-3000000000-1002' (@(Get-Rules -Doc $override -Collection 'Exe' | Where-Object { $_.GetAttribute('Action') -eq 'Deny' })[0]).GetAttribute('UserOrGroupSid') 'de parameter gaat voor'
        foreach ($sid in $everyone, 'S-1-5-32-545', 'S-1-5-11', $administrators) {
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $denyRoot -Apps @() -StudentGroupSid $sid } -Pattern 'beheerders' -Message "groep $sid weigeren"
        }
        $noGroup = New-PolicyRootCopy -Name 'deny-without-group' -Edit { param($data) $data.toolRules.mode = 'deny'; $data.toolRules.studentGroupSid = $null }
        Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $noGroup -Apps @() } -Pattern 'studentengroep' -Message 'deny zonder groep'
    }

    Invoke-ImageTest -Name 'applocker.json: onvolledige of onjuiste gegevens worden geweigerd' -Action {
        $cases = @(
            @{ Name = 'bad-schema'; Pattern = 'schemaVersion'; Edit = { param($data) $data.schemaVersion = 2 } }
            @{ Name = 'bad-publisher'; Pattern = 'toolRules.publisher'; Edit = { param($data) $data.toolRules.publisher = '' } }
            @{ Name = 'bad-mode'; Pattern = 'verwacht exceptions of deny'; Edit = { param($data) $data.toolRules.mode = 'allow' } }
            @{ Name = 'bad-binary'; Pattern = 'pad als binaryName'; Edit = { param($data) $data.toolRules.tools[0].binaryName = 'C:\Windows\System32\cmd.exe' } }
            @{ Name = 'no-tools'; Pattern = 'lijst met hulpprogramma'; Edit = { param($data) $data.toolRules.tools = @() } }
            @{ Name = 'folder-no-wildcard'; Pattern = 'verwacht een map onder'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].path = '%WINDIR%\Temp' } }
            @{ Name = 'folder-outside-windows'; Pattern = 'verwacht een map onder'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].path = 'C:\Temp\*' } }
            @{ Name = 'folder-parent-segment'; Pattern = 'verwacht een map onder'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].path = '%WINDIR%\..\Users\*' } }
            @{ Name = 'folder-inner-wildcard'; Pattern = 'verwacht een map onder'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].path = '%WINDIR%\*\Temp\*' } }
            @{ Name = 'folder-bad-evidence'; Pattern = 'evidence'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].evidence = 'gokje' } }
            @{ Name = 'folder-unknown-source'; Pattern = 'bronnen'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].source = @('bestaat-niet') } }
            @{ Name = 'folder-no-source'; Pattern = 'geen source'; Edit = { param($data) $data.windowsFolder.pathExceptions[0].source = @() } }
            @{ Name = 'tool-unknown-origin'; Pattern = 'origin'; Edit = { param($data) $data.toolRules.tools[0].origin = 'bestaat-niet' } }
            @{ Name = 'tool-bad-evidence'; Pattern = 'evidence'; Edit = { param($data) $data.toolRules.tools[0].evidence = 'gokje' } }
            @{ Name = 'tool-no-name-no-path'; Pattern = 'geen binaryName en geen paths'; Edit = { param($data) $data.toolRules.tools[0].PSObject.Properties.Remove('binaryName') } }
            @{ Name = 'tool-bad-path'; Pattern = 'verwacht een volledig pad'; Edit = { param($data) $data.toolRules.tools[0] | Add-Member -NotePropertyName paths -NotePropertyValue @('C:\Windows\System32\x.exe') -Force } }
            @{ Name = 'tool-wildcard-path'; Pattern = 'verwacht een volledig pad'; Edit = { param($data) $data.toolRules.tools[0] | Add-Member -NotePropertyName paths -NotePropertyValue @('%WINDIR%\System32\*.exe') -Force } }
            @{ Name = 'tool-pattern-elsewhere'; Pattern = 'verwacht een volledig pad'; Edit = { param($data) $data.toolRules.tools[0] | Add-Member -NotePropertyName paths -NotePropertyValue @('%WINDIR%\*\cmd.exe') -Force } }
            @{ Name = 'tool-pattern-two-wildcards'; Pattern = 'verwacht een volledig pad'; Edit = { param($data) $data.toolRules.tools[0] | Add-Member -NotePropertyName paths -NotePropertyValue @('%WINDIR%\WinSxS\*\*.exe') -Force } }
            @{ Name = 'platform-any-publisher'; Pattern = 'vaste publisher'; Edit = { param($data) $data.platform.exe[0].publisher = '*' } }
            @{ Name = 'platform-no-account'; Pattern = 'account everyone of system'; Edit = { param($data) $data.platform.exe[0].account = 'Users' } }
            @{ Name = 'platform-wildcard-binary'; Pattern = 'vaste binaryName'; Edit = { param($data) $data.platform.exe[0].binaryName = '*' } }
            @{ Name = 'platform-tool-binary'; Pattern = 'staat ook het hulpprogramma'; Edit = { param($data) $data.platform.exe[0].binaryName = 'CMD.EXE' } }
            @{ Name = 'platform-tool-file'; Pattern = 'hulpprogramma dat studenten niet mogen starten'; Edit = { param($data) $data.platform.exe[0].file = 'powershell.exe' } }
            @{ Name = 'platform-duplicate'; Pattern = 'twee keer'; Edit = { param($data) $data.platform.exe[1].binaryName = $data.platform.exe[0].binaryName } }
            @{ Name = 'platform-unknown-origin'; Pattern = 'origin'; Edit = { param($data) $data.platform.exe[0].origin = 'bestaat-niet' } }
            @{ Name = 'platform-bad-evidence'; Pattern = 'evidence'; Edit = { param($data) $data.platform.packagedApps[0].evidence = 'gokje' } }
            @{ Name = 'platform-wildcard-package'; Pattern = 'vaste packageName'; Edit = { param($data) $data.platform.packagedApps[0].packageName = 'Microsoft.*' } }
        )
        foreach ($case in $cases) {
            $root = New-PolicyRootCopy -Name $case.Name -Edit $case.Edit
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $root -Apps @() } -Pattern $case.Pattern -Message ('gegevens geweigerd: ' + $case.Name)
        }
        Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot (Join-Path $workspace 'bestaat-niet') -Apps @() } -Pattern 'ontbreken' -Message 'ontbrekend gegevensbestand'
    }

    Invoke-ImageTest -Name 'Dezelfde invoer geeft dezelfde XML; -AuditOnly zet alleen de modus om' -Action {
        $again = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $demoApps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32)
        Assert-Equal $xml $again 'twee keer dezelfde XML'
        $audit = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $demoApps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32) -AuditOnly
        $auditDoc = Get-AppLockerDocument -Xml $audit
        foreach ($type in 'Appx', 'Exe', 'Msi', 'Script') {
            $collection = @(Select-AppLockerNodes -Doc $auditDoc -XPath ("/AppLockerPolicy/RuleCollection[@Type='" + $type + "']"))[0]
            Assert-Equal 'AuditOnly' $collection.GetAttribute('EnforcementMode') "collectie $type in auditmodus"
        }
        Assert-Equal $xml ($audit.Replace('EnforcementMode="AuditOnly"', 'EnforcementMode="Enabled"')) 'verder is de auditversie gelijk'
    }

    Invoke-ImageTest -Name 'De vingerafdruk volgt de regels en niet de opmaak, de naam of het ID' -Action {
        $summary = Get-RiseAppLockerSummary -Xml $xml
        Assert-Equal 64 $summary.Fingerprint.Length 'SHA-256'
        $changed = Get-AppLockerDocument -Xml $xml
        foreach ($node in (Select-AppLockerNodes -Doc $changed -XPath '//*[@Id]')) {
            $node.SetAttribute('Id', 'x' + $node.GetAttribute('Id'))
            $node.SetAttribute('Name', 'andere naam')
            $node.SetAttribute('Description', '')
        }
        Assert-Equal $summary.Fingerprint (Get-RiseAppLockerFingerprint -Xml $changed.OuterXml) 'naam, beschrijving en ID tellen niet mee'
        $extra = Get-AppLockerDocument -Xml $xml
        $collection = @(Select-AppLockerNodes -Doc $extra -XPath "/AppLockerPolicy/RuleCollection[@Type='Script']")[0]
        $rule = $extra.CreateElement('FilePathRule')
        $rule.SetAttribute('Id', 'x')
        $rule.SetAttribute('Name', 'x')
        $rule.SetAttribute('UserOrGroupSid', $everyone)
        $rule.SetAttribute('Action', 'Allow')
        $conditions = $extra.CreateElement('Conditions')
        $condition = $extra.CreateElement('FilePathCondition')
        $condition.SetAttribute('Path', '*')
        [void] $conditions.AppendChild($condition)
        [void] $rule.AppendChild($conditions)
        [void] $collection.AppendChild($rule)
        Assert-True ($summary.Fingerprint -ne (Get-RiseAppLockerFingerprint -Xml $extra.OuterXml)) 'een extra regel verandert de vingerafdruk'
        $summaryByType = @{}
        foreach ($collectionSummary in $summary.Collections) { $summaryByType[$collectionSummary.Type] = $collectionSummary }
        Assert-Equal 1 $summaryByType['Script'].RuleCount 'een regel voor scripts'
        Assert-Equal 'NotConfigured' $summaryByType['Dll'].EnforcementMode 'DLL niet geconfigureerd'
        Assert-Equal 'NotConfigured' $summary.ServicesEnforcement 'services niet gehandhaafd'
    }

    $appLockerChild = Join-Path $env:WINDIR 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $appLockerChild)) { $appLockerChild = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe' }

    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): Test-AppLockerPolicy bevestigt de regels en weigert ongeldige XML' -Action {
        $xmlPath = Join-Path $workspace 'applocker-check.xml'
        $realApps = @([pscustomobject]@{ Path = (Join-Path $env:WINDIR 'System32\whoami.exe') })
        Set-Content -LiteralPath $xmlPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $realApps) -Encoding UTF8
        $scriptPath = Join-Path $workspace 'applocker-check.ps1'
        $childScript = @'
$ErrorActionPreference = 'Stop'
if (-not (Get-Module -ListAvailable -Name AppLocker)) { 'GEEN-APPLOCKER'; exit 0 }
Import-Module AppLocker
$first = $true
foreach ($path in $args[1..($args.Count - 1)]) {
    if (-not (Test-Path -LiteralPath $path)) { ($path + '|BESTAAT-NIET'); continue }
    $result = Test-AppLockerPolicy -XmlPolicy $args[0] -Path $path -User Everyone
    if ($first) { 'PARSED'; $first = $false }
    ($path + '|' + $result.PolicyDecision)
}
$bad = Join-Path (Split-Path -Parent $args[0]) 'bad.xml'
Set-Content -LiteralPath $bad -Value '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Streng" /></AppLockerPolicy>'
try {
    $null = Test-AppLockerPolicy -XmlPolicy $bad -Path $args[1] -User Everyone
    'BAD-ACCEPTED'
}
catch {
    'BAD-REJECTED'
}
'@
        Set-Content -LiteralPath $scriptPath -Value $childScript -Encoding UTF8
        $system32 = Join-Path $env:WINDIR 'System32'
        $targets = @(
            (Join-Path $system32 'cmd.exe'), (Join-Path $system32 'WindowsPowerShell\v1.0\powershell.exe'),
            (Join-Path $system32 'reg.exe'), (Join-Path $system32 'wscript.exe'), (Join-Path $system32 'OpenSSH\ssh.exe'),
            (Join-Path $system32 'whoami.exe')
        )
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $output = @(& $appLockerChild -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scriptPath $xmlPath @targets 2>&1 | ForEach-Object { $_.ToString() })
        $exitCode = $LASTEXITCODE
        $ErrorActionPreference = $previous
        Assert-Equal 0 $exitCode ('het kindproces slaagt: ' + ($output -join ' | '))
        if ($output -contains 'GEEN-APPLOCKER') {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        Assert-True ($output -contains 'PARSED') 'AppLocker leest de XML (Test-AppLockerPolicy -XmlPolicy)'
        Assert-True ($output -contains 'BAD-REJECTED') 'AppLocker weigert een beleid met een ongeldige handhavingsmodus'
        $decisions = @{}
        foreach ($line in $output) {
            if ($line -match '^(?<path>.+)\|(?<decision>[A-Za-z-]+)$') { $decisions[$matches['path']] = $matches['decision'] }
        }
        foreach ($target in $targets) {
            if ($decisions[$target] -eq 'BESTAAT-NIET') { continue }
            if ($target -like '*whoami.exe') {
                Assert-Equal 'Allowed' $decisions[$target] 'een gewoon programma uit Windows mag'
            }
            else {
                Assert-True ($decisions[$target] -in 'Denied', 'DeniedByDefault') ("$target is voor Everyone geweigerd, kreeg " + $decisions[$target])
            }
        }
        Assert-True ($decisions.Count -ge 3) 'er zijn bestanden getoetst'
    }

    # Een uitzondering op een toestemmingsregel geldt alleen voor die ene regel. Een andere toestemmingsregel voor Everyone die
    # hetzelfde programma noemt, laat het toch starten. Deze toetsen laten zien dat het beleid van RISE zo'n regel niet heeft en
    # dat de generator zo'n regel weigert.
    Invoke-ImageTest -Name 'Een uitzondering op de regel voor de map Windows wordt niet omzeild: de generator weigert een applicatie die een hulpprogramma toestaat' -Action {
        $demoPath = 'C:\Program Files\Demo\demo.exe'
        $refused = @(
            @{ Name = 'uitgever van de hulpprogramma''s met de bestandsnaam van cmd.exe'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'CMD.EXE' }; Pattern = 'cmd\.exe' }
            @{ Name = 'dezelfde bestandsnaam in kleine letters'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'powershell.exe' }; Pattern = 'powershell\.exe' }
            @{ Name = 'de tweede originele naam van pwsh'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'PWSH.DLL' }; Pattern = 'pwsh\.exe' }
            @{ Name = 'een patroon voor de uitgever'; App = @{ Path = $demoPath; Publisher = 'O=MICROSOFT*'; BinaryName = 'MSHTA.EXE' }; Pattern = 'mshta\.exe' }
            @{ Name = 'het product van ssh.exe (alle programma''s van OpenSSH)'; App = @{ Path = 'C:\Program Files\OpenSSH\ssh-agent.exe'; Publisher = $microsoft; ProductName = 'OPENSSH FOR WINDOWS' }; Pattern = 'ssh\.exe' }
            @{ Name = 'een Microsoft-applicatie met de originele bestandsnaam van msbuild (lijst van Microsoft)'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'MSBUILD.EXE' }; Pattern = 'msbuild\.exe' }
            @{ Name = 'een Microsoft-applicatie met de originele bestandsnaam van installutil (lijst van Microsoft)'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'INSTALLUTIL.EXE' }; Pattern = 'installutil\.exe' }
            @{ Name = 'een Microsoft-applicatie met de originele bestandsnaam van makecab (LOLBAS)'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = 'MAKECAB.EXE' }; Pattern = 'makecab\.exe' }
            @{ Name = 'een applicatie die scp.exe heet'; App = @{ Path = 'C:\Program Files\Demo\scp.exe' }; Pattern = 'scp\.exe is een hulpprogramma' }
            @{ Name = 'een applicatie die wsl.exe heet'; App = @{ Path = 'C:\Program Files\Demo\wsl.exe' }; Pattern = 'wsl\.exe is een hulpprogramma' }
            @{ Name = 'het pad van diantz.exe (zonder gemeten bestandsnaam)'; App = @{ Path = (Join-Path $env:WINDIR 'System32\diantz.exe') }; Pattern = 'hulpprogramma' }
            @{ Name = 'een jokerteken als bestandsnaam'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = '*' }; Pattern = 'jokerteken' }
            @{ Name = 'een jokerteken als uitgever'; App = @{ Path = $demoPath; Publisher = '*'; BinaryName = 'DEMO.EXE' }; Pattern = 'verplicht' }
            @{ Name = 'een pad met de naam van cmd.exe in Program Files'; App = @{ Path = 'C:\Program Files\Demo\cmd.exe' }; Pattern = 'hulpprogramma' }
            @{ Name = 'een pad met een macro naar cmd.exe'; App = @{ Path = '%WINDIR%\System32\cmd.exe' }; Pattern = 'hulpprogramma' }
            @{ Name = 'een pad met een jokerteken'; App = @{ Path = 'C:\Program Files\Demo\*' }; Pattern = 'jokerteken' }
            @{ Name = 'een pad in de map Temp van Windows'; App = @{ Path = (Join-Path $env:WINDIR 'Temp\demo.exe') }; Pattern = 'waarin gebruikers kunnen schrijven' }
            @{ Name = 'een pad in Tasks, met de macro %WINDIR%'; App = @{ Path = '%WINDIR%\Tasks\demo.exe' }; Pattern = 'waarin gebruikers kunnen schrijven' }
            @{ Name = 'een pad onder een submap van spool\drivers\color'; App = @{ Path = (Join-Path $env:WINDIR 'System32\spool\drivers\color\sub\demo.exe') }; Pattern = 'waarin gebruikers kunnen schrijven' }
            @{ Name = 'het pad van pcalua.exe (zonder originele bestandsnaam)'; App = @{ Path = (Join-Path $env:WINDIR 'System32\pcalua.exe') }; Pattern = 'hulpprogramma' }
        )
        foreach ($case in $refused) {
            $apps = @([pscustomobject] $case.App)
            Assert-Throws -Action { Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps } -Pattern $case.Pattern -Message ('geweigerd: ' + $case.Name)
        }
        $accepted = @(
            @{ Name = 'een Microsoft-applicatie met een eigen bestandsnaam'; App = @{ Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Publisher = $microsoft; ProductName = '*'; BinaryName = 'MSEDGE.EXE' } }
            @{ Name = 'een Microsoft-applicatie met productnaam'; App = @{ Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge_proxy.exe'; Publisher = $microsoft; ProductName = 'MICROSOFT EDGE' } }
            @{ Name = 'een andere uitgever met de bestandsnaam van cmd.exe'; App = @{ Path = 'C:\Program Files\Vendor\terminal.exe'; Publisher = 'O=VENDOR, L=PLACE, S=STATE, C=NL'; BinaryName = 'CMD.EXE' } }
        )
        foreach ($case in $accepted) {
            $result = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @([pscustomobject] $case.App))
            Assert-Equal 1 @(Get-Rules -Doc $result -Collection 'Exe' | Where-Object { $_.GetAttribute('Name') -like 'Profiel:*' }).Count ('geaccepteerd: ' + $case.Name)
        }
    }

    Invoke-ImageTest -Name 'Alleen de regel voor de map Windows heeft uitzonderingen; geen andere toestemmingsregel voor Everyone kan een verboden hulpprogramma toestaan' -Action {
        $apps = @(
            [pscustomobject]@{ Path = 'C:\Program Files\Demo\path-app.exe' }
            [pscustomobject]@{ Path = 'C:\Program Files\Demo\hash-app.exe'; Hash = ('AB' * 32) }
            [pscustomobject]@{ Path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'; Publisher = $microsoft; ProductName = '*'; BinaryName = 'MSEDGE.EXE' }
            [pscustomobject]@{ Path = 'C:\Program Files\Vendor\vendor.exe'; Publisher = 'O=VENDOR, L=PLACE, S=STATE, C=NL'; ProductName = 'VENDOR APP' }
        )
        $scanDoc = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps -ShellPath 'C:\Program Files\RISE\RiseShell.exe' -ShellHash ('CD' * 32))
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $toolFiles = @($data.toolRules.tools | ForEach-Object { ([string] $_.file).ToLowerInvariant() })
        $toolBinaries = @($data.toolRules.tools | Where-Object { $null -ne $_.PSObject.Properties['binaryName'] } | ForEach-Object { if ($_.binaryName -eq '*') { ([string] $_.file).ToUpperInvariant() } else { ([string] $_.binaryName).ToUpperInvariant() } })
        $checked = 0
        foreach ($type in 'Exe', 'Msi', 'Script', 'Appx') {
            foreach ($rule in (Get-Rules -Doc $scanDoc -Collection $type)) {
                if ($rule.GetAttribute('UserOrGroupSid') -eq $administrators) { continue }
                $name = $rule.GetAttribute('Name')
                $isWindowsRule = ($type -eq 'Exe' -and $rule.LocalName -eq 'FilePathRule' -and $rule.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*')
                if (-not $isWindowsRule) {
                    Assert-Equal 0 @($rule.SelectNodes('Exceptions/*')).Count "alleen de regel voor de map Windows heeft uitzonderingen ($name)"
                }
                if ($type -ne 'Exe' -or $isWindowsRule) { continue }
                $checked++
                Assert-Equal 'Allow' $rule.GetAttribute('Action') "een toestemmingsregel ($name)"
                switch ($rule.LocalName) {
                    'FileHashRule' { }
                    'FilePathRule' {
                        $path = $rule.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path')
                        Assert-True ($path -notmatch '[\*\?]') "een pad zonder jokerteken ($name)"
                        Assert-True ($toolFiles -notcontains ([System.IO.Path]::GetFileName($path).ToLowerInvariant())) "het pad noemt geen hulpprogramma ($name)"
                    }
                    'FilePublisherRule' {
                        $condition = $rule.SelectSingleNode('Conditions/FilePublisherCondition')
                        $binary = $condition.GetAttribute('BinaryName')
                        Assert-True ($binary -notmatch '[\*\?]') "een vaste bestandsnaam ($name)"
                        Assert-True ($condition.GetAttribute('PublisherName') -ne '*') "een vaste uitgever ($name)"
                        if ($condition.GetAttribute('PublisherName') -eq $microsoft) {
                            Assert-True ($toolBinaries -notcontains $binary.ToUpperInvariant()) "de bestandsnaam is niet die van een hulpprogramma ($name)"
                        }
                    }
                    default { throw "onbekende regel: $name" }
                }
            }
        }
        Assert-True ($checked -ge 5) 'de toestemmingsregels zijn gecontroleerd'
    }

    $studentsSid = 'S-1-5-32-545'
    $sandboxRoot = Join-Path $workspace 'sandbox'
    $sandbox = New-AppLockerSandbox -Root $sandboxRoot
    $toolPaths = Get-AppLockerToolPaths -PolicyRoot $policyRoot

    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): welk programma een student wel en niet start, voor kopieen en voor de originelen' -Action {
        $apps = @(
            [pscustomobject]@{ Path = $sandbox['app'] }
            [pscustomobject]@{ Path = $sandbox['vendor-whoami']; Publisher = $microsoft; ProductName = '*'; BinaryName = 'WHOAMI.EXE' }
        )
        $policyPath = Join-Path $workspace 'student-policy.xml'
        Set-Content -LiteralPath $policyPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps $apps) -Encoding UTF8

        $expectations = New-Object System.Collections.Generic.List[object]
        $queries = New-Object System.Collections.Generic.List[object]
        $add = {
            param($Label, $Path, $User, $Expected)
            $id = $Label + '|' + $User
            $queries.Add([pscustomobject]@{ Id = $id; Xml = $policyPath; User = $User; Path = $Path })
            $expectations.Add([pscustomobject]@{ Id = $id; Label = $Label; Path = $Path; User = $User; Expected = $Expected })
        }
        $system32 = Join-Path $env:WINDIR 'System32'
        foreach ($label in 'app', 'vendor-whoami') { if ($sandbox.ContainsKey($label)) { & $add $label $sandbox[$label] $studentsSid 'Allowed' } }
        foreach ($label in 'app-sibling-cmd', 'app-sibling-other', 'vendor-cmd', 'student-cmd', 'student-powershell', 'student-reg') {
            if ($sandbox.ContainsKey($label)) { & $add $label $sandbox[$label] $studentsSid 'Denied' }
        }
        foreach ($file in $toolPaths.Keys) { & $add ('tool ' + $file) $toolPaths[$file] $studentsSid 'Denied' }
        foreach ($file in 'whoami.exe', 'hostname.exe', 'ipconfig.exe') {
            if (Test-Path -LiteralPath (Join-Path $system32 $file)) { & $add ('windows ' + $file) (Join-Path $system32 $file) $studentsSid 'Allowed' }
        }
        foreach ($label in 'app', 'app-sibling-cmd', 'student-cmd') { if ($sandbox.ContainsKey($label)) { & $add $label $sandbox[$label] $administrators 'Allowed' } }
        foreach ($file in $toolPaths.Keys) { & $add ('tool ' + $file) $toolPaths[$file] $administrators 'Allowed' }
        # Scripts en installatiepakketten: voor studenten staat er geen toestemmingsregel, voor beheerders wel.
        $scriptRoot = Join-Path $sandboxRoot 'scripts'
        New-Item -ItemType Directory -Path $scriptRoot -Force | Out-Null
        foreach ($extension in 'ps1', 'vbs', 'js', 'cmd', 'bat', 'msi') {
            $scriptFile = Join-Path $scriptRoot ('hello.' + $extension)
            Set-Content -LiteralPath $scriptFile -Value 'rem leeg' -Encoding ASCII
            & $add ('script ' + $extension) $scriptFile $studentsSid 'Denied'
            & $add ('script ' + $extension) $scriptFile $administrators 'Allowed'
        }
        $appvScript = Join-Path $system32 'SyncAppvPublishingServer.vbs'
        & $add 'script SyncAppvPublishingServer.vbs' $appvScript $studentsSid 'Denied'
        & $add 'script SyncAppvPublishingServer.vbs' $appvScript $administrators 'Allowed'
        Assert-True ($queries.Count -ge 10) 'er zijn genoeg vragen'

        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        $toolsChecked = 0
        foreach ($item in $expectations) {
            $answer = $answers[$item.Id]
            Assert-True ($null -ne $answer) ('geen antwoord voor ' + $item.Id)
            Assert-True ($answer.Decision -ne 'FOUT') ('Test-AppLockerPolicy gaf een fout voor ' + $item.Id + ': ' + $answer.Rule)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            if ($item.Label -like 'tool *') { $toolsChecked++ }
            else { ('METING: ' + $item.Id + ' | ' + $answer.Decision + $(if ($answer.Rule) { ' | ' + $answer.Rule } else { '' })) | Out-Host }
            if ($item.Expected -eq 'Allowed') { Assert-Equal 'Allowed' $answer.Decision ($item.Id + ' mag starten') }
            else { Assert-True ($answer.Decision -in 'Denied', 'DeniedByDefault') ($item.Id + ' mag niet starten, kreeg ' + $answer.Decision) }
        }
        ('METING: ' + $toolsChecked + ' keer een hulpprogramma getoetst (' + $toolPaths.Count + ' van ' + @((Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json).toolRules.tools | ForEach-Object { $_.file } | Select-Object -Unique).Count + ' bestanden uit applocker.json staan op deze machine): voor studenten geweigerd, voor beheerders toegestaan') | Out-Host
    }

    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): een overlappende toestemmingsregel omzeilt de uitzondering voor een kopie, niet voor het origineel' -Action {
        $overlapXml = New-Object System.Xml.XmlDocument
        $overlapXml.LoadXml((Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @([pscustomobject]@{ Path = $sandbox['app'] })))
        $exeCollection = $overlapXml.SelectSingleNode("/AppLockerPolicy/RuleCollection[@Type='Exe']")
        $extra = $overlapXml.CreateElement('FilePathRule')
        $extra.SetAttribute('Id', '00000000-0000-0000-0000-000000000901')
        $extra.SetAttribute('Name', 'Overlap: map van de student')
        $extra.SetAttribute('Description', 'Alleen voor de toets.')
        $extra.SetAttribute('UserOrGroupSid', $everyone)
        $extra.SetAttribute('Action', 'Allow')
        $conditions = $overlapXml.CreateElement('Conditions')
        $condition = $overlapXml.CreateElement('FilePathCondition')
        $condition.SetAttribute('Path', (Join-Path $sandboxRoot 'student\*'))
        [void] $conditions.AppendChild($condition)
        [void] $extra.AppendChild($conditions)
        [void] $exeCollection.AppendChild($extra)
        $overlapPath = Join-Path $workspace 'overlap-policy.xml'
        $overlapXml.Save($overlapPath)
        $cleanPath = Join-Path $workspace 'clean-policy.xml'
        Set-Content -LiteralPath $cleanPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @([pscustomobject]@{ Path = $sandbox['app'] })) -Encoding UTF8

        $queries = New-Object System.Collections.Generic.List[object]
        foreach ($policy in @(@{ Name = 'clean'; Path = $cleanPath }, @{ Name = 'overlap'; Path = $overlapPath })) {
            foreach ($label in 'student-cmd', 'student-powershell', 'student-reg') {
                if ($sandbox.ContainsKey($label)) { $queries.Add([pscustomobject]@{ Id = $policy.Name + '|' + $label; Xml = $policy.Path; User = $studentsSid; Path = $sandbox[$label] }) }
            }
            foreach ($file in $toolPaths.Keys) { $queries.Add([pscustomobject]@{ Id = $policy.Name + '|tool ' + $file; Xml = $policy.Path; User = $studentsSid; Path = $toolPaths[$file] }) }
        }
        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        $toolDecisions = 0
        foreach ($query in $queries) {
            $answer = $answers[$query.Id]
            Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $query.Id)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            if ($query.Id -like '*|tool *') { $toolDecisions++ }
            else { ('METING: ' + $query.Id + ' | ' + $answer.Decision + $(if ($answer.Rule) { ' | ' + $answer.Rule } else { '' })) | Out-Host }
            $inStudentFolder = $query.Id -like '*|student-*'
            if ($query.Id -like 'overlap|*' -and $inStudentFolder) {
                Assert-Equal 'Allowed' $answer.Decision ($query.Id + ': de overlappende regel laat de kopie starten')
            }
            else {
                Assert-True ($answer.Decision -in 'Denied', 'DeniedByDefault') ($query.Id + ' blijft geweigerd, kreeg ' + $answer.Decision)
            }
        }
        ('METING: ' + $toolDecisions + ' keer een origineel hulpprogramma getoetst in de twee beleidsvarianten: steeds geweigerd') | Out-Host
    }

    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): %PROGRAMFILES%\* dekt C:\Program Files en C:\Program Files (x86), en niets in Windows (meting)' -Action {
        $pfXml = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="00000000-0000-0000-0000-000000000902" Name="Program Files" Description="Alleen voor de toets." UserOrGroupSid="S-1-1-0" Action="Allow">
      <Conditions><FilePathCondition Path="%PROGRAMFILES%\*" /></Conditions>
    </FilePathRule>
  </RuleCollection>
</AppLockerPolicy>
'@
        $pfPath = Join-Path $workspace 'programfiles-policy.xml'
        Set-Content -LiteralPath $pfPath -Value $pfXml -Encoding UTF8
        $files = New-Object System.Collections.Generic.List[object]
        # In een 32-bits proces wijst ProgramFiles naar de x86-map; ProgramW6432 is altijd de 64-bits map.
        $x64Root = $env:ProgramW6432
        if (-not $x64Root) { $x64Root = $env:ProgramFiles }
        $x64 = @(Get-ChildItem -LiteralPath $x64Root -Filter '*.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($x64.Count -eq 1) { $files.Add(@{ Label = 'x64'; Path = $x64[0].FullName; Expected = 'Allowed' }) }
        $x86Root = ${env:ProgramFiles(x86)}
        if ($x86Root -and (Test-Path -LiteralPath $x86Root)) {
            $x86 = @(Get-ChildItem -LiteralPath $x86Root -Filter '*.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($x86.Count -eq 1) { $files.Add(@{ Label = 'x86'; Path = $x86[0].FullName; Expected = 'Allowed' }) }
        }
        $files.Add(@{ Label = 'windows'; Path = (Join-Path $env:WINDIR 'System32\whoami.exe'); Expected = 'DeniedByDefault' })
        $queries = @($files | ForEach-Object { [pscustomobject]@{ Id = $_.Label; Xml = $pfPath; User = $studentsSid; Path = $_.Path } })
        $answers = Invoke-AppLockerQueries -Queries $queries -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        foreach ($file in $files) {
            $answer = $answers[$file.Label]
            Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $file.Label)
            ('METING: %PROGRAMFILES%\* en een programma in ' + $file.Label + ': ' + $answer.Decision) | Out-Host
            Assert-Equal $file.Expected $answer.Decision ('%PROGRAMFILES%\* en ' + $file.Label)
        }
    }

    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): de programma''s die de sessie van een student nodig heeft blijven toegestaan' -Action {
        $policyPath = Join-Path $workspace 'session-policy.xml'
        Set-Content -LiteralPath $policyPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()) -Encoding UTF8
        $needed = @(
            'conhost.exe', 'dllhost.exe', 'taskhostw.exe', 'RuntimeBroker.exe', 'ctfmon.exe', 'sihost.exe', 'userinit.exe', 'rdpclip.exe',
            'fontdrvhost.exe', 'WerFault.exe', 'rundll32.exe', 'svchost.exe', 'dwm.exe', 'ApplicationFrameHost.exe', 'backgroundTaskHost.exe',
            'smartscreen.exe', 'whoami.exe', 'hostname.exe'
        )
        $queries = @($needed | ForEach-Object { [pscustomobject]@{ Id = $_; Xml = $policyPath; User = $studentsSid; Path = (Join-Path (Join-Path $env:WINDIR 'System32') $_) } })
        $answers = Invoke-AppLockerQueries -Queries $queries -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        $found = 0
        foreach ($file in $needed) {
            $answer = $answers[$file]
            Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $file)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            $found++
            Assert-Equal 'Allowed' $answer.Decision ($file + ' mag voor een student starten')
        }
        ('METING: ' + $found + ' van ' + $needed.Count + ' programma''s voor de sessie staan op deze machine en zijn toegestaan') | Out-Host
        Assert-True ($found -ge 5) 'er zijn programma''s getoetst'
    }

    # Een proefmap die Windows nabootst: de macro's %WINDIR% en %SYSTEM32% in het beleid wijzen naar de proefmap. Zo laat de toets zien
    # dat een kopie van een programma dat Windows toestaat in een beschrijfbare map niet start, en in de mappen eromheen wel.
    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): met accessibility mogen studenten osk, narrator en magnify starten (de originelen in System32), utilman en sethc niet, en beheerders alles' -Action {
        $tools = [ordered]@{ osk = 'osk.exe'; narrator = 'narrator.exe'; magnifier = 'magnify.exe' }
        $system32 = Join-Path $env:WINDIR 'System32'
        $variants = [ordered]@{
            standaard = @()
            osk = @('osk')
            alles = @('osk', 'narrator', 'magnifier')
        }
        $queries = New-Object System.Collections.Generic.List[object]
        foreach ($name in $variants.Keys) {
            $policyPath = Join-Path $workspace ('accessibility-' + $name + '.xml')
            Set-Content -LiteralPath $policyPath -Value (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @() -Accessibility $variants[$name]) -Encoding UTF8
            foreach ($file in @($tools.Values) + @('utilman.exe', 'sethc.exe', 'cmd.exe')) {
                $queries.Add([pscustomobject]@{ Id = $name + '|student|' + $file; Xml = $policyPath; User = $studentsSid; Path = (Join-Path $system32 $file) })
                $queries.Add([pscustomobject]@{ Id = $name + '|beheerder|' + $file; Xml = $policyPath; User = $administrators; Path = (Join-Path $system32 $file) })
            }
        }
        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        $measured = 0
        foreach ($name in $variants.Keys) {
            foreach ($file in @($tools.Values) + @('utilman.exe', 'sethc.exe', 'cmd.exe')) {
                $student = $answers[$name + '|student|' + $file]
                $admin = $answers[$name + '|beheerder|' + $file]
                Assert-True ($null -ne $student -and $student.Decision -ne 'FOUT') ("antwoord voor $name $file")
                if ($student.Decision -eq 'BESTAAT-NIET') { continue }
                $measured++
                $id = @($tools.Keys | Where-Object { $tools[$_] -eq $file })
                $expected = 'Denied'
                if ($id.Count -eq 1 -and $variants[$name] -contains $id[0]) { $expected = 'Allowed' }
                if ($expected -eq 'Allowed') { Assert-Equal 'Allowed' $student.Decision ("$name : $file mag voor een student starten") }
                else { Assert-True ($student.Decision -in 'Denied', 'DeniedByDefault') ("$name : $file mag niet voor een student starten, kreeg " + $student.Decision) }
                Assert-Equal 'Allowed' $admin.Decision ("$name : $file mag voor beheerders")
                ('METING: ' + $name + ' ' + $file + ' voor een student: ' + $student.Decision + $(if ($student.Rule) { ' | ' + $student.Rule } else { '' })) | Out-Host
            }
        }
        Assert-True ($measured -ge 6) 'er zijn bestanden getoetst'
    }

    # Een proefmap die Windows nabootst: de macro's %WINDIR% en %SYSTEM32% in het beleid wijzen naar de proefmap. Zo laat de toets zien
    # dat een kopie van een programma dat Windows toestaat in een beschrijfbare map niet start, en in de mappen eromheen wel.
    Invoke-ImageTest -Name 'AppLocker van Windows (als aanwezig): in een proefmap die Windows nabootst start een student niets uit de beschrijfbare mappen, en wel uit de rest' -Action {
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        $source = Join-Path (Join-Path $env:WINDIR 'System32') 'whoami.exe'
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            'SKIP: whoami.exe ontbreekt' | Out-Host
            return
        }
        $winRoot = Join-Path $workspace 'win-sim'
        $items = New-Object System.Collections.Generic.List[object]
        $addCopy = {
            param($Relative, $Expected, $Control)
            $target = Join-Path $winRoot $Relative
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            Copy-Item -LiteralPath $source -Destination $target
            $items.Add([pscustomobject]@{ Label = $Relative; Path = $target; Expected = $Expected; Control = $Control })
        }
        foreach ($folder in $data.windowsFolder.pathExceptions) {
            $relative = ([string] $folder.path).Substring('%WINDIR%\'.Length).TrimEnd('*').TrimEnd('\')
            & $addCopy ($relative + '\w1.exe') 'Denied' 'Allowed'
            & $addCopy ($relative + '\diep\w2.exe') 'Denied' 'Allowed'
        }
        # Wat ernaast staat, mag wel: ook een map waarvan de naam met een uitgesloten map begint.
        foreach ($relative in 'w3.exe', 'System32\w4.exe', 'System32\spool\w5.exe', 'System32\spool\drivers\x64\w6.exe', 'SysWOW64\w7.exe', 'Microsoft.NET\Framework64\v4.0.30319\w8.exe', 'TempX\w9.exe', 'Tasks2\w10.exe') {
            & $addCopy $relative 'Allowed' 'Allowed'
        }
        # Een hulpprogramma zonder originele bestandsnaam (pcalua.exe) is op pad geweigerd, ook de kopie in een componentmap van WinSxS.
        # De tegenproef haalt alleen de mappen weg, dus die blijft geweigerd.
        foreach ($relative in 'System32\pcalua.exe', 'WinSxS\amd64_component_1\pcalua.exe', 'WinSxS\amd64_component_1\r\pcalua.exe') { & $addCopy $relative 'Denied' 'Denied' }
        foreach ($relative in 'WinSxS\amd64_component_1\other.exe', 'WinSxS\pcalua.exe') { & $addCopy $relative 'Allowed' 'Allowed' }
        $realXml = Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @()
        $realSim = ConvertTo-AppLockerSimulatedXml -Xml $realXml -WindowsRoot $winRoot
        Assert-True ($realSim -notmatch '%WINDIR%|%SYSTEM32%') 'alle macro''s zijn vervangen'
        $realPath = Join-Path $workspace 'win-sim-policy.xml'
        Set-Content -LiteralPath $realPath -Value $realSim -Encoding UTF8
        # Tegenproef: hetzelfde beleid zonder de uitzonderingen op pad laat de kopieen in de beschrijfbare mappen wel starten.
        $controlRoot = New-PolicyRootCopy -Name 'sim-no-folder-exceptions' -Edit { param($copy) $copy.windowsFolder.pathExceptions = @() }
        $controlXml = ConvertTo-AppLockerSimulatedXml -Xml (Get-RiseAppLockerXml -PolicyRoot $controlRoot -Apps @()) -WindowsRoot $winRoot
        $controlPath = Join-Path $workspace 'win-sim-control.xml'
        Set-Content -LiteralPath $controlPath -Value $controlXml -Encoding UTF8

        $queries = New-Object System.Collections.Generic.List[object]
        foreach ($item in $items) {
            $queries.Add([pscustomobject]@{ Id = 'echt|student|' + $item.Label; Xml = $realPath; User = $studentsSid; Path = $item.Path })
            $queries.Add([pscustomobject]@{ Id = 'zonder|student|' + $item.Label; Xml = $controlPath; User = $studentsSid; Path = $item.Path })
            $queries.Add([pscustomobject]@{ Id = 'echt|beheerder|' + $item.Label; Xml = $realPath; User = $administrators; Path = $item.Path })
        }
        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        $denied = 0
        foreach ($item in $items) {
            $real = $answers['echt|student|' + $item.Label]
            $control = $answers['zonder|student|' + $item.Label]
            $admin = $answers['echt|beheerder|' + $item.Label]
            foreach ($answer in $real, $control, $admin) { Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $item.Label + ': ' + $(if ($null -ne $answer) { $answer.Rule } else { 'geen' })) }
            if ($item.Expected -eq 'Denied') {
                Assert-True ($real.Decision -in 'Denied', 'DeniedByDefault') ($item.Label + ' mag niet starten voor een student, kreeg ' + $real.Decision)
                if ($item.Control -eq 'Allowed') {
                    Assert-Equal 'Allowed' $control.Decision ($item.Label + ' start wel zonder de uitzonderingen op pad (tegenproef)')
                    $denied++
                }
                else {
                    Assert-True ($control.Decision -in 'Denied', 'DeniedByDefault') ($item.Label + ' blijft ook zonder de mappen geweigerd, kreeg ' + $control.Decision)
                }
            }
            else {
                Assert-Equal 'Allowed' $real.Decision ($item.Label + ' mag wel starten voor een student')
            }
            Assert-Equal 'Allowed' $admin.Decision ($item.Label + ' mag voor beheerders')
        }
        ('METING: ' + $denied + ' kopieen in beschrijfbare mappen geweigerd (de tegenproef zonder de uitzonderingen laat ze starten), ' + ($items.Count - $denied) + ' andere kopieen getoetst') | Out-Host
        Assert-Equal (2 * @($data.windowsFolder.pathExceptions).Count) $denied 'twee kopieen per map zijn getoetst'
    }

    # Get-RiseWritableWindowsFolders leest alleen ACL's. De toets maakt mappen met een eigen ACL in de werkmap; de huidige gebruiker houdt
    # volledige toegang, zodat de werkmap weer op te ruimen is.
    Invoke-ImageTest -Name 'Get-RiseWritableWindowsFolders: vindt mappen waarin Users, Authenticated Users, Everyone of INTERACTIVE kunnen schrijven, en slaat gesloten mappen, regels met InheritOnly, verbodsregels en koppelpunten over' -Action {
        $tree = Join-Path $workspace 'acl-tree'
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $newFolder = {
            param([string] $Relative, [object[]] $Rules)
            $path = Join-Path $tree $Relative
            New-Item -ItemType Directory -Path $path -Force | Out-Null
            $acl = Get-Acl -LiteralPath $path
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($explicit in @($acl.Access | Where-Object { -not $_.IsInherited })) { [void] $acl.RemoveAccessRule($explicit) }
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
            foreach ($rule in $Rules) {
                $inherit = $(if ($rule.ContainsKey('Inherit')) { $rule.Inherit } else { 'ContainerInherit, ObjectInherit' })
                $propagation = $(if ($rule.ContainsKey('Propagation')) { $rule.Propagation } else { 'None' })
                $type = $(if ($rule.ContainsKey('Type')) { $rule.Type } else { 'Allow' })
                $sid = New-Object System.Security.Principal.SecurityIdentifier($rule.Sid)
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $rule.Rights, $inherit, $propagation, $type)))
            }
            Set-Acl -LiteralPath $path -AclObject $acl
            return $path
        }
        $users = 'S-1-5-32-545'
        $authenticated = 'S-1-5-11'
        $everyoneSid = 'S-1-1-0'
        $interactive = 'S-1-5-4'
        [void] (& $newFolder '' @())
        [void] (& $newFolder 'users-modify' @(@{ Sid = $users; Rights = 'Modify' }))
        [void] (& $newFolder 'everyone-write' @(@{ Sid = $everyoneSid; Rights = 'Write' }))
        [void] (& $newFolder 'authenticated-createfiles' @(@{ Sid = $authenticated; Rights = 'CreateFiles' }))
        [void] (& $newFolder 'interactive-createfiles' @(@{ Sid = $interactive; Rights = 'CreateFiles' }))
        [void] (& $newFolder 'append-only' @(@{ Sid = $users; Rights = 'AppendData' }))
        [void] (& $newFolder 'read-only' @(@{ Sid = $users; Rights = 'ReadAndExecute' }))
        [void] (& $newFolder 'closed' @())
        [void] (& $newFolder 'deny-wins' @(@{ Sid = $users; Rights = 'Modify' }, @{ Sid = $users; Rights = 'CreateFiles, AppendData'; Type = 'Deny' }))
        [void] (& $newFolder 'inherit-only' @(@{ Sid = $users; Rights = 'Modify'; Inherit = 'ContainerInherit'; Propagation = 'InheritOnly' }))
        [void] (New-Item -ItemType Directory -Path (Join-Path $tree 'inherit-only\kind') -Force)
        [void] (& $newFolder 'closed-parent' @())
        [void] (& $newFolder 'closed-parent\open-child' @(@{ Sid = $users; Rights = 'Modify' }))
        $junction = Join-Path $tree 'koppelpunt'
        try {
            $null = & cmd.exe /c mklink /J "$junction" (Join-Path $tree 'users-modify') 2>&1
            $result = Get-RiseWritableWindowsFolders -Root $tree
            $found = @{}
            foreach ($folder in $result.Folders) { $found[$folder.Path.Substring($tree.Length).TrimStart('\')] = $folder }
            $expected = @('users-modify', 'everyone-write', 'authenticated-createfiles', 'interactive-createfiles', 'append-only', 'inherit-only\kind', 'closed-parent\open-child')
            Assert-Equal (($expected | Sort-Object) -join ';') (($found.Keys | Sort-Object) -join ';') 'precies de beschrijfbare mappen'
            foreach ($closed in 'read-only', 'closed', 'deny-wins', 'inherit-only', 'closed-parent', 'koppelpunt') { Assert-True (-not $found.ContainsKey($closed)) "$closed is niet beschrijfbaar" }
            Assert-Equal 'Users: Modify' $found['users-modify'].Rights 'rechten van users-modify'
            Assert-Equal 'Everyone: CreateFiles+AppendData' $found['everyone-write'].Rights 'rechten van Write'
            Assert-Equal 'Authenticated Users: CreateFiles' $found['authenticated-createfiles'].Rights 'rechten van CreateFiles'
            Assert-Equal 'INTERACTIVE: CreateFiles' $found['interactive-createfiles'].Rights 'INTERACTIVE'
            Assert-Equal 'Users: AppendData' $found['append-only'].Rights 'rechten van AppendData'
            Assert-Equal $found['users-modify'].Path $found['users-modify'].Relative 'buiten Windows blijft het pad staan en krijgt geen macro'
        }
        finally {
            if (Test-Path -LiteralPath $junction) { $null = & cmd.exe /c rmdir "$junction" 2>&1 }
        }
    }
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
