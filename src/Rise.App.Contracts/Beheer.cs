namespace Rise.App.Contracts;

/// <summary>De stappen om RISE bij een instelling in te richten.</summary>
public enum StartStap
{
    Verbinden = 0,
    Rechten = 1,
    Ontdekken = 2,
    Netwerken = 3,
    Plan = 4,
    Proef = 5,
}

/// <summary>Wat er geregeld moet zijn voordat het eerste echte examen kan.</summary>
public enum StartVoorwaarde
{
    Toestemming = 0,
    Rollen = 1,
    Netwerken = 2,
    Privacy = 3,
    Dienstrooster = 4,
    Teams = 5,
}

public enum GezondheidsOnderdeel
{
    Planner = 0,
    Capaciteitsboek = 1,
    Wachter = 2,
    Toetssysteem = 3,
    Aanmelddienst = 4,
    WeesScanner = 5,
}

/// <summary>Een onderdeel zonder meting is onbekend, nooit gezond.</summary>
public enum OnderdeelStand
{
    Gezond = 0,
    Verouderd = 1,
    Onbekend = 2,
}

/// <summary>De momenten van een examendag waarop RISE wakker wordt en zichzelf controleert.</summary>
public enum WakkerStap
{
    Wakker = 0,
    WachterZiet = 1,
    Opbouw = 2,
    Examenmap = 3,
    Proef = 4,
    Start = 5,
}

public enum KoppelingSoort
{
    Toetssysteem = 0,
    Teams = 1,
    Aanmelddienst = 2,
    ResourceGraph = 3,
    Quotum = 4,
    CostManagement = 5,
    Rapportmail = 6,
}

public enum StandaardTaal
{
    Nl = 0,
    En = 1,
}

/// <summary>Het woord van de instelling voor een groep.</summary>
public enum GroepWoord
{
    Groep = 0,
    Zaal = 1,
    Klas = 2,
}

/// <summary>Het woord van de instelling voor een plek.</summary>
public enum PlekWoord
{
    Plek = 0,
    Stoel = 1,
    Werkplek = 2,
}

public enum PrivacySoort
{
    Inzage = 0,
    Wissen = 1,
    Correctie = 2,
}

public enum PrivacyUitkomst
{
    Open = 0,
    Afgehandeld = 1,
    Afgewezen = 2,
}

public sealed record TaalWeergaveDto(StandaardTaal Taal, GroepWoord Groep, PlekWoord Plek);

public sealed record StartStapDto(StartStap Stap, StapStand Stand, BerichtDto? Resultaat, int Minuten, DateTimeOffset? Gedaan);

public sealed record StartVoorwaardeDto(StartVoorwaarde Soort, bool Gedaan, int Minuten);

public sealed record StartNetwerkDto(string Naam, string Regio, string Subnet, bool Aangewezen, bool TeKlein);

public sealed record BeheerStartDto(
    IReadOnlyList<StartStapDto> Stappen,
    int Stap,
    int MinutenTeGaan,
    IReadOnlyList<StartVoorwaardeDto> Voorwaarden,
    IReadOnlyList<StartNetwerkDto> Netwerken,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

/// <summary>De vangrails van de instelling: elke grens is een keuze en elke wijziging wordt gelogd.</summary>
public sealed record VangrailsDto(
    double LaagsteDoel,
    int BudgetPerExamen,
    int ReservePercentage,
    int LogboekDagen,
    int NaamkoppelingDagen,
    ZoekKenmerk? ZoekKenmerk,
    int RapportmailDagen,
    AutopilotNiveau Autopilot);

/// <summary>Een rol met de medewerkers die hem hebben; toewijzen gebeurt in Entra, niet in RISE.</summary>
public sealed record RolRegelDto(string Rol, IReadOnlyList<string> Medewerkers);

/// <summary>Alleen lezen voor de examencommissie: één faculteit, één periode, met een einddatum.</summary>
public sealed record LeesrolDto(
    string Id,
    string Faculteit,
    DateOnly Van,
    DateOnly Tot,
    DateOnly GeldigTot,
    DateTimeOffset Gegeven,
    string Door);

public sealed record PrivacyVerzoekDto(
    string Id,
    string Code,
    PrivacySoort Soort,
    DateOnly Ontvangen,
    DateOnly Termijn,
    PrivacyUitkomst Uitkomst);

public sealed record WijzigingDto(DateTimeOffset Tijdstip, string Door, BerichtDto Bericht);

public sealed record RollenDto(
    IReadOnlyList<RolRegelDto> Rollen,
    VangrailsDto Vangrails,
    IReadOnlyList<LeesrolDto> Leesrollen,
    IReadOnlyList<string> Faculteiten,
    IReadOnlyList<PrivacyVerzoekDto> Privacyverzoeken,
    IReadOnlyList<WijzigingDto> Wijzigingen,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record WakkerStapDto(WakkerStap Stap, DateTimeOffset Tijdstip, bool Gedaan);

public sealed record OnderdeelDto(
    GezondheidsOnderdeel Soort,
    OnderdeelStand Stand,
    DateTimeOffset? LaatsteTeken,
    BerichtDto? Gegevens);

public sealed record GezondheidDto(
    bool Wakker,
    DateOnly? Examendag,
    DateTimeOffset? VolgendeWakker,
    IReadOnlyList<WakkerStapDto> Tijdlijn,
    IReadOnlyList<OnderdeelDto> Onderdelen,
    DateTimeOffset GemetenOp,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record KoppelingDto(
    KoppelingSoort Soort,
    OnderdeelStand Stand,
    DateTimeOffset? LaatsteSignaal,
    BerichtDto? Uitleg);

public sealed record KoppelingenDto(
    IReadOnlyList<KoppelingDto> Koppelingen,
    ZoekKenmerk? ZoekKenmerk,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record NieuweLeesrolDto(string Faculteit, DateOnly Van, DateOnly Tot, DateOnly GeldigTot);

public sealed record LeesrolIntrekkenDto(string Id);

public sealed record NieuwPrivacyVerzoekDto(string Code, PrivacySoort Soort, DateOnly Ontvangen);

public sealed record PrivacyAfhandelenDto(string Id, PrivacyUitkomst Uitkomst);
