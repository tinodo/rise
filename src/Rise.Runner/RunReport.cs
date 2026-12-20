using System.Text;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Runner;

public sealed class RunReport
{
    public required string ExamName { get; init; }

    public required DateTimeOffset StartedAtUtc { get; init; }

    public required DateTimeOffset CompletedAtUtc { get; init; }

    public DateTimeOffset? ReadyAtUtc { get; init; }

    public double? TimeToReadySeconds { get; init; }

    public required decimal EstimatedCostUsd { get; init; }

    public required string CleanupStatus { get; init; }

    public required string Outcome { get; init; }

    public required IReadOnlyList<string>
        CleanupNeededResourceGroups
    { get; init; }

    public required IReadOnlyList<ResourceGroupCleanupReport>
        ResourceGroupCleanup
    { get; init; }

    public string? CleanupNeededReason { get; init; }

    public required IReadOnlyList<RunSeatReport> Seats { get; init; }

    public required IReadOnlyDictionary<string, int>
        AzureCallsByKind
    { get; init; }

    public required IReadOnlyList<AzureRunLedgerEntry>
        AzureCallEvidence
    { get; init; }

    public required IReadOnlyList<ExternalResourceLedgerEntry>
        ResourceLedger
    { get; init; }
}

public sealed class RunSeatReport
{
    public required int SeatNumber { get; init; }

    public required int Attempt { get; init; }

    public required string Pool { get; init; }

    public required int LadderStep { get; init; }

    public required string State { get; init; }

    public string? FailureCode { get; init; }

    public DateTimeOffset? EnteredAtUtc { get; init; }

    public required IReadOnlyList<RunSeatEventReport> Events { get; init; }
}

public sealed record ResourceGroupCleanupReport(
    string ResourceGroupName,
    string State,
    bool DeleteAccepted,
    int? HttpStatus,
    string? AzureErrorCode,
    string? Detail);

public sealed class RunSeatEventReport
{
    public required DateTimeOffset AtUtc { get; init; }

    public required string Action { get; init; }

    public required string? State { get; init; }

    public required string? FailureCode { get; init; }

    public required int? LadderStep { get; init; }

    public required string RuleOrParameter { get; init; }
}

public sealed class CollectingEventSink : IEventSink
{
    private readonly IEventSink inner;
    private readonly List<ReconcileEvent> events = [];
    private readonly object sync = new();

    public CollectingEventSink(IEventSink inner)
    {
        this.inner = inner
            ?? throw new ArgumentNullException(nameof(inner));
    }

    public async Task WriteAsync(
        IReadOnlyList<ReconcileEvent> items,
        CancellationToken cancellationToken)
    {
        await inner
            .WriteAsync(items, cancellationToken)
            .ConfigureAwait(false);
        lock (sync)
        {
            events.AddRange(items);
        }
    }

    public IReadOnlyList<ReconcileEvent> Snapshot()
    {
        lock (sync)
        {
            return events
                .OrderBy(item => item.AtUtc)
                .ThenBy(
                    item => item.ExamId,
                    StringComparer.Ordinal)
                .ThenBy(item => item.SeatNumber ?? 0)
                .ThenBy(item => item.Action)
                .ToArray();
        }
    }
}

public static class RunReportWriter
{
    private static readonly JsonSerializerOptions JsonOptions =
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            WriteIndented = true,
        };

    public static async Task WriteAsync(
        RunReport report,
        string outputDirectory,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(report);
        Directory.CreateDirectory(outputDirectory);
        var stem = report.ExamName.Replace(
            "/",
            "_",
            StringComparison.Ordinal);
        var json = JsonSerializer.Serialize(report, JsonOptions);
        await File.WriteAllTextAsync(
            Path.Combine(outputDirectory, $"{stem}-report.json"),
            json + Environment.NewLine,
            new UTF8Encoding(
                encoderShouldEmitUTF8Identifier: false),
            cancellationToken).ConfigureAwait(false);
        await File.WriteAllTextAsync(
            Path.Combine(outputDirectory, $"{stem}-report.txt"),
            FormatDutch(report),
            new UTF8Encoding(
                encoderShouldEmitUTF8Identifier: false),
            cancellationToken).ConfigureAwait(false);
    }

    public static RunReport Build(
        string examName,
        DateTimeOffset startedAtUtc,
        DateTimeOffset completedAtUtc,
        DateTimeOffset? readyAtUtc,
        decimal estimatedCostUsd,
        string cleanupStatus,
        string outcome,
        ReconcileExamState? state,
        IReadOnlyList<ReconcileEvent> events,
        AzureRunLedger ledger,
        IEnumerable<string>? cleanupNeededResourceGroups = null,
        string? cleanupNeededReason = null,
        IEnumerable<ResourceGroupCleanupReport>? resourceGroupCleanup = null)
    {
        var seats = state?.Seats
            .OrderBy(seat => seat.SeatNumber)
            .Select(seat => new RunSeatReport
            {
                SeatNumber = seat.SeatNumber,
                Attempt = seat.Attempt,
                Pool = seat.Pool.StableId,
                LadderStep = seat.LadderStep,
                State = seat.State.ToString(),
                FailureCode =
                    seat.CurrentFailure?.Reason?.ToString()
                    ?? seat.FailureReason?.ToString(),
                EnteredAtUtc = seat.StateEnteredAtUtc,
                Events = events
                    .Where(item =>
                        item.SeatNumber == seat.SeatNumber)
                    .Select(item => new RunSeatEventReport
                    {
                        AtUtc = item.AtUtc,
                        Action = item.Action.ToString(),
                        State = item.State?.ToString(),
                        FailureCode =
                            item.Failure?.Signal?.Code,
                        LadderStep = item.LadderStep,
                        RuleOrParameter =
                            item.RuleOrParameter,
                    })
                    .ToArray(),
            })
            .ToArray()
            ?? [];
        return new RunReport
        {
            ExamName = examName,
            StartedAtUtc = startedAtUtc,
            CompletedAtUtc = completedAtUtc,
            ReadyAtUtc = readyAtUtc,
            TimeToReadySeconds = readyAtUtc is { } ready
                ? (ready - startedAtUtc).TotalSeconds
                : null,
            EstimatedCostUsd = estimatedCostUsd,
            CleanupStatus = cleanupStatus,
            Outcome = outcome,
            CleanupNeededResourceGroups =
                (cleanupNeededResourceGroups ?? [])
                    .Distinct(StringComparer.Ordinal)
                    .OrderBy(
                        name => name,
                        StringComparer.Ordinal)
                    .ToArray(),
            CleanupNeededReason = cleanupNeededReason,
            ResourceGroupCleanup =
                (resourceGroupCleanup ?? [])
                    .OrderBy(
                        item => item.ResourceGroupName,
                        StringComparer.Ordinal)
                    .ToArray(),
            Seats = seats,
            AzureCallsByKind = ledger.CountsByKind(),
            AzureCallEvidence = ledger.Snapshot(),
            ResourceLedger = ledger.Resources(
                cleanupStatus.Equals(
                    "Succeeded",
                    StringComparison.Ordinal)),
        };
    }

    private static string FormatDutch(RunReport report)
    {
        var builder = new StringBuilder();
        builder.Append("RISE L2-proef: ")
            .AppendLine(report.ExamName);
        builder.Append("Uitkomst: ")
            .AppendLine(report.Outcome);
        builder.Append("Start UTC: ")
            .AppendLine(report.StartedAtUtc.ToString("O"));
        builder.Append("Einde UTC: ")
            .AppendLine(report.CompletedAtUtc.ToString("O"));
        builder.Append("Tijd tot R \u2265 N: ")
            .AppendLine(report.TimeToReadySeconds is double seconds
                ? $"{seconds:0.###} seconden"
                : "niet bereikt");
        builder.Append("Geraamde kosten: ")
            .AppendLine(
                $"{report.EstimatedCostUsd:0.000000} USD");
        builder.Append("Opruimstatus: ")
            .AppendLine(report.CleanupStatus);
        if (report.CleanupNeededResourceGroups.Count > 0)
        {
            builder.AppendLine(
                "Handmatige cleanup vereist voor:");
            foreach (var group in
                report.CleanupNeededResourceGroups)
            {
                builder.Append("  ")
                    .AppendLine(group);
            }

            if (report.CleanupNeededReason is not null)
            {
                builder.Append("Reden: ")
                    .AppendLine(
                        report.CleanupNeededReason);
            }
        }
        builder.AppendLine("Resource-group cleanup:");
        foreach (var cleanup in report.ResourceGroupCleanup)
        {
            builder.Append("  ")
                .Append(cleanup.ResourceGroupName)
                .Append(": ")
                .Append(cleanup.State);
            if (cleanup.HttpStatus is { } status)
            {
                builder.Append(
                    $" (HTTP {status})");
            }

            if (cleanup.Detail is not null)
            {
                builder.Append(": ")
                    .Append(cleanup.Detail);
            }

            builder.AppendLine();
        }
        builder.AppendLine("Plekken:");
        foreach (var seat in report.Seats)
        {
            builder.Append(
                $"  {seat.SeatNumber}: {seat.State}; poging {seat.Attempt}; pool {seat.Pool}; ladder {seat.LadderStep}");
            if (seat.FailureCode is not null)
            {
                builder.Append($"; fout {seat.FailureCode}");
            }

            builder.AppendLine();
        }

        builder.AppendLine("Azure-aanroepen:");
        foreach (var call in report.AzureCallsByKind)
        {
            builder.Append(
                $"  {call.Key}: {call.Value}");
            builder.AppendLine();
        }

        builder.AppendLine("Externe resources:");
        foreach (var resource in report.ResourceLedger)
        {
            builder.Append(
                $"  {resource.Kind}: {resource.Uri}; cleanup={(resource.CleanupConfirmed ? "bevestigd" : "niet bevestigd")}");
            builder.AppendLine();
        }

        return builder.ToString().Replace(
            "\r\n",
            "\n",
            StringComparison.Ordinal);
    }
}
