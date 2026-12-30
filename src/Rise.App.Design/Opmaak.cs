using System.Globalization;

namespace Rise.App.Design;

/// <summary>
/// Weergave van datums, tijden en getallen per taal, zonder cultuurgegevens: Blazor WebAssembly levert niet altijd
/// de volledige cultuurgegevens mee, dus de woorden en tekens staan hier. Tijden zijn in elke taal van 24 uur.
/// </summary>
public sealed class Opmaak(Taal taal)
{
    private sealed record Gegevens(
        string[] Dagen,
        string[] DagenKort,
        string[] Maanden,
        string[] MaandenKort,
        char Decimaalteken,
        char Duizendtal);

    private static readonly Gegevens Nederlands = new(
        ["zondag", "maandag", "dinsdag", "woensdag", "donderdag", "vrijdag", "zaterdag"],
        ["zo", "ma", "di", "wo", "do", "vr", "za"],
        ["januari", "februari", "maart", "april", "mei", "juni", "juli", "augustus", "september", "oktober", "november", "december"],
        ["jan", "feb", "mrt", "apr", "mei", "jun", "jul", "aug", "sep", "okt", "nov", "dec"],
        ',',
        '.');

    private static readonly Gegevens Engels = new(
        ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"],
        ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"],
        ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"],
        ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"],
        '.',
        ',');

    public Taal Taal { get; } = taal;

    private Gegevens G => Taal == Taal.En ? Engels : Nederlands;

    /// <summary>donderdag 14 januari / Thursday 14 January</summary>
    public string Datum(DateOnly dag) =>
        $"{G.Dagen[(int)dag.DayOfWeek]} {dag.Day.ToString(CultureInfo.InvariantCulture)} {G.Maanden[dag.Month - 1]}";

    /// <summary>14 januari / 14 January</summary>
    public string DagMaand(DateOnly dag) =>
        $"{dag.Day.ToString(CultureInfo.InvariantCulture)} {G.Maanden[dag.Month - 1]}";

    /// <summary>do 14 jan / Thu 14 Jan</summary>
    public string DatumKort(DateOnly dag) =>
        $"{G.DagenKort[(int)dag.DayOfWeek]} {dag.Day.ToString(CultureInfo.InvariantCulture)} {G.MaandenKort[dag.Month - 1]}";

    /// <summary>14 januari 2027 / 14 January 2027</summary>
    public string DatumJaar(DateOnly dag) => $"{DagMaand(dag)} {dag.Year.ToString(CultureInfo.InvariantCulture)}";

    /// <summary>januari 2027 / January 2027</summary>
    public string MaandJaar(DateOnly dag) =>
        $"{G.Maanden[dag.Month - 1]} {dag.Year.ToString(CultureInfo.InvariantCulture)}";

    /// <summary>do 14 jan 13:20, in de tijdzone van de waarde zelf.</summary>
    public string DatumTijd(DateTimeOffset moment) =>
        $"{DatumKort(DateOnly.FromDateTime(moment.DateTime))} {TijdKort(moment)}";

    /// <summary>09:00</summary>
    public string Tijd(TimeOnly tijd) => tijd.ToString("HH:mm", CultureInfo.InvariantCulture);

    /// <summary>08:52:10, in de tijdzone van de waarde zelf.</summary>
    public string Tijd(DateTimeOffset moment) => moment.ToString("HH:mm:ss", CultureInfo.InvariantCulture);

    /// <summary>08:52, in de tijdzone van de waarde zelf.</summary>
    public string TijdKort(DateTimeOffset moment) => moment.ToString("HH:mm", CultureInfo.InvariantCulture);

    /// <summary>99,6 / 99.6</summary>
    public string Getal(double waarde, int decimalen) =>
        waarde.ToString("F" + decimalen.ToString(CultureInfo.InvariantCulture), CultureInfo.InvariantCulture).Replace('.', G.Decimaalteken);

    /// <summary>De kans als percentage zonder het procentteken: 0,996 wordt 99,6.</summary>
    public string Procent(double kans, int decimalen = 1) => Getal(kans * 100, decimalen);

    /// <summary>1.000 / 1,000</summary>
    public string Aantal(int aantal) =>
        aantal.ToString("#,##0", CultureInfo.InvariantCulture).Replace(',', G.Duizendtal);

    /// <summary>€ 1.121,40 / €1,121.40</summary>
    public string Euro(decimal bedrag)
    {
        var cijfers = bedrag.ToString("#,##0.00", CultureInfo.InvariantCulture)
            .Select(teken => teken == ',' ? G.Duizendtal : teken == '.' ? G.Decimaalteken : teken);
        return (Taal == Taal.En ? "€" : "€ ") + string.Concat(cijfers);
    }
}
