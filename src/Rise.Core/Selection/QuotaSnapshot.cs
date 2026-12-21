using System.Globalization;
using System.Text.Json;

namespace Rise.Core.Selection;

public sealed record UsageRow(long Limit, long Current)
{
    public long Free => Math.Max(0, Limit - Current);
}

/// <summary>
/// The Compute usages of one subscription in one region: the regional
/// vCPU total and one row per VM family.
/// </summary>
public sealed record QuotaSnapshot
{
    public const string RegionalTotalName = "cores";

    public QuotaSnapshot(
        string subscriptionId,
        string region,
        IReadOnlyDictionary<string, UsageRow> rows,
        DateTimeOffset retrievedAtUtc)
    {
        ArgumentNullException.ThrowIfNull(rows);
        if (retrievedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The retrieval time must be in UTC.",
                nameof(retrievedAtUtc));
        }

        SubscriptionId = Normalization.SubscriptionId(
            subscriptionId,
            nameof(subscriptionId));
        Region = Normalization.Region(region, nameof(region));
        Rows = new Dictionary<string, UsageRow>(
            rows,
            StringComparer.OrdinalIgnoreCase);
        RetrievedAtUtc = retrievedAtUtc;
    }

    public string SubscriptionId { get; }

    public string Region { get; }

    public IReadOnlyDictionary<string, UsageRow> Rows { get; }

    public DateTimeOffset RetrievedAtUtc { get; }

    public UsageRow? RegionalTotal =>
        Rows.TryGetValue(RegionalTotalName, out var row) ? row : null;

    /// <summary>
    /// The vCPUs that are still free for the family. Both limits must have
    /// room: the regional total and the family limit. A missing row is no
    /// quota: that is the conservative reading.
    /// </summary>
    public long FreeVCpus(string family)
    {
        return Math.Min(FreeRegionalVCpus, FreeFamilyVCpus(family));
    }

    public long FreeRegionalVCpus => RegionalTotal?.Free ?? 0;

    public long FreeFamilyVCpus(string family)
    {
        return !string.IsNullOrWhiteSpace(family)
            && Rows.TryGetValue(family.Trim(), out var row)
                ? row.Free
                : 0;
    }
}

public static class UsagesParser
{
    /// <summary>
    /// Reads the Compute usages API or the output of
    /// <c>az vm list-usage</c>. Values can be numbers or numeric text.
    /// </summary>
    public static QuotaSnapshot Parse(
        string subscriptionId,
        string region,
        string json,
        DateTimeOffset retrievedAtUtc)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(json);
        using var document = JsonDocument.Parse(json);
        var root = document.RootElement;
        JsonElement items;
        if (root.ValueKind == JsonValueKind.Array)
        {
            items = root;
        }
        else if (root.ValueKind == JsonValueKind.Object
            && root.TryGetProperty("value", out var value)
            && value.ValueKind == JsonValueKind.Array)
        {
            items = value;
        }
        else
        {
            throw new ArgumentException(
                "The usage list must be an array or an object with a 'value' array.",
                nameof(json));
        }

        var rows = new Dictionary<string, UsageRow>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var item in items.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object
                || !item.TryGetProperty("name", out var name)
                || name.ValueKind != JsonValueKind.Object
                || !name.TryGetProperty("value", out var nameValue)
                || nameValue.ValueKind != JsonValueKind.String
                || string.IsNullOrWhiteSpace(nameValue.GetString()))
            {
                continue;
            }

            if (!TryLong(item, "limit", out var limit)
                || !TryLong(item, "currentValue", out var current))
            {
                continue;
            }

            rows.TryAdd(
                nameValue.GetString()!.Trim(),
                new UsageRow(limit, current));
        }

        return new QuotaSnapshot(
            subscriptionId,
            region,
            rows,
            retrievedAtUtc);
    }

    private static bool TryLong(
        JsonElement item,
        string name,
        out long value)
    {
        value = 0;
        if (!item.TryGetProperty(name, out var element))
        {
            return false;
        }

        return element.ValueKind switch
        {
            JsonValueKind.Number => element.TryGetInt64(out value),
            JsonValueKind.String => long.TryParse(
                element.GetString(),
                NumberStyles.Integer,
                CultureInfo.InvariantCulture,
                out value),
            _ => false,
        };
    }
}
