# App Control for Business: beleidsbestanden voor het examenimage

Hier staan de bronnen en de generators van de beleidsbestanden van App Control for Business (WDAC):

- een toegestane lijst (eerste basisbeleid),
- een verbodslijst (tweede basisbeleid),
- een aanvulling per pakket op de toegestane lijst.

De beleidsbestanden staan niet in de repository. De bouw maakt ze en compileert ze naar `.cip`. Op de VM staan ze onder `C:\RISE\policy\appcontrol\` (zie `image\README.md`).

Het ontwerp (besluiten 3, 4, 5 en 12, par. 6 en bijlage C) is leidend. De bronnen zijn Microsoft Learn en de onderzoeksnotitie i1.

## Bestanden

| Bestand | Wat het is |
| --- | --- |
| `RiseAppControlPolicy.psm1` | De generators, de toets op aanvullingen en de controle op de modus. Windows PowerShell 5.1 en PowerShell 7. |
| `block-list.json` | De programma's die App Control kunnen omzeilen, als verbodsregels op bestandsnaam. |
| `platform-signers.json` | De ondertekenaars van de platformonderdelen (Azure-agent, AVD-agent, extensies). Nu nog leeg: zie Open punten. |
| `..\..\payload\scripts\lib\RiseAppControl.psm1` | De module voor de VM: activeren (plan-modus) en de staat lezen voor de probe. |
| `..\applocker\` | De AppLocker-regels voor de studenten (eigen README). |

De XML wordt met `System.Xml` gemaakt en werkt overal. Alleen drie functies roepen de cmdlets van ConfigCI aan, in een kindproces van 64-bits Windows PowerShell 5.1: `ConvertTo-RiseCip`, `Get-RiseCiFileInventory` en `Test-RiseConfigCiAvailable`. Een werkplek heeft de module ConfigCI vaak niet. In de CI draaien de toetsen met ConfigCI echt.

Voorbeeldbeleiden van Windows (`C:\Windows\schemas\CodeIntegrity\ExamplePolicies\`) zijn het begin van de twee basisbeleiden. Ze staan niet in de repository en worden bij elke bouw gelezen. Alleen voor tests bestaat `-AllowSkeleton`: een klein, zelf geschreven skelet.

## De opties (bijlage C)

Een optie staat in het beleid als `Option`-element met de naam uit het schema `cipolicy.xsd`.

| Beleid | Aan | Nooit |
| --- | --- | --- |
| Toegestane lijst | 0 Enabled:UMCI, 4 Disabled:Flight Signing, 6 Enabled:Unsigned System Integrity Policy, 10 Enabled:Boot Audit On Failure, 12 Required:Enforce Store Applications, 16 Enabled:Update Policy No Reboot, 17 Enabled:Allow Supplemental Policies, 19 Enabled:Dynamic Code Security, 20 Enabled:Revoked Expired As Unsigned | 11, 13 Managed Installer, 14 Intelligent Security Graph, 18 Disabled:Runtime FilePath Rule Protection |
| Verbodslijst | 0, 4, 6, 19, 20 | 11 en 17 (niemand mag dit beleid aanvullen) |
| Aanvulling van een pakket | 6 | 13, 14, 18 en alles wat een aanvulling niet kent |

- Optie 11 (Disabled:Script Enforcement) mag er nooit in staan. Het voorbeeldbeleid AllowAll zet die optie wel. Dan verdwijnt Constrained Language Mode in stilte. De generator haalt de optie weg en vervangt alle opties van het sjabloon door de lijst hierboven.
- Optie 3 (Enabled:Audit Mode) staat alleen in de auditversie, met `-Audit`, en in beide basisbeleiden tegelijk. Een productiebouw mag optie 3 nergens hebben. `Test-RiseAppControlPolicyMode -RequireEnforced` weigert anders.
- De auditversie en de gehandhaafde versie hebben hetzelfde beleids-ID.

## Gebruik

```powershell
Import-Module .\image\policy\appcontrol\RiseAppControlPolicy.psm1

# Toegestane lijst: de RISE-scripts en de RISE-shell worden op hash toegestaan.
$allow = New-RiseAppControlAllowPolicy -OutputPath out\base-allow.xml -Audit -RiseFiles $riseFiles

# Verbodslijst.
$deny = New-RiseAppControlDenyPolicy -OutputPath out\base-deny.xml -Audit

# Een aanvulling per pakket. Geef de map van het pakket, of de bestanden, of een inventaris.
$pack = Get-Content image\packs\mijn-pakket\pack.json -Raw | ConvertFrom-Json
New-RisePackSupplemental -Pack $pack -BasePolicyId $allow.PolicyId `
    -OutputPath out\packs\mijn-pakket.xml -InstallDir $map

# Controleren en compileren.
Test-RiseAppControlPolicyMode -Path out\base-allow.xml, out\base-deny.xml -RequireEnforced
ConvertTo-RiseCip -XmlPath out\base-allow.xml -CipPath out\base-allow.cip
```

| Functie | Doel |
| --- | --- |
| `New-RiseAppControlAllowPolicy` | Toegestane lijst. `-Audit` voegt optie 3 toe. `-RiseFiles` (paden) of `-RiseFileInventory` geeft de RISE-bestanden. |
| `New-RiseAppControlDenyPolicy` | Verbodslijst met de regels uit `block-list.json` en het COM-verbod. |
| `New-RisePackSupplemental` | Aanvulling van een pakket. `-InstallDir`, `-Files` of `-Inventory`. |
| `Test-RiseAppControlSupplemental` | De toets op een aanvulling. Geeft `IsValid`, `Errors` en `Warnings`. Met `-ThrowOnError` een fout. De pakkettoets (andere eigenaar) kan deze functie gebruiken. |
| `Test-RiseAppControlPolicyMode` | Meldt `enforced` of `audit` per basisbeleid. |
| `ConvertTo-RiseCip` | `ConvertFrom-CIPolicy` voor een beleidsbestand. |
| `Get-RiseCiFileInventory` | Scant echte bestanden met `New-CIPolicy` en geeft een inventaris terug. |
| `Get-RiseAppControlPolicyId` | De vaste beleids-ID's (zie hieronder). |

### Beleids-ID's

De ID's zijn vast en komen uit een naam (SHA-1, versie 5): `rise-appcontrol/allow-base`, `rise-appcontrol/deny-base` en `rise-appcontrol/pack/<pakketnaam>`. De VM-module heeft dezelfde functie. Een test vergelijkt ze. Zo kent de VM het bestand `{id}.cip` zonder opzoeken. De ID's staan nergens als tekst in de repository.

### De inventaris

Een inventaris is een gewoon object. `Get-RiseCiFileInventory` maakt het uit echte bestanden. Een test of de bouw kan het ook zelf opbouwen (`New-RiseCiInventory`).

| Veld | Inhoud |
| --- | --- |
| `Hashes` | `Name`, `Hash` (hex, 40 of 64 tekens) en `Source` (pad binnen de scanmap). |
| `Signers` | `Name`, `RootType`, `RootValue`, `Publisher`, `Issuer`, `Ekus` en `Files` (`FileName`, `MinimumFileVersion`, `ProductName`, `Source`). Zonder `Files` is het een regel op de hele uitgever. |
| `Sources` | Alle bestanden die een regel hebben. De controle op startbestanden en kindprocessen gebruikt dit. |

De scan gebruikt een lege catroot. Dat scheelt minuten per aanroep. Een bestand dat alleen met een catalogus is ondertekend, krijgt daardoor hash-regels. Dat is strenger, niet losser. In de inventaris staat nooit een pad van de machine waarop gebouwd is.

## De verbodslijst

`block-list.json` bevat 46 bestanden van de pagina *applications-that-can-bypass-appcontrol* van Microsoft Learn (gelezen op 2026-12-21, bijgewerkt door Microsoft op 2026-05-13). Elk is een Deny-regel op de originele bestandsnaam voor alle versies (`0.0.0.0` tot `65535.65535.65535.65535`), alleen voor gebruikersmodus.

- Microsoft begrenst enkele regels op een oude versie (bijvoorbeeld BGInfo, de Intune-agent). Wij niet: elke versie is verboden. In het bestand staat een `note` bij die regels.
- `cmd.exe`, `powershell.exe` en `pwsh.exe` staan er bewust niet in. SYSTEM, Run Command en de extensies hebben ze nodig. Studenten worden daarvoor door AppLocker geweigerd. De bron weigert ze ook als iemand ze toevoegt.
- De bestandsnaam is de originele bestandsnaam uit de versie-informatie, niet de naam op schijf. De regels `.NET Host` en `.NET Core Host` zijn `dotnet.exe`.
- De lijst bevat geen eigen toevoegingen. MSBuild, mshta, bash, wsl, de dotnet-host en InstallUtil staan al in de lijst van Microsoft.
- Wat bewust ontbreekt, staat in `notInList` in het bestand.

## Platformonderdelen

`platform-signers.json` noemt de onderdelen die de toegestane lijst op ondertekenaar moet toestaan: de Azure-agent, de AVD-agent met de boot loader, en de handlers van VM-extensies. Een regel telt pas mee als `status` met `bevestigd` begint en `signer` is ingevuld. De ondertekenaar is een `name`, een `certRoot` (type `TBS` of `Wellknown`), een `publisher` en een lijst `files`. Een lege lijst geeft een regel op de hele uitgever: dat is bij de platformonderdelen toegestaan, omdat de agent zichzelf bijwerkt.

Alle zes onderdelen staan op `niet vastgesteld; proef 2 leest dit uit een test-VM`. De notities konden de ondertekenaars niet lezen. Zolang een onderdeel zo staat, weigert een gehandhaafde toegestane lijst (`-AllowUnresolvedPlatformSigners` is alleen voor tests). De eerste bouw is een auditbouw.

## Aanvulling per pakket

- Elke aanvulling hoort bij de toegestane lijst (`BasePolicyID`) en heeft een vast beleids-ID.
- De regels volgen de bestanden van het pakket: FilePublisher (uitgever, productnaam en bestandsnaam) waar het bestand is ondertekend, anders hash. Nooit een regel op de hele uitgever.
- Elke DLL van de applicatie krijgt een regel, want App Control beoordeelt elke geladen DLL. Scan dus de hele installatiemap.
- De startbestanden en de kindprocessen uit `pack.json` moeten een regel hebben. Zo niet, dan weigert de generator.
- COM alleen voor de objecten in `comObjects` van het pakket, en dan alleen als ze in de vaste lijst (`-AllowedComObjects`) staan.
- Een aanvulling kan alleen toestaan. Een Deny-regel in een aanvulling weigert de toets, omdat het effect niet is gedocumenteerd. Een COM-verbod in een aanvulling is alleen een waarschuwing: het werkt alleen in een basisbeleid.

`Test-RiseAppControlSupplemental` weigert een aanvulling met een van deze codes:

| Code | Reden |
| --- | --- |
| `optie-13`, `optie-14`, `optie-18` | Deze opties verzwakken de grens. |
| `optie-niet-toegestaan`, `optie-onbekend` | Een aanvulling kent alleen optie 6 (en 5). |
| `com-alles`, `com-onbekende-sleutel`, `com-niet-in-lijst`, `com-waarde` | COM voor alle objecten, of een object buiten de vaste lijst. |
| `pad-schrijfbaar` | Een pad buiten `Program Files`, met `..` of met een jokerteken aan het begin. |
| `hele-uitgever`, `uitgever-ontbreekt` | Een ondertekenaar zonder bestandsregel of zonder uitgever. |
| `regel-op-naam`, `allow-alles`, `regel-leeg`, `bestandsattribuut-zonder-naam`, `hash-ongeldig` | Een regel die meer toestaat dan een bestand. |
| `verboden-programma` | Een shell, scripthost of programma van de verbodslijst. |
| `kernel-scenario`, `deny-in-aanvulling`, `beleidsondertekenaar`, `appsettings` | Hoort niet in een aanvulling. |
| `geen-aanvulling`, `geen-basis-id`, `zelfde-id`, `verkeerde-basis`, `ref-onbekend`, `xml-ongeldig` | Het bestand is geen geldige aanvulling van de toegestane lijst. |

## Activeren op de VM

`RiseAppControl.psm1` kopieert in plan-modus niets en doet het met `-Apply`:

- `Enable-RiseAppControlBase -PolicyRoot C:\RISE\policy` kopieert `appcontrol\base-allow.cip` en `appcontrol\base-deny.cip` naar `C:\Windows\System32\CodeIntegrity\CiPolicies\Active\{id}.cip`.
- `Enable-RiseAppControlPack -Name <pakket> -PolicyRoot C:\RISE\policy` doet dat voor `appcontrol\packs\<pakket>.cip`.
- `Get-RiseAppControlState` leest `CiTool --list-policies -json` (met `-Runner` te vervangen) voor de probe. `Get-RiseAppControlBaseStatus` vat de twee basisbeleiden samen: aanwezig, actief, modus, handhaaft.

Learn beschrijft dit pad (kopiëren, herstarten). Of een nieuw beleid zonder herstart actief wordt, staat niet in de documentatie: zie Open punten.

## Tests

| Bestand | Wat |
| --- | --- |
| `image\tests\Test-AppControlPolicy.ps1` | Opties, verbodslijst, COM, ID's, determinisme, de toets op aanvullingen, schema `cipolicy.xsd`. Zonder ConfigCI. |
| `image\tests\Test-AppControlConfigCi.ps1` | Compileren en scannen met ConfigCI. Zonder ConfigCI staat er `SKIP: ConfigCI ontbreekt` en telt de toets als geslaagd. |
| `image\tests\Test-RiseAppControl.vm.ps1` | De module voor de VM in Windows PowerShell 5.1, met vervangende runners. |
| `image\tests\live\Live-AppControl-Audit.ps1` | Alleen op de runner van GitHub: laadt de beleidsbestanden in **auditmodus** met CiTool en verwijdert ze weer. Nooit lokaal. |

## Gemeten op de runner

De live toets `Live-AppControl-Audit.ps1` compileert de twee basisbeleiden (auditversie) en een aanvulling, laadt ze met `CiTool --update-policy` en verwijdert ze weer met `CiTool --remove-policy`. Gemeten op de runner van GitHub: Windows Server 2025 Datacenter, build 26100, 21 december 2026.

- De generators geven beleidsbestanden die `ConvertFrom-CIPolicy` compileert en die `CiTool` laadt. Het verwijderen slaagde voor alle drie.
- `CiTool --list-policies -json` geeft per beleid `PolicyID` (kleine letters, zonder accolades), `BasePolicyID`, `FriendlyName`, `Version`, `VersionString`, `IsSystemPolicy`, `IsSignedPolicy`, `IsOnDisk`, `IsEnforced`, `IsAuthorized` en `PolicyOptions`. `PolicyOptions` is een lijst met de namen van de opties, bijvoorbeeld `Enabled:Audit Mode`. Bij een aanvulling toont CiTool de opties van het basisbeleid (zonder optie 17).
- De toegestane lijst (met optie 16) en de aanvulling hadden direct `IsEnforced` en `IsAuthorized` op `true`. De verbodsbasis (zonder optie 16) had beide op `false`.
- Gebeurtenis 3099 (logboek `Microsoft-Windows-CodeIntegrity/Operational`) heeft de velden `PolicyNameBuffer`, `PolicyIdBuffer` (een versie), `PolicyGUID` (met accolades), `Status`, `Options` (hex), `PolicyHash` en `OptionsV2`. Direct na het laden stonden in de zes nieuwste gebeurtenissen alleen systeembeleiden, geen van de drie beleidsbestanden. Dat deze gebeurtenis voor beleid dat met CiTool is geladen nooit wordt geschreven, is niet vastgesteld. Voor de modus is `PolicyOptions` de bron.

## Open punten

Wat niet is vastgesteld, staat hier en is niet als feit in de code gezet.

1. **Platformonderdelen.** De ondertekenaars van de Azure-agent, de AVD-agent, de boot loader en de extensies zijn niet vastgesteld. Proef 2 leest ze uit een test-VM op basis van wat de auditbouw zou blokkeren.
2. **Activeren zonder herstart.** Learn beschrijft kopiëren naar `CiPolicies\Active` en herstarten, en `CiTool --update-policy` als methode. Dat een nieuw beleid daarmee zonder herstart actief wordt, is niet gedocumenteerd. De live toets laat zien wat er op de runner gebeurt (zie *Gemeten op de runner*): de toegestane lijst (met optie 16) en de aanvulling waren direct actief, de verbodsbasis (zonder optie 16) niet. Dat de herstart daarvoor nodig is en dat optie 16 het verschil maakt, is afgeleid uit één meting. Proef 2 en 16 meten het op een VM.
3. **COM-verbod naast AllKeys.** Het voorbeeldbeleid AllowAll heeft `AllKeys = true`. De verbodslijst laat dat staan en weigert de twee objecten van `scrrun.dll` (Scripting.FileSystemObject en Scripting.Dictionary) per provider. Of een verbod op één object wint van `AllKeys` in hetzelfde beleid, is niet gedocumenteerd. Proef 13 meet het.
4. **ProductName naast FileName.** Een FilePublisher-regel krijgt `FileName`, `MinimumFileVersion` en `ProductName` in één `FileAttrib`. Het schema staat dat toe en het compileert. Dat de voorwaarden samen gelden (EN), is afgeleid en niet gedocumenteerd. Gebruik `-NoProductName` als de proef iets anders laat zien.
5. **Modus van een geladen beleid.** CiTool toont `Is Currently Enforced`. Learn beschrijft dat als: het beleid is actief. Het zegt niet of de modus audit is (afgeleid). De modus komt uit `PolicyOptions` in de JSON van CiTool. Dat veld staat niet in Learn, maar het staat in de uitvoer op de runner (zie *Gemeten op de runner*). Een andere Windows-build kan het anders doen. Zonder `PolicyOptions` leest de module gebeurtenis 3099; zonder bron is de modus `unknown` en dat telt niet als gehandhaafd.
6. **Verbodslijst is niet volledig.** Microsoft verbiedt ook ruim vierhonderd bestanden met hashes (oude versies van `System.Management.Automation.dll`, `HVCIScan.exe`) en oude versies van `msxml3.dll`, `msxml6.dll` en `jscript9.dll`. Die staan hier niet. Ook `regsvr32.exe`, `rundll32.exe`, `regasm.exe`, `regsvcs.exe` en `bitsadmin.exe` zijn niet toegevoegd: ze zijn niet gemeten en een verbod kan Windows of de extensies breken. Een pakket mag ze niet toestaan (de toets weigert `regsvr32.exe` en `rundll32.exe`).
7. **Catalogus-ondertekende bestanden.** De scan van het pakket maakt hash-regels voor bestanden die alleen met een catalogus zijn ondertekend. Een update van zo'n bestand vraagt een nieuwe scan. Pakketten met een updater die aanstaat worden al geweigerd (`updatesDisabled`).
8. **Alleen gecompileerd, nog niet op een VM gemeten.** De tests compileren de beleidsbestanden met `ConvertFrom-CIPolicy` en valideren ze tegen `cipolicy.xsd`. Dat de beleidsbestanden op een VM doen wat het ontwerp wil, volgt pas uit proef 2, 3, 4 en 16.

## Verzoeken aan andere eigenaren

- **Runtime (first-boot, probe, shell, register):** de RISE-scripts mogen `Scripting.FileSystemObject` en `Scripting.Dictionary` niet gebruiken. Die objecten zijn apparaatbreed geweigerd. Gebruik `Enable-RiseAppControlBase`, `Enable-RiseAppControlPack`, `Get-RiseAppControlState` en `Get-RiseAppControlBaseStatus` met deze namen. Reken op een herstart na het activeren: de verbodsbasis was op de runner direct na het laden nog niet actief (afgeleid: pas na een herstart; zie *Gemeten op de runner*). `Get-RiseAppControlBaseStatus` meldt tot die tijd `Active = false`.
- **Windows-beleid (registry en services):** Microsoft raadt aan de service `WebClient` uit te zetten als de WebDAV-bestanden `davsvc.dll` en `webclnt.dll` worden geweigerd. Dat is een instelling voor de eigenaar van `image\policy\registry`.
- **Pakketten:** `pack.json` moet de kindprocessen noemen. Zonder regel in de aanvulling start een kindproces niet.
