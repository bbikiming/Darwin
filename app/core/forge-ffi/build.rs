use std::env;
use std::path::PathBuf;

fn main() {
    let crate_dir = env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR not set");
    let out_dir = env::var("OUT_DIR").expect("OUT_DIR not set");

    println!("cargo:rerun-if-changed=src/lib.rs");
    println!("cargo:rerun-if-changed=cbindgen.toml");

    // forge-core 가 `physics` 기능으로 빌드됐을 때만 있다: MuJoCo 를 찾을 rpath.
    if let Ok(rpath) = env::var("DEP_FORGE_MJ_RPATH") {
        // 동적 라이브러리와 이 패키지의 시험 실행 파일 모두에 넣는다.
        println!("cargo:rustc-link-arg=-Wl,-rpath,{rpath}");
    }

    // Generate header into OUT_DIR (will be copied to dist/ by build-mac.sh).
    let header_out = PathBuf::from(&out_dir).join("forge_core.h");
    match cbindgen::Builder::new()
        .with_crate(&crate_dir)
        .with_config(
            cbindgen::Config::from_file(PathBuf::from(&crate_dir).join("cbindgen.toml"))
                .expect("read cbindgen.toml"),
        )
        .generate()
    {
        Ok(b) => {
            b.write_to_file(&header_out);
            println!(
                "cargo:warning=cbindgen generated header at {}",
                header_out.display()
            );
        }
        Err(e) => {
            // Don't fail the build for cbindgen issues — header can be regenerated manually.
            println!("cargo:warning=cbindgen generation failed: {}", e);
        }
    }
}
