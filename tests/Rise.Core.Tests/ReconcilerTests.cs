using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class ReconcilerTests
{
    [TestMethod]
    public void Decide_AllocationFailureReplacesInOtherZone()
    {
        var fixture = TwoPoolFixture();
        var seat = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var input = new ReconcileExamState(fixture.Plan, [seat]);
        var observation = new VmObservation(
            seat.Resources.VmName,
            "Failed",
            error: new FailureSignal("AllocationFailed"));

        var result = Reconciler.Decide(
            input,
            [observation],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));

        var replacement = result.Actions.Single(
            action => action.Kind == ReconcileActionKind.Replace);
        var updated = result.Seats.Single();
        Assert.AreEqual(2, replacement.LadderStep);
        Assert.AreEqual(2, updated.Attempt);
        Assert.AreNotEqual(seat.Pool.Zone, updated.Pool.Zone);
    }

    [TestMethod]
    public void Decide_LateSuccessIsAdoptedWithoutCreate()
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
                    "Succeeded",
                    "Running",
                    probeSucceeded: true,
                    observedAtUtc: fixture.Now),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));

        Assert.AreEqual(SeatState.Ready, result.Seats.Single().State);
        Assert.AreEqual(
            ReconcileActionKind.Adopt,
            result.Actions.Single(
                action => action.Kind == ReconcileActionKind.Adopt).Kind);
        Assert.IsFalse(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.Create));
    }

    [TestMethod]
    public void Decide_ReadySeatSurvivesAnotherFailure()
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var ready = Ready(
            fixture.Plan,
            pool,
            1);
        var failed = Creating(fixture.Plan, pool, 2);
        var version = ready.Version;

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [ready, failed]),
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
                    observedAtUtc: fixture.Now),
                new VmObservation(
                    failed.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("QuotaExceeded")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));

        var updatedReady = result.Seats.Single(
            seat => seat.SeatNumber == ready.SeatNumber);
        Assert.AreEqual(SeatState.Ready, updatedReady.State);
        Assert.AreEqual(version, updatedReady.Version);
        Assert.IsFalse(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.DeleteCleanup
                && action.SeatNumber == ready.SeatNumber));
    }

    [TestMethod]
    public void Decide_ReadySeatWithLostEvidenceBecomesDegraded()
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
                    sessionHostReady: false,
                    probeSucceeded: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(
                degradedWindowSeconds: 30));

        Assert.AreEqual(SeatState.Degraded, result.Seats.Single().State);
        Assert.AreEqual(
            FailureReason.HealthCheckFailed,
            result.Seats.Single().FailureReason);
        Assert.AreEqual(
            fixture.Now.AddSeconds(30),
            result.Seats.Single().NextActionAt);
    }

    [TestMethod]
    [DataRow(true, SeatState.Ready)]
    [DataRow(false, SeatState.Degraded)]
    public void Decide_KeepsAReadyHostWithOnlyNonFatalFailuresWhenTheyAreAccepted(
        bool accepted,
        SeatState expected)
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
                    sessionHostReady: false,
                    drainConfirmed: true,
                    drainModeEnabled: false,
                    observedAtUtc: fixture.Now,
                    sessionHostUsable: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(degradedWindowSeconds: 30)
            {
                HostSteps = new HostStepSettings("tenant-1", acceptNonFatalFailures: accepted),
            });

        Assert.AreEqual(expected, result.Seats.Single().State);
    }

    [TestMethod]
    public void Decide_DegradedSeatStaysDegradedWithoutTimedEvidence()
    {
        var fixture = OnePoolFixture();
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1);
        var degraded = SeatStateMachine.Transition(
            ready,
            SeatState.Degraded,
            fixture.Now,
            FailureReason.HealthCheckFailed,
            fixture.Now.AddMinutes(2));

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [degraded]),
            [
                new VmObservation(
                    degraded.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        Assert.AreEqual(SeatState.Degraded, result.Seats.Single().State);
    }

    [TestMethod]
    [DataRow(true, 10, SeatState.Ready)]
    [DataRow(true, 30, SeatState.Ready)]
    [DataRow(false, 10, SeatState.Degraded)]
    public void Decide_ReturnsADegradedHostToReadyWhenItsEvidenceReturns(
        bool recover,
        int seconds,
        SeatState expected)
    {
        var fixture = OnePoolFixture();
        var ready = Ready(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key,
            1);
        var parameters = new ReconcileParameters(degradedWindowSeconds: 30)
        {
            RecoverDegradedHosts = recover,
        };
        var lost = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [ready]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            parameters);
        var now = fixture.Now.AddSeconds(seconds);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, lost.Seats),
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
                    observedAtUtc: now),
            ],
            GovernorSnapshot.Empty,
            now,
            parameters);

        Assert.AreEqual(SeatState.Degraded, lost.Seats.Single().State);
        Assert.AreEqual(expected, result.Seats.Single().State);
        Assert.IsFalse(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.DeleteCleanup));
    }

    [TestMethod]
    [DataRow("Succeeded", 2, true, true)]
    [DataRow("Failed", 2, true, true)]
    [DataRow("Succeeded", 0, true, false)]
    [DataRow("Failed", 2, false, false)]
    [DataRow(null, 2, true, false)]
    public void Decide_KeepsADegradedHostWithUserSessions(
        string? provisioningState,
        int sessions,
        bool keepHostsWithSessions,
        bool kept)
    {
        var fixture = OnePoolFixture();
        var degraded = SeatStateMachine.Transition(
            Ready(fixture.Plan, fixture.Plan.Pools[0].Pool.Key, 1),
            SeatState.Degraded,
            fixture.Now,
            FailureReason.HealthCheckFailed,
            fixture.Now.AddSeconds(30));
        var now = fixture.Now.AddSeconds(60);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [degraded]),
            [
                new VmObservation(
                    degraded.Resources.VmName,
                    provisioningState,
                    sessionHostReady: false,
                    observedAtUtc: now,
                    sessions: sessions),
            ],
            GovernorSnapshot.Empty,
            now,
            new ReconcileParameters(degradedWindowSeconds: 30)
            {
                KeepHostsWithSessions = keepHostsWithSessions,
            });

        var seat = result.Seats.Single(item => item.SeatNumber == degraded.SeatNumber);
        Assert.AreEqual(kept, seat.State == SeatState.Degraded);
        Assert.AreEqual(
            kept,
            result.Actions.Any(action => action.Kind == ReconcileActionKind.NotifyHuman
                && action.HumanNotification?.Options.Any(
                    option => option.Code == "sign-out-users") == true));
        if (kept)
        {
            Assert.AreEqual(now.AddSeconds(30), seat.NextActionAt);
        }
    }

    [TestMethod]
    [DataRow(true, SeatState.Ready)]
    [DataRow(false, SeatState.Degraded)]
    public void Decide_KeepsAnAvailableHostReadyWhenAVmOperationFailed(
        bool keepAvailableHosts,
        SeatState expected)
    {
        var fixture = OnePoolFixture();
        var ready = Ready(fixture.Plan, fixture.Plan.Pools[0].Pool.Key, 1);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [ready]),
            [
                new VmObservation(
                    ready.Resources.VmName,
                    "Failed",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false,
                    observedAtUtc: fixture.Now),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(degradedWindowSeconds: 30)
            {
                KeepAvailableHosts = keepAvailableHosts,
            });

        Assert.AreEqual(expected, result.Seats.Single().State);
    }

    [TestMethod]
    [DataRow(2, true, SeatState.Degraded)]
    [DataRow(0, true, SeatState.Provisioned)]
    [DataRow(0, false, SeatState.Degraded)]
    public void Decide_ALateSuccessDoesNotDisplaceADegradedHostWithUserSessions(
        int sessions,
        bool readComplete,
        SeatState expected)
    {
        var fixture = TwoPoolFixture();
        var old = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key);
        var replaced = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [old]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0)).Seats.Single();
        var creating = replaced.State == SeatState.Creating
            ? replaced
            : SeatStateMachine.Transition(
                replaced,
                SeatState.Creating,
                fixture.Now,
                nextActionAtUtc: fixture.Now.AddHours(1));
        var submitted = SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            fixture.Now,
            fixture.Now.AddHours(1));
        var degraded = SeatStateMachine.Transition(
            SeatStateMachine.Adopt(submitted, SeatState.Ready, fixture.Now),
            SeatState.Degraded,
            fixture.Now,
            FailureReason.HealthCheckFailed,
            fixture.Now.AddMinutes(10));
        var now = fixture.Now.AddSeconds(1);

        var observations = new VmObservation[]
        {
            new(old.Resources.VmName, "Succeeded", "Running", observedAtUtc: now),
            new(
                degraded.Resources.VmName,
                "Succeeded",
                "Running",
                sessionHostReady: false,
                observedAtUtc: now,
                sessions: sessions),
        };
        var result = Reconciler.Decide(
            new ReconcileInput(
                [
                    new ReconcileExamInput(
                        new ReconcileExamState(fixture.Plan, [degraded]),
                        observations,
                        readComplete),
                ],
                GovernorSnapshot.Empty,
                now,
                new ReconcileParameters(maxRetries: 0)));

        Assert.AreEqual(expected, result.Seats.Single().State);
    }

    [TestMethod]
    public void Decide_429DefersAndDoesNotLoseRequest()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var now = fixture.Now;
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "SubscriptionRequestsThrottled",
                        429,
                        retryAfter: TimeSpan.FromSeconds(31))),
            ],
            GovernorSnapshot.Empty,
            now);

        var updated = result.Seats.Single();
        Assert.AreEqual(SeatState.Creating, updated.State);
        Assert.AreEqual(1, updated.Attempt);
        Assert.AreEqual(
            now.AddSeconds(31),
            updated.NextActionAt);
        Assert.AreEqual(
            ReconcileActionKind.DeferRetry,
            result.Actions.Single(
                action =>
                    action.Kind == ReconcileActionKind.DeferRetry).Kind);
    }

    [TestMethod]
    public void Decide_429RetriesSameDeterministicNameAfterBackoff()
    {
        var fixture = OnePoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var deferred = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "SubscriptionRequestsThrottled",
                        429,
                        retryAfter: TimeSpan.FromSeconds(10))),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);
        var waiting = deferred.Seats.Single();

        var retried = Reconciler.Decide(
            deferred.Exams.Single(),
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now.AddSeconds(10));
        var create = retried.Actions.Single(
            action => action.Kind == ReconcileActionKind.Create);

        Assert.AreEqual(1, retried.Seats.Single().Attempt);
        Assert.AreEqual(waiting.Resources, create.Resources);
        Assert.AreEqual(
            waiting.Resources.VmName,
            retried.Seats.Single().Resources.VmName);
        Assert.AreEqual(SeatState.Creating, retried.Seats.Single().State);
    }

    [TestMethod]
    public void Decide_429GivesUpSameNameAfterMaxRetries()
    {
        var fixture = TwoPoolFixture();
        var seat = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var deferred = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "SubscriptionRequestsThrottled",
                        429,
                        retryAfter: TimeSpan.FromSeconds(1))),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 1));
        var retried = Reconciler.Decide(
            deferred.Exams.Single(),
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now.AddSeconds(1),
            new ReconcileParameters(maxRetries: 1));
        var result = Reconciler.Decide(
            retried.Exams.Single(),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "SubscriptionRequestsThrottled",
                        429,
                        retryAfter: TimeSpan.FromSeconds(1))),
            ],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(2),
            new ReconcileParameters(maxRetries: 1));

        Assert.AreEqual(2, result.Seats.Single().Attempt);
        Assert.AreEqual(
            2,
            result.Actions.Single(
                action => action.Kind == ReconcileActionKind.Replace)
                .LadderStep);
    }

    [TestMethod]
    public void Decide_LateAdoptionCleansOtherOldAttemptWithoutDeletingReady()
    {
        var fixture = TwoPoolFixture();
        var old = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var replacementResult = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [old]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));
        var replacementSeat = replacementResult.Seats.Single();
        var secondCreating = SeatStateMachine.Transition(
            replacementSeat,
            SeatState.Creating,
            fixture.Now);
        var secondFailed = SeatStateMachine.Transition(
            secondCreating,
            SeatState.Failed,
            fixture.Now,
            FailureReason.ZonalAllocationFailed);
        var third = SeatStateMachine.BeginNextAttempt(
            secondFailed,
            fixture.Plan.Pools[0].Pool.Key,
            2,
            fixture.Now);
        var adoptedReady = SeatStateMachine.AdoptPreviousAttempt(
            third,
            third.PendingCleanup.Single(
                resources => resources.Attempt == 1),
            SeatState.Ready,
            fixture.Now);
        var remainingCleanup = adoptedReady.PendingCleanup.Single();

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [adoptedReady]),
            [
                new VmObservation(
                    adoptedReady.Resources.VmName,
                    "Succeeded",
                    "Running"),
            ],
            PrimeForCleanup(remainingCleanup.Pool!),
            fixture.Now.AddSeconds(1));

        Assert.AreEqual(SeatState.Ready, result.Seats.Single().State);
        Assert.AreEqual(
            old.Resources.VmName,
            result.Seats.Single().Resources.VmName);
        Assert.AreEqual(1, result.Seats.Single().PendingCleanup.Count);
        Assert.AreEqual(
            remainingCleanup.VmName,
            result.Actions.Single(
                action =>
                    action.Kind == ReconcileActionKind.DeleteCleanup)
                .Resources?.VmName);
    }

    [TestMethod]
    public void Decide_ReadyCurrentAttemptIsNotReplacedByLateOldSuccess()
    {
        var fixture = TwoPoolFixture();
        var old = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var replacementResult = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [old]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));
        var replacement = replacementResult.Seats.Single();
        var replacementCreating = SeatStateMachine.Transition(
            replacement,
            SeatState.Creating,
            fixture.Now);
        var readyCurrent = SeatStateMachine.Adopt(
            replacementCreating,
            SeatState.Ready,
            fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [readyCurrent]),
            [
                new VmObservation(
                    readyCurrent.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false,
                    observedAtUtc: fixture.Now),
                new VmObservation(
                    old.Resources.VmName,
                    "Succeeded",
                    "Running",
                    probeSucceeded: true,
                    observedAtUtc: fixture.Now),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        Assert.AreEqual(SeatState.Ready, result.Seats.Single().State);
        Assert.AreEqual(
            readyCurrent.Resources,
            result.Seats.Single().Resources);
        Assert.AreEqual(2, result.Seats.Single().Attempt);
    }

    [TestMethod]
    public void Decide_LateOldSuccessQueuesCurrentReplacementForCleanup()
    {
        var fixture = TwoPoolFixture();
        var old = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var replacementResult = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [old]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));
        var replacementCreating = SeatStateMachine.Transition(
            replacementResult.Seats.Single(),
            SeatState.Creating,
            fixture.Now);
        replacementCreating = SeatStateMachine.WithOperationPhase(
            replacementCreating,
            SeatOperationPhase.CreateSubmitted,
            fixture.Now,
            fixture.Now.AddMinutes(20));

        var result = Reconciler.Decide(
            new ReconcileExamState(
                fixture.Plan,
                [replacementCreating]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Succeeded",
                    "Running",
                    probeSucceeded: true,
                    observedAtUtc: fixture.Now),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));
        var adopted = result.Seats.Single();

        Assert.AreEqual(1, adopted.Attempt);
        Assert.AreEqual(old.Resources.VmName, adopted.Resources.VmName);
        Assert.AreEqual(1, adopted.PendingCleanup.Count);
        Assert.AreEqual(
            replacementCreating.Resources.VmName,
            adopted.PendingCleanup.Single().VmName);
    }

    [TestMethod]
    public void Decide_BufferPromotionCoversShortage()
    {
        var fixture = OnePoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var failed = Creating(fixture.Plan, pool, 1);
        var buffer = SeatStateMachine.Adopt(
            Creating(
                fixture.Plan,
                pool,
                2),
            SeatState.Ready,
            fixture.Now);
        buffer = new Seat(
            buffer.ExamId,
            buffer.SeatNumber,
            SeatRole.Buffer,
            buffer.State,
            buffer.Version,
            buffer.Attempt,
            buffer.Pool,
            buffer.Resources,
            buffer.NextActionAt,
            buffer.LadderStep,
            buffer.FailureReason,
            buffer.BatchSequence,
            buffer.StateEnteredAtUtc);
        var planWithShortage = Planner.CreatePlan(
            PlannerTestData.Exam(2),
            [fixture.Plan.Pools[0].Pool],
            parameters: new PlannerParameters(
                maxPoolShare: 1,
                l99Seconds: 0));
        var failedForPlan = SeatStateMachine.Transition(
            failed,
            SeatState.Failed,
            fixture.Now,
            FailureReason.OperatorAction);

        var result = Reconciler.Decide(
            new ReconcileExamState(
                planWithShortage,
                [failedForPlan, buffer]),
            [
                new VmObservation(
                    buffer.Resources.VmName,
                    "Succeeded",
                    "Running",
                    sessionHostReady: true,
                    probeSucceeded: true,
                    drainConfirmed: true,
                    identityReady: true,
                    drainModeEnabled: false,
                    observedAtUtc: fixture.Now),
                new VmObservation(
                    failedForPlan.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("RequestDisallowedByPolicy")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now);

        Assert.IsTrue(
            result.Actions.Any(
                action =>
                    action.Kind
                        == ReconcileActionKind.UseBuffer),
            string.Join(
                "; ",
                result.Actions.Select(action =>
                    $"{action.Kind}:{action.RuleOrParameter}")));
        var promoted = result.Seats.Single(
            seat => seat.SeatNumber == buffer.SeatNumber);
        Assert.AreEqual(SeatRole.Exam, promoted.Role);
        Assert.AreEqual(SeatState.Ready, promoted.State);
    }

    [TestMethod]
    public void Decide_EmptyGovernorDoesNotCallAzureAndNextTickCanContinue()
    {
        var fixture = OnePoolFixture();
        var seat = Planned(fixture.Plan);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxActionsPerTick: 4));

        Assert.IsFalse(first.Actions.Any(
            action => action.Kind == ReconcileActionKind.Create));
        Assert.AreEqual(SeatState.Creating, first.Seats.Single().State);
        Assert.AreEqual(
            SeatOperationPhase.BeforeCreate,
            first.Seats.Single().OperationPhase);

        var second = Reconciler.Decide(
            first.Exams.Single(),
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now.AddSeconds(10),
            new ReconcileParameters(maxActionsPerTick: 4));
        Assert.AreEqual(
            ReconcileActionKind.Create,
            second.Actions.Single().Kind);
        Assert.AreEqual(SeatState.Creating, second.Seats.Single().State);
        Assert.AreEqual(
            7,
            second.Actions.Single().GovernorCalls.Single(
                call => call.Kind == GovernorCallKind.ArmWrite).Count);
    }

    [TestMethod]
    public void Decide_PermanentPoolFailureBlocksNextBatch()
    {
        var exam = PlannerTestData.Exam(100);
        var now = exam.DeadlineUtc;
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            200,
            assessedAtUtc: now);
        var plan = Planner.CreatePlan(
            exam,
            [pool],
            parameters: new PlannerParameters(
                batchSizeFraction: 0.5,
                l99Seconds: 0));
        var firstBatch = plan.Batches[0];
        var secondBatch = plan.Batches
            .First(batch => batch.Sequence != firstBatch.Sequence);
        var failed = Creating(
            plan,
            pool.Key,
            1,
            firstBatch.Sequence);
        var planned = Seat.Planned(
            plan.ExamId,
            2,
            SeatRole.Exam,
            pool.Key,
            batchSequence: secondBatch.Sequence);
        var result = Reconciler.Decide(
            new ReconcileExamState(
                plan,
                [failed, planned],
                releasedBatches: [firstBatch.Sequence]),
            [
                new VmObservation(
                    failed.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("QuotaExceeded")),
            ],
            GovernorSnapshot.Empty,
            now);

        Assert.IsFalse(result.Exams.Single().ReleasedBatches.Contains(
            secondBatch.Sequence));
        Assert.IsFalse(result.Actions.Any(
            action => action.Kind == ReconcileActionKind.Create
                && action.SeatNumber == planned.SeatNumber));
    }

    [TestMethod]
    public void Decide_ReplacementCleanupUsesOldPoolAndIsGoverned()
    {
        var fixture = TwoPoolFixture();
        var oldPool = fixture.Plan.Pools[0].Pool.Key;
        var seat = Creating(fixture.Plan, oldPool);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [seat]),
            [
                new VmObservation(
                    seat.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));
        var replaced = first.Seats.Single();
        var cleanup = replaced.PendingCleanup.Single();

        var second = Reconciler.Decide(
            first.Exams.Single(),
            [],
            PrimeForCleanup(oldPool),
            fixture.Now.AddSeconds(1));
        var delete = second.Actions.Single(
            action => action.Kind == ReconcileActionKind.DeleteCleanup);
        Assert.AreEqual(oldPool, delete.Pool);
        Assert.AreEqual(cleanup.VmName, delete.Resources?.VmName);
    }

    [TestMethod]
    public void Decide_LateSuccessOfPreviousAttemptIsAdopted()
    {
        var fixture = TwoPoolFixture();
        var old = Creating(
            fixture.Plan,
            fixture.Plan.Pools[0].Pool.Key);
        var first = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [old]),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Failed",
                    error: new FailureSignal(
                        "ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(maxRetries: 0));
        var replacement = first.Seats.Single();

        var second = Reconciler.Decide(
            first.Exams.Single(),
            [
                new VmObservation(
                    old.Resources.VmName,
                    "Succeeded",
                    "Running",
                    probeSucceeded: true,
                    observedAtUtc: fixture.Now.AddSeconds(1)),
            ],
            GovernorSnapshot.Empty,
            fixture.Now.AddSeconds(1),
            new ReconcileParameters(
                avdEnabled: false,
                maxRetries: 0));
        var adopted = second.Seats.Single();

        Assert.AreEqual(SeatState.Ready, adopted.State);
        Assert.AreEqual(1, adopted.Attempt);
        Assert.AreEqual(old.Pool, adopted.Pool);
        Assert.AreEqual(old.Resources.VmName, adopted.Resources.VmName);
        Assert.AreEqual(0, adopted.PendingCleanup.Count);
        Assert.AreEqual(
            ReconcileActionKind.Adopt,
            second.Actions.Single(
                action =>
                    action.Kind == ReconcileActionKind.Adopt).Kind);
        Assert.IsFalse(second.Actions.Any(
            action => action.Kind is ReconcileActionKind.DeleteCleanup
                or ReconcileActionKind.Create));
    }

    [TestMethod]
    public void Decide_SameInputAndShuffledObservationsAreIdentical()
    {
        var fixture = OnePoolFixture();
        var seat1 = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key, 1);
        var seat2 = Creating(fixture.Plan, fixture.Plan.Pools[0].Pool.Key, 2);
        var observations = new[]
        {
            new VmObservation(
                seat1.Resources.VmName,
                "Succeeded",
                "Running",
                probeSucceeded: true,
                observedAtUtc: fixture.Now),
            new VmObservation(
                seat2.Resources.VmName,
                "Succeeded",
                "Running",
                probeSucceeded: true,
                observedAtUtc: fixture.Now),
        };
        var state = new ReconcileExamState(
            fixture.Plan,
            [seat1, seat2]);
        var parameters = new ReconcileParameters(avdEnabled: false);

        var first = Reconciler.Decide(
            new ReconcileInput(
                [new ReconcileExamInput(state, observations)],
                GovernorSnapshot.Empty,
                fixture.Now,
                parameters));
        var second = Reconciler.Decide(
            new ReconcileInput(
                [new ReconcileExamInput(state, observations.Reverse())],
                GovernorSnapshot.Empty,
                fixture.Now,
                parameters));

        Assert.AreEqual(
            JsonSerializer.Serialize(first.Actions),
            JsonSerializer.Serialize(second.Actions));
        Assert.AreEqual(
            JsonSerializer.Serialize(first.Seats),
            JsonSerializer.Serialize(second.Seats));
        Assert.AreEqual(
            JsonSerializer.Serialize(first.Events),
            JsonSerializer.Serialize(second.Events));
    }

    [TestMethod]
    public void Decide_ActionBudgetOrdersByDeadlineAndSeat()
    {
        var late = OnePoolFixture(1);
        var early = OnePoolFixture(2);
        var lateSeat = Planned(late.Plan);
        var earlySeat = Planned(early.Plan);
        var input = new ReconcileInput(
            [
                new ReconcileExamInput(
                    new ReconcileExamState(late.Plan, [lateSeat])),
                new ReconcileExamInput(
                    new ReconcileExamState(early.Plan, [earlySeat])),
            ],
            Prime(early.Plan.Pools[0].Pool.Key),
            early.Now,
            new ReconcileParameters(maxActionsPerTick: 1));

        var result = Reconciler.Decide(input);
        Assert.AreEqual(1, result.Actions.Count);
        Assert.AreEqual(
            2,
            result.UpdatedExamCount(out _));
        Assert.AreEqual(
            early.Plan.ExamId,
            result.Actions[0].ExamId);
    }

    [TestMethod]
    public void Decide_MaxActionsIsHardLimit()
    {
        var fixture = OnePoolFixture();
        var seats = Enumerable.Range(1, 10)
            .Select(number => Planned(fixture.Plan, number))
            .ToArray();
        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, seats),
            [],
            Prime(fixture.Plan.Pools[0].Pool.Key),
            fixture.Now,
            new ReconcileParameters(maxActionsPerTick: 3));

        Assert.IsLessThanOrEqualTo(3, result.Actions.Count);
    }

    [TestMethod]
    [DataRow(4, true)]
    [DataRow(3, false)]
    public void Decide_GuestFailuresOfOneReasonStopTheWaveAboveTheThreshold(
        int failures,
        bool stopped)
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var reserve = Reserve(fixture.Plan, pool, 20);
        var seats = Enumerable.Range(1, failures)
            .Select(number => GuestFailed(fixture.Plan, pool, number, fixture.Now))
            .Append(reserve)
            .ToArray();

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, seats),
            [],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));

        Assert.AreEqual(stopped, result.Actions.Any(IsWaveStopNotice));
        Assert.AreEqual(
            stopped ? 0 : 1,
            result.Actions.Count(action => action.Kind == ReconcileActionKind.UseBuffer));
        Assert.AreEqual(
            stopped ? SeatRole.Buffer : SeatRole.Exam,
            result.Seats.Single(seat => seat.SeatNumber == 20).Role);
        if (stopped)
        {
            Assert.IsTrue(result.Seats
                .Where(seat => seat.SeatNumber <= failures)
                .All(seat => seat.State == SeatState.Abandoned && seat.Attempt == 1));
        }
    }

    [TestMethod]
    [DataRow(true)]
    [DataRow(false)]
    public void Decide_AStoppedPoolGetsNoNewHostAndIsNotARelocationTarget(bool enabled)
    {
        var fixture = TwoPoolFixture();
        var stoppedPool = fixture.Plan.Pools[0].Pool.Key;
        var otherPool = fixture.Plan.Pools[1].Pool.Key;
        var planned = Seat.Planned(
            fixture.Plan.ExamId,
            5,
            SeatRole.Exam,
            stoppedPool,
            batchSequence: fixture.Plan.Batches
                .First(batch => batch.Pool == stoppedPool)
                .Sequence);
        var zonal = Creating(fixture.Plan, otherPool, 6);
        var seats = Enumerable.Range(1, 4)
            .Select(number => GuestFailed(fixture.Plan, stoppedPool, number, fixture.Now))
            .Append(planned)
            .Append(zonal)
            .ToArray();

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, seats),
            [
                new VmObservation(
                    zonal.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("ZonalAllocationFailed")),
            ],
            Prime(stoppedPool),
            fixture.Now,
            new ReconcileParameters(
                avdEnabled: false,
                maxRetries: 0,
                operatorApprovedBeyondRolloutLimit: true)
            {
                WaveStop = new WaveStopSettings(enabled: enabled),
            });

        Assert.AreEqual(
            enabled ? SeatState.Planned : SeatState.Creating,
            result.Seats.Single(seat => seat.SeatNumber == 5).State);
        Assert.AreEqual(
            !enabled,
            result.Seats.Single(seat => seat.SeatNumber == 6).Pool == stoppedPool);
    }

    [TestMethod]
    public void Decide_AnExamWideStopGivesNoNewAttemptToAnyFailure()
    {
        var fixture = TwoPoolFixture();
        var first = fixture.Plan.Pools[0].Pool.Key;
        var second = fixture.Plan.Pools[1].Pool.Key;
        var zonal = Creating(fixture.Plan, second, 6);
        var seats = Enumerable.Range(1, 4)
            .Select(number => GuestFailed(
                fixture.Plan,
                number <= 2 ? first : second,
                number,
                fixture.Now))
            .Append(zonal)
            .ToArray();

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, seats),
            [
                new VmObservation(
                    zonal.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("ZonalAllocationFailed")),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false, maxRetries: 0));

        var held = result.Seats.Single(seat => seat.SeatNumber == 6);
        Assert.AreEqual(SeatState.Abandoned, held.State);
        Assert.AreEqual(1, held.Attempt);
        Assert.IsFalse(result.Actions.Any(
            action => action.Kind is ReconcileActionKind.Replace
                or ReconcileActionKind.ReplanBatch
                && action.SeatNumber is not null));
    }

    [TestMethod]
    public void Decide_KeepsTheGuestReasonWhenTheVmAlsoReportsFailed()
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var failed = GuestFailed(fixture.Plan, pool, 1, fixture.Now);

        var result = Reconciler.Decide(
            new ReconcileExamState(fixture.Plan, [failed]),
            [
                new VmObservation(
                    failed.Resources.VmName,
                    "Failed",
                    error: new FailureSignal("QuotaExceeded"),
                    observedAtUtc: fixture.Now),
            ],
            GovernorSnapshot.Empty,
            fixture.Now,
            new ReconcileParameters(avdEnabled: false));

        var replaced = result.Seats.Single();
        Assert.AreEqual(pool, replaced.Pool);
        Assert.AreEqual(
            LifecycleFailureClass.Host,
            replaced.AttemptHistory.Single().Classification!.LifecycleClass);
    }

    [TestMethod]
    public void Find_StillCountsHostsThatAreAlreadyReleased()
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var released = Enumerable.Range(1, 4)
            .Select(number => GuestFailed(fixture.Plan, pool, number, fixture.Now))
            .Select(seat => SeatStateMachine.Transition(
                seat,
                SeatState.Abandoned,
                fixture.Now,
                seat.FailureReason))
            .Select(seat => SeatStateMachine.Transition(
                seat,
                SeatState.Releasing,
                fixture.Now.AddMinutes(5)))
            .ToArray();

        var finding = WaveStop.Find(fixture.Plan, released, [], new WaveStopSettings()).Single();

        Assert.IsTrue(released.All(seat => seat.CurrentFailure is null));
        Assert.AreEqual(4, finding.HostCount);
        Assert.AreEqual(pool, finding.Pool);
    }

    [TestMethod]
    public void Find_UsesTheWindowTheScopeAndTheResetTime()
    {
        var fixture = TwoPoolFixture();
        var first = fixture.Plan.Pools[0].Pool.Key;
        var second = fixture.Plan.Pools[1].Pool.Key;
        Seat[] Failures(int lastMinute) =>
        [
            GuestFailed(fixture.Plan, first, 1, fixture.Now),
            GuestFailed(fixture.Plan, first, 2, fixture.Now),
            GuestFailed(fixture.Plan, second, 3, fixture.Now),
            GuestFailed(fixture.Plan, second, 4, fixture.Now.AddMinutes(lastMinute)),
        ];
        IReadOnlyList<WaveStopFinding> Find(Seat[] seats, WaveStopSettings? settings = null) =>
            WaveStop.Find(fixture.Plan, seats, [], settings ?? new WaveStopSettings());

        Assert.IsNull(Find(Failures(30)).Single().Pool);
        Assert.IsEmpty(Find(Failures(31)));
        Assert.IsEmpty(Find(Failures(30), new(ignoreFailuresBeforeUtc: fixture.Now.AddMinutes(1))));
        Assert.IsEmpty(Find(Failures(30), new(enabled: false)));
    }

    [TestMethod]
    [DataRow(25, false)]
    [DataRow(26, true)]
    public void Find_ScalesTheThresholdWithTheReleasedHosts(int failures, bool stopped)
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var batch = fixture.Plan.Batches.First(item => item.Pool == pool).Sequence;
        var seats = Enumerable.Range(1, 100)
            .Select(number => number <= failures
                ? GuestFailed(fixture.Plan, pool, number, fixture.Now)
                : Seat.Planned(
                    fixture.Plan.ExamId,
                    number,
                    SeatRole.Exam,
                    pool,
                    batchSequence: batch))
            .ToArray();

        var findings = WaveStop.Find(
            fixture.Plan,
            seats,
            [new ReconcileBatchRelease(batch, fixture.Now.AddMinutes(-10))],
            new WaveStopSettings());

        Assert.AreEqual(stopped, findings.Count == 1);
    }

    [TestMethod]
    [DataRow(10, 10, null)]
    [DataRow(11, 1, "first")]
    [DataRow(31, 1, "first")]
    [DataRow(11, 11, "exam")]
    public void Find_StopsOnlyTheBrokenPoolUntilASecondOneFailsTheSameWay(
        int inFirst,
        int inSecond,
        string? scope)
    {
        var fixture = TwoPoolFixture();
        var first = fixture.Plan.Pools[0].Pool.Key;
        var second = fixture.Plan.Pools[1].Pool.Key;
        var seats = Hosts(first, 1, inFirst).Concat(Hosts(second, 41, inSecond)).ToArray();
        var releases = new[] { first, second }
            .Select(pool => fixture.Plan.Batches.First(item => item.Pool == pool).Sequence)
            .Select(batch => new ReconcileBatchRelease(batch, fixture.Now.AddMinutes(-10)))
            .ToArray();

        var findings = WaveStop.Find(fixture.Plan, seats, releases, new WaveStopSettings());

        Assert.AreEqual(
            scope,
            findings.Count == 0 ? null : findings.Single().Pool is null ? "exam" : "first");
        Assert.IsTrue(findings.All(finding => finding.Pool is null || finding.Pool == first));

        // 40 released hosts per pool, of which the first `failed` ones failed.
        IEnumerable<Seat> Hosts(PoolKey pool, int firstNumber, int failed) =>
            Enumerable.Range(0, 40).Select(index => index < failed
                ? GuestFailed(fixture.Plan, pool, firstNumber + index, fixture.Now)
                : Seat.Planned(
                    fixture.Plan.ExamId,
                    firstNumber + index,
                    SeatRole.Exam,
                    pool,
                    batchSequence: fixture.Plan.Batches.First(item => item.Pool == pool).Sequence));
    }

    [TestMethod]
    public void Find_CountsTheSameCodeOfTwoStepsSeparately()
    {
        var fixture = TwoPoolFixture();
        var pool = fixture.Plan.Pools[0].Pool.Key;
        var seats = Enumerable.Range(1, 6)
            .Select(number => GuestFailed(
                fixture.Plan,
                pool,
                number,
                fixture.Now,
                number <= 3 ? HostStep.FirstStart : HostStep.Restart,
                "step-timeout"))
            .ToArray();

        Assert.IsEmpty(WaveStop.Find(fixture.Plan, seats, [], new WaveStopSettings()));
    }

    private static bool IsWaveStopNotice(ReconcileAction action) =>
        action.SeatNumber is null
        && action.HumanNotification is { } notification
        && notification.ReasonCode.Contains("wave stop", StringComparison.Ordinal);

    private static Seat GuestFailed(
        ExaminationPlan plan,
        PoolKey pool,
        int seatNumber,
        DateTimeOffset failedAtUtc,
        HostStep step = HostStep.Register,
        string code = "register-failed")
    {
        var failure = FailureClassifier.ClassifyHostStep(step, code);
        return SeatStateMachine.Transition(
            Creating(plan, pool, seatNumber),
            SeatState.Failed,
            failedAtUtc,
            failure.Reason,
            failureClassification: failure);
    }

    private static Seat Reserve(
        ExaminationPlan plan,
        PoolKey pool,
        int seatNumber)
    {
        var deadline = plan.Specification.DeadlineUtc;
        var planned = Seat.Planned(
            plan.ExamId,
            seatNumber,
            SeatRole.Buffer,
            pool,
            batchSequence: plan.Batches.First(item => item.Pool == pool).Sequence);
        var creating = SeatStateMachine.WithOperationPhase(
            SeatStateMachine.Transition(
                planned,
                SeatState.Creating,
                deadline.AddMinutes(-60),
                nextActionAtUtc: deadline),
            SeatOperationPhase.CreateSubmitted,
            deadline.AddMinutes(-60),
            deadline);
        return SeatStateMachine.Adopt(creating, SeatState.Ready, deadline.AddMinutes(-40));
    }

    private static OnePoolFixtureData OnePoolFixture(int variant = 0)
    {
        var exam = PlannerTestData.Exam(1);
        if (variant > 0)
        {
            exam = ExamWithDeadline(
                $"exam-{variant}",
                variant == 1
                    ? exam.DeadlineUtc.AddMinutes(10)
                    : exam.DeadlineUtc);
        }
        var now = exam.DeadlineUtc.AddMinutes(-30);
        var pool = PlannerTestData.Pool(
            $"sub-{variant}",
            "westeurope",
            "1",
            100,
            assessedAtUtc: now);

        var plan = Planner.CreatePlan(
            exam,
            [pool],
            parameters: new PlannerParameters(l99Seconds: 0));
        return new(
            plan,
            now);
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
        var plan = Planner.CreatePlan(
            exam,
            pools,
            parameters: new PlannerParameters(
                maxPoolShare: 0.5,
                l99Seconds: 0));
        return new(
            plan,
            now);
    }

    private static ExamSpecification ExamWithDeadline(
        string id,
        DateTimeOffset deadline)
    {
        var source = PlannerTestData.Exam(1);
        return new ExamSpecification(
            id,
            source.RequiredPlaces,
            source.PlacesPerHost,
            deadline,
            source.DurationSeconds,
            source.PreBufferSeconds,
            source.PostBufferSeconds,
            source.TimeZone,
            source.AllowedRegions,
            source.ResidencyRequirement,
            source.Image,
            source.EquivalenceClasses,
            source.Workload,
            source.StudentGroupId,
            source.SeatGroups,
            source.Buffer);
    }

    private static Seat Planned(
        ExaminationPlan plan,
        int seatNumber = 1)
    {
        return Seat.Planned(
            plan.ExamId,
            seatNumber,
            SeatRole.Exam,
            plan.Pools[0].Pool.Key,
            batchSequence: plan.Batches[0].Sequence);
    }

    private static Seat Creating(
        ExaminationPlan plan,
        PoolKey pool,
        int seatNumber = 1,
        int? batch = null)
    {
        var planned = Seat.Planned(
            plan.ExamId,
            seatNumber,
            SeatRole.Exam,
            pool,
            batchSequence: batch ?? plan.Batches
                .First(item => item.Pool == pool)
                .Sequence);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            plan.Specification.DeadlineUtc.AddMinutes(-1),
            nextActionAtUtc:
                plan.Specification.DeadlineUtc.AddHours(1));
        return SeatStateMachine.WithOperationPhase(
            creating,
            SeatOperationPhase.CreateSubmitted,
            plan.Specification.DeadlineUtc.AddMinutes(-1),
            plan.Specification.DeadlineUtc.AddHours(1));
    }

    private static Seat Ready(
        ExaminationPlan plan,
        PoolKey pool,
        int seatNumber)
    {
        return SeatStateMachine.Adopt(
            Creating(plan, pool, seatNumber),
            SeatState.Ready,
            plan.Specification.DeadlineUtc);
    }

    private static GovernorSnapshot Prime(PoolKey pool)
    {
        return SeedBuckets(
            pool,
            [
                (GovernorCallKind.ArmRead, 200),
                (GovernorCallKind.ArmWrite, 160),
                (GovernorCallKind.ArmDelete, 160),
                (GovernorCallKind.NetworkWriteOrDelete, 800),
                (GovernorCallKind.ComputePutVm, 1_200),
                (GovernorCallKind.ComputeUpdateVm, 1_200),
            ]);
    }

    private static GovernorSnapshot PrimeForCleanup(PoolKey pool)
    {
        return SeedBuckets(
            pool,
            [
                (GovernorCallKind.ArmRead, 200),
                (GovernorCallKind.ArmWrite, 160),
                (GovernorCallKind.ArmDelete, 160),
                (GovernorCallKind.NetworkWriteOrDelete, 800),
                (GovernorCallKind.ComputePutVm, 1_200),
                (GovernorCallKind.ComputeUpdateVm, 1_200),
                (GovernorCallKind.ComputeDeleteVm, 1_200),
            ]);
    }

    private static GovernorSnapshot SeedBuckets(
        PoolKey pool,
        IEnumerable<(GovernorCallKind Kind, double Tokens)> values)
    {
        var buckets = values.Select(value =>
        {
            var call = new GovernorCall(
                pool.SubscriptionId,
                pool.Region,
                value.Kind);
            return new GovernorBucketState(
                call.Bucket,
                value.Tokens,
                DateTimeOffset.UnixEpoch);
        });
        return new GovernorSnapshot(buckets);
    }

    private sealed record OnePoolFixtureData(
        ExaminationPlan Plan,
        DateTimeOffset Now);

    private sealed record TwoPoolFixtureData(
        ExaminationPlan Plan,
        DateTimeOffset Now);
}

internal static class ReconcileResultTestExtensions
{
    public static int UpdatedExamCount(
        this ReconcileResult result,
        out IReadOnlyList<ReconcileExamState> exams)
    {
        exams = result.Exams;
        return exams.Count;
    }
}
