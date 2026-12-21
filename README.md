# RISE

Reliable Infrastructure for Scalable Examinations. RISE is de voorlopige naam van een product dat nog in ontwerp is. Het moet een platform worden waarmee universiteiten, hogescholen en mogelijk andere onderwijsinstellingen digitale examens kunnen organiseren en uitvoeren, in geïsoleerde, tijdelijke examenomgevingen op Azure Virtual Desktop (AVD).

De documentatie staat op https://tinodo.github.io/rise/. De bestanden ervan staan in de map `docs`.

Licentie: MIT.

## Stand van het project

Er is nog geen werkend product. De engine is de basis van RISE. Hij moet de VM's voor een examen klaarzetten, controleren en daarna opruimen. Volgens het ontwerp gebruikt de engine geen capacity reservations. Hij plant vooraf, maakt extra VM's en wijkt uit naar andere VM-maten, zones, regio's en subscriptions.

Deze repository bevat de documentatie en de eerste onderdelen van de engine als code (C# op .NET 10). Die code is experimenteel en niet af. Nog niet aanwezig zijn opslag van de toestand buiten het geheugen, de koppeling met Azure Virtual Desktop, de Function-app voor de engine en de voorzieningen voor standby en failover. Ook ontbreken het sjabloon met de knop "Deploy to Azure", de pipeline voor proeven in Azure en de applicatie rond de engine. Wel staan er scripts in `deploy` voor de eenmalige installatie in Azure en om op te ruimen wat het script als van RISE herkent. Het verwijderscript is bedoeld om zoveel mogelijk weg te halen, maar het garandeert geen volledige reset: resource providers blijven geregistreerd, een gemengde groep blijft staan en Entra vraagt aparte toegang. De scripts hebben tests met nepversies van `az` en `gh`. Die tonen geen werking in Azure aan. De scripts zijn nog niet met `-Execute` in Azure uitgevoerd. Een geslaagde dry run van het verwijderscript tegen een echt subscription is vastgelegd. De dry run gebruikte alleen leesaanroepen. Eerdere pogingen brachten een fout aan het licht die de tests met nepversies niet toonden. Het verwijderscript is niet vrijgegeven voor `-Execute`: de open punten staan in `deploy\README.md`.

## Wat er in de code staat

| Map | Inhoud |
|---|---|
| `src\Rise.Core` | Het rekenwerk en de beslislogica: het aantal extra VM's, de verdeling over pools (combinaties van subscription, regio, zone en VM-maat) en de logica voor één examen en de plekken daarvan. De fallback ladder beschrijft de alternatieven bij een mislukte poging. De governor begrenst het tempo van de aanvragen. De reconciler vergelijkt het plan met de actuele toestand. Elke koppeling met de buitenwereld zit achter een interface; zie `PORTS.md`. |
| `src\Rise.Plan` | `rise-plan` berekent een plan uit JSON-bestanden en maakt niets aan in Azure. Voorbeelden staan in `samples`. |
| `src\Rise.Simulation` en `src\Rise.Sim` | `rise-sim` simuleert Azure met een virtuele klok en scenario's. Het bevat ook een fuzz-test die storingen, trage antwoorden en crashes van de engine nabootst. |
| `src\Rise.Azure` en `src\Rise.Runner` | Adapters voor Azure Resource Manager. `rise-run` is een proefprogramma dat met een vereenvoudigd plan echte VM's moet uitrollen in één test-subscription, zonder extra VM's en zonder Azure Virtual Desktop, en daarna moet opruimen. Het is bedoeld voor de pipeline die nog moet komen en heeft bekende fouten (zie hieronder). |
| `tests` | De tests van deze onderdelen. |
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

Een scenario simuleren, of de fuzz-test draaien:

```text
dotnet run --project src\Rise.Sim\Rise.Sim.csproj -c Release -- --scenario healthy --seeds 5
dotnet run --project src\Rise.Sim\Rise.Sim.csproj -c Release -- --fuzz --seeds 200
```

## Proeven in Azure

Voor uitrol en proeven van dit project in Azure wordt een pipeline gebruikt, na goedkeuring van de eigenaar. De pipeline voor proeven bestaat nog niet. Een werkplek rolt niets uit: ook `rise-run` draait niet vanaf een werkplek tegen Azure (zie `AGENTS.md`). Er zijn twee uitzonderingen. De eerste is de eenmalige installatie, die mag met `az` aanmaken en wijzigen, alleen op opdracht van de eigenaar. De tweede is het verwijderen met `az`: dat mag alleen met het verwijderscript en alleen van objecten die het als van RISE herkent. Het script begint met een dry run. Die toont het plan en wijzigt niets in Azure of GitHub (zie `deploy\README.md`). Met `az` mag verder alleen worden gelezen. De eigenaar hoeft de installatie of een proef niet zelf uit te voeren. VM's komen in West Europe en Sweden Central, en alleen in een regio waar de image is gerepliceerd. Germany West Central komt erbij zodra daar een replica en een test-VM zijn bewezen. AVD-objecten staan alleen in West Europe. North Europe wordt niet gebruikt. Dit is dus een openbare tussenstand om te lezen, om een plan te berekenen en om te simuleren.

`rise-run` is het proefprogramma dat in die pipeline moet draaien, nadat de bekende fouten zijn hersteld. Het maakt echte resources aan en kost geld. Het leest de toegestane subscriptions uit `allowed-subscriptions.json` naast het programma en weigert elke andere subscription; in de repository staat daar alleen een GUID met nullen. Het telt per run hoogstens 20 VM-namen; dat is geen harde grens op resources. Met `--dry-run` rekent het alleen en maakt het niets aan. Na afloop probeert het de proefresources op te ruimen, maar dat opruimen en het herstelrapport (`cleanup-needed.txt`) zijn nog niet betrouwbaar. Voorbeelden van instellingen staan in `src\Rise.Runner\example-*.json`.
