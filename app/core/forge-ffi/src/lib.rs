//! `forge-ffi` — C-ABI bindings for forge-core.
//!
//! Swift는 이 모듈이 만든 `libforge_core.a` + `forge_core.h`를 임포트.
//! 모든 export 함수는 `extern "C"` + `#[no_mangle]` + `catch_unwind`.
//!
//! 규약:
//! - 문자열 인자: NUL-terminated `*const c_char` (UTF-8).
//! - 문자열 반환: 우리가 alloc한 `*mut c_char` — 호출자가 `fc_string_free`로 해제.
//! - 에러: i32 반환. 0=OK, 음수=에러 (자세한 매핑은 `fc_error_*` 상수).
//! - 핸들: opaque `*mut FcXxx` 포인터. close 함수로 해제.

#![allow(clippy::missing_safety_doc)]

use std::ffi::{c_char, c_int, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::time::Duration;

use forge_core::control::JointController;
use forge_core::controller::{
    cm::{BoardSnapshot, ImuRaw},
    CmController,
};
use forge_core::dynamixel::Bus;
use forge_core::joint::{JointId, JointState};
use forge_core::motion::{parse_mtn, write_mtn, CancelHandle, Motion};
use forge_core::serial::{LoopbackBus, PosixSerial, TcpBus};
use forge_core::strategy::{StrategyInput, StrategyState};
use forge_core::vision::{detect_blob, BlobResult, Frame, HsvRange, Pixel};
use forge_core::walk::{WalkCommand, WalkEngine};

// ============================================================================
// 에러 코드
// ============================================================================

/// 성공.
pub const FC_OK: c_int = 0;
/// 일반 에러.
pub const FC_ERR_GENERIC: c_int = -1;
/// 파라미터가 잘못됨.
pub const FC_ERR_INVALID: c_int = -2;
/// 직렬 포트 I/O 에러.
pub const FC_ERR_IO: c_int = -3;
/// 응답 timeout.
pub const FC_ERR_TIMEOUT: c_int = -4;
/// 코덱 에러.
pub const FC_ERR_CODEC: c_int = -5;
/// 디바이스 응답 없음.
pub const FC_ERR_DEVICE_NOT_FOUND: c_int = -6;
/// E-STOP 선점으로 read 가 조기 abort 됨 (S4). 오류가 아닌 의도된 중단 —
/// 호출자(백그라운드 리더/폴러)는 무음 skip 으로 분류해야 한다.
pub const FC_ERR_ESTOP_PREEMPTED: c_int = -7;
/// panic 보호 — Rust 코드가 panic.
pub const FC_ERR_PANIC: c_int = -99;

// ============================================================================
// 문자열 유틸
// ============================================================================

/// Rust → C 문자열 변환. nullptr은 빈 문자열 반환.
fn rust_to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .map(|c| c.into_raw())
        .unwrap_or(ptr::null_mut())
}

/// `fc_*` 함수가 반환한 문자열 해제.
#[no_mangle]
pub unsafe extern "C" fn fc_string_free(s: *mut c_char) {
    if !s.is_null() {
        let _ = CString::from_raw(s);
    }
}

unsafe fn cstr_to_str<'a>(s: *const c_char) -> Option<&'a str> {
    if s.is_null() {
        return None;
    }
    CStr::from_ptr(s).to_str().ok()
}

fn err_code(e: &forge_core::Error) -> c_int {
    use forge_core::Error::*;
    match e {
        Io(_) => FC_ERR_IO,
        Codec(_) => FC_ERR_CODEC,
        Timeout(_) => FC_ERR_TIMEOUT,
        DeviceNotFound(_) => FC_ERR_DEVICE_NOT_FOUND,
        EstopPreempted => FC_ERR_ESTOP_PREEMPTED,
        Other(_) => FC_ERR_GENERIC,
    }
}

fn safe_call<F: FnOnce() -> c_int>(f: F) -> c_int {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(code) => code,
        Err(_) => FC_ERR_PANIC,
    }
}

// ============================================================================
// Version / 메타
// ============================================================================

/// forge-core 버전 (Cargo.toml). 호출자가 fc_string_free.
#[no_mangle]
pub extern "C" fn fc_version() -> *mut c_char {
    rust_to_c_string(env!("CARGO_PKG_VERSION").to_string())
}

// ============================================================================
// 직렬 포트 열거
// ============================================================================

/// 사용 가능한 USB 직렬 포트 경로를 줄바꿈 구분 문자열로 반환. (호출자가 free)
///
/// 실패 시 nullptr 반환 (out_err에 에러코드 set).
#[no_mangle]
pub unsafe extern "C" fn fc_serial_list_ports(out_err: *mut c_int) -> *mut c_char {
    let result: Result<String, c_int> = catch_unwind(|| match PosixSerial::list_ports() {
        Ok(v) => Ok(v.join("\n")),
        Err(e) => Err(err_code(&e)),
    })
    .unwrap_or(Err(FC_ERR_PANIC));
    match result {
        Ok(s) => {
            if !out_err.is_null() {
                *out_err = FC_OK;
            }
            rust_to_c_string(s)
        }
        Err(code) => {
            if !out_err.is_null() {
                *out_err = code;
            }
            ptr::null_mut()
        }
    }
}

// ============================================================================
// Bus 핸들 — open/close/ping/scan/board snapshot/joint ops
// ============================================================================

/// motion play 상태 — `FcBus` 와 cross-thread cancel/poll 양쪽에서 공유.
///
/// **2026-05-17 Codex MEDIUM fix**: 종전엔 `motion_cancel` / `motion_playing` 가
/// `FcBus` 의 inline field 였다. `fc_motion_play_slot` 가 `&mut *handle` 로 backend
/// mutation 중에 `fc_motion_play_cancel` 이 `&*handle` (또는 `&mut`) 로 진입하면
/// Rust 형식적 aliasing 위반 — 같은 `FcBus` 메모리에 `&mut` 와 `&` 동시 존재.
///
/// 본 struct 를 `Arc<MotionState>` 로 분리하면 backend (FcBus inline) 와 motion
/// state (heap) 가 disjoint memory → cancel/poll 이 `Arc.clone()` 으로 안전 접근.
/// Rust aliasing model 정확 정합 + Miri / 향후 strict aliasing 컴파일러 fail 없음.
pub struct MotionState {
    /// 진행 중인 motion play 취소 핸들. play 중이 아니면 None.
    /// `Mutex` 보호 — `fc_motion_play_slot` 가 cancel handle 을 set/unset 하는 동안
    /// `fc_motion_play_cancel` 이 read 하는 race 차단.
    pub cancel: std::sync::Mutex<Option<CancelHandle>>,
    /// play 가 진행 중이면 true. AtomicBool — lock 없이 cross-thread polling.
    pub playing: std::sync::atomic::AtomicBool,
}

impl MotionState {
    /// 새 idle state 생성.
    pub fn new() -> Self {
        Self {
            cancel: std::sync::Mutex::new(None),
            playing: std::sync::atomic::AtomicBool::new(false),
        }
    }
}

impl Default for MotionState {
    fn default() -> Self {
        Self::new()
    }
}

/// Bus 핸들. PosixSerial / LoopbackBus / TcpBus를 감쌈.
pub struct FcBus {
    backend: BusBackend,
    /// motion play 상태 — heap allocated, cross-thread shared.
    /// `fc_motion_play_cancel` / `is_running` 이 `Arc.clone()` 으로 접근 → backend
    /// 와 메모리 disjoint, Rust aliasing UB 없음.
    motion_state: std::sync::Arc<MotionState>,
    /// E-STOP 선점 플래그 (S4) — backend 내부 Bus 의 estop_flag 와 동일 AtomicBool 을
    /// 가리키는 disjoint clone. `fc_bus_request_estop_preempt` 가 직렬화 락 없이 set 해
    /// 진행 중 read 를 조기 abort 시킨다. motion_state 와 동일한 disjoint 패턴.
    estop_flag: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl FcBus {
    /// 2026-05-17: 인스턴스화 헬퍼 — 5 곳 반복 boilerplate 통합.
    /// motion_state 는 idle Arc 자동 init. estop_flag 는 backend Bus 와 공유.
    fn new(backend: BusBackend) -> Self {
        let estop_flag = backend.estop_flag_handle();
        Self {
            backend,
            motion_state: std::sync::Arc::new(MotionState::new()),
            estop_flag,
        }
    }
}

impl BusBackend {
    /// 내부 Bus 의 E-STOP 선점 플래그 공유 핸들.
    fn estop_flag_handle(&self) -> std::sync::Arc<std::sync::atomic::AtomicBool> {
        match self {
            BusBackend::Posix(b) => b.estop_flag_handle(),
            BusBackend::Loopback(b) => b.estop_flag_handle(),
            BusBackend::Tcp(b) => b.estop_flag_handle(),
        }
    }

    /// 내부 Bus 의 응답 timeout 변경 (보행 중 락 보유 상한 축소용).
    fn set_io_timeout(&mut self, timeout: Duration) {
        match self {
            BusBackend::Posix(b) => b.set_timeout(timeout),
            BusBackend::Loopback(b) => b.set_timeout(timeout),
            BusBackend::Tcp(b) => b.set_timeout(timeout),
        }
    }

    /// 내부 Bus 의 선점 플래그 해제.
    fn clear_estop_preempt(&self) {
        match self {
            BusBackend::Posix(b) => b.clear_estop_preempt(),
            BusBackend::Loopback(b) => b.clear_estop_preempt(),
            BusBackend::Tcp(b) => b.clear_estop_preempt(),
        }
    }
}

#[allow(dead_code)] // Loopback은 in-process 테스트 후크용.
enum BusBackend {
    Posix(Bus<PosixSerial>),
    Loopback(Bus<LoopbackBus>),
    Tcp(Bus<TcpBus>),
}

/// 직렬 포트 open 후 Bus 생성. 실패 시 nullptr.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_open(
    port_path: *const c_char,
    baud: u32,
    timeout_ms: u32,
    out_err: *mut c_int,
) -> *mut FcBus {
    let path = match cstr_to_str(port_path) {
        Some(s) => s,
        None => {
            if !out_err.is_null() {
                *out_err = FC_ERR_INVALID;
            }
            return ptr::null_mut();
        }
    };
    match catch_unwind(|| PosixSerial::open(path, baud)) {
        Ok(Ok(p)) => {
            let bus = Bus::new(p).with_timeout(Duration::from_millis(timeout_ms as u64));
            if !out_err.is_null() {
                *out_err = FC_OK;
            }
            Box::into_raw(Box::new(FcBus::new(BusBackend::Posix(bus))))
        }
        Ok(Err(e)) => {
            if !out_err.is_null() {
                *out_err = err_code(&e);
            }
            ptr::null_mut()
        }
        Err(_) => {
            if !out_err.is_null() {
                *out_err = FC_ERR_PANIC;
            }
            ptr::null_mut()
        }
    }
}

/// 네트워크 endpoint(`host:port`) 로 TCP 연결 후 Bus 생성. 실패 시 nullptr.
/// `connect_timeout_ms` 는 연결 자체의 timeout, `io_timeout_ms`는 read/write 작업.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_open_tcp(
    address: *const c_char,
    connect_timeout_ms: u32,
    io_timeout_ms: u32,
    out_err: *mut c_int,
) -> *mut FcBus {
    let addr = match cstr_to_str(address) {
        Some(s) => s,
        None => {
            if !out_err.is_null() {
                *out_err = FC_ERR_INVALID;
            }
            return ptr::null_mut();
        }
    };
    match catch_unwind(|| TcpBus::connect(addr, Duration::from_millis(connect_timeout_ms as u64))) {
        Ok(Ok(p)) => {
            let bus = Bus::new(p).with_timeout(Duration::from_millis(io_timeout_ms as u64));
            if !out_err.is_null() {
                *out_err = FC_OK;
            }
            Box::into_raw(Box::new(FcBus::new(BusBackend::Tcp(bus))))
        }
        Ok(Err(e)) => {
            if !out_err.is_null() {
                *out_err = err_code(&e);
            }
            ptr::null_mut()
        }
        Err(_) => {
            if !out_err.is_null() {
                *out_err = FC_ERR_PANIC;
            }
            ptr::null_mut()
        }
    }
}

/// Bus 핸들 해제.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_close(handle: *mut FcBus) {
    if !handle.is_null() {
        let _ = Box::from_raw(handle);
    }
}

fn bus_apply<R>(b: &mut FcBus, mut f: impl FnMut(&mut dyn BusOps) -> R) -> R {
    match &mut b.backend {
        BusBackend::Posix(bus) => f(bus),
        BusBackend::Loopback(bus) => f(bus),
        BusBackend::Tcp(bus) => f(bus),
    }
}

/// Bus를 trait 통해 다루도록 — codegen 절약용 어댑터.
#[allow(dead_code)] // read_id/write_id는 후속 FFI 함수가 추가될 때 사용.
trait BusOps {
    fn ping_id(&mut self, id: u8) -> Result<(), forge_core::Error>;
    fn read_id(&mut self, id: u8, addr: u8, len: u8) -> Result<Vec<u8>, forge_core::Error>;
    fn write_id(&mut self, id: u8, addr: u8, bytes: &[u8]) -> Result<(), forge_core::Error>;
    fn scan_range(&mut self, lo: u8, hi: u8) -> Vec<u8>;
}

impl<P: forge_core::serial::SerialPort> BusOps for Bus<P> {
    fn ping_id(&mut self, id: u8) -> Result<(), forge_core::Error> {
        self.ping(id).map(|_| ())
    }
    fn read_id(&mut self, id: u8, addr: u8, len: u8) -> Result<Vec<u8>, forge_core::Error> {
        self.read(id, addr, len)
    }
    fn write_id(&mut self, id: u8, addr: u8, bytes: &[u8]) -> Result<(), forge_core::Error> {
        self.write(id, addr, bytes)
    }
    fn scan_range(&mut self, lo: u8, hi: u8) -> Vec<u8> {
        self.scan(lo..=hi)
    }
}

/// 한 ID에 PING. OK/에러코드.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_ping(handle: *mut FcBus, id: u8) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        match bus_apply(bus, |b| b.ping_id(id)) {
            Ok(()) => FC_OK,
            Err(e) => err_code(&e),
        }
    })
}

/// 범위 lo..=hi 스캔. 응답한 ID를 줄바꿈 구분 문자열로 반환 (호출자가 free).
#[no_mangle]
pub unsafe extern "C" fn fc_bus_scan(
    handle: *mut FcBus,
    lo: u8,
    hi: u8,
    out_err: *mut c_int,
) -> *mut c_char {
    if handle.is_null() {
        if !out_err.is_null() {
            *out_err = FC_ERR_INVALID;
        }
        return ptr::null_mut();
    }
    let result = catch_unwind(AssertUnwindSafe(|| {
        let bus = &mut *handle;
        bus_apply(bus, |b| b.scan_range(lo, hi))
    }));
    match result {
        Ok(found) => {
            if !out_err.is_null() {
                *out_err = FC_OK;
            }
            let s = found
                .iter()
                .map(u8::to_string)
                .collect::<Vec<_>>()
                .join("\n");
            rust_to_c_string(s)
        }
        Err(_) => {
            if !out_err.is_null() {
                *out_err = FC_ERR_PANIC;
            }
            ptr::null_mut()
        }
    }
}

// ============================================================================
// CM 보드 상태
// ============================================================================

/// CM-730/740 보드 스냅샷 (FFI struct).
#[repr(C)]
pub struct FfiBoardSnapshot {
    /// 모델 번호 (730 또는 740 추정).
    pub model_number: u16,
    /// 펌웨어 version.
    pub version: u8,
    /// 배터리 raw (0.1 V 단위).
    pub voltage_raw: u8,
    /// 버튼 비트.
    pub button: u8,
}

impl From<BoardSnapshot> for FfiBoardSnapshot {
    fn from(s: BoardSnapshot) -> Self {
        Self {
            model_number: s.model_number,
            version: s.version,
            voltage_raw: s.voltage_raw,
            button: s.button,
        }
    }
}

/// CM 보드 스냅샷 read.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_board_snapshot(
    handle: *mut FcBus,
    out: *mut FfiBoardSnapshot,
) -> c_int {
    if handle.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            out: *mut FfiBoardSnapshot,
        ) -> c_int {
            let mut cm = CmController::new(b);
            match cm.snapshot() {
                Ok(s) => {
                    unsafe {
                        *out = s.into();
                    }
                    FC_OK
                }
                Err(e) => err_code(&e),
            }
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, out),
            BusBackend::Loopback(b) => run(b, out),
            BusBackend::Tcp(b) => run(b, out),
        }
    })
}

/// CM-730/740 IMU raw — Phase D3 (Sprint 18) → v1.7 정정 (2026-05-17).
///
/// **ABI break**: gyro/accel raw 가 `i16` 에서 `u16` 으로 변경. ROBOTIS-OP2 v1.6.0
/// `CM730::MakeWord` 가 unsigned u16 zero-extend 라 의미적으로 일치. 10-bit ADC 결과
/// (0..1023) 는 bit-15=0 이라 비트 패턴은 동일하지만 타입 안전성과 axis 매핑 정정을 위해
/// 명시적으로 변경. 자세히는 `ImuRaw` doc 참고.
///
/// 한 번 호출에 gyro (X/Y/Z) + accel (X/Y/Z) raw u16 6개 + accel 기반 roll/pitch 도(°)
/// 가 계산되어 노출. Mac 측 PilotHudStrip 이 직접 사용.
#[repr(C)]
pub struct FfiImuRaw {
    pub gyro_x: u16,
    pub gyro_y: u16,
    pub gyro_z: u16,
    pub accel_x: u16,
    pub accel_y: u16,
    pub accel_z: u16,
    pub roll_deg: f32,
    pub pitch_deg: f32,
}

impl From<ImuRaw> for FfiImuRaw {
    fn from(s: ImuRaw) -> Self {
        Self {
            gyro_x: s.gyro_x,
            gyro_y: s.gyro_y,
            gyro_z: s.gyro_z,
            accel_x: s.accel_x,
            accel_y: s.accel_y,
            accel_z: s.accel_z,
            roll_deg: s.roll_degrees(),
            pitch_deg: s.pitch_degrees(),
        }
    }
}

/// CM-730/740 IMU read — 한 번에 gyro + accel + roll/pitch.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_read_imu(handle: *mut FcBus, out: *mut FfiImuRaw) -> c_int {
    if handle.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(b: &mut Bus<P>, out: *mut FfiImuRaw) -> c_int {
            let mut cm = CmController::new(b);
            match cm.read_imu() {
                Ok(s) => {
                    unsafe {
                        *out = s.into();
                    }
                    FC_OK
                }
                Err(e) => err_code(&e),
            }
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, out),
            BusBackend::Loopback(b) => run(b, out),
            BusBackend::Tcp(b) => run(b, out),
        }
    })
}

// MARK: - v1.11.25 (2026-05-21) audit P0 robot-D — FSR (foot pressure) FFI.
//
// 종전: FSR_LEFT=112 / FSR_RIGHT=111 ID 상수만 forge-core 에 정의되어 있고 read 함수 부재 →
//       Swift 가 FSR 데이터를 얻을 방법 자체가 없어 ZMP / 발 지지 phase 분석 불가.
// 현재: forge-core::joint::fsr 모듈 신규 + 본 FFI 노출 + Swift wrapper. board 미장착 robot
//       에서는 timeout 으로 fail — Swift 측에서 fallback 처리.

/// FSR 한 발의 4 cell + center-of-pressure 측정.
/// `fc_bus_read_fsr_left` / `fc_bus_read_fsr_right` 의 out 파라미터.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct FfiFsrReading {
    /// Dynamixel ID (111=right, 112=left).
    pub id: u8,
    /// 4 cell 압력 raw (0..1023). \[front-left, front-right, rear-right, rear-left\].
    pub cell_fl: u16,
    pub cell_fr: u16,
    pub cell_rr: u16,
    pub cell_rl: u16,
    /// 중심점 X (사용자 시점 좌측=음수, -127..127). 0 = 발 중앙.
    pub center_x: i8,
    /// 중심점 Y (앞=음수, -127..127).
    pub center_y: i8,
}

impl From<forge_core::joint::fsr::FsrReading> for FfiFsrReading {
    fn from(s: forge_core::joint::fsr::FsrReading) -> Self {
        Self {
            id: s.id,
            cell_fl: s.cells[0],
            cell_fr: s.cells[1],
            cell_rr: s.cells[2],
            cell_rl: s.cells[3],
            center_x: s.center_x,
            center_y: s.center_y,
        }
    }
}

/// 좌측 발 FSR (ID 112) read. board 미장착 시 timeout 으로 `FC_ERR_TIMEOUT`.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_read_fsr_left(
    handle: *mut FcBus,
    out: *mut FfiFsrReading,
) -> c_int {
    if handle.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            out: *mut FfiFsrReading,
        ) -> c_int {
            match b.read_fsr_left() {
                Ok(s) => {
                    unsafe {
                        *out = s.into();
                    }
                    FC_OK
                }
                Err(e) => err_code(&e),
            }
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, out),
            BusBackend::Loopback(b) => run(b, out),
            BusBackend::Tcp(b) => run(b, out),
        }
    })
}

/// 우측 발 FSR (ID 111) read.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_read_fsr_right(
    handle: *mut FcBus,
    out: *mut FfiFsrReading,
) -> c_int {
    if handle.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            out: *mut FfiFsrReading,
        ) -> c_int {
            match b.read_fsr_right() {
                Ok(s) => {
                    unsafe {
                        *out = s.into();
                    }
                    FC_OK
                }
                Err(e) => err_code(&e),
            }
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, out),
            BusBackend::Loopback(b) => run(b, out),
            BusBackend::Tcp(b) => run(b, out),
        }
    })
}

/// CM Dynamixel 전원 게이트.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_set_dxl_power(handle: *mut FcBus, on: c_int) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(b: &mut Bus<P>, on: bool) -> c_int {
            let mut cm = CmController::new(b);
            cm.set_dxl_power(on)
                .map(|_| FC_OK)
                .unwrap_or_else(|e| err_code(&e))
        }
        let on_b = on != 0;
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, on_b),
            BusBackend::Loopback(b) => run(b, on_b),
            BusBackend::Tcp(b) => run(b, on_b),
        }
    })
}

// ============================================================================
// Joint 제어
// ============================================================================

/// 한 관절의 실시간 상태 (FFI struct).
#[repr(C)]
pub struct FfiJointState {
    /// 관절 raw ID (1..6, 11..20).
    pub id: u8,
    /// 0/1.
    pub torque_enabled: u8,
    /// goal position (0..4095).
    pub goal_position: u16,
    /// 현재 position.
    pub present_position: u16,
    /// 현재 speed raw.
    pub present_speed: u16,
    /// 현재 load raw.
    pub present_load: u16,
    /// 전압 raw (0.1 V).
    pub present_voltage: u8,
    /// 온도 °C.
    pub present_temperature: u8,
}

impl From<JointState> for FfiJointState {
    fn from(s: JointState) -> Self {
        Self {
            id: s.id as u8,
            torque_enabled: s.torque_enabled as u8,
            goal_position: s.goal_position,
            present_position: s.present_position,
            present_speed: s.present_speed,
            present_load: s.present_load,
            present_voltage: s.present_voltage,
            present_temperature: s.present_temperature,
        }
    }
}

/// 한 관절 토크 enable/disable.
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_torque(
    handle: *mut FcBus,
    raw_id: u8,
    enable: c_int,
) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    let joint = match JointId::from_byte(raw_id) {
        Some(j) => j,
        None => return FC_ERR_INVALID,
    };
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joint: JointId,
            enable: bool,
        ) -> c_int {
            let mut jc = JointController::new(b);
            jc.set_torque(joint, enable)
                .map(|_| FC_OK)
                .unwrap_or_else(|e| err_code(&e))
        }
        let en = enable != 0;
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, joint, en),
            BusBackend::Loopback(b) => run(b, joint, en),
            BusBackend::Tcp(b) => run(b, joint, en),
        }
    })
}

/// 한 관절 goal position 설정. 안전 한계로 clamp.
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_position(
    handle: *mut FcBus,
    raw_id: u8,
    position: u16,
    out_clamped: *mut u16,
) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    let joint = match JointId::from_byte(raw_id) {
        Some(j) => j,
        None => return FC_ERR_INVALID,
    };
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joint: JointId,
            position: u16,
        ) -> Result<u16, forge_core::Error> {
            let mut jc = JointController::new(b);
            jc.set_position(joint, position)
        }
        let result: Result<u16, forge_core::Error> = match &mut bus.backend {
            BusBackend::Posix(b) => run(b, joint, position),
            BusBackend::Loopback(b) => run(b, joint, position),
            BusBackend::Tcp(b) => run(b, joint, position),
        };
        match result {
            Ok(c) => {
                if !out_clamped.is_null() {
                    *out_clamped = c;
                }
                FC_OK
            }
            Err(e) => err_code(&e),
        }
    })
}

/// 다중 관절 동시 goal position 설정 (SYNC_WRITE 1패킷). 안전 한계로 clamp.
///
/// 인자:
/// - `ids_ptr`: 관절 rawValue (u8) 배열 (길이 = `count`).
/// - `raws_ptr`: 목표 position (u16) 배열 (길이 = `count`). `ids_ptr[i]` 와 쌍.
/// - `count`: 관절 수.
///
/// 반환: 0=OK, 음수=에러. SYNC_WRITE 는 status packet 없음 — transport 실패만 감지.
/// ids 또는 raws 가 null 이거나 count == 0 이면 `FC_ERR_INVALID`.
/// 매핑되지 않은 관절 ID 는 무시 (silent skip).
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_positions_many(
    handle: *mut FcBus,
    ids_ptr: *const u8,
    raws_ptr: *const u16,
    count: usize,
) -> c_int {
    if handle.is_null() || ids_ptr.is_null() || raws_ptr.is_null() || count == 0 {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let ids = std::slice::from_raw_parts(ids_ptr, count);
        let raws = std::slice::from_raw_parts(raws_ptr, count);
        let targets: Vec<(forge_core::joint::JointId, u16)> = ids
            .iter()
            .zip(raws.iter())
            .filter_map(|(&raw_id, &pos)| {
                forge_core::joint::JointId::from_byte(raw_id).map(|j| (j, pos))
            })
            .collect();
        if targets.is_empty() {
            return FC_OK;
        }
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            targets: &[(forge_core::joint::JointId, u16)],
        ) -> c_int {
            let mut jc = JointController::new(b);
            jc.set_positions_many(targets)
                .map(|_| FC_OK)
                .unwrap_or_else(|e| err_code(&e))
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, &targets),
            BusBackend::Loopback(b) => run(b, &targets),
            BusBackend::Tcp(b) => run(b, &targets),
        }
    })
}

/// 다중 관절 moving_speed 동시 설정 — SYNC_WRITE 1패킷 (L5, 2026-06-11).
///
/// 보행 prologue 의 관절별 개별 write 20회(+status 왕복)를 1패킷으로 대체.
/// - `ids_ptr`: 관절 rawValue (u8) 배열 (길이 = `count`).
/// - `speed`: 전 관절 공통 moving_speed (0 = 무제한, 1-1023).
///
/// 반환: 0=OK, 음수=에러. SYNC_WRITE 는 status packet 없음 — transport 실패만 감지.
/// 매핑되지 않은 관절 ID 는 무시 (silent skip).
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_moving_speeds_many(
    handle: *mut FcBus,
    ids_ptr: *const u8,
    count: usize,
    speed: u16,
) -> c_int {
    if handle.is_null() || ids_ptr.is_null() || count == 0 {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let ids = std::slice::from_raw_parts(ids_ptr, count);
        let joints: Vec<forge_core::joint::JointId> = ids
            .iter()
            .filter_map(|&raw_id| forge_core::joint::JointId::from_byte(raw_id))
            .collect();
        if joints.is_empty() {
            return FC_OK;
        }
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joints: &[forge_core::joint::JointId],
            speed: u16,
        ) -> c_int {
            let mut jc = JointController::new(b);
            jc.set_moving_speeds_many(joints, speed)
                .map(|_| FC_OK)
                .unwrap_or_else(|e| err_code(&e))
        }
        match &mut bus.backend {
            BusBackend::Posix(b) => run(b, &joints, speed),
            BusBackend::Loopback(b) => run(b, &joints, speed),
            BusBackend::Tcp(b) => run(b, &joints, speed),
        }
    })
}

/// 한 관절 moving_speed 설정 — Dynamixel MX-28T address 32-33 (2 byte).
/// speed: 0 = 무제한 (default), 1-1023 = 단계별 (0.114 rpm per unit).
/// 자세 변경 시 모터의 보간 속도 제한 → 부드러운 이동.
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_moving_speed(
    handle: *mut FcBus,
    raw_id: u8,
    speed: u16,
) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    let joint = match JointId::from_byte(raw_id) {
        Some(j) => j,
        None => return FC_ERR_INVALID,
    };
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joint: JointId,
            speed: u16,
        ) -> Result<(), forge_core::Error> {
            let low = (speed & 0xFF) as u8;
            let high = ((speed >> 8) & 0xFF) as u8;
            // MX-28T moving_speed register address = 32.
            b.write(joint as u8, 32, &[low, high])
        }
        let result: Result<(), forge_core::Error> = match &mut bus.backend {
            BusBackend::Posix(b) => run(b, joint, speed),
            BusBackend::Loopback(b) => run(b, joint, speed),
            BusBackend::Tcp(b) => run(b, joint, speed),
        };
        match result {
            Ok(()) => FC_OK,
            Err(e) => err_code(&e),
        }
    })
}

/// 2026-05-17 critical fix: 한 관절 P_GAIN 설정 — MX-28T address 28 (1 byte, 0-254).
/// `emergencyStop` 가 P_GAIN=0 으로 만든 후 recovery 가 복원하지 않아 모터가 위치
/// 명령에 응답 못 함 — "약한 토크" 증상. recovery 가 호출해서 default (32) 로 복원.
///
/// Dynamixel MX-28T factory default P_GAIN = 32.
#[no_mangle]
pub unsafe extern "C" fn fc_joint_set_p_gain(handle: *mut FcBus, raw_id: u8, p_gain: u8) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    let joint = match JointId::from_byte(raw_id) {
        Some(j) => j,
        None => return FC_ERR_INVALID,
    };
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joint: JointId,
            p_gain: u8,
        ) -> Result<(), forge_core::Error> {
            // MX-28T P_GAIN register address = 28 (1 byte).
            b.write(joint as u8, 28, &[p_gain])
        }
        let result: Result<(), forge_core::Error> = match &mut bus.backend {
            BusBackend::Posix(b) => run(b, joint, p_gain),
            BusBackend::Loopback(b) => run(b, joint, p_gain),
            BusBackend::Tcp(b) => run(b, joint, p_gain),
        };
        match result {
            Ok(()) => FC_OK,
            Err(e) => err_code(&e),
        }
    })
}

/// 한 관절 상태 read.
#[no_mangle]
pub unsafe extern "C" fn fc_joint_read_state(
    handle: *mut FcBus,
    raw_id: u8,
    out: *mut FfiJointState,
) -> c_int {
    if handle.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    let joint = match JointId::from_byte(raw_id) {
        Some(j) => j,
        None => return FC_ERR_INVALID,
    };
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(
            b: &mut Bus<P>,
            joint: JointId,
        ) -> Result<JointState, forge_core::Error> {
            let mut jc = JointController::new(b);
            jc.read_state(joint)
        }
        let result = match &mut bus.backend {
            BusBackend::Posix(b) => run(b, joint),
            BusBackend::Loopback(b) => run(b, joint),
            BusBackend::Tcp(b) => run(b, joint),
        };
        match result {
            Ok(s) => {
                *out = s.into();
                FC_OK
            }
            Err(e) => err_code(&e),
        }
    })
}

/// 모든 관절 토크 OFF (소프트 e-stop).
#[no_mangle]
pub unsafe extern "C" fn fc_emergency_stop(handle: *mut FcBus) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        fn run<P: forge_core::serial::SerialPort>(b: &mut Bus<P>) -> c_int {
            let mut jc = JointController::new(b);
            jc.emergency_stop()
                .map(|_| FC_OK)
                .unwrap_or_else(|e| err_code(&e))
        }
        let code = match &mut bus.backend {
            BusBackend::Posix(b) => run(b),
            BusBackend::Loopback(b) => run(b),
            BusBackend::Tcp(b) => run(b),
        };
        // S4: 토크 OFF 송출 완료 후 선점 플래그 해제 — 다음 정상 read 재개.
        bus.backend.clear_estop_preempt();
        code
    })
}

/// **S4 — E-STOP 선점 요청 (2026-06-11)**. 직렬화 락을 *획득하지 않고* 선점 플래그를
/// set — 다른 스레드가 진행 중인 read(보행 중 status 폴 등)를 다음 슬라이스에서
/// `EstopPreempted` 로 조기 abort 시켜 락을 즉시 풀게 한다. 긴급정지 경로는 이 호출
/// 직후 정상 락을 획득해 `fc_emergency_stop` 으로 torque-off 한다.
///
/// `motion_state` 와 동일하게 backend(port)와 disjoint 한 `estop_flag` Arc 만 접근하므로
/// in-flight `&mut *handle` 호출과 aliasing UB 없음.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_request_estop_preempt(handle: *mut FcBus) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        use std::sync::atomic::Ordering;
        let bus = &*handle;
        let flag = bus.estop_flag.clone();
        flag.store(true, Ordering::SeqCst);
        FC_OK
    })
}

/// 선점 플래그 수동 해제 — 정상적으로는 `fc_emergency_stop` 이 자동 해제하나,
/// 선점만 요청하고 정지를 송출하지 않는 경로(취소/복구)를 위해 노출.
#[no_mangle]
pub unsafe extern "C" fn fc_bus_clear_estop_preempt(handle: *mut FcBus) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        use std::sync::atomic::Ordering;
        let bus = &*handle;
        bus.estop_flag.store(false, Ordering::SeqCst);
        FC_OK
    })
}

/// 응답 timeout 변경 (ms). 보행 시작 시 락 보유 상한을 낮추고(예: 50 ms) 종료 시
/// 복원해 — E-STOP 선점 최악 대기를 timeout 1슬라이스로 제한한다. backend Bus 를
/// 직접 mutate 하므로 직렬화 락 보유 중 호출 (다른 FFI 와 동일 진입 규약).
#[no_mangle]
pub unsafe extern "C" fn fc_bus_set_io_timeout(handle: *mut FcBus, timeout_ms: u32) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let bus = &mut *handle;
        bus.backend
            .set_io_timeout(Duration::from_millis(timeout_ms as u64));
        FC_OK
    })
}

// ============================================================================
// Motion import/export
// ============================================================================

/// `.mtn` 텍스트 → JSON 문자열. 호출자가 fc_string_free.
#[no_mangle]
pub unsafe extern "C" fn fc_motion_mtn_to_json(
    mtn_text: *const c_char,
    generation: *const c_char,
    out_err: *mut c_int,
) -> *mut c_char {
    let text = match cstr_to_str(mtn_text) {
        Some(s) => s,
        None => {
            if !out_err.is_null() {
                *out_err = FC_ERR_INVALID;
            }
            return ptr::null_mut();
        }
    };
    let gen = cstr_to_str(generation).unwrap_or("op2").to_string();
    match catch_unwind(|| {
        parse_mtn(text).map(|mut m| {
            m.robot_generation = gen;
            m
        })
    }) {
        Ok(Ok(motion)) => match motion.to_json_pretty() {
            Ok(j) => {
                if !out_err.is_null() {
                    *out_err = FC_OK;
                }
                rust_to_c_string(j)
            }
            Err(_) => {
                if !out_err.is_null() {
                    *out_err = FC_ERR_GENERIC;
                }
                ptr::null_mut()
            }
        },
        _ => {
            if !out_err.is_null() {
                *out_err = FC_ERR_CODEC;
            }
            ptr::null_mut()
        }
    }
}

/// JSON → `.mtn` 텍스트. 호출자가 fc_string_free.
#[no_mangle]
pub unsafe extern "C" fn fc_motion_json_to_mtn(
    json_text: *const c_char,
    out_err: *mut c_int,
) -> *mut c_char {
    let text = match cstr_to_str(json_text) {
        Some(s) => s,
        None => {
            if !out_err.is_null() {
                *out_err = FC_ERR_INVALID;
            }
            return ptr::null_mut();
        }
    };
    match catch_unwind(|| Motion::from_json(text)) {
        Ok(Ok(m)) => {
            if !out_err.is_null() {
                *out_err = FC_OK;
            }
            rust_to_c_string(write_mtn(&m))
        }
        _ => {
            if !out_err.is_null() {
                *out_err = FC_ERR_CODEC;
            }
            ptr::null_mut()
        }
    }
}

// ============================================================================
// Motion send gate (A02) — 앱 내 검증. cargo 서브프로세스 없이 CLI 와 같은 판정.
// ============================================================================

/// 모션을 송신 게이트에 통과시키고 리포트 JSON 을 반환. 호출자가 fc_string_free.
///
/// 입력 `request_json`:
/// `{"motion": <Motion>, "options": {"confirm_risk": bool,
///   "current_pose": [null|u16 × 31], "entry_max_delta_raw": u16}}`
/// — `options` 와 그 안의 필드는 생략 가능. 모르는 필드는 거부한다.
///
/// 반환 JSON 은 `forge synth validate --json` · MCP `validate(format=json)` 과
/// 바이트 단위로 같다 (`forge_core::safety::gate::validate_request_json` 한 곳에서
/// 직렬화). **판정이 `blocked` 여도 호출은 성공** (`out_err = FC_OK`) — 차단은
/// 에러가 아니라 결과다. 호출자는 반드시 `verdict` / `hard_count` 를 읽어야 한다.
///
/// 실패 시 nullptr + `out_err`:
/// - `FC_ERR_INVALID` — 인자가 null 이거나 UTF-8 이 아님, 또는 페이지가 0개.
/// - `FC_ERR_CODEC` — 요청 JSON 해석 실패.
/// - `FC_ERR_PANIC` — 내부 panic.
///
/// 버스 핸들을 받지 않는다 — 순수 계산이며 로봇에 아무것도 쓰지 않는다.
#[no_mangle]
pub unsafe extern "C" fn fc_motion_validate(
    request_json: *const c_char,
    out_err: *mut c_int,
) -> *mut c_char {
    use forge_core::safety::gate::{validate_request_json, GateError};

    let set_err = |code: c_int| {
        if !out_err.is_null() {
            *out_err = code;
        }
    };
    let text = match cstr_to_str(request_json) {
        Some(s) => s,
        None => {
            set_err(FC_ERR_INVALID);
            return ptr::null_mut();
        }
    };
    match catch_unwind(|| validate_request_json(text)) {
        Ok(Ok(report)) => {
            set_err(FC_OK);
            rust_to_c_string(report)
        }
        Ok(Err(GateError::EmptyMotion)) => {
            set_err(FC_ERR_INVALID);
            ptr::null_mut()
        }
        Ok(Err(GateError::BadRequest(_))) => {
            set_err(FC_ERR_CODEC);
            ptr::null_mut()
        }
        Ok(Err(GateError::Serialize(_))) => {
            set_err(FC_ERR_GENERIC);
            ptr::null_mut()
        }
        Err(_) => {
            set_err(FC_ERR_PANIC);
            ptr::null_mut()
        }
    }
}

// ============================================================================
// Walk simulation (no real motor commands)
// ============================================================================

/// 워크 시뮬레이션 결과 한 시점.
#[repr(C)]
pub struct FfiFootTargets {
    /// elapsed_ms.
    pub elapsed_ms: f64,
    /// 0=Phase0, 1=Phase1, 2=Phase2, 3=Phase3.
    pub phase: u8,
    /// left x/y/z + right x/y/z.
    pub feet: [f64; 6],
}

/// 새 walk 엔진 핸들.
pub struct FcWalk {
    engine: WalkEngine,
}

/// 워크 엔진 생성.
#[no_mangle]
pub extern "C" fn fc_walk_new() -> *mut FcWalk {
    Box::into_raw(Box::new(FcWalk {
        engine: WalkEngine::new(),
    }))
}

/// 워크 엔진 해제.
#[no_mangle]
pub unsafe extern "C" fn fc_walk_free(h: *mut FcWalk) {
    if !h.is_null() {
        let _ = Box::from_raw(h);
    }
}

/// 명령 설정.
///
/// 2026-05-17 FFI audit HIGH fix: safe_call 래핑 — `WalkCommand` 구조체 init 에서
/// 향후 invariant assert 시 panic 가능. C ABI 경계 unwind 시 UB.
#[no_mangle]
pub unsafe extern "C" fn fc_walk_set_command(
    h: *mut FcWalk,
    x: f64,
    y: f64,
    a: f64,
    enable: c_int,
) -> c_int {
    if h.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        (*h).engine.command = WalkCommand {
            x_amplitude: x,
            y_amplitude: y,
            a_amplitude: a,
            enabled: enable != 0,
        };
        FC_OK
    })
}

/// 보행 주기 (ms) 갱신. 200..=1500 범위로 clamp.
///
/// 2026-05-17 FFI audit HIGH fix: safe_call 래핑 — `set_period_ms(NaN)` 같은
/// 비정상 입력에서 향후 assert/expect 시 panic 가능.
#[no_mangle]
pub unsafe extern "C" fn fc_walk_set_period_ms(h: *mut FcWalk, period_ms: f64) -> c_int {
    if h.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        (*h).engine.set_period_ms(period_ms);
        FC_OK
    })
}

/// dt_ms 만큼 진행 후 발 궤적 sample.
///
/// 2026-05-17 FFI audit HIGH fix: safe_call 래핑 — `WalkEngine::tick` 내부
/// trapezoid / sin 계산에서 향후 invariant 위반 시 panic 가능. C 경계 unwind = UB.
#[no_mangle]
pub unsafe extern "C" fn fc_walk_tick(
    h: *mut FcWalk,
    dt_ms: u32,
    out: *mut FfiFootTargets,
) -> c_int {
    if h.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        let e = &mut (*h).engine;
        e.tick(Duration::from_millis(dt_ms as u64));
        let f = e.foot_targets();
        let phase = match e.phase() {
            forge_core::walk::WalkPhase::Phase0 => 0,
            forge_core::walk::WalkPhase::Phase1 => 1,
            forge_core::walk::WalkPhase::Phase2 => 2,
            forge_core::walk::WalkPhase::Phase3 => 3,
        };
        *out = FfiFootTargets {
            elapsed_ms: e.elapsed_ms,
            phase,
            feet: [
                f.left[0], f.left[1], f.left[2], f.right[0], f.right[1], f.right[2],
            ],
        };
        FC_OK
    })
}

// ============================================================================
// Strategy FSM
// ============================================================================

/// strategy FSM 한 step. state는 0..4 (Idle/LookingForBall/Approaching/Kicking/Cooldown).
/// 입력: ball_pixel_count, since_kick_ms, abort.
/// 반환: 다음 state.
#[no_mangle]
pub extern "C" fn fc_strategy_step(
    state: u8,
    ball_pixel_count: u32,
    since_kick_ms: u32,
    abort: c_int,
) -> u8 {
    let s = match state {
        0 => StrategyState::Idle,
        1 => StrategyState::LookingForBall,
        2 => StrategyState::ApproachingBall,
        3 => StrategyState::Kicking,
        4 => StrategyState::Cooldown,
        _ => StrategyState::Idle,
    };
    let input = StrategyInput {
        ball: BlobResult {
            pixel_count: ball_pixel_count,
            centroid_x: 0.0,
            centroid_y: 0.0,
        },
        since_kick_ms,
        abort: abort != 0,
    };
    let next = s.next(input);
    match next {
        StrategyState::Idle => 0,
        StrategyState::LookingForBall => 1,
        StrategyState::ApproachingBall => 2,
        StrategyState::Kicking => 3,
        StrategyState::Cooldown => 4,
    }
}

// ============================================================================
// Vision — RGBA 버퍼에서 공 검출
// ============================================================================

/// FFI blob 결과.
#[repr(C)]
pub struct FfiBlobResult {
    /// 매칭 픽셀 수.
    pub pixel_count: u32,
    /// centroid x.
    pub centroid_x: f32,
    /// centroid y.
    pub centroid_y: f32,
}

/// RGBA 버퍼에서 ROBOCUP_BALL HSV 범위로 blob 검출.
///
/// `pixels`는 `width * height * 4` 바이트. 모자라면 FC_ERR_INVALID.
#[no_mangle]
pub unsafe extern "C" fn fc_vision_detect_ball(
    pixels: *const u8,
    pixel_count: u32,
    width: u32,
    height: u32,
    out: *mut FfiBlobResult,
) -> c_int {
    if pixels.is_null() || out.is_null() {
        return FC_ERR_INVALID;
    }
    // 2026-05-17 FFI audit HIGH fix: width * height * 4 overflow 검증 (arch critic + rust-systems
    // 양쪽 발견). 종전엔 u32 multiply silent wrap → 4K (4096×4096×4 = 67M) 이상에서
    // false-positive pass → from_raw_parts 가 잘못된 size 로 slice 생성 = UB.
    let expected = match width.checked_mul(height).and_then(|n| n.checked_mul(4)) {
        Some(n) => n,
        None => return FC_ERR_INVALID,
    };
    if expected > pixel_count {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        // expected size 사용 — pixel_count 가 더 크면 그만큼 무시 (이전엔 pixel_count
        // 전체를 slice → from_raw_parts 가 buffer 끝 넘어서 read 가능).
        let slice = std::slice::from_raw_parts(pixels, expected as usize);
        let mut frame = Frame::solid(width, height, Pixel::default());
        for y in 0..height {
            for x in 0..width {
                let i = ((y * width + x) * 4) as usize;
                frame.set_pixel(
                    x,
                    y,
                    Pixel {
                        r: slice[i],
                        g: slice[i + 1],
                        b: slice[i + 2],
                        a: slice[i + 3],
                    },
                );
            }
        }
        let blob = detect_blob(&frame, HsvRange::ROBOCUP_BALL);
        *out = FfiBlobResult {
            pixel_count: blob.pixel_count,
            centroid_x: blob.centroid_x,
            centroid_y: blob.centroid_y,
        };
        FC_OK
    })
}

// ============================================================================
// Motion play (Sprint 15 라이브러리 노출, Phase v1.1 — 2026-05-16 통합)
// ============================================================================
//
// `forge-core::motion::player::MotionPlayer` 를 FFI 로 노출. Swift `Bus` 가
// `motionPlaySlot()` / `motionPlayCancel()` / `isMotionPlaying` 으로 호출.
//
// 설계 노트:
// - `fc_motion_play_slot` 는 **블로킹**. Swift 호출자는 Task / DispatchQueue
//   에서 실행해야 함. 취소는 다른 thread 에서 `fc_motion_play_cancel`.
// - `bin_path == NULL` 이면 환경변수 `FORGE_MOTION_BIN` 또는 소스 트리의 기본
//   경로 (`research/robotis-official/.../motion_4096.bin`) fallback.
// - `confirm_risk != 0` 또는 `single_foot_ok != 0` 이면 HighRisk 모션 허용
//   (PRD §7.1 — page 12/13 confirm 게이트 우회).
// - `follow_chain != 0` 이면 page.next_page chain 을 `max_chain_depth` 깊이
//   까지 따라감. v1.0 권장값 = 0 (single page only).

/// `motion_4096.bin` 의 `slot` 페이지를 실 robot 에 동기 송출.
///
/// 반환: 0=OK, 음수=에러 (`FC_ERR_INVALID` / `FC_ERR_IO` / `FC_ERR_GENERIC`).
#[no_mangle]
pub unsafe extern "C" fn fc_motion_play_slot(
    handle: *mut FcBus,
    slot: u8,
    bin_path: *const c_char,
    dry_run: c_int,
    confirm_risk: c_int,
    single_foot_ok: c_int,
    follow_chain: c_int,
    max_chain_depth: usize,
) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        use forge_core::control::ExecuteOptions;
        use forge_core::motion::bin4096::read_bin4096_file;
        use forge_core::motion::player::MotionPlayer;
        use forge_core::motion::SafetyClass;
        use forge_core::synth::library::decode_raw_page;
        use std::path::PathBuf;
        use std::sync::atomic::Ordering;

        let bin = if bin_path.is_null() {
            if let Ok(env) = std::env::var("FORGE_MOTION_BIN") {
                PathBuf::from(env)
            } else {
                let mut p = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
                p.push(
                    "../../../research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin",
                );
                p
            }
        } else {
            match cstr_to_str(bin_path) {
                Some(s) => PathBuf::from(s),
                None => return FC_ERR_INVALID,
            }
        };

        let raws = match read_bin4096_file(&bin) {
            Ok(r) => r,
            Err(_) => return FC_ERR_IO,
        };

        // 카탈로그에서 해당 슬롯의 safety_class 를 조회.
        let catalog_safety = forge_core::motion::OFFICIAL_CATALOG
            .iter()
            .find(|e| e.id == slot as u16)
            .map(|e| e.safety)
            .unwrap_or(SafetyClass::Safe);

        // chain 로드 — visited 로 cycle 차단, depth 제한으로 무한루프 차단.
        let depth = if max_chain_depth == 0 {
            10
        } else {
            max_chain_depth
        };
        let do_chain = follow_chain != 0;
        let mut pages = Vec::new();
        let mut visited = std::collections::HashSet::new();
        let mut current = slot;
        loop {
            if !visited.insert(current) || pages.len() >= depth {
                break;
            }
            let raw = match raws.iter().find(|r| r.index == current) {
                Some(r) => r,
                None => return FC_ERR_INVALID,
            };
            if raw.is_empty() {
                return FC_ERR_INVALID;
            }
            // 첫 페이지만 catalog safety 적용 — chain 후속은 Safe 로 (precheck 게이트 통과 가정).
            let page_safety = if current == slot {
                catalog_safety
            } else {
                SafetyClass::Safe
            };
            let page = match decode_raw_page(raw, page_safety) {
                Ok(p) => p,
                Err(_) => return FC_ERR_GENERIC,
            };
            let next = page.next_page;
            pages.push(page);
            if !do_chain || next == 0 {
                break;
            }
            current = next;
        }

        if dry_run != 0 {
            for p in &pages {
                println!(
                    "[dry-run] page {} '{}' {} step(s)",
                    p.id,
                    p.name,
                    p.steps.len()
                );
            }
            return FC_OK;
        }

        let opts = ExecuteOptions {
            confirm_risk: confirm_risk != 0 || single_foot_ok != 0,
        };

        // 2026-05-17 Codex MEDIUM fix: motion_state 를 `Arc.clone()` 으로 분리.
        // backend 는 inline FcBus mutation, state 는 heap (Arc) shared — disjoint memory.
        // `fc_motion_play_cancel/is_running` 이 `&*handle` 로 진입해도 motion_state Arc
        // 를 통해 lock 보호 read — Rust aliasing UB 없음.
        let bus = &mut *handle;
        let state = bus.motion_state.clone();

        // 재진입 가드 — 이미 재생 중이면 두 번째 호출 차단.
        // `compare_exchange(false, true)` 실패 = 다른 thread/Task 가 이미 재생 중.
        if state
            .playing
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return FC_ERR_GENERIC;
        }

        let player = MotionPlayer::new();
        if let Ok(mut cancel_guard) = state.cancel.lock() {
            *cancel_guard = Some(player.cancel_handle());
        }

        // Drop guard — panic 또는 early return 시 motion state 정리 보장.
        // Arc<MotionState> 를 capture 하므로 backend (`&mut bus.backend`) 와 disjoint.
        struct PlayGuard {
            state: std::sync::Arc<MotionState>,
        }
        impl Drop for PlayGuard {
            fn drop(&mut self) {
                self.state.playing.store(false, Ordering::SeqCst);
                if let Ok(mut g) = self.state.cancel.lock() {
                    *g = None;
                }
            }
        }
        let _guard = PlayGuard {
            state: state.clone(),
        };

        let result = match &mut bus.backend {
            BusBackend::Posix(b) => {
                let mut jc = forge_core::control::JointController::new(b);
                player.play_pages(&mut jc, &pages, opts)
            }
            BusBackend::Tcp(b) => {
                let mut jc = forge_core::control::JointController::new(b);
                player.play_pages(&mut jc, &pages, opts)
            }
            BusBackend::Loopback(b) => {
                let mut jc = forge_core::control::JointController::new(b);
                player.play_pages(&mut jc, &pages, opts)
            }
        };

        // _guard 가 scope 종료 시 정리 — 명시적 drop 불필요.

        match result {
            Ok(()) => FC_OK,
            Err(e) => err_code(&e),
        }
    })
}

/// 진행 중인 motion play 를 취소. 다음 8 ms 체크 시점에 중단.
/// 반환: 0=OK (취소 신호 전송), -2=핸들 invalid.
///
/// **2026-05-17 Codex MEDIUM fix**: 종전엔 `&*handle` 로 `bus.motion_cancel` 을 직접
/// read — `fc_motion_play_slot` 의 `&mut *handle` 과 같은 FcBus 메모리 동시 ref 라
/// 형식적 aliasing UB. 본 fix 에서는 `motion_state: Arc<MotionState>` 을 `Arc.clone()`
/// 으로 별도 메모리로 가져와 lock 안에서 read → backend 와 disjoint memory + Rust
/// aliasing model 정확 정합.
#[no_mangle]
pub unsafe extern "C" fn fc_motion_play_cancel(handle: *mut FcBus) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        // shared ref 에서 motion_state Arc 만 clone — `&*handle` 의 lifetime 안 짧음.
        let bus = &*handle;
        let state = bus.motion_state.clone();
        if let Ok(guard) = state.cancel.lock() {
            if let Some(ref h) = *guard {
                h.cancel();
            }
        }
        FC_OK
    })
}

/// motion play 가 진행 중인지 확인. 1=재생 중, 0=정지, -2=핸들 invalid.
///
/// **2026-05-17 Codex MEDIUM fix**: motion_state Arc 통한 AtomicBool read — lock 없이
/// O(1), backend 와 disjoint memory.
#[no_mangle]
pub unsafe extern "C" fn fc_motion_play_is_running(handle: *mut FcBus) -> c_int {
    if handle.is_null() {
        return FC_ERR_INVALID;
    }
    safe_call(|| {
        use std::sync::atomic::Ordering;
        let bus = &*handle;
        if bus.motion_state.playing.load(Ordering::SeqCst) {
            1
        } else {
            0
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_returns_non_empty() {
        unsafe {
            let v = fc_version();
            assert!(!v.is_null());
            let s = CStr::from_ptr(v).to_str().unwrap();
            assert!(!s.is_empty());
            fc_string_free(v);
        }
    }

    #[test]
    fn strategy_step_idle_to_looking() {
        let next = fc_strategy_step(0, 0, 0, 0);
        assert_eq!(next, 1); // LookingForBall
    }

    #[test]
    fn strategy_step_looking_to_approaching_when_ball() {
        let next = fc_strategy_step(1, 100, 0, 0);
        assert_eq!(next, 2);
    }

    #[test]
    fn strategy_abort_forces_idle() {
        let next = fc_strategy_step(2, 1500, 0, 1);
        assert_eq!(next, 0);
    }

    #[test]
    fn walk_tick_advances() {
        unsafe {
            let h = fc_walk_new();
            assert!(!h.is_null());
            assert_eq!(fc_walk_set_command(h, 0.04, 0.0, 0.0, 1), FC_OK);
            let mut t = std::mem::MaybeUninit::<FfiFootTargets>::uninit();
            assert_eq!(fc_walk_tick(h, 100, t.as_mut_ptr()), FC_OK);
            let t = t.assume_init();
            assert!(t.elapsed_ms > 99.0);
            fc_walk_free(h);
        }
    }

    // ---- motion gate FFI tests (A02) ----

    fn gate_fixture(name: &str) -> String {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../forge-core/tests/fixtures")
            .join(name);
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
    }

    /// 골든 일치 — FFI 가 CLI·MCP 와 같은 바이트를 낸다.
    #[test]
    fn fc_motion_validate_matches_golden_report() {
        let request = CString::new(gate_fixture("gate_golden_request.json")).unwrap();
        let golden = gate_fixture("gate_golden_report.json");
        unsafe {
            let mut err: c_int = FC_ERR_GENERIC;
            let out = fc_motion_validate(request.as_ptr(), &mut err);
            assert_eq!(err, FC_OK, "blocked verdict is a result, not an error");
            assert!(!out.is_null());
            let actual = CStr::from_ptr(out).to_str().unwrap().to_string();
            fc_string_free(out);
            assert_eq!(actual, golden.trim_end());
        }
    }

    #[test]
    fn fc_motion_validate_rejects_bad_input_without_panicking() {
        unsafe {
            let mut err: c_int = FC_OK;
            assert!(fc_motion_validate(ptr::null(), &mut err).is_null());
            assert_eq!(err, FC_ERR_INVALID);

            let garbage = CString::new("not json").unwrap();
            assert!(fc_motion_validate(garbage.as_ptr(), &mut err).is_null());
            assert_eq!(err, FC_ERR_CODEC);

            // 페이지가 없는 모션은 "소견 없음" 으로 통과시키지 않는다.
            let empty =
                CString::new(r#"{"motion":{"version":1,"robot_generation":"op2","pages":[]}}"#)
                    .unwrap();
            assert!(fc_motion_validate(empty.as_ptr(), &mut err).is_null());
            assert_eq!(err, FC_ERR_INVALID);

            // 오타 난 옵션은 조용히 무시되지 않는다.
            let typo = CString::new(
                r#"{"motion":{"version":1,"robot_generation":"op2","pages":[]},"options":{"confirm_rsik":true}}"#,
            )
            .unwrap();
            assert!(fc_motion_validate(typo.as_ptr(), &mut err).is_null());
            assert_eq!(err, FC_ERR_CODEC);

            // out_err 가 null 이어도 안전.
            assert!(fc_motion_validate(garbage.as_ptr(), ptr::null_mut()).is_null());
        }
    }

    // ---- motion play FFI tests (Sprint 15 라이브러리 노출) ----

    #[test]
    fn motion_play_null_handle_returns_invalid() {
        unsafe {
            assert_eq!(
                fc_motion_play_slot(ptr::null_mut(), 1, ptr::null(), 1, 0, 0, 0, 0),
                FC_ERR_INVALID
            );
            assert_eq!(fc_motion_play_cancel(ptr::null_mut()), FC_ERR_INVALID);
            assert_eq!(fc_motion_play_is_running(ptr::null_mut()), FC_ERR_INVALID);
        }
    }

    #[test]
    fn motion_play_is_running_false_when_idle() {
        unsafe {
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            assert_eq!(fc_motion_play_is_running(h.as_mut() as *mut _), 0);
        }
    }

    // ---- S4 E-STOP 선점 FFI tests ----

    #[test]
    fn estop_preempt_null_handle_returns_invalid() {
        unsafe {
            assert_eq!(
                fc_bus_request_estop_preempt(ptr::null_mut()),
                FC_ERR_INVALID
            );
            assert_eq!(fc_bus_clear_estop_preempt(ptr::null_mut()), FC_ERR_INVALID);
            assert_eq!(fc_bus_set_io_timeout(ptr::null_mut(), 50), FC_ERR_INVALID);
        }
    }

    #[test]
    fn request_estop_preempt_aborts_inflight_read() {
        unsafe {
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            let handle = h.as_mut() as *mut FcBus;
            // 선점 요청 — disjoint Arc 만 건드림 (락 없이).
            assert_eq!(fc_bus_request_estop_preempt(handle), FC_OK);
            // 이제 어떤 read 든 EstopPreempted 로 막혀야 한다. fc_bus_ping 은 recv 를 탄다.
            assert_eq!(fc_bus_ping(handle, 1), FC_ERR_ESTOP_PREEMPTED);
            // emergency_stop 은 broadcast(SYNC_WRITE)라 recv 없이 통과 + 플래그 해제.
            assert_eq!(fc_emergency_stop(handle), FC_OK);
            // 해제 후 ping 은 더 이상 선점으로 막히지 않는다 (큐 비어 timeout 일 뿐).
            assert_ne!(fc_bus_ping(handle, 1), FC_ERR_ESTOP_PREEMPTED);
        }
    }

    #[test]
    fn clear_estop_preempt_restores_reads() {
        unsafe {
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            let handle = h.as_mut() as *mut FcBus;
            assert_eq!(fc_bus_request_estop_preempt(handle), FC_OK);
            assert_eq!(fc_bus_ping(handle, 1), FC_ERR_ESTOP_PREEMPTED);
            assert_eq!(fc_bus_clear_estop_preempt(handle), FC_OK);
            assert_ne!(fc_bus_ping(handle, 1), FC_ERR_ESTOP_PREEMPTED);
        }
    }

    #[test]
    fn set_io_timeout_ok_on_loopback() {
        unsafe {
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            assert_eq!(fc_bus_set_io_timeout(h.as_mut() as *mut _, 50), FC_OK);
        }
    }

    #[test]
    fn motion_play_cancel_ok_when_no_play() {
        unsafe {
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            // cancel with no active play — should still return OK (idempotent no-op).
            assert_eq!(fc_motion_play_cancel(h.as_mut() as *mut _), FC_OK);
        }
    }

    #[test]
    fn motion_play_dry_run_with_missing_bin_returns_error() {
        unsafe {
            let path = std::ffi::CString::new("/nonexistent/motion.bin").unwrap();
            let mut h = Box::new(FcBus::new(BusBackend::Loopback(Bus::new(
                LoopbackBus::default(),
            ))));
            let result = fc_motion_play_slot(
                h.as_mut() as *mut _,
                1,
                path.as_ptr(),
                1, // dry_run
                0,
                0,
                0,
                0,
            );
            assert!(result < 0, "expected error for missing bin, got {result}");
        }
    }

    // 2026-05-17 Round 2 audit (test-architect 권고): width * height * 4 overflow
    // 검증 회귀 가드. 종전엔 u32 silent wrap → false-positive pass → UB.
    #[test]
    fn fc_vision_detect_ball_overflow_refused() {
        unsafe {
            let dummy = [0u8; 4];
            let mut out = FfiBlobResult {
                pixel_count: 0,
                centroid_x: 0.0,
                centroid_y: 0.0,
            };
            // u32::MAX * u32::MAX = silent wrap. checked_mul 가 차단해야 함.
            let rc = fc_vision_detect_ball(
                dummy.as_ptr(),
                dummy.len() as u32,
                u32::MAX,
                u32::MAX,
                &mut out as *mut _,
            );
            assert_eq!(
                rc, FC_ERR_INVALID,
                "overflow 시 FC_ERR_INVALID 반환 (checked_mul 가드)"
            );

            // 정상 작은 입력 — positive control (4x4 RGBA = 64 bytes).
            let buf = [0u8; 4 * 4 * 4];
            let rc2 =
                fc_vision_detect_ball(buf.as_ptr(), buf.len() as u32, 4, 4, &mut out as *mut _);
            assert_eq!(rc2, FC_OK, "정상 입력 — FC_OK");
        }
    }

    // 2026-05-17 Round 2 audit: fc_walk_tick safe_call 회귀 가드.
    // null handle 시 panic 대신 FC_ERR_INVALID.
    #[test]
    fn fc_walk_tick_null_handle_returns_invalid() {
        unsafe {
            let mut tgt = FfiFootTargets {
                elapsed_ms: 0.0,
                phase: 0,
                feet: [0.0; 6],
            };
            // null handle — INVALID.
            let rc = fc_walk_tick(std::ptr::null_mut(), 100, &mut tgt as *mut _);
            assert_eq!(rc, FC_ERR_INVALID);

            // null out_targets — INVALID.
            let h = fc_walk_new();
            assert!(!h.is_null());
            let rc2 = fc_walk_tick(h, 100, std::ptr::null_mut());
            assert_eq!(rc2, FC_ERR_INVALID);

            // valid input — FC_OK.
            let rc3 = fc_walk_tick(h, 50, &mut tgt as *mut _);
            assert_eq!(rc3, FC_OK);

            fc_walk_free(h);
        }
    }
}

// ============================================================================
// 물리 시뮬레이션 (MuJoCo)
// ============================================================================

/// 이 빌드에 물리 시뮬레이션이 들어 있는가. `physics` 기능 없이 빌드했으면(인텔 맥, 리눅스) `false`.
#[no_mangle]
pub extern "C" fn fc_sim_available() -> bool {
    cfg!(feature = "physics")
}

/// 시뮬 요청 하나를 처리한다. 입력·출력 모두 UTF-8 JSON 이고, 형식은
/// `forge_core::sim::request` 의 설명을 따른다. 로봇에는 아무것도 보내지 않는다.
///
/// 반환값은 언제나 `{"ok":true,…}` 또는 `{"ok":false,"error":"…"}` 인 문자열이고
/// 호출자가 `fc_string_free` 로 푼다. 메모리 부족일 때만 null 이다.
/// 오래 걸릴 수 있으니(흔들기 1100번 ≈ 13초) 주 스레드에서 부르지 않는다.
///
/// # Safety
/// `request_json` 은 null 이거나 0 으로 끝나는 유효한 C 문자열이어야 한다.
#[no_mangle]
pub unsafe extern "C" fn fc_sim_run(request_json: *const c_char) -> *mut c_char {
    let request = cstr_to_str(request_json).map(str::to_owned);
    let response = catch_unwind(AssertUnwindSafe(|| match request {
        Some(text) => sim_dispatch(&text),
        None => sim_failure("요청이 비었거나 UTF-8 이 아니다"),
    }))
    .unwrap_or_else(|_| sim_failure("시뮬 실행 중 내부 오류(panic)"));
    rust_to_c_string(response)
}

fn sim_failure(message: &str) -> String {
    serde_json::json!({ "ok": false, "error": message }).to_string()
}

#[cfg(feature = "physics")]
fn sim_dispatch(request: &str) -> String {
    forge_core::sim::handle_request(request)
}

#[cfg(not(feature = "physics"))]
fn sim_dispatch(_request: &str) -> String {
    serde_json::json!({
        "ok": false,
        "unavailable": true,
        "error": "이 빌드에는 물리 시뮬레이션이 없다(Apple Silicon 전용 기능)",
    })
    .to_string()
}

#[cfg(test)]
mod sim_tests {
    use super::*;

    unsafe fn call(request: &str) -> serde_json::Value {
        let c = CString::new(request).unwrap();
        let out = fc_sim_run(c.as_ptr());
        assert!(!out.is_null());
        let text = CStr::from_ptr(out).to_str().unwrap().to_owned();
        fc_string_free(out);
        serde_json::from_str(&text).expect("응답은 JSON 이어야 한다")
    }

    #[test]
    fn null_and_garbage_requests_return_json_errors() {
        unsafe {
            let out = fc_sim_run(ptr::null());
            let text = CStr::from_ptr(out).to_str().unwrap().to_owned();
            fc_string_free(out);
            let v: serde_json::Value = serde_json::from_str(&text).unwrap();
            assert_eq!(v["ok"], false);
            assert_eq!(call("not json")["ok"], false);
            assert_eq!(call(r#"{"kind":"nope"}"#)["ok"], false);
        }
    }

    #[cfg(not(feature = "physics"))]
    #[test]
    fn without_physics_reports_unavailable() {
        assert!(!fc_sim_available());
        let v = unsafe { call(r#"{"kind":"version"}"#) };
        assert_eq!(v["ok"], false);
        assert_eq!(v["unavailable"], true);
    }

    #[cfg(feature = "physics")]
    #[test]
    fn with_physics_runs_a_reference_motion() {
        assert!(fc_sim_available());
        let v = unsafe { call(r#"{"kind":"version"}"#) };
        assert_eq!(v["mujoco"], "4.2.0");
        let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../..");
        let request = serde_json::json!({
            "kind": "motion",
            "model": repo.join("models/op2/scene.xml"),
            "motions": repo.join("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"),
            "start": "stand",
            "pages": [9, 12],
        });
        let v = unsafe { call(&request.to_string()) };
        assert_eq!(v["ok"], true, "{v}");
        assert_eq!(v["passed"], true);
        assert_eq!(v["pages"].as_array().unwrap().len(), 2);
        assert_eq!(v["pages"][1]["name"], "rk");
    }
}
