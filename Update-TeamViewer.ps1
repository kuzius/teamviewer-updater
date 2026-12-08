<#
.SYNOPSIS
    Updates an installed TeamViewer (Full or Host) client to a patched version.
    Built for TeamViewer bulletin TV-2026-1011 (fixed in 15.83), deployable via
    an ESET PROTECT "Run Command" client task (runs as SYSTEM).

.DESCRIPTION
    - Detects TeamViewer Full / Host, 32- or 64-bit, from the Uninstall registry keys.
    - Does nothing if TeamViewer is absent or already >= MinimumVersion.
    - Downloads the official installer from download.teamviewer.com (or uses
      -InstallerPath, e.g. a UNC share / your own MSI), verifies its Authenticode
      signature, installs silently and re-checks the version.
    - Logs to C:\ProgramData\TeamViewerUpdate\update.log

    Exit codes (ESET marks non-zero as a failed task):
      0  updated OK, already patched, or TeamViewer not installed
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
    [version]$MinimumVersion = '15.83',
    [string]$InstallerPath,                 # optional: local/UNC .exe or .msi instead of downloading
    [switch]$SkipIfSessionActive,           # don't kill a live incoming support session
    [switch]$AllowMajorUpgrade,             # allow v13/v14 -> v15 (check licensing first!)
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
                Version     = [version]($_.DisplayVersion -replace '[^\d\.]', '')
                IsHost      = $_.DisplayName -like 'TeamViewer Host*'
                Is32Bit     = ($_.PSPath -like '*WOW6432Node*') -or ($loc -like '*Program Files (x86)*')
                IsMsi       = [bool]$_.WindowsInstaller
                Location    = $loc
            }
        } | Sort-Object Version -Descending | Select-Object -First 1
}

try {
    Write-Log "==== Run on $env:COMPUTERNAME, target >= $MinimumVersion ===="

    $tv = Get-TeamViewerInstall
    if (-not $tv) { Write-Log 'TeamViewer not installed - nothing to do.'; exit 0 }

    Write-Log ("Found {0} {1} ({2}, {3})" -f $tv.Name, $tv.Version,
        $(if ($tv.Is32Bit) { 'x86' } else { 'x64' }), $(if ($tv.IsMsi) { 'MSI' } else { 'EXE' }))

    if ($tv.Version -ge $MinimumVersion) { Write-Log 'Already patched.'; exit 0 }

    # --- Legacy cases the current installer can't fix ---------------------------
    $osVer = [Environment]::OSVersion.Version
    if ($osVer.Major -lt 10) {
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
        $file = if ($tv.IsHost) { 'TeamViewer_Host_Setup' } else { 'TeamViewer_Setup' }
        if (-not $tv.Is32Bit) { $file += '_x64' }
        $url = "https://download.teamviewer.com/download/$file.exe"
        $installer = Join-Path $work "$file.exe"

        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $ProgressPreference = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on PS 5.1
        Write-Log "Downloading $url"
        try {
            Invoke-WebRequest -Uri $url -OutFile $installer -UseBasicParsing -TimeoutSec 300
        } catch {
            Write-Log "Download failed: $($_.Exception.Message)" 'ERROR'; exit 30
        }
    }

    # --- Verify signature -------------------------------------------------------
    $sig = Get-AuthenticodeSignature -FilePath $installer
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'TeamViewer') {
        Write-Log "Signature check FAILED: status=$($sig.Status) subject=$($sig.SignerCertificate.Subject)" 'ERROR'
        exit 30
    }
    Write-Log "Signature OK: $($sig.SignerCertificate.Subject)"

    # --- Install ----------------------------------------------------------------
    if ($installer -like '*.msi') {
        $msiLog = Join-Path $LogDir 'msi_install.log'
        $exe  = "$env:SystemRoot\System32\msiexec.exe"
        $argList = "/i `"$installer`" /qn /norestart /l*v `"$msiLog`""
    } else {
        if ($tv.IsMsi) { Write-Log 'Existing install is MSI; updating with EXE installer (pass -InstallerPath <msi> to keep it MSI-managed).' 'WARN' }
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
    if ($p.ExitCode -notin 0, 3010) { exit 40 }

    # --- Verify -----------------------------------------------------------------
    Start-Sleep -Seconds 5
    $after = Get-TeamViewerInstall
    if (-not $after -or $after.Version -lt $MinimumVersion) {
        Write-Log "Post-install version is $($after.Version) - still below $MinimumVersion." 'ERROR'
        exit 40
    }

    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue }

    Write-Log "SUCCESS: $($tv.Version) -> $($after.Version)"
    exit 0
}
catch {
    Write-Log "Unexpected error: $($_.Exception.Message)" 'ERROR'
    exit 99
}
finally {
    if ($work -and (Test-Path $work)) { Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue }
}
