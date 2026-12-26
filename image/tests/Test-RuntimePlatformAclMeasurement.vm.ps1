Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')

# Run-PlatformAclMeasurement.ps1: de METING van de schrijfrechten op de platformpaden van de toegestane lijst, zoals de VM het script draait (Windows PowerShell 5.1, FullLanguage), met nepbronnen
# ($RisePlatformAclProviders) en een nepklok. Een scenario gebruikt een nagemaakte controle en nagemaakte agentmappen; het laatste scenario laat de echte functie Test-RisePlatformPaths van RiseVm.psm1
# draaien op een nagemaakt bestandssysteem, zodat het contract tussen script en functie (de velden Entries, Violations, Warnings en Complete) getest is. Er wordt niets van deze machine gelezen of veranderd.
# Wat hier NIET gemeten is: de echte ACL's van een Azure-VM, en wat een agent-update met de rechten van een nieuwe map GuestAgent_<versie> doet: dat kan alleen op een VM (het doel van het script).

$script:MeasureScript = Join-Path (Get-ImageRoot) 'build\runcommand\Run-PlatformAclMeasurement.ps1'
$defaultPatterns = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*', '%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe', '%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe')

function Get-TextSha256 {
    param([string] $Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($Text))).Replace('-', '').ToLowerInvariant()) }
    finally { $sha.Dispose() }
}

function New-Agent {
    param([string] $Name, [string] $Sddl = 'aaaaaaaaaaaa', [string] $Owner = 'S-1-5-18', [int] $Explicit = 2, [int] $Inherited = 1, [string] $Created = '2026-12-20T08:00:00Z')
    return @{ Name = $Name; Created = ([datetime] $Created).ToUniversalTime(); Owner = $Owner; Explicit = $Explicit; Inherited = $Inherited; Sddl = $Sddl }
}

# Draait het script met nepbronnen en het resultaatbestand in $Work. $World zet Violations, Warnings, Complete en Agents; $Override vervangt een bron; $Patterns de patronen.
function Invoke-Measurement {
    param([string] $Work, [hashtable] $World = @{}, [hashtable] $Override = @{}, [string[]] $Patterns = $defaultPatterns, [switch] $NoPatterns)
    $Record = @{ Violations = @(); Warnings = @(); Complete = $true; FailLoad = $false; FailCheck = $false; FailAgents = $false; Agents = @((New-Agent 'GuestAgent_2.7.1_2026-12-01' 'aaaaaaaaaaaa'), (New-Agent 'GuestAgent_2.7.2_2026-12-20' 'aaaaaaaaaaaa')); Calls = @(); Clock = [datetime] '2026-12-26T10:00:00Z'; Language = 'FullLanguage'; ModuleExists = $true; Loaded = $true; Drive = 'C:' }
    foreach ($key in $World.Keys) { $Record[$key] = $World[$key] }
    $resultFile = Join-Path $Work 'pipeline-platform-acl.txt'
    if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force }
    $RisePlatformAclResult = $resultFile
    $RisePlatformAclModule = Join-Path $Work 'RiseVm.psm1'
    if (-not $NoPatterns) { $RisePlatformPatterns = $Patterns }
    $RisePlatformAclProviders = @{
        Now = { $Record.Clock = ([datetime] $Record.Clock).AddSeconds(3); $Record.Clock }
        OsDrive = { [string] $Record.Drive }
        LanguageMode = { [string] $Record.Language }
        ModuleExists = { param($Path) $Record.Calls = $Record.Calls + 'ModuleExists'; [bool] $Record.ModuleExists }
        LoadModule = { param($Path) $Record.Calls = $Record.Calls + 'LoadModule'; if ($Record.FailLoad) { throw 'Import-Module mislukte' }; [bool] $Record.Loaded }
        Check = {
            param($Paths)
            $Record.Calls = $Record.Calls + 'Check'
            if ($Record.FailCheck) { throw 'de controle gooide' }
            $entries = @()
            $first = $true
            foreach ($path in @($Paths)) {
                $violations = @()
                if ($first) { $violations = @($Record.Violations) }
                $entries += [pscustomobject]@{ Id = [string] $path.Id; Pattern = [string] $path.Pattern; Folders = 3; Files = 2; Reparse = 0; Complete = [bool] $Record.Complete; Violations = [string[]] $violations; Warnings = [string[]] @($Record.Warnings) }
                $first = $false
            }
            [pscustomobject]@{ Ok = $true; Complete = [bool] $Record.Complete; Entries = $entries }
        }
        AgentFolders = { param($Drive) $Record.Calls = $Record.Calls + ('AgentFolders ' + $Drive); if ($Record.FailAgents) { throw 'GetAccessControl mislukte' }; @($Record.Agents) }
    }
    foreach ($key in $Override.Keys) { $RisePlatformAclProviders[$key] = $Override[$key] }
    $output = @(& $script:MeasureScript)
    $last = [string] $output[$output.Count - 1]
    $header = $null
    if ($last -match '^RISE-PLATFORMACL (\{.*\})$') { $header = $Matches[1] | ConvertFrom-Json }
    $resultText = $null
    if (Test-Path -LiteralPath $resultFile) { $resultText = [IO.File]::ReadAllText($resultFile) }
    return [pscustomobject]@{
        Output = $output; Text = ($output -join "`n"); Last = $last; Header = $header; Record = $Record
        ResultText = $resultText; ResultLines = $(if ($null -ne $resultText) { @($resultText -split '~NL~') } else { @() })
    }
}

$work = New-TestWorkspace
try {
    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1: alleen ASCII, LF, begint met een toelichting, verandert niets aan de machine (geen rechten, beleid, firewall, dienst of account) en schrijft alleen het resultaat' -Action {
        $name = Split-Path -Leaf $script:MeasureScript
        $bytes = [IO.File]::ReadAllBytes($script:MeasureScript)
        Assert-Equal 0 @($bytes | Where-Object { $_ -gt 127 }).Count "$name bevat alleen ASCII"
        Assert-Equal 0 @($bytes | Where-Object { $_ -eq 13 }).Count "$name heeft LF als regeleinde"
        Assert-Equal 0 @(Get-Content -LiteralPath $script:MeasureScript | Where-Object { $_ -match '^[@-]' }).Count "$name heeft geen regel die met @ of - begint (az --scripts @bestand)"
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:MeasureScript, [ref] $tokens, [ref] $errors)
        Assert-Equal 0 $errors.Count "$name parst zonder fouten ($(@($errors | ForEach-Object { $_.Message }) -join '; '))"
        Assert-True ((@(Get-Content -LiteralPath $script:MeasureScript | Select-Object -First 3) -join ' ') -match '^# ') "$name begint met een toelichting"
        $source = (@(Get-Content -LiteralPath $script:MeasureScript | Where-Object { $_ -notmatch '^\s*#' }) -join "`n")
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Sort-Object -Unique)
        $forbidden = @('Invoke-Expression', 'iex', 'Start-Process', 'Invoke-WebRequest', 'Invoke-RestMethod', 'Add-Type', 'Add-Content', 'Out-File', 'Set-Acl', 'icacls', 'icacls.exe', 'takeown', 'takeown.exe', 'cacls.exe', 'Set-AppLockerPolicy', 'Set-Service', 'Stop-Service', 'Start-Service', 'Restart-Service', 'Restart-Computer', 'Set-ItemProperty', 'New-ItemProperty', 'Remove-ItemProperty', 'New-LocalUser', 'Remove-LocalUser', 'Add-LocalGroupMember', 'Register-ScheduledTask', 'Unregister-ScheduledTask', 'Set-ExecutionPolicy', 'New-NetFirewallRule', 'Set-NetFirewallRule', 'sc.exe', 'CiTool.exe', 'wevtutil.exe', 'reg.exe')
        Assert-Equal 0 @($commands | Where-Object { $forbidden -contains $_ }).Count "$name verandert niets en start niets: $(@($commands | Where-Object { $forbidden -contains $_ }) -join ', ')"
        Assert-Equal 1 ([regex]::Matches($source, 'Set-Content').Count) "$name schrijft een bestand: het resultaat"
        Assert-Equal 1 ([regex]::Matches($source, 'Remove-Item').Count) "$name verwijdert alleen het vorige resultaat"
        Assert-Equal 1 ([regex]::Matches($source, 'New-Item').Count) "$name maakt hoogstens de map van het resultaat"
        Assert-True ($source -match "\`$resultFile = 'C:\\RISE\\state\\pipeline-platform-acl\.txt'") "$name schrijft naar het bestand van de pipeline in C:\RISE\state"
        Assert-True ($source -match "\`$modulePath = 'C:\\RISE\\bin\\lib\\RiseVm\.psm1'") "$name laadt RiseVm.psm1 van het image"
        Assert-Equal 0 @(@($source -split "`n") | Where-Object { $_ -match 'Test-RiseProtectedPath|Get-RiseWritableWindowsFolders' }).Count "$name doet alleen de controle van de platformpaden"
        # De toegestane mappen van het script en van de generator van het beleid (RiseAppControlPolicy.psm1) zijn dezelfde.
        $scriptPrefixes = @([regex]::Matches(([regex]::Match($source, "\`$prefixes = @\(([^)]*)\)")).Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $policySource = [IO.File]::ReadAllText((Join-Path (Get-ImageRoot) 'policy\appcontrol\RiseAppControlPolicy.psm1'))
        $policyPrefixes = @([regex]::Matches(([regex]::Match($policySource, "\`$script:PlatformPathPrefixes = @\(([^)]*)\)")).Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        Assert-Equal 2 $policyPrefixes.Count 'de generator kent twee mappen'
        Assert-Equal ($policyPrefixes -join '|') ($scriptPrefixes -join '|') 'het script en de generator staan dezelfde mappen toe'
        $languageAt = $source.IndexOf("Get-Data -Name 'LanguageMode'")
        Assert-True ($languageAt -ge 0 -and $languageAt -lt $source.IndexOf("Get-Data -Name 'LoadModule'") -and $languageAt -lt $source.IndexOf("Get-Data -Name 'Check'")) "$name controleert de taalmodus voordat het iets laadt of leest"
    }

    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1: een schone meting met twee agentmappen met dezelfde rechten: de tellingen, de kopregel, het resultaatbestand met lengte en SHA-256, en de agentvergelijking' -Action {
        $run = Invoke-Measurement -Work $work
        $h = $run.Header
        Assert-True ($null -ne $h -and $h.ok -and $h.action -eq 'platform-acl' -and -not $h.clipped -and $h.complete) "de kopregel`n$($run.Last)"
        Assert-True ($h.patterns -eq 3 -and $h.folders -eq 9 -and $h.files -eq 6 -and $h.violations -eq 0 -and $h.warnings -eq 0) "de tellingen: drie patronen, 3 mappen en 2 bestanden per patroon, geen schrijfrecht`n$($run.Last)"
        Assert-True ($h.agentFolders -eq 2 -and $h.agentSameAcl -eq 'ja') 'twee agentmappen met dezelfde rechten'
        Assert-True ($h.lines -eq @($run.ResultLines).Count -and $h.length -eq $run.ResultText.Length -and $h.sha256 -eq (Get-TextSha256 -Text $run.ResultText)) 'de lengte, de SHA-256 en het aantal regels in de kopregel kloppen met het bestand'
        Assert-True ($run.ResultText -cnotmatch '[^\x20-\x7e]' -and @($run.ResultLines | Where-Object { $_.Length -gt 400 }).Count -eq 0) 'alleen ASCII en elke regel hoogstens 400 tekens'
        Assert-True ($run.Text.Contains('Meting van de platformpaden: 3 patroon/patronen, 9 map(pen), 6 bestand(en), 0 schrijfrecht(en) voor niet-beheerders; agentmappen 2, gelijke rechten: ja') -and $run.Text.Length -lt 3000) 'de zin boven de kopregel en een uitvoer ruim onder de 4096 tekens van Run Command'
        Assert-True ($run.ResultLines[0] -match '^INFO nu=2026-12-26T10:00:03Z patronen=3 schijf=C: taalmodus=FullLanguage$') "de eerste regel: $($run.ResultLines[0])"
        Assert-True ($run.ResultLines -contains 'PAD %OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe mappen=3 bestanden=2 koppelingen=0 schrijfrechten=0 volledig=ja') 'een regel per patroon'
        Assert-True (@($run.ResultLines | Where-Object { $_ -like 'AGENT GuestAgent_2.7.2_2026-12-20 aangemaakt=2026-12-20T08:00:00Z eigenaar=S-1-5-18 regels=2 eigen/1 overgenomen sddl=aaaaaaaaaaaa' }).Count -eq 1) 'een regel per agentmap'
        Assert-True ($run.ResultLines -contains 'AGENT-VERGELIJKING mappen=2 gelijk=ja') 'de vergelijking'
        Assert-True ($run.ResultLines[$run.ResultLines.Count - 1] -match '^EINDE nu=2026-12-26T10:00:\d\dZ mappen=9 bestanden=6 schrijfrechten=0 waarschuwingen=0 volledig=ja$') "de slotregel: $($run.ResultLines[$run.ResultLines.Count - 1])"
        Assert-True (@($run.Record.Calls) -join ',' -eq 'ModuleExists,LoadModule,Check,AgentFolders C:') "de bronnen in de juiste volgorde: $(@($run.Record.Calls) -join ',')"
        Assert-True (-not $run.Text.Contains('~NL~')) 'het scheidingsteken staat alleen in het bestand'
    }

    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1: schrijfrechten (SCHRIJFRECHT-regels, hoogstens 40 en dan een samenvatting), waarschuwingen en een onvolledige controle komen in de kopregel en in het bestand' -Action {
        $run = Invoke-Measurement -Work $work -World @{ Violations = @('writable:Users:C:\WindowsAzure\GuestAgent_2.7.1', 'inherit-writable:Authenticated Users:C:\WindowsAzure', 'owner:S-1-5-21-1-2-3-1001:C:\WindowsAzure\SecAgent'); Warnings = @('reparse:C:\WindowsAzure\GuestAgent_2.7.1\x'); Complete = $false }
        $h = $run.Header
        Assert-True ($h.ok -and $h.violations -eq 3 -and $h.warnings -eq 3 -and -not $h.complete) "de kopregel`n$($run.Last)"
        Assert-True ($run.ResultLines -contains 'SCHRIJFRECHT pad1 writable:Users:C:\WindowsAzure\GuestAgent_2.7.1' -and $run.ResultLines -contains 'SCHRIJFRECHT pad1 inherit-writable:Authenticated Users:C:\WindowsAzure' -and $run.ResultLines -contains 'SCHRIJFRECHT pad1 owner:S-1-5-21-1-2-3-1001:C:\WindowsAzure\SecAgent') 'elk schrijfrecht met het id van het pad'
        Assert-True ($run.ResultLines -contains 'WAARSCHUWING pad2 reparse:C:\WindowsAzure\GuestAgent_2.7.1\x') 'een waarschuwing per pad'
        Assert-True ($run.ResultLines -contains 'PAD %OSDRIVE%\WindowsAzure\GuestAgent_*\* mappen=3 bestanden=2 koppelingen=0 schrijfrechten=3 volledig=nee') 'het eerste patroon heeft de schrijfrechten, volledig=nee'
        Assert-True ($run.ResultLines[$run.ResultLines.Count - 1] -match 'schrijfrechten=3 waarschuwingen=3 volledig=nee$') 'de slotregel'
        $many = @(1..55 | ForEach-Object { 'writable:Users:C:\WindowsAzure\GuestAgent_2.7.1\f' + $_ + '.exe' })
        $big = Invoke-Measurement -Work $work -World @{ Violations = $many }
        Assert-True ($big.Header.violations -eq 55 -and $big.Header.ok) "55 schrijfrechten geteld`n$($big.Last)"
        Assert-Equal 40 @($big.ResultLines | Where-Object { $_ -like 'SCHRIJFRECHT pad1 *' }).Count 'hoogstens 40 regels'
        Assert-True ($big.ResultLines -contains 'SCHRIJFRECHT ... en 15 meer') 'de samenvatting van de rest'
        Assert-True ($big.Text.Length -lt 3000) 'de uitvoer blijft klein, ook met veel schrijfrechten'
    }

    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1: de agentmappen: gelijke rechten (ja), verschillende rechten (nee), een map of geen map (NIET GEMETEN, onbekend) en een lezer die faalt' -Action {
        $different = Invoke-Measurement -Work $work -World @{ Agents = @((New-Agent 'GuestAgent_2.7.1' 'aaaaaaaaaaaa'), (New-Agent 'GuestAgent_2.7.2' 'bbbbbbbbbbbb' 'S-1-5-18' 3 0)) }
        Assert-True ($different.Header.agentFolders -eq 2 -and $different.Header.agentSameAcl -eq 'nee') "verschillende rechten`n$($different.Last)"
        Assert-True ($different.ResultLines -contains 'AGENT-VERGELIJKING mappen=2 gelijk=nee') 'de vergelijking zegt nee'
        $three = Invoke-Measurement -Work $work -World @{ Agents = @((New-Agent 'GuestAgent_1' 'aaaaaaaaaaaa'), (New-Agent 'GuestAgent_2' 'aaaaaaaaaaaa'), (New-Agent 'GuestAgent_3' 'cccccccccccc')) }
        Assert-True ($three.Header.agentFolders -eq 3 -and $three.Header.agentSameAcl -eq 'nee') 'een afwijkende map van drie geeft nee'
        $one = Invoke-Measurement -Work $work -World @{ Agents = @((New-Agent 'GuestAgent_2.7.1')) }
        Assert-True ($one.Header.agentFolders -eq 1 -and $one.Header.agentSameAcl -eq 'onbekend') 'een map: onbekend'
        Assert-True (@($one.ResultLines | Where-Object { $_ -like 'AGENT-VERGELIJKING NIET GEMETEN: er is maar een map GuestAgent_*' }).Count -eq 1) 'een map: NIET GEMETEN'
        $none = Invoke-Measurement -Work $work -World @{ Agents = @() }
        Assert-True ($none.Header.agentFolders -eq 0 -and $none.Header.agentSameAcl -eq 'onbekend' -and $none.Header.ok) 'geen map: onbekend'
        Assert-True (@($none.ResultLines | Where-Object { $_ -like 'AGENT-VERGELIJKING NIET GEMETEN: er is geen map GuestAgent_*' }).Count -eq 1) 'geen map: NIET GEMETEN'
        $broken = Invoke-Measurement -Work $work -World @{ FailAgents = $true }
        Assert-True ($broken.Header.ok -and $broken.Header.agentFolders -eq 0 -and $broken.Header.agentSameAcl -eq 'onbekend') 'een lezer die faalt maakt de meting van de paden niet ongeldig'
        Assert-True (@($broken.ResultLines | Where-Object { $_ -like 'AGENT niet te lezen: GetAccessControl mislukte' }).Count -eq 1) 'de fout staat in het bestand'
    }

    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1: de voorwaarden: patronen ontbreken of liggen buiten WindowsAzure en Packages\Plugins, taalmodus, module, controle, schrijven en hash; elke reden is een kopregel met ok onwaar en laat niets van de meting achter' -Action {
        $reasons = @(
            @{ Name = 'geen patronen'; Reason = 'patterns-invalid'; Run = { Invoke-Measurement -Work $work -NoPatterns } },
            @{ Name = 'leeg'; Reason = 'patterns-invalid'; Run = { Invoke-Measurement -Work $work -Patterns @() } },
            @{ Name = 'buiten de mappen'; Reason = 'patterns-invalid'; Run = { Invoke-Measurement -Work $work -Patterns @('%OSDRIVE%\Windows\System32\*') } },
            @{ Name = 'een omweg'; Reason = 'patterns-invalid'; Run = { Invoke-Measurement -Work $work -Patterns @('%OSDRIVE%\WindowsAzure\..\Users\*') } },
            @{ Name = 'meer dan 10'; Reason = 'patterns-invalid'; Run = { Invoke-Measurement -Work $work -Patterns @(1..11 | ForEach-Object { "%OSDRIVE%\WindowsAzure\Agent$_\x.exe" }) } },
            @{ Name = 'taalmodus'; Reason = 'language-mode'; Run = { Invoke-Measurement -Work $work -World @{ Language = 'ConstrainedLanguage' } } },
            @{ Name = 'module ontbreekt'; Reason = 'module-missing'; Run = { Invoke-Measurement -Work $work -World @{ ModuleExists = $false } } },
            @{ Name = 'module laadt niet'; Reason = 'module-not-loaded'; Run = { Invoke-Measurement -Work $work -World @{ FailLoad = $true } } },
            @{ Name = 'functie ontbreekt'; Reason = 'function-missing'; Run = { Invoke-Measurement -Work $work -World @{ Loaded = $false } } },
            @{ Name = 'controle faalt'; Reason = 'check-failed'; Run = { Invoke-Measurement -Work $work -World @{ FailCheck = $true } } },
            @{ Name = 'hash faalt'; Reason = 'hash-failed'; Run = { Invoke-Measurement -Work $work -Override @{ Hash = { param($Path) '' } } } }
        )
        foreach ($case in $reasons) {
            $run = & $case.Run
            Assert-True ($null -ne $run.Header -and -not $run.Header.ok -and $run.Header.action -eq 'platform-acl' -and $run.Header.reason -eq $case.Reason) "$($case.Name): reden $($case.Reason) (kreeg $($run.Last))"
            Assert-True ($run.Text.StartsWith('De meting draaide niet: ' + $case.Reason + ': ')) "$($case.Name): een zin voor de kopregel"
            Assert-True ($case.Reason -eq 'hash-failed' -or $null -eq $run.ResultText) "$($case.Name): geen resultaatbestand van een meting die niet draaide"
        }
        # Een voorwaarde die faalt, raakt de bronnen van de meting niet aan.
        $early = Invoke-Measurement -Work $work -World @{ Language = 'ConstrainedLanguage' }
        Assert-Equal '' (@($early.Record.Calls) -join ',') 'in Constrained Language Mode wordt niets geladen of gelezen'
        $missing = Invoke-Measurement -Work $work -World @{ ModuleExists = $false }
        Assert-Equal 'ModuleExists' (@($missing.Record.Calls) -join ',') 'zonder module wordt niets gecontroleerd'
        # Het resultaat kan niet worden geschreven: een bestand waar een map moet staan.
        $blocker = Join-Path $work 'is-een-bestand.txt'
        Set-Content -LiteralPath $blocker -Value 'x'
        $RisePlatformAclResult = Join-Path $blocker 'sub\pipeline-platform-acl.txt'
        $RisePlatformPatterns = $defaultPatterns
        $RisePlatformAclModule = 'C:\onbekend\RiseVm.psm1'
        $RisePlatformAclProviders = @{ LanguageMode = { 'FullLanguage' }; ModuleExists = { param($Path) $true }; LoadModule = { param($Path) $true }; Check = { param($Paths) [pscustomobject]@{ Ok = $true; Complete = $true; Entries = @() } }; AgentFolders = { param($Drive) @() }; OsDrive = { 'C:' } }
        $output = @(& $script:MeasureScript)
        $last = [string] $output[$output.Count - 1]
        Assert-True ($last -match '^RISE-PLATFORMACL \{"ok":false,"action":"platform-acl","reason":"write-failed"') "het resultaat kan niet worden geschreven: $last"
    }

    Invoke-ImageTest -Name 'Run-PlatformAclMeasurement.ps1 met de echte Test-RisePlatformPaths van RiseVm.psm1 op een nagemaakt bestandssysteem: een schrijfrecht voor Users en een eigenaar die geen beheerder is komen in de kopregel en het bestand; een schone boom geeft nul' -Action {
        $system = 'S-1-5-18'
        $administrators = 'S-1-5-32-544'
        $tree = @{ 'c:\' = 'dir'; 'c:\windows' = 'dir'; 'c:\windowsazure' = 'dir'; 'c:\windowsazure\guestagent_1' = 'dir'; 'c:\windowsazure\guestagent_1\waappagent.exe' = 'file'; 'c:\windowsazure\guestagent_1\other.dll' = 'file' }
        $admin = [pscustomobject]@{ Exists = $true; IsDirectory = $true; ReparsePoint = $false; Owner = $system; Rules = @([pscustomobject]@{ Sid = $system; Rights = 0x1F01FF; InheritOnly = $false }, [pscustomobject]@{ Sid = $administrators; Rights = 0x1F01FF; InheritOnly = $false }) }
        $loose = [pscustomobject]@{ Exists = $true; IsDirectory = $false; ReparsePoint = $false; Owner = 'S-1-5-21-1-2-3-1001'; Rules = @([pscustomobject]@{ Sid = 'S-1-5-32-545'; Rights = 0x1301BF; InheritOnly = $false }) }
        $integration = {
            param($Infos)
            $localTree = $tree
            $localAdmin = $admin
            $security = { param($Item) if ($Infos.ContainsKey($Item.ToLowerInvariant())) { $Infos[$Item.ToLowerInvariant()] } else { $localAdmin } }.GetNewClosure()
            $listing = {
                param($Item)
                $parent = $Item.TrimEnd('\').ToLowerInvariant()
                $directories = @(); $files = @()
                foreach ($name in $localTree.Keys) {
                    $up = [System.IO.Path]::GetDirectoryName($name)
                    if ([string]::IsNullOrEmpty($up) -or $up.TrimEnd('\') -ne $parent) { continue }
                    if ($localTree[$name] -eq 'dir') { $directories += [pscustomobject]@{ Path = $name; Reparse = $false } } else { $files += $name }
                }
                [pscustomobject]@{ Ok = $true; Directories = $directories; Files = [string[]] $files; Error = '' }
            }.GetNewClosure()
            return { param($Paths) Test-RisePlatformPaths -Paths $Paths -OsDrive 'C:' -SecurityProvider $security -ListingProvider $listing }.GetNewClosure()
        }
        $clean = Invoke-Measurement -Work $work -Patterns @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') -Override @{ Check = (& $integration @{}) }
        Assert-True ($clean.Header.ok -and $clean.Header.violations -eq 0 -and $clean.Header.complete -and $clean.Header.folders -eq 2 -and $clean.Header.files -eq 2) "een schone boom: twee mappen, twee bestanden`n$($clean.Last)"
        $dirty = Invoke-Measurement -Work $work -Patterns @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*') -Override @{ Check = (& $integration @{ 'c:\windowsazure\guestagent_1\waappagent.exe' = $loose }) }
        Assert-True ($dirty.Header.ok -and $dirty.Header.violations -eq 2) "twee problemen op een bestand: een recht voor Users en een eigenaar die geen beheerder is`n$($dirty.Last)"
        Assert-True ($dirty.ResultLines -contains 'SCHRIJFRECHT pad1 writable:Users:c:\windowsazure\guestagent_1\waappagent.exe' -and $dirty.ResultLines -contains 'SCHRIJFRECHT pad1 owner:S-1-5-21-1-2-3-1001:c:\windowsazure\guestagent_1\waappagent.exe') 'de regels van de functie komen onveranderd in het bestand'
    }
}
finally {
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
