# RiseLaunch.psm1 - een proces starten als de tijdelijke student, vanuit SYSTEM en zonder de Taakplanner. Alleen voor acceptance.ps1 (de
# aanvalstest op een TEST-VM); behalve Build-LaunchHelper.ps1, dat er alleen de bron van de klassen uit leest, laadt geen ander script van de VM deze module (de contracttest bewaakt dat).
# Windows PowerShell 5.1, alleen ASCII.
#
# Waarom. Gemeten op een kale Azure-VM met Windows 11 (de controlerun van de sysprep-strategie): een taak van de Taakplanner onder een
# NIEUW lokaal account startte nooit een proces (de taak was 'launched', er kwamen drie aanmeldingen van type 4 en er was geen proces),
# terwijl LogonUser, LoadUserProfile en CreateProcessAsUser vanuit SYSTEM wel een proces startten. Dit is dezelfde route als de strategie
# StartProcess van image/build/vm/Prepare-Capture.ps1, voor een standaardgebruiker in plaats van een beheerder. Learn
# (CreateProcessWithLogonW, Remarks): Start-Process -Credential en runas werken niet vanuit LocalSystem en Secondary Logon blijft uit.
#
# Hoe. LogonUser (eerst BATCH, bij fout 1385 'aanmeldtype niet toegekend' INTERACTIVE), LoadUserProfile (maakt het profiel van een
# nieuw account), CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop, zoals StartProcess. De C# staat hieronder
# en wordt met Add-Type gecompileerd (CodeDom en csc.exe, geen Reflection.Emit). Dat werkt alleen in de taalmodus FullLanguage en zolang
# applicatiecontrole de gecompileerde DLL toestaat: in de auditronde is dat zo, onder een GEHANDHAAFDE applicatiecontrole niet
# (Constrained Language Mode; een DLL uit %TEMP% wordt geblokkeerd). Test-RiseLauncherAvailable meldt dat als launcher-unavailable.
#
# De hulp-exe. Voor de gehandhaafde ronde staat dezelfde C# als programma naast de RISE-shell: C:\RISE\bin\RiseLaunchHelper.exe (bron
# image/payload/src/RiseLaunchHelper.cs plus de klassen hieronder; Build-LaunchHelper.ps1 compileert hem, Build-Policy.ps1 zet hem op hash op de
# toegestane lijst). Kan Add-Type niet en bestaat de exe, dan kiest Test-RiseLauncherAvailable (Mode auto) die route: SYSTEM start per
# student-proces een exe die LogonUser, LoadUserProfile en CreateProcessAsUser doet en praat met deze module via bestanden in een map van SYSTEM en
# beheerders alleen (C:\RISE\run\launch\<id>: request.txt, status.txt, stop.flag, close.flag). Het wachtwoord gaat alleen via de omgeving van de
# exe, nooit via een bestand of de opdrachtregel. De functies hieronder geven in beide routes dezelfde uitkomsten (Started, Stage, Error, Code, het
# HRESULT, de afsluitcode, 267009 en 267014). Gemeten onder een gehandhaafde applicatiecontrole op een echte VM: NIET GEMETEN.
#
# Wat een poging oplevert, staat in een record per naam: het wachtwoord staat er nooit in en in geen enkele tekst die deze module geeft.

Set-StrictMode -Version Latest

$script:RiseLaunches = @{}
# De aanmeldtypen in volgorde: 4 is BATCH, 2 is INTERACTIVE. Na een eerste geslaagde aanmelding blijft alleen dat type over.
$script:RiseLaunchLogonTypes = @(4, 2)
$script:RiseLaunchTypeNumber = @{ BATCH = 4; INTERACTIVE = 2 }
# De route van de launcher, bepaald door Test-RiseLauncherAvailable: '' (nog niet bepaald: Add-Type zoals vroeger), 'native' (Add-Type) of 'helper' (RiseLaunchHelper.exe).
$script:RiseLauncherActive = ''
# Voor de tests: een ander pad van de exe en een andere map voor de uitwisselmappen (leeg: naast de map met deze module, zie Get-RiseLaunchHelperPath).
$script:RiseLaunchHelperOverride = ''
$script:RiseLaunchRunRootOverride = ''
$script:RiseLaunchModuleDirectory = ''
if ($null -ne $PSScriptRoot) { $script:RiseLaunchModuleDirectory = [string] $PSScriptRoot }
# Voor de tests: een vervanger per hulpfunctie van de exe-route (zie $script:RiseLaunchDefaultHooks). Reset-RiseLaunchState wist ze.
$script:RiseLaunchHooks = @{}

$script:RiseLaunchSource = @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// Een proces dat RiseStudentLaunch.Start als een ander lokaal account startte, met alles wat eraan hangt: het proceshandvat, het token van de
// aanmelding en het geladen profiel. Dispose sluit alles. Een mislukte start geeft toch een object: Started is dan false, Stage zegt welke stap
// mislukte (logon, create of native) en Error is de Win32-foutcode van die stap.
public sealed class RiseStudentProcess : IDisposable
{
    internal IntPtr process;
    internal IntPtr token;
    internal IntPtr profile;
    internal bool profileLoaded;
    bool exited;
    bool known;
    uint code;
    bool disposed;
    public bool Started;
    public string Stage = "";
    public int Error;
    public int ProcessId;
    public string LogonType = "";
    public string Logon = "";
    public string Profile = "";
    public string EnvBlock = "";
    public string Unload = "";
    public string Notes = "";
    // Het token waarmee het proces draait, kort: de sessie, het integriteitsniveau, of het verhoogd is en welke van de groepen INTERACTIVE, BATCH, SERVICE, LOCAL en NETWORK erin zitten
    // (zie RiseStudentLaunch.DescribeToken). Bij een gestart proces staat de sessie van het proces er ook bij (psess).
    public string TokenInfo = "";

    public bool ExitCodeKnown { get { return known; } }
    public uint ExitCode { get { return code; } }

    public bool HasExited()
    {
        if (exited) { return true; }
        if (process == IntPtr.Zero) { return false; }
        if (RiseStudentLaunch.WaitForSingleObject(process, 0) != 0) { return false; }
        uint value;
        if (RiseStudentLaunch.GetExitCodeProcess(process, out value)) { code = value; known = true; }
        exited = true;
        return true;
    }

    // Stopt het proces als het nog draait. True als het door deze aanroep is gestopt.
    public bool Terminate()
    {
        if (process == IntPtr.Zero || HasExited()) { return false; }
        bool ok = RiseStudentLaunch.TerminateProcess(process, 1);
        RiseStudentLaunch.WaitForSingleObject(process, 3000);
        HasExited();
        return ok;
    }

    public void Dispose()
    {
        if (disposed) { return; }
        disposed = true;
        HasExited();
        RiseStudentLaunch.Release(ref process);
        RiseStudentLaunch.UnloadProfile(this);
        RiseStudentLaunch.Release(ref token);
    }
}

public static class RiseStudentLaunch
{
    const int ErrorLogonTypeNotGranted = 1385;
    const int ErrorTimeout = 1460;
    const uint CreateUnicodeEnvironment = 0x00000400;
    const uint CreateNoWindow = 0x08000000;

    static int open;

    // Het aantal handvatten en omgevingsblokken dat deze klasse nog open heeft (na Dispose van alle processen 0).
    public static int OpenHandles { get { return Thread.VolatileRead(ref open); } }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROFILEINFO
    {
        public int dwSize;
        public int dwFlags;
        public string lpUserName;
        public string lpProfilePath;
        public string lpDefaultPath;
        public string lpServerName;
        public string lpPolicyPath;
        public IntPtr hProfile;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LogonUser(string user, string domain, string secret, int type, int provider, out IntPtr token);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("userenv.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LoadUserProfile(IntPtr token, ref PROFILEINFO info);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool UnloadUserProfile(IntPtr token, IntPtr profile);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessAsUser(IntPtr token, string application, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref STARTUPINFO startup, out PROCESS_INFORMATION information);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool GetExitCodeProcess(IntPtr process, out uint code);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool TerminateProcess(IntPtr process, uint exitCode);

    const int TokenGroupsClass = 2;
    const int TokenSessionIdClass = 12;
    const int TokenElevationClass = 20;
    const int TokenIntegrityLevelClass = 25;
    const uint GroupEnabled = 0x00000004;

    [StructLayout(LayoutKind.Sequential)]
    struct SID_AND_ATTRIBUTES
    {
        public IntPtr Sid;
        public uint Attributes;
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int informationClass, IntPtr information, int length, out int returned);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ProcessIdToSessionId(int processId, out int sessionId);

    // Leest een soort informatie uit een token in een buffer die de aanroeper met FreeHGlobal vrijgeeft. IntPtr.Zero als dat niet lukt.
    static IntPtr ReadToken(IntPtr token, int informationClass)
    {
        int needed;
        GetTokenInformation(token, informationClass, IntPtr.Zero, 0, out needed);
        if (needed <= 0) { return IntPtr.Zero; }
        IntPtr buffer = Marshal.AllocHGlobal(needed);
        int returned;
        if (!GetTokenInformation(token, informationClass, buffer, needed, out returned))
        {
            Marshal.FreeHGlobal(buffer);
            return IntPtr.Zero;
        }
        return buffer;
    }

    static string IntegrityName(int rid)
    {
        if (rid < 4096) { return "untrusted"; }
        if (rid < 8192) { return "low"; }
        if (rid < 12288) { return "medium"; }
        if (rid < 16384) { return "high"; }
        if (rid < 20480) { return "system"; }
        return "protected";
    }

    static void AppendGroup(StringBuilder names, bool present, string name)
    {
        if (!present) { return; }
        if (names.Length > 0) { names.Append('+'); }
        names.Append(name);
    }

    // De groepen die aan staan in het token, voor zover het er een van deze vijf is: INTERACTIVE (S-1-5-4), BATCH (S-1-5-3), SERVICE (S-1-5-6), LOCAL (S-1-2-0) en NETWORK (S-1-5-2).
    static string GroupNames(IntPtr token)
    {
        IntPtr buffer = ReadToken(token, TokenGroupsClass);
        if (buffer == IntPtr.Zero) { return "?"; }
        try
        {
            int count = Marshal.ReadInt32(buffer);
            int size = Marshal.SizeOf(typeof(SID_AND_ATTRIBUTES));
            IntPtr first = IntPtr.Add(buffer, IntPtr.Size);
            bool interactive = false;
            bool batch = false;
            bool service = false;
            bool local = false;
            bool network = false;
            for (int i = 0; i < count; i++)
            {
                SID_AND_ATTRIBUTES item = (SID_AND_ATTRIBUTES)Marshal.PtrToStructure(IntPtr.Add(first, i * size), typeof(SID_AND_ATTRIBUTES));
                if ((item.Attributes & GroupEnabled) == 0) { continue; }
                string sid = new System.Security.Principal.SecurityIdentifier(item.Sid).Value;
                if (sid == "S-1-5-4") { interactive = true; }
                else if (sid == "S-1-5-3") { batch = true; }
                else if (sid == "S-1-5-6") { service = true; }
                else if (sid == "S-1-2-0") { local = true; }
                else if (sid == "S-1-5-2") { network = true; }
            }
            StringBuilder names = new StringBuilder();
            AppendGroup(names, interactive, "INTERACTIVE");
            AppendGroup(names, batch, "BATCH");
            AppendGroup(names, service, "SERVICE");
            AppendGroup(names, local, "LOCAL");
            AppendGroup(names, network, "NETWORK");
            return names.Length == 0 ? "none" : names.ToString();
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    // Een korte beschrijving van een token voor de diagnose: de sessie (sess), het integriteitsniveau (il), of het token verhoogd is (elev) en de groepen (grp). Een fout is geen
    // uitzondering maar een tekst die met token-error begint. Alleen lezen: er verandert niets aan het token.
    public static string DescribeToken(IntPtr token)
    {
        try
        {
            StringBuilder text = new StringBuilder();
            IntPtr buffer = ReadToken(token, TokenSessionIdClass);
            if (buffer != IntPtr.Zero)
            {
                try { text.Append("sess=").Append(Marshal.ReadInt32(buffer)); }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            else { text.Append("sess=?"); }

            string level = "?";
            buffer = ReadToken(token, TokenIntegrityLevelClass);
            if (buffer != IntPtr.Zero)
            {
                try
                {
                    string sidText = new System.Security.Principal.SecurityIdentifier(Marshal.ReadIntPtr(buffer)).Value;
                    int dash = sidText.LastIndexOf('-');
                    int rid;
                    if (dash >= 0 && int.TryParse(sidText.Substring(dash + 1), out rid)) { level = IntegrityName(rid); }
                }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            text.Append(" il=").Append(level);

            string elevated = "?";
            buffer = ReadToken(token, TokenElevationClass);
            if (buffer != IntPtr.Zero)
            {
                try { elevated = Marshal.ReadInt32(buffer) != 0 ? "yes" : "no"; }
                finally { Marshal.FreeHGlobal(buffer); }
            }
            text.Append(" elev=").Append(elevated);
            text.Append(" grp=").Append(GroupNames(token));
            return text.ToString();
        }
        catch (Exception e)
        {
            return "token-error:" + e.GetType().Name;
        }
    }

    static string TypeName(int type)
    {
        if (type == 4) { return "BATCH"; }
        if (type == 2) { return "INTERACTIVE"; }
        if (type == 3) { return "NETWORK"; }
        return "TYPE" + type;
    }

    internal static void Release(ref IntPtr handle)
    {
        if (handle == IntPtr.Zero) { return; }
        CloseHandle(handle);
        Interlocked.Decrement(ref open);
        handle = IntPtr.Zero;
    }

    internal static void UnloadProfile(RiseStudentProcess item)
    {
        if (!item.profileLoaded) { return; }
        item.profileLoaded = false;
        if (UnloadUserProfile(item.token, item.profile)) { item.Unload = "ok"; }
        else { item.Unload = "failed:" + Marshal.GetLastWin32Error(); }
    }

    // Een LogonUser in een eigen thread met een tijdlimiet: een aanmelding die hangt, mag het script niet laten hangen. Na een time-out blijft de thread
    // achter en sluit hij zijn token zelf als de aanmelding later toch slaagt.
    sealed class LogonJob
    {
        public string User;
        public string Domain;
        public string Secret;
        public int Type;
        public IntPtr Token;
        public int Error;
        public long Ms;
        public bool Done;
        public bool Abandoned;

        public void Run()
        {
            Stopwatch watch = Stopwatch.StartNew();
            IntPtr handle;
            bool ok = LogonUser(User, Domain, Secret, Type, 0, out handle);
            int error = ok ? 0 : Marshal.GetLastWin32Error();
            watch.Stop();
            lock (this)
            {
                Ms = watch.ElapsedMilliseconds;
                Error = error;
                Done = true;
                if (ok && Abandoned) { CloseHandle(handle); }
                else if (ok) { Token = handle; }
            }
        }
    }

    static IntPtr Logon(string user, string domain, string secret, int type, int timeoutMs, out int error)
    {
        LogonJob job = new LogonJob();
        job.User = user;
        job.Domain = domain;
        job.Secret = secret;
        job.Type = type;
        Thread thread = new Thread(job.Run);
        thread.IsBackground = true;
        thread.Start();
        thread.Join(timeoutMs);
        lock (job)
        {
            if (!job.Done)
            {
                job.Abandoned = true;
                error = ErrorTimeout;
                return IntPtr.Zero;
            }
            error = job.Error;
            if (job.Token != IntPtr.Zero) { Interlocked.Increment(ref open); }
            return job.Token;
        }
    }

    // Start een programma als een ander lokaal account: LogonUser met de aanmeldtypen in volgorde (alleen fout 1385 leidt naar het volgende type), LoadUserProfile,
    // CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop (het systeem maakt dan een window station en desktop voor de aanmelding). De opdrachtregel is
    // het pad tussen aanhalingstekens plus de argumenten; lpApplicationName blijft leeg, zodat Windows een .bat of .cmd zelf met cmd.exe start. Een fout wordt geen
    // uitzondering: het resultaat zegt welke stap mislukte (Stage) en met welke Win32-foutcode (Error). De aanroeper roept altijd Dispose aan.
    public static RiseStudentProcess Start(string user, string domain, string secret, string file, string arguments, string directory, int[] logonTypes, int timeoutMs)
    {
        RiseStudentProcess result = new RiseStudentProcess();
        IntPtr environment = IntPtr.Zero;
        try
        {
            StringBuilder logon = new StringBuilder();
            IntPtr token = IntPtr.Zero;
            int lastError = 0;
            for (int i = 0; i < logonTypes.Length && token == IntPtr.Zero; i++)
            {
                int error;
                IntPtr handle = Logon(user, domain, secret, logonTypes[i], timeoutMs, out error);
                if (logon.Length > 0) { logon.Append(' '); }
                if (handle != IntPtr.Zero)
                {
                    token = handle;
                    result.LogonType = TypeName(logonTypes[i]);
                    logon.Append(result.LogonType).Append(":ok");
                }
                else
                {
                    lastError = error;
                    logon.Append(TypeName(logonTypes[i])).Append(':').Append(error);
                    if (error != ErrorLogonTypeNotGranted) { break; }
                }
            }
            result.Logon = logon.ToString();
            if (token == IntPtr.Zero)
            {
                result.Stage = "logon";
                result.Error = lastError;
                return result;
            }
            result.token = token;
            result.TokenInfo = DescribeToken(token);

            PROFILEINFO info = new PROFILEINFO();
            info.dwSize = Marshal.SizeOf(typeof(PROFILEINFO));
            info.dwFlags = 1;
            info.lpUserName = user;
            if (LoadUserProfile(token, ref info))
            {
                result.profile = info.hProfile;
                result.profileLoaded = true;
                result.Profile = "loaded";
            }
            else
            {
                result.Profile = "failed:" + Marshal.GetLastWin32Error();
            }

            if (CreateEnvironmentBlock(out environment, token, false))
            {
                Interlocked.Increment(ref open);
                result.EnvBlock = "ok";
            }
            else
            {
                result.EnvBlock = "failed:" + Marshal.GetLastWin32Error();
                environment = IntPtr.Zero;
            }

            string line = "\"" + file + "\"";
            if (!string.IsNullOrEmpty(arguments)) { line = line + " " + arguments; }
            STARTUPINFO startup = new STARTUPINFO();
            startup.cb = Marshal.SizeOf(typeof(STARTUPINFO));
            startup.lpDesktop = "";
            startup.dwFlags = 1;
            startup.wShowWindow = 0;
            uint flags = CreateNoWindow;
            if (environment != IntPtr.Zero) { flags = flags | CreateUnicodeEnvironment; }
            string folder = string.IsNullOrEmpty(directory) ? null : directory;
            PROCESS_INFORMATION information;
            if (!CreateProcessAsUser(token, null, new StringBuilder(line), IntPtr.Zero, IntPtr.Zero, false, flags, environment, folder, ref startup, out information))
            {
                result.Stage = "create";
                result.Error = Marshal.GetLastWin32Error();
                return result;
            }
            Interlocked.Increment(ref open);
            IntPtr thread = information.hThread;
            if (thread != IntPtr.Zero) { Interlocked.Increment(ref open); Release(ref thread); }
            result.process = information.hProcess;
            result.ProcessId = information.dwProcessId;
            result.Started = true;
            int processSession;
            if (ProcessIdToSessionId(information.dwProcessId, out processSession)) { result.TokenInfo = result.TokenInfo + " psess=" + processSession; }
            return result;
        }
        catch (Exception e)
        {
            result.Started = false;
            result.Stage = "native";
            result.Error = 0;
            result.Notes = e.GetType().Name + ": " + e.Message;
            return result;
        }
        finally
        {
            if (environment != IntPtr.Zero)
            {
                DestroyEnvironmentBlock(environment);
                Interlocked.Decrement(ref open);
            }
        }
    }
}
'@

function Get-RiseLauncherSource {
    [CmdletBinding()]
    param()
    return $script:RiseLaunchSource
}

# Een korte ASCII-tekst voor een melding: geen regeleinden, hoogstens MaxLength tekens.
function ConvertTo-RiseLaunchText {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text, [int] $MaxLength = 160)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = ($Text -replace '[\r\n\t]+', ' ') -replace '[^\x20-\x7E]', '?'
    $clean = ($clean -replace '\s{2,}', ' ').Trim()
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength) }
    return $clean
}

# Het resultaat van een mislukte stap als HRESULT zoals de Taakplanner het gaf (0x8007 plus de Win32-foutcode): acceptance.ps1 en
# RiseVm.psm1 (Test-RiseLaunchFailure, Test-RisePolicyBlockCode) lezen een poging dan zoals vroeger. Zonder Win32-foutcode (0 of een
# waarde boven 65535) is er geen code: $null, en een poging zonder code is nooit blocked en nooit allowed.
function ConvertTo-RiseLaunchCode {
    [CmdletBinding()]
    param([int] $Win32Error)
    if ($Win32Error -lt 1 -or $Win32Error -gt 65535) { return $null }
    return ([int64] 2147942400L + [int64] $Win32Error)
}

# Bepaalt de route van de launcher en meldt of die bruikbaar is. Mode auto (de standaard) compileert de C# een keer per proces (Add-Type); lukt dat niet en bestaat de
# hulp-exe en geeft zijn zelftest 0, dan wordt de exe de route. Mode native is alleen Add-Type (zoals vroeger) en Mode helper alleen de exe (acceptance.ps1 -Launcher helper:
# de exe ook in een auditronde meten). Available false betekent dat acceptance.ps1 met de code launcher-unavailable stopt voor er iets wordt gewijzigd. Detail noemt de taalmodus
# en bij de exe de route en de eerste twaalf tekens van zijn SHA-256, en bij een fout wat Add-Type zei (zonder het wachtwoord: er is er nog geen). Compiler, LanguageMode en
# HelperPath zijn voor de tests.
function Test-RiseLauncherAvailable {
    [CmdletBinding()]
    param(
        [AllowNull()][scriptblock] $Compiler,
        [AllowNull()][AllowEmptyString()][string] $LanguageMode,
        [ValidateSet('auto', 'native', 'helper')][string] $Mode = 'auto',
        [AllowNull()][AllowEmptyString()][string] $HelperPath
    )
    if ([string]::IsNullOrEmpty($LanguageMode)) {
        try { $LanguageMode = [string] $ExecutionContext.SessionState.LanguageMode } catch { $LanguageMode = 'unknown' }
    }
    if (-not [string]::IsNullOrEmpty($HelperPath)) { $script:RiseLaunchHelperOverride = $HelperPath }
    $script:RiseLauncherActive = ''
    $prefix = 'language-mode=' + $LanguageMode
    $addType = ''
    if ($Mode -ne 'helper') {
        if ($null -eq $Compiler) {
            $Compiler = {
                if (-not ('RiseStudentLaunch' -as [type])) { Add-Type -TypeDefinition $script:RiseLaunchSource -Language CSharp -ErrorAction Stop }
            }
        }
        $compiled = $false
        try {
            & $Compiler
            $compiled = $true
        }
        catch {
            $addType = [string] $_.Exception.Message
        }
        if ($compiled) {
            $script:RiseLauncherActive = 'native'
            return [pscustomobject]@{ Available = $true; Code = 'ok'; Detail = $prefix }
        }
        if ($Mode -eq 'native') {
            $detail = $prefix + '; add-type-failed: ' + (ConvertTo-RiseLaunchText -Text $addType -MaxLength 140)
            return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = $detail }
        }
    }
    $helper = Get-RiseLaunchHelperPath
    $addTypeText = ''
    if ($addType) { $addTypeText = '; add-type-failed: ' + (ConvertTo-RiseLaunchText -Text $addType -MaxLength 100) }
    if (-not (Test-Path -LiteralPath $helper -PathType Leaf)) {
        $missing = $prefix
        if ($addType) { $missing = $missing + '; add-type-failed: ' + (ConvertTo-RiseLaunchText -Text $addType -MaxLength 120) }
        if ($Mode -eq 'helper') { $missing = $missing + '; launcher=helper' }
        $missing = $missing + '; helper=missing'
        return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = (ConvertTo-RiseLaunchText -Text $missing -MaxLength 200) }
    }
    $hash = 'unreadable'
    try { $hash = ([string] (Get-FileHash -LiteralPath $helper -Algorithm SHA256 -ErrorAction Stop).Hash).ToLowerInvariant().Substring(0, 12) } catch { $hash = 'unreadable' }
    $selftest = 'ok'
    try { $selftest = [string] (Invoke-LaunchHook -Name 'SelfTest' -Arguments @($helper)) }
    catch { $selftest = 'start-failed: ' + (ConvertTo-RiseLaunchText -Text ([string] $_.Exception.Message) -MaxLength 80) }
    $head = $prefix + '; launcher=helper; helper=' + $hash
    if ($selftest -ne 'ok') {
        $failed = $head + '; selftest-failed: ' + (ConvertTo-RiseLaunchText -Text $selftest -MaxLength 80) + $addTypeText
        return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = (ConvertTo-RiseLaunchText -Text $failed -MaxLength 200) }
    }
    $script:RiseLauncherActive = 'helper'
    $tail = $addTypeText
    if ($Mode -eq 'helper') { $tail = '; forced' }
    return [pscustomobject]@{ Available = $true; Code = 'ok'; Detail = (ConvertTo-RiseLaunchText -Text ($head + $tail) -MaxLength 200) }
}

# De route die Test-RiseLauncherAvailable koos: 'native', 'helper' of '' (nog niet bepaald).
function Get-RiseLauncherMode {
    [CmdletBinding()]
    param()
    return $script:RiseLauncherActive
}

# De aantekeningen van een start voor het logboek en de diagnose: de aanmeldtypen met hun uitkomst, het profiel, de omgeving, het proces en bij een fout de
# stap en de Win32-foutcode (decimaal en hex). Nooit het wachtwoord.
function Get-RiseLaunchNote {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Process)
    $parts = New-Object System.Collections.Generic.List[string]
    if ($Process.Logon) { [void] $parts.Add('logon=' + $Process.Logon) }
    if ($Process.Profile) { [void] $parts.Add('profile=' + $Process.Profile) }
    if ($Process.EnvBlock) { [void] $parts.Add('env=' + $Process.EnvBlock) }
    if ($Process.Started) { [void] $parts.Add('pid=' + $Process.ProcessId) }
    if ($Process.Stage) { [void] $parts.Add('fail=' + $Process.Stage + ':' + $Process.Error + '(0x' + ([int] $Process.Error).ToString('x') + ')') }
    if ($Process.Notes) { [void] $parts.Add('note=' + $Process.Notes) }
    return (ConvertTo-RiseLaunchText -Text ($parts -join ' ') -MaxLength 200)
}

function Split-RiseLaunchAccount {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $index = $Name.IndexOf('\')
    if ($index -lt 0) { return [pscustomobject]@{ User = $Name; Domain = '.' } }
    return [pscustomobject]@{ User = $Name.Substring($index + 1); Domain = $Name.Substring(0, $index) }
}

#region De hulp-exe (RiseLaunchHelper.exe)

# De hulpfuncties van de exe-route die iets met de machine doen, als vervangbare scriptblokken (voor de tests, zie Set-RiseLaunchHelperHook). Ze doen alleen wat hun naam zegt.
$script:RiseLaunchDefaultHooks = @{
    Sleep            = { param($Milliseconds) Start-Sleep -Milliseconds ([int] $Milliseconds) }
    UtcNow           = { [datetime]::UtcNow }
    # Het nummer en de starttijd (FILETIME) van dit proces: de exe stopt het student-proces als dit proces verdwijnt.
    ParentInfo       = {
        $self = Get-Process -Id $PID -ErrorAction Stop
        return [pscustomobject]@{ Id = [int] $PID; Start = [int64] $self.StartTime.ToFileTimeUtc() }
    }
    # Zoals Set-LockdownDirectoryAcl in image/build/vm/Lockdown.ps1: erfelijkheid uit, alleen SYSTEM en beheerders (volledig).
    ProtectDirectory = {
        param($Path)
        $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
        $propagation = [System.Security.AccessControl.PropagationFlags]::None
        $allow = [System.Security.AccessControl.AccessControlType]::Allow
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($text in 'S-1-5-18', 'S-1-5-32-544') {
            $sid = New-Object System.Security.Principal.SecurityIdentifier($text)
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inherit, $propagation, $allow)))
        }
        (New-Object System.IO.DirectoryInfo($Path)).SetAccessControl($acl)
    }
    # Start de exe verborgen en geeft zijn Process. Het wachtwoord gaat alleen via de omgevingsvariabele RISE_LAUNCH_SECRET en staat er alleen tijdens de start.
    StartHelper      = {
        param($Path, $Arguments, $Secret)
        $variable = 'Env:\RISE_LAUNCH_SECRET'
        Set-Item -LiteralPath $variable -Value $Secret
        try {
            $started = Start-Process -FilePath $Path -ArgumentList $Arguments -WindowStyle Hidden -PassThru -ErrorAction Stop
        }
        finally {
            Remove-Item -LiteralPath $variable -ErrorAction SilentlyContinue
        }
        $null = $started.Handle
        return $started
    }
    HelperExited     = { param($Handle) try { return [bool] $Handle.HasExited } catch { return $true } }
    HelperExitCode   = { param($Handle) try { return [int] $Handle.ExitCode } catch { return $null } }
    WaitHelper       = { param($Handle, $Milliseconds) try { return [bool] $Handle.WaitForExit([int] $Milliseconds) } catch { return $true } }
    StopHelper       = { param($Handle) try { $Handle.Kill() } catch { $null = $_ } }
    # Stopt een proces op nummer, alleen als de naam klopt (een hergebruikt nummer is een ander proces).
    KillProcess      = {
        param($ProcessId, $Name)
        $found = Get-Process -Id ([int] $ProcessId) -ErrorAction SilentlyContinue
        if ($null -ne $found -and [string] $found.ProcessName -ieq [string] $Name) { Stop-Process -Id ([int] $ProcessId) -Force -ErrorAction SilentlyContinue }
    }
    # RiseLaunchHelper.exe selftest: 0 als de exe onder het beleid draait en een aanroep van het platform lukt. Geeft ok of de reden.
    SelfTest         = {
        param($Path)
        $started = Start-Process -FilePath $Path -ArgumentList 'selftest' -WindowStyle Hidden -PassThru -ErrorAction Stop
        $null = $started.Handle
        if (-not $started.WaitForExit(30000)) {
            Stop-Process -Id $started.Id -Force -ErrorAction SilentlyContinue
            return 'timeout'
        }
        if ($started.ExitCode -ne 0) { return ('exit-' + $started.ExitCode) }
        return 'ok'
    }
}

# Roept een hulpfunctie van de exe-route aan: de vervanger van de test als er een is, anders de standaard.
function Invoke-LaunchHook {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name, [object[]] $Arguments = @())
    $hook = $null
    if ($script:RiseLaunchHooks.ContainsKey($Name)) { $hook = $script:RiseLaunchHooks[$Name] }
    if ($null -eq $hook) { $hook = $script:RiseLaunchDefaultHooks[$Name] }
    return (& $hook @Arguments)
}

# Voor de tests: vervangt een hulpfunctie van de exe-route. Reset-RiseLaunchState zet ze terug.
function Set-RiseLaunchHelperHook {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Sleep', 'UtcNow', 'ParentInfo', 'ProtectDirectory', 'StartHelper', 'HelperExited', 'HelperExitCode', 'WaitHelper', 'StopHelper', 'KillProcess', 'SelfTest')][string] $Name,
        [Parameter(Mandatory)][scriptblock] $Script
    )
    $script:RiseLaunchHooks[$Name] = $Script
}

# Voor de tests: een ander pad van de exe en een andere map voor de uitwisselmappen.
function Set-RiseLaunchHelperLocation {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $HelperPath, [AllowNull()][AllowEmptyString()][string] $RunRoot)
    if ($PSBoundParameters.ContainsKey('HelperPath')) { $script:RiseLaunchHelperOverride = [string] $HelperPath }
    if ($PSBoundParameters.ContainsKey('RunRoot')) { $script:RiseLaunchRunRootOverride = [string] $RunRoot }
}

# De map met de RISE-programma's is de map boven de map met deze module (C:\RISE\bin\lib, dus C:\RISE\bin) en de RISE-map de map daarboven.
function Get-LaunchRiseDirectory {
    [CmdletBinding()]
    param([ValidateSet('Bin', 'Root')][string] $Which)
    $bin = ''
    if (-not [string]::IsNullOrEmpty($script:RiseLaunchModuleDirectory)) { $bin = [string] (Split-Path -Parent $script:RiseLaunchModuleDirectory) }
    if ([string]::IsNullOrEmpty($bin)) { $bin = 'C:\RISE\bin' }
    if ($Which -eq 'Bin') { return $bin }
    $root = [string] (Split-Path -Parent $bin)
    if ([string]::IsNullOrEmpty($root)) { $root = 'C:\RISE' }
    return $root
}

# Het pad van de hulp-exe: C:\RISE\bin\RiseLaunchHelper.exe (naast de map lib met deze module).
function Get-RiseLaunchHelperPath {
    [CmdletBinding()]
    param()
    if (-not [string]::IsNullOrEmpty($script:RiseLaunchHelperOverride)) { return $script:RiseLaunchHelperOverride }
    return (Join-Path (Get-LaunchRiseDirectory -Which Bin) 'RiseLaunchHelper.exe')
}

# De map waarin elke start een eigen map krijgt: C:\RISE\run\launch.
function Get-RiseLaunchRunRoot {
    [CmdletBinding()]
    param()
    if (-not [string]::IsNullOrEmpty($script:RiseLaunchRunRootOverride)) { return $script:RiseLaunchRunRootOverride }
    return (Join-Path (Get-LaunchRiseDirectory -Which Root) 'run\launch')
}

# Het request van een start voor de exe (request.txt): een regel sleutel=waarde per veld. Een veld met een stuurteken (ook een regeleinde) is ongeldig: launch-request-invalid.
# Het wachtwoord staat er niet in.
function ConvertTo-RiseLaunchHelperRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $User,
        [Parameter(Mandatory)][string] $Domain,
        [Parameter(Mandatory)][string] $Program,
        [AllowEmptyString()][string] $Arguments = '',
        [AllowEmptyString()][string] $Directory = '',
        [int[]] $LogonTypes = @(4, 2),
        [int] $LogonSeconds = 15,
        [int] $MaxSeconds = 600,
        [int] $ParentId = 0,
        [int64] $ParentStart = 0
    )
    foreach ($value in @($User, $Domain, $Program, $Arguments, $Directory)) {
        if ($value -match '[\x00-\x1f]') { throw 'launch-request-invalid' }
    }
    $lines = New-Object System.Collections.Generic.List[string]
    [void] $lines.Add('user=' + $User)
    [void] $lines.Add('domain=' + $Domain)
    [void] $lines.Add('file=' + $Program)
    [void] $lines.Add('arguments=' + $Arguments)
    [void] $lines.Add('directory=' + $Directory)
    [void] $lines.Add('types=' + (($LogonTypes | ForEach-Object { [string] $_ }) -join ','))
    [void] $lines.Add('logonMs=' + [string] ($LogonSeconds * 1000))
    [void] $lines.Add('maxSeconds=' + [string] $MaxSeconds)
    if ($ParentId -gt 0) {
        [void] $lines.Add('parent=' + [string] $ParentId)
        if ($ParentStart -gt 0) { [void] $lines.Add('parentStart=' + [string] $ParentStart) }
    }
    return (($lines.ToArray() -join "`n") + "`n")
}

# De status van een start (status.txt van de exe): de laatste waarde per sleutel, alleen uit complete regels (een halve laatste regel telt niet). Phase is de laatste
# phase: started, failed, exited of done, of '' zolang de exe niets meldde. ExitReported is waar als de exe het einde van het proces meldde.
function ConvertFrom-RiseLaunchHelperStatus {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text)
    $fields = @{}
    if (-not [string]::IsNullOrEmpty($Text)) {
        $lines = @($Text -split "`n")
        $count = $lines.Count
        if (-not $Text.EndsWith("`n")) { $count = $count - 1 }
        for ($i = 0; $i -lt $count; $i++) {
            $line = ([string] $lines[$i]).TrimEnd("`r")
            $index = $line.IndexOf('=')
            if ($index -le 0) { continue }
            $fields[$line.Substring(0, $index)] = $line.Substring($index + 1)
        }
    }
    $phase = Get-LaunchStatusField -Fields $fields -Key 'phase'
    if (@('started', 'failed', 'exited', 'done') -notcontains $phase) { $phase = '' }
    return [pscustomobject]@{
        Phase         = $phase
        Started       = ((Get-LaunchStatusField -Fields $fields -Key 'started') -eq '1')
        Stage         = (Get-LaunchStatusField -Fields $fields -Key 'stage')
        Error         = [int] (Get-LaunchStatusNumber -Fields $fields -Key 'error')
        LogonType     = (Get-LaunchStatusField -Fields $fields -Key 'logontype')
        Logon         = (Get-LaunchStatusField -Fields $fields -Key 'logon')
        Profile       = (Get-LaunchStatusField -Fields $fields -Key 'profile')
        EnvBlock      = (Get-LaunchStatusField -Fields $fields -Key 'env')
        ProcessId     = [int] (Get-LaunchStatusNumber -Fields $fields -Key 'pid')
        TokenInfo     = (Get-LaunchStatusField -Fields $fields -Key 'tokeninfo')
        Notes         = (Get-LaunchStatusField -Fields $fields -Key 'notes')
        Terminated    = ((Get-LaunchStatusField -Fields $fields -Key 'terminated') -eq '1')
        ExitReported  = $fields.ContainsKey('exitknown')
        ExitCodeKnown = ((Get-LaunchStatusField -Fields $fields -Key 'exitknown') -eq '1')
        ExitCode      = (Get-LaunchStatusNumber -Fields $fields -Key 'exitcode')
        Unload        = (Get-LaunchStatusField -Fields $fields -Key 'unload')
        Done          = ($phase -eq 'done')
    }
}

function Get-LaunchStatusField {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Fields, [Parameter(Mandatory)][string] $Key)
    if ($Fields.ContainsKey($Key)) { return [string] $Fields[$Key] }
    return ''
}

function Get-LaunchStatusNumber {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Fields, [Parameter(Mandatory)][string] $Key)
    $parsed = [int64] 0
    if ([int64]::TryParse((Get-LaunchStatusField -Fields $Fields -Key $Key), [ref] $parsed)) { return $parsed }
    return [int64] 0
}

# Haalt een tekst uit een melding: het wachtwoord (als het lang genoeg is om niet overal te passen) wordt ***.
function Hide-LaunchSecret {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Text, [AllowNull()][AllowEmptyString()][string] $Secret)
    if ([string]::IsNullOrEmpty($Text) -or [string]::IsNullOrEmpty($Secret) -or $Secret.Length -lt 4) { return $Text }
    return $Text.Replace($Secret, '***')
}

function Read-LaunchHelperStatus {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Directory)
    $text = $null
    if (-not [string]::IsNullOrEmpty($Directory)) {
        $path = Join-Path $Directory 'status.txt'
        # Windows PowerShell 5.1 geeft -Raw soms in twee stukken terug als de exe tijdens het lezen iets toevoegt.
        try { if (Test-Path -LiteralPath $path -PathType Leaf) { $text = -join @(Get-Content -LiteralPath $path -Raw -ErrorAction Stop) } } catch { $text = $null }
    }
    return (ConvertFrom-RiseLaunchHelperStatus -Text $text)
}

function Set-LaunchFlag {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Directory, [Parameter(Mandatory)][ValidateSet('stop.flag', 'close.flag')][string] $Name)
    if ([string]::IsNullOrEmpty($Directory)) { return }
    if (Test-Path -LiteralPath $Directory -PathType Container) { Set-Content -LiteralPath (Join-Path $Directory $Name) -Value '1' -Encoding ASCII -ErrorAction SilentlyContinue }
}

function Remove-LaunchRunDirectory {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string] $Directory)
    if ([string]::IsNullOrEmpty($Directory)) { return }
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        if (-not (Test-Path -LiteralPath $Directory)) { return }
        try { Remove-Item -LiteralPath $Directory -Recurse -Force -ErrorAction Stop; return } catch { $null = Invoke-LaunchHook -Name 'Sleep' -Arguments @(200) }
    }
}

# Maakt de map van een start (C:\RISE\run\launch\<id>). De map erboven wordt een keer beschermd (alleen SYSTEM en beheerders) en mislukt dat, dan is dat een fout: de
# bestanden van een start horen niet leesbaar of schrijfbaar te zijn voor een student. Mappen van meer dan twee uur oud zijn overgebleven en worden verwijderd.
function New-LaunchRunDirectory {
    [CmdletBinding()]
    param()
    $root = Get-RiseLaunchRunRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        New-Item -ItemType Directory -Path $root -Force | Out-Null
        Invoke-LaunchHook -Name 'ProtectDirectory' -Arguments @($root) | Out-Null
    }
    $cutoff = (Invoke-LaunchHook -Name 'UtcNow').AddHours(-2)
    foreach ($old in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
        if ($old.LastWriteTimeUtc -lt $cutoff) { Remove-LaunchRunDirectory -Directory $old.FullName }
    }
    $directory = Join-Path $root ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $directory -ErrorAction Stop | Out-Null
    return $directory
}

# Het einde van een start via de exe: close.flag, wachten tot de exe klaar is (hij ontlaadt het profiel en schrijft unload), de exe en het proces stoppen als dat niet
# gebeurt, en de map weghalen. Geeft de aantekening van het ontladen van het profiel zoals RiseStudentProcess.Unload ('ok' of een fout, leeg zonder profiel).
function Close-LaunchHelperRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Proxy)
    $directory = [string] $Proxy.RunDirectory
    Set-LaunchFlag -Directory $directory -Name 'close.flag'
    $exited = $true
    if ($null -ne $Proxy.Helper) { $exited = [bool] (Invoke-LaunchHook -Name 'WaitHelper' -Arguments @($Proxy.Helper, 15000)) }
    if (-not $exited) {
        Invoke-LaunchHook -Name 'StopHelper' -Arguments @($Proxy.Helper) | Out-Null
        if ([int] $Proxy.ProcessId -gt 0 -and -not [bool] $Proxy.Exited) {
            Invoke-LaunchHook -Name 'KillProcess' -Arguments @([int] $Proxy.ProcessId, [string] $Proxy.ProgramName) | Out-Null
        }
        $Proxy.Unload = 'helper-killed'
    }
    elseif ([bool] $Proxy.Synthetic) {
        $Proxy.Unload = ''
    }
    else {
        $status = Read-LaunchHelperStatus -Directory $directory
        $Proxy.Unload = $(if ($status.Done) { [string] $status.Unload } else { 'helper-no-result' })
    }
    Remove-LaunchRunDirectory -Directory $directory
}

# Een stand-in voor RiseStudentProcess: dezelfde velden en methoden (HasExited, Terminate en Dispose), maar het proces is van de exe en de uitkomst staat in status.txt.
# Started, Stage, Error, LogonType, Logon, Profile, EnvBlock, ProcessId, TokenInfo en Notes komen uit de status van de start. Helper is het Process van de exe. Synthetic is
# een mislukte start waarvan de reden niet van de exe komt (niet te starten, verdwenen, te traag): er is dan geen profiel om te ontladen.
function New-LaunchHelperProxy {
    [CmdletBinding()]
    param([AllowEmptyString()][string] $Directory = '', [AllowNull()] $Helper, [Parameter(Mandatory)] $Status, [AllowEmptyString()][string] $ProgramName = '', [switch] $Synthetic)
    $proxy = [pscustomobject]@{
        Started       = [bool] $Status.Started
        Stage         = [string] $Status.Stage
        Error         = [int] $Status.Error
        ProcessId     = [int] $Status.ProcessId
        LogonType     = [string] $Status.LogonType
        Logon         = [string] $Status.Logon
        Profile       = [string] $Status.Profile
        EnvBlock      = [string] $Status.EnvBlock
        Unload        = ''
        Notes         = [string] $Status.Notes
        TokenInfo     = [string] $Status.TokenInfo
        ExitCodeKnown = $false
        ExitCode      = [int64] 0
        RunDirectory  = $Directory
        Helper        = $Helper
        ProgramName   = $ProgramName
        Synthetic     = [bool] $Synthetic
        Exited        = $false
        Disposed      = $false
    }
    # True zodra het proces voorbij is: de exe meldde het einde, of de exe is klaar of verdwenen zonder dat te melden (dan is de afsluitcode onbekend).
    Add-Member -InputObject $proxy -MemberType ScriptMethod -Name HasExited -Value {
        if ($this.Exited) { return $true }
        $status = Read-LaunchHelperStatus -Directory $this.RunDirectory
        if (-not $status.ExitReported -and $null -ne $this.Helper -and [bool] (Invoke-LaunchHook -Name 'HelperExited' -Arguments @($this.Helper))) {
            $status = Read-LaunchHelperStatus -Directory $this.RunDirectory
            if (-not $status.ExitReported) { $this.Exited = $true; return $true }
        }
        if ($status.ExitReported) {
            $this.ExitCodeKnown = [bool] $status.ExitCodeKnown
            $this.ExitCode = [int64] $status.ExitCode
            $this.Exited = $true
            return $true
        }
        if ($status.Done) { $this.Exited = $true; return $true }
        return $false
    }
    # Stopt het proces: stop.flag en wachten (hoogstens zes seconden) tot de exe het einde meldt. True als het door deze aanroep is gestopt.
    Add-Member -InputObject $proxy -MemberType ScriptMethod -Name Terminate -Value {
        if (-not $this.Started -or $this.HasExited()) { return $false }
        Set-LaunchFlag -Directory $this.RunDirectory -Name 'stop.flag'
        $deadline = (Invoke-LaunchHook -Name 'UtcNow').AddSeconds(6)
        while (-not $this.HasExited() -and (Invoke-LaunchHook -Name 'UtcNow') -lt $deadline) { Invoke-LaunchHook -Name 'Sleep' -Arguments @(100) | Out-Null }
        $status = Read-LaunchHelperStatus -Directory $this.RunDirectory
        return [bool] $status.Terminated
    }
    Add-Member -InputObject $proxy -MemberType ScriptMethod -Name Dispose -Value {
        if ($this.Disposed) { return }
        $this.Disposed = $true
        Close-LaunchHelperRun -Proxy $this
    }
    return $proxy
}

# Start een student-proces via de exe en wacht op de uitkomst van de start (phase started, failed, exited of done). Mislukt de exe zelf (niet te starten, verdwenen of te
# traag), dan is het een mislukte start met Stage native en de reden in Notes (helper-start-failed, helper-died:<code>, helper-timeout:phase=<laatste phase of none> of launch-request-invalid), zoals een
# mislukte stap van de C# dat is; er komt geen uitzondering.
# Een kort proces (hostname.exe, cmd.exe /c exit) is soms al klaar voor de eerste lezing: de exe meldt dan phase=started en minstens 100 milliseconden later phase=exited, en de laatste
# phase telt. Wie alleen op started wacht, mist dat en wacht tot de tijdslimiet: de start is dan gelukt, maar wordt na 315 seconden als helper-timeout gemeld en de exe wordt gestopt (met het
# profiel nog geladen). Gemeten op de runner (run 51831065658): status.txt had na 15 seconden al started=1 en phase=exited, de aanroeper gaf pas na 315 seconden op. Daarom is ook exited
# een uitkomst: de velden van de start (started, pid, logon, tokeninfo) staan dan al in de status.
# De tijd die de exe krijgt: twee aanmeldtijden (BATCH en INTERACTIVE), 45 seconden voor de rest en ProfileSeconds voor het maken van het profiel. De eerste start van een nieuw
# account maakt zijn profiel (LoadUserProfile, geen eigen tijdslimiet in de C#; de directe route wachtte er onbegrensd op). Gemeten op de runner van GitHub (Windows Server 2025): 17 tot 26
# seconden (vier runs zonder het verloren started).
function Start-LaunchHelperProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Account,
        [Parameter(Mandatory)][string] $Program,
        [AllowEmptyString()][string] $Arguments,
        [Parameter(Mandatory)][string] $Password,
        [Parameter(Mandatory)][string] $Directory,
        [Parameter(Mandatory)][int[]] $Types,
        [int] $LogonSeconds = 15,
        [int] $MaxSeconds = 600,
        [int] $ProfileSeconds = 240
    )
    $helper = Get-RiseLaunchHelperPath
    $run = ''
    $handle = $null
    $failure = ''
    $status = $null
    try {
        $run = New-LaunchRunDirectory
        $parentId = 0
        $parentStart = [int64] 0
        try {
            $parent = Invoke-LaunchHook -Name 'ParentInfo'
            if ($null -ne $parent) { $parentId = [int] $parent.Id; $parentStart = [int64] $parent.Start }
        }
        catch { $parentId = 0 }
        $request = ConvertTo-RiseLaunchHelperRequest -User $Account.User -Domain $Account.Domain -Program $Program -Arguments $Arguments -Directory $Directory -LogonTypes $Types `
            -LogonSeconds $LogonSeconds -MaxSeconds $MaxSeconds -ParentId $parentId -ParentStart $parentStart
        Set-Content -LiteralPath (Join-Path $run 'request.txt') -Value $request -Encoding UTF8 -NoNewline -ErrorAction Stop
        $handle = Invoke-LaunchHook -Name 'StartHelper' -Arguments @($helper, ('run "' + $run + '"'), $Password)
    }
    catch {
        $message = [string] $_.Exception.Message
        if ($message -eq 'launch-request-invalid') { $failure = 'launch-request-invalid' }
        else { $failure = 'helper-start-failed: ' + (ConvertTo-RiseLaunchText -Text (Hide-LaunchSecret -Text $message -Secret $Password) -MaxLength 100) }
    }
    if (-not $failure) {
        $deadline = (Invoke-LaunchHook -Name 'UtcNow').AddSeconds((2 * $LogonSeconds) + 45 + $ProfileSeconds)
        while ($true) {
            $status = Read-LaunchHelperStatus -Directory $run
            if (@('started', 'failed', 'exited', 'done') -contains $status.Phase) { break }
            if ([bool] (Invoke-LaunchHook -Name 'HelperExited' -Arguments @($handle))) {
                $status = Read-LaunchHelperStatus -Directory $run
                if (@('started', 'failed', 'exited', 'done') -contains $status.Phase) { break }
                $failure = 'helper-died:' + [string] (Invoke-LaunchHook -Name 'HelperExitCode' -Arguments @($handle))
                break
            }
            if ((Invoke-LaunchHook -Name 'UtcNow') -ge $deadline) {
                $lastPhase = 'none'
                if ($status.Phase) { $lastPhase = [string] $status.Phase }
                $failure = 'helper-timeout:phase=' + $lastPhase
                break
            }
            Invoke-LaunchHook -Name 'Sleep' -Arguments @(100) | Out-Null
        }
    }
    if ($failure) {
        if ($null -ne $handle) { Invoke-LaunchHook -Name 'StopHelper' -Arguments @($handle) | Out-Null }
        $status = ConvertFrom-RiseLaunchHelperStatus -Text ("started=0`nstage=native`nerror=0`nnotes=" + $failure + "`nphase=failed`n")
    }
    $name = ''
    try { $name = [System.IO.Path]::GetFileNameWithoutExtension($Program) } catch { $name = '' }
    return (New-LaunchHelperProxy -Directory $run -Helper $handle -Status $status -ProgramName $name -Synthetic:([bool] $failure))
}

#endregion

# Start een programma als het account (LogonUser, LoadUserProfile, CreateProcessAsUser) en bewaart het proces onder Name. Geeft een samenvatting:
# Started, Stage ('' als het proces startte), Error (Win32), LogonType, Code (het HRESULT bij een mislukte stap) en Note. Een mislukte stap is
# geen uitzondering: Get-RiseStudentProcessInfo geeft er het resultaat van. Het wachtwoord gaat alleen naar de native klasse of, in de exe-route (zie
# Test-RiseLauncherAvailable), naar de omgeving van de exe. Native is voor de tests (een object met een methode Start met dezelfde parameters als
# RiseStudentLaunch.Start) en gaat voor op de route. LifetimeSeconds is de tijd na welke de exe het proces stopt en zichzelf sluit (alleen de exe-route).
function Start-RiseStudentProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Name,
        [Parameter(Mandatory)][string] $Program,
        [AllowEmptyString()][string] $Arguments = '',
        [Parameter(Mandatory)][string] $User,
        [Parameter(Mandatory)][string] $Password,
        [string] $Directory,
        [int] $LogonSeconds = 15,
        [ValidateRange(5, 3600)][int] $LifetimeSeconds = 600,
        [AllowNull()] $Native
    )
    if ($script:RiseLaunches.ContainsKey($Name)) { throw 'launch-duplicate' }
    if ([string]::IsNullOrEmpty($Directory)) {
        $windows = $env:SystemRoot
        if ([string]::IsNullOrEmpty($windows)) { $windows = 'C:\Windows' }
        $Directory = Join-Path $windows 'System32'
    }
    $account = Split-RiseLaunchAccount -Name $User
    [int[]] $types = @($script:RiseLaunchLogonTypes)
    $time = [datetime]::UtcNow
    if ($null -ne $Native) {
        $process = $Native.Start($account.User, $account.Domain, $Password, $Program, $Arguments, $Directory, $types, ($LogonSeconds * 1000))
    }
    elseif ($script:RiseLauncherActive -eq 'helper') {
        $process = Start-LaunchHelperProcess -Account $account -Program $Program -Arguments $Arguments -Password $Password -Directory $Directory -Types $types -LogonSeconds $LogonSeconds -MaxSeconds $LifetimeSeconds
    }
    else {
        $process = [RiseStudentLaunch]::Start($account.User, $account.Domain, $Password, $Program, $Arguments, $Directory, $types, ($LogonSeconds * 1000))
    }
    $started = [bool] $process.Started
    $code = $null
    if (-not $started) { $code = ConvertTo-RiseLaunchCode -Win32Error ([int] $process.Error) }
    $record = [pscustomobject]@{ Name = $Name; Time = $time; Process = $process; Started = $started; Code = $code; Terminated = $false }
    $script:RiseLaunches[$Name] = $record
    $typeName = [string] $process.LogonType
    if ($typeName -and $script:RiseLaunchTypeNumber.ContainsKey($typeName)) { $script:RiseLaunchLogonTypes = @($script:RiseLaunchTypeNumber[$typeName]) }
    # Het token van de student (sessie, integriteit, verhoogd en groepen), voor de diagnose; een nep zonder dit veld (de tests) geeft een lege tekst.
    $tokenInfo = ''
    $tokenProperty = $process.PSObject.Properties['TokenInfo']
    if ($null -ne $tokenProperty) { $tokenInfo = ConvertTo-RiseLaunchText -Text ([string] $tokenProperty.Value) -MaxLength 120 }
    return [pscustomobject]@{
        Name      = $Name
        Started   = $started
        Stage     = [string] $process.Stage
        Error     = [int] $process.Error
        LogonType = $typeName
        Code      = $code
        Note      = (Get-RiseLaunchNote -Process $process)
        TokenInfo = $tokenInfo
    }
}

# De staat van een gestart proces, in de vorm van een taak: State Running zolang het draait, anders Ready; LastResult is de afsluitcode (een UInt32 als getal), 267009
# zolang het draait, 267014 (de taak is gestopt) als Stop-RiseStudentProcess het stopte, en bij een mislukte start het HRESULT van de stap die mislukte ($null zonder code).
function Get-RiseStudentProcessInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $record = $script:RiseLaunches[$Name]
    if ($null -eq $record) { throw 'launch-unknown' }
    if (-not $record.Started) {
        return [pscustomobject]@{ State = 'Ready'; LastResult = $record.Code; LastRunTime = $record.Time }
    }
    $exited = $false
    try { $exited = [bool] $record.Process.HasExited() } catch { $exited = $false }
    if (-not $exited) {
        return [pscustomobject]@{ State = 'Running'; LastResult = [int64] 267009; LastRunTime = $record.Time }
    }
    $result = $null
    if ($record.Terminated) { $result = [int64] 267014 }
    elseif ([bool] $record.Process.ExitCodeKnown) { $result = [int64] $record.Process.ExitCode }
    return [pscustomobject]@{ State = 'Ready'; LastResult = $result; LastRunTime = $record.Time }
}

# Stopt het proces als het nog draait (TerminateProcess). Kindprocessen blijven: acceptance.ps1 ruimt die aan het eind op.
function Stop-RiseStudentProcess {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $record = $script:RiseLaunches[$Name]
    if ($null -eq $record -or -not $record.Started) { return }
    if ([bool] $record.Process.Terminate()) { $record.Terminated = $true }
}

# Sluit alles van het proces (het handvat, het profiel en het token) en vergeet het. Geeft de aantekening van het ontladen van het profiel
# (leeg als dat gelukt is). Een onbekende naam is niets te doen.
function Close-RiseStudentProcess {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Name)
    $record = $script:RiseLaunches[$Name]
    if ($null -eq $record) { return '' }
    try {
        $record.Process.Dispose()
    }
    finally {
        [void] $script:RiseLaunches.Remove($Name)
    }
    $unload = [string] $record.Process.Unload
    if ($unload -and $unload -ne 'ok') { return ('unload=' + $unload) }
    return ''
}

# Zet de module terug op het begin (voor de tests): geen processen, beide aanmeldtypen, geen gekozen route en geen vervangers van de exe-route.
function Reset-RiseLaunchState {
    [CmdletBinding()]
    param()
    $script:RiseLaunches = @{}
    $script:RiseLaunchLogonTypes = @(4, 2)
    $script:RiseLauncherActive = ''
    $script:RiseLaunchHelperOverride = ''
    $script:RiseLaunchRunRootOverride = ''
    $script:RiseLaunchHooks = @{}
}

Export-ModuleMember -Function *-Rise*
