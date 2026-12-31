using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Rise.Core.Network;

/// <summary>
/// Stelt per examen samen wat de centrale firewall naar buiten toelaat: het platform
/// (<see cref="EgressPlatform"/>), de eindpunten van het image (die van pakketten
/// alleen als het profiel het pakket gebruikt) en de websites en eindpunten van het
/// examenprofiel. De VM-firewall van het image is de tweede laag.
/// </summary>
public static partial class EgressCompiler
{
    private const int MaximumNameLength = 80;

    private static readonly int[] ForbiddenPorts =
        [22, 23, 25, 53, 135, 137, 138, 139, 445, 3389, 5985, 5986];

    // Zelfde lijst als image/schemas/profile.schema.json.
    private static readonly Ipv4Range[] NotPublic =
    [
        .. new[]
        {
            "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
            "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24",
            "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
            "224.0.0.0/3", "168.63.129.16",
        }.Select(Ipv4Range.Parse),
    ];

    public static EgressManifest ParseManifest(JsonElement root)
    {
        const string what = "The egress manifest";
        Require(root.ValueKind == JsonValueKind.Object, $"{what} must be a JSON object.");
        Require(
            root.TryGetProperty("schemaVersion", out var version)
                && version.ValueKind == JsonValueKind.Number
                && version.TryGetInt32(out var number)
                && number == 1,
            $"{what} must have schemaVersion 1.");
        return new EgressManifest(
            Text(root, "imageVersion", what),
            [.. Items(root, "endpoints", what)
                .Select(item => Endpoint(item, "An endpoint of the egress manifest", withPack: true))]);
    }

    /// <summary>Leest het netwerkdeel van een examenprofiel (userData van de VM).</summary>
    public static EgressProfile ParseProfile(JsonElement root)
    {
        const string what = "The exam profile";
        Require(root.ValueKind == JsonValueKind.Object, $"{what} must be a JSON object.");
        List<EgressEndpoint> endpoints = [];
        if (root.TryGetProperty("network", out var network))
        {
            const string section = "The network section of the exam profile";
            Require(network.ValueKind == JsonValueKind.Object, $"{section} must be a JSON object.");
            endpoints = [.. Items(network, "endpoints", section)
                .Select(item => Endpoint(item, "An endpoint of the exam profile", withPack: false))];
        }

        return new EgressProfile(
            Texts(root, "packs", what),
            Texts(root, "sites", what),
            endpoints);
    }

    public static EgressCompilation Compile(EgressManifest manifest, EgressProfile profile)
    {
        ArgumentNullException.ThrowIfNull(manifest);
        ArgumentNullException.ThrowIfNull(profile);

        var draft = new Draft();
        var problems = new List<string>();
        foreach (var host in EgressPlatform.HttpsHosts)
        {
            draft.Name("platform", host, "Https", 443);
        }

        foreach (var host in EgressPlatform.HttpHosts)
        {
            draft.Name("platform", host, "Http", 80);
        }

        draft.Address("platform", "UDP", EgressPlatform.RelayRange, [EgressPlatform.RelayPort]);

        var packs = profile.Packs.ToHashSet(StringComparer.Ordinal);
        foreach (var endpoint in manifest.Endpoints.Where(endpoint => endpoint.Pack is null || packs.Contains(endpoint.Pack)))
        {
            Add(draft, "image", endpoint, problems);
        }

        foreach (var endpoint in profile.Endpoints)
        {
            Add(draft, "profile", endpoint, problems);
        }

        foreach (var site in profile.Sites)
        {
            var host = site.Trim().ToLowerInvariant();
            if (IsFqdn(host))
            {
                draft.Name("site", host, "Https", 443);
            }
            else
            {
                problems.Add($"The site '{site}' is not a fully qualified domain name, so the central firewall cannot allow it.");
            }
        }

        return new EgressCompilation(draft.Build(), problems);
    }

    private static void Add(Draft draft, string source, EgressEndpoint endpoint, List<string> problems)
    {
        var what = $"The {source} endpoint '{endpoint.Name}'";
        var host = endpoint.Host.Trim().ToLowerInvariant();
        if (endpoint.Ports.Count == 0
            || endpoint.Ports.Any(port => port is < 1 or > 65535 || ForbiddenPorts.Contains(port)))
        {
            problems.Add($"{what} has no port, or a port that RISE never opens.");
        }
        else if (endpoint.Protocol is "http" or "https")
        {
            if (!IsFqdn(host))
            {
                problems.Add($"{what}: the host must be one fully qualified domain name, without wildcard or IP address.");
                return;
            }

            foreach (var port in endpoint.Ports)
            {
                draft.Name(source, host, endpoint.Protocol == "https" ? "Https" : "Http", port);
            }
        }
        else if (endpoint.Protocol is "tcp" or "udp")
        {
            if (host.Contains('/')
                || host.Contains('-')
                || !Ipv4Range.TryParse(host, out var address)
                || NotPublic.Any(range => range.Overlaps(address)))
            {
                problems.Add($"{what}: the host must be one public IPv4 address, because Azure Firewall Basic cannot filter TCP or UDP by name.");
                return;
            }

            draft.Address(source, endpoint.Protocol.ToUpperInvariant(), host, endpoint.Ports);
        }
        else
        {
            problems.Add($"{what}: the protocol must be http, https, tcp or udp.");
        }
    }

    private static bool IsFqdn(string host) => host.Length <= 253 && Fqdn().IsMatch(host);

    private static EgressEndpoint Endpoint(JsonElement item, string what, bool withPack)
    {
        Require(item.ValueKind == JsonValueKind.Object, $"{what} must be a JSON object.");
        var ports = Items(item, "ports", what)
            .Select(port => port.ValueKind == JsonValueKind.Number && port.TryGetInt32(out var value)
                ? value
                : throw new ArgumentException($"{what} has a port that is not a whole number."))
            .ToList();
        return new EgressEndpoint(
            Text(item, "name", what),
            Text(item, "host", what),
            Text(item, "protocol", what),
            ports,
            withPack && item.TryGetProperty("pack", out _) ? Text(item, "pack", what) : null);
    }

    private static IEnumerable<JsonElement> Items(JsonElement parent, string name, string what)
    {
        if (!parent.TryGetProperty(name, out var value) || value.ValueKind != JsonValueKind.Array)
        {
            throw new ArgumentException($"{what} needs the array '{name}'.");
        }

        return value.EnumerateArray();
    }

    private static List<string> Texts(JsonElement parent, string name, string what)
    {
        if (!parent.TryGetProperty(name, out _))
        {
            return [];
        }

        return [.. Items(parent, name, what).Select(item => item.ValueKind == JsonValueKind.String
            ? item.GetString()!
            : throw new ArgumentException($"{what} has a value in '{name}' that is not text."))];
    }

    private static string Text(JsonElement parent, string name, string what)
    {
        if (!parent.TryGetProperty(name, out var value)
            || value.ValueKind != JsonValueKind.String
            || string.IsNullOrWhiteSpace(value.GetString()))
        {
            throw new ArgumentException($"{what} needs the text '{name}'.");
        }

        return value.GetString()!;
    }

    private static void Require(bool condition, string message)
    {
        if (!condition)
        {
            throw new ArgumentException(message);
        }
    }

    [GeneratedRegex(
        @"^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?\z",
        RegexOptions.CultureInvariant)]
    private static partial Regex Fqdn();

    /// <summary>De regels in opbouw: per naam en per protocol met adres één regel.</summary>
    private sealed class Draft
    {
        private readonly Dictionary<string, (string Source, HashSet<EgressProtocol> Protocols)> names =
            new(StringComparer.Ordinal);

        private readonly Dictionary<(string Protocol, string Address), (string Source, SortedSet<int> Ports)> addresses = [];

        public void Name(string source, string host, string type, int port)
        {
            if (!names.TryGetValue(host, out var entry))
            {
                entry = (source, []);
                names.Add(host, entry);
            }

            entry.Protocols.Add(new EgressProtocol(type, port));
        }

        public void Address(string source, string protocol, string address, IEnumerable<int> ports)
        {
            if (!addresses.TryGetValue((protocol, address), out var entry))
            {
                entry = (source, []);
                addresses.Add((protocol, address), entry);
            }

            entry.Ports.UnionWith(ports);
        }

        public EgressRules Build()
        {
            var used = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var tagRule = new EgressApplicationRule(
                RuleName("platform-tag-" + EgressPlatform.FqdnTag, used),
                [],
                [EgressPlatform.FqdnTag],
                [new EgressProtocol("Https", 443)]);
            var application = names
                .OrderBy(pair => pair.Key, StringComparer.Ordinal)
                .Select(pair => new EgressApplicationRule(
                    RuleName($"{pair.Value.Source}-{pair.Key}", used),
                    [pair.Key],
                    [],
                    [.. pair.Value.Protocols.OrderBy(p => p.Type, StringComparer.Ordinal).ThenBy(p => p.Port)]))
                .ToList()
                .Append(tagRule)
                .OrderBy(rule => rule.Name, StringComparer.Ordinal)
                .ToList();
            var network = addresses
                .OrderBy(pair => pair.Key.Protocol, StringComparer.Ordinal)
                .ThenBy(pair => pair.Key.Address, StringComparer.Ordinal)
                .Select(pair => new EgressNetworkRule(
                    RuleName($"{pair.Value.Source}-{pair.Key.Protocol.ToLowerInvariant()}-{pair.Key.Address}", used),
                    pair.Key.Protocol,
                    [pair.Key.Address],
                    [.. pair.Value.Ports]))
                .ToList();
            return new EgressRules(application, network);
        }

        // Azure staat in een regelnaam letters, cijfers, '_', '.' en '-' toe, tot 80 tekens.
        private static string RuleName(string raw, HashSet<string> used)
        {
            var name = new string([.. raw.Replace("*.", "any.", StringComparison.Ordinal)
                .Select(c => char.IsAsciiLetterOrDigit(c) || c is '_' or '.' or '-' ? c : '-')]);
            if (name.Length > MaximumNameLength || used.Contains(name))
            {
                var hash = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(raw)))[..8];
                name = $"{name[..Math.Min(name.Length, MaximumNameLength - 9)]}-{hash}";
            }

            used.Add(name);
            return name;
        }
    }
}
