using Rise.App.Contracts;

namespace Rise.App.Demo;

internal sealed record Leesrol(
    string Id,
    string Faculteit,
    DateOnly Van,
    DateOnly Tot,
    DateOnly GeldigTot,
    DateTimeOffset Gegeven,
    string Door,
    DateTimeOffset? Ingetrokken = null);

internal sealed record Privacyverzoek(
    string Id,
    string Code,
    PrivacySoort Soort,
    DateOnly Ontvangen,
    DateTimeOffset Vastgelegd,
    PrivacyUitkomst Uitkomst = PrivacyUitkomst.Open,
    DateTimeOffset? Afgehandeld = null);

internal sealed record Wijziging(DateTimeOffset Tijdstip, string Door, BerichtDto Bericht);

internal sealed record Examenactie(string ExamenId, DateTimeOffset Tijdstip, string Door);

internal sealed record Leerkeuze(bool Overnemen, DateTimeOffset Tijdstip, string Door);

/// <summary>De instellingen en het beheer; een vangrail geldt vanaf het moment van wijzigen.</summary>
internal sealed record BeheerStaat(
    VangrailsDto Vangrails,
    TaalWeergaveDto Weergave,
    IReadOnlyList<Leesrol> Leesrollen,
    IReadOnlyList<Privacyverzoek> Privacy,
    IReadOnlyList<Wijziging> Wijzigingen);

/// <summary>Wat er in Inzicht is gedaan.</summary>
internal sealed record InzichtStaat(
    IReadOnlyList<Examenactie> Apparaten,
    IReadOnlyList<Examenactie> Opslag,
    IReadOnlyList<Examenactie> AtelierVoorstellen,
    Leerkeuze? Leerkeuze);

internal sealed class Beheerboek
{
    /// <summary>De instellingen waarmee de voorbeeldinstelling begint.</summary>
    public static VangrailsDto Beginvangrails { get; } =
        new(0.99, 400, 5, 90, 30, ZoekKenmerk.Studentnummer, 365, AutopilotNiveau.Adviseren);

    public VangrailsDto Vangrails { get; set; } = Beginvangrails;

    public TaalWeergaveDto Weergave { get; set; } = new(StandaardTaal.Nl, GroepWoord.Groep, PlekWoord.Plek);

    public List<Leesrol> Leesrollen { get; } =
    [
        new(
            "lr-1",
            Voorbeeldinstelling.Betawetenschappen,
            new(2026, 12, 1),
            new(2027, 1, 31),
            new(2027, 2, 28),
            Demotijd.Op(new(2026, 12, 7), new(11, 40)),
            Voorbeeldinstelling.Security),
    ];

    public List<Privacyverzoek> Privacy { get; } =
    [
        new(
            "PV-2026-001",
            "M-021",
            PrivacySoort.Inzage,
            new(2026, 12, 14),
            Demotijd.Op(new(2026, 12, 14), new(10, 5)),
            PrivacyUitkomst.Afgehandeld,
            Demotijd.Op(new(2026, 12, 22), new(15, 20))),
    ];

    public List<Wijziging> Wijzigingen { get; } =
    [
        new(Demotijd.Op(new(2026, 12, 7), new(11, 30)), Voorbeeldinstelling.Security, BerichtDto.Van(BerichtSoort.BeheerBudget, 400m)),
        new(Demotijd.Op(new(2026, 12, 7), new(11, 30)), Voorbeeldinstelling.Security, BerichtDto.Van(BerichtSoort.BeheerLaagsteDoel, Argument.Procent(0.99))),
    ];

    public List<Examenactie> Apparaten { get; } = [];

    public List<Examenactie> Opslag { get; } = [];

    public List<Examenactie> AtelierVoorstellen { get; } = [];

    public Leerkeuze? Leerkeuze { get; set; }

    public BeheerStaat Kopie() => new(Vangrails, Weergave, [.. Leesrollen], [.. Privacy], [.. Wijzigingen]);

    public InzichtStaat Inzicht() => new([.. Apparaten], [.. Opslag], [.. AtelierVoorstellen], Leerkeuze);
}
