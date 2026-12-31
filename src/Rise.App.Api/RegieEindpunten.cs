using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void RegieRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/regie/nu", Beleid.RegieOverzicht, c => MetRegie(async r =>
            Inhoud(c, await r.NuAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/zaal", Beleid.RegieOverzicht, c => MetRegie(async r =>
            Inhoud(c, await r.ZaalAsync(
                c.Verzoek.Waarde("examen"),
                c.Verzoek.Waarde("groep"),
                c.Verzoek.Waarde("weergave") == "lijst",
                c.Nu,
                c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/besluit", Beleid.RegieOverzicht, c => MetRegie(async r =>
            Inhoud(c, await r.BesluitAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/muur", Beleid.RegieOverzicht, c => MetRegie(async r =>
            Inhoud(c, await r.MuurAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/examenmap", Beleid.RegieOverzicht, c => MetRegie(async r =>
            Inhoud(c, await r.ExamenmapAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/groep", Beleid.Zaalstand, c => MetRegie(async r =>
            Inhoud(c, await r.GroepAsync(c.Verzoek.Waarde("examen"), c.Verzoek.Waarde("groep"), c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/regie/zoeken", Beleid.RegieZoeken, c => MetRegie(async r =>
            Inhoud(c, await r.ZoekenAsync(c.Verzoek.Waarde("plek"), c.Nu, c.Annuleren)))));

        RegieOpdracht<MapBevestigenDto>(routes, "/api/regie/examenmap/bevestigen", Beleid.ExamenmapBevestigen,
            (r, o, c) => r.BevestigExamenmapAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<VervangOpdrachtDto>(routes, "/api/regie/plek/vervangen", Beleid.PlekVervangen,
            (r, o, c) => r.VervangAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<VerlengOpdrachtDto>(routes, "/api/regie/plek/verlengen", Beleid.Verlengen,
            (r, o, c) => r.VerlengAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<VerlengOpdrachtDto>(routes, "/api/regie/plek/verlengvoorstel", Beleid.VerlengingVoorstellen,
            (r, o, c) => r.StelVerlengingVoorAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<VoorstelToekennenDto>(routes, "/api/regie/plek/voorstel/toekennen", Beleid.Verlengen,
            (r, o, c) => r.KenVoorstelToeAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<HulpOpdrachtDto>(routes, "/api/regie/hulp", Beleid.Zaalstand,
            (r, o, c) => r.VraagHulpAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<GezienOpdrachtDto>(routes, "/api/regie/hulp/gezien", Beleid.RegieOverzicht,
            (r, o, c) => r.MarkeerGezienAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<BesluitKeuzeDto>(routes, "/api/regie/besluit", Beleid.Beslissen,
            (r, o, c) => r.KiesBesluitAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<ZaalberichtOpdrachtDto>(routes, "/api/regie/besluit/zaalbericht", Beleid.Beslissen,
            (r, o, c) => r.StuurZaalberichtAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<IncidentKeuzeDto>(routes, "/api/regie/incident", Beleid.Beslissen,
            (r, o, c) => r.KiesIncidentAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        RegieOpdracht<ZoekOpdrachtDto>(routes, "/api/regie/zoeken", Beleid.RegieZoeken,
            (r, o, c) => r.ZoekStudentAsync(o, c.Gebruiker, c.Nu, c.Annuleren));

        // De identiteit gaat met POST: de plek en de reden staan niet in een adres of een logregel van de server.
        routes.Add(new("POST", "/api/regie/identiteit", Beleid.RegieZoeken, c => Opdracht<IdentiteitOpdrachtDto>(c, opdracht => MetRegie(async r =>
            await r.IdentiteitAsync(opdracht, c.Gebruiker, c.Nu, c.Annuleren) is { } identiteit
                ? ApiAntwoord.Ok(identiteit)
                : ApiAntwoord.Fout(404, MeldingCode.NietGevonden)))));
    }

    private void RegieOpdracht<T>(
        List<Route> routes,
        string pad,
        Beleid beleid,
        Func<IRegieBron, T, VerzoekContext, ValueTask<OpdrachtResultaat>> uitvoeren)
        where T : class =>
        routes.Add(new("POST", pad, beleid, c => Opdracht<T>(c, opdracht => MetRegie(async r => Uitkomst(await uitvoeren(r, opdracht, c))))));

    private ValueTask<ApiAntwoord> MetRegie(Func<IRegieBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _regie is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_regie);
}
