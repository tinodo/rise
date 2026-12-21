using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class LadderFixTests
{
    [TestMethod]
    public void Decide_CoversAllEightLadderSteps()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var zone = Pool(
            "sub-a",
            "westeurope",
            "2",
            "Standard_D4s_v5");
        var size = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D8s_v5");
        var region = Pool(
            "sub-a",
            "swedencentral",
            "1",
            "Standard_D4s_v5");
        var subscription = Pool(
            "sub-b",
            "swedencentral",
            "1",
            "Standard_D4s_v5");
        var all = new[] { source, zone, size, region, subscription };
        var seat = Failed(source.Key);

        var step1 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify(
                "SubscriptionRequestsThrottled",
                429,
                retryAfter: TimeSpan.FromSeconds(5)),
            all));
        Assert.AreEqual(1, step1.Step);
        Assert.IsFalse(step1.CreatesNewAttempt);
        Assert.AreEqual(source.Key, step1.TargetPool);

        var step2 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("AllocationFailed"),
            all));
        Assert.AreEqual(2, step2.Step);
        Assert.AreEqual(zone.Key, step2.TargetPool);

        var step3 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify(
                "OverconstrainedAllocationRequest"),
            all));
        Assert.AreEqual(3, step3.Step);
        Assert.AreEqual(size.Key, step3.TargetPool);

        var step4 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("QuotaExceeded"),
            [source, region]));
        Assert.AreEqual(4, step4.Step);
        Assert.AreEqual(region.Key, step4.TargetPool);

        var step5 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("QuotaExceeded"),
            [source, subscription]));
        Assert.AreEqual(5, step5.Step);
        Assert.AreEqual(subscription.Key, step5.TargetPool);

        var step6 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("QuotaExceeded"),
            [source],
            shortage: 1,
            buffer: 1));
        Assert.AreEqual(6, step6.Step);

        var step7 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("ProbeFailed"),
            [source],
            shortage: 1));
        Assert.AreEqual(7, step7.Step);
        Assert.AreEqual(source.Key, step7.TargetPool);
        Assert.IsTrue(step7.CreatesNewAttempt);

        var step8 = Ladder.Decide(Input(
            seat,
            FailureClassifier.Classify("FutureFailureCode"),
            [source],
            shortage: 1));
        Assert.AreEqual(8, step8.Step);
        Assert.AreEqual(LadderAction.NotifyHuman, step8.Action);
    }

    [TestMethod]
    public void Decide_RegionalSkuRefusalSkipsOtherZone()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var zone = Pool(
            "sub-a",
            "westeurope",
            "2",
            "Standard_D4s_v5");
        var size = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D8s_v5");
        var decision = Ladder.Decide(Input(
            Failed(source.Key),
            FailureClassifier.Classify("VmSkuNotAvailableInRegion"),
            [source, zone, size]));

        Assert.AreEqual(3, decision.Step);
        Assert.AreEqual(size.Key, decision.TargetPool);
    }

    [TestMethod]
    public void Decide_SourceClassComesFromUnentitledFullPoolList()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5",
            hasEntitlement: false,
            equivalenceClass: "E5");
        var alternativeSize = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D8s_v5",
            equivalenceClass: "E5");
        var decision = Ladder.Decide(Input(
            Failed(source.Key),
            FailureClassifier.Classify("SkuNotAvailable"),
            [source, alternativeSize]));

        Assert.AreEqual(3, decision.Step);
        Assert.AreEqual(alternativeSize.Key, decision.TargetPool);
    }

    [TestMethod]
    public void LadderInput_RejectsConflictingK1Answers()
    {
        var first = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5",
            equivalenceClass: "E5");
        var second = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5",
            equivalenceClass: "E6");

        Assert.ThrowsExactly<ArgumentException>(() =>
            Input(
                Failed(first.Key),
                FailureClassifier.Classify("AllocationFailed"),
                [first, second]));
    }

    [TestMethod]
    public void Decide_BlockedCandidateIsNotChosen()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var blockedZone = Pool(
            "sub-a",
            "westeurope",
            "2",
            "Standard_D4s_v5");
        var size = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D8s_v5");
        var decision = Ladder.Decide(new LadderInput(
            Failed(source.Key),
            FailureClassifier.Classify("AllocationFailed"),
            [source, blockedZone, size],
            ["E5"],
            nowUtc: At(0),
            deadlineUtc: At(30),
            shortagePlaces: 1,
            blockedPools: [blockedZone.Key]));

        Assert.AreEqual(3, decision.Step);
        Assert.AreEqual(size.Key, decision.TargetPool);
    }

    [TestMethod]
    public void Decide_DisallowedRegionIsNeverChosen()
    {
        var source = Pool(
            "sub-a",
            "westeurope",
            "1",
            "Standard_D4s_v5");
        var disallowed = Pool(
            "sub-a",
            "swedencentral",
            "1",
            "Standard_D4s_v5");
        var decision = Ladder.Decide(new LadderInput(
            Failed(source.Key),
            FailureClassifier.Classify("AllocationFailed"),
            [source, disallowed],
            ["E5"],
            nowUtc: At(0),
            deadlineUtc: At(30),
            shortagePlaces: 1,
            allowedRegions: ["westeurope"]));

        Assert.AreEqual(LadderAction.NotifyHuman, decision.Action);
    }

    [TestMethod]
    public void Backoff_UsesRetryIndexFromExecutedHistory()
    {
        var parameters = new BackoffParameters(
            2,
            30,
            0);

        Assert.AreEqual(
            TimeSpan.FromSeconds(2),
            Ladder.CalculateBackoff(0, parameters, 1));
        Assert.AreEqual(
            TimeSpan.FromSeconds(4),
            Ladder.CalculateBackoff(1, parameters, 1));
        Assert.AreEqual(
            TimeSpan.FromSeconds(8),
            Ladder.CalculateBackoff(2, parameters, 1));
        Assert.AreEqual(
            TimeSpan.FromSeconds(30),
            Ladder.CalculateBackoff(
                int.MaxValue,
                parameters,
                1));
    }

    private static LadderInput Input(
        Seat seat,
        FailureClassification classification,
        IReadOnlyList<PoolCapacityAnswer> pools,
        long shortage = 1,
        long buffer = 0) =>
        new(
            seat,
            classification,
            pools,
            ["E5"],
            nowUtc: At(0),
            deadlineUtc: At(30),
            jitterSeed: 42,
            shortagePlaces: shortage,
            readyBufferSeats: buffer);

    private static PoolCapacityAnswer Pool(
        string subscription,
        string region,
        string zone,
        string size,
        bool hasEntitlement = true,
        string equivalenceClass = "E5") =>
        PlannerTestData.Pool(
            subscription,
            region,
            zone,
            100,
            hasEntitlement: hasEntitlement,
            vmSize: size,
            equivalenceClass: equivalenceClass);

    private static Seat Failed(PoolKey pool)
    {
        var planned = Seat.Planned(
            "exam-ladder-fix",
            1,
            SeatRole.Exam,
            pool,
            equivalenceClass: "E5");
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            At(0));
        return SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            At(0),
            FailureReason.AllocationFailed);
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
}
