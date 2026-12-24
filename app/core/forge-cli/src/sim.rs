//! `forge sim` — 물리 시뮬레이션. `physics` 기능으로 빌드했을 때만 있다.
//! 어느 명령도 로봇에는 아무것도 보내지 않는다.

use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use clap::{Args, Subcommand};
use forge_core::sim::{
    run_fuzz, run_reference_with, Engine, PerturbFactors, Perturbation, ReferenceOptions,
    StartPose, SCENARIOS,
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
        SimCmd::Sweep {
            seeds,
            files,
            tweaks,
        } => {
            let bin = read_motions(&files)?;
            tweaks.options(1)?; // 잘못된 옵션은 돌리기 전에 알린다.
            let seed_list: Vec<u64> = if seeds == 0 {
                vec![tweaks.seed]
            } else {
                (1..=seeds).collect()
            };
            // (시나리오, 씨앗) 조합을 일꾼 스레드들이 나눠 돌린다. 엔진은 실행마다 따로라 서로 독립이다.
            let jobs: Vec<(usize, u64)> = (0..SCENARIOS.len())
                .flat_map(|s| seed_list.iter().map(move |seed| (s, *seed)))
                .collect();
            let next = std::sync::atomic::AtomicUsize::new(0);
            let workers = std::thread::available_parallelism().map_or(4, usize::from);
            // 결과: Some(true) 통과, Some(false) 넘어짐, None 수치 경고·오류.
            let results: Vec<(usize, Option<bool>)> = std::thread::scope(|scope| {
                let handles: Vec<_> = (0..workers)
                    .map(|_| {
                        scope.spawn(|| {
                            let mut out = Vec::new();
                            loop {
                                let k = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                                let Some(&(s, seed)) = jobs.get(k) else { break };
                                let (start, pages) = SCENARIOS[s];
                                let verdict = tweaks.options(seed).ok().and_then(|options| {
                                    run_reference_with(&files.model, &bin, start, pages, &options)
                                        .ok()
                                        .filter(|o| o.warnings == 0 && o.finite)
                                        .map(|o| o.passed())
                                });
                                out.push((s, verdict));
                            }
                            out
                        })
                    })
                    .collect();
                handles
                    .into_iter()
                    .flat_map(|h| h.join().expect("worker"))
                    .collect()
            });
            let (mut total_ok, mut total_bad) = (0usize, 0usize);
            for (s, (start, pages)) in SCENARIOS.iter().enumerate() {
                let mine: Vec<_> = results.iter().filter(|(k, _)| *k == s).collect();
                let ok = mine.iter().filter(|(_, v)| *v == Some(true)).count();
                let bad = mine.iter().filter(|(_, v)| v.is_none()).count();
                total_ok += ok;
                total_bad += bad;
                println!(
                    "{:<18} 통과 {:3} / {}{}",
                    scenario_label(*start, pages),
                    ok,
                    mine.len(),
                    if bad > 0 {
                        format!("  (수치 경고·오류 {bad})")
                    } else {
                        String::new()
                    }
                );
            }
            println!("합계: {total_ok} / {}", jobs.len());
            if total_bad > 0 {
                bail!("수치 경고·오류 {total_bad}건");
            }
            if total_ok != jobs.len() {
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
