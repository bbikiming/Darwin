//! JSON 으로 주고받는 시뮬 요청. 앱(Swift)이 FFI 함수 하나(`fc_sim_run`)로 쓰는 창구다.
//!
//! 구조체를 C 로 내보내지 않고 JSON 을 쓰는 이유: 결과 항목이 늘어도 헤더와 Swift 선언이
//! 함께 바뀌지 않는다. 실행 한 번이 수십 ms 이상이라 JSON 비용은 문제가 되지 않는다.
//!
//! 요청(`kind` 로 구분):
//! ```json
//! {"kind":"motion","model":"…/scene.xml","motions":"…/motion_4096.bin","start":"stand","pages":[9,12],
//!  "options":{"seed":0,"perturb":"fomgdt","offset_deg":2.9,"kp_scale":1.0,"force":null,"dt":null}}
//! {"kind":"official","model":"…","motions":"…","page":12,"options":{…}}
//! {"kind":"sweep","model":"…","motions":"…","seeds":50,"options":{…}}
//! {"kind":"fuzz","model":"…","seconds":60,"options":{…}}
//! {"kind":"version"}
//! ```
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
use super::reference::{
    run_fuzz, run_reference_with, run_sweep, PerturbFactors, Perturbation, ReferenceOptions,
    ReferenceOutcome, StartPose, SCENARIOS,
};
use crate::motion::action_player::TICK_SECONDS;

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
    dt: Option<f64>,
}

impl OptionsJson {
    fn build(&self, seed: u64) -> Result<ReferenceOptions, SimError> {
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
            timestep: self.dt,
        })
    }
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
            let found = SCENARIOS
                .iter()
                .filter_map(|(start, pages)| {
                    let at = pages.iter().position(|p| *p == page)?;
                    Some((*start, pages[..=at].to_vec()))
                })
                .min_by_key(|(_, pages)| pages.len());
            let in_reference_set = found.is_some();
            let (start_pose, pages) = found.unwrap_or((StartPose::Stand, vec![page]));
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
                    json!({
                        "start": start_name(t.start),
                        "pages": t.pages,
                        "runs": t.runs,
                        "passed": t.passed,
                        "errors": t.errors,
                    })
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
