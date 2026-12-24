namespace Rise.App.Api;

public enum BeleidUitkomst
{
    Toegestaan,
    NietIngelogd,
    GeenRol,
}

/// <summary>
/// Beleid per eindpunt: de rollen die een eindpunt mogen aanroepen. Een eindpunt zonder beleid bestaat niet.
/// Een weigering geeft altijd dezelfde neutrale melding, zonder gegevens.
/// </summary>
public sealed record Beleid(string Naam, IReadOnlySet<string> ToegestaneRollen, bool Anoniem = false)
{
    public static readonly Beleid Open = new("anoniem", new HashSet<string>(), Anoniem: true);

    public static readonly Beleid CapaciteitLezen = new(
        "capaciteit.lezen",
        new HashSet<string> { Rollen.Platformbeheerder, Rollen.Toetscoordinator });

    public BeleidUitkomst Toets(Gebruiker? gebruiker)
    {
        if (Anoniem)
        {
            return BeleidUitkomst.Toegestaan;
        }

        if (gebruiker is null)
        {
            return BeleidUitkomst.NietIngelogd;
        }

        return gebruiker.Rollen.Overlaps(ToegestaneRollen) ? BeleidUitkomst.Toegestaan : BeleidUitkomst.GeenRol;
    }

    public static ApiAntwoord Weiger(BeleidUitkomst uitkomst) => uitkomst switch
    {
        BeleidUitkomst.NietIngelogd => ApiAntwoord.Fout(401, "Meld je aan met je account van de eigen organisatie."),
        _ => ApiAntwoord.Fout(403, "Je hebt hiervoor geen rol. Vraag het aan Security en privacy."),
    };
}
