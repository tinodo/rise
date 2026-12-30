using Rise.App.Api;
using Rise.App.Contracts;

namespace Rise.App.Demo;

/// <summary>Mijn examen van de voorbeeldstudent op plek A-017: alleen wat over het eigen examen gaat.</summary>
public sealed class DemoMijnExamen(DemoWereld wereld) : IMijnExamenBron
{
    internal const string Plek = "A-017";

    private const string VerbindLink = "https://windows.cloud.microsoft/";

    private static readonly IReadOnlyList<VoorbeeldMomentDto> Momenten =
    [
        new(BerichtDto.Van(BerichtSoort.VoorbeeldStudentKlaar), Demotijd.Op(IncidentDonderdag.Dag, new(8, 52))),
        new(BerichtDto.Van(BerichtSoort.VoorbeeldStudentVervangen), Demotijd.Op(IncidentDonderdag.Dag, new(9, 19))),
    ];

    public ValueTask<MijnExamenDto> MijnExamenAsync(Gebruiker student, DateTimeOffset nu, CancellationToken cancellationToken) =>
        ValueTask.FromResult(Overzicht(new(wereld.Lees(), nu.ToOffset(Demotijd.Offset))));

    private static MijnExamenDto Overzicht(Examenstand stand)
    {
        var examen = stand.Gepubliceerd.FirstOrDefault(e => e.Id == IncidentDonderdag.ExamenId);
        var plek = examen is null || stand.Vandaag > examen.Dag
            ? null
            : Draaiboek.Plekken(stand.Beeld, examen, stand.Nu).FirstOrDefault(p => p.Code == Plek);
        if (examen is null || plek is null)
        {
            return new(stand.Nu, StudentStand.GeenExamen, null, null, null, null, null, null, null, false, null, Momenten);
        }

        var toestand = stand.Vandaag < examen.Dag ? StudentStand.GeenExamen : Toestand(plek, stand.Nu);
        var vervangen = toestand == StudentStand.WordtVervangen;
        return new(
            stand.Nu,
            toestand,
            examen.Naam,
            examen.Dag,
            TimeOnly.FromDateTime(plek.Begin.DateTime),
            TimeOnly.FromDateTime(plek.Einde.DateTime),
            plek.Code,
            plek.Stoel.Groep,
            toestand is StudentStand.Klaar or StudentStand.Bezig ? VerbindLink : null,
            // Een bureaublad wordt pas vervangen als het toetssysteem het werk heeft bevestigd.
            vervangen,
            vervangen ? DemoRegie.Duren(stand)[plek.Stoel.NetwerkId] : null,
            Momenten);
    }

    private static StudentStand Toestand(PlekStand plek, DateTimeOffset nu) => plek switch
    {
        { Punt: PlekPunt.WordtVervangen } => StudentStand.WordtVervangen,
        { Toestand: PlekToestand.Afgelopen } => StudentStand.Voorbij,
        { Toestand: PlekToestand.NietKlaar } => StudentStand.Straks,
        _ => nu < plek.Begin ? StudentStand.Klaar : StudentStand.Bezig,
    };
}
