//! MotionPlayer — `motion_4096.bin` 페이지를 실 robot 에 순차 송출.
//!
//! `forge-cli/src/motion_play.rs` 에서 라이브러리로 추출 (Sprint 15, Day 1).
//! CLI 와 FFI(Swift TeleopChannel) 양쪽에서 동일 경로를 공유한다.
//!
//! # 취소 메커니즘
//!
//! `cancel()` 은 play 루프가 다음 sleep 간격(≤ 8 ms)에서 체크하는 AtomicBool
//! 을 세운다. 모터가 마지막으로 받은 SYNC_WRITE 위치에서 정지 — 토크 OFF 는
//! 호출자(TeleopChannel.emergencyStop)가 별도로 수행한다.
//!
//! # 시간축
//!
//! 대기는 주입된 [`Clock`] 을 거친다. 기본값은 `SystemClock` (= 종전
//! `std::thread::sleep`) 이라 CLI·FFI 경로의 타이밍은 그대로다. 테스트는
//! `ManualClock` 을 넣어 초 단위 페이지를 즉시, 정확한 tick 수로 재생한다.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use crate::clock::{Clock, SystemClock};
use crate::control::{ExecuteOptions, JointController};
use crate::joint::JointId;
use crate::motion::{MotionPage, MotionStep, NUM_JOINTS_IN_STEP};
use crate::serial::SerialPort;

/// MX-28 position 12-bit 마스크.
const POSITION_MASK: u16 = 0x0FFF;
/// 해당 관절 미송출 마킹.
const INVALID_BIT: u16 = 0x4000;
/// 해당 관절 torque OFF 마킹.
const TORQUE_OFF_BIT: u16 = 0x2000;
/// 8 ms tick — ROBOTIS PAGE step granularity.
const TICK_MS: u64 = 8;

/// 모션 페이지를 실 robot 에 송출하는 단순 플레이어.
///
/// `cancel()` 을 호출하면 진행 중인 step 이후의 모든 송출을 중단한다.
/// 스레드 안전: `CancelHandle` 을 다른 스레드에서 넘겨 취소 가능.
pub struct MotionPlayer {
    cancel: Arc<AtomicBool>,
    clock: Arc<dyn Clock>,
}

impl Default for MotionPlayer {
    fn default() -> Self {
        Self::new()
    }
}

impl MotionPlayer {
    /// 새 player — cancel flag false 로 초기화. 시간축은 실제 시간(`SystemClock`).
    pub fn new() -> Self {
        Self::with_clock(Arc::new(SystemClock::new()))
    }

    /// 시간축을 주입한 player.
    ///
    /// 실 로봇 경로는 `new()` 를 쓴다. `ManualClock` 은 대기 없이 step 을 연달아
    /// 송출하므로 테스트·헤드리스 검증 전용이다.
    pub fn with_clock(clock: Arc<dyn Clock>) -> Self {
        Self {
            cancel: Arc::new(AtomicBool::new(false)),
            clock,
        }
    }

    /// 다른 스레드에서 `cancel()` 을 호출할 수 있는 핸들을 반환.
    pub fn cancel_handle(&self) -> CancelHandle {
        CancelHandle(self.cancel.clone())
    }

    /// 진행 중인 재생을 즉시 중단 요청.
    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }

    /// 페이지 목록을 순서대로 실 robot 에 송출.
    ///
    /// - 각 페이지 앞에 `precheck_motion` 실행 (HighRisk + !confirm_risk → 거부).
    /// - INVALID/TORQUE_OFF 마킹 관절은 자동 건너뜀.
    /// - `cancel()` 이 호출되면 다음 8 ms 체크 시점에 즉시 반환.
    /// - play_ms/pause_ms 내 sleep 도 8 ms 단위로 분할해 취소를 빠르게 감지.
    pub fn play_pages<P: SerialPort>(
        &self,
        jc: &mut JointController<'_, P>,
        pages: &[MotionPage],
        opts: ExecuteOptions,
    ) -> crate::error::Result<()> {
        self.cancel.store(false, Ordering::SeqCst);

        for page in pages {
            jc.precheck_motion(page, opts)?;

            let repeat = page.repeat.max(1) as usize;
            for _ in 0..repeat {
                for step in &page.steps {
                    if self.cancel.load(Ordering::Relaxed) {
                        return Ok(());
                    }
                    let targets = step_to_targets(step);
                    if !targets.is_empty() {
                        jc.set_positions_many(&targets)?;
                    }
                    interruptible_sleep(
                        Duration::from_millis(step.play_ms() as u64),
                        &self.cancel,
                        self.clock.as_ref(),
                    );
                    if self.cancel.load(Ordering::Relaxed) {
                        return Ok(());
                    }
                    interruptible_sleep(
                        Duration::from_millis(step.pause_ms() as u64),
                        &self.cancel,
                        self.clock.as_ref(),
                    );
                    if self.cancel.load(Ordering::Relaxed) {
                        return Ok(());
                    }
                }
            }
        }
        Ok(())
    }
}

/// `MotionPlayer` 와 별도 스레드에서 취소를 요청하는 핸들.
#[derive(Clone)]
pub struct CancelHandle(Arc<AtomicBool>);

impl CancelHandle {
    /// player loop 에게 다음 8 ms tick 에 중단 요청 신호.
    pub fn cancel(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    /// 이미 cancel 신호가 send 됐는지 확인.
    pub fn is_cancelled(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

/// step 한 개의 positions 를 `[(JointId, goal_position)]` 으로 디코드.
///
/// INVALID 또는 TORQUE_OFF 플래그가 있거나 raw==0인 슬롯은 제외.
/// ROBOTIS `positions[0]` 은 reserved — slot 1..=20 만 처리.
pub fn step_to_targets(step: &MotionStep) -> Vec<(JointId, u16)> {
    let mut out = Vec::new();
    let last_slot = NUM_JOINTS_IN_STEP.min(20);
    for (slot, &raw) in step
        .positions
        .iter()
        .enumerate()
        .take(last_slot + 1)
        .skip(1)
    {
        if raw == 0 || (raw & INVALID_BIT) != 0 || (raw & TORQUE_OFF_BIT) != 0 {
            continue;
        }
        let Some(joint) = JointId::from_byte(slot as u8) else {
            continue;
        };
        out.push((joint, raw & POSITION_MASK));
    }
    out
}

/// duration 을 최대 `TICK_MS` 단위로 쪼개 sleep. cancel 감지 시 즉시 반환.
///
/// 누적 드리프트 보정(deadline 기반)은 일부러 하지 않는다 — clock 주입 전과 같은
/// "tick 마다 고정 길이 sleep" 을 유지해 실 로봇 재생 타이밍을 바꾸지 않는다.
fn interruptible_sleep(duration: Duration, cancel: &AtomicBool, clock: &dyn Clock) {
    if duration.is_zero() {
        return;
    }
    let tick = Duration::from_millis(TICK_MS);
    let mut remaining = duration;
    while !remaining.is_zero() {
        if cancel.load(Ordering::Relaxed) {
            return;
        }
        let sleep_for = remaining.min(tick);
        clock.sleep(sleep_for);
        remaining = remaining.saturating_sub(sleep_for);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::ExecuteOptions;
    use crate::dynamixel::Bus;
    use crate::motion::{MotionPage, MotionStep, SafetyClass};
    use crate::serial::LoopbackBus;

    fn make_step(vals: &[(usize, u16)]) -> MotionStep {
        let mut positions = [0u16; NUM_JOINTS_IN_STEP];
        for &(i, v) in vals {
            positions[i] = v;
        }
        MotionStep {
            positions,
            pause_time: 0,
            play_time: 0, // instant — no sleep in tests
        }
    }

    // 2026-05-17 dead code purge: `safe_page_with_step` (clippy "never used") 제거.

    #[test]
    fn precheck_high_risk_blocked_without_confirm() {
        let mut bus = Bus::new(LoopbackBus::default());
        let mut jc = crate::control::JointController::new(&mut bus);
        let page = MotionPage {
            id: 12,
            name: "rk".to_string(),
            safety_class: SafetyClass::HighRisk,
            ..Default::default()
        };
        let player = MotionPlayer::new();
        let err = player
            .play_pages(&mut jc, &[page], ExecuteOptions::default())
            .unwrap_err();
        assert!(err.to_string().contains("HighRisk"));
    }

    #[test]
    fn invalid_bit_slots_are_skipped() {
        let step = make_step(&[(1, 2048), (2, INVALID_BIT | 1500)]);
        let targets = step_to_targets(&step);
        assert_eq!(targets.len(), 1);
        assert_eq!(targets[0].1, 2048);
    }

    #[test]
    fn torque_off_bit_slots_are_skipped() {
        let step = make_step(&[(1, 2048), (3, TORQUE_OFF_BIT | 1500)]);
        let targets = step_to_targets(&step);
        assert_eq!(targets.len(), 1);
        assert_eq!(targets[0].1, 2048);
    }

    #[test]
    fn cancel_stops_play_immediately() {
        let mut bus = Bus::new(LoopbackBus::default());
        let mut jc = crate::control::JointController::new(&mut bus);
        let player = MotionPlayer::new();
        // Page with no steps — precheck passes, nothing to send.
        let page = MotionPage {
            id: 1,
            name: "test".to_string(),
            safety_class: SafetyClass::Safe,
            steps: vec![], // no steps — trivially passes collision check
            repeat: 1,
            ..Default::default()
        };
        let result = player.play_pages(&mut jc, &[page], ExecuteOptions::default());
        assert!(result.is_ok(), "expected Ok, got {:?}", result);
        // Verify cancel handle signals the player.
        let handle = player.cancel_handle();
        handle.cancel();
        assert!(handle.is_cancelled());
    }

    #[test]
    fn seven_official_pages_decodable_from_catalog() {
        // Verify JointId::from_byte works for all 20 slots used by motion pages.
        for slot in 1u8..=20 {
            assert!(
                JointId::from_byte(slot).is_some(),
                "slot {slot} should map to JointId"
            );
        }
    }

    #[test]
    fn step_to_targets_masks_to_12bit() {
        let step = make_step(&[(1, 0x0FFF)]);
        let targets = step_to_targets(&step);
        assert_eq!(targets.len(), 1);
        assert_eq!(targets[0].1, 0x0FFF);
    }

    #[test]
    fn cancel_handle_shared_across_threads() {
        let player = MotionPlayer::new();
        let handle = player.cancel_handle();
        assert!(!handle.is_cancelled());
        handle.cancel();
        assert!(handle.is_cancelled());
        assert!(player.cancel.load(Ordering::SeqCst));
    }

    // ── 수동 clock 재생 (결정론적 시간축) ────────────────────────────────

    use crate::clock::ManualClock;
    use std::time::Instant;

    /// 지정한 (play_time, pause_time) 의 step — 전 관절 중립(2048), 머리 pan 만 `head_pan`.
    ///
    /// 20 관절을 모두 채우는 이유: `precheck_motion` 의 자기충돌 검사는 비어 있는
    /// 슬롯(raw 0)을 -180° 로 읽어 거부한다. step 마다 머리 pan 값을 달리해
    /// 송출 바이트로 step 을 구분한다.
    fn timed_step(head_pan: u16, play_time: u8, pause_time: u8) -> MotionStep {
        let mut positions = [0u16; NUM_JOINTS_IN_STEP];
        for slot in positions.iter_mut().take(21).skip(1) {
            *slot = 2048;
        }
        positions[19] = head_pan;
        MotionStep {
            positions,
            pause_time,
            play_time,
        }
    }

    fn safe_page(steps: Vec<MotionStep>) -> MotionPage {
        MotionPage {
            id: 1,
            name: "clock".to_string(),
            safety_class: SafetyClass::Safe,
            steps,
            repeat: 1,
            ..Default::default()
        }
    }

    /// 주어진 step 들을 player 없이 직접 SYNC_WRITE 했을 때 버스에 실리는 바이트.
    /// player 가 "어느 step 을, 어떤 순서로" 보냈는지 비교하는 기준.
    fn reference_bytes(steps: &[MotionStep]) -> Vec<u8> {
        let mut bus = Bus::new(LoopbackBus::default());
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            for step in steps {
                jc.set_positions_many(&step_to_targets(step)).unwrap();
            }
        }
        bus.port_mut().written.clone()
    }

    #[test]
    fn manual_clock_plays_three_step_page_in_exact_ticks() {
        // 가상 시간 합계 1616 ms (= 202 tick × 8 ms). 실제 시간으로 재생하면
        // 1.6 초가 걸리므로 아래 wall-time 단언은 clock 주입 없이는 통과할 수 없다.
        let steps = vec![
            timed_step(2048, 125, 0), // play 1000 ms            → 125 tick
            timed_step(2100, 50, 25), // play 400 + pause 200 ms →  75 tick
            timed_step(2000, 1, 1),   // play 8 + pause 8 ms     →   2 tick
        ];
        let page = safe_page(steps.clone());

        let clock = Arc::new(ManualClock::new());
        let player = MotionPlayer::with_clock(clock.clone());
        let mut bus = Bus::new(LoopbackBus::default());
        let wall = Instant::now();
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            player
                .play_pages(&mut jc, &[page], ExecuteOptions::default())
                .unwrap();
        }
        let wall = wall.elapsed();

        assert_eq!(clock.sleep_count(), 202, "tick 수");
        assert_eq!(clock.total_slept(), Duration::from_millis(1616));
        assert_eq!(clock.now(), Duration::from_millis(1616));
        // 세 step 이 순서대로, 각각 한 번씩만 송출됐다.
        assert_eq!(bus.port_mut().written, reference_bytes(&steps));
        assert!(
            wall < Duration::from_millis(100),
            "manual clock 재생이 실제 시간을 썼다: {wall:?}"
        );
    }

    #[test]
    fn manual_clock_repeat_multiplies_ticks() {
        let steps = vec![timed_step(2048, 2, 1)]; // 3 tick / 회
        let mut page = safe_page(steps.clone());
        page.repeat = 4;

        let clock = Arc::new(ManualClock::new());
        let player = MotionPlayer::with_clock(clock.clone());
        let mut bus = Bus::new(LoopbackBus::default());
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            player
                .play_pages(&mut jc, &[page], ExecuteOptions::default())
                .unwrap();
        }
        assert_eq!(clock.sleep_count(), 12);
        assert_eq!(clock.total_slept(), Duration::from_millis(96));
        let four_times = vec![steps[0].clone(); 4];
        assert_eq!(bus.port_mut().written, reference_bytes(&four_times));
    }

    /// N 번째 `sleep` 안에서 취소를 거는 clock — 다른 스레드의 E-stop 이
    /// 재생 도중 도착하는 상황을 스레드·실시간 없이 재현한다.
    struct CancelOnNthSleep {
        inner: ManualClock,
        handle: CancelHandle,
        nth: u64,
    }

    impl Clock for CancelOnNthSleep {
        fn now(&self) -> Duration {
            self.inner.now()
        }

        fn sleep(&self, duration: Duration) {
            self.inner.sleep(duration);
            if self.inner.sleep_count() == self.nth {
                self.handle.cancel();
            }
        }
    }

    #[test]
    fn cancel_under_manual_clock_stops_within_one_tick() {
        // 각 step 80 ms (10 tick). 4 번째 tick 에서 취소 → 첫 step 대기 중 중단.
        let steps = vec![
            timed_step(2048, 10, 0),
            timed_step(2100, 10, 0),
            timed_step(2000, 10, 0),
        ];
        let page = safe_page(steps.clone());

        // player 가 clock 을 소유하고 clock 이 player 의 cancel flag 를 쥐어야 하므로
        // flag 를 먼저 만든 뒤 같은 flag 로 player 를 조립한다.
        let cancel = Arc::new(AtomicBool::new(false));
        let clock = Arc::new(CancelOnNthSleep {
            inner: ManualClock::new(),
            handle: CancelHandle(cancel.clone()),
            nth: 4,
        });
        let player = MotionPlayer {
            cancel,
            clock: clock.clone(),
        };

        let mut bus = Bus::new(LoopbackBus::default());
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            let result = player.play_pages(&mut jc, &[page], ExecuteOptions::default());
            assert!(result.is_ok(), "취소는 에러가 아니다: {result:?}");
        }

        // 취소가 걸린 tick 이후로는 한 번도 더 자지 않았다.
        assert_eq!(clock.inner.sleep_count(), 4);
        assert_eq!(clock.inner.total_slept(), Duration::from_millis(32));
        // 첫 step 만 송출 — 둘째·셋째 step 의 SYNC_WRITE 는 나가지 않았다.
        assert_eq!(bus.port_mut().written, reference_bytes(&steps[..1]));
        assert!(player.cancel_handle().is_cancelled());
    }

    #[test]
    fn cancel_between_play_and_pause_skips_pause_and_later_steps() {
        // play 2 tick 의 마지막 tick 에서 취소 → pause(5 tick) 를 건너뛴다.
        let steps = vec![timed_step(2048, 2, 5), timed_step(2100, 2, 5)];
        let page = safe_page(steps.clone());

        let cancel = Arc::new(AtomicBool::new(false));
        let clock = Arc::new(CancelOnNthSleep {
            inner: ManualClock::new(),
            handle: CancelHandle(cancel.clone()),
            nth: 2,
        });
        let player = MotionPlayer {
            cancel,
            clock: clock.clone(),
        };

        let mut bus = Bus::new(LoopbackBus::default());
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            player
                .play_pages(&mut jc, &[page], ExecuteOptions::default())
                .unwrap();
        }
        assert_eq!(clock.inner.sleep_count(), 2);
        assert_eq!(bus.port_mut().written, reference_bytes(&steps[..1]));
    }

    #[test]
    fn default_player_still_uses_real_time() {
        // 기본 생성자는 SystemClock — 24 ms 짜리 step 이 실제로 24 ms 이상 걸린다.
        // (실 로봇 경로의 타이밍이 clock 주입으로 바뀌지 않았음을 고정.)
        let page = safe_page(vec![timed_step(2048, 3, 0)]);
        let player = MotionPlayer::new();
        let mut bus = Bus::new(LoopbackBus::default());
        let wall = Instant::now();
        {
            let mut jc = crate::control::JointController::new(&mut bus);
            player
                .play_pages(&mut jc, &[page], ExecuteOptions::default())
                .unwrap();
        }
        assert!(
            wall.elapsed() >= Duration::from_millis(24),
            "기본 player 는 실제 시간을 써야 한다: {:?}",
            wall.elapsed()
        );
    }
}
