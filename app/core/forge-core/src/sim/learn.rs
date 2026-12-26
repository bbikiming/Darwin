//! 궤적 최적화 — 설계서 §6.1 "트랙 A" 의 시뮬 안쪽 절반.
//!
//! 공식 모션 한 쪽의 키프레임 각도를 조금씩 바꿔 가며 시뮬에서 굴려 보고, 넘어지지 않고
//! 서보에 무리가 덜 가는 쪽으로 좁혀 간다. 최적화기는 대각 공분산 CMA-ES(sep-CMA-ES,
//! Ros & Hansen 2008)를 직접 구현했다 — 미분이 필요 없고 접촉이 많은 동작에 강하다.
//!
//! **범위.** 여기서 나오는 것은 "이 모델에서 더 잘 버티는 키프레임"이다. 모델이 실제 로봇으로
//! 보정되지 않았으므로(설계서 §5.3, L3) 결과를 로봇에 보내는 경로는 만들지 않았다.
//!
//! - 바꾸는 값: 대상 쪽의 스텝마다, 고른 관절마다의 각도 보정(도). 범위는 ±`max_offset_deg`.
//! - 평가: 후보 하나를 기준 모델(씨앗 0)과 흔든 모델 여러 벌에서 굴려 평균과 최악을 함께 본다.
//! - 흔든 모델은 **세대마다 새로 뽑는다**(설계서 §6.3). 같은 몇 벌만 계속 쓰면 그 모델에만 맞는
//!   동작이 나온다 — 실제로 고정 9벌로 학습한 킥은 새 모델 100벌에서 통과율이 74 → 63 으로 떨어졌다.
//! - "지금까지의 최고"는 학습 모델과 겹치지 않는 **선별 세트**(고정)에서 분포 중심을 재어 고른다.
//!   그래서 최고 비용은 세대 사이에 비교할 수 있고, 선별 세트에서 기준 동작보다 나빠지지 않는다.
//! - 선택(기본 꺼짐): 선별 세트를 이긴 중심을 더 큰 **확인 세트**에서 지금까지의 최고와 한 번 더 겨루게
//!   할 수 있다([`LearnConfig::confirm_seeds`]). 확인은 채택만 바꾸고 탐색(분포·난수)은 건드리지 않는다.
//! - 선택(기본 꺼짐): 학습을 시작할 때 쪽 전체의 **재생 시간 배율**을 격자로 훑어 하나를 고를 수 있다
//!   ([`LearnConfig::time`]). 배율은 모션 파일의 `time`/`pause` 바이트를 고치는 변환([`apply_time_scale`])이고,
//!   고른 뒤에는 학습 내내 고정이다 — 그 파일 위에서 영점 보정을 학습한다.
//! - 거울 전이: 한쪽에서 학습한 보정을 좌우 짝 쪽으로 옮기는 사상([`mirror_offsets`])과, 두 쪽이 실제로
//!   거울상인지 재는 잔차([`mirror_residual`])가 있다. 학습기·상태는 건드리지 않는다 — 옮긴 보정을 짝 쪽에서
//!   [`compare`] 로 재 보는 데만 쓴다.
//! - 결정성: 같은 상태·같은 입력이면 결과가 같다(스레드 수와 무관).

use std::path::Path;

use serde::{Deserialize, Serialize};

use super::engine::SimError;
use super::reference::{
    official_context, run_reference_with, PerturbFactors, Perturbation, ReferenceOptions,
    ReferenceOutcome, StartPose,
};
use crate::motion::action_player::{ActionPage, ActionPlayer, MAX_STEPS, NUM_JOINT_SLOTS};
use crate::stats::{wilson_interval, PairedCounts, ALPHA, Z95};
use crate::synth::library::TIME_BASE_SCHEDULE;
use crate::synth::ops::mirror::{MirrorMode, HEAD_PAN_ID, HEAD_TILT_ID, MIRROR_PAIRS};

/// 원시값 눈금 / 도.
pub const RAW_PER_DEG: f64 = 4096.0 / 360.0;
const PAGE_SIZE_BYTES: usize = 512;
const INVALID_BIT: u16 = 0x4000;
/// 페이지 머리의 체크섬 바이트 위치(펌웨어 `Action.h` 의 `PAGEHEADER.checksum`).
const CHECKSUM_OFFSET: usize = 31;

/// 한 번에 다룰 수 있는 후보 수·씨앗 수·세대 크기의 상한. 앱이 실수로 큰 값을 보내도 끝없이 돌지 않게 한다.
pub const MAX_POPULATION: usize = 64;
/// 학습에 쓰는 흔든 모델 수의 상한.
pub const MAX_TRAIN_SEEDS: usize = 16;
/// 선별 세트의 흔든 모델 수(기준 모델은 따로 포함).
pub const SELECTION_SEEDS: usize = 12;
/// 검증 한 번에 돌릴 수 있는 씨앗 수의 상한.
pub const MAX_EVAL_SEEDS: usize = 500;
/// 확인 세트의 흔든 모델 수의 상한. 확인 세트의 번호 영역([`SEED_CONFIRM_DOMAIN`]) 폭과 같다.
pub const MAX_CONFIRM_SEEDS: usize = MAX_EVAL_SEEDS;

// 씨앗 대역 — 모델 씨앗을 어디에 쓰는지는 여기 한 곳에만 적는다.
//
// 흔들기의 난수(reference.rs 의 LCG)는 씨앗에 대해 아핀이라, 번호가 이어진 씨앗들은 서로 독립인
// 표본이 아니다(n 번째 추출이 씨앗에 대한 등차수열이 된다). 그래서 새로 만드는 세트는 번호를
// [`scattered`] 로 흩어 쓴다. 선별·학습 대역은 이미 나온 학습 궤적을 그대로 재현하려고 연속 번호로 둔다.

/// 기준 모델(흔들지 않음).
pub const SEED_REFERENCE: u64 = 0;
/// 선별 세트의 첫 씨앗. [`SELECTION_SEEDS`] 벌, 연속 번호(바꾸면 학습 궤적이 달라진다).
pub const SEED_SELECTION_FIRST: u64 = 3000;
/// 확인 세트의 번호 영역. [`scattered`] 로 흩어 쓴다.
pub const SEED_CONFIRM_DOMAIN: u64 = 4000;
/// 검증의 첫 씨앗. 연속 번호(옛 방식)로도, 흩어서도 쓴다([`SeedScheme`]).
pub const SEED_VALIDATION_FIRST: u64 = 5000;
/// 시간 배율 훑기의 번호 영역. [`scattered`] 로 흩어 쓴다.
pub const SEED_TIME_SCAN_DOMAIN: u64 = 7000;
/// 학습 씨앗의 바닥: `10000 + 세대 × 100 + k`, 연속 번호(바꾸면 학습 궤적이 달라진다).
pub const SEED_TRAINING_FIRST: u64 = 10_000;
/// 학습 씨앗이 세대마다 건너뛰는 폭.
const SEED_TRAINING_STRIDE: u64 = 100;

// splitmix64 에 섞는 상수 — 쓰임마다 달라야 난수 열이 겹치지 않는다. 새로 쓸 때는 여기에 더한다.

/// 씨앗별 관절 마찰 뽑기.
const SALT_JOINT_FRICTION: u64 = 0x6A09_E667_F3BC_C908;
/// 탐색(후보 뽑기) 난수의 첫 상태.
const SALT_SEARCH: u64 = 0xD1B5_4A32_D192_ED03;
/// 씨앗 번호 흩기([`scattered`]).
const SALT_SCATTER: u64 = 0xA54F_F53A_5F1D_36F1;
// 예약(아직 쓰지 않는다): 0xBB67_AE85_84CA_A73B 제어 지연, 0x3C6E_F372_FE94_F82B 서보 데드밴드.

/// 번호를 64비트 전체에 흩은 모델 씨앗. 흔들기의 난수는 그대로고 씨앗 번호만 바꾼다.
///
/// 0 은 기준 모델을 뜻하므로 1 로 바꾼다.
pub fn scattered(index: u64) -> u64 {
    Gauss(index ^ SALT_SCATTER).next_u64().max(1)
}

/// 씨앗 묶음을 번호에서 만드는 방식.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SeedScheme {
    /// `first, first + 1, …` — 옛 방식. 이미 낸 수치를 재현할 때 쓴다.
    #[default]
    Sequential,
    /// `scattered(first), scattered(first + 1), …`
    Scattered,
}

/// `first` 부터 `count` 개의 모델 씨앗. 어느 방식이든 0(기준 모델)은 나오지 않는다.
pub fn seed_list(scheme: SeedScheme, first: u64, count: usize) -> Vec<u64> {
    (0..count as u64)
        .map(|k| {
            let index = first.wrapping_add(k);
            match scheme {
                SeedScheme::Sequential => index.max(1),
                SeedScheme::Scattered => scattered(index),
            }
        })
        .collect()
}

/// 흩은 번호 영역 하나가 차지하는 폭. 확인 세트·시간 배율 훑기 영역([`SEED_CONFIRM_DOMAIN`],
/// [`SEED_TIME_SCAN_DOMAIN`])은 각각 이만큼을 자기 것으로 본다(한 세트의 상한 [`MAX_EVAL_SEEDS`] 와 같다).
const SEED_DOMAIN_WIDTH: u64 = MAX_EVAL_SEEDS as u64;

/// 검증 씨앗 `count` 개를 `first` 부터 잡아도 되는지 본다 — 학습이 쓰는 대역과 겹치면 "학습에 쓰지 않은
/// 모델"이 거짓이 된다.
///
/// - 어느 방식이든 `first` 는 0(기준 모델)이 아니어야 한다.
/// - 연속 번호: 선별 세트(`3000..3012`)와 겹치거나 학습 대역(`10000` 부터)에 닿으면 거절한다.
/// - 흩은 번호: 확인 세트·시간 배율 훑기의 번호 영역과 겹치면 거절한다(같은 번호는 같은 모델이 된다).
///
/// 거절 이유는 문장으로만 돌려준다 — 인자가 틀린 것이지 모델·모션 파일의 잘못([`SimError`])이 아니다.
pub fn check_validation_seeds(scheme: SeedScheme, first: u64, count: usize) -> Result<(), String> {
    if first == SEED_REFERENCE {
        return Err("검증 씨앗은 0 이 아니어야 한다(0 은 기준 모델)".into());
    }
    let Some(end) = first.checked_add(count as u64) else {
        return Err(format!("검증 씨앗 {first} 부터 {count} 개는 범위를 넘는다"));
    };
    let overlaps = |begin: u64, width: u64| first < begin + width && begin < end;
    match scheme {
        SeedScheme::Sequential => {
            if overlaps(SEED_SELECTION_FIRST, SELECTION_SEEDS as u64) {
                return Err(format!(
                    "검증 씨앗 {first}..{end} 가 선별 세트({SEED_SELECTION_FIRST}..{}) 와 겹친다",
                    SEED_SELECTION_FIRST + SELECTION_SEEDS as u64
                ));
            }
            if end > SEED_TRAINING_FIRST {
                return Err(format!(
                    "검증 씨앗 {first}..{end} 가 학습 대역({SEED_TRAINING_FIRST} 부터) 에 닿는다"
                ));
            }
        }
        SeedScheme::Scattered => {
            for (name, begin) in [
                ("확인 세트", SEED_CONFIRM_DOMAIN),
                ("시간 배율 훑기", SEED_TIME_SCAN_DOMAIN),
            ] {
                if overlaps(begin, SEED_DOMAIN_WIDTH) {
                    return Err(format!(
                        "검증 씨앗 번호 {first}..{end} 가 {name} 영역({begin}..{}) 과 겹친다",
                        begin + SEED_DOMAIN_WIDTH
                    ));
                }
            }
        }
    }
    Ok(())
}

/// 바꿀 관절 묶음.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JointGroup {
    /// 팔 6개(ID 1~6).
    Arms,
    /// 다리 12개(ID 7~18).
    Legs,
    /// 전부 20개.
    All,
}

impl JointGroup {
    /// `arms` / `legs` / `all`.
    pub fn parse(text: &str) -> Option<Self> {
        match text {
            "arms" => Some(Self::Arms),
            "legs" => Some(Self::Legs),
            "all" => Some(Self::All),
            _ => None,
        }
    }

    /// 요청·상태에 적는 이름.
    pub fn name(self) -> &'static str {
        match self {
            Self::Arms => "arms",
            Self::Legs => "legs",
            Self::All => "all",
        }
    }

    fn ids(self) -> std::ops::RangeInclusive<usize> {
        match self {
            Self::Arms => 1..=6,
            Self::Legs => 7..=18,
            Self::All => 1..=NUM_JOINT_SLOTS - 1,
        }
    }
}

/// 무엇을 어떤 맥락에서 다듬는가.
#[derive(Debug, Clone, PartialEq)]
pub struct Task {
    /// 시작 자세.
    pub start: StartPose,
    /// 차례로 재생할 쪽. 마지막이 다듬는 대상이다.
    pub pages: Vec<usize>,
    /// 다듬는 쪽.
    pub page: usize,
    /// 그 쪽의 스텝 수.
    pub steps: usize,
    /// 바꾸는 관절 ID.
    pub joints: Vec<usize>,
    /// 기준 시나리오에 든 쪽인가.
    pub in_reference_set: bool,
}

impl Task {
    /// 공식 쪽 하나를 그 쪽이 쓰이는 맥락에서 다듬는 과제를 만든다.
    pub fn for_official_page(
        motion_bin: &[u8],
        page: usize,
        group: JointGroup,
    ) -> Result<Self, SimError> {
        let player = ActionPlayer::new(motion_bin).ok_or_else(|| {
            SimError::Motion("motion_4096.bin 의 크기가 131072 바이트가 아니다".into())
        })?;
        let decoded = player
            .page(page)
            .filter(|p| p.is_playable())
            .ok_or_else(|| SimError::Motion(format!("page {page} 는 재생할 수 없다")))?;
        let steps = usize::from(decoded.step_count);
        // 그 쪽의 어느 스텝에서도 쓰이지 않는(무효 표시) 관절은 변수에서 뺀다.
        let joints: Vec<usize> = group
            .ids()
            .filter(|id| (0..steps).any(|s| decoded.position[s][*id] & INVALID_BIT == 0))
            .collect();
        if joints.is_empty() {
            return Err(SimError::Motion(format!(
                "page {page} 에는 바꿀 수 있는 관절이 없다"
            )));
        }
        let (start, pages, in_reference_set) = official_context(page);
        Ok(Self {
            start,
            pages,
            page,
            steps,
            joints,
            in_reference_set,
        })
    }

    /// 변수 개수(스텝 × 관절).
    pub fn dims(&self) -> usize {
        self.steps * self.joints.len()
    }
}

/// 대상 쪽의 키프레임에 보정(도)을 더한 모션 파일을 만든다. 체크섬도 다시 맞춘다.
///
/// `offsets_deg` 는 스텝 우선(스텝 0 의 관절들, 스텝 1 의 관절들, …)이다. 무효 표시가 된 칸은
/// 건드리지 않고, 결과는 서보 범위(0..=4095)로 자른다.
pub fn apply_offsets(
    motion_bin: &[u8],
    task: &Task,
    offsets_deg: &[f64],
) -> Result<Vec<u8>, SimError> {
    if offsets_deg.len() != task.dims() {
        return Err(SimError::Motion(format!(
            "보정값이 {} 개여야 하는데 {} 개다",
            task.dims(),
            offsets_deg.len()
        )));
    }
    if offsets_deg.iter().any(|v| !v.is_finite()) {
        return Err(SimError::Motion("보정값에 유한하지 않은 수가 있다".into()));
    }
    let begin = task.page * PAGE_SIZE_BYTES;
    if motion_bin.len() < begin + PAGE_SIZE_BYTES {
        return Err(SimError::Motion(format!(
            "page {} 가 파일 밖이다",
            task.page
        )));
    }
    let mut out = motion_bin.to_vec();
    let page = &mut out[begin..begin + PAGE_SIZE_BYTES];
    for step in 0..task.steps {
        for (k, id) in task.joints.iter().enumerate() {
            let at = 64 + step * 64 + 2 * id;
            let old = u16::from_le_bytes([page[at], page[at + 1]]);
            if old & INVALID_BIT != 0 {
                continue;
            }
            let delta = (offsets_deg[step * task.joints.len() + k] * RAW_PER_DEG).round();
            let new = (f64::from(old) + delta).clamp(0.0, 4095.0) as u16;
            page[at..at + 2].copy_from_slice(&new.to_le_bytes());
        }
    }
    fix_checksum(page);
    Ok(out)
}

/// 페이지 전체 바이트 합의 하위 8비트가 0xff 가 되도록 체크섬 칸을 맞춘다.
fn fix_checksum(page: &mut [u8]) {
    page[CHECKSUM_OFFSET] = 0;
    let sum = page.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
    page[CHECKSUM_OFFSET] = 0xffu8.wrapping_sub(sum);
}

// 거울 사상 — 좌우를 뒤집은 동작과 보정.
//
// 로봇을 시상면에 비추면 좌우 짝 관절이 자리를 바꾸고 각도의 부호가 뒤집힌다(머리 끄덕임만 그대로).
// 원시값으로는 `v ↦ 4096 − v`(2048 이 중립)이고, 보정은 증분이라 상수가 사라져 부호만 바뀐다.
// 짝과 부호는 새 표를 두지 않고 Mirror 합성 연산의 표([`MIRROR_PAIRS`])에서 읽는다 — 그 연산은 원시값을
// `4095 − v` 로 뒤집지만(1눈금 차이) 증분에는 차이가 없다.

/// 좌우 짝 관절. 1↔2 … 17↔18, 머리(19, 20)는 자기 자신. 1..=20 밖이면 `None`.
pub fn mirror_joint(id: usize) -> Option<usize> {
    if id == usize::from(HEAD_PAN_ID) || id == usize::from(HEAD_TILT_ID) {
        return Some(id);
    }
    MIRROR_PAIRS.iter().find_map(|(right, left, _)| {
        let (right, left) = (usize::from(*right), usize::from(*left));
        if id == right {
            Some(left)
        } else if id == left {
            Some(right)
        } else {
            None
        }
    })
}

/// 보정(도)을 거울로 옮길 때의 부호. 좌우 짝과 머리 돌림(19)은 −1, 머리 끄덕임(20)과 그 밖은 +1.
pub fn mirror_offset_sign(id: usize) -> f64 {
    let reflected = id == usize::from(HEAD_PAN_ID)
        || MIRROR_PAIRS.iter().any(|(right, left, mode)| {
            (id == usize::from(*right) || id == usize::from(*left))
                && *mode == MirrorMode::SwapReflect
        });
    if reflected {
        -1.0
    } else {
        1.0
    }
}

/// 공식 모션 파일에서 좌우 짝으로 알려진 쪽 쌍(오른발·왼발 킥, 오른발·왼발 패스).
/// 표에 있어도 잔차가 크면 옮기지 않는다([`MirrorResidual::is_exact`]) — 12↔13 은 거울상이 아니다.
pub const MIRROR_PAGE_PAIRS: &[(usize, usize)] = &[(12, 13), (70, 71)];

/// 그 쪽의 거울 짝(없으면 `None`).
pub fn mirror_partner_page(page: usize) -> Option<usize> {
    MIRROR_PAGE_PAIRS.iter().find_map(|(a, b)| {
        if page == *a {
            Some(*b)
        } else if page == *b {
            Some(*a)
        } else {
            None
        }
    })
}

/// "정확한 거울"로 보는 다리 잔차의 한계(원시값 눈금). 12 눈금 = 1.05°.
///
/// 두 점 사이에서 고른 값이고 보정하지 않았다: 70↔71 은 6 눈금(옮긴 보정이 통했다), 12↔13 은 75 눈금
/// (옮기면 해로웠다). 그 사이의 어디에서 갈리는지는 재지 않았다.
pub const MIRROR_EXACT_MAX_RAW: u32 = 12;

/// 다리 관절(ID 7~18). 거울 잔차는 다리만 판정에 쓴다 — 팔은 공장 자세부터 좌우가 80 눈금 어긋나 있어
/// 어떤 쌍도 통과하지 못하고, 넘어짐을 가르는 것도 다리다.
const LEG_IDS: std::ops::RangeInclusive<usize> = 7..=18;

/// 두 쪽이 서로의 거울상에 얼마나 가까운가.
///
/// 잔차 = `to − M(from)`, `M(v)[j] = 4096 − v[짝(j)]`(머리 끄덕임은 `v`). 모션 데이터만 보는 값이라
/// 물리 모델과 무관하다.
#[derive(Debug, Clone, PartialEq)]
pub struct MirrorResidual {
    /// 비교한 칸 수(스텝 × 다리 관절 가운데 양쪽 다 유효한 칸).
    pub cells: usize,
    /// 다리 잔차의 최대(눈금).
    pub max_raw: u32,
    /// 다리 잔차의 RMS(도).
    pub rms_deg: f64,
    /// 다리 밖(팔·머리) 잔차의 최대(눈금). 판정에는 쓰지 않고 알리기만 한다.
    pub other_max_raw: u32,
    /// 스텝 수, 스텝별 `pause`·`time`, 쪽의 `speed`·`accel`·반복 수·`schedule`·`next`·`exit` 가 모두 같은가.
    pub timing_equal: bool,
    /// slope(게인)가 짝 관절끼리 같은가(20개 관절 전부).
    pub slopes_mirrored: bool,
    /// 다리에서 무효 표시(0x4000)가 짝끼리 다른 칸 수.
    pub invalid_mismatch: usize,
    /// 맥락이 같고(시작 자세, 대상 쪽 앞의 쪽들) 그 앞의 쪽들이 다리에서 자기 대칭인가
    /// (자기 잔차가 [`MIRROR_EXACT_MAX_RAW`] 이하).
    pub context_symmetric: bool,
}

impl MirrorResidual {
    /// 보정을 옮겨도 되는가. 다리만 보므로 다리 과제([`JointGroup::Legs`])에만 뜻이 있다 — 다리가 가만히 있는
    /// 서로 다른 두 동작도 이 판정을 통과한다.
    pub fn is_exact(&self) -> bool {
        self.timing_equal
            && self.slopes_mirrored
            && self.invalid_mismatch == 0
            && self.context_symmetric
            && self.cells > 0
            && self.max_raw <= MIRROR_EXACT_MAX_RAW
    }
}

/// 쪽 하나의 위치 칸만 견준 값.
struct PositionResidual {
    cells: usize,
    max_raw: u32,
    square_sum: f64,
    other_max_raw: u32,
    invalid_mismatch: usize,
}

/// `to − M(from)` 을 스텝 `steps` 개에 대해 잰다.
fn position_residual(from: &ActionPage, to: &ActionPage, steps: usize) -> PositionResidual {
    let mut out = PositionResidual {
        cells: 0,
        max_raw: 0,
        square_sum: 0.0,
        other_max_raw: 0,
        invalid_mismatch: 0,
    };
    for step in 0..steps.min(MAX_STEPS) {
        for id in 1..NUM_JOINT_SLOTS {
            let Some(partner) = mirror_joint(id) else {
                continue;
            };
            let (there, here) = (from.position[step][partner], to.position[step][id]);
            let leg = LEG_IDS.contains(&id);
            let (there_invalid, here_invalid) = (there & INVALID_BIT != 0, here & INVALID_BIT != 0);
            if there_invalid || here_invalid {
                if leg && there_invalid != here_invalid {
                    out.invalid_mismatch += 1;
                }
                continue;
            }
            let mirrored = if mirror_offset_sign(id) < 0.0 {
                4096 - i32::from(there)
            } else {
                i32::from(there)
            };
            let residual = (i32::from(here) - mirrored).unsigned_abs();
            if leg {
                out.cells += 1;
                out.max_raw = out.max_raw.max(residual);
                out.square_sum += f64::from(residual) * f64::from(residual);
            } else {
                out.other_max_raw = out.other_max_raw.max(residual);
            }
        }
    }
    out
}

/// `from` 쪽과 `to` 쪽의 거울 잔차를 잰다. 스텝 수가 다르면 `timing_equal = false`, `cells = 0` 이다.
pub fn mirror_residual(
    motion_bin: &[u8],
    from: &Task,
    to: &Task,
) -> Result<MirrorResidual, SimError> {
    let player = ActionPlayer::new(motion_bin).ok_or_else(|| {
        SimError::Motion("motion_4096.bin 의 크기가 131072 바이트가 아니다".into())
    })?;
    let read = |page: usize| {
        player
            .page(page)
            .ok_or_else(|| SimError::Motion(format!("page {page} 를 읽지 못했다")))
    };
    let (a, b) = (read(from.page)?, read(to.page)?);

    // 맥락: 같은 자세에서 같은 쪽들을 지나 와야 하고, 그 쪽들이 좌우 대칭이어야 거울 실행이 된다.
    let lead = |task: &Task| task.pages[..task.pages.len().saturating_sub(1)].to_vec();
    let mut context_symmetric = from.start == to.start && lead(from) == lead(to);
    if context_symmetric {
        for page in lead(from) {
            let decoded = read(page)?;
            let own = position_residual(&decoded, &decoded, usize::from(decoded.step_count));
            context_symmetric &= own.max_raw <= MIRROR_EXACT_MAX_RAW && own.invalid_mismatch == 0;
        }
    }

    let slopes_mirrored = (1..NUM_JOINT_SLOTS)
        .all(|id| mirror_joint(id).is_some_and(|partner| b.slope[id] == a.slope[partner]));
    let steps = usize::from(a.step_count);
    if a.step_count != b.step_count || from.steps != to.steps {
        return Ok(MirrorResidual {
            cells: 0,
            max_raw: 0,
            rms_deg: 0.0,
            other_max_raw: 0,
            timing_equal: false,
            slopes_mirrored,
            invalid_mismatch: 0,
            context_symmetric,
        });
    }
    let used = steps.min(MAX_STEPS);
    let timing_equal = a.pause[..used] == b.pause[..used]
        && a.time[..used] == b.time[..used]
        && a.speed == b.speed
        && a.accel == b.accel
        && a.repeat == b.repeat
        && a.schedule == b.schedule
        && a.next == b.next
        && a.exit == b.exit;
    let positions = position_residual(&a, &b, steps);
    let rms_raw = if positions.cells == 0 {
        0.0
    } else {
        (positions.square_sum / positions.cells as f64).sqrt()
    };
    Ok(MirrorResidual {
        cells: positions.cells,
        max_raw: positions.max_raw,
        rms_deg: rms_raw / RAW_PER_DEG,
        other_max_raw: positions.other_max_raw,
        timing_equal,
        slopes_mirrored,
        invalid_mismatch: positions.invalid_mismatch,
        context_symmetric,
    })
}

/// `from` 과제의 보정(도)을 `to` 과제의 보정으로 옮긴다:
/// `out[s·J + k] = 부호(to.joints[k]) · x[s·J + k′]`, `from.joints[k′] = 짝(to.joints[k])`.
///
/// 부호 있는 치환이라 두 번 옮기면 제자리고 크기(제곱합)가 같다. 결과에 `−0.0` 은 없다(0 을 뒤집으면
/// `+0.0` 으로 적는다 — 응답에 `-0.0` 이 나가지 않게).
///
/// 스텝 수나 관절 수가 다르거나, 길이가 `from.dims()` 가 아니거나, 유한하지 않은 값이 있거나, 짝 관절이
/// `from.joints` 에 없으면 오류다.
pub fn mirror_offsets(from: &Task, to: &Task, offsets_deg: &[f64]) -> Result<Vec<f64>, SimError> {
    if offsets_deg.len() != from.dims() {
        return Err(SimError::Motion(format!(
            "보정값이 {} 개여야 하는데 {} 개다",
            from.dims(),
            offsets_deg.len()
        )));
    }
    if offsets_deg.iter().any(|v| !v.is_finite()) {
        return Err(SimError::Motion("보정값에 유한하지 않은 수가 있다".into()));
    }
    if from.steps != to.steps || from.joints.len() != to.joints.len() {
        return Err(SimError::Motion(format!(
            "page {} (스텝 {} × 관절 {}) 의 보정은 page {} (스텝 {} × 관절 {}) 로 옮길 수 없다",
            from.page,
            from.steps,
            from.joints.len(),
            to.page,
            to.steps,
            to.joints.len()
        )));
    }
    // to 의 k 번째 관절이 from 의 몇 번째 관절에서 오는가.
    let sources: Vec<(usize, f64)> = to
        .joints
        .iter()
        .map(|id| {
            mirror_joint(*id)
                .and_then(|partner| from.joints.iter().position(|j| *j == partner))
                .map(|at| (at, mirror_offset_sign(*id)))
                .ok_or_else(|| {
                    SimError::Motion(format!(
                        "page {} 의 관절 {id} 는 page {} 의 보정에 짝이 없다",
                        to.page, from.page
                    ))
                })
        })
        .collect::<Result<_, _>>()?;
    let width = to.joints.len();
    let mut out = Vec::with_capacity(offsets_deg.len());
    for step in 0..to.steps {
        for (at, sign) in &sources {
            out.push(sign * offsets_deg[step * width + at] + 0.0);
        }
    }
    Ok(out)
}

/// 재생 시간 배율(백분율)의 허용 범위. 100 이 원본이고 작을수록 빠르다.
pub const TIME_PCT_MIN: u32 = 25;
/// [`TIME_PCT_MIN`] 참고.
pub const TIME_PCT_MAX: u32 = 800;
/// 훑기가 재 보는 쪽 배율(%). 한계([`TimeConfig`]) 안의 것만 쓰고 100 은 언제나 넣는다.
pub const TIME_SCAN_GRID: [u32; 8] = [70, 85, 100, 120, 150, 200, 300, 400];
/// 훑기 세트의 흔든 모델 수. 번호 영역 [`SEED_TIME_SCAN_DOMAIN`] 을 흩어 쓴다(기준 모델은 넣지 않는다).
pub const TIME_SCAN_SEEDS: usize = 100;
/// 배율을 함께 적용하는 `next` 사슬 쪽 수의 상한(대상 쪽 제외).
pub const MAX_CHAIN_PAGES: usize = 8;
/// 이 틱 수 미만으로는 스텝을 줄이지 않는다 — 이동 틱이 1·2 면 펌웨어 재생기가 그 스텝을 길이 0 으로 만든다.
const MIN_STEP_TICKS: u32 = 3;
/// 스텝 안에서 `pause` · `time` 바이트의 위치(펌웨어 `Action.h` 의 `STEP`).
const STEP_PAUSE_OFFSET: usize = 62;
const STEP_TIME_OFFSET: usize = 63;
/// 페이지 머리의 `speed` 바이트 위치.
const SPEED_OFFSET: usize = 22;

/// 재생 시간을 어떻게 다룰지.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TimeMode {
    /// 시간은 그대로 둔다(기본).
    #[default]
    Off,
    /// 학습을 시작할 때 쪽 전체 배율 하나를 훑어 고른다.
    Page,
    /// 스텝별 배율 — 아직 없다. 요청하면 거절한다.
    Step,
}

impl TimeMode {
    /// 요청·응답에 적는 이름.
    pub fn name(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Page => "page",
            Self::Step => "step",
        }
    }
}

/// 재생 시간 배율 설정. 배율은 정수 백분율이다(70 = 원본의 0.7배 시간 = 더 빠르게).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct TimeConfig {
    /// 방식.
    pub mode: TimeMode,
    /// 훑을 배율의 아래 한계(%). 25 이상 100 이하.
    pub min_pct: u32,
    /// 훑을 배율의 위 한계(%). 100 이상 800 이하.
    pub max_pct: u32,
}

impl Default for TimeConfig {
    fn default() -> Self {
        Self {
            mode: TimeMode::Off,
            min_pct: 70,
            max_pct: 400,
        }
    }
}

impl TimeConfig {
    /// 값이 쓸 만한가. `step` 방식은 아직 없어 거절한다.
    pub fn validate(&self) -> Result<(), SimError> {
        if self.mode == TimeMode::Step {
            return Err(SimError::Model(
                "시간 배율의 step 방식은 아직 없다. off 또는 page 를 쓴다".into(),
            ));
        }
        let ok = (TIME_PCT_MIN..=100).contains(&self.min_pct)
            && (100..=TIME_PCT_MAX).contains(&self.max_pct);
        if ok {
            Ok(())
        } else {
            Err(SimError::Model(format!(
                "시간 배율 범위 {} ~ {} % 는 쓸 수 없다: 아래는 {TIME_PCT_MIN} ~ 100, 위는 100 ~ {TIME_PCT_MAX}",
                self.min_pct, self.max_pct
            )))
        }
    }

    /// 훑을 배율(%): 격자 가운데 한계 안의 것. 100 은 언제나 들어 있다.
    pub fn grid(&self) -> Vec<u32> {
        TIME_SCAN_GRID
            .iter()
            .copied()
            .filter(|pct| *pct == 100 || (self.min_pct..=self.max_pct).contains(pct))
            .collect()
    }
}

/// 시간 배율을 적용한 모션 파일.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TimeScaled {
    /// 고친 모션 파일.
    pub bin: Vec<u8>,
    /// `time` 이나 `pause` 가 255 를 넘어 잘린 스텝 수. 0 이 아니면 스텝 사이의 시간 비가 깨진 것이라
    /// 균일한 배율이 아니다 — 훑기는 그런 배율을 후보에서 뺀다.
    pub clamped_steps: usize,
}

/// 시간 배율이 고칠 쪽: 대상 쪽과 그 `next` 사슬. 배율을 쓸 수 없는 쪽이면 오류다.
///
/// - 대상 쪽과 사슬 쪽은 모두 시간 기준(`schedule == 0x0a`)이어야 한다. 속도 기준 쪽에서는 `time` 바이트가
///   속도라 값을 키우면 오히려 빨라진다.
/// - `speed` 가 0 인 쪽은 거절한다(재생기에서 0 나누기다).
/// - 사슬은 재생기처럼 `next` 를 따라가다 0, 읽지 못하거나 재생할 수 없는 쪽에서 멈춘다. 이미 지난 쪽이나
///   시나리오의 앞 쪽으로 되돌아와도 멈추고, [`MAX_CHAIN_PAGES`] 쪽까지만 간다.
pub fn time_scale_pages(motion_bin: &[u8], task: &Task) -> Result<Vec<usize>, SimError> {
    let player = ActionPlayer::new(motion_bin).ok_or_else(|| {
        SimError::Motion("motion_4096.bin 의 크기가 131072 바이트가 아니다".into())
    })?;
    let usable = |index: usize, page: &ActionPage| {
        if page.speed == 0 {
            Err(SimError::Motion(format!(
                "page {index} 는 speed 가 0 이라 시간 배율을 쓸 수 없다"
            )))
        } else if page.schedule != TIME_BASE_SCHEDULE {
            Err(SimError::Motion(format!(
                "page {index} 는 시간 기준 쪽이 아니라 시간 배율을 쓸 수 없다(time 칸이 속도다)"
            )))
        } else {
            Ok(())
        }
    };
    let target = player
        .page(task.page)
        .ok_or_else(|| SimError::Motion(format!("page {} 를 읽지 못했다", task.page)))?;
    usable(task.page, &target)?;
    if !target.is_playable() {
        return Err(SimError::Motion(format!(
            "page {} 는 재생할 수 없다",
            task.page
        )));
    }
    let mut pages = vec![task.page];
    let mut next = usize::from(target.next);
    while next != 0
        && pages.len() <= MAX_CHAIN_PAGES
        && !pages.contains(&next)
        && !task.pages.contains(&next)
    {
        let Some(page) = player.page(next).filter(ActionPage::is_playable) else {
            break;
        };
        usable(next, &page)?;
        pages.push(next);
        next = usize::from(page.next);
    }
    Ok(pages)
}

/// 시간 배율은 기준 시나리오에 든 쪽에만 쓴다. 그 밖의 쪽은 선 자세에서 그 쪽만 돌리므로 시작 자세가 실제
/// 쓰임과 달라, 거기서 잰 배율의 효과는 시작 자세의 산물이다.
///
/// [`apply_time_scale`] 자체는 바이트 변환이라 쪽을 가리지 않는다. 배율을 평가에 쓰는 입구(학습 시작,
/// 학습 상태, 요청의 `time_pct`)가 이 검사를 한다.
pub fn check_time_scale_task(task: &Task) -> Result<(), SimError> {
    if task.in_reference_set {
        Ok(())
    } else {
        Err(SimError::Model(format!(
            "page {} 는 기준 시나리오에 없어 시간 배율을 쓸 수 없다(시작 자세가 실제 쓰임과 다르다)",
            task.page
        )))
    }
}

/// `value × pct / 100` 을 반올림한다(정수 산술 — 0.5 는 올린다). 플랫폼이 달라도 같은 바이트가 나온다.
fn scale_byte(value: u8, pct: u32) -> u32 {
    (u32::from(value) * pct + 50) / 100
}

/// 대상 쪽과 그 `next` 사슬([`time_scale_pages`])의 `time`·`pause` 를 `pct` % 로 바꾼 모션 파일을 만든다.
/// 고친 쪽마다 체크섬을 다시 맞춘다. `pct == 100` 이면 입력과 바이트 단위로 같다(검사도 하지 않는다).
///
/// 스텝마다(그 쪽의 스텝 수만큼):
/// - `time` 이 0 이면 그대로. 아니면 `(time × pct + 50) / 100` 을 1..=255 로 자른다. 원래 이동이 3틱 이상인데
///   줄인 값이 3틱 미만이면 3틱이 되는 가장 작은 값으로 올린다(재생기가 1·2틱 스텝을 길이 0 으로 만든다).
/// - `pause` 가 0 이면 그대로. 아니면 같은 식으로 바꾸고 255 로 자른다. 원래 멈춤이 1틱 이상이었으면
///   적어도 1틱은 남긴다.
/// - `speed` · `accel` · 반복 수 · 위치 칸과 시나리오의 앞 쪽은 건드리지 않는다.
///
/// 궤적으로 보면 `q(t) → q(t / s)` 에 가깝지만 같지는 않다 — 재생기가 스텝 길이에 맞춰 가감속 구간을
/// 다시 잡고 주행 속도를 ±1023 에서 자른다.
pub fn apply_time_scale(motion_bin: &[u8], task: &Task, pct: u32) -> Result<TimeScaled, SimError> {
    if !(TIME_PCT_MIN..=TIME_PCT_MAX).contains(&pct) {
        return Err(SimError::Model(format!(
            "시간 배율 {pct} % 는 쓸 수 없다: {TIME_PCT_MIN} 이상 {TIME_PCT_MAX} 이하"
        )));
    }
    if pct == 100 {
        return Ok(TimeScaled {
            bin: motion_bin.to_vec(),
            clamped_steps: 0,
        });
    }
    let pages = time_scale_pages(motion_bin, task)?;
    let mut out = motion_bin.to_vec();
    let mut clamped_steps = 0;
    for index in pages {
        let page = &mut out[index * PAGE_SIZE_BYTES..(index + 1) * PAGE_SIZE_BYTES];
        let speed = u32::from(page[SPEED_OFFSET]);
        // 여기까지 온 쪽은 재생할 수 있는 쪽이라 스텝 수가 7 이하이고 speed 가 0 이 아니다.
        let steps = usize::from(page[20]);
        for step in 0..steps {
            let at = 64 + step * 64;
            let mut clamped = false;
            let time = page[at + STEP_TIME_OFFSET];
            if time != 0 {
                let ticks = |t: u32| (t * speed) >> 5;
                let mut new = scale_byte(time, pct).max(1);
                if ticks(u32::from(time)) >= MIN_STEP_TICKS && ticks(new) < MIN_STEP_TICKS {
                    new = (MIN_STEP_TICKS * 32).div_ceil(speed);
                }
                clamped |= new > 255;
                page[at + STEP_TIME_OFFSET] = new.min(255) as u8;
            }
            let pause = page[at + STEP_PAUSE_OFFSET];
            if pause != 0 {
                let ticks = |p: u32| (p << 5) / speed;
                let mut new = scale_byte(pause, pct);
                if ticks(u32::from(pause)) >= 1 && ticks(new) < 1 {
                    new = speed.div_ceil(32);
                }
                clamped |= new > 255;
                page[at + STEP_PAUSE_OFFSET] = new.min(255) as u8;
            }
            clamped_steps += usize::from(clamped);
        }
        fix_checksum(page);
    }
    Ok(TimeScaled {
        bin: out,
        clamped_steps,
    })
}

/// 대상 쪽의 스텝별 `time` 바이트(화면·로그용). 쪽을 읽지 못하면 비어 있다.
pub fn step_times(motion_bin: &[u8], task: &Task) -> Vec<u8> {
    ActionPlayer::new(motion_bin)
        .and_then(|player| player.page(task.page))
        .map_or_else(Vec::new, |page| {
            page.time[..task.steps.min(MAX_STEPS)].to_vec()
        })
}

/// 흔들기 설정(씨앗은 실행마다 따로 준다).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Randomization {
    /// 흔들 요인.
    pub factors: PerturbFactors,
    /// 관절 영점 오차 범위(도).
    pub offset_deg: f64,
    /// 관절 마른 마찰(N·m)의 범위 `(아래, 위)`. `None` 이면 모델 값을 그대로 쓴다.
    ///
    /// 서보 감속기 마찰은 식별하지 못한 값이고(0.03 ~ 0.4 로 추정) 결과를 좌우한다. 범위를 주면
    /// 흔든 모델마다 그 안에서 값을 뽑아, 어느 한 값에만 맞는 보정이 나오지 않게 한다.
    /// 아래와 위가 같으면 모든 모델이 그 값을 쓴다. 기준 모델(씨앗 0)은 아래 끝을 쓴다.
    pub joint_friction: Option<(f64, f64)>,
}

/// 서보 감속기 마찰의 추정 범위(N·m). 근거는 models/op2/README.md 「액추에이터 값의 범위」.
/// 학습의 기본값이다: 다섯 동작을 세 번씩 학습해 보면 이 범위에서 학습한 보정이 모델 값(0.03)
/// 하나에서 학습한 것보다 어느 마찰에서 검증해도 더 잘 서고, 0.4 하나에서 학습한 것은 낮은 마찰에서 오히려 나빠진다.
pub const ESTIMATED_JOINT_FRICTION: (f64, f64) = (0.03, 0.4);

/// 관절 마찰 범위의 위쪽 한계(N·m). 서보 정격 토크(2.5)에 가까운 마찰은 뜻이 없다.
pub const MAX_JOINT_FRICTION: f64 = 2.0;

impl Randomization {
    /// 흔들기만 하는 설정(관절 마찰은 모델 값 그대로).
    pub fn new(factors: PerturbFactors, offset_deg: f64) -> Self {
        Self {
            factors,
            offset_deg,
            joint_friction: None,
        }
    }

    /// 값이 쓸 만한가.
    pub fn validate(&self) -> Result<(), SimError> {
        if !(self.offset_deg.is_finite() && self.offset_deg >= 0.0) {
            return Err(SimError::Model(format!(
                "영점 오차 범위 {} 는 쓸 수 없다",
                self.offset_deg
            )));
        }
        if let Some((lo, hi)) = self.joint_friction {
            let ok = lo.is_finite() && hi.is_finite() && 0.0 <= lo && lo <= hi;
            if !ok || hi > MAX_JOINT_FRICTION {
                return Err(SimError::Model(format!(
                    "관절 마찰 범위 {lo} ~ {hi} 는 쓸 수 없다: 0 이상 {MAX_JOINT_FRICTION} 이하, 아래 ≤ 위"
                )));
            }
        }
        Ok(())
    }

    /// 씨앗 하나의 관절 마찰. 범위 안에서 로그 균등으로 뽑는다(아래가 0 이면 균등).
    ///
    /// 흔들기의 난수 열과는 따로 뽑는다 — 그 열은 C 기준 도구와 비트 단위로 맞춰져 있어 건드리지 않는다.
    pub fn joint_friction_for(&self, seed: u64) -> Option<f64> {
        let (lo, hi) = self.joint_friction?;
        if seed == SEED_REFERENCE || lo >= hi {
            return Some(lo);
        }
        let u = Gauss(seed ^ SALT_JOINT_FRICTION).uniform();
        Some(if lo > 0.0 {
            (lo.ln() + u * (hi.ln() - lo.ln())).exp().clamp(lo, hi)
        } else {
            lo + u * (hi - lo)
        })
    }

    fn options(&self, seed: u64) -> ReferenceOptions {
        ReferenceOptions {
            perturbation: (seed != SEED_REFERENCE).then_some(Perturbation {
                seed,
                factors: self.factors,
                offset_deg: self.offset_deg,
            }),
            joint_friction: self.joint_friction_for(seed),
            ..ReferenceOptions::default()
        }
    }
}

/// 실행 한 번의 점수.
#[derive(Debug, Clone, PartialEq)]
pub struct RunScore {
    /// 모델 씨앗(0 = 기준 모델).
    pub seed: u64,
    /// 서서 끝났는가.
    pub passed: bool,
    /// 비용(작을수록 좋다).
    pub cost: f64,
    /// 재생 중 최대 몸통 기울기(도).
    pub max_tilt_deg: f64,
    /// 토크 한계에 붙어 있던 시간(초, 전 쪽 합).
    pub saturated_seconds: f64,
    /// 최대 관절 토크(N·m).
    pub max_torque: f64,
}

/// 실행 자체가 실패했을 때의 비용.
const COST_ERROR: f64 = 2000.0;

/// 실행 결과를 비용으로 바꾼다.
///
/// - 넘어짐(또는 수치 경고): 1000 + 끝 기울기·끝 높이에 비례한 값 — 넘어진 후보끼리도 "덜 넘어진" 쪽이 낫게.
/// - 토크 한계에 붙은 시간: 초당 20. 서보 과부하가 실기에서 가장 먼저 문제가 된다(설계서 §6.1).
/// - 최대 기울기: 도당 0.2. 최대 토크: N·m 당 2.
pub fn score_run(seed: u64, outcome: &Result<ReferenceOutcome, SimError>) -> RunScore {
    let Ok(outcome) = outcome else {
        return RunScore {
            seed,
            passed: false,
            cost: COST_ERROR,
            max_tilt_deg: 0.0,
            saturated_seconds: 0.0,
            max_torque: 0.0,
        };
    };
    let passed = outcome.passed();
    let max_tilt_deg = outcome
        .pages
        .iter()
        .fold(0.0f64, |m, p| m.max(p.max_tilt_deg));
    let max_torque = outcome
        .pages
        .iter()
        .fold(0.0f64, |m, p| m.max(p.max_torque));
    let saturated_seconds: f64 = outcome.pages.iter().map(|p| p.saturated_seconds).sum();
    let mut cost = 20.0 * saturated_seconds + 0.2 * max_tilt_deg + 2.0 * max_torque;
    if !passed {
        let (tilt, height) = outcome
            .pages
            .last()
            .map_or((180.0, 0.0), |p| (p.end_tilt_deg, p.end_height));
        cost += 1000.0 + 5.0 * tilt + 200.0 * (0.3 - height).max(0.0);
    }
    if !cost.is_finite() {
        cost = COST_ERROR;
    }
    RunScore {
        seed,
        passed,
        cost,
        max_tilt_deg,
        saturated_seconds,
        max_torque,
    }
}

/// 후보 하나를 여러 모델에서 굴린 결과.
#[derive(Debug, Clone, PartialEq)]
pub struct Evaluation {
    /// 종합 비용: 평균 + 0.5 × 최악 + 기준 동작에서 벗어난 정도.
    pub cost: f64,
    /// 실행별 점수(씨앗 순서).
    pub runs: Vec<RunScore>,
}

impl Evaluation {
    /// 서서 끝난 실행 수.
    pub fn passed(&self) -> usize {
        self.runs.iter().filter(|r| r.passed).count()
    }

    /// 통과율의 95% Wilson 구간 `(아래, 위)`.
    ///
    /// 실행이 서로 독립인 표본일 때의 식이다 — 기준 모델(씨앗 0)이 섞인 평가나 번호가 이어진
    /// 씨앗에서는 참고용으로만 읽는다([`crate::stats`]).
    pub fn pass_interval(&self) -> (f64, f64) {
        wilson_interval(self.passed(), self.runs.len(), Z95)
    }
}

/// 기준 동작에서 벗어난 정도의 벌점: 보정 제곱 평균(도²)에 0.05.
fn regularizer(offsets_deg: &[f64]) -> f64 {
    if offsets_deg.is_empty() {
        return 0.0;
    }
    0.05 * offsets_deg.iter().map(|v| v * v).sum::<f64>() / offsets_deg.len() as f64
}

/// 실행별 비용을 후보 하나의 비용으로 모은다: 평균 + 0.5 × 최악 + 벗어난 정도 벌점.
///
/// 최악 항은 꼬리 비율이 1/n 인 꼬리 평균(CVaR)과 같으므로, 이 식은 이미 "평균과 꼬리의 혼합"이다.
/// 꼬리를 더 넓게 잡는 집계(CVaR_α)로 바꾸는 안은 채택하지 않았다 — 씨앗별 비용이 사실상
/// 통과/실패 두 값이라 학습 7벌·선별 13벌에서는 꼬리 표본이 몇 개뿐이다. 그래서 이 식은 그대로 두고,
/// 운 좋게 선별 세트를 이긴 후보를 거르는 일은 확인 세트([`decide`])가 맡는다.
fn combine(runs: Vec<RunScore>, offsets_deg: &[f64]) -> Evaluation {
    let mean = runs.iter().map(|r| r.cost).sum::<f64>() / runs.len().max(1) as f64;
    let worst = runs.iter().fold(0.0f64, |m, r| m.max(r.cost));
    Evaluation {
        cost: mean + 0.5 * worst + regularizer(offsets_deg),
        runs,
    }
}

/// 후보 여러 개를 씨앗 여러 개에서 굴린다(후보 × 씨앗을 한꺼번에 나눠 돌린다).
fn evaluate_many(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    candidates: &[Vec<f64>],
    seeds: &[u64],
    randomization: &Randomization,
) -> Result<Vec<Evaluation>, SimError> {
    let bins: Vec<Vec<u8>> = candidates
        .iter()
        .map(|c| apply_offsets(motion_bin, task, c))
        .collect::<Result<_, _>>()?;
    let jobs: Vec<(usize, u64)> = (0..candidates.len())
        .flat_map(|c| seeds.iter().map(move |s| (c, *s)))
        .collect();
    let scores = super::par_map(&jobs, |(c, seed)| {
        let outcome = run_reference_with(
            model,
            &bins[*c],
            task.start,
            &task.pages,
            &randomization.options(*seed),
        );
        score_run(*seed, &outcome)
    });
    let mut per_candidate: Vec<Vec<RunScore>> = vec![Vec::new(); candidates.len()];
    for ((c, seed), score) in jobs.iter().zip(scores) {
        // 일꾼이 죽어 빠진 실행은 실패로 센다.
        per_candidate[*c].push(score.unwrap_or_else(|| {
            score_run(*seed, &Err(SimError::Model("실행이 끝나지 않았다".into())))
        }));
    }
    Ok(per_candidate
        .into_iter()
        .zip(candidates)
        .map(|(runs, offsets)| combine(runs, offsets))
        .collect())
}

/// 후보 하나를 씨앗 여러 개에서 굴린다.
pub fn evaluate(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    offsets_deg: &[f64],
    seeds: &[u64],
    randomization: &Randomization,
) -> Result<Evaluation, SimError> {
    if seeds.is_empty() || seeds.len() > MAX_EVAL_SEEDS {
        return Err(SimError::Model(format!(
            "씨앗은 1개 이상 {MAX_EVAL_SEEDS}개 이하로 준다"
        )));
    }
    randomization.validate()?;
    let mut all = evaluate_many(
        model,
        motion_bin,
        task,
        &[offsets_deg.to_vec()],
        seeds,
        randomization,
    )?;
    all.pop()
        .ok_or_else(|| SimError::Model("평가 결과가 비었다".into()))
}

/// 확인 세트에서 보정 하나를 잰 결과.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ConfirmScore {
    /// 서서 끝난 수.
    pub passed: usize,
    /// 돌린 모델 수.
    pub total: usize,
    /// 평균 비용 + 벗어난 정도 벌점. 최악 항은 넣지 않는다 — 모델이 많으면 최악은 거의 언제나
    /// "넘어진 실행 하나"라 후보를 가르지 못한다.
    pub cost: f64,
}

/// 한 세대에서 확인 세트를 돌린 결과.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ConfirmReport {
    /// 이 세대 중심의 확인 세트 점수.
    pub score: ConfirmScore,
    /// 지금까지의 최고를 이겨 채택됐는가.
    pub accepted: bool,
}

/// 확인 세트에서 `new` 가 `old` 를 이기는가: **통과 수가 많은 쪽**, 같으면 비용이 낮은 쪽. 완전히 같으면 지킨다.
///
/// 비용만 보면 안 된다 — 넘어진 실행의 비용은 "얼마나 심하게 넘어졌나"를 재므로, 덜 심하게 넘어지는
/// 후보는 한 번 더 넘어지고도 평균 비용이 낮을 수 있다. 두 점수는 같은 확인 세트에서 잰 것이어야 한다.
pub fn confirm_beats(new: ConfirmScore, old: ConfirmScore) -> bool {
    new.passed > old.passed || (new.passed == old.passed && new.cost < old.cost)
}

/// 이 세대의 중심으로 "지금까지의 최고"를 바꿀지 정한다. `(선별 세트를 이겼는가, 채택하는가)`.
///
/// - 1단계(선별): 중심의 선별 세트 비용 `center_cost` 가 지금 최고의 `best_cost` 보다 낮아야 한다.
/// - 2단계(확인): 확인 세트 점수 `confirm` 이 있으면 지금 최고의 점수 `incumbent` 를 [`confirm_beats`] 로
///   이겨야 한다. `confirm` 이 없으면(확인을 끔) 1단계만으로 채택한다 — 예전 규칙 그대로다.
///
/// 확인 세트는 1단계를 통과한 중심에만 돌리므로, 통과하지 못했으면 `confirm` 은 보지 않는다.
pub fn decide(
    center_cost: f64,
    best_cost: f64,
    confirm: Option<ConfirmScore>,
    incumbent: Option<ConfirmScore>,
) -> (bool, bool) {
    let screened = center_cost < best_cost;
    if !screened {
        return (false, false);
    }
    let accepted = match (confirm, incumbent) {
        (Some(new), Some(old)) => confirm_beats(new, old),
        // 겨룰 상대가 없으면 받아들인다(정상 상태에서는 나오지 않는다 — `validate` 가 막는다).
        (Some(_), None) | (None, _) => true,
    };
    (true, accepted)
}

/// 확인 세트의 모델 씨앗 `count` 개. 번호를 흩어 쓰고([`scattered`]) 기준 모델(씨앗 0)은 넣지 않는다 —
/// 탐색 궤적과 무관한 세트라 처음부터 서로 독립인 표본으로 잡는다.
pub fn confirm_seed_list(count: usize) -> Vec<u64> {
    seed_list(SeedScheme::Scattered, SEED_CONFIRM_DOMAIN, count)
}

/// 확인 세트에서 보정 하나를 잰다.
fn confirm(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    offsets_deg: &[f64],
    seeds: &[u64],
    randomization: &Randomization,
) -> Result<ConfirmScore, SimError> {
    let evaluation = evaluate(model, motion_bin, task, offsets_deg, seeds, randomization)?;
    let total = evaluation.runs.len();
    let mean = evaluation.runs.iter().map(|r| r.cost).sum::<f64>() / total.max(1) as f64;
    Ok(ConfirmScore {
        passed: evaluation.passed(),
        total,
        cost: mean + regularizer(offsets_deg),
    })
}

/// 보정 전후를 같은 씨앗에서 굴린 비교.
#[derive(Debug, Clone, PartialEq)]
pub struct Comparison {
    /// 보정 없는 동작(보정 0).
    pub before: Evaluation,
    /// 보정한 동작.
    pub after: Evaluation,
    /// 씨앗별 전후 판정을 짝지어 센 표.
    pub paired: PairedCounts,
}

/// 보정 없는 동작과 보정한 동작을 같은 씨앗·같은 조건에서 굴려 짝지어 센다.
///
/// 같은 씨앗은 물리 값이 같은 모델이므로(흔들기와 관절 마찰이 씨앗만의 함수다) 전후의 차이는
/// 보정뿐이다. 두 평가는 [`evaluate`] 를 따로 두 번 부른 것과 비트 단위로 같다 — 실행마다 엔진을
/// 새로 만들고 실행끼리 나누는 상태가 없다(`tests/sim_learn.rs` 가 지킨다).
pub fn compare(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    offsets_deg: &[f64],
    seeds: &[u64],
    randomization: &Randomization,
) -> Result<Comparison, SimError> {
    if seeds.is_empty() || seeds.len() > MAX_EVAL_SEEDS {
        return Err(SimError::Model(format!(
            "씨앗은 1개 이상 {MAX_EVAL_SEEDS}개 이하로 준다"
        )));
    }
    randomization.validate()?;
    let mut both = evaluate_many(
        model,
        motion_bin,
        task,
        &[vec![0.0; task.dims()], offsets_deg.to_vec()],
        seeds,
        randomization,
    )?
    .into_iter();
    let (Some(before), Some(after)) = (both.next(), both.next()) else {
        return Err(SimError::Model("평가 결과가 비었다".into()));
    };
    pair_evaluations(before, after)
}

/// 같은 씨앗들에서 따로 잰 두 평가를 짝지어 센다. 씨앗 목록(순서 포함)이 다르면 오류다.
///
/// [`compare`] 가 못 하는 비교 — 모션 파일이 서로 다른 전후(시간 배율을 넣기 전과 뒤) — 에 쓴다.
pub fn pair_evaluations(before: Evaluation, after: Evaluation) -> Result<Comparison, SimError> {
    // 짝은 순서로 맞춘다. 두 평가의 씨앗 순서가 어긋나면 표가 뜻을 잃으므로 확인한다.
    let aligned = before.runs.len() == after.runs.len()
        && before
            .runs
            .iter()
            .zip(&after.runs)
            .all(|(b, a)| b.seed == a.seed);
    let passed = |e: &Evaluation| e.runs.iter().map(|r| r.passed).collect::<Vec<bool>>();
    let paired = aligned
        .then(|| PairedCounts::from_pairs(&passed(&before), &passed(&after)))
        .flatten()
        .ok_or_else(|| SimError::Model("전후 평가의 씨앗이 서로 맞지 않는다".into()))?;
    Ok(Comparison {
        before,
        after,
        paired,
    })
}

/// 시간 배율 훑기의 한 줄: 배율 하나를 훑기 세트에서 굴려 원본(100 %)과 같은 씨앗끼리 견준 결과.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScanPoint {
    /// 배율(%).
    pub pct: u32,
    /// 서서 끝난 수. 잘린 배율은 돌리지 않으므로 0 이다.
    pub passed: usize,
    /// 돌린 모델 수. 잘린 배율은 0.
    pub total: usize,
    /// 원본에서는 넘어지고 이 배율에서는 선 씨앗 수.
    pub improved: usize,
    /// 원본에서는 서고 이 배율에서는 넘어진 씨앗 수.
    pub worsened: usize,
    /// 원본과의 짝 비교(McNemar 정확 검정)의 양쪽 p 값. 원본 자신과 잘린 배율은 1.
    pub p_value: f64,
    /// `time`·`pause` 가 255 에서 잘려 후보에서 뺀 배율인가.
    pub clamped: bool,
}

/// 훑기 결과에서 쪽 배율을 고른다. `(고른 배율 %, 훑기 표)`.
///
/// `runs` 는 배율마다 훑기 세트에서의 통과 여부(씨앗 순서)다. 255 에서 잘려 돌리지 않은 배율은 `None`.
/// 100 % 가 반드시 들어 있어야 한다.
///
/// 1. 후보: 원본과 같은 씨앗끼리 견준 McNemar 정확 검정의 p 가 `0.05 / (견준 배율 수)` 보다 작고(본페로니),
///    나아진 씨앗이 나빠진 씨앗보다 많은 배율.
/// 2. 후보 가운데 순증(나아짐 − 나빠짐)이 가장 큰 것을 잡고, 그것과 같은 씨앗끼리 견주어 구별되지 않는
///    (p ≥ 0.05) 후보를 모은다.
/// 3. 그 가운데 100 % 에 가장 가까운 배율을 고른다. 후보가 없으면 100 % 그대로다.
///
/// 비용은 보지 않는다 — 비용의 최악 항은 "한 벌이 넘어지느냐"에 따라 800 넘게 뛰어, 씨앗 묶음만 바꿔도
/// 결정이 뒤집혔다. 통과 수의 짝 비교는 그렇게 뛰지 않는다.
pub fn choose_time_pct(
    runs: &[(u32, Option<Vec<bool>>)],
) -> Result<(u32, Vec<ScanPoint>), SimError> {
    let broken = || SimError::Model("시간 배율 훑기의 결과가 서로 맞지 않는다".into());
    let base = runs
        .iter()
        .find(|(pct, _)| *pct == 100)
        .and_then(|(_, passed)| passed.as_ref())
        .ok_or_else(broken)?;
    let mut points = Vec::with_capacity(runs.len());
    // (배율, 통과 열, 순증, p)
    let mut compared: Vec<(u32, &Vec<bool>, isize, f64)> = Vec::new();
    for (pct, passed) in runs {
        let Some(passed) = passed else {
            points.push(ScanPoint {
                pct: *pct,
                passed: 0,
                total: 0,
                improved: 0,
                worsened: 0,
                p_value: 1.0,
                clamped: true,
            });
            continue;
        };
        let counts = PairedCounts::from_pairs(base, passed).ok_or_else(broken)?;
        let p_value = counts.p_value();
        points.push(ScanPoint {
            pct: *pct,
            passed: passed.iter().filter(|p| **p).count(),
            total: passed.len(),
            improved: counts.improved,
            worsened: counts.worsened,
            p_value,
            clamped: false,
        });
        if *pct != 100 {
            let net = counts.improved as isize - counts.worsened as isize;
            compared.push((*pct, passed, net, p_value));
        }
    }
    let threshold = ALPHA / compared.len().max(1) as f64;
    let distance = |pct: u32| pct.abs_diff(100);
    let candidates: Vec<_> = compared
        .iter()
        .filter(|(_, _, net, p)| *p < threshold && *net > 0)
        .collect();
    // 순증이 가장 큰 후보. 같으면 100 % 에 가까운 쪽.
    let Some(best) = candidates
        .iter()
        .max_by_key(|(pct, _, net, _)| (*net, std::cmp::Reverse(distance(*pct))))
    else {
        return Ok((100, points));
    };
    let mut chosen = best.0;
    for (pct, passed, _, _) in &candidates {
        let against_best = PairedCounts::from_pairs(passed, best.1).ok_or_else(broken)?;
        if against_best.p_value() >= ALPHA && distance(*pct) < distance(chosen) {
            chosen = *pct;
        }
    }
    Ok((chosen, points))
}

/// 시간 배율 훑기 세트의 모델 씨앗. 번호 영역 [`SEED_TIME_SCAN_DOMAIN`] 을 흩어 쓴다.
pub fn time_scan_seed_list() -> Vec<u64> {
    seed_list(
        SeedScheme::Scattered,
        SEED_TIME_SCAN_DOMAIN,
        TIME_SCAN_SEEDS,
    )
}

/// 쪽 배율을 훑어 하나를 고른다(보정 없이). `(고른 배율 %, 훑기 표)`. 규칙은 [`choose_time_pct`].
///
/// 기준 시나리오에 든 쪽만 받는다 — 그 밖의 쪽은 선 자세에서 그 쪽만 돌리는데, 그 출발이 실제 쓰임과
/// 달라 배율의 답도 달라진다(스쿼트 237 은 선 자세에서는 4배, walkready 뒤에서는 2배 느려야 섰다).
pub fn scan_page_scale(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    randomization: &Randomization,
    config: &TimeConfig,
) -> Result<(u32, Vec<ScanPoint>), SimError> {
    scan_page_scale_on(
        model,
        motion_bin,
        task,
        randomization,
        config,
        &time_scan_seed_list(),
    )
}

/// [`scan_page_scale`] 을 주어진 씨앗들에서 돌린다 — 훑기 세트를 바꿔도 결정이 같은지 재 볼 때 쓴다.
pub fn scan_page_scale_on(
    model: &Path,
    motion_bin: &[u8],
    task: &Task,
    randomization: &Randomization,
    config: &TimeConfig,
    seeds: &[u64],
) -> Result<(u32, Vec<ScanPoint>), SimError> {
    config.validate()?;
    if !task.in_reference_set {
        return Err(SimError::Model(format!(
            "page {} 는 기준 시나리오에 없어 시간 배율을 훑지 않는다(시작 자세가 실제 쓰임과 다르다)",
            task.page
        )));
    }
    time_scale_pages(motion_bin, task)?;
    let zeros = vec![0.0; task.dims()];
    let mut runs = Vec::new();
    for pct in config.grid() {
        let scaled = apply_time_scale(motion_bin, task, pct)?;
        if scaled.clamped_steps > 0 {
            runs.push((pct, None));
            continue;
        }
        let evaluation = evaluate(model, &scaled.bin, task, &zeros, seeds, randomization)?;
        runs.push((
            pct,
            Some(evaluation.runs.iter().map(|r| r.passed).collect()),
        ));
    }
    choose_time_pct(&runs)
}

/// 학습 설정.
#[derive(Debug, Clone, PartialEq)]
pub struct LearnConfig {
    /// 다듬을 공식 쪽.
    pub page: usize,
    /// 바꿀 관절 묶음.
    pub group: JointGroup,
    /// 보정 한계(도). 0 초과 30 이하.
    pub max_offset_deg: f64,
    /// 처음 탐색 폭(도).
    pub sigma_deg: f64,
    /// 세대당 후보 수(4 이상).
    pub population: usize,
    /// 세대마다 새로 뽑는 흔든 모델 수(기준 모델은 따로 항상 포함한다).
    pub train_seeds: usize,
    /// 난수 씨앗.
    pub seed: u64,
    /// 흔들기 설정.
    pub randomization: Randomization,
    /// 확인 세트의 흔든 모델 수([`MAX_CONFIRM_SEEDS`] 이하). 0 이면 확인하지 않는다(기본).
    ///
    /// 켜면 선별 세트를 이긴 중심을 이 세트에서 한 번 더 재어, 지금까지의 최고보다 많이 서야(같으면 비용이
    /// 낮아야) 최고를 바꾼다. 탐색은 달라지지 않고 채택만 달라진다.
    pub confirm_seeds: usize,
    /// 재생 시간 배율. 기본은 끔 — 시간은 그대로 두고 지금까지와 똑같이 학습한다.
    ///
    /// `page` 면 학습을 시작할 때 쪽 전체 배율을 훑어([`scan_page_scale`]) 하나를 고르고, 그 배율을 넣은
    /// 동작 위에서 영점 보정을 학습한다. 기준 시나리오에 든 시간 기준 쪽에만 쓸 수 있다.
    pub time: TimeConfig,
}

impl LearnConfig {
    /// `forge sim learn` 의 기본값: 보정 한계 8°, 처음 탐색 폭 2°, 후보 12개, 세대마다 흔든 모델 6벌,
    /// 난수 씨앗 1, 여섯 요인을 모두 흔들고 영점 오차 2.9°, 확인 세트 없음, 시간 배율 끔.
    ///
    /// 관절 마찰은 모델 값 그대로다 — 추정 범위([`ESTIMATED_JOINT_FRICTION`])에서 뽑으려면 부르는 쪽이
    /// `randomization.joint_friction` 을 준다. 다른 값만 바꿀 때는 `LearnConfig { …, ..LearnConfig::new(쪽, 묶음) }`.
    pub fn new(page: usize, group: JointGroup) -> Self {
        Self {
            page,
            group,
            max_offset_deg: 8.0,
            sigma_deg: 2.0,
            population: 12,
            train_seeds: 6,
            seed: 1,
            randomization: Randomization::new(PerturbFactors::ALL, 2.9),
            confirm_seeds: 0,
            time: TimeConfig::default(),
        }
    }
}

/// 학습 상태. 세대 사이에 앱이 그대로 들고 있다가 돌려준다(JSON).
///
/// 칸을 더할 때는 `#[serde(default, skip_serializing_if = …)]` 를 붙여, 그 기능을 쓰지 않는 상태의
/// 문자열이 지금과 바이트 단위로 같게 한다(`tests/sim_learn.rs` 의 `start_state_string_is_pinned` 가 지킨다).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LearnState {
    page: usize,
    group: String,
    max_offset_deg: f64,
    population: usize,
    /// 세대마다 새로 뽑는 흔든 모델 수.
    train_seeds: usize,
    /// 선별 세트(고정). 씨앗 0(기준 모델) 포함.
    seeds: Vec<u64>,
    perturb: String,
    perturb_offset_deg: f64,
    /// 관절 마찰 범위(N·m). 이 칸이 없던 때의 상태는 `None`(모델 값)으로 읽는다.
    #[serde(default)]
    joint_friction: Option<(f64, f64)>,
    /// 끝낸 세대 수.
    pub generation: u32,
    /// 지금 탐색 폭(도).
    pub sigma: f64,
    mean: Vec<f64>,
    variance: Vec<f64>,
    path_sigma: Vec<f64>,
    path_c: Vec<f64>,
    rng: u64,
    /// 지금까지 가장 좋았던 보정(도).
    pub best_offsets: Vec<f64>,
    /// 그 비용.
    pub best_cost: f64,
    /// 보정 없는 기준 동작의 비용.
    pub baseline_cost: f64,
    /// 확인 세트(고정)의 모델 씨앗. 비어 있으면 확인하지 않는다 — 그때는 상태 문자열에 적지 않는다.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    confirm_seeds: Vec<u64>,
    /// 지금 최고(`best_offsets`)의 확인 세트 점수. 확인 세트가 있으면 반드시 있다.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    best_confirm: Option<ConfirmScore>,
    /// 재생 시간 배율(%). 100 이면 원본 시간이고 상태 문자열에 적지 않는다. 학습 내내 고정이다.
    #[serde(
        default = "original_time_pct",
        skip_serializing_if = "is_original_time_pct"
    )]
    time_pct: u32,
    /// 시간 배율 훑기의 표(화면·로그용). 훑지 않았으면 비어 있고 상태 문자열에 적지 않는다.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    time_scan: Vec<ScanPoint>,
}

fn original_time_pct() -> u32 {
    100
}

fn is_original_time_pct(pct: &u32) -> bool {
    *pct == 100
}

/// 한 세대의 요약.
#[derive(Debug, Clone, PartialEq)]
pub struct GenerationReport {
    /// 몇 번째 세대였는가(1부터).
    pub generation: u32,
    /// 이 세대에서 가장 좋았던 후보의 비용(그 세대의 학습 모델 기준 — 세대끼리 비교 불가).
    pub generation_best: f64,
    /// 이 세대 후보들의 평균 비용(위와 같은 기준).
    pub generation_mean: f64,
    /// 이 세대 뒤 분포 중심의 비용(선별 세트 기준 — 세대끼리 비교 가능).
    pub center_cost: f64,
    /// 지금까지의 최고 비용(선별 세트 기준).
    pub best_cost: f64,
    /// 이 세대에서 최고가 바뀌었는가(확인을 켰으면 확인 세트까지 이겼는가).
    pub improved: bool,
    /// 세대 뒤의 탐색 폭(도).
    pub sigma: f64,
    /// 이 세대 후보 중 서서 끝난 실행의 비율(0~1).
    pub pass_rate: f64,
    /// 이 세대에 확인 세트를 돌렸으면 그 결과. 중심이 선별 세트를 못 이겼거나 확인을 껐으면 `None`.
    pub confirm: Option<ConfirmReport>,
}

fn factors_letters(f: &PerturbFactors) -> String {
    let mut s = String::new();
    for (on, c) in [
        (f.friction, 'f'),
        (f.offsets, 'o'),
        (f.mass, 'm'),
        (f.gain, 'g'),
        (f.damping, 'd'),
        (f.torque, 't'),
    ] {
        if on {
            s.push(c);
        }
    }
    s
}

impl LearnState {
    /// 이 상태가 다루는 과제.
    pub fn task(&self, motion_bin: &[u8]) -> Result<Task, SimError> {
        let group = JointGroup::parse(&self.group)
            .ok_or_else(|| SimError::Model(format!("관절 묶음을 모른다: {}", self.group)))?;
        Task::for_official_page(motion_bin, self.page, group)
    }

    /// 이 상태의 흔들기 설정.
    pub fn randomization(&self) -> Result<Randomization, SimError> {
        let factors = PerturbFactors::parse(&self.perturb).ok_or_else(|| {
            SimError::Model(format!(
                "perturb 는 fomgdt 의 글자만 쓴다: {}",
                self.perturb
            ))
        })?;
        let randomization = Randomization {
            joint_friction: self.joint_friction,
            ..Randomization::new(factors, self.perturb_offset_deg)
        };
        randomization.validate()?;
        Ok(randomization)
    }

    /// 선별 세트의 모델 씨앗(0 = 기준 모델 포함).
    pub fn seeds(&self) -> &[u64] {
        &self.seeds
    }

    /// 확인 세트의 모델 씨앗. 확인을 껐으면 비어 있다.
    pub fn confirm_seeds(&self) -> &[u64] {
        &self.confirm_seeds
    }

    /// 지금 최고의 확인 세트 점수. 확인을 껐으면 `None`.
    pub fn best_confirm(&self) -> Option<ConfirmScore> {
        self.best_confirm
    }

    /// 재생 시간 배율(%). 100 이면 원본 시간이다.
    pub fn time_pct(&self) -> u32 {
        self.time_pct
    }

    /// 시간 배율 훑기의 표. 훑지 않았으면 비어 있다.
    pub fn time_scan(&self) -> &[ScanPoint] {
        &self.time_scan
    }

    /// 평가에 쓸 모션 파일: 배율이 100 % 가 아니면 배율을 넣은 사본, 아니면 `None`(입력 그대로 쓴다).
    fn scaled_motions(&self, motion_bin: &[u8], task: &Task) -> Result<Option<Vec<u8>>, SimError> {
        if self.time_pct == 100 {
            return Ok(None);
        }
        Ok(Some(apply_time_scale(motion_bin, task, self.time_pct)?.bin))
    }

    /// `generation` 번째 세대(1부터)의 학습 모델 씨앗. 기준 모델 + 그 세대만의 흔든 모델.
    fn training_seeds(&self, generation: u32) -> Vec<u64> {
        let first = SEED_TRAINING_FIRST + u64::from(generation) * SEED_TRAINING_STRIDE;
        let mut seeds = vec![SEED_REFERENCE];
        seeds.extend(seed_list(SeedScheme::Sequential, first, self.train_seeds));
        seeds
    }

    /// 상태가 과제와 맞는지, 값이 쓸 만한지 확인한다(앱이 돌려준 JSON 을 그대로 믿지 않는다).
    fn validate(&self, task: &Task) -> Result<(), SimError> {
        let n = task.dims();
        let vectors = [
            &self.mean,
            &self.variance,
            &self.path_sigma,
            &self.path_c,
            &self.best_offsets,
        ];
        let sizes_ok = vectors.iter().all(|v| v.len() == n);
        let finite = vectors.iter().all(|v| v.iter().all(|x| x.is_finite()));
        let ok = sizes_ok
            && finite
            && self.variance.iter().all(|v| *v > 0.0)
            && self.sigma.is_finite()
            && self.sigma > 0.0
            && self.max_offset_deg.is_finite()
            && self.max_offset_deg > 0.0
            && self.max_offset_deg <= 30.0
            && (4..=MAX_POPULATION).contains(&self.population)
            && self.train_seeds <= MAX_TRAIN_SEEDS
            && !self.seeds.is_empty()
            && self.seeds.len() <= SELECTION_SEEDS + 1
            && self.confirm_is_consistent()
            && self.time_is_consistent()
            // 배율은 기준 시나리오에 든 쪽에서만 고른다 — 그 밖의 쪽에 배율이 적힌 상태는 손댄 것이다.
            && (self.time_pct == 100 || task.in_reference_set);
        if ok {
            Ok(())
        } else {
            Err(SimError::Model("학습 상태가 과제와 맞지 않는다".into()))
        }
    }
}

impl LearnState {
    /// 확인 세트 칸 둘이 서로 맞는가: 세트가 비면 점수도 없고, 세트가 있으면 그 세트 전체에서 잰 점수가 있다.
    ///
    /// 세트의 내용도 본다 — 확인 세트는 개수만으로 정해지므로([`confirm_seed_list`]) 다른 씨앗(검증 세트의
    /// 것, 겹친 값)이 든 상태는 손댄 것이다. 받아 주면 "확인 세트는 검증 세트와 겹치지 않는다"가 깨진다.
    fn confirm_is_consistent(&self) -> bool {
        let seeds = &self.confirm_seeds;
        if seeds.len() > MAX_CONFIRM_SEEDS || *seeds != confirm_seed_list(seeds.len()) {
            return false;
        }
        match self.best_confirm {
            None => seeds.is_empty(),
            Some(score) => {
                !seeds.is_empty()
                    && score.total == seeds.len()
                    && score.passed <= score.total
                    && score.cost.is_finite()
            }
        }
    }
}

impl LearnState {
    /// 시간 배율 칸 둘이 서로 맞는가: 배율은 허용 범위 안이고, 훑기 표는 격자보다 길지 않으며,
    /// 100 % 가 아닌 배율은 훑기 표에 (잘리지 않은 줄로) 있어야 한다 — 훑어서 고른 배율만 쓴다.
    fn time_is_consistent(&self) -> bool {
        let rows_ok = self.time_scan.iter().all(|point| {
            (TIME_PCT_MIN..=TIME_PCT_MAX).contains(&point.pct)
                && point.passed <= point.total
                && point.total <= MAX_EVAL_SEEDS
                && point.improved + point.worsened <= point.total
                && (0.0..=1.0).contains(&point.p_value)
        });
        (TIME_PCT_MIN..=TIME_PCT_MAX).contains(&self.time_pct)
            && self.time_scan.len() <= TIME_SCAN_GRID.len()
            && rows_ok
            && (self.time_pct == 100
                || self
                    .time_scan
                    .iter()
                    .any(|point| point.pct == self.time_pct && !point.clamped))
    }
}

/// 결정적 난수(splitmix64) — 표준 정규 표본.
struct Gauss(u64);

impl Gauss {
    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }

    fn uniform(&mut self) -> f64 {
        ((self.next_u64() >> 11) as f64 + 0.5) / (1u64 << 53) as f64
    }

    fn normal(&mut self) -> f64 {
        let (u, v) = (self.uniform(), self.uniform());
        (-2.0 * u.ln()).sqrt() * (2.0 * std::f64::consts::PI * v).cos()
    }
}

/// 학습을 시작한다: 기준 동작을 평가해 출발점으로 삼는다.
///
/// `config.confirm_seeds` 가 0 이 아니면 기준 동작을 확인 세트에서도 재어 둔다 — 그 점수는
/// [`LearnState::best_confirm`] 으로 읽는다.
///
/// `config.time` 이 `page` 면 쪽 배율을 훑어 고른다([`LearnState::time_pct`], [`LearnState::time_scan`]).
/// 돌려주는 평가와 `baseline_cost` 는 언제나 **원본 시간**의 것이고, 배율을 바꿨으면 `best_cost` 의 출발값은
/// 배율을 넣은 동작(보정 0)의 선별 세트 비용이다 — 배율은 훑기 세트로 골랐으므로 출발값이
/// `baseline_cost` 보다 클 수도 있다. 확인 세트의 기준 점수도 배율을 넣은 동작에서 잰다.
pub fn learn_start(
    model: &Path,
    motion_bin: &[u8],
    config: &LearnConfig,
) -> Result<(LearnState, Task, Evaluation), SimError> {
    let usable = config.max_offset_deg.is_finite()
        && config.max_offset_deg > 0.0
        && config.max_offset_deg <= 30.0
        && config.sigma_deg.is_finite()
        && config.sigma_deg > 0.0
        && config.sigma_deg <= config.max_offset_deg
        && (4..=MAX_POPULATION).contains(&config.population)
        && config.train_seeds <= MAX_TRAIN_SEEDS;
    config.randomization.validate()?;
    if !usable {
        return Err(SimError::Model(format!(
            "학습 설정을 쓸 수 없다: 보정 한계 0~30°, 탐색 폭은 한계 이하, 후보 4~{MAX_POPULATION}개, 흔든 모델 {MAX_TRAIN_SEEDS}개 이하"
        )));
    }
    if config.confirm_seeds > MAX_CONFIRM_SEEDS {
        return Err(SimError::Model(format!(
            "확인 세트는 {MAX_CONFIRM_SEEDS}벌 이하로 준다: {}",
            config.confirm_seeds
        )));
    }
    config.time.validate()?;
    let task = Task::for_official_page(motion_bin, config.page, config.group)?;
    let timed = config.time.mode == TimeMode::Page;
    if timed {
        // 훑기는 기준 평가 뒤에 돌지만, 쓸 수 없는 쪽은 아무것도 돌리기 전에 알린다.
        check_time_scale_task(&task)?;
        time_scale_pages(motion_bin, &task)?;
    }
    let n = task.dims();
    // 선별 세트: 씨앗 0(기준 모델) + 3000번대. 학습은 세대마다 10000번대에서 새로 뽑고,
    // 검증은 5000번대를 쓴다 — 대역은 이 파일 위쪽의 `SEED_*` 표에 모여 있고 서로 겹치지 않는다.
    let mut seeds = vec![SEED_REFERENCE];
    seeds.extend(seed_list(
        SeedScheme::Sequential,
        SEED_SELECTION_FIRST,
        SELECTION_SEEDS,
    ));
    let zeros = vec![0.0; n];
    let baseline = evaluate(
        model,
        motion_bin,
        &task,
        &zeros,
        &seeds,
        &config.randomization,
    )?;
    // 시간 배율(선택): 훑기 세트에서 쪽 배율을 고른다. 고르면 그 뒤의 모든 평가가 배율을 넣은 파일에서 돈다.
    let (time_pct, time_scan) = if timed {
        scan_page_scale(
            model,
            motion_bin,
            &task,
            &config.randomization,
            &config.time,
        )?
    } else {
        (100, Vec::new())
    };
    let scaled = if time_pct == 100 {
        None
    } else {
        Some(apply_time_scale(motion_bin, &task, time_pct)?.bin)
    };
    let best_cost = match &scaled {
        None => baseline.cost,
        Some(bin) => evaluate(model, bin, &task, &zeros, &seeds, &config.randomization)?.cost,
    };
    let played = scaled.as_deref().unwrap_or(motion_bin);
    // 확인 세트(선택): 번호 영역 4000 을 흩은 씨앗. 출발점(보정 0)의 점수가 첫 "지금 최고"다.
    let confirm_seeds = confirm_seed_list(config.confirm_seeds);
    let best_confirm = if confirm_seeds.is_empty() {
        None
    } else {
        Some(confirm(
            model,
            played,
            &task,
            &zeros,
            &confirm_seeds,
            &config.randomization,
        )?)
    };
    let state = LearnState {
        page: config.page,
        group: config.group.name().into(),
        max_offset_deg: config.max_offset_deg,
        population: config.population,
        train_seeds: config.train_seeds,
        seeds,
        perturb: factors_letters(&config.randomization.factors),
        perturb_offset_deg: config.randomization.offset_deg,
        joint_friction: config.randomization.joint_friction,
        generation: 0,
        sigma: config.sigma_deg,
        mean: zeros.clone(),
        variance: vec![1.0; n],
        path_sigma: zeros.clone(),
        path_c: zeros.clone(),
        rng: config.seed ^ SALT_SEARCH,
        best_offsets: zeros,
        best_cost,
        baseline_cost: baseline.cost,
        confirm_seeds,
        best_confirm,
        time_pct,
        time_scan,
    };
    Ok((state, task, baseline))
}

/// 한 세대를 돌린다: 후보를 뽑아 평가하고 분포를 옮긴다.
///
/// 오류로 끝났을 때 `state` 는 이미 분포가 한 세대 옮겨진 채일 수 있다(중심·확인 평가는 그 뒤에 돈다).
/// 부르는 쪽은 실패한 상태를 버리고 직전 상태에서 다시 시작한다.
pub fn learn_step(
    model: &Path,
    motion_bin: &[u8],
    state: &mut LearnState,
) -> Result<GenerationReport, SimError> {
    let task = state.task(motion_bin)?;
    state.validate(&task)?;
    let randomization = state.randomization()?;
    // 시간 배율을 골랐으면 이 세대의 모든 평가(학습·선별·확인)가 배율을 넣은 파일에서 돈다.
    let scaled = state.scaled_motions(motion_bin, &task)?;
    let motion_bin = scaled.as_deref().unwrap_or(motion_bin);
    let n = task.dims();
    let nf = n as f64;
    let lambda = state.population;
    let mu = lambda / 2;

    // 가중치와 학습률(sep-CMA-ES).
    let raw: Vec<f64> = (0..mu)
        .map(|i| (mu as f64 + 0.5).ln() - ((i + 1) as f64).ln())
        .collect();
    let total: f64 = raw.iter().sum();
    let weights: Vec<f64> = raw.iter().map(|w| w / total).collect();
    let mu_eff = 1.0 / weights.iter().map(|w| w * w).sum::<f64>();
    let c_sigma = (mu_eff + 2.0) / (nf + mu_eff + 5.0);
    let d_sigma = 1.0 + 2.0 * (((mu_eff - 1.0) / (nf + 1.0)).sqrt() - 1.0).max(0.0) + c_sigma;
    let c_c = (4.0 + mu_eff / nf) / (nf + 4.0 + 2.0 * mu_eff / nf);
    let boost = (nf + 2.0) / 3.0;
    let c_1 = (boost * 2.0 / ((nf + 1.3).powi(2) + mu_eff)).min(0.5);
    let c_mu = (boost * 2.0 * (mu_eff - 2.0 + 1.0 / mu_eff) / ((nf + 2.0).powi(2) + mu_eff))
        .clamp(0.0, 1.0 - c_1);
    let chi_n = nf.sqrt() * (1.0 - 1.0 / (4.0 * nf) + 1.0 / (21.0 * nf * nf));

    // 후보 뽑기. 한계 밖은 잘라서 평가한다.
    let mut gauss = Gauss(state.rng);
    let limit = state.max_offset_deg;
    let candidates: Vec<Vec<f64>> = (0..lambda)
        .map(|_| {
            (0..n)
                .map(|i| {
                    let x = state.mean[i] + state.sigma * state.variance[i].sqrt() * gauss.normal();
                    x.clamp(-limit, limit)
                })
                .collect()
        })
        .collect();
    state.rng = gauss.0;

    let generation = state.generation + 1;
    let evaluations = evaluate_many(
        model,
        motion_bin,
        &task,
        &candidates,
        &state.training_seeds(generation),
        &randomization,
    )?;
    let mut order: Vec<usize> = (0..lambda).collect();
    // 비용이 같으면 번호 순 — 스레드 수와 무관하게 같은 순서.
    order.sort_by(|a, b| {
        evaluations[*a]
            .cost
            .total_cmp(&evaluations[*b].cost)
            .then(a.cmp(b))
    });

    // 분포 갱신. y = (x - m) / sigma (잘린 뒤의 실제 후보 기준).
    let old_mean = state.mean.clone();
    let ys: Vec<Vec<f64>> = order[..mu]
        .iter()
        .map(|k| {
            (0..n)
                .map(|i| (candidates[*k][i] - old_mean[i]) / state.sigma)
                .collect()
        })
        .collect();
    let mut y_w = vec![0.0; n];
    for (w, y) in weights.iter().zip(&ys) {
        for i in 0..n {
            y_w[i] += w * y[i];
        }
    }
    for i in 0..n {
        state.mean[i] = (old_mean[i] + state.sigma * y_w[i]).clamp(-limit, limit);
        let z = y_w[i] / state.variance[i].sqrt();
        state.path_sigma[i] =
            (1.0 - c_sigma) * state.path_sigma[i] + (c_sigma * (2.0 - c_sigma) * mu_eff).sqrt() * z;
    }
    let ps_norm = state.path_sigma.iter().map(|v| v * v).sum::<f64>().sqrt();
    let decay = (1.0 - (1.0 - c_sigma).powi(2 * generation as i32)).sqrt();
    let h_sigma = if ps_norm / decay / chi_n < 1.4 + 2.0 / (nf + 1.0) {
        1.0
    } else {
        0.0
    };
    for i in 0..n {
        state.path_c[i] =
            (1.0 - c_c) * state.path_c[i] + h_sigma * (c_c * (2.0 - c_c) * mu_eff).sqrt() * y_w[i];
        let rank_mu: f64 = weights.iter().zip(&ys).map(|(w, y)| w * y[i] * y[i]).sum();
        let v = (1.0 - c_1 - c_mu) * state.variance[i]
            + c_1
                * (state.path_c[i] * state.path_c[i]
                    + (1.0 - h_sigma) * c_c * (2.0 - c_c) * state.variance[i])
            + c_mu * rank_mu;
        state.variance[i] = v.clamp(1e-8, 1e4);
    }
    state.sigma =
        (state.sigma * ((c_sigma / d_sigma) * (ps_norm / chi_n - 1.0)).exp()).clamp(1e-3, limit);
    state.generation = generation;

    // 학습 비용은 세대마다 모델이 달라 서로 비교할 수 없다. 옮겨 간 분포 중심을 선별 세트에서
    // 재어, 그 값이 지금까지의 최고보다 좋을 때만 바꾼다. 확인 세트가 있으면 선별을 이긴 중심을
    // 거기서 한 번 더 겨루게 한다([`decide`]). 여기서부터는 분포(중심·폭·난수)를 건드리지 않는다.
    let best = order[0];
    let center = evaluate(
        model,
        motion_bin,
        &task,
        &state.mean,
        &state.seeds,
        &randomization,
    )?;
    let (screened, _) = decide(center.cost, state.best_cost, None, None);
    let score = if screened && !state.confirm_seeds.is_empty() {
        Some(confirm(
            model,
            motion_bin,
            &task,
            &state.mean,
            &state.confirm_seeds,
            &randomization,
        )?)
    } else {
        None
    };
    let (_, improved) = decide(center.cost, state.best_cost, score, state.best_confirm);
    if improved {
        // 기각되면 선별 비용도 그대로 둔다 — 다음 중심은 여전히 지금 최고의 선별 비용을 이겨야 한다.
        state.best_cost = center.cost;
        state.best_offsets = state.mean.clone();
        if score.is_some() {
            state.best_confirm = score;
        }
    }
    let runs: usize = evaluations.iter().map(|e| e.runs.len()).sum();
    let passed: usize = evaluations.iter().map(Evaluation::passed).sum();
    Ok(GenerationReport {
        generation,
        generation_best: evaluations[best].cost,
        generation_mean: evaluations.iter().map(|e| e.cost).sum::<f64>() / lambda as f64,
        center_cost: center.cost,
        best_cost: state.best_cost,
        improved,
        sigma: state.sigma,
        pass_rate: passed as f64 / runs.max(1) as f64,
        confirm: score.map(|score| ConfirmReport {
            score,
            accepted: improved,
        }),
    })
}
