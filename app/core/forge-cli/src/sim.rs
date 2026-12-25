//! `forge sim` — 물리 시뮬레이션. `physics` 기능으로 빌드했을 때만 있다.
//! 어느 명령도 로봇에는 아무것도 보내지 않는다.

use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use clap::{Args, Subcommand};
use forge_core::sim::{
    run_fuzz, run_reference_with, run_sweep, scan_self_collision, Engine, PerturbFactors,
    Perturbation, ReferenceOptions, StartPose, SCAN_MARGIN,
};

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
        /// 학습에 쓰지 않은 흔든 모델로 전후를 비교하는 횟수.
        #[arg(long, default_value_t = 40)]
        validate: usize,
        /// 학습할 때의 관절 마른 마찰(N·m): 값 하나, `아래,위` 범위(흔든 모델마다 그 안에서 뽑는다),
        /// 또는 `model`(모델 값 0.03 그대로). 식별하지 못한 값이라 기본은 추정 범위 전체다.
        #[arg(long, value_name = "N·m[,N·m]|model")]
        joint_friction: Option<String>,
        /// 검증을 이 관절 마찰 값들에서 각각 되풀이한다(쉼표로 구분). 학습한 보정이 마찰이 달라도 통하는지 본다.
        #[arg(long, value_name = "N·m,…", value_delimiter = ',')]
        validate_frictions: Vec<f64>,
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
            joint_friction,
            validate_frictions,
            files,
        } => {
            use forge_core::sim::learn::{
                evaluate, learn_start, learn_step, JointGroup, LearnConfig, Randomization,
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
            let config = LearnConfig {
                page,
                group,
                max_offset_deg: max_offset,
                sigma_deg: sigma,
                population,
                train_seeds,
                seed,
                randomization,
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
            for _ in 0..generations {
                let r = learn_step(&files.model, &bin, &mut state)?;
                println!(
                    "세대 {:3}  최고 {:8.2}  중심 {:8.2}  세대평균 {:9.2}  폭 {:.2}°  통과 {:3.0}%{}",
                    r.generation,
                    r.best_cost,
                    r.center_cost,
                    r.generation_mean,
                    r.sigma,
                    r.pass_rate * 100.0,
                    if r.improved { "  ↑" } else { "" }
                );
            }
            if validate > 0 {
                let seeds: Vec<u64> = (0..validate as u64).map(|k| 5000 + k).collect();
                let zeros = vec![0.0; task.dims()];
                let mean =
                    |e: &forge_core::sim::learn::Evaluation,
                     f: fn(&forge_core::sim::learn::RunScore) -> f64| {
                        e.runs.iter().map(f).sum::<f64>() / e.runs.len() as f64
                    };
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
                for (name, condition) in &conditions {
                    let before = evaluate(&files.model, &bin, &task, &zeros, &seeds, condition)?;
                    let after = evaluate(
                        &files.model,
                        &bin,
                        &task,
                        &state.best_offsets,
                        &seeds,
                        condition,
                    )?;
                    println!(" [{name}]");
                    for (label, e) in [("기준", &before), ("학습", &after)] {
                        println!(
                            "  {label}: 통과 {}/{}  토크한계 {:.2}초  최대기울기 {:.1}°  최대토크 {:.2} N·m",
                            e.passed(),
                            e.runs.len(),
                            mean(e, |r| r.saturated_seconds),
                            mean(e, |r| r.max_tilt_deg),
                            mean(e, |r| r.max_torque),
                        );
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
                    "{:<18} 통과 {:3} / {}{}",
                    scenario_label(t.start, t.pages),
                    t.passed,
                    t.runs,
                    if t.errors > 0 {
                        format!("  (수치 경고·오류 {})", t.errors)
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

fn read_motions(files: &Files) -> Result<Vec<u8>> {
    std::fs::read(&files.motions)
        .with_context(|| format!("모션 파일을 읽지 못했다: {}", files.motions.display()))
}
