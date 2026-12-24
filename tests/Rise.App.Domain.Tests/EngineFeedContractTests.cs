using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Schema;
using System.Text.Json.Serialization;
using Rise.App.Contracts;

namespace Rise.App.Domain.Tests;

/// <summary>
/// Het contract tussen de engine en de app is de feed van schemaversie 1. Het schema in de repository wordt uit de
/// code gemaakt en door een test vergeleken: een wijziging van het contract is dan altijd zichtbaar in de diff.
/// Bij een bewuste wijziging: voer de test uit met RISE_SCHEMA_SCHRIJVEN=1 en lees de diff.
/// </summary>
[TestClass]
public sealed class EngineFeedContractTests
{
    private static string Wortel()
    {
        var map = new DirectoryInfo(AppContext.BaseDirectory);
        while (map is not null && !File.Exists(Path.Combine(map.FullName, "Rise.App.sln")))
        {
            map = map.Parent;
        }

        return map?.FullName ?? throw new InvalidOperationException("Rise.App.sln is niet gevonden boven " + AppContext.BaseDirectory);
    }

    private const string KlokPatroon = "^([01]\\d|2[0-3]):[0-5]\\d(:[0-5]\\d)?$";

    private static string SchemaPad() =>
        Path.Combine(Wortel(), "src", "Rise.App.Contracts", "schemas", "engine-feed-v1.schema.json");

    private static string GenereerSchema()
    {
        // Het contract eist echte getallen; de lezer in de app accepteert ruimer, het schema is de afspraak.
        var strikt = new JsonSerializerOptions(RiseJson.Opties) { NumberHandling = JsonNumberHandling.Strict };
        var schema = JsonSchemaExporter.GetJsonSchemaAsNode(
            strikt,
            typeof(EngineFeed),
            new JsonSchemaExporterOptions
            {
                TreatNullObliviousAsNonNullable = true,

                // De klokmoment-velden zijn "09:00" of "09:00:30". JSON Schema's format "time" eist een zone en dus niet dit.
                TransformSchemaNode = (context, node) => context.TypeInfo.Type == typeof(TimeOnly)
                    ? new JsonObject { ["type"] = "string", ["pattern"] = KlokPatroon }
                    : node,
            });
        var object_ = (JsonObject)schema;
        var metSleutels = new JsonObject
        {
            ["$schema"] = "https://json-schema.org/draft/2020-12/schema",
            ["title"] = "RISE engine-feed, schemaversie 1",
        };
        foreach (var (naam, waarde) in object_.ToList())
        {
            object_.Remove(naam);
            metSleutels[naam] = waarde;
        }

        return metSleutels.ToJsonString(new JsonSerializerOptions { WriteIndented = true }) + "\n";
    }

    private static string Normaliseer(string tekst) => tekst.Replace("\r\n", "\n", StringComparison.Ordinal).TrimEnd() + "\n";

    [TestMethod]
    public void Het_schema_in_de_repository_is_het_schema_van_de_code()
    {
        var gegenereerd = GenereerSchema();
        var pad = SchemaPad();
        if (Environment.GetEnvironmentVariable("RISE_SCHEMA_SCHRIJVEN") == "1")
        {
            Directory.CreateDirectory(Path.GetDirectoryName(pad)!);
            File.WriteAllText(pad, gegenereerd);
        }

        Assert.IsTrue(File.Exists(pad), "Het schema ontbreekt. Voer de test uit met RISE_SCHEMA_SCHRIJVEN=1.");
        Assert.AreEqual(Normaliseer(gegenereerd), Normaliseer(File.ReadAllText(pad)), "Het contract is gewijzigd zonder dat het schema is bijgewerkt (RISE_SCHEMA_SCHRIJVEN=1).");
    }

    [TestMethod]
    public void Het_schema_noemt_de_velden_waar_de_app_op_leunt()
    {
        var schema = JsonNode.Parse(GenereerSchema())!;

        var eigenschappen = schema["properties"]!.AsObject().Select(p => p.Key).ToArray();
        CollectionAssert.AreEquivalent(new[] { "schemaVersion", "generatedAt", "profiles", "exams", "networks", "gpuPools" }, eigenschappen);
        Assert.AreEqual("date-time", (string?)schema["properties"]!["generatedAt"]!["format"]);
    }

    [TestMethod]
    public void De_voorbeeldfeed_heeft_alleen_velden_die_het_contract_kent()
    {
        var strikt = new JsonSerializerOptions(RiseJson.Opties) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow };
        using var stroom = File.OpenRead(Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-feed-v1.json"));

        var feed = JsonSerializer.Deserialize<EngineFeed>(stroom, strikt);

        Assert.IsNotNull(feed);
        Assert.AreEqual(1, feed.SchemaVersion);
        Assert.IsTrue(feed.Exams.Count > 0);
    }

    [TestMethod]
    public void De_klokmomenten_in_de_voorbeeldfeed_volgen_het_patroon_van_het_schema()
    {
        var schema = JsonNode.Parse(GenereerSchema())!;
        var patroon = (string)schema["properties"]!["exams"]!["items"]!["properties"]!["start"]!["pattern"]!;
        using var document = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "Fixtures", "engine-feed-v1.json")));

        var klokken = document.RootElement.GetProperty("exams").EnumerateArray()
            .SelectMany(e => new[] { e.GetProperty("start").GetString()!, e.GetProperty("einde").GetString()! })
            .ToList();

        Assert.AreEqual(KlokPatroon, patroon);
        Assert.IsTrue(klokken.Count > 0);
        Assert.IsTrue(klokken.All(k => System.Text.RegularExpressions.Regex.IsMatch(k, patroon)), string.Join(", ", klokken));
    }

    [TestMethod]
    public void Een_klokmoment_zonder_zone_hoort_bij_het_contract_en_een_met_zone_niet()
    {
        Assert.IsTrue(System.Text.RegularExpressions.Regex.IsMatch("09:00", KlokPatroon));
        Assert.IsTrue(System.Text.RegularExpressions.Regex.IsMatch("23:59:59", KlokPatroon));
        Assert.IsFalse(System.Text.RegularExpressions.Regex.IsMatch("24:00", KlokPatroon));
        Assert.IsFalse(System.Text.RegularExpressions.Regex.IsMatch("09:00:00Z", KlokPatroon));
        Assert.IsFalse(System.Text.RegularExpressions.Regex.IsMatch("9:00", KlokPatroon));
    }

    [TestMethod]
    public void Een_onbekend_veld_in_de_feed_valt_op()
    {
        var strikt = new JsonSerializerOptions(RiseJson.Opties) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow };
        const string json = """{"schemaVersion":1,"generatedAt":"2026-12-31T11:02:10+01:00","profiles":[],"exams":[],"networks":[],"gpuPools":[],"extra":1}""";

        Assert.ThrowsExactly<JsonException>(() => JsonSerializer.Deserialize<EngineFeed>(json, strikt));
    }
}
