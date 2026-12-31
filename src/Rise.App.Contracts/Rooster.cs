namespace Rise.App.Contracts;

/// <summary>De grenzen van de invoer; het scherm en de server gebruiken dezelfde waarden.</summary>
public static class Grenzen
{
    public const int MaxPlekken = 1000;
    public const int MinDuur = 15;
    public const int MaxDuur = 480;
    public const int MaxNaam = 80;
    public const int MaxHulpmiddel = 60;
    public const int MaxVerschuiving = 120;
    public const int MaxToelichting = 200;
    public const int MaxVersie = 40;
    public const int MaxLicentieAantal = 100_000;
}

/// <summary>De fase van een examen, van concept tot afgerond; de laatste vier zijn zijpaden.</summary>
public enum ExamenFase
{
    Concept = 0,
    Gepland = 1,
    Voorbereid = 2,
    Opbouw = 3,
    BewezenGereed = 4,
    Live = 5,
    Afbouw = 6,
    Opgeruimd = 7,
    Afgerond = 8,
    Verplaatst = 9,
    Geannuleerd = 10,
    Onderbroken = 11,
    Mislukt = 12,
}

/// <summary>De stand van het bewijs van een examen in een lijst.</summary>
public enum BewijsStand
{
    NogNiet = 0,
    Bewezen = 1,
    Verouderd = 2,
    Mislukt = 3,
}

/// <summary>Een knop bij een examen of een melding; de knop noemt het werkwoord en het gevolg.</summary>
public enum ActieSoort
{
    Openen = 0,
    VraagLicentieAantal = 1,
    NaarQuotum = 2,
    VerzoekNetwerk = 3,
    BekijkVerschuiving = 4,
    VraagDoelVerlaging = 5,
    BereidQuotumVoor = 6,
    KiesProfiel = 7,
    Annuleren = 8,
    WatKanIk = 9,
    StelStartVoor = 10,
    Publiceren = 11,
}

public sealed record ActieDto(ActieSoort Soort, string? Doel = null);

/// <summary>Een examen zoals de kaarten en lijsten van Rooster het tonen.</summary>
public sealed record ExamenKaartDto(
    string Id,
    string Naam,
    DateOnly Dag,
    TimeOnly Start,
    TimeOnly Einde,
    int Plekken,
    int Reserve,
    string ProfielId,
    string ProfielNaam,
    bool VraagtGpu,
    IReadOnlyList<string> Apps,
    string Eigenaar,
    ExamenFase Fase,
    VerwachtingDto Verwachting,
    BewijsStand Bewijs,
    DateTimeOffset? BewezenSinds);

/// <summary>Een regel in "Wat vraagt actie?": wat er is, wat de knop doet, wie het oppakt en voor wanneer.</summary>
public sealed record ActieRegelDto(
    string ExamenId,
    BerichtDto Reden,
    ActieDto Actie,
    string? Eigenaar,
    DateOnly? Uiterlijk);

/// <summary>Drukte per dagdeel: vraag tegen aanbod op bewezen netwerken (zonder GPU).</summary>
public sealed record DagdeelDto(DateOnly Dag, bool Middag, int Vraag, int Aanbod, bool Risico);

public sealed record RoosterOverzichtDto(
    int Week,
    DateOnly Van,
    DateOnly TotEnMet,
    IReadOnlyList<ActieRegelDto> Acties,
    IReadOnlyList<ExamenKaartDto> Examens,
    IReadOnlyList<DagdeelDto> Weer,
    DateTimeOffset? EersteStartcontrole);

public enum TijdlijnStap
{
    Plan = 0,
    Proefzitting = 1,
    Vriesdatum = 2,
    Startcontrole = 3,
    Opbouw = 4,
    TweedeControle = 5,
    Start = 6,
    Afbouw = 7,
}

public enum StapStand
{
    Gedaan = 0,
    Bewezen = 1,
    Nu = 2,
    Gepland = 3,
}

public sealed record TijdlijnStapDto(TijdlijnStap Stap, DateOnly Dag, TimeOnly? Tijd, DateOnly? TotEnMet, StapStand Stand);

/// <summary>Een manier om de verwachting te verbeteren: effect, duur en kosten staan vooraf vast.</summary>
public sealed record OptieDto(
    BerichtDto Titel,
    BerichtDto Effect,
    BerichtDto? Duur,
    BerichtDto? Kosten,
    ActieDto Actie,
    bool Aanbevolen);

/// <summary>De zwakste schakel: welk netwerk nu het aanbod bepaalt, waarom, en de vraag en het aanbod op dat moment.</summary>
public sealed record ZwaksteSchakelDto(
    BerichtDto Zin,
    string? Netwerk,
    IReadOnlyList<BeperkingsFactor> BeperktDoor);

public enum GoedkeuringSoort
{
    Image = 0,
    Security = 1,
    Profiel = 2,
}

public sealed record GoedkeuringDto(GoedkeuringSoort Soort, string? Persoon, DateOnly Dag, bool Gegeven);

/// <summary>Wat er op het bureaublad staat.</summary>
public sealed record ProfielStapelDto(
    string Naam,
    string ImageVersie,
    IReadOnlyList<string> Apps,
    bool GeenInternet,
    int Vcpu,
    int GeheugenGb,
    bool Gpu,
    IReadOnlyList<GoedkeuringDto> Goedkeuringen);

public sealed record ClaimDto(string Netwerk, int Plekken);

public sealed record RekenmetaDto(DateTimeOffset Berekend, int Pogingen, bool AlleenAllocatie);

public sealed record LogRegelDto(DateTimeOffset Tijdstip, string? Door, BerichtDto Bericht);

public sealed record ExamenDetailDto(
    ExamenKaartDto Kaart,
    string? AangevraagdDoor,
    ZwaksteSchakelDto? ZwaksteSchakel,
    IReadOnlyList<OptieDto> Opties,
    IReadOnlyList<TijdlijnStapDto> Tijdlijn,
    BewijsDto Bewijs,
    ProfielStapelDto? Profiel,
    IReadOnlyList<ClaimDto> Claims,
    IReadOnlyList<VoorzieningRegelDto> Voorzieningen,
    BerichtDto? WaaromNiet,
    RekenmetaDto? Berekening,
    IReadOnlyList<LogRegelDto> Logboek);

public enum VoorzieningSoort
{
    ExtraTijd = 0,
    Hulpmiddel = 1,
}

/// <summary>Een voorziening is een eigenschap van een groep plekken: geen namen en geen diagnoses.</summary>
public sealed record VoorzieningRegelDto(
    string Id,
    string ExamenId,
    string ExamenNaam,
    string Groep,
    int Plekken,
    VoorzieningSoort Soort,
    int ExtraProcent,
    string? Hulpmiddel,
    TimeOnly Einde,
    DateOnly Aangeleverd,
    bool Verwerkt);

public sealed record ExamenKeuzeDto(string Id, string Naam, DateOnly Dag, TimeOnly Start, TimeOnly Einde, IReadOnlyList<string> Groepen);

public sealed record VoorzieningenDto(IReadOnlyList<VoorzieningRegelDto> Regels, IReadOnlyList<ExamenKeuzeDto> Examens);

public sealed record NieuweVoorzieningDto(string ExamenId, string Groep, int Plekken, VoorzieningSoort Soort, int ExtraProcent, string? Hulpmiddel);

public sealed record ProfielKeuzeDto(string Id, string Naam, bool VraagtGpu, IReadOnlyList<string> Apps);

/// <summary>Kiezen kan als het netwerk is aangewezen en er geen quotum tekort is.</summary>
public sealed record NetwerkKeuzeDto(string Naam, int Plekken, bool Aangewezen, int QuotumTekortVcpu);

public sealed record RoosterKeuzesDto(
    IReadOnlyList<ProfielKeuzeDto> Profielen,
    IReadOnlyList<NetwerkKeuzeDto> Netwerken,
    double MinimumDoel,
    IReadOnlyList<double> Doelen,
    DateOnly VroegsteDag);

public sealed record DoelPrijsDto(double Doel, int? Bureaubladen, decimal? Prijs, BerichtDto? Opmerking, bool TeKoop);

public sealed record SchattingDto(IReadOnlyList<DoelPrijsDto> Doelen, VerwachtingDto Verwachting, int Reserve);

public sealed record NieuwExamenDto(
    string Naam,
    DateOnly Dag,
    TimeOnly Start,
    int DuurMinuten,
    string ProfielId,
    int Plekken,
    IReadOnlyList<string> Netwerken,
    double Doel);

public sealed record RoosterActieDto(ActieSoort Actie, string ExamenId, int? Minuten = null, int? Aantal = null);

public enum EffectSoort
{
    Geen = 0,
    Beter = 1,
    Slechter = 2,

    /// <summary>Er is nu of straks geen kans te berekenen, bijvoorbeeld door een ontbrekende voorwaarde.</summary>
    Onbekend = 3,
}

public sealed record EffectDto(string ExamenId, string Naam, VerwachtingDto Nu, VerwachtingDto Straks, EffectSoort Effect);

public sealed record WatAlsDto(
    string ExamenId,
    string Naam,
    TimeOnly Start,
    int Minuten,
    DateTimeOffset Berekend,
    IReadOnlyList<EffectDto> Effecten);

public sealed record ImportOpdrachtDto(string Tekst, bool AlleenZonderFout);

public sealed record ImportRegelDto(
    int Regel,
    string Naam,
    DateOnly? Dag,
    TimeOnly? Start,
    int? DuurMinuten,
    int? Aantal,
    string Profiel,
    string? ProfielId,
    VerwachtingDto? Verwachting,
    BerichtDto Opmerking,
    bool Fout);

public sealed record ImportVoorbeeldDto(IReadOnlyList<ImportRegelDto> Regels);

/// <summary>Het resultaat van een opdracht: wat er gebeurde, en eventueel het ID van wat er ontstond.</summary>
public sealed record UitkomstDto(BerichtDto Bericht, string? Id = null);
