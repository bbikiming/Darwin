//! `forge sim` — 물리 시뮬레이션. `physics` 기능으로 빌드했을 때만 있다.
//! 어느 명령도 로봇에는 아무것도 보내지 않는다.

use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use clap::{Args, Subcommand};
use forge_core::sim::learn::{Comparison, SEED_VALIDATION_FIRST};
use forge_core::sim::{
    run_fuzz, run_reference_with, run_sweep, scan_self_collision, Engine, PerturbFactors,
    Perturbation, ReferenceOptions, StartPose, SCAN_MARGIN,
};
use forge_core::stats::{p_text, wilson_interval, PairedCounts, PairedVerdict, ALPHA, Z95};

/// 모델·모션 파일의 위치. 기본값은 리포 루트 기준이다.
#[derive(Args, Debug, Clone)]
pub struct Files {
    /// 장면 파일.
    #[arg(long, default_value = "models/op2/scene.xml")]
    model: PathBuf,
    /// 모션 파일(motion_4096.bin).
    #[arg(
        long,
        default_value = "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
    )]
    motions: PathBuf,
}

/// 모델을 바꿔 보는 선택 사항.
#[derive(Args, Debug, Clone)]
pub struct Tweaks {
    /// 모델 값을 이 씨앗으로 흔든다(0 이면 흔들지 않는다).
    #[arg(long, default_value_t = 0)]
    seed: u64,
    /// 흔들 요인: f 마찰, o 영점, m 질량, g 게인, d 감쇠, t 토크.
    #[arg(long, default_value = "fomgdt")]
    perturb: String,
    /// 관절 영점 오차의 범위(도).
    #[arg(long, default_value_t = 2.9)]
    offset_deg: f64,
    /// 위치 게인 전체에 곱할 배율.
    #[arg(long, default_value_t = 1.0)]
    kp_scale: f64,
    /// 모든 관절의 토크 한계(N·m).
    #[arg(long)]
    force: Option<f64>,
    /// 모든 관절의 마른 마찰(N·m). 식별하지 못한 값이라 0.03 ~ 0.4 를 훑어 볼 때 쓴다.
    #[arg(long)]
    joint_friction: Option<f64>,
    /// 시뮬 시간 간격(초). 8 ms 를 나누어 떨어지게 해야 한다.
    #[arg(long)]
    dt: Option<f64>,
}

impl Tweaks {
    // 칸을 모두 적지만 `..default()` 를 둔다 — `ReferenceOptions` 에 칸이 늘어도 이 자리는 그대로 컴파일된다.
    #[allow(clippy::needless_update)]
    fn options(&self, seed: u64) -> Result<ReferenceOptions> {
        let Some(factors) = PerturbFactors::parse(&self.perturb) else {
            bail!("--perturb 는 fomgdt 의 글자만 쓴다: {}", self.perturb);
        };
        Ok(ReferenceOptions {
            perturbation: (seed != 0).then_some(Perturbation {
                seed,
                factors,
                offset_deg: self.offset_deg,
            }),
            kp_scale: self.kp_scale,
            force_limit: self.force,
            joint_friction: self.joint_friction,
            timestep: self.dt,
            ..ReferenceOptions::default()
        })
    }
}

#[derive(Subcommand, Debug)]
pub enum SimCmd {
    /// 모션 페이지를 OP2 모델에서 재생하고 서서 끝나는지 판정한다.
    ///
    /// 예: `forge sim motion --start stand 9 12` (walkready 뒤 오른발 킥)
    Motion {
        /// 재생할 페이지 번호들(차례로).
        #[arg(required = true)]
        pages: Vec<usize>,
        /// 시작 자세: stand(직립) / prone(엎드림) / supine(누움).
        #[arg(long, default_value = "stand")]
        start: String,
        #[command(flatten)]
        files: Files,
        #[command(flatten)]
        tweaks: Tweaks,
    },
    /// 공식 모션 기준 시나리오 22개를 전부 돌린다. `--seeds N` 이면 모델 값을 흔들어 시나리오마다 N 번.
    ///
    /// N 이 2 이상이면 줄 끝에 통과율의 95% 구간을 붙인다. 씨앗이 연속 번호(1..N)라 서로 독립인
    /// 표본이 아니므로 구간은 참고용이다. 합계에는 구간을 내지 않는다(시나리오들이 같은 씨앗을 쓴다).
    Sweep {
        /// 시나리오마다 흔들어 돌릴 횟수(씨앗 1..N). 0 이면 기준 모델로 한 번씩.
        #[arg(long, default_value_t = 0)]
        seeds: u64,
        #[command(flatten)]
        files: Files,
        #[command(flatten)]
        tweaks: Tweaks,
    },
    /// 궤적 최적화: 공식 쪽 하나의 키프레임을 시뮬에서 다듬는다(로봇으로 보내지 않는다).
    Learn {
        /// 다듬을 쪽 번호.
        page: usize,
        /// 바꿀 관절 묶음: arms / legs / all.
        #[arg(long, default_value = "legs")]
        group: String,
        /// 세대 수.
        #[arg(long, default_value_t = 20)]
        generations: u32,
        /// 세대당 후보 수.
        #[arg(long, default_value_t = 12)]
        population: usize,
        /// 세대마다 새로 뽑는 흔든 모델 수(기준 모델은 항상 포함).
        #[arg(long, default_value_t = 6)]
        train_seeds: usize,
        /// 보정 한계(도).
        #[arg(long, default_value_t = 8.0)]
        max_offset: f64,
        /// 처음 탐색 폭(도).
        #[arg(long, default_value_t = 2.0)]
        sigma: f64,
        /// 난수 씨앗.
        #[arg(long, default_value_t = 1)]
        seed: u64,
        /// 학습에 쓰지 않은 흔든 모델로 전후를 같은 씨앗끼리 비교하는 횟수(최대 500). 차이가 작으면 늘린다.
        ///
        /// 구간과 p 값은 "흔든 시뮬 모델"에 대한 것이고, 이 보정값 하나에 대한 것이다(학습 씨앗을 바꾸면
        /// 다른 보정이 나온다). 실제 로봇에 대해서는 아무것도 말하지 않는다.
        #[arg(long, default_value_t = 100)]
        validate: usize,
        /// 검증 씨앗의 첫 번호. 검증 수치를 보고 설정을 고쳐 가며 학습했다면, 마지막에는 다른 번호로 한 번 더 잰다.
        /// 다른 세트와 겹치면 거절한다 — scattered 는 번호 영역 4000..4500 · 7000..7500,
        /// sequential 은 학습이 쓰는 대역(선별 3000..3012, 학습 10000 부터).
        #[arg(long, default_value_t = SEED_VALIDATION_FIRST)]
        validate_first_seed: u64,
        /// 확인 세트의 흔든 모델 수(최대 500, 기본 100). 0 이면 확인하지 않는다.
        ///
        /// 켜면 선별 세트(13벌)를 이긴 보정을 이 세트에서 지금까지의 최고와 한 번 더 겨루게 한다:
        /// 더 많이 서야(같으면 비용이 낮아야) 최고를 바꾼다. 탐색은 달라지지 않고 채택만 달라진다.
        /// 다섯 쪽 × 학습 씨앗 셋의 비교에서 나쁜 보정이 채택되는 일을 줄여 기본으로 켰다
        /// (models/op2/README.md 「모션 학습」). 옛 결과를 재현하려면 `--confirm 0`.
        #[arg(long, value_name = "N", default_value_t = 100)]
        confirm: usize,
        /// 재생 시간 배율: off(시간은 그대로, 기본) / page(쪽 전체 배율 하나를 훑어 고른다).
        ///
        /// page 면 학습 전에 배율 격자(×0.7 ~ ×4 가운데 --time-range 안의 것)를 흩은 모델 100벌에서 굴려,
        /// 원본보다 유의하게 많이 서는 배율이 있을 때만 바꾸고 그 위에서 보정을 학습한다. 기준 시나리오에 든
        /// 시간 기준 쪽에만 쓸 수 있다. 시험 중인 기능이다 — 고른 배율은 시뮬 안의 값이고, 서보가 못 따라가는
        /// 구간의 거동은 식별하지 못했다.
        #[arg(long, value_name = "off|page", default_value = "off")]
        time_scale: String,
        /// --time-scale page 가 훑을 배율의 범위 `아래,위`(1.0 = 원본, 작을수록 빠르다. 소수 둘째 자리까지).
        /// 아래는 0.25 ~ 1, 위는 1 ~ 8.
        #[arg(long, value_name = "아래,위", default_value = "0.7,4.0")]
        time_range: String,
        /// 검증 씨앗을 고르는 방식: scattered(번호를 흩은 값) / sequential(첫 번호부터 연속).
        ///
        /// 연속 번호는 흔든 값들이 격자를 이뤄 서로 독립인 표본이 아니다(바닥 마찰과 게인이 함께 움직인다).
        /// 그 위에서 낸 구간은 격자 위의 통과율에 대한 것이라 참고용으로 읽는다. 그래서 기본은 scattered 다.
        /// 2026-12-26 전에 낸 수치(연속 번호)를 재현할 때만 sequential 을 쓴다.
        #[arg(long, default_value = "scattered")]
        validate_seeds: String,
        /// 학습할 때의 관절 마른 마찰(N·m): 값 하나, `아래,위` 범위(흔든 모델마다 그 안에서 뽑는다),
        /// 또는 `model`(모델 값 0.03 그대로). 식별하지 못한 값이라 기본은 추정 범위 전체다.
        #[arg(long, value_name = "N·m[,N·m]|model")]
        joint_friction: Option<String>,
        /// 검증을 이 관절 마찰 값들에서 각각 되풀이한다(쉼표로 구분). 학습한 보정이 마찰이 달라도 통하는지 본다.
        #[arg(long, value_name = "N·m,…", value_delimiter = ',')]
        validate_frictions: Vec<f64>,
        /// 학습이 끝나면 보정을 좌우 짝 쪽(12↔13, 70↔71)으로 옮겨 그 쪽에서 같은 검증을 한 번 더 한다.
        ///
        /// 두 쪽이 정확한 거울상이 아니면(12↔13) 차이만 알리고 옮기지 않는다 — 지금 옮겨지는 쌍은 70↔71 하나다.
        /// 자기 쪽 검증에서 나빠진 보정도 옮기지 않는다. 다리(--group legs)에만 쓰고, 검증은
        /// [학습 때와 같은 조건] 하나로만 한다(--validate-frictions 의 값들로 되풀이하지 않는다).
        #[arg(long)]
        mirror_check: bool,
        #[command(flatten)]
        files: Files,
    },
    /// 마크다운 동작 대본을 다윈 모션으로 바꿔 선 자세에서 재생해 본다(로봇으로 보내지 않는다).
    Script {
        /// 대본 파일(.md). 형식은 `forge sim script-template` 참고.
        file: PathBuf,
        #[command(flatten)]
        files: Files,
    },
    /// 언어 모델에게 줄 대본 형식 안내문을 출력한다.
    ScriptTemplate,
    /// 자기충돌 훑기(진단): 물리 없이 동작의 자세만 넣어 몸 부위 쌍별 최소 거리를 잰다.
    Scan {
        /// 훑을 쪽 번호들(재생 순서).
        #[arg(required = true)]
        pages: Vec<usize>,
        #[command(flatten)]
        files: Files,
    },
    /// 마구잡이 목표를 넣어 시뮬이 수치적으로 버티는지 본다(로봇은 넘어진다).
    Fuzz {
        /// 시험 길이(초).
        #[arg(long, default_value_t = 60.0)]
        seconds: f64,
        #[command(flatten)]
        files: Files,
        #[command(flatten)]
        tweaks: Tweaks,
    },
    /// 링크된 MuJoCo 의 버전을 찍는다.
    Version,
}

fn scenario_label(start: StartPose, pages: &[usize]) -> String {
    let name = match start {
        StartPose::Stand => "stand",
        StartPose::Prone => "prone",
        StartPose::Supine => "supine",
    };
    let pages: Vec<String> = pages.iter().map(ToString::to_string).collect();
    format!("{name} {}", pages.join(" "))
}

pub fn handle(cmd: SimCmd) -> Result<()> {
    match cmd {
        SimCmd::Version => {
            let v = Engine::mujoco_version();
            println!(
                "MuJoCo {}.{}.{}",
                v / 1_000_000,
                (v / 1000) % 1000,
                v % 1000
            );
        }
        SimCmd::Motion {
            pages,
            start,
            files,
            tweaks,
        } => {
            let Some(start_pose) = StartPose::parse(&start) else {
                bail!("--start 는 stand / prone / supine 중 하나여야 한다: {start}");
            };
            let bin = read_motions(&files)?;
            let options = tweaks.options(tweaks.seed)?;
            let outcome = run_reference_with(&files.model, &bin, start_pose, &pages, &options)?;
            if let Some(p) = &outcome.perturbation {
                println!(
                    "씨앗 {}: 마찰 x{:.2} 게인 x{:.2} 감쇠 x{:.2} 토크 x{:.2} 총질량 {:.3} kg",
                    tweaks.seed, p.friction, p.gain, p.damping, p.torque, p.total_mass
                );
            }
            println!(
                "시작 {start}: 안정화 뒤 높이 {:.3} m, 기울기 {:.1}°",
                outcome.settled_height, outcome.settled_tilt_deg
            );
            for p in &outcome.pages {
                let seconds = p.play_ticks as f64 * 0.008;
                println!(
                    "page {:3} {:<10} {:5.2}s  끝: 기울기 {:5.1}° 높이 {:.3}  | 최대 기울기 {:5.1}° 최저 높이 {:.3} \
                     최대 토크 {:.2} 포화 {:.2}s 목표 잘림 {}틱 | 이동 {:4.1}cm 회전 {:+5.1}° 추종오차 {:4.1}°(ID {})  => {}",
                    p.page,
                    p.name,
                    seconds,
                    p.end_tilt_deg,
                    p.end_height,
                    p.max_tilt_deg,
                    p.min_height,
                    p.max_torque,
                    p.saturated_seconds,
                    p.clipped_ticks,
                    100.0 * p.drift,
                    p.yaw_change_deg,
                    p.max_tracking_error.to_degrees(),
                    p.max_tracking_joint,
                    if p.upright { "서 있음" } else { "넘어짐/누움" }
                );
            }
            if outcome.warnings > 0 || !outcome.finite {
                bail!("수치 경고 {}건 — 결과를 믿을 수 없다", outcome.warnings);
            }
            if !outcome.passed() {
                // 넘어짐은 오류가 아니라 판정 결과다. 스크립트가 구분할 수 있게 종료 코드 3.
                std::process::exit(3);
            }
        }
        SimCmd::ScriptTemplate => {
            print!("{}", forge_core::motion::script::prompt_template());
        }
        SimCmd::Script { file, files } => {
            use forge_core::motion::script::Script;
            let text = std::fs::read_to_string(&file)
                .with_context(|| format!("대본을 읽지 못했다: {}", file.display()))?;
            let compiled = Script::parse(&text)
                .and_then(|script| script.compile())
                .map_err(|e| anyhow::anyhow!("{e}"))?;
            let report = &compiled.report;
            println!(
                "{}: 키프레임 {} → 스텝 {} · 쪽 {} · {:.1}초 · 최고 {:.0}°/초",
                report.name,
                report.keyframes,
                report.steps,
                report.pages,
                report.seconds,
                report.peak_speed_dps
            );
            for warning in &report.warnings {
                println!("  주의: {warning}");
            }
            let bin = read_motions(&files)?;
            let (played, first) = compiled.install(&bin).map_err(|e| anyhow::anyhow!("{e}"))?;
            let outcome = run_reference_with(
                &files.model,
                &played,
                StartPose::Stand,
                &[1, first],
                &ReferenceOptions::default(),
            )?;
            for p in &outcome.pages {
                println!(
                    "  쪽 {:3} {:10} 최대 기울기 {:5.1}° · 끝 높이 {:.3} m · 최대 토크 {:.2} N·m · 토크 한계 {:.2}초 · {}",
                    p.page,
                    p.name,
                    p.max_tilt_deg,
                    p.end_height,
                    p.max_torque,
                    p.saturated_seconds,
                    if p.upright { "서 있음" } else { "넘어짐/누움" }
                );
            }
            if outcome.warnings > 0 || !outcome.finite {
                bail!("수치 경고 {}건 — 결과를 믿을 수 없다", outcome.warnings);
            }
            if !outcome.passed() {
                std::process::exit(3);
            }
        }
        SimCmd::Learn {
            page,
            group,
            generations,
            population,
            train_seeds,
            max_offset,
            sigma,
            seed,
            validate,
            validate_first_seed,
            validate_seeds,
            confirm,
            time_scale,
            time_range,
            joint_friction,
            validate_frictions,
            mirror_check,
            files,
        } => {
            use forge_core::sim::learn::{
                apply_time_scale, compare, evaluate, learn_start, learn_step, mirror_offsets,
                mirror_residual, pair_evaluations, step_times, JointGroup, LearnConfig,
                Randomization, MAX_EVAL_SEEDS,
            };
            let bin = read_motions(&files)?;
            let group = JointGroup::parse(&group)
                .with_context(|| format!("group 은 arms / legs / all 중 하나다: {group}"))?;
            let joint_friction = match joint_friction.as_deref() {
                None => Some(forge_core::sim::learn::ESTIMATED_JOINT_FRICTION),
                Some("model") => None,
                Some(text) => {
                    let values: Vec<f64> = text
                        .split(',')
                        .map(|v| v.trim().parse::<f64>())
                        .collect::<Result<_, _>>()
                        .with_context(|| format!("--joint-friction 을 읽지 못했다: {text}"))?;
                    match values[..] {
                        [value] => Some((value, value)),
                        [lo, hi] => Some((lo, hi)),
                        _ => bail!("--joint-friction 은 값 하나 또는 `아래,위` 다: {text}"),
                    }
                }
            };
            let randomization = Randomization {
                joint_friction,
                ..Randomization::new(PerturbFactors::ALL, 2.9)
            };
            // 검증 조건은 학습을 다 돌린 뒤에야 쓰인다 — 잘못된 값은 돌리기 전에 알린다.
            randomization.validate()?;
            for friction in &validate_frictions {
                Randomization {
                    joint_friction: Some((*friction, *friction)),
                    ..randomization
                }
                .validate()
                .with_context(|| format!("--validate-frictions {friction}"))?;
            }
            if validate == 0 && !validate_frictions.is_empty() {
                bail!("--validate-frictions 는 --validate 가 1 이상일 때만 쓴다");
            }
            let validation_seeds =
                validation_seeds(&validate_seeds, validate_first_seed, validate)?;
            check_confirm(confirm)?;
            // 거울 짝 쪽의 과제(--mirror-check 일 때만). 쓸 수 없는 조합은 학습을 돌리기 전에 알린다.
            let mirror_task = mirror_check
                .then(|| mirror_target(&bin, page, group, validate))
                .transpose()?;
            let time = time_config(&time_scale, &time_range)?;
            if time.mode == forge_core::sim::learn::TimeMode::Page {
                check_time_page(&forge_core::sim::learn::Task::for_official_page(
                    &bin, page, group,
                )?)?;
            }
            let config = LearnConfig {
                max_offset_deg: max_offset,
                sigma_deg: sigma,
                population,
                train_seeds,
                seed,
                randomization,
                confirm_seeds: confirm,
                time,
                ..LearnConfig::new(page, group)
            };
            let (mut state, task, baseline) = learn_start(&files.model, &bin, &config)?;
            println!(
                "쪽 {page} ({}) — 변수 {}개(스텝 {} × 관절 {}), 기준 비용 {:.2}",
                scenario_label(task.start, &task.pages),
                task.dims(),
                task.steps,
                task.joints.len(),
                baseline.cost
            );
            if let Some(score) = state.best_confirm() {
                println!(
                    "확인 세트 {}벌: 기준 {}/{}",
                    score.total, score.passed, score.total
                );
            }
            // 시간 배율을 골랐으면 그 배율을 넣은 파일. 학습은 상태가 알아서 쓰고, 여기서는 검증에 쓴다.
            let scaled = (state.time_pct() != 100)
                .then(|| apply_time_scale(&bin, &task, state.time_pct()).map(|scaled| scaled.bin))
                .transpose()?;
            if !state.time_scan().is_empty() {
                let after = scaled.as_deref().unwrap_or(&bin);
                for line in time_scan_lines(
                    state.time_scan(),
                    state.time_pct(),
                    &step_times(&bin, &task),
                    &step_times(after, &task),
                ) {
                    println!("{line}");
                }
            }
            for _ in 0..generations {
                let r = learn_step(&files.model, &bin, &mut state)?;
                println!("{}", generation_line(&r));
            }
            if validate > 0 {
                let seeds = validation_seeds;
                // 학습 때와 같은 조건 하나, 그리고 고른 마찰 값마다 하나씩.
                let mut conditions = vec![("학습 때와 같은 조건".to_string(), randomization)];
                for friction in &validate_frictions {
                    conditions.push((
                        format!("관절 마찰 {friction} N·m"),
                        Randomization {
                            joint_friction: Some((*friction, *friction)),
                            ..randomization
                        },
                    ));
                }
                match joint_friction {
                    None => println!("관절 마찰: 모델 값 그대로"),
                    Some((lo, hi)) if lo == hi => println!("관절 마찰: {lo} N·m 고정"),
                    Some((lo, hi)) => {
                        println!("관절 마찰: 흔든 모델마다 {lo} ~ {hi} N·m 에서 뽑음")
                    }
                }
                println!("검증(학습에 쓰지 않은 흔든 모델 {validate}벌)");
                // 판정은 첫 조건(학습 때와 같은 조건)으로 한다.
                let mut primary: Option<Comparison> = None;
                for (name, condition) in &conditions {
                    let comparison = match &scaled {
                        None => {
                            let comparison = compare(
                                &files.model,
                                &bin,
                                &task,
                                &state.best_offsets,
                                &seeds,
                                condition,
                            )?;
                            print_validation(name, &comparison);
                            comparison
                        }
                        Some(scaled) => {
                            // 시간의 몫과 보정의 몫을 가르려고 셋을 잰다: 원본 / 시간만 / 시간 + 보정.
                            let reference = evaluate(
                                &files.model,
                                &bin,
                                &task,
                                &vec![0.0; task.dims()],
                                &seeds,
                                condition,
                            )?;
                            let timed = compare(
                                &files.model,
                                scaled,
                                &task,
                                &state.best_offsets,
                                &seeds,
                                condition,
                            )?;
                            let whole = pair_evaluations(reference, timed.after.clone())?;
                            for line in timed_validation_lines(name, &whole, &timed) {
                                println!("{line}");
                            }
                            whole
                        }
                    };
                    primary.get_or_insert(comparison);
                }
                if conditions.len() > 1 {
                    println!(
                        "주의: 조건 {}개는 같은 씨앗을 쓴 같은 보정의 반복이라 서로 독립이 아니다. \
                         판정은 [학습 때와 같은 조건] 줄로 한다.",
                        conditions.len()
                    );
                }
                if let Some(c) = &primary {
                    let unclear = c.paired.verdict(ALPHA) == PairedVerdict::Unclear;
                    if unclear && c.before.passed() != c.after.passed() {
                        if validate < MAX_EVAL_SEEDS {
                            println!(
                                "통과 수 차이는 우연과 구분되지 않는다. --validate 를 늘리면\
                                 (최대 {MAX_EVAL_SEEDS}) 더 작은 차이를 가릴 수 있다."
                            );
                        } else {
                            println!("통과 수 차이는 우연과 구분되지 않는다.");
                        }
                    }
                }
                if let (Some(to), Some(own)) = (&mirror_task, &primary) {
                    let residual = mirror_residual(&bin, &task, to)?;
                    println!("{}", mirror_residual_line(to.page, &residual));
                    match mirror_gate(&residual, own.paired.verdict(ALPHA)) {
                        // 거울상이 아닌 쌍은 위의 한 줄로 끝이다.
                        MirrorGate::NotMirror => {}
                        MirrorGate::OwnWorse => println!("{MIRROR_OWN_WORSE_LINE}"),
                        MirrorGate::Move => {
                            let moved = mirror_offsets(&task, to, &state.best_offsets)?;
                            let (name, condition) = &conditions[0];
                            let lines = match state.time_pct() {
                                100 => {
                                    let comparison =
                                        compare(&files.model, &bin, to, &moved, &seeds, condition)?;
                                    mirror_validation_lines(name, &comparison)
                                }
                                pct => {
                                    // 학습 때 고른 배율을 짝 쪽에도 넣는다. 기준은 짝 쪽의 원본이고, 배율의 몫과
                                    // 옮긴 보정의 몫을 가르려고 자기 쪽처럼 셋을 잰다: 원본 / 시간만 / 시간 + 전이.
                                    let scaled = apply_time_scale(&bin, to, pct)?.bin;
                                    let zeros = vec![0.0; to.dims()];
                                    let reference = evaluate(
                                        &files.model,
                                        &bin,
                                        to,
                                        &zeros,
                                        &seeds,
                                        condition,
                                    )?;
                                    let timed = compare(
                                        &files.model,
                                        &scaled,
                                        to,
                                        &moved,
                                        &seeds,
                                        condition,
                                    )?;
                                    let whole = pair_evaluations(reference, timed.after.clone())?;
                                    mirror_timed_validation_lines(name, &whole, &timed)
                                }
                            };
                            for line in lines {
                                println!("{line}");
                            }
                        }
                    }
                }
            }
            let largest = state
                .best_offsets
                .iter()
                .fold(0.0f64, |m, v| m.max(v.abs()));
            println!("가장 큰 보정 {largest:.1}° — 결과는 로봇으로 보내지 않는다(모델 미보정).");
        }
        SimCmd::Scan { pages, files } => {
            let bin = read_motions(&files)?;
            let pairs = scan_self_collision(&files.model, &bin, &pages)?;
            println!(
                "부위 쌍별 최소 거리 ({:.0} mm 안으로 들어온 쌍만, 음수 = 겹침)",
                2.0 * SCAN_MARGIN * 1000.0
            );
            for pair in &pairs {
                println!(
                    "{:<22} {:<22} {:8.1} mm  (쪽 {})",
                    pair.first,
                    pair.second,
                    pair.min_distance * 1000.0,
                    pair.page
                );
            }
            let overlapping = pairs.iter().filter(|p| p.min_distance < 0.0).count();
            println!("쌍 {}개, 그중 겹침 {}개", pairs.len(), overlapping);
        }
        SimCmd::Sweep {
            seeds,
            files,
            tweaks,
        } => {
            let bin = read_motions(&files)?;
            tweaks.options(1)?; // 잘못된 옵션은 돌리기 전에 알린다.
            let runs: Vec<_> = if seeds == 0 {
                vec![tweaks.options(tweaks.seed)?]
            } else {
                (1..=seeds)
                    .map(|seed| tweaks.options(seed))
                    .collect::<Result<_>>()?
            };
            let tallies = run_sweep(&files.model, &bin, &runs);
            for t in &tallies {
                println!(
                    "{:<18} 통과 {:3} / {}{}{}",
                    scenario_label(t.start, t.pages),
                    t.passed,
                    t.runs,
                    if t.errors > 0 {
                        format!("  (수치 경고·오류 {})", t.errors)
                    } else {
                        String::new()
                    },
                    // 흔든 모델이 둘 이상일 때만. 수치 경고·오류는 분모에 들어가고 통과가 아니다.
                    if runs.len() >= 2 {
                        format!(
                            "  (95% 구간 {})",
                            percent_range(wilson_interval(t.passed, t.runs, Z95))
                        )
                    } else {
                        String::new()
                    }
                );
            }
            let total: usize = tallies.iter().map(|t| t.runs).sum();
            let passed: usize = tallies.iter().map(|t| t.passed).sum();
            let errors: usize = tallies.iter().map(|t| t.errors).sum();
            println!("합계: {passed} / {total}");
            if errors > 0 {
                bail!("수치 경고·오류 {errors}건");
            }
            if passed != total {
                std::process::exit(3);
            }
        }
        SimCmd::Fuzz {
            seconds,
            files,
            tweaks,
        } => {
            let outcome = run_fuzz(&files.model, seconds, &tweaks.options(tweaks.seed)?)?;
            println!(
                "마구잡이 {seconds:.0}초: 최대 토크 {:.2}, 관절 범위 초과 최대 {:.1}°, 끝 높이 {:.3}, 수치 경고 {}",
                outcome.max_torque,
                outcome.worst_range_violation.to_degrees(),
                outcome.end_height,
                outcome.warnings
            );
            if !outcome.passed() {
                bail!("시뮬이 수치적으로 버티지 못했다");
            }
        }
    }
    Ok(())
}

/// 세대 한 줄. 확인 세트를 돌린 세대에는 그 결과를 `↑` 앞에 붙인다(`확인 81/100 기각`).
/// 확인을 돌리지 않은 세대의 줄은 예전과 글자 그대로 같다.
fn generation_line(r: &forge_core::sim::learn::GenerationReport) -> String {
    let confirm = r.confirm.map_or(String::new(), |c| {
        format!(
            "  확인 {}/{}{}",
            c.score.passed,
            c.score.total,
            if c.accepted { "" } else { " 기각" }
        )
    });
    format!(
        "세대 {:3}  최고 {:8.2}  중심 {:8.2}  세대평균 {:9.2}  폭 {:.2}°  통과 {:3.0}%{confirm}{}",
        r.generation,
        r.best_cost,
        r.center_cost,
        r.generation_mean,
        r.sigma,
        r.pass_rate * 100.0,
        if r.improved { "  ↑" } else { "" }
    )
}

/// 구간을 백분율로: `81.4~93.7%`.
fn percent_range((lo, hi): (f64, f64)) -> String {
    format!("{:.1}~{:.1}%", lo * 100.0, hi * 100.0)
}

/// 짝 비교 한 줄: `나아짐 6 · 나빠짐 14 · 그대로 80  p=0.12 → 구분 안 됨`.
fn paired_line(paired: &PairedCounts) -> String {
    let verdict = match paired.verdict(ALPHA) {
        PairedVerdict::Better => "나아짐",
        PairedVerdict::Worse => "나빠짐",
        PairedVerdict::Unclear => "구분 안 됨",
    };
    format!(
        "나아짐 {} · 나빠짐 {} · 그대로 {}  {} → {verdict}",
        paired.improved,
        paired.worsened,
        paired.both_passed + paired.both_failed,
        p_text(paired.p_value()),
    )
}

/// 평가 하나의 검증 줄: `  기준: 통과 89/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m`.
fn evaluation_line(name: &str, e: &forge_core::sim::learn::Evaluation) -> String {
    use forge_core::sim::learn::RunScore;
    let mean = |f: fn(&RunScore) -> f64| e.runs.iter().map(f).sum::<f64>() / e.runs.len() as f64;
    format!(
        "  {name}: 통과 {}/{}  토크한계 {:.2}초  최대기울기 {:.1}°  최대토크 {:.2} N·m",
        e.passed(),
        e.runs.len(),
        mean(|r| r.saturated_seconds),
        mean(|r| r.max_tilt_deg),
        mean(|r| r.max_torque),
    )
}

/// 검증 조건 하나의 출력 줄들. 앞의 세 줄(조건 이름, `기준:`, `학습:`)은 예전 출력과 글자 그대로 같다 —
/// 저장해 둔 출력과 견줄 수 있게 새 정보는 뒤에 줄로만 더한다.
fn validation_lines(label: &str, comparison: &Comparison) -> Vec<String> {
    let mut lines = vec![format!(" [{label}]")];
    for (name, e) in [("기준", &comparison.before), ("학습", &comparison.after)] {
        lines.push(evaluation_line(name, e));
    }
    lines.push(format!(
        "  통과율 95% 구간: 기준 {}  학습 {}",
        percent_range(comparison.before.pass_interval()),
        percent_range(comparison.after.pass_interval()),
    ));
    lines.push(format!(
        "  같은 씨앗끼리: {}",
        paired_line(&comparison.paired)
    ));
    lines
}

/// `--mirror-check` 가 쓸 짝 쪽의 과제. 쓸 수 없는 조합(검증 없음, 다리가 아닌 묶음, 짝이 없는 쪽)은 거절한다.
fn mirror_target(
    bin: &[u8],
    page: usize,
    group: forge_core::sim::learn::JointGroup,
    validate: usize,
) -> Result<forge_core::sim::learn::Task> {
    use forge_core::sim::learn::{mirror_partner_page, JointGroup, Task};
    if validate == 0 {
        bail!("--mirror-check 는 --validate 가 1 이상일 때만 쓴다");
    }
    if group != JointGroup::Legs {
        bail!("--mirror-check 는 --group legs 에만 쓴다(거울상 판정이 다리만 본다)");
    }
    let Some(partner) = mirror_partner_page(page) else {
        bail!("--mirror-check: 쪽 {page} 에는 거울 짝이 없다(짝이 있는 쪽: 12↔13, 70↔71)");
    };
    Task::for_official_page(bin, partner, group)
        .with_context(|| format!("--mirror-check: 짝 쪽 {partner}"))
}

/// 거울 잔차 한 줄: `거울 짝 71: 다리 잔차 최대 6 눈금(0.53°), RMS 0.48° — 정확한 거울상`.
fn mirror_residual_line(page: usize, residual: &forge_core::sim::learn::MirrorResidual) -> String {
    use forge_core::sim::learn::{MIRROR_EXACT_MAX_RAW, RAW_PER_DEG};
    let size = format!(
        "다리 잔차 최대 {} 눈금({:.2}°), RMS {:.2}°",
        residual.max_raw,
        f64::from(residual.max_raw) / RAW_PER_DEG,
        residual.rms_deg
    );
    if residual.is_exact() {
        return format!("거울 짝 {page}: {size} — 정확한 거울상");
    }
    // 잔차는 작은데 다른 조건(시간·게인·무효 표시·맥락)에서 떨어진 경우는 그 이유를 적는다.
    let mut reasons = Vec::new();
    if residual.cells == 0 || !residual.timing_equal {
        reasons.push("시간·스텝 수가 다르다");
    }
    if !residual.slopes_mirrored {
        reasons.push("게인이 짝끼리 다르다");
    }
    if residual.invalid_mismatch != 0 {
        reasons.push("쓰는 관절이 짝끼리 다르다");
    }
    if !residual.context_symmetric {
        reasons.push("앞의 동작이 좌우 대칭이 아니다");
    }
    if residual.max_raw > MIRROR_EXACT_MAX_RAW {
        reasons.push("다리 자세가 다르다");
    }
    format!(
        "거울 짝 {page}: {size} — 거울상이 아니라 옮기지 않는다({})",
        reasons.join(", ")
    )
}

/// 학습한 보정을 짝 쪽으로 옮길지.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum MirrorGate {
    /// 옮겨서 짝 쪽에서 잰다.
    Move,
    /// 두 쪽이 거울상이 아니다 — 잔차 줄로 끝이다.
    NotMirror,
    /// 거울상이지만 자기 쪽 검증에서 나빠진 보정이다.
    OwnWorse,
}

/// 옮기는 관문: 정확한 거울상이고 자기 쪽 판정이 `나빠짐` 이 아닐 때만 옮긴다(구분 안 됨은 옮겨서 잰다).
/// 거울상이 아니면 자기 쪽 판정과 무관하게 옮기지 않는다.
fn mirror_gate(
    residual: &forge_core::sim::learn::MirrorResidual,
    own: PairedVerdict,
) -> MirrorGate {
    if !residual.is_exact() {
        MirrorGate::NotMirror
    } else if own == PairedVerdict::Worse {
        MirrorGate::OwnWorse
    } else {
        MirrorGate::Move
    }
}

/// [`MirrorGate::OwnWorse`] 일 때 잔차 줄 아래에 찍는 한 줄.
const MIRROR_OWN_WORSE_LINE: &str = " 자기 쪽 검증에서 나빠진 보정이라 옮기지 않는다";

/// 거울 전이 검증의 출력 줄들: 짝 쪽의 원본(`기준`)과 옮긴 보정을 넣은 동작(`전이`).
fn mirror_validation_lines(label: &str, comparison: &Comparison) -> Vec<String> {
    vec![
        format!(" [{label}]"),
        evaluation_line("기준", &comparison.before),
        evaluation_line("전이", &comparison.after),
        format!(
            "  통과율 95% 구간: 기준 {}  전이 {}",
            percent_range(comparison.before.pass_interval()),
            percent_range(comparison.after.pass_interval()),
        ),
        format!("  같은 씨앗끼리: {}", paired_line(&comparison.paired)),
    ]
}

/// 시간 배율을 고른 학습의 거울 전이 검증 줄들. 자기 쪽([`timed_validation_lines`])과 같은 틀이다:
/// 짝 쪽의 원본(`기준`), 배율만 넣은 것(`시간만`), 배율과 옮긴 보정을 넣은 것(`시간+전이`).
/// `whole` 은 기준 대 시간+전이, `timed` 는 시간만 대 시간+전이다.
fn mirror_timed_validation_lines(
    label: &str,
    whole: &Comparison,
    timed: &Comparison,
) -> Vec<String> {
    timed_lines(label, whole, timed, "시간+전이")
}

/// 배율(%)을 `×0.70` 꼴로.
fn scale_text(pct: u32) -> String {
    format!("×{}.{:02}", pct / 100, pct % 100)
}

/// 시간 배율 훑기의 출력 줄들: 머리말, 배율마다 한 줄, 결정 한 줄.
/// `before` · `after` 는 대상 쪽의 스텝별 `time` 바이트(원본과 고른 배율).
fn time_scan_lines(
    points: &[forge_core::sim::learn::ScanPoint],
    chosen: u32,
    before: &[u8],
    after: &[u8],
) -> Vec<String> {
    let total = points.iter().map(|p| p.total).max().unwrap_or(0);
    let mut lines = vec![format!(
        "시간 배율 훑기(흩은 모델 {total}벌, 원본과 같은 씨앗끼리 견준다)"
    )];
    for point in points {
        let scale = scale_text(point.pct);
        lines.push(if point.clamped {
            format!("  {scale}  잘림(time·pause 가 255 를 넘는다) — 후보에서 뺀다")
        } else if point.pct == 100 {
            format!("  {scale}  통과 {:3}/{}  (원본)", point.passed, point.total)
        } else {
            format!(
                "  {scale}  통과 {:3}/{}  나아짐 {} · 나빠짐 {}  {}",
                point.passed,
                point.total,
                point.improved,
                point.worsened,
                p_text(point.p_value)
            )
        });
    }
    let bytes = |times: &[u8]| {
        times
            .iter()
            .map(u8::to_string)
            .collect::<Vec<_>>()
            .join(",")
    };
    lines.push(if chosen == 100 {
        "  → 그대로(원본보다 유의하게 많이 서는 배율이 없다)".to_string()
    } else {
        format!(
            "  → {} 채택 (time {} → {})",
            scale_text(chosen),
            bytes(before),
            bytes(after)
        )
    });
    lines
}

/// `--time-scale` · `--time-range` 를 설정으로 바꾼다. 잘못된 값은 학습을 돌리기 전에 인자 이름으로 알린다.
fn time_config(mode: &str, range: &str) -> Result<forge_core::sim::learn::TimeConfig> {
    use forge_core::sim::learn::{TimeConfig, TimeMode};
    let mode = match mode {
        "off" => TimeMode::Off,
        "page" => TimeMode::Page,
        other => bail!("--time-scale 은 off / page 중 하나다: {other}"),
    };
    let Some((lo, hi)) = range.split_once(',') else {
        bail!("--time-range 는 `아래,위` 다: {range}");
    };
    let config = TimeConfig {
        mode,
        min_pct: scale_pct(lo.trim())?,
        max_pct: scale_pct(hi.trim())?,
    };
    if let Err(error) = config.validate() {
        bail!("--time-range: {}", plain_reason(error));
    }
    Ok(config)
}

/// 코어 오류에서 "모델이 기대와 다르다" 머리말을 뗀 이유. 인자가 틀린 것은 인자 이름만으로 알린다.
fn plain_reason(error: forge_core::sim::SimError) -> String {
    match error {
        forge_core::sim::SimError::Model(reason) => reason,
        other => other.to_string(),
    }
}

/// `--time-scale page` 를 쓸 수 있는 쪽인지 학습을 돌리기 전에 본다. 코어도 같은 이유로 거절하지만
/// 그쪽 오류는 모델 오류의 머리말이 붙는다.
fn check_time_page(task: &forge_core::sim::learn::Task) -> Result<()> {
    forge_core::sim::learn::check_time_scale_task(task)
        .map_err(|error| anyhow::anyhow!("--time-scale page: {}", plain_reason(error)))
}

/// 배율 글자(`0.7`, `4`, `1.25`)를 정수 백분율로. 부동소수를 거치지 않는다 — 소수 둘째 자리까지만 받는다.
fn scale_pct(text: &str) -> Result<u32> {
    let (whole, fraction) = text.split_once('.').unwrap_or((text, ""));
    let digits = |part: &str| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit());
    if !digits(whole)
        || whole.len() > 2
        || fraction.len() > 2
        || !(fraction.is_empty() || digits(fraction))
    {
        bail!("--time-range 의 배율은 소수 둘째 자리까지의 수다(예: 0.7): {text}");
    }
    let whole: u32 = whole.parse()?;
    let hundredths: u32 = format!("{fraction:0<2}").parse()?;
    Ok(whole * 100 + hundredths)
}

/// 시간 배율을 고른 실행의 검증 줄들: 원본 / 시간만 / 시간 + 보정 셋과 짝 비교 둘.
/// `whole` 은 원본 대 시간 + 보정, `timed` 는 시간만 대 시간 + 보정이다(둘의 `after` 는 같은 평가).
fn timed_validation_lines(label: &str, whole: &Comparison, timed: &Comparison) -> Vec<String> {
    timed_lines(label, whole, timed, "시간+보정")
}

/// 원본 / 시간만 / 시간 + 보정 세 줄과 구간, 짝 비교 둘. `last` 는 셋째 줄의 이름이다
/// (자기 쪽은 `시간+보정`, 거울 짝 쪽은 `시간+전이`).
fn timed_lines(label: &str, whole: &Comparison, timed: &Comparison, last: &str) -> Vec<String> {
    let rows = [
        ("기준", &whole.before),
        ("시간만", &timed.before),
        (last, &timed.after),
    ];
    let mut lines = vec![format!(" [{label}]")];
    for (name, e) in rows {
        lines.push(evaluation_line(name, e));
    }
    lines.push(format!(
        "  통과율 95% 구간: 기준 {}  시간만 {}  {last} {}",
        percent_range(whole.before.pass_interval()),
        percent_range(timed.before.pass_interval()),
        percent_range(timed.after.pass_interval()),
    ));
    lines.push(format!(
        "  같은 씨앗끼리(기준 → {last}): {}",
        paired_line(&whole.paired)
    ));
    lines.push(format!(
        "  같은 씨앗끼리(시간만 → {last}): {}",
        paired_line(&timed.paired)
    ));
    lines
}

/// `--confirm` 의 개수를 본다. 코어도 같은 한계로 거절하지만 그쪽 오류는 모델 오류의 머리말이 붙는다 —
/// 인자가 틀린 것은 인자 이름으로 알린다.
fn check_confirm(count: usize) -> Result<()> {
    use forge_core::sim::learn::MAX_CONFIRM_SEEDS;
    if count > MAX_CONFIRM_SEEDS {
        bail!("--confirm 은 {MAX_CONFIRM_SEEDS} 이하로 준다: {count}");
    }
    Ok(())
}

/// `forge sim learn` 의 검증 인자 셋(`--validate-seeds`, `--validate-first-seed`, `--validate`)을 검증 씨앗
/// 목록으로 바꾼다. 검증은 학습을 다 돌린 뒤에야 쓰이므로 잘못된 값(모르는 방식, 상한을 넘는 수, 다른 세트와
/// 겹치는 번호)은 여기서 — 학습을 돌리기 전에 — 거절한다. `count` 가 0 이면 검증을 하지 않는다(빈 목록).
fn validation_seeds(scheme: &str, first: u64, count: usize) -> Result<Vec<u64>> {
    use forge_core::sim::learn::{check_validation_seeds, seed_list, SeedScheme, MAX_EVAL_SEEDS};
    let scheme = match scheme {
        "sequential" => SeedScheme::Sequential,
        "scattered" => SeedScheme::Scattered,
        other => bail!("--validate-seeds 는 sequential / scattered 중 하나다: {other}"),
    };
    if count == 0 {
        return Ok(Vec::new());
    }
    if count > MAX_EVAL_SEEDS {
        bail!("--validate 는 {MAX_EVAL_SEEDS} 이하로 준다: {count}");
    }
    if let Err(reason) = check_validation_seeds(scheme, first, count) {
        bail!("--validate-first-seed: {reason}");
    }
    Ok(seed_list(scheme, first, count))
}

/// 검증 조건 하나(보정 전후를 같은 씨앗에서 굴린 비교)를 찍는다.
fn print_validation(label: &str, comparison: &Comparison) {
    for line in validation_lines(label, comparison) {
        println!("{line}");
    }
}

fn read_motions(files: &Files) -> Result<Vec<u8>> {
    std::fs::read(&files.motions)
        .with_context(|| format!("모션 파일을 읽지 못했다: {}", files.motions.display()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use forge_core::sim::learn::{seed_list, Evaluation, RunScore, SeedScheme, MAX_EVAL_SEEDS};

    #[derive(clap::Parser)]
    struct Probe {
        #[command(subcommand)]
        cmd: SimCmd,
    }

    /// 검증의 기본은 흩은 씨앗 100벌이다(2026-12-26 에 연속 40벌에서 바꿨다). 코어·요청의 기본
    /// (`seed_scheme` = sequential)은 그대로고, 명령줄이 방식을 명시한다.
    #[test]
    fn learn_validates_on_100_scattered_models_by_default() {
        use clap::Parser;
        let SimCmd::Learn {
            validate,
            validate_first_seed,
            validate_seeds,
            ..
        } = Probe::parse_from(["forge-sim", "learn", "12"]).cmd
        else {
            panic!("learn 이 아니다");
        };
        assert_eq!(validate, 100);
        assert_eq!(validate_first_seed, SEED_VALIDATION_FIRST);
        assert_eq!(validate_seeds, "scattered");
        assert_eq!(
            forge_core::sim::learn::SeedScheme::default(),
            forge_core::sim::learn::SeedScheme::Sequential
        );
        // 읽은 기본 인자가 실제로 흩은 씨앗 100벌이 된다(학습 뒤 검증이 받는 목록 그대로).
        let seeds = validation_seeds(&validate_seeds, validate_first_seed, validate).unwrap();
        assert_eq!(
            seeds,
            seed_list(SeedScheme::Scattered, SEED_VALIDATION_FIRST, 100)
        );
        assert_ne!(
            seeds,
            seed_list(SeedScheme::Sequential, SEED_VALIDATION_FIRST, 100)
        );
    }

    /// 검증 인자의 잘못은 학습을 돌리기 전에 걸러진다.
    #[test]
    fn validation_arguments_are_checked_before_learning() {
        let first = SEED_VALIDATION_FIRST;
        assert_eq!(
            validation_seeds("sequential", first, 3).unwrap(),
            vec![first, first + 1, first + 2]
        );
        assert!(validation_seeds("scattered", first, 0).unwrap().is_empty());
        assert_eq!(
            validation_seeds("scattered", first, MAX_EVAL_SEEDS)
                .unwrap()
                .len(),
            MAX_EVAL_SEEDS
        );
        let message = |r: Result<Vec<u64>>| r.unwrap_err().to_string();
        assert!(
            message(validation_seeds("scattered", first, MAX_EVAL_SEEDS + 1))
                .starts_with("--validate 는")
        );
        assert!(message(validation_seeds("scattered", 0, 10)).starts_with("--validate-first-seed"));
        assert!(message(validation_seeds("grid", first, 10)).starts_with("--validate-seeds"));
        // 방식이 틀리면 검증을 하지 않을 때(0벌)도 알린다.
        assert!(validation_seeds("grid", first, 0).is_err());
    }

    /// 확인 세트가 너무 크면 인자 이름으로 알린다(모델 오류의 머리말 없이).
    #[test]
    fn oversized_confirmation_is_reported_as_an_argument() {
        use forge_core::sim::learn::MAX_CONFIRM_SEEDS;
        assert!(check_confirm(0).is_ok());
        assert!(check_confirm(MAX_CONFIRM_SEEDS).is_ok());
        let message = check_confirm(MAX_CONFIRM_SEEDS + 1)
            .unwrap_err()
            .to_string();
        assert_eq!(message, "--confirm 은 500 이하로 준다: 501");
    }

    /// 확인 세트는 기본으로 100벌이고 `--confirm 0` 으로 끈다.
    #[test]
    fn learn_confirms_with_100_models_by_default() {
        use clap::Parser;
        let confirm_of = |args: &[&str]| match Probe::parse_from(args).cmd {
            SimCmd::Learn { confirm, .. } => confirm,
            _ => panic!("learn 이 아니다"),
        };
        assert_eq!(confirm_of(&["forge-sim", "learn", "12"]), 100);
        assert_eq!(
            confirm_of(&["forge-sim", "learn", "12", "--confirm", "0"]),
            0
        );
    }

    #[test]
    fn generation_line_appends_the_confirmation() {
        use forge_core::sim::learn::{ConfirmReport, ConfirmScore, GenerationReport};
        let report = |improved, confirm: Option<(usize, bool)>| GenerationReport {
            generation: 7,
            generation_best: 40.0,
            generation_mean: 512.25,
            center_cost: 36.5,
            best_cost: 36.5,
            improved,
            sigma: 1.5,
            pass_rate: 0.75,
            confirm: confirm.map(|(passed, accepted)| ConfirmReport {
                score: ConfirmScore {
                    passed,
                    total: 100,
                    cost: 300.0,
                },
                accepted,
            }),
        };
        let plain =
            "세대   7  최고    36.50  중심    36.50  세대평균    512.25  폭 1.50°  통과  75%";
        assert_eq!(generation_line(&report(false, None)), plain);
        assert_eq!(generation_line(&report(true, None)), format!("{plain}  ↑"));
        assert_eq!(
            generation_line(&report(true, Some((91, true)))),
            format!("{plain}  확인 91/100  ↑")
        );
        assert_eq!(
            generation_line(&report(false, Some((81, false)))),
            format!("{plain}  확인 81/100 기각")
        );
    }

    #[test]
    fn percent_range_shows_one_decimal() {
        assert_eq!(percent_range((0.813687035, 0.937458036)), "81.4~93.7%");
        assert_eq!(percent_range((0.8388, 1.0)), "83.9~100.0%");
        assert_eq!(percent_range((0.0, 0.0601718521)), "0.0~6.0%");
    }

    #[test]
    fn paired_line_names_the_verdict() {
        let counts = |both_passed, improved, worsened, both_failed| PairedCounts {
            both_passed,
            improved,
            worsened,
            both_failed,
        };
        assert_eq!(
            paired_line(&counts(75, 6, 14, 5)),
            "나아짐 6 · 나빠짐 14 · 그대로 80  p=0.12 → 구분 안 됨"
        );
        assert_eq!(
            paired_line(&counts(70, 20, 2, 8)),
            "나아짐 20 · 나빠짐 2 · 그대로 78  p<0.001 → 나아짐"
        );
        assert_eq!(
            paired_line(&counts(70, 1, 9, 20)),
            "나아짐 1 · 나빠짐 9 · 그대로 90  p=0.021 → 나빠짐"
        );
        assert_eq!(
            paired_line(&counts(3, 0, 0, 1)),
            "나아짐 0 · 나빠짐 0 · 그대로 4  p=1 → 구분 안 됨"
        );
    }

    /// 통과 `passed` 개, 실패 `total - passed` 개인 평가.
    fn evaluation(passed: usize, total: usize) -> Evaluation {
        Evaluation {
            cost: 0.0,
            runs: (0..total)
                .map(|k| RunScore {
                    seed: 5000 + k as u64,
                    passed: k < passed,
                    cost: 0.0,
                    max_tilt_deg: 30.0,
                    saturated_seconds: 0.5,
                    max_torque: 2.4,
                })
                .collect(),
        }
    }

    #[test]
    fn validation_keeps_the_old_lines_and_adds_two() {
        let comparison = Comparison {
            before: evaluation(89, 100),
            after: evaluation(81, 100),
            paired: PairedCounts {
                both_passed: 75,
                improved: 6,
                worsened: 14,
                both_failed: 5,
            },
        };
        assert_eq!(
            validation_lines("학습 때와 같은 조건", &comparison),
            [
                " [학습 때와 같은 조건]",
                "  기준: 통과 89/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m",
                "  학습: 통과 81/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m",
                "  통과율 95% 구간: 기준 81.4~93.7%  학습 72.2~87.5%",
                "  같은 씨앗끼리: 나아짐 6 · 나빠짐 14 · 그대로 80  p=0.12 → 구분 안 됨",
            ]
        );
    }

    /// 거울 전이 검증은 기본으로 꺼져 있고, 쓸 수 없는 조합은 학습을 돌리기 전에 인자 이름으로 거절한다.
    #[test]
    fn mirror_check_is_off_by_default_and_checked_before_learning() {
        use clap::Parser;
        use forge_core::sim::learn::JointGroup;
        let flag = |args: &[&str]| match Probe::parse_from(args).cmd {
            SimCmd::Learn { mirror_check, .. } => mirror_check,
            _ => panic!("learn 이 아니다"),
        };
        assert!(!flag(&["forge-sim", "learn", "70"]));
        assert!(flag(&["forge-sim", "learn", "70", "--mirror-check"]));

        let bin = std::fs::read(std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join(
            "../../../research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
        ))
        .unwrap();
        for (page, partner) in [(70, 71), (71, 70), (12, 13), (13, 12)] {
            let task = mirror_target(&bin, page, JointGroup::Legs, 100).unwrap();
            assert_eq!(task.page, partner);
            assert_eq!(task.pages, [9, partner]);
        }
        let message = |page, group, validate| {
            mirror_target(&bin, page, group, validate)
                .unwrap_err()
                .to_string()
        };
        assert!(message(70, JointGroup::Legs, 0).contains("--validate 가 1 이상"));
        assert!(message(70, JointGroup::All, 100).contains("--group legs"));
        assert!(message(70, JointGroup::Arms, 100).contains("--group legs"));
        assert!(message(10, JointGroup::Legs, 100).contains("거울 짝이 없다"));
    }

    #[test]
    fn mirror_lines_name_the_partner_and_the_reason() {
        use forge_core::sim::learn::MirrorResidual;
        let pass = MirrorResidual {
            cells: 84,
            max_raw: 6,
            rms_deg: 0.4832,
            other_max_raw: 76,
            timing_equal: true,
            slopes_mirrored: true,
            invalid_mismatch: 0,
            context_symmetric: true,
        };
        assert_eq!(
            mirror_residual_line(71, &pass),
            "거울 짝 71: 다리 잔차 최대 6 눈금(0.53°), RMS 0.48° — 정확한 거울상"
        );
        let kick = MirrorResidual {
            max_raw: 75,
            rms_deg: 1.5149,
            other_max_raw: 300,
            ..pass.clone()
        };
        assert_eq!(
            mirror_residual_line(13, &kick),
            "거울 짝 13: 다리 잔차 최대 75 눈금(6.59°), RMS 1.51° — 거울상이 아니라 옮기지 않는다(다리 자세가 다르다)"
        );
        let broken = MirrorResidual {
            timing_equal: false,
            slopes_mirrored: false,
            invalid_mismatch: 2,
            context_symmetric: false,
            ..pass
        };
        assert!(mirror_residual_line(71, &broken).ends_with(
            "옮기지 않는다(시간·스텝 수가 다르다, 게인이 짝끼리 다르다, 쓰는 관절이 짝끼리 다르다, \
             앞의 동작이 좌우 대칭이 아니다)"
        ));

        let comparison = Comparison {
            before: evaluation(211, 300),
            after: evaluation(274, 300),
            paired: PairedCounts {
                both_passed: 205,
                improved: 69,
                worsened: 6,
                both_failed: 20,
            },
        };
        let lines = mirror_validation_lines("학습 때와 같은 조건", &comparison);
        assert_eq!(lines.len(), 5);
        assert_eq!(lines[0], " [학습 때와 같은 조건]");
        assert!(lines[1].starts_with("  기준: 통과 211/300  "));
        assert!(lines[2].starts_with("  전이: 통과 274/300  "));
        assert!(lines[3].starts_with("  통과율 95% 구간: 기준 ") && lines[3].contains("  전이 "));
        assert!(lines[4].starts_with("  같은 씨앗끼리: 나아짐 69 · 나빠짐 6 · 그대로 225  "));
        assert!(lines[4].ends_with("→ 나아짐"));
    }

    /// 옮기는 관문: 정확한 거울상이고 자기 쪽 판정이 나빠짐이 아닐 때만 옮긴다.
    #[test]
    fn mirror_gate_moves_only_exact_pairs_that_did_not_get_worse() {
        use forge_core::sim::learn::MirrorResidual;
        let exact = MirrorResidual {
            cells: 84,
            max_raw: 6,
            rms_deg: 0.4832,
            other_max_raw: 76,
            timing_equal: true,
            slopes_mirrored: true,
            invalid_mismatch: 0,
            context_symmetric: true,
        };
        assert!(exact.is_exact());
        assert_eq!(mirror_gate(&exact, PairedVerdict::Better), MirrorGate::Move);
        // 구분되지 않는 보정은 옮겨서 잰다 — 거르는 것은 짝 쪽 검증이다.
        assert_eq!(
            mirror_gate(&exact, PairedVerdict::Unclear),
            MirrorGate::Move
        );
        assert_eq!(
            mirror_gate(&exact, PairedVerdict::Worse),
            MirrorGate::OwnWorse
        );
        // 거울상이 아니면 자기 쪽 판정과 무관하게 잔차 줄로 끝이다.
        let kick = MirrorResidual {
            max_raw: 75,
            ..exact
        };
        for own in [
            PairedVerdict::Better,
            PairedVerdict::Unclear,
            PairedVerdict::Worse,
        ] {
            assert_eq!(mirror_gate(&kick, own), MirrorGate::NotMirror);
        }
        assert_eq!(
            MIRROR_OWN_WORSE_LINE,
            " 자기 쪽 검증에서 나빠진 보정이라 옮기지 않는다"
        );
    }

    /// 시간 배율을 고른 학습의 짝 쪽 검증은 자기 쪽과 같은 틀이다: 배율의 몫(`시간만`)과 옮긴 보정의 몫을 가른다.
    #[test]
    fn mirror_timed_validation_separates_time_from_moved_offsets() {
        let whole = Comparison {
            before: evaluation(24, 40),
            after: evaluation(38, 40),
            paired: PairedCounts {
                both_passed: 24,
                improved: 14,
                worsened: 0,
                both_failed: 2,
            },
        };
        let timed = Comparison {
            before: evaluation(33, 40),
            after: evaluation(38, 40),
            paired: PairedCounts {
                both_passed: 32,
                improved: 6,
                worsened: 1,
                both_failed: 1,
            },
        };
        let lines = mirror_timed_validation_lines("학습 때와 같은 조건", &whole, &timed);
        assert_eq!(lines.len(), 7);
        assert_eq!(lines[0], " [학습 때와 같은 조건]");
        assert!(lines[1].starts_with("  기준: 통과 24/40  "));
        assert!(lines[2].starts_with("  시간만: 통과 33/40  "));
        assert!(lines[3].starts_with("  시간+전이: 통과 38/40  "));
        assert!(lines[4].starts_with("  통과율 95% 구간: 기준 "));
        assert!(lines[4].contains("  시간만 ") && lines[4].contains("  시간+전이 "));
        assert!(lines[5]
            .starts_with("  같은 씨앗끼리(기준 → 시간+전이): 나아짐 14 · 나빠짐 0 · 그대로 26  "));
        assert!(lines[6]
            .starts_with("  같은 씨앗끼리(시간만 → 시간+전이): 나아짐 6 · 나빠짐 1 · 그대로 33  "));
        // 보정이라는 낱말은 짝 쪽 줄에 나오지 않는다 — 자기 쪽 줄과 헷갈리지 않게.
        assert!(lines.iter().all(|line| !line.contains("시간+보정")));
    }

    /// 시간 배율은 기본으로 꺼져 있고, 범위는 정수 백분율로 읽는다.
    #[test]
    fn time_scale_is_off_by_default() {
        use clap::Parser;
        use forge_core::sim::learn::{TimeConfig, TimeMode};
        let parsed = |args: &[&str]| match Probe::parse_from(args).cmd {
            SimCmd::Learn {
                time_scale,
                time_range,
                ..
            } => time_config(&time_scale, &time_range),
            _ => panic!("learn 이 아니다"),
        };
        assert_eq!(
            parsed(&["forge-sim", "learn", "12"]).unwrap(),
            TimeConfig::default()
        );
        assert_eq!(TimeConfig::default().mode, TimeMode::Off);
        let page = parsed(&["forge-sim", "learn", "12", "--time-scale", "page"]).unwrap();
        assert_eq!(
            (page.mode, page.min_pct, page.max_pct),
            (TimeMode::Page, 70, 400)
        );
        let narrow = parsed(&[
            "forge-sim",
            "learn",
            "12",
            "--time-scale",
            "page",
            "--time-range",
            "0.85, 1.5",
        ])
        .unwrap();
        assert_eq!((narrow.min_pct, narrow.max_pct), (85, 150));

        let message = |mode: &str, range: &str| time_config(mode, range).unwrap_err().to_string();
        assert!(message("step", "0.7,4.0").starts_with("--time-scale 은"));
        assert!(message("fast", "0.7,4.0").starts_with("--time-scale 은"));
        assert!(message("page", "0.7").starts_with("--time-range 는"));
        assert!(message("page", "0.1,4.0").starts_with("--time-range: "));
        // 인자 오류에는 코어의 모델 오류 머리말을 붙이지 않는다.
        assert_eq!(
            message("page", "0.1,4.0"),
            "--time-range: 시간 배율 범위 10 ~ 400 % 는 쓸 수 없다: 아래는 25 ~ 100, 위는 100 ~ 800"
        );
        assert!(message("page", "0.7,9").starts_with("--time-range: "));
        assert!(message("page", "1.2,4.0").starts_with("--time-range: "));
        // 범위가 틀리면 끈 채로도 알린다.
        assert!(time_config("off", "0.7,0.9").is_err());
    }

    #[test]
    fn scale_text_is_read_without_floats() {
        for (text, pct) in [
            ("0.7", 70),
            ("0.70", 70),
            ("0.07", 7),
            ("4", 400),
            ("4.0", 400),
            ("1.25", 125),
            ("0.85", 85),
            ("8.", 800),
        ] {
            assert_eq!(scale_pct(text).unwrap(), pct, "{text}");
        }
        for bad in ["", ".7", "0.705", "-1", "1e0", "x", "0,7", "123", "+1"] {
            assert!(scale_pct(bad).is_err(), "{bad}");
        }
        assert_eq!(scale_text(70), "×0.70");
        assert_eq!(scale_text(100), "×1.00");
        assert_eq!(scale_text(125), "×1.25");
        assert_eq!(scale_text(400), "×4.00");
    }

    #[test]
    fn time_scan_lines_show_the_table_and_the_decision() {
        use forge_core::sim::learn::ScanPoint;
        let point = |pct, passed, improved, worsened, p_value| ScanPoint {
            pct,
            passed,
            total: 100,
            improved,
            worsened,
            p_value,
            clamped: false,
        };
        let points = [
            point(70, 91, 27, 0, 1.5e-8),
            point(100, 64, 0, 0, 1.0),
            point(120, 56, 5, 13, 0.096),
            ScanPoint {
                pct: 300,
                passed: 0,
                total: 0,
                improved: 0,
                worsened: 0,
                p_value: 1.0,
                clamped: true,
            },
        ];
        assert_eq!(
            time_scan_lines(&points, 70, &[25, 9, 9], &[18, 6, 6]),
            [
                "시간 배율 훑기(흩은 모델 100벌, 원본과 같은 씨앗끼리 견준다)",
                "  ×0.70  통과  91/100  나아짐 27 · 나빠짐 0  p<0.001",
                "  ×1.00  통과  64/100  (원본)",
                "  ×1.20  통과  56/100  나아짐 5 · 나빠짐 13  p=0.096",
                "  ×3.00  잘림(time·pause 가 255 를 넘는다) — 후보에서 뺀다",
                "  → ×0.70 채택 (time 25,9,9 → 18,6,6)",
            ]
        );
        assert_eq!(
            time_scan_lines(&points[1..2], 100, &[25], &[25])
                .last()
                .unwrap(),
            "  → 그대로(원본보다 유의하게 많이 서는 배율이 없다)"
        );
    }

    /// 시간 배율을 고른 실행의 검증은 세 줄(원본 / 시간만 / 시간 + 보정)과 짝 비교 둘이다.
    #[test]
    fn timed_validation_separates_time_from_offsets() {
        let whole = Comparison {
            before: evaluation(63, 100),
            after: evaluation(90, 100),
            paired: PairedCounts {
                both_passed: 61,
                improved: 29,
                worsened: 2,
                both_failed: 8,
            },
        };
        let timed = Comparison {
            before: evaluation(78, 100),
            after: evaluation(90, 100),
            paired: PairedCounts {
                both_passed: 75,
                improved: 15,
                worsened: 3,
                both_failed: 7,
            },
        };
        assert_eq!(
            timed_validation_lines("학습 때와 같은 조건", &whole, &timed),
            [
                " [학습 때와 같은 조건]",
                "  기준: 통과 63/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m",
                "  시간만: 통과 78/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m",
                "  시간+보정: 통과 90/100  토크한계 0.50초  최대기울기 30.0°  최대토크 2.40 N·m",
                "  통과율 95% 구간: 기준 53.2~71.8%  시간만 68.9~85.0%  시간+보정 82.6~94.5%",
                "  같은 씨앗끼리(기준 → 시간+보정): 나아짐 29 · 나빠짐 2 · 그대로 69  p<0.001 → 나아짐",
                "  같은 씨앗끼리(시간만 → 시간+보정): 나아짐 15 · 나빠짐 3 · 그대로 82  p=0.0075 → 나아짐",
            ]
        );
    }
}
