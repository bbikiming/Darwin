# OP2 모션·음성 확장 설계 — 다채로운 조종

- **일자**: 2026-07-26
- **전제**: **하드웨어 변경 없음.** 스피커·앰프·마이크·입력 장치 전부 현행 유지.
- **목표**: 소프트웨어만으로 "다채로운 로봇 조종"을 만든다.
- **상태**: **설계 완료 · 구현 미착수.** 승인 후 §9 순서로 착수.
- **선행 문서**
  - [op2-demo-expansion-capacity.md](op2-demo-expansion-capacity.md) — 병목 진단(실측)
  - [op2-motion-state-audio.md](op2-motion-state-audio.md) — 음성 큐 시스템 정본
- **착수 전 필독**: [docs/agents/README.md](../agents/README.md) · `bash scripts/agent/doctor.sh`

> **이 문서의 목표 수준**: 다른 세션/에이전트가 **추가 탐색 없이** 착수 가능할 것.
> 그래서 매핑표·대사 원문·API 시그니처·테스트 명세를 전부 본문에 넣었다.

---

## 0. 전제 재확인 (실측, 2026-07-25)

| 자원 | 현황 | 판정 |
|---|---|---|
| 모션 페이지 슬롯 | 256 중 45 사용 | 여유 **211** |
| **미배선 모션** | 진입점 29 중 **16개 유휴** | **즉시 활용 가능** |
| **미배선 음성 큐** | 49 중 **21개 유휴** | **즉시 활용 가능** |
| **게임패드 입력** | **19/19 소비, 여유 0** | **← 유일한 병목** |
| 후면 START 버튼 | `START_BTN_BIT=2` 미소비 | 남은 입력 1개 |
| 모션 1회 점유 | 모션 + settle 0.30s + 복귀 1.95s | 개선 여지 |
| 디스크 / CPU | 12% / demo RSS 2.3MB | 병목 아님 |

**핵심**: 자원은 남고 **입력이 막혀 있다.** 이미 만든 모션 16 + 큐 21이 트리거가 없어
놀고 있다. **새로 만들기 전에 있는 것부터 꺼내 쓴다.**

---

## 1. 세 개의 레버

| # | 레버 | 입력 소비 | 신규 코드 | 로봇 필요 | 효과 |
|---|---|---|---|---|---|
| **L1** | **큐 변형(Variation)** | **0개** | ~60줄 | 배포만 | 같은 동작이 매번 다르게 들린다 |
| **L2** | **모션 메뉴 모드** | 1개(후면 START) | ~280줄 | 필요 | **입력 천장 제거** |
| **L3** | 퍼포먼스 시퀀스 | 0개 (L2 위) | ~140줄 | 필요 | 20초급 장편 연출 |

L1 → L2 → L3 순. **L1은 로봇 없이 코드·에셋을 완성해 둘 수 있다.**

---

# L1 — 큐 변형

## 2.1 문제

지금 왼발 킥은 **매번 "왼발"** 이라고 말한다. 세 번 들으면 기계로 인식된다.
데모에서 "살아있다"는 인상은 동작 **수**가 아니라 **예측 불가능성**에서 온다.

## 2.2 설계 — 파일명 규약이 곧 API

`cues.tsv` 에 변형 행을 추가하면 `AudioCue` 가 **순환 선택**한다.
**호출부 코드는 한 줄도 바뀌지 않는다.**

```tsv
kick_left      factory   왼발
kick_left_v2   factory   왼쪽으로!
kick_left_v3   factory   찹니다
```

```
Play("kick_left") → kick_left.wav      (counter 0)
Play("kick_left") → kick_left_v2.wav   (counter 1)
Play("kick_left") → kick_left_v3.wav   (counter 2)
Play("kick_left") → kick_left.wav      (순환)
```

**규약**: 변형은 `<base>_v2`, `<base>_v3`, … 로 **연속 번호**여야 한다.
`_v2` 없이 `_v3` 만 있으면 `audio-cues-check.sh` 가 FAIL 한다(§2.6).

## 2.3 왜 랜덤이 아니라 순환인가

`rand()` 는 같은 것을 연속으로 뽑을 수 있다. 3종 중 랜덤이면 **연속 중복 확률이 1/3**이고,
사용자는 그 순간 "변형이 없다"고 느낀다. 변형을 넣은 목적이 정확히 무너진다.

**라운드로빈은 반복을 구조적으로 배제한다.** 3종이면 3회마다 정확히 한 바퀴.
난수 시드·재현성 문제도 없어 호스트 테스트가 결정적으로 작성된다.

## 2.4 자료구조와 스캔 (C++03)

`AudioCue` 에 추가:

```cpp
static const int MAX_TRACKED_CUES = 64;   // 기존
static const int MAX_VARIANTS     = 8;    // base 당 변형 상한

// 기존 m_ids[] / m_last_ms[] 와 인덱스를 공유한다.
int m_variant_count[MAX_TRACKED_CUES];    // 1 = 변형 없음(base 만)
int m_variant_next[MAX_TRACKED_CUES];     // 다음에 재생할 변형 인덱스
```

`Init()` 에서 **1회 스캔**:

```
for slot in m_ids:
    n = 1
    while n < MAX_VARIANTS and exists("<dir>/<id>_v<n+1>.wav"):
        n++
    m_variant_count[slot] = n
```

> 스캔은 `Init()` 에서만 돈다. `Play()` 는 `access()` 를 이미 하므로 추가 I/O 없음.
> 슬롯은 `SlotFor()` 가 lazy 할당하므로, 첫 `Play()` 시점에 스캔하는 편이 단순하다
> (에셋 49종 × 최대 7회 `access()` = 무시할 비용).

`Play()` 경로:

```
slot = SlotFor(base_id)
n    = m_variant_count[slot]
k    = m_variant_next[slot]           // 0..n-1
path = (k == 0) ? "<base>.wav" : "<base>_v<k+1>.wav"
m_variant_next[slot] = (k + 1) % n    // 게이트 통과 후에만 증가
```

## 2.5 불변식 — 게이트는 base 기준

**변형이 레이트리밋·선점·mute 를 우회하면 안 된다.**

| 게이트 | 기준 |
|---|---|
| 레이트리밋(800ms) | **base id** — 변형끼리도 서로 리밋을 공유 |
| 선점(`AudioPreempts`) | base id 의 우선순위 |
| mute 정책 | base id 의 `is_mode_cue` |
| **카운터 증가** | **게이트 통과 후에만** — 막힌 호출이 순번을 소모하면 안 된다 |

마지막 항목이 미묘하다. 연타로 리밋에 막힌 호출이 카운터를 돌리면, 실제로 들리는
대사가 불규칙하게 건너뛰어 "순환"이 무너진다.

## 2.6 검증 확장 — `audio-cues-check.sh`

추가할 체크:

| 체크 | FAIL 조건 |
|---|---|
| `audio.variant_base` | `<id>_v2` 는 있는데 `<id>` 가 없다 |
| `audio.variant_gap` | `_v2` 없이 `_v3` 가 있다(번호 불연속) |
| `audio.variant_msync` | msync 그룹 변형이 모션 길이를 초과한다 |

세 번째가 중요하다 — **msync 변형은 각각 `segcheck.py` 를 통과해야 한다.**
`greet` 변형이 3.60s 모션보다 길면 모션이 끝난 뒤에도 말한다.

## 2.7 1차 대상과 대사 원문

`cues.tsv` 에 그대로 붙일 수 있는 형태다.

```tsv
# --- L1 변형 (2026-07-26) ---------------------------------------------------
kick_left_v2      factory   왼쪽으로!
kick_left_v3      factory   찹니다
kick_right_v2     factory   오른쪽으로!
kick_right_v3     factory   갑니다
armed_v2          state     준비됐습니다
estop_clear_v2    state     다시 시작합니다
headtrack_on_v2   track     공을 봅니다
headtrack_off_v2  track     그만 봅니다
balltrack_on_v2   track     공을 따라갑니다
balltrack_off_v2  track     추적을 멈춥니다
```

**msync(`greet`/`clap`/`wave`/`oops_motion`) 변형은 1차에서 제외**한다.
모션 비트 정렬을 변형마다 다시 맞춰야 해서 비용이 다르다 — L2 완료 후 별도로 한다.

**비용**: `cues.tsv` 편집 + `./render.sh` + `scp`. **펌웨어 재빌드 불요.**
(단, §2.4 코드 변경은 재빌드 필요. 코드 배포 후에는 대사만 바꿔도 재빌드 불요.)

## 2.8 호스트 테스트 (`test_audio_mode.cpp` 확장)

```
[variant] 순환 선택
  · 변형 1개(base only) → 항상 base
  · 변형 3개 → base, _v2, _v3, base … 순환
  · 레이트리밋에 막힌 호출은 카운터를 소모하지 않는다   ← 핵심
  · mute 로 막힌 호출도 카운터를 소모하지 않는다
  · MAX_VARIANTS 초과 파일은 무시된다
```

순수 함수로 뽑을 부분: `AudioVariantPick(count, next) → (index, next')`.

---

# L2 — 모션 메뉴 모드

## 3.1 핵심 아이디어

**화면이 없으니 음성이 UI다.** 이미 만들어 둔 큐 인프라가 그대로 메뉴 렌더러가 된다.
이 설계에서 음성 시스템의 값은 "피드백"에서 **"유일한 인터페이스"** 로 올라간다.

## 3.2 입력 배치

```
DRIVE (기본 조종)
   │  후면 START 짧게
   ▼
MENU ──── D-패드 ←→ : 카테고리 이동  (음성: "표정")
   │      D-패드 ↑↓ : 항목 이동      (음성: "손흔들기")
   │      A         : 실행
   │      B         : 취소 → DRIVE
   │
   └─ 자동 종료: 후면 START / 스틱 입력 / 15초 무입력 / E-STOP / 낙상 / 워치독
```

**후면 MODE 버튼 정책은 불변** — 짧게=음성 토글, 길게=walklab 종료.
새로 쓰는 입력은 **후면 START 하나뿐**이다.

**메뉴 중 게임패드 재해석**: D-패드·A·B 가 모션 트리거가 아니라 **메뉴 이벤트**가 된다.
LB/RB(킥)·X·Y·스틱은 메뉴 중 **무시**하되, 스틱은 "운전 의도"로 보아 메뉴를 종료시킨다.

## 3.3 상태기 명세

```
상태: MENU_OFF · MENU_NAV · MENU_EXEC
```

| 현재 | 이벤트 | 다음 | 부수 효과 |
|---|---|---|---|
| `MENU_OFF` | 후면 START 짧게 + 진입게이트 통과 | `MENU_NAV` | Walking 반납·Action 획득·`menu_enter` 큐·LED |
| `MENU_OFF` | 후면 START 짧게 + 게이트 실패 | `MENU_OFF` | 거부 안내 큐 |
| `MENU_NAV` | D-패드 ← / → | `MENU_NAV` | 카테고리 이동 + 카테고리명 큐 |
| `MENU_NAV` | D-패드 ↑ / ↓ | `MENU_NAV` | 항목 이동 + 항목명 큐 |
| `MENU_NAV` | A + ARM 있음 | `MENU_EXEC` | `m_pending_kick_side = item.side` |
| `MENU_NAV` | A + ARM 없음 | `MENU_NAV` | `menu_need_arm` 큐 |
| `MENU_NAV` | B / 후면 START / 15초 무입력 / 스틱 | `MENU_OFF` | `menu_exit` 큐 · walkready 복귀 |
| `MENU_EXEC` | 모션 완료 | `MENU_NAV` | Action 소유권 **유지** |
| **any** | **E-STOP / 낙상 / 워치독** | `MENU_OFF` | **메뉴 상태 폐기, 안전 경로 우선** |

**진입 게이트**: `MotionStatus::FALLEN == STANDUP` 이어야 한다.
낙상 중이면 거부하고 auto-getup 에 맡긴다.

## 3.4 카테고리·항목 테이블 (구현용 정본)

`BrokerageActions.h` 에 그대로 넣을 표다. **`verified` 열이 안전장치**다 —
S3 실기 관찰 전에는 `false` 로 두어 **메뉴에 노출되지 않는다.**

### 카테고리

| idx | id | 라벨 큐 | 항목 수 |
|---|---|---|---|
| 0 | `CAT_GREET` | `menu_cat_greet` ("인사") | 6 |
| 1 | `CAT_EXPR` | `menu_cat_expr` ("표정") | 6 |
| 2 | `CAT_POSE` | `menu_cat_pose` ("자세") | 5 |
| 3 | `CAT_SOCCER` | `menu_cat_soccer` ("축구") | 4 |
| 4 | `CAT_SHOW` | `menu_cat_show` ("쇼") | L3 에서 채움 |

### 항목 (side · page · 길이 · 안전등급 · verified)

**side 10 이상은 메뉴 전용 신규**다. 기존 `GP_ACTION_*`(0~9)은 그대로 둔다.

| 카테고리 | 라벨 큐 | side | page | 길이 | 안전등급 | verified |
|---|---|---|---|---|---|---|
| 인사 | `menu_hi` 인사 | `GP_ACTION_GREET`(6) | 4 | 3.60s | 상체 | ✅ |
| 인사 | `menu_yes` 네 | `BROK_SIDE_YES`(10) | 2 | 2.60s | 상체 | ⬜ S3 |
| 인사 | `menu_no` 아니오 | `BROK_SIDE_NO`(11) | 3 | 2.60s | 상체 | ⬜ S3 |
| 인사 | `menu_tilt` 갸웃 | `BROK_SIDE_TILT`(12) | 5 | 2.40s | 상체 | ⬜ S3 |
| 인사 | `menu_talk1` 이야기 | `BROK_SIDE_TALK1`(13) | 6 | 7.40s | 상체 | ⬜ S3 |
| 인사 | `menu_talk2s` 짧은이야기 | `BROK_SIDE_TALK2S`(14) | 29→30 | 3.36s | 상체 | ⬜ S3 |
| 표정 | `menu_clap` 박수 | `GP_ACTION_CLAP`(7) | 54→58 | 5.90s | 상체 | ✅ |
| 표정 | `menu_wave` 손흔들기 | `GP_ACTION_WAVE`(9) | 38→39 | 7.70s | 상체 | ✅ |
| 표정 | `menu_oops` 어이쿠 | `GP_ACTION_OOPS`(8) | 27 | 3.20s | 상체 | ✅ |
| 표정 | `menu_expr1` 표정하나 | `BROK_SIDE_EXPR1`(15) | 23 | 1.96s | 상체 | ⬜ S3 |
| 표정 | `menu_expr2` 표정둘 | `BROK_SIDE_EXPR2`(16) | 24→25 | 8.19s | 상체 | ⬜ S3 |
| 표정 | `menu_expr4` 표정넷 | `BROK_SIDE_EXPR4`(17) | 31 | 6.00s | 상체 | ⬜ S3 |
| 자세 | `menu_stand` 서기 | `GP_ACTION_STAND`(2) | 16 | 1.00s | 자세변경 | ✅ |
| 자세 | `menu_sit` 앉기 | `GP_ACTION_SIT`(3) | 15 | 1.00s | 자세변경 | ✅ |
| 자세 | `menu_lie_down` 눕기 | `BROK_SIDE_LIE_DOWN`(18) | 90 | 4.00s | **자세변경·위험** | ⬜ S3 |
| 자세 | `menu_lie_up` 일어나기 | `BROK_SIDE_LIE_UP`(19) | 91 | 3.00s | **자세변경·위험** | ⬜ S3 |
| 자세 | `menu_init` 초기자세 | `BROK_SIDE_INIT_POSE`(20) | 1 | 2.00s | 자세변경 | ⬜ S3 |
| 축구 | `menu_kick_l` 왼발킥 | `GP_KICK_LEFT`(0) | 13 | 1.88s | 다리스윙 | ✅ |
| 축구 | `menu_kick_r` 오른발킥 | `GP_KICK_RIGHT`(1) | 12 | 1.88s | 다리스윙 | ✅ |
| 축구 | `menu_pass_l` 왼쪽패스 | `GP_ACTION_PASS_LEFT`(4) | 71 | 1.22s | 다리스윙 | ✅ |
| 축구 | `menu_pass_r` 오른쪽패스 | `GP_ACTION_PASS_RIGHT`(5) | 70 | 1.22s | 다리스윙 | ✅ |
| 쇼 | `menu_intro` 자기소개 | `BROK_SIDE_INTRO`(21) | 17→18→19 | **20.00s** | 상체(추정) | ⬜ S3 |
| 쇼 | `menu_story` 긴이야기 | `BROK_SIDE_STORY`(22) | 41→…→47 | **22.46s** | 상체(추정) | ⬜ S3 |
| 쇼 | `menu_clap2` 박수둘 | `BROK_SIDE_CLAP2`(23) | 57→58 | 2.70s | 상체 | ⬜ S3 |

> **`verified=⬜` 인 14종은 코드에 넣되 메뉴에 표시하지 않는다.**
> S3(§9)에서 하나씩 실기 관찰 후 `true` 로 바꾼다. 이렇게 하면 **코드를 먼저
> 배포해도 위험한 모션이 노출되지 않는다** — 배포와 검증을 분리하는 장치다.
>
> **`눕기`/`일어나기` 는 특히 위험하다** — 스탠드 거치 상태에서 재생하면 다리가
> 공중에서 휘두르고, 바닥이면 넘어진 자세가 된다. `lie_up` 은 `lie_down` 직후에만
> 의미가 있으므로 상태 추적이 필요할 수 있다(S3 관찰 후 결정).

## 3.5 음성 UI 규칙

| 규칙 | 이유 |
|---|---|
| 항목명 큐는 **0.5초 이내** | 길면 탐색이 고통스럽다. `menu_lie_down` = "눕기" 정도 |
| 메뉴 큐는 `is_mode_cue = true` 로 발화 | 레이트리밋·선점 게이트를 우회해 **연타 시 항상 최신 항목만** 들린다 |
| 진입/종료/거부는 전용 큐 | "모션 선택" / "조종으로" / "시동을 거세요" |
| **LED 병기** (`P_LED_PANNEL`) | 무음 모드에서 메뉴 상태를 알 유일한 수단. 브로커리지가 `cm730` 을 이미 보유 |

**연타 대응이 중요하다.** ↑를 빠르게 3번 누르면 항목 3개를 건너뛰는데, 큐가 순차
재생되면 3개를 다 듣고 나서야 현재 위치를 안다. `is_mode_cue` 로 선점시키면
**마지막 항목명만 들린다** — 이게 화면 없는 UI에서 올바른 동작이다.

## 3.6 성능 이득 — 메뉴 중 Action 소유권 유지

### 현재 (모션 1회마다)

```
walking->Stop() → IsRunning() false 대기
  → Action 획득 SetEnableBody(true)
  → Action::Start(page) → 완료 대기
  → settle  KICK_SETTLE_TICKS(37×8ms = 296ms)
  → (표정) walkready page9 ×EXPR_RETURN_SLOWDOWN(2) ≈ 1.95s
  → Walking 반납
                            └── 모션당 오버헤드 ≈ 2.25s ──┘
```

### 메뉴 모드

```
메뉴 진입 : Walking 반납 + Action 획득           ← 1회
항목 실행 : Action::Start → 완료 → settle        ← 매회 (settle 은 유지)
항목 실행 : Action::Start → 완료 → settle          오버헤드 0
메뉴 종료 : walkready 복귀 + Walking 반납        ← 1회
```

**두 번째 모션부터 약 2.0초씩 절약**된다(walkready 1.95s + 모듈 스왑 왕복).
연속 시연이 눈에 띄게 매끄러워진다. 이건 부수 효과가 아니라 **L2의 주요 이득**이다.

### 반드시 지킬 불변식

1. **`settle` 은 유지한다.** 착지 안정화 목적이라 생략하면 낙상 마진이 준다.
2. **정상 종료 경로는 반드시 walkready 복귀를 거친다.** 안 하면 Walking 이 큰 관절
   간극을 1틱에 내보내 "확 돌아가는" 복귀가 된다(2026-07-25 실기 피드백으로 확인된 문제).
3. **단, `m_sitting == true` 면 walkready 를 건너뛴다.** 메뉴에서 SIT 후 종료했는데
   일어서 버리면 사용자 의도와 반대다(기존 SIT 앉음 유지 정책과 일관).
4. **E-STOP 경로는 walkready 를 타지 않는다.** 토크 오프가 목적이므로 즉시 중단.
5. **15초 무입력 자동 종료가 서보 발열 방어를 겸한다** — Action 홀드 최대 지속 시간이
   구조적으로 제한된다(M3 완화).

## 3.7 안전 상호작용 매트릭스

| 사건 | 메뉴 동작 | 근거 |
|---|---|---|
| **E-STOP (B / flag)** | 즉시 메뉴 폐기 → 정지·토크 오프 | **어떤 경우에도 지연 없음** — 기존 불변식 |
| 낙상 감지 | 메뉴 폐기 → auto-getup 우선 | getup 이 몸을 가져가야 함 |
| 워치독 stale | 메뉴 폐기 → 정지 | 조종 신호 상실 |
| 게임패드 단절 | 메뉴 폐기 | 입력원 상실 |
| 스틱 입력 | 메뉴 종료(운전 의도) | 자연스러운 탈출구 |
| 15초 무입력 | 자동 종료 | 갇힘 방지 + 발열 방어 |
| ARM 미해제 | **탐색 허용, 실행 차단** + 안내 | 탐색은 무해, 실행만 위험 |
| 보행 중 진입 | 보행 정지 후 진입 | |
| 낙상 상태 진입 | **거부** + 안내 | STANDUP 게이트 |
| MODE 짧게(음성토글) | **그대로 동작** | 메뉴 중에도 음소거 가능해야 함 |
| MODE 길게(종료) | 메뉴 폐기 → walklab 종료 | 상위 종료가 우선 |

## 3.8 코드 배치와 API

| 파일 | 변경 | 호스트 테스트 |
|---|---|---|
| **`MotionMenu.h`** (신규, 헤더온리) | 순수 상태기. Robot:: 의존 0 | ✅ 주 대상 |
| `BrokerageActions.h` | `BROK_SIDE_*` 14개 + 메뉴 테이블 + `ActionSideToPage/Cue` 확장 | ✅ |
| `GamepadPilot.{h,cpp}` | 메뉴 모드 플래그 + D-패드/A/B 이벤트 라우팅 | ✅ |
| `WalkLabBrokerage.{h,cpp}` | 후면 START 에지 + 메뉴 루프 + Action 홀드 | ✗ (Robot:: 의존) |
| `tests/test_motion_menu.cpp` (신규) | 상태기·게이트·테이블 정합 | — |

### `MotionMenu.h` 시그니처 (제안)

```cpp
namespace Robotis {

enum MenuState { MENU_OFF = 0, MENU_NAV = 1, MENU_EXEC = 2 };

enum MenuEvent {
    MENU_EV_NONE = 0,
    MENU_EV_TOGGLE,      // 후면 START 짧게
    MENU_EV_PREV_CAT, MENU_EV_NEXT_CAT,
    MENU_EV_PREV_ITEM, MENU_EV_NEXT_ITEM,
    MENU_EV_EXEC,        // A
    MENU_EV_CANCEL,      // B
    MENU_EV_ABORT,       // E-STOP·낙상·워치독 — 무조건 OFF
    MENU_EV_TIMEOUT,
    MENU_EV_MOTION_DONE
};

static const long long MENU_IDLE_TIMEOUT_MS = 15000;

struct MenuStateData {
    int       state;        // MenuState
    int       cat;          // 카테고리 인덱스
    int       item;         // 카테고리 내 항목 인덱스
    long long last_input_ms;
};

/// 결과 — 호출자가 수행할 부수 효과.
struct MenuAction {
    int         next_state;
    const char* cue;        // 재생할 큐 ("" = 없음)
    int         exec_side;  // 실행할 side (-1 = 없음)
    bool        enter_hold; // Walking 반납 + Action 획득
    bool        exit_hold;  // walkready 복귀 + Walking 반납
};

/// 순수 함수 — 부수 효과 없음. 이것이 호스트 테스트의 주 대상이다.
MenuAction MenuUpdate(MenuStateData& s, int event, bool armed,
                      bool standup, long long now_ms);

/// 표시 대상 항목 수(verified==true 만 센다).
int MenuVisibleItemCount(int cat);
/// cat/item → 항목 포인터. 범위를 벗어나면 0.
const struct MenuItem* MenuItemAt(int cat, int item);

}
```

**설계 의도**: `MenuUpdate` 가 **부수 효과를 반환값으로만 표현**한다. 그래야 로봇 없이
전 경로를 테스트할 수 있다. `WalkLabBrokerage` 는 반환된 `MenuAction` 을 집행만 한다.

### 실행 경로 — 새 경로를 만들지 않는다

**이 설계의 핵심 안전 근거다.**

```
MenuUpdate → exec_side  →  m_pending_kick_side = exec_side
                            └→ CheckAndExecuteKick()   (WalkLabBrokerage.cpp:380)
```

메뉴는 **기존 파이프의 생산자일 뿐**이다. 따라서 `CheckAndExecuteKick` 이 이미 갖고
있는 검증된 게이트 — ARM 확인 · STANDUP 확인 · E-STOP 중단 · 낙상 인계 · 앉음 상태
처리 · settle · gentle-return — 을 **전부 그대로 승계**한다. 새 실행 경로를 만들지
않는 것이 리스크를 구조적으로 낮춘다.

## 3.9 신규 큐 (약 32개, `cues.tsv` 붙여넣기용)

```tsv
# --- L2 메뉴 시스템 큐 -------------------------------------------------------
menu_enter        mode    모션 선택
menu_exit         mode    조종으로
menu_need_arm     mode    시동을 거세요
menu_denied       mode    지금은 안 됩니다
# --- 카테고리 ----------------------------------------------------------------
menu_cat_greet    menu    인사
menu_cat_expr     menu    표정
menu_cat_pose     menu    자세
menu_cat_soccer   menu    축구
menu_cat_show     menu    쇼
# --- 항목 (0.5초 이내로 짧게) -------------------------------------------------
menu_hi           menu    인사
menu_yes          menu    네
menu_no           menu    아니오
menu_tilt         menu    갸웃
menu_talk1        menu    이야기
menu_talk2s       menu    짧은 이야기
menu_clap         menu    박수
menu_wave         menu    손 흔들기
menu_oops         menu    어이쿠
menu_expr1        menu    표정 하나
menu_expr2        menu    표정 둘
menu_expr4        menu    표정 넷
menu_stand        menu    서기
menu_sit          menu    앉기
menu_lie_down     menu    눕기
menu_lie_up       menu    일어나기
menu_init         menu    초기 자세
menu_kick_l       menu    왼발 킥
menu_kick_r       menu    오른발 킥
menu_pass_l       menu    왼쪽 패스
menu_pass_r       menu    오른쪽 패스
menu_intro        menu    자기소개
menu_story        menu    긴 이야기
menu_clap2        menu    박수 둘
```

`menu` 그룹은 신규다. **렌더러 변경 불요** — 기존 일반 큐와 동일 처리(선두 무음 트림).

## 3.10 호스트 테스트 명세 (`test_motion_menu.cpp`)

```
[state] 상태 전이
  · OFF + TOGGLE + standup       → NAV, enter_hold=true, cue=menu_enter
  · OFF + TOGGLE + !standup      → OFF, cue=menu_denied            ← 낙상 중 진입 거부
  · NAV + NEXT_ITEM              → NAV, cue=해당 항목 라벨
  · NAV + NEXT_ITEM (마지막에서)  → 첫 항목으로 순환
  · NAV + NEXT_CAT               → NAV, item=0 리셋, cue=카테고리
  · NAV + EXEC + armed           → EXEC, exec_side=항목 side
  · NAV + EXEC + !armed          → NAV, cue=menu_need_arm, exec_side=-1   ← 실행 차단
  · EXEC + MOTION_DONE           → NAV, enter_hold/exit_hold 모두 false   ← 소유권 유지
  · NAV + CANCEL                 → OFF, exit_hold=true, cue=menu_exit
  · NAV + TIMEOUT(15s 경과)       → OFF, exit_hold=true
  · any + ABORT                  → OFF, exit_hold=false                   ← E-STOP 은 복귀 안 함
[table] 테이블 정합
  · 모든 항목의 side 가 ActionSideToPage 에서 유효 page 를 돌려준다
  · 모든 항목의 라벨 큐가 cues.tsv 에 존재한다 (스크립트 교차검증)
  · verified=false 항목은 MenuVisibleItemCount 에 안 잡힌다
  · side 중복 없음 / page 0 없음
[timeout] 입력이 있으면 타이머가 리셋된다
```

---

# L3 — 퍼포먼스 시퀀스

## 4.1 목적

미배선 모션 중 `talk2`(22.46s)·`mul1`(20.00s) 같은 **장편**은 단발로 쓰기 아깝다.
모션 + 음성 + 지연을 묶어 하나의 "쇼"로 만든다. 메뉴의 **쇼 카테고리**에 노출된다.

## 4.2 정의 포맷 (`sequences.tsv`)

```tsv
# seq_id      라벨큐        스텝: side:cue:후지연ms  를 " · " 로 구분
show_intro    menu_show1    21:intro:500 · 6:greet:300 · 9:wave:0
show_thanks   menu_show2    7:thanks:400 · 6:bye:0
```

- `side` 는 §3.4 표의 값. `cue` 는 모션 시작과 동시에 발화.
- `후지연ms` 는 다음 스텝까지의 간격.
- 온보드에서 파싱하므로 **TSV 유지**(C++03 에 JSON 파서 없음).

## 4.3 실행기

```
for step in seq.steps:
    if EstopRequested() or FALLEN != STANDUP: abort
    m_pending_kick_side = step.side
    CheckAndExecuteKick(...)          // 기존 경로
    m_audio.Play(step.cue)
    sleep_with_estop_poll(step.delay_ms)
```

**중단 규칙**: E-STOP·낙상·워치독·MODE 롱프레스 시 **즉시 중단**하고 메뉴로 복귀.
스텝 사이 지연도 8ms 단위로 폴링해 반응성을 유지한다(단순 `usleep` 금지).

## 4.4 왜 온보드에 두는가

Mac 에서 순차 명령을 보내면 SSH 폴링(4~8Hz)에 물려 스텝 간 타이밍이 **최대 250ms**
흔들린다. 온보드 실행이면 8ms 루프 정밀도를 유지한다. 무선 단절에도 쇼가 안 깨진다.

---

## 5. 착수 순서와 검증

| 단계 | 내용 | 검증 | 로봇 |
|---|---|---|---|
| **S1** | L1 큐 변형 — 코드 + 에셋 + 체크 확장 | 호스트 테스트 · `audio-cues-check.sh` | 배포만 |
| **S2** | `MotionMenu.h` 상태기 + 테이블 (**전부 `verified=false`**) | **호스트 테스트 (로봇 불요)** | ✗ |
| **S3** | **미배선 모션 14종 실기 관찰** | 스탠드 거치 후 1종씩 재생·기록 | ✅ |
| **S4** | 메뉴 배선 + Action 홀드 + `verified` 갱신 | 실기 조작 | ✅ |
| **S5** | L3 시퀀스 | 실기 | ✅ |

### S3 를 S4 앞에 두는 이유

`verified=⬜` 14종은 **한 번도 실행해 본 적이 없다.** 페이지에 존재하고 체크섬이
유효하다는 것만 확인됐을 뿐, 실제 궤적은 미지다. `lie down`(p90)·`mul1`(p17, 20초)은
자세를 크게 바꾸므로 **스탠드 밖에서 돌리면 낙상**이다.

**S3 절차** (모션 1종당):

1. 스탠드 거치 확인 · 배터리 차단기 확보
2. `forge-cli motion play --page <N>` 또는 온보드에서 단발 재생
3. 관찰 기록: 실제 길이 · 최종 자세 · 위험 구간 · 상체/자세변경 분류
4. 안전하면 테이블의 `verified = true`
5. 위험하면 **메뉴에서 영구 제외**하고 그 이유를 표에 남긴다

## 6. 미검증 가정

| # | 가정 | 위험 | 확인 방법 | 차단 대상 |
|---|---|---|---|---|
| **M1** | 후면 START 가 실제로 이벤트를 낸다 | **L2 전체가 막힘** | `MotionStatus::BUTTON & 2` 로그 프로브 5분 | **S4** |
| M2 | 미배선 모션 14종이 안전하다 | 낙상 | S3 실기 관찰 | S4 |
| M3 | 메뉴 중 Action 홀드가 안정적 | 서보 발열 | 15초 타임아웃이 구조적으로 제한(§3.6-5). 추가로 5분 유지 후 온도 확인 | S4 |
| M4 | 항목명 0.5초가 탐색에 충분히 빠르다 | UX 저하 | S2 후 실제 렌더 길이 측정 | — |
| M5 | 메뉴 중 D-패드 재해석이 기존 롱프레스와 충돌 안 함 | 오발화 | `GpDpadShortAction`/`LongAction` 경로 확인 + 호스트 테스트 | S4 |

**M1 이 L2 의 전제**다. MODE 와 같은 `MotionStatus::BUTTON` 비트 경로이므로 가능성은
높지만, **후면 M1~M4 가 이벤트를 안 낸 전례**가 있어 확인 없이 착수하면 안 된다.

### M1 프로브 (로봇 기동 시 5분)

```bash
# 후면 START 를 5초 간격으로 3회 누르며 관찰
/usr/bin/ssh -n darwin 'for i in $(seq 1 60); do
  printf "%s " "$(cat /sys/... 2>/dev/null)"; sleep 0.5; done'
```
실제로는 브로커리지에 임시 로그 한 줄(`printf("[probe] BUTTON=%d\n", MotionStatus::BUTTON)`)을
넣어 재배포하는 편이 확실하다. **S2 는 M1 결과와 무관하게 진행 가능**하다.

## 7. 이 설계가 하지 않는 것

- **새 모션 제작** — 211개 빈 슬롯 활용은 별도 트랙. 공장 모션 14종 해금이 먼저다.
- **상하체 분리(걸으며 손 흔들기)** — `Walking` 이 팔을 밸런스에 쓰는지 미확인
  (ground-truth `U2`). **확인 전 착수 금지.**
- **하드웨어 변경** — 스피커·앰프·마이크 전부 현행 유지(사용자 확정 2026-07-26).
- **msync 변형** — 모션 비트 재정렬 비용이 달라 L2 이후 별건.

## 8. 롤백

| 단계 | 롤백 |
|---|---|
| L1 에셋 | 변형 `.wav` 삭제 후 재배포 → 자동으로 base 만 재생(하위 호환) |
| L1/L2 코드 | `demo.bak-<STAMP>` 복원 후 재기동 ([robot-ops.md](../agents/robot-ops.md) §4) |
| 메뉴 항목 개별 | 테이블의 `verified = false` → 재빌드 없이는 불가하므로, **위험 발견 시 즉시 바이너리 롤백** |

## 9. 기대 결과

| 지표 | 현재 | S5 완료 후 |
|---|---|---|
| 트리거 가능 모션 | 10 | **24 (+메뉴로 무제한 확장)** |
| 활용 음성 큐 | 28 / 49 | **49 + 변형 10 + 메뉴 32 ≈ 91** |
| 같은 동작 반복 시 | 항상 같은 대사 | **순환 변형** |
| 연속 모션 사이 간격 | 2.25s 오버헤드 | **≈0 (메뉴 중)** |
| 입력 여유 | 0 | 0 — 단, **천장이 사라짐** |
| 장편 연출 | 없음 | 20초급 쇼 2종 |
