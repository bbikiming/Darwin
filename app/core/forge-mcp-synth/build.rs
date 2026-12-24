//! 워크스페이스를 `--features physics` 로 빌드하면 기능이 합쳐져 이 실행 파일도 MuJoCo 에
//! 링크된다. 그때 실행되도록 rpath 를 넣는다. 평소(기능 꺼짐)에는 아무 일도 하지 않는다.
fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    if let Ok(rpath) = std::env::var("DEP_FORGE_MJ_RPATH") {
        println!("cargo:rustc-link-arg=-Wl,-rpath,{rpath}");
    }
}
