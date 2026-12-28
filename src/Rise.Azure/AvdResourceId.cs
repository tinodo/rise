namespace Rise.Azure;

/// <summary>
/// Controle en opbouw van de ARM-ID's van AVD-resources. Elke aanroep-URI wordt uit
/// een gecontroleerde ID opgebouwd.
/// </summary>
internal static class AvdResourceId
{
    /// <summary>
    /// De genormaliseerde ID en het geëscapete pad van één
    /// Microsoft.DesktopVirtualization-resource van het type <paramref name="type"/>.
    /// </summary>
    public static (string Id, string Path) Parse(
        string resourceId,
        string type,
        string parameterName)
    {
        var id = ArmResourceId.RequireRelative(resourceId, parameterName)
            .TrimEnd('/');
        var parts = id.Split('/');
        if (parts.Length != 9
            || !Is(parts[1], "subscriptions")
            || !Is(parts[3], "resourceGroups")
            || !Is(parts[5], "providers")
            || !Is(parts[6], "Microsoft.DesktopVirtualization")
            || !Is(parts[7], type)
            || !IsName(parts[2])
            || !IsName(parts[4])
            || !IsName(parts[8]))
        {
            throw new ArgumentException(
                $"The ID must name one Microsoft.DesktopVirtualization/{type} resource.",
                parameterName);
        }

        return (
            id,
            $"/subscriptions/{Uri.EscapeDataString(parts[2])}/resourceGroups/{Uri.EscapeDataString(parts[4])}/providers/Microsoft.DesktopVirtualization/{type}/{Uri.EscapeDataString(parts[8])}");
    }

    public static Uri Build(string path, string suffix = "") =>
        new($"{ArmHttpClient.ManagementEndpoint}{path}{suffix}?api-version={ArmApiVersions.DesktopVirtualization}");

    // "." and ".." survive escaping and would move the request to a parent resource.
    public static bool IsName(string segment) =>
        !string.IsNullOrWhiteSpace(segment)
        && segment is not ("." or "..");

    public static bool Is(string left, string right) =>
        string.Equals(left, right, StringComparison.OrdinalIgnoreCase);
}
