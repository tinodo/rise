# RISE

Reliable Infrastructure for Scalable Examinations. RISE is de voorlopige naam van een product dat nog in ontwerp is. Het moet een platform worden waarmee universiteiten, hogescholen en mogelijk andere onderwijsinstellingen digitale examens kunnen organiseren en uitvoeren, in geïsoleerde, tijdelijke examenomgevingen op Azure Virtual Desktop (AVD).

De documentatie staat op https://tinodo.github.io/rise/. De bestanden ervan staan in de map `docs`.

Licentie: MIT.

## Stand van het project

Er is nog geen werkend product. De engine is de basis van RISE. Hij moet de VM's voor een examen klaarzetten, controleren en daarna opruimen. Volgens het ontwerp gebruikt de engine geen capacity reservations. Hij plant vooraf, maakt extra VM's en wijkt uit naar andere VM-maten, zones, regio's en subscriptions.

Deze repository bevat de documentatie en de eerste onderdelen van de engine als code (C# op .NET 10). Die code is experimenteel en niet af. `rise-engine` draait de engine voor één examen op Azure (zie 'De engine-host'). Hij is getest met een nagespeelde Azure en in kleine proeven op echte Azure, gestart vanaf een GitHub-runner: in de laatste stonden alle 4 gevraagde plaatsen en 1 reserve klaar als sessiehost (zie [Wat er is gemeten](https://tinodo.github.io/rise/metingen.html#engine)). Het toewijzen van studenten, aanmelden en grotere aantallen zijn niet getest. Nog niet aanwezig zijn opslag van de toestand buiten het geheugen, de Function-app voor de engine en de voorzieningen voor standby en failover. Ook ontbreekt het sjabloon met de knop "Deploy to Azure". De applicatie rond de engine is begonnen met één scherm, de agenda, op verzonnen gegevens en zonder Azure (zie 'De app'). Voor proeven in Azure zijn er drie workflows: VM's maken uit eisen (`proof-vm-creation.yml`), de engine-host (`proof-engine-host.yml`) en het image naar meer regio's kopiëren (`proof-image-regions.yml`). Wel staan er scripts in `deploy` voor de eenmalige installatie in Azure en om op te ruimen wat het script als van RISE herkent. Het verwijderscript is bedoeld om zoveel mogelijk weg te halen, maar het garandeert geen volledige reset: resource providers blijven geregistreerd, een gemengde groep blijft staan en Entra vraagt aparte toegang. De scripts hebben tests met nepversies van `az` en `gh`. Die tonen geen werking in Azure aan. De installatie is uitgevoerd in een testsubscription, en een run van de proefworkflow is daar geslaagd (zie `deploy\README.md`); het verwijderscript is nog niet met `-Execute` in Azure uitgevoerd. Een geslaagde dry run van het verwijderscript tegen een echt subscription is vastgelegd. De dry run gebruikte alleen leesaanroepen. Eerdere pogingen brachten fouten aan het licht die de tests met nepversies niet toonden. Het verwijderscript is niet vrijgegeven voor `-Execute`: de open punten staan in `deploy\README.md`.

## Wat er in de code staat

| Map | Inhoud |
|---|---|
| `src\Rise.Core` | Het rekenwerk en de beslislogica: het aantal extra VM's, de verdeling over pools (combinaties van subscription, regio, zone en VM-maat) en de logica voor één examen en de plekken daarvan. De fallback ladder beschrijft de alternatieven bij een mislukte poging. De governor begrenst het tempo van de aanvragen. De reconciler vergelijkt het plan met de actuele toestand. Elke koppeling met de buitenwereld zit achter een interface; zie `PORTS.md`. Nieuw en nog niet aan de rest gekoppeld: `Selection` zet eisen (vCPU, geheugen, GPU) om in VM-maten die voldoen, en maakt daar kandidaten van (subnet, zone en maat) met de restricties, quota en prijzen van Azure. `Distribution` verdeelt de VM's over die kandidaten en bepaalt het aantal extra VM's. |
| `src\Rise.Plan` | `rise-plan` berekent een plan uit JSON-bestanden en maakt niets aan in Azure. Met `--requirements` krijgt het alleen eisen en aangewezen subnetten, en kiest het zelf maten, zones en regio's (zie 'Eisen in plaats van maten'). Voorbeelden staan in `samples`. |
| `src\Rise.Simulation` en `src\Rise.Sim` | `rise-sim` simuleert Azure met een virtuele klok en scenario's. Het bevat ook een fuzz-test die storingen, trage antwoorden en crashes van de engine nabootst. |
| `src\Rise.Azure` en `src\Rise.Runner` | Adapters voor Azure Resource Manager, ook voor Azure Virtual Desktop en de stappen in de VM. `rise-run` is een proefprogramma dat met een vereenvoudigd plan echte VM's moet uitrollen in één test-subscription, zonder extra VM's en zonder Azure Virtual Desktop, en daarna moet opruimen. Het is bedoeld voor de pipeline die nog moet komen en heeft bekende fouten (zie hieronder). |
| `src\Rise.EngineHost` | `rise-engine` draait de engine voor één examen op Azure (zie 'De engine-host'). |
| `tests` | De tests van deze onderdelen. |
| `src\Rise.App.*` en `tests\Rise.App.*` | De webapp rond de engine, in aanbouw en los van de engine gebouwd (eigen oplossing `Rise.App.sln`). Zie 'De app'. |
| `deploy` | Scripts voor de eenmalige installatie in Azure (`bootstrap`) en om objecten van RISE op te ruimen (`teardown`). De tests gebruiken nepversies van `az` en `gh` en vergelijken de opties van de aanroepen met de lokale help. Zie `deploy\README.md`. |

## Bekende fouten

De code heeft bekende fouten en beperkingen. Ze staan in `NOTES.md` (sectie 'Known errors') en in `NOTES-B2.md` (sectie 'Bekende fouten'). De open punten van de planner staan in `NOTES-PLANNER.md` onder 'Open points'. Lees de code daarom als een tussenstand van het werk.

Voer `rise-run` niet tegen Azure uit. De controle op de grens van twintig VM's telt VM-namen en niet de resources zelf. Het opruimen en het herstelrapport zijn nog niet betrouwbaar. Het programma dwingt zelf niet af dat het alleen in een pipeline draait. Zie ook `AGENTS.md`.

## Geen geheimen in de repository

In deze repository staan geen wachtwoorden, sleutels of echte ID's van subscriptions, tenants of clients. Pipelines die Azure gebruiken, melden zich volgens het ontwerp aan via OpenID Connect (OIDC), zonder opgeslagen wachtwoord. GitHub geeft de job een tijdelijk token. Een federated identity credential op de beheerde identiteit legt vast welke tokens Azure vertrouwt. De ID's die een pipeline nodig heeft, staan als secrets in een GitHub-environment. Bestanden met ID's worden tijdens een run gemaakt en nooit gecommit. In de testdata staan GUID's met nullen. Zie `AGENTS.md`.

## Bouwen en testen

Je hebt de .NET 10 SDK nodig. Voer de opdrachten uit in de map van `Rise.sln`. De workflow `ci.yml` doet hetzelfde bij pushes naar `main`, bij pull requests en als je hem handmatig start; hij gebruikt geen Azure.

```text
dotnet build -c Release
dotnet test -c Release
```

Een plan berekenen, zonder iets in Azure te maken:

```text
dotnet run --project src\Rise.Plan\Rise.Plan.csproj -c Release -- --exam samples\1000-two-regions\exam.json --pools samples\1000-two-regions\pools.json --params samples\1000-two-regions\params.json
```

Controles in GitHub, geen ervan raakt Azure. `codeql.yml` bouwt en scant de engine (`Rise.sln`) en de app (`Rise.App.sln`) bij pushes naar `main`, bij pull requests en elke week. `dependency-review.yml` weigert een pull request die een pakket met een bekende kwetsbaarheid van ernst gemiddeld of hoger toevoegt. Dependabot werkt de NuGet-pakketten en de GitHub Actions bij (`.github\dependabot.yml`) en zet pakketten uit dezelfde .NET-uitgave samen in één pull request. Geheimscan en push-beveiliging staan in de instellingen van de repository aan, en ook het privé melden van kwetsbaarheden: wie iets vindt, hoeft het niet in het openbaar te melden.

## De app

Rond de engine komt een webapp om examens te plannen, te volgen en te beheren. Er zijn vijf onderdelen: het Rooster (examens invoeren of importeren, zien wat actie vraagt, wat-als), Capaciteit (vraag tegen aanbod per uur, netwerken, netwerkverzoek, quotum), de Regiekamer (wat er nu gebeurt, de examenzaal met plekken, besluiten, toezicht per groep, een muurbeeld, een zakcockpit voor de telefoon en de examenmap), het Atelier (examenprofielen, imageversies met de akkoorden die ze nodig hebben, apps en licentieaantallen, de proefzitting en aanvragen) en Mijn examen (wat de student ziet: de toestand, de tijd, de plek, de knop om te verbinden en wat er gebeurt als zijn bureaublad vervangen wordt). Een versie aanvragen of goedkeuren in het Atelier bouwt nog geen image; dat doet de imagepijplijn. De app draait lokaal of als demo in Azure op een nagespeelde gegevensstroom en verzonnen voorbeeldgegevens (`src\Rise.App.Host.Dev\Fixtures`, `src\Rise.App.Demo`). Ze doet niets met je Azure-omgeving, gebruikt geen Azure SDK (de architectuurtest bewaakt dat), kent nog geen aanmelding met Entra (de host geeft een vaste ontwikkelaar met een rol) en schrijft niets naar de engine: wat je in de app doet, verandert alleen de voorbeeldgegevens in het geheugen.

| Map | Inhoud |
|---|---|
| `src\Rise.App.Contracts` | De afspraken met de engine en de browser: de feed van schemaversie 1 (met `schemas\engine-feed-v1.schema.json`, door een test vergeleken met de code) en de antwoorden van de API. De app leest de feed streng: een ontbrekend verplicht veld, een getal of een onbekende code waar een code hoort geeft "geen gegevens" in plaats van een gok. |
| `src\Rise.App.Domain` | De rekenkern zonder Azure: de agenda, de negens van de verwachtingsring, de statustaal, het bewijs in drie lagen en het tijdsbudget van een besluit. |
| `src\Rise.App.Api` | De eindpunten als gewone C#: beleid per eindpunt, snelheidsbegrenzing, beveiligingskoppen, ETag en de vertaling naar HTTP die beide hosts delen. |
| `src\Rise.App.Design` | Fluent UI Blazor-componenten van RISE: statuslabel, verwachtingsring, bewijspoort, capaciteitsweer, de leeftijd van een live waarde en de taalknop. Ook de taalbestanden (`Resources`) en de opmaak van datums en getallen per taal. |
| `src\Rise.App.Web` | De Blazor WebAssembly-app met de pagina's van de vijf onderdelen en de pagina Ontwerp. |
| `src\Rise.App.Demo` | De voorbeeldwereld achter beide hosts: verzonnen examens, plekken, netwerken, incidenten en imageversies, met vaste voorbeeldmomenten om elk scherm te bekijken. |
| `src\Rise.App.Host.Dev` | Alleen voor ontwikkeling: speelt de feed na, bedient de API en serveert de app op `http://127.0.0.1:5088`. Hij heeft een vaste ontwikkelaar en een kop om rollen te kiezen, dus nooit buiten je eigen machine bereikbaar maken. |
| `src\Rise.App.Host.Swa` | De host van de demo in Azure: de API als functions (isolated worker) van een Static Web App, op de voorbeeldwereld en met een vaste voorbeeldgebruiker. |

Bouwen, testen en starten. De workflow `app-ci.yml` doet de eerste drie stappen en meldt de grootte van de webapp in de samenvatting van de run; hij gebruikt geen Azure.

```text
dotnet build Rise.App.sln -c Release
dotnet test Rise.App.sln -c Release
dotnet format Rise.App.sln --verify-no-changes
dotnet run --project src\Rise.App.Host.Dev
```

Taal. De app spreekt Nederlands (de eerste taal) en Engels. Elke tekst staat onder een sleutel in `src\Rise.App.Design\Resources\Teksten_nl.resx` en `Teksten_en.resx`; een getal, tijd of naam in een zin komt als argument ({0}, {1}) en wordt eerst opgemaakt met `Opmaak` (komma of punt, tijden van 24 uur). De gekozen taal staat in de opslag van de browser (`rise.taal`) en geldt vanaf het starten van de pagina: de knop in de kop bewaart de keuze en laadt de pagina opnieuw. Zonder keuze geldt Nederlands. Kan de browser de keuze niet bewaren (de opslag is geblokkeerd), dan gaat de taal mee in het adres (`?taal=en`) en geldt ze voor die pagina. De contracten (de feed van de engine en de antwoorden van de API) dragen codes en namen, nooit tekst om te tonen. De eigen teksten van Fluent UI (zoals het label van de sluitknop van een melding) staan in `Fluent_nl.resx`. Tests bewaken dat de twee taalbestanden bij elkaar passen, dat elke sleutel gebruikt wordt en bestaat, dat een scherm geen vaste tekst heeft en dat een contract geen tekst draagt.

Wat nog niet af is:

- Een taal per instelling of per gebruiker (uit Entra) en woorden die een instelling zelf aanpast ("groep", "plek"). De taal volgt nu alleen de keuze in de browser.
- De engine publiceert de feed nog niet. Het schema is een voorstel aan de engine; zolang de engine het niet levert, speelt de ontwikkelhost een bestand na. Tijden in de feed dragen de offset van de organisatie; de app toont ze zoals ze zijn.
- De aanmelding met Entra, de opslag en schrijfacties naar de engine bestaan niet. De app heeft daarom geen enkel recht op je examenomgeving nodig.
- De grootte en de starttijd van de webapp zijn alleen op de ontwikkelmachine gemeten, via localhost. Het zijn geen beloftes voor productie.

### De demo in Azure

De workflow `app-demo.yml` (handmatig, alleen op `main`) zet de app op voorbeeldgegevens op een gratis Azure Static Web App in West Europe, met de API als meegeleverde functions. Er zijn geen vaste kosten en niets draait als niemand kijkt. De job zonder Azure test en bouwt; de Azure-job wacht op de goedkeuring in de environment `azure-proof`, maakt de resourcegroep `rg-rise-app-demo-we` en publiceert. Het openbare log toont geen adres: dat staat in de portal bij de statische web-app.

| Invoer | Keuze |
|---|---|
| `actie` | `uitrollen`, of `opruimen` (verwijdert de resourcegroep van de demo, alleen met de tag `rise-owner=rise`). |
| `toegang` | `alleen-genodigden` (standaard): alles, ook de API, vraagt de rol `rise_demo`. Nodig jezelf en anderen uit in de portal (Role management, provider GitHub, rol `rise_demo`; op Free hooguit 25 uitnodigingen). `openbaar`: iedereen met het adres. |

Wat anders is dan op de ontwikkelmachine:

- De voorbeeldgegevens staan in het geheugen van de functions. Een koude start of een tweede instantie begint opnieuw, dus wat je in de demo verandert kan verdwijnen.
- Iedereen is dezelfde voorbeeldgebruiker. De app-instellingen `Demo:Rollen` (standaard `Platformbeheerder,ApplicatieBeheerder,SecurityPrivacy,Examinator`; `-` is geen rol) en `Api:TijdreizenToegestaan` (standaard aan) stel je in de portal in.
- Het ontwerp van de app gaat uit van Flex Consumption met zone-redundantie. Voor de demo zijn het de gratis meegeleverde functions; de API zelf blijft dezelfde C#.

## Eisen in plaats van maten

Een mens geeft geen VM-maat, regio of zone op. Een mens geeft eisen (hoeveel VM's, hoeveel vCPU's en hoeveel geheugen per VM, wel of geen GPU) en wijst bestaande subnetten aan. De subnetten bepalen de regio's: de regio en het aantal gebruikte adressen haalt het verzamelscript uit het virtuele netwerk in Azure, een mens typt ze niet. `rise-plan --requirements` kiest dan zelf welke maten voldoen, in welke zones ze beschikbaar zijn, hoe de VM's over regio's, maten en zones worden verdeeld en hoeveel extra VM's nodig zijn voor de doelkans. Velden met een maat, regio of zone in de eisen worden geweigerd.

Ook de schijfcontroller (SCSI of NVMe) kiest een mens niet: die volgt uit het image. Het verzamelscript leest de eigenschappen van de aangewezen images (`-ImageReference`, een Marketplace-URN of het ID van een gallery-versie) uit Azure, en bewaart ze in `images.json` in de catalogusmap. Azure noemt de eigenschap `DiskControllerTypes` bij een Marketplace-image en de documentatie van een compute gallery `DiskControllerType`; `rise-plan` leest beide. Een image zonder die eigenschap kent alleen SCSI, zoals Azure er ook van uitgaat. Een image met alleen SCSI past bij maten met SCSI (v5 en ouder), een image met alleen NVMe bij maten met NVMe (de nieuwere series, zoals v6 en v7, hebben alleen NVMe), en een image met beide past bij alle maten. Een eigenschap van een gallery-definitie kan pas vanaf een latere versie gelden (`startsAtVersion`); voor een oudere versie laat het verzamelscript haar weg, zodat die versie niet als NVMe telt. Daarna geldt één regel: wat past, is een harde voorwaarde, en uit wat past kiest het plan de goedkoopste. Passen beide controllers bij een maat, dan vraagt RISE SCSI, de standaard van Azure. Wijst een mens meer images aan, dan is de volgorde de voorkeur: past meer dan één image bij een maat, dan wint het eerste. Het veld `imageSupportsNvme` in de eisen wordt geweigerd. Het plan noemt per toewijzing het image en de schijfcontroller (in de JSON `image` en `diskControllerType`). Een gallery-image staat alleen in de regio's waar zijn versie een afgeronde replica heeft. Daarom wijst een mens bij een gallery een exacte versie aan (geen `latest`), en leest het verzamelscript uit Azure in welke regio's die versie klaar is (`regions` in `images.json`). Een subnet in een andere regio doet niet mee, en het rapport zegt dat. Een Marketplace-image staat overal. MANA is geen filter: ondersteunt het besturingssysteem MANA niet, dan loopt de netwerkverbinding via de virtuele switch van de hypervisor ([Microsoft Learn, MANA overview](https://learn.microsoft.com/en-us/azure/virtual-network/accelerated-networking-mana-overview)). Alleen Windows 11 telt; Linux-images doen in dit project niet mee.

```text
dotnet run --project src\Rise.Plan\Rise.Plan.csproj -c Release -- --requirements samples\requirements-demo\requirements.json --subnets samples\requirements-demo\subnets.json --catalog-dir samples\requirements-demo\catalog
```

De Azure-gegevens staan in de catalogusmap: de regio en het aantal gebruikte adressen van de aangewezen subnetten, de intake van die subnetten (de staat van het subnet, zijn delegaties, het aantal eigen DNS-servers en het aantal peerings dat niet verbonden of niet in sync is; alleen aantallen en namen van diensten), de SKU-lijst met de restricties van het abonnement, de quota en de uurprijzen per regio, en (met `-ImageReference`) de schijfcontrollers van de aangewezen images. Het script `tools\Collect-AzureCatalog.ps1 -SubnetFile <bestand> -ImageReference <image> -OutputDirectory <map>` haalt ze op en leest alleen (alleen GET-aanvragen). Het leidt zelf af welke abonnementen en regio's nodig zijn. Het wist eerst wat een eerdere run in de map achterliet en schrijft naar een map buiten de repository, want de gegevens horen bij abonnementen. Het log toont een Marketplace-URN en nooit het ID van een gallery-image, want dat ID bevat een subscription. Tijdens het ophalen staat `incomplete.txt` in de map, en `rise-plan` weigert een map met dat bestand. In `collected.json` staat per abonnement en regio wat klaar is, en voor welke regio's de prijzen zijn opgehaald: `rise-plan` weigert wat daar niet in staat. Per subnet kan een mens `reservedAddresses` opgeven: adressen die ander werk binnenkort gebruikt en die nog niet in het gebruik zichtbaar zijn. De voorbeeldgegevens in `samples\requirements-demo` zijn verzonnen.

Wat de uitkomst betekent en wat niet:

- De uitkomst is een van vier: het plan haalt de doelkans, het plan past maar haalt de doelkans niet (of kost meer dan het plafond), het plan kan nog niet starten (bewijs of een gegeven ontbreekt), of het past niet binnen de grenzen. Een plan start alleen zonder besluit van een mens als het de doelkans haalt, geen gaten heeft en niet groter is dan wat een proef op schaal heeft laten zien (`canStartWithoutDecision` in de JSON).
- Subnetten zonder geslaagde proefstart, of met een uitgaand pad zonder complete envelop (alle drie de grenzen van het netwerkteam), doen alleen mee als de andere subnetten niet genoeg zijn. Dan kan het plan nog niet starten. Zijn de andere genoeg, dan staat in de bevindingen welke subnetten zijn weggelaten.
- De intake van een subnet is een lezing van wat Azure zegt, zonder VM. Staat het subnet niet op `Succeeded`, of is het gedelegeerd aan een dienst, dan doet het niet mee (`subnetNotReady` en `subnetDelegated` in de JSON). RISE sluit gedelegeerde subnetten uit voorzorg uit: het hangt van de dienst af of een VM daar mag. Eigen DNS-servers en peerings die niet verbonden of niet in sync zijn, geven een waarschuwing onder het subnet in het rapport, ook bij een subnet dat niet meedoet. De intake bewijst niets over routes, DNS-antwoorden of firewallregels: dat kan alleen een proefstart, en die bestaat nog niet. De rechten van RISE op het subnet en het beleid dat een VM of NIC weigert, worden niet gelezen. Een catalogus zonder intake (bijvoorbeeld van een oudere versie van het verzamelscript) blijft werken; het rapport zegt dan dat de intakegegevens ontbreken. Een intake waarin een veld ontbreekt, weigert `rise-plan`.
- Een subnet dat te klein is, krijgt een melding met de cijfers, zoals `te klein: 3 vrij, reserve 10, 0 bruikbaar`. Past het plan niet door een tekort aan adressen, dan staat onder "Advies" wat een mens kan doen: een extra subnet aanwijzen, of het netwerkteam een subnet laten vergroten. Liggen alle subnetten die meedoen in één regio, dan zegt het advies dat RISE niet kan uitwijken als Azure daar geen plek heeft, ook als het plan binnen de quota past. RISE maakt en vergroot zelf geen subnet.
- De verdeling vult de goedkoopste kandidaten eerst, binnen zachte bovengrenzen per regio (standaard 50 procent) en per maat (standaard 40 procent). De grenzen worden naar boven afgerond, zodat een klein plan niet meer regio's of maten nodig heeft dan er zijn. Kan een bovengrens niet worden aangehouden, dan staat dat in de bevindingen. De VM's van één maat in één subnet worden zo gelijk mogelijk over de zones verdeeld. Het plan toont zijn toewijzingen in de volgorde waarin RISE de VM's aanvraagt: de goedkoopste eerst (in de JSON de lijst `allocations`, in het rapport de tabel "Verdeling"). Goedkoop is de uurprijs gedeeld door de kans dat een aanvraag slaagt; zonder waarnemingen is dat de uurprijs.
- Het rapport geeft een onder- en bovengrens voor het maximum dat past. Zijn ze gelijk, dan is het exact. Anders staat er dat het niet exact vast te stellen is.
- De kans op genoeg VM's gaat uit van losse mislukkingen per regio en maat, met de aanname over uitval (prior) zolang er geen waarnemingen zijn. Het rapport zegt voor hoeveel gekozen combinaties dat zo is. Het uitvallen van een hele zone, maat of regio rekent het plan apart door; die tabel laat zien wat overblijft en of herstel binnen de quota past. Zonenummers kunnen per abonnement naar een andere fysieke zone wijzen: doen in een regio zones van meer dan één abonnement mee, ook zonder VM's, dan rekent de zonetabel met het slechtste geval.
- Het kleinste totaal dat de doelkans haalt, zoekt het plan door elk totaal tot 400 extra VM's na te lopen. Is er meer nodig, dan zoekt het in groeiende stappen en kan het een kleiner totaal missen: het resultaat is dan het beste dat gevonden is.
- Het ontwerp rekent met ongeveer 1.000 VM's per regio en imageversie (instelling `maxVmsPerRegionAndImage`). Dat is een planningsgetal en geen gemeten grens van Azure. Staan er meer VM's in een regio, dan zegt een bevinding dat meer tranches of extra imageversies nodig zijn; het plan wordt niet geweigerd.
- De prijs is het Linux-tarief (aanname: Windows 11 op AVD wordt zo gefactureerd) met het Windows-tarief als voorzichtige schatting. Welke GPU-families AVD ondersteunt, welk deel van een GPU een maat geeft en hoe een maatnaam de serieversie en de processorleverancier toont, staan als gegevens met een datum en bron in `SizeClassification`. De serieversie (`_v5`) is niet de generatie van de processor: een serie kan op meer generaties draaien.
- Een maat waarvan alle zones voor het abonnement dicht zijn, telt niet mee. Of zo'n maat regionaal werkt, moet een aparte toets laten zien, en die toets bestaat nog niet.
- Het bewijs per subnet (`proof`) is nu een invoer. De koppeling met een register met tijdstip, subnet en imageversie is nog niet gebouwd.
- Van de envelop gebruikt het plan nu alleen het aantal gelijktijdige VM's als grens. De twee tempogrenzen zijn vereist als feit, maar nog niet gebruikt: ze horen bij de planning van de tranches, die nog niet bestaat.
- Dit onderdeel is nog niet gekoppeld aan de engine, de fallback ladder en de reconciler. Er is nog geen proef op schaal: elk plan krijgt daarom de bevinding dat het niet bewezen is op die schaal.

Een scenario simuleren, of de fuzz-test draaien:

```text
dotnet run --project src\Rise.Sim\Rise.Sim.csproj -c Release -- --scenario healthy --seeds 5
dotnet run --project src\Rise.Sim\Rise.Sim.csproj -c Release -- --fuzz --seeds 200
```

## De engine-host

`rise-engine` (`src\Rise.EngineHost`) draait de engine voor één examen. Hij leest dezelfde invoer als `rise-plan --requirements` (eisen, aangewezen subnetten en catalogus) en een configuratiebestand. Hij vraagt de capaciteit op, maakt het plan, sluit het netwerk (als er een centrale firewall in de configuratie staat, zie hieronder), zet de AVD-objecten klaar, maakt de VM's met extra VM's en voert in elke VM de stappen uit (Entra-join, eerste start, herstart, afdwingen en registreren). Is het plan niet uitvoerbaar of niet vrijgegeven, dan maakt hij niets. Hij stopt als er genoeg sessiehosts klaar zijn en geen plek meer in herstel is, of op de deadline, en schrijft een rapport.

```text
dotnet run --project src\Rise.EngineHost\Rise.EngineHost.csproj -c Release -- --config <bestand> [--action rollout|check|cleanup|cleanup-check] [--events <bestand>] [--report <bestand>] [--force]
```

Met `--action check` controleert hij het netwerk, vraagt hij de capaciteit op en maakt hij het plan, en verandert hij niets. De uitkomst is dan `Checked`. `cleanup` en `cleanup-check` ruimen een examen op, zie [Opruimen](#opruimen).

Hij meldt zich aan met het token in `RISE_ARM_ACCESS_TOKEN`, of anders met de aanmelding van de machine (zoals Azure CLI of een managed identity). Net als `rise-run` draai je hem niet vanaf een werkplek tegen Azure.

Het configuratiebestand (JSON, onbekende velden worden geweigerd, paden gelden vanaf de map van het bestand):

| Veld | Betekenis |
|---|---|
| `examId` | Naam van de run, 1 tot 40 letters, cijfers of `-`. Computernamen volgen hieruit, dus elke run in dezelfde Entra-tenant krijgt een nieuwe. |
| `requirements`, `subnets`, `catalog`, `evidence` | De invoer van de planner. `images.json` in de catalogus noemt precies één versie van een RISE-examenimage uit een compute gallery; de stappen in de VM hebben dat image nodig. |
| `profileFile` | Het examenprofiel dat het image bij de eerste start toepast. |
| `tenantId`, `owner`, `deleteAfter` | De Entra-tenant van de VM's en de tags `owner` en `delete-after` (UTC). |
| `maxVms` | De harde bovengrens aan VM's die de run tegelijk heeft. Een VM telt mee tot Azure het verwijderen bevestigt, dus vervangingen kunnen na verwijderen weer. |
| `avd` | `resourceGroup` en `location` (metadata) van de AVD-objecten, en optioneel `subscriptionId`, `hostPool`, `applicationGroup`, `workspace` en `redirection`. Alle omleidingen (klembord, schijven, printers, enzovoort) staan uit. |
| `firewall` | Optioneel: de centrale Azure Firewall die het internet van de examensubnetten beperkt. `policyId` (resource-ID van het firewallbeleid in de hub), `egressManifest` (het bestand `image/egress/<versie>.json` van de imageversie; met `{version}` in het pad, zoals `image/egress/{version}.json`, kiest de motor zelf het manifest van de imageversie uit de catalogus), `priorityFrom` en `priorityTo` (1000 tot 1999: de prioriteiten van de regelgroepen van RISE), `acceptedRules` (andere regelverzamelingen, als `groep/verzameling`, die examenverkeer mogen toestaan), `allowedDirectServiceTags` (servicetags die buiten de firewall om mogen; standaard alleen `WindowsVirtualDesktop`) en `onOpenSubnet` (`excludeRegion` = alleen in de andere regio's starten; `refuse` = niets starten). Zonder dit veld beperkt RISE het internet niet. |
| `cleanup` | Optioneel, voor het opruimen: `removeHostsWithSessions` (false; `--force` zet het voor één run aan), `parallelism` (10: zoveel verwijderingen tegelijk), `attempts` (4: zoveel ronden), `retryDelaySeconds` (60; langer als Azure dat vraagt), `removeAvdObjects` (true) en `removeFirewallRules` (true). |
| Overige | `vmResourceGroups`, `deadlineMinutes` (45), `leadTimeMinutes` (25: hoe lang één VM nodig heeft tot hij klaar is), `rolloutStart` (`now` = meteen; `planned` = pas op de geplande start), `startWhenLate` (true: ook starten als er minder tijd is dan `leadTimeMinutes`), `belowTargetAction` (`warn` = starten met een waarschuwing als de slaagkans onder het doel ligt; `block` = niets maken), `diskGiB` (128), `batchSizeFraction` (1), `waitForReserves` (true: wacht ook op de reserves), `recoverDegradedHosts` (true: valt een klare host even weg, bijvoorbeeld door een gemiste heartbeat, en komt hij terug, dan is hij weer klaar; false: vervangen), `degradedMinutes` (10: zo lang mag een klare host weg zijn voordat hij wordt vervangen), `keepAvailableHosts` (true: meldt AVD een klare host als goed, dan blijft hij klaar, ook als een VM-bewerking is mislukt of nog loopt; false: zo'n VM telt als mislukt), `keepHostsWithSessions` (true: zitten er gebruikers op een host die wordt vervangen, dan blijft hij staan en krijgt een mens een melding; false: toch vervangen), `replaceUnknownFailures` (true: mislukt een VM om een reden die RISE niet kent, dan krijgt de plek een nieuwe VM in een andere maat, zone of regio en krijgt een mens een melding; false: alleen de melding), `rolloutAttemptFactor` (1,25: zoveel VM-aanvragen mag de engine doen als veelvoud van het aantal geplande VM's, reserves en geweigerde aanvragen meegeteld), `hostReplacementMinutes` (30), `hostSteps` (tijdslimieten), `avdReadiness` (`acceptNeedsAssistance`, standaard uit; `maximumHeartbeatAgeMinutes`, standaard leeg: de engine volgt de status die AVD meldt), `waveStop` (aan) en `loop` (een tik per 10 seconden). |

Het programma maakt geen resourcegroepen of netwerken: die moeten er zijn, en elk subnet heeft een uitgaand pad nodig. Zonder `firewall` in de configuratie raakt het het uitgaande verkeer niet aan; met `firewall` schrijft het per examen één regelgroep in het firewallbeleid. Het verwijdert nooit een resourcegroep, weigert een VM als er al `maxVms` VM's bestaan en weigert voor VM's en AVD-objecten een andere subscription dan die van de subnetten en de AVD-objecten. De uitkomst is `Ready` of `Checked` (afsluitcode 0), `NotReady` of `NotFeasible` (2), `Aborted` (1), een fout in de configuratie (3) of `Cancelled` (130). Het rapport noemt geen subscription- of tenant-ID's; het bestand met gebeurtenissen kan wel resource-ID's bevatten, dus publiceer dat niet ongefilterd.

Wat nog niet kan:

- De toestand staat alleen in het geheugen. Stopt het proces, dan weet een nieuwe run niets van de oude VM's. Ruim ze op met `--action cleanup`.
- Na een run blijven de klare VM's en de regelgroep in de firewall staan tot je opruimt; niets doet dat vanzelf op een tijdstip.
- Studenten krijgen nog geen recht op de app-groep; daarvoor is een recht nodig om rollen toe te wijzen.

### Opruimen

```text
dotnet run --project src\Rise.EngineHost\Rise.EngineHost.csproj -c Release -- --config <bestand> --action cleanup [--force] [--report <bestand>]
```

`cleanup` verwijdert wat er van het examen in Azure staat, ook na een afgebroken run. Hij kijkt in de resourcegroepen van de examen-VM's (uit het subnetbestand) en in de host pool van het examen. Van het examen zijn: VM's en netwerkkaarten met de tags `purpose=rise-proof` en `rise-exam=<examId>`, de OS-schijven van die VM's of met de naam van het examen, en de session hosts van die VM's of met een computernaam van het examen. Het gaat zo:

1. Hij trekt het registratietoken in.
2. Hij verwijdert session hosts, dan VM's, netwerkkaarten en schijven, en herhaalt dat tot er niets meer is (hoogstens `attempts` keer).
3. Is er geen host of VM meer, dan verwijdert hij de workspace, de app-groep en de host pool.
4. Is er geen VM meer, dan verwijdert hij de regelgroep van het examen in de firewall.

Een host met een sessie van een student blijft staan, met zijn VM. Vindt hij de host pool niet, dan blijven alle VM's staan, omdat de sessies niet te zien zijn. `--force` verwijdert die ook. Een VM of netwerkkaart met de naam van het examen maar zonder de tags raakt hij niet aan. Een resourcegroep verwijdert hij nooit. `cleanup-check` kijkt alleen.

De uitkomst is `Clean` (0), `Found` bij `cleanup-check` of `NotClean` (2), `Aborted` (1, als hij niet kan lezen), een fout in de configuratie (3) of `Cancelled` (130). Het rapport telt wat is verwijderd, wat over is en waarom, en noemt de computernamen van het examen. Daarmee zijn de Entra-apparaten te vinden; die verwijdert een mens. Een subnet dat sinds de run uit het subnetbestand is gehaald, ziet hij niet.

### Het internet beperken (centrale firewall)

Met `firewall` in de configuratie mogen de VM's van een examen alleen naar wat het examen nodig heeft: de sites en `network.endpoints` uit het examenprofiel, plus wat het image zelf nodig heeft (`egressManifest`). Het gaat zo:

1. Eerst leest hij het netwerk, zonder iets te wijzigen. Een regio waarvan een subnet niet dicht genoeg is, doet niet mee. Blijft er niets over, of staat `onOpenSubnet` op `refuse`, dan is de uitkomst `NotFeasible`. Is het netwerk niet te lezen, dan `Aborted`.
2. Nadat het plan is vrijgegeven, en vóór de eerste VM, schrijft hij één regelgroep `rise-exam-…` in het firewallbeleid, voor alle subnetten van de run.

Elk examensubnet moet hieraan voldoen:

- alleen IPv4, zonder service endpoints en zonder eigen DNS-servers;
- een NSG die uitgaand verkeer naar privéadressen (10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 en 100.64.0.0/10) weigert, zonder eerdere regel die dat toestaat. Inkomend verkeer uit het virtuele netwerk hoort hij ook te weigeren; doet hij dat niet, dan krijg je een waarschuwing;
- een routetabel met BGP-propagatie uit en 0.0.0.0/0 naar het privéadres van de firewall. Andere routes gaan naar privéadressen, naar `None` of naar de firewall; alleen de servicetags van `allowedDirectServiceTags` mogen rechtstreeks het internet op;
- in het beleid geen regelverzameling van een ander die verkeer van het subnet toestaat, behalve die uit `acceptedRules`.

De identiteit van de engine heeft leesrechten nodig op de examensubnetten, hun virtuele netwerken, NSG's en routetabellen, op het firewallbeleid, de firewall en de IP-groepen, en schrijfrechten op de regelgroepen van het beleid. Die rechten geeft een mens; de engine wijst geen rollen toe.

### Het examennetwerk

`deploy\network` maakt per regio een NSG en een virtueel netwerk met één subnet voor de examen-VM's. Routes, peering en NAT maakt het niet: die regelt Azure Virtual Network Manager (AVNM). Uitrollen gaat met de pipeline `exam-network`; hoe, staat in `deploy\README.md`. Zet de resource-ID's van de subnetten (`az network vnet subnet show --query id -o tsv`) in het subnetbestand van de engine, allemaal met hetzelfde `egressPath`, omdat ze dezelfde firewall delen.

## Proeven in Azure

Voor uitrol en proeven van dit project in Azure wordt een pipeline gebruikt, na goedkeuring van de eigenaar. De pipelines voor proeven zijn `proof-vm-creation.yml`, `proof-engine-host.yml` en `proof-image-regions.yml`; elk start alleen na goedkeuring van de eigenaar in de environment `azure-proof`. Een werkplek rolt niets uit: ook `rise-run` draait niet vanaf een werkplek tegen Azure (zie `AGENTS.md`). Er zijn twee uitzonderingen. De eerste is de eenmalige installatie, die mag met `az` aanmaken en wijzigen, alleen op opdracht van de eigenaar. De tweede is het verwijderen met `az`: dat mag alleen met het verwijderscript en alleen van objecten die het als van RISE herkent. Het script begint met een dry run. Die toont het plan en wijzigt niets in Azure of GitHub (zie `deploy\README.md`). Met `az` mag verder alleen worden gelezen. De eigenaar hoeft de installatie of een proef niet zelf uit te voeren. VM's komen in de regio's van de subnetten die een mens aanwijst, en alleen in een regio waar de image is gerepliceerd. Geen regio is vooraf uitgesloten, ook North Europe niet: is daar geen capaciteit, dan blijkt dat uit het antwoord van Azure op een aanvraag. Volgens het ontwerp geeft een mens aan waar de AVD-objecten komen. Het beleid in de test-subscription is een vangnet met een eigen lijst van regio's (zie `deploy\README.md`). Dit is een openbare tussenstand om te lezen, om een plan te berekenen en om te simuleren.

`rise-run` is het proefprogramma dat in die pipeline moet draaien, nadat de bekende fouten zijn hersteld. Het maakt echte resources aan en kost geld. Het leest de toegestane subscriptions uit `allowed-subscriptions.json` naast het programma en weigert elke andere subscription; in de repository staat daar alleen een GUID met nullen. Het telt per run hoogstens 20 VM-namen; dat is geen harde grens op resources. Met `--dry-run` rekent het alleen en maakt het niets aan. Na afloop probeert het de proefresources op te ruimen, maar dat opruimen en het herstelrapport (`cleanup-needed.txt`) zijn nog niet betrouwbaar. Voorbeelden van instellingen staan in `src\Rise.Runner\example-*.json`.
