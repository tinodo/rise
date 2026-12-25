// RiseLaunchHelper.cs - de hulp-exe van de launcher (C:\RISE\bin\RiseLaunchHelper.exe). Alleen ASCII, C# 5 (de ingebouwde csc.exe van .NET Framework 4).
//
// Waarom. De aanvalstest en de kanarie starten een proces als een tijdelijke student met RiseLaunch.psm1, dat de C# voor LogonUser, LoadUserProfile en
// CreateProcessAsUser met Add-Type compileert. Onder een GEHANDHAAFDE toegestane lijst van applicatiecontrole werkt dat niet: Add-Type zet een DLL in %TEMP% en die DLL staat
// niet op de lijst. Deze exe is dezelfde code als een programma: Build-LaunchHelper.ps1 compileert hem bij de bouw (en op een test-VM) en Build-Policy.ps1 zet hem op hash op
// de toegestane lijst, net als RiseShell.exe. SYSTEM start hem vanuit C:\RISE\bin; RiseLaunch.psm1 gebruikt hem als Add-Type niet kan.
//
// Hoe. Een exe per student-proces: RiseLaunchHelper.exe run <map>. De map is van SYSTEM en beheerders alleen (C:\RISE\run\launch\<id>) en bevat:
//   request.txt  (door de aanroeper): regels sleutel=waarde: user, domain, file, arguments, directory, types (bijvoorbeeld 4,2), logonMs, maxSeconds, parent en parentStart (optioneel).
//   status.txt   (door deze exe, alleen aanvullen): regels sleutel=waarde, per sleutel telt de laatste. Eerst started, stage, error, logontype, logon, profile, env, pid, tokeninfo,
//                notes en dan phase=started (of phase=failed); bij het einde van het proces exitknown, exitcode (en terminated) en phase=exited; aan het eind unload en phase=done.
//   stop.flag    (door de aanroeper): het bestand bestaat: stop het proces (TerminateProcess met code 1, zoals RiseStudentProcess.Terminate).
//   close.flag   (door de aanroeper): het bestand bestaat: sluit alles (profiel ontladen, handvatten dicht) en stop.
// Het wachtwoord staat NOOIT in een bestand of op de opdrachtregel: de aanroeper zet het in de omgevingsvariabele RISE_LAUNCH_SECRET van deze exe en deze exe haalt hem er direct
// weer uit. De klassen RiseStudentLaunch en RiseStudentProcess komen uit RiseLaunch.psm1 (Get-RiseLauncherSource): Build-LaunchHelper.ps1 compileert die bron mee, dus de exe doet
// precies hetzelfde als de launcher met Add-Type (dezelfde stappen, dezelfde foutcodes, dezelfde tekst).
//
// De exe eindigt bij: close.flag, de aanroeper die zelf verdwijnt (parent) of de tijdlimiet maxSeconds. Draait het proces dan nog, dan stopt de exe het eerst (en meldt het einde).
// Afsluitcodes van de exe: 0 klaar, 2 verkeerde aanroep, 3 request.txt ontbreekt of is ongeldig, 4 het wachtwoord ontbreekt, 5 de zelftest mislukte, 6 de aanroeper bestaat niet meer.
// RiseLaunchHelper.exe selftest start niets en wijzigt niets: het geeft 0 als de exe onder het beleid kan draaien en een aanroep van het platform (P/Invoke) lukt.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class RiseLaunchHelperProgram
{
    const string SecretVariable = "RISE_LAUNCH_SECRET";
    const string RequestName = "request.txt";
    const string StatusName = "status.txt";
    const string StopName = "stop.flag";
    const string CloseName = "close.flag";
    const int PollMilliseconds = 100;
    const int DefaultMaxSeconds = 600;
    const int DefaultLogonMilliseconds = 15000;

    [DllImport("kernel32.dll")]
    static extern uint GetCurrentProcessId();

    public static int Main(string[] args)
    {
        if (args != null && args.Length == 1 && args[0] == "selftest")
        {
            return GetCurrentProcessId() == (uint) Process.GetCurrentProcess().Id ? 0 : 5;
        }
        if (args == null || args.Length != 2 || args[0] != "run" || string.IsNullOrEmpty(args[1])) { return 2; }
        string directory = args[1];
        if (!Directory.Exists(directory)) { return 2; }

        string secret = Environment.GetEnvironmentVariable(SecretVariable);
        Environment.SetEnvironmentVariable(SecretVariable, null);

        Dictionary<string, string> request;
        try
        {
            request = ReadRequest(Path.Combine(directory, RequestName));
        }
        catch (Exception e)
        {
            Fail(directory, "request-unreadable:" + e.GetType().Name);
            return 3;
        }
        string user = Value(request, "user");
        string domain = Value(request, "domain");
        string file = Value(request, "file");
        if (user.Length == 0 || domain.Length == 0 || file.Length == 0)
        {
            Fail(directory, "request-invalid");
            return 3;
        }
        if (string.IsNullOrEmpty(secret))
        {
            Fail(directory, "secret-missing");
            return 4;
        }
        string arguments = Value(request, "arguments");
        string workDirectory = Value(request, "directory");
        int[] types;
        int logonMilliseconds;
        int maxSeconds;
        if (!ParseTypes(Value(request, "types"), out types) || !ParseInt(Value(request, "logonMs"), DefaultLogonMilliseconds, 1000, 120000, out logonMilliseconds) ||
            !ParseInt(Value(request, "maxSeconds"), DefaultMaxSeconds, 5, 86400, out maxSeconds))
        {
            Fail(directory, "request-invalid");
            return 3;
        }

        Process parent = null;
        string parentText = Value(request, "parent");
        if (parentText.Length > 0)
        {
            int parentId;
            long parentStart = 0;
            string startText = Value(request, "parentStart");
            if (!int.TryParse(parentText, NumberStyles.Integer, CultureInfo.InvariantCulture, out parentId) || parentId <= 0 ||
                (startText.Length > 0 && !long.TryParse(startText, NumberStyles.Integer, CultureInfo.InvariantCulture, out parentStart)))
            {
                Fail(directory, "request-invalid");
                return 3;
            }
            parent = FindParent(parentId, startText.Length > 0, parentStart);
            if (parent == null)
            {
                Fail(directory, "parent-gone");
                return 6;
            }
        }

        RiseStudentProcess process = null;
        bool startReported = false;
        try
        {
            process = RiseStudentLaunch.Start(user, domain, secret, file, arguments, workDirectory, types, logonMilliseconds);
            secret = null;
            Write(directory, Field("started", process.Started ? "1" : "0"), Field("stage", process.Stage), Field("error", process.Error.ToString(CultureInfo.InvariantCulture)),
                Field("logontype", process.LogonType), Field("logon", process.Logon), Field("profile", process.Profile), Field("env", process.EnvBlock),
                Field("pid", process.ProcessId.ToString(CultureInfo.InvariantCulture)), Field("tokeninfo", process.TokenInfo), Field("notes", process.Notes),
                Field("phase", process.Started ? "started" : "failed"));
            startReported = true;
            if (process.Started) { Supervise(directory, process, parent, maxSeconds); }
        }
        catch (Exception e)
        {
            if (!startReported) { Write(directory, Field("started", "0"), Field("stage", "native"), Field("error", "0"), Field("notes", "helper-exception:" + e.GetType().Name), Field("phase", "failed")); }
        }
        finally
        {
            string unload = "";
            if (process != null)
            {
                try { process.Dispose(); unload = process.Unload; }
                catch (Exception e) { unload = "dispose-failed:" + e.GetType().Name; }
            }
            Write(directory, Field("unload", unload), Field("phase", "done"));
        }
        return 0;
    }

    // Wacht tot de aanroeper close.flag zet; stopt het proces op stop.flag. Het einde van het proces zelf wordt gemeld (exitcode en phase=exited), maar sluit niets: de aanroeper
    // leest de afsluitcode en sluit dan met close.flag. Verdwijnt de aanroeper, of is de tijd om, dan stopt het proces ook.
    static void Supervise(string directory, RiseStudentProcess process, Process parent, int maxSeconds)
    {
        string stop = Path.Combine(directory, StopName);
        string close = Path.Combine(directory, CloseName);
        DateTime deadline = DateTime.UtcNow.AddSeconds(maxSeconds);
        bool exitReported = false;
        bool stopHandled = false;
        bool terminated = false;
        while (true)
        {
            if (!stopHandled && File.Exists(stop))
            {
                stopHandled = true;
                if (process.Terminate()) { terminated = true; }
            }
            if (!exitReported && process.HasExited())
            {
                exitReported = true;
                ReportExit(directory, process, terminated);
            }
            if (File.Exists(close)) { break; }
            if (parent != null && ParentGone(parent)) { break; }
            if (DateTime.UtcNow >= deadline) { break; }
            Thread.Sleep(PollMilliseconds);
        }
        if (!process.HasExited() && process.Terminate()) { terminated = true; }
        if (!exitReported && process.HasExited()) { ReportExit(directory, process, terminated); }
    }

    static void ReportExit(string directory, RiseStudentProcess process, bool terminated)
    {
        if (terminated) { Write(directory, Field("terminated", "1")); }
        Write(directory, Field("exitknown", process.ExitCodeKnown ? "1" : "0"), Field("exitcode", process.ExitCode.ToString(CultureInfo.InvariantCulture)), Field("phase", "exited"));
    }

    static bool ParentGone(Process parent)
    {
        try { return parent.HasExited; }
        catch (Exception) { return true; }
    }

    // De aanroeper: het proces met dit nummer en, als de starttijd (FILETIME) is meegegeven, met die starttijd (een hergebruikt nummer is een ander proces).
    static Process FindParent(int id, bool checkStart, long expected)
    {
        Process found;
        try { found = Process.GetProcessById(id); }
        catch (Exception) { return null; }
        if (checkStart)
        {
            try
            {
                if (found.StartTime.ToFileTimeUtc() != expected) { return null; }
            }
            catch (Exception) { return null; }
        }
        return found;
    }

    static Dictionary<string, string> ReadRequest(string path)
    {
        Dictionary<string, string> map = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (string line in File.ReadAllLines(path, Encoding.UTF8))
        {
            if (line.Length == 0) { continue; }
            int equals = line.IndexOf('=');
            if (equals <= 0) { throw new InvalidDataException("line"); }
            map[line.Substring(0, equals)] = line.Substring(equals + 1);
        }
        return map;
    }

    static string Value(Dictionary<string, string> map, string key)
    {
        string value;
        return map.TryGetValue(key, out value) ? value : "";
    }

    // De aanmeldtypen: een lijst met 4 (BATCH) en 2 (INTERACTIVE), gescheiden door komma's. Leeg: eerst BATCH, dan INTERACTIVE.
    static bool ParseTypes(string text, out int[] types)
    {
        types = new int[] { 4, 2 };
        if (text.Length == 0) { return true; }
        string[] parts = text.Split(',');
        if (parts.Length > 2) { return false; }
        int[] result = new int[parts.Length];
        for (int i = 0; i < parts.Length; i++)
        {
            int value;
            if (!int.TryParse(parts[i], NumberStyles.Integer, CultureInfo.InvariantCulture, out value) || (value != 2 && value != 4)) { return false; }
            result[i] = value;
        }
        types = result;
        return true;
    }

    static bool ParseInt(string text, int fallback, int minimum, int maximum, out int value)
    {
        value = fallback;
        if (text.Length == 0) { return true; }
        if (!int.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out value)) { return false; }
        return value >= minimum && value <= maximum;
    }

    // Een mislukking voor de start: het resultaat van een start die niet lukte (stage native) en het einde.
    static void Fail(string directory, string notes)
    {
        Write(directory, Field("started", "0"), Field("stage", "native"), Field("error", "0"), Field("notes", notes), Field("phase", "failed"), Field("unload", ""), Field("phase", "done"));
    }

    static string Field(string key, string value)
    {
        return key + "=" + Clean(value) + "\n";
    }

    // Een waarde op een regel: geen regeleinden en alleen ASCII, hoogstens 400 tekens.
    static string Clean(string value)
    {
        if (string.IsNullOrEmpty(value)) { return ""; }
        StringBuilder builder = new StringBuilder(value.Length);
        foreach (char c in value)
        {
            if (builder.Length >= 400) { break; }
            builder.Append(c >= 32 && c <= 126 ? c : (c == '\r' || c == '\n' || c == '\t' ? ' ' : '?'));
        }
        return builder.ToString();
    }

    // Voegt regels toe aan status.txt. Een lezer die het bestand open heeft, mag blijven lezen (FileShare.ReadWrite); een tijdelijke deelfout wordt herhaald.
    static void Write(string directory, params string[] lines)
    {
        string text = string.Concat(lines);
        byte[] bytes = Encoding.ASCII.GetBytes(text);
        string path = Path.Combine(directory, StatusName);
        for (int attempt = 0; attempt < 40; attempt++)
        {
            try
            {
                using (FileStream stream = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite))
                {
                    stream.Write(bytes, 0, bytes.Length);
                }
                return;
            }
            catch (IOException) { Thread.Sleep(25); }
            catch (UnauthorizedAccessException) { Thread.Sleep(25); }
        }
    }
}
