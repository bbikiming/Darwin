//! 마크다운 동작 대본: 관절 방향 표를 물리 모델로 확인하고, 대본을 실제로 재생해 본다.
#![cfg(feature = "physics")]

use std::path::{Path, PathBuf};

use forge_core::motion::script::{Script, BASE_POSE, JOINTS};
use forge_core::sim::engine::Engine;
use forge_core::sim::request::handle_request;
use serde_json::{json, Value};

fn repo(path: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

fn model() -> PathBuf {
    repo("models/op2/scene.xml")
}

fn motions() -> PathBuf {
    repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
}

fn raw_to_rad(raw: f64) -> f64 {
    (raw - 2048.0) * std::f64::consts::TAU / 4096.0
}

/// 선 자세에서 관절 하나만 대본의 + 방향으로 `degrees` 움직인 자세를 만들고,
/// 몸통에서 본 `body` 의 위치와 회전을 돌려준다.
fn posed(engine: &mut Engine, moved: Option<(usize, f64)>, body: &str) -> ([f64; 3], [f64; 9]) {
    engine.reset().unwrap();
    for (index, base) in BASE_POSE.iter().enumerate() {
        let mut raw = f64::from(*base);
        if let Some((joint, degrees)) = moved {
            if joint == index {
                raw += f64::from(JOINTS[index].sign) * degrees * 4096.0 / 360.0;
            }
        }
        let q = engine.actuator_qpos_index(index).unwrap();
        engine.qpos_mut()[q] = raw_to_rad(raw);
    }
    engine.forward().unwrap();
    let torso = engine.body_position(1);
    let id = engine.body_id(body).unwrap();
    let p = engine.body_position(id);
    (
        [p[0] - torso[0], p[1] - torso[1], p[2] - torso[2]],
        engine.body_rotation(id),
    )
}

/// 몸 좌표: x 앞, y 왼쪽, z 위. 회전 행렬의 열 `c` = 그 몸의 축이 가리키는 방향.
fn column(rotation: &[f64; 9], c: usize) -> [f64; 3] {
    [rotation[c], rotation[3 + c], rotation[6 + c]]
}

/// 대본의 + 방향이 표에 적은 뜻대로 움직이는가. 좌우는 같은 뜻이어야 한다.
#[test]
fn plus_directions_mean_what_the_table_says() {
    let mut engine = Engine::load(&model()).unwrap();
    let base = |e: &mut Engine, body: &str| posed(e, None, body);
    let moved = |e: &mut Engine, id: usize, body: &str| posed(e, Some((id - 1, 20.0)), body);

    // 팔 앞으로: 팔꿈치가 앞(x+)으로.
    for (id, elbow) in [(1, "r_el_link"), (2, "l_el_link")] {
        let (b, _) = base(&mut engine, elbow);
        let (m, _) = moved(&mut engine, id, elbow);
        assert!(
            m[0] > b[0] + 0.01,
            "ID{id}: 팔꿈치가 앞으로 가야 한다 {b:?} → {m:?}"
        );
    }
    // 팔 옆으로: 팔꿈치가 몸 바깥(오른쪽은 y−, 왼쪽은 y+)으로.
    for (id, elbow, out) in [(3, "r_el_link", -1.0), (4, "l_el_link", 1.0)] {
        let (b, _) = base(&mut engine, elbow);
        let (m, _) = moved(&mut engine, id, elbow);
        assert!(
            (m[1] - b[1]) * out > 0.01,
            "ID{id}: 팔꿈치가 바깥으로 {b:?} → {m:?}"
        );
    }
    // 다리 돌리기: 발의 앞축이 바깥으로.
    for (id, foot, out) in [(7, "r_ank_roll_link", -1.0), (8, "l_ank_roll_link", 1.0)] {
        let (_, b) = base(&mut engine, foot);
        let (_, m) = moved(&mut engine, id, foot);
        assert!(
            (column(&m, 0)[1] - column(&b, 0)[1]) * out > 0.2,
            "ID{id}: 발끝이 바깥으로"
        );
    }
    // 다리 옆으로: 발이 바깥으로.
    for (id, foot, out) in [(9, "r_ank_roll_link", -1.0), (10, "l_ank_roll_link", 1.0)] {
        let (b, _) = base(&mut engine, foot);
        let (m, _) = moved(&mut engine, id, foot);
        assert!(
            (m[1] - b[1]) * out > 0.03,
            "ID{id}: 발이 바깥으로 {b:?} → {m:?}"
        );
    }
    // 다리 앞으로: 발이 앞으로.
    for (id, foot) in [(11, "r_ank_roll_link"), (12, "l_ank_roll_link")] {
        let (b, _) = base(&mut engine, foot);
        let (m, _) = moved(&mut engine, id, foot);
        assert!(m[0] > b[0] + 0.03, "ID{id}: 발이 앞으로 {b:?} → {m:?}");
    }
    // 무릎: 굽히면 발이 뒤로.
    for (id, foot) in [(13, "r_ank_roll_link"), (14, "l_ank_roll_link")] {
        let (b, _) = base(&mut engine, foot);
        let (m, _) = moved(&mut engine, id, foot);
        assert!(m[0] < b[0] - 0.02, "ID{id}: 발이 뒤로 {b:?} → {m:?}");
    }
    // 발목 위로: 발의 앞축이 위를 향한다.
    for (id, foot) in [(15, "r_ank_roll_link"), (16, "l_ank_roll_link")] {
        let (_, b) = base(&mut engine, foot);
        let (_, m) = moved(&mut engine, id, foot);
        assert!(
            column(&m, 0)[2] > column(&b, 0)[2] + 0.2,
            "ID{id}: 발끝이 위로"
        );
    }
    // 발목 기울이기: 안쪽 날이 들린다 = 발의 윗축이 바깥으로 눕는다.
    for (id, foot, out) in [(17, "r_ank_roll_link", -1.0), (18, "l_ank_roll_link", 1.0)] {
        let (_, b) = base(&mut engine, foot);
        let (_, m) = moved(&mut engine, id, foot);
        assert!(
            (column(&m, 2)[1] - column(&b, 2)[1]) * out > 0.2,
            "ID{id}: 안쪽 날이 들림"
        );
    }
    // 고개: 돌리면 왼쪽(y+), 들면 위(z+).
    let (_, b) = base(&mut engine, "head_tilt_link");
    let (_, turned) = moved(&mut engine, 19, "head_tilt_link");
    assert!(column(&turned, 0)[1] > column(&b, 0)[1] + 0.2);
    let (_, raised) = moved(&mut engine, 20, "head_tilt_link");
    assert!(column(&raised, 0)[2] > column(&b, 0)[2] + 0.2);
}

/// 팔꿈치는 끝 링크라 위치로는 방향을 볼 수 없다. 공식 `walkready`(9번)가 `init` 보다 팔을
/// 더 굽힌 자세라는 사실로 확인한다: 그 차이가 대본의 + 방향이어야 한다.
#[test]
fn elbow_bend_matches_the_official_walk_ready_pose() {
    let bin = std::fs::read(motions()).unwrap();
    let page = &bin[9 * 512..10 * 512];
    for id in [5usize, 6] {
        let raw = u16::from_le_bytes([page[64 + 2 * id], page[64 + 2 * id + 1]]);
        let bend = (f64::from(raw) - f64::from(BASE_POSE[id - 1])) * f64::from(JOINTS[id - 1].sign);
        assert!(
            bend > 100.0,
            "ID{id}: walkready 는 init 보다 굽힌 자세여야 한다({bend})"
        );
    }
}

/// 선 자세 표는 공식 `init`(1번)의 마지막 스텝과 같다.
#[test]
fn base_pose_is_the_official_init_page() {
    let bin = std::fs::read(motions()).unwrap();
    let page = &bin[512..1024];
    let last = usize::from(page[20]) - 1;
    for id in 1..=20usize {
        let at = 64 + last * 64 + 2 * id;
        assert_eq!(
            u16::from_le_bytes([page[at], page[at + 1]]),
            BASE_POSE[id - 1],
            "ID{id}"
        );
    }
}

fn run(request: Value) -> Value {
    serde_json::from_str(&handle_request(&request.to_string())).unwrap()
}

const WAVE: &str = "# 오른손 인사\n\n## 0.8초\n- 오른팔 앞으로: 150\n- 오른 팔꿈치: 40\n\n## 1.2초\n- 오른팔 옆으로: 30\n\n## 1.6초\n- 오른팔 옆으로: 0\n\n## 2.0초\n- 오른팔 옆으로: 30\n\n## 3.0초\n- 선 자세로\n";

#[test]
fn a_wave_plays_and_stays_standing() {
    let v =
        run(json!({"kind": "script", "model": model(), "motions": motions(), "markdown": WAVE}));
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(v["passed"], true, "{v}");
    assert_eq!(v["script"]["name"], "오른손 인사");
    assert_eq!(v["script"]["keyframes"], 5);
    assert_eq!(v["script"]["pages"], 1);
    assert_eq!(v["script"]["warnings"].as_array().unwrap().len(), 0);
    let frames = v["frames"].as_array().unwrap();
    assert!(frames.len() > 100);
    assert_eq!(frames[0].as_array().unwrap().len(), 34);

    // 실제로 팔이 올라간다: 재생 중 오른 어깨(ID 1)의 실제 각도가 선 자세보다 100° 넘게 앞으로.
    let peak = frames
        .iter()
        .map(|f| f[2].as_f64().unwrap())
        .fold(f64::MIN, f64::max);
    assert!(
        (peak - f64::from(BASE_POSE[0])) * 360.0 / 4096.0 > 100.0,
        "{peak}"
    );
    // 끝나면 선 자세 근처로 돌아온다.
    let last = frames.last().unwrap();
    assert!((last[2].as_f64().unwrap() - f64::from(BASE_POSE[0])).abs() < 60.0);
    assert_eq!(
        last[1].as_f64().unwrap() as usize,
        100,
        "마지막 장은 대본의 쪽"
    );
}

#[test]
fn a_reckless_script_falls_and_says_so() {
    // 두 다리를 한꺼번에 앞으로 90° — 서 있을 수 없다. 넘어짐은 오류가 아니라 결과다.
    let text =
        "## 0.5초\n- 오른 다리 앞으로: 90\n- 왼 다리 앞으로: 90\n## 2초\n- 오른 다리 앞으로: 90\n";
    let v =
        run(json!({"kind": "script", "model": model(), "motions": motions(), "markdown": text}));
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(v["passed"], false);
    assert!(!v["script"]["warnings"].as_array().unwrap().is_empty());
}

#[test]
fn script_mistakes_come_back_as_readable_errors() {
    let v = run(
        json!({"kind": "script", "model": model(), "motions": motions(),
                       "markdown": "## 1초\n- 허리: 20\n"}),
    );
    assert_eq!(v["ok"], false);
    let message = v["error"].as_str().unwrap();
    assert!(message.contains("2번째 줄"), "{message}");
    assert!(message.contains("모르는 관절"), "{message}");

    let v = run(json!({"kind": "script", "model": model(), "motions": motions(), "markdown": ""}));
    assert_eq!(v["ok"], false);
    let v = run(
        json!({"kind": "script", "model": model(), "motions": motions(),
                       "markdown": WAVE, "every_ticks": 0}),
    );
    assert_eq!(v["ok"], false);
}

#[test]
fn template_request_returns_a_script_that_plays() {
    let v = run(json!({"kind": "script_template"}));
    assert_eq!(v["ok"], true);
    let template = v["template"].as_str().unwrap();
    assert!(template.contains("오른팔 앞으로"));
    // 안내문을 통째로 넣어도 그 안의 예시가 재생된다.
    let played = run(
        json!({"kind": "script", "model": model(), "motions": motions(), "markdown": template}),
    );
    assert_eq!(played["passed"], true, "{played}");
    assert!(Script::parse(template).is_ok());
}
