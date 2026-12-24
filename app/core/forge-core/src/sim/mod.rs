//! 물리 시뮬레이션(MuJoCo). `physics` 기능을 켰을 때만 컴파일된다.
//!
//! - [`engine`]: MuJoCo 모델 하나를 싣고 굴리는 안전한 포장.
//! - [`reference`]: 공식 모션 파일을 OP2 모델에서 재생하고 "서서 끝나는가"를 판정한다.
//!
//! MuJoCo 4.2.0 의 macOS 빌드가 arm64 전용이라 Apple Silicon 에서만 쓸 수 있다
//! (설계서 `docs/design/2026-12-24-motion-learning-pipeline.md` §15).

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
compile_error!(
    "`physics` 기능은 Apple Silicon macOS 에서만 쓸 수 있다 (vendor/mujoco 가 arm64 전용)."
);

pub mod engine;
pub mod reference;

pub use engine::{Engine, SimError};
pub use reference::{
    run_fuzz, run_reference, run_reference_with, AppliedPerturbation, FuzzOutcome, PageOutcome,
    PerturbFactors, Perturbation, ReferenceOptions, ReferenceOutcome, StartPose, SCENARIOS,
};
