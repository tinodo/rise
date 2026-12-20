using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

public enum ResourceGroupCleanupState
{
    DeletedConfirmed,
    DeleteAcceptedPending,
    DeleteNotAccepted,
}

public sealed record ResourceGroupCleanupResult(
    string ResourceGroupName,
    ResourceGroupCleanupState State,
    int? HttpStatus,
    string? AzureErrorCode = null,
    string? AzureErrorMessage = null,
    bool AcceptedByAzure = false);

public interface IResourceGroupCleanupGateway
{
    Task<ResourceGroupCleanupResult> DeleteResourceGroupForCleanupAsync(
        DeleteResourceGroupRequest request,
        CancellationToken cancellationToken);
}
