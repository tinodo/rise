using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Core.Tests;

public sealed partial class TickRunnerTests
{
    [TestMethod]
    public async Task R1_CleanupUsesIdentityObjectIdFromThatAttempt()
    {
        var fixture = Fixture(1);
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            initial,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.JoinFailed);
        failed = SeatStateMachine.WithRuntimeReferences(
            failed,
            fixture.Now,
            identityObjectId: "identity/attempt-1");
        var active = SeatStateMachine.BeginNextAttempt(
            failed,
            failed.Pool,
            7,
            fixture.Now);
        var oldResources = active.CleanupIntents.Single().Resources;
        active = SeatStateMachine.MarkVmDeleteSubmitted(
            active,
            oldResources,
            fixture.Now,
            fixture.Now);
        active = SeatStateMachine.ConfirmVmDeleted(
            active,
            oldResources,
            fixture.Now);
        active = SeatStateMachine.WithRuntimeReferences(
            active,
            fixture.Now,
            identityObjectId: "identity/attempt-2");
        fixture.Identity.ObservedObjectIds[oldResources.VmName] =
            "identity/attempt-1";
        await fixture.Store.SeedAsync(new ReconcileExamState(
            fixture.Plan,
            [active]));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        CollectionAssert.AreEqual(
            new[] { "identity/attempt-1" },
            fixture.Identity.DeletedObjectIds);
    }

    [TestMethod]
    public async Task R2_RolloutLimitUsesTheWholeCurrentExam()
    {
        var fixture = Fixture(4);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "ProbeFailed",
                400,
                "probe failed"));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
        var parameters = Round3Parameters(
            rolloutAttemptFactor: 1);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                parameters),
            CancellationToken.None);
        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                parameters),
            CancellationToken.None);
        var failed = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(1, failed.Attempt);
        Assert.AreEqual(SeatState.Failed, failed.State);
        Assert.IsTrue(fixture.Events.Events.Any(item =>
            item.Action == ReconcileActionKind.RequestOperatorDecision));
    }

    [TestMethod]
    public void R3_RetryScheduledRevalidatesRevokedK1()
    {
        var fixture = Fixture(1);
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            initial,
            SeatState.Creating,
            fixture.Now);
        var retry = SeatStateMachine.ScheduleRetry(
            creating,
            FailureClassifier.Classify(
                "InternalServerError",
                500,
                "temporary"),
            fixture.Now,
            fixture.Now);
        var denied = PlannerTestData.Pool(
            initial.Pool.SubscriptionId,
            initial.Pool.Region,
            initial.Pool.Zone,
            1_000,
            policyAllowed: false,
            assessedAtUtc: fixture.Now);
        var result = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    new ReconcileExamState(fixture.Plan, [retry]),
                    [
                        new VmObservation(
                            retry.Resources.VmName,
                            error: new FailureSignal(
                                "InternalServerError",
                                500,
                                "old response",
                                callKind:
                                    GovernorCallKind.ArmWrite),
                            observedAtUtc: fixture.Now),
                    ],
                    k1Answers: [denied]),
            ],
                PrimeGovernor(),
                fixture.Now,
                Round3Parameters()));

        Assert.IsFalse(result.Actions.Any(item =>
            item.Kind == ReconcileActionKind.Create));
        Assert.AreEqual(
            SeatState.Abandoned,
            result.Seats.Single().State,
            string.Join(
                "; ",
                result.Actions.Select(action =>
                    $"{action.Kind}:{action.RuleOrParameter}")));
    }

    [TestMethod]
    public async Task R3_429BlocksLaterSerialPutWithoutDoubleBooking()
    {
        var fixture = Fixture(2);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "SubscriptionRequestsThrottled",
                429,
                "throttled",
                TimeSpan.FromSeconds(17)));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));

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

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(1, result.ExternalCalls);
        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                2)!.OperationPhase);
    }

    [TestMethod]
    public async Task R4_DecisionUsesTimeAfterObservation()
    {
        var fixture = Fixture(1);
        var seat = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            seat,
            SeatState.Creating,
            fixture.Now);
        _ = await fixture.Store.TryReplaceSeatAsync(
            fixture.Plan.ExamId,
            seat.Version,
            creating,
            CancellationToken.None);
        fixture.Compute.MarkExistingVm(seat.Resources.VmName);
        fixture.Compute.AdvanceOnObserve =
            TimeSpan.FromMilliseconds(20);
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            SeatState.Ready,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.State);
    }

    [TestMethod]
    public async Task R4_ClaimCannotCrossBudgetBeforePut()
    {
        var fixture = Fixture(1);
        var store = new DelayingSeatStore(
            fixture.Store,
            fixture.Clock);
        var runner = Runner(fixture, store: store);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        store.DelayNextClaim = TimeSpan.FromSeconds(26);

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(0, fixture.Compute.CreateCalls);
        Assert.AreEqual(0, result.ExternalCalls);
        Assert.IsTrue(result.TickBudgetExceeded);
    }

    [TestMethod]
    public void R5_RuntimeReferenceUpdatePreservesDeadline()
    {
        var fixture = Fixture(1);
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            initial,
            SeatState.Creating,
            fixture.Now);
        var deadline = fixture.Now.AddMinutes(20);
        var submitted = SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            fixture.Now,
            deadline);

        var updated = SeatStateMachine.WithRuntimeReferences(
            submitted,
            fixture.Now.AddMilliseconds(20),
            operationReference: "operation/1");

        Assert.AreEqual(deadline, updated.NextActionAt);

        var noDeadline = SeatStateMachine.WithRuntimeReferences(
            creating,
            fixture.Now,
            identityObjectId: "identity/1");
        Assert.IsNull(noDeadline.NextActionAt);
    }

    [TestMethod]
    public async Task R6_RepeatedHumanNotificationDoesNotClaimSameVersion()
    {
        var fixture = Fixture(1);
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            initial,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.UnknownFailure);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(fixture.Plan, [failed]));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var afterFirst = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!.Version;
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.IsTrue(
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.Version
            > afterFirst);
        Assert.AreEqual(1, fixture.Events.Events.Count(item =>
            item.Action == ReconcileActionKind.NotifyHuman));
    }

    [TestMethod]
    public async Task R6_Accepted202WithoutStateProgressIsStable()
    {
        var fixture = Fixture(1);
        fixture.Compute.CreateResult = _ =>
            new ComputeOperationResult(
                new OperationReference("operation/accepted"),
                new VmObservation(
                    fixture.Store.GetSeat(
                        fixture.Plan.ExamId,
                        1)!.Resources.VmName,
                    "Creating",
                    "Starting",
                    observedAtUtc: fixture.Clock.UtcNow));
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
        var submitted = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(
            SeatOperationPhase.CreateSubmitted,
            submitted.OperationPhase);
        Assert.AreEqual(
            "operation/accepted",
            submitted.OperationReference);
        Assert.IsNotNull(submitted.NextActionAt);
    }

    [TestMethod]
    public async Task R7_ReleasingSeatIsNeverAdopted()
    {
        var fixture = Fixture(1);
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            initial,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        var abandoned = SeatStateMachine.Transition(
            failed,
            SeatState.Abandoned,
            fixture.Now,
            FailureReason.AllocationFailed);
        var releasing = SeatStateMachine.Transition(
            abandoned,
            SeatState.Releasing,
            fixture.Now);
        releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            releasing,
            fixture.Now);
        fixture.Compute.MarkExistingVm(
            releasing.Resources.VmName);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(fixture.Plan, [releasing]));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var stored = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreNotEqual(SeatState.Ready, stored.State);
        Assert.AreEqual(SeatState.Releasing, stored.State);
    }

    [TestMethod]
    public async Task R8_ProbeWorkIsSplitAndContinuesLater()
    {
        var fixture = Fixture(153);
        var ready = fixture.Store
            .LoadExamAsync(
                fixture.Plan.ExamId,
                CancellationToken.None)
            .GetAwaiter()
            .GetResult()!
            .Seats
            .Select(seat =>
            {
                fixture.Compute.MarkExistingVm(
                    seat.Resources.VmName);
                return SeatStateMachine.Adopt(
                    seat,
                    SeatState.Ready,
                    fixture.Now);
            })
            .ToArray();
        await fixture.Store.SeedAsync(
            new ReconcileExamState(fixture.Plan, ready));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(1, fixture.Probe.RequestSizes.Count);
        Assert.AreEqual(145, fixture.Probe.RequestSizes[0]);
        fixture.Clock.Advance(TimeSpan.FromMilliseconds(125));
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(1, fixture.Probe.RequestSizes[1]);
    }

    [TestMethod]
    public async Task R9_UseBufferPersistsPromotionBeforeAbandonment()
    {
        var fixture = Fixture(1);
        var (failed, buffer) = FailedAndReadyBuffer(fixture);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [failed, buffer]));
        fixture.Compute.MarkExistingVm(buffer.Resources.VmName);
        var runner = Runner(fixture);

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Round3Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            SeatRole.Exam,
            result.Decision.Seats.Single(
                seat => seat.SeatNumber == buffer.SeatNumber).Role,
            string.Join(
                "; ",
                result.Executions.Select(item =>
                    $"{item.Action.Kind}:{item.ClaimStatus}:{item.Detail}")));
        Assert.AreEqual(
            SeatRole.Exam,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                buffer.SeatNumber)!.Role);
        Assert.AreEqual(
            SeatState.Abandoned,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                failed.SeatNumber)!.State);
    }

    [TestMethod]
    public async Task R9_FailedBufferClaimDoesNotAbandonExamSeat()
    {
        var fixture = Fixture(1);
        var (failed, buffer) = FailedAndReadyBuffer(fixture);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [failed, buffer]));
        fixture.Compute.MarkExistingVm(buffer.Resources.VmName);
        var store = new SeatNumberConflictingStore(
            fixture.Store,
            buffer.SeatNumber);
        var runner = Runner(
            fixture,
            store: store);

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Round3Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            SeatClaimStatus.VersionConflict,
            result.Executions.Single().ClaimStatus,
            string.Join(
                "; ",
                result.Executions.Select(item =>
                    $"{item.Action.Kind}:{item.ClaimStatus}:{item.Detail}")));
        Assert.AreEqual(
            SeatRole.Buffer,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                buffer.SeatNumber)!.Role);
        Assert.AreEqual(
            SeatState.Failed,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                failed.SeatNumber)!.State);
    }

    [TestMethod]
    public void R10_SkippedTrancheRequiresANewExplicitRelease()
    {
        var fixture = Fixture(1);
        var seat = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var batch = fixture.Plan.Batches.Single(
            item => item.Pool == seat.Pool);
        var skippedState = new ReconcileExamState(
            fixture.Plan,
            [seat],
            batchReleases:
            [
                new ReconcileBatchRelease(
                    batch.Sequence,
                    fixture.Now,
                    Disposition:
                        ReconcileBatchDisposition.Skipped),
            ]);
        var first = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    skippedState,
                    k1Answers: fixture.Capacity.Answers),
            ],
                PrimeGovernor(),
                fixture.Now.AddSeconds(1),
                Round3Parameters(maxActionsPerTick: 1)));

        Assert.AreEqual(1, first.Actions.Count);
        Assert.AreEqual(
            ReconcileActionKind.ReleaseBatch,
            first.Actions[0].Kind);
        Assert.AreEqual(
            ReconcileBatchDisposition.Released,
            first.Exams.Single()
                .BatchReleases.Single()
                .Disposition);

        var second = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    first.Exams.Single(),
                    k1Answers: fixture.Capacity.Answers),
            ],
                first.GovernorState,
                fixture.Now.AddSeconds(2),
                Round3Parameters(maxActionsPerTick: 1)));

        Assert.AreEqual(
            ReconcileActionKind.ClaimCreate,
            second.Actions.Single().Kind);
    }

    [TestMethod]
    public async Task GR1_UnknownHumanDecisionIsNonThrowingAndIdempotent()
    {
        await R6_RepeatedHumanNotificationDoesNotClaimSameVersion();
    }

    [TestMethod]
    public async Task GR2_CrashBetweenClaimAndPutRetriesSameName()
    {
        var fixture = Fixture(1);
        var runner = Runner(fixture);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        fixture.Compute.ThrowOnCreate = true;

        await Assert.ThrowsExactlyAsync<OperationCanceledException>(
            async () =>
                await runner.RunAsync(
                    new TickRequest(
                        fixture.Plan.ExamId,
                        Parameters()),
                    CancellationToken.None));
        var crashed = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            crashed.OperationPhase);
        Assert.AreEqual(
            1,
            fixture.Compute.CreateCalls);
        var originalName = crashed.Resources.VmName;
        fixture.Compute.ThrowOnCreate = false;
        var restarted = Runner(fixture);
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            2,
            fixture.Compute.CreateCalls);
        Assert.AreEqual(
            1,
            fixture.Compute.DistinctVmNamesCreated);
        Assert.AreEqual(
            originalName,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.Resources.VmName);
    }

    private static ReconcileParameters Round3Parameters(
        int maxActionsPerTick = 32,
        decimal rolloutAttemptFactor = 1.25m) =>
        new(
            avdEnabled: false,
            maxActionsPerTick: maxActionsPerTick,
            requireFreshK1: false,
            backoff: new BackoffParameters(
                10,
                30,
                0),
            rolloutAttemptFactor: rolloutAttemptFactor);

    private static (Seat Failed, Seat Buffer) FailedAndReadyBuffer(
        TestFixture fixture)
    {
        var initial = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var names = NamingPolicy.Default.ForAllocatedCode(
            initial.AllocatedExamCode,
            initial.SeatNumber,
            9,
            initial.Role);
        var failed = new Seat(
            initial.ExamId,
            initial.SeatNumber,
            SeatRole.Exam,
            SeatState.Failed,
            20,
            9,
            initial.Pool,
            names,
            ladderStep: 5,
            failureReason: FailureReason.AllocationFailed,
            batchSequence: initial.BatchSequence,
            stateEnteredAtUtc: fixture.Now,
            highestAttemptIssued: 9,
            failureClassification:
                FailureClassifier.Classify("AllocationFailed"),
            equivalenceClass: initial.EquivalenceClass,
            allocatedExamCode: initial.AllocatedExamCode);
        var bufferPlanned = Seat.Planned(
            fixture.Plan.ExamId,
            2,
            SeatRole.Buffer,
            initial.Pool,
            batchSequence: initial.BatchSequence,
            enteredAtUtc: fixture.Now,
            equivalenceClass: initial.EquivalenceClass);
        var buffer = SeatStateMachine.Adopt(
            bufferPlanned,
            SeatState.Ready,
            fixture.Now);
        return (failed, buffer);
    }

    private sealed class DelayingSeatStore : ISeatStore
    {
        private readonly ISeatStore inner;
        private readonly VirtualClock clock;

        public DelayingSeatStore(
            ISeatStore inner,
            VirtualClock clock)
        {
            this.inner = inner;
            this.clock = clock;
        }

        public TimeSpan DelayNextClaim { get; set; }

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

        public Task<SeatClaimResult> TryReplaceSeatAsync(
            string examId,
            long expectedVersion,
            Seat replacement,
            CancellationToken cancellationToken)
        {
            if (DelayNextClaim > TimeSpan.Zero)
            {
                clock.Advance(DelayNextClaim);
                DelayNextClaim = TimeSpan.Zero;
            }

            return inner.TryReplaceSeatAsync(
                examId,
                expectedVersion,
                replacement,
                cancellationToken);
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

    private sealed class SeatNumberConflictingStore : ISeatStore
    {
        private readonly ISeatStore inner;
        private readonly int seatNumber;
        private bool conflict = true;

        public SeatNumberConflictingStore(
            ISeatStore inner,
            int seatNumber)
        {
            this.inner = inner;
            this.seatNumber = seatNumber;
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
            if (conflict && replacement.SeatNumber == seatNumber)
            {
                conflict = false;
                var state = await inner
                    .LoadExamAsync(examId, cancellationToken)
                    .ConfigureAwait(false);
                return new SeatClaimResult(
                    SeatClaimStatus.VersionConflict,
                    state?.Seats.SingleOrDefault(
                        seat => seat.SeatNumber == seatNumber));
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
}
