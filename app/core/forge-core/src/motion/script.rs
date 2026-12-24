//! 마크다운 동작 대본 → 다윈 모션 쪽.
//!
//! 사람이나 언어 모델(Claude·GPT)이 영상·자세를 보고 적은 대본을 로봇의 키프레임으로 바꾼다.
//! 형식은 `docs/design/motion-script-format.md` 에 있고, 요약하면 이렇다:
//!
//! ```markdown
//! # 양팔 만세
//!
//! ## 1.0초
//! - 오른팔 앞으로: 170
//! - 왼팔 앞으로: 170
//!
//! ## 2.5초
//! - 선 자세로
//! ```
//!
//! - `# 제목` 이 동작 이름이다(없어도 된다).
//! - `## <시각>초` 가 키프레임 하나다. 시각은 동작 시작부터의 초이고 뒤로 갈수록 커야 한다.
//! - `- <관절>: <도>` 는 그 시각의 관절 각도다. **선 자세(공식 `init` 쪽)에서 얼마나 움직였는가**를
//!   도로 적는다. 0 이 선 자세다. 적지 않은 관절은 직전 값을 지킨다.
//! - `- 선 자세로` 는 모든 관절을 0 으로 되돌린다.
//!
//! 양(+)의 방향은 관절마다 [`JOINTS`] 에 적혀 있다(예: "오른팔 앞으로" 의 + 는 팔이 앞·위로).
//! 좌우 관절은 서보가 거울상으로 달려 있어 원시값 부호가 반대인데, 대본에서는 좌우가 같은 뜻이
//! 되도록 여기서 부호를 맞춘다. 부호 표는 물리 모델로 확인한다(`tests/sim_script.rs`).
//!
//! 변환은 값을 조용히 바꾸지 않는다: 가동 범위를 넘겨 자른 값, 서보가 따라가기 어려운 속도,
//! 길어서 나눈 구간은 전부 [`Report::warnings`] 에 남긴다.

use serde::Serialize;

use super::action_player::MAX_STEPS;
use super::bin4096::{FILE_SIZE_BYTES, PAGE_SIZE_BYTES};
use crate::joint::{JointId, JointLimits};
use crate::synth::library::{
    set_action_checksum, HEADER_OFFSET_ACCEL, HEADER_OFFSET_EXIT, HEADER_OFFSET_NEXT,
    HEADER_OFFSET_REPEAT, HEADER_OFFSET_SCHEDULE, HEADER_OFFSET_SLOPE, HEADER_OFFSET_SPEED,
    HEADER_OFFSET_STEPNUM, HEADER_SIZE, STEP_SIZE, TIME_BASE_SCHEDULE,
};

/// 원시값 눈금: 한 바퀴가 4096.
const RAW_PER_DEG: f64 = 4096.0 / 360.0;
/// 재생기의 한 틱(초).
const TICK_SECONDS: f64 = 0.008;
/// 스텝 하나의 이동 시간 상한(틱). 시간 바이트가 255 까지라 2.04초다.
const MAX_STEP_TICKS: u32 = 250;
/// 대본의 길이 상한(초). 쪽 26개 × 스텝 7개 × 2초 — 이보다 길면 어차피 담기지 않는다.
/// 읽는 단계에서 막아, 터무니없는 시각(`## 1e10초`)이 스텝을 수천만 개 만들지 못하게 한다.
pub const MAX_SECONDS: f64 = 364.0;
/// 키프레임 사이의 최소 간격(초). 이보다 짧으면 서보가 움직일 틈이 없다.
pub const MIN_GAP_SECONDS: f64 = 0.1;
/// 이 속도(도/초)를 넘는 구간은 경고한다. MX-28 의 무부하 속도가 약 330도/초다.
pub const SPEED_WARN_DPS: f64 = 250.0;
/// 대본 하나의 키프레임 상한.
pub const MAX_KEYFRAMES: usize = 120;
/// 대본 글자 수 상한(바이트).
pub const MAX_TEXT_BYTES: usize = 64 * 1024;
/// 변환한 쪽을 넣는 첫 자리. 공식 파일에서 재생에 쓰이지 않는 구간이다.
pub const FIRST_SLOT: usize = 100;
/// 쓸 수 있는 자리 수.
pub const SLOT_COUNT: usize = 26;
/// "이 관절은 그대로 둔다" 표시.
const INVALID_BIT: u16 = 0x4000;
/// 공식 쪽들이 쓰는 기본 slope.
const DEFAULT_SLOPE: u8 = 0x55;

/// 선 자세: 공식 `init`(1번 쪽)의 마지막 스텝. 인덱스 0 이 ID 1.
pub const BASE_POSE: [u16; 20] = [
    1480, 2610, 1747, 2343, 2147, 1944, 2047, 2047, 2047, 2047, 2013, 2080, 2047, 2047, 2063, 2030,
    2047, 2047, 2047, 2170,
];

/// 대본에서 쓰는 관절 하나.
#[derive(Debug, Clone, Copy, Serialize)]
pub struct ScriptJoint {
    /// 서보 ID(1~20).
    pub id: u8,
    /// 영문 이름.
    pub key: &'static str,
    /// 한글 이름.
    pub korean: &'static str,
    /// 대본의 + 가 원시값의 어느 쪽인가(+1 / −1).
    pub sign: i8,
    /// + 방향의 뜻.
    pub plus: &'static str,
}

/// 관절 20개. 순서는 서보 ID.
pub const JOINTS: [ScriptJoint; 20] = [
    joint(
        1,
        "r_arm_forward",
        "오른팔 앞으로",
        1,
        "팔이 앞·위로 (90 = 앞으로 수평, 180 = 머리 위)",
    ),
    joint(
        2,
        "l_arm_forward",
        "왼팔 앞으로",
        -1,
        "팔이 앞·위로 (90 = 앞으로 수평, 180 = 머리 위)",
    ),
    joint(
        3,
        "r_arm_out",
        "오른팔 옆으로",
        1,
        "팔이 몸에서 바깥으로 벌어짐",
    ),
    joint(
        4,
        "l_arm_out",
        "왼팔 옆으로",
        -1,
        "팔이 몸에서 바깥으로 벌어짐",
    ),
    joint(5, "r_elbow", "오른 팔꿈치", 1, "팔꿈치를 굽힘"),
    joint(6, "l_elbow", "왼 팔꿈치", -1, "팔꿈치를 굽힘"),
    joint(
        7,
        "r_leg_turn",
        "오른 다리 돌리기",
        1,
        "발끝이 바깥쪽을 향함",
    ),
    joint(
        8,
        "l_leg_turn",
        "왼 다리 돌리기",
        -1,
        "발끝이 바깥쪽을 향함",
    ),
    joint(
        9,
        "r_leg_out",
        "오른 다리 옆으로",
        1,
        "다리가 바깥으로 벌어짐",
    ),
    joint(
        10,
        "l_leg_out",
        "왼 다리 옆으로",
        -1,
        "다리가 바깥으로 벌어짐",
    ),
    joint(
        11,
        "r_leg_forward",
        "오른 다리 앞으로",
        -1,
        "허벅지가 앞으로 올라감",
    ),
    joint(
        12,
        "l_leg_forward",
        "왼 다리 앞으로",
        1,
        "허벅지가 앞으로 올라감",
    ),
    joint(13, "r_knee", "오른 무릎", 1, "무릎을 굽힘"),
    joint(14, "l_knee", "왼 무릎", -1, "무릎을 굽힘"),
    joint(15, "r_ankle_up", "오른 발목 위로", 1, "발끝이 올라감"),
    joint(16, "l_ankle_up", "왼 발목 위로", -1, "발끝이 올라감"),
    joint(
        17,
        "r_ankle_tilt",
        "오른 발목 기울이기",
        1,
        "발 안쪽 날이 들림",
    ),
    joint(
        18,
        "l_ankle_tilt",
        "왼 발목 기울이기",
        -1,
        "발 안쪽 날이 들림",
    ),
    joint(19, "head_turn", "고개 돌리기", 1, "왼쪽을 봄"),
    joint(20, "head_up", "고개 들기", 1, "위를 봄"),
];

const fn joint(
    id: u8,
    key: &'static str,
    korean: &'static str,
    sign: i8,
    plus: &'static str,
) -> ScriptJoint {
    ScriptJoint {
        id,
        key,
        korean,
        sign,
        plus,
    }
}

/// 대본을 읽거나 바꾸다가 난 문제. 사용자에게 그대로 보여 줄 문장이다.
#[derive(Debug, Clone, PartialEq, thiserror::Error)]
pub enum ScriptError {
    /// 대본의 특정 줄이 잘못됐다.
    #[error("{line}번째 줄: {message}")]
    Line {
        /// 1부터 세는 줄 번호.
        line: usize,
        /// 무엇이 문제인가.
        message: String,
    },
    /// 대본 전체의 문제.
    #[error("{0}")]
    Script(String),
}

fn line_error(line: usize, message: impl Into<String>) -> ScriptError {
    ScriptError::Line {
        line,
        message: message.into(),
    }
}

/// 키프레임 하나: 그 시각에 값을 준 관절만 `Some`.
#[derive(Debug, Clone, PartialEq)]
pub struct Keyframe {
    /// 동작 시작부터의 시각(초).
    pub time: f64,
    /// 관절별 각도(도, 선 자세 기준). 인덱스 0 이 ID 1.
    pub degrees: [Option<f64>; 20],
}

/// 읽어 들인 대본.
#[derive(Debug, Clone, PartialEq)]
pub struct Script {
    /// 동작 이름.
    pub name: String,
    /// 시각 순서의 키프레임.
    pub keyframes: Vec<Keyframe>,
}

/// 이름 비교용: 공백·밑줄·하이픈을 빼고 소문자로.
fn normalize(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_whitespace() && *c != '_' && *c != '-' && *c != '*' && *c != '`')
        .flat_map(char::to_lowercase)
        .collect()
}

fn find_joint(name: &str) -> Option<usize> {
    let wanted = normalize(name);
    JOINTS
        .iter()
        .position(|j| normalize(j.key) == wanted || normalize(j.korean) == wanted)
}

/// `## 1.5초`, `## 1.5 s`, `## 1.5` 에서 시각을 읽는다. 키프레임 제목이 아니면 `None`.
fn parse_time_heading(rest: &str) -> Option<f64> {
    let text = rest.trim();
    let text = ["초", "sec", "s"]
        .iter()
        .find_map(|unit| text.strip_suffix(unit))
        .unwrap_or(text)
        .trim();
    let text = text.strip_prefix("t=").unwrap_or(text).trim();
    text.parse::<f64>().ok().filter(|t| t.is_finite())
}

/// 각도 값: `90`, `+90`, `-12.5`, `90°`, `90도`, `90 deg`.
fn parse_degrees(text: &str) -> Option<f64> {
    let text = text.trim();
    let text = ["°", "도", "degrees", "deg"]
        .iter()
        .find_map(|unit| text.strip_suffix(unit))
        .unwrap_or(text)
        .trim();
    text.parse::<f64>().ok().filter(|v| v.is_finite())
}

impl Script {
    /// 마크다운 대본을 읽는다. 키프레임 밖의 글(설명·메모)은 무시한다.
    pub fn parse(text: &str) -> Result<Self, ScriptError> {
        if text.len() > MAX_TEXT_BYTES {
            return Err(ScriptError::Script(format!(
                "대본이 너무 길다({} 바이트, 상한 {MAX_TEXT_BYTES})",
                text.len()
            )));
        }
        let mut name = String::new();
        let mut keyframes: Vec<Keyframe> = Vec::new();
        let mut in_code = false;
        for (index, raw_line) in text.lines().enumerate() {
            let number = index + 1;
            let line = raw_line.trim();
            if line.starts_with("```") {
                in_code = !in_code;
                continue;
            }
            if line.starts_with("##") {
                // `### 2초`, `##2초` 도 키프레임 제목으로 읽는다 — 못 읽고 앞 키프레임에 섞이는 것보다 낫다.
                let rest = line.trim_start_matches('#').trim();
                let Some(time) = parse_time_heading(rest) else {
                    // 시각처럼 시작하는데 못 읽은 제목(`## 0.5초 (팔 들기)`, `## 1,5초`)이나 키프레임 뒤의
                    // 소제목은 거부한다. 조용히 건너뛰면 그 아래 값이 사라지거나 앞 키프레임에 섞인다.
                    let time_like = rest
                        .starts_with(|c: char| c.is_ascii_digit() || ".-+".contains(c))
                        || rest.starts_with("t=");
                    if time_like || !keyframes.is_empty() {
                        return Err(line_error(
                            number,
                            format!(
                                "키프레임 제목은 `## 1.5초` 처럼 시각만 적는다(설명은 다음 줄에): {rest}"
                            ),
                        ));
                    }
                    continue;
                };
                if !(0.0..=MAX_SECONDS).contains(&time) {
                    return Err(line_error(
                        number,
                        format!("시각은 0~{MAX_SECONDS}초 안이어야 한다: {time}"),
                    ));
                }
                let previous = keyframes.last().map_or(0.0, |k| k.time);
                if time < previous + MIN_GAP_SECONDS - 1e-9 {
                    return Err(line_error(
                        number,
                        format!(
                            "시각 {time}초는 앞({previous}초)보다 {MIN_GAP_SECONDS}초 이상 뒤여야 한다"
                        ),
                    ));
                }
                if keyframes.len() == MAX_KEYFRAMES {
                    return Err(line_error(
                        number,
                        format!("키프레임은 {MAX_KEYFRAMES}개까지다"),
                    ));
                }
                keyframes.push(Keyframe {
                    time,
                    degrees: [None; 20],
                });
                continue;
            }
            if let Some(rest) = line.strip_prefix("# ") {
                if name.is_empty() {
                    let title = rest.trim();
                    let title = ["동작:", "동작 :", "Motion:", "motion:"]
                        .iter()
                        .find_map(|p| title.strip_prefix(p))
                        .unwrap_or(title)
                        .trim();
                    name = title.chars().take(60).collect();
                }
                continue;
            }
            let Some(current) = keyframes.last_mut() else {
                continue; // 첫 키프레임 앞의 글은 설명으로 본다
            };
            // 목록 기호는 `-`, `*`, `+`, `•`, `1.` 을 받는다. 기호가 없어도 `관절: 값` 꼴이면 값으로 읽는다 —
            // 언어 모델이 기호를 바꿔 써도 조용히 빠지지 않게.
            let bulleted = line.strip_prefix(['-', '*', '+', '•']).or_else(|| {
                let digits = line.trim_start_matches(|c: char| c.is_ascii_digit());
                (digits.len() < line.len())
                    .then(|| digits.strip_prefix(['.', ')']))
                    .flatten()
            });
            let item = match bulleted {
                Some(item) => item.trim(),
                None => {
                    let names_joint = line
                        .split_once(':')
                        .or_else(|| line.split_once('='))
                        .is_some_and(|(left, _)| find_joint(left).is_some());
                    if !names_joint {
                        continue; // 키프레임 아래의 설명 글
                    }
                    line
                }
            };
            if item.is_empty() {
                continue;
            }
            let plain = normalize(item);
            if ["선자세로", "선자세", "stand", "reset"].contains(&plain.as_str()) {
                current.degrees = [Some(0.0); 20];
                continue;
            }
            let Some((joint_name, value)) = item.split_once(':').or_else(|| item.split_once('='))
            else {
                return Err(line_error(
                    number,
                    format!("`- 관절: 각도` 꼴이어야 한다: {item}"),
                ));
            };
            let Some(degrees) = parse_degrees(value) else {
                return Err(line_error(
                    number,
                    format!("각도를 숫자로 읽지 못했다: {}", value.trim()),
                ));
            };
            let Some(joint) = find_joint(joint_name) else {
                return Err(line_error(
                    number,
                    format!(
                        "모르는 관절 이름이다: {}. 쓸 수 있는 이름: {}",
                        joint_name.trim(),
                        JOINTS.map(|j| j.korean).join(", ")
                    ),
                ));
            };
            if !(-360.0..=360.0).contains(&degrees) {
                return Err(line_error(
                    number,
                    format!("각도는 −360~360 도 안이어야 한다: {degrees}"),
                ));
            }
            current.degrees[joint] = Some(degrees);
        }
        if keyframes.is_empty() {
            return Err(ScriptError::Script(
                "키프레임이 없다. `## 1.0초` 같은 제목 아래에 `- 관절: 각도` 를 적는다".into(),
            ));
        }
        if name.is_empty() {
            name = "이름 없는 동작".into();
        }
        Ok(Self { name, keyframes })
    }
}

/// 변환 결과의 요약. 화면에 그대로 보여 준다.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Report {
    /// 동작 이름.
    pub name: String,
    /// 대본의 키프레임 수.
    pub keyframes: usize,
    /// 만들어진 스텝 수(긴 구간은 나뉜다).
    pub steps: usize,
    /// 만들어진 쪽 수.
    pub pages: usize,
    /// 동작 길이(초).
    pub seconds: f64,
    /// 가장 빠른 관절 속도(도/초).
    pub peak_speed_dps: f64,
    /// 대본에서 한 번이라도 값을 준 관절의 ID.
    pub joints: Vec<u8>,
    /// 값을 바꿨거나 주의할 점.
    pub warnings: Vec<String>,
}

/// 변환된 동작: 이어 재생되는 쪽들과 요약.
#[derive(Debug, Clone, PartialEq)]
pub struct Compiled {
    /// 512바이트 쪽들. 앞 쪽의 `next` 가 다음 쪽을 가리키도록 [`Compiled::install`] 이 채운다.
    pub pages: Vec<[u8; PAGE_SIZE_BYTES]>,
    /// 요약.
    pub report: Report,
}

struct Step {
    raw: [u16; 20],
    ticks: u8,
}

impl Script {
    /// 로봇의 쪽으로 바꾼다.
    pub fn compile(&self) -> Result<Compiled, ScriptError> {
        let mut warnings = Vec::new();
        let mut degrees = [0.0_f64; 20];
        let mut raw = BASE_POSE;
        let mut used = [false; 20];
        let mut steps: Vec<Step> = Vec::new();
        let mut previous_time = 0.0;
        let mut peak_speed = 0.0_f64;

        for keyframe in &self.keyframes {
            for (index, value) in keyframe.degrees.iter().enumerate() {
                if let Some(value) = value {
                    degrees[index] = *value;
                    if *value != 0.0 {
                        used[index] = true;
                    }
                }
            }
            let mut target = [0u16; 20];
            for index in 0..20 {
                let spec = &JOINTS[index];
                let wanted = f64::from(BASE_POSE[index])
                    + f64::from(spec.sign) * degrees[index] * RAW_PER_DEG;
                let limits = JointLimits::for_joint(JointId::ALL[index]);
                let clamped = wanted
                    .round()
                    .clamp(
                        f64::from(limits.position_min),
                        f64::from(limits.position_max),
                    )
                    .clamp(0.0, 4095.0);
                if (clamped - wanted).abs() > 1.0 {
                    let reached = (clamped - f64::from(BASE_POSE[index])) / RAW_PER_DEG
                        * f64::from(spec.sign);
                    warnings.push(format!(
                        "{}초 · {}: {:.0}° 는 가동 범위 밖이라 {:.0}° 로 줄였다",
                        keyframe.time, spec.korean, degrees[index], reached
                    ));
                }
                target[index] = clamped as u16;
            }

            let gap = keyframe.time - previous_time;
            for index in 0..20 {
                let moved = (f64::from(target[index]) - f64::from(raw[index])).abs() / RAW_PER_DEG;
                let speed = moved / gap;
                peak_speed = peak_speed.max(speed);
                if speed > SPEED_WARN_DPS {
                    warnings.push(format!(
                        "{}초 · {}: {:.0}°/초 로 움직여야 한다 — 서보가 못 따라갈 수 있다 \
                         ({:.1}초 이상 주면 된다)",
                        keyframe.time,
                        JOINTS[index].korean,
                        speed,
                        moved / SPEED_WARN_DPS
                    ));
                }
            }

            // 시간 바이트 하나에 담기지 않는 긴 구간은 같은 길이로 나눠 직선으로 잇는다.
            // 구간마다 따로 반올림하면 오차가 쌓인다 — 시작부터의 틱 수를 반올림해 그 차를 쓴다.
            let tick_at = |seconds: f64| (seconds / TICK_SECONDS).round() as u32;
            let total_ticks = tick_at(keyframe.time)
                .saturating_sub(tick_at(previous_time))
                .max(1);
            let pieces = total_ticks.div_ceil(MAX_STEP_TICKS);
            for piece in 1..=pieces {
                let fraction = f64::from(piece) / f64::from(pieces);
                let mut step_raw = [0u16; 20];
                for index in 0..20 {
                    let from = f64::from(raw[index]);
                    step_raw[index] =
                        (from + (f64::from(target[index]) - from) * fraction).round() as u16;
                }
                let done = total_ticks * (piece - 1) / pieces;
                let until = total_ticks * piece / pieces;
                steps.push(Step {
                    raw: step_raw,
                    ticks: (until - done).clamp(1, 255) as u8,
                });
            }
            raw = target;
            previous_time = keyframe.time;
        }

        let page_count = steps.len().div_ceil(MAX_STEPS);
        if page_count > SLOT_COUNT {
            return Err(ScriptError::Script(format!(
                "동작이 너무 길다: 스텝 {}개는 쪽 {page_count}개가 필요한데 {SLOT_COUNT}개까지다",
                steps.len()
            )));
        }
        if raw != BASE_POSE {
            warnings.push(
                "마지막 키프레임이 선 자세가 아니다. 끝에 `- 선 자세로` 를 넣으면 서서 끝난다"
                    .into(),
            );
        }

        let pages = steps
            .chunks(MAX_STEPS)
            .enumerate()
            .map(|(index, chunk)| encode_page(index, chunk))
            .collect();
        Ok(Compiled {
            pages,
            report: Report {
                name: self.name.clone(),
                keyframes: self.keyframes.len(),
                steps: steps.len(),
                pages: page_count,
                seconds: previous_time,
                peak_speed_dps: peak_speed,
                joints: (0..20).filter(|i| used[*i]).map(|i| JOINTS[i].id).collect(),
                warnings,
            },
        })
    }
}

fn encode_page(index: usize, steps: &[Step]) -> [u8; PAGE_SIZE_BYTES] {
    let mut page = [0u8; PAGE_SIZE_BYTES];
    let name = format!("script{index:02}");
    page[..name.len()].copy_from_slice(name.as_bytes());
    page[HEADER_OFFSET_REPEAT] = 1;
    page[HEADER_OFFSET_SCHEDULE] = TIME_BASE_SCHEDULE;
    page[HEADER_OFFSET_STEPNUM] = steps.len() as u8;
    page[HEADER_OFFSET_SPEED] = 32;
    page[HEADER_OFFSET_ACCEL] = 32;
    page[HEADER_OFFSET_NEXT] = 0;
    page[HEADER_OFFSET_EXIT] = 0;
    for slope in &mut page[HEADER_OFFSET_SLOPE..HEADER_OFFSET_SLOPE + 31] {
        *slope = DEFAULT_SLOPE;
    }
    for (s, step) in steps.iter().enumerate() {
        let base = HEADER_SIZE + s * STEP_SIZE;
        for slot in 0..31 {
            let value = if (1..=20).contains(&slot) {
                step.raw[slot - 1]
            } else {
                INVALID_BIT
            };
            page[base + 2 * slot..base + 2 * slot + 2].copy_from_slice(&value.to_le_bytes());
        }
        page[base + 62] = 0;
        page[base + 63] = step.ticks;
    }
    set_action_checksum(&mut page);
    page
}

impl Compiled {
    /// 모션 파일의 사본에 쪽들을 넣고, 첫 쪽의 번호를 돌려준다. 원본은 건드리지 않는다.
    pub fn install(&self, bin: &[u8]) -> Result<(Vec<u8>, usize), ScriptError> {
        if bin.len() != FILE_SIZE_BYTES {
            return Err(ScriptError::Script(format!(
                "모션 파일 크기가 {} 바이트다({FILE_SIZE_BYTES} 이어야 한다)",
                bin.len()
            )));
        }
        if self.pages.is_empty() || self.pages.len() > SLOT_COUNT {
            return Err(ScriptError::Script("넣을 쪽 수가 맞지 않다".into()));
        }
        let mut out = bin.to_vec();
        for (index, page) in self.pages.iter().enumerate() {
            let slot = FIRST_SLOT + index;
            let mut page = *page;
            page[HEADER_OFFSET_NEXT] = if index + 1 < self.pages.len() {
                (slot + 1) as u8
            } else {
                0
            };
            set_action_checksum(&mut page);
            out[slot * PAGE_SIZE_BYTES..(slot + 1) * PAGE_SIZE_BYTES].copy_from_slice(&page);
        }
        Ok((out, FIRST_SLOT))
    }
}

/// 언어 모델에게 줄 안내문: 형식과 관절 표. 앱의 "양식 복사" 가 이것을 클립보드에 넣는다.
pub fn prompt_template() -> String {
    let mut text = String::from(
        "아래 형식으로 휴머노이드 로봇(다윈 OP2, 키 45 cm, 관절 20개)의 동작 대본을 써 주세요.\n\
         영상이나 자세 설명을 보고, 시간 순서로 키프레임을 적습니다.\n\n\
         규칙\n\
         - 첫 줄은 `# 동작 이름`.\n\
         - 키프레임마다 `## <동작 시작부터의 초>초` 제목을 쓰고, 그 아래에 `- 관절 이름: 각도` 를 적습니다.\n\
         - 각도는 도 단위이고, **똑바로 선 자세에서 얼마나 움직였는지**입니다. 0 이 선 자세입니다.\n\
         - 적지 않은 관절은 직전 값을 그대로 지킵니다.\n\
         - 키프레임 간격은 0.1초 이상. 큰 동작은 0.5초 이상 주세요(관절 속도 250도/초 이하).\n\
         - 마지막 키프레임은 `- 선 자세로` 한 줄로 끝내세요.\n\
         - 허리·손목·손가락 관절은 없습니다. 점프·달리기처럼 두 발이 뜨는 동작은 쓰지 마세요.\n\
         - 표에 없는 관절 이름을 만들지 마세요. 설명은 키프레임 밖에 자유롭게 써도 됩니다.\n\n\
         관절 이름과 + 방향\n\n\
         | 관절 이름 | + 방향 |\n|---|---|\n",
    );
    for joint in &JOINTS {
        text.push_str(&format!("| {} | {} |\n", joint.korean, joint.plus));
    }
    text.push_str(
        "\n예시\n\n\
         ```markdown\n\
         # 오른손 인사\n\n\
         ## 0.8초\n\
         - 오른팔 앞으로: 150\n\
         - 오른 팔꿈치: 40\n\n\
         ## 1.2초\n\
         - 오른팔 옆으로: 30\n\n\
         ## 1.6초\n\
         - 오른팔 옆으로: 0\n\n\
         ## 2.0초\n\
         - 오른팔 옆으로: 30\n\n\
         ## 3.0초\n\
         - 선 자세로\n\
         ```\n",
    );
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::motion::action_player::ActionPage;

    const WAVE: &str = "# 동작: 오른손 인사\n\n설명은 무시된다.\n- 이 목록도 무시\n\n## 0.8초\n- 오른팔 앞으로: 150\n- 오른 팔꿈치: 40°\n\n## 1.2 s\n* r_arm_out: +30\n\n## 3.0\n- 선 자세로\n";

    #[test]
    fn parses_headings_names_units_and_ignores_prose() {
        let script = Script::parse(WAVE).unwrap();
        assert_eq!(script.name, "오른손 인사");
        assert_eq!(script.keyframes.len(), 3);
        assert_eq!(script.keyframes[0].time, 0.8);
        assert_eq!(script.keyframes[0].degrees[0], Some(150.0));
        assert_eq!(script.keyframes[0].degrees[4], Some(40.0));
        assert_eq!(script.keyframes[0].degrees[1], None);
        assert_eq!(script.keyframes[1].degrees[2], Some(30.0));
        assert!(script.keyframes[2].degrees.iter().all(|d| *d == Some(0.0)));
    }

    #[test]
    fn every_joint_name_resolves_in_both_languages() {
        for (index, joint) in JOINTS.iter().enumerate() {
            assert_eq!(usize::from(joint.id), index + 1);
            assert_eq!(find_joint(joint.key), Some(index));
            assert_eq!(find_joint(joint.korean), Some(index));
            assert_eq!(find_joint(&joint.korean.replace(' ', "")), Some(index));
            assert!(joint.sign == 1 || joint.sign == -1);
        }
    }

    #[test]
    fn mirrored_joints_have_opposite_raw_signs() {
        for pair in JOINTS[..18].chunks(2) {
            assert_eq!(pair[0].sign, -pair[1].sign, "{}", pair[0].key);
            assert_eq!(pair[0].plus, pair[1].plus);
        }
    }

    #[test]
    fn errors_name_the_line() {
        let bad_joint = Script::parse("## 1초\n- 허리 돌리기: 30\n").unwrap_err();
        assert!(matches!(bad_joint, ScriptError::Line { line: 2, .. }));
        assert!(bad_joint.to_string().contains("오른팔 앞으로"));

        let bad_value = Script::parse("## 1초\n- 오른 무릎: 많이\n").unwrap_err();
        assert!(matches!(bad_value, ScriptError::Line { line: 2, .. }));

        let backwards = Script::parse("## 1초\n- 오른 무릎: 10\n## 1.05초\n- 오른 무릎: 0\n");
        assert!(matches!(backwards, Err(ScriptError::Line { line: 3, .. })));

        let no_colon = Script::parse("## 1초\n- 오른 무릎 굽히기\n").unwrap_err();
        assert!(matches!(no_colon, ScriptError::Line { line: 2, .. }));

        assert!(matches!(
            Script::parse("# 제목만\n"),
            Err(ScriptError::Script(_))
        ));
        assert!(Script::parse("## 1초\n- 오른 무릎: 999\n").is_err());
        assert!(Script::parse("## 1초\n- 오른 무릎: nan\n").is_err());
        assert!(Script::parse(&"x".repeat(MAX_TEXT_BYTES + 1)).is_err());
    }

    #[test]
    fn compiles_to_playable_pages_with_expected_targets() {
        let compiled = Script::parse(WAVE).unwrap().compile().unwrap();
        assert_eq!(compiled.report.keyframes, 3);
        assert_eq!(compiled.report.steps, 3);
        assert_eq!(compiled.report.pages, 1);
        assert_eq!(compiled.report.seconds, 3.0);
        assert_eq!(compiled.report.joints, vec![1, 3, 5]);
        assert!(
            compiled.report.warnings.is_empty(),
            "{:?}",
            compiled.report.warnings
        );

        let page = ActionPage::decode(&compiled.pages[0]).expect("체크섬");
        assert!(page.is_playable());
        assert_eq!(page.step_count, 3);
        assert_eq!(page.schedule, 0x0a);
        // 0.8초 = 100틱, 0.4초 = 50틱, 1.8초 = 225틱.
        assert_eq!(&page.time[..3], &[100, 50, 225]);
        // 오른팔 앞으로 150° → 원시값 + 1707.
        assert_eq!(page.position[0][1], 1480 + 1707);
        // 건드리지 않은 왼팔은 선 자세 그대로.
        assert_eq!(page.position[0][2], BASE_POSE[1]);
        // 쓰지 않는 자리는 "그대로 둔다".
        assert_eq!(page.position[0][0], 0x4000);
        assert_eq!(page.position[0][25], 0x4000);
        // 마지막은 선 자세.
        for id in 1..=20 {
            assert_eq!(page.position[2][id], BASE_POSE[id - 1]);
        }
    }

    #[test]
    fn left_and_right_move_raw_values_in_opposite_directions() {
        let compiled =
            Script::parse("## 1초\n- 오른 무릎: 30\n- 왼 무릎: 30\n## 2초\n- 선 자세로\n")
                .unwrap()
                .compile()
                .unwrap();
        let page = ActionPage::decode(&compiled.pages[0]).unwrap();
        assert_eq!(page.position[0][13], BASE_POSE[12] + 341);
        assert_eq!(page.position[0][14], BASE_POSE[13] - 341);
    }

    #[test]
    fn out_of_range_values_are_clamped_and_reported() {
        let compiled = Script::parse("## 1초\n- 고개 들기: 80\n## 2초\n- 선 자세로\n")
            .unwrap()
            .compile()
            .unwrap();
        let page = ActionPage::decode(&compiled.pages[0]).unwrap();
        let limits = JointLimits::for_joint(JointId::ALL[19]);
        assert_eq!(page.position[0][20], limits.position_max);
        assert_eq!(compiled.report.warnings.len(), 1);
        assert!(compiled.report.warnings[0].contains("고개 들기"));
        assert!(compiled.report.warnings[0].contains("가동 범위"));
    }

    #[test]
    fn fast_moves_and_non_standing_endings_are_reported() {
        let compiled = Script::parse("## 0.2초\n- 오른팔 앞으로: 120\n")
            .unwrap()
            .compile()
            .unwrap();
        assert!(compiled.report.peak_speed_dps > 590.0);
        assert!(compiled.report.warnings.iter().any(|w| w.contains("°/초")));
        assert!(compiled
            .report
            .warnings
            .iter()
            .any(|w| w.contains("선 자세로")));
    }

    #[test]
    fn long_gaps_are_split_and_long_scripts_chain_pages() {
        let compiled = Script::parse("## 5초\n- 오른팔 앞으로: 90\n## 6초\n- 선 자세로\n")
            .unwrap()
            .compile()
            .unwrap();
        // 5초 = 625틱 → 3조각(208·208·209), 그리고 1초.
        assert_eq!(compiled.report.steps, 4);
        let page = ActionPage::decode(&compiled.pages[0]).unwrap();
        assert_eq!(
            page.time[..3].iter().map(|t| u32::from(*t)).sum::<u32>(),
            625
        );
        // 조각은 직선 위에 있다: 3분의 1 지점.
        assert_eq!(page.position[0][1], 1480 + 341);

        let mut text = String::new();
        for k in 1..=10 {
            text.push_str(&format!("## {k}초\n- 고개 돌리기: {}\n", (k % 2) * 20));
        }
        let long = Script::parse(&text).unwrap().compile().unwrap();
        assert_eq!(long.report.steps, 10);
        assert_eq!(long.report.pages, 2);

        let bin = vec![0u8; FILE_SIZE_BYTES];
        let (installed, first) = long.install(&bin).unwrap();
        assert_eq!(first, FIRST_SLOT);
        let a = ActionPage::decode(&installed[first * 512..(first + 1) * 512]).unwrap();
        let b = ActionPage::decode(&installed[(first + 1) * 512..(first + 2) * 512]).unwrap();
        assert_eq!(usize::from(a.next), first + 1);
        assert_eq!(b.next, 0);
        assert_eq!((a.step_count, b.step_count), (7, 3));
        // 다른 자리는 건드리지 않는다.
        assert!(installed[..first * 512].iter().all(|b| *b == 0));
        assert!(long.install(&[0u8; 10]).is_err());
    }

    #[test]
    fn too_long_scripts_are_rejected() {
        let mut text = String::new();
        for k in 1..=MAX_KEYFRAMES {
            text.push_str(&format!("## {}초\n- 고개 돌리기: 1\n", k * 3));
        }
        // 3초 간격 120개 = 스텝 240개 = 쪽 35개 > 26.
        assert!(matches!(
            Script::parse(&text).unwrap().compile(),
            Err(ScriptError::Script(_))
        ));
        text.push_str("## 9999초\n- 고개 돌리기: 1\n");
        assert!(Script::parse(&text).is_err());
    }

    #[test]
    fn prompt_template_lists_every_joint_and_its_example_compiles() {
        let template = prompt_template();
        for joint in &JOINTS {
            assert!(template.contains(joint.korean));
        }
        let example = template.split("```markdown\n").nth(1).unwrap();
        let example = example.split("```").next().unwrap();
        let compiled = Script::parse(example).unwrap().compile().unwrap();
        assert!(
            compiled.report.warnings.is_empty(),
            "{:?}",
            compiled.report.warnings
        );
        // 안내문 전체를 그대로 넣어도 예시가 읽힌다(코드 울타리는 건너뛴다).
        assert_eq!(Script::parse(&template).unwrap().name, "오른손 인사");
    }

    /// 형식 문서에 실린 안내문은 지금 출력과 같다 — 관절 표를 고치고 문서를 잊는 일을 막는다.
    #[test]
    fn format_document_carries_the_current_template() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../docs/design/motion-script-format.md");
        let document = std::fs::read_to_string(&path).expect("형식 문서");
        let body = document
            .split("<!-- template:begin -->\n")
            .nth(1)
            .and_then(|rest| rest.split("<!-- template:end -->").next())
            .expect("안내문 구간");
        assert_eq!(body, prompt_template());
    }

    /// 터무니없는 시각은 스텝을 만들기 전에 줄 번호와 함께 거부한다(메모리·넘침 방지).
    #[test]
    fn absurd_times_are_rejected_before_any_work() {
        for time in ["9999", "1e10", "1e300", "-1"] {
            let text = format!("## {time}초\n- 고개 돌리기: 1\n");
            assert!(
                matches!(Script::parse(&text), Err(ScriptError::Line { line: 1, .. })),
                "{time}"
            );
        }
        // 숫자가 아닌 것은 제목으로 치지 않으니 "키프레임이 없다"로 거부된다.
        for time in ["inf", "nan"] {
            assert!(Script::parse(&format!("## {time}초\n- 고개 돌리기: 1\n")).is_err());
        }
        let edge = format!("## {MAX_SECONDS}초\n- 선 자세로\n");
        let compiled = Script::parse(&edge).unwrap().compile().unwrap();
        assert!(compiled.pages.len() <= SLOT_COUNT);
    }

    /// 제목에 설명을 붙이거나 쉼표 소수점을 쓰면 조용히 건너뛰지 않고 거부한다.
    #[test]
    fn malformed_time_headings_are_errors_not_skipped() {
        for heading in ["## 0.5초 (팔 들기)", "## 1,5초", "## 2초쯤"] {
            let text = format!("{heading}\n- 오른팔 앞으로: 90\n## 3초\n- 선 자세로\n");
            assert!(
                matches!(Script::parse(&text), Err(ScriptError::Line { line: 1, .. })),
                "{heading}"
            );
        }
        // 첫 키프레임 앞의 평범한 소제목은 설명이다.
        assert!(Script::parse("## 메모\n글\n## 1초\n- 선 자세로\n").is_ok());
    }

    /// 제목 단계·목록 기호가 달라도 값이 빠지거나 앞 키프레임에 섞이지 않는다.
    #[test]
    fn other_heading_levels_and_bullets_still_count() {
        let text = "## 1초\n- 오른팔 앞으로: 10\n### 2초\n+ 오른팔 앞으로: 20\n##3초\n\
                    1. 오른팔 앞으로: 30\n## 4초\n오른팔 앞으로: 40\n## 5초\n• 오른팔 앞으로: 50\n\
                    ## 6초\n-오른팔 앞으로: 60\n설명: 이 줄은 글이다\n";
        let script = Script::parse(text).unwrap();
        let values: Vec<_> = script.keyframes.iter().map(|k| k.degrees[0]).collect();
        assert_eq!(
            values,
            [10.0, 20.0, 30.0, 40.0, 50.0, 60.0].map(Some).to_vec()
        );
        // 기호가 있는데 모르는 이름이면 여전히 거부한다.
        assert!(Script::parse("## 1초\n+ 허리: 10\n").is_err());
    }

    /// 0.1초 간격 120개의 길이가 대본 시각과 한 틱 안에서 맞는다(구간별 반올림 오차가 쌓이지 않는다).
    #[test]
    fn step_times_do_not_drift() {
        let mut text = String::new();
        for k in 1..=120 {
            text += &format!("## {:.1}초\n- 고개 돌리기: {}\n", f64::from(k) * 0.1, k % 2);
        }
        let compiled = Script::parse(&text).unwrap().compile().unwrap();
        let ticks: u32 = compiled
            .pages
            .iter()
            .flat_map(|page| {
                let count = usize::from(page[20]);
                (0..count).map(move |step| u32::from(page[64 + step * 64 + 63]))
            })
            .sum();
        assert_eq!(ticks, 1500);
    }
}
