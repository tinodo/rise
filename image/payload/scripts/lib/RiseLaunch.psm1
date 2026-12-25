# RiseLaunch.psm1 - een proces starten als de tijdelijke student, vanuit SYSTEM en zonder de Taakplanner. Alleen voor acceptance.ps1 (de
# aanvalstest op een TEST-VM); geen ander script van de VM laadt deze module (de contracttest bewaakt dat).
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
# (Constrained Language Mode; een DLL uit %TEMP% wordt geblokkeerd). Test-RiseLauncherAvailable meldt dat als launcher-unavailable;
# acceptance.ps1 stopt dan voor er iets is gewijzigd. Voor die ronde hoort een bij de bouw gecompileerde hulp-exe naast de RISE-shell,
# die het beleid op hash of pad toestaat (zie image/payload/README.md, 'De launcher'); die is niet gebouwd.
#
# Wat een poging oplevert, staat in een record per naam: het wachtwoord staat er nooit in en in geen enkele tekst die deze module geeft.

Set-StrictMode -Version Latest

$script:RiseLaunches = @{}
# De aanmeldtypen in volgorde: 4 is BATCH, 2 is INTERACTIVE. Na een eerste geslaagde aanmelding blijft alleen dat type over.
$script:RiseLaunchLogonTypes = @(4, 2)
$script:RiseLaunchTypeNumber = @{ BATCH = 4; INTERACTIVE = 2 }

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

# Compileert de C# een keer per proces (Add-Type) en meldt of de launcher bruikbaar is. Available false betekent dat acceptance.ps1 met de code
# launcher-unavailable stopt voor er iets wordt gewijzigd. Detail noemt de taalmodus en bij een fout wat Add-Type zei (zonder het wachtwoord:
# er is er nog geen). Compiler en LanguageMode zijn voor de tests.
function Test-RiseLauncherAvailable {
    [CmdletBinding()]
    param([AllowNull()][scriptblock] $Compiler, [AllowNull()][AllowEmptyString()][string] $LanguageMode)
    if ([string]::IsNullOrEmpty($LanguageMode)) {
        try { $LanguageMode = [string] $ExecutionContext.SessionState.LanguageMode } catch { $LanguageMode = 'unknown' }
    }
    if ($null -eq $Compiler) {
        $Compiler = {
            if (-not ('RiseStudentLaunch' -as [type])) { Add-Type -TypeDefinition $script:RiseLaunchSource -Language CSharp -ErrorAction Stop }
        }
    }
    try {
        & $Compiler
    }
    catch {
        $detail = 'language-mode=' + $LanguageMode + '; add-type-failed: ' + (ConvertTo-RiseLaunchText -Text ([string] $_.Exception.Message) -MaxLength 140)
        return [pscustomobject]@{ Available = $false; Code = 'launcher-unavailable'; Detail = $detail }
    }
    return [pscustomobject]@{ Available = $true; Code = 'ok'; Detail = ('language-mode=' + $LanguageMode) }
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

# Start een programma als het account (LogonUser, LoadUserProfile, CreateProcessAsUser) en bewaart het proces onder Name. Geeft een samenvatting:
# Started, Stage ('' als het proces startte), Error (Win32), LogonType, Code (het HRESULT bij een mislukte stap) en Note. Een mislukte stap is
# geen uitzondering: Get-RiseStudentProcessInfo geeft er het resultaat van. Het wachtwoord gaat alleen naar de native klasse. Native is voor de tests
# (een object met een methode Start met dezelfde parameters als RiseStudentLaunch.Start).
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
    if ($null -eq $Native) {
        $process = [RiseStudentLaunch]::Start($account.User, $account.Domain, $Password, $Program, $Arguments, $Directory, $types, ($LogonSeconds * 1000))
    }
    else {
        $process = $Native.Start($account.User, $account.Domain, $Password, $Program, $Arguments, $Directory, $types, ($LogonSeconds * 1000))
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

# Zet de module terug op het begin (voor de tests): geen processen en beide aanmeldtypen.
function Reset-RiseLaunchState {
    [CmdletBinding()]
    param()
    $script:RiseLaunches = @{}
    $script:RiseLaunchLogonTypes = @(4, 2)
}

Export-ModuleMember -Function *-Rise*
