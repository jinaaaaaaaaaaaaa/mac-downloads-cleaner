# Mac Downloads Cleaner

macOS 다운로드 폴더에 반복해서 쌓이는 **내용이 같은 파일을 정리하는 개인 자동화 도구**입니다. 파일 크기 → SHA-256 → 실제 바이트 비교로 중복을 확인하고, 신뢰할 수 있는 수신 날짜로 최신 파일 하나를 남깁니다. 기본 실행은 파일을 변경하지 않는 dry-run입니다.

## 제작 배경

같은 자료를 다시 다운로드하면 숫자가 붙은 사본이 쌓여 어떤 파일을 남길지 반복해서 확인해야 합니다. 파일명이나 생성 시각만으로 판단하면 내용이 다른 파일을 지우거나, 원본의 날짜가 보존된 새 다운로드를 오래된 파일로 오인할 수 있습니다. 이 프로젝트는 내용과 수신 메타데이터를 함께 확인하고, 판단이 불확실하면 파일을 보존하는 방식으로 이 반복 작업을 자동화합니다.

확장자별 폴더 분류·이동 도구는 아닙니다. 정리 대상은 macOS 휴지통으로 이동하며 영구 삭제나 휴지통 비우기는 하지 않습니다. 용량 절감률·시간 절감량은 측정하지 않았습니다.

## 주요 기능

- 같은 내용의 파일 중 최신 수신 파일 보존, 나머지 휴지통 이동
- 같은 폴더·동일 내용 그룹에 원래 이름이 있었을 때만 `report (1).pdf`, `report 2.pdf` 등의 자동 숫자 접미사 제거
- 선택적으로 7일 이상 된 일반 파일 형태의 `.dmg`·`.pkg` 정리. 공개 설정은 **OFF**
- JSONL 로그, JSON 결과, 한국어 Markdown dry-run 보고서
- 메타데이터 기반 SHA-256 캐시, 동일 대상의 중복 실행 방지 잠금
- launchd 호출과 일별 성공 기록을 결합한 예약 실행
- 선택적으로 무음 macOS 결과 알림. 알림 실패는 정리 성공 기록과 분리

## 동작 원리

1. 기본적으로 `~/Downloads` 바로 아래 항목만 검사합니다. 숨김 파일, 폴더·패키지, 심볼릭 링크, 하드 링크, 불변 파일, 클라우드 placeholder, 다운로드 임시 파일과 대응 보조파일이 있는 항목을 제외합니다.
2. 수정·생성·수신 시각이 최근 600초 이내인 파일을 보존합니다. 수신 속성 조회 실패·잘못된 날짜도 보수적으로 제외합니다.
3. 같은 크기의 파일만 해시 후보로 묶고 기본 2초 뒤 상태를 다시 확인합니다. SHA-256은 1MiB씩 읽어 계산합니다. 메타데이터가 이전 실행과 같으면 캐시를 재사용합니다.
4. 해시가 같아도 실제 바이트를 끝까지 비교합니다. 이동 직전에도 내용과 파일 상태를 다시 검사합니다.
5. 그룹 전체에 공통으로 유효한 DateAdded를 우선 사용합니다. 누락·최신 동률이면 공통 DownloadedDate를 검토합니다. 원천별 순서가 충돌하거나 최신이 불명확하면 그룹 전체를 남깁니다. birth/mtime만으로 최신 수신을 결정하지 않습니다.
6. 이전 사본은 `FileManager.trashItem`으로 휴지통에 보냅니다. 원래 이름이 해당 그룹에 있었을 때만 최신 사본의 숫자 접미사를 제거합니다. `RENAME_EXCL`로 다른 파일 덮어쓰기를 거부합니다.
7. rename 전후의 파일 identity·해시·시간 속성을 기록합니다. 이후 상태가 일치할 때만 이전 수신 날짜를 복원해 비교합니다. 기록이 깨졌거나 애매하면 중단하거나 해당 그룹을 보존합니다.

`report-final.pdf`나 대응 원래 이름이 없는 `report 2.pdf`의 이름은 바꾸지 않습니다. 이름이 달라도 내용이 같으면 중복 후보입니다. 중복 판단과 이름 정규화는 별개입니다.

선택적 설치파일 정리는 중복이 아니어도 birth time(없으면 mtime) 기준 보존 기간을 넘기면 적용됩니다. 이 기능은 파일이 앞으로도 필요한지 판단하지 않습니다. 중복 그룹의 생존 파일은 해당 회차에는 남기지만 다음 회차에는 설치파일 나이 규칙에 해당할 수 있습니다.

## 자동 실행

`scripts/launchd.py`는 사용자 LaunchAgent를 생성합니다. `StartCalendarInterval`은 **Hour를 생략하고 설정한 Minute마다 매시간 호출**합니다. 실행 파일은 `Calendar.current`의 가장 최근 일별 예정 시각과 성공 기록을 비교하여 이미 완료한 슬롯은 검사 없이 종료합니다. 기본 일별 기준 시각은 로컬 00:00입니다.

이는 과거 로컬 운영에서 launchd의 Hour 해석이 시스템 시간대와 다르게 관찰된 문제에 대응한 방식입니다. 매시간 호출과 하루 한 번 검사를 구분하며, 상주 프로세스·KeepAlive·StartInterval은 사용하지 않습니다.

- `RunAtLoad`로 로그인·로드 시 최근 누락 슬롯 하나를 확인합니다. 최초 설치 또는 설정·모드 변경 직후에도 검사할 수 있습니다.
- 실패하면 성공 슬롯을 기록하지 않아 다음 호출에서 재시도할 수 있습니다. 일부 파일 이동 후 실패한 회차는 전체 롤백하지 않습니다.
- 잠자기 중 놓친 달력 이벤트는 wake 시 호출될 수 있습니다. 전원이 꺼져 있거나 로그아웃된 동안에는 실행할 수 없습니다.
- 실제 자정·물리적 sleep/wake·재부팅을 포함한 전체 흐름은 이번 공개 준비에서 검증하지 않았습니다. 시간대 변경 및 DST 환경의 예정 시각도 별도 확인이 필요합니다.

## 기술 스택

| 용도 | 기술 |
|---|---|
| 정리 엔진 | Swift, Foundation, CryptoKit SHA-256 |
| 파일 안전 검사 | Darwin stat/getattrlist/getxattr, flock, renamex_np |
| 자동 실행 | macOS launchd / 사용자 LaunchAgent |
| 선택적 결과 알림 | AppKit, UserNotifications, 로컬 ad-hoc 서명 helper 앱 |
| 설치·보고서·테스트 | Python 3 표준 라이브러리, zsh, unittest |

외부 패키지·서버·API 키가 필요하지 않습니다. 파일 전송이나 클라우드 분석을 구현하지 않았습니다. 빌드와 검증 환경은 Apple Silicon, Swift 6.3.3, Python 3.9.6입니다. macOS 전용이며 다른 버전·Intel Mac의 호환성은 검증하지 않았습니다.

## 설치 및 실행

macOS의 Xcode Command Line Tools와 Python 3가 필요합니다. 테스트는 `/usr/bin/SetFile`도 사용합니다. 프로젝트 디렉터리에서 실행하세요.

```sh
zsh scripts/build.sh
python3 -m unittest discover -s tests -v
zsh scripts/test-notification-results.sh
```

빌드는 `build/`에 실행 파일과 알림 helper를 만들고 로컬 서명합니다. SDK는 기본적으로 설치된 `MacOSX26.sdk`를 사용하며 없으면 `xcrun` 결과를 사용합니다. 컴파일러와 SDK가 맞지 않으면 호환 SDK를 지정하세요.

```sh
SDKROOT="$(xcrun --show-sdk-path)" zsh scripts/build.sh
```

테스트는 `/private/tmp`의 임시 Downloads와 가짜 Trash를 사용합니다. 실제 Downloads를 대상으로 하는 테스트 옵션은 실행 전에 거부되는지 확인합니다. 실제 개인 파일 정리나 운영 LaunchAgent 호출은 테스트에 포함하지 않습니다.

### 수동 미리보기

```sh
zsh scripts/dry-run.sh
```

이 명령은 실제 `~/Downloads`를 읽어 계획을 만들고 `reports/downloads-dry-run.md`와 JSON을 저장합니다. 파일 이동·rename은 하지 않지만 로그·캐시·결과를 쓰며 파일 접근 시각이 바뀔 수 있습니다. 이번 공개 준비에서는 개인 파일을 대상으로 실행하지 않았습니다.

### 수동 실제 정리

미리보기와 설정을 직접 검토한 뒤에만 실행하세요. 실제 실행은 현재 파일 상태를 다시 검사하며 이전 계획을 그대로 재생하지 않습니다.

```sh
build/downloads-cleaner --config "$PWD/config.json" \
  --state-dir "$PWD/.state" --apply
```

### 예약 설치와 중지

먼저 설치 없는 plist 미리보기를 만들 수 있습니다.

```sh
python3 scripts/launchd.py prepare
```

검토 후 dry-run 모드로 자동 실행을 설치하세요.

```sh
python3 scripts/launchd.py install --mode dry-run --config "$PWD/config.json"
python3 scripts/launchd.py status
```

실제 정리로 전환하려면 아래 명령을 사용합니다. **RunAtLoad 때문에 즉시 실제 정리가 시작될 수 있습니다.** `--reviewed`는 사용자 확인 표시이며 계획의 안전성을 자동 인증하지 않습니다.

```sh
python3 scripts/launchd.py install --mode apply --reviewed
```

설정·시간을 변경하면 plist를 재생성하도록 같은 모드로 재설치해야 합니다. 설치 후 `--config`를 생략하면 기존 설치 설정을 사용합니다.

```sh
python3 scripts/launchd.py disable
```

중지는 disable과 unload를 수행하고 파일·로그·상태를 보존합니다. 재개는 install 명령입니다. 터미널과 LaunchAgent의 Downloads 접근 권한(TCC)은 다를 수 있으므로 수동 성공만으로 예약 실행 권한을 판단하지 마세요.

설치 위치는 `~/Library/Application Support/DownloadsCleaner/`, LaunchAgent는 `~/Library/LaunchAgents/local.downloads-cleaner.plist`입니다. 상태의 `rename-history.json`을 임의로 지우지 마세요.

### 선택적 알림

```sh
python3 scripts/notifications.py install-helper
python3 scripts/notifications.py authorize
python3 scripts/notifications.py status
```

알림은 실제 apply 검사 완료 후 시도하며 dry-run·sandbox·완료 슬롯 생략에는 발송하지 않습니다. macOS 알림 권한·집중 모드·화면 공유 상태에 따라 표시가 제한될 수 있습니다. 시스템 접수는 실제 화면 표시 보장이 아닙니다. 알림 클릭은 설치된 state/results 내부 JSON을 엽니다.

## 설정과 안전장치

`config.json`의 공개 기본값은 다음과 같습니다.

| 설정 | 기본값 | 의미 |
|---|---|---|
| `target` | `~/Downloads` | 운영 대상은 현재 사용자의 Downloads로 제한 |
| `dryRun` | `true` | 실제 변경 없이 계획 생성. 명시적 `--apply`로 변경 |
| `recursive` | `false` | 최상위만 검사 |
| `stabilitySeconds` | `600` | 최소 안정화 시간. 600 미만 거부 |
| `recheckSeconds` | `2` | 후보 상태 재확인 대기 |
| `cleanupOldInstallers` | `false` | 나이 기준 설치파일 정리 비활성 |
| `installerRetentionDays` | `7` | 설치파일 보존 기간 |
| `scheduleHour` / `scheduleMinute` | `0` / `0` | 일별 검사 기준 시각 |
| `logMaxBytes` / `logBackups` | `2097152` / `4` | JSONL 로그 회전 기준 |

`automaticSuffixPatterns: []`로 이름 정규화를 끌 수 있습니다. 다운로드 프로그램별 임시 확장자는 `temporarySuffixes`로 관리합니다. 로그·보고서를 대상 폴더 안에 쓰는 설정은 거부하고, 대상별 공통 flock으로 서로 다른 state 경로에서도 동시 실행을 막습니다.

## 개발 중 해결한 문제

| 문제 | 구현한 대응 |
|---|---|
| 복사·다운로드가 원본 birth/mtime을 보존해 최신 판단이 모호함 | 원본 DateAdded/DownloadedDate 직접 조회, 그룹 공통 기준 선택, 충돌 시 보존 |
| 실제 숫자가 포함된 이름까지 잘못 바뀔 가능성 | 동일 폴더·동일 내용 그룹의 원래 이름 존재를 근거로 제한적 정규화 |
| rename 후 수신 날짜가 달라질 가능성 | pending/complete 기록을 원자적으로 저장하고 다음 실행에서 identity·내용·속성 검증 |
| mtime만 같아도 오래된 해시를 재사용할 위험 | inode·ctime 등을 포함한 Snapshot 캐시와 이동 전 바이트 재비교 |
| launchd Hour 해석과 로컬 시간대 불일치 관찰 | 매시간 호출 + 로컬 일별 성공 슬롯으로 실제 검사 분리 |
| 결과 알림 실패가 정리를 반복하게 만들 위험 | 정리 성공 기록과 알림 시도 기록 분리 |

## 구현 범위와 한계

- 파일 유형별 폴더 분류, GUI 설정 화면, 실시간 감시, 자동 복원, 영구 삭제는 구현하지 않았습니다.
- 10분 이상 멈췄고 임시 확장자·보조파일도 없는 다운로드를 완벽히 판별할 수 없습니다.
- 검사 직후 다른 프로그램이 파일을 교체하는 경쟁 상태를 경로 기반 휴지통 API로 완전히 제거하지 못합니다. 반복 검증과 읽기 잠금으로 위험을 줄입니다.
- 휴지통 이동은 디스크 공간 확보와 다릅니다. 결과의 이동량은 성공한 파일의 논리적 크기 합계입니다.
- JSONL 로그만 회전합니다. 개별 결과 JSON·rename 기록 등에는 자동 보존 기간 정리가 없어 장기간 사용 시 관리가 필요합니다.
- 로그·보고서·알림에는 파일명과 경로가 포함될 수 있습니다. 외부 공유 전에 확인하세요.
- 이번 검증 결과와 공개 전 점검은 [PUBLICATION_REVIEW.md](PUBLICATION_REVIEW.md)에 정리했습니다. 과거 개인 운영 문서·보고서·일회성 probe는 공개 대상에서 제외합니다.

## 파일 구성

```text
Sources/                  정리 엔진, 시간 판별, 결과 집계, 알림 helper
scripts/build.sh          로컬 빌드
scripts/dry-run.sh         Downloads 미리보기 및 보고서 생성
scripts/launchd.py         예약 미리보기·설치·중지·상태 확인
scripts/notifications.py   선택적 알림 helper 관리
scripts/report.py          JSON → 한국어 Markdown 보고서
scripts/notification-bundle.py
scripts/test-notification-results.sh
tests/                    격리 통합 테스트와 결과 알림 harness
config.json               공개용 안전 기본 설정
```
