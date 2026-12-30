using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void InzichtRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/inzicht/rapport", Beleid.InzichtLezen, c => MetInzicht(async a =>
            Inhoud(c, await a.RapportAsync(c.Gebruiker, c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/inzicht/kosten", Beleid.InzichtCijfers, c => MetInzicht(async a =>
            Inhoud(c, await a.KostenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/inzicht/bewijs", Beleid.InzichtLezen, c => MetInzicht(async a =>
            Inhoud(c, await a.CertificatenAsync(c.Gebruiker, c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/inzicht/certificaat/{id}", Beleid.InzichtLezen, c => MetInzicht(async a =>
            Inhoud(c, await a.CertificaatAsync(c.Route["id"], c.Gebruiker, c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/inzicht/leren", Beleid.InzichtCijfers, c => MetInzicht(async a =>
            Inhoud(c, await a.LerenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/inzicht/audit", Beleid.InzichtAudit, c => MetInzicht(async a =>
            Inhoud(c, await a.AuditAsync(c.Nu, c.Annuleren)))));

        InzichtOpdracht<ApparatenOpruimenDto>(routes, "/api/inzicht/apparaten", Beleid.ApparatenOpruimen,
            (a, o, c) => a.ApparatenOpruimenAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        InzichtOpdracht<OpslagOpnieuwDto>(routes, "/api/inzicht/opslag", Beleid.InzichtBeheren,
            (a, o, c) => a.OpslagOpnieuwAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        InzichtOpdracht<LeerKeuzeDto>(routes, "/api/inzicht/leren/voorstel", Beleid.InzichtBeheren,
            (a, o, c) => a.LeerKeuzeAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        InzichtOpdracht<AtelierVoorstelDto>(routes, "/api/inzicht/atelier-voorstel", Beleid.InzichtBeheren,
            (a, o, c) => a.AtelierVoorstelAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
    }

    private void InzichtOpdracht<T>(
        List<Route> routes,
        string pad,
        Beleid beleid,
        Func<IInzichtBron, T, VerzoekContext, ValueTask<OpdrachtResultaat>> uitvoeren)
        where T : class =>
        routes.Add(new("POST", pad, beleid, c => Opdracht<T>(c, opdracht => MetInzicht(async a => Uitkomst(await uitvoeren(a, opdracht, c))))));

    private ValueTask<ApiAntwoord> MetInzicht(Func<IInzichtBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _inzicht is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_inzicht);
}
