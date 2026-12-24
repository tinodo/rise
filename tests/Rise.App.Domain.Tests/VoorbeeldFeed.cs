using System.Text.Json;
using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

internal static class VoorbeeldFeed
{
    public static EngineFeed Lees(string bestand = "engine-feed-v1.json")
    {
        var pad = Path.Combine(AppContext.BaseDirectory, "Fixtures", bestand);
        using var stroom = File.OpenRead(pad);
        return JsonSerializer.Deserialize<EngineFeed>(stroom, RiseJson.Opties)
            ?? throw new InvalidOperationException($"Het voorbeeldbestand {bestand} is leeg.");
    }

    public static readonly DateOnly Dag = new(2027, 1, 14);

    public static readonly TimeOnly Van = new(9, 0);

    public static readonly TimeOnly Tot = new(12, 0);

    public static FeedNetwork Netwerk(this EngineFeed feed, string naam) =>
        feed.Networks.Single(n => n.Naam == naam);

    public static EngineFeed MetNetwerk(this EngineFeed feed, string naam, Func<FeedNetwork, FeedNetwork> wijzig) =>
        feed with { Networks = [.. feed.Networks.Select(n => n.Naam == naam ? wijzig(n) : n)] };
}
