using Rise.App.Contracts;
using static Rise.App.Api.Tests.RoosterEindpuntenTests;

namespace Rise.App.Api.Tests;

/// <summary>Mijn examen: wat de voorbeeldstudent op welk moment te zien krijgt.</summary>
[TestClass]
public sealed class MijnExamenEindpuntenTests
{
    [TestMethod]
    [DataRow("2026-12-31T10:20:00+01:00", StudentStand.GeenExamen, false)]
    [DataRow("2027-01-14T08:00:00+01:00", StudentStand.Straks, false)]
    [DataRow("2027-01-14T08:52:00+01:00", StudentStand.Klaar, true)]
    [DataRow("2027-01-14T09:05:00+01:00", StudentStand.Bezig, true)]
    [DataRow("2027-01-14T09:21:00+01:00", StudentStand.WordtVervangen, false)]
    [DataRow("2027-01-14T13:00:00+01:00", StudentStand.Voorbij, false)]
    public async Task De_student_ziet_alleen_een_verbindknop_als_het_bureaublad_klaar_is(string moment, StudentStand stand, bool verbinden)
    {
        var verzoek = Lees("/api/mijnexamen", Rollen.Student, query: [("op", moment)]);

        var antwoord = await Ok<MijnExamenDto>(Maak(), verzoek);

        Assert.AreEqual(stand, antwoord.Stand);
        Assert.AreEqual(verbinden, antwoord.VerbindLink is not null);
        Assert.AreEqual(stand == StudentStand.WordtVervangen, antwoord.WerkBevestigd && antwoord.NieuwePlek is not null);
        Assert.AreEqual("Wiskunde B", antwoord.ExamenNaam);
    }

    [TestMethod]
    public async Task Alleen_een_student_of_platformbeheerder_ziet_Mijn_examen()
    {
        var antwoord = await Maak().VerwerkAsync(Lees("/api/mijnexamen", Rollen.Examenleider), CancellationToken.None);

        Assert.AreEqual(403, antwoord.Status);
    }
}
