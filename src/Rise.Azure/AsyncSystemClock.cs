using Rise.Core.Ports;

namespace Rise.Azure;

public sealed class AsyncSystemClock : IClock
{
    public Task<DateTimeOffset> GetUtcNowAsync(
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult(DateTimeOffset.UtcNow);
    }
}
