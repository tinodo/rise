Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path (Get-ImageRoot) 'build\PostBuild.Lib.ps1')

# De ACL-meting van de platformpaden als meting van de auditronde, kant van de pipeline (PlatformAcl.Lib.ps1): de patronen uit platform-signers.json van de commit, de kopregel en het resultaatbestand van
# runcommand\Run-PlatformAclMeasurement.ps1 strikt gelezen, de aanroep met een nep-Run Command (het voorvoegsel met de patronen, de stukken van het bestand met controle van lengte en SHA-256), de uitkomst en de
# waarschuwingen, en de sectie. De uitvoer van het script komt van het ECHTE script, dat hier in dezelfde sessie draait met nepbronnen (de wereld is nagemaakt naar Test-RuntimePlatformAclMeasurement.vm.ps1 van de
# eigenaar van de payload): dat vangt elke wijziging van het formaat van het script. NIET gemeten: het script op een echte VM. De gegevens zijn gemaakt; wat een profielmap lijkt, wordt hier opgebouwd.

$measureScript = Join-Path (Get-ImageRoot) 'build\runcommand\Run-PlatformAclMeasurement.ps1'
$root = Get-RepositoryRoot
$usersRoot = 'C:\' + 'Users\'
$defaultPatterns = @('%OSDRIVE%\WindowsAzure\GuestAgent_*\*', '%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe', '%OSDRIVE%\Packages\Plugins\Microsoft.Azure.ActiveDirectory.AADLoginForWindows\*\AADLoginForWindowsHandler.exe')

function New-Agent {
    param([string] $Name, [string] $Sddl = 'aaaaaaaaaaaa', [string] $Owner = 'S-1-5-18', [int] $Explicit = 2, [int] $Inherited = 1, [string] $Created = '2026-12-20T08:00:00Z')
    return @{ Name = $Name; Created = ([datetime] $Created).ToUniversalTime(); Owner = $Owner; Explicit = $Explicit; Inherited = $Inherited; Sddl = $Sddl }
}

# Draait het ECHTE Run-PlatformAclMeasurement.ps1 met nepbronnen en het resultaatbestand in $Work, zoals de pipeline het aanroept (het voorvoegsel met de patronen). Geeft de uitvoer (zoals Run Command hem
# teruggeeft) en het resultaatbestand.
function Invoke-Measurement {
    param([string] $Work, [hashtable] $World = @{}, [string[]] $Patterns = $defaultPatterns)
    $Record = @{
        Violations = @(); Warnings = @(); Complete = $true; Clock = '2026-12-26T10:00:00Z'; Drive = 'C:'; Language = 'FullLanguage'; ModuleExists = $true; Loaded = $true
        Agents = @((New-Agent 'GuestAgent_2.7.1_2026-12-01'), (New-Agent 'GuestAgent_2.7.2_2026-12-20'))
    }
    foreach ($key in $World.Keys) { $Record[$key] = $World[$key] }
    $resultFile = Join-Path $Work 'pipeline-platform-acl.txt'
    if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force }
    $RisePlatformAclResult = $resultFile
    $RisePlatformAclModule = Join-Path $Work 'RiseVm.psm1'
    $RisePlatformPatterns = $Patterns
    $RisePlatformAclProviders = @{
        Now = { $Record.Clock = ([datetime] $Record.Clock).AddSeconds(3); $Record.Clock }
        OsDrive = { [string] $Record.Drive }
        LanguageMode = { [string] $Record.Language }
        ModuleExists = { param($Path) [bool] $Record.ModuleExists }
        LoadModule = { param($Path) [bool] $Record.Loaded }
        Check = {
            param($Paths)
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
        AgentFolders = { param($Drive) @($Record.Agents) }
    }
    $output = @(& $measureScript)
    $resultText = $null
    if (Test-Path -LiteralPath $resultFile) { $resultText = [IO.File]::ReadAllText($resultFile) }
    return [pscustomobject]@{ Output = ($output -join "`n"); ResultText = $resultText }
}

# --- Een nep-Run Command voor de pipeline: het script en de stukken van het bestand ---

function New-Reply {
    param([string] $StdOut, [bool] $Success = $true, [bool] $Skipped = $false, [string] $Detail = '')
    return [pscustomobject]@{ Success = $Success; StdOut = $StdOut; StdErr = ''; Detail = $Detail; Reached = $Success; Skipped = $Skipped }
}

function Invoke-AzVmRunCommand {
    [CmdletBinding()]
    param([string] $ResourceGroup, [string] $VmName, [string] $ScriptText, [string] $WorkDirectory, [string] $Description = '', [int] $TimeoutSeconds = 0)
    $script:FakeCalls.Add([pscustomobject]@{ Text = $ScriptText; Description = $Description; Timeout = $TimeoutSeconds })
    $scenario = $script:Scenario
    if ($ScriptText -match '(?m)^# Run-PlatformAclMeasurement\.ps1 - ') {
        if ($scenario.Run -is [scriptblock]) { return (& $scenario.Run) }
        return (New-Reply -StdOut $scenario.Output)
    }
    if ($ScriptText -match '(?m)^# Read-AcceptanceChunk\.ps1 - ') {
        if ($scenario.Chunk -is [scriptblock]) { return (& $scenario.Chunk $ScriptText) }
        $offset = [int] [regex]::Match($ScriptText, '(?m)^\$RiseAcceptanceOffset = (\d+)').Groups[1].Value
        $size = [int] [regex]::Match($ScriptText, '(?m)^\$RiseAcceptanceSize = (\d+)').Groups[1].Value
        $total = $scenario.ResultText.Length
        $length = [Math]::Min($size, $total - $offset)
        return (New-Reply -StdOut "RISE-ACCEPTANCE-CHUNK offset=$offset length=$length total=$total data=[$($scenario.ResultText.Substring($offset, $length))]")
    }
    return (New-Reply -StdOut '')
}

function New-Session {
    return [pscustomobject]@{ ResourceGroup = 'rg-test'; VmName = 'vm-risetest-1'; WorkDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'rise-platformacl-test'); Sleep = { param($s) }; Clock = { [datetime]::UtcNow } }
}

function Set-Scenario {
    param([object] $Run, [hashtable] $Over = @{})
    $script:Scenario = @{ Output = $Run.Output; ResultText = [string] $Run.ResultText; Run = $null; Chunk = $null }
    foreach ($key in $Over.Keys) { $script:Scenario[$key] = $Over[$key] }
    $script:FakeCalls = [System.Collections.Generic.List[object]]::new()
    Set-RunDeadline -Utc $null
}

$work = New-TestWorkspace
try {
    $runClean = Invoke-Measurement -Work $work
    $runViolations = Invoke-Measurement -Work $work -World @{ Violations = @(('map ' + $usersRoot + 'jan.jansen\WindowsAzure\SecAgent: Users heeft Modify (S-1-5-21-111-222-333-1005)'), 'bestand %OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe: Authenticated Users heeft Write'); Warnings = @('een koppeling bij GuestAgent_2.7.2 is niet gevolgd') }
    $runIncomplete = Invoke-Measurement -Work $work -World @{ Complete = $false }
    $runOneAgent = Invoke-Measurement -Work $work -World @{ Agents = @((New-Agent 'GuestAgent_2.7.2_2026-12-20')) }
    $runDifferent = Invoke-Measurement -Work $work -World @{ Agents = @((New-Agent 'GuestAgent_2.7.1_2026-12-01' 'aaaaaaaaaaaa'), (New-Agent 'GuestAgent_2.7.2_2026-12-20' 'bbbbbbbbbbbb')) }
    $runNoModule = Invoke-Measurement -Work $work -World @{ ModuleExists = $false }
    $runNoFunction = Invoke-Measurement -Work $work -World @{ Loaded = $false }
    $runCore = Invoke-Measurement -Work $work -World @{ Language = 'ConstrainedLanguage' }

    Invoke-ImageTest -Name 'De patronen: de velden paths van platform-signers.json van de commit (zonder dubbelen), een patroon met een teken dat niet als tekst naar de VM mag wordt geweigerd, en een bestand zonder pad-regels is geen fout' -Action {
        $real = Get-PlatformAclPatterns -RepositoryRoot $root
        Assert-True ($real.Ok -and @($real.Patterns).Count -ge 3) "het echte bestand geeft patronen ($($real.Problem))"
        Assert-True (@($real.Patterns | Where-Object { -not $_.StartsWith('%OSDRIVE%\') }).Count -eq 0) 'elk patroon begint met %OSDRIVE%'
        foreach ($pattern in $defaultPatterns) { Assert-True (@($real.Patterns) -contains $pattern) "het patroon staat erbij: $pattern" }
        $fake = Join-Path $work 'fake-root'
        $policyFolder = Join-Path $fake 'image\policy\appcontrol'
        New-Item -ItemType Directory -Force -Path $policyFolder | Out-Null
        $write = { param($Json) [IO.File]::WriteAllText((Join-Path $policyFolder 'platform-signers.json'), $Json, [Text.UTF8Encoding]::new($false)) }
        & $write '{"entries":[{"id":"a","paths":["%OSDRIVE%\\WindowsAzure\\A\\*"]},{"id":"b","paths":["%OSDRIVE%\\WindowsAzure\\A\\*","%OSDRIVE%\\Packages\\Plugins\\B\\*"]},{"id":"c"}]}'
        $two = Get-PlatformAclPatterns -RepositoryRoot $fake
        Assert-True ($two.Ok -and @($two.Patterns).Count -eq 2 -and $two.Patterns[0] -eq '%OSDRIVE%\WindowsAzure\A\*') 'een dubbel patroon telt een keer en een onderdeel zonder paths niets'
        & $write '{"entries":[{"id":"a"}]}'
        $none = Get-PlatformAclPatterns -RepositoryRoot $fake
        Assert-True ($none.Ok -and @($none.Patterns).Count -eq 0) 'zonder pad-regels: Ok met nul patronen'
        & $write '{"entries":[{"id":"a","paths":["%OSDRIVE%\\WindowsAzure\\A''; Remove-Item *"]}]}'
        Assert-True ((Get-PlatformAclPatterns -RepositoryRoot $fake).Problem -match 'teken dat niet als tekst naar de VM mag') 'een aanhalingsteken in een patroon wordt geweigerd'
        & $write '{"entries":[' + 'kapot'
        Assert-True ((Get-PlatformAclPatterns -RepositoryRoot $fake).Problem -match 'geen geldige JSON') 'geen geldige JSON'
        Assert-True ((Get-PlatformAclPatterns -RepositoryRoot (Join-Path $work 'bestaat-niet')).Problem -match 'ontbreekt') 'een bestand dat er niet is'
        $many = (1..11 | ForEach-Object { '"%OSDRIVE%\\WindowsAzure\\P' + $_ + '\\*"' }) -join ','
        & $write ('{"entries":[{"id":"a","paths":[' + $many + ']}]}')
        Assert-True ((Get-PlatformAclPatterns -RepositoryRoot $fake).Problem -match '11 patronen') 'meer dan tien patronen'
    }

    Invoke-ImageTest -Name 'De kopregel van het script: de tellingen als getallen, true of false en korte woorden, de lengte, het aantal regels en de SHA-256; elke afwijking is geen geldige kopregel en een reden van het script is een uitkomst' -Action {
        $head = ConvertFrom-PlatformAclOutput -Text $runClean.Output
        Assert-True ($head.Valid -and $head.Ok -and -not $head.Clipped) "een echte run geeft een geldige kopregel`n$($runClean.Output)"
        Assert-True ($head.Length -eq $runClean.ResultText.Length -and $head.Sha256 -eq (Get-BytesSha256Hex -Bytes ([Text.Encoding]::ASCII.GetBytes($runClean.ResultText))) -and $head.Lines -gt 4) 'de lengte, het aantal regels en de SHA-256 kloppen met het bestand van het script'
        $facts = $head.Facts
        Assert-True ($facts.patterns -eq 3 -and $facts.folders -eq 9 -and $facts.files -eq 6 -and $facts.violations -eq 0 -and $facts.warnings -eq 0 -and $facts.complete -eq $true -and $facts.agentFolders -eq 2 -and $facts.agentSameAcl -ceq 'ja') 'de tellingen: typed'
        Assert-True ($null -eq (Get-OptionalProperty -InputObject $facts -Name 'sha256') -and $null -eq (Get-OptionalProperty -InputObject $facts -Name 'ok') -and $null -eq (Get-OptionalProperty -InputObject $facts -Name 'lines')) 'de velden van de kopregel zelf staan niet bij de feiten'
        foreach ($case in @(@($runNoModule, 'module-missing'), @($runNoFunction, 'function-missing'), @($runCore, 'language-mode'))) {
            $reason = ConvertFrom-PlatformAclOutput -Text $case[0].Output
            Assert-True ($reason.Valid -and -not $reason.Ok -and $reason.Reason -ceq $case[1] -and $null -eq $reason.Facts) "de reden van het script: $($case[1])"
        }
        Assert-True (-not (ConvertFrom-PlatformAclOutput -Text 'RISE-PLATFORMACL {kapot').Valid -and -not (ConvertFrom-PlatformAclOutput -Text '').Valid -and -not (ConvertFrom-PlatformAclOutput -Text $null).Valid) 'geen geldige JSON of lege uitvoer'
        Assert-True (-not (ConvertFrom-PlatformAclOutput -Text 'RISE-PLATFORMACL {"ok":true,"action":"iets-anders","lines":3,"length":10,"sha256":"x"}').Valid) 'een andere actie'
        $badSha = $runClean.Output -replace '"sha256":"[0-9a-f]{64}"', '"sha256":"abc"'
        Assert-True (-not (ConvertFrom-PlatformAclOutput -Text $badSha).Valid) 'een ongeldige SHA-256'
        $odd = ConvertFrom-PlatformAclOutput -Text ('RISE-PLATFORMACL {"ok":false,"action":"platform-acl","reason":"Rare Reden!","detail":"x ' + ('a' * 400) + '"}')
        Assert-True ($odd.Valid -and $odd.Reason -ceq 'onbekend' -and $odd.Detail.Length -le 200) 'een reden met rare tekens wordt onbekend en het detail wordt ingekort'
    }

    Invoke-ImageTest -Name 'Het resultaatbestand: de regels PAD per patroon, de schrijfrechten, de waarschuwingen, de agentmappen en de vergelijking, gemaskeerd; een ander formaat staat in Other' -Action {
        $clean = ConvertFrom-PlatformAclText -Text $runClean.ResultText
        Assert-True (@($clean.Paths).Count -eq 3 -and $clean.Paths[0].Pattern -eq $defaultPatterns[0] -and $clean.Paths[0].Folders -eq 3 -and $clean.Paths[0].Files -eq 2 -and $clean.Paths[0].Violations -eq 0 -and $clean.Paths[0].Complete) 'de regels PAD'
        Assert-True (@($clean.Agents).Count -eq 2 -and $clean.Agents[0] -like 'GuestAgent_2.7.1_2026-12-01 aangemaakt=*' -and $clean.Compare -eq 'mappen=2 gelijk=ja' -and $clean.End -like 'nu=*' -and $clean.Info -like 'nu=*') 'de agentmappen, de vergelijking, het einde en het begin'
        $bad = ConvertFrom-PlatformAclText -Text $runViolations.ResultText
        Assert-Equal 2 @($bad.Violations).Count 'twee schrijfrechten'
        Assert-True (@($bad.Warnings).Count -ge 1 -and $bad.Warnings[0] -like 'pad1 een koppeling bij GuestAgent_2.7.2*') 'de waarschuwing staat per patroon (de nepbron geeft ze bij elk patroon)'
        $joined = (@($bad.All) -join "`n")
        Assert-True (-not $joined.Contains('jan.jansen') -and -not $joined.Contains('S-1-5-21-111-222-333-1005') -and $joined -cnotmatch '[^\x20-\x7e\n]') "gemaskeerd: geen profielmap, geen SID van een account en alleen ASCII`n$joined"
        Assert-Equal 'NIET GEMETEN: er is maar een map GuestAgent_*; wat een nieuwe map bij een agent-update erft, is hier niet te zien' ((ConvertFrom-PlatformAclText -Text $runOneAgent.ResultText).Compare) 'een agentmap: NIET GEMETEN'
        Assert-Equal 'mappen=2 gelijk=nee' ((ConvertFrom-PlatformAclText -Text $runDifferent.ResultText).Compare) 'verschillende rechten bij twee agentmappen'
        $odd = ConvertFrom-PlatformAclText -Text 'INFO nu=x~NL~IETS ONBEKENDS hier~NL~'
        Assert-Equal 1 @($odd.Other).Count 'een regel zonder bekende vorm staat in Other'
        Assert-Equal 0 @((ConvertFrom-PlatformAclText -Text $null).All).Count 'zonder tekst geen regels'
    }

    Invoke-ImageTest -Name 'De meting met een nep-Run Command: het voorvoegsel met de patronen, de limiet, de stukken van het bestand met lengte en SHA-256 en de gelezen uitkomst' -Action {
        Set-Scenario -Run $runClean
        $state = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($state.Attempted -and $state.Ok -and -not $state.Skipped -and $state.FileProblem -eq '' -and $state.Detail -eq '') "de meting slaagt`n$($state.Detail)"
        $call = $script:FakeCalls[0]
        $firstLine = ($call.Text -split "`n")[0]
        Assert-True ($firstLine.StartsWith('$RisePlatformPatterns = @(') -and $firstLine.Contains("'%OSDRIVE%\WindowsAzure\GuestAgent_*\*'") -and $firstLine.Contains("'%OSDRIVE%\WindowsAzure\SecAgent\WaSecAgentProv.exe'")) "het voorvoegsel met de patronen van de commit`n$firstLine"
        Assert-True ($call.Text -match '(?m)^# Run-PlatformAclMeasurement\.ps1 - ' -and $call.Timeout -eq 600 -and $call.Description -match 'platformpaden') 'het script, de limiet van 600 seconden en de omschrijving'
        Assert-Equal 0 @($call.Text -split "`n" | Where-Object { $_ -match '^[@-]' }).Count 'geen regel die met @ of - begint'
        $chunks = @($script:FakeCalls | Where-Object { $_.Text -match '(?m)^# Read-AcceptanceChunk\.ps1 - ' })
        Assert-True ($chunks.Count -ge 1 -and $state.Chunks -eq $chunks.Count -and $chunks[0].Text.Contains("`$RiseAcceptanceResult = 'C:\RISE\state\pipeline-platform-acl.txt'")) 'het bestand komt in stukken van het resultaatbestand van de meting'
        Assert-True ($null -ne $state.Measurement -and @($state.Measurement.Paths).Count -eq 3) 'het resultaatbestand is gelezen'
        Assert-True ((Get-PlatformAclFact -State $state -Name 'violations') -eq 0 -and (Get-PlatformAclFact -State $state -Name 'agentSameAcl') -eq 'ja' -and $null -eq (Get-PlatformAclFact -State $state -Name 'bestaat-niet') -and $null -eq (Get-PlatformAclFact -State $null -Name 'violations')) 'de feiten van de kopregel'

        Set-Scenario -Run $runClean -Over @{ ResultText = ($runClean.ResultText.Substring(0, $runClean.ResultText.Length - 3) + 'XYZ') }
        $changed = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($changed.Ok -and $changed.FileProblem -match 'controlesom' -and $null -eq $changed.Measurement) 'een bestand dat onderweg verandert: de controlesom klopt niet, de kopregel telt nog wel'
        Set-Scenario -Run $runClean -Over @{ ResultText = $runClean.ResultText.Substring(0, 100) }
        $short = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($short.Ok -and $short.FileProblem -ne '' -and $null -eq $short.Measurement) 'een afgekapt bestand: niet volledig opgehaald'
    }

    Invoke-ImageTest -Name 'De meting: een Run Command die mislukt, de bewaker van de VM die opgaf, een uitvoer zonder kopregel, te weinig tijd en een commit zonder patronen zijn NIET gemeten en geen fout' -Action {
        Set-Scenario -Run $runClean -Over @{ Run = { New-Reply -StdOut '' -Success $false -Detail 'Run Command mislukte' } }
        $failed = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($failed.Attempted -and -not $failed.Ok -and -not $failed.Skipped -and $failed.Detail -eq 'de Run Command mislukte: Run Command mislukte') 'een Run Command die mislukte'
        Set-Scenario -Run $runClean -Over @{ Run = { New-Reply -StdOut '' -Success $false -Skipped $true -Detail 'de bewaker van de VM gaf op' } }
        $guard = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($guard.Skipped -and -not $guard.Ok) 'de bewaker die opgaf'
        Set-Scenario -Run $runClean -Over @{ Run = { New-Reply -StdOut 'rommel zonder kopregel' } }
        $noHead = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True (-not $noHead.Ok -and $noHead.Detail -match 'geen kopregel van de meting' -and $noHead.Detail -notmatch 'rommel zonder') 'geen kopregel: de tekst zelf wordt niet getoond'
        Set-Scenario -Run $runClean
        Set-RunDeadline -Utc ([datetime]::UtcNow.AddMinutes(10))
        $late = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        Assert-True ($late.Skipped -and -not $late.Attempted -and $script:FakeCalls.Count -eq 0 -and $late.Detail -match 'de meting begint pas bij minstens 15') 'te weinig tijd: niets aangeroepen'
        Set-RunDeadline -Utc $null
        $fake = Join-Path $work 'lege-root'
        New-Item -ItemType Directory -Force -Path (Join-Path $fake 'image\policy\appcontrol') | Out-Null
        [IO.File]::WriteAllText((Join-Path $fake 'image\policy\appcontrol\platform-signers.json'), '{"entries":[]}', [Text.UTF8Encoding]::new($false))
        Set-Scenario -Run $runClean
        $empty = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $fake
        Assert-True (-not $empty.Attempted -and $empty.Reason -eq 'no-patterns' -and $script:FakeCalls.Count -eq 0) 'zonder pad-regels niets te meten en niets aangeroepen'
        Assert-Equal 0 @(Get-PlatformAclWarning -State $empty).Count 'en geen waarschuwing'
    }

    Invoke-ImageTest -Name 'De uitkomst en de waarschuwingen: geen schrijfrechten, schrijfrechten voor niet-beheerders, een deel van de boom niet gelezen, en een image van voor #122 (module-missing en function-missing) is een uitkomst en geen waarschuwing' -Action {
        $state = { param($Run, $Over = @{}) Set-Scenario -Run $Run -Over $Over; Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root }
        $clean = & $state $runClean
        Assert-Equal 'geen schrijfrechten voor niet-beheerders op 9 mappen en 6 bestanden die een pad-regel dekt.' (Get-PlatformAclOutcomeText -State $clean) 'schoon'
        Assert-Equal 0 @(Get-PlatformAclWarning -State $clean).Count 'schoon: geen waarschuwing'
        $bad = & $state $runViolations
        Assert-True ((Get-PlatformAclOutcomeText -State $bad) -match '^\*\*2 schrijfrecht\(en\) voor niet-beheerders\*\* op 9 mappen en 6 bestanden' -and (Get-PlatformAclOutcomeText -State $bad) -match 'geldt dan gehandhaafd niet') 'schrijfrechten'
        $warning = @(Get-PlatformAclWarning -State $bad)
        Assert-True ($warning.Count -eq 1 -and $warning[0] -match 'vond 2 schrijfrecht\(en\)' -and $warning[0] -match 'geldt dan gehandhaafd niet') 'een waarschuwing, geen fout'
        $incomplete = & $state $runIncomplete
        Assert-True ((Get-PlatformAclOutcomeText -State $incomplete) -match 'maar de meting was NIET volledig' -and (Get-PlatformAclOutcomeText -State $incomplete) -match 'geen bewijs') 'niet volledig: geen bewijs dat er geen schrijfrechten zijn'
        foreach ($case in @(@($runNoModule, 'module-missing', 'C:\RISE\bin\lib\RiseVm.psm1 ontbreekt'), @($runNoFunction, 'function-missing', 'Test-RisePlatformPaths niet'))) {
            $missing = & $state $case[0]
            Assert-True (-not $missing.Ok -and $missing.Reason -eq $case[1] -and $missing.Detail -match [regex]::Escape($case[2]) -and $missing.Detail -match 'overlay van de payload') "$($case[1]): een uitkomst met de overlay als weg: $($missing.Detail)"
            Assert-Equal 0 @(Get-PlatformAclWarning -State $missing).Count "$($case[1]): geen waarschuwing"
            Assert-True ((Get-PlatformAclOutcomeText -State $missing).StartsWith('NIET gemeten: ')) "$($case[1]): NIET gemeten"
        }
        $core = & $state $runCore
        Assert-True ($core.Reason -eq 'language-mode' -and @(Get-PlatformAclWarning -State $core).Count -eq 1 -and @(Get-PlatformAclWarning -State $core)[0] -match 'niet gelukt') 'een andere reden dan een oud image: een waarschuwing'
        Assert-True ((Get-PlatformAclOutcomeText -State $null).StartsWith('NIET gemeten: ') -and @(Get-PlatformAclWarning -State $null).Count -eq 0) 'zonder meting: NIET gemeten en geen waarschuwing'
        $partial = & $state $runClean @{ ResultText = ($runClean.ResultText.Substring(0, $runClean.ResultText.Length - 3) + 'XYZ') }
        Assert-True (@(Get-PlatformAclWarning -State $partial).Count -eq 1 -and @(Get-PlatformAclWarning -State $partial)[0] -match 'niet volledig opgehaald') 'een bestand dat niet volledig is opgehaald: een waarschuwing'
    }

    Invoke-ImageTest -Name 'De sectie: de uitkomst, de tabel per patroon, de schrijfrechten gemaskeerd in een codeblok, de agentmappen en wat NIET gemeten is; en de sectie Platformonderdelen met beide delen per test-VM' -Action {
        Set-Scenario -Run $runViolations
        $bad = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        $text = @(Get-PlatformAclSectionLine -State $bad) -join "`n"
        Assert-True ($text.Contains('- Uitkomst: **2 schrijfrecht(en) voor niet-beheerders**') -and $text.Contains('| Patroon | Mappen | Bestanden | Koppelingen | Schrijfrechten | Volledig |') -and $text.Contains('| %OSDRIVE%\WindowsAzure\GuestAgent_*\* | 3 | 2 | 0 | 2 | ja |')) "de uitkomst en de tabel`n$text"
        Assert-True ($text.Contains('```text') -and $text.Contains('SCHRIJFRECHT ') -and $text.Contains('WAARSCHUWING ') -and -not $text.Contains('jan.jansen') -and -not $text.Contains($usersRoot + 'jan.jansen') -and $text -cnotmatch '[^\x20-\x7e\n]') "de schrijfrechten en de waarschuwing in een codeblok, gemaskeerd en ASCII`n$text"
        Assert-True ($text.Contains('Agentmappen (WindowsAzure\GuestAgent_*): 2 map(pen); gelijke rechten bij elke versie: ja (mappen=2 gelijk=ja)') -and $text.Contains('- NIET gemeten: het script op een echte VM')) 'de agentmappen en wat NIET gemeten is'
        Set-Scenario -Run $runNoFunction
        $old = Invoke-PlatformAclMeasurement -Session (New-Session) -RepositoryRoot $root
        $oldText = @(Get-PlatformAclSectionLine -State $old) -join "`n"
        Assert-True ($oldText.Contains('- Uitkomst: NIET gemeten: de meting draaide niet op de VM') -and $oldText.Contains('Patronen die naar de VM gingen') -and -not $oldText.Contains('| Patroon |')) "een image van voor #122: de uitkomst en de patronen, geen tabel`n$oldText"
        Assert-True ((@(Get-PlatformAclSectionLine -State $null) -join ' ').Contains('NIET gemeten: de meting is niet gedraaid')) 'zonder meting'

        $summary = [pscustomobject]@{ Ok = $true; Problem = ''; Counts = @{ '3076' = 0; '3077' = 0; '3089' = 0 }; Total = 0; Files = 0; Policies = @(); Rows = @(); RowsOmitted = 0; Expectations = @(); PathRuleEvents = 0; PathRuleWriteable = 0; PathRuleWriteableKnown = 0 }
        $result = [pscustomobject]@{ Index = 2; Gallery = 'gal-a'; Region = 'westeurope'; Evidence = [pscustomobject]@{ Summary = 'x'; Lines = @(); Blocks = $summary }; PlatformAcl = $old }
        $lines = @(Get-PlatformSectionLine -Result $result)
        $both = $lines -join "`n"
        Assert-Equal '#### Test-VM 2 (gallery gal-a, regio westeurope)' $lines[0] 'de kop per test-VM'
        Assert-True ($both.Contains('**Wat de toegestane lijst nog blokkeert (gebeurtenissen 3076 en 3077)**') -and $both.Contains('**Schrijfrechten op de platformpaden (ACL-meting)**') -and $both.IndexOf('Wat de toegestane lijst nog blokkeert') -lt $both.IndexOf('Schrijfrechten op de platformpaden')) 'beide delen, de blokkades eerst'
        Assert-Equal 0 @(Get-PlatformSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Evidence = $null; PlatformAcl = $null })).Count 'zonder beide geen sectie'
        $onlyAcl = (@(Get-PlatformSectionLine -Result ([pscustomobject]@{ Index = 1; Gallery = 'g'; Region = 'r'; Evidence = $null; PlatformAcl = $old })) -join "`n")
        Assert-True ($onlyAcl.Contains('NIET gelezen: het bewijs van de auditronde') -and $onlyAcl.Contains('Schrijfrechten op de platformpaden')) 'alleen de meting: het bewijs staat als NIET gelezen'
    }
}
finally {
    Set-RunDeadline -Utc $null
    Remove-TestWorkspace -Path $work
}

Write-TestSummary
