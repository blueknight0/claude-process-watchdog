# Claude가 띄운 프로세스 중 오래 남아 자원을 쓰는 것을 찾아 Windows 알림으로 알린다.
# 알림만 보내고 아무것도 종료하지 않는다. 같은 프로세스는 한 번만 알린다.
# 작업 스케줄러 'Claude Process Watchdog'가 30분마다 실행한다.
#
# 알림 기준(둘 다 MinHours 이상 실행 중인 것만)
#   - CPU: 측정 구간에 코어 MinCores개 이상, 실행 기간 평균도 그 절반 이상
#   - 메모리: 부모 Claude가 이미 종료된 고아이면서 메모리 MinMemoryMB 이상
#
# Windows는 부모가 종료되면 계보를 따라갈 수 없으므로, 점검 때마다 Claude 하위 프로세스를
# tracked.json에 기록해 두고 부모가 사라진 뒤에도 기록된 프로세스와 그 자손을 계속 본다.
#
#   -Test        알림이 뜨는지 시험 알림 한 번 보내기
#   -DryRun      알림 없이 후보 목록만 출력(기준값을 낮춰 감지 시험할 때 사용). 계보 기록은 갱신함
param(
  [double]$MinHours = 2,       # 이 시간 이상 실행 중인 프로세스만 본다
  [double]$MinCores = 0.5,     # 측정 구간 동안 코어 이 개수 이상을 쓰면 알린다
  [int]$MinMemoryMB = 500,     # 고아 프로세스가 이 메모리 이상을 잡고 있으면 알린다
  [int]$SampleSec = 20,
  [switch]$Test,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$stateFile = Join-Path $dir 'notified.json'
$trackFile = Join-Path $dir 'tracked.json'
$logFile = Join-Path $dir 'watchdog.log'

function Write-Log([string]$msg) {
  "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8
}

function Read-Map([string]$path) {
  $m = @{}
  if (Test-Path $path) {
    $j = Get-Content $path -Raw -Encoding utf8 | ConvertFrom-Json
    if ($j) { $j.PSObject.Properties | ForEach-Object { $m[$_.Name] = $_.Value } }
  }
  return $m
}

function Send-Toast([string]$title, [string]$body) {
  [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] > $null
  [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] > $null
  $esc = { param($s) [System.Security.SecurityElement]::Escape($s) }
  $lines = ($body -split "`n" | ForEach-Object { "<text>$(& $esc $_)</text>" }) -join ''
  $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
  $xml.LoadXml("<toast scenario='reminder'><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text>$lines</binding></visual><actions><action content='확인' arguments='dismiss' activationType='system'/></actions></toast>")
  $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
  [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
}

if ($Test) {
  Send-Toast 'Claude 프로세스 감시: 시험 알림' "이 알림이 보이면 감시 작업 알림이 정상입니다."
  Write-Log 'test toast sent'
  return
}

try {
  $all = Get-CimInstance Win32_Process
  $byPid = @{}
  foreach ($p in $all) { $byPid[[int]$p.ProcessId] = $p }
  $keyOf = { param($p) "$($p.ProcessId)|$($p.CreationDate.Ticks)" }
  $alive = @{}; foreach ($p in $all) { $alive[(& $keyOf $p)] = $true }

  # 이전 점검에서 Claude 하위로 확인된 프로세스(아직 살아 있는 것만)
  $tracked = Read-Map $trackFile
  foreach ($k in @($tracked.Keys)) { if (-not $alive[$k]) { $tracked.Remove($k) } }

  # Claude 출신인지 판정. 부모 PID 재사용은 생성 시각으로 거른다.
  #   Live   = 조상 중에 지금 살아 있는 claude.exe가 있음
  #   Orphan = 계보가 끊겼지만 자신 또는 조상이 tracked에 있음(부모 Claude가 종료된 경우)
  function Get-ClaudeOrigin($p) {
    $seen = $tracked.ContainsKey((& $keyOf $p))
    $cur = $p
    for ($i = 0; $i -lt 20; $i++) {
      $par = $byPid[[int]$cur.ParentProcessId]
      if (-not $par -or $par.CreationDate -gt $cur.CreationDate) { break }
      if ($par.Name -eq 'claude.exe') { return 'Live' }
      if ($tracked.ContainsKey((& $keyOf $par))) { $seen = $true }
      $cur = $par
    }
    if ($seen) { return 'Orphan' }
    return $null
  }

  $now = Get-Date
  $skip = 'claude.exe', 'conhost.exe', 'msedgewebview2.exe'
  $origin = @{}
  foreach ($p in $all) {
    if ($p.Name -in $skip) { continue }
    $o = Get-ClaudeOrigin $p
    if ($o) {
      $origin[[int]$p.ProcessId] = $o
      $k = & $keyOf $p
      if (-not $tracked.ContainsKey($k)) { $tracked[$k] = $p.Name }
    }
  }
  ($tracked | ConvertTo-Json) | Out-File -FilePath $trackFile -Encoding utf8

  $cands = @($all | Where-Object { $origin.ContainsKey([int]$_.ProcessId) -and ($now - $_.CreationDate).TotalHours -ge $MinHours })

  $hits = @()
  if ($cands.Count -gt 0) {
    $ids = @($cands | ForEach-Object { [int]$_.ProcessId })
    $t0 = @{}; Get-Process -Id $ids -ErrorAction SilentlyContinue | ForEach-Object { $t0[$_.Id] = $_.CPU }
    $s0 = Get-Date
    Start-Sleep -Seconds $SampleSec
    $sec = ((Get-Date) - $s0).TotalSeconds
    foreach ($gp in (Get-Process -Id $ids -ErrorAction SilentlyContinue)) {
      if (-not $t0.ContainsKey($gp.Id)) { continue }
      $p = $byPid[$gp.Id]
      $hours = ($now - $p.CreationDate).TotalHours
      $cpu = if ($null -ne $gp.CPU) { $gp.CPU } else { 0 }
      $cores = ($cpu - [double]$t0[$gp.Id]) / $sec
      $avg = $cpu / [math]::Max($hours * 3600, 1)
      $hits += [pscustomobject]@{
        Pid = $gp.Id; Name = $p.Name; Origin = $origin[$gp.Id]; Hours = [math]::Round($hours, 1)
        Cores = [math]::Round($cores, 2); AvgCores = [math]::Round($avg, 2)
        MemMB = [int]($gp.WorkingSet64 / 1MB)
        Key = & $keyOf $p
        Cmd = ($p.CommandLine -replace '\s+', ' ') -replace '^(.{120}).*', '$1…'
      }
    }
  }

  # 잠깐 튄 CPU는 제외(실행 기간 평균도 기준 절반 이상). 메모리는 부모가 사라진 고아에만 적용
  foreach ($h in $hits) {
    $r = @()
    if ($h.Cores -ge $MinCores -and $h.AvgCores -ge ($MinCores / 2)) { $r += "코어 $($h.Cores)개" }
    if ($h.Origin -eq 'Orphan' -and $h.MemMB -ge $MinMemoryMB) { $r += "메모리 $($h.MemMB)MB" }
    $h | Add-Member -NotePropertyName Reason -NotePropertyValue ($r -join ', ')
  }

  if ($DryRun) { $hits | Sort-Object Cores -Descending | Format-Table Pid, Name, Origin, Hours, Cores, AvgCores, MemMB, Reason, Cmd -AutoSize | Out-String -Width 260; return }

  $bad = @($hits | Where-Object { $_.Reason })

  $state = Read-Map $stateFile
  foreach ($k in @($state.Keys)) { if (-not $alive[$k]) { $state.Remove($k) } }

  $new = @($bad | Where-Object { -not $state.ContainsKey($_.Key) })
  if ($new.Count -gt 0) {
    $body = ($new | Select-Object -First 3 | ForEach-Object {
        $tag = if ($_.Origin -eq 'Orphan') { ', 부모 종료됨' } else { '' }
        "$($_.Name) (PID $($_.Pid)) · $($_.Hours)시간째 · $($_.Reason)$tag"
      }) -join "`n"
    $body += "`n작업 중이 아니면 작업 관리자에서 종료하세요. Claude에게 '남은 프로세스 확인해줘'라고 해도 됩니다."
    Send-Toast 'Claude가 띄운 프로세스가 오래 남아 있습니다' $body
    foreach ($h in $new) { $state[$h.Key] = $now.ToString('s') }
  }
  ($state | ConvertTo-Json) | Out-File -FilePath $stateFile -Encoding utf8

  Write-Log ("tracked {0}, checked {1} long-running, flagged {2}, notified {3}{4}" -f $tracked.Count, $cands.Count, $bad.Count, $new.Count,
    $(if ($bad) { ': ' + (($bad | ForEach-Object { "$($_.Name)#$($_.Pid) $($_.Origin) $($_.Reason) $($_.Hours)h" }) -join '; ') } else { '' }))
}
catch {
  Write-Log "ERROR $($_.Exception.Message)"
}

# 로그는 최근 500줄만 남긴다
if (Test-Path $logFile) { $l = Get-Content $logFile -Encoding utf8; if ($l.Count -gt 500) { $l | Select-Object -Last 500 | Out-File $logFile -Encoding utf8 } }
