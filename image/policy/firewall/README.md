# Firewall van de VM

Uitgaand verkeer op de VM staat standaard dicht (besluit 7). Deze map bevat de regels die daar doorheen mogen. Het schema is [`firewall.schema.json`](../../schemas/firewall.schema.json). De code die de regels laadt, er een plan van maakt en dat plan toepast (als transactie, met een controle en terugdraaien), staat in [`RisePolicy.psm1`](../../payload/scripts/lib/RisePolicy.psm1). De controle na het dichtzetten (`Test-RiseAgentReachable`) en het oordeel van de probe staan in [`RiseVm.psm1`](../../payload/scripts/lib/RiseVm.psm1).

De netwerkbeheerder blijft de eerste grens. De firewall van de VM is een tweede laag, onafhankelijk van die van het netwerk.

Verwijzingen naar een besluit, § of proef gaan over het ontwerp (versie 1.1), dat bij de eigenaar staat (zie `image/README.md`).

Bewijs staat hier met een label: **gemeten** (op de wegwerp-runner van GitHub, met de run erbij), **afgeleid** (uit gemeten feiten of uit de code, niet zelf waargenomen) en **NIET GEMETEN**. Een regel die NIET GEMETEN en NIET bewezen is, staat ook zo in zijn eigen beschrijving in `base.json`.

## Bestanden

| Bestand | Inhoud |
|---|---|
| `base.json` | de regels voor het systeem: DNS, DHCP (aanvraag en antwoord), het platformverkeer van de Azure-agent (voor SYSTEM), de AVD-agent, activering en certificaten |
| `packs\<pack>.json` | de eindpunten van een pakket, een bestand per pakket (maakt de build; zie `image/README.md`) |

Elke regelnaam begint met `rise-`. Het plan verwijdert elke firewallregel die zo niet begint (of zet hem uit, als verwijderen niet lukt). Zo gelden alleen de eigen regels.

Een toestemming is aan precies een ding gebonden: een `service` (de korte naam van een Windows-service), een `program` (een volledig pad zonder jokerteken) of, **alleen in `base.json`**, `localUser` met precies de SDDL van SYSTEM, `D:(A;;CC;;;S-1-5-18)`. Nooit twee van de drie en nooit geen. Een regel voor een pakket noemt het programma van het pakket. Een regel voor `svchost.exe`, `cmd.exe`, `powershell.exe` en enkele andere programma's wordt geweigerd, want zo'n regel zet ook het programma van een student open. Een `localUser` bij een toestemming buiten `base.json`, of met een andere waarde dan die van SYSTEM, wordt geweigerd. Een blokregel mag een vrije `localUser` houden; `base.json` heeft geen blokregel (een test controleert dat). Hosts zijn gewone hostnamen zonder jokerteken. Het plan zet ze om in adressen.

## Zo gebruik je het

```powershell
Import-Module .\image\payload\scripts\lib\RisePolicy.psm1
Import-Module .\image\payload\scripts\lib\RiseVm.psm1
$rules = @(Get-RiseFirewallRules -Directory .\image\policy\firewall)
$rules += @(Get-RiseFirewallRules -Directory .\image\policy\firewall\packs -Name $packs)
$rules += @(Get-RiseEdgeFirewallRules -Sites $sites)
$resolver = { param($HostName) Resolve-RiseHostAddress -HostName $HostName }
$plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
Invoke-RiseFirewallPlan -Plan $plan                       # alleen tonen
Invoke-RiseFirewallPlan -Plan $plan -Apply -Verify { Test-RiseAgentReachable } -SnapshotPath C:\RISE\state\firewall-before.wfw
```

- `Invoke-RiseFirewallPlan` toont zonder `-Apply` alleen wat er zou gebeuren en verandert niets. Met `-Apply` voert het de stappen uit met de NetSecurity-cmdlets. Dat is alleen bedoeld voor de VM tijdens de eerste start en voor een wegwerp-runner. De gewone tests gebruiken `-Apply` nooit.
- Een plan dat de firewall dichtzet (de stappen `SetProfile` of `RemoveForeignRules`) wordt met `-Apply` altijd als **transactie** uitgevoerd en vraagt dan `-Verify` (de controle erna) en `-SnapshotPath` (waar de momentopname komt). Ontbreekt een van beide, dan is de fout `firewall-apply-failed` en is er niets toegepast. Zie 'Sluitvolgorde, controle en terugdraaien'.
- `-OnlySteps` beperkt het plan tot de stappen `RemoveRiseRules`, `CreateRule`, `SkipRule` en `Warning`. Elke andere stap (de profielen op Block zetten, vreemde regels weghalen of uitzetten) wordt geweigerd, ook zonder `-Apply` en voordat er iets gebeurt. Zo kan een live-test op de runner de regels meten zonder de firewall dicht te kunnen zetten: `Invoke-RiseFirewallPlan -Plan $plan -OnlySteps RemoveRiseRules,CreateRule -Apply`. Een test controleert dat de live-tests alleen die vorm gebruiken, op een uitzondering na: `Live-Firewall-Closing.vm.ps1` zet uitgaand wel dicht, met compensatieregel, bewaker en terugdraaien (zie 'Live gemeten').
- Het plan hangt niet af van de machine waarop het wordt gemaakt. Alleen de resolver levert adressen. De tests geven een nepresolver mee. Maak het plan voordat je het toepast: de echte resolver heeft dan nog DNS nodig.
- `Get-RiseFirewallRules` laadt de `*.json`-bestanden direct in de map, niet in submappen.
- De volgorde van het plan is vast en veilig: eerst de regels van RISE weg en alle toestaanregels maken (gesorteerd op naam), dan de vreemde regels weg, en pas als **laatste** de drie profielen (Domain, Private, Public) aan met uitgaand en inkomend Block. Het plan is zo gemaakt dat opnieuw toepassen dezelfde regels geeft.
- Een host zonder adres is een fout. Met `-SkipUnresolved` geeft het plan een waarschuwing en slaat het de regel over (of laat alleen de adressen over die wel bekend zijn). De VM blijft dan dicht voor die host: dat is de veilige kant.
- `-ProfileApps` (alias `-Packs`) laat regels van andere pakketten weg. Een regel van een pakket krijgt de eigenschap `pack` als het bestand in een map `packs` staat.
- `Get-RiseEdgeFirewallRules` maakt de regels voor de websites van het profiel: exacte hosts, TCP 443, gebonden aan `msedge.exe` (standaardpad van de stabiele versie), in blokken van 50 hosts (`rise-edge-sites-1`, `-2`, ...).
- **Het platform is alleen voor `base.json`.** Een regel van een pakket of van Edge mag de metadata-service (169.254.169.254), de WireServer (168.63.129.16), het bereik 169.254.0.0/16 en het bereik 127.0.0.0/8 niet noemen, en ook geen bereik dat er een deel van insluit (bijvoorbeeld 168.63.0.0/16 of 0.0.0.0/0). In IPv6 gaat het om `::1`, `fe80::/10` en IPv4-adressen in IPv6-schrijfwijze (`::ffff:0:0/96`). `Get-RiseFirewallRules` weigert zo'n regel bij het laden en `Get-RiseFirewallPlan` weigert hem bij het maken van het plan. Het plan weigert ook als de resolver een host omzet naar zo'n adres (de resolver kan een naam naar een platformadres laten wijzen), ook met `-SkipUnresolved`. Reden: standaard dicht beschermt niet tegen een expliciete toestemming.
- Om dezelfde reden geldt een toestemming buiten `base.json` zonder hosts of adressen als te ruim: ze zou voor elk adres gelden. Ze wordt geweigerd. `base.json` mag dat wel (DNS, DHCP en TCP 443 voor SYSTEM noemen geen adres) en een blokregel ook. Alleen een bestand dat precies `base.json` heet en niet in een map `packs` staat, telt als base.
- Zet het resultaat van deze functies altijd in `@()`.

## Sluitvolgorde, controle en terugdraaien

De belangrijkste eis voor de productie: **de VM mag nooit onbereikbaar achterblijven.** Een VM zonder agent is voor de pipeline niet meer te lezen of te herstellen (Run Command en de extensies lopen via de agent). Daarom sluit de firewall in deze volgorde, als transactie (`Invoke-RiseFirewallTransaction`, aangeroepen door `Invoke-RiseFirewallPlan`):

1. **Momentopname.** De profielen (aan, standaard inkomend, standaard uitgaand) en de namen van alle regels worden gelezen en het beleid gaat naar `C:\RISE\state\firewall-before.wfw` (`netsh advfirewall export`; Learn: *Exports the current firewall policy settings to a specified file*). Lukt dat niet, dan is er niets veranderd en is de fout `firewall-apply-failed`.
2. **Eerst alle toestaanregels.** De regels van RISE worden weggehaald en opnieuw gemaakt. Er is dan nog geen standaard dicht.
3. **Dan de vreemde regels weg** (verwijderen, of uitzetten als dat niet lukt).
4. **Pas als laatste** gaan uitgaand en inkomend op Block, voor elk van de drie profielen.
5. **Zelfcontrole als SYSTEM** (`Test-RiseAgentReachable`): TCP-verbindingen naar de WireServer op poort 80 en 32526 (hoogstens drie pogingen, 3 seconden time-out, 2 seconden wachten) en een DNS-vraag (`login.microsoftonline.com`, ook drie pogingen). De metadata-service (TCP 80) wordt een keer geprobeerd en alleen gemeld: ze houdt de firewall niet tegen. De controle draait als SYSTEM, zoals de taak van de eerste start en zoals de agent: de regels voor SYSTEM gelden voor dit proces ook, dus een fout daarin zie je hier en niet pas als de agent wegvalt.
6. **Mislukt een stap of de controle, dan draait alles terug:** het beleid uit de momentopname wordt teruggezet (`netsh advfirewall import`; Learn: *Imports firewall policy settings from a specified file into the current policy store*), elke regel van RISE die er voor de momentopname niet was wordt weggehaald (een import kan samenvoegen in plaats van vervangen) en de standaardacties van de profielen worden hersteld. Blijft er na het terugzetten iets staan dat niet klopt, dan gaat uitgaand toch open (Allow voor elk profiel) als laatste redding. De VM blijft bereikbaar voor diagnose.
7. **Na een geslaagde controle** wordt de momentopname verwijderd. Na een geslaagd terugdraaien ook; na een mislukt terugdraaien blijft het bestand staan voor diagnose.

| Code | Afsluitcode van `apply-profile.ps1` | Betekenis |
|---|---|---|
| `firewall-agent-unreachable` | 21 | de WireServer is na het dichtzetten niet bereikbaar voor SYSTEM; de firewall is teruggedraaid |
| `firewall-dns-unreachable` | 22 | een naam is na het dichtzetten niet op te lossen (de WireServer wel); de firewall is teruggedraaid |
| `firewall-apply-failed` | 23 | een stap mislukte, of de momentopname, of de aanroep was onvolledig; de firewall is teruggedraaid (of nooit veranderd) |
| `firewall-rollback-failed` | 24 | het terugdraaien zelf liet iets staan; uitgaand is dan geopend; de foutmelding noemt de oorspronkelijke code |

`first-boot.ps1` maakt van de afsluitcode de reden in `state\first-boot.json` (`failure`); elke andere afsluitcode van `apply-profile.ps1` blijft `apply-profile-failed`. De taak van de eerste start probeert het daarna opnieuw (herstart bij een fout, hoogstens vijf pogingen): elke poging maakt een nieuwe momentopname. De lijst met codes staat op twee plaatsen (`RisePolicy.psm1` en `RiseVm.psm1`); een test houdt ze gelijk.

**Wat de zelfcontrole wel en niet bewijst.** Ze bewijst dat een SYSTEM-proces vlak na het dichtzetten de WireServer (TCP 80 en 32526) bereikt en een naam kan oplossen. Ze bewijst niet dat de handlers van de extensies (Run Command, AADLoginForWindows) dat ook kunnen: of die onder een ander token draaien, is **NIET GEMETEN**. Ze bewijst ook niets over TCP 443 naar Azure (Run Command geeft zijn resultaat daarover), over de AVD-agent (de registratie ontbreekt op een testVM), over DHCP na een herstart of over wat er later gebeurt.

## Besluiten

- **De platformregels zijn aan SYSTEM gebonden, niet aan een service** (`rise-wireserver-system`, `rise-imds-system`, `rise-azure-https-system`; `localUser` met de SDDL van SYSTEM). Reden, gemeten op de runner (24 december 2026, run 51548668604; Windows Server 2025, build 26100, Guest Agent 2.7.41491.1243): `RdAgent` en `WindowsAzureGuestAgent` draaien als LocalSystem met service-SID-type **NONE**. Een regel die op een service is gebonden, past op verkeer van een proces met het service-SID van die service; bij NONE heeft het proces dat SID niet. Een uitgaande blokregel op `-Service WindowsAzureGuestAgent` of `-Service RdAgent` pakte in vier van vier vensters niets, terwijl een blokregel op het programma (`-Program`) wel verkeer pakte (5 tot 13 gebeurtenissen per venster), een blokregel op `Dnscache` (type UNRESTRICTED) wel en een blokregel met `-LocalUser 'D:(A;;CC;;;S-1-5-18)'` precies de agentprocessen en een SYSTEM-taak, en het proces van de gewone beheerder van de runner niet. De toestaanvariant (een toestaanregel met `-LocalUser` voor SYSTEM onder uitgaand dicht) is daarna ook gemeten: zie 'Live gemeten'. **Bevestigd op een echte test-VM van het image** (versie 2026.12.2, 24 december 2026): `sc qsidtype` geeft NONE voor `WindowsAzureGuestAgent` en `RdAgent`, en met de oude regels per service blokkeerde het standaardfilter het verkeer van de agent (zie 'Gemeten op een echte test-VM'). Wat de nieuwe regels op een echte VM doen, is gemeten op de images 2026.12.10 tot en met 2026.12.13, waarin ze zijn gebakken: uitgaand staat dicht en 27 van 27 Run Commands slaagden na het dichtzetten [GEMETEN run 52459684480 en 52470506762], en de AVD-agent registreerde de host [GEMETEN run 52437452079].
- **Een binding aan het programma van de agent is er niet:** het pad is versioneerd (`C:\WindowsAzure\GuestAgent_<versie>_<datum>\WaAppAgent.exe`) en verandert bij een update van de agent; een regel mag geen jokerteken in een pad hebben.
- **Geen regel zonder binding voor de WireServer of de metadata-service.** Dan kan elk goedgekeurd programma, ook Edge, erbij. De metadata-service levert de userData en dus het profiel; de WireServer levert de extensies en hun instellingen. Alleen SYSTEM heeft een regel. De winst: een student (een gewone gebruiker) bereikt geen van beide. De metadata-service (TCP 80) is voor `WindowsAzureGuestAgent.exe`, de handlers van de extensies (Run Command, AADLoginForWindows) en de Entra-join dezelfde binding aan SYSTEM: `rise-imds-system`. Of die handlers als SYSTEM draaien, is **NIET GEMETEN**.
- **TCP 443 voor SYSTEM (`rise-azure-https-system`) is een bewuste verbreding, met gevolgen voor Defender, EdgeUpdate en Windows Update.** Zie 'TCP 443 voor SYSTEM: afweging en keuze' hieronder: elk SYSTEM-proces mag naar elk adres op 443.
- Er is geen blokregel voor studenten. In Windows Firewall wint een blokregel van een toestemming, en een voorwaarde op de groep Users zou ook SYSTEM kunnen raken. De bescherming is: standaard dicht, plus toestemmingen die aan SYSTEM of aan een service of programma zijn gebonden. Een test controleert dat `base.json` geen blokregel heeft. Een blokregel met `-LocalUser` voor SYSTEM is gemeten (zie boven) en de toestaanvariant ook (zie 'Live gemeten'); een blokregel voor studenten is niet gebouwd.
- **DNS en DHCP blijven aan hun service gebonden** (`Dnscache` en `Dhcp` zijn UNRESTRICTED: gemeten). DNS (UDP en TCP 53) heeft geen adres, want de DNS-server is `168.63.129.16` of een eigen server van het netwerk. Een applicatie met een eigen resolver krijgt dus geen DNS.
- **Het DHCP-antwoord** (`rise-dhcp-client-reply`, inkomend UDP, bronpoort 67, service `Dhcp`) is nieuw: de ingebouwde inkomende regels (Core Networking) zijn weg, en een verlenging van de lease heeft het antwoord nodig. De regel is als inkomende regel met `remotePorts` 67 en de service `Dhcp` gemaakt; dat past op het antwoord omdat de service de lokale poort 68 bezit (**afgeleid**). **NIET GEMETEN** op een VM, ook niet na een herstart.
- **De AVD-regels** (`rise-imds-avd-agent`, `rise-avd-agent-https`, `rise-avd-session-https`) blijven gebonden aan `RDAgentBootLoader` en `TermService`; `rise-avd-turn-optional` is niet meer aan `TermService` gebonden maar aan SYSTEM (zie hieronder). **NIET GEMETEN en NIET bewezen:** het SID-type van `RDAgentBootLoader` is onbekend en kan NONE zijn, zoals bij de Azure-agent (dan past de regel niet); `TermService` is UNRESTRICTED (gemeten op de runner en op de test-VM), maar of de sessie via die service naar de AVD-gateway gaat, is een aanname. De service `RDAgentBootLoader` bestaat niet op de test-VM (gemeten): de testVM's hebben geen AVD-agent en geen AVD-registratie, dus dit is nu niet te bewijzen. Een VM met een echte AVD-registratie moet het tonen (`Get-Service`, `sc.exe qsidtype` en Security 5157). Draait `RDAgentBootLoader` als LocalSystem (**afgeleid**, niet gemeten), dan vallen zijn verkeer naar de metadata-service en op 443 al onder `rise-imds-system` en `rise-azure-https-system`, ook bij service-SID-type NONE; de aparte AVD-regels zijn dan overbodig maar schaden niet.
- **De TURN-regel (`rise-avd-turn-optional`, UDP 3478 naar 51.5.0.0/16) is aan SYSTEM gebonden, niet aan `TermService`.** Reden: de AVD-proef (run 6, 25 december 2026, image 2026.12.4, met profiel en dichte firewall) zag in de Security-gebeurtenis 5157 dat `rdagentbootloader.exe` dit verkeer maakt, en niet de service `TermService`. **Gemeten:** welk programma het verkeer maakt. **Afgeleid, niet gemeten:** dat dat programma als SYSTEM draait, en dus dat `localUser` SYSTEM erbij past. **NIET bewezen:** dat AVD met deze regel via UDP gaat (de proef toonde alleen de geblokkeerde poging). De regel blijft optioneel: zonder hem gaat AVD via TCP. Hij is de vierde regel voor SYSTEM (naast de WireServer, de metadata-service en TCP 443) en staat daarom ook in `Test-RisePolicyData.vm.ps1`.
- Hosts met een regiocode zijn gegevens, geen code. Er staat er geen in de regels: de AVD-regels zijn niet op een host gericht (zie hieronder).

## TCP 443 voor SYSTEM: afweging en keuze

**Wat de regel doet.** `rise-azure-https-system` is een toestemming voor uitgaand TCP 443 naar **elk adres** voor **elk proces dat als SYSTEM draait**. Het verkeer van de agent is daar maar een deel van. Op de echte test-VM kwamen de pogingen van `WindowsAzureGuestAgent.exe` naar een Azure-adres op 443 (78 keer) in het logboek van geblokkeerde verbindingen terecht: dat is een bestemming zonder vast adres (extensies, Run Command, statusrapportage). De regel laat daarmee ook dit toe, voor zover het als SYSTEM draait (**afgeleid** uit de identiteit van de services; niet gemeten):

- Microsoft Defender (`MsMpEng.exe`: cloudbescherming en handtekeningen), die op de test-VM naar adressen van Microsoft op 443 wilde;
- Microsoft Edge Update (`MicrosoftEdgeUpdate.exe`);
- Windows Update en de services eromheen (`wuauserv`, `UsoSvc`) en elke andere `svchost.exe`-instantie die als SYSTEM draait;
- elke andere SYSTEM-service of geplande taak als SYSTEM.

Niet onder de regel vallen: processen van een student, en services die als LOCAL SERVICE of NETWORK SERVICE draaien (bijvoorbeeld Delivery Optimization, de DNS-client). Voor die laatste staan alleen de regels van hun eigen service.

**Waarom niet smaller.** De alternatieven, en waarom ze niet gekozen zijn:

| Alternatief | Voordeel | Waarom niet |
|---|---|---|
| Binden aan het programma van de agent (`-Program`) | alleen de agent | Het pad is versioneerd (`C:\WindowsAzure\GuestAgent_<versie>_<datum>\`) en een regel mag geen jokerteken hebben. Na een update van de agent past de regel niet meer en valt Run Command uit. Elke handler (`C:\Packages\Plugins\...`) heeft bovendien een eigen, versioneerd pad. |
| Bij de eerste start de paden van de agent en de handlers opzoeken en daar regels voor maken | smal, voor de huidige versies | Niet gebouwd en niet gemeten. Een update van de agent na de eerste start breekt de regels, en welke handlers er zijn is niet vastgesteld. |
| Het service-SID-type van `WindowsAzureGuestAgent` en `RdAgent` op UNRESTRICTED zetten (`sc.exe sidtype`) en dan aan de service binden | smal, en stabiel over versies heen als de kindprocessen het SID erven | Verandert de configuratie van een platformservice. Of de agent dat bij een update terugzet en of de handlers het SID erven, is niet gemeten. Open punt. |
| Een adresbereik (de service tags AzureCloud of Storage) | smal naar bestemming | Geen vaste lijst: honderden bereiken die wekelijks wijzigen. Past niet als regel in een image. |
| De netwerkbeheerder filtert op naam (Azure Firewall of een NSG met FQDN-regels) | de juiste laag voor namen | Dat is de eerste grens en blijft nodig. De firewall van de VM kent geen namen. |

**Keuze.** Ruim (SYSTEM, elk adres, TCP 443) boven smal maar brozig, bewust. De belangrijkste eis is dat de VM bereikbaar blijft; een regel die na een update van de agent stilzwijgend niet meer past, kost dat (dit is precies wat er met de regels per service gebeurde). De regel is geen toestemming voor studenten: een student draait niet als SYSTEM. Welke SYSTEM-service een adres van een gewone gebruiker kan overnemen en daar zelf mee verbindt over 443 (bijvoorbeeld de printspooler voor een printer via https), is niet onderzocht.

**Gevolg en punt voor de eigenaar.** Defender, Edge Update en Windows Update zijn met deze regel **niet geblokkeerd door de firewall van de VM**, voor zover ze als SYSTEM op 443 praten. Dat wijkt af van wat de test-VM liet zien (daar waren ze geblokkeerd, samen met alles anders) en misschien van wat voor een examen-VM gewenst is. Er is bewust **geen** regel voor hen bijgekomen: ze zijn niet apart toegestaan. Wie ze wel wil blokkeren, heeft deze keuzes:

1. Het beleid van de instellingen: Windows Update (geen automatische updates en geen herstart tijdens een examen), Edge Update (`UpdateDefault`) en Defender (cloudbescherming en het insturen van voorbeelden; dat laatste gaat ook over de privacy van examengegevens). Dat is aan de eigenaar van de instellingen; geen enkele van die waarden is hier gemeten.
2. Expliciete blokregels voor die programma's of services. Een blokregel wint van een toestemming. Dat vraagt eerst een meting van hun service-SID-type (`sc.exe qsidtype <naam>`), en dan geldt niet meer dat `base.json` geen blokregel heeft (een test controleert dat nu). Niet gebouwd.
3. De netwerkbeheerder (eerste grens): alleen de namen van de agent toelaten.

Zonder blokkade kan Defender zijn handtekeningen bijwerken. Met een blokkade (keuze 2 of 3) kan hij dat niet: dat is de prijs (**afgeleid**).

## TCP 80 naar Microsoft-adressen (AVD): afweging voor de eigenaar

**Besluit: er is geen regel voor TCP 80 naar de adressen van de certificaatcontrole van AVD. Laat het dicht; open het alleen bij een ondersteuningsvraag.** De poort staat dicht voor alles behalve de WireServer, de metadata-service (beide alleen SYSTEM) en `ctldl.windowsupdate.com` (`CryptSvc`).

- **Wat Microsoft zegt (bron).** Learn, 'Required FQDNs and endpoints for Azure Virtual Desktop' (bijgewerkt 17 november 2026, gelezen 25 december 2026): een session host moet TCP 80 bereiken naar `oneocsp.microsoft.com`, `www.microsoft.com`, `*.aikcertaia.microsoft.com`, `azcsprodeusaikpublish.blob.core.windows.net`, `*.microsoftaik.azure.net` en `ctldl.windowsupdate.com` (doel in de tabel: 'Certificates'). Daarbij staat: 'Microsoft doesn't support Azure Virtual Desktop deployments where the FQDNs and endpoints listed in this article are blocked.' Dat is de reden dat dit een afweging is en geen detail.
- **Wat de AVD-proef mat (gemeten, run 6, image 2026.12.4, met profiel en dichte firewall).** De agent en de boot loader installeren en registreren zich onder de dichte firewall, en `UrlsAccessibleCheck` slaagt met poort 80 dicht. De Security-gebeurtenis 5157 toont wel geblokkeerde verbindingen voor `lsass.exe` (de certificaatcontrole), `monagentcore` en `monagentmanager` (Geneva-monitoring), `CiTool` en in het algemeen elke TCP 80-verbinding naar een adres van Microsoft.
- **Wat het kost om dicht te laten.** Ondersteuning: bij een vraag aan Microsoft Support kan 'geblokkeerde adressen uit de lijst' de reden zijn dat een vraag niet verder komt (**afgeleid** uit de zin hierboven; niet getoetst bij Support). De certificaatcontroles door `lsass.exe` krijgen geen antwoord; wat Windows daarmee doet per onderdeel (een intrekkingscontrole die niet beschikbaar is, telt vaak als geslaagd) is **NIET GEMETEN**. De Geneva-monitoring van de agent stuurt geen gegevens; of de diagnose van AVD daardoor iets mist, is **NIET GEMETEN**.
- **Wat het kost om te openen.** De adressen zijn hostnamen met jokertekens (`*.aikcertaia.microsoft.com`, `*.microsoftaik.azure.net`) en achter een CDN: een regel van de VM kent geen jokertekens en de adressen wisselen. Een regel die de lijst dekt, moet dus TCP 80 naar **elk adres** toestaan, gebonden aan SYSTEM (net als `rise-azure-https-system` voor 443). **Afgeleid:** voor een student verandert er niets (die draait niet als SYSTEM); voor SYSTEM komt er ongeversleuteld HTTP naar elk adres bij, bovenop de 443-regel die al bestaat. De extra blootstelling is dus klein naast de keuze voor 443, maar het is een tweede bewuste verbreding voor de eigenaar.
- **Kleinere vormen (niet gebouwd, niet gemeten).** (1) Binden aan `lsass.exe` (een vast pad zonder versie in de map `System32`) in plaats van aan SYSTEM; dat dekt de certificaatcontrole die de proef zag, niet de Geneva-agent. (2) De namen toelaten bij de netwerkbeheerder (Azure Firewall met FQDN-regels): de juiste laag voor namen, maar de firewall van de VM blijft dan eerst dicht. De proef moet tonen welke processen er verkeer naar poort 80 maken voor een van beide past.
- **Advies.** Dicht laten. Open het alleen als Microsoft Support erom vraagt of als een proef laat zien dat de sessie zonder niet werkt, en meet dan eerst welk proces het verkeer maakt (5157 met proces en adres, zoals de AVD-proef deed).

## Regels in base.json

| Regel | Binding | Verkeer | Status |
|---|---|---|---|
| `rise-dns-client-udp`, `rise-dns-client-tcp` | service `Dnscache` | uitgaand poort 53, elk adres | ontwerp §8; service-binding gemeten (UNRESTRICTED) |
| `rise-dhcp-client` | service `Dhcp` | uitgaand UDP 67, elk adres | de eerste aanvraag is een broadcast |
| `rise-dhcp-client-reply` | service `Dhcp` | inkomend UDP, bronpoort 67 | nieuw; NIET GEMETEN op een VM |
| `rise-wireserver-system` | SYSTEM | uitgaand TCP 80 en 32526 naar 168.63.129.16 | Learn: de VM-agent gebruikt de WireServer; gemeten op de runner: SYSTEM wel, gewone gebruiker, LOCAL SERVICE en NETWORK SERVICE niet |
| `rise-imds-system` | SYSTEM | uitgaand TCP 80 naar 169.254.169.254 | idem; voor de agent, de handlers van de extensies en de Entra-join; de metadata-service bevat het profiel |
| `rise-azure-https-system` | SYSTEM | uitgaand TCP 443, elk adres | Run Command, extensies, Entra-join, updates van RdAgent; **bewuste verbreding: elk SYSTEM-proces, ook Defender, Edge Update en Windows Update** (zie 'TCP 443 voor SYSTEM') |
| `rise-imds-avd-agent` | service `RDAgentBootLoader` | uitgaand TCP 80 naar 169.254.169.254 | staat in de lijst van de session host op Learn; NIET GEMETEN en NIET bewezen |
| `rise-avd-agent-https` | service `RDAgentBootLoader` | uitgaand TCP 443, elk adres | AVD-hosts met jokertekens; NIET GEMETEN en NIET bewezen |
| `rise-avd-session-https` | service `TermService` | uitgaand TCP 443, elk adres | NIET GEMETEN en NIET bewezen (aanname) |
| `rise-avd-turn-optional` | SYSTEM | uitgaand UDP 3478 naar 51.5.0.0/16 | optioneel (TURN); zonder deze regel gaat AVD via TCP; programma gemeten (5157: `rdagentbootloader.exe`), SYSTEM afgeleid; NIET bewezen |
| `rise-activation-kms` | service `sppsvc` | uitgaand TCP 1688 naar `azkms.core.windows.net` | host wordt omgezet; aanname (proef 5) |
| `rise-cert-root-update` | service `CryptSvc` | uitgaand TCP 80 naar `ctldl.windowsupdate.com` | host wordt omgezet; aanname (proef 5) |

De regel voor TURN is optioneel. Zonder deze regel gaat AVD via TCP.

## Hosts uit het ontwerp (§8) en hun regel

| Host of groep | Regel of status |
|---|---|
| `*.wvd.microsoft.com`, `*.service.windows.cloud.microsoft`, `*.windows.cloud.microsoft`, `*.windows.static.microsoft` | Jokertekens kunnen niet in een regel van de VM. Learn geeft voor AVD geen IP-bereiken. `rise-avd-agent-https` laat de agent daarom TCP 443 naar elk adres doen. De grens op hostnaam ligt bij de netwerkbeheerder. De binding aan `RDAgentBootLoader` is NIET GEMETEN en NIET bewezen. |
| `mrsglobalsteus2prod.blob.core.windows.net` (regiocode), `wvdportalstorageblob.blob.core.windows.net`, `catalogartifact.azureedge.net` | Vallen onder `rise-avd-agent-https`, voor zover de agent het verkeer maakt. Niet gemeten (proef 5). |
| `enterpriseregistration.windows.net`, `pas.windows.net` (Entra-join) | Vallen onder `rise-azure-https-system`, voor zover SYSTEM het verkeer maakt (de extensie AADLoginForWindows en zijn kindprocessen: het token van de handlers is NIET GEMETEN). Een regel op alleen deze hosts voegt niets toe zolang die regel bestaat. |
| `azkms.core.windows.net` | `rise-activation-kms`. |
| `ctldl.windowsupdate.com` | `rise-cert-root-update`. |
| `login.microsoftonline.com`, `oneocsp.microsoft.com`, `www.microsoft.com` en verwante certificaathosts | Niet in de gegevens: welke service ze opvraagt, is niet vastgesteld. Open punt. De zelfcontrole na het dichtzetten lost wel `login.microsoftonline.com` op (alleen DNS, geen verbinding). |
| Defender (cloud, handtekeningen), Edge Update, Windows Update | Niet in de gegevens en niet apart toegestaan. Voor zover ze als SYSTEM op TCP 443 praten, vallen ze onder `rise-azure-https-system` (zie 'TCP 443 voor SYSTEM'). Dat is een punt voor de eigenaar. |
| `*.prod.warm.ingest.monitor.core.windows.net`, `gcs.prod.monitoring.core.windows.net` | Niet in de gegevens: het monitoringprogramma is niet vastgesteld. Open punt. |
| 168.63.129.16 en 169.254.169.254 | De regels voor SYSTEM hierboven. Geen student kan erbij. |

## Live gemeten

De runner van GitHub is een Azure-VM met dezelfde Guest Agent-familie als een VM van het image. Wat daar gemeten is, geldt voor die runner (Windows Server 2025, build 26100). Wat op een echte test-VM van het image (Windows 11) is bevestigd, staat apart in 'Gemeten op een echte test-VM'; de rest is **afgeleid** uit dezelfde agent.

**Een meting van 24 december 2026 (run 51548668604; het meetscript staat niet in de repository):**

| Onderwerp | Uitkomst |
|---|---|
| Service-SID-type | `RdAgent` en `WindowsAzureGuestAgent`: LocalSystem, type **NONE**. `Dnscache`, `Dhcp`, `sppsvc`, `CryptSvc`, `TermService`: UNRESTRICTED. `mpssvc` en `BFE`: RESTRICTED. |
| Blokregel op een service | Op `RdAgent` en `WindowsAzureGuestAgent` pakte hij niets (0 gebeurtenissen in 4 van 4 vensters); op `Dnscache` wel. |
| Blokregel op een programma | Pakte het verkeer van de agent wel (5 tot 13 gebeurtenissen per venster). |
| Blokregel met `-LocalUser` voor SYSTEM | Blokkeerde precies de agentprocessen en een SYSTEM-taak; het proces van de gewone beheerder van de runner kon nog verbinden. |
| Welke processen praten met het platform | `WaAppAgent.exe` en `WindowsAzureGuestAgent.exe` (en `WaSecAgentProv.exe`, een kind van `WaAppAgent.exe`) naar 168.63.129.16 op TCP 80 en 32526 en een keer naar 169.254.169.254 op TCP 80, allemaal onder `C:\WindowsAzure\GuestAgent_<versie>_<datum>\`. |
| Wat een geblokkeerde verbinding laat zien | De verbinding mislukt met WSAEACCES ('forbidden by its access permissions') en de agent schrijft dat in `C:\WindowsAzure\Logs\WaAppAgent.log`. Security 5157 bestaat alleen als het auditbeleid *Filtering Platform Connection* voor mislukkingen aan staat. |

### Gemeten op een echte test-VM

De pipeline-run met het veiligheidsnet (testrun 51571818905, 24 december 2026) meetde op een echte test-VM van versie 2026.12.2, **met de regels van voor deze wijziging** (elke platformregel aan een service gebonden). Dit is de reden voor de wijziging, geen bewijs voor de nieuwe regels.

| Onderwerp | Uitkomst (gemeten op de test-VM) |
|---|---|
| Eerste start | `result` is `success` (Entra-join, profiel, diensten en `apply-profile` met 'firewall toegepast: 13 regels'); de eigen controle meldde alleen `pendingReboot` voor `appcontrol-allow` en `appcontrol-deny`. Alle 13 regels van RISE bestonden en waren ingeschakeld, met de binding aan een service. |
| Verlies van de agent | Daarna 632 geblokkeerde uitgaande verbindingen (Security 5157), allemaal door filter 7, het standaardfilter voor uitgaand dicht. `WaAppAgent.exe` naar de WireServer op poort 80 (122 keer) en 32526 (11 keer); `WindowsAzureGuestAgent.exe` naar de WireServer op poort 80 (112 keer) en 32526 (36 keer), naar de metadata-service op poort 80 (12 keer) en naar een Azure-adres op 443 (78 keer). Verder `svchost.exe` naar twee adressen op 443, `MsMpEng.exe` (Defender) naar adressen van Microsoft op 443 en `MicrosoftEdgeUpdate.exe` naar adressen van Microsoft op 443. |
| Logboek van de agent | `WaAppAgent.log`: 217 regels 'forbidden by its access permissions' en 'Unable to retrieve the Fabric goal state'. |
| Service-SID-type | `sc qsidtype`: `WindowsAzureGuestAgent` NONE, `RdAgent` NONE, `TermService` UNRESTRICTED. `RDAgentBootLoader` bestaat niet: de test-VM heeft geen AVD-agent. |
| AppLocker | Geen enkele gebeurtenis 8003, 8004, 8006 of 8007: AppLocker blokkeerde niets. |

De oorzaak is daarmee op een echte VM bevestigd: de regels per service pasten niet op de agent (service-SID-type NONE) en daarna bleef alleen het standaardfilter over. De nieuwe regels, aan SYSTEM gebonden, zijn daarna op echte VM's gemeten, in de images 2026.12.10 tot en met 2026.12.13 waarin ze zijn gebakken: uitgaand staat dicht en de agent en Run Command werkten (27 van 27 Run Commands na het dichtzetten) [GEMETEN run 52459684480 en 52470506762].

De rest van deze sectie komt uit de live-tests `Live-Firewall-Closing.vm.ps1` en `Live-Firewall-Rules.vm.ps1` op de runner; de METING-regels staan in de uitvoer van de workflow `image-live-tests.yml`.

### Live-Firewall-Closing.vm.ps1

De enige live-test die uitgaand dichtzet, op de wegwerp-runner van GitHub (gemeten op 24 december 2026, run 51574989831). Drie vangnetten houden de runner bereikbaar: een compensatieregel (`rise-live-keep-*`) laat al het IPv4-verkeer toe behalve naar de WireServer en de metadata-service, een bewaker (de taak `rise-live-watchdog`, als SYSTEM, los van het script) zet uitgaand na een paar minuten terug en haalt de regels van RISE weg, en het terugdraaien van de transactie zelf plus een `finally`. Inkomend blijft zoals het is en vreemde regels worden niet weggehaald (het plan heeft geen `RemoveForeignRules`). De test zet de controle van het Filtering Platform (Security 5156 en 5157) tijdelijk aan en daarna terug.

Hij draait `Invoke-RiseFirewallPlan -Apply -Verify -SnapshotPath` met de regels van `base.json` (de hosts krijgen een nepresolver) twee keer: eerst met een controle die de test laat mislukken (het terugdraaien), dan met de echte zelfcontrole als SYSTEM (de geslaagde transactie). In elk venster proberen vier processen TCP-verbindingen naar de WireServer (80 en 32526) en de metadata-service (80): SYSTEM (een eenmalige taak), LOCAL SERVICE, NETWORK SERVICE en de beheerder van de runner (een lid van Administrators met een verhoogd token, geen SYSTEM). Daarnaast draait `Test-RiseAgentReachable` als SYSTEM, zoals de taak van de eerste start dat doet.

| Onderwerp | Uitkomst (gemeten op de runner) |
|---|---|
| Toestaanregel met `-LocalUser` voor SYSTEM onder uitgaand dicht | **SYSTEM bereikt de WireServer (TCP 80 en 32526) en de metadata-service (TCP 80).** De beheerder van de runner, LOCAL SERVICE en NETWORK SERVICE worden voor alle drie geblokkeerd (WSAEACCES). De toestaanvariant, die in de meting van de blokregel nog ontbrak, is hiermee gemeten. |
| Zonder dichte firewall (baseline) | SYSTEM en de beheerder bereiken alle drie de doelen; de zelfcontrole als SYSTEM slaagt. De geblokkeerde uitkomsten hierboven komen dus van de firewall en niet van een doel dat niet antwoordt. |
| De agent | In elk venster kreeg minstens een agentproces (`WindowsAzureGuestAgent.exe` of `WaAppAgent.exe`, beide onder `C:\WindowsAzure`) verbindingen naar de WireServer (80 en 32526) of de metadata-service (80) door: Security 5156 (toegestaan). Geen enkele 5157 (geblokkeerd) voor een proces onder `C:\WindowsAzure`. In `WaAppAgent.log` stonden 0 regels met 'forbidden by its access permissions'. Alle 5157-gebeurtenissen waren van de meetprocessen. |
| DNS onder uitgaand dicht | `Test-RiseAgentReachable` loste `login.microsoftonline.com` op met een lege DNS-cache; Security toont `svchost.exe` naar 168.63.129.16 poort 53 als toegestaan (de regel voor `Dnscache`). |
| Zelfcontrole als SYSTEM | `wireserver-80=ok; wireserver-32526=ok; dns=ok; imds-80=ok`, in beide vensters en na de transactie. |
| Terugdraaien | De geforceerde mislukking gaf `firewall-agent-unreachable: ... (de firewall is teruggedraaid)`. Daarna waren de profielen (opgeslagen en actief), de regels (341 vreemde regels, geen van RISE) en het momentopnamebestand zoals voor de transactie, en bereikte de beheerder de WireServer weer. Plan, meting en terugdraaien duurden samen 8 seconden. |
| Geslaagde transactie | Momentopname van 341 regels en 3 profielen, 20 stappen, de controle. Daarna staat uitgaand op Block voor de drie profielen (opgeslagen en actief), precies de regels van het plan staan er en het momentopnamebestand is weg. |
| `netsh advfirewall export` en `import` | Export 509 ms en import 537 ms bij 341 vreemde regels. Een regel die na de momentopname is verwijderd komt terug en een regel die is uitgezet staat weer aan. Een regel die niet in de momentopname stond, is na de import **weg**: de import vervangt het beleid, hij voegt niet samen. De code rekent daar niet op (ze haalt na de import elke regel van RISE weg die er voor de momentopname niet was). |

Wat dit **niet** bewijst: de compensatieregel laat al het overige IPv4-verkeer toe, dus de regels voor DNS en voor TCP 443 zijn alleen voor DNS gemeten en `rise-azure-https-system` (en elke AVD-regel) niet. Er draaide geen handler van een extensie. De 'gewone gebruiker' is een beheerder en geen student; een gewoon token heeft geen enkele toestemming voor de WireServer, maar dat is niet apart gemeten. Het is een Windows Server 2025-runner, geen Windows 11-VM met Trusted Launch.

### Live-Firewall-Rules.vm.ps1

De live-test `Live-Firewall-Rules.vm.ps1` past alleen de regelstappen toe (`RemoveRiseRules` en `CreateRule`, via `-OnlySteps`). Dat doet hij op de wegwerp-runner van GitHub (Windows Server 2025), in de workflow `image-live-tests.yml`, nooit lokaal. Hij maakt de 13 regels van `base.json` en 1 regel voor Edge, met een nepresolver (10.x-adressen). De profielen gaan nooit dicht en vreemde regels worden nooit aangeraakt.

| Onderwerp | Uitkomst |
|---|---|
| Regels | Elke regel is zo aangemaakt als het plan zegt: service of programma of SYSTEM, protocol, poorten, adressen, richting (ook de inkomende regel voor het DHCP-antwoord), Allow, alle profielen. Ze staan ook in de actieve opslag (`ActiveStore`). De lokale gebruiker van de drie platformregels geeft Windows terug als `D:(A;;CC;;;S-1-5-18)`, gelijk aan het plan; de test vergelijkt hem toch als SID-lijst, voor het geval Windows de SDDL anders schrijft (`SY`). |
| Namen van services | `Dnscache`, `Dhcp`, `RdAgent`, `WindowsAzureGuestAgent`, `CryptSvc`, `sppsvc` en `TermService` bestaan op de runner (een Azure-VM). Dat zegt niets over welke service het verkeer maakt. |
| Een service die niet bestaat | `RDAgentBootLoader` bestaat niet op de runner en de regel is toch gemaakt. Een typfout in een servicenaam valt dus niet op bij het toepassen. |
| CIDR | `51.5.0.0/16` komt terug als `51.5.0.0/255.255.0.0`. |
| Opnieuw toepassen | Dezelfde regels, zonder dubbelen. |
| Alleen `RemoveRiseRules` | Haalt alle regels van RISE weg en niets anders. |
| `-WhatIf` | Maakt niets aan. |
| Vreemde regels en profielen | Het aantal vreemde regels en de profielen zijn na de test gelijk aan ervoor. |

### Nog niet gemeten

- Of een proces van een **handler van een extensie** (Run Command, AADLoginForWindows) als SYSTEM draait en dus onder `rise-wireserver-system` valt. De agent zelf (`WindowsAzureGuestAgent.exe`, `WaAppAgent.exe`) is op de runner gemeten. Dat Run Command en de Entra-join onder de dichte firewall werken, is op een echte VM gemeten (27 van 27 Run Commands slaagden na het dichtzetten van de firewall [GEMETEN run 52459684480 en 52470506762]); onder welk account de handlers draaien, is niet apart gemeten.
- De AVD-agent en de sessie (zie 'Besluiten'): service-SID-type van `RDAgentBootLoader`, de binding aan `TermService`. De AVD-agent registreerde de host op het gehandhaafde image 2026.12.11 (Available na 47 seconden, na een herstart na 115 seconden) [GEMETEN, proef van de RISE-kern, run 52437452079]; een echte sessie is niet gemeten.
- TCP 443 voor SYSTEM onder uitgaand dicht (`rise-azure-https-system`): de compensatieregel van de live-test laat al het overige IPv4-verkeer toe, dus die regel is niet los gemeten.
- Een standaardgebruiker (een student) in plaats van een beheerder, LOCAL SERVICE en NETWORK SERVICE: zij hebben geen toestemming voor de WireServer en de metadata-service, maar een echt student-token is niet gemeten.
- Inkomend DHCP (het antwoord op een verlenging, ook na een herstart).
- De stap die vreemde regels weghaalt, op de runner: die draait in geen enkele live-test (de transactie draait er wel, zonder `RemoveForeignRules`).
- Het gedrag op een Windows 11-VM met Trusted Launch, na de bouw van een nieuw image. [GEMETEN run 52459684480 en 52470506762] Op een verse VM uit de gallery staat uitgaand na de eerste start op Block voor alle drie de profielen, staan de 14 regels van het image (en met Office 47) aan, en slaagden 27 van 27 Run Commands na het dichtzetten. Wat een gezond image hier nog blokkeert (90 en 107 geblokkeerde verbindingen in 38 en 45 groepen), is een waarneming en geen oordeel.

## Open punten

Wat hier staat, is niet vastgesteld. Het is bewust niet als feit in de gegevens gezet.

- **Werkt het met uitgaand dicht?** Gemeten op een echte VM: de VM-agent van Azure en Run Command werken (27 van 27 Run Commands na het dichtzetten [GEMETEN run 52459684480 en 52470506762]) en de AVD-agent registreerde de host (run 52437452079; ook de audit-proef met run 6 op image 2026.12.4, zie hieronder). Niet gemeten: het bijwerken van de AVD-agent met uitgaand standaard dicht (ontwerp, besluit 7) en een echte sessie. De agent zelf en SYSTEM zijn op de runner gemeten (zie boven).
- **Kindprocessen.** De handlers van de extensies draaien onder de gastagent; welk token ze hebben, is niet vastgesteld. Draaien ze als SYSTEM, dan vallen ze onder de regels voor SYSTEM; draaien ze als een ander account, dan niet en vraagt een handler een eigen regel. Het gaat onder meer om de Entra-join.
- **Welke service maakt het verkeer?** `TermService` (sessie), `sppsvc` (activering), `CryptSvc` (certificaten) en `RDAgentBootLoader` (metadata-service) zijn aannames; het TURN-verkeer is gemeten als verkeer van `rdagentbootloader.exe` en is daarom aan SYSTEM gebonden. Dat staat ook in de beschrijving van de regels.
- **Run Command** geeft zijn resultaat via TCP 443 naar Azure. De adresset AzureCloud is geen vaste lijst en staat niet als hosts in de gegevens. `rise-azure-https-system` laat daarom elk adres toe voor SYSTEM. Beperken kan alleen met een lijst die steeds wordt bijgewerkt. Dat is niet gebouwd.
- **Defender, Edge Update en Windows Update** zijn met de 443-regel voor SYSTEM niet geblokkeerd door de firewall van de VM (voor zover ze als SYSTEM draaien). Of dat voor een examen-VM gewenst is, beslist de eigenaar; de keuzes en de prijs staan onder 'TCP 443 voor SYSTEM: afweging en keuze'.
- **SYSTEM-services die een adres van een gebruiker overnemen.** Of een SYSTEM-service (bijvoorbeeld de printspooler voor een printer via https) met een adres van een student over 443 kan verbinden, is niet onderzocht.
- **Ontbrekende hosts.** Zie de tabel hierboven: `login.microsoftonline.com`, de overige certificaathosts, de hosts voor monitoring, en de controle op netwerkverbinding van Windows (`www.msftconnecttest.com`). DHCPv6 (UDP 547), NTP (UDP 123) en ICMP staan ook niet open. Of de tijd van de VM dan nog klopt, is niet gemeten (Azure kan de tijd via de Hyper-V-integratie van de host halen; dat is niet nagegaan).
- **Adressen van hosts.** Het plan zet hosts één keer om (bij de eerste start). Hosts achter een CDN wisselen van adres. Het ontwerp wil de adressen tijdens de sessie verversen. Dat is niet gebouwd: het plan is opnieuw te maken en opnieuw toe te passen, omdat het de regels van RISE eerst verwijdert. [AFGELEID] Gevolg: wisselt het adres van een toegestane site tijdens een sessie, dan blokkeert de firewall van de VM het nieuwe adres terwijl de firewall van het netwerk (de eerste grens, op de naam van de host) het doorlaat: de student bereikt de examensite niet meer. Dat faalt dicht (er komt geen gat bij), maar de student kan dan niet meer werken. NIET GEMETEN: hoe vaak de adressen van een examensite in de praktijk wisselen.
- **Een mogelijke route voor wisselende adressen: dynamic keywords met AutoResolve.** [BRON, Learn: *Windows Firewall Dynamic Keywords*, bijgewerkt 8 oktober 2026] Een regel verwijst naar een trefwoord met een FQDN (`New-NetFirewallDynamicKeywordAddress -Keyword <fqdn> -AutoResolve $true` en `New-NetFirewallRule -RemoteDynamicKeywordAddresses <id>`) en Windows vult de adressen zelf. Eisen: Microsoft Defender Antivirus aan, met platformversie 4.18.2209.7 of hoger; Network Protection in blok- of auditmodus; DNS over HTTPS uit. Beperkingen: de adressen verschijnen pas nadat een programma de naam via DNS opvraagt (Network Protection leest het DNS-antwoord en vraagt zelf niets); Windows wist de opgeloste adressen bij een herstart; een regel zonder opgeloste adressen geldt niet; een programma dat sneller verbindt dan de regel wordt bijgewerkt, kan de eerste keer worden geblokkeerd; verkeer via een proxy, secure DNS, sommige VPN-tunnels en adressen uit een cache vallen erbuiten. [AFGELEID] Voor RISE: Edge heeft DNS over HTTPS al uit (`DnsOverHttpsMode` `off`, besluit 9); Network Protection zet RISE nergens (zie `image/policy/registry/README.md`) en de staat op het image is niet gemeten; `firewallRulesMatch` (de probe) vergelijkt de adressen van elke regel met het plan en moet dan trefwoorden kennen; na een herstart heeft de VM pas adressen na de eerste DNS-vraag. NIET GEMETEN en niet gebouwd.
- **Voorstel voor het verversen (niet gebouwd) [AFGELEID].** Een geplande taak als SYSTEM die de hosts van het profiel regelmatig opnieuw omzet en nieuwe adressen alleen toevoegt aan de regels van de sites, en tijdens een sessie nooit iets weghaalt. Voordeel: geen moment zonder regel (het plan haalt de regels van RISE eerst weg) en geen afhankelijkheid van Network Protection. Prijs: een adres dat de site niet meer gebruikt, blijft tot het einde van de sessie toegestaan voor `msedge.exe` op 443 (de firewall van het netwerk blijft de eerste grens); de taak is een extra SYSTEM-proces; `firewallRulesMatch` moet de toegevoegde adressen als toegestaan verschil kennen; en de taak moet namen kunnen omzetten onder uitgaand dicht (de DNS-regels voor de DNS Client dekken dat waarschijnlijk, niet gemeten).
- **Terugdraaien is niet gedekt voor alles.** De transactie draait terug bij een fout in een stap of bij een mislukte zelfcontrole. Ze dekt niet: een VM die na een geslaagde controle later onbereikbaar wordt (bijvoorbeeld door een agentupdate die een nieuw proces of een nieuw adres gebruikt). Het veiligheidsnet voor een testVM (een geplande taak die blokkades vastlegt en uitgaand weer opent) is niet van deze map.
- **Een import vervangt het beleid (gemeten), maar de code rekent er niet op.** Op de runner was een regel die niet in de momentopname stond na de import weg (zie 'Live gemeten'). De code haalt na de import toch elke regel van RISE weg die er voor de momentopname niet was en herstelt de standaardacties, zodat een andere Windows-versie of een ander gedrag het terugdraaien niet breekt. Een import van een momentopname die op een andere build is gemaakt, is niet getest.
- **Beleid en lokale opslag.** Beleid (GPO) gaat normaal boven lokale instellingen. Staat de standaardactie van de firewall ook in een beleid, bijvoorbeeld in de basislijn van Microsoft (besluit 17), dan geldt mogelijk niet wat `Set-NetFirewallProfile` in de lokale opslag zet. Het plan raakt alleen de lokale opslag aan, dus ook geen regels uit een beleid. Niet gemeten op dit image. De probe controleert de actieve opslag (`-PolicyStore ActiveStore`).
- **Ingebouwde regels.** Een regel die Windows opnieuw maakt, bijvoorbeeld na het aanzetten van een onderdeel, is niet getest. Ook niet: vaste filters van Windows die geen regel in de opslag zijn.
- **Edge.** Het standaardpad van `msedge.exe` is het pad van de stabiele versie volgens Learn. Een andere versie of een ander pad vraagt `-Program`.
- **Het platform, voor pakketten en Edge.** De controle werkt op adressen. Een host die niet via de resolver van het plan wordt omgezet, bijvoorbeeld omdat DNS na het dichtgaan anders antwoordt dan op het moment van het plan, valt buiten de controle. De IPv6-bereiken (`::1`, `fe80::/10`, `::ffff:0:0/96`) zijn afgeleid, niet uit Learn: Learn noemt voor de metadata-service en de WireServer alleen IPv4-adressen. Of Windows Firewall een regel naar een IPv4-adres in IPv6-schrijfwijze (`::ffff:a.b.c.d`) als het IPv4-adres behandelt, is niet gemeten; het is daarom geweigerd. De regel dat een toestemming buiten `base.json` hosts of adressen noemt, is een gevolg van dezelfde redenering en is niet gemeten. Een profiel met een host die naar het platform wijst, laat het plan falen: `apply-profile.ps1` stopt dan met `-Apply` en geeft zonder `-Apply` een waarschuwing (gelezen in de code van de runtime, niet gemeten).
