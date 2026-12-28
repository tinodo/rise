namespace Rise.Azure;

/// <summary>
/// De host pool van een examen. Elke aanroep-URI wordt uit deze gecontroleerde ID
/// opgebouwd.
/// </summary>
internal sealed class AvdHostPool
{
    private readonly string resourceId;
    private readonly string path;

    private AvdHostPool(string resourceId, string path)
    {
        this.resourceId = resourceId;
        this.path = path;
    }

    public static AvdHostPool Parse(string hostPoolResourceId)
    {
        var id = ArmResourceId.RequireRelative(
                hostPoolResourceId,
                nameof(hostPoolResourceId))
            .TrimEnd('/');
        var parts = id.Split('/');
        if (parts.Length != 9
            || !Is(parts[1], "subscriptions")
            || !Is(parts[3], "resourceGroups")
            || !Is(parts[5], "providers")
            || !Is(parts[6], "Microsoft.DesktopVirtualization")
            || !Is(parts[7], "hostPools")
            || !IsName(parts[2])
            || !IsName(parts[4])
            || !IsName(parts[8]))
        {
            throw new ArgumentException(
                "A host pool ID must name a Microsoft.DesktopVirtualization host pool.",
                nameof(hostPoolResourceId));
        }

        return new AvdHostPool(
            id,
            $"/subscriptions/{Uri.EscapeDataString(parts[2])}/resourceGroups/{Uri.EscapeDataString(parts[4])}/providers/Microsoft.DesktopVirtualization/hostPools/{Uri.EscapeDataString(parts[8])}");
    }

    public Uri HostPool() => Build(string.Empty);

    public Uri SessionHosts() => Build("/sessionHosts");

    public Uri RetrieveRegistrationToken() => Build("/retrieveRegistrationToken");

    /// <summary>
    /// De URI van één session host; weigert een ID die niet in deze host pool ligt.
    /// </summary>
    public Uri SessionHost(string sessionHostObjectId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionHostObjectId);
        var parts = sessionHostObjectId.Trim().Split('/');
        if (parts.Length != 11
            || !Is(string.Join('/', parts[..9]), resourceId)
            || !Is(parts[9], "sessionHosts")
            || !IsName(parts[10]))
        {
            throw new ArgumentException(
                "The session host ID does not name a session host of the exam's host pool.",
                nameof(sessionHostObjectId));
        }

        return Build($"/sessionHosts/{Uri.EscapeDataString(parts[10])}");
    }

    private Uri Build(string suffix) =>
        new($"{ArmHttpClient.ManagementEndpoint}{path}{suffix}?api-version={ArmApiVersions.DesktopVirtualization}");

    // "." and ".." survive escaping and would move the request to a parent resource.
    private static bool IsName(string segment) =>
        !string.IsNullOrWhiteSpace(segment)
        && segment is not ("." or "..");

    private static bool Is(string left, string right) =>
        string.Equals(left, right, StringComparison.OrdinalIgnoreCase);
}
