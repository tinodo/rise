using Rise.App.Contracts;

namespace Rise.App.Api;

/// <summary>
/// Het moment waarop de schermen worden berekend. In productie de systeemklok; de voorbeeldomgeving heeft een eigen
/// moment, en een verzoek mag daar een ander moment vragen (de tijdschuif).
/// </summary>
public interface IPlanningsklok
{
    DateTimeOffset Nu(DateTimeOffset? gevraagd);
}

public sealed class SysteemKlok(TimeProvider tijd) : IPlanningsklok
{
    public DateTimeOffset Nu(DateTimeOffset? gevraagd) => tijd.GetUtcNow();
}

/// <summary>Het resultaat van een opdracht: gedaan, geweigerd door een regel, of het onderwerp bestaat niet.</summary>
public sealed record OpdrachtResultaat(UitkomstDto? Gedaan, BerichtDto? Geweigerd, string? Veld = null)
{
    public static OpdrachtResultaat Klaar(BerichtDto bericht, string? id = null) => new(new UitkomstDto(bericht, id), null);

    public static OpdrachtResultaat Weiger(BerichtDto regel, string? veld = null) => new(null, regel, veld);

    public static readonly OpdrachtResultaat NietGevonden = new(null, null);
}

/// <summary>De gegevens en opdrachten van de app Rooster. Elke methode krijgt het moment waarop wordt gekeken.</summary>
public interface IRoosterBron
{
    ValueTask<RoosterOverzichtDto> OverzichtAsync(int? week, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<ExamenDetailDto?> ExamenAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RoosterKeuzesDto> KeuzesAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<SchattingDto?> SchattingAsync(NieuwExamenDto examen, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<WatAlsDto?> WatAlsAsync(string examenId, int minuten, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<VoorzieningenDto> VoorzieningenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<ImportVoorbeeldDto> ImportVoorbeeldAsync(string tekst, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MaakExamenAsync(NieuwExamenDto examen, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> ImporteerAsync(ImportOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VoegVoorzieningToeAsync(NieuweVoorzieningDto voorziening, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VoerActieUitAsync(RoosterActieDto actie, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Zoeken en meldingen voor de balk bovenin.</summary>
public interface ISchilBron
{
    ValueTask<IReadOnlyList<ZoekTrefferDto>> ZoekAsync(string vraag, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<IReadOnlyList<NotificatieDto>> NotificatiesAsync(DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Netwerken en quotum van de app Capaciteit. RISE maakt of wijzigt zelf geen netwerken en dient geen quotum in.</summary>
public interface ICapaciteitBron
{
    ValueTask<NetwerkenDto> NetwerkenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<NetwerkverzoekDto?> VerzoekAsync(string id, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<QuotumDto> QuotumAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> WijsAanAsync(NetwerkOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MaakVerzoekAsync(NetwerkOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>
/// Het Atelier: examenprofielen, apps, imageversies en proefzittingen. Een profiel versmalt alleen wat het image kan,
/// en een aantal licenties is een verklaring van de instelling, geen meting.
/// </summary>
public interface IAtelierBron
{
    ValueTask<AtelierProfielenDto> ProfielenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<AtelierVersiesDto> VersiesAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<AtelierAppsDto> AppsAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<AtelierAanvragenDto> AanvragenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<ProefzittingDto?> ProefzittingAsync(string? profielId, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VraagVersieAsync(NieuweVersieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> KeurAsync(AkkoordOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> TrekInAsync(IntrekkenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> KiesVersieAsync(KiesVersieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VraagAppAsync(NieuweAppDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> ZetLicentieAsync(LicentieAantalDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VraagLicentieAsync(VraagLicentieDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> StartProefAsync(ProefStartDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VinkProefAsync(ProefVinkDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MaakProfielAsync(NieuwProfielDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>
/// Inzicht: het rapport, de kosten, de opruimcertificaten, wat RISE leert en het auditlogboek. De commissie leest
/// alleen haar eigen faculteit en periode; namen van studenten staan nergens in.
/// </summary>
public interface IInzichtBron
{
    ValueTask<RapportDto> RapportAsync(Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<KostenDto> KostenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<CertificatenDto> CertificatenAsync(Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<CertificaatDto?> CertificaatAsync(string examenId, Gebruiker lezer, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<LerenDto> LerenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<AuditDto> AuditAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    /// <summary>De apparaten die in Entra achterbleven, met de rechten van wie op de knop drukt.</summary>
    ValueTask<OpdrachtResultaat> ApparatenOpruimenAsync(ApparatenOpruimenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> OpslagOpnieuwAsync(OpslagOpnieuwDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> LeerKeuzeAsync(LeerKeuzeDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> AtelierVoorstelAsync(AtelierVoorstelDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Beheer: inrichten, rollen en vangrails, gezondheid, koppelingen en de woordkeuze van de instelling.</summary>
public interface IBeheerBron
{
    ValueTask<BeheerStartDto> StartAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RollenDto> RollenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<GezondheidDto> GezondheidAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<KoppelingenDto> KoppelingenAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<TaalWeergaveDto> WeergaveAsync(CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VangrailsAsync(VangrailsDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> LeesrolAsync(NieuweLeesrolDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> LeesrolIntrekkenAsync(LeesrolIntrekkenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> PrivacyAsync(NieuwPrivacyVerzoekDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> PrivacyAfhandelenAsync(PrivacyAfhandelenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> WeergaveOpslaanAsync(TaalWeergaveDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>Mijn examen: alleen wat over het eigen examen van de aangemelde student gaat.</summary>
public interface IMijnExamenBron
{
    ValueTask<MijnExamenDto> MijnExamenAsync(Gebruiker student, DateTimeOffset nu, CancellationToken cancellationToken);
}

/// <summary>
/// De Regiekamer: de stand van de examens van vandaag en de handelingen daarop. Een identiteit wordt alleen op
/// verzoek en alleen live opgezocht; zij staat nooit in een antwoord van een overzicht.
/// </summary>
public interface IRegieBron
{
    ValueTask<RegieNuDto> NuAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieZaalDto> ZaalAsync(string? examenId, string? groep, bool lijst, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieBesluitenDto> BesluitAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieGroepStandDto> GroepAsync(string? examenId, string? groep, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieMuurDto> MuurAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieZoekenDto> ZoekenAsync(string? plek, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<RegieExamenmapDto> ExamenmapAsync(DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> BevestigExamenmapAsync(MapBevestigenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VervangAsync(VervangOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VerlengAsync(VerlengOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> StelVerlengingVoorAsync(VerlengOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> KenVoorstelToeAsync(VoorstelToekennenDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> VraagHulpAsync(HulpOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> MarkeerGezienAsync(GezienOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> KiesBesluitAsync(BesluitKeuzeDto keuze, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> StuurZaalberichtAsync(ZaalberichtOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<OpdrachtResultaat> KiesIncidentAsync(IncidentKeuzeDto keuze, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    /// <summary>Zoekt een student; het antwoord noemt alleen de plek. De gezochte waarde wordt niet bewaard.</summary>
    ValueTask<OpdrachtResultaat> ZoekStudentAsync(ZoekOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);

    ValueTask<IdentiteitDto?> IdentiteitAsync(IdentiteitOpdrachtDto opdracht, Gebruiker door, DateTimeOffset nu, CancellationToken cancellationToken);
}
