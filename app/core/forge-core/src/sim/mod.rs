//! 물리 시뮬레이션(MuJoCo). `physics` 기능을 켰을 때만 컴파일된다.
//!
//! - [`engine`]: MuJoCo 모델 하나를 싣고 굴리는 안전한 포장.
//! - [`reference`]: 공식 모션 파일을 OP2 모델에서 재생하고 "서서 끝나는가"를 판정한다.
//! - [`learn`]: 공식 모션의 키프레임을 시뮬에서 다듬는 궤적 최적화(CMA-ES).
//! - [`request`]: 같은 기능을 JSON 요청·응답으로 내준다(앱이 FFI 로 쓰는 창구).
//!
//! MuJoCo 4.2.0 의 macOS 빌드가 arm64 전용이라 Apple Silicon 에서만 쓸 수 있다
//! (설계서 `docs/design/2026-12-24-motion-learning-pipeline.md` §15).

#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
compile_error!(
    "`physics` 기능은 Apple Silicon macOS 에서만 쓸 수 있다 (vendor/mujoco 가 arm64 전용)."
);

pub mod engine;
pub mod learn;
pub mod reference;
pub mod request;
pub mod scan;

pub use engine::{Engine, SimError};
pub use reference::{
    official_context, run_fuzz, run_reference, run_reference_recorded, run_reference_with,
    run_sweep, AppliedPerturbation, Frame, FuzzOutcome, PageOutcome, PerturbFactors, Perturbation,
    ReferenceOptions, ReferenceOutcome, ScenarioTally, StartPose, SCENARIOS,
};
pub use request::handle_request;
pub use scan::{scan_self_collision, PairDistance, SCAN_MARGIN};

/// 병렬 작업에 쓸 스레드 수. 코어 둘은 남겨 둔다 — 전부 쓰면 계산하는 동안 앱 화면이 굳는다.
pub(crate) fn worker_count(jobs: usize) -> usize {
    let cores = std::thread::available_parallelism().map_or(4, usize::from);
    cores.saturating_sub(2).max(1).min(jobs.max(1))
}

/// `jobs` 를 여러 스레드에 나눠 돌린다. 결과 순서는 입력 순서와 같다.
/// 작업 하나가 패닉하면 그 스레드가 맡았던 결과가 모두 `None` 이 된다(끝낸 것 포함) — 부르는 쪽은
/// `None` 을 실패한 실행으로 센다.
pub(crate) fn par_map<T: Sync, R: Send>(
    jobs: &[T],
    work: impl Fn(&T) -> R + Sync,
) -> Vec<Option<R>> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let next = AtomicUsize::new(0);
    let mut slots: Vec<Option<R>> = (0..jobs.len()).map(|_| None).collect();
    let done: Vec<(usize, R)> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..worker_count(jobs.len()))
            .map(|_| {
                scope.spawn(|| {
                    let mut out = Vec::new();
                    loop {
                        let k = next.fetch_add(1, Ordering::Relaxed);
                        let Some(job) = jobs.get(k) else { break };
                        out.push((k, work(job)));
                    }
                    out
                })
            })
            .collect();
        handles
            .into_iter()
            .flat_map(|h| h.join().unwrap_or_default())
            .collect()
    });
    for (k, r) in done {
        slots[k] = Some(r);
    }
    slots
}

#[cfg(test)]
mod pool_tests {
    use super::{par_map, worker_count};

    #[test]
    fn pool_leaves_room_and_keeps_order() {
        let cores = std::thread::available_parallelism().map_or(4, usize::from);
        assert!(worker_count(1000) >= 1);
        assert!(worker_count(1000) <= cores.saturating_sub(2).max(1));
        assert_eq!(worker_count(0), 1);
        assert_eq!(worker_count(1), 1);
        let jobs: Vec<u32> = (0..200).collect();
        let out = par_map(&jobs, |n| n * 2);
        assert_eq!(out, jobs.iter().map(|n| Some(n * 2)).collect::<Vec<_>>());
        assert!(par_map(&[] as &[u32], |n| *n).is_empty());
    }
}
