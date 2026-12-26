//! 모델의 서보가 MX-28 의 토크-속도 직선을 내는지.
//!
//! 모델은 "고정 토크 한계 + 관절 감쇠"로 그 직선을 이미 구현한다:
//! `τ = clamp(kp·(목표 − q), ±τs) − b·ω`, `b = τs / ω0 = 2.5 / 5.76 = 0.434`.
//! 속도에 따라 토크 한계를 줄이는 코드를 그 위에 얹으면 같은 효과를 두 번 세게 된다
//! (`models/op2/README.md` 「속도-토크 직선은 이미 들어 있다」).
//!
//! 이 시험은 `op2.xml` 의 감쇠와 토크 한계를 고정한다(둘째 시험: 토크 한계 2.5, 토크 한계 ÷ 감쇠 5.76).
//! 그 둘의 기본값을 바꾸는 작업(서보 식별 등)은 이 시험의 기준값을 근거와 함께 같이 고쳐야 한다.
//! 첫째 시험은 이 파일에 상수로 적은 단일 관절 모델을 돌리므로 `op2.xml` 의 마른 마찰·kp·전기자를
//! 바꿔도 깨지지 않는다 — 그 값들은 여기서 고정되지 않는다.
//!
//! CI 는 `physics` 를 켜지 않으므로 이 파일(과 `forge_mj.c` 의 접근 함수)은 로컬에서만 돈다:
//! `cargo test -p forge-core --features physics --test sim_motor_curve`
#![cfg(feature = "physics")]

use forge_core::sim::engine::Engine;
use std::path::{Path, PathBuf};

/// `op2.xml` 의 기본 클래스와 같은 값.
const STALL_TORQUE: f64 = 2.5;
const DAMPING: f64 = 0.434;
const NO_LOAD_SPEED: f64 = 5.76;

/// 관절 하나, 중력 없음. 액추에이터 0 은 `op2.xml` 과 같은 위치 서보, 1 은 부하를 거는 모터.
fn single_joint(friction: f64) -> PathBuf {
    let xml = format!(
        r#"<mujoco><option timestep="0.002" gravity="0 0 0"/><worldbody><body>
<joint name="j" type="hinge" axis="0 0 1" damping="{DAMPING}" armature="0.0134" frictionloss="{friction}"/>
<geom type="capsule" fromto="0 0 0 0.1 0 0" size="0.01" mass="0.05"/></body></worldbody>
<actuator><position joint="j" kp="21.1" forcerange="-{STALL_TORQUE} {STALL_TORQUE}"/><motor joint="j"/></actuator></mujoco>"#
    );
    let path = std::env::temp_dir().join(format!(
        "forge-motor-curve-{}-{friction}.xml",
        std::process::id()
    ));
    std::fs::write(&path, xml).expect("write model");
    path
}

/// 서보를 포화시키고 반대 방향 부하를 건 채 5초 돌린 뒤, 다음 1초의 평균 속도(rad/s).
fn steady_speed(model: &Path, load: f64) -> f64 {
    let mut engine = Engine::load(model).unwrap();
    engine.ctrl_mut()[0] = 1.0e6;
    engine.ctrl_mut()[1] = -load;
    engine.step(2500).unwrap();
    let start = engine.qpos()[0];
    engine.step(500).unwrap();
    assert!(
        (engine.actuator_force()[0] - STALL_TORQUE).abs() < 1e-9,
        "서보는 토크 한계에서 포화돼 있다"
    );
    engine.qpos()[0] - start
}

/// 포화된 서보의 정상 상태 속도는 `(τs − 부하 − 마른 마찰) / b` 다.
#[test]
fn single_joint_follows_the_mx28_speed_torque_line() {
    let model = single_joint(0.03);
    // 기준값은 C 로 따로 잰 값이다(같은 모델, MuJoCo 4.2.0).
    for (load, expected) in [(0.0, 5.691244), (1.0, 3.387097), (2.0, 1.082949)] {
        let speed = steady_speed(&model, load);
        assert!(
            (speed - expected).abs() < 1e-4,
            "부하 {load} N·m: {speed} rad/s"
        );
        let line = (STALL_TORQUE - load - 0.03) / DAMPING;
        assert!((speed - line).abs() < 1e-4, "직선에서 벗어났다: {speed}");
    }

    let engine = Engine::load(&model).unwrap();
    // 접근 함수는 마찰을 뺀 가로 절편 2.5 / 0.434 = 5.7604 를 준다(위의 실제 속도 5.6912 와 다르다).
    let intercept = engine.actuator_no_load_speed(0).expect("위치 서보");
    assert!((intercept - STALL_TORQUE / DAMPING).abs() < 1e-3);
    // 토크 한계가 없는 모터에는 직선이 없다.
    assert_eq!(engine.actuator_no_load_speed(1), None);

    // 학습은 관절 마찰을 0.03 ~ 0.4 N·m 에서 뽑는다. 마찰은 직선을 아래로만 민다:
    // 상한 0.4 에서 무부하 속도는 (2.5 − 0.4) / 0.434 = 4.84 rad/s 로 사양(5.76)의 84 % 다.
    let stiff = single_joint(0.4);
    let speed = steady_speed(&stiff, 0.0);
    assert!((speed - 4.8387).abs() < 1e-3, "마찰 0.4: {speed} rad/s");
    assert_eq!(
        Engine::load(&stiff).unwrap().actuator_no_load_speed(0),
        Some(intercept),
        "가로 절편은 마찰과 무관하다"
    );

    for path in [model, stiff] {
        let _ = std::fs::remove_file(path);
    }
}

/// OP2 모델의 서보 20개가 모두 사양 직선 위에 있다(토크 한계 ÷ 감쇠 = 무부하 속도).
/// 감쇠만, 또는 토크 한계만 바꾸면 깨진다 — 둘을 함께 바꾸거나 이 기준을 근거와 함께 고친다.
#[test]
fn op2_actuators_sit_on_the_spec_line() {
    let scene = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../models/op2/scene.xml");
    let engine = Engine::load(&scene).unwrap();
    assert_eq!(engine.actuator_count(), 20);
    for actuator in 0..engine.actuator_count() {
        assert_eq!(engine.actuator_force_limit(actuator), STALL_TORQUE);
        let speed = engine
            .actuator_no_load_speed(actuator)
            .expect("관절형 위치 서보");
        assert!(
            (speed - NO_LOAD_SPEED).abs() < 0.01,
            "액추에이터 {actuator}: {speed} rad/s"
        );
    }
}
