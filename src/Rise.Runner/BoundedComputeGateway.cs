using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Runner;

public sealed class BoundedComputeGateway :
    IComputeGateway,
    IResourceGroupCleanupGateway
{
    private readonly IComputeGateway inner;
    private readonly string subscriptionId;
    private readonly string resourceGroupPrefix;
    private readonly Action<string>? phaseSink;
    private readonly Action<PoolKey, string?, string?>? failureObserver;
    private readonly HashSet<string> issuedVmNames =
        new(StringComparer.Ordinal);
    private readonly SemaphoreSlim gate = new(1, 1);

    public BoundedComputeGateway(
        IComputeGateway inner,
        string subscriptionId,
        string resourceGroupPrefix,
        Action<string>? phaseSink = null,
        Action<PoolKey, string?, string?>? failureObserver = null)
    {
        this.inner = inner
            ?? throw new ArgumentNullException(nameof(inner));
        this.subscriptionId = RunnerSafetyPolicy
            .NormalizeSubscriptionId(subscriptionId);
        this.resourceGroupPrefix = resourceGroupPrefix;
        this.phaseSink = phaseSink;
        this.failureObserver = failureObserver;
    }

    public async Task<PortCallResult<ComputeOperationResult>> CreateAsync(
        CreateSeatRequest request,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(request);
        EnsureAllowed(request.Seat);
        phaseSink?.Invoke(
            $"Seat {request.Seat.SeatNumber}: NIC/VM-aanmaak starten in {request.Seat.Pool.Region}.");
        await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            if (!issuedVmNames.Contains(request.Seat.Resources.VmName)
                && issuedVmNames.Count
                    >= RunnerSafetyPolicy.MaximumVmsPerRun)
            {
                throw new RunnerSafetyException(
                    "MaximumVmsPerRun",
                    $"De run overschrijdt de harde grens van {RunnerSafetyPolicy.MaximumVmsPerRun} VM's in totaal.");
            }

            issuedVmNames.Add(request.Seat.Resources.VmName);
        }
        finally
        {
            gate.Release();
        }

        var result = await inner
            .CreateAsync(request, cancellationToken)
            .ConfigureAwait(false);
        if (!result.Succeeded)
        {
            failureObserver?.Invoke(
                request.Seat.Pool,
                result.AzureErrorCode,
                result.AzureErrorMessage);
        }

        return result;
    }

    public Task<PortCallResult<IReadOnlyList<VmObservation>>> ObserveAsync(
        ObserveVmsRequest request,
        CancellationToken cancellationToken)
    {
        if (!request.SubscriptionId.Equals(
            subscriptionId,
            StringComparison.OrdinalIgnoreCase))
        {
            throw new RunnerSafetyException(
                "SubscriptionScope",
                "De gateway weigert lijstobservaties buiten de config-subscription.");
        }

        phaseSink?.Invoke(
            $"VM-waarneming starten: {request.Region}, {request.VmNames.Count} namen.");
        return inner.ObserveAsync(request, cancellationToken);
    }

    public Task<PortCallResult<VmObservation?>> ObserveOperationAsync(
        ObserveOperationRequest request,
        CancellationToken cancellationToken)
    {
        EnsureAllowed(request.Seat);
        return ObserveOperationAndInvalidateAsync(
            request,
            cancellationToken);
    }

    private async Task<PortCallResult<VmObservation?>>
        ObserveOperationAndInvalidateAsync(
            ObserveOperationRequest request,
            CancellationToken cancellationToken)
    {
        var result = await inner
            .ObserveOperationAsync(
                request,
                cancellationToken)
            .ConfigureAwait(false);
        if (!result.Succeeded)
        {
            failureObserver?.Invoke(
                request.Seat.Pool,
                result.AzureErrorCode,
                result.AzureErrorMessage);
        }
        else if (result.Value?.Error is { } error)
        {
            failureObserver?.Invoke(
                request.Seat.Pool,
                error.Code,
                error.Message);
        }

        return result;
    }

    public Task<PortCallResult<bool>> DeleteSeatAsync(
        DeleteSeatRequest request,
        CancellationToken cancellationToken)
    {
        EnsureAllowed(request.Seat);
        return inner.DeleteSeatAsync(request, cancellationToken);
    }

    public Task<PortCallResult<ComputeOperationResult>>
        DeleteResourceGroupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(
            request.ResourceGroupName);
        if (!request.ResourceGroupName.StartsWith(
            resourceGroupPrefix,
            StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "ResourceGroupScope",
                "De runner weigert cleanup buiten de eigen resource group prefix.");
        }

        EnsureAllowed(request.Pool);
        return inner.DeleteResourceGroupAsync(
            request,
            cancellationToken);
    }

    public Task<ResourceGroupCleanupResult>
        DeleteResourceGroupForCleanupAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(
            request.ResourceGroupName);
        if (!request.ResourceGroupName.StartsWith(
            resourceGroupPrefix,
            StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "ResourceGroupScope",
                "De runner weigert cleanup buiten de eigen resource group prefix.");
        }

        EnsureAllowed(request.Pool);
        if (inner is IResourceGroupCleanupGateway cleanup)
        {
            return cleanup.DeleteResourceGroupForCleanupAsync(
                request,
                cancellationToken);
        }

        return DeleteResourceGroupFallbackAsync(
            request,
            cancellationToken);
    }

    private async Task<ResourceGroupCleanupResult>
        DeleteResourceGroupFallbackAsync(
            DeleteResourceGroupRequest request,
            CancellationToken cancellationToken)
    {
        var response = await inner
            .DeleteResourceGroupAsync(
                request,
                cancellationToken)
            .ConfigureAwait(false);
        return new ResourceGroupCleanupResult(
            request.ResourceGroupName,
            response.Succeeded
                && response.Value is not null
                ? ResourceGroupCleanupState.DeletedConfirmed
                : ResourceGroupCleanupState.DeleteNotAccepted,
            response.HttpStatus,
            response.AzureErrorCode,
            response.AzureErrorMessage,
            response.Succeeded);
    }

    private void EnsureAllowed(Seat seat)
    {
        EnsureAllowed(seat.Pool);
        if (!RunnerSafetyPolicy.AllowedVmSizes.Contains(
            seat.Pool.VmSize))
        {
            throw new RunnerSafetyException(
                "AllowedVmSize",
                $"De gateway weigert VM-maat '{seat.Pool.VmSize}'.");
        }
    }

    private void EnsureAllowed(PoolKey pool)
    {
        if (!pool.SubscriptionId.Equals(
            subscriptionId,
            StringComparison.Ordinal))
        {
            throw new RunnerSafetyException(
                "SubscriptionScope",
                "De gateway weigert een andere subscription dan de config.");
        }
    }
}
