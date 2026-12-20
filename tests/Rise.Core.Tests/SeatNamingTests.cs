using Microsoft.VisualStudio.TestTools.UnitTesting;

namespace Rise.Core.Tests;

[TestClass]
public sealed class SeatNamingTests
{
    [TestMethod]
    public void NamingPolicy_UsesSafeAzureAndWindowsNames()
    {
        foreach (var role in Enum.GetValues<SeatRole>())
        {
            for (var attempt = 1; attempt <= 9; attempt++)
            {
                var names = NamingPolicy.Default.For(
                    "exam-2035-01",
                    10_000,
                    attempt,
                    role);
                Assert.IsLessThanOrEqualTo(
                    NamingPolicy.MaximumComputerNameLength,
                    names.ComputerName.Length);
                Assert.IsTrue(
                    names.ComputerName.All(char.IsAsciiLetterOrDigit));
                Assert.IsTrue(
                    names.VmName.All(IsAzureNameCharacter));
                Assert.IsTrue(
                    names.NicName.All(IsAzureNameCharacter));
                Assert.IsTrue(
                    names.OsDiskName.All(IsAzureNameCharacter));
            }
        }
    }

    [TestMethod]
    public void NamingPolicy_LargeRosterHasNoObservedCollisions()
    {
        var computerNames = new HashSet<string>(
            StringComparer.OrdinalIgnoreCase);
        var resourceNames = new HashSet<string>(StringComparer.Ordinal);

        for (var exam = 0; exam < 10_000; exam++)
        {
            var names = NamingPolicy.Default.For(
                $"exam-{exam:D5}",
                1,
                1);
            Assert.IsTrue(computerNames.Add(names.ComputerName));
            Assert.IsTrue(resourceNames.Add(names.VmName));
        }

        for (var seat = 1; seat <= 10_000; seat++)
        {
            for (var attempt = 1; attempt <= 9; attempt++)
            {
                var names = NamingPolicy.Default.For(
                    "exam-seats",
                    seat,
                    attempt);
                Assert.IsTrue(computerNames.Add(names.ComputerName));
                Assert.IsTrue(resourceNames.Add(names.VmName));
            }
        }
    }

    [TestMethod]
    public void NamingPolicy_InputOrderAndWhitespaceAreDeterministic()
    {
        var first = NamingPolicy.Default.For(
            " exam-001 ",
            42,
            2,
            SeatRole.Buffer);
        var second = NamingPolicy.Default.For(
            "exam-001",
            42,
            2,
            SeatRole.Buffer);

        Assert.AreEqual(first, second);
    }

    [TestMethod]
    public void StateMachine_NextAttemptAlwaysGetsNewName()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var planned = Seat.Planned("exam-state", 7, SeatRole.Exam, pool);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            At(1));
        var failed = SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            At(2),
            FailureReason.AllocationFailed);
        var next = SeatStateMachine.BeginNextAttempt(
            failed,
            pool,
            1,
            At(3),
            At(4));

        Assert.AreEqual(2, next.Attempt);
        Assert.AreEqual(SeatState.Planned, next.State);
        Assert.AreEqual(1, next.LadderStep);
        Assert.AreNotEqual(
            failed.Resources.VmName,
            next.Resources.VmName);
        Assert.AreNotEqual(
            failed.Resources.ComputerName,
            next.Resources.ComputerName);
        Assert.AreEqual(1, next.PendingCleanup.Count);
        Assert.AreEqual(pool, next.PendingCleanup[0].Pool);
    }

    [TestMethod]
    public void StateMachine_ReadySeatCannotBeSilentlyDiscarded()
    {
        Assert.IsFalse(
            SeatStateMachine.CanTransition(
                SeatState.Ready,
                SeatState.Failed));
        Assert.IsFalse(
            SeatStateMachine.CanTransition(
                SeatState.Ready,
                SeatState.Abandoned));
        Assert.IsFalse(
            SeatStateMachine.CanTransition(
                SeatState.Ready,
                SeatState.Released));
    }

    [TestMethod]
    public void StateMachine_FailedToPlannedCreatesANewAttempt()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var seat = FailedSeat(pool);

        var next = SeatStateMachine.Transition(
            seat,
            SeatState.Planned,
            At(3),
            nextActionAtUtc: At(4),
            ladderStep: 1);

        Assert.AreEqual(2, next.Attempt);
        Assert.AreNotEqual(
            seat.Resources.ComputerName,
            next.Resources.ComputerName);
    }

    [TestMethod]
    public void Seat_InvalidVersionAttemptAndUtcAreRejected()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var names = NamingPolicy.Default.For("exam", 1, 1);

        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() =>
            new Seat(
                "exam",
                1,
                SeatRole.Exam,
                SeatState.Planned,
                0,
                1,
                pool,
                names));
        Assert.ThrowsExactly<ArgumentException>(() =>
            new Seat(
                "exam",
                1,
                SeatRole.Exam,
                SeatState.Planned,
                1,
                2,
                pool,
                names));
        Assert.ThrowsExactly<ArgumentException>(() =>
            new Seat(
                "exam",
                1,
                SeatRole.Exam,
                SeatState.Planned,
                1,
                1,
                pool,
                names,
                new DateTimeOffset(
                    2035,
                    1,
                    1,
                    0,
                    0,
                    0,
                    TimeSpan.FromHours(1))));
    }

    [TestMethod]
    public void Seat_HighestAttemptCannotLagHistory()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var names = NamingPolicy.Default.For("exam", 1, 2);

        Assert.ThrowsExactly<ArgumentOutOfRangeException>(() =>
            new Seat(
                "exam",
                1,
                SeatRole.Exam,
                SeatState.Planned,
                1,
                2,
                pool,
                names,
                attemptHistory:
                [
                    new SeatAttemptRecord(
                        3,
                        pool,
                        FailureReason.ProbeFailed,
                        FailureKind.PermanentSeat),
                ],
                highestAttemptIssued: 2));
    }

    [TestMethod]
    public void Seat_ActiveResourceCannotAlsoBePendingCleanup()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var names = NamingPolicy.Default
            .For("exam", 1, 1)
            .InPool(pool);

        Assert.ThrowsExactly<ArgumentException>(() =>
            new Seat(
                "exam",
                1,
                SeatRole.Exam,
                SeatState.Ready,
                1,
                1,
                pool,
                names,
                pendingCleanup: [names]));
    }

    [TestMethod]
    public void StateMachine_AdoptNeverDisplacesReady()
    {
        var pool = PlannerTestData.Pool(
            "sub-a",
            "westeurope",
            "1",
            10).Key;
        var ready = SeatStateMachine.Adopt(
            Seat.Planned(
                "exam",
                1,
                SeatRole.Exam,
                pool),
            SeatState.Ready,
            At(0));

        Assert.ThrowsExactly<InvalidOperationException>(() =>
            SeatStateMachine.Adopt(
                ready,
                SeatState.Provisioned,
                At(1)));
    }

    private static bool IsAzureNameCharacter(char character) =>
        char.IsAsciiLetterOrDigit(character)
        || character == '-';

    private static DateTimeOffset At(int minute) =>
        new DateTimeOffset(
            2035,
            1,
            1,
            0,
            minute,
            0,
            TimeSpan.Zero);

    private static Seat FailedSeat(PoolKey pool)
    {
        var planned = Seat.Planned(
            "exam-transition",
            1,
            SeatRole.Exam,
            pool);
        var creating = SeatStateMachine.Transition(
            planned,
            SeatState.Creating,
            At(1));
        return SeatStateMachine.Transition(
            creating,
            SeatState.Failed,
            At(2),
            FailureReason.AllocationFailed);
    }
}
