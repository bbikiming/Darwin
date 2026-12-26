//! 궤적 최적화([`forge_core::sim::learn`])와 궤적 기록 시험. `physics` 기능에서만 컴파일된다.
#![cfg(feature = "physics")]

use std::path::PathBuf;

use forge_core::motion::action_player::ActionPlayer;
use forge_core::sim::learn::{
    apply_offsets, apply_time_scale, check_validation_seeds, choose_time_pct, compare,
    confirm_beats, confirm_seed_list, decide, evaluate, learn_start, learn_step, mirror_joint,
    mirror_offset_sign, mirror_offsets, mirror_partner_page, mirror_residual, pair_evaluations,
    scan_page_scale_on, scattered, seed_list, step_times, time_scale_pages, time_scan_seed_list,
    ConfirmScore, JointGroup, LearnConfig, LearnState, Randomization, SeedScheme, Task, TimeConfig,
    TimeMode, ESTIMATED_JOINT_FRICTION, MAX_CONFIRM_SEEDS, MIRROR_EXACT_MAX_RAW, MIRROR_PAGE_PAIRS,
    SEED_CONFIRM_DOMAIN, SEED_REFERENCE, SEED_SELECTION_FIRST, SEED_TIME_SCAN_DOMAIN,
    SEED_TRAINING_FIRST, SEED_VALIDATION_FIRST, SELECTION_SEEDS, TIME_SCAN_GRID, TIME_SCAN_SEEDS,
};
use forge_core::sim::{
    handle_request, run_reference, run_reference_recorded, PerturbFactors, ReferenceOptions,
    StartPose,
};
use forge_core::stats::{PairedCounts, PairedVerdict, ALPHA};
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
        max_offset_deg: 6.0,
        sigma_deg: 1.5,
        population: 6,
        train_seeds: 1,
        seed,
        randomization: randomization(),
        ..LearnConfig::new(12, JointGroup::Legs)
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
               "offsets_deg":[],"seeds":2,"seed_scheme":"shuffled"}),
        json!({"kind":"learn_compare","model":model(),"motions":motions_path(),"page":12,
               "offsets_deg":[1.0],"seeds":2}),
        json!({"kind":"learn_compare","model":model(),"motions":motions_path(),"page":12,
               "offsets_deg":[],"seeds":2,"with_reference":true}),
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

/// 씨앗 수·첫 씨앗이 틀리면 바로 그 이유로 거절한다. 보정값은 길이를 맞춰 보낸다 — 비워 두면 보정값
/// 길이 검사에서도 떨어져 씨앗 검사가 없어져도 이 시험이 통과한다.
#[test]
fn bad_evaluation_seeds_are_rejected_for_that_reason() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    for kind in ["learn_eval", "learn_compare"] {
        // 씨앗만 멀쩡하면 같은 보정값이 받아들여진다 — 아래 거절이 보정값 때문이 아님을 고정한다.
        let good = call(
            &json!({"kind":kind,"model":model(),"motions":motions_path(),"page":12,
                                "group":"legs","offsets_deg":zeros,"seeds":1}),
        );
        assert_eq!(good["ok"], true, "{kind}: {good}");
        for (seeds, first_seed) in [(0, 5000), (501, 5000), (100_000, 5000), (2, 0)] {
            let v = call(
                &json!({"kind":kind,"model":model(),"motions":motions_path(),"page":12,
                                 "group":"legs","offsets_deg":zeros,"seeds":seeds,
                                 "first_seed":first_seed}),
            );
            assert_eq!(
                v["ok"], false,
                "{kind} seeds={seeds} first_seed={first_seed} → {v}"
            );
            let error = v["error"].as_str().unwrap();
            assert!(
                error.contains("first_seed"),
                "{kind} seeds={seeds}: {error}"
            );
        }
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

/// `LearnConfig::new` 는 `forge sim learn` 의 기본값이다(관절 마찰만 부르는 쪽이 준다).
#[test]
fn default_learning_settings_match_the_cli() {
    let c = LearnConfig::new(70, JointGroup::All);
    assert_eq!((c.page, c.group), (70, JointGroup::All));
    assert_eq!((c.max_offset_deg, c.sigma_deg), (8.0, 2.0));
    assert_eq!((c.population, c.train_seeds, c.seed), (12, 6, 1));
    assert_eq!(
        c.randomization,
        Randomization::new(PerturbFactors::ALL, 2.9)
    );
    assert_eq!(c.randomization, randomization());
    assert_eq!(c.randomization.joint_friction, None);
}

/// 회귀 고정값(1): 12번 · `config(3)` 의 `learn_start` 직후 상태 문자열.
///
/// 학습 기능을 더해도 그 기능을 쓰지 않는 설정에서는 이 문자열이 바이트 단위로 같아야 한다 —
/// 새 상태 칸은 기본값일 때 적지 않는다(`skip_serializing_if`). 이 값이 달라지면 앱이 들고 있던
/// 옛 상태나 이미 낸 학습 결과가 재현되지 않는다는 뜻이니, 시험이 아니라 코드를 의심한다.
#[test]
fn start_state_string_is_pinned() {
    let bin = motions();
    let (state, task, baseline) = learn_start(&model(), &bin, &config(3)).unwrap();
    assert_eq!(task.dims(), 84);
    let zeros = vec!["0.0"; 84].join(",");
    let ones = vec!["1.0"; 84].join(",");
    let expected = format!(
        concat!(
            r#"{{"page":12,"group":"legs","max_offset_deg":6.0,"population":6,"train_seeds":1,"#,
            r#""seeds":[0,3000,3001,3002,3003,3004,3005,3006,3007,3008,3009,3010,3011],"#,
            r#""perturb":"fomgdt","perturb_offset_deg":2.9,"joint_friction":null,"#,
            r#""generation":0,"sigma":1.5,"mean":[{z}],"variance":[{o}],"path_sigma":[{z}],"#,
            r#""path_c":[{z}],"rng":15111065706836454656,"best_offsets":[{z}],"#,
            r#""best_cost":1392.0324316000856,"baseline_cost":1392.0324316000856}}"#
        ),
        z = zeros,
        o = ones
    );
    assert_eq!(serde_json::to_string(&state).unwrap(), expected);
    assert_eq!(baseline.cost.to_bits(), 0x4095_c021_35bf_d6e6);

    // 요청 경로가 돌려주는 상태도 같은 문자열이다.
    let start = call(&json!({
        "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
    }));
    assert_eq!(start["state"].as_str().unwrap(), expected);
}

/// `forge sim learn 12 --generations 2` 의 [최고, 중심, 폭] 비트값. 첫 줄은 기준 비용.
/// 글자로는 기준 1505.80, 세대 1 중심 1045.57, 세대 2 중심 1270.86.
const CLI_DEFAULT_BITS: [[u64; 3]; 3] = [
    [0x4097_8735_e897_49c0; 3],
    [
        0x4090_5648_e32c_1d80,
        0x4090_5648_e32c_1d80,
        0x3ffe_c966_9acf_bf2e,
    ],
    [
        0x4090_5648_e32c_1d80,
        0x4093_db75_993b_09d2,
        0x3ffd_c524_c5fd_94e1,
    ],
];

/// `scattered(0)`, `scattered(4000)`, `scattered(5000)`, `scattered(7000)`.
const SCATTERED_PINS: [u64; 4] = [
    10_427_329_647_735_435_559,
    16_761_044_755_422_508_481,
    5_291_305_608_851_473_682,
    1_689_759_059_741_747_341,
];

/// 회귀 고정값(2): 12번 두 세대의 비용·탐색 폭을 비트 단위로 고정한다.
#[test]
fn two_generations_are_pinned_bit_for_bit() {
    let bin = motions();
    let bits = |config: &LearnConfig| {
        let (mut state, _, baseline) = learn_start(&model(), &bin, config).unwrap();
        let mut out = vec![[baseline.cost.to_bits(); 3]];
        for _ in 0..2 {
            let r = learn_step(&model(), &bin, &mut state).unwrap();
            out.push([
                r.best_cost.to_bits(),
                r.center_cost.to_bits(),
                r.sigma.to_bits(),
            ]);
        }
        out
    };
    // [최고, 중심, 폭]. 첫 줄은 기준 비용.
    assert_eq!(
        bits(&config(3)),
        vec![
            [0x4095_c021_35bf_d6e6; 3],
            [
                0x4095_c021_35bf_d6e6,
                0x409b_2882_d91b_9cc9,
                0x3ff7_46d5_045a_6a2f
            ],
            [
                0x4095_862d_675f_288b,
                0x4095_862d_675f_288b,
                0x3ff6_b092_0cda_b231
            ],
        ]
    );
    // `forge sim learn 12 --generations 2` 와 같은 설정(기본값 + 추정 마찰 범위).
    let cli = LearnConfig {
        randomization: with_friction(Some(ESTIMATED_JOINT_FRICTION)),
        ..LearnConfig::new(12, JointGroup::Legs)
    };
    assert_eq!(bits(&cli), CLI_DEFAULT_BITS.to_vec());
}

/// 씨앗 대역은 서로 겹치지 않고, 흩은 씨앗은 연속 대역 어디와도 겹치지 않는다.
#[test]
fn seed_bands_do_not_overlap() {
    // 연속 방식은 옛 식(first + k)과 같다.
    assert_eq!(
        seed_list(SeedScheme::Sequential, SEED_VALIDATION_FIRST, 3),
        vec![5000, 5001, 5002]
    );
    assert_eq!(
        seed_list(SeedScheme::Sequential, 0, 2),
        vec![1, 1],
        "0 은 기준 모델이라 내지 않는다"
    );
    assert!(seed_list(SeedScheme::Scattered, 7, 0).is_empty());
    assert_eq!(SeedScheme::default(), SeedScheme::Sequential);
    assert_eq!(
        serde_json::to_string(&[SeedScheme::Sequential, SeedScheme::Scattered]).unwrap(),
        r#"["sequential","scattered"]"#
    );

    // 대역의 순서와 간격: 기준 0 < 선별 3000.. < 확인 4000 < 검증 5000 < 훑기 7000 < 학습 10000..
    assert_eq!(SEED_REFERENCE, 0);
    assert!(SEED_SELECTION_FIRST + SELECTION_SEEDS as u64 <= SEED_CONFIRM_DOMAIN);
    for pair in [
        SEED_CONFIRM_DOMAIN,
        SEED_VALIDATION_FIRST,
        SEED_TIME_SCAN_DOMAIN,
        SEED_TRAINING_FIRST,
    ]
    .windows(2)
    {
        assert!(pair[0] + 500 <= pair[1], "{pair:?}");
    }

    // 흩은 씨앗: 영역마다 앞 500개. 결정적이고, 영역 안팎으로 중복이 없고, 2³² 아래(연속 번호가
    // 쓰는 범위)로 떨어지는 값이 없다.
    assert_eq!(scattered(5000), scattered(5000));
    let mut all = Vec::new();
    for domain in [
        SEED_CONFIRM_DOMAIN,
        SEED_VALIDATION_FIRST,
        SEED_TIME_SCAN_DOMAIN,
    ] {
        let list = seed_list(SeedScheme::Scattered, domain, 500);
        assert_eq!(list.len(), 500);
        assert_eq!(list[3], scattered(domain + 3));
        all.extend(list);
    }
    assert!(all.iter().all(|s| *s >= 1 << 32));
    let mut unique = all.clone();
    unique.sort_unstable();
    unique.dedup();
    assert_eq!(unique.len(), all.len(), "흩은 씨앗에 중복이 있다");
}

/// 흩기 함수의 값 자체를 고정한다 — 상수나 식이 바뀌면 흩은 씨앗으로 낸 수치가 전부 달라진다.
#[test]
fn scattered_seeds_are_pinned() {
    assert_eq!(
        [
            scattered(0),
            scattered(4000),
            scattered(5000),
            scattered(7000)
        ],
        SCATTERED_PINS
    );
}

/// 짝 비교는 평가를 따로 두 번 한 것과 비트 단위로 같다 — 실행끼리 나누는 상태가 없다.
#[test]
fn compare_matches_two_evaluations_bit_for_bit() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    let offsets = vec![1.5; task.dims()];
    let seeds = seed_list(SeedScheme::Sequential, SEED_VALIDATION_FIRST, 8);
    assert_eq!(seeds, (5000..5008).collect::<Vec<u64>>());
    for r in [
        randomization(),
        Randomization {
            joint_friction: Some(ESTIMATED_JOINT_FRICTION),
            ..randomization()
        },
    ] {
        let both = compare(&model(), &bin, &task, &offsets, &seeds, &r).unwrap();
        let before = evaluate(&model(), &bin, &task, &zeros, &seeds, &r).unwrap();
        let after = evaluate(&model(), &bin, &task, &offsets, &seeds, &r).unwrap();
        assert_eq!(both.before, before);
        assert_eq!(both.after, after);
        for (a, b) in [(&both.before, &before), (&both.after, &after)] {
            assert_eq!(a.cost.to_bits(), b.cost.to_bits());
            for (x, y) in a.runs.iter().zip(&b.runs) {
                assert_eq!(x.seed, y.seed);
                assert_eq!(x.cost.to_bits(), y.cost.to_bits());
                assert_eq!(x.max_tilt_deg.to_bits(), y.max_tilt_deg.to_bits());
                assert_eq!(x.saturated_seconds.to_bits(), y.saturated_seconds.to_bits());
                assert_eq!(x.max_torque.to_bits(), y.max_torque.to_bits());
            }
        }
        let passed = |e: &forge_core::sim::learn::Evaluation| {
            e.runs.iter().map(|r| r.passed).collect::<Vec<bool>>()
        };
        assert_eq!(
            Some(both.paired),
            PairedCounts::from_pairs(&passed(&before), &passed(&after))
        );
        assert_eq!(both.paired.total(), 8);
        assert_eq!(
            both.before.passed() + both.paired.improved - both.paired.worsened,
            both.after.passed()
        );
        let (lo, hi) = both.before.pass_interval();
        let rate = both.before.passed() as f64 / 8.0;
        assert!(lo <= rate && rate <= hi);
    }
}

#[test]
fn comparing_the_reference_with_itself_finds_no_change() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    let seeds = seed_list(SeedScheme::Scattered, SEED_VALIDATION_FIRST, 4);
    let same = compare(&model(), &bin, &task, &zeros, &seeds, &randomization()).unwrap();
    assert_eq!(same.before, same.after);
    assert_eq!((same.paired.improved, same.paired.worsened), (0, 0));
    assert_eq!(same.paired.p_value(), 1.0);
    assert_eq!(same.paired.verdict(ALPHA), PairedVerdict::Unclear);
    let run_seeds: Vec<u64> = same.before.runs.iter().map(|r| r.seed).collect();
    assert_eq!(run_seeds, seeds);
}

#[test]
fn compare_rejects_what_evaluate_rejects() {
    let bin = motions();
    let task = Task::for_official_page(&bin, 12, JointGroup::Legs).unwrap();
    let zeros = vec![0.0; task.dims()];
    let r = randomization();
    let too_many = seed_list(SeedScheme::Sequential, SEED_VALIDATION_FIRST, 501);
    let broken = Randomization {
        joint_friction: Some((0.4, 0.1)),
        ..r
    };
    let one = [SEED_VALIDATION_FIRST];
    let cases: [(&[f64], &[u64], &Randomization); 4] = [
        (&zeros, &[], &r),
        (&zeros, &too_many, &r),
        (&zeros, &one, &broken),
        (&[1.0], &one, &r),
    ];
    for (offsets, seeds, randomization) in cases {
        let from_compare = compare(&model(), &bin, &task, offsets, seeds, randomization)
            .expect_err("거절해야 한다")
            .to_string();
        let from_evaluate = evaluate(&model(), &bin, &task, offsets, seeds, randomization)
            .expect_err("거절해야 한다")
            .to_string();
        assert_eq!(from_compare, from_evaluate);
    }
}

/// `learn_compare` 의 `before` / `after` 는 `learn_eval` 두 번의 응답과 칸 단위로 같다.
#[test]
fn compare_request_matches_two_eval_requests() {
    let dims = Task::for_official_page(&motions(), 12, JointGroup::Legs)
        .unwrap()
        .dims();
    let offsets = vec![1.5; dims];
    let zeros = vec![0.0; dims];
    for scheme in ["sequential", "scattered"] {
        let request = |kind: &str, offsets: &[f64]| {
            json!({
                "kind":kind,"model":model(),"motions":motions_path(),"page":12,"group":"legs",
                "offsets_deg":offsets,"seeds":3,"first_seed":5000,"seed_scheme":scheme
            })
        };
        let both = call(&request("learn_compare", &offsets));
        assert_eq!(both["ok"], true, "{both}");
        assert_eq!(both["kind"], "learn_compare");
        assert_eq!(both["task"]["page"], 12);
        for (side, sent) in [("before", &zeros), ("after", &offsets)] {
            let mut eval = call(&request("learn_eval", sent));
            assert_eq!(eval["ok"], true, "{eval}");
            let map = eval.as_object_mut().unwrap();
            for key in ["ok", "kind", "task"] {
                map.remove(key);
            }
            assert_eq!(both[side], eval, "{scheme} {side}");
            let interval = both[side]["pass_ci95"].as_array().unwrap();
            assert_eq!(interval.len(), 2);
            let rate = both[side]["passed"].as_f64().unwrap() / 3.0;
            assert!(interval[0].as_f64().unwrap() <= rate && rate <= interval[1].as_f64().unwrap());
        }
        let first = if scheme == "sequential" {
            5000
        } else {
            scattered(5000)
        };
        assert_eq!(both["before"]["runs"][0]["seed"], first);
        assert_eq!(both["after"]["runs"][0]["seed"], first);

        let paired = &both["paired"];
        assert_eq!(paired["total"], 3);
        let count = |key: &str| paired[key].as_i64().unwrap();
        assert_eq!(
            count("both_passed") + count("improved") + count("worsened") + count("both_failed"),
            3
        );
        assert_eq!(
            both["before"]["passed"].as_i64().unwrap() + count("improved") - count("worsened"),
            both["after"]["passed"].as_i64().unwrap()
        );
        // 짝 셋으로는 어느 쪽으로 몰려도 유의할 수 없다.
        assert_eq!(paired["verdict"], "unclear");
        assert_eq!(paired["alpha"], 0.05);
        let p = paired["p_value"].as_f64().unwrap();
        assert!(p > 0.05 && p <= 1.0);
        assert!(paired["p_text"].as_str().unwrap().starts_with("p="));
    }
    // 방식을 적지 않으면 연속 번호다.
    let implicit = call(&json!({
        "kind":"learn_compare","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "offsets_deg":zeros,"seeds":2
    }));
    assert_eq!(implicit["before"]["runs"][1]["seed"], 5001);
    assert_eq!(implicit["paired"]["p_text"], "p=1");
}

/// 구간은 뽑은 표본에만 붙는다: 기준 모델이 섞인 `learn_start` 의 기준 평가에는 없다.
#[test]
fn pass_interval_is_reported_only_for_sampled_runs() {
    let start = call(&json!({
        "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
        "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
    }));
    assert_eq!(start["ok"], true, "{start}");
    assert!(start["baseline"].get("pass_ci95").is_none());
    assert!(start["baseline"]["total"].as_u64().unwrap() > 0);
}

/// 검증 씨앗이 학습이 쓰는 대역과 겹치면 거절한다.
#[test]
fn validation_seeds_must_stay_clear_of_the_learning_bands() {
    use SeedScheme::{Scattered, Sequential};
    let ok = |scheme, first, count| check_validation_seeds(scheme, first, count).is_ok();
    // 기본값과 설계에서 쓴 둘째 대역.
    assert!(ok(Sequential, SEED_VALIDATION_FIRST, 500));
    assert!(ok(Scattered, SEED_VALIDATION_FIRST, 500));
    assert!(ok(Sequential, 7000, 100));
    assert!(ok(Sequential, 1, 2999));
    assert!(ok(Sequential, 3012, 100));
    assert!(ok(Sequential, 9500, 500));
    // 기준 모델.
    assert!(!ok(Sequential, 0, 10));
    assert!(!ok(Scattered, 0, 10));
    // 선별 세트 3000..3012.
    assert!(!ok(Sequential, 1, 3000));
    assert!(!ok(Sequential, 2990, 11));
    assert!(ok(Sequential, 2990, 10));
    assert!(!ok(Sequential, 3000, 1));
    assert!(!ok(Sequential, 3011, 1));
    // 학습 대역 10000 부터.
    assert!(!ok(Sequential, 9500, 501));
    assert!(!ok(Sequential, 10_000, 1));
    assert!(!ok(Sequential, 20_000, 40));
    assert!(!ok(Sequential, u64::MAX, 2));
    // 흩은 번호는 값이 아니라 번호 영역으로 가른다.
    assert!(ok(Scattered, 3000, 12));
    assert!(ok(Scattered, 20_000, 100));
    assert!(!ok(Scattered, SEED_CONFIRM_DOMAIN, 1));
    assert!(!ok(Scattered, SEED_CONFIRM_DOMAIN - 10, 11));
    assert!(ok(Scattered, SEED_CONFIRM_DOMAIN - 10, 10));
    assert!(!ok(Scattered, SEED_CONFIRM_DOMAIN + 499, 1));
    assert!(ok(Scattered, SEED_CONFIRM_DOMAIN + 500, 500));
    assert!(!ok(Scattered, SEED_TIME_SCAN_DOMAIN, 100));
    assert!(!ok(Scattered, SEED_TIME_SCAN_DOMAIN + 499, 1));
    assert!(ok(Scattered, SEED_TIME_SCAN_DOMAIN + 500, 100));
    assert!(!ok(Scattered, u64::MAX, 2));
    let message = check_validation_seeds(Sequential, 3005, 10)
        .unwrap_err()
        .to_string();
    assert!(message.contains("선별"), "{message}");
}

fn score(passed: usize, cost: f64) -> ConfirmScore {
    ConfirmScore {
        passed,
        total: 100,
        cost,
    }
}

/// 확인 세트의 승부: 통과 수가 먼저고, 같을 때만 비용을 본다.
#[test]
fn confirmation_counts_passes_before_cost() {
    // 더 많이 서면 비용이 높아도 이긴다.
    assert!(confirm_beats(score(85, 400.0), score(84, 300.0)));
    // 덜 서면 비용이 낮아도 진다 — "덜 심하게 넘어지는" 후보가 한 번 더 넘어지고 이기면 안 된다.
    assert!(!confirm_beats(score(83, 100.0), score(84, 300.0)));
    // 같이 서면 비용이 엄격히 낮아야 한다.
    assert!(confirm_beats(score(84, 299.0), score(84, 300.0)));
    assert!(!confirm_beats(score(84, 300.0), score(84, 300.0)));
    assert!(!confirm_beats(score(84, 301.0), score(84, 300.0)));
    assert!(!confirm_beats(score(84, f64::NAN), score(84, 300.0)));
}

/// 채택 결정: 선별 세트를 이긴 중심만 확인으로 가고, 확인을 껐으면 선별만으로 채택한다.
#[test]
fn decision_screens_first_and_then_confirms() {
    let old = Some(score(84, 300.0));
    // 선별을 못 이기면 확인 점수가 무엇이든 (통과 못 함, 기각)이다.
    assert_eq!(decide(900.0, 900.0, None, None), (false, false));
    assert_eq!(decide(901.0, 900.0, None, old), (false, false));
    assert_eq!(
        decide(901.0, 900.0, Some(score(100, 1.0)), old),
        (false, false)
    );
    assert_eq!(decide(f64::NAN, 900.0, None, None), (false, false));
    // 확인을 껐으면 예전 규칙: 선별을 이기면 채택.
    assert_eq!(decide(899.0, 900.0, None, None), (true, true));
    // 확인을 켰으면 지금 최고의 확인 점수까지 이겨야 한다.
    assert_eq!(
        decide(36.0, 900.0, Some(score(90, 250.0)), old),
        (true, true)
    );
    assert_eq!(
        decide(36.0, 900.0, Some(score(84, 299.0)), old),
        (true, true)
    );
    assert_eq!(
        decide(36.0, 900.0, Some(score(84, 300.0)), old),
        (true, false)
    );
    // 통과 수가 적은 후보는 비용이 낮아도 기각이다(선별 비용이 아무리 좋아도).
    assert_eq!(
        decide(36.0, 900.0, Some(score(81, 100.0)), old),
        (true, false)
    );
    // 겨룰 상대가 없는 점수는 받아들인다.
    assert_eq!(
        decide(36.0, 900.0, Some(score(0, 2000.0)), None),
        (true, true)
    );
}

/// 확인 세트의 씨앗은 번호 영역 4000 을 흩은 값이다. 기본 설정은 확인을 하지 않는다.
#[test]
fn confirmation_seeds_are_scattered_and_off_by_default() {
    assert_eq!(LearnConfig::new(12, JointGroup::Legs).confirm_seeds, 0);
    assert!(confirm_seed_list(0).is_empty());
    let seeds = confirm_seed_list(100);
    assert_eq!(
        seeds,
        seed_list(SeedScheme::Scattered, SEED_CONFIRM_DOMAIN, 100)
    );
    assert_eq!(seeds[0], SCATTERED_PINS[1]);
    assert!(!seeds.contains(&SEED_REFERENCE));
    // 앞쪽은 세트 크기와 무관하게 같다 — 크기를 바꿔도 같은 모델에서 이어 잰다.
    assert_eq!(confirm_seed_list(8), seeds[..8]);
    assert_eq!(MAX_CONFIRM_SEEDS, 500);
}

/// 확인을 켜도 탐색은 같다: 세대별 중심·세대 비용·폭과 분포 상태가 끈 실행과 비트 단위로 같고,
/// 달라질 수 있는 것은 "지금까지의 최고"뿐이다.
#[test]
fn confirmation_changes_adoption_but_not_the_search() {
    let bin = motions();
    let run = |confirm_seeds: usize| {
        let config = LearnConfig {
            confirm_seeds,
            ..config(3)
        };
        let (mut state, task, baseline) = learn_start(&model(), &bin, &config).unwrap();
        let mut trail = vec![(state.clone(), None)];
        for _ in 0..3 {
            let report = learn_step(&model(), &bin, &mut state).unwrap();
            trail.push((state.clone(), Some(report)));
        }
        (trail, task, baseline)
    };
    let (off, task, baseline_off) = run(0);
    let (on, _, baseline_on) = run(8);
    assert_eq!(baseline_off, baseline_on, "선별 세트의 기준 평가는 같다");

    // 끈 쪽: 확인 칸이 상태에도 보고에도 없다.
    for (state, report) in &off {
        assert!(state.confirm_seeds().is_empty());
        assert_eq!(state.best_confirm(), None);
        assert!(report.as_ref().is_none_or(|r| r.confirm.is_none()));
        let text = serde_json::to_string(state).unwrap();
        assert!(!text.contains("confirm"), "{text}");
    }

    // 켠 쪽의 출발점: 보정 0 을 확인 세트 8벌에서 잰 점수가 첫 "지금 최고"다.
    let start = &on[0].0;
    assert_eq!(start.confirm_seeds(), confirm_seed_list(8));
    let first = start
        .best_confirm()
        .expect("확인을 켰으면 기준 점수가 있다");
    assert_eq!(first.total, 8);
    let direct = evaluate(
        &model(),
        &bin,
        &task,
        &vec![0.0; task.dims()],
        &confirm_seed_list(8),
        &randomization(),
    )
    .unwrap();
    assert_eq!(first.passed, direct.passed());
    let mean = direct.runs.iter().map(|r| r.cost).sum::<f64>() / 8.0;
    assert_eq!(first.cost.to_bits(), mean.to_bits(), "보정 0 은 벌점이 0");

    let search = |state: &forge_core::sim::learn::LearnState| {
        let v: Value = serde_json::to_value(state).unwrap();
        [
            "generation",
            "sigma",
            "mean",
            "variance",
            "path_sigma",
            "path_c",
            "rng",
        ]
        .map(|key| v[key].to_string())
    };
    let mut confirmed = 0;
    for k in 1..=3 {
        let (state_off, report_off) = (&off[k].0, off[k].1.as_ref().unwrap());
        let (state_on, r) = (&on[k].0, on[k].1.as_ref().unwrap());
        let before = &on[k - 1].0;
        assert_eq!(search(state_off), search(state_on), "세대 {k}");
        for (a, b) in [
            (report_off.center_cost, r.center_cost),
            (report_off.generation_mean, r.generation_mean),
            (report_off.generation_best, r.generation_best),
            (report_off.sigma, r.sigma),
            (report_off.pass_rate, r.pass_rate),
        ] {
            assert_eq!(a.to_bits(), b.to_bits(), "세대 {k}");
        }

        // 확인은 선별 세트를 이긴 세대에만 돈다.
        let screened = r.center_cost < before.best_cost;
        assert_eq!(r.confirm.is_some(), screened, "세대 {k}");
        assert_eq!(r.improved, r.confirm.is_some_and(|c| c.accepted));
        let incumbent = before.best_confirm().unwrap();
        match r.confirm {
            Some(c) => {
                confirmed += 1;
                assert_eq!(c.score.total, 8);
                assert_eq!(c.accepted, confirm_beats(c.score, incumbent));
                // 잰 것은 이 세대의 중심이다(지금 최고가 아니다): 같은 중심을 확인 세트에서 직접 잰 값과
                // 통과 수·비용(평균 + 0.05 × 보정 제곱 평균)이 비트 단위로 같다.
                let center: Vec<f64> =
                    serde_json::from_value(serde_json::to_value(state_on).unwrap()["mean"].clone())
                        .unwrap();
                assert_ne!(
                    center, before.best_offsets,
                    "세대 {k}: 중심은 지금 최고와 다르다"
                );
                let direct = evaluate(
                    &model(),
                    &bin,
                    &task,
                    &center,
                    &confirm_seed_list(8),
                    &randomization(),
                )
                .unwrap();
                let mean = direct.runs.iter().map(|r| r.cost).sum::<f64>() / 8.0;
                let penalty =
                    0.05 * center.iter().map(|v| v * v).sum::<f64>() / center.len() as f64;
                assert!(penalty > 0.0, "세대 {k}: 0 이 아닌 중심이라 벌점이 있다");
                assert_ne!((mean + penalty).to_bits(), mean.to_bits(), "세대 {k}");
                assert_eq!(c.score.passed, direct.passed(), "세대 {k}");
                assert_eq!(
                    c.score.cost.to_bits(),
                    (mean + penalty).to_bits(),
                    "세대 {k}"
                );
                if c.accepted {
                    assert_eq!(state_on.best_offsets, center, "세대 {k}");
                }
            }
            None => assert!(!r.improved),
        }
        if r.improved {
            assert_eq!(state_on.best_confirm(), r.confirm.map(|c| c.score));
            assert_eq!(state_on.best_cost, r.center_cost);
        } else {
            // 기각되면 최고도, 그 선별 비용도, 확인 점수도 그대로다.
            assert_eq!(state_on.best_confirm(), Some(incumbent));
            assert_eq!(state_on.best_cost, before.best_cost);
            assert_eq!(state_on.best_offsets, before.best_offsets);
        }
        assert_eq!(r.best_cost, state_on.best_cost);
    }
    assert!(confirmed > 0, "이 설정은 세대 2 에서 선별 세트를 이긴다");

    // 켠 실행도 결정적이다.
    let (again, _, _) = run(8);
    assert_eq!(on, again);
}

#[test]
fn bad_confirmation_settings_and_states_are_rejected() {
    let bin = motions();
    let too_many = LearnConfig {
        confirm_seeds: MAX_CONFIRM_SEEDS + 1,
        ..config(3)
    };
    let message = learn_start(&model(), &bin, &too_many)
        .unwrap_err()
        .to_string();
    assert!(message.contains("확인 세트"), "{message}");

    let start = |confirm_seeds: usize| {
        call(&json!({
            "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
            "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3,
            "confirm_seeds":confirm_seeds
        }))
    };
    assert_eq!(start(MAX_CONFIRM_SEEDS + 1)["ok"], false);

    let step = |state: &Value| {
        call(&json!({
            "kind":"learn_step","model":model(),"motions":motions_path(),"state":state.to_string()
        }))
    };
    let on = start(4);
    assert_eq!(on["ok"], true, "{on}");
    let state: Value = serde_json::from_str(on["state"].as_str().unwrap()).unwrap();
    assert_eq!(state["confirm_seeds"].as_array().unwrap().len(), 4);
    assert_eq!(state["best_confirm"]["total"], 4);
    assert_eq!(step(&state)["ok"], true, "손대지 않은 상태는 돈다");
    let seeds = state["confirm_seeds"].clone();
    let mut longer = seeds.as_array().unwrap().clone();
    longer.push(json!(77));
    let mut with_reference = seeds.as_array().unwrap().clone();
    with_reference[0] = json!(0);
    // 개수는 맞지만 내용이 다른 세트: 검증 대역의 씨앗(연속·흩은 것), 겹친 값.
    let validation: Vec<u64> = (0..4).map(|k| SEED_VALIDATION_FIRST + k).collect();
    let validation_scattered = seed_list(SeedScheme::Scattered, SEED_VALIDATION_FIRST, 4);
    let mut repeated = seeds.as_array().unwrap().clone();
    repeated[3] = repeated[0].clone();
    for (what, key, value) in [
        (
            "검증 세트의 연속 번호가 들었다",
            "confirm_seeds",
            json!(validation),
        ),
        (
            "검증 세트의 흩은 번호가 들었다",
            "confirm_seeds",
            json!(validation_scattered),
        ),
        ("같은 씨앗이 두 번 들었다", "confirm_seeds", json!(repeated)),
        ("세트는 있는데 점수가 없다", "best_confirm", Value::Null),
        ("점수는 있는데 세트가 없다", "confirm_seeds", json!([])),
        (
            "점수의 전체 수가 세트와 다르다",
            "confirm_seeds",
            json!(longer),
        ),
        (
            "기준 모델이 세트에 들었다",
            "confirm_seeds",
            json!(with_reference),
        ),
        (
            "통과 수가 전체보다 많다",
            "best_confirm",
            json!({"passed":5,"total":4,"cost":1.0}),
        ),
    ] {
        let mut broken = state.clone();
        broken[key] = value;
        let v = step(&broken);
        assert_eq!(v["ok"], false, "{what}: {v}");
    }
    // 확인을 끈 상태에 점수만 끼워 넣어도 거절한다.
    let off = start(0);
    let mut broken: Value = serde_json::from_str(off["state"].as_str().unwrap()).unwrap();
    broken["best_confirm"] = json!({"passed":1,"total":1,"cost":1.0});
    assert_eq!(step(&broken)["ok"], false);
}

/// 요청·응답의 `confirm`: 끄면 `null`, 켜면 점수. `learn_step` 은 확인을 돌린 세대에만 싣는다.
#[test]
fn confirmation_travels_through_the_requests() {
    let start = |confirm: Option<usize>| {
        let mut request = json!({
            "kind":"learn_start","model":model(),"motions":motions_path(),"page":12,"group":"legs",
            "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
        });
        if let Some(n) = confirm {
            request["confirm_seeds"] = json!(n);
        }
        call(&request)
    };
    let step = |state: &Value| {
        call(&json!({
            "kind":"learn_step","model":model(),"motions":motions_path(),"state":state
        }))
    };
    // 칸을 보내지 않으면 0 과 같다: 확인 없음, 상태 문자열도 같다.
    let (absent, zero) = (start(None), start(Some(0)));
    assert_eq!(absent["ok"], true, "{absent}");
    assert!(absent.as_object().unwrap().contains_key("confirm"));
    assert_eq!(absent["confirm"], Value::Null);
    assert_eq!(absent["state"], zero["state"]);
    let first = step(&absent["state"]);
    assert!(first.as_object().unwrap().contains_key("confirm"));
    assert_eq!(first["confirm"], Value::Null);

    let on = start(Some(8));
    assert_eq!(on["ok"], true, "{on}");
    assert_eq!(on["confirm"]["total"], 8);
    assert!(on["confirm"]["passed"].as_u64().unwrap() <= 8);
    assert!(on["confirm"]["cost"].as_f64().unwrap().is_finite());
    assert!(on["confirm"].get("accepted").is_none());
    assert_eq!(on["baseline"], absent["baseline"]);
    // 세대 1 의 중심은 선별 세트를 못 이기고(확인 없음), 세대 2 의 중심은 이긴다(확인을 돈다).
    let one = step(&on["state"]);
    assert_eq!(one["ok"], true, "{one}");
    assert_eq!(one["confirm"], Value::Null);
    assert_eq!(one["improved"], false);
    let two = step(&one["state"]);
    assert_eq!(two["ok"], true, "{two}");
    assert_eq!(two["confirm"]["total"], 8);
    assert_eq!(two["confirm"]["accepted"], two["improved"]);
    // 탐색은 끈 쪽과 같다.
    let second = step(&first["state"]);
    for key in ["center_cost", "generation_mean", "sigma", "pass_rate"] {
        assert_eq!(two[key], second[key], "{key}");
    }
}

/// 확인이 실제로 기각하는 고정 사례: `forge sim learn 13 --seed 1 --confirm 100`.
///
/// 세대 3 의 중심은 선별 세트(13벌)에서 기준보다 낫지만 확인 세트 100벌에서는 기준보다 덜 선다.
/// 확인을 끄면 그 중심이 최고가 된다. 실행이 1000번쯤이라 평소에는 돌리지 않는다:
/// `cargo test -p forge-core --features physics --test sim_learn -- --ignored`.
#[test]
#[ignore = "느리다(실행 약 1000번)"]
fn confirmation_rejects_a_lucky_center_on_page_13() {
    let bin = motions();
    let run = |confirm_seeds: usize| {
        let config = LearnConfig {
            randomization: with_friction(Some(ESTIMATED_JOINT_FRICTION)),
            confirm_seeds,
            ..LearnConfig::new(13, JointGroup::Legs)
        };
        let (mut state, _, _) = learn_start(&model(), &bin, &config).unwrap();
        let start = state.clone();
        let reports: Vec<_> = (0..3)
            .map(|_| learn_step(&model(), &bin, &mut state).unwrap())
            .collect();
        (start, state, reports)
    };
    let (_, off, off_reports) = run(0);
    assert!(
        off_reports[2].improved,
        "확인을 끄면 세대 3 의 중심을 채택한다"
    );
    assert_ne!(off.best_cost, off.baseline_cost);

    let (start, on, reports) = run(100);
    let incumbent = start.best_confirm().unwrap();
    assert!(reports[0].confirm.is_none() && reports[1].confirm.is_none());
    let third = reports[2].confirm.expect("세대 3 은 선별 세트를 이긴다");
    assert!(!third.accepted);
    assert!(
        third.score.passed < incumbent.passed,
        "{third:?} {incumbent:?}"
    );
    assert!(!reports[2].improved);
    assert_eq!(reports[2].center_cost, off_reports[2].center_cost);
    // 기각됐으므로 최고는 기준 동작 그대로다.
    assert_eq!(on.best_cost, on.baseline_cost);
    assert!(on.best_offsets.iter().all(|v| *v == 0.0));
    assert_eq!(on.best_confirm(), Some(incumbent));
}

// ───────────────────────── 재생 시간 배율 ─────────────────────────

/// 쪽 `page` 의 머리 바이트 하나를 바꾸고 체크섬을 다시 맞춘 모션 파일.
fn patched(bin: &[u8], page: usize, offset: usize, value: u8) -> Vec<u8> {
    let mut out = bin.to_vec();
    let raw = &mut out[page * 512..(page + 1) * 512];
    raw[offset] = value;
    raw[31] = 0;
    let sum = raw.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
    raw[31] = 0xffu8.wrapping_sub(sum);
    out
}

/// 파일 전체의 FNV-1a(64비트). 독립 스크립트가 만든 파일과 견주는 데 쓴다.
fn fnv1a(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |h, b| {
        (h ^ u64::from(*b)).wrapping_mul(0x0000_0100_0000_01b3)
    })
}

fn task_of(bin: &[u8], page: usize) -> Task {
    Task::for_official_page(bin, page, JointGroup::Legs).unwrap()
}

/// 배율 100 % 는 입력 그대로고, 70번 쪽 70 % 는 `time` 25,9,9,9,9,25,9 → 18,6,6,6,6,18,6 이다.
///
/// 파일 전체의 해시는 따로 짠 스크립트(각 스텝의 `time`·`pause` 에 `floor(v × s + 0.5)`, 체크섬 갱신)가
/// 만든 파일의 값이다 — 두 구현이 같은 바이트를 낸다.
#[test]
fn time_scale_rewrites_only_the_time_bytes() {
    let bin = motions();
    assert_eq!(fnv1a(&bin), 0xcaf9_d98c_5e6e_c95a, "공식 모션 파일");
    let pass = task_of(&bin, 70);
    let same = apply_time_scale(&bin, &pass, 100).unwrap();
    assert_eq!(same.bin, bin);
    assert_eq!(same.clamped_steps, 0);
    assert_eq!(step_times(&bin, &pass), [25, 9, 9, 9, 9, 25, 9]);

    let fast = apply_time_scale(&bin, &pass, 70).unwrap();
    assert_eq!(fast.clamped_steps, 0);
    assert_eq!(step_times(&fast.bin, &pass), [18, 6, 6, 6, 6, 18, 6]);
    assert_eq!(fnv1a(&fast.bin), 0xd236_4715_fcc6_db66);
    // 다른 쪽은 그대로다.
    assert_eq!(fast.bin[..70 * 512], bin[..70 * 512]);
    assert_eq!(fast.bin[71 * 512..], bin[71 * 512..]);
    let before = ActionPlayer::new(&bin).unwrap().page(70).unwrap();
    let after = ActionPlayer::new(&fast.bin)
        .unwrap()
        .page(70)
        .expect("체크섬이 맞아야 읽힌다");
    assert_eq!(before.pause, [0, 0, 0, 12, 0, 0, 0]);
    assert_eq!(after.pause, [0, 0, 0, 8, 0, 0, 0]);
    // 시간 칸 말고는 아무것도 바뀌지 않는다.
    let mut restored = after.clone();
    restored.time = before.time;
    restored.pause = before.pause;
    assert_eq!(restored, before);

    // 12번 쪽 85 %: 반올림이 정확히 .5 에 걸리는 스텝이 없는 예.
    let kick = task_of(&bin, 12);
    let slower = apply_time_scale(&bin, &kick, 85).unwrap();
    assert_eq!(step_times(&bin, &kick), [62, 25, 9, 9, 9, 14, 62]);
    assert_eq!(step_times(&slower.bin, &kick), [53, 21, 8, 8, 8, 12, 53]);
    assert_eq!(
        ActionPlayer::new(&slower.bin)
            .unwrap()
            .page(12)
            .unwrap()
            .pause[3],
        15
    );
    assert_eq!(fnv1a(&slower.bin), 0x3ebf_0a49_a9d5_cd08);

    // 보정과는 다른 바이트라 적용 순서가 결과를 바꾸지 않는다.
    let mut offsets = vec![0.0; pass.dims()];
    offsets[5] = 3.0;
    assert_eq!(
        apply_offsets(&fast.bin, &pass, &offsets).unwrap(),
        apply_time_scale(&apply_offsets(&bin, &pass, &offsets).unwrap(), &pass, 70)
            .unwrap()
            .bin
    );
}

/// 배율은 `next` 사슬에도 적용한다 — 한 동작이 여러 쪽에 걸쳐 있다(239 → 240 → 241).
#[test]
fn time_scale_follows_the_next_chain() {
    let bin = motions();
    let squat = task_of(&bin, 239);
    assert_eq!(time_scale_pages(&bin, &squat).unwrap(), [239, 240, 241]);
    assert_eq!(time_scale_pages(&bin, &task_of(&bin, 12)).unwrap(), [12]);
    assert_eq!(
        time_scale_pages(&bin, &task_of(&bin, 17)).unwrap(),
        [17, 18, 19]
    );

    let slow = apply_time_scale(&bin, &squat, 400).unwrap();
    assert_eq!(slow.clamped_steps, 0);
    let player = ActionPlayer::new(&slow.bin).unwrap();
    assert_eq!(player.page(239).unwrap().time[..2], [200, 200]);
    assert_eq!(player.page(240).unwrap().time[..2], [148, 148]);
    assert_eq!(player.page(241).unwrap().time[..2], [100, 100]);
    // speed(12) · 반복 수는 그대로다.
    assert_eq!(player.page(239).unwrap().speed, 12);
    assert_eq!(player.page(241).unwrap().repeat, 20);
    // 세 쪽을 하나씩 같은 배율로 바꾼 독립 스크립트의 파일과 같다.
    assert_eq!(fnv1a(&slow.bin), 0x9147_6b67_7be6_1e7e);

    // 사슬은 재생기처럼 재생할 수 없는 쪽에서 멈춘다(반복 수 0).
    let cut = patched(&bin, 240, 15, 0);
    assert_eq!(time_scale_pages(&cut, &squat).unwrap(), [239]);
    // 되돌아오는 사슬은 한 바퀴에서 멈춘다.
    let looped = patched(&bin, 241, 25, 239);
    assert_eq!(time_scale_pages(&looped, &squat).unwrap(), [239, 240, 241]);
    let own = patched(&bin, 239, 25, 239);
    assert_eq!(time_scale_pages(&own, &squat).unwrap(), [239]);
    // 시나리오의 앞 쪽(9)으로 이어져도 앞 쪽은 건드리지 않는다.
    let pass = task_of(&bin, 70);
    let back = patched(&bin, 70, 25, 9);
    assert_eq!(time_scale_pages(&back, &pass).unwrap(), [70]);
    let scaled = apply_time_scale(&back, &pass, 70).unwrap().bin;
    assert_eq!(scaled[9 * 512..10 * 512], back[9 * 512..10 * 512]);
}

/// 255 를 넘으면 자르고 그 스텝 수를 알린다. 너무 짧아지는 스텝은 3틱, 멈춤은 1틱을 남긴다.
#[test]
fn time_scale_clamps_at_255_and_keeps_short_steps_alive() {
    let bin = motions();
    let init = task_of(&bin, 1);
    let slow = apply_time_scale(&bin, &init, 400).unwrap();
    assert_eq!(step_times(&bin, &init), [125, 125]);
    assert_eq!(step_times(&slow.bin, &init), [255, 255]);
    assert_eq!(slow.clamped_steps, 2);
    // 250 짜리 스텝이 하나 있는 쪽(24 → 25)은 120 % 에서 그 스텝만 잘린다.
    let long = task_of(&bin, 24);
    let longer = apply_time_scale(&bin, &long, 120).unwrap();
    assert_eq!(step_times(&longer.bin, &long), [255, 60, 60, 60, 60]);
    assert_eq!(longer.clamped_steps, 1);
    assert_eq!(apply_time_scale(&bin, &long, 102).unwrap().clamped_steps, 0);

    // 9틱 스텝을 25 % 로 줄이면 반올림은 2 지만 3 으로 올린다(1·2틱 스텝은 재생기가 길이 0 으로 만든다).
    let pass = task_of(&bin, 70);
    let quick = apply_time_scale(&bin, &pass, 25).unwrap();
    assert_eq!(step_times(&quick.bin, &pass), [6, 3, 3, 3, 3, 6, 3]);
    assert_eq!(quick.clamped_steps, 0);
    let page = ActionPlayer::new(&quick.bin).unwrap().page(70).unwrap();
    assert_eq!(page.pause, [0, 0, 0, 3, 0, 0, 0]);
    // speed 가 12 인 쪽: 이동 틱 = time × 12 / 32. 3틱이 되는 가장 작은 time 은 8.
    let squat = task_of(&bin, 237);
    let short = patched(&bin, 237, 64 + 63, 9); // 스텝 0 의 time 을 9 로(3틱)
    let scaled = apply_time_scale(&short, &squat, 50).unwrap();
    assert_eq!(step_times(&scaled.bin, &squat), [8, 25]);
}

/// 쓸 수 없는 배율·쪽은 거절한다. 100 % 는 검사 없이 입력을 그대로 돌려준다.
#[test]
fn time_scale_rejects_what_it_cannot_scale() {
    let bin = motions();
    let pass = task_of(&bin, 70);
    for pct in [0, 24, 801, 4000] {
        assert!(apply_time_scale(&bin, &pass, pct).is_err(), "{pct}");
    }
    assert!(apply_time_scale(&bin, &pass, 25).is_ok());
    assert!(apply_time_scale(&bin, &pass, 800).is_ok());

    // 속도 기준 쪽(schedule 0): time 칸이 속도라 배율의 뜻이 뒤집힌다.
    let speed_based = patched(&bin, 70, 16, 0);
    let message = apply_time_scale(&speed_based, &pass, 70)
        .unwrap_err()
        .to_string();
    assert!(message.contains("시간 기준"), "{message}");
    assert_eq!(
        apply_time_scale(&speed_based, &pass, 100).unwrap().bin,
        speed_based
    );
    // speed 0.
    let stopped = patched(&bin, 70, 22, 0);
    let message = apply_time_scale(&stopped, &pass, 70)
        .unwrap_err()
        .to_string();
    assert!(message.contains("speed"), "{message}");
    // 사슬 쪽이 속도 기준이어도 거절한다(대상 쪽만 고치면 동작의 앞뒤 빠르기가 어긋난다).
    let squat = task_of(&bin, 239);
    let chain_speed_based = patched(&bin, 240, 16, 0);
    let message = apply_time_scale(&chain_speed_based, &squat, 200)
        .unwrap_err()
        .to_string();
    assert!(message.contains("page 240"), "{message}");
    // 크기가 틀린 파일.
    assert!(apply_time_scale(&bin[..1000], &pass, 70).is_err());
}

#[test]
fn time_settings_are_checked() {
    let config = |mode, min_pct, max_pct| TimeConfig {
        mode,
        min_pct,
        max_pct,
    };
    let default = TimeConfig::default();
    assert_eq!(default, config(TimeMode::Off, 70, 400));
    assert_eq!(LearnConfig::new(12, JointGroup::Legs).time, default);
    assert!(default.validate().is_ok());
    assert!(config(TimeMode::Page, 25, 800).validate().is_ok());
    assert!(config(TimeMode::Page, 100, 100).validate().is_ok());
    for bad in [
        config(TimeMode::Step, 70, 400),
        config(TimeMode::Page, 24, 400),
        config(TimeMode::Page, 101, 400),
        config(TimeMode::Page, 70, 99),
        config(TimeMode::Page, 70, 801),
        config(TimeMode::Off, 0, 400),
    ] {
        assert!(bad.validate().is_err(), "{bad:?}");
    }
    // 격자: 한계 안의 것만, 100 은 언제나.
    assert_eq!(default.grid(), TIME_SCAN_GRID);
    assert_eq!(config(TimeMode::Page, 100, 100).grid(), [100]);
    assert_eq!(config(TimeMode::Page, 80, 150).grid(), [85, 100, 120, 150]);
    assert_eq!(config(TimeMode::Page, 25, 800).grid(), TIME_SCAN_GRID);

    // 요청의 칸: 빠진 칸은 기본값, 모르는 칸은 거절.
    let parsed: TimeConfig = serde_json::from_value(json!({"mode":"page"})).unwrap();
    assert_eq!(parsed, config(TimeMode::Page, 70, 400));
    let parsed: TimeConfig = serde_json::from_value(json!({"max_pct":200})).unwrap();
    assert_eq!(parsed, config(TimeMode::Off, 70, 200));
    assert!(serde_json::from_value::<TimeConfig>(json!({"mode":"page","max_scale":4.0})).is_err());
    assert!(serde_json::from_value::<TimeConfig>(json!({"mode":"fast"})).is_err());
}

/// 통과 열: 앞의 `passes` 개는 서고 나머지는 넘어진다. `also` 의 번호는 뒤집는다.
fn column(passes: usize, flipped: &[usize]) -> Option<Vec<bool>> {
    let mut out: Vec<bool> = (0..100).map(|k| k < passes).collect();
    for k in flipped {
        out[*k] = !out[*k];
    }
    Some(out)
}

/// 채택 규칙: 원본과 같은 씨앗끼리 견주어 유의하게(본페로니) 많이 서는 배율만 후보이고,
/// 가장 나은 후보와 구별되지 않는 것들 가운데 100 % 에 가장 가까운 것을 고른다.
#[test]
fn time_scale_is_chosen_by_paired_passes() {
    let pick = |runs: &[(u32, Option<Vec<bool>>)]| choose_time_pct(runs).unwrap();

    // 원본만 있으면 그대로다.
    let (pct, points) = pick(&[(100, column(60, &[]))]);
    assert_eq!(pct, 100);
    assert_eq!(points.len(), 1);
    assert_eq!(
        (points[0].passed, points[0].total, points[0].p_value),
        (60, 100, 1.0)
    );
    assert_eq!((points[0].improved, points[0].worsened), (0, 0));
    assert!(!points[0].clamped);

    // 둘 다 유의하게 낫고 서로는 구별되지 않으면 100 % 에 가까운 쪽(85).
    let (pct, points) = pick(&[
        (70, column(90, &[])),
        (85, column(88, &[])),
        (100, column(60, &[])),
    ]);
    assert_eq!(pct, 85);
    assert_eq!((points[0].improved, points[0].worsened), (30, 0));
    assert_eq!((points[1].improved, points[1].worsened), (28, 0));
    assert!(points[0].p_value < 1e-6);

    // 85 도 후보지만(나아짐 10, p=0.002 < 0.05/2) 70 보다 뚜렷이 못하면 70.
    let (pct, _) = pick(&[
        (70, column(90, &[])),
        (85, column(70, &[])),
        (100, column(60, &[])),
    ]);
    assert_eq!(pct, 70);

    // 유의하게 나쁜 배율, 유의하지 않은 배율은 후보가 아니다.
    let (pct, points) = pick(&[
        (100, column(60, &[])),
        (120, column(64, &[])), // 나아짐 4: p=0.125
        (200, column(30, &[])), // 나빠짐 30
    ]);
    assert_eq!(pct, 100);
    assert_eq!((points[2].improved, points[2].worsened), (0, 30));
    // 나아진 씨앗과 나빠진 씨앗이 같이 있으면 둘을 따로 센다: 통과 수는 +6 이지만 나아짐 9 · 나빠짐 3 (p=0.146).
    let (pct, points) = pick(&[(100, column(60, &[])), (85, column(69, &[0, 1, 2]))]);
    assert_eq!(pct, 100);
    assert_eq!((points[1].improved, points[1].worsened), (9, 3));
    assert_eq!(points[1].passed, 66);

    // 본페로니: 나아짐 7 · 나빠짐 0 은 p=0.0156. 견준 배율이 하나면 채택, 넷이면(문턱 0.0125) 아니다.
    assert_eq!(pick(&[(100, column(60, &[])), (85, column(67, &[]))]).0, 85);
    let crowded = [
        (70, column(60, &[])),
        (85, column(67, &[])),
        (100, column(60, &[])),
        (120, column(60, &[])),
        (150, column(60, &[])),
    ];
    assert_eq!(pick(&crowded).0, 100);
    // 255 에서 잘린 배율은 표에 `clamped` 로만 남고, 견준 배율 수에도 들지 않는다.
    let (pct, points) = pick(&[
        (85, column(67, &[])),
        (100, column(60, &[])),
        (120, None),
        (150, None),
        (200, None),
    ]);
    assert_eq!(pct, 85);
    assert!(points[2].clamped && points[3].clamped && points[4].clamped);
    assert_eq!((points[2].passed, points[2].total), (0, 0));

    // 순증이 같으면 100 % 에 가까운 쪽이 기준이 된다(서로 구별되는 두 후보).
    let far = column(60, &(60..80).collect::<Vec<_>>());
    let near = column(60, &(80..100).collect::<Vec<_>>());
    assert_eq!(
        pick(&[(70, far), (100, column(60, &[])), (120, near)]).0,
        120
    );

    // 원본이 없거나 길이가 다르면 오류다.
    assert!(choose_time_pct(&[(70, column(90, &[]))]).is_err());
    assert!(choose_time_pct(&[(100, None)]).is_err());
    assert!(choose_time_pct(&[(100, column(60, &[])), (70, Some(vec![true; 3]))]).is_err());
}

/// 훑기 세트는 번호 영역 7000 을 흩은 100벌이고, 기준 모델은 들지 않는다.
#[test]
fn time_scan_seeds_are_scattered() {
    let seeds = time_scan_seed_list();
    assert_eq!(seeds.len(), TIME_SCAN_SEEDS);
    assert_eq!(
        seeds,
        seed_list(SeedScheme::Scattered, SEED_TIME_SCAN_DOMAIN, 100)
    );
    assert_eq!(seeds[0], SCATTERED_PINS[3]);
    assert!(!seeds.contains(&SEED_REFERENCE));
}

/// 훑기를 작은 씨앗 묶음으로 돌려 본다: 격자점마다 한 줄, 원본 줄은 자기 자신과의 비교다.
/// 기준 시나리오 밖의 쪽과 속도 기준 쪽은 훑지 않는다.
#[test]
fn scan_reports_one_row_per_grid_point() {
    let bin = motions();
    let pass = task_of(&bin, 70);
    let narrow = TimeConfig {
        mode: TimeMode::Page,
        min_pct: 85,
        max_pct: 100,
    };
    let seeds = seed_list(SeedScheme::Scattered, SEED_TIME_SCAN_DOMAIN, 4);
    let (pct, points) =
        scan_page_scale_on(&model(), &bin, &pass, &randomization(), &narrow, &seeds).unwrap();
    // 네 벌로는 어떤 차이도 유의하지 않다(가장 치우쳐도 p = 0.125).
    assert_eq!(pct, 100);
    assert_eq!(points.iter().map(|p| p.pct).collect::<Vec<_>>(), [85, 100]);
    assert!(points.iter().all(|p| p.total == 4 && !p.clamped));
    // 표의 통과 수는 배율을 넣은 파일을 직접 평가한 것과 같다.
    let zeros = vec![0.0; pass.dims()];
    for point in &points {
        let scaled = apply_time_scale(&bin, &pass, point.pct).unwrap().bin;
        let direct = evaluate(&model(), &scaled, &pass, &zeros, &seeds, &randomization()).unwrap();
        assert_eq!(point.passed, direct.passed(), "{} %", point.pct);
    }

    // 잘리는 배율은 돌리지 않고 표시만 한다(1번 쪽의 125 는 300 % 에서 255 를 넘는다).
    let init = Task::for_official_page(&bin, 1, JointGroup::All).unwrap();
    let wide = TimeConfig {
        mode: TimeMode::Page,
        min_pct: 100,
        max_pct: 300,
    };
    let (pct, points) =
        scan_page_scale_on(&model(), &bin, &init, &randomization(), &wide, &seeds[..2]).unwrap();
    assert_eq!(pct, 100);
    assert_eq!(
        points
            .iter()
            .map(|p| (p.pct, p.clamped, p.total))
            .collect::<Vec<_>>(),
        [
            (100, false, 2),
            (120, false, 2),
            (150, false, 2),
            (200, false, 2),
            (300, true, 0)
        ]
    );

    let squat = task_of(&bin, 237);
    assert!(!squat.in_reference_set);
    let message = scan_page_scale_on(&model(), &bin, &squat, &randomization(), &narrow, &seeds)
        .unwrap_err()
        .to_string();
    assert!(message.contains("기준 시나리오"), "{message}");
    let speed_based = patched(&bin, 70, 16, 0);
    assert!(scan_page_scale_on(
        &model(),
        &speed_based,
        &pass,
        &randomization(),
        &narrow,
        &seeds
    )
    .is_err());
}

/// 시간 배율을 켜되 고를 것이 없게(격자 = 원본뿐) 한 설정.
fn page_mode_without_choice(seed: u64) -> LearnConfig {
    LearnConfig {
        time: TimeConfig {
            mode: TimeMode::Page,
            min_pct: 100,
            max_pct: 100,
        },
        ..config(seed)
    }
}

/// 배율을 켰지만 바꾸지 않은 학습은 끈 학습과 같다 — 상태에 훑기 표만 더 있다.
#[test]
fn page_mode_that_keeps_the_original_matches_off() {
    let bin = motions();
    let (mut off, _, baseline_off) = learn_start(&model(), &bin, &config(3)).unwrap();
    let (mut on, _, baseline_on) =
        learn_start(&model(), &bin, &page_mode_without_choice(3)).unwrap();
    assert_eq!(baseline_on, baseline_off);
    assert_eq!(off.time_pct(), 100);
    assert!(off.time_scan().is_empty());
    assert_eq!(on.time_pct(), 100);
    assert_eq!(on.time_scan().len(), 1);
    assert_eq!(on.time_scan()[0].pct, 100);
    assert_eq!(on.time_scan()[0].total, TIME_SCAN_SEEDS);

    let strip = |state: &LearnState| {
        let mut value = serde_json::to_value(state).unwrap();
        let object = value.as_object_mut().unwrap();
        assert!(!object.contains_key("time_pct"), "100 % 는 적지 않는다");
        object.remove("time_scan");
        value
    };
    assert!(serde_json::to_value(&on)
        .unwrap()
        .get("time_scan")
        .is_some());
    assert!(serde_json::to_value(&off)
        .unwrap()
        .get("time_scan")
        .is_none());
    assert_eq!(strip(&on), strip(&off));
    let report_off = learn_step(&model(), &bin, &mut off).unwrap();
    let report_on = learn_step(&model(), &bin, &mut on).unwrap();
    assert_eq!(report_on, report_off);
    assert_eq!(strip(&on), strip(&off));
}

/// 배율을 고른 상태로 도는 세대는, 배율을 미리 넣은 모션 파일로 도는 끈 학습의 세대와 비트 단위로 같다.
/// (배율은 파일 변환일 뿐이고 탐색·평가의 다른 어떤 것도 바꾸지 않는다.)
#[test]
fn a_scaled_state_learns_on_the_scaled_file() {
    let bin = motions();
    let learn = LearnConfig {
        page: 70,
        ..config(3)
    };
    let task = task_of(&bin, 70);
    let scaled = apply_time_scale(&bin, &task, 70).unwrap().bin;
    // 끈 학습을 배율을 넣은 파일에서 시작한다.
    let (mut reference, _, _) = learn_start(&model(), &scaled, &learn).unwrap();
    // 같은 상태에 "70 % 를 골랐다"만 적어 원본 파일로 돌린다.
    let mut value = serde_json::to_value(&reference).unwrap();
    value["time_pct"] = json!(70);
    value["time_scan"] = json!([
        {"pct":70,"passed":91,"total":100,"improved":27,"worsened":0,"p_value":1e-8,"clamped":false},
        {"pct":100,"passed":64,"total":100,"improved":0,"worsened":0,"p_value":1.0,"clamped":false}
    ]);
    let mut timed: LearnState = serde_json::from_value(value).unwrap();
    assert_eq!(timed.time_pct(), 70);
    // 고른 배율과 훑기 표는 상태 문자열의 끝에 적히고, 문자열에서 그대로 읽힌다.
    let text = serde_json::to_string(&timed).unwrap();
    assert!(
        text.contains(r#""time_pct":70,"time_scan":[{"pct":70,"#),
        "{text}"
    );
    let reread: LearnState = serde_json::from_str(&text).unwrap();
    assert_eq!(reread.time_pct(), 70);
    assert_eq!(reread.time_scan(), timed.time_scan());

    for _ in 0..2 {
        let want = learn_step(&model(), &scaled, &mut reference).unwrap();
        let got = learn_step(&model(), &bin, &mut timed).unwrap();
        assert_eq!(got, want);
        assert_eq!(got.best_cost.to_bits(), want.best_cost.to_bits());
        assert_eq!(got.center_cost.to_bits(), want.center_cost.to_bits());
        assert_eq!(timed.best_offsets, reference.best_offsets);
    }
    // 원본 시간에서 도는 학습과는 다르다.
    let (mut original, _, _) = learn_start(&model(), &bin, &learn).unwrap();
    let plain = learn_step(&model(), &bin, &mut original).unwrap();
    let (mut again, _, _) = learn_start(&model(), &scaled, &learn).unwrap();
    assert_ne!(
        plain.center_cost,
        learn_step(&model(), &scaled, &mut again)
            .unwrap()
            .center_cost
    );
}

/// 확인 세트도 배율을 넣은 파일에서 돈다: 훑기로 배율을 고른 학습의 확인 기준 점수는 그 배율을 넣은 파일을
/// 확인 세트에서 직접 잰 값이고, 그 뒤의 세대는 배율을 미리 넣은 파일에서 시작한 (시간 배율을 끈) 학습과
/// 보고·확인 점수·최고 보정까지 같다.
#[test]
fn confirmation_runs_on_the_scaled_file() {
    let bin = motions();
    let off = LearnConfig {
        page: 70,
        confirm_seeds: 8,
        ..config(3)
    };
    let on = LearnConfig {
        time: TimeConfig {
            mode: TimeMode::Page,
            min_pct: 85,
            max_pct: 100,
        },
        ..off.clone()
    };
    let (mut timed, task, baseline) = learn_start(&model(), &bin, &on).unwrap();
    let pct = timed.time_pct();
    assert_eq!(pct, 85, "이 설정의 훑기는 85 % 를 고른다");
    let scaled = apply_time_scale(&bin, &task, pct).unwrap().bin;

    // 기준 점수: 배율을 넣은 파일(보정 0)을 확인 세트에서 직접 잰 값이다. 원본 파일의 값이 아니다.
    let score = |motions: &[u8]| {
        let direct = evaluate(
            &model(),
            motions,
            &task,
            &vec![0.0; task.dims()],
            &confirm_seed_list(8),
            &randomization(),
        )
        .unwrap();
        let mean = direct.runs.iter().map(|r| r.cost).sum::<f64>() / 8.0;
        (direct.passed(), mean.to_bits())
    };
    let first = timed
        .best_confirm()
        .expect("확인을 켰으면 기준 점수가 있다");
    assert_eq!(first.total, 8);
    assert_eq!((first.passed, first.cost.to_bits()), score(&scaled));
    assert_ne!(
        score(&scaled),
        score(&bin),
        "원본 파일의 점수와 달라야 이 시험이 둘을 가른다"
    );

    // 배율을 미리 넣은 파일에서 시작한 끈 학습(확인 켬)과 견준다. 원본 시간의 기준 평가만 다르다.
    let (mut reference, _, scaled_baseline) = learn_start(&model(), &scaled, &off).unwrap();
    assert_eq!(timed.best_confirm(), reference.best_confirm());
    assert_eq!(timed.best_cost.to_bits(), reference.best_cost.to_bits());
    assert_eq!(timed.best_cost.to_bits(), scaled_baseline.cost.to_bits());
    assert_eq!(
        timed.baseline_cost.to_bits(),
        baseline.cost.to_bits(),
        "baseline_cost 는 원본 시간의 것"
    );
    let mut confirmed = 0;
    for k in 1..=3 {
        let want = learn_step(&model(), &scaled, &mut reference).unwrap();
        let got = learn_step(&model(), &bin, &mut timed).unwrap();
        assert_eq!(got, want, "세대 {k}");
        assert_eq!(timed.best_confirm(), reference.best_confirm(), "세대 {k}");
        assert_eq!(timed.best_offsets, reference.best_offsets, "세대 {k}");
        confirmed += usize::from(got.confirm.is_some());
    }
    assert!(confirmed > 0, "이 설정은 세 세대 안에 확인 세트를 돌린다");
}

/// 시간 배율 설정과 상태의 잘못은 거절한다.
#[test]
fn bad_time_settings_and_states_are_rejected() {
    let bin = motions();
    let with_time = |page: usize, time: TimeConfig| LearnConfig {
        page,
        time,
        ..config(3)
    };
    let page_mode = TimeConfig {
        mode: TimeMode::Page,
        ..TimeConfig::default()
    };
    for (what, bad, expected) in [
        (
            "step 방식",
            with_time(
                12,
                TimeConfig {
                    mode: TimeMode::Step,
                    ..TimeConfig::default()
                },
            ),
            "step",
        ),
        (
            "범위 밖",
            with_time(
                12,
                TimeConfig {
                    min_pct: 10,
                    ..page_mode
                },
            ),
            "범위",
        ),
        (
            "기준 시나리오 밖의 쪽",
            with_time(237, page_mode),
            "기준 시나리오",
        ),
    ] {
        let message = learn_start(&model(), &bin, &bad).unwrap_err().to_string();
        assert!(message.contains(expected), "{what}: {message}");
    }
    // 속도 기준 쪽 · speed 0.
    let speed_based = patched(&bin, 12, 16, 0);
    let message = learn_start(&model(), &speed_based, &with_time(12, page_mode))
        .unwrap_err()
        .to_string();
    assert!(message.contains("시간 기준"), "{message}");
    // 끈 학습은 같은 파일을 받는다(재생기는 속도 기준 쪽도 돌린다).
    assert!(learn_start(&model(), &speed_based, &config(3)).is_ok());
    assert!(learn_start(
        &model(),
        &patched(&bin, 12, 22, 0),
        &with_time(12, page_mode)
    )
    .is_err());

    // 상태: 손댄 배율은 거절한다.
    let (state, _, _) = learn_start(&model(), &bin, &page_mode_without_choice(3)).unwrap();
    let state = serde_json::to_value(&state).unwrap();
    let step = |state: &Value| {
        call(&json!({
            "kind":"learn_step","model":model(),"motions":motions_path(),"state":state.to_string()
        }))
    };
    assert_eq!(step(&state)["ok"], true, "손대지 않은 상태는 돈다");
    let row = |pct: u32, clamped: bool| {
        json!({"pct":pct,"passed":if clamped {0} else {90},"total":if clamped {0} else {100},
               "improved":0,"worsened":0,"p_value":1.0,"clamped":clamped})
    };
    let nine: Vec<Value> = (0..9).map(|k| row(100 + k, false)).collect();
    for (what, time_pct, time_scan) in [
        ("훑기 표에 없는 배율", json!(70), json!([row(100, false)])),
        ("훑지 않고 고른 배율", json!(70), json!([])),
        (
            "잘려서 후보가 아니었던 배율",
            json!(300),
            json!([row(100, false), row(300, true)]),
        ),
        (
            "허용 범위 아래",
            json!(24),
            json!([row(24, false), row(100, false)]),
        ),
        (
            "허용 범위 위",
            json!(801),
            json!([row(100, false), row(801, false)]),
        ),
        ("격자보다 긴 표", json!(100), json!(nine)),
        (
            "통과 수가 전체보다 많은 줄",
            json!(100),
            json!([{"pct":100,"passed":101,"total":100,"improved":0,"worsened":0,
                    "p_value":1.0,"clamped":false}]),
        ),
        (
            "p 가 확률이 아닌 줄",
            json!(100),
            json!([{"pct":100,"passed":90,"total":100,"improved":0,"worsened":0,
                    "p_value":1.5,"clamped":false}]),
        ),
    ] {
        let mut broken = state.clone();
        broken["time_pct"] = time_pct;
        broken["time_scan"] = time_scan;
        let v = step(&broken);
        assert_eq!(v["ok"], false, "{what}: {v}");
    }
    // 표에 있는 배율은 받는다.
    let mut fine = state.clone();
    fine["time_pct"] = json!(85);
    fine["time_scan"] = json!([row(85, false), row(100, false)]);
    assert_eq!(step(&fine)["ok"], true);

    // 기준 시나리오 밖의 쪽(237)에는 훑기 표와 맞는 배율이 적혀 있어도 거절한다 — 그런 쪽은 훑지 않는다.
    let (outside, _, _) = learn_start(
        &model(),
        &bin,
        &LearnConfig {
            page: 237,
            ..config(3)
        },
    )
    .unwrap();
    let mut outside = serde_json::to_value(&outside).unwrap();
    outside["time_pct"] = json!(85);
    outside["time_scan"] = json!([row(85, false), row(100, false)]);
    assert_eq!(step(&outside)["ok"], false);
}

/// 요청·응답의 시간 배율: `learn_start.time`, 그리고 `learn_eval` · `learn_compare` · `trajectory` 의 `time_pct`.
#[test]
fn time_scale_travels_through_the_requests() {
    let bin = motions();
    let start = |page: usize, time: Option<Value>| {
        let mut request = json!({
            "kind":"learn_start","model":model(),"motions":motions_path(),"page":page,"group":"legs",
            "max_offset_deg":6.0,"sigma_deg":1.5,"population":6,"train_seeds":1,"seed":3
        });
        if let Some(time) = time {
            request["time"] = time;
        }
        call(&request)
    };
    // 끄면 `time` 은 null 이고 상태는 칸을 보내지 않은 요청과 같다.
    let plain = start(12, None);
    let off = start(12, Some(json!({"mode":"off"})));
    assert_eq!(plain["ok"], true, "{plain}");
    assert!(plain["time"].is_null());
    assert!(off["time"].is_null());
    assert_eq!(off["state"], plain["state"]);
    // 켜면 훑기 표가 온다(여기서는 격자가 원본뿐이라 배율은 100 그대로다).
    let on = start(12, Some(json!({"mode":"page","min_pct":100,"max_pct":100})));
    assert_eq!(on["ok"], true, "{on}");
    assert_eq!(on["time"]["mode"], "page");
    assert_eq!(on["time"]["pct"], 100);
    assert_eq!(on["time"]["times_before"], json!([62, 25, 9, 9, 9, 14, 62]));
    assert_eq!(on["time"]["times_after"], on["time"]["times_before"]);
    let scan = on["time"]["scan"].as_array().unwrap();
    assert_eq!(scan.len(), 1);
    assert_eq!(scan[0]["pct"], 100);
    assert_eq!(scan[0]["total"], 100);
    assert_eq!(scan[0]["clamped"], false);
    assert_eq!(scan[0]["p_value"], 1.0);
    assert_eq!(on["best_cost"], plain["best_cost"]);
    for bad in [
        json!({"mode":"step"}),
        json!({"mode":"page","min_pct":10}),
        json!({"mode":"page","min_scale":0.7}),
        json!("page"),
    ] {
        let v = start(12, Some(bad.clone()));
        assert_eq!(v["ok"], false, "{bad} → {v}");
    }
    let outside = start(237, Some(json!({"mode":"page"})));
    assert_eq!(outside["ok"], false);
    assert!(outside["error"].as_str().unwrap().contains("기준 시나리오"));

    // learn_eval: time_pct 는 배율을 넣은 파일을 평가한 것과 같다.
    let task = task_of(&bin, 70);
    let zeros = vec![0.0; task.dims()];
    let mut offsets = zeros.clone();
    offsets[3] = 2.0;
    let eval = |time_pct: Option<u32>, offsets: &[f64]| {
        let mut request = json!({
            "kind":"learn_eval","model":model(),"motions":motions_path(),"page":70,"group":"legs",
            "offsets_deg":offsets,"seeds":3,"first_seed":5000
        });
        if let Some(pct) = time_pct {
            request["time_pct"] = json!(pct);
        }
        call(&request)
    };
    let seeds = seed_list(SeedScheme::Sequential, 5000, 3);
    let scaled = apply_time_scale(&bin, &task, 70).unwrap().bin;
    let direct = evaluate(&model(), &scaled, &task, &offsets, &seeds, &randomization()).unwrap();
    let timed = eval(Some(70), &offsets);
    assert_eq!(timed["ok"], true, "{timed}");
    assert_eq!(
        timed["cost"].as_f64().unwrap().to_bits(),
        direct.cost.to_bits()
    );
    assert_eq!(eval(Some(100), &offsets), eval(None, &offsets));
    assert_ne!(timed["cost"], eval(None, &offsets)["cost"]);

    // learn_compare: before 는 원본(배율 없음 · 보정 0), after 는 배율 + 보정.
    let compared = call(&json!({
        "kind":"learn_compare","model":model(),"motions":motions_path(),"page":70,"group":"legs",
        "offsets_deg":offsets,"seeds":3,"first_seed":5000,"time_pct":70
    }));
    assert_eq!(compared["ok"], true, "{compared}");
    let strip = |mut v: Value| {
        for key in ["ok", "kind", "task"] {
            v.as_object_mut().unwrap().remove(key);
        }
        v
    };
    assert_eq!(compared["before"], strip(eval(None, &zeros)));
    assert_eq!(compared["after"], strip(timed.clone()));
    assert_eq!(compared["paired"]["total"], 3);
    // 같은 일을 Rust API 로: 따로 잰 두 평가를 짝짓는다.
    let before = evaluate(&model(), &bin, &task, &zeros, &seeds, &randomization()).unwrap();
    let paired = pair_evaluations(before, direct).unwrap().paired;
    assert_eq!(compared["paired"]["improved"], paired.improved);
    assert_eq!(compared["paired"]["worsened"], paired.worsened);
    // 보정값이 틀리면 배율이 있어도 그 이유로 거절한다.
    let short = call(&json!({
        "kind":"learn_compare","model":model(),"motions":motions_path(),"page":70,"group":"legs",
        "offsets_deg":[1.0],"seeds":3,"first_seed":5000,"time_pct":70
    }));
    assert_eq!(short["ok"], false);
    assert!(short["error"].as_str().unwrap().contains("보정값"));

    // trajectory: 70번 쪽 70 % 는 97틱(원본 130틱)이다.
    let traj = |time_pct: Option<u32>| {
        let mut request = json!({
            "kind":"trajectory","model":model(),"motions":motions_path(),"page":70,"group":"legs",
            "every_ticks":4
        });
        if let Some(pct) = time_pct {
            request["time_pct"] = json!(pct);
        }
        call(&request)
    };
    let seconds = |v: &Value| v["pages"][1]["seconds"].as_f64().unwrap();
    assert!((seconds(&traj(None)) - 130.0 * 0.008).abs() < 1e-12);
    assert!((seconds(&traj(Some(70))) - 97.0 * 0.008).abs() < 1e-12);
    assert_eq!(traj(Some(100)), traj(None));

    // 기준 시나리오 밖의 쪽(237)은 100 이 아닌 배율을 받지 않는다. 100(또는 칸 없음)은 그대로 돈다.
    let squat = task_of(&bin, 237);
    let squat_zeros = vec![0.0; squat.dims()];
    for kind in ["learn_eval", "learn_compare", "trajectory"] {
        let request = |time_pct: u32| {
            let mut request = json!({
                "kind":kind,"model":model(),"motions":motions_path(),"page":237,"group":"legs",
                "time_pct":time_pct
            });
            if kind != "trajectory" {
                request["offsets_deg"] = json!(squat_zeros);
                request["seeds"] = json!(1);
            }
            call(&request)
        };
        let v = request(85);
        assert_eq!(v["ok"], false, "{kind} → {v}");
        assert!(
            v["error"].as_str().unwrap().contains("기준 시나리오"),
            "{kind} → {v}"
        );
        assert_eq!(request(100)["ok"], true, "{kind}");
    }

    // 쓸 수 없는 배율, 옛 설계의 칸 이름.
    for request in [
        json!({"kind":"learn_eval","model":model(),"motions":motions_path(),"page":70,
               "offsets_deg":zeros,"seeds":2,"time_pct":10}),
        json!({"kind":"learn_compare","model":model(),"motions":motions_path(),"page":70,
               "offsets_deg":zeros,"seeds":2,"time_pct":900}),
        json!({"kind":"trajectory","model":model(),"motions":motions_path(),"page":70,"time_pct":0}),
        json!({"kind":"learn_eval","model":model(),"motions":motions_path(),"page":70,
               "offsets_deg":zeros,"seeds":2,"time_units":[-4.1]}),
        json!({"kind":"learn_step","model":model(),"motions":motions_path(),"state":"{}","time_pct":70}),
    ] {
        let v = call(&request);
        assert_eq!(v["ok"], false, "{request} → {v}");
    }
}

/// 결정 안정성을 재는 도구: 훑기 세트의 번호 영역을 바꿔 가며(7000 = 실제로 쓰는 영역, 7500, 8000)
/// 쪽마다 고른 배율과 훑기 표를 찍는다. 조건은 `forge sim learn` 의 기본(관절 마찰 0.03 ~ 0.4)이다.
///
/// `cargo test -p forge-core --features physics --test sim_learn -- --ignored --nocapture time_scale_decisions`
#[test]
#[ignore = "느리다(실행 약 12000번). 결과는 models/op2/README.md 「재생 시간 배율」"]
fn time_scale_decisions_across_scan_domains() {
    let bin = motions();
    let randomization = with_friction(Some(ESTIMATED_JOINT_FRICTION));
    let config = TimeConfig {
        mode: TimeMode::Page,
        ..TimeConfig::default()
    };
    // 2026-12-26 에 잰 값. 빠르게 할지 말지는 세 영역에서 같지만(70·71 은 빠르게, 12·13·10 은 그대로),
    // 70·71 이 고르는 격자점은 영역에 따라 85 % 와 70 % 로 갈린다 — 두 배율이 100벌로는 서로 구별되지
    // 않을 때가 있어서다. 이 시험은 그 사실을 고정해 둔다(규칙을 고치면 여기가 먼저 알린다).
    let measured: [(usize, [u32; 3]); 5] = [
        (70, [85, 85, 70]),
        (71, [85, 85, 70]),
        (12, [100, 100, 100]),
        (13, [100, 100, 100]),
        (10, [100, 100, 100]),
    ];
    for (page, expected) in measured {
        let task = task_of(&bin, page);
        for (domain, want) in [SEED_TIME_SCAN_DOMAIN, 7500, 8000]
            .into_iter()
            .zip(expected)
        {
            let seeds = seed_list(SeedScheme::Scattered, domain, TIME_SCAN_SEEDS);
            let (pct, points) =
                scan_page_scale_on(&model(), &bin, &task, &randomization, &config, &seeds).unwrap();
            let table: Vec<String> = points
                .iter()
                .map(|p| {
                    if p.clamped {
                        format!("{}:잘림", p.pct)
                    } else {
                        format!(
                            "{}:{}(+{}-{} p={:.4})",
                            p.pct, p.passed, p.improved, p.worsened, p.p_value
                        )
                    }
                })
                .collect();
            println!(
                "DECISION page {page} domain {domain} → {pct} %  {}",
                table.join(" ")
            );
            assert_eq!(pct, want, "page {page} domain {domain}");
        }
    }
}

/// 70번 쪽을 시간 배율을 켜고 시작한다(훑기 800번 + 선별 세트 두 번). 기준 평가는 원본의 것이고,
/// 최고 비용의 출발값은 고른 배율을 넣은 동작의 선별 세트 비용이다.
#[test]
fn page_mode_picks_a_faster_pass() {
    let bin = motions();
    let learn = |time: TimeConfig| LearnConfig {
        page: 70,
        time,
        ..config(3)
    };
    let page_mode = TimeConfig {
        mode: TimeMode::Page,
        ..TimeConfig::default()
    };
    let (off, task, baseline_off) =
        learn_start(&model(), &bin, &learn(TimeConfig::default())).unwrap();
    let (on, _, baseline_on) = learn_start(&model(), &bin, &learn(page_mode)).unwrap();
    assert_eq!(baseline_on, baseline_off, "기준 평가는 원본 시간의 것");
    assert_eq!(on.baseline_cost, off.baseline_cost);
    assert_eq!(off.best_cost, off.baseline_cost);
    assert_eq!(
        on.time_scan().iter().map(|p| p.pct).collect::<Vec<_>>(),
        TIME_SCAN_GRID
    );
    assert!(on
        .time_scan()
        .iter()
        .all(|p| p.total == TIME_SCAN_SEEDS && !p.clamped));
    // 2026-12-26 에 잰 값(관절 마찰은 모델 값): 70 % 와 85 % 가 둘 다 원본보다 유의하게 많이 서고
    // 서로는 구별되지 않아(89 대 85) 100 % 에 가까운 85 % 를 고른다.
    let pct = on.time_pct();
    assert_eq!(pct, 85);
    let row = |pct: u32| {
        let p = on.time_scan().iter().find(|p| p.pct == pct).unwrap();
        (p.passed, p.improved, p.worsened)
    };
    assert_eq!(row(70), (89, 34, 0));
    assert_eq!(row(85), (85, 30, 0));
    assert_eq!(row(100), (55, 0, 0));
    assert_eq!(row(120), (48, 4, 11));
    // 출발값은 배율을 넣은 파일(보정 0)을 선별 세트에서 잰 비용이다.
    let scaled = apply_time_scale(&bin, &task, pct).unwrap().bin;
    let zeros = vec![0.0; task.dims()];
    let direct = evaluate(
        &model(),
        &scaled,
        &task,
        &zeros,
        on.seeds(),
        &randomization(),
    )
    .unwrap();
    assert_eq!(on.best_cost.to_bits(), direct.cost.to_bits());
    assert_ne!(on.best_cost, on.baseline_cost);
    // 결정적이다.
    let (again, _, _) = learn_start(&model(), &bin, &learn(page_mode)).unwrap();
    assert_eq!(again, on);
}

// ───────────────────────── 거울 전이 ─────────────────────────

/// 쪽 `page` 의 스텝 `step`, 관절 `id` 의 위치 칸을 바꾸고 체크섬을 다시 맞춘 모션 파일.
fn with_position(bin: &[u8], page: usize, step: usize, id: usize, value: u16) -> Vec<u8> {
    let at = 64 + step * 64 + 2 * id;
    let bytes = value.to_le_bytes();
    let once = patched(bin, page, at, bytes[0]);
    patched(&once, page, at + 1, bytes[1])
}

/// 쪽 `page` 의 위치 칸(스텝 × 관절 ID).
fn positions(bin: &[u8], page: usize) -> Vec<[u16; 21]> {
    let decoded = ActionPlayer::new(bin).unwrap().page(page).unwrap();
    (0..usize::from(decoded.step_count))
        .map(|s| {
            let mut row = [0u16; 21];
            row.copy_from_slice(&decoded.position[s][..21]);
            row
        })
        .collect()
}

/// `from` 쪽의 정확한 거울상을 `to` 자리에 써넣은 모션 파일: 위치는 `4096 − v[짝]`(머리 끄덕임은 그대로),
/// 나머지 바이트(시간·게인·머리말)는 `to` 것을 둔다.
fn mirrored_into(bin: &[u8], from: usize, to: usize) -> Vec<u8> {
    let mut out = bin.to_vec();
    for (step, row) in positions(bin, from).iter().enumerate() {
        for id in 1..=20 {
            let source = row[mirror_joint(id).unwrap()];
            assert_eq!(source & 0x4000, 0, "무효 칸이 없는 쪽에만 쓴다");
            let value = if id == 20 { source } else { 4096 - source };
            out = with_position(&out, to, step, id, value);
        }
    }
    out
}

/// 짝과 부호의 표. 새 표를 만들지 않고 Mirror 합성 연산의 표를 읽으며, 그 표는 동작 대본의 표
/// (`motion::script::JOINTS` — 좌우 짝의 원시값 부호가 반대)와 같은 짝을 말한다.
#[test]
fn mirror_joint_and_sign_table() {
    use forge_core::motion::script::JOINTS;
    use forge_core::synth::ops::mirror::{MirrorMode, HEAD_PAN_ID, HEAD_TILT_ID, MIRROR_PAIRS};

    for id in 1..=18usize {
        let partner = mirror_joint(id).unwrap();
        // 홀수(오른쪽) ↔ 바로 다음 짝수(왼쪽).
        assert_eq!(partner, if id % 2 == 1 { id + 1 } else { id - 1 });
        assert_eq!(mirror_joint(partner), Some(id), "대합");
        assert_eq!(mirror_offset_sign(id), -1.0);
    }
    assert_eq!(mirror_joint(19), Some(19));
    assert_eq!(mirror_joint(20), Some(20));
    assert_eq!(mirror_offset_sign(19), -1.0);
    assert_eq!(mirror_offset_sign(20), 1.0);
    assert_eq!(mirror_joint(0), None);
    assert_eq!(mirror_joint(21), None);

    // 합성 연산의 표: 1..=18 을 한 번씩, 전부 자리바꿈 + 반전.
    let mut seen = Vec::new();
    for (right, left, mode) in MIRROR_PAIRS {
        assert_eq!(*mode, MirrorMode::SwapReflect);
        assert_eq!(mirror_joint(usize::from(*right)), Some(usize::from(*left)));
        seen.extend([*right, *left]);
    }
    seen.sort_unstable();
    assert_eq!(seen, (1..=18).collect::<Vec<u8>>());
    assert_eq!((HEAD_PAN_ID, HEAD_TILT_ID), (19, 20));

    // 대본의 표: 같은 짝이 이웃해 있고 원시값 부호가 반대다(거울로 달린 서보).
    for (index, joint) in JOINTS.iter().enumerate() {
        assert_eq!(usize::from(joint.id), index + 1);
    }
    for (right, left, _) in MIRROR_PAIRS {
        let (r, l) = (
            &JOINTS[usize::from(*right) - 1],
            &JOINTS[usize::from(*left) - 1],
        );
        assert_eq!(r.sign, -l.sign, "{} ↔ {}", r.key, l.key);
        assert_eq!(r.plus, l.plus, "{} ↔ {}", r.key, l.key);
    }
}

#[test]
fn mirror_partner_table() {
    assert_eq!(MIRROR_PAGE_PAIRS, &[(12, 13), (70, 71)]);
    assert_eq!(mirror_partner_page(12), Some(13));
    assert_eq!(mirror_partner_page(13), Some(12));
    assert_eq!(mirror_partner_page(70), Some(71));
    assert_eq!(mirror_partner_page(71), Some(70));
    assert_eq!(mirror_partner_page(10), None);
    assert_eq!(mirror_partner_page(0), None);
}

/// 임의로 보이는(그러나 고정된) 보정 벡터. 값은 ±`span` 안의 `span / 64` 배수이고 0 이 아니다 —
/// 2진수로 딱 떨어져 JSON 을 거쳐도 비트가 같다.
fn sample_offsets(dims: usize, span: f64) -> Vec<f64> {
    (0..dims)
        .map(|i| {
            let step = (scattered(900 + i as u64) % 129) as f64 - 64.0;
            (if step == 0.0 { 32.0 } else { step }) / 64.0 * span
        })
        .collect()
}

/// 옮기기는 부호 있는 치환이다: 두 번 옮기면 비트 단위로 제자리고, 크기가 같고, 짝 관절로 가며 부호가 뒤집힌다.
#[test]
fn mirror_offsets_is_a_signed_permutation() {
    let bin = motions();
    let (from, to) = (task_of(&bin, 12), task_of(&bin, 13));
    assert_eq!(from.joints, (7..=18).collect::<Vec<usize>>());
    let x = sample_offsets(from.dims(), 8.0);
    let moved = mirror_offsets(&from, &to, &x).unwrap();
    assert_eq!(moved.len(), to.dims());
    let back = mirror_offsets(&to, &from, &moved).unwrap();
    assert!(
        back.iter().zip(&x).all(|(a, b)| a.to_bits() == b.to_bits()),
        "왕복은 항등"
    );
    let square = |v: &[f64]| v.iter().map(|a| a * a).sum::<f64>();
    assert_eq!(square(&moved).to_bits(), {
        // 같은 값들의 순서만 바뀐 합이라 스텝 안에서 짝을 맞바꿔 더하면 비트까지 같다.
        let width = from.joints.len();
        let swapped: Vec<f64> = (0..x.len())
            .map(|i| x[i / width * width + ((i % width) ^ 1)])
            .collect();
        square(&swapped).to_bits()
    });
    assert!((square(&moved) - square(&x)).abs() < 1e-9);
    // 오른 무릎(13)의 보정은 왼 무릎(14)으로 가고 부호가 뒤집힌다.
    let width = from.joints.len();
    let (knee_r, knee_l) = (13 - 7, 14 - 7);
    for step in 0..from.steps {
        assert_eq!(moved[step * width + knee_l], -x[step * width + knee_r]);
        assert_eq!(moved[step * width + knee_r], -x[step * width + knee_l]);
    }

    // 0 은 `+0.0` 으로 옮긴다 — 응답에 `-0.0` 이 나가지 않는다.
    let zeros = mirror_offsets(&from, &to, &vec![0.0; from.dims()]).unwrap();
    assert!(zeros.iter().all(|v| v.to_bits() == 0.0f64.to_bits()));
    assert_eq!(zeros, vec![0.0; to.dims()]);
    assert!(!serde_json::to_string(&zeros).unwrap().contains('-'));

    // 전부(all) 묶음: 머리 돌림(19)은 제자리에서 부호가 뒤집히고, 머리 끄덕임(20)은 그대로다.
    let all = |page| Task::for_official_page(&bin, page, JointGroup::All).unwrap();
    let (from, to) = (all(70), all(71));
    assert_eq!(from.joints, (1..=20).collect::<Vec<usize>>());
    assert_eq!(to.joints, from.joints);
    let x = sample_offsets(from.dims(), 8.0);
    let moved = mirror_offsets(&from, &to, &x).unwrap();
    for step in 0..from.steps {
        assert_eq!(moved[step * 20 + 18], -x[step * 20 + 18], "머리 돌림");
        assert_eq!(moved[step * 20 + 19], x[step * 20 + 19], "머리 끄덕임");
        assert_eq!(moved[step * 20], -x[step * 20 + 1], "오른 어깨 ← 왼 어깨");
    }
    let back = mirror_offsets(&to, &from, &moved).unwrap();
    assert!(back.iter().zip(&x).all(|(a, b)| a.to_bits() == b.to_bits()));
}

#[test]
fn mirror_offsets_rejects_mismatch() {
    let bin = motions();
    let legs = |page| task_of(&bin, page);
    let (from, to) = (legs(12), legs(13));
    let message =
        |result: Result<Vec<f64>, forge_core::sim::SimError>| result.unwrap_err().to_string();
    // 길이가 틀린 벡터.
    assert!(message(mirror_offsets(&from, &to, &[1.0])).contains("개여야"));
    // 유한하지 않은 값.
    let mut bad = vec![0.0; from.dims()];
    bad[3] = f64::NAN;
    assert!(message(mirror_offsets(&from, &to, &bad)).contains("유한"));
    // 스텝 수가 다른 쪽(10번은 5스텝, 11번은 6스텝).
    let all = |page| Task::for_official_page(&bin, page, JointGroup::All).unwrap();
    let (ten, eleven) = (all(10), all(11));
    assert_ne!(ten.steps, eleven.steps);
    assert!(
        message(mirror_offsets(&ten, &eleven, &vec![0.0; ten.dims()])).contains("옮길 수 없다")
    );
    // 관절 묶음이 다른 과제.
    let arms = Task::for_official_page(&bin, 12, JointGroup::Arms).unwrap();
    assert!(message(mirror_offsets(&arms, &to, &vec![0.0; arms.dims()])).contains("옮길 수 없다"));
    // 관절 수는 같지만 짝이 없는 과제.
    let mut shifted = from.clone();
    shifted.joints = (5..=16).collect();
    assert!(
        message(mirror_offsets(&shifted, &to, &vec![0.0; shifted.dims()])).contains("짝이 없다")
    );
}

/// 옮긴 보정을 짝 쪽에 넣으면 원시값이 정확히 반대로 움직인다(반올림이 0 에서 먼 쪽이라 부호 대칭이다).
/// 서보 범위 끝에서 자르기가 걸리면 이 대칭이 깨진다 — 그 경우도 여기서 보인다.
#[test]
fn mirrored_offsets_move_raw_values_oppositely() {
    let bin = motions();
    let (from, to) = (task_of(&bin, 70), task_of(&bin, 71));
    let x = sample_offsets(from.dims(), 8.0);
    let moved = mirror_offsets(&from, &to, &x).unwrap();
    let delta = |bin: &[u8], task: &Task, offsets: &[f64]| -> Vec<[i32; 21]> {
        let after = positions(&apply_offsets(bin, task, offsets).unwrap(), task.page);
        positions(bin, task.page)
            .iter()
            .zip(&after)
            .map(|(old, new)| {
                let mut row = [0i32; 21];
                for id in 1..=20 {
                    row[id] = i32::from(new[id]) - i32::from(old[id]);
                }
                row
            })
            .collect()
    };
    let (d70, d71) = (delta(&bin, &from, &x), delta(&bin, &to, &moved));
    let mut moved_cells = 0;
    for step in 0..from.steps {
        for id in 7..=18 {
            assert_eq!(d71[step][id], -d70[step][mirror_joint(id).unwrap()]);
            moved_cells += usize::from(d71[step][id] != 0);
        }
        for id in (1..=6).chain(19..=20) {
            assert_eq!((d70[step][id], d71[step][id]), (0, 0), "다리 밖은 그대로");
        }
    }
    assert!(moved_cells > 70, "{moved_cells}");

    // 범위 끝: 오른 무릎(13)을 4090 에, 왼 무릎(14)을 그 거울 6 에 놓고 +8°(91눈금)를 주면
    // 오른쪽은 4095 에서 잘려 +5 만 움직이고, 왼쪽은 0 에서 잘려 −6 을 움직인다.
    let edge = with_position(&with_position(&bin, 70, 0, 13, 4090), 71, 0, 14, 6);
    let mut push = vec![0.0; from.dims()];
    push[13 - 7] = 8.0;
    let pushed = mirror_offsets(&from, &to, &push).unwrap();
    assert_eq!(pushed[14 - 7], -8.0);
    assert_eq!(delta(&edge, &from, &push)[0][13], 5);
    assert_eq!(delta(&edge, &to, &pushed)[0][14], -6);
}

/// 모션 데이터만 보는 값: 패스(70↔71)는 거울상이고 킥(12↔13)은 아니다.
#[test]
fn kick_pages_are_not_exact_mirrors_but_pass_pages_are() {
    let bin = motions();
    let residual = |from: usize, to: usize| {
        mirror_residual(&bin, &task_of(&bin, from), &task_of(&bin, to)).unwrap()
    };
    for (from, to) in [(12, 13), (13, 12)] {
        let r = residual(from, to);
        assert_eq!(r.max_raw, 75, "{from}→{to}");
        assert!((r.rms_deg - 1.51).abs() < 0.01, "{}", r.rms_deg);
        assert_eq!(r.other_max_raw, 300);
        assert_eq!(r.cells, 84);
        assert!(r.timing_equal && r.slopes_mirrored && r.context_symmetric);
        assert_eq!(r.invalid_mismatch, 0);
        assert!(!r.is_exact());
    }
    for (from, to) in [(70, 71), (71, 70)] {
        let r = residual(from, to);
        assert_eq!(r.max_raw, 6, "{from}→{to}");
        assert!((r.rms_deg - 0.48).abs() < 0.01, "{}", r.rms_deg);
        assert_eq!(r.other_max_raw, 76);
        assert_eq!(r.cells, 84);
        assert!(r.timing_equal && r.slopes_mirrored && r.context_symmetric);
        assert_eq!(r.invalid_mismatch, 0);
        assert!(r.is_exact());
    }
    // 두 방향의 잔차는 같은 칸들의 부호만 다른 값이라 RMS 가 비트까지 같다.
    assert_eq!(
        residual(70, 71).rms_deg.to_bits(),
        residual(71, 70).rms_deg.to_bits()
    );
}

/// 킥·패스가 거쳐 오는 walkready(9번)는 다리에서 좌우 대칭이다 — 그래서 맥락이 대칭으로 나온다.
/// 팔은 공장 자세부터 80 눈금 어긋나 있어 판정에 넣지 않는다.
#[test]
fn walkready_is_self_symmetric_in_the_legs() {
    let bin = motions();
    let nine = task_of(&bin, 9);
    let own = mirror_residual(&bin, &nine, &nine).unwrap();
    assert_eq!(own.max_raw, 0);
    assert_eq!(own.rms_deg, 0.0);
    assert_eq!(own.other_max_raw, 80);
    assert!(own.is_exact());
    // 킥 자신은 자기 대칭이 아니다.
    let kick = task_of(&bin, 12);
    assert_eq!(mirror_residual(&bin, &kick, &kick).unwrap().max_raw, 562);
}

/// 판정의 경계와 깨지는 경우들(합성한 모션 파일).
#[test]
fn mirror_residual_limits() {
    let bin = motions();
    let residual = |bin: &[u8], from: usize, to: usize| {
        mirror_residual(bin, &task_of(bin, from), &task_of(bin, to)).unwrap()
    };
    // 71 자리에 70 의 정확한 거울상을 놓으면 잔차가 0 이다.
    let exact = mirrored_into(&bin, 70, 71);
    let zero = residual(&exact, 70, 71);
    assert_eq!((zero.max_raw, zero.other_max_raw, zero.cells), (0, 0, 84));
    assert!(zero.is_exact());
    // 한 칸을 12 눈금 밀면 아직 정확, 13 눈금이면 아니다.
    let base = positions(&exact, 71)[2][14];
    assert_eq!(MIRROR_EXACT_MAX_RAW, 12);
    let at = |shift: u16| residual(&with_position(&exact, 71, 2, 14, base + shift), 70, 71);
    assert_eq!(at(12).max_raw, 12);
    assert!(at(12).is_exact());
    assert_eq!(at(13).max_raw, 13);
    assert!(!at(13).is_exact());
    assert!(at(12).rms_deg > 0.0 && at(12).rms_deg < 0.2);

    // 무효 표시가 짝끼리 다르면: 그 칸은 재지 않고(83칸) 센다.
    let invalid = residual(&with_position(&exact, 71, 2, 14, base | 0x4000), 70, 71);
    assert_eq!(
        (invalid.cells, invalid.invalid_mismatch, invalid.max_raw),
        (83, 1, 0)
    );
    assert!(!invalid.is_exact());
    // 양쪽 다 무효면 어긋남이 아니다.
    let partner = positions(&exact, 70)[2][13];
    let both = with_position(
        &with_position(&exact, 71, 2, 14, base | 0x4000),
        70,
        2,
        13,
        partner | 0x4000,
    );
    let both = residual(&both, 70, 71);
    assert_eq!((both.cells, both.invalid_mismatch), (83, 0));
    assert!(both.is_exact());

    // 시간이 다르면(스텝 0 의 time 바이트).
    let slower = patched(&exact, 71, 64 + 63, 30);
    let slower = residual(&slower, 70, 71);
    assert!(!slower.timing_equal && !slower.is_exact());
    assert_eq!(slower.max_raw, 0);
    // 시간 판정이 보는 나머지 칸도 하나씩: 스텝 0 의 pause, 머리말의 반복 수·schedule·speed·accel·next·exit.
    // 한 바이트만 달라도 "정확한 거울"이 아니고, 떨어진 이유는 시간 하나뿐이다. 과제는 고치기 전 파일에서
    // 만든다 — 머리말을 바꾼 쪽이 재생할 수 있는지는 여기서 보려는 것이 아니다.
    let (task70, task71) = (task_of(&exact, 70), task_of(&exact, 71));
    for (name, offset) in [
        ("pause", 64 + 62),
        ("repeat", 15),
        ("schedule", 16),
        ("speed", 22),
        ("accel", 24),
        ("next", 25),
        ("exit", 26),
    ] {
        let changed = patched(&exact, 71, offset, exact[71 * 512 + offset] ^ 1);
        let r = mirror_residual(&changed, &task70, &task71).unwrap();
        assert!(!r.timing_equal && !r.is_exact(), "{name}");
        assert!(r.slopes_mirrored && r.context_symmetric, "{name}");
        assert_eq!(
            (r.cells, r.max_raw, r.invalid_mismatch),
            (84, 0, 0),
            "{name}"
        );
    }
    // 두 쪽 모두 다리 칸이 전부 무효면 잰 칸이 없다 — 어긋남은 없어도 "정확한 거울"로 보지 않는다.
    let mut blank = exact.clone();
    for page in [70, 71] {
        for (step, row) in positions(&exact, page).iter().enumerate() {
            for (id, value) in row.iter().enumerate().skip(7).take(12) {
                blank = with_position(&blank, page, step, id, value | 0x4000);
            }
        }
    }
    let blank = mirror_residual(&blank, &task70, &task71).unwrap();
    assert_eq!(
        (blank.cells, blank.max_raw, blank.invalid_mismatch),
        (0, 0, 0)
    );
    assert!(blank.timing_equal && blank.slopes_mirrored && blank.context_symmetric);
    assert!(!blank.is_exact());
    // 게인(slope)이 짝끼리 다르면(71 의 관절 14).
    let stiff = patched(&exact, 71, 32 + 14, 0x55 ^ exact[71 * 512 + 32 + 14]);
    let stiff = residual(&stiff, 70, 71);
    assert!(!stiff.slopes_mirrored && !stiff.is_exact());
    // 스텝 수가 다르면 잰 칸이 없다.
    let shorter = patched(&exact, 71, 20, 6);
    let shorter = residual(&shorter, 70, 71);
    assert_eq!(shorter.cells, 0);
    assert!(!shorter.timing_equal && !shorter.is_exact());

    // 맥락: 거쳐 오는 9번의 다리가 좌우 대칭이 아니면(오른 무릎만 20 눈금).
    let knee = positions(&exact, 9)[0][13];
    let lopsided = residual(&with_position(&exact, 9, 0, 13, knee + 20), 70, 71);
    assert!(!lopsided.context_symmetric && !lopsided.is_exact());
    assert_eq!(lopsided.max_raw, 0);
    // 맥락: 9번의 다리 한 칸에만 무효 표시가 있으면(오른 무릎은 안 쓰고 왼 무릎은 쓴다) 자세 차이는 0 이어도
    // 좌우 대칭이 아니다.
    let unused = residual(&with_position(&exact, 9, 0, 13, knee | 0x4000), 70, 71);
    assert!(!unused.context_symmetric && !unused.is_exact());
    assert!(unused.timing_equal && unused.slopes_mirrored);
    assert_eq!(
        (unused.cells, unused.max_raw, unused.invalid_mismatch),
        (84, 0, 0)
    );
    // 맥락이 서로 다른 과제(앞의 쪽이 다르다).
    let mut detached = task_of(&exact, 71);
    detached.pages = vec![71];
    let detached = mirror_residual(&exact, &task_of(&exact, 70), &detached).unwrap();
    assert!(!detached.context_symmetric && !detached.is_exact());
}

/// 거울 사상의 부호 규약이 물리적으로 맞는가: 70 의 정확한 거울상을 71 자리에 놓고 기준 모델(씨앗 0)에서
/// 굴리면 몸이 도는 방향이 반대고 가장 크게 기운 각이 0.2° 안에서 같다. 모델이 좌우 대칭이 아니라
/// (몸통 무게중심이 3 mm 치우쳐 있다) 돈 크기는 같지 않다 — 2026-12-26 에 잰 값은 −2.26° 와 +4.33°,
/// 기울기 23.38° 와 23.33° 다.
#[test]
fn mirrored_motion_turns_the_other_way() {
    let bin = motions();
    let mirrored = mirrored_into(&bin, 70, 71);
    let run = |bin: &[u8], page: usize| {
        let task = task_of(bin, page);
        let outcome = run_reference(&model(), bin, task.start, &task.pages).unwrap();
        assert!(outcome.passed(), "page {page}");
        let last = outcome.pages.last().unwrap();
        (last.yaw_change_deg, last.max_tilt_deg)
    };
    let (yaw_right, tilt_right) = run(&bin, 70);
    let (yaw_left, tilt_left) = run(&mirrored, 71);
    assert!(yaw_right < -1.0, "{yaw_right}");
    assert!(yaw_left > 1.0, "{yaw_left}");
    assert!(
        (tilt_right - tilt_left).abs() < 0.2,
        "{tilt_right} {tilt_left}"
    );
}

/// `learn_mirror` 요청: 70번의 보정을 71번으로 옮겨 재고, 응답이 코어를 직접 부른 것과 같다.
#[test]
fn learn_mirror_request_round_trip() {
    let bin = motions();
    let (from, to) = (task_of(&bin, 70), task_of(&bin, 71));
    let request = |offsets: &[f64], seeds: usize| {
        call(&json!({
            "kind":"learn_mirror","model":model(),"motions":motions_path(),"page":70,"group":"legs",
            "offsets_deg":offsets,"seeds":seeds,"first_seed":5000,"seed_scheme":"scattered"
        }))
    };
    // 보정 0: 옮겨도 0 이고 전후가 같은 실행이다.
    let zeros = vec![0.0; from.dims()];
    let v = request(&zeros, 3);
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(v["kind"], "learn_mirror");
    assert_eq!(
        (v["from_page"].as_u64(), v["page"].as_u64()),
        (Some(70), Some(71))
    );
    assert_eq!(v["task"]["page"], 71);
    assert_eq!(v["task"]["pages"], json!([9, 71]));
    assert_eq!(v["residual"]["exact"], true);
    assert_eq!(v["residual"]["max_raw"], 6);
    assert_eq!(v["residual"]["cells"], 84);
    assert_eq!(v["residual"]["other_max_raw"], 76);
    assert_eq!(v["residual"]["invalid_mismatch"], 0);
    for key in ["timing_equal", "slopes_mirrored", "context_symmetric"] {
        assert_eq!(v["residual"][key], true, "{key}");
    }
    assert!((v["residual"]["rms_deg"].as_f64().unwrap() - 0.48).abs() < 0.01);
    assert_eq!(v["offsets_deg"], json!(zeros));
    assert!(!v["offsets_deg"].to_string().contains('-'), "-0.0 이 없다");
    assert_eq!(v["before"]["total"], 3);
    assert_eq!(v["after"], v["before"]);
    assert!(v["before"]["pass_ci95"].is_array());
    assert_eq!(v["paired"]["total"], 3);
    assert_eq!(v["paired"]["improved"], 0);
    assert_eq!(v["paired"]["worsened"], 0);
    assert_eq!(v["paired"]["verdict"], "unclear");

    // 0 이 아닌 보정: 옮긴 값과 전후가 코어를 직접 부른 것과 비트 단위로 같다.
    let x = sample_offsets(from.dims(), 3.0);
    let v = request(&x, 3);
    assert_eq!(v["ok"], true, "{v}");
    let moved = mirror_offsets(&from, &to, &x).unwrap();
    assert_eq!(v["offsets_deg"], json!(moved));
    let seeds = seed_list(SeedScheme::Scattered, 5000, 3);
    let direct = compare(&model(), &bin, &to, &moved, &seeds, &randomization()).unwrap();
    for (key, evaluation) in [("before", &direct.before), ("after", &direct.after)] {
        assert_eq!(
            v[key]["cost"].as_f64().unwrap().to_bits(),
            evaluation.cost.to_bits()
        );
        assert_eq!(
            v[key]["passed"].as_u64().unwrap() as usize,
            evaluation.passed()
        );
        let seeds_back: Vec<u64> = v[key]["runs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["seed"].as_u64().unwrap())
            .collect();
        assert_eq!(seeds_back, seeds);
    }
    assert_ne!(v["after"]["cost"], v["before"]["cost"]);
    assert_eq!(
        v["paired"]["improved"].as_u64().unwrap() as usize,
        direct.paired.improved
    );
    // 짝 쪽의 `before` 는 그 쪽을 `learn_compare` 로 잰 `before` 와 같다(같은 씨앗, 보정 0).
    let own = call(&json!({
        "kind":"learn_compare","model":model(),"motions":motions_path(),"page":71,"group":"legs",
        "offsets_deg":moved,"seeds":3,"first_seed":5000,"seed_scheme":"scattered"
    }));
    assert_eq!(own["before"], v["before"]);
    assert_eq!(own["after"], v["after"]);
    assert_eq!(own["paired"], v["paired"]);

    // seeds 0(기본): 굴리지 않고 잔차와 옮긴 보정만 준다.
    for v in [
        request(&x, 0),
        call(&json!({
            "kind":"learn_mirror","model":model(),"motions":motions_path(),"page":70,"offsets_deg":x
        })),
    ] {
        assert_eq!(v["ok"], true, "{v}");
        assert_eq!(v["residual"]["exact"], true);
        assert_eq!(v["offsets_deg"], json!(moved));
        for key in ["before", "after", "paired"] {
            assert!(v.get(key).is_none(), "{key}");
        }
    }

    // 시간 배율: `after` 가 배율을 넣은 71번에 옮긴 보정을 넣은 동작이고 `before` 는 원본이다.
    let timed = call(&json!({
        "kind":"learn_mirror","model":model(),"motions":motions_path(),"page":70,"group":"legs",
        "offsets_deg":x,"seeds":3,"first_seed":5000,"seed_scheme":"scattered","time_pct":85
    }));
    assert_eq!(timed["ok"], true, "{timed}");
    assert_eq!(timed["before"], v["before"]);
    let scaled = apply_time_scale(&bin, &to, 85).unwrap().bin;
    let after = evaluate(&model(), &scaled, &to, &moved, &seeds, &randomization()).unwrap();
    assert_eq!(
        timed["after"]["cost"].as_f64().unwrap().to_bits(),
        after.cost.to_bits()
    );
    assert_ne!(after.cost.to_bits(), direct.after.cost.to_bits());
    assert_eq!(timed["offsets_deg"], json!(moved));
}

/// 거울상이 아닌 쌍(12↔13)은 옮기지 않는다: 잔차와 짝 쪽의 기준만 준다.
#[test]
fn learn_mirror_refuses_inexact_pairs() {
    let bin = motions();
    let dims = task_of(&bin, 12).dims();
    let request = |seeds: usize| {
        call(&json!({
            "kind":"learn_mirror","model":model(),"motions":motions_path(),"page":12,"group":"legs",
            "offsets_deg":vec![1.0; dims],"seeds":seeds
        }))
    };
    let v = request(2);
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(
        (v["from_page"].as_u64(), v["page"].as_u64()),
        (Some(12), Some(13))
    );
    assert_eq!(v["residual"]["exact"], false);
    assert_eq!(v["residual"]["max_raw"], 75);
    assert_eq!(v["residual"]["other_max_raw"], 300);
    assert_eq!(v["before"]["total"], 2);
    assert_eq!(v["task"]["page"], 13);
    for key in ["offsets_deg", "after", "paired"] {
        assert!(v.get(key).is_none(), "{key}");
    }
    let v = request(0);
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(v["residual"]["exact"], false);
    for key in ["offsets_deg", "before", "after", "paired"] {
        assert!(v.get(key).is_none(), "{key}");
    }
}

/// 받지 않는 `learn_mirror` 요청들. 보정값은 길이를 맞춰 보낸다 — 그래야 바로 그 이유로 떨어진다.
#[test]
fn bad_learn_mirror_requests_fail_for_that_reason() {
    let bin = motions();
    let dims = task_of(&bin, 70).dims();
    let base = |page: usize, offsets: Vec<f64>| {
        json!({
            "kind":"learn_mirror","model":model(),"motions":motions_path(),"page":page,
            "offsets_deg":offsets,"seeds":2
        })
    };
    let with = |key: &str, value: Value| {
        let mut request = base(70, vec![0.0; dims]);
        request[key] = value;
        request
    };
    let all_dims = Task::for_official_page(&bin, 10, JointGroup::All)
        .unwrap()
        .dims();
    for (request, reason) in [
        // 짝이 없는 쪽.
        (base(10, vec![0.0; all_dims]), "거울 짝이 없다"),
        // 다리만.
        (with("group", json!("all")), "legs 만"),
        (with("group", json!("arms")), "legs 만"),
        (with("group", json!("tail")), "arms / legs / all"),
        // 보정값: 길이, 유한하지 않은 값은 JSON 에 못 실으므로 길이만.
        (base(70, vec![1.0]), "개여야"),
        (base(12, vec![1.0]), "개여야"),
        // 씨앗.
        (with("seeds", json!(501)), "seeds 는"),
        (with("first_seed", json!(0)), "first_seed"),
        (with("seed_scheme", json!("shuffled")), "shuffled"),
        // 시간 배율.
        (with("time_pct", json!(10)), "시간 배율"),
        // 모르는 칸.
        (with("mirror_page", json!(71)), "mirror_page"),
        (with("with_reference", json!(true)), "with_reference"),
    ] {
        let v = call(&request);
        assert_eq!(v["ok"], false, "{request} → {v}");
        let error = v["error"].as_str().unwrap();
        assert!(error.contains(reason), "{reason}: {error}");
    }
    // seeds 0 이면 first_seed 는 보지 않는다(굴리지 않는다).
    let mut idle = with("seeds", json!(0));
    idle["first_seed"] = json!(0);
    assert_eq!(call(&idle)["ok"], true);
}
