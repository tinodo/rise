namespace Rise.App.Contracts;

/// <summary>Een onderdeel van het rapport voor de examencommissie.</summary>
public enum RapportOnderdeel
{
    Voorzieningen = 0,
    GelijkeVoorwaarden = 1,
    Incidenten = 2,
    Opruimen = 3,
}

/// <summary>Hoe een regel ervoor staat; het woord en het symbool volgen hieruit.</summary>
public enum RegelStand
{
    Goed = 0,
    Aandacht = 1,
    Fout = 2,
}

/// <summary>Wat er na een examen wordt opgeruimd.</summary>
public enum OpruimSoort
{
    Bureaubladen = 0,
    Schijven = 1,
    Netwerkkaarten = 2,
    Resourcegroepen = 3,
    Verweesd = 4,
    EntraApparaten = 5,
}

/// <summary>Of het toetssysteem heeft bevestigd dat het werk veilig is; zonder bevestiging wordt niets verwijderd.</summary>
public enum OpslagStand
{
    Bevestigd = 0,
    NietBevestigd = 1,
}

/// <summary>Waar een regel van de audit vandaan komt.</summary>
public enum AuditSoort
{
    Examen = 0,
    Regiekamer = 1,
    Atelier = 2,
    Beheer = 3,
    Opruimen = 4,
}

public sealed record RapportRegelDto(
    RapportOnderdeel Onderdeel,
    RegelStand Stand,
    BerichtDto Resultaat,
    IReadOnlyList<BerichtDto> Opmerkingen);

/// <summary>Het rapport voor de examencommissie: alleen aantallen en tijden, geen persoonsgegevens.</summary>
public sealed record RapportDto(
    DateOnly Van,
    DateOnly Tot,
    int Afgerond,
    int Examens,
    int OpTijd,
    IReadOnlyList<BerichtDto> TeLaat,
    int PlekkenMetVoorziening,
    int Aangetoond,
    int Certificaten,
    IReadOnlyList<RapportRegelDto> Regels,
    bool AlleenLezen,
    int RapportmailDagen,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

/// <summary>De kosten van een examen; elke kolom heeft een eigen bron en wordt nooit als factuur getoond.</summary>
public sealed record KostenExamenDto(
    string Id,
    string Naam,
    DateOnly Dag,
    string Faculteit,
    int Plekken,
    decimal RamingVooraf,
    decimal? RamingNa,
    decimal? Werkelijk,
    bool BovenPlafond);

public sealed record KostenDto(
    DateOnly Maand,
    IReadOnlyList<KostenExamenDto> Examens,
    decimal VasteKosten,
    int VertragingDagen,
    decimal Plafond,
    DateTimeOffset? Bijgewerkt,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record CertificaatKopDto(
    string Id,
    string Naam,
    DateOnly Dag,
    DateTimeOffset? Opgeruimd,
    int Mislukt,
    int Open,
    int EntraGebleven,
    RegelStand Stand);

public sealed record CertificatenDto(
    IReadOnlyList<CertificaatKopDto> Certificaten,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record CertificaatRegelDto(
    OpruimSoort Soort,
    int Aantal,
    DateTimeOffset? Controle,
    RegelStand Stand,
    BerichtDto? Uitleg = null);

/// <summary>Een gebeurtenis tijdens het examen; alleen medewerkercodes, nooit namen.</summary>
public sealed record TijdregelDto(DateTimeOffset Tijdstip, BerichtDto Bericht, string? Medewerker, RedenCode? Reden, SubRedenCode? Subreden = null);

/// <summary>Het opruimcertificaat: wat is verwijderd en gecontroleerd, en wat het niet verklaart.</summary>
public sealed record CertificaatDto(
    string Id,
    string Naam,
    DateOnly Dag,
    DateTimeOffset? Opgeruimd,
    int Mislukt,
    int Open,
    DateTimeOffset? Ingetrokken,
    DateTimeOffset? Bevestigd,
    OpslagStand Opslag,
    decimal Raming,
    IReadOnlyList<CertificaatRegelDto> Regels,
    IReadOnlyList<TijdregelDto> TijdensExamen,
    BerichtDto? Leerpunt,
    bool VoorstelGedaan,
    int LogboekDagen,
    int EntraGebleven,
    string ProfielNaam,
    string Imageversie,
    IReadOnlyList<AkkoordDto> Akkoorden,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record LeerExamenDto(
    string Naam,
    DateOnly Dag,
    double Kans,
    DateTimeOffset? Bewezen,
    DateTimeOffset KlaarMoment);

/// <summary>Een voorstel van RISE; iemand neemt het over of niet.</summary>
public sealed record LeerVoorstelStandDto(BerichtDto Aanleiding, BerichtDto Voorstel, bool? Overgenomen);

public sealed record LerenDto(
    IReadOnlyList<LeerExamenDto> Examens,
    double GemiddeldeKans,
    int OpTijd,
    int Drempel,
    bool Gekalibreerd,
    int Pogingen,
    double EerstePogingen,
    LeerVoorstelStandDto? Voorstel,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record AuditRegelDto(
    DateTimeOffset Tijdstip,
    string? Code,
    AuditSoort Soort,
    BerichtDto Bericht,
    string? Examen,
    RedenCode? Reden = null,
    SubRedenCode? Subreden = null);

public sealed record AuditDto(
    IReadOnlyList<AuditRegelDto> Regels,
    int BewaarDagen,
    IReadOnlyList<VoorbeeldMomentDto> Voorbeeldmomenten);

public sealed record ApparatenOpruimenDto(string ExamenId);

public sealed record OpslagOpnieuwDto(string ExamenId);

public sealed record LeerKeuzeDto(bool Overnemen);

public sealed record AtelierVoorstelDto(string ExamenId);
