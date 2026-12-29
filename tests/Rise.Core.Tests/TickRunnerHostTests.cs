using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Core.Tests;

public sealed partial class TickRunnerTests
{
    [TestMethod]
    public async Task RunAsync_BringsAHostFromPlannedToReadyOneHostCallAtATime()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        var runner = HostRunner(fixture, world);

        var ready = await TickUntilAsync(runner, fixture, seat => seat.State == SeatState.Ready);
        // One more tick: a Ready host stays Ready on what AVD reports.
        await HostTickAsync(runner, fixture);

        CollectionAssert.AreEqual(
            new[]
            {
                "EnsureExamObjects",
                "AddLoginExtension",
                "Start FirstStart",
                "Restart",
                "Start Enforcement",
                "IssueToken",
                "Start Register with token",
                "SetDrain True",
                "Start Probe",
                "RevokeToken",
                "SetDrain False",
            },
            world.Calls);
        Assert.AreEqual("sessionhosts/1", ready.AvdSessionHostObjectId);
        Assert.AreEqual(SeatState.Ready, fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!.State);
        Assert.IsEmpty(fixture.Probe.RequestSizes);
    }

    [TestMethod]
    public async Task RunAsync_StoresHowAHostCallWasAnsweredAndAsksAgain()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        world.ExtensionRefusals.Enqueue(503);
        world.ExtensionRefusals.Enqueue(400);
        var runner = HostRunner(fixture, world);

        var first = await TickUntilAsync(runner, fixture, seat => seat.Host is not null);
        AssertLoginExtensionCall(first, 1, HostCallState.Uncertain);

        await HostTickAsync(runner, fixture);
        AssertLoginExtensionCall(fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!, 2, HostCallState.Failed);

        await HostTickAsync(runner, fixture);
        AssertLoginExtensionCall(fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!, 3, HostCallState.Accepted);
    }

    [TestMethod]
    public async Task RunAsync_KeepsAHostWhileAvdCannotBeRead()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        var runner = HostRunner(fixture, world);
        await TickUntilAsync(runner, fixture, seat => seat.Host?.Step == HostStep.SessionHost);

        // Longer than the ten minutes the session host step allows.
        world.AvdUnavailable = true;
        for (var tick = 0; tick < 12; tick++)
        {
            await HostTickAsync(runner, fixture);
        }

        world.AvdUnavailable = false;
        var ready = await TickUntilAsync(runner, fixture, seat => seat.State == SeatState.Ready);
        Assert.AreEqual(1, ready.Attempt);
    }

    [TestMethod]
    public async Task RunAsync_CreatesNoVmUntilTheExamObjectsExist()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock) { ExamObjectsRefusal = "AuthorizationFailed" };
        var runner = HostRunner(fixture, world);
        for (var tick = 0; tick < 3; tick++)
        {
            await HostTickAsync(runner, fixture);
        }

        Assert.AreEqual(0, fixture.Compute.CreateCalls);
        var refused = world.Calls.Count;
        Assert.IsTrue(refused >= 2 && world.Calls.All(call => call == "EnsureExamObjects"), string.Join(", ", world.Calls));
        var warning = fixture.Events.Events.Single(e => e.Action == ReconcileActionKind.NotifyHuman);
        StringAssert.Contains(warning.RuleOrParameter, "AuthorizationFailed");

        world.ExamObjectsRefusal = null;
        await TickUntilAsync(runner, fixture, seat => seat.State == SeatState.Ready);

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(refused + 1, world.Calls.Count(call => call == "EnsureExamObjects"));
    }

    [TestMethod]
    public async Task RunAsync_ChecksTheExamObjectsAgainAfterARestartBeforeAToken()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        await TickUntilAsync(HostRunner(fixture, world), fixture, seat => seat.Host is not null);

        var restarted = HostRunner(fixture, world);
        await TickUntilAsync(restarted, fixture, seat => seat.State == SeatState.Ready);

        var ensures = world.Calls
            .Select((call, index) => (call, index))
            .Where(entry => entry.call == "EnsureExamObjects")
            .Select(entry => entry.index)
            .ToArray();
        Assert.HasCount(2, ensures);
        Assert.IsLessThan(world.Calls.IndexOf("IssueToken"), ensures[1]);
    }

    [TestMethod]
    public async Task RunAsync_RemovesTheSessionHostBeforeItsVm()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        fixture.Compute.OnDelete = () => world.Calls.Add("DeleteVm");
        var runner = HostRunner(fixture, world);
        await TickUntilAsync(runner, fixture, seat => seat.State == SeatState.Ready);
        world.SessionHostRemovalRefusals = 2;
        await ReleaseAsync(fixture);

        await TickUntilAsync(runner, fixture, _ => world.Calls.Contains("DeleteVm"));

        CollectionAssert.AreEqual(
            new[] { "RemoveSessionHost", "RemoveSessionHost", "RemoveSessionHost", "DeleteVm" },
            world.Calls.Where(call => call is "RemoveSessionHost" or "DeleteVm").ToArray());
        Assert.IsFalse(fixture.Events.Events.Any(e => e.Action == ReconcileActionKind.NotifyHuman));
    }

    [TestMethod]
    public async Task RunAsync_DeletesTheVmAfterRepeatedlyFailingToRemoveItsSessionHost()
    {
        var fixture = Fixture(1);
        var world = new HostWorld(fixture.Clock);
        fixture.Compute.OnDelete = () => world.Calls.Add("DeleteVm");
        var runner = HostRunner(fixture, world);
        await TickUntilAsync(runner, fixture, seat => seat.State == SeatState.Ready);
        world.SessionHostRemovalRefusals = int.MaxValue;
        await ReleaseAsync(fixture);

        await TickUntilAsync(runner, fixture, _ => world.Calls.Contains("DeleteVm"));

        var attempts = new HostStepSettings("tenant-1").SessionHostRemovalAttempts;
        Assert.AreEqual(attempts, world.Calls.Count(call => call == "RemoveSessionHost"));
        var warning = fixture.Events.Events.Single(e => e.Action == ReconcileActionKind.NotifyHuman);
        StringAssert.Contains(warning.RuleOrParameter, "stays in the host pool");
    }

    [TestMethod]
    public async Task RunAsync_RefusesHostModeWithoutTheHostPorts()
    {
        var fixture = Fixture(1);
        var runner = Runner(fixture);

        await Assert.ThrowsExactlyAsync<InvalidOperationException>(() =>
            runner.RunAsync(new TickRequest(fixture.Plan.ExamId, HostParameters()), CancellationToken.None));
        Assert.AreEqual(0, fixture.Compute.CreateCalls);
    }

    private static void AssertLoginExtensionCall(Seat seat, int number, HostCallState state)
    {
        var call = seat.Host!.LastCall(HostCallKind.AddLoginExtension)!;
        Assert.AreEqual((number, state), (call.Number, call.State));
    }

    private static TickRunner HostRunner(TestFixture fixture, HostWorld world) =>
        new(
            fixture.Clock,
            fixture.Store,
            fixture.Compute,
            fixture.Capacity,
            world,
            fixture.Probe,
            fixture.Identity,
            fixture.Events,
            initialGovernorState: PrimeGovernor(),
            hostStepPorts: new HostStepPorts(world, world, world, world));

    private static ReconcileParameters HostParameters() =>
        new(
            avdEnabled: true,
            requireFreshK1: false,
            backoff: new BackoffParameters(10, 30, 0))
        {
            HostSteps = new HostStepSettings("tenant-1"),
        };

    private static async Task HostTickAsync(TickRunner runner, TestFixture fixture)
    {
        await runner.RunAsync(
            new TickRequest(fixture.Plan.ExamId, HostParameters()),
            CancellationToken.None);
        fixture.Clock.Advance(TimeSpan.FromMinutes(1));
    }

    private static async Task ReleaseAsync(TestFixture fixture)
    {
        var seat = fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!;
        var now = fixture.Clock.UtcNow;
        var releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            SeatStateMachine.Transition(seat, SeatState.Releasing, now),
            now);
        _ = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            seat.Version,
            releasing,
            CancellationToken.None);
    }

    private static async Task<Seat> TickUntilAsync(TickRunner runner, TestFixture fixture, Func<Seat, bool> reached)
    {
        for (var tick = 0; tick < 25; tick++)
        {
            await HostTickAsync(runner, fixture);
            var seat = fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!;
            if (reached(seat))
            {
                return seat;
            }
        }

        var last = fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!;
        throw new AssertFailedException($"The seat stayed {last.State} at step {last.Host?.Step}.");
    }

    // The VM, the script steps in it and the AVD service behind the host ports, for one healthy host.
    private sealed class HostWorld(VirtualClock clock)
        : IVmLifecycleGateway, IGuestGateway, IAvdCommandGateway, IAvdGateway, IAvdExamObjectsGateway
    {
        private readonly DateTimeOffset firstBoot = clock.UtcNow;
        private DateTimeOffset? restartedAt;
        private bool extensionInstalled;
        private bool registered;
        private bool draining;

        public List<string> Calls { get; } = [];

        public Queue<int> ExtensionRefusals { get; } = new();

        public bool AvdUnavailable { get; set; }

        public string? ExamObjectsRefusal { get; set; }

        public int SessionHostRemovalRefusals { get; set; }

        public Task<PortCallResult<bool>> EnsureAsync(
            AvdExamObjectsRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("EnsureExamObjects");
            return ExamObjectsRefusal is { } code
                ? Task.FromResult(new PortCallResult<bool>(false, azureErrorCode: code, httpStatus: 403))
                : Answer(true);
        }

        public Task<PortCallResult<bool>> DeleteAsync(
            AvdExamObjectsRemovalRequest request,
            CancellationToken cancellationToken) =>
            Answer(true);

        public Task<PortCallResult<LoginExtensionObservation>> AddLoginExtensionAsync(
            LoginExtensionRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("AddLoginExtension");
            if (ExtensionRefusals.TryDequeue(out var status))
            {
                return Task.FromResult(new PortCallResult<LoginExtensionObservation>(false, httpStatus: status));
            }

            extensionInstalled = true;
            return Answer(Extension());
        }

        public Task<PortCallResult<LoginExtensionObservation>> ReadLoginExtensionAsync(
            LoginExtensionRequest request,
            CancellationToken cancellationToken) =>
            Answer(Extension());

        public Task<PortCallResult<RestartVmResult>> RestartAsync(
            RestartVmRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("Restart");
            restartedAt = clock.UtcNow;
            return Answer(new RestartVmResult(new OperationReference("restart/1")));
        }

        public Task<PortCallResult<VmOperationObservation>> ObserveRestartAsync(
            OperationReference operation,
            CancellationToken cancellationToken) =>
            Answer(new VmOperationObservation(VmOperationState.Succeeded, clock.UtcNow));

        public Task<PortCallResult<GuestStartOutcome>> StartAsync(
            GuestStartRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add(request.RegistrationToken is null
                ? $"Start {request.Key.Step}"
                : $"Start {request.Key.Step} with token");
            registered |= request.Key.Step == GuestStep.Register;
            return Answer(GuestStartOutcome.Submitted);
        }

        public Task<PortCallResult<GuestObservation>> ReadAsync(
            GuestStepRequest request,
            CancellationToken cancellationToken) =>
            Answer(new GuestObservation(
                GuestReadState.Reported,
                clock.UtcNow,
                new GuestReport(
                    request.Step,
                    GuestStepStatus.Ok,
                    0,
                    string.Empty,
                    restartedAt ?? firstBoot,
                    Facts(request.Step))));

        public Task<PortCallResult<bool>> RemoveAsync(
            GuestStepRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add($"Remove {request.Step}");
            return Answer(true);
        }

        public Task<PortCallResult<AvdDrainState>> SetDrainAsync(
            AvdDrainRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add($"SetDrain {request.DrainModeEnabled}");
            draining = request.DrainModeEnabled;
            return Answer(new AvdDrainState(request.SessionHostObjectId, draining, clock.UtcNow));
        }

        public Task<PortCallResult<bool>> RemoveSessionHostAsync(
            AvdSessionHostRemovalRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("RemoveSessionHost");
            if (SessionHostRemovalRefusals > 0)
            {
                SessionHostRemovalRefusals--;
                return Task.FromResult(new PortCallResult<bool>(false, httpStatus: 503));
            }

            return Answer(true);
        }

        public Task<PortCallResult<AvdRegistrationToken>> IssueRegistrationTokenAsync(
            AvdRegistrationTokenRequest request,
            CancellationToken cancellationToken)
        {
            Calls.Add("IssueToken");
            return Answer(new AvdRegistrationToken("test-token", clock.UtcNow + request.Validity));
        }

        public Task<PortCallResult<bool>> RevokeRegistrationTokenAsync(
            string examId,
            CancellationToken cancellationToken)
        {
            Calls.Add("RevokeToken");
            return Answer(true);
        }

        public Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
            AvdObservationRequest request,
            CancellationToken cancellationToken) =>
            AvdUnavailable
                ? Task.FromResult(new PortCallResult<IReadOnlyList<AvdObservation>>(false, httpStatus: 503))
                : Answer<IReadOnlyList<AvdObservation>>(registered
                    ? request.Seats
                        .Select(seat => new AvdObservation(
                            seat.Resources.VmName,
                            !draining,
                            true,
                            clock.UtcNow,
                            $"sessionhosts/{seat.SeatNumber}",
                            draining,
                            clock.UtcNow))
                        .ToArray()
                    : []);

        private LoginExtensionObservation Extension() =>
            new(extensionInstalled ? LoginExtensionState.Succeeded : LoginExtensionState.NotFound, clock.UtcNow);

        private static GuestFacts Facts(GuestStep step) => step switch
        {
            GuestStep.FirstStart => new FirstStartFacts("success", true, "tenant-1", "device-1", true),
            GuestStep.Enforcement => new EnforcementFacts("proven", 5, null),
            GuestStep.Register => new RegisterFacts(true),
            _ => new ProbeFacts(true, "2026.12.10", "26100", "exam", []),
        };

        private static Task<PortCallResult<T>> Answer<T>(T value) =>
            Task.FromResult(new PortCallResult<T>(true, value, httpStatus: 200));
    }
}
