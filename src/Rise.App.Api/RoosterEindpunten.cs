using System.Globalization;
using Rise.App.Contracts;

namespace Rise.App.Api;

public sealed partial class RiseApi
{
    private void RoosterRoutes(List<Route> routes)
    {
        routes.Add(new("GET", "/api/rooster", Beleid.RoosterLezen, c => MetRooster(async r => Week(c) is var (ok, week) && !ok
            ? ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "week")
            : Inhoud(c, await r.OverzichtAsync(week, c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/rooster/examen/{id}", Beleid.RoosterLezen, c => MetRooster(async r =>
            Inhoud(c, await r.ExamenAsync(c.Route["id"], c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/rooster/keuzes", Beleid.RoosterLezen, c => MetRooster(async r =>
            Inhoud(c, await r.KeuzesAsync(c.Nu, c.Annuleren)))));
        routes.Add(new("GET", "/api/rooster/watals", Beleid.RoosterLezen, c => MetRooster(async r =>
            c.Verzoek.Waarde("examen") is { } examen
            && int.TryParse(c.Verzoek.Waarde("minuten"), NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out var minuten)
            && minuten is >= -120 and <= 120
                ? Inhoud(c, await r.WatAlsAsync(examen, minuten, c.Nu, c.Annuleren))
                : ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist, "minuten"))));
        routes.Add(new("GET", "/api/rooster/voorzieningen", Beleid.RoosterLezen, c => MetRooster(async r =>
            Inhoud(c, await r.VoorzieningenAsync(c.Nu, c.Annuleren)))));

        routes.Add(new("POST", "/api/rooster/schatting", Beleid.RoosterPlannen, c => Opdracht<NieuwExamenDto>(c, examen => MetRooster(async r =>
            await r.SchattingAsync(examen, c.Nu, c.Annuleren) is { } schatting
                ? ApiAntwoord.Ok(schatting)
                : ApiAntwoord.Fout(400, MeldingCode.VraagOnjuist)))));
        routes.Add(new("POST", "/api/rooster/examen", Beleid.RoosterPlannen, c => Opdracht<NieuwExamenDto>(c, examen => MetRooster(async r =>
            Uitkomst(await r.MaakExamenAsync(examen, c.Gebruiker, c.Nu, c.Annuleren))))));
        routes.Add(new("POST", "/api/rooster/import/voorbeeld", Beleid.RoosterPlannen, c => Opdracht<ImportOpdrachtDto>(c, opdracht => MetRooster(async r =>
            ApiAntwoord.Ok(await r.ImportVoorbeeldAsync(opdracht.Tekst, c.Nu, c.Annuleren))))));
        routes.Add(new("POST", "/api/rooster/import", Beleid.RoosterPlannen, c => Opdracht<ImportOpdrachtDto>(c, opdracht => MetRooster(async r =>
            Uitkomst(await r.ImporteerAsync(opdracht, c.Gebruiker, c.Nu, c.Annuleren))))));
        routes.Add(new("POST", "/api/rooster/voorziening", Beleid.VoorzieningenSchrijven, c => Opdracht<NieuweVoorzieningDto>(c, voorziening => MetRooster(async r =>
            Uitkomst(await r.VoegVoorzieningToeAsync(voorziening, c.Gebruiker, c.Nu, c.Annuleren))))));
        routes.Add(new("POST", "/api/rooster/actie", Beleid.RoosterPlannen, c => Opdracht<RoosterActieDto>(c, actie => MetRooster(async r =>
        {
            // Een examen annuleren mag niet elke planner: dat neemt de toetscoördinator of de platformbeheerder.
            if (actie.Actie == ActieSoort.Annuleren && Beleid.ExamenAnnuleren.Toets(c.Gebruiker) != BeleidUitkomst.Toegestaan)
            {
                return ApiAntwoord.Fout(403, MeldingCode.GeenRol);
            }

            return Uitkomst(await r.VoerActieUitAsync(actie, c.Gebruiker, c.Nu, c.Annuleren));
        }))));
    }

    private ValueTask<ApiAntwoord> MetRooster(Func<IRoosterBron, ValueTask<ApiAntwoord>> uitvoeren) =>
        _rooster is null
            ? ValueTask.FromResult(ApiAntwoord.Fout(503, MeldingCode.GeenGegevens))
            : uitvoeren(_rooster);

    private static (bool Ok, int? Week) Week(VerzoekContext context)
    {
        if (context.Verzoek.Waarde("week") is not { } tekst)
        {
            return (true, null);
        }

        return int.TryParse(tekst, NumberStyles.None, CultureInfo.InvariantCulture, out var week) && week is >= 1 and <= 53
            ? (true, week)
            : (false, null);
    }
}
