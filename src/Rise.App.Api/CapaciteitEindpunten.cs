using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void CapaciteitRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/capaciteit/netwerken", Beleid.CapaciteitLezen, c => MetCapaciteit(async b =>
            Inhoud(c, await b.NetwerkenAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/capaciteit/netwerkverzoek/{id}", Beleid.CapaciteitLezen, c => MetCapaciteit(async b =>
            Inhoud(c, await b.VerzoekAsync(c.Route["id"], c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/capaciteit/quotum", Beleid.CapaciteitLezen, c => MetCapaciteit(async b =>
            Inhoud(c, await b.QuotumAsync(c.Nu, c.Annuleren)))));

        routes.Add(new("POST", "/api/capaciteit/netwerk/aanwijzen", Beleid.NetwerkenSchrijven, c => Opdracht<NetwerkOpdrachtDto>(c, opdracht => MetCapaciteit(async b =>
            Uitkomst(await b.WijsAanAsync(opdracht, c.Gebruiker, c.Nu, c.Annuleren))))));
        routes.Add(new("POST", "/api/capaciteit/netwerkverzoek", Beleid.NetwerkenSchrijven, c => Opdracht<NetwerkOpdrachtDto>(c, opdracht => MetCapaciteit(async b =>
            Uitkomst(await b.MaakVerzoekAsync(opdracht, c.Gebruiker, c.Nu, c.Annuleren))))));
    }

    private ValueTask<ApiAntwoord> MetCapaciteit(Func<ICapaciteitBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _capaciteit is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_capaciteit);
}
