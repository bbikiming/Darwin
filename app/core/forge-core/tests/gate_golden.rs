//! 게이트 리포트의 골든 JSON — CLI·MCP·FFI·Swift 가 같은 파일과 비교한다.
//!
//! 이 테스트는 forge-core 가 내는 바이트를 고정한다. 나머지 세 crate 와 Swift
//! 테스트는 각자의 진입점(`forge synth validate --json`, MCP `validate`,
//! `fc_motion_validate`)이 **같은 파일** 과 일치하는지 본다.
//!
//! 리포트 형식을 의도적으로 바꿨다면:
//! `UPDATE_GATE_GOLDEN=1 cargo test -p forge-core --test gate_golden`
//! 으로 다시 쓰고, diff 를 읽고, `GATE_SCHEMA_VERSION` 을 올릴지 판단한다.

use std::path::PathBuf;

use forge_core::safety::gate::{
    parse_request_or_motion, validate_request, validate_request_json, GateRule, GateSeverity,
    GateVerdict,
};

fn fixture(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
}

#[test]
fn golden_request_produces_golden_report() {
    let request = std::fs::read_to_string(fixture("gate_golden_request.json")).unwrap();
    let actual = validate_request_json(&request).expect("gate");
    let golden_path = fixture("gate_golden_report.json");
    if std::env::var_os("UPDATE_GATE_GOLDEN").is_some() {
        std::fs::write(&golden_path, format!("{actual}\n")).unwrap();
    }
    let golden = std::fs::read_to_string(&golden_path).expect("golden report");
    assert_eq!(actual, golden.trim_end(), "gate report drifted from golden");
}

/// 골든 픽스처가 규칙을 하나씩은 다 건드리는지 — 픽스처가 조용히 빈약해지면
/// "세 경로가 같다" 는 검사가 의미를 잃는다.
#[test]
fn golden_fixture_exercises_every_rule() {
    let request = std::fs::read_to_string(fixture("gate_golden_request.json")).unwrap();
    let report = validate_request(&request).unwrap();
    assert_eq!(report.verdict, GateVerdict::Blocked);
    // 픽스처는 세 페이지 묶음이다 — 주어진 자세는 첫 페이지의 출발점일 뿐이라
    // 둘째·셋째 페이지의 진입은 검사하지 못했다고 보고한다.
    assert!(!report.entry_checked);
    let seen = |rule: GateRule, sev: GateSeverity| {
        report
            .pages
            .iter()
            .flat_map(|p| p.findings.iter())
            .any(|f| f.rule == rule && f.severity == sev)
    };
    for (rule, sev) in [
        (GateRule::CautionClass, GateSeverity::Advisory),
        (GateRule::HighRisk, GateSeverity::Hard),
        (GateRule::JointLimit, GateSeverity::Hard),
        (GateRule::Velocity, GateSeverity::Advisory),
        (GateRule::ZeroMsJump, GateSeverity::Hard),
        // 진입에는 권고 구간이 없다 — entry_jump 는 항상 하드.
        (GateRule::EntryJump, GateSeverity::Hard),
    ] {
        assert!(seen(rule, sev), "golden fixture lacks {rule:?}/{sev:?}");
    }
    assert!(
        !seen(GateRule::EntryJump, GateSeverity::Advisory),
        "entry findings are never advisory"
    );
    assert_eq!(
        report.pages[2].verdict,
        GateVerdict::Pass,
        "third page is the clean one"
    );
}

#[test]
fn a_bare_motion_file_is_accepted_as_a_request_with_default_options() {
    let request = std::fs::read_to_string(fixture("gate_golden_request.json")).unwrap();
    let parsed = parse_request_or_motion(&request).unwrap();
    assert!(parsed.options.current_pose.is_some());

    let bare = parsed.motion.to_json_pretty().unwrap();
    let from_bare = parse_request_or_motion(&bare).unwrap();
    assert_eq!(from_bare.motion, parsed.motion);
    assert!(from_bare.options.current_pose.is_none());
    assert!(parse_request_or_motion("not json").is_err());
}
