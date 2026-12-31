namespace Rise.App.Contracts;

/// <summary>Wat een plek op een moment doet. De kleur en het symbool volgen hieruit.</summary>
public enum PlekToestand
{
    Bezig = 0,
    Klaar = 1,
    Aandacht = 2,
    Probleem = 3,
    Reserve = 4,
    NietKlaar = 5,
    Afgelopen = 6,
}

/// <summary>De groep van de reserveplekken in een antwoord; het scherm zet er de tekst bij.</summary>
public static class RegieGroepen
{
    public const string Reserve = "reserve";
}

/// <summary>Waarom een plek aandacht vraagt of nog niet klaar is.</summary>
public enum PlekPunt
{
    Geen = 0,
    VerbindingVerbroken = 1,
    TrageReactie = 2,
    ToepassingStartNiet = 3,
    GeenCapaciteit = 4,
    WordtGemaakt = 5,
    WordtVervangen = 6,
}

/// <summary>Hoe ver de automatische piloot mag gaan.</summary>
public enum AutopilotNiveau
{
    Waarnemen = 0,
    Adviseren = 1,
    Handelen = 2,
}

/// <summary>De reden bij een handeling aan een plek: een code, nooit vrije tekst.</summary>
public enum RedenCode
{
    StudentMeldtProbleem = 1,
    VerzoekVanStudent = 2,
    VerzoekVanSurveillant = 3,
    Incident = 4,
    Anders = 5,
}

/// <summary>Wat er speelde bij reden Anders: ook een code uit een lijst.</summary>
public enum SubRedenCode
{
    Examenvoorziening = 1,
    Plaatswissel = 2,
    VerkeerdeIndeling = 3,
    Controle = 4,
    Noodsituatie = 5,
}

public static class RedenRegel
{
    /// <summary>Elke reden komt uit de lijst; bij Anders hoort altijd een subcode, bij de andere nooit.</summary>
    public static bool Klopt(RedenCode reden, SubRedenCode? subreden) =>
        Enum.IsDefined(reden)
        && (reden == RedenCode.Anders ? subreden is { } code && Enum.IsDefined(code) : subreden is null);
}

/// <summary>Het kenmerk waarop de instelling een student laat zoeken.</summary>
public enum ZoekKenmerk
{
    Studentnummer = 0,
    Aanmeldnaam = 1,
    MedewerkerId = 2,
}

/// <summary>Wat er over een plek is vastgelegd in het logboek van de servicedesk.</summary>
public enum ZoekHandeling
{
    Gezocht = 0,
    IdentiteitGetoond = 1,
    Vervangen = 2,
    VerlengingVoorgesteld = 3,
    Verlengd = 4,
}

public enum BesluitOptie
{
    ReserveInzetten = 0,
    ElderVersnellen = 1,
    StartUitstellen = 2,
    GroepSplitsen = 3,
}

public enum IncidentOptie
{
    PlekkenVervangen = 0,
    VorigeVersie = 1,
    NaarReserve = 2,
}

public sealed record PlekTellingDto(int Bezig, int Klaar, int Aandacht, int Probleem, int Reserve, int NietKlaar);

/// <summary>Hoe lang een vervanging in dit netwerk duurde, met het aantal pogingen waarop dat is gemeten.</summary>
public sealed record DuurDto(int MinMinuten, int MaxMinuten, int Pogingen);

public sealed record RegieExamenDto(
    string Id,
    string Naam,
    TimeOnly Start,
    TimeOnly Einde,
    int Plekken,
    bool Gpu,
    ExamenFase Fase,
    BewijsDto Bewijs,
    PlekTellingDto Telling);

public sealed record RegieExamenKeuzeDto(string Id, string Naam, TimeOnly Start);

/// <param name="OokInGroep">Hoeveel andere plekken in dezelfde groep aandacht vragen.</param>
public sealed record UitzonderingDto(
    string ExamenId,
    string Examen,
    string Plek,
    string Groep,
    string Netwerk,
    PlekToestand Toestand,
    PlekPunt Punt,
    DateTimeOffset Sinds,
    int OokInGroep,
    DuurDto? Vervangen);

public sealed record OpenBesluitDto(string Id, string Examen, int Plekken, string Eigenaar, DateTimeOffset UiterlijkeKeuzetijd);

public sealed record RegieIncidentKortDto(string Id, string ExamenId, string Examen, string Groep, BerichtDto Omschrijving, int Plekken, DateTimeOffset Sinds, bool Gekozen);

public sealed record VoorstelDto(string Id, string ExamenId, string Examen, string Plek, int Minuten, RedenCode Reden, string Door, DateTimeOffset Tijdstip, SubRedenCode? Subreden = null);

public sealed record HulpvraagDto(string Id, string ExamenId, string Examen, string Groep, string? Plek, DateTimeOffset Tijdstip, DateTimeOffset? GezienOp);

public sealed record RegieRegelDto(DateTimeOffset Tijdstip, BerichtDto Bericht);

/// <summary>Alleen in de voorbeeldomgeving: een moment waarop iets te zien is.</summary>
public sealed record VoorbeeldMomentDto(BerichtDto Naam, DateTimeOffset Moment);

public sealed record RegieNuDto(
    AutopilotNiveau Autopilot,
    IReadOnlyList<RegieExamenDto> Examens,
    IReadOnlyList<UitzonderingDto> Uitzonderingen,
    IReadOnlyList<OpenBesluitDto> Besluiten,
    IReadOnlyList<RegieIncidentKortDto> Incidenten,
    IReadOnlyList<VoorstelDto> Voorstellen,
    IReadOnlyList<HulpvraagDto> Hulpvragen,
    IReadOnlyList<RegieRegelDto> Gedaan,
    DateTimeOffset GemetenOp,
    DateOnly? EerstvolgendeDag,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record RegieGroepDto(string Naam, string Netwerk, PlekTellingDto Telling, bool Reserve);

public sealed record RegieNetwerkDto(string Naam, string Regio, PlekTellingDto Telling, DuurDto Vervangen);

public sealed record RegiePlekDto(
    string Code,
    PlekToestand Toestand,
    PlekPunt Punt,
    string Groep,
    string Netwerk,
    TimeOnly Einde,
    DateTimeOffset? Sinds,
    DateTimeOffset? Gemaakt,
    bool Vervangbaar,
    DuurDto Vervangen);

/// <param name="LaterPlekken">Hoeveel plekken later eindigen dan de rest, door extra tijd.</param>
public sealed record RegieGroepDetailDto(
    string Naam,
    string Netwerk,
    int Plekken,
    TimeOnly Einde,
    int LaterPlekken,
    TimeOnly? LaterEinde,
    IReadOnlyList<RegiePlekDto> Stoelen);

/// <summary>Een kenmerk dat plekken met een fout delen, met de aantallen bij de plekken zonder fout.</summary>
public sealed record KenmerkDto(BerichtDto Kenmerk, int MetFout, int MetFoutVan, int Zonder, int ZonderVan);

public sealed record IncidentOptieDto(IncidentOptie Optie, bool Advies, int Plekken, int Tekort, DuurDto? Duur, decimal? Raming, BerichtDto Gevolg);

public sealed record RegieIncidentDto(
    string Id,
    BerichtDto Omschrijving,
    DateTimeOffset Sinds,
    int Plekken,
    IReadOnlyList<KenmerkDto> Gemeen,
    IReadOnlyList<IncidentOptieDto> Opties,
    IncidentOptie? Gekozen,
    string? GekozenDoor,
    DateTimeOffset? GekozenOp);

/// <param name="Lijst">Alle plekken; alleen gevuld in de lijstweergave.</param>
public sealed record RegieZaalDto(
    RegieExamenDto? Examen,
    IReadOnlyList<RegieExamenKeuzeDto> Examens,
    IReadOnlyList<RegieGroepDto> Groepen,
    IReadOnlyList<RegieNetwerkDto> Netwerken,
    RegieGroepDetailDto? Groep,
    IReadOnlyList<RegiePlekDto>? Lijst,
    RegieIncidentDto? Incident,
    DateTimeOffset GemetenOp,
    DateOnly? EerstvolgendeDag,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

/// <param name="Laat">Het klaar-moment kan na de start vallen.</param>
public sealed record BesluitOptieDto(
    BesluitOptie Optie,
    bool Advies,
    bool Beperkt,
    int Plekken,
    int Rest,
    DateTimeOffset KlaarVroegst,
    DateTimeOffset KlaarLaatst,
    DateTimeOffset UiterlijkeKeuzetijd,
    bool Mogelijk,
    bool Laat,
    decimal? Raming,
    IReadOnlyList<BerichtDto> Gevolgen,
    BerichtDto Conceptbericht);

public sealed record BesluitGroepDto(string Groep, string Netwerk, int Plekken, int Klaar, DateTimeOffset? BewezenOm);

public sealed record RegieBesluitDto(
    string Id,
    string ExamenId,
    string Examen,
    TimeOnly Start,
    string Groep,
    string Netwerk,
    int Tekort,
    IReadOnlyList<BerichtDto> Oorzaak,
    string Eigenaar,
    DateTimeOffset UiterlijkeKeuzetijd,
    IReadOnlyList<BesluitOptieDto> Opties,
    IReadOnlyList<BesluitGroepDto> Groepen,
    BesluitOptie? Gekozen,
    string? GekozenDoor,
    DateTimeOffset? GekozenOp,
    DateTimeOffset? ZaalberichtVerstuurdOp);

public sealed record RegieBesluitenDto(
    RegieBesluitDto? Besluit,
    DateTimeOffset GemetenOp,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record ZoekUitslagDto(string ExamenId, string Examen, RegiePlekDto Plek, DateTimeOffset LaatsteLevensteken);

public sealed record ZoekLogregelDto(DateTimeOffset Tijdstip, string Door, string Plek, ZoekHandeling Handeling, RedenCode? Reden, SubRedenCode? Subreden = null);

/// <param name="Beschikbaar">Zoeken op een student kan pas als het kenmerk is gekozen en de koppeling is getest.</param>
public sealed record RegieZoekenDto(
    bool Beschikbaar,
    ZoekKenmerk Kenmerk,
    int BewaarDagen,
    IReadOnlyList<ZoekLogregelDto> Vandaag,
    ZoekUitslagDto? Plek,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record IdentiteitDto(BerichtDto Naam);

/// <summary>Wat een surveillant van een plek ziet: geen netwerk, geen naam, geen reden.</summary>
public sealed record ZaalPlekDto(string Code, PlekToestand Toestand);

public sealed record ZaalGroepKeuzeDto(string ExamenId, string Examen, string Groep, TimeOnly Start);

/// <summary>Een tekst van de regie om in de zaal voor te lezen.</summary>
public sealed record ZaalberichtDto(BerichtDto Tekst, DateTimeOffset VerstuurdOp);

public sealed record ZaalstandDto(
    string ExamenId,
    string Examen,
    string Groep,
    int Plekken,
    TimeOnly Einde,
    int LaterPlekken,
    TimeOnly? LaterEinde,
    DateTimeOffset? BewezenGereedSinds,
    PlekTellingDto Telling,
    IReadOnlyList<ZaalPlekDto> Stoelen,
    IReadOnlyList<HulpvraagDto> Hulpvragen,
    ZaalberichtDto? Zaalbericht);

public sealed record RegieGroepStandDto(
    IReadOnlyList<ZaalGroepKeuzeDto> Keuzes,
    ZaalstandDto? Groep,
    DateTimeOffset GemetenOp,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record MuurExamenDto(string Naam, int Bezig, int Plekken, bool Bewezen);

public sealed record RegieMuurDto(
    IReadOnlyList<MuurExamenDto> Examens,
    int Aandacht,
    int Probleem,
    UitzonderingDto? Eerste,
    int OpenBesluiten,
    DateTimeOffset GemetenOp,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record MapGroepDto(string Groep, string Netwerk, int Plekken, TimeOnly Einde);

/// <param name="VersieT60">Vanaf dit moment is de laatste versie er; tot de bevestiging geldt de versie van T-1.</param>
public sealed record MapExamenDto(
    string Id,
    string Naam,
    TimeOnly Start,
    TimeOnly Einde,
    int Reserve,
    IReadOnlyList<MapGroepDto> Groepen,
    DateTimeOffset VersieT60,
    bool KanBevestigen = false,
    DateTimeOffset? BevestigdOm = null,
    string? BevestigdDoor = null);

/// <summary>De examenmap van een dag: zonder studentgegevens, bruikbaar als RISE niet werkt.</summary>
public sealed record RegieExamenmapDto(DateOnly Dag, IReadOnlyList<MapExamenDto> Examens, IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

/// <param name="Subreden">Alleen en altijd bij reden Anders; dat geldt voor elke opdracht met een reden.</param>
public sealed record VervangOpdrachtDto(string ExamenId, string Plek, RedenCode Reden, SubRedenCode? Subreden = null);

public sealed record VerlengOpdrachtDto(string ExamenId, string Plek, int Minuten, RedenCode Reden, SubRedenCode? Subreden = null);

public sealed record VoorstelToekennenDto(string Id);

public sealed record HulpOpdrachtDto(string ExamenId, string Groep, string? Plek);

public sealed record GezienOpdrachtDto(string Id);

public sealed record MapBevestigenDto(string ExamenId);

public sealed record BesluitKeuzeDto(string Id, BesluitOptie Optie);

public sealed record ZaalberichtOpdrachtDto(string Id);

public sealed record IncidentKeuzeDto(string Id, IncidentOptie Optie);

public sealed record ZoekOpdrachtDto(string Waarde, RedenCode Reden, SubRedenCode? Subreden = null);

public sealed record IdentiteitOpdrachtDto(string ExamenId, string Plek, RedenCode Reden, SubRedenCode? Subreden = null);
