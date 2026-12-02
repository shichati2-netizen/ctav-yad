param([string]$Root=$PSScriptRoot,[ValidateSet('online','local')][string]$Mode='local',[int]$AppPid=0,[int]$ServerPid=0,[string]$TestZip="",[switch]$SelectInstallation)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Net.Http
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12
if($SelectInstallation){
  $installPicker=New-Object Windows.Forms.OpenFileDialog
  $installPicker.Filter='KtavYad.exe|KtavYad.exe'
  $installPicker.Title='בחר את KtavYad.exe מתוך התוכנה שכבר קיימת במחשב'
  if($installPicker.ShowDialog() -ne 'OK'){return}
  $Root=Split-Path -Parent (Split-Path -Parent $installPicker.FileName)
}
$root=[IO.Path]::GetFullPath($Root).TrimEnd('\')
$manifestPath=Join-Path $root 'update-manifest.json'
$old=$null
if(Test-Path -LiteralPath $manifestPath){$old=Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json}
$current=if($old){[string]$old.version}else{'unknown'}
$form=New-Object Windows.Forms.Form
$form.Text='KtavYad - עדכון תוכנה'
$form.Size=New-Object Drawing.Size(600,270)
$form.StartPosition='CenterScreen';$form.RightToLeft='Yes';$form.RightToLeftLayout=$true
$form.FormBorderStyle='FixedDialog';$form.MaximizeBox=$false;$form.MinimizeBox=$false
$form.Font=New-Object Drawing.Font('Segoe UI',11)
$versions=New-Object Windows.Forms.Label
$versions.SetBounds(25,20,535,42);$versions.Text="גרסה נוכחית: $current"
$status=New-Object Windows.Forms.Label
$status.SetBounds(25,72,535,50);$status.Text='מתכונן לעדכון...'
$bar=New-Object Windows.Forms.ProgressBar
$bar.SetBounds(25,130,535,25);$bar.Minimum=0;$bar.Maximum=100
$pct=New-Object Windows.Forms.Label
$pct.SetBounds(25,160,535,27);$pct.Text='0%';$pct.TextAlign='MiddleCenter'
$close=New-Object Windows.Forms.Button
$close.SetBounds(25,190,120,32);$close.Text='סגור';$close.Enabled=$false
$form.Controls.AddRange(@($versions,$status,$bar,$pct,$close))
$script:busy=$true
$close.Add_Click({$form.Close()})
$form.Add_FormClosing({param($sender,$e) if($script:busy){$e.Cancel=$true}})
function Progress-Update([int]$percent,[string]$message){
  $bar.Value=[Math]::Max($bar.Value,[Math]::Min(100,$percent))
  $pct.Text="$($bar.Value)%";$status.Text=$message
  [Windows.Forms.Application]::DoEvents()
}
function Valid-Relative([string]$p){
  return ($p -match '^(Application/[^/].*|README-Model\.txt|Update-KtavYad\.ps1)$' -and
    $p -notmatch '[\\:\x00-\x1f<>|?*"]|(^|/)\.{1,2}(/|$)|//|[. ](/|$)|^Application/(models|KtavYad-Data|data|resources/runtime/data)(/|$)|(^|/)backbone\.fp16\.onnx$')
}
function Safe-Path([string]$relative,[string]$base){
  if(-not (Valid-Relative $relative)){throw "Unsafe managed path: $relative"}
  $target=[IO.Path]::GetFullPath((Join-Path $base ($relative.Replace('/','\'))))
  if(-not $target.StartsWith($base.TrimEnd('\')+'\',[StringComparison]::OrdinalIgnoreCase)){throw 'Path escapes update folder'}
  $parent=$target
  while($parent -and $parent.Length -ge $base.Length){
    $item=Get-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue
    if($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){throw "Reparse point: $parent"}
    if($parent -eq $base){break};$parent=Split-Path -Parent $parent
  }
  return $target
}
function File-SHA256([string]$filename){
  $hash=[Security.Cryptography.SHA256]::Create()
  $stream=[IO.File]::OpenRead($filename)
  try{return [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-','').ToLowerInvariant()}
  finally{$stream.Dispose();$hash.Dispose()}
}
function Read-ZipText($entry){
  if(-not $entry -or $entry.Length -gt 32MB){throw 'Missing or invalid update metadata'}
  $reader=[IO.StreamReader]::new($entry.Open())
  try{return $reader.ReadToEnd()}finally{$reader.Dispose()}
}
function Validate-Manifest($m){
  if($m.schema -ne 1 -or $m.version -notmatch '^v1\.0\.\d+$' -or -not $m.files){throw 'Invalid update manifest'}
  $idx=@{}
  foreach($f in $m.files){
    if($f.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $f.size -lt 0 -or $idx.ContainsKey([string]$f.path) -or -not (Valid-Relative $f.path)){throw 'Invalid file metadata'}
    $idx[[string]$f.path]=$f
  }
  if(-not $idx.ContainsKey('Application/KtavYad.exe') -or -not $idx.ContainsKey('Application/resources/runtime/server.js')){throw 'Incomplete application manifest'}
  return $idx
}
function Download-Asset($asset,[string]$dest){
  $uri=[Uri]$asset.browser_download_url
  if($uri.Scheme -ne 'https' -or $uri.Host -ne 'github.com' -or -not $uri.AbsolutePath.StartsWith('/shichati2-netizen/ctav-yad/releases/download/')){throw 'Unexpected release URL'}
  $client=[Net.Http.HttpClient]::new()
  $client.Timeout=[TimeSpan]::FromMinutes(30)
  $client.DefaultRequestHeaders.UserAgent.ParseAdd('KtavYad-Updater/1.0')
  try {
    $response=$client.GetAsync($uri,[Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    try{
      [void]$response.EnsureSuccessStatusCode()
      $inputStream=$response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
      $out=[IO.File]::Open($dest,[IO.FileMode]::CreateNew)
      try{
        $buffer=New-Object byte[] (256KB);$received=0L;$total=[long]$asset.size
        while(($n=$inputStream.Read($buffer,0,$buffer.Length)) -gt 0){
          $out.Write($buffer,0,$n);$received+=$n
          if($total -gt 0){Progress-Update ([int][Math]::Floor(40.0*$received/$total)) ("מוריד עדכון: {0:N1} / {1:N1} MB" -f ($received/1MB),($total/1MB))}
        }
        if($total -gt 0 -and $received -ne $total){throw 'Incomplete download'}
      }finally{$out.Dispose();$inputStream.Dispose()}
    }finally{$response.Dispose()}
  }finally{$client.Dispose()}
  if($asset.digest -match '^sha256:([a-f0-9]{64})$'){
    if((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $Matches[1]){throw 'Release download checksum mismatch'}
  }
}
function Run-Update{
  $work=Join-Path $root ('.update-'+[Guid]::NewGuid().ToString('N'))
  $archive=$null;$keepBackup=$false;$lock=$null
  try{
    if(-not (Test-Path -LiteralPath (Join-Path $root 'Application/KtavYad.exe'))){throw 'KtavYad application folder not found'}
    foreach($idToWait in @($AppPid,$ServerPid)){
      if($idToWait -gt 0){$proc=Get-Process -Id $idToWait -ErrorAction SilentlyContinue;if($proc -and -not $proc.WaitForExit(30000)){throw 'Close KtavYad before updating'}}
    }
    if(-not $TestZip){
      $exePath=Join-Path $root 'Application/KtavYad.exe'
      $running=@(Get-Process -Name KtavYad -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exePath })
      if($running.Count){throw 'סגור את תוכנת כתב יד לחלוטין והפעל את העדכון שוב.'}
    }
    $lockPath=Join-Path $root '.update.lock'
    $lock=[IO.File]::Open($lockPath,[IO.FileMode]::CreateNew,[IO.FileAccess]::ReadWrite,[IO.FileShare]::None)
    New-Item -ItemType Directory -Path $work | Out-Null
    if($TestZip){$zipPath=$TestZip}
    elseif($Mode -eq 'online'){
      Progress-Update 0 'בודק גרסה חדשה ב-GitHub...'
      $release=Invoke-RestMethod -Uri 'https://api.github.com/repos/shichati2-netizen/ctav-yad/releases/latest' -Headers @{'User-Agent'='KtavYad-Updater/1.0'} -TimeoutSec 30
      $targetVersion=[string]$release.tag_name
      if($targetVersion -notmatch '^v1\.0\.\d+$'){throw 'Unexpected release version'}
      $versions.Text="גרסה נוכחית: $current    |    גרסה חדשה: $targetVersion"
      if($current -match '^v1\.0\.\d+$' -and [version]$targetVersion.Substring(1) -le [version]$current.Substring(1)){
        Progress-Update 100 'כבר מותקנת הגרסה העדכנית.';return
      }
      $asset=$release.assets | Where-Object {$_.name -eq "KtavYad-Update-from-$current.zip"} | Select-Object -First 1
      if(-not $asset){$asset=$release.assets | Where-Object {$_.name -eq 'KtavYad-Windows.zip'} | Select-Object -First 1}
      if(-not $asset){throw 'No compatible update package in this release'}
      $answer=[Windows.Forms.MessageBox]::Show($form,("עדכון לגרסה $targetVersion — גודל הורדה: {0:N1} MB" -f ($asset.size/1MB)),'KtavYad',[Windows.Forms.MessageBoxButtons]::OKCancel)
      if($answer -ne 'OK'){Progress-Update 0 'העדכון בוטל.';return}
      $zipPath=Join-Path $work 'download.zip'
      Download-Asset $asset $zipPath
    }else{
      $picker=New-Object Windows.Forms.OpenFileDialog
      $picker.Filter='KtavYad update (*.zip)|*.zip';$picker.Title='בחר קובץ ZIP של גרסה חדשה'
      if($picker.ShowDialog($form) -ne 'OK'){Progress-Update 0 'העדכון בוטל.';return}
      $zipPath=$picker.FileName
    }
    Progress-Update 40 'קורא את רשימת קובצי העדכון...'
    $archive=[IO.Compression.ZipFile]::OpenRead($zipPath)
    $new=Read-ZipText ($archive.GetEntry('KtavYad/update-manifest.json')) | ConvertFrom-Json
    $newIdx=Validate-Manifest $new
    $oldIdx=if($old){Validate-Manifest $old}else{@{}}
    $versions.Text="גרסה נוכחית: $current    |    גרסה חדשה: $($new.version)"
    if($Mode -eq 'online' -and $new.version -ne $targetVersion){throw 'Release and manifest versions differ'}
    if($current -match '^v1\.0\.\d+$' -and [version]$new.version.Substring(1) -le [version]$current.Substring(1)){throw 'Update must be newer than the installed version'}
    if($Mode -eq 'local' -and -not $TestZip){
      $answer=[Windows.Forms.MessageBox]::Show($form,"לעדכן מגרסה $current לגרסה $($new.version)?",'KtavYad',[Windows.Forms.MessageBoxButtons]::OKCancel)
      if($answer -ne 'OK'){$status.Text='העדכון בוטל.';return}
    }
    $baseEntry=$archive.GetEntry('KtavYad/update-base.txt')
    if($baseEntry -and (Read-ZipText $baseEntry).Trim() -ne $current){throw 'This differential update requires a different base version. Use the full ZIP.'}
    $stage=Join-Path $work 'stage';$backup=Join-Path $work 'backup'
    New-Item -ItemType Directory -Path $stage,$backup | Out-Null
    $changes=New-Object 'System.Collections.Generic.List[object]'
    $i=0;$count=$new.files.Count
    foreach($f in $new.files){
      $i++
      $dest=[IO.Path]::GetFullPath((Join-Path $root ($f.path.Replace('/','\'))))
      $same=$false
      if([IO.File]::Exists($dest)){
        $item=[IO.FileInfo]::new($dest)
        if($item.Length -eq $f.size){$same=((File-SHA256 $dest) -eq $f.sha256)}
      }
      if(-not $same){
        [void](Safe-Path $f.path $root)
        $entry=$archive.GetEntry('KtavYad/'+$f.path)
        if(-not $entry -or $entry.Length -ne $f.size){throw "Missing changed file $($f.path). Use full ZIP to repair the installation."}
        $changes.Add($f)
      }
      if($i%50 -eq 0 -or $i -eq $count){Progress-Update (40+[int][Math]::Floor(25.0*$i/$count)) "בודק קבצים: $i / $count"}
    }
    $removed=@($oldIdx.Keys | Where-Object {-not $newIdx.ContainsKey($_)})
    $i=0
    foreach($f in $changes){
      $i++
      $dest=Safe-Path $f.path $stage
      New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
      [IO.Compression.ZipFileExtensions]::ExtractToFile($archive.GetEntry('KtavYad/'+$f.path),$dest,$false)
      if((Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $f.sha256){throw "Corrupt update file: $($f.path)"}
      if($i%10 -eq 0 -or $i -eq $changes.Count){Progress-Update (65+[int][Math]::Floor(20.0*$i/[Math]::Max(1,$changes.Count))) "מחלץ רק קבצים שהשתנו: $i / $($changes.Count)"}
    }
    $archive.Dispose();$archive=$null
    Progress-Update 85 "מתקין $($changes.Count) קבצים חדשים או מעודכנים..."
    $actions=New-Object 'System.Collections.Generic.List[object]'
    try{
      $i=0;$total=[Math]::Max(1,$changes.Count+$removed.Count)
      foreach($rel in (@($changes | ForEach-Object {$_.path})+@($removed))){
        $dest=Safe-Path $rel $root;$saved=Safe-Path $rel $backup
        $record=[pscustomobject]@{dest=$dest;saved=$saved;had=$false;added=$false}
        $actions.Add($record)
        if(Test-Path -LiteralPath $dest -PathType Leaf){
          New-Item -ItemType Directory -Force -Path (Split-Path -Parent $saved) | Out-Null
          [IO.File]::Move($dest,$saved);$record.had=$true
        }
        if($newIdx.ContainsKey($rel)){
          $incoming=Safe-Path $rel $stage
          New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
          [IO.File]::Move($incoming,$dest);$record.added=$true
        }
        $i++;if($i%10 -eq 0 -or $i -eq $total){Progress-Update (85+[int][Math]::Floor(14.0*$i/$total)) "מעדכן קבצים: $i / $total"}
      }
      $tempManifest=Join-Path $work 'new-manifest.json'
      $new | ConvertTo-Json -Depth 6 -Compress | Set-Content -LiteralPath $tempManifest -Encoding UTF8
      if(Test-Path -LiteralPath $manifestPath){[IO.File]::Replace($tempManifest,$manifestPath,(Join-Path $backup 'old-manifest.json'))}
      else{[IO.File]::Move($tempManifest,$manifestPath)}
    }catch{
      $failure=$_
      for($j=$actions.Count-1;$j -ge 0;$j--){
        try{
          $a=$actions[$j]
          if($a.added){[IO.File]::Delete($a.dest)}
          if($a.had){[IO.File]::Move($a.saved,$a.dest)}
        }catch{$keepBackup=$true}
      }
      throw $failure
    }
    Progress-Update 100 "העדכון הושלם! $($new.version) — עודכנו $($changes.Count) קבצים בלבד. ניתן להפעיל מחדש."
  }catch{
    $status.Text="העדכון נכשל: "+$_.Exception.Message
    if($keepBackup){$status.Text+=" — גיבוי לשחזור: $backup"}
    if($TestZip){throw}
    [Windows.Forms.MessageBox]::Show($form,$status.Text,'KtavYad - שגיאה') | Out-Null
  }finally{
    if($archive){$archive.Dispose()}
    if(-not $keepBackup -and (Test-Path -LiteralPath $work)){Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue}
    if($lock){$lock.Dispose();Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue}
    $script:busy=$false;$close.Enabled=$true
  }
}
if($TestZip){Run-Update;return}
$form.Add_Shown({Run-Update})
[void]$form.ShowDialog()
