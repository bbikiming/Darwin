//! 궤적 최적화([`forge_core::sim::learn`])와 궤적 기록 시험. `physics` 기능에서만 컴파일된다.
#![cfg(feature = "physics")]

use std::path::PathBuf;

use forge_core::motion::action_player::ActionPlayer;
use forge_core::sim::learn::{
    apply_offsets, evaluate, learn_start, learn_step, JointGroup, LearnConfig, Randomization, Task,
};
use forge_core::sim::{
    handle_request, run_reference, run_reference_recorded, PerturbFactors, ReferenceOptions,
    StartPose,
};
use serde_json::{json, Value};

fn repo(path: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

fn model() -> PathBuf {
    repo("models/op2/scene.xml")
}

fn motions_path() -> PathBuf {
    repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
}

fn motions() -> Vec<u8> {
    std::fs::read(motions_path()).unwrap()
}

fn call(request: &Value) -> Value {
    serde_json::from_str(&handle_request(&request.to_string())).expect("응답은 JSON")
}

fn randomization() -> Randomization {
    Randomization::new(PerturbFactors::parse("fomgdt").unwrap(), 2.9)
}

fn config(seed: u64) -> LearnConfig {
    LearnConfig {
        page: 12,
        group: JointGroup::Legs,
        max_offset_deg: 6.0,
        sigma_deg: 1.5,
        population: 6,
        train_seeds: 1,
        seed,
        randomization: randomization(),
    }
}

#[test]
fn task_uses_the_context_the_page_is_played_in() {
    let bin = motions();
    let kick = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    assert_eq!(kick.start, StartPose::Stand);
    assert_eq!(kick.pages, vec![9, 12]);
    assert_eq!(kick.joints, (7..=18).collect::<Vec<_>>());
    assert_eq!(kick.dims(), kick.steps * 12);
    assert!(kick.in_reference_set);

    let getup = Task::for_official_page(&bin, 10, JointGroup::All).unwrap();
    assert_eq!(getup.start, StartPose::Prone);
    assert_eq!(getup.pages, vec![10]);

    assert!(Task::for_official_page(&bin, 0, JointGroup::Legs).is_err());
    assert!(Task::for_official_page(&bin, 255, JointGroup::Legs).is_err());
}

#[test]
fn zero_offsets_leave_the_file_untouched_and_nonzero_keep_the_checksum() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    assert_eq!(apply_offsets(&bin, &task, &zeros).unwrap(), bin);

    let mut offsets = zeros.clone();
    offsets[0] = 5.0; // 스텝 0, 관절 7
    offsets[task.joints.len() + 3] = -3.0; // 스텝 1, 관절 10
    let changed = apply_offsets(&bin, &task, &offsets).unwrap();
    assert_ne!(changed, bin);
    // 다른 쪽은 그대로다.
    assert_eq!(changed[..12 * 512], bin[..12 * 512]);
    assert_eq!(changed[13 * 512..], bin[13 * 512..]);

    let before = ActionPlayer::new(&bin).unwrap().page(12).unwrap();
    let after = ActionPlayer::new(&changed)
        .unwrap()
        .page(12)
        .expect("체크섬이 맞아야 읽힌다");
    assert_eq!(
        i32::from(after.position[0][7]) - i32::from(before.position[0][7]),
        57
    ); // 5° × 4096/360 = 56.9
    assert_eq!(
        i32::from(after.position[1][10]) - i32::from(before.position[1][10]),
        -34
    );
    assert_eq!(after.position[0][8], before.position[0][8]);
    assert_eq!(after.time, before.time);

    assert!(apply_offsets(&bin, &task, &zeros[1..]).is_err());
    let mut bad = zeros;
    bad[0] = f64::NAN;
    assert!(apply_offsets(&bin, &task, &bad).is_err());
}

#[test]
fn offsets_are_clamped_to_the_servo_range() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let huge = vec![1.0e6; task.dims()];
    let changed = apply_offsets(&bin, &task, &huge).unwrap();
    let page = ActionPlayer::new(&changed).unwrap().page(12).unwrap();
    for step in 0..task.steps {
        for id in &task.joints {
            assert!(page.position[step][*id] <= 4095);
        }
    }
}

#[test]
fn recording_does_not_change_the_outcome() {
    let bin = motions();
    let plain = run_reference(&model(), &bin, StartPose::Stand, &[9, 12]).unwrap();
    let (recorded, frames) = run_reference_recorded(
        &model(),
        &bin,
        StartPose::Stand,
        &[9, 12],
        &ReferenceOptions::default(),
        4,
    )
    .unwrap();
    assert_eq!(recorded, plain);

    // 안정화 250틱 + 쪽마다 (재생 + 188틱) 을 4틱마다 한 장.
    let ticks: u64 = 250 + plain.pages.iter().map(|p| p.play_ticks + 188).sum::<u64>();
    assert_eq!(frames.len() as u64, ticks.div_ceil(4));
    assert_eq!(frames[0].page, 0);
    assert_eq!(frames.last().unwrap().page, 12);
    for pair in frames.windows(2) {
        assert!((pair[1].time - pair[0].time - 0.032).abs() < 1e-9);
    }
    let last = frames.last().unwrap();
    assert!(last.position[2] > 0.2, "끝에 서 있다");
    assert!(last.rotation[8] > 0.9, "몸통이 위를 본다");
    for f in &frames {
        assert!(f
            .joints
            .iter()
            .all(|q| q.is_finite() && (0.0..=4095.0).contains(q)));
    }
    assert!(run_reference_recorded(
        &model(),
        &bin,
        StartPose::Stand,
        &[9, 12],
        &ReferenceOptions::default(),
        0
    )
    .is_err());
}

#[test]
fn evaluation_of_the_reference_motion_passes_on_the_nominal_model() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    let e = evaluate(&model(), &bin, &task, &zeros, &[0, 7], &randomization()).unwrap();
    assert_eq!(e.runs.len(), 2);
    assert_eq!(e.runs[0].seed, 0);
    assert!(e.runs[0].passed);
    assert!(e.runs[0].cost < 1000.0);
    assert!(e.cost.is_finite());
    assert!(evaluate(&model(), &bin, &task, &zeros, &[], &randomization()).is_err());
}

#[test]
fn learning_is_deterministic_and_never_gets_worse_than_the_baseline() {
    let bin = motions();
    let run = |seed: u64| {
        let (mut state, task, baseline) = learn_start(&model(), &bin, &config(seed)).unwrap();
        assert_eq!(state.best_cost, baseline.cost);
        assert_eq!(state.best_offsets, vec![0.0; task.dims()]);
        let mut reports = Vec::new();
        for _ in 0..2 {
            reports.push(learn_step(&model(), &bin, &mut state).unwrap());
        }
        (state, reports, baseline.cost)
    };
    let (state_a, reports_a, baseline) = run(3);
    let (state_b, reports_b, _) = run(3);
    assert_eq!(state_a, state_b, "같은 씨앗이면 같은 결과");
    assert_eq!(reports_a, reports_b);

    assert_eq!(state_a.generation, 2);
    assert_eq!(reports_a[1].generation, 2);
    assert!(
        state_a.best_cost <= baseline,
        "최고 기록은 기준보다 나빠지지 않는다"
    );
    assert!(state_a.best_offsets.iter().all(|v| v.abs() <= 6.0));
    assert!(state_a.sigma > 0.0 && state_a.sigma <= 6.0);
    for r in &reports_a {
        assert!(r.generation_best <= r.generation_mean);
        assert!((0.0..=1.0).contains(&r.pass_rate));
    }

    let (state_c, _, _) = run(4);
    assert_ne!(state_c, state_a, "씨앗이 다르면 탐색도 다르다");
}

#[test]
fn bad_learning_settings_are_rejected() {
    let bin = motions();
    for bad in [
        LearnConfig {
            max_offset_deg: 0.0,
            ..config(1)
        },
        LearnConfig {
            max_offset_deg: 45.0,
            ..config(1)
        },
        LearnConfig {
            sigma_deg: 9.0,
            ..config(1)
        },
        LearnConfig {
            population: 2,
            ..config(1)
        },
        LearnConfig {
            population: 1000,
            ..config(1)
        },
        LearnConfig {
            train_seeds: 1000,
            ..config(1)
        },
        LearnConfig {
            page: 0,
            ..config(1)
        },
    ] {
        assert!(learn_start(&model(), &bin, &bad).is_err(), "{bad:?}");
    }
}

#[test]
fn requests_round_trip_the_state_through_json() {
    let start = call(&json!({
        "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
    }));
    assert_eq!(start["ok"], true, "{start}");
    assert_eq!(start["task"]["pages"], json!([9, 12]));
    assert_eq!(start["baseline"]["total"], 13); // 기준 모델 + 선별 세트 12벌
    let dims = start["task"]["dims"].as_u64().unwrap() as usize;

    let step = call(&json!({
        "kind":"learn_step","model":model(),"motions":motions_path(),"state":start["state"]
    }));
    assert_eq!(step["ok"], true, "{step}");
    assert_eq!(step["generation"], 1);
    assert_eq!(step["best_offsets_deg"].as_array().unwrap().len(), dims);
    assert!(step["best_cost"].as_f64().unwrap() <= start["best_cost"].as_f64().unwrap());

    // Rust API 로 직접 돌린 것과 같은 값이다.
    let bin = motions();
    let (mut state, _, _) = learn_start(&model(), &bin, &config(3)).unwrap();
    let direct = learn_step(&model(), &bin, &mut state).unwrap();
    assert_eq!(
        step["best_cost"].as_f64().unwrap().to_bits(),
        direct.best_cost.to_bits()
    );

    let eval = call(&json!({
        "kind":"learn_eval","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "offsets_deg":step["best_offsets_deg"],"seeds":3,"first_seed":5000
    }));
    assert_eq!(eval["ok"], true, "{eval}");
    assert_eq!(eval["total"], 3);
    assert_eq!(eval["runs"][0]["seed"], 5000);

    let traj = call(&json!({
        "kind":"trajectory","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "offsets_deg":step["best_offsets_deg"],"every_ticks":4
    }));
    assert_eq!(traj["ok"], true, "{traj}");
    let frames = traj["frames"].as_array().unwrap();
    assert!(frames.len() > 100);
    assert!(frames.iter().all(|f| f.as_array().unwrap().len() == 34));
    assert!((traj["frame_seconds"].as_f64().unwrap() - 0.032).abs() < 1e-12);
}

#[test]
fn malformed_learning_requests_fail_cleanly() {
    for request in [
        json!({"kind":"learn_step","model":model(),"motions":motions_path(),"state":"{}"}),
        json!({"kind":"learn_step","model":model(),"motions":motions_path(),"state":"not json"}),
        json!({"kind":"learn_eval","model":model(),"motions":motions_path(),"page":12,
               "offsets_deg":[1.0],"seeds":2}),
        json!({"kind":"learn_eval","model":model(),"motions":motions_path(),"page":12,
               "offsets_deg":[],"seeds":100000}),
        json!({"kind":"trajectory","model":model(),"motions":motions_path(),"page":12,"group":"tail"}),
        json!({"kind":"trajectory","model":model(),"motions":motions_path(),"page":12,"every_ticks":0}),
        json!({"kind":"learn_start","model":model(),"motions":motions_path(),"page":12,
               "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"extra":1}),
    ] {
        let v = call(&request);
        assert_eq!(v["ok"], false, "{request} → {v}");
        assert!(v["error"].as_str().is_some_and(|e| !e.is_empty()));
    }
}

/// 앱이 돌려준 상태를 그대로 믿지 않는다 — 크기가 틀리거나 값이 깨진 상태는 거부한다.
#[test]
fn tampered_state_is_rejected() {
    let start = call(&json!({
        "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
    }));
    let state: Value = serde_json::from_str(start["state"].as_str().unwrap()).unwrap();
    for (key, value) in [
        ("mean", json!([0.0])),
        ("population", json!(100000)),
        ("sigma", json!(-1.0)),
        ("group", json!("tail")),
        ("page", json!(0)),
    ] {
        let mut broken = state.clone();
        broken[key] = value;
        let v = call(&json!({
            "kind":"learn_step","model":model(),"motions":motions_path(),"state":broken.to_string()
        }));
        assert_eq!(v["ok"], false, "{key}: {v}");
    }
}

fn with_friction(range: Option<(f64, f64)>) -> Randomization {
    Randomization {
        joint_friction: range,
        ..randomization()
    }
}

/// 관절 마찰은 범위 안에서, 씨앗마다 다르게, 그러나 같은 씨앗이면 늘 같게 뽑힌다.
#[test]
fn joint_friction_is_drawn_inside_the_range_per_seed() {
    assert_eq!(randomization().joint_friction_for(7), None);
    let fixed = with_friction(Some((0.2, 0.2)));
    assert!((0..50).all(|s| fixed.joint_friction_for(s) == Some(0.2)));

    let range = with_friction(Some((0.03, 0.4)));
    assert_eq!(
        range.joint_friction_for(0),
        Some(0.03),
        "기준 모델은 아래 끝"
    );
    let values: Vec<f64> = (1..=400)
        .map(|s| range.joint_friction_for(s).unwrap())
        .collect();
    assert!(values.iter().all(|v| (0.03..=0.4).contains(v)));
    assert_eq!(values[4], range.joint_friction_for(5).unwrap());
    // 로그 균등: 절반쯤은 기하 평균(≈0.11) 아래에 있고, 양 끝 근처까지 퍼진다.
    let below = values
        .iter()
        .filter(|v| **v < (0.03f64 * 0.4).sqrt())
        .count();
    assert!((150..=250).contains(&below), "{below}");
    assert!(values.iter().any(|v| *v < 0.04) && values.iter().any(|v| *v > 0.3));

    // 아래가 0 이면 균등.
    let from_zero = with_friction(Some((0.0, 0.4)));
    assert!((1..=100).all(|s| (0.0..=0.4).contains(&from_zero.joint_friction_for(s).unwrap())));
}

#[test]
fn bad_joint_friction_ranges_are_rejected() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    for bad in [
        (-0.1, 0.2),
        (0.4, 0.1),
        (0.1, f64::NAN),
        (f64::INFINITY, f64::INFINITY),
        (0.1, 5.0),
    ] {
        let r = with_friction(Some(bad));
        assert!(r.validate().is_err(), "{bad:?}");
        assert!(evaluate(&model(), &bin, &task, &zeros, &[0], &r).is_err());
        let config = LearnConfig {
            randomization: r,
            ..config(1)
        };
        assert!(learn_start(&model(), &bin, &config).is_err(), "{bad:?}");
    }
    assert!(with_friction(Some((0.0, 0.0))).validate().is_ok());
}

/// 모델에 든 값(0.03)으로 고정하면 아무것도 주지 않은 것과 비트 단위로 같고, 다른 값이면 결과가 달라진다.
#[test]
fn joint_friction_reaches_the_simulation() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    let run = |r: &Randomization| evaluate(&model(), &bin, &task, &zeros, &[0, 7], r).unwrap();
    let plain = run(&randomization());
    let same = run(&with_friction(Some((0.03, 0.03))));
    assert_eq!(plain, same);
    let stiff = run(&with_friction(Some((0.4, 0.4))));
    assert_ne!(plain.runs[0].max_tilt_deg, stiff.runs[0].max_tilt_deg);
    assert_ne!(plain.runs[1].max_tilt_deg, stiff.runs[1].max_tilt_deg);
    // 범위: 기준 모델(씨앗 0)은 아래 끝이라 그대로고, 흔든 모델은 달라진다.
    let ranged = run(&with_friction(Some((0.03, 0.4))));
    assert_eq!(plain.runs[0], ranged.runs[0]);
    assert_ne!(plain.runs[1].max_tilt_deg, ranged.runs[1].max_tilt_deg);
}

/// 학습 상태가 마찰 범위를 들고 다닌다. 이 칸이 없던 때의 상태도 그대로 이어 돌 수 있다.
#[test]
fn learning_state_carries_the_joint_friction_range() {
    let start = |options: Value| {
        call(&json!({
            "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
            "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3,
            "options":options
        }))
    };
    let step = |state: &str| {
        call(&json!({
            "kind":"learn_step","model":model(),"motions":motions_path(),"state":state
        }))
    };
    let plain = start(json!({}));
    let ranged = start(json!({"joint_friction_range":[0.03, 0.4]}));
    let fixed = start(json!({"joint_friction":0.4}));
    for v in [&plain, &ranged, &fixed] {
        assert_eq!(v["ok"], true, "{v}");
    }
    let state_of =
        |v: &Value| -> Value { serde_json::from_str(v["state"].as_str().unwrap()).unwrap() };
    assert_eq!(state_of(&plain)["joint_friction"], Value::Null);
    assert_eq!(state_of(&ranged)["joint_friction"], json!([0.03, 0.4]));
    assert_eq!(state_of(&fixed)["joint_friction"], json!([0.4, 0.4]));
    // 선별 세트에 흔든 모델이 있으니 기준 비용부터 다르다.
    assert_ne!(plain["best_cost"], ranged["best_cost"]);
    assert_ne!(plain["best_cost"], fixed["best_cost"]);

    // 세대를 돌려도 범위가 남는다. 학습 모델도 그 범위에서 뽑으므로 세대 비용이 모델 값일 때와 다르다.
    let after = step(ranged["state"].as_str().unwrap());
    assert_eq!(after["ok"], true, "{after}");
    let after_plain = step(plain["state"].as_str().unwrap());
    assert_ne!(after["generation_mean"], after_plain["generation_mean"]);
    assert_eq!(state_of(&after)["joint_friction"], json!([0.03, 0.4]));

    // 옛 상태(칸 없음) = 모델 값.
    let mut old = state_of(&plain);
    old.as_object_mut().unwrap().remove("joint_friction");
    let from_old = step(&old.to_string());
    let from_new = step(plain["state"].as_str().unwrap());
    assert_eq!(from_old["ok"], true, "{from_old}");
    assert_eq!(from_old["best_cost"], from_new["best_cost"]);
    assert_eq!(from_old["state"], from_new["state"]);

    // 깨진 범위가 든 상태는 거부한다.
    let mut broken = state_of(&ranged);
    broken["joint_friction"] = json!([0.4, 0.1]);
    assert_eq!(step(&broken.to_string())["ok"], false);
}

#[test]
fn joint_friction_options_are_checked_per_request_kind() {
    // 둘 다 주면 안 된다.
    let both = call(&json!({
        "kind":"learn_eval","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "offsets_deg":[],"seeds":1,
        "options":{"joint_friction":0.1,"joint_friction_range":[0.03,0.4]}
    }));
    assert_eq!(both["ok"], false, "{both}");
    assert!(both["error"].as_str().unwrap().contains("하나만"), "{both}");
    // 범위는 학습 요청에서만.
    let motion = call(&json!({
        "kind":"motion","model":model(),"motions":motions_path(),"start":"stand","pages":[9],
        "options":{"joint_friction_range":[0.03,0.4]}
    }));
    assert_eq!(motion["ok"], false, "{motion}");
    assert!(motion["error"].as_str().unwrap().contains("joint_friction"));
    // 값 하나는 재생 요청에서도 된다.
    let single = call(&json!({
        "kind":"motion","model":model(),"motions":motions_path(),"start":"stand","pages":[9],
        "options":{"joint_friction":0.4}
    }));
    assert_eq!(single["ok"], true, "{single}");
}
