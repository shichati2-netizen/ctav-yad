$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root=Join-Path $env:RUNNER_TEMP ('ktavyad-updater-test-'+[guid]::NewGuid().ToString('N'))
$install=Join-Path $root 'install'
$new=Join-Path $root 'new'
function Put($base,$rel,$value){
  $file=Join-Path $base $rel
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $file) | Out-Null
  [IO.File]::WriteAllText($file,$value)
}
function Manifest($base,$ver,$paths){
  $files=@(foreach($p in $paths){
    $f=Get-Item -LiteralPath (Join-Path $base $p)
    @{path=$p;size=$f.Length;sha256=(Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()}
  })
  @{schema=1;version=$ver;files=$files} | ConvertTo-Json -Depth 5 -Compress | Set-Content -LiteralPath (Join-Path $base 'update-manifest.json') -Encoding utf8
}
function Zip($zipPath,$base,$paths,$from){
  $zip=[IO.Compression.ZipFile]::Open($zipPath,[IO.Compression.ZipArchiveMode]::Create)
  try{
    foreach($p in @($paths)+@('update-manifest.json')){
      [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip,(Join-Path $base $p),('KtavYad/'+$p))
    }
    if($from){
      $entry=$zip.CreateEntry('KtavYad/update-base.txt')
      $writer=[IO.StreamWriter]::new($entry.Open())
      try{$writer.Write($from)}finally{$writer.Dispose()}
    }
  }finally{$zip.Dispose()}
}
$exe='Application/KtavYad.exe'
$server='Application/resources/runtime/server.js'
$unchanged='Application/resources/runtime/node_modules/keep.js'
$removed='Application/resources/runtime/obsolete.js'
$added='Application/resources/runtime/new.js'
$model='Application/models/mishkefet/backbone.fp16.onnx'
$data='Application/KtavYad-Data/database/user.txt'
try{
  Put $install $exe 'old exe';Put $install $server 'old server';Put $install $unchanged 'unchanged';Put $install $removed 'obsolete'
  Put $install $model 'user model';Put $install $data 'user data'
  Manifest $install 'v1.0.100' @($exe,$server,$unchanged,$removed)
  Put $new $exe 'new exe';Put $new $server 'new server';Put $new $unchanged 'unchanged';Put $new $added 'new file'
  Manifest $new 'v1.0.101' @($exe,$server,$unchanged,$added)
  $before=(Get-Item (Join-Path $install $unchanged)).LastWriteTimeUtc
  $delta=Join-Path $root 'delta.zip'
  Zip $delta $new @($exe,$server,$added) 'v1.0.100'
  & (Join-Path $PSScriptRoot 'Update-KtavYad.ps1') -Root $install -TestZip $delta
  if([IO.File]::ReadAllText((Join-Path $install $exe)) -ne 'new exe'){throw 'EXE not updated'}
  if([IO.File]::ReadAllText((Join-Path $install $server)) -ne 'new server'){throw 'Server not updated'}
  if([IO.File]::ReadAllText((Join-Path $install $added)) -ne 'new file'){throw 'New file missing'}
  if(Test-Path (Join-Path $install $removed)){throw 'Obsolete file not removed'}
  if((Get-Item (Join-Path $install $unchanged)).LastWriteTimeUtc -ne $before){throw 'Unchanged file was replaced'}
  if([IO.File]::ReadAllText((Join-Path $install $model)) -ne 'user model' -or [IO.File]::ReadAllText((Join-Path $install $data)) -ne 'user data'){throw 'User data or model altered'}
  if((Get-Content (Join-Path $install 'update-manifest.json') -Raw | ConvertFrom-Json).version -ne 'v1.0.101'){throw 'Version not updated'}
  Put $new $exe 'broken'
  Manifest $new 'v1.0.102' @($exe,$server,$unchanged,$added)
  Put $new $exe 'tamper'
  $bad=Join-Path $root 'bad.zip';Zip $bad $new @($exe) 'v1.0.101'
  $failed=$false
  try{& (Join-Path $PSScriptRoot 'Update-KtavYad.ps1') -Root $install -TestZip $bad}catch{$failed=$true}
  if(-not $failed -or [IO.File]::ReadAllText((Join-Path $install $exe)) -ne 'new exe'){throw 'Corrupt ZIP was not safely rejected'}
  # Existing portable installation without any updater or manifest.
  $legacy=Join-Path $root 'legacy'
  Put $legacy $exe 'legacy exe';Put $legacy $server 'old server';Put $legacy $unchanged 'unchanged'
  Put $legacy $model 'legacy model';Put $legacy $data 'legacy data'
  Put $new $exe 'new exe'
  Manifest $new 'v1.0.101' @($exe,$server,$unchanged,$added)
  $full=Join-Path $root 'full.zip'
  Zip $full $new @($exe,$server,$unchanged,$added) ''
  $legacyBefore=(Get-Item (Join-Path $legacy $unchanged)).LastWriteTimeUtc
  & (Join-Path $PSScriptRoot 'Update-KtavYad.ps1') -Root $legacy -TestZip $full
  if((Get-Content (Join-Path $legacy 'update-manifest.json') -Raw | ConvertFrom-Json).version -ne 'v1.0.101'){throw 'Legacy update did not establish version manifest'}
  if([IO.File]::ReadAllText((Join-Path $legacy $exe)) -ne 'new exe' -or [IO.File]::ReadAllText((Join-Path $legacy $model)) -ne 'legacy model' -or [IO.File]::ReadAllText((Join-Path $legacy $data)) -ne 'legacy data'){throw 'Legacy update failed or changed local data'}
  if((Get-Item (Join-Path $legacy $unchanged)).LastWriteTimeUtc -ne $legacyBefore){throw 'Legacy unchanged file was replaced'}
  Write-Host 'Legacy upgrade fixture passed without any preinstalled updater or manifest.'
  Write-Host 'Incremental updater fixture passed: changes, unchanged files, obsolete files, model, data, version, corrupt ZIP.'
}finally{Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue}
