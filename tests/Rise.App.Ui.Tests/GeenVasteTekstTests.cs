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
using Rise.App.Web.Pages.Atelier;
using Rise.App.Web.Pages.Beheer;
using Rise.App.Web.Pages.Capaciteit;
using Rise.App.Web.Pages.Inzicht;
using Rise.App.Web.Pages.Regie;
using Rise.App.Web.Pages.Rooster;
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

    // Namen uit de gegevens van de voorbeelden (examens, profielen, netwerken, programma's en mensen), het merk, de code
    // van de testgebruiker en de tekst van de test zelf.
    private static readonly string[] Gegevens =
    [
        "Statistiek met SPSS en R",
        "Wiskunde met MATLAB",
        "Wiskunde basis",
        "Basis Windows 11",
        "Natuurkunde met Python",
        "Scheikunde met ChemDraw",
        "Informatica met Visual Studio",
        "Technisch Tekenen",
        "Algebra 1",
        "Scheikunde 2",
        "Mechanica",
        "Biologie",
        "Anatomie",
        "Recht 1",
        "Economie",
        "Organische chemie",
        "Engels A",
        "Statistiek 1",
        "Wiskunde B",
        "Natuurkunde 2",
        "Marketing 1",
        "Informatica",
        "Geschiedenis",
        "Bedrijfskunde",
        "Examen X",
        "Examen Y",
        "MATLAB R2026b",
        "Signal Processing Toolbox",
        "Calculator",
        "Word",
        "Excel",
        "SPSS 31",
        "R 4.5",
        "RStudio",
        "Python 3.13",
        "Jupyter",
        "ChemDraw 23",
        "Visual Studio 2026",
        "Git",
        "AutoCAD 2027",
        "ArcGIS Pro 3.6",
        "MATLAB",
        "SPSS",
        "R2026b",
        "R",
        "Python",
        "AutoCAD",
        "ArcGIS Pro",
        "ChemDraw",
        "Visual Studio",
        "schermvergroting",
        "Marloes Bakker",
        "Noor Verhoeven",
        "Jan de Vries",
        "Sanne Vos",
        "Kees van Dam",
        "Ahmed Bouzid",
        "M-TEST0000",
        "Zweden",
        "Finland",
        "Polen",
        "Noord",
        "West",
        "Duitsland",
        "westeurope",
        "northeurope",
        "swedencentral",
        "germanywestcentral",
        "eastus",
        "Dsv5",
        "NCasT4_v3",
        "NV-2026-001",
        "NV-2026-014",
        "PV-2026-001",
        "Bètawetenschappen",
        "Techniek",
        "Economie en recht",
        "RISE",
        "inhoud",
    ];

    // De eigen tekst van Fluent komt via de vertaling van Fluent (FluentTaal) en niet via de sleutels van de app.
    private static readonly string[] FluentTekst = ["Dit bericht verbergen"];

    // Alleen het binnenste paar; herhaald tot er niets meer verandert, want een argument kan zelf een vertaling zijn.
    [GeneratedRegex("\u27E6[^\u27E6\u27E7]*\u27E7")]
    private static partial Regex Haakjes();

    // Dagen en maanden komen uit de cultuur (Opmaak), zalen en nummers van plekken en besluiten uit de gegevens.
    [GeneratedRegex(@"\b(maandag|dinsdag|woensdag|donderdag|vrijdag|zaterdag|zondag|ma|di|wo|do|vr|za|zo|januari|februari|maart|april|mei|juni|juli|augustus|september|oktober|november|december|jan|feb|mrt|apr|jun|jul|aug|sep|sept|okt|nov|dec)\b\.?|\b[A-H]\d\.\d\d\b|\bZaal \d+\b|\b[A-Z]-\d{3,4}\b|\bs\d{7}\b")]
    private static partial Regex DatumsEnZalen();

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
            var rest = tekst;
            string vorige;
            do
            {
                vorige = rest;
                rest = Haakjes().Replace(rest, " ");
            }
            while (rest != vorige);
            foreach (var woord in Gegevens.Concat(FluentTekst).OrderByDescending(g => g.Length))
            {
                rest = rest.Replace(woord, " ", StringComparison.Ordinal);
            }

            if (Regex.IsMatch(DatumsEnZalen().Replace(rest, " "), @"\p{L}"))
            {
                yield return tekst;
            }
        }
    }

    private static BunitContext Context(Func<TestTijd, AgendaVraag, AgendaResultaat>? antwoord = null, IReadOnlyList<VerwachtingDto>? verwachtingen = null, string[]? rollen = null)
    {
        var ctx = new BunitContext();
        ctx.JSInterop.Mode = JSRuntimeMode.Loose;
        ctx.Services.AddRiseUi(new TaalKeuze());
        ctx.Services.AddSingleton<ITeksten>(new PseudoTeksten());
        var tijd = new TestTijd(Nu);
        ctx.VoegDemoToe(tijd, rollen ?? []);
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
    public void De_startpagina_en_het_rooster_tonen_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var fouten = new List<string>();

        void Toets<TPagina>(
            string naam,
            Action<ComponentParameterCollectionBuilder<TPagina>>? parameters = null,
            string? pad = null,
            Action<IRenderedComponent<TPagina>>? daarna = null)
            where TPagina : IComponent
        {
            using var ctx = Context();
            if (pad is not null)
            {
                ctx.Services.GetRequiredService<NavigationManager>().NavigateTo(pad);
            }

            var cut = ctx.Render(parameters);
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        Toets<RoosterOverzicht>("overzicht");
        Toets<RoosterWeek>("week", daarna: c => c.Find("button.rise-kaart").Click());
        foreach (var id in new[] { "e-wiskunde-b", "e-statistiek-1", "e-biologie", "e-bestaat-niet" })
        {
            Toets<ExamenPagina>($"examen {id}", p => p.Add(x => x.Id, id));
        }

        for (var tab = 1; tab < 4; tab++)
        {
            var keuze = tab;
            Toets<ExamenPagina>($"tabblad {keuze}", p => p.Add(x => x.Id, "e-wiskunde-b"), daarna: c => c.FindAll("button.rise-tab")[keuze].Click());
        }

        Toets<ExamenNieuw>("nieuw");
        Toets<ImporterenPagina>("importeren", daarna: c =>
        {
            c.FindAll("fluent-button").First(b => b.TextContent.Contains("Import_Voorbeeld", StringComparison.Ordinal)).Click();
            c.FindAll("fluent-button").First(b => b.TextContent.Contains("Import_Controleer", StringComparison.Ordinal)).Click();
            c.WaitForState(() => c.FindAll("table.rise-tabel tbody tr").Count > 0);
        });
        Toets<VoorzieningenPagina>("voorzieningen");
        Toets<WatAlsPagina>("wat als", p => p.Add(x => x.Id, "e-wiskunde-b"));

        // The start page sends you on, so it never leaves its loading state.
        using (var ctx = Context())
        {
            var cut = ctx.Render<Start>();
            var navigatie = ctx.Services.GetRequiredService<NavigationManager>();
            cut.WaitForState(() => navigatie.Uri.EndsWith("/rooster", StringComparison.Ordinal));
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"start: \"{v}\""));
        }

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in het rooster:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public void De_capaciteitsschermen_tonen_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var fouten = new List<string>();

        void Toets<TPagina>(
            string naam,
            Action<ComponentParameterCollectionBuilder<TPagina>>? parameters = null,
            bool metVerzoek = false,
            Action<IRenderedComponent<TPagina>>? daarna = null)
            where TPagina : IComponent
        {
            using var ctx = Context();
            if (metVerzoek)
            {
                var gedaan = ctx.Services.GetRequiredService<IRiseGegevens>()
                    .DoeAsync<UitkomstDto>("api/capaciteit/netwerkverzoek", new NetwerkOpdrachtDto("n-zweden"), CancellationToken.None)
                    .GetAwaiter()
                    .GetResult();
                Assert.AreEqual(LeesUitkomst.Ok, gedaan.Uitkomst, "Het netwerkverzoek kon niet worden gemaakt.");
            }

            var cut = ctx.Render(parameters);
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        static void Klik<TPagina>(IRenderedComponent<TPagina> cut, string sleutel)
            where TPagina : IComponent =>
            cut.FindAll("fluent-button").First(b => b.TextContent.Contains($"\u27E6{sleutel}\u27E7", StringComparison.Ordinal)).Click();

        Toets<Netwerken>("netwerken");
        foreach (var sleutel in new[] { "Netwerken_Aanwijzen", "Netwerken_Paspoort", "Netwerken_Waarom", "Netwerken_MaakVerzoek" })
        {
            Toets<Netwerken>($"netwerken na {sleutel}", daarna: c => Klik(c, sleutel));
        }

        // The demo world numbers its first request 14, so 1 never exists.
        Toets<Netwerkverzoek>("netwerkverzoek", p => p.Add(x => x.Id, "NV-2026-014"), metVerzoek: true);
        Toets<Netwerkverzoek>("onbekend netwerkverzoek", p => p.Add(x => x.Id, "NV-2026-001"));
        Toets<Quotum>("quotum");
        Toets<Quotum>("quotum met verzoektekst", daarna: c => Klik(c, "Quotum_Voorbereiden"));

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in de capaciteitsschermen:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public async Task De_regieschermen_tonen_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var rustig = new DateTimeOffset(2027, 1, 14, 9, 12, 0, Voorbeeld.Amsterdam);
        var incident = new DateTimeOffset(2027, 1, 14, 9, 21, 0, Voorbeeld.Amsterdam);
        var tekort = new DateTimeOffset(2027, 1, 12, 8, 41, 0, Voorbeeld.Amsterdam);
        var fouten = new List<string>();

        async Task Toets<TPagina>(
            string naam,
            DateTimeOffset? moment = null,
            string? pad = null,
            Func<IRiseGegevens, Task>? vooraf = null,
            Action<IRenderedComponent<TPagina>>? daarna = null)
            where TPagina : IComponent
        {
            using var ctx = Context();
            if (moment is { } kies)
            {
                ctx.Services.GetRequiredService<Tijdkeuze>().Kies(kies);
            }

            if (vooraf is not null)
            {
                await vooraf(ctx.Services.GetRequiredService<IRiseGegevens>());
            }

            if (pad is not null)
            {
                ctx.Services.GetRequiredService<NavigationManager>().NavigateTo(pad);
            }

            var cut = ctx.Render<TPagina>();
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        static void Klik<TPagina>(IRenderedComponent<TPagina> cut, string sleutel, string wacht)
            where TPagina : IComponent
        {
            cut.FindAll("fluent-button").First(b => b.TextContent.Contains($"\u27E6{sleutel}", StringComparison.Ordinal)).Click();
            cut.WaitForState(() => cut.Markup.Contains($"\u27E6{wacht}", StringComparison.Ordinal));
        }

        static async Task Doe(IRiseGegevens gegevens, string pad, object opdracht)
        {
            var gedaan = await gegevens.DoeAsync<UitkomstDto>(pad, opdracht, CancellationToken.None);
            Assert.AreEqual(LeesUitkomst.Ok, gedaan.Uitkomst, $"{pad} lukte niet: {gedaan.Melding?.Code}");
        }

        static async Task Vragen(IRiseGegevens gegevens)
        {
            await Doe(gegevens, "api/regie/hulp", new HulpOpdrachtDto("e-wiskunde-b", "A1.12", "A-031"));
            await Doe(gegevens, "api/regie/hulp", new HulpOpdrachtDto("e-wiskunde-b", "B2.03", null));
            await Doe(gegevens, "api/regie/plek/verlengvoorstel", new VerlengOpdrachtDto("e-wiskunde-b", "A-031", 10, RedenCode.VerzoekVanStudent));
        }

        await Toets<RegieNu>("nu zonder examen");
        await Toets<RegieNu>("nu rustig", rustig);
        await Toets<RegieNu>("nu met vragen", incident, vooraf: Vragen);
        await Toets<RegieNu>("nu vervangen bevestigen", incident, daarna: c =>
        {
            c.Find(".rise-actie__knop fluent-button[aria-label]").Click();
            c.Find(".rise-bevestiging select").Change(nameof(RedenCode.Anders));
        });
        await Toets<RegieNu>("nu na vervangen", incident, daarna: c =>
        {
            c.Find(".rise-actie__knop fluent-button[aria-label]").Click();
            c.Find(".rise-bevestiging select").Change(nameof(RedenCode.Incident));
            c.Find(".rise-bevestiging fluent-button").Click();
            c.WaitForState(() => c.FindAll(".rise-melding[role=status]").Count > 0);
        });

        await Toets<Examenzaal>("zaal zonder examen");
        await Toets<Examenzaal>("zaal groepen", incident, "regie/zaal?examen=e-wiskunde-b", daarna: c =>
        {
            c.Find("button.rise-plek").Click();
            Klik(c, "Zaal_Kies", "Zaal_Gekozen");
        });
        for (var tab = 1; tab < 3; tab++)
        {
            var keuze = tab;
            await Toets<Examenzaal>($"zaal tabblad {keuze}", incident, "regie/zaal?examen=e-wiskunde-b", daarna: c =>
            {
                c.FindAll("button.rise-tab")[keuze].Click();
                c.WaitForState(() => c.FindAll("table.rise-tabel").Count > 0);
                foreach (var knop in c.FindAll("tbody button.rise-plek").Where(b => b.TextContent.Trim() == "A-031"))
                {
                    knop.Click();
                }
            });
        }

        await Toets<Besluitkaart>("geen besluit");
        await Toets<Besluitkaart>("besluit", tekort);
        await Toets<Besluitkaart>("besluit genomen", tekort, daarna: c =>
        {
            Klik(c, "Besluit_Kies", "Besluit_StuurZaal");
            Klik(c, "Besluit_StuurZaal", "Besluit_Verstuurd");
        });

        await Toets<RegieZoeken>("zoeken", incident);
        await Toets<RegieZoeken>("zoeken gevonden", incident, daarna: c =>
        {
            c.Find("input[type=text]").Input("s1234567");
            c.Find("select").Change(nameof(RedenCode.StudentMeldtProbleem));
            Klik(c, "Zoeken_Zoek", "Zoeken_ToonIdentiteit");
            Klik(c, "Zoeken_ToonIdentiteit", "Zoeken_Verberg");
        });

        await Toets<Toezicht>("toezicht zonder examen");
        await Toets<Toezicht>("toezicht", incident, vooraf: Vragen, daarna: c => c.Find("button.rise-plek").Click());
        await Toets<Muurbeeld>("muur zonder examen");
        await Toets<Muurbeeld>("muur", incident);
        await Toets<Zakcockpit>("zak zonder examen");
        await Toets<Zakcockpit>("zak", incident);
        await Toets<Zakcockpit>("zak met besluit", tekort);
        await Toets<Examenmap>("map zonder examen");
        await Toets<Examenmap>("map", incident);

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in de regiekamer:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public async Task Atelier_en_mijn_examen_tonen_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var voorExamen = new DateTimeOffset(2027, 1, 14, 8, 0, 0, Voorbeeld.Amsterdam);
        var klaar = new DateTimeOffset(2027, 1, 14, 8, 52, 0, Voorbeeld.Amsterdam);
        var bezig = new DateTimeOffset(2027, 1, 14, 9, 5, 0, Voorbeeld.Amsterdam);
        var vervangen = new DateTimeOffset(2027, 1, 14, 9, 21, 0, Voorbeeld.Amsterdam);
        var voorbij = new DateTimeOffset(2027, 1, 14, 13, 0, 0, Voorbeeld.Amsterdam);
        var naAkkoordAanvraag = new DateTimeOffset(2026, 12, 31, 11, 15, 0, Voorbeeld.Amsterdam);
        var fouten = new List<string>();

        async Task Toets<TPagina>(
            string naam,
            DateTimeOffset? moment = null,
            string? pad = null,
            Func<IRiseGegevens, Task>? vooraf = null,
            Action<IRenderedComponent<TPagina>>? daarna = null,
            params string[] rollen)
            where TPagina : IComponent
        {
            using var ctx = Context(rollen: rollen);
            if (moment is { } kies)
            {
                ctx.Services.GetRequiredService<Tijdkeuze>().Kies(kies);
            }

            if (vooraf is not null)
            {
                await vooraf(ctx.Services.GetRequiredService<IRiseGegevens>());
            }

            if (pad is not null)
            {
                ctx.Services.GetRequiredService<NavigationManager>().NavigateTo(pad);
            }

            var cut = ctx.Render<TPagina>();
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        static void Klik<TPagina>(IRenderedComponent<TPagina> cut, string sleutel)
            where TPagina : IComponent =>
            cut.FindAll("fluent-button").First(b => b.TextContent.Contains($"\u27E6{sleutel}", StringComparison.Ordinal)).Click();

        static async Task Keur(IRiseGegevens gegevens)
        {
            var gedaan = await gegevens.DoeAsync<UitkomstDto>(
                "api/atelier/akkoord",
                new AkkoordOpdrachtDto(GoedkeurDoel.Imageversie, "2027.01.1", GoedkeurRol.Security, false, "poortregel te ruim"),
                CancellationToken.None);
            Assert.AreEqual(LeesUitkomst.Ok, gedaan.Uitkomst, $"akkoord lukte niet: {gedaan.Melding?.Code}");
        }

        string[] alles = [Rollen.Platformbeheerder, Rollen.ApplicatieBeheerder, Rollen.SecurityPrivacy, Rollen.Examinator];

        await Toets<Profielen>("profielen", rollen: alles);
        await Toets<Profielen>("profielen na vragen", daarna: c =>
        {
            Klik(c, "Atelier_Vraag");
            c.WaitForState(() => c.Markup.Contains("\u27E6Atelier_Gevraagd", StringComparison.Ordinal));
            Klik(c, "Akkoord_Wijs");
        }, rollen: alles);
        await Toets<Versies>("versies", rollen: alles);
        await Toets<Versies>("versies met formulieren", daarna: c =>
        {
            Klik(c, "Atelier_NieuweVersie");
            Klik(c, "Atelier_Intrekken\u27E7");
        }, rollen: alles);
        await Toets<Versies>("versie wacht op akkoord", naAkkoordAanvraag, rollen: alles);
        await Toets<Versies>("versie afgewezen", naAkkoordAanvraag, vooraf: Keur, rollen: alles);
        await Toets<Apps>("apps", rollen: alles);
        await Toets<Proefzitting>("proefzitting", pad: "atelier/proefzitting?profiel=natuurkunde", rollen: alles);
        await Toets<Proefzitting>("proefzitting gestart", pad: "atelier/proefzitting?profiel=natuurkunde", daarna: c =>
        {
            Klik(c, "Atelier_Proef_Starten");
            c.WaitForState(() => !c.Find("fieldset").HasAttribute("disabled"));
            c.Find("fieldset input[type=checkbox]").Change(true);
        }, rollen: alles);
        await Toets<Aanvragen>("aanvragen", rollen: alles);

        await Toets<MijnExamen>("mijn examen geen", rollen: Rollen.Student);
        await Toets<MijnExamen>("mijn examen straks", voorExamen, rollen: Rollen.Student);
        await Toets<MijnExamen>("mijn examen klaar", klaar, rollen: Rollen.Student);
        await Toets<MijnExamen>("mijn examen bezig", bezig, rollen: Rollen.Student);
        await Toets<MijnExamen>("mijn examen vervangen", vervangen, rollen: Rollen.Student);
        await Toets<MijnExamen>("mijn examen voorbij", voorbij, rollen: Rollen.Student);

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in Atelier of Mijn examen:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public void Inzicht_toont_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var certificaat = new DateTimeOffset(2027, 1, 14, 13, 21, 0, Voorbeeld.Amsterdam);
        var certificaatVrijdag = new DateTimeOffset(2027, 1, 15, 13, 25, 0, Voorbeeld.Amsterdam);
        var kosten = new DateTimeOffset(2027, 1, 15, 18, 0, 0, Voorbeeld.Amsterdam);
        var rapport = new DateTimeOffset(2027, 2, 1, 8, 0, 0, Voorbeeld.Amsterdam);
        var leren = new DateTimeOffset(2027, 2, 1, 9, 30, 0, Voorbeeld.Amsterdam);
        var fouten = new List<string>();

        void Toets<TPagina>(
            string naam,
            DateTimeOffset? moment = null,
            Action<ComponentParameterCollectionBuilder<TPagina>>? parameters = null,
            Action<IRenderedComponent<TPagina>>? daarna = null,
            params string[] rollen)
            where TPagina : IComponent
        {
            using var ctx = Context(rollen: rollen.Length > 0 ? rollen : [Rollen.Platformbeheerder, Rollen.SecurityPrivacy]);
            if (moment is { } kies)
            {
                ctx.Services.GetRequiredService<Tijdkeuze>().Kies(kies);
            }

            var cut = ctx.Render(parameters);
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        static void KlikAls<TPagina>(IRenderedComponent<TPagina> cut, string sleutel)
            where TPagina : IComponent =>
            cut.FindAll("fluent-button").FirstOrDefault(b => b.TextContent.Contains($"\u27E6{sleutel}", StringComparison.Ordinal))?.Click();

        Toets<Rapport>("rapport zonder examens");
        Toets<Rapport>("rapport", rapport);
        Toets<Rapport>("rapport voor de commissie", rapport, rollen: Rollen.Commissie);
        Toets<Kosten>("kosten zonder cijfers");
        Toets<Kosten>("kosten", kosten);
        Toets<Kosten>("kosten per maand", kosten, daarna: c => c.FindAll("button[aria-pressed]")[^1].Click());
        Toets<Bewijs>("bewijs", certificaatVrijdag);
        Toets<Bewijs>("bewijs voor de commissie", certificaatVrijdag, rollen: Rollen.Commissie);
        foreach (var examen in new[] { "e-wiskunde-b", "e-informatica", "e-bestaat-niet" })
        {
            Toets<Certificaat>($"certificaat {examen}", certificaatVrijdag, p => p.Add(x => x.Id, examen));
        }

        Toets<Certificaat>("certificaat tijdens het opruimen", certificaat, p => p.Add(x => x.Id, "e-wiskunde-b"), c => KlikAls(c, "Certificaat_EntraKnop"));
        Toets<Certificaat>("certificaat met voorstel", certificaatVrijdag, p => p.Add(x => x.Id, "e-informatica"), c =>
        {
            KlikAls(c, "Certificaat_VoorstelKnop");
            KlikAls(c, "Certificaat_OpslagOpnieuw");
        });
        Toets<Leren>("leren zonder cijfers");
        Toets<Leren>("leren", leren);
        Toets<Leren>("leren overgenomen", leren, daarna: c => KlikAls(c, "Leren_Overnemen"));
        Toets<Audit>("audit", certificaatVrijdag);
        Toets<Audit>("audit gefilterd", certificaatVrijdag, daarna: c =>
        {
            c.FindAll("button[aria-pressed]")[1].Click();
            c.Find("input[type=search]").Input("M-011");
        });

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in Inzicht:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
    }

    [TestMethod]
    public void Beheer_toont_alleen_teksten_uit_de_taalbestanden_en_namen_uit_de_gegevens()
    {
        var examendag = new DateTimeOffset(2027, 1, 14, 7, 2, 0, Voorbeeld.Amsterdam);
        var nacht = new DateTimeOffset(2027, 1, 14, 3, 0, 0, Voorbeeld.Amsterdam);
        var rapportmail = new DateTimeOffset(2027, 2, 1, 8, 0, 0, Voorbeeld.Amsterdam);
        var fouten = new List<string>();

        void Toets<TPagina>(
            string naam,
            DateTimeOffset? moment = null,
            Action<IRenderedComponent<TPagina>>? daarna = null,
            params string[] rollen)
            where TPagina : IComponent
        {
            using var ctx = Context(rollen: rollen.Length > 0 ? rollen : [Rollen.SecurityPrivacy]);
            if (moment is { } kies)
            {
                ctx.Services.GetRequiredService<Tijdkeuze>().Kies(kies);
            }

            var cut = ctx.Render<TPagina>();
            cut.WaitForState(() => !cut.Markup.Contains("rise-laden", StringComparison.Ordinal));
            daarna?.Invoke(cut);
            Assert.IsTrue(cut.Markup.Contains('\u27E6', StringComparison.Ordinal), $"{naam}: de pagina gebruikt de proeftaal niet.");
            fouten.AddRange(Vondsten(cut.Markup).Select(v => $"{naam}: \"{v}\""));
        }

        Toets<BeheerStart>("startwizard");
        Toets<BeheerStart>("startwizard alleen lezen", rollen: Rollen.Platformbeheerder);
        Toets<RollenPagina>("rollen");
        Toets<RollenPagina>("rollen alleen lezen", rollen: Rollen.Platformbeheerder);
        Toets<RollenPagina>("rollen na wijzigen", daarna: c =>
        {
            c.Find("#budget").Change("500");
            c.Find("#reserve").Change("99");
            c.FindAll("fluent-button").First(b => b.TextContent.Contains("\u27E6Knop_Opslaan", StringComparison.Ordinal)).Click();
            c.WaitForState(() => c.FindAll(".rise-melding").Count > 0);
        });
        Toets<GezondheidPagina>("gezondheid rustig");
        Toets<GezondheidPagina>("gezondheid examendag", examendag);
        Toets<GezondheidPagina>("gezondheid nacht", nacht);
        Toets<KoppelingenPagina>("koppelingen");
        Toets<KoppelingenPagina>("koppelingen na de rapportmail", rapportmail);
        Toets<WeergavePagina>("weergave");
        Toets<WeergavePagina>("weergave na wijzigen", daarna: c =>
        {
            c.FindAll("input[name=groepwoord]")[1].Change(true);
            c.FindAll("fluent-button").First(b => b.TextContent.Contains("\u27E6Knop_Opslaan", StringComparison.Ordinal)).Click();
            c.WaitForState(() => c.FindAll(".rise-melding").Count > 0);
        });

        Assert.AreEqual(0, fouten.Distinct().Count(), "Vaste tekst in Beheer:" + Environment.NewLine + string.Join(Environment.NewLine, fouten.Distinct()));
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
