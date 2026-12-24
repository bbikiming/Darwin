//! 로봇 펌웨어의 모션 재생기 `Action::Process()` 를 그대로 옮긴 것.
//!
//! 원본: ROBOTIS Framework `src/motion/modules/Action.cpp` (8 ms 주기).
//! 페이지의 스텝 사이를 가속(PRE)·등속(MAIN)·감속(POST)·멈춤(PAUSE) 구간으로 나눠
//! 틱마다 20개 관절의 목표값(원시 0..4095)을 낸다. 펌웨어가 16비트 정수로 계산하며
//! 생기는 잘림까지 같아야 하므로, 중간값은 `i64` 로 계산한 뒤 원본과 같은 자리에서
//! `i16`/`u16` 으로 자른다.
//!
//! 앱의 다른 보간기([`super::timeline`], [`super::player`])와 달리 이 모듈의 목적은
//! **실제 로봇이 내는 목표값과 한 틱도 다르지 않은 것**이다. 시뮬레이터가 공식 모션을
//! 재생할 때 쓴다. 기준값 대조는 `tests/action_player_golden.rs`.
#![allow(clippy::needless_range_loop)]

use super::bin4096::{FILE_SIZE_BYTES, PAGE_SIZE_BYTES};

/// 관절 배열의 크기. 인덱스가 관절 ID(1..=20)이고 0번은 쓰지 않는다.
pub const NUM_JOINT_SLOTS: usize = 21;
/// 한 페이지의 최대 스텝 수.
pub const MAX_STEPS: usize = 7;
/// 재생 주기(초). 펌웨어의 모션 타이머 주기다.
pub const TICK_SECONDS: f64 = 0.008;

const TIME_BASE_SCHEDULE: u8 = 0x0a;
const SPEED_BASE_SCHEDULE: u8 = 0;
/// 서보 값의 상한. 펌웨어 `JointData::SetValue` 가 내보내는 값을 0..=4095 로 자른다.
const MAX_VALUE: i64 = 4095;

/// 펌웨어 `JointData::SetValue`: 범위를 벗어난 값은 끝값으로 자른다.
fn set_value(value: i64) -> u16 {
    value.clamp(0, MAX_VALUE) as u16
}
const INVALID_BIT: u16 = 0x4000;
const POSITION_SLOTS: usize = 31;

/// 512바이트 페이지를 풀어 놓은 것. 필드 위치는 펌웨어 `Action.h` 의 `PAGEHEADER`·`STEP`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionPage {
    /// 페이지 이름(ASCII, 0 앞까지).
    pub name: String,
    /// 반복 횟수. 0 이면 재생하지 않는다.
    pub repeat: u8,
    /// 0x0a 면 시간 기준, 아니면 속도 기준.
    pub schedule: u8,
    /// 스텝 수(1..=7).
    pub step_count: u8,
    /// 재생 속도(32 가 1배).
    pub speed: u8,
    /// 가속 구간의 틱 수.
    pub accel: u8,
    /// 이어서 재생할 페이지. 0 이면 끝.
    pub next: u8,
    /// 중단 때 재생할 페이지.
    pub exit: u8,
    /// 관절별 slope. P 게인은 `(256 >> (slope >> 4)) << 2`.
    pub slope: [u8; POSITION_SLOTS],
    /// 스텝별 관절 목표(원시값). `0x4000` 비트가 서 있으면 "이 관절은 그대로 둔다".
    pub position: [[u16; POSITION_SLOTS]; MAX_STEPS],
    /// 스텝별 멈춤 시간.
    pub pause: [u8; MAX_STEPS],
    /// 스텝별 이동 시간(시간 기준) 또는 속도(속도 기준).
    pub time: [u8; MAX_STEPS],
}

impl ActionPage {
    /// 512바이트를 푼다. 체크섬(전체 바이트 합의 하위 8비트가 0xff)이 틀리면 `None` —
    /// 펌웨어의 `LoadPage` 도 그런 페이지를 빈 페이지로 취급한다.
    pub fn decode(raw: &[u8]) -> Option<Self> {
        if raw.len() != PAGE_SIZE_BYTES {
            return None;
        }
        let sum = raw.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
        if sum != 0xff {
            return None;
        }
        let name_len = raw[..13].iter().position(|b| *b == 0).unwrap_or(13);
        let mut slope = [0u8; POSITION_SLOTS];
        slope.copy_from_slice(&raw[32..32 + POSITION_SLOTS]);
        let mut position = [[0u16; POSITION_SLOTS]; MAX_STEPS];
        let mut pause = [0u8; MAX_STEPS];
        let mut time = [0u8; MAX_STEPS];
        for s in 0..MAX_STEPS {
            let step = &raw[64 + s * 64..128 + s * 64];
            for j in 0..POSITION_SLOTS {
                position[s][j] = u16::from_le_bytes([step[2 * j], step[2 * j + 1]]);
            }
            pause[s] = step[62];
            time[s] = step[63];
        }
        Some(Self {
            name: String::from_utf8_lossy(&raw[..name_len]).into_owned(),
            repeat: raw[15],
            schedule: raw[16],
            step_count: raw[20],
            speed: raw[22],
            accel: raw[24],
            next: raw[25],
            exit: raw[26],
            slope,
            position,
            pause,
            time,
        })
    }

    /// 펌웨어가 재생을 받아 주는 페이지인가. 스텝 수 7 초과와 속도 0 은 펌웨어에서
    /// 정의되지 않은 동작(배열 밖 읽기, 0 나누기)이라 여기서는 거부한다.
    pub fn is_playable(&self) -> bool {
        self.repeat != 0
            && self.step_count != 0
            && usize::from(self.step_count) <= MAX_STEPS
            && self.speed != 0
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Section {
    Pre,
    Main,
    Post,
    Pause,
}

/// 펌웨어 재생기의 상태. [`ActionPlayer::process`] 를 8 ms 마다 한 번 부른다.
#[derive(Debug, Clone)]
pub struct ActionPlayer<'a> {
    bin: &'a [u8],
    play: Option<ActionPage>,
    next: Option<ActionPage>,
    playing: bool,
    first: bool,
    finished: bool,
    index: i32,
    step: i32,
    start: [u16; NUM_JOINT_SLOTS],
    target: [u16; NUM_JOINT_SLOTS],
    moving: [i16; NUM_JOINT_SLOTS],
    main_angle: [i16; NUM_JOINT_SLOTS],
    accel_angle: [i16; NUM_JOINT_SLOTS],
    main_speed: [i16; NUM_JOINT_SLOTS],
    last_out: [i16; NUM_JOINT_SLOTS],
    goal_speed: [i16; NUM_JOINT_SLOTS],
    zero_finish: [bool; NUM_JOINT_SLOTS],
    unit_count: u16,
    unit_num: u16,
    pause_time: u16,
    unit_total: u16,
    accel_step: u16,
    section: Section,
    repeat_count: u8,
    next_page: u16,
    /// 관절별 목표값(원시 0..4095). 인덱스가 관절 ID.
    pub values: [u16; NUM_JOINT_SLOTS],
    /// 관절별 P 게인. 펌웨어 기본값은 32.
    pub p_gain: [i32; NUM_JOINT_SLOTS],
}

impl<'a> ActionPlayer<'a> {
    /// `motion_4096.bin` 전체(131072바이트)로 만든다. 모든 관절은 중립(2048)에서 시작한다.
    pub fn new(bin: &'a [u8]) -> Option<Self> {
        if bin.len() != FILE_SIZE_BYTES {
            return None;
        }
        Some(Self {
            bin,
            play: None,
            next: None,
            playing: false,
            first: false,
            finished: false,
            index: 0,
            step: 0,
            start: [0; NUM_JOINT_SLOTS],
            target: [0; NUM_JOINT_SLOTS],
            moving: [0; NUM_JOINT_SLOTS],
            main_angle: [0; NUM_JOINT_SLOTS],
            accel_angle: [0; NUM_JOINT_SLOTS],
            main_speed: [0; NUM_JOINT_SLOTS],
            last_out: [0; NUM_JOINT_SLOTS],
            goal_speed: [0; NUM_JOINT_SLOTS],
            zero_finish: [true; NUM_JOINT_SLOTS],
            unit_count: 0,
            unit_num: 0,
            pause_time: 0,
            unit_total: 0,
            accel_step: 0,
            section: Section::Pause,
            repeat_count: 0,
            next_page: 0,
            values: [2048; NUM_JOINT_SLOTS],
            p_gain: [32; NUM_JOINT_SLOTS],
        })
    }

    /// 페이지 하나를 읽는다. 범위 밖이거나 체크섬이 틀리면 `None`.
    pub fn page(&self, index: usize) -> Option<ActionPage> {
        let begin = index.checked_mul(PAGE_SIZE_BYTES)?;
        let raw = self.bin.get(begin..begin.checked_add(PAGE_SIZE_BYTES)?)?;
        ActionPage::decode(raw)
    }

    /// 재생 중인가.
    pub fn is_playing(&self) -> bool {
        self.playing
    }

    /// 페이지 재생을 시작한다. 재생할 수 없는 페이지면 `false` 이고 상태는 그대로다.
    /// 펌웨어처럼 0번 쪽과 재생 도중의 시작은 받지 않는다.
    pub fn start(&mut self, index: usize) -> bool {
        if index == 0 || self.playing {
            return false;
        }
        match self.page(index) {
            Some(page) if page.is_playable() => {
                self.play = Some(page);
                self.index = index as i32;
                self.first = true;
                self.playing = true;
                true
            }
            _ => false,
        }
    }

    /// 한 틱(8 ms) 진행한다. [`Self::values`] 와 [`Self::p_gain`] 이 갱신된다.
    pub fn process(&mut self) {
        if !self.playing {
            return;
        }
        if self.first {
            self.first = false;
            self.finished = false;
            self.unit_count = 0;
            self.unit_num = 0;
            self.pause_time = 0;
            self.section = Section::Pause;
            self.step = 0;
            self.repeat_count = self.play.as_ref().map_or(0, |p| p.repeat);
            self.next_page = 0;
            for id in 1..NUM_JOINT_SLOTS {
                self.target[id] = self.values[id];
                self.last_out[id] = 0;
                self.moving[id] = 0;
                self.goal_speed[id] = 0;
            }
        }

        if self.unit_count < self.unit_num {
            self.unit_count += 1;
            if self.section != Section::Pause {
                self.interpolate();
            }
            return;
        }

        self.unit_count = 0;
        for id in 1..NUM_JOINT_SLOTS {
            self.start[id] = self.values[id];
            self.last_out[id] = self.goal_speed[id];
        }
        self.advance_section();
        if self.section != Section::Pre {
            return;
        }
        if self.finished {
            self.playing = false;
            return;
        }
        self.prepare_step();
    }

    /// 구간 안의 한 틱: 관절별 목표값을 계산한다.
    fn interpolate(&mut self) {
        let count = i64::from(self.unit_count);
        let num = i64::from(self.unit_num);
        let slope = self
            .play
            .as_ref()
            .map_or([0u8; POSITION_SLOTS], |p| p.slope);
        for id in 1..NUM_JOINT_SLOTS {
            let start = i64::from(self.start[id]);
            let last = i64::from(self.last_out[id]);
            if self.moving[id] == 0 {
                self.values[id] = set_value(i64::from(self.start[id]));
            } else {
                match self.section {
                    Section::Pre => {
                        let n = (((i64::from(self.main_speed[id]) - last) * count) / num) as i16;
                        self.goal_speed[id] = (last + i64::from(n)) as i16;
                        self.accel_angle[id] =
                            ((((last + i64::from(n >> 1)) * count * 144) / 15) >> 9) as i16;
                        self.values[id] = set_value(start + i64::from(self.accel_angle[id]));
                    }
                    Section::Main => {
                        let delta = ((i64::from(self.main_angle[id]) * count) / num) as i16;
                        self.values[id] = set_value(start + i64::from(delta));
                        self.goal_speed[id] = self.main_speed[id];
                    }
                    Section::Post | Section::Pause => {
                        if count == num - 1 {
                            self.values[id] = set_value(i64::from(self.target[id]));
                        } else if self.zero_finish[id] {
                            let n = (((-last) * count) / num) as i16;
                            self.goal_speed[id] = (last + i64::from(n)) as i16;
                            let delta =
                                ((((last + i64::from(n >> 1)) * count * 144) / 15) >> 9) as i16;
                            self.values[id] = set_value(start + i64::from(delta));
                        } else {
                            let delta = ((i64::from(self.main_angle[id]) * count) / num) as i16;
                            self.values[id] = set_value(start + i64::from(delta));
                            self.goal_speed[id] = self.main_speed[id];
                        }
                    }
                }
            }
            self.p_gain[id] = (256 >> (slope[id] >> 4)) << 2;
        }
    }

    /// 구간이 끝났을 때 다음 구간으로 넘어간다.
    fn advance_section(&mut self) {
        let total = i64::from(self.unit_total);
        let accel = i64::from(self.accel_step);
        match self.section {
            Section::Pre => {
                self.section = Section::Main;
                self.unit_num = (total - (accel << 1)) as u16;
                let num = i64::from(self.unit_num);
                for id in 1..NUM_JOINT_SLOTS {
                    let moving = i64::from(self.moving[id]);
                    let accel_angle = i64::from(self.accel_angle[id]);
                    self.main_angle[id] = if !self.zero_finish[id] {
                        if total - accel == 0 {
                            0
                        } else {
                            (((moving - accel_angle) * num) / (total - accel)) as i16
                        }
                    } else {
                        let tail =
                            (((i64::from(self.main_speed[id]) * accel * 12) / 5) >> 8) as i16;
                        (moving - accel_angle - i64::from(tail)) as i16
                    };
                }
            }
            Section::Main => {
                self.section = Section::Post;
                self.unit_num = self.accel_step;
                for id in 1..NUM_JOINT_SLOTS {
                    self.main_angle[id] = (i64::from(self.moving[id])
                        - i64::from(self.main_angle[id])
                        - i64::from(self.accel_angle[id]))
                        as i16;
                }
            }
            Section::Post => {
                if self.pause_time != 0 {
                    self.section = Section::Pause;
                    self.unit_num = self.pause_time;
                } else {
                    self.section = Section::Pre;
                }
            }
            Section::Pause => {
                self.section = Section::Pre;
                self.last_out = [0; NUM_JOINT_SLOTS];
            }
        }
    }

    /// 다음 스텝으로 넘어가며 그 스텝의 구간 길이와 관절별 속도를 정한다.
    fn prepare_step(&mut self) {
        let Some(mut play) = self.play.take() else {
            self.playing = false;
            return;
        };

        self.step += 1;
        if self.step > i32::from(play.step_count) {
            match self.next.clone() {
                Some(next) => play = next,
                None => {
                    self.playing = false;
                    return;
                }
            }
            if self.index != i32::from(self.next_page) {
                self.repeat_count = play.repeat;
            }
            self.step = 1;
            self.index = i32::from(self.next_page);
        }

        if self.step == i32::from(play.step_count) {
            self.repeat_count = self.repeat_count.wrapping_sub(1);
            self.next_page = if self.repeat_count > 0 {
                self.index as u16
            } else {
                u16::from(play.next)
            };
            if self.next_page == 0 {
                self.finished = true;
            } else {
                let next = if self.index != i32::from(self.next_page) {
                    self.page(usize::from(self.next_page))
                } else {
                    Some(play.clone())
                };
                // 읽지 못했거나 재생할 수 없는 페이지면 여기서 끝낸다.
                self.finished = !next.as_ref().is_some_and(ActionPage::is_playable);
                self.next = next;
            }
        }

        let s = (self.step - 1) as usize;
        let speed = i64::from(play.speed);
        self.pause_time = ((i64::from(play.pause[s]) << 5) / speed) as u16;
        let mut max_speed = ((i64::from(play.time[s]) * speed) >> 5) as u16;
        if max_speed == 0 {
            max_speed = 1;
        }
        let mut max_angle: u16 = 0;
        let last_step = self.step == i32::from(play.step_count);

        for id in 1..NUM_JOINT_SLOTS {
            self.accel_angle[id] = 0;
            let raw = play.position[s][id];
            let previous = self.target[id];
            let current = if raw & INVALID_BIT != 0 {
                previous
            } else {
                raw
            };
            self.start[id] = previous;
            self.target[id] = current;
            self.moving[id] = (i64::from(current) - i64::from(previous)) as i16;

            let upcoming = if last_step {
                if self.finished {
                    current
                } else {
                    self.next
                        .as_ref()
                        .map(|n| n.position[0][id])
                        .filter(|p| p & INVALID_BIT == 0)
                        .unwrap_or(current)
                }
            } else {
                let p = play.position[s + 1][id];
                if p & INVALID_BIT != 0 {
                    current
                } else {
                    p
                }
            };
            let same_direction = (previous < current && current < upcoming)
                || (previous > current && current > upcoming);
            self.zero_finish[id] = !same_direction || self.pause_time != 0 || self.finished;

            // 펌웨어: 스케줄이 0(속도 기준)일 때만 최대각을 잰다. 0 도 0x0a 도 아닌 값이면
            // 최대각이 0 으로 남아 그 스텝은 움직이지 않는다.
            if play.schedule == SPEED_BASE_SCHEDULE {
                max_angle = max_angle.max(self.moving[id].unsigned_abs());
            }
        }

        self.unit_total = if play.schedule == TIME_BASE_SCHEDULE {
            max_speed
        } else {
            ((i64::from(max_angle) * 40) / (i64::from(max_speed) * 3)) as u16
        };

        self.accel_step = u16::from(play.accel);
        if i64::from(self.unit_total) <= i64::from(self.accel_step) << 1 {
            if self.unit_total == 0 {
                self.accel_step = 0;
            } else {
                self.accel_step = (self.unit_total - 1) >> 1;
                if self.accel_step == 0 {
                    self.unit_total = 0;
                }
            }
        }

        let total = i64::from(self.unit_total) << 1;
        let pre = i64::from(self.accel_step) << 1;
        let main = total - pre;
        let divider_through = (pre + (main << 1)).max(1);
        let divider_stop = (main << 1).max(1);
        for id in 1..NUM_JOINT_SLOTS {
            let start_speed = i64::from(self.last_out[id]) * pre;
            let moving = (i64::from(self.moving[id]) * 2560) / 12;
            let divider = if self.zero_finish[id] {
                divider_stop
            } else {
                divider_through
            };
            // 펌웨어는 short 로 먼저 줄인 뒤 ±1023 으로 자른다. 순서를 바꾸면 몫이 16비트를
            // 넘을 때(짧은 시간에 큰 각도) 부호가 달라진다.
            self.main_speed[id] = (((moving - start_speed) / divider) as i16).clamp(-1023, 1023);
        }
        self.unit_num = self.accel_step;
        self.play = Some(play);
    }
}

/// 원시 관절값(0..4095, 2048 이 0 rad)을 라디안으로.
pub fn raw_to_rad(raw: u16) -> f64 {
    (f64::from(raw) - 2048.0) * std::f64::consts::PI / 2048.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_page_with_bad_checksum() {
        assert!(ActionPage::decode(&[0u8; PAGE_SIZE_BYTES]).is_none());
        let mut raw = [0u8; PAGE_SIZE_BYTES];
        raw[31] = 0xff;
        let page = ActionPage::decode(&raw).expect("checksum 0xff");
        assert!(!page.is_playable());
    }

    #[test]
    fn rejects_wrong_file_size() {
        assert!(ActionPlayer::new(&[0u8; 100]).is_none());
    }

    /// 시험용 한 쪽짜리 모션 파일: 1번 쪽에 스텝 하나, 관절 1 만 `target` 으로 간다.
    fn one_step_file(schedule: u8, speed: u8, accel: u8, time: u8, target: u16) -> Vec<u8> {
        let mut bin = vec![0u8; FILE_SIZE_BYTES];
        let page = &mut bin[PAGE_SIZE_BYTES..2 * PAGE_SIZE_BYTES];
        page[15] = 1; // repeat
        page[16] = schedule;
        page[20] = 1; // stepnum
        page[22] = speed;
        page[24] = accel;
        for slope in &mut page[32..63] {
            *slope = 0x55;
        }
        for id in 0..31 {
            let value = if id == 1 { target } else { 2048 };
            page[64 + 2 * id] = (value & 0xff) as u8;
            page[64 + 2 * id + 1] = (value >> 8) as u8;
        }
        page[64 + 63] = time;
        let sum: u32 = page.iter().map(|b| u32::from(*b)).sum();
        page[31] = (0xffu32.wrapping_sub(sum) & 0xff) as u8;
        bin
    }

    fn play(bin: &[u8]) -> Vec<u16> {
        let mut player = ActionPlayer::new(bin).expect("file size");
        assert!(player.start(1));
        let mut out = Vec::new();
        while player.is_playing() && out.len() < 5000 {
            player.process();
            out.push(player.values[1]);
        }
        out
    }

    #[test]
    fn start_rejects_page_zero_and_restart_while_playing() {
        let bin = one_step_file(TIME_BASE_SCHEDULE, 32, 32, 50, 3000);
        let mut player = ActionPlayer::new(&bin).expect("file size");
        assert!(!player.start(0));
        assert!(!player.start(256));
        assert!(!player.start(usize::MAX));
        assert!(player.start(1));
        assert!(!player.start(1), "재생 중에는 다시 시작할 수 없다");
    }

    #[test]
    fn output_is_clamped_like_firmware_set_value() {
        // 0x2800: 토크 끄기 비트가 섞인 값. 펌웨어는 내보낼 때 4095 로 자른다.
        let out = play(&one_step_file(TIME_BASE_SCHEDULE, 32, 32, 50, 0x2800));
        assert!(out.iter().all(|v| *v <= 4095), "max {:?}", out.iter().max());
        assert_eq!(out.last().copied(), Some(4095));
    }

    #[test]
    fn unknown_schedule_does_not_move() {
        // 스케줄이 0 도 0x0a 도 아니면 펌웨어는 최대각을 재지 않아 그 스텝이 움직이지 않는다.
        let out = play(&one_step_file(1, 32, 32, 50, 3000));
        assert!(out.len() < 10, "ticks {}", out.len());
        // 마지막 틱만 목표로 건너뛴다(구간 끝의 "목표값 대입").
        assert!(out[..out.len() - 1].iter().all(|v| *v == 2048), "{out:?}");
    }

    #[test]
    fn main_speed_wraps_to_16_bits_before_clamping() {
        // 3틱에 2047 을 가라는 무리한 요구: 몫 54586 이 short 로 줄며 음수(-10950)가 되고
        // -1023 으로 잘린다. 그래서 펌웨어는 처음에 반대쪽으로 움직인다.
        let out = play(&one_step_file(TIME_BASE_SCHEDULE, 32, 32, 3, 4095));
        // 검수 때 펌웨어 식을 따로 옮긴 모형이 낸 값과 같다.
        assert_eq!(out[..6], [2048, 2038, 2038, 4095, 4095, 4085]);
    }

    #[test]
    fn raw_to_rad_is_zero_at_center() {
        assert_eq!(raw_to_rad(2048), 0.0);
        assert!((raw_to_rad(4096 - 1024) - std::f64::consts::FRAC_PI_2).abs() < 1e-12);
    }
}
