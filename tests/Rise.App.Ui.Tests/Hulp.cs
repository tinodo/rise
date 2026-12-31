using System.Globalization;
using System.Net;
using System.Text;
using System.Text.Json;
using AngleSharp.Dom;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Api;
using Rise.App.Contracts;
using Rise.App.Demo;
using Rise.App.Design;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

internal sealed class TestTijd(DateTimeOffset begin) : TimeProvider
{
    private DateTimeOffset _nu = begin;
    private readonly List<TestTimer> _timers = [];

    public override DateTimeOffset GetUtcNow() => _nu;

    public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
    {
        var timer = new TestTimer(callback, state, _nu + dueTime, period);
        _timers.Add(timer);
        return timer;
    }

    /// <summary>Laat de tijd verstrijken en voert elke timer uit op het moment dat hij afgaat.</summary>
    public void Verstrijk(TimeSpan duur)
    {
        var doel = _nu + duur;
        while (_timers.Where(t => !t.Weg && t.Volgende <= doel).OrderBy(t => t.Volgende).FirstOrDefault() is { } volgende)
        {
            _nu = volgende.Volgende;
            volgende.Tik();
        }

        _nu = doel;
    }

    private sealed class TestTimer(TimerCallback callback, object? state, DateTimeOffset eerste, TimeSpan periode) : ITimer
    {
        public DateTimeOffset Volgende { get; private set; } = eerste;

        public bool Weg { get; private set; }

        public void Tik()
        {
            Volgende += periode;
            callback(state);
        }

        public bool Change(TimeSpan dueTime, TimeSpan period) => throw new NotSupportedException();

        public void Dispose() => Weg = true;

        public ValueTask DisposeAsync()
        {
            Weg = true;
            return ValueTask.CompletedTask;
        }
    }
}

internal sealed class TestClient : IRiseClient
{
    public Func<AgendaVraag, AgendaResultaat> Antwoord { get; set; } = _ => throw new InvalidOperationException("Geen antwoord ingesteld.");

    public List<AgendaVraag> Vragen { get; } = [];

    public IReadOnlyList<VerwachtingDto>? Verwachtingen { get; set; }

    public Task<AgendaResultaat> AgendaAsync(AgendaVraag vraag, CancellationToken cancellationToken)
    {
        Vragen.Add(vraag);
        return Task.FromResult(Antwoord(vraag));
    }

    public Task<IReadOnlyList<VerwachtingDto>?> VerwachtingenAsync(CancellationToken cancellationToken) =>
        Task.FromResult(Verwachtingen);
}

/// <summary>
/// De schermen praten met de echte API en de voorbeeldwereld, zonder netwerk. Antwoorden en opdrachten gaan als JSON
/// heen en weer, zoals in de browser.
/// </summary>
internal sealed class DemoGegevens : IRiseGegevens
{
    private readonly RiseApi _api;
    private readonly Tijdkeuze _tijdkeuze;
    private readonly HashSet<string> _rollen;

    public DemoGegevens(TimeProvider tijd, Tijdkeuze tijdkeuze, params string[] rollen)
    {
        var wereld = new DemoWereld();
        var klok = new DemoKlok(tijd);
        var opties = new ApiOpties { TijdreizenToegestaan = true, Voorbeeldgegevens = true, VerzoekenPerMinuut = 100_000 };
        _api = new RiseApi(
            new DemoFeedBron(wereld, klok, tijd), tijd, opties, klok,
            new DemoRooster(wereld), new DemoSchil(wereld), new DemoCapaciteit(wereld), new DemoRegie(wereld),
            new DemoAtelier(wereld), new DemoMijnExamen(wereld), new DemoInzicht(wereld), new DemoBeheer(wereld));
        _tijdkeuze = tijdkeuze;
        _rollen = new HashSet<string>(rollen.Length > 0 ? rollen : [Rollen.Platformbeheerder], StringComparer.Ordinal);
    }

    public DateTimeOffset? Nu { get; private set; }

    public event Action? NuGewijzigd;

    public Task<Antwoord<T>> LeesAsync<T>(string pad, CancellationToken cancellationToken)
        where T : class =>
        VerwerkAsync<T>("GET", pad, null, cancellationToken);

    public Task<Antwoord<T>> DoeAsync<T>(string pad, object opdracht, CancellationToken cancellationToken)
        where T : class =>
        VerwerkAsync<T>("POST", pad, JsonSerializer.Serialize(opdracht, opdracht.GetType(), RiseJson.Opties), cancellationToken);

    private async Task<Antwoord<T>> VerwerkAsync<T>(string methode, string pad, string? inhoud, CancellationToken cancellationToken)
        where T : class
    {
        var delen = _tijdkeuze.Toevoegen(pad).Split('?', 2);
        var query = delen.Length < 2
            ? new Dictionary<string, string>(StringComparer.Ordinal)
            : delen[1].Split('&').Select(p => p.Split('=', 2))
                .ToDictionary(p => p[0], p => Uri.UnescapeDataString(p.Length > 1 ? p[1] : string.Empty), StringComparer.Ordinal);
        var verzoek = new ApiVerzoek("/" + delen[0], query, null, new Gebruiker("M-TEST0000", _rollen), "test")
        {
            Methode = methode,
            Inhoud = inhoud,
            InhoudType = inhoud is null ? null : "application/json",
            RiseKop = "1",
        };
        var antwoord = await _api.VerwerkAsync(verzoek, cancellationToken);
        if (antwoord.Koppen?.TryGetValue(RiseApi.NuKop, out var kop) == true)
        {
            Nu = DateTimeOffset.Parse(kop, CultureInfo.InvariantCulture);
            NuGewijzigd?.Invoke();
        }

        var uitkomst = antwoord.Status switch
        {
            200 => LeesUitkomst.Ok,
            401 => LeesUitkomst.NietIngelogd,
            403 => LeesUitkomst.GeenToegang,
            404 => LeesUitkomst.NietGevonden,
            409 => LeesUitkomst.Geweigerd,
            429 => LeesUitkomst.TeVeelVerzoeken,
            503 => LeesUitkomst.GeenGegevens,
            _ => LeesUitkomst.Fout,
        };
        var json = antwoord.Body is null ? null : JsonSerializer.Serialize(antwoord.Body, antwoord.Body.GetType(), RiseJson.Opties);
        return uitkomst == LeesUitkomst.Ok
            ? new(uitkomst, JsonSerializer.Deserialize<T>(json!, RiseJson.Opties), null, Nu)
            : new(uitkomst, null, json is null ? null : JsonSerializer.Deserialize<MeldingDto>(json, RiseJson.Opties), Nu);
    }
}

internal static class Voorbeeld
{
    public static readonly TimeSpan Amsterdam = TimeSpan.FromHours(1);

    public static AgendaDto Agenda(DateTimeOffset bronMoment, ProfielFilter filter = ProfielFilter.ZonderGpu) => new(
        new DateOnly(2027, 1, 14),
        new TimeOnly(9, 0),
        new TimeOnly(12, 0),
        [9, 10, 11],
        filter,
        bronMoment,
        1,
        filter == ProfielFilter.MetGpu ? 66 : 882,
        filter == ProfielFilter.MetGpu ? 66 : 720,
        0,
        filter == ProfielFilter.MetGpu ? 0 : 162,
        filter == ProfielFilter.MetGpu
            ? new VoorwaardelijkDto(0, 0, [])
            : new VoorwaardelijkDto(260, 98, [new("Zweden", 260, true, true, 120)]),
        [new(7, 126, 720, 260, 0), new(8, 540, 720, 260, 0), new(9, 882, 720, 260, 162), new(10, 882, 720, 260, 162), new(11, 882, 720, 260, 162), new(12, 400, 720, 260, 0)],
        filter == ProfielFilter.MetGpu
            ? new BeperkingDto(null, [], 0, 0, [])
            : new BeperkingDto("West", [BeperkingsFactor.Adressen, BeperkingsFactor.Quotum], 380, 720, [new("West", 380), new("Noord", 340)]),
        [new("Statistiek 1", 630), new("Wiskunde B", 252)],
        [new("Wiskunde met MATLAB", 252, false, null), new("Statistiek met SPSS en R", 630, false, null), new("Technisch Tekenen", 66, true, 70)],
        new GpuDto(70, 66, 4, 0));

    public static AgendaResultaat Ok(DateTimeOffset bronMoment, DateTimeOffset? serverTijd = null, ProfielFilter filter = ProfielFilter.ZonderGpu) =>
        new(AgendaUitkomst.Ok, new AgendaAntwoordDto(true, null, Agenda(bronMoment, filter)), serverTijd);

    public static AgendaResultaat Weiger(AgendaUitkomst uitkomst) => new(uitkomst, null, null);
}

internal static class DemoDiensten
{
    /// <summary>Alles wat de schil en de pagina's op gegevens nodig hebben, met de voorbeeldwereld erachter.</summary>
    public static BunitContext VoegDemoToe(this BunitContext ctx, TimeProvider tijd, params string[] rollen)
    {
        var tijdkeuze = new Tijdkeuze();
        var gegevens = new DemoGegevens(tijd, tijdkeuze, rollen);
        ctx.Services.AddSingleton(tijd);
        ctx.Services.AddSingleton(tijdkeuze);
        ctx.Services.AddSingleton<IRiseGegevens>(gegevens);
        ctx.Services.AddSingleton(sp => new GebruikerInfo(gegevens, sp.GetService<Woordkeuze>()));
        ctx.Services.AddSingleton(Aanmelding("""{"clientPrincipal":null}"""));
        return ctx;
    }

    /// <summary>Een aanmelding die dit antwoord van /.auth/me krijgt.</summary>
    public static Aanmelding Aanmelding(string antwoord) =>
        new(new HttpClient(new VastAntwoord(antwoord)) { BaseAddress = new Uri("http://localhost/") });

    private sealed class VastAntwoord(string json) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent(json, Encoding.UTF8, "application/json") });
    }
}

public abstract class UiTestBasis : BunitContext
{
    protected UiTestBasis()
    {
        JSInterop.Mode = JSRuntimeMode.Loose;
        Keuze = new TaalKeuze();
        Services.AddRiseUi(Keuze);
    }

    /// <summary>De taalkeuze van deze test; Nederlands tenzij de test een andere taal zet.</summary>
    protected TaalKeuze Keuze { get; }

    protected ITeksten Teksten => Services.GetRequiredService<ITeksten>();

    /// <summary>Rendert een pagina en wacht tot de gegevens er zijn.</summary>
    protected IRenderedComponent<TPagina> Toon<TPagina>(Action<ComponentParameterCollectionBuilder<TPagina>>? parameters = null)
        where TPagina : IComponent
    {
        var cut = Render(parameters);
        cut.WaitForState(() => cut.FindAll(".rise-laden").Count == 0);
        return cut;
    }

    protected static IElement Knop<TPagina>(IRenderedComponent<TPagina> cut, string tekst)
        where TPagina : IComponent =>
        cut.FindAll("fluent-button").First(b => b.TextContent.Trim() == tekst);

    protected static string Melding<TPagina>(IRenderedComponent<TPagina> cut)
        where TPagina : IComponent =>
        cut.Find(".rise-melding[role=status]").TextContent;
}
