using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void BeheerRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/beheer/start", Beleid.BeheerLezen, c => MetBeheer(async b =>
            Inhoud(c, await b.StartAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/beheer/rollen", Beleid.BeheerLezen, c => MetBeheer(async b =>
            Inhoud(c, await b.RollenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/beheer/gezondheid", Beleid.BeheerLezen, c => MetBeheer(async b =>
            Inhoud(c, await b.GezondheidAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/beheer/koppelingen", Beleid.BeheerLezen, c => MetBeheer(async b =>
            Inhoud(c, await b.KoppelingenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/beheer/taal", Beleid.BeheerLezen, c => MetBeheer(async b =>
            Inhoud(c, await b.WeergaveAsync(c.Annuleren)))));

        BeheerOpdracht<VangrailsDto>(routes, "/api/beheer/vangrails",
            (b, o, c) => b.VangrailsAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        BeheerOpdracht<NieuweLeesrolDto>(routes, "/api/beheer/leesrollen",
            (b, o, c) => b.LeesrolAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        BeheerOpdracht<LeesrolIntrekkenDto>(routes, "/api/beheer/leesrollen/intrekken",
            (b, o, c) => b.LeesrolIntrekkenAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        BeheerOpdracht<NieuwPrivacyVerzoekDto>(routes, "/api/beheer/privacy",
            (b, o, c) => b.PrivacyAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        BeheerOpdracht<PrivacyAfhandelenDto>(routes, "/api/beheer/privacy/afhandelen",
            (b, o, c) => b.PrivacyAfhandelenAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
        BeheerOpdracht<TaalWeergaveDto>(routes, "/api/beheer/taal",
            (b, o, c) => b.WeergaveOpslaanAsync(o, c.Gebruiker, c.Nu, c.Annuleren));
    }

    private void BeheerOpdracht<T>(
        List<Route> routes,
        string pad,
        Func<IBeheerBron, T, VerzoekContext, ValueTask<OpdrachtResultaat>> uitvoeren)
        where T : class =>
        routes.Add(new("POST", pad, Beleid.Beheren, c => Opdracht<T>(c, opdracht => MetBeheer(async b => Uitkomst(await uitvoeren(b, opdracht, c))))));

    private ValueTask<ApiAntwoord> MetBeheer(Func<IBeheerBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _beheer is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_beheer);
}
