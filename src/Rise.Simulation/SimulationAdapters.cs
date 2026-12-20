using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class SimulatedAvdGateway : IAvdGateway
{
    private readonly VirtualClock clock;
    private readonly SimulatedAzure compute;
    private readonly ScenarioFaults faults;
    private readonly long seed;
    private readonly Dictionary<string, bool> decisions =
        new(StringComparer.Ordinal);

    public SimulatedAvdGateway(
        VirtualClock clock,
        SimulatedAzure compute,
        ScenarioFaults? faults = null,
        long seed = 0)
    {
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        this.compute = compute
            ?? throw new ArgumentNullException(nameof(compute));
        this.faults = faults ?? ScenarioFaults.None;
        this.seed = seed;
    }

    public Task<PortCallResult<IReadOnlyList<AvdObservation>>> ObserveAsync(
        AvdObservationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (decisions)
        {
            var observations = request.Seats
                .Where(seat => compute.HasOperationalVm(
                    seat.Resources.VmName))
                .Where(seat =>
                    ProbabilityDecision(
                        seat.Resources.VmName,
                        faults.AvdRegistrationFailureProbability,
                        decisions))
                .Select(seat => new AvdObservation(
                    seat.Resources.VmName,
                    true,
                    true,
                    clock.UtcNow,
                    $"simulated-session-host/{seat.SeatNumber}/"
                    + $"{seat.Attempt}",
                    true))
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<AvdObservation>>(
                    true,
                    observations,
                    httpStatus: 200));
        }
    }

    private bool ProbabilityDecision(
        string name,
        double failureProbability,
        Dictionary<string, bool> values)
    {
        if (!values.TryGetValue(name, out var result))
        {
            result = new DeterministicRandom(
                seed,
                $"avd:{name}").NextDouble()
                >= failureProbability;
            values[name] = result;
        }

        return result;
    }
}

public sealed class SimulatedProbeGateway : IProbeGateway
{
    private static readonly GovernorCallCost[] NoExtraCosts = [];

    private readonly VirtualClock clock;
    private readonly SimulatedAzure compute;
    private readonly ScenarioFaults faults;
    private readonly long seed;
    private readonly TimeSpan observationLatency;
    private readonly DateTimeOffset? stopAtUtc;
    private readonly Dictionary<string, bool> decisions =
        new(StringComparer.Ordinal);
    private long callCount;

    public SimulatedProbeGateway(
        VirtualClock clock,
        SimulatedAzure compute,
        ScenarioFaults? faults = null,
        long seed = 0,
        TimeSpan? observationLatency = null,
        DateTimeOffset? stopAtUtc = null)
    {
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        this.compute = compute
            ?? throw new ArgumentNullException(nameof(compute));
        this.faults = faults ?? ScenarioFaults.None;
        this.seed = seed;
        this.observationLatency =
            observationLatency ?? TimeSpan.FromSeconds(8);
        if (this.observationLatency < TimeSpan.Zero
            || this.observationLatency >= TimeSpan.FromSeconds(25))
        {
            throw new ArgumentOutOfRangeException(
                nameof(observationLatency));
        }

        if (stopAtUtc is { Offset: not { Ticks: 0 } })
        {
            throw new ArgumentException(
                "The observation stop must be in UTC.",
                nameof(stopAtUtc));
        }

        this.stopAtUtc = stopAtUtc;
    }

    public long CallCount => Interlocked.Read(ref callCount);

    public Task<PortCallResult<IReadOnlyList<ProbeObservation>>> ObserveAsync(
        ProbeObservationRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        Interlocked.Increment(ref callCount);
        var elapsed = stopAtUtc is { } stop
            && clock.UtcNow.Add(observationLatency) > stop
            ? stop - clock.UtcNow
            : observationLatency;
        if (elapsed > TimeSpan.Zero)
        {
            clock.Advance(elapsed);
        }
        lock (decisions)
        {
            var observations = request.Seats
                .Where(seat => compute.HasOperationalVm(
                    seat.Resources.VmName))
                .Select(seat => new ProbeObservation(
                    seat.Resources.VmName,
                    ProbabilityDecision(
                        seat.Resources.VmName,
                        faults.ProbeFailureProbability),
                    clock.UtcNow))
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<ProbeObservation>>(
                    true,
                    observations,
                    httpStatus: 200,
                    callCosts: NoExtraCosts));
        }
    }

    private bool ProbabilityDecision(
        string name,
        double failureProbability)
    {
        if (!decisions.TryGetValue(name, out var result))
        {
            result = new DeterministicRandom(
                seed,
                $"probe:{name}").NextDouble()
                >= failureProbability;
            decisions[name] = result;
        }

        return result;
    }
}

public sealed class SimulatedIdentityGateway : IIdentityGateway
{
    private readonly VirtualClock clock;
    private readonly SimulatedAzure compute;
    private readonly ScenarioFaults faults;
    private readonly long seed;
    private readonly Dictionary<string, bool> decisions =
        new(StringComparer.Ordinal);
    private readonly HashSet<string> deleted =
        new(StringComparer.Ordinal);
    private readonly HashSet<string> known =
        new(StringComparer.Ordinal);
    private readonly object sync = new();

    public SimulatedIdentityGateway(
        VirtualClock clock,
        SimulatedAzure compute,
        ScenarioFaults? faults = null,
        long seed = 0)
    {
        this.clock = clock
            ?? throw new ArgumentNullException(nameof(clock));
        this.compute = compute
            ?? throw new ArgumentNullException(nameof(compute));
        this.faults = faults ?? ScenarioFaults.None;
        this.seed = seed;
    }

    public Task<PortCallResult<bool>> DeleteAsync(
        DeleteIdentityRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (request.IdentityObjectId != IdentityId(
                request.Resources.VmName))
            {
                return Task.FromResult(
                    new PortCallResult<bool>(
                        false,
                        azureErrorCode: "Request_BadRequest",
                        azureErrorMessage:
                            "The exact stored identity object-ID is required.",
                        httpStatus: 400));
            }

            deleted.Add(request.Resources.VmName);
            return Task.FromResult(
                new PortCallResult<bool>(
                    true,
                    true,
                    httpStatus: 204));
        }
    }

    public Task<PortCallResult<IReadOnlyList<IdentityObservation>>>
        ObserveAsync(
            ObserveIdentityRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            var observations = request.Resources
                .Select(resources =>
                {
                    var deletionConfirmed = deleted.Contains(
                        resources.VmName);
                    var operational = compute.HasOperationalVm(
                        resources.VmName);
                    if (operational)
                    {
                        known.Add(resources.VmName);
                    }

                    var membership = operational
                        && !deletionConfirmed
                        && ProbabilityDecision(
                            resources.VmName,
                            faults.IdentityFailureProbability);
                    return new IdentityObservation(
                        resources.VmName,
                        deletionConfirmed
                            || !operational
                                && !known.Contains(resources.VmName),
                        clock.UtcNow,
                        deletionConfirmed
                            ? null
                            : IdentityId(resources.VmName),
                        membership);
                })
                .OrderBy(
                    observation => observation.VmName,
                    StringComparer.Ordinal)
                .ToArray();
            return Task.FromResult(
                new PortCallResult<IReadOnlyList<IdentityObservation>>(
                    true,
                    observations,
                    httpStatus: 200));
        }
    }

    private static string IdentityId(string vmName) =>
        $"simulated-device/{vmName}";

    private bool ProbabilityDecision(
        string name,
        double failureProbability)
    {
        if (!decisions.TryGetValue(name, out var result))
        {
            result = new DeterministicRandom(
                seed,
                $"identity:{name}").NextDouble()
                >= failureProbability;
            decisions[name] = result;
        }

        return result;
    }
}

public sealed class SimulatedEventSink : IEventSink
{
    private readonly object sync = new();
    private readonly Dictionary<string, ReconcileEvent> events =
        new(StringComparer.Ordinal);

    public IReadOnlyList<ReconcileEvent> Events
    {
        get
        {
            lock (sync)
            {
                return events.Values
                    .OrderBy(@event => @event.AtUtc)
                    .ThenBy(@event => @event.SeatNumber ?? 0)
                    .ThenBy(@event => @event.Action)
                    .ThenBy(@event => @event.SeatVersion ?? 0)
                    .ThenBy(
                        @event => @event.RuleOrParameter,
                        StringComparer.Ordinal)
                    .ToArray();
            }
        }
    }

    public Task WriteAsync(
        IReadOnlyList<ReconcileEvent> events,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(events);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            foreach (var @event in events)
            {
                var id = string.Join(
                    "|",
                    @event.ExamId,
                    @event.SeatNumber?.ToString(
                        System.Globalization.CultureInfo.InvariantCulture)
                        ?? string.Empty,
                    @event.SeatVersion?.ToString(
                        System.Globalization.CultureInfo.InvariantCulture)
                        ?? string.Empty,
                    @event.Action,
                    @event.RuleOrParameter,
                    @event.AtUtc.UtcTicks.ToString(
                        System.Globalization.CultureInfo.InvariantCulture));
                this.events.TryAdd(id, @event);
            }
        }

        return Task.CompletedTask;
    }
}
