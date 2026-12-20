namespace Rise.Runner;

public static class RunWatchdog
{
    public static async Task ExecuteAsync(
        Func<CancellationToken, Task> work,
        TimeSpan timeout,
        Func<TimeSpan, CancellationToken, Task>? delay = null,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(work);
        if (timeout <= TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(timeout));
        }

        delay ??= Task.Delay;
        using var workCancellation =
            CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken);
        using var delayCancellation =
            CancellationTokenSource.CreateLinkedTokenSource(
                cancellationToken);
        var workTask = work(workCancellation.Token);
        var timeoutTask = delay(
            timeout,
            delayCancellation.Token);
        var completed = await Task
            .WhenAny(workTask, timeoutTask)
            .ConfigureAwait(false);
        if (completed == timeoutTask)
        {
            if (cancellationToken.IsCancellationRequested)
            {
                workCancellation.Cancel();
                await ObserveAsync(workTask).ConfigureAwait(false);
                cancellationToken.ThrowIfCancellationRequested();
            }

            workCancellation.Cancel();
            await ObserveAsync(workTask).ConfigureAwait(false);
            throw new TimeoutException(
                $"De run-watchdog overschreed {timeout.TotalMinutes:0.###} minuten (maxMinutes + 3).");
        }

        delayCancellation.Cancel();
        await workTask.ConfigureAwait(false);
    }

    private static async Task ObserveAsync(Task task)
    {
        try
        {
            await task.ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
        }
    }
}
