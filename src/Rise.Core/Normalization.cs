namespace Rise.Core;

internal static class Normalization
{
    public static string SubscriptionId(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        var trimmed = value.Trim();
        return Guid.TryParse(trimmed, out var guid)
            ? guid.ToString("D")
            : trimmed.ToLowerInvariant();
    }

    public static string Region(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        return new string(value.Where(character =>
            !char.IsWhiteSpace(character))
            .ToArray())
            .ToLowerInvariant();
    }

    public static string RequiredText(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        return value.Trim();
    }

    public static string PreferredPoolId(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        var trimmed = value.Trim();
        var separator = trimmed.IndexOf('|', StringComparison.Ordinal);
        if (separator < 0)
        {
            return Guid.TryParse(trimmed, out var guid)
                ? guid.ToString("D")
                : trimmed;
        }

        var subscription = trimmed[..separator];
        if (!Guid.TryParse(subscription, out var parsed))
        {
            return trimmed;
        }

        return parsed.ToString("D") + trimmed[separator..];
    }

    public static string VmSize(string value, string parameterName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(value, parameterName);
        return value.Trim().ToLowerInvariant();
    }
}
