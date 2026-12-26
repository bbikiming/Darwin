//! MuJoCo 모델 하나를 싣고 굴린다.
//!
//! MuJoCo 의 구조체는 C 층(`physics/forge_mj.c`)에서만 만진다. 여기서는 핸들과
//! 접근 함수만 쓰고, 배열은 길이를 아는 슬라이스로 감싸 내준다.

use std::ffi::{c_char, c_double, c_int, c_long, CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr::NonNull;

#[repr(C)]
struct RawHandle {
    _private: [u8; 0],
}

extern "C" {
    fn fmj_load(path: *const c_char, err: *mut c_char, errlen: c_int) -> *mut RawHandle;
    fn fmj_clone(base: *const RawHandle, err: *mut c_char, errlen: c_int) -> *mut RawHandle;
    fn fmj_free(h: *mut RawHandle);
    fn fmj_version() -> c_int;
    fn fmj_nu(h: *const RawHandle) -> c_int;
    fn fmj_nq(h: *const RawHandle) -> c_int;
    fn fmj_nbody(h: *const RawHandle) -> c_int;
    fn fmj_has_free_root(h: *const RawHandle) -> c_int;
    fn fmj_timestep(h: *const RawHandle) -> c_double;
    fn fmj_set_timestep(h: *mut RawHandle, dt: c_double);
    fn fmj_time(h: *const RawHandle) -> c_double;
    fn fmj_reset(h: *mut RawHandle) -> c_int;
    fn fmj_forward(h: *mut RawHandle) -> c_int;
    fn fmj_step(h: *mut RawHandle, n: c_int) -> c_int;
    fn fmj_set_const(h: *mut RawHandle) -> c_int;
    fn fmj_last_error(h: *const RawHandle) -> *const c_char;
    fn fmj_scale_friction(h: *mut RawHandle, k: c_double);
    fn fmj_scale_joint_damping(h: *mut RawHandle, k: c_double);
    fn fmj_set_force_limit(h: *mut RawHandle, f: c_double);
    fn fmj_set_joint_friction(h: *mut RawHandle, f: c_double);
    fn fmj_scale_force_limit(h: *mut RawHandle, k: c_double);
    fn fmj_scale_body_mass(h: *mut RawHandle, body: c_int, k: c_double);
    fn fmj_total_mass(h: *const RawHandle) -> c_double;
    fn fmj_worst_range_violation(h: *const RawHandle) -> c_double;
    fn fmj_enable_self_scan(h: *mut RawHandle, margin: c_double);
    fn fmj_contact_count(h: *const RawHandle) -> c_int;
    fn fmj_contact(
        h: *const RawHandle,
        i: c_int,
        body1: *mut c_int,
        body2: *mut c_int,
        dist: *mut c_double,
    ) -> c_int;
    fn fmj_body_name(h: *const RawHandle, body: c_int) -> *const c_char;
    fn fmj_qpos(h: *mut RawHandle) -> *mut c_double;
    fn fmj_ctrl(h: *mut RawHandle) -> *mut c_double;
    fn fmj_xpos(h: *const RawHandle) -> *const c_double;
    fn fmj_xmat(h: *const RawHandle) -> *const c_double;
    fn fmj_actuator_force(h: *const RawHandle) -> *const c_double;
    fn fmj_body_id(h: *const RawHandle, name: *const c_char) -> c_int;
    fn fmj_actuator_qposadr(h: *const RawHandle, act: c_int) -> c_int;
    fn fmj_actuator_ctrl_min(h: *const RawHandle, act: c_int) -> c_double;
    fn fmj_actuator_ctrl_max(h: *const RawHandle, act: c_int) -> c_double;
    fn fmj_actuator_force_max(h: *const RawHandle, act: c_int) -> c_double;
    fn fmj_actuator_kp(h: *const RawHandle, act: c_int) -> c_double;
    fn fmj_actuator_no_load_speed(h: *const RawHandle, act: c_int) -> c_double;
    fn fmj_set_actuator_kp(h: *mut RawHandle, act: c_int, kp: c_double);
    fn fmj_warning_count(h: *const RawHandle) -> c_long;
}

/// 시뮬레이션 오류.
#[derive(Debug, thiserror::Error)]
pub enum SimError {
    /// 모델을 싣지 못했다. MuJoCo 가 준 설명이 들어 있다.
    #[error("모델을 싣지 못했다: {0}")]
    Load(String),
    /// 경로를 C 문자열로 바꿀 수 없다(중간에 0 바이트).
    #[error("경로에 0 바이트가 있다")]
    BadPath,
    /// 모델에 그 이름의 몸체가 없다.
    #[error("모델에 몸체 `{0}` 가 없다")]
    NoBody(String),
    /// 모델이 기대한 모양이 아니다.
    #[error("모델이 기대와 다르다: {0}")]
    Model(String),
    /// MuJoCo 가 복구할 수 없는 오류를 냈다(작업 메모리 부족 등). 이 엔진은 더 쓸 수 없다.
    #[error("MuJoCo 치명 오류: {0}")]
    Fatal(String),
    /// 모션 파일을 읽지 못했거나 재생할 수 없는 페이지다.
    #[error("모션: {0}")]
    Motion(String),
}

/// MuJoCo 모델과 그 상태. 버리면 MuJoCo 쪽 메모리도 풀린다.
#[derive(Debug)]
pub struct Engine {
    handle: NonNull<RawHandle>,
    nu: usize,
    nq: usize,
    nbody: usize,
}

// 핸들은 이 값만 가리키고, 바꾸는 함수는 전부 &mut self 를 받는다.
unsafe impl Send for Engine {}

/// 컴파일해 둔 모델. 만든 뒤로는 아무도 바꾸지 않고(스텝도 밟지 않는다) 복사의 원본으로만 읽는다.
struct Template(Engine);

// SAFETY: 틀은 만든 뒤 읽기만 한다 — `fmj_clone` 의 `mj_copyModel` 은 원본을 바꾸지 않는다.
unsafe impl Sync for Template {}

/// 모델 파일과 그 폴더(메시·포함 파일)의 지문. 하나라도 바뀌면 달라진다.
#[derive(Clone, PartialEq, Eq, Hash)]
struct Fingerprint(Vec<(std::path::PathBuf, u64, Option<std::time::SystemTime>)>);

/// 폴더가 이보다 크면(임시 폴더 등) 모델 파일만 본다.
const FINGERPRINT_MAX_FILES: usize = 400;
/// 캐시에 두는 모델 수. 넘으면 비우고 다시 채운다(모델 하나가 25 MB 쯤이다).
const TEMPLATE_CACHE_MAX: usize = 4;

fn fingerprint(path: &Path) -> Fingerprint {
    fn stat(path: &Path) -> (std::path::PathBuf, u64, Option<std::time::SystemTime>) {
        let meta = std::fs::metadata(path).ok();
        (
            path.to_path_buf(),
            meta.as_ref().map_or(0, std::fs::Metadata::len),
            meta.and_then(|m| m.modified().ok()),
        )
    }
    fn walk(dir: &Path, depth: usize, out: &mut Vec<std::path::PathBuf>) {
        let Ok(entries) = std::fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            if out.len() > FINGERPRINT_MAX_FILES {
                return;
            }
            let path = entry.path();
            match entry.file_type() {
                Ok(kind) if kind.is_dir() && depth > 0 => walk(&path, depth - 1, out),
                Ok(kind) if kind.is_file() => out.push(path),
                _ => {}
            }
        }
    }
    let mut files = Vec::new();
    if let Some(dir) = path.parent() {
        walk(dir, 2, &mut files);
    }
    if files.len() > FINGERPRINT_MAX_FILES {
        files.clear();
    }
    files.push(path.to_path_buf());
    files.sort();
    files.dedup();
    Fingerprint(files.iter().map(|f| stat(f)).collect())
}

fn template_for(path: &Path) -> Result<std::sync::Arc<Template>, SimError> {
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex, OnceLock};

    static CACHE: OnceLock<Mutex<HashMap<Fingerprint, Arc<Template>>>> = OnceLock::new();
    let key = fingerprint(path);
    // 컴파일하는 동안 잠금을 쥔다 — 스레드 여럿이 같은 모델을 처음 실을 때 한 번만 컴파일하게.
    let mut cache = CACHE
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(found) = cache.get(&key) {
        return Ok(Arc::clone(found));
    }
    let template = Arc::new(Template(Engine::compile(path)?));
    if cache.len() >= TEMPLATE_CACHE_MAX {
        cache.clear();
    }
    cache.insert(key, Arc::clone(&template));
    Ok(template)
}

impl Engine {
    /// MJCF(XML) 파일을 싣는다.
    ///
    /// 같은 파일을 다시 실으면 디스크에서 읽어 컴파일하지 않고, 처음 컴파일해 둔 모델을 복사한다
    /// (컴파일은 메시 21개의 볼록 껍질 계산이라 처음 190 ms, 그 뒤로도 12 ms 가 든다 — 학습은 세대마다
    /// 백 번 넘게 싣는다). 복사본은 방금 실은 것과 같은 초기 상태이고, 서로 독립이다.
    /// 모델 파일이나 그 폴더의 파일이 바뀌면 다시 컴파일한다.
    pub fn load(path: &Path) -> Result<Self, SimError> {
        let template = template_for(path)?;
        let mut err = [0 as c_char; 1000];
        // SAFETY: 틀의 핸들은 유효하고 fmj_clone 은 그것을 읽기만 한다. err 는 넘긴 길이의 버퍼다.
        let raw = unsafe {
            fmj_clone(
                template.0.handle.as_ptr(),
                err.as_mut_ptr(),
                err.len() as c_int,
            )
        };
        Self::from_raw(raw, &err)
    }

    /// 캐시를 거치지 않고 디스크에서 읽어 컴파일한다.
    fn compile(path: &Path) -> Result<Self, SimError> {
        // 경로는 바이트 그대로 넘긴다(UTF-8 이 아닌 이름도 바뀌지 않게).
        let c_path = CString::new(path.as_os_str().as_bytes()).map_err(|_| SimError::BadPath)?;
        let mut err = [0 as c_char; 1000];
        // SAFETY: 두 포인터 모두 호출 동안 살아 있고, err 는 넘긴 길이만큼의 버퍼다.
        let raw = unsafe { fmj_load(c_path.as_ptr(), err.as_mut_ptr(), err.len() as c_int) };
        Self::from_raw(raw, &err)
    }

    fn from_raw(raw: *mut RawHandle, err: &[c_char]) -> Result<Self, SimError> {
        let Some(handle) = NonNull::new(raw) else {
            // SAFETY: fmj_load·fmj_clone 은 실패 때 err 에 0 으로 끝나는 문자열을 쓴다(버퍼는 0 으로 시작).
            let message = unsafe { CStr::from_ptr(err.as_ptr()) }
                .to_string_lossy()
                .into_owned();
            return Err(SimError::Load(message));
        };
        // SAFETY: handle 은 방금 받은 유효한 핸들이다.
        let (nu, nq, nbody) = unsafe {
            (
                fmj_nu(handle.as_ptr()),
                fmj_nq(handle.as_ptr()),
                fmj_nbody(handle.as_ptr()),
            )
        };
        Ok(Self {
            handle,
            nu: nu as usize,
            nq: nq as usize,
            nbody: nbody as usize,
        })
    }

    /// 링크된 MuJoCo 의 버전(예: 4002000 = 4.2.0).
    pub fn mujoco_version() -> i32 {
        // SAFETY: 인자가 없는 순수 조회다.
        unsafe { fmj_version() }
    }

    /// 액추에이터 수.
    pub fn actuator_count(&self) -> usize {
        self.nu
    }

    /// 시뮬 시간 간격(초).
    pub fn timestep(&self) -> f64 {
        // SAFETY: handle 은 self 가 사는 동안 유효하다. 아래 모든 호출이 같다.
        unsafe { fmj_timestep(self.handle.as_ptr()) }
    }

    /// 시뮬 시간 간격을 바꾼다. 양의 유한한 값이 아니면 거부한다.
    pub fn set_timestep(&mut self, dt: f64) -> Result<(), SimError> {
        if !(dt.is_finite() && dt > 0.0) {
            return Err(SimError::Model(format!("시간 간격 {dt} 초는 쓸 수 없다")));
        }
        unsafe { fmj_set_timestep(self.handle.as_ptr(), dt) }
        Ok(())
    }

    /// 뿌리가 자유 관절인가. 참이면 `qpos` 의 앞 7개가 몸통의 위치(3)+쿼터니언(4)이다.
    pub fn has_free_root(&self) -> bool {
        unsafe { fmj_has_free_root(self.handle.as_ptr()) != 0 }
    }

    /// 시뮬 시각(초).
    pub fn time(&self) -> f64 {
        unsafe { fmj_time(self.handle.as_ptr()) }
    }

    /// C 층의 상태 값(0 성공, 그 밖은 치명 오류)을 `Result` 로 바꾼다.
    fn check(&self, status: c_int) -> Result<(), SimError> {
        if status == 0 {
            return Ok(());
        }
        // SAFETY: 핸들 안의 0 으로 끝나는 버퍼를 가리킨다.
        let message = unsafe { CStr::from_ptr(fmj_last_error(self.handle.as_ptr())) };
        Err(SimError::Fatal(message.to_string_lossy().into_owned()))
    }

    /// 상태를 모델의 초기 자세로 되돌린다.
    pub fn reset(&mut self) -> Result<(), SimError> {
        let status = unsafe { fmj_reset(self.handle.as_ptr()) };
        self.check(status)
    }

    /// 지금 상태에서 위치·접촉 등을 다시 계산한다(시간은 가지 않는다).
    pub fn forward(&mut self) -> Result<(), SimError> {
        let status = unsafe { fmj_forward(self.handle.as_ptr()) };
        self.check(status)
    }

    /// `n` 스텝 진행한다. MuJoCo 가 치명 오류를 내면 `Err` 이고, 그 뒤로 이 엔진의
    /// `step`·`forward`·`reset` 은 계속 `Err` 를 돌려준다.
    pub fn step(&mut self, n: u32) -> Result<(), SimError> {
        let mut left = n;
        while left > 0 {
            let chunk = left.min(1 << 20);
            let status = unsafe { fmj_step(self.handle.as_ptr(), chunk as c_int) };
            self.check(status)?;
            left -= chunk;
        }
        Ok(())
    }

    /// 몸체 수(0번은 세계).
    pub fn body_count(&self) -> usize {
        self.nbody
    }

    /// 모든 형상의 미끄럼 마찰에 `k` 를 곱한다.
    pub fn scale_friction(&mut self, k: f64) {
        unsafe { fmj_scale_friction(self.handle.as_ptr(), k) }
    }

    /// 뿌리 뒤의 모든 관절 감쇠에 `k` 를 곱한다.
    pub fn scale_joint_damping(&mut self, k: f64) {
        unsafe { fmj_scale_joint_damping(self.handle.as_ptr(), k) }
    }

    /// 뿌리 뒤의 모든 관절의 마른 마찰(N·m)을 `friction` 으로 정한다.
    pub fn set_joint_friction(&mut self, friction: f64) {
        unsafe { fmj_set_joint_friction(self.handle.as_ptr(), friction) }
    }

    /// 모든 액추에이터의 최대 힘·토크를 `limit` 으로 정한다.
    pub fn set_force_limit(&mut self, limit: f64) {
        unsafe { fmj_set_force_limit(self.handle.as_ptr(), limit) }
    }

    /// 모든 액추에이터의 최대 힘·토크에 `k` 를 곱한다.
    pub fn scale_force_limit(&mut self, k: f64) {
        unsafe { fmj_scale_force_limit(self.handle.as_ptr(), k) }
    }

    /// 몸체 하나의 질량과 관성에 `k` 를 곱한다. 다 바꾼 뒤 [`Self::recompute_constants`] 를 부른다.
    pub fn scale_body_mass(&mut self, body: usize, k: f64) {
        assert!(body < self.nbody, "body index out of range");
        unsafe { fmj_scale_body_mass(self.handle.as_ptr(), body as c_int, k) }
    }

    /// 질량 등 모델 값을 바꾼 뒤 그에 딸린 상수를 다시 계산한다.
    pub fn recompute_constants(&mut self) -> Result<(), SimError> {
        let status = unsafe { fmj_set_const(self.handle.as_ptr()) };
        self.check(status)
    }

    /// 모델의 총 질량(kg).
    pub fn total_mass(&self) -> f64 {
        unsafe { fmj_total_mass(self.handle.as_ptr()) }
    }

    /// 관절이 허용 범위를 벗어난 정도의 최대(rad). 벗어나지 않았으면 음수.
    pub fn worst_range_violation(&self) -> f64 {
        unsafe { fmj_worst_range_violation(self.handle.as_ptr()) }
    }

    /// 진단용: 로봇의 모든 형상을 서로 부딪히게 하고 `margin`(m) 안이면 접촉으로 잡게 한다.
    /// 이렇게 바꾼 엔진으로 물리를 굴리지는 않는다 — 자세를 넣고 [`Engine::contacts`] 로 거리를 읽는다.
    pub fn enable_self_collision_scan(&mut self, margin: f64) {
        unsafe { fmj_enable_self_scan(self.handle.as_ptr(), margin) }
    }

    /// 지금 잡힌 접촉들: (몸체, 몸체, 거리 m). 거리가 음수면 겹친 것이다. [`Engine::forward`] 뒤에 읽는다.
    pub fn contacts(&self) -> Vec<(usize, usize, f64)> {
        let count = unsafe { fmj_contact_count(self.handle.as_ptr()) };
        (0..count)
            .filter_map(|i| {
                let (mut a, mut b, mut dist) = (0 as c_int, 0 as c_int, 0.0);
                let ok = unsafe { fmj_contact(self.handle.as_ptr(), i, &mut a, &mut b, &mut dist) };
                (ok == 1).then_some((usize::try_from(a).ok()?, usize::try_from(b).ok()?, dist))
            })
            .collect()
    }

    /// 몸체 이름. 이름이 없으면 `None`.
    pub fn body_name(&self, body: usize) -> Option<String> {
        if body >= self.nbody {
            return None;
        }
        let name = unsafe { fmj_body_name(self.handle.as_ptr(), body as c_int) };
        if name.is_null() {
            return None;
        }
        // SAFETY: MuJoCo 가 모델 안에 가진 0 종료 문자열이고 엔진이 살아 있는 동안 유효하다.
        Some(
            unsafe { std::ffi::CStr::from_ptr(name) }
                .to_string_lossy()
                .into_owned(),
        )
    }

    /// 일반화 좌표. 자유 관절이 있으면 앞 7개가 위치(3)+쿼터니언(4, w x y z)이다.
    pub fn qpos(&self) -> &[f64] {
        // SAFETY: 길이 nq 인 배열이고 self 를 빌린 동안 MuJoCo 가 다시 잡지 않는다.
        unsafe { std::slice::from_raw_parts(fmj_qpos(self.handle.as_ptr()), self.nq) }
    }

    /// 일반화 좌표(쓰기). 고친 뒤 [`Self::forward`] 나 [`Self::step`] 을 불러야 반영된다.
    pub fn qpos_mut(&mut self) -> &mut [f64] {
        unsafe { std::slice::from_raw_parts_mut(fmj_qpos(self.handle.as_ptr()), self.nq) }
    }

    /// 액추에이터 명령(쓰기). 위치 액추에이터면 목표 각도(rad)다.
    pub fn ctrl_mut(&mut self) -> &mut [f64] {
        unsafe { std::slice::from_raw_parts_mut(fmj_ctrl(self.handle.as_ptr()), self.nu) }
    }

    /// 액추에이터 명령(읽기).
    pub fn ctrl(&self) -> &[f64] {
        unsafe { std::slice::from_raw_parts(fmj_ctrl(self.handle.as_ptr()), self.nu) }
    }

    /// 액추에이터가 지금 내는 힘·토크.
    pub fn actuator_force(&self) -> &[f64] {
        unsafe { std::slice::from_raw_parts(fmj_actuator_force(self.handle.as_ptr()), self.nu) }
    }

    /// 이름으로 몸체를 찾는다.
    pub fn body_id(&self, name: &str) -> Result<usize, SimError> {
        let c_name = CString::new(name).map_err(|_| SimError::NoBody(name.to_string()))?;
        let id = unsafe { fmj_body_id(self.handle.as_ptr(), c_name.as_ptr()) };
        usize::try_from(id).map_err(|_| SimError::NoBody(name.to_string()))
    }

    /// 몸체의 세계 좌표 위치.
    pub fn body_position(&self, body: usize) -> [f64; 3] {
        assert!(body < self.nbody, "body index out of range");
        let all =
            unsafe { std::slice::from_raw_parts(fmj_xpos(self.handle.as_ptr()), 3 * self.nbody) };
        [all[3 * body], all[3 * body + 1], all[3 * body + 2]]
    }

    /// 몸체의 세계 좌표 회전 행렬(행 우선 3×3).
    pub fn body_rotation(&self, body: usize) -> [f64; 9] {
        assert!(body < self.nbody, "body index out of range");
        let all =
            unsafe { std::slice::from_raw_parts(fmj_xmat(self.handle.as_ptr()), 9 * self.nbody) };
        let mut out = [0.0; 9];
        out.copy_from_slice(&all[9 * body..9 * body + 9]);
        out
    }

    /// 액추에이터가 움직이는 관절의 `qpos` 위치. 관절형이 아니면 `None`.
    pub fn actuator_qpos_index(&self, actuator: usize) -> Option<usize> {
        if actuator >= self.nu {
            return None;
        }
        let adr = unsafe { fmj_actuator_qposadr(self.handle.as_ptr(), actuator as c_int) };
        usize::try_from(adr).ok().filter(|a| *a < self.nq)
    }

    /// 액추에이터 명령의 허용 범위 (최소, 최대).
    pub fn actuator_ctrl_range(&self, actuator: usize) -> (f64, f64) {
        assert!(actuator < self.nu, "actuator index out of range");
        let a = actuator as c_int;
        unsafe {
            (
                fmj_actuator_ctrl_min(self.handle.as_ptr(), a),
                fmj_actuator_ctrl_max(self.handle.as_ptr(), a),
            )
        }
    }

    /// 액추에이터의 최대 힘·토크.
    pub fn actuator_force_limit(&self, actuator: usize) -> f64 {
        assert!(actuator < self.nu, "actuator index out of range");
        unsafe { fmj_actuator_force_max(self.handle.as_ptr(), actuator as c_int) }
    }

    /// 위치 액추에이터의 비례 게인.
    pub fn actuator_kp(&self, actuator: usize) -> f64 {
        assert!(actuator < self.nu, "actuator index out of range");
        unsafe { fmj_actuator_kp(self.handle.as_ptr(), actuator as c_int) }
    }

    /// 액추에이터의 무부하 속도(rad/s) = 토크 한계 ÷ 관절 감쇠. 토크-속도 직선의 가로 절편이다.
    /// 마른 마찰은 뺀 이상값이라, 마찰이 있으면 실제 무부하 속도는 마찰 ÷ 감쇠만큼 낮다.
    /// 관절형이 아니거나 감쇠·토크 한계가 0 이면 `None`.
    pub fn actuator_no_load_speed(&self, actuator: usize) -> Option<f64> {
        assert!(actuator < self.nu, "actuator index out of range");
        let speed = unsafe { fmj_actuator_no_load_speed(self.handle.as_ptr(), actuator as c_int) };
        (speed > 0.0).then_some(speed)
    }

    /// 위치 액추에이터의 비례 게인을 바꾼다.
    pub fn set_actuator_kp(&mut self, actuator: usize, kp: f64) {
        assert!(actuator < self.nu, "actuator index out of range");
        unsafe { fmj_set_actuator_kp(self.handle.as_ptr(), actuator as c_int, kp) }
    }

    /// MuJoCo 수치 경고의 누적 횟수. 0 이 아니면 결과를 믿지 않는다.
    pub fn warning_count(&self) -> u64 {
        unsafe { fmj_warning_count(self.handle.as_ptr()) }.max(0) as u64
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        // SAFETY: handle 은 fmj_load 가 준 것이고 여기서 한 번만 푼다.
        unsafe { fmj_free(self.handle.as_ptr()) }
    }
}
