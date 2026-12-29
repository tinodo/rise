using Rise.Core;
using Rise.Core.Ports;
using Rise.Core.Runtime;

namespace Rise.Simulation;

public sealed class FuzzCrashInjector
{
    private readonly DeterministicRandom random;
    private readonly FuzzTraceRecorder trace;
    private readonly int budget;
    private int crashCount;
    private long nextCall;
    private long callCount;

    public FuzzCrashInjector(
        long seed,
        FuzzTraceRecorder trace,
        int budget)
    {
        random = new DeterministicRandom(
            seed,
            "fuzz-crashes");
        this.trace = trace
            ?? throw new ArgumentNullException(nameof(trace));
        this.budget = Math.Max(0, budget);
        nextCall = this.budget == 0
            ? long.MaxValue
            : 4 + (long)(random.NextUInt64() % 45);
    }

    public int Tick { get; set; }

    public bool Enabled { get; set; } = true;

    public long CrashCount => crashCount;

    public async Task InvokeAsync(
        string point,
        Func<Task> operation)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(point);
        ArgumentNullException.ThrowIfNull(operation);
        var after = Begin(point);
        await operation().ConfigureAwait(false);
        End(point, after);
    }

    public async Task<T> InvokeAsync<T>(
        string point,
        Func<Task<T>> operation)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(point);
        ArgumentNullException.ThrowIfNull(operation);
        var after = Begin(point);
        var result = await operation().ConfigureAwait(false);
        End(point, after);
        return result;
    }

    private bool Begin(string point)
    {
        var call = Interlocked.Increment(ref callCount);
        if (!Enabled
            || crashCount >= budget
            || call != nextCall)
        {
            return false;
        }

        var after = random.NextUInt64() % 2 == 1;
        crashCount++;
        nextCall += 2 + (long)(random.NextUInt64() % 45);
        if (!after)
        {
            Crash(point, "before");
        }

        return after;
    }

    private void End(string point, bool crashAfter)
    {
        if (crashAfter)
        {
            Crash(point, "after");
        }
    }

    private void Crash(string point, string phase)
    {
        var description = $"{point}:{phase}";
        trace.Add(
            Tick,
            DateTimeOffset.UnixEpoch,
            "crash",
            description);
        throw new SimulatedCrash(description);
    }
}

public sealed class FuzzClock : Rise.Core.Ports.IClock
{
    private readonly Rise.Core.Ports.IClock inner;
    private readonly FuzzCrashInjector crashes;

    public FuzzClock(
        Rise.Core.Ports.IClock inner,
        FuzzCrashInjector crashes)
    {
        this.inner = inner;
        this.crashes = crashes;
    }

    public Task<DateTimeOffset> GetUtcNowAsync(
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IClock.GetUtcNowAsync",
            () => inner.GetUtcNowAsync(cancellationToken));
}

public sealed class FuzzSeatStore : ISeatStore
{
    private readonly ISeatStore inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;

    public FuzzSeatStore(
        ISeatStore inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
    }

    public Task<ReconcileExamState?> LoadExamAsync(
        string examId,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "ISeatStore.LoadExamAsync",
            () => inner.LoadExamAsync(
                examId,
                cancellationToken));

    public Task<IReadOnlyList<Seat>> GetDueSeatsAsync(
        string examId,
        DateTimeOffset utcNow,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "ISeatStore.GetDueSeatsAsync",
            () => inner.GetDueSeatsAsync(
                examId,
                utcNow,
                cancellationToken));

    public Task<SeatClaimResult> TryReplaceSeatAsync(
        string examId,
        long expectedVersion,
        Seat replacement,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "ISeatStore.TryReplaceSeatAsync",
            async () =>
            {
                var result = await inner.TryReplaceSeatAsync(
                    examId,
                    expectedVersion,
                    replacement,
                    cancellationToken)
                    .ConfigureAwait(false);
                if (result.Status == SeatClaimStatus.Succeeded)
                {
                    faults.RecordStoredSeat(replacement);
                }

                return result;
            });

    public Task SaveDecisionStateAsync(
        string examId,
        IReadOnlyCollection<PoolKey> blockedPools,
        IReadOnlyCollection<ReconcileBatchRelease> batchReleases,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "ISeatStore.SaveDecisionStateAsync",
            () => inner.SaveDecisionStateAsync(
                examId,
                blockedPools,
                batchReleases,
                cancellationToken));
}

public sealed class FuzzComputeGateway : IComputeGateway
{
    private readonly SimulatedAzure inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;
    private readonly IReadOnlyList<PoolCapacityAnswer> pools;

    public FuzzComputeGateway(
        SimulatedAzure inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults,
        IReadOnlyList<PoolCapacityAnswer> pools)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
        this.pools = pools;
    }

    public Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IComputeGateway.CreateAsync",
            () => CreateFaultedAsync(
                request,
                cancellationToken));

    public Task<PortCallResult<IReadOnlyList<VmObservation>>>
        ObserveAsync(
            ObserveVmsRequest request,
            CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IComputeGateway.ObserveAsync",
            () => ObserveFaultedAsync(
                request,
                cancellationToken));

    public Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
        ObserveOperationRequest request,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IComputeGateway.ObserveOperationAsync",
            () => OperationFaultedAsync(
                request,
                cancellationToken));

    public Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IComputeGateway.DeleteSeatAsync",
            () => DeleteFaultedAsync(
                request,
                cancellationToken));

    public Task<PortCallResult<ComputeOperationResult>>
        DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "IComputeGateway.DeleteResourceGroupAsync",
            () => ResourceGroupFaultedAsync(
                request,
                cancellationToken));

    private async Task<PortCallResult<ComputeOperationResult>>
        CreateFaultedAsync(
            CreateSeatRequest request,
            CancellationToken cancellationToken)
    {
        var outcome = faults.Choose(
            FuzzCallKind.ComputeCreate,
            request.Seat.Pool);
        faults.AdvanceFor(outcome);
        if (outcome == FuzzFaultKind.LateSuccessTimeout)
        {
            var accepted = await inner
                .CreateAsync(request, cancellationToken)
                .ConfigureAwait(false);
            if (accepted.Succeeded)
            {
                faults.RecordSuccessfulCreate(request.Seat.Pool);
                return Failure<ComputeOperationResult>(
                    "OperationTimeout",
                    504,
                    "The operation response timed out; its VM may complete "
                    + "later.",
                    accepted.CallCosts,
                    TimeSpan.FromSeconds(10));
            }

            return accepted;
        }

        if (outcome == FuzzFaultKind.None
            || outcome == FuzzFaultKind.Slow)
        {
            var accepted = await inner
                .CreateAsync(request, cancellationToken)
                .ConfigureAwait(false);
            if (accepted.Succeeded)
            {
                faults.RecordSuccessfulCreate(request.Seat.Pool);
            }

            return accepted;
        }

        return FailureFor<ComputeOperationResult>(
            outcome,
            request.Seat.Pool,
            request.Seat.Pool.VmSize,
            request.Seat.Resources.VmName,
            CreateCosts());
    }

    private async Task<PortCallResult<IReadOnlyList<VmObservation>>>
        ObserveFaultedAsync(
            ObserveVmsRequest request,
            CancellationToken cancellationToken)
    {
        var pool = FindPool(
            request.SubscriptionId,
            request.Region);
        var outcome = faults.Choose(
            FuzzCallKind.ComputeObserve,
            pool);
        faults.AdvanceFor(outcome);
        if (outcome == FuzzFaultKind.Throttle
            || outcome == FuzzFaultKind.ServerError)
        {
            return FailureFor<IReadOnlyList<VmObservation>>(
                outcome,
                pool,
                pool?.VmSize ?? "Standard_D4s_v5",
                request.ExamId,
                ObserveCosts());
        }

        return await inner
            .ObserveAsync(request, cancellationToken)
            .ConfigureAwait(false);
    }

    private async Task<PortCallResult<VmObservation?>>
        OperationFaultedAsync(
            ObserveOperationRequest request,
            CancellationToken cancellationToken)
    {
        var outcome = faults.Choose(
            FuzzCallKind.ComputeOperationObserve,
            request.Seat.Pool);
        faults.AdvanceFor(outcome);
        if (outcome == FuzzFaultKind.Throttle
            || outcome == FuzzFaultKind.ServerError)
        {
            return FailureFor<VmObservation?>(
                outcome,
                request.Seat.Pool,
                request.Seat.Pool.VmSize,
                request.Seat.Resources.VmName,
                [
                    new(
                        GovernorCallKind.ComputeOperationRead,
                        1),
                ]);
        }

        return await inner
            .ObserveOperationAsync(
                request,
                cancellationToken)
            .ConfigureAwait(false);
    }

    private async Task<PortCallResult<bool>> DeleteFaultedAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken)
    {
        var pool = request.Resources.Pool
            ?? request.Seat.Pool;
        var outcome = faults.Choose(
            FuzzCallKind.ComputeDelete,
            pool);
        faults.AdvanceFor(outcome);
        if (outcome == FuzzFaultKind.Throttle
            || outcome == FuzzFaultKind.ServerError)
        {
            return FailureFor<bool>(
                outcome,
                pool,
                pool.VmSize,
                request.Resources.VmName,
                DeleteCosts());
        }

        return await inner
            .DeleteSeatAsync(request, cancellationToken)
            .ConfigureAwait(false);
    }

    private async Task<PortCallResult<ComputeOperationResult>>
        ResourceGroupFaultedAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        var outcome = faults.Choose(
            FuzzCallKind.ComputeDelete,
            request.Pool);
        faults.AdvanceFor(outcome);
        if (outcome == FuzzFaultKind.Throttle
            || outcome == FuzzFaultKind.ServerError)
        {
            return FailureFor<ComputeOperationResult>(
                outcome,
                request.Pool,
                request.Pool.VmSize,
                request.ResourceGroupName,
                [
                    new(GovernorCallKind.ArmDelete, 1),
                ]);
        }

        return await inner
            .DeleteResourceGroupAsync(
                request,
                cancellationToken)
            .ConfigureAwait(false);
    }

    private PoolKey? FindPool(
        string subscriptionId,
        string region) =>
        pools.FirstOrDefault(pool =>
            pool.Key.SubscriptionId == subscriptionId
            && pool.Key.Region == region)?.Key;

    private static PortCallResult<T> FailureFor<T>(
        FuzzFaultKind kind,
        PoolKey? pool,
        string vmSize,
        string resourceName,
        IReadOnlyCollection<GovernorCallCost> costs)
    {
        var key = pool ?? new PoolKey(
            "00000000-0000-0000-0000-000000000000",
            "westeurope",
            "1",
            vmSize);
        var error = kind switch
        {
            FuzzFaultKind.Throttle =>
                new SimulatedAzureError(
                    "SubscriptionRequestsThrottled",
                    429,
                    "The subscription has reached the Azure request limit."),
            FuzzFaultKind.ServerError =>
                new SimulatedAzureError(
                    "InternalServerError",
                    500,
                    "The Azure control plane returned HTTP 500."),
            FuzzFaultKind.QuotaExhausted =>
                SimulatedAzureErrors.QuotaExceeded(key.Region),
            FuzzFaultKind.SkuNotAvailable =>
                SimulatedAzureErrors.SkuNotAvailable(
                    key.Region,
                    vmSize),
            FuzzFaultKind.PolicyDenied =>
                SimulatedAzureErrors.RequestDisallowedByPolicy(
                    resourceName),
            FuzzFaultKind.AllocationFailed =>
                SimulatedAzureErrors.AllocationFailed(),
            FuzzFaultKind.ZonalAllocationFailed =>
                SimulatedAzureErrors.ZonalAllocationFailed(),
            _ => throw new ArgumentOutOfRangeException(nameof(kind)),
        };
        TimeSpan? retryAfter = kind == FuzzFaultKind.Throttle
            ? TimeSpan.FromSeconds(15)
            : kind == FuzzFaultKind.ServerError
                ? TimeSpan.FromSeconds(5)
                : null;
        return Failure<T>(
            error.Code,
            error.Status,
            error.Message,
            costs,
            retryAfter);
    }

    private static PortCallResult<T> Failure<T>(
        string code,
        int status,
        string message,
        IReadOnlyCollection<GovernorCallCost> costs,
        TimeSpan? retryAfter = null) =>
        new(
            false,
            azureErrorCode: code,
            azureErrorMessage: message,
            httpStatus: status,
            retryAfter: retryAfter,
            remainingArmWriteCalls:
                status == 409 ? 799 : null,
            callCosts: costs);

    private static GovernorCallCost[] CreateCosts() =>
    [
        new(GovernorCallKind.ArmWrite, 7),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputePutVm, 1),
        new(GovernorCallKind.ComputeUpdateVm, 4),
    ];

    private static GovernorCallCost[] ObserveCosts() =>
    [
        new(GovernorCallKind.ArmRead, 1),
        new(GovernorCallKind.ComputeHighCostGet, 1),
    ];

    private static GovernorCallCost[] DeleteCosts() =>
    [
        new(GovernorCallKind.ArmDelete, 1),
        new(GovernorCallKind.NetworkWriteOrDelete, 1),
        new(GovernorCallKind.ComputeDeleteVm, 1),
    ];
}

public sealed class FuzzCapacityProvider : ICapacityProvider
{
    private readonly SimulatedAzure inner;
    private readonly FuzzCrashInjector crashes;
    private readonly FuzzFaultController faults;
    private readonly IReadOnlyList<PoolCapacityAnswer> pools;

    public FuzzCapacityProvider(
        SimulatedAzure inner,
        FuzzCrashInjector crashes,
        FuzzFaultController faults,
        IReadOnlyList<PoolCapacityAnswer> pools)
    {
        this.inner = inner;
        this.crashes = crashes;
        this.faults = faults;
        this.pools = pools;
    }

    public Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>> GetAsync(
        CapacityRequest request,
        CancellationToken cancellationToken) =>
        crashes.InvokeAsync(
            "ICapacityProvider.GetAsync",
            () => GetFaultedAsync(
                request,
                cancellationToken));

    private async Task<PortCallResult<IReadOnlyList<PoolCapacityAnswer>>>
        GetFaultedAsync(
            CapacityRequest request,
            CancellationToken cancellationToken)
    {
        var pool = pools.FirstOrDefault()?.Key;
        var outcome = faults.Choose(
            FuzzCallKind.CapacityGet,
            pool);
        faults.AdvanceFor(outcome);
        if (outcome is FuzzFaultKind.Throttle
            or FuzzFaultKind.ServerError)
        {
            var code = outcome == FuzzFaultKind.Throttle
                ? "SubscriptionRequestsThrottled"
                : "InternalServerError";
            return new PortCallResult<
                IReadOnlyList<PoolCapacityAnswer>>(
                false,
                azureErrorCode: code,
                azureErrorMessage: code,
                httpStatus:
                    outcome == FuzzFaultKind.Throttle
                        ? 429
                        : 500,
                retryAfter:
                    outcome == FuzzFaultKind.Throttle
                        ? TimeSpan.FromSeconds(15)
                        : TimeSpan.FromSeconds(5),
                callCosts:
                [
                    new(GovernorCallKind.ArmRead, 1),
                ]);
        }

        var response = await inner
            .GetAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (!response.Succeeded
            || response.Value is null)
        {
            return response;
        }

        return new PortCallResult<
            IReadOnlyList<PoolCapacityAnswer>>(
            true,
            faults.ApplyCapacityDynamics(response.Value),
            httpStatus: response.HttpStatus,
            remainingArmReadCalls:
                response.RemainingArmReadCalls,
            callCosts: response.CallCosts);
    }
}
