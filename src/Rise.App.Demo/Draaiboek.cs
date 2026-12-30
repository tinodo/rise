using System.Globalization;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Een plek van een examen. De reserveplekken komen na de studenten, in het eerste netwerk.</summary>
internal sealed record Stoel(string Code, int Nummer, string Groep, string NetwerkId, bool Reserve);

/// <summary>Een plek zoals hij er op het moment van kijken bij staat.</summary>
internal sealed record PlekStand(
    Stoel Stoel,
    PlekToestand Toestand,
    PlekPunt Punt,
    DateTimeOffset Begin,
    DateTimeOffset Einde,
    DateTimeOffset? Sinds,
    DateTimeOffset? Gemaakt)
{
    public string Code => Stoel.Code;

    public bool Vervangbaar =>
        Toestand != PlekToestand.Afgelopen
        && Punt is not (PlekPunt.WordtVervangen or PlekPunt.GeenCapaciteit or PlekPunt.WordtGemaakt);
}

/// <summary>Een fout die in de voorbeeldweek op een plek gebeurt, een aantal minuten na de start.</summary>
internal sealed record Storing(string Plek, PlekToestand Toestand, PlekPunt Punt, int Minuten);

/// <summary>Dinsdagochtend: dertig bureaubladen van Biologie komen niet klaar.</summary>
internal static class TekortDinsdag
{
    public const string Id = "B-0112";
    public const string ExamenId = "e-biologie";
    public const string Groep = "A1.14";
    public const int Plekken = 30;

    public static readonly DateOnly Dag = new(2027, 1, 12);

    public static readonly IReadOnlyList<string> Codes =
        [.. Enumerable.Range(67, Plekken).Select(n => FormattableString.Invariant($"B-{n:000}"))];

    public static DateTimeOffset Gezien(Examen examen) => examen.Begin.AddMinutes(-22);

    /// <summary>Wat in de voorbeeldweek is gekozen als je na afloop kijkt en niemand in de voorbeeldomgeving koos.</summary>
    public static Besluitkeuze Achteraf { get; } =
        new(Id, BesluitOptie.ReserveInzetten, Voorbeeldinstelling.Coordinator, Demotijd.Op(Dag, new(8, 42)));
}

/// <summary>Donderdagochtend: op veertien plekken van Wiskunde B start MATLAB niet.</summary>
internal static class IncidentDonderdag
{
    public const string Id = "C-0114";
    public const string ExamenId = "e-wiskunde-b";
    public const string Groep = "B2.03";
    public const int Plekken = 14;

    public static readonly DateOnly Dag = new(2027, 1, 14);

    public static readonly IReadOnlyList<string> Codes =
        [.. Enumerable.Range(0, Plekken).Select(i => FormattableString.Invariant($"A-{181 + (4 * i):000}"))];

    public static DateTimeOffset Gezien(Examen examen) => examen.Begin.AddMinutes(19);

    public static Incidentkeuze Achteraf { get; } =
        new(Id, IncidentOptie.PlekkenVervangen, Voorbeeldinstelling.Coordinator, Demotijd.Op(Dag, new(9, 20)));
}

/// <summary>
/// Wat er in de voorbeeldweek gebeurt en hoe de keuzes in de Regiekamer dat veranderen. De Regiekamer en het bewijs rekenen
/// allebei hiermee, zodat de schermen elkaar niet tegenspreken.
/// </summary>
internal static class Draaiboek
{
    public const int Vervangminuten = 5;

    /// <summary>Zoveel plekken met het incident kunnen naar de reserve.</summary>
    public const int ReserveBijIncident = 12;

    /// <summary>Wanneer de plekken met het incident weer werken na de keuze.</summary>
    public static DateTimeOffset HersteldOp(Incidentkeuze keuze) => keuze.Tijdstip.AddMinutes(keuze.Optie switch
    {
        IncidentOptie.PlekkenVervangen => 7,
        IncidentOptie.VorigeVersie => 20,
        _ => 3,
    });

    private static readonly Dictionary<string, char> Letters = new(StringComparer.Ordinal)
    {
        ["e-algebra-1"] = 'L',
        ["e-scheikunde-2"] = 'C',
        ["e-mechanica"] = 'M',
        ["e-biologie"] = 'B',
        ["e-anatomie"] = 'N',
        ["e-recht-1"] = 'R',
        ["e-economie"] = 'E',
        ["e-organische-chemie"] = 'O',
        ["e-engels-a"] = 'G',
        ["e-wiskunde-b"] = 'A',
        ["e-tekenen"] = 'T',
        ["e-statistiek-1"] = 'S',
        ["e-natuurkunde-2"] = 'P',
        ["e-marketing-1"] = 'K',
        ["e-informatica"] = 'I',
        ["e-geschiedenis"] = 'H',
        ["e-bedrijfskunde"] = 'D',
    };

    private static readonly Dictionary<string, Storing[]> Storingen = new(StringComparer.Ordinal)
    {
        ["e-wiskunde-b"] =
        [
            new("A-052", PlekToestand.Probleem, PlekPunt.VerbindingVerbroken, 3),
            new("A-031", PlekToestand.Aandacht, PlekPunt.TrageReactie, 9),
        ],
        ["e-statistiek-1"] =
        [
            new("S-012", PlekToestand.Probleem, PlekPunt.VerbindingVerbroken, 10),
            new("S-013", PlekToestand.Aandacht, PlekPunt.TrageReactie, 10),
            new("S-014", PlekToestand.Aandacht, PlekPunt.TrageReactie, 10),
        ],
    };

    /// <summary>Plekken waar de student nog niet is aangemeld.</summary>
    private static readonly HashSet<string> Wachtend = new(StringComparer.Ordinal)
    {
        "A-007", "A-143", "T-022", "S-044", "S-087", "S-133", "S-201", "S-276", "S-350", "S-431", "S-512",
    };

    public static bool TekortSpeelt(Examen examen) =>
        examen.Gepubliceerd && examen.Id == TekortDinsdag.ExamenId && examen.Dag == TekortDinsdag.Dag;

    public static bool IncidentSpeelt(Examen examen) =>
        examen.Gepubliceerd && examen.Id == IncidentDonderdag.ExamenId && examen.Dag == IncidentDonderdag.Dag;

    public static IReadOnlyList<Storing> StoringenVan(Examen examen) =>
        examen.Gepubliceerd && examen.Dag == IncidentDonderdag.Dag ? Storingen.GetValueOrDefault(examen.Id) ?? [] : [];

    /// <summary>De keuze bij het tekort; na afloop van het examen telt de keuze van toen.</summary>
    public static Besluitkeuze? Keuze(RegieStaat regie, Examen examen, DateTimeOffset nu) =>
        regie.Keuzes.FirstOrDefault(k => k.Id == TekortDinsdag.Id && k.Tijdstip <= nu)
        ?? (TekortSpeelt(examen) && nu >= examen.Eind ? TekortDinsdag.Achteraf : null);

    public static Incidentkeuze? IncidentKeuze(RegieStaat regie, Examen examen, DateTimeOffset nu) =>
        regie.Incidentkeuzes.FirstOrDefault(k => k.Id == IncidentDonderdag.Id && k.Tijdstip <= nu)
        ?? (IncidentSpeelt(examen) && nu >= examen.Eind ? IncidentDonderdag.Achteraf : null);

    /// <summary>
    /// Wanneer de laatste ontbrekende plek van het tekort klaar is; leeg zolang er niet is gekozen of als de keuze niet alles
    /// oplost.
    /// </summary>
    public static DateTimeOffset? Opgelost(Examen examen, RegieStaat regie, DateTimeOffset nu) =>
        Keuze(regie, examen, nu) is { } keuze ? KlaarOp(examen, keuze, TekortDinsdag.Plekken - 1) : null;

    /// <summary>Wanneer de bureaubladen klaar waren (laag 2) en wanneer de toegang is geproefd (laag 3).</summary>
    public static (DateTimeOffset? Klaar, DateTimeOffset? Toegang) Gereedtijden(Examen examen, RegieStaat regie, DateTimeOffset nu)
    {
        if (!TekortSpeelt(examen))
        {
            return (examen.Begin.AddMinutes(-30), examen.Begin.AddMinutes(-16));
        }

        return Opgelost(examen, regie, nu) is { } opgelost ? (opgelost, opgelost.AddMinutes(2)) : (null, null);
    }

    public static IReadOnlyList<Groep> Groepen(Examen examen) =>
        examen.Groepen.Count > 0 ? examen.Groepen : Voorbeeldinstelling.Verdeel(examen.Studenten, examen.Netwerken);

    public static IReadOnlyList<Stoel> Stoelen(Examen examen)
    {
        var letter = Letters.GetValueOrDefault(examen.Id, 'X');
        var stoelen = new List<Stoel>(examen.Plekken);
        foreach (var groep in Groepen(examen))
        {
            for (var i = 0; i < groep.Plekken; i++)
            {
                Voeg(groep.Naam, groep.NetwerkId, reserve: false);
            }
        }

        for (var i = 0; i < examen.Reserve; i++)
        {
            Voeg(RegieGroepen.Reserve, examen.Netwerken[0], reserve: true);
        }

        return stoelen;

        void Voeg(string groep, string netwerkId, bool reserve)
        {
            var nummer = stoelen.Count + 1;
            stoelen.Add(new(string.Create(CultureInfo.InvariantCulture, $"{letter}-{nummer:000}"), nummer, groep, netwerkId, reserve));
        }
    }

    /// <summary>Alle plekken van een examen op een moment, met alles wat er tot dan is gebeurd en gekozen.</summary>
    public static IReadOnlyList<PlekStand> Plekken(Momentopname beeld, Examen examen, DateTimeOffset nu)
    {
        var stoelen = Stoelen(examen);
        var regie = beeld.Regie;
        var extra = ExtraTijd(beeld, examen, stoelen);
        var verlengd = regie.Verlengingen
            .Where(v => v.ExamenId == examen.Id && v.Tijdstip <= nu)
            .ToLookup(v => v.Plek, v => v.Minuten, StringComparer.Ordinal);
        var vervangen = regie.Vervangingen
            .Where(v => v.ExamenId == examen.Id && v.Tijdstip <= nu)
            .ToLookup(v => v.Plek, v => v.Tijdstip, StringComparer.Ordinal);
        var tekort = TekortSpeelt(examen);
        var keuze = tekort ? Keuze(regie, examen, nu) : null;
        var incident = IncidentSpeelt(examen) && nu >= IncidentDonderdag.Gezien(examen);
        var incidentKeuze = incident ? IncidentKeuze(regie, examen, nu) : null;
        var reserveIngezet = keuze?.Optie == BesluitOptie.ReserveInzetten || incidentKeuze?.Optie == IncidentOptie.NaarReserve;
        var storingen = StoringenVan(examen);

        return [.. stoelen.Where(s => !(s.Reserve && reserveIngezet)).Select(Stand)];

        PlekStand Stand(Stoel stoel)
        {
            var ontbrekend = tekort ? Plaats(TekortDinsdag.Codes, stoel.Code) : -1;
            var verschuiving = keuze?.Optie switch
            {
                BesluitOptie.StartUitstellen => 15,
                BesluitOptie.GroepSplitsen when ontbrekend >= 0 => 30,
                _ => 0,
            };
            var begin = examen.Begin.AddMinutes(verschuiving);
            var einde = examen.Eind.AddMinutes(verschuiving + extra.GetValueOrDefault(stoel.Code) + verlengd[stoel.Code].Sum());
            var werkt = nu >= begin ? PlekToestand.Bezig : PlekToestand.Klaar;

            PlekStand Als(PlekToestand toestand, PlekPunt punt = PlekPunt.Geen, DateTimeOffset? sinds = null, DateTimeOffset? gemaakt = null)
            {
                var moment = gemaakt ?? examen.Begin.AddMinutes(-80 + (stoel.Nummer % 7));
                return new(stoel, toestand, punt, begin, einde, sinds, moment <= nu ? moment : null);
            }

            PlekStand NietKlaar(PlekPunt punt, DateTimeOffset? sinds = null) =>
                new(stoel, PlekToestand.NietKlaar, punt, begin, einde, sinds, null);

            if (nu >= einde)
            {
                return Als(PlekToestand.Afgelopen);
            }

            if (vervangen[stoel.Code].Any())
            {
                var gevraagd = vervangen[stoel.Code].Max();
                return nu < gevraagd.AddMinutes(Vervangminuten)
                    ? NietKlaar(PlekPunt.WordtVervangen, gevraagd)
                    : Als(werkt, gemaakt: gevraagd.AddMinutes(Vervangminuten));
            }

            if (stoel.Reserve)
            {
                return Als(PlekToestand.Reserve);
            }

            if (ontbrekend >= 0)
            {
                if (keuze is not null && KlaarOp(examen, keuze, ontbrekend) is { } klaar && nu >= klaar)
                {
                    return Als(werkt, gemaakt: klaar);
                }

                var gezien = TekortDinsdag.Gezien(examen);
                return nu >= gezien ? NietKlaar(PlekPunt.GeenCapaciteit, gezien) : NietKlaar(PlekPunt.WordtGemaakt);
            }

            if (nu < examen.Begin.AddMinutes(-30))
            {
                return NietKlaar(PlekPunt.WordtGemaakt);
            }

            var defect = incident ? Plaats(IncidentDonderdag.Codes, stoel.Code) : -1;
            if (defect >= 0)
            {
                var sinds = IncidentDonderdag.Gezien(examen);
                if (incidentKeuze is not { } gekozen)
                {
                    return Als(PlekToestand.Probleem, PlekPunt.ToepassingStartNiet, sinds);
                }

                if (gekozen.Optie == IncidentOptie.NaarReserve && defect >= ReserveBijIncident)
                {
                    return Als(PlekToestand.Probleem, PlekPunt.ToepassingStartNiet, sinds);
                }

                var hersteld = HersteldOp(gekozen);
                return nu < hersteld
                    ? NietKlaar(PlekPunt.WordtVervangen, gekozen.Tijdstip)
                    : Als(PlekToestand.Bezig, gemaakt: gekozen.Optie == IncidentOptie.NaarReserve ? null : hersteld);
            }

            if (storingen.FirstOrDefault(s => s.Plek == stoel.Code && nu >= examen.Begin.AddMinutes(s.Minuten)) is { } storing)
            {
                return Als(storing.Toestand, storing.Punt, examen.Begin.AddMinutes(storing.Minuten));
            }

            return Als(Wachtend.Contains(stoel.Code) ? PlekToestand.Klaar : werkt);
        }
    }

    /// <summary>Wanneer een ontbrekende plek klaar is, afhankelijk van de keuze; leeg als die keuze hem niet oplost.</summary>
    private static DateTimeOffset? KlaarOp(Examen examen, Besluitkeuze keuze, int plaats) => keuze.Optie switch
    {
        BesluitOptie.ReserveInzetten => keuze.Tijdstip.AddMinutes(plaats < 8 ? 2 : 11),
        BesluitOptie.ElderVersnellen => plaats < 10 ? keuze.Tijdstip.AddMinutes(10) : null,
        BesluitOptie.StartUitstellen => keuze.Tijdstip.AddMinutes(15),
        _ => examen.Begin.AddMinutes(30),
    };

    private static Dictionary<string, int> ExtraTijd(Momentopname beeld, Examen examen, IReadOnlyList<Stoel> stoelen)
    {
        var extra = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var voorziening in beeld.Voorzieningen.Where(v =>
            v.ExamenId == examen.Id && v.Verwerkt && v.Soort == VoorzieningSoort.ExtraTijd))
        {
            var minuten = (int)Math.Ceiling(examen.DuurMinuten * voorziening.ExtraProcent / 100.0);
            foreach (var stoel in stoelen.Where(s => s.Groep == voorziening.Groep).Take(voorziening.Plekken))
            {
                extra[stoel.Code] = Math.Max(extra.GetValueOrDefault(stoel.Code), minuten);
            }
        }

        return extra;
    }

    private static int Plaats(IReadOnlyList<string> codes, string code)
    {
        for (var i = 0; i < codes.Count; i++)
        {
            if (codes[i] == code)
            {
                return i;
            }
        }

        return -1;
    }
}
