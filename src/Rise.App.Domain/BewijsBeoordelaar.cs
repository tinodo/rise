namespace Rise.App.Domain;

using Rise.App.Contracts;

public enum BewijsLaag
{
    /// <summary>Proef per netwerk: pad en scheiding, niet de capaciteit.</summary>
    Netwerkproef = 1,

    /// <summary>Alle plekken van de groep aangemeld en gezond.</summary>
    BureaubladenKlaar = 2,

    /// <summary>Aanmelden en de apps van het profiel op een steekproef.</summary>
    KlaarVoorToegang = 3,
}

public enum BewijsToestand
{
    Geldig,
    Verouderd,
    Ontbreekt,
}

/// <param name="Laag">De bewijslaag.</param>
/// <param name="Sleutel">Voor laag 1 het netwerk-ID; voor de andere lagen de groep.</param>
/// <param name="Tijdstip">Het moment van de meting; de geldigheid wordt bij het lezen berekend.</param>
/// <param name="Geldigheid">Hoe lang de meting geldt.</param>
/// <param name="Ongeldig">Image, netwerkconfiguratie of beleid is sindsdien veranderd.</param>
public sealed record BewijsMeting(
    BewijsLaag Laag,
    string Sleutel,
    DateTimeOffset Tijdstip,
    TimeSpan Geldigheid,
    bool Ongeldig = false);

/// <param name="Tijdstip">Het oudste moment van de metingen die de laag dragen: daar hangt de geldigheid van af.</param>
/// <param name="GeldigSinds">Het laatste moment van die metingen: sinds dan is de laag compleet.</param>
public sealed record BewijsLaagBeoordeling(BewijsLaag Laag, BewijsToestand Toestand, DateTimeOffset? Tijdstip, DateTimeOffset? GeldigSinds);

public sealed record BewijsBeoordeling(
    IReadOnlyList<BewijsLaagBeoordeling> Lagen,
    bool BewezenGereed,
    DateTimeOffset? GereedSinds);

/// <summary>
/// Bewezen gereed is laag 1 voor elk gebruikt netwerk plus laag 2 en 3, alle drie geldig.
/// Het bewijs bewaart alleen een tijdstip; de geldigheid wordt hier bij het lezen berekend.
/// </summary>
public static class BewijsBeoordelaar
{
    public static BewijsBeoordeling Beoordeel(
        IReadOnlyCollection<string> gebruikteNetwerken,
        string groep,
        IEnumerable<BewijsMeting> metingen,
        DateTimeOffset nu)
    {
        ArgumentNullException.ThrowIfNull(gebruikteNetwerken);
        ArgumentNullException.ThrowIfNull(metingen);
        var lijst = metingen.ToList();

        var netwerken = gebruikteNetwerken
            .Select(netwerk => Beoordeel(lijst.Where(m => m.Laag == BewijsLaag.Netwerkproef && m.Sleutel == netwerk), nu))
            .ToList();
        var laag1 = gebruikteNetwerken.Count == 0
            ? new BewijsLaagBeoordeling(BewijsLaag.Netwerkproef, BewijsToestand.Ontbreekt, null, null)
            : Samenvatten(BewijsLaag.Netwerkproef, netwerken);
        var laag2 = Beoordeel(BewijsLaag.BureaubladenKlaar, lijst.Where(m => m.Laag == BewijsLaag.BureaubladenKlaar && m.Sleutel == groep), nu);
        var laag3 = Beoordeel(BewijsLaag.KlaarVoorToegang, lijst.Where(m => m.Laag == BewijsLaag.KlaarVoorToegang && m.Sleutel == groep), nu);

        var lagen = new[] { laag1, laag2, laag3 };
        var gereed = lagen.All(l => l.Toestand == BewijsToestand.Geldig);
        return new BewijsBeoordeling(lagen, gereed, gereed ? lagen.Max(l => l.GeldigSinds) : null);
    }

    private static BewijsLaagBeoordeling Beoordeel(BewijsLaag laag, IEnumerable<BewijsMeting> metingen, DateTimeOffset nu)
    {
        var laatste = metingen.OrderByDescending(m => m.Tijdstip).FirstOrDefault();
        if (laatste is null)
        {
            return new BewijsLaagBeoordeling(laag, BewijsToestand.Ontbreekt, null, null);
        }

        var geldig = !laatste.Ongeldig && nu - laatste.Tijdstip <= laatste.Geldigheid && laatste.Tijdstip <= nu;
        return new BewijsLaagBeoordeling(laag, geldig ? BewijsToestand.Geldig : BewijsToestand.Verouderd, laatste.Tijdstip, laatste.Tijdstip);
    }

    private static BewijsLaagBeoordeling Beoordeel(IEnumerable<BewijsMeting> metingen, DateTimeOffset nu) =>
        Beoordeel(BewijsLaag.Netwerkproef, metingen, nu);

    private static BewijsLaagBeoordeling Samenvatten(BewijsLaag laag, IReadOnlyList<BewijsLaagBeoordeling> delen)
    {
        var toestand = delen.Any(d => d.Toestand == BewijsToestand.Ontbreekt)
            ? BewijsToestand.Ontbreekt
            : delen.Any(d => d.Toestand == BewijsToestand.Verouderd)
                ? BewijsToestand.Verouderd
                : BewijsToestand.Geldig;
        return new BewijsLaagBeoordeling(laag, toestand, delen.Min(d => d.Tijdstip), delen.Max(d => d.GeldigSinds));
    }

    public static BewijsDto NaarDto(this BewijsBeoordeling beoordeling)
    {
        ArgumentNullException.ThrowIfNull(beoordeling);
        return new BewijsDto(
            [.. beoordeling.Lagen.Select(l => new BewijsLaagDto(
                l.Laag switch
                {
                    BewijsLaag.Netwerkproef => BewijsLaagSoort.Netwerkproef,
                    BewijsLaag.BureaubladenKlaar => BewijsLaagSoort.BureaubladenKlaar,
                    _ => BewijsLaagSoort.KlaarVoorToegang,
                },
                l.Toestand switch
                {
                    BewijsToestand.Geldig => BewijsToestandDto.Geldig,
                    BewijsToestand.Verouderd => BewijsToestandDto.Verouderd,
                    _ => BewijsToestandDto.Ontbreekt,
                },
                l.Tijdstip))],
            beoordeling.BewezenGereed,
            beoordeling.GereedSinds);
    }
}
