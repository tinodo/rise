using System.Net;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class AzureAvdExamObjectsGatewayTests
{
    private const string Provider =
        "/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-exam-avd/providers/Microsoft.DesktopVirtualization";

    private const string HostPoolId = $"{Provider}/hostPools/hp-exam-one";
    private const string ApplicationGroupId = $"{Provider}/applicationGroups/dag-exam-one";
    private const string WorkspaceId = $"{Provider}/workspaces/ws-exam-one";

    private const string BlockedRdp =
        "targetisaadjoined:i:1;enablerdsaadauth:i:1;redirectclipboard:i:0;drivestoredirect:s:;"
        + "redirectprinters:i:0;usbdevicestoredirect:s:;devicestoredirect:s:;redirectcomports:i:0;"
        + "camerastoredirect:s:;audiocapturemode:i:0;redirectsmartcards:i:0;redirectwebauthn:i:0;"
        + "redirectlocation:i:0;";

    private static readonly AvdExamObjectsRequest Request = new("exam-one", "Wiskunde A");

    [TestMethod]
    public async Task EnsureAsync_CreatesAllThreeClosedAndReadsThemBack()
    {
        var arm = new FakeArm();

        var result = await Gateway(arm).EnsureAsync(Request, CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        CollectionAssert.AreEqual(
            new[] { HostPoolId, ApplicationGroupId, WorkspaceId },
            arm.Paths(HttpMethod.Put));
        var pool = arm.Resources[HostPoolId];
        Assert.AreEqual("exam-one", (string?)pool["tags"]!["rise-exam"]);
        Assert.AreEqual(1, (int?)pool["properties"]!["maxSessionLimit"]);
        Assert.AreEqual(BlockedRdp, (string?)pool["properties"]!["customRdpProperty"]);
        Assert.AreEqual(
            HostPoolId,
            (string?)arm.Resources[ApplicationGroupId]["properties"]!["hostPoolArmPath"]);
        Assert.AreEqual(
            ApplicationGroupId,
            (string?)arm.Resources[WorkspaceId]["properties"]!["applicationGroupReferences"]![0]);
        Assert.AreEqual(3, result.CallCosts.Count(cost => cost.Kind == GovernorCallKind.ArmWrite));
        Assert.AreEqual(6, result.CallCosts.Count(cost => cost.Kind == GovernorCallKind.ArmRead));
    }

    [TestMethod]
    public async Task EnsureAsync_WritesNothingWhenTheObjectsAreAsDesired()
    {
        var arm = await CreatedAsync();
        // A property that someone else added is not ours to remove.
        arm.Resources[HostPoolId]["properties"]!["customRdpProperty"] = $"{BlockedRdp}use multimon:i:0;";

        var result = await Gateway(arm).EnsureAsync(Request, CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        Assert.IsTrue(arm.Requests.All(request => request.Method == HttpMethod.Get));
    }

    [TestMethod]
    [DataRow("redirectclipboard:i:1;", false, "redirectclipboard:i:0;")]
    [DataRow("", true, "redirectclipboard:i:1;")]
    public async Task EnsureAsync_PatchesOnlyTheRedirectionsThatDiffer(
        string appended,
        bool allowClipboard,
        string expected)
    {
        var arm = await CreatedAsync();
        arm.Resources[HostPoolId]["properties"]!["customRdpProperty"] = BlockedRdp + appended;

        var result = await Gateway(arm).EnsureAsync(
            Request with { Redirection = new AvdExamRedirection(Clipboard: allowClipboard) },
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        CollectionAssert.AreEqual(new[] { HostPoolId }, arm.Paths(HttpMethod.Patch));
        var rdp = (string)arm.Resources[HostPoolId]["properties"]!["customRdpProperty"]!;
        Assert.AreEqual(BlockedRdp.Replace("redirectclipboard:i:0;", expected, StringComparison.Ordinal), rdp);
    }

    [TestMethod]
    public async Task EnsureAndDelete_LeaveAnObjectOfAnotherExamAlone()
    {
        var arm = await CreatedAsync();
        arm.Resources[WorkspaceId]["tags"]!["rise-exam"] = "exam-two";

        var ensured = await Gateway(arm).EnsureAsync(
            Request with { DisplayName = "Nieuwe naam" },
            CancellationToken.None);
        var deleted = await Gateway(arm).DeleteAsync(
            new AvdExamObjectsRemovalRequest("exam-one"),
            CancellationToken.None);

        Assert.AreEqual("AvdObjectNotOwned", ensured.AzureErrorCode);
        Assert.AreEqual("AvdObjectNotOwned", deleted.AzureErrorCode);
        CollectionAssert.DoesNotContain(arm.Paths(HttpMethod.Patch), WorkspaceId);
        Assert.AreEqual(0, arm.Paths(HttpMethod.Delete).Length);
    }

    [TestMethod]
    public async Task EnsureAsync_ReportsAGroupThatPointsToAnotherHostPool()
    {
        var arm = await CreatedAsync();
        arm.Resources[ApplicationGroupId]["properties"]!["hostPoolArmPath"] = $"{Provider}/hostPools/other";

        var result = await Gateway(arm).EnsureAsync(Request, CancellationToken.None);

        Assert.AreEqual("AvdObjectConflict", result.AzureErrorCode);
        Assert.IsTrue(arm.Requests.All(request => request.Method == HttpMethod.Get));
    }

    [TestMethod]
    [DataRow(false)]
    [DataRow(true)]
    public async Task DeleteAsync_RemovesWorkspaceGroupAndPoolInThatOrder(bool force)
    {
        var arm = await CreatedAsync();

        var result = await Gateway(arm).DeleteAsync(
            new AvdExamObjectsRemovalRequest("exam-one", force),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        CollectionAssert.AreEqual(
            new[] { WorkspaceId, ApplicationGroupId, HostPoolId },
            arm.Paths(HttpMethod.Delete));
        CollectionAssert.AreEqual(
            new[] { false, false, force },
            arm.Requests
                .Where(request => request.Method == HttpMethod.Delete)
                .Select(request => request.Query.Contains("force=true", StringComparison.Ordinal))
                .ToArray());
        Assert.AreEqual(0, arm.Resources.Count);
    }

    [TestMethod]
    public async Task DeleteAsync_StopsWhenAnObjectIsStillThere()
    {
        var arm = await CreatedAsync();
        arm.IgnoreDeletes = true;

        var result = await Gateway(arm).DeleteAsync(
            new AvdExamObjectsRemovalRequest("exam-one"),
            CancellationToken.None);

        Assert.AreEqual("AvdObjectStillPresent", result.AzureErrorCode);
        CollectionAssert.AreEqual(new[] { WorkspaceId }, arm.Paths(HttpMethod.Delete));
    }

    [TestMethod]
    [DataRow($"{Provider}/applicationGroups/dag-exam-one")]
    [DataRow($"{Provider}/hostPools/..")]
    public void Constructor_RefusesAnIdThatIsNotAHostPool(string hostPoolId)
    {
        Assert.ThrowsExactly<ArgumentException>(() => Gateway(new FakeArm(), hostPoolId));
    }

    private static AzureAvdExamObjectsGateway Gateway(
        FakeArm arm,
        string hostPoolId = HostPoolId) =>
        new(
            new ArmHttpClient(new FakeCredential(), arm),
            new Dictionary<string, AzureAvdExamObjects>
            {
                ["exam-one"] = new(hostPoolId, ApplicationGroupId, WorkspaceId, "westeurope"),
            });

    private static async Task<FakeArm> CreatedAsync()
    {
        var arm = new FakeArm();
        var result = await Gateway(arm).EnsureAsync(Request, CancellationToken.None);
        Assert.IsTrue(result.Succeeded, result.AzureErrorMessage);
        arm.Requests.Clear();
        return arm;
    }

    private sealed class FakeArm : HttpMessageHandler
    {
        public Dictionary<string, JsonObject> Resources { get; } = new(StringComparer.OrdinalIgnoreCase);

        public List<(HttpMethod Method, string Path, string Query)> Requests { get; } = [];

        public bool IgnoreDeletes { get; set; }

        public string[] Paths(HttpMethod method) =>
            Requests
                .Where(request => request.Method == method)
                .Select(request => request.Path)
                .ToArray();

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath;
            Requests.Add((request.Method, path, request.RequestUri.Query));
            var body = request.Content is null
                ? null
                : JsonNode.Parse(await request.Content.ReadAsStringAsync(cancellationToken))!.AsObject();
            if (request.Method == HttpMethod.Put)
            {
                Resources[path] = body!;
            }

            if (!Resources.TryGetValue(path, out var resource))
            {
                return QueueHandler.Json(
                    HttpStatusCode.NotFound,
                    "{\"error\":{\"code\":\"ResourceNotFound\"}}");
            }

            if (request.Method == HttpMethod.Patch)
            {
                foreach (var property in body!["properties"]!.AsObject())
                {
                    resource["properties"]![property.Key] = property.Value?.DeepClone();
                }
            }
            else if (request.Method == HttpMethod.Delete && !IgnoreDeletes)
            {
                Resources.Remove(path);
            }

            return QueueHandler.Json(HttpStatusCode.OK, resource.ToJsonString());
        }
    }
}
