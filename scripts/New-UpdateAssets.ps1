param([Parameter(Mandatory=$true)][string]$PackageRoot,[Parameter(Mandatory=$true)][string]$Version)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = (Resolve-Path -LiteralPath $PackageRoot).Path
$dist = Split-Path -Parent $root
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Update-KtavYad.ps1') -Destination (Join-Path $root 'Update-KtavYad.ps1') -Force
# Record exactly the files shipped in the ZIP, not local models or user data.
$files = [System.Collections.Generic.List[object]]::new()
function Add-ManagedFiles([string]$dir) {
  foreach ($item in Get-ChildItem -LiteralPath $dir -Force) {
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
    $rel = [IO.Path]::GetRelativePath($root,$item.FullName).Replace('\','/')
    if ($rel -match '^(Application/(models|KtavYad-Data|data|resources/runtime/data)(/|$))' -or $rel -match '(^|/)backbone\.fp16\.onnx$') { continue }
    if ($item.PSIsContainer) { Add-ManagedFiles $item.FullName; continue }
    $files.Add([ordered]@{path=$rel;size=$item.Length;sha256=(Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()})
  }
}
Add-ManagedFiles (Join-Path $root 'Application')
foreach ($name in @('README-Model.txt','Update-KtavYad.ps1')) {
  $item=Get-Item -LiteralPath (Join-Path $root $name)
  $files.Add([ordered]@{path=$name;size=$item.Length;sha256=(Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()})
}
$manifest=[ordered]@{schema=1;version=$Version;files=@($files.ToArray())}
$manifestPath=Join-Path $root 'update-manifest.json'
$manifest | ConvertTo-Json -Depth 6 -Compress | Set-Content -LiteralPath $manifestPath -Encoding utf8NoBOM
Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $dist 'update-manifest.json') -Force
Write-Host "Update manifest: $($files.Count) managed files, version $Version"
# Standalone bootstrap works even with releases that predate the updater.
$bootstrap = Join-Path $dist 'KtavYad-Standalone-Updater.zip'
$bootstrapArchive = [IO.Compression.ZipFile]::Open($bootstrap,[IO.Compression.ZipArchiveMode]::Create)
try {
  [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($bootstrapArchive,(Join-Path $root 'Update-KtavYad.ps1'),'Update-KtavYad.ps1')
  $entry=$bootstrapArchive.CreateEntry('Update-online.cmd')
  $writer=[IO.StreamWriter]::new($entry.Open(),[Text.Encoding]::ASCII)
  try { $writer.WriteLine('@echo off'); $writer.WriteLine('powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Update-KtavYad.ps1" -SelectInstallation -Mode online') } finally { $writer.Dispose() }
  $entry=$bootstrapArchive.CreateEntry('Update-from-ZIP.cmd')
  $writer=[IO.StreamWriter]::new($entry.Open(),[Text.Encoding]::ASCII)
  try { $writer.WriteLine('@echo off'); $writer.WriteLine('powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Update-KtavYad.ps1" -SelectInstallation -Mode local') } finally { $writer.Dispose() }
} finally { $bootstrapArchive.Dispose() }

# Generate a compact delta against the most recent published updater-enabled version.
# First release has no base, so full ZIP and manifest are sufficient.
if ($env:GITHUB_REF -ne 'refs/heads/main' -or -not $env:GH_TOKEN) { return }
$previousDir=Join-Path $env:RUNNER_TEMP 'ktavyad-previous-manifest'
New-Item -ItemType Directory -Force -Path $previousDir | Out-Null
& gh release download --repo $env:GITHUB_REPOSITORY --pattern 'update-manifest.json' --dir $previousDir --clobber
if ($LASTEXITCODE -ne 0) { Write-Host 'No prior updater-enabled release; full baseline only.'; return }
$old=Get-Content -LiteralPath (Join-Path $previousDir 'update-manifest.json') -Raw | ConvertFrom-Json
if ($old.schema -ne 1 -or $old.version -notmatch '^v1\.0\.\d+$' -or $old.version -eq $Version) { return }
$oldIndex=@{}
foreach ($f in $old.files) { $oldIndex[$f.path]=$f.sha256 }
$changed=@($files | Where-Object { $oldIndex[$_.path] -ne $_.sha256 })
$deltaPath=Join-Path $dist ("KtavYad-Update-from-"+$old.version+".zip")
$zip=[IO.Compression.ZipFile]::Open($deltaPath,[IO.Compression.ZipArchiveMode]::Create)
try {
  [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,$manifestPath,'KtavYad/update-manifest.json')
  foreach ($f in $changed) {
    [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,(Join-Path $root $f.path),('KtavYad/'+$f.path),[IO.Compression.CompressionLevel]::Optimal)
  }
  $entry=$zip.CreateEntry('KtavYad/update-base.txt')
  $writer=[IO.StreamWriter]::new($entry.Open())
  try { $writer.Write($old.version) } finally { $writer.Dispose() }
} finally { $zip.Dispose() }
Write-Host "Delta from $($old.version): $($changed.Count) files, $((Get-Item $deltaPath).Length) bytes"
