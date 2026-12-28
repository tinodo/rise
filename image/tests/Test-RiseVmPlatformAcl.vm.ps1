Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
Import-Module (Join-Path (Get-ImageRoot) 'policy\appcontrol\RiseAppControlPolicy.psm1') -Force -DisableNameChecking

# Tests voor Test-RisePlatformPaths: kan een student schrijven op een pad waarvoor de toegestane lijst een pad-regel heeft (WindowsAzure\GuestAgent_*, SecAgent, de handler van de Entra-extensie en drie bestanden van de oorspronkelijke Run Command-extensie)?
# Alles draait met een nagemaakt bestandssysteem en nagemaakte ACL's (de providers van de functie), dus de uitkomst hangt niet af van deze machine. De patronen zijn de echte uit
# image\policy\appcontrol\platform-signers.json, zodat de test meebeweegt met de gegevens. De echte ACL's staan in Live-PlatformPaths.vm.ps1.
$system = 'S-1-5-18'
$administrators = 'S-1-5-32-544'
$users = 'S-1-5-32-545'
$everyone = 'S-1-1-0'
$authenticated = 'S-1-5-11'
$studentSid = 'S-1-5-21-1111111111-2222222222-3333333333-1001'
$customAdminSid = 'S-1-5-21-1111111111-2222222222-3333333333-500'
$trustedInstaller = 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464'
$readExecute = 0x1200A9
$fullControl = 0x1F01FF

$agentRoot = 'C:\WindowsAzure'
$agent = 'C:\WindowsAzure\GuestAgent_2.7.1'
$agentFile = 'C:\WindowsAzure\GuestAgent_2.7.1\WaAppAgent.exe'
$nested = 'C:\WindowsAzure\GuestAgent_2.7.1\FindVolume'
$nestedFile = 'C:\WindowsAzure\GuestAgent_2.7.1\FindVolume\FindVolume.exe'
$secAgent = 'C:\WindowsAzure\SecAgent'
$secFile = 'C:\WindowsAzure\SecAgent\WaSecAgentProv.exe'
$packages = 'C:\Packages'
$plugins = 'C:\Packages\Plugins'
$aadRoot = 'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows'
$aadVersion = 'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\2.2.0.0'
$aadFile = 'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\2.2.0.0\AADLoginForWindowsHandler.exe'

$realPaths = @(Get-RiseAppControlPlatformPaths -Path (Join-Path (Get-ImageRoot) 'policy\appcontrol\platform-signers.json'))

function New-Rule {
    param([string] $Sid, [int] $Rights, [bool] $InheritOnly = $false)
    return [pscustomobject]@{ Sid = $Sid; Rights = $Rights; InheritOnly = $InheritOnly }
}

function New-Info {
    param([string] $Owner = $system, [object[]] $Rules = $null)
    if ($null -eq $Rules) { $Rules = @((New-Rule $system $fullControl), (New-Rule $administrators $fullControl), (New-Rule $users $readExecute)) }
    return [pscustomobject]@{ Exists = $true; IsDirectory = $true; ReparsePoint = $false; Owner = $Owner; Rules = $Rules }
}

# De boom van een Azure-VM, zoals de auditronde hem liet zien: WindowsAzure met een agentmap (en een submap), SecAgent, Logs (daar mogen gebruikers schrijven en geen regel dekt het),
# Packages\Plugins met de Entra-handler en de Run Command-handler (die niet op pad staat), en mappen die niets met de regels te maken hebben.
$baseTree = [ordered]@{
    'C:\' = 'dir'; 'C:\Windows' = 'dir'; 'C:\Windows\System32' = 'dir'; 'C:\Users' = 'dir'; 'C:\Program Files' = 'dir'
    'C:\WindowsAzure' = 'dir'; 'C:\WindowsAzure\Logs' = 'dir'; 'C:\WindowsAzure\Logs\agent.log' = 'file'
    'C:\WindowsAzure\GuestAgent_2.7.1' = 'dir'; 'C:\WindowsAzure\GuestAgent_2.7.1\WaAppAgent.exe' = 'file'
    'C:\WindowsAzure\GuestAgent_2.7.1\FindVolume' = 'dir'; 'C:\WindowsAzure\GuestAgent_2.7.1\FindVolume\FindVolume.exe' = 'file'
    'C:\WindowsAzure\SecAgent' = 'dir'; 'C:\WindowsAzure\SecAgent\WaSecAgentProv.exe' = 'file'; 'C:\WindowsAzure\SecAgent\notes.txt' = 'file'
    'C:\Packages' = 'dir'; 'C:\Packages\Plugins' = 'dir'
    'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows' = 'dir'
    'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\2.2.0.0' = 'dir'
    'C:\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\2.2.0.0\AADLoginForWindowsHandler.exe' = 'file'
    'C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows' = 'dir'
    'C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandHandlerWindows\2.0.23' = 'dir'
}

# De boom met ook de oorspronkelijke Run Command-extensie (V1) onder Packages\Plugins, zoals de pijplijn haar op een test-VM gebruikt (in het image staat ze niet). De indeling van haar map is NIET gemeten: de auditronde toonde alleen de
# bestandsnamen. Hier staat een bestand direct onder de versiemap, twee in een submap bin en een script in Downloads, zodat te zien is dat het jokerteken ook een submap dekt en dat een script er niet onder valt.
$v1Root = 'C:\Packages\Plugins\Microsoft.CPlat.Core.RunCommandWindows'
$v1Version = $v1Root + '\1.1.19'
$treeV1 = [ordered]@{}
foreach ($key in $baseTree.Keys) { $treeV1[$key] = $baseTree[$key] }
foreach ($key in $v1Root, $v1Version, ($v1Version + '\bin'), ($v1Version + '\Downloads'), ($v1Version + '\Downloads\0')) { $treeV1[$key] = 'dir' }
foreach ($key in ($v1Version + '\RunCommandExtension.exe'), ($v1Version + '\bin\ExtensionEventLogger.dll'), ($v1Version + '\bin\Newtonsoft.Json.dll'), ($v1Version + '\Downloads\0\script0.ps1')) { $treeV1[$key] = 'file' }

# Een nagemaakt bestandssysteem met providers. Info vervangt de rechten van een pad, Skip haalt een pad en alles eronder weg, Reparse maakt van een map een koppeling, FailListing laat het lezen van een map mislukken.
# De rechten van Logs en notes.txt geven gebruikers schrijfrechten: ze horen nooit in een uitkomst te komen (geen regel dekt ze).
function New-FakeSystem {
    param([hashtable] $Info = @{}, [string[]] $Skip = @(), [string[]] $Reparse = @(), [string[]] $FailListing = @(), [System.Collections.IDictionary] $Tree = $baseTree)
    $nodes = @{}
    foreach ($key in $Tree.Keys) { $nodes[([string] $key).ToLowerInvariant()] = [string] $Tree[$key] }
    foreach ($key in $Skip) {
        $lower = ([string] $key).ToLowerInvariant()
        foreach ($name in @($nodes.Keys)) { if ($name -eq $lower -or $name.StartsWith($lower + '\')) { $nodes.Remove($name) } }
    }
    $infos = @{}
    foreach ($key in @('C:\WindowsAzure\Logs', 'C:\WindowsAzure\Logs\agent.log', 'C:\WindowsAzure\SecAgent\notes.txt')) { $infos[$key.ToLowerInvariant()] = (New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $users 0x1301BF))) }
    foreach ($key in $Info.Keys) { $infos[([string] $key).ToLowerInvariant()] = $Info[$key] }
    $reparseSet = @($Reparse | ForEach-Object { $_.ToLowerInvariant() })
    $failSet = @($FailListing | ForEach-Object { $_.ToLowerInvariant().TrimEnd('\') })
    $securityCalls = New-Object System.Collections.Generic.List[string]
    $listingCalls = New-Object System.Collections.Generic.List[string]
    $security = {
        param($Item)
        [void] $securityCalls.Add($Item)
        $key = $Item.ToLowerInvariant()
        if (-not $nodes.ContainsKey($key)) { return [pscustomobject]@{ Exists = $false } }
        if ($infos.ContainsKey($key)) { return $infos[$key] }
        return (New-Info)
    }.GetNewClosure()
    $listing = {
        param($Item)
        [void] $listingCalls.Add($Item)
        $parent = $Item.TrimEnd('\').ToLowerInvariant()
        if ($failSet -contains $parent) { return [pscustomobject]@{ Ok = $false; Directories = @(); Files = @(); Error = 'Access is denied' } }
        $directories = @()
        $files = @()
        foreach ($name in @($nodes.Keys | Sort-Object)) {
            $up = [System.IO.Path]::GetDirectoryName($name)
            if ([string]::IsNullOrEmpty($up) -or $up.TrimEnd('\') -ne $parent) { continue }
            $actual = $name
            foreach ($candidate in $Tree.Keys) { if (([string] $candidate).ToLowerInvariant() -eq $name) { $actual = [string] $candidate } }
            if ($nodes[$name] -eq 'dir') { $directories += [pscustomobject]@{ Path = $actual; Reparse = ($reparseSet -contains $name) } }
            else { $files += $actual }
        }
        return [pscustomobject]@{ Ok = $true; Directories = $directories; Files = [string[]] $files; Error = '' }
    }.GetNewClosure()
    return [pscustomobject]@{ Security = $security; Listing = $listing; SecurityCalls = $securityCalls; ListingCalls = $listingCalls }
}

function Invoke-Check {
    param($Fs, [object[]] $Paths = $realPaths, [string] $OsDrive = 'C:', [int] $MaxFolders = 800, [string[]] $TrustedOwner = @())
    return (Test-RisePlatformPaths -Paths $Paths -OsDrive $OsDrive -SecurityProvider $Fs.Security -ListingProvider $Fs.Listing -TrustedOwner $TrustedOwner -MaxFolders $MaxFolders)
}

function Get-AllViolations {
    param($Result)
    foreach ($entry in @($Result.Entries)) { foreach ($violation in @($entry.Violations)) { $violation } }
}

Invoke-ImageTest -Name 'Platformpaden: de SID''s die App Control als beheerder kent, volgen Learn (13, zonder Users, Authenticated Users, Everyone en TrustedInstaller)' -Action {
    $list = @(Get-RiseWdacAdminSids)
    Assert-Equal 13 $list.Count 'dertien SID''s'
    foreach ($sid in 'S-1-3-0', 'S-1-5-18', 'S-1-5-19', 'S-1-5-20', 'S-1-5-32-544', 'S-1-5-32-549', 'S-1-5-32-550', 'S-1-5-32-551', 'S-1-5-32-577', 'S-1-5-32-559', 'S-1-5-32-568') {
        Assert-True ($list -contains $sid) "$sid staat in de lijst"
    }
    Assert-Equal 2 @($list | Where-Object { $_ -like 'S-1-15-2-*' }).Count 'twee SID''s van pakketten (app containers)'
    foreach ($sid in $users, $authenticated, $everyone, $trustedInstaller, 'S-1-5-4', 'S-1-5-14', 'S-1-5-32-555') { Assert-True ($list -notcontains $sid) "$sid hoort niet in de lijst" }
}

Invoke-ImageTest -Name 'Platformpaden: het patroon wordt een volledige en een voorvoegsel-expressie; een jokerteken is ook een backslash en hoofdletters tellen niet' -Action {
    $cases = @(
        # patroon, pad, volledig, voorvoegsel (is dit pad het begin van een pad dat de regel dekt)
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\WindowsAzure\GuestAgent_2.7.1\WaAppAgent.exe', $true, $true),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\WindowsAzure\GuestAgent_2.7.1\FindVolume\FindVolume.exe', $true, $true),
        @('C:\WindowsAzure\GuestAgent_*\*', 'c:\windowsazure\guestagent_9\x.exe', $true, $true),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\WindowsAzure\Logs\agent.log', $false, $false),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\WindowsAzure\GuestAgent\x.exe', $false, $false),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\WindowsAzure\', $false, $true),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\', $false, $true),
        @('C:\WindowsAzure\GuestAgent_*\*', 'C:\Windows\', $false, $false),
        @('C:\WindowsAzure\SecAgent\WaSecAgentProv.exe', 'C:\WindowsAzure\SecAgent\WaSecAgentProv.exe', $true, $true),
        @('C:\WindowsAzure\SecAgent\WaSecAgentProv.exe', 'C:\WindowsAzure\SecAgent\other.exe', $false, $false),
        @('C:\WindowsAzure\SecAgent\WaSecAgentProv.exe', 'C:\WindowsAzure\SecAgent\', $false, $true),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\A.B\2.2.0.0\H.exe', $true, $true),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\A.B\2.2.0.0\sub\H.exe', $true, $true),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\A.B\H.exe', $false, $false),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\A.B\2.2.0.0\Other.exe', $false, $false),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\A.B\', $false, $true),
        @('C:\P\Plugins\A.B\*\H.exe', 'C:\P\Plugins\AxB\2.2.0.0\H.exe', $false, $false),
        @('C:\X\7z????-x64.exe', 'C:\X\7zabcd-x64.exe', $true, $true),
        @('C:\X\7z????-x64.exe', 'C:\X\7zabc-x64.exe', $false, $false)
    )
    foreach ($case in $cases) {
        $regex = ConvertTo-RiseWdacPathRegex -Pattern $case[0]
        $isFull = $regex.Full.IsMatch([string] $case[1])
        $isPrefix = $regex.Prefix.IsMatch([string] $case[1])
        Assert-Equal ([bool] $case[2]) $isFull ('volledig: ' + $case[0] + ' tegen ' + $case[1])
        # Een volledige overeenkomst is geen map met een backslash erachter; het voorvoegsel is alleen bedoeld voor mappen (met backslash).
        if ($case[1].EndsWith('\')) { Assert-Equal ([bool] $case[3]) $isPrefix ('voorvoegsel: ' + $case[0] + ' tegen ' + $case[1]) }
    }
}

Invoke-ImageTest -Name 'Platformpaden: een schone boom: elk bestand dat een regel dekt en elke map erboven wordt gecontroleerd, de wortel en alles wat geen regel raakt nooit (ook niet als gebruikers daar schrijven)' -Action {
    Assert-Equal 6 $realPaths.Count 'de echte gegevens hebben zes pad-regels'
    $fs = New-FakeSystem
    $result = Invoke-Check -Fs $fs
    Assert-True $result.Ok ('een schone boom: ' + ((Get-AllViolations $result) -join '; '))
    Assert-True $result.Complete 'volledig'
    Assert-Equal 6 @($result.Entries).Count 'een uitkomst per regel'
    $byId = @{}
    foreach ($entry in $result.Entries) { $byId[$entry.Pattern] = $entry }
    $guest = $byId['%OSDRIVE%\WindowsAzure\GuestAgent_*\*']
    Assert-Equal 3 $guest.Folders 'GuestAgent_*: WindowsAzure, de agentmap en de submap'
    Assert-Equal 2 $guest.Files 'GuestAgent_*: WaAppAgent.exe en FindVolume.exe'
    $sec = $byId['%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe']
    Assert-Equal 2 $sec.Folders 'SecAgent: WindowsAzure en SecAgent'
    Assert-Equal 1 $sec.Files 'SecAgent: alleen WaSecAgentProv.exe, niet notes.txt (daar mogen gebruikers schrijven, maar de regel dekt het niet)'
    $aad = $byId['%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe']
    Assert-Equal 4 $aad.Folders 'AADLoginForWindows: Packages, Plugins, de handlermap en de versiemap'
    Assert-Equal 1 $aad.Files 'AADLoginForWindows: de handler'
    $checked = @($fs.SecurityCalls | ForEach-Object { $_.ToLowerInvariant() })
    foreach ($never in 'c:\', 'c:\windows', 'c:\windows\system32', 'c:\users', 'c:\windowsazure\logs', 'c:\windowsazure\logs\agent.log', 'c:\windowsazure\secagent\notes.txt', 'c:\packages\plugins\microsoft.cplat.core.runcommandhandlerwindows') {
        Assert-True ($checked -notcontains $never) "$never wordt niet gecontroleerd"
    }
    $listed = @($fs.ListingCalls | ForEach-Object { $_.ToLowerInvariant().TrimEnd('\') })
    foreach ($never in 'c:\windows', 'c:\windows\system32', 'c:\users', 'c:\program files', 'c:\windowsazure\logs', 'c:\packages\plugins\microsoft.cplat.core.runcommandhandlerwindows') {
        Assert-True ($listed -notcontains $never) "$never wordt niet eens gelezen"
    }
    Assert-True ($listed -contains 'c:') 'de wortel wordt wel gelezen (om de mappen te vinden), maar niet gecontroleerd'
}

Invoke-ImageTest -Name 'Platformpaden: de oorspronkelijke Run Command-extensie (drie bestanden op naam, een jokerteken voor de versiemap): een bestand in een submap wordt gedekt, een script in Downloads en de managed handler niet, en zonder de map is er alleen een waarschuwing' -Action {
    $v1Patterns = @($realPaths | Where-Object { $_.Id -eq 'azure-run-command-v1' })
    Assert-Equal 3 $v1Patterns.Count 'drie pad-regels voor de oorspronkelijke Run Command-extensie'
    # Zonder de map (zoals in het image): alleen de mappen erboven en een waarschuwing no-file; geen probleem en een volledige controle.
    $absent = Invoke-Check -Fs (New-FakeSystem) -Paths $v1Patterns
    Assert-True ($absent.Ok -and $absent.Complete) 'zonder de map: geen probleem en volledig'
    foreach ($entry in $absent.Entries) {
        Assert-True ($entry.Folders -eq 2 -and $entry.Files -eq 0 -and @($entry.Warnings | Where-Object { $_ -like 'no-file:*' }).Count -eq 1) "$($entry.Pattern): alleen Packages en Plugins gecontroleerd en de waarschuwing no-file"
    }
    # Met de map: elk patroon vindt zijn eigen bestand, ook in de submap bin (een jokerteken is ook een backslash).
    $fs = New-FakeSystem -Tree $treeV1
    $clean = Invoke-Check -Fs $fs -Paths $v1Patterns
    Assert-True ($clean.Ok -and $clean.Complete) ('een schone boom met de extensie: ' + ((Get-AllViolations $clean) -join '; '))
    $byName = @{}
    foreach ($entry in $clean.Entries) { $byName[($entry.Pattern -split '\\')[-1]] = $entry }
    Assert-Equal 'ExtensionEventLogger.dll,Newtonsoft.Json.dll,RunCommandExtension.exe' (@($byName.Keys | Sort-Object) -join ',') 'een uitkomst per bestandsnaam'
    Assert-Equal 1 $byName['RunCommandExtension.exe'].Files 'RunCommandExtension.exe direct onder de versiemap'
    Assert-Equal 1 $byName['ExtensionEventLogger.dll'].Files 'ExtensionEventLogger.dll in de submap bin'
    Assert-Equal 1 $byName['Newtonsoft.Json.dll'].Files 'Newtonsoft.Json.dll in de submap bin'
    foreach ($name in $byName.Keys) { Assert-Equal 7 $byName[$name].Folders "$name`: Packages, Plugins, de extensiemap, de versiemap, bin, Downloads en Downloads\0 (het jokerteken kan overal onder de versiemap een bestand dekken)" }
    $checked = @($fs.SecurityCalls | ForEach-Object { $_.ToLowerInvariant() })
    Assert-True ($checked -notcontains ($v1Version + '\downloads\0\script0.ps1').ToLowerInvariant()) 'een script in Downloads valt niet onder een regel op bestandsnaam: zijn rechten worden niet gecontroleerd'
    Assert-Equal 0 @($checked | Where-Object { $_ -like '*runcommandhandlerwindows*' }).Count 'de managed handler (een andere map) wordt niet gecontroleerd'
    # Een schrijfrecht voor Users op bin geldt voor elk van de drie patronen (het jokerteken kan daar een bestand dekken); op het bestand zelf alleen voor de regel die dat bestand dekt.
    $writable = New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $users 0x1301BF))
    $dirtyFolder = Invoke-Check -Fs (New-FakeSystem -Tree $treeV1 -Info @{ ($v1Version + '\bin') = $writable }) -Paths $v1Patterns
    Assert-True (-not $dirtyFolder.Ok) 'Users met Modify op bin is een fout'
    Assert-Equal 3 @(Get-AllViolations $dirtyFolder | Where-Object { $_ -eq ('writable:Users:' + $v1Version + '\bin') }).Count 'bij elk van de drie patronen'
    $dirtyFile = Invoke-Check -Fs (New-FakeSystem -Tree $treeV1 -Info @{ ($v1Version + '\RunCommandExtension.exe') = $writable }) -Paths $v1Patterns
    Assert-Equal ('writable:Users:' + $v1Version + '\RunCommandExtension.exe') (@(Get-AllViolations $dirtyFile) -join '; ') 'een schrijfrecht op het bestand zelf: een fout, alleen bij de regel die het dekt'
}

Invoke-ImageTest -Name 'Platformpaden: elk recht dat schrijven, wijzigen, verwijderen of eigenaar worden toelaat, voor elke niet-beheerder (Users, Authenticated Users, Everyone, Interactive, een eigen SID, TrustedInstaller), op een bestand dat de regel dekt, is een fout' -Action {
    $principals = @(@($users, 'Users'), @($authenticated, 'Authenticated Users'), @($everyone, 'Everyone'), @('S-1-5-4', 'Interactive'), @($studentSid, $studentSid), @($customAdminSid, $customAdminSid), @($trustedInstaller, $trustedInstaller))
    $rights = @(@(0x2, 'bestand maken of schrijven'), @(0x4, 'map maken'), @(0x10, 'uitgebreide kenmerken schrijven'), @(0x40, 'bestanden in een map verwijderen'), @(0x100, 'kenmerken schrijven'), @(0x10000, 'verwijderen'), @(0x40000, 'rechten wijzigen'), @(0x80000, 'eigenaar worden'), @(0x1301BF, 'Modify'), @(0x10000000, 'GenericAll'), @(0x40000000, 'GenericWrite'))
    foreach ($principal in $principals) {
        foreach ($right in $rights) {
            $info = New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $principal[0] $readExecute), (New-Rule $principal[0] $right[0]))
            $violations = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $agentFile = $info })))
            Assert-True ($violations -contains ('writable:' + $principal[1] + ':' + $agentFile)) ($principal[1] + ' met "' + $right[1] + '" op ' + $agentFile + ' geeft writable (kreeg ' + ($violations -join '; ') + ')')
        }
    }
}

Invoke-ImageTest -Name 'Platformpaden: een schrijfrecht voor een niet-beheerder op elk pad van de keten is een fout: het bestand, een map in de agentmap, de agentmap, WindowsAzure, SecAgent, Packages, Plugins, de handlermap en zijn versiemap' -Action {
    $targets = @($agentFile, $agent, $nested, $nestedFile, $agentRoot, $secFile, $secAgent, $packages, $plugins, $aadRoot, $aadVersion, $aadFile)
    $principals = @(@($users, 'Users'), @($authenticated, 'Authenticated Users'), @($everyone, 'Everyone'), @($studentSid, $studentSid))
    $rights = @(0x2, 0x4, 0x40, 0x10000, 0x40000, 0x80000, 0x1301BF)
    $index = 0
    foreach ($target in $targets) {
        $principal = $principals[$index % $principals.Count]
        $right = $rights[$index % $rights.Count]
        $index++
        $info = New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $principal[0] $readExecute), (New-Rule $principal[0] $right))
        $violations = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $target = $info })))
        Assert-True ($violations -contains ('writable:' + $principal[1] + ':' + $target)) ($principal[1] + ' met 0x' + ('{0:X}' -f $right) + ' op ' + $target + ' geeft writable (kreeg ' + ($violations -join '; ') + ')')
    }
}

Invoke-ImageTest -Name 'Platformpaden: beheerders (de 13 SID''s van App Control) met volledige rechten, en gebruikers met alleen lees- en uitvoerrechten, zijn geen fout' -Action {
    $targets = @($agentFile, $agent, $nested, $agentRoot, $secFile, $secAgent, $plugins, $aadRoot, $aadFile)
    foreach ($target in $targets) {
        $rules = @((New-Rule $users $readExecute), (New-Rule $authenticated $readExecute), (New-Rule $everyone 0x120089))
        foreach ($sid in (Get-RiseWdacAdminSids)) { $rules += (New-Rule $sid $fullControl) }
        $violations = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $target = (New-Info -Rules $rules) })))
        Assert-Equal 0 $violations.Count ('geen fout op ' + $target + ': ' + ($violations -join '; '))
    }
}

Invoke-ImageTest -Name 'Platformpaden: een recht dat alleen voor wat eronder komt geldt (InheritOnly) telt als inherit-writable, want een nieuwe map die de agent bij een update maakt erft het; alleen-lezen InheritOnly niet' -Action {
    $inherit = New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $users 0x1301BF $true))
    $violations = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $agentRoot = $inherit })))
    Assert-True ($violations -contains ('inherit-writable:Users:' + $agentRoot)) "inherit-writable op WindowsAzure: $($violations -join '; ')"
    Assert-True (@($violations | Where-Object { $_ -like 'writable:*' }).Count -eq 0) 'het is geen gewoon schrijfrecht op de map zelf'
    $readOnly = New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $users $readExecute $true), (New-Rule 'S-1-3-0' $fullControl $true))
    Assert-Equal 0 @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $agentRoot = $readOnly }))).Count 'alleen-lezen voor onderliggende mappen en CREATOR OWNER (een beheerder-SID) zijn geen fout'
}

Invoke-ImageTest -Name 'Platformpaden: een eigenaar die geen SYSTEM, Administrators, TrustedInstaller of beheerder-SID is, mag de rechten wijzigen en is een fout' -Action {
    $violations = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $secAgent = (New-Info -Owner $studentSid) })))
    Assert-True ($violations -contains ('owner:' + $studentSid + ':' + $secAgent)) "de eigenaar van SecAgent: $($violations -join '; ')"
    foreach ($owner in $administrators, $system, $trustedInstaller, 'S-1-5-19') {
        Assert-Equal 0 @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $secAgent = (New-Info -Owner $owner) }))).Count "eigenaar $owner is goed"
    }
    $custom = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $secAgent = (New-Info -Owner $customAdminSid) })))
    Assert-True ($custom -contains ('owner:' + $customAdminSid + ':' + $secAgent)) 'een eigen beheerder is niet de eigenaar die App Control als beheerder kent'
    $allowed = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Info @{ $secAgent = (New-Info -Owner $customAdminSid) }) -TrustedOwner @($customAdminSid)))
    Assert-Equal 0 $allowed.Count 'met -TrustedOwner is hij toegestaan (alleen voor tests)'
}

Invoke-ImageTest -Name 'Platformpaden: ontbreekt de map van een regel, dan is dat een waarschuwing en blijven de mappen erboven gecontroleerd (daar kan een student de map zelf maken)' -Action {
    $fs = New-FakeSystem -Skip @($aadRoot)
    $result = Invoke-Check -Fs $fs
    Assert-True $result.Ok 'niets mis, alleen een ontbrekende map'
    $aad = @($result.Entries | Where-Object { $_.Pattern -like '*AADLoginForWindows*' })[0]
    Assert-Equal 2 $aad.Folders 'alleen Packages en Plugins bestaan'
    Assert-Equal 0 $aad.Files 'geen handler'
    Assert-True (@($aad.Warnings) -contains ('no-file:' + $aadFile.Replace('\2.2.0.0\', '\*\'))) "de waarschuwing no-file: $(@($aad.Warnings) -join '; ')"
    $open = @(Get-AllViolations (Invoke-Check -Fs (New-FakeSystem -Skip @($aadRoot) -Info @{ $plugins = (New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $authenticated 0x4))) })))
    Assert-True ($open -contains ('writable:Authenticated Users:' + $plugins)) "Authenticated Users kan een map maken in Plugins: $($open -join '; ')"
    $none = Invoke-Check -Fs (New-FakeSystem -Tree ([ordered]@{ 'C:\' = 'dir'; 'C:\Windows' = 'dir' }))
    Assert-True $none.Ok 'zonder WindowsAzure en Packages is er niets te controleren'
    Assert-Equal 0 @($none.Entries | Where-Object { $_.Folders -ne 0 -or $_.Files -ne 0 }).Count 'niets gecontroleerd'
    Assert-Equal $realPaths.Count @($none.Entries | Where-Object { @($_.Warnings).Count -eq 1 }).Count 'elke regel heeft de waarschuwing no-file'
}

Invoke-ImageTest -Name 'Platformpaden: een koppeling in de keten wordt niet gevolgd en is een waarschuwing; een koppeling die geen regel raakt is niets' -Action {
    $result = Invoke-Check -Fs (New-FakeSystem -Reparse @($nested, 'C:\WindowsAzure\Logs'))
    Assert-True $result.Ok 'een koppeling is een waarschuwing, geen fout'
    $guest = @($result.Entries | Where-Object { $_.Pattern -like '*GuestAgent_*' })[0]
    Assert-Equal 1 $guest.Reparse 'een koppeling geteld'
    Assert-Equal 1 $guest.Files 'FindVolume.exe onder de koppeling is niet gelezen'
    Assert-True (@($guest.Warnings) -contains ('reparse:' + $nested)) "de waarschuwing reparse: $(@($guest.Warnings) -join '; ')"
    Assert-Equal 0 @($result.Entries | Where-Object { @($_.Warnings) -like 'reparse:C:\WindowsAzure\Logs*' }).Count 'Logs raakt geen regel: geen waarschuwing'
}

Invoke-ImageTest -Name 'Platformpaden: een map die niet te lezen is, of meer mappen dan het maximum, maakt het resultaat onvolledig (Ok is dan onwaar)' -Action {
    $result = Invoke-Check -Fs (New-FakeSystem -FailListing @($agent))
    Assert-True (-not $result.Complete -and -not $result.Ok) 'een map die niet te lezen is'
    $guest = @($result.Entries | Where-Object { $_.Pattern -like '*GuestAgent_*' })[0]
    Assert-True (-not $guest.Complete -and (@($guest.Warnings) -contains ('listing-failed:' + $agent))) "listing-failed: $(@($guest.Warnings) -join '; ')"
    $clipped = Invoke-Check -Fs (New-FakeSystem) -MaxFolders 3
    Assert-True (-not $clipped.Complete -and -not $clipped.Ok) 'te veel mappen'
    Assert-True (@($clipped.Entries | ForEach-Object { $_.Warnings } | Where-Object { $_ -like 'clipped:*' }).Count -ge 1) 'de waarschuwing clipped'
    $inner = New-FakeSystem
    $innerSecurity = $inner.Security
    $throwing = { param($Item) if ($Item -like '*\SecAgent') { throw 'Access is denied' }; & $innerSecurity $Item }.GetNewClosure()
    $denied = Test-RisePlatformPaths -Paths $realPaths -OsDrive 'C:' -SecurityProvider $throwing -ListingProvider $inner.Listing
    $deniedSec = @($denied.Entries | Where-Object { $_.Pattern -like '*SecAgent*' })[0]
    Assert-True (-not $denied.Complete -and -not $denied.Ok -and -not $deniedSec.Complete -and (@($deniedSec.Warnings) -contains ('acl-unreadable:' + $secAgent))) "een map waarvan de rechten niet te lezen zijn, is onvolledig (fail-closed): $(@($deniedSec.Warnings) -join '; ')"
    Assert-Equal 0 @($deniedSec.Violations).Count 'het is een waarschuwing en geen schrijfrecht'
    $unrooted = Test-RisePlatformPaths -Paths @([pscustomobject]@{ Id = 'x'; Pattern = 'WindowsAzure\GuestAgent_*\*' }) -SecurityProvider (New-FakeSystem).Security -ListingProvider (New-FakeSystem).Listing
    Assert-True (-not $unrooted.Ok -and (@(Get-AllViolations $unrooted) -contains 'pattern-not-rooted:WindowsAzure\GuestAgent_*\*')) 'een patroon zonder schijf wordt geweigerd'
}

Invoke-ImageTest -Name 'Platformpaden: %OSDRIVE% wordt de systeemschijf (ook een andere letter) en een gegeven als hashtable of object werkt' -Action {
    $tree = [ordered]@{ 'D:\' = 'dir'; 'D:\WindowsAzure' = 'dir'; 'D:\WindowsAzure\GuestAgent_1' = 'dir'; 'D:\WindowsAzure\GuestAgent_1\a.exe' = 'file' }
    $fs = New-FakeSystem -Tree $tree -Info @{ 'D:\WindowsAzure\GuestAgent_1\a.exe' = (New-Info -Rules @((New-Rule $system $fullControl), (New-Rule $users 0x2))) }
    $result = Test-RisePlatformPaths -Paths @(@{ Id = 'agent'; Pattern = '%OSDRIVE%\WindowsAzure\GuestAgent_*\*' }) -OsDrive 'D:\' -SecurityProvider $fs.Security -ListingProvider $fs.Listing
    Assert-True (-not $result.Ok) 'een schrijfrecht op D:'
    Assert-True (@(Get-AllViolations $result) -contains 'writable:Users:D:\WindowsAzure\GuestAgent_1\a.exe') "de fout op D: $(@(Get-AllViolations $result) -join '; ')"
    Assert-Equal 'agent' @($result.Entries)[0].Id 'het id van de hashtable'
}

Write-TestSummary
