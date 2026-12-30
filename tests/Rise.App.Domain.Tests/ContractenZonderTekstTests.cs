using System.Reflection;
using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

/// <summary>
/// De contracten dragen codes en gegevens, nooit tekst om te tonen: de app kiest de woorden in de gekozen taal.
/// Een nieuwe eigenschap van het type tekst moet bewust in deze lijst, met de reden dat het een naam of een
/// sleutel is en geen zin. Zo sluipt er geen Nederlandse of Engelse zin in een antwoord van de API of een feed.
/// </summary>
[TestClass]
public sealed class ContractenZonderTekstTests
{
    private static readonly string[] Toegestaan =
    [
        // Namen en sleutels uit de gegevens van de instelling of van de engine.
        "ExamenVraagDto.Naam",
        "FeedExam.Id",
        "FeedExam.Naam",
        "FeedExam.ProfielId",
        "FeedGpuPool.ProfielId",
        "FeedNetwork.Id",
        "FeedNetwork.Naam",
        "FeedProfile.Id",
        "FeedProfile.Naam",
        "NetwerkBijdrageDto.Naam",
        "ProfielRegelDto.Naam",
        "VerwachtingDto.ExamenId",
        "VerwachtingDto.Naam",
        "VoorwaardelijkNetwerkDto.Naam",
        "BeperkingDto.Netwerk",

        // Het netwerk of de licentie waar een voorwaarde over gaat.
        "FeedVoorwaarde.Onderwerp",
        "VoorwaardeDto.Onderwerp",

        // Sleutels, paden en codes: de app zoekt er zelf de woorden bij of gebruikt ze als adres.
        "ActieDto.Doel",
        "ActieRegelDto.ExamenId",
        "EffectDto.ExamenId",
        "ExamenKaartDto.Id",
        "ExamenKaartDto.ProfielId",
        "ExamenKeuzeDto.Id",
        "IkDto.Code",
        "IkDto.Rollen",
        "ImportRegelDto.ProfielId",
        "MeldingDto.Veld",
        "NieuwExamenDto.ProfielId",
        "NieuweVoorzieningDto.ExamenId",
        "NotificatieDto.Id",
        "NotificatieDto.Pad",
        "ProfielKeuzeDto.Id",
        "RoosterActieDto.ExamenId",
        "UitkomstDto.Id",
        "VoorzieningRegelDto.ExamenId",
        "VoorzieningRegelDto.Id",
        "WatAlsDto.ExamenId",
        "ZoekTrefferDto.Pad",

        // Namen uit de gegevens van de instelling: mensen, examens, groepen, netwerken, profielen, apps en hulpmiddelen.
        "ActieRegelDto.Eigenaar",
        "Argument.Naam",
        "ClaimDto.Netwerk",
        "EffectDto.Naam",
        "ExamenDetailDto.AangevraagdDoor",
        "ExamenKaartDto.Apps",
        "ExamenKaartDto.Eigenaar",
        "ExamenKaartDto.Naam",
        "ExamenKaartDto.ProfielNaam",
        "ExamenKeuzeDto.Groepen",
        "ExamenKeuzeDto.Naam",
        "GoedkeuringDto.Persoon",
        "LogRegelDto.Door",
        "NetwerkKeuzeDto.Naam",
        "NetwerkOpdrachtDto.NetwerkId",
        "NetwerkRegelDto.Id",
        "NetwerkRegelDto.Naam",
        "NetwerkRegelDto.Regio",
        "NetwerkRegelDto.Subnet",
        "NetwerkRegelDto.VerzoekId",
        "NetwerkverzoekDto.Eigenaar",
        "NetwerkverzoekDto.Id",
        "NetwerkverzoekDto.NetwerkId",
        "NetwerkverzoekDto.NetwerkNaam",
        "NetwerkverzoekDto.Regio",
        "NetwerkverzoekDto.SubnetGrootte",
        "QuotumAanvraagDto.ExamenNaam",
        "QuotumAanvraagDto.Familie",
        "QuotumAanvraagDto.Netwerk",
        "QuotumAanvraagDto.Regio",
        "QuotumRegelDto.Familie",
        "QuotumRegelDto.Regio",
        "ToegestaanRegelDto.Familie",
        "ToegestaanRegelDto.Regio",
        "NieuweVoorzieningDto.Groep",
        "NieuweVoorzieningDto.Hulpmiddel",
        "ProfielKeuzeDto.Apps",
        "ProfielKeuzeDto.Naam",
        "ProfielStapelDto.Apps",
        "ProfielStapelDto.ImageVersie",
        "ProfielStapelDto.Naam",
        "VoorzieningRegelDto.ExamenNaam",
        "VoorzieningRegelDto.Groep",
        "VoorzieningRegelDto.Hulpmiddel",
        "WatAlsDto.Naam",
        "ZoekTrefferDto.Naam",
        "ZwaksteSchakelDto.Netwerk",

        // Wat de gebruiker zelf heeft getypt of geplakt, letterlijk.
        "ImportOpdrachtDto.Tekst",
        "ImportRegelDto.Naam",
        "ImportRegelDto.Profiel",
        "NieuwExamenDto.Naam",
        "NieuwExamenDto.Netwerken",
    ];

    private static IEnumerable<string> TekstEigenschappen() =>
        typeof(AgendaDto).Assembly.GetExportedTypes()
            .SelectMany(t => t.GetProperties(BindingFlags.Public | BindingFlags.Instance), (t, p) => (Type: t, Property: p))
            .Where(x => x.Property.PropertyType == typeof(string) || typeof(IEnumerable<string>).IsAssignableFrom(x.Property.PropertyType))
            .Select(x => $"{x.Type.Name}.{x.Property.Name}")
            .OrderBy(n => n, StringComparer.Ordinal);

    [TestMethod]
    public void Een_contract_heeft_alleen_tekst_die_een_naam_of_sleutel_is()
    {
        var gevonden = TekstEigenschappen().ToArray();

        var nieuw = gevonden.Except(Toegestaan).ToArray();
        Assert.AreEqual(0, nieuw.Length, "Tekst in een contract: " + string.Join(", ", nieuw) + ". Gebruik een code (enum) en laat de app de woorden kiezen, of zet het hier met een reden als het een naam of sleutel is.");
    }

    [TestMethod]
    public void De_lijst_met_toegestane_tekst_bevat_niets_wat_niet_meer_bestaat()
    {
        var gevonden = TekstEigenschappen().ToHashSet(StringComparer.Ordinal);

        var weg = Toegestaan.Where(t => !gevonden.Contains(t)).ToArray();
        Assert.AreEqual(0, weg.Length, "Niet meer aanwezig: " + string.Join(", ", weg));
    }
}
