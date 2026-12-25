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
//! - 결정성: 같은 상태·같은 입력이면 결과가 같다(스레드 수와 무관).

use std::path::Path;

use serde::{Deserialize, Serialize};

use super::engine::SimError;
use super::reference::{
    official_context, run_reference_with, PerturbFactors, Perturbation, ReferenceOptions,
    ReferenceOutcome, StartPose,
};
use crate::motion::action_player::{ActionPlayer, NUM_JOINT_SLOTS};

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
    // 페이지 전체 바이트 합의 하위 8비트가 0xff 가 되도록 체크섬 칸을 맞춘다.
    page[CHECKSUM_OFFSET] = 0;
    let sum = page.iter().fold(0u8, |acc, b| acc.wrapping_add(*b));
    page[CHECKSUM_OFFSET] = 0xffu8.wrapping_sub(sum);
    Ok(out)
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
        if seed == 0 || lo >= hi {
            return Some(lo);
        }
        let u = Gauss(seed ^ 0x6A09_E667_F3BC_C908).uniform();
        Some(if lo > 0.0 {
            (lo.ln() + u * (hi.ln() - lo.ln())).exp().clamp(lo, hi)
        } else {
            lo + u * (hi - lo)
        })
    }

    fn options(&self, seed: u64) -> ReferenceOptions {
        ReferenceOptions {
            perturbation: (seed != 0).then_some(Perturbation {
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
}

/// 기준 동작에서 벗어난 정도의 벌점: 보정 제곱 평균(도²)에 0.05.
fn regularizer(offsets_deg: &[f64]) -> f64 {
    if offsets_deg.is_empty() {
        return 0.0;
    }
    0.05 * offsets_deg.iter().map(|v| v * v).sum::<f64>() / offsets_deg.len() as f64
}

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
}

/// 학습 상태. 세대 사이에 앱이 그대로 들고 있다가 돌려준다(JSON).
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
    /// 이 세대에서 최고가 바뀌었는가.
    pub improved: bool,
    /// 세대 뒤의 탐색 폭(도).
    pub sigma: f64,
    /// 이 세대 후보 중 서서 끝난 실행의 비율(0~1).
    pub pass_rate: f64,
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
            factors,
            offset_deg: self.perturb_offset_deg,
            joint_friction: self.joint_friction,
        };
        randomization.validate()?;
        Ok(randomization)
    }

    /// 선별 세트의 모델 씨앗(0 = 기준 모델 포함).
    pub fn seeds(&self) -> &[u64] {
        &self.seeds
    }

    /// `generation` 번째 세대(1부터)의 학습 모델 씨앗. 기준 모델 + 그 세대만의 흔든 모델.
    fn training_seeds(&self, generation: u32) -> Vec<u64> {
        let mut seeds = vec![0u64];
        seeds
            .extend((0..self.train_seeds as u64).map(|k| 10_000 + u64::from(generation) * 100 + k));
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
            && self.seeds.len() <= SELECTION_SEEDS + 1;
        if ok {
            Ok(())
        } else {
            Err(SimError::Model("학습 상태가 과제와 맞지 않는다".into()))
        }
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
    let task = Task::for_official_page(motion_bin, config.page, config.group)?;
    let n = task.dims();
    // 선별 세트: 씨앗 0(기준 모델) + 3000번대. 학습은 세대마다 10000번대에서 새로 뽑고,
    // 검증은 앱이 5000번대를 쓴다 — 세 대역이 겹치지 않는다.
    let mut seeds = vec![0u64];
    seeds.extend((0..SELECTION_SEEDS as u64).map(|k| 3000 + k));
    let zeros = vec![0.0; n];
    let baseline = evaluate(
        model,
        motion_bin,
        &task,
        &zeros,
        &seeds,
        &config.randomization,
    )?;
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
        rng: config.seed ^ 0xD1B5_4A32_D192_ED03,
        best_offsets: zeros,
        best_cost: baseline.cost,
        baseline_cost: baseline.cost,
    };
    Ok((state, task, baseline))
}

/// 한 세대를 돌린다: 후보를 뽑아 평가하고 분포를 옮긴다.
pub fn learn_step(
    model: &Path,
    motion_bin: &[u8],
    state: &mut LearnState,
) -> Result<GenerationReport, SimError> {
    let task = state.task(motion_bin)?;
    state.validate(&task)?;
    let randomization = state.randomization()?;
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
    // 재어, 그 값이 지금까지의 최고보다 좋을 때만 바꾼다.
    let best = order[0];
    let center = evaluate(
        model,
        motion_bin,
        &task,
        &state.mean,
        &state.seeds,
        &randomization,
    )?;
    let improved = center.cost < state.best_cost;
    if improved {
        state.best_cost = center.cost;
        state.best_offsets = state.mean.clone();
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
    })
}
