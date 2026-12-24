//! forge-core 가 `physics` 기능으로 빌드되면 실행 파일에 MuJoCo 를 찾을 rpath 를 넣는다.
//! 경로는 forge-core 의 빌드 스크립트가 알려 준다(리포의 vendor/mujoco). 기능이 꺼져 있으면
//! 그 변수가 없어 아무 일도 하지 않는다.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if let Ok(rpath) = std::env::var("DEP_FORGE_MJ_RPATH") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,{rpath}");
        // 리포를 옮기거나 이름을 바꿔도 찾도록 실행 파일 기준 경로도 넣는다
        // (app/core/target/<profile>/ 에서 리포 루트까지 네 단계).
        println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../../../../vendor/mujoco");
    }
}
