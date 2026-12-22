# De bouwketen van het image

Deze map bevat wat de pipeline nodig heeft om een nieuwe imageversie te bouwen. Image Builder maakt het image uit een Marketplace-image van Windows 11 en de bestanden van deze repository. Het resultaat komt in twee Azure Compute Galleries: een primaire en een standby.

Status: de keten is niet in Azure uitgevoerd. De tests draaien zonder Azure, met een nep-`az`. Wat daarmee niet is aangetoond, staat onder "Open punten".

## Onderdelen

| Pad | Wat |
|---|---|
| `.github/workflows/image-build.yml` | de workflow: tests, controles, bouwen of opruimen |
| `image/bicep/gallery.bicep` | een Compute Gallery met één image-definitie |
| `image/bicep/build-network.bicep` | het bouwnetwerk met NAT gateway |
| `image/bicep/image-template.bicep` | het Image Builder-sjabloon |
| `image/build/Invoke-ImageBuild.ps1` | de volgorde van de Azure-stappen |
| `image/build/Invoke-ImageCleanup.ps1` | opruimen van een run en herstelrun |
| `image/build/Invoke-AzSafe.ps1` | de enige plek waar `az` wordt aangeroepen |
| `image/build/ImageBuild.Lib.ps1`, `ImageBuild.Azure.ps1` | functies voor de configuratie, de parameters en de `az`-aanroepen |
| `image/build/ImageManifest.Lib.ps1`, `New-ImageManifest.ps1` | het manifest met de bestanden voor de VM |
| `image/build/Invoke-PostBuildTests.ps1` | haakpunt voor de teststap na de build |
| `image/build/post-pack-steps.json` | de stappen na de pakketten (beleid, schil, lockdown) |
| `image/build/vm/Install-Payload.ps1`, `Install-Packs.ps1`, `Inventory.ps1` | scripts die op de build-VM draaien |
| `image/tools/Test-Pack.ps1`, `RisePack.Lib.ps1` | de toets van een applicatiepakket |
| `image/config/rise-test.json` | de configuratie voor het testsubscription |
| `image/schemas/manifest.schema.json` | het schema van het manifest |

Een script met een `param`-blok wist bij dot-sourcing de variabelen van de aanroeper met dezelfde naam. Daarom hebben de bibliotheken (`*.Lib.ps1`, `Inventory.ps1`) geen `param`-blok en laden de scripts alleen bibliotheken. Een test controleert dat.

## Invoer

De workflow start alleen met `workflow_dispatch`. De environment `azure-proof` laat alleen de branch `main` toe. De workflow draait dus pas na een merge.

| Invoer | Waarde |
|---|---|
| `config` | pad in de repository, standaard `image/config/rise-test.json` |
| `mode` | `build` bouwt een versie, `cleanup` ruimt achtergebleven objecten op |
| `cleanup_older_than_hours` | alleen bij `cleanup`; standaard 3; 0 betekent alles van het project |

De configuratie volgt `image/schemas/image-config.schema.json` en bevat alleen namen, geen ID's: de Windows-bron (publisher, offer, sku, versie), de grootte van de build-VM, per gallery de naam, de resource group en de doelregio's met replica's, het netwerk, de lijst met pakketten en `versioning.endOfLifeDays`. De regio's staan in de configuratie en niet in de code.

De Azure-job gebruikt de drie secrets van de environment: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` en `AZURE_SUBSCRIPTION_ID`. Er is geen client secret en geen certificaat. De aanmelding gebruikt OpenID Connect via `azure/login`. Verder zijn er twee instellingen in de omgeving van de scripts:

| Variabele | Betekenis |
|---|---|
| `RISE_POSTBUILD_TESTS` | `true` laat de build het haakpunt voor de teststap aanroepen; de workflow zet het op `false` |
| `RISE_DISK_CONTROLLERS` | lijst met schijfcontrollers voor de image-definitie, bijvoorbeeld `SCSI,NVMe`; standaard `SCSI`; de workflow zet haar niet |

## Een run

### Controles zonder Azure (job `offline`)

Deze job heeft geen environment en geen toegang tot Azure.

1. `image/tests/Run-AllTests.ps1`.
2. `Invoke-ImageBuild.ps1 -PreflightOnly`: leest en controleert de configuratie (schema en inhoud), toetst elk pakket met `Test-Pack`, leest de stappen na de pakketten, maakt het manifest en controleert het, compileert de drie Bicep-bestanden met `bicep build` en maakt de parameters (een proefrun, zonder ze uit te rollen).

### Azure (job `azure`, `mode: build`)

De job start na goedkeuring van de eigenaar. Er draait nooit meer dan één Azure-run tegelijk (`concurrency: rise-azure`, zonder annuleren).

1. Controles op de run: de ref is `refs/heads/main`, de commit-SHA is 40 tekens, `HEAD` is die commit en de werkmap is schoon.
2. Controle van de resource providers `Microsoft.VirtualMachineImages`, `Microsoft.Compute`, `Microsoft.KeyVault`, `Microsoft.Storage`, `Microsoft.Network`, `Microsoft.ContainerInstance` en `Microsoft.ManagedIdentity` (Learn). De workflow leest alleen (`az provider show`). Staat er een niet op `Registered` of is de staat niet te lezen, dan stopt de run met een melding die alle providers noemt, nog voor er iets is gemaakt. Registreren doet de eenmalige installatie, nooit de workflow.
3. Controle dat de resource groups van de galleries en van het bouwnetwerk bestaan. De workflow maakt ze niet. Ontbreekt er een, dan stopt de run met een melding in het Nederlands.
4. Uitrol van het bouwnetwerk (modus `own`) en van de galleries, elk in de eigen resource group. Dit is idempotent (incrementeel). De sloten op die groepen blijven staan: de pipeline kan ze niet schrijven of verwijderen.
5. Het volgende versienummer: `jjjj.m.n`, zonder voorloopnul. `n` telt door per maand, over beide galleries.
6. Een resource group voor deze run: `rg-riseproof-image-<run-id>` (met `-<poging>` vanaf de tweede poging), met de tags `rise-owner=rise`, `workload=rise`, `rise-run`, `rise-created-utc` en `delete-after` (8 uur later). De naam begint met `rg-rise`, zodat het verwijderscript de `IT_`-groep van Image Builder herkent.
7. Uitrol van het sjabloon in die groep, daarna `az image builder run --no-wait`.
8. Wachten in een begrensde lus. De limiet is `buildTimeoutMinutes` uit de configuratie plus 30 minuten. Bij de limiet annuleert de workflow de build en faalt de run.
9. Lezen van de uitkomst: per gallery de versie. Daarna zet de workflow per versie de einddatum en de tag `rise-source-version` (de exacte Windows-bronversie). Mislukt dat, dan is het een waarschuwing en geen fout.
10. De feiten voor proef P-12 en de samenvatting (zie hieronder). Dat gebeurt ook als de run mislukt.
11. Het haakpunt voor de teststap, alleen als `RISE_POSTBUILD_TESTS` `true` is.

### Opruimen (laatste stap, `if: always()`)

`Invoke-ImageCleanup.ps1 -Mode Run` leest eerst wat er in de staging-groep staat, verwijdert dan het sjabloon, wacht tot de `IT_`-groep weg is, controleert dat dat zo is en verwijdert daarna de resource group van de run. Blijft er iets staan, dan faalt de stap en staat het in de samenvatting.

De samenvatting zegt of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep is geslaagd, welke soorten resources er voor en na in de staging-groep stonden en welke actie uit het activiteitenlogboek is mislukt. De Container Instance zit in een subnet van het bouwnetwerk. Een slot op de resource group van dat netwerk kan het opruimen ervan blokkeren. Dat staat niet in de documentatie, dus deze run meet het. Contributor kan een slot niet verwijderen: staat de Container Instance er na het opruimen nog, dan hoort het slot bij de installatie en niet bij de pipeline.

### Herstelrun (`mode: cleanup`)

`Invoke-ImageCleanup.ps1 -Mode Leftovers` ruimt alleen op wat van dit project is: resource groups met het voorvoegsel `rg-riseproof-image-` en de tag `rise-owner=rise`, en staging-groepen die met `IT_rg-riseproof-image-` beginnen. Een groep zonder leesbare tag `rise-created-utc` slaat het over, tenzij het aantal uren 0 is.

## Geen ID's in het log

Elke `az`-aanroep loopt via `Invoke-AzSafe.ps1`. Het script:

- geeft altijd `--subscription` en `--only-show-errors` mee en weigert `az login`, `az account` en een eigen `--subscription`;
- staat alleen de opdrachten toe die de keten nodig heeft: lezen, uitrollen, het sjabloon uitvoeren en verwijderen, en de groepen van de run beheren. Rollen, sloten en `az provider register` horen er niet bij;
- vangt stdout en stderr op en vervangt elke GUID (ook zonder streepjes) door `<id>` voordat iets wordt getoond;
- toont nooit de ruwe uitvoer van `az`.

De workflow uploadt geen artifacts: de repository is openbaar en iedereen kan ze lezen. Parameters worden als bestand aan `az` gegeven, niet als JSON op de opdrachtregel: PowerShell haalt de aanhalingstekens voor een `.cmd` weg.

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

De job schrijft in `$GITHUB_STEP_SUMMARY`: het resultaat, de versies per gallery, de duur van de run, de exacte Windows-bronversie, de feiten van proef P-12, waarschuwingen en de telling voor het gedeelde budget. Er staan geen ID's in. De telling bevat het aantal VM's en een schatting van de kosten, en een regel die een ander kan optellen:

```text
RISE-BUDGET vms=1 eur=0.83
```

De schatting gebruikt de prijzen uit ontwerp 7 (21 december 2026, West Europe, met de Windows-meter): build-VM `Standard_D4ds_v5` 0,4157 EUR per uur en test-VM `Standard_D4s_v5` 0,3774 EUR per uur. Is de duur van de run bekend, dan telt die. Anders geldt de aanname van 2 uur voor de build-VM (0,83 EUR). De NAT gateway, de Container Instance en de opslag zitten er niet in. Het plafond is 20 VM's per proef en 100 USD voor alle proeven samen.

### Gemeten voor proef P-12

De samenvatting van de build noemt, zonder ID's:

- de naam van de staging-resource group, haar tags en `managedBy`, of ze bestond tijdens de run en welke soorten resources erin stonden;
- welke rolacties Azure weigerde (uit de foutmeldingen);
- welke acties de run echt gebruikte. Dat zijn de acties uit het activiteitenlogboek van de resource groups van de run: de twee gallery-groepen, de groep van het netwerk, de groep van de identiteit `id-rise-aib`, de groep van de run en de staging-groep. Elke actie staat één keer in de lijst, met `gelukt` of `MISLUKT`. Bij een mislukking staat een korte reden, zoals `ScopeLocked`.

De samenvatting van de opruimstap noemt of het opruimen van het sjabloon, de Container Instance en de `IT_`-groep slaagde, en de acties van het opruimen.

Het activiteitenlogboek toont alleen schrijf- en uitvoeracties. Leesacties staan er niet in. Het loopt enkele minuten achter, dus de lijst kan onvolledig zijn (de opruimstap wacht daarom 90 seconden voor ze leest). De lijst toont wat de run gebruikte, niet het kleinste stel rechten dat genoeg is. Is het logboek niet te lezen, dan is dat een waarschuwing en geen fout.

## Haakpunt voor de teststap

`Invoke-PostBuildTests.ps1` is een functie waarin later de test-VM, het controlescript, de rooktest en de aanvalstest komen. De build roept haar alleen aan als `RISE_POSTBUILD_TESTS` `true` is. Nu is ze een stub die met een duidelijke melding stopt; daarom staat de variabele op `false`. Het contract:

- invoer: een object met `Config`, `ImageVersion`, `Versions` (gallery, resource group en versie) en `WorkDirectory`;
- uitvoer: een object met `Passed`, `TestVms` (lijst met `Size` en `Minutes`) en `Lines` (korte regels voor de samenvatting).

Is `Passed` niet `true`, dan faalt de run. De test-VM's tellen mee in het budget.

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
| `Test-BuildBicep.ps1` | `bicep build` van elk bestand (als `bicep` op het pad staat, anders een zichtbare `SKIP: bicep ontbreekt`), de parameters, geen ID's in de uitvoer |
| `Test-BuildAzSafe.ps1` | het vervangen van ID's door `<id>`, de lijst met toegestane `az`-opdrachten (een provider alleen lezen, nooit registreren; geen rollen en geen sloten) en dat geen script `az` rechtstreeks aanroept |
| `Test-BuildWorkflow.ps1` | de tekst van de workflow: environment, rechten, concurrency, vaste SHA's, elke `az`-aanroep via `Invoke-AzSafe`, geen `az login`, geen artifacts, geen geheimen in het log |
| `Test-BuildOrchestration.ps1` | de Azure-stappen en het opruimen met een nep-`az`: de controle van de providers, de volgorde, de samenvatting met de acties uit het logboek, en de meting van het opruimen van de Container Instance |
| `Test-BuildEntryPoints.ps1` | de scripts als eigen proces: de preflight in een tijdelijke git-repository, het opruimen met een nep-`az`, en de regel voor `param`-blokken |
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
11. **Kosten van het netwerk.** De NAT gateway en het publieke IP blijven bestaan en kosten per uur. Die kosten zijn niet gemeten en zitten niet in de schatting.
12. **Inventaris.** De lijst met werk van Windows zelf dat de inventaris negeert (Windows Update-taken, Defender), is een eerste inschatting. Er is geen echte build-VM gemeten. Valse meldingen zijn mogelijk. Ook is niet gemeten of `sfc /verifyonly` op een vers gebouwde VM met 0 eindigt.
13. **Grootte van het manifest in het sjabloon.** Learn noemt geen grens voor een PowerShell-stap in het sjabloon. Het manifest is nu klein (7 bestanden, ongeveer 2 kB als base64) en groeit met de payload en het beleid. Een grens is niet gemeten.
14. **Defender tijdens de build.** Niet gedocumenteerd of Defender de build verstoort.
15. **Beleid en lockdown.** De uitvoer van de generatoren in `image/policy` (zoals `.cip` en `Registry.pol`) kan niet in git staan. Het manifest bevat daarom de bronnen (`*.json`, `*.xml`) en de modules (`*.psm1`) onder `C:\RISE-build\policy\`. De stap `policy` (`image/build/vm/Build-Policy.ps1`) maakt de uitvoer op de VM en schrijft hem naar `C:\RISE\policy\`. Dat de stappen met `-Apply` moeten draaien en wat het contract verder niet dekt, staat in `image/build/vm/README.md`.
16. **`smoketest.ps1`.** Het manifest zet `smoketest.ps1` van een pakket niet in het image: `image/README.md` noemt onder `C:\RISE\packs\<pack>\` alleen `pack.json`. De teststap na de build moet de rooktest zelf leveren.
17. **Replica's en ZRS.** De testconfiguratie gebruikt 1 replica per gallery en geen ZRS. Voor een productieconfiguratie is dat niet besloten.
18. **Opdrachten van `az`.** De opdrachten en opties zijn gelezen in de referentie van Azure CLI en niet uitgevoerd, ook niet met `--help`. Dat geldt ook voor `az provider show`, `az resource list` en `az monitor activity-log list` (het tijdformaat van `--start-time`, `--select` en `--query` samen). Het activiteitenlogboek kan sneller of trager zijn dan de wachttijd van 90 seconden.

## Verzoeken aan andere eigenaren

- **De eenmalige installatie (`deploy/`):** de ingebouwde rollen en scopes uit "Wat de eenmalige installatie moet leveren" (Contributor voor `id-rise-aib` op beide gallery-groepen, Network Contributor voor `id-rise-aib` op `rg-rise-aibnet`, Contributor voor `id-rise-proof` op het subscription), de zeven resource providers op `Registered`, en de resource groups van de galleries en het netwerk met tags en sloten. Vraag niet om een eigen rol: die kan niet worden gemaakt.
- **De lockdown-stap (beleid en lockdown):** verwijder `C:\RISE-build` als laatste. De laatste `Install-Payload.ps1` verwijdert daar alleen `vm` en `packs`. `shell` en `policy` blijven staan voor de stappen na de pakketten. Dat doet `image/build/vm/Lockdown.ps1`.
- **De applicatiecontrole (`image/policy/appcontrol`):** `Test-Pack` leest `block-list.json` zonder vast formaat: elke tekst die op een programmanaam lijkt telt als verboden. Meld het formaat en de lijst met toegestane COM-objecten als de toets die moet gebruiken.
- **De eerste start en de probe (`image/payload`):** `C:\RISE\build-info.json` bestaat na de build (`imageVersion`, `windowsBuild`, `commit`, `builtUtc`). De probe kan het lezen.
