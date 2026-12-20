namespace Rise.Runner;

public sealed class CleanupGuard
{
    private readonly TimeSpan timeout;

    public CleanupGuard(
        TimeSpan? timeout = null)
    {
        this.timeout = timeout
            ?? TimeSpan.FromMinutes(
                RunnerSafetyPolicy.CleanupBudgetMinutes);
        if (this.timeout <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(timeout));
        }
    }

    public TimeSpan Timeout => timeout;

    public async Task ExecuteAsync(
        Func<CancellationToken, Task> work,
        Func<CancellationToken, Task> cleanup,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(work);
        ArgumentNullException.ThrowIfNull(cleanup);
        Exception? failure = null;
        using var workCancellation =
            CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken);
        try
        {
            await work(workCancellation.Token).ConfigureAwait(false);
        }
        catch (Exception exception)
        {
            failure = exception;
        }

        // Cleanup deliberately starts with a fresh timeout and is not linked
        // to the work/watchdog cancellation.
        using var cleanupCancellation =
            new CancellationTokenSource(timeout);
        try
        {
            await cleanup(cleanupCancellation.Token)
                .ConfigureAwait(false);
        }
        catch (Exception cleanupException)
        {
            if (failure is null)
            {
                throw;
            }

            throw new AggregateException(
                "De run en de verplichte cleanup zijn beide mislukt.",
                failure,
                cleanupException);
        }

        if (failure is not null)
        {
            System.Runtime.ExceptionServices
                .ExceptionDispatchInfo.Capture(failure)
                .Throw();
        }
    }
}
