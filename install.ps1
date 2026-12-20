# Claude Process Watchdog 예약 작업을 등록하거나 제거한다. 관리자 권한은 필요 없다.
#
#   설치:  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
#   제거:  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall
#   주기:  -IntervalMinutes 30 (기본)
param(
  [switch]$Uninstall,
  [int]$IntervalMinutes = 30
)

$ErrorActionPreference = 'Stop'
$taskName = 'Claude Process Watchdog'

if ($Uninstall) {
  if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    "제거함: $taskName"
  } else {
    "등록된 작업 없음: $taskName"
  }
  return
}

$script = Join-Path $PSScriptRoot 'claude-watchdog.ps1'
if (-not (Test-Path $script)) { throw "claude-watchdog.ps1 없음: $script" }

# conhost --headless: 실행할 때 콘솔 창이 깜빡이지 않게 한다
$act = New-ScheduledTaskAction -Execute 'conhost.exe' -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
$trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$set = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$pr = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $taskName -Description "Claude가 띄운 프로세스가 오래 CPU를 쓰면 알림(종료하지 않음). 스크립트: $script" `
  -Action $act -Trigger $trg -Settings $set -Principal $pr -Force | Out-Null

"등록함: $taskName (${IntervalMinutes}분마다)"
"스크립트: $script"
"시험 알림: powershell -NoProfile -ExecutionPolicy Bypass -File `"$script`" -Test"
