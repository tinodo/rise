using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Cleanup;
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
        Assert.AreEqual(4, report.RootElement.GetProperty("readyPlaces").GetInt64(), "Reserve hosts are not extra places.");
        Assert.IsTrue(report.RootElement.GetProperty("readyVms").GetInt64() > 4, run.Output);
        Assert.IsTrue(report.RootElement.GetProperty("secondsToReady").GetDouble() < 3_600, "The VMs are requested at once.");
        Assert.IsTrue(run.Compute!.ExistingVmCount is >= 4 and <= 12);
        Assert.IsTrue(new FileInfo(folder.PathOf("host-test-events.jsonl")).Length > 0);
        Assert.IsFalse(File.ReadAllText(folder.PathOf("report.json")).Contains(Subscription, StringComparison.Ordinal));
        StringAssert.Contains(run.Output, "does not limit the internet");
    }

    [TestMethod]
    public async Task Run_WithACentralFirewall_WritesTheRulesBeforeTheFirstVm()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall();
        var vmsAtWrite = new List<long>();
        folder.Egress = new FakeEgress((_, write) =>
        {
            if (write)
            {
                vmsAtWrite.Add(folder.Compute!.ExistingVmCount);
            }

            return Findings();
        });

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        CollectionAssert.AreEqual(new[] { false, true }, folder.Egress.Calls.Select(call => call.Write).ToArray());
        CollectionAssert.AreEqual(new[] { 0L }, vmsAtWrite);
        var request = folder.Egress.Calls[^1].Request;
        Assert.AreEqual("host-test", request.ExamId);
        CollectionAssert.AreEquivalent(
            new[] { "germanywestcentral", "northeurope", "swedencentral" },
            request.Subnets.Select(subnet => subnet.Region).ToArray());
        Assert.IsTrue(request.Rules.Network.Count > 0);
        StringAssert.Contains(run.Output, "/germanywestcentral");
    }

    [TestMethod]
    public async Task Run_WithAnOpenSubnet_MakesVmsOnlyInTheOtherRegions()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall();
        folder.Egress = new FakeEgress((request, _) => request.Subnets.Any(subnet => subnet.Region == "germanywestcentral")
            ? Findings(new ExamEgressFinding("NoRouteTable", "The exam subnet has no route table.", true, "germanywestcentral"))
            : Findings());

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        var written = folder.Egress.Calls.Single(call => call.Write).Request;
        Assert.IsFalse(written.Subnets.Any(subnet => subnet.Region == "germanywestcentral"));
        Assert.IsFalse(run.Output.Contains("/germanywestcentral", StringComparison.Ordinal), "No pool of the plan is there.");
        Assert.IsTrue(Array.Exists(folder.PlanRisks(), risk => risk.StartsWith("No VMs in germanywestcentral", StringComparison.Ordinal)));
    }

    [TestMethod]
    [DataRow("refuse", "germanywestcentral")]
    [DataRow("excludeRegion", null)]
    public async Task Run_WithAnOpenNetworkThatCannotBeAvoided_CreatesNothing(string onOpenSubnet, string? region)
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall(edit: firewall => firewall["onOpenSubnet"] = onOpenSubnet);
        folder.Egress = new FakeEgress((_, _) =>
            Findings(new ExamEgressFinding("ForeignAllow", "A rule collection allows traffic.", true, region)));

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error + run.Output);
        Assert.AreEqual(0, run.Compute!.ExistingVmCount);
        Assert.IsFalse(folder.Egress.Calls.Any(call => call.Write));
        StringAssert.Contains(run.Output, "ForeignAllow (blocking)");
    }

    [TestMethod]
    [DataRow(false)]
    [DataRow(true)]
    public async Task Run_WhenTheFirewallCannotBeReadOrWritten_AbortsWithoutVms(bool failOnWrite)
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall();
        folder.Egress = new FakeEgress((_, write) => write == failOnWrite
            ? new(false, azureErrorCode: "AuthorizationFailed", azureErrorMessage: "The hub could not be read.")
            : Findings());

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Unexpected, run.ExitCode, run.Error + run.Output);
        Assert.AreEqual(0, run.Compute!.ExistingVmCount);
        Assert.IsTrue(Array.Exists(folder.PlanRisks(), risk => risk.StartsWith("NotStarted: the network", StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task Run_ActionCheck_ReadsTheNetworkAndChangesNothing()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall();
        folder.Egress = new FakeEgress((_, _) => Findings(
            new ExamEgressFinding("InboundAllowed", "Inbound traffic is allowed.", false, "northeurope")));

        var run = await folder.RunAsync("--action", "check", "--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        Assert.IsTrue(folder.Egress.Calls.Count > 0 && folder.Egress.Calls.All(call => !call.Write));
        Assert.AreEqual(0, run.Compute!.ExistingVmCount);
        Assert.IsFalse(File.Exists(folder.PathOf("host-test-events.jsonl")));
        using var report = JsonDocument.Parse(File.ReadAllText(folder.PathOf("report.json")));
        Assert.AreEqual("Checked", report.RootElement.GetProperty("outcome").GetString());
        Assert.IsTrue(Array.Exists(folder.PlanRisks(), risk => risk.Contains("InboundAllowed (warning)", StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task Run_WithVersionInTheManifestPath_ReadsTheManifestOfTheImageVersion()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetFirewall(edit: firewall => firewall["egressManifest"] = "egress-{version}.json");
        File.Move(folder.PathOf("egress.json"), folder.PathOf("egress-1.0.0.json"));
        folder.Egress = new FakeEgress((_, _) => Findings());

        var run = await folder.RunAsync("--action", "check");

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
    }

    [TestMethod]
    [DataRow("policyId", "not-a-policy", "firewall.policyId")]
    [DataRow("onOpenSubnet", "ignore", "firewall.onOpenSubnet")]
    [DataRow("priorityFrom", "3000", "firewall.priorityFrom")]
    [DataRow("egressManifest", "egress-other.json", "image version")]
    public async Task Run_WithAMistakeInTheFirewallSettings_IsAConfigurationError(
        string field,
        string value,
        string expected)
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 8);
        folder.SetFirewall(edit: firewall =>
            firewall[field] = field == "priorityFrom" ? int.Parse(value, CultureInfo.InvariantCulture) : value);
        File.WriteAllText(
            folder.PathOf("egress-other.json"),
            """{ "schemaVersion": 1, "imageVersion": "2.0.0", "endpoints": [] }""");

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.ConfigurationError, run.ExitCode, run.Error + run.Output);
        StringAssert.Contains(run.Error, expected);
        Assert.IsNull(run.Compute);
    }

    private static PortCallResult<IReadOnlyList<ExamEgressFinding>> Findings(params ExamEgressFinding[] findings) =>
        new(true, findings);

    [TestMethod]
    public async Task Run_BelowTheTargetProbability_IsReleasedWithAWarning()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetReserves(0);

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        var risks = folder.PlanRisks();
        Assert.IsTrue(Array.Exists(risks, risk => risk.StartsWith("BelowTargetReleasedWithWarning", StringComparison.Ordinal)));
        Assert.IsFalse(Array.Exists(risks, risk => risk.StartsWith("BelowTargetNotReleased", StringComparison.Ordinal)));
        StringAssert.Contains(run.Output, "Plan: released with a warning");
    }

    [TestMethod]
    public async Task Run_BelowTheTargetProbabilityWithBlock_CreatesNothing()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetReserves(0);
        folder.Set("config.json", "belowTargetAction", "block");

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error);
        Assert.AreEqual(0, run.Compute!.ExistingVmCount);
        StringAssert.Contains(run.Output, "Plan: not executed");
    }

    [TestMethod]
    [DataRow(true)]
    [DataRow(false)]
    public async Task Run_WithLessTimeThanOneVmNeeds_FollowsStartWhenLate(bool startWhenLate)
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.Set("config.json", "deadlineMinutes", 10);
        folder.Set("config.json", "startWhenLate", startWhenLate);

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(startWhenLate, run.Compute!.ExistingVmCount > 0, run.Output);
        var expected = startWhenLate ? "StartedLate" : "NotStarted";
        Assert.IsTrue(Array.Exists(folder.PlanRisks(), risk => risk.StartsWith(expected, StringComparison.Ordinal)));
    }

    [TestMethod]
    public async Task Run_WithAPlannedRolloutStart_RequestsTheVmsOnlyThen()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.Set("config.json", "rolloutStart", "planned");

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        using var report = JsonDocument.Parse(File.ReadAllText(folder.PathOf("report.json")));
        Assert.IsTrue(report.RootElement.GetProperty("secondsToReady").GetDouble() > 3_600);
        StringAssert.Contains(run.Output, "at the planned start");
    }

    [TestMethod]
    public async Task Run_WithAHangingExamHost_DoesNotStopWhileThatHostStillHasWork()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        folder.SetReserves(1);
        folder.GuestFaults = new GuestFaultProfile { HangingFirstStarts = 1 };

        var run = await folder.RunAsync("--report", folder.PathOf("report.json"));

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        using var report = JsonDocument.Parse(File.ReadAllText(folder.PathOf("report.json")));
        foreach (var seat in report.RootElement.GetProperty("seats").EnumerateObject())
        {
            Assert.IsTrue(seat.Name.EndsWith("/Ready", StringComparison.Ordinal)
                || seat.Name.EndsWith("/Released", StringComparison.Ordinal), $"{seat.Name}: {run.Output}");
        }
    }

    [TestMethod]
    [DataRow("belowTargetAction", "maybe")]
    [DataRow("rolloutStart", "later")]
    public async Task Run_WithAnUnknownChoice_IsAConfigurationError(string field, string value)
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 8);
        folder.Set("config.json", field, value);

        var run = await folder.RunAsync();

        Assert.AreEqual(EngineHostRun.ConfigurationError, run.ExitCode);
        StringAssert.Contains(run.Error, field);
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
        Assert.AreEqual("RiseVmLimitReached", second.AzureErrorCode);
        Assert.AreEqual("RiseScopePolicyDenied", group.AzureErrorCode);
        Assert.AreEqual("RiseScopePolicyDenied", outside.AzureErrorCode);
        Assert.AreEqual(1, gateway.CountedVms);
        Assert.AreEqual(2, inner.Creates);
        CollectionAssert.AreEqual(
            new[] { "RiseVmLimitReached", "RiseScopePolicyDenied", "RiseScopePolicyDenied" },
            failures);
    }

    [TestMethod]
    public async Task ComputeGateway_CountsAVmUntilItsDeleteIsConfirmed()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var setup = folder.Compose();
        var plan = EngineHostComposer.CreatePlan(setup, Answers(setup, Start), Start);
        var seats = ReconcileExamState.FromPlan(plan).Seats;
        var inner = new RecordingCompute();
        var gateway = new EngineHostComputeGateway(inner, 1, [Subscription], (_, _, _) => { });
        // The delete names the attempt it removes, which is not always the current one of its seat.
        var delete = new DeleteSeatRequest(plan.ExamId, seats[1], seats[0].Resources);

        await gateway.CreateAsync(new(plan.ExamId, seats[0]), CancellationToken.None);
        inner.Delete = new PortCallResult<bool>(false, azureErrorCode: "Conflict");
        await gateway.DeleteSeatAsync(delete, CancellationToken.None);
        var full = await gateway.CreateAsync(new(plan.ExamId, seats[1]), CancellationToken.None);
        inner.Delete = new PortCallResult<bool>(true, true);
        await gateway.DeleteSeatAsync(delete, CancellationToken.None);
        var room = await gateway.CreateAsync(new(plan.ExamId, seats[1]), CancellationToken.None);

        Assert.AreEqual("RiseVmLimitReached", full.AzureErrorCode);
        Assert.IsTrue(room.Succeeded, room.AzureErrorCode);
        Assert.AreEqual(1, gateway.CountedVms);
    }

    [TestMethod]
    public async Task AvdLog_WritesTheHeartbeatAgeWhenTheStateOrTheAgeClassChanges()
    {
        var avd = new FixedAvd();
        var lines = new List<string>();
        var log = new EngineHostAvdLog(avd, Start, lines.Add);

        foreach (var (seconds, age) in new (int, int?)[] { (0, 30), (20, 50), (200, 130), (700, 630), (720, null) })
        {
            var now = Start.AddSeconds(seconds);
            avd.Observation = new AvdObservation(
                "vm-1",
                true,
                false,
                now,
                LastHeartbeatUtc: age is { } old ? now.AddSeconds(-old) : null,
                Status: "Available");
            await log.ObserveAsync(new AvdObservationRequest("exam", []), CancellationToken.None);
        }

        CollectionAssert.AreEqual(
            new[]
            {
                "t=0s avd vm-1 status=Available ready=yes heartbeat=30s",
                "t=200s avd vm-1 status=Available ready=yes heartbeat=130s",
                "t=700s avd vm-1 status=Available ready=yes heartbeat=630s",
                "t=720s avd vm-1 status=Available ready=yes heartbeat=none",
            },
            lines);
    }

    [TestMethod]
    public void AzurePorts_AreBuiltWithoutCallingAzure()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 8);
        folder.SetFirewall();

        var ports = AzureEnginePorts.Create(folder.Compose(), folder.PathOf("events.jsonl"));

        using var resources = ports.Resources;
        Assert.IsNotNull(ports.Ports.HostSteps);
        Assert.IsInstanceOfType<AzureComputeGateway>(ports.Ports.Compute);
        Assert.IsInstanceOfType<AzureExamEgressGateway>(ports.Ports.Egress);

        var cleanup = AzureEnginePorts.CreateCleanup(folder.ComposeCleanup());
        using var cleanupResources = cleanup.Resources;
        Assert.IsInstanceOfType<AzureExamCleanupGateway>(cleanup.Ports.Cleanup);
        Assert.IsInstanceOfType<AzureExamEgressGateway>(cleanup.Ports.Egress);
    }

    [TestMethod]
    public async Task Cleanup_KeepsASeatWithASessionAndWhatHasNoTags()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld();
        world.AddSeat(1);
        world.AddSeat(2, sessions: 1);
        world.AddSeat(3, tagged: false, registered: false);
        folder.Egress = new FakeEgress((_, _) => Findings());

        var run = await folder.CleanUpAsync(world, "--action", "cleanup");

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error + run.Output);
        var report = folder.Report();
        Assert.AreEqual("NotClean", report.GetProperty("outcome").GetString());
        Assert.AreEqual(1, report.GetProperty("removed").GetProperty("virtualMachine").GetInt32());
        CollectionAssert.AreEquivalent(new[] { world.Machine(2), world.Machine(3) }, world.Machines());
        CollectionAssert.AreEquivalent(new[] { world.Machine(2) }, world.Hosts.Select(host => host.VirtualMachineId).ToArray());
        Assert.AreEqual("revoke", world.Calls[0]);
        Assert.AreEqual("kept", report.GetProperty("avdObjects").GetString());
        Assert.AreEqual("kept", report.GetProperty("firewallRules").GetString());
        Assert.IsFalse(world.Calls.Contains("removeAvdObjects"));
        Assert.AreEqual(0, folder.Egress.Removals.Count);
        Assert.AreEqual(2, report.GetProperty("kept").EnumerateObject().Count(), run.Output);
    }

    [TestMethod]
    public async Task Cleanup_WithForce_RemovesBusySeatsTheExamObjectsAndTheRules()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld();
        world.AddSeat(1);
        world.AddSeat(2, sessions: 1);
        folder.Egress = new FakeEgress((_, _) => Findings());

        var run = await folder.CleanUpAsync(world, "--action", "cleanup", "--force");

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        var report = folder.Report();
        Assert.AreEqual("Clean", report.GetProperty("outcome").GetString());
        Assert.AreEqual(0, world.Resources.Count + world.Hosts.Count);
        foreach (var kind in new[] { "sessionHost", "virtualMachine", "networkInterface", "osDisk" })
        {
            Assert.AreEqual(2, report.GetProperty("removed").GetProperty(kind).GetInt32(), kind);
        }

        Assert.AreEqual("removed", report.GetProperty("avdObjects").GetString());
        Assert.AreEqual("removed", report.GetProperty("firewallRules").GetString());
        CollectionAssert.AreEqual(new[] { "host-test" }, folder.Egress.Removals);
        Assert.IsFalse(File.ReadAllText(folder.PathOf("report.json")).Contains(Subscription, StringComparison.Ordinal));
    }

    [TestMethod]
    public async Task CleanupCheck_OnlyLooks()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld();
        world.AddSeat(1);

        var run = await folder.CleanUpAsync(world, "--action", "cleanup-check");

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error + run.Output);
        Assert.AreEqual("Found", folder.Report().GetProperty("outcome").GetString());
        Assert.AreEqual(0, world.Calls.Count);
        Assert.AreEqual(3, world.Resources.Count);
    }

    [TestMethod]
    public async Task Cleanup_WithoutItsHostPool_KeepsTheVms()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld { HostPoolFound = false };
        world.AddSeat(1, registered: false);

        var run = await folder.CleanUpAsync(world, "--action", "cleanup");

        Assert.AreEqual(EngineHostRun.NotReady, run.ExitCode, run.Error + run.Output);
        CollectionAssert.AreEqual(new[] { world.Machine(1) }, world.Machines());
        StringAssert.Contains(folder.Report().GetProperty("kept").GetRawText(), "host pool not found");
    }

    [TestMethod]
    public async Task Cleanup_TriesAFailedRemovalAgain_AfterTheWaitAzureAsks()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld { FailingDeletes = 1 };
        world.AddSeat(1);

        var run = await folder.CleanUpAsync(world, "--action", "cleanup");

        Assert.AreEqual(EngineHostRun.Ready, run.ExitCode, run.Error + run.Output);
        Assert.AreEqual(TimeSpan.FromMinutes(2), folder.Delays[0]);
        Assert.AreEqual(1, folder.Report().GetProperty("problems").EnumerateObject().Count());
    }

    [TestMethod]
    public async Task Cleanup_ThatCannotList_RemovesNothing()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld { ListFails = true };
        world.AddSeat(1);

        var run = await folder.CleanUpAsync(world, "--action", "cleanup");

        Assert.AreEqual(EngineHostRun.Unexpected, run.ExitCode, run.Error + run.Output);
        Assert.AreEqual("Aborted", folder.Report().GetProperty("outcome").GetString());
        Assert.AreEqual(3, world.Resources.Count);
    }

    [TestMethod]
    public async Task Force_GoesOnlyWithCleanup()
    {
        using var folder = new DemoFolder(requiredVms: 4, maxVms: 12);
        var world = new CleanupWorld();

        var run = await folder.CleanUpAsync(world, "--action", "cleanup-check", "--force");

        Assert.AreEqual(EngineHostRun.ConfigurationError, run.ExitCode, run.Output);
        StringAssert.Contains(run.Error, "--force");
        Assert.AreEqual(0, world.Calls.Count);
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

        public GuestFaultProfile? GuestFaults { get; set; }

        public FakeEgress? Egress { get; set; }

        public SimulatedAzure? Compute { get; private set; }

        public List<TimeSpan> Delays { get; } = [];

        public EngineHostCleanupSetup ComposeCleanup() =>
            EngineHostComposer.ComposeCleanup(EngineHostConfigReader.Read(PathOf("config.json")));

        public JsonElement Report()
        {
            using var report = JsonDocument.Parse(File.ReadAllText(PathOf("report.json")));
            return report.RootElement.Clone();
        }

        public async Task<HostRunResult> CleanUpAsync(CleanupWorld world, params string[] extra)
        {
            using var output = new StringWriter();
            using var error = new StringWriter();
            var exitCode = await EngineHostApplication.RunAsync(
                ["--config", PathOf("config.json"), "--report", PathOf("report.json"), .. extra],
                output,
                error,
                (_, _) => throw new AssertFailedException("A cleanup does not roll out."),
                _ => new EngineHostCleanupPorts(new CleanupPorts(world, world, world, Egress)),
                (wait, _) =>
                {
                    Delays.Add(wait);
                    return Task.CompletedTask;
                },
                CancellationToken.None);
            return new HostRunResult(exitCode, output.ToString(), error.ToString(), null);
        }

        public void SetFirewall(Action<JsonObject>? edit = null)
        {
            File.WriteAllText(
                PathOf("egress.json"),
                """{ "schemaVersion": 1, "imageVersion": "1.0.0", "endpoints": [] }""");
            var firewall = new JsonObject
            {
                ["policyId"] = $"/subscriptions/{Subscription}/resourceGroups/rg-hub/providers/Microsoft.Network/firewallPolicies/pol-hub",
                ["egressManifest"] = "egress.json",
            };
            edit?.Invoke(firewall);
            Set("config.json", "firewall", firewall);
        }

        public void Set(string file, string field, JsonNode value)
        {
            var node = JsonNode.Parse(File.ReadAllText(PathOf(file)))!;
            node[field] = value;
            File.WriteAllText(PathOf(file), node.ToJsonString());
        }

        public void SetReserves(int extraVms)
        {
            var node = JsonNode.Parse(File.ReadAllText(PathOf("requirements.json")))!;
            node["settings"]!["buffer"] = new JsonObject { ["mode"] = "fixed", ["fixedExtraVms"] = extraVms };
            File.WriteAllText(PathOf("requirements.json"), node.ToJsonString());
        }

        public string[] PlanRisks()
        {
            using var report = JsonDocument.Parse(File.ReadAllText(PathOf("report.json")));
            return [.. report.RootElement.GetProperty("planRisks").EnumerateArray().Select(risk => risk.GetString()!)];
        }

        public EngineHostSetup Compose()
        {
            var config = EngineHostConfigReader.Read(PathOf("config.json"));
            return EngineHostComposer.Compose(
                config,
                RequirementsInputReader.Read(config.Requirements, config.Subnets, config.Catalog, config.Evidence),
                EngineHostComposer.ReadUserData(config.ProfileFile),
                EngineHostComposer.ReadEgressFiles(config));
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
                    Compute = compute;
                    var guests = new SimulatedGuestWorld(clock, compute, setup.Config.TenantId.ToString("D"), GuestFaults);
                    return new EngineHostPorts(new EnginePorts(
                        clock,
                        new InMemorySeatStore(),
                        compute,
                        compute,
                        guests,
                        new SimulatedProbeGateway(clock, compute),
                        new SimulatedIdentityGateway(clock, compute, ScenarioFaults.None),
                        new JsonLinesEventSink(eventsPath),
                        new HostStepPorts(guests, guests, guests, guests),
                        Egress: Egress));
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

    private sealed class FakeEgress(
        Func<ExamEgressRequest, bool, PortCallResult<IReadOnlyList<ExamEgressFinding>>> answer) : IExamEgressGateway
    {
        public List<(bool Write, ExamEgressRequest Request)> Calls { get; } = [];

        public Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> CheckAsync(
            ExamEgressRequest request,
            CancellationToken cancellationToken) => Call(request, write: false);

        public Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> EnsureAsync(
            ExamEgressRequest request,
            CancellationToken cancellationToken) => Call(request, write: true);

        public List<string> Removals { get; } = [];

        public Task<PortCallResult<bool>> RemoveAsync(string examId, CancellationToken cancellationToken)
        {
            Removals.Add(examId);
            return Task.FromResult(new PortCallResult<bool>(true, true));
        }

        private Task<PortCallResult<IReadOnlyList<ExamEgressFinding>>> Call(ExamEgressRequest request, bool write)
        {
            Calls.Add((write, request));
            return Task.FromResult(answer(request, write));
        }
    }

    // Azure as a cleanup sees it, with the resources and names of the exam 'host-test'.
    private sealed class CleanupWorld : IExamCleanupGateway, IAvdCommandGateway, IAvdExamObjectsGateway
    {
        private const string Providers = $"/subscriptions/{Subscription}/resourceGroups/rg-network/providers";
        private const string HostPool = $"/subscriptions/{Subscription}/resourceGroups/rg-avd"
            + "/providers/Microsoft.DesktopVirtualization/hostPools/hp-host-test";
        private readonly Lock gate = new();

        public List<ListedExamResource> Resources { get; } = [];

        public List<ListedSessionHost> Hosts { get; } = [];

        public List<string> Calls { get; } = [];

        public bool HostPoolFound { get; init; } = true;

        public bool ListFails { get; init; }

        /// <summary>How many removals fail first, asking to wait two minutes.</summary>
        public int FailingDeletes { get; set; }

        public string Machine(int seat) =>
            $"{Providers}/Microsoft.Compute/virtualMachines/{NamingPolicy.Default.VmName("host-test", seat, 1)}";

        public string[] Machines() =>
            [.. Resources.Where(resource => resource.Kind == ExamResourceKind.VirtualMachine).Select(resource => resource.Id)];

        public void AddSeat(int seat, int sessions = 0, bool tagged = true, bool registered = true)
        {
            var names = NamingPolicy.Default.For("host-test", seat, 1);
            var disk = $"{Providers}/Microsoft.Compute/disks/{names.OsDiskName}";
            var tags = tagged
                ? new Dictionary<string, string> { ["purpose"] = "rise-proof", ["rise-exam"] = "host-test" }
                : [];
            Resources.Add(new(ExamResourceKind.VirtualMachine, Machine(seat), names.VmName, tags, names.ComputerName, disk));
            Resources.Add(new(
                ExamResourceKind.NetworkInterface,
                $"{Providers}/Microsoft.Network/networkInterfaces/{names.NicName}",
                names.NicName,
                tags,
                AttachedToId: Machine(seat)));
            Resources.Add(new(
                ExamResourceKind.OsDisk,
                disk,
                names.OsDiskName,
                new Dictionary<string, string>(),
                AttachedToId: Machine(seat)));
            if (registered)
            {
                Hosts.Add(new($"{HostPool}/sessionHosts/{names.ComputerName}", names.ComputerName, Machine(seat), sessions));
            }
        }

        public Task<PortCallResult<ExamInventory>> ListAsync(string examId, CancellationToken cancellationToken)
        {
            lock (gate)
            {
                return Task.FromResult(ListFails
                    ? new PortCallResult<ExamInventory>(false, azureErrorCode: "AuthorizationFailed", httpStatus: 403)
                    : new PortCallResult<ExamInventory>(true, new([.. Resources], [.. Hosts], HostPoolFound)));
            }
        }

        // Deleting a VM takes its network card and disk along.
        public Task<PortCallResult<bool>> DeleteAsync(ListedExamResource resource, CancellationToken cancellationToken)
        {
            lock (gate)
            {
                Calls.Add("delete");
                if (FailingDeletes > 0)
                {
                    FailingDeletes--;
                    return Task.FromResult(new PortCallResult<bool>(
                        false,
                        azureErrorCode: "TooManyRequests",
                        httpStatus: 429,
                        retryAfter: TimeSpan.FromMinutes(2)));
                }

                Resources.RemoveAll(item => item.Id == resource.Id || item.AttachedToId == resource.Id);
                return Task.FromResult(new PortCallResult<bool>(true, true));
            }
        }

        public Task<PortCallResult<bool>> RemoveSessionHostAsync(
            AvdSessionHostRemovalRequest request,
            CancellationToken cancellationToken)
        {
            lock (gate)
            {
                Calls.Add("removeSessionHost");
                var removed = Hosts.RemoveAll(host => host.Id == request.SessionHostObjectId
                    && (request.Force || host.Sessions == 0)) > 0;
                return Task.FromResult(new PortCallResult<bool>(removed, removed));
            }
        }

        public Task<PortCallResult<bool>> RevokeRegistrationTokenAsync(string examId, CancellationToken cancellationToken)
        {
            Calls.Add("revoke");
            return Task.FromResult(new PortCallResult<bool>(true, true));
        }

        public Task<PortCallResult<bool>> DeleteAsync(
            AvdExamObjectsRemovalRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("removeAvdObjects");
            return Task.FromResult(new PortCallResult<bool>(true, true));
        }

        public Task<PortCallResult<bool>> EnsureAsync(AvdExamObjectsRequest request, CancellationToken cancellationToken) =>
            throw new NotSupportedException();

        public Task<PortCallResult<AvdDrainState>> SetDrainAsync(AvdDrainRequest request, CancellationToken cancellationToken) =>
            throw new NotSupportedException();

        public Task<PortCallResult<AvdRegistrationToken>> IssueRegistrationTokenAsync(
            AvdRegistrationTokenRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();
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

        public PortCallResult<bool> Delete { get; set; } = new(true, true);

        public Task<PortCallResult<bool>> DeleteSeatAsync(
            DeleteSeatRequest request,
            CancellationToken cancellationToken) => Task.FromResult(Delete);

        public Task<PortCallResult<ComputeOperationResult>> DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken) => throw new NotSupportedException();
    }

    private sealed class FixedAvd : IAvdGateway
    {
        public AvdObservation? Observation { get; set; }

        public Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
            AvdObservationRequest request,
            CancellationToken cancellationToken) =>
            Task.FromResult(new PortCallResult<IReadOnlyList<AvdObservation>>(true, [Observation!]));
    }
}
