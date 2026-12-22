# De bouwketen van het image

Deze map bevat wat de pipeline nodig heeft om een nieuwe imageversie te bouwen. Image Builder maakt het image uit een Marketplace-image van Windows 11 en de bestanden van deze repository. Het resultaat komt in twee Azure Compute Galleries: een primaire en een standby.

Status: de keten is niet in Azure uitgevoerd. De tests draaien zonder Azure, met een nep-`az`. Wat daarmee niet is aangetoond, staat onder "Open punten" en bij "Niet vastgesteld" in de paragraaf over de teststap na de build. De eerste Azure-run hoort `mode: check` te zijn: die leest en valideert alleen, maakt niets en kost niets (zie "Controle zonder iets te maken").

## Onderdelen

| Pad | Wat |
|---|---|
| `.github/workflows/image-build.yml` | de workflow: tests, controles, bouwen, controleren zonder iets te maken of opruimen |
| `image/bicep/gallery.bicep` | een Compute Gallery met één image-definitie |
| `image/bicep/build-network.bicep` | het bouwnetwerk met NAT gateway |
| `image/bicep/image-template.bicep` | het Image Builder-sjabloon |
| `image/bicep/test-vm.bicep` | de test-VM met een eigen testnetwerk, voor de teststap na de build |
| `image/build/Invoke-ImageBuild.ps1` | de volgorde van de Azure-stappen (`-Mode build`) en van de controle (`-Mode check`) |
| `image/build/ImageCheck.Lib.ps1` | de controle zonder iets te maken: de uitkomst per controle, het schrijfantwoord en de samenvatting |
| `image/build/Invoke-ImageCleanup.ps1` | opruimen van een run en herstelrun |
| `image/build/Invoke-AzSafe.ps1` | de enige plek waar `az` wordt aangeroepen |
| `image/build/ImageBuild.Lib.ps1`, `ImageBuild.Azure.ps1` | functies voor de configuratie, de parameters, het valideren en uitrollen en de `az`-aanroepen |
| `image/build/ImageManifest.Lib.ps1`, `New-ImageManifest.ps1` | het manifest met de bestanden voor de VM |
| `image/build/Invoke-PostBuildTests.ps1`, `PostBuild.Lib.ps1` | de teststap na de build: test-VM, probe, aanvalstest en bewijs |
| `image/build/runcommand/*.ps1` | scripts die Run Command op de test-VM uitvoert (niet in het image en niet in het manifest) |
| `image/build/post-pack-steps.json` | de stappen na de pakketten (beleid, schil, lockdown) |
| `image/build/vm/Install-Payload.ps1`, `Install-Packs.ps1`, `Inventory.ps1` | scripts die op de build-VM draaien |
| `image/tools/Test-Pack.ps1`, `RisePack.Lib.ps1` | de toets van een applicatiepakket |
| `image/config/rise-test.json` | de configuratie voor het testsubscription |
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

De configuratie volgt `image/schemas/image-config.schema.json` en bevat alleen namen, geen ID's: de Windows-bron (publisher, offer, sku, versie), de grootte van de build-VM, per gallery de naam, de resource group en de doelregio's met replica's, het netwerk, de lijst met pakketten, `versioning.endOfLifeDays` en de sectie `postBuild` voor de teststap na de build. De regio's staan in de configuratie en niet in de code.

De Azure-job gebruikt de drie secrets van de environment: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` en `AZURE_SUBSCRIPTION_ID`. Er is geen client secret en geen certificaat. De aanmelding gebruikt OpenID Connect via `azure/login`. Of de tests na de build draaien, staat in de configuratie (`postBuild.enabled`) en niet in een omgevingsvariabele. Verder is er een instelling in de omgeving van de scripts:

| Variabele | Betekenis |
|---|---|
| `RISE_DISK_CONTROLLERS` | lijst met schijfcontrollers voor de image-definitie, bijvoorbeeld `SCSI,NVMe`; standaard `SCSI`; de workflow zet haar niet |

## Een run

### Controles zonder Azure (job `offline`)

Deze job heeft geen environment en geen toegang tot Azure.

1. `image/tests/Run-AllTests.ps1`.
2. `Invoke-ImageBuild.ps1 -PreflightOnly`: leest en controleert de configuratie (schema en inhoud), toetst elk pakket met `Test-Pack`, leest de stappen na de pakketten, maakt het manifest en controleert het, controleert de sectie `postBuild` (ook als de tests uit staan), de grens van 20 VM's en het testprofiel, compileert de vier Bicep-bestanden met `bicep build` en maakt de parameters (een proefrun, zonder ze uit te rollen).

### Azure (job `azure`, `mode: build`)

De job start na goedkeuring van de eigenaar. Er draait nooit meer dan één Azure-run tegelijk (`concurrency: rise-azure`, zonder annuleren).

1. Controles op de run: de ref is `refs/heads/main`, de commit-SHA is 40 tekens, `HEAD` is die commit en de werkmap is schoon.
2. Controle van de resource providers `Microsoft.VirtualMachineImages`, `Microsoft.Compute`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.Network`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity` (Learn). De workflow leest alleen (`az provider show`). Staat er een niet op `Registered` of is de staat niet te lezen, dan stopt de run met een melding die alle providers noemt, nog voor er iets is gemaakt. Registreren doet de eenmalige installatie, nooit de workflow.
3. Controle dat de resource groups van de galleries en van het bouwnetwerk bestaan. De workflow maakt ze niet. Ontbreekt er een, dan stopt de run met een melding in het Nederlands.
4. Het lezen van de sloten op die groepen (alleen lezen, zie "Gemeten voor proef P-12").
5. Elke uitrol wordt eerst gevalideerd (zie "Valideren voor het uitrollen"). Dan volgt de uitrol van het bouwnetwerk (modus `own`) en van de galleries, elk in de eigen resource group. Dit is idempotent (incrementeel). De sloten op die groepen blijven staan: de pipeline kan ze niet schrijven of verwijderen.
6. Het volgende versienummer: `jjjj.m.n`, zonder voorloopnul. `n` telt door per maand, over beide galleries.
7. Een resource group voor deze run: `rg-riseproof-image-<run-id>` (met `-<poging>` vanaf de tweede poging), met de tags `rise-owner=rise`, `workload=rise`, `rise-run`, `rise-created-utc` en `delete-after` (8 uur later). De naam begint met `rg-rise`, zodat het verwijderscript de `IT_`-groep van Image Builder herkent.
8. Validatie en uitrol van het sjabloon in die groep, daarna `az image builder run --no-wait`.
9. Wachten in een begrensde lus. De limiet is `buildTimeoutMinutes` uit de configuratie plus 30 minuten. Bij de limiet annuleert de workflow de build en faalt de run.
10. Lezen van de uitkomst: per gallery de versie. Daarna zet de workflow per versie de einddatum en de tag `rise-source-version` (de exacte Windows-bronversie). Mislukt dat, dan is het een waarschuwing en geen fout.
11. De teststap na de build (zie hieronder), alleen als `postBuild.enabled` in de configuratie `true` is. Mislukt die, dan faalt de run en komt de versie niet op de lijst met goedgekeurde versies.
12. De feiten voor proef P-12 en de samenvatting (zie hieronder). Dat gebeurt ook als de run mislukt.

### Valideren voor het uitrollen

Voor elke Bicep-uitrol (het bouwnetwerk, elke gallery, het sjabloon en de test-VM met zijn extensie) draait `az deployment group validate` met dezelfde naam, resource group, sjabloon en parameters als de uitrol. Validatie maakt niets. Een fout in het sjabloon of de parameters, zoals een verkeerde eigenschapsnaam, valt zo op voordat er iets is gemaakt: de run stopt dan met de melding van Azure (zonder ID's) en de samenvatting noemt welke validatie mislukte. Bij de test-VM valideert de pipeline vóór de VM meetelt voor het budget.

Kan de dienst zelf niet valideren, dan is dat een waarschuwing en geen fout: de uitrol gaat door zonder die controle en de samenvatting zegt dat. Alleen deze signalen tellen als "de validatie kon niet draaien": een weigering van de actie `Microsoft.Resources/deployments/validate/action`, `ServiceUnavailable`, `InternalServerError`, `GatewayTimeout`, `RequestTimeout`, `TooManyRequests`, `NotImplemented`, `ValidationNotSupported`, een melding dat validatie niet wordt ondersteund, een verbindingsfout of een time-out. Elke andere fout is een fout in het sjabloon of de parameters en stopt de run. Welke melding Azure echt geeft als validatie niet kan, is niet vastgesteld: de lijst is een aanname. De samenvatting noemt per uitrol `geslaagd`, `niet uitgevoerd` of `mislukt` en hoeveel er slaagden.

### Opruimen (laatste stap, `if: always()`)

`Invoke-ImageCleanup.ps1 -Mode Run` verwijdert eerst expliciet de VM's in de resource group van de run (de test-VM's, ook als de run mislukte of werd afgebroken), leest dan wat er in de staging-groep staat, verwijdert het sjabloon, wacht tot de `IT_`-groep weg is, controleert dat dat zo is en verwijdert daarna de resource group van de run. Blijft er iets staan, dan faalt de stap en staat het in de samenvatting. Een VM die niet expliciet te verwijderen is, staat in de samenvatting; de verwijdering van de groep neemt hem dan mee.

De samenvatting zegt of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep is geslaagd, welke soorten resources er voor en na in de staging-groep stonden en welke actie uit het activiteitenlogboek is mislukt. De Container Instance zit in een subnet van het bouwnetwerk. Een slot op de resource group van dat netwerk kan het opruimen ervan blokkeren. Dat staat niet in de documentatie, dus deze run meet het. Contributor kan een slot niet verwijderen: staat de Container Instance er na het opruimen nog, dan hoort het slot bij de installatie en niet bij de pipeline.

### Herstelrun (`mode: cleanup`)

`Invoke-ImageCleanup.ps1 -Mode Leftovers` ruimt alleen op wat van dit project is: resource groups met het voorvoegsel `rg-riseproof-image-` en de tag `rise-owner=rise`, en staging-groepen die met `IT_rg-riseproof-image-` beginnen. Een groep zonder leesbare tag `rise-created-utc` slaat het over, tenzij het aantal uren 0 is. Ook hier gaan de VM's in zo'n groep eerst expliciet weg.

### Controle zonder iets te maken (`mode: check`)

Dit is de eerste Azure-run: gratis, en zonder iets te maken. De run leest en valideert alleen. Hij start de VM's niet, bouwt niets, maakt geen resource group en ruimt dus ook niets op: de stap "Ruim het sjabloon en de resource groups van deze run op" draait alleen bij `build`. De run laat zien of de installatie klopt voordat een build geld kost.

`Invoke-ImageBuild.ps1 -Mode check` doet, in deze volgorde:

| Controle | Wat | Met |
|---|---|---|
| Run | de ref is `refs/heads/main`, de commit-SHA is 40 tekens, `HEAD` is die commit en de werkmap is schoon | git |
| Zonder Azure | dezelfde controles als de job `offline`: configuratie, pakketten, manifest, Bicep | `bicep build` |
| Aanmelding en leesrechten | de aanmelding met OpenID Connect werkt en de identiteit kan de resource groups van het subscription lezen (alleen het aantal komt in het log) | `az group list` |
| Resource providers | de zeven providers staan op `Registered` | `az provider show` |
| Resource groups | de groepen van de galleries, van het bouwnetwerk (modus `own`) en van de identiteit (`rg-rise-aib-we`) bestaan | `az group exists` |
| Sloten (P-12) | naam en niveau van de sloten op de twee gallery-groepen en de netwerkgroep, alleen lezen. Een gallery-groep zonder `CanNotDelete` en een slot op de netwerkgroep krijgen een opmerking. Dat is geen fout. | `az lock list` |
| Validatie | elke gallery in haar eigen groep, het bouwnetwerk in de netwerkgroep en het Image Builder-sjabloon in de groep van de identiteit | `az deployment group validate` |
| Schrijfantwoord | mag de identiteit van de workflow in de groepen schrijven? Zie hieronder. | afgeleid uit de validaties |

Elke controle heeft een van deze uitkomsten:

| Uitkomst | Betekenis |
|---|---|
| `gelukt` | de controle draaide en Azure of de configuratie is in orde |
| `mislukt` | de controle draaide en er is iets mis, bijvoorbeeld een groep die ontbreekt, een provider die niet op `Registered` staat, een fout in het sjabloon of een weigering wegens ontbrekende rechten |
| `niet beantwoord` | de controle kon niet draaien: de dienst kon niet valideren, of de controle is bewust overgeslagen (een validatie in een groep die er niet is; alle Azure-controles als de run of de configuratie niet klopt) |

De run is rood als een controle `mislukt` is. `niet beantwoord` is geen fout maar een open vraag. Een mislukte controle stopt de volgende niet. Alleen de controle van de run en de controles zonder Azure doen dat: zonder een geldige run of configuratie zijn er geen namen om te controleren, en dan gaat er niets naar Azure.

**Het sjabloon.** Een sjabloon hoort in de resource group van een run (`rg-riseproof-image-<run-id>`). Die groep bestaat nog niet en deze run maakt er geen. De controle valideert het sjabloon daarom in de groep van de identiteit, `rg-rise-aib-we`: die maakte de installatie al, en haar naam begint net als de groepen van een run met `rg-rise`. Kan de groep er niet zijn, dan valideert de controle het sjabloon niet en zegt dat (`niet beantwoord`). Het sjabloon `test-vm.bicep` valideert de controle niet: het hoort in de resource group van een run en verwijst naar een imageversie die er nog niet is.

**Mag de identiteit schrijven?** Dat is te beantwoorden zonder te schrijven met `az deployment group validate` op de gallery-groepen en de netwerkgroep. Learn zegt dat validate ook toetst of de aanroeper de resources in het sjabloon mag maken of wijzigen (`Preflight: Server-side validation before deployment`). Weigert Azure de uitrol wegens ontbrekende rechten, dan is het antwoord `mislukt` en noemt de samenvatting de groep en de rolactie. Weigert Azure niets, dan is het `gelukt`. Dat is een toets vooraf (best effort) en geen bewijs dat schrijven lukt. Learn zegt dat een preflight-controle op tenant- of managementgroepscope roltoewijzingen die via een managementgroep zijn geërfd niet altijd herkent, terwijl de echte uitrol ze wel eerbiedigt. Voor een uitrol in een resource group staat dat er niet. Of de preflight de gedelegeerde roltoewijzingen van `id-rise-proof` herkent, is niet vastgesteld. Er is bewust geen `az role assignment list`: die toont de gedelegeerde toewijzingen niet.

**Wat deze run niet laat zien.** Of `id-rise-aib` (de identiteit van Image Builder) echt werkt: haar rechten zijn alleen in een echte build te zien, en de roltoewijzingen zijn gedelegeerd en vanuit de beherende tenant niet terug te lezen. Verder het quotum en de beschikbaarheid van VM-maten, en de test-VM en de tests na de build.

**Alleen lezen, ook in de code.** Zolang de controle draait, weigert `Invoke-AzSafe` elke opdracht die niet lezen of valideren is (`Enable-AzSafeCheckOnly`). De controle gebruikt vijf opdrachten: `group list`, `group exists`, `provider show`, `lock list` en `deployment group validate`. Een test controleert dat dit de enige opdrachten zijn die uitgaan, en dat de helper `group create`, `deployment group create`, `image builder run`, `vm run-command invoke` en de andere schrijfopdrachten weigert.

**De samenvatting** (`$GITHUB_STEP_SUMMARY`) heeft de uitkomst, een tabel met per controle `gelukt`, `mislukt` of `niet beantwoord` en een toelichting, de sloten, de rolacties die Azure weigerde, wat de controle niet laat zien, de volgende stap en de telling voor het budget: `RISE-BUDGET vms=0 eur=0.00`. Er staan geen ID's in.

## Geen ID's in het log

Elke `az`-aanroep loopt via `Invoke-AzSafe.ps1`. Het script:

- geeft altijd `--subscription` en `--only-show-errors` mee en weigert `az login`, `az account` en een eigen `--subscription`;
- staat alleen de opdrachten toe die de keten nodig heeft: lezen, uitrollen, het sjabloon uitvoeren en verwijderen, de groepen van de run beheren en voor de test-VM de opdrachten `vm get-instance-view`, `vm run-command invoke`, `vm restart`, `vm delete` en `vm list`. Bij uitrollen mogen alleen `create`, `show` en `validate` in een resource group; verwijderen, annuleren, what-if en uitrollen op een ander niveau niet. Sloten mag de keten alleen lezen (`lock list`): een slot maken of verwijderen is geweigerd. Rollen en `az provider register` horen er niet bij. Alleen de woorden vóór de eerste optie tellen als opdracht, zodat een waarde achter een optie nooit voor een deel van de opdracht doorgaat;
- kent een modus alleen lezen en valideren (`Enable-AzSafeCheckOnly`) die de controle (`mode: check`) aanzet. Dan gaan alleen `group exists`, `group list`, `group show`, `deployment group show`, `deployment group validate`, `provider show`, `lock list`, `image builder show`, `show-runs` en `list`, `sig image-version list` en `show`, `resource list`, `monitor activity-log list`, `vm get-instance-view` en `vm list` door. Elke andere opdracht weigert de helper, ook als hij anders mag;
- vangt stdout en stderr op en vervangt elke GUID (ook zonder streepjes) door `<id>` voordat iets wordt getoond;
- kent een lijst met geheimen die de pipeline zelf maakt (het beheerderswachtwoord van een test-VM). Elke tekst gaat eerst door die lijst: het geheim wordt `<geheim>`, ook in de vorm met JSON- of URL-tekens;
- toont nooit de ruwe uitvoer van `az`.

De workflow uploadt geen artifacts: de repository is openbaar en iedereen kan ze lezen. Parameters worden als bestand aan `az` gegeven, niet als JSON op de opdrachtregel: PowerShell haalt de aanhalingstekens voor een `.cmd` weg. Het parameterbestand van een test-VM bevat het wachtwoord en gaat meteen na de uitrol weg.

## Wat er op de VM gebeurt

Het manifest (`manifest.json`) hoort bij één commit. Het noemt per bestand de bron in de repository, het doelpad op de VM, de SHA-256 en de klasse: `runtime` blijft in het image, `build` is alleen tijdens de build nodig. De SHA-256 is berekend over de inhoud met LF. Het manifest is deterministisch: dezelfde invoer geeft dezelfde bytes.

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
| `file-install-payload` | `Install-Payload.ps1` van GitHub bij de vaste commit, met `sha256Checksum` |
| `install-payload` | schrijft het manifest en draait `Install-Payload.ps1 -Apply -Class all` |
| `install-packs` | draait `Install-Packs.ps1 -Apply` voor de pakketten uit de configuratie |
| `file-install-payload-final`, `install-payload-final` | zet de RISE-bestanden opnieuw neer (`-Class runtime`), zodat een pakket ze niet kan verzwakken, en verwijdert `vm` en `packs` onder `C:\RISE-build` en het manifest |
| de stappen uit `post-pack-steps.json` | beleid, schil en lockdown, in die volgorde |

Na de laatste stap volgt geen herstart: de verborgen laatste stap van Image Builder voert sysprep uit. Alle scripts komen met `sha256Checksum` uit GitHub bij een vaste commit, nooit van een branchnaam.

### Install-Payload.ps1

Windows PowerShell 5.1, alleen ASCII, zonder modules. Zonder `-Apply` schrijft het niets en haalt het niets op (plan-modus). Het controleert dat de commit in het manifest die van de aanroep is, en dat elk doelpad binnen `-Root` of `-StagingRoot` valt (geen `..`, geen alternate data streams, geen apparaatnamen). Daarna zet het de rechten: SYSTEM en beheerders volledig, gebruikers alleen lezen en uitvoeren; op `C:\RISE-build` hebben gebruikers niets. Het schrijft `C:\RISE\build-info.json` met `imageVersion`, `windowsBuild`, `commit` en `builtUtc`. De parameter `-Root` verlegt de doelmap voor tests.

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

## Stappen na de pakketten

`post-pack-steps.json` is gegevens, geen code. De build maakt er per stap een PowerShell-stap van met `runElevated` en `runAsSystem`. De URL en de SHA-256 berekent de build zelf. De vier stappen zijn `shell`, `policy`, `firstboot` en `lockdown` (zie `image/build/vm/README.md`). Image Builder roept een stap met `scriptUri` zonder argumenten aan; de stappen draaien dan als plan. Zie *Let op: Image Builder roept de stappen zonder -Apply aan* in dat bestand.

```json
{
  "schemaVersion": 1,
  "steps": [
    { "name": "shell", "path": "image/build/vm/Build-Shell.ps1" },
    { "name": "policy", "path": "image/build/vm/Build-Policy.ps1" },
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

- de naam van de staging-resource group, haar tags en `managedBy`, of ze bestond tijdens de run en welke soorten resources erin stonden;
- welke rolacties Azure weigerde (uit de foutmeldingen);
- welke acties de run echt gebruikte. Dat zijn de acties uit het activiteitenlogboek van de resource groups van de run: de twee gallery-groepen, de groep van het netwerk, de groep van de identiteit `id-rise-aib`, de groep van de run en de staging-groep. Elke actie staat één keer in de lijst, met `gelukt` of `MISLUKT`. Bij een mislukking staat een korte reden, zoals `ScopeLocked`;
- de sloten op de twee gallery-groepen en op de netwerkgroep, met naam en niveau (`az lock list`, alleen lezen). Zijn er geen sloten, dan is dat geen fout. De pipeline maakt, wijzigt of verwijdert nooit een slot, en Contributor kan het ook niet. Of de lijst van een resource group ook sloten op resources erin toont, is niet vastgesteld.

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

`image/bicep/test-vm.bicep` maakt in de resource group van de run, met de tags van de run: een tijdelijk testnetwerk (VNet, een subnet, een NAT gateway met een Standard publiek IP), een netwerkkaart en de VM. De VM is Gen2 met Trusted Launch (Secure Boot en vTPM), heeft `licenseType` `Windows_Client`, een systeemtoegewezen identiteit waaraan niets is toegewezen, en geen openbaar IP-adres en geen NSG-regel die verkeer van buiten toelaat: er is geen RDP-route. De NAT gateway is er voor het uitgaande verkeer: Run Command en de Entra-join hebben dat nodig, en nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding. De schijf en de netwerkkaart gaan met de VM mee weg (`deleteOption`). De VM komt uit de exacte versie in de gallery, nooit `latest`. Er is geen AVD-registratie: er is geen host pool in deze test.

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
| de resource groups `rg-rise-gallery-primary` en `rg-rise-gallery-standby` (namen uit de configuratie), met de tags `rise-owner=rise` en `workload=rise` en een `CanNotDelete`-slot | de galleries komen erin; de Bicep-bestanden maken geen slot |
| de resource group `rg-rise-aibnet` (naam uit de configuratie), met tags en slot | het bouwnetwerk komt erin |
| de identiteit `id-rise-aib` in `rg-rise-aib-we` | de sjabloon-identiteit van Image Builder; de namen staan als constanten in `ImageBuild.Lib.ps1` |
| de ingebouwde rol Contributor voor `id-rise-aib` op `rg-rise-gallery-primary` en op `rg-rise-gallery-standby` | Image Builder schrijft de imageversies in de galleries |
| de ingebouwde rol Network Contributor voor `id-rise-aib` op `rg-rise-aibnet` | Image Builder plaatst de build-VM en de Container Instance in de subnetten. Learn noemt daarvoor `Microsoft.Network/virtualNetworks/read`, `Microsoft.Network/virtualNetworks/subnets/read` en `Microsoft.Network/virtualNetworks/subnets/join/action`. |
| de ingebouwde rol Contributor voor `id-rise-proof` op het subscription | de pipeline rolt uit, start de run en ruimt op |
| de resource providers `Microsoft.VirtualMachineImages`, `Microsoft.Compute`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.Network`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity`, op `Registered` | de run heeft ze nodig (Learn). De installatie registreert ze. De workflow leest alleen en stopt als er een ontbreekt. |
| de drie secrets in de environment `azure-proof` | de aanmelding |

De workflow maakt zelf de resource group van de run (`rg-riseproof-image-<run-id>`) en verwijdert die aan het eind.

### Geen eigen rollen

In het subscription kunnen geen eigen rollen worden gemaakt (`RoleDefinitionLimitExceeded` in de Microsoft-tenant). De rollen `RISE Image Builder` en `RISE Image Builder Network` bestaan daarom niet. Deze keten maakt geen roldefinitie, geen roltoewijzing en verwacht ook geen eigen rol. Alleen de ingebouwde rollen hierboven tellen.

Contributor is breder dan wat Image Builder nodig heeft. Daarom meet de run welke acties echt nodig waren (zie "Gemeten voor proef P-12"), zodat de eigenaar later kan besluiten of een smallere toewijzing kan.

Of Contributor op het subscription genoeg is om `id-rise-aib` aan het sjabloon te koppelen (de actie `Microsoft.ManagedIdentity/userAssignedIdentities/assign/action`), is afgeleid uit de definitie van Contributor en niet gemeten. Weigert Azure die actie, dan staat ze in de samenvatting.

### Sloten

Contributor kan geen sloten schrijven of verwijderen. De `CanNotDelete`-sloten op de gallery-groepen blijven daarom voor de pipeline onaantastbaar, en de keten probeert ze niet te verwijderen. Een slot staat een uitrol of een wijziging toe en weigert alleen een verwijdering. De uitrol van de galleries en het netwerk is dus niet geblokkeerd. Een slot op `rg-rise-aibnet` kan wel het opruimen van de Container Instance blokkeren. Zie "Opruimen".

## Bouwnetwerk

Nieuwe netwerken hebben sinds 31 maart 2026 geen standaard uitgaande verbinding meer (nota i5). Het bouwnetwerk heeft daarom een NAT gateway met een Standard publiek IP op beide subnetten, en `defaultOutboundAccess: false`. Het ene subnet is voor de build-VM. Het andere is voor de Container Instance van Image Builder en is gedelegeerd aan `Microsoft.ContainerInstance/containerGroups`.

Learn eist dat het Container Instance-subnet uitgaand 443 en 445 naar internet toelaat en 5986 naar het bouwsubnet, en dat het bouwsubnet 5986 van dat subnet toelaat. Er is geen NSG. Zonder NSG blokkeert niets die verbindingen. Dat is een afleiding en niet gemeten. Voeg een NSG pas toe als de eerste run laat zien dat het nodig is. De netwerkrechten van `id-rise-aib` gelden voor de hele resource group van het netwerk en dekken dus beide subnetten.

## Tests

```text
pwsh -NoProfile -File image\tests\Run-AllTests.ps1
```

| Bestand | Wat het toetst |
|---|---|
| `Test-BuildBicep.ps1` | `bicep build` van elk bestand (als `bicep` op het pad staat, anders een zichtbare `SKIP: bicep ontbreekt`), de parameters van alle vier de bestanden, de eisen aan `test-vm.bicep`, de kosten, geen ID's in de uitvoer |
| `Test-BuildAzSafe.ps1` | het vervangen van ID's door `<id>` en van geheimen door `<geheim>`, de lijst met toegestane `az`-opdrachten (een provider en sloten alleen lezen; bij uitrollen alleen `create`, `show` en `validate`; geen rollen), de modus alleen lezen en valideren van de controle en dat geen script `az` rechtstreeks aanroept |
| `Test-BuildWorkflow.ps1` | de tekst van de workflow: environment, rechten, concurrency, vaste SHA's, elke `az`-aanroep via `Invoke-AzSafe`, geen `az login`, geen artifacts, geen geheimen in het log, de modi `build`, `check` en `cleanup` en dat opruimen alleen bij `build` draait |
| `Test-BuildOrchestration.ps1` | de Azure-stappen en het opruimen met een nep-`az`: de controle van de providers, de volgorde, elke uitrol met zijn validatie, de samenvatting met de acties uit het logboek en de sloten, het haakpunt voor de tests na de build, het expliciet verwijderen van VM's en de meting van het opruimen van de Container Instance |
| `Test-BuildCheck.ps1` | de controle zonder iets te maken (`mode: check`) met een nep-`az`: alles slaagt en er gaan alleen leesopdrachten en validaties uit, een ontbrekende groep, een provider die niet op `Registered` staat, een fout in het sjabloon, een dienst die niet kan valideren, ontbrekende rechten (met de rolactie), een aanmelding die mislukt, sloten, een run of configuratie die niet klopt (dan geen enkele aanroep), en dat er nergens een ID in staat |
| `Test-BuildPostBuild.ps1` | de teststap na de build met een nep-`az` met toestand: beide modi, de herstart en de restart-limiet, een eerste start die niet klaar komt, een VM-agent die niet `Ready` wordt, een mislukte aanvalstest, het bewijs in stukken, meer galleries, de grens van 20 VM's, de validaties, geheimen en ID's in het log, en dat altijd wordt opgeruimd |
| `Test-BuildRunCommand.ps1` | de scripts in `image/build/runcommand` echt in Windows PowerShell 5.1: syntaxis, het bewijs in stukken en weer samenvoegen, en het hulpscript in Constrained Language Mode |
| `Test-BuildEntryPoints.ps1` | de scripts als eigen proces: de preflight in een tijdelijke git-repository, de controle (`-Mode check`) met een nep-`az` op het pad, het opruimen met een nep-`az`, en de regel voor `param`-blokken |
| `Test-BuildVmInventory.vm.ps1`, `Test-BuildVmScripts.vm.ps1` | de VM-scripts in Windows PowerShell 5.1: inventaris en vergelijking, plan-modus, hashcontrole, rechten |
| `Test-PackLint.ps1` | elke geweigerde situatie van de pakkettoets, en een goed pakket |
| `Test-Manifest.ps1` | het manifest: doelpaden, hash met LF, volgorde, schema |

De inventaris heeft ook een test met de echte providers van de machine. Die leest alleen. Hij duurt ongeveer een minuut.

Wat de tests niet bewijzen: dat de workflow, de Bicep-bestanden of het sjabloon in Azure werken. Daarvoor is een echte run nodig.

## Open punten

Niets hiervan is in Azure gemeten.

1. **De hele run.** Er is geen build uitgevoerd. De duur is onbekend. De aanname is 2 uur voor de kosten; de tijdslimiet volgt uit de configuratie (nu 240 minuten plus 30).
2. **De staging-groep (P-12).** Of de `IT_`-groep verdwijnt als het sjabloon wordt verwijderd, welke tags en welke `managedBy` ze heeft en welke acties de run gebruikte, volgt uit de eerste run. Zo ook of de service-principal van Image Builder zelf Contributor nodig heeft. Volgens de bron geldt dat alleen bij een bestaande staging-groep, en deze keten maakt er geen aan.
3. **Slot op het netwerk en de Container Instance.** Of een `CanNotDelete`-slot op `rg-rise-aibnet` het opruimen van de Container Instance blokkeert, staat niet in de documentatie. De opruimstap meet het. De keten kan een slot niet verwijderen. Blijkt het een probleem, dan beslist de eigenaar: geen slot op die groep, of de netwerkmodus `managed` (dan maakt Image Builder zelf een netwerk in de staging-groep).
4. **Versies na het verwijderen van het sjabloon.** Dat de gallery-versies blijven staan als het sjabloon wordt verwijderd, staat niet in de documentatie. De eerste run toont het. De opruimstap controleert het nog niet.
5. **Einddatum.** `endOfLifeDate` is geen eigenschap van de SharedImage-uitvoer in API 2025-10-01. De workflow zet ze na de build met `az sig image-version update --set publishingProfile.endOfLifeDate=...`. Het blokkeren van verwijderen vóór de einddatum is niet ingesteld. Het verwijderen van een versie voor de einddatum is dus niet tegengehouden.
6. **Versienummer.** Het formaat is `jjjj.m.n` zonder voorloopnul. Of `2026.01.1` ook mag, is niet vastgesteld.
7. **NVMe.** Learn noemt de eigenschap `DiskControllerTypes` (NVMe-FAQ) en `DiskControllerType` (pagina over Compute Galleries). De naam is niet vastgesteld; `gallery.bicep` heeft haar als parameter. Standaard is er alleen SCSI. Er is geen versie gemeten die met NVMe start.
8. **Trusted Launch.** Of de gekozen Windows 11-SKU `TrustedLaunchSupported` heeft, is niet gecontroleerd. Bron en bestemming moeten beide `TrustedLaunchSupported` zijn.
9. **Windows-versie en buildnummer.** Het sjabloon gebruikt `latest` uit de configuratie. De filters van Windows Update sluiten previews en feature updates uit, zodat de build binnen de gekozen Windows-release blijft. Of die filters genoeg zijn, is niet gemeten. De exacte bronversie komt uit `exactVersion` van het sjabloon en staat in de samenvatting en als tag. De betekenis en de vorm van die tekst zijn niet vastgesteld. Het buildnummer na Windows Update schrijft `Install-Payload.ps1` in `C:\RISE\build-info.json`. De workflow kan het niet lezen, want er is geen pad van de VM naar de workflow.
10. **Licentie en prijs van de build-VM.** Of de build-VM de Windows-meter of `Windows_Client` krijgt, is niet gedocumenteerd. De schatting gebruikt de Windows-meter en is dus een bovengrens.
11. **Kosten van het netwerk.** De NAT gateway en het publieke IP van het bouwnetwerk blijven bestaan en kosten per uur. Die kosten zijn niet gemeten en zitten niet in de schatting. Het testnetwerk van een test-VM zit er wel in, voor de duur van de test-VM.
12. **Inventaris.** De lijst met werk van Windows zelf dat de inventaris negeert (Windows Update-taken, Defender), is een eerste inschatting. Er is geen echte build-VM gemeten. Valse meldingen zijn mogelijk. Ook is niet gemeten of `sfc /verifyonly` op een vers gebouwde VM met 0 eindigt.
13. **Grootte van het manifest in het sjabloon.** Learn noemt geen grens voor een PowerShell-stap in het sjabloon. Het manifest is nu 34 bestanden groot: ongeveer 7 kB als JSON en 9,6 kB als base64, in 10 stukken in het sjabloon. Het groeit met de payload en het beleid. Een grens is niet gemeten.
14. **Defender tijdens de build.** Niet gedocumenteerd of Defender de build verstoort.
15. **Beleid en lockdown.** De uitvoer van de generatoren in `image/policy` (zoals `.cip` en `Registry.pol`) kan niet in git staan. Het manifest bevat daarom de bronnen (`*.json`, `*.xml`) en de modules (`*.psm1`) onder `C:\RISE-build\policy\`. De stap `policy` (`image/build/vm/Build-Policy.ps1`) maakt de uitvoer op de VM en schrijft hem naar `C:\RISE\policy\`. Dat de stappen met `-Apply` moeten draaien en wat het contract verder niet dekt, staat in `image/build/vm/README.md`.
16. **`smoketest.ps1`.** Het manifest zet `smoketest.ps1` van een pakket niet in het image: `image/README.md` noemt onder `C:\RISE\packs\<pack>\` alleen `pack.json`. De teststap na de build draait daarom alleen de probe en de aanvalstest; een rooktest van een pakket is er niet bij.
17. **Replica's en ZRS.** De testconfiguratie gebruikt 1 replica per gallery en geen ZRS. Voor een productieconfiguratie is dat niet besloten.
18. **Opdrachten van `az`.** De opdrachten en opties zijn gelezen in de referentie van Azure CLI en niet uitgevoerd, ook niet met `--help`. Dat geldt ook voor `az provider show`, `az resource list` en `az monitor activity-log list` (het tijdformaat van `--start-time`, `--select` en `--query` samen), en voor `az deployment group validate`, `az lock list`, `az vm run-command invoke`, `az vm get-instance-view`, `az vm restart`, `az vm delete` en `az vm list`. Het activiteitenlogboek kan sneller of trager zijn dan de wachttijd van 90 seconden.
19. **Validatie.** Of `az deployment group validate` voor `Microsoft.VirtualMachineImages/imageTemplates` iets controleert, en welke melding Azure geeft als validatie niet kan, is niet vastgesteld. Zie "Valideren voor het uitrollen". Een fout die de pipeline niet als "validatie kon niet draaien" herkent, stopt de run, ook als de oorzaak bij de dienst ligt.
20. **De volgorde van valideren en versie.** De validatie van de test-VM draait pas nadat de imageversie bestaat, want de VM verwijst ernaar. Een fout in `test-vm.bicep` valt dus pas na de build op. De Bicep-compilatie in de offline job vangt de fouten die de compiler kent.
21. **De tijdslimiet van de job.** Een job op een door GitHub gehoste runner draait hoogstens 6 uur; de `timeout-minutes: 420` van de job verlengt dat niet. Duren de build en de tests samen langer (de limiet van de build is 270 minuten, daarbovenop komen de test-VM's), dan stopt GitHub de job. Of de opruimstap dan nog draait, is niet vastgesteld. De herstelrun (`mode: cleanup`) en de tag `delete-after` zijn het vangnet voor wat blijft staan.
22. **De controle (`mode: check`).** Ze is niet in Azure gedraaid. Dat `az deployment group validate` niets achterlaat (geen uitrol in de lijst, geen resource en, voor het sjabloon, geen `IT_`-groep), volgt uit Learn en uit de beschrijving van de opdracht en is niet gemeten. Na de eerste run is dat te zien in het activiteitenlogboek van de groepen.
23. **Validate en gedelegeerde rollen.** Of de preflight van validate de gedelegeerde roltoewijzingen van `id-rise-proof` herkent, is niet vastgesteld (zie "Controle zonder iets te maken"). Herkent ze die niet, dan zegt de controle ten onrechte `mislukt`. Weigert Azure alleen bij het echte uitrollen, dan zegt ze ten onrechte `gelukt`. Het antwoord is een toets vooraf, geen bewijs.
24. **Validate en een mogelijke fout in de CLI.** Een notitie in de repository `microsoft/azure-skills` (`skills/azure-app-onboard/deploy/references/preflight-checks.md`) zegt dat `az deployment group validate` een bekende fout geeft in de CLI (`HTTP stream consumed`). Dat is een tekst van een derde en geen documentatie van de CLI, en het is niet nagegaan. Komt die melding in een run voor, dan geldt ze niet als "de validatie kon niet draaien": de controle meldt `mislukt` en een build stopt. De eerste run in de modus `check` toont het. Daarna volgt een besluit.
25. **Het sjabloon in de groep van de identiteit.** Of de validatie van een `imageTemplates` in `rg-rise-aib-we` slaagt terwijl de gallery en de image-definitie waar het sjabloon naar verwijst nog niet bestaan (de controle maakt ze niet), is niet vastgesteld. Zegt Azure dat die ontbreken, dan staat dat in de melding. Dat is dan geen fout in het sjabloon. Staat er geen groep voor de identiteit, dan is dit onderdeel `niet beantwoord`.
26. **De melding bij een weigering.** Dat de melding van Azure bij ontbrekende rechten de woorden `AuthorizationFailed`, `does not have authorization` of `not authorized` bevat, is een aanname. Staat er iets anders, dan is de controle wel `mislukt`, maar noemt het schrijfantwoord de rolactie niet en is het `niet beantwoord`.

## Verzoeken aan andere eigenaren

- **De eenmalige installatie (`deploy/`):** de ingebouwde rollen en scopes uit "Wat de eenmalige installatie moet leveren" (Contributor voor `id-rise-aib` op beide gallery-groepen, Network Contributor voor `id-rise-aib` op `rg-rise-aibnet`, Contributor voor `id-rise-proof` op het subscription), de zeven resource providers op `Registered`, en de resource groups van de galleries en het netwerk met tags en sloten. Vraag niet om een eigen rol: die kan niet worden gemaakt.
- **De lockdown-stap (beleid en lockdown):** verwijder `C:\RISE-build` als laatste. De laatste `Install-Payload.ps1` verwijdert daar alleen `vm` en `packs`. `shell` en `policy` blijven staan voor de stappen na de pakketten. Dat doet `image/build/vm/Lockdown.ps1`.
- **De applicatiecontrole (`image/policy/appcontrol`):** `Test-Pack` leest `block-list.json` zonder vast formaat: elke tekst die op een programmanaam lijkt telt als verboden. Meld het formaat en de lijst met toegestane COM-objecten als de toets die moet gebruiken.
- **De eerste start en de probe (`image/payload`):** `C:\RISE\build-info.json` bestaat na de build (`imageVersion`, `windowsBuild`, `commit`, `builtUtc`). De probe kan het lezen. De teststap vergelijkt `imageVersion` uit de probe met de gebouwde versie. Meld het als de naam of de vorm van het bestand, van de probe of van `acceptance-result.schema.json` verandert.
- **De applicatiecontrole (`image/policy/appcontrol`):** de teststap roept `image/tools/Get-AppControlAuditSigners.ps1` aan met `-Path <XML-bestand>` en `-Compress` en leest de JSON op de uitvoer (`candidates`, `unsigned`, `events`, `notes`). Verandert de parameter of de vorm van de uitvoer, meld het dan. De modus komt uit `appControl.mode` in de configuratie.
- **De eenmalige installatie (teststap):** de teststap gebruikt alleen wat Contributor op het subscription geeft (VM's en netwerken maken, `runCommand/action`, `deployments/validate/action`). De VM krijgt een systeemtoegewezen identiteit zonder rol. Er is quotum nodig voor `Standard_D4s_v5` in de doelregio's van de galleries die in `postBuild.galleries` staan; de pipeline vraagt nooit een quotaverhoging aan.
