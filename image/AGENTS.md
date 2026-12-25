# Werkafspraken voor image/

Deze map hoort bij het veilige Windows 11-examenimage voor Azure Virtual Desktop. De afspraken van de hele repository staan in `AGENTS.md` in de hoofdmap en gelden hier ook. Dit bestand voegt toe wat alleen voor `image/` geldt.

## Eigendom en samenwerking

Aan RISE werken twee sessies tegelijk: die van de engine en die van het image. Om conflicten te voorkomen heeft elk pad één eigenaar.

- De image-sessie is eigenaar van `image/**`, van `.github/workflows/image-*.yml` en van nieuwe bestanden onder `docs/image/`.
- De RISE-sessie is eigenaar van al het andere: `src/`, `tests/`, `tools/`, `deploy/`, de bestaande bestanden in `docs/`, `.github/workflows/ci.yml`, `.github/workflows/codeql.yml`, `README.md`, `AGENTS.md` en `Rise.sln`.
- Wijzig niets in een pad van de ander. Heb je daar een wijziging nodig, vraag die dan aan met een bericht met de exacte tekst. De eigenaar van het pad voert haar zelf door.
- Werk op een branch `image/<onderwerp>`, open een PR en laat CI groen worden. Merge met squash na een rebase op `origin/main`. Push nooit direct naar `main`.
- Azure-jobs van het image gebruiken `concurrency: group: rise-azure` met `cancel-in-progress: false`. De proef-workflow van de engine draait in een eigen wachtrij (`rise-azure-engine`) en blijft uit de regio's in `image/config`, zodat een image-run en een proef tegelijk mogen draaien. Het quotum geldt per regio (20 vCPU per regio). Een regio die in een configuratie staat, telt automatisch als regio van het image.
- Annuleer een Azure-run van het image niet in de verwachting dat hij stopt: de job heeft `always()` op jobniveau, zodat de opruiming altijd compleet is, en daardoor stopt een gewone annulering de lopende stap niet (gemeten door de proef-workflow van de engine). Een geforceerde annulering (`gh run cancel --force`) is de noodstop en slaat volgens de documentatie het opruimen over; draai daarna een herstelrun (mode `cleanup`, `cleanup_older_than_hours` 0). Zie `image/build/README.md`, de alinea 'Annuleren en een stap die de tijd overschrijdt'.

## Azure

- Alles wat in Azure iets maakt of wijzigt, loopt via een workflow met de environment `azure-proof` en OIDC. Vanaf een werkplek of een runner zonder die goedkeuring maak je niets in Azure.
- Een proef of build telt mee in het plafond van de repository: hoogstens 20 VM's per proef en 100 USD voor alle proeven samen.
- Resource groups van het image heten `rg-rise-...` of `rg-riseproof-image-...` en hebben de tag `rise-owner=rise`, zodat het verwijderscript ze herkent.

## Geheimen, ID's en publiek

- Deze repository is publiek en moet dat blijven. Een private repository is niet toegestaan.
- Geen geheimen, wachtwoorden, sleutels of tokens in de repository. Azure-toegang loopt via GitHub-secrets in de environment en via een federated identity (OIDC).
- Geen echte subscription-, tenant-, client- of andere Azure-ID's en geen persoonlijke paden of adressen. Testdata gebruikt GUID's met nullen.
- Logs en artifacts van een publieke repository kan iedereen lezen. Een workflow bewaart alleen rapporten waaruit ID's zijn verwijderd. Ruwe logboeken van een VM gaan nooit als artifact naar buiten.

## Code

- Scripts die op de VM draaien (`image/payload`) draaien in Windows PowerShell 5.1, zonder extra modules, en bevatten alleen ASCII. Ze hebben een plan-modus die opschrijft wat ze zouden doen zonder het te doen.
- Een script van de VM heeft in `param()` geen standaardwaarde met `$PSScriptRoot`, `$PSCommandPath`, `$MyInvocation`, een relatief pad of een functie van de RISE-modules: onder `-File` (een mens op een VM zonder beleid, een oudere opdracht) is `$PSScriptRoot` in Windows PowerShell 5.1 daar nog leeg (het script stopt dan voor het iets schrijft). Zo'n standaard staat in het scriptlichaam (zie `image/payload/README.md`, 'Geen `$PSScriptRoot` in `param()`'). `Test-ScriptParamDefaults.vm.ps1` en `Live-ScriptEntry.vm.ps1` controleren dit.
- De taak, Run Command en de extensies starten een script van de VM met de call-operator (`powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "& '<pad>' <argumenten>"`, in code `New-RiseScriptCommandLine`), nooit met `-File`: onder een gehandhaafd beleid weigert `-File` een script dat in een andere taalmodus is gedefinieerd (zie `image/payload/README.md`, 'Een script van de VM starten'). `Test-RuntimeScriptEntry.vm.ps1` controleert dit.
- De gewone tests (`Test-*.ps1` en `Test-*.vm.ps1`) draaien in die plan-modus en veranderen niets aan de machine waarop ze draaien. Ze draaien ook lokaal op een werkplek.
- Tests die echt iets op Windows toepassen, zoals AppLocker-regels of firewallregels voor een tijdelijke student, staan in `image/tests/live/` en heten `Live-*.ps1`. Ze draaien alleen in de workflow `image-live-tests.yml` op de wegwerp-runner van GitHub, nooit op een werkplek en nooit lokaal. Gehandhaafde applicatiecontrole en een firewall die uitgaand standaard blokkeert zijn ook daar verboden, want dat breekt de runner zelf. Applicatiecontrole in auditmodus mag wel. Eén uitzondering voor de firewall, op opdracht van de eigenaar: `Live-Firewall-Closing.vm.ps1` zet uitgaand een paar minuten dicht om de transactie van de firewall te meten (zie `image/policy/firewall/README.md`), met een compensatieregel die het overige IPv4-verkeer van de runner toestaat, een bewaker (een taak als SYSTEM, los van het script) die uitgaand na een paar minuten terugzet, het terugdraaien van de transactie zelf en een `finally`. `Test-RisePolicyLive.vm.ps1` dwingt af dat alleen dat bestand dat mag, en alleen zo. Elke live test laadt `image/tests/live/LiveGuard.ps1` en roept als eerste stap `Assert-LiveEnvironment` aan; die weigert op een werkplek. De hygiënetest dwingt dat af. `image/tests/Run-LiveTests.ps1` draait ze en is alleen bedoeld voor de workflow.
- Scripts voor de repository zelf (`image/tools`, `image/build`, `image/tests`) draaien in PowerShell 7.
- Gebruik alleen Microsoft-technologie en ingebouwde onderdelen van Windows. Haal geen pakketten uit publieke registries.
- Gebruik geen mappen met de namen `bin`, `obj`, `.vs`, `testresults`, `scratch`, `node_modules` of `__pycache__` en geen bestanden `*.log`, `*.jsonl`, `*-report.json` of `*-ledger*`. De publicatiescan slaat ze over. Een test controleert dit.
- Publieke GUID's van Microsoft (zoals de regels van Attack Surface Reduction) staan met uitleg in `image/policy/public-guids.txt`. Andere GUID's dan die lijst en GUID's met nullen komen niet in de repository.
- Commits krijgen het noreply-adres van GitHub als auteur en committer (`<nummer>+<login>@users.noreply.github.com`), nooit een werk- of privéadres. Zet dat vóór je eerste commit met `git config --local`.
- Tests: `pwsh -File image\tests\Run-AllTests.ps1`. Het script vindt zelf elk bestand `Test-*.ps1` (pwsh) en `Test-*.vm.ps1` (Windows PowerShell 5.1, zoals op de VM). Je hoeft het niet aan te passen om een test toe te voegen.
- Schrijf alleen commentaar waar de code uitleg nodig heeft.

## Documentatie

- Gewoon, correct Nederlands en korte zinnen. Engelse vaktermen blijven Engels.
- Schrijf alleen wat klopt. Wat niet gemeten is, staat erbij als aanname of als open punt.
