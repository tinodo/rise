using Rise.Core.Ports;
using Rise.Core.Runtime;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed partial class TickRunnerTests
{
    [TestMethod]
    public async Task RunAsync_ClaimConflictSkipsGatewayAndEvent()
    {
        var fixture = Fixture(1);
        var store = new ConflictingSeatStore(
            fixture.Store);
        var runner = Runner(
            fixture,
            store: store);

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            1,
            result.ClaimConflicts);
        Assert.AreEqual(
            0,
            result.ExternalCalls);
        Assert.AreEqual(
            0,
            fixture.Compute.CreateCalls);
        Assert.AreEqual(
            SeatState.Planned,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.State);
        Assert.IsFalse(fixture.Events.Events.Any(
            item => item.SeatNumber == 1));
    }

    [TestMethod]
    public async Task RunAsync_UnreservedExamCodeSkipsCreate()
    {
        var fixture = Fixture(1);
        var original = await fixture.Store
            .LoadExamAsync(
                fixture.Plan.ExamId,
                CancellationToken.None);
        var seat = original!.Seats.Single();
        var reserved = ExamCodeRegistry.Empty.Allocate(
            fixture.Plan.ExamId,
            seat.Role);
        var wrongRegistry = new ExamCodeRegistry(
        [
            new ExamCodeAssignment(
                "other-exam",
                seat.Role,
                reserved.Assignment.Code),
        ]);
        var wrongState = new ReconcileExamState(
            original.Plan,
            [seat],
            original.BlockedPools,
            batchReleases: original.BatchReleases,
            examCodeRegistry: wrongRegistry);
        await fixture.Store.SeedAsync(wrongState);
        var runner = Runner(fixture);

        var first = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var second = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            SeatState.Creating,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.State);
        Assert.AreEqual(0, fixture.Compute.CreateCalls);
        Assert.IsFalse(first.Executions.Any(
            item => item.ExecutedExternally)
            || second.Executions.Any(
                item => item.ExecutedExternally));
    }

    [TestMethod]
    public async Task RunAsync_CallFailureRetainsSameAttemptAndRetriesSameName()
    {
        var fixture = Fixture(1);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "OperationTimeout",
                504,
                "operation timed out",
                TimeSpan.FromSeconds(10)));
        var runner = Runner(fixture);

        _ = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var failed = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var afterFailure = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(1, afterFailure.Attempt);
        Assert.AreEqual(
            SeatOperationPhase.RetryScheduled,
            afterFailure.OperationPhase);
        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.IsFalse(failed.Executions.Any(
            execution => execution.Succeeded));

        fixture.Clock.Advance(TimeSpan.FromSeconds(10));
        var retried = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var afterRetry = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(1, afterRetry.Attempt);
        Assert.AreEqual(
            afterFailure.Resources.VmName,
            afterRetry.Resources.VmName);
        Assert.AreEqual(2, fixture.Compute.CreateCalls);
        Assert.AreEqual(
            1,
            fixture.Compute.DistinctVmNamesCreated);
        Assert.AreEqual(
            1,
            afterRetry.RetriesExecuted);
        Assert.IsTrue(retried.ExternalCalls >= 1);
    }

    [TestMethod]
    public async Task RunAsync_TickBudgetStopsFurtherScheduling()
    {
        var fixture = Fixture(4);
        fixture.Compute.AdvanceOnCreate =
            TimeSpan.FromSeconds(26);
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1,
                tickBudgetSeconds: 25));

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(1, result.ExternalCalls);
        Assert.IsTrue(result.TickBudgetExceeded);
        Assert.AreEqual(1, fixture.Compute.CreateCalls);
    }

    [TestMethod]
    public async Task RunAsync_ConcurrencyOneAndFourReachSameOutcome()
    {
        var serial = Fixture(4);
        var parallel = Fixture(4);
        var serialRunner = Runner(
            serial,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
        var parallelRunner = Runner(
            parallel,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 4));

        await RunToReady(
            serialRunner,
            serial,
            8);
        await RunToReady(
            parallelRunner,
            parallel,
            8);

        var serialState = await serial.Store
            .LoadExamAsync(
                serial.Plan.ExamId,
                CancellationToken.None);
        var parallelState = await parallel.Store
            .LoadExamAsync(
                parallel.Plan.ExamId,
                CancellationToken.None);
        Assert.AreEqual(
            System.Text.Json.JsonSerializer.Serialize(
                serialState!.Seats),
            System.Text.Json.JsonSerializer.Serialize(
                parallelState!.Seats));
        Assert.IsTrue(serialState.Seats.All(
            seat => seat.State == SeatState.Ready));
        Assert.IsTrue(parallelState.Seats.All(
            seat => seat.State == SeatState.Ready));
    }

    [TestMethod]
    public async Task RunAsync_RestartUsesStoreAndDoesNotDuplicateVm()
    {
        var fixture = Fixture(1);
        var first = Runner(fixture);
        await first.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        await first.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var beforeRestart = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        Assert.AreEqual(
            SeatOperationPhase.CreateSubmitted,
            beforeRestart.OperationPhase);
        Assert.IsNotNull(beforeRestart.OperationReference);

        fixture.Clock.Advance(TimeSpan.FromSeconds(20));
        var restarted = Runner(
            fixture,
            initialGovernor: GovernorSnapshot.Empty);
        var callCount = fixture.Compute.CreateCalls;
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var afterRestart = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(
            callCount,
            fixture.Compute.CreateCalls);
        Assert.AreEqual(
            1,
            afterRestart.Attempt);
        Assert.AreEqual(
            beforeRestart.Resources.VmName,
            afterRestart.Resources.VmName);
        Assert.AreEqual(
            1,
            fixture.Compute.DistinctVmNamesCreated);
    }

    [TestMethod]
    public async Task RunAsync_429BlocksGovernorUntilRetryAfter()
    {
        var fixture = Fixture(1);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "SubscriptionRequestsThrottled",
                429,
                "too many requests",
                TimeSpan.FromSeconds(17)));
        var runner = Runner(fixture);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var throttled = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var write = new GovernorCall(
            fixture.Plan.Pools[0].Pool.Key.SubscriptionId,
            fixture.Plan.Pools[0].Pool.Key.Region,
            GovernorCallKind.ArmWrite);
        var blockedUntil = throttled.GovernorState
            .Find(write.Bucket)!
            .RetryAfterUtc;

        Assert.AreEqual(
            fixture.Clock.UtcNow.AddSeconds(17),
            blockedUntil);
        fixture.Clock.Advance(TimeSpan.FromSeconds(16));
        var beforeRetry = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(0, beforeRetry.ExternalCalls);

        fixture.Clock.Advance(TimeSpan.FromSeconds(1));
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        Assert.AreEqual(2, fixture.Compute.CreateCalls);
    }

    [TestMethod]
    public async Task RunAsync_EmptyGovernorPerformsNoGatewayCall()
    {
        var fixture = Fixture(1);
        var runner = Runner(
            fixture,
            initialGovernor: GovernorSnapshot.Empty);

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(0, fixture.Capacity.GetCalls);
        Assert.AreEqual(0, fixture.Compute.CreateCalls);
        Assert.AreEqual(0, result.ExternalCalls);
        Assert.AreEqual(
            SeatState.Planned,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.State);
    }

    [TestMethod]
    public async Task RunAsync_ReadySeatIsNotChangedByAnotherFailure()
    {
        var fixture = Fixture(2);
        var ready = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        fixture.Compute.MarkExistingVm(
            ready.Resources.VmName);
        var adopted = SeatStateMachine.Adopt(
            ready,
            SeatState.Ready,
            fixture.Now);
        _ = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            ready.Version,
            adopted,
            CancellationToken.None);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "QuotaExceeded",
                409,
                "quota exceeded"));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var storedReady = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(SeatState.Ready, storedReady.State);
        Assert.AreEqual(adopted.Resources, storedReady.Resources);
        Assert.AreEqual(adopted.Version, storedReady.Version);
    }

    [TestMethod]
    public async Task RunAsync_ListedFailureWithoutReasonTakesItsCauseFromTheCreateOperation()
    {
        var fixture = Fixture(1);
        var runner = Runner(fixture);
        for (var tick = 0; tick < 3 && fixture.Compute.CreateCalls == 0; tick++)
        {
            await runner.RunAsync(
                new TickRequest(fixture.Plan.ExamId, Parameters()),
                CancellationToken.None);
            fixture.Clock.Advance(TimeSpan.FromSeconds(1));
        }

        var name = fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!.Resources.VmName;
        fixture.Compute.ListedAsFailed.Add(name);
        fixture.Compute.OperationFailure = new FailureSignal("ZonalAllocationFailed");
        await runner.RunAsync(
            new TickRequest(fixture.Plan.ExamId, Parameters()),
            CancellationToken.None);
        var seat = fixture.Store.GetSeat(fixture.Plan.ExamId, 1)!;

        Assert.IsTrue(fixture.Compute.OperationReads > 0);
        Assert.IsTrue(
            seat.CurrentFailure?.Kind == FailureKind.PermanentZone
            || seat.AttemptHistory.Any(record => record.Kind == FailureKind.PermanentZone),
            $"{seat.State} {seat.FailureReason} {seat.CurrentFailure?.Kind}");
    }

    [TestMethod]
    public async Task RunAsync_AvdEnabledRequiresRegistrationProbeAndDrain()
    {
        var fixture = Fixture(1);
        var seat = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        fixture.Compute.MarkExistingVm(
            seat.Resources.VmName);
        var creating = SeatStateMachine.Transition(
            seat,
            SeatState.Creating,
            fixture.Now);
        creating = SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            fixture.Now,
            fixture.Now.AddMinutes(20));
        _ = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            seat.Version,
            creating,
            CancellationToken.None);
        fixture.Avd.Ready = true;
        var runner = Runner(fixture);
        var parameters = new ReconcileParameters(
            avdEnabled: true,
            requireFreshK1: false,
            backoff: new BackoffParameters(
                10,
                30,
                0));

        for (var tick = 0; tick < 5; tick++)
        {
            await runner.RunAsync(
                new TickRequest(
                    fixture.Plan.ExamId,
                    parameters),
                CancellationToken.None);
            fixture.Clock.Advance(TimeSpan.FromSeconds(1));
        }

        var ready = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        Assert.AreEqual(SeatState.Ready, ready.State);
        Assert.IsNotNull(ready.AvdSessionHostObjectId);
    }

    [TestMethod]
    public async Task RunAsync_GatewayThatRemovesNoDevicesReleasesWithoutADelete()
    {
        var fixture = Fixture(1);
        var seat = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var releasing = SeatStateMachine.Transition(
            seat,
            SeatState.Creating,
            fixture.Now);
        releasing = SeatStateMachine.Transition(
            releasing,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        releasing = SeatStateMachine.Transition(
            releasing,
            SeatState.Abandoned,
            fixture.Now);
        releasing = SeatStateMachine.Transition(
            releasing,
            SeatState.Releasing,
            fixture.Now);
        releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            releasing,
            fixture.Now);
        releasing = SeatStateMachine.ConfirmVmDeleted(
            releasing,
            releasing.CleanupIntents.Single().Resources,
            fixture.Now);
        _ = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            seat.Version,
            releasing,
            CancellationToken.None);
        fixture.Identity.RemovesDevices = false;

        await RunToReady(Runner(fixture), fixture, 2);

        var stored = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        Assert.AreEqual(SeatState.Released, stored.State);
        Assert.AreEqual(0, stored.CleanupIntents.Count);
        Assert.AreEqual(0, fixture.Identity.DeletedObjectIds.Count);
    }

    [TestMethod]
    public async Task InMemorySeatStore_UsesExactVersion()
    {
        var fixture = Fixture(1);
        var current = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var replacement = SeatStateMachine.Transition(
            current,
            SeatState.Creating,
            fixture.Now);

        var conflict = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            99,
            replacement,
            CancellationToken.None);
        var success = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            current.Version,
            replacement,
            CancellationToken.None);

        Assert.AreEqual(
            SeatClaimStatus.VersionConflict,
            conflict.Status);
        Assert.AreEqual(
            SeatClaimStatus.Succeeded,
            success.Status);
        Assert.AreEqual(
            replacement.Version,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.Version);
    }

    [TestMethod]
    public void VirtualClock_NeverMovesBackwards()
    {
        var clock = new VirtualClock(
            new DateTimeOffset(
                2035,
                1,
                1,
                0,
                0,
                0,
                TimeSpan.Zero));

        clock.Advance(TimeSpan.FromSeconds(5));
        Assert.AreEqual(
            5,
            (clock.UtcNow - DateTimeOffset.UnixEpoch).TotalSeconds
            % 60);
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() =>
            clock.Advance(TimeSpan.FromSeconds(-1)));
        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() =>
            clock.AdvanceTo(clock.UtcNow.AddSeconds(-1)));
    }

    private static TickRunner Runner(
        TestFixture fixture,
        ISeatStore? store = null,
        TickRunnerOptions? options = null,
        GovernorSnapshot? initialGovernor = null) =>
        new(
            fixture.Clock,
            store ?? fixture.Store,
            fixture.Compute,
            fixture.Capacity,
            fixture.Avd,
            fixture.Probe,
            fixture.Identity,
            fixture.Events,
            options,
            initialGovernor ?? PrimeGovernor());

    private static async Task RunToReady(
        TickRunner runner,
        TestFixture fixture,
        int ticks)
    {
        for (var tick = 0; tick < ticks; tick++)
        {
            await runner.RunAsync(
                new TickRequest(
                    fixture.Plan.ExamId,
                    Parameters()),
                CancellationToken.None);
            fixture.Clock.Advance(TimeSpan.FromSeconds(1));
        }
    }

    private static ReconcileParameters Parameters() =>
        new(
            avdEnabled: false,
            requireFreshK1: false,
            backoff: new BackoffParameters(
                10,
                30,
                0));

    private static TestFixture Fixture(int seatCount)
    {
        var now = new DateTimeOffset(
            2035,
            1,
            15,
            8,
            30,
            0,
            TimeSpan.Zero);
        var exam = PlannerTestData.Exam(seatCount);
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            1_000,
            assessedAtUtc: now);
        var plan = Planner.CreatePlan(
            exam,
            [pool],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                l99Seconds: 0,
                minPools: 1));
        var seats = Enumerable.Range(1, seatCount)
            .Select(number => Seat.Planned(
                plan.ExamId,
                number,
                SeatRole.Exam,
                pool.Key,
                batchSequence: plan.Batches
                    .First(batch => batch.Pool == pool.Key)
                    .Sequence,
                equivalenceClass: pool.EquivalenceClass))
            .ToArray();
        var store = new InMemorySeatStore();
        store.SeedAsync(
            new ReconcileExamState(plan, seats),
            CancellationToken.None)
            .GetAwaiter()
            .GetResult();
        var clock = new VirtualClock(now);
        var compute = new FakeComputeGateway(clock);
        return new TestFixture(
            now,
            plan,
            clock,
            store,
            compute,
            new FakeCapacityProvider([pool], clock),
            new FakeAvdGateway(clock),
            new FakeProbeGateway(compute, clock),
            new FakeIdentityGateway(compute, clock),
            new RecordingEventSink());
    }

    private static GovernorSnapshot PrimeGovernor()
    {
        var pool = new PoolKey(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var values = new[]
        {
            (GovernorCallKind.ArmRead, 200d),
            (GovernorCallKind.ArmWrite, 160d),
            (GovernorCallKind.ArmDelete, 160d),
            (GovernorCallKind.NetworkWriteOrDelete, 800d),
            (GovernorCallKind.ComputePutVm, 1_200d),
            (GovernorCallKind.ComputeUpdateVm, 1_200d),
            (GovernorCallKind.ComputeDeleteVm, 1_200d),
            (GovernorCallKind.ComputeHighCostGet, 720d),
            (GovernorCallKind.ComputeOperationRead, 12_000d),
        };
        return new GovernorSnapshot(
            values.Select(value =>
            {
                var call = new GovernorCall(
                    pool.SubscriptionId,
                    pool.Region,
                    value.Item1);
                return new GovernorBucketState(
                    call.Bucket,
                    value.Item2,
                    DateTimeOffset.UnixEpoch);
            }));
    }

    private sealed record TestFixture(
        DateTimeOffset Now,
        ExaminationPlan Plan,
        VirtualClock Clock,
        InMemorySeatStore Store,
        FakeComputeGateway Compute,
        FakeCapacityProvider Capacity,
        FakeAvdGateway Avd,
        FakeProbeGateway Probe,
        FakeIdentityGateway Identity,
        RecordingEventSink Events);

    private sealed class ConflictingSeatStore : ISeatStore
    {
        private readonly ISeatStore inner;
        private bool conflictNext = true;

        public ConflictingSeatStore(ISeatStore inner)
        {
            this.inner = inner;
        }

        public Task<ReconcileExamState?> LoadExamAsync(
            string examId,
            CancellationToken cancellationToken) =>
            inner.LoadExamAsync(examId, cancellationToken);

        public Task<IReadOnlyList<Seat>> GetDueSeatsAsync(
            string examId,
            DateTimeOffset utcNow,
            CancellationToken cancellationToken) =>
            inner.GetDueSeatsAsync(
                examId,
                utcNow,
                cancellationToken);

        public async Task<SeatClaimResult> TryReplaceSeatAsync(
            string examId,
            long expectedVersion,
            Seat replacement,
            CancellationToken cancellationToken)
        {
            if (conflictNext)
            {
                conflictNext = false;
                var state = await inner
                    .LoadExamAsync(examId, cancellationToken)
                    .ConfigureAwait(false);
                return new SeatClaimResult(
                    SeatClaimStatus.VersionConflict,
                    state?.Seats.SingleOrDefault(
                        seat =>
                            seat.SeatNumber == replacement.SeatNumber));
            }

            return await inner
                .TryReplaceSeatAsync(
                    examId,
                    expectedVersion,
                    replacement,
                    cancellationToken)
                .ConfigureAwait(false);
        }

        public Task SaveDecisionStateAsync(
            string examId,
            IReadOnlyCollection<PoolKey> blockedPools,
            IReadOnlyCollection<ReconcileBatchRelease> batchReleases,
            CancellationToken cancellationToken) =>
            inner.SaveDecisionStateAsync(
                examId,
                blockedPools,
                batchReleases,
                cancellationToken);
    }

    private sealed class FakeComputeGateway : IComputeGateway
    {
        private readonly VirtualClock clock;
        private readonly object sync = new();
        private readonly HashSet<string> existing = new(
            StringComparer.Ordinal);
        private readonly Queue<FailureSignal> failures = new();
        private readonly Queue<PortCallResult<ComputeOperationResult>>
            failureResponses = new();
        private readonly Dictionary<string, (string Subscription, string Region)>
            locations = new(StringComparer.Ordinal);
        private readonly HashSet<string> createdNames = new(
            StringComparer.Ordinal);

        public FakeComputeGateway(VirtualClock clock)
        {
            this.clock = clock;
        }

        public int CreateCalls { get; private set; }

        public int DistinctVmNamesCreated =>
            createdNames.Count;

        public TimeSpan? AdvanceOnCreate { get; set; }

        public TimeSpan? AdvanceOnObserve { get; set; }

        public bool KeepCreatedVmInvisible { get; set; }

        public Action? OnDelete { get; set; }

        public Func<Seat, ComputeOperationResult>? CreateResult { get; set; }

        public bool ThrowOnCreate { get; set; }

        public List<ObserveVmsRequest> ObserveRequests { get; } = [];

        public HashSet<string> ListedAsFailed { get; } = new(StringComparer.Ordinal);

        public FailureSignal? OperationFailure { get; set; }

        public int OperationReads { get; private set; }

        public void FailNextCreate(FailureSignal failure)
        {
            lock (sync)
            {
                failures.Enqueue(failure);
            }
        }

        public void MarkExistingVm(string name)
        {
            lock (sync)
            {
                existing.Add(name);
            }
        }

        public void MarkExistingVm(
            string name,
            string subscription,
            string region)
        {
            lock (sync)
            {
                existing.Add(name);
                locations[name] = (subscription, region);
            }
        }

        public void FailNextCreate(
            PortCallResult<ComputeOperationResult> response)
        {
            lock (sync)
            {
                failureResponses.Enqueue(response);
            }
        }

        public bool HasVm(string name)
        {
            lock (sync)
            {
                return existing.Contains(name);
            }
        }

        public Task<PortCallResult<ComputeOperationResult>> CreateAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (sync)
            {
                CreateCalls++;
                createdNames.Add(request.Seat.Resources.VmName);
                if (ThrowOnCreate)
                {
                    throw new OperationCanceledException(
                        "Simulated crash after the seat claim.");
                }

                if (AdvanceOnCreate is { } duration)
                {
                    clock.Advance(duration);
                }

                if (failureResponses.Count > 0)
                {
                    return Task.FromResult(
                        failureResponses.Dequeue());
                }

                if (failures.Count > 0)
                {
                    var failure = failures.Dequeue();
                    return Task.FromResult(
                        new PortCallResult<ComputeOperationResult>(
                            false,
                            azureErrorCode: failure.Code,
                            httpStatus: failure.HttpStatus,
                            retryAfter: failure.RetryAfter,
                            callCosts:
                            [
                                new(
                                    GovernorCallKind.ArmWrite,
                                    7),
                                new(
                                    GovernorCallKind.NetworkWriteOrDelete,
                                    1),
                                new(
                                    GovernorCallKind.ComputePutVm,
                                    1),
                                new(
                                    GovernorCallKind.ComputeUpdateVm,
                                    4),
                            ]));
                }

                if (!KeepCreatedVmInvisible)
                {
                    existing.Add(request.Seat.Resources.VmName);
                }

                return Task.FromResult(
                    new PortCallResult<ComputeOperationResult>(
                        true,
                        CreateResult?.Invoke(request.Seat)
                            ?? new ComputeOperationResult(
                                new OperationReference(
                                    $"operation/{request.Seat.SeatNumber}/{request.Seat.Attempt}"),
                                null),
                        httpStatus: 202,
                        callCosts:
                        [
                            new(
                                GovernorCallKind.ArmWrite,
                                7),
                            new(
                                GovernorCallKind.NetworkWriteOrDelete,
                                1),
                            new(
                                GovernorCallKind.ComputePutVm,
                                1),
                            new(
                                GovernorCallKind.ComputeUpdateVm,
                                4),
                        ]));
            }
        }

        public Task<PortCallResult<IReadOnlyList<VmObservation>>>
            ObserveAsync(
                ObserveVmsRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            lock (sync)
            {
                ObserveRequests.Add(request);
                if (AdvanceOnObserve is { } duration)
                {
                    clock.Advance(duration);
                }

                var observations = request.VmNames
                    .Where(name =>
                        existing.Contains(name)
                        && (
                            !locations.TryGetValue(name, out var location)
                            || location.Subscription.Equals(
                                request.SubscriptionId,
                                StringComparison.Ordinal)
                            && location.Region.Equals(
                                request.Region,
                                StringComparison.Ordinal)))
                    .Select(name => ListedAsFailed.Contains(name)
                        ? new VmObservation(
                            name,
                            "Failed",
                            error: new FailureSignal(FailureSignal.UncodedProvisioningFailure),
                            observedAtUtc: clock.UtcNow)
                        : new VmObservation(
                            name,
                            "Succeeded",
                            "Running",
                            observedAtUtc: clock.UtcNow))
                    .OrderBy(
                        observation => observation.VmName,
                        StringComparer.Ordinal)
                    .ToArray();
                return Task.FromResult(
                    new PortCallResult<IReadOnlyList<VmObservation>>(
                        true,
                        observations,
                        httpStatus: 200,
                        callCosts:
                        [
                            new(GovernorCallKind.ArmRead, 1),
                            new(
                                GovernorCallKind.ComputeHighCostGet,
                                1),
                        ]));
            }
        }

        public Task<PortCallResult<VmObservation?>>
            ObserveOperationAsync(
                ObserveOperationRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            OperationReads++;
            var name = request.Seat.Resources.VmName;
            var observation = OperationFailure is not null && ListedAsFailed.Contains(name)
                ? new VmObservation(name, "Failed", error: OperationFailure, observedAtUtc: clock.UtcNow)
                : HasVm(name)
                    ? new VmObservation(
                        name,
                        "Succeeded",
                        "Running",
                        observedAtUtc: clock.UtcNow)
                    : null;
            return Task.FromResult(
                new PortCallResult<VmObservation?>(
                    true,
                    observation,
                    httpStatus: 200,
                    callCosts:
                    [
                        new(
                            GovernorCallKind.ComputeOperationRead,
                            1),
                    ]));
        }

        public Task<PortCallResult<bool>> DeleteSeatAsync(
            DeleteSeatRequest request,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            OnDelete?.Invoke();
            lock (sync)
            {
                existing.Remove(request.Resources.VmName);
            }

            return Task.FromResult(
                new PortCallResult<bool>(
                    true,
                    true,
                    httpStatus: 202,
                    callCosts:
                    [
                        new(GovernorCallKind.ArmDelete, 1),
                        new(
                            GovernorCallKind.NetworkWriteOrDelete,
                            1),
                        new(GovernorCallKind.ComputeDeleteVm, 1),
                    ]));
        }

        public Task<PortCallResult<ComputeOperationResult>>
            DeleteResourceGroupAsync(
                DeleteResourceGroupRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            return Task.FromResult(
                new PortCallResult<ComputeOperationResult>(
                    true,
                    new ComputeOperationResult(null, null),
                    httpStatus: 202,
                    callCosts:
                    [
                        new(GovernorCallKind.ArmDelete, 1),
                    ]));
        }
    }

    private sealed class FakeCapacityProvider : ICapacityProvider
    {
        private IReadOnlyList<PoolCapacityAnswer> pools;
        private readonly VirtualClock clock;

        public FakeCapacityProvider(
            IReadOnlyList<PoolCapacityAnswer> pools,
            VirtualClock clock)
        {
            this.pools = pools;
            this.clock = clock;
        }

        public int GetCalls { get; private set; }

        public IReadOnlyList<PoolCapacityAnswer> Answers => pools;

        public void SetAnswers(
            IEnumerable<PoolCapacityAnswer> answers) =>
            pools = answers
                .OrderBy(
                    answer => answer.Key.StableId,
                    StringComparer.Ordinal)
                .ToArray();

        public Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>>
            GetAsync(
                CapacityRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            GetCalls++;
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<PoolCapacityAnswer>>(
                    true,
                    pools,
                    httpStatus: 200,
                    callCosts:
                    [
                        new(GovernorCallKind.ArmRead, 1),
                    ]));
        }
    }

    private sealed class FakeAvdGateway : IAvdGateway
    {
        private readonly VirtualClock clock;

        public FakeAvdGateway(VirtualClock clock)
        {
            this.clock = clock;
        }

        public bool Ready { get; set; }

        public Task<PortCallResult<IReadOnlyList<AvdObservation>>>
            ObserveAsync(
                AvdObservationRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var observations = Ready
                ? request.Seats
                    .Select(seat => new AvdObservation(
                        seat.Resources.VmName,
                        true,
                        true,
                        clock.UtcNow,
                        $"session/{seat.SeatNumber}",
                        seat.State == SeatState.Registering))
                    .ToArray()
                : Array.Empty<AvdObservation>();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<AvdObservation>>(
                    true,
                    observations,
                    httpStatus: 200));
        }
    }

    private sealed class FakeProbeGateway : IProbeGateway
    {
        private readonly FakeComputeGateway compute;
        private readonly VirtualClock clock;

        public FakeProbeGateway(
            FakeComputeGateway compute,
            VirtualClock clock)
        {
            this.compute = compute;
            this.clock = clock;
        }

        public List<int> RequestSizes { get; } = [];

        public List<IReadOnlyList<int>> RequestedSeatNumbers { get; } = [];

        public Task<PortCallResult<IReadOnlyList<ProbeObservation>>>
            ObserveAsync(
                ProbeObservationRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            RequestSizes.Add(request.Seats.Count);
            RequestedSeatNumbers.Add(
                request.Seats
                    .Select(seat => seat.SeatNumber)
                    .ToArray());
            var observations = request.Seats
                .Where(seat =>
                    compute.HasVm(seat.Resources.VmName))
                .Select(seat => new ProbeObservation(
                    seat.Resources.VmName,
                    true,
                    clock.UtcNow))
                .OrderBy(
                    item => item.VmName,
                    StringComparer.Ordinal)
                .ToArray();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<ProbeObservation>>(
                    true,
                    observations,
                    httpStatus: 200));
        }
    }

    private sealed class FakeIdentityGateway : IIdentityGateway
    {
        private readonly FakeComputeGateway compute;
        private readonly VirtualClock clock;
        private readonly HashSet<string> deleted = new(
            StringComparer.Ordinal);

        public FakeIdentityGateway(
            FakeComputeGateway compute,
            VirtualClock clock)
        {
            this.compute = compute;
            this.clock = clock;
        }

        public bool RemovesDevices { get; set; } = true;

        public List<string> DeletedObjectIds { get; } = [];

        public Dictionary<string, string> ObservedObjectIds { get; } =
            new(StringComparer.Ordinal);

        public Task<PortCallResult<bool>> DeleteAsync(
            DeleteIdentityRequest request,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            DeletedObjectIds.Add(request.IdentityObjectId);
            deleted.Add(request.Resources.VmName);
            return Task.FromResult(
                new PortCallResult<bool>(
                    true,
                    true,
                    httpStatus: 204));
        }

        public Task<PortCallResult<IReadOnlyList<IdentityObservation>>>
            ObserveAsync(
                ObserveIdentityRequest request,
                CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var observations = request.Resources
                .Select(resources => new IdentityObservation(
                    resources.VmName,
                    deleted.Contains(resources.VmName),
                    clock.UtcNow,
                    ObservedObjectIds.GetValueOrDefault(
                        resources.VmName,
                        $"identity/{resources.ComputerName}"),
                    compute.HasVm(resources.VmName)))
                .ToArray();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<IdentityObservation>>(
                    true,
                    observations,
                    httpStatus: 200));
        }
    }

    private sealed class RecordingEventSink : IEventSink
    {
        public List<ReconcileEvent> Events { get; } = [];

        public Task WriteAsync(
            IReadOnlyList<ReconcileEvent> events,
            CancellationToken cancellationToken)
        {
            cancellationToken.ThrowIfCancellationRequested();
            Events.AddRange(events);
            return Task.CompletedTask;
        }
    }
}
