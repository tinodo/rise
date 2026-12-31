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
        [RiseApp.Atelier] = [Rollen.ApplicatieBeheerder, Rollen.Examinator, Rollen.SecurityPrivacy, Rollen.Platformbeheerder],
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

    /// <summary>Wie in de Regiekamer alles ziet: het overzicht, de examenzaal en de besluiten.</summary>
    public static readonly IReadOnlyList<string> RegieOverzicht = [Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Platformbeheerder];

    /// <summary>Wie bevestigt dat de examenmap van T-60 is uitgedeeld.</summary>
    public static readonly IReadOnlyList<string> ExamenmapBevestigen = [Rollen.Examenregisseur, Rollen.Platformbeheerder];

    /// <summary>Wie op een student mag zoeken en de identiteit mag tonen.</summary>
    public static readonly IReadOnlyList<string> RegieZoeken = [Rollen.Servicedesk, Rollen.Examenregisseur, Rollen.Platformbeheerder];

    /// <summary>Wie de stand van een groep ziet en hulp kan vragen.</summary>
    public static readonly IReadOnlyList<string> Zaalstand =
        [Rollen.Surveillant, Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Platformbeheerder];

    public static readonly IReadOnlyList<string> PlekVervangen =
        [Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Servicedesk, Rollen.Platformbeheerder];

    /// <summary>Wie een eindtijd mag verlengen. De servicedesk kan dat alleen voorstellen.</summary>
    public static readonly IReadOnlyList<string> Verlengen = [Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Platformbeheerder];

    public static readonly IReadOnlyList<string> VerlengingVoorstellen =
        [Rollen.Servicedesk, Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Platformbeheerder];

    /// <summary>Wie bij een besluit of incident een optie kiest.</summary>
    public static readonly IReadOnlyList<string> Beslissen = [Rollen.Examenregisseur, Rollen.Examenleider, Rollen.Platformbeheerder];

    /// <summary>Wie in het Atelier een imageversie of app aanvraagt en licentieaantallen vastlegt.</summary>
    public static readonly IReadOnlyList<string> AtelierBeheren = [Rollen.ApplicatieBeheerder, Rollen.Platformbeheerder];

    /// <summary>Wie een licentieaantal opgeeft; een aantal is een verklaring van de instelling, geen meting.</summary>
    public static readonly IReadOnlyList<string> AtelierLicentie =
        [Rollen.ApplicatieBeheerder, Rollen.Examinator, Rollen.Platformbeheerder];

    /// <summary>Wie een imageversie intrekt of een profiel op een andere versie zet.</summary>
    public static readonly IReadOnlyList<string> AtelierIntrekken =
        [Rollen.ApplicatieBeheerder, Rollen.SecurityPrivacy, Rollen.Platformbeheerder];

    /// <summary>
    /// Wie goedkeurt. Per soort goedkeuring telt alleen de rol die erbij hoort; de platformbeheerder keurt niet goed.
    /// </summary>
    public static readonly IReadOnlyList<string> AtelierGoedkeuren =
        [Rollen.ApplicatieBeheerder, Rollen.SecurityPrivacy, Rollen.Examinator];

    /// <summary>Wie een proefzitting start en de controlelijst invult.</summary>
    public static readonly IReadOnlyList<string> Proefzitting = [Rollen.Examinator, Rollen.Platformbeheerder];

    /// <summary>Wie de vangrails, leesrollen, privacyverzoeken en de woordkeuze beheert.</summary>
    public static readonly IReadOnlyList<string> Beheren = [Rollen.SecurityPrivacy];

    /// <summary>Wie de kosten en wat RISE leert ziet; de commissie niet.</summary>
    public static readonly IReadOnlyList<string> InzichtCijfers =
        [Rollen.Platformbeheerder, Rollen.Toetscoordinator, Rollen.SecurityPrivacy];

    /// <summary>Wie het auditlogboek ziet.</summary>
    public static readonly IReadOnlyList<string> InzichtAudit = [Rollen.SecurityPrivacy, Rollen.Platformbeheerder];

    /// <summary>Wie een leervoorstel overneemt, een voorstel aan het Atelier doet of de opslag opnieuw bevraagt.</summary>
    public static readonly IReadOnlyList<string> InzichtBeheren = [Rollen.Platformbeheerder];

    /// <summary>Wie achtergebleven Entra-apparaten mag opruimen, met zijn eigen rechten.</summary>
    public static readonly IReadOnlyList<string> ApparatenOpruimen = [Rollen.Platformbeheerder, Rollen.SecurityPrivacy];

    public static IReadOnlyList<string> VoorApp(RiseApp app) => PerApp[app];

    /// <summary>De apps die iemand met deze rollen ziet, in de volgorde van de balk.</summary>
    public static IReadOnlyList<RiseApp> Apps(IEnumerable<string> rollen)
    {
        var eigen = rollen.ToHashSet(StringComparer.Ordinal);
        return [.. PerApp.Where(a => a.Value.Any(eigen.Contains)).Select(a => a.Key).Order()];
    }
}
