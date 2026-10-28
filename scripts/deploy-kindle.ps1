[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory=$true)][string]$DriveRoot,
    [Parameter(Mandatory=$true)][string]$Package
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$deviceRoot = (Resolve-Path -LiteralPath $DriveRoot).Path
$archivePath = (Resolve-Path -LiteralPath $Package).Path
if ($deviceRoot -notmatch '^[A-Za-z]:\\$') { throw 'DriveRoot must be the Kindle USB drive root, for example F:\' }
$koreaderRoot = Join-Path $deviceRoot 'koreader'
if (!(Test-Path -LiteralPath (Join-Path $koreaderRoot 'reader.lua')) -or !(Test-Path -LiteralPath (Join-Path $deviceRoot 'documents'))) {
    throw 'Kindle identity check failed: expected documents and koreader/reader.lua'
}
$hashPath = $archivePath + '.sha256'
if (!(Test-Path -LiteralPath $hashPath)) { throw 'Missing package .sha256 sidecar' }
$expected = ((Get-Content -Raw -LiteralPath $hashPath).Trim() -split '\s+')[0]
$actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $archivePath).Hash
if ($expected -notmatch '^[a-fA-F0-9]{64}$' -or $actual -ne $expected) { throw 'Package SHA256 mismatch' }
$archive = [IO.Compression.ZipFile]::OpenRead($archivePath)
try {
    foreach ($entry in $archive.Entries) {
        if ($entry.FullName -notmatch '^esjzone\.koplugin/' -or $entry.FullName -match '(^|/)(\.\.|\.)(/|$)' -or $entry.FullName.Contains('\') -or $entry.FullName.Contains(':')) { throw 'Unsafe ZIP path' }
        if (($entry.ExternalAttributes -shr 16 -band 0xF000) -eq 0xA000) { throw 'ZIP symlink forbidden' }
    }
    if (!$archive.GetEntry('esjzone.koplugin/main.lua') -or !$archive.GetEntry('esjzone.koplugin/_meta.lua')) { throw 'Invalid plugin package' }
} finally { $archive.Dispose() }
$pluginsRoot = Join-Path $koreaderRoot 'plugins'
$destination = Join-Path $pluginsRoot 'esjzone.koplugin'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$staging = Join-Path $pluginsRoot ('esjzone-stage-' + $stamp)
$backup = Join-Path $pluginsRoot ('esjzone.backup-' + $stamp)
foreach ($candidate in @($destination, $staging, $backup)) {
    $absolute = [IO.Path]::GetFullPath($candidate)
    $allowed = [IO.Path]::GetFullPath($pluginsRoot).TrimEnd('\') + '\'
    if (!$absolute.StartsWith($allowed, [StringComparison]::OrdinalIgnoreCase)) { throw 'Resolved deployment path escaped Kindle plugins directory' }
}
if (!$PSCmdlet.ShouldProcess($destination, 'Install validated ESJ plugin; KOReader must be exited')) { return }
New-Item -ItemType Directory -Path $staging | Out-Null
[IO.Compression.ZipFile]::ExtractToDirectory($archivePath, $staging)
$stagedPlugin = Join-Path $staging 'esjzone.koplugin'
if (Test-Path -LiteralPath $destination) {
    if (!(Test-Path -LiteralPath (Join-Path $destination '_meta.lua'))) { throw 'Refusing to replace unrecognized existing plugin directory' }
    Move-Item -LiteralPath $destination -Destination $backup
}
try {
    Move-Item -LiteralPath $stagedPlugin -Destination $destination
} catch {
    if ((Test-Path -LiteralPath $backup) -and !(Test-Path -LiteralPath $destination)) { Move-Item -LiteralPath $backup -Destination $destination }
    throw
}
Write-Output ('Installed: ' + $destination)
if (Test-Path -LiteralPath $backup) { Write-Output ('Rollback: exit KOReader, move installed plugin aside, restore ' + $backup) }
Write-Output 'Safely eject Kindle and restart KOReader. Runtime data and sidecars were not modified.'
