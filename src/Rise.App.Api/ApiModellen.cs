namespace Rise.App.Api;

public static class Rollen
{
    public const string Platformbeheerder = "Platformbeheerder";
    public const string Toetscoordinator = "Toetscoordinator";
    public const string Examenleider = "Examenleider";
    public const string Examenregisseur = "Examenregisseur";
}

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
}

/// <summary>Waarom een verzoek mislukte. Een code, geen tekst: de browser kiest de woorden per taal.</summary>
public enum MeldingCode
{
    NietIngelogd = 0,
    GeenRol = 1,
    TeVeelVerzoeken = 2,
    GeenGegevens = 3,
    VraagOnjuist = 4,
    OnbekendEindpunt = 5,
}

public sealed record MeldingDto(MeldingCode Code);
