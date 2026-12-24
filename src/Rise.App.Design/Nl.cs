using System.Globalization;

namespace Rise.App.Design;

/// <summary>
/// Nederlandse weergave zonder cultuurgegevens: cijfers met komma, tijden van 24 uur, korte datums.
/// Blazor WebAssembly levert niet altijd de volledige cultuurgegevens mee, dus de woorden staan hier.
/// </summary>
public static class Nl
{
    private static readonly string[] Dagen = ["zondag", "maandag", "dinsdag", "woensdag", "donderdag", "vrijdag", "zaterdag"];
    private static readonly string[] DagenKort = ["zo", "ma", "di", "wo", "do", "vr", "za"];
    private static readonly string[] Maanden = ["januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september", "oktober", "november", "december"];
    private static readonly string[] MaandenKort = ["jan", "feb", "mrt", "apr", "mei", "jun", "jul", "aug", "sep", "okt", "nov", "dec"];

    /// <summary>donderdag 14 januari</summary>
    public static string Datum(DateOnly dag) =>
        $"{Dagen[(int)dag.DayOfWeek]} {dag.Day} {Maanden[dag.Month - 1]}";

    /// <summary>do 14 jan</summary>
    public static string DatumKort(DateOnly dag) =>
        $"{DagenKort[(int)dag.DayOfWeek]} {dag.Day} {MaandenKort[dag.Month - 1]}";

    /// <summary>09:00</summary>
    public static string Tijd(TimeOnly tijd) => tijd.ToString("HH:mm", CultureInfo.InvariantCulture);

    /// <summary>08:52:10, in de tijdzone van de waarde zelf.</summary>
    public static string Tijd(DateTimeOffset moment) => moment.ToString("HH:mm:ss", CultureInfo.InvariantCulture);

    /// <summary>08:52, in de tijdzone van de waarde zelf.</summary>
    public static string TijdKort(DateTimeOffset moment) => moment.ToString("HH:mm", CultureInfo.InvariantCulture);

    /// <summary>99,6</summary>
    public static string Getal(double waarde, int decimalen) =>
        waarde.ToString("F" + decimalen.ToString(CultureInfo.InvariantCulture), CultureInfo.InvariantCulture).Replace('.', ',');

    /// <summary>De kans als percentage zonder het procentteken: 0,996 wordt 99,6.</summary>
    public static string Procent(double kans, int decimalen = 1) => Getal(kans * 100, decimalen);

    /// <summary>1.000</summary>
    public static string Aantal(int aantal) =>
        aantal.ToString("#,##0", CultureInfo.InvariantCulture).Replace(',', '.');
}
