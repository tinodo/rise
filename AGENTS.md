# Werkafspraken voor deze repository

Deze afspraken gelden voor iedereen die aan RISE werkt, mensen en AI-assistenten.

## Azure

- Voer uitrol en proeven van dit project in Azure alleen uit via een pipeline (een workflow in `.github/workflows`), na goedkeuring van de eigenaar. De workflow voor proeven is `proof-vm-creation.yml` (proef P-15): een mens start hem met "Run workflow" op `main`. Vanaf een werkplek maak of wijzig je niets in Azure, dus ook niet met `az`, `rise-run` of een script. Er zijn twee uitzonderingen. De eerste is de eenmalige installatie (`deploy/bootstrap`), alleen op uitdrukkelijke opdracht van de eigenaar. De installatie maakt waar nodig de GitHub-environment, de identiteiten, de rollen en de roltoewijzingen aan. Ze plaatst ook de locks en maakt het smalle beleid aan. Bereikt zij de secretstap, dan stelt ze de GitHub-secrets opnieuw in, ook als ze al bestaan. Locks zijn beveiligingen die wijzigen of verwijderen tegenhouden. De installatie registreert ook resource providers (de Azure-onderdelen die soorten resources beheren). Bij een subscription dat een andere tenant via Azure Lighthouse beheert, krijgt een roltoewijzing voor een identiteit van de eigen tenant de eigenschap `delegatedManagedIdentityResourceId`. Zo'n toewijzing is vanuit de beherende tenant niet terug te lezen (zie `deploy/README.md`, Lighthouse). De tweede uitzondering is het verwijderen met het verwijderscript, hieronder.
- Een workflow die Azure gebruikt, meldt zich aan via OpenID Connect (OIDC), zonder opgeslagen wachtwoord. De Azure-job start pas na goedkeuring van de eigenaar in een GitHub-environment. Voor proeven is dat `azure-proof`. Die environment laat alleen deployments vanaf de branch `main` toe. Elke workflow met een Azure-job gebruikt `concurrency` met `cancel-in-progress: false`: een run onderbreekt een andere run nooit. Het quotum geldt per regio (het subscription heeft 20 vCPU per regio), dus twee runs mogen tegelijk werken zolang ze in verschillende regio's werken. De image-workflows gebruiken de wachtrij `rise-azure` en werken in de regio's van `image/config`. De proef-workflow van de engine draait in de wachtrij `rise-azure-engine` en blijft uit die regio's: de controle vóór de goedkeuring weigert ze. Wie ze toch nodig heeft, bijvoorbeeld voor een proef met het image zelf, zet `include_image_regions` aan; de run wacht dan in `rise-azure` en werkt nooit tegelijk met een image-run. Een run schrijft zijn VM's en geschatte kosten, zonder ID's, in de samenvatting van de run.
- Een gallery-image van RISE sluit zijn firewall en past zijn lockdown alleen toe als de VM een RISE-profiel in zijn `userData` heeft (`image/payload/scripts/first-boot.ps1`): zonder profiel eindigt de eerste start met `profile-missing` en blijft de firewall open. Noem een firewall nooit dicht zonder dat de proef de eerste start (`C:\RISE\state\first-boot.json`) en `Get-NetFirewallProfile` heeft gemeten. De proef geeft daarom bij een gallery-image elke VM een profiel mee (invoer `rise_profile`, standaard aan) en slaagt met AVD alleen als de lockdown bij elke host is toegepast (`deploy/README.md`, proef P-16).
- Met `az` mag je lezen. Verwijderen mag alleen met `deploy/teardown/Remove-RiseAzure.ps1` en alleen van objecten die dat script als van RISE herkent, om fouten te herstellen en om opnieuw bij nul te beginnen. Die herkenning bewijst niet altijd van wie een object is. Voer daarom eerst een dry run uit en lees het plan. De dry run wijzigt niets in Azure of GitHub en toont de hash van het plan, wat het script zou verwijderen, wat het overslaat en wat het niet kan controleren. Verwijderen vraagt daarna `-Execute` en die hash. Het script slaat groepen en locks over die het niet als van RISE herkent. Een gemengde groep verwijdert het nooit als groep. Resource providers blijven geregistreerd. Zonder Graph-token blijft Entra ongeverifieerd. Het script is nog niet met `-Execute` uitgevoerd en is daar niet voor vrijgegeven. De open punten staan in `deploy/README.md`.
- Gebruik nooit `az account set`: die opdracht verandert welke subscription standaard actief is in de gedeelde inlogstand van de machine. Een standaard-subscription kan van een ander project zijn. Geef daarom bij elke aanroep van `az` voor een resource `--subscription` mee. Alleen de aanvraag van een Graph-token voor de directory-tenant gebruikt `--tenant` en geen `--subscription`. Gebruik ook `az login` niet vanuit de scripts.
- Regio's staan niet vast in de code of in een lijst. Een mens wijst bestaande subnetten aan, en die bepalen in welke regio's RISE VM's mag aanmaken. De maten en de zones kiest RISE zelf uit de gegevens die Azure voor het abonnement geeft (SKU-lijst, restricties, quota en prijzen). Geen regio wordt vooraf uitgesloten, ook North Europe niet: is daar geen capaciteit, dan blijkt dat uit het antwoord van Azure op een echte aanvraag. Een VM komt alleen in een regio waar het image is gerepliceerd (bij een gallery-image leest het plan dat uit de versie), en een subnet telt pas mee na een geslaagde proefstart (canary). Volgens het ontwerp geeft een mens ook aan waar de AVD-objecten komen, zonder standaardwaarde. Microsoft kan de gegevens van AVD zelf intern kopiëren naar een gepaarde regio. Dat is geen uitrol van RISE. Een VM-maat, regio of zone hoort niet in de eisen: `rise-plan --requirements` weigert die velden. Dat geldt ook voor de schijfcontroller (SCSI of NVMe): die volgt uit het image. Het verzamelscript leest de eigenschappen van de aangewezen images (`-ImageReference`) en `rise-plan` kiest daaruit welke maten passen. Wat past is een harde voorwaarde, en daaruit kiest RISE de goedkoopste. Alleen Windows 11 telt. MANA is geen filter.
- De eigenaar voert geen proeven met de hand uit. Proeven gaan via een pipeline. De eenmalige installatie en het verwijderen met `az` zijn de uitzonderingen.
- Een Azure-proef maakt in totaal hoogstens 20 VM's aan, de build-, vergelijkings-, test- en vervangende VM's meegeteld. Normale aanmaak blijft binnen het quotum van de regio en de VM-familie. Het project vraagt nooit een quotaverhoging aan. Voor alle proeven samen geldt een plafond van 100 USD. Twee proeven doen bewust een aanvraag die Azure moet weigeren. Proef P-13 vraagt een getagde VM aan in een regio buiten de regiolijst van het beleid (bijvoorbeeld in de VS), die het locatiebeleid hoort te weigeren. Proef P-14 doet twee aanvragen: een VM-maat die Azure in de gekozen zone niet aanbiedt, en een aanvraag boven het quotum. Er hoort geen VM te ontstaan. Ontstaat er toch een VM, dan stopt de proef, telt die VM mee en ruimt de pipeline hem op. De controle in de huidige code telt alleen VM-namen en is daarom nog geen harde grens (zie de README). Proef P-15 (`proof-vm-creation.yml`) maakt Windows 11-VM's uit eisen en blijft binnen die grenzen: hoogstens 20 VM's en een voorzichtig geraamde prijs van 8 USD voor alle plannen samen. Proef P-16 (dezelfde workflow, invoer `avd`) maakt van enkele van die VM's hosts van een AVD-host pool, in de regio die een mens aanwijst (`avd_region`, geen standaard). Dat vraagt geen extra VM's, wel per regio van een host een NAT-gateway met een IP-adres, en het laat per host een apparaat-object in Microsoft Entra achter dat de pipeline niet kan verwijderen (geen Graph-rechten; zie `deploy/README.md`).

## Geheimen en ID's

- Geen geheimen, wachtwoorden of sleutels in de repository.
- De publicatiescan blokkeert een toekenning aan een naam als `password`, ook als de waarde een variabele is en ook als de toekenning in een hashtable staat. Geef een wachtwoord daarom als parameter door (`-Password $Password`) en schrijf het woord niet vlak voor een gelijkteken.
- Geen echte subscription-, tenant-, client- of request-ID's en geen persoonlijke paden of adressen. In de testdata staan GUID's met nullen, zoals `00000000-0000-0000-0000-000000000101`.
- Logs en artifacts van een publieke repository kan iedereen lezen. Een pipeline houdt ID's uit de logs en uploadt alleen rapporten waaruit ID's en andere gevoelige gegevens zijn verwijderd.

## Code

- In `Rise.Core` zijn de planner en de beslislogica zuiver: dezelfde invoer geeft dezelfde uitkomst, zonder neveneffecten. Alles wat iets buiten de eigen opslag doet, zit achter een interface (zie `PORTS.md`). `TickRunner` voert die neveneffecten alleen via interfaces uit.
- Bouwen en testen met de .NET 10 SDK, taalversie C# 14. Waarschuwingen zijn fouten.

```text
dotnet build Rise.sln -c Release
dotnet test Rise.sln -c Release
dotnet format Rise.sln --verify-no-changes
```

## Controles in GitHub

- `codeql.yml` bouwt en scant `Rise.sln` en `Rise.App.sln`. Komt er een derde oplossing bij, zet haar dan ook in die workflow, anders blijft haar code buiten de scan.
- `dependency-review.yml` weigert een pull request die een pakket met een bekende kwetsbaarheid van ernst gemiddeld of hoger toevoegt. Dependabot (`.github/dependabot.yml`) groepeert pakketten uit dezelfde .NET-uitgave in één pull request; het doelframework blijft net10.0 tot de eigenaar anders besluit.
- Zet Copilot code review niet automatisch aan (geen ruleset): elke review verbruikt AI-credits van de maker van de pull request, ook in een publieke repository.
- Privé melden van kwetsbaarheden staat aan (instelling van de repository): wie iets vindt, hoeft het niet in het openbaar te melden. Behandel zo'n melding nooit in een openbare issue of pull request.

## App

- De app staat in `src\Rise.App.*` en `tests\Rise.App.*`, met een eigen oplossing: `Rise.App.sln`. Ze maakt, wijzigt en verwijdert niets in Azure en gebruikt geen Azure SDK. De architectuurtest (`tests\Rise.App.Architecture.Tests`) bewaakt de lagen en dat de engine en de app elkaar niet als code kennen: ze praten via een gegevensstroom en opdrachten.
- `Rise.App.Host.Dev` is alleen voor je eigen machine: hij geeft een vaste ontwikkelaar en laat een kop de rollen kiezen. Zet hem nooit in een omgeving die een ander kan bereiken.
- De app heeft een eigen workflow, `app-ci.yml`, die Azure nooit raakt.
- Zet nooit vaste tekst in een scherm of in een contract. Teksten staan in `src\Rise.App.Design\Resources\Teksten_nl.resx` (de eerste taal) en `Teksten_en.resx`, onder dezelfde sleutel en met dezelfde plaatsen {0}, {1}; getallen, tijden en namen geef je als argument mee, opgemaakt met `Opmaak`. De feed en de antwoorden van de API dragen codes (enums) en namen, geen zinnen: de app kiest de woorden. Een nieuwe waarde van zo'n enum vraagt een sleutel in beide bestanden (`{Enum}_{Waarde}`). Een enum is in JSON altijd tekst. De feed van de engine wordt streng gelezen (`RiseJson.FeedOpties`): een code die de engine mag sturen en die de app nog niet kent is een wijziging van het contract (nieuwe waarde in de enum, schema bijgewerkt, sleutels in beide talen), anders toont de app "geen gegevens". Tests bewaken dit; ze noemen wat ontbreekt.
- Een nieuwe versie van Fluent UI met nieuwe teksten laat de test `Elke_tekst_van_fluent_heeft_een_nederlandse_vertaling_en_er_staat_niets_in_wat_fluent_niet_kent` falen. Vul dan `Fluent_nl.resx` aan.
- Het schema van de feed (`src\Rise.App.Contracts\schemas\engine-feed-v1.schema.json`) komt uit de code. Wijzig je het contract, voer dan de test `Het_schema_in_de_repository_is_het_schema_van_de_code` uit met `RISE_SCHEMA_SCHRIJVEN=1` en lees de diff.

```text
dotnet build Rise.App.sln -c Release
dotnet test Rise.App.sln -c Release
dotnet format Rise.App.sln --verify-no-changes
```

## Image

- De map `image/` heeft een eigen eigenaar, de image-sessie, en eigen werkafspraken in `image/AGENTS.md`. Wijzig daar niets zonder overleg; vraag het aan met een bericht.
- De workflows van het image heten `image-ci.yml`, `image-live-tests.yml` en `image-build.yml`. Alleen `image-build.yml` raakt Azure. Hij gebruikt dezelfde environment `azure-proof` en de wachtrij `rise-azure`. De proef-workflow van de engine deelt die wachtrij alleen als hij de regio's van het image meeneemt (`include_image_regions`); anders draaien beide tegelijk, in verschillende regio's.

## Documentatie

- Gewoon, correct Nederlands en korte zinnen. Engelse vaktermen blijven Engels (engine, pool, failover, tag, queue, subscription, resource group, host pool, logs, replica).
- Schrijf alleen wat klopt. Wat niet gemeten of niet bewezen is, staat erbij als aanname of als open punt.
