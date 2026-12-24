using System.Text.Json;
using Microsoft.Extensions.Options;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Host.Dev;

public sealed class ReplayOpties
{
    /// <summary>Het voorbeeldbestand met de feed van de engine (schemaversie 1 of 2).</summary>
    public string Bestand { get; set; } = "Fixtures/engine-feed-v1.json";

    /// <summary>
    /// Het ritme waarin de nagebootste engine publiceert. Het bronmoment is het laatste veelvoud van dit aantal
    /// seconden; 0 laat het bronmoment uit het bestand staan.
    /// </summary>
    public int PubliceerSeconden { get; set; } = 30;

    /// <summary>Een engine die niets meer publiceert: het bronmoment blijft staan en de pagina moet Onbekend tonen.</summary>
    public bool Bevroren { get; set; }
}

/// <summary>
/// Speelt een voorbeeldbestand af alsof de engine het publiceert. Alleen voor ontwikkeling en tests: de waarden
/// zijn verzonnen en komen niet uit Azure.
/// </summary>
public sealed class ReplayFeedBron : IEngineFeedBron
{
    private readonly ReplayOpties _opties;
    private readonly TimeProvider _tijd;
    private readonly EngineFeed? _feed;
    private readonly DateTimeOffset _start;

    public ReplayFeedBron(IOptions<ReplayOpties> opties, TimeProvider tijd)
    {
        _opties = opties.Value;
        _tijd = tijd;
        _start = tijd.GetUtcNow();
        var pad = Path.IsPathRooted(_opties.Bestand)
            ? _opties.Bestand
            : Path.Combine(AppContext.BaseDirectory, _opties.Bestand);
        if (File.Exists(pad))
        {
            _feed = Lees(File.ReadAllBytes(pad));
        }
    }

    /// <summary>De versie van het contract die de app leest. Van een andere versie lezen we alleen de versie en het bronmoment.</summary>
    private const int GelezenSchemaVersie = 1;

    private static EngineFeed? Lees(byte[] bytes)
    {
        try
        {
            using var document = JsonDocument.Parse(bytes);
            var wortel = document.RootElement;
            if (wortel.ValueKind != JsonValueKind.Object ||
                !wortel.TryGetProperty("schemaVersion", out var versie) ||
                !versie.TryGetInt32(out var schemaVersie))
            {
                return null;
            }

            if (schemaVersie != GelezenSchemaVersie)
            {
                var bronMoment = wortel.TryGetProperty("generatedAt", out var tekst) && tekst.TryGetDateTimeOffset(out var moment)
                    ? moment
                    : DateTimeOffset.UnixEpoch;
                return new EngineFeed(schemaVersie, bronMoment, [], [], [], []);
            }

            return JsonSerializer.Deserialize<EngineFeed>(bytes, RiseJson.FeedOpties);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    public ValueTask<EngineFeed?> LeesAsync(CancellationToken cancellationToken)
    {
        if (_feed is null)
        {
            return ValueTask.FromResult<EngineFeed?>(null);
        }

        if (_opties.Bevroren)
        {
            return ValueTask.FromResult<EngineFeed?>(_feed with { GeneratedAt = Lokaal(_start.AddSeconds(-5)) });
        }

        if (_opties.PubliceerSeconden <= 0)
        {
            return ValueTask.FromResult<EngineFeed?>(_feed);
        }

        var nu = _tijd.GetUtcNow();
        var ritme = TimeSpan.FromSeconds(_opties.PubliceerSeconden).Ticks;
        var bronMoment = new DateTimeOffset(nu.UtcTicks - nu.UtcTicks % ritme, TimeSpan.Zero);
        return ValueTask.FromResult<EngineFeed?>(_feed with { GeneratedAt = Lokaal(bronMoment) });
    }

    // De engine levert tijden met de offset van de organisatie; de app toont ze zoals ze zijn.
    private static DateTimeOffset Lokaal(DateTimeOffset moment) => TimeZoneInfo.ConvertTime(moment, TimeZoneInfo.Local);
}
