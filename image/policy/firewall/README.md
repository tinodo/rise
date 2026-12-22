# Firewall van de VM

Uitgaand verkeer op de VM staat standaard dicht (besluit 7). Deze map bevat de regels die daar doorheen mogen. Het schema is [`firewall.schema.json`](../../schemas/firewall.schema.json). De code die de regels laadt, er een plan van maakt en dat plan toepast, staat in [`RisePolicy.psm1`](../../payload/scripts/lib/RisePolicy.psm1).

De netwerkbeheerder blijft de eerste grens. De firewall van de VM is een tweede laag, onafhankelijk van die van het netwerk.

Verwijzingen naar een besluit, § of proef gaan over het ontwerp (versie 1.1), dat bij de eigenaar staat (zie `image/README.md`).

## Bestanden

| Bestand | Inhoud |
|---|---|
| `base.json` | de regels voor het systeem: DNS, DHCP, de Azure-agent, de AVD-agent, activering en certificaten |
| `packs\<pack>.json` | de eindpunten van een pakket, een bestand per pakket (maakt de build; zie `image/README.md`) |

Elke regelnaam begint met `rise-`. Het plan verwijdert elke firewallregel die zo niet begint (of zet hem uit, als verwijderen niet lukt). Zo gelden alleen de eigen regels.

Een toestemming noemt altijd een `service` (de korte naam van een Windows-service) of een `program` (een volledig pad zonder jokerteken), nooit allebei en nooit geen van beide. Een regel voor een pakket noemt het programma van het pakket. Een regel voor `svchost.exe`, `cmd.exe`, `powershell.exe` en enkele andere programma's wordt geweigerd, want zo'n regel zet ook het programma van een student open. Hosts zijn gewone hostnamen zonder jokerteken. Het plan zet ze om in adressen.

## Zo gebruik je het

```powershell
Import-Module .\image\payload\scripts\lib\RisePolicy.psm1
$rules = @(Get-RiseFirewallRules -Directory .\image\policy\firewall)
$rules += @(Get-RiseFirewallRules -Directory .\image\policy\firewall\packs -Name $packs)
$rules += @(Get-RiseEdgeFirewallRules -Sites $sites)
$resolver = { param($HostName) Resolve-RiseHostAddress -HostName $HostName }
$plan = @(Get-RiseFirewallPlan -Rules $rules -Resolver $resolver)
Invoke-RiseFirewallPlan -Plan $plan
```

- `Invoke-RiseFirewallPlan` toont zonder `-Apply` alleen wat er zou gebeuren en verandert niets. Met `-Apply` voert het de stappen uit met de NetSecurity-cmdlets. Dat is alleen bedoeld voor de VM tijdens de eerste start en voor een wegwerp-runner. De gewone tests gebruiken `-Apply` nooit.
- `-OnlySteps` beperkt het plan tot de stappen `RemoveRiseRules`, `CreateRule`, `SkipRule` en `Warning`. Elke andere stap (de profielen op Block zetten, vreemde regels weghalen of uitzetten) wordt geweigerd, ook zonder `-Apply` en voordat er iets gebeurt. Zo kan een live-test op de runner de regels meten zonder de firewall dicht te kunnen zetten: `Invoke-RiseFirewallPlan -Plan $plan -OnlySteps RemoveRiseRules,CreateRule -Apply`. Een test controleert dat de live-tests alleen die vorm gebruiken.
- Het plan hangt niet af van de machine waarop het wordt gemaakt. Alleen de resolver levert adressen. De tests geven een nepresolver mee. Maak het plan voordat je het toepast: de echte resolver heeft dan nog DNS nodig.
- `Get-RiseFirewallRules` laadt de `*.json`-bestanden direct in de map, niet in submappen. Het geeft de waarde van `localUser` ongecontroleerd door aan `New-NetFirewallRule -LocalUser`.
- De volgorde van het plan is vast: drie profielen (Domain, Private, Public) op uitgaand en inkomend Block, daarna alle vreemde regels weg, daarna de regels van RISE weg en opnieuw maken (gesorteerd op naam). Het plan is zo gemaakt dat opnieuw toepassen dezelfde regels geeft. Voor de regelstappen is dat live gemeten (zie hieronder).
- Een host zonder adres is een fout. Met `-SkipUnresolved` geeft het plan een waarschuwing en slaat het de regel over (of laat alleen de adressen over die wel bekend zijn). De VM blijft dan dicht: dat is de veilige kant.
- `-ProfileApps` (alias `-Packs`) laat regels van andere pakketten weg. Een regel van een pakket krijgt de eigenschap `pack` als het bestand in een map `packs` staat.
- `Get-RiseEdgeFirewallRules` maakt de regels voor de websites van het profiel: exacte hosts, TCP 443, gebonden aan `msedge.exe` (standaardpad van de stabiele versie), in blokken van 50 hosts (`rise-edge-sites-1`, `-2`, ...).
- **Het platform is alleen voor `base.json`.** Een regel van een pakket of van Edge mag de metadata-service (169.254.169.254), de WireServer (168.63.129.16), het bereik 169.254.0.0/16 en het bereik 127.0.0.0/8 niet noemen, en ook geen bereik dat er een deel van insluit (bijvoorbeeld 168.63.0.0/16 of 0.0.0.0/0). In IPv6 gaat het om `::1`, `fe80::/10` en IPv4-adressen in IPv6-schrijfwijze (`::ffff:0:0/96`). `Get-RiseFirewallRules` weigert zo'n regel bij het laden en `Get-RiseFirewallPlan` weigert hem bij het maken van het plan. Het plan weigert ook als de resolver een host omzet naar zo'n adres (de resolver kan een naam naar een platformadres laten wijzen), ook met `-SkipUnresolved`. Reden: standaard dicht beschermt niet tegen een expliciete toestemming.
- Om dezelfde reden geldt een toestemming buiten `base.json` zonder hosts of adressen als te ruim: ze zou voor elk adres gelden. Ze wordt geweigerd. `base.json` mag dat wel (DNS en DHCP noemen geen adres) en een blokregel ook. Alleen een bestand dat precies `base.json` heet en niet in een map `packs` staat, telt als base.
- Zet het resultaat van deze functies altijd in `@()`.

## Besluiten

- Er is geen blokregel voor studenten en geen regel per gebruiker (`localUser`). In Windows Firewall wint een blokregel van een toestemming. Een voorwaarde op de groep Users zou ook SYSTEM raken en de gastagent breken. De bescherming is: standaard dicht, plus toestemmingen die aan een service zijn gebonden. Een test controleert dat `base.json` geen blokregel heeft.
- Het ontwerp (besluit 7) noemt ook een expliciete blokregel voor studenten. Dat is hier bewust niet gedaan. Of een regel per gebruiker op uitgaand verkeer werkt, is niet gemeten (proef 5).
- DNS (UDP en TCP 53) is gebonden aan de DNS Client-service (`Dnscache`), want de resolver van Windows vraagt namens de applicaties. Een applicatie met een eigen resolver krijgt dus geen DNS. De DNS-server is `168.63.129.16` of een eigen server van het netwerk, daarom staat er geen adres bij.
- De metadata-service en de WireServer krijgen alleen de services die ze nodig hebben (besluit 7).
- Hosts met een regiocode zijn gegevens, geen code. Er staat er geen in de regels: de AVD-regels zijn niet op een host gericht (zie hieronder).

## Regels in base.json

| Regel | Service | Verkeer | Status |
|---|---|---|---|
| `rise-dns-client-udp`, `rise-dns-client-tcp` | `Dnscache` | poort 53, elk adres | ontwerp §8 |
| `rise-dhcp-client` | `Dhcp` | UDP 67, elk adres | de eerste aanvraag is een broadcast |
| `rise-wireserver-guest-agent` | `WindowsAzureGuestAgent` | TCP 80 en 32526 naar 168.63.129.16 | Learn: de VM-agent gebruikt de WireServer |
| `rise-wireserver-rdagent` | `RdAgent` | idem | idem |
| `rise-imds-guest-agent` | `WindowsAzureGuestAgent` | TCP 80 naar 169.254.169.254 | binding is een aanname (proef 5) |
| `rise-imds-avd-agent` | `RDAgentBootLoader` | idem | staat in de lijst van de session host op Learn; binding is een aanname (proef 5) |
| `rise-azure-https-guest-agent` | `WindowsAzureGuestAgent` | TCP 443, elk adres | Run Command, extensies, Entra-join: zie open punten |
| `rise-avd-agent-https` | `RDAgentBootLoader` | TCP 443, elk adres | AVD-hosts met jokertekens: zie open punten |
| `rise-avd-session-https` | `TermService` | TCP 443, elk adres | aanname (proef 5) |
| `rise-avd-turn-optional` | `TermService` | UDP 3478 naar 51.5.0.0/16 | optioneel (TURN); zonder deze regel gaat AVD via TCP; aanname (proef 5) |
| `rise-activation-kms` | `sppsvc` | TCP 1688 naar `azkms.core.windows.net` | host wordt omgezet; aanname (proef 5) |
| `rise-cert-root-update` | `CryptSvc` | TCP 80 naar `ctldl.windowsupdate.com` | host wordt omgezet; aanname (proef 5) |

De regel voor TURN is optioneel. Zonder deze regel gaat AVD via TCP.

## Hosts uit het ontwerp (§8) en hun regel

| Host of groep | Regel of status |
|---|---|
| `*.wvd.microsoft.com`, `*.service.windows.cloud.microsoft`, `*.windows.cloud.microsoft`, `*.windows.static.microsoft` | Jokertekens kunnen niet in een regel van de VM. Learn geeft voor AVD geen IP-bereiken. `rise-avd-agent-https` laat de agent daarom TCP 443 naar elk adres doen. De grens op hostnaam ligt bij de netwerkbeheerder. |
| `mrsglobalsteus2prod.blob.core.windows.net` (regiocode), `wvdportalstorageblob.blob.core.windows.net`, `catalogartifact.azureedge.net` | Vallen onder `rise-avd-agent-https`, voor zover de agent het verkeer maakt. Niet gemeten (proef 5). |
| `enterpriseregistration.windows.net`, `pas.windows.net` (Entra-join) | Vallen onder `rise-azure-https-guest-agent`, voor zover de gastagent of een kindproces het verkeer maakt (zie open punten). Een regel op alleen deze hosts voegt niets toe zolang die regel bestaat. |
| `azkms.core.windows.net` | `rise-activation-kms`. |
| `ctldl.windowsupdate.com` | `rise-cert-root-update`. |
| `login.microsoftonline.com`, `oneocsp.microsoft.com`, `www.microsoft.com` en verwante certificaathosts | Niet in de gegevens: welke service ze opvraagt, is niet vastgesteld. Open punt. |
| `*.prod.warm.ingest.monitor.core.windows.net`, `gcs.prod.monitoring.core.windows.net` | Niet in de gegevens: het monitoringprogramma is niet vastgesteld. Open punt. |
| 168.63.129.16 en 169.254.169.254 | De regels voor WireServer en metadata-service hierboven. |

## Live gemeten

De live-test `Live-Firewall-Rules.vm.ps1` past alleen de regelstappen toe (`RemoveRiseRules` en `CreateRule`, via `-OnlySteps`). Dat doet hij op de wegwerp-runner van GitHub (Windows Server 2025, gemeten op 21 december 2026), in de workflow `image-live-tests.yml`, nooit lokaal. Hij maakt de 13 regels van `base.json` en 1 regel voor Edge, met een nepresolver (10.x-adressen). De profielen gaan nooit dicht en vreemde regels worden nooit aangeraakt.

| Onderwerp | Uitkomst |
|---|---|
| Regels | Elke regel is zo aangemaakt als het plan zegt: service of programma, protocol, poorten, adressen, uitgaand, Allow, alle profielen, geen gebruiker. Ze staan ook in de actieve opslag (`ActiveStore`). |
| Namen van services | `Dnscache`, `Dhcp`, `RdAgent`, `WindowsAzureGuestAgent`, `CryptSvc`, `sppsvc` en `TermService` bestaan op de runner (een Azure-VM). Dat zegt niets over welke service het verkeer maakt. |
| Een service die niet bestaat | `RDAgentBootLoader` bestaat niet op de runner en de regel is toch gemaakt. Een typfout in een servicenaam valt dus niet op bij het toepassen. |
| CIDR | `51.5.0.0/16` komt terug als `51.5.0.0/255.255.0.0`. |
| Opnieuw toepassen | Dezelfde regels, zonder dubbelen. |
| Alleen `RemoveRiseRules` | Haalt alle regels van RISE weg en niets anders. |
| `-WhatIf` | Maakt niets aan. |
| Vreemde regels en profielen | 341 vreemde regels voor en na, de profielen onveranderd. |

### Nog niet gemeten

- Wat uitgaand standaard dicht doet met het verkeer. De runner mag nooit dicht.
- Of verkeer van een service echt onder de regel van die service valt (de service-SID), ook voor kindprocessen.
- Inkomend DHCP en al het echte verkeer van de VM.
- De stappen die uitgaand dichtzetten en vreemde regels weghalen. Die draaien in geen enkele test.

## Open punten

Wat hier staat, is niet vastgesteld. Het is bewust niet als feit in de gegevens gezet.

- **Regels per gebruiker op uitgaand verkeer zijn niet gemeten (proef 5).** Daarom is er geen blokregel en geen `localUser`. Werkt zo'n regel wel, dan kan een latere versie een expliciete blokregel voor studenten toevoegen.
- **Werkt het met uitgaand dicht?** Of de AVD-agent, de extensies en het bijwerken van de agent werken met uitgaand standaard dicht, staat niet vast (ontwerp, besluit 7). Dat geldt voor alle bindingen aan een service. Proef 5 meet het.
- **Kindprocessen.** Of een kindproces van een service (de extensies draaien onder de gastagent) onder de regel van die service valt, is niet vastgesteld. Het gaat onder meer om de Entra-join.
- **Welke service maakt het verkeer?** `TermService` (sessie en TURN), `sppsvc` (activering), `CryptSvc` (certificaten) en `RDAgentBootLoader` (metadata-service) zijn aannames. Dat staat ook in de beschrijving van de regels.
- **Run Command** geeft zijn resultaat via TCP 443 naar Azure. De adresset AzureCloud is geen vaste lijst en staat niet als hosts in de gegevens. `rise-azure-https-guest-agent` laat daarom elk adres toe voor de gastagent. Beperken kan alleen met een lijst die steeds wordt bijgewerkt. Dat is niet gebouwd.
- **Ontbrekende hosts.** Zie de tabel hierboven: `login.microsoftonline.com`, de overige certificaathosts, de hosts voor monitoring, en de controle op netwerkverbinding van Windows (`www.msftconnecttest.com`). DHCPv6 (UDP 547) staat ook niet open.
- **Adressen van hosts.** Het plan zet hosts één keer om. Hosts achter een CDN wisselen van adres. Het ontwerp wil de adressen tijdens de sessie verversen. Dat is niet gebouwd: het plan is opnieuw te maken en opnieuw toe te passen, omdat het de regels van RISE eerst verwijdert.
- **Volgorde bij een fout.** Het plan sluit eerst en maakt daarna de regels. Gaat het toepassen halverwege mis, dan blijft de VM dicht, met alleen de regels die al waren gemaakt. Dat is veilig, maar de VM is dan niet bruikbaar. Het alternatief (eerst de regels maken) laat een VM achter die deels open is.
- **Beleid en lokale opslag.** Beleid (GPO) gaat normaal boven lokale instellingen. Staat de standaardactie van de firewall ook in een beleid, bijvoorbeeld in de basislijn van Microsoft (besluit 17), dan geldt mogelijk niet wat `Set-NetFirewallProfile` in de lokale opslag zet. Het plan raakt alleen de lokale opslag aan, dus ook geen regels uit een beleid. Niet gemeten op dit image. De probe moet de actieve opslag controleren (`-PolicyStore ActiveStore`).
- **Ingebouwde regels.** Een regel die Windows opnieuw maakt, bijvoorbeeld na het aanzetten van een onderdeel, is niet getest. Ook niet: vaste filters van Windows die geen regel in de opslag zijn.
- **Inkomend DHCP.** Het ontwerp laat inkomend verkeer dicht. Een DHCP-antwoord op een aanvraag (UDP 68) hoort bij het kernverkeer van Windows. Niet vastgesteld is of het nog binnenkomt als de ingebouwde inkomende regels weg zijn, zeker na de herstart die de engine na de eerste start doet. Proef 5 meet het. Blokkeert de firewall het antwoord, dan past een inkomende toestemming voor de service `Dhcp` (UDP, bronpoort 67) binnen het schema.
- **Toepassen is maar deels getest.** `Invoke-RiseFirewallPlan -Apply` draait in geen enkele gewone test, want dat verandert de firewall van de machine. De live-test op de wegwerp-runner meet alleen de stappen voor regels (zie Live gemeten). De stappen die uitgaand dichtzetten en andere regels weghalen mogen daar nooit draaien: `-OnlySteps` weigert ze.
- **Edge.** Het standaardpad van `msedge.exe` is het pad van de stabiele versie volgens Learn. Een andere versie of een ander pad vraagt `-Program`.
- **Het platform, voor pakketten en Edge.** De controle werkt op adressen. Een host die niet via de resolver van het plan wordt omgezet, bijvoorbeeld omdat DNS na het dichtgaan anders antwoordt dan op het moment van het plan, valt buiten de controle. De IPv6-bereiken (`::1`, `fe80::/10`, `::ffff:0:0/96`) zijn afgeleid, niet uit Learn: Learn noemt voor de metadata-service en de WireServer alleen IPv4-adressen. Of Windows Firewall een regel naar een IPv4-adres in IPv6-schrijfwijze (`::ffff:a.b.c.d`) als het IPv4-adres behandelt, is niet gemeten; het is daarom geweigerd. De regel dat een toestemming buiten `base.json` hosts of adressen noemt, is een gevolg van dezelfde redenering en is niet gemeten. Een profiel met een host die naar het platform wijst, laat het plan falen: `apply-profile.ps1` stopt dan met `-Apply` en geeft zonder `-Apply` een waarschuwing (gelezen in de code van de runtime, niet gemeten).
