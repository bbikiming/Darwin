//! 컴파일해 둔 모델을 복사해 쓰는 것이 매번 새로 싣는 것과 같은 결과를 내는지.
#![cfg(feature = "physics")]

use forge_core::sim::engine::Engine;
use std::path::{Path, PathBuf};

fn op2() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../models/op2/scene.xml")
}

const BOX: &str = r#"<mujoco><option timestep="0.002"/><worldbody>
<geom type="plane" size="1 1 0.1"/>
<body pos="0 0 HEIGHT"><freejoint/><geom type="box" size="0.05 0.05 0.05"/>
<body pos="0 0 0.1"><joint name="j" type="hinge" axis="0 1 0"/><geom type="capsule" size="0.01 0.05"/></body>
</body></worldbody><actuator><position joint="j" kp="5"/></actuator></mujoco>"#;

/// 같은 파일을 여러 번 실어도 서로 독립이고(하나를 굴려도 다른 것은 그대로), 같은 입력에 같은 결과를 낸다.
#[test]
fn copies_are_independent_and_identical() {
    let mut first = Engine::load(&op2()).unwrap();
    let mut second = Engine::load(&op2()).unwrap();
    let rest = second.qpos().to_vec();
    first.step(200).unwrap();
    assert_ne!(first.qpos(), &rest[..], "굴린 쪽은 움직였다");
    assert_eq!(second.qpos(), &rest[..], "다른 복사본은 그대로다");
    second.step(200).unwrap();
    assert_eq!(first.qpos(), second.qpos(), "같은 스텝 수면 비트까지 같다");

    // 한쪽의 모델 값을 바꿔도(시간 간격) 그 뒤에 실은 것은 원래 값이다.
    let original = first.timestep();
    first.set_timestep(original * 2.0).unwrap();
    assert_eq!(Engine::load(&op2()).unwrap().timestep(), original);
}

/// 여러 스레드가 같은 모델을 한꺼번에 처음 실어도 모두 같은 결과를 낸다.
#[test]
fn concurrent_loads_agree() {
    let results: Vec<Vec<f64>> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..8)
            .map(|_| {
                scope.spawn(|| {
                    let mut engine = Engine::load(&op2()).unwrap();
                    engine.step(100).unwrap();
                    engine.qpos().to_vec()
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    assert!(results.windows(2).all(|pair| pair[0] == pair[1]));
}

/// 모델 파일이 바뀌면 옛 컴파일본을 쓰지 않는다.
#[test]
fn an_edited_model_is_recompiled() {
    let dir = std::env::temp_dir().join(format!("forge-engine-cache-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("box.xml");
    std::fs::write(&path, BOX.replace("HEIGHT", "0.5")).unwrap();
    let low = Engine::load(&path).unwrap().qpos()[2];
    // 길이가 달라지게 써서, 수정 시각의 해상도와 무관하게 지문이 바뀐다.
    std::fs::write(&path, BOX.replace("HEIGHT", "1.25")).unwrap();
    let high = Engine::load(&path).unwrap().qpos()[2];
    std::fs::remove_dir_all(&dir).ok();
    assert_eq!(low, 0.5);
    assert_eq!(high, 1.25);

    assert!(Engine::load(&dir.join("없는-파일.xml")).is_err());
}

/// 모델의 질량 분포가 공식 질량 특성에서 온 값인지 지킨다. 생성기를 고치다 관성을 빠뜨리거나
/// 좌우를 다르게 만들면 여기서 걸린다(근거: models/op2/README.md 「질량 특성」).
#[test]
fn model_mass_matches_the_official_mass_properties() {
    let engine = Engine::load(&op2()).unwrap();
    let total = engine.total_mass();
    assert!(
        (total - 2.9253).abs() < 5e-4,
        "총 질량 {total} kg — 공식 질량 특성의 합은 2.9253 kg 이다"
    );
}
