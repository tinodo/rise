using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Core.Tests;

public sealed partial class TickRunnerTests
{
    [TestMethod]
    public void Q1_ReAdoptionKeepsReferencesWithTheirAttempt()
    {
        var fixture = Fixture(1);
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var firstCreating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            firstCreating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.JoinFailed);
        var second = SeatStateMachine.BeginNextAttempt(
            failed,
            failed.Pool,
            7,
            fixture.Now);
        second = SeatStateMachine.WithRuntimeReferences(
            second,
            fixture.Now,
            operationReference: "operation/attempt-2",
            avdSessionHostObjectId: "avd/attempt-2",
            identityObjectId: "identity/attempt-2");

        var adopted = SeatStateMachine.AdoptPreviousAttempt(
            second,
            second.CleanupIntents.Single().Resources,
            SeatState.Ready,
            fixture.Now);
        var displaced = adopted.CleanupIntents.Single();

        Assert.AreEqual(1, adopted.Attempt);
        Assert.IsNull(adopted.OperationReference);
        Assert.IsNull(adopted.AvdSessionHostObjectId);
        Assert.IsNull(adopted.IdentityObjectId);
        Assert.AreEqual(
            2,
            displaced.Resources.Attempt);
        Assert.AreEqual(
            "identity/attempt-2",
            displaced.IdentityObjectId);
    }

    [TestMethod]
    public async Task Q2_CrashAfterPolicyResponseReplaysTheKnownOutcome()
    {
        var fixture = Fixture(1);
        var store = new ThrowAfterSaveStore(
            fixture.Store,
            seat => seat.OperationPhase
                == SeatOperationPhase.CreateSubmitted);
        var runner = Runner(fixture, store: store);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "RequestDisallowedByPolicy",
                403,
                "denied by policy"));

        await Assert.ThrowsExactlyAsync<OperationCanceledException>(
            async () =>
                await runner.RunAsync(
                    new TickRequest(
                        fixture.Plan.ExamId,
                        Parameters()),
                    CancellationToken.None));

        var restarted = Runner(fixture);
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var stored = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(FailureReason.PolicyDenied, stored.FailureReason);
        Assert.AreEqual(
            FailureKind.PermanentPool,
            stored.CurrentFailure!.Kind);
    }

    [TestMethod]
    public async Task Q2_KnownTransientOutcomeRestartsAsRetryNotNewPut()
    {
        var fixture = Fixture(1);
        var store = new ThrowAfterSaveStore(
            fixture.Store,
            seat => seat.OperationPhase
                == SeatOperationPhase.CreateSubmitted);
        var runner = Runner(fixture, store: store);
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "InternalServerError",
                500,
                "temporary"));

        await Assert.ThrowsExactlyAsync<OperationCanceledException>(
            async () =>
                await runner.RunAsync(
                    new TickRequest(
                        fixture.Plan.ExamId,
                        Parameters()),
                    CancellationToken.None));

        var restarted = Runner(fixture);
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        var stored = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(
            SeatOperationPhase.RetryScheduled,
            stored.OperationPhase);
        Assert.IsNotNull(stored.NextActionAt);
    }

    [TestMethod]
    public async Task Q2_PersistedPolicyOutcomeBlocksPeersOnRestart()
    {
        var fixture = Fixture(2);
        var store = new ThrowAfterSaveStore(
            fixture.Store,
            seat => seat.SeatNumber == 1
                && seat.OperationPhase
                    == SeatOperationPhase.CreateSubmitted);
        var runner = Runner(
            fixture,
            store: store,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "RequestDisallowedByPolicy",
                403,
                "denied"));

        await Assert.ThrowsExactlyAsync<OperationCanceledException>(
            async () =>
                await runner.RunAsync(
                    new TickRequest(
                        fixture.Plan.ExamId,
                        Parameters()),
                    CancellationToken.None));
        Assert.AreEqual(1, fixture.Compute.CreateCalls);

        var restarted = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.IsTrue((await fixture.Store.LoadExamAsync(
            fixture.Plan.ExamId,
            CancellationToken.None))!
            .BlockedPools.Contains(
                fixture.Plan.Pools[0].Pool.Key));
    }

    [TestMethod]
    public async Task Q3_SerialPutFailureCannotExhaustAttemptReservationTwice()
    {
        var fixture = Fixture(4);
        var source = fixture.Plan.Pools[0].Pool;
        var target = PlannerTestData.Pool(
            source.Key.SubscriptionId,
            source.Key.Region,
            "2",
            1_000,
            assessedAtUtc: fixture.Now);
        fixture.Capacity.SetAnswers([source, target]);
        var seats = (await fixture.Store.LoadExamAsync(
            fixture.Plan.ExamId,
            CancellationToken.None))!
            .Seats.ToArray();
        seats[0] = SeatStateMachine.Transition(
            seats[0],
            SeatState.Creating,
            fixture.Now);
        var secondCreating = SeatStateMachine.Transition(
            seats[1],
            SeatState.Creating,
            fixture.Now);
        seats[1] = SeatStateMachine.Transition(
            secondCreating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(fixture.Plan, seats));
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "AllocationFailed",
                409,
                "capacity unavailable"));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Round3Parameters(
                    rolloutAttemptFactor: 1.25m)),
            CancellationToken.None);
        var stored = await fixture.Store.LoadExamAsync(
            fixture.Plan.ExamId,
            CancellationToken.None);

        Assert.IsTrue(
            stored!.Seats.Sum(seat => seat.HighestAttemptIssued) <= 5);
        Assert.IsTrue(
            stored.Seats.Count(seat =>
                seat.Attempt == 2) <= 1);
    }

    [TestMethod]
    public async Task Q4_PolicyFailureBlocksLaterSerialPut()
    {
        var fixture = Fixture(2);
        fixture.Compute.FailNextCreate(
            new PortCallResult<ComputeOperationResult>(
                false,
                azureErrorCode: "RequestDisallowedByPolicy",
                httpStatus: 403,
                azureErrorMessage: "denied",
                callCosts:
                [
                    new(GovernorCallKind.ArmWrite, 7),
                    new(GovernorCallKind.NetworkWriteOrDelete, 1),
                    new(GovernorCallKind.ComputePutVm, 1),
                    new(GovernorCallKind.ComputeUpdateVm, 4),
                ]));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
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

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
    }

    [TestMethod]
    public async Task Q4_RemainingWritesZeroStopsLaterSerialPut()
    {
        var fixture = Fixture(2);
        fixture.Compute.FailNextCreate(
            new PortCallResult<ComputeOperationResult>(
                false,
                azureErrorCode: "InternalServerError",
                httpStatus: 500,
                azureErrorMessage: "temporary",
                remainingArmWriteCalls: 0,
                callCosts:
                [
                    new(GovernorCallKind.ArmWrite, 7),
                    new(GovernorCallKind.NetworkWriteOrDelete, 1),
                    new(GovernorCallKind.ComputePutVm, 1),
                    new(GovernorCallKind.ComputeUpdateVm, 4),
                ]));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 1));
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

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                2)!.OperationPhase);
    }

    [TestMethod]
    public async Task Q4_ParallelPutsWithinSubscriptionAreRechecked()
    {
        var fixture = Fixture(2);
        fixture.Compute.FailNextCreate(
            new PortCallResult<ComputeOperationResult>(
                false,
                azureErrorCode: "RequestDisallowedByPolicy",
                httpStatus: 403,
                callCosts:
                [
                    new(GovernorCallKind.ArmWrite, 7),
                    new(GovernorCallKind.NetworkWriteOrDelete, 1),
                    new(GovernorCallKind.ComputePutVm, 1),
                    new(GovernorCallKind.ComputeUpdateVm, 4),
                ]));
        var runner = Runner(
            fixture,
            options: new TickRunnerOptions(
                maxConcurrentCalls: 4));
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

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
    }

    [TestMethod]
    public async Task Q5_UnqueriedReadyHostIsNotDegradedAndCreateHasHeadroom()
    {
        var fixture = Fixture(154);
        var state = await fixture.Store.LoadExamAsync(
            fixture.Plan.ExamId,
            CancellationToken.None);
        var seats = state!.Seats
            .Select(seat =>
            {
                if (seat.SeatNumber <= 153)
                {
                    fixture.Compute.MarkExistingVm(
                        seat.Resources.VmName);
                    return SeatStateMachine.Adopt(
                        seat,
                        SeatState.Ready,
                        fixture.Now);
                }

                return SeatStateMachine.Transition(
                    seat,
                    SeatState.Creating,
                    fixture.Now);
            })
            .ToArray();
        await fixture.Store.SeedAsync(
            new ReconcileExamState(fixture.Plan, seats));
        fixture.Avd.Ready = true;
        var runner = Runner(fixture);
        var parameters = new ReconcileParameters(
            avdEnabled: true,
            requireFreshK1: false,
            backoff: new BackoffParameters(
                10,
                30,
                0));

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                parameters),
            CancellationToken.None);
        var stored = await fixture.Store.LoadExamAsync(
            fixture.Plan.ExamId,
            CancellationToken.None);

        Assert.IsTrue(stored!.Seats
            .Where(seat => seat.SeatNumber <= 153)
            .All(seat => seat.State == SeatState.Ready));
        Assert.IsTrue(
            fixture.Probe.RequestSizes.Single() <= 145);
        Assert.AreEqual(1, fixture.Compute.CreateCalls);
    }

    [TestMethod]
    public async Task Q6_OldAttemptIsObservedInItsOwnRegion()
    {
        var fixture = Fixture(1);
        var sweden = PlannerTestData.Pool(
            "sub-a",
            "swedencentral",
            "1",
            1_000,
            assessedAtUtc: fixture.Now);
        fixture.Capacity.SetAnswers(
            fixture.Capacity.Answers.Append(sweden));
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        var replacement = SeatStateMachine.BeginNextAttempt(
            failed,
            sweden.Key,
            4,
            fixture.Now);
        var old = replacement.CleanupIntents.Single().Resources;
        fixture.Compute.MarkExistingVm(
            old.VmName,
            old.Pool!.SubscriptionId,
            old.Pool.Region);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [replacement]));
        var runner = Runner(
            fixture,
            initialGovernor: PrimeGovernorFor(
                first.Pool,
                sweden.Key));

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                new ReconcileParameters(
                    requireFreshK1: false,
                    backoff: new BackoffParameters(
                        10,
                        30,
                        0))),
            CancellationToken.None);
        var stored = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;

        Assert.AreEqual(
            1,
            stored.Attempt,
            string.Join(
                "; ",
                result.Decision.Actions.Select(action =>
                    $"{action.Kind}:{action.RuleOrParameter}")));
        Assert.AreEqual(old.VmName, stored.Resources.VmName);
        Assert.AreEqual(0, fixture.Compute.CreateCalls);
        Assert.IsTrue(fixture.Compute.ObserveRequests.Any(request =>
            request.Region == old.Pool.Region
            && request.VmNames.Contains(old.VmName)));
    }

    [TestMethod]
    public async Task Q6_CurrentAttemptStillUsesItsNewRegion()
    {
        var fixture = Fixture(1);
        var sweden = PlannerTestData.Pool(
            "sub-a",
            "swedencentral",
            "1",
            1_000,
            assessedAtUtc: fixture.Now);
        fixture.Capacity.SetAnswers(
            fixture.Capacity.Answers.Append(sweden));
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        var replacement = SeatStateMachine.BeginNextAttempt(
            failed,
            sweden.Key,
            4,
            fixture.Now);
        var old = replacement.CleanupIntents.Single().Resources;
        replacement = SeatStateMachine.ConfirmVmDeleted(
            replacement,
            old,
            fixture.Now);
        replacement = SeatStateMachine.ConfirmIdentityDeleted(
            replacement,
            old,
            fixture.Now);
        replacement = SeatStateMachine.Transition(
            replacement,
            SeatState.Creating,
            fixture.Now);
        fixture.Compute.MarkExistingVm(
            replacement.Resources.VmName,
            sweden.Key.SubscriptionId,
            sweden.Key.Region);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [replacement]));
        var runner = Runner(
            fixture,
            initialGovernor: PrimeGovernorFor(
                first.Pool,
                sweden.Key));

        var result = await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.IsTrue(fixture.Compute.ObserveRequests.Any(request =>
            request.Region == sweden.Key.Region
            && request.VmNames.Contains(
                replacement.Resources.VmName)));
        Assert.AreEqual(
            SeatState.Ready,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                1)!.State,
            string.Join(
                "; ",
                result.Decision.Actions.Select(action =>
                    $"{action.Kind}:{action.RuleOrParameter}")));
    }

    [TestMethod]
    public void Q7_CleanupUpdatePreservesActiveAttemptDeadline()
    {
        var fixture = Fixture(1);
        var first = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            first,
            SeatState.Creating,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.AllocationFailed);
        var second = SeatStateMachine.BeginNextAttempt(
            failed,
            failed.Pool,
            2,
            fixture.Now);
        var activeCreating = SeatStateMachine.Transition(
            second,
            SeatState.Creating,
            fixture.Now);
        var deadline = fixture.Now.AddMinutes(20);
        activeCreating = SeatStateMachine.WithOperationPhase(
            activeCreating,
            SeatOperationPhase.CreateSubmitted,
            fixture.Now,
            deadline);
        var old = activeCreating.CleanupIntents.Single().Resources;

        var confirmed = SeatStateMachine.ConfirmVmDeleted(
            activeCreating,
            old,
            fixture.Now.AddSeconds(1));

        Assert.AreEqual(deadline, confirmed.NextActionAt);
        Assert.AreEqual(
            activeCreating.StateEnteredAtUtc,
            confirmed.StateEnteredAtUtc);
        Assert.IsNull(
            confirmed.CleanupIntents.Single().NextActionAtUtc);

        var cleanupRetry = fixture.Now.AddMinutes(1);
        var submitted = SeatStateMachine.MarkVmDeleteSubmitted(
            activeCreating,
            old,
            fixture.Now.AddSeconds(1),
            cleanupRetry);
        Assert.AreEqual(deadline, submitted.NextActionAt);
        Assert.AreEqual(
            activeCreating.StateEnteredAtUtc,
            submitted.StateEnteredAtUtc);
        Assert.AreEqual(
            cleanupRetry,
            submitted.CleanupIntents.Single().NextActionAtUtc);
    }

    [TestMethod]
    public async Task Q8_PutFailurePromotesBufferAndAbandonsFailedSeat()
    {
        var fixture = Fixture(1);
        var examSeat = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        examSeat = SeatStateMachine.Transition(
            examSeat,
            SeatState.Creating,
            fixture.Now);
        var bufferPlan = Seat.Planned(
            fixture.Plan.ExamId,
            2,
            SeatRole.Buffer,
            examSeat.Pool,
            batchSequence: examSeat.BatchSequence,
            enteredAtUtc: fixture.Now,
            equivalenceClass: examSeat.EquivalenceClass);
        var buffer = SeatStateMachine.Adopt(
            bufferPlan,
            SeatState.Ready,
            fixture.Now);
        fixture.Compute.MarkExistingVm(buffer.Resources.VmName);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [examSeat, buffer]));
        fixture.Compute.FailNextCreate(
            new FailureSignal(
                "AllocationFailed",
                409,
                "capacity unavailable"));
        var runner = Runner(fixture);

        await runner.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

        Assert.AreEqual(
            SeatRole.Exam,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                buffer.SeatNumber)!.Role);
        Assert.AreEqual(
            SeatState.Abandoned,
            fixture.Store.GetSeat(
                fixture.Plan.ExamId,
                examSeat.SeatNumber)!.State);
    }

    [TestMethod]
    public async Task Q8_PartialBufferPromotionResumesAfterRestart()
    {
        var fixture = Fixture(1);
        var (failed, buffer) = FailedAndReadyBuffer(fixture);
        await fixture.Store.SeedAsync(
            new ReconcileExamState(
                fixture.Plan,
                [failed, buffer]));
        var store = new ThrowAfterSaveStore(
            fixture.Store,
            seat => seat.SeatNumber == buffer.SeatNumber
                && seat.Role == SeatRole.Exam);
        fixture.Compute.MarkExistingVm(buffer.Resources.VmName);
        var runner = Runner(fixture, store: store);

        await Assert.ThrowsExactlyAsync<OperationCanceledException>(
            async () =>
                await runner.RunAsync(
                    new TickRequest(
                        fixture.Plan.ExamId,
                        Parameters()),
                    CancellationToken.None));

        var restarted = Runner(fixture);
        await restarted.RunAsync(
            new TickRequest(
                fixture.Plan.ExamId,
                Parameters()),
            CancellationToken.None);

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
    public void Q8_PromotedBufferKeepsNamingIdentityAfterRebuild()
    {
        var fixture = Fixture(1);
        var (failed, buffer) = FailedAndReadyBuffer(fixture);
        var state = new ReconcileExamState(
                fixture.Plan,
                [failed, buffer]);
        var decision = Reconciler.Decide(
                new ReconcileInput(
                [
                    new ReconcileExamInput(state),
                ],
                    PrimeGovernor(),
                    fixture.Now,
                    Parameters()));
        var promoted = decision.Seats.Single(
                seat => seat.SeatNumber == buffer.SeatNumber);

        var rebuilt = new ReconcileExamState(
                fixture.Plan,
                decision.Seats);

        Assert.AreEqual(SeatRole.Exam, promoted.Role);
        Assert.AreEqual(SeatRole.Buffer, promoted.NamingRole);
        Assert.AreEqual(
                buffer.AllocatedExamCode,
                promoted.AllocatedExamCode);
        Assert.AreEqual(
                buffer.AllocatedExamCode,
                rebuilt.ExamCodeRegistry
                    .Get(fixture.Plan.ExamId, SeatRole.Buffer)
                    .Code);
    }

    [TestMethod]
    public void GQ1_BlockedBeforePutSeatReachesTheLadder()
    {
        var fixture = Fixture(1);
        var planned = fixture.Store.GetSeat(
            fixture.Plan.ExamId,
            1)!;
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            fixture.Now);
        var blocked = new ReconcileExamState(
            fixture.Plan,
            [creating],
            [creating.Pool]);

        var result = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    blocked,
                    k1Answers: fixture.Capacity.Answers),
            ],
                PrimeGovernor(),
                fixture.Now,
                Parameters()));

        Assert.AreNotEqual(
            SeatState.Creating,
            result.Seats.Single().State);
        Assert.IsTrue(result.Actions.Any(action =>
            action.Kind is ReconcileActionKind.MarkFailed
                or ReconcileActionKind.NotifyHuman
                or ReconcileActionKind.RequestOperatorDecision));
    }

    [TestMethod]
    public async Task GQ2_CreateEventWaitsForGatewayReturn()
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
        Assert.IsFalse(fixture.Events.Events.Any(item =>
            item.Action == ReconcileActionKind.Create));
        Assert.IsFalse(result.Executions.Any(
            item => item.ExecutedExternally));
    }

    [TestMethod]
    public async Task GQ2_ReturnedCreatePublishesItsEvent()
    {
        var fixture = Fixture(1);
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

        Assert.AreEqual(1, fixture.Compute.CreateCalls);
        Assert.IsTrue(fixture.Events.Events.Any(item =>
            item.Action == ReconcileActionKind.Create));
    }

    private static GovernorSnapshot PrimeGovernorFor(
        params PoolKey[] pools)
    {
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
            pools
                .SelectMany(pool => values.Select(value =>
                {
                    var call = new GovernorCall(
                        pool.SubscriptionId,
                        pool.Region,
                        value.Item1);
                    return new GovernorBucketState(
                        call.Bucket,
                        value.Item2,
                        DateTimeOffset.UnixEpoch);
                }))
                .GroupBy(bucket => bucket.Key.StableId)
                .Select(group => group.First()));
    }

    private sealed class ThrowAfterSaveStore : ISeatStore
    {
        private readonly ISeatStore inner;
        private readonly Func<Seat, bool> shouldThrow;
        private bool thrown;

        public ThrowAfterSaveStore(
            ISeatStore inner,
            Func<Seat, bool> shouldThrow)
        {
            this.inner = inner;
            this.shouldThrow = shouldThrow;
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
            var result = await inner.TryReplaceSeatAsync(
                examId,
                expectedVersion,
                replacement,
                cancellationToken).ConfigureAwait(false);
            if (!thrown && result.Succeeded && shouldThrow(replacement))
            {
                thrown = true;
                throw new OperationCanceledException(
                    "Simulated crash after durable Seat save.");
            }

            return result;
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
