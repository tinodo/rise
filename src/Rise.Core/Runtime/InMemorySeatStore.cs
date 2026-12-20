using Rise.Core.Ports;

namespace Rise.Core.Runtime;

/// <summary>
/// Thread-safe testopslag met echte voorwaardelijke <c>Version</c>-updates.
/// </summary>
public sealed class InMemorySeatStore : ISeatStore
{
    private readonly object sync = new();
    private readonly Dictionary<string, StoredExam> exams =
        new(StringComparer.Ordinal);

    /// <summary>
    /// Plaatst of vervangt een volledige beginstand voor een test of simulator.
    /// </summary>
    public Task SeedAsync(
        ReconcileExamState state,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(state);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            exams[state.ExamId] = new StoredExam(state);
        }

        return Task.CompletedTask;
    }

    /// <inheritdoc />
    public Task<ReconcileExamState?> LoadExamAsync(
        string examId,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            return Task.FromResult(
                exams.TryGetValue(examId.Trim(), out var stored)
                    ? stored.Snapshot()
                    : null);
        }
    }

    /// <inheritdoc />
    public Task<IReadOnlyList<Seat>> GetDueSeatsAsync(
        string examId,
        DateTimeOffset utcNow,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        if (utcNow.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The due-seats time must be in UTC.",
                nameof(utcNow));
        }

        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (!exams.TryGetValue(examId.Trim(), out var stored))
            {
                return Task.FromResult<IReadOnlyList<Seat>>([]);
            }

            var seats = stored.Seats.Values
                .Where(seat =>
                    seat.NextActionAt is null
                    || seat.NextActionAt <= utcNow)
                .OrderBy(seat => seat.SeatNumber)
                .ToArray();
            return Task.FromResult<IReadOnlyList<Seat>>(
                Array.AsReadOnly(seats));
        }
    }

    /// <inheritdoc />
    public Task<SeatClaimResult> TryReplaceSeatAsync(
        string examId,
        long expectedVersion,
        Seat replacement,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        ArgumentNullException.ThrowIfNull(replacement);
        if (expectedVersion <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(expectedVersion));
        }

        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (!exams.TryGetValue(examId.Trim(), out var stored)
                || !stored.Seats.TryGetValue(
                    replacement.SeatNumber,
                    out var current))
            {
                return Task.FromResult(
                    new SeatClaimResult(SeatClaimStatus.NotFound));
            }

            if (current.Version != expectedVersion)
            {
                return Task.FromResult(
                    new SeatClaimResult(
                        SeatClaimStatus.VersionConflict,
                        current));
            }

            if (replacement.Version <= current.Version)
            {
                throw new ArgumentException(
                    "Replacement versions must be strictly higher.",
                    nameof(replacement));
            }

            if (!replacement.ExamId.Equals(
                examId.Trim(),
                StringComparison.Ordinal))
            {
                throw new ArgumentException(
                    "The replacement belongs to another exam.",
                    nameof(replacement));
            }

            stored.Seats[replacement.SeatNumber] = replacement;
            return Task.FromResult(
                new SeatClaimResult(
                    SeatClaimStatus.Succeeded,
                    replacement));
        }
    }

    /// <inheritdoc />
    public Task SaveDecisionStateAsync(
        string examId,
        IReadOnlyCollection<PoolKey> blockedPools,
        IReadOnlyCollection<ReconcileBatchRelease> batchReleases,
        CancellationToken cancellationToken)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        ArgumentNullException.ThrowIfNull(blockedPools);
        ArgumentNullException.ThrowIfNull(batchReleases);
        cancellationToken.ThrowIfCancellationRequested();
        lock (sync)
        {
            if (!exams.TryGetValue(examId.Trim(), out var stored))
            {
                throw new KeyNotFoundException(
                    $"Exam '{examId}' is not present in the in-memory store.");
            }

            stored.ReplaceDecisionState(
                blockedPools,
                batchReleases);
        }

        return Task.CompletedTask;
    }

    /// <summary>
    /// Leest één actuele plek voor tests zonder de toestand te wijzigen.
    /// </summary>
    public Seat? GetSeat(string examId, int seatNumber)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(examId);
        lock (sync)
        {
            return exams.TryGetValue(examId.Trim(), out var stored)
                && stored.Seats.TryGetValue(seatNumber, out var seat)
                ? seat
                : null;
        }
    }

    private sealed class StoredExam
    {
        public StoredExam(ReconcileExamState state)
        {
            Plan = state.Plan;
            Seats = state.Seats.ToDictionary(
                seat => seat.SeatNumber);
            BlockedPools = state.BlockedPools.ToList();
            BatchReleases = state.BatchReleases.ToList();
            ExamCodeRegistry = state.ExamCodeRegistry;
        }

        public ExaminationPlan Plan { get; }

        public Dictionary<int, Seat> Seats { get; }

        public List<PoolKey> BlockedPools { get; private set; }

        public List<ReconcileBatchRelease> BatchReleases { get; private set; }

        public ExamCodeRegistry ExamCodeRegistry { get; }

        public ReconcileExamState Snapshot() =>
            new(
                Plan,
                Seats.Values
                    .OrderBy(seat => seat.SeatNumber),
                BlockedPools,
                batchReleases: BatchReleases,
                examCodeRegistry: ExamCodeRegistry);

        public void ReplaceDecisionState(
            IEnumerable<PoolKey> blockedPools,
            IEnumerable<ReconcileBatchRelease> batchReleases)
        {
            BlockedPools = blockedPools
                .Distinct()
                .OrderBy(pool => pool.StableId, StringComparer.Ordinal)
                .ToList();
            BatchReleases = batchReleases
                .GroupBy(release => release.BatchSequence)
                .Select(group => group
                    .OrderBy(release => release.ReleasedAtUtc)
                    .First())
                .OrderBy(release => release.BatchSequence)
                .ToList();
        }
    }
}
