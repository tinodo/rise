# Prepare-Capture.ps1 - het laatste script voor het vastleggen van het image, voor de bouwmethode zonder Image Builder. De
# orchestrator roept het aan met Run Command (als SYSTEM), nadat de lockdown klaar is en nadat hij de Azure-extensies heeft
# verwijderd. Windows PowerShell 5.1, alleen ASCII, geen modules en geen Reflection.Emit. Add-Type alleen voor de native hulpklasse (de strategie StartProcess, ook in de gewone Capture, en
# de LOGONPROBE; zie hieronder); de strategieen Account en TaskS4U van een geslaagde Capture gebruiken het niet.
#
# TWEE FASEN, omdat de build na de lockdown de VM herstart (de pakketten en de lockdown laten een herstart achter; zonder herstart
# weigert de fase Capture met reboot-pending):
#   -Phase Mark (voor de herstart): schrijft de markering C:\RISE\state\build-vm.marker. De taak RISE First Boot staat op de bouw-VM
#     en draait bij die herstart (bij het opstarten, na 30 seconden). Zonder markering zou first-boot.ps1 daar een eerste start
#     proberen: wachten op de Entra-join (tot 20 minuten), state en een logboek schrijven, de taak laten herhalen, en dan falen de
#     controles hieronder. Met de markering doet first-boot.ps1 niets en schrijft het niets, en de taak blijft staan. De fase
#     controleert eerst dat er van de eerste start nog niets is, toont wat er aan herstart openstaat en schrijft dan de markering.
#     Laatste regel RISE-MARK {"ok":true,"marked":true} (afsluitcode 0) of RISE-MARK {"ok":false,"reason":"<code>"} (1); een plan
#     geeft RISE-MARK {"ok":true,"plan":true}.
#   -Phase Capture (standaard, na de herstart): eist de markering, doet de controles en het vastleggen hieronder, en haalt de
#     markering als laatste weg voor de taak met sysprep start. De markering is geen onderdeel van het image: een markering die in
#     het image blijft, laat de examen-VM nooit een eerste start doen. Daarom is er een eindcontrole (build-marker-left) en meldt de
#     probe op de test-VM een markering met de check buildMarkerAbsent.
#   -Phase Diagnose -Part 1..6: alleen lezen (geen enkele wijziging op de VM, ook niet met -Apply). Elk deel is hoogstens 3300 bytes ASCII met de
#     resultaatregel RISE-DIAGNOSE {"ok":true,"part":<n>}: 1 het statusbestand, 2 setupact.log, 3 setuperr.log en CBS.log, 4 processen, taken en
#     diensten, 5 gebeurtenissen van de laatste 30 minuten, 6 aanmelding en taak (de gebeurtenissen van de taak, Security 4624/4625/4648, de controle
#     op aanmelden, de gegevens van de taak, de aanmeldrechten, de vlaggen van de accounts en de leden van Administrators). Zie hieronder en README
#     'Diagnose en laboratorium'.
#
# STRATEGIE (-Strategy, alleen in de fase Capture): sysprep draait in een gebruikerscontext en niet als SYSTEM (Learn: Sysprep Overview). De gewone Capture (zonder -Lab) kent drie
# strategieen, de productieset: Account (de standaard van het script: een taak als het tijdelijke account, logontype Password, of S4U met -TaskLogonType), TaskS4U (een taak met
# logontype S4U; het wachtwoord gaat bij het registreren mee en wordt niet bewaard) en StartProcess (geen taak: LogonUser, LoadUserProfile en CreateProcessAsUser als het tijdelijke
# account, vanuit deze SYSTEM-sessie). De pipeline geeft altijd een strategie mee (buildVm.sysprepStrategy, standaard StartProcess). Gemeten op een kale Azure-VM (control-run): Account en TaskS4U
# startten daar nooit een proces (sysprep-not-started) en StartProcess slaagde; Account en TaskS4U blijven kiesbaar, maar starten op die VM niet. Elke strategie van de productieset doet ALLE
# controles hieronder, maakt zelf het tijdelijke account (met een sterk willekeurig wachtwoord dat nergens wordt getoond of gelogd), gebruikt dezelfde wachtlus (vroege afbreking
# sysprep-not-started, time-out, statusregels), haalt de markering als laatste voor de start weg, eist IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE als bewijs en ruimt proces (StartProcess:
# eerst UnloadUserProfile), profiel en account op. De overige strategieen (AccountXaml, System, TaskBuiltinAdmin en StartProcessBuiltinAdmin) bestaan alleen in het laboratorium: zonder
# -Lab geven ze strategy-needs-lab. Er is GEEN keten van strategieen: dit script probeert nooit een tweede. Na een gestarte sysprep die mislukt of verloopt is de VM onbruikbaar; bij
# sysprep-not-started is sysprep niet gestart en dus niets gegeneraliseerd. De resultaatregel noemt de gebruikte strategie.
#
# WAARNEMING (run 5: sysprep bleef 1200 seconden op IMAGE_STATE_COMPLETE zonder iets in de logboeken): tijdens het wachten schrijft het script elke 30
# seconden een statusregel WACHT (ImageState, taak, het proces sysprep met CPU, threads en kinderen, de grootte en leeftijd van setupact.log en
# setuperr.log) naar de uitvoer en naar C:\Windows\Temp\rise-capture-status.log (alleen SYSTEM en Administrators; weg bij een geslaagde capture). Bij een
# wachttijd die mislukt verzamelt het VOOR de opruiming de diagnose (processen met eigenaar, thread-staten, sessies, het profiel van het tijdelijke
# account en waarom de logboeken ontbreken; hoogstens 1800 tekens) en schrijft ze na de opruiming. -SysprepTimeoutSeconds is de wachttijd (standaard
# 1200, 120 tot 3000).
#
# SYSPREP START NIET (control-run op een kale VM: de taak als het tijdelijke account bleef de hele tijd op Queued, zonder proces, zonder aanmeldsessie en
# zonder profiel): Queued telt niet als actief. Staat de taak na -StartGraceSeconds (standaard 60, 30 tot 300) nog op Queued, of draait er dan nog geen
# sysprep.exe en bestaat er geen setupact.log of setuperr.log (bij AccountXaml ook geen logboek van het meetscript), dan stopt het wachten met de
# code sysprep-not-started, met de diagnose en de opruiming. Een taak die intussen is geeindigd met een resultaat anders dan 0, 0x41301 en 0x41303
# is direct sysprep-failed, met het resultaat in hex. Is er eenmaal een sysprep-proces gezien, dan geldt weer de gewone wachttijd. Daarbij staat in de
# diagnose waarom een aanmelding kan mislukken: de gegevens van de taak (Get-ScheduledTask en schtasks), de vlaggen van het account, de aanmeldrechten
# (secedit), de leden van Administrators, de controle op aanmelden (auditpol), de gebeurtenissen van de taak (Microsoft-Windows-TaskScheduler/
# Operational) en Security 4624, 4625 en 4648 van de laatste 10 minuten voor het account. In het laboratorium altijd, anders alleen bij een mislukking.
# Dat logboek van de Taakplanner staat standaard uit en de controle op aanmelden is meestal alleen voor succes aan: in het laboratorium of met -TaskEventLog
# zet het script ze VOOR het registreren van de taak tijdelijk aan en in een finally terug naar de oorspronkelijke stand.
#
# LABORATORIUM, alleen voor een weggegooide VM: -Phase Capture -Lab -Strategy <naam> -Apply -WeggegooideVm. Het slaat de RISE-controles
# over, tolereert resten van een eerdere poging (en stopt een draaiende sysprep.exe) en meet wat de strategie doet; alle strategieen gebruiken dezelfde
# wachtlus en dezelfde sysprep-argumenten:
#   Account                   de standaardloop: een taak als het tijdelijke account rise-sysprep, logontype Password;
#   AccountXaml               het tijdelijke account draait eerst een meetscript (de XAML-pakketten van Windows 11 registreren, met limiet per stap) en dan sysprep;
#   TaskS4U                   zoals Account, maar met logontype S4U (het wachtwoord gaat bij het registreren mee en wordt niet bewaard);
#   StartProcess              zonder taak: een proces als het tijdelijke account (rise-sysprep) vanuit deze SYSTEM-sessie, met LogonUser (eerst BATCH, anders INTERACTIVE),
#                             LoadUserProfile, CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop (poging 2 bij 0xC0000142: ACE's voor de logon-SID op het window
#                             station en desktop van de ouder). Niet Start-Process -Credential: Learn (CreateProcessWithLogonW) zegt dat een proces dat als LocalSystem draait, die
#                             API niet kan gebruiken. Een fout (met de Win32-foutcode) staat volledig in de uitvoer (reden process-start-failed);
#   TaskBuiltinAdmin          een taak als het ingebouwde beheerdersaccount (RID 500, gevonden op de SID, nooit op naam), logontype Password, na een nieuw willekeurig
#                             wachtwoord (Set-LocalUser) en zo nodig Enable-LocalUser; het account blijft staan en het profiel dat ontstaat, staat in de uitvoer;
#   StartProcessBuiltinAdmin  zoals StartProcess, maar als het ingebouwde beheerdersaccount;
#   System                    de taak draait als SYSTEM (niet ondersteund door Microsoft; alleen om te meten).
# Zonder -Apply of zonder -WeggegooideVm weigert het.
#
# LOGONPROBE (lab: bij het begin van elke strategie, voor de taak of het proces; Capture: alleen bij een mislukking, voor de opruiming): LogonUser voor het account van de run met
# BATCH, INTERACTIVE en NETWORK, per type gelukt ja of nee, de Win32-foutcode (decimaal en hex) en de duur in ms, en de rechten SeBatchLogonRight, SeInteractiveLogonRight en de
# SeDeny*-rechten (secedit) in dezelfde melding. Het scheidt 'Windows weigert de aanmelding' van 'de Taakplanner start niets'. De fase Diagnose kan het niet (alleen lezen, geen
# wachtwoord). LogonUser en CreateProcessAsUser zijn P/Invoke met Add-Type (Initialize-RiseNative): alleen voor de strategie StartProcess (en StartProcessBuiltinAdmin) en de LOGONPROBE, nooit bij de strategieen Account en TaskS4U
# van een geslaagde Capture, en op een build-VM waar nog geen applicatiecontrole actief is; faalt Add-Type, dan is dat een regel in de uitvoer (de gewone Capture met StartProcess stopt dan vooraf met native-compile-failed,
# zonder iets te wijzigen).
#
# Sysprep draait hier NIET als SYSTEM en ook niet via een taak als SYSTEM: Learn (Sysprep Overview, Unsupported Scenarios) noemt
# dat niet ondersteund. Het script maakt daarom een tijdelijk lokaal account (standaard rise-sysprep, lid van Administrators,
# met een eigen willekeurig wachtwoord dat nergens wordt getoond, gelogd of bewaard), laat een eenmalige taak als dat account (of, bij de strategie StartProcess, een proces dat dit script
# zelf start) sysprep draaien en ruimt taak, proces en account daarna op, ook bij een fout. De taak heeft standaard het logontype Password;
# -TaskLogonType S4U kan ook (het wachtwoord gaat dan bij het registreren mee en wordt niet bewaard). Gemeten op de runner, ook als
# SYSTEM zoals Run Command: beide geven een verhoogd beheerderstoken en laten het profiel van het account geladen achter (hive in
# HKEY_USERS, 0 aanmeldsessies en 0 processen), zodat Win32_UserProfile.Delete het profiel niet kan verwijderen; Windows Search is niet
# de oorzaak. Het profiel van het tijdelijke account blijft dan als losse map (rise-sysprep onder Users) in het image: dat is een
# WAARSCHUWING en geen mislukking (account, taak en ImageState zijn goed). De eerste start van de examen-VM (first-boot.ps1) verwijdert
# zo'n verweesd profiel en de probe controleert dat (captureLeftoverProfile). Met -RequireProfileRemoval is het een mislukking
# (cleanup-profile). Sysprep krijgt geen /shutdown en geen /mode:vm: het script sluit de VM niet af en wacht niet op afsluiten.
# De orchestrator doet az vm deallocate en az vm generalize.
#
# Eerst de controles (er verandert nog niets). Een controle die faalt, stopt het script zonder iets te wijzigen; alle controles
# staan in de uitvoer, de eerste die faalt geeft de reden. Met -Apply wacht het script eerst tot de VM minstens 120 seconden draait
# (de taak RISE First Boot start 30 seconden na het opstarten; de markering mag pas weg als die start voorbij is) en daarna hoogstens
# 300 seconden tot TiWorker.exe (servicing na de herstart) stilstaat:
#   - het proces is 64-bit (een 32-bit PowerShell ziet System32 als SysWOW64 en mist de cmdlets voor lokale accounts);
#   - de lockdown is klaar: C:\RISE\state\lockdown.json bestaat (Lockdown.ps1 schrijft dat bestand als allerlaatste, alleen na
#     een lockdown die volledig slaagde; schema lockdown-state.schema.json);
#   - de markering van de bouw-VM bestaat (state\build-vm.marker; geschreven door de fase Mark);
#   - er is geen openstaande staat van RISE: state bevat niets anders dan lockdown.json en de markering, logs is leeg, er is geen
#     *.rise-tmp en de taak 'RISE First Boot' bestaat, staat aan en draait niet (er is geen Windows-dienst RISE);
#   - C:\RISE-build is weg;
#   - er wacht geen herstart (CBS RebootPending, Windows Update RebootRequired, PendingFileRenameOperations) en er is geen
#     openstaande servicing (CBS RebootInProgress en PackagesPending, een draaiende TiWorker). Faalt een van die twee, dan staan
#     in de uitvoer ook de regels DIAGNOSE herstart: welke CBS-sleutels er zijn (met de eerste pakketten van PackagesPending), de
#     waarden van de sleutel RebootRequired van Windows Update en de eerste 10 vermeldingen van PendingFileRenameOperations (alleen het
#     bronpad, hoogstens 120 tekens, zonder gebruikersnamen en zonder GUID's of SID's), samen hoogstens 1900 tekens;
#   - er staan geen Azure-extensies meer in C:\Packages\Plugins, op Microsoft.CPlat.Core.* na (dat is Run Command zelf). Ze
#     worden bij naam gemeld; de orchestrator verwijdert ze. Dit script verwijdert ze NIET;
#   - geen enkel volume is versleuteld (Learn: Sysprep vraagt volledig ontsleutelde schijven);
#   - de dvd-driver cdrom staat aan (Start = 1; Azure koppelt bij de inrichting een ISO, zonder driver blijft de VM in OOBE);
#   - de Azure VM-agent is aanwezig (de diensten WindowsAzureGuestAgent en RdAgent);
#   - ImageState is IMAGE_STATE_COMPLETE (een andere staat betekent dat Setup niet klaar is of dat sysprep al liep);
#   - er is geen lokaal account en geen profiel(map) dat met rise- begint, behalve het account van dit script zelf (dat wordt
#     eerst opgeruimd): een rest van een eerdere uitvoering blokkeert dus vooraf en niet pas na sysprep;
#   - Administrators hebben het recht Aanmelden als batchtaak en niemand die telt heeft het weigerrecht (de taak loopt als
#     beheerder; zie README: de lockdown laat dat recht ongemoeid);
#   - sysprep.exe bestaat en draait niet al.
# Daarna (alleen met -Apply): wuauserv en usosvc stoppen, de Store-autoupdate uitzetten (HKLM\SOFTWARE\Policies\Microsoft\
# WindowsStore AutoDownload = 2), de WinHTTP-proxy terugzetten, wissen wat sysprep niet mag zien (C:\Windows\Panther, de logs van
# een eerdere sysprep, het cachemapje van Windows Update en de tijdelijke mappen van SYSTEM), de waarde SSLCertificateSHA1Hash onder
# HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp verwijderen als ze bestaat (Learn: Prepare a Windows
# VHD to upload to Azure), het account en de taak maken, als laatste voor de start de markering van de bouw-VM verwijderen, de
# taak starten en wachten tot HKLM\SOFTWARE\Microsoft\Windows\
# CurrentVersion\Setup\State ImageState gelijk is aan IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE (hoogstens 20 minuten). Succes eist ook
# dat de taak en het sysprep-proces zijn geeindigd en dat het resultaat van de taak leesbaar 0 is; draait sysprep nog 2 minuten
# nadat ImageState is bereikt, dan is dat een mislukking (sysprep-still-running) en blijven taak en account staan (de taak wordt
# niet gestopt: de VM mag dan niet worden vastgelegd). Tot slot taak, account en profiel opruimen en controleren dat ImageState
# nog steeds het doel is, dat de markering weg is, dat state en logs schoon zijn en dat er geen rise-account en geen ander
# rise-profiel bestaat (het profiel van het eigen account mag blijven staan, zie boven). Bij een mislukte sysprep staan de staarten van
# setuperr.log en setupact.log (elk hoogstens 600 tekens) en de pakketten uit regels met 0x80073cf2 in de uitvoer. Het script wist
# niets van de VM-agent of van Run Command: geen mappen, geen logboeken, geen scripts.
#
# Zonder -Apply is dit een plan: het leest, toont de controles, telt wat het zou wissen en toont de taak (als XML). De afsluitcode
# is dan 0, ook als een controle faalt.
#
# De laatste regel is altijd het resultaat; de fase Capture noemt daarin de gebruikte strategie (de productieset: Account, TaskS4U of StartProcess):
#   RISE-CAPTURE {"ok":true,"state":"IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE","strategy":"StartProcess"}   (afsluitcode 0)
#   RISE-CAPTURE {"ok":false,"reason":"<code>","strategy":"StartProcess"}                                (afsluitcode 1)
# Een plan geeft {"ok":true,"plan":true,"strategy":"<naam>"} of ok:false met erbij "plan":true. In het laboratorium staat er achter de strategie nog ,"lab":true.
# De fase Diagnose geeft RISE-DIAGNOSE {"ok":true,"part":<n>} of ok:false met een reden; de fase Mark RISE-MARK.
[CmdletBinding(PositionalBinding = $false)]
param(
    [switch] $Apply,
    [ValidateSet('Capture', 'Mark', 'Diagnose')] [string] $Phase = 'Capture',
    [ValidateRange(1, 6)] [int] $Part,
    [ValidateRange(120, 3000)] [int] $SysprepTimeoutSeconds = 1200,
    [ValidateRange(30, 300)] [int] $StartGraceSeconds = 60,
    [switch] $TaskEventLog,
    [switch] $Lab,
    [ValidateSet('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')] [string] $Strategy = 'Account',
    [switch] $WeggegooideVm,
    [string] $Root = 'C:\RISE',
    [string] $StagingRoot = 'C:\RISE-build',
    [string] $WindowsDirectory,
    [string] $PackagesRoot,
    [string[]] $TempDirectory,
    [string] $TaskName = 'RISE Sysprep',
    [string] $AccountName = 'rise-sysprep',
    [ValidateSet('S4U', 'Password')] [string] $TaskLogonType = 'Password',
    [switch] $RequireProfileRemoval,
    [hashtable] $Providers
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$ConfirmPreference = 'None'

$script:Lines = New-Object System.Collections.Generic.List[string]
$script:Checks = New-Object System.Collections.Generic.List[object]
$script:Secrets = New-Object System.Collections.Generic.List[string]
$script:OwnPath = [string] $PSCommandPath
$script:FirstBootTaskName = 'RISE First Boot'
$script:SysprepArguments = '/oobe /generalize /quiet /quit'
$script:TargetImageState = 'IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE'
$script:ServiceNames = @('wuauserv', 'usosvc')
$script:AgentServiceNames = @('WindowsAzureGuestAgent', 'RdAgent')
$script:ListLimit = 10
$script:PasswordLength = 32
$script:TimeoutSeconds = 1200
$script:PollSeconds = 5
$script:NotStartedSeconds = 90
$script:FinishedGraceSeconds = 15
$script:LingerSeconds = 120
$script:ProfileTries = 3
$script:TaskNeverRan = 267011
$script:TaskRunning = 267009
$script:AdministratorsSid = '*S-1-5-32-544'
$script:DeniedBatchSids = @('*S-1-5-32-544', '*S-1-5-32-545', '*S-1-1-0', '*S-1-5-11')
$script:CbsRoot = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing'
$script:WuKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
$script:SessionManagerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
$script:CdromKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\cdrom'
$script:SetupStateKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State'
$script:StoreKey = 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore'
$script:RdpTcpKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
$script:RdpCertificateValue = 'SSLCertificateSHA1Hash'
$script:LogTailChars = 600
$script:LogScanBytes = 262144
$script:DiagFileLimit = 10
$script:DiagPathChars = 120
$script:DiagNameLimit = 5
$script:DiagNameChars = 100
$script:DiagBudgetChars = 1900
$script:MarkerLeaf = 'build-vm.marker'
$script:BootSettleSeconds = 120
$script:BootSettleLoops = 40
$script:ServicingWaitLoops = 60
$script:StatusSeconds = 30
$script:StatusLineChars = 230
$script:StatusLeaf = 'rise-capture-status.log'
$script:StatusWarned = $false
$script:ProcessInstances = $null
$script:OwnerSeconds = 30
$script:LabLogLeaf = 'rise-sysprep-lab.log'
$script:LabScriptLeaf = 'rise-sysprep-lab.ps1'
$script:SystemSid = 'S-1-5-18'
$script:SystemAccount = 'SYSTEM'
$script:DiagnoseBudget = 3200
$script:SysprepDiagBudget = 1800
$script:DiagProcessNames = @('sysprep*', 'TiWorker', 'DismHost', 'dism', 'msiexec', 'wusa', 'OneDriveSetup', 'OneDrive', 'SearchIndexer', 'powershell', 'cmd', 'taskhostw', 'conhost', 'rundll32', 'RuntimeBroker', 'SiHost', 'ShellExperienceHost')
$script:DiagServices = @('AppXSvc', 'ClipSVC', 'StateRepository', 'TrustedInstaller', 'wuauserv', 'UsoSvc', 'CryptSvc', 'Winmgmt', 'ProfSvc', 'Schedule')
$script:XamlPackages = @(
    @('MicrosoftWindows.Client.CBS', 'MicrosoftWindows.Client.CBS_cw5n1h2txyewy'),
    @('Microsoft.UI.Xaml.CBS', 'Microsoft.UI.Xaml.CBS_8wekyb3d8bbwe'),
    @('MicrosoftWindows.Client.Core', 'MicrosoftWindows.Client.Core_cw5n1h2txyewy'))
$script:StartGraceLimit = 60
$script:LaunchKind = 'task'
$script:StartedProcess = $null
$script:LogonUsers = $null
$script:ProcessStrategies = @('StartProcess', 'StartProcessBuiltinAdmin')
$script:BuiltinStrategies = @('TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')
$script:ProductionStrategies = @('Account', 'TaskS4U', 'StartProcess')
$script:AllStrategies = @('Account', 'AccountXaml', 'System', 'TaskS4U', 'StartProcess', 'TaskBuiltinAdmin', 'StartProcessBuiltinAdmin')
$script:TaskEventLogName = 'Microsoft-Windows-TaskScheduler/Operational'
$script:AuditLogonSubcategory = 'Logon'
$script:LogonDiagBudget = 1600
$script:LogonRights = @('SeBatchLogonRight', 'SeDenyBatchLogonRight', 'SeInteractiveLogonRight', 'SeDenyInteractiveLogonRight', 'SeNetworkLogonRight', 'SeDenyNetworkLogonRight')
$script:SchtasksFields = @('Status', 'Last Run Time', 'Last Result', 'Logon Mode', 'Run As User', 'Schedule Type', 'Scheduled Task State')
$script:LsaKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
$script:LsaValues = @('DisableDomainCreds', 'LsaCfgFlags', 'RunAsPPL', 'RunAsPPLBoot', 'LimitBlankPasswordUse', 'NoLMHash', 'ForceGuest')
$script:DeviceGuardKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard'
$script:DeviceGuardValues = @('EnableVirtualizationBasedSecurity', 'RequirePlatformSecurityFeatures')
$script:CredentialGuardKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\CredentialGuard'
$script:LogonProbeSeconds = 15
$script:LaunchSeconds = 20

# De native hulpklasse van het laboratorium (en van de LOGONPROBE bij een mislukking): LogonUser, LoadUserProfile, CreateEnvironmentBlock en CreateProcessAsUser, voor
# de strategieen StartProcess en StartProcessBuiltinAdmin. Learn (CreateProcessWithLogonW, Remarks): een proces dat als LocalSystem draait, kan CreateProcessWithLogonW
# (en dus Start-Process -Credential) niet gebruiken; het alternatief is CreateProcessAsUser met LogonUser. Add-Type compileert dit pas als een strategie of de probe het
# nodig heeft (Initialize-RiseNative); de standaardloop van Capture raakt het niet. Alleen ASCII en C# 5 (de compiler van Windows PowerShell 5.1).
$script:RiseNativeSource = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;

// Het resultaat van een LogonUser-proef voor een logontype.
public sealed class RiseLogonResult
{
    public string Type;
    public bool Ok;
    public int Error;
    public long Milliseconds;
    public string Message;
}

// Een gestart proces met alles wat eraan hangt: het proceshandvat, het token van de aanmelding, het geladen profiel en de ACE's die zijn toegevoegd. Dispose sluit alles.
public sealed class RiseProcess : IDisposable
{
    internal IntPtr process;
    internal IntPtr token;
    internal IntPtr profile;
    internal bool profileLoaded;
    internal List<KeyValuePair<IntPtr, byte[]>> restore = new List<KeyValuePair<IntPtr, byte[]>>();
    bool exited;
    bool known;
    uint code;
    bool disposed;
    public int ProcessId;
    public string LogonType = "";

    public bool HasExited()
    {
        if (exited) { return true; }
        if (process == IntPtr.Zero) { return false; }
        if (RiseNative.WaitForSingleObject(process, 0) != 0) { return false; }
        uint value;
        if (RiseNative.GetExitCodeProcess(process, out value)) { code = value; known = true; }
        exited = true;
        return true;
    }

    public bool ExitCodeKnown { get { return known; } }
    public uint ExitCode { get { return code; } }

    public void Dispose()
    {
        if (disposed) { return; }
        disposed = true;
        HasExited();
        RiseNative.Release(ref process);
        RiseNative.Unload(this);
        RiseNative.Release(ref token);
    }
}

public static class RiseNative
{
    const int LogonInteractive = 2;
    const int LogonNetwork = 3;
    const int LogonBatch = 4;
    const uint CreateUnicodeEnvironment = 0x00000400;
    const uint CreateNoWindow = 0x08000000;
    const uint DllInitFailed = 0xC0000142;
    const int AccessWindowStation = 0x000F037F;
    const int AccessDesktop = 0x000F01FF;
    const int DaclInformation = 4;
    const uint GroupLogonId = 0xC0000000;

    static int open;
    static List<string> notes = new List<string>();

    // Het aantal handvatten en omgevingsblokken dat deze klasse nog open heeft (na Dispose 0).
    public static int OpenHandles { get { return Thread.VolatileRead(ref open); } }
    public static string[] LastNotes { get { return notes.ToArray(); } }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX;
        public int dwY;
        public int dwXSize;
        public int dwYSize;
        public int dwXCountChars;
        public int dwYCountChars;
        public int dwFillAttribute;
        public int dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROFILEINFO
    {
        public int dwSize;
        public int dwFlags;
        public string lpUserName;
        public string lpProfilePath;
        public string lpDefaultPath;
        public string lpServerName;
        public string lpPolicyPath;
        public IntPtr hProfile;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LogonUser(string user, string domain, string secret, int type, int provider, out IntPtr token);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("userenv.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool LoadUserProfile(IntPtr token, ref PROFILEINFO info);

    [DllImport("userenv.dll", SetLastError = true)]
    static extern bool UnloadUserProfile(IntPtr token, IntPtr profile);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcessAsUser(IntPtr token, string application, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref STARTUPINFO startup, out PROCESS_INFORMATION information);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CreateProcessW")]
    static extern bool CreateProcess(string application, StringBuilder commandLine, IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory, ref STARTUPINFO startup, out PROCESS_INFORMATION information);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    internal static extern bool GetExitCodeProcess(IntPtr process, out uint code);

    [DllImport("kernel32.dll")]
    static extern int GetCurrentThreadId();

    [DllImport("advapi32.dll", SetLastError = true)]
    static extern bool GetTokenInformation(IntPtr token, int infoClass, IntPtr buffer, int length, out int needed);

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr GetProcessWindowStation();

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr GetThreadDesktop(int threadId);

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool GetUserObjectSecurity(IntPtr handle, ref int information, byte[] descriptor, int length, out int needed);

    [DllImport("user32.dll", SetLastError = true)]
    static extern bool SetUserObjectSecurity(IntPtr handle, ref int information, byte[] descriptor);

    static string TypeName(int type)
    {
        if (type == LogonBatch) { return "BATCH"; }
        if (type == LogonInteractive) { return "INTERACTIVE"; }
        if (type == LogonNetwork) { return "NETWORK"; }
        return "TYPE" + type;
    }

    static string Hex(int value)
    {
        return "0x" + value.ToString("x");
    }

    static string Describe(int error)
    {
        try { return new Win32Exception(error).Message; }
        catch (Exception) { return ""; }
    }

    internal static void Release(ref IntPtr handle)
    {
        if (handle == IntPtr.Zero) { return; }
        CloseHandle(handle);
        Interlocked.Decrement(ref open);
        handle = IntPtr.Zero;
    }

    // Een LogonUser in een eigen thread met een tijdlimiet: een aanmelding die hangt, mag het script niet laten hangen. Na een time-out blijft de thread achter en
    // sluit hij zijn token zelf als de aanmelding later toch slaagt.
    sealed class LogonJob
    {
        public string User;
        public string Domain;
        public string Secret;
        public int Type;
        public IntPtr Token;
        public int Error;
        public long Ms;
        public bool Done;
        public bool Abandoned;

        public void Run()
        {
            Stopwatch watch = Stopwatch.StartNew();
            IntPtr handle;
            bool ok = LogonUser(User, Domain, Secret, Type, 0, out handle);
            int error = ok ? 0 : Marshal.GetLastWin32Error();
            watch.Stop();
            lock (this)
            {
                Ms = watch.ElapsedMilliseconds;
                Error = error;
                Done = true;
                if (ok && Abandoned) { CloseHandle(handle); }
                else if (ok) { Token = handle; }
            }
        }
    }

    static IntPtr Logon(string user, string domain, string secret, int type, int timeoutMs, out int error, out long ms)
    {
        LogonJob job = new LogonJob();
        job.User = user;
        job.Domain = domain;
        job.Secret = secret;
        job.Type = type;
        Thread thread = new Thread(job.Run);
        thread.IsBackground = true;
        Stopwatch watch = Stopwatch.StartNew();
        thread.Start();
        thread.Join(timeoutMs);
        lock (job)
        {
            if (!job.Done)
            {
                job.Abandoned = true;
                error = 1460;
                ms = watch.ElapsedMilliseconds;
                return IntPtr.Zero;
            }
            error = job.Error;
            ms = job.Ms;
            if (job.Token != IntPtr.Zero) { Interlocked.Increment(ref open); }
            return job.Token;
        }
    }

    // LogonUser met BATCH, INTERACTIVE en NETWORK voor een account: gelukt, de Win32-foutcode en de duur per type. Elk token gaat meteen weer dicht.
    public static RiseLogonResult[] Probe(string user, string domain, string secret, int timeoutMs)
    {
        int[] types = new int[] { LogonBatch, LogonInteractive, LogonNetwork };
        List<RiseLogonResult> results = new List<RiseLogonResult>();
        for (int i = 0; i < types.Length; i++)
        {
            int error;
            long ms;
            IntPtr token = Logon(user, domain, secret, types[i], timeoutMs, out error, out ms);
            RiseLogonResult item = new RiseLogonResult();
            item.Type = TypeName(types[i]);
            item.Ok = (token != IntPtr.Zero);
            item.Error = item.Ok ? 0 : error;
            item.Milliseconds = ms;
            item.Message = item.Ok ? "" : (error == 1460 ? "time-out: LogonUser hangt" : Describe(error));
            Release(ref token);
            results.Add(item);
        }
        return results.ToArray();
    }

    static int ReadInt(IntPtr token, int infoClass)
    {
        IntPtr buffer = Marshal.AllocHGlobal(4);
        try
        {
            int needed;
            if (!GetTokenInformation(token, infoClass, buffer, 4, out needed)) { return -1; }
            return Marshal.ReadInt32(buffer);
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    // Verhoogd of niet (TokenElevation en TokenElevationType) en het integriteitsniveau van een token.
    static string DescribeToken(IntPtr token)
    {
        string kind = "onbekend";
        int type = ReadInt(token, 18);
        if (type == 1) { kind = "Default"; }
        else if (type == 2) { kind = "Full"; }
        else if (type == 3) { kind = "Limited"; }
        int elevated = ReadInt(token, 20);
        string level = "onbekend";
        int needed;
        GetTokenInformation(token, 25, IntPtr.Zero, 0, out needed);
        if (needed > 0)
        {
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try
            {
                if (GetTokenInformation(token, 25, buffer, needed, out needed))
                {
                    string sid = new SecurityIdentifier(Marshal.ReadIntPtr(buffer)).Value;
                    int dash = sid.LastIndexOf('-');
                    int rid = 0;
                    if (dash >= 0 && int.TryParse(sid.Substring(dash + 1), out rid))
                    {
                        if (rid >= 16384) { level = "System"; }
                        else if (rid >= 12288) { level = "High"; }
                        else if (rid >= 8192) { level = "Medium"; }
                        else { level = "Low"; }
                        level = level + " (" + rid + ")";
                    }
                }
            }
            finally { Marshal.FreeHGlobal(buffer); }
        }
        return "verhoogd " + (elevated == 1 ? "ja" : (elevated == 0 ? "nee" : "onbekend")) + " (type " + kind + "), integriteit " + level;
    }

    static SecurityIdentifier GetLogonSid(IntPtr token)
    {
        int needed;
        GetTokenInformation(token, 2, IntPtr.Zero, 0, out needed);
        if (needed <= 0) { return null; }
        IntPtr buffer = Marshal.AllocHGlobal(needed);
        try
        {
            if (!GetTokenInformation(token, 2, buffer, needed, out needed)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            int count = Marshal.ReadInt32(buffer);
            int stride = IntPtr.Size * 2;
            for (int i = 0; i < count; i++)
            {
                IntPtr sid = Marshal.ReadIntPtr(buffer, IntPtr.Size + i * stride);
                uint attributes = (uint)Marshal.ReadInt32(buffer, IntPtr.Size + i * stride + IntPtr.Size);
                if ((attributes & GroupLogonId) == GroupLogonId) { return new SecurityIdentifier(sid); }
            }
        }
        finally { Marshal.FreeHGlobal(buffer); }
        return null;
    }

    static void LoadProfile(RiseProcess result, string user, List<string> log)
    {
        PROFILEINFO info = new PROFILEINFO();
        info.dwSize = Marshal.SizeOf(typeof(PROFILEINFO));
        info.dwFlags = 1;
        info.lpUserName = user;
        if (LoadUserProfile(result.token, ref info))
        {
            result.profile = info.hProfile;
            result.profileLoaded = true;
            log.Add("profiel geladen (LoadUserProfile)");
        }
        else
        {
            int e = Marshal.GetLastWin32Error();
            log.Add("LoadUserProfile mislukte: " + e + " (" + Hex(e) + "): " + Describe(e));
        }
    }

    // Poging 2: het kind start op het window station en desktop van de ouder (SYSTEM) en de logon-SID van het token krijgt daar toegang. De oorspronkelijke
    // beveiliging van beide objecten wordt bewaard en bij Dispose teruggezet.
    static void AddAce(RiseProcess result, IntPtr handle, SecurityIdentifier sid, int mask, string label, List<string> log)
    {
        try
        {
            int information = DaclInformation;
            int needed;
            GetUserObjectSecurity(handle, ref information, null, 0, out needed);
            byte[] original = new byte[needed];
            if (!GetUserObjectSecurity(handle, ref information, original, original.Length, out needed)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            RawSecurityDescriptor raw = new RawSecurityDescriptor(original, 0);
            if (raw.DiscretionaryAcl == null) { log.Add("ACE " + label + ": het object heeft geen DACL (iedereen heeft toegang)"); return; }
            raw.DiscretionaryAcl.InsertAce(0, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, mask, sid, false, null));
            byte[] changed = new byte[raw.BinaryLength];
            raw.GetBinaryForm(changed, 0);
            if (!SetUserObjectSecurity(handle, ref information, changed)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            result.restore.Add(new KeyValuePair<IntPtr, byte[]>(handle, original));
            log.Add("ACE " + label + ": toegevoegd voor de logon-SID van het token");
        }
        catch (Exception e)
        {
            log.Add("ACE " + label + " mislukte: " + e.Message);
        }
    }

    static void AddWindowObjectAces(RiseProcess result, IntPtr token, List<string> log)
    {
        SecurityIdentifier sid = null;
        try { sid = GetLogonSid(token); }
        catch (Exception e) { log.Add("ACE: de logon-SID is niet te lezen: " + e.Message); }
        if (sid == null) { log.Add("ACE: het token heeft geen logon-SID"); return; }
        AddAce(result, GetProcessWindowStation(), sid, AccessWindowStation, "window station", log);
        AddAce(result, GetThreadDesktop(GetCurrentThreadId()), sid, AccessDesktop, "desktop", log);
    }

    internal static void Unload(RiseProcess item)
    {
        if (item.profileLoaded)
        {
            item.profileLoaded = false;
            if (UnloadUserProfile(item.token, item.profile)) { notes.Add("profiel ontladen (UnloadUserProfile)"); }
            else
            {
                int e = Marshal.GetLastWin32Error();
                notes.Add("UnloadUserProfile mislukte: " + e + " (" + Hex(e) + "): " + Describe(e));
            }
        }
        for (int i = 0; i < item.restore.Count; i++)
        {
            int information = DaclInformation;
            if (!SetUserObjectSecurity(item.restore[i].Key, ref information, item.restore[i].Value))
            {
                int e = Marshal.GetLastWin32Error();
                notes.Add("het window station of desktop terugzetten mislukte: " + e + " (" + Hex(e) + ")");
            }
        }
        item.restore.Clear();
    }

    // Een proces maken met CreateProcessAsUser (token gegeven) of CreateProcess (token nul). desktop "" laat Windows een window station voor de aanmeldsessie maken,
    // null laat het kind dat van de ouder erven. Het handvat van de thread gaat meteen dicht; dat van het proces geeft de aanroeper terug.
    static IntPtr Create(IntPtr token, IntPtr environment, string file, string arguments, string directory, string desktop, out int processId)
    {
        STARTUPINFO startup = new STARTUPINFO();
        startup.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        startup.lpDesktop = desktop;
        startup.dwFlags = 1;
        startup.wShowWindow = 0;
        string line = "\"" + file + "\"";
        if (!string.IsNullOrEmpty(arguments)) { line = line + " " + arguments; }
        uint flags = CreateNoWindow;
        if (environment != IntPtr.Zero) { flags = flags | CreateUnicodeEnvironment; }
        string folder = string.IsNullOrEmpty(directory) ? null : directory;
        PROCESS_INFORMATION information;
        bool ok;
        if (token == IntPtr.Zero)
        {
            ok = CreateProcess(file, new StringBuilder(line), IntPtr.Zero, IntPtr.Zero, false, flags, environment, folder, ref startup, out information);
        }
        else
        {
            ok = CreateProcessAsUser(token, file, new StringBuilder(line), IntPtr.Zero, IntPtr.Zero, false, flags, environment, folder, ref startup, out information);
        }
        if (!ok)
        {
            int error = Marshal.GetLastWin32Error();
            throw new Win32Exception(error, (token == IntPtr.Zero ? "CreateProcess" : "CreateProcessAsUser") + " mislukte: " + Describe(error));
        }
        Interlocked.Increment(ref open);
        IntPtr thread = information.hThread;
        if (thread != IntPtr.Zero) { Interlocked.Increment(ref open); Release(ref thread); }
        processId = information.dwProcessId;
        return information.hProcess;
    }

    static bool WaitExit(IntPtr process, int milliseconds, out uint code)
    {
        code = 0;
        if (WaitForSingleObject(process, (uint)milliseconds) != 0) { return false; }
        return GetExitCodeProcess(process, out code);
    }

    // Een proces starten als een ander lokaal account, op de gedocumenteerde manier voor een proces dat als LocalSystem draait (CreateProcessWithLogonW kan dat niet):
    // LogonUser (eerst BATCH, anders INTERACTIVE), LoadUserProfile, CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop. Eindigt het kind direct
    // met 0xC0000142 (STATUS_DLL_INIT_FAILED), dan poging 2: lpDesktop niet gezet (het window station en desktop van de ouder) met ACE's voor de logon-SID.
    // De aantekeningen staan in LastNotes. Een fout wordt een Win32Exception met de foutcode in NativeErrorCode; alles wat al open was, is dan gesloten.
    public static RiseProcess Launch(string user, string domain, string secret, string file, string arguments, string directory, bool loadProfile, int timeoutMs)
    {
        List<string> log = new List<string>();
        notes = log;
        IntPtr token = IntPtr.Zero;
        int type = 0;
        int lastError = 0;
        int[] types = new int[] { LogonBatch, LogonInteractive };
        for (int i = 0; i < types.Length && token == IntPtr.Zero; i++)
        {
            int error;
            long ms;
            IntPtr handle = Logon(user, domain, secret, types[i], timeoutMs, out error, out ms);
            if (handle != IntPtr.Zero)
            {
                token = handle;
                type = types[i];
                log.Add("LogonUser " + TypeName(type) + " gelukt in " + ms + " ms");
            }
            else
            {
                lastError = error;
                log.Add("LogonUser " + TypeName(types[i]) + " mislukte: " + error + " (" + Hex(error) + ") na " + ms + " ms: " + Describe(error));
            }
        }
        if (token == IntPtr.Zero) { throw new Win32Exception(lastError, "LogonUser mislukte voor BATCH en INTERACTIVE: " + Describe(lastError)); }

        RiseProcess result = new RiseProcess();
        result.token = token;
        result.LogonType = TypeName(type);
        IntPtr environment = IntPtr.Zero;
        try
        {
            log.Add("token: " + DescribeToken(token));
            if (loadProfile) { LoadProfile(result, user, log); }
            if (CreateEnvironmentBlock(out environment, token, false)) { Interlocked.Increment(ref open); }
            else
            {
                int e = Marshal.GetLastWin32Error();
                environment = IntPtr.Zero;
                log.Add("CreateEnvironmentBlock mislukte: " + e + " (" + Hex(e) + "): " + Describe(e) + "; het kind krijgt de omgeving van deze sessie");
            }

            int processId;
            uint code;
            result.process = Create(token, environment, file, arguments, directory, "", out processId);
            result.ProcessId = processId;
            log.Add("poging 1 (CreateProcessAsUser met lpDesktop leeg): proces " + processId + " gestart");
            bool quick = WaitExit(result.process, 3000, out code);
            if (quick) { log.Add("poging 1: het proces eindigde binnen 3 s met 0x" + code.ToString("x")); }
            else { log.Add("poging 1: het proces draait na 3 s nog"); }
            if (quick && code == DllInitFailed)
            {
                log.Add("poging 1: 0xc0000142 is STATUS_DLL_INIT_FAILED: het kind kon zijn window station of desktop niet gebruiken");
                Release(ref result.process);
                AddWindowObjectAces(result, token, log);
                result.process = Create(token, environment, file, arguments, directory, null, out processId);
                result.ProcessId = processId;
                log.Add("poging 2 (lpDesktop niet gezet: het window station en desktop van de ouder, met ACE's voor de logon-SID): proces " + processId + " gestart");
                if (WaitExit(result.process, 3000, out code)) { log.Add("poging 2: het proces eindigde binnen 3 s met 0x" + code.ToString("x")); }
                else { log.Add("poging 2: het proces draait na 3 s nog"); }
            }
            return result;
        }
        catch (Exception)
        {
            result.Dispose();
            throw;
        }
        finally
        {
            if (environment != IntPtr.Zero)
            {
                DestroyEnvironmentBlock(environment);
                Interlocked.Decrement(ref open);
            }
        }
    }

    // Een proces starten als de huidige gebruiker (zonder LogonUser), met dezelfde bewaking van handvatten en afsluitcode. Voor de toetsen: een launcher met een
    // bekende afsluitcode.
    public static RiseProcess StartCurrent(string file, string arguments, string directory)
    {
        List<string> log = new List<string>();
        notes = log;
        RiseProcess result = new RiseProcess();
        result.LogonType = "huidige gebruiker";
        int processId;
        result.process = Create(IntPtr.Zero, IntPtr.Zero, file, arguments, directory, null, out processId);
        result.ProcessId = processId;
        log.Add("proces " + processId + " gestart als de huidige gebruiker (zonder LogonUser)");
        return result;
    }
}
'@

function ConvertTo-AsciiText {
    param([AllowNull()][string] $Text, [int] $MaxLength = 200)
    if ($null -eq $Text) { return '' }
    $clean = ($Text -replace '[\r\n\t]+', ' ') -replace '[^\x20-\x7E]', '?'
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength - 3) + '...' }
    return $clean
}

# Een regel voor de uitvoer. Een functie die een waarde teruggeeft, schrijft nooit zelf: de regels gaan eerst in een lijst. Wat
# in $script:Secrets staat (het wachtwoord van het tijdelijke account) komt er nooit in, ook niet in een foutmelding.
function Add-Line {
    param([string] $Text, [int] $MaxLength = 200)
    $line = $Text
    foreach ($secret in $script:Secrets) {
        if ($secret) { $line = $line.Replace($secret, '***') }
    }
    [void] $script:Lines.Add((ConvertTo-AsciiText -Text $line -MaxLength $MaxLength))
}

# Een lijst uit een provider: geen waarde of een enkele waarde of een array wordt altijd een array zonder lege plekken.
function ConvertTo-List {
    param($Value)
    $items = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Value) {
        foreach ($item in $Value) {
            if ($null -ne $item) { [void] $items.Add($item) }
        }
    }
    return , $items.ToArray()
}

# Compileert de native hulpklasse (RiseNative) een keer per proces. Alleen het laboratorium (StartProcess en StartProcessBuiltinAdmin) en de LOGONPROBE roepen dit aan;
# de standaardloop van Capture raakt het niet. Een fout (Add-Type geblokkeerd of een compilatiefout) komt als uitzondering terug en staat dan in de uitvoer.
function Initialize-RiseNative {
    if ('RiseNative' -as [type]) { return }
    try { Add-Type -TypeDefinition $script:RiseNativeSource -Language CSharp -ErrorAction Stop }
    catch { throw ('de native hulpklasse is niet te compileren met Add-Type: ' + (ConvertTo-AsciiText -Text ([string] $_.Exception.Message) -MaxLength 600)) }
}

# 'COMPUTER\naam' wordt de naam en het domein voor LogonUser; zonder backslash is het domein '.' (de lokale computer).
function Split-AccountName {
    param([string] $Name)
    $index = $Name.IndexOf('\')
    if ($index -lt 0) { return [pscustomobject]@{ User = $Name; Domain = '.' } }
    return [pscustomobject]@{ User = $Name.Substring($index + 1); Domain = $Name.Substring(0, $index) }
}

# Met -Apply blijft de uitvoer onder de 3500 bytes van Run Command: de eerste vier regels en zoveel van het eind als past (3300 bytes
# met de regeleinden; de resultaatregel komt er altijd achter). Wat het eind haalt, is dus wat het laatst gebeurde: de diagnose van een
# mislukking, de logboeken van sysprep en de opruiming. De regels WACHT van het wachten staan in het midden en vallen het eerst weg; ze
# staan ook in het statusbestand (zie Write-SysprepStatus en de fase Diagnose).
function Write-Report {
    param([string] $Final)
    $lines = $script:Lines.ToArray()
    if ($Apply) {
        $budget = 3300
        $total = 0
        foreach ($line in $lines) { $total += $line.Length + 2 }
        if ($total -gt $budget) {
            $kept = New-Object System.Collections.Generic.List[string]
            $head = [Math]::Min(4, $lines.Count)
            for ($i = 0; $i -lt $head; $i++) { [void] $kept.Add($lines[$i]) }
            [void] $kept.Add('... (uitvoer ingekort)')
            $used = 0
            foreach ($line in $kept) { $used += $line.Length + 2 }
            $tail = New-Object System.Collections.Generic.List[string]
            for ($i = $lines.Count - 1; $i -ge $head; $i--) {
                if ($used + $lines[$i].Length + 2 -gt $budget) { break }
                $used += $lines[$i].Length + 2
                $tail.Insert(0, $lines[$i])
            }
            $lines = @($kept.ToArray()) + @($tail.ToArray())
        }
    }
    foreach ($line in $lines) { Write-Output $line }
    Write-Output $Final
}

# Een opdracht van Windows (schtasks, net, auditpol, wevtutil) met zijn uitvoer: de afsluitcode en de tekst van stdout en stderr samen. Geen
# omleiding met 2>&1 in de pijplijn: onder $ErrorActionPreference = 'Stop' maakt Windows PowerShell 5.1 van elke regel op stderr een fout.
function Invoke-NativeText {
    param([string] $FilePath, [string] $Arguments)
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = $Arguments
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    $out = $process.StandardOutput.ReadToEndAsync()
    $err = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = [int] $process.ExitCode; Text = ([string] $out.Result + [string] $err.Result) }
}

# De machine. De tests vervangen elk onderdeel: een provider is een scriptblock; een onbekende naam is een fout.
function New-DefaultProvider {
    $p = @{}
    $p['IsElevated'] = {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return ($identity.IsSystem -or (New-Object System.Security.Principal.WindowsPrincipal($identity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator))
    }
    # Een 32-bit PowerShell op 64-bit Windows ziet System32 als SysWOW64 en heeft de cmdlets voor lokale accounts niet.
    $p['Is64BitProcess'] = { return ([Environment]::Is64BitProcess -or -not [Environment]::Is64BitOperatingSystem) }
    $p['GetService'] = {
        param($Name)
        $service = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $service) { return [pscustomobject]@{ Exists = $false; Status = ''; StartType = '' } }
        return [pscustomobject]@{ Exists = $true; Status = [string] $service.Status; StartType = [string] $service.StartType }
    }
    $p['StopService'] = { param($Name) Stop-Service -Name $Name -Force -ErrorAction Stop }
    $p['ProcessRunning'] = { param($Name) return (@(Get-Process -Name $Name -ErrorAction SilentlyContinue).Count -gt 0) }
    # LastTaskResult is $null als het resultaat niet te lezen is: dat telt nooit als 0.
    $p['GetTask'] = {
        param($Name)
        $task = @(Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue)
        if ($task.Count -eq 0) { return $null }
        $result = $null
        $info = Get-ScheduledTaskInfo -TaskName $Name -ErrorAction SilentlyContinue
        if ($null -ne $info) { $result = [int64] $info.LastTaskResult }
        return [pscustomobject]@{ State = [string] $task[0].State; LastTaskResult = $result }
    }
    # Registreren met COM (Schedule.Service), want daar is het logontype te kiezen: S4U (2), opgeslagen wachtwoord (1) of een serviceaccount (5,
    # alleen voor de strategie System van het laboratorium: SYSTEM met een leeg wachtwoord). Voor een taak van een ander account vraagt Task
    # Scheduler ook bij S4U om het wachtwoord (Learn: Security Contexts for Tasks); het wordt bij S4U niet bewaard.
    $p['RegisterTask'] = {
        param($Name, $Xml, $Account, $Password, $LogonType)
        $logon = 1
        if ($LogonType -eq 'S4U') { $logon = 2 }
        if ($LogonType -eq 'ServiceAccount') { $logon = 5 }
        $service = New-Object -ComObject 'Schedule.Service'
        $service.Connect()
        [void] $service.GetFolder('\').RegisterTask($Name, $Xml, 6, $Account, $Password, $logon, $null)
    }
    $p['StartTask'] = { param($Name) Start-ScheduledTask -TaskName $Name -ErrorAction Stop }
    $p['StopTask'] = { param($Name) Stop-ScheduledTask -TaskName $Name -ErrorAction Stop }
    $p['UnregisterTask'] = { param($Name) Unregister-ScheduledTask -TaskName $Name -Confirm:$false -ErrorAction Stop }
    $p['RegistryKeyExists'] = { param($Path) Test-Path -LiteralPath $Path }
    $p['GetRegistryValue'] = {
        param($Key, $Name)
        $item = Get-ItemProperty -LiteralPath $Key -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $item) { return $null }
        return , $item.$Name
    }
    # De namen van de subsleutels en van de waarden van een sleutel, alleen voor de diagnose van een openstaande herstart. Een sleutel die er
    # niet is, geeft een lege lijst.
    $p['GetRegistrySubKeyNames'] = {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) { return , @() }
        $names = @(Get-ChildItem -LiteralPath $Path -ErrorAction Stop | ForEach-Object { [string] $_.PSChildName })
        return , $names
    }
    $p['GetRegistryValueNames'] = {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) { return , @() }
        $names = @((Get-Item -LiteralPath $Path -ErrorAction Stop).GetValueNames() | Where-Object { $_ -ne '' } | ForEach-Object { [string] $_ })
        return , $names
    }
    $p['SetRegistryValue'] = {
        param($Key, $Name, $Value)
        if (-not (Test-Path -LiteralPath $Key)) { [void] (New-Item -Path $Key -Force) }
        [void] (New-ItemProperty -LiteralPath $Key -Name $Name -PropertyType DWord -Value ([int] $Value) -Force)
    }
    $p['RemoveRegistryValue'] = {
        param($Key, $Name)
        Remove-ItemProperty -LiteralPath $Key -Name $Name -Force -ErrorAction Stop
    }
    $p['GetImageState'] = {
        $item = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' -Name 'ImageState' -ErrorAction SilentlyContinue
        if ($null -eq $item) { return '' }
        return [string] $item.ImageState
    }
    # De markering van de bouw-VM (state\build-vm.marker): zolang ze er is, doet first-boot.ps1 niets (zie de kop van dit script). Een pad dat
    # bestaat telt, ook een map (die wordt alleen verwijderd als ze leeg is).
    $p['MarkerExists'] = { param($Path) return ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path)) }
    $p['WriteMarker'] = {
        param($Path, $Text)
        [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.ASCIIEncoding))
    }
    $p['RemoveMarker'] = {
        param($Path)
        if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) }
        elseif ([System.IO.Directory]::Exists($Path)) { [System.IO.Directory]::Delete($Path, $false) }
    }
    # Het moment waarop Windows is opgestart (Win32_OperatingSystem.LastBootUpTime).
    $p['GetBootTime'] = {
        $system = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        return [DateTimeOffset] $system.LastBootUpTime
    }
    # Per volume de ConversionStatus van BitLocker (0 = FullyDecrypted). Zonder de BitLocker-onderdelen bestaat de WMI-naamruimte
    # niet: dan is er niets versleuteld.
    $p['GetEncryptedVolumes'] = {
        $namespace = 'root\CIMV2\Security\MicrosoftVolumeEncryption'
        try {
            $volumes = @(Get-CimInstance -Namespace $namespace -ClassName Win32_EncryptableVolume -ErrorAction Stop)
        }
        catch {
            $native = ''
            if ($_.Exception.GetType().FullName -eq 'Microsoft.Management.Infrastructure.CimException') { $native = [string] $_.Exception.NativeErrorCode }
            if ($native -eq 'InvalidNamespace' -or $native -eq 'InvalidClass') { return , @() }
            throw
        }
        $result = New-Object System.Collections.Generic.List[object]
        foreach ($volume in $volumes) {
            $status = $null
            $call = Invoke-CimMethod -InputObject $volume -MethodName 'GetConversionStatus' -Arguments @{ PrecisionFactor = [uint32] 0 } -ErrorAction Stop
            if ([int64] $call.ReturnValue -eq 0) { $status = [int] $call.ConversionStatus }
            [void] $result.Add([pscustomobject]@{ Volume = [string] $volume.DriveLetter; ConversionStatus = $status })
        }
        return , $result.ToArray()
    }
    # De gebruikersrechten (alleen lezen): secedit /export schrijft ze naar een tijdelijke map en die gaat daarna weg.
    $p['GetUserRights'] = {
        $directory = Join-Path ([System.IO.Path]::GetTempPath()) ('rise-secedit-' + [guid]::NewGuid().ToString('N'))
        [void] [System.IO.Directory]::CreateDirectory($directory)
        try {
            $file = Join-Path $directory 'rights.inf'
            $null = & (Join-Path $env:WINDIR 'System32\secedit.exe') /export /cfg $file /areas USER_RIGHTS
            if ($LASTEXITCODE -ne 0) { throw ('secedit /export mislukte (exitcode ' + $LASTEXITCODE + ')') }
            $rights = @{}
            $inSection = $false
            foreach ($line in [System.IO.File]::ReadAllLines($file)) {
                $text = $line.Trim()
                if ($text.StartsWith('[')) { $inSection = ($text -ieq '[Privilege Rights]'); continue }
                if (-not $inSection) { continue }
                $match = [regex]::Match($text, '^(Se[A-Za-z]+)\s*=\s*(.*)$')
                if (-not $match.Success) { continue }
                $rights[$match.Groups[1].Value] = @($match.Groups[2].Value.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
            }
            return $rights
        }
        finally {
            try { [System.IO.Directory]::Delete($directory, $true) } catch { $null = $_ }
        }
    }
    $p['ResetWinHttpProxy'] = {
        $null = & (Join-Path $env:WINDIR 'System32\netsh.exe') winhttp reset proxy
        if ($LASTEXITCODE -ne 0) { throw ('netsh mislukte (exitcode ' + $LASTEXITCODE + ')') }
    }
    $p['GetAccount'] = {
        param($Name)
        $user = Get-LocalUser -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $user) { return $null }
        return [pscustomobject]@{ Name = [string] $user.Name; Sid = [string] $user.SID.Value }
    }
    $p['CreateAccount'] = {
        param($Name, $Password)
        $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
        [void] (New-LocalUser -Name $Name -Password $secure -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires -Description 'RISE tijdelijk account voor sysprep' -ErrorAction Stop)
        $group = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
        Add-LocalGroupMember -Group $group -Member $Name -ErrorAction Stop
    }
    $p['RemoveAccount'] = { param($Name) Remove-LocalUser -Name $Name -ErrorAction Stop }
    $p['GetProfile'] = {
        param($Sid)
        $found = @(Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction Stop)
        if ($found.Count -eq 0) { return $null }
        return [pscustomobject]@{ LocalPath = [string] $found[0].LocalPath; Loaded = [bool] $found[0].Loaded }
    }
    $p['RemoveProfile'] = {
        param($Sid)
        foreach ($item in @(Get-CimInstance -ClassName Win32_UserProfile -Filter ("SID='" + $Sid + "'") -ErrorAction Stop)) {
            Remove-CimInstance -InputObject $item -ErrorAction Stop
        }
    }
    # De namen van alle lokale accounts die met rise- beginnen.
    $p['GetRiseAccounts'] = {
        $names = @(Get-LocalUser -ErrorAction Stop | Where-Object { $_.Name -like 'rise-*' } | ForEach-Object { [string] $_.Name })
        return , $names
    }
    # De profielen en profielmappen van accounts die met rise- beginnen: de profielen volgens Windows (Win32_UserProfile) en de mappen onder
    # <systeemschijf>\Users.
    $p['GetRiseProfileLeftovers'] = {
        $paths = New-Object System.Collections.Generic.List[string]
        foreach ($item in @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop)) {
            $path = [string] $item.LocalPath
            if ($path -and ([System.IO.Path]::GetFileName($path)) -like 'rise-*') { [void] $paths.Add($path) }
        }
        $users = Join-Path $env:SystemDrive 'Users'
        if (Test-Path -LiteralPath $users -PathType Container) {
            foreach ($directory in @(Get-ChildItem -LiteralPath $users -Directory -Force -Filter 'rise-*' -ErrorAction SilentlyContinue)) {
                if (-not ($paths -contains $directory.FullName)) { [void] $paths.Add($directory.FullName) }
            }
        }
        return , $paths.ToArray()
    }
    $p['GetSysprepCommand'] = {
        return [pscustomobject]@{ Path = (Join-Path $WindowsDirectory 'System32\Sysprep\sysprep.exe'); Arguments = $script:SysprepArguments }
    }

    # De waarneming tijdens het wachten en na een mislukking (statusbestand, processen, aanmeldsessies, gebeurtenissen). Alles hieronder
    # leest alleen, op de eerste drie (het statusbestand en het script van het laboratorium) en op StopSysprepProcesses na.
    # Een regel achteraan het statusbestand (ASCII, CRLF). Het bestand wordt bij de eerste regel leeg gemaakt, met rechten alleen voor SYSTEM en
    # Administrators (overerving uit), en pas daarna gevuld.
    $p['AppendStatusLine'] = {
        param($Path, $Text)
        if (-not [System.IO.File]::Exists($Path)) {
            [System.IO.File]::WriteAllBytes($Path, (New-Object byte[] 0))
            $acl = New-Object System.Security.AccessControl.FileSecurity
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
                $identity = New-Object System.Security.Principal.SecurityIdentifier($sid)
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'Allow')))
            }
            (New-Object System.IO.FileInfo($Path)).SetAccessControl($acl)
        }
        [System.IO.File]::AppendAllText($Path, $Text + "`r`n", [System.Text.Encoding]::ASCII)
    }
    $p['RemoveFile'] = {
        param($Path)
        if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Delete($Path) }
    }
    $p['WriteTextFile'] = {
        param($Path, $Text)
        [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.ASCIIEncoding))
    }
    # Alle processen (Win32_Process) in een vaste vorm: naam zonder .exe, ouder, sessie, aantal threads, starttijd, CPU-tijd in seconden (kernel
    # plus gebruiker) en werkset in MB. De CIM-objecten blijven bewaard voor GetProcessOwner: GetOwner op een bestaand object is sneller dan opnieuw zoeken.
    $p['GetProcesses'] = {
        $list = New-Object System.Collections.Generic.List[object]
        $instances = @{}
        foreach ($item in @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)) {
            $name = [string] $item.Name
            if ($name.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $name = $name.Substring(0, $name.Length - 4) }
            $start = $null
            if ($null -ne $item.CreationDate) { $start = [DateTime] $item.CreationDate }
            $instances[[int] $item.ProcessId] = $item
            [void] $list.Add([pscustomobject]@{
                    Name = $name
                    ProcessId = [int] $item.ProcessId
                    ParentProcessId = [int] $item.ParentProcessId
                    SessionId = [int] $item.SessionId
                    ThreadCount = [int] $item.ThreadCount
                    StartTime = $start
                    CpuSeconds = (([double] $item.KernelModeTime) + ([double] $item.UserModeTime)) / 10000000
                    WorkingSetMB = [int] (([double] $item.WorkingSetSize) / 1MB)
                })
        }
        $script:ProcessInstances = $instances
        return , $list.ToArray()
    }
    # De eigenaar van een proces (CIM GetOwner) als DOMEIN\gebruiker, of een lege tekst als Windows het niet geeft.
    $p['GetProcessOwner'] = {
        param($ProcessId)
        $item = $null
        if ($null -ne $script:ProcessInstances -and $script:ProcessInstances.ContainsKey([int] $ProcessId)) { $item = $script:ProcessInstances[[int] $ProcessId] }
        if ($null -eq $item) { $item = Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId=' + [int] $ProcessId) -ErrorAction Stop }
        if ($null -eq $item) { return '' }
        $answer = Invoke-CimMethod -InputObject $item -MethodName GetOwner -ErrorAction Stop
        if ([int] $answer.ReturnValue -ne 0) { return '' }
        return ([string] $answer.Domain + '\' + [string] $answer.User)
    }
    # De staat van elke thread van een proces: Running, Ready, ... of Wait:<WaitReason>.
    $p['GetThreadStates'] = {
        param($ProcessId)
        $process = Get-Process -Id ([int] $ProcessId) -ErrorAction Stop
        $states = New-Object System.Collections.Generic.List[string]
        foreach ($thread in $process.Threads) {
            $state = [string] $thread.ThreadState
            if ($state -eq 'Wait') { $state = 'Wait:' + [string] $thread.WaitReason }
            [void] $states.Add($state)
        }
        return , $states.ToArray()
    }
    # De aanmeldsessies (Win32_LogonSession) met het type (4 is batch) en het account dat erbij hoort (Win32_LoggedOnUser, of leeg).
    $p['GetLogonSessions'] = {
        $owners = @{}
        try {
            foreach ($link in @(Get-CimInstance -ClassName Win32_LoggedOnUser -ErrorAction Stop)) {
                $owners[[string] $link.Dependent.LogonId] = ([string] $link.Antecedent.Domain + '\' + [string] $link.Antecedent.Name)
            }
        }
        catch { $null = $_ }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($session in @(Get-CimInstance -ClassName Win32_LogonSession -ErrorAction Stop)) {
            $id = [string] $session.LogonId
            $account = ''
            if ($owners.ContainsKey($id)) { $account = $owners[$id] }
            [void] $list.Add([pscustomobject]@{ LogonId = $id; LogonType = [int] $session.LogonType; Account = $account })
        }
        return , $list.ToArray()
    }
    # Gebeurtenissen uit een of meer logboeken sinds een tijdstip (UTC), nieuwste eerst, hoogstens $Max. $Levels is $null (alle niveaus) of een
    # lijst (1 kritiek, 2 fout, 3 waarschuwing). Geen gebeurtenissen of een logboek dat ontbreekt geeft een lege lijst.
    $p['GetEvents'] = {
        param($LogNames, $Max, $Levels, $SinceUtc)
        $filter = @{ LogName = [string[]] @($LogNames); StartTime = ([DateTime] $SinceUtc).ToLocalTime() }
        if ($null -ne $Levels) { $filter['Level'] = [int[]] @($Levels) }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in @(Get-WinEvent -FilterHashtable $filter -MaxEvents ([int] $Max) -ErrorAction SilentlyContinue)) {
            $text = ''
            try { $text = [string] $item.Message } catch { $text = '' }
            if (-not $text) { try { $text = (@($item.Properties | Select-Object -First 3 | ForEach-Object { [string] $_.Value }) -join ' ') } catch { $text = '' } }
            [void] $list.Add([pscustomobject]@{ Time = [DateTime] $item.TimeCreated; Id = [int] $item.Id; Source = [string] $item.ProviderName; Log = [string] $item.LogName; Level = [int] $item.Level; Text = $text })
        }
        return , @($list.ToArray() | Sort-Object -Property Time -Descending)
    }
    # Zoekt logboeken op naam (jokertekens mogen): per gevonden logboek de naam en of het aan staat; geen enkel logboek geeft een lege lijst. Geen
    # Select-Object -First: dat stopt de pijplijn van Get-WinEvent en laat het hele script stilzwijgend eindigen.
    $p['FindEventLog'] = {
        param($Pattern)
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($found in @(Get-WinEvent -ListLog $Pattern -ErrorAction SilentlyContinue)) {
            [void] $list.Add([pscustomobject]@{ Name = [string] $found.LogName; Enabled = [bool] $found.IsEnabled })
        }
        return , $list.ToArray()
    }
    # De taken met een naam die bij het patroon past: staat, laatste resultaat en laatste starttijd.
    $p['GetTaskInfos'] = {
        param($Pattern)
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($task in @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -like $Pattern })) {
            $info = Get-ScheduledTaskInfo -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue
            $result = $null
            $last = $null
            if ($null -ne $info) {
                $result = [int64] $info.LastTaskResult
                if ($null -ne $info.LastRunTime -and ([DateTime] $info.LastRunTime).Year -gt 1999) { $last = [DateTime] $info.LastRunTime }
            }
            [void] $list.Add([pscustomobject]@{ Name = [string] $task.TaskName; State = [string] $task.State; LastResult = $result; LastRun = $last })
        }
        return , $list.ToArray()
    }
    # De aanmelding: waarom een taak of een proces als een ander account niet start. Alles hieronder leest alleen, op SetEventLogEnabled en SetAuditLogon na (het
    # laboratorium en -TaskEventLog zetten het logboek van de Taakplanner en de controle op aanmelden tijdelijk aan en daarna terug), op de providers van het
    # ingebouwde beheerdersaccount na (SetAccountPassword en EnableAccount) en op StartProcessAs na (alleen het laboratorium).
    # De gegevens van de taak volgens de Taakplanner. Een taak die er niet is, geeft $null.
    $p['GetTaskDetail'] = {
        param($Name)
        $task = @(Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue)
        if ($task.Count -eq 0) { return $null }
        $idle = $task[0].Settings.IdleSettings
        $idleText = '-'
        if ($null -ne $idle) { $idleText = [string] $idle.IdleDuration + '/' + [string] $idle.WaitTimeout + '/stop ' + [string] $idle.StopOnIdleEnd + '/restart ' + [string] $idle.RestartOnIdle }
        return [pscustomobject]@{
            LogonType = [string] $task[0].Principal.LogonType
            RunLevel = [string] $task[0].Principal.RunLevel
            UserId = [string] $task[0].Principal.UserId
            IdleSettings = $idleText
            Priority = [string] $task[0].Settings.Priority
            MultipleInstances = [string] $task[0].Settings.MultipleInstances
        }
    }
    # De regels van schtasks /query /tn <naam> /v /fo list (alle regels; het script kiest de velden die het nodig heeft).
    $p['GetSchtasksLines'] = {
        param($Name)
        $run = Invoke-NativeText (Join-Path $env:WINDIR 'System32\schtasks.exe') ('/query /tn "' + $Name + '" /v /fo list')
        return , @($run.Text -split "`r?`n")
    }
    # De vlaggen van een lokaal account, of $null als het account er niet is.
    $p['GetAccountFlags'] = {
        param($Name)
        $user = Get-LocalUser -Name $Name -ErrorAction SilentlyContinue
        if ($null -eq $user) { return $null }
        return [pscustomobject]@{
            Name = [string] $user.Name
            Enabled = [bool] $user.Enabled
            PasswordExpires = $user.PasswordExpires
            PasswordRequired = [bool] $user.PasswordRequired
            UserMayChangePassword = [bool] $user.UserMayChangePassword
            AccountExpires = $user.AccountExpires
            PasswordLastSet = $user.PasswordLastSet
        }
    }
    # Het ingebouwde beheerdersaccount (RID 500) wordt op de SID gevonden, nooit op de naam (die kan per VM anders zijn). Geen account geeft $null.
    $p['GetBuiltinAdmin'] = {
        foreach ($user in @(Get-LocalUser -ErrorAction Stop)) {
            if ([string] $user.SID.Value -cmatch '^S-1-5-21-[0-9-]+-500$') {
                return [pscustomobject]@{ Name = [string] $user.Name; Sid = [string] $user.SID.Value; Enabled = [bool] $user.Enabled }
            }
        }
        return $null
    }
    $p['SetAccountPassword'] = {
        param($Name, $Password)
        $secure = ConvertTo-SecureString -String $Password -AsPlainText -Force
        Set-LocalUser -Name $Name -Password $secure -ErrorAction Stop
    }
    $p['EnableAccount'] = { param($Name) Enable-LocalUser -Name $Name -ErrorAction Stop }
    # De namen van de leden van een lokale groep (net localgroup; de groepsnaam komt uit de SID, want die is per taal anders).
    $p['GetGroupMembers'] = {
        param($GroupSid)
        $group = (New-Object System.Security.Principal.SecurityIdentifier($GroupSid)).Translate([System.Security.Principal.NTAccount])
        $name = ([string] $group.Value).Split('\')[-1]
        $run = Invoke-NativeText (Join-Path $env:WINDIR 'System32\net.exe') ('localgroup "' + $name + '"')
        if ($run.ExitCode -ne 0) { throw ('net localgroup mislukte (afsluitcode ' + $run.ExitCode + ')') }
        $members = New-Object System.Collections.Generic.List[string]
        $inList = $false
        foreach ($line in ($run.Text -split "`r?`n")) {
            $text = $line.Trim()
            if ($text.StartsWith('----')) { $inList = $true; continue }
            if ($inList -and $text -ne '') { [void] $members.Add($text) }
        }
        # De laatste regel is de melding dat de opdracht is voltooid.
        if ($members.Count -gt 0) { $members.RemoveAt($members.Count - 1) }
        return , $members.ToArray()
    }
    # De naam bij een SID, of $null als Windows hem niet kent.
    $p['ConvertSidToName'] = {
        param($Sid)
        try {
            $account = (New-Object System.Security.Principal.SecurityIdentifier($Sid)).Translate([System.Security.Principal.NTAccount])
            return [string] $account.Value
        }
        catch { return $null }
    }
    # De gebeurtenissen 4624, 4625 en 4648 uit Security sinds een tijdstip (UTC) waarin TargetUserName een van de gebruikers is, nieuwste eerst, hoogstens $Max. De
    # velden komen uit de XML van de gebeurtenis. Geen Select-Object -First op Get-WinEvent: dat stopt de pijplijn en laat het hele script stilzwijgend eindigen.
    $p['GetSecurityLogons'] = {
        param($Users, $SinceUtc, $Max)
        $filter = @{ LogName = 'Security'; Id = [int[]] @(4624, 4625, 4648); StartTime = ([DateTime] $SinceUtc).ToLocalTime() }
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in @(Get-WinEvent -FilterHashtable $filter -MaxEvents 400 -ErrorAction SilentlyContinue)) {
            $data = @{}
            try {
                $xml = [xml] $item.ToXml()
                foreach ($node in @($xml.Event.EventData.Data)) {
                    if ($null -ne $node -and $null -ne $node.Name) { $data[[string] $node.Name] = [string] $node.'#text' }
                }
            }
            catch { continue }
            $user = ''
            if ($data.ContainsKey('TargetUserName')) { $user = [string] $data['TargetUserName'] }
            $wanted = $false
            foreach ($name in @($Users)) { if ($user -ieq [string] $name) { $wanted = $true } }
            if (-not $wanted) { continue }
            $field = { param($Key); if ($data.ContainsKey($Key)) { return [string] $data[$Key] }; return '' }
            [void] $list.Add([pscustomobject]@{
                    Time = [DateTime] $item.TimeCreated
                    Id = [int] $item.Id
                    User = $user
                    LogonType = (& $field 'LogonType')
                    Status = (& $field 'Status')
                    SubStatus = (& $field 'SubStatus')
                    FailureReason = (& $field 'FailureReason')
                })
        }
        $sorted = @($list.ToArray() | Sort-Object -Property Time -Descending)
        if ($sorted.Count -gt [int] $Max) { $sorted = @($sorted[0..([int] $Max - 1)]) }
        return , $sorted
    }
    # De controle op aanmeldingen (auditpol, subcategorie Logon, op naam: die is per taal anders, dus op een VM die niet Engels is geeft auditpol een fout en staat er
    # dat het niet te lezen is). Success en Failure zijn $null als de tekst niet te lezen is (alleen Engelse tekst wordt herkend); Text is de tekst van Windows.
    $p['GetAuditLogon'] = {
        $run = Invoke-NativeText (Join-Path $env:WINDIR 'System32\auditpol.exe') ('/get /subcategory:"' + $script:AuditLogonSubcategory + '" /r')
        if ($run.ExitCode -ne 0) { throw ('auditpol /get mislukte (afsluitcode ' + $run.ExitCode + ')') }
        $text = ''
        foreach ($line in ($run.Text -split "`r?`n")) {
            $fields = @($line.Split(','))
            # De gegevensregel van /r heeft de naam van de subcategorie als derde veld en de instelling als vijfde; de kopregel heeft Subcategory als derde veld.
            if ($fields.Count -ge 5 -and ([string] $fields[2]).Trim() -ieq $script:AuditLogonSubcategory) { $text = ([string] $fields[4]).Trim() }
        }
        $success = $null
        $failure = $null
        if ($text -ieq 'Success and Failure') { $success = $true; $failure = $true }
        elseif ($text -ieq 'Success') { $success = $true; $failure = $false }
        elseif ($text -ieq 'Failure') { $success = $false; $failure = $true }
        elseif ($text -ieq 'No Auditing') { $success = $false; $failure = $false }
        return [pscustomobject]@{ Success = $success; Failure = $failure; Text = $text }
    }
    $p['SetAuditLogon'] = {
        param($Success, $Failure)
        $successText = 'disable'
        if ($Success) { $successText = 'enable' }
        $failureText = 'disable'
        if ($Failure) { $failureText = 'enable' }
        $run = Invoke-NativeText (Join-Path $env:WINDIR 'System32\auditpol.exe') ('/set /subcategory:"' + $script:AuditLogonSubcategory + '" /success:' + $successText + ' /failure:' + $failureText)
        if ($run.ExitCode -ne 0) { throw ('auditpol /set mislukte (afsluitcode ' + $run.ExitCode + ')') }
    }
    # Een logboek aan of uit zetten (wevtutil.exe sl <naam> /e:true|false).
    $p['SetEventLogEnabled'] = {
        param($Name, $Enabled)
        $flag = 'false'
        if ($Enabled) { $flag = 'true' }
        $run = Invoke-NativeText (Join-Path $env:WINDIR 'System32\wevtutil.exe') ('sl "' + $Name + '" /e:' + $flag)
        if ($run.ExitCode -ne 0) { throw ('wevtutil sl mislukte (afsluitcode ' + $run.ExitCode + ')') }
    }
    # De beveiligingsfuncties van Windows volgens WMI (Win32_DeviceGuard): wat is ingesteld en wat draait. Geen klasse of geen naamruimte is een fout.
    $p['GetDeviceGuard'] = {
        $found = @(Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop)
        if ($found.Count -eq 0) { return $null }
        $configured = New-Object System.Collections.Generic.List[int]
        foreach ($value in @($found[0].SecurityServicesConfigured)) { if ($null -ne $value) { [void] $configured.Add([int] $value) } }
        $running = New-Object System.Collections.Generic.List[int]
        foreach ($value in @($found[0].SecurityServicesRunning)) { if ($null -ne $value) { [void] $running.Add([int] $value) } }
        return [pscustomobject]@{ Configured = $configured.ToArray(); Running = $running.ToArray(); Status = [int] $found[0].VirtualizationBasedSecurityStatus }
    }
    # Een proces starten als een ander account, voor de strategie StartProcess (de gewone Capture en het laboratorium) en StartProcessBuiltinAdmin (alleen het laboratorium). Niet met
    # Start-Process -Credential of een andere CreateProcessWithLogonW-route: Learn (CreateProcessWithLogonW, Remarks) zegt dat die niet werkt vanuit een proces dat als LocalSystem
    # draait. In plaats daarvan LogonUser, LoadUserProfile, CreateEnvironmentBlock en CreateProcessAsUser met een lege lpDesktop (zie RiseNative.Launch). Geeft het proces-ID; de
    # aantekeningen staan in GetStartNotes. Een fout (LogonUser, CreateProcessAsUser, Add-Type) gaat ongewijzigd naar de aanroeper, met de Win32-foutcode in NativeErrorCode.
    # PrepareNative compileert de native hulpklasse vooraf, zodat een Add-Type dat faalt een controle is (native-hulpklasse) die de run stopt voor er iets is gewijzigd.
    $p['PrepareNative'] = { Initialize-RiseNative }
    $p['StartProcessAs'] = {
        param($FilePath, $Arguments, $UserName, $Secret, $WorkingDirectory)
        Initialize-RiseNative
        $account = Split-AccountName $UserName
        $script:StartedProcess = [RiseNative]::Launch($account.User, $account.Domain, $Secret, $FilePath, $Arguments, $WorkingDirectory, $true, ([int] $script:LaunchSeconds * 1000))
        return [int] $script:StartedProcess.ProcessId
    }
    # De aantekeningen van de laatste start (welk logontype, het token, het profiel, poging 1 en 2), ook als de start mislukte.
    $p['GetStartNotes'] = {
        if (-not ('RiseNative' -as [type])) { return , @() }
        return , @([RiseNative]::LastNotes)
    }
    # Het proces dat StartProcessAs startte: $null als er geen is, anders HasExited en ExitCode (de code als niet-negatief getal, UInt32 uit GetExitCodeProcess, zoals een
    # taakresultaat; $null als Windows hem niet geeft).
    $p['GetStartedProcess'] = {
        if ($null -eq $script:StartedProcess) { return $null }
        $exited = $false
        $code = $null
        try {
            $exited = [bool] $script:StartedProcess.HasExited()
            if ($exited -and [bool] $script:StartedProcess.ExitCodeKnown) { $code = [int64] $script:StartedProcess.ExitCode }
        }
        catch { $exited = $false }
        return [pscustomobject]@{ ProcessId = [int] $script:StartedProcess.ProcessId; HasExited = $exited; ExitCode = $code }
    }
    # Sluit alles van het gestarte proces (het proceshandvat, het profiel, de ACE's en het token) en geeft de aantekeningen die dat opleverde.
    $p['CloseStartedProcess'] = {
        if ($null -eq $script:StartedProcess) { return , @() }
        $before = @([RiseNative]::LastNotes).Count
        try { $script:StartedProcess.Dispose() } finally { $script:StartedProcess = $null }
        return , @(@([RiseNative]::LastNotes) | Select-Object -Skip $before)
    }
    # LogonUser voor een account met BATCH, INTERACTIVE en NETWORK: Type, Ok, Error (Win32), Ms en Text van Windows per type. Elk token gaat meteen dicht.
    $p['LogonProbe'] = {
        param($UserName, $Secret)
        Initialize-RiseNative
        $account = Split-AccountName $UserName
        $found = New-Object System.Collections.Generic.List[object]
        foreach ($result in [RiseNative]::Probe($account.User, $account.Domain, $Secret, ([int] $script:LogonProbeSeconds * 1000))) {
            [void] $found.Add([pscustomobject]@{ Type = [string] $result.Type; Ok = [bool] $result.Ok; Error = [int] $result.Error; Ms = [int64] $result.Milliseconds; Text = [string] $result.Message })
        }
        return , $found.ToArray()
    }
    # Stopt elke sysprep.exe met zijn kindprocessen (taskkill /F /T /IM). Alleen het laboratorium gebruikt dit. Geeft de afsluitcode van taskkill
    # (0, of 128 als er geen proces was).
    $p['StopSysprepProcesses'] = {
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = Join-Path $env:WINDIR 'System32\taskkill.exe'
        $start.Arguments = '/F /T /IM sysprep.exe'
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $null = $process.StandardOutput.ReadToEnd()
        $null = $process.StandardError.ReadToEnd()
        $process.WaitForExit()
        return [int] $process.ExitCode
    }
    $p['Sleep'] = { param($Seconds) Start-Sleep -Seconds $Seconds }
    $p['Now'] = { return [DateTimeOffset]::Now }
    return $p
}

function Add-Check {
    param([string] $Name, [string] $Code, [string] $Detail)
    $ok = ($Code -eq '')
    [void] $script:Checks.Add([pscustomobject]@{ Name = $Name; Ok = $ok; Code = $Code })
    if ($ok) {
        Add-Line ('CONTROLE ' + $Name + ': OK')
    }
    elseif ($Detail) {
        Add-Line ('CONTROLE ' + $Name + ': FOUT ' + $Code + ' (' + $Detail + ')')
    }
    else {
        Add-Line ('CONTROLE ' + $Name + ': FOUT ' + $Code)
    }
}

function Get-JsonProperty {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

# De staat die Lockdown.ps1 als allerlaatste schrijft: schemaVersion 1, mode apply, dataSha256 en de stappen, de laatste is
# remove-staging. Geeft een code, of een lege tekst als de staat klopt.
function Get-LockdownStateCode {
    param([string] $Path)
    if (-not [System.IO.File]::Exists($Path)) { return 'lockdown-state-missing' }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $offset = 0
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $offset = 3 }
        if ($bytes.Length - $offset -gt 1MB) { return 'lockdown-state-invalid' }
        $state = [System.Text.Encoding]::UTF8.GetString($bytes, $offset, $bytes.Length - $offset) | ConvertFrom-Json
    }
    catch {
        return 'lockdown-state-invalid'
    }
    if ($null -eq $state) { return 'lockdown-state-invalid' }
    if ((Get-JsonProperty $state 'schemaVersion') -ne 1) { return 'lockdown-state-invalid' }
    if ([string] (Get-JsonProperty $state 'mode') -cne 'apply') { return 'lockdown-state-invalid' }
    if ([string] (Get-JsonProperty $state 'dataSha256') -cnotmatch '^[0-9a-f]{64}$') { return 'lockdown-state-invalid' }
    $steps = @(Get-JsonProperty $state 'steps' | Where-Object { $null -ne $_ })
    if ($steps.Count -lt 1) { return 'lockdown-state-invalid' }
    if ([string] (Get-JsonProperty ($steps[$steps.Count - 1]) 'name') -cne 'remove-staging') { return 'lockdown-state-invalid' }
    return ''
}

function Get-ChildName {
    param([string] $Path, [string[]] $Except = @())
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return , @() }
    $names = @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Where-Object { $Except -notcontains $_.Name } | ForEach-Object { $_.Name })
    return , $names
}

function Join-Names {
    param([string[]] $Names, [int] $Max = 5)
    $shown = @($Names | Select-Object -First $Max)
    $text = $shown -join ', '
    if ($Names.Count -gt $Max) { $text += ', ... (' + $Names.Count + ' in totaal)' }
    return $text
}

# De mappen in C:\Packages\Plugins die niet van Microsoft.CPlat.Core zijn: dat zijn Azure-extensies.
function Get-ExtensionName {
    $plugins = Join-Path $PackagesRoot 'Plugins'
    if (-not (Test-Path -LiteralPath $plugins -PathType Container)) { return , @() }
    $names = @(Get-ChildItem -LiteralPath $plugins -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notlike 'Microsoft.CPlat.Core.*' } | ForEach-Object { $_.Name } | Sort-Object)
    return , $names
}

# Het rechtenrecord uit secedit is een hashtable van naam naar de lijst met SID's ('*S-1-5-32-544').
function Get-RightPrincipal {
    param($Rights, [string] $Name)
    if ($Rights -is [hashtable] -and $Rights.ContainsKey($Name)) { return ConvertTo-List $Rights[$Name] }
    return , @()
}

# Een willekeurig wachtwoord van 32 tekens met een hoofdletter, een kleine letter, een cijfer en een teken, uit
# RNGCryptoServiceProvider (zonder vertekening: verwerpen in plaats van afronden). Geen tekens die een opdrachtregel of XML
# storen. Het wachtwoord gaat alleen naar de providers CreateAccount en RegisterTask.
function New-RandomPassword {
    $classes = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!#*+=?@_-')
    $all = $classes -join ''
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    try {
        $buffer = New-Object byte[] 1
        $next = {
            param([int] $Count)
            $limit = 256 - (256 % $Count)
            while ($true) {
                $rng.GetBytes($buffer)
                if ($buffer[0] -lt $limit) { return ([int] $buffer[0] % $Count) }
            }
        }
        $chars = New-Object System.Collections.Generic.List[char]
        foreach ($class in $classes) { [void] $chars.Add($class[(& $next $class.Length)]) }
        while ($chars.Count -lt $script:PasswordLength) { [void] $chars.Add($all[(& $next $all.Length)]) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = & $next ($i + 1)
            $swap = $chars[$i]
            $chars[$i] = $chars[$j]
            $chars[$j] = $swap
        }
        return (-join $chars.ToArray())
    }
    finally {
        $rng.Dispose()
    }
}

# Tekst voor de diagnose van een openstaande herstart: ASCII, zonder de voorvoegsels van het register (\??\ en !), zonder gebruikersnamen
# (onder Users komt <naam> in de plaats; Public, Default en de eigen accounts rise-* blijven) en zonder ID's (GUID's en SID's), ingekort tot
# $MaxLength tekens. -Collapse maakt van meer spaties een spatie; -StripDate haalt een datum vooraan weg (de logboeken van Setup).
function ConvertTo-DiagText {
    param([AllowNull()][string] $Text, [int] $MaxLength, [switch] $Collapse, [switch] $StripDate)
    if ($null -eq $Text) { return '' }
    $clean = [regex]::Replace($Text, '\A!?\\[?]{2}\\', '')
    if ($StripDate) { $clean = [regex]::Replace($clean, '\A\s*[0-9]{4}-[0-9]{2}-[0-9]{2}[ T]', '') }
    # De profielmappen van de accounts van deze run (het tijdelijke account en het ingebouwde beheerdersaccount, ook met een achtervoegsel als .COMPUTER) blijven
    # leesbaar; de mappen van andere gebruikers niet.
    $keep = 'Public|Default|All Users|rise-[^\\]*'
    if ($null -ne $script:LogonUsers) {
        foreach ($name in @($script:LogonUsers)) {
            if ($name) { $keep += '|' + [regex]::Escape([string] $name) + '(\.[^\\]*)?' }
        }
    }
    $clean = [regex]::Replace($clean, '(?i)(\\Users\\)(?!(' + $keep + ')(\\|\z))[^\\]+', '${1}<naam>')
    $clean = [regex]::Replace($clean, '(?i)[{(]?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[})]?', '<guid>')
    $clean = [regex]::Replace($clean, '(?i)\bS-1-[0-9]+(-[0-9]+){2,}', '<sid>')
    if ($Collapse) { $clean = [regex]::Replace($clean.Trim(), '[ \t]{2,}', ' ') }
    return (ConvertTo-AsciiText -Text $clean -MaxLength $MaxLength)
}

function Get-YesNo {
    param($Value)
    if ($null -eq $Value) { return 'onbekend' }
    if ([bool] $Value) { return 'ja' }
    return 'nee'
}

# Wat er aan herstart en servicing openstaat, voor de uitvoer: welke CBS-sleutels er zijn (RebootPending, RebootInProgress, PackagesPending
# met de eerste pakketten), de waarden van de sleutel RebootRequired van Windows Update en de eerste vermeldingen van
# PendingFileRenameOperations (alleen het bronpad: de waarde heeft paren van bron en doel). Elke bron wordt apart gelezen en een bron die
# niet te lezen is, komt in Unreadable: de diagnose breekt de run nooit af. De controles zelf lezen het register los hiervan.
function Get-RebootEvidence {
    param([hashtable] $P)
    $evidence = [pscustomobject]@{
        CbsRebootPending = $null
        CbsRebootInProgress = $null
        CbsPackagesPending = $null
        PackageTotal = 0
        PackageNames = @()
        WuRebootRequired = $null
        WuValues = @()
        RenameTotal = 0
        RenameSources = @()
        Unreadable = (New-Object System.Collections.Generic.List[string])
    }
    foreach ($name in 'RebootPending', 'RebootInProgress', 'PackagesPending') {
        try { $evidence.('Cbs' + $name) = [bool] (& $P['RegistryKeyExists'] ($script:CbsRoot + '\' + $name)) } catch { [void] $evidence.Unreadable.Add('CBS ' + $name) }
    }
    try { $evidence.WuRebootRequired = [bool] (& $P['RegistryKeyExists'] $script:WuKey) } catch { [void] $evidence.Unreadable.Add('Windows Update RebootRequired') }
    if ($evidence.CbsPackagesPending -eq $true) {
        try {
            $packages = ConvertTo-List (& $P['GetRegistrySubKeyNames'] ($script:CbsRoot + '\PackagesPending'))
            $evidence.PackageTotal = $packages.Count
            $evidence.PackageNames = @($packages | Select-Object -First $script:DiagNameLimit | ForEach-Object { ConvertTo-DiagText -Text ([string] $_) -MaxLength $script:DiagNameChars })
        }
        catch { [void] $evidence.Unreadable.Add('CBS PackagesPending (pakketten)') }
    }
    if ($evidence.WuRebootRequired -eq $true) {
        try {
            $valueNames = ConvertTo-List (& $P['GetRegistryValueNames'] $script:WuKey)
            $values = New-Object System.Collections.Generic.List[string]
            foreach ($valueName in @($valueNames | Select-Object -First $script:DiagNameLimit)) {
                $data = & $P['GetRegistryValue'] $script:WuKey ([string] $valueName)
                [void] $values.Add((ConvertTo-DiagText -Text (([string] $valueName) + '=' + (@($data) -join ',')) -MaxLength 60))
            }
            $evidence.WuValues = $values.ToArray()
        }
        catch { [void] $evidence.Unreadable.Add('Windows Update RebootRequired (waarden)') }
    }
    try {
        $flat = New-Object System.Collections.Generic.List[string]
        foreach ($entry in (ConvertTo-List (& $P['GetRegistryValue'] $script:SessionManagerKey 'PendingFileRenameOperations'))) {
            foreach ($text in @($entry)) { [void] $flat.Add([string] $text) }
        }
        $sources = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $flat.Count; $i += 2) {
            if ($flat[$i] -ne '') { [void] $sources.Add($flat[$i]) }
        }
        $evidence.RenameTotal = $sources.Count
        $evidence.RenameSources = @($sources | Select-Object -First $script:DiagFileLimit | ForEach-Object { ConvertTo-DiagText -Text $_ -MaxLength $script:DiagPathChars })
    }
    catch { [void] $evidence.Unreadable.Add('PendingFileRenameOperations') }
    return $evidence
}

# De diagnose van een openstaande herstart als regels met het voorvoegsel DIAGNOSE herstart: ASCII, geen gebruikersnamen en geen ID's, samen
# hoogstens $script:DiagBudgetChars tekens zodat ze met de rest van de uitvoer onder de 3500 bytes van Run Command blijven.
function Write-RebootDiagnosis {
    param($Evidence)
    $prefix = 'DIAGNOSE herstart: '
    $lines = New-Object System.Collections.Generic.List[string]
    $cbs = 'CBS RebootPending ' + (Get-YesNo $Evidence.CbsRebootPending) + ', RebootInProgress ' + (Get-YesNo $Evidence.CbsRebootInProgress) + ', PackagesPending ' + (Get-YesNo $Evidence.CbsPackagesPending)
    if ($Evidence.PackageTotal -gt 0) { $cbs += ' (' + $Evidence.PackageTotal + ' pakket(ten))' }
    [void] $lines.Add($cbs)
    $wu = 'Windows Update RebootRequired ' + (Get-YesNo $Evidence.WuRebootRequired)
    if ($Evidence.WuValues.Count -gt 0) { $wu += ' (waarden: ' + ($Evidence.WuValues -join ', ') + ')' }
    elseif ($Evidence.WuRebootRequired -eq $true) { $wu += ' (geen waarden)' }
    [void] $lines.Add($wu)
    if ($Evidence.RenameTotal -eq 0) {
        [void] $lines.Add('PendingFileRenameOperations: geen')
    }
    else {
        $head = 'PendingFileRenameOperations: ' + $Evidence.RenameTotal + ' vermelding(en)'
        if ($Evidence.RenameTotal -gt $script:DiagFileLimit) { $head += ', de eerste ' + $script:DiagFileLimit + ' (alleen het bronpad)' } else { $head += ' (alleen het bronpad)' }
        [void] $lines.Add($head)
        $index = 0
        foreach ($source in $Evidence.RenameSources) { $index++; [void] $lines.Add('  ' + $index + '. ' + $source) }
    }
    if ($Evidence.PackageNames.Count -gt 0) {
        [void] $lines.Add('PackagesPending: de eerste ' + $Evidence.PackageNames.Count + ' van ' + $Evidence.PackageTotal)
        $index = 0
        foreach ($name in $Evidence.PackageNames) { $index++; [void] $lines.Add('  ' + $index + '. ' + $name) }
    }
    if ($Evidence.Unreadable.Count -gt 0) { [void] $lines.Add('niet te lezen: ' + ($Evidence.Unreadable -join ', ')) }
    $used = 0
    foreach ($line in $lines) {
        $text = $prefix + $line
        if ($used + $text.Length -gt $script:DiagBudgetChars) { Add-Line ($prefix + '... (ingekort)'); break }
        $used += $text.Length + 2
        Add-Line $text
    }
}

function Get-MarkerPath {
    return (Join-Path (Join-Path $Root 'state') $script:MarkerLeaf)
}

# Haalt de markering van de bouw-VM weg: de laatste actie voor sysprep start (een taak die start, of het proces dat het script zelf start). De VM draait dan minstens 120
# seconden, dus de taak RISE First Boot is al gestart en weer gestopt en kan niet meer beginnen nadat de markering weg is. Faalt dit, dan start sysprep niet en blijft de markering
# staan: de code marker-remove-failed. Het laboratorium heeft geen markering en roept dit niet aan.
function Remove-BuildMarker {
    param([hashtable] $P, [string] $MarkerPath)
    try { [void] (& $P['RemoveMarker'] $MarkerPath) } catch { throw 'marker-remove-failed' }
    if ([bool] (& $P['MarkerExists'] $MarkerPath)) { throw 'marker-remove-failed' }
    Add-Line ('OK: de markering is verwijderd, als laatste voor de start van sysprep: ' + $MarkerPath)
}

# De controles op wat van RISE op de VM staat: de lockdown is klaar, de markering van de bouw-VM (alleen in de fase Capture: die eist ze;
# de fase Mark schrijft ze nog), er is geen state en geen logboek van een eerste start, geen half bestand en de taak RISE First Boot is
# er, staat aan en draait niet. De markering is het enige bestand in state dat naast lockdown.json mag staan. Beide fasen doen deze controles.
function Invoke-StateCheck {
    param([hashtable] $P, [bool] $MarkerRequired)

    $statePath = Join-Path (Join-Path $Root 'state') 'lockdown.json'
    Add-Check -Name 'lockdown-klaar' -Code (Get-LockdownStateCode -Path $statePath) -Detail $statePath

    if ($MarkerRequired) {
        $code = ''
        if (-not [bool] (& $P['MarkerExists'] (Get-MarkerPath))) { $code = 'build-marker-missing' }
        Add-Check -Name 'bouw-markering' -Code $code -Detail (Get-MarkerPath)
    }

    $code = ''
    $detail = ''
    $others = Get-ChildName -Path (Join-Path $Root 'state') -Except @('lockdown.json', $script:MarkerLeaf)
    if ($others.Count -gt 0) { $code = 'state-not-empty'; $detail = Join-Names -Names $others }
    Add-Check -Name 'rise-state-leeg' -Code $code -Detail $detail

    $code = ''
    $detail = ''
    $logs = Get-ChildName -Path (Join-Path $Root 'logs')
    if ($logs.Count -gt 0) { $code = 'rise-logs-not-empty'; $detail = Join-Names -Names $logs }
    Add-Check -Name 'rise-logs-leeg' -Code $code -Detail $detail

    $code = ''
    $detail = ''
    $temporary = @()
    if (Test-Path -LiteralPath $Root -PathType Container) {
        $temporary = @(Get-ChildItem -LiteralPath $Root -Filter '*.rise-tmp' -File -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    }
    if ($temporary.Count -gt 0) { $code = 'rise-temp-files'; $detail = Join-Names -Names $temporary }
    Add-Check -Name 'rise-tijdelijke-bestanden' -Code $code -Detail $detail

    $code = ''
    $task = & $P['GetTask'] $script:FirstBootTaskName
    if ($null -eq $task) { $code = 'first-boot-task-missing' }
    elseif ([string] $task.State -eq 'Disabled') { $code = 'first-boot-task-disabled' }
    elseif ([string] $task.State -eq 'Running') { $code = 'first-boot-task-running' }
    Add-Check -Name 'eerste-start-taak' -Code $code -Detail ''
}

function Invoke-CaptureCheck {
    param([hashtable] $P, [string] $SysprepPath)

    $code = ''
    if (-not [bool] (& $P['Is64BitProcess'])) { $code = 'process-not-64-bit' }
    Add-Check -Name 'proces-64-bit' -Code $code -Detail ''

    if ($Apply) {
        $code = ''
        if (-not [bool] (& $P['IsElevated'])) { $code = 'not-elevated' }
        Add-Check -Name 'beheerder' -Code $code -Detail ''
    }

    # Het laboratorium slaat de controles op wat van RISE op de VM staat over (lockdown, markering, state, logs, eerste-start-taak, bouwmap): de VM
    # is weggegooid en kan een eerdere poging als rest hebben.
    if (-not $Lab) {
        Invoke-StateCheck -P $P -MarkerRequired $true

        $code = ''
        if (Test-Path -LiteralPath $StagingRoot) { $code = 'staging-present' }
        Add-Check -Name 'bouwmap-weg' -Code $code -Detail $StagingRoot
    }
    $reasons = New-Object System.Collections.Generic.List[string]
    if ([bool] (& $P['RegistryKeyExists'] ($script:CbsRoot + '\RebootPending'))) { [void] $reasons.Add('CBS RebootPending') }
    if ([bool] (& $P['RegistryKeyExists'] $script:WuKey)) { [void] $reasons.Add('Windows Update RebootRequired') }
    $pending = $false
    foreach ($entry in (ConvertTo-List (& $P['GetRegistryValue'] $script:SessionManagerKey 'PendingFileRenameOperations'))) {
        foreach ($text in @($entry)) {
            if (-not [string]::IsNullOrEmpty([string] $text)) { $pending = $true }
        }
    }
    if ($pending) { [void] $reasons.Add('PendingFileRenameOperations') }
    $code = ''
    if ($reasons.Count -gt 0) { $code = 'reboot-pending' }
    Add-Check -Name 'geen-herstart-nodig' -Code $code -Detail ($reasons -join ', ')

    $reasons = New-Object System.Collections.Generic.List[string]
    foreach ($name in 'RebootInProgress', 'PackagesPending') {
        if ([bool] (& $P['RegistryKeyExists'] ($script:CbsRoot + '\' + $name))) { [void] $reasons.Add('CBS ' + $name) }
    }
    if ([bool] (& $P['ProcessRunning'] 'TiWorker')) { [void] $reasons.Add('TiWorker draait') }
    $code = ''
    if ($reasons.Count -gt 0) { $code = 'servicing-pending' }
    Add-Check -Name 'geen-openstaande-servicing' -Code $code -Detail ($reasons -join ', ')

    $extensions = Get-ExtensionName
    $code = ''
    if ($extensions.Count -gt 0) { $code = 'extensions-present' }
    Add-Check -Name 'geen-extensies' -Code $code -Detail ''
    $shown = 0
    foreach ($name in $extensions) {
        if ($shown -ge $script:ListLimit) { Add-Line ('... en ' + ($extensions.Count - $shown) + ' extensie(s) meer'); break }
        Add-Line ('EXTENSIE: ' + $name + ' (de orchestrator moet deze verwijderen)')
        $shown++
    }

    $code = ''
    $detail = ''
    try {
        $volumes = ConvertTo-List (& $P['GetEncryptedVolumes'])
        $bad = New-Object System.Collections.Generic.List[string]
        foreach ($volume in $volumes) {
            $status = Get-JsonProperty $volume 'ConversionStatus'
            if ($null -eq $status) { [void] $bad.Add(([string] (Get-JsonProperty $volume 'Volume')) + ' onbekend') }
            elseif ([int] $status -ne 0) { [void] $bad.Add(([string] (Get-JsonProperty $volume 'Volume')) + ' status ' + [int] $status) }
        }
        if ($bad.Count -gt 0) { $code = 'bitlocker-not-decrypted'; $detail = $bad -join ', ' }
    }
    catch {
        $code = 'bitlocker-unknown'
        $detail = [string] $_.Exception.Message
    }
    Add-Check -Name 'bitlocker-ontsleuteld' -Code $code -Detail $detail

    $code = ''
    $start = & $P['GetRegistryValue'] $script:CdromKey 'Start'
    $detail = 'Start=afwezig'
    if ($null -ne $start) { $detail = 'Start=' + [string] $start }
    if ($null -eq $start -or [string] $start -ne '1') { $code = 'cdrom-disabled' }
    Add-Check -Name 'dvd-driver-aan' -Code $code -Detail $detail

    $code = ''
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:AgentServiceNames) {
        if (-not [bool] (& $P['GetService'] $name).Exists) { [void] $missing.Add($name) }
    }
    if ($missing.Count -gt 0) { $code = 'vm-agent-missing' }
    Add-Check -Name 'vm-agent-aanwezig' -Code $code -Detail ($missing -join ', ')

    $code = ''
    $imageState = [string] (& $P['GetImageState'])
    if ($imageState -cne 'IMAGE_STATE_COMPLETE') { $code = 'image-state-unexpected' }
    Add-Check -Name 'image-state-klaar' -Code $code -Detail ('ImageState=' + $imageState)

    # Geen account of profiel dat met rise- begint, behalve het account van dit script zelf en zijn profiel: de opruiming aan het begin
    # pakt die mee. Een rest van een eerdere uitvoering blokkeert dus vooraf en niet pas na sysprep.
    $code = ''
    $detail = ''
    try {
        $accounts = ConvertTo-List (& $P['GetRiseAccounts'])
        $profiles = ConvertTo-List (& $P['GetRiseProfileLeftovers'])
        $ownExists = ($accounts -contains $AccountName)
        $own = '^' + [regex]::Escape($AccountName) + '(\..+)?$'
        $found = New-Object System.Collections.Generic.List[string]
        foreach ($name in $accounts) {
            if ([string] $name -ine $AccountName) { [void] $found.Add('account ' + [string] $name) }
        }
        foreach ($path in $profiles) {
            $leaf = [System.IO.Path]::GetFileName(([string] $path).TrimEnd('\'))
            if ($ownExists -and $leaf -match $own) { continue }
            [void] $found.Add('profiel ' + $leaf)
        }
        if ($found.Count -gt 0) { $code = 'rise-leftovers-present'; $detail = Join-Names -Names $found.ToArray() }
    }
    catch {
        $code = 'rise-leftovers-unknown'
        $detail = [string] $_.Exception.Message
    }
    Add-Check -Name 'geen-rise-resten' -Code $code -Detail $detail

    # De strategie System meldt SYSTEM aan zonder wachtwoord en heeft het recht Aanmelden als batchtaak niet nodig; de strategieen met een gestart proces (geen
    # taak) ook niet: het laboratorium wil juist meten wat er dan gebeurt.
    if (-not ($Lab -and ($Strategy -eq 'System' -or ($script:ProcessStrategies -contains $Strategy)))) {
        $code = ''
        $detail = ''
        try {
            $rights = & $P['GetUserRights']
            $allowed = Get-RightPrincipal -Rights $rights -Name 'SeBatchLogonRight'
            $denied = Get-RightPrincipal -Rights $rights -Name 'SeDenyBatchLogonRight'
            if ($allowed -notcontains $script:AdministratorsSid) {
                $code = 'batch-logon-right-missing'
            }
            else {
                foreach ($sid in $script:DeniedBatchSids) {
                    if ($denied -contains $sid) { $code = 'batch-logon-right-denied'; $detail = 'SeDenyBatchLogonRight bevat ' + $sid }
                }
            }
        }
        catch {
            $code = 'user-rights-unreadable'
            $detail = [string] $_.Exception.Message
        }
        Add-Check -Name 'aanmeldrecht-batchtaak' -Code $code -Detail $detail
    }

    $code = ''
    if (-not [System.IO.File]::Exists($SysprepPath)) { $code = 'sysprep-missing' }
    elseif ([bool] (& $P['ProcessRunning'] 'sysprep')) { $code = 'sysprep-running' }
    Add-Check -Name 'sysprep' -Code $code -Detail $SysprepPath

    # De strategieen met een gestart proces (StartProcess en StartProcessBuiltinAdmin) compileren de native hulpklasse (Add-Type) voor LogonUser en CreateProcessAsUser. Dat doet de
    # controle nu al, alleen met -Apply: faalt Add-Type (geblokkeerd, of een compilatiefout), dan stopt het script voor er iets is gewijzigd (voor de markering weg is en voor er een
    # account is) en staat de fout in de uitvoer. Een mislukking later is dan een fout van Windows (LogonUser, CreateProcessAsUser), niet van het compileren.
    if ($Apply -and ($script:ProcessStrategies -contains $Strategy)) {
        $code = ''
        $detail = ''
        try { [void] (& $P['PrepareNative']) }
        catch {
            $code = 'native-compile-failed'
            $detail = 'zie NATIVEFOUT'
            Add-LongText -Prefix 'NATIVEFOUT: ' -Text (Get-FullExceptionText $_)
        }
        Add-Check -Name 'native-hulpklasse' -Code $code -Detail $detail
    }
}

# Wist de bestanden onder een map en laat de map zelf staan. Een koppeling (junction of symlink) wordt nooit gevolgd. Een
# bestand dat in gebruik is, blijft staan en telt als Busy; -KeepFile blijft ook staan (Kept). De lege submappen verdwijnen mee.
# Met -CountOnly wordt er niets gewist: Removed is dan het aantal bestanden dat verdwijnt.
function Clear-Directory {
    param([string] $Path, [string] $KeepFile, [bool] $CountOnly)
    $result = [pscustomobject]@{ Present = $false; Removed = 0; Busy = 0; Kept = 0 }
    if (-not [System.IO.Directory]::Exists($Path)) { return $result }
    $result.Present = $true
    $rootInfo = New-Object System.IO.DirectoryInfo($Path)
    if (($rootInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $result.Busy++; return $result }
    $directories = New-Object System.Collections.Generic.List[string]
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $info = New-Object System.IO.DirectoryInfo($stack.Pop())
        try { $files = @($info.EnumerateFiles()) } catch { $result.Busy++; continue }
        foreach ($file in $files) {
            if ($KeepFile -and [string]::Equals($file.FullName, $KeepFile, [StringComparison]::OrdinalIgnoreCase)) { $result.Kept++; continue }
            if ($CountOnly) { $result.Removed++; continue }
            try {
                if (($file.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) { $file.Attributes = [System.IO.FileAttributes]::Normal }
                $file.Delete()
                $result.Removed++
            }
            catch {
                $result.Busy++
            }
        }
        try { $children = @($info.EnumerateDirectories()) } catch { $result.Busy++; continue }
        foreach ($child in $children) {
            if (($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                if (-not $CountOnly) {
                    try { $child.Delete(); $result.Removed++ } catch { $result.Busy++ }
                }
                continue
            }
            [void] $directories.Add($child.FullName)
            $stack.Push($child.FullName)
        }
    }
    if (-not $CountOnly) {
        for ($i = $directories.Count - 1; $i -ge 0; $i--) {
            # Een map die niet leeg is (een bestand in gebruik) blijft staan; dat is geen fout.
            try { [System.IO.Directory]::Delete($directories[$i], $false) } catch { $null = $_ }
        }
    }
    return $result
}

# Wat er gewist wordt. Fatal: blijft er iets staan, dan stopt het script (Panther kan sysprep storen en kan gegevens van de
# inrichting van de VM bevatten; de logs van een eerdere sysprep zijn het bewijs bij een fout in deze run).
function Get-CleanupTarget {
    $targets = New-Object System.Collections.Generic.List[object]
    $add = {
        param($Label, $Path, $Fatal)
        [void] $targets.Add([pscustomobject]@{ Label = $Label; Path = $Path; Fatal = $Fatal })
    }
    & $add 'Panther' (Join-Path $WindowsDirectory 'Panther') $true
    & $add 'Sysprep Panther' (Join-Path $WindowsDirectory 'System32\Sysprep\Panther') $true
    & $add 'Windows Update Download' (Join-Path $WindowsDirectory 'SoftwareDistribution\Download') $false
    foreach ($directory in $TempDirectory) { & $add 'Temp' $directory $false }
    return , $targets.ToArray()
}

# De laatste bytes van een logbestand als tekst (gedeeld lezen, want sysprep heeft het nog open). Leeg als het niet te lezen is.
function Get-LogText {
    param([string] $Path, [int] $MaxBytes)
    if (-not [System.IO.File]::Exists($Path)) { return '' }
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        try {
            $take = [int] [Math]::Min($stream.Length, $MaxBytes)
            [void] $stream.Seek(-1 * $take, [System.IO.SeekOrigin]::End)
            $buffer = New-Object byte[] $take
            $read = $stream.Read($buffer, 0, $take)
            return [System.Text.Encoding]::UTF8.GetString($buffer, 0, $read)
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        return ''
    }
}

# De laatste regels van een logbestand, ASCII, samen (met het voorvoegsel) hoogstens $MaxChars tekens.
function Get-LogTail {
    param([string] $Path, [int] $MaxChars, [string] $Prefix)
    $text = Get-LogText -Path $Path -MaxBytes 8192
    $lines = @($text -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
    $budget = $MaxChars
    $tail = New-Object System.Collections.Generic.List[string]
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = ConvertTo-AsciiText -Text $lines[$i].Trim() -MaxLength (200 - $Prefix.Length)
        if ($line.Length + $Prefix.Length -gt $budget) { break }
        $tail.Insert(0, $Prefix + $line)
        $budget -= $line.Length + $Prefix.Length
    }
    return , $tail.ToArray()
}

# Bij een mislukking: de staarten van setuperr.log en setupact.log (elk hoogstens 600 tekens) en de namen van de pakketten uit de regels
# met 0x80073cf2 (Learn: een Store-app die voor een gebruiker is bijgewerkt maar niet voor iedereen is geprovisioned). Zo staat bij een
# AppX-fout het pakket in de uitvoer van de run zelf.
function Write-SysprepLog {
    $directory = Join-Path $WindowsDirectory 'System32\Sysprep\Panther'
    foreach ($entry in @(@('setuperr.log', 'SETUPERR: '), @('setupact.log', 'SETUPACT: '))) {
        foreach ($line in (Get-LogTail -Path (Join-Path $directory $entry[0]) -MaxChars $script:LogTailChars -Prefix $entry[1])) { Add-Line $line }
    }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($file in 'setuperr.log', 'setupact.log') {
        $text = Get-LogText -Path (Join-Path $directory $file) -MaxBytes $script:LogScanBytes
        foreach ($line in ($text -split "`r?`n")) {
            if ($line -notmatch '(?i)0x80073cf2|was installed for a user, but not provisioned for all users') { continue }
            foreach ($match in [regex]::Matches($line, '[A-Za-z0-9][A-Za-z0-9.\-]*_[0-9][0-9.]*_[A-Za-z0-9]+_[A-Za-z0-9._~\-]*_[a-z0-9]{13}')) {
                if (-not $names.Contains($match.Value)) { [void] $names.Add($match.Value) }
            }
        }
    }
    foreach ($name in @($names | Select-Object -First $script:ListLimit)) { Add-Line ('APPX: ' + $name) }
}

# De taak: een eenmalige taak zonder trigger (hij wordt met de hand gestart), als het tijdelijke account en met de hoogste rechten.
# LogonType S4U (standaard) bewaart geen wachtwoord; Password bewaart het wachtwoord; ServiceAccount is voor SYSTEM (alleen de strategie System van het
# laboratorium; die komt niet in de XML, zie hieronder). Het wachtwoord staat nooit in de XML: het gaat apart naar RegisterTask. De werkmap is standaard
# de map van het programma (bij sysprep de Sysprep-map). De uitvoertijd van de taak is de wachttijd van het script plus 10 minuten (30 minuten bij de
# standaard van 20).
function New-SysprepTaskXml {
    param([string] $Account, [string] $SysprepPath, [string] $Arguments, [ValidateSet('S4U', 'Password', 'ServiceAccount')] [string] $LogonType = 'S4U', [string] $WorkingDirectory, [int] $TimeLimitMinutes = 30)
    if (-not $WorkingDirectory) { $WorkingDirectory = [System.IO.Path]::GetDirectoryName($SysprepPath) }
    $description = 'RISE: eenmalig sysprep als tijdelijk account (Prepare-Capture.ps1). De taak wordt na afloop verwijderd.'
    if ($LogonType -eq 'ServiceAccount') { $description = 'RISE: eenmalig sysprep als SYSTEM, alleen om te meten (Prepare-Capture.ps1, laboratorium). De taak wordt na afloop verwijderd.' }
    $lines = @(
        '<?xml version="1.0" encoding="UTF-16"?>',
        '<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">',
        '  <RegistrationInfo>',
        ('    <Description>' + [System.Security.SecurityElement]::Escape($description) + '</Description>'),
        '  </RegistrationInfo>',
        '  <Principals>',
        '    <Principal id="Author">',
        ('      <UserId>' + [System.Security.SecurityElement]::Escape($Account) + '</UserId>'),
        ('      <LogonType>' + $LogonType + '</LogonType>'),
        '      <RunLevel>HighestAvailable</RunLevel>',
        '    </Principal>',
        '  </Principals>',
        '  <Settings>',
        '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>',
        '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>',
        '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>',
        '    <StartWhenAvailable>false</StartWhenAvailable>',
        '    <RunOnlyIfNetworkAvailable>false</RunOnlyIfNetworkAvailable>',
        '    <AllowStartOnDemand>true</AllowStartOnDemand>',
        '    <Enabled>true</Enabled>',
        '    <Hidden>false</Hidden>',
        ('    <ExecutionTimeLimit>PT' + [string] $TimeLimitMinutes + 'M</ExecutionTimeLimit>'),
        '    <Priority>5</Priority>',
        '  </Settings>',
        '  <Actions Context="Author">',
        '    <Exec>',
        ('      <Command>' + [System.Security.SecurityElement]::Escape($SysprepPath) + '</Command>'),
        ('      <Arguments>' + [System.Security.SecurityElement]::Escape($Arguments) + '</Arguments>'),
        ('      <WorkingDirectory>' + [System.Security.SecurityElement]::Escape($WorkingDirectory) + '</WorkingDirectory>'),
        '    </Exec>',
        '  </Actions>',
        '</Task>'
    )
    # Het XML-schema van de Taakplanner kent het logontype ServiceAccount niet (alleen S4U, Password, InteractiveToken en InteractiveTokenOrPassword): voor SYSTEM
    # staat er geen LogonType in de XML en krijgt RegisterTask (COM) het logontype ServiceAccount mee. Gemeten op de runner: (9,35):LogonType:ServiceAccount.
    if ($LogonType -eq 'ServiceAccount') { $lines = @($lines | Where-Object { $_ -notlike '*<LogonType>*' }) }
    return , $lines
}

# Wat er van de start te zien is: de staat en het resultaat van de taak, of (strategieen StartProcess en StartProcessBuiltinAdmin) van het gestarte proces
# (Running of Exited met de afsluitcode als niet-negatief getal). State is weg of geen als er niets is. Het resultaat is $null als het niet te lezen is.
function Get-LaunchInfo {
    param([hashtable] $P)
    $info = [pscustomobject]@{ State = 'weg'; Result = $null }
    if ($script:LaunchKind -eq 'process') {
        $info.State = 'geen'
        $started = & $P['GetStartedProcess']
        if ($null -eq $started) { return $info }
        if ([bool] $started.HasExited) {
            $info.State = 'Exited'
            if ($null -ne $started.ExitCode) { $info.Result = [int64] $started.ExitCode }
        }
        else {
            $info.State = 'Running'
        }
        return $info
    }
    $task = & $P['GetTask'] $TaskName
    if ($null -ne $task) {
        $info.State = [string] $task.State
        $info.Result = $task.LastTaskResult
    }
    return $info
}

# Actief is wat draait: de taak (of het gestarte proces) staat op Running, of er draait een sysprep-proces. Queued telt NIET: de Taakplanner heeft de taak dan
# in de wachtrij gezet en er is niets gestart (control-run op een kale VM: de taak bleef de hele tijd Queued).
function Test-SysprepActive {
    param([hashtable] $P, $Launch)
    if ($null -eq $Launch) { $Launch = Get-LaunchInfo -P $P }
    if ([string] $Launch.State -eq 'Running') { return $true }
    return [bool] (& $P['ProcessRunning'] 'sysprep')
}

function Get-TaskResultText {
    param($Result)
    if ($null -eq $Result) { return 'onleesbaar' }
    return ('0x' + ([int64] $Result).ToString('x'))
}

# --- Waarneming tijdens het wachten (statusregels) en na een mislukking (diagnose) ---

# De naam van een uitzondering voor de uitvoer: het type en, bij een IOException, de HResult (0x80070020 is een sharing violation).
function Get-ExceptionText {
    param($ErrorRecord)
    $exception = $ErrorRecord.Exception
    # PowerShell verpakt een fout van een .NET-methode of -constructor in een MethodInvocationException: de echte fout zit erin.
    while ($null -ne $exception.InnerException -and $exception.GetType().FullName -like 'System.Management.Automation.*') { $exception = $exception.InnerException }
    $text = $exception.GetType().Name
    if ($exception -is [System.IO.IOException]) {
        $code = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int] $exception.HResult), 0)
        $text += ' 0x' + $code.ToString('x8')
    }
    return $text
}

# De reden van een fout bij de aanmelding en de logboeken in de uitvoer: het type en de melding (ASCII, hoogstens 80 tekens), zodat er bijvoorbeeld staat dat
# secedit /export mislukte en met welke afsluitcode, en niet alleen RuntimeException.
function Get-ReasonText {
    param($ErrorRecord)
    $type = Get-ExceptionText $ErrorRecord
    $message = ConvertTo-DiagText -Text ([string] $ErrorRecord.Exception.Message) -MaxLength 80 -Collapse
    if ($message -eq '') { return $type }
    return ($type + ': ' + $message)
}

# De volledige tekst van een fout voor de uitvoer: van elke uitzondering in de keten (hoogstens vier) het type en de melding, en bij een Win32Exception de
# NativeErrorCode (740 is een elevatiefout). Dit is voor de fout van LogonUser of CreateProcessAsUser in de strategieen StartProcess en StartProcessBuiltinAdmin.
function Get-FullExceptionText {
    param($ErrorRecord)
    $parts = New-Object System.Collections.Generic.List[string]
    $exception = $ErrorRecord.Exception
    for ($depth = 0; $null -ne $exception -and $depth -lt 4; $depth++) {
        $text = $exception.GetType().Name + ': ' + [string] $exception.Message
        if ($exception -is [System.ComponentModel.Win32Exception]) { $text += ' (NativeErrorCode ' + [string] $exception.NativeErrorCode + ')' }
        [void] $parts.Add($text)
        $exception = $exception.InnerException
    }
    return ($parts -join ' | ')
}

# Een lange tekst over meer regels met een voorvoegsel (elke regel hoogstens $Width tekens van de tekst, hoogstens $MaxLines regels). Wat in
# $script:Secrets staat, wordt vooraf uit de hele tekst gehaald: een geheim dat over twee regels valt, zou Add-Line niet meer vinden.
function Add-LongText {
    param([string] $Prefix, [string] $Text, [int] $Width = 150, [int] $MaxLines = 8)
    $clean = $Text
    foreach ($secret in $script:Secrets) {
        if ($secret) { $clean = $clean.Replace($secret, '***') }
    }
    $clean = ConvertTo-AsciiText -Text $clean -MaxLength 4000
    $count = 0
    for ($offset = 0; $offset -lt $clean.Length -and $count -lt $MaxLines; $offset += $Width) {
        Add-Line ($Prefix + $clean.Substring($offset, [Math]::Min($Width, $clean.Length - $offset)))
        $count++
    }
}

function Get-StatusPath { return (Join-Path (Join-Path $WindowsDirectory 'Temp') $script:StatusLeaf) }
function Get-LabLogPath { return (Join-Path (Join-Path $WindowsDirectory 'Temp') $script:LabLogLeaf) }
function Get-LabScriptPath { return (Join-Path (Join-Path $WindowsDirectory 'Temp') $script:LabScriptLeaf) }
function Get-SetupLogPath {
    param([string] $Leaf)
    return (Join-Path (Join-Path $WindowsDirectory 'System32\Sysprep\Panther') $Leaf)
}

# Een tijdstip als hh:mm:ss (lokale tijd van de VM), of - als er geen is.
function Format-Clock {
    param($Time)
    if ($null -eq $Time) { return '-' }
    if ($Time -is [DateTimeOffset]) { $Time = $Time.DateTime }
    return ([DateTime] $Time).ToString('HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
}

# Wat er van een bestand te zien is, zonder het te lezen: bestaat het, hoe groot, hoe lang geleden geschreven, en of het te openen is
# (gedeeld lezen, zoals Get-LogText). Error is de naam van de uitzondering als het bestand ontbreekt of niet te openen is: zo is te zien WAAROM
# een logboek in de uitvoer ontbreekt (ontbreekt het, is de map er niet, weigert Windows de toegang of houdt sysprep het vast). Gooit nooit.
function Get-LogInfo {
    param([string] $Path, $Now)
    $info = [pscustomobject]@{ Exists = $false; Bytes = [int64] -1; AgeSeconds = -1; LastWrite = $null; Error = '' }
    try {
        $item = New-Object System.IO.FileInfo($Path)
        if ($item.Exists) {
            $info.Exists = $true
            $info.Bytes = [int64] $item.Length
            $info.LastWrite = $item.LastWriteTime
            $nowUtc = ([DateTimeOffset] $Now).UtcDateTime
            $info.AgeSeconds = [int] [Math]::Max(0, ($nowUtc - $item.LastWriteTimeUtc).TotalSeconds)
        }
    }
    catch { $info.Error = Get-ExceptionText $_ }
    if ($info.Error -eq '') {
        try {
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            $stream.Dispose()
        }
        catch { $info.Error = Get-ExceptionText $_ }
    }
    return $info
}

function Get-LogInfoText {
    param($Info)
    if ($Info.Exists) {
        $text = 'bestaat, ' + [string] $Info.Bytes + ' bytes, laatst geschreven ' + (Format-Clock $Info.LastWrite) + ' (' + [string] $Info.AgeSeconds + ' s geleden)'
        if ($Info.Error -ne '') { $text += ', niet te lezen (' + $Info.Error + ')' }
        return $text
    }
    $why = 'onbekend'
    if ($Info.Error -ne '') { $why = $Info.Error }
    return ('ontbreekt (' + $why + ')')
}

# Is er bewijs dat sysprep is gestart (of, bij AccountXaml, het meetscript): er draait een sysprep-proces, of er is een logboek van sysprep (setupact.log of
# setuperr.log; het script wist die map vooraf) of van het meetscript. Geeft de naam van het bewijs of een lege tekst. Elke bron apart: wat niet te lezen is,
# telt niet mee en geeft nooit een fout.
function Get-StartEvidence {
    param([hashtable] $P)
    try { if ([bool] (& $P['ProcessRunning'] 'sysprep')) { return 'sysprep-proces' } } catch { $null = $_ }
    $now = & $P['Now']
    foreach ($leaf in 'setupact.log', 'setuperr.log') {
        try { if ((Get-LogInfo -Path (Get-SetupLogPath $leaf) -Now $now).Exists) { return $leaf } } catch { $null = $_ }
    }
    if ($Lab -and $Strategy -eq 'AccountXaml') {
        try { if ((Get-LogInfo -Path (Get-LabLogPath) -Now $now).Exists) { return 'meetscript' } } catch { $null = $_ }
    }
    return ''
}

# De kindprocessen (en hun kinderen) van de opgegeven processen, uit de lijst van GetProcesses.
function Get-DescendantProcess {
    param($All, [int[]] $RootIds)
    $result = New-Object System.Collections.Generic.List[object]
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    $queue = New-Object 'System.Collections.Generic.Queue[int]'
    foreach ($id in $RootIds) { [void] $seen.Add($id); $queue.Enqueue($id) }
    while ($queue.Count -gt 0) {
        $parent = $queue.Dequeue()
        foreach ($process in $All) {
            $id = [int] $process.ProcessId
            if ([int] $process.ParentProcessId -eq $parent -and $seen.Add($id)) {
                [void] $result.Add($process)
                $queue.Enqueue($id)
            }
        }
    }
    return , $result.ToArray()
}

# Wat van sysprep.exe te zien is: het aantal processen, hun CPU-tijd en threads samen, de vroegste starttijd en de namen van de kinderen.
function Get-SysprepProcessSummary {
    param([hashtable] $P)
    $all = ConvertTo-List (& $P['GetProcesses'])
    $roots = @($all | Where-Object { ([string] $_.Name) -ieq 'sysprep' })
    $summary = [pscustomobject]@{ Count = $roots.Count; Cpu = [double] 0; Threads = 0; Start = $null; Children = @() }
    if ($roots.Count -eq 0) { return $summary }
    foreach ($process in $roots) {
        $summary.Cpu += [double] $process.CpuSeconds
        $summary.Threads += [int] $process.ThreadCount
        if ($null -ne $process.StartTime -and ($null -eq $summary.Start -or [DateTime] $process.StartTime -lt $summary.Start)) { $summary.Start = [DateTime] $process.StartTime }
    }
    $descendants = Get-DescendantProcess -All $all -RootIds @($roots | ForEach-Object { [int] $_.ProcessId })
    $summary.Children = @($descendants | ForEach-Object { [string] $_.Name } | Sort-Object -Unique)
    return $summary
}

# De grootte en de leeftijd van een logboek van sysprep voor de statusregel (bytes/seconden), of - als het er niet is.
function Get-LogStatusText {
    param([hashtable] $P, [string] $Leaf)
    $info = Get-LogInfo -Path (Get-SetupLogPath $Leaf) -Now (& $P['Now'])
    if (-not $info.Exists) { return '-' }
    return ([string] $info.Bytes + '/' + [string] $info.AgeSeconds)
}

# De statusregel van het wachten. Elke bron wordt apart gelezen en een bron die niet te lezen is, geeft onleesbaar in plaats van een fout:
# de wachtlus mag er nooit door stoppen.
#   WACHT: <s> s, ImageState <x>, taak <staat>/<resultaat hex of ->, sysprep-proces <aantal> (CPU <s> s, threads <n>, start <hh:mm:ss>),
#   kinderen <namen>, setupact <bytes>/<leeftijd s> of -, setuperr <bytes>/<leeftijd s> of -
function Get-SysprepStatusText {
    param([hashtable] $P, [double] $Elapsed)
    $state = ''
    try { $state = [string] (& $P['GetImageState']) } catch { $state = '' }
    if ($state -eq '') { $state = '-' }
    $taskText = 'weg/-'
    try {
        $launch = Get-LaunchInfo -P $P
        $resultText = '-'
        if ($null -ne $launch.Result) { $resultText = '0x' + ([int64] $launch.Result).ToString('x') }
        $taskText = [string] $launch.State + '/' + $resultText
    }
    catch { $taskText = 'onleesbaar/-' }
    $processText = 'onleesbaar'
    $childText = '-'
    try {
        $summary = Get-SysprepProcessSummary -P $P
        if ($summary.Count -eq 0) {
            $processText = '0'
        }
        else {
            $cpu = ([Math]::Round([double] $summary.Cpu, 1)).ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
            $processText = [string] $summary.Count + ' (CPU ' + $cpu + ' s, threads ' + [string] $summary.Threads + ', start ' + (Format-Clock $summary.Start) + ')'
        }
        if ($summary.Children.Count -gt 0) {
            $childText = (@($summary.Children | Select-Object -First 6) -join ',')
            if ($summary.Children.Count -gt 6) { $childText += ',+' + ($summary.Children.Count - 6) }
        }
    }
    catch { $processText = 'onleesbaar' }
    $actText = '-'
    $errText = '-'
    try {
        $actText = Get-LogStatusText -P $P -Leaf 'setupact.log'
        $errText = Get-LogStatusText -P $P -Leaf 'setuperr.log'
    }
    catch { $null = $_ }
    return ('WACHT: ' + [string] [int] $Elapsed + ' s, ImageState ' + $state + ', taak ' + $taskText + ', sysprep-proces ' + $processText + ', kinderen ' + $childText + ', setupact ' + $actText + ', setuperr ' + $errText)
}

# Een statusregel naar de uitvoer en naar het statusbestand (Windows\Temp\rise-capture-status.log, alleen SYSTEM en Administrators). Het
# bestand blijft staan bij een mislukking en gaat weg bij een geslaagde capture. Een bestand dat niet te schrijven is, is een waarschuwing
# (een keer), nooit een fout.
function Write-SysprepStatus {
    param([hashtable] $P, [double] $Elapsed)
    $text = ''
    try { $text = Get-SysprepStatusText -P $P -Elapsed $Elapsed }
    catch { $text = 'WACHT: ' + [string] [int] $Elapsed + ' s, status niet te lezen (' + (Get-ExceptionText $_) + ')' }
    $line = ConvertTo-AsciiText -Text $text -MaxLength $script:StatusLineChars
    Add-Line $line -MaxLength $script:StatusLineChars
    try { [void] (& $P['AppendStatusLine'] (Get-StatusPath) $line) }
    catch {
        if (-not $script:StatusWarned) {
            $script:StatusWarned = $true
            Add-Line ('WAARSCHUWING: het statusbestand schrijven mislukte (' + (Get-ExceptionText $_) + '): ' + (Get-StatusPath))
        }
    }
}

# De regel voor een proces in de diagnose: naam#id, ouder, sessie, eigenaar (CIM GetOwner), CPU in seconden, threads, starttijd, werkset in MB.
function Get-ProcessDiagText {
    param([hashtable] $P, $Process, [switch] $SkipOwner)
    $owner = '?'
    if (-not $SkipOwner) {
        try {
            $answer = [string] (& $P['GetProcessOwner'] ([int] $Process.ProcessId))
            if ($answer -ne '') { $owner = $answer }
        }
        catch { $owner = '?' }
    }
    $cpu = ([Math]::Round([double] $Process.CpuSeconds, 1)).ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
    $text = 'PROC ' + [string] $Process.Name + '#' + [string] $Process.ProcessId + ' p' + [string] $Process.ParentProcessId + ' s' + [string] $Process.SessionId + ' ' + $owner + ' cpu' + $cpu + ' t' + [string] $Process.ThreadCount + ' ' + (Format-Clock $Process.StartTime) + ' ' + [string] $Process.WorkingSetMB + 'M'
    return (ConvertTo-DiagText -Text $text -MaxLength 120)
}

# De gezochte processen ($script:DiagProcessNames), sysprep eerst en dan op CPU-tijd, als regels PROC van samen hoogstens $Budget tekens.
function Get-ProcessDiagLine {
    param([hashtable] $P, $All, [int] $Budget)
    $lines = New-Object System.Collections.Generic.List[string]
    $selected = New-Object System.Collections.Generic.List[object]
    foreach ($process in $All) {
        foreach ($pattern in $script:DiagProcessNames) {
            if (([string] $process.Name) -like $pattern) { [void] $selected.Add($process); break }
        }
    }
    $ordered = @($selected | Sort-Object -Property @{ Expression = { if (([string] $_.Name) -like 'sysprep*') { 0 } else { 1 } } }, @{ Expression = { [double] $_.CpuSeconds }; Descending = $true }, @{ Expression = { [int] $_.ProcessId } })
    if ($ordered.Count -eq 0) {
        [void] $lines.Add('PROC: geen van de gezochte processen draait')
        return , $lines.ToArray()
    }
    $used = 0
    $shown = 0
    # CIM GetOwner kan op een drukke machine een halve seconde of meer duren per proces: na $script:OwnerSeconds seconden vragen we de eigenaar niet meer.
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    foreach ($process in $ordered) {
        $text = Get-ProcessDiagText -P $P -Process $process -SkipOwner:($watch.Elapsed.TotalSeconds -gt $script:OwnerSeconds)
        if ($used + $text.Length + 2 -gt $Budget - 32) { break }
        $used += $text.Length + 2
        [void] $lines.Add($text)
        $shown++
    }
    if ($shown -lt $ordered.Count) { [void] $lines.Add('PROC: ... en ' + [string] ($ordered.Count - $shown) + ' meer') }
    return , $lines.ToArray()
}

# De thread-staten van sysprep.exe (hoogstens twee processen): het aantal threads en per staat of WaitReason hoeveel.
function Get-ThreadDiagLine {
    param([hashtable] $P, $All)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($process in @($All | Where-Object { ([string] $_.Name) -ieq 'sysprep' } | Select-Object -First 2)) {
        try {
            $states = ConvertTo-List (& $P['GetThreadStates'] ([int] $process.ProcessId))
            $counts = @{}
            foreach ($state in $states) {
                $key = [string] $state
                if ($counts.ContainsKey($key)) { $counts[$key] = $counts[$key] + 1 } else { $counts[$key] = 1 }
            }
            $parts = @($counts.Keys | Sort-Object -Property @{ Expression = { [int] $counts[$_] }; Descending = $true }, @{ Expression = { [string] $_ } } | ForEach-Object { [string] $_ + '=' + [string] $counts[$_] })
            [void] $lines.Add('THREADS sysprep#' + [string] $process.ProcessId + ': ' + [string] $states.Count + ' (' + ($parts -join ', ') + ')')
        }
        catch { [void] $lines.Add('THREADS sysprep#' + [string] $process.ProcessId + ': niet te lezen (' + (Get-ExceptionText $_) + ')') }
    }
    return , $lines.ToArray()
}

# De naam van het account waarvan het profiel en de sessies in de diagnose staan: dat van de strategie (het tijdelijke account of het ingebouwde
# beheerdersaccount), anders het tijdelijke account.
function Get-ProfileAccountName {
    if ($null -ne $script:LogonUsers -and @($script:LogonUsers).Count -gt 0) { return [string] @($script:LogonUsers)[0] }
    return $AccountName
}

# Het aantal aanmeldsessies (Win32_LogonSession, waarvan batch en die van het account van de strategie) en het profiel van dat account (Win32_UserProfile:
# geladen en pad).
function Get-SessionDiagLine {
    param([hashtable] $P)
    $lines = New-Object System.Collections.Generic.List[string]
    $name = Get-ProfileAccountName
    try {
        $sessions = ConvertTo-List (& $P['GetLogonSessions'])
        $batch = @($sessions | Where-Object { [int] $_.LogonType -eq 4 }).Count
        $mine = @($sessions | Where-Object { ([string] $_.Account) -like ('*\' + $name) }).Count
        [void] $lines.Add('SESSIES: ' + [string] $sessions.Count + ' logonsessie(s), batch ' + [string] $batch + ', van ' + $name + ' ' + [string] $mine)
    }
    catch { [void] $lines.Add('SESSIES: niet te lezen (' + (Get-ExceptionText $_) + ')') }
    try {
        $account = & $P['GetAccount'] $name
        if ($null -eq $account) {
            [void] $lines.Add('PROFIEL ' + $name + ': het account bestaat niet')
        }
        else {
            $found = & $P['GetProfile'] ([string] $account.Sid)
            if ($null -eq $found) { [void] $lines.Add('PROFIEL ' + $name + ': geen profiel (Win32_UserProfile)') }
            else { [void] $lines.Add('PROFIEL ' + $name + ': geladen ' + (Get-YesNo ([bool] $found.Loaded)) + ', pad ' + [string] $found.LocalPath) }
        }
    }
    catch { [void] $lines.Add('PROFIEL ' + $name + ': niet te lezen (' + (Get-ExceptionText $_) + ')') }
    return , $lines.ToArray()
}

# Waarom de logboeken van sysprep ontbreken of leeg zijn: per bestand of het bestaat, hoe groot, hoe oud en, zo niet, de naam van de uitzondering.
function Get-LogDiagLine {
    param([hashtable] $P)
    $now = & $P['Now']
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($leaf in 'setupact.log', 'setuperr.log') {
        $info = Get-LogInfo -Path (Get-SetupLogPath $leaf) -Now $now
        [void] $lines.Add('LOG ' + $leaf + ': ' + (Get-LogInfoText $info))
    }
    return , $lines.ToArray()
}

# De diagnose bij een wachttijd die mislukt (sysprep-timeout, sysprep-failed, ...), VOOR de opruiming: daarna zijn het proces, de sessies en
# het profiel van het tijdelijke account weg. Hoogstens $script:SysprepDiagBudget tekens, in de volgorde processen (de gezochte namen, met
# eigenaar), thread-staten van sysprep, sessies en profiel, en de logboeken. Wat niet past, zijn de laatste processen.
function Get-SysprepDiag {
    param([hashtable] $P, [int] $Budget = 0)
    if ($Budget -le 0) { $Budget = $script:SysprepDiagBudget }
    $legend = 'DIAG: PROC naam#id pOuder sSessie eigenaar cpu(s) tThreads start werkset'
    $all = @()
    $processProblem = ''
    try { $all = ConvertTo-List (& $P['GetProcesses']) } catch { $processProblem = 'DIAG: processen niet te lezen (' + (Get-ExceptionText $_) + ')' }
    $tail = New-Object System.Collections.Generic.List[string]
    foreach ($section in @((Get-ThreadDiagLine -P $P -All $all), (Get-SessionDiagLine -P $P), (Get-LogDiagLine -P $P))) {
        foreach ($line in $section) { [void] $tail.Add((ConvertTo-DiagText -Text $line -MaxLength 190)) }
    }
    $reserved = $legend.Length + 2
    foreach ($line in $tail) { $reserved += $line.Length + 2 }
    $result = New-Object System.Collections.Generic.List[string]
    if ($processProblem -ne '') {
        [void] $result.Add($processProblem)
    }
    else {
        [void] $result.Add($legend)
        $procBudget = [Math]::Max(200, $Budget - $reserved)
        foreach ($line in (Get-ProcessDiagLine -P $P -All $all -Budget $procBudget)) { [void] $result.Add($line) }
    }
    foreach ($line in $tail) { [void] $result.Add($line) }
    return , $result.ToArray()
}

# Dezelfde diagnose, maar nooit een fout: de wachtlus en de opruiming gaan er niet door verloren.
function Get-SysprepDiagSafe {
    param([hashtable] $P)
    try {
        $lines = Get-SysprepDiag -P $P
        return , $lines
    }
    catch {
        return , @('DIAG: de diagnose mislukte (' + (Get-ExceptionText $_) + ')')
    }
}

# De diagnose (zie Get-SysprepDiag) naar de uitvoer.
function Write-SysprepDiag {
    param([string[]] $Lines)
    foreach ($line in $Lines) { Add-Line $line }
}

# --- De aanmelding: waarom een taak (of een proces) als een ander account niet start ---

# De gebruikers waar de aanmelding om gaat: in een run van Capture of het laboratorium die van de strategie (het tijdelijke account, het ingebouwde
# beheerdersaccount of niemand bij System); in de fase Diagnose het tijdelijke account en het ingebouwde beheerdersaccount (op de SID gevonden).
function Get-LogonUser {
    param([hashtable] $P)
    $names = New-Object System.Collections.Generic.List[string]
    if ($null -ne $script:LogonUsers) {
        foreach ($name in @($script:LogonUsers)) { [void] $names.Add([string] $name) }
        return , $names.ToArray()
    }
    [void] $names.Add($AccountName)
    try {
        $builtin = & $P['GetBuiltinAdmin']
        if ($null -ne $builtin -and -not ($names -contains [string] $builtin.Name)) { [void] $names.Add([string] $builtin.Name) }
    }
    catch { $null = $_ }
    return , $names.ToArray()
}

# Een datum en tijd (lokale tijd van de VM) voor een vlag van een account, of nooit als er geen is.
function Format-DiagDate {
    param($Value)
    if ($null -eq $Value) { return 'nooit' }
    return ([DateTime] $Value).ToString('yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
}

# Een vaste regel (nooit ingekort door Resize-DiagItem) van hoogstens $MaxLength tekens, ASCII, zonder ID's.
function New-FixedItem {
    param([string] $Text, [int] $MaxLength = 230)
    return (New-DiagItem (ConvertTo-DiagText -Text $Text -MaxLength $MaxLength) $true)
}

# De velden van schtasks /query /v /fo list die ertoe doen, in twee regels. De labels zijn Engels: bij een andere taal staat er dat er geen velden zijn.
function Get-SchtasksItem {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        $found = @{}
        foreach ($line in (ConvertTo-List (& $P['GetSchtasksLines'] $TaskName))) {
            $match = [regex]::Match([string] $line, '^\s*([A-Za-z ]+?)\s*:\s*(.*?)\s*$')
            if (-not $match.Success) { continue }
            $label = $match.Groups[1].Value
            if (($script:SchtasksFields -contains $label) -and -not $found.ContainsKey($label)) { $found[$label] = ConvertTo-DiagText -Text $match.Groups[2].Value -MaxLength 40 }
        }
        if ($found.Count -eq 0) {
            [void] $items.Add((New-FixedItem 'SCHTASKS: geen herkenbare velden (de uitvoer van schtasks is per taal anders)'))
            return , $items.ToArray()
        }
        foreach ($row in @(@('Status', 'Last Run Time', 'Last Result', 'Scheduled Task State'), @('Logon Mode', 'Run As User', 'Schedule Type'))) {
            $parts = New-Object System.Collections.Generic.List[string]
            foreach ($label in $row) {
                $value = '-'
                if ($found.ContainsKey($label)) { $value = [string] $found[$label] }
                [void] $parts.Add($label + '=' + $value)
            }
            [void] $items.Add((New-FixedItem ('SCHTASKS ' + ($parts -join '; '))))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('SCHTASKS: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De taak volgens de Taakplanner (logontype, uitvoeringsniveau, account, instellingen voor stilstand, prioriteit, wat er bij een tweede start gebeurt) en
# volgens schtasks. De taak is na de opruiming weg: daarom staat dit ook in de uitvoer van de run zelf, voor de opruiming.
function Get-TaskDetailItem {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        $detail = & $P['GetTaskDetail'] $TaskName
        if ($null -eq $detail) {
            [void] $items.Add((New-FixedItem ('TAAKINFO: de taak ' + $TaskName + ' bestaat niet (meer)')))
        }
        else {
            $text = 'TAAKINFO ' + $TaskName + ': LogonType=' + [string] $detail.LogonType + ' RunLevel=' + [string] $detail.RunLevel + ' UserId=' + [string] $detail.UserId + ' Priority=' + [string] $detail.Priority + ' MultipleInstances=' + [string] $detail.MultipleInstances + ' IdleSettings=' + [string] $detail.IdleSettings
            [void] $items.Add((New-FixedItem $text))
            foreach ($item in (Get-SchtasksItem -P $P)) { [void] $items.Add($item) }
        }
    }
    catch { [void] $items.Add((New-FixedItem ('TAAKINFO: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De vlaggen van de accounts waar het om gaat (Get-LocalUser): Enabled, PasswordExpires, PasswordRequired, UserMayChangePassword, AccountExpires en
# PasswordLastSet. Een account dat er niet is, krijgt een regel met dat feit.
function Get-AccountFlagItem {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($name in (Get-LogonUser -P $P)) {
            $flags = & $P['GetAccountFlags'] $name
            if ($null -eq $flags) {
                [void] $items.Add((New-FixedItem ('ACCOUNT ' + $name + ': bestaat niet')))
                continue
            }
            $text = 'ACCOUNT ' + $name + ': Enabled ' + (Get-YesNo $flags.Enabled) + ', PasswordExpires ' + (Format-DiagDate $flags.PasswordExpires) + ', PasswordRequired ' + (Get-YesNo $flags.PasswordRequired) + ', UserMayChangePassword ' + (Get-YesNo $flags.UserMayChangePassword) + ', AccountExpires ' + (Format-DiagDate $flags.AccountExpires) + ', PasswordLastSet ' + (Format-DiagDate $flags.PasswordLastSet)
            [void] $items.Add((New-FixedItem $text))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('ACCOUNT: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De beveiligingsinstellingen die een taak met een opgeslagen wachtwoord kunnen blokkeren (Network access: Do not allow storage of passwords and credentials
# for network authentication, Credential Guard, LSA-bescherming): de waarden onder Control\Lsa en Control\DeviceGuard (en Scenarios\CredentialGuard) en
# Win32_DeviceGuard. Elke waarde als naam=waarde of naam=afwezig.
function Get-SecuritySettingItem {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    $read = {
        param([string] $Key, [string] $Name)
        try {
            $value = & $P['GetRegistryValue'] $Key $Name
            if ($null -eq $value) { return ($Name + '=afwezig') }
            return ($Name + '=' + (@($value) -join ','))
        }
        catch { return ($Name + '=onleesbaar') }
    }
    $lsa = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:LsaValues) { [void] $lsa.Add((& $read $script:LsaKey $name)) }
    [void] $items.Add((New-FixedItem ('LSA: ' + ($lsa -join ' '))))
    $guard = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:DeviceGuardValues) { [void] $guard.Add((& $read $script:DeviceGuardKey $name)) }
    [void] $guard.Add('CredentialGuard.' + (& $read $script:CredentialGuardKey 'Enabled'))
    [void] $items.Add((New-FixedItem ('DEVICEGUARD: ' + ($guard -join ' '))))
    try {
        $cim = & $P['GetDeviceGuard']
        if ($null -eq $cim) {
            [void] $items.Add((New-FixedItem 'Win32_DeviceGuard: afwezig'))
        }
        else {
            $configured = 'leeg'
            if (@($cim.Configured).Count -gt 0) { $configured = (@($cim.Configured) -join ',') }
            $running = 'leeg'
            if (@($cim.Running).Count -gt 0) { $running = (@($cim.Running) -join ',') }
            [void] $items.Add((New-FixedItem ('Win32_DeviceGuard: SecurityServicesConfigured=' + $configured + ' SecurityServicesRunning=' + $running + ' VirtualizationBasedSecurityStatus=' + [string] $cim.Status)))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('Win32_DeviceGuard: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De aanmeldrechten waar een taak of proces als een ander account van afhangt (secedit /export) met de SID's omgezet naar namen (BUILTIN\ en NT AUTHORITY\ vallen weg): per
# recht van $script:LogonRights het Label (Batch, DenyBatch, Interactive, DenyInteractive, Network, DenyNetwork) en de Names. Een fout van de provider gaat naar de aanroeper.
function Get-RightEntry {
    param([hashtable] $P)
    $entries = New-Object System.Collections.Generic.List[object]
    $rights = & $P['GetUserRights']
    foreach ($right in $script:LogonRights) {
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($entry in (Get-RightPrincipal -Rights $rights -Name $right)) {
            $text = ([string] $entry).TrimStart('*')
            if ($text -cmatch '^S-1-[0-9-]+$') {
                $resolved = $null
                try { $resolved = & $P['ConvertSidToName'] $text } catch { $resolved = $null }
                if ($null -ne $resolved -and [string] $resolved -ne '') { $text = [string] $resolved }
            }
            [void] $names.Add(([regex]::Replace($text, '^(BUILTIN|NT AUTHORITY)\\', '')))
        }
        $label = ([regex]::Replace($right, '^Se', '')) -replace 'LogonRight$', ''
        [void] $entries.Add([pscustomobject]@{ Label = $label; Names = $names.ToArray() })
    }
    return , $entries.ToArray()
}

# De aanmeldrechten (zie Get-RightEntry) en de leden van Administrators (net localgroup), als regels van deel 6.
function Get-RightItem {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($entry in (ConvertTo-List (Get-RightEntry -P $P))) {
            $list = '-'
            if (@($entry.Names).Count -gt 0) { $list = @($entry.Names) -join ', ' }
            [void] $items.Add((New-FixedItem ('RECHT ' + [string] $entry.Label + ': ' + $list)))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('RECHTEN: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    try {
        $members = ConvertTo-List (& $P['GetGroupMembers'] 'S-1-5-32-544')
        $list = '-'
        if ($members.Count -gt 0) { $list = (@($members | ForEach-Object { [string] $_ }) -join ', ') }
        [void] $items.Add((New-FixedItem ('ADMINS: ' + $list)))
    }
    catch { [void] $items.Add((New-FixedItem ('ADMINS: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De rechten bij de LOGONPROBE, in twee regels: Batch en Interactive, dan de weigerrechten (DenyBatch, DenyInteractive, DenyNetwork) en of het account lid is van Administrators.
# De rest van de rechten staat in deel 6. Een lijst met namen is geen bewijs dat het account het recht heeft (nesting en de groepen van het token tellen niet mee).
function Get-RightSummaryLine {
    param([hashtable] $P, [string] $Account)
    $lines = New-Object System.Collections.Generic.List[string]
    $known = @{}
    try {
        foreach ($entry in (ConvertTo-List (Get-RightEntry -P $P))) { $known[[string] $entry.Label] = @($entry.Names) }
    }
    catch { return , @('LOGONPROBE rechten: niet te lezen (' + (Get-ReasonText $_) + ')') }
    $show = {
        param([string] $Label)
        $list = '-'
        if ($known.ContainsKey($Label) -and @($known[$Label]).Count -gt 0) { $list = @($known[$Label]) -join ',' }
        return ($Label + '=' + $list)
    }
    [void] $lines.Add('LOGONPROBE rechten (secedit): ' + (& $show 'Batch') + '; ' + (& $show 'Interactive'))
    $member = 'onbekend'
    try {
        $member = 'nee'
        foreach ($name in (ConvertTo-List (& $P['GetGroupMembers'] 'S-1-5-32-544'))) {
            $text = [string] $name
            if ($text -ieq $Account -or $text.EndsWith('\' + $Account, [StringComparison]::OrdinalIgnoreCase)) { $member = 'ja' }
        }
    }
    catch { $member = 'onbekend' }
    [void] $lines.Add('LOGONPROBE rechten (secedit): ' + (& $show 'DenyBatch') + '; ' + (& $show 'DenyInteractive') + '; ' + (& $show 'DenyNetwork') + '; ' + $Account + ' lid van Administrators: ' + $member)
    return , $lines.ToArray()
}

# De proef met LogonUser voor het account van de run (BATCH, INTERACTIVE en NETWORK) en de rechten, als regels voor de uitvoer. Het scheidt 'Windows weigert de aanmelding'
# van 'de Taakplanner start niets': is LogonUser gelukt (of faalt het met een foutcode), dan ligt het niet aan de Taakplanner. Per type: gelukt ja of nee, de Win32-foutcode
# (decimaal en hex) en de duur in ms; het token gaat meteen dicht. Het wachtwoord staat nergens in de regels. Gooit nooit: een fout (Add-Type geblokkeerd) is een regel.
function Get-LogonProbeLine {
    param([hashtable] $P, [string] $Account, [string] $Secret)
    $lines = New-Object System.Collections.Generic.List[string]
    $short = $Account
    if ($short.Contains('\')) { $short = $short.Substring($short.LastIndexOf('\') + 1) }
    try {
        $results = ConvertTo-List (& $P['LogonProbe'] $Account $Secret)
        if ($results.Count -eq 0) {
            [void] $lines.Add('LOGONPROBE ' + $short + ': geen resultaat')
        }
        else {
            $parts = New-Object System.Collections.Generic.List[string]
            foreach ($result in $results) {
                $yes = 'nee'
                if ([bool] $result.Ok) { $yes = 'ja' }
                [void] $parts.Add([string] $result.Type + ' ' + $yes + ' ' + [string] [int] $result.Error + '/0x' + ([int] $result.Error).ToString('x') + ' ' + [string] [int64] $result.Ms + ' ms')
            }
            [void] $lines.Add('LOGONPROBE ' + $short + ': ' + ($parts -join ', '))
            foreach ($result in $results) {
                if (-not [bool] $result.Ok) { [void] $lines.Add('LOGONPROBE ' + [string] $result.Type + ' ' + [string] [int] $result.Error + ': ' + (ConvertTo-AsciiText -Text ([string] $result.Text) -MaxLength 110)) }
            }
        }
    }
    catch { [void] $lines.Add('LOGONPROBE ' + $short + ': niet uitgevoerd (' + (Get-ReasonText $_) + ')') }
    foreach ($line in (Get-RightSummaryLine -P $P -Account $short)) { [void] $lines.Add($line) }
    return , $lines.ToArray()
}

# De aantekeningen van het starten van een proces als een ander account (welk logontype LogonUser gaf, het token, het profiel, poging 1 en 2), ook na een mislukking.
function Write-StartNote {
    param([hashtable] $P)
    try {
        foreach ($note in (ConvertTo-List (& $P['GetStartNotes']))) { Add-Line ('STARTPROC: ' + [string] $note) -MaxLength 230 }
    }
    catch { Add-Line ('STARTPROC: de aantekeningen zijn niet te lezen (' + (Get-ReasonText $_) + ')') }
}

# Sluit het gestarte proces met alles wat eraan hangt (handvatten, het geladen profiel, ACE's, token) voor het account wordt opgeruimd: een geladen profiel is anders niet te
# verwijderen. Een fout is een waarschuwing.
function Close-StartedProcess {
    param([hashtable] $P)
    try {
        foreach ($note in (ConvertTo-List (& $P['CloseStartedProcess']))) { Add-Line ('STARTPROC: ' + [string] $note) -MaxLength 230 }
    }
    catch { Add-Line ('WAARSCHUWING: het gestarte proces sluiten mislukte: ' + (Get-ReasonText $_)) }
}

# Haalt de regels vanaf een plek uit de uitvoer (alleen die met het voorvoegsel als dat is gegeven) en geeft ze terug (ze zijn al gemaskeerd). Voor regels die bij de resultaatregel
# moeten staan: de uitvoer wordt bij de grens van Run Command vooraan ingekort en wat het eerst gebeurde, valt dan weg.
function Remove-LinesFrom {
    param([int] $From, [string] $Prefix = '')
    $moved = New-Object System.Collections.Generic.List[string]
    $kept = New-Object System.Collections.Generic.List[string]
    for ($i = $From; $i -lt $script:Lines.Count; $i++) {
        $line = [string] $script:Lines[$i]
        if ($Prefix -eq '' -or $line.StartsWith($Prefix)) { [void] $moved.Add($line) } else { [void] $kept.Add($line) }
    }
    if ($script:Lines.Count -gt $From) { $script:Lines.RemoveRange($From, $script:Lines.Count - $From) }
    foreach ($line in $kept) { [void] $script:Lines.Add($line) }
    return , $moved.ToArray()
}

# Staat de controle op aanmelden (auditpol, subcategorie Logon) aan? Zonder die controle schrijft Windows geen 4624 of 4625 in Security.
function Get-AuditItem {
    param([hashtable] $P)
    try {
        $audit = & $P['GetAuditLogon']
        $text = [string] $audit.Text
        if ($text -eq '') { $text = 'onbekend' }
        return , @((New-FixedItem ('AUDIT Logon: ' + $text) 120))
    }
    catch { return , @((New-FixedItem ('AUDIT Logon: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
}

# De laatste gebeurtenissen van de taak uit Microsoft-Windows-TaskScheduler/Operational (laatste 60 minuten, de gebeurtenissen waarvan de tekst de taaknaam
# noemt, nieuwste eerst): hh:mm:ss, ID, niveau (n2 fout, n3 waarschuwing, n4 informatie) en de tekst (hoogstens 140 tekens). Dat logboek staat standaard uit;
# in het laboratorium en met -TaskEventLog staat het tijdens de run aan. Let vooral op 100, 101, 103, 107, 110, 111, 118, 119, 129, 200, 201, 202, 203, 311,
# 322, 324 en 332.
function Get-TaskEventItem {
    param([hashtable] $P, [int] $Max, [switch] $Compact)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        $since = ((& $P['Now']).UtcDateTime).AddMinutes(-60)
        $logs = ConvertTo-List (& $P['FindEventLog'] $script:TaskEventLogName)
        if ($logs.Count -eq 0) {
            if (-not $Compact) { [void] $items.Add((New-FixedItem ('LOGBOEK Taken: ' + $script:TaskEventLogName + ' bestaat niet'))) }
            return , $items.ToArray()
        }
        $name = [string] $logs[0].Name
        $state = 'uit'
        if ([bool] $logs[0].Enabled) { $state = 'aan' }
        if (-not $Compact) {
            [void] $items.Add((New-FixedItem ('LOGBOEK Taken: ' + (ConvertTo-DiagText -Text $name -MaxLength 70) + ' staat ' + $state + '; de laatste ' + [string] $Max + ' gebeurtenissen van de taak ' + $TaskName + ' (laatste 60 minuten)')))
        }
        $events = ConvertTo-List (& $P['GetEvents'] @($name) 100 $null $since)
        $pattern = [regex]::Escape($TaskName)
        $mine = @($events | Where-Object { ([string] $_.Text) -match $pattern } | Sort-Object -Property @{ Expression = { [DateTime] $_.Time }; Descending = $true })
        if ($mine.Count -gt $Max) { $mine = @($mine[0..($Max - 1)]) }
        if ($mine.Count -eq 0 -and -not $Compact) { [void] $items.Add((New-FixedItem 'TAAKEV: geen gebeurtenissen van de taak')) }
        foreach ($event in $mine) {
            $level = Get-JsonProperty $event 'Level'
            $levelText = 'n?'
            if ($null -ne $level) { $levelText = 'n' + [string] [int] $level }
            $text = ConvertTo-DiagText -Text ([string] $event.Text) -MaxLength 140 -Collapse
            [void] $items.Add((New-DiagItem ('TAAKEV ' + (Format-Clock $event.Time) + ' ' + [string] $event.Id + ' ' + $levelText + ': ' + $text) $false))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('TAAKEV: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# Security 4624, 4625 en 4648 van de laatste 10 minuten waarin TargetUserName een van de gebruikers is, met LogonType, Status, SubStatus en FailureReason
# (de velden die er zijn; GUID's en SID's gemaskeerd).
function Get-SecurityEventItem {
    param([hashtable] $P, [int] $Max)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        $users = ConvertTo-List (Get-LogonUser -P $P)
        if ($users.Count -eq 0) {
            [void] $items.Add((New-FixedItem 'SEC: geen account om naar aanmeldingen te zoeken (de taak draait als SYSTEM)'))
            return , $items.ToArray()
        }
        $since = ((& $P['Now']).UtcDateTime).AddMinutes(-10)
        $events = ConvertTo-List (& $P['GetSecurityLogons'] $users $since $Max)
        [void] $items.Add((New-FixedItem ('SEC: Security 4624, 4625 en 4648 van de laatste 10 minuten voor ' + ($users -join ', ') + ': ' + [string] $events.Count + ' gebeurtenis(sen)')))
        foreach ($event in $events) {
            $text = 'SEC ' + (Format-Clock $event.Time) + ' ' + [string] $event.Id + ' ' + [string] $event.User
            foreach ($field in 'LogonType', 'Status', 'SubStatus', 'FailureReason') {
                $value = [string] (Get-JsonProperty $event $field)
                if ($value -ne '') { $text += ' ' + $field + '=' + $value }
            }
            [void] $items.Add((New-DiagItem (ConvertTo-DiagText -Text $text -MaxLength 160) $false))
        }
    }
    catch { [void] $items.Add((New-FixedItem ('SEC: niet te lezen (' + (Get-ReasonText $_) + ')'))) }
    return , $items.ToArray()
}

# De regels van de aanmelding in volgorde van belang (wat het eerst wegvalt, staat achteraan): de taak, de accounts, de beveiligingsinstellingen, en met -Full de
# rechten, de leden van Administrators en de controle op aanmelden; dan de gebeurtenissen van de taak (hoogstens 10, anders 4) en met -Full Security.
function Get-LogonDiagItem {
    param([hashtable] $P, [switch] $Full)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-TaskDetailItem -P $P)) { [void] $items.Add($item) }
    foreach ($item in (Get-AccountFlagItem -P $P)) { [void] $items.Add($item) }
    foreach ($item in (Get-SecuritySettingItem -P $P)) { [void] $items.Add($item) }
    if ($Full) {
        foreach ($item in (Get-RightItem -P $P)) { [void] $items.Add($item) }
        foreach ($item in (Get-AuditItem -P $P)) { [void] $items.Add($item) }
    }
    $eventMax = 4
    if ($Full) { $eventMax = 10 }
    foreach ($item in (Get-TaskEventItem -P $P -Max $eventMax -Compact:(-not $Full))) { [void] $items.Add($item) }
    if ($Full) {
        foreach ($item in (Get-SecurityEventItem -P $P -Max 6)) { [void] $items.Add($item) }
    }
    return , $items.ToArray()
}

# De aanmelding in het kort voor de uitvoer van de run zelf (hoogstens $script:LogonDiagBudget tekens), verzameld VOOR de opruiming: daarna zijn de taak en het
# account weg. Het laboratorium doet dit altijd, Capture alleen bij een mislukking. Met -WithSessions ook de sessies en het profiel van het account (de strategieen
# met het ingebouwde beheerdersaccount laten dat profiel staan). De rest staat in de fase Diagnose, deel 6. De regels van de LOGONPROBE staan er los achter (bij de
# resultaatregel), niet in dit blok.
function Get-LogonDiagLine {
    param([hashtable] $P, [switch] $WithSessions)
    $items = New-Object System.Collections.Generic.List[object]
    [void] $items.Add((New-FixedItem 'AANMELDING (in het kort; de rest staat in de diagnose, deel 6):'))
    if ($WithSessions) {
        foreach ($line in (Get-SessionDiagLine -P $P)) { [void] $items.Add((New-FixedItem $line 190)) }
    }
    foreach ($item in (Get-LogonDiagItem -P $P)) { [void] $items.Add($item) }
    return , (Resize-DiagItem -Items $items.ToArray() -Budget $script:LogonDiagBudget -MinLimit 80)
}

# Dezelfde regels, maar nooit een fout: de wachtlus en de opruiming gaan er niet door verloren.
function Get-LogonDiagSafe {
    param([hashtable] $P, [switch] $WithSessions)
    try {
        $lines = Get-LogonDiagLine -P $P -WithSessions:$WithSessions
        return , $lines
    }
    catch {
        return , @('AANMELDING: de diagnose mislukte (' + (Get-ExceptionText $_) + ')')
    }
}

# Het logboek van de Taakplanner en de controle op aanmelden aanzetten, VOOR de taak wordt geregistreerd: het eerste staat standaard uit en bij de tweede is
# meestal alleen Success aan, dus zonder dit staat er niets in de logboeken over een aanmelding die mislukt. Alleen in het laboratorium of met -TaskEventLog.
# Het geeft de oorspronkelijke stand terug voor Restore-DiagLogging (in een finally). Faalt iets, dan is dat een waarschuwing: de run gaat door.
function Enable-DiagLogging {
    param([hashtable] $P)
    $state = [pscustomobject]@{ LogName = ''; LogChanged = $false; AuditSuccess = $false; AuditFailure = $false; AuditChanged = $false }
    try {
        $logs = ConvertTo-List (& $P['FindEventLog'] $script:TaskEventLogName)
        if ($logs.Count -eq 0) {
            Add-Line ('LOGBOEK: ' + $script:TaskEventLogName + ' bestaat niet; er komen geen gebeurtenissen van de taak')
        }
        elseif ([bool] $logs[0].Enabled) {
            Add-Line ('LOGBOEK: ' + [string] $logs[0].Name + ' stond al aan')
        }
        else {
            $name = [string] $logs[0].Name
            [void] (& $P['SetEventLogEnabled'] $name $true)
            $state.LogName = $name
            $state.LogChanged = $true
            Add-Line ('LOGBOEK: ' + $name + ' staat tijdelijk aan (wevtutil.exe sl ' + $name + ' /e:true); het wordt na afloop teruggezet')
        }
    }
    catch { Add-Line ('WAARSCHUWING: het logboek van de Taakplanner aanzetten mislukte: ' + (Get-ReasonText $_)) }
    try {
        $audit = & $P['GetAuditLogon']
        $text = ConvertTo-DiagText -Text ([string] $audit.Text) -MaxLength 40
        if ($null -eq $audit.Success -or $null -eq $audit.Failure) {
            Add-Line ('AUDIT: de controle op aanmelden (Logon) is niet te lezen (' + $text + '); er is niets gewijzigd')
        }
        elseif ([bool] $audit.Success -and [bool] $audit.Failure) {
            Add-Line 'AUDIT: de controle op aanmelden (Logon) staat al op Success en Failure'
        }
        else {
            [void] (& $P['SetAuditLogon'] $true $true)
            $state.AuditSuccess = [bool] $audit.Success
            $state.AuditFailure = [bool] $audit.Failure
            $state.AuditChanged = $true
            Add-Line ('AUDIT: de controle op aanmelden (Logon) staat tijdelijk op Success en Failure (was ' + $text + '); ze wordt na afloop teruggezet')
        }
    }
    catch { Add-Line ('WAARSCHUWING: de controle op aanmelden aanzetten mislukte: ' + (Get-ReasonText $_)) }
    return $state
}

# Zet terug wat Enable-DiagLogging aanzette. Elk onderdeel apart; een fout is een waarschuwing.
function Restore-DiagLogging {
    param([hashtable] $P, $State)
    if ($null -eq $State) { return }
    if ($State.LogChanged) {
        try {
            [void] (& $P['SetEventLogEnabled'] ([string] $State.LogName) $false)
            Add-Line ('LOGBOEK: ' + [string] $State.LogName + ' is teruggezet op uit')
        }
        catch { Add-Line ('WAARSCHUWING: het logboek ' + [string] $State.LogName + ' terugzetten op uit mislukte: ' + (Get-ReasonText $_)) }
    }
    if ($State.AuditChanged) {
        try {
            [void] (& $P['SetAuditLogon'] ([bool] $State.AuditSuccess) ([bool] $State.AuditFailure))
            Add-Line 'AUDIT: de controle op aanmelden (Logon) is teruggezet op de oorspronkelijke stand'
        }
        catch { Add-Line ('WAARSCHUWING: de controle op aanmelden terugzetten mislukte: ' + (Get-ReasonText $_)) }
    }
}

# --- Het laboratorium (alleen voor een weggegooide VM) ---

# Een eerdere poging kan sysprep.exe nog laten draaien (de taak of het proces hangt). Dit stopt de taak en het proces met zijn kinderen
# (taskkill /F /T /IM sysprep.exe) en eist dat het weg is; anders de code lab-sysprep-not-stopped.
function Stop-LabSysprep {
    param([hashtable] $P)
    $task = & $P['GetTask'] $TaskName
    if ($null -ne $task -and ([string] $task.State -eq 'Running' -or [string] $task.State -eq 'Queued')) {
        try { [void] (& $P['StopTask'] $TaskName) } catch { $null = $_ }
        Add-Line ('LAB: de taak ' + $TaskName + ' van een eerdere poging draaide nog en is gestopt')
    }
    if (-not [bool] (& $P['ProcessRunning'] 'sysprep')) { return }
    $code = -1
    try { $code = [int] (& $P['StopSysprepProcesses']) } catch { $code = -1 }
    for ($i = 0; ($i -lt 6) -and [bool] (& $P['ProcessRunning'] 'sysprep'); $i++) { [void] (& $P['Sleep'] 2) }
    if ([bool] (& $P['ProcessRunning'] 'sysprep')) {
        Add-Line ('FOUT: sysprep.exe van een eerdere poging draait nog na taskkill /F /T (afsluitcode ' + $code + ')')
        throw 'lab-sysprep-not-stopped'
    }
    Add-Line ('LAB: sysprep.exe van een eerdere poging draaide nog en is gestopt met taskkill /F /T (afsluitcode ' + $code + ')')
}

# Bij de strategieen met een gestart proces (StartProcess en StartProcessBuiltinAdmin) is er geen taak die Remove-TempAccount stopt. Een sysprep die na een
# mislukte wachttijd nog draait, gaat eerst weg (taskkill /F /T /IM sysprep.exe): anders blijft het proces onder een account dat verdwijnt en blijft zijn profiel
# geladen. Dat is hetzelfde als wat Remove-TempAccount met de taak doet (StopTask); een fout is een waarschuwing. Close-StartedProcess sluit daarna alles van het proces.
function Stop-StartedProcess {
    param([hashtable] $P)
    $prefix = ''
    if ($Lab) { $prefix = 'LAB: ' }
    try {
        if (-not [bool] (& $P['ProcessRunning'] 'sysprep')) { return }
        $code = [int] (& $P['StopSysprepProcesses'])
        Add-Line ($prefix + 'het gestarte sysprep-proces draaide nog en is gestopt met taskkill /F /T (afsluitcode ' + $code + ')')
    }
    catch { Add-Line ('WAARSCHUWING: het gestarte sysprep-proces stoppen mislukte: ' + (Get-ReasonText $_)) }
}

# Het meetscript van de strategie AccountXaml: de taak start dit script als het tijdelijke account (verhoogd) in plaats van sysprep zelf. Het script
# schrijft met tijden naar het logboek (Windows\Temp\rise-sysprep-lab.log): wie het is, het integriteitsniveau en de sessie; welke van de drie XAML-
# pakketten Windows 11 24H2 en nieuwer voor deze gebruiker geregistreerd heeft; dan elk van die pakketten registreren (Add-AppxPackage -Register,
# elk in een eigen kindproces met een tijdlimiet, want zo'n registratie kan blijven hangen); en dan sysprep, zoals de strategie Account. Het
# script bevat geen wachtwoord en geen ander geheim, en het wordt na afloop verwijderd. De parameters zijn er voor de tests (een onschuldig programma in plaats van
# sysprep en korte limieten).
function New-LabScript {
    param([string] $SysprepPath, [string] $SysprepArguments, [string] $LogPath, [string] $SystemAppsRoot, [int] $AppxSeconds = 120, [int] $QuerySeconds = 60)
    $quote = { param([string] $Value) return $Value.Replace("'", "''") }
    $items = New-Object System.Collections.Generic.List[string]
    foreach ($package in $script:XamlPackages) { [void] $items.Add('@(''' + (& $quote $package[0]) + ''', ''' + (& $quote $package[1]) + ''')') }
    $packages = '@(' + ($items -join ', ') + ')'
    $template = @'
# rise-sysprep-lab.ps1 - meetscript van Prepare-Capture.ps1 (laboratorium, strategie AccountXaml). Het draait als het tijdelijke account en wordt daarna verwijderd.
$ErrorActionPreference = 'Continue'
$logPath = '@@LOG@@'
$sysprepPath = '@@SYSPREP@@'
$sysprepArguments = '@@ARGUMENTS@@'
$systemApps = '@@SYSTEMAPPS@@'
$appxSeconds = @@APPX@@
$querySeconds = @@QUERY@@
$packages = @@PACKAGES@@
$clock = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Lab {
    param([string] $Text)
    $line = (Get-Date).ToString('HH:mm:ss.fff') + ' [' + [string] [int] $clock.Elapsed.TotalSeconds + ' s] ' + $Text
    $line = [regex]::Replace($line, '[^\x20-\x7E]', '?')
    try { [System.IO.File]::AppendAllText($logPath, $line + "`r`n", [System.Text.Encoding]::ASCII) } catch { $null = $_ }
}

# Een opdracht in een eigen powershell-kindproces met een tijdlimiet. Hangt het, dan wordt het kind met zijn kinderen beeindigd en gaat het script door.
function Invoke-Limited {
    param([string] $Label, [string] $HangText, [string] $Command, [int] $Seconds)
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes('$ProgressPreference = ''SilentlyContinue''; ' + $Command))
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = Join-Path $PSHOME 'powershell.exe'
    $start.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand ' + $encoded
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $child = [System.Diagnostics.Process]::Start($start)
    $out = $child.StandardOutput.ReadToEndAsync()
    $err = $child.StandardError.ReadToEndAsync()
    if (-not $child.WaitForExit($Seconds * 1000)) {
        $null = & (Join-Path $env:WINDIR 'System32\taskkill.exe') /F /T /PID $child.Id
        Write-Lab ($HangText + ': ' + $Label + ' (na ' + [string] $Seconds + ' s; het kindproces is beeindigd)')
        return
    }
    [void] $out.Wait(5000)
    [void] $err.Wait(5000)
    $text = ''
    if ($out.IsCompleted) { $text = $out.Result }
    $problem = ''
    if ($err.IsCompleted) { $problem = $err.Result }
    # Een kindproces met omgeleide uitvoer schrijft fouten als CLIXML: alleen de tekst van de fouten blijft over.
    if ($problem.StartsWith('#< CLIXML')) {
        $messages = New-Object System.Collections.Generic.List[string]
        foreach ($match in [regex]::Matches($problem, '<S S="Error">(.*?)</S>')) { [void] $messages.Add(([regex]::Replace($match.Groups[1].Value, '_x[0-9A-Fa-f]{4}_', ' ')).Trim()) }
        $problem = $messages -join "`n"
    }
    Write-Lab ($Label + ': klaar in ' + [string] [int] $watch.Elapsed.TotalSeconds + ' s, afsluitcode ' + [string] $child.ExitCode)
    foreach ($line in @(($text -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 6)) { Write-Lab ('  ' + $line.Trim()) }
    foreach ($line in @(($problem -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 3)) { Write-Lab ('  fout: ' + $line.Trim()) }
}

try {
    Write-Lab 'meetscript gestart'
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    $whoami = Join-Path $env:WINDIR 'System32\whoami.exe'
    Write-Lab ('whoami /user: ' + (@(& $whoami /user /fo csv /nh) -join ' '))
    $level = 'onbekend'
    $levels = @{ '4096' = 'laag'; '8192' = 'gemiddeld'; '12288' = 'hoog'; '16384' = 'systeem' }
    foreach ($line in @(& $whoami /groups /fo csv /nh)) {
        if ([string] $line -match 'S-1-16-([0-9]+)') {
            $level = 'S-1-16-' + $Matches[1]
            if ($levels.ContainsKey($Matches[1])) { $level += ' (' + $levels[$Matches[1]] + ')' }
        }
    }
    Write-Lab ('integriteitsniveau: ' + $level)
    Write-Lab ('lid van Administrators met een verhoogd token: ' + [string] $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator))
    Write-Lab ('sessie-ID: ' + [string] [System.Diagnostics.Process]::GetCurrentProcess().SessionId)

    $query = { $mine = @(Get-AppxPackage -Name '@NAME@'); $everyone = @(Get-AppxPackage -AllUsers -Name '@NAME@'); 'deze gebruiker: aantal ' + $mine.Count + ', Status ' + ((@($mine | ForEach-Object { [string] $_.Status }) -join ',')) + '; alle gebruikers: aantal ' + $everyone.Count }.ToString()
    foreach ($package in $packages) {
        Invoke-Limited ('Get-AppxPackage ' + $package[0]) 'Get-AppxPackage hangt' ($query.Replace('@NAME@', $package[0])) $querySeconds
    }

    foreach ($package in $packages) {
        $manifest = Join-Path (Join-Path $systemApps $package[1]) 'appxmanifest.xml'
        if (-not [System.IO.File]::Exists($manifest)) {
            Write-Lab ('Add-AppxPackage ' + $package[0] + ': ' + $manifest + ' bestaat niet; overgeslagen')
            continue
        }
        $register = 'Add-AppxPackage -Register -Path ''' + $manifest.Replace('''', '''''') + ''' -DisableDevelopmentMode'
        Invoke-Limited ('Add-AppxPackage ' + $package[0]) 'AppX-registratie hangt' $register $appxSeconds
    }

    Write-Lab ('sysprep starten: ' + $sysprepPath + ' ' + $sysprepArguments)
    $run = New-Object System.Diagnostics.ProcessStartInfo
    $run.FileName = $sysprepPath
    $run.Arguments = $sysprepArguments
    $run.WorkingDirectory = [System.IO.Path]::GetDirectoryName($sysprepPath)
    $run.UseShellExecute = $false
    $sysprep = [System.Diagnostics.Process]::Start($run)
    $sysprep.WaitForExit()
    Write-Lab ('sysprep geeindigd, afsluitcode ' + [string] $sysprep.ExitCode)
    exit $sysprep.ExitCode
}
catch {
    Write-Lab ('FOUT: ' + $_.Exception.GetType().Name + ': ' + $_.Exception.Message)
    exit 1
}
'@
    $text = $template.Replace('@@LOG@@', (& $quote $LogPath)).Replace('@@SYSPREP@@', (& $quote $SysprepPath)).Replace('@@ARGUMENTS@@', (& $quote $SysprepArguments))
    $text = $text.Replace('@@SYSTEMAPPS@@', (& $quote $SystemAppsRoot)).Replace('@@APPX@@', [string] $AppxSeconds).Replace('@@QUERY@@', [string] $QuerySeconds).Replace('@@PACKAGES@@', $packages)
    return ([regex]::Replace($text, '\r?\n', "`r`n"))
}

# Bij een mislukking van de strategie AccountXaml: de laatste regels van het logboek van het meetscript, als regels LABLOG in de uitvoer. Ze laten zien
# waar het script bleef (de gebruiker, de AppX-registratie of sysprep).
function Write-LabLogTail {
    $read = Read-LogLine -Path (Get-LabLogPath) -Head 0 -Tail 6 -MaxLength 110
    if ($read.Error -ne '') { Add-Line ('LABLOG: niet te lezen (' + $read.Error + ')'); return }
    # Past het hele bestand in Head en Tail samen, dan staan alle regels in Head.
    $lines = @($read.Head) + @($read.Tail)
    if ($lines.Count -eq 0) { Add-Line 'LABLOG: het logboek van het meetscript is leeg of ontbreekt'; return }
    foreach ($line in $lines) { Add-Line ('LABLOG: ' + $line) }
}

# --- De fase Diagnose: alleen lezen, in zes delen ---

function New-DiagItem {
    param([string] $Text, [bool] $Fixed)
    return [pscustomobject]@{ Text = $Text; Fixed = $Fixed }
}

# Brengt de regels van een deel onder het budget (de som van regellengte plus 2 voor het regeleinde). De vaste regels (koppen) blijven staan en de
# andere worden even ver ingekort, de langste het eerst (hoogstens 230 tekens, zo nodig tot $MinLimit, standaard 24). Past het dan nog niet, dan vervallen de
# laatste regels die niet vast zijn, en daarna de laatste vaste regels (de eerste regel blijft altijd staan).
function Resize-DiagItem {
    param($Items, [int] $Budget, [int] $MinLimit = 24)
    $keep = New-Object System.Collections.Generic.List[object]
    foreach ($item in @($Items)) { [void] $keep.Add($item) }
    $limit = 230
    while ($true) {
        $fixedTotal = 0
        $lengths = New-Object System.Collections.Generic.List[int]
        foreach ($item in $keep) {
            if ($item.Fixed) { $fixedTotal += ([string] $item.Text).Length + 2 } else { [void] $lengths.Add(([string] $item.Text).Length) }
        }
        $found = $false
        for ($limit = 230; $limit -ge $MinLimit; $limit--) {
            $total = $fixedTotal
            foreach ($length in $lengths) { $total += [Math]::Min($length, $limit) + 2 }
            if ($total -le $Budget) { $found = $true; break }
        }
        if ($found) { break }
        $drop = -1
        for ($i = $keep.Count - 1; $i -ge 0; $i--) { if (-not $keep[$i].Fixed) { $drop = $i; break } }
        if ($drop -ge 0) { $keep.RemoveAt($drop); continue }
        if ($keep.Count -gt 1) { $keep.RemoveAt($keep.Count - 1); continue }
        $limit = $MinLimit
        break
    }
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($item in $keep) {
        $text = [string] $item.Text
        if (-not $item.Fixed -and $text.Length -gt $limit) { $text = $text.Substring(0, $limit - 3) + '...' }
        [void] $lines.Add($text)
    }
    return , $lines.ToArray()
}

function Read-FileBytes {
    param($Stream, [int64] $Offset, [int] $Count)
    [void] $Stream.Seek($Offset, [System.IO.SeekOrigin]::Begin)
    $buffer = New-Object byte[] $Count
    $total = 0
    while ($total -lt $Count) {
        $got = $Stream.Read($buffer, $total, $Count - $total)
        if ($got -le 0) { break }
        $total += $got
    }
    if ($total -lt $Count) {
        $short = New-Object byte[] $total
        [Array]::Copy($buffer, $short, $total)
        return , $short
    }
    return , $buffer
}

# UTF-16 (met of zonder BOM) of anders UTF-8: de logboeken van Windows zijn het een of het ander.
function Get-LogEncoding {
    param([byte[]] $Bytes)
    if ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) { return [System.Text.Encoding]::Unicode }
    if ($Bytes.Length -ge 4 -and $Bytes[0] -ne 0 -and $Bytes[1] -eq 0 -and $Bytes[2] -ne 0 -and $Bytes[3] -eq 0) { return [System.Text.Encoding]::Unicode }
    return [System.Text.Encoding]::UTF8
}

function ConvertTo-LogLine {
    param([string] $Text)
    $clean = $Text.TrimStart([char] 0xFEFF)
    $lines = @($clean -split "`r?`n" | Where-Object { $_.Trim().Length -gt 0 })
    return , $lines
}

# De eerste $Head en de laatste $Tail regels van een tekstbestand (gedeeld lezen: sysprep heeft het nog open), ASCII, zonder datum vooraan, met
# een spatie per witruimte en zonder ID's. Leest hoogstens 64 KB vooraan en 64 KB achteraan. Skipped is het aantal regels ertussen (-1 als dat niet
# bekend is, bij een bestand van meer dan 128 KB). Error is de naam van de uitzondering als het bestand niet te lezen is. Gooit nooit.
function Read-LogLine {
    param([string] $Path, [int] $Head, [int] $Tail, [int] $MaxLength = 200)
    $result = [pscustomobject]@{ Head = @(); Tail = @(); Skipped = 0; Error = '' }
    $chunk = 65536
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        try {
            $length = [int64] $stream.Length
            $whole = ($length -le (2 * $chunk))
            $frontCount = $chunk
            if ($whole) { $frontCount = [int] $length }
            $front = Read-FileBytes -Stream $stream -Offset 0 -Count $frontCount
            $encoding = Get-LogEncoding -Bytes $front
            $headLines = @()
            $tailLines = @()
            if ($whole) {
                $lines = ConvertTo-LogLine -Text $encoding.GetString($front)
                if ($lines.Count -le ($Head + $Tail)) {
                    $headLines = $lines
                }
                else {
                    $headLines = @($lines | Select-Object -First $Head)
                    $tailLines = @($lines | Select-Object -Last $Tail)
                    $result.Skipped = $lines.Count - $Head - $Tail
                }
            }
            else {
                $offset = $length - $chunk
                if ($encoding -eq [System.Text.Encoding]::Unicode -and ($offset % 2) -eq 1) { $offset++ }
                $back = Read-FileBytes -Stream $stream -Offset $offset -Count ([int] ($length - $offset))
                $frontLines = ConvertTo-LogLine -Text $encoding.GetString($front)
                if ($frontLines.Count -gt 1) { $frontLines = @($frontLines | Select-Object -First ($frontLines.Count - 1)) }
                $backLines = ConvertTo-LogLine -Text $encoding.GetString($back)
                if ($backLines.Count -gt 1) { $backLines = @($backLines | Select-Object -Skip 1) }
                $headLines = @($frontLines | Select-Object -First $Head)
                $tailLines = @($backLines | Select-Object -Last $Tail)
                $result.Skipped = -1
            }
            $result.Head = @($headLines | ForEach-Object { ConvertTo-DiagText -Text ([string] $_) -MaxLength $MaxLength -Collapse -StripDate })
            $result.Tail = @($tailLines | ForEach-Object { ConvertTo-DiagText -Text ([string] $_) -MaxLength $MaxLength -Collapse -StripDate })
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        $result.Error = Get-ExceptionText $_
    }
    return $result
}

# Een blok van een logboek voor een deel van de diagnose: een kop (titel, pad niet, wel grootte, laatste schrijftijd of de reden dat het ontbreekt) en de eerste
# en de laatste regels. Elke bron apart: een bestand dat niet te lezen is, geeft een regel met de reden en laat de rest staan.
function Get-LogSectionItem {
    param([hashtable] $P, [string] $Title, [string] $Path, [int] $Head, [int] $Tail, [int] $MaxLength = 200)
    $items = New-Object System.Collections.Generic.List[object]
    $info = Get-LogInfo -Path $Path -Now (& $P['Now'])
    [void] $items.Add((New-DiagItem ($Title + ': ' + (Get-LogInfoText $info)) $true))
    if (-not $info.Exists) { return , $items.ToArray() }
    $read = Read-LogLine -Path $Path -Head $Head -Tail $Tail -MaxLength $MaxLength
    if ($read.Error -ne '') {
        [void] $items.Add((New-DiagItem ('  niet te lezen (' + $read.Error + ')') $true))
        return , $items.ToArray()
    }
    if ($read.Head.Count -eq 0 -and $read.Tail.Count -eq 0) { [void] $items.Add((New-DiagItem '  (het bestand is leeg)' $true)) }
    foreach ($line in $read.Head) { [void] $items.Add((New-DiagItem $line $false)) }
    if ($read.Skipped -ne 0 -and $read.Head.Count -gt 0) {
        $skipped = 'meer dan 128 KB: de regels tussen de eerste en de laatste zijn niet gelezen'
        if ($read.Skipped -gt 0) { $skipped = [string] $read.Skipped + ' regel(s) overgeslagen' }
        [void] $items.Add((New-DiagItem ('  ... (' + $skipped + ')') $true))
    }
    foreach ($line in $read.Tail) { [void] $items.Add((New-DiagItem $line $false)) }
    return , $items.ToArray()
}

# Een statusregel korter: WACHT: 330 s, ImageState IMAGE_STATE_COMPLETE, taak Running/0x41301, sysprep-proces 1 (CPU 12.3 s, threads 14, start 09:12:44),
# kinderen -, setupact 123/3, setuperr 0/3 wordt W330s IS=COMPLETE T=Running/0x41301 P=1(c12.3 t14 09:12:44) K=- A=123/3 E=0/3. Alleen voor deel 1, als de
# regels anders niet passen; de legenda staat er dan bij.
function Compress-StatusText {
    param([string] $Text)
    $short = [regex]::Replace($Text, '^WACHT: ([0-9]+) s, ImageState (IMAGE_STATE_)?', 'W${1}s IS=')
    $short = $short.Replace(', taak ', ' T=').Replace(', sysprep-proces ', ' P=').Replace(', kinderen ', ' K=').Replace(', setupact ', ' A=').Replace(', setuperr ', ' E=')
    return [regex]::Replace($short, ' \(CPU ([0-9.]+) s, threads ([0-9]+), start ([0-9:]+)\)', '(c${1} t${2} ${3})')
}

# Deel 1: het statusbestand (de eerste 6 en de laatste 20 regels) en, als het er is, de laatste regels van het logboek van het meetscript van het
# laboratorium.
function Get-DiagnoseItemOne {
    param([hashtable] $P)
    $now = & $P['Now']
    $items = New-Object System.Collections.Generic.List[object]
    $info = Get-LogInfo -Path (Get-StatusPath) -Now $now
    [void] $items.Add((New-DiagItem ('DEEL 1/6: ' + $script:StatusLeaf + ': ' + (Get-LogInfoText $info)) $true))
    $statusLines = New-Object System.Collections.Generic.List[string]
    $gap = ''
    if ($info.Exists) {
        $read = Read-LogLine -Path (Get-StatusPath) -Head 6 -Tail 20 -MaxLength 240
        if ($read.Error -ne '') {
            [void] $items.Add((New-DiagItem ('  niet te lezen (' + $read.Error + ')') $true))
        }
        else {
            foreach ($line in $read.Head) { [void] $statusLines.Add($line) }
            if ($read.Skipped -ne 0) { $gap = '  ... (' + [string] $read.Skipped + ' regel(s) overgeslagen)' }
            foreach ($line in $read.Tail) { [void] $statusLines.Add($line) }
        }
    }
    $labItems = New-Object System.Collections.Generic.List[object]
    $labInfo = Get-LogInfo -Path (Get-LabLogPath) -Now $now
    if ($labInfo.Exists) {
        foreach ($item in (Get-LogSectionItem -P $P -Title ('LABLOG ' + $script:LabLogLeaf) -Path (Get-LabLogPath) -Head 0 -Tail 12 -MaxLength 140)) { [void] $labItems.Add($item) }
    }
    $total = $items[0].Text.Length + 2
    foreach ($line in $statusLines) { $total += $line.Length + 2 }
    if ($gap -ne '') { $total += $gap.Length + 2 }
    foreach ($item in $labItems) { $total += ([string] $item.Text).Length + 2 }
    $compact = ($total -gt $script:DiagnoseBudget)
    if ($compact) {
        [void] $items.Add((New-DiagItem 'LEGENDA: W=seconden IS=ImageState T=taak staat/resultaat P=sysprep-processen (cpu s, threads, start) K=kinderen A=setupact E=setuperr (bytes/leeftijd s)' $true))
    }
    $index = 0
    $headCount = [Math]::Min(6, $statusLines.Count)
    foreach ($line in $statusLines) {
        if ($index -eq $headCount -and $gap -ne '') { [void] $items.Add((New-DiagItem $gap $true)) }
        $text = $line
        if ($compact) { $text = Compress-StatusText $line }
        [void] $items.Add((New-DiagItem $text $false))
        $index++
    }
    foreach ($item in $labItems) { [void] $items.Add($item) }
    return , $items.ToArray()
}

# Deel 2: setupact.log van sysprep (grootte, tijd, de eerste 15 en de laatste 25 regels).
function Get-DiagnoseItemTwo {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-LogSectionItem -P $P -Title 'DEEL 2/6: setupact.log' -Path (Get-SetupLogPath 'setupact.log') -Head 15 -Tail 25 -MaxLength 200)) { [void] $items.Add($item) }
    return , $items.ToArray()
}

# Deel 3: setuperr.log van sysprep (de laatste 20 regels) en CBS.log (de laatste 10 regels).
function Get-DiagnoseItemThree {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-LogSectionItem -P $P -Title 'DEEL 3/6: setuperr.log' -Path (Get-SetupLogPath 'setuperr.log') -Head 0 -Tail 20 -MaxLength 200)) { [void] $items.Add($item) }
    foreach ($item in (Get-LogSectionItem -P $P -Title 'CBS.log' -Path (Join-Path $WindowsDirectory 'Logs\CBS\CBS.log') -Head 0 -Tail 10 -MaxLength 200)) { [void] $items.Add($item) }
    return , $items.ToArray()
}

# Deel 4: de processen en threads zoals bij de diagnose van een mislukking, de taken met RISE in de naam (staat, laatste resultaat, laatste start) en de
# diensten van AppX, Store, servicing, Windows Update en profielen (status en starttype).
function Get-DiagnoseItemFour {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    [void] $items.Add((New-DiagItem ('DEEL 4/6: processen, taken en diensten (' + (Format-Clock (& $P['Now'])) + ')') $true))
    foreach ($line in (Get-SysprepDiagSafe -P $P)) { [void] $items.Add((New-DiagItem $line $false)) }
    try {
        $tasks = ConvertTo-List (& $P['GetTaskInfos'] '*RISE*')
        if ($tasks.Count -eq 0) { [void] $items.Add((New-DiagItem 'TAKEN: geen taak met RISE in de naam' $true)) }
        foreach ($task in $tasks) {
            $result = '-'
            if ($null -ne $task.LastResult) { $result = '0x' + ([int64] $task.LastResult).ToString('x') }
            [void] $items.Add((New-DiagItem ('TAAK ' + (ConvertTo-DiagText -Text ([string] $task.Name) -MaxLength 60) + ': ' + [string] $task.State + ', resultaat ' + $result + ', laatste start ' + (Format-Clock $task.LastRun)) $false))
        }
    }
    catch { [void] $items.Add((New-DiagItem ('TAKEN: niet te lezen (' + (Get-ExceptionText $_) + ')') $true)) }
    $services = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:DiagServices) {
        try {
            $service = & $P['GetService'] $name
            if ([bool] $service.Exists) { [void] $services.Add($name + ' ' + [string] $service.Status + '/' + [string] $service.StartType) }
            else { [void] $services.Add($name + ' ontbreekt') }
        }
        catch { [void] $services.Add($name + ' niet te lezen') }
    }
    $row = 'DIENSTEN:'
    foreach ($entry in $services) {
        if (($row + ' ' + $entry).Length -gt 150) { [void] $items.Add((New-DiagItem $row $false)); $row = 'DIENSTEN:' }
        $row += ' ' + $entry + ';'
    }
    [void] $items.Add((New-DiagItem $row $false))
    return , $items.ToArray()
}

# De regels van een groep gebeurtenissen voor deel 5: Label hh:mm:ss id bron: tekst (de tekst hoogstens 110 tekens, zonder ID's; van de bron is het
# voorvoegsel Microsoft-Windows- weggelaten). Met -LogLabel staat de naam van het logboek (Application of System) op de plek van het label.
function Get-EventItem {
    param([hashtable] $P, [string] $Label, [string[]] $LogNames, [int] $Max, $Levels, [DateTime] $SinceUtc, [switch] $LogLabel)
    $items = New-Object System.Collections.Generic.List[object]
    try {
        $events = ConvertTo-List (& $P['GetEvents'] $LogNames $Max $Levels $SinceUtc)
        $sorted = @($events | Sort-Object -Property @{ Expression = { [DateTime] $_.Time }; Descending = $true } | Select-Object -First $Max)
        if ($sorted.Count -eq 0) { [void] $items.Add((New-DiagItem ('EV ' + $Label + ': geen gebeurtenissen') $true)) }
        foreach ($event in $sorted) {
            $name = $Label
            if ($LogLabel) { $name = [string] $event.Log }
            $source = ConvertTo-DiagText -Text ([regex]::Replace([string] $event.Source, '^Microsoft-Windows-', '')) -MaxLength 40
            $text = ConvertTo-DiagText -Text ([string] $event.Text) -MaxLength 110 -Collapse
            [void] $items.Add((New-DiagItem ('EV ' + $name + ' ' + (Format-Clock $event.Time) + ' ' + [string] $event.Id + ' ' + $source + ': ' + $text) $false))
        }
    }
    catch { [void] $items.Add((New-DiagItem ('EV ' + $Label + ': niet te lezen (' + (Get-ExceptionText $_) + ')') $true)) }
    return , $items.ToArray()
}

# Deel 5: de gebeurtenissen van de laatste 30 minuten: Application en System (niveau 3 of lager, hoogstens 8), Setup (hoogstens 5), AppX-deployment
# (niveau 3 of lager, hoogstens 6) en User Profile Service (hoogstens 6). De logboeken van AppX en User Profile Service worden op naam gezocht (de
# deployment-server heeft meer dan een logboek, en de naam verschilt per Windows-versie): alle gevonden logboeken worden gelezen. De gebeurtenissen van de
# Taakplanner (alleen die van de taak) en van Security staan in deel 6.
function Get-DiagnoseItemFive {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    $now = & $P['Now']
    $since = $now.UtcDateTime.AddMinutes(-30)
    [void] $items.Add((New-DiagItem ('DEEL 5/6: gebeurtenissen van de laatste 30 minuten (vanaf ' + (Format-Clock $now.AddMinutes(-30)) + ')') $true))
    foreach ($item in (Get-EventItem -P $P -Label 'App/Sys' -LogNames @('Application', 'System') -Max 8 -Levels @(1, 2, 3) -SinceUtc $since -LogLabel)) { [void] $items.Add($item) }
    foreach ($item in (Get-EventItem -P $P -Label 'Setup' -LogNames @('Setup') -Max 5 -Levels $null -SinceUtc $since)) { [void] $items.Add($item) }
    $searches = @(
        @('AppX', '*AppXDeployment*Server*Operational', 6, @(1, 2, 3)),
        @('Profiel', 'Microsoft-Windows-User Profile Service/Operational', 6, $null))
    foreach ($search in $searches) {
        $label = [string] $search[0]
        try {
            $logs = ConvertTo-List (& $P['FindEventLog'] ([string] $search[1]))
            if ($logs.Count -eq 0) { [void] $items.Add((New-DiagItem ('EV ' + $label + ': het logboek ' + [string] $search[1] + ' bestaat niet') $true)); continue }
            $names = @($logs | ForEach-Object { [string] $_.Name })
            foreach ($item in (Get-EventItem -P $P -Label $label -LogNames $names -Max ([int] $search[2]) -Levels $search[3] -SinceUtc $since)) { [void] $items.Add($item) }
        }
        catch { [void] $items.Add((New-DiagItem ('EV ' + $label + ': niet te lezen (' + (Get-ExceptionText $_) + ')') $true)) }
    }
    return , $items.ToArray()
}

# Deel 6: de aanmelding en de taak. Waarom start een taak (of proces) als een ander account niet? Eerst de vaste regels (de taak volgens de Taakplanner en
# schtasks, de vlaggen van de accounts, de beveiligingsinstellingen van LSA en Device Guard, de aanmeldrechten met namen, de leden van Administrators, de controle
# op aanmelden), dan de gebeurtenissen van de taak (hoogstens 10) en van Security (4624, 4625 en 4648 van de laatste 10 minuten, hoogstens 6). De gebeurtenissen
# worden even ver ingekort tot ze passen (niet korter dan 80 tekens), anders vervallen de oudste. De taak en het tijdelijke account bestaan na de opruiming niet
# meer: wat daarvan in een run zelf te zien was, staat in de uitvoer van die run (AANMELDING). De LOGONPROBE (LogonUser) kan hier niet: deze fase wijzigt niets, maakt
# geen account en heeft geen wachtwoord. De proef staat in de uitvoer van het laboratorium (bij het begin van elke strategie) en van een mislukte Capture.
function Get-DiagnoseItemSix {
    param([hashtable] $P)
    $items = New-Object System.Collections.Generic.List[object]
    [void] $items.Add((New-DiagItem ('DEEL 6/6: aanmelding en taak (' + (Format-Clock (& $P['Now'])) + ')') $true))
    [void] $items.Add((New-FixedItem 'LOGONPROBE: niet uitgevoerd in de fase Diagnose (alleen lezen: geen wachtwoord, geen account); de proef staat in de uitvoer van het laboratorium en van een mislukte Capture'))
    foreach ($item in (Get-LogonDiagItem -P $P -Full)) { [void] $items.Add($item) }
    return , $items.ToArray()
}

# De fase Diagnose: alleen lezen, geen enkele wijziging op de VM. Elk deel hoogstens 3300 bytes ASCII met de resultaatregel (de regels samen hoogstens
# 3200 tekens met de regeleinden). Een bron die ontbreekt of niet te lezen is, geeft een regel met de reden; het deel breekt nooit af.
function Invoke-Diagnose {
    param([hashtable] $P)
    $items = @()
    $minLimit = 24
    try {
        switch ($Part) {
            1 { $items = Get-DiagnoseItemOne -P $P }
            2 { $items = Get-DiagnoseItemTwo -P $P }
            3 { $items = Get-DiagnoseItemThree -P $P }
            4 { $items = Get-DiagnoseItemFour -P $P }
            5 { $items = Get-DiagnoseItemFive -P $P }
            default { $items = Get-DiagnoseItemSix -P $P; $minLimit = 80 }
        }
    }
    catch {
        $items = @((New-DiagItem ('DIAGNOSE deel ' + [string] $Part + ': mislukt (' + (Get-ExceptionText $_) + ')') $true))
    }
    foreach ($line in (Resize-DiagItem -Items $items -Budget $script:DiagnoseBudget -MinLimit $minLimit)) { Add-Line $line -MaxLength 240 }
    return [pscustomobject]@{ Ok = $true; Reason = ''; State = '' }
}

# Wacht tot ImageState het doel heeft bereikt en tot taak en sysprep zelf klaar zijn. Geeft een lege tekst bij succes, anders een code:
#   sysprep-not-started    na -StartGraceSeconds (standaard 60) staat de taak nog op Queued, of er is nog geen sysprep-proces en geen setupact.log of
#                          setuperr.log (bij AccountXaml ook geen logboek van het meetscript; bij StartProcess geen proces): Queued telt niet als actief;
#   task-not-started       de taak is na 90 seconden niet gestart (de staat blijft Ready zonder dat hij ooit liep);
#   sysprep-failed         de taak (of het gestarte proces) is geeindigd met een resultaat anders dan 0, 0x41301 en 0x41303 (direct, met het resultaat in hex),
#                          of met resultaat 0 zonder ImageState (na een respijt van 15 seconden voor het register), of ImageState is bereikt maar het resultaat
#                          van de taak is niet 0;
#   sysprep-timeout        ImageState is na 20 minuten niet bereikt;
#   sysprep-still-running  ImageState is bereikt maar de taak of sysprep draait na 2 minuten nog: nooit een succes, en de taak wordt niet
#                          gestopt;
#   task-result-unreadable ImageState is bereikt en alles is geeindigd, maar het resultaat van de taak is niet te lezen.
# Is er eenmaal een sysprep-proces (of logboek) gezien, dan geldt voor de rest alleen de gewone wachttijd.
function Wait-ForSysprep {
    param([hashtable] $P)
    $start = & $P['Now']
    $deadline = $start.AddSeconds($script:TimeoutSeconds)
    $started = $false
    $seen = $false
    $finishedAt = $null
    $nextStatus = $start
    $what = 'de taak'
    if ($script:LaunchKind -eq 'process') { $what = 'het gestarte proces' }
    while ($true) {
        $now = & $P['Now']
        $elapsed = ($now - $start).TotalSeconds
        # Elke 30 seconden een statusregel (ook in het statusbestand), de eerste meteen na het starten van de taak.
        if ($now -ge $nextStatus) {
            Write-SysprepStatus -P $P -Elapsed $elapsed
            $nextStatus = $now.AddSeconds($script:StatusSeconds)
        }
        if (([string] (& $P['GetImageState'])) -ceq $script:TargetImageState) { break }
        $launch = Get-LaunchInfo -P $P
        $result = $launch.Result
        $queued = ([string] $launch.State -eq 'Queued')
        $active = Test-SysprepActive -P $P -Launch $launch
        if (-not $seen) { $seen = ((Get-StartEvidence -P $P) -ne '') }
        if ($active) {
            $started = $true
            $finishedAt = $null
        }
        elseif (-not $queued -and (($null -ne $result -and [int64] $result -ne $script:TaskNeverRan) -or [string] $launch.State -eq 'Exited')) {
            $started = $true
        }
        if ($active -or $queued) {
            # Er loopt iets (of de Taakplanner houdt de taak vast), maar sysprep zelf is er niet: Queued telt niet als gestart.
            if (-not $seen -and $elapsed -ge $script:StartGraceLimit) {
                Add-Line ('SYSPREP: sysprep is niet gestart: na ' + [string] [int] $elapsed + ' seconden staat ' + $what + ' op ' + [string] $launch.State + ' (resultaat ' + (Get-TaskResultText $result) + ') zonder sysprep-proces en zonder setupact.log of setuperr.log')
                return 'sysprep-not-started'
            }
        }
        else {
            # De taak (of het proces) loopt niet meer, of is nooit gestart.
            if ($null -ne $result -and [int64] $result -ne 0 -and [int64] $result -ne $script:TaskRunning -and [int64] $result -ne $script:TaskNeverRan) {
                Add-Line ('SYSPREP: ' + $what + ' is geeindigd met resultaat ' + (Get-TaskResultText $result) + ' zonder dat ImageState is bereikt')
                return 'sysprep-failed'
            }
            if ($started) {
                if ($null -eq $finishedAt) { $finishedAt = $now }
                elseif (($now - $finishedAt).TotalSeconds -ge $script:FinishedGraceSeconds) {
                    Add-Line ('SYSPREP: ' + $what + ' is geeindigd met resultaat ' + (Get-TaskResultText $result) + ' zonder dat ImageState is bereikt')
                    return 'sysprep-failed'
                }
            }
            elseif ($elapsed -ge $script:NotStartedSeconds) {
                if ($script:LaunchKind -eq 'process') {
                    Add-Line ('SYSPREP: het proces is na ' + [string] [int] $elapsed + ' seconden niet te vinden')
                    return 'sysprep-not-started'
                }
                return 'task-not-started'
            }
        }
        if ($now -ge $deadline) {
            Add-Line ('SYSPREP: na ' + $script:TimeoutSeconds + ' seconden is ImageState niet bereikt')
            return 'sysprep-timeout'
        }
        [void] (& $P['Sleep'] $script:PollSeconds)
    }

    # ImageState is bereikt: sysprep zelf (het proces en de taak) moet nu ook klaar zijn.
    $limit = (& $P['Now']).AddSeconds($script:LingerSeconds)
    while (Test-SysprepActive -P $P) {
        $now = & $P['Now']
        if ($now -ge $nextStatus) {
            Write-SysprepStatus -P $P -Elapsed ($now - $start).TotalSeconds
            $nextStatus = $now.AddSeconds($script:StatusSeconds)
        }
        if ($now -ge $limit) {
            Add-Line ('SYSPREP: ImageState is bereikt maar de taak of sysprep draait na ' + $script:LingerSeconds + ' seconden nog; er wordt niets gestopt')
            return 'sysprep-still-running'
        }
        [void] (& $P['Sleep'] $script:PollSeconds)
    }

    # Het resultaat van een taak die net is geeindigd, staat soms een moment later in het register: even wachten op een bruikbare waarde.
    $limit = (& $P['Now']).AddSeconds($script:FinishedGraceSeconds)
    $result = $null
    while ($true) {
        $result = (Get-LaunchInfo -P $P).Result
        if ($null -ne $result -and [int64] $result -ne $script:TaskNeverRan -and [int64] $result -ne $script:TaskRunning) { break }
        if ((& $P['Now']) -ge $limit) { break }
        [void] (& $P['Sleep'] $script:PollSeconds)
    }
    if ($null -eq $result -or [int64] $result -eq $script:TaskNeverRan -or [int64] $result -eq $script:TaskRunning) {
        Add-Line ('SYSPREP: het resultaat van ' + $what + ' is niet te lezen (' + (Get-TaskResultText $result) + ')')
        return 'task-result-unreadable'
    }
    if ([int64] $result -ne 0) {
        Add-Line ('SYSPREP: ImageState is bereikt maar ' + $what + ' is geeindigd met resultaat ' + (Get-TaskResultText $result))
        return 'sysprep-failed'
    }
    return ''
}

# Het profiel van het tijdelijke account. Dit probeert Win32_UserProfile.Delete een paar keer. Een geladen profiel is niet te
# verwijderen (gemeten op de runner, ook als SYSTEM en met S4U: de hive blijft geladen zonder aanmeldsessie of proces, reg unload
# wordt geweigerd en de bestanden zijn in gebruik). Geeft een lege tekst als het profiel weg is, anders de code cleanup-profile;
# Remove-TempAccount beslist of dat een waarschuwing of een mislukking is.
function Remove-TempProfile {
    param([hashtable] $P, [string] $Sid)
    $found = & $P['GetProfile'] $Sid
    if ($null -eq $found) { return '' }
    $path = [string] $found.LocalPath
    $firstError = ''
    for ($try = 1; $try -le $script:ProfileTries; $try++) {
        try { [void] (& $P['RemoveProfile'] $Sid) } catch { if ($firstError -eq '') { $firstError = [string] $_.Exception.Message } }
        if ($null -eq (& $P['GetProfile'] $Sid)) { Add-Line ('OK: profiel van het tijdelijke account verwijderd (poging ' + $try + ' van ' + $script:ProfileTries + ')'); return '' }
        if ($try -lt $script:ProfileTries) { [void] (& $P['Sleep'] $script:PollSeconds) }
    }
    Add-Line ('Het profiel van het tijdelijke account staat er nog: ' + $path + ' (geladen ' + [string] $found.Loaded + '; Delete: ' + $firstError + ')')
    return 'cleanup-profile'
}

# Ruimt taak, profiel en account op, in die volgorde, en meldt per onderdeel een code als het niet lukt. Het kan altijd
# draaien: wat er niet is, wordt overgeslagen (ook de resten van een eerdere run die niet is afgemaakt). Een profiel dat blijft
# staan is een WAARSCHUWING (het account en de taak zijn weg; de eerste start van de examen-VM ruimt het op); met
# -RequireProfileRemoval is het de code cleanup-profile.
function Remove-TempAccount {
    param([hashtable] $P)
    $codes = New-Object System.Collections.Generic.List[string]

    try {
        $task = & $P['GetTask'] $TaskName
        if ($null -ne $task) {
            if ([string] $task.State -eq 'Running' -or [string] $task.State -eq 'Queued') { try { [void] (& $P['StopTask'] $TaskName) } catch { $null = $_ } }
            [void] (& $P['UnregisterTask'] $TaskName)
            if ($null -ne (& $P['GetTask'] $TaskName)) { throw 'taak staat er nog' }
            Add-Line ('OK: taak ' + $TaskName + ' verwijderd')
        }
    }
    catch {
        Add-Line ('FOUT: de taak verwijderen mislukte: ' + [string] $_.Exception.Message)
        [void] $codes.Add('cleanup-task')
    }

    $account = $null
    try { $account = & $P['GetAccount'] $AccountName } catch { [void] $codes.Add('cleanup-account') }
    if ($null -ne $account) {
        $sid = [string] $account.Sid
        if ($sid -cmatch '^S-1-5-21-[0-9-]{1,100}$') {
            $profileCode = 'cleanup-profile'
            try { $profileCode = Remove-TempProfile -P $P -Sid $sid } catch { Add-Line ('Het profiel verwijderen mislukte: ' + [string] $_.Exception.Message) }
            if ($profileCode -ne '') {
                if ($RequireProfileRemoval) {
                    Add-Line ('FOUT: het profiel van ' + $AccountName + ' staat er nog')
                    [void] $codes.Add($profileCode)
                }
                else {
                    Add-Line ('WAARSCHUWING: het profiel van ' + $AccountName + ' blijft als losse map in het image staan; de eerste start van de examen-VM verwijdert het en de probe controleert dat (captureLeftoverProfile)')
                }
            }
        }
        else {
            [void] $codes.Add('cleanup-profile')
        }
        try {
            [void] (& $P['RemoveAccount'] $AccountName)
            if ($null -ne (& $P['GetAccount'] $AccountName)) { throw 'account staat er nog' }
            Add-Line ('OK: account ' + $AccountName + ' verwijderd')
        }
        catch {
            Add-Line ('FOUT: het account verwijderen mislukte: ' + [string] $_.Exception.Message)
            [void] $codes.Add('cleanup-account')
        }
    }
    return , $codes.ToArray()
}

# Na het opruimen: ImageState is nog steeds het doel, er is geen rise-account meer en er is geen profiel(map) dat met rise- begint, op
# dat van het eigen account na (dat is al als waarschuwing gemeld; met -RequireProfileRemoval telt het mee). Geeft een lege tekst als
# alles klopt, anders een code.
function Test-CaptureFinalState {
    param([hashtable] $P)
    $tolerated = 0
    try {
        $state = [string] (& $P['GetImageState'])
        if ($state -cne $script:TargetImageState) {
            Add-Line ('FOUT: na het opruimen is ImageState ' + $state)
            return 'image-state-changed'
        }
        # De markering van de bouw-VM is vlak voor sysprep weggehaald en mag niet terug zijn: een markering in het image laat de examen-VM
        # nooit een eerste start doen. Ook van een eerste start mag niets in state of logs staan (de taak draait na de markering niet meer).
        # Het laboratorium heeft geen markering en geen state of logs van RISE.
        if (-not $Lab) {
            if ([bool] (& $P['MarkerExists'] (Get-MarkerPath))) {
                Add-Line ('FOUT: de markering staat er nog: ' + (Get-MarkerPath))
                return 'build-marker-left'
            }
            $stateLeft = Get-ChildName -Path (Join-Path $Root 'state') -Except @('lockdown.json')
            $logsLeft = Get-ChildName -Path (Join-Path $Root 'logs')
            if ($stateLeft.Count -gt 0 -or $logsLeft.Count -gt 0) {
                Add-Line ('FOUT: er staat iets van een eerste start in state of logs: ' + (Join-Names -Names (@($stateLeft) + @($logsLeft))))
                return 'rise-state-left'
            }
        }
        $accounts = ConvertTo-List (& $P['GetRiseAccounts'])
        if ($accounts.Count -gt 0) {
            Add-Line ('FOUT: er staat nog een account: ' + (Join-Names -Names @($accounts | ForEach-Object { [string] $_ })))
            return 'rise-account-left'
        }
        $own = '^' + [regex]::Escape($AccountName) + '(\..+)?$'
        $left = New-Object System.Collections.Generic.List[string]
        foreach ($path in (ConvertTo-List (& $P['GetRiseProfileLeftovers']))) {
            $leaf = [System.IO.Path]::GetFileName(([string] $path).TrimEnd('\'))
            if (-not $RequireProfileRemoval -and $leaf -match $own) { $tolerated++; continue }
            [void] $left.Add([string] $path)
        }
        if ($left.Count -gt 0) {
            Add-Line ('FOUT: er staat nog een profiel: ' + (Join-Names -Names $left.ToArray()))
            return 'rise-profile-left'
        }
    }
    catch {
        Add-Line ('FOUT: de eindcontrole mislukte: ' + [string] $_.Exception.Message)
        return 'final-check-failed'
    }
    if ($Lab) {
        Add-Line ('OK: na het opruimen is ImageState nog ' + $script:TargetImageState + ', geen rise-account en geen ander rise-profiel dan dat van ' + $AccountName)
    }
    elseif ($tolerated -gt 0) {
        Add-Line ('OK: na het opruimen is ImageState nog ' + $script:TargetImageState + ', markering weg, state en logs schoon, geen rise-account; profiel van ' + $AccountName + ' blijft staan (eerste start ruimt het op)')
    }
    else {
        Add-Line ('OK: na het opruimen is ImageState nog ' + $script:TargetImageState + ', markering weg, state en logs schoon, geen rise-account of -profiel')
    }
    return ''
}

# De taak RISE First Boot start 30 seconden na het opstarten (BootTrigger met Delay PT30S, zie RiseVm.psm1). De markering mag pas weg als die start
# voorbij is: haal je haar eerder weg, dan kan de taak daarna nog beginnen en op de bouw-VM een eerste start doen. Daarom wacht het script (alleen
# met -Apply) tot de VM minstens 120 seconden draait. Is de opstarttijd niet te lezen, dan is dat een waarschuwing en wacht het niet. Daarna
# wacht het hoogstens 300 seconden tot TiWorker.exe (de servicing van Windows, die na een herstart nog een tijd kan draaien) stilstaat: de
# controle geen-openstaande-servicing weigert anders een VM die alleen nog even bezig is. Blijft TiWorker draaien, dan beslist die controle.
function Wait-ForBootSettled {
    param([hashtable] $P, [switch] $SkipUptime)
    $boot = $null
    if (-not $SkipUptime) {
        try { $boot = & $P['GetBootTime'] } catch { $boot = $null }
    }
    if ($SkipUptime) {
        # Het laboratorium heeft geen markering en dus ook niet te wachten op de taak RISE First Boot; alleen de servicing hieronder telt.
    }
    elseif ($null -eq $boot) {
        Add-Line 'WAARSCHUWING: de opstarttijd is niet te lezen; het script wacht niet tot de taak RISE First Boot is gestart'
    }
    else {
        $uptime = ((& $P['Now']) - ([DateTimeOffset] $boot)).TotalSeconds
        if ($uptime -ge $script:BootSettleSeconds) {
            Add-Line ('OK: de VM draait al ' + [int] $uptime + ' seconden; de taak RISE First Boot is dan al gestart')
        }
        else {
            Add-Line ('WACHT: de VM draait pas ' + [int] $uptime + ' seconden; het script wacht tot ' + $script:BootSettleSeconds + ' seconden na het opstarten (de taak RISE First Boot start 30 seconden na het opstarten)')
            for ($loop = 0; $loop -lt $script:BootSettleLoops; $loop++) {
                [void] (& $P['Sleep'] $script:PollSeconds)
                $uptime = ((& $P['Now']) - ([DateTimeOffset] $boot)).TotalSeconds
                if ($uptime -ge $script:BootSettleSeconds) { break }
            }
            Add-Line ('OK: de VM draait nu ' + [int] $uptime + ' seconden')
        }
    }
    if ([bool] (& $P['ProcessRunning'] 'TiWorker')) {
        Add-Line ('WACHT: TiWorker.exe (servicing) draait; het script wacht hoogstens ' + ($script:ServicingWaitLoops * $script:PollSeconds) + ' seconden tot hij stilstaat')
        for ($loop = 0; $loop -lt $script:ServicingWaitLoops; $loop++) {
            [void] (& $P['Sleep'] $script:PollSeconds)
            if (-not [bool] (& $P['ProcessRunning'] 'TiWorker')) { break }
        }
        if ([bool] (& $P['ProcessRunning'] 'TiWorker')) { Add-Line 'WAARSCHUWING: TiWorker.exe draait nog; de controle geen-openstaande-servicing beslist' }
        else { Add-Line 'OK: TiWorker.exe staat stil' }
    }
}

# De controles van de fase Mark: dezelfde als die van Capture voor wat van RISE op de VM staat, zonder de markering zelf (die schrijft deze fase).
function Invoke-MarkCheck {
    param([hashtable] $P)
    $code = ''
    if (-not [bool] (& $P['Is64BitProcess'])) { $code = 'process-not-64-bit' }
    Add-Check -Name 'proces-64-bit' -Code $code -Detail ''
    if ($Apply) {
        $code = ''
        if (-not [bool] (& $P['IsElevated'])) { $code = 'not-elevated' }
        Add-Check -Name 'beheerder' -Code $code -Detail ''
    }
    Invoke-StateCheck -P $P -MarkerRequired $false
}

# De fase Mark. De orchestrator roept ze aan na de lockdown en voor de herstart die daarop volgt (Prepare-Capture.ps1 weigert bij een openstaande
# herstart). De taak RISE First Boot staat dan al op de bouw-VM en draait bij die herstart: zonder markering zou first-boot.ps1 daar een eerste
# start proberen (wachten op de Entra-join, state en een logboek schrijven, de taak laten herhalen). Met de markering doet het niets. Deze fase
# controleert dat er van de eerste start nog niets is (state en logs leeg, de taak er en aan), toont wat er aan herstart openstaat (de oorzaak van de
# herstart die nu volgt) en schrijft de markering (alleen met -Apply). De laatste regel is RISE-MARK.
function Invoke-Mark {
    param([hashtable] $P)

    $mode = 'PLAN'
    if ($Apply) { $mode = 'UITVOEREN' }
    Add-Line ('RISE bouw-VM markeren (' + $mode + ')')
    Invoke-MarkCheck -P $P
    $failedChecks = @($script:Checks | Where-Object { -not $_.Ok })
    $reason = ''
    if ($failedChecks.Count -gt 0) { $reason = [string] $failedChecks[0].Code }
    Write-RebootDiagnosis -Evidence (Get-RebootEvidence -P $P)
    $markerPath = Get-MarkerPath

    if (-not $Apply) {
        $present = 'afwezig'
        if ([bool] (& $P['MarkerExists'] $markerPath)) { $present = 'aanwezig' }
        Add-Line ('PLAN: de markering schrijven (nu ' + $present + '): first-boot.ps1 doet dan niets op deze VM; Prepare-Capture.ps1 haalt haar weg vlak voor sysprep; pad: ' + $markerPath)
        Add-Line 'RISE bouw-VM markeren (PLAN): er is niets gewijzigd.'
        return [pscustomobject]@{ Ok = ($reason -eq ''); Reason = $reason }
    }
    if ($reason -ne '') {
        Add-Line ('Gestopt: er is niets gewijzigd (' + $reason + ')')
        return [pscustomobject]@{ Ok = $false; Reason = $reason }
    }
    $stamp = ((& $P['Now']).UtcDateTime).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    $crlf = "`r`n"
    $text = 'RISE-BUILD-VM 1' + $crlf + 'Dit is de bouw-VM waarop het image wordt gemaakt, geen examen-VM. first-boot.ps1 doet niets zolang dit bestand er is.' + $crlf + 'Prepare-Capture.ps1 haalt het weg vlak voor sysprep.' + $crlf + 'geschreven: ' + $stamp + $crlf
    $written = $true
    try { [void] (& $P['WriteMarker'] $markerPath $text) } catch { $written = $false; Add-Line ('FOUT: de markering schrijven mislukte: ' + [string] $_.Exception.Message) }
    if ($written -and -not [bool] (& $P['MarkerExists'] $markerPath)) { $written = $false }
    if (-not $written) { return [pscustomobject]@{ Ok = $false; Reason = 'marker-write-failed' } }
    Add-Line ('OK: de markering staat er (first-boot.ps1 doet niets op deze VM tot Prepare-Capture.ps1 haar weghaalt): ' + $markerPath)
    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Invoke-Capture {
    param([hashtable] $P)

    $mode = 'PLAN'
    if ($Apply) { $mode = 'UITVOEREN' }
    if ($Lab) {
        Add-Line ('RISE capture-laboratorium (' + $mode + ', strategie ' + $Strategy + ')')
        Add-Line 'LAB: alleen voor een weggegooide VM; de RISE-controles zijn overgeslagen en resten van een eerdere poging worden getolereerd'
        if ($Strategy -eq 'System') { Add-Line 'ONDERSTEUND: nee (Learn: Sysprep onder SYSTEM niet ondersteund; alleen om te meten)' }
        if ($Strategy -eq 'TaskS4U') { Add-Line 'STRATEGIE TaskS4U: een taak als het tijdelijke account met logontype S4U; het wachtwoord gaat bij het registreren mee en wordt niet bewaard' }
        if ($Strategy -eq 'StartProcess') { Add-Line 'STRATEGIE StartProcess: zonder taak; LogonUser (BATCH), LoadUserProfile en CreateProcessAsUser als het tijdelijke account, vanuit deze sessie (geen Start-Process -Credential: dat kan niet als SYSTEM)' }
        if ($Strategy -eq 'TaskBuiltinAdmin') { Add-Line 'STRATEGIE TaskBuiltinAdmin: een taak als het ingebouwde beheerdersaccount (RID 500, gevonden op de SID), logontype Password; het account blijft staan' }
        if ($Strategy -eq 'StartProcessBuiltinAdmin') { Add-Line 'STRATEGIE StartProcessBuiltinAdmin: zonder taak; LogonUser (BATCH), LoadUserProfile en CreateProcessAsUser als het ingebouwde beheerdersaccount (RID 500); het account blijft staan' }
    }
    else {
        Add-Line ('RISE capture-voorbereiding (' + $mode + ', strategie ' + $Strategy + ')')
        if ($Strategy -eq 'TaskS4U') { Add-Line 'STRATEGIE TaskS4U: een taak als het tijdelijke account met logontype S4U; het wachtwoord gaat bij het registreren mee en wordt niet bewaard' }
        if ($Strategy -eq 'StartProcess') { Add-Line 'STRATEGIE StartProcess: zonder taak; LogonUser (BATCH, anders INTERACTIVE), LoadUserProfile en CreateProcessAsUser als het tijdelijke account, vanuit deze sessie' }
    }
    $command = & $P['GetSysprepCommand']
    $sysprepPath = [string] $command.Path
    $markerPath = Get-MarkerPath
    $systemTask = ($Lab -and $Strategy -eq 'System')
    $processKind = ($script:ProcessStrategies -contains $Strategy)
    $builtinKind = ($Lab -and ($script:BuiltinStrategies -contains $Strategy))
    $traceLogs = ($Lab -or $TaskEventLog)
    $script:LaunchKind = 'task'
    if ($processKind) { $script:LaunchKind = 'process' }
    $script:LogonUsers = @($AccountName)
    if ($systemTask) { $script:LogonUsers = @() }
    # Na een herstart: eerst afwachten tot de taak RISE First Boot (die bij het opstarten start) voorbij is, voor de controles ernaar kijken.
    if ($Apply) { Wait-ForBootSettled -P $P -SkipUptime:$Lab }
    # Het laboratorium: een sysprep van een eerdere poging stoppen, anders weigert de controle sysprep.
    if ($Lab) { Stop-LabSysprep -P $P }
    Invoke-CaptureCheck -P $P -SysprepPath $sysprepPath
    $failedChecks = @($script:Checks | Where-Object { -not $_.Ok })
    $reason = ''
    if ($failedChecks.Count -gt 0) { $reason = [string] $failedChecks[0].Code }
    # Wat er openstaat, zodat de volgende run de oorzaak laat zien: alleen als een herstart of servicing de controle laat falen.
    if (@($failedChecks | Where-Object { $_.Name -eq 'geen-herstart-nodig' -or $_.Name -eq 'geen-openstaande-servicing' }).Count -gt 0) {
        Write-RebootDiagnosis -Evidence (Get-RebootEvidence -P $P)
    }

    $targets = Get-CleanupTarget
    $account = $env:COMPUTERNAME + '\' + $AccountName
    $limitText = [string] $script:TimeoutSeconds + ' seconden'
    if (($script:TimeoutSeconds % 60) -eq 0) { $limitText = [string] ($script:TimeoutSeconds / 60) + ' minuten' }
    $limitMinutes = [int] [Math]::Ceiling($script:TimeoutSeconds / 60.0) + 10

    if (-not $Apply) {
        foreach ($name in $script:ServiceNames) {
            $service = & $P['GetService'] $name
            if ([bool] $service.Exists) { Add-Line ('PLAN: dienst ' + $name + ' stoppen (nu ' + [string] $service.Status + ')') } else { Add-Line ('AFWEZIG: dienst ' + $name) }
        }
        $storeNow = & $P['GetRegistryValue'] $script:StoreKey 'AutoDownload'
        $storeText = 'afwezig'
        if ($null -ne $storeNow) { $storeText = [string] $storeNow }
        Add-Line ('PLAN: Store-autoupdate uitzetten: HKLM\SOFTWARE\Policies\Microsoft\WindowsStore AutoDownload = 2 (nu ' + $storeText + ')')
        Add-Line 'PLAN: WinHTTP-proxy terugzetten: netsh.exe winhttp reset proxy'
        foreach ($target in $targets) {
            $count = Clear-Directory -Path $target.Path -KeepFile $script:OwnPath -CountOnly $true
            if ($count.Present) { Add-Line ('PLAN: ' + $target.Label + ': ' + $count.Removed + ' bestand(en) wissen, ' + $count.Kept + ' blijven (' + $target.Path + ')') }
        }
        $rdpNow = & $P['GetRegistryValue'] $script:RdpTcpKey $script:RdpCertificateValue
        $rdpText = 'ontbreekt'
        if ($null -ne $rdpNow) { $rdpText = 'aanwezig' }
        Add-Line ('PLAN: de waarde ' + $script:RdpCertificateValue + ' onder ' + $script:RdpTcpKey + ' verwijderen als ze bestaat (nu ' + $rdpText + ')')
        if ($null -ne (& $P['GetTask'] $TaskName)) { Add-Line ('PLAN: een oude taak ' + $TaskName + ' wordt eerst verwijderd') }
        if ($null -ne (& $P['GetAccount'] $AccountName)) { Add-Line ('PLAN: een oud account ' + $AccountName + ' wordt eerst verwijderd') }
        $bootText = 'onbekend'
        try {
            $boot = & $P['GetBootTime']
            if ($null -ne $boot) { $bootText = [string] [int] (((& $P['Now']) - ([DateTimeOffset] $boot)).TotalSeconds) }
        }
        catch { $bootText = 'onbekend' }
        Add-Line ('PLAN: wachten tot de VM ' + $script:BootSettleSeconds + ' seconden draait, zodat de taak RISE First Boot (start 30 seconden na het opstarten) niet meer kan beginnen (nu ' + $bootText + ' seconden)')
        Add-Line ('PLAN: account ' + $AccountName + ' maken (lid van Administrators, willekeurig wachtwoord van ' + $script:PasswordLength + ' tekens, nergens getoond)')
        $planLogon = $TaskLogonType
        if ($Strategy -eq 'TaskS4U') { $planLogon = 'S4U' }
        if ($processKind) {
            Add-Line 'PLAN: de native hulpklasse compileren voor LogonUser en CreateProcessAsUser (de controle native-hulpklasse doet dat alleen met -Apply)'
            Add-Line ('PLAN: zonder taak: sysprep starten als dat account met LogonUser (BATCH, anders INTERACTIVE), LoadUserProfile en CreateProcessAsUser met een lege lpDesktop: ' + $sysprepPath + ' ' + [string] $command.Arguments)
        }
        else {
            Add-Line ('PLAN: taak ' + $TaskName + ' registreren als dat account met de hoogste rechten en logontype ' + $planLogon + ': ' + $sysprepPath + ' ' + [string] $command.Arguments)
            foreach ($line in (New-SysprepTaskXml -Account $account -SysprepPath $sysprepPath -Arguments ([string] $command.Arguments) -LogonType $planLogon -TimeLimitMinutes $limitMinutes)) { Add-Line ('XML: ' + $line) }
        }
        $markerNow = 'afwezig'
        if ([bool] (& $P['MarkerExists'] $markerPath)) { $markerNow = 'aanwezig' }
        if ($processKind) {
            Add-Line ('PLAN: als laatste actie voor het proces start de markering verwijderen (nu ' + $markerNow + '): ' + $markerPath)
            Add-Line ('PLAN: het proces starten en wachten tot ImageState ' + $script:TargetImageState + ' is en tot het proces is geeindigd met resultaat 0 (hoogstens ' + $limitText + ')')
            Add-Line ('PLAN: draait er na ' + $script:StartGraceLimit + ' seconden geen sysprep en is er geen setupact.log of setuperr.log: sysprep-not-started')
        }
        else {
            Add-Line ('PLAN: als laatste actie voor de taak start de markering verwijderen (nu ' + $markerNow + '): ' + $markerPath)
            Add-Line ('PLAN: taak starten en wachten tot ImageState ' + $script:TargetImageState + ' is en tot taak en sysprep zijn geeindigd (hoogstens ' + $limitText + ')')
            Add-Line ('PLAN: staat de taak na ' + $script:StartGraceLimit + ' seconden nog op Queued, of draait er dan geen sysprep en is er geen setupact.log of setuperr.log: sysprep-not-started')
        }
        if ($TaskEventLog) { Add-Line ('PLAN: voor de taak wordt geregistreerd staan ' + $script:TaskEventLogName + ' en de controle op aanmelden (auditpol, Logon) tijdelijk aan; ze gaan in een finally terug') }
        Add-Line ('PLAN: tijdens het wachten elke ' + $script:StatusSeconds + ' seconden een statusregel WACHT, ook in het statusbestand (alleen SYSTEM en Administrators; weg bij een geslaagde capture): ' + (Get-StatusPath))
        if ($processKind) { Add-Line 'PLAN: het proces sluiten (token, handvatten, UnloadUserProfile), dan account en profiel opruimen (een profiel dat blijft staan is een waarschuwing) en ImageState nalezen; de VM wordt niet afgesloten en niet herstart' }
        else { Add-Line 'PLAN: taak, account en profiel opruimen (een profiel dat blijft staan is een waarschuwing) en ImageState nalezen; de VM wordt niet afgesloten en niet herstart' }
        Add-Line 'RISE capture-voorbereiding (PLAN): er is niets gewijzigd.'
        return [pscustomobject]@{ Ok = ($reason -eq ''); Reason = $reason; State = '' }
    }

    if ($reason -ne '') {
        Add-Line ('Gestopt: er is niets gewijzigd (' + $reason + ')')
        return [pscustomobject]@{ Ok = $false; Reason = $reason; State = '' }
    }

    $failure = ''
    $cleanup = @()
    $showLog = $false
    $diag = @()
    $logonDiag = @()
    $labScriptWritten = $false
    $waited = $false
    $launched = $false
    $logState = $null
    $tempSecret = $null
    $launchAccount = ''
    $probeLines = @()
    $startReport = @()
    $waitReport = @()
    try {
        $leftover = Remove-TempAccount -P $P
        if ($leftover.Count -gt 0) { throw [string] $leftover[0] }

        foreach ($name in $script:ServiceNames) {
            $service = & $P['GetService'] $name
            if (-not [bool] $service.Exists) { Add-Line ('AFWEZIG: dienst ' + $name); continue }
            if ([string] $service.Status -ne 'Stopped') {
                try { [void] (& $P['StopService'] $name) } catch { throw ('service-stop-' + $name) }
                $after = & $P['GetService'] $name
                if ([string] $after.Status -ne 'Stopped') { throw ('service-stop-' + $name) }
            }
            Add-Line ('OK: dienst ' + $name + ' staat stil')
        }

        try { [void] (& $P['SetRegistryValue'] $script:StoreKey 'AutoDownload' 2) } catch { throw 'store-policy-failed' }
        if ([string] (& $P['GetRegistryValue'] $script:StoreKey 'AutoDownload') -ne '2') { throw 'store-policy-failed' }
        Add-Line 'OK: Store-autoupdate staat uit (AutoDownload = 2)'

        try { [void] (& $P['ResetWinHttpProxy']) } catch { throw 'winhttp-reset-failed' }
        Add-Line 'OK: WinHTTP-proxy teruggezet'

        foreach ($target in $targets) {
            $done = Clear-Directory -Path $target.Path -KeepFile $script:OwnPath -CountOnly $false
            if (-not $done.Present) { continue }
            Add-Line ('OK: ' + $target.Label + ': ' + $done.Removed + ' gewist, ' + $done.Busy + ' in gebruik, ' + $done.Kept + ' blijven (' + $target.Path + ')')
            if ($target.Fatal -and $done.Busy -gt 0) { throw 'cleanup-panther' }
        }

        # Het logboek van de Taakplanner en de controle op aanmelden aan (alleen het laboratorium en -TaskEventLog), VOOR er een account en een taak zijn: dan staat
        # er ook iets in de logboeken over het registreren en de eerste aanmelding. Het gaat in de finally terug naar de oorspronkelijke stand.
        if ($traceLogs) { $logState = Enable-DiagLogging -P $P }

        # De strategie System heeft geen account en dus geen wachtwoord.
        $tempSecret = $null
        if (-not $systemTask) {
            $tempSecret = New-RandomPassword
            [void] $script:Secrets.Add($tempSecret)
        }

        # Vlak voor sysprep: de zelfgetekende RDP-certificaatverwijzing weg (Learn: Prepare a Windows VHD to upload to Azure), alleen als ze bestaat.
        if ($null -ne (& $P['GetRegistryValue'] $script:RdpTcpKey $script:RdpCertificateValue)) {
            try { [void] (& $P['RemoveRegistryValue'] $script:RdpTcpKey $script:RdpCertificateValue) } catch { throw 'rdp-certificate-failed' }
            if ($null -ne (& $P['GetRegistryValue'] $script:RdpTcpKey $script:RdpCertificateValue)) { throw 'rdp-certificate-failed' }
            Add-Line ('OK: de waarde ' + $script:RdpCertificateValue + ' onder RDP-Tcp is verwijderd')
        }
        else {
            Add-Line ('OK: de waarde ' + $script:RdpCertificateValue + ' onder RDP-Tcp bestond niet')
        }

        # Het account waarvan de taak of het proces draait: het tijdelijke account (nieuw), het ingebouwde beheerdersaccount (RID 500, op de SID gevonden, met een nieuw
        # wachtwoord en zo nodig ingeschakeld; het blijft staan) of niemand (System).
        $launchName = $AccountName
        if ($systemTask) {
            Add-Line 'OK: er is geen account nodig: de taak draait als SYSTEM'
        }
        elseif ($builtinKind) {
            $builtin = $null
            try { $builtin = & $P['GetBuiltinAdmin'] } catch { throw 'builtin-admin-failed' }
            if ($null -eq $builtin) { throw 'builtin-admin-missing' }
            $launchName = [string] $builtin.Name
            $script:LogonUsers = @($launchName)
            $builtinWasEnabled = [bool] $builtin.Enabled
            try {
                [void] (& $P['SetAccountPassword'] $launchName $tempSecret)
                if (-not $builtinWasEnabled) { [void] (& $P['EnableAccount'] $launchName) }
            }
            catch { throw 'builtin-admin-failed' }
            Add-Line ('OK: het ingebouwde beheerdersaccount (RID 500) is ' + $launchName + ' (was ingeschakeld: ' + (Get-YesNo $builtinWasEnabled) + '); nieuw willekeurig wachtwoord gezet, niet getoond; het account blijft staan')
        }
        else {
            try { [void] (& $P['CreateAccount'] $AccountName $tempSecret) } catch { throw 'account-create-failed' }
            Add-Line ('OK: account ' + $AccountName + ' gemaakt (Administrators); het wachtwoord wordt niet getoond')
        }
        $launchAccount = $env:COMPUTERNAME + '\' + $launchName

        # De LOGONPROBE (alleen het laboratorium): LogonUser voor het account van de run met BATCH, INTERACTIVE en NETWORK, voor er een taak of een proces is. Zo is te zien
        # of Windows de aanmelding weigert (met welke foutcode) of dat de Taakplanner niets start terwijl LogonUser wel slaagt. De regels komen bij de resultaatregel te staan
        # (zie onder): de uitvoer wordt bij de grens van Run Command vooraan ingekort. Capture doet de proef alleen bij een mislukking.
        if ($Lab) {
            if ($systemTask) { $probeLines = @('LOGONPROBE: geen account (de taak draait als SYSTEM)') }
            else { $probeLines = Get-LogonProbeLine -P $P -Account $launchAccount -Secret $tempSecret }
        }

        # Wat de taak start: sysprep zelf (Account en System) of, bij AccountXaml van het laboratorium, het meetscript dat daarna sysprep start.
        $taskCommand = $sysprepPath
        $taskArguments = [string] $command.Arguments
        $taskDirectory = ''
        $taskUser = $launchAccount
        $registerAccount = $launchAccount
        $registerLogon = $TaskLogonType
        if ($Strategy -eq 'TaskS4U') { $registerLogon = 'S4U' }
        if ($Lab -and $Strategy -eq 'TaskBuiltinAdmin') { $registerLogon = 'Password' }
        if ($Lab -and $Strategy -eq 'AccountXaml') {
            $labScriptText = New-LabScript -SysprepPath $sysprepPath -SysprepArguments $taskArguments -LogPath (Get-LabLogPath) -SystemAppsRoot (Join-Path $WindowsDirectory 'SystemApps')
            try { [void] (& $P['WriteTextFile'] (Get-LabScriptPath) $labScriptText) } catch { throw 'lab-script-failed' }
            $labScriptWritten = $true
            $labScriptArgument = Get-LabScriptPath
            if ($labScriptArgument -match '\s') { $labScriptArgument = '"' + $labScriptArgument + '"' }
            $taskCommand = Join-Path $WindowsDirectory 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $taskArguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + $labScriptArgument
            $taskDirectory = [System.IO.Path]::GetDirectoryName($sysprepPath)
            Add-Line ('OK: het meetscript staat er en de taak start dat in plaats van sysprep: ' + (Get-LabScriptPath))
        }
        if ($systemTask) {
            $taskUser = $script:SystemSid
            $registerAccount = $script:SystemAccount
            $registerLogon = 'ServiceAccount'
        }

        # Vanaf hier is er iets om te verklaren als het misgaat: de aanmeldingsdiagnose (de taak, het account) wordt dan verzameld voor de opruiming.
        $launched = $true
        if ($processKind) {
            # Zonder taak: het proces als het andere account, met LogonUser, LoadUserProfile en CreateProcessAsUser (zie RiseNative.Launch; geen Start-Process -Credential, dat kan niet als
            # SYSTEM). De fout van Windows staat volledig in de uitvoer, met de Win32-foutcode. De foutmelding en de aantekeningen (welk logontype, het token, het profiel, poging 1 en 2)
            # komen bij de resultaatregel te staan ($startReport): daar blijven ze staan als de uitvoer vooraan wordt ingekort.
            # De gewone Capture haalt de markering van de bouw-VM als laatste weg voor het proces start (zoals bij de taak: na het registreren en voor het starten). Het laboratorium heeft geen markering.
            if (-not $Lab) { Remove-BuildMarker -P $P -MarkerPath $markerPath }
            $workingDirectory = [System.IO.Path]::GetDirectoryName($sysprepPath)
            $startMark = $script:Lines.Count
            try { [void] (& $P['StartProcessAs'] $sysprepPath $taskArguments $launchAccount $tempSecret $workingDirectory) }
            catch {
                Add-Line ('FOUT: het proces als ' + $launchAccount + ' starten (LogonUser en CreateProcessAsUser) mislukte, de volledige tekst:')
                Add-LongText -Prefix 'STARTFOUT: ' -Text (Get-FullExceptionText $_)
                Write-StartNote -P $P
                $startReport = Remove-LinesFrom -From $startMark
                throw 'process-start-failed'
            }
            Add-Line ('OK: sysprep gestart met LogonUser en CreateProcessAsUser als ' + $launchAccount + ' (werkmap ' + $workingDirectory + '): ' + $sysprepPath + ' ' + $taskArguments)
            $noteMark = $script:Lines.Count
            Write-StartNote -P $P
            $startReport = Remove-LinesFrom -From $noteMark
        }
        else {
            $xml = (New-SysprepTaskXml -Account $taskUser -SysprepPath $taskCommand -Arguments $taskArguments -LogonType $registerLogon -WorkingDirectory $taskDirectory -TimeLimitMinutes $limitMinutes) -join "`r`n"
            try { [void] (& $P['RegisterTask'] $TaskName $xml $registerAccount $tempSecret $registerLogon) } catch { throw 'task-register-failed' }
            if ($null -eq (& $P['GetTask'] $TaskName)) { throw 'task-register-failed' }
            Add-Line ('OK: taak ' + $TaskName + ' geregistreerd als ' + $registerAccount + ' (logontype ' + $registerLogon + ')')

            # Als laatste voor de start van sysprep: de markering van de bouw-VM weg. De VM draait dan minstens 120 seconden, dus de taak RISE First
            # Boot is al gestart en weer gestopt en kan niet meer beginnen nadat de markering weg is. Faalt dit, dan start sysprep niet en blijft
            # de markering staan. Het laboratorium heeft geen markering.
            if (-not $Lab) { Remove-BuildMarker -P $P -MarkerPath $markerPath }

            try { [void] (& $P['StartTask'] $TaskName) } catch { throw 'task-start-failed' }
            Add-Line ('OK: taak gestart: ' + $taskCommand + ' ' + $taskArguments)
        }

        $waited = $true
        $waitMark = $script:Lines.Count
        $outcome = Wait-ForSysprep -P $P
        # De reden waarom het wachten stopte (de regels SYSPREP:) komt bij de resultaatregel te staan: de uitvoer wordt bij de grens van Run Command vooraan ingekort.
        if ($outcome -ne '') { $waitReport = Remove-LinesFrom -From $waitMark -Prefix 'SYSPREP:' }
        # De aanmelding wordt nu verzameld, VOOR de opruiming (daarna zijn de taak en het tijdelijke account weg): het laboratorium altijd, Capture bij een mislukking. In Capture
        # draait de LOGONPROBE dan ook nu (het account en het wachtwoord bestaan nog); in het laboratorium is ze bij het begin al gedaan.
        if ($outcome -ne '' -or $Lab) {
            if (-not $Lab -and $probeLines.Count -eq 0 -and -not $systemTask -and $outcome -ne 'sysprep-still-running') { $probeLines = Get-LogonProbeLine -P $P -Account $launchAccount -Secret $tempSecret }
            $logonDiag = Get-LogonDiagSafe -P $P -WithSessions:($Lab -and $outcome -eq '')
        }
        if ($outcome -ne '') {
            if ($outcome -eq 'sysprep-failed' -or $outcome -eq 'sysprep-timeout') { $showLog = $true }
            # De diagnose wordt nu verzameld, VOOR de opruiming: daarna zijn het proces, de sessies en het profiel van het tijdelijke account weg.
            $diag = Get-SysprepDiagSafe -P $P
            throw $outcome
        }
        if ($processKind) { Add-Line ('OK: ImageState is ' + $script:TargetImageState + ' en het proces en sysprep zijn geeindigd met resultaat 0') }
        else { Add-Line ('OK: ImageState is ' + $script:TargetImageState + ' en de taak en sysprep zijn geeindigd met resultaat 0') }
    }
    catch {
        $message = [string] $_.Exception.Message
        if ($message -cmatch '^[a-z0-9-]{1,48}$') {
            $failure = $message
        }
        else {
            $failure = 'unexpected-error'
            Add-Line ('FOUT: ' + $message)
        }
        # Een mislukking na het begin van het registreren of starten, buiten de wachtlus (registreren, starten, het proces starten): ook daarvan de aanmelding.
        if ($launched -and $logonDiag.Count -eq 0) {
            if (-not $Lab -and $probeLines.Count -eq 0 -and -not $systemTask) { $probeLines = Get-LogonProbeLine -P $P -Account $launchAccount -Secret $tempSecret }
            $logonDiag = Get-LogonDiagSafe -P $P
        }
    }
    finally {
        # Draait sysprep nog, dan blijft alles staan: de taak stoppen of het account verwijderen midden in sysprep kan de VM breken.
        if ($failure -eq 'sysprep-still-running') {
            if ($processKind) { Add-Line ('WAARSCHUWING: het gestarte sysprep-proces en het account ' + $AccountName + ' blijven staan; leg deze VM niet vast') }
            else { Add-Line ('WAARSCHUWING: de taak ' + $TaskName + ' en het account ' + $AccountName + ' blijven staan; leg deze VM niet vast') }
        }
        else {
            if ($processKind) {
                Stop-StartedProcess -P $P
                $closeMark = $script:Lines.Count
                Close-StartedProcess -P $P
                # Eerst toewijzen: @(Remove-LinesFrom ...) zou de regels als een element toevoegen, dat daarna als een regel in de uitvoer komt.
                $closing = Remove-LinesFrom -From $closeMark
                $startReport = @($startReport) + @($closing)
            }
            $cleanup = Remove-TempAccount -P $P
            if ($labScriptWritten) {
                try {
                    [void] (& $P['RemoveFile'] (Get-LabScriptPath))
                    Add-Line ('OK: het meetscript is verwijderd: ' + (Get-LabScriptPath))
                }
                catch { Add-Line ('WAARSCHUWING: het meetscript verwijderen mislukte: ' + (Get-LabScriptPath)) }
            }
        }
        Restore-DiagLogging -P $P -State $logState
    }
    # Bij een mislukking na het starten van de taak staat het statusbestand er nog: de fase Diagnose (deel 1) toont het.
    if ($failure -ne '' -and $waited) { Add-Line ('STATUSBESTAND: ' + (Get-StatusPath) + ' (blijft staan; de fase Diagnose deel 1 toont het)') }
    # De uitvoer wordt zo nodig vooraan ingekort: wat het belangrijkst is, staat achteraan. Eerst het logboek van het meetscript (laboratorium), dan de diagnose
    # van de wachttijd en van de aanmelding (verzameld voor de opruiming) en als laatste de logboeken van sysprep, vlak voor de resultaatregel. Bij een timeout
    # liep sysprep, dus werkte de aanmelding: dan staan de processen achteraan en de aanmelding ervoor; anders staat de aanmelding achteraan.
    if ($failure -ne '' -and $Lab -and $Strategy -eq 'AccountXaml') { Write-LabLogTail }
    if ($failure -eq 'sysprep-timeout') {
        Write-SysprepDiag -Lines $logonDiag
        Write-SysprepDiag -Lines $diag
    }
    else {
        Write-SysprepDiag -Lines $diag
        Write-SysprepDiag -Lines $logonDiag
    }
    # De reden van het stoppen van de wachtlus, de LOGONPROBE en het starten van het proces (strategieen StartProcess en StartProcessBuiltinAdmin): de regels staan bij de resultaatregel,
    # het laatste van wat de run te melden heeft; de proef (waar aanmelden mislukt) eerst en dan de aantekeningen van het starten.
    foreach ($waitLine in @($waitReport)) { [void] $script:Lines.Add([string] $waitLine) }
    foreach ($probeLine in @($probeLines)) { Add-Line ([string] $probeLine) -MaxLength 230 }
    foreach ($startLine in @($startReport)) { [void] $script:Lines.Add([string] $startLine) }
    if ($showLog) { Write-SysprepLog }
    if ($failure -eq '' -and $cleanup.Count -gt 0) { $failure = [string] $cleanup[0] }
    if ($failure -eq '') { $failure = Test-CaptureFinalState -P $P }
    # Het statusbestand gaat weg bij een geslaagde capture (in het laboratorium blijft het: de VM wordt weggegooid en de tijden zijn het resultaat).
    if ($failure -eq '' -and -not $Lab) {
        try { [void] (& $P['RemoveFile'] (Get-StatusPath)) } catch { Add-Line ('WAARSCHUWING: het statusbestand verwijderen mislukte: ' + (Get-StatusPath)) }
    }
    if ($failure -ne '') { return [pscustomobject]@{ Ok = $false; Reason = $failure; State = '' } }
    return [pscustomobject]@{ Ok = $true; Reason = ''; State = $script:TargetImageState }
}

$exitCode = 0
$final = ''
# De strategie in de resultaatregel: in het laboratorium met "lab":true, in de gewone fase Capture zonder (de gebruikte strategie, ook de standaard Account). De fases Mark en Diagnose
# hebben geen strategie. $Strategy komt uit een ValidateSet: alleen ASCII-namen, maar de hoofdletters kunnen afwijken; hier de vaste schrijfwijze.
$canonicalStrategy = @($script:AllStrategies | Where-Object { $_ -ieq $Strategy })
if ($canonicalStrategy.Count -eq 1) { $Strategy = [string] $canonicalStrategy[0] }
$labText = ''
if ($Lab) { $labText = ',"strategy":"' + $Strategy + '","lab":true' }
elseif ($Phase -eq 'Capture') { $labText = ',"strategy":"' + $Strategy + '"' }
try {
    # Het laboratorium is gevaarlijk en weigert eerst: alleen met de fase Capture, met -Apply en met de schakelaar -WeggegooideVm. Zonder -Lab is -Strategy er alleen voor de
    # productieset (Account, TaskS4U en StartProcess) van de fase Capture; elke andere combinatie is een vergissing en wordt nooit stilzwijgend genegeerd. De fase Diagnose
    # heeft een deel nodig.
    if ($Lab -and $Phase -ne 'Capture') { throw 'lab-needs-capture-phase' }
    if ($Lab -and -not $Apply) { throw 'lab-needs-apply' }
    if ($Lab -and -not $WeggegooideVm) { throw 'lab-needs-disposable-vm' }
    if (-not $Lab -and $PSBoundParameters.ContainsKey('Strategy')) {
        if ($script:ProductionStrategies -notcontains $Strategy) { throw 'strategy-needs-lab' }
        if ($Phase -ne 'Capture') { throw 'strategy-needs-capture-phase' }
    }
    if ($Phase -eq 'Diagnose' -and -not $PSBoundParameters.ContainsKey('Part')) { throw 'part-required' }
    if ($TaskEventLog -and $Phase -ne 'Capture') { throw 'task-event-log-needs-capture' }
    $script:TimeoutSeconds = $SysprepTimeoutSeconds
    $script:StartGraceLimit = $StartGraceSeconds
    if ($TaskName -cnotmatch '^RISE [A-Za-z0-9 ._-]{1,59}$' -or $TaskName -eq $script:FirstBootTaskName) { throw 'invalid-task-name' }
    if ($AccountName -cnotmatch '^rise-[a-z0-9-]{1,14}$') { throw 'invalid-account-name' }
    if (-not $WindowsDirectory) { $WindowsDirectory = $env:WINDIR }
    if (-not $WindowsDirectory) { $WindowsDirectory = 'C:\Windows' }
    $systemDrive = $env:SystemDrive
    if (-not $systemDrive) { $systemDrive = 'C:' }
    if (-not $PackagesRoot) { $PackagesRoot = $systemDrive + '\Packages' }
    if (-not $PSBoundParameters.ContainsKey('TempDirectory')) {
        $TempDirectory = @((Join-Path $WindowsDirectory 'Temp'), (Join-Path $WindowsDirectory 'System32\config\systemprofile\AppData\Local\Temp'), [System.IO.Path]::GetTempPath())
    }
    if ((Split-Path -Leaf $Root.TrimEnd('\')) -ne 'RISE') { throw 'invalid-root' }
    if ((Split-Path -Leaf $StagingRoot.TrimEnd('\')) -ne 'RISE-build') { throw 'invalid-staging-root' }
    $seen = @{}
    $directories = New-Object System.Collections.Generic.List[string]
    foreach ($directory in $TempDirectory) {
        $normalized = ([string] $directory).TrimEnd('\')
        if ($normalized.Length -le 3 -or $normalized -ieq $WindowsDirectory.TrimEnd('\') -or $normalized -ieq $Root.TrimEnd('\')) { throw 'invalid-temp-directory' }
        if (-not $seen.ContainsKey($normalized.ToLowerInvariant())) {
            $seen[$normalized.ToLowerInvariant()] = $true
            [void] $directories.Add($normalized)
        }
    }
    $TempDirectory = $directories.ToArray()

    $provider = New-DefaultProvider
    if ($null -ne $Providers) {
        foreach ($key in @($Providers.Keys)) {
            if (-not $provider.ContainsKey($key)) { throw 'provider-unknown' }
            $provider[$key] = $Providers[$key]
        }
    }

    # Een functie die per ongeluk iets naar de pijplijn schrijft, mag het resultaat niet vervuilen: het laatste object telt.
    $planText = ''
    if (-not $Apply) { $planText = ',"plan":true' }
    if ($Phase -eq 'Mark') {
        $markOutput = @(Invoke-Mark -P $provider)
        $result = $markOutput[$markOutput.Count - 1]
        if ($result.Ok -and $Apply) {
            $final = 'RISE-MARK {"ok":true,"marked":true}'
        }
        elseif ($result.Ok) {
            $final = 'RISE-MARK {"ok":true' + $planText + '}'
        }
        else {
            $final = 'RISE-MARK {"ok":false,"reason":"' + $result.Reason + '"' + $planText + '}'
            if ($Apply) { $exitCode = 1 }
        }
    }
    elseif ($Phase -eq 'Diagnose') {
        $diagnoseOutput = @(Invoke-Diagnose -P $provider)
        $result = $diagnoseOutput[$diagnoseOutput.Count - 1]
        $final = 'RISE-DIAGNOSE {"ok":true,"part":' + [string] [int] $Part + '}'
    }
    else {
        $captureOutput = @(Invoke-Capture -P $provider)
        $result = $captureOutput[$captureOutput.Count - 1]
        if ($result.Ok -and $Apply) {
            $final = 'RISE-CAPTURE {"ok":true,"state":"' + $result.State + '"' + $labText + '}'
        }
        elseif ($result.Ok) {
            $final = 'RISE-CAPTURE {"ok":true' + $planText + $labText + '}'
        }
        else {
            $final = 'RISE-CAPTURE {"ok":false,"reason":"' + $result.Reason + '"' + $planText + $labText + '}'
            if ($Apply) { $exitCode = 1 }
        }
    }
}
catch {
    $message = [string] $_.Exception.Message
    $code = 'unexpected-error'
    if ($message -cmatch '^[a-z0-9-]{1,48}$') { $code = $message } else { Add-Line ('FOUT: ' + $message) }
    $prefix = 'RISE-CAPTURE'
    if ($Phase -eq 'Mark') { $prefix = 'RISE-MARK' }
    if ($Phase -eq 'Diagnose') { $prefix = 'RISE-DIAGNOSE' }
    $final = $prefix + ' {"ok":false,"reason":"' + $code + '"' + $labText + '}'
    $exitCode = 1
}

Write-Report -Final $final
exit $exitCode
