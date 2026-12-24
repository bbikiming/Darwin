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
    /// 모델 값을 흔들었으면 실제로 적용된 배율.
    pub perturbation: Option<AppliedPerturbation>,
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

/// 공식 모션 파일의 기준 시나리오 22개: (시작 자세, 차례로 재생할 쪽).
///
/// init(1)에서 시작하는 제스처·춤·물구나무, walkready(9)에서 시작하는 킥·패스·앉기/서기·눕기,
/// 엎드린 자세의 기립 10, 누운 자세의 기립 11. `scripts/sim/run_reference_motions.sh` 와 같은 목록이다.
pub const SCENARIOS: &[(StartPose, &[usize])] = &[
    (StartPose::Stand, &[1, 2]),
    (StartPose::Stand, &[1, 3]),
    (StartPose::Stand, &[1, 4]),
    (StartPose::Stand, &[1, 5]),
    (StartPose::Stand, &[1, 6]),
    (StartPose::Stand, &[1, 17]),
    (StartPose::Stand, &[1, 23]),
    (StartPose::Stand, &[1, 24]),
    (StartPose::Stand, &[1, 27]),
    (StartPose::Stand, &[1, 29]),
    (StartPose::Stand, &[1, 31]),
    (StartPose::Stand, &[1, 38]),
    (StartPose::Stand, &[1, 41]),
    (StartPose::Stand, &[1, 54]),
    (StartPose::Stand, &[9, 12]),
    (StartPose::Stand, &[9, 13]),
    (StartPose::Stand, &[9, 70]),
    (StartPose::Stand, &[9, 71]),
    (StartPose::Stand, &[9, 15, 16]),
    (StartPose::Stand, &[9, 90, 91, 10]),
    (StartPose::Prone, &[10]),
    (StartPose::Supine, &[11]),
];

/// 공식 쪽 하나가 "쓰이는 맥락": 기준 시나리오에서 그 쪽으로 끝나는 가장 짧은 차례와 시작 자세.
/// 기준 시나리오에 없는 쪽은 선 자세에서 그 쪽만 돌린다(셋째 값이 `false`).
pub fn official_context(page: usize) -> (StartPose, Vec<usize>, bool) {
    let found = SCENARIOS
        .iter()
        .filter_map(|(start, pages)| {
            let at = pages.iter().position(|p| *p == page)?;
            Some((*start, pages[..=at].to_vec()))
        })
        .min_by_key(|(_, pages)| pages.len());
    match found {
        Some((start, pages)) => (start, pages, true),
        None => (StartPose::Stand, vec![page], false),
    }
}

/// 흔들 요인. 글자 하나가 요인 하나다(`fomgdt`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PerturbFactors {
    /// `f` 바닥 마찰 ×0.5~1.0.
    pub friction: bool,
    /// `o` 관절 영점 오차 ±`offset_deg`.
    pub offsets: bool,
    /// `m` 링크 질량 ×0.9~1.1.
    pub mass: bool,
    /// `g` 위치 게인 ×0.8~1.25.
    pub gain: bool,
    /// `d` 관절 감쇠 ×0.8~1.25.
    pub damping: bool,
    /// `t` 토크 한계 ×0.92~1.0.
    pub torque: bool,
}

impl PerturbFactors {
    /// 여섯 요인 전부.
    pub const ALL: Self = Self {
        friction: true,
        offsets: true,
        mass: true,
        gain: true,
        damping: true,
        torque: true,
    };

    /// `"fomgdt"` 의 부분 문자열을 읽는다. 모르는 글자가 있으면 `None`.
    pub fn parse(letters: &str) -> Option<Self> {
        let mut out = Self {
            friction: false,
            offsets: false,
            mass: false,
            gain: false,
            damping: false,
            torque: false,
        };
        for c in letters.chars() {
            match c {
                'f' => out.friction = true,
                'o' => out.offsets = true,
                'm' => out.mass = true,
                'g' => out.gain = true,
                'd' => out.damping = true,
                't' => out.torque = true,
                _ => return None,
            }
        }
        Some(out)
    }
}

/// 모델 값을 실제 로봇에서 있을 법한 범위로 흔든다(결정적 난수 — 같은 씨앗이면 같은 값).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Perturbation {
    /// 난수 씨앗. 0 이 아니어야 한다.
    pub seed: u64,
    /// 흔들 요인. 고르지 않은 요인도 난수는 뽑으므로, 씨앗별 값은 요인 선택과 무관하게 같다.
    pub factors: PerturbFactors,
    /// 관절 영점 오차의 범위(도). OP3 축구 연구가 쓴 값은 2.9 다.
    pub offset_deg: f64,
}

/// 실제로 적용된 배율.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AppliedPerturbation {
    /// 바닥 마찰 배율.
    pub friction: f64,
    /// 위치 게인 배율.
    pub gain: f64,
    /// 관절 감쇠 배율.
    pub damping: f64,
    /// 토크 한계 배율.
    pub torque: f64,
    /// 흔든 뒤의 총 질량(kg).
    pub total_mass: f64,
}

/// 기준 실행의 선택 사항. 기본값은 모델을 그대로 쓴다.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ReferenceOptions {
    /// 모델 값을 흔든다.
    pub perturbation: Option<Perturbation>,
    /// 위치 게인 전체에 곱할 배율.
    pub kp_scale: f64,
    /// 모든 관절의 토크 한계(N·m)를 이 값으로 바꾼다.
    pub force_limit: Option<f64>,
    /// 시뮬 시간 간격(초)을 바꾼다. 8 ms 를 나누어 떨어지게 해야 한다.
    pub timestep: Option<f64>,
}

impl Default for ReferenceOptions {
    fn default() -> Self {
        Self {
            perturbation: None,
            kp_scale: 1.0,
            force_limit: None,
            timestep: None,
        }
    }
}

/// 마구잡이 입력 시험의 결과.
#[derive(Debug, Clone, PartialEq)]
pub struct FuzzOutcome {
    /// 최대 관절 토크(N·m).
    pub max_torque: f64,
    /// 관절이 허용 범위를 벗어난 정도의 최대(rad).
    pub worst_range_violation: f64,
    /// 끝났을 때 몸통 높이(m).
    pub end_height: f64,
    /// MuJoCo 수치 경고의 누적 횟수.
    pub warnings: u64,
    /// 끝났을 때 모든 좌표가 유한한 값인가.
    pub finite: bool,
}

impl FuzzOutcome {
    /// 통과: 수치 경고가 없고 좌표가 유한하다(넘어지는 것은 상관없다).
    pub fn passed(&self) -> bool {
        self.warnings == 0 && self.finite
    }
}

/// `scripts/sim/motiontest.c` 와 같은 난수열(64비트 선형 합동).
struct Lcg(u64);

impl Lcg {
    fn uniform(&mut self, lo: f64, hi: f64) -> f64 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        let bits = (self.0 >> 11) & ((1u64 << 53) - 1);
        lo + (hi - lo) * bits as f64 / (1u64 << 53) as f64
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
    kp_scale: f64,
    /// 관절 영점 오차(rad). 목표에 더해진다.
    offset: [f64; NUM_JOINT_SLOTS],
    qpos_index: [usize; NUM_JOINT_SLOTS],
    /// 8 ms 틱 하나에 들어가는 시뮬 스텝 수.
    substeps: u32,
    /// 흔들기에 쓴 난수의 다음 상태(마구잡이 시험이 이어 쓴다).
    rng: Option<Lcg>,
    applied: Option<AppliedPerturbation>,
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
    /// 모델을 싣고 선택 사항을 적용한다. 순서는 C 도구와 같다(결과가 한 자리까지 같도록).
    fn new(model: &Path, options: &ReferenceOptions) -> Result<Self, SimError> {
        let mut engine = Engine::load(model)?;
        if engine.actuator_count() != NUM_JOINT_SLOTS - 1 {
            return Err(SimError::Model(format!(
                "액추에이터가 20개가 아니다: {}",
                engine.actuator_count()
            )));
        }
        if !engine.has_free_root() {
            return Err(SimError::Model("뿌리가 자유 관절이 아니다".into()));
        }
        if !(options.kp_scale.is_finite() && options.kp_scale > 0.0) {
            return Err(SimError::Model(format!(
                "게인 배율 {} 은 쓸 수 없다",
                options.kp_scale
            )));
        }
        if let Some(dt) = options.timestep {
            engine.set_timestep(dt)?;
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
        if let Some(limit) = options.force_limit {
            if !(limit.is_finite() && limit > 0.0) {
                return Err(SimError::Model(format!("토크 한계 {limit} 는 쓸 수 없다")));
            }
            engine.set_force_limit(limit);
        }

        let mut offset = [0.0; NUM_JOINT_SLOTS];
        let mut rng = None;
        let mut applied = None;
        if let Some(p) = options.perturbation {
            if p.seed == 0 || !(p.offset_deg.is_finite() && p.offset_deg >= 0.0) {
                return Err(SimError::Model(
                    "흔들기: 씨앗은 0 이 아니어야 하고 영점 범위는 0 이상이어야 한다".into(),
                ));
            }
            let mut r = Lcg(p.seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1));
            for _ in 0..4 {
                r.uniform(0.0, 1.0);
            }
            let mut friction = r.uniform(0.5, 1.0);
            let mut gain = r.uniform(0.8, 1.25);
            let mut damping = r.uniform(0.8, 1.25);
            let mut torque = r.uniform(0.92, 1.0);
            if !p.factors.friction {
                friction = 1.0;
            }
            if !p.factors.gain {
                gain = 1.0;
            }
            if !p.factors.damping {
                damping = 1.0;
            }
            if !p.factors.torque {
                torque = 1.0;
            }
            engine.scale_friction(friction);
            for id in 1..NUM_JOINT_SLOTS {
                let off = r.uniform(-p.offset_deg, p.offset_deg) * PI / 180.0;
                offset[id] = if p.factors.offsets { off } else { 0.0 };
                base_kp[id] *= gain;
            }
            engine.scale_joint_damping(damping);
            engine.scale_force_limit(torque);
            for body in 1..engine.body_count() {
                let mut k = r.uniform(0.9, 1.1);
                if !p.factors.mass {
                    k = 1.0;
                }
                engine.scale_body_mass(body, k);
            }
            engine.recompute_constants()?;
            applied = Some(AppliedPerturbation {
                friction,
                gain,
                damping,
                torque,
                total_mass: engine.total_mass(),
            });
            rng = Some(r);
        }

        Ok(Self {
            engine,
            torso,
            base_kp,
            kp_scale: options.kp_scale,
            offset,
            qpos_index,
            substeps,
            rng,
            applied,
        })
    }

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
    ) -> Result<(), SimError> {
        let mut clipped = false;
        for id in 1..NUM_JOINT_SLOTS {
            let act = id - 1;
            let mut q = raw_to_rad(values[id]) + self.offset[id];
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
            let kp = self.base_kp[id] * self.kp_scale * (f64::from(p_gain[id]) / 32.0);
            self.engine.set_actuator_kp(act, kp);
        }
        st.clipped += u64::from(clipped);
        st.ticks += 1;

        let dt = self.engine.timestep();
        for _ in 0..self.substeps {
            self.engine.step(1)?;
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
        Ok(())
    }
}

/// 재생 중 한 순간의 로봇 상태(화면 재생용).
#[derive(Debug, Clone, PartialEq)]
pub struct Frame {
    /// 안정화 시작부터의 시간(초).
    pub time: f64,
    /// 재생 중인 쪽 번호. 안정화 구간은 0.
    pub page: usize,
    /// 관절 20개의 **실제** 각도를 원시값 눈금(2048 이 0 rad)으로. 인덱스 0 이 ID 1.
    pub joints: [f64; NUM_JOINT_SLOTS - 1],
    /// 몸통 위치(m, z 가 위).
    pub position: [f64; 3],
    /// 몸통 회전 행렬(행 우선 9개).
    pub rotation: [f64; 9],
}

/// `every` 틱마다 한 장씩 모은다.
struct Recorder {
    every: u64,
    ticks: u64,
    frames: Vec<Frame>,
}

impl Recorder {
    fn capture(&mut self, runner: &Runner, page: usize) {
        if self.ticks % self.every == 0 {
            let qpos = runner.engine.qpos();
            let mut joints = [0.0; NUM_JOINT_SLOTS - 1];
            for id in 1..NUM_JOINT_SLOTS {
                joints[id - 1] = qpos[runner.qpos_index[id]] * 2048.0 / PI + 2048.0;
            }
            self.frames.push(Frame {
                time: self.ticks as f64 * TICK_SECONDS,
                page,
                joints,
                position: runner.engine.body_position(runner.torso),
                rotation: runner.engine.body_rotation(runner.torso),
            });
        }
        self.ticks += 1;
    }
}

/// [`run_reference_with`] 와 같은 실행을 하면서 `every_ticks`(8 ms 단위)마다 상태를 모은다.
/// 기록은 읽기만 하므로 판정과 지표는 기록하지 않은 실행과 같다.
pub fn run_reference_recorded(
    model: &Path,
    motion_bin: &[u8],
    start: StartPose,
    pages: &[usize],
    options: &ReferenceOptions,
    every_ticks: u32,
) -> Result<(ReferenceOutcome, Vec<Frame>), SimError> {
    if every_ticks == 0 {
        return Err(SimError::Model("기록 간격은 1틱 이상이어야 한다".into()));
    }
    let mut recorder = Recorder {
        every: u64::from(every_ticks),
        ticks: 0,
        frames: Vec::new(),
    };
    let outcome = run_scenario(
        model,
        motion_bin,
        start,
        pages,
        options,
        Some(&mut recorder),
    )?;
    Ok((outcome, recorder.frames))
}

/// 시나리오 하나를 기준 모델 그대로 돌린다. [`run_reference_with`] 의 기본 선택 사항 판이다.
pub fn run_reference(
    model: &Path,
    motion_bin: &[u8],
    start: StartPose,
    pages: &[usize],
) -> Result<ReferenceOutcome, SimError> {
    run_reference_with(
        model,
        motion_bin,
        start,
        pages,
        &ReferenceOptions::default(),
    )
}

/// 시나리오 하나를 돌린다: 시작 자세에서 2초 안정화한 뒤 `pages` 를 차례로 재생하고,
/// 페이지마다 1.5초 더 지켜본 뒤 판정한다.
///
/// `model` 은 OP2 장면 파일(`models/op2/scene.xml`), `motion_bin` 은 `motion_4096.bin` 의 내용이다.
pub fn run_reference_with(
    model: &Path,
    motion_bin: &[u8],
    start: StartPose,
    pages: &[usize],
    options: &ReferenceOptions,
) -> Result<ReferenceOutcome, SimError> {
    run_scenario(model, motion_bin, start, pages, options, None)
}

fn run_scenario(
    model: &Path,
    motion_bin: &[u8],
    start: StartPose,
    pages: &[usize],
    options: &ReferenceOptions,
    mut recorder: Option<&mut Recorder>,
) -> Result<ReferenceOutcome, SimError> {
    let mut runner = Runner::new(model, options)?;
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
        runner.tick(&player.values, &player.p_gain, &mut settle)?;
        if let Some(r) = recorder.as_deref_mut() {
            r.capture(&runner, 0);
        }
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
            runner.tick(&player.values, &player.p_gain, &mut st)?;
            if let Some(r) = recorder.as_deref_mut() {
                r.capture(&runner, page);
            }
        }
        if player.is_playing() {
            return Err(SimError::Motion(format!(
                "page {page} 가 160초 안에 끝나지 않는다(자기 자신으로 이어지는 쪽)"
            )));
        }
        let play_ticks = st.ticks;
        for _ in 0..188 {
            runner.tick(&player.values, &player.p_gain, &mut st)?;
            if let Some(r) = recorder.as_deref_mut() {
                r.capture(&runner, page);
            }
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
        perturbation: runner.applied,
        warnings: runner.engine.warning_count(),
        finite: runner.engine.qpos().iter().all(|q| q.is_finite()),
    })
}

/// 마구잡이 입력 시험: 서서 2초 안정화한 뒤, 0.3초마다 20개 관절 목표를 전 범위에서 새로 뽑아
/// `seconds` 초 동안 넣는다. 로봇은 넘어진다 — 보는 것은 시뮬이 수치적으로 버티는가다.
pub fn run_fuzz(
    model: &Path,
    seconds: f64,
    options: &ReferenceOptions,
) -> Result<FuzzOutcome, SimError> {
    if !(seconds.is_finite() && (0.0..=86_400.0).contains(&seconds)) {
        return Err(SimError::Model(format!(
            "시험 길이 {seconds} 초는 쓸 수 없다"
        )));
    }
    let mut runner = Runner::new(model, options)?;
    let mut values = [2048u16; NUM_JOINT_SLOTS];
    let p_gain = [32i32; NUM_JOINT_SLOTS];
    let mut settle = Stats::new();
    for _ in 0..250 {
        runner.tick(&values, &p_gain, &mut settle)?;
    }
    let mut rng = runner.rng.take().unwrap_or(Lcg(12345));
    let mut st = Stats::new();
    let mut worst = 0.0f64;
    let ticks = (seconds / TICK_SECONDS) as u64;
    for t in 0..ticks {
        if t % 37 == 0 {
            for value in values.iter_mut().skip(1) {
                *value = rng.uniform(0.0, 4095.99) as u16;
            }
        }
        runner.tick(&values, &p_gain, &mut st)?;
        let over = runner.engine.worst_range_violation();
        if over > worst {
            worst = over;
        }
    }
    Ok(FuzzOutcome {
        max_torque: st.max_torque,
        worst_range_violation: worst,
        end_height: runner.height(),
        warnings: runner.engine.warning_count(),
        finite: runner.engine.qpos().iter().all(|q| q.is_finite()),
    })
}

/// 시나리오 하나를 여러 번 돌린 집계.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScenarioTally {
    /// 시작 자세.
    pub start: StartPose,
    /// 재생한 쪽들.
    pub pages: &'static [usize],
    /// 돌린 횟수.
    pub runs: usize,
    /// 서서 끝난 횟수.
    pub passed: usize,
    /// 수치 경고가 났거나 실행 자체가 실패한 횟수(넘어진 것과 구분한다).
    pub errors: usize,
}

/// 기준 시나리오 22개([`SCENARIOS`])를 `runs` 의 선택 사항마다 한 번씩 돌린다.
/// 실행마다 엔진을 따로 만들어 모든 코어에서 나눠 돌린다. 결과는 실행 순서와 무관하게 같다.
pub fn run_sweep(model: &Path, motion_bin: &[u8], runs: &[ReferenceOptions]) -> Vec<ScenarioTally> {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let jobs: Vec<(usize, &ReferenceOptions)> = (0..SCENARIOS.len())
        .flat_map(|s| runs.iter().map(move |options| (s, options)))
        .collect();
    let next = AtomicUsize::new(0);
    let workers = std::thread::available_parallelism()
        .map_or(4, usize::from)
        .min(jobs.len().max(1));
    // Some(true) 통과, Some(false) 넘어짐, None 수치 경고·오류.
    let results: Vec<(usize, Option<bool>)> = std::thread::scope(|scope| {
        let handles: Vec<_> = (0..workers)
            .map(|_| {
                scope.spawn(|| {
                    let mut out = Vec::new();
                    loop {
                        let k = next.fetch_add(1, Ordering::Relaxed);
                        let Some(&(s, options)) = jobs.get(k) else {
                            break;
                        };
                        let (start, pages) = SCENARIOS[s];
                        let verdict = run_reference_with(model, motion_bin, start, pages, options)
                            .ok()
                            .filter(|o| o.warnings == 0 && o.finite)
                            .map(|o| o.passed());
                        out.push((s, verdict));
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
    SCENARIOS
        .iter()
        .enumerate()
        .map(|(s, (start, pages))| {
            let mine = results.iter().filter(|(k, _)| *k == s);
            ScenarioTally {
                start: *start,
                pages,
                runs: runs.len(),
                passed: mine.clone().filter(|(_, v)| *v == Some(true)).count(),
                // 일꾼이 죽어 결과가 빠진 실행도 오류로 센다.
                errors: runs.len() - mine.filter(|(_, v)| v.is_some()).count(),
            }
        })
        .collect()
}
