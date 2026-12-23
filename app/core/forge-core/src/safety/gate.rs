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
//! - **권고** — 사용자에게 보여 주되 막지 않는다: 경고 속도, 빠른 진입, Caution.
//!
//! # 한 가지 출력
//!
//! [`validate_request_json`] 이 CLI·MCP·FFI 의 유일한 직렬화 지점이다. 세 곳이
//! 같은 입력에 같은 바이트를 내야 앱이 `cargo` 없이도 CLI 와 같은 판정을 보여 줄
//! 수 있다 (`tests/fixtures/gate_golden_*.json` 이 이를 고정).

use serde::{Deserialize, Serialize};
use thiserror::Error;

use crate::joint::JointId;
use crate::motion::{Motion, MotionPage, MotionStep, SafetyClass};
use crate::safety::self_collision::{check_step, CollisionError};
use crate::synth::validator::joint_limit;
use crate::synth::validator::velocity::{MAX_RAW_PER_MS, WARN_RAW_PER_MS};

/// 리포트 JSON 스키마 버전. 필드 이름·의미가 바뀌면 올린다.
pub const GATE_SCHEMA_VERSION: u32 = 1;

/// 현재 자세(서보 present position)에서 0 ms 로 들어갈 때 허용하는 오차 (raw).
///
/// present position 은 goal 과 정확히 같지 않다 (정착 오차 + 백래시). 0 으로 두면
/// "이미 그 자세에 있는" 정상 경우까지 막는다. 23 raw ≈ 2°.
pub const ENTRY_SETTLE_TOLERANCE_RAW: u16 = 23;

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
    /// 현재 자세가 주어져 진입 전이를 실제로 검사했는가.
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
                " (entry transition NOT checked: no current pose)"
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
fn scan_transitions(
    page: &MotionPage,
    initial: &[Option<Prev>; JOINT_SLOTS + 1],
    entry_max_delta_raw: Option<u16>,
    out: &mut Vec<GateFinding>,
) {
    let mut prev = *initial;
    for (k, step) in page.steps.iter().enumerate() {
        scan_step(k, step, &mut prev, entry_max_delta_raw, out);
    }
    // repeat > 1 이면 마지막 step 뒤에 다시 step 0 으로 돌아간다 — 그 전이도 실제로
    // 일어나므로 같은 기준으로 본다.
    if page.repeat > 1 {
        if let Some(first) = page.steps.first() {
            scan_step(0, first, &mut prev, None, out);
        }
    }
}

fn scan_step(
    k: usize,
    step: &MotionStep,
    prev: &mut [Option<Prev>; JOINT_SLOTS + 1],
    entry_max_delta_raw: Option<u16>,
    out: &mut Vec<GateFinding>,
) {
    let play_ms = step.play_time as f64 * 8.0;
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
                if play_ms == 0.0 {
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
                } else {
                    let speed = delta as f64 / play_ms;
                    let rule = if p.measured {
                        GateRule::EntryJump
                    } else {
                        GateRule::Velocity
                    };
                    let what = if p.measured { "entry " } else { "" };
                    if speed > MAX_RAW_PER_MS {
                        hard_entry = p.measured;
                        out.push(
                            GateFinding::hard(
                                rule,
                                format!(
                                    "step {k}: {name} {what}{speed:.2} raw/ms > \
                                     {MAX_RAW_PER_MS:.2} hard max ({delta} raw in {play_ms:.0} ms)"
                                ),
                            )
                            .at(k, joint)
                            .measured(speed, MAX_RAW_PER_MS),
                        );
                    } else if speed > WARN_RAW_PER_MS {
                        out.push(
                            GateFinding::advisory(
                                rule,
                                format!(
                                    "step {k}: {name} {what}{speed:.2} raw/ms > \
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
}

/// 현재 자세 벡터 → 관절별 초기 상태. 범위를 벗어난 값(>4095)은 "모름" 으로 둔다 —
/// 잘못된 측정값으로 진입 검사를 통과시키지 않기 위해서다.
fn initial_from_pose(pose: Option<&[Option<u16>]>) -> ([Option<Prev>; JOINT_SLOTS + 1], bool) {
    let mut initial = [None; JOINT_SLOTS + 1];
    let Some(pose) = pose else {
        return (initial, false);
    };
    let mut known = 0usize;
    for (slot, entry) in initial.iter_mut().enumerate().skip(1) {
        if let Some(Some(raw)) = pose.get(slot) {
            if *raw <= POSITION_MASK {
                *entry = Some(Prev {
                    value: *raw,
                    measured: true,
                });
                known += 1;
            }
        }
    }
    (initial, known > 0)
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

    // 4) 전이 — 속도 / 0 ms / 진입.
    let (initial, _) = initial_from_pose(current_pose);
    scan_transitions(page, &initial, options.entry_max_delta_raw, &mut findings);

    // 안정 정렬: step 없는 페이지 소견 먼저, 그다음 step·관절 순. 같은 자리의
    // 소견은 넣은 순서(규칙 순)를 유지한다 — 골든 JSON 의 순서를 고정한다.
    findings.sort_by_key(|f| (f.step.map(|s| s as i64).unwrap_or(-1), f.joint.unwrap_or(0)));

    let verdict = verdict_of(&findings);
    GatePageReport {
        page_id: page.id,
        page_name: page.name.clone(),
        safety_class: page.safety_class,
        verdict,
        findings,
    }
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
    let (_, entry_checked) = initial_from_pose(pose);
    let page_reports: Vec<GatePageReport> = pages
        .iter()
        .enumerate()
        .map(|(i, p)| gate_page(p, options, if i == 0 { pose } else { None }))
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
        assert_eq!(f.limit, Some(MAX_RAW_PER_MS));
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
        let (initial, _) = initial_from_pose(Some(&pose));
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
