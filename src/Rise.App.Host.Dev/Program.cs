using Microsoft.Extensions.Options;
using Rise.App.Api;
using Rise.App.Demo;
using Rise.App.Host.Dev;

var builder = WebApplication.CreateBuilder(args);

// De instellingen worden pas bij het eerste verzoek gelezen, zodat ook later toegevoegde instellingen meetellen.
builder.Services.AddSingleton(TimeProvider.System);
builder.Services.Configure<ReplayOpties>(builder.Configuration.GetSection("Replay"));
builder.Services.AddSingleton(diensten => diensten.GetRequiredService<IConfiguration>().GetSection("Dev").Get<DevOpties>() ?? new DevOpties());
builder.Services.AddSingleton(diensten =>
{
    // De ontwikkelserver toont altijd voorbeeldgegevens en mag door de tijd reizen; de instellingen kunnen dat uitzetten.
    var configuratie = diensten.GetRequiredService<IConfiguration>();
    var opties = configuratie.GetSection("Api").Get<ApiOpties>() ?? new ApiOpties();
    return opties with { Voorbeeldgegevens = true, TijdreizenToegestaan = configuratie.GetValue("Api:TijdreizenToegestaan", true) };
});
builder.Services.AddSingleton(diensten =>
{
    var tijd = diensten.GetRequiredService<TimeProvider>();
    var opties = diensten.GetRequiredService<ApiOpties>();
    if (string.Equals(diensten.GetRequiredService<DevOpties>().Feed, DevOpties.Replay, StringComparison.OrdinalIgnoreCase))
    {
        return new RiseApi(new ReplayFeedBron(diensten.GetRequiredService<IOptions<ReplayOpties>>(), tijd), tijd, opties);
    }

    var wereld = new DemoWereld();
    var klok = new DemoKlok(tijd);
    return new RiseApi(
        new DemoFeedBron(wereld, klok, tijd),
        tijd,
        opties,
        klok,
        new DemoRooster(wereld),
        new DemoSchil(wereld),
        new DemoCapaciteit(wereld),
        new DemoRegie(wereld),
        new DemoAtelier(wereld),
        new DemoMijnExamen(wereld),
        new DemoInzicht(wereld),
        new DemoBeheer(wereld));
});

var app = builder.Build();

app.Use(async (context, volgende) =>
{
    foreach (var (naam, waarde) in BeveiligingsKoppen.Standaard)
    {
        context.Response.Headers[naam] = waarde;
    }

    await volgende();
});

app.UseBlazorFrameworkFiles();
app.UseStaticFiles();

app.MapMethods("/api/{**pad}", ["GET", "POST"], async (HttpContext context, RiseApi api, DevOpties opties) =>
    Vertaler.Schrijf(context, await api.VerwerkAsync(await Vertaler.VerzoekAsync(context, opties), context.RequestAborted)));

app.MapFallbackToFile("index.html");

app.Run();

public partial class Program;
