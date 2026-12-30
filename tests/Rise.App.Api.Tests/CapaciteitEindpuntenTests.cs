using Rise.App.Api;
using Rise.App.Contracts;
using static Rise.App.Api.Tests.RoosterEindpuntenTests;

namespace Rise.App.Api.Tests;

/// <summary>De capaciteits-eindpunten op de voorbeeldwereld: rechten, aanwijzen, netwerkverzoek en quotum.</summary>
[TestClass]
public sealed class CapaciteitEindpuntenTests
{
    private const string Zweden = "n-zweden";
    private const string Aanwijzen = "/api/capaciteit/netwerk/aanwijzen";
    private const string Verzoeken = "/api/capaciteit/netwerkverzoek";

    [TestMethod]
    public async Task Het_netwerkteam_leest_mee_en_alleen_de_platformbeheerder_wijst_aan()
    {
        var api = Maak();
        var opdracht = new NetwerkOpdrachtDto(Zweden);

        var lezen = await api.VerwerkAsync(Lees("/api/capaciteit/netwerken", Rollen.Netwerkteam), CancellationToken.None);
        var geenToegang = await api.VerwerkAsync(Lees("/api/capaciteit/quotum", Rollen.Examenleider), CancellationToken.None);
        var netwerkteam = await api.VerwerkAsync(Stuur(Aanwijzen, opdracht, Rollen.Netwerkteam), CancellationToken.None);
        var coordinator = await api.VerwerkAsync(Stuur(Verzoeken, opdracht, Rollen.Toetscoordinator), CancellationToken.None);
        var daarna = await Netwerk(api, Zweden);

        Assert.AreEqual(200, lezen.Status);
        Assert.AreEqual(403, geenToegang.Status);
        Assert.AreEqual(403, netwerkteam.Status);
        Assert.AreEqual(403, coordinator.Status);
        Assert.AreEqual(NetwerkStatus.NogNietAangewezen, daarna.Status);
        Assert.IsNull(daarna.VerzoekId);
    }

    [TestMethod]
    public async Task Een_aangewezen_netwerk_is_pas_bewezen_na_de_volgende_wekelijkse_proef()
    {
        var api = Maak();

        await Ok<UitkomstDto>(api, Stuur(Aanwijzen, new NetwerkOpdrachtDto(Zweden)));
        var meteen = await Netwerk(api, Zweden);
        var volgendeWeek = await Netwerk(api, Zweden, "2027-01-05T08:00:00+01:00");

        Assert.AreEqual(NetwerkStatus.Aangewezen, meteen.Status);
        Assert.IsNull(meteen.Proef);
        Assert.IsTrue(meteen.Voorwaardelijk);
        Assert.IsNotNull(volgendeWeek.Proef);
    }

    [TestMethod]
    [DataRow("n-duitsland", 409, BerichtSoort.RegelNetwerkTeKlein)]
    [DataRow("n-west", 409, BerichtSoort.RegelAlAangewezen)]
    [DataRow("n-bestaat-niet", 404, null)]
    public async Task Een_te_klein_al_aangewezen_of_onbekend_netwerk_wordt_niet_aangewezen(string netwerk, int status, BerichtSoort? regel)
    {
        var api = Maak();

        var antwoord = await api.VerwerkAsync(Stuur(Aanwijzen, new NetwerkOpdrachtDto(netwerk)), CancellationToken.None);

        Assert.AreEqual(status, antwoord.Status);
        Assert.AreEqual(regel, (antwoord.Body as MeldingDto)?.Bericht?.Soort);
    }

    [TestMethod]
    public async Task Een_netwerkverzoek_wordt_een_keer_gemaakt_en_heeft_nog_niets_gemeten()
    {
        var api = Maak();

        var gemaakt = await Ok<UitkomstDto>(api, Stuur(Verzoeken, new NetwerkOpdrachtDto(Zweden)));
        var nogEens = await api.VerwerkAsync(Stuur(Verzoeken, new NetwerkOpdrachtDto(Zweden)), CancellationToken.None);
        var verzoek = await Ok<NetwerkverzoekDto>(api, Lees($"{Verzoeken}/{gemaakt.Id}"));
        var onbekend = await api.VerwerkAsync(Lees($"{Verzoeken}/NV-2026-999"), CancellationToken.None);

        Assert.AreEqual(409, nogEens.Status);
        Assert.AreEqual(Zweden, verzoek.NetwerkId);
        Assert.IsTrue(verzoek.Open);
        Assert.IsTrue(verzoek.Punten.All(p => p.Meting == MetingStand.NietGemeten));
        Assert.IsLessThan(verzoek.ExamenDag, verzoek.Uiterlijk);
        Assert.AreEqual(404, onbekend.Status);
    }

    [TestMethod]
    public async Task Om_een_netwerk_vragen_vanuit_het_rooster_maakt_het_netwerkverzoek()
    {
        var api = Maak();

        await Ok<UitkomstDto>(api, Stuur("/api/rooster/actie", new RoosterActieDto(ActieSoort.VerzoekNetwerk, "e-wiskunde-b"), Rollen.Toetscoordinator));
        var netwerk = await Netwerk(api, Zweden);
        var verzoek = await Ok<NetwerkverzoekDto>(api, Lees($"{Verzoeken}/{netwerk.VerzoekId}"));

        Assert.AreEqual(Zweden, verzoek.NetwerkId);
    }

    [TestMethod]
    public async Task Het_quotum_laat_per_regio_zien_waar_het_krap_of_te_weinig_is()
    {
        var api = Maak();

        var quotum = await Ok<QuotumDto>(api, Lees("/api/capaciteit/quotum"));
        var regels = quotum.Regels
            .Select(r => (r.Regio, r.Gpu, r.Vrij, r.Status, r.Voorwaardelijk))
            .ToList();

        CollectionAssert.AreEqual(
            new[]
            {
                ("westeurope", false, 0, QuotumStatus.Bindend, false),
                ("northeurope", false, 40, QuotumStatus.Genoeg, false),
                ("swedencentral", false, -120, QuotumStatus.TeWeinig, true),
                ("westeurope", true, 16, QuotumStatus.Buffer, false),
            },
            regels);
        Assert.AreEqual(120, quotum.Aanvraag?.ExtraVcpu);
        Assert.AreEqual(Uitsluiting.BuitenBeleid, quotum.Toegestaan.Single(t => t.Regio == "eastus").Uitsluiting);
    }

    private static async Task<NetwerkRegelDto> Netwerk(RiseApi api, string id, string? moment = null)
    {
        var verzoek = moment is null
            ? Lees("/api/capaciteit/netwerken")
            : Lees("/api/capaciteit/netwerken", query: ("op", moment));
        var netwerken = await Ok<NetwerkenDto>(api, verzoek);
        return netwerken.Netwerken.Single(n => n.Id == id);
    }
}
