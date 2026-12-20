using Rise.Core.Ports;

namespace Rise.Core.Runtime;

/// <summary>
/// Virtuele UTC-klok die uitsluitend door de test of simulator vooruitgaat.
/// </summary>
public sealed class VirtualClock : Rise.Core.Ports.IClock, Rise.Core.IClock
{
    private readonly object sync = new();
    private DateTimeOffset utcNow;

    public VirtualClock(DateTimeOffset utcNow)
    {
        if (utcNow.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The virtual clock must start in UTC.",
                nameof(utcNow));
        }

        this.utcNow = utcNow;
    }

    /// <summary>
    /// Huidige monotone UTC-tijd voor de oudere synchrone governorpoort.
    /// </summary>
    public DateTimeOffset UtcNow
    {
        get
        {
            lock (sync)
            {
                return utcNow;
            }
        }
    }

    /// <summary>
    /// Geeft de huidige tijd asynchroon terug.
    /// </summary>
    public Task<DateTimeOffset> GetUtcNowAsync(
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult(UtcNow);
    }

    /// <summary>
    /// Zet de klok exact op een latere UTC-tijd; teruglopen is verboden.
    /// </summary>
    public void AdvanceTo(DateTimeOffset utc)
    {
        if (utc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The virtual clock must advance in UTC.",
                nameof(utc));
        }

        lock (sync)
        {
            if (utc < utcNow)
            {
                throw new ArgumentOutOfRangeException(
                    nameof(utc),
                    "The virtual clock cannot move backwards.");
            }

            utcNow = utc;
        }
    }

    /// <summary>
    /// Verplaatst de klok vooruit met de opgegeven niet-negatieve duur.
    /// </summary>
    public void Advance(TimeSpan duration)
    {
        if (duration < TimeSpan.Zero)
        {
            throw new ArgumentOutOfRangeException(nameof(duration));
        }

        lock (sync)
        {
            utcNow = utcNow.Add(duration);
        }
    }
}
