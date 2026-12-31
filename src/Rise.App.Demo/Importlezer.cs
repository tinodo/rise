using System.Globalization;
using Rise.App.Contracts;

namespace Rise.App.Demo;

internal sealed record Importregel(ImportRegelDto Regel, NieuwExamenDto? Aanvraag, IReadOnlyList<string> Netwerken);

/// <summary>
/// Leest geplakte regels uit Excel: Examen, Datum, Start, Duur, Aantal en Profiel, gescheiden door tabs of puntkomma's.
/// </summary>
internal static class Importlezer
{
    private const int Kolommen = 6;
    private static readonly string[] KopWoorden = ["Examen", "Exam"];

    public static List<Importregel> Lees(string? tekst, Examenstand stand)
    {
        var regels = (tekst ?? string.Empty)
            .Split('\n')
            .Select((regel, i) => (Nummer: i + 1, Cellen: Splits(regel.TrimEnd('\r'))))
            .Where(r => r.Cellen.Any(c => c.Length > 0))
            .ToList();
        // Een kopregel uit het sjabloon, in het Nederlands of Engels, telt niet mee.
        if (regels.Count > 0 && KopWoorden.Contains(regels[0].Cellen[0], StringComparer.OrdinalIgnoreCase))
        {
            regels.RemoveAt(0);
        }

        var gelezen = regels.Select(r => Ontleed(r.Nummer, r.Cellen, stand)).ToList();

        // De verwachting telt de hele lijst mee: samen kunnen ze een dag vol maken.
        var nieuw = gelezen
            .Where(r => r.Aanvraag is not null)
            .Select(r => DemoRooster.AlsExamen(
                $"import-{r.Regel.Regel}",
                r.Aanvraag!,
                r.Netwerken,
                stand.Beeld.Beheer.Vangrails.ReservePercentage,
                stand.Atelier.Profiel(r.Aanvraag!.ProfielId).Gpu))
            .ToDictionary(e => e.Id);
        List<Examen> wereld = [.. stand.Gepubliceerd, .. nieuw.Values];
        return [.. gelezen.Select(r => nieuw.TryGetValue($"import-{r.Regel.Regel}", out var examen)
            ? r with { Regel = r.Regel with { Verwachting = stand.Verwachting(examen, wereld), Opmerking = Licenties(stand, examen, wereld) } }
            : r)];
    }

    private static BerichtDto Licenties(Examenstand stand, Examen examen, IReadOnlyList<Examen> wereld) =>
        stand.Atelier.OntbrekendeLicentie(examen, wereld) is not { } tekort ? BerichtDto.Van(BerichtSoort.ImportOk)
        : tekort.Aantal is null ? BerichtDto.Van(BerichtSoort.ImportLicentie, tekort.Naam)
        : BerichtDto.Van(BerichtSoort.ImportLicentieTeWeinig, tekort.Naam);

    private static string[] Splits(string regel) =>
        [.. regel.Split(regel.Contains('\t', StringComparison.Ordinal) ? '\t' : ';').Select(c => c.Trim())];

    private static Importregel Ontleed(int nummer, string[] cellen, Examenstand stand)
    {
        string Cel(int i) => i < cellen.Length ? cellen[i] : string.Empty;

        DateOnly? dag = DateOnly.TryParseExact(Cel(1), ["dd-MM-yyyy", "d-M-yyyy"], CultureInfo.InvariantCulture, DateTimeStyles.None, out var d) ? d : null;
        TimeOnly? start = TimeOnly.TryParseExact(Cel(2), ["HH:mm", "H:mm"], CultureInfo.InvariantCulture, DateTimeStyles.None, out var t) ? t : null;
        int? duur = TimeSpan.TryParseExact(Cel(3), ["h\\:mm", "hh\\:mm"], CultureInfo.InvariantCulture, out var s)
            && s.TotalMinutes is >= DemoRooster.MinDuur and <= DemoRooster.MaxDuur
                ? (int)s.TotalMinutes
                : null;
        int? aantal = int.TryParse(Cel(4), NumberStyles.None, CultureInfo.InvariantCulture, out var n) && n is >= 1 and <= DemoRooster.MaxPlekken
            ? n
            : null;
        var profiel = stand.Atelier.Profielen.FirstOrDefault(p => p.Naam.Equals(Cel(5), StringComparison.OrdinalIgnoreCase));

        var naam = Cel(0);
        BerichtDto? fout = null;
        if (cellen.Length != Kolommen || naam.Length is 0 or > DemoRooster.MaxNaam)
        {
            fout = BerichtDto.Van(BerichtSoort.ImportKolommen);
        }
        else if (dag is null || dag < DemoRooster.VroegsteDag(stand))
        {
            fout = BerichtDto.Van(BerichtSoort.ImportDatum);
        }
        else if (start is null)
        {
            fout = BerichtDto.Van(BerichtSoort.ImportTijd);
        }
        else if (duur is null)
        {
            fout = BerichtDto.Van(BerichtSoort.ImportDuur);
        }
        else if (aantal is null)
        {
            fout = BerichtDto.Van(BerichtSoort.ImportAantal);
        }
        else if (profiel is null)
        {
            fout = BerichtDto.Van(BerichtSoort.ImportProfiel, Cel(5));
        }

        NieuwExamenDto? aanvraag = null;
        IReadOnlyList<string> netwerken = [];
        if (fout is null)
        {
            netwerken = profiel!.Gpu ? ["n-west"] : [.. stand.Boekbaar.Select(x => x.Id)];
            aanvraag = new(
                naam,
                dag!.Value,
                start!.Value,
                duur!.Value,
                profiel.Id,
                aantal!.Value,
                [.. netwerken.Select(id => Voorbeeldinstelling.Netwerk(id).Naam)],
                Math.Max(DemoRooster.StandaardDoel, stand.Beeld.Beheer.Vangrails.LaagsteDoel));
        }

        var opmerking = fout ?? BerichtDto.Van(BerichtSoort.ImportOk);
        return new(
            new(nummer, naam, dag, start, duur, aantal, Cel(5), profiel?.Id, null, opmerking, fout is not null),
            aanvraag,
            netwerken);
    }
}
