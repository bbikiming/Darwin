//! JSON 요청 창구([`forge_core::sim::handle_request`]) 시험. `physics` 기능에서만 컴파일된다.
#![cfg(feature = "physics")]

use std::path::PathBuf;

use forge_core::sim::{handle_request, run_reference, StartPose};
use serde_json::{json, Value};

fn repo(path: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

fn model() -> PathBuf {
    repo("models/op2/scene.xml")
}

fn motions() -> PathBuf {
    repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
}

fn call(request: &Value) -> Value {
    serde_json::from_str(&handle_request(&request.to_string())).expect("응답은 JSON")
}

#[test]
fn motion_response_carries_the_same_numbers_as_the_rust_api() {
    let v = call(&json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9,12]}));
    assert_eq!(v["ok"], true, "{v}");
    let bin = std::fs::read(motions()).unwrap();
    let direct = run_reference(&model(), &bin, StartPose::Stand, &[9, 12]).unwrap();
    assert_eq!(v["passed"], direct.passed());
    for (got, want) in v["pages"].as_array().unwrap().iter().zip(&direct.pages) {
        assert_eq!(got["page"], want.page);
        assert_eq!(got["upright"], want.upright);
        // JSON 을 거쳐도 숫자가 한 자리도 달라지지 않는다.
        assert_eq!(
            got["max_tilt_deg"].as_f64().unwrap().to_bits(),
            want.max_tilt_deg.to_bits()
        );
        assert_eq!(
            got["end_height"].as_f64().unwrap().to_bits(),
            want.end_height.to_bits()
        );
    }
    assert!(v["perturbation"].is_null());
}

#[test]
fn a_fall_is_a_result_not_an_error() {
    // 눕기(90)만 하고 끝나면 서 있지 않다.
    let v = call(&json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9,90]}));
    assert_eq!(v["ok"], true);
    assert_eq!(v["passed"], false);
    assert_eq!(v["pages"][1]["upright"], false);
}

#[test]
fn official_page_runs_in_its_reference_context() {
    // 일어서기(10)는 엎드린 자세에서 시작해야 뜻이 있다.
    let v = call(&json!({"kind":"official","model":model(),"motions":motions(),"page":10}));
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(
        (v["start"].clone(), v["in_reference_set"].clone()),
        (json!("prone"), json!(true))
    );
    assert_eq!(v["passed"], true);
    assert!(v["pages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|p| p["page"] == 10));
    // 기준 시나리오에 없는 쪽(237, 빠른 앉았다 일어서기)은 혼자 돌리고 그렇다고 알린다.
    let v = call(&json!({"kind":"official","model":model(),"motions":motions(),"page":237}));
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(
        (v["start"].clone(), v["in_reference_set"].clone()),
        (json!("stand"), json!(false))
    );
    // 빈 쪽은 오류다.
    let v = call(&json!({"kind":"official","model":model(),"motions":motions(),"page":200}));
    assert_eq!(v["ok"], false);
}

#[test]
fn options_are_applied() {
    let v = call(
        &json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9,13],
        "options":{"seed":3,"perturb":"fm","kp_scale":4.0}}),
    );
    assert_eq!(v["ok"], true, "{v}");
    assert!(v["perturbation"]["friction"].as_f64().unwrap() < 1.0);
    assert_eq!(v["perturbation"]["gain"], 1.0);
}

#[test]
fn sweep_and_fuzz_and_version() {
    let v = call(&json!({"kind":"sweep","model":model(),"motions":motions()}));
    assert_eq!(v["ok"], true, "{v}");
    assert_eq!(
        (v["total"].clone(), v["passed"].clone(), v["errors"].clone()),
        (json!(22), json!(22), json!(0))
    );
    assert_eq!(v["scenarios"].as_array().unwrap().len(), 22);
    // 기준 모델 한 번씩은 표본이 아니라 구간을 내지 않는다.
    assert!(v["scenarios"]
        .as_array()
        .unwrap()
        .iter()
        .all(|s| s.get("pass_ci95").is_none()));
    let v = call(
        &json!({"kind":"sweep","model":model(),"motions":motions(),"seeds":2,"options":{"perturb":"g"}}),
    );
    assert_eq!(
        (v["total"].clone(), v["runs_per_scenario"].clone()),
        (json!(44), json!(2))
    );
    // 흔든 모델 둘 이상이면 시나리오마다 통과율의 95% 구간이 붙는다. 합계에는 붙지 않는다.
    assert!(v.get("pass_ci95").is_none());
    for scenario in v["scenarios"].as_array().unwrap() {
        let interval = scenario["pass_ci95"].as_array().expect("구간");
        let (lo, hi) = (interval[0].as_f64().unwrap(), interval[1].as_f64().unwrap());
        let rate = scenario["passed"].as_f64().unwrap() / scenario["runs"].as_f64().unwrap();
        assert!(interval.len() == 2 && 0.0 <= lo && lo <= rate && rate <= hi && hi <= 1.0);
    }
    let v = call(&json!({"kind":"fuzz","model":model(),"seconds":2.0}));
    assert_eq!(
        (v["ok"].clone(), v["passed"].clone()),
        (json!(true), json!(true))
    );
    assert_eq!(call(&json!({"kind":"version"}))["mujoco"], "4.2.0");
}

#[test]
fn bad_requests_are_reported_not_panicked() {
    let cases = [
        json!({}),
        json!({"kind":"motion"}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[]}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9],"start":"upside"}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9],"typo":1}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9],"options":{"perturb":"z"}}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[9],"options":{"dt":0.003}}),
        json!({"kind":"motion","model":"/nonexistent/scene.xml","motions":motions(),"pages":[9]}),
        json!({"kind":"motion","model":model(),"motions":"/nonexistent.bin","pages":[9]}),
        json!({"kind":"motion","model":model(),"motions":motions(),"pages":[200]}),
        json!({"kind":"sweep","model":model(),"motions":motions(),"seeds":1_000_000}),
        json!({"kind":"fuzz","model":model(),"seconds":-1.0}),
    ];
    for request in &cases {
        let v = call(request);
        assert_eq!(v["ok"], false, "{request} -> {v}");
        assert!(v["error"].as_str().is_some_and(|e| !e.is_empty()));
    }
    for text in ["", "[]", "nonsense", "{\"kind\":3}"] {
        let v: Value = serde_json::from_str(&handle_request(text)).unwrap();
        assert_eq!(v["ok"], false);
    }
}
