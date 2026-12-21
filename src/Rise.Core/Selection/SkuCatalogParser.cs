using System.Globalization;
using System.Text.Json;

namespace Rise.Core.Selection;

/// <summary>
/// Reads the Resource SKUs API (<c>Microsoft.Compute/skus</c>) or the
/// output of <c>az vm list-skus --all</c> into a catalog for one
/// subscription and one region. The parser reads text only.
/// </summary>
public static class SkuCatalogParser
{
    private const string VirtualMachines = "virtualMachines";

    public static RegionSkuCatalog Parse(
        string subscriptionId,
        string region,
        string json,
        DateTimeOffset retrievedAtUtc)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(json);
        var normalizedRegion = Normalization.Region(region, nameof(region));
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
                "The SKU list must be an array or an object with a 'value' array.",
                nameof(json));
        }

        var sizes = new Dictionary<string, VmSizeInfo>(
            StringComparer.OrdinalIgnoreCase);
        var skipped = 0;
        foreach (var item in items.EnumerateArray())
        {
            if (item.ValueKind != JsonValueKind.Object
                || !string.Equals(
                    GetString(item, "resourceType"),
                    VirtualMachines,
                    StringComparison.OrdinalIgnoreCase)
                || !LocatedIn(item, normalizedRegion))
            {
                continue;
            }

            var size = TryParseSize(item, normalizedRegion);
            if (size is null || !sizes.TryAdd(size.Name, size))
            {
                skipped++;
            }
        }

        return new RegionSkuCatalog(
            subscriptionId,
            normalizedRegion,
            sizes.Values,
            retrievedAtUtc,
            skipped);
    }

    private static VmSizeInfo? TryParseSize(
        JsonElement item,
        string region)
    {
        var name = GetString(item, "name");
        if (string.IsNullOrWhiteSpace(name))
        {
            return null;
        }

        var capabilities = ReadCapabilities(item);
        if (!TryInt(capabilities, "vCPUs", out var vCpus) || vCpus < 1)
        {
            return null;
        }

        if (!TryDecimal(capabilities, "MemoryGB", out var memory)
            || memory < 0)
        {
            return null;
        }

        if (!TryInt(capabilities, "vCPUsAvailable", out var available)
            || available < 1)
        {
            available = vCpus;
        }

        if (!TryDecimal(capabilities, "GPUs", out var gpus) || gpus < 0)
        {
            gpus = 0;
        }

        var architecture = CpuArchitecture.Unknown;
        if (capabilities.TryGetValue("CpuArchitectureType", out var type))
        {
            architecture = type.Trim().ToLowerInvariant() switch
            {
                "x64" => CpuArchitecture.X64,
                "arm64" => CpuArchitecture.Arm64,
                _ => CpuArchitecture.Unknown,
            };
        }

        var supportsScsi = true;
        var supportsNvme = false;
        if (capabilities.TryGetValue("DiskControllerTypes", out var controllers))
        {
            var tokens = controllers
                .Split(',', StringSplitOptions.TrimEntries
                    | StringSplitOptions.RemoveEmptyEntries);
            supportsScsi = tokens.Contains(
                "SCSI",
                StringComparer.OrdinalIgnoreCase);
            supportsNvme = tokens.Contains(
                "NVMe",
                StringComparer.OrdinalIgnoreCase);
        }

        var generations = capabilities.TryGetValue(
            "HyperVGenerations",
            out var generationText)
            ? generationText.Split(
                ',',
                StringSplitOptions.TrimEntries
                    | StringSplitOptions.RemoveEmptyEntries)
            : [];
        return new VmSizeInfo(
            name,
            GetString(item, "family") ?? string.Empty,
            vCpus,
            available,
            memory,
            gpus,
            generations,
            architecture,
            IsTrue(capabilities, "TrustedLaunchDisabled"),
            capabilities.TryGetValue(
                "ConfidentialComputingType",
                out var confidential)
                && !string.IsNullOrWhiteSpace(confidential),
            supportsScsi,
            supportsNvme,
            IsTrue(capabilities, "PremiumIO"),
            ParseRetirement(capabilities),
            ReadZones(item, region),
            ReadRestrictions(item, region));
    }

    private static bool LocatedIn(JsonElement item, string region)
    {
        if (!item.TryGetProperty("locations", out var locations)
            || locations.ValueKind != JsonValueKind.Array)
        {
            return true;
        }

        return locations
            .EnumerateArray()
            .Where(location => location.ValueKind == JsonValueKind.String)
            .Any(location => SameRegion(location.GetString(), region));
    }

    private static List<string> ReadZones(JsonElement item, string region)
    {
        var zones = new List<string>();
        if (!item.TryGetProperty("locationInfo", out var infos)
            || infos.ValueKind != JsonValueKind.Array)
        {
            return zones;
        }

        foreach (var info in infos.EnumerateArray())
        {
            if (info.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            var location = GetString(info, "location");
            if (location is not null && !SameRegion(location, region))
            {
                continue;
            }

            zones.AddRange(ReadStrings(info, "zones"));
        }

        return zones;
    }

    private static List<SkuRestriction> ReadRestrictions(
        JsonElement item,
        string region)
    {
        var result = new List<SkuRestriction>();
        if (!item.TryGetProperty("restrictions", out var restrictions)
            || restrictions.ValueKind != JsonValueKind.Array)
        {
            return result;
        }

        foreach (var restriction in restrictions.EnumerateArray())
        {
            if (restriction.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            var kind = GetString(restriction, "type")?.Trim().ToLowerInvariant()
                switch
            {
                "location" => (SkuRestrictionKind?)SkuRestrictionKind.Location,
                "zone" => SkuRestrictionKind.Zone,
                _ => null,
            };
            if (kind is null)
            {
                continue;
            }

            var values = ReadStrings(restriction, "values");
            var infoLocations = new List<string>();
            var infoZones = new List<string>();
            if (restriction.TryGetProperty("restrictionInfo", out var info)
                && info.ValueKind == JsonValueKind.Object)
            {
                infoLocations.AddRange(ReadStrings(info, "locations"));
                infoZones.AddRange(ReadStrings(info, "zones"));
            }

            var locations = values
                .Where(text => !IsZoneNumber(text))
                .Concat(infoLocations)
                .ToList();
            if (locations.Count > 0
                && !locations.Any(location => SameRegion(location, region)))
            {
                continue;
            }

            var zones = infoZones.Count > 0
                ? infoZones
                : values.Where(IsZoneNumber).ToList();
            result.Add(new SkuRestriction(
                kind.Value,
                zones,
                GetString(restriction, "reasonCode") ?? string.Empty));
        }

        return result;
    }

    private static Dictionary<string, string> ReadCapabilities(
        JsonElement item)
    {
        var result = new Dictionary<string, string>(
            StringComparer.OrdinalIgnoreCase);
        if (!item.TryGetProperty("capabilities", out var capabilities)
            || capabilities.ValueKind != JsonValueKind.Array)
        {
            return result;
        }

        foreach (var capability in capabilities.EnumerateArray())
        {
            if (capability.ValueKind != JsonValueKind.Object)
            {
                continue;
            }

            var name = GetString(capability, "name");
            if (string.IsNullOrWhiteSpace(name)
                || !capability.TryGetProperty("value", out var value))
            {
                continue;
            }

            var text = value.ValueKind == JsonValueKind.String
                ? value.GetString()
                : value.ToString();
            result.TryAdd(name.Trim(), text?.Trim() ?? string.Empty);
        }

        return result;
    }

    private static readonly string[] RetirementFormats =
    [
        "MM/dd/yyyy",
        "M/d/yyyy",
        "MM/dd/yyyy HH:mm:ss",
        "M/d/yyyy H:mm:ss",
        "yyyy-MM-dd",
        "yyyy-MM-dd'T'HH:mm:ss'Z'",
        "yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'",
    ];

    private static DateOnly? ParseRetirement(
        Dictionary<string, string> capabilities)
    {
        if (!capabilities.TryGetValue("RetirementDateUtc", out var text)
            || !DateTime.TryParseExact(
                text,
                RetirementFormats,
                CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal,
                out var date)
            || date.Year >= 9999)
        {
            return null;
        }

        return DateOnly.FromDateTime(date);
    }

    private static bool TryInt(
        Dictionary<string, string> capabilities,
        string name,
        out int value)
    {
        value = 0;
        return capabilities.TryGetValue(name, out var text)
            && int.TryParse(
                text,
                NumberStyles.Integer,
                CultureInfo.InvariantCulture,
                out value);
    }

    private static bool TryDecimal(
        Dictionary<string, string> capabilities,
        string name,
        out decimal value)
    {
        value = 0;
        return capabilities.TryGetValue(name, out var text)
            && decimal.TryParse(
                text,
                NumberStyles.Number,
                CultureInfo.InvariantCulture,
                out value);
    }

    private static bool IsTrue(
        Dictionary<string, string> capabilities,
        string name)
    {
        return capabilities.TryGetValue(name, out var text)
            && string.Equals(
                text,
                "true",
                StringComparison.OrdinalIgnoreCase);
    }

    private static bool SameRegion(string? left, string right)
    {
        return !string.IsNullOrWhiteSpace(left)
            && Normalization.Region(left, nameof(left)) == right;
    }

    private static bool IsZoneNumber(string text)
    {
        return text.Length > 0 && text.All(char.IsAsciiDigit);
    }

    private static string? GetString(JsonElement element, string name)
    {
        return element.TryGetProperty(name, out var value)
            && value.ValueKind == JsonValueKind.String
                ? value.GetString()
                : null;
    }

    private static List<string> ReadStrings(JsonElement element, string name)
    {
        var result = new List<string>();
        if (!element.TryGetProperty(name, out var array)
            || array.ValueKind != JsonValueKind.Array)
        {
            return result;
        }

        foreach (var item in array.EnumerateArray())
        {
            if (item.ValueKind == JsonValueKind.String
                && !string.IsNullOrWhiteSpace(item.GetString()))
            {
                result.Add(item.GetString()!.Trim());
            }
        }

        return result;
    }
}
