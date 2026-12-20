# claude-process-watchdog

Claude(데스크톱 앱, Claude Code)가 작업 중 띄운 프로세스가 작업 뒤에도 남아 CPU를 계속 쓰는 문제를 막기 위한 두 가지 장치.

1. **작업 규칙**: `~/.claude/CLAUDE.md`에 붙여 넣는 규칙 블록. Claude가 띄운 프로세스를 작업 끝에 정리하게 함
2. **감시 알림**: 30분마다 Claude 하위 프로세스를 확인해, 2시간 넘게 CPU를 계속 쓰거나 부모 Claude가 종료된 뒤 메모리를 잡고 남은 것이 있으면 Windows 알림을 띄우는 PowerShell 스크립트. 종료는 하지 않음

*A small Windows watchdog that notifies you when a process spawned by Claude Desktop / Claude Code keeps burning CPU for hours (even while its Claude session is still alive) or is left orphaned holding memory, plus a `CLAUDE.md` rule block that tells Claude to clean up after itself.*

### 기존 도구와 다른 점

[cc-reaper](https://github.com/thequert/cc-reaper), [zclean](https://github.com/TheStack-ai/zclean) 같은 도구는 세션이 끝나 부모가 사라진 고아 프로세스를 찾아 정리함. 이 저장소의 두 사례는 Claude가 켜져 있는 상태에서 하위 프로세스만 멈춘 경우라 고아 기준에 걸리지 않음

| 항목 | 고아 정리 도구 | 이 도구 |
| --- | --- | --- |
| 잡는 경우 | 부모 세션이 사라진 프로세스 | 부모가 살아 있어도 오래 CPU를 쓰는 프로세스 + 부모가 사라진 뒤 메모리를 잡은 프로세스 |
| 처리 | 자동 종료 또는 확인 후 종료 | 알림만 |
| 대상 | 터미널 사용자(셸, npm) | Windows, PowerShell만 있으면 됨 |

## 배경

쿨러 소리가 커져서 확인해 보니 두 번 모두 Claude가 띄운 프로세스가 남아 있었음

| 항목 | 사례 1 | 사례 2 |
| --- | --- | --- |
| 남은 프로세스 | node(Vite 개발 서버) 1개 | PowerShell 2개 |
| 띄운 주체 | Claude 데스크톱 앱 미리보기 | Claude Code의 Word COM 자동화 명령 |
| 지속 시간 | 약 9시간 | 약 46시간 |
| CPU 점유 | 코어 약 2.7개 | 코어 1개씩, 합계 2개 |
| 작업 관리자 부하 | 46~47% → 정리 후 1~8% | 22~40% → 정리 후 2~8% |
| 백신 부하 | 영향 없음(0.08%) | Kaspersky 6.8% → 정리 후 0.07% |
| 멈춘 이유 | 파일 감시 루프로 추정(초당 기타 I/O 약 15만 회) | 숨겨진 Word 창의 "다시 열기" 대화상자에 COM 호출이 막힘. Word만 강제 종료되고 PowerShell은 남음 |

- 공통 원인: Claude가 명령의 결과만 받고, 그 명령이 띄운 프로세스가 끝났는지는 확인하지 않음
- 단일 프로세스 점유율이 2~10%로 작게 보여 작업 관리자에서 눈에 잘 띄지 않음. 28스레드 CPU에서 10%는 코어 약 3개
- CPU 클럭이 기본의 2.2~2.4배로 올라가 발열과 팬 소음이 커짐
- 사례 2는 멈춘 PowerShell이 반복하는 동작을 백신이 계속 검사하면서 백신 부하까지 함께 올라감. PowerShell을 끄자 백신 부하도 바로 0에 가깝게 내려감
- 사례 1의 초당 15만 회 I/O는 파일 정보 조회 호출이었고 실제 디스크 읽기, 쓰기는 0이었음(SSD 영향 없음)

## 구성

| 파일 | 내용 |
| --- | --- |
| `claude-watchdog.ps1` | 감시 스크립트. `-Test` 시험 알림, `-DryRun` 후보 목록만 출력 |
| `install.ps1` | 작업 스케줄러 등록과 제거(`-Uninstall`) |
| `CLAUDE-rules.md` | `~/.claude/CLAUDE.md`에 붙여 넣을 규칙 블록 |

## 설치(Windows 10/11)

```powershell
git clone https://github.com/blueknight0/claude-process-watchdog.git
cd claude-process-watchdog
powershell -NoProfile -ExecutionPolicy Bypass -File .\claude-watchdog.ps1 -Test   # 알림이 뜨는지 확인
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1                 # 30분 주기 작업 등록
```

- 관리자 권한 불필요. 현재 사용자 계정으로 등록됨
- 스크립트를 옮기면 `install.ps1`을 다시 실행해야 함(등록된 경로가 바뀜)
- 제거: `powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall`
- 기록: 스크립트 폴더의 `watchdog.log`(최근 500줄 유지)

규칙 블록은 `CLAUDE-rules.md` 내용을 `~/.claude/CLAUDE.md`(Windows는 `C:\Users\<사용자>\.claude\CLAUDE.md`) 끝에 붙여 넣으면 됨. 새로 여는 세션부터 적용됨

## 동작 방식

1. `claude.exe`(데스크톱 앱 또는 Claude Code)의 자손 프로세스를 부모 PID를 따라 찾음. PID 재사용은 생성 시각으로 거름
2. 찾은 자손을 `tracked.json`에 기록함. Windows는 부모가 종료되면 계보가 끊기므로, 다음 점검부터는 기록에 있는 프로세스와 그 자손을 고아로 계속 봄
3. 실행한 지 `MinHours`(기본 2시간) 이상인 것만 남김
4. 20초 동안 측정해 아래 중 하나면 알림 대상으로 봄
   - CPU: 코어 `MinCores`(기본 0.5개) 이상, 실행 기간 평균도 그 절반 이상
   - 메모리: 고아이면서 `MinMemoryMB`(기본 500MB) 이상. 부모가 살아 있는 개발 서버는 메모리를 많이 쓰는 것이 정상이라 제외
5. 같은 프로세스는 한 번만 알림. 정상적으로 오래 도는 작업이면 무시하면 됨

```powershell
# 기준값을 낮춰 지금 감지되는 후보만 보기(알림 없음)
powershell -NoProfile -ExecutionPolicy Bypass -File .\claude-watchdog.ps1 -MinHours 0 -SampleSec 5 -DryRun
```

## 한계

- 알림만 보냄. 몇 시간 걸리는 정상 작업과 멈춘 프로세스를 자동으로 구분할 수 없어서 자동 종료는 넣지 않음
- 발견까지 최대 2시간 30분(기준 2시간 + 주기 30분)
- Windows 전용. 방해 금지 모드에서는 알림이 화면에 뜨지 않고 알림 센터에만 쌓임
- 고아 추적은 부모가 살아 있을 때 한 번 이상 점검된 프로세스만 가능함. 설치 전에 이미 고아가 된 것, 점검 주기(30분)보다 짧게 살다 부모가 먼저 종료된 것은 못 봄
- `claude.exe` 이름으로 프로세스 계보를 판단함. 실행 파일 이름이 바뀌면 `$skip`과 `Get-ClaudeOrigin`을 고쳐야 함

## 라이선스

MIT
