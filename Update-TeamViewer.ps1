<#
.SYNOPSIS
    Updates an installed TeamViewer (Full or Host) client to the latest release
    (default), or only up to a minimum patched version (-MinimumOnly).
    Built for TeamViewer bulletin TV-2026-1011 (fixed in 15.83), deployable via
    an ESET PROTECT "Run Command" client task (runs as SYSTEM).

.DESCRIPTION
    - Detects TeamViewer Full / Host, 32- or 64-bit, from the Uninstall registry keys.
    - Does nothing if TeamViewer is absent.
    - Default: downloads the current official installer and installs it when it is
      newer than the installed version. -MinimumOnly: acts only below MinimumVersion.
    - Downloads the official installer from download.teamviewer.com (or uses
      -InstallerPath, e.g. a UNC share / your own MSI), verifies its Authenticode
      signature, installs silently and re-checks the version.
    - Logs to C:\ProgramData\TeamViewerUpdate\update.log

    Exit codes (ESET marks non-zero as a failed task):
      0  updated OK, already up to date, or TeamViewer not installed
      10 active remote session and -SkipIfSessionActive set (re-run later)
      20 legacy OS / major version needs manual handling (see log)
      30 download or signature check failed
      40 installer failed or version still too old afterwards
      99 unexpected error

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File Update-TeamViewer.ps1
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File Update-TeamViewer.ps1 -SkipIfSessionActive
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File Update-TeamViewer.ps1 -InstallerPath \\fs01\deploy\TeamViewer_Host.msi
#>
[CmdletBinding()]
param(
    [version]$MinimumVersion = '15.83',     # security floor; result must be at least this
    [switch]$MinimumOnly,                   # only update machines below MinimumVersion (skip 'latest')
    [string]$InstallerPath,                 # optional: local/UNC .exe or .msi instead of downloading
    [switch]$SkipIfSessionActive,           # don't kill a live incoming support session
    [switch]$AllowMajorUpgrade,             # allow v13/v14 -> v15 (check licensing first!)
    [string]$CustomConfigId,                # MSI installs: CUSTOMCONFIGID from your custom module (get.teamviewer.com/<id>)
    [string]$MsiArguments,                  # MSI installs: extra msiexec properties, e.g. 'SETTINGSFILE="C:\x.tvopt"'
    [int]$InstallTimeoutSec = 600
)

$ErrorActionPreference = 'Stop'
$LogDir  = Join-Path $env:ProgramData 'TeamViewerUpdate'
$LogFile = Join-Path $LogDir 'update.log'
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -Path $LogFile -Value $line
    Write-Output $line   # shows up in ESET task output
}

function ConvertTo-Version3($v) {
    # Normalise to Major.Minor.Build so '15.84.7.0' equals '15.84.7'
    $m = [regex]::Match([string]$v, '(\d+)\.(\d+)(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $b = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { 0 }
    New-Object version ([int]$m.Groups[1].Value), ([int]$m.Groups[2].Value), $b
}

# TeamViewer's setup EXE carries no version info, so we remember what we installed:
# the download's HTTP fingerprint (ETag/Last-Modified/size), its SHA-256 and the
# resulting version. If none of that changed, the machine is already current.
$StateFile = Join-Path $LogDir 'state.json'

function Read-State {
    try { if (Test-Path $StateFile) { return Get-Content $StateFile -Raw | ConvertFrom-Json } } catch {}
    $null
}

function Save-State($Url, $Fingerprint, $Sha256, $Version) {
    [pscustomobject]@{
        Url = $Url; Fingerprint = $Fingerprint; InstallerSha256 = $Sha256
        InstalledVersion = [string]$Version; Updated = (Get-Date -Format s)
    } | ConvertTo-Json | Set-Content -Path $StateFile -Encoding UTF8
}

function Get-RemoteFingerprint($Url) {
    try {
        $r = Invoke-WebRequest -Uri $Url -Method Head -UseBasicParsing -TimeoutSec 30
        $parts = foreach ($h in 'ETag', 'Last-Modified', 'Content-Length') { [string]($r.Headers[$h] -join ',') }
        if (-not ($parts -join '')) { return $null }
        $parts -join '|'
    } catch { $null }
}

function Get-MsiProductVersion($Path) {
    $wi = $db = $view = $rec = $null
    try {
        $wi   = New-Object -ComObject WindowsInstaller.Installer
        $db   = $wi.OpenDatabase($Path, 0)   # 0 = read-only
        $view = $db.OpenView("SELECT Value FROM Property WHERE Property='ProductVersion'")
        [void]$view.Execute()
        $rec  = $view.Fetch()
        $val  = if ($rec) { [string]$rec.StringData(1) }
        [void]$view.Close()
        return $val
    } catch { Write-Log "Could not read MSI version: $($_.Exception.Message)" 'WARN'; $null }
    finally {
        foreach ($o in $rec, $view, $db, $wi) { if ($o) { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) } }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()   # release the file handle before msiexec opens it
    }
}

function Get-Sha256($Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { -join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('X2') }) } finally { $fs.Dispose() }
}

function Get-TeamViewerInstall {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    Get-ItemProperty -Path $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -match '^TeamViewer( Host)?( \d+)?$' -and $_.DisplayVersion } |
        ForEach-Object {
            $loc = if ($_.InstallLocation) { $_.InstallLocation } else { Split-Path ($_.UninstallString -replace '"', '') -Parent }
            [pscustomobject]@{
                Name        = $_.DisplayName
                Version     = ConvertTo-Version3 $_.DisplayVersion
                IsHost      = $_.DisplayName -like 'TeamViewer Host*'
                Is32Bit     = ($_.PSPath -like '*WOW6432Node*') -or ($loc -like '*Program Files (x86)*')
                IsMsi       = [bool]$_.WindowsInstaller
                Location    = $loc
            }
        } | Sort-Object Version -Descending | Select-Object -First 1
}

try {
    $mode = if ($MinimumOnly) { "minimum $MinimumVersion" } else { "latest (floor $MinimumVersion)" }
    Write-Log "==== Run on $env:COMPUTERNAME, mode: $mode ===="

    $tv = Get-TeamViewerInstall
    if (-not $tv) { Write-Log 'TeamViewer not installed - nothing to do.'; exit 0 }

    Write-Log ("Found {0} {1} ({2}, {3})" -f $tv.Name, $tv.Version,
        $(if ($tv.Is32Bit) { 'x86' } else { 'x64' }), $(if ($tv.IsMsi) { 'MSI' } else { 'EXE' }))

    $patched = $tv.Version -ge $MinimumVersion
    if ($patched -and $MinimumOnly) { Write-Log 'Already patched (MinimumOnly).'; exit 0 }

    # --- Legacy cases the current installer can't fix ---------------------------
    $osVer = [Environment]::OSVersion.Version
    if ($osVer.Major -lt 10) {
        if ($patched) { Write-Log "Windows ${osVer}: already >= $MinimumVersion; latest TeamViewer is not supported on this OS - leaving as is."; exit 0 }
        Write-Log "Windows $osVer (pre-Win10): current TeamViewer won't install. Patch manually to 15.64.10 (legacy fix line)." 'WARN'
        exit 20
    }
    if ($tv.Version.Major -lt 15 -and -not $AllowMajorUpgrade) {
        Write-Log "Major version $($tv.Version.Major) install. Upgrading to v15 may need a different licence. Patch to the fixed 13.x/14.x build, or re-run with -AllowMajorUpgrade." 'WARN'
        exit 20
    }

    # --- Active session check ---------------------------------------------------
    if ($SkipIfSessionActive -and (Get-Process -Name 'TeamViewer_Desktop' -ErrorAction SilentlyContinue)) {
        Write-Log 'Incoming remote session is active - skipping this run.' 'WARN'
        exit 10
    }

    # --- Get installer ----------------------------------------------------------
    $work = Join-Path $LogDir ('dl_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    if ($InstallerPath) {
        $installer = Join-Path $work (Split-Path $InstallerPath -Leaf)
        try { Copy-Item -Path $InstallerPath -Destination $installer } catch { Write-Log "Cannot read installer: $($_.Exception.Message)" 'ERROR'; exit 30 }
        Write-Log "Using supplied installer $InstallerPath"
    } else {
        if ($tv.IsMsi) {
            # MSI-managed installs can only be updated by an MSI (the EXE exits with code 2).
            $arch = if ($tv.Is32Bit) { '32' } else { '64' }
            $url = "https://download.teamviewer.com/download/version_15x/TeamViewer_MSI$arch.zip"
            $download = Join-Path $work "TeamViewer_MSI$arch.zip"
            if (-not $CustomConfigId) { Write-Log 'MSI install and no -CustomConfigId given: custom configuration/branding may be reset by the update.' 'WARN' }
        } else {
            $file = if ($tv.IsHost) { 'TeamViewer_Host_Setup' } else { 'TeamViewer_Setup' }
            if (-not $tv.Is32Bit) { $file += '_x64' }
            $url = "https://download.teamviewer.com/download/$file.exe"
            $download = Join-Path $work "$file.exe"
        }
        $installer = $download

        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on PS 5.1

        # Cheap check first: same download as our last successful install?
        $state = Read-State
        $fingerprint = Get-RemoteFingerprint $url
        if ($fingerprint) { Write-Log "Remote installer fingerprint: $fingerprint" }
        if ($patched -and $fingerprint -and $state -and $state.InstalledVersion -and
            $state.Url -eq $url -and $state.Fingerprint -eq $fingerprint -and
            $tv.Version -ge (ConvertTo-Version3 $state.InstalledVersion)) {
            Write-Log "Installer unchanged since last install ($($state.InstalledVersion)) - up to date, no download needed."
            exit 0
        }

        Write-Log "Downloading $url"
        try {
            Invoke-WebRequest -Uri $url -OutFile $download -UseBasicParsing -TimeoutSec 600
        } catch {
            Write-Log "Download failed: $($_.Exception.Message)" 'ERROR'; exit 30
        }

        if ($tv.IsMsi) {
            $want = if ($tv.IsHost) { 'Host' } else { 'Full' }
            $extract = Join-Path $work 'msi'
            try {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                [IO.Compression.ZipFile]::ExtractToDirectory($download, $extract)
            } catch { Write-Log "Could not extract MSI zip: $($_.Exception.Message)" 'ERROR'; exit 30 }
            $msis = @(Get-ChildItem -Path $extract -Recurse -Filter '*.msi')
            $installer = $msis | Where-Object { $_.FullName.Substring($extract.Length) -match $want } |
                Select-Object -First 1 -ExpandProperty FullName
            if (-not $installer) {
                Write-Log "No $want MSI in the zip. Found: $(($msis | ForEach-Object { $_.FullName.Substring($extract.Length) }) -join ', ')" 'ERROR'
                exit 30
            }
            Write-Log "Using $($installer.Substring($extract.Length)) from the MSI zip"
        }
    }

    if ($tv.IsMsi -and $installer -notlike '*.msi') {
        Write-Log 'Existing install is MSI-managed; an EXE installer cannot update it. Use an .msi.' 'ERROR'
        exit 20
    }

    # --- Verify signature -------------------------------------------------------
    $sig = Get-AuthenticodeSignature -FilePath $installer
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'TeamViewer') {
        Write-Log "Signature check FAILED: status=$($sig.Status) subject=$($sig.SignerCertificate.Subject)" 'ERROR'
        exit 30
    }
    Write-Log "Signature OK: $($sig.SignerCertificate.Subject)"

    # --- Is the installer actually newer? ---------------------------------------
    $instVer = $null
    if ($installer -like '*.msi') {
        $v = ConvertTo-Version3 (Get-MsiProductVersion $installer)
        if ($v -and $v.Major -ge 15) { $instVer = $v }
    } else {
        $vi = (Get-Item $installer).VersionInfo
        foreach ($cand in $vi.ProductVersion, $vi.FileVersion) {
            $v = ConvertTo-Version3 $cand
            if ($v -and $v.Major -ge 15) { $instVer = $v; break }
        }
    }
    if ($instVer) {
        Write-Log "Installer version: $instVer"
        if ($tv.Version -ge $instVer) {
            if ($patched) { Write-Log 'Already on the latest version.'; exit 0 }
            Write-Log "Installer ($instVer) is not newer than installed ($($tv.Version)), which is below $MinimumVersion." 'ERROR'
            exit 40
        }
    } else {
        $installerSha = Get-Sha256 $installer
        if ($url -and $patched -and $state -and $state.InstalledVersion -and
            $state.InstallerSha256 -eq $installerSha -and
            $tv.Version -ge (ConvertTo-Version3 $state.InstalledVersion)) {
            Write-Log "Same installer as last install ($($state.InstalledVersion)) - up to date."
            Save-State $url $fingerprint $installerSha $tv.Version   # refresh fingerprint so next run skips the download
            exit 0
        }
        Write-Log 'Installer has no version info and does not match the last install - installing.'
    }
    $required = if ($instVer -and $instVer -gt $MinimumVersion) { $instVer } else { $MinimumVersion }

    # --- Install ----------------------------------------------------------------
    if ($installer -like '*.msi') {
        $msiLog = Join-Path $LogDir 'msi_install.log'
        $exe  = "$env:SystemRoot\System32\msiexec.exe"
        $argList = "/i `"$installer`" /qn /norestart"
        if ($CustomConfigId) { $argList += " CUSTOMCONFIGID=$CustomConfigId" }
        if ($MsiArguments)   { $argList += " $MsiArguments" }
        $argList += " /l*v `"$msiLog`""
    } else {
        $exe  = $installer
        $argList = '/S /norestart'
    }

    Write-Log "Running: $exe $argList"
    $p = Start-Process -FilePath $exe -ArgumentList $argList -PassThru -WindowStyle Hidden
    if (-not $p.WaitForExit($InstallTimeoutSec * 1000)) {
        Write-Log "Installer timed out after $InstallTimeoutSec s." 'ERROR'
        try { $p.Kill() } catch {}
        exit 40
    }
    Write-Log "Installer exit code: $($p.ExitCode)"
    if ($p.ExitCode -notin 0, 3010, 1641) { exit 40 }

    # --- Verify -----------------------------------------------------------------
    Start-Sleep -Seconds 5
    $after = Get-TeamViewerInstall
    if (-not $after -or $after.Version -lt $required) {
        Write-Log "Post-install version is $($after.Version) - still below $required." 'ERROR'
        exit 40
    }

    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue }

    if ($url) {
        if (-not $installerSha) { $installerSha = Get-Sha256 $installer }
        Save-State $url $fingerprint $installerSha $after.Version
    }
    if ($after.Version -eq $tv.Version) { Write-Log "SUCCESS: reinstalled $($after.Version) (was already current)." }
    else { Write-Log "SUCCESS: $($tv.Version) -> $($after.Version)" }
    exit 0
}
catch {
    Write-Log "Unexpected error: $($_.Exception.Message)" 'ERROR'
    exit 99
}
finally {
    if ($work -and (Test-Path $work)) { Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue }
}
