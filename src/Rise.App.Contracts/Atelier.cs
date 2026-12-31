namespace Rise.App.Contracts;

/// <summary>Wie een goedkeuring in het Atelier geeft.</summary>
public enum GoedkeurRol
{
    ApplicatieBeheerder = 0,
    Security = 1,
    Examinator = 2,
}

/// <summary>Wat er wordt goedgekeurd.</summary>
public enum GoedkeurDoel
{
    Imageversie = 0,
    Profiel = 1,
    Proefzitting = 2,
}

public enum AkkoordStand
{
    Open = 0,
    Akkoord = 1,
    Afgewezen = 2,
}

/// <summary>Wat een profiel aan het image dichtzet.</summary>
public enum ProfielRegel
{
    AlleenDezeApps = 0,
    GeenInternet = 1,
    GeenDownloads = 2,
    AlleenToetssysteem = 3,
}

public enum LicentieVorm
{
    Geen = 0,
    Netwerk = 1,
    NamedUser = 2,
    Offline = 3,
}

public enum Installatiemethode
{
    Winget = 0,
    Msi = 1,
    Msix = 2,
    Script = 3,
}

public enum AppStatus
{
    Beschikbaar = 0,
    Aangevraagd = 1,
}

/// <summary>De hardware waarop een imageversie is getest: de schijfinterface en de processor verschillen per VM-maat.</summary>
public enum HardwareKlasse
{
    IntelScsi = 0,
    AmdNvme = 1,
}

/// <summary>De stappen van een imageversie, van aanvraag tot bevriezing.</summary>
public enum VersieStap
{
    Aangevraagd = 0,
    Gebouwd = 1,
    Getest = 2,
    Goedgekeurd = 3,
    Gerepliceerd = 4,
    Bevroren = 5,
}

public enum VersieStatus
{
    InOpbouw = 0,
    WachtOpAkkoord = 1,
    Repliceren = 2,
    Goedgekeurd = 3,
    InGebruik = 4,
    Ingetrokken = 5,
    Afgewezen = 6,
}

/// <summary>De controlepunten van een proefzitting: wat een examinator zonder techniek kan beoordelen.</summary>
public enum ProefPunt
{
    Aanmelden = 0,
    ProgrammaStart = 1,
    ProgrammaStartMetLicentie = 2,
    Onderdelen = 3,
    Voorbeeldopgave = 4,
    GeenInternet = 5,
    Opslaan = 6,
}

/// <summary>Een goedkeuring met naam en tijd; open zolang niemand hem gaf.</summary>
public sealed record AkkoordDto(
    GoedkeurDoel Doel,
    GoedkeurRol Rol,
    string? Persoon,
    DateTimeOffset? Moment,
    AkkoordStand Stand,
    string? Opmerking);

public sealed record ProfielAppDto(string Naam, bool VoertCodeUit, LicentieVorm Licentie);

/// <summary>Een licentie met het aantal dat de instelling opgaf; RISE meet het niet.</summary>
public sealed record LicentieDto(string Naam, bool Opgegeven, int? Aantal, string? Door, DateOnly? Op);

/// <summary>Een voorwaarde die een examen nog mist, met wie haar kan vervullen en tot wanneer.</summary>
public sealed record OntbreektDto(
    string Licentie,
    string ExamenNaam,
    DateOnly Dag,
    TimeOnly Start,
    DateOnly UiterlijkOp,
    string Eigenaar,
    bool Gevraagd);

public sealed record ProfielDto(
    string Id,
    string Naam,
    bool Gpu,
    int Vcpu,
    int GeheugenGb,
    int SchijfGb,
    IReadOnlyList<ProfielAppDto> Apps,
    IReadOnlyList<LicentieDto> Licenties,
    IReadOnlyList<ProfielRegel> Regels,
    bool LicentieserverNodig,
    string ImageVersie,
    IReadOnlyList<AkkoordDto> Akkoorden,
    DateOnly? Vriesdatum,
    bool Bevroren,
    OntbreektDto? Ontbreekt,
    int Examens,
    bool GpuPool);

/// <summary>Een app die een nieuw profiel kan kiezen, met wat hij van netwerk en licentie vraagt.</summary>
public sealed record KiesbareAppDto(string Naam, bool VoertCodeUit, LicentieVorm Licentie, bool Licentieserver, int? Poort);

/// <summary>Een imageversie waarop een nieuw profiel kan beginnen, met de apps die erin zitten.</summary>
public sealed record ImageKeuzeDto(string Versie, IReadOnlyList<KiesbareAppDto> Apps);

/// <summary>De VM-maat die bij een profiel met of zonder GPU hoort.</summary>
public sealed record HardwareKeuzeDto(bool Gpu, int Vcpu, int GeheugenGb, int SchijfGb);

public sealed record AtelierProfielenDto(
    DateOnly Vandaag,
    IReadOnlyList<ProfielDto> Profielen,
    bool VriesdatumVandaag,
    IReadOnlyList<ImageKeuzeDto> Images,
    IReadOnlyList<HardwareKeuzeDto> Hardware);

/// <summary>Een profiel versmalt het image: het kiest uit de apps die erin zitten en zet daar regels op.</summary>
public sealed record NieuwProfielDto(
    string? Naam,
    string? ImageVersie,
    IReadOnlyList<string>? Apps,
    IReadOnlyList<ProfielRegel>? Regels,
    bool Gpu);

public sealed record VersieStapDto(
    VersieStap Stap,
    StapStand Stand,
    DateTimeOffset? Moment,
    int? Gedaan,
    int? Totaal,
    IReadOnlyList<string> Personen);

/// <summary>Een niet geteste hardwareklasse die alleen met een uitzondering op naam en datum meetelt.</summary>
public sealed record HardwareUitzonderingDto(HardwareKlasse Klasse, string Persoon, DateOnly Dag);

public sealed record VersieDto(
    string Versie,
    VersieStatus Status,
    bool Bevroren,
    IReadOnlyList<AkkoordDto> Akkoorden,
    int Replicas,
    IReadOnlyList<HardwareKlasse> GetestOp,
    HardwareUitzonderingDto? Uitzondering,
    IReadOnlyList<string> Profielen,
    DateTimeOffset Aangevraagd,
    string? Door,
    string? Wijziging,
    string? Reden,
    DateTimeOffset? IngetrokkenOp,
    BerichtDto? Melding,
    IReadOnlyList<VersieStapDto> Keten);

/// <summary>Een profiel met de versie die het gebruikt en de versies waarop het kan overstappen.</summary>
public sealed record ProfielVersieDto(string Id, string Naam, string Versie, bool Bevroren, IReadOnlyList<string> Kiesbaar);

public sealed record AtelierVersiesDto(
    IReadOnlyList<VersieDto> Versies,
    IReadOnlyList<ProfielVersieDto> Profielen,
    string? InOpbouw);

public sealed record CatalogusAppDto(
    string Naam,
    string Versie,
    LicentieVorm Licentie,
    bool Licentieserver,
    int? Poort,
    bool VoertCodeUit,
    int Profielen,
    AppStatus Status,
    Installatiemethode? Methode,
    bool NamedUserBevestigd);

public sealed record AtelierAppsDto(IReadOnlyList<CatalogusAppDto> Apps, IReadOnlyList<LicentieDto> Licenties);

public sealed record ProefPuntDto(ProefPunt Punt, string? Onderwerp, bool Afgevinkt, string? Door, DateTimeOffset? Moment);

public sealed record ProefProfielDto(string Id, string Naam);

/// <summary>Een proefzitting: één bureaublad als student, met een controlelijst die de goedkeuring tegenhoudt.</summary>
public sealed record ProefzittingDto(
    string ProfielId,
    string ProfielNaam,
    string ImageVersie,
    DateOnly? Vriesdatum,
    bool Bevroren,
    DateTimeOffset? Gestart,
    DateTimeOffset? Tot,
    int DuurMinuten,
    int? NogMinuten,
    decimal KostenRaming,
    IReadOnlyList<ProefPuntDto> Punten,
    IReadOnlyList<AkkoordDto> Akkoorden,
    IReadOnlyList<ProefProfielDto> Profielen);

/// <summary>Een goedkeuring die nog openstaat; <c>Onderwerp</c> is een versie of een profiel-id.</summary>
public sealed record OpenAkkoordDto(GoedkeurDoel Doel, string Onderwerp, string Naam, GoedkeurRol Rol, DateOnly? Vriesdatum);

/// <summary>Een profiel waarvoor een examen nog iets mist.</summary>
public sealed record OpenVoorwaardeDto(string ProfielId, string ProfielNaam, OntbreektDto Ontbreekt);

/// <summary>Alles wat in het Atelier openstaat.</summary>
public sealed record AtelierAanvragenDto(
    IReadOnlyList<OpenAkkoordDto> Akkoorden,
    string? InOpbouw,
    IReadOnlyList<CatalogusAppDto> Apps,
    IReadOnlyList<OpenVoorwaardeDto> Voorwaarden);

public sealed record NieuweVersieDto(string Wijziging);

/// <summary><c>Onderwerp</c> is een versie (imageversie) of een profiel-id (profiel en proefzitting).</summary>
public sealed record AkkoordOpdrachtDto(GoedkeurDoel Doel, string Onderwerp, GoedkeurRol Rol, bool Akkoord, string? Opmerking);

public sealed record IntrekkenDto(string Versie, string Reden);

public sealed record KiesVersieDto(string ProfielId, string Versie);

public sealed record NieuweAppDto(
    string Naam,
    string Versie,
    Installatiemethode Methode,
    LicentieVorm Licentie,
    bool Licentieserver,
    int? Poort,
    bool VoertCodeUit);

public sealed record LicentieAantalDto(string Licentie, int Aantal);

public sealed record VraagLicentieDto(string ProfielId);

public sealed record ProefStartDto(string ProfielId);

/// <summary><c>Onderwerp</c> is de app waarover het punt gaat, als het over een app gaat.</summary>
public sealed record ProefVinkDto(string ProfielId, ProefPunt Punt, string? Onderwerp, bool Afgevinkt);
