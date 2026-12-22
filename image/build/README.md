# De bouwketen van het image

Deze map bevat wat de pipeline nodig heeft om een nieuwe imageversie te bouwen. De build begint met een Marketplace-image van Windows 11 en de bestanden van deze repository. Het resultaat komt in twee Azure Compute Galleries: een primaire en een standby. Er zijn twee bouwmethoden, te kiezen met `buildMethod` in de configuratie:

| `buildMethod` | Wat |
|---|---|
| `vm` (standaard) | de pipeline bouwt op een eigen bouw-VM in de resource group van de run en stuurt die aan met managed Run Commands. Er is geen Image Builder en geen opslagonderdeel van ons (geen opslagaccount, blob, SAS, file share of private endpoint); wat Azure zelf beheert, valt daar buiten. Zie "De bouwmethode vm". |
| `aib` | Azure VM Image Builder: sjabloon, Container Instance, staging-groep en een opslagaccount van de dienst. De sectie `network` is dan verplicht. De voorbeeldconfiguratie is `image/config/rise-test-aib.json`. |

Welke methode een run gebruikt, bepaalt alleen de bouw zelf. De controles vooraf, de galleries, de metadata, de tests na de build, de samenvatting en het opruimen zijn voor beide gelijk. Waar een paragraaf hieronder over Image Builder gaat (sjabloon, staging-groep, `IT_`-groep, bouwnetwerk), geldt ze alleen voor `aib`.

Status: de keten is niet in Azure uitgevoerd. De tests draaien zonder Azure, met een nep-`az`. Wat daarmee niet is aangetoond, staat onder "Open punten", bij "Niet gemeten (bouwmethode vm)" en bij "Niet vastgesteld" in de paragraaf over de teststap na de build. De eerste Azure-run hoort `mode: check` te zijn: die leest en valideert alleen, maakt niets en kost niets (zie "Controle zonder iets te maken").

## Onderdelen

| Pad | Wat |
|---|---|
| `.github/workflows/image-build.yml` | de workflow: tests, controles, bouwen, controleren zonder iets te maken of opruimen |
| `image/bicep/gallery.bicep` | een Compute Gallery met één image-definitie |
| `image/bicep/build-vm.bicep` | de bouw-VM met een eigen netwerk (bouwmethode `vm`) |
| `image/bicep/build-network.bicep` | het bouwnetwerk met NAT gateway (bouwmethode `aib`) |
| `image/bicep/image-template.bicep` | het Image Builder-sjabloon (bouwmethode `aib`) |
| `image/bicep/test-vm.bicep` | de test-VM met een eigen testnetwerk, voor de teststap na de build |
| `image/build/Invoke-ImageBuild.ps1` | de volgorde van de Azure-stappen (`-Mode build`) en van de controle (`-Mode check`) |
| `image/build/VmBuild.Lib.ps1` | de bouwmethode `vm`: Run Command, herstarten, Windows Update in passes, extensies via ARM, sysprep, capture en de versies in de galleries |
| `image/build/ImageCheck.Lib.ps1` | de controle zonder iets te maken: de uitkomst per controle, het schrijfantwoord en de samenvatting |
| `image/build/Invoke-ImageCleanup.ps1` | opruimen van een run en herstelrun |
| `image/build/Invoke-AzSafe.ps1` | de enige plek waar `az` wordt aangeroepen, en wat de pipeline van een melding van Azure toont |
| `image/build/Add-LogMask.ps1` | zet vóór `azure/login` maskers voor de ID's van de aanmelding (de workflow roept het aan) |
| `image/build/ImageBuild.Lib.ps1`, `ImageBuild.Azure.ps1` | functies voor de configuratie, de parameters, het valideren en uitrollen en de `az`-aanroepen |
| `image/build/ImageManifest.Lib.ps1`, `New-ImageManifest.ps1` | het manifest met de bestanden voor de VM |
| `image/build/Invoke-PostBuildTests.ps1`, `PostBuild.Lib.ps1` | de teststap na de build: test-VM, probe, aanvalstest en bewijs |
| `image/build/runcommand/*.ps1` | scripts die Run Command op de test-VM uitvoert (niet in het image en niet in het manifest) |
| `image/build/post-pack-steps.json` | de stappen na de pakketten (beleid, schil, lockdown) |
| `image/build/vm/Install-Payload.ps1`, `Install-Packs.ps1`, `Inventory.ps1` | scripts die op de build-VM draaien |
| `image/build/vm/Update-Windows.ps1`, `Prepare-Capture.ps1` | de scripts van de bouwmethode `vm` voor Windows Update en voor sysprep; de runtime-bijdrage schrijft ze, dit bestand beschrijft het contract (zie "Het contract met de VM-scripts") |
| `image/tools/Test-Pack.ps1`, `RisePack.Lib.ps1` | de toets van een applicatiepakket |
| `image/config/rise-test.json` | de configuratie voor het testsubscription (bouwmethode `vm`, met Windows Update) |
| `image/config/rise-smoke.json` | een rooktest van ongeveer een uur: `vm`, zonder Windows Update, een gallery, met de tests na de build |
| `image/config/rise-test-aib.json` | dezelfde configuratie voor de bouwmethode `aib`, met de sectie `network` |
| `image/config/profile-test.json` | het testprofiel van de test-VM (een voorbeeld; de pipeline maakt het uit de configuratie) |
| `image/schemas/manifest.schema.json` | het schema van het manifest |

Een script met een `param`-blok wist bij dot-sourcing de variabelen van de aanroeper met dezelfde naam. Daarom hebben de bibliotheken (`*.Lib.ps1`, `Inventory.ps1`) geen `param`-blok en laden de scripts alleen bibliotheken. Een test controleert dat.

## Invoer

De workflow start alleen met `workflow_dispatch`. De environment `azure-proof` laat alleen de branch `main` toe. De workflow draait dus pas na een merge.

| Invoer | Waarde |
|---|---|
| `config` | pad in de repository, standaard `image/config/rise-test.json` |
| `mode` | `build` bouwt een versie, `check` leest en valideert alleen (niets gemaakt, geen kosten), `cleanup` ruimt achtergebleven objecten op |
| `cleanup_older_than_hours` | alleen bij `cleanup`; standaard 3; 0 betekent alles van het project |

De configuratie volgt `image/schemas/image-config.schema.json` en bevat alleen namen, geen ID's: de bouwmethode (`buildMethod`, standaard `vm`), de Windows-bron (publisher, offer, sku, versie), bij `vm` de instellingen van Windows Update (`windowsUpdate.enabled`, standaard `true`, en `windowsUpdate.maxPasses`, standaard 6, hoogstens 12), de grootte van de build-VM, per gallery de naam, de resource group en de doelregio's met replica's, bij `aib` het netwerk (verplicht bij `aib`, bij `vm` niet nodig en niet gelezen), de lijst met pakketten, `versioning.endOfLifeDays` en de sectie `postBuild` voor de teststap na de build. De regio's staan in de configuratie en niet in de code. De preflight weigert wat geen effect heeft: `office.licensing` mag alleen `user` zijn, want de beleidsbouwer leest de waarde niet en er is geen andere variant, en `windowsUpdate.enabled: false` mag alleen bij `vm` (bij `aib` draait het sjabloon Windows Update altijd). `buildVm.buildTimeoutMinutes` is hoogstens 210 (zie "Tijden").

De Azure-job gebruikt de drie secrets van de environment: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` en `AZURE_SUBSCRIPTION_ID`. Er is geen client secret en geen certificaat. De aanmelding gebruikt OpenID Connect via `azure/login`. Of de tests na de build draaien, staat in de configuratie (`postBuild.enabled`) en niet in een omgevingsvariabele. Verder is er een instelling in de omgeving van de scripts:

| Variabele | Betekenis |
|---|---|
| `RISE_DISK_CONTROLLERS` | lijst met schijfcontrollers voor de image-definitie, bijvoorbeeld `SCSI,NVMe`; standaard `SCSI`; de workflow zet haar niet |

## Een run

### Controles zonder Azure (job `offline`)

Deze job heeft geen environment en geen toegang tot Azure.

1. `image/tests/Run-AllTests.ps1`.
2. `Invoke-ImageBuild.ps1 -PreflightOnly`: leest en controleert de configuratie (schema en inhoud), toetst elk pakket met `Test-Pack`, leest de stappen na de pakketten, maakt het manifest en controleert het, controleert de sectie `postBuild` (ook als de tests uit staan), de grens van 20 VM's en het testprofiel, bij `vm` ook dat `Prepare-Capture.ps1` (en bij Windows Update `Update-Windows.ps1`) in `image/build/vm` staan, compileert de vijf Bicep-bestanden met `bicep build` en maakt de parameters (een proefrun, zonder ze uit te rollen).

### Azure (job `azure`, `mode: build`)

De job start na goedkeuring van de eigenaar. Er draait nooit meer dan één Azure-run tegelijk (`concurrency: rise-azure`, zonder annuleren). De stappen 1 tot en met 7 zijn voor beide bouwmethoden gelijk; bij `vm` leest stap 2 alleen de providers `Microsoft.Compute` en `Microsoft.Network`, is er in stap 3 en 5 geen bouwnetwerk en vervangen de stappen uit "De bouwmethode vm" de stappen 8 tot en met 10 (stap 10 begint daar met de versies in de galleries, die de bouw zelf maakt).

1. Controles op de run: de ref is `refs/heads/main`, de commit-SHA is 40 tekens, `HEAD` is die commit en de werkmap is schoon.
2. Controle van de resource providers `Microsoft.VirtualMachineImages`, `Microsoft.Compute`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.Network`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity` (Learn). De workflow leest alleen (`az provider show`). Staat er een niet op `Registered` of is de staat niet te lezen, dan stopt de run met een melding die alle providers noemt, nog voor er iets is gemaakt. Registreren doet de eenmalige installatie, nooit de workflow.
3. Controle dat de resource groups van de galleries en van het bouwnetwerk van de eenmalige installatie zijn (`az group show`): de naam begint met `rg-rise`, de tag `rise-owner` is `rise` en de tag `rise-purpose` is `gallery` (galleries) of `image-network` (bouwnetwerk). Er gaat niets naar een groep die dat niet heeft, ook niet als hij bestaat. De workflow maakt de groepen niet. Ontbreekt er een, of klopt er iets niet, dan stopt de run met een melding in het Nederlands die zegt wat er mist. De waarde van een tag staat niet in de melding.
4. Het lezen van de sloten op die groepen (alleen lezen, zie "Gemeten voor proef P-12").
5. Elke uitrol wordt eerst gevalideerd (zie "Valideren voor het uitrollen"). Dan volgt de uitrol van het bouwnetwerk (modus `own`) en van de galleries, elk in de eigen resource group. Dit is idempotent (incrementeel). De sloten op die groepen blijven staan: de pipeline kan ze niet schrijven of verwijderen.
6. Het volgende versienummer: `jjjj.m.n`, zonder voorloopnul. `n` telt door per maand, over beide galleries.
7. Een resource group voor deze run: `rg-riseproof-image-<run-id>` (met `-<poging>` vanaf de tweede poging), met de tags `rise-owner=rise`, `workload=rise`, `rise-run`, `rise-created-utc` en `delete-after` (8 uur later). De naam begint met `rg-rise`, zodat het verwijderscript de `IT_`-groep van Image Builder herkent. De pipeline maakt de groep alleen als hij nog niet bestaat (`az group exists`): `az group create` zou de tags van een bestaande groep wijzigen in plaats van te weigeren, en het opruimen verwijdert later alles in deze groep. Bestaat de groep al, dan stopt de run met een melding en wordt er niets overgenomen. Na het maken leest de pipeline de tags terug: staan `rise-owner=rise` en `rise-run=<dit run-ID>` er niet op, dan gebruikt ze de groep niet.
8. Validatie en uitrol van het sjabloon in die groep, daarna `az image builder run --no-wait`.
9. Wachten in een begrensde lus. De limiet is `buildTimeoutMinutes` uit de configuratie plus 30 minuten, en nooit meer dan wat de bouwstap nog heeft (zie "Tijden"). Bij de limiet annuleert de workflow de build en faalt de run. De melding van Image Builder bij een mislukte run komt niet in het log: alleen de foutcodes en de rolacties die erin voorkomen, en de namen van onze eigen stappen (zie "Geen ID's in het log").
10. Lezen van de uitkomst: per gallery de versie. Daarna zet de workflow per versie de einddatum en de tag `rise-source-version` (de exacte Windows-bronversie). Mislukt dat, dan is het een waarschuwing en geen fout.
11. De teststap na de build (zie hieronder), alleen als `postBuild.enabled` in de configuratie `true` is. Mislukt die, dan faalt de run en komt de versie niet op de lijst met goedgekeurde versies.
12. De feiten voor proef P-12 en de samenvatting (zie hieronder). Dat gebeurt ook als de run mislukt.

### Tijden

Een job op een door GitHub gehoste runner draait hoogstens 360 minuten. De getallen staan in `ImageBuild.Lib.ps1`, in de workflow en in het schema; `Test-BuildWorkflow.ps1` controleert dat ze bij elkaar passen.

| Onderdeel | Minuten | Waarom |
|---|---|---|
| de job `azure` | 360 | de grens van GitHub voor een job op een gehoste runner |
| de bouwstap (`mode: build`) | 270 | laat 80 minuten over voor het opruimen en de rest voor het uitchecken en aanmelden |
| de opruimstap | 80 | draait altijd na de bouwstap: 15 (annuleren en wachten op een eindstatus) + 20 (de `IT_`-groep na het verwijderen van het sjabloon) + 20 (de groep van de run) + 15 (de test-VM's een voor een verwijderen) + 2 (pauze voor het activiteitenlogboek) = 72 |
| het einde van de run | 255 | de bouwstap eindigt zelf 15 minuten voor het einde van zijn tijd, zodat de samenvatting er is en de laatste test-VM weg kan |
| `buildVm.buildTimeoutMinutes` (hoogstens) | 210 | 255 min 15 (voorbereiding: controles, uitrollen en validaties) min 30 (de verdeling naar de regio's en de controle erna) |
| een test-VM begint alleen met nog | 45 | anders faalt de run met "er is niet genoeg tijd", zonder een VM te maken |

De run kent zijn einde (`DeadlineUtc`). Elke wachtlus (de build, de replicatie, de VM-agent en de probe) stopt met een fout als de volgende pauze voorbij dat einde gaat. De wachttijd voor de build is hoogstens wat er nog over is; bij die limiet annuleert de run de build. Een test-VM die dan nog bestaat, verwijdert de run zelf (`finally`) en anders de opruimstap.

Bij de bouwmethode `vm` is `buildVm.buildTimeoutMinutes` de tijd vanaf het maken van de bouw-VM tot en met `generalize`; elke stap op de VM krijgt hoogstens wat er van die tijd en van de bouwstap over is, en een overschrijding stopt de build, verwijdert de bouw-VM en maakt niets in de galleries. Het wachten op de replicatie van de versies komt daarna en is begrensd door het einde van de run (255 minuten), niet door `buildTimeoutMinutes`. Reken voor een eerste volledige run met Windows Update en twee galleries op 2 tot 6 uur (de replicatie kan uren duren; de tweede gallery wordt pas gekopieerd als de eerste klaar is). Past dat niet in de 255 minuten, dan stopt de run zichzelf, is de bouw-VM weg en kan een versie nog repliceren: de herstelrun en de galleries tonen wat er staat. Een eerste rooktest zonder Windows Update en met een gallery (`image/config/rise-smoke.json`) kost ongeveer een uur.

Het opruimen annuleert eerst een build die nog draait (`az image builder cancel`) en wacht op een eindstatus voordat het sjabloon wordt verwijderd: een sjabloon dat wordt verwijderd terwijl de build draait, laat de build-VM en de staging-groep achter. Een build in de staat `Canceling` krijgt geen tweede aanvraag. Is er na de wachttijd geen eindstatus, dan blijft het sjabloon (en de groep van de run) staan en faalt de stap; de herstelrun ruimt het later op. Bij de bouwmethode `vm` is er geen sjabloon, geen Container Instance en geen `IT_`-groep: de opruimstap verwijdert de VM's in de groep van de run (de bouw-VM met zijn schijf en netwerkkaart, en de test-VM's) en daarna de groep, en meldt dat er geen sjabloon was.

### Valideren voor het uitrollen

Voor elke Bicep-uitrol (het bouwnetwerk, elke gallery, het sjabloon en de test-VM met zijn extensie) draait `az deployment group validate` met dezelfde naam, resource group, sjabloon en parameters als de uitrol. Validatie maakt niets. Een fout in het sjabloon of de parameters, zoals een verkeerde eigenschapsnaam, valt zo op voordat er iets is gemaakt: de run stopt dan met de foutcodes van Azure, de rolacties en, als de melding ze in een vaste vorm noemt, de naam van de onbekende eigenschap en het pad ernaartoe (zie "Geen ID's in het log"; de tekst van Azure staat er niet in) en de samenvatting noemt welke validatie mislukte. Bij de test-VM valideert de pipeline vóór de VM meetelt voor het budget.

Kan de dienst zelf niet valideren, dan is dat een waarschuwing en geen fout: de uitrol gaat door zonder die controle en de samenvatting zegt dat. Alleen deze signalen tellen als "de validatie kon niet draaien": een weigering van de actie `Microsoft.Resources/deployments/validate/action`, de foutcodes `ServiceUnavailable`, `InternalServerError`, `GatewayTimeout`, `RequestTimeout`, `TooManyRequests`, `NotImplemented` en `BadGateway`, en de soorten fout `ValidationNotSupported` (een melding dat validatie niet wordt ondersteund), `ConnectionError` en `Timeout`. De pipeline leest die uit de melding; ze toont de melding niet. Elke andere fout is een fout in het sjabloon of de parameters en stopt de run. Welke melding Azure echt geeft als validatie niet kan, is niet vastgesteld: de lijst is een aanname. De samenvatting noemt per uitrol `geslaagd`, `niet uitgevoerd` of `mislukt` en hoeveel er slaagden.

### Opruimen (laatste stap, `if: always()`)

`Invoke-ImageCleanup.ps1 -Mode Run` verwijdert alleen een groep die van deze run is: de tags `rise-owner=rise` en `rise-run=<dit run-ID>` moeten erop staan (een tag is te wijzigen, een naam kan ook iemand anders gelden). Is de groep niet te lezen, of mist een tag, dan weigert de stap (`GEWEIGERD` in de samenvatting) en verwijdert hij niets. Daarna verwijdert hij expliciet de VM's in de resource group van de run (de test-VM's, ook als de run mislukte of werd afgebroken), annuleert een build die nog draait en wacht op een eindstatus (zie "Tijden"), leest wat er in de staging-groep staat, verwijdert het sjabloon, wacht tot de `IT_`-groep weg is, controleert dat dat zo is en verwijdert daarna de resource group van de run. Blijft er iets staan, dan faalt de stap en staat het in de samenvatting. Een VM die niet expliciet te verwijderen is, staat in de samenvatting; de verwijdering van de groep neemt hem dan mee.

De samenvatting zegt of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep is geslaagd, welke soorten resources er voor en na in de staging-groep stonden en welke actie uit het activiteitenlogboek is mislukt. De Container Instance zit in een subnet van het bouwnetwerk. Een slot op de resource group van dat netwerk kan het opruimen ervan blokkeren. Dat staat niet in de documentatie, dus deze run meet het. De rol van de pipeline kan een slot niet verwijderen: staat de Container Instance er na het opruimen nog, dan hoort het slot bij de installatie en niet bij de pipeline.

### Herstelrun (`mode: cleanup`)

`Invoke-ImageCleanup.ps1 -Mode Leftovers` ruimt alleen op wat van dit project is, en alleen een groep die alles heeft: een naam in de vorm van een groep van een run (`rg-riseproof-image-<run-id>`, met `-<poging>` als laatste deel) of van een staging-groep (`IT_rg-riseproof-image-<run-id>_<sjabloon>_<GUID>`), de tag `rise-owner=rise`, een leesbare tag `rise-created-utc` die ouder is dan het gevraagde aantal uren, en een tag `rise-run` die bij het run-ID in de naam past. Geen enkele tag is genoeg, want een tag is te wijzigen. Een groep die iets mist, blijft staan en krijgt een opmerking in de samenvatting (met de naam als die de vorm van een naam heeft). Een leesbare leeftijd is altijd nodig, ook als het aantal uren 0 is: dat getal slaat alleen de leeftijdsgrens over, niet de vraag of de groep van dit project is. Ook hier gaan de VM's in zo'n groep eerst expliciet weg en wordt een lopende build eerst geannuleerd.

### Controle zonder iets te maken (`mode: check`)

Dit is de eerste Azure-run: gratis, en zonder iets te maken. De run leest en valideert alleen. Hij start de VM's niet, bouwt niets, maakt geen resource group en ruimt dus ook niets op: de stap "Ruim het sjabloon en de resource groups van deze run op" draait alleen bij `build`. De run laat zien of de installatie klopt voordat een build geld kost.

`Invoke-ImageBuild.ps1 -Mode check` doet, in deze volgorde:

| Controle | Wat | Met |
|---|---|---|
| Run | de ref is `refs/heads/main`, de commit-SHA is 40 tekens, `HEAD` is die commit en de werkmap is schoon | git |
| Zonder Azure | dezelfde controles als de job `offline`: configuratie, pakketten, manifest, Bicep | `bicep build` |
| Aanmelding en leesrechten | de aanmelding met OpenID Connect werkt en de identiteit kan de resource groups van het subscription lezen (alleen het aantal komt in het log) | `az group list` |
| Resource providers | de zeven providers staan op `Registered` | `az provider show` |
| Resource groups | de groepen van de galleries, van het bouwnetwerk (alleen `aib`, modus `own`) en van de identiteit (`rg-rise-aib-we`) bestaan en zijn van de installatie: de naam begint met `rg-rise`, de tag `rise-owner=rise` staat erop en bij een gallery of het bouwnetwerk ook `rise-purpose` (`gallery` of `image-network`). Bestaat een groep maar klopt dat niet, dan is de controle `mislukt` en wordt er niets naartoe gevalideerd. | `az group show` |
| Sloten (P-12) | naam en niveau van de sloten op de twee gallery-groepen en (bij `aib`) de netwerkgroep, alleen lezen. Een gallery-groep zonder `CanNotDelete` en een slot op de netwerkgroep krijgen een opmerking. Dat is geen fout. | `az lock list` |
| Validatie | elke gallery in haar eigen groep; bij `aib` ook het bouwnetwerk in de netwerkgroep en het Image Builder-sjabloon in de groep van de identiteit; bij `vm` geen van die twee, maar `build-vm.bicep` in de groep van de identiteit, met de exacte Marketplace-versie die de controle eerst leest en een willekeurig wachtwoord dat nergens wordt gebruikt | `az vm image show`, `az deployment group validate` |
| Schrijfantwoord | mag de identiteit van de workflow in de groepen schrijven? Zie hieronder. | afgeleid uit de validaties |

Elke controle heeft een van deze uitkomsten:

| Uitkomst | Betekenis |
|---|---|
| `gelukt` | de controle draaide en Azure of de configuratie is in orde |
| `mislukt` | de controle draaide en er is iets mis, bijvoorbeeld een groep die ontbreekt, een provider die niet op `Registered` staat, een fout in het sjabloon of een weigering wegens ontbrekende rechten |
| `niet beantwoord` | de controle kon niet draaien: de dienst kon niet valideren, of de controle is bewust overgeslagen (een validatie in een groep die er niet is; alle Azure-controles als de run of de configuratie niet klopt) |

De run is rood als een controle `mislukt` is. `niet beantwoord` is geen fout maar een open vraag. Een mislukte controle stopt de volgende niet. Alleen de controle van de run en de controles zonder Azure doen dat: zonder een geldige run of configuratie zijn er geen namen om te controleren, en dan gaat er niets naar Azure.

**Het sjabloon.** Een sjabloon hoort in de resource group van een run (`rg-riseproof-image-<run-id>`). Die groep bestaat nog niet en deze run maakt er geen. De controle valideert het sjabloon daarom in de groep van de identiteit, `rg-rise-aib-we`: die maakte de installatie al, en haar naam begint net als de groepen van een run met `rg-rise`. Kan de groep er niet zijn, dan valideert de controle het sjabloon niet en zegt dat (`niet beantwoord`). Het sjabloon `test-vm.bicep` valideert de controle niet: het hoort in de resource group van een run en verwijst naar een imageversie die er nog niet is.

**Mag de identiteit schrijven?** Dat is te beantwoorden zonder te schrijven met `az deployment group validate` op de gallery-groepen en de netwerkgroep. Learn zegt dat validate ook toetst of de aanroeper de resources in het sjabloon mag maken of wijzigen (`Preflight: Server-side validation before deployment`). Weigert Azure de uitrol wegens ontbrekende rechten, dan is het antwoord `mislukt` en noemt de samenvatting de groep en de rolactie. Weigert Azure niets, dan is het `gelukt`. Dat is een toets vooraf (best effort) en geen bewijs dat schrijven lukt. Learn zegt dat een preflight-controle op tenant- of managementgroepscope roltoewijzingen die via een managementgroep zijn geërfd niet altijd herkent, terwijl de echte uitrol ze wel eerbiedigt. Voor een uitrol in een resource group staat dat er niet. Of de preflight de roltoewijzingen van `id-rise-proof` herkent, is niet vastgesteld.

**Wat deze run niet laat zien.** Bij `aib`: of `id-rise-aib` (de identiteit van Image Builder) echt werkt: haar rechten zijn alleen in een echte build te zien. Bij `vm` is die identiteit niet nodig, maar ook dan geldt: of de bouw-VM start, of Run Command werkt, of sysprep slaagt en of de capture lukt, toont alleen een echte build (zie "Niet gemeten (bouwmethode vm)"). Verder het quotum en de beschikbaarheid van VM-maten, en de test-VM en de tests na de build.

**Alleen lezen, ook in de code.** Zolang de controle draait, weigert `Invoke-AzSafe` elke opdracht die niet lezen of valideren is (`Enable-AzSafeCheckOnly`). De controle gebruikt vijf opdrachten: `group list`, `group show`, `provider show`, `lock list` en `deployment group validate`, en bij `vm` ook `vm image show` (de exacte Marketplace-versie, alleen lezen). Een test controleert dat dit de enige opdrachten zijn die uitgaan, en dat de helper `group create`, `deployment group create`, `image builder run`, `vm run-command invoke` en de andere schrijfopdrachten weigert.

**De samenvatting** (`$GITHUB_STEP_SUMMARY`) heeft de uitkomst, een tabel met per controle `gelukt`, `mislukt` of `niet beantwoord` en een toelichting, de sloten, de rolacties die Azure weigerde, wat de controle niet laat zien, de volgende stap en de telling voor het budget: `RISE-BUDGET vms=0 eur=0.00`. Er staan geen ID's in.

## De bouwmethode vm

`buildMethod: vm` is de standaard. De pipeline bouwt dan zelf op een bouw-VM, zonder Image Builder. De reden (besluit van de eigenaar, 22 december 2026): Image Builder maakt een opslagaccount zonder firewall in de `IT_`-groep en gebruikt Azure Files (Learn, "Troubleshoot Azure VM Image Builder"), en de regels van een subscription kunnen de build-VM in de `IT_`-groep van buitenaf wijzigen. Een omgeving die elk opslagaccount dichtzet, past daar niet bij.

**Wat "geen opslag" hier betekent.** De bouwmethode `vm` maakt en gebruikt **geen opslagonderdeel van ons**: geen opslagaccount, blob, SAS, file share of private endpoint, geen `Microsoft.Storage`-resource in de Bicep-bestanden, en bij Run Command nooit een `scriptUri`, `outputBlobUri` of `errorBlobUri`. Een test (`Test-BuildBicep.ps1`) eist dat er in de Bicep-bestanden van deze methode geen opslagwoorden staan, en `Test-BuildVm.ps1` dat geen `az`-aanroep en geen script er een noemt. Wat Azure zelf beheert, valt daar buiten en is niet onze keuze: de beheerde boot diagnostics van de VM (zonder opslagaccount van ons) en de gast-status van Trusted Launch (bij de test-VM). De managed disks en de imageversies zijn Azure-resources; de opslag daaronder beheert Azure, en de pipeline maakt daarvoor geen account, sleutel of toegangsregel.

### De stappen van een run

`Invoke-VmImageBuild` (in `VmBuild.Lib.ps1`) doet na de controles en de groep van de run:

| Stap | Wat |
|---|---|
| Marketplace-versie | `az vm image show` geeft de exacte versie voor `latest` (of de vaste versie uit de configuratie), en de image moet uitdrukkelijk Gen2 zijn (`hyperVGeneration` `V2`; een lege of andere waarde is een fout). De versie komt in de samenvatting, in de tags van de bouw-VM en als tag `rise-source-version` op elke imageversie. |
| bouw-VM | `build-vm.bicep` (eerst gevalideerd, dan uitgerold) in de groep van de run: een eigen VNet met een subnet met een eigen NSG zonder regels in dezelfde aanvraag (zie "Bouwnetwerk"), een NAT gateway met een Standard publiek IP, een netwerkkaart zonder openbaar IP, `defaultOutboundAccess: false`, Windows 11 uit de Marketplace met de exacte versie van hierboven, `licenseType: Windows_Client`, een schijf en netwerkkaart met `deleteOption: Delete`, een willekeurig beheerderswachtwoord (nooit in een log, op dezelfde manier als bij de test-VM) en geen identiteit, geen extensie en geen opslagonderdeel van ons. Het beveiligingstype is standaard (zie hieronder). |
| VM-agent en boottijd | wachten tot de VM-agent `Ready` is en de boottijd vastleggen (`RISE-BOOT`). |
| de stappen van besluit 13 | dezelfde geordende lijst als de customizers van `image-template.bicep` (`Get-ImageBuildStepList`; `Test-BuildBicep.ps1` toetst dat namen, soorten en volgorde gelijk zijn): `restart-before-updates`, `windows-update`, `restart-after-updates`, `verify-windows-build`, `file-install-payload`, `install-payload`, `install-packs`, `file-install-payload-final`, `install-payload-final`, en de stappen na de pakketten (`shell`, `policy`, `firstboot`, `lockdown`, elk als File- en PowerShell-stap). Een herstart is `az vm restart`; een File-stap downloadt in de VM; een PowerShell-stap draait als Run Command, als SYSTEM; Windows Update draait in passes. |
| extensies | zie "Extensies die het beleid op de bouw-VM zet". |
| vastleggen | wachten tot de bouw-VM minstens 25 minuten bestaat, de extensies van het beleid weg (de laatste verwijderronde), het bouwaccount weg (`remove-build-account`), `Prepare-Capture.ps1` (sysprep), daarna alleen nog lezen via ARM: de extensies controleren (een extensie van een beleid stopt de build), `az vm deallocate`, wachten op `PowerState/deallocated`, `az vm generalize`. |
| versies | een versie met `--virtual-machine` in de eerste gallery, met ook de regio van elke latere gallery als replica, wachten op `Succeeded` en op `Completed` in elke doelregio, dan de kopie voor de tweede gallery. Zie "De versies". |
| de VM weg | de bouw-VM wordt expliciet verwijderd, ook na een fout (`finally`), voor de metadata, de tests en de samenvatting. |
| daarna | einddatum en bronversie als tag, de tests na de build, de samenvatting en het opruimen: zoals bij `aib`. |

De duur van elke stap staat in de samenvatting, met het aantal Run Commands en het grootste script.

### Diagnosemodus: `buildVm.continueAfterStepFailure`

Elke run kost de eigenaar een klik en toont bij de eerste fout alleen die fout. Met `buildVm.continueAfterStepFailure: true` (standaard `false`; aan in `image/config/rise-smoke.json`; alleen bij `buildMethod: vm`, de preflight weigert hem bij `aib`) gaat de build na een mislukte stap door, zodat een run alle fouten laat zien:

- **Een stapfout** is een stap die klaar is en een afsluitcode anders dan 0 gaf (`executionState` `Succeeded` of `Failed` met `EXIT=<code>`), een stap die klaar is (`Succeeded` of `Failed`) maar waarvan de uitvoer niet met `EXIT=` eindigt (reden `uitvoer onvolledig`, met de `exitCode` van de Run Command in de melding; alleen als de boottijd van de VM nog dezelfde is, die de pipeline daarvoor met een Run Command leest), en Windows Update dat geen resultaatregel `RISE-WU` gaf, geen voortgang maakte of na `maxPasses` niet klaar was. De pipeline legt de naam, de afsluitcode en de laatste regels vast en draait de volgende stappen toch.
- **Een fout van de omgeving** breekt altijd af, ook in de diagnosemodus: een Run Command die niet start, niet eindigt (tijdslimiet) of is geannuleerd, een onderbroken stap of een herstart die de pipeline niet deed (een veranderde boottijd, ook bij een uitvoer zonder `EXIT=`), het lezen van de boottijd, een verkeerd beveiligingstype, extensies die blijven terugkomen en een tekort aan bouwtijd. Zonder diagnosemodus is ook een uitvoer zonder `EXIT=` zo'n fout (`onderbroken`), nu met de `exitCode` van de Run Command in de melding.
- **Na de laatste stap** draait de pipeline in diagnose nog het opruimen van het bouwaccount en `Prepare-Capture.ps1`, met de labels `diagnose-remove-build-account`, `diagnose-file-prepare-capture` en `diagnose-prepare-capture`, om te zien of sysprep als tijdelijk account werkt. Daarvoor gelden dezelfde regels als bij het vastleggen: de minimumleeftijd van de bouw-VM, de laatste verwijderronde van de extensies en daarna de controle van de extensies (alleen lezen). Een mislukking in dit deel wordt vastgelegd en stopt de run niet.
- **Nooit een versie en nooit een test-VM:** geen `deallocate`, geen `generalize`, geen `az sig image-version create`. De groepen van de galleries hebben sloten, dus een versie is niet door de pipeline te verwijderen. De bouw-VM gaat weg, zoals altijd.
- **Het eind:** de run eindigt als mislukt (`De build mislukte in N stap(pen): ...`). De samenvatting heeft een blok "Mislukte stappen" met per stap de afsluitcode en de laatste regels van de VM, en markeert de stappen die na een fout draaiden als "na eerdere fout uitgevoerd (alleen diagnose)". Zonder de diagnosemodus staat het blok er ook, voor de ene stap die de build stopte.

`Test-BuildVm.ps1` toetst dit met de nep-`az`: de stappen na de fout, de diagnosestappen, dat er niets wordt vastgelegd en geen test-VM ontstaat, de samenvatting, en dat een fout van de omgeving nog steeds afbreekt.

### Run Command: managed in plaats van `invoke`

De keuze volgt uit Learn ("Run scripts in a Windows VM in Azure using managed Run Commands" en de pagina over de oorspronkelijke Run Command). De oorspronkelijke actie (`az vm run-command invoke`, wat de test-VM gebruikt) kan een lopend script niet annuleren, heeft hoogstens 90 minuten, en geeft een resultaat dat van de uitgaande verbinding van de VM afhangt. Een managed Run Command is een resource van de VM en biedt een eigen time-out per script, asynchrone uitvoering en lange scripts (uren), en de staat staat in de instance view van de resource. Daarom gebruikt de bouwmethode `vm` managed Run Commands:

- `az vm run-command create --script @<bestand> --timeout-in-seconds <n> --async-execution true --no-wait`, daarna `show --instance-view` pollen (elke 20 seconden) en na het lezen `delete --yes --no-wait`. Er staan hoogstens 25 Run Commands per VM (Learn); de pipeline verwijdert elk na het lezen, ook na een fout, en de tests toetsen dat er na elke stap en na de hele run geen blijft staan.
- Alleen een inline script in een bestand, nooit een URL en nooit een blob. De pipeline weigert een script met tekens buiten ASCII en een script van meer dan 200000 tekens (Learn noemt geen plafond; de grens is een eigen veiligheid). Het inline deel blijft klein: een bestand voor de VM komt via een File-stap, waarin de VM het zelf downloadt van `raw.githubusercontent.com` bij de vaste commit en de SHA-256 controleert (drie pogingen; een andere controlesom verwijdert het bestand en stopt de build).
- **Slagen betekent drie dingen:** `executionState` is `Succeeded`, `exitCode` is 0 en de laatste regel van de uitvoer is `EXIT=0`. `provisioningState` `Succeeded` zegt niets over het script (Learn). Elk script heeft hetzelfde omhulsel: het schrijft `RISE-BOOT` (de boottijd bij begin en einde), `RISE-STEP` (de naam en de afsluitcode) en als allerlaatste regel `EXIT=<code>`. Een uitvoer zonder die regel geldt als onderbroken.
- Run Command geeft hoogstens de laatste 4 KB uitvoer terug (Learn). De scripts schrijven daarom een korte resultaatregel (`RISE-WU`, `RISE-CAPTURE`, `RISE-FOLDERS`) vlak voor `EXIT=`. Bij een mislukte stap toont het log de laatste regels van de VM, zonder ID's en zonder het wachtwoord. Bij een uitzondering schrijft het omhulsel na `FOUT: <melding>` ook `PLEK: <bestand>:<regel> <de regel zelf>` (het bestand zonder map) en `STAPEL: <de eerste drie regels van de aanroepstapel>` (zonder mappen), elk in ASCII en hoogstens 190 tekens, zodat een fout direct naar de regel wijst.
- **Alle uitvoer van een stap gaat als tekstregels door het omhulsel (`Write-RiseText`).** In run 2 (de eerste echte run met de stap `shell`) verdwenen de tabel en de regels `RISE-BOOT`, `RISE-STEP` en `EXIT=`: `Build-Shell.ps1` gaf een object (`pscustomobject`) terug, en alleen de regel van `Write-Host` bleef over. Lokaal gemeten in Windows PowerShell 5.1: een object op de pijplijn laat de uitvoer vasthouden voor de opmaak van een tabel; wat vastzit, wordt pas weggeschreven na ongeveer 300 milliseconden of aan het einde van de pijplijn, en stopt het script eerder met `exit`, dan verdwijnt het samen met alle regels erna. De opdrachten van het omhulsel na de stap (`Remove-Item`, `Get-CimInstance`) halen die 300 milliseconden op een trage machine toevallig, op een snelle VM waarschijnlijk niet (afgeleid, niet op de VM gemeten). Het omhulsel maakt daarom elk object apart tot tekst (`Out-String` met een vaste breedte van 200, dus zonder de host te vragen) voordat het de uitvoer van het hele script bereikt, laat tekst zoals ze is, en schrijft **geen lege regels, geen tekens buiten ASCII en geen staartspaties**. Dat laatste voor het geval de agent van Run Command de uitvoer bij een lege regel afkapt: een tabel begint met een lege regel, en ook dat is niet uit te sluiten zonder op de VM te meten. `Build-Shell.ps1` schrijft in de stap alleen tekst; het object komt alleen terug met `-PassThru`, voor de tests. `Test-BuildVm.ps1` draait het echte omhulsel in een kindproces van Windows PowerShell 5.1 met de uitvoer naar een bestand (object, veel uitvoer, `Write-Host` door tekst, `exit 3`) en eist dat `RISE-BOOT`, `RISE-STEP` en `EXIT=<code>` er als laatste regels in staan.
- **Een herstart gebeurt nooit binnen een Run Command en nooit gelijktijdig met er een.** Er draait een command per boot. De herstart doet de orchestrator (`az vm restart`), die wacht op een veranderde boottijd én een VM-agent die `Ready` is, en dan pas het volgende command start. Een script dat zelf een herstart veroorzaakt of een VM die onverwacht herstart (de boottijd verschilt van die van de sessie of van het begin van het script) laat de stap mislukken. Wat Run Command doet als de VM midden in een script herstart, staat niet in Learn; de opzet vermijdt het daarom.

### Windows Update

`Update-Windows.ps1 -Apply -ExcludeTitle <patronen> -Limit <n> -AcceptEula` draait een pas (zoeken, downloaden, installeren) en schrijft als laatste resultaatregel `RISE-WU {"installed":N,"failed":M,"remaining":R,"rebootRequired":true|false}`. `-AcceptEula` staat er altijd bij: zonder slaat het script een update met een gebruiksrechtovereenkomst over en telt die als `remaining`, waarna de lus vastloopt. De pipeline herhaalt na een herstart (en zonder herstart als er iets overbleef) tot een pas **niets installeerde, `remaining` 0 meldde en geen herstart vroeg**: dat is een verse zoekactie, geen aftrekking van de vorige pas, want een geïnstalleerde update kan nieuwe updates meebrengen. Dat zijn hoogstens `windowsUpdate.maxPasses` passes (standaard 6) en binnen de tijd van de bouw. Een pas die niets installeert terwijl er nog iets te doen is, een ontbrekende resultaatregel en een overschreden aantal passes (ook als elke pas iets bleef installeren) laten de build mislukken; `failed` groter dan 0 is een waarschuwing. De uitgesloten titels zijn `*Preview*` en `*Feature update*`. Met `windowsUpdate.enabled: false` slaat de build de stap en de herstarten eromheen over (een rooktest). Daarna controleert `verify-windows-build` het buildnummer, zoals hierboven beschreven.

### Het contract met de VM-scripts

De runtime-bijdrage schrijft `image/build/vm/Update-Windows.ps1` en `Prepare-Capture.ps1`; ze staan op main (PR #30) en de pipeline bouwt ertegen. `Test-BuildVm.ps1` toetst het contract tegen de echte scripts: ze parsen in Windows PowerShell 5.1, de parameters die de pipeline meegeeft bestaan (`-Apply -ExcludeTitle -Limit -AcceptEula` en `-Apply`), `Prepare-Capture.ps1` krijgt `-RequireProfileRemoval` niet mee, de `ImageState` die het script afwacht is die waarop de pipeline beslist, en de resultaatregels `RISE-WU` en `RISE-CAPTURE` hebben de vorm die de pipeline leest. Ontbreekt `Prepare-Capture.ps1` (of, met Windows Update, `Update-Windows.ps1`), dan stopt de preflight met een melding. De pipeline roept de scripts aan met de URL bij de vaste commit en de SHA-256 die `ImageBuild.Lib.ps1` berekent: dezelfde werkwijze als bij de stappen na de pakketten. Het omhulsel van elke stap (zie "Run Command: managed in plaats van `invoke`") zet zijn eigen `RISE-BOOT`, `RISE-STEP` en `EXIT=` achter wat het script schrijft; dat `Update-Windows.ps1` zelf ook `EXIT=` schrijft, doet er niet toe, want alleen de laatste regel telt.

`Prepare-Capture.ps1 -Apply` legt sysprep vast, zo:

- Het controleert dat er geen herstart wacht, maakt een tijdelijk lokaal beheerdersaccount (het wachtwoord ontstaat in het script en komt nooit in een uitvoer) en voert `sysprep.exe /oobe /generalize /quiet /quit` uit in een verhoogde geplande taak als dat account (logontype `Password`, de standaard; `S4U` is een optie die de pipeline niet gebruikt). Learn zegt dat sysprep niet onder het SYSTEM-account mag draaien, ook niet via Task Scheduler of PSExec ("Sysprep Overview"), en dat `/mode:vm` alleen voor identieke hardware is (de opties van de opdrachtregel).
- Het wacht tot de `ImageState` `IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE` bereikt is (hoogstens ongeveer 20 minuten; bij een gestopt proces zonder die staat meldt het een fout met de laatste regels van `Panther\setuperr.log`), ruimt dan de taak en het account op, probeert het profiel te verwijderen en schrijft de laatste resultaatregel `RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}`.
- De VM sluit zelf **niet** af. De pipeline legt daarna `az vm deallocate` op, wacht tot de power state `deallocated` is (hoogstens 15 minuten) en doet `az vm generalize`. "Stopped" is nooit bewijs: alleen die resultaatregel telt, met `ok` waar en precies die `state`. Een andere uitkomst laat de build mislukken, zonder deallocate en zonder versie.
- De bouw-VM heeft een eigen beheerdersaccount (`risebuilder`), waarmee Azure de VM inricht. `Prepare-Capture.ps1` verwijdert alleen zijn eigen tijdelijke account (`rise-sysprep`); het account van de bouw zou na sysprep in het image blijven en in elke VM eruit staan. Daarom draait de pipeline vlak voor `Prepare-Capture.ps1` een eigen stap `remove-build-account` (Run Command als SYSTEM, alleen cmdlets). De stap werkt op de **SID**, niet op de naam: ze leest de SID van `risebuilder` vóór het verwijderen, weigert een SID die niet van een gewoon lokaal account is (het laatste deel kleiner dan 1000: `-500` is de ingebouwde beheerder) en verwijdert dan het account met `Remove-LocalUser -SID`, de profielen via `Win32_UserProfile` op die SID (en op een pad dat op de naam eindigt) en elke map `risebuilder` of `risebuilder.<achtervoegsel>` in `Users` op de systeemschijf. **Blijft er daarna een account, een profiel of een map staan, dan mislukt de stap** (afsluitcode 1): geen waarschuwing waarmee de build doorgaat. De stap is geslaagd als het account er al niet meer was en er ook geen profiel of map van over is. Ze raakt `rise-sysprep` niet (haar patronen eindigen op `risebuilder`, en die map bestaat dan nog niet: de stap draait vóór `Prepare-Capture.ps1`); `Test-BuildVm.ps1` laat dat zien met een map `rise-sysprep` naast de map van het bouwaccount. De VM wordt niet via dit account beheerd (Run Command draait als SYSTEM), dus het verdwijnen ervan raakt de rest van de build niet. De test-VM controleert het resultaat (zie "Image-controle op de test-VM"). Of die cmdlets na de lockdown werken, is niet gemeten.

**De waarschuwing over het profiel van `rise-sysprep`.** `Prepare-Capture.ps1` meldt `WAARSCHUWING: het profiel van rise-sysprep blijft als losse map in het image staan ...` als het profiel van het tijdelijke account na sysprep geladen blijft en niet te verwijderen is (gemeten op de runner, zie `image/build/vm/README.md`; taak en account zijn dan wel weg en `ImageState` klopt). Dat is geen mislukking: de laatste regel is dan nog `RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}` met afsluitcode 0, en de pipeline beslist op die regel en die afsluitcode, niet op de waarschuwing. Ze logt elke regel `WAARSCHUWING` van elk script op de VM (hoogstens vijf per stap, zonder ID's, ingekort en zonder dubbelen; een Run Command geeft alleen de laatste 4 KB uitvoer terug) en zet ze als `Waarschuwing` in de samenvatting. De pipeline gebruikt `-RequireProfileRemoval` niet, want dat maakt er een mislukking van. Wat er in het image achterblijft, is een losse map `rise-sysprep` (of met het achtervoegsel `.COMPUTERNAAM`) onder `Users`: de eerste start van de examen-VM ruimt zo'n verweesd profiel op (alleen een lokale SID, een account dat niet meer bestaat, niet geladen, zonder koppelingen te volgen) en de probe heeft er een controle bij (`captureLeftoverProfile`, reden `capture-leftover-profile`). De test-VM bewijst dat: na de eerste start, de herstart en de registratie moet de probe die check waar geven en mag er geen map `rise-*` meer onder `Users` staan (punt 6 van de image-controle); een afwijking laat de test mislukken, zodat de versie niet op de goedgekeurde lijst komt. Op de bouw-VM kijkt de pipeline daar na sysprep niet naar, want ze schrijft en leest daar niets meer in de gast.

### Extensies die het beleid op de bouw-VM zet

Het beleid van de omgeving kan op de bouw-VM Guest Configuration en een systeemidentiteit zetten (de rij "Extensies en identiteiten door beleid" onder "Beleid van de omgeving"). Zo'n extensie hoort niet in het image. De pipeline:

- leest de extensies (`az vm extension list` en de instance view) en verwijdert alles wat niet van ons is, **via ARM** (`az vm extension delete`), nooit met een Run Command. Van ons is alleen de Run Command-extensie (de naam, het type of de uitgever bevat `RunCommand`): dat is platformsoftware die de RISE-engine op elke examen-VM ook gebruikt, en de pipeline heeft haar nodig. Een andere extensie van het platform (uitgever `Microsoft.CPlat.Core`, zoals `WindowsPatchExtension`) verwijdert de verwijderronde dus ook; de controle na `Prepare-Capture.ps1` (hieronder) laat platformsoftware wel toe;
- wacht tot de instance view ze niet meer toont en de VM-agent weer `Ready` is, wacht dan 60 seconden en kijkt nog eens, voor het geval het beleid ze terugzet. Komt er een terug, dan verwijdert de pipeline ze opnieuw, hoogstens drie keer; daarna stopt de build met een duidelijke fout en wordt er niets gepubliceerd;
- doet dat **voor de eerste stap met pakketten** en **vlak voor `Prepare-Capture.ps1`**. De laatste ronde begint pas als de bouw-VM **minstens 25 minuten bestaat** (gerekend vanaf het einde van de uitrol): het beleid zet Guest Configuration pas ongeveer 10 tot 15 minuten na het maken op de VM, en een regel die later nog binnenkomt, mag niet na deze ronde komen. De pipeline wacht het restant (binnen de bouwtijd; is die te kort, dan stopt de build vóór er iets is vastgelegd). Deze laatste ronde controleert ook dat er geen map van een extensie met bestanden in `C:\Packages\Plugins` staat (zo'n map zou in het image komen; de build stopt als ze er na vijf minuten nog is);
- **schrijft na `Prepare-Capture.ps1` niets meer in de gast.** Een extensie verwijderen laat de VM-agent in de gast werken (de handler wordt verwijderd, er komen bestanden en logs bij), en dat zou na sysprep in het image komen. Na `Prepare-Capture.ps1` en vóór `deallocate` is er daarom alleen een **controle via ARM, alleen lezen**: staat er dan een extensie van een beleid (alles behalve de Run Command-extensie en wat van het platform komt, uitgever `Microsoft.CPlat.Core`), dan stopt de build met een duidelijke fout, zonder iets te verwijderen, te generaliseren of te publiceren. De samenvatting noemt per moment wat er stond en wat is verwijderd;
- kan een systeemidentiteit die het beleid zet niet verwijderen met de toegestane opdrachten. Dat de identiteit na generalize niet in het image komt, is niet gemeten.

**Restrisico (bewust aanvaard).** De mappen en logs van de Run Command-extensie zelf blijven in het image: `C:\Packages\Plugins\Microsoft.CPlat.Core.*` en `C:\WindowsAzure\Logs\Plugins\Microsoft.CPlat.Core.RunCommandWindows`. Het is platformsoftware die de pipeline nodig heeft tot en met sysprep, en de RISE-engine gebruikt Run Command ook op elke examen-VM. De scripttekst die in die logs kan staan, staat al in de openbare repository, en de scripts schrijven geen geheimen (het wachtwoord van de bouw-VM komt nooit in een script of uitvoer). De test-VM laat de map van de Run Command-extensie (en die van de Entra-join) toe en meldt elke andere map in `C:\Packages\Plugins` die ouder is dan de uitrol van de VM als afwijking, ook de map van een andere extensie van het platform.

### Het beveiligingstype: standaard, geen Trusted Launch

De bouw-VM is Gen2 met het standaard beveiligingstype: `build-vm.bicep` laat `securityProfile` weg. Learn ("Trusted launch", de paragraaf over Trusted Launch-images) zegt dat een capture van een Trusted Launch-VM de VM guest state bevat, een imagedefinitie met `SecurityType` `TrustedLaunch` vraagt en alleen Trusted Launch-VM's geeft. Een standaard-Gen2-bron in een `TrustedLaunchSupported`-definitie (wat `gallery.bicep` maakt) laat beide toe, en dat is ook de route van Image Builder. De test-VM blijft Trusted Launch (Secure Boot en vTPM) en komt uit de gallery-versie. Omdat een subscription Trusted launch als standaard kan instellen (`TrustedLaunchByDefaultPreview`), leest de pipeline na de uitrol `securityProfile.securityType`: is het `TrustedLaunch`, dan stopt de build voordat er een stap draait. Kan het type niet worden gelezen, dan stopt de build ook (fail closed): zonder die controle is niet te weten of de capture bij de imagedefinitie past. Hetzelfde geldt voor de generatie van de Marketplace-image: `hyperVGeneration` moet uitdrukkelijk `V2` zijn, een lege waarde is een fout.

### De versies

- Eerst **een** versie in de eerste gallery, met `az sig image-version create --virtual-machine <ID van de bouw-VM>`. De regio van de bouw-VM staat altijd in `--target-regions` (vorm `regio=aantal`; Learn: de thuisregio van de bron). Ook de `location` van elke latere gallery komt als doelregio in die eerste versie, met 1 replica (en elke doelregio van die gallery die er nog niet in staat): Learn (`azure/virtual-machines/image-version`) eist dat de regio of replica van de bronversie en de doelregio dezelfde zijn, en zonder die replica faalt de kopie aan het einde van de run. Dat is een extra replica per regio (kosten: een extra schijfkopie in die regio, zolang de versie bestaat). De versie krijgt `--exclude-from-latest true` en de tags van de run (met `rise-source-version`); het versienummer is het volgende `jjjj.m.n` en de einddatum zet de pipeline na de build, zoals bij `aib`. De aanroep gebruikt `--no-wait`: de pipeline leest zelf `provisioningState` en `ReplicationStatus` van elke doelregio (`az sig image-version show --expand ReplicationStatus`).
- **Pas als elke doelregio van de eerste versie uitdrukkelijk `Completed` meldt** (en `provisioningState` `Succeeded` is), maakt de pipeline de kopie. Geen replicatiestatus voor een bronversie is niet klaar: de pipeline wacht tot de tijd op is en stopt dan, zonder te waarschuwen en toch door te gaan. Alleen een versie waar geen kopie van komt (een configuratie met een gallery) houdt de waarschuwing als Azure geen status meldt.
- Dan pas de tweede gallery, met `--image-version <ID van de eerste versie>` en `--replication-mode Full`: een kopie van de eerste versie, niet een tweede capture van de VM. Twee `--virtual-machine`-captures tegelijk gebeuren nooit.
- De versies blijven `excludeFromLatest` tot de tests slagen, en de test-VM gebruikt de resource-ID van de versie, nooit `latest`. De pipeline zet `excludeFromLatest` na de tests niet om: de goedkeuring van een versie is een besluit van de eigenaar (zie "Open punten").
- Een versie die `Failed` wordt, niet gemaakt kan worden of niet op tijd klaar is, stopt de build. De pipeline annuleert geen versie; de samenvatting toont de staat per gallery en de gallery's staan buiten de groep van de run, dus het opruimen raakt ze niet.

### Image-controle op de test-VM

De tests na de build hebben een extra stap, `image-controle`, een goedkope Run Command op de test-VM (alleen cmdlets en `net.exe`, dus ook in Constrained Language Mode). Een afwijking laat de test mislukken (de versie komt niet op de goedgekeurde lijst); wat niet te lezen was, is `niet gemeten` en geeft een waarschuwing. De samenvatting noemt elk punt apart:

1. de computernaam is nieuw (de naam van de uitrol, niet die van de bouw-VM);
2. het beheerdersaccount van de bouw (`risebuilder`) staat niet in de lokale gebruikers en niet in de groep Administrators;
3. er is geen ander lokaal account of lid van Administrators dan de ingebouwde accounts, het beheerdersaccount van de test-VM en wat `postBuild.allowedLocalUsers` toestaat (zo valt ook het tijdelijke sysprep-account op);
4. in `C:\Packages\Plugins` staat geen map van Guest Configuration of een andere beleidsextensie die ouder is dan de uitrol van de VM (de Run Command-extensie en de Entra-join mogen);
5. de service `cdrom` heeft `Start` 1;
6. geen resten van het vastleggen: er staat geen map `rise-*` onder `Users` (het profiel van `rise-sysprep` is na de eerste start opgeruimd, zie "De waarschuwing over het profiel van `rise-sysprep`") én de probe-check `captureLeftoverProfile` is waar. Beide metingen zijn nodig: meldt de probe de check niet, of kon het script de map `Users` niet lezen, dan is het punt `niet gemeten`; een van de twee die afwijkt, is een afwijking. De controle draait na de eerste start, de herstart en de registratie, op de laatste meting van de probe.

### Niet gemeten (bouwmethode vm)

De eerste echte run (22 december 2026, `rise-smoke.json`) liep tot en met `install-payload`; `install-packs` faalde (zie "Install-Packs.ps1"; hersteld en getoetst). Run 2 (main 578c800, met de diagnosemodus) kwam verder: `install-packs` slaagde (7,2 minuten), `file-install-payload-final`, `install-payload-final` en `file-shell` waren in orde en `RiseShell.exe` werd gebouwd (0,4 minuut), maar van de stap `shell` verdween de pijplijnuitvoer van het omhulsel (zie "Alle uitvoer van een stap gaat als tekstregels door het omhulsel"; hersteld en getoetst). Wat daarna komt, is niet in Azure gedraaid; de volgende run toont het, en met de diagnosemodus (zie hierboven) ook meer dan een fout per run.

- **Waarom de uitvoer op de VM verdween.** Dat een object op de pijplijn in Windows PowerShell 5.1 de uitvoer na de tabel laat verdwijnen als het script snel met `exit` stopt, is lokaal gemeten, en de reproductie van de coördinator (een script met `Write-Host`, een object en `exit 0`, met de uitvoer naar een bestand) laat precies de uitkomst van run 2 zien. Dat het omhulsel op de VM daardoor de uitvoer verloor, is een afleiding: lokaal spoelen `Remove-Item` en `Get-CimInstance` van het omhulsel de uitvoer meestal toevallig leeg, en dat ze op de VM sneller waren, is niet gemeten. Of de agent van Run Command de uitvoer ook bij een lege regel of bij tekens buiten ASCII afkapt, is niet gemeten; het omhulsel schrijft daarom geen lege regels en alleen ASCII. Toont een volgende run weer een uitvoer zonder `EXIT=`, dan staat in de melding de `exitCode` van de Run Command.
- **De stappen na `shell` op een echte bouw-VM**: `policy`, `firstboot` en `lockdown` (elk als File- en PowerShell-stap), en `Prepare-Capture.ps1` na de lockdown. De scripts zijn op de runner van GitHub gedraaid (de live tests), niet op een bouw-VM. De schrijvende paden van `Lockdown.ps1` zijn nergens echt gedraaid.
- **`sfc /verifyonly` op de bouw-VM**: de duur en de uitkomst (de eerste echte run kwam er niet aan toe). Op de wegwerp-runner van GitHub (Windows Server 2025, live test `Live-InstallPacks.vm.ps1`, 22 december 2026) duurde `Install-Packs.ps1 -Apply` met `rise-testapp` 227 seconden, met twee inventarissen, de compiler en `sfc /verifyonly`, en vond sfc geen schendingen. Dat zegt niets over de bouw-VM.
- **Run Command over een herstart heen.** De opzet herstart nooit binnen een command, dus wat Run Command bij een herstart doet, is niet nodig en niet gemeten. Of een command dat vlak voor een herstart is gelezen en verwijderd, geen restanten achterlaat, ook niet.
- **De vorm van `az vm run-command show`.** De pipeline leest `instanceView.executionState`, `exitCode`, `output` en `error`, en kent zowel de platte vorm als de vorm met `properties`. Welke vorm de CLI geeft, is gelezen in de referentie en niet uitgevoerd. De vlag voor de instance view is `--instance-view` (een vlag zonder waarde): `--expand` bestaat bij deze opdracht niet, wat `az vm run-command show --help` op 22 december 2026 toonde (zie "Controle van de vlaggen van az"). Of de Run Command-extensie in `az vm extension list` verschijnt (en onder welke naam), en het pad `C:\Packages\Plugins\<uitgever>.<type>`, zijn aannames.
- **Sysprep als tijdelijk beheerdersaccount na de lockdown.** De lockdown past gebruikersrechten aan; of een tijdelijk lokaal account daarna nog een geplande taak kan draaien en sysprep kan starten, controleert de runtime-bijdrage in `Prepare-Capture.ps1`. De werkelijke duur van sysprep is niet gemeten.
- **Het profiel van `rise-sysprep` en de opruiming door de eerste start.** Dat het profiel op de runner geladen blijft staan, is door de runtime-bijdrage gemeten. Of dat op een echte bouw-VM ook zo is (en dus of de waarschuwing komt), of de eerste start van een echte examen-VM de map verwijdert en of de probe-check `captureLeftoverProfile` daar waar wordt, is niet gemeten: de eerste echte test-VM toont het via punt 6 van de image-controle. Dat de taak `RISE Sysprep` weg is, controleert `Prepare-Capture.ps1` zelf; de test-VM meet die taak niet apart.
- **De tijdelijke map van SYSTEM tijdens `Prepare-Capture.ps1`.** Het script wist de inhoud van `C:\Windows\Temp` (en van de tijdelijke map van SYSTEM) vlak voor sysprep en wist zichzelf niet. Het omhulsel van de pipeline heeft daar zijn eigen bestand (`rise-run.ps1`); PowerShell leest een script in zijn geheel en houdt het bestand niet open, dus het verdwijnen ervan hoort de stap niet te raken. Gemeten is het niet.
- **Capture van een standaard-Gen2-VM naar een imagedefinitie met `TrustedLaunchSupported`**, en of de versie daarna als Trusted Launch-VM start (dat toont de test-VM).
- **De kopie naar de tweede gallery** met `--image-version` en `--replication-mode Full`: de vlaggen staan in de referentie van Azure CLI. Dat de kopie slaagt, en dat een extra replica van de eerste versie in de regio van de tweede gallery daarvoor genoeg is (de regel staat in Learn), is niet gemeten. De pipeline wacht tot elke doelregio van de eerste versie `Completed` meldt, en behandelt het ontbreken van een replicatiestatus voor die versie als niet klaar. De extra replica kost opslag in die regio, zolang de versie bestaat.
- **`--no-wait` met zelf pollen** van de versie, en dat `ReplicationStatus` per regio zo heet als de pipeline leest (de weergavenaam van de regio wordt kleine letters zonder spaties).
- **Beheerde boot diagnostics** (door Azure beheerd, zonder opslagaccount van ons) en `enableAutomaticUpdates: false` op de bouw-VM: of de omgeving ze toelaat, en of de laatste instelling invloed heeft op de Windows Update-API, is niet gemeten.
- **Het beleid.** Wat het beleid van de omgeving op de bouw-VM zet (extensies, identiteit), en hoe snel het terugkomt, is gelezen en niet gemeten. De wachttijd van 60 seconden na een verwijdering en de minimumleeftijd van 25 minuten van de bouw-VM voor de laatste verwijderronde zijn aannames (Guest Configuration komt ongeveer 10 tot 15 minuten na het maken). Komt er na `Prepare-Capture.ps1` toch een extensie van een beleid bij, dan stopt de build; hoe vaak dat gebeurt, is niet gemeten.
- **De patchstand van Windows 11 25H2.** De pipeline controleert na Windows Update alleen het hoofdnummer van de build (`verify-windows-build`), niet de revisie. Of de revisie van de Marketplace-image, na de updates van de build, aan de eisen van het examen voldoet (patch-compliance), is niet getoetst.
- **`TrustedLaunchByDefaultPreview`.** Of het subscription Trusted launch als standaard instelt, is niet gelezen; de pipeline leest het resultaat na de uitrol.
- **De tijd.** Een eerste volledige run duurt naar schatting 2 tot 6 uur en kan de 255 minuten van de run overschrijden; wat de replicatie van twee galleries kost, is niet gemeten.
- **Een echte AVD-aanmelding als examenstudent** is pas gemeten na de eerste echte VM-ronde. Een probe als SYSTEM bewijst niet dat een student kan aanmelden.

## Geen ID's en geen vrije tekst in het log

De uitvoer van deze pipeline staat in het log van een publieke repository. Een filter dat ID's vervangt, is daar niet genoeg voor: de tekst van een foutmelding van Azure, een tag of een regel uit het activiteitenlogboek is vrije tekst met namen van het subscription, de tenant, beleid en resources, en met e-mailadressen en paden. De pipeline toont zulke tekst daarom niet. Ze toont alleen bekende velden, namen in een vaste vorm en foutcodes van een toegestane lijst.

Elke `az`-aanroep loopt via `Invoke-AzSafe.ps1`. Het script:

- geeft altijd `--subscription` en `--only-show-errors` mee en weigert `az login`, `az account` en een eigen `--subscription`;
- staat alleen de opdrachten toe die de keten nodig heeft: lezen, uitrollen, het sjabloon uitvoeren, annuleren en verwijderen, de groepen van de run beheren en voor de test-VM de opdrachten `vm get-instance-view`, `vm run-command invoke`, `vm restart`, `vm delete` en `vm list`. Voor de bouwmethode `vm` komen daar `vm run-command create`, `show` en `delete` (managed Run Commands), `vm extension list` en `delete`, `vm deallocate`, `vm generalize`, `vm image show` en `sig image-version create` bij. Een onbekend woord erachter (`vm extension set`, `vm run-command update`, `vm capture`) is geweigerd, en bij de controle gaat alleen `vm image show` door. Bij uitrollen mogen alleen `create`, `show` en `validate` in een resource group; verwijderen, annuleren, what-if en uitrollen op een ander niveau niet. Sloten mag de keten alleen lezen (`lock list`): een slot maken of verwijderen is geweigerd. Rollen en `az provider register` horen er niet bij. Alleen de woorden vóór de eerste optie tellen als opdracht, zodat een waarde achter een optie nooit voor een deel van de opdracht doorgaat;
- kent een modus alleen lezen en valideren (`Enable-AzSafeCheckOnly`) die de controle (`mode: check`) aanzet. Dan gaan alleen `group exists`, `group list`, `group show`, `deployment group show`, `deployment group validate`, `provider show`, `lock list`, `image builder show`, `show-runs` en `list`, `sig image-version list` en `show`, `resource list`, `monitor activity-log list`, `vm get-instance-view` en `vm list` door. Elke andere opdracht weigert de helper, ook als hij anders mag;
- vangt stdout en stderr op en toont nooit de ruwe uitvoer. Van een mislukte aanroep leest `Get-AzSafeErrorInfo` alleen: de foutcodes die op de lijst `$script:KnownAzureErrorCodes` staan (de codes uit Learn, "Troubleshoot common Azure deployment errors", en een paar gebruikelijke van Resource Manager, Compute en Network) en de Entra-foutnummers (`AADSTS` met cijfers); de namen van rolacties (`Microsoft.Compute/virtualMachines/write`), alleen bij een weigering; een paar eigenschappen van het sjabloon in een vaste vorm (de naam van een onbekende eigenschap en het type, het pad, de regel en de kolom, de HTTP-status); en een soort fout die de pipeline zelf afleidt (`Timeout`, `ConnectionError`, `ValidationNotSupported`, `CliInternalError`). Een code die niet op de lijst staat, wordt alleen geteld (`2 andere foutcode(s) niet getoond`). Zonder iets herkenbaars blijft een vaste zin over. Een code die voor een diagnose nodig blijkt, komt op de lijst, met een test;
- vervangt elke GUID (ook zonder streepjes) door `<id>` in alles wat de pipeline schrijft;
- kent een lijst met geheimen die de pipeline zelf maakt (het beheerderswachtwoord van een test-VM). Elke tekst gaat eerst door die lijst: het geheim wordt `<geheim>`, ook in de vorm met JSON- of URL-tekens.

Wat de pipeline verder toont, gaat langs dezelfde regel:

| Bron | Wat de samenvatting toont | Wat niet |
|---|---|---|
| de melding van de laatste run van Image Builder | foutcodes, rolacties en de namen van onze eigen stappen die erin voorkomen (`genoemde stap(pen): install-payload`) | de tekst zelf; die staat in de Azure-portal bij het sjabloon |
| tags van de staging-groep | de tags `rise-*`, `workload`, `delete-after`, `createdBy`, `imageTemplateName` en `imageTemplateResourceGroupName`, met een waarde in de vorm van een korte, gewone waarde; de rest wordt geteld | de naam en waarde van een andere tag |
| `managedBy` van de staging-groep | `leeg` of het soort resource | de naam van die resource |
| het activiteitenlogboek | de actie (`Microsoft.Provider/soort/actie`), `gelukt` of `MISLUKT`, de HTTP-status en de foutcodes en rolacties uit het statusbericht | het bericht zelf; een actie die niet de vorm van een actie heeft, heet `(onbekende actie)` |
| sloten | de naam als die de vorm van een naam heeft (`lock-rise-gallery-primary`) en het niveau (`CanNotDelete`, `ReadOnly`) | een naam met spaties of tekens als `@`; een ander niveau heet `onbekend` |
| resources in de staging-groep | het type, in aantallen | de namen |
| tags van een groep die niet van de installatie is | wat er mist (`de tag rise-purpose ontbreekt`) | de waarde van een tag |
| tekst van de test-VM (de uitvoer van de probe en de aanvalstest, een mislukte tool voor de ondertekenaars, de staat van de eerste start) | de omvang (`1234 tekens in 3 regel(s)`), bij een fout tegen het schema het pad (`bij /results/net-internet`), en regels van de staat van de eerste start die alleen gewone tekens hebben | de tekst die de VM teruggaf. De uitgever en de bestandsnamen van de ondertekenaars gaan door een filter op letters, cijfers en gewone leestekens; een naam die er niet door komt, heet `(niet getoond)`. |

De workflow uploadt geen artifacts: de repository is openbaar en iedereen kan ze lezen. Parameters worden als bestand aan `az` gegeven, niet als JSON op de opdrachtregel: PowerShell haalt de aanhalingstekens voor een `.cmd` weg. Het parameterbestand van een test-VM bevat het wachtwoord en gaat meteen na de uitrol weg.

### De actie `azure/login`

De actie loopt niet door `Invoke-AzSafe`. De broncode van versie 3.1.1 (`src/Cli/AzureCliLogin.ts` en `src/common/LoginConfig.ts` in de repository `Azure/login`, op de gepinde tag gelezen, niet uitgevoerd) zegt wat ze afdrukt:

- bij een geslaagde aanmelding: `Running Azure CLI Login.`, `Done setting cloud: "azurecloud"`, de claims van het token (`issuer`, `subject claim` met de repository en de environment, `audience` en `job_workflow_ref`), `Attempting Azure CLI login by using OIDC...`, `Azure CLI login succeeds by using OIDC.` en `Subscription is set successfully.`. De uitvoer van `az login` zelf toont de actie niet (`silent`). Er staat geen ID in. De claims zijn publiek (de repository is openbaar);
- bij een mislukte aanmelding: elke regel van `az` op stderr die niet met `warning` begint, als foutmelding (`core.error`). Dat is de tekst van Entra ID (`AADSTS...`), en die kan de naam van de tenant bevatten. Die tekst is vrije tekst en de pipeline kan hem niet filteren: de actie draait niet in onze code.

Daarom draait vóór de aanmelding de stap "Maskeer de ID's in het log" (`Add-LogMask.ps1`). Die zet met `::add-mask::` maskers voor het client-ID, het tenant-ID en het subscription-ID, elk in de vormen kleine letters, hoofdletters en zonder streepjes. GitHub maskeert de waarde van een geheim zelf al; de stap voegt de vormen toe die een melding ook kan hebben. De runner toont een `::add-mask::`-regel niet in het log (`AddMaskCommandExtension` heeft `OmitEcho = true` in `Runner.Worker/ActionCommandManager.cs`). De stap gebruikt omgevingsvariabelen met de namen `RISE_ID_CLIENT`, `RISE_ID_TENANT` en `RISE_ID_SUBSCRIPTION`, niet `AZURE_CLIENT_ID` en `AZURE_TENANT_ID`: de Azure-bibliotheken lezen die laatste en de workflow zet ze alleen in de aanmeldstap. De aanmeldstap zet `mask-client-id: true` uitdrukkelijk aan (dat is de standaard van de actie). Een test controleert dat de maskeerstap voor de aanmelding staat en dat de geheimen nergens anders in de workflow voorkomen. **Wat niet te maskeren is**: de naam van de tenant of van een subscription in een Entra-foutmelding bij een mislukte aanmelding. Dat is een restrisico van het gebruik van `azure/login`. Een mislukte aanmelding is dan ook de enige plaats waar vrije tekst van Azure in het log kan komen. Of de actie nog iets anders afdrukt dan de broncode zegt, is niet vastgesteld: ze is niet uitgevoerd.

## Wat er op de VM gebeurt

Het manifest (`manifest.json`) hoort bij één commit. Het noemt per bestand de bron in de repository, het doelpad op de VM, de SHA-256 en de klasse: `runtime` blijft in het image, `build` is alleen tijdens de build nodig. De SHA-256 is berekend over de inhoud met LF. Het manifest is deterministisch: dezelfde invoer geeft dezelfde bytes. Het manifest kent alleen tekstbestanden (UTF-8 zonder NUL-teken): de berekening zet CRLF om in LF, en dat zou een binair bestand veranderen. Een bestand dat geen tekst is, laat het manifest mislukken (`Het bestand is geen tekst: ...`). De hygiënetest van de repository verbiedt binaire bestanden in de payload, het beleid en de pakketten al.

| Bron | Doel op de VM | Klasse |
|---|---|---|
| `image/payload/probe.ps1` | `C:\RISE\probe.ps1` | runtime |
| `image/payload/scripts/*.ps1` | `C:\RISE\bin\` | runtime |
| `image/payload/scripts/lib/*` | `C:\RISE\bin\lib\` | runtime |
| `image/payload/shell/**` | `C:\RISE-build\shell\` | build |
| `image/policy/**` (`*.json`, `*.xml` en de modules `*.psm1`, `*.psd1` en `*.ps1`) | `C:\RISE-build\policy\` | build |
| `image/build/vm/*.ps1`, behalve `Install-Payload.ps1` | `C:\RISE-build\vm\` | build |
| `image/packs/<pack>/**` | `C:\RISE-build\packs\<pack>\` | build |
| `image/packs/<pack>/pack.json` | `C:\RISE\packs\<pack>\pack.json` | runtime |
| de gekozen configuratie (`image/config/<naam>.json`) | `C:\RISE-build\config.json` | build |

Het manifest staat niet in git, want elke run maakt het opnieuw. Het sjabloon bevat het manifest daarom als base64, in stukken van 1000 tekens. De VM schrijft het bestand en controleert de SHA-256 (`-ManifestSha256`). Alle andere bestanden haalt `Install-Payload.ps1` op uit `raw.githubusercontent.com` bij de vaste commit. Een bestand met een andere SHA-256 stopt het script.

De stappen in het sjabloon, in de volgorde van besluit 13:

| Stap | Wat |
|---|---|
| `restart-before-updates` | herstart |
| `windows-update` | Windows Update zonder previews en zonder feature updates, binnen de gekozen Windows-versie |
| `restart-after-updates` | herstart |
| `verify-windows-build` | controleert dat het OS-buildnummer bij de gekozen sku hoort (`win11-25h2-ent` geeft 26200; 24H2 geeft 26100, 23H2 22631, 22H2 22621, 21H2 22000). Een andere hoofdversie laat de build mislukken (afsluitcode 1): het filter van Windows Update pint de release niet. Is het verwachte nummer niet te herleiden uit de sku, of is het nummer van de VM niet te lezen, dan is het een waarschuwing en gaat de build door. De revisie (UBR) telt niet mee. De preflight noemt het verwachte nummer. |
| `file-install-payload` | `Install-Payload.ps1` van GitHub bij de vaste commit, met `sha256Checksum` |
| `install-payload` | schrijft het manifest en draait `Install-Payload.ps1 -Apply -Class all` |
| `install-packs` | draait `Install-Packs.ps1 -Apply` voor de pakketten uit de configuratie |
| `file-install-payload-final`, `install-payload-final` | haalt alle klassen opnieuw op en controleert ze, behalve de mappen `vm` en `packs` onder `C:\RISE-build` (`-Class all -SkipBuildFolder 'vm','packs' -Clean`): de RISE-bestanden en ook de bronnen van de schil, de beleidsgeneratoren en `config.json` onder `C:\RISE-build`. Een pakket draait als beheerder en kon die bestanden aanpassen; ze komen nu uit het manifest terug. `-Clean` verwijdert eerst wat er stond, ook wat een pakket erbij zette. `vm` bevat de scripts die nog draaien en `packs` de bestanden van de pakketten. De stappen hieronder draaien dus op bestanden die net zijn gecontroleerd. De build-mappen gaan hier niet weg maar in de lockdown. |
| de stappen uit `post-pack-steps.json` | de schil (`shell`), het beleid (`policy`), de eerste start (`firstboot`) en de lockdown (`lockdown`), in die volgorde; elk als een File-stap en een PowerShell-stap (zie "Stappen na de pakketten") |

Na de laatste stap volgt geen herstart: de verborgen laatste stap van Image Builder voert sysprep uit. Alle scripts komen met `sha256Checksum` uit GitHub bij een vaste commit, nooit van een branchnaam. De bouwmap `C:\RISE-build` (het manifest, de bronnen van de schil en het beleid, de configuratie) verdwijnt in de lockdown, de laatste stap (`Lockdown.ps1` verwijdert hem als allerlaatste actie), en niet eerder: de stappen ervoor hebben haar nodig.

### Install-Payload.ps1

Windows PowerShell 5.1, alleen ASCII, zonder modules. Zonder `-Apply` schrijft het niets en haalt het niets op (plan-modus). Het controleert dat de commit in het manifest die van de aanroep is, en dat elk doelpad binnen `-Root` of `-StagingRoot` valt (geen `..`, geen alternate data streams, geen apparaatnamen). Daarna zet het de rechten: SYSTEM en beheerders volledig, gebruikers alleen lezen en uitvoeren; op `C:\RISE-build` hebben gebruikers niets. Het schrijft `C:\RISE\build-info.json` met `imageVersion`, `windowsBuild`, `commit` en `builtUtc`. De parameter `-Root` verlegt de doelmap voor tests. `-SkipBuildFolder <namen>` laat de genoemde mappen onder de bouwmap buiten beeld (niet ophalen, niet controleren, niet verwijderen) en `-Clean` verwijdert eerst, voor elke gekozen doelmap of -bestand, wat er al stond. Samen halen ze alles opnieuw op wat een pakket kon aanpassen. In plan-modus drukt `-Clean` een `PLAN`-regel af en verwijdert het niets.

### Install-Packs.ps1

Voor elk pakket: de bestanden controleren of ophalen (https en SHA-256), een inventaris vooraf, `install.ps1` als beheerder in Windows PowerShell 5.1 (hoogstens 90 minuten), een inventaris achteraf en de vergelijking. De build mislukt als er iets nieuws is dat het pakket niet noemt in `declares` van `pack.json`. De inventaris (`Inventory.ps1`) kijkt naar:

| Categorie | Te noemen in `declares` |
|---|---|
| services | `services` |
| geplande taken | `scheduledTasks` |
| opstartsleutels (Run en andere) | `startupKeys` |
| lokale gebruikers en beheerders | `localUsers` |
| firewallregels | `firewallRules` |
| drivers | `drivers` |
| beleidsbestanden, WMI-abonnementen, programma's buiten Program Files, bestanden en rechten in de RISE-mappen | niet te noemen: altijd een fout |

Na alle pakketten draait `sfc /verifyonly`. Een andere uitkomst dan 0 laat de build mislukken. De inventaris is een vangnet tegen vergissingen. Een pakket draait als beheerder en kan haar omzeilen: daarom komt het pakket bij een pull request met een tweede lezer.

Zonder `-Apply` toont `Install-Packs.ps1` het plan. `Get-RiseInventory` en `Compare-RiseInventory` nemen vervangbare providers, zodat de tests met nepgegevens draaien.

**De uitvoerders geven precies een getal terug.** `Invoke-RisePackInstall` (de standaarduitvoerder van `install.ps1`) en `Invoke-RiseSfcVerify` geven alleen de afsluitcode terug en schrijven niets naar de uitvoer: alles wat een functie naar de uitvoer schrijft, wordt onderdeel van wat ze teruggeeft. De regels van `install.ps1` gaan via een lijst en het hoofdscript schrijft ze als `  | <regel>`, ook als het pakket faalt, zodat ze in de uitvoer van de Run Command staan. `Get-RiseExitCode` eist precies een waarde van het type getal: een uitvoerder die ook tekst teruggeeft, niets, een tekst of meer dan een waarde laat de build stoppen. Het script pakt niet het laatste element en zet geen tekst om in een getal. De eerste echte run stopte hierop (`Cannot convert the "System.Object[]" value ... to type "System.Int32"`: de uitvoerder schreef de regels van `install.ps1` naar de pijplijn en gaf daarna de afsluitcode terug; de tests gebruikten een nep-uitvoerder met een kaal getal). Een tweede fout zat erachter: in Windows PowerShell 5.1 is `ExitCode` van een proces dat met omleiding naar een bestand is gestart `$null` zolang de handle niet is vastgelegd, en de oude code las dat als 0. De uitvoerder legt de handle nu meteen vast en een ontbrekende afsluitcode is een fout. `Test-BuildVmScripts.vm.ps1` draait het echte standaardpad zonder `-PackRunner` (een `install.ps1` die regels schrijft met 0, met 3 en met een `throw`), en `image/tests/live/Live-InstallPacks.vm.ps1` draait `Install-Packs.ps1 -Apply` met `rise-testapp` op de wegwerp-runner met de echte uitvoerder, de echte inventaris en `sfc /verifyonly` (alleen via `image-live-tests.yml`).

## Stappen na de pakketten

`post-pack-steps.json` is gegevens, geen code. De vier stappen zijn `shell`, `policy`, `firstboot` en `lockdown` (zie `image/build/vm/README.md`). Image Builder kent voor een PowerShell-stap met `scriptUri` geen argumenten: zo'n stap draait zonder `-Apply` en dan als plan. De scripts schrijven dan niets: de schil wordt niet gebouwd en het beleid faalt op `shell-missing`. Daarom volgt elke stap het patroon van de payload: een File-stap (`file-<naam>`, met `sourceUri` en `sha256Checksum`, naar `C:\Windows\Temp\rise-step-<naam>.ps1`) en een PowerShell-stap (met `runElevated` en `runAsSystem`) die het script met `-Apply` aanroept. De URL en de SHA-256 berekent de build zelf. De PowerShell-stap:

- zet `$ErrorActionPreference = 'Stop'` en `$global:LASTEXITCODE = 0`, roept `& 'C:\Windows\Temp\rise-step-<naam>.ps1' -Apply [argumenten]` aan en geeft de afsluitcode van het script door met `exit $code`. De scripts melden een fout met afsluitcode 1 en gooien geen fout; zonder die regel zou een mislukte stap als geslaagd gelden;
- ruimt het tijdelijke script altijd op (`finally`);
- heeft geen regel die met `[` begint: Azure Resource Manager leest zo'n regel als een expressie.

Een stap kan `arguments` hebben: elk argument heeft `parameter` en precies een van `value` (letterlijk) en `source` (uit de configuratie van de build). De enige bekende `source` is `appControlMode` (uit `appControl.mode`, standaard `audit`). De waarde heeft 1 tot 64 tekens uit letters, cijfers, punt, liggend streepje en onderstreping, zodat ze zonder aandacht tussen enkele aanhalingstekens kan staan. `-Apply` zelf mag niet bij de argumenten staan. Twee stappen met dezelfde naam, of met de naam van een vaste stap van het sjabloon, worden geweigerd. Een test (`Test-BuildTemplate.ps1`) leidt uit het gebouwde sjabloon af dat elke stap `-Apply` heeft, voert de gegenereerde regels uit in Windows PowerShell 5.1 en controleert dat de afsluitcode doorkomt.

```json
{
  "schemaVersion": 1,
  "steps": [
    { "name": "shell", "path": "image/build/vm/Build-Shell.ps1" },
    {
      "name": "policy",
      "path": "image/build/vm/Build-Policy.ps1",
      "arguments": [ { "parameter": "AppControlMode", "source": "appControlMode" } ]
    },
    { "name": "firstboot", "path": "image/build/vm/Install-FirstBoot.ps1" },
    { "name": "lockdown", "path": "image/build/vm/Lockdown.ps1" }
  ]
}
```

`name` is klein, met cijfers en streepjes. `path` staat onder `image/`, eindigt op `.ps1`, bestaat en bevat alleen ASCII. De volgorde is de volgorde van de stappen. De laatste stap is de lockdown: Image Builder voert daarna sysprep uit.

## De pakkettoets

`image/tools/Test-Pack.ps1 -Path <map>` of `-All` toetst een pakket. De functie `Test-RisePack` staat in `RisePack.Lib.ps1`. De toets controleert `pack.json` tegen het schema en daarna de regels van ontwerp 6, "Wat de pipeline weigert". Elke overtreding heeft een code en een melding in het Nederlands; de exitcode is 1 bij een geweigerd pakket. Er is geen uitzondering.

De toets weigert onder meer:

- een shell of scripthost als startbestand of kindproces (`cmd`, `powershell`, `pwsh`, `wscript`, `cscript`, `mshta`, `msiexec`, `regsvr32`, `rundll32`, `certutil`, `curl`, `ssh`, `mstsc` en wat erbij staat), en wat in `image/policy/appcontrol/block-list.json` staat als dat bestand bestaat;
- een `installDir` buiten Program Files;
- een jokerteken of een heel netwerk in een eindpunt, en een poort zonder host;
- een eindpunt dat het platform of de VM zelf aanspreekt (code `eindpunt-platform`): `localhost` en namen die bij de VM zelf horen (`*.localhost`, `*.local`, `*.localdomain`, `*.internal`), een naam met een enkel deel, en een IPv4-adres in 0/8, 10/8, 100.64/10 (gedeeld adresbereik), 127/8 (loopback), 168.63.129.16 (WireServer van het Azure-platform), 169.254/16 (link-local, ook het metadata-adres), 172.16/12, 192.0.0/24, 192.168/16, 198.18/15 en 224/4 en hoger (multicast en gereserveerd). Een adres in een vorm die een ander adres kan verbergen (decimaal, hexadecimaal, octaal, drie delen, of een laatste deel met alleen cijfers) is een fout (`eindpunt-ip-vorm`). Een pakket mag het platform nooit adresseren. Publieke adressen en documentatiebereiken (192.0.2/24, 198.51.100/24, 203.0.113/24) blijven toegestaan. De instellingenagent voegt een tweede controle toe op het plan (de omgezette adressen);
- een bestand of download zonder SHA-256, een download niet via https, en een updater die aanstaat (`updatesDisabled` moet `true` zijn);
- een applicatie die code kan uitvoeren (`canExecuteCode`) die meer bereikt dan haar licentieserver of kindprocessen buiten haar eigen lijst heeft;
- elke eigenschap die een uitzondering lijkt (`exception`, `waiver`, `override`, `approvedBy` en dergelijke).

De aanvullende toets voor de applicatiecontrole zelf (opties 13, 14 en 18, COM) hoort bij `RiseAppControl` en staat hier niet. De toets staat COM-objecten alleen toe uit een lijst die de aanroeper meegeeft. Die lijst is nu leeg.

## Samenvatting en budget

De job schrijft in `$GITHUB_STEP_SUMMARY`: het resultaat, de versies per gallery, de duur van de run, de exacte Windows-bronversie, welke validaties slaagden, de uitkomst van de tests na de build, de feiten van proef P-12, waarschuwingen en de telling voor het gedeelde budget. Er staan geen ID's in. De telling bevat het aantal VM's (de build-VM en de test-VM's) en een schatting van de kosten, en een regel die een ander kan optellen:

```text
RISE-BUDGET vms=2 eur=1.25
```

De schatting gebruikt de prijzen uit ontwerp 7 (21 december 2026, West Europe, met de Windows-meter): build-VM `Standard_D4ds_v5` 0,4157 EUR per uur en test-VM `Standard_D4s_v5` 0,3774 EUR per uur. Is de duur van de run bekend, dan telt die. Anders geldt de aanname van 2 uur voor de build-VM (0,83 EUR). Een test-VM telt van het begin van zijn uitrol tot zijn verwijdering. Het testnetwerk van elke test-VM (NAT gateway en openbaar IP-adres) staat er ook in: 0,0410 EUR per uur voor de NAT gateway (meter Standard Gateway, Global) en 0,0046 EUR per uur voor het Standard IPv4-adres in West Europe, volgens de Retail Prices API van 22 december 2026. Voor elke regio geldt de prijs van West Europe, en de duur is die van de test-VM; de tijd tot het opruimen van de resource group telt niet mee. Niet in de schatting: de NAT gateway van het bouwnetwerk, de Container Instance, de opslag en de gegevensverwerking van de NAT gateways (0,0410 EUR per GB). Het plafond is 20 VM's per proef en 100 USD voor alle proeven samen. De pipeline controleert vooraf dat de build-VM en de test-VM's van een run samen binnen 20 blijven.

### Gemeten voor proef P-12

De samenvatting van de build noemt, zonder ID's:

- de naam van de staging-resource group, haar tags en `managedBy` (met de beperkingen van "Geen ID's en geen vrije tekst in het log": alleen bekende tags, en bij `managedBy` het soort resource), of ze bestond tijdens de run en welke soorten resources erin stonden;
- welke rolacties Azure weigerde (uit de foutmeldingen);
- welke acties de run echt gebruikte. Dat zijn de acties uit het activiteitenlogboek van de resource groups van de run: de twee gallery-groepen, de groep van het netwerk, de groep van de identiteit `id-rise-aib`, de groep van de run en de staging-groep. Elke actie staat één keer in de lijst, met `gelukt` of `MISLUKT`. Bij een mislukking staat de HTTP-status en de foutcode, zoals `Conflict: foutcode(s): ScopeLocked`, nooit de tekst van het logboek;
- de sloten op de twee gallery-groepen en op de netwerkgroep, met naam en niveau (`az lock list`, alleen lezen). Zijn er geen sloten, dan is dat geen fout. De pipeline maakt, wijzigt of verwijdert nooit een slot, en haar rol kan het ook niet. Of de lijst van een resource group ook sloten op resources erin toont, is niet vastgesteld.

De samenvatting van de opruimstap noemt of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep slaagde, hoeveel VM's expliciet zijn verwijderd, en de acties van het opruimen.

Het activiteitenlogboek toont alleen schrijf- en uitvoeracties. Leesacties staan er niet in. Het loopt enkele minuten achter, dus de lijst kan onvolledig zijn (de opruimstap wacht daarom 90 seconden voor ze leest). De lijst toont wat de run gebruikte, niet het kleinste stel rechten dat genoeg is. Is het logboek niet te lezen, dan is dat een waarschuwing en geen fout.

## De teststap na de build

Voor elke gallery in `postBuild.galleries` maakt de pipeline een test-VM van de nieuwe imageversie, draait de probe en de aanvalstest met Run Command en schrijft de uitkomst in de samenvatting (besluit 15, ontwerp 7). De stap draait alleen als `postBuild.enabled` in de configuratie `true` is. In `rise-test.json` staat dat op `false`, totdat de koppeling met de VM-kant is gemerged en de eigenaar het aanzet.

### Configuratie

```json
"postBuild": {
  "enabled": false,
  "galleries": ["rise_exam_primary"],
  "vmSize": "Standard_D4s_v5",
  "firstBootTimeoutMinutes": 30,
  "entraJoin": true
}
```

| Sleutel | Betekenis |
|---|---|
| `enabled` | de tests draaien alleen bij `true` |
| `galleries` | namen van galleries uit `galleries`, een test-VM per gallery, een voor een. Standaard alleen de eerste: de auditronde test er een, de gehandhaafde ronde een per gallery. Een test-VM staat in de eerste doelregio van zijn gallery. |
| `vmSize` | de VM-maat, standaard `Standard_D4s_v5` |
| `firstBootTimeoutMinutes` | de limiet voor het wachten op de eerste start, standaard 30; hij geldt per pollronde (voor en na de herstart) |
| `entraJoin` | `true` zet de extensie `AADLoginForWindows` op de VM. De eerste start van het image wacht op de Entra-join en mislukt zonder. |
| `startPage` | optioneel: de startpagina van Edge in het testprofiel, een https-adres met een host uit `edge.allowedSites` |

De sectie `appControl` met `mode` (`audit` of `enforced`) staat in het schema en in `rise-test.json` (nu `audit`). Staat ze er niet in, dan geldt `audit` en zegt de samenvatting dat. Elke waarde die geen van beide is, weigert de pipeline. De modus bepaalt wat de test verwacht: bij `enforced` moeten de probe `ready` zeggen en alle aanvalschecks slagen, bij `audit` rapporteert de test alleen (zie "Wanneer slaagt een test-VM").

### De test-VM

`image/bicep/test-vm.bicep` maakt in de resource group van de run, met de tags van de run: een tijdelijk testnetwerk (VNet, een subnet met een eigen NSG zonder eigen regels in dezelfde aanvraag, een NAT gateway met een Standard publiek IP), een netwerkkaart en de VM. De VM is Gen2 met Trusted Launch (Secure Boot en vTPM), heeft `licenseType` `Windows_Client`, een systeemtoegewezen identiteit waaraan niets is toegewezen, en geen openbaar IP-adres en geen NSG-regel die verkeer van buiten toelaat: er is geen RDP-route. De NAT gateway is er voor het uitgaande verkeer: Run Command en de Entra-join hebben dat nodig, en nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding. De schijf en de netwerkkaart gaan met de VM mee weg (`deleteOption`). De VM komt uit de exacte versie in de gallery, nooit `latest`. Er is geen AVD-registratie: er is geen host pool in deze test.

Het beheerderswachtwoord is willekeurig (32 tekens), staat alleen in het parameterbestand van de uitrol (dat meteen daarna weggaat) en gaat door de lijst met geheimen van `Invoke-AzSafe`. Het komt nergens in het log.

Het profiel van de VM (`userData`) maakt de pipeline uit de configuratie: de pakketten, de id's van hun startbestanden uit `pack.json`, de sites uit `edge.allowedSites` en `postBuild.startPage`. Het volgt `profile.schema.json`. `image/config/profile-test.json` is hetzelfde profiel als bestand; een test controleert dat het gelijk is aan wat de pipeline maakt.

De uitrol heeft twee fasen met hetzelfde sjabloon: fase 1 maakt het netwerk en de VM, fase 2 zet de extensie. Zo is de duur van de Entra-join los te meten.

### De stappen

Per test-VM, met de duur per stap in de samenvatting:

1. `replicatie`: wachten tot de replicatie van de versie naar de regio van de VM klaar is (`az sig image-version show --expand ReplicationStatus`, hoogstens 30 minuten). Staat er geen replicatiestatus, dan gaat de test door met een waarschuwing.
2. `vm-maken`: de VM met het netwerk uitrollen. Vanaf hier telt de VM mee.
3. `vm-agent`: wachten tot de VM-agent `Ready` is (hoogstens 20 minuten).
4. `entra-join`: de extensie uitrollen (alleen met `entraJoin`).
5. `eerste-start`: de probe (`C:\RISE\probe.ps1`) pollen met Run Command, elke 30 seconden, tot hij `ready` zegt, om een herstart vraagt of niet meer verandert, of tot de limiet. Een Run Command-aanroep die mislukt of een resultaat dat niet volgt `probe.schema.json`, telt als een meting zonder uitkomst en de pipeline probeert opnieuw.
6. `herstart` en `na-herstart`: zegt de probe `reboot-pending`, dan herstart de pipeline de VM met `az vm restart` (hoogstens een keer), wacht op de VM-agent en pollt opnieuw. Vraagt de probe daarna weer om een herstart, dan mislukt de test (restart-limiet).
7. `bewijs` (alleen in de auditronde): zie hieronder.
8. `aanvalstest`: `C:\RISE\bin\acceptance.ps1` met Run Command. Het resultaat volgt `acceptance-result.schema.json`. Een afgekapt, ontbrekend of ongeldig resultaat telt als mislukt.
9. `verwijderen`: de VM expliciet verwijderen, ook na een fout (`finally`). Lukt dat niet, dan staat het in de samenvatting en ruimt de opruimstap van de run het op.

Na een mislukte eerste start leest de pipeline `C:\RISE\state\first-boot.json` met een klein script dat alleen cmdlets gebruikt (dus ook in Constrained Language Mode werkt) en zet de uitkomst en de stappen in de samenvatting. Zo is te zien waarom de eerste start niet klaar kwam, bijvoorbeeld `entra-join-timeout`.

### Wanneer slaagt een test-VM

| Modus | Voorwaarde |
|---|---|
| `enforced` | de probe zegt `ready` en alle aanvalschecks slagen (`pass`). Een andere imageversie in de probe dan gebouwd is een fout; een lege imageversie is een waarschuwing. |
| `audit` | er blokkeert niets. De test slaagt als de stappen draaiden en de uitkomst geldig is: de eerste start is klaar, er is een geldige probe en een geldige aanvalstest met een geslaagde voorbereiding, en het bewijs is verzameld. De redenen van de probe en de aanvallen die niet geblokkeerd zijn, staan in de samenvatting als verwacht resultaat, niet als fout. |

In de gehandhaafde ronde draait alleen wat in het image staat: de Run Command-tekst is alleen `C:\RISE\probe.ps1` of `C:\RISE\bin\acceptance.ps1`, want een script dat Run Command meegeeft valt dan in Constrained Language Mode. De uitzondering is het hulpscript dat na een mislukking de staat van de eerste start leest (alleen cmdlets, alleen lezen). In de auditronde mogen inline scripts (het bewijs).

Slaagt een test-VM niet, dan test de pipeline de volgende toch en blijft de run mislukt. De versie komt dan niet op de lijst met goedgekeurde versies.

### Bewijs voor de ondertekenaars (auditronde)

In de auditronde verzamelt de pipeline vóór de aanvalstest de gebeurtenissen 3076, 3077 en 3089 van `Microsoft-Windows-CodeIntegrity/Operational` van de test-VM. De aanvalstest zou er anders gebeurtenissen van de aanvallen bij zetten.

1. `runcommand\Export-CodeIntegrityEvents.ps1` leest de gebeurtenissen als XML, laat dubbele groepen weg (een 3089 hoort bij de 3076 of 3077 met dezelfde `Correlation ActivityID` en blijft daarbij), comprimeert met gzip en zet het als base64 in een bestand op de VM. Is het resultaat te groot (meer dan 120000 tekens), dan valt het einde weg: nooit een deel van een groep. De uitvoer is een kopregel met aantallen, lengte en SHA-256.
2. De pipeline haalt het bestand in stukken van hoogstens 3000 tekens op, een Run Command-aanroep per stuk (Run Command geeft hoogstens 4096 bytes terug), met drie pogingen per stuk, en voegt ze samen in de werkmap van de run. Lengte en SHA-256 moeten kloppen en het resultaat moet geldige XML zijn (zonder DTD). Het bestand staat in `evidence\<vm>\codeintegrity-events.xml` in de werkmap en wordt nooit als artifact geüpload.
3. Bestaat `image/tools/Get-AppControlAuditSigners.ps1`, dan roept de pipeline hem aan met het XML-bestand en zet de uitvoer om in een korte lijst voor de samenvatting: uitgever, soort (`platform`, `RISE`, `gemengd` of `onbekend`), component, dekking en bestandsnamen, en de bestanden zonder handtekening. Er staan geen ID's en geen hashes in. Bestaat de tool niet, dan staat in de samenvatting dat de lijst niet is gemaakt. Een tool die mislukt, is een melding en geen fout.

### Meetpunten voor de samenvatting

- de duur van elke stap, vooral de Entra-join (de duur van de extensie) en de tijd tot ready (van het begin van de uitrol tot de probe `ready` zegt, met de herstart erbij);
- de redenen van de probe en de uitkomst per aanval;
- het aantal VM's en de minuten per VM, voor de telling van het budget;
- de sloten en of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep slaagde.

### Contract met de orchestrator

`Invoke-PostBuildTests -Context` krijgt een object met `Config`, `ImageVersion`, `Versions` (gallery, resource group, versie en `Ok` per gallery), `WorkDirectory`, `RepositoryRoot`, `RunId`, `RunResourceGroup`, `RunTags` (de tags van de run), `TestVmTemplate` (het gecompileerde `test-vm.bicep`), `TestVmSink`, `Sleep` en `Clock`. Het geeft een object met `Passed`, `TestVms` (`Size`, `Minutes`, `NetworkMinutes`, `Region` en `Gallery` per VM), `Lines` (de regels voor de samenvatting) en `Results`. `TestVmSink` is een lijst van de orchestrator: de functie zet elke VM erin zodra de uitrol begint. Zo telt hij mee, ook als de functie onverwacht stukgaat.

### Niet vastgesteld

Niets hiervan is in Azure uitgevoerd. De tests gebruiken een nep-`az`.

- **De uitvoer van Run Command.** De pipeline leest de lijst `value` van het antwoord van `az vm run-command invoke` en neemt het item met `StdOut` in de code als uitvoer. Dat de tekst van een bestand (`--scripts @bestand`) ook met meerdere regels werkt, volgt uit de beschrijving van de opdracht en is niet geprobeerd. Azure CLI leest zo'n bestand waarschijnlijk regel voor regel; daarom heeft geen script een regel die met `@` of `-` begint (een test controleert dat). Run Command geeft hoogstens de laatste 4096 bytes terug; de probe en de aanvalstest blijven daaronder volgens het contract van de VM-kant.
- **De status van de VM-agent.** De pipeline leest `instanceView.vmAgent.statuses[0].displayStatus` (`Ready`) met `az vm get-instance-view`. Het pad is uit de beschrijving van de instance view gehaald en niet gemeten.
- **De replicatiestatus.** De pipeline leest `replicationStatus.aggregatedState` en `replicationStatus.summary[]` (regio en staat) met `--expand ReplicationStatus`. De namen komen uit de typen van de API; de weergavenaam van de regio (`West Europe`) maakt de pipeline kleine letters zonder spaties.
- **De Entra-extensie.** Learn toont `AADLoginForWindows` met uitgever `Microsoft.Azure.ActiveDirectory` en `typeHandlerVersion` `1.0`. Welke versie de engine gebruikt, is niet vastgesteld. Of de extensie pas klaar is als de VM is gejoind, en hoelang dat duurt, is een meetpunt.
- **De API-versies.** `test-vm.bicep` gebruikt `Microsoft.Compute/virtualMachines@2025-04-01` en de netwerkresources `@2025-05-01`. Het bestand compileert met de Bicep van de werkplek (0.49.2) zonder waarschuwing; de runner heeft 0.48.1 en de test draait daar echt.
- **De doelregio.** De test-VM staat in de eerste doelregio van zijn gallery. Of `Standard_D4s_v5` daar beschikbaar is en genoeg quotum heeft, is niet gecontroleerd. Azure weigert de uitrol dan met een melding.
- **De herstart.** Dat een herstart genoeg is en dat `reboot-pending` het teken is om te herstarten, staat in het contract van de VM-kant en is niet gemeten.
- **De eindtoestand in de auditronde.** De regel "de eerste start is klaar en er is geen herstart gevraagd" als eindtoestand is een keuze van deze pipeline en geen eis uit het ontwerp. Zo ook de regel dat een mislukt of ontbrekend bewijs de auditronde laat mislukken.
- **Het schema van de aanvalstest.** `acceptance-result.schema.json` staat op `main`. De pipeline toetst het resultaat ertegen en controleert de verplichte velden daarnaast zelf. Of het resultaat van `acceptance.ps1` op een echte VM het schema volgt, is niet gemeten.
- **De tool voor de ondertekenaars.** De pipeline roept `image/tools/Get-AppControlAuditSigners.ps1` aan met `-Path <XML-bestand>` en `-Compress` en leest de JSON op de uitvoer (`candidates`, `unsigned`, `events`, `notes`). De tool vereist PowerShell 7.1 en draait op de runner. Met gebeurtenissen van een echte test-VM is hij niet geprobeerd. De pipeline slaat de stap over als de tool er niet is.
- **De gebeurtenissen op de VM.** Het leespad met `Get-WinEvent` en `ToXml` is op de werkplek met het logboek System geprobeerd, niet met `Microsoft-Windows-CodeIntegrity/Operational` op een VM. Hoeveel gebeurtenissen een auditrun geeft en of de grens van 120000 tekens genoeg is, is niet gemeten. Elk stuk kost een Run Command-aanroep van minstens ongeveer 20 seconden.
- **De prijs van het testnetwerk** is die van de Retail Prices API van 22 december 2026 voor West Europe, voor elke regio.
- **Run Command zonder openbaar IP.** Learn zegt dat Run Command uitgaand 443 naar openbare Azure-adressen nodig heeft. Dat de NAT gateway dat levert, is afgeleid.

## Wat de eenmalige installatie moet leveren

De workflow maakt de volgende dingen niet. Ze moeten bestaan voordat de eerste run start. De toewijzingen en de registraties horen bij de eenmalige installatie van de RISE-kern (`deploy/bootstrap`), niet bij deze keten.

| Wat | Waarom |
|---|---|
| de resource groups `rg-rise-gallery-primary` en `rg-rise-gallery-standby` (namen uit de configuratie), met de tags `rise-owner=rise`, `workload=rise` en `rise-purpose=gallery` en een `CanNotDelete`-slot | de galleries komen erin; de Bicep-bestanden maken geen slot. De pipeline schrijft er niets naartoe als de naam niet met `rg-rise` begint of een van de tags `rise-owner` en `rise-purpose` ontbreekt of niet klopt. |
| de resource group `rg-rise-aibnet` (naam uit de configuratie), met de tags `rise-owner=rise`, `workload=rise` en `rise-purpose=image-network`, en een slot of niet | het bouwnetwerk komt erin; dezelfde controle als bij de galleries |
| de identiteit `id-rise-aib` in `rg-rise-aib-we`, met de tag `rise-owner=rise` op de groep | de sjabloon-identiteit van Image Builder; de namen staan als constanten in `ImageBuild.Lib.ps1`. De controle (`mode: check`) valideert er het sjabloon en leest de tag. |
| de eigen rol `RISE Image Builder` voor `id-rise-aib` op `rg-rise-gallery-primary` en op `rg-rise-gallery-standby` | Image Builder schrijft de imageversies in de galleries. De rol heeft zeven acties: `Microsoft.Compute/galleries/read`, `galleries/images/read`, `galleries/images/versions/read` en `galleries/images/versions/write`, en `Microsoft.Compute/images/read`, `images/write` en `images/delete`. Learn noemt precies deze acties voor een eigen imageversie in een Compute Gallery. |
| de eigen rol `RISE Image Builder Network` voor `id-rise-aib` op `rg-rise-aibnet` | Image Builder plaatst de build-VM en de Container Instance in de subnetten. De rol heeft drie acties: `Microsoft.Network/virtualNetworks/read`, `Microsoft.Network/virtualNetworks/subnets/read` en `Microsoft.Network/virtualNetworks/subnets/join/action`. |
| de eigen rol `RISE Proof Contributor` voor `id-rise-proof` op het subscription | de pipeline rolt uit, start de run en ruimt op. De rol staat alles toe behalve rollen en sloten beheren (`Microsoft.Authorization/*/Write` en `*/Delete`, `elevateAccess`), identiteiten maken, wijzigen of verwijderen (ook hun federated credentials), identiteiten aan een resource koppelen, een gallery delen en een subscription annuleren of inschakelen. |
| de ingebouwde rol Managed Identity Operator voor `id-rise-proof` op de identiteit `id-rise-aib` | de pipeline koppelt `id-rise-aib` aan het sjabloon. `RISE Proof Contributor` sluit die koppelactie uit; een toewijzing van deze rol op alleen die ene identiteit geeft haar wel. |
| de resource providers `Microsoft.VirtualMachineImages`, `Microsoft.Compute`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.Network`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity`, op `Registered` | de run heeft ze nodig (Learn). De installatie registreert ze. De workflow leest alleen en stopt als er een ontbreekt. |
| de drie secrets in de environment `azure-proof` | de aanmelding |

De workflow maakt zelf de resource group van de run (`rg-riseproof-image-<run-id>`) en verwijdert die aan het eind.

**Bij de bouwmethode `vm`** zijn er minder dingen nodig: de identiteit `id-rise-aib`, de rollen `RISE Image Builder` en `RISE Image Builder Network`, de koppeling van Managed Identity Operator, de groep `rg-rise-aibnet` en de providers `Microsoft.VirtualMachineImages`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity` zijn voor de bouw niet nodig; de workflow leest er alleen `Microsoft.Compute` en `Microsoft.Network`. Wel nodig zijn de gallery-groepen met hun tags, `RISE Proof Contributor` voor `id-rise-proof` (die rolt de bouw-VM uit, voert Run Commands uit, leest en verwijdert extensies en maakt de versies in de galleries) en, alleen voor `mode: check`, de groep `rg-rise-aib-we`: de controle valideert er `build-vm.bicep`. De bouw-VM staat in de groep van de run en gaat met die groep weg.

### De rollen

De installatie maakt de drie eigen rollen hierboven (`RISE Proof Contributor`, `RISE Image Builder` en `RISE Image Builder Network`) en wijst ze toe. Dat kan in een subscription van de eigen tenant. In een subscription dat via Azure Lighthouse vanuit een andere tenant wordt beheerd, zat het aantal roldefinities vol (`RoleDefinitionLimitExceeded`, gemeten door de RISE-kern). Daar valt de installatie terug op de ingebouwde rollen Contributor en Network Contributor (de schakelaar `-UseBuiltInRoles`). Deze keten maakt zelf geen roldefinitie en geen roltoewijzing en verwacht dat de installatie ze heeft gemaakt.

Een eigen rol is smaller dan Contributor, maar zegt niet dat alles werkt. Daarom meet de run welke acties echt nodig waren (zie "Gemeten voor proef P-12"), zodat de eigenaar kan zien of een rol te smal of te ruim is.

Een `NotAction` in een rol is geen weigering: het haalt de actie alleen uit die ene rol. Een andere toewijzing kan de actie dus wel geven. Zo geeft Managed Identity Operator op `id-rise-aib` de koppelactie `Microsoft.ManagedIdentity/userAssignedIdentities/assign/action`, ook al sluit `RISE Proof Contributor` hem uit. Dat de pipeline `id-rise-aib` daarmee aan het sjabloon kan koppelen, is afgeleid uit de definities en niet gemeten. Weigert Azure die actie, dan staat ze in de samenvatting.

### Sloten

`RISE Proof Contributor` sluit `Microsoft.Authorization/*/Write` en `Microsoft.Authorization/*/Delete` uit en kan dus geen sloten schrijven of verwijderen. De `CanNotDelete`-sloten op de gallery-groepen blijven daarom voor de pipeline onaantastbaar, en de keten probeert ze niet te verwijderen. Een slot staat een uitrol of een wijziging toe en weigert alleen een verwijdering. De uitrol van de galleries en het netwerk is dus niet geblokkeerd. Een slot op `rg-rise-aibnet` kan wel het opruimen van de Container Instance blokkeren. Zie "Opruimen".

## Bouwnetwerk

Nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding meer (nota i5). Het bouwnetwerk heeft daarom een NAT gateway met een Standard publiek IP op beide subnetten, en `defaultOutboundAccess: false`. Het ene subnet is voor de build-VM. Het andere is voor de Container Instance van Image Builder en is gedelegeerd aan `Microsoft.ContainerInstance/containerGroups`.

Learn eist dat het Container Instance-subnet uitgaand 443 en 445 naar internet toelaat en 5986 naar het bouwsubnet, en dat het bouwsubnet 5986 van dat subnet toelaat.

Elk subnet krijgt in dezelfde aanvraag als het netwerk een eigen NSG zonder eigen regels. De reden is een beleid dat subnets zonder NSG weigert (in de Azure landing zones: "Subnets should have a Network Security Group", effect Deny). Zo'n beleid weigert het hele netwerk als een subnet bij het aanmaken geen NSG heeft. Een NSG die daarna wordt gekoppeld, komt te laat. De RISE-proef P-15 zag precies dit in een omgeving met dat beleid: elke poging om een netwerk te maken werd geweigerd, 8 keer in het activiteitenlogboek (`Microsoft.Authorization/policies/deny/action` bij `virtualNetworks/write`). Een test (`Test-BuildBicep.ps1`) eist daarom dat elk subnet in elk Bicep-bestand met een netwerk naar een NSG verwijst.

De standaardregels van een NSG laten toe wat Learn eist (verkeer binnen het netwerk, dus 5986, en uitgaand naar internet, dus 443 en 445) en weigeren al het inkomende verkeer van buiten het netwerk. Dat is een afleiding uit de standaardregels (Learn, "Network security groups", paragraaf "Default security rules") en niet gemeten. De eerste echte build moet laten zien dat de Container Instance en de build-VM elkaar bereiken. Voeg alleen eigen regels toe als die stromen open blijven. De netwerkrechten van `id-rise-aib` gelden voor de hele resource group van het netwerk en dekken dus beide subnetten en beide NSG's.

## Beleid van de omgeving

Een subscription onder beheergroepen met beleid (Azure landing zones, de beveiligingsregels van een organisatie) kan de keten raken. Het beleid van de beheergroepen boven een subscription is te lezen met `az policy assignment list --scope /providers/Microsoft.Management/managementGroups/<naam>`, en de regel achter een toewijzing met een GET op de `policyDefinitionId`. Kijk bij elke toewijzing die afdwingt naar het effect `Deny`, `Modify`, `Append` en `DeployIfNotExists`. Vier soorten regels raken deze keten:

| Regel | Wat er gebeurt | Wat de keten doet | Status |
|---|---|---|---|
| Subnets moeten een NSG hebben (`Deny`) | Een netwerk met een subnet zonder NSG wordt geweigerd. | De NSG staat in dezelfde aanvraag (zie "Bouwnetwerk"). | Gemeten door proef P-15. |
| Opslagaccounts zonder sleutels en zonder openbaar netwerk (`Deny` of `Modify`) | Image Builder maakt een opslagaccount zonder firewall in de staging-groep en gebruikt Azure Files (Learn, "Troubleshoot Azure VM Image Builder"). Een regel die elk opslagaccount dichtzet of aanpast, past daar niet bij. | Niets. Zo'n omgeving past niet bij Image Builder: kies een omgeving zonder die regel. | Gelezen in Learn en in het beleid. Niet gemeten. |
| Back-up van VM's (`DeployIfNotExists`) | Een VM van een marketplace-image krijgt na ongeveer tien minuten een Recovery Services-vault met een beveiligd item in dezelfde resource group. Zo'n vault blokkeert het verwijderen van die groep. Een VM uit een gallery-image heeft geen uitgever en valt buiten zo'n regel; de build-VM niet. | Niets. Kies een subscription zonder die regel. | Niet gemeten. |
| Extensies en identiteiten door beleid (`DeployIfNotExists` en `Modify`) | Een regel kan op een VM van een Windows-client-image een systeemidentiteit en een extensie (bijvoorbeeld Guest Configuration) zetten. Zo'n extensie hoort niet in het image. | Niets. De bouw moet de extensies van de build-VM verwijderen voordat het image wordt vastgelegd en daarna controleren wat er op de schijf staat. De bouwmethode `vm` doet dat (zie "Extensies die het beleid op de bouw-VM zet") en de test-VM controleert het resultaat. | Gelezen in het beleid. Niet gemeten. |

De keten omzeilt geen beleid en vraagt niet om een uitzondering. Zulke regels los je op door een subscription te kiezen waar ze niet gelden.

## Tests

```text
pwsh -NoProfile -File image\tests\Run-AllTests.ps1
```

| Bestand | Wat het toetst |
|---|---|
| `Test-AzFlags.ps1` | elke opdracht en elke vlag die de keten aan `az` meegeeft, tegen `az <opdracht> --help` (zie "Controle van de vlaggen van az") |
| `Test-BuildBicep.ps1` | `bicep build` van elk bestand (als `bicep` op het pad staat, anders een zichtbare `SKIP: bicep ontbreekt`), de parameters van alle vijf de bestanden, de eisen aan `build-vm.bicep` (een NSG per subnet, geen openbaar IP, geen `securityProfile`, geen identiteit en extensie, geen opslagwoorden in de Bicep-bestanden van de vm-methode) en aan `test-vm.bicep` (Trusted Launch), dat de stappenlijst van de vm-methode gelijk is aan de customizers van het sjabloon (namen, soorten, volgorde), de configuraties `rise-test.json`, `rise-smoke.json` en `rise-test-aib.json`, de kosten, geen ID's in de uitvoer |
| `Test-BuildVm.ps1` | de bouwmethode `vm` met een nep-`az` met een VM die onthoudt wat er gebeurt: het omhulsel van een script en de afsluitcode (echt in Windows PowerShell 5.1; ook in een kindproces met de uitvoer naar een bestand, voor een object, veel uitvoer, `Write-Host` door tekst en `exit 3`: `RISE-BOOT`, `RISE-STEP` en `EXIT=` staan er altijd als laatste regels, zonder lege regels), de download met controlesom, de stap `remove-build-account` (echt in Windows PowerShell 5.1 met nep-cmdlets: op SID, profielen en mappen, weigering van een SID die geen gewoon lokaal account is, mislukken als er iets blijft staan, een map `rise-sysprep` die blijft staan), Run Command (inline, asynchroon, verwijderd na het lezen, slagen alleen met `Succeeded`, afsluitcode 0 en `EXIT=0`, een onderbreking en een onverwachte herstart), de herstart met veranderde boottijd, Windows Update in passes (met `-AcceptEula`; de lus eindigt pas na een verse pas zonder werk), de extensies (verwijderen via ARM, een beleid dat ze terugzet, de minimumleeftijd van 25 minuten, na sysprep alleen lezen), het vastleggen (alleen `RISE-CAPTURE` is bewijs, de VM sluit niet zelf af, deallocate en generalize), de waarschuwingen van de VM-scripts (geen fout, wel in de samenvatting) en het contract met de echte scripts van `image/build/vm` (parsen in Windows PowerShell 5.1, parameters, `ImageState`, resultaatregels), de versies (eerste uit de VM met de regio van de tweede gallery als replica, tweede uit de eerste versie met `Full` pas als elke doelregio `Completed` meldt, geen status is niet klaar), het beveiligingstype en de generatie (fail closed), de hele run en negen foutpaden (de VM is dan altijd weg en er is niets onbedoeld vastgelegd), de diagnosemodus (`buildVm.continueAfterStepFailure`: de stappen na een stapfout, een uitvoer zonder `EXIT=` als stapfout, de diagnosestappen, niets vastleggen, geen test-VM, de samenvatting, en dat een fout van de omgeving nog afbreekt), de plek van een fout in het omhulsel (`PLEK` en `STAPEL`), de preflight zonder de VM-scripts, de controle (`mode: check`), het opruimen van een run zonder sjabloon en de kosten |
| `Test-BuildAzSafe.ps1` | het vervangen van ID's door `<id>` en van geheimen door `<geheim>`, wat de pipeline van een foutmelding toont (alleen codes van de lijst, rolacties en vaste eigenschappen, nooit vrije tekst met namen van een tenant, beleid of e-mailadressen), de lijst met toegestane `az`-opdrachten (een provider en sloten alleen lezen; bij uitrollen alleen `create`, `show` en `validate`; geen rollen; voor de vm-methode `vm run-command create`, `show` en `delete`, `vm extension list` en `delete`, `vm deallocate`, `vm generalize` en `sig image-version create`, en geen `vm create`, `vm capture` of `vm extension set`), de modus alleen lezen en valideren van de controle en dat geen script `az` rechtstreeks aanroept |
| `Test-BuildSafeOutput.ps1` | wat de samenvatting toont van tags, namen, `managedBy`, het activiteitenlogboek, sloten, resources en tekst van een test-VM: alleen bekende velden en namen in een vaste vorm |
| `Test-BuildWorkflow.ps1` | de tekst van de workflow: environment, rechten, concurrency, vaste SHA's, elke `az`-aanroep via `Invoke-AzSafe`, geen `az login`, geen artifacts, geen geheimen in het log, de maskeerstap vóór `azure/login`, de modi `build`, `check` en `cleanup`, dat opruimen alleen bij `build` draait, en dat de tijden van de job, de stappen, het opruimen en het schema bij elkaar passen (ook voor `rise-smoke.json` en `rise-test-aib.json`) |
| `Test-BuildOrchestration.ps1` | de Azure-stappen van de bouwmethode `aib` en het opruimen met een nep-`az`: de controle van de providers, de volgorde, de controle van de groepen van de installatie (naam en tags) vóór er iets naartoe gaat, de groep van de run die nooit wordt overgenomen, elke uitrol met zijn validatie, de wachttijd die binnen het einde van de bouwstap blijft, de samenvatting met de acties uit het logboek en de sloten, het haakpunt voor de tests na de build, het opruimen (een lopende build eerst annuleren, een groep die niet van de run is niet aanraken, de regels van de herstelrun) en de meting van het opruimen van de Container Instance |
| `Test-BuildTemplate.ps1` | het gebouwde Image Builder-sjabloon: elke stap na de pakketten heeft `-Apply`, geeft de afsluitcode door en ruimt op; de gegenereerde regels draaien in Windows PowerShell 5.1; het buildnummer van Windows; de namen van de stappen |
| `Test-BuildCheck.ps1` | de controle zonder iets te maken (`mode: check`) met een nep-`az`: alles slaagt en er gaan alleen leesopdrachten en validaties uit, een ontbrekende groep, een groep die niet van de installatie is, een provider die niet op `Registered` staat, een fout in het sjabloon, een dienst die niet kan valideren, ontbrekende rechten (met de rolactie), een aanmelding die mislukt, sloten, een run of configuratie die niet klopt (dan geen enkele aanroep), en dat er nergens een ID in staat |
| `Test-BuildPostBuild.ps1` | de teststap na de build met een nep-`az` met toestand: beide modi, de herstart en de restart-limiet, een eerste start die niet klaar komt, een VM-agent die niet `Ready` wordt, een mislukte aanvalstest, het bewijs in stukken, meer galleries, de grens van 20 VM's, de tijd die nog over is, de validaties, geheimen en ID's in het log, dat de tekst van de VM niet in het log komt, dat altijd wordt opgeruimd, en de image-controle van zes punten (in orde, afwijking, niet gemeten, ook echt in Constrained Language Mode, met een nagemaakte systeemschijf voor de mappen `rise-*`) |
| `Test-BuildRunCommand.ps1` | de scripts in `image/build/runcommand` echt in Windows PowerShell 5.1: syntaxis, het bewijs in stukken en weer samenvoegen, en het hulpscript in Constrained Language Mode |
| `Test-BuildEntryPoints.ps1` | de scripts als eigen proces: de preflight in een tijdelijke git-repository, de controle (`-Mode check`) met een nep-`az` op het pad, het opruimen met een nep-`az`, `Add-LogMask.ps1` zoals de runner het start, en de regel voor `param`-blokken |
| `Test-BuildVmInventory.vm.ps1`, `Test-BuildVmScripts.vm.ps1` | de VM-scripts in Windows PowerShell 5.1: inventaris en vergelijking, plan-modus, hashcontrole, rechten, `-SkipBuildFolder` en `-Clean` van `Install-Payload.ps1`, en het echte standaardpad van `Install-Packs.ps1` (zonder `-PackRunner`: een `install.ps1` met 0, met 3 en met een `throw`, de regels in de uitvoer, en het contract dat een uitvoerder precies een getal teruggeeft) |
| `live/Live-InstallPacks.vm.ps1` | alleen op de wegwerp-runner (`image-live-tests.yml`): `Install-Packs.ps1 -Apply` met `rise-testapp`, de echte uitvoerder, inventaris en `sfc /verifyonly` |
| `Test-PackLint.ps1` | elke geweigerde situatie van de pakkettoets (ook een eindpunt dat het platform adresseert), en een goed pakket |
| `Test-Manifest.ps1` | het manifest: doelpaden, hash met LF, volgorde, schema, en dat een bestand dat geen tekst is, het manifest laat mislukken |

De inventaris heeft ook een test met de echte providers van de machine. Die leest alleen. Hij duurt ongeveer een minuut.

### Controle van de vlaggen van az

`Test-AzFlags.ps1` voorkomt dat een verkeerde vlag pas in de eerste echte run opvalt. Een nep-`az` kent elke vlag die de code hem geeft, dus de andere tests zien zo'n fout niet. De fout waar dit om begon: `az vm run-command show` had `--expand instanceView`, maar de vlag heet `--instance-view` (een vlag zonder waarde). Elke statuspoll had gefaald en de eerste run was op de eerste stap gestopt. Een permanente test haalt zulke fouten er nu uit:

- Ze leest met de AST van PowerShell elk script onder `image/build` (zonder `vm` en `runcommand`: die draaien op een VM en roepen `az` niet aan) en zoekt elke aanroep van `Invoke-AzSafe`. Alleen het argument `-Arguments` telt, dus de naam van de functie, commentaar en gewone tekst niet. Staan de argumenten in een variabele (`$arguments = @(...) + ...`, ook met `+=`) of in een som met een lijst die een variabele is (`$basis + @(...)`, `+ $bron +`), dan lopen de toewijzingen in dezelfde functie mee, zodat de vlaggen in die lijsten ook worden gecontroleerd.
- De opdrachtwoorden zijn de letterlijke woorden voor de eerste vlag (minstens twee). Kan de test de woorden of de argumenten van een aanroep niet lezen, dan is dat een fout en geen stilte.
- Per verschillende opdracht draait ze `az <opdracht> --help`: offline, met een tijdelijke configuratiemap, dus zonder aanmelding, zonder de instellingen van de machine en zonder iets naar Azure. De opdracht moet bestaan (de helptekst begint met `Command` en haar naam; een groep is geen opdracht) en elke vlag moet aan het begin van een regel in de lijst met argumenten staan, ook als een andere naam ervoor staat (`--name --run-command-name`). Een vlag die alleen in de lopende tekst van een beschrijving voorkomt, telt niet. De algemene vlaggen `--output`, `--query`, `--only-show-errors`, `--subscription`, `--debug`, `--verbose` en `--help` zijn vrijgesteld.
- Negatieve tests laten zien dat de controle ook echt faalt: een verzonnen vlag, de oude `--expand` bij `az vm run-command show` en een verzonnen opdracht geven elk een probleem, met de plek in de code.
- Is `az` niet op de machine, dan staat er `SKIP` en slaat de test de controle tegen de helptekst over. De lezer van de code en de vergelijking met een kopie van een helptekst worden dan wel getoetst. De runner van de workflows heeft `az`, en een pipeline-run gebruikt die versie ook, dus de vlaggen worden gecontroleerd tegen de versie die de run gebruikt.

Wat dit bewijst: dat de opdrachten en vlaggen bestaan in de `az` die de test draait (op 22 december 2026: 2.94.1, 34 opdrachten, 99 vlaggen). Wat niet: de waarden van de vlaggen, de vorm van de antwoorden en of de opdracht in Azure werkt.

Wat de tests niet bewijzen: dat de workflow, de Bicep-bestanden of het sjabloon in Azure werken. Daarvoor is een echte run nodig.

## Open punten

Niets hiervan is in Azure gemeten.

1. **De hele run.** Er is geen build uitgevoerd. De duur is onbekend. De aanname is 2 uur voor de kosten; de tijdslimiet volgt uit de configuratie (nu 150 minuten in `rise-test.json`, hoogstens 210; zie "Tijden"). Voor de bouwmethode `vm` zie "Niet gemeten (bouwmethode vm)".
2. **De staging-groep (P-12).** Of de `IT_`-groep verdwijnt als het sjabloon wordt verwijderd, welke tags en welke `managedBy` ze heeft en welke acties de run gebruikte, volgt uit de eerste run. Zo ook of de service-principal van Image Builder zelf Contributor nodig heeft. Volgens de bron geldt dat alleen bij een bestaande staging-groep, en deze keten maakt er geen aan.
3. **Slot op het netwerk en de Container Instance.** Of een `CanNotDelete`-slot op `rg-rise-aibnet` het opruimen van de Container Instance blokkeert, staat niet in de documentatie. De opruimstap meet het. De keten kan een slot niet verwijderen. Blijkt het een probleem, dan beslist de eigenaar: geen slot op die groep, of de netwerkmodus `managed` (dan maakt Image Builder zelf een netwerk in de staging-groep).
4. **Versies na het verwijderen van het sjabloon.** Dat de gallery-versies blijven staan als het sjabloon wordt verwijderd, staat niet in de documentatie. De eerste run toont het. De opruimstap controleert het nog niet.
5. **Einddatum.** `endOfLifeDate` is geen eigenschap van de SharedImage-uitvoer in API 2025-10-01. De workflow zet ze na de build met `az sig image-version update --set publishingProfile.endOfLifeDate=...`. Het blokkeren van verwijderen vóór de einddatum is niet ingesteld. Het verwijderen van een versie voor de einddatum is dus niet tegengehouden.
6. **Versienummer.** Het formaat is `jjjj.m.n` zonder voorloopnul. Of `2026.01.1` ook mag, is niet vastgesteld.
7. **NVMe.** Learn noemt de eigenschap `DiskControllerTypes` (NVMe-FAQ) en `DiskControllerType` (pagina over Compute Galleries). De naam is niet vastgesteld; `gallery.bicep` heeft haar als parameter. Standaard is er alleen SCSI. Er is geen versie gemeten die met NVMe start.
8. **Trusted Launch.** Of de gekozen Windows 11-SKU `TrustedLaunchSupported` heeft, is niet gecontroleerd. Bron en bestemming moeten beide `TrustedLaunchSupported` zijn.
9. **Windows-versie en buildnummer.** Het sjabloon gebruikt `latest` uit de configuratie. De filters van Windows Update sluiten previews en feature updates uit, maar pinnen de release niet. De stap `verify-windows-build` controleert daarom na de updates dat het OS-buildnummer bij de sku hoort (25H2 is 26200: Learn noemt dat nummer bij KB5072033; op een build is het niet gemeten). Een andere hoofdversie laat de build mislukken; een sku die de pipeline niet kent, geeft een waarschuwing. De exacte bronversie komt uit `exactVersion` van het sjabloon en staat in de samenvatting en als tag. De betekenis en de vorm van die tekst zijn niet vastgesteld. Het buildnummer na Windows Update schrijft `Install-Payload.ps1` in `C:\RISE\build-info.json`. De workflow kan het niet lezen, want er is geen pad van de VM naar de workflow.
10. **Licentie en prijs van de build-VM.** Of de build-VM de Windows-meter of `Windows_Client` krijgt, is niet gedocumenteerd. De schatting gebruikt de Windows-meter en is dus een bovengrens.
11. **Kosten van het netwerk.** Bij `aib` blijven de NAT gateway en het publieke IP van het bouwnetwerk bestaan en kosten per uur. Die kosten zijn niet gemeten en zitten niet in de schatting. Het testnetwerk van een test-VM zit er wel in, voor de duur van de test-VM. Bij `vm` staat het netwerk van de bouw-VM in de groep van de run en gaat het met de groep weg; de schatting telt het mee voor de duur van de bouw-VM.
12. **Inventaris.** De lijst met werk van Windows zelf dat de inventaris negeert (Windows Update-taken, Defender), is een eerste inschatting. Er is geen echte build-VM gemeten. Valse meldingen zijn mogelijk. Ook is niet gemeten of `sfc /verifyonly` op een vers gebouwde VM met 0 eindigt.
13. **Grootte van het manifest in het sjabloon.** Learn noemt geen grens voor een PowerShell-stap in het sjabloon. Het manifest is nu 35 bestanden groot: ongeveer 7,4 kB als JSON en 9,9 kB als base64, in 10 stukken in het sjabloon. Het groeit met de payload en het beleid. Een grens is niet gemeten.
14. **Defender tijdens de build.** Niet gedocumenteerd of Defender de build verstoort.
15. **Beleid en lockdown.** De uitvoer van de generatoren in `image/policy` (zoals `.cip` en `Registry.pol`) kan niet in git staan. Het manifest bevat daarom de bronnen (`*.json`, `*.xml`) en de modules (`*.psm1`) onder `C:\RISE-build\policy\`. De stap `policy` (`image/build/vm/Build-Policy.ps1`) maakt de uitvoer op de VM en schrijft hem naar `C:\RISE\policy\`. Dat de stappen met `-Apply` draaien, regelt het sjabloon nu (zie "Stappen na de pakketten"; de opmerking in `image/build/vm/README.md` dat het sjabloon de stappen zonder `-Apply` aanroept, is daarmee achterhaald). Wat het contract verder niet dekt, staat in dat bestand.
16. **`smoketest.ps1`.** Het manifest zet `smoketest.ps1` van een pakket niet in het image: `image/README.md` noemt onder `C:\RISE\packs\<pack>\` alleen `pack.json`. De teststap na de build draait daarom alleen de probe en de aanvalstest; een rooktest van een pakket is er niet bij.
17. **Replica's en ZRS.** De testconfiguratie gebruikt 1 replica per gallery en geen ZRS. Voor een productieconfiguratie is dat niet besloten. Bij `vm` krijgt de eerste versie bovendien een extra replica in de regio van elke latere gallery (zie "De versies"); die kost opslag in die regio zolang de versie bestaat, en is niet in de kostenschatting opgenomen.
18. **Opdrachten van `az`.** Elke opdracht en elke vlag die de keten aan `az` meegeeft, wordt bij elke testronde gecontroleerd tegen `az <opdracht> --help` (`Test-AzFlags.ps1`, zie "Controle van de vlaggen van az"). Daaruit viel op 22 december 2026 `--expand` bij `az vm run-command show` op (de vlag is `--instance-view`). Niet gemeten zijn de waarden van de vlaggen (bijvoorbeeld het tijdformaat van `--start-time`, `--select` en `--query` samen bij `az monitor activity-log list`, `--script @bestand`, `--timeout-in-seconds` en `--target-regions regio=aantal`) en de vorm van de antwoorden. Het activiteitenlogboek kan sneller of trager zijn dan de wachttijd van 90 seconden.
19. **Validatie.** Of `az deployment group validate` voor `Microsoft.VirtualMachineImages/imageTemplates` iets controleert, en welke melding Azure geeft als validatie niet kan, is niet vastgesteld. Zie "Valideren voor het uitrollen". Een fout die de pipeline niet als "validatie kon niet draaien" herkent, stopt de run, ook als de oorzaak bij de dienst ligt.
20. **De volgorde van valideren en versie.** De validatie van de test-VM draait pas nadat de imageversie bestaat, want de VM verwijst ernaar. Een fout in `test-vm.bicep` valt dus pas na de build op. De Bicep-compilatie in de offline job vangt de fouten die de compiler kent.
21. **De tijdslimiet van de job.** Een job op een door GitHub gehoste runner draait hoogstens 360 minuten. De job, de bouwstap en de opruimstap hebben nu 360, 270 en 80 minuten, en de run eindigt zelf 15 minuten voor het einde van de bouwstap (zie "Tijden"). Of de opruimstap draait als GitHub de bouwstap toch afbreekt (een time-out van de stap), is niet vastgesteld; de herstelrun (`mode: cleanup`) en de tag `delete-after` zijn het vangnet. Of 80 minuten genoeg zijn voor het opruimen van een build die door een time-out is gestopt, is niet gemeten: de wachttijden samen zijn 72.
22. **De controle (`mode: check`).** Ze is niet in Azure gedraaid. Dat `az deployment group validate` niets achterlaat (geen uitrol in de lijst, geen resource en, voor het sjabloon, geen `IT_`-groep), volgt uit Learn en uit de beschrijving van de opdracht en is niet gemeten. Na de eerste run is dat te zien in het activiteitenlogboek van de groepen.
23. **Validate en de rollen van de pipeline.** Of de preflight van validate de roltoewijzingen van `id-rise-proof` herkent, is niet vastgesteld (zie "Controle zonder iets te maken"). Herkent ze die niet, dan zegt de controle ten onrechte `mislukt`. Weigert Azure alleen bij het echte uitrollen, dan zegt ze ten onrechte `gelukt`. Het antwoord is een toets vooraf, geen bewijs.
24. **Validate en een mogelijke fout in de CLI.** Een notitie in de repository `microsoft/azure-skills` (`skills/azure-app-onboard/deploy/references/preflight-checks.md`) zegt dat `az deployment group validate` een bekende fout geeft in de CLI (`HTTP stream consumed`). Dat is een tekst van een derde en geen documentatie van de CLI, en het is niet nagegaan. Komt die melding in een run voor, dan geldt ze niet als "de validatie kon niet draaien": de controle meldt `mislukt` en een build stopt. De eerste run in de modus `check` toont het. Daarna volgt een besluit.
25. **Het sjabloon in de groep van de identiteit.** Of de validatie van een `imageTemplates` in `rg-rise-aib-we` slaagt terwijl de gallery en de image-definitie waar het sjabloon naar verwijst nog niet bestaan (de controle maakt ze niet), is niet vastgesteld. Zegt Azure dat die ontbreken, dan staat dat in de melding. Dat is dan geen fout in het sjabloon. Staat er geen groep voor de identiteit, dan is dit onderdeel `niet beantwoord`.
26. **De melding bij een weigering.** Dat de melding van Azure bij ontbrekende rechten de woorden `AuthorizationFailed`, `does not have authorization` of `not authorized` bevat, is een aanname. Staat er iets anders, dan is de controle wel `mislukt`, maar noemt het schrijfantwoord de rolactie niet en is het `niet beantwoord`.
27. **De lijst met foutcodes.** `$script:KnownAzureErrorCodes` in `Invoke-AzSafe.ps1` is niet volledig. De pipeline telt een code die er niet op staat en toont hem niet. Welke codes Image Builder in zijn meldingen noemt, en in welke vorm de melding van de laatste run is opgebouwd, is niet vastgesteld: daarom zoekt de pipeline in zo'n melding ook elke code van de lijst die er los in staat (alleen een code van meer dan een woord). De eerste mislukte run toont of de samenvatting genoeg zegt; zo niet, dan komt er een code op de lijst, met een test. De eigenschappen van het sjabloon die de pipeline in een vaste vorm toont (`Could not find member 'x' on object of type 'y'`, het pad, de regel en de kolom) zijn de vormen die Resource Manager gebruikt voor zulke fouten. Ze zijn niet gemeten.
28. **De aanmelding.** Bij een mislukte aanmelding drukt `azure/login` de tekst van Entra ID af. Die kan de naam van de tenant bevatten en is niet te filteren (zie "De actie `azure/login`"). Wat de actie bij een geslaagde aanmelding afdrukt, volgt uit de broncode en is niet gezien.
29. **Annuleren.** De waarden van `lastRunStatus.runState` die de pipeline als eindstatus ziet (`Succeeded`, `PartiallySucceeded`, `Failed`, `Canceled`) en als lopend (`Running`, `Canceling`), en de duur van `az image builder cancel` tot een eindstatus, zijn gelezen in de documentatie en niet gemeten. De wachttijd van 15 minuten is een aanname. Een sjabloon dat nooit liep, heeft geen `runState`; de pipeline annuleert dan niet.
30. **De tags van de groepen van de installatie.** De controle van de groepen leest de tags `rise-owner` en `rise-purpose`. De installatie zet ze (zie `deploy/bootstrap/Install-RiseAzure.ps1`). Of de groepen die nu in Azure staan ze echt hebben, is niet gecontroleerd. De eerste run in de modus `check` toont het: ontbreekt een tag, dan is de controle `mislukt` en gaat er niets naartoe.
31. **Een versie vrijgeven.** De bouwmethode `vm` laat de versies op `excludeFromLatest` staan; ze komen pas in `latest` als iemand dat zet. De pipeline doet dat na geslaagde tests niet: de goedkeuring van een versie is een besluit van de eigenaar. Een stap in de workflow die de vlag omzet (`az sig image-version update --exclude-from-latest false`) is niet gebouwd en niet toegestaan in `Invoke-AzSafe`.
32. **Tijd voor twee galleries.** Een volledige run met Windows Update en twee galleries kan de 255 minuten van de bouwstap overschrijden (zie "Tijden"). De run stopt dan zichzelf, de bouw-VM is weg en een versie kan nog repliceren. Of die grens verhoogd moet worden of de tweede gallery in een aparte run hoort, volgt uit de eerste echte run.

## Verzoeken aan andere eigenaren

- **De eenmalige installatie (`deploy/`):** de rollen en scopes uit "Wat de eenmalige installatie moet leveren" (`RISE Image Builder` voor `id-rise-aib` op beide gallery-groepen, `RISE Image Builder Network` voor `id-rise-aib` op `rg-rise-aibnet`, `RISE Proof Contributor` voor `id-rise-proof` op het subscription en Managed Identity Operator voor `id-rise-proof` op `id-rise-aib`), de zeven resource providers op `Registered`, en de resource groups van de galleries en het netwerk met tags en sloten. Kan het subscription geen eigen rollen hebben, dan geldt de terugval op ingebouwde rollen uit "De rollen".
- **De scripts voor de VM (`image/build/vm`):** `Update-Windows.ps1` en `Prepare-Capture.ps1` volgens "Het contract met de VM-scripts" (de resultaatregels `RISE-WU` en `RISE-CAPTURE` met `state`, sysprep onder een tijdelijk beheerdersaccount, geen eigen afsluiting van de VM). De lockdown past gebruikersrechten aan: controleer dat het tijdelijke account daarna nog een geplande taak kan draaien.
- **De lockdown-stap (`image/build/vm/Lockdown.ps1`, zie `image/policy/lockdown.md`):** verwijdert `C:\RISE-build` als allerlaatste actie. Dat is de enige plek: de stappen vóór de lockdown hebben de map nodig (`shell`, `policy`, `config.json`, `vm` en `packs`). De laatste `Install-Payload.ps1` haalt alles buiten `vm` en `packs` opnieuw op en controleert het, en laat de map verder staan. De lockdown moet met `-Apply` draaien: het sjabloon roept hem zo aan.
- **De instellingen (het plan van de firewallregels):** de toets van een pakket (`Test-Pack`) ziet de naam van een eindpunt en niet het adres waarnaar de naam verwijst. Een tweede controle op de omgezette adressen (platform, loopback, link-local, privé) hoort bij het plan van de firewallregels op de VM.
- **De applicatiecontrole (`image/policy/appcontrol`):** `Test-Pack` leest `block-list.json` zonder vast formaat: elke tekst die op een programmanaam lijkt telt als verboden. Meld het formaat en de lijst met toegestane COM-objecten als de toets die moet gebruiken.
- **De eerste start en de probe (`image/payload`):** `C:\RISE\build-info.json` bestaat na de build (`imageVersion`, `windowsBuild`, `commit`, `builtUtc`). De probe kan het lezen. De teststap vergelijkt `imageVersion` uit de probe met de gebouwde versie. Meld het als de naam of de vorm van het bestand, van de probe of van `acceptance-result.schema.json` verandert.
- **De applicatiecontrole (`image/policy/appcontrol`):** de teststap roept `image/tools/Get-AppControlAuditSigners.ps1` aan met `-Path <XML-bestand>` en `-Compress` en leest de JSON op de uitvoer (`candidates`, `unsigned`, `events`, `notes`). Verandert de parameter of de vorm van de uitvoer, meld het dan. De modus komt uit `appControl.mode` in de configuratie.
- **De eenmalige installatie (teststap):** de teststap gebruikt alleen wat `RISE Proof Contributor` op het subscription geeft (VM's en netwerken maken, `runCommand/action`, `deployments/validate/action`). De VM krijgt een systeemtoegewezen identiteit zonder rol. Er is quotum nodig voor `Standard_D4s_v5` in de doelregio's van de galleries die in `postBuild.galleries` staan; de pipeline vraagt nooit een quotaverhoging aan.
