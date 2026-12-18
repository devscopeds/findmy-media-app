param(
    [string]$ReleaseDirectory = (Join-Path $PSScriptRoot '..\build\windows\x64\runner\Release'),
    [string]$OutputDirectory = (Join-Path $PSScriptRoot ('..\build\distribution\FindMy-Media-Service-windows-x64-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))),
    [string]$RuntimeDirectory
)
$ErrorActionPreference = 'Stop'
$release = (Resolve-Path -LiteralPath $ReleaseDirectory).Path
$destination = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $destination) { throw 'Choose a new output directory; existing packages are preserved.' }
foreach ($name in @('media_service_app.exe', 'flutter_windows.dll', 'sqlite3.dll', 'libvips.dll', 'data\app.so', 'data\icudtl.dat')) {
    if (!(Test-Path -LiteralPath (Join-Path $release $name))) { throw "Missing release dependency: $name" }
}
if (!$RuntimeDirectory) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (!(Test-Path -LiteralPath $vswhere)) { throw 'Pass the official Microsoft x64 CRT redistributable directory using -RuntimeDirectory.' }
    $installation = & $vswhere -latest -property installationPath
    $redist = Join-Path $installation 'VC\Redist\MSVC'
    $RuntimeDirectory = (Get-ChildItem -LiteralPath $redist -Recurse -File -Filter vcruntime140.dll |
        Where-Object { $_.FullName -match '\\x64\\Microsoft\.VC\d+\.CRT\\' -and $_.FullName -notmatch '\\onecore\\' } |
        Sort-Object FullName -Descending | Select-Object -First 1).DirectoryName
}
if (!$RuntimeDirectory) { throw 'Microsoft x64 CRT redistributable files were not found.' }
foreach ($name in @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll')) {
    if (!(Test-Path -LiteralPath (Join-Path $RuntimeDirectory $name))) { throw "Missing Microsoft runtime: $name" }
}
New-Item -ItemType Directory -Path $destination | Out-Null
foreach ($entry in Get-ChildItem -LiteralPath $release) {
    # Test manifests contain development paths. Release AOT already embeds DLL names.
    if ($entry.Name -eq 'native_assets.json' -or $entry.Extension -eq '.pdb') { continue }
    Copy-Item -LiteralPath $entry.FullName -Destination $destination -Recurse
}
Get-ChildItem -LiteralPath $RuntimeDirectory -File -Filter '*.dll' | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $destination
}
@'
FindMy Media Service - Windows x64

Keep this entire folder together. Run media_service_app.exe on a supported
Windows 10/11 x64 PC. Flutter, Visual Studio, PostgreSQL and developer folders
are not needed. Microsoft x64 CRT redistributable DLLs are included alongside
the executable. Sign in with your Media API account on each PC.

Each Windows user has a separate local workspace and secure session. Cloud
checkpoint sync is optional. Database finalization runs through the HTTPS API.
Do not copy local databases, caches, saved credentials or config from another PC.

Offline diagnostics: media_service_app.exe --self-test --self-test-output=FULL_PATH_TO_REPORT.json
This checks SQLite, native image encoding and free-space detection without
reading saved sessions or contacting production.

macOS requires a separate signed build with its own native libraries and Keychain
configuration; this Windows package cannot run on macOS.
'@ | Set-Content -LiteralPath (Join-Path $destination 'START-HERE.txt') -Encoding utf8
$report = Join-Path $destination 'portable-self-test.json'
$previousPath = $env:PATH
try {
    # Verify the copied package without Flutter, Visual Studio or build-directory DLLs on PATH.
    $env:PATH = "$env:WINDIR\System32;$env:WINDIR"
    $process = Start-Process -FilePath (Join-Path $destination 'media_service_app.exe') -WorkingDirectory $env:TEMP -WindowStyle Hidden -PassThru -ArgumentList @('--self-test', "--self-test-output=`"$report`"")
    if (!$process.WaitForExit(60000)) { $process.Kill(); throw 'Offline portable diagnostics timed out.' }
    if ($process.ExitCode -ne 0 -or !(Test-Path -LiteralPath $report)) { throw 'Offline portable diagnostics failed.' }
    $result = Get-Content -LiteralPath $report -Raw | ConvertFrom-Json
    if (!$result.ok -or $result.apiContacted) { throw 'Portable diagnostics did not pass safely.' }
} finally { $env:PATH = $previousPath }
Write-Output "Portable package verified: $destination"
