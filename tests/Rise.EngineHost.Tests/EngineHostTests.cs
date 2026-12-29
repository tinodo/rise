using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;
using Rise.Plan;
using Rise.Simulation;

namespace Rise.EngineHost.Tests;

[TestClass]
public sealed class EngineHostTests
{
    private const string Subscription = "00000000-0000-0000-0000-000000000101";
    private static readonly DateTimeOffset Start = new(2026, 12, 1, 8, 0, 0, TimeSpan.Zero);

    [TestMethod]
    public async Task Run_WithSimulatedAzure_MakesThePlacesReadyAndWritesTheReport()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        using var report = JsonDocument.Parse(File.ReadAllText(folder.PathOf("report.json")));
        Assert.AreEqual("Ready", report.RootElement.GetProperty("outcome").GetString());
        Assert.IsTrue(report.RootElement.GetProperty("readyPlaces").GetInt64() >= 4);
        Assert.IsTrue(run.Compute!.ExistingVmCount is >= 4 and <= 12);
        Assert.IsTrue(new FileInfo(folder.PathOf("host-test-events.jsonl")).Length > 0);
        Assert.IsFalse(File.ReadAllText(folder.PathOf("report.json")).Contains(Subscription, StringComparison.Ordinal));
    }

    [TestMethod]
    public async Task Run_WithMoreVmsNeededThanAllowed_IsNotFeasibleAndCreatesNothing()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 2);
        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error);
        Assert.AreEqual(0, run.Compute!.ExistingVmCount);
        StringAssert.Contains(run.Output, "NotFeasible");
    }

    [TestMethod]
    public async Task Run_WithAMistakeInTheConfiguration_StopsBeforeAnyAdapterExists()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 8);
        var config = JsonNode.Parse(File.ReadAllText(folder.PathOf("config.json")))!;
        config["maxVm"] = 8;
        File.WriteAllText(folder.PathOf("config.json"), config.ToJsonString());

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.ConfigurationError, run.ExitCode);
        Assert.IsNull(run.Compute);
        StringAssert.Contains(run.Error, "maxVm");
    }

    [TestMethod]
    public async Task ComputeGateway_AllowsOnlyTheOwnSubscriptionTheAgreedNumberOfVmsAndNoGroupDelete()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var setup = folder.Compose();
        var plan = EngineHostComposer.CreatePlan(setup, Answers(setup, Start), Start);
        var seats = ReconcileExamState.FromPlan(plan).Seats;
        var inner = new RecordingCompute();
        var failures = new List<string?>();
        var gateway = new EngineHostComputeGateway(inner, 1, [Subscription], (_, code, _) => failures.Add(code));

        var first = await gateway.CreateAsync(new(plan.ExamId, seats[0]), CancellationToken.None);
        var again = await gateway.CreateAsync(new(plan.ExamId, seats[0]), CancellationToken.None);
        var second = await gateway.CreateAsync(new(plan.ExamId, seats[1]), CancellationToken.None);
        var group = await gateway.DeleteResourceGroupAsync(
            new(plan.ExamId, seats[0].Pool, "rg-network"),
            CancellationToken.None);
        var foreign = new EngineHostComputeGateway(inner, 1, [], (_, code, _) => failures.Add(code));
        var outside = await foreign.CreateAsync(new(plan.ExamId, seats[0]), CancellationToken.None);

        Assert.IsTrue(first.Succeeded);
        Assert.IsTrue(again.Succeeded);
        Assert.AreEqual("RiseVmLimitPolicyDenied", second.AzureErrorCode);
        Assert.AreEqual("RiseScopePolicyDenied", group.AzureErrorCode);
        Assert.AreEqual("RiseScopePolicyDenied", outside.AzureErrorCode);
        Assert.AreEqual(1, gateway.IssuedVms);
        Assert.AreEqual(2, inner.Creates);
        CollectionAssert.AreEqual(
            new[] { "RiseVmLimitPolicyDenied", "RiseScopePolicyDenied", "RiseScopePolicyDenied" },
            failures);
    }

    [TestMethod]
    public void AzurePorts_AreBuiltWithoutCallingAzure()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 8);

        var ports = AzureEnginePorts.Create(folder.Compose(), folder.PathOf("events.jsonl"));

        using var resources = ports.Resources;
        Assert.IsNotNull(ports.Ports.HostSteps);
        Assert.IsInstanceOfType<AzureComputeGateway>(ports.Ports.Compute);
    }

    private static PoolCapacityAnswer[] Answers(EngineHostSetup setup, DateTimeOffset nowUtc) =>
        setup.Pools
            .Select(pool => new PoolCapacityAnswer(
                pool,
                EngineHostComposer.EquivalenceClass,
                "standardDSv5Family",
                freeQuotaVCpus: 1_000,
                vCpusPerVm: 4,
                hasEntitlement: true,
                restricted: false,
                policyAllowed: true,
                imageReplicaReady: true,
                subnetProven: true,
                residencyAllowed: true,
                setup.FallbackPricesPerVmSize[pool.VmSize],
                "test",
                nowUtc,
                nowUtc,
                validitySeconds: 86_400))
            .ToArray();

    private sealed record HostRunResult(int ExitCode, string Output, string Error, SimulatedAzure? Compute);

    private sealed class DemoFolder : IDisposable
    {
        private readonly string path = Path.Combine(Path.GetTempPath(), $"rise-engine-test-{Guid.NewGuid():N}");

        public DemoFolder(int requiredVms, int maxVms)
        {
            var source = Path.Combine(AppContext.BaseDirectory, "Demo");
            foreach (var file in Directory.GetFiles(source, "*", SearchOption.AllDirectories))
            {
                var target = Path.Combine(path, Path.GetRelativePath(source, file));
                Directory.CreateDirectory(Path.GetDirectoryName(target)!);
                File.Copy(file, target);
            }

            var requirements = JsonNode.Parse(File.ReadAllText(PathOf("requirements.json")))!;
            requirements["requiredVms"] = requiredVms;
            File.WriteAllText(PathOf("requirements.json"), requirements.ToJsonString());
            File.WriteAllText(
                PathOf("catalog", "images.json"),
                $$"""
                [{ "reference": "/subscriptions/{{Subscription}}/resourceGroups/rg-gallery/providers/Microsoft.Compute/galleries/rise/images/rise-win11-exam/versions/1.0.0",
                   "features": [{ "name": "DiskControllerTypes", "value": "SCSI, NVMe" }] }]
                """);
            File.WriteAllText(PathOf("profile.json"), """{ "schemaVersion": 1, "profileId": "host-test" }""");
            File.WriteAllText(
                PathOf("config.json"),
                $$"""
                {
                  "examId": "host-test",
                  "requirements": "requirements.json",
                  "subnets": "subnets.json",
                  "catalog": "catalog",
                  "evidence": "evidence.json",
                  "profileFile": "profile.json",
                  "tenantId": "00000000-0000-0000-0000-000000000777",
                  "owner": "rise-test",
                  "deleteAfter": "2027-01-31T18:00:00Z",
                  "maxVms": {{maxVms}},
                  "deadlineMinutes": 120,
                  "avd": { "resourceGroup": "rg-avd", "location": "northeurope" }
                }
                """);
        }

        public string PathOf(params string[] parts) => Path.Combine([path, .. parts]);

        public EngineHostSetup Compose()
        {
            var config = EngineHostConfigReader.Read(PathOf("config.json"));
            return EngineHostComposer.Compose(
                config,
                RequirementsInputReader.Read(config.Requirements, config.Subnets, config.Catalog, config.Evidence),
                EngineHostComposer.ReadUserData(config.ProfileFile));
        }

        public async Task<HostRunResult> RunAsync(params string[] extra)
        {
            using var output = new StringWriter();
            using var error = new StringWriter();
            var clock = new VirtualClock(Start);
            SimulatedAzure? compute = null;
            var exitCode = await EngineHostApplication.RunAsync(
                ["--config", PathOf("config.json"), .. extra],
                output,
                error,
                (setup, eventsPath) =>
                {
                    compute = new SimulatedAzure(clock, Answers(setup, Start));
                    var guests = new SimulatedGuestWorld(clock, compute, setup.Config.TenantId.ToString("D"));
                    return new EngineHostPorts(new EnginePorts(
                        clock,
                        new InMemorySeatStore(),
                        compute,
                        compute,
                        guests,
                        new SimulatedProbeGateway(clock, compute),
                        new SimulatedIdentityGateway(clock, compute, ScenarioFaults.None),
                        new JsonLinesEventSink(eventsPath),
                        new HostStepPorts(guests, guests, guests, guests)));
                },
                (wait, _) =>
                {
                    clock.AdvanceTo(clock.UtcNow + wait);
                    return Task.CompletedTask;
                },
                CancellationToken.None);
            return new HostRunResult(exitCode, output.ToString(), error.ToString(), compute);
        }

        public void Dispose() => Directory.Delete(path, recursive: true);
    }

    private sealed class RecordingCompute : IComputeGateway
    {
        public int Creates { get; private set; }

        public Task<PortCallResult<ComputeOperationResult>> CreateAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken)
        {
            Creates++;
            return Task.FromResult(new PortCallResult<ComputeOperationResult>(true, new(null, null)));
        }

        public Task<PortCallResult<IReadOnlyList<VmObservation>>> ObserveAsync(
            ObserveVmsRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();

        public Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
            ObserveOperationRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();

        public Task<PortCallResult<bool>> DeleteSeatAsync(
            DeleteSeatRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();

        public Task<PortCallResult<ComputeOperationResult>> DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();
    }
}
