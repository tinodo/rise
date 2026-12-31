using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void AtelierRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/atelier/profielen", Beleid.AtelierLezen, c => MetAtelier(async a =>
            Inhoud(c, await a.ProfielenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/atelier/versies", Beleid.AtelierLezen, c => MetAtelier(async a =>
            Inhoud(c, await a.VersiesAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/atelier/apps", Beleid.AtelierLezen, c => MetAtelier(async a =>
            Inhoud(c, await a.AppsAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/atelier/aanvragen", Beleid.AtelierLezen, c => MetAtelier(async a =>
            Inhoud(c, await a.AanvragenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/atelier/proefzitting", Beleid.AtelierLezen, c => MetAtelier(async a =>
            Inhoud(c, await a.ProefzittingAsync(c.Verzoek.Waarde("profiel"), c.Nu, c.Annuleren)))));

        AtelierOpdracht<NieuweVersieDto>(routes, "/api/atelier/versies", Beleid.AtelierBeheren,
            (a, o, c) => a.VraagVersieAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<NieuwProfielDto>(routes, "/api/atelier/profielen", Beleid.AtelierBeheren,
            (a, o, c) => a.MaakProfielAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<AkkoordOpdrachtDto>(routes, "/api/atelier/akkoord", Beleid.AtelierGoedkeuren,
            (a, o, c) => a.KeurAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<IntrekkenDto>(routes, "/api/atelier/versies/intrekken", Beleid.AtelierIntrekken,
            (a, o, c) => a.TrekInAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<KiesVersieDto>(routes, "/api/atelier/profielen/versie", Beleid.AtelierIntrekken,
            (a, o, c) => a.KiesVersieAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<NieuweAppDto>(routes, "/api/atelier/apps", Beleid.AtelierBeheren,
            (a, o, c) => a.VraagAppAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<LicentieAantalDto>(routes, "/api/atelier/licenties", Beleid.AtelierLicentie,
            (a, o, c) => a.ZetLicentieAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<VraagLicentieDto>(routes, "/api/atelier/licenties/vragen", Beleid.AtelierBeheren,
            (a, o, c) => a.VraagLicentieAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<ProefStartDto>(routes, "/api/atelier/proefzitting/start", Beleid.Proefzitting,
            (a, o, c) => a.StartProefAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        AtelierOpdracht<ProefVinkDto>(routes, "/api/atelier/proefzitting/vink", Beleid.Proefzitting,
            (a, o, c) => a.VinkProefAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
    }

    private void AtelierOpdracht<T>(
        List<Route> routes,
        string pad,
        Beleid beleid,
        Func<IAtelierBron, T, VerzoekContext, ValueTask<OpdrachtResultaat>> uitvoeren)
        where T : class =>
        routes.Add(new("POST", pad, beleid, c => Opdracht<T>(c, opdracht => MetAtelier(async a => Uitkomst(await uitvoeren(a, opdracht, c))))));

    private ValueTask<ApiAntwoord> MetAtelier(Func<IAtelierBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _atelier is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_atelier);
}
