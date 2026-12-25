Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
. (Join-Path $PSScriptRoot 'Test-RuntimeContract.vm.ps1')

# De toets van RiseLaunch.psm1, de launcher van de aanvalstest (een proces starten als de tijdelijke student, zonder de Taakplanner), in Windows PowerShell 5.1.
# De omhulsels draaien met een nep van de native klasse (een object met een methode Start): zo is elke stap toetsbaar zonder gebruiker, zonder SYSTEM en zonder
# iets op de machine te wijzigen. De echte C# wordt gecompileerd en toegepast op een gebruiker die niet bestaat (LogonUser geeft dan fout 1326, zonder gevolgen): dat
# bewijst dat de bron compileert en dat de foutroute en het sluiten van handvatten kloppen. Een echt proces als een echte gebruiker starten kan alleen vanuit SYSTEM:
# dat doet live\Live-StudentLauncher.vm.ps1 op de wegwerp-runner.
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseVm.psm1')
Import-RuntimeModule -Path (Join-Path $script:RuntimeLib 'RiseLaunch.psm1')

$secret = 'Zq7!kP2#mW9@xR4_'
$hresult = { param([string] $Hex) [Convert]::ToInt64($Hex, 16) }

# Een nepproces met dezelfde leden als RiseStudentProcess (C#): Started, Stage, Error, ProcessId, LogonType, Logon, Profile, EnvBlock, Unload, Notes, ExitCodeKnown, ExitCode,
# HasExited(), Terminate() en Dispose(). Exited en ExitCode sturen de toets.
function New-FakeProcess {
    param(
        [bool] $Started = $true, [string] $Stage = '', [int] $Win32 = 0, [string] $LogonType = 'BATCH', [string] $Logon = 'BATCH:ok',
        [string] $Profile = 'loaded', [string] $EnvBlock = 'ok', [string] $Notes = '', [bool] $Exited = $false, [uint32] $ExitCode = 0, [bool] $ExitCodeKnown = $true,
        [string] $TokenInfo = 'sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0'
    )
    $process = [pscustomobject]@{
        Started = $Started; Stage = $Stage; Error = $Win32; ProcessId = 4242; LogonType = $LogonType; Logon = $Logon; Profile = $Profile; EnvBlock = $EnvBlock
        Unload = 'ok'; Notes = $Notes; ExitCodeKnown = $ExitCodeKnown; ExitCode = $ExitCode; Exited = $Exited; TerminateCalls = 0; Disposed = 0; TokenInfo = $TokenInfo
    }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name HasExited -Value { return [bool] $this.Exited }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name Terminate -Value {
        if ($this.Exited) { return $false }
        $this.TerminateCalls++
        $this.Exited = $true
        $this.ExitCode = [uint32] 1
        return $true
    }
    Add-Member -InputObject $process -MemberType ScriptMethod -Name Dispose -Value { $this.Disposed++ }
    return $process
}

# Een nep van RiseStudentLaunch: elke aanroep van Start noteert zijn argumenten en geeft het volgende proces van de lijst.
function New-FakeNative {
    param([object[]] $Processes)
    $native = [pscustomobject]@{ Calls = (New-Object System.Collections.Generic.List[object]); Queue = (New-Object System.Collections.Generic.Queue[object]) }
    foreach ($process in $Processes) { $native.Queue.Enqueue($process) }
    Add-Member -InputObject $native -MemberType ScriptMethod -Name Start -Value {
        param($User, $Domain, $Secret, $File, $Arguments, $Directory, $Types, $TimeoutMs)
        [void] $this.Calls.Add([pscustomobject]@{ User = $User; Domain = $Domain; Secret = $Secret; File = $File; Arguments = $Arguments; Directory = $Directory; Types = @($Types); TimeoutMs = $TimeoutMs })
        return $this.Queue.Dequeue()
    }
    return $native
}

function Start-Fake {
    param([string] $Name, $Native, [string] $User = 'rise-acc-1a2b3c4d')
    return (Start-RiseStudentProcess -Name $Name -Program 'C:\Windows\System32\hostname.exe' -Arguments '/x' -User $User -Password $secret -Native $Native)
}

Invoke-ImageTest -Name 'launcher: een Win32-foutcode wordt het HRESULT zoals de Taakplanner het gaf, zodat RiseVm.psm1 een poging leest zoals vroeger' -Action {
    foreach ($case in @(
            @{ Win32 = 1385; Hex = '80070569'; Launch = $true; Policy = $false },
            @{ Win32 = 1326; Hex = '8007052E'; Launch = $true; Policy = $false },
            @{ Win32 = 1260; Hex = '800704EC'; Launch = $true; Policy = $true },
            @{ Win32 = 577; Hex = '80070241'; Launch = $true; Policy = $true },
            @{ Win32 = 5; Hex = '80070005'; Launch = $true; Policy = $true },
            @{ Win32 = 2; Hex = '80070002'; Launch = $true; Policy = $false }
        )) {
        $code = ConvertTo-RiseLaunchCode -Win32Error $case.Win32
        Assert-True ($code -is [int64]) 'een int64: de vorm van een taakresultaat'
        Assert-Equal (& $hresult $case.Hex) $code ('foutcode ' + $case.Win32)
        Assert-Equal $case.Launch (Test-RiseLaunchFailure -Code $code) ('foutcode ' + $case.Win32 + ': het programma is niet gestart')
        Assert-Equal $case.Policy (Test-RisePolicyBlockCode -Code $code) ('foutcode ' + $case.Win32 + ': alleen 1260, 577 en 5 zijn een weigering van het beleid')
        Assert-True (-not (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = $code; TimedOut = $false }))) ('foutcode ' + $case.Win32 + ': geen gestart programma')
    }
    Assert-True ($null -eq (ConvertTo-RiseLaunchCode -Win32Error 0)) 'zonder foutcode is er geen code'
    Assert-True ($null -eq (ConvertTo-RiseLaunchCode -Win32Error 65536)) 'een waarde buiten Win32 is geen code'
    Assert-True ($null -eq (ConvertTo-RiseLaunchCode -Win32Error -5)) 'een negatieve waarde is geen code'
    Assert-True (-not (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = $null; TimedOut = $false }))) 'een poging zonder code is nooit gestart'
}

Invoke-ImageTest -Name 'launcher: een geslaagde start loopt van Running naar de afsluitcode (UInt32 als getal) en Close sluit alles een keer' -Action {
    Reset-RiseLaunchState
    $process = New-FakeProcess
    $native = New-FakeNative @($process)
    $summary = Start-Fake -Name 'a' -Native $native
    Assert-True $summary.Started 'gestart'
    Assert-Equal '' $summary.Stage 'geen mislukte stap'
    Assert-Equal 'BATCH' $summary.LogonType 'het aanmeldtype dat werkte'
    Assert-True ($null -eq $summary.Code) 'geen foutcode'
    Assert-Equal 1 $native.Calls.Count 'een aanroep van de native klasse'
    $call = $native.Calls[0]
    Assert-Equal 'rise-acc-1a2b3c4d' $call.User 'de gebruiker'
    Assert-Equal '.' $call.Domain 'het lokale domein'
    Assert-Equal $secret $call.Secret 'het wachtwoord gaat alleen naar de native klasse'
    Assert-Equal 'C:\Windows\System32\hostname.exe' $call.File 'het programma'
    Assert-Equal '/x' $call.Arguments 'de argumenten'
    Assert-Equal (Join-Path $env:SystemRoot 'System32') $call.Directory 'de werkmap is System32 (de standaard van de Taakplanner)'
    Assert-Equal '4,2' ($call.Types -join ',') 'eerst BATCH, dan INTERACTIVE'
    Assert-Equal 15000 $call.TimeoutMs 'de tijdlimiet van de aanmelding'
    $text = ($summary | ConvertTo-Json -Depth 4 -Compress)
    Assert-True (-not $text.Contains($secret)) 'het wachtwoord staat niet in de samenvatting'
    Assert-True ($summary.Note -cmatch '\Alogon=BATCH:ok profile=loaded env=ok pid=4242\z') ('de aantekening: ' + $summary.Note)
    Assert-Equal 'sess=0 il=medium elev=no grp=BATCH+LOCAL psess=0' $summary.TokenInfo 'het token van de student staat in de samenvatting (voor het logboek en de diagnose)'

    $info = Get-RiseStudentProcessInfo -Name 'a'
    Assert-Equal 'Running' $info.State 'het proces draait'
    Assert-Equal 267009L $info.LastResult 'zoals een taak die loopt'
    Assert-True ($info.LastRunTime -is [datetime]) 'de starttijd'
    $process.Exited = $true
    $process.ExitCode = [uint32] 42
    $info = Get-RiseStudentProcessInfo -Name 'a'
    Assert-Equal 'Ready' $info.State 'het proces is klaar'
    Assert-Equal 42L $info.LastResult 'de afsluitcode'
    Assert-True ($info.LastResult -is [int64]) 'als int64'
    $process.ExitCode = [uint32] 3221225794
    Assert-Equal 3221225794L (Get-RiseStudentProcessInfo -Name 'a').LastResult 'een UInt32 als 0xC0000142 blijft een positief getal'
    $process.ExitCodeKnown = $false
    Assert-True ($null -eq (Get-RiseStudentProcessInfo -Name 'a').LastResult) 'een onbekende afsluitcode is geen bewijs'

    Assert-Equal '' (Close-RiseStudentProcess -Name 'a') 'sluiten geeft niets terug als het ontladen van het profiel slaagde'
    Assert-Equal 1 $process.Disposed 'alles is een keer gesloten'
    Assert-Throws { Get-RiseStudentProcessInfo -Name 'a' } 'launch-unknown' 'na sluiten is het proces onbekend'
    Assert-Equal '' (Close-RiseStudentProcess -Name 'a') 'nog een keer sluiten is niets doen'
    Assert-Equal 1 $process.Disposed 'en sluit niets twee keer'
    Assert-Equal '' (Close-RiseStudentProcess -Name 'bestaat-niet') 'een onbekende naam is niets te doen'
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: aanmeldtypen: eerst BATCH en INTERACTIVE, na een geslaagde aanmelding alleen dat type; een mislukte aanmelding verandert niets' -Action {
    Reset-RiseLaunchState
    $failed = New-FakeProcess -Started $false -Stage 'logon' -Win32 1326 -LogonType '' -Logon 'BATCH:1326' -Profile '' -EnvBlock ''
    $interactive = New-FakeProcess -LogonType 'INTERACTIVE' -Logon 'BATCH:1385 INTERACTIVE:ok'
    $second = New-FakeProcess -LogonType 'INTERACTIVE' -Logon 'INTERACTIVE:ok'
    $native = New-FakeNative @($failed, $interactive, $second)
    [void] (Start-Fake -Name 'f' -Native $native)
    [void] (Start-Fake -Name 'i' -Native $native)
    Assert-Equal '4,2' ($native.Calls[0].Types -join ',') 'de eerste aanroep'
    Assert-Equal '4,2' ($native.Calls[1].Types -join ',') 'na een mislukte aanmelding blijft de volgorde zoals ze was'
    $summary = Start-Fake -Name 's' -Native $native
    Assert-Equal '2' ($native.Calls[2].Types -join ',') 'na een aanmelding met INTERACTIVE alleen dat type: BATCH is dan niet toegekend en hoeft niet opnieuw'
    Assert-Equal 'INTERACTIVE' $summary.LogonType 'het type staat in de samenvatting'
    foreach ($name in 'f', 'i', 's') { [void] (Close-RiseStudentProcess -Name $name) }
    Reset-RiseLaunchState
    $third = New-FakeNative @((New-FakeProcess))
    [void] (Start-Fake -Name 'r' -Native $third)
    Assert-Equal '4,2' ($third.Calls[0].Types -join ',') 'na een reset weer allebei'
    [void] (Close-RiseStudentProcess -Name 'r')
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: een mislukte stap is geen uitzondering maar een HRESULT; het object wordt toch gesloten en de aantekening noemt stap en foutcode' -Action {
    Reset-RiseLaunchState
    foreach ($case in @(
            @{ Stage = 'logon'; Error = 1385; Logon = 'BATCH:1385 INTERACTIVE:1385'; Hex = '80070569'; Note = 'logon=BATCH:1385 INTERACTIVE:1385 fail=logon:1385(0x569)' },
            @{ Stage = 'create'; Error = 1260; Logon = 'BATCH:ok'; Hex = '800704EC'; Note = 'fail=create:1260(0x4ec)' },
            @{ Stage = 'native'; Error = 0; Logon = ''; Hex = ''; Note = 'fail=native:0(0x0) note=DllNotFoundException: advapi32' }
        )) {
        $notes = ''
        if ($case.Stage -eq 'native') { $notes = 'DllNotFoundException: advapi32' }
        $process = New-FakeProcess -Started $false -Stage $case.Stage -Win32 $case.Error -LogonType '' -Logon $case.Logon -Profile '' -EnvBlock '' -Notes $notes
        $native = New-FakeNative @($process)
        $summary = Start-Fake -Name 'x' -Native $native
        Assert-True (-not $summary.Started) ($case.Stage + ': niet gestart')
        Assert-Equal $case.Stage $summary.Stage 'de stap'
        Assert-Equal $case.Error $summary.Error 'de Win32-foutcode'
        Assert-True ($summary.Note.Contains($case.Note)) ($case.Stage + ': de aantekening noemt de stap en de code: ' + $summary.Note)
        $info = Get-RiseStudentProcessInfo -Name 'x'
        Assert-Equal 'Ready' $info.State ($case.Stage + ': er draait niets')
        if ($case.Hex) { Assert-Equal (& $hresult $case.Hex) $info.LastResult ($case.Stage + ': het HRESULT van de stap') }
        else { Assert-True ($null -eq $info.LastResult) ($case.Stage + ': zonder Win32-foutcode is er geen resultaat (nooit blocked en nooit allowed)') }
        Assert-True ($info.LastRunTime -is [datetime]) 'de tijd van de poging, zodat een poging als gelopen telt'
        Stop-RiseStudentProcess -Name 'x'
        Assert-Equal 0 $process.TerminateCalls 'er is niets om te stoppen'
        [void] (Close-RiseStudentProcess -Name 'x')
        Assert-Equal 1 $process.Disposed ($case.Stage + ': het token en het profiel gaan toch dicht (Dispose)')
    }
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: Stop stopt een draaiend proces (resultaat 267014) en laat een proces dat klaar was zoals het was' -Action {
    Reset-RiseLaunchState
    $running = New-FakeProcess
    $done = New-FakeProcess -Exited $true -ExitCode 7
    $native = New-FakeNative @($running, $done)
    [void] (Start-Fake -Name 'r' -Native $native)
    [void] (Start-Fake -Name 'd' -Native $native)
    Stop-RiseStudentProcess -Name 'r'
    Assert-Equal 1 $running.TerminateCalls 'het draaiende proces is gestopt'
    $info = Get-RiseStudentProcessInfo -Name 'r'
    Assert-Equal 'Ready' $info.State 'daarna is het klaar'
    Assert-Equal 267014L $info.LastResult 'met het resultaat van een gestopte taak: nooit een afsluitcode van het programma zelf'
    Assert-True (Test-RiseLaunched -Run ([pscustomobject]@{ LastResult = $info.LastResult; TimedOut = $true })) 'een gestopt proces telt als gestart'
    Stop-RiseStudentProcess -Name 'd'
    Assert-Equal 7L (Get-RiseStudentProcessInfo -Name 'd').LastResult 'een proces dat al klaar was, houdt zijn afsluitcode'
    Stop-RiseStudentProcess -Name 'bestaat-niet'
    foreach ($name in 'r', 'd') { [void] (Close-RiseStudentProcess -Name $name) }
    Assert-Equal 1 $running.Disposed 'gesloten'
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: een naam die al in gebruik is, geeft launch-duplicate, en het ontladen van het profiel dat mislukt, komt in de aantekening van Close' -Action {
    Reset-RiseLaunchState
    $process = New-FakeProcess
    $native = New-FakeNative @($process, (New-FakeProcess))
    [void] (Start-Fake -Name 'dup' -Native $native)
    Assert-Throws { Start-Fake -Name 'dup' -Native $native } 'launch-duplicate' 'dezelfde naam twee keer'
    $process.Unload = 'failed:5'
    Assert-Equal 'unload=failed:5' (Close-RiseStudentProcess -Name 'dup') 'het mislukte ontladen staat in de aantekening'
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: de aantekening is korte ASCII, ook met een vreemde tekst van Windows' -Action {
    Reset-RiseLaunchState
    $process = New-FakeProcess -Started $false -Stage 'native' -Win32 0 -LogonType '' -Logon '' -Profile '' -EnvBlock '' -Notes ("Fout: tekst met " + [char] 233 + " en`r`nregeleinden " + ('x' * 400))
    $native = New-FakeNative @($process)
    $summary = Start-Fake -Name 'n' -Native $native
    Assert-True ($summary.Note.Length -le 200) ('hoogstens 200 tekens: ' + $summary.Note.Length)
    Assert-True ($summary.Note -cmatch '\A[\x20-\x7e]*\z') 'alleen ASCII, zonder regeleinden'
    [void] (Close-RiseStudentProcess -Name 'n')
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: Test-RiseLauncherAvailable meldt de taalmodus en bij een fout van Add-Type launcher-unavailable met de reden' -Action {
    $ok = Test-RiseLauncherAvailable -Compiler { } -LanguageMode 'FullLanguage'
    Assert-True $ok.Available 'bruikbaar'
    Assert-Equal 'ok' $ok.Code 'code'
    Assert-Equal 'language-mode=FullLanguage' $ok.Detail 'de taalmodus staat in de uitkomst'

    $blocked = Test-RiseLauncherAvailable -LanguageMode 'ConstrainedLanguage' -Compiler { throw 'Cannot add type. Definition of new types is not supported in this language mode.' }
    Assert-True (-not $blocked.Available) 'niet bruikbaar'
    Assert-Equal 'launcher-unavailable' $blocked.Code 'eigen code'
    Assert-True ($blocked.Detail.Contains('language-mode=ConstrainedLanguage') -and $blocked.Detail.Contains('add-type-failed: Cannot add type')) ('de reden: ' + $blocked.Detail)
    Assert-True (Test-RiseMatch $blocked.Code '\A[a-z0-9-]{1,48}\z') 'de code past op het patroon van een voorbereidingscode'

    $odd = Test-RiseLauncherAvailable -LanguageMode 'FullLanguage' -Compiler { throw ("De DLL is geblokkeerd door het beleid " + [char] 233 + "`r`nregel 2 " + ('y' * 400)) }
    Assert-True (-not $odd.Available) 'ook een geblokkeerde DLL'
    Assert-True ($odd.Detail.Length -le 200 -and $odd.Detail -cmatch '\A[\x20-\x7e]+\z') ('korte ASCII: ' + $odd.Detail)
    $mode = Test-RiseLauncherAvailable -Compiler { }
    Assert-True ($mode.Detail -cmatch '\Alanguage-mode=[A-Za-z]+\z') ('zonder opgegeven taalmodus leest het de echte: ' + $mode.Detail)
}

Invoke-ImageTest -Name 'launcher: het token van de student: DescribeToken beschrijft sessie, integriteit, verhoogd en groepen, een fout is een tekst en geen uitzondering, een nep zonder het veld geeft een lege tekst' -Action {
    Reset-RiseLaunchState
    $check = Test-RiseLauncherAvailable
    Assert-True $check.Available ('de bron compileert: ' + $check.Detail)
    # Het eigen token van deze test (een interactieve aanmelding of een dienst): de vorm, niet de waarden.
    $own = [RiseStudentLaunch]::DescribeToken([System.Security.Principal.WindowsIdentity]::GetCurrent().Token)
    Assert-True ($own -cmatch '\Asess=[0-9]+ il=(untrusted|low|medium|high|system|protected) elev=(yes|no) grp=(none|[A-Z]+(\+[A-Z]+)*)\z') ('de vorm van de beschrijving: ' + $own)
    Assert-True ($own -cmatch '\A[\x20-\x7e]+\z') 'ASCII'
    $groupText = [regex]::Match($own, 'grp=(\S+)').Groups[1].Value
    foreach ($name in @($groupText -split '\+' | Where-Object { $_ -ne 'none' })) { Assert-True (@('INTERACTIVE', 'BATCH', 'SERVICE', 'LOCAL', 'NETWORK') -contains $name) ('alleen bekende groepsnamen: ' + $name) }
    # Een ongeldig token geeft geen uitzondering: elk onderdeel een vraagteken.
    Assert-Equal 'sess=? il=? elev=? grp=?' ([RiseStudentLaunch]::DescribeToken([IntPtr]::Zero)) 'een token dat niet te lezen is'
    Assert-Equal 0 ([RiseStudentLaunch]::OpenHandles) 'het lezen van een token laat geen handvat open'

    # Een nep zonder het veld TokenInfo (een ander soort proces): een lege tekst, geen fout.
    $bare = [pscustomobject]@{ Started = $true; Stage = ''; Error = 0; ProcessId = 1; LogonType = 'BATCH'; Logon = 'BATCH:ok'; Profile = 'loaded'; EnvBlock = 'ok'; Unload = 'ok'; Notes = ''; ExitCodeKnown = $true; ExitCode = [uint32] 0; Exited = $false }
    Add-Member -InputObject $bare -MemberType ScriptMethod -Name HasExited -Value { return $false }
    Add-Member -InputObject $bare -MemberType ScriptMethod -Name Terminate -Value { return $false }
    Add-Member -InputObject $bare -MemberType ScriptMethod -Name Dispose -Value { }
    $summary = Start-Fake -Name 'bare' -Native (New-FakeNative @($bare))
    Assert-Equal '' $summary.TokenInfo 'zonder het veld een lege tekst'
    [void] (Close-RiseStudentProcess -Name 'bare')
    # Een lange of vreemde tekst wordt ingekort tot korte ASCII.
    $odd = New-FakeProcess -TokenInfo ('sess=0 ' + [char] 233 + ("`r`n" + ('x' * 300)))
    $oddSummary = Start-Fake -Name 'odd' -Native (New-FakeNative @($odd))
    Assert-True ($oddSummary.TokenInfo.Length -le 120 -and $oddSummary.TokenInfo -cmatch '\A[\x20-\x7e]+\z') ('korte ASCII: ' + $oddSummary.TokenInfo)
    [void] (Close-RiseStudentProcess -Name 'odd')
    Reset-RiseLaunchState
}

Invoke-ImageTest -Name 'launcher: de bron van de C# is ASCII, bouwt geen dynamische code en gebruikt het wachtwoord alleen voor LogonUser' -Action {
    $source = Get-RiseLauncherSource
    Assert-True ($source.Length -gt 3000) 'de bron'
    Assert-True ($source -cmatch '\A[\x09\x0a\x0d\x20-\x7e]+\z') 'alleen ASCII'
    Assert-True ($source -notmatch '(?i)Reflection\.Emit|DefineDynamic|Assembly\.Load') 'geen dynamische code'
    foreach ($needle in 'LogonUser(', 'LoadUserProfile(', 'CreateEnvironmentBlock(', 'CreateProcessAsUser(', 'startup.lpDesktop = ""', 'TerminateProcess(', 'ErrorLogonTypeNotGranted = 1385', 'DescribeToken(', 'GetTokenInformation(', 'ProcessIdToSessionId(') {
        Assert-True ($source.Contains($needle)) "de bron bevat $needle"
    }
    Assert-True ($source -notmatch '\+\s*secret\b|Append\(secret|\bsecret\s*\+|Secret\s*\+|\+\s*Secret\b') 'het wachtwoord komt in geen enkele tekst terecht'
    Assert-True ($source -notmatch '(?i)Console\.|File\.|Log\(') 'de klasse schrijft niets weg'
}

Invoke-ImageTest -Name 'launcher: de C# compileert met Add-Type; een aanmelding met een onbekende gebruiker geeft stap logon en fout 1326 (geen terugval) en laat geen handvatten open' -Action {
    Reset-RiseLaunchState
    $check = Test-RiseLauncherAvailable
    Assert-True $check.Available ('de bron compileert: ' + $check.Detail)
    Assert-True ($null -ne ('RiseStudentLaunch' -as [type])) 'het type bestaat'
    Assert-Equal 0 ([RiseStudentLaunch]::OpenHandles) 'geen open handvatten'
    $user = 'rise-nobody-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $system32 = Join-Path $env:SystemRoot 'System32'
    $direct = [RiseStudentLaunch]::Start($user, '.', 'geen-wachtwoord', (Join-Path $system32 'hostname.exe'), '', $system32, [int[]] @(4, 2), 15000)
    try {
        Assert-True (-not $direct.Started) 'er is geen proces'
        Assert-Equal 'logon' $direct.Stage 'de stap die mislukte'
        Assert-Equal 1326 $direct.Error 'ERROR_LOGON_FAILURE: de gebruiker bestaat niet'
        Assert-Equal 'BATCH:1326' $direct.Logon 'alleen fout 1385 leidt naar het volgende aanmeldtype: bij 1326 geen tweede poging'
        Assert-Equal 0 $direct.ProcessId 'geen proces-ID'
        Assert-True (-not $direct.HasExited()) 'zonder proces is er niets geeindigd'
        Assert-True (-not $direct.Terminate()) 'en niets te stoppen'
    }
    finally {
        $direct.Dispose()
        $direct.Dispose()
    }
    Assert-Equal 0 ([RiseStudentLaunch]::OpenHandles) 'na Dispose (twee keer) geen open handvatten'

    $summary = Start-RiseStudentProcess -Name 'echt' -Program (Join-Path $system32 'hostname.exe') -User $user -Password 'geen-wachtwoord'
    Assert-True (-not $summary.Started) 'via het omhulsel: niet gestart'
    Assert-Equal 'logon' $summary.Stage 'stap logon'
    Assert-Equal (& $hresult '8007052E') $summary.Code 'het HRESULT van fout 1326'
    Assert-True ($summary.Note -cmatch 'fail=logon:1326\(0x52e\)') ('de aantekening: ' + $summary.Note)
    Assert-True (-not (($summary | ConvertTo-Json -Compress).Contains('geen-wachtwoord'))) 'het wachtwoord staat niet in de samenvatting'
    $info = Get-RiseStudentProcessInfo -Name 'echt'
    Assert-Equal (& $hresult '8007052E') $info.LastResult 'het resultaat zoals de preflight van acceptance.ps1 het leest'
    [void] (Close-RiseStudentProcess -Name 'echt')
    Assert-Equal 0 ([RiseStudentLaunch]::OpenHandles) 'geen open handvatten na Close'
    Reset-RiseLaunchState
}

Write-TestSummary
