//! 자기충돌 훑기([`forge_core::sim::scan_self_collision`]) 시험. `physics` 기능에서만 컴파일된다.
//!
//! 골든 파일은 C 기준 도구가 만든다:
//! `motiontest models/op2/scene.xml <motion_4096.bin> stand <쪽들> --scan | grep '^PAIR'`
#![cfg(feature = "physics")]

use std::path::PathBuf;

use forge_core::sim::{scan_self_collision, SCAN_MARGIN};

/// 기준 시나리오에 나오는 쪽 전부(골든을 만들 때 준 순서 그대로).
const PAGES: &[usize] = &[
    1, 2, 3, 4, 5, 6, 17, 23, 24, 27, 29, 31, 38, 41, 54, 9, 12, 13, 70, 71, 15, 16, 90, 91, 10, 11,
];

fn repo(path: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(path)
}

fn motions() -> Vec<u8> {
    std::fs::read(repo(
        "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
    ))
    .unwrap()
}

#[test]
fn matches_the_c_reference_tool_line_for_line() {
    let pairs = scan_self_collision(&repo("models/op2/scene.xml"), &motions(), PAGES).unwrap();
    let ours: Vec<String> = pairs
        .iter()
        .map(|p| {
            format!(
                "PAIR {} {} {:.4} {}",
                p.first, p.second, p.min_distance, p.page
            )
        })
        .collect();
    let golden = include_str!("data/op2_scan_golden.txt");
    let theirs: Vec<&str> = golden.lines().collect();
    assert_eq!(ours.len(), theirs.len());
    for (a, b) in ours.iter().zip(&theirs) {
        assert_eq!(a, b);
    }
}

#[test]
fn results_are_within_the_margin_and_repeatable() {
    let model = repo("models/op2/scene.xml");
    let bin = motions();
    let first = scan_self_collision(&model, &bin, &[1, 2]).unwrap();
    assert!(!first.is_empty());
    for pair in &first {
        assert!(pair.min_distance <= 2.0 * SCAN_MARGIN, "{pair:?}");
        assert_ne!(pair.first, pair.second);
        assert!(pair.page == 0 || pair.page == 1 || pair.page == 2);
    }
    assert_eq!(first, scan_self_collision(&model, &bin, &[1, 2]).unwrap());
    // 쪽을 주지 않으면 기본 자세만 본다.
    let rest = scan_self_collision(&model, &bin, &[]).unwrap();
    assert!(rest.iter().all(|p| p.page == 0));
}

#[test]
fn bad_inputs_are_errors() {
    let model = repo("models/op2/scene.xml");
    let bin = motions();
    assert!(scan_self_collision(&model, &bin, &[200]).is_err()); // 빈 쪽
    assert!(scan_self_collision(&model, &bin, &[0]).is_err());
    assert!(scan_self_collision(&model, &bin[..100], &[1]).is_err());
    assert!(scan_self_collision(&repo("models/op2/nope.xml"), &bin, &[1]).is_err());
}
