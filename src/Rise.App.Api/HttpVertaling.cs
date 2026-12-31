using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Web;
using Rise.App.Contracts;

namespace Rise.App.Api;

/// <summary>Een antwoord zoals een host het moet terugschrijven: status, alle koppen en de inhoud als bytes.</summary>
public sealed record HttpBericht(int Status, IReadOnlyDictionary<string, string> Koppen, byte[]? Inhoud);

/// <summary>
/// De vertaling van HTTP naar de API en terug, zonder typen van een host: de host levert methode, adres, koppen en
/// inhoud aan en schrijft het bericht terug zoals het hier staat.
/// </summary>
public static class HttpVertaling
{
    /// <summary>De sleutel voor de snelheidsbegrenzing: een afgeleide van het adres, zodat er geen adres in een log komt.</summary>
    public static string ClientSleutel(string? adres) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(adres is { Length: > 0 } ? adres : "onbekend")))[..16];

    /// <summary>
    /// Het adres van de beller uit X-Forwarded-For: de eerste waarde, zonder poort (een nieuwe verbinding heeft een
    /// nieuwe poort). Een beller kan deze kop zelf vullen; de begrenzing is dus een rem, geen beveiliging.
    /// </summary>
    public static string? DoorgestuurdAdres(string? kop)
    {
        var eerste = kop?.Split(',', 2)[0].Trim();
        if (string.IsNullOrEmpty(eerste))
        {
            return null;
        }

        return IPEndPoint.TryParse(eerste, out var punt) ? punt.Address.ToString() : eerste;
    }

    /// <summary>De inhoud van een POST, nooit meer dan een teken boven het maximum: te lang wordt door de API geweigerd.</summary>
    public static async ValueTask<string> InhoudAsync(Stream inhoud, CancellationToken cancellationToken)
    {
        using var lezer = new StreamReader(inhoud, Encoding.UTF8, leaveOpen: true);
        var buffer = new char[RiseApi.MaxInhoud + 1];
        var lengte = 0;
        int gelezen;
        while (lengte < buffer.Length
            && (gelezen = await lezer.ReadAsync(buffer.AsMemory(lengte), cancellationToken)) > 0)
        {
            lengte += gelezen;
        }

        return new string(buffer, 0, lengte);
    }

    /// <param name="kop">Geeft de waarde van een kop van het verzoek, of null als die er niet is.</param>
    public static async ValueTask<ApiVerzoek> VerzoekAsync(
        string methode,
        Uri adres,
        Func<string, string?> kop,
        Stream inhoud,
        Gebruiker? gebruiker,
        CancellationToken cancellationToken)
    {
        var parameters = HttpUtility.ParseQueryString(adres.Query);
        var query = parameters.AllKeys
            .OfType<string>()
            .ToDictionary(k => k, k => parameters[k] ?? string.Empty, StringComparer.OrdinalIgnoreCase);
        var isPost = string.Equals(methode, "POST", StringComparison.OrdinalIgnoreCase);

        return new ApiVerzoek(
            Uri.UnescapeDataString(adres.AbsolutePath),
            query,
            Leeg(kop("If-None-Match")),
            gebruiker,
            ClientSleutel(DoorgestuurdAdres(kop("X-Forwarded-For"))))
        {
            Methode = methode.ToUpperInvariant(),
            Inhoud = isPost ? await InhoudAsync(inhoud, cancellationToken) : null,
            InhoudType = Leeg(kop("Content-Type")),
            RiseKop = Leeg(kop("X-Rise")),
        };

        static string? Leeg(string? waarde) => string.IsNullOrEmpty(waarde) ? null : waarde;
    }

    /// <summary>Het antwoord van de API met de beveiligingskoppen van elke host erbij.</summary>
    public static HttpBericht Antwoord(ApiAntwoord antwoord)
    {
        ArgumentNullException.ThrowIfNull(antwoord);
        var koppen = new Dictionary<string, string>(BeveiligingsKoppen.Standaard, StringComparer.OrdinalIgnoreCase)
        {
            ["Cache-Control"] = "no-cache",
        };
        if (antwoord.ETag is not null)
        {
            koppen["ETag"] = antwoord.ETag;
        }

        foreach (var (naam, waarde) in antwoord.Koppen ?? new Dictionary<string, string>())
        {
            koppen[naam] = waarde;
        }

        if (antwoord.Body is null)
        {
            return new(antwoord.Status, koppen, null);
        }

        koppen["Content-Type"] = "application/json; charset=utf-8";
        return new(antwoord.Status, koppen, JsonSerializer.SerializeToUtf8Bytes(antwoord.Body, antwoord.Body.GetType(), RiseJson.Opties));
    }
}
