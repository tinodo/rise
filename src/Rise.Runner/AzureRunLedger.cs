using System.Collections.Concurrent;
using Rise.Azure;

namespace Rise.Runner;

public sealed record AzureRunLedgerEntry(
    string Kind,
    string Method,
    string Uri,
    DateTimeOffset StartedAtUtc,
    DateTimeOffset CompletedAtUtc,
    TimeSpan Duration,
    int StatusCode,
    string? RequestId,
    string? CorrelationRequestId,
    long? RemainingArmReadCalls,
    long? RemainingArmWriteCalls,
    long? RemainingArmDeleteCalls,
    string? RemainingGlobalWriteCalls,
    string? RemainingResourceCalls,
    string? ErrorCode,
    string? ErrorMessage);

public sealed class AzureRunLedger
{
    private readonly ConcurrentQueue<AzureRunLedgerEntry> entries = new();

    public void Record(ArmHttpEvidence evidence)
    {
        ArgumentNullException.ThrowIfNull(evidence);
        entries.Enqueue(new AzureRunLedgerEntry(
            Classify(evidence.RequestUri),
            evidence.Method.Method,
            evidence.RequestUri,
            evidence.StartedAtUtc,
            evidence.CompletedAtUtc,
            evidence.Duration,
            evidence.StatusCode,
            evidence.RequestId,
            evidence.CorrelationRequestId,
            evidence.RemainingSubscriptionReads,
            evidence.RemainingSubscriptionWrites,
            evidence.RemainingSubscriptionDeletes,
            evidence.RemainingGlobalWrites,
            evidence.RemainingResources,
            evidence.ErrorCode,
            evidence.ErrorMessage));
    }

    public IReadOnlyList<AzureRunLedgerEntry> Snapshot() =>
        entries
            .OrderBy(entry => entry.CompletedAtUtc)
            .ThenBy(entry => entry.Kind, StringComparer.Ordinal)
            .ThenBy(entry => entry.Uri, StringComparer.Ordinal)
            .ToArray();

    public IReadOnlyList<ExternalResourceLedgerEntry> Resources(
        bool resourceGroupCleanupConfirmed = false) =>
        Snapshot()
            .Where(entry =>
                entry.Method.Equals("PUT", StringComparison.OrdinalIgnoreCase)
                && entry.StatusCode is >= 200 and <= 299)
            .GroupBy(entry => entry.Uri, StringComparer.Ordinal)
            .Select(group => new ExternalResourceLedgerEntry(
                group.Key,
                group.OrderByDescending(
                    entry => entry.CompletedAtUtc).First().Kind,
                group.Min(entry => entry.CompletedAtUtc),
                resourceGroupCleanupConfirmed
                || Snapshot()
                    .Any(entry =>
                        entry.Method.Equals(
                            "DELETE",
                            StringComparison.OrdinalIgnoreCase)
                        && entry.Uri.Equals(
                            group.Key,
                            StringComparison.Ordinal)
                        && entry.StatusCode is 204 or 200
                            or 404)))
            .OrderBy(entry => entry.Uri, StringComparer.Ordinal)
            .ToArray();

    public IReadOnlyDictionary<string, int> CountsByKind() =>
        Snapshot()
            .GroupBy(entry => entry.Kind, StringComparer.Ordinal)
            .ToDictionary(
                group => group.Key,
                group => group.Count(),
                StringComparer.Ordinal)
            .OrderBy(pair => pair.Key, StringComparer.Ordinal)
            .ToDictionary(StringComparer.Ordinal);

    private static string Classify(string uri)
    {
        if (uri.Contains(
            "/providers/Microsoft.Authorization/policyAssignments/",
            StringComparison.OrdinalIgnoreCase))
        {
            return "PolicyAssignment";
        }

        if (uri.Contains(
            "/runCommands/",
            StringComparison.OrdinalIgnoreCase))
        {
            return "RunCommand";
        }

        if (uri.Contains(
            "/networkInterfaces/",
            StringComparison.OrdinalIgnoreCase))
        {
            return "NetworkInterface";
        }

        if (uri.Contains(
            "/virtualNetworks/",
            StringComparison.OrdinalIgnoreCase))
        {
            return "VirtualNetwork";
        }

        if (uri.Contains(
                "/virtualMachines/",
                StringComparison.OrdinalIgnoreCase)
            || uri.Contains(
                "/virtualMachines?",
                StringComparison.OrdinalIgnoreCase))
        {
            return "VirtualMachine";
        }

        if (uri.Contains(
            "/Microsoft.Compute/locations/",
            StringComparison.OrdinalIgnoreCase)
            && uri.Contains(
                "/usages",
                StringComparison.OrdinalIgnoreCase))
        {
            return "ComputeUsage";
        }

        if (uri.Contains(
            "/Microsoft.Compute/skus",
            StringComparison.OrdinalIgnoreCase))
        {
            return "ComputeSku";
        }

        if (uri.Contains(
            "prices.azure.com",
            StringComparison.OrdinalIgnoreCase))
        {
            return "RetailPrice";
        }

        if (uri.Contains(
            "/resourceGroups/",
            StringComparison.OrdinalIgnoreCase)
            && !uri.Contains(
                "/providers/",
                StringComparison.OrdinalIgnoreCase))
        {
            return "ResourceGroup";
        }

        if (uri.Contains(
            "/operations/",
            StringComparison.OrdinalIgnoreCase))
        {
            return "Operation";
        }

        return "Other";
    }
}

public sealed record ExternalResourceLedgerEntry(
    string Uri,
    string Kind,
    DateTimeOffset CreatedAtUtc,
    bool CleanupConfirmed);
