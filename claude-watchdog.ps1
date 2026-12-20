# Claude가 띄운 프로세스 중 오래 CPU를 계속 쓰는 것을 찾아 Windows 알림으로 알린다.
# 알림만 보내고 아무것도 종료하지 않는다. 같은 프로세스는 한 번만 알린다.
# 작업 스케줄러 'Claude Process Watchdog'가 30분마다 실행한다.
#
#   -Test        알림이 뜨는지 시험 알림 한 번 보내기
#   -DryRun      알림 없이 후보 목록만 출력(기준값을 낮춰 감지 시험할 때 사용)
param(
  [double]$MinHours = 2,     # 이 시간 이상 실행 중인 프로세스만 본다
  [double]$MinCores = 0.5,   # 측정 구간 동안 코어 이 개수 이상을 쓰면 알린다
  [int]$SampleSec = 20,
  [switch]$Test,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$dir = $PSScriptRoot
$stateFile = Join-Path $dir 'notified.json'
$logFile = Join-Path $dir 'watchdog.log'

function Write-Log([string]$msg) {
  "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $msg" | Out-File -FilePath $logFile -Append -Encoding utf8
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

  # claude.exe(데스크톱 앱 또는 Claude Code)의 자손인지 확인. 부모 PID 재사용은 생성 시각으로 거른다.
  function Get-ClaudeAncestor($p) {
    $cur = $p
    for ($i = 0; $i -lt 20; $i++) {
      $par = $byPid[[int]$cur.ParentProcessId]
      if (-not $par -or $par.CreationDate -gt $cur.CreationDate) { return $null }
      if ($par.Name -eq 'claude.exe') { return $par }
      $cur = $par
    }
    return $null
  }

  $now = Get-Date
  $skip = 'claude.exe', 'conhost.exe', 'msedgewebview2.exe'
  $cands = foreach ($p in $all) {
    if ($p.Name -in $skip) { continue }
    if (($now - $p.CreationDate).TotalHours -lt $MinHours) { continue }
    if (Get-ClaudeAncestor $p) { $p }
  }

  $hits = @()
  if ($cands) {
    $ids = @($cands | ForEach-Object { [int]$_.ProcessId })
    $t0 = @{}; Get-Process -Id $ids -ErrorAction SilentlyContinue | ForEach-Object { $t0[$_.Id] = $_.CPU }
    $s0 = Get-Date
    Start-Sleep -Seconds $SampleSec
    $sec = ((Get-Date) - $s0).TotalSeconds
    foreach ($gp in (Get-Process -Id $ids -ErrorAction SilentlyContinue)) {
      if (-not $t0.ContainsKey($gp.Id) -or $null -eq $gp.CPU) { continue }
      $cores = ($gp.CPU - $t0[$gp.Id]) / $sec
      $p = $byPid[$gp.Id]
      $hours = ($now - $p.CreationDate).TotalHours
      $avg = $gp.CPU / ($hours * 3600)
      $hits += [pscustomobject]@{
        Pid = $gp.Id; Name = $p.Name; Hours = [math]::Round($hours, 1)
        Cores = [math]::Round($cores, 2); AvgCores = [math]::Round($avg, 2)
        Key = "$($gp.Id)|$($p.CreationDate.Ticks)"
        Cmd = ($p.CommandLine -replace '\s+', ' ') -replace '^(.{120}).*', '$1…'
      }
    }
  }

  if ($DryRun) { $hits | Sort-Object Cores -Descending | Format-Table Pid, Name, Hours, Cores, AvgCores, Cmd -AutoSize | Out-String -Width 250; return }

  # 측정 구간과 실행 기간 평균 모두 기준을 넘을 때만(잠깐 튄 것은 제외)
  $bad = @($hits | Where-Object { $_.Cores -ge $MinCores -and $_.AvgCores -ge ($MinCores / 2) })

  $state = @{}
  if (Test-Path $stateFile) { (Get-Content $stateFile -Raw -Encoding utf8 | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } }
  $alive = @{}; foreach ($p in $all) { $alive["$($p.ProcessId)|$($p.CreationDate.Ticks)"] = $true }
  foreach ($k in @($state.Keys)) { if (-not $alive[$k]) { $state.Remove($k) } }

  $new = @($bad | Where-Object { -not $state.ContainsKey($_.Key) })
  if ($new.Count -gt 0) {
    $body = ($new | Select-Object -First 3 | ForEach-Object {
        "$($_.Name) (PID $($_.Pid)) · $($_.Hours)시간째 · 코어 $($_.Cores)개"
      }) -join "`n"
    $body += "`n작업 중이 아니면 작업 관리자에서 종료하세요. Claude에게 '남은 프로세스 확인해줘'라고 해도 됩니다."
    Send-Toast 'Claude가 띄운 프로세스가 CPU를 계속 쓰고 있습니다' $body
    foreach ($h in $new) { $state[$h.Key] = $now.ToString('s') }
  }
  ($state | ConvertTo-Json) | Out-File -FilePath $stateFile -Encoding utf8

  Write-Log ("checked {0} long-running, flagged {1}, notified {2}{3}" -f @($cands).Count, $bad.Count, $new.Count,
    $(if ($bad) { ': ' + (($bad | ForEach-Object { "$($_.Name)#$($_.Pid) $($_.Cores)c $($_.Hours)h" }) -join ', ') } else { '' }))
}
catch {
  Write-Log "ERROR $($_.Exception.Message)"
}

# 로그는 최근 500줄만 남긴다
if (Test-Path $logFile) { $l = Get-Content $logFile -Encoding utf8; if ($l.Count -gt 500) { $l | Select-Object -Last 500 | Out-File $logFile -Encoding utf8 } }
