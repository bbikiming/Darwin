//! 자기충돌 훑기(진단). 물리를 굴리지 않고, 동작의 틱마다 목표 자세를 그대로 넣어
//! 몸 부위 쌍 사이의 가장 가까운 거리를 잰다. `scripts/sim/motiontest.c --scan` 과 같은 계산이다.
//!
//! 쓰임: 충돌 껍질(메시의 볼록 껍질)이 실제보다 부풀어 "공식 동작인데도 겹치는" 쌍을 찾아
//! 모델에서 그 쌍의 충돌을 끌지 정하는 근거로 쓴다. 음수 거리는 겹침이다.

use std::collections::BTreeMap;
use std::path::Path;

use super::engine::{Engine, SimError};
use crate::motion::action_player::{raw_to_rad, ActionPlayer, NUM_JOINT_SLOTS};

/// 형상마다 주는 접촉 여유(m). MuJoCo 는 두 형상의 여유를 더하므로, 3 cm 보다 먼 쌍은 결과에 나오지 않는다.
pub const SCAN_MARGIN: f64 = 0.015;

/// 몸 부위 한 쌍의 가장 가까웠던 순간.
#[derive(Debug, Clone, PartialEq)]
pub struct PairDistance {
    /// 부위 이름(모델의 body 이름). 몸체 번호가 작은 쪽이 먼저다.
    pub first: String,
    /// 다른 부위 이름.
    pub second: String,
    /// 가장 가까웠던 거리(m). 음수면 그만큼 겹쳤다.
    pub min_distance: f64,
    /// 그 순간 재생하던 쪽. 재생 전의 기본 자세면 0.
    pub page: usize,
}

/// `pages` 를 차례로 재생하며 틱마다의 목표 자세에서 부위 쌍별 최소 거리를 잰다.
/// 결과는 몸체 번호 순이고, 여유([`SCAN_MARGIN`]의 두 배) 안으로 들어온 적이 있는 쌍만 들어 있다.
pub fn scan_self_collision(
    model: &Path,
    motion_bin: &[u8],
    pages: &[usize],
) -> Result<Vec<PairDistance>, SimError> {
    let mut engine = Engine::load(model)?;
    if engine.actuator_count() != NUM_JOINT_SLOTS - 1 {
        return Err(SimError::Model(format!(
            "액추에이터가 {}개여야 하는데 {}개다",
            NUM_JOINT_SLOTS - 1,
            engine.actuator_count()
        )));
    }
    if !engine.has_free_root() {
        return Err(SimError::Model("뿌리 몸체에 자유 관절이 없다".into()));
    }
    engine.enable_self_collision_scan(SCAN_MARGIN);
    let joints: Vec<(usize, f64, f64)> = (0..engine.actuator_count())
        .map(|act| {
            let adr = engine.actuator_qpos_index(act).ok_or_else(|| {
                SimError::Model(format!("액추에이터 {act} 가 관절을 움직이지 않는다"))
            })?;
            let (lo, hi) = engine.actuator_ctrl_range(act);
            Ok((adr, lo, hi))
        })
        .collect::<Result<_, SimError>>()?;

    let mut player = ActionPlayer::new(motion_bin)
        .ok_or_else(|| SimError::Motion("모션 파일 크기가 512 의 배수가 아니다".into()))?;
    let mut closest: BTreeMap<(usize, usize), (f64, usize)> = BTreeMap::new();
    let mut measure = |engine: &mut Engine, values: &[u16; NUM_JOINT_SLOTS], page: usize| {
        engine.reset()?;
        let qpos = engine.qpos_mut();
        qpos[2] = 1.0; // 바닥에서 띄운다.
        for (act, (adr, lo, hi)) in joints.iter().enumerate() {
            qpos[*adr] = raw_to_rad(values[act + 1]).clamp(*lo, *hi);
        }
        engine.forward()?;
        for (a, b, dist) in engine.contacts() {
            if a == 0 || b == 0 {
                continue;
            }
            let key = (a.min(b), a.max(b));
            let entry = closest.entry(key).or_insert((f64::INFINITY, page));
            if dist < entry.0 {
                *entry = (dist, page);
            }
        }
        Ok::<(), SimError>(())
    };

    measure(&mut engine, &player.values, 0)?;
    for &page in pages {
        if !player.start(page) {
            return Err(SimError::Motion(format!("쪽 {page} 는 재생할 수 없다")));
        }
        let mut guard = 0;
        while player.is_playing() {
            guard += 1;
            if guard > 20_000 {
                return Err(SimError::Motion(format!("쪽 {page} 가 끝나지 않는다")));
            }
            player.process();
            measure(&mut engine, &player.values, page)?;
        }
    }
    Ok(closest
        .into_iter()
        .map(|((a, b), (min_distance, page))| PairDistance {
            first: engine.body_name(a).unwrap_or_else(|| format!("body{a}")),
            second: engine.body_name(b).unwrap_or_else(|| format!("body{b}")),
            min_distance,
            page,
        })
        .collect())
}
