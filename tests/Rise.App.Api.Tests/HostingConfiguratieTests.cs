using System.Text.Json;
using Rise.App.Api;

namespace Rise.App.Api.Tests;

/// <summary>De instellingen van de demo-hosting in deploy/app: dezelfde koppen als de api, en de toegang zoals de naam zegt.</summary>
[TestClass]
public sealed class HostingConfiguratieTests
{
    private static readonly string Map = ZoekMap();

    private static string ZoekMap()
    {
        var map = new DirectoryInfo(AppContext.BaseDirectory);
        while (map is not null && !File.Exists(Path.Combine(map.FullName, "Rise.App.sln")))
        {
            map = map.Parent;
        }

        return Path.Combine(map?.FullName ?? throw new InvalidOperationException("Rise.App.sln is niet gevonden."), "deploy", "app");
    }

    private static JsonElement Lees(string toegang)
    {
        using var document = JsonDocument.Parse(File.ReadAllText(Path.Combine(Map, $"staticwebapp.{toegang}.json")));
        return document.RootElement.Clone();
    }

    [TestMethod]
    [DataRow("entra")]
    [DataRow("openbaar")]
    public void De_statische_bestanden_krijgen_dezelfde_beveiligingskoppen_als_de_api(string toegang)
    {
        var koppen = Lees(toegang).GetProperty("globalHeaders").EnumerateObject()
            .ToDictionary(p => p.Name, p => p.Value.GetString()!, StringComparer.OrdinalIgnoreCase);

        CollectionAssert.AreEquivalent(BeveiligingsKoppen.Standaard.ToArray(), koppen.ToArray());
    }

    [TestMethod]
    public void Entra_vraagt_voor_alles_een_login_en_sluit_GitHub_uit_en_openbaar_vraagt_niets()
    {
        var entra = Lees("entra");
        var openbaar = Lees("openbaar");

        var routes = entra.GetProperty("routes").EnumerateArray().ToDictionary(r => r.GetProperty("route").GetString()!);
        Assert.AreEqual(404, routes["/.auth/login/github"].GetProperty("statusCode").GetInt32());
        Assert.AreEqual("authenticated", routes["/*"].GetProperty("allowedRoles").EnumerateArray().Single().GetString());
        // De eerste passende route telt: de uitlogpagina moet vóór /* staan, anders logt Entra je meteen weer in.
        var volgorde = entra.GetProperty("routes").EnumerateArray().Select(r => r.GetProperty("route").GetString()).ToList();
        Assert.IsTrue(volgorde.IndexOf("/uitgelogd.html") < volgorde.IndexOf("/*"));
        CollectionAssert.Contains(routes["/uitgelogd.html"].GetProperty("allowedRoles").EnumerateArray().Select(r => r.GetString()).ToList(), "anonymous");
        StringAssert.StartsWith(entra.GetProperty("responseOverrides").GetProperty("401").GetProperty("redirect").GetString(), "/.auth/login/aad");
        Assert.IsFalse(openbaar.TryGetProperty("routes", out _));
    }
}
