<#
.SYNOPSIS
    Packs Update-TeamViewer.ps1 into one self-contained command line for an
    ESET PROTECT "Run Command" task. The script travels inside the command
    (gzip + base64), so endpoints need no file share or intranet URL. Works on
    domain-joined and workgroup machines alike.

.EXAMPLE
    .\Build-EsetCommand.ps1
    .\Build-EsetCommand.ps1 -ScriptArgs '-SkipIfSessionActive'
#>
param(
    [string]$ScriptPath,
    [string]$ScriptArgs = '',
    [string]$OutFile
)

if (-not $ScriptPath) { $ScriptPath = Join-Path $PSScriptRoot 'Update-TeamViewer.ps1' }
if (-not $OutFile)    { $OutFile    = Join-Path $PSScriptRoot 'eset-command.txt' }
$bytes = [IO.File]::ReadAllBytes($ScriptPath)
$ms = New-Object IO.MemoryStream
$gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Compress)
$gz.Write($bytes, 0, $bytes.Length); $gz.Close()
$b64 = [Convert]::ToBase64String($ms.ToArray())

# Loader: decompress -> write to ProgramData -> run with -File semantics -> pass exit code back to ESET.
# Only single quotes inside, so cmd.exe quoting stays simple.
$loader = "`$d=Join-Path `$env:ProgramData 'TeamViewerUpdate';" +
          "New-Item -ItemType Directory `$d -Force|Out-Null;" +
          "`$f=Join-Path `$d 'Update-TeamViewer.ps1';" +
          "`$z=New-Object IO.Compression.GZipStream((New-Object IO.MemoryStream(,[Convert]::FromBase64String('$b64'))),[IO.Compression.CompressionMode]::Decompress);" +
          "`$r=New-Object IO.StreamReader(`$z);[IO.File]::WriteAllText(`$f,`$r.ReadToEnd());`$r.Close();" +
          "& `$f $ScriptArgs;exit `$LASTEXITCODE"

$cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"$loader`""
Set-Content -Path $OutFile -Value $cmd -NoNewline -Encoding ASCII

"Command length: $($cmd.Length) chars (cmd.exe limit 8191)"
if ($cmd.Length -gt 8000) { Write-Warning 'Too long for cmd.exe - trim the script or host it on HTTPS instead.' }
"Written to $OutFile - paste its contents into the ESET Run Command 'Command line' field."
