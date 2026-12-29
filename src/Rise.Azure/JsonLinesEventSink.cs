using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Rise.Core;
using Rise.Core.Ports;

namespace Rise.Azure;

public sealed class JsonLinesEventSink : IEventSink, IAsyncDisposable
{
    private static readonly JsonSerializerOptions Options =
        new()
        {
            PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
            DefaultIgnoreCondition =
                System.Text.Json.Serialization
                    .JsonIgnoreCondition.WhenWritingNull,
            // Names instead of numbers, so that a person can read the log.
            Converters =
                { new System.Text.Json.Serialization.JsonStringEnumConverter() },
        };

    private readonly string path;
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly HashSet<string> eventIds =
        new(StringComparer.Ordinal);
    private bool loaded;

    public JsonLinesEventSink(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        this.path = path.Trim();
    }

    public async Task WriteAsync(
        IReadOnlyList<ReconcileEvent> events,
        CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(events);
        await gate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            await LoadAsync(cancellationToken).ConfigureAwait(false);
            var lines = new List<string>();
            foreach (var item in events
                .OrderBy(@event => @event.AtUtc)
                .ThenBy(
                    @event => @event.ExamId,
                    StringComparer.Ordinal)
                .ThenBy(@event => @event.SeatNumber ?? 0)
                .ThenBy(@event => @event.Action)
                .ThenBy(@event => @event.SeatVersion ?? 0)
                .ThenBy(
                    @event => @event.RuleOrParameter,
                    StringComparer.Ordinal))
            {
                var eventId = EventId(item);
                if (!eventIds.Add(eventId))
                {
                    continue;
                }

                lines.Add(JsonSerializer.Serialize(
                    new JsonLine(eventId, item),
                    Options));
            }

            if (lines.Count == 0)
            {
                return;
            }

            var directory = Path.GetDirectoryName(path);
            if (!string.IsNullOrWhiteSpace(directory))
            {
                Directory.CreateDirectory(directory);
            }

            await File.AppendAllLinesAsync(
                path,
                lines,
                new UTF8Encoding(
                    encoderShouldEmitUTF8Identifier: false),
                cancellationToken).ConfigureAwait(false);
        }
        finally
        {
            gate.Release();
        }
    }

    public ValueTask DisposeAsync()
    {
        gate.Dispose();
        return ValueTask.CompletedTask;
    }

    private async Task LoadAsync(
        CancellationToken cancellationToken)
    {
        if (loaded)
        {
            return;
        }

        if (File.Exists(path))
        {
            var lines = await File
                .ReadAllLinesAsync(path, cancellationToken)
                .ConfigureAwait(false);
            foreach (var line in lines)
            {
                if (string.IsNullOrWhiteSpace(line))
                {
                    continue;
                }

                using var document = JsonDocument.Parse(line);
                if (document.RootElement.TryGetProperty(
                    "eventId",
                    out var eventId)
                    && eventId.ValueKind
                        == JsonValueKind.String)
                {
                    eventIds.Add(eventId.GetString()!);
                }
            }
        }

        loaded = true;
    }

    private static string EventId(ReconcileEvent @event)
    {
        var material = string.Join(
            "|",
            @event.ExamId,
            @event.SeatNumber?.ToString(
                System.Globalization
                    .CultureInfo.InvariantCulture),
            @event.SeatVersion?.ToString(
                System.Globalization
                    .CultureInfo.InvariantCulture),
            @event.Action,
            @event.LadderStep?.ToString(
                System.Globalization
                    .CultureInfo.InvariantCulture));
        return Convert.ToHexString(
            SHA256.HashData(Encoding.UTF8.GetBytes(material)))
            .ToLowerInvariant();
    }

    private sealed record JsonLine(
        string EventId,
        ReconcileEvent Event);
}
