using Rise.App.Contracts;

namespace Rise.App.Domain;

/// <summary>
/// Zet de uitkomst van een examen om in een van de vijf uitkomsten van de statustaal.
/// De volgorde is bewust: een onhaalbare of ontbrekende voorwaarde wint van elke kans.
/// </summary>
public static class VerwachtingsBeoordelaar
{
    public static StatusTaal Beoordeel(
        double? kans,
        double doel,
        IReadOnlyCollection<FeedVoorwaarde> voorwaarden)
    {
        ArgumentNullException.ThrowIfNull(voorwaarden);

        if (voorwaarden.Any(v => v.Toestand == FeedVoorwaardeToestand.Onhaalbaar))
        {
            return StatusTaal.Onhaalbaar;
        }

        if (voorwaarden.Any(v => v.Toestand == FeedVoorwaardeToestand.Ontbreekt))
        {
            return StatusTaal.NietGekwalificeerd;
        }

        // Een toestand die het contract niet kent (een getal buiten de enum) is geen "in orde": liever Onbekend dan een kans.
        if (kans is null || voorwaarden.Any(v => v.Toestand == FeedVoorwaardeToestand.NietGemeten || !Enum.IsDefined(v.Toestand)))
        {
            return StatusTaal.Onbekend;
        }

        return kans.Value >= doel ? StatusTaal.OpDoel : StatusTaal.OnderDoel;
    }

    public static VerwachtingDto Maak(FeedExam examen, bool verouderd)
    {
        ArgumentNullException.ThrowIfNull(examen);

        var status = verouderd
            ? StatusTaal.Onbekend
            : Beoordeel(examen.Kans, examen.Doel, [.. examen.Voorwaarden]);

        // Bij NietGekwalificeerd, Onhaalbaar en Onbekend staat er geen getal: een getal zou iets beloven wat er niet is.
        var kans = status is StatusTaal.OpDoel or StatusTaal.OnderDoel ? examen.Kans : null;

        return new VerwachtingDto(
            examen.Id,
            examen.Naam,
            status,
            kans,
            examen.Doel,
            kans is null ? null : Negens.Vulling(kans.Value),
            Negens.Vulling(examen.Doel),
            Raming: true,
            [.. examen.Voorwaarden.Select(v => new VoorwaardeDto(v.Soort, v.Toestand, v.Onderwerp))]);
    }
}
