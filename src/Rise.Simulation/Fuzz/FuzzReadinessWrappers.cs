using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Simulation;

public sealed class FuzzAvdGateway : IAvdGateway
{
    private readonly IAvdGateway inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;

    public FuzzAvdGateway(
        IAvdGateway inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
    }

    public Task<PortCallResult<IReadOnlyList<AvdObservation>>>
        ObserveAsync(
            AvdObservationRequest request,
            CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IAvdGateway.ObserveAsync",
            async () =>
            {
                var outcome = faults.Choose(
                    FuzzCallKind.AvdObserve,
                    request.Seats.FirstOrDefault()?.Pool);
                faults.AdvanceFor(outcome);
                var failure = ReadFailure<
                    IReadOnlyList<AvdObservation>>(outcome);
                return failure
                    ?? await inner
                        .ObserveAsync(
                            request,
                            cancellationToken)
                        .ConfigureAwait(false);
            });

    private static PortCallResult<T>? ReadFailure<T>(
        FuzzFaultKind outcome) =>
        FuzzFaultResponse.For<T>(outcome, []);
}

public sealed class FuzzProbeGateway : IProbeGateway
{
    private readonly IProbeGateway inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;

    public FuzzProbeGateway(
        IProbeGateway inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
    }

    public Task<PortCallResult<IReadOnlyList<ProbeObservation>>>
        ObserveAsync(
            ProbeObservationRequest request,
            CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IProbeGateway.ObserveAsync",
            async () =>
            {
                var outcome = faults.Choose(
                    FuzzCallKind.ProbeObserve,
                    request.Seats.FirstOrDefault()?.Pool);
                faults.AdvanceFor(outcome);
                var costs = new[]
                {
                    new GovernorCallCost(GovernorCallKind.ArmWrite, 0 + request.Seats.Count),
                    new GovernorCallCost(GovernorCallKind.ComputeUpdateVm, 0 + request.Seats.Count),
                };
                var failure = FuzzFaultResponse
                    .For<IReadOnlyList<ProbeObservation>>(
                        outcome,
                        costs);
                return failure
                    ?? await inner
                        .ObserveAsync(
                            request,
                            cancellationToken)
                        .ConfigureAwait(false);
            });
}

public sealed class FuzzIdentityGateway : IIdentityGateway
{
    private readonly IIdentityGateway inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;

    public FuzzIdentityGateway(
        IIdentityGateway inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
    }

    public bool RemovesDevices => inner.RemovesDevices;

    public Task<PortCallResult<bool>> DeleteAsync(
        DeleteIdentityRequest request,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IIdentityGateway.DeleteAsync",
            async () =>
            {
                var outcome = faults.Choose(
                    FuzzCallKind.IdentityDelete,
                    request.Seat.Pool);
                faults.AdvanceFor(outcome);
                return FuzzFaultResponse.For<bool>(
                    outcome,
                    [])
                    ?? await inner
                        .DeleteAsync(
                            request,
                            cancellationToken)
                        .ConfigureAwait(false);
            });

    public Task<PortCallResult<IReadOnlyList<IdentityObservation>>>
        ObserveAsync(
            ObserveIdentityRequest request,
            CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IIdentityGateway.ObserveAsync",
            async () =>
            {
                var outcome = faults.Choose(
                    FuzzCallKind.IdentityObserve,
                    request.Resources
                        .FirstOrDefault()?.Pool);
                faults.AdvanceFor(outcome);
                return FuzzFaultResponse
                    .For<IReadOnlyList<IdentityObservation>>(
                        outcome,
                        [])
                    ?? await inner
                        .ObserveAsync(
                            request,
                            cancellationToken)
                        .ConfigureAwait(false);
            });
}

public sealed class FuzzEventSink : IEventSink
{
    private readonly IEventSink inner;
    private readonly FuzzCrashInjector crashes;

    public FuzzEventSink(
        IEventSink inner,
        FuzzCrashInjector crashes)
    {
        this.inner = inner;
        this.crashes = crashes;
    }

    public Task WriteAsync(
        IReadOnlyList<ReconcileEvent> events,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IEventSink.WriteAsync",
            () => inner.WriteAsync(
                events,
                cancellationToken));
}

file static class FuzzFaultResponse
{
    public static PortCallResult<T>? For<T>(
        FuzzFaultKind kind,
        IReadOnlyCollection<GovernorCallCost> costs)
    {
        if (kind == FuzzFaultKind.Throttle)
        {
            return new PortCallResult<T>(
                false,
                azureErrorCode: "SubscriptionRequestsThrottled",
                azureErrorMessage:
                    "The subscription has reached the Azure request limit.",
                httpStatus: 429,
                retryAfter: TimeSpan.FromSeconds(15),
                callCosts: costs);
        }

        if (kind == FuzzFaultKind.ServerError)
        {
            return new PortCallResult<T>(
                false,
                azureErrorCode: "InternalServerError",
                azureErrorMessage:
                    "The control plane returned HTTP 500.",
                httpStatus: 500,
                retryAfter: TimeSpan.FromSeconds(5),
                callCosts: costs);
        }

        return null;
    }
}
