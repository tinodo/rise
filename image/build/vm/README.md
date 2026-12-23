# De stappen na de pakketten: shell, policy, firstboot, lockdown

Deze map heeft de scripts die op de build-VM draaien. `Install-Payload.ps1`, `Install-Packs.ps1` en `Inventory.ps1` horen bij de bouwketen (zie `image/build/README.md`). De vier scripts hieronder zijn de stappen die volgen op de pakketten, in deze volgorde (`image/build/post-pack-steps.json`):

| Stap | Script | Wat |
|---|---|---|
| `shell` | `Build-Shell.ps1` | compileert de RISE-shell naar `C:\Program Files\RISE\Shell\RiseShell.exe` |
| `policy` | `Build-Policy.ps1` | bouwt `C:\RISE\policy\` zoals de eerste start het verwacht |
| `firstboot` | `Install-FirstBoot.ps1` | registreert de taak `RISE First Boot` |
| `lockdown` | `Lockdown.ps1` | haalt apps weg, deinstalleert OneDrive, zet WebClient en enkele onderdelen uit, neemt iedereen behalve beheerders het recht af om af te sluiten, ruimt op, verwijdert `C:\RISE-build` en schrijft `C:\RISE\state\lockdown.json` (zie `image/policy/lockdown.md`) |

Alles is Windows PowerShell 5.1 en alleen ASCII. Zonder `-Apply` is elk script een plan: het leest en controleert, schrijft op wat het zou doen en wijzigt niets. Een fout geeft afsluitcode 1 en een korte regel `FOUT: <code>: <uitleg>`.

## Hoe Image Builder de stappen aanroept

Het sjabloon (`image/bicep/image-template.bicep`) maakt van elke stap twee Image Builder-stappen, zodat het script met `-Apply` draait: een stap `File` die het script met `sha256Checksum` op een vast pad zet (`C:\Windows\Temp\rise-step-<naam>.ps1`), en een stap `PowerShell` met `inline` die het met `-Apply` aanroept en de afsluitcode doorgeeft. Image Builder kent voor een stap met `scriptUri` geen argumenten, daarom werkt dit zo. Argumenten van een stap staan in `image/build/post-pack-steps.json` (`arguments`, bijvoorbeeld `AppControlMode` voor `policy`, uit de configuratie). De stap `install-payload-final` haalt vlak ervoor alles opnieuw op behalve `vm` en `packs`, zodat een pakket dat als beheerder draaide de bronnen niet kan hebben veranderd. Een test leidt uit het gebouwde sjabloon af dat elke stap `-Apply` heeft. Dit is nog niet in Azure gedraaid.

De lockdown dekt zich daarnaast in: zonder `-Apply` en zonder `-Plan` voert `Lockdown.ps1` uit zodra `C:\RISE-build\policy\lockdown.json` bestaat en er geen `-DataPath` is. Voor `shell`, `policy` en `firstboot` geldt dat niet.

## Build-Shell.ps1

`Build-Shell.ps1 [-Apply] [-BuildRoot C:\RISE-build] [-OutputDirectory <map>] [-PassThru]` roept `C:\RISE-build\shell\build-shell.ps1` aan (met `-Apply` en `-OutputDirectory` als die zijn opgegeven). Met `-Apply` schrijft het een regel `RiseShell.exe: <pad> sha256 <hash>` en controleert het dat het bestand bestaat en de hash een SHA-256 is. De stap schrijft alleen tekst naar de uitvoer: een object op de pijplijn kost de uitvoer van een Run Command (zie `ConvertTo-VmRunScript` in `image/build/VmBuild.Lib.ps1`). Met `-PassThru`, voor de tests, komt er ook een object met `Path` en `Sha256` terug. `Build-Policy.ps1` berekent de hash zelf opnieuw uit het bestand.

## Build-Policy.ps1

```text
Build-Policy.ps1 [-Apply] [-Root C:\RISE] [-BuildRoot C:\RISE-build] [-AppControlMode audit|enforced]
                 [-ShellDirectory <map>] [-LibPath <map>] [-ConfigPath <bestand>] [-AllowSkeleton]
                 [-Compiler <scriptblock>] [-Scanner <scriptblock>] [-FolderScanner <scriptblock>]
```

`-AllowSkeleton`, `-Compiler`, `-Scanner` en `-FolderScanner` zijn voor tests (zie hieronder).

### Invoer

| Bron | Waarvoor |
|---|---|
| `C:\RISE-build\config.json` | de gekozen configuratie: pakketten, websites (`edge.allowedSites`) en de modus (`appControl.mode`). Het manifest zet hem neer (klasse `build`). |
| `C:\RISE-build\policy\**` | de bronnen en generatoren van `image/policy` (class `build`) |
| `C:\RISE\bin\**`, `C:\RISE\probe.ps1`, `C:\RISE\bin\lib\*.psm1` | de RISE-scripts en -modules (class `runtime`, al neergezet). De modules `RiseVm.psm1` en `RisePolicy.psm1` komen uit `-LibPath` (standaard `C:\RISE\bin\lib`). |
| `C:\RISE\packs\<pakket>\pack.json` | de beschrijving van elk pakket van de configuratie |
| `C:\Program Files\RISE\Shell\RiseShell.exe` | de gecompileerde shell (stap `shell`) |
| `C:\Program Files\<pakketmap>` | de geïnstalleerde bestanden van elk pakket (`installDir` uit `pack.json`), voor de scan |

### De boom

Dit is wat het script schrijft. De namen en vormen zijn die van het runtime-contract (`image/payload/README.md`, *Wat de build klaarzet*). Aan het eind leest het script de firewallregels, beide `Registry.pol`-bestanden en `manifest.json` terug met dezelfde functies als de eerste start (`Get-RiseFirewallRules`, `Read-RiseRegistryPol`, `Get-RiseManifestHash`).

| Bestand onder `C:\RISE\policy\` | Wat |
|---|---|
| `appcontrol\base-allow.cip` | de toegestane lijst: `New-RiseAppControlAllowPolicy` uit `RiseAppControlPolicy.psm1`, gecompileerd met `ConvertTo-RiseCip` |
| `appcontrol\base-deny.cip` | de verbodslijst: `New-RiseAppControlDenyPolicy` |
| `appcontrol\packs\<pakket>.cip` | de aanvulling van een pakket: `New-RisePackSupplemental` |
| `applocker\applocker.json` | kopie van `image/policy/applocker/applocker.json` plus de uitzonderingen die de scan van de map Windows erbij vindt (zie hieronder); de eerste start bouwt daaruit de AppLocker-regels van het profiel |
| `firewall\base.json` | kopie van `image/policy/firewall/base.json` |
| `firewall\packs\<pakket>.json` | de firewallregels van een pakket met eindpunten (zie hieronder) |
| `gpo\machine\Registry.pol`, `gpo\nonadmin\Registry.pol` | de vaste instellingen uit `image/policy/registry`: `Get-RiseRegistrySettings` en `ConvertTo-RiseRegistryPol -Scope` |
| `ceiling.json` | het plafond (`ceiling.schema.json`): per pakket de `id`'s van de startbestanden, en de websites uit de configuratie |
| `manifest.json` | de SHA-256 van elk bestand hierboven en van `RiseShell.exe` (zie hieronder) |

De tussenbestanden (de XML van de beleidsbestanden) staan in `C:\RISE-build\work\appcontrol\`. Ze blijven niet in het image: `C:\RISE-build` gaat weg bij de lockdown.

De Edge-websites en de startpagina komen niet uit de build maar uit het profiel bij de eerste start. `Registry.pol` van de build heeft ze niet.

### De scan van de map Windows

AppLocker staat programma's in `%WINDIR%\*` toe. Een map onder Windows waarin gewone gebruikers kunnen schrijven is daarom een omweg: code die App Control vertrouwt, kan er naartoe worden gekopieerd en draait daar (zie `image/policy/applocker/README.md`). `applocker.json` heeft een vaste lijst van zulke mappen als uitzondering. Software op dit image kan er meer hebben gemaakt. Daarom roept `Build-Policy.ps1 -Apply` `Get-RiseWritableWindowsFolders` aan (uit `C:\RISE\bin\lib\RiseAppControl.psm1`; alleen ACL's lezen, volledig en verhoogd ongeveer een minuut) en voegt elke beschrijfbare map die nog geen uitzondering is toe aan de **gekopieerde** `applocker.json`:

- alleen de bovenste nieuwe map (een uitzondering op `X\*` dekt ook alles onder `X`);
- `evidence` is `gemeten`, `source` is `meting-bouw` (een sleutel in `bronnen`) en `note` noemt de rechten;
- de nieuwe uitzonderingen staan achter de bestaande, gesorteerd op pad. De uitvoer is vast: dezelfde scan geeft dezelfde bytes;
- is er niets nieuws, dan blijft het bestand een byte-voor-byte kopie van de bron;
- het resultaat wordt teruggelezen met `Get-RiseAppLockerXml`, dezelfde lezer als de eerste start;
- een map buiten `%WINDIR%` of met `..` in het pad laat de build mislukken (`writable-folder-invalid`), net als meer dan 500 nieuwe mappen (`writable-folders-many`).

De bron in `image/policy/applocker/` verandert niet. De scan loopt na de pakketten (de stap `policy`), dus ook mappen die een pakket maakt worden meegenomen. Wat daarna nog bij de eerste start of door een extensie ontstaat, valt hier buiten (zie *Wat het contract niet dekt*). In plan-modus wordt er niet gescand.

### De modus

`appControl.mode` in de configuratie is `audit` of `enforced`. `-AppControlMode` wint van de configuratie. Zonder beide is de modus `audit`: dat is de veilige kant, want een auditversie is nooit bruikbaar voor een examen. De bron van de keuze staat in de uitvoer.

- `audit`: optie 3 (`Enabled:Audit Mode`) staat in beide basisbeleiden. Onopgeloste platformonderdelen in `platform-signers.json` geven een waarschuwing.
- `enforced`: optie 3 staat nergens. Het script weigert zolang `platform-signers.json` onopgeloste onderdelen heeft (`platform-signers-unresolved`) en laat `Test-RiseAppControlPolicyMode -RequireEnforced` over de XML lopen. Dat is dezelfde weigering als die van de generator.

De RISE-bestanden die de toegestane lijst op hash toestaat, zijn alle `.ps1`, `.psm1` en `.psd1` onder `C:\RISE\bin`, `C:\RISE\probe.ps1` en `RiseShell.exe`. ConfigCI maakt met `-ScriptFileNames` voor een `.ps1` en een `.psm1` elk drie hashregels: `Authenticode SIP Sha256`, `Sha1` en `Sha256` van het bestand (gemeten op een werkplek met ConfigCI; de live toets telt de regels op de runner). Een module die niet op hash is toegestaan, draait onder een gehandhaafd beleid in Constrained Language Mode; dat het zo gaat bij een echt gehandhaafd beleid is niet gemeten (proef 3).

### De firewallregels van een pakket

`pack.json` koppelt een eindpunt niet aan een programma. De keuze: **elk programma van het pakket mag elk eindpunt van het pakket bereiken.** De programma's zijn de startbestanden en de kindprocessen die op `.exe` of `.com` eindigen, als volledige paden (`installDir` plus het relatieve pad; dezelfde paden als de AppLocker-regels van `apply-profile.ps1`). Per eindpunt en per programma komt een regel:

- naam `rise-pack-<pakket>-<n>-<m>` (eindpunt `n`, programma `m`, vanaf 1); `Allow`, `Outbound`, `TCP` of `UDP`, de poorten van het eindpunt en `program` met het volledige pad;
- een hostnaam staat in `hosts` (de eerste start zet hem om in adressen); een IPv4-adres staat in `remoteAddresses`;
- een regel heeft altijd een programma: het schema staat een toestemming zonder binding niet toe. Heeft een pakket eindpunten maar geen programma om aan te binden, dan faalt de build (`pack-endpoints-no-program`).

Dat is breder dan 'per programma' in het ontwerp: een startbestand dat een licentieserver niet nodig heeft, mag hem toch bereiken. Een veld `program` per eindpunt in `pack.json` zou dat versmallen. Dat is een voorstel aan de eigenaar van `pack.schema.json`; zonder dat veld kan de build het onderscheid niet maken.

### manifest.json

De vorm die `Get-RiseManifestHash` in `RiseVm.psm1` leest, en die dit script schrijft:

```json
{
  "schemaVersion": 1,
  "files": [
    { "path": "C:\\Program Files\\RISE\\Shell\\RiseShell.exe", "sha256": "<64 kleine hexadecimale tekens>" },
    { "path": "C:\\RISE\\policy\\appcontrol\\base-allow.cip", "sha256": "..." }
  ]
}
```

- `path` is het pad op de VM, ook als de test `-Root` of `-ShellDirectory` heeft verlegd. De runtime herkent `RiseShell.exe` op de bestandsnaam; er staat precies een bestand met die naam in.
- `sha256` is de SHA-256 van de bytes van het bestand (kleine letters).
- De lijst heeft alles onder `C:\RISE\policy\` behalve `manifest.json` zelf, en de shell. Hij is gesorteerd op pad (zonder hoofdletters) en bevat geen tijd, zodat dezelfde invoer dezelfde bytes geeft.
- Dit is niet het manifest van de bouwketen (`image/schemas/manifest.schema.json`). Dat noemt bestanden onder `C:\RISE` en `C:\RISE-build` en wordt aan het eind verwijderd.

### Foutcodes

| Code | Betekenis |
|---|---|
| `config-missing`, `config-packs`, `config-pack-name`, `config-pack-duplicate`, `config-site`, `config-mode` | de configuratie ontbreekt of klopt niet |
| `input-missing` | een bron, een module of een map ontbreekt |
| `pack-missing`, `pack-invalid` | `pack.json` ontbreekt of is ongeldig (dezelfde toets als de VM: `Test-RisePack`) |
| `pack-endpoints-no-program`, `pack-endpoint-protocol` | de firewallregels van een pakket zijn niet te maken |
| `writable-folder-invalid`, `writable-folders-many` | de scan van de map Windows vond een map die niet als uitzondering kan, of meer dan 500 nieuwe |
| `shell-missing` | `RiseShell.exe` ontbreekt (draai eerst `Build-Shell.ps1`) |
| `platform-signers-unresolved` | een gehandhaafde bouw met onopgeloste platformonderdelen |
| `mode-mismatch`, `cip-missing`, `policy-empty-<laag>`, `policy-unreadable-<laag>`, `manifest-shell` | het resultaat klopt niet na het schrijven |

Fouten van de generators (bijvoorbeeld een aanvulling die de toets weigert, of een pakket met `comObjects`: de lijst met toegestane COM-objecten is leeg) komen als `FOUT: <tekst van de generator>`.

### Haken voor tests

`-Compiler { param($XmlPath, $CipPath) }` vervangt `ConvertFrom-CIPolicy` (standaard `ConvertTo-RiseCip`). `-Scanner { param($Kind, $Files, $Directory) }` vervangt de scan van ConfigCI: `$Kind` is `rise` (`$Files` is de lijst met RISE-bestanden) of `pack` (`$Directory` is `installDir`). Beide geven een inventaris terug (`New-RiseCiInventory`). `-FolderScanner { }` vervangt `Get-RiseWritableWindowsFolders` en geeft objecten terug met `Relative` (`%WINDIR%\...`) en `Rights`. `-AllowSkeleton` laat de generators een eigen skelet gebruiken als de voorbeeldbeleiden van Windows ontbreken.

## Install-FirstBoot.ps1

`Install-FirstBoot.ps1 [-Apply] [-Root C:\RISE] [-LibPath <map>]` roept `C:\RISE\bin\Install-FirstBootTask.ps1` aan (met `-Apply` als dat is opgegeven) en geeft de afsluitcode door. Zonder `-Apply` toont het de taak als XML. De build schrijft alleen bestanden en deze taak: de rest van de eerste start gebeurt in `first-boot.ps1`.

## Lockdown.ps1

De laatste stap voor sysprep: `Lockdown.ps1 [-Apply | -Plan] [-Root C:\RISE] [-StagingRoot C:\RISE-build] [-DataPath <bestand>]`. De gegevens staan in `image/policy/lockdown.json` (het manifest zet ze neer als `C:\RISE-build\policy\lockdown.json`). Het script verwijdert apps, OneDrive, WebClient en enkele onderdelen, zet met `secedit` de rechten om af te sluiten alleen voor beheerders, ruimt tijdelijke bestanden en logboeken op, maakt `C:\RISE\state` en `C:\RISE\logs` leeg (`logs` krijgt rechten voor alleen SYSTEM en beheerders, zoals het runtime-contract vraagt), verwijdert als allerlaatste `C:\RISE-build` (dus ook `config.json` en `work\`) en schrijft dan `C:\RISE\state\lockdown.json`. Er komt geen herstart en WinRM blijft aan. Uitvoeren weigert zonder beheerder en zonder `C:\RISE\build-info.json`. Alles staat in `image/policy/lockdown.md`.

## Zonder Image Builder: Update-Windows.ps1, Prepare-Capture.ps1 en de inventaris

Voor de bouwmethode met een eigen build-VM en Run Command (de Azure-kant is van de build-agent) horen hier twee scripts bij. Ze staan **niet** in `post-pack-steps.json`: de orchestrator roept ze zelf aan, en in de keten van Image Builder zou `Prepare-Capture.ps1` sysprep starten. Het manifest neemt ze vanzelf op (klasse `build`, `C:\RISE-build\vm\<naam>`, met sha256: `ImageManifest.Lib.ps1` pakt elk `image/build/vm/*.ps1` behalve `Install-Payload.ps1`), dus er is geen wijziging in `image/build/*.ps1` nodig. Beide zijn Windows PowerShell 5.1, alleen ASCII, zonder modules en zonder `Add-Type`. Zonder `-Apply` is het een plan: het leest en wijzigt niets. Run Command bewaart alleen de laatste 3500 bytes van de uitvoer; de scripts houden zich daaraan met een vaste kop, een ingekort midden en het resultaat aan het eind.

### Update-Windows.ps1

`Update-Windows.ps1 -Apply [-ExcludeTitle <string[]>] [-Limit <int>] [-SearchCriteria 'IsInstalled=0'] [-AcceptEula]` draait een pas van Windows Update als SYSTEM met de Windows Update Agent (alleen COM via `New-Object -ComObject`: onder applicatiecontrole werken `Add-Type` en `Reflection.Emit` niet). Eerst de diensten `wuauserv`, `bits` en `cryptsvc` (en `usosvc`): ontbreekt een van de eerste drie of start hij niet, dan is er een fout; een dienst die uit staat gaat op Manual en wordt gestart. `usosvc` is optioneel: ontbreekt hij, staat hij uit of start hij niet, dan is dat een waarschuwing (de WUA-COM werkt zonder). Dan de Store-autoupdate uit (`HKLM\SOFTWARE\Policies\Microsoft\WindowsStore` `AutoDownload` = 2, hetzelfde als `image/policy/registry/windows.json`; zie Sysprep hieronder). Dan zoeken, uitsluiten (verborgen updates en titels die bij `-ExcludeTitle` passen, standaard `*Preview*` en `*Feature update*`), hoogstens `-Limit` (100) stuks nemen, downloaden en installeren: stil (`ForceQuiet`), zonder vragen om een bron en zonder `IsForced`. Een update die invoer kan vragen wordt overgeslagen; een EULA alleen met `-AcceptEula`. Het script herstart de VM nooit.

- **Resultaat per update** (`ResultCode` en `HResult`): 2 is geslaagd, 3 geslaagd met fouten (telt als geinstalleerd, met een waarschuwing), al het andere is mislukt, behalve HResult `80240024` (`WU_E_NO_UPDATE`): er was niets te doen, dat is geen mislukking en de update blijft open. Hetzelfde geldt voor een zoekopdracht, download of installatie die als geheel `80240024` geeft; 0 updates is geen fout. Een mislukte update staat in de uitvoer met volgnummer, ResultCode en HResult en nooit met zijn titel; alleen het aantal telt.
- **Herstart:** `rebootRequired` is waar als het resultaat van de installatie, `ISystemInformation.RebootRequired`, de sleutel `...\WindowsUpdate\Auto Update\RebootRequired` of `...\Component Based Servicing\RebootPending` het zegt. Staat er al een herstart te wachten, dan installeert het script niets en meldt `rebootRequired:true`: de orchestrator herstart en roept het opnieuw aan tot `installed`, `failed` en `remaining` 0 zijn en er niets meer wacht.
- **Uitvoer:** de twee laatste regels zijn `RISE-WU {"installed":N,"failed":M,"remaining":R,"rebootRequired":true|false}` (compact, ASCII, hoogstens 300 tekens) en `EXIT=<afsluitcode>`; afsluitcode 0 als de pas heeft gedraaid, 1 bij een echte fout met `RISE-WU {"error":"<code>"}`. Codes: `invalid-limit`, `invalid-search-criteria`, `invalid-exclude-title`, `provider-unknown`, `not-elevated`, `service-missing|enable|start-<naam>`, `store-policy-failed`, `com-session`, `com-searcher-<hex>`, `search-failed-<hex>`, `search-result-<n>`, `download-failed-<hex>`, `install-failed-<hex>`, `eula-<hex>`, `unexpected-error`. `remaining` is een rekensom (gevonden na de uitsluitingen min geinstalleerd), geen tweede zoekopdracht.

### Prepare-Capture.ps1

`Prepare-Capture.ps1` heeft **twee fasen**, omdat de build de VM na de lockdown herstart (de pakketten en de lockdown laten een herstart achter; run 4 stopte op `reboot-pending`):

| Fase | Wanneer | Wat |
|---|---|---|
| `-Phase Mark` | na de lockdown, **voor** de herstart | controleert dat er van de eerste start nog niets is, toont wat er aan herstart openstaat (`DIAGNOSE herstart:`) en schrijft de markering `C:\RISE\state\build-vm.marker`. Resultaatregel `RISE-MARK` |
| `-Phase Capture` (standaard) | **na** de herstart | eist de markering, doet de controles en het vastleggen hieronder en haalt de markering weg als laatste voor de start van sysprep. Resultaatregel `RISE-CAPTURE` |

**De herstart en de markering.** De taak `RISE First Boot` staat op de bouw-VM (de stap `firstboot` registreert haar) en start bij het opstarten, na 30 seconden. Bij de herstart na de lockdown zou `first-boot.ps1` dus op de bouw-VM een eerste start proberen: het wacht tot 20 minuten op een Entra-join die de bouw-VM niet heeft, schrijft meteen `state\first-boot.json` en een logboek en de taak herhaalt zich (tot drie keer, elke minuut), tegelijk met de vastlegfase. Dan falen de controles op `state`, `logs` en de taak. De markering voorkomt dat: bestaat `state\build-vm.marker`, dan doet `first-boot.ps1` niets en schrijft het niets (geen logboek, geen staat) en blijft de taak staan en aan. Een examen-VM heeft de markering niet, dus daar is het gedrag ongewijzigd; een ontbrekend profiel op een VM zonder markering blijft een duidelijke fout (`profile-missing`).

- *Schrijven:* de fase Mark (`Invoke-Mark`), alleen met `-Apply`, na de controles en de diagnose. Het is de enige plek die de markering schrijft. De orchestrator roept haar aan na de lockdown en vlak voor de herstart.
- *Lezen:* `first-boot.ps1` (vooraan in `Invoke-FirstBoot`, voor elke schrijfactie) en de probe (`buildMarkerAbsent`), allebei met `Test-RiseBuildMarker` uit `RiseVm.psm1`. De fase Capture leest haar met `bouw-markering` (eist ze) en in de eindcontrole (eist dat ze weg is).
- *Verwijderen:* de fase Capture, als laatste actie voor de start van de taak met sysprep: na het maken van het account en het registreren van de taak, vlak voor `StartTask`. Faalt het weghalen, dan start sysprep niet en blijft de markering staan (`marker-remove-failed`). Het script wacht daarvoor (alleen met `-Apply`) tot de VM minstens 120 seconden draait: de taak `RISE First Boot` start 30 seconden na het opstarten en mag niet meer kunnen beginnen nadat de markering weg is. Is de opstarttijd niet te lezen, dan is dat een waarschuwing en wacht het niet.
- *Waarom de keuze:* zie `image/payload/README.md`, 'De bouw-VM slaapt: de markering'. Kort: opruimen na de herstart laat `first-boot.ps1` eerst draaien (tot 20 minuten, tegelijk met de vastlegfase, en alleen wat we kennen wordt gewist); een uitgeschakelde taak vraagt een extra stap om hem weer aan te zetten; en de markering in de lockdown of in `Install-FirstBootTask.ps1` zou in de keten van Image Builder blijven staan, die niet herstart en dit script niet draait. Alleen de bouwmethode `vm` schrijft haar, met een eigen aanroep.
- *Het risico:* een markering in het image laat de examen-VM nooit een eerste start doen. Vangnetten: dit script haalt haar weg en controleert na afloop dat ze weg is en dat `state` en `logs` schoon zijn (`build-marker-left`, `rise-state-left`); de probe meldt haar met `buildMarkerAbsent` (reden `build-marker-present`) op de test-VM.
- *Wat de orchestrator doet:* in de vastlegfase eerst `Prepare-Capture.ps1 -Apply -Phase Mark` (laatste regel `RISE-MARK {"ok":true,"marked":true}`; een fout stopt de build voor de herstart), dan de herstart (`az vm restart`, wachten op een agent die Ready is en een veranderde boottijd), dan de rest zoals voorheen met `Prepare-Capture.ps1 -Apply`. Zonder de aanroep van de fase Mark weigert de fase Capture met `build-marker-missing`. `-Phase Mark` zonder `-Apply` is een plan dat niets wijzigt; het toont ook de diagnose, dus het is bruikbaar om te zien wat de lockdown openlaat.

`Prepare-Capture.ps1 -Apply` is het laatste script voor het vastleggen. Het draait als SYSTEM (Run Command), maar **sysprep draait er niet als SYSTEM en niet via een taak als SYSTEM**: Learn (*Sysprep (System Preparation) Overview*, Unsupported Scenarios) zegt: "Sysprep cannot be run under the context of a System account. Running Sysprep under the context of System account by using Task Scheduler or PSExec, for example, is not supported." Er is ook geen `/shutdown` en geen `/mode:vm`: `/mode:vm` is alleen voor een VHD op dezelfde VM of hypervisor met hetzelfde hardwareprofiel (*Sysprep Command-Line Options*), en een VM in Azure wordt na afloop door de orchestrator gedealloceerd en als gegeneraliseerd gemarkeerd (`az vm deallocate`, `az vm generalize`). Het script sluit de VM niet af, herstart niet en wacht niet op afsluiten.

**De controles** (er verandert nog niets; alle staan in de uitvoer, de eerste die faalt is de reden en het script stopt dan met afsluitcode 1):

| Controle | Reden bij een fout | Waarom |
|---|---|---|
| `proces-64-bit` | `process-not-64-bit` | een 32-bit PowerShell op 64-bit Windows ziet `System32` als `SysWOW64` en heeft de cmdlets voor lokale accounts niet (Run Command moet het 64-bit `powershell.exe` gebruiken) |
| `lockdown-klaar` | `lockdown-state-missing`, `lockdown-state-invalid` | `C:\RISE\state\lockdown.json` is het bestand dat `Lockdown.ps1` als allerlaatste schrijft (schemaVersion 1, mode `apply`, dataSha256, laatste stap `remove-staging`) |
| `bouw-markering` (alleen in de fase Capture) | `build-marker-missing` | `state\build-vm.marker` bestaat: de fase Mark heeft haar voor de herstart geschreven. Ontbreekt ze, dan heeft `first-boot.ps1` bij de herstart mogelijk gedraaid; de controles op `state` en `logs` hieronder tonen dan wat het achterliet |
| `rise-state-leeg`, `rise-logs-leeg`, `rise-tijdelijke-bestanden` | `state-not-empty`, `rise-logs-not-empty`, `rise-temp-files` | de eerste start begint schoon; `state` bevat alleen `lockdown.json` en de markering |
| `eerste-start-taak` | `first-boot-task-missing`, `-disabled`, `-running` | de taak `RISE First Boot` bestaat, staat aan en draait niet (er is geen Windows-dienst RISE; dit is de enige lopende staat van RISE) |
| `bouwmap-weg` | `staging-present` | `C:\RISE-build` is weg |
| `geen-herstart-nodig` | `reboot-pending` | CBS `RebootPending`, Windows Update `RebootRequired`, `PendingFileRenameOperations` |
| `geen-openstaande-servicing` | `servicing-pending` | CBS `RebootInProgress` en `PackagesPending`, een draaiende `TiWorker.exe` |
| `geen-extensies` | `extensions-present` | mappen in `C:\Packages\Plugins` buiten `Microsoft.CPlat.Core.*` (Run Command zelf) worden bij naam gemeld (`EXTENSIE: <naam>`); de orchestrator verwijdert ze, het script niet |
| `bitlocker-ontsleuteld` | `bitlocker-not-decrypted`, `bitlocker-unknown` | Learn (*Deprovision or generalize a VM*): Sysprep vraagt volledig ontsleutelde schijven. Per volume `ConversionStatus` 0 (`Win32_EncryptableVolume`, `GetConversionStatus`); ontbreekt de WMI-naamruimte, dan is er niets versleuteld |
| `dvd-driver-aan` | `cdrom-disabled` | Learn (zelfde pagina): `HKLM\SYSTEM\CurrentControlSet\Services\cdrom` `Start` = 1; Azure koppelt een ISO en zonder driver blijft de VM in OOBE |
| `vm-agent-aanwezig` | `vm-agent-missing` | de diensten `WindowsAzureGuestAgent` en `RdAgent` bestaan |
| `image-state-klaar` | `image-state-unexpected` | `ImageState` is `IMAGE_STATE_COMPLETE` (Learn: *Windows Setup States*); een andere staat is een Setup die niet klaar is of een sysprep die al liep |
| `geen-rise-resten` | `rise-leftovers-present`, `rise-leftovers-unknown` | er is geen lokaal account en geen profiel of profielmap die met `rise-` begint, behalve het account van dit script zelf (dat wordt eerst opgeruimd): een rest van een eerdere uitvoering blokkeert vooraf en niet pas na sysprep |
| `aanmeldrecht-batchtaak` | `batch-logon-right-missing`, `batch-logon-right-denied`, `user-rights-unreadable` | zie hieronder |
| `sysprep` | `sysprep-missing`, `sysprep-running` | `sysprep.exe` bestaat en draait niet |
| `beheerder` (alleen met `-Apply`) | `not-elevated` | |

**De stappen met `-Apply`**, in deze volgorde. Eerst, nog voor de controles, wacht het script tot de VM minstens 120 seconden draait (opstarttijd uit `Win32_OperatingSystem.LastBootUpTime`; de taak `RISE First Boot` start 30 seconden na het opstarten en moet dan voorbij zijn; hoogstens ongeveer 200 seconden; is de opstarttijd niet te lezen, dan een waarschuwing en geen wachttijd). Draait de VM al langer, dan staat er alleen `OK: de VM draait al N seconden`. Daarna wacht het hoogstens 300 seconden tot `TiWorker.exe` (de servicing van Windows) stilstaat, want die kan na een herstart nog een tijd draaien en de controle `geen-openstaande-servicing` weigert dan een VM die alleen nog even bezig is. Blijft hij draaien, dan beslist die controle (`servicing-pending`). Dat `TiWorker` na een herstart nog draait, is een aanname (gangbare praktijk, niet gemeten).

1. `wuauserv` en `usosvc` stoppen; de Store-autoupdate uit (`AutoDownload` = 2: een Store-app die op de bouw-account is bijgewerkt, laat sysprep mislukken met 0x80073cf2, Learn *Sysprep fails with Microsoft Store apps*; de waarde 2 komt uit `WindowsStore.admx`, zie `image/policy/registry/README.md`); de WinHTTP-proxy terugzetten (`netsh.exe winhttp reset proxy`, Learn: *Prepare a Windows VHD to upload to Azure*).
2. Wissen wat sysprep niet mag zien: `C:\Windows\Panther` (Learn: de logs van een eerdere sysprep kunnen sysprep laten mislukken) en `System32\Sysprep\Panther` (blijft er iets staan, dan is het een fout; zo is de staart van `setuperr.log` van deze run), `SoftwareDistribution\Download` en de tijdelijke mappen van SYSTEM. Het script wist niets van de VM-agent of van Run Command: geen mappen, geen logboeken, geen scripts. Het wist alleen bestanden en lege submappen, volgt nooit een koppeling en laat een bestand in gebruik staan.
3. De waarde `SSLCertificateSHA1Hash` onder `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp` verwijderen, alleen als ze bestaat (Learn: *Prepare a Windows VHD to upload to Azure*, de zelfgetekende RDP-certificaatverwijzing). De uitvoer meldt of ze er was. Mislukt het, dan `rdp-certificate-failed`.
4. Het tijdelijke account `rise-sysprep` maken (lid van Administrators; wachtwoord van 32 tekens uit `RNGCryptoServiceProvider`, zonder vertekening, met een hoofdletter, kleine letter, cijfer en teken). Het wachtwoord gaat alleen naar de twee aanroepen die het nodig hebben (account maken, taak registreren). Het komt nooit in de uitvoer, een logbestand of een bestand; een foutmelding die het toch zou bevatten, toont `***`.
5. Een eenmalige taak `RISE Sysprep` registreren als dat account (met COM, `Schedule.Service`, zodat het logontype te kiezen is: standaard `Password`, met `-TaskLogonType S4U` S4U; hoogste rechten; geen trigger; tijdslimiet 30 minuten) met `C:\Windows\System32\Sysprep\sysprep.exe /oobe /generalize /quiet /quit` en de Sysprep-map als werkmap, **de markering van de bouw-VM verwijderen** (als laatste actie voor de start; zie 'De herstart en de markering') en de taak starten. `/quiet` (Learn: voor automatisering) en `/quit` (sluit sysprep zonder herstart of afsluiten; Packer en Image Builder doen hetzelfde en wachten op `ImageState`); de volgorde van `/oobe /generalize` volgt de afspraak met de orchestrator.
6. Wachten tot `HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State` `ImageState` gelijk is aan `IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE`, hoogstens 20 minuten. Start de taak niet binnen 90 seconden: `task-not-started`. Eindigt de taak (resultaat in de uitvoer) zonder die staat, na 15 seconden respijt voor het register: `sysprep-failed`. Na 20 minuten: `sysprep-timeout`. Is `ImageState` bereikt, dan moeten ook de taak en het proces `sysprep` zelf zijn geeindigd en moet het resultaat van de taak leesbaar 0 zijn: een resultaat dat niet 0 is, geeft `sysprep-failed`, een resultaat dat niet te lezen is `task-result-unreadable`, en draait sysprep of de taak na 2 minuten nog steeds, dan is dat `sysprep-still-running`: nooit een succes. In dat geval stopt het script de taak niet en blijven taak en account staan (de VM mag dan niet worden vastgelegd; het stoppen midden in sysprep kan de VM breken). Bij `sysprep-failed` en `sysprep-timeout` staan vlak voor de resultaatregel de staarten van `C:\Windows\System32\Sysprep\Panther\setuperr.log` en `setupact.log` (`SETUPERR:` en `SETUPACT:`, ASCII, elk hoogstens 600 tekens) en de namen van de pakketten uit regels met `0x80073cf2` (`APPX:`, Learn: een Store-app die voor een gebruiker is bijgewerkt maar niet voor iedereen is geprovisioned), zodat bij een AppX-fout het pakket in de uitvoer van de run zelf staat.
7. Taak, profiel (`Win32_UserProfile.Delete`, met herhaalde pogingen) en account opruimen, **ook bij een fout**. Lukt het verwijderen van de taak of het account niet, dan is het resultaat `ok:false` met `cleanup-task` of `cleanup-account`: het account hoort niet in het image. **Een profiel dat niet te verwijderen is, is een waarschuwing en geen mislukking** (zie 'Het profiel van het tijdelijke account'). Resten van een eerdere run die niet is afgemaakt (een account of taak met dezelfde naam) worden eerst opgeruimd; `-AccountName` moet met `rise-` beginnen en `-TaskName` met `RISE `, zodat het script nooit een ander account of een andere taak verwijdert.
8. Na het opruimen: `ImageState` opnieuw lezen (moet nog `IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE` zijn, anders `image-state-changed`), nagaan dat de markering weg is (`build-marker-left`) en dat `state` (op `lockdown.json` na) en `logs` leeg zijn (`rise-state-left`: iets van een eerste start dat na de markering nog is geschreven), en dat er geen lokaal account en geen ander profiel of profielmap meer is dat met `rise-` begint (`rise-account-left`, `rise-profile-left`; het profiel van het eigen account blijft toegestaan, behalve met `-RequireProfileRemoval`).

**Het profiel van het tijdelijke account.** Gemeten op de runner van GitHub (Windows Server 2025, build 26100; zie 'Wat niet is gemeten'): nadat de taak is afgelopen, blijft het profiel van het account geladen (de hive staat in HKEY_USERS, `Win32_UserProfile.Loaded` is True, 0 aanmeldsessies en 0 processen van het account) en `Win32_UserProfile.Delete` weigert het met 'The process cannot access the file because it is being used by another process'. Dat is gelijk met een opgeslagen wachtwoord en met S4U, als beheerder en als SYSTEM (zoals Run Command); Windows Search is niet de oorzaak (de dienst stond al uit). Het account en de taak zijn wel weg. Daarom is dit een **waarschuwing**: de uitvoer zegt `WAARSCHUWING: het profiel van rise-sysprep blijft als losse map in het image staan; de eerste start van de examen-VM verwijdert het en de probe controleert dat (captureLeftoverProfile)` en de resultaatregel is gewoon `ok:true`. De vervolgstappen staan in `image/payload/README.md`: `first-boot.ps1` verwijdert bij de eerste start van de examen-VM elk verweesd profiel `rise-*` (alleen van een lokaal account dat niet meer bestaat; nooit een geladen profiel, een Entra-profiel of de map van een bestaand account) en de probe heeft daarvoor de check `captureLeftoverProfile` met reden `capture-leftover-profile`. Met `-RequireProfileRemoval` is een profiel dat blijft staan een mislukking (`cleanup-profile`).

**Wat er openstaat (`DIAGNOSE herstart:`).** Faalt `geen-herstart-nodig` of `geen-openstaande-servicing`, dan staat er in de uitvoer, in een plan en met `-Apply`, ook een blok regels dat laat zien wat openstaat, zodat de volgende run de oorzaak toont. Het blok leest het register alleen en wijzigt niets; een bron die niet te lezen is, staat als `niet te lezen:` in het blok en breekt de run niet af. Het blok heeft: de CBS-sleutels `RebootPending`, `RebootInProgress` en `PackagesPending` (ja of nee, met het aantal pakketten onder `PackagesPending`); de sleutel `RebootRequired` van Windows Update (ja of nee, met de waarden als die er zijn); de eerste 10 vermeldingen van `PendingFileRenameOperations` (de waarde heeft paren van bron en doel; alleen het bronpad, het voorvoegsel `\??\` weg, hoogstens 120 tekens, met `<naam>` in plaats van de gebruikersnaam onder `Users`, `<guid>` en `<sid>` in plaats van GUID's en SID's); en de eerste 5 namen van de pakketten onder `PackagesPending` (hoogstens 100 tekens). Samen hoogstens 1900 tekens: wat niet past, wordt als `... (ingekort)` gemeld. Het blok staat vlak voor de melding dat er niets is gewijzigd en dus in de staart die Run Command bewaart.

**Resultaat:** de laatste regel is `RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE"}` (afsluitcode 0) of `RISE-CAPTURE {"ok":false,"reason":"<code>"}` (afsluitcode 1). Een plan geeft dezelfde regel met `,"plan":true` en afsluitcode 0. Dit script geeft geen `EXIT=`-regel (anders dan `Update-Windows.ps1`): de resultaatregel is de laatste. De fase Mark heeft een eigen voorvoegsel, zodat ze nooit voor een geslaagde vastlegging kan doorgaan: `RISE-MARK {"ok":true,"marked":true}` (afsluitcode 0), `RISE-MARK {"ok":true,"plan":true}` voor een plan, of `RISE-MARK {"ok":false,"reason":"<code>"}` (afsluitcode 1). Na een fout is de VM niet meer te gebruiken: Learn zegt dat Sysprep na een fout niet opnieuw op hetzelfde image kan draaien; de orchestrator begint met een nieuwe build-VM. De codes van de stappen: `service-stop-<naam>`, `store-policy-failed`, `winhttp-reset-failed`, `cleanup-panther`, `rdp-certificate-failed`, `account-create-failed`, `task-register-failed`, `marker-remove-failed`, `task-start-failed`, `task-not-started`, `sysprep-failed`, `sysprep-timeout`, `sysprep-still-running`, `task-result-unreadable`, `cleanup-task`, `cleanup-account`, `cleanup-profile` (alleen met `-RequireProfileRemoval`), `image-state-changed`, `build-marker-left`, `rise-state-left`, `rise-account-left`, `rise-profile-left`, `final-check-failed`, `invalid-task-name`, `invalid-account-name`, `invalid-root`, `invalid-staging-root`, `invalid-temp-directory`, `provider-unknown`, `unexpected-error`; de fase Mark kent daarnaast `marker-write-failed` en dezelfde codes van de controles op `state`, `logs` en de taak. Met `-Apply` blijft de uitvoer onder de 3500 bytes van Run Command: de eerste zes regels en zoveel van het eind als past; de logboeken van sysprep staan vlak voor de resultaatregel en blijven zo staan.

**Het recht Aanmelden als batchtaak (SeBatchLogonRight): gecontroleerd, geen aanpassing nodig.** Een taak met een opgeslagen wachtwoord of met S4U start alleen als het account dat recht heeft (Learn: *Security Contexts for Tasks*). `image/policy/lockdown.json` (sectie `userRights`) zet alleen `SeShutdownPrivilege` en `SeRemoteShutdownPrivilege` (alleen Administrators); `SeNetworkLogonRight`, `SeRemoteInteractiveLogonRight` en `SeServiceLogonRight` staan in de lijst niet aanraken; `SeBatchLogonRight`, `SeDenyBatchLogonRight` en het recht om lokaal aan te melden komen in geen enkele lijst voor en `Lockdown.ps1` raakt ze dus niet aan. Administrators houden het standaardrecht (Learn: *Log on as a batch job*: standaard Administrators, Backup Operators en Performance Log Users). Daarom geeft het script geen recht tijdelijk en zet het niets terug; dat zou een tweede wijziging van het beleid zijn die bij een fout kan blijven staan. Wel controleert het vooraf (`aanmeldrecht-batchtaak`, met `secedit /export /areas USER_RIGHTS`, alleen lezen) dat Administrators het recht hebben en dat Administrators, Users, Everyone en Authenticated Users het weigerrecht niet hebben. Dat is een controle van de lijsten, geen bewijs dat de aanmelding lukt (geneste groepen telt het niet). Verandert een latere lockdown dit, dan faalt de controle met een duidelijke code en niet pas bij het starten van de taak. De volgorde is veilig: dit script draait na de lockdown, dus het recht is op dat moment gelezen zoals het in het image komt.

**Wat de runner liet zien** (live toets `Live-PrepareCapture.vm.ps1` op de runner van GitHub, Windows Server 2025 build 26100, runs 51121180678 en 51124960003; zonder sysprep, met `cmd.exe` en `whoami` als programma van de taak):

- De Taakplanner neemt de XML aan met het logontype `Password` en met `S4U`, ook als de taak als SYSTEM is geregistreerd (zoals Run Command doet). De taak draait als het tijdelijke account met een **verhoogd beheerderstoken** (`whoami /groups`: *High Mandatory Level* en Administrators aan, niet alleen om te weigeren) en eindigt met resultaat 0 na 18 tot 33 seconden.
- S4U voor een ander account vraagt het wachtwoord bij het registreren, ook als SYSTEM: zonder wachtwoord geeft `RegisterTask` `E_ACCESSDENIED` (0x80070005). Met het wachtwoord lukt het als beheerder en als SYSTEM. Dat klopt met Learn (*Security Contexts for Tasks*: een beheerder moet het wachtwoord opgeven als de taak voor een ander account met S4U wordt geregistreerd).
- Het profiel van het account blijft na afloop geladen, met een opgeslagen wachtwoord en met S4U, als beheerder en als SYSTEM: `Win32_UserProfile.Loaded` is True, de hive staat in HKEY_USERS (State 772 in ProfileList), er zijn 0 processen van het account en 0 of 1 aanmeldsessie, en `Win32_UserProfile.Delete` weigert ('The process cannot access the file because it is being used by another process'); `reg unload` geeft 'Access is denied'. Het bleef minstens 270 seconden zo. De gebeurtenissen van de User Profile Service tonen alleen het laden van `ntuser.dat` en `UsrClass.dat`; er komt geen gebeurtenis 1530 (die zou het proces met de open handle noemen). Wat de hive vasthoudt, is niet gevonden. Windows Search is niet de oorzaak: de dienst stond op de runner al uit (Stopped/Disabled) en het profiel bleef geladen. Account en taak zijn wel weg na het opruimen.
- Het plan als SYSTEM geeft dezelfde achttien controles als het plan als beheerder (zeventien in de runs hierboven; `bouw-markering` is erbij gekomen); op de runner falen `lockdown-klaar` (geen lockdown), `bouw-markering` (geen markering in de tijdelijke map), `eerste-start-taak` en `geen-openstaande-servicing` (een draaiende `TiWorker.exe`: de orchestrator wacht dan en probeert opnieuw; het script verandert bij een controle die faalt niets).
- Update-Windows zoekt op de runner in 6 tot 22 seconden zonder updates en geeft een geldige `RISE-WU`-regel en `EXIT=0`.
- **Herstart en markering** (run 51230863306 van de live toetsen, commit 677c499; geen echte herstart, geen taak): de fase Mark als plan leest op de runner (Windows Server 2025) elke bron van `DIAGNOSE herstart:` zonder fout en vindt niets open: `CBS RebootPending nee, RebootInProgress nee, PackagesPending nee`, `Windows Update RebootRequired nee`, `PendingFileRenameOperations: geen`. Het plan wijzigt niets. `first-boot.ps1` zelf, met de echte modules op een tijdelijke map met de markering, geeft afsluitcode 0 en een regel (`Slaapstand: ...`), en laat de map ongewijzigd (geen logboek, geen staat). De echte lezer van de markering en de echte provider van de probe zien haar.

**Wat niet is gemeten** (alleen de nepwereld en de live toetsen op de runner, zonder sysprep): **de herstart na de lockdown met de markering op een echte Windows 11-bouw-VM in Azure** (dat first-boot.ps1 daar met de markering inderdaad niets doet, dat de taak na de herstart `Ready` en aan blijft en wat de herstart openlaat: de regels `DIAGNOSE herstart:` van de volgende run laten het zien; of `geen-openstaande-servicing` na de herstart slaagt, want `TiWorker` kan nog even draaien); of een sysprep als dit account (met een token van `Password` of S4U) op een Windows 11-image in Azure slaagt en hoe lang het duurt; of het profiel van het account daar ook geladen blijft staan (de runner is een Windows Server 2025; dit is een eerste meting in Azure) en of `first-boot.ps1` het bij de eerste start van de examen-VM echt verwijdert (de live toets `Live-RuntimeReaders.vm.ps1` toetst de echte verwijdering alleen met een nagemaakt profiel dat niet geladen is, de tijd en de gevolgen voor een VM die al een tijd heeft gelopen niet); wat de hive op de runner vasthoudt; of de Taakplanner op de echte build-VM de XML en het wachtwoord accepteert (op de runner wel gemeten); of het stoppen van `wuauserv` en `usosvc` standhoudt tot sysprep klaar is (de Update Orchestrator kan ze starten); wat Run Command teruggeeft als sysprep met `/quit` eindigt terwijl de VM blijft draaien; welke extensies Azure op de build-VM zet en of er resten van hen in `C:\Packages` blijven na verwijderen; de controles `geen-openstaande-servicing` (de sleutels en `TiWorker` zijn gangbare praktijk en geen formele Learn-documentatie); en of een beleid voor verwisselbare opslag (Learn noemt het naast de dvd-driver) ontbreekt: de lockdown zet dat beleid niet, maar het script controleert het niet. Het wachten tot de VM 120 seconden draait komt uit de vertraging van 30 seconden van de taak (`BootTrigger`, `Delay` `PT30S`) met een ruime marge; of Windows de taak ooit later start, is niet gemeten. Het wachtwoord staat alleen in het geheugen van het proces; met module logging van PowerShell (door een beleid van de tenant, niet van RISE: `image/policy` zet het niet) zou het in gebeurtenis 4103 kunnen komen, en `sysprep /generalize` wist de logboeken (Learn: *Sysprep Command-Line Options*).

### Inventory.ps1

`Inventory.ps1` negeert de VM-agent en de extensies van Azure, zodat een extensie die beleid zet de build niet laat mislukken: de mappen `C:\Packages`, `C:\WindowsAzure` en `C:\ProgramData\GuestConfig` (de map zelf en wat eronder staat; `C:\Packages.exe` en `C:\PackagesX` vallen er niet onder) en de diensten `WindowsAzureGuestAgent`, `WindowsAzureTelemetryService` en `RdAgent`. Verder niets: een dienst van een extensie met een andere naam en het tijdelijke account `rise-sysprep` blijven zichtbaar (de inventaris is klaar voor `Prepare-Capture.ps1` het account maakt). De orchestrator verwijdert de extensies vóór sysprep; `Prepare-Capture.ps1` controleert dat en verwijdert ze niet zelf.

## De configuratie op de VM

De configuratie komt niet vanzelf op de VM. `New-ImageManifest` neemt hem op als `C:\RISE-build\config.json` (klasse `build`) als de aanroeper `-ConfigSource` meegeeft; `Invoke-ImageBuild.ps1` geeft de gekozen configuratie mee. `image-config.schema.json` heeft een sectie `appControl` met `mode` (`audit` of `enforced`). Zonder die sectie is de modus `audit`. In `rise-test.json` staat `audit`.

## Tests

| Bestand | Wat |
|---|---|
| `image/tests/Test-BuildPolicy.vm.ps1` | `Build-Policy.ps1` met de echte generators en bronnen in een tijdelijke map, voor beide modi en voor de fouten; de firewallregels; de scan van de map Windows (met een nep-scan: een nieuwe map wordt een uitzondering, een gedekte map niet); het contract met `apply-profile.ps1` (plan-modus); de stappen na de pakketten (bestaan, ASCII, Windows PowerShell 5.1); `Build-Shell.ps1`, `Install-FirstBoot.ps1` en de weigering van `Lockdown.ps1` buiten een build-VM. ConfigCI is niet nodig: een nep-compiler en een nep-scan vervangen hem. De lockdown heeft eigen tests (`Test-Lockdown.vm.ps1`, `Test-LockdownData.ps1`, `live/Live-Lockdown-Inventory.vm.ps1`). |
| `image/tests/Test-Manifest.ps1` | onder meer de regel voor `config.json` in het manifest |
| `image/tests/Test-BuildVmUpdateWindows.vm.ps1` | `Update-Windows.ps1` met nepobjecten voor de Windows Update Agent, de diensten en het register: de uitvoer en de afsluitcode, de uitslag per update (ook `80240024`), de Store-autoupdate, de herstart, de limiet en de uitsluitingen, de fouten en de grens van 3500 bytes |
| `image/tests/Test-BuildVmPrepareCapture.vm.ps1` | `Prepare-Capture.ps1` met een nepwereld (taak, account, profiel, register, logbestanden, klok) in een tijdelijke map: elke controle, de volgorde van de stappen, het wachtwoord (sterk, anders per run, nergens getoond), beide logontypen, de RDP-waarde, een sysprep dat nog draait (`sysprep-still-running`, niets gestopt), een resultaat dat niet 0 of niet te lezen is, de logboeken en de pakketten bij een fout, de eindcontrole, het profiel dat blijft staan (waarschuwing, of mislukking met `-RequireProfileRemoval`), de opruiming bij elke fout, de resultaatregel en de grens van 3500 bytes. Ook de diagnose van een openstaande herstart (CBS, Windows Update, `PendingFileRenameOperations`: kort, ASCII, zonder gebruikersnamen en ID's), de fase Mark (plan, schrijven, weigeren), de levenscyclus van de markering (Mark, herstart, Capture), het wachten tot de VM 120 seconden draait en tot `TiWorker.exe` stilstaat, het weghalen als laatste voor de start van sysprep, de eindcontrole (`build-marker-left`, `rise-state-left`) en de echte haken voor de markering en de opstarttijd. Geen echte sysprep |
| `image/tests/Test-BuildVmInventory.vm.ps1` | de inventaris, onder meer dat de VM-agent en de extensies van Azure worden genegeerd en het account `rise-sysprep` niet |
| `image/tests/live/Live-UpdateWindows.vm.ps1` | alleen op de runner: een zoekopdracht van de echte Windows Update Agent zonder `-Apply` met een sessie die downloaden en installeren weigert; een geldige `RISE-WU`-regel (een telling of een foutcode); slaat zichzelf over zonder internet |
| `image/tests/live/Live-PrepareCapture.vm.ps1` | alleen op de runner, zonder sysprep: een meting als SYSTEM (een eenmalige taak die het meetscript draait, zoals Run Command) van een echt tijdelijk account met een taak als dat account (`cmd.exe` en `whoami`), met een opgeslagen wachtwoord, met S4U en met S4U zonder wachtwoord, met de echte providers, wachtlus en opruiming; de toets eist een verhoogd beheerderstoken en een account en taak die weggaan, en toont wat er met het profiel gebeurt (zie 'Wat de runner liet zien'); het plan als SYSTEM en als beheerder met de echte lezers; de fase Mark als plan met de echte lezers van het register voor de diagnose van een herstart; de Store-autoupdate, de RDP-waarde en de WinHTTP-proxy. De functies komen uit het script zelf |
| `image/tests/BuildPolicyHelpers.ps1` | de nagemaakte build-VM en de haken, gedeeld door de test en de live test |
| `image/tests/live/Live-BuildPolicy.vm.ps1` | alleen op de runner: bouwt de shell en het testpakket echt (csc), draait `Build-Policy.ps1 -Apply` met ConfigCI, laadt de uitkomst in **auditmodus** met CiTool en verwijdert hem, en laat `apply-profile.ps1` de boom lezen |
| `image/tests/live/Live-AvdAgentSigners.ps1` | alleen op de runner: de ondertekenaars van de AVD-agent en de boot loader uit hun MSI (zie hieronder) |

## De ondertekenaars van de AVD-agent en de boot loader

`Live-AvdAgentSigners.ps1` downloadt de twee MSI's van de links op Learn (*Add session hosts to a host pool*, gelezen op 22 december 2026: `https://go.microsoft.com/fwlink/?linkid=2310011` voor de agent en `https://go.microsoft.com/fwlink/?linkid=2311028` voor de boot loader), controleert de Authenticode-handtekening van elk MSI, pakt het uit met `msiexec /a` en laat ConfigCI de ondertekenaars van de bestanden lezen. Het logboek van de run toont per ondertekenaar de uitgever, de CA, het `CertRoot` van ConfigCI, de EKU's en de bestanden met hun originele naam en versie. Alles staat in een tijdelijke map die de toets verwijdert; er wordt niets in de repository opgeslagen. De waarden zijn de invoer voor `platform-signers.json`; een mens zet de status (zie `image/policy/appcontrol/README.md`).

Gemeten op de runner van GitHub (Windows Server 2025, build 26100, 22 december 2026):

| | Agent | Boot loader |
|---|---|---|
| Download | `res.cdn.office.net`, 22.806.528 bytes, SHA-256 `19AD51B5A13CE5BC62CBD0A1612C7E44244B20E4FC75634EF78B4457C02874A6` | `res.cdn.office.net`, 17.960.960 bytes, SHA-256 `2A29A36016553AA9F4C46A29014AACED76C57AA5055964C3D877BA01A88B30AA` |
| Handtekening van het MSI | geldig; *Microsoft Corporation*; CA *Microsoft Code Signing PCA 2024*; wortel *Microsoft Root Certificate Authority 2011* | geldig; *Microsoft Corporation*; CA *Microsoft Code Signing PCA 2011*; dezelfde wortel |
| Bestanden in het MSI | 714, waarvan 528 programma's, bibliotheken en scripts, onder `Microsoft RDInfra\RDAgent_1.0.16170.300\` | 375, waarvan 323 |
| Ondertekenaar van de bestanden (ConfigCI) | één: uitgever *Microsoft Windows*, CA *Windows Production PCA 2023*, `CertRoot` TBS `34EEC0CD7321C9C20309BEF31164D92B88E892341DE67FE2684D9E7FDA09C9E46B05498FB38E29B421E845FEB8C7A4CD`, 347 bestanden | één: uitgever *Microsoft Windows*, CA *Microsoft Windows Production PCA 2011*, `CertRoot` TBS `4E80BE107C860DE896384B3EFF50504DC2D76AC7151DF3102A4450637A032146`, 269 bestanden |
| Programma's met die ondertekenaar | 6, allemaal versie 1.0.16170.300: `AVDMigrateSessionHostTool.exe`, `BootloaderUpdater.exe`, `RDFirstPartyService.exe`, `StartRDAgentBootLoader.exe`, `WindowsUpdateExtension.exe`, `WVDAgentUrlTool.exe` | 1: `RDAgentBootLoader.exe` 1.0.11388.1600 |
| Keten van een voorbeeldprogramma (blad eerst) | `AVDMigrateSessionHostTool.exe`: *Microsoft Windows* > *Windows Production PCA 2023* > *Microsoft Root Certificate Authority 2010* | `RDAgentBootLoader.exe`: *Microsoft Windows* > *Microsoft Windows Production PCA 2011* > *Microsoft Root Certificate Authority 2010* |
| EKU's van het bladcertificaat | `1.3.6.1.4.1.311.10.3.6` (Windows System Component Verification) en `1.3.6.1.5.5.7.3.3` (Code Signing); de regel van ConfigCI bevat geen EKU | dezelfde twee |
| Zonder bruikbare handtekening (hash) | 105 bestanden, 420 hashregels (vier per bestand): 91 `.winmd` en 14 `.dll` (`aadrt.dll`, `System.Management.Automation.dll` en `IfxEvents.dll`, `IfxHealth.dll`, `IfxMetrics.dll` en `Tfx.dll` voor `x64`, `x86` en `arm64`) | geen |

- Het MSI zelf is door *Microsoft Corporation* ondertekend (de agent met de CA *Microsoft Code Signing PCA 2024*, de boot loader met *PCA 2011*), maar de bestanden erin door *Microsoft Windows*. Dat is een andere ondertekenaar dan die van de bestanden van de Azure Guest Agent (*Microsoft Corporation*, CA *Microsoft Code Signing PCA 2024*).
- **Afgeleid, niet gemeten met een auditrun.** In `DefaultWindows_Enforced.xml` op de runner (build 26100) staan in gebruikersmodus 20 ondertekenaars, onder meer `ID_SIGNER_WINDOWS_PRODUCTION_USER`: de bekende root `06` met de EKU `1.3.6.1.4.1.311.10.3.6`. Het bestand noemt de bekende root `06` ook `MincryptKnownRootMicrosoftProductRoot2010` (bij `ID_SIGNER_DCODEGEN`). De aanname is dat dit de root *Microsoft Root Certificate Authority 2010* is, waarin de ketens hierboven eindigen; dat volgt uit de naam en is niet getoetst. De twee voorbeeldprogramma's hebben de EKU op het blad. Klopt de aanname, dan staan ze al in de toegestane lijst van Windows en heeft de agent geen regel nodig in `platform-signers.json`. Alleen een auditrun met deze bestanden bevestigt het (proef 2).
- De 14 bibliotheken zonder handtekening kunnen geen ondertekenaarsregel krijgen. Worden ze geladen, dan vragen ze een hashregel. Die geldt voor deze versie van de agent: een nieuwe versie heeft andere hashes. `*.winmd` is metadata zonder code en `arm64` is voor een andere processor. Of ze worden geladen, laat de auditbouw zien.
- De paden in het MSI beginnen met `Microsoft RDInfra\RDAgent_<versie>\`. Op een VM staat de agent dan onder `C:\Program Files\Microsoft RDInfra\` (afgeleid van de indeling van het MSI, niet op een VM gezien).

De toets `Live-AvdAgentSigners.ps1` drukt ook de 20 toegestane ondertekenaars van het sjabloon af (regels die met `Sjabloon:` beginnen), zodat deze afleiding bij elke run met de runner te vergelijken is.

## Gemeten op de runner

De live toets `Live-BuildPolicy.vm.ps1` draaide op de runner van GitHub (Windows Server 2025, build 26100, 22 december 2026) met scratchmappen voor `C:\RISE`, `C:\RISE-build`, de shell en het testpakket:

- `Build-Shell.ps1 -Apply` bouwde `RiseShell.exe` met csc.
- `Build-Policy.ps1 -Apply` (modus `audit`) gaf: 10 RISE-bestanden op hash (scripts, modules, `probe.ps1` en `RiseShell.exe`), een toegestane lijst met 31 hashregels en 0 ondertekenaarsregels, een verbodslijst met 46 regels, drie `.cip`-bestanden (6304, 8072 en 964 bytes), 183 instellingen in `Registry.pol` van de computer en 61 in dat van de niet-beheerders, en een manifest met 9 bestanden.
- `CiTool --update-policy` accepteerde alle drie de `.cip`-bestanden in auditmodus. De toets verwijderde ze weer.
- `apply-profile.ps1` in plan-modus las dezelfde boom zonder fout of waarschuwing: de drie beleidsbestanden, de AppLocker-regels voor het startbestand, beide lagen van het lokale beleid (190 en 61 instellingen) en een firewallplan met 19 stappen.
- Het testpakket `rise-testapp` heeft geen eindpunten (0 firewallregels uit het pakket). De regels per eindpunt en programma zijn alleen in de gewone test gecontroleerd, niet op de runner.

Een lokale meting met ConfigCI (werkplek): `-ScriptFileNames` geeft voor een `.ps1` en een `.psm1` elk drie hashregels (`Authenticode SIP Sha256`, `Sha1`, `Sha256`).

## Wat het contract niet dekt

- **De aanroep met `-Apply`.** Zie hierboven: het sjabloon roept de stappen nu zonder `-Apply` aan.
- **`state\` en `logs\`.** `image/payload/README.md` zegt dat de build lege mappen `state\` en `logs\` klaarzet, met `logs\` alleen voor beheerders. `Lockdown.ps1` doet dat: het controleert dat `state\` leeg is, maakt `logs\` leeg of aan en zet er rechten op voor alleen SYSTEM en beheerders. Geen van de andere stappen doet het.
- **`C:\RISE\vendor\`.** De agent-MSI en de boot loader-MSI komen niet in deze ronde in het image: de test-VM wordt niet geregistreerd. Open punt voor de ronde waarin de registratie getest wordt.
- **Verwijderen van `C:\RISE-build`.** `config.json`, de scripts en de tussenbestanden staan daar tot de lockdown ze verwijdert. `Lockdown.ps1` doet dat als laatste actie (drie pogingen; een mislukking laat de build falen).
- **COM-objecten van pakketten.** De lijst met toegestane COM-objecten voor een aanvulling is leeg; een pakket met `comObjects` faalt.
- **Platformonderdelen.** Zolang `platform-signers.json` onopgeloste onderdelen heeft, kan alleen een auditbouw slagen. De eerste echte build is dus een auditbouw.
- **Niet gemeten op een echte build-VM:** de duur van de scan met ConfigCI (vooral bij een pakket met veel bestanden), de aanwezigheid van ConfigCI en de voorbeeldbeleiden van Windows op de Windows 11-image, en of de hashregels van de scripts (op de bytes met LF zoals ze uit GitHub komen) kloppen met wat PowerShell bij de controle berekent. Dat meten de proeven 2 en 3.
- **Beschrijfbare mappen onder Windows na de stap `policy`.** De scan loopt in `Build-Policy.ps1`. Een map die daarna ontstaat (bij de eerste start, door een extensie of door een stap na de lockdown) is geen uitzondering. De live toets `Live-AppLocker-Windows.ps1` meet dit op de runner; voor de VM zelf is er geen controle na de eerste start. `Get-RiseWritableWindowsFolders` kan dat doen; de runtime-eigenaar kan hem bij de eerste start aanroepen en een gevonden map melden.
- **`image/README.md`** noemt nog `applocker\base.xml` en `applocker\apps\<pack>.xml`; het contract van `image/payload/README.md` en deze stap is `applocker\applocker.json`.
- **De open punt 'De vorm van `policy\manifest.json`'** in `image/payload/README.md` is met dit bestand beantwoord. De eigenaar van `image/payload` kan het bijwerken.
