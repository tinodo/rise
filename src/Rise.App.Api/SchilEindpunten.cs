using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private const int MaxZoekTekst = 80;

    private void SchilRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/ik", Beleid.Aangemeld, Ik));
        routes.Add(new("GET", "/api/zoek", Beleid.Aangemeld, Zoeken));
        routes.Add(new("GET", "/api/meldingen", Beleid.Aangemeld, Meldingen));
    }

    private async ValueTask<ApiAntwoord> Ik(VerzoekContext context)
    {
        var rollen = context.Gebruiker.Rollen.Where(Rollen.Alle.Contains).Order(StringComparer.Ordinal).ToList();
        var weergave = _beheer is null ? null : await _beheer.WeergaveAsync(context.Annuleren);
        return Inhoud(context, new IkDto(context.Gebruiker.Code, rollen, RolToegang.Apps(rollen), _opties.Voorbeeldgegevens, weergave));
    }

    private async ValueTask<ApiAntwoord> Zoeken(VerzoekContext context)
    {
        if (_schil is null)
        {
            return ApiAntwoord.Fout(503, MeldingCode.GeenGegevens);
        }

        var vraag = context.Verzoek.Waarde("q")?.Trim() ?? string.Empty;
        if (vraag.Length > MaxZoekTekst)
        {
            return ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "q");
        }

        var treffers = vraag.Length < 2
            ? []
            : await _schil.ZoekAsync(vraag, context.Nu, context.Annuleren);
        return Inhoud(context, new ZoekResultaatDto([.. Toegankelijk(context, treffers, t => t.Pad).Take(8)]));
    }

    private async ValueTask<ApiAntwoord> Meldingen(VerzoekContext context)
    {
        if (_schil is null)
        {
            return ApiAntwoord.Fout(503, MeldingCode.GeenGegevens);
        }

        var meldingen = await _schil.NotificatiesAsync(context.Nu, context.Annuleren);
        return Inhoud(context, new NotificatiesDto([.. Toegankelijk(context, meldingen, m => m.Pad)]));
    }

    /// <summary>Alleen wat naar een app wijst die de gebruiker mag zien.</summary>
    private static IEnumerable<T> Toegankelijk<T>(VerzoekContext context, IEnumerable<T> items, Func<T, string> pad)
    {
        var apps = RolToegang.Apps(context.Gebruiker.Rollen);
        return items.Where(item => AppVanPad(pad(item)) is { } app && apps.Contains(app));
    }

    private static RiseApp? AppVanPad(string pad) => pad.Split('/', '?').ElementAtOrDefault(1) switch
    {
        "rooster" => RiseApp.Rooster,
        "regie" => RiseApp.Regiekamer,
        "capaciteit" or "agenda" => RiseApp.Capaciteit,
        "atelier" => RiseApp.Atelier,
        "inzicht" => RiseApp.Inzicht,
        "beheer" => RiseApp.Beheer,
        "mijn" => RiseApp.MijnExamen,
        _ => null,
    };
}
