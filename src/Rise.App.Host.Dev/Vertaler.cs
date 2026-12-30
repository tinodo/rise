using System.Security.Cryptography;
using System.Text;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Host.Dev;

public sealed class DevOpties
{
    /// <summary>De waarde van <see cref="Feed"/> die een vast bestand afspeelt in plaats van de voorbeeldwereld.</summary>
    public const string Replay = "Replay";

    /// <summary>
    /// Waar de gegevens vandaan komen: "Voorbeeld" (een werkende voorbeeldwereld in het geheugen) of "Replay" (een vast
    /// bestand, alleen de agenda). In beide gevallen wordt niets in Azure gedaan.
    /// </summary>
    public string Feed { get; set; } = "Voorbeeld";

    /// <summary>De rollen van de ontwikkelaar. Leeg betekent: ingelogd zonder rol.</summary>
    public string[] Rollen { get; set; } = [Contracts.Rollen.Platformbeheerder];

    /// <summary>
    /// Laat een test of een ontwikkelaar de rollen per verzoek kiezen met de kop X-Dev-Rollen
    /// (komma's tussen de rollen, "-" voor geen rol, "anoniem" voor niet ingelogd).
    /// </summary>
    public bool RollenKopToegestaan { get; set; } = true;
}

/// <summary>Zet een HTTP-verzoek om in een ApiVerzoek en schrijft het ApiAntwoord terug. De host bevat geen eigen logica.</summary>
public static class Vertaler
{
    public const string RollenKop = "X-Dev-Rollen";

    public static async ValueTask<ApiVerzoek> VerzoekAsync(HttpContext context, DevOpties dev)
    {
        var query = context.Request.Query.ToDictionary(k => k.Key, k => k.Value.ToString(), StringComparer.OrdinalIgnoreCase);
        return new ApiVerzoek(
            context.Request.Path.Value ?? string.Empty,
            query,
            context.Request.Headers.IfNoneMatch.ToString() is { Length: > 0 } etag ? etag : null,
            Gebruiker(context, dev),
            ClientSleutel(context))
        {
            Methode = context.Request.Method,
            Inhoud = await InhoudAsync(context),
            InhoudType = context.Request.ContentType,
            RiseKop = context.Request.Headers["X-Rise"].ToString() is { Length: > 0 } kop ? kop : null,
        };
    }

    /// <summary>De inhoud van een POST, nooit meer dan een teken boven het maximum: te lang wordt door de API geweigerd.</summary>
    private static async ValueTask<string?> InhoudAsync(HttpContext context)
    {
        if (!HttpMethods.IsPost(context.Request.Method))
        {
            return null;
        }

        using var lezer = new StreamReader(context.Request.Body, Encoding.UTF8);
        var buffer = new char[RiseApi.MaxInhoud + 1];
        var lengte = 0;
        int gelezen;
        while (lengte < buffer.Length
            && (gelezen = await lezer.ReadAsync(buffer.AsMemory(lengte), context.RequestAborted)) > 0)
        {
            lengte += gelezen;
        }

        return new string(buffer, 0, lengte);
    }

    private static Gebruiker? Gebruiker(HttpContext context, DevOpties dev)
    {
        var rollen = dev.Rollen;
        if (dev.RollenKopToegestaan && context.Request.Headers.TryGetValue(RollenKop, out var kop))
        {
            var tekst = kop.ToString().Trim();
            if (string.Equals(tekst, "anoniem", StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }

            rollen = tekst == "-" ? [] : tekst.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        }

        return new Gebruiker("M-DEV00000", new HashSet<string>(rollen, StringComparer.Ordinal));
    }

    private static string ClientSleutel(HttpContext context)
    {
        var adres = context.Connection.RemoteIpAddress?.ToString() ?? "onbekend";
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(adres)))[..16];
    }

    public static IResult Schrijf(HttpContext context, ApiAntwoord antwoord)
    {
        context.Response.Headers.CacheControl = "no-cache";
        if (antwoord.ETag is not null)
        {
            context.Response.Headers.ETag = antwoord.ETag;
        }

        if (antwoord.Koppen is not null)
        {
            foreach (var (naam, waarde) in antwoord.Koppen)
            {
                context.Response.Headers[naam] = waarde;
            }
        }

        return antwoord.Body is null
            ? Results.StatusCode(antwoord.Status)
            : Results.Json(antwoord.Body, RiseJson.Opties, statusCode: antwoord.Status);
    }
}
