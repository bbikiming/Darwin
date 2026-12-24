//! `forge sim` — 물리 시뮬레이션. `physics` 기능으로 빌드했을 때만 있다.

use std::path::PathBuf;

use anyhow::{bail, Context, Result};
use clap::Subcommand;
use forge_core::sim::{run_reference, Engine, StartPose};

#[derive(Subcommand, Debug)]
pub enum SimCmd {
    /// 모션 페이지를 OP2 모델에서 재생하고 서서 끝나는지 판정한다. 로봇에는 아무것도 보내지 않는다.
    ///
    /// 예: `forge sim motion --start stand 9 12` (walkready 뒤 오른발 킥)
    Motion {
        /// 재생할 페이지 번호들(차례로).
        #[arg(required = true)]
        pages: Vec<usize>,
        /// 시작 자세: stand(직립) / prone(엎드림) / supine(누움).
        #[arg(long, default_value = "stand")]
        start: String,
        /// 장면 파일.
        #[arg(long, default_value = "models/op2/scene.xml")]
        model: PathBuf,
        /// 모션 파일(motion_4096.bin).
        #[arg(
            long,
            default_value = "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
        )]
        motions: PathBuf,
    },
    /// 링크된 MuJoCo 의 버전을 찍는다.
    Version,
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
            model,
            motions,
        } => {
            let Some(start_pose) = StartPose::parse(&start) else {
                bail!("--start 는 stand / prone / supine 중 하나여야 한다: {start}");
            };
            let bin = std::fs::read(&motions)
                .with_context(|| format!("모션 파일을 읽지 못했다: {}", motions.display()))?;
            let outcome = run_reference(&model, &bin, start_pose, &pages)?;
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
    }
    Ok(())
}
