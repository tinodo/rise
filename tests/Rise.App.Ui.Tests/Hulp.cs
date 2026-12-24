using Bunit;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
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
}
