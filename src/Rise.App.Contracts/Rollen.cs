namespace Rise.App.Contracts;

/// <summary>De rollen van RISE; de waarden zijn de namen van de app-rollen.</summary>
public static class Rollen
{
    public const string Toetscoordinator = "Toetscoordinator";
    public const string Examenleider = "Examenleider";
    public const string Examenregisseur = "Examenregisseur";
    public const string Surveillant = "Surveillant";
    public const string Servicedesk = "Servicedesk";
    public const string Studentbegeleider = "Studentbegeleider";
    public const string Examinator = "Examinator";
    public const string ApplicatieBeheerder = "ApplicatieBeheerder";
    public const string Platformbeheerder = "Platformbeheerder";
    public const string SecurityPrivacy = "SecurityPrivacy";
    public const string Commissie = "Commissie";
    public const string Netwerkteam = "Netwerkteam";
    public const string Student = "Student";

    public static readonly IReadOnlyList<string> Alle =
    [
        Toetscoordinator, Examenleider, Examenregisseur, Surveillant, Servicedesk, Studentbegeleider, Examinator,
        ApplicatieBeheerder, Platformbeheerder, SecurityPrivacy, Commissie, Netwerkteam, Student,
    ];
}

/// <summary>De apps van RISE, elk met een eigen vraag.</summary>
public enum RiseApp
{
    Rooster = 0,
    Regiekamer = 1,
    Capaciteit = 2,
    Atelier = 3,
    Inzicht = 4,
    Beheer = 5,
    MijnExamen = 6,
}

/// <summary>Welke rol welke app ziet. De API leidt het leesbeleid hieruit af; schrijven kan smaller zijn.</summary>
public static class RolToegang
{
    private static readonly IReadOnlyDictionary<RiseApp, IReadOnlyList<string>> PerApp = new Dictionary<RiseApp, IReadOnlyList<string>>
    {
        [RiseApp.Rooster] = [Rollen.Toetscoordinator, Rollen.Examenleider, Rollen.Studentbegeleider, Rollen.Examinator, Rollen.Platformbeheerder],
        [RiseApp.Regiekamer] = [Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Surveillant, Rollen.Servicedesk, Rollen.Platformbeheerder],
        [RiseApp.Capaciteit] = [Rollen.Platformbeheerder, Rollen.Toetscoordinator, Rollen.Netwerkteam],
        [RiseApp.Atelier] = [Rollen.ApplicatieBeheerder, Rollen.Examinator, Rollen.Platformbeheerder],
        [RiseApp.Inzicht] = [Rollen.Platformbeheerder, Rollen.Commissie, Rollen.SecurityPrivacy, Rollen.Toetscoordinator],
        [RiseApp.Beheer] = [Rollen.Platformbeheerder, Rollen.SecurityPrivacy],
        [RiseApp.MijnExamen] = [Rollen.Student, Rollen.Platformbeheerder],
    };

    // Schrijven is smaller dan lezen. De API handhaaft deze rollen; het scherm toont alleen de knoppen die erbij horen.

    /// <summary>Wie examens mag inplannen en wijzigen.</summary>
    public static readonly IReadOnlyList<string> Plannen = [Rollen.Toetscoordinator, Rollen.Examenleider, Rollen.Platformbeheerder];

    /// <summary>Wie een examen mag annuleren.</summary>
    public static readonly IReadOnlyList<string> Annuleren = [Rollen.Toetscoordinator, Rollen.Platformbeheerder];

    /// <summary>Wie voorzieningen mag vastleggen.</summary>
    public static readonly IReadOnlyList<string> Voorzieningen = [Rollen.Studentbegeleider, Rollen.Toetscoordinator, Rollen.Platformbeheerder];

    /// <summary>
    /// Wie in Capaciteit een netwerk mag aanwijzen of er een verzoek voor maakt. Wie plant kan daarnaast vanuit het
    /// rooster om een netwerk vragen; dat maakt alleen het verzoek.
    /// </summary>
    public static readonly IReadOnlyList<string> Netwerken = [Rollen.Platformbeheerder];

    public static IReadOnlyList<string> VoorApp(RiseApp app) => PerApp[app];

    /// <summary>De apps die iemand met deze rollen ziet, in de volgorde van de balk.</summary>
    public static IReadOnlyList<RiseApp> Apps(IEnumerable<string> rollen)
    {
        var eigen = rollen.ToHashSet(StringComparer.Ordinal);
        return [.. PerApp.Where(a => a.Value.Any(eigen.Contains)).Select(a => a.Key).Order()];
    }
}
