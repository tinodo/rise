using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class ReviewRound1RegressionTests
{
    [TestMethod]
    public void S2_G9_StateMachine_MatchesSection54Exactly()
    {
        var expected = new HashSet<(SeatState, SeatState)>
        {
            (SeatState.Planned, SeatState.Creating),
            (SeatState.Planned, SeatState.Cancelled),
            (SeatState.Creating, SeatState.Provisioned),
            (SeatState.Creating, SeatState.Failed),
            (SeatState.Provisioned, SeatState.Registering),
            (SeatState.Provisioned, SeatState.Failed),
            (SeatState.Registering, SeatState.Probing),
            (SeatState.Registering, SeatState.Failed),
            (SeatState.Probing, SeatState.Ready),
            (SeatState.Probing, SeatState.Failed),
            (SeatState.Ready, SeatState.Degraded),
            (SeatState.Ready, SeatState.Releasing),
            (SeatState.Degraded, SeatState.Ready),
            (SeatState.Degraded, SeatState.Failed),
            (SeatState.Failed, SeatState.Planned),
            (SeatState.Failed, SeatState.Abandoned),
            (SeatState.Abandoned, SeatState.Releasing),
            (SeatState.Releasing, SeatState.Released),
        };
        foreach (var from in Enum.GetValues<SeatState>())
        {
            foreach (var to in Enum.GetValues<SeatState>())
            {
                Assert.AreEqual(
                    expected.Contains((from, to)),
                    SeatStateMachine.CanTransition(from, to),
                    $"{from} -> {to}");
            }
        }
    }

    [TestMethod]
    public void S3_AttemptNumberNeverReusesAfterLateAdoption()
    {
        var pool = TestPool("sub-a", "westeurope", "1");
        var first = SeatStateMachine.BeginNextAttempt(
            Failed(Seat.Planned(
                "exam-attempt",
                1,
                SeatRole.Exam,
                pool)),
            pool,
            2,
            At(1));
        var adopted = SeatStateMachine.AdoptPreviousAttempt(
            first,
            first.PendingCleanup.Single(),
            SeatState.Provisioned,
            At(2));
        var next = SeatStateMachine.BeginNextAttempt(
            SeatStateMachine.Transition(
                adopted,
                SeatState.Failed,
                At(3),
                FailureReason.ProbeFailed),
            pool,
            3,
            At(4));

        Assert.AreEqual(3, next.Attempt);
    }

    [TestMethod]
    public void S7_PolicyCodeWinsOverRetryText()
    {
        var result = FailureClassifier.Classify(
            "RequestDisallowedByPolicy",
            403,
            "Please try again after the policy has been changed.");

        Assert.AreEqual(FailureReason.PolicyDenied, result.Reason);
        Assert.AreEqual(FailureKind.PermanentPool, result.Kind);
    }

    [TestMethod]
    public void S7_AuthorizationFailedIsKnown()
    {
        Assert.AreEqual(
            FailureKind.PermanentAuthorization,
            FailureClassifier.Classify("AuthorizationFailed").Kind);
    }

    [TestMethod]
    public void G6_AllocationFailedDoesNotUseLadderStepOne()
    {
        var fixture = LadderFixture();
        var decision = Ladder.Decide(new LadderInput(
            fixture.Seat,
            FailureClassifier.Classify("AllocationFailed"),
            fixture.Pools,
            ["E5"],
            maxRetries: 3,
            nowUtc: At(0),
            deadlineUtc: At(30)));

        Assert.AreNotEqual(1, decision.Step);
    }

    [TestMethod]
    public void G4_ProbeFailureDoesNotBlockPool()
    {
        Assert.IsFalse(
            FailureClassifier.Classify("ProbeFailed")
                .Kind == FailureKind.PermanentPool);
    }

    [TestMethod]
    public void S12_AzureRemainingCannotRefillLocalBucket()
    {
        var now = At(0);
        var call = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);
        var seeded = Governor.CorrectRemaining(
            GovernorSnapshot.Empty,
            call,
            now,
            152);
        var governor = new Governor(
            new VirtualClock(now),
            snapshot: seeded);
        governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite,
            40));
        governor.CorrectRemaining(call, 40);

        Assert.IsLessThanOrEqualTo(
            112,
            governor.Snapshot.Find(call.Bucket)!.AvailableTokens);
    }

    [TestMethod]
    public void S13_BackoffNeverExceedsCapAfterJitter()
    {
        var parameters = new BackoffParameters(
            1,
            10,
            0.99);

        Assert.IsLessThanOrEqualTo(
            TimeSpan.FromSeconds(10),
            Ladder.CalculateBackoff(
                4,
                parameters,
                0));
    }

    [TestMethod]
    public void S12_SecondRetryAfterDoesNotShortenBlock()
    {
        var call = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);
        var first = Governor.ApplyRetryAfter(
            GovernorSnapshot.Empty,
            call,
            At(0),
            TimeSpan.FromMinutes(2));
        var second = Governor.ApplyRetryAfter(
            first,
            call,
            At(0),
            TimeSpan.FromSeconds(2));

        Assert.AreEqual(
            At(2),
            second.Find(call.Bucket)!.RetryAfterUtc);
    }

    [TestMethod]
    public void S14_MissingNetworkWindowIsNotBatchedAway()
    {
        var clock = new VirtualClock(At(0));
        var call = new GovernorCall(
            "sub-a",
            " West Europe ",
            GovernorCallKind.NetworkWriteOrDelete,
            760);
        var snapshot = NewBucket(call, 800, clock.UtcNow);
        var governor = new Governor(clock, snapshot: snapshot);
        Assert.IsTrue(governor.TryAcquire(call).Granted);
        clock.Advance(TimeSpan.FromSeconds(299));
        snapshot = governor.Snapshot;
        var next = new Governor(
            clock,
            snapshot: snapshot);
        Assert.IsFalse(next.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.NetworkWriteOrDelete,
            100)).Granted);
    }

    [TestMethod]
    public void G2_TrancheOffsetIsRelativeToPreviousRelease()
    {
        var poolAnswer = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            100);
        var pool = poolAnswer.Key;
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(10),
            [poolAnswer],
            parameters: new PlannerParameters(
                batchSizeFraction: 0.5,
                l99Seconds: null));
        var seat = Seat.Planned(
            plan.ExamId,
            1,
            SeatRole.Exam,
            pool);
        var state = new ReconcileExamState(
            plan,
            [seat],
            releasedBatches: [plan.Batches[0].Sequence]);
        var due = state.Plan.Batches
            .First(batch => batch.Sequence != plan.Batches[0].Sequence)
            .ReleaseOffsetSeconds;

        var result = Reconciler.Decide(
            state,
            [],
            GovernorSnapshot.Empty,
            plan.Batches[0].ReleaseAtUtc
                ?? At(0).AddSeconds(due + 1));

        Assert.IsFalse(
            result.Exams.Single().ReleasedBatches.Contains(
                plan.Batches[1].Sequence));
    }

    private static GovernorSnapshot NewBucket(
        GovernorCall call,
        double tokens,
        DateTimeOffset now) =>
        new([
            new GovernorBucketState(
                call.Bucket,
                tokens,
                now),
        ]);

    private static PoolKey TestPool(
        string subscription,
        string region,
        string zone) =>
        PlannerTestData.Pool(
            subscription,
            region,
            zone,
            100).Key;

    private static Seat Failed(Seat planned) =>
        SeatStateMachine.Transition(
            SeatStateMachine.Transition(
                planned,
                SeatState.Creating,
                At(0)),
            SeatState.Failed,
            At(0),
            FailureReason.ZonalAllocationFailed);

    private static LadderFixtureData LadderFixture()
    {
        var pools = new[]
        {
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                100),
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "2",
                100),
        };
        return new(
            Failed(Seat.Planned(
                "exam-ladder",
                1,
                SeatRole.Exam,
                pools[0].Key)),
            pools);
    }

    private static DateTimeOffset At(int minute) =>
        new DateTimeOffset(
            2035,
            1,
            1,
            0,
            minute,
            0,
            TimeSpan.Zero);

    private sealed class VirtualClock : IClock
    {
        public VirtualClock(DateTimeOffset start)
        {
            UtcNow = start;
        }

        public DateTimeOffset UtcNow { get; private set; }

        public void Advance(TimeSpan duration)
        {
            UtcNow = UtcNow.Add(duration);
        }
    }

    private sealed record LadderFixtureData(
        Seat Seat,
        IReadOnlyList<PoolCapacityAnswer> Pools);
}
