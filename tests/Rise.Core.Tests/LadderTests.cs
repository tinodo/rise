using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class LadderTests
{
    [TestMethod]
    public void Decide_AllocationFailureAfterRetryLimitUsesOtherZone()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.Classify("AllocationFailed"),
            maxRetries: 0));

        Assert.AreEqual(2, decision.Step);
        Assert.AreEqual(LadderAction.UseOtherZone, decision.Action);
        Assert.AreEqual("2", decision.TargetPool?.Zone);
    }

    [TestMethod]
    public void Decide_QuotaExceededSkipsSamePoolRetry()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.Classify("QuotaExceeded")));

        Assert.AreEqual(3, decision.Step);
        Assert.AreEqual(LadderAction.UseOtherVmSize, decision.Action);
        Assert.IsFalse(
            decision.RuleOrParameter.Contains(
                "step 1",
                StringComparison.Ordinal));
    }

    [TestMethod]
    public void Decide_429UsesSamePoolAndRetryAfter()
    {
        var fixture = Fixture();
        var failure = FailureClassifier.Classify(
            "SubscriptionRequestsThrottled",
            429,
            retryAfter: TimeSpan.FromSeconds(17));
        var decision = Ladder.Decide(Input(
            fixture,
            failure,
            jitterFraction: 0));

        Assert.AreEqual(1, decision.Step);
        Assert.AreEqual(fixture.Now.AddSeconds(17), decision.NextActionAt);
        Assert.AreEqual(fixture.Seat.Pool, decision.TargetPool);
    }

    [TestMethod]
    public void Decide_MaxRetriesAreExhaustedBeforePoolChange()
    {
        var fixture = Fixture();
        var history = new SeatAttemptRecord(
            1,
            fixture.Seat.Pool,
            FailureReason.AllocationFailed,
            FailureKind.Transient);
        var decision = Ladder.Decide(new LadderInput(
            fixture.Seat,
            FailureClassifier.Classify("AllocationFailed"),
            fixture.Plan.PoolDispositions
                .Where(disposition => disposition.Eligible)
                .Select(disposition => disposition.Pool),
            fixture.Plan.Specification.EquivalenceClasses,
            [history],
            maxRetries: 1,
            backoff: new BackoffParameters(
                jitterFraction: 0),
            nowUtc: fixture.Now,
            deadlineUtc: fixture.Plan.Specification.DeadlineUtc,
            shortagePlaces: 1));

        Assert.AreEqual(2, decision.Step);
        Assert.AreEqual(LadderAction.UseOtherZone, decision.Action);
    }

    [TestMethod]
    public void Decide_UnknownFailsClosedToHuman()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.Classify("FutureFailure")));

        Assert.AreEqual(8, decision.Step);
        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
    }

    [TestMethod]
    public void Decide_UnknownGetsANewAttemptWhenReplacingIsOn()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.Classify("FutureFailure"),
            replaceUnknownFailures: true));

        Assert.IsTrue(decision.CreatesNewAttempt);
        Assert.AreNotEqual(LadderAction.NotifyHuman, decision.Action);
    }

    [TestMethod]
    public void Decide_ReadyBufferCoversShortage()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10);
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(1),
            [pool],
            parameters: new PlannerParameters(l99Seconds: 0));
        var seat = FailedSeat(pool.Key);
        var decision = Ladder.Decide(new LadderInput(
            seat,
            FailureClassifier.Classify("RequestDisallowedByPolicy"),
            [pool],
            ["E5"],
            nowUtc: At(0),
            deadlineUtc: At(30),
            shortagePlaces: 1,
            readyBufferSeats: 1));

        Assert.AreEqual(6, decision.Step);
        Assert.AreEqual(LadderAction.UseBuffer, decision.Action);
    }

    [TestMethod]
    public void Decide_IsIndependentOfPoolInputOrder()
    {
        var fixture = Fixture();
        var pools = fixture.Plan.Pools
            .Select(pool => pool.Pool)
            .Reverse()
            .Concat(fixture.Plan.PoolDispositions
                .Where(disposition => disposition.Eligible)
                .Select(disposition => disposition.Pool))
            .GroupBy(pool => pool.Key.StableId, StringComparer.Ordinal)
            .Select(group => group.First())
            .ToArray();
        var classification = FailureClassifier.Classify("QuotaExceeded");
        var first = Ladder.Decide(Input(
            fixture,
            classification,
            pools: pools));
        var second = Ladder.Decide(Input(
            fixture,
            classification,
            pools: pools.Reverse().ToArray()));

        Assert.AreEqual(first, second);
    }

    [TestMethod]
    public void CalculateBackoff_IsDeterministicAndCapped()
    {
        var parameters = new BackoffParameters(
            baseSeconds: 4,
            maximumSeconds: 12,
            jitterFraction: 0);

        var first = Ladder.CalculateBackoff(
            20,
            parameters,
            123);
        var second = Ladder.CalculateBackoff(
            20,
            parameters,
            123);
        Assert.AreEqual(TimeSpan.FromSeconds(12), first);
        Assert.AreEqual(first, second);
    }

    [TestMethod]
    public void Decide_GuestHostFailureTakesTheReserveBeforeAnyOtherPool()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.ClassifyHostStep(HostStep.Register, "register-failed"),
            readyBufferSeats: 1,
            hostReplacementTime: TimeSpan.FromMinutes(30)));

        Assert.AreEqual(6, decision.Step);
        Assert.AreEqual(LadderAction.UseBuffer, decision.Action);
    }

    [TestMethod]
    public void Decide_GuestHostFailureWithoutReserveStaysInTheSamePool()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.ClassifyHostStep(HostStep.Register, "register-failed"),
            hostReplacementTime: TimeSpan.FromMinutes(30),
            deadlineUtc: At(30)));

        Assert.AreEqual(7, decision.Step);
        Assert.AreEqual(LadderAction.ReplanBatch, decision.Action);
        Assert.AreEqual(fixture.Seat.Pool, decision.TargetPool);
        Assert.IsTrue(decision.CreatesNewAttempt);
    }

    [TestMethod]
    public void Decide_GuestHostFailureWithoutReserveNorTimeAsksAHuman()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.ClassifyHostStep(HostStep.Register, "register-failed"),
            hostReplacementTime: TimeSpan.FromMinutes(30),
            deadlineUtc: At(29)));

        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
        Assert.IsFalse(decision.CreatesNewAttempt);
    }

    [TestMethod]
    public void Decide_GuestWaveFailureKeepsTheReserveAndAsksAHuman()
    {
        var fixture = Fixture();
        var decision = Ladder.Decide(Input(
            fixture,
            FailureClassifier.ClassifyHostStep(HostStep.FirstStart, "entra-join-timeout"),
            readyBufferSeats: 3));

        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
        Assert.IsFalse(decision.CreatesNewAttempt);
        Assert.IsNull(decision.TargetPool);
    }

    private static LadderInput Input(
        FixtureData fixture,
        FailureClassification failure,
        int maxRetries = 3,
        double jitterFraction = 0.2,
        IReadOnlyList<PoolCapacityAnswer>? pools = null,
        long readyBufferSeats = 0,
        TimeSpan? hostReplacementTime = null,
        DateTimeOffset? deadlineUtc = null,
        bool replaceUnknownFailures = false)
    {
        pools ??= fixture.Plan.PoolDispositions
            .Where(disposition => disposition.Eligible)
            .Select(disposition => disposition.Pool)
            .ToArray();
        return new LadderInput(
            fixture.Seat,
            failure,
            pools,
            fixture.Plan.Specification.EquivalenceClasses,
            maxRetries: maxRetries,
            backoff: new BackoffParameters(
                2,
                60,
                jitterFraction),
            nowUtc: fixture.Now,
            deadlineUtc: deadlineUtc ?? fixture.Plan.Specification.DeadlineUtc,
            jitterSeed: 77,
            shortagePlaces: 1,
            readyBufferSeats: readyBufferSeats,
            hostReplacementTime: hostReplacementTime,
            replaceUnknownFailures: replaceUnknownFailures);
    }

    private static FixtureData Fixture()
    {
        var pools = new[]
        {
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                100,
                vmSize: "Standard_D4s_v5"),
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "2",
                100,
                vmSize: "Standard_D4s_v5"),
            PlannerTestData.Pool(
                "sub-a",
                "westeurope",
                "1",
                100,
                vmSize: "Standard_D8s_v5"),
            PlannerTestData.Pool(
                "sub-a",
                "swedencentral",
                "1",
                100,
                vmSize: "Standard_D4s_v5"),
        };
        var plan = Planner.CreatePlan(
            PlannerTestData.Exam(100),
            pools,
            parameters: new PlannerParameters(l99Seconds: 0));
        return new FixtureData(
            plan,
            FailedSeat(pools[0].Key),
            At(0));
    }

    private static Seat FailedSeat(PoolKey pool)
    {
        var seat = Seat.Planned(
            "exam-test",
            1,
            SeatRole.Exam,
            pool);
        var creating = SeatStateMachine.Transition(
            seat,
            SeatState.Creating,
            At(0));
        return SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            At(0),
            FailureReason.AllocationFailed);
    }

    private static DateTimeOffset At(int minute) =>
        DateTimeOffset.Parse(
            "2035-01-01T00:00:00Z",
            System.Globalization.CultureInfo.InvariantCulture)
            .AddMinutes(minute);

    private sealed record FixtureData(
        ExaminationPlan Plan,
        Seat Seat,
        DateTimeOffset Now);
}
