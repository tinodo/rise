# register-host.ps1 - registreert de session host bij Azure Virtual Desktop zonder de DSC-extensie
# (op de VM: C:\RISE\bin\register-host.ps1). De extensie van de engine roept dit script aan en geeft het
# registratietoken mee als beschermde instelling.
# Volgorde (Learn: 'Add session hosts to a host pool', tabblad Command line):
#   msiexec /i <agent.msi> /quiet /norestart REGISTRATIONTOKEN=<token>
#   msiexec /i <bootloader.msi> /quiet /norestart
# Daarna controleert het script de echte registratiestatus (Learn: 'Troubleshoot Azure Virtual Desktop Agent Issues'):
# in HKLM\SOFTWARE\Microsoft\RDInfraAgent is IsRegistered 1 en RegistrationToken leeg. Geinstalleerd is niet geregistreerd:
# zonder die status slaagt het script niet, ook niet als beide MSI's er al stonden.
# Het script herstart de machine nooit: de engine herstart de VM nadat de extensie is geslaagd.
# Het token wordt nergens getoond of weggeschreven: niet in de uitvoer, niet in het logboek en niet in
# een foutmelding. Zonder -Apply is dit een plan: de commando's staan er met <token> in plaats van het token.
# Het script weigert te draaien als de eerste start niet is geslaagd, als Windows Installer logt, en als de
# opdrachtregel van nieuwe processen in het beveiligingslogboek komt (het token staat op de opdrachtregel van msiexec).
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $RegistrationToken,
    [string] $AgentMsi,
    [string] $BootLoaderMsi,
    [string] $Root = 'C:\RISE',
    [string] $LibPath,
    [ValidateRange(0, 3600)] [int] $RegistrationTimeoutSeconds = 300,
    [ValidateRange(1, 300)] [int] $RegistrationPollSeconds = 5,
    [switch] $Apply,
    [hashtable] $Providers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# De extensie start dit script met de call-operator (README, 'Een script van de VM starten'), niet met -File. Onder -File is in een script met [CmdletBinding()] $PSScriptRoot onder Windows PowerShell 5.1 nog leeg
# in de standaardwaarden van param() (PowerShell/PowerShell #4688). Daarom staat de standaardwaarde van -LibPath hier. Zie image/payload/README.md, 'Geen $PSScriptRoot in param()'.
if ([string]::IsNullOrEmpty($LibPath)) { $LibPath = Join-Path $PSScriptRoot 'lib' }

Import-Module -Name (Join-Path $LibPath 'RiseVm.psm1') -Force -Global -DisableNameChecking -ErrorAction Stop
Set-RiseRoot -Path $Root
Add-RiseRedaction -Secret $RegistrationToken

$script:Lines = New-Object System.Collections.Generic.List[string]

function Add-Line {
    param([string] $Text)
    [void] $script:Lines.Add((ConvertTo-RiseAscii -Text (Protect-RiseText -Text $Text -Redact @($RegistrationToken)) -MaxLength 400))
}

function Get-Provider {
    param([string] $Name, [scriptblock] $Default)
    if ($null -ne $Providers -and $Providers.ContainsKey($Name) -and $null -ne $Providers[$Name]) { return $Providers[$Name] }
    return $Default
}

# De huidige registratiestatus, zonder te wachten. Een lezer die faalt, geeft 'unreadable'.
function Get-RegistrationVerdict {
    $reader = Get-Provider 'RegistrationReader' { Get-RiseHostRegistrationState }
    $state = $null
    try { $state = & $reader } catch { $state = $null }
    return (Test-RiseHostRegistered -State $state)
}

function Invoke-Register {
    if ($Apply) { Start-RiseLog -Name 'register-host' }
    try {
        $mode = 'plan'
        if ($Apply) { $mode = 'apply' }
        Add-Line ('register-host.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets gewijzigd; met -Apply installeert het script de agent.' } else { '' }))

        $tokenCheck = Test-RiseRegistrationToken -Token $RegistrationToken
        if (-not $tokenCheck.Valid) {
            Add-Line ('FOUT: het registratietoken is niet bruikbaar (' + $tokenCheck.Reason + ').')
            Write-RiseLog -Message ('token niet bruikbaar: ' + $tokenCheck.Reason) -Level ERROR
            return 1
        }

        $firstBoot = Read-RiseJsonSafe -Path (Get-RisePath -Name FirstBootFile)
        if (-not (Test-RiseObject $firstBoot) -or ((Get-RisePropertyValue $firstBoot 'result') -cne 'success')) {
            Add-Line 'FOUT: de eerste start is niet geslaagd (state\first-boot.json); de host wordt niet geregistreerd.'
            Write-RiseLog -Message 'eerste start niet geslaagd; registratie geweigerd' -Level ERROR
            return 1
        }

        $problems = Get-RiseMsiLoggingProblems -Reader (Get-Provider 'PolicyReader' $null)
        if (@($problems).Count -gt 0) {
            Add-Line ('FOUT: Windows Installer logt (' + (@($problems) -join ',') + '); het token zou in een logbestand kunnen komen.')
            Write-RiseLog -Message ('installatie geweigerd: ' + (@($problems) -join ',')) -Level ERROR
            return 1
        }

        # Het token staat op de opdrachtregel van msiexec. Met 'Include command line in process creation events' aan komt die
        # opdrachtregel in gebeurtenis 4688 van het beveiligingslogboek (zodra 'Audit Process Creation' ook aan staat).
        $auditProblems = Get-RiseCommandLineAuditingProblems -Reader (Get-Provider 'AuditReader' $null)
        if (@($auditProblems).Count -gt 0) {
            Add-Line ('FOUT: ' + (@($auditProblems) -join ',') + ': de opdrachtregel van nieuwe processen komt (of kan komen) in het beveiligingslogboek (Policies\System\Audit\ProcessCreationIncludeCmdLine_Enabled); het token staat op de opdrachtregel van msiexec. De host wordt niet geregistreerd.')
            Write-RiseLog -Message ('registratie geweigerd: ' + (@($auditProblems) -join ',')) -Level ERROR
            return 1
        }

        $vendor = Get-RisePath -Name Vendor
        $agent = $AgentMsi
        $bootLoader = $BootLoaderMsi
        try {
            if (-not $agent) { $agent = Find-RiseVendorMsi -Directory $vendor -Pattern 'Microsoft.RDInfra.RDAgent.Installer-x64*.msi' }
            if (-not $bootLoader) { $bootLoader = Find-RiseVendorMsi -Directory $vendor -Pattern 'Microsoft.RDInfra.RDAgentBootLoader.Installer-x64*.msi' }
        }
        catch {
            Add-Line ('FOUT: installatiebestand van de agent: ' + $_.Exception.Message)
            return 1
        }
        foreach ($path in $agent, $bootLoader) {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
                Add-Line ('FOUT: installatiebestand ontbreekt: ' + $path)
                return 1
            }
        }

        $installedList = & (Get-Provider 'InstalledProducts' { Get-RiseInstalledProductNames })
        $installed = @($installedList)
        $agentInstalled = @($installed | Where-Object { $_ -eq 'Remote Desktop Services Infrastructure Agent' }).Count -gt 0
        $bootLoaderInstalled = @($installed | Where-Object { $_ -eq 'Remote Desktop Agent Boot Loader' }).Count -gt 0

        $agentProperties = @('REGISTRATIONTOKEN=' + $RegistrationToken)
        Add-Line ('1. ' + (Get-RiseMsiCommandText -MsiPath $agent -Properties @('REGISTRATIONTOKEN=<token>')) + $(if ($agentInstalled) { ' (staat er al: wordt overgeslagen)' } else { '' }))
        Add-Line ('2. ' + (Get-RiseMsiCommandText -MsiPath $bootLoader) + $(if ($bootLoaderInstalled) { ' (staat er al: wordt overgeslagen)' } else { '' }))
        Add-Line ('3. Controleert de registratiestatus in HKLM\SOFTWARE\Microsoft\RDInfraAgent (IsRegistered 1 en RegistrationToken leeg), hoogstens ' + $RegistrationTimeoutSeconds + ' seconden, elke ' + $RegistrationPollSeconds + ' seconden. Zonder die status is het script mislukt, ook als agent en boot loader er al stonden.')
        Add-Line '4. Geen herstart: de engine herstart de VM na het succes van de extensie.'
        if (-not $Apply) {
            $current = Get-RegistrationVerdict
            Add-Line ('Registratiestatus nu: ' + $current.Reason + '.')
            return 0
        }

        $runner = Get-Provider 'Runner' $null
        $timeout = 900
        if (-not $agentInstalled) {
            $arguments = @{ MsiPath = $agent; Properties = $agentProperties; Redact = @($RegistrationToken); TimeoutSeconds = $timeout }
            if ($null -ne $runner) { $arguments['Runner'] = $runner }
            $code = Invoke-RiseMsiInstall @arguments
            Write-RiseLog -Message ('agent: msiexec gaf code ' + $code)
            if (-not (Test-RiseMsiExitCode -ExitCode $code)) {
                Add-Line ('FOUT: de installatie van de agent gaf code ' + $code + '.')
                return 1
            }
        }
        else {
            Write-RiseLog -Message 'agent staat er al; overgeslagen'
        }
        if (-not $bootLoaderInstalled) {
            $arguments = @{ MsiPath = $bootLoader; Redact = @($RegistrationToken); TimeoutSeconds = $timeout }
            if ($null -ne $runner) { $arguments['Runner'] = $runner }
            $code = Invoke-RiseMsiInstall @arguments
            Write-RiseLog -Message ('boot loader: msiexec gaf code ' + $code)
            if (-not (Test-RiseMsiExitCode -ExitCode $code)) {
                Add-Line ('FOUT: de installatie van de boot loader gaf code ' + $code + '.')
                return 1
            }
        }
        else {
            Write-RiseLog -Message 'boot loader staat er al; overgeslagen'
        }

        # Geinstalleerd is niet geregistreerd. De agent registreert zich bij het starten; Learn noemt geen tijd, dus de wachttijd
        # is een bovengrens. Dit geldt ook voor een tweede poging waarin beide MSI's er al stonden.
        $waitArguments = @{ TimeoutSeconds = $RegistrationTimeoutSeconds; PollSeconds = $RegistrationPollSeconds }
        $readerProvider = Get-Provider 'RegistrationReader' $null
        if ($null -ne $readerProvider) { $waitArguments['Reader'] = $readerProvider }
        $sleepProvider = Get-Provider 'Sleep' $null
        if ($null -ne $sleepProvider) { $waitArguments['Sleep'] = $sleepProvider }
        $nowProvider = Get-Provider 'Now' $null
        if ($null -ne $nowProvider) { $waitArguments['Now'] = $nowProvider }
        $registration = Wait-RiseHostRegistration @waitArguments
        Write-RiseLog -Message ('registratiestatus: ' + $registration.Reason + ' na ' + $registration.Polls + ' controle(s)')
        if (-not $registration.Registered) {
            if ($agentInstalled -and $bootLoaderInstalled) {
                Add-Line ('FOUT: registration-not-confirmed: agent en boot loader stonden er al, maar de host is niet geregistreerd (' + $registration.Reason + '). Dit script herregistreert niet.')
            }
            else {
                Add-Line ('FOUT: registration-not-confirmed: agent en boot loader zijn geinstalleerd, maar de host is niet geregistreerd binnen ' + $RegistrationTimeoutSeconds + ' seconden (' + $registration.Reason + ').')
            }
            return 1
        }
        if ($agentInstalled -and $bootLoaderInstalled) {
            Add-Line 'Agent en boot loader stonden er al en de host is geregistreerd (IsRegistered 1, RegistrationToken leeg). Niets te doen.'
        }
        else {
            Add-Line 'Agent en boot loader zijn geinstalleerd en de host is geregistreerd (IsRegistered 1, RegistrationToken leeg). De engine herstart de VM.'
        }
        return 0
    }
    catch {
        $message = Protect-RiseText -Text ('' + $_.Exception.Message) -Redact @($RegistrationToken)
        $Error.Clear()
        Write-RiseLog -Message ('registratie mislukt: ' + $message) -Level ERROR
        Add-Line ('FOUT: ' + (ConvertTo-RiseAscii -Text $message -MaxLength 200))
        return 1
    }
    finally {
        Stop-RiseLog
    }
}

$exitCode = Invoke-Register
foreach ($line in $script:Lines) { Write-Output $line }
exit $exitCode
