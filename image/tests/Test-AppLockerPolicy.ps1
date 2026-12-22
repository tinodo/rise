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

    Invoke-ImageTest -Name 'Exe: de map Windows voor Everyone met de verboden hulpprogramma''s als uitzondering op uitgever en originele bestandsnaam' -Action {
        $rules = @(Get-Rules -Doc $doc -Collection 'Exe')
        $windows = @($rules | Where-Object { $_.LocalName -eq 'FilePathRule' -and $_.GetAttribute('UserOrGroupSid') -eq $everyone -and $_.SelectSingleNode('Conditions/FilePathCondition').GetAttribute('Path') -eq '%WINDIR%\*' })
        Assert-Equal 1 $windows.Count 'een standaardregel voor de map Windows'
        Assert-Equal 'Allow' $windows[0].GetAttribute('Action') 'de regel staat toe'
        $actual = @($windows[0].SelectNodes('Exceptions/FilePublisherCondition') | ForEach-Object {
                $_.GetAttribute('BinaryName') + '|' + $_.GetAttribute('ProductName') + '|' + $_.GetAttribute('PublisherName')
            } | Sort-Object)
        $expected = @()
        foreach ($tool in $expectedTools.Keys) {
            foreach ($binary in $expectedTools[$tool]) {
                $product = if ($tool -eq 'ssh.exe') { 'OPENSSH FOR WINDOWS' } else { '*' }
                $expected += ($binary + '|' + $product + '|' + $microsoft)
            }
        }
        Assert-Equal (($expected | Sort-Object) -join "`n") ($actual -join "`n") 'de uitzonderingen zijn precies de hulpprogramma''s uit het ontwerp'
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
        $names = @($expectedTools.Keys)
        foreach ($rule in (Get-Rules -Doc $doc -Collection 'Exe')) {
            foreach ($condition in @($rule.SelectNodes('Conditions/FilePathCondition'))) {
                $path = $condition.GetAttribute('Path').ToLowerInvariant()
                foreach ($name in $names) { Assert-True ($path -notlike ('*' + $name)) "pad-regel voor $name" }
            }
        }
        $data = Get-Content -LiteralPath (Join-Path $policyRoot 'applocker\applocker.json') -Raw | ConvertFrom-Json
        foreach ($tool in $data.toolRules.tools) {
            Assert-True ($tool.binaryName -notmatch '\\|/') "$($tool.file) heeft een pad als binaryName"
            Assert-True ($names -contains $tool.file) "$($tool.file) staat niet in de lijst uit het ontwerp"
        }
        Assert-Equal @($data.toolRules.tools).Count (@($expectedTools.Values | ForEach-Object { $_ }).Count) 'alle hulpprogramma''s zijn gedekt'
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

    Invoke-ImageTest -Name 'Packaged apps: beheerders en de apps van het profiel, de collectie is nooit leeg' -Action {
        $rules = @(Get-Rules -Doc $doc -Collection 'Appx')
        Assert-Equal 2 $rules.Count 'beheerders en een app'
        $app = @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $everyone })
        Assert-Equal 1 $app.Count 'een regel voor Everyone'
        $condition = $app[0].SelectSingleNode('Conditions/FilePublisherCondition')
        Assert-Equal 'CN=VENDOR, O=VENDOR, C=NL' $condition.GetAttribute('PublisherName') 'uitgever van de packaged app'
        Assert-Equal 'Vendor.Packaged' $condition.GetAttribute('ProductName') 'naam van het pakket'
        Assert-Equal 1 @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq $administrators }).Count 'beheerders mogen alle packaged apps'
        $empty = Get-AppLockerDocument -Xml (Get-RiseAppLockerXml -PolicyRoot $policyRoot -Apps @())
        $emptyRules = @(Get-Rules -Doc $empty -Collection 'Appx')
        Assert-Equal 1 $emptyRules.Count 'zonder packaged apps blijft de regel voor beheerders'
        Assert-Equal $administrators $emptyRules[0].GetAttribute('UserOrGroupSid') 'de regel is voor beheerders'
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
        Assert-Equal @($expectedTools.Values | ForEach-Object { $_ }).Count $denies.Count 'een verbod per hulpprogramma'
        foreach ($deny in $denies) {
            Assert-Equal $studentSid $deny.GetAttribute('UserOrGroupSid') 'het verbod is voor de studentengroep'
            Assert-Equal 'FilePublisherRule' $deny.LocalName 'het verbod staat op uitgever en originele bestandsnaam'
        }
        $windows = @($rules | Where-Object { $_.LocalName -eq 'FilePathRule' -and $_.GetAttribute('UserOrGroupSid') -eq $everyone })
        Assert-Equal 0 @($windows[0].SelectNodes('Exceptions/*')).Count 'in de vorm deny zijn er geen uitzonderingen'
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
            @{ Name = 'het product van ssh.exe (alle programma''s van OpenSSH)'; App = @{ Path = 'C:\Program Files\OpenSSH\sftp.exe'; Publisher = $microsoft; ProductName = 'OPENSSH FOR WINDOWS' }; Pattern = 'ssh\.exe' }
            @{ Name = 'een jokerteken als bestandsnaam'; App = @{ Path = $demoPath; Publisher = $microsoft; BinaryName = '*' }; Pattern = 'jokerteken' }
            @{ Name = 'een jokerteken als uitgever'; App = @{ Path = $demoPath; Publisher = '*'; BinaryName = 'DEMO.EXE' }; Pattern = 'verplicht' }
            @{ Name = 'een pad met de naam van cmd.exe in Program Files'; App = @{ Path = 'C:\Program Files\Demo\cmd.exe' }; Pattern = 'hulpprogramma' }
            @{ Name = 'een pad met een macro naar cmd.exe'; App = @{ Path = '%WINDIR%\System32\cmd.exe' }; Pattern = 'hulpprogramma' }
            @{ Name = 'een pad met een jokerteken'; App = @{ Path = 'C:\Program Files\Demo\*' }; Pattern = 'jokerteken' }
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
        $toolBinaries = @($data.toolRules.tools | ForEach-Object { if ($_.binaryName -eq '*') { ([string] $_.file).ToUpperInvariant() } else { ([string] $_.binaryName).ToUpperInvariant() } })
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
        Assert-True ($queries.Count -ge 10) 'er zijn genoeg vragen'

        $answers = Invoke-AppLockerQueries -Queries $queries.ToArray() -Workspace $workspace
        if ($null -eq $answers) {
            'SKIP: AppLocker ontbreekt' | Out-Host
            return
        }
        foreach ($item in $expectations) {
            $answer = $answers[$item.Id]
            Assert-True ($null -ne $answer) ('geen antwoord voor ' + $item.Id)
            Assert-True ($answer.Decision -ne 'FOUT') ('Test-AppLockerPolicy gaf een fout voor ' + $item.Id + ': ' + $answer.Rule)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            ('METING: ' + $item.Id + ' | ' + $answer.Decision + $(if ($answer.Rule) { ' | ' + $answer.Rule } else { '' })) | Out-Host
            if ($item.Expected -eq 'Allowed') { Assert-Equal 'Allowed' $answer.Decision ($item.Id + ' mag starten') }
            else { Assert-True ($answer.Decision -in 'Denied', 'DeniedByDefault') ($item.Id + ' mag niet starten, kreeg ' + $answer.Decision) }
        }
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
        foreach ($query in $queries) {
            $answer = $answers[$query.Id]
            Assert-True ($null -ne $answer -and $answer.Decision -ne 'FOUT') ('antwoord voor ' + $query.Id)
            if ($answer.Decision -eq 'BESTAAT-NIET') { continue }
            ('METING: ' + $query.Id + ' | ' + $answer.Decision + $(if ($answer.Rule) { ' | ' + $answer.Rule } else { '' })) | Out-Host
            $inStudentFolder = $query.Id -like '*|student-*'
            if ($query.Id -like 'overlap|*' -and $inStudentFolder) {
                Assert-Equal 'Allowed' $answer.Decision ($query.Id + ': de overlappende regel laat de kopie starten')
            }
            else {
                Assert-True ($answer.Decision -in 'Denied', 'DeniedByDefault') ($query.Id + ' blijft geweigerd, kreeg ' + $answer.Decision)
            }
        }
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
}
finally {
    Remove-TestWorkspace -Path $workspace
}

Write-TestSummary
