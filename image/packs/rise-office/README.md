# Pakket rise-office: Microsoft 365 Apps (Word, Excel en PowerPoint)

Dit pakket zet Microsoft 365 Apps for enterprise op het examenimage, zonder OneDrive, Teams, Outlook, Publisher, Access, OneNote en Skype for Business, met de updates uit en met gedeelde computeractivering. Het hoort bij besluit 8 van het ontwerp ('Office als pakket met de cloud uit'). De vaste beleidsinstellingen van Office staan niet in dit pakket maar in `image/policy/registry/office.json` en `office-machine.json`.

Alles wat hieronder staat heeft een status. **[BRON]** is gelezen op Microsoft Learn (met pagina en datum van bijwerken), **[AFGELEID]** is afgeleid uit documentatie of uit de code van deze repository, **NIET GEMETEN** is niet op een echte VM gezien. Er is bewust geen Office op de ontwikkelcomputer geinstalleerd om de lijst uit te meten (de schijf is klein): wat de installatie op de VM neerzet, is dus uit documentatie afgeleid en de eerste bouw meet het.

## Bestanden

| Bestand | Wat |
|---|---|
| `pack.json` | de beschrijving (schema `image/schemas/pack.schema.json`): de ODT met controlesom, de drie startbestanden, de eindpunten, de licentie en `declares` |
| `configuration.xml` | de configuratie van de Office Deployment Tool (ODT) |
| `install.ps1` | draait als beheerder op de build-VM (Windows PowerShell 5.1, hoogstens 90 minuten): controleert, pakt de ODT uit, installeert, controleert het resultaat en schrijft de versie in de uitvoer. `-Plan` toetst alleen |
| `smoketest.ps1` | rooktest als beheerder op een VM met het pakket; de build draait hem niet |

## Wat het pakket installeert en wat niet

| Onderdeel | Keuze | Status |
|---|---|---|
| Product | `O365ProPlusRetail` (Microsoft 365 Apps for enterprise), 64 bit | [BRON] Learn, *Configuration options for the Office Deployment Tool* (2026-09-29): het product-ID staat in de voorbeelden. 64 bit: 'The Office team recommends using 64-bit install' (Learn, *install-office-on-wvd-master-image*, 2025-06-21) |
| Blijft | Word, Excel, PowerPoint | |
| Uitgesloten (`ExcludeApp`) | Access, Groove (OneDrive for Business), Lync (Skype for Business), OneDrive, OneNote, Outlook, OutlookForWindows (nieuwe Outlook), Publisher, Teams | [BRON] dezelfde pagina: dit zijn alle toegestane ID's behalve Word, Excel en PowerPoint. Er is **geen** ExcludeApp voor Bing: dat ID bestaat niet |
| Updates | `<Updates Enabled="FALSE" />` | [BRON] zelfde pagina. De student kan dan nog wel 'Nu bijwerken' kiezen onder Bestand > Account: `office-machine.json` verbergt die knop (`hideenabledisableupdates`, Learn *install-office-on-wvd-master-image*, 2025-06-21) [BRON] |
| Weergave | `Display Level="None" AcceptEULA="TRUE"`: geen scherm en geen licentievoorwaarden voor de student | [BRON] zelfde pagina |
| Talen | `en-us` en `nl-nl` (de eerste bepaalt de taal van de schil: Engels, zoals Windows op het image) | keuze van deze repository; een school past ze aan in `configuration.xml` |
| Bron | de Office-CDN (`officecdn.microsoft.com`) vanaf de build-VM; geen `SourcePath` | [BRON] Learn: zonder `SourcePath` gebruikt de ODT de CDN. De toets in `install.ps1` weigert een andere bron |

`install.ps1` weigert de bouw met de reden als de configuratie niet klopt (een uitsluiting ontbreekt, Word is uitgesloten, updates staan aan, `SharedComputerLicensing` is niet 1, er is een andere bron). Die toets draait **voor** de download, zodat een fout de build niet na een uur stopt. Na de installatie controleert het dat Word, Excel en PowerPoint er staan, dat niets van de uitgesloten onderdelen is verschenen (Outlook, OneNote, Access, Publisher, Lync, Groove en OneDrive onder Program Files) en dat `HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration` `SharedComputerLicensing` op 1 heeft.

## Kanaal en versie: kanaal, geen vaste versie

`Channel="MonthlyEnterprise"` en **geen** `Version`. Redenen:

1. Het image wordt elke maand opnieuw gebouwd, met de updates van Windows en van Office (ontwerp, besluit over onderhoud). Het Monthly Enterprise Channel staat in het standaardvoorbeeld van Learn (*Configuration options*) en in het voorbeeld voor Azure Virtual Desktop (*install-office-on-wvd-master-image*, 2025-06-21) [BRON]; dat het per maand een update krijgt, volgt uit zijn naam en uit de overzichtspagina van de updatekanalen, die niet opnieuw is gelezen [AFGELEID].
2. Een vaste `Version` werkt alleen zolang die build nog op de CDN staat [AFGELEID: Learn noemt geen bewaartermijn]. Een bouw die ineens niet meer slaagt omdat de versie weg is, is erger dan een versie die elke maand meeschuift. Updates staan op de VM uit, dus de versie ligt per image vast.
3. De aanvulling van applicatiecontrole wordt bij elke bouw opnieuw gemaakt uit de bestanden die er staan (zie hieronder). Een andere versie breekt dus geen regel.

**Vastleggen.** De installatie schrijft een regel `RISE-OFFICE odt=<bestand> word=<versie van WINWORD.EXE> VersionToReport=<...> Platform=... ProductReleaseIds=... SharedComputerLicensing=1` in de uitvoer van de stap (`  | RISE-OFFICE ...` in het logboek van de build). Op de VM staat de versie in `HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration` (`VersionToReport`) en onder Bestand > Account. De pakketversie in `pack.json` (`1.0.0`) is de versie van de beschrijving, niet van Office. De namen van de waarden in die registersleutel zijn [AFGELEID] (alleen `SharedComputerLicensing` staat op Learn); `install.ps1` leest ze uit een vaste lijst en faalt alleen op `SharedComputerLicensing`.

**Vastzetten (voor wie dat wil).** Zet in `configuration.xml` `Version="16.0.<getal>.<getal>"` naast het kanaal (Learn: bij een `Version` hoort het `Channel`). `Test-OfficeConfiguration` in `install.ps1` controleert de vorm. Is de versie niet meer op de CDN, dan stopt de bouw met een fout van `setup.exe`.

## Licentie: per gebruiker, met gedeelde computeractivering

`pack.json` zegt `license.kind` `user` en `configuration.xml` zet `<Property Name="SharedComputerLicensing" Value="1" />`.

- [BRON] Learn, *Overview of shared computer activation for Microsoft 365 Apps* (2026-11-30): 'Normally, users can install and activate Microsoft 365 Apps only on a limited number of devices, such as 5 PCs. Using Microsoft 365 Apps with shared computer activation enabled doesn't count against that limit.' De ODT-eigenschap is `SharedComputerLicensing` = 1 (ook op de pagina *Configuration options*), het register is `HKLM\SOFTWARE\Microsoft\Office\ClickToRun\Configuration` (REG_SZ).
- [AFGELEID] Een examen-VM is wegwerp: elke nieuwe VM is een nieuw apparaat. Zonder gedeelde activering verbruikt elke VM een van de vijf activeringen van de student; de zesde VM zou 'te veel apparaten' geven. Learn zegt dit niet over wegwerp-VM's; het volgt uit de zin hierboven.
- [BRON] Welke abonnementen: elk plan met Microsoft 365 Apps for enterprise (bijvoorbeeld Office 365 E3 of Microsoft 365 E5), de onderwijsplannen die Microsoft 365 Apps for enterprise bevatten (Office 365 A3, Microsoft 365 A5) en Microsoft 365 Business Premium. **Niet** de andere zakelijke plannen (Business Standard), en niet Mac. Een school moet dus controleren dat de studenten zo'n abonnement hebben. Heeft een student een plan zonder gedeelde activering, dan werkt dit pakket niet voor hem; een licentie per apparaat (EES) is dan een andere keuze (`office.licensing` `device` heeft nog geen effect in de bouw).
- [BRON] De aanmelding: de student meldt zich aan met zijn eigen account en Office haalt een licentietoken op bij de Office Licensing Service. 'In some cases, Microsoft 365 Apps prompts the user to provide the information', bijvoorbeeld het dialoogvenster Activate Office (zelfde pagina).
- [AFGELEID] Het profiel van de student is tijdelijk, dus de token is na het examen weg en elke eerste start van Word haalt een nieuwe op. `SCLCacheOverride` (token elders bewaren) is niet gezet.

## De Office Deployment Tool: pinnen en bijwerken

| Wat | Waarde |
|---|---|
| Bestand | `officedeploymenttool_20527-20150.exe` (zelfuitpakkend, bevat `setup.exe` en een voorbeeldconfiguratie) |
| Versie en datum | 16.0.20527.20150, gepubliceerd 17 november 2026 |
| Bron | Microsoft Download Center, https://www.microsoft.com/en-us/download/details.aspx?id=49117 (het vaste adres van Learn: https://go.microsoft.com/fwlink/p/?LinkID=626065, dat naar die pagina gaat); het directe adres met de versie in de bestandsnaam staat in `pack.json` |
| SHA-256 | `28bc762075c758b5ef841fe94487565168deeed59f78ded5d5dfdfb08a9e827a` |
| Handtekening | geldig, `CN=Microsoft Corporation` [GEMETEN op 28 december 2026 met `Get-AuthenticodeSignature`] |

Microsoft publiceert geen SHA-256 van de ODT (de Download Center-pagina noemt er geen) [AFGELEID uit de pagina]. De controlesom in `pack.json` is dus de som van het bestand dat op 28 december 2026 van het adres in `pack.json` is gehaald, met een geldige handtekening van Microsoft Corporation. `Install-Packs.ps1` haalt het op en stopt de bouw als de som niet klopt; `install.ps1` controleert som en handtekening nog eens, ook van de uitgepakte `setup.exe`.

**Bijwerken (een school of de maandelijkse bouw):**

1. Lees het directe adres en de versie op de Download Center-pagina (de nieuwste versie staat ook in *Release history for Office Deployment Tool*, Learn `officeupdates/odt-release-history`).
2. Haal het bestand op, controleer `Get-AuthenticodeSignature` (Status `Valid`, `Microsoft Corporation`) en bereken `Get-FileHash -Algorithm SHA256`.
3. Pas in `pack.json` bij `files` de `name`, `url` en `sha256` aan. Er is verder niets te wijzigen: `install.ps1` zoekt het enige bestand `officedeploymenttool_<nummer>-<nummer>.exe` in `pack.json`.
4. `pwsh image/tools/Test-Pack.ps1 -Path image/packs/rise-office` en `Test-OfficePack.vm.ps1` draaien.

NIET GEMETEN: de schakelaars van de zelfuitpakker. `install.ps1` gebruikt `/quiet /extract:<map>` (algemeen bekend voor deze uitpakker; Learn noemt alleen 'run the self-extracting executable'). Lokaal is wel gemeten dat het bestand om verhoging vraagt ('The requested operation requires elevation'), wat op de build-VM klopt (beheerder). Pakt het niet uit binnen 180 seconden, dan stopt `install.ps1` het proces en de bouw met de reden, in plaats van een uur te hangen.

## Wat de installatie neerzet: `declares`

`Install-Packs.ps1` legt voor en na de installatie vast welke diensten, geplande taken, opstartsleutels, lokale gebruikers, firewallregels, drivers, WMI-abonnementen en programma's buiten Program Files er zijn. Alles wat erbij komt en niet in `declares` staat, laat de build mislukken. **De uitvoer noemt alle ongenoemde wijzigingen in een keer** (`FOUT: Ongenoemde wijziging in <categorie>: toegevoegd <tekst> (voor: ...)` per stuk, daarna een samenvatting): `Compare-RiseInventory` loopt over alle categorieen en `Install-Packs.ps1` schrijft elke melding voordat het stopt. Een mislukte bouw geeft dus de hele lijst die nog ontbreekt.

| Wat | Genoemd | Herkomst |
|---|---|---|
| Dienst | `ClickToRunSvc` (Microsoft Office ClickToRun Service, `OfficeClickToRun.exe` onder `C:\Program Files\Common Files\Microsoft Shared\ClickToRun`) | [AFGELEID] Microsoft Q&A (Learn Answers) *What exactly does OfficeClickToRun.exe do?*; geen documentatiepagina |
| Taak | `\Microsoft\Office\Office Automatic Updates 2.0` | [BRON] Learn, *Overview of the update process for Microsoft 365 Apps*: 'When you install Microsoft 365 Apps, a scheduled task called Office Automatic Updates 2.0 is created' (Task Scheduler Library > Microsoft > Office) |
| Taken | `\Microsoft\Office\Office Feature Updates` en `Office Feature Updates Logon` | [AFGELEID] Microsoft Q&A *Microsoft Office SDX Helper*: de taak Office Feature Updates start `SDXHelper.exe` in de gebruikerscontext (voor de pakketten van verbonden ervaringen). De naam met `Logon` is uit het gewone patroon afgeleid |
| Taken | `\Microsoft\Office\Office ClickToRun Service Monitor`, `OfficeTelemetryAgentFallBack2016` en `OfficeTelemetryAgentLogOn2016` | [AFGELEID] uit wat een gewone installatie van Microsoft 365 Apps in Taakplanner zet; niet in een Learn-pagina gevonden. NIET GEMETEN |
| Programma onder ProgramData | `C:\ProgramData\Microsoft\ClickToRun\{9AC08E99-230B-47e8-9721-4577B7F124EA}\integrator.exe` | [GEMETEN door de eigenaar van het beleid op een Microsoft 365-installatie, versie 16.0.20729: zo staat het in `image/policy/public-guids.txt`; ook genoemd in openbare bestandsdatabases]. Of het GUID bij elke installatie gelijk is, is niet bewezen; het is het standaard pakket-ID van de ODT (eigenschap `PACKAGEGUID`, Learn *Configuration options*) [BRON]. Een ander pad meldt de bouw als nieuw programma |

Er is bewust **niets** genoemd voor opstartsleutels, firewallregels, drivers en lokale gebruikers: er is geen bron die ze noemt. Verschijnt er toch iets, dan staat het in de foutlijst van de eerste bouw (NIET GEMETEN).

**Grens van het mechanisme.** In de categorie 'programma's buiten Program Files' telt de inventaris elk bestand met de extensie `.exe`, `.scr`, `.com`, `.bat`, `.cmd`, `.ps1`, `.vbs`, `.js`, `.wsf`, `.hta`, `.msi` of `.msp` onder `C:\ProgramData` en onder de mappen Public en Default van `C:\Users` (met alles eronder), en de bestanden die direct in `C:\`, `C:\Windows`, `System32` en `SysWOW64` staan. `declares.executables` kan alleen het exacte pad van een `.exe` onder `C:\ProgramData` noemen (hoogstens vijf). Zet Click-to-Run daar een ander type bestand neer, of meer dan vijf programma's, dan kan het pakket de build niet halen zonder een wijziging van schema en inventaris (bestanden van een andere eigenaar: `image/schemas`, `image/build/vm`). Dat is een risico voor de eerste bouw, geen vaststelling.

## Applicatiecontrole en AppLocker

**Startbestanden voor het profiel** (`startFiles`; het profiel noemt de id's in `apps`):

| id | Bestand |
|---|---|
| `office-word` | `C:\Program Files\Microsoft Office\root\Office16\WINWORD.EXE` |
| `office-excel` | `C:\Program Files\Microsoft Office\root\Office16\EXCEL.EXE` |
| `office-powerpoint` | `C:\Program Files\Microsoft Office\root\Office16\POWERPNT.EXE` |

De ID's hebben het voorvoegsel `office-` zodat ze nooit botsen met een ander pakket. Het pad `root\Office16\` is [AFGELEID] uit de gewone indeling van Click-to-Run; NIET GEMETEN (de rooktest en de bouw controleren dat de drie bestanden er staan).

**`canExecuteCode` is false.** Word, Excel en PowerPoint kunnen code uitvoeren als macro's aanstaan. Dat staat uit: VBA uit (`vbaoff`), alle invoegtoepassingen uit, geen vertrouwde locaties en documenten, macro's uit internetbestanden altijd geblokkeerd (`office.json`). Het veld `canExecuteCode` van het pakket zou striktere regels voor kindprocessen en eindpunten afdwingen (alleen de licentieserver, een vast adres), en die kan Office niet halen (de licentie heeft meer hosts nodig); daarom staat de bescherming in het beleid en in de applicatiecontrole. De applicatiecontrole is de enige maatregel die zeker is: wat Office start, moet een regel hebben.

**Kindprocessen (`children`): leeg.** Het ontwerp zegt 'alleen wat Office zelf als student start' en er is geen meting. Zonder regel start een kindproces niet (AppLocker en App Control). Kandidaten die uit praktijk bekend zijn en die de eerste auditbouw kan tonen, staan hier NIET: `SDXHelper.exe` (taak Office Feature Updates, voor verbonden ervaringen: hoort geblokkeerd te blijven), `msoia.exe`, `MSOADFSB.EXE` (aanmelding via AD FS), `AppVLP.exe` (bestandskoppelingen), `Microsoft.Mashup.Container*.exe` (Power Query in Excel) en `MSOSYNC.EXE` (Upload Center, voor OneDrive en SharePoint: hoort geblokkeerd te blijven). Een kindproces komt er pas bij na een 8004 van AppLocker (of 3077) in de auditbouw, met de naam, het bewijs dat een student het nodig heeft en een tweede lezer.

**De aanvulling op de toegestane lijst** (`Build-Policy.ps1`, stap 5): `New-RisePackSupplemental` scant `C:\Program Files\Microsoft Office` met `New-CIPolicy -Level FilePublisher -Fallback Hash -UserPEs` en maakt regels op uitgever, bestandsnaam en minimumversie voor ondertekende bestanden en op hash voor de rest, nooit voor de hele uitgever [BRON: de generator in `image/policy/appcontrol`, zie daar *Aanvulling per pakket*].

- *De virtuele bestandssysteemmap van Click-to-Run* (`root\VFS\...`) ligt gewoon onder `C:\Program Files\Microsoft Office` en wordt dus gescand. Een regel op uitgever, naam en versie of op hash hangt niet van het pad af, dus het maakt niet uit onder welk (virtueel) pad Office het bestand laadt [AFGELEID]. NIET GEMETEN: welke paden Code Integrity in een 3076 of 3077 noemt.
- *Bestanden buiten die map.* De Click-to-Run-client (de dienst en de virtualisatiebibliotheken die elk Office-proces laadt) staat onder `C:\Program Files\Common Files\Microsoft Shared\ClickToRun` [AFGELEID uit het pad van `OfficeClickToRun.exe`, zie hierboven]. De scan van `installDir` mist ze, en App Control beoordeelt elke geladen DLL. Daarom bestaat `image/policy/appcontrol/pack-companions.json`: een korte lijst met mappen buiten `installDir` (alleen onder Program Files, geen jokerteken, minstens twee niveaus diep) die `New-RisePackSupplemental` meescant. Voor `rise-office` staat daar alleen die ene map. Staat de map er niet, dan slaat de generator haar over (het resultaat zegt `Present = false`). `C:\ProgramData\Microsoft\ClickToRun` staat er bewust niet in: `integrator.exe` draait bij installeren en bijwerken, niet in een sessie van een student [AFGELEID]. Een bestand uit een begeleidende map kan nooit een startbestand of kindproces van het pakket dekken (de bronnen krijgen een voorvoegsel).
- *Grootte.* Een regel per unieke combinatie van bestandsnaam, productnaam en minimumversie bij ondertekende bestanden, en een hashregel per bestand dat niet met een eigen handtekening is ondertekend. Voor Word, Excel en PowerPoint is dat [AFGELEID, NIET GEMETEN] naar schatting enkele duizenden regels en enkele honderden kilobytes. Learn noemt geen grens voor de grootte van een beleid die hier raakt; de eerste bouw meet de grootte van `C:\RISE\policy\appcontrol\packs\rise-office.cip` en de tijd van de scan (`Build-Policy.ps1` schrijft per pakket nog geen aantallen in het logboek: een regel met `HashRules`, `SignerRules` en `Companions` uit het resultaat van `New-RisePackSupplemental` zou dat tonen; dat bestand is van de eigenaar van de bouw).
- *Wat de regels niet doen.* Een regel op uitgever en bestandsnaam staat dat bestand overal toe, ook als een student er een kopie van maakt in een map waar hij schrijft. Het zijn Microsoft-bestanden met een handtekening; AppLocker blokkeert de kopie voor de student (de standaardregel laat alleen de Windows-map en de paden van het profiel toe).

## Firewall: eindpunten

`pack.json` noemt 11 eindpunten. `Build-Policy.ps1` maakt er per eindpunt en per startbestand een regel van (11 x 3 = 33 regels, `rise-pack-rise-office-<eindpunt>-<programma>`), gebonden aan het programma. De namen worden bij de eerste start omgezet naar IP-adressen terwijl de firewall nog open is; een naam die niet oplost, stopt de eerste start (fail-closed).

| Host | Poort | Waarvoor | Bron |
|---|---|---|---|
| `activation.sls.microsoft.com` | 443 | activering | [BRON] eindpunt 83, *Microsoft 365 URLs and IP address ranges* (webservice `endpoints.office.com`, versie 2026113000, gelezen op 28 december 2026) |
| `officeclient.microsoft.com`, `office15client.microsoft.com` | 443 | clientconfiguratie van de licentiedienst | [BRON] eindpunt 86, zelfde bron |
| `login.microsoftonline.com` | 443 | aanmelden met een Entra-account | [BRON] eindpunt 56, zelfde bron |
| `crl.microsoft.com` | 80, 443 | controle op ingetrokken certificaten | [BRON] eindpunt 84, zelfde bron |
| `mscrl.microsoft.com`, `oneocsp.microsoft.com`, `www.microsoft.com`, `crl3.digicert.com`, `crl4.digicert.com`, `ocsp.digicert.com` | 80 | idem (lijsten en OCSP) | [BRON] eindpunt 125, zelfde bron; de poort is hier 80 omdat die hosts op poort 80 werken [AFGELEID] |

Wat er **niet** in staat, met reden: OneDrive, SharePoint, `*.officeapps.live.com`, `*.online.office.com`, `*.office.com`, `*.cloud.microsoft` (verbonden ervaringen en Copilot; het ontwerp houdt ze dicht), de telemetriehosts (eindpunt 69), Bing, en `officecdn.microsoft.com` en `otelrules.azureedge.net` (eindpunt 92: alleen de build-VM installeert en werkt bij). `*.msauth.net` en `*.msftauth.net` (de bestanden van het aanmeldvenster) kunnen niet: een eindpunt mag geen jokerteken hebben, en een interactief aanmeldvenster is hier niet het doel (de aanmelding hoort stil te gaan, via Entra-SSO). De kleinste lijst die werkt, is **niet vastgesteld** (Microsoft publiceert geen lijst alleen voor activering; ontwerp, proef 6): dit is de lijst uit de eindpunten die Microsoft als 'Required' markeert en die bij activering en aanmelding horen. De eerste bouw met een echte aanmelding toont met events 5157 van de firewall welke hosts Office echt gebruikt; wat er niet bij zit, kan eruit.

**Lees dit eerst.** De firewall van de VM werkt op IP-adressen, niet op hostnamen. De hosts hierboven delen adressen met andere Microsoft-diensten (Akamai, Azure Front Door en andere gedeelde frontends). Een regel voor `www.microsoft.com` of `activation.sls.microsoft.com` kan dus ook adressen openen die bij een andere dienst horen, en dat kunnen in het ergste geval adressen zijn waarachter SharePoint of OneDrive draait. **De echte grens per host is de FQDN-regel van de netwerkbeheerder en het beleid van Office zelf** (verbonden ervaringen uit, cloudlocaties verborgen). De regels van de VM zijn een tweede laag, geen vervanging. NIET GEMETEN: of een van deze hosts een adres deelt met een host die dicht hoort te blijven (de aanvalstest van de eigenaar van de payload meet SharePoint en OneDrive vanuit het image: `net-onedrive` en `net-sharepoint`).

De aanmelding zelf loopt in Windows (de aanmeldbroker), niet in `winword.exe`. Dat verkeer valt niet onder de regels van dit pakket (die zijn aan de drie programma's gebonden). Of de aanmelding in de sessie van een student onder de dichte firewall slaagt, is NIET GEMETEN: het hangt af van welk proces `login.microsoftonline.com` aanroept en onder welk account. Slaagt de stille aanmelding (Entra-SSO van de AVD-sessie) niet, dan toont Word het dialoogvenster Activate Office en kan de student zich niet aanmelden. Dat is de belangrijkste vraag voor proef 6.

## Beleid van Office

Beoordeeld voor een examen (bestanden `image/policy/registry/office.json`, scope `nonadmin` = alleen studenten, en `office-machine.json`, scope `machine`):

| Onderwerp | Stand | Status |
|---|---|---|
| Verbonden ervaringen (hoofdschakelaar), analyseren van inhoud, online inhoud (sjablonen, afbeeldingen), optionele ervaringen | alle vier uit (`disconnectedstate`, `usercontentdisabled`, `downloadcontentdisabled`, `controllerconnectedservicesenabled` = 2) | [BRON] Learn, *manage-privacy-controls* (2026-12-17): namen en waarden (1 = aan, 2 = uit). De hoofdschakelaar zet ook online opslag, co-authoring en Copilot uit; de licentiedienst blijft werken. `controllerconnectedservicesenabled` is nieuw in deze beoordeling |
| Diagnosegegevens | `sendtelemetry` 3 (Neither) | [BRON] zelfde pagina; nieuw. Verplichte servicegegevens blijven gaan; het netwerk blokkeert de telemetriehosts |
| Cloudlocaties, OneDrive, SharePoint | `onlinestorage` 233 (alle cloudlocaties verborgen, 'Deze pc' blijft), `skydrivesigninoption` 0, `disableboottoofficestart` 1 | ADMX-kopie [ANECDOTE]; een getypte https-link naar SharePoint werkt daarna nog: het netwerk is de grens |
| Aanmelden | alleen organisatieaccount (`signinoptions` 2) | ADMX-kopie [ANECDOTE] |
| Copilot en AI, Microsoft Search en Insights | uit door de hoofdschakelaar; de apps `Microsoft.Copilot` en `Microsoft.MicrosoftOfficeHub` zijn uit Windows verwijderd | [BRON] Learn: bij uit 'Copilot features won't be available' |
| Macro's en VBA | VBA uit per gebruiker en per computer (`vbaoff`), geen vertrouwde locaties, geen vertrouwde documenten, macro's uit internetbestanden altijd geblokkeerd, alle invoegtoepassingen uit | ADMX-kopie [ANECDOTE]. `vbaoff` staat op twee plaatsen omdat twee kopieen van de ADMX elkaar tegenspreken (HKCU of HKLM); de build controleert tegen de ADMX |
| Ingebedde objecten (OLE-pakketten) | `blockedextensions`, `PackagerPrompt`, ActiveX en documentassemblies uit | `PackagerPrompt` is **betwist** (2 of 0) en staat in een deel van het register dat een student kan wijzigen; `blockedextensions` is niet getest (alleen voor abonnementsversies). De applicatiecontrole is hier de enige zekere maatregel (ontwerp, besluit 8) |
| Gekoppelde inhoud | `WorkbookLinkWarnings` 2, `DontUpdateLinks` 1 | [BRON] Learn (2022), maar in een deel van het register dat een student kan wijzigen |
| Updates | meldingen en de knop Update-opties verbergen (`office-machine.json`); de updates zelf uit in de ODT | [BRON] *install-office-on-wvd-master-image* (2025-06-21) |
| Office Insider | niet te kiezen (`InsiderSlabBehavior` 2) | [BRON] zelfde pagina; nieuw |
| EULA | geaccepteerd door de ODT (`AcceptEULA`) | [BRON] *Configuration options* |
| Eerste-startdialogen (welkomstfilm, 'First things first'), privacydialoog | **geen beleid gevonden op Learn.** Learn zegt alleen dat de dialoog over optionele verbonden ervaringen verschijnt als een beheerder die ervaringen toestaat; ze staan uit | NIET GEMETEN: of de student bij de eerste start nog een dialoog ziet |

Niet gezet omdat er geen Learn-bron is: Protected View expliciet, `vbawarnings`, de eerste-startsleutels (`FirstRun`, `ShownFirstRunOptin`: alleen in gidsen van derden), `enableautomaticupdates` (alleen in een kopie van een ADMX).

## Wat een school mag aanpassen (en wat niet)

- Talen en het kanaal in `configuration.xml`; `Test-OfficeConfiguration` blijft de rest bewaken (uitsluitingen, updates uit, gedeelde activering, de CDN).
- Een vaste versie (zie boven) en een nieuwe ODT (zie boven).
- Meer apps van Office (bijvoorbeeld Access): haal de `ExcludeApp` weg in `configuration.xml` **en** in `RequiredExcludedApps` bovenin `install.ps1`, voeg het startbestand en zijn regels toe aan `pack.json` en laat het pakket opnieuw door de auditronde lopen. Dat is een wijziging van het pakket met twee lezers.
- Niet: updates aan, een andere bron dan de CDN, een licentievorm zonder dat de school de netwerklijst aanpast, kindprocessen zonder bewijs.

## Gebruik in een configuratie

```json
"packs": ["rise-office"],
"office": { "licensing": "user" }
```

De build-VM heeft internet nodig (de Office-CDN) en de bouw duurt langer: het uitpakken van de ODT mag 3 minuten duren, de installatie 80 minuten, en `Install-Packs.ps1` geeft het pakket 90 minuten. `image/build/README.md` schat de rest van een rooktest zonder Windows Update in het slechtste geval op ongeveer 80 minuten (niet gemeten); 80 + 83 = 163 minuten, dus de twee Office-configuraties hebben `buildVm.buildTimeoutMinutes: 180` in plaats van 120 [AFGELEID]. Hoogstens 210 mag (180 + 15 + 30 past in de 255 minuten van de run, zie `image/build/README.md`). Hoe lang de installatie in werkelijkheid duurt, is NIET gemeten; de eerste bouw geeft het getal (bewijs 1 hieronder).

Twee configuraties zijn gemaakt voor de eerste bouw, allebei met `"packs": ["rise-testapp", "rise-office"]` en verder gelijk aan hun basis (`Test-BuildPlatformApps.ps1` bewaakt dat):

| Configuratie | Basis | Wat het doet |
|---|---|---|
| `image/config/rise-smoke-office-audit.json` | `rise-smoke-deny-audit-edge.json` | applicatiecontrole in audit, verbodsbasis gehandhaafd: de eerste bouw, die laat zien welke bestanden en kindprocessen nog een regel nodig hebben |
| `image/config/rise-smoke-enforced-office.json` | `rise-smoke-enforced.json` | verbodsbasis en toegestane lijst gehandhaafd: pas na een auditronde, want kindprocessen van Office zijn niet gemeten |

Het testprofiel van de pijplijn neemt de drie id's over uit de startbestanden (`office-word`, `office-excel`, `office-powerpoint`, daarna `edge`), dus `ctl-apps` start Word, Excel en PowerPoint als student. Geen van beide configuraties heeft een overlay, variant of experiment. Een profiel van een school noemt de gewenste apps in `apps`: `["office-word", "office-excel", "office-powerpoint"]`.

## Wat de eerste echte bouw moet bewijzen

1. De ODT pakt uit met `/quiet /extract:` en `setup.exe /configure` slaagt binnen de tijd (en hoe lang dat duurt).
2. De uitvoer van `Install-Packs.ps1` noemt alle ongenoemde wijzigingen in een lijst; die lijst bepaalt de uitbreiding van `declares`. Daarbij: of Click-to-Run bestanden van een ander type onder ProgramData zet (dan kan het pakket de build niet halen, zie boven).
3. De paden: staat Word onder `root\Office16`, en wat staat onder `C:\Program Files\Microsoft Office` en `Common Files\Microsoft Shared\ClickToRun`? Bleef `installDir` onbeschrijfbaar voor niet-beheerders (de controle op beschermde paden bij `apply-profile` en de ACL-meting)?
4. De aanvulling: aantal regels, grootte van `rise-office.cip`, duur van de scan, en na de auditronde welke bestanden een 3076 geven voor `\Microsoft Office\`, `\ClickToRun\` en andere mappen (dat is de lijst voor `pack-companions.json`).
5. De start: starten de drie programma's als student onder AppLocker en de gehandhaafde lijst (`ctl-apps`)? Welke kindprocessen krijgen een 8004 en zijn ze nodig?
6. De aanmelding en de licentie (proef 6): stille aanmelding in een Entra-sessie; welke hosts de firewall blokkeert (5157); of de student een dialoog ziet; hoe lang de activering duurt; of de licentie zonder `login.microsoftonline.com` voor het programma werkt.
7. De scheiding: bereikt een student OneDrive of SharePoint vanuit Word (een getypt adres in het bestandsvenster)? Geeft `net-sharepoint` of `net-onedrive` `allowed`?
8. De taken en de dienst: bestaan `Office Automatic Updates 2.0` en de andere taken nog met `Updates Enabled="FALSE"`, en start `ClickToRunSvc` onder de gehandhaafde lijst?

## Toetsen

- `pwsh image/tools/Test-Pack.ps1 -Path image/packs/rise-office` (de pakkettoets) en `image/tests/Test-RisePacks.ps1`.
- `image/tests/Test-OfficePack.vm.ps1` (Windows PowerShell 5.1): de gegevens van `pack.json`, de configuratie en elke afwijking, `install.ps1` met nepproviders (geslaagd, plan, elke fout), de handtekeningcontrole, het logboek van de ODT en de rooktest met een nepmap. Er is geen internet en geen Office nodig.
- `image/tests/Test-AppControlPolicy.ps1`: de begeleidende mappen van `pack-companions.json`.
- `image/tests/Test-RisePolicyData.vm.ps1`: de registergegevens van Office.
