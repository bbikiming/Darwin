//! JSON 으로 주고받는 시뮬 요청. 앱(Swift)이 FFI 함수 하나(`fc_sim_run`)로 쓰는 창구다.
//!
//! 구조체를 C 로 내보내지 않고 JSON 을 쓰는 이유: 결과 항목이 늘어도 헤더와 Swift 선언이
//! 함께 바뀌지 않는다. 실행 한 번이 수십 ms 이상이라 JSON 비용은 문제가 되지 않는다.
//!
//! 요청(`kind` 로 구분):
//! ```json
//! {"kind":"motion","model":"…/scene.xml","motions":"…/motion_4096.bin","start":"stand","pages":[9,12],
//!  "options":{"seed":0,"perturb":"fomgdt","offset_deg":2.9,"kp_scale":1.0,"force":null,"joint_friction":null,"dt":null}}
//! (학습 요청의 options 는 perturb · offset_deg · joint_friction 또는 joint_friction_range:[아래,위] 만 본다.)
//! {"kind":"official","model":"…","motions":"…","page":12,"options":{…}}
//! {"kind":"sweep","model":"…","motions":"…","seeds":50,"options":{…}}
//! {"kind":"fuzz","model":"…","seconds":60,"options":{…}}
//! {"kind":"version"}
//! {"kind":"trajectory","model":"…","motions":"…","page":12,"group":"legs","offsets_deg":[…],"every_ticks":4,
//!  "time_pct":100,"options":{…}}
//! {"kind":"learn_start","model":"…","motions":"…","page":12,"group":"legs","max_offset_deg":8,
//!  "sigma_deg":2,"population":12,"train_seeds":3,"seed":1,"confirm_seeds":0,
//!  "time":{"mode":"off","min_pct":70,"max_pct":400},"options":{…}}
//! {"kind":"learn_step","model":"…","motions":"…","state":"<learn_start 가 준 문자열>"}
//! {"kind":"learn_eval","model":"…","motions":"…","page":12,"group":"legs","offsets_deg":[…],
//!  "seeds":40,"first_seed":5000,"seed_scheme":"sequential","time_pct":100,"options":{…}}
//! {"kind":"learn_compare", … learn_eval 과 같은 칸 … }
//! {"kind":"learn_mirror","model":"…","motions":"…","page":70,"group":"legs","offsets_deg":[…],
//!  "seeds":100,"first_seed":5000,"seed_scheme":"sequential","time_pct":100,"options":{…}}
//! {"kind":"script","model":"…","motions":"…","markdown":"# 인사\n## 1초\n- 오른팔 앞으로: 90\n…","every_ticks":4}
//! {"kind":"script_template"}
//! ```
//! `script` 는 마크다운 동작 대본([`crate::motion::script`])을 쪽으로 바꿔 선 자세에서 재생한다.
//! 대본의 잘못(모르는 관절, 뒤로 가는 시각)은 `ok:false` 와 줄 번호가 든 문장으로 돌아온다.
//! `learn_compare` 는 보정 없는 동작과 보정한 동작을 같은 씨앗에서 굴려 `before` · `after` 와 짝 비교
//! `paired`(나아짐·나빠짐 수, McNemar 정확 검정의 p, 판정 `better` / `worse` / `unclear`)를 돌려준다.
//! `seed_scheme` 은 씨앗 고르는 방식이다: `sequential`(기본, `first_seed` 부터 연속 번호) 또는
//! `scattered`(같은 번호를 64비트에 흩은 값 — 연속 번호는 서로 독립인 표본이 아니다).
//! 요청의 기본은 `sequential` 로 두고(칸을 보내지 않는 옛 요청의 결과가 그대로다), 앱의 검증이
//! `scattered` 를 적어 보낸다. 명령줄(`forge sim learn`)은 요청을 거치지 않고 같은 방식을 직접 고른다.
//! 통과율이 있는 응답에는 95% Wilson 구간 `pass_ci95:[아래, 위]` 가 붙는다(뽑은 표본이 아닌
//! `learn_start.baseline` 과 스윕 합계에는 붙지 않고, 스윕 시나리오에는 `seeds` 가 2 이상일 때만 붙는다).
//! `learn_start` 의 `confirm_seeds`(기본 0 = 끔)는 확인 세트의 흔든 모델 수다. 켜면 선별 세트를 이긴
//! 중심을 그 세트에서 지금까지의 최고와 한 번 더 겨루게 한다(통과 수가 많아야, 같으면 비용이 낮아야 채택).
//! 응답의 `confirm` 은 `learn_start` 에서 기준 동작의 점수 `{cost, passed, total}`, `learn_step` 에서
//! 그 세대에 확인을 돌렸을 때의 `{cost, passed, total, accepted}` 이고, 돌리지 않았으면 `null` 이다.
//! `learn_start` 의 `time`(기본 `{"mode":"off"}`)은 재생 시간 배율이다. `mode` 가 `page` 면 학습을 시작할 때
//! 쪽 전체 배율(정수 %, 100 = 원본)을 `min_pct` ~ `max_pct` 안의 격자로 훑어 하나를 고르고, 그 배율을 넣은
//! 동작 위에서 보정을 학습한다(`step` 은 아직 없어 거절한다). 기준 시나리오에 든 시간 기준 쪽만 받는다.
//! 응답의 `time` 은 끄면 `null`, 켜면 `{mode, pct, times_before, times_after, scan}` 이다 — `pct` 가 고른
//! 배율, `times_*` 가 대상 쪽의 스텝별 `time` 바이트, `scan` 이 격자점마다의
//! `{pct, passed, total, improved, worsened, p_value, clamped}`(원본과 같은 씨앗끼리 견준 수)다.
//! 고른 배율은 상태에 들어 있어 `learn_step` 은 따로 받지 않는다. `learn_eval` · `learn_compare` ·
//! `trajectory` 에는 **이미 고른 배율** 하나를 `time_pct`(기본 100)로 준다 — 한계를 다시 주지 않으므로
//! 학습 때와 다른 바이트를 평가할 길이 없다. 100 이 아닌 `time_pct` 는 `learn_start` 의 `page` 방식과 마찬가지로
//! 기준 시나리오에 든 쪽에서만 받는다(배율이 적힌 학습 상태도 같다). `learn_compare` 의 `before` 는 언제나 원본 동작(배율 없음 ·
//! 보정 0)이고 `after` 가 배율과 보정을 넣은 동작이다. 시간만의 몫은 보정을 0 으로 보내면 나온다.
//! `learn_mirror` 는 `page` 에서 학습한 보정 `offsets_deg` 를 좌우 짝 쪽(12↔13, 70↔71)으로 옮겨 그 쪽에서
//! 전후를 잰다. 응답의 `from_page` 가 보정을 학습한 쪽, `page` · `task` 가 짝 쪽이고, `residual` 은 두 쪽이
//! 거울상에 얼마나 가까운지(`cells, max_raw, rms_deg, other_max_raw, timing_equal, slopes_mirrored,
//! invalid_mismatch, context_symmetric, exact`)다. 잔차는 다리만 보므로 `group` 은 `legs` 만 받는다.
//! `exact` 일 때만 옮긴 보정 `offsets_deg` 와 `after` · `paired` 가 있다 — 거울상이 아닌 쌍(12↔13)은 옮기지
//! 않는다. `before`(짝 쪽의 원본 동작)는 `seeds` 가 1 이상이면 `exact` 가 아니어도 준다. `seeds` 는 이 요청에서만
//! 0 을 받는다(기본 0): 굴리지 않고 잔차와 옮긴 보정만 돌려준다. `time_pct` 는 `learn_compare` 와 같은 뜻이다 —
//! 학습 때 고른 배율을 짝 쪽에도 넣어 `after` 를 잰다. 짝이 없는 쪽은 `ok:false` 다.
//! 학습(`learn_*`)은 세대 하나가 요청 하나다 — 앱이 세대 사이에 진행을 보여 주고 멈출 수 있다.
//! 상태는 응답의 `state`(문자열)에 통째로 들어 있고, 앱은 내용을 보지 않고 그대로 돌려준다.
//! `official` 은 공식 쪽 하나를 "그 쪽이 쓰이는 맥락"으로 돌린다: 기준 시나리오([`SCENARIOS`])에서
//! 그 쪽이 든 것을 찾아 같은 시작 자세에서 그 쪽까지 재생한다(예: 일어서기 10 은 엎드린 자세에서).
//! 기준 시나리오에 없는 쪽은 선 자세에서 그 쪽만 돌리고 `in_reference_set:false` 로 알린다.
//!
//! 응답은 언제나 `{"ok":true,…}` 또는 `{"ok":false,"error":"…"}` 이다. 넘어짐은 오류가 아니라
//! 결과(`passed:false`)다.

use std::path::PathBuf;

use serde::Deserialize;
use serde_json::{json, Value};

use super::engine::{Engine, SimError};
use super::learn::{
    apply_offsets, apply_time_scale, check_time_scale_task, compare, evaluate, learn_start,
    learn_step, mirror_offsets, mirror_partner_page, mirror_residual, pair_evaluations, seed_list,
    step_times, ConfirmScore, Evaluation, JointGroup, LearnConfig, LearnState, MirrorResidual,
    Randomization, ScanPoint, SeedScheme, Task, TimeConfig, TimeMode, MAX_EVAL_SEEDS,
    SEED_VALIDATION_FIRST,
};
use super::reference::{
    official_context, run_fuzz, run_reference_recorded, run_reference_with, run_sweep, Frame,
    PerturbFactors, Perturbation, ReferenceOptions, ReferenceOutcome, StartPose,
};
use crate::motion::action_player::TICK_SECONDS;
use crate::motion::script;
use crate::stats::{p_text, wilson_interval, PairedCounts, ALPHA, Z95};

#[derive(Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
enum Request {
    Motion {
        model: PathBuf,
        motions: PathBuf,
        #[serde(default = "default_start")]
        start: String,
        pages: Vec<usize>,
        #[serde(default)]
        options: OptionsJson,
    },
    Official {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default)]
        options: OptionsJson,
    },
    Sweep {
        model: PathBuf,
        motions: PathBuf,
        #[serde(default)]
        seeds: u64,
        #[serde(default)]
        options: OptionsJson,
    },
    Fuzz {
        model: PathBuf,
        seconds: f64,
        #[serde(default)]
        options: OptionsJson,
    },
    Version,
    Script {
        model: PathBuf,
        motions: PathBuf,
        markdown: String,
        #[serde(default = "default_every")]
        every_ticks: u32,
        #[serde(default)]
        options: OptionsJson,
    },
    ScriptTemplate,
    Trajectory {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default = "default_group")]
        group: String,
        #[serde(default)]
        offsets_deg: Option<Vec<f64>>,
        #[serde(default = "default_every")]
        every_ticks: u32,
        /// 이미 고른 재생 시간 배율(%). 칸을 보내지 않으면 100(원본 시간)이다.
        #[serde(default = "default_time_pct")]
        time_pct: u32,
        #[serde(default)]
        options: OptionsJson,
    },
    LearnStart {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default = "default_group")]
        group: String,
        max_offset_deg: f64,
        sigma_deg: f64,
        population: usize,
        train_seeds: usize,
        #[serde(default)]
        seed: u64,
        /// 확인 세트의 흔든 모델 수. 칸을 보내지 않는 옛 요청은 0(확인하지 않음)이다.
        #[serde(default)]
        confirm_seeds: usize,
        /// 재생 시간 배율. 칸을 보내지 않는 옛 요청은 끔이다.
        #[serde(default)]
        time: TimeConfig,
        #[serde(default)]
        options: OptionsJson,
    },
    LearnStep {
        model: PathBuf,
        motions: PathBuf,
        state: String,
    },
    LearnEval {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default = "default_group")]
        group: String,
        offsets_deg: Vec<f64>,
        seeds: usize,
        #[serde(default = "default_first_seed")]
        first_seed: u64,
        #[serde(default)]
        seed_scheme: SeedScheme,
        #[serde(default = "default_time_pct")]
        time_pct: u32,
        #[serde(default)]
        options: OptionsJson,
    },
    LearnCompare {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default = "default_group")]
        group: String,
        offsets_deg: Vec<f64>,
        seeds: usize,
        #[serde(default = "default_first_seed")]
        first_seed: u64,
        #[serde(default)]
        seed_scheme: SeedScheme,
        #[serde(default = "default_time_pct")]
        time_pct: u32,
        #[serde(default)]
        options: OptionsJson,
    },
    LearnMirror {
        model: PathBuf,
        motions: PathBuf,
        page: usize,
        #[serde(default = "default_group")]
        group: String,
        offsets_deg: Vec<f64>,
        #[serde(default)]
        seeds: usize,
        #[serde(default = "default_first_seed")]
        first_seed: u64,
        #[serde(default)]
        seed_scheme: SeedScheme,
        #[serde(default = "default_time_pct")]
        time_pct: u32,
        #[serde(default)]
        options: OptionsJson,
    },
}

fn default_group() -> String {
    "legs".into()
}

fn default_every() -> u32 {
    4
}

fn default_first_seed() -> u64 {
    SEED_VALIDATION_FIRST
}

fn default_time_pct() -> u32 {
    100
}

fn default_start() -> String {
    "stand".into()
}

#[derive(Debug, Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct OptionsJson {
    #[serde(default)]
    seed: u64,
    perturb: Option<String>,
    offset_deg: Option<f64>,
    kp_scale: Option<f64>,
    force: Option<f64>,
    joint_friction: Option<f64>,
    /// 학습 요청에서만: 관절 마찰을 흔든 모델마다 이 범위 `[아래, 위]` 에서 뽑는다.
    joint_friction_range: Option<[f64; 2]>,
    dt: Option<f64>,
}

impl OptionsJson {
    // 칸을 모두 적지만 `..default()` 를 둔다 — `ReferenceOptions` 에 칸이 늘어도 이 자리는 그대로 컴파일된다.
    #[allow(clippy::needless_update)]
    fn build(&self, seed: u64) -> Result<ReferenceOptions, SimError> {
        if self.joint_friction_range.is_some() {
            return Err(SimError::Model(
                "joint_friction_range 는 학습 요청에서만 쓴다. 여기서는 joint_friction 을 준다"
                    .into(),
            ));
        }
        let letters = self.perturb.as_deref().unwrap_or("fomgdt");
        let factors = PerturbFactors::parse(letters).ok_or_else(|| {
            SimError::Model(format!("perturb 는 fomgdt 의 글자만 쓴다: {letters}"))
        })?;
        Ok(ReferenceOptions {
            perturbation: (seed != 0).then_some(Perturbation {
                seed,
                factors,
                offset_deg: self.offset_deg.unwrap_or(2.9),
            }),
            kp_scale: self.kp_scale.unwrap_or(1.0),
            force_limit: self.force,
            joint_friction: self.joint_friction,
            timestep: self.dt,
            ..ReferenceOptions::default()
        })
    }
}

impl OptionsJson {
    fn randomization(&self) -> Result<Randomization, SimError> {
        let letters = self.perturb.as_deref().unwrap_or("fomgdt");
        let factors = PerturbFactors::parse(letters).ok_or_else(|| {
            SimError::Model(format!("perturb 는 fomgdt 의 글자만 쓴다: {letters}"))
        })?;
        let joint_friction = match (self.joint_friction, self.joint_friction_range) {
            (Some(_), Some(_)) => {
                return Err(SimError::Model(
                    "joint_friction 과 joint_friction_range 는 하나만 준다".into(),
                ))
            }
            (Some(value), None) => Some((value, value)),
            (None, Some([lo, hi])) => Some((lo, hi)),
            (None, None) => None,
        };
        let randomization = Randomization {
            joint_friction,
            ..Randomization::new(factors, self.offset_deg.unwrap_or(2.9))
        };
        randomization.validate()?;
        Ok(randomization)
    }
}

fn parse_group(group: &str) -> Result<JointGroup, SimError> {
    JointGroup::parse(group)
        .ok_or_else(|| SimError::Model(format!("group 은 arms / legs / all 중 하나다: {group}")))
}

fn task_json(task: &Task) -> Value {
    json!({
        "page": task.page,
        "start": start_name(task.start),
        "pages": task.pages,
        "steps": task.steps,
        "joints": task.joints,
        "dims": task.dims(),
        "in_reference_set": task.in_reference_set,
    })
}

/// `with_interval`: 통과율의 95% 구간(`pass_ci95`)을 붙인다. 실행들이 뽑은 표본일 때만 켠다 —
/// 기준 모델(씨앗 0)이 섞인 `learn_start` 의 기준 평가에는 붙이지 않는다.
fn evaluation_json(evaluation: &Evaluation, with_interval: bool) -> Value {
    let runs: Vec<Value> = evaluation
        .runs
        .iter()
        .map(|r| {
            json!({
                "seed": r.seed,
                "passed": r.passed,
                "cost": r.cost,
                "max_tilt_deg": r.max_tilt_deg,
                "saturated_seconds": r.saturated_seconds,
                "max_torque": r.max_torque,
            })
        })
        .collect();
    let n = evaluation.runs.len().max(1) as f64;
    let mut value = json!({
        "cost": evaluation.cost,
        "total": evaluation.runs.len(),
        "passed": evaluation.passed(),
        "mean_saturated_seconds": evaluation.runs.iter().map(|r| r.saturated_seconds).sum::<f64>() / n,
        "mean_max_tilt_deg": evaluation.runs.iter().map(|r| r.max_tilt_deg).sum::<f64>() / n,
        "mean_max_torque": evaluation.runs.iter().map(|r| r.max_torque).sum::<f64>() / n,
        "runs": runs,
    });
    if with_interval {
        let (lo, hi) = evaluation.pass_interval();
        value["pass_ci95"] = json!([lo, hi]);
    }
    value
}

/// 짝 비교 표. `p_text` 는 화면에 그대로 보일 글자열이다 — 앱이 자릿수 규칙을 따로 갖지 않게 한다.
fn paired_json(paired: &PairedCounts) -> Value {
    let p = paired.p_value();
    json!({
        "total": paired.total(),
        "both_passed": paired.both_passed,
        "improved": paired.improved,
        "worsened": paired.worsened,
        "both_failed": paired.both_failed,
        "p_value": p,
        "p_text": p_text(p),
        "alpha": ALPHA,
        "verdict": paired.verdict(ALPHA).name(),
    })
}

/// 거울 잔차. `exact` 는 보정을 옮겨도 되는가([`MirrorResidual::is_exact`])다.
fn residual_json(residual: &MirrorResidual) -> Value {
    json!({
        "cells": residual.cells,
        "max_raw": residual.max_raw,
        "rms_deg": residual.rms_deg,
        "other_max_raw": residual.other_max_raw,
        "timing_equal": residual.timing_equal,
        "slopes_mirrored": residual.slopes_mirrored,
        "invalid_mismatch": residual.invalid_mismatch,
        "context_symmetric": residual.context_symmetric,
        "exact": residual.is_exact(),
    })
}

/// 확인 세트 점수. `learn_step` 은 여기에 `accepted` 를 더한다.
fn confirm_json(score: &ConfirmScore) -> Value {
    json!({
        "cost": score.cost,
        "passed": score.passed,
        "total": score.total,
    })
}

/// 이미 고른 배율 `time_pct` 를 넣은 모션 파일. 100 % 는 입력 그대로다.
/// 100 % 가 아닌 배율은 기준 시나리오에 든 쪽에서만 받는다([`check_time_scale_task`]).
fn scaled_motions(bin: &[u8], task: &Task, time_pct: u32) -> Result<Vec<u8>, SimError> {
    if time_pct != 100 {
        check_time_scale_task(task)?;
    }
    Ok(apply_time_scale(bin, task, time_pct)?.bin)
}

/// `learn_start` 응답의 `time`: 고른 배율, 대상 쪽의 스텝별 `time` 바이트(전·후), 훑기 표.
fn time_json(
    mode: TimeMode,
    state: &LearnState,
    task: &Task,
    bin: &[u8],
) -> Result<Value, SimError> {
    let scaled = apply_time_scale(bin, task, state.time_pct())?;
    let scan: Vec<Value> = state.time_scan().iter().map(scan_point_json).collect();
    Ok(json!({
        "mode": mode.name(),
        "pct": state.time_pct(),
        "times_before": step_times(bin, task),
        "times_after": step_times(&scaled.bin, task),
        "scan": scan,
    }))
}

fn scan_point_json(point: &ScanPoint) -> Value {
    json!({
        "pct": point.pct,
        "passed": point.passed,
        "total": point.total,
        "improved": point.improved,
        "worsened": point.worsened,
        "p_value": point.p_value,
        "clamped": point.clamped,
    })
}

/// `learn_eval` · `learn_compare` · `learn_mirror` 가 굴릴 씨앗 목록.
fn evaluation_seeds(
    seeds: usize,
    first_seed: u64,
    scheme: SeedScheme,
) -> Result<Vec<u64>, SimError> {
    if seeds == 0 || seeds > MAX_EVAL_SEEDS || first_seed == 0 {
        return Err(SimError::Model(format!(
            "seeds 는 1 이상 {MAX_EVAL_SEEDS} 이하, first_seed 는 0 이 아니어야 한다"
        )));
    }
    Ok(seed_list(scheme, first_seed, seeds))
}

fn state_string(state: &LearnState) -> Result<String, SimError> {
    serde_json::to_string(state)
        .map_err(|e| SimError::Model(format!("학습 상태를 적지 못했다: {e}")))
}

/// 한 번에 돌릴 수 있는 흔들기 횟수의 상한(시나리오당). 앱이 실수로 큰 값을 보내도 끝없이 돌지 않게 한다.
const MAX_SWEEP_SEEDS: u64 = 1000;

/// 요청 하나를 처리해 응답 JSON 을 돌려준다. 패닉하지 않고, 실패는 `{"ok":false,"error":…}` 로 알린다.
pub fn handle_request(request_json: &str) -> String {
    let value = match serde_json::from_str::<Request>(request_json) {
        Ok(request) => run(request).unwrap_or_else(|e| failure(&e.to_string())),
        Err(e) => failure(&format!("요청을 읽지 못했다: {e}")),
    };
    value.to_string()
}

fn failure(message: &str) -> Value {
    json!({ "ok": false, "error": message })
}

fn start_name(start: StartPose) -> &'static str {
    match start {
        StartPose::Stand => "stand",
        StartPose::Prone => "prone",
        StartPose::Supine => "supine",
    }
}

/// 대본을 재생하기 전에 먼저 재생하는 쪽: 공식 `init`(선 자세).
const SCRIPT_LEAD_IN_PAGE: usize = 1;

fn check_every_ticks(every_ticks: u32) -> Result<(), SimError> {
    if (1..=125).contains(&every_ticks) {
        Ok(())
    } else {
        Err(SimError::Model(
            "every_ticks 는 1 이상 125 이하로 준다".into(),
        ))
    }
}

/// 한 장 = [시간, 쪽, 관절 20, 위치 3, 회전 9] — 숫자 34개.
fn frames_json(frames: &[Frame]) -> Value {
    let rows: Vec<Value> = frames
        .iter()
        .map(|f| {
            let mut row = Vec::with_capacity(34);
            row.push(f.time);
            row.push(f.page as f64);
            row.extend_from_slice(&f.joints);
            row.extend_from_slice(&f.position);
            row.extend_from_slice(&f.rotation);
            json!(row)
        })
        .collect();
    json!(rows)
}

fn read_motions(path: &PathBuf) -> Result<Vec<u8>, SimError> {
    std::fs::read(path)
        .map_err(|e| SimError::Motion(format!("모션 파일을 읽지 못했다({}): {e}", path.display())))
}

fn run(request: Request) -> Result<Value, SimError> {
    match request {
        Request::Version => {
            let v = Engine::mujoco_version();
            Ok(json!({
                "ok": true,
                "kind": "version",
                "mujoco": format!("{}.{}.{}", v / 1_000_000, (v / 1000) % 1000, v % 1000),
            }))
        }
        Request::Motion {
            model,
            motions,
            start,
            pages,
            options,
        } => {
            let start_pose = StartPose::parse(&start).ok_or_else(|| {
                SimError::Model(format!(
                    "start 는 stand / prone / supine 중 하나다: {start}"
                ))
            })?;
            if pages.is_empty() || pages.len() > 64 {
                return Err(SimError::Motion("쪽은 1개 이상 64개 이하로 준다".into()));
            }
            let bin = read_motions(&motions)?;
            let outcome = run_reference_with(
                &model,
                &bin,
                start_pose,
                &pages,
                &options.build(options.seed)?,
            )?;
            Ok(motion_response(&outcome))
        }
        Request::Official {
            model,
            motions,
            page,
            options,
        } => {
            // 그 쪽으로 끝나는 가장 짧은 맥락을 고른다(시나리오를 그 쪽까지만 잘라 쓴다).
            let (start_pose, pages, in_reference_set) = official_context(page);
            let bin = read_motions(&motions)?;
            let outcome = run_reference_with(
                &model,
                &bin,
                start_pose,
                &pages,
                &options.build(options.seed)?,
            )?;
            let mut value = motion_response(&outcome);
            value["kind"] = json!("official");
            value["page"] = json!(page);
            value["start"] = json!(start_name(start_pose));
            value["in_reference_set"] = json!(in_reference_set);
            Ok(value)
        }
        Request::Sweep {
            model,
            motions,
            seeds,
            options,
        } => {
            if seeds > MAX_SWEEP_SEEDS {
                return Err(SimError::Model(format!(
                    "seeds 는 {MAX_SWEEP_SEEDS} 이하로 준다: {seeds}"
                )));
            }
            let bin = read_motions(&motions)?;
            let runs: Vec<ReferenceOptions> = if seeds == 0 {
                vec![options.build(options.seed)?]
            } else {
                (1..=seeds)
                    .map(|seed| options.build(seed))
                    .collect::<Result<_, _>>()?
            };
            let tallies = run_sweep(&model, &bin, &runs);
            let total: usize = tallies.iter().map(|t| t.runs).sum();
            let passed: usize = tallies.iter().map(|t| t.passed).sum();
            let errors: usize = tallies.iter().map(|t| t.errors).sum();
            let scenarios: Vec<Value> = tallies
                .iter()
                .map(|t| {
                    let mut scenario = json!({
                        "start": start_name(t.start),
                        "pages": t.pages,
                        "runs": t.runs,
                        "passed": t.passed,
                        "errors": t.errors,
                    });
                    // 흔든 모델 둘 이상일 때만 구간을 낸다(기준 모델 한 번은 표본이 아니다).
                    // 수치 경고·오류는 분모에 들어가고 통과가 아니다 — `passed` 의 뜻과 같다.
                    if seeds >= 2 {
                        let (lo, hi) = wilson_interval(t.passed, t.runs, Z95);
                        scenario["pass_ci95"] = json!([lo, hi]);
                    }
                    scenario
                })
                .collect();
            Ok(json!({
                "ok": true,
                "kind": "sweep",
                "runs_per_scenario": runs.len(),
                "total": total,
                "passed": passed,
                "errors": errors,
                "scenarios": scenarios,
            }))
        }
        Request::ScriptTemplate => Ok(json!({
            "ok": true,
            "kind": "script_template",
            "template": script::prompt_template(),
        })),
        Request::Script {
            model,
            motions,
            markdown,
            every_ticks,
            options,
        } => {
            check_every_ticks(every_ticks)?;
            let compiled = script::Script::parse(&markdown)
                .and_then(|parsed| parsed.compile())
                .map_err(|e| SimError::Motion(e.to_string()))?;
            let bin = read_motions(&motions)?;
            let (played, first) = compiled
                .install(&bin)
                .map_err(|e| SimError::Motion(e.to_string()))?;
            // 선 자세(공식 init)를 먼저 재생해 대본의 기준 자세에서 출발한다.
            let pages = [SCRIPT_LEAD_IN_PAGE, first];
            let (outcome, frames) = run_reference_recorded(
                &model,
                &played,
                StartPose::Stand,
                &pages,
                &options.build(options.seed)?,
                every_ticks,
            )?;
            let mut value = motion_response(&outcome);
            value["kind"] = json!("script");
            value["script"] = serde_json::to_value(&compiled.report)
                .map_err(|e| SimError::Motion(format!("요약을 만들지 못했다: {e}")))?;
            value["frame_seconds"] = json!(f64::from(every_ticks) * TICK_SECONDS);
            value["frames"] = frames_json(&frames);
            Ok(value)
        }
        Request::Trajectory {
            model,
            motions,
            page,
            group,
            offsets_deg,
            every_ticks,
            time_pct,
            options,
        } => {
            check_every_ticks(every_ticks)?;
            let bin = read_motions(&motions)?;
            let task = Task::for_official_page(&bin, page, parse_group(&group)?)?;
            // 시간 칸과 위치 칸은 서로 다른 바이트라 적용 순서는 결과와 무관하다.
            let bin = scaled_motions(&bin, &task, time_pct)?;
            let played = match &offsets_deg {
                Some(offsets) => apply_offsets(&bin, &task, offsets)?,
                None => bin,
            };
            let (outcome, frames) = run_reference_recorded(
                &model,
                &played,
                task.start,
                &task.pages,
                &options.build(options.seed)?,
                every_ticks,
            )?;
            let mut value = motion_response(&outcome);
            value["kind"] = json!("trajectory");
            value["task"] = task_json(&task);
            value["frame_seconds"] = json!(f64::from(every_ticks) * TICK_SECONDS);
            value["frames"] = frames_json(&frames);
            Ok(value)
        }
        Request::LearnStart {
            model,
            motions,
            page,
            group,
            max_offset_deg,
            sigma_deg,
            population,
            train_seeds,
            seed,
            confirm_seeds,
            time,
            options,
        } => {
            let bin = read_motions(&motions)?;
            // 구조체 식의 바탕(`..`)은 맨 뒤에 평가된다. group 을 먼저 풀어 두어야
            // group 과 options 가 함께 틀린 요청이 예전처럼 group 오류를 낸다.
            let group = parse_group(&group)?;
            let config = LearnConfig {
                max_offset_deg,
                sigma_deg,
                population,
                train_seeds,
                seed,
                randomization: options.randomization()?,
                confirm_seeds,
                time,
                ..LearnConfig::new(page, group)
            };
            let (state, task, baseline) = learn_start(&model, &bin, &config)?;
            let time = match time.mode {
                TimeMode::Off => Value::Null,
                mode => time_json(mode, &state, &task, &bin)?,
            };
            Ok(json!({
                "ok": true,
                "kind": "learn_start",
                "task": task_json(&task),
                "baseline": evaluation_json(&baseline, false),
                "confirm": state.best_confirm().as_ref().map(confirm_json),
                "time": time,
                "best_cost": state.best_cost,
                "best_offsets_deg": state.best_offsets,
                "sigma": state.sigma,
                "generation": state.generation,
                "state": state_string(&state)?,
            }))
        }
        Request::LearnStep {
            model,
            motions,
            state,
        } => {
            let bin = read_motions(&motions)?;
            let mut state: LearnState = serde_json::from_str(&state)
                .map_err(|e| SimError::Model(format!("학습 상태를 읽지 못했다: {e}")))?;
            let report = learn_step(&model, &bin, &mut state)?;
            let confirm = report.confirm.map(|c| {
                let mut value = confirm_json(&c.score);
                value["accepted"] = json!(c.accepted);
                value
            });
            Ok(json!({
                "ok": true,
                "kind": "learn_step",
                "generation": report.generation,
                "generation_best": report.generation_best,
                "generation_mean": report.generation_mean,
                "center_cost": report.center_cost,
                "best_cost": report.best_cost,
                "baseline_cost": state.baseline_cost,
                "improved": report.improved,
                "sigma": report.sigma,
                "pass_rate": report.pass_rate,
                "confirm": confirm,
                "best_offsets_deg": state.best_offsets,
                "state": state_string(&state)?,
            }))
        }
        Request::LearnEval {
            model,
            motions,
            page,
            group,
            offsets_deg,
            seeds,
            first_seed,
            seed_scheme,
            time_pct,
            options,
        } => {
            let list = evaluation_seeds(seeds, first_seed, seed_scheme)?;
            let bin = read_motions(&motions)?;
            let task = Task::for_official_page(&bin, page, parse_group(&group)?)?;
            let bin = scaled_motions(&bin, &task, time_pct)?;
            let evaluation = evaluate(
                &model,
                &bin,
                &task,
                &offsets_deg,
                &list,
                &options.randomization()?,
            )?;
            let mut value = evaluation_json(&evaluation, true);
            value["ok"] = json!(true);
            value["kind"] = json!("learn_eval");
            value["task"] = task_json(&task);
            Ok(value)
        }
        Request::LearnCompare {
            model,
            motions,
            page,
            group,
            offsets_deg,
            seeds,
            first_seed,
            seed_scheme,
            time_pct,
            options,
        } => {
            let list = evaluation_seeds(seeds, first_seed, seed_scheme)?;
            let bin = read_motions(&motions)?;
            let task = Task::for_official_page(&bin, page, parse_group(&group)?)?;
            let randomization = options.randomization()?;
            let comparison = if time_pct == 100 {
                compare(&model, &bin, &task, &offsets_deg, &list, &randomization)?
            } else {
                // 전(원본)과 후(배율 + 보정)의 모션 파일이 달라 따로 잰 뒤 같은 씨앗끼리 짝짓는다.
                let scaled = scaled_motions(&bin, &task, time_pct)?;
                // 보정값의 잘못은 원본을 굴리기 전에 알린다.
                apply_offsets(&scaled, &task, &offsets_deg)?;
                let zeros = vec![0.0; task.dims()];
                let before = evaluate(&model, &bin, &task, &zeros, &list, &randomization)?;
                let after = evaluate(&model, &scaled, &task, &offsets_deg, &list, &randomization)?;
                pair_evaluations(before, after)?
            };
            Ok(json!({
                "ok": true,
                "kind": "learn_compare",
                "task": task_json(&task),
                "before": evaluation_json(&comparison.before, true),
                "after": evaluation_json(&comparison.after, true),
                "paired": paired_json(&comparison.paired),
            }))
        }
        Request::LearnMirror {
            model,
            motions,
            page,
            group,
            offsets_deg,
            seeds,
            first_seed,
            seed_scheme,
            time_pct,
            options,
        } => {
            // 잔차가 다리만 보므로 다리 과제만 받는다(다리가 가만히 있는 서로 다른 동작도 "정확"으로 나온다).
            let group = parse_group(&group)?;
            if group != JointGroup::Legs {
                return Err(SimError::Model(
                    "learn_mirror 의 group 은 legs 만 받는다".into(),
                ));
            }
            // 이 요청만 seeds 0 을 받는다: 굴리지 않고 잔차와 옮긴 보정만 준다.
            let list = if seeds == 0 {
                Vec::new()
            } else {
                evaluation_seeds(seeds, first_seed, seed_scheme)?
            };
            let partner = mirror_partner_page(page)
                .ok_or_else(|| SimError::Model(format!("page {page} 에는 거울 짝이 없다")))?;
            let bin = read_motions(&motions)?;
            let from = Task::for_official_page(&bin, page, group)?;
            let to = Task::for_official_page(&bin, partner, group)?;
            // 보정값의 잘못은 짝이 거울상이 아니어도, 굴리기 전에 알린다.
            apply_offsets(&bin, &from, &offsets_deg)?;
            let randomization = options.randomization()?;
            let scaled = scaled_motions(&bin, &to, time_pct)?;
            let residual = mirror_residual(&bin, &from, &to)?;
            let mut value = json!({
                "ok": true,
                "kind": "learn_mirror",
                "from_page": page,
                "page": partner,
                "task": task_json(&to),
                "residual": residual_json(&residual),
            });
            let zeros = vec![0.0; to.dims()];
            if !residual.is_exact() {
                if !list.is_empty() {
                    let before = evaluate(&model, &bin, &to, &zeros, &list, &randomization)?;
                    value["before"] = evaluation_json(&before, true);
                }
                return Ok(value);
            }
            let moved = mirror_offsets(&from, &to, &offsets_deg)?;
            if !list.is_empty() {
                let comparison = if time_pct == 100 {
                    compare(&model, &bin, &to, &moved, &list, &randomization)?
                } else {
                    let before = evaluate(&model, &bin, &to, &zeros, &list, &randomization)?;
                    let after = evaluate(&model, &scaled, &to, &moved, &list, &randomization)?;
                    pair_evaluations(before, after)?
                };
                value["before"] = evaluation_json(&comparison.before, true);
                value["after"] = evaluation_json(&comparison.after, true);
                value["paired"] = paired_json(&comparison.paired);
            }
            value["offsets_deg"] = json!(moved);
            Ok(value)
        }
        Request::Fuzz {
            model,
            seconds,
            options,
        } => {
            let outcome = run_fuzz(&model, seconds, &options.build(options.seed)?)?;
            Ok(json!({
                "ok": true,
                "kind": "fuzz",
                "passed": outcome.passed(),
                "max_torque": outcome.max_torque,
                "worst_range_violation_deg": outcome.worst_range_violation.to_degrees(),
                "end_height": outcome.end_height,
                "warnings": outcome.warnings,
            }))
        }
    }
}

fn motion_response(outcome: &ReferenceOutcome) -> Value {
    let pages: Vec<Value> = outcome
        .pages
        .iter()
        .map(|p| {
            json!({
                "page": p.page,
                "name": p.name,
                "seconds": p.play_ticks as f64 * TICK_SECONDS,
                "upright": p.upright,
                "end_tilt_deg": p.end_tilt_deg,
                "end_height": p.end_height,
                "max_tilt_deg": p.max_tilt_deg,
                "min_height": p.min_height,
                "max_torque": p.max_torque,
                "saturated_seconds": p.saturated_seconds,
                "clipped_ticks": p.clipped_ticks,
                "drift": p.drift,
                "yaw_change_deg": p.yaw_change_deg,
                "max_tracking_error_deg": p.max_tracking_error.to_degrees(),
                "max_tracking_joint": p.max_tracking_joint,
            })
        })
        .collect();
    let perturbation = outcome.perturbation.map(|p| {
        json!({
            "friction": p.friction,
            "gain": p.gain,
            "damping": p.damping,
            "torque": p.torque,
            "total_mass": p.total_mass,
        })
    });
    json!({
        "ok": true,
        "kind": "motion",
        "passed": outcome.passed(),
        "settled_height": outcome.settled_height,
        "settled_tilt_deg": outcome.settled_tilt_deg,
        "warnings": outcome.warnings,
        "finite": outcome.finite,
        "perturbation": perturbation,
        "pages": pages,
    })
}
