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

        // Regiekamer: examens, besluiten, hulpvragen en plekken zijn codes; de app kiest er zelf de woorden bij.
        "BesluitKeuzeDto.Id",
        "GezienOpdrachtDto.Id",
        "HulpOpdrachtDto.ExamenId",
        "HulpOpdrachtDto.Plek",
        "HulpvraagDto.ExamenId",
        "HulpvraagDto.Id",
        "HulpvraagDto.Plek",
        "IdentiteitOpdrachtDto.ExamenId",
        "IdentiteitOpdrachtDto.Plek",
        "IncidentKeuzeDto.Id",
        "MapExamenDto.Id",
        "OpenBesluitDto.Id",
        "RegieBesluitDto.ExamenId",
        "RegieBesluitDto.Id",
        "RegieExamenDto.Id",
        "RegieExamenKeuzeDto.Id",
        "RegieIncidentDto.Id",
        "RegieIncidentKortDto.ExamenId",
        "RegieIncidentKortDto.Id",
        "RegiePlekDto.Code",
        "UitzonderingDto.ExamenId",
        "UitzonderingDto.Plek",
        "VerlengOpdrachtDto.ExamenId",
        "VerlengOpdrachtDto.Plek",
        "VervangOpdrachtDto.ExamenId",
        "VervangOpdrachtDto.Plek",
        "VoorstelDto.ExamenId",
        "VoorstelDto.Id",
        "VoorstelDto.Plek",
        "VoorstelToekennenDto.Id",
        "ZaalGroepKeuzeDto.ExamenId",
        "ZaalPlekDto.Code",
        "ZaalberichtOpdrachtDto.Id",
        "ZaalstandDto.ExamenId",
        "ZoekLogregelDto.Plek",
        "ZoekUitslagDto.ExamenId",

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

        // Atelier en Mijn examen: namen van profielen, apps, licenties, versies, personen en de plek van de student,
        // plus vrije toelichtingen die iemand zelf intypt.
        "AkkoordDto.Persoon",
        "AkkoordDto.Opmerking",
        "ProfielAppDto.Naam",
        "LicentieDto.Naam",
        "LicentieDto.Door",
        "OntbreektDto.Licentie",
        "OntbreektDto.ExamenNaam",
        "OntbreektDto.Eigenaar",
        "ProfielDto.Id",
        "ProfielDto.Naam",
        "ProfielDto.ImageVersie",
        "VersieStapDto.Personen",
        "HardwareUitzonderingDto.Persoon",
        "VersieDto.Versie",
        "VersieDto.Profielen",
        "VersieDto.Door",
        "VersieDto.Wijziging",
        "VersieDto.Reden",
        "ProfielVersieDto.Id",
        "ProfielVersieDto.Naam",
        "ProfielVersieDto.Versie",
        "ProfielVersieDto.Kiesbaar",
        "AtelierVersiesDto.InOpbouw",
        "CatalogusAppDto.Naam",
        "CatalogusAppDto.Versie",
        "ProefPuntDto.Onderwerp",
        "ProefPuntDto.Door",
        "ProefProfielDto.Id",
        "ProefProfielDto.Naam",
        "ProefzittingDto.ProfielId",
        "ProefzittingDto.ProfielNaam",
        "ProefzittingDto.ImageVersie",
        "AtelierAanvragenDto.InOpbouw",
        "OpenAkkoordDto.Naam",
        "OpenAkkoordDto.Onderwerp",
        "OpenVoorwaardeDto.ProfielId",
        "OpenVoorwaardeDto.ProfielNaam",
        "NieuweVersieDto.Wijziging",
        "AkkoordOpdrachtDto.Onderwerp",
        "AkkoordOpdrachtDto.Opmerking",
        "IntrekkenDto.Versie",
        "IntrekkenDto.Reden",
        "KiesVersieDto.ProfielId",
        "KiesVersieDto.Versie",
        "NieuweAppDto.Naam",
        "NieuweAppDto.Versie",
        "LicentieAantalDto.Licentie",
        "VraagLicentieDto.ProfielId",
        "ProefStartDto.ProfielId",
        "ProefVinkDto.ProfielId",
        "ProefVinkDto.Onderwerp",
        "MijnExamenDto.ExamenNaam",
        "MijnExamenDto.Plek",
        "MijnExamenDto.Groep",
        "MijnExamenDto.VerbindLink",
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

        // Regiekamer: namen van examens, groepen, netwerken, regio's en de code van wie iets deed.
        "BesluitGroepDto.Groep",
        "BesluitGroepDto.Netwerk",
        "HulpOpdrachtDto.Groep",
        "HulpvraagDto.Examen",
        "HulpvraagDto.Groep",
        "MapExamenDto.Naam",
        "MapGroepDto.Groep",
        "MapGroepDto.Netwerk",
        "MuurExamenDto.Naam",
        "OpenBesluitDto.Eigenaar",
        "OpenBesluitDto.Examen",
        "RegieBesluitDto.Eigenaar",
        "RegieBesluitDto.Examen",
        "RegieBesluitDto.GekozenDoor",
        "RegieBesluitDto.Groep",
        "RegieBesluitDto.Netwerk",
        "RegieExamenDto.Naam",
        "RegieExamenKeuzeDto.Naam",
        "RegieGroepDetailDto.Naam",
        "RegieGroepDetailDto.Netwerk",
        "RegieGroepDto.Naam",
        "RegieGroepDto.Netwerk",
        "RegieIncidentDto.GekozenDoor",
        "RegieIncidentKortDto.Examen",
        "RegieIncidentKortDto.Groep",
        "RegieNetwerkDto.Naam",
        "RegieNetwerkDto.Regio",
        "RegiePlekDto.Groep",
        "RegiePlekDto.Netwerk",
        "UitzonderingDto.Examen",
        "UitzonderingDto.Groep",
        "UitzonderingDto.Netwerk",
        "VoorstelDto.Door",
        "VoorstelDto.Examen",
        "ZaalGroepKeuzeDto.Examen",
        "ZaalGroepKeuzeDto.Groep",
        "ZaalstandDto.Examen",
        "ZaalstandDto.Groep",
        "ZoekLogregelDto.Door",
        "ZoekUitslagDto.Examen",

        // Wat de gebruiker zelf heeft getypt of geplakt, letterlijk.
        "ImportOpdrachtDto.Tekst",
        "ImportRegelDto.Naam",
        "ImportRegelDto.Profiel",
        "NieuwExamenDto.Naam",
        "NieuwExamenDto.Netwerken",
        "ZoekOpdrachtDto.Waarde",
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
