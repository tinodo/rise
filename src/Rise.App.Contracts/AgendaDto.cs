namespace Rise.App.Contracts;

public enum ProfielFilter
{
    ZonderGpu = 0,
    MetGpu = 1,
    Alles = 2,
}

public sealed record AgendaDto(
    DateOnly Dag,
    TimeOnly Van,
    TimeOnly Tot,
    IReadOnlyList<int> VensterUren,
    ProfielFilter Filter,
    DateTimeOffset ObservedAt,
    int FeedSchemaVersion,
    int Vraag,
    int AanbodBewezen,
    int NuBeschikbaar,
    int Tekort,
    VoorwaardelijkDto Voorwaardelijk,
    IReadOnlyList<UurPuntDto> PerUur,
    BeperkingDto Beperking,
    IReadOnlyList<ExamenVraagDto> Examens,
    IReadOnlyList<ProfielRegelDto> PerProfiel,
    GpuDto Gpu);

public sealed record ExamenVraagDto(string Naam, int Plekken);

/// <param name="Reden">Alleen als de agenda onbekend is; een code, geen tekst.</param>
/// <param name="SchemaVersie">De schemaversie van de feed die de app niet kent, bij <see cref="OnbekendReden.SchemaversieOnbekend"/>.</param>
public sealed record AgendaAntwoordDto(bool Bekend, OnbekendReden? Reden, AgendaDto? Agenda, int? SchemaVersie = null);

/// <param name="Totaal">Het voorwaardelijke aanbod dat het hele venster geldt (het minimum over de uren).</param>
/// <param name="VrijNaVoorwaarden">Wat er vrij zou zijn als aan alle voorwaarden van alle netwerken in de lijst is voldaan.</param>
public sealed record VoorwaardelijkDto(
    int Totaal,
    int VrijNaVoorwaarden,
    IReadOnlyList<VoorwaardelijkNetwerkDto> Netwerken);

public sealed record VoorwaardelijkNetwerkDto(
    string Naam,
    int Plekken,
    bool NogAanTeWijzen,
    bool NogTeBewijzen,
    int QuotumTekortVcpu);

/// <param name="Tekort">Plekken te weinig in dit uur, per soort plek apart opgeteld: een overschot in de ene soort dekt geen tekort in de andere.</param>
public sealed record UurPuntDto(int Uur, int Vraag, int Aanbod, int Voorwaardelijk, int Tekort);

public sealed record BeperkingDto(
    string? Netwerk,
    IReadOnlyList<BeperkingsFactor> BeperktDoor,
    int Bijdrage,
    int Totaal,
    IReadOnlyList<NetwerkBijdrageDto> Netwerken);

public sealed record NetwerkBijdrageDto(string Naam, int Plekken);

public sealed record ProfielRegelDto(string Naam, int Vraag, bool VraagtGpu, int? Capaciteit);

public sealed record GpuDto(int Capaciteit, int Gepland, int Buffer, int NogTePlannen);

public sealed record VerwachtingDto(
    string ExamenId,
    string Naam,
    StatusTaal Status,
    double? Kans,
    double Doel,
    double? Vulling,
    double DoelVulling,
    bool Raming,
    IReadOnlyList<VoorwaardeDto> Voorwaarden);

public sealed record VoorwaardeDto(VoorwaardeSoort Soort, FeedVoorwaardeToestand Toestand, string? Onderwerp = null);

public enum BewijsToestandDto
{
    Geldig = 0,
    Verouderd = 1,
    Ontbreekt = 2,
}

public sealed record BewijsLaagDto(BewijsLaagSoort Laag, BewijsToestandDto Toestand, DateTimeOffset? Tijdstip);

public sealed record BewijsDto(IReadOnlyList<BewijsLaagDto> Lagen, bool BewezenGereed, DateTimeOffset? GereedSinds);

public sealed record HealthDto(GezondheidStatus Status);
