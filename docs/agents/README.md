# 에이전트 진입 문서 — DarwinForge / DARwIn-OP2

> **읽는 대상은 사람이 아니라 에이전트다.** 서사 대신 판단 규칙과 검증 명령을 담는다.
> 최종 갱신 2026-07-25.

## 0. 먼저 이것부터 (30초)

```bash
bash scripts/agent/doctor.sh
```

이 한 줄이 워크트리·브랜치·정본 판정·미커밋·에셋 무결성을 전부 찍어준다.
**추측하지 마라. 이 프로젝트에서 가장 비싼 실수는 전부 "정본을 착각한 것"이었다.**

## 1. 절대 규칙 4개

| # | 규칙 | 왜 |
|---|---|---|
| 1 | 온보드 C++ 는 **`Darwin-gen2-wireless/firmware-patches/walklab-brokerage/`** 에서만 수정한다 | `Darwin/firmware-patches/` 는 구세대 사본(1,550줄 vs 정본 2,184줄). 고쳐도 로봇엔 아무 일도 안 일어난다 |
| 2 | 로봇 접속은 **`/usr/bin/ssh darwin`** (alias, 절대경로) | homebrew ssh 는 `UseKeychain` 거부. `-i key` 직접 지정은 `+ssh-rsa` 옵션이 빠져 Permission denied |
| 3 | 로봇은 **단일 공유 자원**. 쓰기·재기동은 사용자 확인 후 | 재기동하면 로봇이 **물리적으로 움직인다**(walk-ready 기립). 스탠드 거치·공간·배터리 차단기 확인 필요 |
| 4 | 온보드 코드는 **C++03** | 로봇 g++ 4.6.3. C++11 문법은 컴파일 안 된다. `make -C .../tests` 가 `-std=c++03` 로 이를 강제한다 |

## 2. 지금 무엇을 하려는가 — 라우팅

| 하려는 일 | 어느 리포 | 먼저 읽을 것 | 하네스 |
|---|---|---|---|
| **OP2 데모에 모션·음성 추가** | `Darwin-gen2-wireless` (코드) + `Darwin` (에셋) | [robot-ops.md](robot-ops.md) → `docs/design/op2-motion-state-audio.md` | `audio-cues-check.sh` |
| **온보드 펌웨어 수정** (조종·보행·안전) | `Darwin-gen2-wireless` | `firmware-patches/walklab-brokerage/README.md`·`INTEGRATION.md` | `fw-sync-check.sh` |
| **로봇 상태 진단** | — | [robot-ops.md](robot-ops.md) | `robot-probe.sh` |
| **Mac 앱 (DarwinForge)** | `Darwin-gen2-wireless` | 루트 `CLAUDE.md` | `doctor.sh` |
| **Ally FPV (Windows 콕핏)** | `Darwin` (`app/ally/`) | `app/ally/docs/` | — |
| **Bioloid GP / TinyWave** | `Darwin` (`docs/research/`) | `docs/design/README.md` 의 "P0 정본 경로" | — |
| **문서가 최신인지 판단** | — | [doc-map.md](doc-map.md) | `doctor.sh` |

> ⚠️ **Mac 앱을 현재 `Darwin`(claude/ally-w1-core) 브랜치에서 빌드하지 마라** —
> 기본 브랜치 대비 49커밋이 빠진 구앱이 나온다. 앱 작업은 `Darwin-gen2-wireless`.

## 3. 지형도

```
Darwin/                          claude/ally-w1-core   ← .git 보유(주 워크트리)이지만
  ├ app/ally/                    Ally FPV **정본**        기본 브랜치가 아니다
  ├ docs/research/               GP/TinyWave (~170 파일 — grep 시 컨텍스트 폭발 주의)
  ├ docs/design/                 설계문서 인덱스
  ├ tools/audio-cues/            음성 큐 카탈로그·렌더러 **정본**
  ├ scripts/agent/               ← 이 하네스
  └ firmware-patches/            ✗ STALE. 읽지도 배포하지도 말 것

Darwin-gen2-wireless/            feature/gen2-wireless-ssh  ← **메인라인**(기본+7, 뒤처짐 0)
  ├ firmware-patches/walklab-brokerage/   온보드 C++ **정본** (로봇 md5 일치)
  │   └ tests/                   호스트 유닛테스트 (C++03 게이트, 로봇 불요)
  ├ app/                         Mac 앱 **정본**
  └ docs/firmware-reference/     공장 펌웨어 레퍼런스 (일부 stale — doc-map.md 참조)
```

기본 브랜치는 `main` 이 **아니라** `claude/robotis-darwin-op-setup-oyzTi` 다.

## 4. 검증 명령 모음

| 확인할 것 | 명령 | 정상 |
|---|---|---|
| 전체 상태 | `bash scripts/agent/doctor.sh` | FAIL=0 |
| 정본 판정 | `bash scripts/agent/fw-sync-check.sh` | `fw.canonical OK` |
| 음성 큐 무결성 | `bash scripts/agent/audio-cues-check.sh` | FAIL=0 |
| 로봇 상태 (읽기전용) | `bash scripts/agent/robot-probe.sh` | `robot.zombies OK` |
| 온보드 로직 회귀 | `make -C $FW/firmware-patches/walklab-brokerage/tests` | 4스위트 0 failures |
| Swift 테스트 | `swift test --package-path app/ui/DarwinForge` | **serial 필수**(병렬 시 UserDefaults 오염) |

## 5. 문서 지도

- [ground-truth.md](ground-truth.md) — **검증된 사실 대장**. 주장마다 검증 명령과 확인일이 붙어 있다.
- [pitfalls.md](pitfalls.md) — 운영 함정 74건 (증상→원인→대응).
- [robot-ops.md](robot-ops.md) — 실기 조작 절차서. 안전 게이트 → 프로브 → 배포 → 롤백.
- [doc-map.md](doc-map.md) — 문서 코퍼스 분류(정본/대체됨/stale)와 읽기 순서.

## 6. 컨텍스트 예산

이 리포는 수개월치 설계문서가 누적돼 있다. **전부 읽으려 하지 마라.**

- `docs/research/` (~170 파일) — GP/TinyWave 전용. OP2 데모와 **무관**. 이유 없이 grep 하지 마라.
- `docs/handoff/` (43건) — 과거 세션 인수인계. 대부분 superseded.
- `.claude/worktrees/` — 오래된 세션 스냅샷. **참조 금지**.
- 시작점은 이 디렉터리 5개 문서 + 해당 작업의 설계문서 1개면 충분하다.

## 7. 작업을 마칠 때

1. `bash scripts/agent/doctor.sh` 재실행 — 새 경고를 만들지 않았는지.
2. 호스트 테스트 실행 후 **결과를 붙여서** 완료를 주장하라(증거 없는 완료는 거짓).
3. 로봇을 건드렸다면 [robot-ops.md](robot-ops.md) §롤백 정보를 사용자에게 남겨라.
4. 새로 알게 된 비자명한 사실은 [ground-truth.md](ground-truth.md) 에 검증 명령과 함께 추가하라.
