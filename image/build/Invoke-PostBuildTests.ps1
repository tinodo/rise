function Invoke-PostBuildTests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Context
    )

    # HAAKPUNT voor de test-VM, het controlescript, de rooktest en de aanvalstest (besluit 15).
    # De build roept deze functie alleen aan als RISE_POSTBUILD_TESTS in de workflow op 'true' staat.
    # Een volgende bijdrage vervangt dit lichaam. Het resultaat is een object met:
    #   Passed   true als alle tests slaagden; anders stopt de build
    #   TestVms  lijst met objecten Size en Minutes, zodat de samenvatting de VM's en de kosten meetelt
    #   Lines    korte regels voor de samenvatting, zonder ID's
    # Context heeft Config, ImageVersion, Versions (gallery en versie per gallery) en WorkDirectory.
    throw 'De teststap na de build (test-VM, controlescript, rooktest en aanvalstest) is nog niet gebouwd. Zet RISE_POSTBUILD_TESTS op false.'
}
