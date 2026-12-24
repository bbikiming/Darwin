//! 모션 송신 게이트 — 저작한 모션이 서보에 닿기 전에 통과해야 하는 단일 검사.
//!
//! # 왜 따로 있는가
//!
//! 종전에는 검사가 두 갈래로 흩어져 있었다.
//!
//! - `control::JointController::precheck_motion` — HighRisk 확인 + 자기충돌 규칙.
//!   Rust `MotionPlayer` 만 부른다.
//! - `synth::validator::{joint_limit, velocity}` — 관절 한계·속도. `forge synth
//!   validate` 와 MCP 만 부른다.
//!
//! 그래서 가장 쓰기 쉬운 저작 경로(Motion Studio 의 "로봇에 실행")는 어느 쪽도
//! 거치지 않았다. 게이트는 두 갈래의 **합집합** 에, 지금까지 아무도 보지 않던 두
//! 가지(현재 자세에서 첫 step 으로 들어가는 전이, play_time 0 스텝)를 더한다.
//!
//! # 하드 / 권고
//!
//! - **하드** — 송신·커밋을 막는다. override 할 수 없다: 관절 한계, 하드 속도
//!   한계, 자기충돌, 진입 점프, 0 ms 점프, 확인 없는 HighRisk.
//! - **권고** — 사용자에게 보여 주되 막지 않는다: 경고 속도, Caution.
//!
//! 진입 전이에는 권고 구간이 없다 ([`ENTRY_MAX_RAW_PER_MS`] 참조).
//!
//! # 한 가지 출력
//!
//! [`validate_request_json`] 이 CLI·MCP·FFI 의 유일한 직렬화 지점이다. 세 곳이
//! 같은 입력에 같은 바이트를 내야 앱이 `cargo` 없이도 CLI 와 같은 판정을 보여 줄
//! 수 있다 (`tests/fixtures/gate_golden_*.json` 이 이를 고정).

use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::joint::{position_to_radians, JointId, JointLimits};
use crate::motion::{Motion, MotionPage, MotionStep, SafetyClass};
use crate::safety::self_collision::{arm_pair_collides, check_step, CollisionError};
use crate::synth::validator::joint_limit;
use crate::synth::validator::velocity::{MAX_RAW_PER_MS, WARN_RAW_PER_MS};

/// 리포트 JSON 스키마 버전. 필드 이름·의미가 바뀌면 올린다.
pub const GATE_SCHEMA_VERSION: u32 = 1;

/// 현재 자세(서보 present position)에서 0 ms 로 들어갈 때 허용하는 오차 (raw).
///
/// present position 은 goal 과 정확히 같지 않다 (정착 오차 + 백래시). 0 으로 두면
/// "이미 그 자세에 있는" 정상 경우까지 막는다. 23 raw ≈ 2°.
pub const ENTRY_SETTLE_TOLERANCE_RAW: u16 = 23;

/// 진입 전이(현재 자세 → 처음 받는 목표)의 속도 상한 (raw/ms). 넘으면 하드.
///
/// 페이지 안의 전이는 5.2 초과가 권고, 11.3 초과가 하드다. 진입은 권고 구간 없이
/// **5.2 초과가 곧 하드** 다. 이유:
///
/// - 페이지 안의 전이는 저작자가 만들고 미리보기로 본 것이다. 진입 전이는 아무도
///   저작하지 않았다 — 로봇이 마침 어디에 있느냐에 달렸고, 화면에도 나오지 않는다.
/// - 11.3 raw/ms 는 액추에이터 무부하 속도(약 3.7 raw/ms)의 세 배다. 그 기준으로는
///   2000 카운트(176°) 진입이 첫 step 177 ms 이상이면 통과했다 — 새 step 의 기본
///   길이(256 ms)에서 팔이 반 바퀴를 서보 최고 속도로 휘두른다. 종전 규칙이 막은
///   것은 일부러 짧게 잡은 픽스처뿐이었다.
///
/// 막혔을 때 사용자가 할 일은 분명하다: 첫 step 을 길게 하거나 로봇을 시작 자세
/// 가까이로 옮긴다. 느린 진입(예: 2000 카운트를 2 s 에)은 그대로 허용한다.
pub const ENTRY_MAX_RAW_PER_MS: f64 = WARN_RAW_PER_MS;

/// 서보로 실제 나가는 위치 비트 (`motion::player` 와 동일).
const POSITION_MASK: u16 = 0x0FFF;
/// 슬롯 무효 플래그 — 송출하지 않는다 (32767 스킵 마커도 이 비트를 포함).
const INVALID_BIT: u16 = 0x4000;
/// 토크 OFF 플래그 — 송출하지 않는다.
const TORQUE_OFF_BIT: u16 = 0x2000;
/// 검사 대상 관절 슬롯 수 (ID 1..=20).
const JOINT_SLOTS: usize = 20;

/// 소견의 무게.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GateSeverity {
    /// 송신·커밋을 막는다. override 불가.
    Hard,
    /// 보여 주기만 한다.
    Advisory,
}

/// 소견의 종류. JSON 에서는 snake_case 문자열 — 앱이 이 값으로 분기하므로
/// 이름을 바꾸면 [`GATE_SCHEMA_VERSION`] 을 올려야 한다.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GateRule {
    /// 관절 위치가 소프트웨어 한계 밖.
    JointLimit,
    /// step 사이 평균 속도 (raw/ms) 초과.
    Velocity,
    /// 룰 기반 자기충돌.
    SelfCollision,
    /// HighRisk 분류. 확인이 없으면 하드, 확인했으면 권고로 남는다.
    HighRisk,
    /// Caution 분류 — 항상 권고.
    CautionClass,
    /// play_time 0 인 step 이 관절을 움직인다 (시간 0 에 위치 점프).
    ZeroMsJump,
    /// 현재 자세에서 첫 목표로 가는 전이가 너무 크거나 빠르다.
    EntryJump,
}

/// 소견 한 건.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GateFinding {
    /// 종류.
    pub rule: GateRule,
    /// 무게.
    pub severity: GateSeverity,
    /// 해당 step index (0-based). 페이지 전체에 대한 소견이면 `null`.
    pub step: Option<u32>,
    /// 해당 관절 ID (1..=20). 특정 관절이 아니면 `null`.
    pub joint: Option<u8>,
    /// 측정값 — 규칙에 따라 raw 위치, raw 변화량, raw/ms.
    pub value: Option<f64>,
    /// 넘은 한계 — `value` 와 같은 단위.
    pub limit: Option<f64>,
    /// 사람이 읽는 설명 (영문, 로그·CLI 용). 앱은 `rule` 로 자체 문구를 만든다.
    pub message: String,
}

/// 판정.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GateVerdict {
    /// 소견 없음.
    Pass,
    /// 권고 소견만 있음 — 진행 가능.
    Advisory,
    /// 하드 소견이 하나 이상 — 진행 불가.
    Blocked,
}

/// 한 페이지의 게이트 결과.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GatePageReport {
    /// 페이지 ID.
    pub page_id: u8,
    /// 페이지 이름.
    pub page_name: String,
    /// 페이지가 선언한 안전 분류.
    pub safety_class: SafetyClass,
    /// 이 페이지의 판정.
    pub verdict: GateVerdict,
    /// 소견 목록 — step, 관절 순.
    pub findings: Vec<GateFinding>,
}

/// 게이트 리포트 — CLI·MCP·FFI 공용.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GateReport {
    /// [`GATE_SCHEMA_VERSION`].
    pub schema: u32,
    /// 전체 판정 (가장 나쁜 페이지 기준).
    pub verdict: GateVerdict,
    /// 하드 소견 수.
    pub hard_count: u32,
    /// 권고 소견 수.
    pub advisory_count: u32,
    /// 첫 페이지가 명령하는 **모든** 관절의 진입 전이를 실제로 검사했는가.
    ///
    /// 현재 자세가 주어지지 않았거나, 주어졌어도 명령하는 관절 중 하나라도 현재
    /// 위치를 모르면(누락 · 0..=4095 밖의 값) `false` 다. 종전에는 "아는 관절이
    /// 하나라도 있으면 true" 여서, 머리 자세만 넘기고 팔을 크게 움직이는 요청이
    /// 검사받은 것처럼 보였다.
    ///
    /// 페이지가 여럿이면 주어진 자세는 첫 페이지의 출발점일 뿐이다 — 둘째 페이지부터
    /// 관절을 하나라도 명령하면 그 진입은 검사하지 못한 것이므로 `false` 다.
    ///
    /// `false` 면 "진입 소견 없음" 은 "안전" 이 아니라 "보지 못함" 이다 — 호출자가
    /// 이 값을 보고 송신을 거부할지 정한다 (Motion Studio 는 거부한다).
    pub entry_checked: bool,
    /// 페이지별 결과.
    pub pages: Vec<GatePageReport>,
}

/// 게이트 옵션. JSON 의 `options` 객체.
///
/// 모르는 필드는 거부한다 — 오타 난 `confirm_risk` 가 조용히 무시되는 것보다
/// 요청이 실패하는 편이 안전하다.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct GateOptions {
    /// 사용자가 HighRisk 실행을 명시적으로 확인했다.
    pub confirm_risk: bool,
    /// 현재 자세 — 슬롯 index == 관절 ID (0 은 미사용). `null` 슬롯은 "모름".
    /// 주어지면 첫 페이지의 진입 전이를 검사한다.
    pub current_pose: Option<Vec<Option<u16>>>,
    /// 진입 변화량 상한 (raw). 시간과 무관하게 이보다 큰 진입은 하드.
    ///
    /// 보간 없이 목표를 한 번에 쓰는 단일 자세 적용(슬라이더 LIVE 편집)용 —
    /// 그 경우 play_time 은 서보가 실제로 쓰는 시간이 아니다.
    pub entry_max_delta_raw: Option<u16>,
}

/// [`validate_request_json`] 의 입력.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GateRequest {
    /// 검사할 모션 (`Motion` JSON 그대로).
    pub motion: Motion,
    /// 옵션. 생략하면 기본값 (확인 없음, 현재 자세 모름).
    #[serde(default)]
    pub options: GateOptions,
}

/// 게이트 호출 자체가 실패한 경우 (모션이 나쁜 것과 구분).
#[derive(Debug, Error)]
pub enum GateError {
    /// 요청 JSON 을 해석하지 못함.
    #[error("invalid gate request: {0}")]
    BadRequest(String),
    /// 페이지가 하나도 없음 — "소견 없음" 으로 통과시키지 않는다.
    #[error("motion has no pages")]
    EmptyMotion,
    /// 리포트 직렬화 실패.
    #[error("serialize gate report: {0}")]
    Serialize(String),
}

impl GateFinding {
    fn hard(rule: GateRule, message: String) -> Self {
        Self {
            rule,
            severity: GateSeverity::Hard,
            step: None,
            joint: None,
            value: None,
            limit: None,
            message,
        }
    }

    fn advisory(rule: GateRule, message: String) -> Self {
        Self {
            severity: GateSeverity::Advisory,
            ..Self::hard(rule, message)
        }
    }

    fn at(mut self, step: usize, joint: Option<u8>) -> Self {
        self.step = Some(step as u32);
        self.joint = joint;
        self
    }

    fn measured(mut self, value: f64, limit: f64) -> Self {
        self.value = Some(round3(value));
        self.limit = Some(round3(limit));
        self
    }

    /// 하드 소견인가.
    pub fn is_hard(&self) -> bool {
        self.severity == GateSeverity::Hard
    }
}

impl GatePageReport {
    /// 하드 소견이 하나라도 있는가.
    pub fn is_blocked(&self) -> bool {
        self.verdict == GateVerdict::Blocked
    }
}

impl GateReport {
    /// 하드 소견이 하나라도 있는가.
    pub fn is_blocked(&self) -> bool {
        self.verdict == GateVerdict::Blocked
    }

    /// 모든 페이지의 하드 소견.
    pub fn hard_findings(&self) -> impl Iterator<Item = &GateFinding> {
        self.pages
            .iter()
            .flat_map(|p| p.findings.iter())
            .filter(|f| f.is_hard())
    }

    /// CLI·MCP·FFI 공용 JSON (pretty). 세 경로가 바이트 단위로 같은 문자열을 낸다.
    pub fn to_json(&self) -> Result<String, GateError> {
        serde_json::to_string_pretty(self).map_err(|e| GateError::Serialize(e.to_string()))
    }

    /// 사람이 읽는 줄 단위 요약 — CLI 텍스트 출력과 MCP 거부 메시지가 같이 쓴다.
    pub fn summary_lines(&self) -> Vec<String> {
        let mut lines = Vec::new();
        for page in &self.pages {
            lines.push(format!(
                "# Page {} '{}' — {}",
                page.page_id,
                page.page_name,
                verdict_label(page.verdict)
            ));
            for f in &page.findings {
                let mark = if f.is_hard() {
                    "✗ HARD    "
                } else {
                    "! ADVISORY"
                };
                lines.push(format!("  {mark} {:<14} {}", rule_label(f.rule), f.message));
            }
        }
        lines.push(format!(
            "Overall: {} — {} hard, {} advisory{}",
            verdict_label(self.verdict),
            self.hard_count,
            self.advisory_count,
            if self.entry_checked {
                ""
            } else {
                " (entry transition NOT checked: current pose missing for a commanded joint)"
            }
        ));
        lines
    }
}

fn verdict_label(v: GateVerdict) -> &'static str {
    match v {
        GateVerdict::Pass => "PASS",
        GateVerdict::Advisory => "ADVISORY",
        GateVerdict::Blocked => "BLOCKED",
    }
}

fn rule_label(r: GateRule) -> &'static str {
    match r {
        GateRule::JointLimit => "joint_limit",
        GateRule::Velocity => "velocity",
        GateRule::SelfCollision => "self_collision",
        GateRule::HighRisk => "high_risk",
        GateRule::CautionClass => "caution_class",
        GateRule::ZeroMsJump => "zero_ms_jump",
        GateRule::EntryJump => "entry_jump",
    }
}

/// 소수 셋째 자리 반올림 — 골든 JSON 이 부동소수 꼬리에 흔들리지 않게.
fn round3(x: f64) -> f64 {
    (x * 1000.0).round() / 1000.0
}

/// 슬롯 값이 서보로 나가는 목표면 그 값(하위 12비트), 아니면 `None`.
///
/// `motion::player::step_to_targets` 와 같은 해석 — INVALID / TORQUE_OFF 슬롯은
/// 송출되지 않는다. (player 는 raw 0 도 건너뛰지만 게이트는 0 을 "−180° 로 가라"
/// 는 실제 값으로 본다. 더 엄격한 쪽을 택한 것이다.)
fn valid_target(raw: u16) -> Option<u16> {
    if raw & (INVALID_BIT | TORQUE_OFF_BIT) != 0 {
        None
    } else {
        Some(raw & POSITION_MASK)
    }
}

fn joint_name(slot: usize) -> &'static str {
    JointId::from_byte(slot as u8)
        .map(JointId::snake_name)
        .unwrap_or("joint")
}

fn collision_joint(e: &CollisionError) -> Option<u8> {
    match e {
        CollisionError::KneeHyperextension { joint, .. }
        | CollisionError::HipRollOverflow { joint, .. }
        | CollisionError::ShoulderRollOverflow { joint, .. } => Some(*joint as u8),
        CollisionError::ArmHeadCollision { .. } => None,
    }
}

/// 관절별 "직전 목표" 추적 상태.
#[derive(Clone, Copy)]
struct Prev {
    /// 직전 목표 raw.
    value: u16,
    /// 그 값이 페이지의 step 이 아니라 **측정된 현재 자세** 에서 왔는가.
    /// 그렇다면 여기서 나가는 전이는 "진입" 이다.
    measured: bool,
}

/// step 사이 전이 검사 — 속도, 0 ms 점프, 진입 점프.
///
/// **체인 의미** 로 본다: 어떤 step 에서 INVALID 인 관절은 직전 목표를 유지하므로
/// (ROBOTIS `Action.cpp:554-557`), A(유효) → B(INVALID) → C(유효) 의 이동은 C 의
/// play_time 안에 일어난다. 인접 step 만 비교하는 V2 는 이 경우를 건너뛴다.
/// 유효한 인접 쌍에 대해서는 V2 와 같은 식·같은 임계다.
///
/// 반환값: 출발점을 몰라 **진입을 검사하지 못한 관절 수** (`entry_checked` 의 근거).
fn scan_transitions(
    page: &MotionPage,
    initial: &[Option<Prev>; JOINT_SLOTS + 1],
    entry_max_delta_raw: Option<u16>,
    out: &mut Vec<GateFinding>,
) -> usize {
    let mut prev = *initial;
    let mut unchecked = 0usize;
    // speed 0 — 온보드 재생기는 step 시간을 1틱으로 줄이고, pause 계산
    // (`(pause << 5) / header.speed`, Action.cpp:540)에서 0 으로 나눈다.
    if page.speed == 0 {
        out.push(GateFinding::hard(
            GateRule::Velocity,
            "page speed is 0: the onboard player collapses every step to one 8 ms tick \
             and divides by zero when computing the pause"
                .to_string(),
        ));
    }
    for (k, step) in page.steps.iter().enumerate() {
        unchecked += scan_step(k, step, page.speed, &mut prev, entry_max_delta_raw, out);
    }
    // repeat > 1 이면 마지막 step 뒤에 다시 처음으로 돌아가 **모든 step 을** 한 번 더
    // 지난다. step 0 만 다시 보면 부족하다: step 0 에서 INVALID 인 관절은 마지막 step 의
    // 값을 유지한 채 step 1 로 들어가므로, 되돌이의 실제 이동은 step 1 (또는 그 뒤)의
    // play_time 안에 일어난다. 두 번째 바퀴부터는 상태가 같으므로 한 바퀴면 충분하다.
    // 첫 바퀴와 같은 전이는 같은 소견을 내므로 새로 나온 것만 남긴다.
    if page.repeat > 1 {
        let mut wrap = Vec::new();
        for (k, step) in page.steps.iter().enumerate() {
            unchecked += scan_step(k, step, page.speed, &mut prev, None, &mut wrap);
        }
        for f in wrap {
            if !out.contains(&f) {
                out.push(f);
            }
        }
    }
    unchecked
}

/// step 하나가 실제로 걸리는 시간(ms) 중 **짧은 쪽**.
///
/// 같은 페이지가 두 곳에서 재생된다:
/// - 호스트 (`MotionPlayer`, 앱의 `MotionExecutor`): `play_time × 8 ms`. speed 를 보지 않는다.
/// - 온보드 (ROBOTIS `Action.cpp:541-543,632`, TIME_BASE): `max(1, (time × speed) >> 5)` 틱,
///   1틱 ≈ 8 ms. speed 32 가 1.0배이고 **작을수록 빠르다**.
///
/// 게이트는 커밋 전 마지막 검사이고 커밋된 페이지는 온보드에서 재생되므로, 둘 중 더 빠른
/// 쪽으로 속도를 계산한다. 종전에는 호스트 시간만 봐서 speed 가 작은 페이지가 실제보다
/// 느린 것으로 계산됐다 (통합 리뷰, 2026-12).
///
/// `play_time == 0` 은 0 을 돌려준다 — 호스트에서는 실제로 0 ms 이고, 그 경우는
/// 0 ms 점프 규칙이 따로 본다.
fn effective_play_ms(play_time: u8, speed: u8) -> f64 {
    if play_time == 0 {
        return 0.0;
    }
    let host_ms = play_time as f64 * 8.0;
    let onboard_ticks = ((play_time as u32 * speed as u32) >> 5).max(1);
    host_ms.min(onboard_ticks as f64 * 8.0)
}

fn scan_step(
    k: usize,
    step: &MotionStep,
    page_speed: u8,
    prev: &mut [Option<Prev>; JOINT_SLOTS + 1],
    entry_max_delta_raw: Option<u16>,
    out: &mut Vec<GateFinding>,
) -> usize {
    let play_ms = effective_play_ms(step.play_time, page_speed);
    let mut unchecked = 0usize;
    for (slot, prev_slot) in prev.iter_mut().enumerate().skip(1) {
        let Some(target) = valid_target(step.positions[slot]) else {
            continue;
        };
        let name = joint_name(slot);
        let joint = Some(slot as u8);
        match *prev_slot {
            None => {
                // 직전 목표를 모른다. 시간이 있으면 판단할 수 없고(진입 미검사),
                // 시간이 0 이면 "어디서 오든 즉시 그 자리로" 이므로 막는다.
                unchecked += 1;
                if play_ms == 0.0 {
                    out.push(
                        GateFinding::hard(
                            GateRule::ZeroMsJump,
                            format!(
                                "step {k}: {name} is commanded to {target} with play_time 0 \
                                 from an unknown position"
                            ),
                        )
                        .at(k, joint),
                    );
                }
            }
            Some(p) => {
                let delta = (target as i32 - p.value as i32).unsigned_abs() as u16;
                let mut hard_entry = false;
                if p.measured {
                    if let Some(f) = entry_outside_limits(k, slot, p.value) {
                        hard_entry = true;
                        out.push(f);
                    }
                }
                if hard_entry {
                    // 출발점부터 한계 밖 — 속도·변화량 소견을 덧붙여도 같은 관절의
                    // 같은 문제다.
                } else if play_ms == 0.0 {
                    let (rule, tol) = if p.measured {
                        (GateRule::EntryJump, ENTRY_SETTLE_TOLERANCE_RAW)
                    } else {
                        (GateRule::ZeroMsJump, 0)
                    };
                    if delta > tol {
                        hard_entry = p.measured;
                        out.push(
                            GateFinding::hard(
                                rule,
                                format!(
                                    "step {k}: {name} jumps {delta} raw ({} → {target}) \
                                     with play_time 0",
                                    p.value
                                ),
                            )
                            .at(k, joint)
                            .measured(delta as f64, tol as f64),
                        );
                    }
                } else if p.measured {
                    // 진입 — 권고 구간 없음 (`ENTRY_MAX_RAW_PER_MS`).
                    let speed = delta as f64 / play_ms;
                    if speed > ENTRY_MAX_RAW_PER_MS {
                        hard_entry = true;
                        out.push(
                            GateFinding::hard(
                                GateRule::EntryJump,
                                format!(
                                    "step {k}: {name} entry {speed:.2} raw/ms > \
                                     {ENTRY_MAX_RAW_PER_MS:.2} entry max \
                                     ({delta} raw in {play_ms:.0} ms)"
                                ),
                            )
                            .at(k, joint)
                            .measured(speed, ENTRY_MAX_RAW_PER_MS),
                        );
                    }
                } else {
                    let speed = delta as f64 / play_ms;
                    if speed > MAX_RAW_PER_MS {
                        out.push(
                            GateFinding::hard(
                                GateRule::Velocity,
                                format!(
                                    "step {k}: {name} {speed:.2} raw/ms > \
                                     {MAX_RAW_PER_MS:.2} hard max ({delta} raw in {play_ms:.0} ms)"
                                ),
                            )
                            .at(k, joint)
                            .measured(speed, MAX_RAW_PER_MS),
                        );
                    } else if speed > WARN_RAW_PER_MS {
                        out.push(
                            GateFinding::advisory(
                                GateRule::Velocity,
                                format!(
                                    "step {k}: {name} {speed:.2} raw/ms > \
                                     {WARN_RAW_PER_MS:.2} warn ({delta} raw in {play_ms:.0} ms)"
                                ),
                            )
                            .at(k, joint)
                            .measured(speed, WARN_RAW_PER_MS),
                        );
                    }
                }
                // 시간과 무관한 진입 변화량 상한 (단일 자세 적용용). 같은 관절에
                // 이미 하드 진입 소견이 있으면 중복해서 쌓지 않는다.
                if p.measured && !hard_entry {
                    if let Some(max_delta) = entry_max_delta_raw {
                        if delta > max_delta {
                            out.push(
                                GateFinding::hard(
                                    GateRule::EntryJump,
                                    format!(
                                        "step {k}: {name} entry delta {delta} raw \
                                         ({} → {target}) > {max_delta} raw limit",
                                        p.value
                                    ),
                                )
                                .at(k, joint)
                                .measured(delta as f64, max_delta as f64),
                            );
                        }
                    }
                }
            }
        }
        *prev_slot = Some(Prev {
            value: target,
            measured: false,
        });
    }
    unchecked
}

/// 명령할 관절의 **지금 위치** 가 소프트웨어 한계 밖이면 하드 소견.
///
/// 호스트 스트리밍은 지금 위치에서 첫 목표까지 보간해 보내는데, 송신 계층
/// (`JointController::set_positions_many`)은 한계 밖 값을 조용히 한계로 당긴다.
/// 그러면 첫 프레임이 "지금 위치 → 한계" 의 점프가 되고, 게이트가 본 느린 평균
/// 속도와 실제로 나가는 명령이 달라진다. 정착 오차만큼은 허용한다 — 한계에 걸쳐
/// 서 있는 관절의 present position 은 한계를 몇 카운트 넘을 수 있다.
fn entry_outside_limits(k: usize, slot: usize, measured: u16) -> Option<GateFinding> {
    let joint = JointId::from_byte(slot as u8)?;
    let limits = JointLimits::for_joint(joint);
    let lo = limits
        .position_min
        .saturating_sub(ENTRY_SETTLE_TOLERANCE_RAW);
    let hi = limits
        .position_max
        .saturating_add(ENTRY_SETTLE_TOLERANCE_RAW);
    if (lo..=hi).contains(&measured) {
        return None;
    }
    let nearest = if measured < lo {
        limits.position_min
    } else {
        limits.position_max
    };
    Some(
        GateFinding::hard(
            GateRule::EntryJump,
            format!(
                "step {k}: {} is at {measured} now, outside its limits [{}, {}] — \
                 move it inside the limits before sending",
                joint.snake_name(),
                limits.position_min,
                limits.position_max
            ),
        )
        .at(k, Some(slot as u8))
        .measured(measured as f64, nearest as f64),
    )
}

/// 팔 두 관절 규칙을 **유지 중인 값까지 넣어** 다시 본다.
///
/// `check_step` 은 한 step 안에서 어깨 pitch 와 팔꿈치가 모두 유효할 때만 규칙을
/// 본다. 그런데 INVALID 슬롯은 "직전 목표 유지" 다 — step 0 에서 어깨를 −100° 로
/// 보내고 step 1 에서 어깨는 INVALID 로 둔 채 팔꿈치만 +100° 로 보내면 로봇은
/// 금지된 자세가 되는데도 어느 step 도 규칙에 걸리지 않았다 (같은 자세를 한 step
/// 에 적으면 막힌다). 속도 검사와 같은 체인 의미로 맞춘다.
///
/// 한쪽만 이 step 에서 명령되고 다른 쪽이 유지 중(직전 step 의 목표, 또는 측정된
/// 현재 자세)인 경우만 본다. 둘 다 유효하면 `check_step` 이 이미 봤고, 둘 다 유지
/// 중이면 그 자세는 마지막으로 명령된 step 에서 이미 봤다.
fn scan_held_arm_pairs(
    page: &MotionPage,
    initial: &[Option<Prev>; JOINT_SLOTS + 1],
    out: &mut Vec<GateFinding>,
) {
    const PAIRS: [(JointId, JointId); 2] = [
        (JointId::RShoulderPitch, JointId::RElbow),
        (JointId::LShoulderPitch, JointId::LElbow),
    ];
    let deg = |raw: u16| position_to_radians(raw).to_degrees();
    let mut held: [Option<u16>; JOINT_SLOTS + 1] = [None; JOINT_SLOTS + 1];
    for (slot, h) in held.iter_mut().enumerate() {
        *h = initial[slot].map(|p| p.value);
    }
    let mut found: Vec<GateFinding> = Vec::new();
    let mut scan = |k: usize, step: &MotionStep, held: &mut [Option<u16>; JOINT_SLOTS + 1]| {
        for (sp_j, el_j) in PAIRS {
            let (sp_slot, el_slot) = (sp_j as usize, el_j as usize);
            let sp_now = valid_target(step.positions[sp_slot]);
            let el_now = valid_target(step.positions[el_slot]);
            let (sp, el, commanded) = match (sp_now, el_now) {
                (Some(sp), None) => (Some(sp), held[el_slot], sp_slot),
                (None, Some(el)) => (held[sp_slot], Some(el), el_slot),
                _ => continue,
            };
            let (Some(sp), Some(el)) = (sp, el) else {
                continue;
            };
            let (sp_deg, el_deg) = (deg(sp), deg(el));
            let already = found
                .iter()
                .any(|f| f.step == Some(k as u32) && f.joint == Some(commanded as u8));
            if arm_pair_collides(sp_deg, el_deg) && !already {
                found.push(
                    GateFinding::hard(
                        GateRule::SelfCollision,
                        format!(
                            "step {k}: arm risks collision: shoulder_pitch={sp_deg:.1} \
                             elbow={el_deg:.1} ({} is held from before this step)",
                            joint_name(if commanded == sp_slot {
                                el_slot
                            } else {
                                sp_slot
                            })
                        ),
                    )
                    .at(k, Some(commanded as u8)),
                );
            }
        }
        for (slot, h) in held.iter_mut().enumerate().skip(1) {
            if let Some(t) = valid_target(step.positions[slot]) {
                *h = Some(t);
            }
        }
    };
    for (k, step) in page.steps.iter().enumerate() {
        scan(k, step, &mut held);
    }
    // repeat > 1 — 모든 step 이 마지막 step 의 유지값 위에서 한 바퀴 더 실행된다
    // (`scan_transitions` 의 되돌이와 같은 이유로 step 0 만으로는 부족하다).
    if page.repeat > 1 {
        for (k, step) in page.steps.iter().enumerate() {
            scan(k, step, &mut held);
        }
    }
    let mut unique: Vec<GateFinding> = Vec::new();
    for f in found {
        if !unique.contains(&f) {
            unique.push(f);
        }
    }
    let mut found = unique;
    out.append(&mut found);
}

/// 현재 자세 벡터 → 관절별 초기 상태. 범위를 벗어난 값(>4095)은 "모름" 으로 둔다 —
/// 잘못된 측정값으로 진입 검사를 통과시키지 않기 위해서다.
fn initial_from_pose(pose: Option<&[Option<u16>]>) -> [Option<Prev>; JOINT_SLOTS + 1] {
    let mut initial = [None; JOINT_SLOTS + 1];
    let Some(pose) = pose else {
        return initial;
    };
    for (slot, entry) in initial.iter_mut().enumerate().skip(1) {
        if let Some(Some(raw)) = pose.get(slot) {
            if *raw <= POSITION_MASK {
                *entry = Some(Prev {
                    value: *raw,
                    measured: true,
                });
            }
        }
    }
    initial
}

/// 한 페이지를 게이트에 통과시킨다.
///
/// `current_pose` 는 이 페이지가 **실제로 처음 실행되는 페이지** 일 때만 넘긴다
/// (체인의 두 번째 페이지부터는 직전 페이지의 끝 자세가 현재 자세다).
pub fn gate_page(
    page: &MotionPage,
    options: &GateOptions,
    current_pose: Option<&[Option<u16>]>,
) -> GatePageReport {
    gate_page_inner(page, options, current_pose).0
}

/// [`gate_page`] + 출발점을 몰라 진입을 검사하지 못한 관절 수.
fn gate_page_inner(
    page: &MotionPage,
    options: &GateOptions,
    current_pose: Option<&[Option<u16>]>,
) -> (GatePageReport, usize) {
    let mut findings: Vec<GateFinding> = Vec::new();

    // 1) 안전 분류 — precheck_motion 과 같은 규칙. 확인했더라도 기록은 남긴다.
    match page.safety_class {
        SafetyClass::HighRisk if !options.confirm_risk => findings.push(GateFinding::hard(
            GateRule::HighRisk,
            format!(
                "page '{}' is HighRisk — explicit confirmation required",
                page.name
            ),
        )),
        SafetyClass::HighRisk => findings.push(GateFinding::advisory(
            GateRule::HighRisk,
            format!(
                "page '{}' is HighRisk — confirmed by the operator",
                page.name
            ),
        )),
        SafetyClass::Caution => findings.push(GateFinding::advisory(
            GateRule::CautionClass,
            format!(
                "page '{}' is Caution — flat ground, observed environment only",
                page.name
            ),
        )),
        SafetyClass::Safe => {}
    }

    // 2) 관절 한계 — V1 과 같은 목록.
    for v in joint_limit::violations(page) {
        findings.push(
            GateFinding::hard(
                GateRule::JointLimit,
                format!(
                    "step {}: {} raw={} out of [{}, {}]",
                    v.step,
                    v.joint.snake_name(),
                    v.value,
                    v.min,
                    v.max
                ),
            )
            .at(v.step, Some(v.joint as u8))
            .measured(
                v.value as f64,
                if v.value < v.min { v.min } else { v.max } as f64,
            ),
        );
    }

    // 3) 자기충돌 — precheck_motion / V3 와 같은 규칙.
    for (k, step) in page.steps.iter().enumerate() {
        if let Err(errs) = check_step(step) {
            for e in errs {
                findings.push(
                    GateFinding::hard(GateRule::SelfCollision, format!("step {k}: {e}"))
                        .at(k, collision_joint(&e)),
                );
            }
        }
    }

    // 3b) 자기충돌 — 한쪽 관절이 유지 중인 두 관절 규칙 (체인 의미).
    let initial = initial_from_pose(current_pose);
    scan_held_arm_pairs(page, &initial, &mut findings);

    // 4) 전이 — 속도 / 0 ms / 진입.
    let unchecked_entries =
        scan_transitions(page, &initial, options.entry_max_delta_raw, &mut findings);

    // 안정 정렬: step 없는 페이지 소견 먼저, 그다음 step·관절 순. 같은 자리의
    // 소견은 넣은 순서(규칙 순)를 유지한다 — 골든 JSON 의 순서를 고정한다.
    findings.sort_by_key(|f| (f.step.map(|s| s as i64).unwrap_or(-1), f.joint.unwrap_or(0)));

    let verdict = verdict_of(&findings);
    (
        GatePageReport {
            page_id: page.id,
            page_name: page.name.clone(),
            safety_class: page.safety_class,
            verdict,
            findings,
        },
        unchecked_entries,
    )
}

fn verdict_of(findings: &[GateFinding]) -> GateVerdict {
    if findings.iter().any(GateFinding::is_hard) {
        GateVerdict::Blocked
    } else if findings.is_empty() {
        GateVerdict::Pass
    } else {
        GateVerdict::Advisory
    }
}

/// 모션(페이지 목록) 전체를 게이트에 통과시킨다.
///
/// 진입 전이는 첫 페이지에만 적용한다. 페이지가 하나도 없으면 에러 — 빈 모션을
/// "소견 없음 = 통과" 로 돌려주지 않는다.
pub fn gate_motion(pages: &[MotionPage], options: &GateOptions) -> Result<GateReport, GateError> {
    if pages.is_empty() {
        return Err(GateError::EmptyMotion);
    }
    let pose = options.current_pose.as_deref();
    // 자세가 주어졌고, **어느 페이지에서도** 출발점을 모르는 채 명령되는 관절이 하나도
    // 없을 때만 "검사했다" 고 말한다.
    //
    // 주어진 자세는 첫 페이지의 출발점이다. 둘째 페이지부터는 출발점을 모른다 — 입력이
    // 이어서 재생되는 순서인지, 서로 무관한 페이지 묶음(라이브러리 조사)인지 게이트는 알 수
    // 없으므로 앞 페이지의 끝 자세를 이어 붙이지 않는다. 대신 그 페이지들의 진입을 검사하지
    // 못했다는 사실을 숨기지 않는다: 종전에는 첫 페이지만 보고 `entry_checked: true` 를 냈다
    // (통합 리뷰, 2026-12). 페이지 사이 전이를 검사하려면 페이지마다 따로 부르고 그때의
    // 자세를 넘긴다.
    let mut entry_checked = pose.is_some();
    let page_reports: Vec<GatePageReport> = pages
        .iter()
        .enumerate()
        .map(|(i, p)| {
            let (report, unchecked) = gate_page_inner(p, options, if i == 0 { pose } else { None });
            if unchecked > 0 {
                entry_checked = false;
            }
            report
        })
        .collect();

    let hard_count = page_reports
        .iter()
        .flat_map(|p| p.findings.iter())
        .filter(|f| f.is_hard())
        .count() as u32;
    let advisory_count = page_reports
        .iter()
        .map(|p| p.findings.len() as u32)
        .sum::<u32>()
        - hard_count;
    let verdict = if hard_count > 0 {
        GateVerdict::Blocked
    } else if advisory_count > 0 {
        GateVerdict::Advisory
    } else {
        GateVerdict::Pass
    };

    Ok(GateReport {
        schema: GATE_SCHEMA_VERSION,
        verdict,
        hard_count,
        advisory_count,
        entry_checked,
        pages: page_reports,
    })
}

/// 요청 JSON → 리포트. CLI·MCP·FFI 가 공유하는 구조화 진입점.
pub fn validate_request(request_json: &str) -> Result<GateReport, GateError> {
    let req: GateRequest =
        serde_json::from_str(request_json).map_err(|e| GateError::BadRequest(e.to_string()))?;
    gate_motion(&req.motion.pages, &req.options)
}

/// 요청 JSON → 리포트 JSON. **CLI·MCP·FFI 의 유일한 직렬화 지점.**
///
/// 입력: `{"motion": <Motion>, "options": {"confirm_risk": bool,
/// "current_pose": [null|u16; 31], "entry_max_delta_raw": u16}}` — `options` 와 그
/// 안의 필드는 모두 생략 가능.
pub fn validate_request_json(request_json: &str) -> Result<String, GateError> {
    validate_request(request_json)?.to_json()
}

/// 게이트 요청(`{"motion": …, "options": …}`) 또는 맨 `Motion` JSON 을 받아 요청으로
/// 만든다. `forge synth validate <파일>` 이 두 형식을 모두 받도록 — 기존에 쓰던
/// Motion 파일을 그대로 넘겨도 되고, 현재 자세까지 담은 요청 파일을 넘겨도 된다.
pub fn parse_request_or_motion(json: &str) -> Result<GateRequest, GateError> {
    match serde_json::from_str::<GateRequest>(json) {
        Ok(req) => Ok(req),
        Err(request_err) => match Motion::from_json(json) {
            Ok(motion) => Ok(GateRequest {
                motion,
                options: GateOptions::default(),
            }),
            Err(motion_err) => Err(GateError::BadRequest(format!(
                "neither a gate request ({request_err}) nor a Motion ({motion_err})"
            ))),
        },
    }
}

/// `Motion` JSON 과 옵션으로 요청 JSON 을 만든다 — CLI·MCP 가 손으로 문자열을
/// 이어 붙이지 않도록.
pub fn build_request_json(motion: &Motion, options: &GateOptions) -> Result<String, GateError> {
    #[derive(Serialize)]
    struct Out<'a> {
        motion: &'a Motion,
        options: &'a GateOptions,
    }
    serde_json::to_string(&Out { motion, options }).map_err(|e| GateError::Serialize(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::joint::degrees_to_position;
    use crate::motion::page::NUM_JOINTS_IN_STEP;

    fn step(play_time: u8, overrides: &[(usize, u16)]) -> MotionStep {
        let mut positions = [2048u16; NUM_JOINTS_IN_STEP];
        positions[0] = INVALID_BIT;
        for slot in positions.iter_mut().skip(21) {
            *slot = INVALID_BIT;
        }
        for &(slot, raw) in overrides {
            positions[slot] = raw;
        }
        MotionStep {
            positions,
            pause_time: 0,
            play_time,
        }
    }

    fn page(steps: Vec<MotionStep>) -> MotionPage {
        MotionPage {
            id: 100,
            name: "t".to_string(),
            steps,
            ..Default::default()
        }
    }

    fn pose_all(raw: u16) -> Vec<Option<u16>> {
        let mut v = vec![Some(raw); 31];
        v[0] = None;
        v
    }

    fn rules(report: &GatePageReport, sev: GateSeverity) -> Vec<GateRule> {
        report
            .findings
            .iter()
            .filter(|f| f.severity == sev)
            .map(|f| f.rule)
            .collect()
    }

    #[test]
    fn neutral_page_passes_with_no_findings() {
        let r = gate_page(&page(vec![step(32, &[])]), &GateOptions::default(), None);
        assert_eq!(r.verdict, GateVerdict::Pass, "{r:?}");
        assert!(r.findings.is_empty());
    }

    #[test]
    fn joint_limit_violation_is_hard_and_names_step_and_joint() {
        // head_tilt 한계 ±45° → raw 3000 (≈ +83.7°) 은 밖.
        let r = gate_page(
            &page(vec![step(125, &[]), step(125, &[(20, 3000)])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(r.verdict, GateVerdict::Blocked);
        let f = r
            .findings
            .iter()
            .find(|f| f.rule == GateRule::JointLimit)
            .expect("joint_limit finding");
        assert!(f.is_hard());
        assert_eq!(f.step, Some(1));
        assert_eq!(f.joint, Some(20));
        assert_eq!(f.value, Some(3000.0));
    }

    #[test]
    fn hard_velocity_is_blocked_and_warn_velocity_is_advisory() {
        // 8 ms 에 100 raw = 12.5 raw/ms > 11.3 → 하드.
        let fast = gate_page(
            &page(vec![step(16, &[(1, 2000)]), step(1, &[(1, 2100)])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(rules(&fast, GateSeverity::Hard), vec![GateRule::Velocity]);

        // 8 ms 에 60 raw = 7.5 raw/ms — 5.2 < x < 11.3 → 권고.
        let warn = gate_page(
            &page(vec![step(16, &[(1, 2000)]), step(1, &[(1, 2060)])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(warn.verdict, GateVerdict::Advisory);
        assert_eq!(
            rules(&warn, GateSeverity::Advisory),
            vec![GateRule::Velocity]
        );
    }

    #[test]
    fn velocity_follows_a_joint_held_across_an_invalid_step() {
        // A(2000) → B(INVALID: 유지) → C(2100, 8 ms). 인접 비교(V2)는 두 쌍 모두
        // 건너뛰지만 서보는 C 의 8 ms 안에 100 raw 를 움직인다.
        use crate::synth::validator::velocity::VelocityValidator;
        use crate::synth::validator::Validator;
        let p = page(vec![
            step(16, &[(1, 2000)]),
            step(16, &[(1, INVALID_BIT)]),
            step(1, &[(1, 2100)]),
        ]);
        assert!(
            !VelocityValidator.validate(&p).unwrap().is_fail(),
            "전제: 인접 비교는 이 경우를 놓친다"
        );
        let r = gate_page(&p, &GateOptions::default(), None);
        let f = &r.findings[0];
        assert_eq!(
            (f.rule, f.step, f.joint),
            (GateRule::Velocity, Some(2), Some(1))
        );
        assert!(f.is_hard());
    }

    #[test]
    fn zero_ms_step_that_moves_a_joint_is_hard() {
        let r = gate_page(
            &page(vec![step(32, &[]), step(0, &[(5, 2049)])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::ZeroMsJump]);
        assert_eq!(r.findings[0].joint, Some(5));
    }

    #[test]
    fn zero_ms_step_that_changes_nothing_is_allowed() {
        // 같은 자세를 0 ms 로 다시 쓰는 것은 점프가 아니다 (pause 만 쓰는 step).
        let r = gate_page(
            &page(vec![step(32, &[]), step(0, &[])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(r.verdict, GateVerdict::Pass, "{r:?}");
    }

    #[test]
    fn zero_ms_first_step_without_a_known_pose_is_hard() {
        // 어디에 있든 즉시 그 자리로 — 현재 자세를 모르면 변화량이 0 이라고
        // 가정할 근거가 없다.
        let r = gate_page(&page(vec![step(0, &[])]), &GateOptions::default(), None);
        assert_eq!(r.verdict, GateVerdict::Blocked);
        assert!(r.findings.iter().all(|f| f.rule == GateRule::ZeroMsJump));
        assert_eq!(r.findings.len(), 20, "20 관절 모두 출발점을 모른다");
    }

    #[test]
    fn zero_ms_first_step_at_the_current_pose_is_allowed_within_settle_tolerance() {
        let within = pose_all(2048 + ENTRY_SETTLE_TOLERANCE_RAW);
        let r = gate_page(
            &page(vec![step(0, &[])]),
            &GateOptions::default(),
            Some(&within),
        );
        assert_eq!(r.verdict, GateVerdict::Pass, "{r:?}");

        let beyond = pose_all(2048 + ENTRY_SETTLE_TOLERANCE_RAW + 1);
        let r = gate_page(
            &page(vec![step(0, &[])]),
            &GateOptions::default(),
            Some(&beyond),
        );
        assert_eq!(r.verdict, GateVerdict::Blocked);
        assert!(r.findings.iter().all(|f| f.rule == GateRule::EntryJump));
    }

    #[test]
    fn entry_jump_of_2000_counts_is_hard() {
        // 수용 기준의 픽스처: 현재 자세에서 2000 카운트 떨어진 첫 step.
        // play_time 16 (128 ms) → 15.6 raw/ms > 11.3.
        let mut pose = pose_all(2048);
        pose[1] = Some(48);
        let r = gate_page(
            &page(vec![step(16, &[])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::EntryJump]);
        let f = &r.findings[0];
        assert_eq!((f.step, f.joint), (Some(0), Some(1)));
        assert_eq!(f.limit, Some(ENTRY_MAX_RAW_PER_MS));
    }

    #[test]
    fn entry_jump_of_2000_counts_over_a_default_length_step_is_hard() {
        // 새 step 의 기본 길이는 256 ms (play_time 32). 2000 카운트면 7.8 raw/ms —
        // 페이지 안의 전이라면 권고지만, 진입은 아무도 저작하지 않은 전이라 막는다.
        // (종전 규칙은 11.3 raw/ms 만 봐서 177 ms 이상이면 통과시켰다.)
        let mut pose = pose_all(2048);
        pose[1] = Some(48);
        let r = gate_page(
            &page(vec![step(32, &[])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::EntryJump]);
        assert_eq!(r.findings[0].value, Some(7.813));

        // 같은 속도가 페이지 안에서라면 권고다 — 진입에만 더 엄격하다는 것을 고정.
        let inside = gate_page(
            &page(vec![step(125, &[(1, 48)]), step(32, &[])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(inside.verdict, GateVerdict::Advisory, "{inside:?}");
    }

    #[test]
    fn entry_at_the_warn_speed_is_allowed_and_just_above_is_hard() {
        // 256 ms 에 1331 raw = 5.199 raw/ms (통과), 1332 raw = 5.203 (하드).
        for (start, blocked) in [(2048 - 1331, false), (2048 - 1332, true)] {
            let mut pose = pose_all(2048);
            pose[1] = Some(start);
            let r = gate_page(
                &page(vec![step(32, &[])]),
                &GateOptions::default(),
                Some(&pose),
            );
            assert_eq!(r.is_blocked(), blocked, "start {start}: {r:?}");
            assert!(
                r.findings.iter().all(GateFinding::is_hard),
                "진입에는 권고 구간이 없다: {r:?}"
            );
        }
    }

    #[test]
    fn entry_from_a_present_position_outside_the_limits_is_hard() {
        // head_tilt 한계 [1536, 2560]. 손으로 꺾였거나 넘어져 2800 에 있다면, 거기서
        // 2500 으로 가는 300 raw 는 느린 전이로 보이지만 송신 계층이 첫 프레임을
        // 2560 으로 당겨 240 raw 점프가 된다.
        let mut pose = pose_all(2048);
        pose[20] = Some(2800);
        let r = gate_page(
            &page(vec![step(125, &[(20, 2500)])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::EntryJump]);
        let f = &r.findings[0];
        assert_eq!((f.step, f.joint), (Some(0), Some(20)));
        assert_eq!((f.value, f.limit), (Some(2800.0), Some(2560.0)));

        // 한계에 걸쳐 서 있는 관절은 정착 오차만큼 넘어 있을 수 있다 — 그건 허용.
        pose[20] = Some(2560 + ENTRY_SETTLE_TOLERANCE_RAW);
        let ok = gate_page(
            &page(vec![step(125, &[(20, 2500)])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(ok.verdict, GateVerdict::Pass, "{ok:?}");

        // 명령하지 않는 관절이 한계 밖에 있는 것은 이 송신의 문제가 아니다.
        pose[20] = Some(2800);
        let untouched = gate_page(
            &page(vec![step(125, &[(20, INVALID_BIT)])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(untouched.verdict, GateVerdict::Pass, "{untouched:?}");
    }

    #[test]
    fn entry_is_not_evaluated_without_a_pose_and_the_report_says_so() {
        let motion = [page(vec![step(16, &[])])];
        let r = gate_motion(&motion, &GateOptions::default()).unwrap();
        assert!(!r.entry_checked);
        assert_eq!(r.verdict, GateVerdict::Pass);

        let with_pose = GateOptions {
            current_pose: Some(pose_all(2048)),
            ..Default::default()
        };
        assert!(gate_motion(&motion, &with_pose).unwrap().entry_checked);
    }

    #[test]
    fn entry_is_not_reported_as_checked_when_a_commanded_joint_has_no_pose() {
        // 관절 1 을 128 ms 에 1500 raw 움직이는 페이지. 자세를 다 주면 막힌다.
        let motion = [page(vec![step(16, &[(1, 548)])])];
        let full = GateOptions {
            current_pose: Some(pose_all(2048)),
            ..Default::default()
        };
        let r = gate_motion(&motion, &full).unwrap();
        assert!(r.entry_checked);
        assert!(r.is_blocked());

        // 관절 19 만 아는 자세를 주면 관절 1 의 진입은 볼 수 없다. 종전에는 이때도
        // entry_checked 가 true 여서 "검사했고 통과" 로 읽혔다.
        let mut only_19 = vec![None; 31];
        only_19[19] = Some(2048);
        let partial = GateOptions {
            current_pose: Some(only_19),
            ..Default::default()
        };
        let r = gate_motion(&motion, &partial).unwrap();
        assert!(!r.entry_checked, "명령하는 관절의 출발점을 모른다");

        // 범위를 벗어난 측정값(멀티턴·깨진 읽기)도 "모름" 이다.
        let mut garbage = pose_all(2048);
        garbage[1] = Some(60000);
        let r = gate_motion(
            &motion,
            &GateOptions {
                current_pose: Some(garbage),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(!r.entry_checked);

        // 명령하지 않는 관절의 자세는 없어도 된다.
        let masked = [page(vec![step(16, &[(1, INVALID_BIT)])])];
        let mut without_1 = pose_all(2048);
        without_1[1] = None;
        let r = gate_motion(
            &masked,
            &GateOptions {
                current_pose: Some(without_1),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(r.entry_checked);
    }

    #[test]
    fn slow_entry_over_a_long_first_step_is_allowed() {
        // 같은 2000 카운트라도 2 s (play_time 250) 에 걸치면 1 raw/ms.
        let mut pose = pose_all(2048);
        pose[1] = Some(48);
        let r = gate_page(
            &page(vec![step(250, &[])]),
            &GateOptions::default(),
            Some(&pose),
        );
        assert_eq!(r.verdict, GateVerdict::Pass, "{r:?}");
    }

    #[test]
    fn entry_max_delta_blocks_regardless_of_time() {
        // 단일 자세 적용: 보간이 없으므로 play_time 이 길어도 변화량으로 막는다.
        let mut pose = pose_all(2048);
        pose[1] = Some(48);
        let opts = GateOptions {
            entry_max_delta_raw: Some(683),
            ..Default::default()
        };
        let r = gate_page(&page(vec![step(250, &[])]), &opts, Some(&pose));
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::EntryJump]);
        assert_eq!(r.findings[0].limit, Some(683.0));
    }

    #[test]
    fn out_of_range_pose_values_are_treated_as_unknown() {
        let mut pose = pose_all(2048);
        pose[1] = Some(60000);
        let initial = initial_from_pose(Some(&pose));
        assert!(initial[1].is_none());
        assert!(initial[2].is_some());
    }

    #[test]
    fn high_risk_is_hard_without_confirmation_and_advisory_with_it() {
        let mut p = page(vec![step(32, &[])]);
        p.safety_class = SafetyClass::HighRisk;
        let blocked = gate_page(&p, &GateOptions::default(), None);
        assert_eq!(
            rules(&blocked, GateSeverity::Hard),
            vec![GateRule::HighRisk]
        );

        let confirmed = gate_page(
            &p,
            &GateOptions {
                confirm_risk: true,
                ..Default::default()
            },
            None,
        );
        assert_eq!(confirmed.verdict, GateVerdict::Advisory);
        assert_eq!(
            rules(&confirmed, GateSeverity::Advisory),
            vec![GateRule::HighRisk]
        );
    }

    #[test]
    fn confirmation_does_not_clear_other_hard_findings() {
        let mut p = page(vec![step(32, &[(20, 3000)])]);
        p.safety_class = SafetyClass::HighRisk;
        let r = gate_page(
            &p,
            &GateOptions {
                confirm_risk: true,
                ..Default::default()
            },
            None,
        );
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::JointLimit]);
    }

    #[test]
    fn self_collision_is_hard() {
        let r = gate_page(
            &page(vec![step(
                32,
                &[(JointId::LShoulderRoll as usize, degrees_to_position(120.0))],
            )]),
            &GateOptions::default(),
            None,
        );
        // shoulder_roll 120° 는 관절 한계(±90°)와 자기충돌 규칙 둘 다 어긴다.
        assert_eq!(
            rules(&r, GateSeverity::Hard),
            vec![GateRule::JointLimit, GateRule::SelfCollision]
        );
    }

    /// 팔-머리 규칙: shoulder_pitch < −90° 이고 elbow > +90°.
    fn arm(sp_deg: f64, el_deg: f64) -> (u16, u16) {
        (degrees_to_position(sp_deg), degrees_to_position(el_deg))
    }

    #[test]
    fn arm_collision_is_found_when_one_joint_is_held_from_an_earlier_step() {
        let (sp, el) = arm(-100.0, 100.0);
        let (rsp, rel) = (JointId::RShoulderPitch as usize, JointId::RElbow as usize);
        // 대조군: 한 step 에 둘 다 적으면 종전 규칙으로도 막힌다.
        let single = gate_page(
            &page(vec![step(250, &[(rsp, sp), (rel, el)])]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(
            rules(&single, GateSeverity::Hard),
            vec![GateRule::SelfCollision]
        );

        // 같은 최종 자세를 두 step 에 나눠 적는다: 어깨를 먼저 보내고, 다음 step 에서
        // 어깨는 INVALID(유지)로 둔 채 팔꿈치만 굽힌다. 종전에는 소견 0건이었다.
        let chained = gate_page(
            &page(vec![
                step(250, &[(rsp, sp)]),
                step(250, &[(rsp, INVALID_BIT), (rel, el)]),
            ]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(
            rules(&chained, GateSeverity::Hard),
            vec![GateRule::SelfCollision],
            "{chained:?}"
        );
        let f = &chained.findings[0];
        assert_eq!((f.step, f.joint), (Some(1), Some(rel as u8)));

        // 왼팔도, 순서를 바꿔도 (팔꿈치 먼저, 어깨 나중) 같다.
        let (lsp, lel) = (JointId::LShoulderPitch as usize, JointId::LElbow as usize);
        let reversed = gate_page(
            &page(vec![
                step(250, &[(lel, el)]),
                step(250, &[(lel, INVALID_BIT), (lsp, sp)]),
            ]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(
            rules(&reversed, GateSeverity::Hard),
            vec![GateRule::SelfCollision]
        );
        assert_eq!(reversed.findings[0].joint, Some(lsp as u8));
    }

    #[test]
    fn arm_collision_uses_the_measured_pose_for_a_joint_the_page_never_commands() {
        // 마스크나 INVALID 로 어깨를 아예 보내지 않는 페이지. 로봇의 어깨가 실제로
        // −100° 에 있으면 팔꿈치를 +100° 로 굽히는 순간 금지 자세다.
        let (sp, el) = arm(-100.0, 100.0);
        let (rsp, rel) = (JointId::RShoulderPitch as usize, JointId::RElbow as usize);
        let p = page(vec![step(250, &[(rsp, INVALID_BIT), (rel, el)])]);
        let mut pose = pose_all(2048);
        pose[rsp] = Some(sp);
        let r = gate_page(&p, &GateOptions::default(), Some(&pose));
        assert_eq!(
            rules(&r, GateSeverity::Hard),
            vec![GateRule::SelfCollision],
            "{r:?}"
        );

        // 어깨가 안전한 곳에 있으면 같은 페이지는 통과한다 (오탐 없음).
        let safe = gate_page(&p, &GateOptions::default(), Some(&pose_all(2048)));
        assert_eq!(safe.verdict, GateVerdict::Pass, "{safe:?}");
        // 자세를 모르면 판단할 수 없다 — 소견은 없고, 진입도 검사하지 못한 것으로 남는다.
        assert_eq!(
            gate_page(&p, &GateOptions::default(), None).verdict,
            GateVerdict::Pass
        );
    }

    #[test]
    fn held_arm_pair_is_not_reported_twice_and_not_when_the_held_value_is_safe() {
        let (sp, el) = arm(-100.0, 100.0);
        let (rsp, rel) = (JointId::RShoulderPitch as usize, JointId::RElbow as usize);
        // 어깨 −100° 유지 + 팔꿈치는 안전한 +80° → 소견 없음.
        let fine = gate_page(
            &page(vec![
                step(250, &[(rsp, sp)]),
                step(250, &[(rsp, INVALID_BIT), (rel, degrees_to_position(80.0))]),
            ]),
            &GateOptions::default(),
            None,
        );
        assert_eq!(fine.verdict, GateVerdict::Pass, "{fine:?}");

        // repeat 2: step 0 이 다시 실행될 때 같은 (step, 관절) 소견을 또 쌓지 않는다.
        let mut p = page(vec![
            step(250, &[(rsp, INVALID_BIT), (rel, el)]),
            step(250, &[(rsp, sp), (rel, INVALID_BIT)]),
        ]);
        p.repeat = 2;
        let r = gate_page(&p, &GateOptions::default(), None);
        let collisions: Vec<_> = r
            .findings
            .iter()
            .filter(|f| f.rule == GateRule::SelfCollision)
            .map(|f| (f.step, f.joint))
            .collect();
        // step 1 (어깨가 유지 중인 팔꿈치 위로) + 되돌아온 step 0 (팔꿈치가 유지 중인 어깨 위로).
        assert_eq!(
            collisions,
            vec![(Some(0), Some(rel as u8)), (Some(1), Some(rsp as u8))],
            "{r:?}"
        );
    }

    // ── 통합 리뷰 수정 (2026-12): page speed · 되돌이 전체 검사 ──

    #[test]
    fn effective_play_ms_takes_the_faster_of_host_and_onboard() {
        // speed 32 = 1.0배 — 호스트와 온보드가 같다.
        assert_eq!(effective_play_ms(30, 32), 240.0);
        // speed 16 — 온보드가 2배 빠르다: (30×16)>>5 = 15틱.
        assert_eq!(effective_play_ms(30, 16), 120.0);
        // speed 1 — (30×1)>>5 = 0 → 최소 1틱.
        assert_eq!(effective_play_ms(30, 1), 8.0);
        // speed 64 — 온보드는 느려지지만 호스트는 그대로다. 빠른 쪽(호스트).
        assert_eq!(effective_play_ms(30, 64), 240.0);
        // play_time 0 은 0 ms 점프 규칙의 몫.
        assert_eq!(effective_play_ms(0, 32), 0.0);
    }

    #[test]
    fn low_page_speed_makes_a_slow_looking_step_fast() {
        // head_pan 2048 → 3000 (952 raw), play_time 30.
        // speed 32: 240 ms → 3.97 raw/ms (통과). speed 1: 8 ms → 119 raw/ms (하드).
        let steps = || vec![step(30, &[(19, 2048)]), step(30, &[(19, 3000)])];
        let normal = gate_page(&page(steps()), &GateOptions::default(), None);
        assert!(
            rules(&normal, GateSeverity::Hard).is_empty(),
            "speed 32 에서는 하드 소견이 없다: {normal:?}"
        );

        let mut fast = page(steps());
        fast.speed = 1;
        let r = gate_page(&fast, &GateOptions::default(), None);
        assert_eq!(r.verdict, GateVerdict::Blocked, "{r:?}");
        assert!(rules(&r, GateSeverity::Hard).contains(&GateRule::Velocity));
    }

    #[test]
    fn page_speed_zero_is_blocked_even_when_nothing_moves() {
        let mut p = page(vec![step(32, &[])]);
        p.speed = 0;
        let r = gate_page(&p, &GateOptions::default(), None);
        assert_eq!(r.verdict, GateVerdict::Blocked, "{r:?}");
        assert!(r
            .findings
            .iter()
            .any(|f| f.is_hard() && f.message.contains("speed is 0")));
    }

    #[test]
    fn repeat_wrap_checks_steps_after_step_zero() {
        // 관절 19: step 0 에서 INVALID(유지), step 1 = 2048 (8 ms), step 2 = 3000 (충분히 느림).
        // 한 번만 재생하면 문제없다. 반복하면 step 2 의 3000 을 유지한 채 step 0 을 지나
        // step 1 에서 8 ms 안에 2048 로 돌아간다 — 119 raw/ms.
        let steps = || {
            vec![
                step(125, &[(19, INVALID_BIT)]),
                step(1, &[(19, 2048)]),
                step(250, &[(19, 3000)]),
            ]
        };
        let mut once = page(steps());
        once.repeat = 1;
        let r1 = gate_page(&once, &GateOptions::default(), None);
        assert!(
            !rules(&r1, GateSeverity::Hard).contains(&GateRule::Velocity),
            "한 번 재생은 되돌이가 없다: {r1:?}"
        );

        let mut looped = page(steps());
        looped.repeat = 3;
        let r = gate_page(&looped, &GateOptions::default(), None);
        assert_eq!(r.verdict, GateVerdict::Blocked, "{r:?}");
        let f = r
            .findings
            .iter()
            .find(|f| f.rule == GateRule::Velocity && f.is_hard())
            .expect("wrap-around velocity finding");
        assert_eq!(f.step, Some(1));
        assert_eq!(f.joint, Some(19));
    }

    #[test]
    fn repeat_wrap_does_not_duplicate_first_pass_findings() {
        // 첫 바퀴에서 이미 나온 전이(step 0 → 1)는 되돌이에서 같은 소견을 다시 쌓지 않는다.
        let mut p = page(vec![step(16, &[(1, 2000)]), step(1, &[(1, 2100)])]);
        p.repeat = 2;
        let r = gate_page(&p, &GateOptions::default(), None);
        let at_step1 = r
            .findings
            .iter()
            .filter(|f| f.rule == GateRule::Velocity && f.step == Some(1))
            .count();
        assert_eq!(at_step1, 1, "{r:?}");
    }

    #[test]
    fn entry_is_not_reported_checked_when_a_later_page_starts_from_an_unknown_pose() {
        let options = GateOptions {
            current_pose: Some(pose_all(2048)),
            ..Default::default()
        };
        let one = gate_motion(&[page(vec![step(125, &[])])], &options).unwrap();
        assert!(one.entry_checked, "한 페이지 + 자세 → 진입 검사함");

        // 둘째 페이지의 출발점은 주어진 자세가 아니다 — 검사하지 못했다고 말한다.
        let two = gate_motion(
            &[
                page(vec![step(125, &[])]),
                page(vec![step(125, &[(19, 3000)])]),
            ],
            &options,
        )
        .unwrap();
        assert!(!two.entry_checked, "{two:?}");
    }

    #[test]
    fn repeat_checks_the_wrap_around_transition() {
        // 마지막 step(2100) → step 0(2000) 로 8 ms 에 돌아간다.
        let mut p = page(vec![step(1, &[(1, 2000)]), step(125, &[(1, 2100)])]);
        p.repeat = 1;
        assert_eq!(
            gate_page(&p, &GateOptions::default(), None).verdict,
            GateVerdict::Pass
        );
        p.repeat = 2;
        let r = gate_page(&p, &GateOptions::default(), None);
        assert_eq!(rules(&r, GateSeverity::Hard), vec![GateRule::Velocity]);
        assert_eq!(r.findings[0].step, Some(0));
    }

    #[test]
    fn empty_motion_is_an_error_not_a_pass() {
        assert!(matches!(
            gate_motion(&[], &GateOptions::default()),
            Err(GateError::EmptyMotion)
        ));
    }

    #[test]
    fn unknown_option_fields_are_rejected() {
        let motion = Motion {
            pages: vec![page(vec![step(32, &[])])],
            ..Default::default()
        };
        let good = build_request_json(&motion, &GateOptions::default()).unwrap();
        assert!(validate_request_json(&good).is_ok());
        let typo = good.replace("\"confirm_risk\"", "\"confirm_rsik\"");
        assert!(matches!(
            validate_request_json(&typo),
            Err(GateError::BadRequest(_))
        ));
    }

    #[test]
    fn report_field_names_are_stable() {
        // 앱(Swift Codable)·MCP 클라이언트가 이 이름에 의존한다.
        let mut p = page(vec![step(32, &[(20, 3000)])]);
        p.safety_class = SafetyClass::Caution;
        let json = gate_motion(&[p], &GateOptions::default())
            .unwrap()
            .to_json()
            .unwrap();
        for key in [
            "\"schema\": 1",
            "\"verdict\": \"blocked\"",
            "\"hard_count\": 1",
            "\"advisory_count\": 1",
            "\"entry_checked\": false",
            "\"page_id\": 100",
            "\"page_name\": \"t\"",
            "\"safety_class\": \"Caution\"",
            "\"rule\": \"joint_limit\"",
            "\"rule\": \"caution_class\"",
            "\"severity\": \"hard\"",
            "\"severity\": \"advisory\"",
            "\"step\": 0",
            "\"joint\": 20",
            "\"value\": 3000.0",
            "\"message\":",
        ] {
            assert!(json.contains(key), "missing {key} in\n{json}");
        }
        // 왕복 — 리포트는 다시 읽을 수 있어야 한다.
        let back: GateReport = serde_json::from_str(&json).unwrap();
        assert_eq!(back.hard_count, 1);
    }
}
