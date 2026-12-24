using System.Globalization;
using System.Text.RegularExpressions;
using AngleSharp.Dom;
using AngleSharp.Html.Parser;
using Bunit;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Rise.App.Contracts;
using Rise.App.Design;
using Rise.App.Web.Layout;
using Rise.App.Web.Pages;
using Rise.App.Web.Services;

namespace Rise.App.Ui.Tests;

/// <summary>
/// Elke tekst bij een sleutel komt als "⟦sleutel|argumenten⟧" terug. Wat een scherm daarbuiten nog aan woorden toont, is
/// vaste tekst in de code (of een naam uit de gegevens) en dus niet te vertalen.
/// </summary>
internal sealed class PseudoTeksten : ITeksten
{
    public Taal Taal => Taal.Nl;

    public Opmaak Opmaak { get; } = new(Taal.Nl);

    public string this[string sleutel] => $"\u27E6{sleutel}\u27E7";

    public string this[string sleutel, params object?[] argumenten] =>
        $"\u27E6{sleutel}|{string.Join("|", argumenten.Select(a => Convert.ToString(a, CultureInfo.InvariantCulture)))}\u27E7";

    public string Woord<TEnum>(TEnum waarde)
        where TEnum : struct, Enum =>
        this[Teksten.Sleutel(waarde)];

    public string Woord<TEnum>(TEnum waarde, params object?[] argumenten)
        where TEnum : struct, Enum =>
        this[Teksten.Sleutel(waarde), argumenten];

    public string Lijst(IEnumerable<string> delen) => $"\u27E6Lijst|{string.Join("|", delen)}\u27E7";
}

[TestClass]
public sealed partial class GeenVasteTekstTests
{
    private static readonly DateTimeOffset Nu = new(2026, 12, 31, 11, 2, 40, Voorbeeld.Amsterdam);

    // Namen uit de gegevens van de voorbeelden (examens, profielen, netwerken), het merk en de tekst van de test zelf.
    private static readonly string[] Gegevens =
    [
        "Statistiek met SPSS en R",
        "Wiskunde met MATLAB",
        "Technisch Tekenen",
        "Statistiek 1",
        "Wiskunde B",
        "Biologie",
        "Examen X",
        "Examen Y",
        "Zweden",
        "Finland",
        "Polen",
        "Noord",
        "West",
        "RISE",
        "inhoud",
    ];

    // De eigen tekst van Fluent komt via de vertaling van Fluent (FluentTaal) en niet via de sleutels van de app.
    private static readonly string[] FluentTekst = ["Dit bericht verbergen"];

    [GeneratedRegex("\u27E6[^\u27E7]*\u27E7")]
    private static partial Regex Haakjes();

    private static IEnumerable<INode> Alle(INode knoop)
    {
        yield return knoop;
        foreach (var kind in knoop.ChildNodes)
        {
            foreach (var nazaat in Alle(kind))
            {
                yield return nazaat;
            }
        }
    }

    private static IEnumerable<string> ZichtbareTeksten(string markup)
    {
        var document = new HtmlParser().ParseDocument("<body>" + markup + "</body>");
        foreach (var knoop in Alle(document.Body!))
        {
            if (knoop is IText tekst && tekst.ParentElement is { LocalName: not ("script" or "style") } && !string.IsNullOrWhiteSpace(tekst.Data))
            {
                yield return tekst.Data.Trim();
            }

            if (knoop is IElement element)
            {
                foreach (var naam in new[] { "aria-label", "title", "alt", "placeholder" })
                {
                    if (element.GetAttribute(naam) is { Length: > 0 } waarde)
                    {
                        yield return waarde;
                    }
                }
            }
        }
    }

    private static IEnumerable<string> Vondsten(string markup)
    {
        foreach (var tekst in ZichtbareTeksten(markup))
        {
            var rest = Haakjes().Replace(tekst, " ");
            foreach (var woord in Gegevens.Concat(FluentTekst).OrderByDescending(g => g.Length))
            {
                rest = rest.Replace(woord, " ", StringComparison.Ordinal);
            }

            if (Regex.IsMatch(rest, @"\p{L}"))
            {
                yield return tekst;
            }
        }
    }

    private static BunitContext Context(Func<TestTijd, AgendaVraag, AgendaResultaat>? antwoord = null, IReadOnlyList<VerwachtingDto>? verwachtingen = null)
    {
        var ctx = new BunitContext();
        ctx.JSInterop.Mode = JSRuntimeMode.Loose;
        ctx.Services.AddRiseUi(new TaalKeuze());
        ctx.Services.AddSingleton<ITeksten>(new PseudoTeksten());
        var tijd = new TestTijd(Nu);
        ctx.Services.AddSingleton<TimeProvider>(tijd);
        ctx.Services.AddSingleton<IRiseClient>(new TestClient { Antwoord = v => (antwoord ?? ((t, vraag) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-20), filter: vraag.Filter)))(tijd, v), Verwachtingen = verwachtingen });
        return ctx;
    }

    private static string Agenda(Func<TestTijd, AgendaVraag, AgendaResultaat> antwoord, string? pad = null, int verstrijk = 0)
    {
        using var ctx = Context(antwoord);
        if (pad is not null)
        {
            ctx.Services.GetRequiredService<NavigationManager>().NavigateTo(pad);
        }

        var cut = ctx.Render<Agenda>();
        if (verstrijk > 0)
        {
            ((TestTijd)ctx.Services.GetRequiredService<TimeProvider>()).Verstrijk(TimeSpan.FromSeconds(verstrijk));
            cut.WaitForState(() => true);
        }

        return cut.Markup;
    }

    private static AgendaResultaat Met(TestTijd t, Func<AgendaDto, AgendaDto> wijzig, ProfielFilter filter = ProfielFilter.ZonderGpu) =>
        new(AgendaUitkomst.Ok, new AgendaAntwoordDto(true, null, wijzig(Voorbeeld.Agenda(t.GetUtcNow().AddSeconds(-10), filter))), null);

    [TestMethod]
    public void De_agenda_toont_in_elke_toestand_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var scenarios = new (string Naam, Func<string> Markup)[]
        {
            ("zonder GPU", () => Agenda((t, v) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-20), filter: v.Filter))),
            ("met GPU", () => Agenda((t, v) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-20), filter: v.Filter), "/agenda?profiel=met-gpu")),
            ("alles", () => Agenda((t, v) => Voorbeeld.Ok(t.GetUtcNow().AddSeconds(-20), filter: v.Filter), "/agenda?profiel=alles")),
            ("verouderd", () => Agenda((_, v) => Voorbeeld.Ok(Nu.AddSeconds(-20), filter: v.Filter), verstrijk: 100)),
            ("niet aangemeld", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.NietIngelogd))),
            ("geen toegang", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.GeenToegang))),
            ("te veel verzoeken", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.TeVeelVerzoeken))),
            ("geen gegevens", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.GeenGegevens))),
            ("fout", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.Fout))),
            ("onverwacht", () => Agenda((_, _) => Voorbeeld.Weiger(AgendaUitkomst.Onverwacht))),
            ("onbekende schemaversie", () => Agenda((_, _) => new AgendaResultaat(AgendaUitkomst.Ok, new AgendaAntwoordDto(false, OnbekendReden.SchemaversieOnbekend, null, 2), null))),
            ("meer voorwaarden", () => Agenda((t, _) => Met(t, a => a with
            {
                Voorwaardelijk = new VoorwaardelijkDto(600, 98, [new("Noord", 340, false, true, 0), new("Zweden", 260, true, true, 120), new("Finland", 100, true, false, 0), new("Polen", 50, false, false, 80)]),
            }))),
            ("een voorwaarde", () => Agenda((t, _) => Met(t, a => a with { Voorwaardelijk = new VoorwaardelijkDto(100, 40, [new("Finland", 100, true, false, 0)]) }))),
            ("geen examens en geen netwerk", () => Agenda((t, _) => Met(t, a => a with
            {
                Voorwaardelijk = new VoorwaardelijkDto(0, 0, []),
                Examens = [],
                Beperking = new BeperkingDto(null, [], 0, 0, []),
            }))),
            ("tekort naast overschot", () => Agenda((t, _) => Met(t, a => a with { NuBeschikbaar = 166, Tekort = 162 }, ProfielFilter.Alles))),
            ("beschikbaar zonder tekort", () => Agenda((t, _) => Met(t, a => a with { NuBeschikbaar = 30, Tekort = 0 }))),
            ("precies genoeg", () => Agenda((t, _) => Met(t, a => a with { NuBeschikbaar = 0, Tekort = 0 }))),
            ("beperking door een factor", () => Agenda((t, _) => Met(t, a => a with { Beperking = new BeperkingDto("West", [BeperkingsFactor.Quotum], 380, 380, [new("West", 380)]) }))),
            ("beperking zonder factor", () => Agenda((t, _) => Met(t, a => a with { Beperking = new BeperkingDto("West", [], 380, 380, [new("West", 380)]) }))),
        };

        var fouten = scenarios.SelectMany(s =>
        {
            var markup = s.Markup();
            Assert.IsTrue(markup.Contains('\u27E6', StringComparison.Ordinal), $"{s.Naam}: de pagina gebruikt de proeftaal niet, dus de controle zegt niets.");
            return Vondsten(markup).Select(v => $"{s.Naam}: \"{v}\"");
        }).Distinct().ToArray();

        Assert.AreEqual(0, fouten.Length, "Vaste tekst in de agenda:" + Environment.NewLine + string.Join(Environment.NewLine, fouten));
    }

    [TestMethod]
    public void De_ontwerppagina_en_de_schil_tonen_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var verwachtingen = new VerwachtingDto[]
        {
            new("e1", "Technisch Tekenen", StatusTaal.OnderDoel, 0.914, 0.995, 0.022, 0.434, true, []),
            new("e2", "Biologie", StatusTaal.OpDoel, 0.999, 0.995, 0.5, 0.434, true, []),
            new("e3", "Statistiek 1", StatusTaal.NietGekwalificeerd, null, 0.995, null, 0.434, true, []),
            new("e4", "Examen X", StatusTaal.Onhaalbaar, null, 0.995, null, 0.434, true, []),
            new("e5", "Examen Y", StatusTaal.Onbekend, null, 0.995, null, 0.434, true, []),
        };
        var fouten = new List<string>();

        foreach (var (naam, lijst) in new (string, IReadOnlyList<VerwachtingDto>?)[] { ("met verwachtingen", verwachtingen), ("zonder verwachtingen", null), ("lege lijst", []) })
        {
            using var ctx = Context(verwachtingen: lijst);
            var cut = ctx.Render<Ontwerp>();
            cut.WaitForState(() => !cut.Markup.Contains("Ontwerp_Laden", StringComparison.Ordinal));
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"Ontwerp {naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"Ontwerp {naam}: \"{v}\""));
        }

        using (var ctx = Context())
        {
            var layout = ctx.Render<MainLayout>(p => p.Add(x => x.Body, (RenderFragment)(b => b.AddContent(0, "inhoud"))));
            fouten.AddRange(Vondsten(layout.Markup).Select(v => $"Schil: \"{v}\""));
        }

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst op de ontwerppagina of in de schil:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public void De_niet_gevonden_pagina_toont_alleen_teksten_uit_de_taalbestanden()
    {
        using var ctx = Context();
        ctx.Services.GetRequiredService<NavigationManager>().NavigateTo("/bestaat-niet");

        var cut = ctx.Render<Rise.App.Web.App>();

        Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), "De pagina gebruikt de proeftaal niet.");
        Assert.AreEqual(0, Vondsten(cut.Markup).Count(), "Vaste tekst op de niet-gevonden-pagina: " + string.Join("; ", Vondsten(cut.Markup)));
    }

    [TestMethod]
    public void De_controle_zelf_ziet_een_vaste_tekst_over_het_hoofd_niet()
    {
        Assert.AreEqual(0, Vondsten("<p>\u27E6Sleutel|1\u27E7 12 + 3</p><span aria-label=\"\u27E6Label\u27E7\">Zweden</span>").Count());
        Assert.AreEqual(2, Vondsten("<p>Vaste tekst</p><span aria-label=\"Een label\">12</span>").Count());
    }
}
