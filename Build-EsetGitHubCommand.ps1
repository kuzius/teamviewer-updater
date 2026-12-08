<#
.SYNOPSIS
    Builds the ESET PROTECT "Run Command" line that downloads Update-TeamViewer.ps1
    from GitHub and runs it.

.DESCRIPTION
    The command is pinned to a specific commit and checks the file's SHA-256 hash
    before running it as SYSTEM. If someone changes the repo (or the account is
    compromised), endpoints will NOT run the new code until you rebuild and update
    the ESET task. That is deliberate: this runs as SYSTEM on every managed machine.

    Workflow after editing the script:
        git commit -am "..." ; git push
        .\Build-EsetGitHubCommand.ps1 -Owner <you> -Repo <repo>
        -> paste eset-command.txt into the ESET Run Command task

.EXAMPLE
    .\Build-EsetGitHubCommand.ps1 -Owner contoso -Repo teamviewer-updater
.EXAMPLE
    .\Build-EsetGitHubCommand.ps1 -Owner contoso -Repo teamviewer-updater -ScriptArgs '-SkipIfSessionActive'
#>
param(
    [Parameter(Mandatory)][string]$Owner,
    [Parameter(Mandatory)][string]$Repo,
    [string]$Commit,                       # default: current local HEAD (must be pushed)
    [string]$ScriptArgs = '',
    [string]$ScriptName = 'Update-TeamViewer.ps1',
    [string]$OutFile
)
$ErrorActionPreference = 'Stop'
if (-not $OutFile) { $OutFile = Join-Path $PSScriptRoot 'eset-command.txt' }

if (-not $Commit) { $Commit = (git -C $PSScriptRoot rev-parse HEAD).Trim() }
if ($Commit -notmatch '^[0-9a-f]{40}$') { throw "Commit must be a full 40-char SHA, got '$Commit'." }

$url = "https://raw.githubusercontent.com/$Owner/$Repo/$Commit/$ScriptName"

# Hash what GitHub actually serves (not the local copy) so line-ending surprises can't break it.
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$tmp = New-TemporaryFile
try {
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing
} catch {
    throw "Could not fetch $url - is the commit pushed and the repo public? $($_.Exception.Message)"
}
$hash = (Get-FileHash $tmp -Algorithm SHA256).Hash
$localHash = (Get-FileHash (Join-Path $PSScriptRoot $ScriptName) -Algorithm SHA256).Hash
Remove-Item $tmp
if ($hash -ne $localHash) {
    Write-Warning "GitHub's copy at $($Commit.Substring(0,7)) differs from your local file (uncommitted or unpushed changes?). The command will run GitHub's copy."
}

# Loader. Single quotes only inside, so cmd.exe quoting stays simple.
# Exit 31 = download failed, 32 = hash mismatch; otherwise the script's own exit code.
$loader = "`$ErrorActionPreference='Stop';`$ProgressPreference='SilentlyContinue';" +
          "[Net.ServicePointManager]::SecurityProtocol='Tls12';" +
          "`$d=Join-Path `$env:ProgramData 'TeamViewerUpdate';New-Item -ItemType Directory `$d -Force|Out-Null;" +
          "`$f=Join-Path `$d '$ScriptName';" +
          "try{Invoke-WebRequest -Uri '$url' -OutFile `$f -UseBasicParsing -TimeoutSec 120}catch{Write-Output ('Download failed: '+`$_.Exception.Message);exit 31};" +
          "`$h=-join([Security.Cryptography.SHA256]::Create().ComputeHash([IO.File]::ReadAllBytes(`$f))|ForEach-Object{`$_.ToString('X2')});" +
          "if(`$h -ne '$hash'){Write-Output 'Hash mismatch - refusing to run';Remove-Item `$f -Force;exit 32};" +
          "& `$f $ScriptArgs;exit `$LASTEXITCODE"

$cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$loader`""
Set-Content -Path $OutFile -Value $cmd -NoNewline -Encoding ASCII

"Pinned to : $url"
"SHA-256   : $hash"
"Length    : $($cmd.Length) chars"
"Written to: $OutFile - paste its contents into the ESET Run Command 'Command line' field."
