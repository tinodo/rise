namespace Rise.Core;

// The external calls of the host steps. Each one is stored before it leaves, so that after a crash the engine
// first reads what Azure has instead of calling again.
public enum HostCallKind
{
    AddLoginExtension,
    Restart,
    StartGuestStep,
    RemoveGuestStep,
    SetDrainOn,
    SetDrainOff,
}

public enum HostCallState
{
    Intended,
    Accepted,
    Failed,
    Uncertain,
}

public sealed record HostCall(
    HostCallKind Kind,
    int Number,
    HostCallState State,
    DateTimeOffset IntendedAtUtc,
    string? OperationReference = null);

// Where a running host is between its VM and Ready. Only Provisioned, Registering and Probing seats have it.
public sealed record HostProgress
{
    public const int MaximumRestarts = 2;

    // Win32_OperatingSystem reports the start of one boot with a few seconds of jitter.
    private static readonly TimeSpan SameBoot = TimeSpan.FromSeconds(5);

    public HostProgress(
        HostStep step,
        DateTimeOffset hostStartedAtUtc,
        DateTimeOffset stepStartedAtUtc,
        DateTimeOffset stepDeadlineUtc,
        int bootGeneration = 0,
        DateTimeOffset? bootTimeUtc = null,
        DateTimeOffset? previousBootTimeUtc = null,
        DateTimeOffset? restartRequestedAtUtc = null,
        IEnumerable<HostCall>? calls = null)
    {
        if (hostStartedAtUtc.Offset != TimeSpan.Zero
            || stepStartedAtUtc.Offset != TimeSpan.Zero
            || stepDeadlineUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException("Host step times must be in UTC.");
        }

        if (bootGeneration is < 0 or > MaximumRestarts)
        {
            throw new ArgumentOutOfRangeException(nameof(bootGeneration));
        }

        Step = step;
        HostStartedAtUtc = hostStartedAtUtc;
        StepStartedAtUtc = stepStartedAtUtc;
        StepDeadlineUtc = stepDeadlineUtc;
        BootGeneration = bootGeneration;
        BootTimeUtc = bootTimeUtc;
        PreviousBootTimeUtc = previousBootTimeUtc;
        RestartRequestedAtUtc = restartRequestedAtUtc;
        Calls = RecordLists.Copy(calls);
    }

    public HostStep Step { get; }

    // When the VM was first seen running: the start of the per-host budget.
    public DateTimeOffset HostStartedAtUtc { get; }

    public DateTimeOffset StepStartedAtUtc { get; }

    public DateTimeOffset StepDeadlineUtc { get; }

    // Restarts within this attempt; 0 is the first boot.
    public int BootGeneration { get; }

    // Start of the current boot as the VM reported it; null until a report of this boot is read.
    public DateTimeOffset? BootTimeUtc { get; }

    public DateTimeOffset? PreviousBootTimeUtc { get; }

    public DateTimeOffset? RestartRequestedAtUtc { get; }

    // Calls of the current step.
    public IReadOnlyList<HostCall> Calls { get; }

    public HostCall? LastCall(HostCallKind kind) => Calls.LastOrDefault(call => call.Kind == kind);

    public bool IsSameBoot(DateTimeOffset bootTime) =>
        BootTimeUtc is { } current && (bootTime - current).Duration() <= SameBoot;

    // False for the boot before a restart, so that an old report never proves the new one.
    public bool IsNewBoot(DateTimeOffset bootTime) =>
        PreviousBootTimeUtc is not { } previous || bootTime - previous > SameBoot;

    internal HostProgress WithBoot(DateTimeOffset bootTimeUtc) => new(
        Step,
        HostStartedAtUtc,
        StepStartedAtUtc,
        StepDeadlineUtc,
        BootGeneration,
        bootTimeUtc,
        PreviousBootTimeUtc,
        RestartRequestedAtUtc,
        Calls);

    internal HostProgress WithStepDeadline(DateTimeOffset stepDeadlineUtc) => new(
        Step,
        HostStartedAtUtc,
        StepStartedAtUtc,
        stepDeadlineUtc,
        BootGeneration,
        BootTimeUtc,
        PreviousBootTimeUtc,
        RestartRequestedAtUtc,
        Calls);

    internal HostProgress WithCalls(IEnumerable<HostCall> calls, DateTimeOffset? restartRequestedAtUtc) => new(
        Step,
        HostStartedAtUtc,
        StepStartedAtUtc,
        StepDeadlineUtc,
        BootGeneration,
        BootTimeUtc,
        PreviousBootTimeUtc,
        restartRequestedAtUtc,
        calls);
}

public static class HostSteps
{
    private static readonly (SeatState State, HostStep? From, HostStep To, SeatState Next)[] Allowed =
    [
        (SeatState.Provisioned, null, HostStep.LoginExtension, SeatState.Provisioned),
        (SeatState.Provisioned, HostStep.LoginExtension, HostStep.FirstStart, SeatState.Provisioned),
        (SeatState.Provisioned, HostStep.FirstStart, HostStep.Restart, SeatState.Provisioned),
        (SeatState.Provisioned, HostStep.Restart, HostStep.Enforcement, SeatState.Provisioned),
        (SeatState.Provisioned, HostStep.Enforcement, HostStep.Restart, SeatState.Provisioned),
        (SeatState.Provisioned, HostStep.Enforcement, HostStep.Register, SeatState.Registering),
        (SeatState.Registering, HostStep.Register, HostStep.SessionHost, SeatState.Registering),
        (SeatState.Registering, HostStep.SessionHost, HostStep.Probe, SeatState.Probing),
        (SeatState.Probing, HostStep.Probe, HostStep.Restart, SeatState.Probing),
        (SeatState.Probing, HostStep.Restart, HostStep.Probe, SeatState.Probing),
    ];

    public static bool TryGetNextState(SeatState state, HostStep? from, HostStep to, out SeatState next)
    {
        foreach (var transition in Allowed)
        {
            if (transition.State == state && transition.From == from && transition.To == to)
            {
                next = transition.Next;
                return true;
            }
        }

        next = state;
        return false;
    }

    public static bool Fits(HostStep step, SeatState state) =>
        Allowed.Any(transition => transition.To == step && transition.Next == state);

    public static bool AllowsCall(HostStep step, HostCallKind kind) => kind switch
    {
        HostCallKind.AddLoginExtension => step == HostStep.LoginExtension,
        HostCallKind.Restart => step == HostStep.Restart,
        HostCallKind.StartGuestStep or HostCallKind.RemoveGuestStep =>
            step is HostStep.FirstStart or HostStep.Enforcement or HostStep.Register or HostStep.Probe,
        HostCallKind.SetDrainOn => step == HostStep.SessionHost,
        HostCallKind.SetDrainOff => step == HostStep.Probe,
        _ => false,
    };
}
