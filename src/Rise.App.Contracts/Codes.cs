namespace Rise.App.Contracts;

// De contracten dragen codes en gegevens, nooit tekst om te tonen: de app kiest de woorden per taal.
// Een nieuwe waarde hier vraagt een nieuwe sleutel in beide taalbestanden (een test bewaakt dat).
// De feed van de engine wordt streng gelezen (RiseJson.FeedOpties): een code die de app niet kent is een fout en geeft
// "geen gegevens". Een nieuwe waarde die de engine mag sturen is dus een wijziging van het contract en van de schemaversie.

/// <summary>Waardoor het aanbod van een netwerk begrensd wordt.</summary>
public enum BeperkingsFactor
{
    Adressen = 0,
    Quotum = 1,

    /// <summary>De snelheid waarmee eerdere uitrol bureaubladen bouwde, binnen het bouwvenster.</summary>
    Uitrolsnelheid = 2,
}

/// <summary>De soort voorwaarde waaraan een examen moet voldoen; het onderwerp (netwerk, licentie) staat apart.</summary>
public enum VoorwaardeSoort
{
    /// <summary>Het netwerk (onderwerp) heeft een geldige netwerkproef.</summary>
    NetwerkBewezen = 0,

    ImageGoedgekeurd = 1,

    /// <summary>De licentie (onderwerp) is opgegeven.</summary>
    LicentieOpgegeven = 2,

    GpuBeschikbaar = 3,

    /// <summary>Het quotum van het netwerk (onderwerp) is gemeten.</summary>
    QuotumGemeten = 4,

    /// <summary>De instelling heeft het netwerk (onderwerp) voor dit examen aangewezen: een andere actie dan het bewijs.</summary>
    NetwerkAangewezen = 5,
}

/// <summary>De drie bewijslagen: proef per netwerk, bureaubladen klaar, klaar voor toegang.</summary>
public enum BewijsLaagSoort
{
    Netwerkproef = 1,
    BureaubladenKlaar = 2,
    KlaarVoorToegang = 3,
}

/// <summary>Waarom een antwoord Onbekend is.</summary>
public enum OnbekendReden
{
    /// <summary>De schemaversie van de feed is niet de versie die de app leest.</summary>
    SchemaversieOnbekend = 0,
}

/// <summary>
/// De staat van de bron zoals het gezondheidseindpunt hem meldt. Een vaste code voor een bewakingsprogramma: de
/// woorden mogen veranderen, de codes niet.
/// </summary>
public enum GezondheidStatus
{
    Ok = 0,

    /// <summary>De feed is ouder dan de stale-tijd.</summary>
    Verouderd = 1,

    /// <summary>Er is geen feed, of de feed is niet te lezen.</summary>
    GeenBron = 2,

    /// <summary>De feed heeft een schemaversie die de app niet leest.</summary>
    SchemaversieOnbekend = 3,
}
