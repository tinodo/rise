namespace Rise.App.Contracts;

/// <summary>Alle berichten die de API als code stuurt. De waarden staan in volgorde van de argumenten in de tekst.</summary>
public enum BerichtSoort
{
    // Waarom een examen aandacht vraagt.
    TekortZonderGpu,
    GpuBufferTeKlein,
    LicentieNietOpgegeven,
    TeGroot,
    SchakelNetwerk,
    SchakelGpu,

    // Opties: titel, effect, duur en kosten.
    OptieNetwerkAanwijzen,
    OptieLaterStarten,
    OptieDoelVerlagen,
    OptieQuotumVerhogen,
    OptieGpuQuotum,
    OptieLicentie,
    EffectNetwerkAanwijzen,
    EffectLaterStarten,
    EffectDoelVerlagen,
    EffectQuotumPunten,
    EffectGpuQuotum,
    EffectLicentie,
    DuurDagen,
    DuurDagenDoor,
    DuurDirect,
    DuurDirectGoedkeuring,
    KostenGeen,
    KostenRaming,
    KostenLager,
    WaaromNietDoel,

    // Logboek van een examen.
    LogAangevraagd,
    LogDoel,
    LogImage,
    LogClaim,
    LogNetwerkAangevraagd,
    LogDoelVerlaging,
    LogStartVoorstel,
    LogLicentieGevraagd,
    LogQuotumTekst,
    LogGeannuleerd,
    LogConcept,
    LogVoorziening,

    // Uitkomst van een opdracht.
    GedaanNetwerkAangevraagd,
    GedaanDoelAangevraagd,
    GedaanTijdVoorgesteld,
    GedaanLicentieGevraagd,
    GedaanQuotumTekst,
    GedaanGeannuleerd,
    GedaanConcept,
    GedaanGeimporteerd,
    GedaanVoorziening,

    // Regels die een opdracht tegenhouden.
    RegelNaam,
    RegelPlekken,
    RegelDag,
    RegelDuur,
    RegelDoel,
    RegelProfiel,
    RegelNetwerk,
    RegelNietTeKoop,
    RegelAlGeannuleerd,
    RegelAlAangevraagd,
    RegelVoorbij,
    RegelVoorzieningPlekken,
    RegelVoorzieningExtra,
    RegelImportFouten,
    RegelImportLeeg,

    // Importeren.
    ImportOk,
    ImportKolommen,
    ImportDatum,
    ImportTijd,
    ImportDuur,
    ImportAantal,
    ImportProfiel,
    ImportLicentie,

    // Prijs per doel.
    PrijsMinimum,
    PrijsStandaard,
    PrijsNetwerkMist,

    // Meldingen in de balk.
    NotificatieOnderDoel,
    NotificatieVoorwaarde,
    NotificatieStartcontrole,

    // Netwerken (app Capaciteit).
    GedaanNetwerkAangewezen,
    GedaanNetwerkverzoek,
    RegelAlAangewezen,
    RegelNetwerkTeKlein,
}
