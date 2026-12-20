using Rise.Core;

namespace Rise.Simulation;

public sealed class InvariantTracker
{
    private readonly ExaminationPlan plan;
    private readonly List<FuzzViolation> violations;
    private readonly FuzzTraceRecorder trace;
    private readonly Dictionary<int, SeatHistory> history = [];
    private readonly Dictionary<int, string> readyNames = [];
    private long lastReadyDeleteCount;

    public InvariantTracker(
        ExaminationPlan plan,
        List<FuzzViolation> violations,
        FuzzTraceRecorder trace)
    {
        this.plan = plan;
        this.violations = violations;
        this.trace = trace;
    }

    public void CheckTick(
        ReconcileExamState? state,
        SimulatedAzure azure,
        DateTimeOffset now)
    {
        if (state is null)
        {
            Violate(
                FuzzInvariant.QuiescentCompletion,
                "The seat store no longer contained the exam.",
                now);
            return;
        }

        var names = new Dictionary<string, (int Seat, int Attempt)>(
            StringComparer.Ordinal);
        foreach (var seat in state.Seats
            .OrderBy(seat => seat.SeatNumber))
        {
            var previous = history.GetValueOrDefault(
                seat.SeatNumber);
            if (previous is not null)
            {
                if (seat.HighestAttemptIssued
                    < previous.HighestAttemptIssued)
                {
                    Violate(
                        FuzzInvariant.AttemptIdentity,
                        $"Seat {seat.SeatNumber} decreased highest attempt "
                        + $"{previous.HighestAttemptIssued} -> "
                        + $"{seat.HighestAttemptIssued}.",
                        now);
                }

                if (seat.HighestAttemptIssued
                    > previous.HighestAttemptIssued
                    && seat.HighestAttemptIssued
                        != previous.HighestAttemptIssued + 1)
                {
                    Violate(
                        FuzzInvariant.AttemptIdentity,
                        $"Seat {seat.SeatNumber} jumped attempts "
                        + $"{previous.HighestAttemptIssued} -> "
                        + $"{seat.HighestAttemptIssued}.",
                        now);
                }

                if (seat.HighestAttemptIssued
                    > previous.HighestAttemptIssued
                    && previous.Names.Contains(
                        seat.Resources.VmName))
                {
                    Violate(
                        FuzzInvariant.AttemptIdentity,
                        $"Seat {seat.SeatNumber} reused VM name "
                        + $"{seat.Resources.VmName} for attempt "
                        + $"{seat.HighestAttemptIssued}.",
                        now);
                }
            }

            var seatNames = previous?.Names
                ?? new HashSet<string>(StringComparer.Ordinal);
            seatNames.Add(seat.Resources.VmName);
            foreach (var cleanup in seat.CleanupIntents)
            {
                seatNames.Add(cleanup.Resources.VmName);
            }

            foreach (var name in seatNames)
            {
                var attempt = seat.CleanupIntents
                    .FirstOrDefault(intent =>
                        intent.Resources.VmName == name)
                    ?.Resources.Attempt
                    ?? seat.Attempt;
                if (!names.TryAdd(
                    name,
                    (seat.SeatNumber, attempt))
                    && names[name] != (
                        seat.SeatNumber,
                        attempt))
                {
                    Violate(
                        FuzzInvariant.AttemptIdentity,
                        $"VM name {name} is shared by seats or attempts.",
                        now);
                }
            }

            history[seat.SeatNumber] = new(
                seat.HighestAttemptIssued,
                new HashSet<string>(
                    seatNames,
                    StringComparer.Ordinal));

            if (readyNames.TryGetValue(
                seat.SeatNumber,
                out var priorName))
            {
                var priorVmStillOperational =
                    azure.HasOperationalVm(priorName);
                if (seat.State == SeatState.Ready)
                {
                    if (seat.Resources.VmName != priorName
                        || !priorVmStillOperational)
                    {
                        Violate(
                            FuzzInvariant.ReadyVmPreservation,
                            $"Ready seat {seat.SeatNumber} changed or "
                            + $"lost VM {priorName} without an outage "
                            + "decision.",
                            now);
                    }
                }
                else if (seat.State != SeatState.Cancelled
                    && priorVmStillOperational)
                {
                    Violate(
                        FuzzInvariant.ReadyVmPreservation,
                        $"Ready seat {seat.SeatNumber} left Ready while "
                        + $"VM {priorName} remained operational.",
                        now);
                }
            }

            if (seat.State == SeatState.Ready)
            {
                readyNames[seat.SeatNumber] =
                    seat.Resources.VmName;
            }
            else if (seat.State is SeatState.Cancelled
                or SeatState.Released
                or SeatState.Abandoned)
            {
                readyNames.Remove(seat.SeatNumber);
            }
        }

        foreach (var group in azure.ActiveVmSnapshots
            .GroupBy(vm => (vm.SeatNumber, vm.Attempt)))
        {
            var distinct = group
                .Select(vm => vm.VmName)
                .Distinct(StringComparer.Ordinal)
                .Count();
            if (distinct > 1)
            {
                Violate(
                    FuzzInvariant.AttemptIdentity,
                    $"Seat {group.Key.SeatNumber} attempt "
                    + $"{group.Key.Attempt} has {distinct} VM names.",
                    now);
            }
        }

        foreach (var group in azure.ActiveVmSnapshots
            .GroupBy(vm => vm.SeatNumber))
        {
            var seat = state.Seats.FirstOrDefault(
                item => item.SeatNumber == group.Key);
            if (seat is null)
            {
                Violate(
                    FuzzInvariant.AttemptIdentity,
                    $"Azure VM exists for unknown seat {group.Key}.",
                    now);
                continue;
            }

            foreach (var vm in group)
            {
                var recognized = vm.VmName
                    == seat.Resources.VmName
                    || seat.CleanupIntents.Any(
                        intent =>
                            intent.Resources.VmName
                                == vm.VmName);
                if (!recognized)
                {
                    Violate(
                        FuzzInvariant.AttemptIdentity,
                        $"Seat {seat.SeatNumber} has an untracked active "
                        + $"VM {vm.VmName}.",
                        now);
                }
            }
        }

        if (azure.ReadyVmDeleteCount
            > lastReadyDeleteCount)
        {
            Violate(
                FuzzInvariant.ReadyVmPreservation,
                "TickRunner requested deletion of an active Ready VM.",
                now);
            lastReadyDeleteCount = azure.ReadyVmDeleteCount;
        }

        var attemptLimit =
            plan.Parameters.MaxVmsPerExam
            ?? long.MaxValue;
        var formulaLimit = checked(
            plan.Specification.RequiredPlaces
            * plan.Specification.PlacesPerHost
            * (plan.Parameters.MaxVmsPerExam is not null
                ? Math.Max(
                    1,
                    plan.Parameters.MaxVmsPerExam.Value
                    / Math.Max(1, plan.RequiredVms))
                : 1 + 9L));
        var creationLimit = Math.Min(
            attemptLimit,
            formulaLimit);
        if (azure.PhysicalVmCountEver > creationLimit)
        {
            Violate(
                FuzzInvariant.CreationBound,
                $"{azure.PhysicalVmCountEver} physical VMs exceed bound "
                + $"{creationLimit}.",
                now);
        }
    }

    public void CheckFinal(
        ReconcileExamState state,
        SimulatedAzure azure,
        IReadOnlySet<int> humanSeats,
        bool globalHumanNotification,
        DateTimeOffset now)
    {
        foreach (var seat in state.Seats
            .OrderBy(item => item.SeatNumber))
        {
            if (seat.Role == SeatRole.Buffer
                && seat.State == SeatState.Planned
                && azure.ActiveVmSnapshots.All(
                    vm => vm.SeatNumber != seat.SeatNumber))
            {
                continue;
            }

            var terminalWithHuman =
                seat.State == SeatState.Released
                || (
                    seat.State is SeatState.Failed
                        or SeatState.Abandoned
                        or SeatState.Releasing)
                    && (globalHumanNotification
                        || humanSeats.Contains(seat.SeatNumber));
            if (seat.State != SeatState.Ready
                && !terminalWithHuman)
            {
                Violate(
                    FuzzInvariant.QuiescentCompletion,
                    $"Seat {seat.SeatNumber} ended {seat.State} "
                    + "without a human notification.",
                    now);
            }
        }

        foreach (var vm in azure.ActiveVmSnapshots)
        {
            var seat = state.Seats.FirstOrDefault(
                item => item.SeatNumber == vm.SeatNumber);
            var owned = seat is not null
                && seat.State == SeatState.Ready
                && seat.Resources.VmName == vm.VmName;
            if (!owned)
            {
                Violate(
                    FuzzInvariant.QuiescentCompletion,
                    $"Azure VM {vm.VmName} leaked for seat "
                    + $"{vm.SeatNumber}, attempt {vm.Attempt}.",
                    now);
            }
        }
    }

    private void Violate(
        FuzzInvariant invariant,
        string detail,
        DateTimeOffset now)
    {
        var violation = new FuzzViolation(
            invariant,
            detail,
            now);
        violations.Add(violation);
        trace.Add(
            0,
            now,
            "violation",
            $"{invariant}: {detail}");
    }

    private sealed record SeatHistory(
        int HighestAttemptIssued,
        HashSet<string> Names);
}
