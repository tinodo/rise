using System.Net;
using System.Text;
using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Selection;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class WindowsExamVmTests
{
    private const string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    private const string GalleryVersion =
        "/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-rise-gallery/providers/Microsoft.Compute/galleries/rise_exam/images/rise-win11-exam/versions/2026.12.8";

    private static readonly string UserData = Convert.ToBase64String(
        Encoding.UTF8.GetBytes(
            """{"schemaVersion":1,"profileId":"avd-proof","packs":[],"apps":[],"sites":[]}"""));

    [TestMethod]
    public async Task CreateAsync_WithExamProfile_BuildsTheWindows11TrustedLaunchVm()
    {
        var created = await CreateBodiesAsync(Profile());

        var nic = created.Nic.RootElement;
        Assert.IsFalse(
            nic.GetRawText().Contains(
                "publicIPAddress",
                StringComparison.Ordinal));
        var vm = created.Vm.RootElement;
        var properties = vm.GetProperty("properties");
        Assert.AreEqual(
            "Windows_Client",
            properties.GetProperty("licenseType").GetString());
        Assert.AreEqual(
            "TrustedLaunch",
            properties.GetProperty("securityProfile")
                .GetProperty("securityType").GetString());
        Assert.IsTrue(
            properties.GetProperty("securityProfile")
                .GetProperty("uefiSettings")
                .GetProperty("secureBootEnabled").GetBoolean());
        Assert.IsTrue(
            properties.GetProperty("securityProfile")
                .GetProperty("uefiSettings")
                .GetProperty("vTpmEnabled").GetBoolean());
        var osProfile = properties.GetProperty("osProfile");
        Assert.IsFalse(osProfile.TryGetProperty(
            "linuxConfiguration",
            out _));
        Assert.IsTrue(
            osProfile.GetProperty("windowsConfiguration")
                .GetProperty("provisionVMAgent").GetBoolean());
        Assert.IsFalse(
            osProfile.GetProperty("windowsConfiguration")
                .GetProperty("enableAutomaticUpdates").GetBoolean());
        Assert.AreEqual("riseadmin", osProfile.GetProperty("adminUsername").GetString());
        Assert.IsLessThanOrEqualTo(
            NamingPolicy.MaximumComputerNameLength,
            osProfile.GetProperty("computerName").GetString()!.Length);
        Assert.AreEqual(UserData, properties.GetProperty("userData").GetString());
        Assert.AreEqual(
            "SystemAssigned",
            vm.GetProperty("identity").GetProperty("type").GetString());
        Assert.AreEqual(
            GalleryVersion,
            properties.GetProperty("storageProfile")
                .GetProperty("imageReference")
                .GetProperty("id").GetString());
        Assert.AreEqual(
            "SCSI",
            properties.GetProperty("storageProfile")
                .GetProperty("diskControllerType").GetString());
        Assert.AreEqual(
            "Delete",
            properties.GetProperty("storageProfile")
                .GetProperty("osDisk").GetProperty("deleteOption").GetString());
        Assert.AreEqual(
            "Delete",
            properties.GetProperty("networkProfile")
                .GetProperty("networkInterfaces")[0]
                .GetProperty("properties")
                .GetProperty("deleteOption").GetString());
        var ids = new List<string>();
        CollectIds(vm, ids);
        Assert.IsTrue(
            ids.All(id => id.StartsWith(
                "/subscriptions/",
                StringComparison.Ordinal)),
            "Alle resource-ID's in de VM-body zijn relatief.");
    }

    [TestMethod]
    public async Task CreateAsync_WithMarketplaceImage_CarriesTheFourPartsOfTheReference()
    {
        var created = await CreateBodiesAsync(
            Profile(
                AzureVmImageReference.Marketplace(
                    "MicrosoftWindowsDesktop",
                    "windows-11",
                    "win11-24h2-ent",
                    "26100.1.240331")));

        var image = created.Vm.RootElement
            .GetProperty("properties")
            .GetProperty("storageProfile")
            .GetProperty("imageReference");
        Assert.AreEqual("MicrosoftWindowsDesktop", image.GetProperty("publisher").GetString());
        Assert.AreEqual("windows-11", image.GetProperty("offer").GetString());
        Assert.AreEqual("win11-24h2-ent", image.GetProperty("sku").GetString());
        Assert.AreEqual("26100.1.240331", image.GetProperty("version").GetString());
        Assert.IsFalse(image.TryGetProperty("id", out _));
    }

    [TestMethod]
    public async Task CreateAsync_WithoutIdentityOrUserData_LeavesThePropertiesOut()
    {
        var created = await CreateBodiesAsync(
            Profile(userData: null, identity: false));

        var vm = created.Vm.RootElement;
        Assert.IsFalse(vm.TryGetProperty("identity", out _));
        Assert.IsFalse(
            vm.GetProperty("properties").TryGetProperty("userData", out _));
    }

    [TestMethod]
    public async Task CreateAsync_WithExamProfile_GivesTheSameStrongPasswordOnEveryAttempt()
    {
        var seed = Enumerable.Range(1, 32).Select(i => (byte)i).ToArray();
        var first = await CreateBodiesAsync(
            Profile(),
            passwords: new WindowsAdminPasswordFactory(seed));
        var again = await CreateBodiesAsync(
            Profile(),
            passwords: new WindowsAdminPasswordFactory(seed));
        var other = await CreateBodiesAsync(
            Profile(),
            seatNumber: 8,
            passwords: new WindowsAdminPasswordFactory(seed));

        var secret = Password(first);
        Assert.AreEqual(secret, Password(again));
        Assert.AreNotEqual(secret, Password(other));
        Assert.AreEqual(WindowsAdminPasswordFactory.PasswordLength, secret.Length);
        Assert.IsTrue(secret.Any(char.IsLower));
        Assert.IsTrue(secret.Any(char.IsUpper));
        Assert.IsTrue(secret.Any(char.IsDigit));
        Assert.IsTrue(secret.Any(c => !char.IsLetterOrDigit(c)));
    }

    [TestMethod]
    public async Task CreateAsync_WithExamProfile_FollowsTheDiskControllerRuleOfThePlanner()
    {
        foreach (var imageScsi in new[] { true, false })
        {
            foreach (var imageNvme in new[] { true, false })
            {
                foreach (var sizeScsi in new[] { true, false })
                {
                    foreach (var sizeNvme in new[] { true, false })
                    {
                        if (!imageScsi && !imageNvme
                            || !sizeScsi && !sizeNvme)
                        {
                            continue;
                        }

                        var expected = new ImageInfo(
                            string.Empty,
                            imageScsi,
                            imageNvme)
                            .ControllerFor(PlannerSize(sizeScsi, sizeNvme));
                        var label =
                            $"image scsi={imageScsi} nvme={imageNvme}, maat scsi={sizeScsi} nvme={sizeNvme}";
                        var profile = Profile(
                            imageScsi: imageScsi,
                            imageNvme: imageNvme);
                        var size = Sku(sizeScsi, sizeNvme);
                        if (expected is null)
                        {
                            await Assert.ThrowsAsync<InvalidOperationException>(
                                () => CreateBodiesAsync(profile, size: size),
                                label);
                            continue;
                        }

                        var created = await CreateBodiesAsync(
                            profile,
                            size: size);
                        Assert.AreEqual(
                            expected == DiskController.Nvme ? "NVMe" : "SCSI",
                            created.Vm.RootElement
                                .GetProperty("properties")
                                .GetProperty("storageProfile")
                                .GetProperty("diskControllerType")
                                .GetString(),
                            label);
                    }
                }
            }
        }
    }

    [TestMethod]
    public async Task CreateAsync_EnablesAcceleratedNetworkingOnlyForASizeThatHasIt()
    {
        foreach (var accelerated in new[] { true, false })
        {
            var created = await CreateBodiesAsync(
                Profile(),
                size: Sku(true, false) with
                {
                    SupportsAcceleratedNetworking = accelerated,
                });

            Assert.AreEqual(
                accelerated,
                created.Nic.RootElement
                    .GetProperty("properties")
                    .GetProperty("enableAcceleratedNetworking")
                    .GetBoolean());
        }
    }

    [TestMethod]
    public async Task CreateAsync_ForARegionalPool_SendsNoZone()
    {
        var created = await CreateBodiesAsync(
            Profile(),
            size: new AzureSkuProfile(
                "standardDSv5Family",
                4,
                true,
                true,
                false,
                []),
            zone: Candidate.RegionalZone);

        Assert.IsFalse(created.Vm.RootElement.TryGetProperty("zones", out _));
    }

    [TestMethod]
    public async Task CreateAsync_WithExamProfile_RefusesASizeWithoutGeneration2()
    {
        await Assert.ThrowsAsync<InvalidOperationException>(
            () => CreateBodiesAsync(
                Profile(),
                size: new AzureSkuProfile(
                    "standardDSv5Family",
                    4,
                    false,
                    true,
                    false,
                    ["1"])));
    }

    [TestMethod]
    public async Task Windows11Body_CarriesEveryFixedValueOfTheProofTemplate()
    {
        var template = LoadTemplateVm();
        var expected = new SortedDictionary<string, (bool Expression, string Value)>(
            StringComparer.Ordinal);
        Flatten(template, string.Empty, expected, skipTopLevel: true);
        var body = (await CreateBodiesAsync(Profile())).Vm.RootElement;
        var actual = new SortedDictionary<string, string>(StringComparer.Ordinal);
        FlattenBody(body, string.Empty, actual);

        foreach (var (path, (expression, value)) in expected)
        {
            if (expression)
            {
                Assert.IsTrue(
                    actual.ContainsKey(path)
                    || actual.Keys.Any(key => key.StartsWith(
                        path + ".",
                        StringComparison.Ordinal)
                        || key.StartsWith(path + "[", StringComparison.Ordinal)),
                    $"De body mist '{path}' uit het sjabloon van de proef.");
                continue;
            }

            Assert.IsTrue(
                actual.TryGetValue(path, out var found),
                $"De body mist '{path}' uit het sjabloon van de proef.");
            Assert.AreEqual(
                value,
                found,
                $"'{path}' wijkt af van het sjabloon van de proef.");
        }

        var expressionPaths = expected
            .Where(item => item.Value.Expression)
            .Select(item => item.Key)
            .ToArray();
        var allowedExtras = new[]
        {
            "properties.storageProfile.osDisk.name",
            "properties.networkProfile.networkInterfaces[0].properties.primary",
        };
        foreach (var path in actual.Keys)
        {
            Assert.IsTrue(
                expected.ContainsKey(path)
                || allowedExtras.Contains(path, StringComparer.Ordinal)
                || expressionPaths.Any(prefix => path.StartsWith(
                    prefix + ".",
                    StringComparison.Ordinal)
                    || path.StartsWith(prefix + "[", StringComparison.Ordinal)),
                $"De body heeft '{path}', dat het sjabloon van de proef niet kent.");
        }
    }

    [TestMethod]
    public void ImageReference_AcceptsOnlyAFixedVersion()
    {
        Assert.IsNotNull(AzureVmImageReference.Gallery(GalleryVersion));
        foreach (var bad in new[]
        {
            GalleryVersion.Replace("2026.12.8", "latest", StringComparison.Ordinal),
            GalleryVersion.Replace("2026.12.8", "2026.12", StringComparison.Ordinal),
            GalleryVersion[..GalleryVersion.LastIndexOf("/versions/", StringComparison.Ordinal)],
            "https://management.azure.com" + GalleryVersion,
        })
        {
            Assert.Throws<ArgumentException>(
                () => AzureVmImageReference.Gallery(bad),
                bad);
        }

        Assert.Throws<ArgumentException>(
            () => AzureVmImageReference.Marketplace(
                "MicrosoftWindowsDesktop",
                "windows-11",
                "win11-24h2-ent",
                "latest"));
        Assert.Throws<ArgumentException>(
            () => AzureVmImageReference.Marketplace(
                "Microsoft Windows",
                "windows-11",
                "win11-24h2-ent",
                "26100.1.240331"));
    }

    [TestMethod]
    public void ExamProfile_ChecksUserDataAndAdministratorName()
    {
        var image = AzureVmImageReference.Gallery(GalleryVersion);
        Assert.IsNotNull(
            new AzureExamVmProfile(image, true, false, UserData));
        foreach (var bad in new[]
        {
            string.Empty,
            "geen base64!",
            UserData[..10] + " " + UserData[10..],
            Convert.ToBase64String(
                new byte[AzureExamVmProfile.MaximumUserDataBytes + 1]),
        })
        {
            Assert.Throws<ArgumentException>(
                () => new AzureExamVmProfile(image, true, false, bad),
                bad.Length.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }

        Assert.IsNotNull(
            new AzureExamVmProfile(
                image,
                true,
                false,
                Convert.ToBase64String(
                    new byte[AzureExamVmProfile.MaximumUserDataBytes])));
        Assert.Throws<ArgumentException>(
            () => new AzureExamVmProfile(image, false, false));
        Assert.Throws<ArgumentException>(
            () => new AzureExamVmProfile(
                image,
                true,
                false,
                adminUsername: "1admin"));
    }

    [TestMethod]
    public void PasswordFactory_NeedsAStrongSeed()
    {
        Assert.Throws<ArgumentException>(
            () => new WindowsAdminPasswordFactory(new byte[31]));
        var factory = WindowsAdminPasswordFactory.CreateRandom();
        Assert.AreEqual(factory.For("vm-a"), factory.For(" vm-a "));
        Assert.AreNotEqual(factory.For("vm-a"), factory.For("vm-b"));
        Assert.AreNotEqual(
            factory.For("vm-a"),
            WindowsAdminPasswordFactory.CreateRandom().For("vm-a"));
    }

    private static async Task<(JsonDocument Nic, JsonDocument Vm)>
        CreateBodiesAsync(
            AzureExamVmProfile profile,
            int seatNumber = 7,
            AzureSkuProfile? size = null,
            WindowsAdminPasswordFactory? passwords = null,
            string zone = "1")
    {
        var pool = Pool(zone);
        var profiles = new AzureSkuProfileStore();
        profiles.Set(pool, size ?? Sku(true, false));
        var handler = new QueueHandler(
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Succeeded"}}"""),
            _ => QueueHandler.Json(
                HttpStatusCode.Created,
                """{"properties":{"provisioningState":"Creating"}}""",
                ("Azure-AsyncOperation",
                    "https://management.azure.com/operations/vm-1")));
        var gateway = new AzureComputeGateway(
            new ArmHttpClient(new FakeCredential(), handler),
            [
                new AzureDeploymentScope(
                    SubscriptionId,
                    "westeurope",
                    "rg-riseproof-exam",
                    $"/subscriptions/{SubscriptionId}/resourceGroups/rg-riseproof-exam/providers/Microsoft.Network/virtualNetworks/rise-vnet/subnets/rise-subnet",
                    "exam-one",
                    "2026-12-20",
                    "rise-proof-owner")
                {
                    ExamVm = profile,
                },
            ],
            profiles,
            passwords: passwords);
        var seat = Seat.Planned(
            "exam-one",
            seatNumber,
            SeatRole.Exam,
            pool);

        var result = await gateway.CreateAsync(
            new Rise.Core.Ports.CreateSeatRequest("exam-one", seat),
            CancellationToken.None);

        Assert.IsTrue(result.Succeeded);
        Assert.AreEqual(2, handler.Requests.Count);
        return (
            JsonDocument.Parse(handler.Requests[0].Body!),
            JsonDocument.Parse(handler.Requests[1].Body!));
    }

    private static AzureExamVmProfile Profile(
        AzureVmImageReference? image = null,
        string? userData = "default",
        bool identity = true,
        bool imageScsi = true,
        bool imageNvme = false) =>
        new(
            image ?? AzureVmImageReference.Gallery(GalleryVersion),
            imageScsi,
            imageNvme,
            userData == "default" ? UserData : userData,
            identity);

    private static AzureSkuProfile Sku(bool scsi, bool nvme) =>
        new(
            "standardDSv5Family",
            4,
            true,
            true,
            false,
            ["1", "2", "3"],
            scsi,
            nvme);

    private static VmSizeInfo PlannerSize(bool scsi, bool nvme) =>
        new(
            "Standard_D4s_v5",
            "standardDSv5Family",
            4,
            4,
            16m,
            0m,
            ["V2"],
            CpuArchitecture.X64,
            false,
            false,
            scsi,
            nvme,
            true,
            null,
            ["1"],
            null);

    private static PoolKey Pool(string zone) =>
        new(
            SubscriptionId,
            "westeurope",
            zone,
            "Standard_D4s_v5");

    private static string Password(
        (JsonDocument Nic, JsonDocument Vm) created) =>
        created.Vm.RootElement
            .GetProperty("properties")
            .GetProperty("osProfile")
            .GetProperty("adminPassword")
            .GetString()!;

    private static JsonElement LoadTemplateVm()
    {
        var directory = new DirectoryInfo(AppContext.BaseDirectory);
        while (directory is not null
            && !File.Exists(Path.Combine(directory.FullName, "Rise.sln")))
        {
            directory = directory.Parent;
        }

        Assert.IsNotNull(directory, "Rise.sln is niet gevonden.");
        var path = Path.Combine(
            directory.FullName,
            "deploy",
            "proofs",
            "vm.template.json");
        using var document = JsonDocument.Parse(File.ReadAllText(path));
        return document.RootElement
            .GetProperty("resources")
            .EnumerateArray()
            .Single(resource => resource.GetProperty("type").GetString()
                == "Microsoft.Compute/virtualMachines")
            .Clone();
    }

    private static void Flatten(
        JsonElement element,
        string path,
        IDictionary<string, (bool Expression, string Value)> leaves,
        bool skipTopLevel = false)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    if (skipTopLevel
                        && property.Name is "type" or "apiVersion" or "name" or "dependsOn")
                    {
                        continue;
                    }

                    Flatten(
                        property.Value,
                        path.Length == 0 ? property.Name : $"{path}.{property.Name}",
                        leaves);
                }

                break;
            case JsonValueKind.Array:
                var index = 0;
                foreach (var item in element.EnumerateArray())
                {
                    Flatten(item, $"{path}[{index}]", leaves);
                    index++;
                }

                break;
            case JsonValueKind.String:
                var text = element.GetString()!;
                leaves[path] = (
                    text.StartsWith("[", StringComparison.Ordinal),
                    text);
                break;
            default:
                leaves[path] = (false, element.GetRawText());
                break;
        }
    }

    private static void FlattenBody(
        JsonElement element,
        string path,
        IDictionary<string, string> leaves)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    FlattenBody(
                        property.Value,
                        path.Length == 0 ? property.Name : $"{path}.{property.Name}",
                        leaves);
                }

                break;
            case JsonValueKind.Array:
                var index = 0;
                foreach (var item in element.EnumerateArray())
                {
                    FlattenBody(item, $"{path}[{index}]", leaves);
                    index++;
                }

                break;
            case JsonValueKind.String:
                leaves[path] = element.GetString()!;
                break;
            default:
                leaves[path] = element.GetRawText();
                break;
        }
    }

    private static void CollectIds(JsonElement element, List<string> ids)
    {
        switch (element.ValueKind)
        {
            case JsonValueKind.Object:
                foreach (var property in element.EnumerateObject())
                {
                    if (property.Name == "id"
                        && property.Value.ValueKind == JsonValueKind.String)
                    {
                        ids.Add(property.Value.GetString()!);
                    }

                    CollectIds(property.Value, ids);
                }

                break;
            case JsonValueKind.Array:
                foreach (var item in element.EnumerateArray())
                {
                    CollectIds(item, ids);
                }

                break;
        }
    }
}
