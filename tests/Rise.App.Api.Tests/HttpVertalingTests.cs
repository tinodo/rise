using System.Text;
using System.Text.Json;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Demo;

namespace Rise.App.Api.Tests;

[TestClass]
public sealed class HttpVertalingTests
{
    private static readonly DateTimeOffset Start = new(2026, 10, 1, 8, 0, 0, TimeSpan.Zero);

    [TestMethod]
    [DataRow("203.0.113.7", "203.0.113.7")]
    [DataRow("203.0.113.7:50123", "203.0.113.7")]
    [DataRow("203.0.113.7:50123, 198.51.100.1", "203.0.113.7")]
    [DataRow("[2001:db8::1]:443", "2001:db8::1")]
    [DataRow("2001:db8::1", "2001:db8::1")]
    [DataRow("", null)]
    [DataRow(null, null)]
    public void Het_adres_van_de_beller_is_de_eerste_waarde_zonder_poort(string? kop, string? verwacht) =>
        Assert.AreEqual(verwacht, HttpVertaling.DoorgestuurdAdres(kop));

    [TestMethod]
    public async Task Een_get_wordt_een_verzoek_met_pad_query_en_een_sleutel_zonder_adres()
    {
        var koppen = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["If-None-Match"] = "\"abc\"",
            ["X-Forwarded-For"] = "203.0.113.7:50123",
        };

        var verzoek = await HttpVertaling.VerzoekAsync(
            "GET",
            new Uri("https://demo.example/api/agenda?profiel=zonder-gpu&van=09%3A00"),
            naam => koppen.GetValueOrDefault(naam),
            Stream.Null,
            null,
            CancellationToken.None);

        Assert.AreEqual("GET", verzoek.Methode);
        Assert.AreEqual("/api/agenda", verzoek.Pad);
        Assert.AreEqual("zonder-gpu", verzoek.Waarde("profiel"));
        Assert.AreEqual("09:00", verzoek.Waarde("van"));
        Assert.AreEqual("\"abc\"", verzoek.IfNoneMatch);
        Assert.AreEqual(HttpVertaling.ClientSleutel("203.0.113.7"), verzoek.ClientSleutel);
        Assert.IsFalse(verzoek.ClientSleutel.Contains("203", StringComparison.Ordinal));
        Assert.IsNull(verzoek.Inhoud);
        Assert.IsNull(verzoek.RiseKop);
    }

    [TestMethod]
    public async Task Een_post_neemt_inhoud_en_koppen_mee_en_leest_niet_meer_dan_een_teken_te_veel()
    {
        var koppen = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
        {
            ["Content-Type"] = "application/json",
            ["X-Rise"] = "1",
        };
        using var inhoud = new MemoryStream(Encoding.UTF8.GetBytes(new string('a', RiseApi.MaxInhoud + 100)));

        var verzoek = await HttpVertaling.VerzoekAsync(
            "post", new Uri("https://demo.example/api/rooster"), naam => koppen.GetValueOrDefault(naam), inhoud, null, CancellationToken.None);

        Assert.AreEqual("POST", verzoek.Methode);
        Assert.AreEqual("application/json", verzoek.InhoudType);
        Assert.AreEqual("1", verzoek.RiseKop);
        Assert.AreEqual(RiseApi.MaxInhoud + 1, verzoek.Inhoud!.Length);
        Assert.IsTrue(inhoud.CanRead, "De stroom van de host blijft open.");
    }

    [TestMethod]
    public async Task Het_antwoord_draagt_de_beveiligingskoppen_en_json_en_bij_ongewijzigde_inhoud_geen_inhoud()
    {
        var api = Voorbeeldomgeving.Api(new TestTijd(Start), new ApiOpties { Voorbeeldgegevens = true });
        var gebruiker = Voorbeeldomgeving.Gebruiker("Platformbeheerder");
        var adres = new Uri("https://demo.example/api/agenda");

        var eerste = HttpVertaling.Antwoord(await api.VerwerkAsync(await Verzoek(adres, gebruiker, null), CancellationToken.None));
        var tweede = HttpVertaling.Antwoord(
            await api.VerwerkAsync(await Verzoek(adres, gebruiker, eerste.Koppen["ETag"]), CancellationToken.None));

        Assert.AreEqual(200, eerste.Status);
        foreach (var (naam, waarde) in BeveiligingsKoppen.Standaard)
        {
            Assert.AreEqual(waarde, eerste.Koppen[naam], naam);
            Assert.AreEqual(waarde, tweede.Koppen[naam], naam);
        }

        Assert.AreEqual("no-cache", eerste.Koppen["Cache-Control"]);
        Assert.AreEqual("application/json; charset=utf-8", eerste.Koppen["Content-Type"]);
        Assert.IsTrue(JsonSerializer.Deserialize<AgendaAntwoordDto>(eerste.Inhoud!, RiseJson.Opties)!.Bekend);
        Assert.AreEqual(304, tweede.Status);
        Assert.IsNull(tweede.Inhoud);
        Assert.IsFalse(tweede.Koppen.ContainsKey("Content-Type"));
    }

    [TestMethod]
    [DataRow(null, 4)]
    [DataRow("-", 0)]
    [DataRow("Examinator, SecurityPrivacy", 2)]
    public void De_rollen_van_de_voorbeeldgebruiker_zijn_instelbaar(string? instelling, int aantal) =>
        Assert.AreEqual(aantal, Voorbeeldomgeving.Gebruiker(instelling).Rollen.Count);

    [TestMethod]
    public void Een_onbekende_rol_in_de_instelling_is_een_fout()
    {
        var fout = Assert.ThrowsExactly<ArgumentException>(() => Voorbeeldomgeving.Gebruiker("Beheerder"));

        StringAssert.Contains(fout.Message, "Beheerder");
    }

    private static ValueTask<ApiVerzoek> Verzoek(Uri adres, Gebruiker gebruiker, string? ifNoneMatch) =>
        HttpVertaling.VerzoekAsync(
            "GET",
            adres,
            naam => string.Equals(naam, "If-None-Match", StringComparison.OrdinalIgnoreCase) ? ifNoneMatch : null,
            Stream.Null,
            gebruiker,
            CancellationToken.None);
}
