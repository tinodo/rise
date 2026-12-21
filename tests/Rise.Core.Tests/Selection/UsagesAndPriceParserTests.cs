using Microsoft.VisualStudio.TestTools.UnitTesting;
using Rise.Core.Selection;

namespace Rise.Core.Tests.Selection;

[TestClass]
public sealed class UsagesAndPriceParserTests
{
    private const string Subscription = SelectionTestData.SubscriptionA;

    [TestMethod]
    public void UsagesParse_NumbersAndText_ReadLimitAndCurrentValue()
    {
        const string json = """
            {
              "value": [
                {"name": {"value": "cores", "localizedValue": "Total Regional vCPUs"},
                 "limit": 100, "currentValue": 12},
                {"name": {"value": "standardDSv5Family"},
                 "limit": "60", "currentValue": "8"},
                {"name": {"value": "standardDASv5Family"},
                 "limit": 0, "currentValue": 0},
                {"name": {"value": "broken"}, "limit": "many", "currentValue": 1}
              ]
            }
            """;

        var snapshot = UsagesParser.Parse(
            Subscription,
            "swedencentral",
            json,
            SelectionTestData.Retrieved);

        Assert.AreEqual(88, snapshot.FreeRegionalVCpus);
        Assert.AreEqual(52, snapshot.FreeFamilyVCpus("standardDSv5Family"));
        Assert.AreEqual(0, snapshot.FreeFamilyVCpus("standardDASv5Family"));
        Assert.IsFalse(snapshot.Rows.ContainsKey("broken"));
    }

    [TestMethod]
    public void FreeVCpus_TakesTheSmallerOfRegionalAndFamily()
    {
        var snapshot = SelectionTestData.Quota(
            "swedencentral",
            regionalLimit: 100,
            regionalCurrent: 90,
            families: [("standardDSv5Family", 500, 0)]);

        Assert.AreEqual(10, snapshot.FreeVCpus("standardDSv5Family"));
    }

    [TestMethod]
    public void FreeVCpus_MissingRow_IsNoQuota()
    {
        var snapshot = SelectionTestData.Quota(
            "swedencentral",
            families: [("standardDSv5Family", 100, 0)]);

        Assert.AreEqual(0, snapshot.FreeVCpus("standardESv5Family"));
        Assert.AreEqual(0, snapshot.FreeFamilyVCpus(string.Empty));
        var empty = new QuotaSnapshot(
            Subscription,
            "swedencentral",
            new Dictionary<string, UsageRow>(),
            SelectionTestData.Retrieved);
        Assert.AreEqual(0, empty.FreeVCpus("standardDSv5Family"));
    }

    [TestMethod]
    public void PriceParse_UsesTypeAndLeavesOutSpotLowPriorityAndCloudServices()
    {
        var page = Page(
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.2m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5 Spot", 0.02m, meter: "D4s v5 Spot"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5 Low Priority", 0.04m, meter: "D4s v5 Low Priority"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series - Cloud Services", "D4s v5", 0.3m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.9m, type: "DevTestConsumption"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.9m, unit: "1 Month"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.9m, region: "westeurope"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.9m, service: "Storage"));

        var book = RetailPriceParser.Parse(
            "swedencentral",
            [page],
            SelectionTestData.Retrieved);

        var price = book.Find("standard_d4s_v5");
        Assert.IsNotNull(price);
        Assert.AreEqual(0.2m, price.ExpectedPerHour);
        Assert.IsNull(price.ConservativePerHour);
        Assert.AreEqual("USD", price.Currency);
        Assert.AreEqual(0, book.DuplicateRows);
    }

    [TestMethod]
    public void PriceParse_WindowsMeterIsConservative_AndDuplicatesAreCounted()
    {
        var first = Page(
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.2m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.4m));
        var second = Page(
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.18m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.45m));

        var book = RetailPriceParser.Parse(
            "Sweden Central",
            [first, second],
            SelectionTestData.Retrieved);

        var price = book.Find("Standard_D4s_v5");
        Assert.IsNotNull(price);
        Assert.AreEqual(0.18m, price.ExpectedPerHour);
        Assert.AreEqual(0.45m, price.ConservativePerHour);
        Assert.AreEqual(2, book.DuplicateRows);
        Assert.IsNull(book.Find("Standard_E4s_v5"));
    }

    [TestMethod]
    public void PriceParse_WindowsRowInAnotherCurrency_IsLeftOut()
    {
        var page = Page(
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.2m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.4m, currency: "EUR"));

        var book = RetailPriceParser.Parse(
            "swedencentral",
            [page],
            SelectionTestData.Retrieved);

        var price = book.Find("Standard_D4s_v5");
        Assert.IsNotNull(price);
        Assert.AreEqual("USD", price.Currency);
        Assert.IsNull(price.ConservativePerHour);
    }

    [TestMethod]
    public void PriceParse_WindowsRowInAnotherCurrency_DoesNotHideTheOneInTheBookCurrency()
    {
        var page = Page(
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.2m),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.5m, currency: "EUR"),
            Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.4m));

        var book = RetailPriceParser.Parse(
            "swedencentral",
            [page],
            SelectionTestData.Retrieved);

        var price = book.Find("Standard_D4s_v5");
        Assert.IsNotNull(price);
        Assert.AreEqual("USD", price.Currency);
        Assert.AreEqual(0.4m, price.ConservativePerHour);
        Assert.AreEqual(0, book.DuplicateRows);
    }

    [TestMethod]
    public void PriceParse_BillingCurrencyOfThePage_DecidesTheCurrencyOfTheBook()
    {
        var page = "{\"BillingCurrency\":\"USD\",\"Items\":["
            + Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series", "D4s v5", 0.2m)
            + ","
            + Row("Standard_D4s_v5", "Virtual Machines Dsv5 Series Windows", "D4s v5", 0.4m)
            + ","
            + Row("Standard_E4s_v5", "Virtual Machines Esv5 Series", "E4s v5", 0.3m, currency: "EUR")
            + ","
            + Row("Standard_F4s_v2", "Virtual Machines FSv2 Series", "F4s v2", 0.25m, currency: "EUR")
            + "]}";

        var book = RetailPriceParser.Parse(
            "swedencentral",
            [page],
            SelectionTestData.Retrieved);

        var price = book.Find("Standard_D4s_v5");
        Assert.IsNotNull(price);
        Assert.AreEqual("USD", price.Currency);
        Assert.AreEqual(0.4m, price.ConservativePerHour);
        Assert.IsNull(book.Find("Standard_E4s_v5"));
        Assert.IsNull(book.Find("Standard_F4s_v2"));

        var other = "{\"BillingCurrency\":\"EUR\",\"Items\":[]}";
        Assert.ThrowsExactly<ArgumentException>(() => RetailPriceParser.Parse(
            "swedencentral",
            [page, other],
            SelectionTestData.Retrieved));
    }

    private static string Page(params string[] rows)
    {
        return "{\"BillingCurrency\":\"USD\",\"Items\":["
            + string.Join(",", rows)
            + "],\"NextPageLink\":null,\"Count\":" + rows.Length + "}";
    }

    private static string Row(
        string size,
        string product,
        string sku,
        decimal price,
        string? meter = null,
        string type = "Consumption",
        string unit = "1 Hour",
        string region = "swedencentral",
        string service = "Virtual Machines",
        string currency = "USD")
    {
        return "{\"currencyCode\":\"" + currency + "\",\"retailPrice\":"
            + price.ToString(System.Globalization.CultureInfo.InvariantCulture)
            + ",\"armRegionName\":\"" + region + "\""
            + ",\"productName\":\"" + product + "\""
            + ",\"skuName\":\"" + sku + "\""
            + ",\"meterName\":\"" + (meter ?? sku) + "\""
            + ",\"serviceName\":\"" + service + "\""
            + ",\"unitOfMeasure\":\"" + unit + "\""
            + ",\"type\":\"" + type + "\""
            + ",\"armSkuName\":\"" + size + "\"}";
    }
}
