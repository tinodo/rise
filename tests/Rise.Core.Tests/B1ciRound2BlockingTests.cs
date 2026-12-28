using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class B1ciRound2BlockingTests
{
    [TestMethod]
    public void H1_ReadySeatCannotBecomeCleanupTarget()
    {
        var fixture = OnePoolFixture(1);
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);

        Assert.ThrowsExactly<InvalidOperationException>(() =>
            SeatStateMachine.QueueCurrentAttemptCleanup(
                ready,
                fixture.Now));
    }

    [TestMethod]
    public void H1_ReleasingWithoutConfirmedIntentsNeverBecomesReleased()
    {
        var fixture = OnePoolFixture(1);
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);
        var degraded = SeatStateMachine.Transition(
            ready,
            SeatState.Degraded,
            fixture.Now,
            FailureReason.HealthCheckFailed,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            degraded,
            SeatState.Failed,
            fixture.Now);
        var abandoned = SeatStateMachine.Transition(
            failed,
            SeatState.Abandoned,
            fixture.Now);
        var releasing = SeatStateMachine.Transition(
            abandoned,
            SeatState.Releasing,
            fixture.Now);

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [releasing]),
            []);

        Assert.AreEqual(
            SeatState.Releasing,
            result.Seats.Single().State);
        Assert.IsFalse(result.Actions.Any(action =>
            action.RuleOrParameter.Contains(
                "deletion explicitly confirmed",
                StringComparison.Ordinal)));
    }

    [TestMethod]
    public void H1_CanonicalResourceIdentityIgnoresMissingPool()
    {
        var pool = TestPool(
            "sub-a",
            "westeurope",
            "1");
        var names = NamingPolicy.Default.For(
            "exam-canonical",
            1,
            1);
        var withPool = names.InPool(pool);

        Assert.IsTrue(names.SameResource(withPool));
        Assert.AreEqual(names.CanonicalId, withPool.CanonicalId);
    }

    [TestMethod]
    public void H1_FinalIdentityConfirmationReleasesOnlyThen()
    {
        var fixture = OnePoolFixture(1);
        var failed = Failed(
            fixture.Plan,
            fixture.Now);
        var releasing = SeatStateMachine.Transition(
            failed,
            SeatState.Abandoned,
            fixture.Now);
        releasing = SeatStateMachine.Transition(
            releasing,
            SeatState.Releasing,
            fixture.Now);
        releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            releasing,
            fixture.Now);
        var resources = releasing.CleanupIntents.Single().Resources;
        var identityPending = SeatStateMachine.ConfirmVmDeleted(
            releasing,
            resources,
            fixture.Now);
        var submitted = SeatStateMachine.MarkIdentityDeleteSubmitted(
            identityPending,
            resources,
            fixture.Now);
        var released = SeatStateMachine.ConfirmIdentityDeleted(
            submitted,
            resources,
            fixture.Now.AddSeconds(1));

        Assert.AreEqual(SeatState.Released, released.State);
        Assert.AreEqual(0, released.CleanupIntents.Count);
    }

    [TestMethod]
    public void IdentityCleanupByAPerson_ReleasesTheSeatWithoutClaimingADeletion()
    {
        var fixture = OnePoolFixture(1);
        var releasing = SeatStateMachine.QueueCurrentAttemptCleanup(
            SeatStateMachine.Transition(
                SeatStateMachine.Transition(
                    Failed(fixture.Plan, fixture.Now),
                    SeatState.Abandoned,
                    fixture.Now),
                SeatState.Releasing,
                fixture.Now),
            fixture.Now);
        var identityPending = SeatStateMachine.ConfirmVmDeleted(
            releasing,
            releasing.CleanupIntents.Single().Resources,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [identityPending]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters { EntraDevicesRemovedByPerson = true });

        var released = result.Seats.Single();
        Assert.AreEqual(SeatState.Released, released.State);
        Assert.AreEqual(0, released.CleanupIntents.Count);
        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.DeleteIdentityCleanup));
        Assert.IsTrue(result.Events.Any(item =>
            item.RuleOrParameter.Contains(
                "RISE did not delete it",
                StringComparison.Ordinal)));
    }

    [TestMethod]
    public void H2_RunningOldResourceIsNotAdoptedWhileDeleteIsSubmitted()
    {
        var fixture = TwoPoolFixture(2);
        var old = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            old,
            SeatState.Failed,
            fixture.Now,
            FailureReason.ZonalAllocationFailed);
        var replacement = SeatStateMachine.BeginNextAttempt(
            failed,
            fixture.Plan.Pools[1].Pool.Key,
            2,
            fixture.Now);
        var deleting = SeatStateMachine.MarkVmDeleteSubmitted(
            replacement,
            replacement.PendingCleanup.Single(),
            fixture.Now,
            fixture.Now.AddMinutes(1));

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [deleting]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Succeeded",
                    "Running"),
            ]);

        Assert.AreEqual(2, result.Seats.Single().Attempt);
        Assert.AreEqual(
            CleanupPhase.VmDeleteSubmitted,
            result.Seats.Single().CleanupIntents.Single().Phase);
        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.Adopt));
    }

    [TestMethod]
    public void H2_AdoptRejectsTerminalAndCleanupStates()
    {
        var fixture = OnePoolFixture(1);
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);
        var degraded = SeatStateMachine.Transition(
            ready,
            SeatState.Degraded,
            fixture.Now,
            FailureReason.HealthCheckFailed,
            fixture.Now.AddMinutes(2));

        Assert.ThrowsExactly<InvalidOperationException>(() =>
            SeatStateMachine.Adopt(
                ready,
                SeatState.Provisioned,
                fixture.Now));
        Assert.ThrowsExactly<InvalidOperationException>(() =>
            SeatStateMachine.Adopt(
                degraded,
                SeatState.Ready,
                fixture.Now));

        var released = new Seat(
            degraded.ExamId,
            degraded.SeatNumber,
            degraded.Role,
            SeatState.Released,
            checked(degraded.Version + 1),
            degraded.Attempt,
            degraded.Pool,
            degraded.Resources,
            highestAttemptIssued: degraded.HighestAttemptIssued);
        Assert.ThrowsExactly<InvalidOperationException>(() =>
            SeatStateMachine.Adopt(
                released,
                SeatState.Ready,
                fixture.Now));
    }

    [TestMethod]
    public void H3_GH1_RunningVmStillHonorsRegistrationTimeout()
    {
        var fixture = OnePoolFixture(1);
        var provisioned = SeatStateMachine.Adopt(
            Creating(
                fixture.Plan,
                fixture.Plan.Pools[0].Pool.Key,
                1,
                fixture.Now),
            SeatState.Provisioned,
            fixture.Now);
        var registering = SeatStateMachine.Transition(
            provisioned,
            SeatState.Registering,
            fixture.Now,
            nextActionAtUtc: fixture.Now);

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [registering]),
            [
                new VmObservation(
                    registering.Resources.VmName,
                    "Succeeded",
                    "Running",
                    observedAtUtc: fixture.Now),
            ]);

        Assert.AreEqual(2, result.Seats.Single().Attempt);
        Assert.AreEqual(
            FailureReason.AgentNotRegistered,
            result.Seats.Single().AttemptHistory.Last().Reason);
    }

    [TestMethod]
    public void H3_GH1_RunningVmStillHonorsProbeTimeout()
    {
        var fixture = OnePoolFixture(1);
        var probing = Probing(
            fixture.Plan,
            1,
            fixture.Now,
            nextActionAt: fixture.Now);

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [probing]),
            [
                new VmObservation(
                    probing.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: true,
                    observedAtUtc: fixture.Now),
            ]);

        Assert.AreEqual(2, result.Seats.Single().Attempt);
        Assert.AreEqual(
            FailureReason.ProbeFailed,
            result.Seats.Single().AttemptHistory.Last().Reason);
    }

    [TestMethod]
    public void H3_GH7_EvidenceWithoutTimestampIsNotCurrent()
    {
        var fixture = OnePoolFixture(1);
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [ready]),
            [
                new VmObservation(
                    ready.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false),
            ]);

        Assert.AreEqual(
            SeatState.Degraded,
            result.Seats.Single().State);
    }

    [TestMethod]
    public void H3_DrainReadBackDistinguishesAdmissionOnAndOff()
    {
        var fixture = OnePoolFixture(1);
        var registering = Registering(
            fixture.Plan,
            1,
            fixture.Now,
            fixture.Now.AddMinutes(10));

        var stillOpen = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [registering]),
            [
                new VmObservation(
                    registering.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false,
                    observedAtUtc: fixture.Now),
            ]);
        Assert.AreEqual(
            SeatState.Registering,
            stillOpen.Seats.Single().State);

        var drained = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [registering]),
            [
                new VmObservation(
                    registering.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: true,
                    observedAtUtc: fixture.Now),
            ]);
        Assert.AreEqual(
            SeatState.Probing,
            drained.Seats.Single().State);
    }

    [TestMethod]
    public void H3_InFlightSeatDoesNotCountAsReadyCoverage()
    {
        var fixture = OnePoolFixture(2);
        var creating = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1,
            fixture.Now);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.ProbeFailed);

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [failed]),
            [
                new VmObservation(
                    failed.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("ProbeFailed")),
            ],
            new ReconcileParameters(
                maxRetries: 0,
                requireFreshK1: false));

        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.ReplanBatch
            && action.RuleOrParameter.Contains(
                "leaves no shortage",
                StringComparison.Ordinal)));
    }

    [TestMethod]
    public void H4_NoEntitlementPreventsBatchReleaseAndPut()
    {
        var fixture = OnePoolFixture(1);
        var planPool = fixture.Plan.Pools[0].Pool;
        var noRight = PlannerTestData.Pool(
            planPool.Key.SubscriptionId,
            planPool.Key.Region,
            planPool.Key.Zone,
            100,
            hasEntitlement: false,
            assessedAtUtc: fixture.Now);
        var seat = Planned(fixture.Plan, 1);

        var result = Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        new ReconcileExamState(
                            fixture.Plan,
                            [seat]),
                        [],
                        k1Answers: [noRight]),
                ],
                GovernorSnapshot.Empty,
                fixture.Now,
                new ReconcileParameters(
                    requireFreshK1: true)));

        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind is ReconcileActionKind.ReleaseBatch
                or ReconcileActionKind.ClaimCreate
                or ReconcileActionKind.Create));
        Assert.AreNotEqual(
            SeatState.Planned,
            result.Seats.Single().State);
        Assert.IsTrue(result.Actions.Any(action =>
            action.Kind
                == ReconcileActionKind.NotifyHuman));
    }

    [TestMethod]
    public void H4_QuotaIsRecheckedImmediatelyBeforePut()
    {
        var fixture = OnePoolFixture(1);
        var planPool = fixture.Plan.Pools[0].Pool;
        var noQuota = PlannerTestData.Pool(
            planPool.Key.SubscriptionId,
            planPool.Key.Region,
            planPool.Key.Zone,
            0,
            assessedAtUtc: fixture.Now);
        var planned = Planned(fixture.Plan, 1);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        new ReconcileExamState(
                            fixture.Plan,
                            [creating],
                            releasedBatches:
                                [creating.BatchSequence!.Value]),
                        [],
                        k1Answers: [noQuota]),
                ],
                PrimeGovernor(
                    fixture.Plan.Pools[0].Pool.Key),
                fixture.Now,
                new ReconcileParameters(
                    requireFreshK1: true)));

        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.Create));
        Assert.AreEqual(1, result.Seats.Single().Attempt);
        Assert.AreEqual(
            FailureReason.QuotaExceeded,
            result.Seats.Single().FailureReason);
    }

    [TestMethod]
    public void H5_GH2_PoolBlockDoesNotShiftHealthySameRegionPool()
    {
        var fixture = SameRegionTwoPoolsFixture();
        var blocked = fixture.Plan.Pools[0].Pool.Key;
        var healthy = fixture.Plan.Pools[1].Pool.Key;
        var seats = fixture.Plan.Pools.Select((pool, index) =>
            Seat.Planned(
                fixture.Plan.ExamId,
                index + 1,
                SeatRole.Exam,
                pool.Pool.Key,
                batchSequence: pool.Batches[0].Sequence,
                equivalenceClass: pool.Pool.EquivalenceClass))
            .ToArray();

        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                seats,
                blockedPools: [blocked]),
            []);

        Assert.AreEqual(
            blocked.Region,
            result.Seats.Single(
                seat => seat.SeatNumber == 1).Pool.Region);
        Assert.AreEqual(
            healthy,
            result.Seats.Single(
                seat => seat.SeatNumber == 2).Pool);
        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.ShiftRegion));
    }

    [TestMethod]
    public void H5_RegionOutageCannotShiftOutsideAllowedRegions()
    {
        var fixture = OneRegionAllowedFixture();
        var blockedSeat = Planned(
            fixture.Plan,
            1);
        var result = Reconcile(
            fixture,
            new ReconcileExamState(
                fixture.Plan,
                [blockedSeat]),
            [],
            regionOutages:
            [
                new RegionOutageSignal(
                    "westeurope",
                    fixture.Now),
            ]);

        Assert.AreEqual(
            "westeurope",
            result.Seats.Single().Pool.Region);
        Assert.IsFalse(result.Actions.Any(action =>
            action.Kind == ReconcileActionKind.ShiftRegion));
    }

    private static ReconcileResult Reconcile(
        TestFixture fixture,
        ReconcileExamState state,
        IEnumerable<VmObservation> observations,
        ReconcileParameters? parameters = null,
        IEnumerable<RegionOutageSignal>? regionOutages = null) =>
        Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        state,
                        observations,
                        regionOutages: regionOutages),
                ],
                PrimeGovernor(fixture.Plan.Pools[0].Pool.Key),
                fixture.Now,
                parameters
                    ?? new ReconcileParameters(
                        requireFreshK1: false)));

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
        var plan = Planner.CreatePlan(
            exam,
            [pool],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0));
        return new(plan, now);
    }

    private static TestFixture TwoPoolFixture(long places)
    {
        var exam = PlannerTestData.Exam(places);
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
        var plan = Planner.CreatePlan(
            exam,
            pools,
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                l99Seconds: 0));
        return new(plan, now);
    }

    private static TestFixture SameRegionTwoPoolsFixture() =>
        TwoPoolFixture(2);

    private static TestFixture OneRegionAllowedFixture()
    {
        var exam = PlannerTestData.Exam(
            1,
            regions: ["westeurope"]);
        var now = exam.DeadlineUtc.AddMinutes(-30);
        var pools = new[]
        {
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                100,
                assessedAtUtc: now),
            PlannerTestData.Pool(
                "sub-a",
                "swedencentral",
                "1",
                100,
                assessedAtUtc: now),
        };
        var plan = Planner.CreatePlan(
            exam,
            pools,
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                minPools: 1,
                l99Seconds: 0));
        return new(plan, now);
    }

    private static PoolKey TestPool(
        string subscription,
        string region,
        string zone) =>
        PlannerTestData.Pool(
            subscription,
            region,
            zone,
            100).Key;

    private static Seat Planned(
        ExaminationPlan plan,
        int number)
    {
        var pool = plan.Pools[0].Pool;
        return Seat.Planned(
            plan.ExamId,
            number,
            SeatRole.Exam,
            pool.Key,
            batchSequence: plan.Batches[0].Sequence,
            equivalenceClass: pool.EquivalenceClass);
    }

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
            equivalenceClass:
                plan.Pools.First(
                    candidate => candidate.Pool.Key == pool)
                    .Pool.EquivalenceClass);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            now);
        return SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            now,
            now.AddMinutes(20));
    }

    private static Seat Ready(
        ExaminationPlan plan,
        PoolKey pool,
        int number,
        DateTimeOffset now) =>
        SeatStateMachine.Adopt(
            Creating(plan, pool, number, now),
            SeatState.Ready,
            now);

    private static Seat Registering(
        ExaminationPlan plan,
        int number,
        DateTimeOffset now,
        DateTimeOffset nextAction)
    {
        var provisioned = SeatStateMachine.Adopt(
            Creating(
                plan,
                plan.Pools[0].Pool.Key,
                number,
                now),
            SeatState.Provisioned,
            now);
        return SeatStateMachine.Transition(
            provisioned,
            SeatState.Registering,
            now,
            nextActionAtUtc: nextAction);
    }

    private static Seat Probing(
        ExaminationPlan plan,
        int number,
        DateTimeOffset now,
        DateTimeOffset nextActionAt)
    {
        return SeatStateMachine.Transition(
            Registering(
                plan,
                number,
                now,
                now.AddMinutes(10)),
            SeatState.Probing,
            now,
            nextActionAtUtc: nextActionAt);
    }

    private static Seat Failed(
        ExaminationPlan plan,
        DateTimeOffset now) =>
        SeatStateMachine.Transition(
            Creating(
                plan,
                plan.Pools[0].Pool.Key,
                1,
                now),
            SeatState.Failed,
            now,
            FailureReason.AllocationFailed);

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
                var tokens = kind switch
                {
                    GovernorCallKind.ArmRead => 200d,
                    GovernorCallKind.ArmWrite or
                        GovernorCallKind.ArmDelete => 160d,
                    GovernorCallKind.NetworkWriteOrDelete => 800d,
                    _ => 1_200d,
                };
                return new GovernorBucketState(
                    call.Bucket,
                    tokens,
                    DateTimeOffset.UnixEpoch);
            }));

    private sealed record TestFixture(
        ExaminationPlan Plan,
        DateTimeOffset Now);
}
