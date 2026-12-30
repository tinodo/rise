using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void MijnExamenRoutes(List<Route> routes) =>
        routes.Add(new("GET", "/api/mijnexamen", Beleid.MijnExamenLezen, async c =>
            _mijnExamen is null
                ? ApiAntwoord.Fout(503, MeldingCode.GeenGegevens)
                : Inhoud(c, await _mijnExamen.MijnExamenAsync(c.Gebruiker, c.Nu, c.Annuleren))));
}
