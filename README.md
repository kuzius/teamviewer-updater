# TeamViewer updater (ESET PROTECT)

Updates the TeamViewer Full or Host client on managed Windows machines to the **latest release**. It never accepts less than **15.83**, the fix for [TeamViewer bulletin TV-2026-1011](https://www.teamviewer.com/en/resources/trust-center/security-bulletins/TV-2026-1011/). It is deployed through an ESET PROTECT Cloud **Run Command** task, runs as SYSTEM, and works on both domain-joined and workgroup machines.

| File | What it does |
|---|---|
| `Update-TeamViewer.ps1` | The updater that runs on each endpoint. |
| `Build-EsetGitHubCommand.ps1` | Builds the ESET command that downloads the script from this repo, pinned to one commit and checked by SHA-256 hash. |
| `Build-EsetCommand.ps1` | Offline alternative: builds an ESET command with the whole script embedded in it, so endpoints don't download anything from GitHub. |

## How the updater works

The script:
1. Finds TeamViewer Full or Host (32- or 64-bit) in the registry.
2. Exits if TeamViewer isn't installed.
3. Checks whether the official installer on `download.teamviewer.com` has changed since its last successful install on this machine (a header-only request). If it hasn't, and the installed version is unchanged, it exits without downloading.
4. Otherwise downloads the installer, checks its Authenticode signature, and skips it if it's the same file as last time (SHA-256).
5. Installs silently, confirms the new version, and records the installer's fingerprint and hash in `C:\ProgramData\TeamViewerUpdate\state.json`.

Each run is logged to `C:\ProgramData\TeamViewerUpdate\update.log`.

### MSI-installed TeamViewer

TeamViewer's EXE installer refuses to update an MSI installation: it exits with code 2. For MSI installs, the script instead downloads TeamViewer's official `TeamViewer_MSI64.zip` (or `TeamViewer_MSI32.zip`), extracts `Full\TeamViewer_Full.msi` or `Host\TeamViewer_Host.msi`, and checks its signature. It reads the MSI's `ProductVersion` and installs only if that is newer than the installed version, using `msiexec /qn`.

Pass `-CustomConfigId <id>` to keep your custom module's configuration. The ID is the last part of your `https://get.teamviewer.com/<id>` link. Keep the ID in the ESET command rather than in this repo.

## Deploy from GitHub

1. Commit and push any changes.
2. On your admin PC, build the command:
   ```powershell
   .\Build-EsetGitHubCommand.ps1 -Owner <github-user> -Repo <repo>
   ```
   To add script options:
   ```powershell
   .\Build-EsetGitHubCommand.ps1 -Owner <github-user> -Repo <repo> -ScriptArgs '-SkipIfSessionActive'
   ```
3. In ESET: **Tasks → New → Client Task → Run Command**. Paste the contents of `eset-command.txt` into **Command line** and leave the working directory empty.

The command downloads the script from `raw.githubusercontent.com` **at a fixed commit**, checks its SHA-256 hash, and only then runs it. A later push to this repo, whether yours or an attacker's, does **not** reach endpoints until you rebuild the command and update the ESET task. Endpoints need HTTPS access to `raw.githubusercontent.com` and `download.teamviewer.com`.

## Script options

Pass these to either builder with `-ScriptArgs`.

| Flag | What it does |
|---|---|
| `-SkipIfSessionActive` | Skips a machine while someone is connected *into* it, so a live support session isn't dropped. That machine exits with code 10; run the task again later. |
| `-InstallerPath <path>` | Uses your own installer (.exe or .msi) instead of downloading one. A UNC path only works on domain-joined machines. |
| `-AllowMajorUpgrade` | Lets v13/v14 installs upgrade to v15. **Check your licence first.** |
| `-MinimumVersion <ver>` | Sets the lowest version accepted after the run. Default: `15.83`. |
| `-MinimumOnly` | Only updates machines below `-MinimumVersion`, instead of updating every machine to the latest release. |
| `-CustomConfigId <id>` | For MSI installs: passed as `CUSTOMCONFIGID=<id>` so the custom module's configuration is kept. |
| `-MsiArguments '<props>'` | For MSI installs: extra msiexec properties, for example `SETTINGSFILE="C:\path\settings.tvopt"`. |

## Target and trigger

1. Run it first on a pilot static group of 3–5 machines that includes both Full and Host installs.
2. Then target a dynamic group with the rule **Installed software → Application name → contains → `TeamViewer`**.
3. Use the trigger **ASAP**. Add a daily CRON trigger for a few days so machines that were offline get updated too. Once a machine is current, later runs only make a header-only request and download nothing until TeamViewer publishes a new installer. Each machine reinstalls once on its first run of this version, because it has no state file yet.

## Exit codes

ESET marks the task **failed** on any non-zero exit code.

| Code | Meaning |
|---|---|
| 0 | Updated, already on the latest version, or TeamViewer isn't installed |
| 10 | Skipped because of an active remote session |
| 20 | Needs manual work: Win7/8 (needs the 15.64.10 legacy build), a v13/v14 install, or an MSI install given an EXE via `-InstallerPath` |
| 30 | TeamViewer installer download or signature check failed. Check the proxy/firewall rules for `download.teamviewer.com` |
| 31 | The script couldn't be downloaded from GitHub |
| 32 | The script from GitHub didn't match the pinned hash, so it wasn't run |
| 40 | The installer failed, or the version is still too old afterwards |
| 99 | Unexpected error. See the log |
