using System.Text.Json;
using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Azure;
using Rise.Core;
using Rise.Core.Ports;
using Rise.Runner;

namespace Rise.Azure.Tests;

[TestClass]
public sealed class ResourceGroupCleanupTests
{
    private const string SubscriptionId =
        "00000000-0000-0000-0000-000000000001";

    [TestMethod]
    public async Task CleanupGuard_WatchdogCancellationDoesNotCancelCleanup()
    {
        var guard = new CleanupGuard(
            TimeSpan.FromSeconds(2));
        using var watchdog = new CancellationTokenSource();
        var cleanupObserved = false;

        await Assert.ThrowsAsync<OperationCanceledException>(
            () => guard.ExecuteAsync(
                async token =>
                {
                    watchdog.Cancel();
                    await Task.Delay(
                        Timeout.InfiniteTimeSpan,
                        token);
                },
                async token =>
                {
                    Assert.IsFalse(
                        token.IsCancellationRequested);
                    await Task.Yield();
                    Assert.IsFalse(
                        token.IsCancellationRequested);
                    cleanupObserved = true;
                },
                watchdog.Token));

        Assert.IsTrue(cleanupObserved);
    }

    [TestMethod]
    public async Task DeleteAllAsync_DeletesResourceGroupsInParallel()
    {
        var requests = new[]
        {
            Request("rg-riseproof-a"),
            Request("rg-riseproof-b"),
        };
        var started = new HashSet<string>(
            StringComparer.Ordinal);
        var release = new TaskCompletionSource(
            TaskCreationOptions
                .RunContinuationsAsynchronously);
        var bothStarted = new TaskCompletionSource(
            TaskCreationOptions
                .RunContinuationsAsynchronously);
        var sync = new object();
        var operation = ResourceGroupCleanupBatch.DeleteAllAsync(
            requests,
            async (request, _) =>
            {
                lock (sync)
                {
                    started.Add(
                        request.ResourceGroupName);
                    if (started.Count == 2)
                    {
                        bothStarted.TrySetResult();
                    }
                }

                await release.Task;
                return new ResourceGroupCleanupResult(
                    request.ResourceGroupName,
                    ResourceGroupCleanupState.DeletedConfirmed,
                    404);
            },
            CancellationToken.None);

        await bothStarted.Task.WaitAsync(
            TimeSpan.FromSeconds(2));
        Assert.AreEqual(2, started.Count);
        release.TrySetResult();
        var results = await operation;
        Assert.IsTrue(results.All(
            result => result.State
                == ResourceGroupCleanupState.DeletedConfirmed));
    }

    [TestMethod]
    public async Task Report_DistinguishesAllThreeCleanupStates()
    {
        var cleanup = new[]
        {
            new ResourceGroupCleanupReport(
                "rg-riseproof-confirmed",
                ResourceGroupCleanupState
                    .DeletedConfirmed
                    .ToString(),
                true,
                404,
                null,
                "verwijdering bevestigd"),
            new ResourceGroupCleanupReport(
                "rg-riseproof-pending",
                ResourceGroupCleanupState
                    .DeleteAcceptedPending
                    .ToString(),
                true,
                202,
                "DeleteAcceptedPending",
                "verwijdering loopt nog in Azure; controleer met az group list"),
            new ResourceGroupCleanupReport(
                "rg-riseproof-rejected",
                ResourceGroupCleanupState
                    .DeleteNotAccepted
                    .ToString(),
                false,
                409,
                "ScopeLocked",
                "DELETE niet geaccepteerd; handmatig opruimen"),
        };
        var report = RunReportWriter.Build(
            "cleanup-statuses",
            DateTimeOffset.UnixEpoch,
            DateTimeOffset.UnixEpoch,
            null,
            0,
            "DeleteAcceptedPending",
            "cleanup voltooid met restanten",
            null,
            [],
            new AzureRunLedger(),
            cleanup.Select(item =>
                item.ResourceGroupName),
            "controleer restanten",
            cleanup);
        var directory = Path.Combine(
            AppContext.BaseDirectory,
            "cleanup-report-test");
        if (Directory.Exists(directory))
        {
            Directory.Delete(directory, true);
        }
        try
        {
            await RunReportWriter.WriteAsync(
                report,
                directory);
            var json = await File.ReadAllTextAsync(
                Path.Combine(
                    directory,
                    "cleanup-statuses-report.json"));
            using var document = JsonDocument.Parse(json);
            var states = document.RootElement
                .GetProperty("resourceGroupCleanup")
                .EnumerateArray()
                .Select(item =>
                    item.GetProperty("state").GetString())
                .ToArray();
            CollectionAssert.AreEquivalent(
                new[]
                {
                    "DeletedConfirmed",
                    "DeleteAcceptedPending",
                    "DeleteNotAccepted",
                },
                states);
            var text = await File.ReadAllTextAsync(
                Path.Combine(
                    directory,
                    "cleanup-statuses-report.txt"));
            StringAssert.Contains(
                text,
                "rg-riseproof-pending: DeleteAcceptedPending (HTTP 202)");
            StringAssert.Contains(
                text,
                "verwijdering loopt nog in Azure");
        }
        finally
        {
            if (Directory.Exists(directory))
            {
                Directory.Delete(directory, true);
            }
        }
    }

    private static DeleteResourceGroupRequest Request(
        string resourceGroup) =>
        new(
            "exam-one",
            new PoolKey(
                SubscriptionId,
                "westeurope",
                "1",
                "Standard_B1s"),
            resourceGroup);
}
