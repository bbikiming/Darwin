//! `physics` 기능을 켰을 때만 MuJoCo 를 링크한다. 끄면 아무 일도 하지 않는다.
//!
//! MuJoCo 는 리포의 `vendor/mujoco/mujoco.framework` 에 들어 있다(4.2.0, macOS arm64 전용).
//! C 층(`physics/forge_mj.c`)은 시스템 `cc` 로 직접 컴파일한다 — 빌드 의존성을 늘리지 않는다.
use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=physics/forge_mj.c");
    if env::var_os("CARGO_FEATURE_PHYSICS").is_none() {
        return;
    }
    let os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    if os != "macos" || arch != "aarch64" {
        // src/sim/mod.rs 의 compile_error! 가 이유를 말해 준다.
        return;
    }

    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let vendor = manifest
        .join("../../../vendor/mujoco")
        .canonicalize()
        .unwrap_or_else(|e| {
            panic!("vendor/mujoco 를 찾지 못했다: {e}");
        });
    let lib_dir = vendor.join("mujoco.framework/Versions/A");
    // 헤더나 라이브러리를 바꾸면 C 층을 다시 컴파일한다.
    println!(
        "cargo:rerun-if-changed={}",
        lib_dir.join("Headers").display()
    );
    println!(
        "cargo:rerun-if-changed={}",
        lib_dir.join("libmujoco.4.2.0.dylib").display()
    );
    let out = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let object = out.join("forge_mj.o");
    let archive = out.join("libforge_mj.a");

    run(Command::new("cc")
        // 최소 macOS 는 MuJoCo 라이브러리(11.0)·Rust 의 arm64 기본값과 맞춘다. 안 주면 빌드한
        // 기계의 OS 버전이 박혀, 앱(최소 14)에 링크할 때 "더 새 버전용" 경고가 난다.
        .args([
            "-O2",
            "-Wall",
            "-arch",
            "arm64",
            "-mmacosx-version-min=11.0",
            "-c",
        ])
        .arg(format!("-F{}", vendor.display()))
        .arg(manifest.join("physics/forge_mj.c"))
        .arg("-o")
        .arg(&object));
    let _ = std::fs::remove_file(&archive);
    run(Command::new("ar").arg("crs").arg(&archive).arg(&object));

    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=static=forge_mj");
    println!("cargo:rustc-link-search=native={}", lib_dir.display());
    println!("cargo:rustc-link-lib=dylib=mujoco.4.2.0");
    // 라이브러리의 설치 이름이 @rpath/mujoco.framework/… 라서 실행 파일에 rpath 가 있어야 한다.
    // 이 줄은 이 패키지의 테스트·예제에만 적용된다. 다른 패키지의 실행 파일은 DEP_FORGE_MJ_RPATH 를
    // 읽어 직접 넣는다(forge-cli, forge-mcp-synth, forge-ffi 의 build.rs).
    println!("cargo:rustc-link-arg=-Wl,-rpath,{}", vendor.display());
    // 테스트 실행 파일은 target/<profile>/deps/ 에 있어 한 단계 더 올라간다.
    println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../../../../../vendor/mujoco");
    println!("cargo:rpath={}", vendor.display());
}

fn run(cmd: &mut Command) {
    let status = cmd
        .status()
        .unwrap_or_else(|e| panic!("{cmd:?} 실행 실패: {e}"));
    assert!(status.success(), "{cmd:?} 가 실패했다");
}
