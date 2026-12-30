using Rise.App.Contracts;

namespace Rise.App.Api;

/// <summary>De ingelogde gebruiker, zoals de host hem aanlevert. De API bewaart geen identiteit.</summary>
public sealed record Gebruiker(string Code, IReadOnlySet<string> Rollen);

/// <param name="ClientSleutel">Een afgeleide sleutel per beller (geen IP-adres in een log), voor de snelheidsbegrenzing.</param>
public sealed record ApiVerzoek(
    string Pad,
    IReadOnlyDictionary<string, string> Query,
    string? IfNoneMatch,
    Gebruiker? Gebruiker,
    string ClientSleutel)
{
    public string Methode { get; init; } = "GET";

    /// <summary>De inhoud van een POST; de host leest nooit meer dan <see cref="RiseApi.MaxInhoud"/> tekens.</summary>
    public string? Inhoud { get; init; }

    public string? InhoudType { get; init; }

    /// <summary>De waarde van de kop X-Rise: een eigen kop die een formulier op een andere site niet kan zetten.</summary>
    public string? RiseKop { get; init; }

    public string? Waarde(string naam) =>
        Query.TryGetValue(naam, out var waarde) && !string.IsNullOrWhiteSpace(waarde) ? waarde : null;
}

public sealed record ApiAntwoord(
    int Status,
    object? Body = null,
    string? ETag = null,
    IReadOnlyDictionary<string, string>? Koppen = null)
{
    public static ApiAntwoord Ok(object body, string? etag = null) => new(200, body, etag);

    public static ApiAntwoord NietGewijzigd(string etag) => new(304, null, etag);

    public static ApiAntwoord Fout(int status, MeldingCode code, IReadOnlyDictionary<string, string>? koppen = null) =>
        new(status, new MeldingDto(code), null, koppen);

    public static ApiAntwoord Fout(int status, MeldingCode code, string? veld, BerichtDto? bericht = null) =>
        new(status, new MeldingDto(code, veld, bericht));
}
