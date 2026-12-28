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
        var (id, path) = AvdResourceId.Parse(
            hostPoolResourceId,
            "hostPools",
            nameof(hostPoolResourceId));
        return new AvdHostPool(id, path);
    }

    public Uri HostPool() => AvdResourceId.Build(path);

    public Uri SessionHosts() => AvdResourceId.Build(path, "/sessionHosts");

    public Uri RetrieveRegistrationToken() =>
        AvdResourceId.Build(path, "/retrieveRegistrationToken");

    /// <summary>
    /// De URI van één session host; weigert een ID die niet in deze host pool ligt.
    /// </summary>
    public Uri SessionHost(string sessionHostObjectId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionHostObjectId);
        var parts = sessionHostObjectId.Trim().Split('/');
        if (parts.Length != 11
            || !AvdResourceId.Is(string.Join('/', parts[..9]), resourceId)
            || !AvdResourceId.Is(parts[9], "sessionHosts")
            || !AvdResourceId.IsName(parts[10]))
        {
            throw new ArgumentException(
                "The session host ID does not name a session host of the exam's host pool.",
                nameof(sessionHostObjectId));
        }

        return AvdResourceId.Build(path, $"/sessionHosts/{Uri.EscapeDataString(parts[10])}");
    }
}
