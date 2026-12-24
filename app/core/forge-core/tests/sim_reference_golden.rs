//! Rust 시뮬 실행([`forge_core::sim::run_reference`])을 C 기준값과 대조한다.
//!
//! 기준값(`tests/data/op2_reference_golden.txt`)은 `scripts/sim/motiontest.c --golden` 이
//! 같은 모델·같은 MuJoCo 로 낸 것이다. 22개 시나리오의 모든 지표가 **비트 단위로** 같아야 한다 —
//! 계산 순서가 같으면 부동소수 결과도 같다. 다르면 이식이 어긋난 것이다.
//!
//! `physics` 기능(Apple Silicon 전용)에서만 컴파일된다:
//! `cargo test -p forge-core --features physics --test sim_reference_golden`
#![cfg(feature = "physics")]

use std::path::PathBuf;

use forge_core::sim::{run_reference, StartPose};

const GOLDEN: &str = include_str!("data/op2_reference_golden.txt");

fn repo(path: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

struct Gold {
    page: usize,
    ticks: u64,
    hash: u64,
    numbers: Vec<f64>,
    clipped: u64,
    joint: usize,
}

fn scenarios() -> Vec<(StartPose, Vec<usize>, Vec<Gold>)> {
    let mut out: Vec<(StartPose, Vec<usize>, Vec<Gold>)> = Vec::new();
    for line in GOLDEN.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        match f.first().copied() {
            Some("SCENARIO") => {
                let start = StartPose::parse(f[1]).expect("start pose");
                let pages = f[2..].iter().map(|p| p.parse().expect("page")).collect();
                out.push((start, pages, Vec::new()));
            }
            Some("GOLD") => {
                // GOLD page ticks hash tilt z maxTilt minZ maxTau satTime clipped drift dyaw maxErr joint
                let num = |i: usize| f[i].parse::<f64>().expect("number");
                out.last_mut().expect("GOLD after SCENARIO").2.push(Gold {
                    page: f[1].parse().expect("page"),
                    ticks: f[2].parse().expect("ticks"),
                    hash: u64::from_str_radix(f[3], 16).expect("hash"),
                    numbers: vec![
                        num(4),
                        num(5),
                        num(6),
                        num(7),
                        num(8),
                        num(9),
                        num(11),
                        num(12),
                        num(13),
                    ],
                    clipped: f[10].parse().expect("clipped"),
                    joint: f[14].parse().expect("joint"),
                });
            }
            _ => {}
        }
    }
    out
}

#[test]
fn reference_motions_match_c_tool_bit_for_bit() {
    let model = repo("models/op2/scene.xml");
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    let all = scenarios();
    assert_eq!(all.len(), 22);

    for (start, pages, gold) in &all {
        let outcome = run_reference(&model, &bin, *start, pages).expect("scenario runs");
        assert_eq!(outcome.warnings, 0, "{start:?} {pages:?}: 수치 경고");
        assert!(outcome.finite);
        assert!(outcome.passed(), "{start:?} {pages:?}: 서서 끝나야 한다");
        assert_eq!(outcome.pages.len(), gold.len());
        for (got, want) in outcome.pages.iter().zip(gold) {
            let label = format!("{start:?} {pages:?} page {}", want.page);
            assert_eq!(got.page, want.page, "{label}");
            assert_eq!(got.play_ticks, want.ticks, "{label}: 틱 수");
            assert_eq!(got.target_hash, want.hash, "{label}: 목표값 해시");
            assert_eq!(got.clipped_ticks, want.clipped, "{label}: 잘린 틱");
            assert_eq!(
                got.max_tracking_joint, want.joint,
                "{label}: 추종 오차 관절"
            );
            let numbers = [
                ("끝 기울기", got.end_tilt_deg),
                ("끝 높이", got.end_height),
                ("최대 기울기", got.max_tilt_deg),
                ("최저 높이", got.min_height),
                ("최대 토크", got.max_torque),
                ("포화 시간", got.saturated_seconds),
                ("이동", got.drift),
                ("회전", got.yaw_change_deg),
                ("추종 오차", got.max_tracking_error),
            ];
            for ((name, value), expected) in numbers.iter().zip(&want.numbers) {
                assert_eq!(
                    value.to_bits(),
                    expected.to_bits(),
                    "{label}: {name} {value:e} != {expected:e}"
                );
            }
        }
    }
}

#[test]
fn rejects_missing_model_and_bad_motion_file() {
    let bin = vec![0u8; 131_072];
    assert!(run_reference(
        &repo("models/op2/does-not-exist.xml"),
        &bin,
        StartPose::Stand,
        &[1]
    )
    .is_err());
    // 빈 모션 파일: 페이지 1 의 체크섬이 틀려 재생할 수 없다.
    assert!(run_reference(&repo("models/op2/scene.xml"), &bin, StartPose::Stand, &[1]).is_err());
    assert!(run_reference(
        &repo("models/op2/scene.xml"),
        &bin[..100],
        StartPose::Stand,
        &[1]
    )
    .is_err());
}
