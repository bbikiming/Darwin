//! 게이트가 공식 16개 페이지의 판정 등급을 바꾸지 않는지 고정한다.
//!
//! 게이트는 종전 검사(precheck_motion + V1 관절 한계 + V2 속도)의 합집합에 0 ms
//! 점프·진입 전이를 더했다. "더 엄격한 게이트가 지금 쓰는 모션을 막을 수 있다" 는
//! 위험을 데이터로 닫는다:
//!
//! 1. 벤더링된 `motion_4096.bin` 에는 play_time 0 인 step 이 **하나도 없다**
//!    (카탈로그 16개뿐 아니라 비어 있지 않은 모든 슬롯). 그래서 0 ms 규칙은 공식
//!    페이지의 판정을 바꾸지 않는다.
//! 2. 16개 페이지 각각에서 게이트의 규칙별 판정이 종전 검사기의 판정과 같다.
//! 3. 16개 페이지의 등급 스냅샷 — 누가 한계나 임계를 바꾸면 여기서 드러난다.

use std::path::PathBuf;

use forge_core::control::{ExecuteOptions, JointController};
use forge_core::dynamixel::Bus;
use forge_core::motion::bin4096::read_bin4096_file;
use forge_core::motion::{SafetyClass, OFFICIAL_CATALOG};
use forge_core::safety::gate::{gate_page, GateOptions, GatePageReport, GateRule, GateSeverity};
use forge_core::serial::LoopbackBus;
use forge_core::synth::library::{decode_raw_page, PageLibrary};
use forge_core::synth::validator::joint_limit::JointLimitValidator;
use forge_core::synth::validator::self_collision::SelfCollisionValidator;
use forge_core::synth::validator::velocity::VelocityValidator;
use forge_core::synth::validator::{Validator, ValidatorReport};

fn official_bin_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
}

fn has(report: &GatePageReport, rule: GateRule, severity: GateSeverity) -> bool {
    report
        .findings
        .iter()
        .any(|f| f.rule == rule && f.severity == severity)
}

/// 페이지 등급을 한 줄로 — 스냅샷 비교용.
fn class_line(id: u16, report: &GatePageReport) -> String {
    let mut tags: Vec<&str> = Vec::new();
    for (rule, sev, tag) in [
        (GateRule::HighRisk, GateSeverity::Hard, "high_risk!"),
        (GateRule::CautionClass, GateSeverity::Advisory, "caution"),
        (GateRule::JointLimit, GateSeverity::Hard, "joint_limit!"),
        (GateRule::Velocity, GateSeverity::Hard, "velocity!"),
        (GateRule::Velocity, GateSeverity::Advisory, "velocity"),
        (
            GateRule::SelfCollision,
            GateSeverity::Hard,
            "self_collision!",
        ),
        (GateRule::ZeroMsJump, GateSeverity::Hard, "zero_ms!"),
        (GateRule::EntryJump, GateSeverity::Hard, "entry!"),
    ] {
        if has(report, rule, sev) {
            tags.push(tag);
        }
    }
    format!(
        "{id}:{}",
        if tags.is_empty() {
            "pass".to_string()
        } else {
            tags.join(",")
        }
    )
}

#[test]
fn vendored_bin_has_no_zero_ms_steps_anywhere() {
    let raws = read_bin4096_file(&official_bin_path()).expect("vendored motion_4096.bin");
    let mut non_empty = 0;
    let mut offenders: Vec<String> = Vec::new();
    for raw in raws.iter().filter(|r| !r.is_empty()) {
        non_empty += 1;
        let page = decode_raw_page(raw, SafetyClass::Safe).expect("decode");
        for (k, step) in page.steps.iter().enumerate() {
            if step.play_time == 0 {
                offenders.push(format!("page {} '{}' step {k}", raw.index, raw.name));
            }
        }
    }
    assert!(
        non_empty >= 16,
        "expected the official pages, got {non_empty}"
    );
    assert!(
        offenders.is_empty(),
        "0 ms steps exist in the vendored bin — the zero_ms_jump rule must be re-examined \
         before it ships: {offenders:?}"
    );
}

#[test]
fn gate_agrees_with_the_legacy_checks_on_all_16_official_pages() {
    let lib = PageLibrary::from_official_bin(&official_bin_path()).expect("load");
    assert_eq!(
        lib.len(),
        OFFICIAL_CATALOG.len(),
        "all 16 catalog pages present"
    );

    let mut bus = Bus::new(LoopbackBus::default());
    let jc = JointController::new(&mut bus);

    for entry in OFFICIAL_CATALOG {
        let id = entry.id;
        let page = lib.get(id).expect("catalog page");

        // --- 종전 판정 ---
        let v1_fail = JointLimitValidator.validate(page).unwrap().is_fail();
        let v2 = VelocityValidator.validate(page).unwrap();
        let v3_fail = SelfCollisionValidator.validate(page).unwrap().is_fail();
        let precheck_unconfirmed = jc.precheck_motion(page, ExecuteOptions::default());
        let precheck_confirmed = jc.precheck_motion(page, ExecuteOptions { confirm_risk: true });

        // --- 게이트 (현재 자세 없음 = CLI/MCP/커밋과 같은 조건) ---
        let unconfirmed = gate_page(page, &GateOptions::default(), None);
        let confirmed = gate_page(
            page,
            &GateOptions {
                confirm_risk: true,
                ..Default::default()
            },
            None,
        );

        assert_eq!(
            has(&confirmed, GateRule::JointLimit, GateSeverity::Hard),
            v1_fail,
            "page {id}: joint_limit vs V1"
        );
        assert_eq!(
            has(&confirmed, GateRule::Velocity, GateSeverity::Hard),
            v2.is_fail(),
            "page {id}: hard velocity vs V2 Fail"
        );
        assert_eq!(
            !has(&confirmed, GateRule::Velocity, GateSeverity::Hard)
                && has(&confirmed, GateRule::Velocity, GateSeverity::Advisory),
            matches!(v2, ValidatorReport::Warn(_, _)),
            "page {id}: advisory velocity vs V2 Warn"
        );
        assert_eq!(
            has(&confirmed, GateRule::SelfCollision, GateSeverity::Hard),
            v3_fail,
            "page {id}: self_collision vs V3"
        );
        // precheck_motion 은 HighRisk 확인 + 자기충돌만 본다.
        assert_eq!(
            precheck_confirmed.is_err(),
            v3_fail,
            "page {id}: precheck(confirm) vs V3"
        );
        assert_eq!(
            has(&unconfirmed, GateRule::HighRisk, GateSeverity::Hard),
            entry.safety == SafetyClass::HighRisk,
            "page {id}: high_risk"
        );
        assert_eq!(
            precheck_unconfirmed.is_err(),
            entry.safety == SafetyClass::HighRisk || v3_fail,
            "page {id}: precheck(no confirm)"
        );

        // 새 규칙은 공식 페이지에 소견을 내지 않는다.
        for report in [&unconfirmed, &confirmed] {
            assert!(
                !report
                    .findings
                    .iter()
                    .any(|f| matches!(f.rule, GateRule::ZeroMsJump | GateRule::EntryJump)),
                "page {id}: new rules must not fire without a current pose: {report:?}"
            );
        }

        // 확인한 뒤의 차단 여부 == 종전 V1/V2/V3 중 하나라도 Fail.
        assert_eq!(
            confirmed.is_blocked(),
            v1_fail || v2.is_fail() || v3_fail,
            "page {id}: blocked-after-confirm vs legacy V1|V2|V3"
        );
    }
}

#[test]
fn official_page_class_snapshot() {
    let lib = PageLibrary::from_official_bin(&official_bin_path()).expect("load");
    let mut ids: Vec<u16> = OFFICIAL_CATALOG.iter().map(|e| e.id).collect();
    ids.sort_unstable();
    let actual: Vec<String> = ids
        .iter()
        .map(|id| {
            class_line(
                *id,
                &gate_page(lib.get(*id).unwrap(), &GateOptions::default(), None),
            )
        })
        .collect();
    // `!` = 하드. 현재 자세 없이(= CLI/MCP 와 같은 조건), 확인 없이 본 등급.
    //
    // 10/11(기립)·17(물구나무)·24(Wow!) 의 joint_limit 은 게이트가 새로 만든 것이
    // 아니다 — 종전 V1 이 이미 Fail 을 내던 페이지다 (위 일치 테스트가 증명).
    // 이 페이지들은 `fc_motion_play_slot` → `precheck_motion` 경로로는 지금도
    // 재생되며, 그때 `JointController` 가 한계로 조용히 clamp 한다. 그 경로는 이
    // 과제에서 바꾸지 않았다 (낙상 자동 복구가 10/11 을 쓴다).
    let expected = [
        "1:pass",
        "2:pass",
        "3:pass",
        "4:pass",
        "9:pass",
        "10:caution,joint_limit!",
        "11:caution,joint_limit!",
        "12:high_risk!,velocity",
        "13:high_risk!,velocity",
        "15:pass",
        "17:high_risk!,joint_limit!",
        "23:pass",
        "24:joint_limit!",
        "27:pass",
        "38:pass",
        "54:pass",
    ];
    assert_eq!(actual, expected);
}
