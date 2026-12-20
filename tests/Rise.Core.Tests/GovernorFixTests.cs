using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class GovernorFixTests
{
    [TestMethod]
    public void CorrectRemaining_OnlyLowersLocalBalance()
    {
        var now = At(0);
        var call = ArmWrite();
        var governor = new Governor(
            new VirtualClock(now),
            snapshot: Seed(call, 152, now));
        Assert.IsTrue(governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite,
            40)).Granted);

        governor.CorrectRemaining(call, 160);

        Assert.AreEqual(
            112,
            governor.Snapshot.Find(call.Bucket)?.AvailableTokens);
    }

    [TestMethod]
    public void ApplyRetryAfter_PreservesLongestWait()
    {
        var now = At(0);
        var call = ArmWrite();
        var first = Governor.ApplyRetryAfter(
            GovernorSnapshot.Empty,
            call,
            now,
            TimeSpan.FromMinutes(2));
        var second = Governor.ApplyRetryAfter(
            first,
            call,
            now.AddSeconds(30),
            TimeSpan.FromSeconds(10));

        Assert.AreEqual(
            now.AddMinutes(2),
            second.Find(call.Bucket)?.RetryAfterUtc);
    }

    [TestMethod]
    public void Evaluate_IgnoresClockRollback()
    {
        var call = ArmWrite();
        var snapshot = Seed(call, 0, At(10));
        var result = Governor.Evaluate(
            snapshot,
            [new GovernorCall(
                "sub-a",
                "westeurope",
                GovernorCallKind.ArmWrite,
                8)],
            At(0));

        Assert.AreEqual(
            At(10).AddSeconds(2),
            result.RetryAtUtc);
    }

    [TestMethod]
    public void Evaluate_ZeroCallsAndZeroCostNeedNoTokens()
    {
        var result = Governor.Evaluate(
            GovernorSnapshot.Empty,
            Array.Empty<GovernorCall>(),
            At(0));

        Assert.IsTrue(result.Granted);
        Assert.IsNull(result.RetryAtUtc);
        Assert.AreEqual(
            result.State,
            GovernorSnapshot.Empty);
    }

    [TestMethod]
    public void Evaluate_ImpossibleRequestHasNoRetryTime()
    {
        var result = Governor.Evaluate(
            GovernorSnapshot.Empty,
            [
                new GovernorCall(
                    "sub-a",
                    "westeurope",
                    GovernorCallKind.ArmWrite,
                    161),
            ],
            At(0));

        Assert.IsFalse(result.Granted);
        Assert.IsFalse(result.CanEverSucceed);
        Assert.IsNull(result.RetryAtUtc);
    }

    [TestMethod]
    public void Evaluate_ReturnsOneWaitForAllBuckets()
    {
        var now = At(0);
        var snapshot = new GovernorSnapshot(
        [
            new GovernorBucketState(
                ArmWrite().Bucket,
                0,
                now),
            new GovernorBucketState(
                Network().Bucket,
                0,
                now),
            new GovernorBucketState(
                Compute().Bucket,
                0,
                now),
        ]);
        var result = Governor.Evaluate(
            snapshot,
            [ArmWrite(), Network(), Compute()],
            now);

        Assert.IsFalse(result.Granted);
        Assert.AreEqual(
            15.375,
            (result.RetryAtUtc - now)!.Value.TotalSeconds,
            0.000001);
    }

    [TestMethod]
    public void Evaluate_FiveTokensPerSecondBoundary()
    {
        var call = ArmWrite();
        var result = Governor.Evaluate(
            Seed(call, 0, At(0)),
            [new GovernorCall(
                "sub-a",
                "westeurope",
                GovernorCallKind.ArmWrite,
                5)],
            At(0),
            new GovernorParameters(
                limitUtilization: 0.5));

        Assert.AreEqual(
            At(0).AddSeconds(2),
            result.RetryAtUtc);
    }

    [TestMethod]
    public void NetworkWindow_BlocksMoreThanEffectiveFiveMinuteLimit()
    {
        var clock = new VirtualClock(At(0));
        var network = new GovernorCall(
            " SUB-A ",
            " West Europe ",
            GovernorCallKind.NetworkWriteOrDelete,
            760);
        var snapshot = Seed(network, 800, clock.UtcNow);
        var governor = new Governor(clock, snapshot: snapshot);
        Assert.IsTrue(governor.TryAcquire(network).Granted);

        clock.Advance(TimeSpan.FromSeconds(299));
        var blocked = governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.NetworkWriteOrDelete,
            100));
        Assert.IsFalse(blocked.Granted);
        Assert.AreEqual(
            At(0).AddSeconds(300),
            blocked.RetryAtUtc);

        clock.Advance(TimeSpan.FromSeconds(1));
        Assert.IsTrue(governor.TryAcquire(new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.NetworkWriteOrDelete,
            100)).Granted);
    }

    [TestMethod]
    public void GovernorKeys_AreCanonical()
    {
        var first = new GovernorCall(
            " SUB-A ",
            " West Europe ",
            GovernorCallKind.ComputePutVm);
        var second = new GovernorCall(
            "sub-a",
            "westeurope",
            GovernorCallKind.ComputePutVm);

        Assert.AreEqual(first.Bucket, second.Bucket);
    }

    private static GovernorSnapshot Seed(
        GovernorCall call,
        double tokens,
        DateTimeOffset at) =>
        new([
            new GovernorBucketState(
                call.Bucket,
                tokens,
                at),
        ]);

    private static GovernorCall ArmWrite() =>
        new(
            "sub-a",
            "westeurope",
            GovernorCallKind.ArmWrite);

    private static GovernorCall Network() =>
        new(
            "sub-a",
            "westeurope",
            GovernorCallKind.NetworkWriteOrDelete);

    private static GovernorCall Compute() =>
        new(
            "sub-a",
            "westeurope",
            GovernorCallKind.ComputePutVm);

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
}
