# Add-AvdVendor.ps1 - haalt de installatiebestanden van de AVD-agent en de boot loader op de build-VM op, controleert ze en zet ze in C:\RISE\vendor.
# Windows PowerShell 5.1, alleen ASCII. Dit is de stap 'vendor' na de pakketten en voor 'policy' (image/build/post-pack-steps.json): de stap policy
# zet de bestanden op hash op de toegestane lijst en legt naam, versie en SHA-256 vast in manifest.json; register-host.ps1 installeert ze bij de registratie
# en controleert ze dan opnieuw (Test-RiseVendorMsi in RiseVm.psm1).
#
# Waar ze vandaan komen. image/policy/vendor/avd-installers.json (bron, datum en schema: image/schemas/avd-installers.schema.json) noemt de twee vaste adressen van
# Microsoft uit Learn ('Add session hosts to a host pool', tabblad 'Command line'): een go.microsoft.com/fwlink die naar het CDN van Microsoft omleidt en
# de laatste productieversie geeft. De build-VM heeft internet; de VM van een student niet.
#
# Wat het controleert (elke fout laat de stap falen en er komt niets in C:\RISE\vendor):
#   - de omleiding is https (hoogstens vijf omleidingen) en de grootte ligt tussen minBytes en maxBytes uit het gegevensbestand;
#   - de bestandsnaam na de omleiding past op fileNamePattern en noemt een versie;
#   - het bestand is een MSI (de kop van een OLE-bestand);
#   - Get-AuthenticodeSignature geeft Status Valid en de CN van het bladcertificaat is de uitgever uit het gegevensbestand (Microsoft Corporation);
#   - ProductName in de tabel Property van het MSI is gelijk aan product, en ProductVersion aan de versie in de bestandsnaam.
# Pas als beide bestanden kloppen, worden ze (met hun oorspronkelijke bestandsnaam) in C:\RISE\vendor gezet; een eerdere versie van dezelfde soort gaat weg.
#
# Zonder -Apply is dit een plan: het leest het gegevensbestand, controleert het en toont wat het zou doen; het gebruikt het netwerk niet en schrijft niets. Met -Apply
# schrijft het alleen tekst naar de uitvoer en eindigt met een regel RISE-AVDVENDOR met JSON ({"ok":true,"files":[...]} of {"ok":false,"reason":...}); afsluitcode 0 of 1.
# -Root verlegt C:\RISE, -BuildRoot C:\RISE-build, -DataPath het gegevensbestand (standaard <BuildRoot>\policy\vendor\avd-installers.json).
# Een netwerkfout of een fout van het CDN bij het ophalen wordt herhaald: hoogstens -DownloadAttempts pogingen per bestand (standaard 3) met -RetryDelaySeconds seconden ertussen
# (standaard 15). Een uitkomst die deterministisch is (geen https, te groot, te veel omleidingen, een tijdsoverschrijding van -TimeoutSeconds) en elke controle hierboven wordt niet herhaald.
# -Downloader, -SignatureReader en -PropertyReader zijn haken voor tests: ze vervangen het downloaden, Get-AuthenticodeSignature en het lezen van de tabel Property.
[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $Root = 'C:\RISE',
    [string] $BuildRoot = 'C:\RISE-build',
    [string] $DataPath,
    [ValidateRange(60, 3600)] [int] $TimeoutSeconds = 900,
    [ValidateRange(1, 5)] [int] $DownloadAttempts = 3,
    [ValidateRange(0, 120)] [int] $RetryDelaySeconds = 15,
    [scriptblock] $Downloader,
    [scriptblock] $SignatureReader,
    [scriptblock] $PropertyReader
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:ExitCode = 0
$script:ResultPrefix = 'RISE-AVDVENDOR '

function Write-Line {
    param([string] $Text)
    Write-Output $Text
}

# Een korte ASCII-tekst voor een melding: geen regeleinden en hoogstens Max tekens.
function ConvertTo-ShortText {
    param([AllowNull()][string] $Text, [int] $Max = 300)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = [regex]::Replace([regex]::Replace($Text, '[\r\n\t]+', ' '), '[^\x20-\x7e]', '?')
    $clean = [regex]::Replace($clean, '\s{2,}', ' ').Trim()
    if ($clean.Length -gt $Max) { $clean = $clean.Substring(0, $Max) }
    return $clean
}

# Een fout met een korte reden (kleine letters en streepjes) voor het resultaat en een zin voor de lezer.
function New-VendorFailure {
    param([string] $Reason, [string] $Message)
    $exception = New-Object System.Exception ($Reason + ': ' + $Message)
    $exception.Data['reason'] = $Reason
    return $exception
}

# --- Het gegevensbestand ------------------------------------------------------------------------------------------------

function Read-VendorData {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (New-VendorFailure -Reason 'data-missing' -Message ($Path + ' ontbreekt. De manifestregels van image/policy zetten het neer.')) }
    try { $data = [System.IO.File]::ReadAllText($Path) | ConvertFrom-Json }
    catch { throw (New-VendorFailure -Reason 'data-invalid' -Message ($Path + ' is geen geldige JSON.')) }
    if ($null -eq $data.PSObject.Properties['schemaVersion'] -or [int] $data.schemaVersion -ne 1) { throw (New-VendorFailure -Reason 'data-invalid' -Message 'schemaVersion 1 verwacht.') }
    $publisher = [string] $data.publisher
    if ($publisher -cnotmatch '^[A-Za-z0-9 .,&''()-]{1,80}$') { throw (New-VendorFailure -Reason 'data-invalid' -Message 'publisher ontbreekt of heeft vreemde tekens.') }
    $installers = @($data.installers)
    $ids = @($installers | ForEach-Object { [string] $_.id })
    if ($installers.Count -ne 2 -or ($ids -join ',') -cne 'agent,bootloader') { throw (New-VendorFailure -Reason 'data-invalid' -Message 'installers hoort precies agent en bootloader te hebben, in die volgorde.') }
    foreach ($item in $installers) {
        if ([string] $item.url -cnotmatch '^https://go\.microsoft\.com/fwlink/\?linkid=[0-9]{1,10}$') { throw (New-VendorFailure -Reason 'data-invalid' -Message ('de url van ' + [string] $item.id + ' is geen go.microsoft.com/fwlink.')) }
        if ([string]::IsNullOrWhiteSpace([string] $item.product)) { throw (New-VendorFailure -Reason 'data-invalid' -Message ('product van ' + [string] $item.id + ' ontbreekt.')) }
        $min = [int64] $item.minBytes
        $max = [int64] $item.maxBytes
        if ($min -lt 1000 -or $max -le $min) { throw (New-VendorFailure -Reason 'data-invalid' -Message ('minBytes en maxBytes van ' + [string] $item.id + ' kloppen niet.')) }
        try { $regex = New-Object System.Text.RegularExpressions.Regex([string] $item.fileNamePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase) }
        catch { throw (New-VendorFailure -Reason 'data-invalid' -Message ('fileNamePattern van ' + [string] $item.id + ' is geen geldige reguliere expressie.')) }
        if (@($regex.GetGroupNames()) -cnotcontains 'version') { throw (New-VendorFailure -Reason 'data-invalid' -Message ('fileNamePattern van ' + [string] $item.id + ' heeft geen groep version.')) }
    }
    return $data
}

# --- De haken (standaard: het echte netwerk, Get-AuthenticodeSignature en msi.dll) ----------------------------------------------

# Volgt hoogstens vijf omleidingen met https (zoals de PowerShell op Learn, maar zonder Invoke-WebRequest: die is in Windows PowerShell 5.1 met de voortgangsbalk minuten
# langzamer en geeft geen controle over de grootte). Schrijft het bestand naar OutFile en geeft de uiteindelijke URL, de bestandsnaam en de grootte.
function Invoke-VendorDownload {
    param([string] $Url, [string] $OutFile, [int64] $MaxBytes, [int] $Seconds)
    $deadline = [datetime]::UtcNow.AddSeconds($Seconds)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $current = New-Object System.Uri($Url)
    for ($hop = 0; $hop -le 5; $hop++) {
        if ($current.Scheme -ne 'https') { throw 'download-not-https' }
        $request = [System.Net.HttpWebRequest] [System.Net.WebRequest]::Create($current)
        $request.AllowAutoRedirect = $false
        $request.Method = 'GET'
        $request.UserAgent = 'RISE-image-build'
        $request.Timeout = 60000
        $request.ReadWriteTimeout = 60000
        $response = $request.GetResponse()
        try {
            $status = [int] $response.StatusCode
            if ($status -ge 300 -and $status -le 399) {
                $location = [string] $response.Headers['Location']
                if ([string]::IsNullOrEmpty($location)) { throw 'download-redirect-without-location' }
                $current = New-Object System.Uri($current, $location)
                continue
            }
            if ($status -ne 200) { throw ('download-status-' + $status) }
            if ($response.ContentLength -gt $MaxBytes) { throw 'download-too-large' }
            $source = $response.GetResponseStream()
            $target = New-Object System.IO.FileStream($OutFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $buffer = New-Object byte[] 81920
                [int64] $total = 0
                while ($true) {
                    $read = $source.Read($buffer, 0, $buffer.Length)
                    if ($read -le 0) { break }
                    $total += $read
                    if ($total -gt $MaxBytes) { throw 'download-too-large' }
                    if ([datetime]::UtcNow -gt $deadline) { throw 'download-timeout' }
                    $target.Write($buffer, 0, $read)
                }
            }
            finally {
                $target.Dispose()
                $source.Dispose()
            }
            return [pscustomobject]@{ FinalUrl = $current.AbsoluteUri; FileName = [System.IO.Path]::GetFileName($current.AbsolutePath); Bytes = $total }
        }
        finally {
            $response.Close()
        }
    }
    throw 'download-too-many-redirects'
}

function Get-VendorSignature {
    param([string] $Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    $subject = ''
    if ($null -ne $signature.SignerCertificate) { $subject = [string] $signature.SignerCertificate.Subject }
    return [pscustomobject]@{ Status = [string] $signature.Status; Subject = $subject; Message = [string] $signature.StatusMessage }
}

# Leest een eigenschap uit de tabel Property van een MSI met msi.dll (P/Invoke). Er is geen COM-object voor nodig (het COM-verbod van het basisbeleid) en het draait alleen
# op de build-VM. Geeft de waarde of een tekst die met 'error:' begint.
function Get-VendorMsiProperty {
    param([string] $Path, [string] $Name)
    if (-not ('RiseVendorMsi' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class RiseVendorMsi
{
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabase(string path, IntPtr persist, out IntPtr database);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenView(IntPtr database, string query, out IntPtr view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(IntPtr view, IntPtr record);
    [DllImport("msi.dll")] static extern uint MsiViewFetch(IntPtr view, out IntPtr record);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordGetString(IntPtr record, uint field, StringBuilder buffer, ref uint size);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(IntPtr handle);
    public static string Property(string path, string name)
    {
        IntPtr database; IntPtr view; IntPtr record;
        uint result = MsiOpenDatabase(path, IntPtr.Zero, out database);
        if (result != 0) { return "error:open:" + result; }
        try
        {
            result = MsiDatabaseOpenView(database, "SELECT `Value` FROM `Property` WHERE `Property`='" + name.Replace("'", "") + "'", out view);
            if (result != 0) { return "error:view:" + result; }
            try
            {
                result = MsiViewExecute(view, IntPtr.Zero);
                if (result != 0) { return "error:execute:" + result; }
                result = MsiViewFetch(view, out record);
                if (result != 0) { return "error:none"; }
                try
                {
                    StringBuilder buffer = new StringBuilder(512);
                    uint size = 512;
                    result = MsiRecordGetString(record, 1, buffer, ref size);
                    return result == 0 ? buffer.ToString() : "error:get:" + result;
                }
                finally { MsiCloseHandle(record); }
            }
            finally { MsiCloseHandle(view); }
        }
        finally { MsiCloseHandle(database); }
    }
}
'@
    }
    return [string] [RiseVendorMsi]::Property($Path, $Name)
}

# --- Een installatiebestand controleren -------------------------------------------------------------------------------------------

# De CN's uit de Subject van een certificaat ('CN=Microsoft Corporation, O=...'). Een waarde tussen aanhalingstekens (met een komma erin) blijft heel. Meestal is er een. De aanroeper
# zet er @() omheen (een lege uitkomst geeft niets terug); met een komma-omhulsel zou een lege lijst in een tweede lijst terechtkomen en Count 1 geven.
function Get-CommonName {
    param([string] $Subject)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($Subject, '(?:^|,\s*)CN=(?:"((?:[^"]|"")*)"|([^,]*))')) {
        if ($match.Groups[1].Success) { [void] $names.Add($match.Groups[1].Value.Replace('""', '"').Trim()) }
        else { [void] $names.Add($match.Groups[2].Value.Trim()) }
    }
    return $names.ToArray()
}

# Geeft een object met de uitkomst van alle controles van een gedownload bestand, of gooit een fout met een korte reden.
function Test-VendorDownload {
    param($Installer, $Download, [string] $Path, [string] $Publisher, [scriptblock] $Signature, [scriptblock] $Property)
    $id = [string] $Installer.id
    if ($null -eq $Download -or [string]::IsNullOrEmpty([string] $Download.FinalUrl) -or [string]::IsNullOrEmpty([string] $Download.FileName)) {
        throw (New-VendorFailure -Reason 'download-invalid' -Message ($id + ': het downloaden gaf geen uiteindelijke URL of bestandsnaam.'))
    }
    $final = $null
    try { $final = New-Object System.Uri([string] $Download.FinalUrl) } catch { $final = $null }
    if ($null -eq $final -or $final.Scheme -ne 'https' -or [string]::IsNullOrEmpty($final.Host)) { throw (New-VendorFailure -Reason 'download-not-https' -Message ($id + ': de uiteindelijke URL is geen https-adres.')) }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw (New-VendorFailure -Reason 'download-invalid' -Message ($id + ': het gedownloade bestand ontbreekt.')) }
    $length = (Get-Item -LiteralPath $Path).Length
    if ($length -lt [int64] $Installer.minBytes -or $length -gt [int64] $Installer.maxBytes) {
        throw (New-VendorFailure -Reason 'size-out-of-range' -Message ($id + ': ' + $length + ' bytes, verwacht tussen ' + [int64] $Installer.minBytes + ' en ' + [int64] $Installer.maxBytes + '.'))
    }
    $name = [string] $Download.FileName
    $regex = New-Object System.Text.RegularExpressions.Regex([string] $Installer.fileNamePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $nameMatch = $regex.Match($name)
    if (-not $nameMatch.Success -or $name -cnotmatch '^[A-Za-z0-9._-]{1,120}$') { throw (New-VendorFailure -Reason 'file-name-unexpected' -Message ($id + ': de bestandsnaam ' + (ConvertTo-ShortText -Text $name -Max 80) + ' past niet op het patroon.')) }
    $nameVersion = $nameMatch.Groups['version'].Value

    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $head = New-Object byte[] 8
        $count = $stream.Read($head, 0, 8)
    }
    finally { $stream.Dispose() }
    if ($count -ne 8 -or [BitConverter]::ToString($head) -cne 'D0-CF-11-E0-A1-B1-1A-E1') { throw (New-VendorFailure -Reason 'not-an-msi' -Message ($id + ': het bestand begint niet als een MSI (OLE-bestand).')) }

    # Let op: PowerShell kent hoofdletters in variabelennamen niet; de parameter $Signature en een lokale $signature zouden dezelfde variabele zijn.
    $certificate = $null
    try { $certificate = & $Signature $Path } catch { throw (New-VendorFailure -Reason 'signature-unreadable' -Message ($id + ': de handtekening is niet te lezen: ' + (ConvertTo-ShortText -Text ([string] $_.Exception.Message) -Max 120))) }
    if ($null -eq $certificate -or [string] $certificate.Status -cne 'Valid') {
        $status = ''
        $detail = ''
        if ($null -ne $certificate) { $status = [string] $certificate.Status; $detail = [string] $certificate.Message }
        throw (New-VendorFailure -Reason 'signature-invalid' -Message ($id + ': Get-AuthenticodeSignature geeft Status ' + (ConvertTo-ShortText -Text $status -Max 40) + ' (' + (ConvertTo-ShortText -Text $detail -Max 100) + ').'))
    }
    $commonNames = @(Get-CommonName -Subject ([string] $certificate.Subject))
    if ($commonNames.Count -ne 1 -or $commonNames[0] -cne $Publisher) { throw (New-VendorFailure -Reason 'publisher-mismatch' -Message ($id + ': de uitgever is ' + (ConvertTo-ShortText -Text ($commonNames -join ' | ') -Max 80) + ', verwacht ' + $Publisher + '.')) }

    $productName = [string] (& $Property $Path 'ProductName')
    if ($productName -cne [string] $Installer.product) { throw (New-VendorFailure -Reason 'product-mismatch' -Message ($id + ': ProductName is ' + (ConvertTo-ShortText -Text $productName -Max 80) + ', verwacht ' + [string] $Installer.product + '.')) }
    $productVersion = [string] (& $Property $Path 'ProductVersion')
    if ($productVersion -cne $nameVersion) { throw (New-VendorFailure -Reason 'version-mismatch' -Message ($id + ': ProductVersion is ' + (ConvertTo-ShortText -Text $productVersion -Max 40) + ', de bestandsnaam noemt ' + $nameVersion + '.')) }

    $sha = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    return [pscustomobject]@{ Id = $id; Name = $name; Version = $nameVersion; Product = $productName; Bytes = [int64] $length; Sha256 = $sha; FinalHost = $final.Host }
}

function Invoke-AddAvdVendor {
    $mode = 'plan'
    if ($Apply) { $mode = 'apply' }
    Write-Line ('Add-AvdVendor.ps1 (' + $mode + ')' + $(if (-not $Apply) { ': er wordt niets opgehaald of geschreven; met -Apply haalt dit script de MSI van de AVD-agent en de boot loader op.' } else { '' }))

    $rootFull = $Root.TrimEnd('\')
    $buildFull = $BuildRoot.TrimEnd('\')
    if (-not $DataPath) { $DataPath = Join-Path $buildFull 'policy\vendor\avd-installers.json' }
    $data = Read-VendorData -Path $DataPath
    $publisher = [string] $data.publisher
    $vendorDirectory = Join-Path $rootFull 'vendor'
    $work = Join-Path $buildFull 'work\vendor'
    Write-Line ('- gegevens: ' + $DataPath + ' (bron: ' + (ConvertTo-ShortText -Text ([string] $data.source) -Max 90) + '; gelezen op ' + [string] $data.readOn + ')')
    Write-Line ('- uitgever: ' + $publisher + '; doelmap: ' + $vendorDirectory)
    foreach ($item in @($data.installers)) {
        Write-Line ('- ' + [string] $item.id + ': ' + [string] $item.url + ' -> product "' + [string] $item.product + '", ' + [int64] $item.minBytes + ' tot ' + [int64] $item.maxBytes + ' bytes')
    }
    if (-not $Apply) {
        foreach ($item in @($data.installers)) { Write-Line ('PLAN: ' + [string] $item.id + ' ophalen (hoogstens vijf omleidingen, alleen https), naar ' + $work + ' schrijven en controleren: grootte, bestandsnaam, MSI-kop, handtekening (Valid, ' + $publisher + ') en ProductName en ProductVersion.') }
        Write-Line ('PLAN: pas als beide kloppen naar ' + $vendorDirectory + ' zetten (een eerdere versie van dezelfde soort gaat weg). Er is niets opgehaald of geschreven.')
        Write-Line ($script:ResultPrefix + '{"ok":true,"plan":true}')
        return
    }

    # PowerShell kent geen hoofdletters in variabelennamen: de lokale namen verschillen daarom van de parameters.
    $fetch = $Downloader
    if ($null -eq $fetch) { $fetch = { param($Url, $OutFile, $MaxBytes, $Seconds) Invoke-VendorDownload -Url $Url -OutFile $OutFile -MaxBytes $MaxBytes -Seconds $Seconds } }
    $readSignature = $SignatureReader
    if ($null -eq $readSignature) { $readSignature = { param($Path) Get-VendorSignature -Path $Path } }
    $readProperty = $PropertyReader
    if ($null -eq $readProperty) { $readProperty = { param($Path, $Name) Get-VendorMsiProperty -Path $Path -Name $Name } }

    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    [void] (New-Item -ItemType Directory -Path $work -Force)
    $results = New-Object System.Collections.Generic.List[object]
    $staged = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($item in @($data.installers)) {
            $temporary = Join-Path $work ([string] $item.id + '.download')
            $downloaded = $null
            # Een netwerkfout of een fout van het CDN (een time-out, een 503, een verbroken verbinding) geeft hoogstens $DownloadAttempts pogingen met een pauze ertussen: zo kost een storing van een
            # paar seconden niet een hele bouw. Een controle die faalt (grootte, naam, handtekening, uitgever, product, versie) is deterministisch en wordt NIET herhaald.
            for ($attempt = 1; $attempt -le $DownloadAttempts; $attempt++) {
                try {
                    $downloaded = & $fetch ([string] $item.url) $temporary ([int64] $item.maxBytes) $TimeoutSeconds
                    break
                }
                catch {
                    $rawMessage = [string] $_.Exception.Message
                    $reasonText = ConvertTo-ShortText -Text $rawMessage -Max 160
                    $deterministic = [regex]::IsMatch($rawMessage, '^download-(not-https|too-large|too-many-redirects|redirect-without-location|timeout|status-[0-9]+)$')
                    if ($deterministic -or $attempt -ge $DownloadAttempts) { throw (New-VendorFailure -Reason 'download-failed' -Message ([string] $item.id + ': ' + $reasonText + ' (na ' + $attempt + ' poging(en))')) }
                    Write-Line ('- ' + [string] $item.id + ': poging ' + $attempt + ' van ' + $DownloadAttempts + ' mislukt (' + $reasonText + '); opnieuw na ' + $RetryDelaySeconds + ' seconden')
                    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
                    if ($RetryDelaySeconds -gt 0) { Start-Sleep -Seconds $RetryDelaySeconds }
                }
            }
            $checked = Test-VendorDownload -Installer $item -Download $downloaded -Path $temporary -Publisher $publisher -Signature $readSignature -Property $readProperty
            Write-Line ('- ' + $checked.Id + ': ' + $checked.Name + ', versie ' + $checked.Version + ', ' + $checked.Bytes + ' bytes, handtekening Valid (' + $publisher + '), product "' + $checked.Product + '", SHA-256 ' + $checked.Sha256 + ', van ' + $checked.FinalHost)
            $measured = $null
            if ($null -ne $item.PSObject.Properties['measured']) { $measured = $item.measured }
            if ($null -ne $measured -and [string] $measured.sha256 -ne $checked.Sha256) { Write-Line ('  (anders dan bij de laatste meting van ' + [string] $measured.on + ': ' + [string] $measured.version + ' met SHA-256 ' + ([string] $measured.sha256).Substring(0, 12) + '; Microsoft publiceert nieuwe versies onder dezelfde link)') }
            [void] $results.Add($checked)
            [void] $staged.Add([pscustomobject]@{ Item = $item; Temporary = $temporary; Checked = $checked })
        }

        # Beide kloppen: nu pas naar de vendor-map. Een eerdere versie van dezelfde soort gaat weg, zodat register-host.ps1 maar een bestand per soort vindt.
        [void] (New-Item -ItemType Directory -Path $vendorDirectory -Force)
        foreach ($entry in $staged) {
            $regex = New-Object System.Text.RegularExpressions.Regex([string] $entry.Item.fileNamePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            foreach ($old in @(Get-ChildItem -LiteralPath $vendorDirectory -Filter '*.msi' -File | Where-Object { $regex.IsMatch($_.Name) })) {
                Remove-Item -LiteralPath $old.FullName -Force
                Write-Line ('- verwijderd (eerdere versie): ' + $old.Name)
            }
            $target = Join-Path $vendorDirectory $entry.Checked.Name
            Move-Item -LiteralPath $entry.Temporary -Destination $target -Force
            $after = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($after -cne $entry.Checked.Sha256) { throw (New-VendorFailure -Reason 'hash-changed' -Message ($entry.Checked.Id + ': de SHA-256 is na het verplaatsen anders.')) }
        }
    }
    finally {
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $files = @($results | ForEach-Object { [ordered]@{ id = $_.Id; name = $_.Name; version = $_.Version; sha256 = $_.Sha256; bytes = $_.Bytes } })
    $json = ([ordered]@{ ok = $true; files = $files } | ConvertTo-Json -Compress -Depth 5)
    Write-Line ($script:ResultPrefix + $json)
}

try {
    Invoke-AddAvdVendor
}
catch {
    $script:ExitCode = 1
    $reason = 'vendor-failed'
    if ($_.Exception.Data.Contains('reason')) { $reason = [string] $_.Exception.Data['reason'] }
    $text = ConvertTo-ShortText -Text ([string] $_.Exception.Message) -Max 400
    Write-Line ('FOUT: ' + $text)
    Write-Line ($script:ResultPrefix + ([ordered]@{ ok = $false; reason = $reason } | ConvertTo-Json -Compress))
}
exit $script:ExitCode
