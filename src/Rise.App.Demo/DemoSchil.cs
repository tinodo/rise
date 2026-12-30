using System.Text.RegularExpressions;
using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Zoeken en meldingen van de balk bovenin, op dezelfde voorbeeldwereld als het rooster.</summary>
public sealed partial class DemoSchil(DemoWereld wereld) : ISchilBron
{
    private static readonly TimeOnly Meldmoment = new(7, 0);
    private static readonly TimeOnly Startcontrole = new(9, 0);

    public ValueTask<IReadOnlyList<ZoekTrefferDto>> ZoekAsync(string vraag, DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var beeld = wereld.Lees();
        var examens = beeld.Examens
            .Where(e => Bevat(e.Naam, vraag))
            .OrderBy(e => e.Begin)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .Select(e => new ZoekTrefferDto(ZoekSoort.Examen, e.Naam, $"/rooster/examen/{e.Id}"));
        var groepen = beeld.Examens
            .Where(e => e.Gepubliceerd)
            .SelectMany(e => e.Groepen)
            .Select(g => g.Naam)
            .Where(n => Bevat(n, vraag))
            .Distinct(StringComparer.Ordinal)
            .Order(StringComparer.Ordinal)
            .Select(n => new ZoekTrefferDto(ZoekSoort.Groep, n, $"/regie/zaal?groep={Uri.EscapeDataString(n)}"));
        var netwerken = Voorbeeldinstelling.Netwerken
            .Where(n => Bevat(n.Naam, vraag))
            .Select(n => new ZoekTrefferDto(ZoekSoort.Netwerk, n.Naam, "/capaciteit/netwerken"));
        IEnumerable<ZoekTrefferDto> plekken = Plekcode().IsMatch(vraag)
            ? [new(ZoekSoort.Plek, vraag.ToUpperInvariant(), $"/regie/zoeken?plek={vraag.ToUpperInvariant()}")]
            : [];

        IReadOnlyList<ZoekTrefferDto> treffers = [.. plekken, .. examens, .. groepen, .. netwerken];
        return ValueTask.FromResult(treffers);
    }

    public ValueTask<IReadOnlyList<NotificatieDto>> NotificatiesAsync(DateTimeOffset nu, CancellationToken cancellationToken)
    {
        var stand = new Examenstand(wereld.Lees(), nu.ToOffset(Demotijd.Offset));
        var moment = Demotijd.Op(stand.Vandaag, Meldmoment);
        if (moment > stand.Nu)
        {
            moment = moment.AddDays(-1);
        }

        var komend = stand.Gepubliceerd
            .Where(e => e.Begin > stand.Nu)
            .OrderBy(e => e.Begin)
            .ThenBy(e => e.Naam, StringComparer.Ordinal)
            .ToList();
        var meldingen = new List<NotificatieDto>();
        foreach (var examen in komend)
        {
            if (stand.Verwachting(examen).Status is StatusTaal.OnderDoel or StatusTaal.Onhaalbaar)
            {
                meldingen.Add(new(
                    $"onderdoel-{examen.Id}",
                    moment,
                    BerichtDto.Van(BerichtSoort.NotificatieOnderDoel, examen.Naam),
                    $"/rooster/examen/{examen.Id}"));
            }
        }

        foreach (var examen in komend)
        {
            var ontbreekt = stand.Voorwaarden(examen).FirstOrDefault(v => v.Toestand == FeedVoorwaardeToestand.Ontbreekt);
            if (ontbreekt is not null)
            {
                meldingen.Add(new(
                    $"voorwaarde-{examen.Id}",
                    moment,
                    ontbreekt.Soort == VoorwaardeSoort.ImageGoedgekeurd
                        ? BerichtDto.Van(BerichtSoort.NotificatieImage, examen.Naam, ontbreekt.Onderwerp ?? string.Empty)
                        : BerichtDto.Van(BerichtSoort.NotificatieVoorwaarde, examen.Naam, ontbreekt.Onderwerp ?? string.Empty),
                    $"/rooster/examen/{examen.Id}"));
            }
        }

        var controles = stand.Gepubliceerd
            .Select(e => e.Dag.AddDays(-1))
            .Where(dag => Demotijd.Op(dag, Startcontrole) > stand.Nu)
            .Order()
            .ToList();
        if (controles.Count > 0)
        {
            meldingen.Add(new(
                $"startcontrole-{controles[0]:yyyyMMdd}",
                moment,
                BerichtDto.Van(BerichtSoort.NotificatieStartcontrole, controles[0], Startcontrole),
                "/rooster"));
        }

        return ValueTask.FromResult<IReadOnlyList<NotificatieDto>>(meldingen);
    }

    private static bool Bevat(string tekst, string deel) => tekst.Contains(deel, StringComparison.CurrentCultureIgnoreCase);

    /// <summary>Een plekcode zoals A-017.</summary>
    [GeneratedRegex(@"^[A-Za-z]-\d{1,4}$")]
    private static partial Regex Plekcode();
}
