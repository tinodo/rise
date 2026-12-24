using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Host.Dev;

var builder = WebApplication.CreateBuilder(args);

builder.Services.AddSingleton(TimeProvider.System);
builder.Services.Configure<ReplayOpties>(builder.Configuration.GetSection("Replay"));
builder.Services.AddSingleton(_ => builder.Configuration.GetSection("Dev").Get<DevOpties>() ?? new DevOpties());
builder.Services.AddSingleton(_ => builder.Configuration.GetSection("Api").Get<ApiOpties>() ?? new ApiOpties());
builder.Services.AddSingleton<IEngineFeedBron, ReplayFeedBron>();
builder.Services.AddSingleton<RiseApi>();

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

app.MapGet("/api/agenda", async (HttpContext context, RiseApi api, DevOpties dev) =>
    Vertaler.Schrijf(context, await api.AgendaAsync(Vertaler.Verzoek(context, dev), context.RequestAborted)));

app.MapGet("/api/verwachtingen", async (HttpContext context, RiseApi api, DevOpties dev) =>
    Vertaler.Schrijf(context, await api.VerwachtingenAsync(Vertaler.Verzoek(context, dev), context.RequestAborted)));

app.MapGet("/api/health", async (HttpContext context, RiseApi api, DevOpties dev) =>
    Vertaler.Schrijf(context, await api.GezondheidAsync(Vertaler.Verzoek(context, dev), context.RequestAborted)));

app.MapFallback("/api/{**rest}", () => Results.Json(new MeldingDto(MeldingCode.OnbekendEindpunt), RiseJson.Opties, statusCode: 404));
app.MapFallbackToFile("index.html");

app.Run();

public partial class Program;
