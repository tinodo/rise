# Azure-scripts voor RISE

Deze map bevat drie scripts, twee gedeelde modules en tests. De scripts gebruiken PowerShell 7, `az` en `gh`. Ze gebruiken geen module uit de PowerShell Gallery.

| Script | Wat het doet |
|---|---|
| `bootstrap\Install-RiseAzure.ps1` | De eenmalige installatie voor de pipeline. Alleen op opdracht van de eigenaar. |
| `teardown\Remove-RiseAzure.ps1` | Ruimt objecten op die het script als van RISE herkent. |
| `proofs\Invoke-VmCreationProof.ps1` | Proef P-15 (met P-13 en het quotadeel van P-14): maakt VM's uit eisen. Draait alleen in de workflow `proof-vm-creation`. |

## Status

De installatie is op uitdrukkelijke opdracht van de eigenaar in een testsubscription met `-Execute` uitgevoerd, in meerdere pogingen. Die brachten fouten aan het licht die de tests met nepversies niet toonden. `az.cmd` haalt de dubbele aanhalingstekens uit JSON op de opdrachtregel (opgelost: JSON gaat als bestand mee). Een aangepaste rol is in een subscription dat via Azure Lighthouse wordt beheerd niet te maken (opgelost met `-UseBuiltInRoles`). Een roltoewijzing voor een identiteit van de eigen tenant is vanuit de beherende tenant niet terug te lezen zonder de parameter `tenantId` (opgelost met een bevestiging via `RoleAssignmentExists`, zie Lighthouse hieronder). Daarna is de stap voor de image-keten met `-ImageChainFile` uitgevoerd: drie resource groups, twee locks en drie roltoewijzingen voor `id-rise-aib`. Dat subscription bleek niet het bedoelde: het lag in een andere tenant dan de eigenaar wilde. Op 22 december is alles wat de installatie en de eerdere proeven daar maakten met losse `az`-opdrachten verwijderd, niet met het verwijderscript (dat niet is vrijgegeven), en daarna alleen-lezen gecontroleerd. Een nieuwe installatie in de bedoelde tenant is voorbereid maar niet uitgevoerd: de dry run laat zien dat de pipeline-identiteit daar rechten zou krijgen op een subscription met een ontwikkelomgeving van een ander project, en daar is een keuze van de eigenaar voor nodig (zie `-IdentityExceptionsFile`). Het verwijderscript is nog niet met `-Execute` uitgevoerd. De tests simuleren Azure, GitHub en directe HTTP met nepversies van `az` en `gh`. Een geslaagde dry run van het verwijderscript tegen een echt subscription is vastgelegd. De dry run gebruikte alleen leesaanroepen. Een filter liet alleen aantoonbare leesaanroepen door: 16 doorgelaten, 0 geweigerd. Eerdere pogingen brachten een fout aan het licht die de nepversies niet toonden: een waarschuwing van `az` op stderr liet een aanroep mislukken. Die fout is hersteld. Een aparte test vergelijkt de opties van de aanroepen die in de nepuitvoeringen voorkomen met de lokale help van de geïnstalleerde `az` en `gh`. Die test dwingt geen netwerkisolatie af en bewijst niet dat de scripts in Azure werken. Een verwijdering met het verwijderscript is niet aangetoond. Twee andere modellen hebben de code in meerdere rondes gecontroleerd. Eén van die twee vindt de scripts nog niet klaar voor `-Execute`. Het verwijderscript is niet vrijgegeven voor `-Execute`. De open punten staan onder "Open punten uit de laatste controle".

## Veiligheid

- **Dry run.** Een dry run wijzigt niets in Azure of GitHub. Hij toont wat het script zou doen en berekent een hash. Met `-PlanFile` schrijft het script een nieuw planbestand buiten de repository. Azure CLI kan op deze computer een opgeslagen toegangstoken vernieuwen.
- **Hash.** De hash is een code die uit de inhoud van het plan wordt berekend. Voor uitvoeren zijn `-Execute` en de hash uit de dry run nodig. Het script maakt het plan dan opnieuw. Is de hash anders, dan stopt het.
- **Lijst met toegestane subscriptions (allowlist).** Het bestand staat buiten de repository. Elk record heeft `subscriptionId`, `displayName`, optioneel `directoryTenantId` en `githubRepository`. Zie `allowed-subscriptions.sample.json`. Het script vergelijkt het subscription-ID en de naam met de gegevens uit Azure. Het vergelijkt de tenant alleen als `directoryTenantId` is opgegeven. De tenant van het subscription moet wel altijd kunnen worden vastgesteld. Staat `githubRepository` er niet in, of wijkt `-GitHubRepository` ervan af, dan doet het script niets met GitHub. Het script zet voor elke aanroep van `gh` de host op `github.com`.
- **Subscription.** Elke `az`-aanroep krijgt `--subscription` mee. Het script gebruikt nooit `az account set` of `az login`. Eén aanroep wijkt af: de aanvraag van een Graph-token voor de directory-tenant geeft `--tenant` mee en geen `--subscription`.
- **Afscherming van ID's in de uitvoer.** In de uitvoer en in het planbestand vervangt het script het subscription-ID in een pad (`/subscriptions/...`) door `<subscription>` en elke andere GUID door `<id>`. Dat geldt voor de gewone weergave van het plan en de uitkomsten. Enkele andere meldingen met een naam gaan nog niet door die vervanging. Plan- en logbestanden mogen niet in de git-werkmap staan.
- **Een hash is geen lock.** Voor het verwijderen van een resource group is geen voorwaarde gedocumenteerd waarmee Azure kan eisen dat het object sinds het laatste lezen ongewijzigd is. Vlak vóór elke verwijdering controleert het script daarom opnieuw de naam, het kenmerk en de hash van het object. Daarna kan het object nog veranderen voordat Azure het verwijdert. Dat heet een race. Hij blijft mogelijk.
- **Herkenning.** Het script verwijdert alleen objecten die volgens zijn herkenningsregels bij RISE horen. Die regels bewijzen niet altijd van wie een object is. Een naam of een kenmerk kan ook een ander gebruiken. De regels staan onder "Verwijderen".

## Verwijderen

`teardown\Remove-RiseAzure.ps1` maakt eerst een plan voor de gevraagde scope. Een scope is het afgebakende deel dat het script bekijkt, bijvoorbeeld één resource group. Afhankelijk van de opties kan het plan ook Entra en GitHub omvatten. Het plan toont per object wat het script zou verwijderen, wat het bewust overslaat, wat geblokkeerd is en wat het niet kan controleren.

Dry run. Geef `-GitHubRepository` al hier op, want de waarde zit in de hash:

```powershell
pwsh -File .\deploy\teardown\Remove-RiseAzure.ps1 `
  -SubscriptionId '00000000-0000-0000-0000-000000000000' `
  -AllowedSubscriptionsFile '..\allowed-subscriptions.json' `
  -GitHubRepository 'owner/repository'
```

Uitvoeren. Dit mag alleen op uitdrukkelijke opdracht van de eigenaar. Gebruik dezelfde opties en voeg `-Execute` en de hash toe:

```powershell
pwsh -File .\deploy\teardown\Remove-RiseAzure.ps1 `
  -SubscriptionId '00000000-0000-0000-0000-000000000000' `
  -AllowedSubscriptionsFile '..\allowed-subscriptions.json' `
  -GitHubRepository 'owner/repository' `
  -Execute `
  -ConfirmPlanHash '<hash-uit-de-dry-run>'
```

Opties:

- `-OnlyResourceGroup <naam>` kiest één resource group. Het plan kan ook de locks van die groep en haar Image Builder-templates bevatten. Objecten van het hele subscription (beleid, rollen, budget) en Entra vallen dan buiten het plan. Controleer het plan: staat er iets in dat je niet verwacht, voer het dan niet uit.
- `-IgnoreDeleteAfter` slaat de controle van het tijdstip in de tag `delete-after` over. Zonder deze optie blijft een proefgroep staan als het tijdstip nog niet is bereikt of als de tag ontbreekt of onleesbaar is.
- `-ExcludeResourceGroup <namen>` slaat de genoemde groepen over.
- `-LegacyInventoryFile <pad>` wijst naar een bestand buiten de repository met voor oudere proefgroepen (tag-sleutel `rise-proof`) de resources die de run destijds maakte: naam en soort. Alleen een resource op die lijst, met exact dezelfde naam en soort, telt dan als van RISE. Zie `legacy-inventory.sample.json`.
- `-DeviceIdFile <pad>` wijst naar een bestand buiten de repository met per Entra-apparaat `deviceId`, `displayName`, `vmName` en `directoryTenantId`.
- `-SkipEntra` slaat Entra over.
- `-GitHubRepository <owner/repository>` is verplicht bij `-Execute`, ook met `-OnlyResourceGroup`. Het script controleert dan of er nog GitHub-runs lopen of wachten. Is die lijst niet volledig leesbaar, dan verwijdert het niets. Het verwijdert met `-OnlyResourceGroup` geen GitHub-environment.
- `-IncludeGitHub` met `-ConfirmGitHubRepository <owner/repository>` staat toe dat het script de GitHub-environment verwijdert (zie hieronder). Gebruik het niet samen met `-OnlyResourceGroup`.
- `-GitHubEnvironment <naam>` is de naam van de environment. Standaard `azure-proof`. Het is geen afgedwongen naam: laat `-IncludeGitHub` weg als je niet zeker weet welke environment je bedoelt.
- `-WaitMinutes` is de tijd die het script na het verwijderen van een image template wacht tot de staging-resource group weg is. Standaard 45.
- `-PlanFile <pad>` schrijft het plan, zonder subscription-ID, naar een nieuw bestand buiten de repository. Een bestaand bestand overschrijft het nooit.

Een paar termen uit de tabel hieronder:

| Term | Uitleg |
|---|---|
| `exactStagingResourceGroup` | Het volledige ID van de staging-resource group dat Azure bij het image template vastlegt. Het script vergelijkt dit met het ID van de groep. |
| `managedBy` | Een verwijzing naar de resource die een andere resource beheert. |
| `assignableScopes` | De bereiken waarop een rol kan worden toegewezen. Hier alleen het doel-subscription. |
| deterministische naam | Een naam die het script volgens een vaste regel berekent. Dezelfde invoer geeft dezelfde naam. |

Herkenningsregels per soort object:

| Soort | Het script herkent het aan |
|---|---|
| Resource group | een naam die met `rg-riseproof-` of `rg-rise-` begint, en de tag `rise-owner=rise` (bij oudere proefgroepen de tag-sleutel `rise-proof`) |
| Resource in een groep | de tag `rise-owner=rise`, de tag-sleutel `rise-proof` of de tag `workload=rise`. Een andere resource maakt de groep gemengd, tenzij een geldige inventaris voor een oudere proefgroep haar herkent. Een gemengde groep wordt nooit als groep verwijderd. Een niet volledig leesbare lijst met resources maakt de groep ook gemengd. |
| Lock | de naam begint met `lock-rise-`, de notitie begint met `RISE-OWNED` en de lock zit op een groep in het plan of op een resource die in de inventaris van die groep staat |
| Image template | het template staat in een groep die het script als van RISE herkent, en zijn `exactStagingResourceGroup` is de staging-groep met een naam die met `IT_rg-rise` begint |
| Staging-resource group van Image Builder | het script verwijdert zo'n groep nooit zelf. Het verwijdert het image template via de service. |
| Beleidsdefinitie en beleidstoewijzing | de vaste naam en de beschrijving `RISE-OWNED`, op het volledige ID in het doel-subscription |
| Aangepaste rol | de vaste naam, de beschrijving `RISE-OWNED` en `assignableScopes` die exact het doel-subscription zijn |
| Roltoewijzing | de beschrijving `RISE-OWNED`, een deterministische naam, een ID in het doel-subscription en een eigen RISE-rol die in hetzelfde plan staat |
| Budget | de vaste naam `rise-proof-budget`, het volledige ID in het doel-subscription en minstens één meldingsnaam die met `rise-owned-` begint |
| GitHub-environment | alleen de opgegeven naam (standaard `azure-proof`) in de repository uit de allowlist, en alleen met `-IncludeGitHub` |

Daarbij gelden deze regels:

- **Image Builder.** Een image template en haar staging-resource group zijn één besluit. Is de staging-groep uitgesloten, aan meer dan één template gekoppeld, niet leesbaar of beschermd door een lock zonder RISE-herkenning, dan blokkeert dat ook het template en de groep waarin het staat. Heeft een groep meer templates, dan geldt dat voor alle templates samen. Dit is de beoogde werkwijze. Het script controleert nog niet in alle gevallen of de resource group van het template volgens het definitieve plan mag worden verwijderd. Ook stelt het niet altijd vast van wie de staging-resource group is en wat haar actuele toestand is. De Image Builder-service hoort een door de service gemaakte staging-groep op te ruimen als het template via de service wordt verwijderd. Een vooraf aangemaakte groep laat de service staan. Het script verwijdert een staging-groep nooit zelf. Bestaat de staging-resource group na `-WaitMinutes` nog, dan is het opruimen niet afgerond en eindigt het script met `Azure onvolledig`.
- **Locks.** Een lock die het script niet als van RISE herkent, blijft staan en blokkeert de groep. Het script verwijdert eigen locks een voor een en controleert na elke verwijdering de rest.
- **Roltoewijzingen in een groep.** Een roltoewijzing met een scope binnen een groep die wordt verwijderd, verdwijnt met de groep. Begint de beschrijving van zo'n toewijzing niet met `RISE-OWNED`, dan blokkeert dat de groep. Het script verwijdert dan de groep, haar locks en haar templates niet. Een toewijzing waarvan de beschrijving met `RISE-OWNED` begint, toont het plan alleen. Die beschrijving is een kenmerk en geen bewijs van wie de toewijzing maakte. Deze controle draait ook met `-OnlyResourceGroup`. Vlak vóór het verwijderen van de groep, haar locks en haar templates leest het script de roltoewijzingen opnieuw. Die herlezing vergelijkt ze niet met het goedgekeurde plan. Ze controleert alleen of er een toewijzing is zonder die beschrijving. Kan het de lijst niet volledig lezen, dan blokkeert dat de groep. Een toewijzing met een scope boven de groep, bijvoorbeeld geërfd van het subscription, telt niet mee.
- **Entra-apparaten.** Het script verwijdert een apparaat alleen als het in het `-DeviceIdFile` staat, het join-ID, de naam en het type (`AzureAd`) kloppen, alle Azure-verwijderingen van dit plan zijn nagekeken en de VM uit de verse inventaris is verdwenen. Een gewone verwijdering van een apparaat kan onomkeerbaar zijn. Het script geeft geen aparte opdracht om een apparaat definitief uit de prullenbak te verwijderen.
- **Geen Graph-token.** Zonder een geldig Graph-token met passende rechten in de tenant van het subscription controleert en verwijdert het script geen Entra-apparaten. De Azure-onderdelen kunnen wel doorgaan. In het testsubscription van het project, dat via Azure Lighthouse wordt beheerd, was zo'n token niet te krijgen.
- **GitHub-environment.** De environment blijft standaard staan. Verwijderen vraagt `-IncludeGitHub` met `-ConfirmGitHubRepository`, een volledig leesbare en lege lijst met niet-afgeronde runs, en bewijs dat de Azure-identiteit en haar federated identity credential weg zijn. Een onbekende uitkomst telt niet als weg. Een workflow die naar een ontbrekende environment verwijst, maakt die zonder beschermingsregels opnieuw aan. Het script verwijdert de environment pas als tot dan toe geen verplichte Azure-stap is overgeslagen, geblokkeerd of niet te controleren en de environment nog dezelfde is als in het plan. Daarna volgt de eindcontrole van alle Azure-onderdelen.
- **Resource providers.** Een geregistreerde resource provider blijft geregistreerd. Hij hoort niet alleen bij RISE.
- **Afwezigheid.** Het script rekent een object alleen als afwezig als Azure of GitHub dat met een duidelijke foutcode meldt, bijvoorbeeld `ResourceNotFound`, en er geen andere fout of weigering in dezelfde uitvoer staat. Ook een volledig gelezen lijst die het exacte object niet bevat, telt als afwezig. Een weigering, een time-out of een onleesbaar antwoord betekent dat het script de toestand niet kan controleren.
- **Lijsten.** Een lijst die het script niet betrouwbaar kan lezen, telt als niet te controleren. Dat geldt voor een antwoord zonder inhoud of een antwoord dat geen lijst is. Ook geldt het voor een item zonder ID, soort of verplicht veld, een dubbel ID en een resource buiten de gevraagde groep. Een lege JSON-lijst is op zichzelf wel geldig. Andere controles kunnen alsnog vaststellen dat een vereist object ontbreekt. Een roltoewijzing met een scope boven het subscription, bijvoorbeeld geërfd van een management group, is geldig maar nooit een verwijderkandidaat.

De eindmelding hoort bij de gevraagde scope. Controleer altijd ook de uitkomsten per object:

| Melding | Betekenis | Exitcode |
|---|---|---|
| `Azure klaar en nagekeken.` | De objecten die volgens het plan in Azure verwijderd moesten worden, waren bij de eindcontrole afwezig. | 0; 3 als de GitHub-controle onvolledig is |
| `Azure klaar, Entra niet geverifieerd.` | Hetzelfde voor Azure, maar het script kon Entra niet volledig controleren. Het is geen volledige reset. | 3 |
| `Azure onvolledig.` | Minstens één verplichte Azure-actie is overgeslagen, geblokkeerd of niet te controleren. Bekijk de meldingen om te zien wat nog aandacht vraagt. | 3 |
| `Schoon: …` | De gevraagde scope is nagekeken. De objecten die volgens het plan moesten verdwijnen, waren bij de eindcontrole afwezig. Binnen die scope is niets overgeslagen, geblokkeerd of niet te controleren. | 0 |

Een run voor één groep zegt niets over Entra of andere objecten van het subscription. Een geweigerde of afgebroken uitvoering geeft exitcode 1 of 3.

## Installeren

`bootstrap\Install-RiseAzure.ps1` maakt in deze volgorde: de GitHub-environment met zijn regels, de pipeline-identiteit met haar federated identity credential, de aangepaste rol en de roltoewijzingen, de locks, het smalle beleid, de identiteit van Image Builder en de ontbrekende resource providers. Daarna zet het de drie secrets voor de pipeline. De provider `Microsoft.ManagedIdentity` registreert het script, als hij nog niet geregistreerd is, vóór de eerste identiteit; de andere providers volgen aan het eind. Is een provider tussen het plan en de uitvoering al geregistreerd, bijvoorbeeld door de CLI zelf, dan slaat het script hem over. Met `-BudgetEmail` maakt het ook het budget `rise-proof-budget` met een e-mailmelding. Elke melding van dat budget heeft een naam die met `rise-owned-` begint. De environment komt eerst, zodat het vertrouwen en de rechten pas bestaan als de regels gelden. Het script leest die regels terug voordat het de rest maakt.

```powershell
pwsh -File .\deploy\bootstrap\Install-RiseAzure.ps1 `
  -SubscriptionId '00000000-0000-0000-0000-000000000000' `
  -AllowedSubscriptionsFile '..\allowed-subscriptions.json' `
  -GitHubRepository 'owner/repository' `
  -OwnerGitHubLogin 'owner' `
  -AllowedLocation 'westeurope,swedencentral'
```

Dat is een dry run. Uitvoeren vraagt dezelfde opties plus `-Execute` en `-ConfirmPlanHash '<hash-uit-de-dry-run>'`, en mag alleen op uitdrukkelijke opdracht van de eigenaar. Andere opties:

- `-AllowedLocation` is verplicht. Het zijn de regio's waarin VM's met de tag `workload=rise` mogen komen. De operator noemt ze (kleine letters en cijfers, bijvoorbeeld `westeurope`); het script heeft geen standaardlijst. Met `pwsh -File` geef je de lijst als één komma-gescheiden waarde mee, zoals hierboven; vanuit een PowerShell-sessie kan het ook als array (`-AllowedLocation @('westeurope','swedencentral')`). Spelling en volgorde maken niet uit. De lijst telt mee in de hash van het plan. Geef bij een volgende run dezelfde lijst mee: het script past een bestaand beleid niet aan, en een bestaand beleid met een andere lijst blokkeert de installatie.

- `-FederatedSubject` is alleen nodig als het script het subject van het aanmeldtoken van de GitHub-job niet met zekerheid kan bepalen. Bevat het de numerieke ID's van eigenaar en repository, dan moeten die kloppen met wat GitHub teruggeeft. Een subject met alleen namen (`repo:eigenaar/repository:environment:naam`) weigert het script als GitHub voor de repository de onveranderlijke vorm met numerieke ID's gebruikt (`use_immutable_subject`): met zo'n subject kan GitHub zich nooit aanmelden. Zonder `-FederatedSubject` leest het script de OIDC-instelling van de repository en bouwt het subject zelf, in de vorm die GitHub uitzendt.
- `-GalleryResourceGroup <namen of ID's>` noemt de resource groups van de bron- en doelgalleries. De rol van Image Builder krijgt alleen op die scopes rechten. Zonder opgave slaat het script die toewijzing over en meldt dat.
- `-ImageChainFile <pad>` voegt de resource groups van de image-keten toe. Het bestand staat buiten de repository en vraagt `-UseBuiltInRoles`. Het is JSON met `galleryGroups` (1 tot 4 groepen, elk met `name` en `location`), `buildNetworkGroup` (ook `name` en `location`) en optioneel `lockBuildNetworkGroup` (`true` of `false`, standaard `false`). Elke naam begint met `rg-rise-`, de regio's staan in `-AllowedLocation` en er staan geen andere velden in. Het script maakt de groepen met de tags `rise-owner=rise`, `workload=rise` en `rise-purpose=gallery` of `rise-purpose=image-network`. Elke gallery-groep krijgt een CanNotDelete-lock `lock-<naam zonder rg->` met een notitie die met `RISE-OWNED` begint; het bouwnetwerk alleen met `lockBuildNetworkGroup`. De identiteit `id-rise-aib` krijgt de rol Contributor op elke gallery-groep en Network Contributor op het bouwnetwerk. Een bestaande groep met een andere regio of zonder de juiste `rise-purpose` blokkeert het plan. Een bestaande groep die klopt, toont het plan met het aantal resources dat erin staat, zodat de goedkeuring van het plan dat meeneemt. De inhoud van het bestand telt mee in de hash van het plan.
- `-UseBuiltInRoles` is voor een subscription dat een andere tenant via Azure Lighthouse beheert. Daar kan de installatie geen aangepaste rol maken: Azure antwoordt `RoleDefinitionLimitExceeded`. Met deze schakelaar maakt de installatie geen rol en is de ingebouwde rol Contributor op subscriptionniveau de rol van de proof-identiteit. Dat is ruimer dan de aangepaste rol. Contributor sluit het schrijven van roltoewijzingen uit, maar niet het maken van managed identities of het koppelen ervan aan een resource, en de rol geldt voor het hele subscription. De toewijzing zelf krijgt in een Lighthouse-subscription de eigenschap `delegatedManagedIdentityResourceId` (zie Lighthouse hieronder). De toewijzing Managed Identity Operator vervalt, omdat Contributor die rechten al omvat. Een Image Builder-toewijzing met `-GalleryResourceGroup` blokkeert, omdat de aangepaste Image Builder-rol dan niet bestaat: gebruik `-ImageChainFile`. De schakelaar telt mee in de hash van het plan. Een smallere variant is Contributor op vooraf gemaakte resource groups; die variant is niet gebouwd.
- `-IdentityExceptionsFile <pad>` wijst naar een bestand buiten de repository met uitzonderingen voor bestaande identiteiten van anderen. Een uitzondering geldt alleen voor de exacte combinatie van identiteit, rol, scope en voorwaarde die is beoordeeld. Ze verandert geen Azure-rechten en bewijst geen isolatie. Het plan blokkeert voor elke identiteit in het subscription die rollen heeft, ook voor identiteiten van een ander project, tot de eigenaar haar uitdrukkelijk accepteert. In een ontwikkelomgeving met 72 van zulke identiteiten betekent dat 72 uitzonderingen. Dat is bedoeld: met een rol op het hele subscription kan de pipeline-identiteit in theorie code zetten in apps van dat andere project (die geheimen kunnen lezen) en er resource groups van verwijderen. Alleen de goedkeuring van de eigenaar per run, de beperking tot `main` en de tagfilters van de scripts houden dat tegen. De veiligere oplossing is de schrijfrechten van de pipeline-identiteit te beperken tot eigen resource groups, met alleen-lezen op de rest. Die variant is nog niet gebouwd.
- `-ProviderTimeoutMinutes` is de gezamenlijke wachttijd voor de registratie van alle ontbrekende resource providers. Een provider die al op `Registering` staat, blokkeert het plan. Maak een nieuwe dry run als de registratie klaar is.

Wat het script wel en niet doet met bestaande objecten:

- Een bestaand object zonder exact RISE-kenmerk of met afwijkende inhoud blokkeert de installatie. Het script voert geen updates of deletes uit om bestaande Azure-objecten te repareren.
- Voordat het script een object aanmaakt, leest het het exacte doel nog een keer. Verschijnt het object ertussen, dan stopt de stap. Bij REST-aanroepen stuurt het `If-None-Match: *` mee. Een upsert kan een object aanmaken of een bestaand object bijwerken. `az group create` gebruikt zo'n aanroep. Een race tussen de laatste controle en die aanroep blijft mogelijk.
- Is een GitHub-lezing mislukt, dan telt dat niet als "bestaat niet". Het script maakt dan geen environment aan.
- De drie GitHub-secrets zet het script bij elke `-Execute` opnieuw in, ook als de namen al bestaan. De waarden gaan via standaardinvoer. Een bestaande environment (bijvoorbeeld van een deels uitgevoerde installatie) mag nog geen of maar een deel van de secrets hebben. Het script blokkeert wel als de secretlijst niet te lezen is of als er een secret in staat buiten de drie, en het leest na de uitvoering terug dat alle drie bestaan.
- Elke lock die de installatie maakt, heet `lock-rise-…` en heeft een notitie die met `RISE-OWNED` begint.
- JSON voor de Azure CLI (rol, beleid, roltoewijzing, budget) gaat als tijdelijk bestand mee (`@pad`) en nooit als tekst op de opdrachtregel. PowerShell op Windows geeft argumenten aan `az.cmd` in elke versie op de oude manier door en haalt daarbij de dubbele aanhalingstekens uit de JSON, waardoor de CLI de JSON afwijst. De bestanden staan in de tijdelijke map van de gebruiker, bevatten geen geheimen en worden aan het eind van de run gewist. `Invoke-RiseAz` weigert een argument met een dubbel aanhalingsteken.

Lighthouse: `managedByTenants` is de lijst met tenants die het subscription beheren. Het veld `tenantId` noemt per vermelding de tenant. Het script vergelijkt die tenants met de tenant van het aanmeldtoken. Is het token van dezelfde tenant als het subscription, dan gebruikt het script de gewone aanroep voor de roltoewijzingen. Komt het token van een tenant uit die lijst en niet van de tenant van het subscription zelf, dan krijgen de roltoewijzingen voor de beheerde identiteiten de eigenschap `delegatedManagedIdentityResourceId`. Lukt de vergelijking niet, of heeft een element geen geldige `tenantId`, dan schrijft het die roltoewijzingen niet. In het testsubscription gaf zo'n toewijzing `201 Created`, maar vanuit de beherende tenant was ze niet terug te lezen: opvragen op naam gaf `RoleAssignmentNotFound`, de lijst met een filter op de identiteit was leeg en de toegangscontrole `checkAccess` zei `NotAllowed`. Toch bewaart Azure haar. Later is gemeten dat ze wel leesbaar en verwijderbaar is met de queryparameter `tenantId` (de thuis-tenant van het subscription) op de role-assignment-API: opvragen op naam, de lijst en het verwijderen werken daarmee, in alle geteste API-versies. Zonder die parameter blijft ze onzichtbaar, en een verwijdering zonder haar geeft een leeg antwoord. Zo is de toewijzing van de proof-identiteit op 22 december verwijderd, nadat is gecontroleerd dat ze exact de eigen toewijzing was. De bevestiging via `RoleAssignmentExists` hieronder blijft werken. Een directe controle met `tenantId` is eenvoudiger en sterker, maar is nog niet in het script gebouwd. Een tweede aanvraag voor dezelfde rol, identiteit en scope onder een andere naam gaf `RoleAssignmentExists`, met de naam van de eerste toewijzing. Dat antwoord is de enige bevestiging die het script heeft. Het telt alleen als Azure in dat antwoord de naam noemt van de toewijzing die dit script zelf maakt, of van de controle-aanvraag van dit script. Noemt Azure een andere naam of geen naam, dan blijft de toewijzing onbevestigd: het script neemt een toewijzing van iemand anders niet over en eindigt met exitcode 3 en een melding, of stopt als het antwoord niets bewijst. Slaagt de controle-aanvraag zelf, dan was de eerste aanvraag niet bewaard; het script controleert het antwoord, laat de toewijzing onbevestigd (exitcode 3) en de volgende uitvoering herkent haar als eigen. Als Azure een bestaande toewijzing meldt, moet dat een antwoord `Conflict` zijn met de foutcode `RoleAssignmentExists` en een volledig ID in de tekst; een ID met streepjes of in hoofdletters telt na normalisatie. De bevestiging hoort bij de rol, de scope en de identiteit van de aanvraag. Een volgende dry run toont de toewijzing daarom opnieuw als `maken`, en een tweede uitvoering is veilig herhaalbaar (zelfde naam, zelfde inhoud). Dat de identiteit daarna werkt, bewijst de installatie niet. Dat toetst de eerste run van de pipeline: P-15 voor de proof-identiteit en P-12 voor Image Builder. Een toewijzing die een beheerder in de eigen tenant met de hand maakt, is vanuit de beherende tenant wel leesbaar en telt als `staat al`, ook zonder de beschrijving RISE-OWNED, mits het de gewone toewijzing is: dezelfde rol, dezelfde identiteit en dezelfde scope, zonder voorwaarde. Het verwijderscript beschouwt zo'n toewijzing niet als van RISE. Een lock maakt het script wel vanuit de beherende tenant. Weigert Azure een lock toch met een autorisatiefout, of kan het script het recht om een lock te maken niet bevestigen, dan gaat het script door en meldt het aan het eind naam, soort en resource group, zodat een beheerder in de eigen tenant hem met de hand maakt. Het plan toont zo'n lock dan als `maken` met de reden `uitgesteld`. Ontbreekt de lock `lock-rise-identity` op de groep van de pipeline-identiteit, dan zet het script de drie GitHub-secrets niet en eindigt het met exitcode 3: de lock beschermt de identiteit en haar federated credential. Buiten Lighthouse blokkeert een ontbrekend recht het plan.

De bootstrap plant een smalle deny-regel voor getagde RISE-VM's buiten de regio's die de operator met `-AllowedLocation` noemt. Die lijst is een vangnet voor het subscription en geen keuze van RISE: volgens het ontwerp volgen de regio's van een plan uit de subnetten die een mens aanwijst. Het beleid weigert een VM met de tag `workload=rise` in elke regio die niet in de lijst staat, ook in North Europe als die er niet in staat. Noem daarom alle regio's waar de aangewezen subnetten kunnen liggen. De proef P-13 gebruikt een regio buiten de lijst als negatieve testinvoer: een getagde VM-aanvraag die het beleid moet weigeren. Daarvoor is een regio nodig waarin geen subnet is aangewezen. Of het beleid in Azure zo werkt, is met deze scripts nog niet beproefd. In een landing zone staan ook eigen beleidsdefinities van beheergroepen in de lijst van het subscription. Het script laat die buiten beschouwing, want ze zijn niet van de installatie. Twee gevallen blokkeren het plan nog steeds: een definitie uit een ander subscription, en een definitie van een beheergroep met de naam van de RISE-definitie.

## Proef: VM's maken uit eisen (P-15)

De workflow `.github/workflows/proof-vm-creation.yml` laat zien dat RISE uit eisen VM's in Azure maakt, en dat het een weigering van Azure opvangt. Een mens start hem met "Run workflow" op `main`. Eerst draait de job `check`, die de invoer controleert en de proef zonder Azure test. Een aantal VM's buiten 1 tot 14 of een regionaam met een andere vorm dan 4 tot 30 kleine letters met hooguit twee cijfers stopt de run daar, vóór de goedkeuring. Slaagt de controle, dan vraagt GitHub de eigenaar de Azure-job goed te keuren in de environment `azure-proof`. De invoer is het aantal VM's (standaard 12), de regio's met een testnetwerk, en twee keuzes (het spelen van een quotaprobleem en de beleidstest).

Wat het script doet, in volgorde:

1. Leest uit het beleid `rise-allowed-locations` welke regio's zijn toegestaan en houdt de gevraagde regio's over die erin staan.
2. Maakt per regio een resource group met een virtual network, een subnet (/27) en een NSG met alleen de standaardregels. Die subnetten staan voor wat een mens zou aanwijzen. Een subnet heeft het label `notProven`: deze proef is zijn eerste start.
3. Verzamelt met `tools\Collect-AzureCatalog.ps1` (alleen lezen) de VM-maten, restricties, quota en prijzen, en plant met `rise-plan --requirements`. De eisen zijn 4 vCPU en 16 GiB geheugen, zonder GPU. Er staat geen maat, regio of zone in.
4. Maakt de geplande VM's met een ARM-deployment per VM (Ubuntu 24.04, Trusted Launch, geen openbaar adres, schijf en NIC gaan mee weg). De uitkomst per VM komt van Azure. Een weigering krijgt een klasse (policy, quota, capacity, sku, zone, throttled, transient), de klasse en foutcode komen in de samenvatting, en een capaciteits-, zone- of maatweigering komt als beperking in de catalogus. Een quotaweigering verandert niets in de catalogus: de volgende verzameling leest de echte quota. Daarna plant RISE opnieuw voor wat ontbreekt, hoogstens drie rondes.
5. Met de keuze "quotaprobleem spelen" claimt de catalogus in de eerste ronde 20 vCPU quota meer per regio dan er is, en mag het plan meer VM's in een regio zetten dan Azure toestaat. Azure weigert dan de VM's boven het quotum, en de tweede ronde laat zien dat RISE ze elders plaatst. Het quotum zelf blijft ongemoeid; er is geen quotaverhoging aangevraagd.
6. P-13: vraagt een VM met de tag `workload=rise` in een regio buiten de lijst van het beleid. Azure moet die weigeren (`RequestDisallowedByPolicy`). Welke regio dat is, volgt uit `az account list-locations`; een Amerikaanse regio gaat voor.
7. Verwijdert altijd de resource groups die het maakte en controleert dat ze weg zijn. Elke groep heeft de tags `rise-owner=rise`, `workload=rise`, `rise-purpose=proof-vm`, `rise-run` en `delete-after`. Een groep van een eerdere proef met een verstreken `delete-after` ruimt de volgende run op. De stap "Clean up" draait ook na een mislukking of annulering.

Grenzen: hoogstens 20 VM's, de geraamde prijs van een plan blijft onder 8 USD, en de hele run duurt hoogstens 90 minuten. Een uitvoering schrijft haar uitkomst in de samenvatting van de run, zonder ID's en zonder geheimen. Het wachtwoord van de VM's is willekeurig, wordt in de log gemaskeerd en gaat via een tijdelijk parameterbestand naar Azure.

Wat de proef niet toont: er is geen AVD-koppeling, geen image van het examen, geen tranche-planning en geen echte canary. De test op een verzonnen quotaprobleem bewijst niet dat Azure bij een echt capaciteitstekort (`AllocationFailed`) hetzelfde gedrag toont; de afhandeling van die klasse is alleen met nagebootste antwoorden getest.

## Wat het niet garandeert

- Namen en kenmerken bewijzen niet van wie een object is. Een lock zonder verdere herkomst en de GitHub-environment worden vooral op naam herkend.
- Een race tussen de laatste controle en de verwijdering of het aanmaken blijft mogelijk.
- Een roltoewijzing die bestaat, bewijst niet dat de identiteit werkt. Dat toetsen later de proeven P-13 (de pipeline-identiteit) en P-12 (Image Builder) uit het ontwerp.
- **Bekend restrisico: de proof-identiteit heeft Contributor op het hele subscription.** Dat is ruimer dan Contributor op eigen resource groups, en het volgt uit twee beperkingen: een pipeline die resource groups maakt, heeft daarvoor een recht op subscriptionniveau nodig, en een aangepaste rol is in een subscription dat via Azure Lighthouse wordt beheerd niet te maken. Contributor sluit het schrijven en verwijderen van roltoewijzingen en locks uit. De locks van de installatie voorkomen dat de groepen van de installatie worden verwijderd, en de ReadOnly-lock op de groep van de pipeline-identiteit voorkomt ook dat de inhoud van die groep wordt gewijzigd. Verder reikt de rol overal: een fout in de pipeline-code, of een wijziging op `main` die de eigenaar goedkeurt, kan elke andere resource in het subscription wijzigen of verwijderen. De bescherming is de goedkeuring van de eigenaar in de environment `azure-proof`, de beperking tot `main` en het feit dat de proef alleen groepen verwijdert met de tags van de proef. Een smallere variant (Contributor op vooraf gemaakte groepen) is niet gebouwd.
- Een Entra-apparaat dat is verwijderd, kan onherstelbaar weg zijn. Zonder Graph-token blijven Entra-apparaten staan.
- GitHub meldt niet in elke situatie terug of beheerders de regels van een environment kunnen omzeilen. De installatie meldt dat als restrisico.
- Het script verwijdert een staging-resource group nooit zelf. Blijft ze na het verwijderen van het template bestaan, dan blijft ze staan. De proef P-12 meet wie zo'n groep maakt en welke tags en `managedBy`-waarden de resources erin hebben.

## Open punten uit de laatste controle

Twee andere modellen controleerden de scripts. Deze punten zijn nog niet opgelost. Het verwijderscript is daarom niet vrijgegeven voor `-Execute`.

- **Image Builder.** De gezamenlijke veiligheidscontroles voor het template en de staging-resource group worden nog niet in alle gevallen afgedwongen. De service kan de staging-resource group opruimen wanneer het script het template verwijdert. Het script toont vooraf niet aan dat die groep bij het template hoort en door de service is gemaakt. Het leest de groep vlak vóór het verwijderen ook niet opnieuw.
- **Velden.** Velden in antwoorden van `az` worden gecontroleerd op aanwezigheid, nog niet overal op type. Een getal in een verplicht tekstveld wordt niet overal geweigerd. Ook de controle op scope en paginering is nog niet voor elke lijst even streng.
- **Afwezig.** Of een object ontbreekt, leidt het script af uit foutcodes in de tekst van `az` en `gh`. Die tekst is niet overal eenduidig. Bij GitHub kan een ontbrekende toegang ook als "niet gevonden" terugkomen.
- **Stderr.** Stderr is het uitvoerkanaal voor foutmeldingen en waarschuwingen. Bij afsluitcode 0 gebruikt het script alleen de standaarduitvoer. Een echte foutmelding op stderr kan dan onopgemerkt blijven. De gemeten waarschuwing van `az consumption budget list` wordt wel goed gescheiden.
- **Lighthouse.** `managedByTenants` hoort een lijst met objecten te zijn. Een los object met een geldige `tenantId` leest het script nu ook als één vermelding. Een vermelding als tekst blijft toegestaan.
- **Budget.** De installatie vergelijkt een bestaand budget zonder meldingen alleen op bedrag en tijdseenheid (`timeGrain`). Ze toetst ook het exacte budget-ID niet en bindt de meldingsnaam niet aan de ontvanger.
- **Identiteiten.** De installatie hergebruikt een bestaande identiteit met de juiste tags zonder te controleren of die extra rechten heeft.
- **Image-keten.** De installatie neemt een bestaande resource group van de image-keten over als naam, regio en de tags `rise-owner`, `workload` en `rise-purpose` kloppen. Het plan toont het aantal resources in die groep, maar niet welke, terwijl `id-rise-aib` er Contributor op krijgt. Het plan met zijn hash is de goedkeuring.
- **Proef.** De Azure-job bouwt `rise-plan` opnieuw, na de goedkeuring. Mislukt die bouw, dan moet de eigenaar opnieuw goedkeuren.
- **GitHub-environment.** De laatste controle van alle Azure-onderdelen volgt na het verwijderen van de environment, niet ervoor.
- **Namen.** De gewone weergave van het plan en de uitkomsten vervangt een GUID in een naam door `<id>`. Enkele andere meldingen die een naam tonen, gaan nog niet door die vervanging.

## Testen

De tests simuleren Azure, GitHub en directe HTTP met nepversies van `az` en `gh`. Er is geen Pester nodig. De test `Test-CliContracts.ps1` roept ook de echte `az` en `gh` aan, maar alleen met `--help`. Hij vergelijkt de opties van de aanroepen die in de nepuitvoeringen voorkomen met die help. Hij dwingt geen netwerkisolatie af en bewijst geen werking in Azure. `Test-Proofs.ps1` toetst de proef met een nep-`az` en laat ook het echte `rise-plan` een door de proef aangepaste catalogus lezen.

```powershell
pwsh -File .\deploy\tests\Run-AllTests.ps1
```
