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

use forge_core::sim::{
    run_fuzz, run_reference, run_reference_with, Engine, PageOutcome, PerturbFactors, Perturbation,
    ReferenceOptions, StartPose, SCENARIOS,
};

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
    engine.step(8).expect("step");
    assert!((engine.time() - 0.008).abs() < 1e-12);
    assert!(engine.has_free_root());
}

const OPTIONS_GOLDEN: &str = include_str!("data/op2_options_golden.txt");

fn parse_gold(f: &[&str]) -> Gold {
    let num = |i: usize| f[i].parse::<f64>().expect("number");
    Gold {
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
    }
}

fn assert_page(label: &str, got: &PageOutcome, want: &Gold) {
    assert_eq!(got.page, want.page, "{label}");
    assert_eq!(got.play_ticks, want.ticks, "{label}: 틱 수");
    assert_eq!(got.target_hash, want.hash, "{label}: 목표값 해시");
    assert_eq!(got.clipped_ticks, want.clipped, "{label}: 잘린 틱");
    assert_eq!(
        got.max_tracking_joint, want.joint,
        "{label}: 추종 오차 관절"
    );
    let numbers = [
        got.end_tilt_deg,
        got.end_height,
        got.max_tilt_deg,
        got.min_height,
        got.max_torque,
        got.saturated_seconds,
        got.drift,
        got.yaw_change_deg,
        got.max_tracking_error,
    ];
    for (i, (value, expected)) in numbers.iter().zip(&want.numbers).enumerate() {
        assert_eq!(
            value.to_bits(),
            expected.to_bits(),
            "{label}: 지표 {i} {value:e} != {expected:e}"
        );
    }
}

/// C 도구의 옵션 표기(`--seed 3 --perturb fo …`)를 읽는다.
fn parse_options(words: &[&str]) -> ReferenceOptions {
    let mut options = ReferenceOptions::default();
    let (mut seed, mut factors, mut offset_deg) = (0u64, PerturbFactors::ALL, 2.9);
    let mut i = 0;
    while i < words.len() {
        let value = words[i + 1];
        match words[i] {
            "--seed" => seed = value.parse().expect("seed"),
            "--perturb" => factors = PerturbFactors::parse(value).expect("factors"),
            "--offset-deg" => offset_deg = value.parse().expect("offset"),
            "--kp-scale" => options.kp_scale = value.parse().expect("kp"),
            "--force" => options.force_limit = Some(value.parse().expect("force")),
            "--joint-friction" => {
                options.joint_friction = Some(value.parse().expect("joint friction"))
            }
            "--dt" => options.timestep = Some(value.parse().expect("dt")),
            other => panic!("모르는 옵션 {other}"),
        }
        i += 2;
    }
    if seed != 0 {
        options.perturbation = Some(Perturbation {
            seed,
            factors,
            offset_deg,
        });
    }
    options
}

/// 흔들기·게인 배율·토크 한계·시간 간격·마구잡이 입력도 C 도구와 비트 단위로 같아야 한다.
#[test]
fn options_and_fuzz_match_c_tool_bit_for_bit() {
    let model = repo("models/op2/scene.xml");
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    let lines: Vec<&str> = OPTIONS_GOLDEN.lines().collect();
    let (mut cases, mut fuzzes) = (0, 0);
    let mut i = 0;
    while i < lines.len() {
        let (head, tail) = lines[i].split_once(';').expect("CASE/FUZZ 줄");
        let head: Vec<&str> = head.split_whitespace().collect();
        let options = parse_options(&tail.split_whitespace().collect::<Vec<_>>());
        i += 1;
        match head[0] {
            "CASE" => {
                let start = StartPose::parse(head[1]).expect("start");
                let pages: Vec<usize> =
                    head[2..].iter().map(|p| p.parse().expect("page")).collect();
                let outcome =
                    run_reference_with(&model, &bin, start, &pages, &options).expect("runs");
                for got in &outcome.pages {
                    let f: Vec<&str> = lines[i].split_whitespace().collect();
                    assert_eq!(f[0], "GOLD");
                    assert_page(lines[i - 1], got, &parse_gold(&f));
                    i += 1;
                }
                assert_eq!(
                    outcome.perturbation.is_some(),
                    options.perturbation.is_some()
                );
                cases += 1;
            }
            "FUZZ" => {
                let seconds: f64 = head[1].parse().expect("seconds");
                let got = run_fuzz(&model, seconds, &options).expect("runs");
                let f: Vec<&str> = lines[i].split_whitespace().collect();
                assert_eq!(f[0], "GOLDFUZZ");
                let want: Vec<f64> = f[1..].iter().map(|x| x.parse().expect("number")).collect();
                for (value, expected) in [got.max_torque, got.worst_range_violation, got.end_height]
                    .iter()
                    .zip(&want)
                {
                    assert_eq!(value.to_bits(), expected.to_bits(), "{}", lines[i - 1]);
                }
                assert!(got.passed(), "수치 경고 없이 버텨야 한다");
                i += 1;
                fuzzes += 1;
            }
            other => panic!("모르는 줄 {other}"),
        }
    }
    assert_eq!((cases, fuzzes), (10, 3));
}

#[test]
fn scenario_list_matches_the_golden_file() {
    let from_file: Vec<(StartPose, Vec<usize>)> =
        scenarios().into_iter().map(|(s, p, _)| (s, p)).collect();
    let from_code: Vec<(StartPose, Vec<usize>)> =
        SCENARIOS.iter().map(|(s, p)| (*s, p.to_vec())).collect();
    assert_eq!(from_file, from_code);
}

#[test]
fn rejects_unusable_options() {
    let model = repo("models/op2/scene.xml");
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    let bad = [
        ReferenceOptions {
            kp_scale: 0.0,
            ..Default::default()
        },
        ReferenceOptions {
            kp_scale: f64::NAN,
            ..Default::default()
        },
        ReferenceOptions {
            force_limit: Some(-1.0),
            ..Default::default()
        },
        ReferenceOptions {
            joint_friction: Some(-0.1),
            ..Default::default()
        },
        ReferenceOptions {
            joint_friction: Some(f64::NAN),
            ..Default::default()
        },
        ReferenceOptions {
            timestep: Some(0.003),
            ..Default::default()
        },
        ReferenceOptions {
            perturbation: Some(Perturbation {
                seed: 0,
                factors: PerturbFactors::ALL,
                offset_deg: 2.9,
            }),
            ..Default::default()
        },
        ReferenceOptions {
            perturbation: Some(Perturbation {
                seed: 1,
                factors: PerturbFactors::ALL,
                offset_deg: f64::NAN,
            }),
            ..Default::default()
        },
    ];
    for options in &bad {
        assert!(
            run_reference_with(&model, &bin, StartPose::Stand, &[9], options).is_err(),
            "{options:?}"
        );
    }
    assert!(run_fuzz(&model, f64::INFINITY, &ReferenceOptions::default()).is_err());
    assert!(run_fuzz(&model, -1.0, &ReferenceOptions::default()).is_err());
    assert!(PerturbFactors::parse("fx").is_none());
}

/// MuJoCo 의 치명 오류(여기서는 작업 메모리 부족)가 프로세스를 죽이지 않고 오류로 돌아와야 한다.
#[test]
fn fatal_mujoco_error_becomes_an_error_value() {
    // 작업 메모리를 아주 작게 준 모델: 접촉을 풀다가 메모리가 모자란다.
    let mut balls = String::new();
    for i in 0..60 {
        balls += &format!(
            r#"<body pos="{x} 0 0.05"><freejoint/><geom size="0.05"/></body>"#,
            x = 0.01 * f64::from(i)
        );
    }
    let xml = format!(
        r#"<mujoco><size memory="20K"/><worldbody><geom type="plane" size="5 5 0.1"/>{balls}</worldbody></mujoco>"#
    );
    let path =
        std::env::temp_dir().join(format!("forge-sim-test-{}-fatal.xml", std::process::id()));
    std::fs::write(&path, xml).expect("write model");
    let loaded = Engine::load(&path);
    let _ = std::fs::remove_file(&path);
    let Ok(mut engine) = loaded else {
        return; // 싣는 단계에서 거부돼도 된다 — 죽지만 않으면 된다.
    };
    let mut failed = None;
    for _ in 0..200 {
        if let Err(e) = engine.step(1) {
            failed = Some(e.to_string());
            break;
        }
    }
    let message = failed.expect("작업 메모리가 모자라 오류가 나야 한다");
    assert!(message.contains("치명 오류"), "{message}");
    // 한 번 죽은 엔진은 계속 오류를 돌려준다(망가진 상태로 계속 돌지 않는다).
    assert!(engine.step(1).is_err());
    assert!(engine.forward().is_err());
    assert!(engine.reset().is_err());
}

// ───────────── 재생 시간 배율을 넣은 모션 파일 ─────────────

const TIMESCALE_GOLDEN: &str = include_str!("data/op2_timescale_golden.txt");

/// 기준값 파일의 한 건: `CASE <쪽> <배율 %> ; <시작 자세> <쪽들> ; <C 도구 옵션>` 줄과 그 뒤의 `GOLD` 줄들.
struct TimescaleCase {
    page: usize,
    pct: u32,
    start: StartPose,
    pages: Vec<usize>,
    options: String,
    gold: Vec<Gold>,
}

fn timescale_cases() -> Vec<TimescaleCase> {
    let mut out: Vec<TimescaleCase> = Vec::new();
    for line in TIMESCALE_GOLDEN.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        match f.first().copied() {
            Some("CASE") => {
                let parts: Vec<&str> = line.split(';').collect();
                assert_eq!(parts.len(), 3, "{line}");
                let scenario: Vec<&str> = parts[1].split_whitespace().collect();
                out.push(TimescaleCase {
                    page: f[1].parse().expect("page"),
                    pct: f[2].parse().expect("pct"),
                    start: StartPose::parse(scenario[0]).expect("start"),
                    pages: scenario[1..]
                        .iter()
                        .map(|p| p.parse().expect("page"))
                        .collect(),
                    options: parts[2].trim().to_string(),
                    gold: Vec::new(),
                });
            }
            Some("GOLD") => out
                .last_mut()
                .expect("CASE 뒤의 GOLD")
                .gold
                .push(parse_gold(&f)),
            _ => {}
        }
    }
    out
}

fn time_scaled(bin: &[u8], page: usize, pct: u32) -> Vec<u8> {
    use forge_core::sim::learn::{apply_time_scale, JointGroup, Task};
    let task = Task::for_official_page(bin, page, JointGroup::Legs).expect("task");
    let scaled = apply_time_scale(bin, &task, pct).expect("scale");
    assert_eq!(scaled.clamped_steps, 0);
    scaled.bin
}

/// 재생 시간 배율([`forge_core::sim::learn::apply_time_scale`])을 넣은 모션 파일에서도 Rust 실행이
/// C 기준 도구와 비트 단위로 같다. 배율은 재생기에 들어가기 전의 파일 변환이라 두 재생기는 손대지 않았다 —
/// 이 시험은 "바뀐 바이트를 두 구현이 같은 궤적으로 읽는다"를 지킨다(짧아진 스텝의 가감속, 줄어든 멈춤).
///
/// 기준값(`tests/data/op2_timescale_golden.txt`)을 다시 뽑는 법 — `run_reference_motions.sh` 는 쓰지 않는다:
/// ```sh
/// # 1) 배율을 넣은 모션 파일을 내보낸다(<쪽>_<배율>.bin).
/// FORGE_TIMESCALE_EXPORT=/tmp/ts cargo test -p forge-core --features physics \
///     --test sim_reference_golden -- --ignored export_time_scaled_motion_files
/// # 2) CASE 줄마다 무수정 motiontest 로 돌려 GOLD 줄을 받는다.
/// ./motiontest models/op2/scene.xml /tmp/ts/70_70.bin stand 9 70 --seed 5003 --joint-friction 0.1 --golden | grep '^GOLD'
/// ```
#[test]
fn time_scaled_motions_match_c_tool_bit_for_bit() {
    let model = repo("models/op2/scene.xml");
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    let cases = timescale_cases();
    assert_eq!(cases.len(), 4);
    for case in &cases {
        let label = format!(
            "page {} × {} % ; {:?} {:?} ; {}",
            case.page, case.pct, case.start, case.pages, case.options
        );
        let scaled = time_scaled(&bin, case.page, case.pct);
        let options = parse_options(&case.options.split_whitespace().collect::<Vec<_>>());
        let outcome =
            run_reference_with(&model, &scaled, case.start, &case.pages, &options).expect("runs");
        assert_eq!(outcome.pages.len(), case.gold.len(), "{label}");
        for (got, want) in outcome.pages.iter().zip(&case.gold) {
            assert_page(&label, got, want);
        }
    }
    // 70번 쪽 70 %: 재생이 130틱에서 97틱으로 준다. 앞 쪽(9)은 그대로 129틱이다.
    let first = &cases[0];
    assert_eq!((first.page, first.pct), (70, 70));
    assert_eq!((first.gold[0].ticks, first.gold[1].ticks), (129, 97));
    assert_eq!(first.gold[1].hash, 0xb60b_58d7_92b7_00c9);
}

/// 기준값을 다시 뽑을 때 쓰는 내보내기. `FORGE_TIMESCALE_EXPORT` 가 가리키는 폴더에 CASE 마다
/// `<쪽>_<배율>.bin` 을 쓴다. 변수가 없으면 아무것도 하지 않는다.
#[test]
#[ignore = "기준값을 다시 뽑을 때만 쓴다"]
fn export_time_scaled_motion_files() {
    let Some(dir) = std::env::var_os("FORGE_TIMESCALE_EXPORT").map(PathBuf::from) else {
        return;
    };
    let bin = std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .expect("official motion file");
    std::fs::create_dir_all(&dir).expect("폴더");
    for case in timescale_cases() {
        let path = dir.join(format!("{}_{}.bin", case.page, case.pct));
        std::fs::write(&path, time_scaled(&bin, case.page, case.pct)).expect("쓰기");
        println!("{}", path.display());
    }
}
