//! 공식 모션을 OP2 모델에서 재생하고 판정한다.
//!
//! `scripts/sim/motiontest.c` 의 기준 실행을 옮긴 것이다. 계산 순서를 그대로 두어
//! 같은 모델·같은 모션이면 지표가 C 도구와 한 자리까지 같다
//! (`tests/sim_reference_golden.rs` 가 대조한다).

use std::f64::consts::PI;
use std::path::Path;

use super::engine::{Engine, SimError};
use crate::motion::action_player::{raw_to_rad, ActionPlayer, NUM_JOINT_SLOTS, TICK_SECONDS};

/// 재생을 시작할 때의 자세.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartPose {
    /// 모든 관절 중립(2048)으로 서 있다.
    Stand,
    /// 엎드려 있다(얼굴이 바닥). 관절은 walkready 자세.
    Prone,
    /// 누워 있다(등이 바닥). 관절은 walkready 자세.
    Supine,
}

impl StartPose {
    /// `stand` / `prone` / `supine`.
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "stand" => Some(Self::Stand),
            "prone" => Some(Self::Prone),
            "supine" => Some(Self::Supine),
            _ => None,
        }
    }
}

/// 페이지 하나를 재생한 결과.
#[derive(Debug, Clone, PartialEq)]
pub struct PageOutcome {
    /// 페이지 번호.
    pub page: usize,
    /// 페이지 이름.
    pub name: String,
    /// 재생에 걸린 틱 수(8 ms 단위). 이어지는 페이지(next)까지 포함한다.
    pub play_ticks: u64,
    /// 틱마다의 관절 목표값·게인을 섞은 FNV-1a 해시(재생기 대조용).
    pub target_hash: u64,
    /// 끝났을 때 몸통 기울기(도).
    pub end_tilt_deg: f64,
    /// 끝났을 때 몸통 높이(m).
    pub end_height: f64,
    /// 재생 중 최대 몸통 기울기(도).
    pub max_tilt_deg: f64,
    /// 재생 중 최저 몸통 높이(m).
    pub min_height: f64,
    /// 재생 중 최대 관절 토크(N·m).
    pub max_torque: f64,
    /// 어느 관절이든 토크 한계에 붙어 있던 시간(초).
    pub saturated_seconds: f64,
    /// 목표가 관절 범위에서 잘린 틱 수.
    pub clipped_ticks: u64,
    /// 시작 지점에서 몸통이 수평으로 옮겨 간 거리(m).
    pub drift: f64,
    /// 몸통의 방향 변화(도).
    pub yaw_change_deg: f64,
    /// 목표와 실제 관절각 차이의 최대(rad).
    pub max_tracking_error: f64,
    /// 그 차이가 난 관절 ID.
    pub max_tracking_joint: usize,
    /// 끝났을 때 서 있는가(기울기 20° 미만, 높이 0.20 m 초과).
    pub upright: bool,
}

/// 시나리오 하나의 결과.
#[derive(Debug, Clone, PartialEq)]
pub struct ReferenceOutcome {
    /// 안정화(2초) 뒤의 몸통 높이(m).
    pub settled_height: f64,
    /// 안정화 뒤의 몸통 기울기(도).
    pub settled_tilt_deg: f64,
    /// 페이지별 결과.
    pub pages: Vec<PageOutcome>,
    /// MuJoCo 수치 경고의 누적 횟수.
    pub warnings: u64,
    /// 끝났을 때 모든 좌표가 유한한 값인가.
    pub finite: bool,
}

impl ReferenceOutcome {
    /// 통과: 마지막 페이지가 서서 끝났고 수치 경고가 없다.
    pub fn passed(&self) -> bool {
        self.warnings == 0 && self.finite && self.pages.last().is_some_and(|p| p.upright)
    }
}

#[derive(Default)]
struct Stats {
    max_tilt: f64,
    max_torque: f64,
    saturated: f64,
    time: f64,
    clipped: u64,
    ticks: u64,
    min_height: f64,
    max_error: f64,
    max_error_joint: usize,
}

impl Stats {
    fn new() -> Self {
        Self {
            min_height: 1e9,
            ..Self::default()
        }
    }
}

struct Runner {
    engine: Engine,
    torso: usize,
    /// 모델에 적힌 게인. 페이지의 slope 로 정해지는 P 게인(기본 32)에 비례해 바꾼다.
    base_kp: [f64; NUM_JOINT_SLOTS],
    qpos_index: [usize; NUM_JOINT_SLOTS],
    /// 8 ms 틱 하나에 들어가는 시뮬 스텝 수.
    substeps: u32,
}

/// 8 ms 틱이 시뮬 스텝의 정수배인지 확인하고 그 배수를 준다. 아니면(0, 음수, NaN, 8 ms 초과,
/// 나누어 떨어지지 않음) 시간이 어긋나거나 시뮬이 돌지 않으므로 거부한다.
fn substeps_per_tick(dt: f64) -> Result<u32, SimError> {
    let ratio = TICK_SECONDS / dt;
    let usable = dt.is_finite()
        && dt > 0.0
        && ratio.is_finite()
        && (0.5..=1000.0).contains(&ratio)
        && (ratio - ratio.round()).abs() <= 1e-6;
    if !usable {
        return Err(SimError::Model(format!(
            "시간 간격 {dt} 초는 쓸 수 없다: 8 ms 를 나누어 떨어지게 해야 한다"
        )));
    }
    Ok(ratio.round() as u32)
}

impl Runner {
    fn tilt_deg(&self) -> f64 {
        let c = self.engine.body_rotation(self.torso)[8].clamp(-1.0, 1.0);
        c.acos() * 180.0 / PI
    }

    fn height(&self) -> f64 {
        self.engine.body_position(self.torso)[2]
    }

    fn yaw(&self) -> f64 {
        let r = self.engine.body_rotation(self.torso);
        r[3].atan2(r[0])
    }

    /// 한 틱(8 ms): 목표를 넣고 시뮬 스텝을 굴린다.
    fn tick(
        &mut self,
        values: &[u16; NUM_JOINT_SLOTS],
        p_gain: &[i32; NUM_JOINT_SLOTS],
        st: &mut Stats,
    ) {
        let mut clipped = false;
        for id in 1..NUM_JOINT_SLOTS {
            let act = id - 1;
            let mut q = raw_to_rad(values[id]);
            let (lo, hi) = self.engine.actuator_ctrl_range(act);
            if q < lo {
                q = lo;
                clipped = true;
            }
            if q > hi {
                q = hi;
                clipped = true;
            }
            self.engine.ctrl_mut()[act] = q;
            let kp = self.base_kp[id] * (f64::from(p_gain[id]) / 32.0);
            self.engine.set_actuator_kp(act, kp);
        }
        st.clipped += u64::from(clipped);
        st.ticks += 1;

        let dt = self.engine.timestep();
        for _ in 0..self.substeps {
            self.engine.step(1);
            let tilt = self.tilt_deg();
            let mut max_force = 0.0f64;
            let mut saturated = false;
            for (act, force) in self.engine.actuator_force().iter().enumerate() {
                let f = force.abs();
                if f > max_force {
                    max_force = f;
                }
                if f > 0.999 * self.engine.actuator_force_limit(act) {
                    saturated = true;
                }
            }
            if tilt > st.max_tilt {
                st.max_tilt = tilt;
            }
            if max_force > st.max_torque {
                st.max_torque = max_force;
            }
            if saturated {
                st.saturated += dt;
            }
            let qpos = self.engine.qpos();
            for (act, target) in self.engine.ctrl().iter().enumerate() {
                let error = (target - qpos[self.qpos_index[act + 1]]).abs();
                if error > st.max_error {
                    st.max_error = error;
                    st.max_error_joint = act + 1;
                }
            }
            let z = self.height();
            if z < st.min_height {
                st.min_height = z;
            }
            st.time += dt;
        }
    }
}

/// 시나리오 하나를 돌린다: 시작 자세에서 2초 안정화한 뒤 `pages` 를 차례로 재생하고,
/// 페이지마다 1.5초 더 지켜본 뒤 판정한다.
///
/// `model` 은 OP2 장면 파일(`models/op2/scene.xml`), `motion_bin` 은 `motion_4096.bin` 의 내용이다.
pub fn run_reference(
    model: &Path,
    motion_bin: &[u8],
    start: StartPose,
    pages: &[usize],
) -> Result<ReferenceOutcome, SimError> {
    let engine = Engine::load(model)?;
    if engine.actuator_count() != NUM_JOINT_SLOTS - 1 {
        return Err(SimError::Model(format!(
            "액추에이터가 20개가 아니다: {}",
            engine.actuator_count()
        )));
    }
    if !engine.has_free_root() {
        return Err(SimError::Model("뿌리가 자유 관절이 아니다".into()));
    }
    let substeps = substeps_per_tick(engine.timestep())?;
    let torso = engine.body_id("body_link")?;
    let mut base_kp = [0.0; NUM_JOINT_SLOTS];
    let mut qpos_index = [0usize; NUM_JOINT_SLOTS];
    for id in 1..NUM_JOINT_SLOTS {
        base_kp[id] = engine.actuator_kp(id - 1);
        qpos_index[id] = engine.actuator_qpos_index(id - 1).ok_or_else(|| {
            SimError::Model(format!("액추에이터 {} 가 관절에 붙어 있지 않다", id - 1))
        })?;
    }
    let mut runner = Runner {
        engine,
        torso,
        base_kp,
        qpos_index,
        substeps,
    };
    let mut player = ActionPlayer::new(motion_bin).ok_or_else(|| {
        SimError::Motion("motion_4096.bin 의 크기가 131072 바이트가 아니다".into())
    })?;

    if start != StartPose::Stand {
        let pose = player
            .page(9)
            .ok_or_else(|| SimError::Motion("walkready(9) 페이지를 읽지 못했다".into()))?;
        for id in 1..NUM_JOINT_SLOTS {
            if pose.position[0][id] & 0x4000 == 0 {
                player.values[id] = pose.position[0][id];
            }
            let index = runner.qpos_index[id];
            runner.engine.qpos_mut()[index] = raw_to_rad(player.values[id]);
        }
        // 몸통의 앞(+x)이 아래를 보면 엎드림(+90° 피치), 위를 보면 누움(−90° 피치).
        let half = if start == StartPose::Prone { 1.0 } else { -1.0 } * PI / 4.0;
        let qpos = runner.engine.qpos_mut();
        qpos[2] = 0.15;
        qpos[3] = half.cos();
        qpos[4] = 0.0;
        qpos[5] = half.sin();
        qpos[6] = 0.0;
    }

    let mut settle = Stats::new();
    for _ in 0..250 {
        runner.tick(&player.values, &player.p_gain, &mut settle);
    }
    let settled_height = runner.height();
    let settled_tilt_deg = runner.tilt_deg();

    let mut outcomes = Vec::with_capacity(pages.len());
    for &page in pages {
        let name = player.page(page).map(|p| p.name).unwrap_or_default();
        if !player.start(page) {
            return Err(SimError::Motion(format!("page {page} 는 재생할 수 없다")));
        }
        let mut st = Stats::new();
        let origin = runner.engine.body_position(runner.torso);
        let yaw0 = runner.yaw();

        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        let mut guard = 0;
        while player.is_playing() && guard < 20_000 {
            guard += 1;
            player.process();
            for id in 1..NUM_JOINT_SLOTS {
                let value = player.values[id];
                for byte in [
                    (value & 0xff) as u8,
                    (value >> 8) as u8,
                    (player.p_gain[id] & 0xff) as u8,
                    (player.p_gain[id] >> 8) as u8,
                ] {
                    hash ^= u64::from(byte);
                    hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
                }
            }
            runner.tick(&player.values, &player.p_gain, &mut st);
        }
        let play_ticks = st.ticks;
        for _ in 0..188 {
            runner.tick(&player.values, &player.p_gain, &mut st);
        }

        let end_tilt_deg = runner.tilt_deg();
        let end_height = runner.height();
        let position = runner.engine.body_position(runner.torso);
        let drift = (position[0] - origin[0]).hypot(position[1] - origin[1]);
        let mut yaw_change_deg = (runner.yaw() - yaw0) * 180.0 / PI;
        if yaw_change_deg > 180.0 {
            yaw_change_deg -= 360.0;
        }
        if yaw_change_deg < -180.0 {
            yaw_change_deg += 360.0;
        }
        outcomes.push(PageOutcome {
            page,
            name,
            play_ticks,
            target_hash: hash,
            end_tilt_deg,
            end_height,
            max_tilt_deg: st.max_tilt,
            min_height: st.min_height,
            max_torque: st.max_torque,
            saturated_seconds: st.saturated,
            clipped_ticks: st.clipped,
            drift,
            yaw_change_deg,
            max_tracking_error: st.max_error,
            max_tracking_joint: st.max_error_joint,
            upright: end_tilt_deg < 20.0 && end_height > 0.20,
        });
    }

    Ok(ReferenceOutcome {
        settled_height,
        settled_tilt_deg,
        pages: outcomes,
        warnings: runner.engine.warning_count(),
        finite: runner.engine.qpos().iter().all(|q| q.is_finite()),
    })
}
