using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class GovernorTests
{
    [TestMethod]
    public void TryAcquire_StartsEmptyAfterRestart()
    {
        var clock = new VirtualClock();
        var governor = new Governor(clock);

        var immediate = governor.TryAcquire(ArmWrite());
        Assert.IsFalse(immediate.Granted);
        Assert.AreEqual(
            0,
            immediate.State.Find(ArmWrite().Bucket)?.AvailableTokens);
    }

    [TestMethod]
    public void TryAcquire_RefillsAtEightyPercentRate()
    {
        var clock = new VirtualClock();
        var governor = new Governor(clock);
        governor.TryAcquire(ArmWrite());

        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.IsFalse(governor.TryAcquire(ArmWrite()).Granted);
        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.IsTrue(governor.TryAcquire(ArmWrite()).Granted);
    }

    [TestMethod]
    public void OwnerAndHeartbeatReserveRemainsAvailable()
    {
        var clock = new VirtualClock();
        var snapshot = Seed(ArmWrite(), 160, clock.UtcNow);
        var governor = new Governor(clock, snapshot: snapshot);

        Assert.IsTrue(governor.TryAcquire(
            new GovernorCall(
                "sub-a",
                "westeurope",
                GovernorCallKind.ArmWrite,
                152)).Granted);
        Assert.IsFalse(governor.TryAcquire(ArmWrite()).Granted);
        Assert.IsTrue(governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite,
            8,
            GovernorReservation.OwnerOrHeartbeat)).Granted);
    }

    [TestMethod]
    public void CorrectRemaining_UsesAzureReportedValue()
    {
        var snapshot = Seed(ArmWrite(), 20, At);
        snapshot = Governor.CorrectRemaining(
            snapshot,
            ArmWrite(),
            At,
            12);
        var governor = new Governor(
            new VirtualClock(At),
            snapshot: snapshot);

        Assert.IsTrue(governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite,
            4)).Granted);
        Assert.IsFalse(governor.TryAcquire(ArmWrite()).Granted);
    }

    [TestMethod]
    public void ApplyRetryAfter_BlocksUntilDeadlineThenResumes()
    {
        var clock = new VirtualClock();
        var snapshot = Governor.CorrectRemaining(
            GovernorSnapshot.Empty,
            ArmWrite(),
            clock.UtcNow,
            100);
        var governor = new Governor(clock, snapshot: snapshot);
        governor.ApplyRetryAfter(
            ArmWrite(),
            TimeSpan.FromSeconds(9));

        Assert.IsFalse(governor.TryAcquire(ArmWrite()).Granted);
        clock.Advance(TimeSpan.FromSeconds(9));
        Assert.IsTrue(governor.TryAcquire(ArmWrite()).Granted);
    }

    [TestMethod]
    public void ApplyFeedback_CombinesReportedRemainingAndRetryAfter()
    {
        var clock = new VirtualClock();
        var governor = new Governor(clock);

        governor.ApplyFeedback(
            ArmWrite(),
            new RateLimitFeedback(
                remainingArmWrites: 40,
                retryAfter: TimeSpan.FromSeconds(10)));

        Assert.AreEqual(
            0,
            governor.Snapshot.Find(ArmWrite().Bucket)?.AvailableTokens);
        Assert.AreEqual(
            clock.UtcNow.AddSeconds(10),
            governor.Snapshot.Find(ArmWrite().Bucket)?.RetryAfterUtc);
    }

    [TestMethod]
    public void ComputePutAndUpdateHaveSeparateBuckets()
    {
        var clock = new VirtualClock();
        var snapshot = Seed(
            Compute(GovernorCallKind.ComputePutVm),
            1_200,
            clock.UtcNow);
        snapshot = Seed(
            Compute(GovernorCallKind.ComputeUpdateVm),
            1_200,
            clock.UtcNow,
            snapshot);
        var governor = new Governor(clock, snapshot: snapshot);

        Assert.IsTrue(governor.TryAcquire(
            new GovernorCall(
                "sub-a",
                "westeurope",
                GovernorCallKind.ComputePutVm,
                1_000)).Granted);
        Assert.AreEqual(
            1_200,
            governor.Snapshot.Find(
                Compute(GovernorCallKind.ComputeUpdateVm).Bucket)
                ?.AvailableTokens);
    }

    [TestMethod]
    public void ArmBucketsAreSharedAcrossRegions()
    {
        var callA = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);
        var callB = new GovernorCall(
            "sub-a",
            "swedencentral",
            GovernorCallKind.ArmWrite);

        Assert.AreEqual(callA.Bucket, callB.Bucket);
    }

    [TestMethod]
    public void EstimateArmWriteDuration_MatchesSection71()
    {
        var duration = Governor.EstimateArmWriteDuration(7_924);
        Assert.AreEqual(
            970.5,
            duration.TotalSeconds,
            1e-12);
        Assert.AreEqual(
            970.5,
            ThroughputEstimator.Estimate(
                [new PoolAttemptLoad(
                    new PoolKey(
                        "sub-a",
                        "westeurope",
                        "1",
                        "Standard_D4s_v5"),
                    1_132)])
                .SpreadSeconds);
    }

    private static GovernorCall ArmWrite() =>
        new(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);

    private static GovernorCall Compute(GovernorCallKind kind) =>
        new(
            "sub-a",
            "westeurope",
            kind);

    private static GovernorSnapshot Seed(
        GovernorCall call,
        double tokens,
        DateTimeOffset at,
        GovernorSnapshot? snapshot = null) =>
        new(
            (snapshot ?? GovernorSnapshot.Empty).Buckets
                .Where(bucket => bucket.Key != call.Bucket)
                .Append(new GovernorBucketState(
                    call.Bucket,
                    tokens,
                    at)));

    private static DateTimeOffset At { get; } =
        new(
            2035,
            1,
            1,
            0,
            0,
            0,
            TimeSpan.Zero);

    private sealed class VirtualClock : IClock
    {
        public VirtualClock(DateTimeOffset? start = null)
        {
            UtcNow = start ?? At;
        }

        public DateTimeOffset UtcNow { get; private set; }

        public void Advance(TimeSpan duration)
        {
            UtcNow = UtcNow.Add(duration);
        }
    }
}
