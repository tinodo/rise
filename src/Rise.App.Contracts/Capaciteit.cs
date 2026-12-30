namespace Rise.App.Contracts;

/// <summary>Hoe een netwerk van de instelling ervoor staat voor examens.</summary>
public enum NetwerkStatus
{
    Aangewezen = 0,
    NogNietAangewezen = 1,

    /// <summary>Het subnet heeft te weinig vrije adressen voor examenbureaubladen.</summary>
    TeKlein = 2,
}

/// <summary>
/// Een netwerk zoals RISE het kent. RISE maakt of wijzigt geen netwerken: het adviseert en meet na. Het aanbod is wat het
/// netwerk kan leveren; voorwaardelijk aanbod telt pas als het netwerk is aangewezen, bewezen en het quotum klopt.
/// </summary>
public sealed record NetwerkRegelDto(
    string Id,
    string Naam,
    string Regio,
    string Subnet,
    int VrijeAdressen,
    DateTimeOffset? Proef,
    NetwerkStatus Status,
    int Aanbod,
    bool Voorwaardelijk,
    IReadOnlyList<BeperkingsFactor> BeperktDoor,
    int QuotumTekortVcpu,
    string? VerzoekId);

public sealed record NetwerkenDto(
    IReadOnlyList<NetwerkRegelDto> Netwerken,
    int ProefGeldigDagen,
    int ToelatingProefUren,
    int MinVrijeAdressen);

/// <summary>Een punt van een netwerkverzoek; de pagina kiest de woorden.</summary>
public enum VerzoekPunt
{
    Subnet = 1,
    Licentieserver = 2,
    Dns = 3,
    Delegatie = 4,
    ForcedTunneling = 5,
}

/// <summary>Of RISE een punt heeft nagemeten; wat niet te meten is blijft onbekend.</summary>
public enum MetingStand
{
    NietGemeten = 0,
    InOrde = 1,
    NietInOrde = 2,
    Onbekend = 3,
}

public sealed record VerzoekPuntDto(VerzoekPunt Punt, MetingStand Meting);

/// <summary>Wat het netwerkteam moet regelen. Er staan geen adressen, routes of DNS-servers van de instelling in.</summary>
public sealed record NetwerkverzoekDto(
    string Id,
    string NetwerkId,
    string NetwerkNaam,
    string Regio,
    string SubnetGrootte,
    DateOnly ExamenDag,
    DateOnly Uiterlijk,
    DateOnly Gemaakt,
    string Eigenaar,
    bool Open,
    int Poort,
    int ExtraQuotumVcpu,
    IReadOnlyList<VerzoekPuntDto> Punten);

/// <summary>Een netwerk aanwijzen of er een verzoek voor maken.</summary>
public sealed record NetwerkOpdrachtDto(string NetwerkId);

/// <summary>Hoe het quotum van een regio en familie staat tegenover de planning.</summary>
public enum QuotumStatus
{
    /// <summary>Alles is gepland: het quotum bepaalt het aanbod.</summary>
    Bindend = 0,
    Genoeg = 1,
    TeWeinig = 2,

    /// <summary>Wat over is, is de buffer voor GPU en niet boekbaar.</summary>
    Buffer = 3,
}

/// <summary>Quotum in vCPU per regio en familie, tegenover wat op het drukste uur gepland is.</summary>
public sealed record QuotumRegelDto(
    string Regio,
    string Familie,
    bool Gpu,
    bool Voorwaardelijk,
    int Quotum,
    int Gepland,
    int Vrij,
    QuotumStatus Status,
    int BufferPlekken);

/// <summary>Het voorstel om quotum te verhogen; RISE dient niets in.</summary>
public sealed record QuotumAanvraagDto(
    string Netwerk,
    string Regio,
    string Familie,
    int ExtraVcpu,
    string? ExamenNaam,
    double? EffectPunten);

/// <summary>Waarom een regio en familie niet gebruikt mogen worden.</summary>
public enum Uitsluiting
{
    TeKlein = 1,
    BuitenBeleid = 2,
}

public sealed record ToegestaanRegelDto(string Regio, string Familie, bool Toegestaan, bool Voorwaardelijk, Uitsluiting? Uitsluiting);

public sealed record QuotumDto(
    DateOnly Dag,
    TimeOnly Start,
    IReadOnlyList<QuotumRegelDto> Regels,
    QuotumAanvraagDto? Aanvraag,
    IReadOnlyList<ToegestaanRegelDto> Toegestaan);
