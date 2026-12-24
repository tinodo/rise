namespace Rise.App.Contracts;

/// <summary>
/// De gegevensstroom van de engine naar de app, zoals de app hem leest (schemaversie 1).
/// Alleen verzonnen waarden in de voorbeeldbestanden; geen echte ID's.
/// </summary>
public sealed record EngineFeed(
    int SchemaVersion,
    DateTimeOffset GeneratedAt,
    IReadOnlyList<FeedProfile> Profiles,
    IReadOnlyList<FeedExam> Exams,
    IReadOnlyList<FeedNetwork> Networks,
    IReadOnlyList<FeedGpuPool> GpuPools);

public sealed record FeedProfile(string Id, string Naam, bool VraagtGpu);

public sealed record FeedExam(
    string Id,
    string ProfielId,
    string Naam,
    DateOnly Dag,
    TimeOnly Start,
    TimeOnly Einde,
    int Plekken,
    double? Kans,
    double Doel,
    IReadOnlyList<FeedVoorwaarde> Voorwaarden);

public sealed record FeedVoorwaarde(string Naam, FeedVoorwaardeToestand Toestand);

public enum FeedVoorwaardeToestand
{
    InOrde = 0,
    Ontbreekt = 1,
    Onhaalbaar = 2,
    NietGemeten = 3,
}

public sealed record FeedNetwork(
    string Id,
    string Naam,
    bool Aangewezen,
    bool BewijsGeldig,
    string BeperktDoor,
    int QuotumTekortVcpu,
    IReadOnlyList<FeedUurAanbod> Aanbod);

public sealed record FeedUurAanbod(int Uur, int Plekken);

public sealed record FeedGpuPool(string ProfielId, int Capaciteit, int Gepland, int Buffer);
