using System.Globalization;
using System.Text.Json;
using Rise.App.Contracts;

namespace Rise.App.Api;

internal sealed record VerzoekContext(
    ApiVerzoek Verzoek,
    IReadOnlyDictionary<string, string> Route,
    DateTimeOffset Nu,
    CancellationToken Annuleren)
{
    public Gebruiker Gebruiker => Verzoek.Gebruiker ?? throw new InvalidOperationException("Een beveiligd eindpunt zonder gebruiker.");
}

internal sealed record Route(string Methode, string Patroon, Beleid Beleid, Func<VerzoekContext, ValueTask<ApiAntwoord>> Uitvoeren)
{
    private readonly string[] _delen = Patroon.Split('/', StringSplitOptions.RemoveEmptyEntries);

    public IReadOnlyDictionary<string, string>? Past(string methode, string pad)
    {
        if (!string.Equals(Methode, methode, StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        var delen = pad.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (delen.Length != _delen.Length)
        {
            return null;
        }

        var waarden = new Dictionary<string, string>(StringComparer.Ordinal);
        for (var i = 0; i < delen.Length; i++)
        {
            if (_delen[i] is ['{', .., '}'])
            {
                waarden[_delen[i][1..^1]] = Uri.UnescapeDataString(delen[i]);
            }
            else if (!string.Equals(_delen[i], delen[i], StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }
        }

        return waarden;
    }
}

public sealed partial class RiseApi
{
    /// <summary>Het langste bericht dat een POST mag bevatten, in tekens.</summary>
    public const int MaxInhoud = 64 * 1024;

    /// <summary>De kop met het moment waarop het antwoord is berekend; ook bij 304, zodat de ETag stabiel blijft.</summary>
    public const string NuKop = "X-Rise-Nu";

    private List<Route>? _routes;

    private List<Route> Routes => _routes ??= MaakRoutes();

    private List<Route> MaakRoutes()
    {
        var routes = new List<Route>
        {
            new("GET", "/api/agenda", Beleid.CapaciteitLezen, c => Agenda(c.Verzoek, c.Annuleren)),
            new("GET", "/api/verwachtingen", Beleid.CapaciteitLezen, c => Verwachtingen(c.Verzoek, c.Annuleren)),
            new("GET", "/api/health", Beleid.Open, c => Gezondheid(c.Annuleren)),
        };
        SchilRoutes(routes);
        RoosterRoutes(routes);
        CapaciteitRoutes(routes);
        RegieRoutes(routes);
        AtelierRoutes(routes);
        MijnExamenRoutes(routes);
        InzichtRoutes(routes);
        BeheerRoutes(routes);
        return routes;
    }

    /// <summary>
    /// Alle eindpunten op een plek: methode en pad kiezen de route, daarna dezelfde volgorde als altijd
    /// (snelheidsbegrenzing, beleid, gegevens).
    /// </summary>
    public async ValueTask<ApiAntwoord> VerwerkAsync(ApiVerzoek verzoek, CancellationToken cancellationToken)
    {
        ArgumentNullException.ThrowIfNull(verzoek);
        foreach (var route in Routes)
        {
            if (route.Past(verzoek.Methode, verzoek.Pad) is not { } waarden)
            {
                continue;
            }

            DateTimeOffset? gevraagd = null;
            if (verzoek.Waarde("op") is { } op)
            {
                if (!DateTimeOffset.TryParse(op, CultureInfo.InvariantCulture, DateTimeStyles.None, out var moment))
                {
                    return ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "op");
                }

                gevraagd = _opties.TijdreizenToegestaan ? moment : null;
            }

            var nu = _klok.Nu(gevraagd);
            var antwoord = await Beveiligd(route.Beleid, verzoek, () => route.Uitvoeren(new VerzoekContext(verzoek, waarden, nu, cancellationToken)));
            if (antwoord.Status is 200 or 304)
            {
                var koppen = antwoord.Koppen?.ToDictionary(k => k.Key, k => k.Value) ?? [];
                koppen[NuKop] = nu.ToString("yyyy-MM-ddTHH:mm:sszzz", CultureInfo.InvariantCulture);
                antwoord = antwoord with { Koppen = koppen };
            }

            return antwoord;
        }

        return ApiAntwoord.Fout(404, MeldingCode.OnbekendEindpunt);
    }

    /// <summary>Een GET-antwoord met ETag: ongewijzigde inhoud geeft 304.</summary>
    private static ApiAntwoord Inhoud(VerzoekContext context, object? inhoud)
    {
        if (inhoud is null)
        {
            return ApiAntwoord.Fout(404, MeldingCode.NietGevonden);
        }

        var etag = ETag(inhoud);
        return string.Equals(context.Verzoek.IfNoneMatch, etag, StringComparison.Ordinal)
            ? ApiAntwoord.NietGewijzigd(etag)
            : ApiAntwoord.Ok(inhoud, etag);
    }

    /// <summary>
    /// Leest de inhoud van een opdracht. Alleen JSON met de kop X-Rise: 1 (tegen verzoeken van een andere site), begrensd
    /// in lengte, en streng gelezen: wat niet klopt is een 400, geen gok.
    /// </summary>
    private static async ValueTask<ApiAntwoord> Opdracht<T>(VerzoekContext context, Func<T, ValueTask<ApiAntwoord>> uitvoeren)
        where T : class
    {
        var verzoek = context.Verzoek;
        if (!string.Equals(verzoek.RiseKop, "1", StringComparison.Ordinal)
            || verzoek.InhoudType is null
            || !verzoek.InhoudType.StartsWith("application/json", StringComparison.OrdinalIgnoreCase)
            || string.IsNullOrWhiteSpace(verzoek.Inhoud)
            || verzoek.Inhoud.Length > MaxInhoud)
        {
            return ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "inhoud");
        }

        T? opdracht;
        try
        {
            opdracht = JsonSerializer.Deserialize<T>(verzoek.Inhoud, RiseJson.FeedOpties);
        }
        catch (JsonException fout)
        {
            return ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, fout.Path);
        }

        return opdracht is null ? ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "inhoud") : await uitvoeren(opdracht);
    }

    private static ApiAntwoord Uitkomst(OpdrachtResultaat resultaat) => resultaat switch
    {
        { Gedaan: { } gedaan } => ApiAntwoord.Ok(gedaan),
        { Geweigerd: { } regel } => ApiAntwoord.Fout(409, MeldingCode.NietToegestaan, resultaat.Veld, regel),
        _ => ApiAntwoord.Fout(404, MeldingCode.NietGevonden),
    };
}
