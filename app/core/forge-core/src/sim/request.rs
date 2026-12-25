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
//! {"kind":"trajectory","model":"…","motions":"…","page":12,"group":"legs","offsets_deg":[…],"every_ticks":4,"options":{…}}
//! {"kind":"learn_start","model":"…","motions":"…","page":12,"group":"legs","max_offset_deg":8,
//!  "sigma_deg":2,"population":12,"train_seeds":3,"seed":1,"options":{…}}
//! {"kind":"learn_step","model":"…","motions":"…","state":"<learn_start 가 준 문자열>"}
//! {"kind":"learn_eval","model":"…","motions":"…","page":12,"group":"legs","offsets_deg":[…],
//!  "seeds":40,"first_seed":5000,"options":{…}}
//! {"kind":"script","model":"…","motions":"…","markdown":"# 인사\n## 1초\n- 오른팔 앞으로: 90\n…","every_ticks":4}
//! {"kind":"script_template"}
//! ```
//! `script` 는 마크다운 동작 대본([`crate::motion::script`])을 쪽으로 바꿔 선 자세에서 재생한다.
//! 대본의 잘못(모르는 관절, 뒤로 가는 시각)은 `ok:false` 와 줄 번호가 든 문장으로 돌아온다.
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
    apply_offsets, evaluate, learn_start, learn_step, Evaluation, JointGroup, LearnConfig,
    LearnState, Randomization, Task, MAX_EVAL_SEEDS,
};
use super::reference::{
    official_context, run_fuzz, run_reference_recorded, run_reference_with, run_sweep, Frame,
    PerturbFactors, Perturbation, ReferenceOptions, ReferenceOutcome, StartPose,
};
use crate::motion::action_player::TICK_SECONDS;
use crate::motion::script;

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
    5000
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
            factors,
            offset_deg: self.offset_deg.unwrap_or(2.9),
            joint_friction,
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

fn evaluation_json(evaluation: &Evaluation) -> Value {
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
    json!({
        "cost": evaluation.cost,
        "total": evaluation.runs.len(),
        "passed": evaluation.passed(),
        "mean_saturated_seconds": evaluation.runs.iter().map(|r| r.saturated_seconds).sum::<f64>() / n,
        "mean_max_tilt_deg": evaluation.runs.iter().map(|r| r.max_tilt_deg).sum::<f64>() / n,
        "mean_max_torque": evaluation.runs.iter().map(|r| r.max_torque).sum::<f64>() / n,
        "runs": runs,
    })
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
            options,
        } => {
            check_every_ticks(every_ticks)?;
            let bin = read_motions(&motions)?;
            let task = Task::for_official_page(&bin, page, parse_group(&group)?)?;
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
            options,
        } => {
            let bin = read_motions(&motions)?;
            let config = LearnConfig {
                page,
                group: parse_group(&group)?,
                max_offset_deg,
                sigma_deg,
                population,
                train_seeds,
                seed,
                randomization: options.randomization()?,
            };
            let (state, task, baseline) = learn_start(&model, &bin, &config)?;
            Ok(json!({
                "ok": true,
                "kind": "learn_start",
                "task": task_json(&task),
                "baseline": evaluation_json(&baseline),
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
            options,
        } => {
            if seeds == 0 || seeds > MAX_EVAL_SEEDS || first_seed == 0 {
                return Err(SimError::Model(format!(
                    "seeds 는 1 이상 {MAX_EVAL_SEEDS} 이하, first_seed 는 0 이 아니어야 한다"
                )));
            }
            let bin = read_motions(&motions)?;
            let task = Task::for_official_page(&bin, page, parse_group(&group)?)?;
            let list: Vec<u64> = (0..seeds as u64)
                .map(|k| first_seed.wrapping_add(k).max(1))
                .collect();
            let evaluation = evaluate(
                &model,
                &bin,
                &task,
                &offsets_deg,
                &list,
                &options.randomization()?,
            )?;
            let mut value = evaluation_json(&evaluation);
            value["ok"] = json!(true);
            value["kind"] = json!("learn_eval");
            value["task"] = task_json(&task);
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
