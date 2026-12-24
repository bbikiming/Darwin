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

use forge_core::sim::{run_reference, Engine, StartPose};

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

/// 메시 없이 만든 작은 모델: 자유 관절 몸통 + 경첩 20개 + 위치 액추에이터 20개.
fn tiny_model(name: &str, timestep: &str, actuator: &str) -> PathBuf {
    let mut joints = String::new();
    let mut actuators = String::new();
    for i in 0..20 {
        joints += &format!(
            r#"<body pos="0 0 {z}"><joint name="j{i}" axis="0 1 0"/><geom size="0.01"/></body>"#,
            z = 0.02 * f64::from(i + 1)
        );
        actuators += &actuator.replace("{i}", &i.to_string());
    }
    let xml = format!(
        r#"<mujoco><option timestep="{timestep}"/><worldbody><geom type="plane" size="1 1 0.1"/>
<body name="body_link" pos="0 0 0.5"><freejoint/><geom size="0.05"/>{joints}</body></worldbody>
<actuator>{actuators}</actuator></mujoco>"#
    );
    let path =
        std::env::temp_dir().join(format!("forge-sim-test-{}-{name}.xml", std::process::id()));
    std::fs::write(&path, xml).expect("write model");
    path
}

const POSITION: &str = r#"<position joint="j{i}" kp="5" ctrlrange="-1 1"/>"#;

#[test]
fn rejects_timesteps_that_do_not_divide_the_8ms_tick() {
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    // 0 은 예전에 끝나지 않는 반복을, 0.02 는 "한 스텝도 돌지 않은 결과"를 냈다.
    for dt in ["0", "0.02", "0.003", "-0.002"] {
        let model = tiny_model(&format!("dt{dt}"), dt, POSITION);
        let result = run_reference(&model, &bin, StartPose::Stand, &[9]);
        let _ = std::fs::remove_file(&model);
        assert!(result.is_err(), "timestep {dt} 는 거부해야 한다");
    }
    // 같은 모델이라도 8 ms 를 나누는 간격이면 돈다.
    let model = tiny_model("dt-ok", "0.004", POSITION);
    let result = run_reference(&model, &bin, StartPose::Stand, &[9]);
    let _ = std::fs::remove_file(&model);
    assert!(result.is_ok(), "{:?}", result.err());
}

#[test]
fn rejects_models_whose_control_and_actuator_counts_differ() {
    // PID 액추에이터는 제어 입력이 둘이라 배열 길이가 어긋난다. 싣는 단계에서 거부해야 한다.
    let pid = r#"<general joint="j{i}" gaintype="pid" biastype="affine" gainprm="0 10 1"/>"#;
    let model = tiny_model("pid", "0.002", pid);
    let result = Engine::load(&model);
    let _ = std::fs::remove_file(&model);
    assert!(result.is_err());
}

#[test]
fn engine_rejects_bad_timestep_and_handles_large_step_counts() {
    let mut engine = Engine::load(&repo("models/op2/scene.xml")).expect("model");
    assert!(engine.set_timestep(0.0).is_err());
    assert!(engine.set_timestep(f64::NAN).is_err());
    assert!(engine.set_timestep(-1.0).is_err());
    assert!(engine.set_timestep(0.001).is_ok());
    engine.step(8);
    assert!((engine.time() - 0.008).abs() < 1e-12);
    assert!(engine.has_free_root());
}
