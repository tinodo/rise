using System.Text.Json;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Api.Tests;

internal sealed class TestTijd(DateTimeOffset begin) : TimeProvider
{
    private DateTimeOffset _nu = begin;

    public override DateTimeOffset GetUtcNow() => _nu;

    public void Verstrijk(TimeSpan duur) => _nu += duur;
}

internal sealed class TestBron(EngineFeed? feed) : IEngineFeedBron
{
    public EngineFeed? Feed { get; set; } = feed;

    public int Gelezen { get; private set; }

    public ValueTask<EngineFeed?> LeesAsync(CancellationToken cancellationToken)
    {
        Gelezen++;
        return ValueTask.FromResult(Feed);
    }
}

internal static class Voorbeeld
{
    public static EngineFeed Feed(string bestand = "engine-feed-v1.json")
    {
        using var stroom = File.OpenRead(Path.Combine(AppContext.BaseDirectory, "Fixtures", bestand));
        return JsonSerializer.Deserialize<EngineFeed>(stroom, RiseJson.Opties)
            ?? throw new InvalidOperationException($"Het voorbeeldbestand {bestand} is leeg.");
    }

    /// <summary>Wat de app van een feed van een andere schemaversie leest: alleen de versie en het bronmoment.</summary>
    public static EngineFeed FeedVersie2() => new(2, Feed().GeneratedAt, [], [], [], []);

    public static Gebruiker Gebruiker(params string[] rollen) => new("M-TEST0001", new HashSet<string>(rollen, StringComparer.Ordinal));

    public static ApiVerzoek Verzoek(
        Gebruiker? gebruiker,
        string? ifNoneMatch = null,
        string client = "client-1",
        params (string Naam, string Waarde)[] query) =>
        new("/api/agenda", query.ToDictionary(q => q.Naam, q => q.Waarde, StringComparer.OrdinalIgnoreCase), ifNoneMatch, gebruiker, client);
}
