using Rise.Core.Runtime;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class B1ciRound2ImportantTests
{
    [TestMethod]
    public void H6_PermanentFailureDuringRetryBackoffSkipsPut()
    {
        var fixture = OnePoolFixture(1);
        var retry = SeatStateMachine.ScheduleRetry(
            Creating(
                fixture.Plan,
                fixture.Plan.Pools[0].Pool.Key,
                1,
                fixture.Now),
            FailureClassifier.Classify(
                "InternalServerError",
                500),
            fixture.Now,
            fixture.Now.AddSeconds(30));

        var result = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    new ReconcileExamState(
                        fixture.Plan,
                        [retry]),
                    [
                        new VmObservation(
                            retry.Resources.VmName,
                            "Failed",
                            error: new FailureSignal(
                                "RequestDisallowedByPolicy",
                                403,
                                "policy denied")),
                    ]),
            ],
                GovernorSnapshot.Empty,
                fixture.Now.AddSeconds(1),
                new ReconcileParameters(
                    maxRetries: 3,
                    requireFreshK1: false)));

        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.Create));
        Assert.AreEqual(
            FailureReason.PolicyDenied,
            result.Seats.Single().CurrentFailure?.Reason);
    }

    [TestMethod]
    public void H6_429AtRetryBudgetZeroStillBlocksGovernor()
    {
        var fixture = OnePoolFixture(1);
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);
        var now = fixture.Now;
        var result = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    new ReconcileExamState(
                        fixture.Plan,
                        [seat]),
                    [
                        new VmObservation(
                            seat.Resources.VmName,
                            "Failed",
                            error: new FailureSignal(
                                "SubscriptionRequestsThrottled",
                                429,
                                retryAfter: TimeSpan.FromSeconds(17),
                                callKind: GovernorCallKind.ArmWrite)),
                    ]),
            ],
                PrimeGovernor(fixture.Plan.Pools[0].Pool.Key),
                now,
                new ReconcileParameters(
                    maxRetries: 0,
                    requireFreshK1: false)));
        var write = new GovernorCall(
            seat.Pool.SubscriptionId,
            seat.Pool.Region,
            GovernorCallKind.ArmWrite);

        Assert.AreEqual(
            now.AddSeconds(17),
            result.GovernorState
                .Find(write.Bucket)?
                .RetryAfterUtc);
        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.Create));
    }

    [TestMethod]
    public void H7_TrancheOffsetIsDeltaFromPreviousReleaseAnchor()
    {
        var fixture = ThreeTrancheFixture();
        var seats = ReconcileExamState.FromPlan(
            fixture.Plan).Seats.ToList();
        var first = fixture.Plan.Batches
            .Where(batch => batch.Tranche == 1)
            .ToArray();
        var second = fixture.Plan.Batches
            .Where(batch => batch.Tranche == 2)
            .ToArray();
        var third = fixture.Plan.Batches
            .Where(batch => batch.Tranche == 3)
            .ToArray();
        var releases = first.Select(batch =>
            new ReconcileBatchRelease(
                batch.Sequence,
                fixture.Now,
                fixture.Plan.Pools[0].Pool.AssessedAtUtc))
            .Concat(
                second.Select(batch =>
                    new ReconcileBatchRelease(
                        batch.Sequence,
                        fixture.Now.AddSeconds(
                            second[0].ReleaseOffsetSeconds
                            - first[0].ReleaseOffsetSeconds),
                        fixture.Plan.Pools[0].Pool.AssessedAtUtc)))
            .ToArray();
        var firstAndSecondSeats = seats
            .Where(seat =>
                seat.BatchSequence is int sequence
                && (
                    first.Any(batch =>
                        batch.Sequence == sequence)
                    || second.Any(batch =>
                        batch.Sequence == sequence)))
            .Select(seat => SeatStateMachine.Adopt(
                seat,
                SeatState.Ready,
                fixture.Now))
            .ToArray();
        foreach (var ready in firstAndSecondSeats)
        {
            seats[seats.FindIndex(
                seat => seat.SeatNumber == ready.SeatNumber)] =
                ready;
        }

        var expected = releases.Max(
                release => release.ReleasedAtUtc)
            .AddSeconds(
                third[0].ReleaseOffsetSeconds
                - second[0].ReleaseOffsetSeconds);
        var state = new ReconcileExamState(
            fixture.Plan,
            seats,
            batchReleases: releases);
        var observations = seats
            .Where(seat => seat.State == SeatState.Ready)
            .Select(seat => ReadyObservation(
                seat.Resources.VmName,
                expected))
            .ToArray();

        var tooSoon = Reconciler.Decide(
            new ReconcileInput(
                [new ReconcileExamInput(
                    state,
                    observations)],
                GovernorSnapshot.Empty,
                expected.AddTicks(-1),
                new ReconcileParameters(
                    requireFreshK1: false)));
        var due = Reconciler.Decide(
            new ReconcileInput(
                [new ReconcileExamInput(
                    state,
                    observations)],
                GovernorSnapshot.Empty,
                expected,
                new ReconcileParameters(
                    requireFreshK1: false)));

        Assert.IsFalse(tooSoon.Exams.Single().ReleasedBatches.Any(
            sequence => third.Any(batch =>
                batch.Sequence == sequence)));
        Assert.IsTrue(due.Exams.Single().ReleasedBatches.Any(
            sequence => third.Any(batch =>
                batch.Sequence == sequence)));
    }

    [TestMethod]
    public void H7_BlockedPoolRelocatesInsteadOfSilentlySkipping()
    {
        var fixture = TwoPoolTranchesFixture();
        var firstTranche = fixture.Plan.Batches
            .Where(batch => batch.Tranche == 1)
            .ToArray();
        var blockedPool = firstTranche[0].Pool;
        var healthyBatch = firstTranche.First(
            batch => batch.Pool != blockedPool);
        var seats = ReconcileExamState.FromPlan(
            fixture.Plan).Seats.ToList();
        foreach (var seat in seats.Where(seat =>
            seat.BatchSequence == healthyBatch.Sequence).ToArray())
        {
            var ready = SeatStateMachine.Adopt(
                seat,
                SeatState.Ready,
                fixture.Now);
            seats[seats.FindIndex(item =>
                item.SeatNumber == seat.SeatNumber)] = ready;
        }

        var state = new ReconcileExamState(
            fixture.Plan,
            seats,
            blockedPools: [blockedPool],
            batchReleases:
            [
                new ReconcileBatchRelease(
                    healthyBatch.Sequence,
                    fixture.Now,
                    fixture.Plan.Pools.First(
                        pool => pool.Pool.Key == healthyBatch.Pool)
                        .Pool.AssessedAtUtc),
            ]);
        var nextTrancheHealthy = fixture.Plan.Batches.First(
            batch => batch.Tranche == 2
                && batch.Pool == healthyBatch.Pool);
        var now = fixture.Now.AddSeconds(
            nextTrancheHealthy.ReleaseOffsetSeconds);
        var firstResult = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    state,
                    seats.Where(seat =>
                        seat.State == SeatState.Ready)
                        .Select(seat => ReadyObservation(
                            seat.Resources.VmName,
                            now))
                        .ToArray()),
            ],
                GovernorSnapshot.Empty,
                now,
                new ReconcileParameters(
                    requireFreshK1: false)));
        var result = Reconciler.Decide(
            new ReconcileInput(
                [new ReconcileExamInput(
                    firstResult.Exams.Single(),
                    firstResult.Seats.Where(seat =>
                        seat.State == SeatState.Ready)
                        .Select(seat => ReadyObservation(
                            seat.Resources.VmName,
                            now))
                        .ToArray())],
                firstResult.GovernorState,
                now,
                new ReconcileParameters(
                    requireFreshK1: false)));
        Assert.IsFalse(result.Seats.Any(
            seat =>
                seat.Role == SeatRole.Exam
                && seat.Pool == blockedPool
                && seat.State == SeatState.Planned));
        Assert.IsTrue(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.Replace));
    }

    [TestMethod]
    public void H8_StepThreeCannotSwitchEquivalenceClass()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5",
            equivalenceClass: "E5");
        var mixedClass = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D8s_v5",
            equivalenceClass: "E6");
        var seat = Failed(source.Key);
        var decision = Ladder.Decide(new LadderInput(
            seat,
            FailureClassifier.Classify(
                "OverconstrainedAllocationRequest"),
            [source, mixedClass],
            ["E5", "E6"],
            nowUtc: fixtureTime,
            deadlineUtc: fixtureTime.AddMinutes(30),
            mixingAllowed: true,
            shortagePlaces: 1,
            allowedRegions: ["westeurope"]));

        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
    }

    [TestMethod]
    public void H8_AttemptNineStillUsesReadyBuffer()
    {
        var pool = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var seat = FailedWithAttempt(
            pool.Key,
            9);
        var decision = Ladder.Decide(new LadderInput(
            seat,
            FailureClassifier.Classify("QuotaExceeded"),
            [pool],
            ["E5"],
            nowUtc: fixtureTime,
            deadlineUtc: fixtureTime.AddMinutes(30),
            shortagePlaces: 1,
            readyBufferSeats: 1));

        Assert.AreEqual(6, decision.Step);
        Assert.AreEqual(LadderAction.UseBuffer, decision.Action);
    }

    [TestMethod]
    public void H8_GH3_NoPoolCandidateEndsAtHumanStep()
    {
        var pool = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var noQuota = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            0);
        var decision = Ladder.Decide(new LadderInput(
            Failed(pool.Key),
            FailureClassifier.Classify("QuotaExceeded"),
            [noQuota],
            ["E5"],
            nowUtc: fixtureTime,
            deadlineUtc: fixtureTime.AddMinutes(30),
            shortagePlaces: 1));

        Assert.AreEqual(8, decision.Step);
        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
    }

    [TestMethod]
    public void H9_NotificationNotClaimedLeavesSeatFailedForReplay()
    {
        var fixture = OnePoolFixture(1);
        var failed = Failed(
            fixture.Plan);
        var state = new ReconcileExamState(
            fixture.Plan,
            [failed]);
        var first = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(state, []),
            ],
                GovernorSnapshot.Empty,
                fixture.Now,
                new ReconcileParameters(
                    maxRetries: 0,
                    requireFreshK1: false,
                    tickBudgetSeconds: 0.01,
                    actionTiming: new ActionTimingParameters(
                        localActionSeconds: 0.01,
                        humanNotificationSeconds: 1))));
        Assert.AreEqual(SeatState.Failed, first.Seats.Single().State);

        var second = Reconciler.Decide(
            new ReconcileInput(
            [
                new ReconcileExamInput(
                    first.Exams.Single(),
                    []),
            ],
                first.GovernorState,
                fixture.Now,
                new ReconcileParameters(
                    maxRetries: 0,
                    requireFreshK1: false,
                    tickBudgetSeconds: 1)));
        Assert.IsTrue(second.Actions.Any(action =>
            action.Kind == ReconcileActionKind.NotifyHuman));
    }

    [TestMethod]
    public void H10_GH8_ReplacementUsesReservedExamCode()
    {
        var pool = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var registry = new ExamCodeRegistry(
        [
            new ExamCodeAssignment(
                "exam-reserved",
                SeatRole.Exam,
                "zzzzzzzzzz"),
        ]);
        var planned = Seat.Planned(
            "exam-reserved",
            1,
            SeatRole.Exam,
            pool.Key,
            allocatedExamCode:
                registry.Get("exam-reserved").Code);
        var failed = SeatStateMachine.Transition(
            SeatStateMachine.Transition(
                planned,
                SeatState.Creating,
                fixtureTime),
            SeatState.Failed,
            fixtureTime,
            FailureReason.SkuNotAvailable);
        var next = SeatStateMachine.BeginNextAttempt(
            failed,
            pool.Key,
            3,
            fixtureTime);

        Assert.AreEqual(
            "zzzzzzzzzz",
            next.AllocatedExamCode);
        StringAssert.Contains(
            next.Resources.VmName,
            "zzzzzzzzzz");
    }

    [TestMethod]
    public void GH8_FromPlanUsesSuppliedRegistryReservation()
    {
        var fixture = OnePoolFixture(1);
        var registry = ExamCodeRegistry.Empty.Allocate(
            fixture.Plan.ExamId);
        var colliding = registry.Registry;
        var code = colliding.Get(fixture.Plan.ExamId).Code;
        var state = ReconcileExamState.FromPlan(
            fixture.Plan,
            examCodeRegistry: colliding);

        Assert.AreEqual(
            code,
            state.Seats
                .Where(seat => seat.Role == SeatRole.Exam)
                .First()
                .AllocatedExamCode);
        Assert.AreEqual(
            code,
            state.ExamCodeRegistry
                .Get(fixture.Plan.ExamId)
                .Code);
    }

    [TestMethod]
    public void H11_GH4_ReserveIsPartOfWaitUntil()
    {
        var call = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);
        var now = fixtureTime;
        var snapshot = new GovernorSnapshot(
        [
            new GovernorBucketState(
                call.Bucket,
                0,
                now),
        ]);
        var result = Governor.Evaluate(
            snapshot,
            [call],
            now);

        Assert.AreEqual(
            now.AddSeconds(1.125),
            result.RetryAtUtc);
    }

    [TestMethod]
    public void H11_RestartWaitsForUnknownNetworkWindowHistory()
    {
        var call = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.NetworkWriteOrDelete,
            700);
        var now = fixtureTime;
        var first = Governor.Evaluate(
            GovernorSnapshot.Empty,
            [call],
            now);
        Assert.AreEqual(
            now.AddSeconds(300),
            first.RetryAtUtc);

        var safeSnapshot = new GovernorSnapshot(
        [
            new GovernorBucketState(
                call.Bucket,
                800,
                now,
                windowSafeAtUtc: now),
        ]);
        var restored = Governor.Evaluate(
            safeSnapshot,
            [call],
            now);
        Assert.IsTrue(restored.Granted);
    }

    private static DateTimeOffset fixtureTime =
        new(
            2035,
            1,
            1,
            0,
            0,
            0,
            TimeSpan.Zero);

    private static TestFixture OnePoolFixture(long places)
    {
        var exam = PlannerTestData.Exam(places);
        var now = exam.DeadlineUtc.AddMinutes(-30);
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            1_000,
            assessedAtUtc: now);
        return new(
            Planner.CreatePlan(
                exam,
                [pool],
                parameters: new PlannerParameters(
                    maxPoolShare: 1,
                    minPools: 1,
                    l99Seconds: null)),
            now);
    }

    private static TestFixture ThreeTrancheFixture()
    {
        var exam = PlannerTestData.Exam(3_000);
        var now = exam.DeadlineUtc.AddMinutes(-30);
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10_000,
            assessedAtUtc: now);
        return new(
            Planner.CreatePlan(
                exam,
                [pool],
                parameters: new PlannerParameters(
                    batchSizeFraction: 0.33,
                    maxPoolShare: 1,
                    minPools: 1,
                    l99Seconds: null)),
            now);
    }

    private static TestFixture TwoPoolTranchesFixture()
    {
        var exam = PlannerTestData.Exam(100);
        var now = exam.DeadlineUtc.AddMinutes(-30);
        var pools = new[]
        {
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                1_000,
                assessedAtUtc: now),
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "2",
                1_000,
                assessedAtUtc: now),
        };
        return new(
            Planner.CreatePlan(
                exam,
                pools,
                parameters: new PlannerParameters(
                    batchSizeFraction: 0.5,
                    maxPoolShare: 0.5,
                    minPools: 2,
                    l99Seconds: null)),
            now);
    }

    private static PoolCapacityAnswer Pool(
        string subscription,
        string region,
        string zone,
        string vmSize,
        string equivalenceClass = "E5") =>
        PlannerTestData.Pool(
            subscription,
            region,
            zone,
            100,
            vmSize: vmSize,
            equivalenceClass: equivalenceClass,
            assessedAtUtc: fixtureTime);

    private static Seat Creating(
        ExaminationPlan plan,
        PoolKey pool,
        int number,
        DateTimeOffset now)
    {
        var planned = Seat.Planned(
            plan.ExamId,
            number,
            SeatRole.Exam,
            pool,
            batchSequence: plan.Batches.First(
                batch => batch.Pool == pool).Sequence,
            equivalenceClass: plan.Pools.First(
                item => item.Pool.Key == pool)
                .Pool.EquivalenceClass);
        return SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            now);
    }

    private static Seat Failed(PoolKey pool)
    {
        var planned = Seat.Planned(
            "exam-important",
            1,
            SeatRole.Exam,
            pool,
            equivalenceClass: "E5");
        return SeatStateMachine.Transition(
            SeatStateMachine.Transition(
                planned,
                SeatState.Creating,
                fixtureTime),
            SeatState.Failed,
            fixtureTime,
            FailureReason.QuotaExceeded);
    }

    private static Seat Failed(ExaminationPlan plan)
    {
        var pool = plan.Pools[0].Pool.Key;
        var planned = Seat.Planned(
            plan.ExamId,
            1,
            SeatRole.Exam,
            pool,
            equivalenceClass: "E5");
        return SeatStateMachine.Transition(
            SeatStateMachine.Transition(
                planned,
                SeatState.Creating,
                fixtureTime),
            SeatState.Failed,
            fixtureTime,
            FailureReason.QuotaExceeded);
    }

    private static Seat FailedWithAttempt(
        PoolKey pool,
        int attempt)
    {
        var names = NamingPolicy.Default.For(
            "exam-attempt-nine",
            1,
            attempt);
        return new Seat(
            "exam-attempt-nine",
            1,
            SeatRole.Exam,
            SeatState.Failed,
            1,
            attempt,
            pool,
            names,
            failureReason: FailureReason.QuotaExceeded,
            highestAttemptIssued: attempt,
            equivalenceClass: "E5");
    }

    private static VmObservation ReadyObservation(
        string name,
        DateTimeOffset observedAt) =>
        new(
            name,
            "Succeeded",
            "Running",
            sessionHostReady: true,
            probeSucceeded: true,
            drainConfirmed: true,
            observedAtUtc: observedAt,
            identityReady: true,
            drainModeEnabled: false);

    private static GovernorSnapshot PrimeGovernor(PoolKey pool) =>
        new(
            new[]
            {
                GovernorCallKind.ArmRead,
                GovernorCallKind.ArmWrite,
                GovernorCallKind.ArmDelete,
                GovernorCallKind.NetworkWriteOrDelete,
                GovernorCallKind.ComputePutVm,
                GovernorCallKind.ComputeUpdateVm,
            }.Select(kind =>
            {
                var call = new GovernorCall(
                    pool.SubscriptionId,
                    pool.Region,
                    kind);
                return new GovernorBucketState(
                    call.Bucket,
                    kind switch
                    {
                        GovernorCallKind.ArmRead => 200d,
                        GovernorCallKind.ArmWrite or
                            GovernorCallKind.ArmDelete => 160d,
                        GovernorCallKind.NetworkWriteOrDelete => 800d,
                        _ => 1_200d,
                    },
                    DateTimeOffset.UnixEpoch);
            }));

    private sealed record TestFixture(
        ExaminationPlan Plan,
        DateTimeOffset Now);
}
