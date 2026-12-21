using System.Globalization;
using System.Text.Json;

namespace Rise.Core.Selection;

/// <summary>
/// The hourly price of one VM size in one region. The expected price is
/// the Linux base meter: Windows 11 on AVD is expected to be billed at
/// Linux compute rates, which is an assumption until a trial invoice
/// shows it (proof P-7). The conservative price is the Windows meter.
/// </summary>
public sealed record VmPrice
{
    public VmPrice(
        decimal expectedPerHour,
        decimal? conservativePerHour,
        string currency)
    {
        if (expectedPerHour < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(expectedPerHour));
        }

        if (conservativePerHour < 0)
        {
            throw new ArgumentOutOfRangeException(nameof(conservativePerHour));
        }

        ExpectedPerHour = expectedPerHour;
        ConservativePerHour = conservativePerHour;
        Currency = Normalization.RequiredText(currency, nameof(currency))
            .ToUpperInvariant();
    }

    public decimal ExpectedPerHour { get; }

    public decimal? ConservativePerHour { get; }

    public string Currency { get; }
}

public sealed record PriceBook
{
    public PriceBook(
        string region,
        IReadOnlyDictionary<string, VmPrice> prices,
        int duplicateRows,
        DateTimeOffset retrievedAtUtc)
    {
        ArgumentNullException.ThrowIfNull(prices);
        if (retrievedAtUtc.Offset != TimeSpan.Zero)
        {
            throw new ArgumentException(
                "The retrieval time must be in UTC.",
                nameof(retrievedAtUtc));
        }

        Region = Normalization.Region(region, nameof(region));
        Prices = new Dictionary<string, VmPrice>(
            prices,
            StringComparer.OrdinalIgnoreCase);
        DuplicateRows = duplicateRows;
        RetrievedAtUtc = retrievedAtUtc;
    }

    public string Region { get; }

    public IReadOnlyDictionary<string, VmPrice> Prices { get; }

    /// <summary>
    /// Rows that matched the same size and meter kind more than once.
    /// </summary>
    public int DuplicateRows { get; }

    public DateTimeOffset RetrievedAtUtc { get; }

    public VmPrice? Find(string sizeName)
    {
        return Prices.TryGetValue(sizeName.Trim(), out var price)
            ? price
            : null;
    }
}

public static class RetailPriceParser
{
    /// <summary>
    /// Reads pages of the Azure Retail Prices API. The meter kind is in
    /// the response field <c>type</c> (the filter calls it
    /// <c>priceType</c>). Every page is a JSON text; pages can be merged
    /// by passing them one by one.
    /// </summary>
    public static PriceBook Parse(
        string region,
        IEnumerable<string> pages,
        DateTimeOffset retrievedAtUtc)
    {
        ArgumentNullException.ThrowIfNull(pages);
        var normalizedRegion = Normalization.Region(region, nameof(region));
        var rows = new List<(string Size, bool IsWindows, decimal Price, string Currency)>();
        string? billingCurrency = null;
        foreach (var page in pages)
        {
            ArgumentException.ThrowIfNullOrWhiteSpace(page);
            using var document = JsonDocument.Parse(page);
            var root = document.RootElement;
            JsonElement items;
            if (root.ValueKind == JsonValueKind.Array)
            {
                items = root;
            }
            else if (root.ValueKind == JsonValueKind.Object
                && root.TryGetProperty("Items", out var upper)
                && upper.ValueKind == JsonValueKind.Array)
            {
                items = upper;
            }
            else if (root.ValueKind == JsonValueKind.Object
                && root.TryGetProperty("items", out var lower)
                && lower.ValueKind == JsonValueKind.Array)
            {
                items = lower;
            }
            else
            {
                throw new ArgumentException(
                    "A price page must be an array or an object with an 'Items' array.",
                    nameof(pages));
            }

            if (root.ValueKind == JsonValueKind.Object
                && GetString(root, "BillingCurrency") is { Length: > 0 } billing)
            {
                var upperBilling = billing.ToUpperInvariant();
                if (billingCurrency is not null && billingCurrency != upperBilling)
                {
                    throw new ArgumentException(
                        "The price pages are in different billing currencies.",
                        nameof(pages));
                }

                billingCurrency = upperBilling;
            }

            foreach (var item in items.EnumerateArray())
            {
                if (item.ValueKind != JsonValueKind.Object)
                {
                    continue;
                }

                var size = GetString(item, "armSkuName");
                if (string.IsNullOrWhiteSpace(size)
                    || !Matches(item, normalizedRegion))
                {
                    continue;
                }

                if (!TryDecimal(item, "retailPrice", out var price)
                    || price < 0)
                {
                    continue;
                }

                var product = GetString(item, "productName") ?? string.Empty;
                rows.Add((
                    size,
                    product.Contains(
                        "windows",
                        StringComparison.OrdinalIgnoreCase),
                    price,
                    (GetString(item, "currencyCode") ?? "USD").ToUpperInvariant()));
            }
        }

        // A price book has one currency. The Retail Prices API names it in
        // BillingCurrency; without that field it is the currency of most
        // Linux rows. Rows in another currency are left out, so a Windows
        // row in another currency can neither replace nor hide a Windows
        // row in the currency of the book.
        var bookCurrency = billingCurrency ?? rows
            .Where(row => !row.IsWindows)
            .GroupBy(row => row.Currency, StringComparer.Ordinal)
            .OrderByDescending(group => group.Count())
            .ThenBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => group.Key)
            .FirstOrDefault();
        var expected = new Dictionary<string, decimal>(
            StringComparer.OrdinalIgnoreCase);
        var conservative = new Dictionary<string, decimal>(
            StringComparer.OrdinalIgnoreCase);
        var duplicates = 0;
        foreach (var row in rows.Where(row => row.Currency == bookCurrency))
        {
            if (row.IsWindows)
            {
                if (!conservative.TryAdd(row.Size, row.Price))
                {
                    duplicates++;
                    conservative[row.Size] = Math.Max(
                        conservative[row.Size],
                        row.Price);
                }
            }
            else if (!expected.TryAdd(row.Size, row.Price))
            {
                duplicates++;
                expected[row.Size] = Math.Min(expected[row.Size], row.Price);
            }
        }

        var prices = new Dictionary<string, VmPrice>(
            StringComparer.OrdinalIgnoreCase);
        foreach (var (size, price) in expected)
        {
            prices[size] = new VmPrice(
                price,
                conservative.TryGetValue(size, out var windows)
                    ? windows
                    : null,
                bookCurrency!);
        }

        return new PriceBook(
            normalizedRegion,
            prices,
            duplicates,
            retrievedAtUtc);
    }

    private static bool Matches(JsonElement item, string region)
    {
        var service = GetString(item, "serviceName");
        if (!string.Equals(
            service,
            "Virtual Machines",
            StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var itemRegion = GetString(item, "armRegionName");
        if (string.IsNullOrWhiteSpace(itemRegion)
            || Normalization.Region(itemRegion, nameof(itemRegion)) != region)
        {
            return false;
        }

        if (!string.Equals(
            GetString(item, "type"),
            "Consumption",
            StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (!string.Equals(
            GetString(item, "unitOfMeasure")?.Trim(),
            "1 Hour",
            StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var product = GetString(item, "productName") ?? string.Empty;
        var meter = GetString(item, "meterName") ?? string.Empty;
        var sku = GetString(item, "skuName") ?? string.Empty;
        var squashed = product.Replace(" ", string.Empty, StringComparison.Ordinal);
        return !squashed.Contains(
                "CloudServices",
                StringComparison.OrdinalIgnoreCase)
            && !ContainsAny(meter, "Spot", "Low Priority")
            && !ContainsAny(sku, "Spot", "Low Priority");
    }

    private static bool ContainsAny(string text, params string[] needles)
    {
        return needles.Any(needle =>
            text.Contains(needle, StringComparison.OrdinalIgnoreCase));
    }

    private static bool TryDecimal(
        JsonElement item,
        string name,
        out decimal value)
    {
        value = 0;
        if (!item.TryGetProperty(name, out var element))
        {
            return false;
        }

        return element.ValueKind switch
        {
            JsonValueKind.Number => element.TryGetDecimal(out value),
            JsonValueKind.String => decimal.TryParse(
                element.GetString(),
                NumberStyles.Number,
                CultureInfo.InvariantCulture,
                out value),
            _ => false,
        };
    }

    private static string? GetString(JsonElement element, string name)
    {
        return element.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.String
                ? value.GetString()
                : null;
    }
}
