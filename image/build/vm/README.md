# De stappen na de pakketten: shell, policy, firstboot, lockdown

Deze map heeft de scripts die op de build-VM draaien. `Install-Payload.ps1`, `Install-Packs.ps1` en `Inventory.ps1` horen bij de bouwketen (zie `image/build/README.md`). De vier scripts hieronder zijn de stappen die volgen op de pakketten, in deze volgorde (`image/build/post-pack-steps.json`):

| Stap | Script | Wat |
|---|---|---|
| `shell` | `Build-Shell.ps1` | compileert de RISE-shell naar `C:\Program Files\RISE\Shell\RiseShell.exe` |
| `policy` | `Build-Policy.ps1` | bouwt `C:\RISE\policy\` zoals de eerste start het verwacht |
| `firstboot` | `Install-FirstBoot.ps1` | registreert de taak `RISE First Boot` |
| `lockdown` | `Lockdown.ps1` | haalt apps weg, deinstalleert OneDrive, zet WebClient en enkele onderdelen uit, neemt iedereen behalve beheerders het recht af om af te sluiten, ruimt op, verwijdert `C:\RISE-build` en schrijft `C:\RISE\state\lockdown.json` (zie `image/policy/lockdown.md`) |

Alles is Windows PowerShell 5.1 en alleen ASCII. Zonder `-Apply` is elk script een plan: het leest en controleert, schrijft op wat het zou doen en wijzigt niets. Een fout geeft afsluitcode 1 en een korte regel `FOUT: <code>: <uitleg>`.

## Let op: Image Builder roept de stappen zonder -Apply aan

Het sjabloon (`image/bicep/image-template.bicep`) maakt van elke stap een PowerShell-stap met `scriptUri`. Image Builder kent voor zo'n stap geen argumenten, dus de stappen draaien nu als plan en doen niets. Dat is een gat in het contract. Het sjabloon hoort de stappen op dezelfde manier aan te roepen als `install-payload`: een stap `File` die het script op een vast pad zet, en een stap `PowerShell` met `inline` die het met `-Apply` aanroept. Voorstel voor `postPackCustomizers` (de naam van een stap is `step.name`):

```text
{ type: 'File', name: 'file-<naam>', sourceUri: step.scriptUri, sha256Checksum: step.sha256Checksum, destination: 'C:\\Windows\\Temp\\rise-step-<naam>.ps1' }
{ type: 'PowerShell', name: '<naam>', runElevated: true, runAsSystem: true,
  inline: [ '$ErrorActionPreference = ''Stop''', '& ''C:\\Windows\\Temp\\rise-step-<naam>.ps1'' -Apply' ] }
```

Dat is een wijziging van de eigenaar van `image/bicep` en `ImageBuild.Lib.ps1`. Tot dan bouwt een echte build geen beleid; de eerste start faalt dan met `appcontrol` (zie `image/payload/README.md`).

De lockdown dekt zich daartegen in: zonder `-Apply` en zonder `-Plan` voert `Lockdown.ps1` uit zodra `C:\RISE-build\policy\lockdown.json` bestaat en er geen `-DataPath` is. Het voorstel hierboven werkt dus ook: de lockdown kent `-Apply` en de automodus. Voor `shell`, `policy` en `firstboot` geldt dat niet.

## Build-Shell.ps1

`Build-Shell.ps1 [-Apply] [-BuildRoot C:\RISE-build] [-OutputDirectory <map>]` roept `C:\RISE-build\shell\build-shell.ps1` aan (met `-Apply` en `-OutputDirectory` als die zijn opgegeven). Met `-Apply` geeft het een object terug met `Path` en `Sha256` van `RiseShell.exe` en controleert het dat het bestand bestaat en de hash een SHA-256 is. `Build-Policy.ps1` berekent de hash zelf opnieuw uit het bestand.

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

## De configuratie op de VM

De configuratie komt niet vanzelf op de VM. `New-ImageManifest` neemt hem op als `C:\RISE-build\config.json` (klasse `build`) als de aanroeper `-ConfigSource` meegeeft; `Invoke-ImageBuild.ps1` geeft de gekozen configuratie mee. `image-config.schema.json` heeft een sectie `appControl` met `mode` (`audit` of `enforced`). Zonder die sectie is de modus `audit`. In `rise-test.json` staat `audit`.

## Tests

| Bestand | Wat |
|---|---|
| `image/tests/Test-BuildPolicy.vm.ps1` | `Build-Policy.ps1` met de echte generators en bronnen in een tijdelijke map, voor beide modi en voor de fouten; de firewallregels; de scan van de map Windows (met een nep-scan: een nieuwe map wordt een uitzondering, een gedekte map niet); het contract met `apply-profile.ps1` (plan-modus); de stappen na de pakketten (bestaan, ASCII, Windows PowerShell 5.1); `Build-Shell.ps1`, `Install-FirstBoot.ps1` en de weigering van `Lockdown.ps1` buiten een build-VM. ConfigCI is niet nodig: een nep-compiler en een nep-scan vervangen hem. De lockdown heeft eigen tests (`Test-Lockdown.vm.ps1`, `Test-LockdownData.ps1`, `live/Live-Lockdown-Inventory.vm.ps1`). |
| `image/tests/Test-Manifest.ps1` | onder meer de regel voor `config.json` in het manifest |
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
