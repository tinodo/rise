using System.Globalization;
using Rise.App.Contracts;
using Rise.App.Design;

namespace Rise.App.Web.Onderdelen;

/// <summary>Wat de weekschermen delen: de kop van de week en de link naar de vorige of volgende week.</summary>
public static class Weken
{
    /// <summary>"Week 2 · 11 tot 17 januari 2027".</summary>
    public static string Kop(ITeksten T, RoosterOverzichtDto overzicht)
    {
        ArgumentNullException.ThrowIfNull(T);
        ArgumentNullException.ThrowIfNull(overzicht);
        var van = overzicht.Van.Month == overzicht.TotEnMet.Month
            ? overzicht.Van.Day.ToString(CultureInfo.InvariantCulture)
            : T.Opmaak.DagMaand(overzicht.Van);
        return T["Week_Kop", overzicht.Week, van, T.Opmaak.DagMaand(overzicht.TotEnMet), overzicht.TotEnMet.Year];
    }

    public static string Link(string pad, DateOnly maandag) =>
        pad + "?week=" + ISOWeek.GetWeekOfYear(maandag.ToDateTime(TimeOnly.MinValue)).ToString(CultureInfo.InvariantCulture);

    /// <summary>Het pad van de API voor een week; zonder nummer de week die nu telt.</summary>
    public static string ApiPad(int? week) => week is { } nummer
        ? "api/rooster?week=" + nummer.ToString(CultureInfo.InvariantCulture)
        : "api/rooster";
}
