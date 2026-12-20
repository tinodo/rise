using Rise.Azure;
using Rise.Core.Ports;

namespace Rise.Runner;

public static class ResourceGroupCleanupBatch
{
    public static async Task<
        IReadOnlyList<ResourceGroupCleanupResult>> DeleteAllAsync(
            IEnumerable<DeleteResourceGroupRequest> requests,
            Func<
                DeleteResourceGroupRequest,
                CancellationToken,
                Task<ResourceGroupCleanupResult>> delete,
            CancellationToken cancellationToken,
            TimeSpan? perGroupTimeout = null)
    {
        ArgumentNullException.ThrowIfNull(requests);
        ArgumentNullException.ThrowIfNull(delete);
        var tasks = requests
            .OrderBy(
                request => request.ResourceGroupName,
                StringComparer.Ordinal)
            .Select(request =>
                DeleteOneAsync(
                    request,
                    delete,
                    cancellationToken,
                    perGroupTimeout
                        ?? TimeSpan.FromMinutes(20)))
            .ToArray();
        return (await Task.WhenAll(tasks)
            .ConfigureAwait(false))
            .OrderBy(
                result => result.ResourceGroupName,
                StringComparer.Ordinal)
            .ToArray();
    }

    private static async Task<ResourceGroupCleanupResult>
        DeleteOneAsync(
            DeleteResourceGroupRequest request,
            Func<
                DeleteResourceGroupRequest,
                CancellationToken,
                Task<ResourceGroupCleanupResult>> delete,
            CancellationToken cancellationToken,
            TimeSpan timeout)
    {
        using var groupCancellation =
            CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken);
        groupCancellation.CancelAfter(timeout);
        try
        {
            return await delete(
                request,
                groupCancellation.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
            when (groupCancellation.IsCancellationRequested)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteNotAccepted,
                null,
                "CancellationBeforeConfirmation",
                "Cleanup is geannuleerd vóór bevestiging van een geaccepteerde DELETE.");
        }
        catch (Exception exception)
        {
            return new ResourceGroupCleanupResult(
                request.ResourceGroupName,
                ResourceGroupCleanupState.DeleteNotAccepted,
                null,
                exception is ArmAuthenticationException auth
                    ? auth.Code
                    : null,
                $"DELETE niet bevestigd: {exception.Message}");
        }
    }
}
