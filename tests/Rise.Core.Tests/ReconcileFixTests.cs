using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class ReconcileFixTests
{
    [TestMethod]
    public void CleanupIntent_RemainsUntilVmAndIdentityAreConfirmed()
    {
        var fixture = TwoPoolFixture();
        var old = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var failure = FailureClassifier.Classify(
            "ZonalAllocationFailed");
        var failed = SeatStateMachine.Transition(
            old,
            SeatState.Failed,
            fixture.Now,
            failure.Reason,
            failureClassification: failure);
        var replacement = SeatStateMachine.BeginNextAttempt(
            failed,
            fixture.Plan.Pools[1].Pool.Key,
            2,
            fixture.Now);
        var cleanup = replacement.PendingCleanup.Single();

        var submitted = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [replacement]),
            [],
            PrimeCleanup(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now);
        Assert.AreEqual(
            ReconcileActionKind.DeleteCleanup,
            submitted.Actions.Single(
                action => action.Kind
                    == ReconcileActionKind.DeleteCleanup).Kind);
        Assert.AreEqual(
            1,
            submitted.Seats.Single().PendingCleanup.Count);

        var vmConfirmed = Reconciler.Decide(
            submitted.Exams.Single(),
            [
                new VmObservation(
                    cleanup.VmName,
                    deletionConfirmed: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(1));
        Assert.AreEqual(
            CleanupPhase.IdentityDeletePending,
            vmConfirmed.Seats.Single().CleanupIntents.Single().Phase);

        var identitySubmitted = Reconciler.Decide(
            vmConfirmed.Exams.Single(),
            [],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(2));
        Assert.AreEqual(
            ReconcileActionKind.DeleteIdentityCleanup,
            identitySubmitted.Actions.Single().Kind);
        Assert.AreEqual(
            CleanupPhase.IdentityDeleteSubmitted,
            identitySubmitted.Seats.Single().CleanupIntents.Single().Phase);

        var complete = Reconciler.Decide(
            identitySubmitted.Exams.Single(),
            [
                new VmObservation(
                    cleanup.VmName,
                    identityDeletionConfirmed: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(3));
        Assert.AreEqual(
            0,
            complete.Seats.Single().PendingCleanup.Count);
    }

    [TestMethod]
    public void MissingObservation_DoesNotConfirmCleanup()
    {
        var fixture = TwoPoolFixture();
        var replacement = ReplacementWithCleanup(fixture);
        var submitted = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [replacement]),
            [],
            PrimeCleanup(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now);

        var next = Reconciler.Decide(
            submitted.Exams.Single(),
            [],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(1),
            new ReconcileParameters(cleanupRetrySeconds: 60));

        Assert.AreEqual(
            1,
            next.Seats.Single().PendingCleanup.Count);
        Assert.IsFalse(next.Actions.Any(
            action => action.Kind
                is ReconcileActionKind.Transition
                && action.RuleOrParameter.Contains(
                    "identity deletion explicitly",
                    StringComparison.Ordinal)));
    }

    [TestMethod]
    public void CreateClaim_ReplaysAcrossBeforePutAndAfterPutCrash()
    {
        var fixture = OnePoolFixture();
        var seat = Planned(fixture.Plan);
        var claimed = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now);
        var claimedSeat = claimed.Seats.Single();
        Assert.AreEqual(SeatState.Creating, claimedSeat.State);
        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            claimedSeat.OperationPhase);
        Assert.IsFalse(claimed.Actions.Any(
            action => action.Kind == ReconcileActionKind.Create));

        var submitted = Reconciler.Decide(
            claimed.Exams.Single(),
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now.AddSeconds(1));
        Assert.AreEqual(
            1,
            submitted.Seats.Single().Attempt);
        Assert.AreEqual(
            claimedSeat.Resources,
            submitted.Seats.Single().Resources);
        Assert.AreEqual(
            SeatOperationPhase.CreateSubmitted,
            submitted.Seats.Single().OperationPhase);
        Assert.AreEqual(
            ReconcileActionKind.Create,
            submitted.Actions.Single(
                action =>
                    action.Kind == ReconcileActionKind.Create).Kind);

        var adopted = Reconciler.Decide(
            submitted.Exams.Single(),
            [
                new VmObservation(
                    claimedSeat.Resources.VmName,
                    "Succeeded",
                    "Running",
                    probeSucceeded: true,
                    observedAtUtc: fixture.Now.AddSeconds(2)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(2),
            new ReconcileParameters(avdEnabled: false));
        Assert.AreEqual(SeatState.Ready, adopted.Seats.Single().State);
        Assert.AreEqual(
            claimedSeat.Resources.VmName,
            adopted.Seats.Single().Resources.VmName);
    }

    [TestMethod]
    public void CreateTimeout_RetriesSameNameAndDoesNotDelete()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var timedOut = new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            seat.State,
            seat.Version,
            seat.Attempt,
            seat.Pool,
            seat.Resources,
            fixture.Now.AddSeconds(-1),
            seat.LadderStep,
            seat.FailureReason,
            seat.BatchSequence,
            seat.StateEnteredAtUtc,
            cleanupIntents: seat.CleanupIntents,
            attemptHistory: seat.AttemptHistory,
            highestAttemptIssued: seat.HighestAttemptIssued,
            operationPhase: SeatOperationPhase.CreateSubmitted,
            equivalenceClass: seat.EquivalenceClass);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [timedOut]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(
                maxRetries: 2,
                backoff: new BackoffParameters(
                    2,
                    30,
                    0)));

        var updated = result.Seats.Single();
        Assert.AreEqual(1, updated.Attempt);
        Assert.AreEqual(
            timedOut.Resources.VmName,
            updated.Resources.VmName);
        Assert.AreEqual(
            SeatOperationPhase.RetryScheduled,
            updated.OperationPhase);
        Assert.IsFalse(result.Actions.Any(
            action =>
                action.Kind == ReconcileActionKind.DeleteCleanup));
    }

    [TestMethod]
    public void ExhaustedTimeout_QueuesUncertainOldAttemptWithoutDelete()
    {
        var fixture = TwoPoolFixture();
        var seat = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var exhausted = new Seat(
            seat.ExamId,
            seat.SeatNumber,
            seat.Role,
            seat.State,
            seat.Version,
            seat.Attempt,
            seat.Pool,
            seat.Resources,
            fixture.Now.AddSeconds(-1),
            seat.LadderStep,
            seat.FailureReason,
            seat.BatchSequence,
            seat.StateEnteredAtUtc,
            cleanupIntents: seat.CleanupIntents,
            attemptHistory: seat.AttemptHistory,
            highestAttemptIssued: seat.HighestAttemptIssued,
            operationPhase: SeatOperationPhase.CreateSubmitted,
            retriesExecuted: 1,
            equivalenceClass:
                fixture.Plan.Pools[0].Pool.EquivalenceClass);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [exhausted]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 1));
        var updated = result.Seats.Single();

        Assert.AreEqual(2, updated.Attempt);
        Assert.AreEqual(
            CleanupPhase.UncertainOutcome,
            updated.CleanupIntents.Single().Phase);
        Assert.IsFalse(result.Actions.Any(
            action =>
                action.Kind == ReconcileActionKind.DeleteCleanup));
    }

    [TestMethod]
    public void Http429_BlocksMatchingGovernorBucketUntilRetryAfter()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var retryAfter = TimeSpan.FromSeconds(17);
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "SubscriptionRequestsThrottled",
                        429,
                        retryAfter: retryAfter,
                        callKind: GovernorCallKind.ArmWrite)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);
        var write = new GovernorCall(
            seat.Pool.SubscriptionId,
            seat.Pool.Region,
            GovernorCallKind.ArmWrite);

        Assert.AreEqual(
            fixture.Now.Add(retryAfter),
            result.GovernorState.Find(write.Bucket)?.RetryAfterUtc);
        Assert.AreEqual(
            1,
            result.Seats.Single().Attempt);
    }

    [TestMethod]
    public void RepeatedRetryObservation_DoesNotConsumeRetryCount()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "InternalServerError",
                        500)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(
                backoff: new BackoffParameters(
                    30,
                    30,
                    0)));
        var second = Reconciler.Decide(
            first.Exams.Single(),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "InternalServerError",
                        500)),
            ],
            first.GovernorState,
            fixture.Now.AddSeconds(1),
            new ReconcileParameters(
                backoff: new BackoffParameters(
                    30,
                    30,
                    0)));

        Assert.AreEqual(0, second.Seats.Single().RetriesExecuted);
        Assert.AreEqual(
            first.Seats.Single().NextActionAt,
            second.Seats.Single().NextActionAt);
        Assert.AreEqual(
            0,
            second.Actions.Count);
    }

    [TestMethod]
    public void CreateAction_ContainsMissingArmDeleteAndDrainReads()
    {
        var fixture = OnePoolFixture();
        var claimed = SeatStateMachine.Transition(
            Planned(fixture.Plan),
            SeatState.Creating,
            fixture.Now);
        var state = new ReconcileExamState(
            fixture.Plan,
            [claimed],
            batchReleases:
            [
                new ReconcileBatchRelease(
                    claimed.BatchSequence!.Value,
                    fixture.Now,
                    fixture.Plan.Pools[0].Pool.AssessedAtUtc),
            ]);

        var result = Reconciler.Decide(
            state,
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now);
        var create = result.Actions.Single(
            action => action.Kind == ReconcileActionKind.Create);

        Assert.AreEqual(
            2,
            create.GovernorCalls.Single(
                call => call.Kind == GovernorCallKind.ArmRead).Count);
        Assert.AreEqual(
            7,
            create.GovernorCalls.Single(
                call => call.Kind == GovernorCallKind.ArmWrite).Count);
        Assert.AreEqual(
            1,
            create.GovernorCalls.Single(
                call => call.Kind == GovernorCallKind.ArmDelete).Count);
    }

    [TestMethod]
    public void Ready_TerminalOrMissingObservationBecomesDegraded()
    {
        var fixture = OnePoolFixture();
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1);
        var terminal = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [ready]),
            [
                new VmObservation(
                    ready.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("InternalServerError", 500)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);
        Assert.AreEqual(
            SeatState.Degraded,
            terminal.Seats.Single().State);

        var missing = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [ready]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now);
        Assert.AreEqual(
            SeatState.Degraded,
            missing.Seats.Single().State);
    }

    [TestMethod]
    public void Probing_RequiresConfirmedDrainForReady()
    {
        var fixture = OnePoolFixture();
        var creating = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var provisioned = SeatStateMachine.Adopt(
            creating,
            SeatState.Provisioned,
            fixture.Now);
        var registering = SeatStateMachine.Transition(
            provisioned,
            SeatState.Registering,
            fixture.Now);
        var probing = SeatStateMachine.Transition(
            registering,
            SeatState.Probing,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [probing]),
            [
                new VmObservation(
                    probing.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: false,
                    identityReady: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        Assert.AreEqual(SeatState.Probing, result.Seats.Single().State);
    }

    [TestMethod]
    public void Probing_RequiresIdentityAndGroupEvidenceForReady()
    {
        var fixture = OnePoolFixture();
        var creating = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var provisioned = SeatStateMachine.Adopt(
            creating,
            SeatState.Provisioned,
            fixture.Now);
        var registering = SeatStateMachine.Transition(
            provisioned,
            SeatState.Registering,
            fixture.Now);
        var probing = SeatStateMachine.Transition(
            registering,
            SeatState.Probing,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [probing]),
            [
                new VmObservation(
                    probing.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: false),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        Assert.AreEqual(SeatState.Probing, result.Seats.Single().State);
    }

    [TestMethod]
    public void Ready_StaleEvidenceBecomesDegraded()
    {
        var fixture = OnePoolFixture();
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1);
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [ready]),
            [
                new VmObservation(
                    ready.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false,
                    observedAtUtc:
                        fixture.Now.AddMinutes(-2)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(
                readinessEvidenceMaxAgeSeconds: 60));

        Assert.AreEqual(
            SeatState.Degraded,
            result.Seats.Single().State);
    }

    [TestMethod]
    public void TickBudgetAndActionLimitBothApply()
    {
        var fixture = OnePoolFixture();
        var claimed = SeatStateMachine.Transition(
            Planned(fixture.Plan),
            SeatState.Creating,
            fixture.Now);
        var state = new ReconcileExamState(
            fixture.Plan,
            [claimed],
            batchReleases:
            [
                new ReconcileBatchRelease(
                    claimed.BatchSequence!.Value,
                    fixture.Now,
                    fixture.Plan.Pools[0].Pool.AssessedAtUtc),
            ]);
        var result = Reconciler.Decide(
            state,
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now,
            new ReconcileParameters(
                tickBudgetSeconds: 1,
                actionTiming: new ActionTimingParameters(
                    createSeconds: 2)));

        Assert.AreEqual(0, result.Actions.Count);
        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            result.Seats.Single().OperationPhase);

        var zeroActions = Reconciler.Decide(
            state,
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now,
            new ReconcileParameters(maxActionsPerTick: 0));
        Assert.AreEqual(0, zeroActions.Actions.Count);
        Assert.AreEqual(
            claimed,
            zeroActions.Seats.Single());
    }

    [TestMethod]
    [DataRow(1, 0.5, 0, true)]
    [DataRow(1, 0.5, 1, false)]
    [DataRow(1, 1.0, 1, false)]
    [DataRow(0, 0.5, int.MaxValue, true)]
    public void ProvingTranche_HoldsTheNextOneUntilEnoughHostsAreReady(
        int provingTranches,
        double provingReadyFraction,
        int shortOfReady,
        bool released)
    {
        var fixture = TrancheFixture();
        var firstSequence = fixture.Plan.Batches.Single(batch => batch.Tranche == 1).Sequence;
        var nextBatch = fixture.Plan.Batches.Single(batch => batch.Tranche == 2);
        var planned = ReconcileExamState.FromPlan(fixture.Plan).Seats;
        var proving = planned.Count(seat => seat.BatchSequence == firstSequence);
        var ready = Math.Max(0, (int)Math.Ceiling(proving * provingReadyFraction) - shortOfReady);
        var position = 0;
        var seats = planned.Select(seat => seat.BatchSequence == firstSequence
            ? SeatStateMachine.Adopt(
                seat,
                position++ < ready ? SeatState.Ready : SeatState.Provisioned,
                fixture.Now)
            : seat).ToList();
        var observations = seats
            .Where(seat => seat.State is SeatState.Ready or SeatState.Provisioned)
            .Select(seat => seat.State == SeatState.Ready
                ? ReadyObservation(seat.Resources.VmName, fixture.Now)
                : new VmObservation(seat.Resources.VmName, "Succeeded", "Running", observedAtUtc: fixture.Now))
            .ToArray();

        var due = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                seats,
                batchReleases:
                [
                    new ReconcileBatchRelease(firstSequence, fixture.Now, fixture.Plan.Pools[0].Pool.AssessedAtUtc),
                ]),
            observations,
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(nextBatch.ReleaseOffsetSeconds),
            new ReconcileParameters
            {
                HostSteps = new HostStepSettings(
                    "tenant-1",
                    provingTranches: provingTranches,
                    provingReadyFraction: provingReadyFraction),
            });

        Assert.AreEqual(released, due.Exams.Single().ReleasedBatches.Contains(nextBatch.Sequence));
    }

    [TestMethod]
    public void RelativeTranche_IsReleasedOnlyAfterPreviousEvaluationAndDelay()
    {
        var fixture = TrancheFixture();
        var seats = ReconcileExamState.FromPlan(
            fixture.Plan).Seats.ToList();
        var firstSequences = fixture.Plan.Batches
            .Where(batch => batch.Tranche == 1)
            .Select(batch => batch.Sequence)
            .ToHashSet();
        seats = seats.Select(seat =>
            seat.BatchSequence is int sequence
            && firstSequences.Contains(sequence)
                ? SeatStateMachine.Adopt(
                    seat,
                    SeatState.Ready,
                    fixture.Now)
                : seat).ToList();
        var firstSequence = firstSequences.Single();
        var nextBatch = fixture.Plan.Batches.Single(
            batch => batch.Tranche == 2);
        var state = new ReconcileExamState(
            fixture.Plan,
            seats,
            batchReleases:
            [
                new ReconcileBatchRelease(
                    firstSequence,
                    fixture.Now,
                    fixture.Plan.Pools[0].Pool.AssessedAtUtc),
            ]);
        var observations = seats
            .Where(seat => seat.State == SeatState.Ready)
            .Select(seat => ReadyObservation(
                seat.Resources.VmName,
                fixture.Now))
            .ToArray();

        var tooSoon = Reconciler.Decide(
            state,
            observations,
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(
                nextBatch.ReleaseOffsetSeconds - 1));
        Assert.IsFalse(tooSoon.Exams.Single().ReleasedBatches.Contains(
            nextBatch.Sequence));

        var due = Reconciler.Decide(
            state,
            observations,
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(
                nextBatch.ReleaseOffsetSeconds));
        Assert.IsTrue(due.Exams.Single().ReleasedBatches.Contains(
            nextBatch.Sequence));
    }

    [TestMethod]
    public void ProbeFailure_ReplansSeatWithoutBlockingPool()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [seat],
                releasedBatches:
                    [fixture.Plan.Batches[0].Sequence]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("ProbeFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));

        var replacement = result.Seats.Single();
        Assert.AreEqual(
            SeatState.Planned,
            replacement.State);
        Assert.AreEqual(2, replacement.Attempt);
        Assert.IsFalse(result.Exams.Single().BlockedPools.Contains(
            seat.Pool));
        Assert.IsTrue(result.Actions.Any(
            action => action.Kind
                == ReconcileActionKind.ReplanBatch));
    }

    [TestMethod]
    public void UnknownFailure_IsNotRecordedAsOperatorAction()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "FutureControlPlaneCode")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters { ReplaceUnknownFailures = false });

        var updated = result.Seats.Single();
        Assert.AreEqual(
            FailureReason.UnknownFailure,
            updated.FailureReason);
        Assert.AreEqual(
            FailureKind.Unknown,
            updated.CurrentFailure?.Kind);
        Assert.AreNotEqual(
            FailureReason.OperatorAction,
            updated.FailureReason);
        Assert.AreEqual(1, updated.Attempt);
        Assert.IsTrue(result.Actions.Any(
            action =>
                action.Kind == ReconcileActionKind.NotifyHuman));
    }

    [TestMethod]
    public void UnknownFailure_IsReplacedByDefaultAndAPersonIsStillTold()
    {
        var fixture = TwoPoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "FutureControlPlaneCode")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        var updated = result.Seats.Single();
        Assert.AreEqual(2, updated.Attempt);
        Assert.AreNotEqual(SeatState.Abandoned, updated.State);
        Assert.IsTrue(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.NotifyHuman
                && action.HumanNotification?.Options.Any(option => option.Code == "check-cause") == true));
    }

    [TestMethod]
    public void StaleK1_RequestsRefreshAndDoesNotReleaseTranche()
    {
        var exam = PlannerTestData.Exam(10);
        var stalePool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            100,
            assessedAtUtc:
                exam.DeadlineUtc.AddDays(-2));
        var plan = Planner.CreatePlan(
            exam,
            [stalePool],
            parameters: new PlannerParameters(l99Seconds: 0));
        var state = ReconcileExamState.FromPlan(plan);

        var result = Reconciler.Decide(
            state,
            [],
            GovernorSnapshot.Empty,
            exam.DeadlineUtc.AddMinutes(-30));

        Assert.IsTrue(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.RefreshK1));
        Assert.AreEqual(
            0,
            result.Exams.Single().ReleasedBatches.Count);
    }

    [TestMethod]
    public void RegionOutage_ShiftsUnstartedWorkAndPreservesReadySeat()
    {
        var fixture = TwoRegionFixture();
        var seats = ReconcileExamState.FromPlan(
            fixture.Plan).Seats.ToList();
        var source = seats.First(seat =>
            seat.Pool.Region == "westeurope");
        var ready = SeatStateMachine.Adopt(
            source,
            SeatState.Ready,
            fixture.Now);
        Replace(seats, ready);
        var planned = seats.First(seat =>
            seat.Pool.Region == "westeurope"
            && seat.State == SeatState.Planned);

        var result = Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        new ReconcileExamState(
                            fixture.Plan,
                            seats),
                        [
                            ReadyObservation(
                                ready.Resources.VmName,
                                fixture.Now),
                        ],
                        regionOutages:
                        [
                            new RegionOutageSignal(
                                " West Europe ",
                                fixture.Now),
                        ]),
                ],
                GovernorSnapshot.Empty,
                fixture.Now));
        var readyAfter = result.Seats.Single(
            seat => seat.SeatNumber == ready.SeatNumber);
        var plannedAfter = result.Seats.Single(
            seat => seat.SeatNumber == planned.SeatNumber);

        Assert.AreEqual(SeatState.Ready, readyAfter.State);
        Assert.AreEqual("westeurope", readyAfter.Pool.Region);
        Assert.AreEqual("swedencentral", plannedAfter.Pool.Region);
        Assert.IsTrue(result.Actions.Any(
            action =>
                action.Kind == ReconcileActionKind.ShiftRegion));
    }

    [TestMethod]
    public void FreshK6Decision_CanUnblockPoolForLaterTranche()
    {
        var fixture = TrancheFixture();
        var blocked = fixture.Plan.Pools[0].Pool.Key;
        var seats = ReconcileExamState.FromPlan(
            fixture.Plan).Seats.ToList();
        var first = fixture.Plan.Batches.First(
            batch => batch.Tranche == 1);
        var state = new ReconcileExamState(
            fixture.Plan,
            seats,
            blockedPools: [blocked],
            batchReleases:
            [
                new ReconcileBatchRelease(
                    first.Sequence,
                    fixture.Now,
                    fixture.Plan.Pools[0].Pool.AssessedAtUtc),
            ]);
        var next = fixture.Plan.Batches.First(
            batch => batch.Tranche == 2);
        var result = Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        state,
                        seats.Where(seat =>
                            seat.BatchSequence == first.Sequence)
                            .Select(seat =>
                            {
                                var ready = SeatStateMachine.Adopt(
                                    seat,
                                    SeatState.Ready,
                                    fixture.Now);
                                return ReadyObservation(
                                    ready.Resources.VmName,
                                    fixture.Now);
                            })
                            .ToArray(),
                        poolDecisions:
                        [
                            new ReconcilePoolDecision(
                                blocked,
                                false,
                                fixture.Now,
                                "Fresh K1/K6 permits this pool"),
                        ]),
                ],
                GovernorSnapshot.Empty,
                fixture.Now.AddSeconds(
                    next.ReleaseOffsetSeconds)));

        Assert.IsFalse(result.Exams.Single().BlockedPools.Contains(
            blocked));
    }

    [TestMethod]
    public void RiskAlert_IncludesOptionsCostProbabilityAndTime()
    {
        var fixture = OnePoolFixture();
        var input = new ReconcileExamInput(
            new ReconcileExamState(fixture.Plan),
            risk: new ReconcileRiskSignal(
                0.81,
                0.95,
                25.50m,
                [
                    new HumanRecoveryOption(
                        "extra-subscription",
                        "Use another subscription",
                        25.50m),
                ]));
        var result = Reconciler.Decide(
            new ReconcileInput(
                [input],
                GovernorSnapshot.Empty,
                fixture.Now));
        var alert = result.Actions.Single(
            action => action.Kind
                == ReconcileActionKind.NotifyHuman);

        Assert.AreEqual(
            0.81,
            alert.HumanNotification?.CurrentSuccessProbability);
        Assert.AreEqual(
            0.95,
            alert.HumanNotification?.ThresholdProbability);
        Assert.AreEqual(
            25.50m,
            alert.HumanNotification?.EstimatedAdditionalCostUsd);
        Assert.AreEqual(
            1,
            alert.HumanNotification?.Options.Count);
        Assert.IsGreaterThan(
            TimeSpan.Zero,
            alert.HumanNotification!.RemainingTime);
    }

    [TestMethod]
    public void RolloutBoundary_AsksOperatorBeforeExtraAttempt()
    {
        var fixture = OnePoolFixture(places: 1);
        var seats = new List<Seat>();
        for (var number = 1; number <= 2; number++)
        {
            var failedAttemptOne = SeatStateMachine.Transition(
                Seat.Planned(
                    fixture.Plan.ExamId,
                    number,
                    SeatRole.Exam,
                    fixture.Plan.Pools[0].Pool.Key,
                    batchSequence:
                        fixture.Plan.Batches[0].Sequence),
                SeatState.Creating,
                fixture.Now);
            var failed = SeatStateMachine.Transition(
                failedAttemptOne,
                SeatState.Failed,
                fixture.Now,
                FailureReason.ProbeFailed,
                failureClassification:
                    FailureClassifier.Classify("ProbeFailed"));
            var replacement = SeatStateMachine.BeginNextAttempt(
                failed,
                fixture.Plan.Pools[0].Pool.Key,
                7,
                fixture.Now);
            var oldResources = replacement.PendingCleanup.Single();
            replacement = SeatStateMachine.ConfirmVmDeleted(
                replacement,
                oldResources,
                fixture.Now);
            replacement = SeatStateMachine.ConfirmIdentityDeleted(
                replacement,
                oldResources,
                fixture.Now);
            seats.Add(replacement);
        }

        var target = seats[0];
        target = SeatStateMachine.Transition(
            target,
            SeatState.Creating,
            fixture.Now);
        var targetFailed = SeatStateMachine.Transition(
            target,
            SeatState.Failed,
            fixture.Now,
            FailureReason.ProbeFailed,
            failureClassification:
                FailureClassifier.Classify("ProbeFailed"));
        seats[0] = targetFailed;
        var state = new ReconcileExamState(
            fixture.Plan,
            seats,
            releasedBatches:
                [fixture.Plan.Batches[0].Sequence]);

        var result = Reconciler.Decide(
            state,
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(
                rolloutAttemptFactor: 1,
                operatorApprovedBeyondRolloutLimit: false));

        Assert.IsTrue(result.Actions.Any(
            action => action.Kind
                == ReconcileActionKind.RequestOperatorDecision));
        Assert.AreEqual(
            SeatState.Failed,
            result.Seats.Single(
                seat => seat.SeatNumber == target.SeatNumber).State);
    }

    [TestMethod]
    public void Replay_IsByteStableAcrossIntermediateSavedState()
    {
        var fixture = OnePoolFixture();
        var original = Planned(fixture.Plan);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [original]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now);
        var replay = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                first.Seats,
                first.Exams.Single().BlockedPools,
                batchReleases:
                    first.Exams.Single().BatchReleases),
            [],
            first.GovernorState,
            fixture.Now.AddSeconds(1));
        var repeated = Reconciler.Decide(
            first.Exams.Single(),
            [],
            first.GovernorState,
            fixture.Now.AddSeconds(1));

        Assert.AreEqual(
            JsonSerializer.Serialize(replay.Actions),
            JsonSerializer.Serialize(repeated.Actions));
        Assert.AreEqual(
            JsonSerializer.Serialize(replay.Seats),
            JsonSerializer.Serialize(repeated.Seats));
    }

    [TestMethod]
    public void Decide_GuestFailedAttemptIsReplacedInItsPoolAndNeverAdopted()
    {
        var fixture = TwoPoolFixture();
        var creating = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var classification = FailureClassifier.ClassifyHostStep(
            HostStep.Register,
            "register-failed");
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            classification.Reason,
            failureClassification: classification);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [failed]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));
        var replaced = first.Seats.Single();

        var later = fixture.Now.AddSeconds(1);
        var second = Reconciler.Decide(
            first.Exams.Single(),
            [ReadyObservation(creating.Resources.VmName, later)],
            PrimeCleanup(creating.Pool),
            later,
            new ReconcileParameters(avdEnabled: false));

        Assert.AreEqual(2, replaced.Attempt);
        Assert.AreEqual(creating.Pool, replaced.Pool);
        Assert.IsFalse(second.Actions.Any(
            action => action.Kind == ReconcileActionKind.Adopt));
        Assert.AreEqual(2, second.Seats.Single().Attempt);
    }

    [TestMethod]
    public void Decide_DiscardedUnhealthyHostIsNeverAdoptedAgain()
    {
        var fixture = TwoPoolFixture();
        var creating = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.HealthCheckFailed);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [failed]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));

        var later = fixture.Now.AddSeconds(1);
        var second = Reconciler.Decide(
            first.Exams.Single(),
            [ReadyObservation(creating.Resources.VmName, later)],
            PrimeCleanup(creating.Pool),
            later,
            new ReconcileParameters(avdEnabled: false));

        Assert.AreEqual(2, first.Seats.Single().Attempt);
        Assert.IsFalse(second.Actions.Any(
            action => action.Kind == ReconcileActionKind.Adopt));
        Assert.AreEqual(2, second.Seats.Single().Attempt);
    }

    private static OnePoolFixtureData OnePoolFixture(
        long places = 1)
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
            parameters: new PlannerParameters(l99Seconds: 0));
        return new(plan, now);
    }

    private static TwoPoolFixtureData TwoPoolFixture()
    {
        var exam = PlannerTestData.Exam(10);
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
                "westeurope",
                "2",
                100,
                assessedAtUtc: now),
        };
        return new(
            Planner.CreatePlan(
                exam,
                pools,
                parameters: new PlannerParameters(
                    maxPoolShare: 0.5,
                    l99Seconds: 0)),
            now);
    }

    private static TwoPoolFixtureData TwoRegionFixture()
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
                "swedencentral",
                "1",
                1_000,
                assessedAtUtc: now),
        };
        return new(
            Planner.CreatePlan(
                exam,
                pools,
                parameters: new PlannerParameters(
                    maxPoolShare: 0.5,
                    l99Seconds: 0)),
            now);
    }

    private static TrancheFixtureData TrancheFixture()
    {
        var exam = PlannerTestData.Exam(100);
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
                batchSizeFraction: 0.5,
                l99Seconds: null));
        return new(plan, now);
    }

    private static Seat Planned(ExaminationPlan plan)
    {
        var batch = plan.Batches[0];
        return Seat.Planned(
            plan.ExamId,
            1,
            SeatRole.Exam,
            batch.Pool,
            batchSequence: batch.Sequence,
            equivalenceClass:
                plan.Pools[0].Pool.EquivalenceClass);
    }

    private static Seat Creating(
        ExaminationPlan plan,
        PoolKey pool)
    {
        var planned = Seat.Planned(
            plan.ExamId,
            1,
            SeatRole.Exam,
            pool,
            batchSequence: plan.Batches.First(
                batch => batch.Pool == pool).Sequence,
            equivalenceClass:
                plan.Pools.First(
                    item => item.Pool.Key == pool)
                    .Pool.EquivalenceClass);
        var before = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            plan.Specification.DeadlineUtc.AddMinutes(-1));
        return SeatStateMachine.WithOperationPhase(
            before,
            SeatOperationPhase.CreateSubmitted,
            plan.Specification.DeadlineUtc.AddMinutes(-1),
            plan.Specification.DeadlineUtc.AddMinutes(20));
    }

    private static Seat Ready(
        ExaminationPlan plan,
        PoolKey pool,
        int seatNumber)
    {
        return SeatStateMachine.Adopt(
            CreatingWithNumber(plan, pool, seatNumber),
            SeatState.Ready,
            plan.Specification.DeadlineUtc);
    }

    private static Seat CreatingWithNumber(
        ExaminationPlan plan,
        PoolKey pool,
        int number)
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
                    item => item.Pool.Key == pool)
                    .Pool.EquivalenceClass);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            plan.Specification.DeadlineUtc.AddMinutes(-1));
        return SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            plan.Specification.DeadlineUtc.AddMinutes(-1),
            plan.Specification.DeadlineUtc.AddMinutes(20));
    }

    private static Seat ReplacementWithCleanup(
        TwoPoolFixtureData fixture)
    {
        var failedClassification = FailureClassifier.Classify(
            "ZonalAllocationFailed");
        var failed = SeatStateMachine.Transition(
            Creating(
                fixture.Plan,
                fixture.Plan.Pools[0].Pool.Key),
            SeatState.Failed,
            fixture.Now,
            failedClassification.Reason,
            failureClassification: failedClassification);
        return SeatStateMachine.BeginNextAttempt(
            failed,
            fixture.Plan.Pools[1].Pool.Key,
            2,
            fixture.Now);
    }

    private static VmObservation ReadyObservation(
        string name,
        DateTimeOffset nowUtc) =>
        new(
            name,
            "Succeeded",
            "Running",
            sessionHostReady: true,
            probeSucceeded: true,
            drainConfirmed: true,
            identityReady: true,
            drainModeEnabled: false,
            observedAtUtc: nowUtc);

    private static GovernorSnapshot Prime(PoolKey pool) =>
        Seed(
            pool,
            [
                (GovernorCallKind.ArmRead, 200),
                (GovernorCallKind.ArmWrite, 160),
                (GovernorCallKind.ArmDelete, 160),
                (GovernorCallKind.NetworkWriteOrDelete, 800),
                (GovernorCallKind.ComputePutVm, 1_200),
                (GovernorCallKind.ComputeUpdateVm, 1_200),
            ]);

    private static GovernorSnapshot PrimeCleanup(PoolKey pool) =>
        Seed(
            pool,
            [
                (GovernorCallKind.ArmDelete, 160),
                (GovernorCallKind.NetworkWriteOrDelete, 800),
                (GovernorCallKind.ComputeDeleteVm, 1_200),
            ]);

    private static GovernorSnapshot Seed(
        PoolKey pool,
        IEnumerable<(GovernorCallKind Kind, double Tokens)> values) =>
        new(
            values.Select(value =>
            {
                var call = new GovernorCall(
                    pool.SubscriptionId,
                    pool.Region,
                    value.Kind);
                return new GovernorBucketState(
                    call.Bucket,
                    value.Tokens,
                    DateTimeOffset.UnixEpoch);
            }));

    private static void Replace(
        List<Seat> seats,
        Seat replacement)
    {
        seats[seats.FindIndex(
            seat => seat.SeatNumber == replacement.SeatNumber)] =
            replacement;
    }

    private sealed record OnePoolFixtureData(
        ExaminationPlan Plan,
        DateTimeOffset Now);

    private sealed record TwoPoolFixtureData(
        ExaminationPlan Plan,
        DateTimeOffset Now);

    private sealed record TrancheFixtureData(
        ExaminationPlan Plan,
        DateTimeOffset Now);
}
