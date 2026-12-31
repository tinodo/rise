using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Demo;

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
            HttpVertaling.ClientSleutel(context.Connection.RemoteIpAddress?.ToString()))
        {
            Methode = context.Request.Method,
            Inhoud = HttpMethods.IsPost(context.Request.Method)
                ? await HttpVertaling.InhoudAsync(context.Request.Body, context.RequestAborted)
                : null,
            InhoudType = context.Request.ContentType,
            RiseKop = context.Request.Headers["X-Rise"].ToString() is { Length: > 0 } kop ? kop : null,
        };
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

        return Voorbeeldomgeving.Gebruiker(rollen.AsEnumerable());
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
