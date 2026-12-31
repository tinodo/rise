using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Rise.Core;
using Rise.Core.Network;
using Rise.Core.Ports;

namespace Rise.Azure;

/// <summary>
/// De centrale firewall van de examens. <c>AcceptedRules</c> zijn vreemde
/// regelcollecties ("groep/collectie") die een examensubnet mogen raken;
/// <c>AllowedDirectServiceTags</c> zijn servicetags die buiten de firewall om mogen
/// (standaard alleen WindowsVirtualDesktop).
/// </summary>
public sealed record AzureExamEgressSettings(
    string PolicyResourceId,
    int PriorityFrom = 1000,
    int PriorityTo = 1999,
    IReadOnlyList<string>? AcceptedRules = null,
    IReadOnlyList<string>? AllowedDirectServiceTags = null);

/// <summary>
/// De internettoegang van een examen via Azure Firewall Policy: een regelgroep
/// <c>rise-exam-…</c> per examen met alleen allow-regels vanaf de examensubnetten.
/// Schrijft niets zolang een subnet om de firewall heen kan of een andere regel
/// het examenverkeer verruimt.
/// </summary>
public sealed class AzureExamEgressGateway : IExamEgressGateway
{
    private const string GroupPrefix = "rise-exam-";
    private const string CollectionPrefix = "rise-";
    private const int MaximumAttempts = 5;
    private const int MaximumPages = 100;
    private const string NotRead = "Azure refused to read the network or the firewall.";
    private static readonly TimeSpan WriteTimeout = TimeSpan.FromMinutes(10);
    private static readonly string[] BusyMarkers =
        ["InProgress", "NotAllowedWhenUpdating", "AnotherOperation", "priority"];

    private static readonly Ipv4Range[] PrivateRanges =
    [
        Ipv4Range.Parse("10.0.0.0/8"),
        Ipv4Range.Parse("172.16.0.0/12"),
        Ipv4Range.Parse("192.168.0.0/16"),
        Ipv4Range.Parse("100.64.0.0/10"),
    ];

    private readonly ArmHttpClient client;
    private readonly string policyId;
    private readonly int priorityFrom;
    private readonly int priorityTo;
    private readonly HashSet<string> accepted;
    private readonly HashSet<string> directTags;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;

    public AzureExamEgressGateway(
        ArmHttpClient client,
        AzureExamEgressSettings settings,
        Func<TimeSpan, CancellationToken, Task>? delay = null)
    {
        this.client = client ?? throw new ArgumentNullException(nameof(client));
        ArgumentNullException.ThrowIfNull(settings);
        policyId = RequireType(settings.PolicyResourceId, "firewallPolicies", null, nameof(settings));
        if (settings.PriorityFrom < 100
            || settings.PriorityTo > 65000
            || settings.PriorityFrom > settings.PriorityTo)
        {
            throw new ArgumentException(
                "Rule collection group priorities must be a range within 100-65000.",
                nameof(settings));
        }

        priorityFrom = settings.PriorityFrom;
        priorityTo = settings.PriorityTo;
        accepted = new HashSet<string>(settings.AcceptedRules ?? [], StringComparer.OrdinalIgnoreCase);
        directTags = new HashSet<string>(
            settings.AllowedDirectServiceTags ?? [EgressPlatform.FqdnTag],
            StringComparer.OrdinalIgnoreCase);
        this.delay = delay ?? Task.Delay;
    }

    public async Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> CheckAsync(
        ExamEgressRequest request,
        CancellationToken cancellationToken)
    {
        Validate(request);
        var calls = new ArmCalls(client);
        var assessment = await AssessAsync(calls, request, cancellationToken).ConfigureAwait(false);
        return assessment is null
            ? Refused<IReadOnlyList<ExamEgressFinding>>(calls, NotRead)
            : calls.Success<IReadOnlyList<ExamEgressFinding>>(assessment.Findings);
    }

    public async Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> EnsureAsync(
        ExamEgressRequest request,
        CancellationToken cancellationToken)
    {
        Validate(request);
        var calls = new ArmCalls(client);
        var assessment = await AssessAsync(calls, request, cancellationToken).ConfigureAwait(false);
        if (assessment is null)
        {
            return Refused<IReadOnlyList<ExamEgressFinding>>(calls, NotRead);
        }

        if (assessment.Findings.Any(finding => finding.Blocking))
        {
            return calls.Success<IReadOnlyList<ExamEgressFinding>>(assessment.Findings);
        }

        var uri = GroupUri(request.ExamId);
        var priority = assessment.Priority!.Value;
        JsonObject body;
        for (var attempt = 1; ; attempt++)
        {
            body = Group(request.Rules, assessment.Sources, priority);
            var written = await calls.SendAsync(
                    HttpMethod.Put,
                    uri,
                    GovernorCallKind.ArmWrite,
                    cancellationToken,
                    body)
                .ConfigureAwait(false);
            if (written.Succeeded)
            {
                var finished = await CompleteAsync(calls, written, uri, null, cancellationToken)
                    .ConfigureAwait(false);
                if (finished is null)
                {
                    return TimedOut<IReadOnlyList<ExamEgressFinding>>(calls);
                }

                written = finished;
                if (!Failed(written))
                {
                    break;
                }
            }

            if (attempt >= MaximumAttempts || !IsTransient(written))
            {
                return Refused<IReadOnlyList<ExamEgressFinding>>(
                    calls,
                    "Azure did not accept the rules of the exam.",
                    written.ReadErrorCode() ?? "EgressRulesNotWritten");
            }

            await delay(written.RetryAfter ?? TimeSpan.FromSeconds(15 * attempt), cancellationToken)
                .ConfigureAwait(false);
            if (Mentions(written, "priority"))
            {
                var again = await AssessAsync(calls, request, cancellationToken).ConfigureAwait(false);
                if (again is null)
                {
                    return Refused<IReadOnlyList<ExamEgressFinding>>(calls, NotRead);
                }

                if (again.Findings.Any(finding => finding.Blocking))
                {
                    return calls.Success<IReadOnlyList<ExamEgressFinding>>(again.Findings);
                }

                assessment = again;
                priority = again.Priority!.Value;
            }
        }

        var current = await ReadAsync(calls, uri, cancellationToken).ConfigureAwait(false);
        if (current is null)
        {
            return Refused<IReadOnlyList<ExamEgressFinding>>(calls, NotRead);
        }

        if (!Is(current["properties"]?["provisioningState"], "Succeeded")
            || !string.Equals(Canonical(current), Canonical(body), StringComparison.OrdinalIgnoreCase))
        {
            return calls.Failure<IReadOnlyList<ExamEgressFinding>>(
                "EgressRulesNotConfirmed",
                "The rule collection group does not contain exactly the requested rules.");
        }

        return calls.Success<IReadOnlyList<ExamEgressFinding>>(assessment.Findings);
    }

    public async Task<PortCallResult<bool>> RemoveAsync(
        string examId,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        var calls = new ArmCalls(client);
        var uri = GroupUri(examId);
        var current = await calls.SendAsync(HttpMethod.Get, uri, GovernorCallKind.ArmRead, cancellationToken)
            .ConfigureAwait(false);
        if (current.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(true);
        }

        if (!current.Succeeded)
        {
            return Refused<bool>(calls, NotRead);
        }

        if (!IsOwnGroup(Parse(current)))
        {
            return calls.Failure<bool>(
                "RuleGroupNotOwned",
                "The rule collection group of this exam was not made by RISE.");
        }

        for (var attempt = 1; ; attempt++)
        {
            var removal = await calls.SendAsync(HttpMethod.Delete, uri, GovernorCallKind.ArmDelete, cancellationToken)
                .ConfigureAwait(false);
            if (removal.Succeeded)
            {
                var finished = await CompleteAsync(calls, removal, uri, HttpStatusCode.NotFound, cancellationToken)
                    .ConfigureAwait(false);
                if (finished is null)
                {
                    return TimedOut<bool>(calls);
                }

                removal = finished;
            }

            if (removal.StatusCode == HttpStatusCode.NotFound || !Failed(removal))
            {
                break;
            }

            if (attempt >= MaximumAttempts || !IsTransient(removal))
            {
                return Refused<bool>(
                    calls,
                    "Azure did not remove the rules of the exam.",
                    removal.ReadErrorCode() ?? "EgressRulesNotRemoved");
            }

            await delay(removal.RetryAfter ?? TimeSpan.FromSeconds(15 * attempt), cancellationToken)
                .ConfigureAwait(false);
        }

        var after = await calls.SendAsync(HttpMethod.Get, uri, GovernorCallKind.ArmRead, cancellationToken)
            .ConfigureAwait(false);
        if (after.StatusCode == HttpStatusCode.NotFound)
        {
            return calls.Success(true);
        }

        return after.Succeeded
            ? calls.Failure<bool>("EgressRulesStillPresent", "The rule collection group still exists after the delete request.")
            : Refused<bool>(calls, NotRead);
    }

    // Azure's error texts can name resources of the hub, and reports and logs may be public:
    // keep Azure's error code, never its text.
    private static PortCallResult<T> Refused<T>(ArmCalls calls, string message, string? code = null) =>
        calls.Failure<T>(code, message);

    // Null means a read failed; the last response in calls says why.
    private async Task<Assessment?> AssessAsync(
        ArmCalls calls,
        ExamEgressRequest request,
        CancellationToken cancellationToken)
    {
        var findings = new List<ExamEgressFinding>();
        var policies = new List<(string Id, JsonNode Policy)>();
        for (var id = policyId; id is not null && policies.Count < 6;)
        {
            var policy = await ReadAsync(calls, Url(id), cancellationToken).ConfigureAwait(false);
            if (policy is null)
            {
                return null;
            }

            policies.Add((id, policy));
            id = (string?)policy["properties"]?["basePolicy"]?["id"];
        }

        var firewalls = new HashSet<uint>();
        foreach (var reference in Items(policies[0].Policy["properties"]?["firewalls"]))
        {
            var firewall = await ReadAsync(calls, Url((string)reference["id"]!), cancellationToken)
                .ConfigureAwait(false);
            if (firewall is null)
            {
                return null;
            }

            firewalls.UnionWith(PrivateAddresses(firewall));
        }

        if (firewalls.Count == 0)
        {
            findings.Add(new ExamEgressFinding(
                "NoFirewall",
                "No firewall with a private IP address uses the firewall policy.",
                Blocking: true));
        }

        var prefixes = new List<(string Text, Ipv4Range Range)>();
        foreach (var subnet in request.Subnets.DistinctBy(s => s.SubnetResourceId, StringComparer.OrdinalIgnoreCase))
        {
            if (!await CheckSubnetAsync(calls, subnet, firewalls, findings, prefixes, cancellationToken)
                    .ConfigureAwait(false))
            {
                return null;
            }
        }

        var exam = prefixes.Select(prefix => prefix.Range).ToList();
        var ownGroup = GroupName(request.ExamId);
        var taken = new HashSet<int>();
        int? current = null;
        var ipGroups = new Dictionary<string, IReadOnlyList<string>>(StringComparer.OrdinalIgnoreCase);
        for (var index = 0; index < policies.Count; index++)
        {
            var groups = await ListAsync(calls, Url(policies[index].Id, "/ruleCollectionGroups"), cancellationToken)
                .ConfigureAwait(false);
            if (groups is null)
            {
                return null;
            }

            foreach (var group in groups)
            {
                var name = (string?)group["name"] ?? string.Empty;
                var priority = (int?)group["properties"]?["priority"];
                if (index == 0 && priority is { } used)
                {
                    taken.Add(used);
                }

                if (index == 0 && string.Equals(name, ownGroup, StringComparison.OrdinalIgnoreCase))
                {
                    current = priority;
                    if (!IsOwnGroup(group))
                    {
                        findings.Add(new ExamEgressFinding(
                            "RuleGroupNotOwned",
                            $"The rule collection group '{name}' exists but was not made by RISE.",
                            Blocking: true));
                    }

                    continue;
                }

                if (!await CheckGroupAsync(calls, name, group, exam, ipGroups, findings, cancellationToken)
                        .ConfigureAwait(false))
                {
                    return null;
                }
            }
        }

        current ??= Enumerable.Range(priorityFrom, priorityTo - priorityFrom + 1)
            .Where(priority => !taken.Contains(priority))
            .Select(priority => (int?)priority)
            .FirstOrDefault();
        if (current is null)
        {
            findings.Add(new ExamEgressFinding(
                "NoFreePriority",
                $"No rule collection group priority is free between {priorityFrom} and {priorityTo}.",
                Blocking: true));
        }

        return new Assessment(
            findings,
            [.. prefixes.Select(prefix => prefix.Text).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal)],
            current);
    }

    private async Task<bool> CheckSubnetAsync(
        ArmCalls calls,
        ExamEgressSubnet subnet,
        HashSet<uint> firewalls,
        List<ExamEgressFinding> findings,
        List<(string Text, Ipv4Range Range)> prefixes,
        CancellationToken cancellationToken)
    {
        void Block(string code, string message) =>
            findings.Add(new ExamEgressFinding(code, message, Blocking: true, subnet.Region));

        var subnetId = RequireType(subnet.SubnetResourceId, "virtualNetworks", "subnets", nameof(subnet));
        var response = await calls.SendAsync(HttpMethod.Get, Url(subnetId), GovernorCallKind.ArmRead, cancellationToken)
            .ConfigureAwait(false);
        if (response.StatusCode == HttpStatusCode.NotFound)
        {
            Block("SubnetNotFound", "The exam subnet does not exist.");
            return true;
        }

        if (!response.Succeeded)
        {
            return false;
        }

        var properties = Parse(response)["properties"]
            ?? throw new InvalidDataException("ARM returned a subnet without properties.");
        var ranges = new List<Ipv4Range>();
        foreach (var text in Values(properties, "addressPrefix", "addressPrefixes"))
        {
            if (text.Contains(':', StringComparison.Ordinal))
            {
                Block("SubnetHasIpv6", "The exam subnet has an IPv6 prefix, which the central firewall cannot filter.");
            }
            else
            {
                var range = Ipv4Range.TryParse(text, out var parsed)
                    ? parsed
                    : throw new InvalidDataException("ARM returned a subnet prefix that is not IPv4.");
                ranges.Add(range);
                prefixes.Add((text, range));
            }
        }

        if (ranges.Count == 0)
        {
            Block("SubnetWithoutPrefix", "The exam subnet has no IPv4 address prefix.");
        }

        if ((string?)properties["networkSecurityGroup"]?["id"] is { } nsgId)
        {
            var nsg = await ReadAsync(calls, Url(nsgId), cancellationToken).ConfigureAwait(false);
            if (nsg is null)
            {
                return false;
            }

            CheckSecurityRules(nsg, subnet.Region, ranges, findings);
        }
        else
        {
            Block("NoNetworkSecurityGroup", "The exam subnet has no network security group.");
        }

        if ((string?)properties["routeTable"]?["id"] is { } tableId)
        {
            var table = await ReadAsync(calls, Url(tableId), cancellationToken).ConfigureAwait(false);
            if (table is null)
            {
                return false;
            }

            CheckRoutes(table, firewalls, Block);
        }
        else
        {
            Block("NoRouteTable", "The exam subnet has no route table that sends traffic to the central firewall.");
        }

        if (properties["serviceEndpoints"] is JsonArray { Count: > 0 })
        {
            Block("ServiceEndpoints", "The exam subnet has service endpoints, which bypass the central firewall.");
        }

        var network = subnetId[..subnetId.LastIndexOf("/subnets/", StringComparison.OrdinalIgnoreCase)];
        var vnet = await ReadAsync(calls, Url(network), cancellationToken).ConfigureAwait(false);
        if (vnet is null)
        {
            return false;
        }

        if (vnet["properties"]?["dhcpOptions"]?["dnsServers"] is JsonArray { Count: > 0 })
        {
            Block("CustomDns", "The exam virtual network uses its own DNS servers; an exam needs Azure DNS.");
        }

        return true;
    }

    // Private addresses must be denied outbound before any rule can allow them.
    private static void CheckSecurityRules(
        JsonNode nsg,
        string region,
        IReadOnlyList<Ipv4Range> subnet,
        List<ExamEgressFinding> findings)
    {
        var rules = Items(nsg["properties"]?["securityRules"])
            .Select(rule => rule["properties"]
                ?? throw new InvalidDataException("ARM returned a security rule without properties."))
            .OrderBy(rule => (int?)rule["priority"] ?? int.MaxValue)
            .ToList();
        var denied = new List<Ipv4Range>();
        var inboundDenied = false;
        foreach (var rule in rules)
        {
            var allow = Is(rule["access"], "Allow");
            var sources = Values(rule, "sourceAddressPrefix", "sourceAddressPrefixes");
            if (Is(rule["direction"], "Inbound"))
            {
                inboundDenied |= !allow
                    && IsEverything(rule)
                    && sources.Any(source => source == "*" || Is(source, "VirtualNetwork"));
                continue;
            }

            var destinations = Values(rule, "destinationAddressPrefix", "destinationAddressPrefixes");
            if (allow)
            {
                // An application security group names private network interfaces.
                var reached = destinations.Count == 0 ? PrivateRanges : destinations.SelectMany(PrivatePart);
                var applies = sources.Count == 0
                    || sources.Any(source => source == "*" || Is(source, "VirtualNetwork")
                        || (Ipv4Range.TryParse(source, out var range) && subnet.Any(range.Overlaps)));
                if (applies && reached.Any(part => !part.IsCoveredBy(denied)))
                {
                    findings.Add(new ExamEgressFinding(
                        "PrivateAllowed",
                        $"Outbound rule with priority {(int?)rule["priority"]} of the network security group allows private addresses.",
                        Blocking: true,
                        region));
                }
            }
            else if (IsEverything(rule) && Covers(sources, subnet))
            {
                denied.AddRange(destinations
                    .Where(destination => !Is(destination, "VirtualNetwork"))
                    .SelectMany(PrivatePart));
            }
        }

        if (PrivateRanges.Any(range => !range.IsCoveredBy(denied)))
        {
            findings.Add(new ExamEgressFinding(
                "PrivateNotDenied",
                "The network security group does not deny outbound traffic to 10/8, 172.16/12, 192.168/16 and 100.64/10.",
                Blocking: true,
                region));
        }

        if (!inboundDenied)
        {
            findings.Add(new ExamEgressFinding(
                "InboundAllowed",
                "The network security group does not deny inbound traffic from other virtual networks.",
                Blocking: false,
                region));
        }
    }

    private void CheckRoutes(JsonNode table, HashSet<uint> firewalls, Action<string, string> block)
    {
        if ((bool?)table["properties"]?["disableBgpRoutePropagation"] != true)
        {
            block("GatewayRoutePropagation", "The route table of the exam subnet still accepts routes from a gateway.");
        }

        var toFirewall = false;
        foreach (var route in Items(table["properties"]?["routes"]).Select(route => route["properties"]))
        {
            var prefix = (string?)route?["addressPrefix"] ?? string.Empty;
            var hop = (string?)route?["nextHopType"] ?? string.Empty;
            var viaFirewall = Is(hop, "VirtualAppliance")
                && Ipv4Range.TryParse((string?)route?["nextHopIpAddress"], out var address)
                && firewalls.Contains(address.First);
            if (prefix == "0.0.0.0/0")
            {
                toFirewall = viaFirewall;
            }
            else if (!viaFirewall
                && !Is(hop, "None")
                && !IsPrivate(prefix)
                && !(Is(hop, "Internet") && directTags.Contains(prefix)))
            {
                block("RouteAroundFirewall", $"A route with next hop {hop} bypasses the central firewall.");
            }
        }

        if (!toFirewall)
        {
            block("NoDefaultRouteToFirewall", "The default route of the exam subnet does not point to the central firewall.");
        }
    }

    private async Task<bool> CheckGroupAsync(
        ArmCalls calls,
        string groupName,
        JsonNode group,
        IReadOnlyList<Ipv4Range> exam,
        Dictionary<string, IReadOnlyList<string>> ipGroups,
        List<ExamEgressFinding> findings,
        CancellationToken cancellationToken)
    {
        foreach (var collection in Items(group["properties"]?["ruleCollections"]))
        {
            var label = $"{groupName}/{(string?)collection["name"]}";
            var nat = Is(collection["ruleCollectionType"], "FirewallPolicyNatRuleCollection");
            var overlaps = false;
            foreach (var rule in Items(collection["rules"]))
            {
                if (nat)
                {
                    overlaps = (string?)rule["translatedAddress"] is { } translated
                        && Overlaps(translated, exam);
                }
                else
                {
                    var sources = Values(rule, "sourceAddress", "sourceAddresses");
                    foreach (var id in Values(rule, "sourceIpGroup", "sourceIpGroups"))
                    {
                        if (!ipGroups.TryGetValue(id, out var members))
                        {
                            var ipGroup = await ReadAsync(calls, Url(id), cancellationToken).ConfigureAwait(false);
                            if (ipGroup is null)
                            {
                                return false;
                            }

                            members = Values(ipGroup["properties"]!, "ipAddress", "ipAddresses");
                            ipGroups.Add(id, members);
                        }

                        sources.AddRange(members);
                    }

                    overlaps = sources.Any(source => Overlaps(source, exam));
                }

                if (overlaps)
                {
                    break;
                }
            }

            if (!overlaps)
            {
                continue;
            }

            if (!nat && Is(collection["action"]?["type"], "Deny"))
            {
                findings.Add(new ExamEgressFinding(
                    "ForeignDeny",
                    $"Rule collection '{label}' of the firewall policy denies some exam traffic.",
                    Blocking: false));
            }
            else if (!accepted.Contains(label))
            {
                findings.Add(new ExamEgressFinding(
                    nat ? "ForeignDnat" : "ForeignAllow",
                    nat
                        ? $"Rule collection '{label}' of the firewall policy forwards inbound traffic into an exam subnet."
                        : $"Rule collection '{label}' of the firewall policy allows traffic from an exam subnet.",
                    Blocking: true));
            }
        }

        return true;
    }

    private static JsonObject Group(EgressRules rules, IReadOnlyList<string> sources, int priority)
    {
        static JsonArray Texts(IEnumerable<string> values) => [.. values.Select(value => (JsonNode)value)];

        JsonObject Collection(string name, int collectionPriority, IEnumerable<JsonObject> entries) => new()
        {
            ["ruleCollectionType"] = "FirewallPolicyFilterRuleCollection",
            ["name"] = name,
            ["priority"] = collectionPriority,
            ["action"] = new JsonObject { ["type"] = "Allow" },
            ["rules"] = new JsonArray([.. entries]),
        };

        var collections = new JsonArray();
        if (rules.Network.Count > 0)
        {
            collections.Add(Collection("rise-network", 200, rules.Network.Select(rule => new JsonObject
            {
                ["ruleType"] = "NetworkRule",
                ["name"] = rule.Name,
                ["ipProtocols"] = Texts([rule.Protocol]),
                ["sourceAddresses"] = Texts(sources),
                ["destinationAddresses"] = Texts(rule.DestinationAddresses),
                ["destinationPorts"] = Texts(rule.Ports.Select(port => port.ToString(CultureInfo.InvariantCulture))),
            })));
        }

        if (rules.Application.Count > 0)
        {
            collections.Add(Collection("rise-application", 300, rules.Application.Select(rule =>
            {
                var entry = new JsonObject
                {
                    ["ruleType"] = "ApplicationRule",
                    ["name"] = rule.Name,
                    ["sourceAddresses"] = Texts(sources),
                    ["protocols"] = new JsonArray([.. rule.Protocols.Select(protocol => new JsonObject
                    {
                        ["protocolType"] = protocol.Type,
                        ["port"] = protocol.Port,
                    })]),
                };
                if (rule.FqdnTags.Count > 0)
                {
                    entry["fqdnTags"] = Texts(rule.FqdnTags);
                }
                else
                {
                    entry["targetFqdns"] = Texts(rule.TargetFqdns);
                }

                return entry;
            })));
        }

        return new JsonObject
        {
            ["properties"] = new JsonObject
            {
                ["priority"] = priority,
                ["ruleCollections"] = collections,
            },
        };
    }

    // The fields that define what a rule allows, order-independent; Azure adds empty ones.
    private static string Canonical(JsonNode group)
    {
        string[] fields =
        [
            "ruleType", "name", "sourceAddresses", "sourceIpGroups", "targetFqdns", "targetUrls",
            "webCategories", "fqdnTags", "ipProtocols", "destinationAddresses", "destinationIpGroups",
            "destinationFqdns", "destinationPorts",
        ];

        static string Flat(JsonNode? node) => node is JsonArray array
            ? string.Join(',', array.Select(item => item?.ToString()).Order(StringComparer.OrdinalIgnoreCase))
            : node?.ToString() ?? string.Empty;

        var lines = new List<string> { $"priority|{group["properties"]?["priority"]}" };
        foreach (var collection in Items(group["properties"]?["ruleCollections"]))
        {
            var head = $"{collection["name"]}|{collection["priority"]}|{collection["action"]?["type"]}";
            lines.Add(head);
            foreach (var rule in Items(collection["rules"]))
            {
                var protocols = Items(rule["protocols"])
                    .Select(protocol => $"{protocol["protocolType"]}:{protocol["port"]}")
                    .Order(StringComparer.OrdinalIgnoreCase);
                lines.Add($"{head}|{string.Join('|', fields.Select(field => Flat(rule[field])))}|{string.Join(',', protocols)}");
            }
        }

        return string.Join('\n', lines.Order(StringComparer.OrdinalIgnoreCase));
    }

    private static IEnumerable<uint> PrivateAddresses(JsonNode firewall)
    {
        var properties = firewall["properties"];
        var addresses = Items(properties?["ipConfigurations"])
            .Select(configuration => (string?)configuration["properties"]?["privateIPAddress"])
            .Append((string?)properties?["hubIPAddresses"]?["privateIPAddress"]);
        foreach (var text in addresses)
        {
            if (Ipv4Range.TryParse(text, out var address))
            {
                yield return address.First;
            }
        }
    }

    private static IEnumerable<Ipv4Range> PrivatePart(string value)
    {
        if (value == "*" || Is(value, "VirtualNetwork"))
        {
            return PrivateRanges;
        }

        return Ipv4Range.TryParse(value, out var range)
            ? PrivateRanges.Where(range.Overlaps).Select(part =>
                new Ipv4Range(Math.Max(part.First, range.First), Math.Min(part.Last, range.Last)))
            : [];
    }

    private static bool IsPrivate(string prefix) =>
        Ipv4Range.TryParse(prefix, out var range) && PrivateRanges.Any(part => part.Contains(range));

    // Unknown notations count as overlapping; an IPv6 source cannot be an exam VM.
    private static bool Overlaps(string source, IReadOnlyList<Ipv4Range> exam) =>
        source == "*"
        || (Ipv4Range.TryParse(source, out var range)
            ? exam.Any(range.Overlaps)
            : !source.Contains(':', StringComparison.Ordinal));

    private static bool Covers(IReadOnlyList<string> sources, IReadOnlyList<Ipv4Range> subnet)
    {
        if (sources.Any(source => source == "*" || Is(source, "VirtualNetwork")))
        {
            return true;
        }

        var ranges = sources
            .Select(source => Ipv4Range.TryParse(source, out var range) ? range : (Ipv4Range?)null)
            .OfType<Ipv4Range>()
            .ToList();
        return subnet.All(range => range.IsCoveredBy(ranges));
    }

    private static bool IsEverything(JsonNode rule) =>
        Is(rule["protocol"], "*")
        && Values(rule, "destinationPortRange", "destinationPortRanges").Contains("*")
        && Values(rule, "sourcePortRange", "sourcePortRanges").Contains("*");

    private static bool IsOwnGroup(JsonNode group) =>
        Items(group["properties"]?["ruleCollections"]).All(collection =>
            ((string?)collection["name"])?.StartsWith(CollectionPrefix, StringComparison.Ordinal) == true);

    private async Task<ArmHttpResponse?> CompleteAsync(
        ArmCalls calls,
        ArmHttpResponse initial,
        Uri resourceUri,
        HttpStatusCode? completionOnNotFound,
        CancellationToken cancellationToken)
    {
        var operation = initial.OperationUri ?? (initial.OperationCompleted() ? null : resourceUri);
        if (operation is null)
        {
            return initial;
        }

        try
        {
            return await client.WaitForCompletionAsync(
                    operation,
                    WriteTimeout,
                    cancellationToken,
                    completionOnNotFound,
                    _ => calls.AddCost(GovernorCallKind.ArmRead),
                    resourceUri,
                    initial.RetryAfter)
                .ConfigureAwait(false);
        }
        catch (TimeoutException)
        {
            return null;
        }
    }

    private static PortCallResult<T> TimedOut<T>(ArmCalls calls) =>
        calls.Failure<T>("EgressWriteTimeout", "The firewall did not finish the rule change in time.");

    private static bool Failed(ArmHttpResponse response) =>
        !response.Succeeded
        || response.ReadOperationStatus() is { } status
            && (Is(status, "Failed") || Is(status, "Canceled"));

    private static bool IsTransient(ArmHttpResponse response) =>
        response.StatusCode is HttpStatusCode.Conflict or HttpStatusCode.TooManyRequests
        || response.StatusCodeNumber >= 500
        || BusyMarkers.Any(marker => Mentions(response, marker));

    private static bool Mentions(ArmHttpResponse response, string text) =>
        $"{response.ReadErrorCode()} {response.ReadErrorMessage()}".Contains(text, StringComparison.OrdinalIgnoreCase);

    private static async Task<JsonNode?> ReadAsync(ArmCalls calls, Uri uri, CancellationToken cancellationToken)
    {
        var response = await calls.SendAsync(HttpMethod.Get, uri, GovernorCallKind.ArmRead, cancellationToken)
            .ConfigureAwait(false);
        return response.Succeeded ? Parse(response) : null;
    }

    private static async Task<List<JsonNode>?> ListAsync(ArmCalls calls, Uri uri, CancellationToken cancellationToken)
    {
        var items = new List<JsonNode>();
        var next = uri;
        for (var page = 0; next is not null; page++)
        {
            if (page == MaximumPages)
            {
                throw new InvalidDataException("ARM pagination exceeded the maximum page count.");
            }

            var body = await ReadAsync(calls, next, cancellationToken).ConfigureAwait(false);
            if (body is null)
            {
                return null;
            }

            items.AddRange(Items(body["value"]));
            next = (string?)body["nextLink"] is { Length: > 0 } link ? new Uri(link) : null;
        }

        return items;
    }

    private static JsonNode Parse(ArmHttpResponse response) =>
        JsonNode.Parse(response.Body) ?? throw new InvalidDataException("ARM returned an empty JSON body.");

    private static IEnumerable<JsonNode> Items(JsonNode? node) =>
        node is JsonArray array ? array.OfType<JsonNode>() : [];

    private static List<string> Values(JsonNode node, string single, string plural)
    {
        var values = Items(node[plural]).Select(value => (string?)value).OfType<string>().ToList();
        if ((string?)node[single] is { Length: > 0 } one)
        {
            values.Add(one);
        }

        return values;
    }

    private static bool Is(JsonNode? node, string value) => Is((string?)node, value);

    private static bool Is(string? left, string right) =>
        string.Equals(left, right, StringComparison.OrdinalIgnoreCase);

    private Uri GroupUri(string examId) =>
        Url(policyId, "/ruleCollectionGroups/" + Uri.EscapeDataString(GroupName(examId)));

    // One group per exam; the hash keeps exam IDs apart that clean to the same name.
    private static string GroupName(string examId)
    {
        var safe = new string([.. examId.Select(c => char.IsAsciiLetterOrDigit(c) || c is '-' or '_' or '.' ? c : '-')]);
        var name = GroupPrefix + safe;
        if (name.Length <= 80 && safe == examId && (char.IsAsciiLetterOrDigit(name[^1]) || name[^1] == '_'))
        {
            return name;
        }

        var hash = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(examId)))[..8];
        return $"{name[..Math.Min(name.Length, 71)]}-{hash}";
    }

    private static Uri Url(string resourceId, string suffix = "")
    {
        var parts = ArmResourceId.RequireRelative(resourceId).TrimEnd('/').Split('/');
        if (parts.Skip(1).Any(part => !AvdResourceId.IsName(part)))
        {
            throw new InvalidDataException("An ARM ID has an empty or relative segment.");
        }

        var path = string.Join('/', parts.Select(Uri.EscapeDataString));
        return new Uri($"{ArmHttpClient.ManagementEndpoint}{path}{suffix}?api-version={ArmApiVersions.Network}");
    }

    private static string RequireType(string resourceId, string type, string? child, string parameterName)
    {
        var id = ArmResourceId.RequireRelative(resourceId, parameterName).TrimEnd('/');
        var parts = id.Split('/');
        if (parts.Length != (child is null ? 9 : 11)
            || !Is(parts[1], "subscriptions")
            || !Is(parts[3], "resourceGroups")
            || !Is(parts[6], "Microsoft.Network")
            || !Is(parts[7], type)
            || (child is not null && !Is(parts[9], child))
            || parts.Skip(1).Any(part => !AvdResourceId.IsName(part)))
        {
            throw new ArgumentException(
                $"The ID must name a Microsoft.Network/{type}{(child is null ? string.Empty : "/" + child)} resource.",
                parameterName);
        }

        return id;
    }

    private static void Validate(ExamEgressRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        ArgumentException.ThrowIfNullOrWhiteSpace(request.ExamId);
        ArgumentNullException.ThrowIfNull(request.Rules);
        ArgumentNullException.ThrowIfNull(request.Subnets);
        if (request.Subnets.Count == 0)
        {
            throw new ArgumentException("An exam needs at least one subnet.", nameof(request));
        }
    }

    private sealed record Assessment(
        List<ExamEgressFinding> Findings,
        IReadOnlyList<string> Sources,
        int? Priority);
}
