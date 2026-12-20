# Werkafspraken voor deze repository

Deze afspraken gelden voor iedereen die aan RISE werkt, mensen en AI-assistenten.

## Azure

- Alles wat dit project in Azure uitrolt of test, gaat via een pipeline (een workflow in `.github/workflows`). Vanaf een werkplek wordt niets aangemaakt, gewijzigd of verwijderd in Azure, dus ook niet met `az`, `rise-run` of een script. Een uitzondering bestaat alleen op uitdrukkelijke opdracht van de eigenaar, bijvoorbeeld de eenmalige installatie van de identiteit voor de pipeline of een handmatige proef in de portal.
- Een workflow die Azure gebruikt, meldt zich aan via OpenID Connect (OIDC), zonder opgeslagen wachtwoord. De Azure-job start pas na goedkeuring van de eigenaar in een GitHub-environment. Voor proeven is dat `azure-proof`.
- Alleen lezen mag, bijvoorbeeld een lijst opvragen om de stand te controleren.
- Een Azure-proef maakt in totaal hoogstens 20 VM's, de build-, test- en vervangende VM's meegeteld, en blijft binnen het quota van elke regio en VM-familie. De controle in de huidige code telt alleen VM-namen en is daarom nog geen harde grens (zie de README). Een proef vraagt nooit een quotaverhoging aan.

## Geheimen en ID's

- Geen geheimen, wachtwoorden of sleutels in de repository.
- Geen echte subscription-, tenant-, client- of request-ID's en geen persoonlijke paden of adressen. In de testdata staan GUID's met nullen, zoals `00000000-0000-0000-0000-000000000101`.
- Logs en artifacts van een publieke repository kan iedereen lezen. Een pipeline houdt ID's uit de logs en uploadt alleen rapporten waaruit ID's en andere gevoelige gegevens zijn verwijderd.

## Code

- In `Rise.Core` zijn de planner en de beslislogica zuiver: dezelfde invoer geeft dezelfde uitkomst, zonder neveneffecten. Alles wat iets buiten de eigen opslag doet, zit achter een interface (zie `PORTS.md`). `TickRunner` voert die neveneffecten alleen via interfaces uit.
- Bouwen en testen met de .NET 10 SDK, taalversie C# 14. Waarschuwingen zijn fouten.

```text
dotnet build Rise.sln -c Release
dotnet test Rise.sln -c Release
dotnet format Rise.sln --verify-no-changes
```

## Documentatie

- Gewoon, correct Nederlands en korte zinnen. Engelse vaktermen blijven Engels (engine, pool, failover, tag, queue, subscription, resource group, host pool, logs, replica).
- Schrijf alleen wat klopt. Wat niet gemeten of niet bewezen is, staat erbij als aanname of als open punt.
