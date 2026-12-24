//! `physics` 기능을 켰을 때 실행 파일에 MuJoCo 를 찾을 rpath 를 넣는다.
//! 경로는 forge-core 의 빌드 스크립트가 알려 준다(리포의 vendor/mujoco).
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var_os("CARGO_FEATURE_PHYSICS").is_some() {
        if let Ok(rpath) = std::env::var("DEP_FORGE_MJ_RPATH") {
            println!("cargo:rustc-link-arg=-Wl,-rpath,{rpath}");
        }
    }
}
