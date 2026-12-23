//! 주입 가능한 시간축 — `Clock` trait + 실제(`SystemClock`)·수동(`ManualClock`) 구현.
//!
//! # 왜 필요한가
//!
//! 재생·제어 루프가 `std::thread::sleep` 을 직접 부르면 테스트가 실제 시간만큼
//! 걸리고(1.6 초짜리 페이지 = 1.6 초짜리 테스트), 타이밍이 호스트 부하에 따라
//! 흔들려 "정확히 몇 tick 을 잤는가" 를 단언할 수 없다. 시간을 trait 뒤로 숨기면
//! 같은 루프를 수동 clock 으로 즉시·결정론적으로 돌릴 수 있다 (ADR-013 의
//! `MockClock` 항목).
//!
//! # 범위
//!
//! 이 모듈은 **시간을 읽고 기다리는 통로**만 바꾼다. 실 로봇 경로의 기본값은
//! `SystemClock` 이고 그 동작은 종전 `std::thread::sleep` 과 같다.

use std::sync::Mutex;
use std::time::{Duration, Instant};

/// 시간을 읽고(`now`) 기다리는(`sleep`) 최소 인터페이스.
///
/// `Send + Sync` — 재생 스레드와 취소 스레드가 같은 clock 을 공유할 수 있어야 한다.
pub trait Clock: Send + Sync {
    /// clock 원점(생성 시점)부터 흐른 단조 시간.
    ///
    /// `Instant` 가 아닌 `Duration` 을 돌려주는 이유: 수동 clock 은 임의의
    /// `Instant` 를 만들 수 없고, 원점 기준 경과 시간이면 두 구현이 같은 타입을 쓴다.
    fn now(&self) -> Duration;

    /// `duration` 만큼 기다린다. 수동 clock 은 블록하지 않고 시간만 전진시킨다.
    fn sleep(&self, duration: Duration);
}

/// 실제 시간 — `Instant` 기반 단조 시각 + `std::thread::sleep`.
#[derive(Debug, Clone, Copy)]
pub struct SystemClock {
    origin: Instant,
}

impl SystemClock {
    /// 지금을 원점으로 하는 system clock.
    pub fn new() -> Self {
        Self {
            origin: Instant::now(),
        }
    }
}

impl Default for SystemClock {
    fn default() -> Self {
        Self::new()
    }
}

impl Clock for SystemClock {
    fn now(&self) -> Duration {
        self.origin.elapsed()
    }

    fn sleep(&self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

#[derive(Debug, Default)]
struct ManualState {
    now: Duration,
    sleep_count: u64,
    total_slept: Duration,
}

/// 수동 시간 — `sleep` 이 블록하지 않고 가상 시각만 전진시킨다.
///
/// 테스트·헤드리스 스텝용. `sleep` 호출 횟수와 누적 시간을 기록하므로
/// "정확히 N tick, 합계 M ms" 를 단언할 수 있다.
///
/// 실 로봇 경로에 넣으면 대기 없이 명령이 연달아 나가므로 **절대 실 버스와
/// 함께 쓰지 않는다**.
#[derive(Debug, Default)]
pub struct ManualClock {
    state: Mutex<ManualState>,
}

impl ManualClock {
    /// 가상 시각 0 에서 시작하는 수동 clock.
    pub fn new() -> Self {
        Self::default()
    }

    /// `sleep` 을 거치지 않고 가상 시각만 전진 (sleep 통계에는 잡히지 않는다).
    pub fn advance(&self, duration: Duration) {
        let mut s = self.lock();
        s.now = s.now.saturating_add(duration);
    }

    /// 지금까지 `sleep` 이 호출된 횟수.
    pub fn sleep_count(&self) -> u64 {
        self.lock().sleep_count
    }

    /// 지금까지 `sleep` 으로 요청된 시간의 합.
    pub fn total_slept(&self) -> Duration {
        self.lock().total_slept
    }

    /// poison 된 lock 도 그대로 쓴다 — 상태가 정수 3 개라 부분 갱신으로 깨질 불변식이 없고,
    /// 테스트 한 곳의 panic 이 다른 단언을 PoisonError 로 가리는 것을 막는다.
    fn lock(&self) -> std::sync::MutexGuard<'_, ManualState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Clock for ManualClock {
    fn now(&self) -> Duration {
        self.lock().now
    }

    fn sleep(&self, duration: Duration) {
        let mut s = self.lock();
        s.now = s.now.saturating_add(duration);
        s.total_slept = s.total_slept.saturating_add(duration);
        s.sleep_count += 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn system_clock_is_monotonic_and_really_sleeps() {
        let clock = SystemClock::new();
        let before = clock.now();
        clock.sleep(Duration::from_millis(5));
        let after = clock.now();
        assert!(
            after >= before + Duration::from_millis(5),
            "system sleep must take real time: before={before:?} after={after:?}"
        );
    }

    #[test]
    fn manual_clock_sleep_advances_without_blocking() {
        let clock = ManualClock::new();
        let wall = Instant::now();
        // 가상 1 시간 — 실제로 잤다면 테스트가 끝나지 않는다.
        for _ in 0..3600 {
            clock.sleep(Duration::from_secs(1));
        }
        assert_eq!(clock.now(), Duration::from_secs(3600));
        assert_eq!(clock.sleep_count(), 3600);
        assert_eq!(clock.total_slept(), Duration::from_secs(3600));
        assert!(
            wall.elapsed() < Duration::from_millis(500),
            "manual sleep must not block (took {:?})",
            wall.elapsed()
        );
    }

    #[test]
    fn manual_clock_advance_moves_now_but_not_sleep_stats() {
        let clock = ManualClock::new();
        clock.advance(Duration::from_millis(250));
        assert_eq!(clock.now(), Duration::from_millis(250));
        assert_eq!(clock.sleep_count(), 0);
        assert_eq!(clock.total_slept(), Duration::ZERO);

        clock.sleep(Duration::from_millis(8));
        assert_eq!(clock.now(), Duration::from_millis(258));
        assert_eq!(clock.sleep_count(), 1);
        assert_eq!(clock.total_slept(), Duration::from_millis(8));
    }

    #[test]
    fn manual_clock_saturates_instead_of_overflowing() {
        let clock = ManualClock::new();
        clock.advance(Duration::MAX);
        clock.sleep(Duration::from_secs(1));
        assert_eq!(clock.now(), Duration::MAX);
    }

    #[test]
    fn clock_is_usable_as_shared_trait_object() {
        // 재생 스레드와 관찰 스레드가 같은 clock 을 공유하는 실제 사용 형태.
        let clock: std::sync::Arc<ManualClock> = std::sync::Arc::new(ManualClock::new());
        let shared: std::sync::Arc<dyn Clock> = clock.clone();
        let t = std::thread::spawn(move || shared.sleep(Duration::from_millis(8)));
        t.join().unwrap();
        assert_eq!(clock.now(), Duration::from_millis(8));
    }
}
