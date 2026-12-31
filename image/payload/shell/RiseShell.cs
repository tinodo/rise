// RiseShell.cs - de RISE-shell: een balk met de applicaties van het examen.
// Een klein .NET Framework 4-programma voor de in-box compiler (csc.exe van .NET Framework 4, taal C# 5).
// Geen WebView, geen externe assemblies, geen laden uit mappen waar een student kan schrijven.
//
// De shell leest C:\RISE\state\profile.json (alleen lezen), policy\ceiling.json en per pakket
// packs\<naam>\pack.json. Het profiel levert alleen id's van applicaties. Het pad en de argumenten van elke
// applicatie komen uit pack.json en zijn vast. De shell start alleen die vaste paden met die vaste argumenten.
// Een uitzondering is de platformapplicatie edge: het profiel noemt het id, het pad staat vast in de shell en Edge
// krijgt nooit argumenten (de startpagina en de lijst met websites komen uit het beleid van Edge).
// De hulpmiddelen voor toegankelijkheid die het profiel aanzet (magnifier, narrator, osk) krijgen ook een knop: een
// vast pad in System32, zonder argumenten, gestart met ShellExecute (hun manifest heeft uiAccess="true").
//
// Gebruik:
//   RiseShell.exe                          toont de balk; een extra argument geeft afsluitcode 2
//   RiseShell.exe --validate [--root <map>] [--check-files]
//                                          controleert profiel, pakketten en plafond zonder scherm;
//                                          schrijft OK of FAIL met korte codes; afsluitcode 0 of 1
//   RiseShell.exe --privileges <bestand>   voor de aanvalstest: schrijft de rechten van het token van dit proces
//                                          (dezelfde lijst als whoami /priv) naar een nieuw bestand met een absoluut
//                                          pad; een bestaand bestand wordt nooit overschreven; afsluitcode 0, 1 of 2
// Afsluitcodes: 0 klaar, 1 ongeldige invoer (bij --privileges: het token of het bestand lukt niet), 2 verkeerd gebruik.
// De RISE-shell is de Windows-shell van de student (beleid 'Custom User Interface'). Ze meldt Windows dat het bureaublad
// klaar is (anders blijft 'Welkom' staan) en 'Afmelden' of sluiten meldt de sessie af. Draait Verkenner (een beheerder
// die de balk test), dan sluit ze alleen.

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;

namespace Rise.Shell
{
    internal static class Program
    {
        private const string DefaultRoot = @"C:\RISE";

        [DllImport("kernel32.dll")]
        private static extern bool AttachConsole(int processId);

        [STAThread]
        private static int Main(string[] args)
        {
            if (args.Length == 0)
            {
                return RunShell();
            }
            if (args[0] == "--privileges")
            {
                if (args.Length != 2)
                {
                    return 2;
                }
                return TokenReport.Write(args[1]);
            }
            if (args[0] != "--validate")
            {
                return 2;
            }

            string root = DefaultRoot;
            bool checkFiles = false;
            for (int i = 1; i < args.Length; i++)
            {
                if (args[i] == "--check-files")
                {
                    checkFiles = true;
                }
                else if (args[i] == "--root" && i + 1 < args.Length)
                {
                    root = args[i + 1];
                    i++;
                }
                else
                {
                    return 2;
                }
            }
            try { AttachConsole(-1); } catch (EntryPointNotFoundException) { }
            LoadResult result = Loader.Load(root, checkFiles);
            if (result.Ok)
            {
                Console.Out.WriteLine("OK profile=" + result.ProfileId + " apps=" + result.Apps.Count);
                Console.Out.Flush();
                return 0;
            }
            Console.Out.WriteLine("FAIL " + string.Join(",", result.Reasons.ToArray()));
            Console.Out.Flush();
            return 1;
        }

        private static int RunShell()
        {
            LoadResult result = Loader.Load(DefaultRoot, true);
            Application.EnableVisualStyles();
            if (!result.Ok)
            {
                SessionShell.SignalReady();
                // Zonder interactief bureaublad (de aanvalstest start de shell in sessie 0) geeft MessageBox.Show een InvalidOperationException die het proces laat crashen
                // (CLR-uitzondering 0xE0434352) en de reden verbergt; de afsluitcode 1 (ongeldige invoer) zegt dan hetzelfde.
                if (Environment.UserInteractive)
                {
                    MessageBox.Show(
                        "Het profiel van dit examen klopt niet. Meld dit aan de surveillant.\r\nCode: " + string.Join(",", result.Reasons.ToArray()),
                        "RISE", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    if (SessionShell.IsShell()) { SessionShell.LogOff(); }
                }
                return 1;
            }
            Application.Run(new ShellForm(result.Apps, result.Tools));
            return 0;
        }
    }

    // Windows houdt 'Welkom' op het scherm tot de shell meldt dat ze klaar is, en een afgesloten shell meldt de sessie
    // niet vanzelf af. Verkenner meldt een bureaubladvenster aan, de RISE-shell niet: zo ziet ze of zij de shell is.
    internal static class SessionShell
    {
        private const int EventModifyState = 0x0002;
        private const uint EwxLogoff = 0x00000000;

        [DllImport("user32.dll")]
        private static extern IntPtr GetShellWindow();

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool ExitWindowsEx(uint flags, uint reason);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr OpenEvent(int access, bool inheritHandle, string name);

        [DllImport("kernel32.dll")]
        private static extern bool SetEvent(IntPtr handle);

        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        public static bool IsShell()
        {
            return GetShellWindow() == IntPtr.Zero;
        }

        public static void SignalReady()
        {
            foreach (string name in new string[] { "ShellDesktopSwitchEvent", "msgina: ShellReadyEvent" })
            {
                IntPtr handle = OpenEvent(EventModifyState, false, name);
                if (handle != IntPtr.Zero)
                {
                    SetEvent(handle);
                    CloseHandle(handle);
                }
            }
        }

        public static bool LogOff()
        {
            return ExitWindowsEx(EwxLogoff, 0);
        }
    }

    // De rechten van het token van dit proces, naar een nieuw bestand. De aanvalstest draait dit als de tijdelijke student
    // (een whoami /priv waarvan een geplande taak de uitvoer niet kan vangen) en leest het bestand daarna als SYSTEM.
    // Het bestand heeft een kop, de SID van de gebruiker van het token, een recht per regel en een slotregel. Een bestaand
    // bestand wordt nooit overschreven (CreateNew). Er is geen netwerk, geen profiel en geen scherm bij betrokken.
    internal static class TokenReport
    {
        private const int TokenQuery = 0x0008;
        private const int TokenPrivilegesClass = 3;
        private const int PrivilegeRemoved = 0x00000004;
        private const int MaximumPathLength = 240;

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr processHandle, int desiredAccess, out IntPtr tokenHandle);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool GetTokenInformation(IntPtr tokenHandle, int informationClass, IntPtr information, int informationLength, out int returnLength);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool LookupPrivilegeName(string systemName, IntPtr luid, StringBuilder name, ref int length);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        internal static int Write(string path)
        {
            if (string.IsNullOrEmpty(path) || path.Length > MaximumPathLength || !Path.IsPathRooted(path))
            {
                return 2;
            }
            List<string> names = ReadPrivilegeNames();
            if (names == null || names.Count == 0)
            {
                return 1;
            }
            string sid;
            try
            {
                sid = System.Security.Principal.WindowsIdentity.GetCurrent().User.Value;
            }
            catch (Exception)
            {
                return 1;
            }
            StringBuilder text = new StringBuilder();
            text.Append("RISE-PRIVILEGES 1\r\n");
            text.Append("sid=").Append(sid).Append("\r\n");
            foreach (string name in names)
            {
                text.Append(name).Append("\r\n");
            }
            text.Append("END\r\n");
            byte[] bytes = Encoding.ASCII.GetBytes(text.ToString());
            try
            {
                using (FileStream stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    stream.Write(bytes, 0, bytes.Length);
                }
            }
            catch (Exception)
            {
                return 1;
            }
            return 0;
        }

        // TOKEN_PRIVILEGES: het aantal (4 bytes) en daarna per recht 12 bytes: de LUID (8) en de kenmerken (4). Een recht met
        // het kenmerk SE_PRIVILEGE_REMOVED telt niet. De namen komen van LookupPrivilegeName, zoals whoami ze toont.
        private static List<string> ReadPrivilegeNames()
        {
            IntPtr token;
            if (!OpenProcessToken(GetCurrentProcess(), TokenQuery, out token))
            {
                return null;
            }
            IntPtr buffer = IntPtr.Zero;
            try
            {
                int length;
                GetTokenInformation(token, TokenPrivilegesClass, IntPtr.Zero, 0, out length);
                if (length < 4 || length > 65536)
                {
                    return null;
                }
                buffer = Marshal.AllocHGlobal(length);
                int size = length;
                if (!GetTokenInformation(token, TokenPrivilegesClass, buffer, size, out length))
                {
                    return null;
                }
                int count = Marshal.ReadInt32(buffer, 0);
                if (count < 0 || 4 + (12 * count) > size)
                {
                    return null;
                }
                List<string> names = new List<string>();
                for (int i = 0; i < count; i++)
                {
                    int entry = 4 + (12 * i);
                    if ((Marshal.ReadInt32(buffer, entry + 8) & PrivilegeRemoved) != 0)
                    {
                        continue;
                    }
                    StringBuilder name = new StringBuilder(128);
                    int capacity = 128;
                    if (!LookupPrivilegeName(null, new IntPtr(buffer.ToInt64() + entry), name, ref capacity))
                    {
                        return null;
                    }
                    names.Add(name.ToString());
                }
                return names;
            }
            finally
            {
                if (buffer != IntPtr.Zero)
                {
                    Marshal.FreeHGlobal(buffer);
                }
                CloseHandle(token);
            }
        }
    }

    internal sealed class AppEntry
    {
        public string Id;
        public string DisplayName;
        public string FullPath;
        public string WorkingDirectory;
        public string[] Arguments;
        public bool Accessibility;
    }

    internal sealed class LoadResult
    {
        public readonly List<string> Reasons = new List<string>();
        public readonly List<AppEntry> Apps = new List<AppEntry>();
        public readonly List<AppEntry> Tools = new List<AppEntry>();
        public string ProfileId = "";

        public bool Ok
        {
            get { return Reasons.Count == 0; }
        }

        public void Fail(string code)
        {
            if (!Reasons.Contains(code))
            {
                Reasons.Add(code);
            }
        }
    }

    // Leest en controleert profiel, plafond en pakketten. De regels zijn dezelfde als die van
    // Test-RiseProfile en Test-RisePack in RiseVm.psm1.
    internal static class Loader
    {
        // Een platformapplicatie hoort bij geen pakket: het profiel noemt het id, het pad staat vast.
        // De startpagina en de lijst met websites van Edge komen uit het beleid, nooit uit het profiel.
        private const string EdgeId = "edge";
        private const string EdgeDisplayName = "Microsoft Edge";
        private const string EdgePath = @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe";
        private static readonly Regex ProfileIdPattern = new Regex(@"\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z", RegexOptions.CultureInvariant);
        private static readonly Regex PackNamePattern = new Regex(@"\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z", RegexOptions.CultureInvariant);
        private static readonly Regex AppIdPattern = new Regex(@"\A[a-z][a-z0-9-]{0,38}[a-z0-9]\z", RegexOptions.CultureInvariant);
        private static readonly Regex SitePattern = new Regex(@"\A[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?\z", RegexOptions.CultureInvariant);
        private static readonly Regex StartPagePattern = new Regex(@"\Ahttps://([a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?)(:[0-9]{1,5})?(/[^\s]*)?\z", RegexOptions.CultureInvariant);
        private static readonly Regex TenantIdPattern = new Regex(@"\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z", RegexOptions.CultureInvariant);
        private static readonly Regex InstallDirPattern = new Regex(@"\AC:\\Program Files( \(x86\))?\\[^\\*?<>|""]+(\\[^\\*?<>|""]+)*\z", RegexOptions.CultureInvariant);
        private static readonly Regex StartPathPattern = new Regex(@"\A[^\\/:*?<>|""][^:*?<>|""]*\z", RegexOptions.CultureInvariant);
        private static readonly Regex ArgumentLikeName = new Regex("arg|command|cmdline|param|option|env|script", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
        // De hulpmiddelen voor toegankelijkheid (profielveld en plafond accessibility): dezelfde lijst als $script:RiseAccessibilityIds in RiseVm.psm1. utilman en sethc bestaan hier niet.
        private static readonly string[] AccessibilityIds = new string[] { "magnifier", "narrator", "osk" };
        private static readonly Regex AccessibilityIdPattern = new Regex(@"\A[a-z]{1,16}\z", RegexOptions.CultureInvariant);
        // Het netwerk van het profiel (network.endpoints): dezelfde patronen, lijsten en grenzen als Test-RiseNetworkSection in RiseVm.psm1 en profile.schema.json.
        private static readonly Regex NetworkNamePattern = new Regex(@"\A[a-z][a-z0-9-]{1,38}[a-z0-9]\z", RegexOptions.CultureInvariant);
        private static readonly Regex FqdnPattern = new Regex(@"\A([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?\z", RegexOptions.CultureInvariant);
        private static readonly Regex Ipv4Pattern = new Regex(@"\A(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}\z", RegexOptions.CultureInvariant);
        private static readonly string[] NetworkEndpointProperties = new string[] { "name", "host", "protocol", "ports", "purpose", "apps" };
        private static readonly string[] NetworkProtocols = new string[] { "http", "https", "tcp", "udp" };
        private static readonly string[] NetworkPurposes = new string[] { "license", "service" };
        private static readonly long[] ForbiddenNetworkPorts = new long[] { 22, 23, 25, 53, 135, 137, 138, 139, 445, 3389, 5985, 5986 };
        private const int MaxNetworkEndpoints = 20;

        // Een bereik van IPv4-adressen dat geen openbaar internet is: het platform, link-local, loopback, privenetwerken, multicast en gereserveerd. Dezelfde lijst, in dezelfde volgorde, als $script:RiseIpv4Classes in RiseVm.psm1.
        private sealed class AddressRange
        {
            public readonly string Class;
            public readonly long Net;
            public readonly long Size;

            public AddressRange(string addressClass, string net, int bits)
            {
                Class = addressClass;
                Net = ParseIpv4(net);
                Size = 1L << (32 - bits);
            }
        }

        private static readonly AddressRange[] AddressRanges = new AddressRange[]
        {
            new AddressRange("platform", "168.63.129.16", 32),
            new AddressRange("platform", "169.254.169.254", 32),
            new AddressRange("link-local", "169.254.0.0", 16),
            new AddressRange("loopback", "127.0.0.0", 8),
            new AddressRange("private", "10.0.0.0", 8),
            new AddressRange("private", "172.16.0.0", 12),
            new AddressRange("private", "192.168.0.0", 16),
            new AddressRange("private", "100.64.0.0", 10),
            new AddressRange("multicast", "224.0.0.0", 4),
            new AddressRange("reserved", "0.0.0.0", 8),
            new AddressRange("reserved", "240.0.0.0", 4),
            new AddressRange("reserved", "192.0.0.0", 24),
            new AddressRange("reserved", "192.0.2.0", 24),
            new AddressRange("reserved", "192.88.99.0", 24),
            new AddressRange("reserved", "198.18.0.0", 15),
            new AddressRange("reserved", "198.51.100.0", 24),
            new AddressRange("reserved", "203.0.113.0", 24)
        };

        public static LoadResult Load(string root, bool checkFiles)
        {
            LoadResult result = new LoadResult();
            Dictionary<string, object> profile = ReadObject(Path.Combine(root, @"state\profile.json"), "profile", result);
            Dictionary<string, object> ceiling = ReadObject(Path.Combine(root, @"policy\ceiling.json"), "ceiling", result);
            if (profile == null || ceiling == null)
            {
                return result;
            }

            List<string> packs = new List<string>();
            List<string> apps = new List<string>();
            List<string> sites = new List<string>();
            List<string> accessibility = new List<string>();
            int networkEndpoints;
            ValidateProfile(profile, result, packs, apps, sites, accessibility, out networkEndpoints);

            Dictionary<string, List<string>> ceilingPacks = new Dictionary<string, List<string>>(StringComparer.Ordinal);
            List<string> ceilingSites = new List<string>();
            List<string> ceilingAccessibility = new List<string>();
            bool profileEndpointsAllowed;
            if (!ValidateCeiling(ceiling, ceilingPacks, ceilingSites, ceilingAccessibility, out profileEndpointsAllowed))
            {
                result.Fail("ceiling-invalid");
            }
            else if (networkEndpoints > 0 && !profileEndpointsAllowed)
            {
                // Het netwerk van het profiel mag alleen als het plafond van dit image het toestaat (examNetwork.profileEndpoints is allow).
                result.Fail("network-not-allowed");
            }
            if (!result.Ok)
            {
                return result;
            }

            foreach (string pack in packs)
            {
                if (!ceilingPacks.ContainsKey(pack)) { result.Fail("pack-outside-ceiling"); }
            }
            foreach (string tool in accessibility)
            {
                if (!ceilingAccessibility.Contains(tool)) { result.Fail("accessibility-outside-ceiling"); }
            }
            foreach (string app in apps)
            {
                if (app == EdgeId)
                {
                    if (ceilingSites.Count == 0) { result.Fail("app-outside-ceiling"); }
                    else if (sites.Count == 0) { result.Fail("edge-without-sites"); }
                    continue;
                }
                bool inCeiling = false;
                bool inProfilePack = false;
                foreach (KeyValuePair<string, List<string>> entry in ceilingPacks)
                {
                    if (entry.Value.Contains(app))
                    {
                        inCeiling = true;
                        if (packs.Contains(entry.Key)) { inProfilePack = true; }
                    }
                }
                if (!inCeiling) { result.Fail("app-outside-ceiling"); }
                else if (!inProfilePack) { result.Fail("app-pack-missing"); }
            }
            foreach (string site in sites)
            {
                if (!ceilingSites.Contains(site)) { result.Fail("site-outside-ceiling"); }
            }
            if (!result.Ok)
            {
                return result;
            }
            result.ProfileId = (string)profile["profileId"];

            Dictionary<string, Dictionary<string, object>> packFiles = new Dictionary<string, Dictionary<string, object>>(StringComparer.Ordinal);
            foreach (string pack in packs)
            {
                Dictionary<string, object> packFile = ReadObject(Path.Combine(root, @"packs\" + pack + @"\pack.json"), "pack", result);
                if (packFile == null) { continue; }
                string reason = ValidatePack(packFile, pack);
                if (reason != null) { result.Fail("pack-invalid-" + reason); continue; }
                packFiles[pack] = packFile;
            }
            if (!result.Ok)
            {
                return result;
            }

            foreach (string app in apps)
            {
                if (app == EdgeId)
                {
                    AppEntry edge = new AppEntry();
                    edge.Id = EdgeId;
                    edge.DisplayName = EdgeDisplayName;
                    edge.FullPath = EdgePath;
                    edge.WorkingDirectory = Path.GetDirectoryName(EdgePath);
                    edge.Arguments = new string[0];
                    if (checkFiles && !File.Exists(edge.FullPath)) { result.Fail("start-file-missing"); continue; }
                    result.Apps.Add(edge);
                    continue;
                }
                string owner = null;
                foreach (KeyValuePair<string, List<string>> entry in ceilingPacks)
                {
                    if (owner == null && entry.Value.Contains(app) && packs.Contains(entry.Key)) { owner = entry.Key; }
                }
                AppEntry entryForApp = FindApp(packFiles[owner], app, result);
                if (entryForApp == null) { continue; }
                if (checkFiles && !File.Exists(entryForApp.FullPath)) { result.Fail("start-file-missing"); continue; }
                result.Apps.Add(entryForApp);
            }
            foreach (string tool in AccessibilityIds)
            {
                if (!accessibility.Contains(tool)) { continue; }
                AppEntry button = AccessibilityTool(tool);
                if (checkFiles && !File.Exists(button.FullPath)) { result.Fail("start-file-missing"); continue; }
                result.Tools.Add(button);
            }
            return result;
        }

        private static AppEntry AccessibilityTool(string id)
        {
            string displayName;
            string file;
            switch (id)
            {
                case "magnifier": displayName = "Vergrootglas"; file = "magnify.exe"; break;
                case "narrator": displayName = "Verteller"; file = "narrator.exe"; break;
                case "osk": displayName = "Schermtoetsenbord"; file = "osk.exe"; break;
                default: throw new ArgumentOutOfRangeException("id");
            }
            AppEntry tool = new AppEntry();
            tool.Id = id;
            tool.DisplayName = displayName;
            tool.FullPath = Path.Combine(Environment.SystemDirectory, file);
            tool.WorkingDirectory = Environment.SystemDirectory;
            tool.Arguments = new string[0];
            tool.Accessibility = true;
            return tool;
        }

        private static Dictionary<string, object> ReadObject(string path, string kind, LoadResult result)
        {
            string text;
            try
            {
                if (!File.Exists(path)) { result.Fail(kind + "-missing"); return null; }
                FileInfo info = new FileInfo(path);
                if (info.Length > 1048576) { result.Fail(kind + "-json"); return null; }
                using (FileStream stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
                using (StreamReader reader = new StreamReader(stream, new UTF8Encoding(false, true), true))
                {
                    text = reader.ReadToEnd();
                }
            }
            catch (IOException) { result.Fail(kind + "-missing"); return null; }
            catch (UnauthorizedAccessException) { result.Fail(kind + "-missing"); return null; }
            catch (DecoderFallbackException) { result.Fail(kind + "-json"); return null; }

            try
            {
                Dictionary<string, object> parsed = JsonParser.Parse(text) as Dictionary<string, object>;
                if (parsed == null) { result.Fail(kind + "-json"); }
                return parsed;
            }
            catch (FormatException)
            {
                result.Fail(kind + "-json");
                return null;
            }
        }

        private static bool IsOne(object value)
        {
            return value is long && (long)value == 1;
        }

        private static bool StringList(Dictionary<string, object> source, string key, Regex pattern, int max, List<string> output, LoadResult result, string typeCode, string countCode, string itemCode, string duplicateCode)
        {
            object raw;
            List<object> list = source.TryGetValue(key, out raw) ? raw as List<object> : null;
            if (list == null)
            {
                if (result != null) { result.Fail(typeCode); }
                return false;
            }
            bool ok = true;
            if (list.Count > max)
            {
                if (result != null) { result.Fail(countCode); }
                ok = false;
            }
            foreach (object item in list)
            {
                string text = item as string;
                if (text == null || !pattern.IsMatch(text))
                {
                    if (result != null) { result.Fail(itemCode); }
                    ok = false;
                }
                else if (output.Contains(text))
                {
                    if (result != null) { result.Fail(duplicateCode); }
                    ok = false;
                }
                else
                {
                    output.Add(text);
                }
            }
            return ok;
        }

        private static void ValidateProfile(Dictionary<string, object> profile, LoadResult result, List<string> packs, List<string> apps, List<string> sites, List<string> accessibilityOn, out int networkEndpoints)
        {
            networkEndpoints = 0;
            List<string> known = new List<string>(new string[] { "schemaVersion", "profileId", "packs", "apps", "sites", "startPage", "tenantId", "accessibility", "network" });
            foreach (string name in profile.Keys)
            {
                if (!known.Contains(name))
                {
                    result.Fail(ArgumentLikeName.IsMatch(name) ? "argument-property" : "unknown-property");
                }
            }
            object value;
            if (!profile.TryGetValue("schemaVersion", out value) || !IsOne(value)) { result.Fail("schema-version"); }
            string profileId = profile.TryGetValue("profileId", out value) ? value as string : null;
            if (profileId == null || !ProfileIdPattern.IsMatch(profileId)) { result.Fail("profile-id"); }
            StringList(profile, "packs", PackNamePattern, 20, packs, result, "packs-type", "pack-count", "pack-name", "pack-duplicate");
            StringList(profile, "apps", AppIdPattern, 40, apps, result, "apps-type", "app-count", "app-id", "app-duplicate");
            StringList(profile, "sites", SitePattern, 20, sites, result, "sites-type", "site-count", "site-name", "site-duplicate");
            if (profile.TryGetValue("startPage", out value))
            {
                string startPage = value as string;
                Match match = (startPage != null && startPage.Length <= 2048) ? StartPagePattern.Match(startPage) : null;
                if (match == null || !match.Success || (match.Groups[3].Value.Length > 0 && match.Groups[3].Value != ":443"))
                {
                    result.Fail("start-page");
                }
                else if (!sites.Contains(match.Groups[1].Value))
                {
                    result.Fail("start-page-outside-sites");
                }
            }
            if (profile.TryGetValue("tenantId", out value))
            {
                string tenantId = value as string;
                if (tenantId == null || !TenantIdPattern.IsMatch(tenantId)) { result.Fail("tenant-id"); }
            }
            // accessibility: een object met alleen magnifier, narrator en osk (elk true of false); true mag alleen als het plafond het hulpmiddel noemt (Load).
            if (profile.TryGetValue("accessibility", out value))
            {
                Dictionary<string, object> tools = value as Dictionary<string, object>;
                if (tools == null)
                {
                    result.Fail("accessibility-type");
                }
                else
                {
                    foreach (KeyValuePair<string, object> tool in tools)
                    {
                        if (Array.IndexOf(AccessibilityIds, tool.Key) < 0) { result.Fail("accessibility-unknown"); continue; }
                        if (!(tool.Value is bool)) { result.Fail("accessibility-value"); continue; }
                        if ((bool)tool.Value) { accessibilityOn.Add(tool.Key); }
                    }
                }
            }
            // network: het netwerk van het examen (zie ValidateNetwork); of het plafond het toestaat, beslist Load.
            if (profile.TryGetValue("network", out value))
            {
                networkEndpoints = ValidateNetwork(value, apps, result);
            }
        }

        private static long ParseIpv4(string text)
        {
            if (!Ipv4Pattern.IsMatch(text)) { return -1; }
            long address = 0;
            foreach (string octet in text.Split('.'))
            {
                long part = long.Parse(octet, CultureInfo.InvariantCulture);
                if (part > 255) { return -1; }
                address = (address * 256) + part;
            }
            return address;
        }

        private static string Ipv4Class(long address)
        {
            foreach (AddressRange range in AddressRanges)
            {
                if (address >= range.Net && address < range.Net + range.Size) { return range.Class; }
            }
            return null;
        }

        // network is een object met alleen endpoints: hoogstens 20 eindpunten, elk met een naam, een host (http en https: een openbare FQDN; tcp en udp: een enkel openbaar IPv4-adres), een protocol,
        // een tot acht poorten (nooit de beheerpoorten), een doel en de applicaties uit apps van het profiel. De codes zijn die van Test-RiseNetworkSection in RiseVm.psm1. Geeft het aantal genoemde eindpunten.
        private static int ValidateNetwork(object value, List<string> profileApps, LoadResult result)
        {
            Dictionary<string, object> network = value as Dictionary<string, object>;
            if (network == null) { result.Fail("network-type"); return 0; }
            foreach (string networkProperty in network.Keys)
            {
                if (networkProperty != "endpoints") { result.Fail("network-property"); }
            }
            object listValue;
            List<object> endpoints = network.TryGetValue("endpoints", out listValue) ? listValue as List<object> : null;
            if (endpoints == null) { result.Fail("network-endpoints-type"); return 0; }
            if (endpoints.Count > MaxNetworkEndpoints) { result.Fail("network-endpoint-count"); }
            List<string> seenNames = new List<string>();
            foreach (object item in endpoints)
            {
                Dictionary<string, object> endpoint = item as Dictionary<string, object>;
                if (endpoint == null) { result.Fail("network-endpoint-type"); continue; }
                foreach (string property in endpoint.Keys)
                {
                    if (Array.IndexOf(NetworkEndpointProperties, property) < 0) { result.Fail("network-endpoint-property"); }
                }
                object field;
                string endpointName = endpoint.TryGetValue("name", out field) ? field as string : null;
                if (endpointName == null || !NetworkNamePattern.IsMatch(endpointName)) { result.Fail("network-endpoint-name"); }
                else if (seenNames.Contains(endpointName)) { result.Fail("network-endpoint-duplicate"); }
                else { seenNames.Add(endpointName); }

                string protocol = endpoint.TryGetValue("protocol", out field) ? field as string : null;
                bool protocolOk = protocol != null && Array.IndexOf(NetworkProtocols, protocol) >= 0;
                if (!protocolOk) { result.Fail("network-endpoint-protocol"); }
                string purpose = endpoint.TryGetValue("purpose", out field) ? field as string : null;
                if (purpose == null || Array.IndexOf(NetworkPurposes, purpose) < 0) { result.Fail("network-endpoint-purpose"); }

                string host = endpoint.TryGetValue("host", out field) ? field as string : null;
                if (protocolOk && (protocol == "http" || protocol == "https"))
                {
                    if (host == null || host.Length > 253 || !FqdnPattern.IsMatch(host)) { result.Fail("network-host-fqdn"); }
                }
                else if (protocolOk)
                {
                    if (host == null || host.Length == 0) { result.Fail("network-host-ipv4"); }
                    else if (FqdnPattern.IsMatch(host)) { result.Fail("network-host-fqdn-tcp-udp"); }
                    else
                    {
                        long address = ParseIpv4(host);
                        if (address < 0) { result.Fail("network-host-ipv4"); }
                        else
                        {
                            string addressClass = Ipv4Class(address);
                            if (addressClass != null) { result.Fail("network-address-" + addressClass); }
                        }
                    }
                }

                List<object> ports = endpoint.TryGetValue("ports", out field) ? field as List<object> : null;
                if (ports == null || ports.Count < 1 || ports.Count > 8) { result.Fail("network-endpoint-ports"); }
                else
                {
                    List<long> seenPorts = new List<long>();
                    foreach (object port in ports)
                    {
                        if (!(port is long) || (long)port < 1 || (long)port > 65535) { result.Fail("network-endpoint-ports"); continue; }
                        long number = (long)port;
                        if (seenPorts.Contains(number)) { result.Fail("network-endpoint-ports"); }
                        else { seenPorts.Add(number); }
                        if (Array.IndexOf(ForbiddenNetworkPorts, number) >= 0) { result.Fail("network-endpoint-port-forbidden"); }
                    }
                }

                List<object> appList = endpoint.TryGetValue("apps", out field) ? field as List<object> : null;
                if (appList == null || appList.Count < 1 || appList.Count > 8) { result.Fail("network-endpoint-apps"); }
                else
                {
                    List<string> seenApps = new List<string>();
                    foreach (object appItem in appList)
                    {
                        string appId = appItem as string;
                        if (appId == null || !AppIdPattern.IsMatch(appId) || seenApps.Contains(appId)) { result.Fail("network-endpoint-apps"); continue; }
                        seenApps.Add(appId);
                        if (!profileApps.Contains(appId)) { result.Fail("network-app-not-in-profile"); }
                    }
                }
            }
            return endpoints.Count;
        }

        private static bool ValidateCeiling(Dictionary<string, object> ceiling, Dictionary<string, List<string>> packs, List<string> sites, List<string> accessibility, out bool profileEndpointsAllowed)
        {
            bool ok = true;
            profileEndpointsAllowed = false;
            List<string> known = new List<string>(new string[] { "schemaVersion", "packs", "sites", "accessibility", "examNetwork" });
            foreach (string name in ceiling.Keys)
            {
                if (!known.Contains(name)) { ok = false; }
            }
            object value;
            if (!ceiling.TryGetValue("schemaVersion", out value) || !IsOne(value)) { ok = false; }
            // examNetwork (optioneel): een object met alleen profileEndpoints, allow of none. Zonder examNetwork staat het plafond geen eindpunten in het profiel toe.
            if (ceiling.TryGetValue("examNetwork", out value))
            {
                Dictionary<string, object> examNetwork = value as Dictionary<string, object>;
                if (examNetwork == null)
                {
                    ok = false;
                }
                else
                {
                    foreach (string examNetworkName in examNetwork.Keys)
                    {
                        if (examNetworkName != "profileEndpoints") { ok = false; }
                    }
                    object modeValue;
                    string mode = examNetwork.TryGetValue("profileEndpoints", out modeValue) ? modeValue as string : null;
                    if (mode != "allow" && mode != "none") { ok = false; }
                    else if (mode == "allow") { profileEndpointsAllowed = true; }
                }
            }
            List<object> packList = ceiling.TryGetValue("packs", out value) ? value as List<object> : null;
            if (packList == null || packList.Count > 40)
            {
                ok = false;
            }
            else
            {
                foreach (object item in packList)
                {
                    Dictionary<string, object> pack = item as Dictionary<string, object>;
                    string name = null;
                    if (pack != null) { name = pack.TryGetValue("name", out value) ? value as string : null; }
                    if (pack == null || pack.Count != 2 || name == null || !PackNamePattern.IsMatch(name) || packs.ContainsKey(name))
                    {
                        ok = false;
                        continue;
                    }
                    List<string> apps = new List<string>();
                    if (!StringList(pack, "apps", AppIdPattern, 20, apps, null, null, null, null, null)) { ok = false; }
                    if (apps.Contains(EdgeId)) { ok = false; }
                    packs[name] = apps;
                }
            }
            if (!StringList(ceiling, "sites", SitePattern, 50, sites, null, null, null, null, null)) { ok = false; }
            // De hulpmiddelen voor toegankelijkheid die een profiel mag aanzetten (optioneel): hoogstens drie, elk magnifier, narrator of osk, zonder dubbele.
            if (ceiling.ContainsKey("accessibility"))
            {
                if (!StringList(ceiling, "accessibility", AccessibilityIdPattern, 3, accessibility, null, null, null, null, null)) { ok = false; }
                foreach (string tool in accessibility)
                {
                    if (Array.IndexOf(AccessibilityIds, tool) < 0) { ok = false; }
                }
            }
            return ok;
        }

        private static bool SafeSegments(string path)
        {
            foreach (string segment in path.Split(new char[] { '\\', '/' }))
            {
                if (segment.Length == 0 || segment == "." || segment == "..") { return false; }
            }
            return true;
        }

        // Geeft een korte code als het pakket niet klopt, anders null.
        private static string ValidatePack(Dictionary<string, object> pack, string expectedName)
        {
            object value;
            if (!pack.TryGetValue("schemaVersion", out value) || !IsOne(value)) { return "schema-version"; }
            string name = pack.TryGetValue("name", out value) ? value as string : null;
            if (name == null || !PackNamePattern.IsMatch(name) || name != expectedName) { return "name"; }
            string installDir = pack.TryGetValue("installDir", out value) ? value as string : null;
            if (installDir == null || !InstallDirPattern.IsMatch(installDir) || !SafeSegments(installDir.Substring(3))) { return "install-dir"; }
            List<object> startFiles = pack.TryGetValue("startFiles", out value) ? value as List<object> : null;
            if (startFiles == null || startFiles.Count < 1 || startFiles.Count > 20) { return "start-files"; }
            List<string> ids = new List<string>();
            foreach (object item in startFiles)
            {
                Dictionary<string, object> start = item as Dictionary<string, object>;
                if (start == null) { return "start-files"; }
                string id = start.TryGetValue("id", out value) ? value as string : null;
                if (id == null || !AppIdPattern.IsMatch(id) || id == EdgeId || ids.Contains(id)) { return "start-id"; }
                ids.Add(id);
                string path = start.TryGetValue("path", out value) ? value as string : null;
                if (path == null || !StartPathPattern.IsMatch(path) || !SafeSegments(path)) { return "start-path"; }
                string display = start.TryGetValue("displayName", out value) ? value as string : null;
                if (display == null || display.Length < 1 || display.Length > 60) { return "start-name"; }
                if (start.TryGetValue("arguments", out value))
                {
                    List<object> arguments = value as List<object>;
                    if (arguments == null || arguments.Count > 20) { return "start-args"; }
                    foreach (object argument in arguments)
                    {
                        string text = argument as string;
                        if (text == null || text.Length > 200) { return "start-args"; }
                    }
                }
            }
            return null;
        }

        private static AppEntry FindApp(Dictionary<string, object> pack, string appId, LoadResult result)
        {
            string installDir = (string)pack["installDir"];
            foreach (object item in (List<object>)pack["startFiles"])
            {
                Dictionary<string, object> start = (Dictionary<string, object>)item;
                if ((string)start["id"] != appId) { continue; }
                string relative = ((string)start["path"]).Replace('/', '\\');
                string full;
                try
                {
                    full = Path.GetFullPath(Path.Combine(installDir, relative));
                }
                catch (ArgumentException) { result.Fail("start-path-escape"); return null; }
                catch (NotSupportedException) { result.Fail("start-path-escape"); return null; }
                if (!full.StartsWith(installDir.TrimEnd('\\') + "\\", StringComparison.OrdinalIgnoreCase))
                {
                    result.Fail("start-path-escape");
                    return null;
                }
                List<string> arguments = new List<string>();
                object raw;
                if (start.TryGetValue("arguments", out raw))
                {
                    foreach (object argument in (List<object>)raw) { arguments.Add((string)argument); }
                }
                AppEntry entry = new AppEntry();
                entry.Id = appId;
                entry.DisplayName = (string)start["displayName"];
                entry.FullPath = full;
                entry.WorkingDirectory = installDir;
                entry.Arguments = arguments.ToArray();
                return entry;
            }
            result.Fail("app-not-in-pack");
            return null;
        }
    }

    // Een strikte JSON-lezer: geen opmerkingen, geen komma aan het eind, geen dubbele sleutels, hoogstens
    // 8 niveaus diep. Objecten worden Dictionary<string, object> (hoofdlettergevoelig), lijsten List<object>,
    // gehele getallen long en andere getallen double.
    internal sealed class JsonParser
    {
        private readonly string text;
        private int position;
        private int depth;

        private JsonParser(string text)
        {
            this.text = text;
        }

        public static object Parse(string text)
        {
            JsonParser parser = new JsonParser(text);
            parser.SkipWhitespace();
            object value = parser.ParseValue();
            parser.SkipWhitespace();
            if (parser.position != parser.text.Length) { throw new FormatException(); }
            return value;
        }

        private void SkipWhitespace()
        {
            while (position < text.Length && (text[position] == ' ' || text[position] == '\t' || text[position] == '\r' || text[position] == '\n'))
            {
                position++;
            }
        }

        private char Peek()
        {
            if (position >= text.Length) { throw new FormatException(); }
            return text[position];
        }

        private void Expect(char expected)
        {
            if (Peek() != expected) { throw new FormatException(); }
            position++;
        }

        private object ParseValue()
        {
            char c = Peek();
            if (c == '{') { return ParseObject(); }
            if (c == '[') { return ParseArray(); }
            if (c == '"') { return ParseString(); }
            if (Literal("true")) { return true; }
            if (Literal("false")) { return false; }
            if (Literal("null")) { return null; }
            return ParseNumber();
        }

        private bool Literal(string word)
        {
            if (string.CompareOrdinal(text, position, word, 0, word.Length) == 0)
            {
                position += word.Length;
                return true;
            }
            return false;
        }

        private Dictionary<string, object> ParseObject()
        {
            if (++depth > 8) { throw new FormatException(); }
            Dictionary<string, object> result = new Dictionary<string, object>(StringComparer.Ordinal);
            Expect('{');
            SkipWhitespace();
            if (Peek() == '}')
            {
                position++;
                depth--;
                return result;
            }
            while (true)
            {
                SkipWhitespace();
                string key = ParseString();
                SkipWhitespace();
                Expect(':');
                SkipWhitespace();
                if (result.ContainsKey(key)) { throw new FormatException(); }
                result[key] = ParseValue();
                SkipWhitespace();
                char next = Peek();
                position++;
                if (next == '}') { break; }
                if (next != ',') { throw new FormatException(); }
            }
            depth--;
            return result;
        }

        private List<object> ParseArray()
        {
            if (++depth > 8) { throw new FormatException(); }
            List<object> result = new List<object>();
            Expect('[');
            SkipWhitespace();
            if (Peek() == ']')
            {
                position++;
                depth--;
                return result;
            }
            while (true)
            {
                SkipWhitespace();
                result.Add(ParseValue());
                SkipWhitespace();
                char next = Peek();
                position++;
                if (next == ']') { break; }
                if (next != ',') { throw new FormatException(); }
            }
            depth--;
            return result;
        }

        private string ParseString()
        {
            Expect('"');
            StringBuilder builder = new StringBuilder();
            while (true)
            {
                char c = Peek();
                position++;
                if (c == '"') { break; }
                if (c < ' ') { throw new FormatException(); }
                if (c != '\\')
                {
                    builder.Append(c);
                    continue;
                }
                char escape = Peek();
                position++;
                switch (escape)
                {
                    case '"': builder.Append('"'); break;
                    case '\\': builder.Append('\\'); break;
                    case '/': builder.Append('/'); break;
                    case 'b': builder.Append('\b'); break;
                    case 'f': builder.Append('\f'); break;
                    case 'n': builder.Append('\n'); break;
                    case 'r': builder.Append('\r'); break;
                    case 't': builder.Append('\t'); break;
                    case 'u':
                        if (position + 4 > text.Length) { throw new FormatException(); }
                        int code;
                        if (!int.TryParse(text.Substring(position, 4), NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out code)) { throw new FormatException(); }
                        builder.Append((char)code);
                        position += 4;
                        break;
                    default:
                        throw new FormatException();
                }
            }
            return builder.ToString();
        }

        private object ParseNumber()
        {
            int start = position;
            if (Peek() == '-') { position++; }
            if (position >= text.Length || text[position] < '0' || text[position] > '9') { throw new FormatException(); }
            while (position < text.Length && text[position] >= '0' && text[position] <= '9') { position++; }
            bool integer = true;
            if (position < text.Length && (text[position] == '.' || text[position] == 'e' || text[position] == 'E'))
            {
                integer = false;
                while (position < text.Length && "0123456789.eE+-".IndexOf(text[position]) >= 0) { position++; }
            }
            string number = text.Substring(start, position - start);
            if (integer)
            {
                long whole;
                if (!long.TryParse(number, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out whole)) { throw new FormatException(); }
                return whole;
            }
            double real;
            if (!double.TryParse(number, NumberStyles.Float, CultureInfo.InvariantCulture, out real)) { throw new FormatException(); }
            return real;
        }
    }

    internal sealed class ShellForm : Form
    {
        private const int BarHeight = 44;
        private const uint SpiGetWorkArea = 0x0030;
        private const uint SpiSetWorkArea = 0x002F;
        private const uint SpifSendChange = 0x0002;

        [StructLayout(LayoutKind.Sequential)]
        private struct Rect
        {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SystemParametersInfo(uint action, uint param, ref Rect rect, uint flags);

        private readonly Label status = new Label();
        private Rect originalWorkArea;
        private bool workAreaChanged;
        private bool allowClose;

        public ShellForm(List<AppEntry> apps, List<AppEntry> tools)
        {
            Text = "RISE";
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = false;
            TopMost = true;
            StartPosition = FormStartPosition.Manual;
            BackColor = Color.FromArgb(32, 32, 32);

            FlowLayoutPanel panel = new FlowLayoutPanel();
            panel.Dock = DockStyle.Fill;
            panel.WrapContents = false;
            panel.Padding = new Padding(6, 6, 6, 6);
            foreach (AppEntry app in apps)
            {
                panel.Controls.Add(NewLaunchButton(app));
            }
            for (int i = 0; i < tools.Count; i++)
            {
                Button button = NewLaunchButton(tools[i]);
                if (i == 0) { button.Margin = new Padding(18, 0, 6, 0); }
                panel.Controls.Add(button);
            }
            status.ForeColor = Color.White;
            status.AutoSize = true;
            status.Margin = new Padding(12, 10, 0, 0);
            panel.Controls.Add(status);

            Button exit = NewButton("Afmelden");
            exit.Dock = DockStyle.Right;
            exit.Click += delegate { ConfirmExit(); };

            Controls.Add(panel);
            Controls.Add(exit);
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;
            Shown += delegate { PlaceBar(); SessionShell.SignalReady(); };
            FormClosing += OnFormClosing;
            FormClosed += delegate { RestoreWorkArea(); };
        }

        protected override CreateParams CreateParams
        {
            get
            {
                CreateParams parameters = base.CreateParams;
                parameters.ExStyle |= 0x00000080; // WS_EX_TOOLWINDOW: niet in Alt+Tab
                return parameters;
            }
        }

        private static Button NewButton(string text)
        {
            Button button = new Button();
            button.Text = text;
            button.AutoSize = true;
            button.Height = BarHeight - 12;
            button.MinimumSize = new Size(110, BarHeight - 12);
            button.FlatStyle = FlatStyle.Flat;
            button.ForeColor = Color.White;
            button.BackColor = Color.FromArgb(64, 64, 64);
            button.FlatAppearance.BorderColor = Color.FromArgb(120, 120, 120);
            button.Margin = new Padding(0, 0, 6, 0);
            return button;
        }

        private void PlaceBar()
        {
            Rectangle screen = Screen.PrimaryScreen.Bounds;
            SetBounds(screen.Left, screen.Top, screen.Width, BarHeight);
            if (!workAreaChanged)
            {
                originalWorkArea = new Rect();
                workAreaChanged = SystemParametersInfo(SpiGetWorkArea, 0, ref originalWorkArea, 0);
            }
            Rect area = new Rect();
            area.Left = screen.Left;
            area.Top = screen.Top + BarHeight;
            area.Right = screen.Right;
            area.Bottom = screen.Bottom;
            SystemParametersInfo(SpiSetWorkArea, 0, ref area, SpifSendChange);
        }

        private void RestoreWorkArea()
        {
            Microsoft.Win32.SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged;
            if (workAreaChanged)
            {
                Rect area = originalWorkArea;
                SystemParametersInfo(SpiSetWorkArea, 0, ref area, SpifSendChange);
                workAreaChanged = false;
            }
        }

        private void OnDisplaySettingsChanged(object sender, EventArgs e)
        {
            PlaceBar();
        }

        private void OnFormClosing(object sender, FormClosingEventArgs e)
        {
            if (e.CloseReason == CloseReason.UserClosing && !allowClose)
            {
                // Als shell: de balk blijft staan tot Windows haar bij het afmelden sluit, ook als een programma met
                // niet-opgeslagen werk de afmelding tegenhoudt.
                if (SessionShell.IsShell())
                {
                    e.Cancel = true;
                    if (Confirm()) { LogOff(); }
                }
                else
                {
                    e.Cancel = !Confirm();
                }
            }
        }

        private static bool Confirm()
        {
            return MessageBox.Show("Wilt u zich afmelden?", "RISE", MessageBoxButtons.YesNo, MessageBoxIcon.Question) == DialogResult.Yes;
        }

        private void ConfirmExit()
        {
            if (!Confirm()) { return; }
            if (SessionShell.IsShell())
            {
                LogOff();
            }
            else
            {
                allowClose = true;
                Close();
            }
        }

        private void LogOff()
        {
            if (!SessionShell.LogOff()) { status.Text = "Afmelden lukt niet. Meld dit aan de surveillant."; }
        }

        private Button NewLaunchButton(AppEntry entry)
        {
            Button button = NewButton(entry.DisplayName);
            button.Click += delegate { Launch(entry); };
            return button;
        }

        // ShellExecute leest de koppeling van .exe uit HKEY_CLASSES_ROOT, waar HKCU voorgaat. Staat daar iets eigens,
        // dan start de shell het hulpmiddel niet (anders start de knop wat de gebruiker heeft opgegeven).
        internal static bool ExeAssociationOverridden(Microsoft.Win32.RegistryKey classes)
        {
            foreach (string name in new string[] { ".exe", "exefile" })
            {
                using (Microsoft.Win32.RegistryKey key = classes.OpenSubKey(name))
                {
                    if (key != null) { return true; }
                }
            }
            return false;
        }

        // Alleen het vaste pad en de vaste argumenten uit pack.json, of een vast hulpmiddel voor toegankelijkheid.
        // Een programma dat geblokkeerd wordt, geeft een fout die hier als korte melding verschijnt.
        private void Launch(AppEntry app)
        {
            status.Text = "";
            try
            {
                if (app.Accessibility)
                {
                    using (Microsoft.Win32.RegistryKey classes = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Classes"))
                    {
                        if (classes != null && ExeAssociationOverridden(classes))
                        {
                            status.Text = app.DisplayName + " kan niet starten. Meld dit aan de surveillant.";
                            return;
                        }
                    }
                }
                ProcessStartInfo info = new ProcessStartInfo(app.FullPath);
                info.Arguments = JoinArguments(app.Arguments);
                info.WorkingDirectory = app.WorkingDirectory;
                // Alleen de hulpmiddelen starten via ShellExecute: CreateProcess start een programma met uiAccess niet (fout 740).
                info.UseShellExecute = app.Accessibility;
                Process.Start(info);
            }
            catch (Win32Exception ex)
            {
                status.Text = app.DisplayName + " kan niet starten: " + ex.Message;
            }
            catch (InvalidOperationException ex)
            {
                status.Text = app.DisplayName + " kan niet starten: " + ex.Message;
            }
        }

        // Zet argumenten in een command line volgens de regels van CommandLineToArgvW.
        private static string JoinArguments(string[] arguments)
        {
            StringBuilder builder = new StringBuilder();
            foreach (string argument in arguments)
            {
                if (builder.Length > 0) { builder.Append(' '); }
                if (argument.Length > 0 && argument.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0)
                {
                    builder.Append(argument);
                    continue;
                }
                builder.Append('"');
                int backslashes = 0;
                foreach (char c in argument)
                {
                    if (c == '\\')
                    {
                        backslashes++;
                    }
                    else if (c == '"')
                    {
                        builder.Append('\\', backslashes * 2 + 1);
                        builder.Append('"');
                        backslashes = 0;
                    }
                    else
                    {
                        builder.Append('\\', backslashes);
                        builder.Append(c);
                        backslashes = 0;
                    }
                }
                builder.Append('\\', backslashes * 2);
                builder.Append('"');
            }
            return builder.ToString();
        }
    }
}
