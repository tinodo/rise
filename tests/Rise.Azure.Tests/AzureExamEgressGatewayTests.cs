using System.Net;
using System.Text.Json.Nodes;
using Rise.Core.Network;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureExamEgressGatewayTests
{
    private const string Hub =
        "/subscriptions/00000000-0000-0000-0000-000000000202/resourceGroups/rg-hub/providers/Microsoft.Network";
    private const string Exam =
        "/subscriptions/00000000-0000-0000-0000-000000000201/resourceGroups/rg-exam/providers/Microsoft.Network";
    private const string Policy = Hub + "/firewallPolicies/policy-hub";
    private const string Vnet = Exam + "/virtualNetworks/vnet-exam";
    private const string Subnet = Vnet + "/subnets/exam";
    private const string Nsg = Exam + "/networkSecurityGroups/nsg-exam";
    private const string Table = Exam + "/routeTables/rt-exam";
    private const string Group = Policy + "/ruleCollectionGroups/rise-exam-exam-42";

    private static readonly ExamEgressRequest Request = new(
        "exam-42",
        new EgressRules(
            [new EgressApplicationRule("avd", [], ["WindowsVirtualDesktop"], [new EgressProtocol("Https", 443)])],
            [new EgressNetworkRule("kms", "TCP", ["20.118.99.224"], [1688])]),
        [new ExamEgressSubnet("swedencentral", Subnet)]);

    [TestMethod]
    public async Task Ways_around_the_firewall_block_and_nothing_is_written()
    {
        var azure = HealthyHub();
        azure.Set(Subnet, """
            {"properties":{"addressPrefix":"172.20.1.0/24","serviceEndpoints":[{"service":"Microsoft.Storage"}],
            "routeTable":{"id":"TABLE"}}}
            """.Replace("TABLE", Table));
        azure.Set(Table, """
            {"properties":{"disableBgpRoutePropagation":false,"routes":[
            {"properties":{"addressPrefix":"0.0.0.0/0","nextHopType":"Internet"}}]}}
            """);
        azure.Set(Vnet, """{"properties":{"dhcpOptions":{"dnsServers":["10.1.0.53"]}}}""");
        azure.Set(Policy + "/ruleCollectionGroups/Manual", GroupJson(1100, "AllowAll", "Allow", "*"));
        var gateway = Gateway(azure);

        var check = await gateway.CheckAsync(Request, CancellationToken.None);
        var ensure = await gateway.EnsureAsync(Request, CancellationToken.None);

        Assert.IsTrue(check.Succeeded, check.AzureErrorMessage);
        var blocking = check.Value!.Where(finding => finding.Blocking).ToList();
        CollectionAssert.AreEquivalent(
            new[]
            {
                "NoNetworkSecurityGroup", "ServiceEndpoints", "GatewayRoutePropagation",
                "NoDefaultRouteToFirewall", "CustomDns", "ForeignAllow",
            },
            blocking.Select(finding => finding.Code).ToArray());
        Assert.IsTrue(blocking.Where(finding => finding.Code != "ForeignAllow")
            .All(finding => finding.Region == "swedencentral"));
        StringAssert.Contains(blocking.Single(finding => finding.Code == "ForeignAllow").Message, "Manual/AllowAll");
        Assert.IsTrue(ensure.Succeeded, ensure.AzureErrorMessage);
        Assert.IsTrue(ensure.Value!.Any(finding => finding.Blocking));
        Assert.IsFalse(azure.Requests.Any(request => request.Method != HttpMethod.Get));
    }

    [TestMethod]
    public async Task Ensure_writes_only_the_exam_sources_and_confirms_the_group()
    {
        var azure = HealthyHub();
        var gateway = Gateway(azure);

        var result = await gateway.EnsureAsync(Request, CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        Assert.IsFalse(result.Value!.Any(finding => finding.Blocking),
            string.Join("; ", result.Value!.Select(finding => finding.Message)));
        var put = azure.Requests.Single(request => request.Method == HttpMethod.Put);
        Assert.AreEqual(Group, put.Path);
        var properties = JsonNode.Parse(put.Body!)!["properties"]!;
        Assert.AreEqual(1001, (int)properties["priority"]!);
        var collections = properties["ruleCollections"]!.AsArray();
        CollectionAssert.AreEqual(
            new[] { "rise-network", "rise-application" },
            collections.Select(collection => (string)collection!["name"]!).ToArray());
        foreach (var rule in collections.SelectMany(collection => collection!["rules"]!.AsArray()))
        {
            CollectionAssert.AreEqual(
                new[] { "172.20.1.0/24" },
                rule!["sourceAddresses"]!.AsArray().Select(source => (string)source!).ToArray());
        }
    }

    [TestMethod]
    public async Task Allowing_private_addresses_in_the_subnet_blocks_even_with_accepted_hub_rules()
    {
        var azure = HealthyHub();
        azure.Set(Nsg, """
            {"properties":{"securityRules":[
            {"properties":{"priority":90,"direction":"Outbound","access":"Allow","protocol":"*",
            "sourceAddressPrefix":"*","sourcePortRange":"*","destinationAddressPrefix":"VirtualNetwork",
            "destinationPortRange":"*"}},DENY]}}
            """.Replace("DENY", DenyPrivate));
        azure.Set(Policy + "/ruleCollectionGroups/Manual", GroupJson(1100, "AllowAll", "Allow", "*"));
        var gateway = Gateway(azure, ["Manual/AllowAll"]);

        var result = await gateway.CheckAsync(Request, CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        CollectionAssert.AreEqual(
            new[] { "PrivateAllowed" },
            result.Value!.Where(finding => finding.Blocking).Select(finding => finding.Code).ToArray());
    }

    [TestMethod]
    public async Task Remove_deletes_only_a_group_that_rise_made()
    {
        var azure = HealthyHub();
        azure.Set(Group, GroupJson(1001, "Manual", "Allow", "172.20.1.0/24"));
        var gateway = Gateway(azure);

        var foreign = await gateway.RemoveAsync("exam-42", CancellationToken.None);
        azure.Set(Group, GroupJson(1001, "rise-network", "Allow", "172.20.1.0/24"));
        var own = await gateway.RemoveAsync("exam-42", CancellationToken.None);
        var missing = await gateway.RemoveAsync("exam-42", CancellationToken.None);

        Assert.AreEqual("RuleGroupNotOwned", foreign.AzureErrorCode);
        Assert.IsTrue(own.Succeeded, own.AzureErrorMessage);
        Assert.IsTrue(missing.Succeeded, missing.AzureErrorMessage);
        Assert.AreEqual(Group, azure.Requests.Single(request => request.Method == HttpMethod.Delete).Path);
    }

    [TestMethod]
    public async Task A_refused_read_keeps_Azures_code_but_not_its_text()
    {
        var azure = HealthyHub();
        azure.Forbidden = Policy;

        var result = await Gateway(azure).EnsureAsync(Request, CancellationToken.None);

        Assert.IsFalse(result.Succeeded);
        Assert.AreEqual("AuthorizationFailed", result.AzureErrorCode);
        Assert.AreEqual("Azure refused to read the network or the firewall.", result.AzureErrorMessage);
        Assert.IsFalse(azure.Requests.Any(request => request.Method != HttpMethod.Get));
    }

    private const string DenyPrivate = """
        {"properties":{"priority":100,"direction":"Outbound","access":"Deny","protocol":"*",
        "sourceAddressPrefix":"*","sourcePortRange":"*","destinationPortRange":"*",
        "destinationAddressPrefixes":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","100.64.0.0/10"]}}
        """;

    // A hub like a real one: other traffic is allowed from 10/8, but the exam subnet is 172.20.
    private static FakeArm HealthyHub()
    {
        var azure = new FakeArm();
        azure.Set(Policy, """{"properties":{"firewalls":[{"id":"FIREWALL"}]}}"""
            .Replace("FIREWALL", Hub + "/azureFirewalls/fw-hub"));
        azure.Set(Hub + "/azureFirewalls/fw-hub",
            """{"properties":{"ipConfigurations":[{"properties":{"privateIPAddress":"10.1.0.4"}}]}}""");
        azure.Set(Subnet, """
            {"properties":{"addressPrefix":"172.20.1.0/24","networkSecurityGroup":{"id":"NSG"},
            "routeTable":{"id":"TABLE"}}}
            """.Replace("NSG", Nsg).Replace("TABLE", Table));
        azure.Set(Vnet, """{"properties":{}}""");
        azure.Set(Nsg, """
            {"properties":{"securityRules":[DENY,
            {"properties":{"priority":100,"direction":"Inbound","access":"Deny","protocol":"*",
            "sourceAddressPrefix":"VirtualNetwork","sourcePortRange":"*","destinationAddressPrefix":"*",
            "destinationPortRange":"*"}}]}}
            """.Replace("DENY", DenyPrivate));
        azure.Set(Table, """
            {"properties":{"disableBgpRoutePropagation":true,"routes":[
            {"properties":{"addressPrefix":"0.0.0.0/0","nextHopType":"VirtualAppliance","nextHopIpAddress":"10.1.0.4"}},
            {"properties":{"addressPrefix":"10.0.0.0/8","nextHopType":"VirtualNetworkGateway"}},
            {"properties":{"addressPrefix":"WindowsVirtualDesktop","nextHopType":"Internet"}}]}}
            """);
        azure.Set(Policy + "/ruleCollectionGroups/DefaultNetworkRuleCollectionGroup",
            GroupJson(200, "DefaultRules", "Allow", "10.0.0.0/8"));
        azure.Set(Policy + "/ruleCollectionGroups/rise-exam-other",
            GroupJson(1000, "rise-network", "Allow", "172.20.2.0/24"));
        return azure;
    }

    private static string GroupJson(int priority, string collection, string action, string source) =>
        $$$"""
        {"name":"group","properties":{"priority":{{{priority}}},"provisioningState":"Succeeded","ruleCollections":[
        {"ruleCollectionType":"FirewallPolicyFilterRuleCollection","name":"{{{collection}}}","priority":400,
        "action":{"type":"{{{action}}}"},"rules":[{"ruleType":"NetworkRule","name":"rule","ipProtocols":["Any"],
        "sourceAddresses":["{{{source}}}"],"destinationAddresses":["*"],"destinationPorts":["*"]}]}]}}
        """;

    private static AzureExamEgressGateway Gateway(FakeArm azure, string[]? accepted = null) =>
        new(
            new ArmHttpClient(new FakeCredential(), azure, delay: (_, _) => Task.CompletedTask),
            new AzureExamEgressSettings(Policy, AcceptedRules: accepted),
            (_, _) => Task.CompletedTask);

    // Resources by path; a rule collection group list is every group under the policy.
    private sealed class FakeArm : HttpMessageHandler
    {
        private readonly Dictionary<string, string> resources = new(StringComparer.OrdinalIgnoreCase);

        public List<(HttpMethod Method, string Path, string? Body)> Requests { get; } = [];

        public string? Forbidden { get; set; }

        public void Set(string path, string json) => resources[path] = WithName(path, json);

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            var body = request.Content is null
                ? null
                : await request.Content.ReadAsStringAsync(cancellationToken);
            Requests.Add((request.Method, path, body));
            if (path.Equals(Forbidden, StringComparison.OrdinalIgnoreCase))
            {
                return QueueHandler.Json(
                    HttpStatusCode.Forbidden,
                    """{"error":{"code":"AuthorizationFailed","message":"No access to resourceGroups/rg-hub."}}""");
            }

            if (path.Contains("/operations/", StringComparison.Ordinal))
            {
                return QueueHandler.Json(HttpStatusCode.OK, """{"status":"Succeeded"}""");
            }

            if (request.Method == HttpMethod.Put)
            {
                var written = JsonNode.Parse(body!)!;
                written["properties"]!["provisioningState"] = "Succeeded";
                foreach (var rule in written["properties"]!["ruleCollections"]!.AsArray()
                    .SelectMany(collection => collection!["rules"]!.AsArray()))
                {
                    rule!["sourceIpGroups"] = new JsonArray();
                }

                Set(path, written.ToJsonString());
                return QueueHandler.Json(
                    HttpStatusCode.Created,
                    """{"properties":{"provisioningState":"Updating"}}""",
                    ("Azure-AsyncOperation", "https://management.azure.com/subscriptions/x/providers/Microsoft.Network"
                        + "/locations/swedencentral/operations/1?api-version=2026-05-01"));
            }

            if (request.Method == HttpMethod.Delete)
            {
                resources.Remove(path);
                return new HttpResponseMessage(HttpStatusCode.OK);
            }

            if (path.EndsWith("/ruleCollectionGroups", StringComparison.OrdinalIgnoreCase))
            {
                var groups = resources
                    .Where(pair => pair.Key.StartsWith(path + "/", StringComparison.OrdinalIgnoreCase))
                    .Select(pair => JsonNode.Parse(pair.Value));
                return QueueHandler.Json(HttpStatusCode.OK, new JsonObject { ["value"] = new JsonArray([.. groups]) }.ToJsonString());
            }

            return resources.TryGetValue(path, out var json)
                ? QueueHandler.Json(HttpStatusCode.OK, json)
                : QueueHandler.Json(HttpStatusCode.NotFound, """{"error":{"code":"ResourceNotFound","message":"Not found."}}""");
        }

        private static string WithName(string path, string json)
        {
            var node = JsonNode.Parse(json)!;
            node["name"] = path[(path.LastIndexOf('/') + 1)..];
            return node.ToJsonString();
        }
    }
}
