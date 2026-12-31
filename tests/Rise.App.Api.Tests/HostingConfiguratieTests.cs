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
    [DataRow("alleen-genodigden")]
    [DataRow("openbaar")]
    public void De_statische_bestanden_krijgen_dezelfde_beveiligingskoppen_als_de_api(string toegang)
    {
        var koppen = Lees(toegang).GetProperty("globalHeaders").EnumerateObject()
            .ToDictionary(p => p.Name, p => p.Value.GetString()!, StringComparer.OrdinalIgnoreCase);

        CollectionAssert.AreEquivalent(BeveiligingsKoppen.Standaard.ToArray(), koppen.ToArray());
    }

    [TestMethod]
    public void Alleen_genodigden_beschermt_alles_met_de_rol_en_openbaar_niets()
    {
        var besloten = Lees("alleen-genodigden");
        var openbaar = Lees("openbaar");

        var route = besloten.GetProperty("routes").EnumerateArray().Single();
        Assert.AreEqual("/*", route.GetProperty("route").GetString());
        Assert.AreEqual("rise_demo", route.GetProperty("allowedRoles").EnumerateArray().Single().GetString());
        Assert.AreEqual("/.auth/login/github", besloten.GetProperty("responseOverrides").GetProperty("401").GetProperty("redirect").GetString());
        Assert.IsFalse(openbaar.TryGetProperty("routes", out _));
    }
}
